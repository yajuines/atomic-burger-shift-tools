-- Atomic Burger Team: work orders.
-- Run AFTER reports.sql (notify.sql is optional). Safe to run again.
--
-- Shift Managers and up submit and track work orders for their stores.
-- The Owner and General Managers manage requests for both stores: they change the
-- status and post updates the store's managers can see. Crew never see work orders.

insert into public.permissions (perm, label, sort) values
  ('workorders.submit', 'Submit and track work orders for their stores', 37),
  ('workorders.manage', 'Manage work orders: change status and post updates', 38)
on conflict (perm) do update set label = excluded.label, sort = excluded.sort;
insert into public.role_permissions (role, perm) values
  ('owner','workorders.submit'), ('owner','workorders.manage'),
  ('gm','workorders.submit'), ('gm','workorders.manage'),
  ('lead_manager','workorders.submit'), ('shift_manager','workorders.submit')
on conflict do nothing;

create table if not exists public.work_orders (
  id uuid primary key,                           -- made by the phone, so a double tap can't save twice
  number bigint generated always as identity unique,  -- the work order number people see
  store text not null check (store in ('Baton Rouge','Prairieville','Veterans')),
  created_by uuid not null default auth.uid(),
  created_name text not null default '',
  created_at timestamptz not null default now(),
  category text not null check (category in ('Maintenance & Equipment','Supplies','Technology','Other')),
  priority text not null check (priority in ('Routine','Time-Sensitive','Urgent')),
  title text not null check (length(btrim(title)) between 1 and 120),
  details text not null check (length(btrim(details)) between 1 and 4000),
  -- Supplies: {item, on_hand, needed_by}. Maintenance/Technology: {equipment, location, tried}.
  extra jsonb not null default '{}'::jsonb check (jsonb_typeof(extra) = 'object' and length(extra::text) <= 3000),
  photo_paths text[] not null default '{}' check (cardinality(photo_paths) <= 6),
  shift_report_id uuid references public.shift_reports(id),
  status text not null default 'Submitted' check (status in ('Submitted','In Progress','Waiting','Resolved')),
  updated_at timestamptz not null default now()
);
create index if not exists work_orders_store_created on public.work_orders (store, created_at desc);
create index if not exists work_orders_report on public.work_orders (shift_report_id);
alter table public.work_orders enable row level security;

create table if not exists public.work_order_updates (
  id uuid primary key default gen_random_uuid(),
  work_order_id uuid not null references public.work_orders(id) on delete cascade,
  author_id uuid not null,
  author_name text not null default '',
  created_at timestamptz not null default now(),
  status text check (status in ('Submitted','In Progress','Waiting','Resolved')),  -- the new status, if it changed
  note text not null default '' check (length(note) <= 2000)
);
create index if not exists work_order_updates_wo on public.work_order_updates (work_order_id, created_at);
alter table public.work_order_updates enable row level security;

create or replace function public.stamp_work_order()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  new.created_by := auth.uid();
  new.created_name := coalesce((select full_name from public.profiles where id = auth.uid()), '');
  new.created_at := now(); new.updated_at := now();
  new.status := 'Submitted';
  new.title := btrim(new.title); new.details := btrim(new.details);
  if new.shift_report_id is not null and not exists (
       select 1 from public.shift_reports r where r.id = new.shift_report_id and r.store = new.store) then
    raise exception 'That shift report is from another store.';
  end if;
  return new;
end $$;
drop trigger if exists stamp_work_order on public.work_orders;
create trigger stamp_work_order before insert on public.work_orders
  for each row execute function public.stamp_work_order();

drop policy if exists "read work orders" on public.work_orders;
create policy "read work orders" on public.work_orders for select to authenticated
  using ((public.has_perm('workorders.submit') or public.has_perm('workorders.manage')) and public.can_store(store));
drop policy if exists "submit work orders" on public.work_orders;
create policy "submit work orders" on public.work_orders for insert to authenticated
  with check (public.has_perm('workorders.submit') and public.can_store(store));
drop policy if exists "read work order updates" on public.work_order_updates;
create policy "read work order updates" on public.work_order_updates for select to authenticated
  using (exists (select 1 from public.work_orders w where w.id = work_order_id));  -- same rule as the work order
revoke all on public.work_orders, public.work_order_updates from anon;
revoke insert, update, delete on public.work_order_updates from authenticated;
revoke update, delete on public.work_orders from authenticated;
grant select, insert on public.work_orders to authenticated;
grant select on public.work_order_updates to authenticated;

-- Change the status and/or post an update the store's managers can see.
create or replace function public.update_work_order(p_id uuid, p_status text, p_note text)
returns void language plpgsql security definer set search_path = public as $$
declare w public.work_orders; new_status text;
begin
  select * into w from public.work_orders where id = p_id;
  if w.id is null or not (public.has_perm('workorders.manage') and public.can_store(w.store)) then
    raise exception 'not allowed';
  end if;
  new_status := nullif(p_status, '');
  if new_status is not null and new_status not in ('Submitted','In Progress','Waiting','Resolved') then
    raise exception 'Unknown status';
  end if;
  if new_status = w.status then new_status := null; end if;
  if new_status is null and coalesce(btrim(p_note), '') = '' then return; end if;
  insert into public.work_order_updates (work_order_id, author_id, author_name, status, note)
  values (p_id, auth.uid(), coalesce((select full_name from public.profiles where id = auth.uid()), ''),
          new_status, left(coalesce(btrim(p_note), ''), 2000));
  update public.work_orders set status = coalesce(new_status, status), updated_at = now() where id = p_id;
  perform public.audit('work order updated', w.created_by, w.created_name, jsonb_build_object('number', w.number,
    'store', w.store, 'status', coalesce(new_status, w.status), 'note', left(coalesce(p_note, ''), 200)));
  if to_regprocedure('public.push_send(uuid[],text,text,text,text)') is not null then
    perform public.push_send(
      array(select id from public.profiles p where p.status = 'active' and p.id <> auth.uid()
            and (p.id = w.created_by or (public.user_has_perm(p.id, 'workorders.submit') and public.user_can_store(p.id, w.store)
                                          and not public.user_has_perm(p.id, 'workorders.manage')))),
      'Work order #' || w.number || ' · ' || coalesce(new_status, w.status), left(w.title, 120), '#workorders', 'wo-' || w.number);
  end if;
end $$;
revoke execute on function public.update_work_order(uuid,text,text) from public, anon;
grant execute on function public.update_work_order(uuid,text,text) to authenticated;

-- Every new request notifies the people who manage work orders. Urgent ones say so up front.
create or replace function public.notify_work_order()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if to_regprocedure('public.push_send(uuid[],text,text,text,text)') is null then return null; end if;
  perform public.push_send(
    array(select id from public.profiles p where p.status = 'active' and p.id <> new.created_by
          and public.user_has_perm(p.id, 'workorders.manage') and public.user_can_store(p.id, new.store)),
    case when new.priority = 'Urgent' then '🚨 URGENT work order · ' else 'Work order · ' end || new.store,
    '#' || new.number || ' ' || left(new.title, 100) || ' (' || new.priority || ')', '#workorders', 'wo-' || new.number);
  return null;
end $$;
drop trigger if exists notify_work_order on public.work_orders;
create trigger notify_work_order after insert on public.work_orders
  for each row execute function public.notify_work_order();

-- Photos: private bucket, same store rule as the work orders. Path: <store-slug>/<work_order_id>/<n>.jpg
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('workorder-photos', 'workorder-photos', false, 10485760, array['image/jpeg','image/png','image/webp','image/heic','image/heif'])
on conflict (id) do nothing;
drop policy if exists "upload work order photos" on storage.objects;
create policy "upload work order photos" on storage.objects for insert to authenticated
  with check (bucket_id = 'workorder-photos' and public.has_perm('workorders.submit') and public.can_store_slug((storage.foldername(name))[1]));
drop policy if exists "view work order photos" on storage.objects;
create policy "view work order photos" on storage.objects for select to authenticated
  using (bucket_id = 'workorder-photos' and (public.has_perm('workorders.submit') or public.has_perm('workorders.manage'))
         and public.can_store_slug((storage.foldername(name))[1]));
