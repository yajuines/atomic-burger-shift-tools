-- Atomic Burger Team: Gold Stars.
-- Run AFTER workorders.sql (notify.sql is optional). Safe to run again.
--
-- The Owner and General Managers award stars and see stars across their stores.
-- Everyone sees their own stars: who gave them, why, and their monthly total.
-- Nobody else sees someone's stars. Stars can't be edited or deleted.

insert into public.permissions (perm, label, sort) values
  ('stars.award', 'Award Gold Stars and see stars for their stores', 39)
on conflict (perm) do update set label = excluded.label, sort = excluded.sort;
insert into public.role_permissions (role, perm) values ('owner','stars.award'), ('gm','stars.award')
on conflict do nothing;

create table if not exists public.gold_stars (
  id uuid primary key,                          -- made by the phone, so a double tap can't award twice
  employee_id uuid not null references public.profiles(id),
  employee_name text not null default '',
  store text not null check (store in ('Baton Rouge','Prairieville','Veterans')),
  reason text not null check (length(btrim(reason)) between 1 and 300),
  awarded_by uuid not null,
  awarded_name text not null default '',
  created_at timestamptz not null default now(),
  shift_report_id uuid references public.shift_reports(id),
  work_order_id uuid references public.work_orders(id)
);
create index if not exists gold_stars_employee on public.gold_stars (employee_id, created_at desc);
create index if not exists gold_stars_store on public.gold_stars (store, created_at desc);
alter table public.gold_stars enable row level security;

drop policy if exists "read gold stars" on public.gold_stars;
create policy "read gold stars" on public.gold_stars for select to authenticated
  using (employee_id = auth.uid() or (public.has_perm('stars.award') and public.can_store(store)));
revoke all on public.gold_stars from anon;
revoke insert, update, delete on public.gold_stars from authenticated;
grant select on public.gold_stars to authenticated;

-- People you can give a star to: active staff at your stores, not yourself.
create or replace function public.star_targets()
returns table (id uuid, full_name text, role text, stores text[]) language sql stable security definer set search_path = public as $$
  select p.id, p.full_name, p.role, case when p.role in ('owner','gm') then array['Baton Rouge','Prairieville','Veterans'] else p.stores end
  from public.profiles p
  where public.has_perm('stars.award') and p.status = 'active' and p.id <> auth.uid()
    and (p.role in ('owner','gm') or p.stores && public.my_stores())
  order by p.full_name;
$$;

create or replace function public.award_star(p_id uuid, p_employee uuid, p_store text, p_reason text,
                                              p_report uuid default null, p_work_order uuid default null)
returns void language plpgsql security definer set search_path = public as $$
declare t public.profiles;
begin
  if exists (select 1 from public.gold_stars where id = p_id) then return; end if;  -- a repeated tap: already saved
  if not (public.has_perm('stars.award') and public.can_store(p_store)) then raise exception 'not allowed'; end if;
  select * into t from public.profiles where id = p_employee and status = 'active';
  if t.id is null or t.id = auth.uid() then raise exception 'Pick someone else on your team.'; end if;
  if not (t.role in ('owner','gm') or p_store = any (t.stores)) then raise exception '% doesn''t work at %.', t.full_name, p_store; end if;
  if length(btrim(coalesce(p_reason, ''))) = 0 then raise exception 'Add a short reason.'; end if;
  if p_report is not null and not exists (select 1 from public.shift_reports where id = p_report and store = p_store) then
    raise exception 'That shift report is from another store.'; end if;
  if p_work_order is not null and not exists (select 1 from public.work_orders where id = p_work_order and store = p_store) then
    raise exception 'That work order is from another store.'; end if;
  insert into public.gold_stars (id, employee_id, employee_name, store, reason, awarded_by, awarded_name, shift_report_id, work_order_id)
  values (p_id, t.id, t.full_name, p_store, left(btrim(p_reason), 300), auth.uid(),
          coalesce((select full_name from public.profiles where id = auth.uid()), ''), p_report, p_work_order);
  if to_regprocedure('public.push_send(uuid[],text,text,text,text)') is not null then
    perform public.push_send(array[t.id], '⭐ You got a Gold Star!',
      'From ' || coalesce((select full_name from public.profiles where id = auth.uid()), 'your manager') || ': ' || left(btrim(p_reason), 150),
      '#stars', 'star');
  end if;
end $$;
revoke execute on function public.star_targets() from public, anon;
revoke execute on function public.award_star(uuid,uuid,text,text,uuid,uuid) from public, anon;
grant execute on function public.star_targets() to authenticated;
grant execute on function public.award_star(uuid,uuid,text,text,uuid,uuid) to authenticated;
