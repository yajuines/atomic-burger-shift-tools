-- Atomic Burger: role-based access control.
-- Roles: owner, gm (General Manager), lead_manager, shift_manager, crew.
-- Run in Supabase > SQL Editor AFTER schema.sql and roles.sql. Safe to run more than once.
-- Every rule below is enforced by the database, whatever the website shows.

-- ============ People: role, stores, status, custom permissions ============
alter table public.profiles drop constraint if exists profiles_role_check;
alter table public.profiles add column if not exists stores text[] not null default '{}';
alter table public.profiles add column if not exists status text not null default 'pending';
alter table public.profiles add column if not exists perm_grants text[] not null default '{}';
alter table public.profiles add column if not exists perm_denies text[] not null default '{}';
alter table public.profiles add column if not exists updated_at timestamptz;
alter table public.profiles add column if not exists updated_by uuid;

-- One-time move from the old roles (manager / lead / assistant / crew).
do $$
declare first_mgr uuid;
begin
  if exists (select 1 from public.profiles where role in ('manager','lead','assistant')) then
    select id into first_mgr from public.profiles where role = 'manager' and approved order by created_at limit 1;
    update public.profiles set role = 'owner' where id = first_mgr;
    update public.profiles set role = 'gm' where role = 'manager';
    update public.profiles set role = 'lead_manager' where role in ('lead','assistant');
    update public.profiles set status = 'active' where approved and status = 'pending';
    update public.profiles set stores = array[home_store] where home_store is not null and stores = '{}';
  end if;
end $$;

alter table public.profiles drop constraint if exists profiles_status_check;
alter table public.profiles add constraint profiles_status_check check (status in ('pending','active','suspended','deactivated'));
alter table public.profiles add constraint profiles_role_check check (role in ('owner','gm','lead_manager','shift_manager','crew'));
alter table public.profiles drop constraint if exists profiles_stores_check;
alter table public.profiles add constraint profiles_stores_check check (stores <@ array['Baton Rouge','Prairieville','Veterans']);

-- Keep the old "approved" flag in step with status.
create or replace function public.sync_approved()
returns trigger language plpgsql as $$
begin
  new.approved := (new.status = 'active');
  return new;
end $$;
drop trigger if exists sync_approved on public.profiles;
create trigger sync_approved before insert or update on public.profiles
  for each row execute function public.sync_approved();
update public.profiles set approved = (status = 'active');

-- ============ Permission catalog ============
create table if not exists public.permissions (
  perm text primary key,
  label text not null,
  sort int not null default 0
);
create table if not exists public.role_permissions (
  role text not null,
  perm text not null references public.permissions(perm) on delete cascade,
  primary key (role, perm)
);
alter table public.permissions enable row level security;
alter table public.role_permissions enable row level security;

insert into public.permissions (perm, label, sort) values
  ('prep.record',        'Record prep',                                 10),
  ('prep.view',          'See prep entries (today and yesterday)',      20),
  ('prep.view_history',  'See full prep history',                       30),
  ('prep.delete',        'Delete prep entries',                         40),
  ('announcements.read', 'Read announcements',                          50),
  ('announcements.post', 'Post announcements',                          60),
  ('messages.send',      'Send requests and concerns to management',    70),
  ('messages.read_all',  'Read and answer everyone''s messages',        80),
  ('people.view',        'See staff list for their stores',             90),
  ('people.manage',      'Approve, suspend and deactivate staff',      100),
  ('roles.assign',       'Change roles, stores and permissions',       110),
  ('audit.view',         'See the audit log',                          120)
on conflict (perm) do update set label = excluded.label, sort = excluded.sort;

-- Defaults per role. Custom grants and blocks per person sit on top of these.
delete from public.role_permissions;
insert into public.role_permissions (role, perm)
select 'owner', perm from public.permissions
union all select 'gm', perm from public.permissions where perm <> 'audit.view'
union all select 'lead_manager', unnest(array['prep.record','prep.view','prep.view_history','announcements.read','messages.send','people.view'])
union all select 'shift_manager', unnest(array['prep.record','prep.view','announcements.read','messages.send'])
union all select 'crew', unnest(array['announcements.read','messages.send']);

-- ============ Helper checks (run as the signed-in person) ============
create or replace function public.me_row()
returns public.profiles language sql stable security definer set search_path = public as $$
  select * from public.profiles where id = auth.uid();
$$;

create or replace function public.is_approved()
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.profiles where id = auth.uid() and status = 'active');
$$;

create or replace function public.my_role()
returns text language sql stable security definer set search_path = public as $$
  select role from public.profiles where id = auth.uid() and status = 'active';
$$;

create or replace function public.is_admin()
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce(public.my_role() in ('owner','gm'), false);
$$;
-- Older rules call is_manager(); it now means Owner or General Manager.
create or replace function public.is_manager()
returns boolean language sql stable security definer set search_path = public as $$
  select public.is_admin();
$$;

create or replace function public.has_perm(p text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.profiles pr
    where pr.id = auth.uid() and pr.status = 'active'
      and not (p = any (pr.perm_denies))
      and (p = any (pr.perm_grants)
           or exists (select 1 from public.role_permissions rp where rp.role = pr.role and rp.perm = p))
  );
$$;

create or replace function public.my_permissions()
returns text[] language sql stable security definer set search_path = public as $$
  select coalesce(array_agg(perm order by sort), '{}') from public.permissions where public.has_perm(perm);
$$;

-- Owner and GM cover both stores; everyone else only their assigned stores.
create or replace function public.my_stores()
returns text[] language sql stable security definer set search_path = public as $$
  select case when public.is_admin() then array['Baton Rouge','Prairieville','Veterans']
              else coalesce((select stores from public.profiles where id = auth.uid() and status = 'active'), '{}') end;
$$;

create or replace function public.can_store(s text)
returns boolean language sql stable security definer set search_path = public as $$
  select s = any (public.my_stores());
$$;

create or replace function public.can_store_slug(slug text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from unnest(public.my_stores()) x where public.store_slug(x) = slug);
$$;

-- Older rules call my_store(); keep it as "first assigned store".
create or replace function public.my_store()
returns text language sql stable security definer set search_path = public as $$
  select (public.my_stores())[1];
$$;

-- ============ Audit log ============
create table if not exists public.audit_log (
  id bigint generated always as identity primary key,
  at timestamptz not null default now(),
  actor_id uuid,
  actor_name text not null default '',
  action text not null,
  target_id uuid,
  target_name text not null default '',
  details jsonb not null default '{}'::jsonb
);
create index if not exists audit_log_at on public.audit_log (at desc);
alter table public.audit_log enable row level security;

create or replace function public.audit(p_action text, p_target uuid, p_target_name text, p_details jsonb)
returns void language plpgsql security definer set search_path = public as $$
begin
  insert into public.audit_log (actor_id, actor_name, action, target_id, target_name, details)
  values (auth.uid(), coalesce((select full_name from public.profiles where id = auth.uid()), ''), p_action, p_target, coalesce(p_target_name,''), coalesce(p_details,'{}'::jsonb));
end $$;
revoke all on function public.audit(text, uuid, text, jsonb) from public, anon, authenticated;

-- Record every change to anyone's access, however it was made.
create or replace function public.audit_profile_change()
returns trigger language plpgsql security definer set search_path = public as $$
declare changes jsonb := '{}'::jsonb;
begin
  if new.role is distinct from old.role then changes := changes || jsonb_build_object('role', jsonb_build_array(old.role, new.role)); end if;
  if new.stores is distinct from old.stores then changes := changes || jsonb_build_object('stores', jsonb_build_array(old.stores, new.stores)); end if;
  if new.status is distinct from old.status then changes := changes || jsonb_build_object('status', jsonb_build_array(old.status, new.status)); end if;
  if new.perm_grants is distinct from old.perm_grants then changes := changes || jsonb_build_object('allowed', jsonb_build_array(old.perm_grants, new.perm_grants)); end if;
  if new.perm_denies is distinct from old.perm_denies then changes := changes || jsonb_build_object('blocked', jsonb_build_array(old.perm_denies, new.perm_denies)); end if;
  if changes <> '{}'::jsonb then
    perform public.audit('access changed', new.id, new.full_name, changes);
  end if;
  return new;
end $$;
drop trigger if exists audit_profile_change on public.profiles;
create trigger audit_profile_change after update on public.profiles
  for each row execute function public.audit_profile_change();

create or replace function public.audit_delete()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  perform public.audit(tg_table_name || ' deleted', null, '', to_jsonb(old));
  return old;
end $$;
drop trigger if exists audit_prep_delete on public.prep_entries;
create trigger audit_prep_delete after delete on public.prep_entries for each row execute function public.audit_delete();
drop trigger if exists audit_announcement_delete on public.announcements;
create trigger audit_announcement_delete after delete on public.announcements for each row execute function public.audit_delete();

-- ============ Changing someone's access (the only way in) ============
-- Rules: nobody changes their own access; only an Owner can make or change Owners and GMs;
-- a GM manages everyone else; changes are logged automatically.
create or replace function public.update_person(
  target uuid, new_role text, new_stores text[], new_status text, new_grants text[], new_denies text[])
returns void language plpgsql security definer set search_path = public as $$
declare me public.profiles; t public.profiles;
begin
  select * into me from public.profiles where id = auth.uid() and status = 'active';
  select * into t from public.profiles where id = target;
  if me.id is null or t.id is null then raise exception 'not allowed'; end if;
  if target = me.id then raise exception 'You can''t change your own access.'; end if;
  if not public.has_perm('people.manage') then raise exception 'not allowed'; end if;

  -- Role, stores and custom permissions need roles.assign; status alone needs people.manage.
  if (new_role is distinct from t.role or new_stores is distinct from t.stores
      or new_grants is distinct from t.perm_grants or new_denies is distinct from t.perm_denies)
     and not public.has_perm('roles.assign') then
    raise exception 'not allowed';
  end if;

  -- Only an Owner can touch an Owner or GM, or hand out those roles.
  if me.role <> 'owner' and (t.role in ('owner','gm') or new_role in ('owner','gm')) then
    raise exception 'Only an Owner can change Owner or General Manager accounts.';
  end if;

  -- Nobody can give out a permission they don't have themselves.
  if exists (select 1 from unnest(coalesce(new_grants,'{}')) g where not public.has_perm(g)) then
    raise exception 'You can''t grant a permission you don''t have.';
  end if;

  update public.profiles set
    role = coalesce(new_role, role),
    stores = coalesce(new_stores, stores),
    status = coalesce(new_status, status),
    perm_grants = coalesce(new_grants, perm_grants),
    perm_denies = coalesce(new_denies, perm_denies),
    updated_at = now(), updated_by = auth.uid()
  where id = target;
end $$;
revoke all on function public.update_person(uuid, text, text[], text, text[], text[]) from public, anon;
grant execute on function public.update_person(uuid, text, text[], text, text[], text[]) to authenticated;

-- The old approve_crew shortcut is retired; approval goes through update_person.
drop function if exists public.approve_crew(uuid);

-- ============ Who can read what ============
-- People: yourself; staff at your stores with people.view; everyone with people.manage.
drop policy if exists "read own or manager" on public.profiles;
drop policy if exists "read people" on public.profiles;
create policy "read people" on public.profiles for select to authenticated
  using (
    id = auth.uid()
    or public.has_perm('people.manage')
    or (public.has_perm('people.view') and stores && public.my_stores())
  );
-- No direct edits to profiles at all: changes go through update_person().
drop policy if exists "managers update" on public.profiles;
revoke update on public.profiles from authenticated;

drop policy if exists "read catalog" on public.permissions;
create policy "read catalog" on public.permissions for select to authenticated using (true);
drop policy if exists "read role defaults" on public.role_permissions;
create policy "read role defaults" on public.role_permissions for select to authenticated using (true);

drop policy if exists "owners read audit" on public.audit_log;
create policy "owners read audit" on public.audit_log for select to authenticated using (public.has_perm('audit.view'));

-- Prep
drop policy if exists "approved read" on public.prep_entries;
create policy "approved read" on public.prep_entries for select to authenticated
  using (public.has_perm('prep.view') and public.can_store(store)
         and (public.has_perm('prep.view_history') or business_date >= public.store_today() - 1));
drop policy if exists "approved insert" on public.prep_entries;
create policy "approved insert" on public.prep_entries for insert to authenticated
  with check (public.has_perm('prep.record') and public.can_store(store));
drop policy if exists "managers delete" on public.prep_entries;
create policy "managers delete" on public.prep_entries for delete to authenticated
  using (public.has_perm('prep.delete') and public.can_store(store));

-- Photos: folder is <store>/<business date>/<entry id>/
drop policy if exists "approved upload prep photos" on storage.objects;
create policy "approved upload prep photos" on storage.objects for insert to authenticated
  with check (bucket_id = 'prep-photos' and public.has_perm('prep.record') and public.can_store_slug((storage.foldername(name))[1]));
drop policy if exists "approved view prep photos" on storage.objects;
create policy "approved view prep photos" on storage.objects for select to authenticated
  using (bucket_id = 'prep-photos' and public.has_perm('prep.view') and public.can_store_slug((storage.foldername(name))[1])
         and (public.has_perm('prep.view_history') or (storage.foldername(name))[2] >= (public.store_today() - 1)::text));
drop policy if exists "managers delete prep photos" on storage.objects;
create policy "managers delete prep photos" on storage.objects for delete to authenticated
  using (bucket_id = 'prep-photos' and public.has_perm('prep.delete'));

-- Announcements: company-wide (no store) or for a store you're assigned to.
drop policy if exists "read announcements" on public.announcements;
create policy "read announcements" on public.announcements for select to authenticated
  using (public.has_perm('announcements.read') and (store is null or public.can_store(store)));
drop policy if exists "post announcements" on public.announcements;
create policy "post announcements" on public.announcements for insert to authenticated
  with check (public.has_perm('announcements.post') and (store is null and public.is_admin() or public.can_store(store)));
drop policy if exists "delete announcements" on public.announcements;
create policy "delete announcements" on public.announcements for delete to authenticated
  using (public.has_perm('announcements.post') and (public.is_admin() or author_id = auth.uid()));

-- Messages: your own conversation, or everyone's with messages.read_all.
create or replace function public.stamp_message()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  new.sender_id := auth.uid();
  new.sender_name := public.my_name();
  new.from_manager := public.has_perm('messages.read_all');
  new.created_at := now();
  return new;
end $$;
drop policy if exists "read messages" on public.messages;
create policy "read messages" on public.messages for select to authenticated
  using (public.has_perm('messages.read_all') or (person_id = auth.uid() and public.has_perm('messages.send')));
drop policy if exists "send messages" on public.messages;
create policy "send messages" on public.messages for insert to authenticated
  with check (public.has_perm('messages.read_all') or (person_id = auth.uid() and public.has_perm('messages.send')));

-- ============ Grants ============
grant select on public.permissions, public.role_permissions, public.audit_log to authenticated;
revoke all on public.audit_log, public.permissions, public.role_permissions from anon;
grant select on public.profiles to authenticated;
grant execute on function public.has_perm(text) to authenticated;
grant execute on function public.my_permissions() to authenticated;
grant execute on function public.my_stores() to authenticated;
grant execute on function public.can_store(text) to authenticated;
grant execute on function public.can_store_slug(text) to authenticated;
grant execute on function public.is_admin() to authenticated;
grant execute on function public.me_row() to authenticated;
