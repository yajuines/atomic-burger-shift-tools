-- Weekly Store Competition: Baton Rouge vs Prairieville.
-- Run once in the Supabase SQL editor. Safe to run again.
-- Needs only the basic setup (schema.sql, roles.sql, rbac.sql). It uses tasks, shift reports and CPK
-- walkthroughs if those are set up, and simply counts nothing for the ones that aren't.
--
-- Weeks run Wednesday to Tuesday by business date (America/Chicago; before 4 AM counts as the day before).
-- Scoring (out of 100):
--   Ticket times    30 × (goal ÷ actual average), capped at 30. Entered by the GM as MM:SS.
--   Sales           25 × (actual ÷ goal), capped at 25. Entered by the GM, with a goal per store.
--   Shift execution 25 × share of required tasks and AM/PM shift reports done on time.
--   CPK             20 × share of observed items marked Meets Standard on the GM's walkthroughs that week
--                   (Not Observed items left out). If either store has no walkthrough that week,
--                   CPK is left out for both stores and both are scored out of 80.
-- The Owner and GMs enter numbers, review both stores and publish. Shift and Lead Managers see their own
-- store's breakdown. After publishing, everyone at Baton Rouge and Prairieville sees the rankings, the
-- winner and one focus area for their store. Individual CPK walkthroughs are never shown here.

do $$
begin
  if to_regclass('public.profiles') is null or to_regclass('public.permissions') is null
     or to_regprocedure('public.has_perm(text)') is null then
    raise exception 'Run schema.sql, roles.sql and rbac.sql first, then run comp.sql again.';
  end if;
end $$;

-- ---------- Permissions ----------
insert into public.permissions (perm, label, sort) values
  ('comp.manage', 'Enter and publish the weekly store competition', 215),
  ('comp.store',  'See their store''s weekly competition score breakdown', 216)
on conflict (perm) do update set label = excluded.label, sort = excluded.sort;
insert into public.role_permissions (role, perm) values
  ('owner','comp.manage'), ('gm','comp.manage'),
  ('owner','comp.store'), ('gm','comp.store'), ('lead_manager','comp.store'), ('shift_manager','comp.store')
on conflict do nothing;

-- ---------- Tables ----------
create table if not exists public.comp_settings (
  id int primary key default 1 check (id = 1),
  am_report_due time not null default '17:00',   -- AM shift report on time if submitted by this time that day
  pm_report_due time not null default '04:00',   -- PM report: by this time (before noon = the next morning)
  updated_at timestamptz,
  updated_name text
);
insert into public.comp_settings (id) values (1) on conflict (id) do nothing;

create table if not exists public.comp_weeks (
  week_start date primary key,                    -- always a Wednesday (checked below)
  period text not null default 'regular' check (period in ('regular','busy')),
  target_secs int not null default 360 check (target_secs between 60 and 3600),
  status text not null default 'draft' check (status in ('draft','published')),
  focus jsonb not null default '{}'::jsonb,       -- {"Baton Rouge":"…"} when the GM writes their own
  snapshot jsonb,                                 -- results frozen when published
  published_at timestamptz,
  published_by uuid,
  published_name text,
  updated_at timestamptz not null default now(),
  updated_name text
);

create table if not exists public.comp_entries (
  week_start date not null references public.comp_weeks(week_start) on delete cascade,
  store text not null check (store in ('Baton Rouge','Prairieville')),
  avg_ticket_secs int check (avg_ticket_secs between 1 and 7200),
  orders_on_time int check (orders_on_time >= 0),
  orders_total int check (orders_total > 0),
  sales numeric(12,2) check (sales >= 0),
  sales_goal numeric(12,2) check (sales_goal > 0),
  updated_at timestamptz not null default now(),
  updated_name text,
  primary key (week_start, store),
  check (orders_on_time is null or orders_total is null or orders_on_time <= orders_total)
);

-- Weeks start on Wednesday. An older version of this file used Mondays; anything saved then is kept as it was.
alter table public.comp_weeks drop constraint if exists comp_weeks_week_start_check;
alter table public.comp_weeks add constraint comp_weeks_week_start_check check (extract(isodow from week_start) = 3) not valid;

-- Nobody reads these directly; everything goes through the functions below.
alter table public.comp_settings enable row level security;
alter table public.comp_weeks enable row level security;
alter table public.comp_entries enable row level security;
revoke all on public.comp_settings, public.comp_weeks, public.comp_entries from anon, authenticated;

-- ---------- Helpers ----------
create or replace function public.comp_today()
returns date language sql stable as $$
  select ((now() at time zone 'America/Chicago') - interval '4 hours')::date;
$$;

create or replace function public.comp_week_start(d date)
returns date language sql immutable as $$
  select d - ((extract(isodow from d)::int + 4) % 7);   -- the Wednesday on or before d
$$;
drop function if exists public.comp_monday(date);   -- older version of this file (weeks started on Monday)

-- Who is asking: 'manage' (Owner/GM), 'store' (Shift/Lead Manager), 'crew', or null.
create or replace function public.comp_access()
returns text language plpgsql stable security definer set search_path = public as $$
declare p record;
begin
  select id, role, status, stores into p from public.profiles where id = auth.uid();
  if p.id is null or p.status is distinct from 'active' then return null; end if;
  if public.has_perm('comp.manage') then return 'manage'; end if;
  if public.has_perm('comp.store') and p.stores && array['Baton Rouge','Prairieville'] then return 'store'; end if;
  if p.stores && array['Baton Rouge','Prairieville'] then return 'crew'; end if;
  return null;
end $$;
revoke execute on function public.comp_access() from public, anon, authenticated;

-- The caller's competition stores (Owner/GM: both).
create or replace function public.comp_my_stores()
returns text[] language sql stable security definer set search_path = public as $$
  select case when public.has_perm('comp.manage') then array['Baton Rouge','Prairieville']
         else coalesce((select array(select unnest(stores) intersect select unnest(array['Baton Rouge','Prairieville']))
                        from public.profiles where id = auth.uid() and status = 'active'), '{}') end;
$$;
revoke execute on function public.comp_my_stores() from public, anon, authenticated;

-- Shift execution and CPK counts for one store and week, from whatever is set up.
create or replace function public.comp_auto(p_week date, p_store text)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare
  d1 date := least(p_week + 6, public.comp_today());
  am time; pm time;
  t_req int := 0; t_on int := 0; r_req int := 0; r_on int := 0;
  w_n int := 0; w_meets int := 0; w_obs int := 0;
  q text;
begin
  select am_report_due, pm_report_due into am, pm from public.comp_settings where id = 1;
  am := coalesce(am, time '17:00'); pm := coalesce(pm, time '04:00');

  -- Required tasks: every task at the store that fell on a day this week (excused or handed-off ones
  -- don't count). On time = done by its due time, or by the end of the business day if it has none.
  -- Only counted once its deadline has passed (or it's done).
  if d1 >= p_week and to_regclass('public.task_defs') is not null and to_regclass('public.task_done') is not null then
    q := $q$
      with days as (select g::date d from generate_series($1::date, $2::date, interval '1 day') g),
      occ as (
        select t.id, dd.d,
               (case when t.due_time is null then dd.d + 1 + time '04:00'
                     when t.due_time < time '04:00' then dd.d + 1 + t.due_time
                     else dd.d + t.due_time end) at time zone 'America/Chicago' as deadline,
               t.created_at
        from public.task_defs t cross join days dd
        where t.store = $3 and dd.d >= t.start_date
          and case t.repeat when 'once' then dd.d = t.start_date
                            when 'daily' then true
                            when 'weekdays' then extract(dow from dd.d)::int = any (t.weekdays)
                            when 'weekly' then extract(dow from dd.d) = extract(dow from t.start_date)
                            else false end
          and (t.active or exists (select 1 from public.task_done x where x.task_id = t.id and x.business_date = dd.d))
          %s
      )
      select count(*) filter (where (o.deadline <= now() or x.task_id is not null) and o.created_at < o.deadline)::int,
             count(*) filter (where x.done_at <= o.deadline and o.created_at < o.deadline)::int
      from occ o left join public.task_done x on x.task_id = o.id and x.business_date = o.d
    $q$;
    q := format(q, case when to_regclass('public.task_exceptions') is not null
                        then 'and not exists (select 1 from public.task_exceptions e where e.task_id = t.id and e.business_date = dd.d)'
                        else '' end);
    execute q into t_req, t_on using p_week, d1, p_store;
  end if;

  -- Required shift reports: an AM and a PM report every business day.
  if d1 >= p_week and to_regclass('public.shift_reports') is not null then
    execute $q$
      with days as (select g::date d from generate_series($1::date, $2::date, interval '1 day') g),
      req as (
        select dd.d, s.sh,
               (case when s.sh = 'AM' then dd.d + $4::time
                     else dd.d + (case when $5::time < time '12:00' then 1 else 0 end) + $5::time end)
                 at time zone 'America/Chicago' as deadline
        from days dd cross join (values ('AM'), ('PM')) s(sh)
      ),
      got as (
        select q.*, (select min(r.created_at) from public.shift_reports r
                     where r.store = $3 and r.business_date = q.d and r.shift = q.sh) as first_at
        from req q
      )
      select count(*) filter (where deadline <= now() or first_at is not null)::int,
             count(*) filter (where first_at <= deadline)::int
      from got
    $q$ into r_req, r_on using p_week, d1, p_store, am, pm;
  end if;

  -- CPK: the GM's walkthroughs at this store this week. Counts only, never who or what.
  if to_regclass('public.cpk_walkthroughs') is not null then
    execute 'select count(*)::int, coalesce(sum(meets_n),0)::int, coalesce(sum(meets_n + attn_n),0)::int
             from public.cpk_walkthroughs where store = $1 and business_date between $2 and $3'
      into w_n, w_meets, w_obs using p_store, p_week, p_week + 6;
  end if;

  return jsonb_build_object('tasks_req', t_req, 'tasks_on', t_on, 'reports_req', r_req, 'reports_on', r_on,
                            'walks', w_n, 'meets', w_meets, 'observed', w_obs);
end $$;
revoke execute on function public.comp_auto(date, text) from public, anon, authenticated;

-- Full results for a week, live from today's numbers. Server only.
create or replace function public.comp_calc(p_week date)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare
  w public.comp_weeks; e public.comp_entries; a jsonb; st text;
  stores text[] := array['Baton Rouge','Prairieville'];
  per jsonb := '{}'::jsonb; o jsonb;
  tk jsonb; sl jsonb; sx jsonb; ck jsonb;
  shift_ok boolean := true; cpk_ok boolean := true;
  tot numeric; mx int; pend boolean; best_key text; best_ratio numeric; r numeric; k text;
  ranking jsonb := '[]'::jsonb; winner text; t_br numeric; t_pv numeric; all_ready boolean := true;
  fx text;
begin
  select * into w from public.comp_weeks where week_start = p_week;
  if w.week_start is null then w.week_start := p_week; w.period := 'regular'; w.target_secs := 360; w.status := 'draft'; w.focus := '{}'::jsonb; end if;

  foreach st in array stores loop
    select * into e from public.comp_entries where week_start = p_week and store = st;
    a := public.comp_auto(p_week, st);

    -- Ticket times
    if e.avg_ticket_secs is null then
      tk := jsonb_build_object('status','pending','max',30,'target',w.target_secs);
    else
      tk := jsonb_build_object('status','ok','max',30,'target',w.target_secs,'avg',e.avg_ticket_secs,
        'pts', least(30, 30.0 * w.target_secs / e.avg_ticket_secs),
        'diff_secs', e.avg_ticket_secs - w.target_secs,
        'pct_vs_target', round(100.0 * (e.avg_ticket_secs - w.target_secs) / w.target_secs, 1));
    end if;
    if e.orders_total is not null and e.orders_on_time is not null then
      tk := tk || jsonb_build_object('orders_on_time', e.orders_on_time, 'orders_total', e.orders_total,
                                     'orders_pct', round(100.0 * e.orders_on_time / e.orders_total, 1));
    end if;

    -- Sales
    if e.sales is null or e.sales_goal is null then
      sl := jsonb_build_object('status','pending','max',25,'sales',e.sales,'goal',e.sales_goal);
    else
      sl := jsonb_build_object('status','ok','max',25,'sales',e.sales,'goal',e.sales_goal,
        'pts', least(25, 25.0 * e.sales / e.sales_goal), 'pct', round(100.0 * e.sales / e.sales_goal, 1));
    end if;

    -- Shift execution
    if (a->>'tasks_req')::int + (a->>'reports_req')::int = 0 then
      sx := jsonb_build_object('status','none','max',25) || (a - 'walks' - 'meets' - 'observed'); shift_ok := false;
    else
      sx := jsonb_build_object('status','ok','max',25,
        'pct', round(100.0 * ((a->>'tasks_on')::int + (a->>'reports_on')::int) / ((a->>'tasks_req')::int + (a->>'reports_req')::int), 1),
        'pts', 25.0 * ((a->>'tasks_on')::int + (a->>'reports_on')::int) / ((a->>'tasks_req')::int + (a->>'reports_req')::int))
        || (a - 'walks' - 'meets' - 'observed');
    end if;

    -- CPK
    if (a->>'observed')::int = 0 then
      ck := jsonb_build_object('status','none','max',20,'walks',a->'walks','meets',a->'meets','observed',a->'observed'); cpk_ok := false;
    else
      ck := jsonb_build_object('status','ok','max',20,'walks',a->'walks','meets',a->'meets','observed',a->'observed',
        'pct', round(100.0 * (a->>'meets')::int / (a->>'observed')::int, 1),
        'pts', 20.0 * (a->>'meets')::int / (a->>'observed')::int);
    end if;

    per := per || jsonb_build_object(st, jsonb_build_object('store', st,
      'inputs', jsonb_build_object('avg_ticket_secs', e.avg_ticket_secs, 'orders_on_time', e.orders_on_time,
                                   'orders_total', e.orders_total, 'sales', e.sales, 'sales_goal', e.sales_goal),
      'ticket', tk, 'sales', sl, 'shift', sx, 'cpk', ck));
  end loop;

  -- A category only counts when both stores can be scored on it.
  foreach st in array stores loop
    o := per->st;
    if not shift_ok then o := jsonb_set(o, '{shift}', ((o->'shift') || jsonb_build_object('status','excluded')) - 'pts'); end if;
    if not cpk_ok then o := jsonb_set(o, '{cpk}', ((o->'cpk') || jsonb_build_object('status','excluded')) - 'pts'); end if;
    tot := 0; mx := 0; pend := false; best_key := null; best_ratio := null;
    foreach k in array array['ticket','sales','shift','cpk'] loop
      if o->k->>'status' = 'excluded' then continue; end if;
      mx := mx + (o->k->>'max')::int;
      if o->k->>'status' = 'pending' then pend := true; continue; end if;
      tot := tot + (o->k->>'pts')::numeric;
      o := jsonb_set(o, array[k,'pts'], to_jsonb(round((o->k->>'pts')::numeric, 1)));
      r := (o->k->>'pts')::numeric / (o->k->>'max')::int;
      if r < 0.995 and (best_ratio is null or r < best_ratio) then best_ratio := r; best_key := k; end if;
    end loop;
    fx := case best_key
      when 'ticket' then 'Ticket times: get every order out faster to beat the ' || to_char((w.target_secs / 60), 'FM99') || ':' || lpad((w.target_secs % 60)::text, 2, '0') || ' goal.'
      when 'sales' then 'Sales: help us reach the weekly sales goal with great service on every order.'
      when 'shift' then 'Shift execution: finish required tasks and shift reports on time.'
      when 'cpk' then 'CPK: keep the store Clean, Pretty and Kind on every shift.'
      else 'Full marks in every category. Keep it up!' end;
    o := o || jsonb_build_object('total', case when pend then null else round(tot, 1) end, 'max', mx,
                                 'pending', pend, 'focus_key', coalesce(best_key, 'none'), 'focus_auto', fx,
                                 'focus', coalesce(nullif(btrim(w.focus->>st), ''), fx));
    if pend then all_ready := false; end if;
    per := jsonb_set(per, array[st], o);
  end loop;

  if all_ready then
    t_br := (per->'Baton Rouge'->>'total')::numeric; t_pv := (per->'Prairieville'->>'total')::numeric;
    winner := case when t_br > t_pv then 'Baton Rouge' when t_pv > t_br then 'Prairieville' else 'Tie' end;
    ranking := jsonb_build_array(
      jsonb_build_object('store','Baton Rouge','total',t_br,'max',(per->'Baton Rouge'->>'max')::int,'rank',case when t_br >= t_pv then 1 else 2 end),
      jsonb_build_object('store','Prairieville','total',t_pv,'max',(per->'Prairieville'->>'max')::int,'rank',case when t_pv >= t_br then 1 else 2 end));
    select jsonb_agg(x order by (x->>'rank')::int, x->>'store') into ranking from jsonb_array_elements(ranking) x;
  end if;

  return jsonb_build_object('week_start', p_week, 'week_end', p_week + 6, 'period', w.period, 'target_secs', w.target_secs,
    'in_progress', public.comp_today() <= p_week + 6, 'shift_counted', shift_ok, 'cpk_counted', cpk_ok,
    'ready', all_ready, 'stores', per, 'ranking', ranking, 'winner', winner,
    'status', w.status, 'published_at', w.published_at, 'published_name', w.published_name);
end $$;
revoke execute on function public.comp_calc(date) from public, anon, authenticated;

-- Strip a full result down to what crew may see: rankings, winner, focus for their stores.
create or replace function public.comp_crew_view(r jsonb, mine text[])
returns jsonb language sql immutable as $$
  select jsonb_build_object('week_start', r->'week_start', 'week_end', r->'week_end', 'period', r->'period',
    'status', r->'status', 'published_at', r->'published_at', 'ranking', r->'ranking', 'winner', r->'winner',
    'cpk_counted', r->'cpk_counted', 'shift_counted', r->'shift_counted',
    'focus', coalesce((select jsonb_object_agg(s, r->'stores'->s->'focus') from unnest(mine) s), '{}'::jsonb));
$$;

-- Keep only some stores' breakdowns (for Shift and Lead Managers).
create or replace function public.comp_only(r jsonb, mine text[])
returns jsonb language sql immutable as $$
  select jsonb_set(r, '{stores}', coalesce((select jsonb_object_agg(s, r->'stores'->s) from unnest(mine) s where r->'stores' ? s), '{}'::jsonb));
$$;

-- ---------- What the app calls ----------
-- One week (default: last full week for the GM, latest published week for everyone else), plus history.
create or replace function public.comp_get(p_week date default null)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare acc text := public.comp_access(); mine text[] := public.comp_my_stores();
  wk date; w public.comp_weeks; res jsonb; hist jsonb; extra jsonb := '{}'::jsonb; cur date := public.comp_week_start(public.comp_today());
begin
  if acc is null then raise exception 'The store competition is for Baton Rouge and Prairieville staff.'; end if;
  if p_week is not null then wk := public.comp_week_start(p_week);
  elsif acc = 'manage' then wk := cur - 7;
  elsif acc = 'store' then wk := cur;
  else select max(week_start) into wk from public.comp_weeks where status = 'published';
  end if;
  if wk is not null and wk > cur then raise exception 'That week hasn''t started yet.'; end if;

  select coalesce(jsonb_agg(jsonb_build_object('week_start', week_start, 'winner', snapshot->'winner', 'ranking', snapshot->'ranking',
                  'period', period) order by week_start desc), '[]'::jsonb)
    into hist from (select * from public.comp_weeks where status = 'published' order by week_start desc limit 52) h;

  if wk is null then
    return jsonb_build_object('access', acc, 'my_stores', to_jsonb(mine), 'current_week', cur, 'week', null, 'history', hist);
  end if;

  select * into w from public.comp_weeks where week_start = wk;
  if w.status = 'published' then
    res := w.snapshot || jsonb_build_object('status','published','published_at',w.published_at,'published_name',w.published_name);
  elsif acc = 'crew' then
    res := null;
  else
    res := public.comp_calc(wk);
  end if;

  if acc = 'manage' then
    extra := jsonb_build_object(
      'settings', (select jsonb_build_object('am_report_due', to_char(am_report_due,'HH24:MI'), 'pm_report_due', to_char(pm_report_due,'HH24:MI'))
                   from public.comp_settings where id = 1),
      'focus_custom', coalesce(w.focus, '{}'::jsonb),
      'prev_goals', (select coalesce(jsonb_object_agg(store, sales_goal), '{}'::jsonb) from (
                       select distinct on (store) store, sales_goal from public.comp_entries
                       where week_start < wk and sales_goal is not null order by store, week_start desc) g));
  elsif acc = 'store' then
    if res is not null then
      res := public.comp_only(res, mine);
      if res->>'status' <> 'published' then res := res - 'ranking' - 'winner'; end if;
    end if;
  else
    if res is not null then res := public.comp_crew_view(res, mine); end if;
  end if;

  return jsonb_build_object('access', acc, 'my_stores', to_jsonb(mine), 'current_week', cur, 'week', wk,
                            'result', res, 'history', hist) || extra;
end $$;
revoke execute on function public.comp_get(date) from public, anon;
grant execute on function public.comp_get(date) to authenticated;

-- Save the GM's numbers. p_entries: {"Baton Rouge":{"avg_ticket_secs":390,"orders_on_time":..,"orders_total":..,"sales":..,"sales_goal":..}, ...}
-- Saving the same thing twice is harmless.
create or replace function public.comp_save(p_week date, p_period text, p_target_secs int, p_entries jsonb, p_focus jsonb default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare wk date := public.comp_week_start(p_week); st text; x jsonb; nm text; cur public.comp_weeks;
  v_avg int; v_on int; v_tot int; v_sales numeric; v_goal numeric;
begin
  if public.comp_access() is distinct from 'manage' then raise exception 'Only the Owner or a General Manager can enter competition numbers.'; end if;
  if wk > public.comp_week_start(public.comp_today()) then raise exception 'That week hasn''t started yet.'; end if;
  if p_period not in ('regular','busy') then raise exception 'Pick Regular or Busy period.'; end if;
  if p_target_secs is null or p_target_secs not between 60 and 3600 then raise exception 'Enter a target time between 1:00 and 60:00.'; end if;
  select * into cur from public.comp_weeks where week_start = wk;
  if cur.status = 'published' then raise exception 'This week is already published. Unpublish it first to change the numbers.'; end if;
  if p_focus is not null and exists (select 1 from jsonb_each_text(p_focus) f where length(f.value) > 200) then
    raise exception 'Keep each focus area under 200 characters.';
  end if;
  nm := coalesce((select full_name from public.profiles where id = auth.uid()), '');

  insert into public.comp_weeks (week_start, period, target_secs, focus, updated_at, updated_name)
  values (wk, p_period, p_target_secs, coalesce(p_focus, '{}'::jsonb), now(), nm)
  on conflict (week_start) do update set period = excluded.period, target_secs = excluded.target_secs,
    focus = coalesce(p_focus, comp_weeks.focus), updated_at = now(), updated_name = nm;

  foreach st in array array['Baton Rouge','Prairieville'] loop
    x := coalesce(p_entries->st, '{}'::jsonb);
    begin
      v_avg := nullif(x->>'avg_ticket_secs','')::int; v_on := nullif(x->>'orders_on_time','')::int; v_tot := nullif(x->>'orders_total','')::int;
      v_sales := nullif(x->>'sales','')::numeric; v_goal := nullif(x->>'sales_goal','')::numeric;
    exception when others then raise exception 'Check the numbers for %.', st;
    end;
    if v_avg is not null and v_avg not between 1 and 7200 then raise exception '%: enter the average ticket time as MM:SS.', st; end if;
    if v_tot is not null and v_tot <= 0 then raise exception '%: total orders must be more than 0.', st; end if;
    if v_on is not null and v_on < 0 then raise exception '%: orders on time can''t be negative.', st; end if;
    if v_on is not null and v_tot is not null and v_on > v_tot then raise exception '%: orders on time can''t be more than total orders.', st; end if;
    if v_sales is not null and v_sales < 0 then raise exception '%: sales can''t be negative.', st; end if;
    if v_goal is not null and v_goal <= 0 then raise exception '%: the sales goal must be more than $0.', st; end if;
    insert into public.comp_entries (week_start, store, avg_ticket_secs, orders_on_time, orders_total, sales, sales_goal, updated_at, updated_name)
    values (wk, st, v_avg, v_on, v_tot, round(v_sales, 2), round(v_goal, 2), now(), nm)
    on conflict (week_start, store) do update set avg_ticket_secs = excluded.avg_ticket_secs, orders_on_time = excluded.orders_on_time,
      orders_total = excluded.orders_total, sales = excluded.sales, sales_goal = excluded.sales_goal, updated_at = now(), updated_name = nm;
  end loop;
  return public.comp_get(wk);
end $$;
revoke execute on function public.comp_save(date, text, int, jsonb, jsonb) from public, anon;
grant execute on function public.comp_save(date, text, int, jsonb, jsonb) to authenticated;

-- When AM and PM shift reports count as on time.
create or replace function public.comp_settings_save(p_am time, p_pm time)
returns void language plpgsql security definer set search_path = public as $$
begin
  if public.comp_access() is distinct from 'manage' then raise exception 'Only the Owner or a General Manager can change this.'; end if;
  if p_am is null or p_pm is null then raise exception 'Enter both times.'; end if;
  update public.comp_settings set am_report_due = p_am, pm_report_due = p_pm, updated_at = now(),
    updated_name = coalesce((select full_name from public.profiles where id = auth.uid()), '') where id = 1;
end $$;
revoke execute on function public.comp_settings_save(time, time) from public, anon;
grant execute on function public.comp_settings_save(time, time) to authenticated;

-- Publish: freeze the results so crew see them. A second tap does nothing.
create or replace function public.comp_publish(p_week date)
returns jsonb language plpgsql security definer set search_path = public as $$
declare wk date := public.comp_week_start(p_week); w public.comp_weeks; r jsonb; nm text; who uuid[];
begin
  if public.comp_access() is distinct from 'manage' then raise exception 'Only the Owner or a General Manager can publish results.'; end if;
  select * into w from public.comp_weeks where week_start = wk;
  if w.week_start is null then raise exception 'Enter and save the numbers for this week first.'; end if;
  if w.status = 'published' then return public.comp_get(wk); end if;
  r := public.comp_calc(wk);
  if not (r->>'ready')::boolean then
    raise exception 'Some numbers are still Pending. Enter ticket times, sales and sales goals for both stores, then publish.';
  end if;
  nm := coalesce((select full_name from public.profiles where id = auth.uid()), '');
  r := r || jsonb_build_object('status','published');
  update public.comp_weeks set status = 'published', snapshot = r, published_at = now(), published_by = auth.uid(),
    published_name = nm, updated_at = now(), updated_name = nm
  where week_start = wk and status = 'draft';
  if not found then return public.comp_get(wk); end if;

  if to_regprocedure('public.audit(text,uuid,text,jsonb)') is not null then
    perform public.audit('competition published', null, '', jsonb_build_object('week', wk, 'winner', r->'winner', 'ranking', r->'ranking'));
  end if;
  if to_regprocedure('public.push_send(uuid[],text,text,text,text)') is not null then
    select array_agg(id) into who from public.profiles
     where status = 'active' and id <> auth.uid() and (role in ('owner','gm') or stores && array['Baton Rouge','Prairieville']);
    if who is not null then
      perform public.push_send(who, '🏆 Weekly store competition',
        case when r->>'winner' = 'Tie' then 'It''s a tie this week! See the results and your store''s focus.'
             else (r->>'winner') || ' won the week of ' || to_char(wk, 'FMMon FMDD') || '. See the results and your store''s focus.' end,
        '#comp', 'comp-' || wk);
    end if;
  end if;
  return public.comp_get(wk);
end $$;
revoke execute on function public.comp_publish(date) from public, anon;
grant execute on function public.comp_publish(date) to authenticated;

-- Take a week back down to fix something. Recorded in the audit log.
create or replace function public.comp_unpublish(p_week date)
returns jsonb language plpgsql security definer set search_path = public as $$
declare wk date := public.comp_week_start(p_week);
begin
  if public.comp_access() is distinct from 'manage' then raise exception 'Only the Owner or a General Manager can do this.'; end if;
  update public.comp_weeks set status = 'draft', snapshot = null, published_at = null, published_by = null, published_name = null,
    updated_at = now(), updated_name = coalesce((select full_name from public.profiles where id = auth.uid()), '')
  where week_start = wk and status = 'published';
  if found and to_regprocedure('public.audit(text,uuid,text,jsonb)') is not null then
    perform public.audit('competition unpublished', null, '', jsonb_build_object('week', wk));
  end if;
  return public.comp_get(wk);
end $$;
revoke execute on function public.comp_unpublish(date) from public, anon;
grant execute on function public.comp_unpublish(date) to authenticated;

-- The latest published week, as crew see it (for the Home card).
create or replace function public.comp_latest()
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare w public.comp_weeks;
begin
  if public.comp_access() is null then return null; end if;
  select * into w from public.comp_weeks where status = 'published' order by week_start desc limit 1;
  if w.week_start is null then return null; end if;
  return public.comp_crew_view(w.snapshot || jsonb_build_object('published_at', w.published_at), public.comp_my_stores());
end $$;
revoke execute on function public.comp_latest() from public, anon;
grant execute on function public.comp_latest() to authenticated;
