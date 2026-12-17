-- Announcement audiences: target by store(s) and by role.
-- audience_stores: null = use the single "store" column (null there = whole company).
-- audience_roles:  null = every role. Otherwise only these roles (crew, shift_manager, lead_manager, gm, owner).
-- The Owner, GMs and the author always see every announcement. Safe to run more than once.

alter table public.announcements add column if not exists audience_stores text[];
alter table public.announcements add column if not exists audience_roles text[];
do $$ begin
  alter table public.announcements add constraint announcements_roles_ok
    check (audience_roles is null or audience_roles <@ array['crew','shift_manager','lead_manager','gm','owner','commissary']::text[]);
exception when duplicate_object then null; end $$;
do $$ begin
  alter table public.announcements add constraint announcements_stores_ok
    check (audience_stores is null or (cardinality(audience_stores) > 0 and audience_stores <@ array['Baton Rouge','Prairieville','Veterans']::text[]));
exception when duplicate_object then null; end $$;

-- Is announcement a meant for person u?
create or replace function public.ann_for_user(a public.announcements, u uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.profiles p
    where p.id = u and p.status = 'active' and public.user_has_perm(u, 'announcements.read')
      and (p.id = a.author_id or p.role in ('owner','gm') or (
        (case when a.audience_stores is not null
              then exists (select 1 from unnest(a.audience_stores) s where public.user_can_store(u, s))
              else (a.store is null or public.user_can_store(u, a.store)) end)
        and (a.audience_roles is null or p.role = any (a.audience_roles)))));
$$;
revoke execute on function public.ann_for_user(public.announcements, uuid) from public, anon, authenticated;
create or replace function public.ann_visible(a public.announcements)
returns boolean language sql stable security definer set search_path = public as $$
  select public.ann_for_user(a, auth.uid());
$$;
revoke execute on function public.ann_visible(public.announcements) from public, anon;
grant execute on function public.ann_visible(public.announcements) to authenticated;

-- Can I post to this audience? Owner and GMs: anything. Others: only stores they work at.
create or replace function public.ann_can_post(p_store text, p_stores text[])
returns boolean language sql stable security definer set search_path = public as $$
  select public.has_perm('announcements.post') and (public.is_admin() or (
    case when p_stores is not null
         then not exists (select 1 from unnest(p_stores) s where not public.can_store(s))
         else p_store is not null and public.can_store(p_store) end));
$$;
grant execute on function public.ann_can_post(text, text[]) to authenticated;

drop policy if exists "read announcements" on public.announcements;
create policy "read announcements" on public.announcements for select to authenticated
  using (public.ann_visible(announcements));
drop policy if exists "post announcements" on public.announcements;
create policy "post announcements" on public.announcements for insert to authenticated
  with check (public.ann_can_post(store, audience_stores));

-- Notifications go only to the audience.
create or replace function public.notify_announcement()
returns trigger language plpgsql security definer set search_path = public as $$
declare plain text;
begin
  plain := regexp_replace(coalesce(new.body, ''), '\*\*|__', '', 'g');
  plain := regexp_replace(plain, '^\s*(#{1,3}|-|•|\d+\.)\s+', '', 'gn');
  plain := btrim(regexp_replace(plain, '\s*\n\s*', ' · ', 'g'), ' ·');
  if plain = '' then plain := case when cardinality(new.photo_paths) > 0 then 'Photo' else new.title end; end if;
  perform public.push_send(
    array(select p.id from public.profiles p
          where p.status = 'active' and p.id <> new.author_id and public.ann_for_user(new, p.id)),
    left(new.title, 120), left(plain, 180), '#news', 'news');
  return null;
end $$;

-- Read receipts follow the same audience.
create or replace function public.mark_announcements_read(p_ids uuid[])
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.has_perm('announcements.read') then return; end if;
  insert into public.announcement_reads (announcement_id, user_id)
  select a.id, auth.uid() from public.announcements a
  where a.id = any (p_ids) and public.ann_for_user(a, auth.uid())
  on conflict do nothing;
end $$;

create or replace function public.announcement_read_counts()
returns table (announcement_id uuid, read_count int, audience int)
language sql stable security definer set search_path = public as $$
  select a.id,
         (select count(*) from public.announcement_reads r where r.announcement_id = a.id and r.user_id <> a.author_id)::int,
         (select count(*) from public.profiles p
           where p.status = 'active' and p.id <> a.author_id and p.role not in ('owner','gm') and public.ann_for_user(a, p.id))::int
  from public.announcements a
  where a.created_at > now() - interval '60 days'
    and (a.author_id = auth.uid() or (public.has_perm('announcements.post') and (public.is_admin() or public.can_store(a.store)
         or (a.audience_stores is not null and exists (select 1 from unnest(a.audience_stores) s where public.can_store(s))))));
$$;

create or replace function public.announcement_readers(p_id uuid)
returns table (user_id uuid, full_name text, role text, read_at timestamptz)
language plpgsql stable security definer set search_path = public as $$
declare a public.announcements;
begin
  select * into a from public.announcements where id = p_id;
  if a.id is null or not (a.author_id = auth.uid() or (public.has_perm('announcements.post') and (public.is_admin() or public.can_store(a.store)
       or (a.audience_stores is not null and exists (select 1 from unnest(a.audience_stores) s where public.can_store(s)))))) then
    raise exception 'not allowed';
  end if;
  return query
  select p.id, p.full_name, p.role, r.read_at
  from public.profiles p left join public.announcement_reads r on r.announcement_id = a.id and r.user_id = p.id
  where p.status = 'active' and p.id <> a.author_id and p.role not in ('owner','gm') and public.ann_for_user(a, p.id)
  order by r.read_at is null desc, p.full_name;
end $$;
