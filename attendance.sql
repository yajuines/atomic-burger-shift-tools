-- Attendance and accountability. Run once in Supabase → SQL Editor (safe to run again).
-- Needs: rbac.sql, notify.sql, homebase.sql, writeups.sql, roles.sql.
-- Covers Baton Rouge and Prairieville only.

-- ============ Permissions ============
insert into public.permissions (perm, label, sort) values
  ('attendance.manage', 'Confirm arrivals and record attendance incidents', 160),
  ('attendance.admin',  'Excuse or correct attendance and set discipline levels', 170)
on conflict (perm) do update set label = excluded.label, sort = excluded.sort;

insert into public.role_permissions (role, perm) values
  ('owner','attendance.manage'),('owner','attendance.admin'),
  ('gm','attendance.manage'),('gm','attendance.admin'),
  ('lead_manager','attendance.manage'),
  ('shift_manager','attendance.manage')
on conflict do nothing;

-- ============ Rules ============
create table if not exists public.attendance_settings (
  id int primary key default 1 check (id = 1),
  grace_minutes int not null default 5 check (grace_minutes between 0 and 30),
  tardy_review_count int not null default 3 check (tardy_review_count between 1 and 10),
  thresholds jsonb not null default '[{"points":4,"label":"Coaching"},{"points":6,"label":"Written warning"},{"points":8,"label":"Final warning"},{"points":10,"label":"Termination review"}]'::jsonb,
  updated_by uuid, updated_by_name text, updated_at timestamptz
);
insert into public.attendance_settings (id) values (1) on conflict do nothing;
alter table public.attendance_settings enable row level security;
drop policy if exists att_settings_read on public.attendance_settings;
create policy att_settings_read on public.attendance_settings for select to authenticated using (public.is_approved());
revoke all on public.attendance_settings from anon, authenticated;
grant select on public.attendance_settings to authenticated;

create or replace function public.att_points(k text) returns int language sql immutable as $$
  select case k when 'tardy_notified' then 1 when 'tardy' then 2 when 'early_departure' then 2
                when 'absence_notified' then 3 when 'ncns' then 6 else 0 end;
$$;
create or replace function public.att_days(k text) returns int language sql immutable as $$
  select case k when 'tardy_notified' then 30 when 'tardy' then 30 when 'early_departure' then 30
                when 'absence_notified' then 60 when 'ncns' then 90 else 0 end;
$$;
create or replace function public.att_cat(k text) returns text language sql immutable as $$
  select case when k in ('tardy','tardy_notified') then 'tardy' when k = 'early_departure' then 'early' else 'absence' end;
$$;
create or replace function public.att_label(k text) returns text language sql immutable as $$
  select case k when 'tardy_notified' then 'Tardy (called ahead)' when 'tardy' then 'Tardy (no notice)'
                when 'early_departure' then 'Left early (not approved)' when 'absence_notified' then 'Absence (called out)'
                when 'ncns' then 'No-call, no-show' else 'Excused absence' end;
$$;

-- ============ Incidents ============
create table if not exists public.attendance_incidents (
  id uuid primary key,                       -- made by the phone, so a double tap can't save twice
  employee_id uuid not null references public.profiles(id),
  employee_name text not null default '',
  store text not null check (store in ('Baton Rouge','Prairieville')),
  shift_id bigint,
  shift_start timestamptz, shift_end timestamptz,
  business_date date not null,
  kind text not null check (kind in ('tardy_notified','tardy','early_departure','absence_notified','ncns','excused')),
  category text not null,
  status text not null check (status in ('pending','confirmed','on_time','excused','reversed')),
  points int not null default 0,
  expires_at timestamptz,
  eta timestamptz, reason text check (length(reason) <= 500), notified_at timestamptz,
  arrived_at timestamptz, minutes_late int,
  note text check (length(note) <= 1000),
  reported_by uuid, reported_by_name text not null default '',
  confirmed_by uuid, confirmed_by_name text, confirmed_at timestamptz,
  writeup_id uuid,
  created_at timestamptz not null default now()
);
-- One record per person, shift (or day) and type, unless it was reversed.
create unique index if not exists att_one_per_incident on public.attendance_incidents
  (employee_id, coalesce(shift_id, -((business_date - date '2000-01-01')::bigint)), category) where status <> 'reversed';
create index if not exists att_store_date on public.attendance_incidents (store, business_date desc);
create index if not exists att_emp on public.attendance_incidents (employee_id, business_date desc);
alter table public.attendance_incidents enable row level security;
drop policy if exists att_read on public.attendance_incidents;
create policy att_read on public.attendance_incidents for select to authenticated using (
  public.is_approved() and (employee_id = auth.uid() or (public.has_perm('attendance.manage') and public.can_store(store)))
);
revoke all on public.attendance_incidents from anon, authenticated;
grant select on public.attendance_incidents to authenticated;

-- Private history of every correction (GM and Owner only).
create table if not exists public.attendance_history (
  id bigint generated always as identity primary key,
  incident_id uuid not null, store text not null,
  at timestamptz not null default now(),
  actor_id uuid, actor_name text not null default '',
  action text not null, note text,
  before jsonb, after jsonb
);
alter table public.attendance_history enable row level security;
drop policy if exists att_hist_read on public.attendance_history;
create policy att_hist_read on public.attendance_history for select to authenticated using (
  public.has_perm('attendance.admin') and public.can_store(store)
);
revoke all on public.attendance_history from anon, authenticated;
grant select on public.attendance_history to authenticated;

-- Discipline alerts. Only a GM or Owner closes one.
create table if not exists public.attendance_alerts (
  id bigint generated always as identity primary key,
  employee_id uuid not null references public.profiles(id),
  employee_name text not null default '',
  store text not null,
  kind text not null,
  label text not null,
  points_at int not null default 0,
  status text not null default 'open' check (status in ('open','reviewed')),
  created_at timestamptz not null default now(),
  reviewed_by uuid, reviewed_by_name text, reviewed_at timestamptz,
  decision text, note text
);
alter table public.attendance_alerts add column if not exists incident_id uuid;
alter table public.attendance_alerts drop constraint if exists attendance_alerts_kind_check;
alter table public.attendance_alerts add constraint attendance_alerts_kind_check check (kind in ('threshold','tardy_review','ncns'));
create unique index if not exists att_alert_one_per_incident on public.attendance_alerts (incident_id) where incident_id is not null;
alter table public.attendance_alerts enable row level security;
drop policy if exists att_alert_read on public.attendance_alerts;
create policy att_alert_read on public.attendance_alerts for select to authenticated using (
  public.has_perm('attendance.manage') and public.can_store(store) and employee_id <> auth.uid()
);
revoke all on public.attendance_alerts from anon, authenticated;
grant select on public.attendance_alerts to authenticated;

-- ============ Helpers ============
create or replace function public.att_active_points(p_emp uuid)
returns int language sql stable security definer set search_path = public as $$
  select coalesce(sum(points), 0)::int from public.attendance_incidents
  where employee_id = p_emp and status = 'confirmed' and expires_at > now();
$$;
revoke execute on function public.att_active_points(uuid) from public, anon, authenticated;

create or replace function public.att_managers(p_store text, p_skip uuid)
returns uuid[] language sql stable security definer set search_path = public as $$
  select array_agg(id) from public.profiles
  where status = 'active' and id <> p_skip
    and public.user_has_perm(id, 'attendance.manage') and public.user_can_store(id, p_store);
$$;
revoke execute on function public.att_managers(text, uuid) from public, anon, authenticated;

-- Raises alerts when someone reaches a discipline level or has too many tardies in 30 days.
create or replace function public.att_check(p_emp uuid, p_store text)
returns void language plpgsql security definer set search_path = public as $$
declare s public.attendance_settings; pts int; since timestamptz; t jsonb; n int; nm text; who uuid[];
begin
  select * into s from public.attendance_settings where id = 1;
  select full_name into nm from public.profiles where id = p_emp;
  pts := public.att_active_points(p_emp);
  select min(coalesce(shift_start, business_date::timestamptz)) into since from public.attendance_incidents
   where employee_id = p_emp and status = 'confirmed' and expires_at > now();
  who := array(select id from public.profiles where status = 'active' and role in ('owner','gm'))
         || coalesce(public.att_managers(p_store, p_emp), '{}');
  -- A no-call, no-show means termination: raise an urgent alert for the GM to confirm.
  insert into public.attendance_alerts (employee_id, employee_name, store, kind, label, points_at, incident_id)
  select p_emp, coalesce(nm,''), i.store, 'ncns', 'Termination: no-call, no-show on ' || to_char(i.business_date, 'Mon FMDD'), pts, i.id
  from public.attendance_incidents i
  where i.employee_id = p_emp and i.kind = 'ncns' and i.status = 'confirmed'
    and not exists (select 1 from public.attendance_alerts a where a.incident_id = i.id);
  if found then
    perform public.push_send(who, 'URGENT: ' || coalesce(nm,'') || ' no-call, no-show',
      'Policy is termination. Open the alert to confirm and deactivate their account.', '/#attendance', 'att-ncns');
  end if;
  for t in select * from jsonb_array_elements(s.thresholds) order by (value->>'points')::int loop
    if pts >= (t->>'points')::int and not exists (
         select 1 from public.attendance_alerts a where a.employee_id = p_emp and a.kind = 'threshold'
           and a.label = t->>'label' and (a.status = 'open' or a.created_at >= since)) then
      insert into public.attendance_alerts (employee_id, employee_name, store, kind, label, points_at)
      values (p_emp, coalesce(nm,''), p_store, 'threshold', t->>'label', pts);
      perform public.push_send(who, 'Attendance: ' || coalesce(nm,'') || ' reached ' || (t->>'label'),
        pts || ' active points at ' || p_store || '. GM review is needed before any final decision.', '/#attendance', 'att-alert');
    end if;
  end loop;
  select count(*), min(shift_start) into n, since from public.attendance_incidents
   where employee_id = p_emp and category = 'tardy' and status = 'confirmed' and coalesce(shift_start, business_date::timestamptz) > now() - interval '30 days';
  if n >= s.tardy_review_count and not exists (
       select 1 from public.attendance_alerts a where a.employee_id = p_emp and a.kind = 'tardy_review'
         and (a.status = 'open' or a.created_at >= since)) then
    insert into public.attendance_alerts (employee_id, employee_name, store, kind, label, points_at)
    values (p_emp, coalesce(nm,''), p_store, 'tardy_review', 'Attendance review (' || n || ' tardies in 30 days)', pts);
    perform public.push_send(who, 'Attendance review: ' || coalesce(nm,''),
      n || ' confirmed tardies in 30 days at ' || p_store || '. A formal review is due.', '/#attendance', 'att-alert');
  end if;
end $$;
revoke execute on function public.att_check(uuid, text) from public, anon, authenticated;

-- Files a documented write-up for a confirmed incident (visible to management, not the employee).
create or replace function public.att_writeup(i public.attendance_incidents)
returns uuid language plpgsql security definer set search_path = public as $$
declare wid uuid := gen_random_uuid();
begin
  if i.points = 0 then return null; end if;
  insert into public.writeups (id, employee_id, employee_name, store, incident_date, category, description, status, created_by, created_by_name)
  values (wid, i.employee_id, i.employee_name, i.store, i.business_date, 'Attendance or tardiness',
          public.att_label(i.kind) || ' · ' || i.points || ' point' || case when i.points = 1 then '' else 's' end
          || coalesce(' · ' || i.minutes_late || ' min late', '') || coalesce(' · Reason: ' || i.reason, '') || coalesce(' · Note: ' || i.note, ''),
          'documented', auth.uid(), public.my_name());
  return wid;
end $$;
revoke execute on function public.att_writeup(public.attendance_incidents) from public, anon, authenticated;

-- ============ Employee: I'm running late ============
create or replace function public.my_shift_today()
returns table (id bigint, store text, start_at timestamptz, end_at timestamptz, role text, late_id uuid, late_status text, eta timestamptz)
language sql stable security definer set search_path = public as $$
  select s.id, s.store, s.start_at, s.end_at, s.role, i.id, i.status, i.eta
  from public.shifts s
  left join public.attendance_incidents i on i.shift_id = s.id and i.employee_id = s.user_id and i.category = 'tardy' and i.status <> 'reversed'
  where s.user_id = auth.uid() and s.end_at > now()
    and ((s.start_at at time zone 'America/Chicago') - interval '4 hours')::date = public.store_today()
  order by s.start_at limit 1;
$$;
grant execute on function public.my_shift_today() to authenticated;

create or replace function public.running_late(p_id uuid, p_eta timestamptz, p_reason text)
returns uuid language plpgsql security definer set search_path = public as $$
declare sh public.shifts; me public.profiles; ex public.attendance_incidents; who uuid[]; mins int;
begin
  select * into me from public.profiles where id = auth.uid() and status = 'active';
  if me.id is null then raise exception 'Your account is not active.'; end if;
  if coalesce(trim(p_reason), '') = '' then raise exception 'Add a reason.'; end if;
  select s.* into sh from public.shifts s where s.user_id = me.id and s.end_at > now()
    and ((s.start_at at time zone 'America/Chicago') - interval '4 hours')::date = public.store_today()
    order by s.start_at limit 1;
  if sh.id is null then raise exception 'You don''t have a shift on the schedule today.'; end if;
  if sh.store not in ('Baton Rouge','Prairieville') then raise exception 'Late notices aren''t set up for this store yet.'; end if;
  if p_eta is null or p_eta < now() - interval '5 minutes' or p_eta > sh.end_at then raise exception 'Pick an arrival time before your shift ends.'; end if;

  select * into ex from public.attendance_incidents where id = p_id
     or (employee_id = me.id and shift_id = sh.id and category = 'tardy' and status <> 'reversed') limit 1;
  if ex.id is not null then
    if ex.status = 'pending' then
      update public.attendance_incidents set eta = p_eta, reason = trim(p_reason) where id = ex.id;
    end if;
    return ex.id;
  end if;

  insert into public.attendance_incidents (id, employee_id, employee_name, store, shift_id, shift_start, shift_end, business_date,
     kind, category, status, eta, reason, notified_at, reported_by, reported_by_name)
  values (p_id, me.id, me.full_name, sh.store, sh.id, sh.start_at, sh.end_at, public.store_today(),
     'tardy_notified', 'tardy', 'pending', p_eta, trim(p_reason), now(), me.id, me.full_name);

  -- Who to tell: the manager on shift now, else the next manager in today, else the GM/Owner.
  select array_agg(distinct s.user_id) into who from public.shifts s
   where s.store = sh.store and s.user_id is not null and s.user_id <> me.id
     and s.start_at <= now() and s.end_at > now() and public.user_has_perm(s.user_id, 'attendance.manage');
  if who is null then
    select array_agg(distinct s.user_id) into who from public.shifts s
     where s.store = sh.store and s.user_id is not null and s.user_id <> me.id and public.user_has_perm(s.user_id, 'attendance.manage')
       and s.start_at = (select min(x.start_at) from public.shifts x where x.store = sh.store and x.user_id is not null and x.user_id <> me.id
                           and x.start_at > now() and x.start_at < now() + interval '16 hours' and public.user_has_perm(x.user_id, 'attendance.manage'));
  end if;
  if who is null then
    select array_agg(id) into who from public.profiles where status = 'active' and role = 'gm';
  end if;
  if who is null then
    select array_agg(id) into who from public.profiles where status = 'active' and role = 'owner';
  end if;
  mins := greatest(0, ceil(extract(epoch from (p_eta - sh.start_at)) / 60)::int);
  perform public.push_send(who, 'Running late: ' || me.full_name,
    sh.store || ' · ETA ' || to_char(p_eta at time zone 'America/Chicago', 'FMHH12:MI AM')
    || case when mins > 0 then ' (' || mins || ' min after start)' else '' end || ' · ' || trim(p_reason), '/#attendance', 'att-late-' || sh.id);
  perform public.audit('running late', me.id, me.full_name, jsonb_build_object('store', sh.store, 'shift', sh.id));
  return p_id;
end $$;
grant execute on function public.running_late(uuid, timestamptz, text) to authenticated;

-- ============ Managers ============
create or replace function public.att_can_manage(p_emp uuid, p_store text)
returns boolean language sql stable security definer set search_path = public as $$
  select public.has_perm('attendance.manage') and public.can_store(p_store) and p_emp <> auth.uid()
     and exists (select 1 from public.profiles t where t.id = p_emp and (public.is_admin() or public.rank_of(t.role) < public.rank_of(public.my_role())));
$$;
revoke execute on function public.att_can_manage(uuid, text) from public, anon;
grant execute on function public.att_can_manage(uuid, text) to authenticated;

-- Today's schedule at a store with any attendance record for each shift.
create or replace function public.attendance_today(p_store text, p_date date default null)
returns table (shift_id bigint, user_id uuid, employee_name text, role text, start_at timestamptz, end_at timestamptz,
               incident_id uuid, kind text, status text, points int, eta timestamptz, reason text, arrived_at timestamptz, minutes_late int)
language sql stable security definer set search_path = public as $$
  select s.id, s.user_id, coalesce(p.full_name, s.employee_name), s.role, s.start_at, s.end_at,
         i.id, i.kind, i.status, i.points, i.eta, i.reason, i.arrived_at, i.minutes_late
  from public.shifts s
  left join public.profiles p on p.id = s.user_id
  left join lateral (select * from public.attendance_incidents x where x.shift_id = s.id and x.employee_id = s.user_id and x.status <> 'reversed'
                     order by (x.status = 'pending') desc, x.created_at desc limit 1) i on true
  where public.has_perm('attendance.manage') and public.can_store(p_store) and p_store in ('Baton Rouge','Prairieville')
    and s.store = p_store and not s.is_open
    and ((s.start_at at time zone 'America/Chicago') - interval '4 hours')::date = coalesce(p_date, public.store_today())
  order by s.start_at, 3;
$$;
grant execute on function public.attendance_today(text, date) to authenticated;

-- Confirm when someone actually arrived. On time (within the grace period) = no points.
create or replace function public.confirm_arrival(p_id uuid, p_arrived timestamptz, p_note text default null)
returns public.attendance_incidents language plpgsql security definer set search_path = public as $$
declare i public.attendance_incidents; g int; mins int;
begin
  select * into i from public.attendance_incidents where id = p_id for update;
  if i.id is null then raise exception 'That record was not found.'; end if;
  if not public.att_can_manage(i.employee_id, i.store) then raise exception 'You can''t confirm attendance for this person.'; end if;
  if i.status <> 'pending' then raise exception 'This arrival was already confirmed.'; end if;
  if p_arrived is null or p_arrived > now() + interval '5 minutes' then raise exception 'Pick the time they arrived.'; end if;
  select grace_minutes into g from public.attendance_settings where id = 1;
  mins := greatest(0, floor(extract(epoch from (p_arrived - i.shift_start)) / 60)::int);
  if mins <= g then
    update public.attendance_incidents set status = 'on_time', points = 0, arrived_at = p_arrived, minutes_late = mins,
      note = nullif(trim(coalesce(p_note,'')), ''), confirmed_by = auth.uid(), confirmed_by_name = public.my_name(), confirmed_at = now()
    where id = p_id returning * into i;
  else
    update public.attendance_incidents set status = 'confirmed', points = public.att_points(kind), arrived_at = p_arrived, minutes_late = mins,
      expires_at = coalesce(shift_start, now()) + make_interval(days => public.att_days(kind)),
      note = nullif(trim(coalesce(p_note,'')), ''), confirmed_by = auth.uid(), confirmed_by_name = public.my_name(), confirmed_at = now()
    where id = p_id returning * into i;
    update public.attendance_incidents set writeup_id = public.att_writeup(i) where id = p_id returning * into i;
    perform public.att_check(i.employee_id, i.store);
  end if;
  perform public.audit('attendance confirmed', i.employee_id, i.employee_name, jsonb_build_object('store', i.store, 'status', i.status, 'minutes_late', mins));
  return i;
end $$;
grant execute on function public.confirm_arrival(uuid, timestamptz, text) to authenticated;

-- Record an incident by hand (late without notice, left early, called out, no-call no-show, excused).
create or replace function public.record_incident(p_id uuid, p_employee uuid, p_store text, p_date date, p_kind text,
   p_shift_id bigint default null, p_arrived timestamptz default null, p_note text default null)
returns public.attendance_incidents language plpgsql security definer set search_path = public as $$
declare i public.attendance_incidents; sh public.shifts; t public.profiles; mins int; g int;
begin
  select * into i from public.attendance_incidents where id = p_id;
  if i.id is not null then return i; end if;   -- second tap
  if p_store not in ('Baton Rouge','Prairieville') then raise exception 'Attendance covers Baton Rouge and Prairieville only.'; end if;
  if not public.att_can_manage(p_employee, p_store) then raise exception 'You can''t record attendance for this person.'; end if;
  if p_kind not in ('tardy_notified','tardy','early_departure','absence_notified','ncns','excused') then raise exception 'Pick what happened.'; end if;
  if p_kind = 'excused' and not public.has_perm('attendance.admin') then raise exception 'Only a GM can excuse an absence.'; end if;
  if p_date is null or p_date > public.store_today() or p_date < public.store_today() - 14 then raise exception 'Pick a date in the last two weeks.'; end if;
  select * into t from public.profiles where id = p_employee;
  if p_shift_id is not null then
    select * into sh from public.shifts where id = p_shift_id and user_id = p_employee and store = p_store;
    if sh.id is null then raise exception 'That shift doesn''t match this person and store.'; end if;
  end if;
  if p_kind in ('tardy','tardy_notified') then
    if p_arrived is null or sh.id is null then raise exception 'Pick their shift and the time they arrived.'; end if;
    mins := greatest(0, floor(extract(epoch from (p_arrived - sh.start_at)) / 60)::int);
    select grace_minutes into g from public.attendance_settings where id = 1;
    if mins <= g then raise exception 'That''s within the % minute grace period, so it isn''t a tardy.', g; end if;
  end if;
  begin
    insert into public.attendance_incidents (id, employee_id, employee_name, store, shift_id, shift_start, shift_end, business_date,
       kind, category, status, points, expires_at, arrived_at, minutes_late, note, reported_by, reported_by_name,
       confirmed_by, confirmed_by_name, confirmed_at)
    values (p_id, p_employee, t.full_name, p_store, sh.id, sh.start_at, sh.end_at, p_date,
       p_kind, public.att_cat(p_kind), case when p_kind = 'excused' then 'excused' else 'confirmed' end,
       public.att_points(p_kind),
       case when p_kind = 'excused' then null else coalesce(sh.start_at, (p_date::timestamp + interval '12 hours') at time zone 'America/Chicago') + make_interval(days => public.att_days(p_kind)) end,
       p_arrived, mins, nullif(trim(coalesce(p_note,'')), ''), auth.uid(), public.my_name(), auth.uid(), public.my_name(), now())
    returning * into i;
  exception when unique_violation then
    raise exception 'This is already recorded for that shift. Open the existing record to change it.';
  end;
  update public.attendance_incidents set writeup_id = public.att_writeup(i) where id = i.id returning * into i;
  if i.points > 0 then perform public.att_check(i.employee_id, i.store); end if;
  perform public.audit('attendance recorded', i.employee_id, i.employee_name, jsonb_build_object('store', i.store, 'kind', i.kind, 'points', i.points));
  return i;
end $$;
grant execute on function public.record_incident(uuid, uuid, text, date, text, bigint, timestamptz, text) to authenticated;

-- ============ GM / Owner ============
-- excuse = no points; reverse = record removed from counts; correct = change the type.
create or replace function public.adjust_incident(p_id uuid, p_action text, p_kind text, p_note text)
returns public.attendance_incidents language plpgsql security definer set search_path = public as $$
declare i public.attendance_incidents; b jsonb;
begin
  select * into i from public.attendance_incidents where id = p_id for update;
  if i.id is null then raise exception 'That record was not found.'; end if;
  if not (public.has_perm('attendance.admin') and public.can_store(i.store) and i.employee_id <> auth.uid()) then
    raise exception 'Only a GM or Owner can change attendance records.'; end if;
  if coalesce(trim(p_note), '') = '' then raise exception 'Add a note explaining the change.'; end if;
  b := to_jsonb(i);
  if p_action = 'excuse' then
    update public.attendance_incidents set status = 'excused', points = 0 where id = p_id returning * into i;
  elsif p_action = 'reverse' then
    update public.attendance_incidents set status = 'reversed', points = 0 where id = p_id returning * into i;
  elsif p_action = 'correct' then
    if p_kind not in ('tardy_notified','tardy','early_departure','absence_notified','ncns','excused') then raise exception 'Pick the correct type.'; end if;
    begin
      update public.attendance_incidents set kind = p_kind, category = public.att_cat(p_kind),
        status = case when p_kind = 'excused' then 'excused' else 'confirmed' end, points = public.att_points(p_kind),
        expires_at = case when p_kind = 'excused' then null else coalesce(shift_start, (business_date::timestamp + interval '12 hours') at time zone 'America/Chicago') + make_interval(days => public.att_days(p_kind)) end,
        confirmed_by = coalesce(confirmed_by, auth.uid()), confirmed_by_name = coalesce(confirmed_by_name, public.my_name()), confirmed_at = coalesce(confirmed_at, now())
      where id = p_id returning * into i;
    exception when unique_violation then
      raise exception 'There is already a record of that type for this shift.';
    end;
  else
    raise exception 'Pick excuse, reverse or correct.';
  end if;
  insert into public.attendance_history (incident_id, store, actor_id, actor_name, action, note, before, after)
  values (i.id, i.store, auth.uid(), public.my_name(), p_action, trim(p_note), b, to_jsonb(i));
  if i.writeup_id is not null and i.status in ('excused','reversed') then
    update public.writeups set status = 'rejected', reviewed_by = auth.uid(), reviewed_by_name = public.my_name(), reviewed_at = now(),
      review_note = 'Attendance record ' || p_action || 'd: ' || trim(p_note)
    where id = i.writeup_id and status in ('documented','recommended');
  end if;
  if i.points > 0 then perform public.att_check(i.employee_id, i.store); end if;
  perform public.audit('attendance ' || p_action, i.employee_id, i.employee_name, jsonb_build_object('store', i.store, 'note', trim(p_note)));
  return i;
end $$;
grant execute on function public.adjust_incident(uuid, text, text, text) to authenticated;

create or replace function public.set_attendance_settings(p_grace int, p_review_count int, p_thresholds jsonb)
returns public.attendance_settings language plpgsql security definer set search_path = public as $$
declare s public.attendance_settings; e jsonb;
begin
  if not public.has_perm('attendance.admin') then raise exception 'Only a GM or Owner can change discipline levels.'; end if;
  if jsonb_typeof(p_thresholds) <> 'array' or jsonb_array_length(p_thresholds) = 0 or jsonb_array_length(p_thresholds) > 8 then
    raise exception 'Add between 1 and 8 levels.'; end if;
  for e in select * from jsonb_array_elements(p_thresholds) loop
    if coalesce((e->>'points')::int, 0) < 1 or coalesce(trim(e->>'label'), '') = '' then raise exception 'Each level needs points and a name.'; end if;
  end loop;
  update public.attendance_settings set grace_minutes = p_grace, tardy_review_count = p_review_count,
    thresholds = (select jsonb_agg(jsonb_build_object('points', (x->>'points')::int, 'label', left(trim(x->>'label'), 60)) order by (x->>'points')::int)
                  from jsonb_array_elements(p_thresholds) x),
    updated_by = auth.uid(), updated_by_name = public.my_name(), updated_at = now()
  where id = 1 returning * into s;
  perform public.audit('attendance settings', null, '', to_jsonb(s));
  return s;
end $$;
grant execute on function public.set_attendance_settings(int, int, jsonb) to authenticated;

create or replace function public.review_alert(p_id bigint, p_decision text, p_note text)
returns void language plpgsql security definer set search_path = public as $$
declare a public.attendance_alerts;
begin
  select * into a from public.attendance_alerts where id = p_id for update;
  if a.id is null then raise exception 'That alert was not found.'; end if;
  if not (public.has_perm('attendance.admin') and public.can_store(a.store) and a.employee_id <> auth.uid()) then
    raise exception 'Only a GM or Owner can review attendance alerts.'; end if;
  if a.status <> 'open' then raise exception 'This alert was already reviewed.'; end if;
  if coalesce(trim(p_decision), '') = '' then raise exception 'Pick a decision.'; end if;
  if trim(p_decision) = 'Termination' then
    if not exists (select 1 from public.profiles t where t.id = a.employee_id
                   and (public.my_role() = 'owner' or public.rank_of(t.role) < public.rank_of(public.my_role()))) then
      raise exception 'You can''t deactivate this person. Ask the Owner.'; end if;
    update public.profiles set status = 'deactivated' where id = a.employee_id;
    perform public.audit('terminated (attendance)', a.employee_id, a.employee_name, jsonb_build_object('store', a.store, 'alert', a.label, 'note', p_note));
  end if;
  update public.attendance_alerts set status = 'reviewed', decision = left(trim(p_decision), 60), note = nullif(trim(coalesce(p_note,'')), ''),
    reviewed_by = auth.uid(), reviewed_by_name = public.my_name(), reviewed_at = now() where id = p_id;
  perform public.audit('attendance alert reviewed', a.employee_id, a.employee_name, jsonb_build_object('store', a.store, 'alert', a.label, 'decision', p_decision));
end $$;
grant execute on function public.review_alert(bigint, text, text) to authenticated;

-- ============ Standing (My Performance and the manager view) ============
create or replace function public.attendance_summary(p_emp uuid default null)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare who uuid := coalesce(p_emp, auth.uid()); s public.attendance_settings; pts int; lvl text; nxt jsonb; ok boolean;
begin
  if who = auth.uid() then ok := public.is_approved();
  else ok := public.has_perm('attendance.manage') and exists (
      select 1 from public.attendance_incidents x where x.employee_id = who and public.can_store(x.store))
    or (public.has_perm('attendance.manage') and exists (select 1 from public.profiles t where t.id = who and (public.is_admin() or t.stores && public.my_stores())));
  end if;
  if not ok then raise exception 'You can''t view this person''s attendance.'; end if;
  select * into s from public.attendance_settings where id = 1;
  pts := public.att_active_points(who);
  select e->>'label' into lvl from jsonb_array_elements(s.thresholds) e where pts >= (e->>'points')::int order by (e->>'points')::int desc limit 1;
  select e into nxt from jsonb_array_elements(s.thresholds) e where pts < (e->>'points')::int order by (e->>'points')::int limit 1;
  return jsonb_build_object(
    'points', pts,
    'standing', coalesce(lvl, 'Good standing'),
    'next', nxt,
    'tardies30', (select count(*) from public.attendance_incidents where employee_id = who and category = 'tardy' and status = 'confirmed'
                   and coalesce(shift_start, business_date::timestamptz) > now() - interval '30 days'),
    'ncns90', (select count(*) from public.attendance_incidents where employee_id = who and kind = 'ncns' and status = 'confirmed'
                   and coalesce(shift_start, business_date::timestamptz) > now() - interval '90 days'),
    'review_count', s.tardy_review_count,
    'history', coalesce((select jsonb_agg(to_jsonb(h) order by h.business_date desc, h.created_at desc) from (
        select id, store, business_date, kind, status, points, expires_at, minutes_late, eta, reason, note, confirmed_by_name, created_at,
               (status = 'confirmed' and expires_at > now()) as active
        from public.attendance_incidents where employee_id = who and status <> 'reversed'
          and business_date > public.store_today() - 180 order by business_date desc limit 60) h), '[]'::jsonb)
  );
end $$;
grant execute on function public.attendance_summary(uuid) to authenticated;

-- Everyone at a store with active points (manager Points tab).
create or replace function public.attendance_points(p_store text)
returns table (employee_id uuid, employee_name text, points int, tardies30 int, next_expiry timestamptz)
language sql stable security definer set search_path = public as $$
  select i.employee_id, max(i.employee_name), sum(i.points)::int,
         count(*) filter (where i.category = 'tardy' and coalesce(i.shift_start, i.business_date::timestamptz) > now() - interval '30 days')::int,
         min(i.expires_at)
  from public.attendance_incidents i
  where public.has_perm('attendance.manage') and public.can_store(p_store) and i.store = p_store
    and i.status = 'confirmed' and i.expires_at > now()
  group by i.employee_id order by 3 desc, 2;
$$;
grant execute on function public.attendance_points(text) to authenticated;

-- People a manager can record attendance for at a store.
create or replace function public.attendance_targets(p_store text)
returns table (id uuid, full_name text, role text)
language sql stable security definer set search_path = public as $$
  select p.id, p.full_name, p.role from public.profiles p
  where p.status = 'active' and p_store = any (p.stores) and p_store in ('Baton Rouge','Prairieville')
    and public.att_can_manage(p.id, p_store)
  order by p.full_name;
$$;
grant execute on function public.attendance_targets(text) to authenticated;

-- That person's shifts at a store on a business date (for linking a record to a shift).
create or replace function public.attendance_shifts(p_emp uuid, p_store text, p_date date)
returns table (id bigint, start_at timestamptz, end_at timestamptz, role text)
language sql stable security definer set search_path = public as $$
  select s.id, s.start_at, s.end_at, s.role from public.shifts s
  where public.att_can_manage(p_emp, p_store) and s.user_id = p_emp and s.store = p_store
    and ((s.start_at at time zone 'America/Chicago') - interval '4 hours')::date = p_date
  order by s.start_at;
$$;
grant execute on function public.attendance_shifts(uuid, text, date) to authenticated;

-- ============ Deleting write-ups (GM and Owner) ============
-- The full write-up is copied into the audit log before it's removed.
create or replace function public.delete_writeup(p_id uuid, p_reason text default null)
returns void language plpgsql security definer set search_path = public as $$
declare w public.writeups;
begin
  select * into w from public.writeups where id = p_id for update;
  if w.id is null then raise exception 'That write-up was not found.'; end if;
  if not (public.is_admin() and public.has_perm('writeups.issue') and public.can_store(w.store) and w.employee_id <> auth.uid()) then
    raise exception 'Only a GM or Owner can delete write-ups.'; end if;
  update public.attendance_incidents set writeup_id = null where writeup_id = p_id;
  delete from public.writeups where id = p_id;
  perform public.audit('write-up deleted', w.employee_id, w.employee_name,
    jsonb_build_object('store', w.store, 'reason', nullif(trim(coalesce(p_reason,'')), ''), 'writeup', to_jsonb(w)));
end $$;
revoke execute on function public.delete_writeup(uuid, text) from public, anon;
grant execute on function public.delete_writeup(uuid, text) to authenticated;
