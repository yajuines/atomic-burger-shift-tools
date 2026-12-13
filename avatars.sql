-- Atomic Burger Team: profile photos.
-- Run AFTER schema.sql, roles.sql and rbac.sql. Safe to run again.
--
-- Each person uploads their own photo. Approved staff can see coworkers' photos.
-- Photos live in a private bucket; the app gets short-lived links to show them.

alter table public.profiles add column if not exists avatar_path text;

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('avatars', 'avatars', false, 2097152, array['image/jpeg','image/png','image/webp'])
on conflict (id) do nothing;

-- Upload, replace and remove only your own photo: avatars/<your id>/<file>.
drop policy if exists "upload own avatar" on storage.objects;
create policy "upload own avatar" on storage.objects for insert to authenticated
  with check (bucket_id = 'avatars' and (storage.foldername(name))[1] = auth.uid()::text and public.is_approved());
drop policy if exists "remove own avatar" on storage.objects;
create policy "remove own avatar" on storage.objects for delete to authenticated
  using (bucket_id = 'avatars' and (storage.foldername(name))[1] = auth.uid()::text);
-- See photos: approved staff only.
drop policy if exists "view avatars" on storage.objects;
create policy "view avatars" on storage.objects for select to authenticated
  using (bucket_id = 'avatars' and public.is_approved());

create or replace function public.set_my_avatar(p_path text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or not public.is_approved() then raise exception 'not allowed'; end if;
  if p_path is not null and p_path not like auth.uid()::text || '/%' then raise exception 'bad photo'; end if;
  update public.profiles set avatar_path = p_path where id = auth.uid();
end $$;

-- Everyone's photo, for approved staff (name and photo only).
create or replace function public.team_avatars()
returns table (id uuid, avatar_path text) language sql stable security definer set search_path = public as $$
  select p.id, p.avatar_path from public.profiles p
  where public.is_approved() and p.status = 'active' and p.avatar_path is not null;
$$;

revoke execute on function public.set_my_avatar(text) from public, anon;
revoke execute on function public.team_avatars() from public, anon;
grant execute on function public.set_my_avatar(text) to authenticated;
grant execute on function public.team_avatars() to authenticated;
