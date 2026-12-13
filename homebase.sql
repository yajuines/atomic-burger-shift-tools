-- Atomic Burger Team: upcoming shifts from Homebase.
-- Run AFTER notify.sql (it uses the same sender function). Safe to run again.
--
-- Everyone sees their own upcoming shifts. Shift Managers and up also see the
-- schedule for their own stores. Nobody can change shifts here: Homebase stays
-- the place you build the schedule. The Homebase API key lives in Supabase's
-- secrets (HOMEBASE_API_KEY), never in this file or the website.

insert into public.permissions (perm, label, sort) values
  ('schedule.view', 'See the store schedule for their stores', 38)
on conflict (perm) do update set label = excluded.label, sort = excluded.sort;
insert into public.role_permissions (role, perm) values
  ('owner','schedule.view'), ('gm','schedule.view'),
  ('lead_manager','schedule.view'), ('shift_manager','schedule.view')
on conflict do nothing;

-- Which Homebase location is which store. Server-only.
create table if not exists public.homebase_locations (
  store text primary key check (store in ('Baton Rouge','Prairieville','Veterans')),
  location_uuid uuid not null
);
alter table public.homebase_locations enable row level security;
revoke all on public.homebase_locations from anon, authenticated;
insert into public.homebase_locations (store, location_uuid) values
  ('Baton Rouge',  '7991f1b0-8527-4ca3-ad44-4f88295e51fa'),
  ('Prairieville', '0044c6d4-33fc-4d11-97e3-07a5d768460c')
on conflict (store) do update set location_uuid = excluded.location_uuid;

-- Copied from Homebase by the sync. Only the sync writes here.
create table if not exists public.shifts (
  id bigint primary key,                    -- Homebase's shift id
  store text not null check (store in ('Baton Rouge','Prairieville','Veterans')),
  hb_user_id bigint,
  user_id uuid references public.profiles(id) on delete set null,  -- matched by email
  employee_name text not null default '',
  role text not null default '',
  start_at timestamptz not null,
  end_at timestamptz not null,
  is_open boolean not null default false,   -- an open shift nobody has picked up yet
  synced_at timestamptz not null default now()
);
create index if not exists shifts_user_start on public.shifts (user_id, start_at);
create index if not exists shifts_store_start on public.shifts (store, start_at);
alter table public.shifts enable row level security;
revoke all on public.shifts from anon, authenticated;
grant select on public.shifts to authenticated;
drop policy if exists shifts_read on public.shifts;
create policy shifts_read on public.shifts for select to authenticated using (
  exists (select 1 from public.profiles p where p.id = auth.uid() and p.status = 'active')
  and (user_id = auth.uid() or (public.has_perm('schedule.view') and public.can_store(store)))
);

-- Ask the sender to pull fresh shifts. Quietly skips if it ran in the last 5 minutes.
create or replace function public.homebase_kick(p_force boolean default false)
returns void language plpgsql security definer set search_path = public as $$
declare secret text; last timestamptz;
begin
  select value::timestamptz into last from public.push_config where key = 'homebase_requested';
  if not p_force and last is not null and last > now() - interval '5 minutes' then return; end if;
  insert into public.push_config (key, value) values ('homebase_requested', now()::text)
    on conflict (key) do update set value = excluded.value;
  select value into secret from public.push_config where key = 'webhook_secret';
  perform net.http_post(
    url := 'https://vadwezqdvynnulfiwwti.supabase.co/functions/v1/clever-handler',
    body := jsonb_build_object('action', 'homebase_sync'),
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-notify-secret', secret,
                                  'apikey', 'sb_publishable_z8s_k41PJ0qITMbO7u1WdQ_-oh69TkP'),
    timeout_milliseconds := 60000
  );
end $$;
revoke execute on function public.homebase_kick(boolean) from public, anon, authenticated;

-- The site's "Refresh" button and app open call this.
create or replace function public.request_shift_sync()
returns void language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or not exists (select 1 from public.profiles where id = auth.uid() and status = 'active') then
    raise exception 'not allowed';
  end if;
  perform public.homebase_kick(false);
end $$;
revoke execute on function public.request_shift_sync() from public, anon;
grant execute on function public.request_shift_sync() to authenticated;

-- When the schedule was last copied, and the last problem (managers only see the problem).
create or replace function public.shift_sync_status()
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'synced_at', (select value from public.push_config where key = 'homebase_synced'),
    'error', case when public.has_perm('schedule.view')
                  then (select value from public.push_config where key = 'homebase_error') end)
  where exists (select 1 from public.profiles where id = auth.uid() and status = 'active');
$$;
revoke execute on function public.shift_sync_status() from public, anon;
grant execute on function public.shift_sync_status() to authenticated;

-- Pull from Homebase every 30 minutes. If scheduled jobs aren't available,
-- the app still refreshes whenever someone opens it.
do $$
begin
  create extension if not exists pg_cron;
  perform cron.unschedule(jobid) from cron.job where jobname = 'homebase-sync';
  perform cron.schedule('homebase-sync', '*/30 * * * *', 'select public.homebase_kick(true)');
exception when others then
  raise notice 'Scheduled sync not set up (%). The app will refresh on open instead.', sqlerrm;
end $$;

-- Pull once now.
select public.homebase_kick(true);

-- The sender function signs in as the server (service_role). Newer Supabase
-- projects don't give it access to new tables automatically, so grant it here.
grant usage on schema public to service_role;
grant all on all tables in schema public to service_role;
grant all on all sequences in schema public to service_role;
alter default privileges in schema public grant all on tables to service_role;
alter default privileges in schema public grant all on sequences to service_role;
