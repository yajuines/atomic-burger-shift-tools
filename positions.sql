-- Atomic Burger Team: position tags on each person (FOH, BOH, Cross-trained).
-- These describe where someone works; they don't change what anyone can see or do in the app.
-- Run in Supabase SQL Editor after rbac.sql. Safe to run more than once.

alter table public.profiles add column if not exists positions text[] not null default '{}';
alter table public.profiles drop constraint if exists profiles_positions_ok;
alter table public.profiles add constraint profiles_positions_ok
  check (positions <@ array['FOH','BOH','Cross-trained']::text[]);

-- Managers with "Manage people" set tags for staff at their stores. Only an Owner changes an Owner or GM.
create or replace function public.set_positions(target uuid, new_positions text[])
returns void language plpgsql security definer set search_path = public as $$
declare me public.profiles; t public.profiles; clean text[];
begin
  select * into me from public.profiles where id = auth.uid() and status = 'active';
  select * into t from public.profiles where id = target;
  if me.id is null or t.id is null or not public.has_perm('people.manage') then raise exception 'not allowed'; end if;
  if me.role <> 'owner' and t.role in ('owner','gm') and t.id <> me.id then
    raise exception 'Only an Owner can change Owner or General Manager accounts.';
  end if;
  if not (public.is_admin() or t.id = me.id
          or exists (select 1 from unnest(coalesce(t.stores, '{}')) s where public.can_store(s))
          or (coalesce(cardinality(t.stores), 0) = 0 and public.can_store(t.home_store))) then
    raise exception 'not allowed';
  end if;
  clean := array(select distinct x from unnest(coalesce(new_positions, '{}')) x where x in ('FOH','BOH','Cross-trained') order by 1);
  if clean is not distinct from t.positions then return; end if;
  update public.profiles set positions = clean, updated_at = now(), updated_by = auth.uid() where id = target;
  perform public.audit('positions changed', target, coalesce(t.full_name, ''),
    jsonb_build_object('from', t.positions, 'to', clean));
end $$;
revoke all on function public.set_positions(uuid, text[]) from public, anon;
grant execute on function public.set_positions(uuid, text[]) to authenticated;
