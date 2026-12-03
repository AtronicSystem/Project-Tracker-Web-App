-- =====================================================================
-- ELV Project Tracker — Tasks (assign work to team members with a deadline)
-- Run this whole file once in Supabase: SQL Editor → New query → Run.
-- Safe to run again. It ADDS the tasks tables and functions, and replaces
-- two existing functions so they know about the new "Tasks" access area:
--   clean_levels()  keeps the Tasks setting when an admin saves access
--   is_member()     lets someone whose only access is Tasks open the project
-- Both are the live versions from schema.sql with 'tasks' added.
-- It also closes a gap: log_act() could be called from the website.
-- =====================================================================

create table if not exists public.tasks(
  id uuid primary key default gen_random_uuid(),
  project_id uuid not null references public.projects(id) on delete cascade,
  item_id uuid references public.items(id) on delete set null,
  title text not null,
  details text not null default '',
  assignee text not null check (assignee = lower(assignee)),
  due_date date,
  priority text not null default 'Normal' check (priority in ('Low','Normal','High','Urgent')),
  status text not null default 'open' check (status in ('open','in_progress','blocked','done','cancelled')),
  status_note text not null default '',
  created_by uuid, created_by_name text, created_at timestamptz not null default now(),
  assigned_by_name text, assigned_at timestamptz not null default now(),
  updated_by uuid, updated_by_name text, updated_at timestamptz not null default now(),
  done_at timestamptz
);
create index if not exists tasks_project on public.tasks(project_id);
create index if not exists tasks_assignee on public.tasks(assignee);

-- history and comments on a task
create table if not exists public.task_notes(
  id bigserial primary key,
  task_id uuid not null references public.tasks(id) on delete cascade,
  kind text not null default 'note' check (kind in ('note','status','assign','edit')),
  text text not null,
  by_uid uuid, by_name text,
  at timestamptz not null default now()
);
create index if not exists task_notes_task on public.task_notes(task_id, at);

alter table public.tasks enable row level security;
alter table public.task_notes enable row level security;

-- ---------- access: the new "tasks" area (same as schema.sql) ----------
-- Tasks has no "Needs approval" option, so it is stored as "Only see".
create or replace function public.clean_levels(lv jsonb) returns jsonb
language sql immutable as $$
  select coalesce(jsonb_object_agg(c,
    case when c = 'tasks' and lv->>c = 'request' then 'none'
         when lv->>c in ('edit','request','none','hide') then lv->>c
         else 'hide' end), '{}'::jsonb)
  from unnest(array['data','status','delivery','install','testing','commission','handover','billing','docs','requirements','rabill','tasks']) c $$;

create or replace function public.is_member(pid uuid) returns boolean
language plpgsql stable security definer set search_path = public as $$
declare c text;
begin
  if is_admin() then return true; end if;
  foreach c in array array['data','status','delivery','install','testing','commission','handover','billing','docs','requirements','rabill','tasks'] loop
    if lvl(pid, c) <> 'hide' then return true; end if;
  end loop;
  return false;
end $$;

-- ---------- helpers ----------
-- may manage (create, assign, edit, cancel) tasks on this project
create or replace function public.task_manager(pid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select lvl(pid, 'tasks') in ('admin','edit') $$;

create or replace function public.task_visible(t public.tasks) returns boolean
language sql stable security definer set search_path = public as $$
  select auth.uid() is not null and is_member(t.project_id)
     and (lvl(t.project_id, 'tasks') in ('admin','edit','none') or t.assignee = me_email() or t.created_by = auth.uid()) $$;

-- people a task can be assigned to: everyone on the project's Access list who can open the project, plus admins.
-- Only people who manage tasks get the list.
create or replace function public.task_team(pid uuid) returns jsonb
language sql stable security definer set search_path = public as $$
  select case when not task_manager(pid) then '[]'::jsonb else coalesce(jsonb_agg(jsonb_build_object('email', e.email, 'name', coalesce(nullif(pr.name,''), ''), 'admin', e.adm, 'signedUp', pr.id is not null)
                            order by lower(coalesce(nullif(pr.name,''), e.email))), '[]'::jsonb) end
    from (select email, bool_or(adm) adm from (
            select email, false adm from project_members
             where project_id = pid and exists(select 1 from jsonb_each_text(levels) where value <> 'hide')
            union all select email, true from admins) u group by email) e
    left join lateral (select id, name from profiles where email = e.email order by created_at limit 1) pr on true $$;

drop function if exists public.task_json(public.tasks);
drop function if exists public.task_note(uuid, text, text);
-- a task as the app sees it; null unless the caller may see it
create or replace function public.task_json(tid uuid) returns jsonb
language sql stable security definer set search_path = public as $$
  select to_jsonb(t) - 'created_by' - 'updated_by'
    || jsonb_build_object(
      'assignee_name', (select coalesce(nullif(name,''), t.assignee) from profiles where email = t.assignee order by created_at limit 1),
      'mine', t.assignee = me_email(),
      'by_me', t.created_by = auth.uid(),
      'notes', coalesce((select jsonb_agg(jsonb_build_object('id', n.id, 'kind', n.kind, 'text', n.text, 'by', n.by_name, 'at', n.at) order by n.at)
                           from task_notes n where n.task_id = t.id), '[]'::jsonb))
    from tasks t where t.id = tid and task_visible(t) $$;

create or replace function public.task_date(v text) returns date
language plpgsql immutable as $$
begin
  if coalesce(trim(v),'') = '' then return null; end if;
  if trim(v) !~ '^\d{4}-\d{2}-\d{2}$' then raise exception 'Enter the deadline as a date.'; end if;
  return trim(v)::date;
end $$;

create or replace function public.task_who(em text) returns text
language sql stable security definer set search_path = public as $$
  select coalesce((select nullif(name,'') from profiles where email = em order by created_at limit 1), em) $$;

-- ---------- reading ----------
create or replace function public.project_tasks(pid uuid) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare mgr boolean;
begin
  if not is_member(pid) then raise exception 'You don''t have access to this project.' using errcode = '42501'; end if;
  mgr := task_manager(pid);
  return jsonb_build_object(
    'level', lvl(pid, 'tasks'),
    'manager', mgr,
    'team', case when mgr then task_team(pid) else '[]'::jsonb end,
    'tasks', coalesce((select jsonb_agg(task_json(t.id) order by t.created_at desc) from tasks t where t.project_id = pid and task_visible(t)), '[]'::jsonb));
end $$;

-- for the bell and the Overview: open tasks assigned to me, and recent updates on tasks I assigned
create or replace function public.my_tasks() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare uid uuid := auth.uid(); em text := me_email(); seen timestamptz;
begin
  if uid is null then return null; end if;
  select alerts_seen_at into seen from profiles where id = uid;
  return jsonb_build_object(
    'mine', coalesce((select jsonb_agg(x order by x->>'due_date' nulls last, x->>'assigned_at') from (
        select jsonb_build_object('id', t.id, 'project', t.project_id, 'pname', p.name, 'title', t.title, 'due_date', t.due_date, 'priority', t.priority,
                                  'status', t.status, 'by', t.assigned_by_name, 'assigned_at', t.assigned_at,
                                  'new', (seen is null or t.assigned_at > seen) and t.created_by is distinct from uid) x
          from tasks t join projects p on p.id = t.project_id and p.deleted_at is null
         where t.assignee = em and t.status in ('open','in_progress','blocked') and is_member(t.project_id)) q), '[]'::jsonb),
    'updates', coalesce((select jsonb_agg(x order by x->>'at' desc) from (
        select jsonb_build_object('id', t.id, 'project', t.project_id, 'pname', p.name, 'title', t.title, 'status', t.status, 'note', t.status_note,
                                  'by', t.updated_by_name, 'at', t.updated_at, 'new', seen is null or t.updated_at > seen) x
          from tasks t join projects p on p.id = t.project_id and p.deleted_at is null
         where t.created_by = uid and t.assignee <> em and t.updated_by is distinct from uid
           and t.updated_at > now() - interval '14 days' and task_visible(t)
         order by t.updated_at desc limit 30) q), '[]'::jsonb));
end $$;

-- ---------- writing ----------
create or replace function public.add_task(pid uuid, f jsonb) returns uuid
language plpgsql security definer set search_path = public as $$
declare newid uuid; a text := lower(trim(coalesce(f->>'assignee',''))); ttl text := trim(coalesce(f->>'title','')); dd date; iid uuid;
begin
  if not task_manager(pid) then raise exception 'You can''t assign tasks on this project.' using errcode = '42501'; end if;
  if exists(select 1 from projects where id = pid and deleted_at is not null) then raise exception 'This project is deleted.'; end if;
  if ttl = '' then raise exception 'Give the task a title.'; end if;
  if not exists(select 1 from jsonb_array_elements(task_team(pid)) m where m->>'email' = a) then raise exception 'Pick someone from this project''s team.'; end if;
  dd := task_date(f->>'due_date');
  iid := try_uuid(nullif(f->>'item_id',''));
  if iid is not null and not exists(select 1 from items where id = iid and project_id = pid) then iid := null; end if;
  insert into tasks(project_id, item_id, title, details, assignee, due_date, priority, created_by, created_by_name, assigned_by_name, updated_by, updated_by_name)
  values (pid, iid, left(ttl,200), left(coalesce(f->>'details',''),4000), a, dd,
          case when f->>'priority' in ('Low','Normal','High','Urgent') then f->>'priority' else 'Normal' end,
          auth.uid(), my_name(), my_name(), auth.uid(), my_name())
  returning id into newid;
  insert into task_notes(task_id, kind, by_uid, by_name, text) values (newid, 'assign', auth.uid(), my_name(), 'assigned to ' || task_who(a) || coalesce(', due ' || to_char(dd, 'DD Mon YYYY'), ''));
  perform log_act(pid, 'assigned task “' || left(ttl,80) || '” to ' || task_who(a) || coalesce(', due ' || to_char(dd, 'DD Mon YYYY'), ''), 'tasks');
  return newid;
end $$;

-- managers may change any field; the assignee may change status (not cancel) and the status note
create or replace function public.update_task(tid uuid, f jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare t tasks; mgr boolean; mine boolean; st text; a text; dd date; iid uuid; lbl text;
  stl jsonb := '{"open":"Open","in_progress":"In progress","blocked":"Blocked","done":"Done","cancelled":"Cancelled"}';
begin
  select * into t from tasks where id = tid for update;
  if not found or not task_visible(t) then raise exception 'Task not found.'; end if;
  mgr := task_manager(t.project_id); mine := t.assignee = me_email();
  if not (mgr or mine) then raise exception 'You can''t update this task.' using errcode = '42501'; end if;

  -- status
  if f ? 'status' and f->>'status' is distinct from t.status then
    st := f->>'status';
    if st not in ('open','in_progress','blocked','done','cancelled') then raise exception 'Unknown status.'; end if;
    if st = 'cancelled' and not mgr then raise exception 'Only the person who assigns tasks can cancel one.' using errcode = '42501'; end if;
    if t.status = 'cancelled' and not mgr then raise exception 'This task was cancelled.' using errcode = '42501'; end if;
    if st = 'blocked' and trim(coalesce(f->>'status_note','')) = '' then raise exception 'Say what is blocking the task.'; end if;
    update tasks set status = st, done_at = case when st = 'done' then now() else null end where id = tid;
    insert into task_notes(task_id, kind, by_uid, by_name, text) values (tid, 'status', auth.uid(), my_name(), 'marked ' || lower(stl->>st) || coalesce(': ' || nullif(trim(f->>'status_note'),''), ''));
    perform log_act(t.project_id, 'marked task “' || left(t.title,80) || '” ' || lower(stl->>st), 'tasks');
  elsif f ? 'status_note' and trim(coalesce(f->>'status_note','')) <> '' and trim(f->>'status_note') is distinct from t.status_note then
    insert into task_notes(task_id, kind, by_uid, by_name, text) values (tid, 'note', auth.uid(), my_name(), left(trim(f->>'status_note'),1000));
  end if;
  if f ? 'status_note' then update tasks set status_note = left(trim(coalesce(f->>'status_note','')),1000) where id = tid; end if;

  -- details (managers only)
  if f ?| array['title','details','assignee','due_date','priority','item_id'] then
    if not mgr then raise exception 'Only the person who assigns tasks can change these details.' using errcode = '42501'; end if;
    if f ? 'title' and trim(coalesce(f->>'title','')) = '' then raise exception 'Give the task a title.'; end if;
    if f ? 'assignee' then
      a := lower(trim(coalesce(f->>'assignee','')));
      if a <> t.assignee then
        if not exists(select 1 from jsonb_array_elements(task_team(t.project_id)) m where m->>'email' = a) then raise exception 'Pick someone from this project''s team.'; end if;
        update tasks set assignee = a, assigned_at = now(), assigned_by_name = my_name() where id = tid;
        insert into task_notes(task_id, kind, by_uid, by_name, text) values (tid, 'assign', auth.uid(), my_name(), 'reassigned from ' || task_who(t.assignee) || ' to ' || task_who(a));
        perform log_act(t.project_id, 'reassigned task “' || left(t.title,80) || '” to ' || task_who(a), 'tasks');
      end if;
    end if;
    if f ? 'due_date' then
      dd := task_date(f->>'due_date');
      if dd is distinct from t.due_date then
        update tasks set due_date = dd where id = tid;
        insert into task_notes(task_id, kind, by_uid, by_name, text) values (tid, 'edit', auth.uid(), my_name(), 'changed the deadline ' || coalesce('from ' || to_char(t.due_date, 'DD Mon YYYY') || ' ', '') || 'to ' || coalesce(to_char(dd, 'DD Mon YYYY'), 'no deadline'));
      end if;
    end if;
    if f ? 'item_id' then
      iid := try_uuid(nullif(f->>'item_id',''));
      if iid is not null and not exists(select 1 from items where id = iid and project_id = t.project_id) then iid := null; end if;
    end if;
    update tasks set
      title = case when f ? 'title' then left(trim(f->>'title'),200) else title end,
      details = case when f ? 'details' then left(coalesce(f->>'details',''),4000) else details end,
      priority = case when f->>'priority' in ('Low','Normal','High','Urgent') then f->>'priority' else priority end,
      item_id = case when f ? 'item_id' then iid else item_id end
     where id = tid;
    if (f ? 'title' and left(trim(f->>'title'),200) is distinct from t.title) or (f ? 'details' and left(coalesce(f->>'details',''),4000) is distinct from t.details)
       or (f->>'priority' in ('Low','Normal','High','Urgent') and f->>'priority' is distinct from t.priority) then
      insert into task_notes(task_id, kind, by_uid, by_name, text) values (tid, 'edit', auth.uid(), my_name(), 'edited the task' || case when f->>'priority' is distinct from t.priority and f->>'priority' in ('Low','Normal','High','Urgent') then ' (priority ' || (f->>'priority') || ')' else '' end);
    end if;
  end if;

  update tasks set updated_by = auth.uid(), updated_by_name = my_name(), updated_at = now() where id = tid;
end $$;

-- comments: the assignee, whoever assigned it, and anyone who manages tasks
create or replace function public.add_task_note(tid uuid, txt text) returns void
language plpgsql security definer set search_path = public as $$
declare t tasks;
begin
  select * into t from tasks where id = tid;
  if not found or not task_visible(t) then raise exception 'Task not found.'; end if;
  if not (task_manager(t.project_id) or t.assignee = me_email() or t.created_by = auth.uid()) then raise exception 'You can''t comment on this task.' using errcode = '42501'; end if;
  if trim(coalesce(txt,'')) = '' then raise exception 'Write something first.'; end if;
  insert into task_notes(task_id, kind, by_uid, by_name, text) values (tid, 'note', auth.uid(), my_name(), left(trim(txt),2000));
  update tasks set updated_by = auth.uid(), updated_by_name = my_name(), updated_at = now() where id = tid;
end $$;

create or replace function public.delete_task(tid uuid) returns void
language plpgsql security definer set search_path = public as $$
declare t tasks;
begin
  select * into t from tasks where id = tid;
  if not found then raise exception 'Task not found.'; end if;
  if not (is_admin() or (task_manager(t.project_id) and t.created_by = auth.uid())) then
    raise exception 'Only admins, or the person who created the task, can delete it.' using errcode = '42501'; end if;
  delete from tasks where id = tid;
  perform log_act(t.project_id, 'deleted task “' || left(t.title,80) || '”', 'tasks');
end $$;

-- ---------- grants (same rule as schema.sql: signed-in users call functions, never tables) ----------
revoke all on public.tasks, public.task_notes from anon, authenticated;
revoke all on sequence public.task_notes_id_seq from anon, authenticated;
revoke execute on all functions in schema public from public, anon;
grant execute on all functions in schema public to authenticated;
-- internal helper: writing to a project's Activity log only happens inside other functions
revoke execute on function public.log_act(uuid, text, text, uuid) from authenticated;

-- ---------- starting access ----------
-- People already on a project start at "No access" for Tasks: they see only tasks assigned to them.
-- On each project's Access tab, set the project manager (or anyone who assigns work) to "Can edit",
-- and people who should see all the project's tasks to "Only see".
