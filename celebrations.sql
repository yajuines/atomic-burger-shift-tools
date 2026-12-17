-- Atomic Burger: birthday and work anniversary alerts for the Owner and GMs.
-- Run in Supabase > SQL Editor AFTER personnel.sql (and notify.sql for phone notifications). Safe to run more than once.
--
-- Uses the date of birth and hire date in each personnel file.
--   Home (Owner and GMs): a "Celebrations" card with today's and the next 2 weeks' birthdays and work anniversaries.
--   Phone: one notification at about 8 AM Central on the day, listing that day's birthdays and anniversaries.
-- Everyone only hears about people whose personnel file they can open (Owner: everyone; GM: staff below GM at
-- Baton Rouge and Prairieville). Active employees only. A Feb 29 birthday counts on Feb 28 in other years.

-- Same rule as pf_can() in personnel.sql, for a given viewer (the morning job has no signed-in user).
create or replace function public.pf_can_as(p_viewer uuid, p_emp uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.profiles me, public.profiles p
    where me.id = p_viewer and me.status = 'active' and p.id = p_emp
      and (me.role = 'owner'
           or (me.role = 'gm' and p.id <> me.id and public.rank_of(p.role) < public.rank_of('gm')
               and (case when coalesce(array_length(p.stores, 1), 0) > 0 then p.stores
                         else array_remove(array[p.home_store], null) end)
                   && (select case when coalesce(array_length(x, 1), 0) = 0 then array['Baton Rouge','Prairieville'] else x end
                       from (select array(select unnest(coalesce(me.stores, '{}')) intersect select unnest(array['Baton Rouge','Prairieville'])) x) s)))
  );
$$;

-- This year's (or next year's) date for a month/day, with Feb 29 moved to Feb 28 in other years.
create or replace function public.pf_next_date(p_date date, p_from date)
returns date language sql immutable as $$
  select case when d < p_from then
              make_date(extract(year from p_from)::int + 1, extract(month from p_date)::int,
                        least(extract(day from p_date)::int, extract(day from (make_date(extract(year from p_from)::int + 1, extract(month from p_date)::int, 1) + interval '1 month - 1 day'))::int))
              else d end
  from (select make_date(extract(year from p_from)::int, extract(month from p_date)::int,
                         least(extract(day from p_date)::int, extract(day from (make_date(extract(year from p_from)::int, extract(month from p_date)::int, 1) + interval '1 month - 1 day'))::int)) d) x;
$$;

create or replace function public.pf_celebrations_as(p_viewer uuid, p_days int)
returns table (employee_id uuid, full_name text, role text, stores text[], kind text, on_date date, years int)
language sql stable security definer set search_path = public as $$
  with today as (select (now() at time zone 'America/Chicago')::date t),
  e as (
    select p.id, p.full_name, p.role, case when coalesce(array_length(p.stores, 1), 0) > 0 then p.stores else array_remove(array[p.home_store], null) end stores,
           d.birth_date, d.hire_date
    from public.profiles p join public.pf_details d on d.employee_id = p.id
    where p.status = 'active' and d.separation_date is null and public.pf_can_as(p_viewer, p.id)
  ),
  c as (
    select e.id, e.full_name, e.role, e.stores, 'birthday'::text kind, public.pf_next_date(e.birth_date, t) on_date, e.birth_date base
    from e, today where e.birth_date is not null
    union all
    select e.id, e.full_name, e.role, e.stores, 'anniversary', public.pf_next_date(e.hire_date, t), e.hire_date
    from e, today where e.hire_date is not null
  )
  select c.id, c.full_name, c.role, c.stores, c.kind, c.on_date,
         (extract(year from c.on_date) - extract(year from c.base))::int
  from c, today
  where c.on_date between t and t + greatest(0, least(coalesce(p_days, 14), 60))
    and (c.kind = 'birthday' or extract(year from c.on_date) > extract(year from c.base))   -- anniversaries start at 1 year
  order by c.on_date, c.kind, c.full_name;
$$;

-- For the signed-in Owner or GM (Home card).
create or replace function public.pf_celebrations(p_days int default 14)
returns table (employee_id uuid, full_name text, role text, stores text[], kind text, on_date date, years int)
language sql stable security definer set search_path = public as $$
  select * from public.pf_celebrations_as(auth.uid(), p_days);
$$;

-- Morning notification: one per Owner/GM with that day's birthdays and anniversaries.
create or replace function public.pf_celebrations_notify()
returns void language plpgsql security definer set search_path = public as $$
declare v record; lines text[]; n int;
begin
  for v in select id from public.profiles where status = 'active' and role in ('owner','gm') loop
    select array_agg(case when kind = 'birthday' then '🎂 ' || full_name || '''s birthday'
                          else '🎉 ' || full_name || ': ' || years || ' year' || case when years = 1 then '' else 's' end || ' with Atomic Burger' end
                     order by kind, full_name), count(*)
      into lines, n
      from public.pf_celebrations_as(v.id, 0);
    if n > 0 then
      begin
        perform public.push_send(array[v.id],
          case when n = 1 then 'Celebrate today' else n || ' celebrations today' end,
          left(array_to_string(lines, ' · '), 300), '#home', 'celebrations');
      exception when others then null;   -- notifications not set up
      end;
    end if;
  end loop;
end $$;

revoke all on function public.pf_can_as(uuid, uuid) from public, anon, authenticated;
revoke all on function public.pf_celebrations_as(uuid, int) from public, anon, authenticated;
revoke all on function public.pf_celebrations_notify() from public, anon, authenticated;
revoke all on function public.pf_celebrations(int) from public, anon;
grant execute on function public.pf_celebrations(int) to authenticated;

do $$
begin
  create extension if not exists pg_cron;
  perform cron.unschedule(jobid) from cron.job where jobname = 'celebrations';
  perform cron.schedule('celebrations', '0 14 * * *', 'select public.pf_celebrations_notify()');   -- 8 AM Central (9 AM in summer)
exception when others then
  raise notice 'Celebration notifications not scheduled (%).', sqlerrm;
end $$;
