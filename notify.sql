-- Atomic Burger Team: phone notifications.
-- Run AFTER schema.sql, roles.sql, rbac.sql and writeups.sql. Safe to run again.
--
-- Who gets notified (nobody is told about their own action):
--   News post        -> everyone who can read news at that store (or both stores)
--   Message to crew  -> that person
--   Message from crew-> everyone who reads all messages (managers)
--   Write-up issued  -> the employee ("You have a new write-up", no details)
--   Write-up recommended -> people who can issue write-ups at that store
--   New sign-up      -> people who can approve staff at that store
-- Notifications never show message text or write-up details on the lock screen.

create extension if not exists pg_net;

-- One row per phone or browser that turned notifications on.
create table if not exists public.push_subscriptions (
  endpoint text primary key,
  user_id uuid not null references auth.users(id) on delete cascade,
  p256dh text not null,
  auth text not null,
  created_at timestamptz not null default now()
);
create index if not exists push_subscriptions_user on public.push_subscriptions (user_id);
alter table public.push_subscriptions enable row level security;
revoke all on public.push_subscriptions from anon, authenticated;

-- Server-only settings: the secret the database uses to call the sender, and the
-- sender's keys. Nobody signed in to the site can read this table.
create table if not exists public.push_config (key text primary key, value text not null);
alter table public.push_config enable row level security;
revoke all on public.push_config from anon, authenticated;
insert into public.push_config (key, value)
values ('webhook_secret', replace(gen_random_uuid()::text, '-', '') || replace(gen_random_uuid()::text, '-', ''))
on conflict (key) do nothing;

-- The public half of the sender's key (the phone needs it to subscribe).
create or replace function public.vapid_public_key()
returns text language sql stable security definer set search_path = public as $$
  select value from public.push_config where key = 'vapid_public';
$$;

create or replace function public.save_push_subscription(p_endpoint text, p_p256dh text, p_auth text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or not exists (select 1 from public.profiles where id = auth.uid() and status = 'active') then
    raise exception 'not allowed';
  end if;
  if p_endpoint !~ '^https://' or length(p_endpoint) > 1000 or length(p_p256dh) > 200 or length(p_auth) > 100 then
    raise exception 'bad subscription';
  end if;
  -- A shared phone moves to whoever turned notifications on last.
  insert into public.push_subscriptions (endpoint, user_id, p256dh, auth)
  values (p_endpoint, auth.uid(), p_p256dh, p_auth)
  on conflict (endpoint) do update set user_id = excluded.user_id, p256dh = excluded.p256dh,
    auth = excluded.auth, created_at = now();
end $$;

create or replace function public.remove_push_subscription(p_endpoint text)
returns void language sql security definer set search_path = public as $$
  delete from public.push_subscriptions where endpoint = p_endpoint and user_id = auth.uid();
$$;

create or replace function public.has_push_subscription(p_endpoint text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.push_subscriptions where endpoint = p_endpoint and user_id = auth.uid());
$$;

revoke execute on function public.save_push_subscription(text,text,text) from public, anon;
revoke execute on function public.remove_push_subscription(text) from public, anon;
revoke execute on function public.has_push_subscription(text) from public, anon;
revoke execute on function public.vapid_public_key() from public, anon;
grant execute on function public.save_push_subscription(text,text,text) to authenticated;
grant execute on function public.remove_push_subscription(text) to authenticated;
grant execute on function public.has_push_subscription(text) to authenticated;
grant execute on function public.vapid_public_key() to authenticated;

-- Same rules as has_perm() and can_store(), for someone other than the caller.
create or replace function public.user_has_perm(uid uuid, p text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.profiles pr
    where pr.id = uid and pr.status = 'active'
      and not (p = any (pr.perm_denies))
      and (p = any (pr.perm_grants)
           or exists (select 1 from public.role_permissions rp where rp.role = pr.role and rp.perm = p))
  );
$$;
create or replace function public.user_can_store(uid uuid, s text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.profiles pr
    where pr.id = uid and pr.status = 'active'
      and (pr.role in ('owner','gm') or s = any (pr.stores))
  );
$$;
revoke execute on function public.user_has_perm(uuid,text) from public, anon, authenticated;
revoke execute on function public.user_can_store(uuid,text) from public, anon, authenticated;

-- Hands the notification to the sender. A failure here never stops the save.
create or replace function public.push_send(recipients uuid[], p_title text, p_body text, p_url text, p_tag text)
returns void language plpgsql security definer set search_path = public as $$
declare secret text; who uuid[];
begin
  select array_agg(distinct s.user_id) into who
  from public.push_subscriptions s where s.user_id = any (recipients);
  if who is null then return; end if;
  select value into secret from public.push_config where key = 'webhook_secret';
  perform net.http_post(
    url := 'https://vadwezqdvynnulfiwwti.supabase.co/functions/v1/clever-handler',
    body := jsonb_build_object('recipients', to_jsonb(who), 'title', p_title, 'body', p_body, 'url', p_url, 'tag', p_tag),
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-notify-secret', secret,
                                   'apikey', 'sb_publishable_z8s_k41PJ0qITMbO7u1WdQ_-oh69TkP')
  );
exception when others then
  raise warning 'notification not sent: %', sqlerrm;
end $$;
revoke execute on function public.push_send(uuid[],text,text,text,text) from public, anon, authenticated;

-- First time anyone turns notifications on: ask the sender to make its keys.
-- (Called from the database so the site never talks to the sender directly.)
create or replace function public.request_push_setup()
returns void language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or not exists (select 1 from public.profiles where id = auth.uid() and status = 'active') then
    raise exception 'not allowed';
  end if;
  if exists (select 1 from public.push_config where key = 'vapid_public') then return; end if;
  perform net.http_post(
    url := 'https://vadwezqdvynnulfiwwti.supabase.co/functions/v1/clever-handler',
    body := jsonb_build_object('action', 'init'),
    headers := jsonb_build_object('Content-Type', 'application/json',
                                  'apikey', 'sb_publishable_z8s_k41PJ0qITMbO7u1WdQ_-oh69TkP')
  );
end $$;
revoke execute on function public.request_push_setup() from public, anon;
grant execute on function public.request_push_setup() to authenticated;

-- News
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
drop trigger if exists notify_announcement on public.announcements;
create trigger notify_announcement after insert on public.announcements
  for each row execute function public.notify_announcement();

-- Messages
create or replace function public.notify_message()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.from_manager then
    perform public.push_send(array_remove(array[new.person_id], new.sender_id), 'New message', 'From ' || coalesce(nullif(new.sender_name, ''), 'a manager'), '#msgs', 'msgs');
  else
    perform public.push_send(
      array(select id from public.profiles p
            where p.status = 'active' and p.id <> new.sender_id
              and public.user_has_perm(p.id, 'messages.read_all')),
      'New message', 'From ' || coalesce(nullif(new.sender_name, ''), 'a team member'), '#msgs', 'msgs');
  end if;
  return null;
end $$;
drop trigger if exists notify_message on public.messages;
create trigger notify_message after insert on public.messages
  for each row execute function public.notify_message();

-- Write-ups
create or replace function public.notify_writeup()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'UPDATE' and new.status is not distinct from old.status then return null; end if;
  if new.status = 'issued' then
    perform public.push_send(array[new.employee_id], 'Write-up', 'You have a new write-up to review.', '#writeups', 'writeups');
  elsif new.status = 'recommended' then
    perform public.push_send(
      array(select id from public.profiles p
            where p.status = 'active' and p.id <> new.created_by and p.id <> new.employee_id
              and public.user_has_perm(p.id, 'writeups.issue') and public.user_can_store(p.id, new.store)),
      'Write-up to review', new.store || ' · recommended by ' || coalesce(nullif(new.created_by_name, ''), 'a manager'),
      '#writeups', 'writeups');
  end if;
  return null;
end $$;
drop trigger if exists notify_writeup on public.writeups;
create trigger notify_writeup after insert or update of status on public.writeups
  for each row execute function public.notify_writeup();

-- New sign-ups
create or replace function public.notify_signup()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.status <> 'pending' then return null; end if;
  perform public.push_send(
    array(select id from public.profiles p
          where p.status = 'active' and p.id <> new.id
            and public.user_has_perm(p.id, 'people.manage')
            and (new.home_store is null or public.user_can_store(p.id, new.home_store))),
    'New sign-up', coalesce(nullif(new.full_name, ''), 'Someone') || coalesce(' · ' || new.home_store, '') || ' is waiting for approval',
    '#people', 'people');
  return null;
end $$;
drop trigger if exists notify_signup on public.profiles;
create trigger notify_signup after insert on public.profiles
  for each row execute function public.notify_signup();

-- The sender function signs in as the server (service_role). Newer Supabase
-- projects don't give it access to new tables automatically, so grant it here.
grant usage on schema public to service_role;
grant all on all tables in schema public to service_role;
grant all on all sequences in schema public to service_role;
alter default privileges in schema public grant all on tables to service_role;
alter default privileges in schema public grant all on sequences to service_role;
