-- Atomic Burger shift tools: database setup for Supabase.
-- Paste this whole file into Supabase > SQL Editor > New query, then Run.
-- Safe to run more than once.

-- ---------- People ----------
create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  full_name text not null default '',
  email text,
  home_store text check (home_store in ('Baton Rouge','Prairieville','Veterans')),
  role text not null default 'crew' check (role in ('crew','manager')),
  approved boolean not null default false,
  created_at timestamptz not null default now()
);
alter table public.profiles enable row level security;

-- New sign-ups get a profile that is NOT approved yet.
create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into public.profiles (id, full_name, email, home_store)
  values (
    new.id,
    left(coalesce(new.raw_user_meta_data->>'full_name', ''), 80),
    new.email,
    case when new.raw_user_meta_data->>'home_store' in ('Baton Rouge','Prairieville','Veterans')
         then new.raw_user_meta_data->>'home_store' end
  )
  on conflict (id) do nothing;
  return new;
end $$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function public.handle_new_user();

create or replace function public.is_approved()
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.profiles where id = auth.uid() and approved);
$$;

create or replace function public.is_manager()
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.profiles where id = auth.uid() and approved and role = 'manager');
$$;

-- Everyone can read their own profile; managers can read everyone's.
drop policy if exists "read own or manager" on public.profiles;
create policy "read own or manager" on public.profiles for select to authenticated
  using (id = auth.uid() or public.is_manager());

-- Only managers can approve people or change roles. Crew can't edit profiles.
drop policy if exists "managers update" on public.profiles;
create policy "managers update" on public.profiles for update to authenticated
  using (public.is_manager()) with check (public.is_manager());

-- ---------- Prep entries ----------
create table if not exists public.prep_entries (
  id uuid primary key,                       -- made by the phone, so a double tap can't save twice
  store text not null check (store in ('Baton Rouge','Prairieville','Veterans')),
  business_date date not null,
  shift text not null check (shift in ('AM','PM')),
  submitted_by uuid not null default auth.uid() references auth.users(id),
  submitted_name text not null default '',
  created_at timestamptz not null default now(),
  ab_sauce_bottles integer not null check (ab_sauce_bottles >= 0),
  am_lettuce jsonb,
  pm_checks jsonb,
  shake jsonb not null default '{}'::jsonb,
  flags text[] not null default '{}',
  needs_action boolean not null default false,
  notes text not null default '',
  photo_paths text[] not null default '{}'
);
create index if not exists prep_entries_store_date on public.prep_entries (store, business_date);
alter table public.prep_entries enable row level security;

-- The server fills in who submitted and when; the phone can't fake it.
create or replace function public.stamp_prep_entry()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  new.submitted_by := auth.uid();
  new.submitted_name := coalesce((select full_name from public.profiles where id = auth.uid()), '');
  new.created_at := now();
  return new;
end $$;
drop trigger if exists stamp_prep_entry on public.prep_entries;
create trigger stamp_prep_entry before insert on public.prep_entries
  for each row execute function public.stamp_prep_entry();

drop policy if exists "approved read" on public.prep_entries;
create policy "approved read" on public.prep_entries for select to authenticated
  using (public.is_approved());

drop policy if exists "approved insert" on public.prep_entries;
create policy "approved insert" on public.prep_entries for insert to authenticated
  with check (public.is_approved());

drop policy if exists "managers delete" on public.prep_entries;
create policy "managers delete" on public.prep_entries for delete to authenticated
  using (public.is_manager());
-- No update policy: a saved entry can't be edited after the fact.

-- ---------- Photos (private bucket) ----------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('prep-photos', 'prep-photos', false, 10485760, array['image/jpeg','image/png','image/webp','image/heic','image/heif'])
on conflict (id) do nothing;

drop policy if exists "approved upload prep photos" on storage.objects;
create policy "approved upload prep photos" on storage.objects for insert to authenticated
  with check (bucket_id = 'prep-photos' and public.is_approved());

drop policy if exists "approved view prep photos" on storage.objects;
create policy "approved view prep photos" on storage.objects for select to authenticated
  using (bucket_id = 'prep-photos' and public.is_approved());

drop policy if exists "managers delete prep photos" on storage.objects;
create policy "managers delete prep photos" on storage.objects for delete to authenticated
  using (bucket_id = 'prep-photos' and public.is_manager());

-- ---------- Let signed-in users reach these tables (rules above still decide what they see) ----------
grant usage on schema public to authenticated;
grant select, update on public.profiles to authenticated;
grant select, insert, delete on public.prep_entries to authenticated;
grant execute on function public.is_approved() to authenticated;
grant execute on function public.is_manager() to authenticated;
revoke all on public.profiles from anon;
revoke all on public.prep_entries from anon;

-- ---------- Make yourself the first manager ----------
-- After you create your own account on the site, run ONLY this line with your email:
-- update public.profiles set role = 'manager', approved = true where email = 'you@example.com';
