-- Atomic Burger Team: store calendar. Everyone sees their stores' events and company-wide events.
-- Only Owners and General Managers add, change or delete events.
-- Run in Supabase SQL Editor after rbac.sql. Safe to run more than once.

create table if not exists public.store_events (
  id uuid primary key,
  store text check (store in ('Baton Rouge','Prairieville','Veterans')),   -- null = whole company
  title text not null check (length(btrim(title)) between 1 and 120),
  details text not null default '' check (length(details) <= 1000),
  event_date date not null,
  end_date date,
  start_time time,
  end_time time,
  created_by uuid default auth.uid(),
  created_name text not null default '',
  created_at timestamptz not null default now(),
  check (end_date is null or end_date >= event_date)
);
create index if not exists store_events_date on public.store_events (event_date);
alter table public.store_events enable row level security;

drop policy if exists "see events" on public.store_events;
create policy "see events" on public.store_events for select to authenticated
  using (public.is_approved() and (store is null or public.can_store(store)));
drop policy if exists "admins add events" on public.store_events;
create policy "admins add events" on public.store_events for insert to authenticated with check (public.is_admin());
drop policy if exists "admins change events" on public.store_events;
create policy "admins change events" on public.store_events for update to authenticated using (public.is_admin()) with check (public.is_admin());
drop policy if exists "admins delete events" on public.store_events;
create policy "admins delete events" on public.store_events for delete to authenticated using (public.is_admin());

create or replace function public.stamp_store_event()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  new.created_by := auth.uid();
  new.created_name := coalesce((select full_name from public.profiles where id = auth.uid()), '');
  return new;
end $$;
drop trigger if exists stamp_store_event on public.store_events;
create trigger stamp_store_event before insert on public.store_events for each row execute function public.stamp_store_event();

grant select, insert, update, delete on public.store_events to authenticated;
