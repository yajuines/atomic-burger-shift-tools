-- Atomic Burger Team: invite people by email.
-- Run AFTER schema.sql, roles.sql, rbac.sql and phone.sql. Safe to run again.
--
-- A manager who can approve staff (people.manage) invites an email address with a role and stores.
-- When someone signs up with that exact email within 30 days, they get that role and those stores,
-- and are approved straight away (if the invite says so). Only roles below your own can be invited;
-- only an Owner can invite a General Manager.

create table if not exists public.invites (
  id uuid primary key,
  email text not null check (email = lower(btrim(email)) and email like '%_@_%.__%'),
  role text not null check (role in ('gm','lead_manager','shift_manager','crew','commissary')),
  stores text[] not null default '{}' check (stores <@ array['Baton Rouge','Prairieville','Veterans']),
  auto_approve boolean not null default true,
  invited_by uuid not null,
  invited_name text not null default '',
  created_at timestamptz not null default now(),
  used_at timestamptz,
  used_by uuid,
  canceled boolean not null default false
);
create index if not exists invites_email on public.invites (email) where used_at is null and not canceled;
alter table public.invites enable row level security;
revoke all on public.invites from anon, authenticated;

create or replace function public.invite_rank(r text)
returns int language sql immutable as $$
  select case r when 'owner' then 5 when 'gm' then 4 when 'lead_manager' then 3 when 'shift_manager' then 2 else 1 end;
$$;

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

create or replace function public.list_invites()
returns table (id uuid, email text, role text, stores text[], auto_approve boolean, invited_name text, created_at timestamptz,
               used_at timestamptz, expired boolean)
language sql stable security definer set search_path = public as $$
  select i.id, i.email, i.role, i.stores, i.auto_approve, i.invited_name, i.created_at, i.used_at, (i.created_at < now() - interval '30 days')
  from public.invites i
  where public.has_perm('people.manage') and not i.canceled
    and (i.invited_by = auth.uid() or public.is_admin() or i.stores && public.my_stores())
    and (i.used_at is null or i.used_at > now() - interval '14 days')
  order by i.used_at is not null, i.created_at desc;
$$;

create or replace function public.cancel_invite(p_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare i public.invites;
begin
  select * into i from public.invites where id = p_id;
  if i.id is null or not public.has_perm('people.manage')
     or not (i.invited_by = auth.uid() or public.is_admin() or i.stores && public.my_stores()) then raise exception 'not allowed'; end if;
  update public.invites set canceled = true where id = p_id and used_at is null;
  perform public.audit('invite canceled', null, i.email, '{}'::jsonb);
end $$;

-- When a new account is created, apply a matching invite.
create or replace function public.apply_invite()
returns trigger language plpgsql security definer set search_path = public as $$
declare i public.invites; code text;
begin
  -- Email confirmation is off, so the email alone isn't proof. The sign-up must also carry the
  -- invite code from the link (an unguessable id), which the app saves in the account's metadata.
  select raw_user_meta_data->>'invite' into code from auth.users where id = new.id;
  if code is null or code !~ '^[0-9a-fA-F-]{36}$' then return new; end if;
  select * into i from public.invites
  where id = code::uuid
    and email = lower(btrim(coalesce(new.email, ''))) and used_at is null and not canceled
    and created_at > now() - interval '30 days'
  order by created_at desc limit 1;
  if i.id is null then return new; end if;
  new.role := i.role;
  new.stores := i.stores;
  if i.role <> 'gm' and (new.home_store is null or not (new.home_store = any (i.stores))) then new.home_store := i.stores[1]; end if;
  if i.auto_approve then new.status := 'active'; end if;
  update public.invites set used_at = now(), used_by = new.id where id = i.id;
  return new;
end $$;
drop trigger if exists apply_invite on public.profiles;
create trigger apply_invite before insert on public.profiles for each row execute function public.apply_invite();

revoke execute on function public.apply_invite() from public, anon, authenticated;
revoke execute on function public.create_invite(uuid,text,text,text[],boolean) from public, anon;
revoke execute on function public.list_invites() from public, anon;
revoke execute on function public.cancel_invite(uuid) from public, anon;
grant execute on function public.create_invite(uuid,text,text,text[],boolean) to authenticated;
grant execute on function public.list_invites() to authenticated;
grant execute on function public.cancel_invite(uuid) to authenticated;
