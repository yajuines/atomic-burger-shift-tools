-- Atomic Burger Team: store-wide and role tasks go only to people scheduled that day.
-- A task for a named person stays theirs. Managers who assign tasks can still mark any task at their store done.
-- If the Homebase schedule has no shifts for that store and day (for example, Homebase isn't connected yet),
-- tasks show to everyone they're assigned to, as before.
-- Run in Supabase SQL Editor after tasks.sql and homebase.sql. Safe to run more than once.

-- Is person u on the schedule at store st for business day d (a day runs until 4 AM)?
create or replace function public.scheduled_on(u uuid, st text, d date)
returns boolean language plpgsql stable security definer set search_path = public as $$
begin
  if to_regclass('public.shifts') is null then return true; end if;
  -- No shifts at all for that store and day: the schedule isn't in, so don't hide anything.
  if not exists (select 1 from public.shifts s where s.store = st and not s.is_open
                   and ((s.start_at at time zone 'America/Chicago') - interval '4 hours')::date = d) then
    return true;
  end if;
  return exists (select 1 from public.shifts s where s.user_id = u and s.store = st and not s.is_open
                   and ((s.start_at at time zone 'America/Chicago') - interval '4 hours')::date = d);
end $$;
revoke execute on function public.scheduled_on(uuid, text, date) from public, anon, authenticated;

-- Is task t for person u on day d?
create or replace function public.task_for_user_on(t public.task_defs, u uuid, d date)
returns boolean language sql stable security definer set search_path = public as $$
  select public.task_for_user(t, u) and (t.assign_type = 'person' or public.scheduled_on(u, t.store, d));
$$;
revoke execute on function public.task_for_user_on(public.task_defs, uuid, date) from public, anon, authenticated;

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
         public.task_for_user_on(t, me, case when t.repeat = 'once' then t.start_date else d end),
         x.id, x.done_name, x.done_at, x.photo_path, x.note
  from public.task_defs t
  left join public.profiles pa on pa.id = t.assignee
  left join public.task_done x on x.task_id = t.id
        and x.business_date = case when t.repeat = 'once' then t.start_date else d end
  where t.active
    and (public.task_on(t, d) or (t.repeat = 'once' and t.start_date < d and x.id is null))
    and (case when everything then public.can_store(t.store) else public.task_for_user_on(t, me, case when t.repeat = 'once' then t.start_date else d end) end)
  order by (x.id is not null), (t.repeat = 'once' and t.start_date < d) desc, t.due_time nulls last, t.created_at;
end $$;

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
    select array_agg(p.id) into who from public.profiles p where p.id <> auth.uid() and public.task_for_user_on(t, p.id, greatest(t.start_date, public.store_today()));
    if who is not null then
      perform public.push_send(who, 'New task · ' || t.store, left(t.title, 120), '#tasks', 'task-' || t.id);
    end if;
  end if;
end $$;

create or replace function public.complete_task(p_id uuid, p_task uuid, p_date date, p_photo text, p_note text)
returns void language plpgsql security definer set search_path = public as $$
declare t public.task_defs; d date;
begin
  if exists (select 1 from public.task_done where task_done.id = p_id) then return; end if;  -- second tap
  select * into t from public.task_defs where task_defs.id = p_task and active;
  if t.id is null then raise exception 'not allowed'; end if;
  d := case when t.repeat = 'once' then t.start_date else coalesce(p_date, public.store_today()) end;
  -- The people it's for (store and role tasks: only those scheduled that day), or a manager at that store.
  if not (public.task_for_user_on(t, auth.uid(), d) or (public.has_perm('tasks.assign') and public.can_store(t.store))) then
    raise exception 'This task is for the people scheduled that day';
  end if;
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
