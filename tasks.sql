-- Atomic Burger Team: assigned tasks.
-- Run AFTER schema.sql, roles.sql and rbac.sql (notify.sql is optional). Safe to run again.
--
-- Owners, GMs and Lead Managers assign tasks at their stores: to one person, to a role
-- at a store, or to the whole store. One-time (with a due date) or repeating
-- (daily, on chosen weekdays, or weekly). Everyone sees only the tasks assigned to them;
-- assigners see every task at their stores. A role or store task is done once per day
-- by whoever does it first. All reads and writes go through the functions below.

insert into public.permissions (perm, label, sort) values
  ('tasks.assign', 'Assign tasks and see task progress for their stores', 37)
on conflict (perm) do update set label = excluded.label, sort = excluded.sort;
insert into public.role_permissions (role, perm) values
  ('owner','tasks.assign'), ('gm','tasks.assign'), ('lead_manager','tasks.assign')
on conflict do nothing;

create table if not exists public.task_defs (
  id uuid primary key,                         -- made by the phone, so a double tap can't save twice
  store text not null check (store in ('Baton Rouge','Prairieville','Veterans')),
  title text not null check (length(btrim(title)) between 1 and 120),
  details text not null default '' check (length(details) <= 1000),
  assign_type text not null check (assign_type in ('person','role','store')),
  assignee uuid references public.profiles(id) on delete cascade,
  assignee_role text check (assignee_role in ('crew','shift_manager','lead_manager','gm')),
  repeat text not null check (repeat in ('once','daily','weekdays','weekly')),
  weekdays int[] not null default '{}',        -- 0 = Sunday … 6 = Saturday (for 'weekdays')
  start_date date not null,                    -- due date for 'once'; first day otherwise ('weekly' repeats on its weekday)
  due_time time,
  needs_photo boolean not null default false,
  active boolean not null default true,
  created_by uuid not null default auth.uid(),
  created_name text not null default '',
  created_at timestamptz not null default now(),
  check ((assign_type = 'person') = (assignee is not null)),
  check ((assign_type = 'role') = (assignee_role is not null))
);
create table if not exists public.task_done (
  id uuid primary key,
  task_id uuid not null references public.task_defs(id) on delete cascade,
  business_date date not null,
  done_by uuid not null,
  done_name text not null default '',
  done_at timestamptz not null default now(),
  photo_path text,
  note text not null default '' check (length(note) <= 500),
  unique (task_id, business_date)
);
alter table public.task_defs enable row level security;
alter table public.task_done enable row level security;
revoke all on public.task_defs, public.task_done from anon, authenticated;

-- Does task t fall on date d?
create or replace function public.task_on(t public.task_defs, d date)
returns boolean language sql immutable as $$
  select d >= t.start_date and case t.repeat
    when 'once' then d = t.start_date
    when 'daily' then true
    when 'weekdays' then extract(dow from d)::int = any (t.weekdays)
    when 'weekly' then extract(dow from d) = extract(dow from t.start_date)
  end;
$$;

-- Is task t assigned to person u?
create or replace function public.task_for_user(t public.task_defs, u uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.profiles p where p.id = u and p.status = 'active'
    and public.user_can_store(u, t.store)
    and case t.assign_type when 'person' then t.assignee = u
                           when 'role' then p.role = t.assignee_role
                           else true end);
$$;
revoke execute on function public.task_for_user(public.task_defs, uuid) from public, anon, authenticated;

-- Tasks for a business date. p_all = every task at my stores (assigners only); else just mine.
-- One-time tasks that weren't done by their due date keep showing as overdue.
create or replace function public.tasks_for(p_date date default null, p_all boolean default false)
returns table (id uuid, store text, title text, details text, assign_type text, assignee uuid, assignee_name text,
               assignee_role text, repeat text, weekdays int[], start_date date, due_time time, needs_photo boolean,
               created_name text, for_date date, overdue boolean, mine boolean,
               done_id uuid, done_name text, done_at timestamptz, photo_path text, note text)
language plpgsql stable security definer set search_path = public as $$
declare d date := coalesce(p_date, public.store_today()); me uuid := auth.uid(); everything boolean;
begin
  if me is null or not exists (select 1 from public.profiles where profiles.id = me and status = 'active') then return; end if;
  everything := p_all and public.has_perm('tasks.assign');
  return query
  select t.id, t.store, t.title, t.details, t.assign_type, t.assignee, coalesce(pa.full_name, ''), t.assignee_role,
         t.repeat, t.weekdays, t.start_date, t.due_time, t.needs_photo, t.created_name,
         case when t.repeat = 'once' then t.start_date else d end,
         (t.repeat = 'once' and t.start_date < d),
         public.task_for_user(t, me),
         x.id, x.done_name, x.done_at, x.photo_path, x.note
  from public.task_defs t
  left join public.profiles pa on pa.id = t.assignee
  left join public.task_done x on x.task_id = t.id
        and x.business_date = case when t.repeat = 'once' then t.start_date else d end
  where t.active
    and (public.task_on(t, d) or (t.repeat = 'once' and t.start_date < d and x.id is null))
    and (case when everything then public.can_store(t.store) else public.task_for_user(t, me) end)
  order by (x.id is not null), (t.repeat = 'once' and t.start_date < d) desc, t.due_time nulls last, t.created_at;
end $$;
revoke execute on function public.tasks_for(date, boolean) from public, anon;
grant execute on function public.tasks_for(date, boolean) to authenticated;

-- Everyone an assigner could pick, at their stores.
create or replace function public.task_people()
returns table (id uuid, full_name text, role text, stores text[])
language sql stable security definer set search_path = public as $$
  select p.id, p.full_name, p.role, case when p.role in ('owner','gm') then array['Baton Rouge','Prairieville','Veterans'] else p.stores end
  from public.profiles p
  where public.has_perm('tasks.assign') and p.status = 'active'
    and (p.role in ('owner','gm') or p.stores && public.my_stores())
  order by p.full_name;
$$;
revoke execute on function public.task_people() from public, anon;
grant execute on function public.task_people() to authenticated;

create or replace function public.create_task(p_id uuid, p_store text, p_title text, p_details text, p_type text,
  p_assignee uuid, p_role text, p_repeat text, p_weekdays int[], p_start date, p_due_time time, p_needs_photo boolean)
returns void language plpgsql security definer set search_path = public as $$
declare t public.task_defs; who uuid[];
begin
  if exists (select 1 from public.task_defs where task_defs.id = p_id) then return; end if;  -- second tap
  if not public.has_perm('tasks.assign') or not public.can_store(p_store) then raise exception 'not allowed'; end if;
  if p_type = 'person' and not public.user_can_store(p_assignee, p_store) then raise exception 'That person isn''t at %', p_store; end if;
  if p_repeat = 'weekdays' and coalesce(cardinality(p_weekdays), 0) = 0 then raise exception 'Pick at least one day'; end if;
  if p_start < public.store_today() - 1 then raise exception 'Pick today or a later date'; end if;
  insert into public.task_defs (id, store, title, details, assign_type, assignee, assignee_role, repeat, weekdays,
                                start_date, due_time, needs_photo, created_by, created_name)
  values (p_id, p_store, btrim(p_title), coalesce(btrim(p_details), ''), p_type,
          case when p_type = 'person' then p_assignee end, case when p_type = 'role' then p_role end,
          p_repeat, case when p_repeat = 'weekdays' then (select array_agg(distinct x order by x) from unnest(p_weekdays) x where x between 0 and 6) else '{}' end,
          coalesce(p_start, public.store_today()), p_due_time, coalesce(p_needs_photo, false), auth.uid(),
          coalesce((select full_name from public.profiles where profiles.id = auth.uid()), ''))
  returning * into t;
  perform public.audit('task assigned', t.assignee, t.title, jsonb_build_object('store', t.store, 'to', t.assign_type,
          'role', t.assignee_role, 'repeat', t.repeat));
  if to_regprocedure('public.push_send(uuid[],text,text,text,text)') is not null then
    select array_agg(p.id) into who from public.profiles p where p.id <> auth.uid() and public.task_for_user(t, p.id);
    if who is not null then
      perform public.push_send(who, 'New task · ' || t.store, left(t.title, 120), '#tasks', 'task-' || t.id);
    end if;
  end if;
end $$;
revoke execute on function public.create_task(uuid,text,text,text,text,uuid,text,text,int[],date,time,boolean) from public, anon;
grant execute on function public.create_task(uuid,text,text,text,text,uuid,text,text,int[],date,time,boolean) to authenticated;

create or replace function public.complete_task(p_id uuid, p_task uuid, p_date date, p_photo text, p_note text)
returns void language plpgsql security definer set search_path = public as $$
declare t public.task_defs; d date;
begin
  if exists (select 1 from public.task_done where task_done.id = p_id) then return; end if;  -- second tap
  select * into t from public.task_defs where task_defs.id = p_task and active;
  if t.id is null or not public.task_for_user(t, auth.uid()) then raise exception 'not allowed'; end if;
  d := case when t.repeat = 'once' then t.start_date else coalesce(p_date, public.store_today()) end;
  if t.repeat <> 'once' and (d > public.store_today() or d < public.store_today() - 1 or not public.task_on(t, d)) then
    raise exception 'This task isn''t due that day';
  end if;
  if t.needs_photo and coalesce(p_photo, '') = '' then raise exception 'Add a photo first'; end if;
  if p_photo is not null and p_photo not like public.store_slug(t.store) || '/' || t.id || '/%' then raise exception 'bad photo'; end if;
  insert into public.task_done (id, task_id, business_date, done_by, done_name, photo_path, note)
  values (p_id, t.id, d, auth.uid(), coalesce((select full_name from public.profiles where profiles.id = auth.uid()), ''),
          p_photo, left(coalesce(btrim(p_note), ''), 500))
  on conflict (task_id, business_date) do nothing;   -- someone else already did it
end $$;
revoke execute on function public.complete_task(uuid,uuid,date,text,text) from public, anon;
grant execute on function public.complete_task(uuid,uuid,date,text,text) to authenticated;

-- Undo a Done tapped by mistake: the person who did it, the same day, or an assigner.
create or replace function public.undo_task(p_done uuid)
returns void language plpgsql security definer set search_path = public as $$
declare x public.task_done; s text;
begin
  select * into x from public.task_done where task_done.id = p_done;
  if x.id is null then return; end if;
  select store into s from public.task_defs where task_defs.id = x.task_id;
  if not ((x.done_by = auth.uid() and x.done_at > now() - interval '18 hours')
          or (public.has_perm('tasks.assign') and public.can_store(s))) then raise exception 'not allowed'; end if;
  delete from public.task_done where task_done.id = p_done;
end $$;
revoke execute on function public.undo_task(uuid) from public, anon;
grant execute on function public.undo_task(uuid) to authenticated;

-- Stop a task (it stays in history, it just stops showing up).
create or replace function public.stop_task(p_task uuid)
returns void language plpgsql security definer set search_path = public as $$
declare t public.task_defs;
begin
  select * into t from public.task_defs where task_defs.id = p_task;
  if t.id is null or not public.has_perm('tasks.assign') or not public.can_store(t.store) then raise exception 'not allowed'; end if;
  update public.task_defs set active = false where task_defs.id = p_task;
  perform public.audit('task removed', t.assignee, t.title, jsonb_build_object('store', t.store));
end $$;
revoke execute on function public.stop_task(uuid) from public, anon;
grant execute on function public.stop_task(uuid) to authenticated;

-- Photos: <store-slug>/<task id>/<date>-<id>.jpg. Upload for your own tasks; assigners see their stores'.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('task-photos', 'task-photos', false, 10485760, array['image/jpeg','image/png','image/webp','image/heic','image/heif'])
on conflict (id) do nothing;
create or replace function public.task_photo_can_upload(p_store_slug text, p_task text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.task_defs t
    where t.id::text = p_task and public.store_slug(t.store) = p_store_slug
      and t.active and public.task_for_user(t, auth.uid()));
$$;
create or replace function public.task_photo_can_view(p_task text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.task_defs t
    where t.id::text = p_task and public.task_for_user(t, auth.uid()));
$$;
revoke execute on function public.task_photo_can_upload(text, text) from public, anon;
revoke execute on function public.task_photo_can_view(text) from public, anon;
grant execute on function public.task_photo_can_upload(text, text) to authenticated;
grant execute on function public.task_photo_can_view(text) to authenticated;

drop policy if exists "upload task photos" on storage.objects;
create policy "upload task photos" on storage.objects for insert to authenticated
  with check (bucket_id = 'task-photos'
    and public.task_photo_can_upload((storage.foldername(name))[1], (storage.foldername(name))[2]));
drop policy if exists "view task photos" on storage.objects;
create policy "view task photos" on storage.objects for select to authenticated
  using (bucket_id = 'task-photos' and (
    (public.has_perm('tasks.assign') and public.can_store_slug((storage.foldername(name))[1]))
    or public.task_photo_can_view((storage.foldername(name))[2])));

grant all on public.task_defs, public.task_done to service_role;

-- Store progress: how many tasks are done today and this week (Monday to Sunday) at a store.
-- Counts only, no names, so everyone at the store can see how the team is doing.
create or replace function public.store_task_progress(p_store text)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare d date := public.store_today(); wk date; r jsonb;
begin
  if auth.uid() is null or not exists (select 1 from public.profiles where id = auth.uid() and status = 'active')
     or not public.can_store(p_store) then raise exception 'not allowed'; end if;
  wk := d - ((extract(isodow from d)::int) - 1);
  with days as (select generate_series(wk, wk + 6, interval '1 day')::date as day),
  due as (
    select t.id, x.day, exists (select 1 from public.task_done k where k.task_id = t.id and k.business_date = x.day) as done
    from public.task_defs t join days x on public.task_on(t, x.day)
    where t.active and t.store = p_store)
  select jsonb_build_object(
    'week_start', wk, 'today', d,
    'today_total', count(*) filter (where day = d), 'today_done', count(*) filter (where day = d and done),
    'week_total', count(*), 'week_done', count(*) filter (where done))
  into r from due;
  return r;
end $$;
revoke execute on function public.store_task_progress(text) from public, anon;
grant execute on function public.store_task_progress(text) to authenticated;
