-- Atomic Burger: write-ups (corrective actions).
-- Run in Supabase > SQL Editor AFTER rbac.sql. Safe to run more than once.
--   Shift Managers document performance notes (management-only).
--   Lead Managers recommend write-ups; a General Manager or Owner reviews them.
--   General Managers and Owners issue write-ups.
--   The employee sees only their own issued write-ups and acknowledges them.
-- All changes go through the functions below; nobody edits the table directly.

insert into public.permissions (perm, label, sort) values
  ('writeups.document',  'Document employee performance (notes for management)', 130),
  ('writeups.recommend', 'Recommend write-ups for review',                         140),
  ('writeups.issue',     'Issue and review write-ups',                             150)
on conflict (perm) do update set label = excluded.label, sort = excluded.sort;

insert into public.role_permissions (role, perm) values
  ('owner','writeups.document'),('owner','writeups.recommend'),('owner','writeups.issue'),
  ('gm','writeups.document'),('gm','writeups.recommend'),('gm','writeups.issue'),
  ('lead_manager','writeups.document'),('lead_manager','writeups.recommend'),
  ('shift_manager','writeups.document')
on conflict do nothing;

create table if not exists public.writeups (
  id uuid primary key,                         -- made by the phone, so a double tap can't save twice
  employee_id uuid not null references public.profiles(id),
  employee_name text not null default '',
  store text not null check (store in ('Baton Rouge','Prairieville','Veterans')),
  incident_date date not null,
  category text not null check (category in ('Attendance or tardiness','Performance','Conduct','Policy violation','Food safety','Other')),
  level text check (level in ('Verbal warning','Written warning','Final warning','Suspension')),
  description text not null check (length(description) between 1 and 4000),
  status text not null check (status in ('documented','recommended','issued','rejected','acknowledged')),
  created_by uuid not null, created_by_name text not null default '', created_at timestamptz not null default now(),
  reviewed_by uuid, reviewed_by_name text, reviewed_at timestamptz, review_note text,
  acknowledged_at timestamptz, employee_comment text
);
create index if not exists writeups_store_created on public.writeups (store, created_at desc);
create index if not exists writeups_employee on public.writeups (employee_id);
alter table public.writeups enable row level security;

create or replace function public.rank_of(r text)
returns int language sql immutable as $$
  select case r when 'owner' then 5 when 'gm' then 4 when 'lead_manager' then 3 when 'shift_manager' then 2 else 1 end;
$$;

-- People this person may write up: active, ranked below them (Owners can do anyone but themselves), at a shared store.
create or replace function public.writeup_targets()
returns table (id uuid, full_name text, role text, stores text[])
language sql stable security definer set search_path = public as $$
  select p.id, p.full_name, p.role, case when p.role in ('owner','gm') then array['Baton Rouge','Prairieville','Veterans'] else p.stores end
  from public.profiles p, public.profiles me
  where me.id = auth.uid() and me.status = 'active' and p.status = 'active' and p.id <> me.id
    and (public.has_perm('writeups.document') or public.has_perm('writeups.recommend') or public.has_perm('writeups.issue'))
    and (me.role = 'owner' or public.rank_of(p.role) < public.rank_of(me.role))
    and (public.is_admin() or p.stores && public.my_stores())
  order by p.full_name;
$$;

create or replace function public.create_writeup(
  p_id uuid, p_employee uuid, p_store text, p_date date, p_category text, p_level text, p_description text, p_kind text)
returns void language plpgsql security definer set search_path = public as $$
declare t record; st text;
begin
  select * into t from public.writeup_targets() w where w.id = p_employee;
  if t.id is null then raise exception 'You can''t write up this person.'; end if;
  if not public.can_store(p_store) or not (p_store = any (t.stores)) then raise exception 'Pick a store you both work at.'; end if;
  if p_kind = 'issue' and public.has_perm('writeups.issue') then st := 'issued';
  elsif p_kind = 'recommend' and public.has_perm('writeups.recommend') then st := 'recommended';
  elsif p_kind = 'document' and public.has_perm('writeups.document') then st := 'documented';
  else raise exception 'not allowed'; end if;
  if st <> 'documented' and p_level is null then raise exception 'Pick a level.'; end if;
  if exists (select 1 from public.writeups where id = p_id) then return; end if;   -- already saved (double tap)
  insert into public.writeups (id, employee_id, employee_name, store, incident_date, category, level, description, status,
                               created_by, created_by_name, reviewed_by, reviewed_by_name, reviewed_at)
  values (p_id, p_employee, t.full_name, p_store, p_date, p_category, case when st = 'documented' then null else p_level end,
          p_description, st, auth.uid(), public.my_name(),
          case when st = 'issued' then auth.uid() end, case when st = 'issued' then public.my_name() end, case when st = 'issued' then now() end);
  perform public.audit('write-up ' || st, p_employee, t.full_name, jsonb_build_object('store', p_store, 'category', p_category, 'level', p_level));
end $$;

-- A GM or Owner approves (issues) or rejects a recommendation.
create or replace function public.review_writeup(p_id uuid, p_decision text, p_note text)
returns void language plpgsql security definer set search_path = public as $$
declare w public.writeups;
begin
  select * into w from public.writeups where id = p_id;
  if w.id is null or w.status <> 'recommended' or not public.has_perm('writeups.issue') or not public.can_store(w.store) then
    raise exception 'not allowed'; end if;
  if w.employee_id = auth.uid() then raise exception 'not allowed'; end if;
  if p_decision not in ('issued','rejected') then raise exception 'not allowed'; end if;
  update public.writeups set status = p_decision, reviewed_by = auth.uid(), reviewed_by_name = public.my_name(),
         reviewed_at = now(), review_note = nullif(trim(p_note), '') where id = p_id;
  perform public.audit('write-up ' || p_decision, w.employee_id, w.employee_name, jsonb_build_object('store', w.store, 'level', w.level));
end $$;

-- The employee acknowledges their own issued write-up, with an optional comment.
create or replace function public.acknowledge_writeup(p_id uuid, p_comment text)
returns void language plpgsql security definer set search_path = public as $$
declare w public.writeups;
begin
  select * into w from public.writeups where id = p_id;
  if w.id is null or w.employee_id <> auth.uid() or w.status <> 'issued' or not public.is_approved() then raise exception 'not allowed'; end if;
  update public.writeups set status = 'acknowledged', acknowledged_at = now(), employee_comment = nullif(trim(p_comment), '') where id = p_id;
  perform public.audit('write-up acknowledged', w.employee_id, w.employee_name, jsonb_build_object('store', w.store));
end $$;

-- Who can read what:
--   GM/Owner: everything at their stores.  Anyone: what they wrote.
--   The employee: their own issued or acknowledged write-ups only (not notes or pending recommendations).
drop policy if exists "read writeups" on public.writeups;
create policy "read writeups" on public.writeups for select to authenticated
  using (
    public.is_approved() and (
      (public.has_perm('writeups.issue') and public.can_store(store) and employee_id <> auth.uid())
      or created_by = auth.uid()
      or (employee_id = auth.uid() and status in ('issued','acknowledged'))
    )
  );

revoke all on public.writeups from anon, authenticated;
grant select on public.writeups to authenticated;
revoke all on function public.create_writeup(uuid, uuid, text, date, text, text, text, text) from public, anon;
revoke all on function public.review_writeup(uuid, text, text) from public, anon;
revoke all on function public.acknowledge_writeup(uuid, text) from public, anon;
revoke all on function public.writeup_targets() from public, anon;
grant execute on function public.create_writeup(uuid, uuid, text, date, text, text, text, text) to authenticated;
grant execute on function public.review_writeup(uuid, text, text) to authenticated;
grant execute on function public.acknowledge_writeup(uuid, text) to authenticated;
grant execute on function public.writeup_targets() to authenticated;

-- Deleting write-ups (GM and Owner): see attendance.sql, which defines public.delete_writeup.
