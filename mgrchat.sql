-- Atomic Burger Team: managers' updates chat, one per store.
-- Run AFTER schema.sql, roles.sql and rbac.sql (notify.sql is optional). Safe to run again.
--
-- Shift Managers and up at a store share that store's chat. Owners and GMs see both
-- stores' chats. Crew never see them. Posts can't be edited or deleted.

insert into public.permissions (perm, label, sort) values
  ('mgrchat.use', 'Read and post in the managers'' updates chat for their stores', 39)
on conflict (perm) do update set label = excluded.label, sort = excluded.sort;
insert into public.role_permissions (role, perm) values
  ('owner','mgrchat.use'), ('gm','mgrchat.use'), ('lead_manager','mgrchat.use'), ('shift_manager','mgrchat.use')
on conflict do nothing;

create table if not exists public.manager_notes (
  id uuid primary key,                         -- made by the phone, so a double tap can't post twice
  store text not null check (store in ('Baton Rouge','Prairieville','Veterans')),
  author_id uuid not null default auth.uid(),
  author_name text not null default '',
  body text not null check (length(btrim(body)) between 1 and 2000),
  created_at timestamptz not null default now()
);
create index if not exists manager_notes_store_time on public.manager_notes (store, created_at);
alter table public.manager_notes enable row level security;
revoke all on public.manager_notes from anon, authenticated;
grant select, insert on public.manager_notes to authenticated;
grant all on public.manager_notes to service_role;

create or replace function public.stamp_manager_note()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  new.author_id := auth.uid();
  new.author_name := coalesce((select full_name from public.profiles where id = auth.uid()), '');
  new.created_at := now();
  new.body := btrim(new.body);
  return new;
end $$;
drop trigger if exists stamp_manager_note on public.manager_notes;
create trigger stamp_manager_note before insert on public.manager_notes
  for each row execute function public.stamp_manager_note();

drop policy if exists "read manager notes" on public.manager_notes;
create policy "read manager notes" on public.manager_notes for select to authenticated
  using (public.has_perm('mgrchat.use') and public.can_store(store));
drop policy if exists "post manager notes" on public.manager_notes;
create policy "post manager notes" on public.manager_notes for insert to authenticated
  with check (public.has_perm('mgrchat.use') and public.can_store(store));

-- Let open apps see new posts right away.
do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime')
     and not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and tablename = 'manager_notes') then
    alter publication supabase_realtime add table public.manager_notes;
  end if;
end $$;

-- Tell the store's other managers (if notifications are set up).
create or replace function public.notify_manager_note()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if to_regprocedure('public.push_send(uuid[],text,text,text,text)') is null then return null; end if;
  perform public.push_send(
    array(select id from public.profiles p where p.status = 'active' and p.id <> new.author_id
          and public.user_has_perm(p.id, 'mgrchat.use') and public.user_can_store(p.id, new.store)),
    'Managers · ' || new.store, coalesce(nullif(new.author_name, ''), 'A manager') || ': ' || left(new.body, 120),
    '#msgs', 'mc-' || public.store_slug(new.store));
  return null;
end $$;
drop trigger if exists notify_manager_note on public.manager_notes;
create trigger notify_manager_note after insert on public.manager_notes
  for each row execute function public.notify_manager_note();
