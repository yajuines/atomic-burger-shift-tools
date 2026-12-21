-- Atomic Burger Team: Review Previous Shift handoff.
-- Run once in the Supabase SQL editor, after reports.sql, homebase.sql, rpduty.sql and tasks.sql. Safe to run again.
--
-- When a Shift Manager or higher opens the app during their scheduled Homebase shift (from 30 minutes before it
-- starts until it ends), they first see the report for the shift right before theirs at the same store:
--   AM shift  -> the previous business day's PM report
--   PM shift  -> today's AM report
-- A shift is AM if it starts before 2 PM, otherwise PM (same rule as the shift report duty). A business day runs until 4 AM.
-- The app has no clock-in feed (Homebase only sends the schedule), so the schedule is what triggers it.
--
-- "Mark as Reviewed" saves who reviewed which report and when. It shows once per manager per shift.
-- If the previous report wasn't submitted, the manager can continue; if that report comes in later, it shows again.
-- Nobody can edit or delete a review. Reviews are visible to the same people who can read the report.

create table if not exists public.shift_handoff_reviews (
  id uuid primary key,                                  -- made by the phone, so a double tap can't save twice
  user_id uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  reviewer_name text not null default '',
  store text not null check (store in ('Baton Rouge','Prairieville','Veterans')),
  business_date date not null,                          -- the reviewer's shift
  shift text not null check (shift in ('AM','PM')),
  shift_id bigint,                                      -- Homebase shift id
  report_id uuid references public.shift_reports(id),   -- null = no report had been submitted
  reviewed_at timestamptz not null default now()
);
create index if not exists handoff_reviews_mine on public.shift_handoff_reviews (user_id, store, business_date, shift);
create index if not exists handoff_reviews_report on public.shift_handoff_reviews (report_id);
alter table public.shift_handoff_reviews enable row level security;
revoke all on public.shift_handoff_reviews from anon, authenticated;
grant select on public.shift_handoff_reviews to authenticated;
drop policy if exists handoff_reviews_read on public.shift_handoff_reviews;
create policy handoff_reviews_read on public.shift_handoff_reviews for select to authenticated
  using ((public.has_perm('reports.submit') or public.has_perm('reports.review')) and public.can_store(store));

-- My current shift and the handoff waiting for me, or null when I'm not on a scheduled manager shift right now.
create or replace function public.my_handoff()
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare
  me uuid := auth.uid();
  s public.shifts;
  bd date; cur text; pd date; psh text;
  r public.shift_reports;
  rv public.shift_handoff_reviews;
  tasks jsonb := '[]'::jsonb;
  prep jsonb := '[]'::jsonb;
  open_n int := 0;
begin
  if me is null then return null; end if;
  if not exists (select 1 from public.profiles p where p.id = me and p.status = 'active'
                 and p.role in ('owner','gm','lead_manager','shift_manager')) then return null; end if;
  if not (public.has_perm('reports.submit') or public.has_perm('reports.review')) then return null; end if;

  select sh.* into s from public.shifts sh
  where sh.user_id = me and not sh.is_open and public.can_store(sh.store)
    and now() between sh.start_at - interval '30 minutes' and sh.end_at
  order by sh.start_at limit 1;
  if s.id is null then return null; end if;

  bd  := ((s.start_at at time zone 'America/Chicago') - interval '4 hours')::date;
  cur := case when (s.start_at at time zone 'America/Chicago')::time < time '14:00' then 'AM' else 'PM' end;
  if cur = 'AM' then pd := bd - 1; psh := 'PM'; else pd := bd; psh := 'AM'; end if;

  select * into r from public.shift_reports
  where store = s.store and business_date = pd and shift = psh
  order by created_at desc limit 1;

  select * into rv from public.shift_handoff_reviews
  where user_id = me and store = s.store and business_date = bd and shift = cur
  order by (report_id is not null) desc, reviewed_at desc limit 1;

  -- Tasks from the previous shift's day that nobody marked done. Person tasks only for people who assign tasks.
  if to_regclass('public.task_defs') is not null then
    select coalesce(jsonb_agg(jsonb_build_object('title', x.title, 'who', x.who, 'due_time', x.due_time, 'overdue', x.overdue)
                              order by x.overdue desc, x.due_time nulls last, x.created_at), '[]'::jsonb)
      into tasks
    from (
      select t.title, t.due_time, t.created_at, (t.repeat = 'once' and t.start_date < pd) overdue,
             case t.assign_type when 'store' then 'Whole store'
                                when 'role' then initcap(replace(t.assignee_role, '_', ' ')) || 's'
                                else coalesce((select full_name from public.profiles where id = t.assignee), '') end who
      from public.task_defs t
      where t.active and t.store = s.store
        and (t.assign_type <> 'person' or public.has_perm('tasks.assign'))
        and (public.task_on(t, pd) or (t.repeat = 'once' and t.start_date < pd))
        and not exists (select 1 from public.task_done d where d.task_id = t.id
                          and d.business_date = case when t.repeat = 'once' then t.start_date else pd end)
      order by (t.repeat = 'once' and t.start_date < pd) desc, t.due_time nulls last, t.created_at
      limit 25
    ) x;
  end if;

  -- Prep shortages flagged on the previous shift's prep entry (only for people who can see prep entries).
  if public.has_perm('prep.view') then
    select coalesce(jsonb_agg(distinct f), '[]'::jsonb) into prep
    from public.prep_entries e cross join lateral unnest(e.flags) f
    where e.store = s.store and e.business_date = pd and e.shift = psh;
  end if;

  select count(*) into open_n from public.shift_reports
  where store = s.store and needs_action and resolved_at is null and id is distinct from r.id;

  return jsonb_build_object(
    'store', s.store, 'business_date', bd, 'shift', cur, 'shift_id', s.id, 'start_at', s.start_at, 'end_at', s.end_at,
    'prev_date', pd, 'prev_shift', psh,
    'report', case when r.id is null then null else to_jsonb(r) end,
    'reviewed', rv.id is not null and (rv.report_id is not null or r.id is null),
    'reviewed_at', rv.reviewed_at,
    'tasks', tasks, 'prep_flags', prep, 'open_handoffs', open_n);
end $$;
revoke execute on function public.my_handoff() from public, anon;
grant execute on function public.my_handoff() to authenticated;

-- Mark as Reviewed (or "Continue" when no report was in). Only for my own current shift.
create or replace function public.review_handoff(p_id uuid, p_report uuid)
returns timestamptz language plpgsql security definer set search_path = public as $$
declare h jsonb := public.my_handoff(); rid uuid; t timestamptz;
begin
  if h is null then raise exception 'You''re not on a scheduled shift right now.'; end if;
  rid := nullif(h->'report'->>'id', '')::uuid;
  if p_report is distinct from rid then raise exception 'A newer report came in. Close this and open the app again.'; end if;
  select reviewed_at into t from public.shift_handoff_reviews where id = p_id;   -- double tap: already saved
  if t is not null then return t; end if;
  select reviewed_at into t from public.shift_handoff_reviews
  where user_id = auth.uid() and store = h->>'store' and business_date = (h->>'business_date')::date
    and shift = h->>'shift' and report_id is not distinct from rid;
  if t is not null then return t; end if;
  insert into public.shift_handoff_reviews (id, user_id, reviewer_name, store, business_date, shift, shift_id, report_id)
  values (p_id, auth.uid(), coalesce((select full_name from public.profiles where id = auth.uid()), ''),
          h->>'store', (h->>'business_date')::date, h->>'shift', (h->>'shift_id')::bigint, rid)
  returning reviewed_at into t;
  return t;
end $$;
revoke execute on function public.review_handoff(uuid, uuid) from public, anon;
grant execute on function public.review_handoff(uuid, uuid) to authenticated;
