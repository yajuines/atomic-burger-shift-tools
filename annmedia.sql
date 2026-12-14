-- Atomic Burger Team: photos and formatting in announcements.
-- Run in Supabase SQL Editor after rbac.sql and notify.sql (and annpush.sql if you ran it). Safe to run more than once.

alter table public.announcements add column if not exists photo_paths text[] not null default '{}';

-- Photos: company/<announcement id>/<n>.jpg for company-wide posts, <store-slug>/<id>/<n>.jpg for one store.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('announcement-photos', 'announcement-photos', false, 10485760, array['image/jpeg','image/png','image/webp'])
on conflict (id) do nothing;

drop policy if exists "upload announcement photos" on storage.objects;
create policy "upload announcement photos" on storage.objects for insert to authenticated
  with check (bucket_id = 'announcement-photos' and public.has_perm('announcements.post')
    and (((storage.foldername(name))[1] = 'company' and public.is_admin()) or public.can_store_slug((storage.foldername(name))[1])));

drop policy if exists "view announcement photos" on storage.objects;
create policy "view announcement photos" on storage.objects for select to authenticated
  using (bucket_id = 'announcement-photos' and public.has_perm('announcements.read')
    and ((storage.foldername(name))[1] = 'company' or public.can_store_slug((storage.foldername(name))[1])));

drop policy if exists "delete announcement photos" on storage.objects;
create policy "delete announcement photos" on storage.objects for delete to authenticated
  using (bucket_id = 'announcement-photos' and public.has_perm('announcements.post')
    and (public.is_admin() or public.can_store_slug((storage.foldername(name))[1])));

-- The notification shows the title, then the text without formatting marks (**, #, bullets).
create or replace function public.notify_announcement()
returns trigger language plpgsql security definer set search_path = public as $$
declare plain text;
begin
  plain := regexp_replace(coalesce(new.body, ''), '\*\*|__', '', 'g');
  plain := regexp_replace(plain, '^\s*(#{1,3}|-|•|\d+\.)\s+', '', 'gn');
  plain := btrim(regexp_replace(plain, '\s*\n\s*', ' · ', 'g'), ' ·');
  if plain = '' then plain := case when cardinality(new.photo_paths) > 0 then '📷 Photo' else new.title end; end if;
  perform public.push_send(
    array(select id from public.profiles p
          where p.status = 'active' and p.id <> new.author_id
            and public.user_has_perm(p.id, 'announcements.read')
            and (new.store is null or public.user_can_store(p.id, new.store))),
    left(new.title, 120), left(plain, 180), '#news', 'news');
  return null;
end $$;
