-- Atomic Burger Team: My Performance.
-- Run AFTER schema.sql, roles.sql, rbac.sql, notify.sql, stars.sql and tasks.sql
-- (homebase.sql is optional: with it, only tasks due on days someone was scheduled count). Safe to run again.
--
-- Everyone sees only their own performance. Managers (perf.manage) see people at their stores
-- whose role is below theirs; the Owner and GMs see both stores. Every write goes through the
-- functions below, and every correction is written to the audit log.

insert into public.permissions (perm, label, sort) values
  ('perf.manage',   'Verify work, log quality checks and observations, sign off training, and see performance for their stores', 38),
  ('stations.edit', 'Edit the training station list', 38)
on conflict (perm) do update set label = excluded.label, sort = excluded.sort;
insert into public.role_permissions (role, perm) values
  ('owner','perf.manage'), ('gm','perf.manage'), ('lead_manager','perf.manage'), ('shift_manager','perf.manage'),
  ('owner','stations.edit'), ('gm','stations.edit')
on conflict do nothing;

-- ---------- Who can see whose performance ----------
create or replace function public.perf_rank(r text)
returns int language sql immutable as $$
  select case r when 'owner' then 5 when 'gm' then 4 when 'lead_manager' then 3 when 'shift_manager' then 2 else 1 end;
$$;
create or replace function public.perf_can(p_emp uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select public.has_perm('perf.manage') and p_emp is distinct from auth.uid() and exists (
    select 1 from public.profiles t, public.profiles m
    where t.id = p_emp and m.id = auth.uid()
      and public.perf_rank(t.role) < public.perf_rank(m.role)
      and (m.role in ('owner','gm') or t.stores && m.stores));
$$;
-- A manager acting on someone at a given store: both must belong to that store.
create or replace function public.perf_can_at(p_emp uuid, p_store text)
returns boolean language sql stable security definer set search_path = public as $$
  select public.perf_can(p_emp) and public.can_store(p_store) and public.user_can_store(p_emp, p_store);
$$;
create or replace function public.my_name()
returns text language sql stable security definer set search_path = public as $$
  select coalesce((select full_name from public.profiles where id = auth.uid()), '');
$$;
-- Managers who should hear about something at a store (perf.manage there, ranked above the employee).
create or replace function public.perf_managers(p_emp uuid, p_store text)
returns uuid[] language sql stable security definer set search_path = public as $$
  select array_agg(m.id) from public.profiles m, public.profiles t
  where t.id = p_emp and m.status = 'active' and m.id <> p_emp
    and public.user_has_perm(m.id, 'perf.manage') and public.user_can_store(m.id, p_store)
    and public.perf_rank(m.role) > public.perf_rank(t.role);
$$;
revoke execute on function public.perf_managers(uuid, text) from public, anon, authenticated;
create or replace function public.perf_push(who uuid[], p_title text, p_body text, p_url text, p_tag text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if who is not null and cardinality(who) > 0 and to_regprocedure('public.push_send(uuid[],text,text,text,text)') is not null then
    perform public.push_send(who, p_title, left(p_body, 180), p_url, p_tag);
  end if;
end $$;
revoke execute on function public.perf_push(uuid[],text,text,text,text) from public, anon, authenticated;

-- ---------- Training stations ----------
create table if not exists public.stations (
  id uuid primary key default gen_random_uuid(),
  store text not null check (store in ('Baton Rouge','Prairieville','Veterans')),
  side text not null check (side in ('FOH','BOH')),
  name text not null check (length(btrim(name)) between 1 and 60),
  has_opening boolean not null default true,
  has_closing boolean not null default true,
  sort int not null default 0,
  active boolean not null default true,
  unique (store, name)
);
insert into public.stations (store, side, name, sort)
select s.store, x.side, x.name, x.sort
from (values ('Baton Rouge'), ('Prairieville'), ('Veterans')) s(store),
     (values ('FOH','Front Counter/POS',1), ('FOH','Drive-Thru',2), ('FOH','Shakes & Drinks',3), ('FOH','FOH Prep & Stocking',4),
             ('BOH','Grill',5), ('BOH','Fries',6), ('BOH','Burger Builds',7), ('BOH','BOH Prep & Stocking',8)) x(side, name, sort)
on conflict (store, name) do nothing;

create table if not exists public.training (
  employee_id uuid not null references public.profiles(id) on delete cascade,
  station_id uuid not null references public.stations(id) on delete cascade,
  part text not null check (part in ('shift','opening','closing')),
  status text not null check (status in ('not_started','in_training','signed_off')),
  note text not null default '' check (length(note) <= 300),
  updated_by uuid,
  updated_name text not null default '',
  updated_at timestamptz not null default now(),
  primary key (employee_id, station_id, part)
);

-- ---------- Quality checks ----------
create table if not exists public.quality_checks (
  id uuid primary key,                          -- made by the phone, so a double tap can't save twice
  store text not null check (store in ('Baton Rouge','Prairieville','Veterans')),
  employee_id uuid not null references public.profiles(id) on delete cascade,
  employee_name text not null default '',
  check_type text not null check (check_type in ('opening','prep','close','order')),
  result text not null check (result in ('passed','needs_correction','not_checked')),
  note text not null default '' check (length(note) <= 500),
  station_id uuid references public.stations(id) on delete set null,
  task_id uuid references public.task_defs(id) on delete set null,
  business_date date not null,
  checked_by uuid not null,
  checked_name text not null default '',
  created_at timestamptz not null default now(),
  corrected_at timestamptz,
  corrected_name text not null default '',
  corrected_note text not null default '',
  void boolean not null default false,
  void_note text not null default '',
  check (result <> 'needs_correction' or length(btrim(note)) > 0)
);
create index if not exists quality_checks_emp on public.quality_checks (employee_id, business_date desc);

-- ---------- Observations (what a manager saw: strong work, or something to improve) ----------
create table if not exists public.observations (
  id uuid primary key,
  store text not null check (store in ('Baton Rouge','Prairieville','Veterans')),
  employee_id uuid not null references public.profiles(id) on delete cascade,
  employee_name text not null default '',
  category text not null check (category in ('tasks','quality','teamwork','training')),
  kind text not null check (kind in ('strong','improve')),
  note text not null check (length(btrim(note)) between 1 and 500),
  next_step text not null default '' check (length(next_step) <= 200),
  by_id uuid not null,
  by_name text not null default '',
  created_at timestamptz not null default now(),
  void boolean not null default false,
  void_note text not null default ''
);
create index if not exists observations_emp on public.observations (employee_id, created_at desc);

-- ---------- Task verification and exceptions ----------
alter table public.task_done add column if not exists verify text check (verify in ('verified','correction','corrected'));
alter table public.task_done add column if not exists verify_note text not null default '';
alter table public.task_done add column if not exists verified_by uuid;
alter table public.task_done add column if not exists verified_name text not null default '';
alter table public.task_done add column if not exists verified_at timestamptz;

create table if not exists public.task_exceptions (
  task_id uuid not null references public.task_defs(id) on delete cascade,
  business_date date not null,
  kind text not null check (kind in ('excused','handed_off')),
  note text not null default '' check (length(note) <= 300),
  handed_to_task uuid,
  by_id uuid not null,
  by_name text not null default '',
  created_at timestamptz not null default now(),
  primary key (task_id, business_date)
);

-- ---------- Flags: an employee says a record is wrong ----------
create table if not exists public.record_flags (
  id uuid primary key,
  employee_id uuid not null references public.profiles(id) on delete cascade,
  employee_name text not null default '',
  store text not null,
  ref_type text not null check (ref_type in ('task','check','observation','training','star')),
  ref_id text not null,
  ref_label text not null default '' check (length(ref_label) <= 200),
  note text not null check (length(btrim(note)) between 1 and 500),
  status text not null default 'open' check (status in ('open','fixed','kept')),
  reply text not null default '' check (length(reply) <= 500),
  resolved_name text not null default '',
  resolved_at timestamptz,
  created_at timestamptz not null default now()
);

-- ---------- Team shout-outs (only the recognition note is shared) ----------
alter table public.gold_stars add column if not exists shoutout boolean not null default false;

alter table public.stations enable row level security;
alter table public.training enable row level security;
alter table public.quality_checks enable row level security;
alter table public.observations enable row level security;
alter table public.task_exceptions enable row level security;
alter table public.record_flags enable row level security;
revoke all on public.stations, public.training, public.quality_checks, public.observations,
              public.task_exceptions, public.record_flags from anon, authenticated;

-- =====================================================================
-- Stations
-- =====================================================================
create or replace function public.stations_list(p_store text)
returns setof public.stations language sql stable security definer set search_path = public as $$
  select * from public.stations
  where store = p_store and public.is_approved() and public.can_store(p_store)
    and (active or public.has_perm('stations.edit'))
  order by side desc, sort, name;
$$;
create or replace function public.save_station(p_id uuid, p_store text, p_side text, p_name text,
  p_opening boolean, p_closing boolean, p_active boolean)
returns uuid language plpgsql security definer set search_path = public as $$
declare s public.stations; nid uuid;
begin
  if not (public.has_perm('stations.edit') and public.can_store(p_store)) then raise exception 'not allowed'; end if;
  if length(btrim(coalesce(p_name,''))) = 0 then raise exception 'Add a station name.'; end if;
  if p_side not in ('FOH','BOH') then raise exception 'Pick FOH or BOH.'; end if;
  if exists (select 1 from public.stations where store = p_store and lower(name) = lower(btrim(p_name)) and id is distinct from p_id) then
    raise exception '% already has a station called %.', p_store, btrim(p_name);
  end if;
  if p_id is null then
    insert into public.stations (store, side, name, has_opening, has_closing, sort, active)
    values (p_store, p_side, btrim(p_name), coalesce(p_opening,true), coalesce(p_closing,true),
            coalesce((select max(sort) from public.stations where store = p_store), 0) + 1, true)
    returning id into nid;
    perform public.audit('station added', null, btrim(p_name), jsonb_build_object('store', p_store, 'side', p_side));
    return nid;
  end if;
  select * into s from public.stations where id = p_id and store = p_store;
  if s.id is null then raise exception 'not allowed'; end if;
  update public.stations set side = p_side, name = btrim(p_name), has_opening = coalesce(p_opening, has_opening),
         has_closing = coalesce(p_closing, has_closing), active = coalesce(p_active, active)
  where id = p_id;
  perform public.audit('station changed', null, btrim(p_name), jsonb_build_object('store', p_store,
          'was', jsonb_build_object('name', s.name, 'side', s.side, 'opening', s.has_opening, 'closing', s.has_closing, 'active', s.active),
          'now', jsonb_build_object('name', btrim(p_name), 'side', p_side, 'opening', p_opening, 'closing', p_closing, 'active', p_active)));
  return p_id;
end $$;

create or replace function public.set_training(p_employee uuid, p_station uuid, p_part text, p_status text, p_note text)
returns void language plpgsql security definer set search_path = public as $$
declare s public.stations; old text; e public.profiles;
begin
  select * into s from public.stations where id = p_station and active;
  if s.id is null or not public.perf_can_at(p_employee, s.store) then raise exception 'not allowed'; end if;
  if p_part not in ('shift','opening','closing') or p_status not in ('not_started','in_training','signed_off') then raise exception 'bad value'; end if;
  if (p_part = 'opening' and not s.has_opening) or (p_part = 'closing' and not s.has_closing) then
    raise exception '% has no % sign-off.', s.name, p_part;
  end if;
  select status into old from public.training where employee_id = p_employee and station_id = p_station and part = p_part;
  if old is not distinct from p_status then return; end if;   -- second tap
  insert into public.training (employee_id, station_id, part, status, note, updated_by, updated_name, updated_at)
  values (p_employee, p_station, p_part, p_status, left(coalesce(btrim(p_note),''), 300), auth.uid(), public.my_name(), now())
  on conflict (employee_id, station_id, part) do update
    set status = excluded.status, note = excluded.note, updated_by = excluded.updated_by,
        updated_name = excluded.updated_name, updated_at = excluded.updated_at;
  select * into e from public.profiles where id = p_employee;
  perform public.audit('training updated', p_employee, e.full_name, jsonb_build_object('store', s.store, 'station', s.name,
          'part', p_part, 'was', coalesce(old, 'not_started'), 'now', p_status));
  if p_status = 'signed_off' then
    perform public.perf_push(array[p_employee], '✅ Signed off: ' || s.name,
      case p_part when 'opening' then 'You''re signed off to open ' when 'closing' then 'You''re signed off to close ' else 'You''re signed off to run ' end
      || s.name || '. From ' || public.my_name() || '.', '#perf', 'train-' || s.id);
  end if;
end $$;

-- =====================================================================
-- Quality checks and observations
-- =====================================================================
create or replace function public.add_check(p_id uuid, p_employee uuid, p_store text, p_type text, p_result text,
  p_note text, p_task uuid, p_station uuid, p_date date)
returns void language plpgsql security definer set search_path = public as $$
declare d date := coalesce(p_date, public.store_today()); t public.task_defs; e public.profiles;
begin
  if exists (select 1 from public.quality_checks where id = p_id) then return; end if;   -- second tap
  if not public.perf_can_at(p_employee, p_store) then raise exception 'not allowed'; end if;
  if p_type not in ('opening','prep','close','order') then raise exception 'Pick a check.'; end if;
  if p_result not in ('passed','needs_correction','not_checked') then raise exception 'Pick a result.'; end if;
  if p_result = 'needs_correction' and length(btrim(coalesce(p_note,''))) = 0 then raise exception 'Add a short note on what needs correcting.'; end if;
  if d > public.store_today() or d < public.store_today() - 7 then raise exception 'Pick a date in the last week.'; end if;
  if p_task is not null then
    -- Only work that was this person's: assigned to them, or done by them that day.
    select * into t from public.task_defs where id = p_task and store = p_store;
    if t.id is null or not (public.task_for_user(t, p_employee)
                             or exists (select 1 from public.task_done x where x.task_id = t.id and x.done_by = p_employee)) then
      raise exception 'That task wasn''t this person''s.';
    end if;
  end if;
  if p_station is not null and not exists (select 1 from public.stations where id = p_station and store = p_store) then
    raise exception 'That station is at another store.';
  end if;
  select * into e from public.profiles where id = p_employee;
  insert into public.quality_checks (id, store, employee_id, employee_name, check_type, result, note, station_id, task_id,
                                     business_date, checked_by, checked_name)
  values (p_id, p_store, p_employee, e.full_name, p_type, p_result, left(coalesce(btrim(p_note),''), 500), p_station, p_task,
          d, auth.uid(), public.my_name());
  if p_result = 'needs_correction' then
    perform public.perf_push(array[p_employee], 'Needs correction · ' ||
      case p_type when 'opening' then 'Opening readiness' when 'prep' then 'Prep and restock' when 'close' then 'Station close' else 'Order accuracy' end,
      btrim(p_note), '#perf', 'check-' || p_id);
  end if;
end $$;

-- After a recheck: mark a Needs Correction check as Corrected.
create or replace function public.recheck_check(p_id uuid, p_note text)
returns void language plpgsql security definer set search_path = public as $$
declare q public.quality_checks;
begin
  select * into q from public.quality_checks where id = p_id;
  if q.id is null or not public.perf_can_at(q.employee_id, q.store) then raise exception 'not allowed'; end if;
  if q.result <> 'needs_correction' or q.corrected_at is not null then return; end if;
  update public.quality_checks set corrected_at = now(), corrected_name = public.my_name(),
         corrected_note = left(coalesce(btrim(p_note),''), 300) where id = p_id;
end $$;

-- Correct a check that was recorded wrong (or remove it). Audited.
create or replace function public.correct_check(p_id uuid, p_result text, p_note text)
returns void language plpgsql security definer set search_path = public as $$
declare q public.quality_checks;
begin
  select * into q from public.quality_checks where id = p_id;
  if q.id is null or not public.perf_can_at(q.employee_id, q.store) then raise exception 'not allowed'; end if;
  if length(btrim(coalesce(p_note,''))) = 0 then raise exception 'Say why you''re changing it.'; end if;
  if p_result = 'remove' then
    update public.quality_checks set void = true, void_note = left(btrim(p_note), 300) where id = p_id;
  elsif p_result in ('passed','needs_correction','not_checked') then
    update public.quality_checks set result = p_result,
           note = case when p_result = 'needs_correction' and length(btrim(note)) = 0 then left(btrim(p_note), 500) else note end,
           corrected_at = case when p_result = 'needs_correction' then corrected_at end
    where id = p_id;
  else raise exception 'bad value'; end if;
  perform public.audit('quality check corrected', q.employee_id, q.employee_name, jsonb_build_object('store', q.store,
          'check', q.check_type, 'date', q.business_date, 'was', q.result, 'now', p_result, 'why', btrim(p_note)));
end $$;

create or replace function public.add_observation(p_id uuid, p_employee uuid, p_store text, p_category text, p_kind text,
  p_note text, p_next text)
returns void language plpgsql security definer set search_path = public as $$
declare e public.profiles;
begin
  if exists (select 1 from public.observations where id = p_id) then return; end if;
  if not public.perf_can_at(p_employee, p_store) then raise exception 'not allowed'; end if;
  if p_category not in ('tasks','quality','teamwork','training') or p_kind not in ('strong','improve') then raise exception 'bad value'; end if;
  if length(btrim(coalesce(p_note,''))) = 0 then raise exception 'Say what you saw.'; end if;
  if p_kind = 'improve' and length(btrim(coalesce(p_next,''))) = 0 then raise exception 'Add one next step.'; end if;
  select * into e from public.profiles where id = p_employee;
  insert into public.observations (id, store, employee_id, employee_name, category, kind, note, next_step, by_id, by_name)
  values (p_id, p_store, p_employee, e.full_name, p_category, p_kind, left(btrim(p_note), 500), left(coalesce(btrim(p_next),''), 200),
          auth.uid(), public.my_name());
end $$;

create or replace function public.void_observation(p_id uuid, p_note text)
returns void language plpgsql security definer set search_path = public as $$
declare o public.observations;
begin
  select * into o from public.observations where id = p_id;
  if o.id is null or not public.perf_can_at(o.employee_id, o.store) then raise exception 'not allowed'; end if;
  if length(btrim(coalesce(p_note,''))) = 0 then raise exception 'Say why you''re removing it.'; end if;
  update public.observations set void = true, void_note = left(btrim(p_note), 300) where id = p_id;
  perform public.audit('observation removed', o.employee_id, o.employee_name, jsonb_build_object('store', o.store,
          'category', o.category, 'kind', o.kind, 'note', o.note, 'why', btrim(p_note)));
end $$;

-- =====================================================================
-- Tasks: verify, excuse, hand off (the closing manager's review)
-- =====================================================================
create or replace function public.verify_task(p_done uuid, p_state text, p_note text)
returns void language plpgsql security definer set search_path = public as $$
declare x public.task_done; t public.task_defs;
begin
  select * into x from public.task_done where id = p_done;
  select * into t from public.task_defs where id = x.task_id;
  if x.id is null or not public.perf_can_at(x.done_by, t.store) then raise exception 'not allowed'; end if;
  if p_state not in ('verified','correction','corrected') then raise exception 'bad value'; end if;
  if p_state = 'correction' and length(btrim(coalesce(p_note,''))) = 0 then raise exception 'Add a short note on what needs correcting.'; end if;
  if x.verify is not distinct from p_state then return; end if;   -- second tap
  update public.task_done set verify = p_state,
         verify_note = case when p_state = 'correction' then left(btrim(p_note), 300)
                            when p_state = 'corrected' then verify_note else '' end,
         verified_by = auth.uid(), verified_name = public.my_name(), verified_at = now()
  where id = p_done;
  if x.verify is not null then   -- changing an earlier decision: keep a record
    perform public.audit('task check changed', x.done_by, x.done_name, jsonb_build_object('store', t.store, 'task', t.title,
            'date', x.business_date, 'was', x.verify, 'now', p_state, 'note', coalesce(btrim(p_note),'')));
  end if;
  if p_state = 'correction' then
    perform public.perf_push(array[x.done_by], 'Needs correction · ' || t.title, btrim(p_note), '#perf', 'task-' || x.id);
  end if;
end $$;

-- Everything due at a store on a business day, done or not, for the closing manager.
create or replace function public.close_review(p_store text, p_date date default null)
returns table (task_id uuid, title text, assign_type text, assignee uuid, assignee_name text, assignee_role text,
               due_time time, for_date date, overdue boolean,
               done_id uuid, done_by uuid, done_name text, done_at timestamptz, photo_path text, note text,
               verify text, verify_note text, verified_name text, exc_kind text, exc_note text, exc_by text, can_act boolean)
language plpgsql stable security definer set search_path = public as $$
declare d date := coalesce(p_date, public.store_today());
begin
  if not (public.has_perm('perf.manage') and public.can_store(p_store)) then raise exception 'not allowed'; end if;
  return query
  select t.id, t.title, t.assign_type, t.assignee, coalesce(pa.full_name, ''), t.assignee_role, t.due_time,
         case when t.repeat = 'once' then t.start_date else d end, (t.repeat = 'once' and t.start_date < d),
         x.id, x.done_by, x.done_name, x.done_at, x.photo_path, x.note, x.verify, x.verify_note, x.verified_name,
         e.kind, e.note, e.by_name,
         case when x.id is not null then public.perf_can(x.done_by)
              when t.assign_type = 'person' then public.perf_can(t.assignee) else true end
  from public.task_defs t
  left join public.profiles pa on pa.id = t.assignee
  left join public.task_done x on x.task_id = t.id and x.business_date = case when t.repeat = 'once' then t.start_date else d end
  left join public.task_exceptions e on e.task_id = t.id and e.business_date = case when t.repeat = 'once' then t.start_date else d end
  where t.store = p_store and t.active
    and (public.task_on(t, d) or (t.repeat = 'once' and t.start_date < d and x.id is null and e.task_id is null))
  order by (x.id is not null or e.task_id is not null), t.due_time nulls last, t.title;
end $$;

create or replace function public.excuse_task(p_task uuid, p_date date, p_note text)
returns void language plpgsql security definer set search_path = public as $$
declare t public.task_defs; d date;
begin
  select * into t from public.task_defs where id = p_task;
  if t.id is null or not (public.has_perm('perf.manage') and public.can_store(t.store)) then raise exception 'not allowed'; end if;
  if t.assign_type = 'person' and not public.perf_can(t.assignee) then raise exception 'not allowed'; end if;
  if length(btrim(coalesce(p_note,''))) = 0 then raise exception 'Say why it''s excused.'; end if;
  d := case when t.repeat = 'once' then t.start_date else coalesce(p_date, public.store_today()) end;
  if exists (select 1 from public.task_done where task_id = t.id and business_date = d) then raise exception 'That task is already done.'; end if;
  insert into public.task_exceptions (task_id, business_date, kind, note, by_id, by_name)
  values (t.id, d, 'excused', left(btrim(p_note), 300), auth.uid(), public.my_name())
  on conflict (task_id, business_date) do nothing;
  perform public.audit('task excused', t.assignee, t.title, jsonb_build_object('store', t.store, 'date', d, 'why', btrim(p_note)));
end $$;

-- Hand an unfinished task to the next shift: a one-time task for the next business day,
-- to one person or the whole store. The original doesn't count against anyone.
create or replace function public.hand_off_task(p_task uuid, p_date date, p_to uuid, p_note text, p_new uuid)
returns void language plpgsql security definer set search_path = public as $$
declare t public.task_defs; d date; nd date; who uuid[];
begin
  if exists (select 1 from public.task_defs where id = p_new) then return; end if;   -- second tap
  select * into t from public.task_defs where id = p_task;
  if t.id is null or not (public.has_perm('perf.manage') and public.can_store(t.store)) then raise exception 'not allowed'; end if;
  if t.assign_type = 'person' and not public.perf_can(t.assignee) then raise exception 'not allowed'; end if;
  if p_to is not null and not public.user_can_store(p_to, t.store) then raise exception 'That person isn''t at %.', t.store; end if;
  d := case when t.repeat = 'once' then t.start_date else coalesce(p_date, public.store_today()) end;
  if exists (select 1 from public.task_done where task_id = t.id and business_date = d) then raise exception 'That task is already done.'; end if;
  nd := greatest(d, public.store_today()) + 1;
  insert into public.task_defs (id, store, title, details, assign_type, assignee, repeat, start_date, due_time, needs_photo, created_by, created_name)
  values (p_new, t.store, t.title,
          left(trim(both E'\n' from 'Handed off from ' || to_char(d, 'Dy Mon FMDD') ||
               case when length(btrim(coalesce(p_note,''))) > 0 then ': ' || btrim(p_note) else '' end || E'\n' || t.details), 1000),
          case when p_to is null then 'store' else 'person' end, p_to, 'once', nd, t.due_time, t.needs_photo,
          auth.uid(), public.my_name());
  insert into public.task_exceptions (task_id, business_date, kind, note, handed_to_task, by_id, by_name)
  values (t.id, d, 'handed_off', left(coalesce(btrim(p_note),''), 300), p_new, auth.uid(), public.my_name())
  on conflict (task_id, business_date) do nothing;
  perform public.audit('task handed off', t.assignee, t.title, jsonb_build_object('store', t.store, 'date', d,
          'to', coalesce((select full_name from public.profiles where id = p_to), 'whole store'), 'note', coalesce(btrim(p_note),'')));
  select array_agg(p.id) into who from public.profiles p
  where p.status = 'active' and p.id <> auth.uid() and (p.id = p_to or (p_to is null and public.user_can_store(p.id, t.store)));
  perform public.perf_push(who, 'Handed off · ' || t.store, t.title, '#tasks', 'task-' || p_new);
end $$;

create or replace function public.undo_task_exception(p_task uuid, p_date date)
returns void language plpgsql security definer set search_path = public as $$
declare t public.task_defs; e public.task_exceptions;
begin
  select * into t from public.task_defs where id = p_task;
  if t.id is null or not (public.has_perm('perf.manage') and public.can_store(t.store)) then raise exception 'not allowed'; end if;
  select * into e from public.task_exceptions where task_id = p_task and business_date = p_date;
  if e.task_id is null then return; end if;
  if e.handed_to_task is not null then update public.task_defs set active = false where id = e.handed_to_task; end if;
  delete from public.task_exceptions where task_id = p_task and business_date = p_date;
  perform public.audit('task exception removed', t.assignee, t.title, jsonb_build_object('store', t.store, 'date', p_date, 'was', e.kind));
end $$;

-- =====================================================================
-- Flags
-- =====================================================================
create or replace function public.flag_record(p_id uuid, p_type text, p_ref text, p_label text, p_note text)
returns void language plpgsql security definer set search_path = public as $$
declare s text; t public.task_defs; parts text[];
begin
  if exists (select 1 from public.record_flags where id = p_id) then return; end if;
  if length(btrim(coalesce(p_note,''))) = 0 then raise exception 'Say what''s wrong.'; end if;
  if p_type = 'task' then
    parts := string_to_array(p_ref, '|');
    select * into t from public.task_defs where id = parts[1]::uuid;
    if t.id is null or not (t.assignee = auth.uid()
        or exists (select 1 from public.task_done x where x.task_id = t.id and x.done_by = auth.uid())) then raise exception 'not allowed'; end if;
    s := t.store;
  elsif p_type = 'check' then select store into s from public.quality_checks where id = p_ref::uuid and employee_id = auth.uid();
  elsif p_type = 'observation' then select store into s from public.observations where id = p_ref::uuid and employee_id = auth.uid();
  elsif p_type = 'star' then select store into s from public.gold_stars where id = p_ref::uuid and employee_id = auth.uid();
  elsif p_type = 'training' then select store into s from public.stations where id = (string_to_array(p_ref, '|'))[1]::uuid;
  else raise exception 'bad value'; end if;
  if s is null or not public.can_store(s) then raise exception 'not allowed'; end if;
  insert into public.record_flags (id, employee_id, employee_name, store, ref_type, ref_id, ref_label, note)
  values (p_id, auth.uid(), public.my_name(), s, p_type, p_ref, left(coalesce(p_label,''), 200), left(btrim(p_note), 500));
  perform public.perf_push(public.perf_managers(auth.uid(), s), 'Record flagged · ' || public.my_name(),
          left(coalesce(p_label,''), 80) || ': ' || btrim(p_note), '#team', 'flag-' || p_id);
end $$;

create or replace function public.resolve_flag(p_id uuid, p_status text, p_reply text)
returns void language plpgsql security definer set search_path = public as $$
declare f public.record_flags;
begin
  select * into f from public.record_flags where id = p_id;
  if f.id is null or not public.perf_can_at(f.employee_id, f.store) then raise exception 'not allowed'; end if;
  if p_status not in ('fixed','kept') then raise exception 'bad value'; end if;
  if f.status <> 'open' then return; end if;
  if length(btrim(coalesce(p_reply,''))) = 0 then raise exception 'Add a short reply for them.'; end if;
  update public.record_flags set status = p_status, reply = left(btrim(p_reply), 500), resolved_name = public.my_name(), resolved_at = now()
  where id = p_id;
  perform public.audit('flag ' || case when p_status = 'fixed' then 'fixed' else 'reviewed, kept' end, f.employee_id, f.employee_name,
          jsonb_build_object('store', f.store, 'record', f.ref_label, 'flag', f.note, 'reply', btrim(p_reply)));
  perform public.perf_push(array[f.employee_id], case when p_status = 'fixed' then 'Your record was fixed' else 'Your flag was reviewed' end,
          btrim(p_reply), '#perf', 'flag-' || p_id);
end $$;

-- =====================================================================
-- People a manager can look at, and their open flags
-- =====================================================================
create or replace function public.perf_people()
returns table (id uuid, full_name text, role text, stores text[], open_flags int)
language sql stable security definer set search_path = public as $$
  select p.id, p.full_name, p.role, case when p.role in ('owner','gm') then array['Baton Rouge','Prairieville','Veterans'] else p.stores end,
         (select count(*) from public.record_flags f where f.employee_id = p.id and f.status = 'open')::int
  from public.profiles p
  where p.status = 'active' and public.perf_can(p.id)
  order by p.full_name;
$$;
create or replace function public.perf_flags()
returns setof public.record_flags language sql stable security definer set search_path = public as $$
  select * from public.record_flags f
  where f.status = 'open' and public.perf_can_at(f.employee_id, f.store)
  order by f.created_at;
$$;

-- =====================================================================
-- Shout-outs
-- =====================================================================
create or replace function public.share_shoutout(p_star uuid)
returns void language plpgsql security definer set search_path = public as $$
declare g public.gold_stars; who uuid[];
begin
  select * into g from public.gold_stars where id = p_star;
  if g.id is null or not (g.awarded_by = auth.uid() or (public.has_perm('stars.award') and public.can_store(g.store))) then
    raise exception 'not allowed';
  end if;
  if g.shoutout then return; end if;
  update public.gold_stars set shoutout = true where id = p_star;
  select array_agg(p.id) into who from public.profiles p
  where p.status = 'active' and p.id <> auth.uid() and p.id <> g.employee_id and public.user_can_store(p.id, g.store);
  perform public.perf_push(who, '🎉 Shout-out: ' || g.employee_name, g.reason, '#home', 'shout-' || g.id);
end $$;
-- Only the name and the recognition note are shared.
create or replace function public.team_shoutouts()
returns table (id uuid, employee_name text, store text, reason text, created_at timestamptz)
language sql stable security definer set search_path = public as $$
  select g.id, g.employee_name, g.store, g.reason, g.created_at from public.gold_stars g
  where g.shoutout and public.is_approved() and public.can_store(g.store) and g.created_at > now() - interval '14 days'
  order by g.created_at desc limit 10;
$$;

-- =====================================================================
-- The performance report
-- =====================================================================
create or replace function public.performance(p_employee uuid default null, p_period text default 'week', p_ref date default null)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare
  emp uuid := coalesce(p_employee, auth.uid());
  today date := public.store_today();
  ref date := least(coalesce(p_ref, public.store_today()), public.store_today());
  d0 date; d1 date; dl date;
  e public.profiles;
  shift_days date[]; hb_from date;
  t_rows jsonb; s_rows jsonb; q_rows jsonb; o_rows jsonb; st_rows jsonb; tr_rows jsonb; fl_rows jsonb;
  n_assigned int := 0; n_on int := 0; n_late int := 0; n_missed int := 0; n_ver int := 0; n_corr int := 0; n_open int := 0;
  n_shared int := 0; n_shared_corr int := 0;
  q_total int := 0; q_pass int := 0; q_corr int := 0;
  o_imp jsonb := '{}'; o_str jsonb := '{}';
  n_stars int := 0; n_stars_all int := 0;
  tr_signed int := 0; tr_prog int := 0; tr_total int := 0;
  issues int; st_tasks text; st_quality text; st_team text; st_train text;
  nx_tasks text; nx_quality text; nx_team text; nx_train text;
  top_title text; top_n int; top_due time;
begin
  if auth.uid() is null or not public.is_approved() then raise exception 'not allowed'; end if;
  if emp <> auth.uid() and not public.perf_can(emp) then raise exception 'not allowed'; end if;
  select * into e from public.profiles where id = emp;
  if p_period = 'month' then
    d0 := date_trunc('month', ref)::date; d1 := (date_trunc('month', ref) + interval '1 month')::date - 1;
  else
    d0 := ref - (extract(isodow from ref)::int - 1); d1 := d0 + 6;
  end if;
  dl := least(d1, today);

  -- Days this person was on the Homebase schedule (only where Homebase still has that day).
  if to_regclass('public.shifts') is not null then
    execute $q$ select min(((start_at at time zone 'America/Chicago') - interval '4 hours')::date) from public.shifts $q$ into hb_from;
    execute $q$ select array_agg(distinct ((start_at at time zone 'America/Chicago') - interval '4 hours')::date)
                from public.shifts where user_id = $1 and not is_open $q$ into shift_days using emp;
  end if;

  -- Tasks assigned to this person by name.
  with days as (select g::date d from generate_series(d0, dl, interval '1 day') g),
  occ as (
    select t.id task_id, t.title, t.due_time, dd.d, x.id done_id, x.done_at, x.verify, x.verify_note, x.verified_name,
           ((case when t.due_time is null then (dd.d + 1)::timestamp + interval '4 hours' else dd.d + t.due_time end)
             at time zone 'America/Chicago') deadline
    from public.task_defs t
    join days dd on public.task_on(t, dd.d)
    left join public.task_done x on x.task_id = t.id and x.business_date = dd.d
    left join public.task_exceptions ex on ex.task_id = t.id and ex.business_date = dd.d
    where t.assign_type = 'person' and t.assignee = emp and ex.task_id is null
      and (t.active or x.id is not null)
      and (shift_days is null or hb_from is null or dd.d < hb_from or dd.d = any (shift_days))
  ),
  sc as (
    select *, case when done_id is not null and done_at <= deadline then 'on_time'
                   when done_id is not null then 'late'
                   when deadline < now() then 'missed' else 'open' end outcome
    from occ
  )
  select count(*) filter (where outcome <> 'open'), count(*) filter (where outcome = 'on_time'),
         count(*) filter (where outcome = 'late'), count(*) filter (where outcome = 'missed'),
         count(*) filter (where verify = 'verified'), count(*) filter (where verify in ('correction','corrected')),
         count(*) filter (where outcome = 'open'),
         coalesce(jsonb_agg(jsonb_build_object('ref', task_id::text || '|' || d, 'title', title, 'date', d, 'due', to_char(due_time, 'FMHH12:MI AM'),
                  'outcome', outcome, 'done_at', done_at, 'verify', verify, 'verify_note', verify_note, 'verified_by', verified_name)
                  order by d desc, due_time nulls last), '[]')
  into n_assigned, n_on, n_late, n_missed, n_ver, n_corr, n_open, t_rows
  from sc;

  -- The most common problem task, for the next step.
  with days as (select g::date d from generate_series(d0, dl, interval '1 day') g)
  select t.title, count(*), t.due_time into top_title, top_n, top_due
  from public.task_defs t join days dd on public.task_on(t, dd.d)
  left join public.task_done x on x.task_id = t.id and x.business_date = dd.d
  left join public.task_exceptions ex on ex.task_id = t.id and ex.business_date = dd.d
  where t.assign_type = 'person' and t.assignee = emp and ex.task_id is null and (t.active or x.id is not null)
    and (shift_days is null or hb_from is null or dd.d < hb_from or dd.d = any (shift_days))
    and ((x.id is null and ((case when t.due_time is null then (dd.d + 1)::timestamp + interval '4 hours' else dd.d + t.due_time end)
                             at time zone 'America/Chicago') < now())
         or (x.id is not null and x.done_at > ((case when t.due_time is null then (dd.d + 1)::timestamp + interval '4 hours' else dd.d + t.due_time end)
                             at time zone 'America/Chicago'))
         or x.verify in ('correction','corrected'))
  group by t.title, t.due_time order by count(*) desc, max(dd.d) desc limit 1;

  -- Shared tasks (a role or the whole store) count only when this person did them.
  select count(*), count(*) filter (where x.verify in ('correction','corrected')),
         coalesce(jsonb_agg(jsonb_build_object('ref', t.id::text || '|' || x.business_date, 'title', t.title, 'date', x.business_date,
                  'done_at', x.done_at, 'verify', x.verify, 'verify_note', x.verify_note, 'verified_by', x.verified_name)
                  order by x.business_date desc), '[]')
  into n_shared, n_shared_corr, s_rows
  from public.task_done x join public.task_defs t on t.id = x.task_id
  where x.done_by = emp and t.assign_type <> 'person' and x.business_date between d0 and d1;
  n_corr := n_corr + n_shared_corr;

  -- Quality checks on this person's work.
  select count(*) filter (where result <> 'not_checked'), count(*) filter (where result = 'passed'),
         count(*) filter (where result = 'needs_correction'),
         coalesce(jsonb_agg(jsonb_build_object('id', q.id, 'type', q.check_type, 'result', q.result, 'note', q.note, 'date', q.business_date,
                  'by', q.checked_name, 'station', s.name, 'task', t.title, 'corrected_at', q.corrected_at, 'corrected_by', q.corrected_name,
                  'corrected_note', q.corrected_note) order by q.business_date desc, q.created_at desc), '[]')
  into q_total, q_pass, q_corr, q_rows
  from public.quality_checks q left join public.stations s on s.id = q.station_id left join public.task_defs t on t.id = q.task_id
  where q.employee_id = emp and not q.void and q.business_date between d0 and d1;

  -- Observations.
  select coalesce(jsonb_agg(jsonb_build_object('id', id, 'category', category, 'kind', kind, 'note', note, 'next', next_step,
                  'by', by_name, 'at', created_at) order by created_at desc), '[]'),
         coalesce(jsonb_object_agg(category, n) filter (where kind = 'improve'), '{}'),
         coalesce(jsonb_object_agg(category, n) filter (where kind = 'strong'), '{}')
  into o_rows, o_imp, o_str
  from (select o.*, count(*) over (partition by category, kind) n from public.observations o
        where employee_id = emp and not void
          and ((created_at at time zone 'America/Chicago') - interval '4 hours')::date between d0 and d1) z;

  -- Gold Stars (recognition).
  select count(*), coalesce(jsonb_agg(jsonb_build_object('id', id, 'reason', reason, 'by', awarded_name, 'at', created_at, 'store', store)
                  order by created_at desc), '[]')
  into n_stars, st_rows
  from public.gold_stars where employee_id = emp
    and ((created_at at time zone 'America/Chicago') - interval '4 hours')::date between d0 and d1;
  select count(*) into n_stars_all from public.gold_stars where employee_id = emp;

  -- Training: current progress at every station at their stores.
  select count(*) filter (where z.st = 'signed_off'), count(*) filter (where z.st = 'in_training'), count(*),
         coalesce(jsonb_agg(jsonb_build_object('ref', z.sid::text || '|' || z.part, 'station', z.sid, 'name', z.name, 'side', z.side,
                  'store', z.store, 'part', z.part, 'status', z.st, 'by', z.by, 'at', z.at, 'note', z.note)
                  order by z.store, z.side desc, z.sort, z.name, z.po), '[]')
  into tr_signed, tr_prog, tr_total, tr_rows
  from (select s.id sid, s.name, s.side, s.store, s.sort, p.part, p.po, coalesce(tr.status, 'not_started') st,
               tr.updated_name by, tr.updated_at at, coalesce(tr.note, '') note
        from public.stations s
        cross join (values ('shift',1), ('opening',2), ('closing',3)) p(part, po)
        left join public.training tr on tr.employee_id = emp and tr.station_id = s.id and tr.part = p.part
        where s.active and (e.role in ('owner','gm') or s.store = any (e.stores))
          and (p.part = 'shift' or (p.part = 'opening' and s.has_opening) or (p.part = 'closing' and s.has_closing))) z;

  -- Their own open and answered flags.
  select coalesce(jsonb_agg(jsonb_build_object('id', id, 'ref_type', ref_type, 'ref_id', ref_id, 'label', ref_label, 'note', note,
                  'status', status, 'reply', reply, 'by', resolved_name, 'at', created_at) order by created_at desc), '[]')
  into fl_rows
  from public.record_flags where employee_id = emp and (status = 'open' or resolved_at > now() - interval '30 days');

  -- ----- Statuses -----
  -- Getting Started: not enough to go on. Needs Attention: a repeated issue (2 or more).
  -- Strong: no issues, and at least one documented example of strong work. Otherwise On Track.
  issues := n_late + n_missed + n_corr + coalesce((o_imp->>'tasks')::int, 0);
  st_tasks := case when issues >= 2 then 'needs_attention'
                   when n_assigned + n_shared < 3 then 'getting_started'
                   when issues = 0 and coalesce((o_str->>'tasks')::int, 0) >= 1 then 'strong'
                   else 'on_track' end;
  if issues >= 1 then
    select o->>'next' into nx_tasks from jsonb_array_elements(o_rows) o
    where o->>'category' = 'tasks' and o->>'kind' = 'improve' and o->>'next' <> '' limit 1;
    if nx_tasks is null and top_title is not null then
      nx_tasks := 'Finish "' || top_title || '" ' ||
                  case when top_due is null then 'before the end of your shift' else 'by ' || to_char(top_due, 'FMHH12:MI AM') end || '.';
    end if;
    if nx_tasks is null then
      select 'Fix what your manager noted on "' || (r->>'title') || '": ' || (r->>'verify_note')
      into nx_tasks from jsonb_array_elements(t_rows || s_rows) r where r->>'verify' = 'correction' limit 1;
    end if;
  end if;

  st_quality := case when q_corr + coalesce((o_imp->>'quality')::int, 0) >= 2 then 'needs_attention'
                     when q_total < 2 and q_corr = 0 then 'getting_started'
                     when q_corr = 0 and coalesce((o_imp->>'quality')::int, 0) = 0 and coalesce((o_str->>'quality')::int, 0) >= 1 then 'strong'
                     else 'on_track' end;
  if q_corr + coalesce((o_imp->>'quality')::int, 0) >= 1 then
    select o->>'next' into nx_quality from jsonb_array_elements(o_rows) o
    where o->>'category' = 'quality' and o->>'kind' = 'improve' and o->>'next' <> '' limit 1;
    if nx_quality is null then
      select case r->>'type' when 'opening' then 'Opening readiness' when 'prep' then 'Prep and restock'
                             when 'close' then 'Station close' else 'Order accuracy' end || ': ' || (r->>'note')
      into nx_quality from jsonb_array_elements(q_rows) r where r->>'result' = 'needs_correction' limit 1;
    end if;
  end if;

  st_team := case when coalesce((o_imp->>'teamwork')::int, 0) >= 2 then 'needs_attention'
                  when coalesce((o_imp->>'teamwork')::int, 0) = 0 and coalesce((o_str->>'teamwork')::int, 0) + n_stars >= 1 then 'strong'
                  when coalesce((o_imp->>'teamwork')::int, 0) = 0 then 'getting_started'
                  else 'on_track' end;
  if coalesce((o_imp->>'teamwork')::int, 0) >= 1 then
    select coalesce(nullif(o->>'next', ''), o->>'note') into nx_team from jsonb_array_elements(o_rows) o
    where o->>'category' = 'teamwork' and o->>'kind' = 'improve' limit 1;
  end if;

  st_train := case when coalesce((o_imp->>'training')::int, 0) >= 2 then 'needs_attention'
                   when tr_signed = 0 and tr_prog = 0 and coalesce((o_str->>'training')::int, 0) = 0 then 'getting_started'
                   when coalesce((o_imp->>'training')::int, 0) = 0 and coalesce((o_str->>'training')::int, 0) >= 1 then 'strong'
                   else 'on_track' end;
  if coalesce((o_imp->>'training')::int, 0) >= 1 then
    select coalesce(nullif(o->>'next', ''), o->>'note') into nx_train from jsonb_array_elements(o_rows) o
    where o->>'category' = 'training' and o->>'kind' = 'improve' limit 1;
  end if;

  return jsonb_build_object(
    'employee', jsonb_build_object('id', e.id, 'name', e.full_name, 'role', e.role, 'stores', e.stores),
    'period', p_period, 'from', d0, 'to', d1, 'through', dl,
    'tasks', jsonb_build_object('status', st_tasks, 'next', nx_tasks, 'assigned', n_assigned, 'on_time', n_on, 'late', n_late,
             'missed', n_missed, 'open', n_open, 'verified', n_ver, 'corrections', n_corr, 'shared', n_shared,
             'rows', t_rows, 'shared_rows', s_rows),
    'quality', jsonb_build_object('status', st_quality, 'next', nx_quality, 'checked', q_total, 'passed', q_pass,
             'needs_correction', q_corr, 'rows', q_rows),
    'teamwork', jsonb_build_object('status', st_team, 'next', nx_team),
    'training', jsonb_build_object('status', st_train, 'next', nx_train, 'signed_off', tr_signed, 'in_training', tr_prog,
             'total', tr_total, 'rows', tr_rows),
    'observations', o_rows,
    'stars', jsonb_build_object('count', n_stars, 'all_time', n_stars_all, 'rows', st_rows),
    'flags', fl_rows,
    'can_manage', emp <> auth.uid());
end $$;

-- ---------- Function access ----------
do $$
declare f text;
begin
  foreach f in array array[
    'perf_can(uuid)', 'perf_can_at(uuid,text)', 'stations_list(text)', 'save_station(uuid,text,text,text,boolean,boolean,boolean)',
    'set_training(uuid,uuid,text,text,text)', 'add_check(uuid,uuid,text,text,text,text,uuid,uuid,date)', 'recheck_check(uuid,text)',
    'correct_check(uuid,text,text)', 'add_observation(uuid,uuid,text,text,text,text,text)', 'void_observation(uuid,text)',
    'verify_task(uuid,text,text)', 'close_review(text,date)', 'excuse_task(uuid,date,text)', 'hand_off_task(uuid,date,uuid,text,uuid)',
    'undo_task_exception(uuid,date)', 'flag_record(uuid,text,text,text,text)', 'resolve_flag(uuid,text,text)', 'perf_people()',
    'perf_flags()', 'share_shoutout(uuid)', 'team_shoutouts()', 'performance(uuid,text,date)']
  loop
    execute format('revoke execute on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;
revoke execute on function public.my_name() from public, anon;
grant execute on function public.my_name() to authenticated;

-- The server function (notifications, Homebase) reads tables as service_role.
grant all on all tables in schema public to service_role;
grant all on all sequences in schema public to service_role;
