-- Fix: task photo uploads failed with "permission denied for table task_defs".
-- The storage rules read task_defs directly, which signed-in users can't do.
-- These helpers check the same things on the server's behalf. Safe to run more than once.

create or replace function public.task_photo_can_upload(p_store_slug text, p_task text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.task_defs t
    where t.id::text = p_task and public.store_slug(t.store) = p_store_slug
      and t.active and public.task_for_user(t, auth.uid()));
$$;
create or replace function public.task_photo_can_view(p_task text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.task_defs t
    where t.id::text = p_task and public.task_for_user(t, auth.uid()));
$$;
revoke execute on function public.task_photo_can_upload(text, text) from public, anon;
revoke execute on function public.task_photo_can_view(text) from public, anon;
grant execute on function public.task_photo_can_upload(text, text) to authenticated;
grant execute on function public.task_photo_can_view(text) to authenticated;

drop policy if exists "upload task photos" on storage.objects;
create policy "upload task photos" on storage.objects for insert to authenticated
  with check (bucket_id = 'task-photos'
    and public.task_photo_can_upload((storage.foldername(name))[1], (storage.foldername(name))[2]));
drop policy if exists "view task photos" on storage.objects;
create policy "view task photos" on storage.objects for select to authenticated
  using (bucket_id = 'task-photos' and (
    (public.has_perm('tasks.assign') and public.can_store_slug((storage.foldername(name))[1]))
    or public.task_photo_can_view((storage.foldername(name))[2])));
