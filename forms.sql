-- Atomic Burger Team: forms, surveys and polls.
-- Run AFTER schema.sql, roles.sql and rbac.sql (notify.sql is optional). Safe to run again.
--
-- Owners and GMs send forms to everyone, a store, a role at a store, or chosen people,
-- with an optional deadline. Staff see only forms sent to them and only their own answers.
-- Senders see the results. Anonymous surveys never show who said what.

insert into public.permissions (perm, label, sort) values
  ('forms.send', 'Send forms, surveys and polls and see the results', 41)
on conflict (perm) do update set label = excluded.label, sort = excluded.sort;
insert into public.role_permissions (role, perm) values ('owner','forms.send'), ('gm','forms.send')
on conflict do nothing;

create table if not exists public.forms (
  id uuid primary key,
  kind text not null check (kind in ('form','survey','poll')),
  title text not null check (length(btrim(title)) between 1 and 120),
  description text not null default '' check (length(description) <= 2000),
  questions jsonb not null,                    -- [{id, type, label, required, options[]}]
  audience text not null check (audience in ('everyone','store','role','people')),
  store text check (store in ('Baton Rouge','Prairieville','Veterans')),
  role text check (role in ('crew','shift_manager','lead_manager','gm')),
  people uuid[] not null default '{}',
  deadline timestamptz,
  anonymous boolean not null default false,
  show_results boolean not null default false, -- polls: people see the tally after they vote
  closed boolean not null default false,
  reminded boolean not null default false,
  created_by uuid not null default auth.uid(),
  created_name text not null default '',
  created_at timestamptz not null default now()
);
create table if not exists public.form_responses (
  id uuid primary key,
  form_id uuid not null references public.forms(id) on delete cascade,
  user_id uuid not null,
  user_name text not null default '',
  answers jsonb not null,
  created_at timestamptz not null default now(),
  unique (form_id, user_id)
);
alter table public.forms enable row level security;
alter table public.form_responses enable row level security;
revoke all on public.forms, public.form_responses from anon, authenticated;
grant all on public.forms, public.form_responses to service_role;

-- Is form f for person u?
create or replace function public.form_for_user(f public.forms, u uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.profiles p where p.id = u and p.status = 'active' and p.id <> f.created_by
    and case f.audience
      when 'everyone' then true
      when 'store' then public.user_can_store(u, f.store)
      when 'role' then p.role = f.role and (f.store is null or public.user_can_store(u, f.store))
      else u = any (f.people) end);
$$;
revoke execute on function public.form_for_user(public.forms, uuid) from public, anon, authenticated;

-- Can I see results for form f? (the sender, or anyone who can send forms; Owners/GMs cover both stores)
create or replace function public.form_owner(f public.forms)
returns boolean language sql stable security definer set search_path = public as $$
  select auth.uid() = f.created_by or public.has_perm('forms.send');
$$;
revoke execute on function public.form_owner(public.forms) from public, anon, authenticated;

create or replace function public.create_form(p_id uuid, p_kind text, p_title text, p_description text, p_questions jsonb,
  p_audience text, p_store text, p_role text, p_people uuid[], p_deadline timestamptz, p_anonymous boolean, p_show_results boolean)
returns void language plpgsql security definer set search_path = public as $$
declare f public.forms; who uuid[]; q jsonb;
begin
  if exists (select 1 from public.forms where forms.id = p_id) then return; end if;  -- second tap
  if not public.has_perm('forms.send') then raise exception 'not allowed'; end if;
  if jsonb_typeof(p_questions) <> 'array' or jsonb_array_length(p_questions) = 0 then raise exception 'Add at least one question'; end if;
  if jsonb_array_length(p_questions) > 30 then raise exception 'Up to 30 questions'; end if;
  for q in select * from jsonb_array_elements(p_questions) loop
    if coalesce(q->>'type','') not in ('short','long','choice','multi','rating','yesno') then raise exception 'Unknown question type'; end if;
    if length(btrim(coalesce(q->>'label',''))) = 0 then raise exception 'Every question needs a question'; end if;
    if q->>'type' in ('choice','multi') and coalesce(jsonb_array_length(q->'options'),0) < 2 then raise exception 'Give "%" at least two choices', q->>'label'; end if;
  end loop;
  if p_audience = 'people' and coalesce(cardinality(p_people),0) = 0 then raise exception 'Pick at least one person'; end if;
  if p_audience = 'store' and p_store is null then raise exception 'Pick a store'; end if;
  if p_audience = 'role' and p_role is null then raise exception 'Pick a role'; end if;
  if p_deadline is not null and p_deadline < now() then raise exception 'The deadline has already passed'; end if;
  insert into public.forms (id, kind, title, description, questions, audience, store, role, people, deadline,
                            anonymous, show_results, created_by, created_name)
  values (p_id, p_kind, btrim(p_title), coalesce(btrim(p_description),''), p_questions, p_audience,
          case when p_audience in ('store','role') then p_store end, case when p_audience = 'role' then p_role end,
          case when p_audience = 'people' then p_people else '{}' end, p_deadline,
          coalesce(p_anonymous,false) and p_kind <> 'form', coalesce(p_show_results,false) and p_kind = 'poll',
          auth.uid(), coalesce((select full_name from public.profiles where profiles.id = auth.uid()), ''))
  returning * into f;
  perform public.audit('form sent', null, f.title, jsonb_build_object('kind', f.kind, 'audience', f.audience, 'store', f.store));
  if to_regprocedure('public.push_send(uuid[],text,text,text,text)') is not null then
    select array_agg(p.id) into who from public.profiles p where public.form_for_user(f, p.id);
    if who is not null then
      perform public.push_send(who,
        case f.kind when 'poll' then 'New poll' when 'survey' then 'New survey' else 'New form' end
          || coalesce(' · due ' || to_char(f.deadline at time zone 'America/Chicago', 'Dy FMHH12:MI AM'), ''),
        left(f.title, 120), '#forms', 'form-' || f.id);
    end if;
  end if;
end $$;
revoke execute on function public.create_form(uuid,text,text,text,jsonb,text,text,text,uuid[],timestamptz,boolean,boolean) from public, anon;
grant execute on function public.create_form(uuid,text,text,text,jsonb,text,text,text,uuid[],timestamptz,boolean,boolean) to authenticated;

-- Forms sent to me, with my answers.
create or replace function public.my_forms()
returns table (id uuid, kind text, title text, description text, questions jsonb, deadline timestamptz, anonymous boolean,
               show_results boolean, closed boolean, created_name text, created_at timestamptz,
               answered_at timestamptz, my_answers jsonb, tally jsonb)
language sql stable security definer set search_path = public as $$
  select f.id, f.kind, f.title, f.description, f.questions, f.deadline, f.anonymous, f.show_results, f.closed,
         f.created_name, f.created_at, r.created_at, r.answers,
         case when f.show_results and r.id is not null then (
           select jsonb_object_agg(k, n) from (
             select a.value #>> '{}' as k, count(*) as n
             from public.form_responses rr, jsonb_each(rr.answers) a
             where rr.form_id = f.id and a.key = (f.questions->0->>'id') group by 1) t) end
  from public.forms f
  left join public.form_responses r on r.form_id = f.id and r.user_id = auth.uid()
  where public.form_for_user(f, auth.uid()) and f.created_at > now() - interval '120 days'
  order by (r.id is null and not f.closed and (f.deadline is null or f.deadline > now())) desc,
           f.deadline nulls last, f.created_at desc;
$$;
revoke execute on function public.my_forms() from public, anon;
grant execute on function public.my_forms() to authenticated;

create or replace function public.submit_form(p_id uuid, p_form uuid, p_answers jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare f public.forms; q jsonb; v jsonb; clean jsonb := '{}'::jsonb;
begin
  if exists (select 1 from public.form_responses where form_responses.id = p_id) then return; end if;  -- second tap
  select * into f from public.forms where forms.id = p_form;
  if f.id is null or not public.form_for_user(f, auth.uid()) then raise exception 'not allowed'; end if;
  if f.closed then raise exception 'This one is closed'; end if;
  if f.deadline is not null and now() > f.deadline then raise exception 'The deadline has passed'; end if;
  if exists (select 1 from public.form_responses where form_id = f.id and user_id = auth.uid()) then raise exception 'You already answered this one'; end if;
  for q in select * from jsonb_array_elements(f.questions) loop
    v := p_answers -> (q->>'id');
    if v is null or v = 'null'::jsonb or v = '""'::jsonb or v = '[]'::jsonb then
      if coalesce((q->>'required')::boolean, false) then raise exception 'Answer "%"', q->>'label'; end if;
      continue;
    end if;
    if q->>'type' in ('short','long') then v := to_jsonb(left(v #>> '{}', 2000));
    elsif q->>'type' = 'choice' then if not (q->'options' ? (v #>> '{}')) then raise exception 'Pick one of the choices'; end if;
    elsif q->>'type' = 'multi' then
      if jsonb_typeof(v) <> 'array' or exists (select 1 from jsonb_array_elements_text(v) x where not (q->'options' ? x)) then raise exception 'Pick from the choices'; end if;
    elsif q->>'type' = 'rating' then if (v #>> '{}') !~ '^[1-5]$' then raise exception 'Pick 1 to 5'; end if; v := to_jsonb((v #>> '{}')::int);
    elsif q->>'type' = 'yesno' then if (v #>> '{}') not in ('Yes','No') then raise exception 'Pick Yes or No'; end if;
    end if;
    clean := clean || jsonb_build_object(q->>'id', v);
  end loop;
  insert into public.form_responses (id, form_id, user_id, user_name, answers)
  values (p_id, f.id, auth.uid(), coalesce((select full_name from public.profiles where profiles.id = auth.uid()), ''), clean)
  on conflict (form_id, user_id) do nothing;
end $$;
revoke execute on function public.submit_form(uuid,uuid,jsonb) from public, anon;
grant execute on function public.submit_form(uuid,uuid,jsonb) to authenticated;

-- Sent forms with response counts (senders).
create or replace function public.sent_forms()
returns table (id uuid, kind text, title text, audience text, store text, role text, deadline timestamptz,
               anonymous boolean, closed boolean, created_name text, created_at timestamptz, targeted int, responded int)
language sql stable security definer set search_path = public as $$
  select f.id, f.kind, f.title, f.audience, f.store, f.role, f.deadline, f.anonymous, f.closed, f.created_name, f.created_at,
         (select count(*)::int from public.profiles p where public.form_for_user(f, p.id)),
         (select count(*)::int from public.form_responses r where r.form_id = f.id)
  from public.forms f where public.form_owner(f) order by f.created_at desc limit 200;
$$;
revoke execute on function public.sent_forms() from public, anon;
grant execute on function public.sent_forms() to authenticated;

-- Full results for one form (senders). Anonymous forms never include names.
create or replace function public.form_results(p_form uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare f public.forms;
begin
  select * into f from public.forms where forms.id = p_form;
  if f.id is null or not public.form_owner(f) then raise exception 'not allowed'; end if;
  return jsonb_build_object(
    'form', to_jsonb(f) - 'people',
    'responses', coalesce((select jsonb_agg(jsonb_build_object('name', case when f.anonymous then null else r.user_name end,
                     'at', case when f.anonymous then null else r.created_at end, 'answers', r.answers)
                     order by case when f.anonymous then random() else extract(epoch from r.created_at) end)
                   from public.form_responses r where r.form_id = f.id), '[]'::jsonb),
    'waiting', case when f.anonymous then null else coalesce((select jsonb_agg(p.full_name order by p.full_name) from public.profiles p
                     where public.form_for_user(f, p.id)
                       and not exists (select 1 from public.form_responses r where r.form_id = f.id and r.user_id = p.id)), '[]'::jsonb) end,
    'waiting_count', (select count(*) from public.profiles p where public.form_for_user(f, p.id)
                       and not exists (select 1 from public.form_responses r where r.form_id = f.id and r.user_id = p.id)));
end $$;
revoke execute on function public.form_results(uuid) from public, anon;
grant execute on function public.form_results(uuid) to authenticated;

create or replace function public.close_form(p_form uuid, p_closed boolean)
returns void language plpgsql security definer set search_path = public as $$
declare f public.forms;
begin
  select * into f from public.forms where forms.id = p_form;
  if f.id is null or not public.form_owner(f) then raise exception 'not allowed'; end if;
  update public.forms set closed = coalesce(p_closed, true) where forms.id = p_form;
end $$;
revoke execute on function public.close_form(uuid, boolean) from public, anon;
grant execute on function public.close_form(uuid, boolean) to authenticated;

-- A reminder about 24 hours before a deadline, to people who haven't answered yet.
create or replace function public.form_reminders()
returns void language plpgsql security definer set search_path = public as $$
declare f public.forms; who uuid[];
begin
  if to_regprocedure('public.push_send(uuid[],text,text,text,text)') is null then return; end if;
  for f in select * from public.forms where not closed and not reminded and deadline is not null
             and deadline > now() and deadline < now() + interval '24 hours' loop
    select array_agg(p.id) into who from public.profiles p where public.form_for_user(f, p.id)
      and not exists (select 1 from public.form_responses r where r.form_id = f.id and r.user_id = p.id);
    if who is not null then
      perform public.push_send(who, 'Reminder · due ' || to_char(f.deadline at time zone 'America/Chicago', 'Dy FMHH12:MI AM'),
                               left(f.title, 120), '#forms', 'form-' || f.id);
    end if;
    update public.forms set reminded = true where forms.id = f.id;
  end loop;
end $$;
revoke execute on function public.form_reminders() from public, anon, authenticated;
do $$
begin
  create extension if not exists pg_cron;
  perform cron.unschedule(jobid) from cron.job where jobname = 'form-reminders';
  perform cron.schedule('form-reminders', '7 * * * *', 'select public.form_reminders()');
exception when others then
  raise notice 'Deadline reminders not scheduled (%).', sqlerrm;
end $$;
