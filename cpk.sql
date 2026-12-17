-- CPK Walkthrough (Clean, Pretty, Kind) for Baton Rouge and Prairieville.
-- The GM walks a shift, rates 12 items, and the results go privately to the person who ran the shift.
-- Each Needs Attention item becomes a follow-up task the lead marks Fixed; open ones show in the shift handoff.
-- Needs: rbac.sql, notify.sql, reports.sql, homebase.sql. Safe to run more than once.

insert into public.permissions (perm, label, sort) values
  ('cpk.walk', 'Do CPK walkthroughs and see their history', 210)
on conflict (perm) do update set label = excluded.label, sort = excluded.sort;
insert into public.role_permissions (role, perm) values ('gm','cpk.walk'), ('owner','cpk.walk')
on conflict do nothing;

-- The 12 items. The app shows the same list.
create or replace function public.cpk_items()
returns jsonb language sql immutable as $$
  select '[
    {"k":"lot","sec":"Clean","label":"Lot sweep","desc":"Parking lot and garden are free of trash."},
    {"k":"dining","sec":"Clean","label":"Dining room","desc":"Tables, floors, and trash cans are clean."},
    {"k":"bath","sec":"Clean","label":"Bathrooms","desc":"Restrooms are clean and stocked."},
    {"k":"drink","sec":"Clean","label":"Drink station and sauce bar","desc":"Both areas are clean and stocked."},
    {"k":"kitchen","sec":"Clean","label":"Guest-facing kitchen","desc":"Areas visible to guests are clean and free of debris."},
    {"k":"oil","sec":"Pretty","label":"Fryer oil quality","desc":"Oil is free of visible smoking and black discoloration."},
    {"k":"uniform","sec":"Pretty","label":"Staff uniforms","desc":"Crew members are wearing the required hat, shirt, and appropriate shoes."},
    {"k":"cold","sec":"Pretty","label":"Cold prep","desc":"Produce is fresh, with no brown lettuce or slimy tomatoes."},
    {"k":"build","sec":"Pretty","label":"Burger builds","desc":"Burgers are assembled neatly and follow the standard build."},
    {"k":"bag","sec":"Pretty","label":"Bagging","desc":"Orders are packed correctly and presented neatly."},
    {"k":"greet","sec":"Kind","label":"Guest greetings","desc":"Crew members greet guests warmly when they walk in."},
    {"k":"headset","sec":"Kind","label":"Headset etiquette","desc":"Crew members speak clearly and politely when taking drive-thru orders."}
  ]'::jsonb
$$;
grant execute on function public.cpk_items() to authenticated;

create table if not exists public.cpk_walkthroughs (
  id uuid primary key,                       -- made by the phone, so a second tap can't save twice
  store text not null check (store in ('Baton Rouge','Prairieville')),
  business_date date not null,
  shift text not null check (shift in ('AM','PM')),
  lead_id uuid not null references public.profiles(id),
  lead_name text not null default '',
  gm_id uuid not null references public.profiles(id),
  gm_name text not null default '',
  results jsonb not null,                    -- {"lot":{"r":"meets"|"attn"|"na","note":"…"}, …}
  summary text check (length(summary) <= 1000),
  meets_n int not null default 0,
  attn_n int not null default 0,
  na_n int not null default 0,
  lead_seen_at timestamptz,
  created_at timestamptz not null default now()
);
create index if not exists cpk_walk_store_date on public.cpk_walkthroughs (store, business_date desc);
create index if not exists cpk_walk_lead on public.cpk_walkthroughs (lead_id, created_at desc);

create table if not exists public.cpk_followups (
  id bigint generated always as identity primary key,
  walk_id uuid not null references public.cpk_walkthroughs(id) on delete cascade,
  store text not null,
  business_date date not null,
  shift text not null,
  lead_id uuid not null,
  item_key text not null,
  item_label text not null,
  note text not null,
  status text not null default 'open' check (status in ('open','fixed')),
  fixed_by uuid,
  fixed_name text,
  fixed_note text,
  fixed_at timestamptz,
  created_at timestamptz not null default now(),
  unique (walk_id, item_key)
);
create index if not exists cpk_fu_store_open on public.cpk_followups (store, status, created_at desc);

alter table public.cpk_walkthroughs enable row level security;
alter table public.cpk_followups enable row level security;
revoke all on public.cpk_walkthroughs, public.cpk_followups from anon, authenticated;
grant select on public.cpk_walkthroughs, public.cpk_followups to authenticated;

-- Full walkthrough: the GM/Owner for that store, and the person who ran the shift. Nobody else.
drop policy if exists "read cpk walkthroughs" on public.cpk_walkthroughs;
create policy "read cpk walkthroughs" on public.cpk_walkthroughs for select to authenticated
  using (public.is_approved() and ((public.has_perm('cpk.walk') and public.can_store(store)) or lead_id = auth.uid()));
-- Follow-ups: same people, plus managers at that store see OPEN items so they carry into the handoff.
drop policy if exists "read cpk followups" on public.cpk_followups;
create policy "read cpk followups" on public.cpk_followups for select to authenticated
  using (public.is_approved() and (
    (public.has_perm('cpk.walk') and public.can_store(store)) or lead_id = auth.uid()
    or (status = 'open' and public.has_perm('reports.submit') and public.can_store(store))));

-- Managers at a store, for the "who ran the shift" picker. Scheduled-today people first.
create or replace function public.cpk_leads(p_store text)
returns table (id uuid, full_name text, role text, on_today boolean)
language plpgsql stable security definer set search_path = public as $$
begin
  if not (public.has_perm('cpk.walk') and public.can_store(p_store)) then raise exception 'Not allowed.'; end if;
  return query
    select p.id, p.full_name, p.role,
           exists (select 1 from public.shifts s where s.user_id = p.id and s.store = p_store
                    and ((s.start_at at time zone 'America/Chicago') - interval '4 hours')::date = public.store_today())
    from public.profiles p
    where p.status = 'active' and p.role in ('shift_manager','lead_manager','gm')
      and p_store = any (p.stores) and p.id <> auth.uid()
    order by 4 desc, p.full_name;
end $$;
revoke execute on function public.cpk_leads(text) from public, anon;
grant execute on function public.cpk_leads(text) to authenticated;

create or replace function public.cpk_submit(p_id uuid, p_store text, p_date date, p_shift text, p_lead uuid, p_results jsonb, p_summary text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare it jsonb; r jsonb; lead record; gmname text; m int := 0; a int := 0; n int := 0; clean jsonb := '{}'::jsonb;
begin
  if exists (select 1 from public.cpk_walkthroughs where id = p_id) then          -- second tap: already saved
    return jsonb_build_object('id', p_id, 'repeat', true);
  end if;
  if not public.is_approved() or not public.has_perm('cpk.walk') then raise exception 'Only the GM or Owner can submit a CPK walkthrough.'; end if;
  if p_store not in ('Baton Rouge','Prairieville') or not public.can_store(p_store) then raise exception 'Pick Baton Rouge or Prairieville.'; end if;
  if p_shift not in ('AM','PM') then raise exception 'Pick AM or PM.'; end if;
  if p_date is null or p_date not between public.store_today() - 1 and public.store_today() then raise exception 'Pick today, or yesterday for a shift that ended after midnight.'; end if;
  select id, full_name into lead from public.profiles
    where id = p_lead and status = 'active' and role in ('shift_manager','lead_manager','gm') and p_store = any (stores);
  if lead.id is null then raise exception 'Pick the manager or shift lead who ran the shift.'; end if;
  for it in select * from jsonb_array_elements(public.cpk_items()) loop
    r := p_results -> (it->>'k');
    if r is null or coalesce(r->>'r','') not in ('meets','attn','na') then
      raise exception 'Answer every item. "%" is still blank.', it->>'label';
    end if;
    if r->>'r' = 'attn' and length(btrim(coalesce(r->>'note',''))) = 0 then
      raise exception 'Add a short note for "%" so the shift lead knows what to fix.', it->>'label';
    end if;
    if length(coalesce(r->>'note','')) > 500 then raise exception 'Keep each note under 500 characters.'; end if;
    clean := clean || jsonb_build_object(it->>'k', jsonb_build_object('r', r->>'r', 'note', nullif(btrim(coalesce(r->>'note','')), '')));
    if r->>'r' = 'meets' then m := m + 1; elsif r->>'r' = 'attn' then a := a + 1; else n := n + 1; end if;
  end loop;
  gmname := coalesce(public.my_name(), '');
  insert into public.cpk_walkthroughs (id, store, business_date, shift, lead_id, lead_name, gm_id, gm_name, results, summary, meets_n, attn_n, na_n)
  values (p_id, p_store, p_date, p_shift, lead.id, lead.full_name, auth.uid(), gmname, clean, nullif(btrim(coalesce(p_summary,'')), ''), m, a, n)
  on conflict (id) do nothing;
  if not found then return jsonb_build_object('id', p_id, 'repeat', true); end if;
  insert into public.cpk_followups (walk_id, store, business_date, shift, lead_id, item_key, item_label, note)
  select p_id, p_store, p_date, p_shift, lead.id, i->>'k', i->>'label', clean->(i->>'k')->>'note'
  from jsonb_array_elements(public.cpk_items()) i where clean->(i->>'k')->>'r' = 'attn'
  on conflict (walk_id, item_key) do nothing;
  perform public.push_send(array[lead.id],
    'CPK walkthrough · ' || p_store || ' ' || p_shift,
    gmname || ' walked your shift: ' || m || ' met standard' || case when a > 0 then ', ' || a || ' need attention.' else '. Nice work!' end,
    '#cpk', 'cpk-' || p_id);
  perform public.audit('CPK walkthrough', lead.id, lead.full_name,
    jsonb_build_object('store', p_store, 'date', p_date, 'shift', p_shift, 'needs_attention', a));
  return jsonb_build_object('id', p_id, 'repeat', false, 'attn', a);
end $$;
revoke execute on function public.cpk_submit(uuid, text, date, text, uuid, jsonb, text) from public, anon;
grant execute on function public.cpk_submit(uuid, text, date, text, uuid, jsonb, text) to authenticated;

create or replace function public.cpk_seen(p_id uuid)
returns void language sql security definer set search_path = public as $$
  update public.cpk_walkthroughs set lead_seen_at = now() where id = p_id and lead_id = auth.uid() and lead_seen_at is null;
$$;
revoke execute on function public.cpk_seen(uuid) from public, anon;
grant execute on function public.cpk_seen(uuid) to authenticated;

create or replace function public.cpk_fix(p_id bigint, p_note text)
returns void language plpgsql security definer set search_path = public as $$
declare f record;
begin
  select * into f from public.cpk_followups where id = p_id;
  if f.id is null then raise exception 'That follow-up no longer exists.'; end if;
  if f.status = 'fixed' then return; end if;                                     -- second tap
  if not public.is_approved() or not (f.lead_id = auth.uid()
     or ((public.has_perm('cpk.walk') or public.has_perm('reports.submit')) and public.can_store(f.store))) then
    raise exception 'Not allowed.';
  end if;
  if length(btrim(coalesce(p_note,''))) = 0 then raise exception 'Add a short note on what you fixed.'; end if;
  if length(p_note) > 500 then raise exception 'Keep the note under 500 characters.'; end if;
  update public.cpk_followups set status = 'fixed', fixed_by = auth.uid(), fixed_name = coalesce(public.my_name(), ''),
         fixed_note = btrim(p_note), fixed_at = now()
   where id = p_id and status = 'open';
end $$;
revoke execute on function public.cpk_fix(bigint, text) from public, anon;
grant execute on function public.cpk_fix(bigint, text) to authenticated;
