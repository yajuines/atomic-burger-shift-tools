-- Atomic Burger Team: weekly profit and team skills for the Owner's Command Center (command.html).
-- Run in Supabase SQL Editor, after rbac.sql and stores.sql. Safe to run more than once.
-- Only an active Owner can read or change these. General Managers and everyone else see nothing.

create table if not exists public.store_weeks (
  store text not null check (store in ('Baton Rouge','Prairieville','Veterans')),
  week_start date not null,   -- always a Wednesday, like the inventory week
  sales numeric(12,2) check (sales >= 0),
  labor numeric(12,2) check (labor >= 0),
  ordering numeric(12,2) check (ordering >= 0),
  updated_at timestamptz not null default now(),
  updated_by uuid,
  primary key (store, week_start)
);
-- Replaces the Monday rule if an earlier copy of this file was run.
alter table public.store_weeks drop constraint if exists store_weeks_week_start_check;
alter table public.store_weeks add constraint store_weeks_week_start_check check (extract(isodow from week_start) = 3) not valid;
alter table public.store_weeks enable row level security;
revoke all on public.store_weeks from anon, authenticated;
grant select, insert, update on public.store_weeks to authenticated;
grant all on public.store_weeks to service_role;

create or replace function public.stamp_store_week()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  new.updated_at := now();
  new.updated_by := auth.uid();
  return new;
end $$;
drop trigger if exists stamp_store_week on public.store_weeks;
create trigger stamp_store_week before insert or update on public.store_weeks
  for each row execute function public.stamp_store_week();

drop policy if exists "owner store weeks" on public.store_weeks;
create policy "owner store weeks" on public.store_weeks for all to authenticated
  using (public.my_role() = 'owner') with check (public.my_role() = 'owner');

-- ============ Team skills (Owner only) ============
-- Skills in the order people should learn them, and the steps a new hire goes through.
create table if not exists public.skill_items (
  id uuid primary key,
  kind text not null check (kind in ('skill','step')),
  name text not null check (length(btrim(name)) between 1 and 80),
  due text not null default '' check (length(due) <= 20),      -- steps only: "Day 1", "Week 2"
  sort int not null default 0,
  active boolean not null default true
);
create table if not exists public.skill_people (
  employee_id uuid primary key references public.profiles(id) on delete cascade,
  new_hire boolean not null default false
);
-- No row means "Not yet". Steps use Done.
create table if not exists public.skill_levels (
  employee_id uuid not null references public.profiles(id) on delete cascade,
  item_id uuid not null references public.skill_items(id) on delete cascade,
  level text not null check (level in ('Not yet','Learning','Can do','Can teach','Not needed','Done')),
  updated_at timestamptz not null default now(),
  primary key (employee_id, item_id)
);
do $$
declare t text;
begin
  foreach t in array array['skill_items','skill_people','skill_levels'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on public.%I from anon, authenticated', t);
    execute format('grant select, insert, update on public.%I to authenticated', t);
    execute format('grant all on public.%I to service_role', t);
    execute format('drop policy if exists "owner only" on public.%I', t);
    execute format('create policy "owner only" on public.%I for all to authenticated using (public.my_role() = ''owner'') with check (public.my_role() = ''owner'')', t);
  end loop;
end $$;
-- Starting list, only the first time. Change it on the page under Team skills > Edit list.
insert into public.skill_items (id, kind, name, due, sort)
select gen_random_uuid(), x.kind, x.name, x.due, x.sort
from (values ('skill','Safety basics','',1), ('skill','Customer service','',2), ('skill','Phones and messages','',3), ('skill','Daily opening','',4),
             ('skill','Daily closing','',5), ('skill','Taking payments','',6), ('skill','Inventory','',7), ('skill','Handling complaints','',8),
             ('skill','Scheduling','',9), ('skill','Training others','',10),
             ('step','Paperwork and logins done','Day 1',1), ('step','Tour and meet the team','Day 1',2), ('step','Safety walkthrough','Day 1',3),
             ('step','Read the team handbook','Week 1',4), ('step','Shadow a full shift','Week 1',5), ('step','Practice greeting and helping customers','Week 1',6),
             ('step','Learn the phone and messages','Week 2',7), ('step','Take payments with someone watching','Week 2',8),
             ('step','Work a shift with a partner','Week 3',9), ('step','30-day check-in','Day 30',10)) x(kind, name, due, sort)
where not exists (select 1 from public.skill_items);
