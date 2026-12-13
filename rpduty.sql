-- Atomic Burger Team: shift report duty for the AM and PM manager, with a reminder before their shift ends.
-- Run once in the Supabase SQL editor, after homebase.sql and reports.sql. Safe to run again.
--
-- From the Homebase schedule: a Shift Manager or higher scheduled at a store is that day's
--   AM manager if their shift starts before 2 PM, and
--   PM manager if it ends at 8 PM or later (a double counts as both).
-- They see "Shift report due" on Home, and get one phone reminder 30 minutes before their shift ends
-- if that store's report for that shift hasn't been submitted yet. Anyone with reports.submit can still submit.

create table if not exists public.report_reminders_sent (
  shift_id bigint not null,
  shift text not null check (shift in ('AM','PM')),
  sent_at timestamptz not null default now(),
  primary key (shift_id, shift)
);
alter table public.report_reminders_sent enable row level security;   -- no policies: server only

-- Duties for one person (default: me), today's business date by default.
create or replace function public.report_duty(p_user uuid default null, p_date date default null)
returns table (shift_id bigint, store text, business_date date, shift text, start_at timestamptz, end_at timestamptz, submitted boolean)
language sql stable security definer set search_path = public as $$
  with me as (select coalesce(p_user, auth.uid()) id),
  s as (
    select sh.id, sh.store, sh.start_at, sh.end_at,
           ((sh.start_at at time zone 'America/Chicago') - interval '4 hours')::date bd,
           (sh.start_at at time zone 'America/Chicago')::time st,
           (sh.end_at at time zone 'America/Chicago') le, (sh.start_at at time zone 'America/Chicago')::date sd
    from public.shifts sh join me on sh.user_id = me.id
    join public.profiles p on p.id = sh.user_id
    where not sh.is_open and p.status = 'active'
      and p.role in ('owner','gm','lead_manager','shift_manager')
      and public.user_has_perm(p.id, 'reports.submit')
      and (p_user is null or p_user = auth.uid() or auth.uid() is null)   -- only your own (or the server)
  ),
  d as (
    select id, store, bd, 'AM'::text sh, start_at, end_at from s where st < time '14:00'
    union all
    select id, store, bd, 'PM', start_at, end_at from s where le::date > sd or le::time >= time '20:00'
  )
  select d.id, d.store, d.bd, d.sh, d.start_at, d.end_at,
         exists (select 1 from public.shift_reports r where r.store = d.store and r.business_date = d.bd and r.shift = d.sh)
  from d
  where d.bd = coalesce(p_date, public.store_today())
  order by d.start_at, d.sh;
$$;
revoke execute on function public.report_duty(uuid, date) from public, anon;
grant execute on function public.report_duty(uuid, date) to authenticated;

-- Every 5 minutes: remind the AM/PM manager 30 minutes before their shift ends, once, if the report isn't in.
create or replace function public.report_reminders()
returns void language plpgsql security definer set search_path = public as $$
declare x record;
begin
  for x in
    select sh.user_id uid, d.*
    from public.shifts sh
    cross join lateral public.report_duty(sh.user_id, ((sh.start_at at time zone 'America/Chicago') - interval '4 hours')::date) d
    where sh.end_at between now() and now() + interval '31 minutes' and not sh.is_open and sh.user_id is not null
      and d.shift_id = sh.id and not d.submitted
      and not exists (select 1 from public.report_reminders_sent r where r.shift_id = d.shift_id and r.shift = d.shift)
  loop
    insert into public.report_reminders_sent (shift_id, shift) values (x.shift_id, x.shift) on conflict do nothing;
    perform public.push_send(array[x.uid], '📝 ' || x.shift || ' shift report due · ' || x.store,
      'Your shift ends at ' || to_char(x.end_at at time zone 'America/Chicago', 'FMHH12:MI AM') || '. Submit the ' || x.shift || ' report before you leave.',
      '#reports', 'rpdue-' || x.shift_id || '-' || x.shift);
  end loop;
  delete from public.report_reminders_sent where sent_at < now() - interval '14 days';
end $$;
revoke execute on function public.report_reminders() from public, anon, authenticated;

do $$
begin
  create extension if not exists pg_cron;
  perform cron.unschedule(jobid) from cron.job where jobname = 'report-reminders';
  perform cron.schedule('report-reminders', '*/5 * * * *', 'select public.report_reminders()');
exception when others then
  raise notice 'Shift report reminders not scheduled (%).', sqlerrm;
end $$;
