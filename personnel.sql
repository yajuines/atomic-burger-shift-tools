-- Atomic Burger: Employee personnel files (People & HR).
-- Run in Supabase > SQL Editor AFTER rbac.sql, writeups.sql, attendance.sql, perf.sql,
-- training_modules.sql, stars.sql and positions.sql. Safe to run more than once.
--
-- One digital filing cabinet per employee: personal details, emergency contacts, a confidential
-- compensation history, employment documents (incl. minor work certificates), uniforms and separation.
-- Write-ups, attendance points, training, performance and Gold Stars are pulled in from the
-- records the app already keeps, so they show up in the file automatically.
--
-- NOT stored here (Toast keeps these): Social Security numbers, tax forms, bank or direct
-- deposit details, pay stubs.
--
-- Who can open a file (enforced by the database, not just the website):
--   Owner:            every employee, every store.
--   General Manager:  Lead Managers, Shift Managers, Crew and Commissary at Baton Rouge and
--                     Prairieville only (or just the ones of those two ticked on the GM's account).
--                     Not their own file, not another GM's, not an Owner's.
--   Everyone else:    no access, including to their own file.
-- Tied to the role, not a custom permission, so it can't be granted to anyone below GM.
-- Every change is recorded in the audit log.

-- Profile columns this uses (added by positions.sql, phone.sql and avatars.sql; added here too in case those weren't run).
alter table public.profiles add column if not exists positions text[] not null default '{}';
alter table public.profiles add column if not exists phone text;
alter table public.profiles add column if not exists avatar_path text;

-- Runs one read-only lookup for a file section. If the feature behind it isn't set up yet
-- (for example attendance.sql wasn't run), the section is just empty instead of the whole file failing.
create or replace function public.pf_try(q text, p_emp uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare r jsonb;
begin
  execute q into r using p_emp;
  return r;
exception when others then
  return null;
end $$;
revoke all on function public.pf_try(text, uuid) from public, anon, authenticated;

-- ============ Access ============
-- The stores a GM's personnel access covers: their ticked stores among Baton Rouge and
-- Prairieville, or both when none are ticked. Never Veterans.
create or replace function public.pf_gm_stores()
returns text[] language sql stable security definer set search_path = public as $$
  select case when coalesce(array_length(x, 1), 0) = 0 then array['Baton Rouge','Prairieville'] else x end
  from (select array(select unnest(coalesce(stores, '{}')) intersect select unnest(array['Baton Rouge','Prairieville'])) x
        from public.profiles where id = auth.uid()) s;
$$;

create or replace function public.pf_can(p_emp uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.profiles me, public.profiles p
    where me.id = auth.uid() and me.status = 'active' and p.id = p_emp
      and (me.role = 'owner'
           or (me.role = 'gm' and p.id <> me.id and public.rank_of(p.role) < public.rank_of('gm')
               and (case when coalesce(array_length(p.stores, 1), 0) > 0 then p.stores
                         else array_remove(array[p.home_store], null) end) && public.pf_gm_stores()))
  );
$$;

create or replace function public.pf_can_folder(p_folder text)
returns boolean language plpgsql stable security definer set search_path = public as $$
begin
  return public.pf_can(p_folder::uuid);
exception when others then
  return false;
end $$;

create or replace function public.pf_need(p_emp uuid)
returns text language plpgsql stable security definer set search_path = public as $$
declare nm text;
begin
  if not public.pf_can(p_emp) then raise exception 'You can''t open this person''s file.'; end if;
  select full_name into nm from public.profiles where id = p_emp;
  return coalesce(nm, '');
end $$;

-- ============ Tables (read only through the functions below) ============
create table if not exists public.pf_details (
  employee_id uuid primary key references public.profiles(id) on delete cascade,
  employee_number text check (length(employee_number) <= 40),
  birth_date date,
  hire_date date,
  address text check (length(address) <= 400),
  personal_email text check (length(personal_email) <= 200),
  notes text check (length(notes) <= 8000),
  separation_date date,
  separation_type text check (separation_type in ('Resigned','Terminated','Job abandonment','Laid off','Seasonal or temporary end','Other')),
  separation_reason text check (length(separation_reason) <= 2000),
  rehire_eligible text check (rehire_eligible in ('Yes','No','Needs review')),
  pay_verified_at timestamptz,
  pay_verified_by_name text,
  updated_at timestamptz not null default now(),
  updated_by_name text not null default ''
);

create table if not exists public.pf_contacts (
  id uuid primary key,
  employee_id uuid not null references public.profiles(id) on delete cascade,
  name text not null check (length(btrim(name)) between 1 and 120),
  relation text check (length(relation) <= 60),
  phone text not null check (length(btrim(phone)) between 1 and 40),
  alt_phone text check (length(alt_phone) <= 40),
  is_primary boolean not null default false,
  created_at timestamptz not null default now()
);
create index if not exists pf_contacts_emp on public.pf_contacts (employee_id);

-- Compensation history. Entries are never edited; a mistake is fixed by adding a "Correction".
create table if not exists public.pf_pay (
  id uuid primary key,
  employee_id uuid not null references public.profiles(id) on delete cascade,
  pay_type text not null check (pay_type in ('Hourly','Salary')),
  amount numeric(10,2) not null check (amount > 0 and amount < 1000000),
  effective_date date not null,
  reason text not null check (reason in ('Starting rate','Annual raise','Merit raise','Promotion','Role change','Market adjustment','Correction','Other')),
  approved_by_name text not null check (length(btrim(approved_by_name)) between 1 and 120),
  note text check (length(note) <= 500),
  entered_by uuid not null,
  entered_by_name text not null default '',
  created_at timestamptz not null default now()
);
create index if not exists pf_pay_emp on public.pf_pay (employee_id, effective_date desc, created_at desc);

create table if not exists public.pf_docs (
  id uuid primary key,
  employee_id uuid not null references public.profiles(id) on delete cascade,
  doc_type text not null check (doc_type in ('Job application','Offer letter','Handbook acknowledgment','Minor work certificate',
                                             'Food safety certification','Training record','Performance review',
                                             'Disciplinary document','Separation document','Other employment document')),
  title text not null check (length(btrim(title)) between 1 and 120),
  expires_on date,
  path text not null,
  file_name text not null default '',
  mime text not null default '',
  size_bytes int not null default 0,
  uploaded_by uuid not null,
  uploaded_by_name text not null default '',
  created_at timestamptz not null default now()
);
create index if not exists pf_docs_emp on public.pf_docs (employee_id, created_at desc);

create table if not exists public.pf_uniforms (
  id uuid primary key,
  employee_id uuid not null references public.profiles(id) on delete cascade,
  issued_on date not null,
  item text not null check (length(btrim(item)) between 1 and 80),
  size text check (length(size) <= 20),
  qty int not null default 1 check (qty between 1 and 50),
  returned_on date,
  note text check (length(note) <= 300),
  by_name text not null default '',
  created_at timestamptz not null default now()
);
create index if not exists pf_uniforms_emp on public.pf_uniforms (employee_id, issued_on desc);

alter table public.pf_details enable row level security;
alter table public.pf_contacts enable row level security;
alter table public.pf_pay enable row level security;
alter table public.pf_docs enable row level security;
alter table public.pf_uniforms enable row level security;
revoke all on public.pf_details, public.pf_contacts, public.pf_pay, public.pf_docs, public.pf_uniforms from anon, authenticated;

-- ============ Ask the employee for missing info ============
-- The Owner or a GM picks missing items and sends a request. The employee gets a notification and a card on
-- Home where they fill in just those items (and upload just those documents). They never see the rest of
-- their file. What they send goes straight into the file and the requester is notified.
create table if not exists public.pf_requests (
  id uuid primary key,
  employee_id uuid not null references public.profiles(id) on delete cascade,
  items text[] not null check (array_length(items, 1) between 1 and 20 and items <@ array['birth_date','address','phone','personal_email','emergency_contact',
         'doc:Job application','doc:Handbook acknowledgment','doc:Minor work certificate','doc:Food safety certification']),
  done_items text[] not null default '{}',
  note text check (length(note) <= 500),
  status text not null default 'open' check (status in ('open','done','cancelled')),
  requested_by uuid not null,
  requested_by_name text not null default '',
  created_at timestamptz not null default now(),
  completed_at timestamptz
);
create index if not exists pf_requests_emp on public.pf_requests (employee_id, status);
alter table public.pf_requests enable row level security;
revoke all on public.pf_requests from anon, authenticated;

create or replace function public.pf_request_info(p_id uuid, p_emp uuid, p_items text[], p_note text)
returns void language plpgsql security definer set search_path = public as $$
declare nm text := public.pf_need(p_emp);
begin
  if p_emp = auth.uid() then raise exception 'not allowed'; end if;
  if exists (select 1 from public.pf_requests where id = p_id) then return; end if;   -- already sent (double tap)
  update public.pf_requests set status = 'cancelled' where employee_id = p_emp and status = 'open';   -- one open request at a time
  insert into public.pf_requests (id, employee_id, items, note, requested_by, requested_by_name)
  values (p_id, p_emp, p_items, nullif(btrim(p_note), ''), auth.uid(), public.my_name());
  perform public.audit('personnel info requested', p_emp, nm, jsonb_build_object('title', array_to_string(p_items, ', ')));
  begin
    perform public.push_send(array[p_emp], 'Info needed for your employee file',
      coalesce(public.my_name(), 'Your manager') || ' asked you to fill in ' || array_length(p_items, 1) || ' item' ||
      case when array_length(p_items, 1) = 1 then '' else 's' end || '. Open the app to send it.', '#home', 'pf-request');
  exception when others then null;   -- notifications not set up: still save
  end;
end $$;

create or replace function public.pf_cancel_request(p_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare e uuid;
begin
  select employee_id into e from public.pf_requests where id = p_id and status = 'open';
  if e is null then return; end if;
  perform public.pf_need(e);
  update public.pf_requests set status = 'cancelled' where id = p_id;
end $$;

-- The employee's own open request: only the item names, never file contents.
create or replace function public.pf_my_request()
returns table (id uuid, items text[], done_items text[], note text, requested_by_name text, created_at timestamptz)
language sql stable security definer set search_path = public as $$
  select r.id, r.items, r.done_items, r.note, r.requested_by_name, r.created_at from public.pf_requests r
  where r.employee_id = auth.uid() and r.status = 'open' and public.is_approved()
  order by r.created_at desc limit 1;
$$;

-- The employee answers. Only requested items are saved; anything else is ignored.
create or replace function public.pf_answer_request(p_id uuid, p jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare r public.pf_requests; got text[] := '{}'; nm text;
begin
  select * into r from public.pf_requests where id = p_id;
  if r.id is null or r.employee_id <> auth.uid() or r.status <> 'open' or not public.is_approved() then raise exception 'This request is no longer open.'; end if;
  select full_name into nm from public.profiles where id = r.employee_id;
  insert into public.pf_details (employee_id, updated_by_name) values (r.employee_id, nm) on conflict (employee_id) do nothing;
  if 'birth_date' = any (r.items) and nullif(p->>'birth_date', '') is not null then
    update public.pf_details set birth_date = (p->>'birth_date')::date, updated_at = now(), updated_by_name = nm where employee_id = r.employee_id; got := array_append(got, 'birth_date'); end if;
  if 'address' = any (r.items) and length(btrim(coalesce(p->>'address', ''))) > 0 then
    update public.pf_details set address = left(btrim(p->>'address'), 400), updated_at = now(), updated_by_name = nm where employee_id = r.employee_id; got := array_append(got, 'address'); end if;
  if 'personal_email' = any (r.items) and length(btrim(coalesce(p->>'personal_email', ''))) > 0 then
    update public.pf_details set personal_email = left(btrim(p->>'personal_email'), 200), updated_at = now(), updated_by_name = nm where employee_id = r.employee_id; got := array_append(got, 'personal_email'); end if;
  if 'phone' = any (r.items) and length(btrim(coalesce(p->>'phone', ''))) > 0 then
    if length(regexp_replace(p->>'phone', '\D', '', 'g')) not in (10, 11) then raise exception 'Enter a 10-digit phone number.'; end if;
    update public.profiles set phone = (select '(' || substr(d, 1, 3) || ') ' || substr(d, 4, 3) || '-' || substr(d, 7, 4)
                                        from (select right(regexp_replace(p->>'phone', '\D', '', 'g'), 10) d) x)
    where id = r.employee_id; got := array_append(got, 'phone'); end if;
  if 'emergency_contact' = any (r.items) and length(btrim(coalesce(p->>'ec_name', ''))) > 0 and length(btrim(coalesce(p->>'ec_phone', ''))) > 0 then
    insert into public.pf_contacts (id, employee_id, name, relation, phone, is_primary)
    values (gen_random_uuid(), r.employee_id, left(btrim(p->>'ec_name'), 120), nullif(left(btrim(coalesce(p->>'ec_relation', '')), 60), ''), left(btrim(p->>'ec_phone'), 40),
            not exists (select 1 from public.pf_contacts where employee_id = r.employee_id));
    got := array_append(got, 'emergency_contact'); end if;
  -- Documents were added one at a time with pf_answer_doc.
  got := got || array(select 'doc:' || d.doc_type from public.pf_docs d where d.employee_id = r.employee_id and d.created_at >= r.created_at
                       and ('doc:' || d.doc_type) = any (r.items));
  if coalesce(array_length(got, 1), 0) = 0 then raise exception 'Fill in at least one item.'; end if;
  update public.pf_requests set done_items = array(select distinct unnest(done_items || got)) where id = p_id;
  -- Done once every requested item has come in; otherwise it stays open for the rest.
  update public.pf_requests set status = 'done', completed_at = now() where id = p_id and items <@ done_items;
  perform public.audit('personnel info sent by employee', r.employee_id, nm, jsonb_build_object('title', array_to_string(got, ', ')));
  begin
    perform public.push_send(array[r.requested_by], coalesce(nm, 'An employee') || ' sent their info',
      'Their personnel file was updated. Open People & HR to review.', '#hr', 'pf-answer');
  exception when others then null;   -- notifications not set up: still save
  end;
end $$;

-- The employee uploads a requested document into their own folder.
create or replace function public.pf_answer_doc(p_req uuid, p_id uuid, p_type text, p_expires date, p_path text, p_file_name text, p_mime text, p_size int)
returns void language plpgsql security definer set search_path = public as $$
declare r public.pf_requests; nm text;
begin
  select * into r from public.pf_requests where id = p_req;
  if r.id is null or r.employee_id <> auth.uid() or r.status <> 'open' or not (('doc:' || p_type) = any (r.items)) then raise exception 'This request is no longer open.'; end if;
  if p_path not like auth.uid()::text || '/%' then raise exception 'bad file'; end if;
  if exists (select 1 from public.pf_docs where id = p_id) then return; end if;
  select full_name into nm from public.profiles where id = auth.uid();
  insert into public.pf_docs (id, employee_id, doc_type, title, expires_on, path, file_name, mime, size_bytes, uploaded_by, uploaded_by_name)
  values (p_id, auth.uid(), p_type, p_type, p_expires, p_path, coalesce(p_file_name, ''), coalesce(p_mime, ''), coalesce(p_size, 0), auth.uid(), coalesce(nm, ''));
  update public.pf_requests set done_items = array(select distinct unnest(done_items || array['doc:' || p_type])) where id = p_req;
end $$;

-- Let an employee upload (not read or delete) into their own folder while a request asks for a document.
create or replace function public.pf_can_self_upload(p_folder text)
returns boolean language sql stable security definer set search_path = public as $$
  select p_folder = auth.uid()::text and public.is_approved() and exists (
    select 1 from public.pf_requests r where r.employee_id = auth.uid() and r.status = 'open'
      and exists (select 1 from unnest(r.items) i where i like 'doc:%'));
$$;

-- ============ List: everyone whose file I can open, with what the checklist needs ============
drop function if exists public.pf_list();
create or replace function public.pf_list()
returns table (id uuid, full_name text, role text, stores text[], home_store text, status text, positions text[],
               phone text, avatar_path text, employee_number text, birth_date date, hire_date date, has_address boolean,
               contacts int, pay_amount numeric, pay_type text, pay_verified_at timestamptz, doc_types text[],
               minor_cert_until date, uniforms int, separation_date date, separation_type text, request_open boolean)
language sql stable security definer set search_path = public as $$
  select p.id, p.full_name, p.role, p.stores, p.home_store, p.status, coalesce(p.positions, '{}'), p.phone, p.avatar_path,
         d.employee_number, d.birth_date, d.hire_date, coalesce(length(btrim(d.address)) > 0, false),
         (select count(*)::int from public.pf_contacts c where c.employee_id = p.id),
         pay.amount, pay.pay_type, d.pay_verified_at,
         coalesce((select array_agg(distinct x.doc_type) from public.pf_docs x where x.employee_id = p.id), '{}'),
         (select max(coalesce(x.expires_on, date '9999-12-31')) from public.pf_docs x where x.employee_id = p.id and x.doc_type = 'Minor work certificate'),
         (select count(*)::int from public.pf_uniforms u where u.employee_id = p.id),
         d.separation_date, d.separation_type,
         exists (select 1 from public.pf_requests r where r.employee_id = p.id and r.status = 'open')
  from public.profiles p
  left join public.pf_details d on d.employee_id = p.id
  left join lateral (select x.amount, x.pay_type from public.pf_pay x where x.employee_id = p.id and x.effective_date <= current_date
                     order by x.effective_date desc, x.created_at desc limit 1) pay on true
  where p.status <> 'pending' and public.pf_can(p.id)
  order by p.full_name;
$$;

-- ============ One whole file ============
create or replace function public.pf_get(p_emp uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare r jsonb;
begin
  perform public.pf_need(p_emp);
  select jsonb_build_object(
    'profile', (select jsonb_build_object('id', p.id, 'full_name', p.full_name, 'email', p.email, 'phone', p.phone, 'role', p.role,
                  'stores', p.stores, 'home_store', p.home_store, 'status', p.status, 'positions', coalesce(p.positions, '{}'),
                  'avatar_path', p.avatar_path, 'joined', p.created_at) from public.profiles p where p.id = p_emp),
    'details', (select to_jsonb(d) from public.pf_details d where d.employee_id = p_emp),
    'contacts', coalesce((select jsonb_agg(to_jsonb(c) order by c.is_primary desc, c.created_at) from public.pf_contacts c where c.employee_id = p_emp), '[]'),
    'pay', coalesce((select jsonb_agg(to_jsonb(x) order by x.effective_date desc, x.created_at desc) from public.pf_pay x where x.employee_id = p_emp), '[]'),
    'docs', coalesce((select jsonb_agg(to_jsonb(x) order by x.created_at desc) from public.pf_docs x where x.employee_id = p_emp), '[]'),
    'uniforms', coalesce((select jsonb_agg(to_jsonb(u) order by u.issued_on desc, u.created_at desc) from public.pf_uniforms u where u.employee_id = p_emp), '[]'),
    'writeups', coalesce(public.pf_try('select to_jsonb(coalesce((select jsonb_agg(jsonb_build_object(''id'', w.id, ''store'', w.store, ''incident_date'', w.incident_date, ''category'', w.category,
                  ''level'', w.level, ''status'', w.status, ''description'', w.description, ''by'', w.created_by_name, ''reviewed_by'', w.reviewed_by_name,
                  ''employee_comment'', w.employee_comment, ''acknowledged_at'', w.acknowledged_at) order by w.incident_date desc, w.created_at desc)
                  from public.writeups w where w.employee_id = $1), ''[]''))', p_emp), '[]'::jsonb),
    'attendance_points', coalesce(public.pf_try('select to_jsonb(public.att_active_points($1))', p_emp), '0'::jsonb),
    'attendance', coalesce(public.pf_try('select to_jsonb(coalesce((select jsonb_agg(jsonb_build_object(''date'', i.business_date, ''store'', i.store, ''category'', i.category, ''status'', i.status,
                  ''points'', i.points, ''expires_at'', i.expires_at, ''note'', i.note) order by i.business_date desc)
                  from (select * from public.attendance_incidents where employee_id = $1 and status in (''pending'',''confirmed'',''excused'')
                        and business_date > current_date - 365 order by business_date desc limit 40) i), ''[]''))', p_emp), '[]'::jsonb),
    'training', coalesce(public.pf_try('select to_jsonb(coalesce((select jsonb_agg(jsonb_build_object(''title'', m.title, ''area'', m.area, ''status'', a.status, ''due_date'', a.due_date,
                  ''signed_off_at'', a.signed_off_at, ''signed_off_by'', a.signed_off_name) order by a.assigned_at desc)
                  from public.training_assignments a join public.training_modules m on m.id = a.module_id where a.employee_id = $1), ''[]''))', p_emp), '[]'::jsonb),
    'stations', coalesce(public.pf_try('select to_jsonb(coalesce((select jsonb_agg(jsonb_build_object(''station'', s.name, ''store'', s.store, ''part'', t.part, ''status'', t.status,
                  ''by'', t.updated_name, ''at'', t.updated_at) order by s.store, s.sort, t.part)
                  from public.training t join public.stations s on s.id = t.station_id where t.employee_id = $1 and t.status <> ''not_started''), ''[]''))', p_emp), '[]'::jsonb),
    'observations', coalesce(public.pf_try('select to_jsonb(coalesce((select jsonb_agg(jsonb_build_object(''at'', o.created_at, ''store'', o.store, ''category'', o.category, ''kind'', o.kind,
                  ''note'', o.note, ''by'', o.by_name) order by o.created_at desc)
                  from (select * from public.observations where employee_id = $1 and not void order by created_at desc limit 25) o), ''[]''))', p_emp), '[]'::jsonb),
    'quality', coalesce(public.pf_try('select to_jsonb(coalesce((select jsonb_agg(jsonb_build_object(''date'', q.business_date, ''store'', q.store, ''type'', q.check_type, ''result'', q.result,
                  ''note'', q.note, ''by'', q.checked_name) order by q.business_date desc)
                  from (select * from public.quality_checks where employee_id = $1 and not void order by business_date desc limit 25) q), ''[]''))', p_emp), '[]'::jsonb),
    'quality_90', coalesce(public.pf_try('select to_jsonb((select jsonb_build_object(''passed'', count(*) filter (where result = ''passed''), ''needs_correction'', count(*) filter (where result = ''needs_correction''))
                  from public.quality_checks where employee_id = $1 and not void and business_date > current_date - 90))', p_emp), '{}'::jsonb),
    'request', (select to_jsonb(rq) from public.pf_requests rq where rq.employee_id = p_emp and rq.status <> 'cancelled' order by rq.created_at desc limit 1),
    'stars_total', coalesce(public.pf_try('select to_jsonb((select count(*) from public.gold_stars where employee_id = $1))', p_emp), '0'::jsonb),
    'stars', coalesce(public.pf_try('select to_jsonb(coalesce((select jsonb_agg(jsonb_build_object(''at'', g.created_at, ''store'', g.store, ''reason'', g.reason, ''by'', g.awarded_name) order by g.created_at desc)
                  from (select * from public.gold_stars where employee_id = $1 order by created_at desc limit 10) g), ''[]''))', p_emp), '[]'::jsonb)
  ) into r;
  return r;
end $$;

-- ============ Saving ============
create or replace function public.pf_save_details(p_emp uuid, p jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare nm text := public.pf_need(p_emp);
begin
  insert into public.pf_details as d (employee_id, employee_number, birth_date, hire_date, address, personal_email, notes,
                                      separation_date, separation_type, separation_reason, rehire_eligible, updated_at, updated_by_name)
  values (p_emp, nullif(btrim(p->>'employee_number'), ''), nullif(p->>'birth_date', '')::date, nullif(p->>'hire_date', '')::date,
          nullif(btrim(p->>'address'), ''), nullif(btrim(p->>'personal_email'), ''), nullif(btrim(p->>'notes'), ''),
          nullif(p->>'separation_date', '')::date, nullif(p->>'separation_type', ''), nullif(btrim(p->>'separation_reason'), ''),
          nullif(p->>'rehire_eligible', ''), now(), public.my_name())
  on conflict (employee_id) do update set
    employee_number = excluded.employee_number, birth_date = excluded.birth_date, hire_date = excluded.hire_date,
    address = excluded.address, personal_email = excluded.personal_email, notes = excluded.notes,
    separation_date = excluded.separation_date, separation_type = excluded.separation_type,
    separation_reason = excluded.separation_reason, rehire_eligible = excluded.rehire_eligible,
    updated_at = now(), updated_by_name = public.my_name();
  perform public.audit('personnel file updated', p_emp, nm, '{}'::jsonb);
end $$;

create or replace function public.pf_save_contact(p_id uuid, p_emp uuid, p_name text, p_relation text, p_phone text, p_alt text, p_primary boolean)
returns void language plpgsql security definer set search_path = public as $$
declare nm text := public.pf_need(p_emp);
begin
  if exists (select 1 from public.pf_contacts where id = p_id and employee_id <> p_emp) then raise exception 'not allowed'; end if;
  if coalesce(p_primary, false) then update public.pf_contacts set is_primary = false where employee_id = p_emp and id <> p_id; end if;
  insert into public.pf_contacts (id, employee_id, name, relation, phone, alt_phone, is_primary)
  values (p_id, p_emp, btrim(p_name), nullif(btrim(p_relation), ''), btrim(p_phone), nullif(btrim(p_alt), ''), coalesce(p_primary, false))
  on conflict (id) do update set name = excluded.name, relation = excluded.relation, phone = excluded.phone,
    alt_phone = excluded.alt_phone, is_primary = excluded.is_primary;
  perform public.audit('personnel emergency contact saved', p_emp, nm, '{}'::jsonb);
end $$;

create or replace function public.pf_remove_contact(p_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare e uuid; nm text;
begin
  select employee_id into e from public.pf_contacts where id = p_id;
  if e is null then return; end if;
  nm := public.pf_need(e);
  delete from public.pf_contacts where id = p_id;
  perform public.audit('personnel emergency contact removed', e, nm, '{}'::jsonb);
end $$;

create or replace function public.pf_add_pay(p_id uuid, p_emp uuid, p_type text, p_amount numeric, p_effective date, p_reason text, p_approved text, p_note text)
returns void language plpgsql security definer set search_path = public as $$
declare nm text := public.pf_need(p_emp);
begin
  if exists (select 1 from public.pf_pay where id = p_id) then return; end if;   -- already saved (double tap)
  insert into public.pf_pay (id, employee_id, pay_type, amount, effective_date, reason, approved_by_name, note, entered_by, entered_by_name)
  values (p_id, p_emp, p_type, round(p_amount, 2), p_effective, p_reason, btrim(p_approved), nullif(btrim(p_note), ''), auth.uid(), public.my_name());
  insert into public.pf_details (employee_id, pay_verified_at, pay_verified_by_name, updated_by_name)
  values (p_emp, now(), public.my_name(), public.my_name())
  on conflict (employee_id) do update set pay_verified_at = now(), pay_verified_by_name = public.my_name();
  perform public.audit('compensation change recorded', p_emp, nm,
    jsonb_build_object('title', p_type || ' ' || round(p_amount, 2)::text, 'business_date', p_effective::text, 'shift', p_reason));
end $$;

create or replace function public.pf_verify_pay(p_emp uuid)
returns void language plpgsql security definer set search_path = public as $$
declare nm text := public.pf_need(p_emp);
begin
  insert into public.pf_details (employee_id, pay_verified_at, pay_verified_by_name, updated_by_name)
  values (p_emp, now(), public.my_name(), public.my_name())
  on conflict (employee_id) do update set pay_verified_at = now(), pay_verified_by_name = public.my_name();
  perform public.audit('pay rate verified', p_emp, nm, '{}'::jsonb);
end $$;

create or replace function public.pf_add_doc(p_id uuid, p_emp uuid, p_type text, p_title text, p_expires date, p_path text, p_file_name text, p_mime text, p_size int)
returns void language plpgsql security definer set search_path = public as $$
declare nm text := public.pf_need(p_emp);
begin
  if p_path not like p_emp::text || '/%' then raise exception 'bad file'; end if;
  if exists (select 1 from public.pf_docs where id = p_id) then return; end if;   -- already saved (double tap)
  insert into public.pf_docs (id, employee_id, doc_type, title, expires_on, path, file_name, mime, size_bytes, uploaded_by, uploaded_by_name)
  values (p_id, p_emp, p_type, btrim(p_title), p_expires, p_path, coalesce(p_file_name, ''), coalesce(p_mime, ''), coalesce(p_size, 0), auth.uid(), public.my_name());
  perform public.audit('personnel document added', p_emp, nm, jsonb_build_object('title', btrim(p_title), 'shift', p_type));
end $$;

-- Removes the record and returns the stored file's path so the app can delete the file too.
create or replace function public.pf_remove_doc(p_id uuid)
returns text language plpgsql security definer set search_path = public as $$
declare d public.pf_docs; nm text;
begin
  select * into d from public.pf_docs where id = p_id;
  if d.id is null then raise exception 'not allowed'; end if;
  nm := public.pf_need(d.employee_id);
  delete from public.pf_docs where id = p_id;
  perform public.audit('personnel document removed', d.employee_id, nm, jsonb_build_object('title', d.title, 'shift', d.doc_type));
  return d.path;
end $$;

create or replace function public.pf_save_uniform(p_id uuid, p_emp uuid, p_issued date, p_item text, p_size text, p_qty int, p_returned date, p_note text)
returns void language plpgsql security definer set search_path = public as $$
declare nm text := public.pf_need(p_emp);
begin
  if exists (select 1 from public.pf_uniforms where id = p_id and employee_id <> p_emp) then raise exception 'not allowed'; end if;
  insert into public.pf_uniforms (id, employee_id, issued_on, item, size, qty, returned_on, note, by_name)
  values (p_id, p_emp, p_issued, btrim(p_item), nullif(btrim(p_size), ''), coalesce(p_qty, 1), p_returned, nullif(btrim(p_note), ''), public.my_name())
  on conflict (id) do update set issued_on = excluded.issued_on, item = excluded.item, size = excluded.size, qty = excluded.qty,
    returned_on = excluded.returned_on, note = excluded.note;
  perform public.audit('uniform record saved', p_emp, nm, jsonb_build_object('title', btrim(p_item)));
end $$;

create or replace function public.pf_remove_uniform(p_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare e uuid; nm text;
begin
  select employee_id into e from public.pf_uniforms where id = p_id;
  if e is null then return; end if;
  nm := public.pf_need(e);
  delete from public.pf_uniforms where id = p_id;
  perform public.audit('uniform record removed', e, nm, '{}'::jsonb);
end $$;

-- ============ Private document bucket: personnel-files/<employee id>/<file>, 10 MB each ============
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('personnel-files', 'personnel-files', false, 10485760,
        array['image/jpeg','image/png','image/webp','image/heic','image/heif','application/pdf',
              'application/msword','application/vnd.openxmlformats-officedocument.wordprocessingml.document'])
on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists "upload personnel files" on storage.objects;
create policy "upload personnel files" on storage.objects for insert to authenticated
  with check (bucket_id = 'personnel-files' and (public.pf_can_folder((storage.foldername(name))[1])
                                                 or public.pf_can_self_upload((storage.foldername(name))[1])));
drop policy if exists "view personnel files" on storage.objects;
create policy "view personnel files" on storage.objects for select to authenticated
  using (bucket_id = 'personnel-files' and public.pf_can_folder((storage.foldername(name))[1]));
drop policy if exists "remove personnel files" on storage.objects;
create policy "remove personnel files" on storage.objects for delete to authenticated
  using (bucket_id = 'personnel-files' and public.pf_can_folder((storage.foldername(name))[1]));

-- ============ Grants ============
do $$
declare f text;
begin
  foreach f in array array[
    'pf_gm_stores()', 'pf_can(uuid)', 'pf_can_folder(text)', 'pf_need(uuid)', 'pf_list()', 'pf_get(uuid)',
    'pf_save_details(uuid, jsonb)', 'pf_save_contact(uuid, uuid, text, text, text, text, boolean)', 'pf_remove_contact(uuid)',
    'pf_add_pay(uuid, uuid, text, numeric, date, text, text, text)', 'pf_verify_pay(uuid)',
    'pf_add_doc(uuid, uuid, text, text, date, text, text, text, int)', 'pf_remove_doc(uuid)',
    'pf_save_uniform(uuid, uuid, date, text, text, int, date, text)', 'pf_remove_uniform(uuid)',
    'pf_request_info(uuid, uuid, text[], text)', 'pf_cancel_request(uuid)', 'pf_my_request()', 'pf_answer_request(uuid, jsonb)',
    'pf_answer_doc(uuid, uuid, text, date, text, text, text, int)', 'pf_can_self_upload(text)']
  loop
    execute format('revoke all on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;
