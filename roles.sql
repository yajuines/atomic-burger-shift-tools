-- Atomic Burger: roles update (crew, assistant manager, manager), scoped by store.
-- Run once in Supabase > SQL Editor after schema.sql. Safe to run more than once.

-- Allow the new role.
alter table public.profiles drop constraint if exists profiles_role_check;
alter table public.profiles add constraint profiles_role_check check (role in ('crew','assistant','manager'));

create or replace function public.my_role()
returns text language sql stable security definer set search_path = public as $$
  select role from public.profiles where id = auth.uid() and approved;
$$;

create or replace function public.my_store()
returns text language sql stable security definer set search_path = public as $$
  select home_store from public.profiles where id = auth.uid() and approved;
$$;

-- Business date in store local time (before 4 AM counts as the previous day).
create or replace function public.store_today()
returns date language sql stable as $$
  select ((now() at time zone 'America/Chicago') - interval '4 hours')::date;
$$;

create or replace function public.store_slug(s text)
returns text language sql immutable as $$
  select case s when 'Baton Rouge' then 'baton-rouge' when 'Prairieville' then 'prairieville' end;
$$;

-- ---------- People ----------
-- Managers see everyone; assistants see their own store; everyone sees themselves.
drop policy if exists "read own or manager" on public.profiles;
drop policy if exists "read people" on public.profiles;
create policy "read people" on public.profiles for select to authenticated
  using (
    id = auth.uid()
    or public.is_manager()
    or (public.my_role() = 'assistant' and home_store = public.my_store())
  );
-- "managers update" from schema.sql stays: only managers change roles, stores or access.

-- Assistants can approve new crew at their own store, and nothing else.
create or replace function public.approve_crew(target uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if public.is_manager() then
    update public.profiles set approved = true where id = target;
    return;
  end if;
  if public.my_role() is distinct from 'assistant' then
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
    or (public.my_role() = 'assistant' and store = public.my_store())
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
      or (public.my_role() = 'assistant' and (storage.foldername(name))[1] = public.store_slug(public.my_store()))
      or (public.my_role() = 'crew' and (storage.foldername(name))[1] = public.store_slug(public.my_store())
          and (storage.foldername(name))[2] >= (public.store_today() - 1)::text)
    )
  );

grant execute on function public.my_role() to authenticated;
grant execute on function public.my_store() to authenticated;
grant execute on function public.store_today() to authenticated;
grant execute on function public.store_slug(text) to authenticated;
