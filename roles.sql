-- Atomic Burger: roles (crew, team leader, manager), announcements and messages.
-- Run in Supabase > SQL Editor after schema.sql. Safe to run more than once.

-- ---------- Roles ----------
alter table public.profiles drop constraint if exists profiles_role_check;
update public.profiles set role = 'lead' where role = 'assistant';
alter table public.profiles add constraint profiles_role_check check (role in ('crew','lead','manager'));

create or replace function public.my_role()
returns text language sql stable security definer set search_path = public as $$
  select role from public.profiles where id = auth.uid() and approved;
$$;

create or replace function public.my_store()
returns text language sql stable security definer set search_path = public as $$
  select home_store from public.profiles where id = auth.uid() and approved;
$$;

create or replace function public.my_name()
returns text language sql stable security definer set search_path = public as $$
  select coalesce(full_name, '') from public.profiles where id = auth.uid();
$$;

-- Business date in store local time (before 4 AM counts as the previous day).
create or replace function public.store_today()
returns date language sql stable as $$
  select ((now() at time zone 'America/Chicago') - interval '4 hours')::date;
$$;

create or replace function public.store_slug(s text)
returns text language sql immutable as $$
  select case s when 'Baton Rouge' then 'baton-rouge' when 'Prairieville' then 'prairieville' when 'Veterans' then 'veterans' end;
$$;

-- ---------- People ----------
drop policy if exists "read own or manager" on public.profiles;
drop policy if exists "read people" on public.profiles;
create policy "read people" on public.profiles for select to authenticated
  using (
    id = auth.uid()
    or public.is_manager()
    or (public.my_role() = 'lead' and home_store = public.my_store())
  );
-- "managers update" from schema.sql stays: only managers change roles, stores or access.

-- Team leaders can approve new crew at their own store, and nothing else.
create or replace function public.approve_crew(target uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if public.is_manager() then
    update public.profiles set approved = true where id = target;
    return;
  end if;
  if public.my_role() is distinct from 'lead' then
    raise exception 'not allowed';
  end if;
  update public.profiles set approved = true
   where id = target and role = 'crew' and not approved and home_store = public.my_store();
  if not found then raise exception 'not allowed'; end if;
end $$;
revoke all on function public.approve_crew(uuid) from public, anon;
grant execute on function public.approve_crew(uuid) to authenticated;

-- ---------- Prep entries ----------
drop policy if exists "approved read" on public.prep_entries;
create policy "approved read" on public.prep_entries for select to authenticated
  using (
    public.is_manager()
    or (public.my_role() = 'lead' and store = public.my_store())
    or (public.my_role() = 'crew' and store = public.my_store() and business_date >= public.store_today() - 1)
  );

drop policy if exists "approved insert" on public.prep_entries;
create policy "approved insert" on public.prep_entries for insert to authenticated
  with check (public.is_manager() or (public.is_approved() and store = public.my_store()));

-- ---------- Photos: folder is <store>/<business date>/<entry id>/ ----------
drop policy if exists "approved upload prep photos" on storage.objects;
create policy "approved upload prep photos" on storage.objects for insert to authenticated
  with check (
    bucket_id = 'prep-photos' and (
      public.is_manager()
      or (public.is_approved() and (storage.foldername(name))[1] = public.store_slug(public.my_store()))
    )
  );

drop policy if exists "approved view prep photos" on storage.objects;
create policy "approved view prep photos" on storage.objects for select to authenticated
  using (
    bucket_id = 'prep-photos' and (
      public.is_manager()
      or (public.my_role() = 'lead' and (storage.foldername(name))[1] = public.store_slug(public.my_store()))
      or (public.my_role() = 'crew' and (storage.foldername(name))[1] = public.store_slug(public.my_store())
          and (storage.foldername(name))[2] >= (public.store_today() - 1)::text)
    )
  );

-- ---------- Announcements ----------
create table if not exists public.announcements (
  id uuid primary key default gen_random_uuid(),
  store text check (store in ('Baton Rouge','Prairieville','Veterans')),  -- empty = both stores
  title text not null check (length(title) between 1 and 120),
  body text not null default '' check (length(body) <= 4000),
  author_id uuid not null default auth.uid() references auth.users(id),
  author_name text not null default '',
  created_at timestamptz not null default now()
);
create index if not exists announcements_created on public.announcements (created_at desc);
alter table public.announcements enable row level security;

create or replace function public.stamp_author()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  new.author_id := auth.uid();
  new.author_name := public.my_name();
  new.created_at := now();
  return new;
end $$;
drop trigger if exists stamp_announcement on public.announcements;
create trigger stamp_announcement before insert on public.announcements
  for each row execute function public.stamp_author();

drop policy if exists "read announcements" on public.announcements;
create policy "read announcements" on public.announcements for select to authenticated
  using (public.is_manager() or (public.is_approved() and (store is null or store = public.my_store())));

drop policy if exists "post announcements" on public.announcements;
create policy "post announcements" on public.announcements for insert to authenticated
  with check (public.is_manager() or (public.my_role() = 'lead' and store = public.my_store()));

drop policy if exists "delete announcements" on public.announcements;
create policy "delete announcements" on public.announcements for delete to authenticated
  using (public.is_manager() or (public.my_role() = 'lead' and author_id = auth.uid()));

-- ---------- Messages: one private conversation per person, shared with all managers ----------
create table if not exists public.messages (
  id uuid primary key,                       -- made by the phone, so a double tap can't send twice
  person_id uuid not null references public.profiles(id) on delete cascade,  -- whose conversation
  sender_id uuid not null default auth.uid() references auth.users(id),
  sender_name text not null default '',
  from_manager boolean not null default false,
  body text not null check (length(body) between 1 and 2000),
  created_at timestamptz not null default now()
);
create index if not exists messages_person_created on public.messages (person_id, created_at);
alter table public.messages enable row level security;

create or replace function public.stamp_message()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  new.sender_id := auth.uid();
  new.sender_name := public.my_name();
  new.from_manager := public.is_manager();
  new.created_at := now();
  return new;
end $$;
drop trigger if exists stamp_message on public.messages;
create trigger stamp_message before insert on public.messages
  for each row execute function public.stamp_message();

drop policy if exists "read messages" on public.messages;
create policy "read messages" on public.messages for select to authenticated
  using (public.is_manager() or (person_id = auth.uid() and public.is_approved()));

drop policy if exists "send messages" on public.messages;
create policy "send messages" on public.messages for insert to authenticated
  with check (public.is_manager() or (person_id = auth.uid() and public.is_approved()));
-- No update or delete: messages stay as sent.

-- ---------- Access for signed-in users (the rules above still decide what they see) ----------
grant select, insert, delete on public.announcements to authenticated;
grant select, insert on public.messages to authenticated;
revoke all on public.announcements from anon;
revoke all on public.messages from anon;
grant execute on function public.my_role() to authenticated;
grant execute on function public.my_store() to authenticated;
grant execute on function public.my_name() to authenticated;
grant execute on function public.store_today() to authenticated;
grant execute on function public.store_slug(text) to authenticated;

-- Live updates for new messages and announcements.
do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and tablename = 'messages') then
      alter publication supabase_realtime add table public.messages;
    end if;
    if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and tablename = 'announcements') then
      alter publication supabase_realtime add table public.announcements;
    end if;
  end if;
end $$;
