-- Atomic Burger Team: announcement notifications show just the announcement
-- (its title, then its text). Run in Supabase SQL Editor after notify.sql. Safe to run more than once.
create or replace function public.notify_announcement()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  perform public.push_send(
    array(select id from public.profiles p
          where p.status = 'active' and p.id <> new.author_id
            and public.user_has_perm(p.id, 'announcements.read')
            and (new.store is null or public.user_can_store(p.id, new.store))),
    left(new.title, 120), left(coalesce(nullif(new.body, ''), new.title), 180), '#news', 'news');
  return null;
end $$;
