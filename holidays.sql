-- Atomic Burger Team: closed days.
-- Run once in the Supabase SQL Editor, after the other files. Safe to run again.
-- Run it again if you ever re-run tasks.sql, taskshift.sql, perf.sql, rpduty.sql, comp.sql, commissary.sql,
-- handoff.sql, motivate.sql, training_modules.sql or academy.sql (those put back the versions without closed days).
--
-- A store is closed on a business day (4 AM to 4 AM, Central) when:
--   1. it's Thanksgiving Day, Christmas Day or New Year's Day (every store, every year), or
--   2. that store has no shifts at all in Homebase that day, not even an open one.
-- Rule 2 only counts when the schedule can be trusted: Homebase synced in the last 3 hours, and the store has
-- shifts in the week before AND the week after. A schedule that isn't posted yet never hides a working day's tasks.
--
-- On a closed day nothing is due, reminded about or counted as missed. No task is deleted: repeating tasks come
-- back the next open day, and an unfinished one-time task due that day moves to the next open day.

create or replace function public.holiday_name(d date)
returns text language sql immutable as $$
  select case when extract(month from d) = 12 and extract(day from d) = 25 then 'Christmas Day'
              when extract(month from d) = 1 and extract(day from d) = 1 then 'New Year''s Day'
              when extract(month from d) = 11 and extract(dow from d) = 4 and extract(day from d) between 22 and 28 then 'Thanksgiving Day' end;
$$;

-- Shifts are only kept for 7 days, so days closed by the schedule are written down here before they age out.
create table if not exists public.store_closed_days (
  store text not null,
  business_date date not null,
  primary key (store, business_date)
);
alter table public.store_closed_days enable row level security;   -- no policies: server only
revoke all on public.store_closed_days from anon, authenticated;

-- Why a store is closed on a business day, or null when it's open (or we can't tell).
create or replace function public.store_closed_why(st text, d date)
returns text language plpgsql stable security definer set search_path = public as $$
declare a timestamptz; b timestamptz; synced timestamptz;
begin
  if public.holiday_name(d) is not null then return public.holiday_name(d); end if;
  if d < public.store_today() - 3 then
    return (select 'No one scheduled' from public.store_closed_days c where c.store = st and c.business_date = d);
  end if;
  if to_regclass('public.shifts') is null or to_regclass('public.push_config') is null then return null; end if;
  a := (d + time '04:00') at time zone 'America/Chicago';
  b := (d + 1 + time '04:00') at time zone 'America/Chicago';
  if exists (select 1 from public.shifts s where s.store = st and s.start_at >= a and s.start_at < b) then return null; end if;
  if not exists (select 1 from public.shifts s where s.store = st and s.start_at >= a - interval '7 days' and s.start_at < a)
     or not exists (select 1 from public.shifts s where s.store = st and s.start_at >= b and s.start_at < b + interval '7 days') then
    return null;
  end if;
  select value::timestamptz into synced from public.push_config where key = 'homebase_synced';
  if synced is null or synced < least(now(), b) - interval '3 hours' then return null; end if;
  return 'No one scheduled';
end $$;
create or replace function public.store_closed(st text, d date)
returns boolean language sql stable security definer set search_path = public as $$
  select public.store_closed_why(st, d) is not null;
$$;
-- The nearest open day going forward (step 1) or back (step -1), starting from d itself.
create or replace function public.open_day(st text, d date, step int)
returns date language plpgsql stable security definer set search_path = public as $$
declare x date := d;
begin
  for i in 1..14 loop
    exit when not public.store_closed(st, x);
    x := x + step;
  end loop;
  return x;
end $$;
revoke execute on function public.store_closed_why(text, date) from public, anon, authenticated;
revoke execute on function public.store_closed(text, date) from public, anon, authenticated;
revoke execute on function public.open_day(text, date, int) from public, anon, authenticated;

-- For the app: which of my stores are closed on a day, and why.
create or replace function public.closed_stores(p_date date default null)
returns table (store text, why text)
language sql stable security definer set search_path = public as $$
  select s, public.store_closed_why(s, coalesce(p_date, public.store_today()))
  from unnest(array['Baton Rouge','Prairieville','Veterans']) s
  where public.is_approved() and public.can_store(s)
    and public.store_closed_why(s, coalesce(p_date, public.store_today())) is not null;
$$;
revoke execute on function public.closed_stores(date) from public, anon;
grant execute on function public.closed_stores(date) to authenticated;

-- Every hour: write down days closed by the schedule, and move unfinished one-time tasks to the next open day.
create or replace function public.closed_days_tick()
returns void language plpgsql security definer set search_path = public as $$
declare t0 date := public.store_today(); st text; d date;
begin
  foreach st in array array['Baton Rouge','Prairieville','Veterans'] loop
    for d in select g::date from generate_series(t0 - 3, t0 - 1, interval '1 day') g loop
      if public.store_closed_why(st, d) = 'No one scheduled' then
        insert into public.store_closed_days (store, business_date) values (st, d) on conflict do nothing;
      end if;
    end loop;
  end loop;
  if to_regclass('public.task_defs') is null then return; end if;
  execute format($q$
    update public.task_defs t set start_date = public.open_day(t.store, t.start_date, 1)
    where t.active and t.repeat = 'once' and t.start_date between $1 - 3 and $1
      and public.store_closed(t.store, t.start_date)
      and not exists (select 1 from public.task_done x where x.task_id = t.id) %s $q$,
    case when to_regclass('public.task_exceptions') is not null
         then 'and not exists (select 1 from public.task_exceptions e where e.task_id = t.id)' else '' end) using t0;
end $$;
revoke execute on function public.closed_days_tick() from public, anon, authenticated;

-- ---------- Tasks: nothing falls on a closed day ----------
do $$
begin
  if to_regclass('public.task_defs') is not null then
    execute $f$
      create or replace function public.task_on(t public.task_defs, d date)
      returns boolean language sql stable as $b$
        select case when d >= t.start_date and case t.repeat
            when 'once' then d = t.start_date
            when 'daily' then true
            when 'weekdays' then extract(dow from d)::int = any (t.weekdays)
            when 'weekly' then extract(dow from d) = extract(dow from t.start_date)
          end then not public.store_closed(t.store, d) else false end;
      $b$ $f$;
  end if;
  -- Commissary tasks aren't tied to a store's schedule, so only the holidays apply.
  if to_regclass('public.commissary_tasks') is not null then
    execute $f$
      create or replace function public.comm_due(t public.commissary_tasks, d date)
      returns boolean language sql immutable as $b$
        select t.active and d >= t.start_date and public.holiday_name(d) is null;
      $b$ $f$;
  end if;
end $$;

-- ---------- Everything else: add the closed-day check to the functions already in the database ----------
-- Each row: function, text to find, text to put in its place. Skipped if that file was never run, or it's already done.
do $$
declare r record; fn regprocedure; def text;
begin
  for r in select * from (values
    -- My tasks, a store's tasks and close-out: also no "overdue" leftovers on a closed day
    ('public.tasks_for(date,boolean)', 'where t.active', 'where t.active and not public.store_closed(t.store, d)'),
    ('public.close_review(text,date)', 'where t.store = p_store and t.active', 'where t.store = p_store and t.active and not public.store_closed(p_store, d)'),
    -- AM/PM shift report duty and its reminder
    ('public.report_duty(uuid,date)', 'where d.bd = coalesce(p_date, public.store_today())',
       'where d.bd = coalesce(p_date, public.store_today()) and not public.store_closed(d.store, d.bd)'),
    -- Store competition: closed days need no tasks and no shift reports
    ('public.comp_auto(date,text)', 'generate_series($1::date, $2::date, interval ''1 day'') g)',
       'generate_series($1::date, $2::date, interval ''1 day'') g where not public.store_closed($3, g::date))'),
    -- Review Previous Shift: the morning after a closed day looks back to the last day the store was open
    ('public.my_handoff()', 'pd := bd - 1;', 'pd := public.open_day(s.store, bd - 1, -1);'),
    -- Commissary completion numbers
    ('public.comm_overview()', 'where t.active and g::date >= t.start_date', 'where t.active and public.holiday_name(g::date) is null and g::date >= t.start_date'),
    -- Automatic notifications
    ('public.motivation_tick()', 'if not coalesce((select enabled from public.motivation_settings where id = 1), false) then',
       'if public.holiday_name(public.store_today()) is not null or not coalesce((select enabled from public.motivation_settings where id = 1), false) then'),
    ('public.training_reminders()', 'if not (select reminders from public.training_settings where id = 1) then',
       'if public.holiday_name(public.store_today()) is not null or not (select reminders from public.training_settings where id = 1) then')
  ) v(sig, find, put) loop
    fn := to_regprocedure(r.sig);
    if fn is null then raise notice '% isn''t set up here, skipped', r.sig; continue; end if;
    def := replace(pg_get_functiondef(fn), E'\r', '');
    if position(r.put in def) > 0 then continue; end if;
    if position(r.find in def) = 0 then raise notice '% isn''t the version this file expects, skipped', r.sig; continue; end if;
    execute replace(def, r.find, r.put);
  end loop;
end $$;

do $$
begin
  create extension if not exists pg_cron;
  perform cron.unschedule(jobid) from cron.job where jobname = 'closed-days';
  perform cron.schedule('closed-days', '11 * * * *', 'select public.closed_days_tick()');
exception when others then
  raise notice 'Closed-day clean-up not scheduled (%).', sqlerrm;
end $$;

-- Shows what the app will treat as closed over the next week. A "NOT UPDATED" row means that part still ignores closed days.
select g::date::text as closed_day, s as store, public.store_closed_why(s, g::date) as why
from unnest(array['Baton Rouge','Prairieville','Veterans']) s, generate_series(public.store_today(), public.store_today() + 8, interval '1 day') g
where public.store_closed(s, g::date)
union all
select 'NOT UPDATED', p.proname, 'Send this name to Claude'
from pg_proc p where p.pronamespace = 'public'::regnamespace
  and p.proname in ('tasks_for','close_review','report_duty','comp_auto','my_handoff','comm_overview','motivation_tick','training_reminders')
  and p.prosrc !~ 'store_closed|holiday_name|open_day'
order by 1, 2;
