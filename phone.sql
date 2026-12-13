-- Atomic Burger Team: staff phone numbers.
-- Run AFTER schema.sql, roles.sql and rbac.sql. Safe to run again.
--
-- Everyone adds their number at sign-up (or once, the next time they open the app).
-- Shift Managers and Lead Managers can see the staff list, with phone numbers, for
-- their own stores; Owners and GMs see everyone. Crew can't see anyone else's number.

alter table public.profiles add column if not exists phone text check (phone ~ '^\(\d{3}\) \d{3}-\d{4}$');

-- Shift Managers get the staff list for their stores (Lead Managers already have it).
insert into public.role_permissions (role, perm) values ('shift_manager', 'people.view')
on conflict do nothing;

-- Turns "225.555.1234", "+1 225 555 1234" etc. into "(225) 555-1234"; null if it isn't a US number.
create or replace function public.format_phone(p text)
returns text language sql immutable as $$
  select case when d ~ '^1?\d{10}$' then
    '(' || substr(right(d, 10), 1, 3) || ') ' || substr(right(d, 10), 4, 3) || '-' || substr(right(d, 10), 7, 4) end
  from (select regexp_replace(coalesce(p, ''), '\D', '', 'g') as d) x;
$$;

-- Sign-up now also saves the phone number they type.
create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into public.profiles (id, full_name, email, home_store, phone)
  values (
    new.id,
    left(coalesce(new.raw_user_meta_data->>'full_name', ''), 80),
    new.email,
    case when new.raw_user_meta_data->>'home_store' in ('Baton Rouge','Prairieville','Veterans')
         then new.raw_user_meta_data->>'home_store' end,
    public.format_phone(new.raw_user_meta_data->>'phone')
  )
  on conflict (id) do nothing;
  return new;
end $$;

-- Anyone can set or change their own number.
create or replace function public.set_my_phone(p_phone text)
returns text language plpgsql security definer set search_path = public as $$
declare f text := public.format_phone(p_phone);
begin
  if auth.uid() is null then raise exception 'not allowed'; end if;
  if f is null then raise exception 'Enter a 10-digit phone number'; end if;
  update public.profiles set phone = f where id = auth.uid();
  return f;
end $$;
revoke execute on function public.set_my_phone(text) from public, anon;
grant execute on function public.set_my_phone(text) to authenticated;
