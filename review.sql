-- Atomic Burger Team: Weekly Operations Review for Baton Rouge and Prairieville (review.html).
-- Run once in the Supabase SQL Editor, after the other files (needs rbac.sql, roles.sql and notify.sql). Safe to run again.
--
-- Weeks run Wednesday to Tuesday by business date (before 4 AM counts as the day before).
-- Every Wednesday a review is created for each store for the week that just ended.
-- Only an Owner or General Manager with the "opsreview.manage" permission can open reviews or see their numbers.
-- To keep one General Manager out, block that permission for them under People.
-- Managers who are assigned a corrective action see only that action.

insert into public.permissions (perm, label, sort) values
  ('opsreview.manage', 'Weekly Operations Review, including store financials (Owner and GMs only)', 217)
on conflict (perm) do update set label = excluded.label, sort = excluded.sort;
insert into public.role_permissions (role, perm) values ('owner','opsreview.manage'), ('gm','opsreview.manage')
on conflict do nothing;

create or replace function public.ops_ok()
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce(public.my_role() in ('owner','gm') and public.has_perm('opsreview.manage'), false);
$$;
-- The Wednesday that starts the week containing d.
create or replace function public.ops_week(d date)
returns date language sql immutable as $$ select d - ((extract(isodow from d)::int + 4) % 7); $$;

-- ---------- Tables ----------
create table if not exists public.ops_settings (
  id int primary key default 1 check (id = 1),
  first_week date not null,             -- reviews are created automatically from this week on
  reminded_on date
);
insert into public.ops_settings (id, first_week) values (1, public.ops_week(public.store_today())) on conflict (id) do nothing;

-- kind: entry = typed or imported (some start from app data), auto = always from the app, calc = worked out
create table if not exists public.ops_metrics (
  key text primary key,
  section text not null check (section in ('financial','customer','employee','store','marketing')),
  label text not null, unit text not null check (unit in ('money','pct','count','hours','secs','rating')),
  better text not null check (better in ('up','down','none')),
  kind text not null check (kind in ('entry','auto','calc')),
  sort int not null
);
insert into public.ops_metrics (key, section, label, unit, better, kind, sort) values
  ('sales','financial','Net sales','money','up','entry',10),
  ('labor','financial','Labor cost','money','none','entry',11),
  ('labor_pct','financial','Labor % of sales','pct','down','calc',12),
  ('overtime','financial','Overtime hours','hours','down','entry',13),
  ('ot_people','financial','People scheduled over 40 hours','count','down','auto',14),
  ('food_pct','financial','Food cost %','pct','down','entry',15),
  ('inv_loss','financial','Inventory loss','money','down','entry',16),
  ('cash_short','financial','Cash shortages','money','down','entry',17),
  ('deposits','financial','Deposits','money','none','entry',18),
  ('refunds','financial','Refunds','money','down','entry',19),
  ('voids','financial','Voids','money','down','entry',20),
  ('discounts','financial','Discounts','money','down','entry',21),
  ('g_rating','customer','Google rating','rating','up','entry',30),
  ('g_reviews','customer','New Google reviews','count','up','entry',31),
  ('complaints','customer','Customer complaints','count','down','entry',32),
  ('guest_reports','customer','Shift reports with guest issues','count','down','auto',33),
  ('hme','customer','Average HME ticket time','secs','down','entry',34),
  ('accuracy','customer','Order accuracy','pct','up','entry',35),
  ('absences','employee','Absences','count','down','auto',40),
  ('tardies','employee','Late arrivals','count','down','auto',41),
  ('train_pct','employee','Training modules signed off','pct','up','auto',42),
  ('train_late','employee','Training modules past due','count','down','auto',43),
  ('mgr_score','employee','Manager score','pct','up','entry',44),
  ('open_shifts','employee','Unfilled shifts','count','down','auto',45),
  ('hires','employee','Positions to fill','count','down','entry',46),
  ('tasks_pct','store','Daily checklists done on time','pct','up','auto',50),
  ('reports_pct','store','Shift reports on time','pct','up','auto',51),
  ('waste','store','Food waste','money','down','entry',52),
  ('wo_open','store','Open work orders','count','down','auto',53),
  ('cpk_open','store','CPK follow-ups still open','count','down','auto',54),
  ('health','store','Health inspection items still open','count','down','entry',55),
  ('growth','marketing','Sales change from last week','pct','up','calc',60),
  ('promo_sales','marketing','Promotion sales','money','up','entry',61),
  ('promo_used','marketing','Promotion redemptions','count','up','entry',62),
  ('mkt_spend','marketing','Marketing spend','money','none','entry',63)
on conflict (key) do update set section = excluded.section, label = excluded.label, unit = excluded.unit,
  better = excluded.better, kind = excluded.kind, sort = excluded.sort;

-- No row = no target. warn_pct: how far past the target still counts as "watch" before it turns red.
create table if not exists public.ops_targets (
  metric text not null references public.ops_metrics(key) on delete cascade,
  store text not null check (store in ('Baton Rouge','Prairieville')),
  target numeric(14,2), warn_pct numeric(5,1) not null default 10 check (warn_pct between 0 and 100),
  primary key (metric, store)
);
create table if not exists public.ops_checks (
  id uuid primary key default gen_random_uuid(),
  section text not null check (section in ('financial','customer','employee','store','marketing')),
  label text not null check (length(btrim(label)) between 1 and 160),
  sort int not null default 0, active boolean not null default true,
  created_at timestamptz not null default now()
);
insert into public.ops_checks (section, label, sort)
select * from (values
  ('financial','Deposits match Toast cash totals',1), ('financial','Large refunds, voids and discounts reviewed',2), ('financial','Overtime reviewed with the managers',3),
  ('customer','New Google reviews answered',1), ('customer','Customer complaints followed up',2),
  ('employee','Attendance and write-ups reviewed',1), ('employee','Training plan set for next week',2), ('employee','Next week''s schedule covers every shift',3),
  ('store','Wednesday inventory count finished',1), ('store','Cleaning checklists spot-checked',2), ('store','Maintenance requests followed up',3), ('store','Health inspection items followed up',4),
  ('marketing','This week''s promotion reviewed',1), ('marketing','Next week''s promotion ready',2)
) x(section, label, sort) where not exists (select 1 from public.ops_checks);

create table if not exists public.ops_reviews (
  id uuid primary key default gen_random_uuid(),
  week_start date not null check (extract(isodow from week_start) = 3),   -- always a Wednesday
  store text not null check (store in ('Baton Rouge','Prairieville')),
  status text not null default 'open' check (status in ('open','complete')),
  created_at timestamptz not null default now(), notified_at timestamptz,
  schedule jsonb,                       -- schedule numbers saved when created
  results jsonb,                        -- numbers frozen when finished
  progress jsonb,
  summary jsonb,                        -- {financial, concerns, accomplishments, priorities}
  completed_at timestamptz, completed_by uuid, completed_name text,
  unique (store, week_start)
);
create table if not exists public.ops_values (
  review_id uuid not null references public.ops_reviews(id) on delete cascade,
  metric text not null references public.ops_metrics(key),
  value numeric(14,2), na boolean not null default false,
  source text not null default 'Typed in' check (length(source) <= 60),
  updated_at timestamptz not null default now(), updated_name text not null default '',
  primary key (review_id, metric), check (not na or value is null)
);
create table if not exists public.ops_checked (
  review_id uuid not null references public.ops_reviews(id) on delete cascade,
  check_id uuid not null references public.ops_checks(id) on delete cascade,
  done boolean not null default true,
  updated_at timestamptz not null default now(), updated_name text not null default '',
  primary key (review_id, check_id)
);
create table if not exists public.ops_notes (
  review_id uuid not null references public.ops_reviews(id) on delete cascade,
  section text not null check (section in ('financial','customer','employee','store','marketing')),
  body text not null default '' check (length(body) <= 4000),
  updated_at timestamptz not null default now(), updated_name text not null default '',
  primary key (review_id, section)
);
create table if not exists public.ops_files (
  id uuid primary key,
  review_id uuid not null references public.ops_reviews(id) on delete cascade,
  section text not null check (section in ('financial','customer','employee','store','marketing')),
  path text not null unique, name text not null check (length(name) between 1 and 200),
  removed boolean not null default false,
  updated_at timestamptz not null default now(), updated_name text not null default ''
);
create table if not exists public.ops_import_maps (       -- remembered column choices per kind of file
  source text not null, header text not null check (length(header) <= 200),
  metric text not null references public.ops_metrics(key), how text not null check (how in ('sum','avg')),
  primary key (source, header)
);
create table if not exists public.ops_actions (
  id uuid primary key,
  review_id uuid not null references public.ops_reviews(id) on delete cascade,
  store text not null, section text not null,
  title text not null check (length(btrim(title)) between 1 and 160),
  details text not null default '' check (length(details) <= 1000),
  assignee uuid not null references public.profiles(id), assignee_name text not null default '',
  due_date date not null,
  status text not null default 'open' check (status in ('open','done','canceled')),
  done_at timestamptz, done_name text, done_note text not null default '' check (length(done_note) <= 1000),
  created_by uuid, created_name text not null default '', created_at timestamptz not null default now()
);
create index if not exists ops_actions_open on public.ops_actions (due_date) where status = 'open';

-- ---------- Who can read and write ----------
create or replace function public.ops_open(p_review uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select public.ops_ok() and exists (select 1 from public.ops_reviews where id = p_review and status = 'open');
$$;
create or replace function public.ops_stamp()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  new.updated_at := now();
  new.updated_name := coalesce((select full_name from public.profiles where id = auth.uid()), '');
  return new;
end $$;
do $$
declare t text;
begin
  foreach t in array array['ops_settings','ops_metrics','ops_targets','ops_checks','ops_reviews','ops_values','ops_checked','ops_notes','ops_files','ops_import_maps','ops_actions'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on public.%I from anon, authenticated', t);
    execute format('grant all on public.%I to service_role', t);
  end loop;
  foreach t in array array['ops_metrics','ops_targets','ops_checks','ops_values','ops_checked','ops_notes','ops_files','ops_import_maps','ops_actions'] loop
    execute format('grant select on public.%I to authenticated', t);
    execute format('drop policy if exists "ops read" on public.%I', t);
    execute format('create policy "ops read" on public.%I for select to authenticated using (public.ops_ok())', t);
  end loop;
  foreach t in array array['ops_targets','ops_checks','ops_import_maps'] loop
    execute format('grant insert, update on public.%I to authenticated', t);
    execute format('drop policy if exists "ops add" on public.%I', t);
    execute format('create policy "ops add" on public.%I for insert to authenticated with check (public.ops_ok())', t);
    execute format('drop policy if exists "ops change" on public.%I', t);
    execute format('create policy "ops change" on public.%I for update to authenticated using (public.ops_ok()) with check (public.ops_ok())', t);
  end loop;
  -- A finished review is locked until someone reopens it.
  foreach t in array array['ops_values','ops_checked','ops_notes','ops_files'] loop
    execute format('grant insert, update on public.%I to authenticated', t);
    execute format('drop policy if exists "ops add" on public.%I', t);
    execute format('create policy "ops add" on public.%I for insert to authenticated with check (public.ops_open(review_id))', t);
    execute format('drop policy if exists "ops change" on public.%I', t);
    execute format('create policy "ops change" on public.%I for update to authenticated using (public.ops_open(review_id)) with check (public.ops_open(review_id))', t);
    execute format('drop trigger if exists ops_stamp on public.%I', t);
    execute format('create trigger ops_stamp before insert or update on public.%I for each row execute function public.ops_stamp()', t);
  end loop;
end $$;

-- ---------- Numbers the app already has ----------
-- Runs one count for a store and date range. A part of the app that isn't set up gives no number instead of an error.
create or replace function public.ops_try(q text, p_store text, d1 date, d2 date)
returns numeric language plpgsql stable security definer set search_path = public as $$
declare r numeric;
begin
  execute q into r using p_store, d1, d2; return r;
exception when undefined_table or undefined_column or undefined_function then return null;
end $$;

-- Schedule numbers. The app keeps only 7 days of past shifts, so these are saved with the review when it's created.
create or replace function public.ops_sched(p_store text, w date)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare e date := w + 6; bd text := '((start_at at time zone ''America/Chicago'') - interval ''4 hours'')::date';
begin
  return jsonb_strip_nulls(jsonb_build_object(
    'ot_people', public.ops_try('select case when count(*) = 0 then null else count(*) filter (where h > 40) end from (
        select sum(extract(epoch from end_at - start_at)) / 3600 h from public.shifts
        where store = $1 and not is_open and ' || bd || ' between $2 and $3 group by coalesce(hb_user_id::text, employee_name)) x', p_store, w, e),
    'open_shifts', public.ops_try('select case when count(*) = 0 then null else count(*) filter (where is_open) end from public.shifts
        where store = $1 and ' || bd || ' between $2 and $3', p_store, w, e)
  ));
end $$;
create or replace function public.ops_new_review()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.week_start >= public.store_today() - 7 then new.schedule := public.ops_sched(new.store, new.week_start); end if;
  return new;
end $$;
drop trigger if exists ops_new_review on public.ops_reviews;
create trigger ops_new_review before insert on public.ops_reviews for each row execute function public.ops_new_review();

create or replace function public.ops_auto(p_store text, w date)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare e date := w + 6; c jsonb;
begin
  begin execute 'select public.comp_auto($1, $2)' into c using w, p_store;
  exception when undefined_table or undefined_function or undefined_column then c := null; end;
  return jsonb_strip_nulls(jsonb_build_object(
    'sales', coalesce(public.ops_try('select sales from public.store_weeks where store = $1 and week_start = $2', p_store, w, e),
                      public.ops_try('select sales from public.comp_entries where store = $1 and week_start = $2', p_store, w, e)),
    'labor', public.ops_try('select labor from public.store_weeks where store = $1 and week_start = $2', p_store, w, e),
    'hme', public.ops_try('select avg_ticket_secs from public.comp_entries where store = $1 and week_start = $2', p_store, w, e),
    'accuracy', public.ops_try('select round(100.0 * count(*) filter (where result = ''passed'') / nullif(count(*), 0), 1) from public.quality_checks
        where store = $1 and business_date between $2 and $3 and check_type = ''order'' and not void and result <> ''not_checked''', p_store, w, e),
    'mgr_score', public.ops_try('select round(100.0 * sum(meets_n) / nullif(sum(meets_n + attn_n), 0), 1) from public.cpk_walkthroughs
        where store = $1 and business_date between $2 and $3', p_store, w, e),
    'guest_reports', public.ops_try('select count(*) from public.shift_reports where store = $1 and business_date between $2 and $3
        and length(btrim(coalesce(guest_issues, ''''))) > 0', p_store, w, e),
    'absences', public.ops_try('select count(*) from public.attendance_incidents where store = $1 and business_date between $2 and $3
        and kind in (''absence_notified'',''ncns'') and status in (''pending'',''confirmed'')', p_store, w, e),
    'tardies', public.ops_try('select count(*) from public.attendance_incidents where store = $1 and business_date between $2 and $3
        and kind in (''tardy'',''tardy_notified'') and status in (''pending'',''confirmed'')', p_store, w, e),
    'train_pct', public.ops_try('select round(100.0 * count(*) filter (where a.status = ''signed_off'' and (a.signed_off_at at time zone ''America/Chicago'')::date <= $3) / nullif(count(*), 0), 1)
        from public.training_assignments a join public.profiles p on p.id = a.employee_id and p.status = ''active''
        where a.store = $1 and (a.assigned_at at time zone ''America/Chicago'')::date <= $3', p_store, w, e),
    'train_late', public.ops_try('select count(*) from public.training_assignments a join public.profiles p on p.id = a.employee_id and p.status = ''active''
        where a.store = $1 and a.due_date <= $3 and (a.status <> ''signed_off'' or (a.signed_off_at at time zone ''America/Chicago'')::date > $3)', p_store, w, e),
    'tasks_pct', case when (c->>'tasks_req')::int > 0 then round(100.0 * (c->>'tasks_on')::int / (c->>'tasks_req')::int, 1) end,
    'reports_pct', case when (c->>'reports_req')::int > 0 then round(100.0 * (c->>'reports_on')::int / (c->>'reports_req')::int, 1) end,
    'wo_open', public.ops_try('select count(*) from public.work_orders where store = $1 and status <> ''Resolved'' and (created_at at time zone ''America/Chicago'')::date <= $3', p_store, w, e),
    'cpk_open', public.ops_try('select count(*) from public.cpk_followups where store = $1 and status = ''open'' and business_date <= $3', p_store, w, e)
  ));
end $$;

-- Every number for a review: {"sales":{"v":14200,"s":"Typed in"}, "voids":{"na":true}, …}. Typed or imported numbers win over app data.
create or replace function public.ops_results(r public.ops_reviews)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare a jsonb; o jsonb; s numeric; prev numeric; l numeric; pr public.ops_reviews;
begin
  if r.status = 'complete' and r.results is not null then return r.results; end if;
  a := public.ops_auto(r.store, r.week_start) || coalesce(r.schedule, '{}');
  select coalesce(jsonb_object_agg(k, v), '{}') into o from (
    select m.key k, case when x.na then jsonb_build_object('na', true)
                         when x.value is not null then jsonb_build_object('v', x.value, 's', x.source)
                         else jsonb_build_object('v', a->m.key, 's', 'From the app') end v
    from public.ops_metrics m left join public.ops_values x on x.metric = m.key and x.review_id = r.id and m.kind = 'entry'
    where m.kind <> 'calc' and (x.na or x.value is not null or a ? m.key)) q;
  s := (o->'sales'->>'v')::numeric; l := (o->'labor'->>'v')::numeric;
  if s > 0 and l is not null then o := o || jsonb_build_object('labor_pct', jsonb_build_object('v', round(100 * l / s, 1), 's', 'Labor ÷ sales')); end if;
  select * into pr from public.ops_reviews where store = r.store and week_start = r.week_start - 7;
  prev := case when pr.results is not null and pr.status = 'complete' then (pr.results->'sales'->>'v')::numeric
               else coalesce((select value from public.ops_values where review_id = pr.id and metric = 'sales'),
                             (public.ops_auto(r.store, r.week_start - 7)->>'sales')::numeric) end;
  if prev > 0 and s is not null then o := o || jsonb_build_object('growth', jsonb_build_object('v', round(100 * (s - prev) / prev, 1), 's', 'Compared with last week')); end if;
  return o;
end $$;

-- Percent finished per section: numbers entered (or marked "doesn't apply") plus checklist items ticked.
create or replace function public.ops_progress(r public.ops_reviews, res jsonb)
returns jsonb language sql stable security definer set search_path = public as $$
  with i as (
    select m.section, (res ? m.key) ok from public.ops_metrics m where m.kind = 'entry'
    union all
    select c.section, coalesce(d.done, false) from public.ops_checks c
      left join public.ops_checked d on d.check_id = c.id and d.review_id = r.id where c.active)
  select case when r.status = 'complete' then coalesce(r.progress, '{}') else
    (select jsonb_object_agg(section, floor(100.0 * n / t)) from (select section, count(*) t, count(*) filter (where ok) n from i group by 1) s)
    || (select jsonb_build_object('all', floor(100.0 * count(*) filter (where ok) / greatest(count(*), 1)), 'left', count(*) filter (where not ok)) from i) end;
$$;

-- Everything the page needs. Newest first; about a year of reviews.
create or replace function public.ops_board()
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare out jsonb := '[]'; r public.ops_reviews; res jsonb;
begin
  if not public.ops_ok() then raise exception 'not allowed'; end if;
  for r in select * from public.ops_reviews order by week_start desc, store limit 106 loop
    res := public.ops_results(r);
    out := out || jsonb_build_array(jsonb_build_object('id', r.id, 'week', r.week_start, 'store', r.store, 'status', r.status, 'results', res,
      'progress', public.ops_progress(r, res), 'summary', r.summary, 'completed_at', r.completed_at, 'completed_name', r.completed_name));
  end loop;
  return jsonb_build_object('reviews', out, 'today', public.store_today(), 'last_week', public.ops_week(public.store_today()) - 7);
end $$;

-- ---------- Start, finish, reopen ----------
-- Start an earlier week by hand, such as last week or a past week to fill in history.
create or replace function public.ops_start(p_week date)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.ops_ok() then raise exception 'not allowed'; end if;
  if p_week <> public.ops_week(p_week) then raise exception 'Weeks start on a Wednesday.'; end if;
  if p_week > public.ops_week(public.store_today()) - 7 then raise exception 'That week isn''t over yet.'; end if;
  if p_week < public.store_today() - 400 then raise exception 'That week is too far back.'; end if;
  insert into public.ops_reviews (week_start, store, notified_at)
  select p_week, s, now() from unnest(array['Baton Rouge','Prairieville']) s on conflict (store, week_start) do nothing;
end $$;

create or replace function public.ops_finish(p_review uuid, p_summary jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare r public.ops_reviews; res jsonb; pg jsonb;
begin
  if not public.ops_ok() then raise exception 'not allowed'; end if;
  select * into r from public.ops_reviews where id = p_review for update;
  if r.id is null then raise exception 'not allowed'; end if;
  if r.status = 'complete' then return; end if;   -- second tap
  if length(p_summary::text) > 20000 then raise exception 'The summary is too long.'; end if;
  res := public.ops_results(r); pg := public.ops_progress(r, res);
  if (pg->>'left')::int > 0 then raise exception '% items are still open. Fill them in or mark them as not applying.', pg->>'left'; end if;
  update public.ops_reviews set status = 'complete', results = res, progress = pg, completed_at = now(), completed_by = auth.uid(),
    completed_name = coalesce((select full_name from public.profiles where id = auth.uid()), ''),
    summary = jsonb_build_object('financial', p_summary->>'financial', 'concerns', p_summary->>'concerns',
                                 'accomplishments', p_summary->>'accomplishments', 'priorities', p_summary->>'priorities')
  where id = p_review;
  perform public.audit('weekly review finished', null, r.store, jsonb_build_object('week', r.week_start));
end $$;
create or replace function public.ops_reopen(p_review uuid)
returns void language plpgsql security definer set search_path = public as $$
declare r public.ops_reviews;
begin
  if not public.ops_ok() then raise exception 'not allowed'; end if;
  update public.ops_reviews set status = 'open' where id = p_review and status = 'complete' returning * into r;
  if r.id is not null then perform public.audit('weekly review reopened', null, r.store, jsonb_build_object('week', r.week_start)); end if;
end $$;

-- ---------- Corrective actions ----------
create or replace function public.ops_people(p_store text)
returns table (id uuid, name text, role text) language sql stable security definer set search_path = public as $$
  select p.id, p.full_name, p.role from public.profiles p
  where public.ops_ok() and p.status = 'active' and p.role in ('gm','lead_manager','shift_manager') and public.user_can_store(p.id, p_store)
  order by p.full_name;
$$;
create or replace function public.ops_action_add(p_id uuid, p_review uuid, p_section text, p_title text, p_details text, p_assignee uuid, p_due date)
returns void language plpgsql security definer set search_path = public as $$
declare r public.ops_reviews; n text;
begin
  if exists (select 1 from public.ops_actions where id = p_id) then return; end if;   -- second tap
  if not public.ops_ok() then raise exception 'not allowed'; end if;
  select * into r from public.ops_reviews where id = p_review;
  if r.id is null or p_section not in ('financial','customer','employee','store','marketing') then raise exception 'not allowed'; end if;
  select x.name into n from public.ops_people(r.store) x where x.id = p_assignee;
  if n is null then raise exception 'Pick a manager at this store.'; end if;
  if p_due < public.store_today() then raise exception 'Pick a deadline that hasn''t passed.'; end if;
  insert into public.ops_actions (id, review_id, store, section, title, details, assignee, assignee_name, due_date, created_by, created_name)
  values (p_id, p_review, r.store, p_section, btrim(p_title), btrim(coalesce(p_details, '')), p_assignee, n, p_due, auth.uid(), public.my_name());
  perform public.audit('corrective action assigned', p_assignee, n, jsonb_build_object('store', r.store, 'title', left(p_title, 160), 'due', p_due));
  if p_assignee <> auth.uid() then
    perform public.push_send(array[p_assignee], 'New corrective action · ' || r.store, left(btrim(p_title), 120) || ' · due ' || to_char(p_due, 'FMDy, Mon FMDD'), '#review', 'opsact-' || p_id);
  end if;
end $$;
create or replace function public.ops_action_set(p_id uuid, p_status text, p_note text)
returns void language plpgsql security definer set search_path = public as $$
declare a public.ops_actions; boss boolean := public.ops_ok();
begin
  select * into a from public.ops_actions where id = p_id for update;
  if a.id is null or not public.is_approved() or not (boss or (a.assignee = auth.uid() and p_status = 'done' and a.status <> 'canceled')) then raise exception 'not allowed'; end if;
  if p_status not in ('open','done','canceled') then raise exception 'bad value'; end if;
  if a.status = p_status then return; end if;
  update public.ops_actions set status = p_status, done_note = left(btrim(coalesce(p_note, '')), 1000),
    done_at = case when p_status = 'done' then now() end, done_name = case when p_status = 'done' then public.my_name() end where id = p_id;
  if p_status = 'done' and a.created_by is not null and a.created_by <> auth.uid() then
    perform public.push_send(array[a.created_by], 'Corrective action done · ' || a.store, left(a.title, 120) || ' · by ' || public.my_name(), '#review', 'opsact-' || p_id);
  end if;
end $$;
-- What an assigned manager sees: their own actions and nothing else from the review.
create or replace function public.ops_my_actions()
returns table (id uuid, store text, title text, details text, due_date date, status text, done_at timestamptz, done_note text, created_name text)
language sql stable security definer set search_path = public as $$
  select a.id, a.store, a.title, a.details, a.due_date, a.status, a.done_at, a.done_note, a.created_name from public.ops_actions a
  where a.assignee = auth.uid() and public.is_approved() and (a.status = 'open' or (a.status = 'done' and a.done_at > now() - interval '30 days'))
  order by a.status desc, a.due_date;
$$;

-- ---------- Every hour: create reviews on Wednesday, then send reminders in the morning ----------
create or replace function public.ops_tick()
returns void language plpgsql security definer set search_path = public as $$
declare t date := public.store_today(); wk date := public.ops_week(public.store_today()) - 7; st public.ops_settings;
        hr int := extract(hour from now() at time zone 'America/Chicago'); who uuid[]; n int; late int; x record;
begin
  select * into st from public.ops_settings where id = 1;
  if wk >= st.first_week then
    insert into public.ops_reviews (week_start, store) select wk, s from unnest(array['Baton Rouge','Prairieville']) s on conflict (store, week_start) do nothing;
  end if;
  who := array(select p.id from public.profiles p where p.status = 'active' and p.role in ('owner','gm') and public.user_has_perm(p.id, 'opsreview.manage'));
  if hr between 8 and 20 and exists (select 1 from public.ops_reviews where notified_at is null) then
    update public.ops_reviews set notified_at = now() where notified_at is null;
    perform public.push_send(who, 'Weekly review is ready', 'Baton Rouge and Prairieville, ' || to_char(wk, 'Mon FMDD') || ' to ' || to_char(wk + 6, 'Mon FMDD') || '.', '#review', 'opsreview');
  end if;
  if hr not between 9 and 20 or st.reminded_on = t then return; end if;
  update public.ops_settings set reminded_on = t where id = 1;
  -- Unfinished reviews: Thursday, Friday and Monday mornings.
  select count(*) into n from public.ops_reviews where status = 'open' and created_at < now() - interval '20 hours';
  if n > 0 and extract(isodow from t) in (4, 5, 1) then
    perform public.push_send(who, 'Weekly review not finished', n || case when n = 1 then ' store review is' else ' store reviews are' end || ' still open.', '#review', 'opsreview');
  end if;
  -- Overdue actions: each manager gets their own every morning; the Owner and GMs get a count.
  for x in select assignee, count(*) c, min(title) title from public.ops_actions where status = 'open' and due_date < t group by 1 loop
    perform public.push_send(array[x.assignee], 'Corrective action overdue', case when x.c = 1 then left(x.title, 140) else x.c || ' actions are past their deadline.' end, '#review', 'opsover');
  end loop;
  select count(*) into late from public.ops_actions where status = 'open' and due_date < t;
  if late > 0 then
    perform public.push_send(who, 'Overdue corrective actions', late || case when late = 1 then ' action is' else ' actions are' end || ' past the deadline.', '#review', 'opslate');
  end if;
end $$;
do $$
begin
  create extension if not exists pg_cron;
  perform cron.unschedule(jobid) from cron.job where jobname = 'ops-review';
  perform cron.schedule('ops-review', '5 * * * *', 'select public.ops_tick()');
exception when others then
  raise notice 'Weekly review schedule not set up (%).', sqlerrm;
end $$;

-- ---------- Attachments: private, Owner and GMs only. Path: <review id>/<file id>.<ext> ----------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('ops-review-files', 'ops-review-files', false, 10485760, array['image/jpeg','image/png','image/webp','image/heic','image/heif','application/pdf','text/csv','text/plain',
  'application/vnd.ms-excel','application/vnd.openxmlformats-officedocument.spreadsheetml.sheet','application/vnd.openxmlformats-officedocument.wordprocessingml.document'])
on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;
drop policy if exists "upload ops review files" on storage.objects;
create policy "upload ops review files" on storage.objects for insert to authenticated
  with check (bucket_id = 'ops-review-files' and public.ops_ok());
drop policy if exists "view ops review files" on storage.objects;
create policy "view ops review files" on storage.objects for select to authenticated
  using (bucket_id = 'ops-review-files' and public.ops_ok());

-- ---------- Grants ----------
do $$
declare f text;
begin
  foreach f in array array['ops_ok()','ops_open(uuid)','ops_board()','ops_start(date)','ops_finish(uuid,jsonb)','ops_reopen(uuid)','ops_people(text)',
    'ops_action_add(uuid,uuid,text,text,text,uuid,date)','ops_action_set(uuid,text,text)','ops_my_actions()'] loop
    execute format('revoke execute on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
  foreach f in array array['ops_try(text,text,date,date)','ops_auto(text,date)','ops_sched(text,date)','ops_new_review()','ops_results(public.ops_reviews)','ops_progress(public.ops_reviews,jsonb)','ops_tick()','ops_stamp()'] loop
    execute format('revoke execute on function public.%s from public, anon, authenticated', f);
  end loop;
end $$;
