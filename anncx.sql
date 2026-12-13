-- Atomic Burger Team: reactions and read receipts on announcements.
-- Run once in the Supabase SQL editor. Safe to run again.
-- Everyone who can see an announcement can react and sees reaction counts.
-- Opening News marks the announcements you can see as read. Only the poster and managers who can post
-- announcements at that store see who has read it and who hasn't.

create table if not exists public.announcement_reactions (
  announcement_id uuid not null references public.announcements(id) on delete cascade,
  user_id uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  emoji text not null check (emoji in ('👍','❤️','🔥','😂','👀')),
  created_at timestamptz not null default now(),
  primary key (announcement_id, user_id, emoji)
);
alter table public.announcement_reactions enable row level security;
drop policy if exists "see reactions" on public.announcement_reactions;
drop policy if exists "see my reactions" on public.announcement_reactions;
create policy "see my reactions" on public.announcement_reactions for select to authenticated using (user_id = auth.uid());

-- Everyone sees counts only, for announcements they can see.
create or replace function public.announcement_reaction_counts()
returns table (announcement_id uuid, emoji text, n int)
language sql stable security definer set search_path = public as $$
  select r.announcement_id, r.emoji, count(*)::int
  from public.announcement_reactions r join public.announcements a on a.id = r.announcement_id
  where public.has_perm('announcements.read') and (a.store is null or public.can_store(a.store))
    and a.created_at > now() - interval '60 days'
  group by r.announcement_id, r.emoji;
$$;
revoke execute on function public.announcement_reaction_counts() from public, anon;
grant execute on function public.announcement_reaction_counts() to authenticated;
drop policy if exists "add my reaction" on public.announcement_reactions;
create policy "add my reaction" on public.announcement_reactions for insert to authenticated
  with check (user_id = auth.uid() and public.is_approved() and exists (select 1 from public.announcements a where a.id = announcement_id));
drop policy if exists "remove my reaction" on public.announcement_reactions;
create policy "remove my reaction" on public.announcement_reactions for delete to authenticated
  using (user_id = auth.uid());

create table if not exists public.announcement_reads (
  announcement_id uuid not null references public.announcements(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  read_at timestamptz not null default now(),
  primary key (announcement_id, user_id)
);
alter table public.announcement_reads enable row level security;
drop policy if exists "see my reads" on public.announcement_reads;
create policy "see my reads" on public.announcement_reads for select to authenticated using (user_id = auth.uid());

-- Mark a list of announcements as read by me (only ones I can see).
create or replace function public.mark_announcements_read(p_ids uuid[])
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.has_perm('announcements.read') then return; end if;
  insert into public.announcement_reads (announcement_id, user_id)
  select a.id, auth.uid() from public.announcements a
  where a.id = any (p_ids) and (a.store is null or public.can_store(a.store))
  on conflict do nothing;
end $$;

-- Read counts for the announcements I'm allowed to track (poster, or a manager who can post at that store).
create or replace function public.announcement_read_counts()
returns table (announcement_id uuid, read_count int, audience int)
language sql stable security definer set search_path = public as $$
  select a.id,
         (select count(*) from public.announcement_reads r join public.profiles p on p.id = r.user_id
           where r.announcement_id = a.id and p.id <> a.author_id)::int,
         (select count(*) from public.profiles p
           where p.status = 'active' and p.id <> a.author_id and public.user_has_perm(p.id, 'announcements.read')
             and (a.store is null or public.user_can_store(p.id, a.store)))::int
  from public.announcements a
  where a.created_at > now() - interval '60 days'
    and (a.author_id = auth.uid() or (public.has_perm('announcements.post') and (a.store is null and public.is_admin() or public.can_store(a.store))));
$$;

-- Who has and hasn't read one announcement (same people as above).
create or replace function public.announcement_readers(p_id uuid)
returns table (user_id uuid, full_name text, role text, read_at timestamptz)
language plpgsql stable security definer set search_path = public as $$
declare a public.announcements;
begin
  select * into a from public.announcements where id = p_id;
  if a.id is null or not (a.author_id = auth.uid() or (public.has_perm('announcements.post')
       and (a.store is null and public.is_admin() or public.can_store(a.store)))) then
    raise exception 'not allowed';
  end if;
  return query
  select p.id, p.full_name, p.role, r.read_at
  from public.profiles p left join public.announcement_reads r on r.announcement_id = a.id and r.user_id = p.id
  where p.status = 'active' and p.id <> a.author_id and public.user_has_perm(p.id, 'announcements.read')
    and (a.store is null or public.user_can_store(p.id, a.store))
  order by r.read_at is null desc, p.full_name;
end $$;

revoke execute on function public.mark_announcements_read(uuid[]) from public, anon;
revoke execute on function public.announcement_read_counts() from public, anon;
revoke execute on function public.announcement_readers(uuid) from public, anon;
grant execute on function public.mark_announcements_read(uuid[]) to authenticated;
grant execute on function public.announcement_read_counts() to authenticated;
grant execute on function public.announcement_readers(uuid) to authenticated;
grant select, insert, delete on public.announcement_reactions to authenticated;
grant select on public.announcement_reads to authenticated;
