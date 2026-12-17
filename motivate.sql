-- Random motivational notifications: one short message at a random time during each person's
-- scheduled Homebase shift, at most once a business day. Owner and GMs turn it on/off and edit the list.
-- Needs: rbac.sql, notify.sql, homebase.sql. Safe to run more than once.

create table if not exists public.motivation_settings (
  id int primary key default 1 check (id = 1),
  enabled boolean not null default true,
  updated_at timestamptz not null default now()
);
insert into public.motivation_settings (id) values (1) on conflict do nothing;

create table if not exists public.motivation_messages (
  id bigint generated always as identity primary key,
  body text not null check (length(btrim(body)) between 1 and 160),
  position int not null default 0
);

create table if not exists public.motivation_plan (
  user_id uuid not null references public.profiles(id) on delete cascade,
  business_date date not null,
  shift_id bigint,
  send_at timestamptz not null,
  sent_at timestamptz,
  body text,
  primary key (user_id, business_date)
);

alter table public.motivation_settings enable row level security;
alter table public.motivation_messages enable row level security;
alter table public.motivation_plan enable row level security;
revoke all on public.motivation_settings, public.motivation_messages, public.motivation_plan from anon, authenticated;

-- Starter messages ({name} becomes the person's first name)
insert into public.motivation_messages (body, position)
select b, n from unnest(array[
  'You''re doing great, {name}. Keep it up!',
  'Every burger you make is someone''s highlight today. Thanks, {name}!',
  'Quick reminder: smile, breathe, and keep that line moving.',
  'Teamwork makes the rush feel shorter. Help someone out today.',
  'Clean station, happy shift. You''ve got this, {name}.',
  'Great service is remembered. Make someone''s day!',
  'Halfway there? Grab some water and finish strong.',
  'Thanks for showing up for the team today, {name}.',
  'Small things matter: a clean counter, a warm hello, a hot fry.',
  'You make Atomic Burger better. Keep rocking it!'
]) with ordinality as t(b, n)
where not exists (select 1 from public.motivation_messages);

create or replace function public.motivation_tick()
returns void language plpgsql security definer set search_path = public as $$
declare x record; msg text;
begin
  if not coalesce((select enabled from public.motivation_settings where id = 1), false) then return; end if;

  -- Plan one random time for each person on shift now who has no plan for today yet.
  -- Window: 20 minutes after the shift starts to 30 minutes before it ends.
  insert into public.motivation_plan (user_id, business_date, shift_id, send_at)
  select distinct on (s.user_id, bd)
         s.user_id, bd, s.id,
         greatest(now(), s.start_at + interval '20 minutes')
           + random() * ((s.end_at - interval '30 minutes') - greatest(now(), s.start_at + interval '20 minutes'))
  from public.shifts s
  join public.profiles p on p.id = s.user_id and p.status = 'active'
  cross join lateral (select ((s.start_at at time zone 'America/Chicago') - interval '4 hours')::date as bd) d
  where not s.is_open and s.user_id is not null
    and s.start_at <= now() and s.end_at - interval '30 minutes' > greatest(now(), s.start_at + interval '20 minutes')
  order by s.user_id, bd, s.start_at
  on conflict (user_id, business_date) do nothing;

  for x in
    select m.user_id, m.business_date, coalesce(nullif(split_part(btrim(p.full_name), ' ', 1), ''), 'team') as first
    from public.motivation_plan m join public.profiles p on p.id = m.user_id and p.status = 'active'
    where m.sent_at is null and m.send_at <= now() and m.send_at > now() - interval '2 hours'
  loop
    select body into msg from public.motivation_messages order by random() limit 1;
    if msg is null then return; end if;
    msg := replace(msg, '{name}', x.first);
    update public.motivation_plan set sent_at = now(), body = msg
      where user_id = x.user_id and business_date = x.business_date and sent_at is null;
    if found then
      perform public.push_send(array[x.user_id], '⭐ Atomic Burger', msg, '#home', 'motivate-' || x.business_date);
    end if;
  end loop;

  delete from public.motivation_plan where business_date < current_date - 14;
end $$;
revoke execute on function public.motivation_tick() from public, anon, authenticated;

create or replace function public.motivation_get()
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if coalesce(public.my_role(), '') not in ('owner', 'gm') or not public.is_approved() then
    raise exception 'Only the Owner and GMs can change motivational messages.';
  end if;
  return jsonb_build_object(
    'enabled', (select enabled from public.motivation_settings where id = 1),
    'messages', coalesce((select jsonb_agg(body order by position, id) from public.motivation_messages), '[]'::jsonb),
    'sent_week', (select count(*) from public.motivation_plan where sent_at > now() - interval '7 days'));
end $$;
revoke execute on function public.motivation_get() from public, anon;
grant execute on function public.motivation_get() to authenticated;

create or replace function public.motivation_save(p_enabled boolean, p_messages text[])
returns void language plpgsql security definer set search_path = public as $$
declare clean text[];
begin
  if coalesce(public.my_role(), '') not in ('owner', 'gm') or not public.is_approved() then
    raise exception 'Only the Owner and GMs can change motivational messages.';
  end if;
  select coalesce(array_agg(t order by n), '{}') into clean
    from unnest(coalesce(p_messages, '{}')) with ordinality as u(m, n), lateral (select btrim(m) as t) z
    where t <> '';
  if exists (select 1 from unnest(clean) t where length(t) > 160) then raise exception 'Keep each message under 160 characters.'; end if;
  if coalesce(p_enabled, false) and cardinality(clean) = 0 then raise exception 'Add at least one message before turning this on.'; end if;
  update public.motivation_settings set enabled = coalesce(p_enabled, false), updated_at = now() where id = 1;
  delete from public.motivation_messages;
  insert into public.motivation_messages (body, position) select t, n from unnest(clean) with ordinality as u(t, n);
  perform public.audit('motivational messages updated', null, null,
    jsonb_build_object('enabled', coalesce(p_enabled, false), 'count', cardinality(clean)));
end $$;
revoke execute on function public.motivation_save(boolean, text[]) from public, anon;
grant execute on function public.motivation_save(boolean, text[]) to authenticated;

do $$
begin
  create extension if not exists pg_cron;
  perform cron.unschedule(jobid) from cron.job where jobname = 'motivation-tick';
  perform cron.schedule('motivation-tick', '*/5 * * * *', 'select public.motivation_tick()');
exception when others then
  raise notice 'Motivational messages not scheduled (%).', sqlerrm;
end $$;
