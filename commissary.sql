-- Commissary department. Run once in Supabase → SQL Editor (safe to run again).
-- Needs: rbac.sql, notify.sql, roles.sql, annaudience.sql, invites.sql.
-- Commissary staff are assigned to Baton Rouge and/or Prairieville under People.

-- ============ The role ============
alter table public.profiles drop constraint if exists profiles_role_check;
alter table public.profiles add constraint profiles_role_check check (role in ('owner','gm','lead_manager','shift_manager','crew','commissary'));
alter table public.announcements drop constraint if exists announcements_roles_ok;
alter table public.announcements add constraint announcements_roles_ok
  check (audience_roles is null or audience_roles <@ array['crew','shift_manager','lead_manager','gm','owner','commissary']::text[]);

insert into public.permissions (perm, label, sort) values
  ('commissary.work',    'Work in the commissary: requests, logs and store chat', 180),
  ('commissary.request', 'Send product requests and quality concerns to the commissary', 190),
  ('commissary.admin',   'Oversee the commissary and assign commissary tasks', 200)
on conflict (perm) do update set label = excluded.label, sort = excluded.sort;
insert into public.role_permissions (role, perm) values
  ('commissary','commissary.work'),('commissary','announcements.read'),
  ('shift_manager','commissary.request'),('lead_manager','commissary.request'),
  ('gm','commissary.request'),('gm','commissary.admin'),
  ('owner','commissary.request'),('owner','commissary.admin')
on conflict do nothing;

-- Can I see commissary records for this store?
create or replace function public.comm_store(s text)
returns boolean language sql stable security definer set search_path = public as $$
  select s in ('Baton Rouge','Prairieville') and public.can_store(s)
     and (public.has_perm('commissary.work') or public.has_perm('commissary.request') or public.has_perm('commissary.admin'));
$$;
grant execute on function public.comm_store(text) to authenticated;

create or replace function public.comm_staff(s text)
returns uuid[] language sql stable security definer set search_path = public as $$
  select coalesce(array_agg(id), '{}') from public.profiles
  where status = 'active' and s = any (stores) and public.user_has_perm(id, 'commissary.work');
$$;
create or replace function public.comm_managers(s text)
returns uuid[] language sql stable security definer set search_path = public as $$
  select coalesce(array_agg(id), '{}') from public.profiles
  where status = 'active' and public.user_can_store(id, s) and public.user_has_perm(id, 'commissary.request')
    and not public.user_has_perm(id, 'commissary.work');
$$;
create or replace function public.comm_admins()
returns uuid[] language sql stable security definer set search_path = public as $$
  select coalesce(array_agg(id), '{}') from public.profiles where status = 'active' and public.user_has_perm(id, 'commissary.admin');
$$;
revoke execute on function public.comm_staff(text), public.comm_managers(text), public.comm_admins() from public, anon, authenticated;

-- ============ Photos ============
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('commissary-photos', 'commissary-photos', false, 10485760, array['image/jpeg','image/png','image/webp','image/heic','image/heif'])
on conflict (id) do nothing;
-- Paths: <store-slug>/<uuid>.jpg for requests, concerns and chat; tasks/<uuid>.jpg for task proof.
create or replace function public.comm_photo_ok(folder text)
returns boolean language sql stable security definer set search_path = public as $$
  select case when folder = 'tasks' then public.has_perm('commissary.work') or public.has_perm('commissary.admin')
              else exists (select 1 from unnest(array['Baton Rouge','Prairieville']) x where public.store_slug(x) = folder and public.comm_store(x)) end;
$$;
grant execute on function public.comm_photo_ok(text) to authenticated;
drop policy if exists "upload commissary photos" on storage.objects;
create policy "upload commissary photos" on storage.objects for insert to authenticated
  with check (bucket_id = 'commissary-photos' and public.comm_photo_ok((storage.foldername(name))[1]));
drop policy if exists "view commissary photos" on storage.objects;
create policy "view commissary photos" on storage.objects for select to authenticated
  using (bucket_id = 'commissary-photos' and public.comm_photo_ok((storage.foldername(name))[1]));

-- ============ Product requests ============
create table if not exists public.commissary_requests (
  id uuid primary key,                       -- made by the phone, so a double tap can't save twice
  number bigint generated always as identity,
  store text not null check (store in ('Baton Rouge','Prairieville')),
  product text not null check (length(btrim(product)) between 1 and 120),
  quantity text not null check (length(btrim(quantity)) between 1 and 60),
  needed_date date not null,
  priority text not null check (priority in ('Routine','Time-Sensitive','Urgent')),
  notes text not null default '' check (length(notes) <= 1000),
  photo_paths text[] not null default '{}',
  status text not null default 'Pending' check (status in ('Pending','Accepted','Preparing','Ready for delivery','Delivered','Completed')),
  created_by uuid not null, created_name text not null default '', created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(), updated_name text not null default ''
);
create index if not exists comm_req_store on public.commissary_requests (store, created_at desc);
create table if not exists public.commissary_request_updates (
  id bigint generated always as identity primary key,
  request_id uuid not null references public.commissary_requests(id) on delete cascade,
  status text not null, note text not null default '', by_id uuid, by_name text not null default '', at timestamptz not null default now()
);
alter table public.commissary_requests enable row level security;
alter table public.commissary_request_updates enable row level security;
drop policy if exists comm_req_read on public.commissary_requests;
create policy comm_req_read on public.commissary_requests for select to authenticated using (public.comm_store(store));
drop policy if exists comm_req_upd_read on public.commissary_request_updates;
create policy comm_req_upd_read on public.commissary_request_updates for select to authenticated
  using (exists (select 1 from public.commissary_requests r where r.id = request_id and public.comm_store(r.store)));
revoke all on public.commissary_requests, public.commissary_request_updates from anon, authenticated;
grant select on public.commissary_requests, public.commissary_request_updates to authenticated;

create or replace function public.comm_request_create(p_id uuid, p_store text, p_product text, p_quantity text, p_needed date,
  p_priority text, p_notes text, p_photos text[])
returns public.commissary_requests language plpgsql security definer set search_path = public as $$
declare r public.commissary_requests;
begin
  select * into r from public.commissary_requests where id = p_id;
  if r.id is not null then return r; end if;   -- second tap
  if not (public.has_perm('commissary.request') and public.comm_store(p_store)) then raise exception 'You can''t send requests for this store.'; end if;
  if coalesce(btrim(p_product), '') = '' then raise exception 'Add the product.'; end if;
  if coalesce(btrim(p_quantity), '') = '' then raise exception 'Add the quantity.'; end if;
  if p_needed is null or p_needed < public.store_today() then raise exception 'Pick the date you need it (today or later).'; end if;
  if p_priority not in ('Routine','Time-Sensitive','Urgent') then raise exception 'Pick a priority.'; end if;
  if exists (select 1 from unnest(coalesce(p_photos, '{}')) x where split_part(x, '/', 1) <> public.store_slug(p_store)) then raise exception 'Photo is for another store.'; end if;
  insert into public.commissary_requests (id, store, product, quantity, needed_date, priority, notes, photo_paths, created_by, created_name, updated_name)
  values (p_id, p_store, btrim(p_product), btrim(p_quantity), p_needed, p_priority, coalesce(btrim(p_notes), ''), coalesce(p_photos, '{}'),
          auth.uid(), public.my_name(), public.my_name())
  returning * into r;
  insert into public.commissary_request_updates (request_id, status, by_id, by_name) values (r.id, 'Pending', auth.uid(), public.my_name());
  perform public.push_send(public.comm_staff(p_store) || case when p_priority = 'Urgent' then public.comm_admins() else '{}' end,
    case when p_priority = 'Urgent' then 'URGENT request: ' else 'New request: ' end || r.product || ' · ' || r.store,
    r.quantity || ' needed ' || to_char(r.needed_date, 'Dy Mon FMDD') || coalesce(' · ' || nullif(r.notes, ''), ''), '#comm', 'comm-req');
  return r;
end $$;
grant execute on function public.comm_request_create(uuid, text, text, text, date, text, text, text[]) to authenticated;

create or replace function public.comm_request_status(p_id uuid, p_status text, p_note text default null)
returns public.commissary_requests language plpgsql security definer set search_path = public as $$
declare r public.commissary_requests;
begin
  select * into r from public.commissary_requests where id = p_id for update;
  if r.id is null then raise exception 'That request was not found.'; end if;
  if not ((public.has_perm('commissary.work') or public.has_perm('commissary.admin')) and public.comm_store(r.store)) then
    raise exception 'Only the commissary can update a request.'; end if;
  if p_status not in ('Pending','Accepted','Preparing','Ready for delivery','Delivered','Completed') then raise exception 'Pick a status.'; end if;
  if p_status = r.status and coalesce(btrim(p_note), '') = '' then return r; end if;
  update public.commissary_requests set status = p_status, updated_at = now(), updated_name = public.my_name() where id = p_id returning * into r;
  insert into public.commissary_request_updates (request_id, status, note, by_id, by_name)
  values (r.id, p_status, coalesce(btrim(p_note), ''), auth.uid(), public.my_name());
  perform public.push_send(array[r.created_by] || case when p_status in ('Ready for delivery','Delivered') then public.comm_managers(r.store) else '{}' end,
    r.product || ': ' || p_status, r.store || coalesce(' · ' || nullif(btrim(p_note), ''), ''), '#comm', 'comm-req-' || r.number);
  return r;
end $$;
grant execute on function public.comm_request_status(uuid, text, text) to authenticated;

-- ============ Quality concerns ============
create table if not exists public.commissary_concerns (
  id uuid primary key,
  store text not null check (store in ('Baton Rouge','Prairieville')),
  request_id uuid references public.commissary_requests(id) on delete set null,
  product text not null check (length(btrim(product)) between 1 and 120),
  description text not null check (length(btrim(description)) between 1 and 1000),
  photo_paths text[] not null default '{}',
  status text not null default 'open' check (status in ('open','resolved')),
  created_by uuid not null, created_name text not null default '', created_at timestamptz not null default now(),
  resolved_by uuid, resolved_name text, resolved_at timestamptz, resolution text
);
alter table public.commissary_concerns enable row level security;
drop policy if exists comm_concern_read on public.commissary_concerns;
create policy comm_concern_read on public.commissary_concerns for select to authenticated using (public.comm_store(store));
revoke all on public.commissary_concerns from anon, authenticated;
grant select on public.commissary_concerns to authenticated;

create or replace function public.comm_concern_create(p_id uuid, p_store text, p_request uuid, p_product text, p_description text, p_photos text[])
returns void language plpgsql security definer set search_path = public as $$
begin
  if exists (select 1 from public.commissary_concerns where id = p_id) then return; end if;
  if not ((public.has_perm('commissary.request') or public.has_perm('commissary.work')) and public.comm_store(p_store)) then
    raise exception 'You can''t report concerns for this store.'; end if;
  if coalesce(btrim(p_product), '') = '' then raise exception 'Add the product.'; end if;
  if coalesce(btrim(p_description), '') = '' then raise exception 'Describe the problem.'; end if;
  if p_request is not null and not exists (select 1 from public.commissary_requests where id = p_request and store = p_store) then raise exception 'That request is for another store.'; end if;
  if exists (select 1 from unnest(coalesce(p_photos, '{}')) x where split_part(x, '/', 1) <> public.store_slug(p_store)) then raise exception 'Photo is for another store.'; end if;
  insert into public.commissary_concerns (id, store, request_id, product, description, photo_paths, created_by, created_name)
  values (p_id, p_store, p_request, btrim(p_product), btrim(p_description), coalesce(p_photos, '{}'), auth.uid(), public.my_name());
  perform public.push_send(public.comm_staff(p_store) || public.comm_admins(), 'Quality concern: ' || btrim(p_product),
    p_store || ' · ' || left(btrim(p_description), 140), '#comm', 'comm-concern');
end $$;
grant execute on function public.comm_concern_create(uuid, text, uuid, text, text, text[]) to authenticated;

create or replace function public.comm_concern_resolve(p_id uuid, p_resolution text)
returns void language plpgsql security definer set search_path = public as $$
declare c public.commissary_concerns;
begin
  select * into c from public.commissary_concerns where id = p_id for update;
  if c.id is null then raise exception 'That concern was not found.'; end if;
  if not ((public.has_perm('commissary.work') or public.has_perm('commissary.admin')) and public.comm_store(c.store)) then
    raise exception 'Only the commissary or a GM can resolve concerns.'; end if;
  if coalesce(btrim(p_resolution), '') = '' then raise exception 'Say what was done.'; end if;
  if c.status = 'resolved' then return; end if;
  update public.commissary_concerns set status = 'resolved', resolved_by = auth.uid(), resolved_name = public.my_name(), resolved_at = now(),
    resolution = btrim(p_resolution) where id = p_id;
  perform public.push_send(array[c.created_by], 'Concern resolved: ' || c.product, left(btrim(p_resolution), 160), '#comm', 'comm-concern');
end $$;
grant execute on function public.comm_concern_resolve(uuid, text) to authenticated;

-- ============ Store ↔ commissary chat (one thread per store) ============
create table if not exists public.commissary_messages (
  id uuid primary key,
  store text not null check (store in ('Baton Rouge','Prairieville')),
  sender_id uuid not null, sender_name text not null default '',
  from_commissary boolean not null,
  body text not null default '' check (length(body) <= 2000),
  photo_paths text[] not null default '{}',
  created_at timestamptz not null default now(),
  check (length(btrim(body)) > 0 or cardinality(photo_paths) > 0)
);
create index if not exists comm_msg_store on public.commissary_messages (store, created_at desc);
create table if not exists public.commissary_reads (
  user_id uuid not null, store text not null, read_at timestamptz not null default now(), primary key (user_id, store)
);
alter table public.commissary_messages enable row level security;
alter table public.commissary_reads enable row level security;
drop policy if exists comm_msg_read on public.commissary_messages;
create policy comm_msg_read on public.commissary_messages for select to authenticated using (public.comm_store(store));
drop policy if exists comm_reads_own on public.commissary_reads;
create policy comm_reads_own on public.commissary_reads for select to authenticated using (user_id = auth.uid());
revoke all on public.commissary_messages, public.commissary_reads from anon, authenticated;
grant select on public.commissary_messages, public.commissary_reads to authenticated;
do $$ begin
  begin alter publication supabase_realtime add table public.commissary_messages; exception when others then null; end;
end $$;

create or replace function public.comm_send(p_id uuid, p_store text, p_body text, p_photos text[])
returns void language plpgsql security definer set search_path = public as $$
declare mine boolean := public.has_perm('commissary.work'); who uuid[];
begin
  if exists (select 1 from public.commissary_messages where id = p_id) then return; end if;
  if not public.comm_store(p_store) then raise exception 'You can''t message the commissary for this store.'; end if;
  if coalesce(btrim(p_body), '') = '' and coalesce(cardinality(p_photos), 0) = 0 then raise exception 'Type a message or add a photo.'; end if;
  if exists (select 1 from unnest(coalesce(p_photos, '{}')) x where split_part(x, '/', 1) <> public.store_slug(p_store)) then raise exception 'Photo is for another store.'; end if;
  insert into public.commissary_messages (id, store, sender_id, sender_name, from_commissary, body, photo_paths)
  values (p_id, p_store, auth.uid(), public.my_name(), mine, coalesce(btrim(p_body), ''), coalesce(p_photos, '{}'));
  insert into public.commissary_reads (user_id, store, read_at) values (auth.uid(), p_store, now())
  on conflict (user_id, store) do update set read_at = now();
  who := case when mine then public.comm_managers(p_store) else public.comm_staff(p_store) end;
  perform public.push_send(array(select x from unnest(who) x where x <> auth.uid()),
    case when mine then 'Commissary · ' else p_store || ' · ' end || public.my_name(),
    coalesce(nullif(left(btrim(p_body), 160), ''), 'Photo'), '#cchat', 'comm-chat-' || public.store_slug(p_store));
end $$;
grant execute on function public.comm_send(uuid, text, text, text[]) to authenticated;

create or replace function public.comm_mark_read(p_store text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.comm_store(p_store) then return; end if;
  insert into public.commissary_reads (user_id, store, read_at) values (auth.uid(), p_store, now())
  on conflict (user_id, store) do update set read_at = now();
end $$;
grant execute on function public.comm_mark_read(text) to authenticated;

create or replace function public.comm_unread()
returns table (store text, unread int) language sql stable security definer set search_path = public as $$
  select s, (select count(*) from public.commissary_messages m
             where m.store = s and m.sender_id <> auth.uid()
               and m.created_at > coalesce((select read_at from public.commissary_reads r where r.user_id = auth.uid() and r.store = s), '-infinity'))::int
  from unnest(array['Baton Rouge','Prairieville']) s where public.comm_store(s);
$$;
grant execute on function public.comm_unread() to authenticated;

-- ============ Commissary announcements (go to News) ============
create or replace function public.comm_announce(p_id uuid, p_kind text, p_stores text[], p_managers_only boolean, p_title text, p_body text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if exists (select 1 from public.announcements where id = p_id) then return; end if;
  if not public.has_perm('commissary.work') then raise exception 'Only commissary staff can post these.'; end if;
  if p_kind not in ('Available','Shortage','Delivery') then raise exception 'Pick what this is about.'; end if;
  if coalesce(cardinality(p_stores), 0) = 0 or exists (select 1 from unnest(p_stores) s where not public.comm_store(s)) then
    raise exception 'Pick your store(s).'; end if;
  if coalesce(btrim(p_title), '') = '' then raise exception 'Add a headline.'; end if;
  insert into public.announcements (id, store, title, body, author_id, author_name, audience_stores, audience_roles)
  values (p_id, case when cardinality(p_stores) = 1 then p_stores[1] end,
          left(case p_kind when 'Available' then 'Available: ' when 'Shortage' then 'Shortage: ' else 'Delivery: ' end || btrim(p_title), 120),
          left(coalesce(btrim(p_body), ''), 4000), auth.uid(), public.my_name(), p_stores,
          case when p_managers_only then array['shift_manager','lead_manager','gm','owner','commissary'] end);
end $$;
grant execute on function public.comm_announce(uuid, text, text[], boolean, text, text) to authenticated;

-- ============ Commissary tasks and logs ============
create table if not exists public.commissary_tasks (
  id uuid primary key,
  title text not null check (length(btrim(title)) between 1 and 120),
  details text not null default '' check (length(details) <= 1000),
  kind text not null check (kind in ('production','cooling','cleaning','inventory','labeling','other')),
  assignee uuid references public.profiles(id) on delete set null,      -- empty = anyone in the commissary
  repeat text not null check (repeat in ('once','daily','weekly','monthly')),
  start_date date not null,
  due_time time,
  needs_photo boolean not null default false,
  active boolean not null default true,
  created_by uuid not null default auth.uid(), created_name text not null default '', created_at timestamptz not null default now()
);
create table if not exists public.commissary_task_done (
  id uuid primary key,
  task_id uuid not null references public.commissary_tasks(id) on delete cascade,
  period date not null,                      -- the day, the Monday of the week, or the 1st of the month
  done_by uuid not null, done_name text not null default '', done_at timestamptz not null default now(),
  log jsonb not null default '{}'::jsonb,
  flagged boolean not null default false,    -- e.g. cooling temperatures out of range
  photo_path text, note text not null default '' check (length(note) <= 500),
  unique (task_id, period)
);
alter table public.commissary_tasks enable row level security;
alter table public.commissary_task_done enable row level security;
drop policy if exists comm_task_read on public.commissary_tasks;
create policy comm_task_read on public.commissary_tasks for select to authenticated
  using (public.has_perm('commissary.admin') or (public.has_perm('commissary.work') and (assignee is null or assignee = auth.uid())));
drop policy if exists comm_done_read on public.commissary_task_done;
create policy comm_done_read on public.commissary_task_done for select to authenticated
  using (public.has_perm('commissary.admin') or public.has_perm('commissary.work'));
revoke all on public.commissary_tasks, public.commissary_task_done from anon, authenticated;
grant select on public.commissary_tasks, public.commissary_task_done to authenticated;

create or replace function public.comm_period(t public.commissary_tasks, d date)
returns date language sql immutable as $$
  select case t.repeat when 'daily' then d when 'weekly' then date_trunc('week', d)::date
                       when 'monthly' then date_trunc('month', d)::date else t.start_date end;
$$;
create or replace function public.comm_due(t public.commissary_tasks, d date)
returns boolean language sql immutable as $$
  select t.active and case t.repeat when 'once' then d >= t.start_date else d >= t.start_date end;
$$;

create or replace function public.comm_task_save(p_id uuid, p_title text, p_details text, p_kind text, p_assignee uuid,
  p_repeat text, p_start date, p_due_time time, p_needs_photo boolean)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.has_perm('commissary.admin') then raise exception 'Only a GM or Owner can assign commissary tasks.'; end if;
  if coalesce(btrim(p_title), '') = '' then raise exception 'Add a title.'; end if;
  if p_kind not in ('production','cooling','cleaning','inventory','labeling','other') then raise exception 'Pick a type.'; end if;
  if p_repeat not in ('once','daily','weekly','monthly') then raise exception 'Pick how often.'; end if;
  if p_start is null then raise exception 'Pick a start date.'; end if;
  if p_assignee is not null and not public.user_has_perm(p_assignee, 'commissary.work') then raise exception 'That person isn''t in the commissary.'; end if;
  insert into public.commissary_tasks (id, title, details, kind, assignee, repeat, start_date, due_time, needs_photo, created_name)
  values (p_id, btrim(p_title), coalesce(btrim(p_details), ''), p_kind, p_assignee, p_repeat, p_start, p_due_time, coalesce(p_needs_photo, false), public.my_name())
  on conflict (id) do update set title = excluded.title, details = excluded.details, kind = excluded.kind, assignee = excluded.assignee,
    repeat = excluded.repeat, start_date = excluded.start_date, due_time = excluded.due_time, needs_photo = excluded.needs_photo;
  perform public.audit('commissary task saved', p_assignee, btrim(p_title), jsonb_build_object('repeat', p_repeat, 'kind', p_kind));
end $$;
grant execute on function public.comm_task_save(uuid, text, text, text, uuid, text, date, time, boolean) to authenticated;

create or replace function public.comm_task_stop(p_id uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.has_perm('commissary.admin') then raise exception 'Only a GM or Owner can stop commissary tasks.'; end if;
  update public.commissary_tasks set active = false where id = p_id;
end $$;
grant execute on function public.comm_task_stop(uuid) to authenticated;

-- What's on the list now (this day / week / month), with who did it.
create or replace function public.comm_tasks_now()
returns table (id uuid, title text, details text, kind text, assignee uuid, assignee_name text, repeat text, due_time time,
               needs_photo boolean, period date, done_id uuid, done_name text, done_at timestamptz, flagged boolean, log jsonb, photo_path text, note text)
language sql stable security definer set search_path = public as $$
  select t.id, t.title, t.details, t.kind, t.assignee, coalesce(p.full_name, ''), t.repeat, t.due_time, t.needs_photo,
         public.comm_period(t, public.store_today()), d.id, d.done_name, d.done_at, d.flagged, d.log, d.photo_path, d.note
  from public.commissary_tasks t
  left join public.profiles p on p.id = t.assignee
  left join public.commissary_task_done d on d.task_id = t.id and d.period = public.comm_period(t, public.store_today())
  where public.comm_due(t, public.store_today())
    and (t.repeat <> 'once' or d.id is null or d.done_at > now() - interval '18 hours')
    and (public.has_perm('commissary.admin') or (public.has_perm('commissary.work') and (t.assignee is null or t.assignee = auth.uid())))
  order by (d.id is not null), t.due_time nulls last, t.title;
$$;
grant execute on function public.comm_tasks_now() to authenticated;

-- Cooling: 135°F → 70°F within 2 hours, then → 41°F within 4 more (6 hours in all).
create or replace function public.comm_task_complete(p_id uuid, p_task uuid, p_log jsonb, p_photo text, p_note text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare t public.commissary_tasks; per date; flag boolean := false; l jsonb := coalesce(p_log, '{}'::jsonb);
begin
  if exists (select 1 from public.commissary_task_done where id = p_id) then return jsonb_build_object('ok', true); end if;
  select * into t from public.commissary_tasks where id = p_task;
  if t.id is null or not t.active then raise exception 'That task isn''t active.'; end if;
  if not (public.has_perm('commissary.work') and (t.assignee is null or t.assignee = auth.uid())) then raise exception 'This task isn''t assigned to you.'; end if;
  per := public.comm_period(t, public.store_today());
  if t.needs_photo and coalesce(p_photo, '') = '' then raise exception 'Add a photo to finish this task.'; end if;
  if p_photo is not null and p_photo !~ '^tasks/[0-9a-f-]+\.jpg$' then raise exception 'Bad photo.'; end if;
  if t.kind = 'production' and coalesce(btrim(l->>'item'), '') = '' then raise exception 'Add what was made.'; end if;
  if t.kind = 'cooling' then
    if coalesce(btrim(l->>'item'), '') = '' or l->>'t2' is null then raise exception 'Add the item and the 2-hour temperature.'; end if;
    flag := (l->>'t2')::numeric > 70 or (l->>'t6' is not null and (l->>'t6')::numeric > 41);
  end if;
  if t.kind = 'labeling' and coalesce((l->>'expired')::int, 0) > 0 then flag := true; end if;
  begin
    insert into public.commissary_task_done (id, task_id, period, done_by, done_name, log, flagged, photo_path, note)
    values (p_id, p_task, per, auth.uid(), public.my_name(), l, flag, p_photo, coalesce(btrim(p_note), ''));
  exception when unique_violation then raise exception 'Someone already finished this one.';
  end;
  if flag then
    perform public.push_send(public.comm_admins(), 'Commissary log flagged: ' || t.title,
      public.my_name() || case t.kind when 'cooling' then ' · cooling temperature out of range' else ' · expired product pulled' end, '#ctasks', 'comm-flag');
  end if;
  return jsonb_build_object('ok', true, 'flagged', flag);
end $$;
grant execute on function public.comm_task_complete(uuid, uuid, jsonb, text, text) to authenticated;

create or replace function public.comm_task_undo(p_done uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  delete from public.commissary_task_done where id = p_done and done_at > now() - interval '15 minutes'
    and (done_by = auth.uid() or public.has_perm('commissary.admin'));
  if not found then raise exception 'You can only undo your own task within 15 minutes.'; end if;
end $$;
grant execute on function public.comm_task_undo(uuid) to authenticated;

-- ============ GM overview ============
create or replace function public.comm_overview()
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare exp7 int; done7 int; exp30 int; done30 int;
begin
  if not public.has_perm('commissary.admin') then raise exception 'Only a GM or Owner can see the commissary overview.'; end if;
  select count(distinct (t.id, public.comm_period(t, g::date))), count(distinct d.id) into exp7, done7
  from public.commissary_tasks t cross join generate_series(public.store_today() - 6, public.store_today(), interval '1 day') g
  left join public.commissary_task_done d on d.task_id = t.id and d.period = public.comm_period(t, g::date)
  where t.active and g::date >= t.start_date and (t.repeat <> 'once' or g::date = t.start_date);
  select count(distinct (t.id, public.comm_period(t, g::date))), count(distinct d.id) into exp30, done30
  from public.commissary_tasks t cross join generate_series(public.store_today() - 29, public.store_today(), interval '1 day') g
  left join public.commissary_task_done d on d.task_id = t.id and d.period = public.comm_period(t, g::date)
  where t.active and g::date >= t.start_date and (t.repeat <> 'once' or g::date = t.start_date);
  return jsonb_build_object(
    'done7', done7, 'expected7', exp7, 'done30', done30, 'expected30', exp30,
    'stores', (select jsonb_agg(jsonb_build_object('store', s,
        'pending', (select count(*) from public.commissary_requests r where r.store = s and r.status = 'Pending'),
        'open', (select count(*) from public.commissary_requests r where r.store = s and r.status not in ('Delivered','Completed')),
        'urgent', (select count(*) from public.commissary_requests r where r.store = s and r.priority = 'Urgent' and r.status not in ('Delivered','Completed')),
        'overdue', (select count(*) from public.commissary_requests r where r.store = s and r.needed_date < public.store_today() and r.status not in ('Delivered','Completed')),
        'concerns', (select count(*) from public.commissary_concerns c where c.store = s and c.status = 'open'),
        'messages7', (select count(*) from public.commissary_messages m where m.store = s and m.created_at > now() - interval '7 days')))
      from unnest(array['Baton Rouge','Prairieville']) s),
    'flagged7', (select count(*) from public.commissary_task_done where flagged and done_at > now() - interval '7 days'));
end $$;
grant execute on function public.comm_overview() to authenticated;

-- Commissary staff list for task assignment (GM/Owner).
create or replace function public.comm_people()
returns table (id uuid, full_name text, stores text[]) language sql stable security definer set search_path = public as $$
  select id, full_name, stores from public.profiles
  where public.has_perm('commissary.admin') and status = 'active' and public.user_has_perm(id, 'commissary.work') order by full_name;
$$;
grant execute on function public.comm_people() to authenticated;

-- ============ Invites can be for commissary staff ============
alter table public.invites drop constraint if exists invites_role_check;
alter table public.invites add constraint invites_role_check check (role in ('gm','lead_manager','shift_manager','crew','commissary'));
create or replace function public.create_invite(p_id uuid, p_email text, p_role text, p_stores text[], p_auto boolean)
returns void language plpgsql security definer set search_path = public as $$
declare mine text := public.my_role(); e text := lower(btrim(coalesce(p_email, '')));
begin
  if exists (select 1 from public.invites where id = p_id) then return; end if;   -- second tap
  if not public.has_perm('people.manage') then raise exception 'not allowed'; end if;
  if e !~ '^[^@\s]+@[^@\s]+\.[^@\s]{2,}$' then raise exception 'Enter a valid email address.'; end if;
  if p_role not in ('gm','lead_manager','shift_manager','crew','commissary') then raise exception 'Pick a role.'; end if;
  if public.invite_rank(p_role) >= public.invite_rank(mine) then raise exception 'You can only invite roles below your own.'; end if;
  if p_role <> 'gm' and coalesce(cardinality(p_stores), 0) = 0 then raise exception 'Pick at least one store.'; end if;
  if exists (select 1 from unnest(coalesce(p_stores, '{}')) s where not public.can_store(s)) then raise exception 'You can only invite people to your own stores.'; end if;
  if exists (select 1 from public.profiles where lower(email) = e) then raise exception 'Someone with that email already has an account. Find them under People.'; end if;
  update public.invites set canceled = true where email = e and used_at is null and not canceled;   -- newest invite wins
  insert into public.invites (id, email, role, stores, auto_approve, invited_by, invited_name)
  values (p_id, e, p_role, case when p_role = 'gm' then '{}' else p_stores end, coalesce(p_auto, true), auth.uid(),
          coalesce((select full_name from public.profiles where id = auth.uid()), ''));
  perform public.audit('invite sent', null, e, jsonb_build_object('role', p_role, 'stores', p_stores, 'auto_approve', coalesce(p_auto, true)));
end $$;
