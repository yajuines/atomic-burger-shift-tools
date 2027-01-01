-- Atomic Burger Team: Atomic Operations, phase 1. Shift checklists, alert ladder, manager in charge, morning brief,
-- and the Owner's Setup page. Run once in the Supabase SQL Editor, LAST, after every other file. Safe to run again.
-- Run it again after re-running any of: rbac, notify, tasks, perf, workorders, annaudience, attendance, positions,
-- invites, stars, writeups, rpnotify, review (those put back versions without the changes at the end of this file).
--
-- Running this changes nothing for staff. Everything below is switched on by the Owner in More > Setup:
--   Checklists and alerts (one store at a time), the 8 AM brief, GMs see only their ticked stores,
--   and team members reporting problems. The only changes right away: the week on the Tasks page and My Performance
--   runs Wednesday to Tuesday like everything else, and a task due after midnight isn't counted late a day early.
--
-- The approved rules (Jan 1, 2027)
--   Normal line: owner reminded 15 min before; manager in charge at 15 min late; store lead (Assistant Manager) at 1 hour; director in the 8 AM brief.
--   Critical line (temperatures, cash, shake machine, lock-up): manager in charge right away; store lead at 30 min; director at 1 hour.
--   A line nobody was given belongs to the manager in charge. Critical lines are checked by a second person, never the one who did it.
--   AM shift report is late after 5 PM, PM after 4 AM. A missed line never creates a write-up; the app shows the pattern.

insert into public.permissions (perm, label, sort) values
  ('checklists.run',    'Run shift checklists: set who''s in charge, hand out lines and do second checks', 36),
  ('checklists.edit',   'Change the opening, mid-shift and closing lists for their stores', 36),
  ('workorders.report', 'Report a problem, and see only their own reports', 37)
on conflict (perm) do update set label = excluded.label, sort = excluded.sort;
insert into public.role_permissions (role, perm) values
  ('owner','checklists.run'), ('gm','checklists.run'), ('lead_manager','checklists.run'), ('shift_manager','checklists.run'),
  ('owner','checklists.edit'), ('gm','checklists.edit')
on conflict do nothing;

-- ============ Settings ============
create table if not exists public.acct_config (
  id int primary key default 1 check (id = 1),
  one_store_gms boolean not null default false,
  crew_reports boolean not null default false,
  brief boolean not null default false,
  directors uuid[] not null default '{}',          -- empty = every active Owner
  remind_min int not null default 15, mgr_min int not null default 15, gm_min int not null default 60,
  crit_gm_min int not null default 30, crit_director_min int not null default 60
);
insert into public.acct_config (id) values (1) on conflict do nothing;
create table if not exists public.acct_stores (
  store text primary key check (store in ('Baton Rouge','Prairieville')),
  live boolean not null default false,
  live_since timestamptz
);
insert into public.acct_stores (store) values ('Prairieville'), ('Baton Rouge') on conflict do nothing;

-- ============ Lists ============
create table if not exists public.acct_lines (
  id uuid primary key,                              -- made by the phone, so a double tap can't save twice
  store text not null references public.acct_stores(store),
  list text not null check (list in ('opening','mid','closing')),
  title text not null check (length(btrim(title)) between 1 and 160),
  details text not null default '' check (length(details) <= 1000),
  kind text not null default 'check' check (kind in ('check','temp','cash')),
  due_time time not null,                           -- before 4 AM = after midnight, same business day
  weekdays int[] not null default '{}',             -- 0 = Sunday ... 6 = Saturday; empty = every day
  critical boolean not null default false,          -- critical lines always need a second person
  min_val numeric, max_val numeric,                 -- acceptable range for a temperature or cash count
  default_owner uuid references public.profiles(id) on delete set null,
  active boolean not null default true,
  created_at timestamptz not null default now(),
  created_name text not null default ''
);
-- Repeats: null = every week on its days. 1, 3, 6 or 12 = every that many months, on one weekday of that month's 1st to 4th week.
alter table public.acct_lines add column if not exists every_months int check (every_months in (1,3,6,12));
alter table public.acct_lines add column if not exists month_week int check (month_week between 1 and 4);
alter table public.acct_lines add column if not exists month_start int check (month_start between 1 and 12);
create index if not exists acct_lines_store on public.acct_lines (store, list) where active;
create table if not exists public.acct_done (
  id uuid primary key,
  line_id uuid not null references public.acct_lines(id) on delete cascade,
  business_date date not null,
  done_by uuid not null, done_name text not null default '', done_at timestamptz not null default now(),
  value numeric, out_of_range boolean not null default false,
  note text not null default '' check (length(note) <= 500),
  check_result text check (check_result in ('ok','redo')),
  checked_by uuid, checked_name text, checked_at timestamptz, check_note text,
  redo_count int not null default 0,
  unique (line_id, business_date)
);
-- Who has a line on one day, when a manager handed it to someone.
create table if not exists public.acct_owners (
  line_id uuid not null references public.acct_lines(id) on delete cascade,
  business_date date not null, user_id uuid not null references public.profiles(id) on delete cascade,
  set_by uuid, set_at timestamptz not null default now(),
  primary key (line_id, business_date)
);
-- Manager in charge, when someone changed it from the Homebase schedule.
create table if not exists public.acct_mics (
  store text not null, business_date date not null, shift text not null check (shift in ('AM','PM')),
  user_id uuid not null references public.profiles(id) on delete cascade,
  set_by uuid, set_at timestamptz not null default now(),
  primary key (store, business_date, shift)
);
-- Written down when a line or task comes due, so later edits never change history.
create table if not exists public.acct_results (
  kind text not null check (kind in ('line','task')), item_id uuid not null, business_date date not null,
  store text not null, title text not null, owner uuid, owner_name text not null default '', mic uuid,
  due_at timestamptz not null, critical boolean not null default false,
  primary key (kind, item_id, business_date)
);
create index if not exists acct_results_store on public.acct_results (store, business_date);
create table if not exists public.acct_alerts (
  kind text not null, item_id uuid not null, business_date date not null,
  level text not null check (level in ('remind','manager','gm','director','brief')),
  store text not null, sent_to uuid[] not null default '{}', sent_at timestamptz not null default now(),
  primary key (kind, item_id, business_date, level)
);
do $$
declare t text;
begin   -- every read and write goes through the functions below
  foreach t in array array['acct_config','acct_stores','acct_lines','acct_done','acct_owners','acct_mics','acct_results','acct_alerts'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on public.%I from anon, authenticated', t);
    execute format('grant all on public.%I to service_role', t);
  end loop;
end $$;

-- ============ Helpers ============
create or replace function public.acct_due_at(d date, t time)
returns timestamptz language sql stable as $$
  select (case when t < time '04:00' then (d + 1) + t else d + t end) at time zone 'America/Chicago';
$$;
-- Which manager answers for it: due from 4 AM up to 4 PM is the AM manager, later is the PM manager.
create or replace function public.acct_shift(t time)
returns text language sql immutable as $$ select case when t >= time '04:00' and t < time '16:00' then 'AM' else 'PM' end; $$;
create or replace function public.acct_live(s text)
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((select live from public.acct_stores where store = s), false);
$$;
create or replace function public.acct_closed(s text, d date)
returns boolean language plpgsql stable security definer set search_path = public as $$
begin
  if to_regprocedure('public.store_closed(text,date)') is null then return false; end if;
  return public.store_closed(s, d);
end $$;
create or replace function public.acct_on_schedule(u uuid, s text, d date)
returns boolean language plpgsql stable security definer set search_path = public as $$
begin
  if to_regprocedure('public.scheduled_on(uuid,text,date)') is null then return true; end if;
  return public.scheduled_on(u, s, d);
end $$;
create or replace function public.acct_push(who uuid[], p_title text, p_body text, p_url text, p_tag text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if coalesce(cardinality(who), 0) > 0 and to_regprocedure('public.push_send(uuid[],text,text,text,text)') is not null then
    perform public.push_send(who, p_title, left(p_body, 180), p_url, p_tag);
  end if;
end $$;

-- Manager in charge: picked by hand, or else from the Homebase schedule. AM = a manager who starts before 2 PM
-- (first one in), PM = a manager who ends at 8 PM or later (last one out). Same rule as shift report duty.
create or replace function public.acct_mic(s text, d date, p_shift text)
returns uuid language plpgsql stable security definer set search_path = public as $$
declare u uuid;
begin
  select m.user_id into u from public.acct_mics m join public.profiles p on p.id = m.user_id and p.status = 'active'
  where m.store = s and m.business_date = d and m.shift = p_shift;
  if u is not null or to_regclass('public.shifts') is null then return u; end if;
  select sh.user_id into u
  from public.shifts sh join public.profiles p on p.id = sh.user_id and p.status = 'active'
  where sh.store = s and not sh.is_open and p.role in ('owner','gm','lead_manager','shift_manager')
    and sh.start_at >= (d + time '04:00') at time zone 'America/Chicago' and sh.start_at < (d + 1 + time '04:00') at time zone 'America/Chicago'
    and case when p_shift = 'AM' then (sh.start_at at time zone 'America/Chicago')::time between time '04:00' and time '13:59:59'
             else (sh.end_at at time zone 'America/Chicago')::date > d or (sh.end_at at time zone 'America/Chicago')::time >= time '20:00' end
  order by case when p_shift = 'AM' then extract(epoch from sh.start_at) else -extract(epoch from sh.end_at) end, p.full_name, p.id limit 1;
  return u;
end $$;

create or replace function public.acct_line_owner(l public.acct_lines, d date)
returns uuid language plpgsql stable security definer set search_path = public as $$
declare u uuid;
begin
  select o.user_id into u from public.acct_owners o join public.profiles p on p.id = o.user_id and p.status = 'active'
  where o.line_id = l.id and o.business_date = d;
  if u is not null then return u; end if;
  if l.default_owner is not null and exists (select 1 from public.profiles p where p.id = l.default_owner and p.status = 'active')
     and public.acct_on_schedule(l.default_owner, l.store, d) then return l.default_owner; end if;
  return public.acct_mic(l.store, d, public.acct_shift(l.due_time));
end $$;
create or replace function public.acct_line_on(l public.acct_lines, d date)
returns boolean language sql stable security definer set search_path = public as $$
  select (cardinality(l.weekdays) = 0 or extract(dow from d)::int = any (l.weekdays))
     and (l.every_months is null or ((extract(day from d)::int + 6) / 7 = coalesce(l.month_week, 1)
          and (extract(month from d)::int - coalesce(l.month_start, 1) + 12) % l.every_months = 0))
     and not public.acct_closed(l.store, d);
$$;

-- Everything due at a store on a business day: checklist lines, plus assigned tasks that have a time.
create or replace function public.acct_items(s text, d date)
returns table (kind text, item_id uuid, title text, due_at timestamptz, critical boolean, owner uuid, mic uuid, done_at timestamptz)
language plpgsql stable security definer set search_path = public as $$
begin
  return query
  select 'line'::text, l.id, l.title, public.acct_due_at(d, l.due_time), l.critical, public.acct_line_owner(l, d),
         public.acct_mic(s, d, public.acct_shift(l.due_time)), x.done_at
  from public.acct_lines l
  left join public.acct_done x on x.line_id = l.id and x.business_date = d and x.check_result is distinct from 'redo'
  where l.store = s and l.active and public.acct_line_on(l, d);
  if to_regclass('public.task_defs') is null then return; end if;
  return query
  select 'task'::text, t.id, t.title, public.acct_due_at(d, t.due_time), false,
         coalesce(t.assignee, public.acct_mic(s, d, public.acct_shift(t.due_time))),
         public.acct_mic(s, d, public.acct_shift(t.due_time)), x.done_at
  from public.task_defs t
  left join public.task_done x on x.task_id = t.id and x.business_date = d
  where t.store = s and t.active and t.due_time is not null and public.task_on(t, d)
    and not public.acct_task_excused(t.id, d);
end $$;
create or replace function public.acct_task_excused(p_task uuid, d date)
returns boolean language plpgsql stable security definer set search_path = public as $$
begin
  if to_regclass('public.task_exceptions') is null then return false; end if;
  return exists (select 1 from public.task_exceptions e where e.task_id = p_task and e.business_date = d);
end $$;

-- Who hears at each level. Nobody in charge? It goes straight to the next person up, never to nobody.
create or replace function public.acct_directors()
returns uuid[] language sql stable security definer set search_path = public as $$
  select coalesce(nullif(array(select p.id from public.profiles p, public.acct_config c where p.status = 'active' and p.id = any (c.directors)), '{}'),
                  array(select id from public.profiles where status = 'active' and role = 'owner'));
$$;
create or replace function public.acct_gms(s text)
returns uuid[] language sql stable security definer set search_path = public as $$
  -- The store's lead: a GM who has only this store, otherwise its Assistant Managers. Someone who is GM of both stores
  -- is over the leads, so they hear at this step only when a store has no lead.
  select coalesce(nullif(array(select id from public.profiles where status = 'active' and role = 'gm' and stores = array[s]), '{}'),
                  nullif(array(select id from public.profiles where status = 'active' and role = 'lead_manager' and s = any (stores)), '{}'),
                  nullif(array(select id from public.profiles where status = 'active' and role = 'gm'
                                 and (s = any (stores) or cardinality(stores) = 0)), '{}'), public.acct_directors());
$$;
create or replace function public.acct_who(p_level text, s text, p_owner uuid, p_mic uuid)
returns uuid[] language sql stable security definer set search_path = public as $$
  select case p_level when 'remind' then array_remove(array[p_owner], null)
                      when 'manager' then case when p_mic is null then public.acct_gms(s) else array[p_mic] end
                      when 'gm' then public.acct_gms(s) else public.acct_directors() end;
$$;

-- ============ Every 5 minutes: write down what came due, and climb the ladder ============
-- Each person gets one notification per round, however many lines it covers. Nothing due before the store was
-- switched on, or more than 12 hours ago, is ever sent.
create or replace function public.acct_tick()
returns void language plpgsql security definer set search_path = public as $$
declare c public.acct_config; st record; d date; g record;
begin
  if not pg_try_advisory_xact_lock(hashtext('acct_tick')) then return; end if;
  select * into c from public.acct_config where id = 1;
  for st in select * from public.acct_stores where live loop
    for d in select public.store_today() - i from generate_series(0, 1) i loop
      insert into public.acct_results (kind, item_id, business_date, store, title, owner, owner_name, mic, due_at, critical)
      select i.kind, i.item_id, d, st.store, i.title, i.owner, coalesce(p.full_name, ''), i.mic, i.due_at, i.critical
      from public.acct_items(st.store, d) i left join public.profiles p on p.id = i.owner
      where i.due_at <= now() and i.due_at >= st.live_since
      on conflict do nothing;
      for g in
        with due as (select * from public.acct_items(st.store, d) i
                     where i.done_at is null and i.due_at >= greatest(st.live_since, now() - interval '12 hours')
                       and i.due_at <= now() + make_interval(mins => c.remind_min)),
        lv as (select due.*, l.level from due cross join lateral (values
                 ('remind',   due.due_at > now()),
                 ('manager',  now() >= due.due_at + make_interval(mins => case when due.critical then 0 else c.mgr_min end)),
                 ('gm',       now() >= due.due_at + make_interval(mins => case when due.critical then c.crit_gm_min else c.gm_min end)),
                 ('director', due.critical and now() >= due.due_at + make_interval(mins => c.crit_director_min))) l(level, hit)
               where l.hit),
        ins as (insert into public.acct_alerts (kind, item_id, business_date, level, store, sent_to)
                select lv.kind, lv.item_id, d, lv.level, st.store, public.acct_who(lv.level, st.store, lv.owner, lv.mic) from lv
                on conflict do nothing returning *),
        per as (select u, ins.item_id, bool_or(ins.level <> 'remind') late from ins, unnest(ins.sent_to) u group by 1, 2)
        select per.u, per.late, count(*) n, string_agg(lv.title, ', ' order by lv.critical desc, lv.due_at) titles, bool_or(lv.critical) crit
        from per join (select distinct item_id, title, critical, due_at from lv) lv using (item_id) group by 1, 2
      loop
        perform public.acct_push(array[g.u],
          case when not g.late then 'Due soon' when g.crit then '🚨 Critical, not done' else 'Not done yet' end || ' · ' || st.store
            || case when g.n > 1 then ' (' || g.n || ')' else '' end,
          g.titles, '#checks', 'acct-' || case when g.late then 'late' else 'soon' end || '-' || public.store_slug(st.store) || '-' || to_char(now(), 'DDHH24MI'));
      end loop;
    end loop;
  end loop;
end $$;

-- ============ Checklist page ============
create or replace function public.acct_need(s text, p_perm text)
returns void language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_approved() or not public.can_store(s) or (p_perm is not null and not public.has_perm(p_perm)) then raise exception 'not allowed'; end if;
end $$;

-- What the app needs at sign-in: which parts are on.
create or replace function public.acct_flags()
returns jsonb language sql stable security definer set search_path = public as $$
  select case when public.is_approved() then jsonb_build_object(
    'live', coalesce((select jsonb_agg(store order by store) from public.acct_stores where live and public.can_store(store)), '[]'),
    'one_store', c.one_store_gms, 'brief', c.brief, 'crew_reports', c.crew_reports, 'stores', to_jsonb(public.my_stores())) end
  from public.acct_config c where id = 1;
$$;

create or replace function public.acct_board(p_store text, p_date date default null)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare d date := coalesce(p_date, public.store_today()); run boolean := public.has_perm('checklists.run'); me uuid := auth.uid(); am uuid; pm uuid; rows jsonb;
begin
  perform public.acct_need(p_store, null);
  if not (public.acct_live(p_store) or public.has_perm('checklists.edit')) then return jsonb_build_object('live', false, 'lines', '[]'::jsonb); end if;
  if not run and d < public.store_today() - 1 then raise exception 'not allowed'; end if;
  am := public.acct_mic(p_store, d, 'AM'); pm := public.acct_mic(p_store, d, 'PM');
  select coalesce(jsonb_agg(jsonb_build_object('id', l.id, 'list', l.list, 'title', l.title, 'details', l.details, 'kind', l.kind, 'critical', l.critical,
      'due_at', public.acct_due_at(d, l.due_time), 'min', l.min_val, 'max', l.max_val,
      'owner', o.u, 'owner_name', coalesce(po.full_name, ''), 'handed', own.user_id is not null or l.default_owner = o.u, 'mine', o.u = me,
      'done', case when x.id is null then null else jsonb_build_object('id', x.id, 'by', x.done_by, 'name', x.done_name, 'at', x.done_at,
         -- a cash count is for managers and the person who counted it
         'value', case when l.kind = 'cash' and not run and x.done_by <> me then null else x.value end,
         'off', x.out_of_range, 'note', x.note, 'check', x.check_result, 'check_name', x.checked_name, 'check_at', x.checked_at, 'check_note', x.check_note) end,
      'level', (select a.level from public.acct_alerts a where a.kind = 'line' and a.item_id = l.id and a.business_date = d and a.level <> 'remind'
                order by array_position(array['director','gm','manager'], a.level) limit 1))
      order by public.acct_due_at(d, l.due_time), l.created_at), '[]')
  into rows
  from public.acct_lines l cross join lateral (select public.acct_line_owner(l, d) u) o
  left join public.profiles po on po.id = o.u
  left join public.acct_owners own on own.line_id = l.id and own.business_date = d
  left join public.acct_done x on x.line_id = l.id and x.business_date = d
  where l.store = p_store and l.active and public.acct_line_on(l, d);
  return jsonb_build_object('live', public.acct_live(p_store), 'date', d, 'closed', public.acct_closed(p_store, d), 'run', run, 'now', now(),
    'am', jsonb_build_object('id', am, 'name', (select full_name from public.profiles where id = am)),
    'pm', jsonb_build_object('id', pm, 'name', (select full_name from public.profiles where id = pm)),
    'lines', rows,
    'people', case when run then (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'name', p.full_name, 'mgr', p.role not in ('crew','commissary'),
                 'on', public.acct_on_schedule(p.id, p_store, d)) order by p.full_name), '[]')
               from public.profiles p where p.status = 'active' and p.role <> 'commissary' and (p_store = any (p.stores) or (p.role in ('owner','gm') and cardinality(p.stores) = 0))) end);
end $$;

create or replace function public.acct_get(p_line uuid, p_date date)
returns public.acct_lines language plpgsql stable security definer set search_path = public as $$
declare l public.acct_lines;
begin
  select * into l from public.acct_lines where id = p_line and active;
  if l.id is null then raise exception 'That line was removed.'; end if;
  perform public.acct_need(l.store, null);
  if not public.acct_live(l.store) then raise exception 'Checklists aren''t on for % yet.', l.store; end if;
  if p_date is null or p_date > public.store_today() or p_date < public.store_today() - 1 or not public.acct_line_on(l, p_date) then
    raise exception 'That line isn''t due that day.'; end if;
  return l;
end $$;

-- Returns who it's saved under, so a second tap or a second person sees the truth.
create or replace function public.acct_finish(p_id uuid, p_line uuid, p_date date, p_value numeric, p_note text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare l public.acct_lines; x public.acct_done; off boolean; u uuid := auth.uid(); n text := left(btrim(coalesce(p_note, '')), 500); fresh boolean := false; m uuid;
begin
  l := public.acct_get(p_line, p_date);
  if not (public.has_perm('checklists.run') or public.acct_line_owner(l, p_date) is not distinct from u or public.acct_on_schedule(u, l.store, p_date)) then
    raise exception 'This line is for the people scheduled that day.'; end if;
  if l.kind <> 'check' and p_value is null then raise exception '%', case l.kind when 'temp' then 'Enter the temperature.' else 'Enter the amount counted.' end; end if;
  off := l.kind <> 'check' and (p_value < coalesce(l.min_val, p_value) or p_value > coalesce(l.max_val, p_value));
  if off and n = '' then raise exception 'That’s outside the range. Add a note on what you did about it.'; end if;
  insert into public.acct_done as k (id, line_id, business_date, done_by, done_name, value, out_of_range, note)
  values (p_id, l.id, p_date, u, public.my_name(), case when l.kind <> 'check' then p_value end, off, n)
  on conflict (line_id, business_date) do update set done_by = excluded.done_by, done_name = excluded.done_name, done_at = now(), value = excluded.value,
    out_of_range = excluded.out_of_range, note = excluded.note, check_result = null, checked_by = null, checked_name = null, checked_at = null, check_note = null,
    redo_count = k.redo_count + 1
  where k.check_result = 'redo'
  returning * into x;
  fresh := x.id is not null;
  if not fresh then select * into x from public.acct_done where line_id = l.id and business_date = p_date; end if;
  if fresh and off then
    perform public.audit('reading out of range', u, public.my_name(), jsonb_build_object('store', l.store, 'line', l.title, 'value', p_value, 'note', n));
    m := public.acct_mic(l.store, p_date, public.acct_shift(l.due_time));
    perform public.acct_push(array_remove(public.acct_who('manager', l.store, null, case when m = u then null else m end), u),
      '🚨 Out of range · ' || l.store, l.title || case when l.kind = 'temp' then ': ' || p_value || '°' else '' end || ' · ' || n, '#checks', 'acct-off-' || x.id);
  end if;
  return jsonb_build_object('by', x.done_by, 'name', x.done_name, 'at', x.done_at, 'mine', x.done_by = u);
end $$;

-- Undo your own within the day, until someone checked it. A manager can undo any; it's written to the audit log.
create or replace function public.acct_undo(p_line uuid, p_date date)
returns void language plpgsql security definer set search_path = public as $$
declare l public.acct_lines; x public.acct_done;
begin
  l := public.acct_get(p_line, p_date);
  select * into x from public.acct_done where line_id = l.id and business_date = p_date for update;
  if x.id is null then return; end if;
  if not (public.has_perm('checklists.run') or (x.done_by = auth.uid() and x.check_result is null)) then raise exception 'Ask a manager to undo this one.'; end if;
  delete from public.acct_done where id = x.id;
  perform public.audit('checklist line undone', x.done_by, x.done_name, jsonb_build_object('store', l.store, 'line', l.title, 'date', p_date, 'done_at', x.done_at, 'value', x.value, 'note', x.note, 'check', x.check_result));
end $$;

-- Second person. Nobody checks their own work.
create or replace function public.acct_check(p_line uuid, p_date date, p_ok boolean, p_note text)
returns void language plpgsql security definer set search_path = public as $$
declare l public.acct_lines; x public.acct_done; n text := left(btrim(coalesce(p_note, '')), 500);
begin
  l := public.acct_get(p_line, p_date);
  perform public.acct_need(l.store, 'checklists.run');
  select * into x from public.acct_done where line_id = l.id and business_date = p_date for update;
  if x.id is null then raise exception 'Nobody has finished this one yet.'; end if;
  if x.done_by = auth.uid() then raise exception 'Someone else has to check your work.'; end if;
  if x.check_result is not null then raise exception '% already checked this.', x.checked_name; end if;
  if not p_ok and n = '' then raise exception 'Say what needs to be fixed.'; end if;
  update public.acct_done set check_result = case when p_ok then 'ok' else 'redo' end, checked_by = auth.uid(), checked_name = public.my_name(),
    checked_at = now(), check_note = n where id = x.id;
  if not p_ok then
    perform public.audit('checklist line sent back', x.done_by, x.done_name, jsonb_build_object('store', l.store, 'line', l.title, 'date', p_date, 'note', n));
    perform public.acct_push(array[x.done_by], 'Needs another look · ' || l.store, l.title || ' · ' || n, '#checks', 'acct-redo-' || x.id);
  end if;
end $$;

create or replace function public.acct_set_mic(p_store text, p_date date, p_shift text, p_user uuid)
returns void language plpgsql security definer set search_path = public as $$
declare nm text; was uuid := public.acct_mic(p_store, p_date, p_shift);
begin
  perform public.acct_need(p_store, 'checklists.run');
  if not public.acct_live(p_store) then raise exception 'Checklists aren''t on for % yet.', p_store; end if;
  if p_shift not in ('AM','PM') or p_date <> public.store_today() then raise exception 'You can only change today''s manager in charge.'; end if;
  select full_name into nm from public.profiles where id = p_user and status = 'active' and role in ('owner','gm','lead_manager','shift_manager') and public.user_can_store(id, p_store);
  if nm is null then raise exception 'Pick a manager at %.', p_store; end if;
  if was = p_user then return; end if;
  insert into public.acct_mics (store, business_date, shift, user_id, set_by) values (p_store, p_date, p_shift, p_user, auth.uid())
  on conflict (store, business_date, shift) do update set user_id = excluded.user_id, set_by = excluded.set_by, set_at = now();
  perform public.audit('manager in charge changed', p_user, nm, jsonb_build_object('store', p_store, 'date', p_date, 'shift', p_shift));
  if p_user <> auth.uid() then perform public.acct_push(array[p_user], 'You’re in charge · ' || p_store, 'The ' || p_shift || ' shift. Lines nobody was given come to you.', '#checks', 'acct-mic-' || p_shift); end if;
end $$;

-- Hand a line to someone for one day. No person = back to the usual owner.
create or replace function public.acct_hand(p_line uuid, p_date date, p_user uuid)
returns void language plpgsql security definer set search_path = public as $$
declare l public.acct_lines; nm text;
begin
  l := public.acct_get(p_line, p_date);
  perform public.acct_need(l.store, 'checklists.run');
  if p_user is null then delete from public.acct_owners where line_id = l.id and business_date = p_date; return; end if;
  select full_name into nm from public.profiles where id = p_user and status = 'active' and public.user_can_store(id, l.store);
  if nm is null then raise exception 'Pick someone at %.', l.store; end if;
  insert into public.acct_owners (line_id, business_date, user_id, set_by) values (l.id, p_date, p_user, auth.uid())
  on conflict (line_id, business_date) do update set user_id = excluded.user_id, set_by = excluded.set_by, set_at = now();
  if p_user <> auth.uid() then
    perform public.acct_push(array[p_user], 'Yours today · ' || l.store, l.title || ' · by ' || to_char(l.due_time, 'FMHH12:MI AM'), '#checks', 'acct-hand-' || l.id);
  end if;
end $$;

-- ============ Changing the lists ============
create or replace function public.acct_list(p_store text)
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  perform public.acct_need(p_store, 'checklists.edit');
  return (select coalesce(jsonb_agg(jsonb_build_object('id', l.id, 'list', l.list, 'title', l.title, 'details', l.details, 'kind', l.kind, 'due', to_char(l.due_time, 'HH24:MI'),
            'weekdays', l.weekdays, 'months', l.every_months, 'week', l.month_week, 'start', l.month_start, 'critical', l.critical, 'min', l.min_val, 'max', l.max_val, 'owner', l.default_owner, 'owner_name', p.full_name)
            order by (l.due_time < time '04:00'), l.due_time, l.created_at), '[]')
          from public.acct_lines l left join public.profiles p on p.id = l.default_owner where l.store = p_store and l.active);
end $$;
create or replace function public.acct_line_save(p_id uuid, p_store text, p jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare was public.acct_lines; o uuid := nullif(p->>'owner', '')::uuid; lo numeric := nullif(p->>'min', '')::numeric; hi numeric := nullif(p->>'max', '')::numeric; k text := coalesce(p->>'kind', 'check');
  mo int := nullif(p->>'months', '')::int;
begin
  perform public.acct_need(p_store, 'checklists.edit');
  select * into was from public.acct_lines where id = p_id;
  if was.id is not null and (was.store <> p_store or not was.active) then raise exception 'not allowed'; end if;
  if btrim(coalesce(p->>'title', '')) = '' then raise exception 'Say what needs to be done.'; end if;
  if coalesce(p->>'due', '') = '' then raise exception 'Pick a time it''s due.'; end if;
  if lo > hi then raise exception 'The lowest number is above the highest.'; end if;
  if o is not null and not public.user_can_store(o, p_store) then raise exception 'Pick someone at %.', p_store; end if;
  if mo is not null and jsonb_array_length(coalesce(p->'weekdays', '[]')) <> 1 then raise exception 'Pick one day for a line that repeats by month.'; end if;
  insert into public.acct_lines as l (id, store, list, title, details, kind, due_time, weekdays, critical, min_val, max_val, default_owner, created_name, every_months, month_week, month_start)
  values (p_id, p_store, p->>'list', btrim(p->>'title'), btrim(coalesce(p->>'details', '')), k, (p->>'due')::time,
          array(select distinct x::int from jsonb_array_elements_text(coalesce(p->'weekdays', '[]')) x where x::int between 0 and 6 order by 1),
          coalesce((p->>'critical')::boolean, false), case when k <> 'check' then lo end, case when k <> 'check' then hi end, o, public.my_name(),
          mo, case when mo is not null then coalesce(nullif(p->>'week', '')::int, 1) end, case when mo is not null then coalesce(nullif(p->>'start', '')::int, 1) end)
  on conflict (id) do update set list = excluded.list, title = excluded.title, details = excluded.details, kind = excluded.kind, due_time = excluded.due_time,
    weekdays = excluded.weekdays, critical = excluded.critical, min_val = excluded.min_val, max_val = excluded.max_val, default_owner = excluded.default_owner,
    -- a phone still on the older app doesn't send these, so leave them as they were
    every_months = case when p ? 'months' then excluded.every_months else l.every_months end,
    month_week = case when p ? 'months' then excluded.month_week else l.month_week end,
    month_start = case when p ? 'months' then excluded.month_start else l.month_start end;
  perform public.audit(case when was.id is null then 'checklist line added' else 'checklist line changed' end, null, left(btrim(p->>'title'), 160),
    jsonb_build_object('store', p_store, 'to', p) || case when was.id is null then '{}' else jsonb_build_object('from', to_jsonb(was)) end);
end $$;
create or replace function public.acct_line_remove(p_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare l public.acct_lines;
begin
  select * into l from public.acct_lines where id = p_id;
  if l.id is null then return; end if;
  perform public.acct_need(l.store, 'checklists.edit');
  if exists (select 1 from public.acct_stores where store = l.store and live) and not exists (select 1 from public.acct_lines where store = l.store and active and id <> p_id) then
    raise exception 'That''s the last line. Turn checklists off for % first.', l.store; end if;
  update public.acct_lines set active = false where id = p_id;
  perform public.audit('checklist line removed', null, l.title, jsonb_build_object('store', l.store));
end $$;

-- ============ The pattern: what keeps getting missed. Never a write-up; a manager decides. ============
create or replace function public.acct_outcomes(s text, d0 date, d1 date)
returns table (kind text, item_id uuid, business_date date, title text, owner uuid, owner_name text, critical boolean, due_at timestamptz, outcome text, done_name text)
language plpgsql stable security definer set search_path = public as $$
begin
  return query
  select r.kind, r.item_id, r.business_date, r.title, r.owner, r.owner_name, r.critical, r.due_at,
         case when x.at is null then 'missed' when x.at > r.due_at then 'late' else 'on_time' end, x.nm
  from public.acct_results r
  left join lateral (
    select k.done_at at, k.done_name nm from public.acct_done k where r.kind = 'line' and k.line_id = r.item_id and k.business_date = r.business_date and k.check_result is distinct from 'redo'
    union all
    select t.done_at, t.done_name from public.task_done t where r.kind = 'task' and t.task_id = r.item_id and t.business_date = r.business_date) x on true
  where r.store = s and r.business_date between d0 and d1 and not (r.kind = 'task' and public.acct_task_excused(r.item_id, r.business_date));
end $$;
create or replace function public.acct_pattern(p_store text)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare d1 date := public.store_today(); d0 date := d1 - 13; boss boolean := public.is_admin();
begin
  perform public.acct_need(p_store, 'checklists.run');
  return (with o as (select * from public.acct_outcomes(p_store, d0, d1))
    select jsonb_build_object('due', count(*), 'on_time', count(*) filter (where outcome = 'on_time'), 'from', d0,
      'days', (select coalesce(jsonb_agg(jsonb_build_object('d', business_date, 'due', n, 'ok', k) order by business_date), '[]')
               from (select business_date, count(*) n, count(*) filter (where outcome = 'on_time') k from o group by 1) z),
      'lines', (select coalesce(jsonb_agg(jsonb_build_object('title', title, 'critical', c, 'missed', m, 'late', l, 'due', n) order by m desc, l desc, title), '[]')
                from (select item_id, max(title) title, bool_or(critical) c, count(*) n, count(*) filter (where outcome = 'missed') m, count(*) filter (where outcome = 'late') l
                      from o group by 1 having count(*) filter (where outcome <> 'on_time') >= 2 order by 5 desc, 6 desc limit 15) z),
      -- People: only someone whose performance this manager can already see
      'people', (select coalesce(jsonb_agg(jsonb_build_object('name', nm, 'missed', m, 'late', l, 'due', n) order by m desc, l desc, nm), '[]')
                 from (select owner, max(owner_name) nm, count(*) n, count(*) filter (where outcome = 'missed') m, count(*) filter (where outcome = 'late') l
                       from o where owner is not null and (case when boss then owner <> auth.uid() and (public.my_role() = 'owner' or public.acct_ranked(owner)) else public.acct_ranked(owner) end)
                       group by 1 having count(*) filter (where outcome <> 'on_time') >= 2) z))
    from o);
end $$;
create or replace function public.acct_ranked(p_emp uuid)
returns boolean language plpgsql stable security definer set search_path = public as $$
begin
  if to_regprocedure('public.perf_can(uuid)') is null then return false; end if;
  return public.perf_can(p_emp);
end $$;

-- ============ Morning brief ============
create or replace function public.acct_brief_for(s text, d date)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare r jsonb; rep jsonb := null; wo jsonb := null; td jsonb := null; shut boolean := public.acct_closed(s, d); nx timestamptz := ((d + 1) + time '04:00') at time zone 'America/Chicago';
begin
  select jsonb_build_object('due', count(*), 'on_time', count(*) filter (where outcome = 'on_time'), 'late', count(*) filter (where outcome = 'late'),
           'missed', count(*) filter (where outcome = 'missed'),
           'list', coalesce(jsonb_agg(jsonb_build_object('title', title, 'who', owner_name, 'critical', critical, 'kind', kind, 'due', due_at) order by critical desc, due_at) filter (where outcome = 'missed'), '[]'))
  into r from public.acct_outcomes(s, d, d);
  r := r || jsonb_build_object(
    'off', (select coalesce(jsonb_agg(jsonb_build_object('title', l.title, 'kind', l.kind, 'value', x.value, 'note', x.note, 'who', x.done_name)), '[]')
            from public.acct_done x join public.acct_lines l on l.id = x.line_id where l.store = s and x.business_date = d and x.out_of_range),
    'unchecked', (select coalesce(jsonb_agg(l.title order by l.due_time), '[]') from public.acct_done x join public.acct_lines l on l.id = x.line_id
                  where l.store = s and x.business_date = d and l.critical and x.check_result is null));
  if to_regclass('public.shift_reports') is not null then
    select jsonb_object_agg(v.sh, case when shut then 'closed' when x.at is null and now() < v.lim then 'waiting' when x.at is null then 'missing' when x.at > v.lim then 'late' else 'on time' end) into rep
    from (values ('AM', (d + time '17:00') at time zone 'America/Chicago'), ('PM', nx)) v(sh, lim)
    left join lateral (select min(q.created_at) at from public.shift_reports q where q.store = s and q.business_date = d and q.shift = v.sh) x on true;
  end if;
  if to_regclass('public.work_orders') is not null then
    select jsonb_build_object('open', count(*), 'urgent', count(*) filter (where priority = 'Urgent'), 'oldest', min(created_at),
             'old', count(*) filter (where created_at < now() - interval '7 days')) into wo
    from public.work_orders where store = s and status <> 'Resolved';
  end if;
  if to_regclass('public.task_defs') is not null then
    select jsonb_build_object('due', count(*), 'done', count(*) filter (where x.id is not null)) into td
    from public.task_defs t left join public.task_done x on x.task_id = t.id and x.business_date = d
    where t.store = s and t.active and public.task_on(t, d) and not public.acct_task_excused(t.id, d);
  end if;
  return jsonb_build_object('store', s, 'live', public.acct_live(s), 'closed', shut, 'checks', r, 'reports', rep, 'work_orders', wo, 'tasks', td,
    'two_weeks', (select jsonb_build_object('due', count(*), 'on_time', count(*) filter (where outcome = 'on_time')) from public.acct_outcomes(s, d - 13, d)));
end $$;
-- Owner: both stores. GM: their own.
create or replace function public.acct_brief(p_date date default null)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare d date := coalesce(p_date, public.store_today() - 1);
begin
  if not public.is_admin() then raise exception 'not allowed'; end if;
  return jsonb_build_object('date', d, 'stores', (select coalesce(jsonb_agg(public.acct_brief_for(store, d) order by store), '[]') from public.acct_stores where public.can_store(store)));
end $$;
-- Runs every 5 minutes from 8:00 to 8:55 AM Central, and sends once.
create or replace function public.acct_brief_send()
returns void language plpgsql security definer set search_path = public as $$
declare d date := public.store_today() - 1; zero uuid := '00000000-0000-0000-0000-000000000000'; txt text := ''; b jsonb; s text; k int; ps text; who uuid[] := public.acct_directors();
begin
  if not (select brief from public.acct_config where id = 1) or extract(hour from now() at time zone 'America/Chicago') <> 8 then return; end if;
  insert into public.acct_alerts (kind, item_id, business_date, level, store, sent_to) values ('brief', zero, d, 'brief', 'all', who) on conflict do nothing;
  get diagnostics k = row_count; if k = 0 then return; end if;
  for s in select store from public.acct_stores order by store desc loop
    b := public.acct_brief_for(s, d); ps := '';
    if (b->>'closed')::boolean then ps := 'closed';
    else
      if (b->'checks'->>'due')::int > 0 then ps := round(100.0 * (b->'checks'->>'on_time')::int / (b->'checks'->>'due')::int) || '% on time, ' || (b->'checks'->>'missed') || ' missed'; end if;
      select ps || coalesce(string_agg(case when ps = '' and n = 1 then '' else ', ' end || e.key || ' report ' || e.value, '' order by e.key), '') into ps
      from (select e.*, row_number() over (order by key) n from jsonb_each_text(coalesce(b->'reports', '{}')) e where e.value in ('missing','late')) e;
      if coalesce((b->'work_orders'->>'urgent')::int, 0) > 0 then ps := ps || case when ps = '' then '' else ', ' end || (b->'work_orders'->>'urgent') || ' urgent work order(s)'; end if;
      if ps = '' then ps := 'nothing missed'; end if;
    end if;
    txt := txt || case when txt = '' then '' else ' · ' end || s || ': ' || ps;
  end loop;
  perform public.acct_push(who, 'Morning brief', txt, '#brief', 'acct-brief');
end $$;

-- ============ GMs see only their ticked stores (off until the Owner turns it on) ============
create or replace function public.gm_limited()
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((select one_store_gms from public.acct_config where id = 1), false);
$$;
create or replace function public.all_stores_role(r text)
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce(r = 'owner' or (r = 'gm' and not public.gm_limited()), false);
$$;
-- Owner, or a GM who isn't limited to their stores.
create or replace function public.admin_all()
returns boolean language sql stable security definer set search_path = public as $$ select public.all_stores_role(public.my_role()); $$;
-- Someone at one of my stores. New sign-ups have no store yet, so the store they asked for counts.
create or replace function public.person_mine(p uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select p = auth.uid() or public.admin_all() or public.my_role() <> 'gm' or exists (select 1 from public.profiles t where t.id = p and (t.role = 'owner'
    or (case when cardinality(t.stores) > 0 then t.stores else array_remove(array[t.home_store], null) end) && public.my_stores()
    or (cardinality(t.stores) = 0 and t.home_store is null)));
$$;

create or replace function public.acct_uuid(t text)
returns uuid language plpgsql immutable as $$ begin return t::uuid; exception when others then return null; end $$;
create or replace function public.ops_review_mine(p_review uuid)
returns boolean language plpgsql stable security definer set search_path = public as $$
begin
  return public.admin_all() or exists (select 1 from public.ops_reviews r where r.id = p_review and public.can_store(r.store));
end $$;

-- ============ Team members report problems and see only their own (off until the Owner turns it on) ============
do $$
begin
  if to_regclass('public.work_orders') is null then return; end if;
  drop policy if exists "read work orders" on public.work_orders;
  create policy "read work orders" on public.work_orders for select to authenticated
    using (((public.has_perm('workorders.submit') or public.has_perm('workorders.manage')) and public.can_store(store))
           or (created_by = auth.uid() and public.has_perm('workorders.report')));
  drop policy if exists "submit work orders" on public.work_orders;
  create policy "submit work orders" on public.work_orders for insert to authenticated
    with check ((public.has_perm('workorders.submit') or public.has_perm('workorders.report')) and public.can_store(store));
  drop policy if exists "upload work order photos" on storage.objects;
  create policy "upload work order photos" on storage.objects for insert to authenticated
    with check (bucket_id = 'workorder-photos' and (public.has_perm('workorders.submit') or public.has_perm('workorders.report')) and public.can_store_slug((storage.foldername(name))[1]));
  drop policy if exists "view work order photos" on storage.objects;
  create policy "view work order photos" on storage.objects for select to authenticated
    using (bucket_id = 'workorder-photos' and (((public.has_perm('workorders.submit') or public.has_perm('workorders.manage')) and public.can_store_slug((storage.foldername(name))[1]))
           or exists (select 1 from public.work_orders w where w.id::text = (storage.foldername(name))[2] and w.created_by = auth.uid())));
end $$;
-- Keep the switch as it was if this file (or rbac.sql) is run again.
insert into public.role_permissions (role, perm) select 'crew', 'workorders.report' from public.acct_config where crew_reports on conflict do nothing;

-- ============ Setup page (Owner only) ============
create or replace function public.acct_jobs()
returns table (job text, last_ok boolean, last_run timestamptz)
language plpgsql stable security definer set search_path = public as $$
begin
  return query execute 'select j.jobname::text, r.status is null or r.status <> ''failed'', r.start_time from cron.job j
    left join lateral (select status, start_time from cron.job_run_details d where d.jobid = j.jobid order by start_time desc nulls last limit 1) r on true where j.active';
exception when others then return;
end $$;
create or replace function public.acct_setup()
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare f jsonb;
begin
  if coalesce(public.my_role(), '') <> 'owner' then raise exception 'not allowed'; end if;
  with want(sort, name, file, probe, job) as (values
    (1,'Phone notifications','notify.sql','push_send',null), (2,'Shift reports','reports.sql','shift_reports',null),
    (3,'Review Previous Shift','handoff.sql','my_handoff',null), (4,'Shift report reminders','rpduty.sql','report_duty','report-reminders'),
    (5,'Shift report notifications','rpnotify.sql','notify_shift_report',null), (6,'Homebase schedule','homebase.sql','shifts','homebase-sync'),
    (7,'Assigned tasks','tasks.sql','task_defs',null), (8,'Tasks go to who’s scheduled','taskshift.sql','scheduled_on',null), (9,'Task photos','taskphoto.sql','task_photo_can_upload',null),
    (10,'Closed days','holidays.sql','store_closed','closed-days'), (11,'Work orders','workorders.sql','work_orders',null),
    (12,'Announcement audiences','annaudience.sql','ann_for_user',null), (13,'Announcement reactions and reads','anncx.sql','announcement_reads',null), (14,'Announcement photos and video','annmedia.sql','=announcements.photo_paths',null),
    (15,'Managers’ chat','mgrchat.sql','manager_notes',null), (16,'Forms and polls','forms.sql','forms','form-reminders'), (17,'Edit a form after sending','forms_edit.sql','update_form',null),
    (18,'Personal titles','title.sql','=profiles.title',null), (19,'Phone numbers','phone.sql','set_my_phone',null), (20,'Profile photos','avatars.sql','set_my_avatar',null),
    (21,'Email invites','invites.sql','invites',null), (22,'Gold Stars','stars.sql','gold_stars',null), (23,'Write-ups','writeups.sql','writeups',null), (24,'Attendance','attendance.sql','attendance_incidents',null),
    (25,'My Performance','perf.sql','performance',null), (26,'Training modules','training_modules.sql','training_assignments','training-reminders'), (27,'Training Academy','academy.sql','training_academy_team',null),
    (28,'Front/back of house tags','positions.sql','set_positions',null), (29,'To-do list','todo.sql','my_todos',null), (30,'Store calendar','calendar.sql','store_events',null),
    (31,'Commissary','commissary.sql','commissary_requests',null), (32,'CPK walkthroughs','cpk.sql','cpk_walkthroughs',null), (33,'Store competition','comp.sql','comp_weeks',null),
    (34,'Motivational messages','motivate.sql','motivation_tick','motivation-tick'), (35,'Personnel files','personnel.sql','pf_can',null), (36,'Birthdays and anniversaries','celebrations.sql','pf_can_as','celebrations'),
    (37,'Command Center numbers','command.sql','store_weeks',null), (38,'Weekly Operations Review','review.sql','ops_reviews','ops-review'), (39,'Checklists and alerts','accountability.sql','acct_lines','acct-tick')),
  jobs as (select * from public.acct_jobs()),
  chk as (select w.*, case when left(w.probe, 1) = '=' then exists (select 1 from information_schema.columns c where c.table_schema = 'public' and c.table_name = split_part(substr(w.probe, 2), '.', 1) and c.column_name = split_part(w.probe, '.', 2))
                           else to_regclass('public.' || w.probe) is not null or exists (select 1 from pg_proc p where p.pronamespace = 'public'::regnamespace and p.proname = w.probe) end there,
                 j.job is not null has_job, j.last_ok, j.last_run from want w left join jobs j on j.job = w.job)
  select jsonb_agg(jsonb_build_object('name', name, 'file', file, 'state',
      case when not there then 'off' when job is not null and not has_job then 'timer' when job is not null and not last_ok then 'failed' else 'on' end, 'last', last_run) order by sort) into f from chk;
  return jsonb_build_object('features', f, 'patches', public.acct_patches(),
    'config', (select to_jsonb(c) - 'id' from public.acct_config c where id = 1),
    'stores', (select jsonb_agg(jsonb_build_object('store', s.store, 'live', s.live, 'since', s.live_since,
                 'lines', (select count(*) from public.acct_lines l where l.store = s.store and l.active),
                 'critical', (select count(*) from public.acct_lines l where l.store = s.store and l.active and l.critical),
                 'am', (select full_name from public.profiles where id = public.acct_mic(s.store, public.store_today(), 'AM')),
                 'pm', (select full_name from public.profiles where id = public.acct_mic(s.store, public.store_today(), 'PM')),
                 'gms', (select coalesce(jsonb_agg(p.full_name order by p.full_name), '[]') from public.profiles p where p.id = any (public.acct_gms(s.store)) and p.role in ('gm','lead_manager'))) order by s.store desc) from public.acct_stores s),
    'gms', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'name', full_name, 'stores', stores) order by full_name), '[]') from public.profiles where status = 'active' and role = 'gm'),
    'owners', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'name', full_name, 'on', id = any (public.acct_directors())) order by full_name), '[]') from public.profiles where status = 'active' and (role in ('owner','gm'))));
end $$;
create or replace function public.acct_switch(p_key text, p_on boolean)
returns void language plpgsql security definer set search_path = public as $$
declare s text; n text;
begin
  if coalesce(public.my_role(), '') <> 'owner' then raise exception 'not allowed'; end if;
  if p_key like 'live:%' then
    s := substr(p_key, 6);
    if not exists (select 1 from public.acct_stores where store = s) then raise exception 'not allowed'; end if;
    if p_on and not exists (select 1 from public.acct_lines where store = s and active) then raise exception 'Add % checklist lines first.', s; end if;
    update public.acct_stores set live = p_on, live_since = case when p_on and not live then now() else live_since end where store = s;
  elsif p_key = 'brief' then update public.acct_config set brief = p_on where id = 1;
  elsif p_key = 'one_store' then
    select string_agg(full_name, ', ') into n from public.profiles where status = 'active' and role = 'gm' and cardinality(stores) = 0;
    if p_on and n is not null then raise exception 'Tick a store for % first.', n; end if;
    if p_on and exists (select 1 from jsonb_array_elements(public.acct_patches()) x where not (x->>'ok')::boolean) then raise exception 'Run accountability.sql again first. Part of the app isn''t ready for this.'; end if;
    update public.acct_config set one_store_gms = p_on where id = 1;
  elsif p_key = 'crew_reports' then
    update public.acct_config set crew_reports = p_on where id = 1;
    if p_on then insert into public.role_permissions (role, perm) values ('crew','workorders.report') on conflict do nothing;
    else delete from public.role_permissions where role = 'crew' and perm = 'workorders.report'; end if;
  else raise exception 'not allowed'; end if;
  perform public.audit('setup changed', null, p_key, jsonb_build_object('on', p_on));
end $$;
create or replace function public.acct_gm_stores(p_gm uuid, p_stores text[])
returns void language plpgsql security definer set search_path = public as $$
begin
  if coalesce(public.my_role(), '') <> 'owner' or not exists (select 1 from public.profiles where id = p_gm and role = 'gm') then raise exception 'not allowed'; end if;
  if public.gm_limited() and coalesce(cardinality(p_stores), 0) = 0 then raise exception 'Leave at least one store ticked.'; end if;
  update public.profiles set stores = coalesce(p_stores, '{}'), updated_at = now(), updated_by = auth.uid() where id = p_gm;   -- logged by audit_profile_change
end $$;
create or replace function public.acct_set_directors(p_ids uuid[])
returns void language plpgsql security definer set search_path = public as $$
begin
  if coalesce(public.my_role(), '') <> 'owner' then raise exception 'not allowed'; end if;
  if coalesce(cardinality(p_ids), 0) = 0 or exists (select 1 from unnest(p_ids) i where not exists (select 1 from public.profiles where id = i and status = 'active' and role in ('owner','gm'))) then
    raise exception 'Pick at least one person.'; end if;
  update public.acct_config set directors = p_ids where id = 1;
  perform public.audit('setup changed', null, 'directors', jsonb_build_object('to', p_ids));
end $$;

-- ============ Small changes to functions already in the database ============
-- Each row: function, text to find, text to put in its place (every place it appears). Skipped if that file was never run.
create table if not exists public.acct_patch_log (sig text, find text, put text, ok boolean not null, primary key (sig, find));
alter table public.acct_patch_log enable row level security;
revoke all on public.acct_patch_log from anon, authenticated;
create or replace function public.acct_patches()
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('part', split_part(replace(sig, 'public.', ''), '(', 1), 'ok', ok) order by ok, sig), '[]')
  from (select l.sig, bool_and(position(l.put in replace(pg_get_functiondef(to_regprocedure(l.sig)), E'\r', '')) > 0) ok
        from public.acct_patch_log l where to_regprocedure(l.sig) is not null group by 1) z;
$$;
do $$
declare r record; fn regprocedure; def text;
begin
  delete from public.acct_patch_log;
  for r in select * from (values
    -- One business week, Wednesday to Tuesday
    ('public.store_task_progress(text)', '((extract(isodow from d)::int) - 1)', '((extract(isodow from d)::int + 4) % 7)'),
    ('public.performance(uuid,text,date)', '(extract(isodow from ref)::int - 1)', '((extract(isodow from ref)::int + 4) % 7)'),
    -- A task due after midnight belongs to the same business day
    ('public.performance(uuid,text,date)', 'else dd.d + t.due_time end', 'when t.due_time < time ''04:00'' then (dd.d + 1) + t.due_time else dd.d + t.due_time end'),
    -- GMs limited to their stores
    ('public.my_stores()', 'public.is_admin()', 'public.admin_all()'),
    ('public.user_can_store(uuid,text)', 'pr.role in (''owner'',''gm'')', 'public.all_stores_role(pr.role)'),
    ('public.perf_can(uuid)', 'm.role in (''owner'',''gm'')', 'public.all_stores_role(m.role)'),
    ('public.perf_people()', 'p.role in (''owner'',''gm'')', 'public.all_stores_role(p.role)'),
    ('public.task_people()', 'p.role in (''owner'',''gm'')', 'public.all_stores_role(p.role)'),
    ('public.star_targets()', 'p.role in (''owner'',''gm'')', 'public.all_stores_role(p.role)'),
    ('public.award_star(uuid,uuid,text,text,uuid,uuid)', 't.role in (''owner'',''gm'')', 'public.all_stores_role(t.role)'),
    ('public.writeup_targets()', 'p.role in (''owner'',''gm'')', 'public.all_stores_role(p.role)'),
    ('public.writeup_targets()', 'public.is_admin()', 'public.admin_all()'),
    ('public.ann_for_user(public.announcements,uuid)', 'p.role in (''owner'',''gm'')', 'public.all_stores_role(p.role)'),
    ('public.announcement_read_counts()', 'public.is_admin()', 'public.admin_all()'),
    ('public.announcement_readers(uuid)', 'public.is_admin()', 'public.admin_all()'),
    ('public.attendance_summary(uuid)', 'public.is_admin()', 'public.admin_all()'),
    ('public.att_check(uuid,text)', 'role in (''owner'',''gm'')', 'role in (''owner'',''gm'') and public.user_can_store(id, p_store)'),
    ('public.running_late(uuid,timestamptz,text)', 'status = ''active'' and role = ''gm''', 'status = ''active'' and role = ''gm'' and public.user_can_store(id, sh.store)'),
    ('public.set_positions(uuid,text[])', 'public.is_admin()', 'public.admin_all()'),
    ('public.list_invites()', 'public.is_admin()', 'public.admin_all()'),
    ('public.cancel_invite(uuid)', 'public.is_admin()', 'public.admin_all()'),
    ('public.notify_shift_report()', 'p.role in (''owner'', ''gm'')', 'p.role in (''owner'', ''gm'') and public.user_can_store(p.id, new.store)'),
    ('public.update_person(uuid,text,text[],text,text[],text[])', '-- Nobody can give out a permission',
       E'if not public.person_mine(target) or (not public.admin_all() and me.role = ''gm'' and not (coalesce(new_stores, ''{}'') <@ (public.my_stores() || t.stores))) then\n    raise exception ''That person isn''''t at your store.'';\n  end if;\n  -- Nobody can give out a permission'),
    ('public.ops_board()', 'from public.ops_reviews order by', 'from public.ops_reviews where public.can_store(ops_reviews.store) order by'),
    ('public.ops_open(uuid)', 'status = ''open''', 'status = ''open'' and public.can_store(ops_reviews.store)'),
    ('public.ops_finish(uuid,jsonb)', 'if not public.ops_ok() then', 'if not (public.ops_ok() and public.ops_review_mine(p_review)) then'),
    ('public.ops_reopen(uuid)', 'if not public.ops_ok() then', 'if not (public.ops_ok() and public.ops_review_mine(p_review)) then'),
    ('public.ops_action_add(uuid,uuid,text,text,text,uuid,date)', 'if not public.ops_ok() then', 'if not (public.ops_ok() and public.ops_review_mine(p_review)) then'),
    ('public.ops_action_set(uuid,text,text)', 'boolean := public.ops_ok();', 'boolean := public.ops_ok() and exists (select 1 from public.ops_actions z where z.id = p_id and public.can_store(z.store));'),
    ('public.ops_people(text)', 'where public.ops_ok() and', 'where public.ops_ok() and public.can_store(p_store) and')
  ) v(sig, find, put) loop
    fn := to_regprocedure(r.sig);
    if fn is null then raise notice '% isn''t set up here, skipped', r.sig; continue; end if;
    def := replace(pg_get_functiondef(fn), E'\r', '');
    if position(r.put in def) = 0 and position(r.find in def) > 0 then
      def := replace(def, r.find, r.put); execute def;
    end if;
    insert into public.acct_patch_log values (r.sig, r.find, r.put, position(r.put in def) > 0);
  end loop;
end $$;
-- The same limit on everything read straight from a table. It only ever takes away, and only from a limited GM.
do $$
declare t text; lim constant text := 'coalesce((select public.my_role()) <> ''gm'' or (select public.admin_all()), true)';
begin
  for t in select c.relname from pg_class c join pg_attribute a on a.attrelid = c.oid and a.attname = 'store' and not a.attisdropped and a.atttypid = 'text'::regtype
           where c.relnamespace = 'public'::regnamespace and c.relkind = 'r' and c.relrowsecurity
             and exists (select 1 from pg_policies p where p.schemaname = 'public' and p.tablename = c.relname)
             and c.relname not in ('announcements') loop
    execute format('drop policy if exists "gm own stores" on public.%I', t);
    execute format('create policy "gm own stores" on public.%I as restrictive for all to authenticated using (%s or store is null or public.can_store(store)) with check (%s or store is null or public.can_store(store))', t, lim, lim);
  end loop;
  foreach t in array array['ops_values','ops_checked','ops_notes','ops_files'] loop
    if to_regclass('public.' || t) is null then continue; end if;
    execute format('drop policy if exists "gm own stores" on public.%I', t);
    execute format('create policy "gm own stores" on public.%I as restrictive for all to authenticated using (%s or public.ops_review_mine(review_id)) with check (%s or public.ops_review_mine(review_id))', t, lim, lim);
  end loop;
  if to_regclass('public.ops_files') is not null then
    drop policy if exists "gm own review files" on storage.objects;
    execute format('create policy "gm own review files" on storage.objects as restrictive for all to authenticated using (bucket_id <> ''ops-review-files'' or %s or public.ops_review_mine(public.acct_uuid((storage.foldername(name))[1])))', lim);
  end if;
  drop policy if exists "gm own people" on public.profiles;
  execute format('create policy "gm own people" on public.profiles as restrictive for select to authenticated using (%s or public.person_mine(id))', lim);
  if to_regclass('public.messages') is not null then
    drop policy if exists "gm own people" on public.messages;
    execute format('create policy "gm own people" on public.messages as restrictive for all to authenticated using (%s or public.person_mine(person_id)) with check (%s or public.person_mine(person_id))', lim, lim);
  end if;
end $$;

-- ============ Who can call what ============
do $$
declare f record;
begin
  for f in select p.oid::regprocedure sig, p.proname from pg_proc p where p.pronamespace = 'public'::regnamespace
           and (p.proname like 'acct\_%' or p.proname in ('gm_limited','all_stores_role','admin_all','person_mine','ops_review_mine')) loop
    execute format('revoke execute on function %s from public, anon, authenticated', f.sig);
    if f.proname in ('acct_flags','acct_board','acct_finish','acct_undo','acct_check','acct_set_mic','acct_hand','acct_list','acct_line_save','acct_line_remove','acct_pattern','acct_brief',
                     'acct_setup','acct_switch','acct_gm_stores','acct_set_directors','acct_uuid','admin_all','person_mine','ops_review_mine') then
      execute format('grant execute on function %s to authenticated', f.sig);
    end if;
  end loop;
end $$;

do $$
begin
  create extension if not exists pg_cron;
  perform cron.unschedule(jobid) from cron.job where jobname in ('acct-tick','acct-brief');
  perform cron.schedule('acct-tick', '*/5 * * * *', 'select public.acct_tick()');
  perform cron.schedule('acct-brief', '*/5 13,14 * * *', 'select public.acct_brief_send()');   -- 8 AM Central, summer and winter
exception when others then
  raise notice 'Alerts and the morning brief are not scheduled (%).', sqlerrm;
end $$;

-- What to look for: every row should say ready. Anything else, send it to Claude.
select x->>'part' as part, case when (x->>'ok')::boolean then 'ready' else 'NOT UPDATED' end as state from jsonb_array_elements(public.acct_patches()) x
union all select 'alerts timer', case when exists (select 1 from public.acct_jobs() where job = 'acct-tick') then 'ready' else 'NOT SCHEDULED' end
order by 2, 1;
