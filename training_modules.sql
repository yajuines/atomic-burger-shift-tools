-- Atomic Burger Team: Training section (modules, lessons, hands-on checklists, sign-offs).
-- Run AFTER perf.sql. Safe to run again: starter modules are only added if they aren't there yet.
--
-- Who can do what
--   training.edit   (Owner, GM)  write and publish modules, pick which stores use them, turn reminders on
--   training.manage (Shift Manager and up)  see every module (drafts too, to explore), assign training,
--                   record hands-on practice, sign off or return a module with a note, for people below
--                   them at their stores (the same rule as My Performance)
--   everyone        sees only their own assignments, and published modules
-- Status: Assigned -> In Progress -> Ready for Checkoff -> Signed Off. "Returned" goes back to In Progress
-- with a note. Lesson-only modules (no checklist) complete themselves after the lesson and any quiz.

insert into public.permissions (perm, label, sort) values
  ('training.edit',   'Write, publish and choose stores for training modules', 37),
  ('training.manage', 'Assign training, record practice, and sign off modules for their stores', 37)
on conflict (perm) do update set label = excluded.label, sort = excluded.sort;
insert into public.role_permissions (role, perm) values
  ('owner','training.edit'), ('gm','training.edit'),
  ('owner','training.manage'), ('gm','training.manage'), ('lead_manager','training.manage'), ('shift_manager','training.manage')
on conflict do nothing;

create table if not exists public.training_modules (
  id uuid primary key default gen_random_uuid(),
  area text not null check (area in ('new_hire','foh','boh','shift_mgr')),
  title text not null check (length(btrim(title)) between 1 and 100),
  lesson text not null default '' check (length(lesson) <= 8000),
  media jsonb not null default '[]',      -- [{"kind":"link"|"photo","label":"...","url":"..."|"path":"..."}]
  quiz jsonb not null default '[]',       -- [{"q":"...","options":["..",".."],"answer":0}]
  pass_pct int not null default 80 check (pass_pct between 0 and 100),
  checklist jsonb not null default '[]',  -- ["Skill 1", "Skill 2"]; empty = lesson-only
  stores text[] not null default array['Baton Rouge','Prairieville','Veterans'],
  station_id uuid references public.stations(id) on delete set null,   -- signing off also clears this station
  station_part text check (station_part in ('shift','opening','closing')),
  due_days int not null default 14 check (due_days between 1 and 120),
  status text not null default 'draft' check (status in ('draft','published')),
  sort int not null default 0,
  updated_name text not null default '',
  updated_at timestamptz not null default now(),
  starter_key text unique
);
alter table public.training_modules enable row level security;
drop policy if exists "see modules" on public.training_modules;
create policy "see modules" on public.training_modules for select to authenticated
  using (public.is_approved() and (status = 'published' or public.has_perm('training.manage') or public.has_perm('training.edit')));

create table if not exists public.training_assignments (
  id uuid primary key,
  module_id uuid not null references public.training_modules(id) on delete cascade,
  employee_id uuid not null references public.profiles(id) on delete cascade,
  employee_name text not null default '',
  store text not null check (store in ('Baton Rouge','Prairieville','Veterans')),
  due_date date,
  status text not null default 'assigned' check (status in ('assigned','in_progress','ready','signed_off')),
  lesson_done_at timestamptz,
  quiz_score int,
  practiced jsonb not null default '{}',   -- {"0": {"by":"Name","at":"..."}, ...} per checklist item
  return_note text not null default '',
  returned_name text not null default '',
  signed_off_by uuid,
  signed_off_name text not null default '',
  signed_off_at timestamptz,
  signoff_note text not null default '',
  assigned_by uuid,
  assigned_name text not null default '',
  assigned_at timestamptz not null default now(),
  reminded_on date
);
create index if not exists training_assignments_emp on public.training_assignments (employee_id);
create index if not exists training_assignments_store on public.training_assignments (store, status);
create unique index if not exists training_assignments_open on public.training_assignments (module_id, employee_id) where status <> 'signed_off';
alter table public.training_assignments enable row level security;
drop policy if exists "see assignments" on public.training_assignments;
create policy "see assignments" on public.training_assignments for select to authenticated
  using (employee_id = auth.uid() or (public.has_perm('training.manage') and public.perf_can_at(employee_id, store)));

create table if not exists public.training_practice (
  id uuid primary key,
  assignment_id uuid not null references public.training_assignments(id) on delete cascade,
  by_id uuid, by_name text not null default '',
  items int[] not null default '{}',
  note text not null default '' check (length(note) <= 500),
  kind text not null default 'practice' check (kind in ('practice','returned','signed_off','lesson','assigned','ready')),
  created_at timestamptz not null default now()
);
alter table public.training_practice enable row level security;
drop policy if exists "see practice" on public.training_practice;
create policy "see practice" on public.training_practice for select to authenticated
  using (exists (select 1 from public.training_assignments a where a.id = assignment_id));   -- assignment rules decide

create table if not exists public.training_settings (id int primary key default 1 check (id = 1), reminders boolean not null default false);
insert into public.training_settings (id) values (1) on conflict do nothing;
alter table public.training_settings enable row level security;
drop policy if exists "see training settings" on public.training_settings;
create policy "see training settings" on public.training_settings for select to authenticated using (public.is_approved());

-- Photos for lessons: private bucket, any approved user can view, training.edit can upload.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('training-media', 'training-media', false, 5242880, array['image/jpeg','image/png','image/webp'])
on conflict (id) do nothing;
drop policy if exists "view training media" on storage.objects;
create policy "view training media" on storage.objects for select to authenticated
  using (bucket_id = 'training-media' and public.is_approved());
drop policy if exists "upload training media" on storage.objects;
create policy "upload training media" on storage.objects for insert to authenticated
  with check (bucket_id = 'training-media' and public.has_perm('training.edit'));

-- ---------- Editing modules ----------
create or replace function public.training_save_module(p_id uuid, p_area text, p_title text, p_lesson text, p_media jsonb,
  p_quiz jsonb, p_pass int, p_checklist jsonb, p_stores text[], p_station uuid, p_part text, p_due int, p_status text)
returns uuid language plpgsql security definer set search_path = public as $$
declare nid uuid := coalesce(p_id, gen_random_uuid()); was text;
begin
  if not public.has_perm('training.edit') then raise exception 'not allowed'; end if;
  if length(btrim(coalesce(p_title,''))) = 0 then raise exception 'Add a title.'; end if;
  if p_status not in ('draft','published') then raise exception 'bad value'; end if;
  if coalesce(array_length(p_stores,1),0) = 0 then raise exception 'Pick at least one store.'; end if;
  if jsonb_typeof(coalesce(p_quiz,'[]')) <> 'array' or jsonb_typeof(coalesce(p_checklist,'[]')) <> 'array' or jsonb_typeof(coalesce(p_media,'[]')) <> 'array' then
    raise exception 'bad value';
  end if;
  if exists (select 1 from jsonb_array_elements(coalesce(p_quiz,'[]')) q
             where jsonb_array_length(coalesce(q->'options','[]')) < 2 or (q->>'answer')::int not between 0 and jsonb_array_length(q->'options') - 1) then
    raise exception 'Each quiz question needs at least two answers and one marked correct.';
  end if;
  select status into was from public.training_modules where id = p_id;
  insert into public.training_modules (id, area, title, lesson, media, quiz, pass_pct, checklist, stores, station_id, station_part, due_days, status, updated_name, updated_at, sort)
  values (nid, p_area, btrim(p_title), coalesce(p_lesson,''), coalesce(p_media,'[]'), coalesce(p_quiz,'[]'), coalesce(p_pass,80),
          coalesce(p_checklist,'[]'), p_stores, p_station, case when p_station is null then null else coalesce(p_part,'shift') end,
          coalesce(p_due,14), p_status, public.my_name(), now(), coalesce((select max(sort) from public.training_modules), 0) + 1)
  on conflict (id) do update set area = excluded.area, title = excluded.title, lesson = excluded.lesson, media = excluded.media,
    quiz = excluded.quiz, pass_pct = excluded.pass_pct, checklist = excluded.checklist, stores = excluded.stores,
    station_id = excluded.station_id, station_part = excluded.station_part, due_days = excluded.due_days, status = excluded.status,
    updated_name = excluded.updated_name, updated_at = excluded.updated_at;
  if was is distinct from p_status then
    perform public.audit(case when p_status = 'published' then 'training module published' else 'training module set to draft' end, null, btrim(p_title), '{}'::jsonb);
  end if;
  return nid;
end $$;

create or replace function public.training_set_reminders(p_on boolean)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.has_perm('training.edit') then raise exception 'not allowed'; end if;
  update public.training_settings set reminders = p_on where id = 1;
  perform public.audit(case when p_on then 'training reminders on' else 'training reminders off' end, null, '', '{}'::jsonb);
end $$;

-- ---------- Assigning and working through a module ----------
create or replace function public.training_assign(p_id uuid, p_module uuid, p_employee uuid, p_store text, p_due date)
returns void language plpgsql security definer set search_path = public as $$
declare m public.training_modules; e public.profiles;
begin
  if exists (select 1 from public.training_assignments where id = p_id) then return; end if;   -- second tap
  select * into m from public.training_modules where id = p_module;
  if m.id is null or m.status <> 'published' then raise exception 'Publish this module before assigning it.'; end if;
  if not (public.has_perm('training.manage') and public.perf_can_at(p_employee, p_store)) then raise exception 'not allowed'; end if;
  if not (p_store = any (m.stores)) then raise exception '% isn''t used at %.', m.title, p_store; end if;
  if exists (select 1 from public.training_assignments where module_id = p_module and employee_id = p_employee and status <> 'signed_off') then
    raise exception 'They already have this module assigned.';
  end if;
  select * into e from public.profiles where id = p_employee;
  insert into public.training_assignments (id, module_id, employee_id, employee_name, store, due_date, assigned_by, assigned_name)
  values (p_id, p_module, p_employee, e.full_name, p_store, coalesce(p_due, public.store_today() + m.due_days), auth.uid(), public.my_name());
  insert into public.training_practice (id, assignment_id, by_id, by_name, kind) values (gen_random_uuid(), p_id, auth.uid(), public.my_name(), 'assigned');
  perform public.perf_push(array[p_employee], '🎓 New training: ' || m.title,
    'Assigned by ' || public.my_name() || '. Due ' || to_char(coalesce(p_due, public.store_today() + m.due_days), 'Dy Mon FMDD') || '.', '#training', 'tr-' || p_id);
end $$;

-- Employee finishes the lesson (and quiz). p_answers: chosen option index per question.
create or replace function public.training_finish_lesson(p_id uuid, p_answers int[])
returns jsonb language plpgsql security definer set search_path = public as $$
declare a public.training_assignments; m public.training_modules; n int; right_n int := 0; pct int; i int;
begin
  select * into a from public.training_assignments where id = p_id and employee_id = auth.uid();
  if a.id is null then raise exception 'not allowed'; end if;
  select * into m from public.training_modules where id = a.module_id;
  if a.status = 'signed_off' then return jsonb_build_object('passed', true, 'score', a.quiz_score); end if;
  n := jsonb_array_length(m.quiz);
  if n > 0 then
    for i in 0 .. n - 1 loop
      if coalesce(p_answers[i + 1], -1) = (m.quiz->i->>'answer')::int then right_n := right_n + 1; end if;
    end loop;
    pct := round(100.0 * right_n / n);
    if pct < m.pass_pct then
      update public.training_assignments set quiz_score = pct, status = case when status = 'assigned' then 'in_progress' else status end where id = p_id;
      return jsonb_build_object('passed', false, 'score', pct, 'right', right_n, 'total', n, 'need', m.pass_pct);
    end if;
  end if;
  update public.training_assignments set lesson_done_at = coalesce(lesson_done_at, now()), quiz_score = pct,
    status = case when jsonb_array_length(m.checklist) = 0 then 'signed_off' else case when status = 'ready' then 'ready' else 'in_progress' end end,
    signed_off_at = case when jsonb_array_length(m.checklist) = 0 then now() else signed_off_at end,
    signed_off_name = case when jsonb_array_length(m.checklist) = 0 then 'Completed lesson' else signed_off_name end
  where id = p_id;
  insert into public.training_practice (id, assignment_id, by_id, by_name, kind, note)
  values (gen_random_uuid(), p_id, auth.uid(), public.my_name(), 'lesson', case when n > 0 then 'Quiz ' || pct || '%' else '' end);
  return jsonb_build_object('passed', true, 'score', pct, 'right', right_n, 'total', n, 'complete', jsonb_array_length(m.checklist) = 0);
end $$;

-- Trainer records hands-on practice on some checklist items.
create or replace function public.training_practice_add(p_id uuid, p_assignment uuid, p_items int[], p_note text)
returns void language plpgsql security definer set search_path = public as $$
declare a public.training_assignments; it int; pr jsonb;
begin
  if exists (select 1 from public.training_practice where id = p_id) then return; end if;
  select * into a from public.training_assignments where id = p_assignment;
  if a.id is null or not (public.has_perm('training.manage') and public.perf_can_at(a.employee_id, a.store)) then raise exception 'not allowed'; end if;
  if a.status = 'signed_off' then raise exception 'This module is already signed off.'; end if;
  if coalesce(array_length(p_items,1),0) = 0 and length(btrim(coalesce(p_note,''))) = 0 then raise exception 'Tick what they practiced or add a note.'; end if;
  pr := a.practiced;
  foreach it in array coalesce(p_items,'{}') loop
    pr := pr || jsonb_build_object(it::text, jsonb_build_object('by', public.my_name(), 'at', now()));
  end loop;
  update public.training_assignments set practiced = pr, status = case when status = 'assigned' then 'in_progress' else status end where id = p_assignment;
  insert into public.training_practice (id, assignment_id, by_id, by_name, items, note, kind)
  values (p_id, p_assignment, auth.uid(), public.my_name(), coalesce(p_items,'{}'), left(coalesce(btrim(p_note),''), 500), 'practice');
end $$;

-- Employee (or a trainer) says they're ready to be checked off.
create or replace function public.training_ready(p_assignment uuid)
returns void language plpgsql security definer set search_path = public as $$
declare a public.training_assignments; m public.training_modules;
begin
  select * into a from public.training_assignments where id = p_assignment;
  if a.id is null or not (a.employee_id = auth.uid() or (public.has_perm('training.manage') and public.perf_can_at(a.employee_id, a.store))) then raise exception 'not allowed'; end if;
  select * into m from public.training_modules where id = a.module_id;
  if a.status in ('ready','signed_off') then return; end if;
  if a.lesson_done_at is null and (m.lesson <> '' or jsonb_array_length(m.quiz) > 0) then raise exception 'Finish the lesson first.'; end if;
  update public.training_assignments set status = 'ready' where id = p_assignment;
  insert into public.training_practice (id, assignment_id, by_id, by_name, kind) values (gen_random_uuid(), p_assignment, auth.uid(), public.my_name(), 'ready');
  perform public.perf_push(public.perf_managers(a.employee_id, a.store), '🎓 Ready for checkoff · ' || a.employee_name, m.title, '#training', 'trready-' || a.id);
end $$;

-- Manager signs off (after watching them do it on their own) or returns it with a note.
create or replace function public.training_decide(p_assignment uuid, p_decision text, p_note text)
returns void language plpgsql security definer set search_path = public as $$
declare a public.training_assignments; m public.training_modules;
begin
  select * into a from public.training_assignments where id = p_assignment;
  if a.id is null or not (public.has_perm('training.manage') and public.perf_can_at(a.employee_id, a.store)) then raise exception 'not allowed'; end if;
  select * into m from public.training_modules where id = a.module_id;
  if p_decision = 'signoff' then
    if a.status = 'signed_off' then return; end if;   -- second tap
    if a.lesson_done_at is null and (m.lesson <> '' or jsonb_array_length(m.quiz) > 0) then raise exception 'They need to finish the lesson first.'; end if;
    update public.training_assignments set status = 'signed_off', signed_off_by = auth.uid(), signed_off_name = public.my_name(),
      signed_off_at = now(), signoff_note = left(coalesce(btrim(p_note),''), 300), return_note = '' where id = p_assignment;
    insert into public.training_practice (id, assignment_id, by_id, by_name, kind, note) values (gen_random_uuid(), p_assignment, auth.uid(), public.my_name(), 'signed_off', left(coalesce(btrim(p_note),''), 500));
    if m.station_id is not null then   -- clears them on the linked station in My Performance too
      perform public.set_training(a.employee_id, m.station_id, coalesce(m.station_part,'shift'), 'signed_off', 'Training module: ' || m.title);
    end if;
    perform public.audit('training signed off', a.employee_id, a.employee_name, jsonb_build_object('store', a.store, 'module', m.title));
    perform public.perf_push(array[a.employee_id], '✅ Signed off: ' || m.title, 'From ' || public.my_name() || '.', '#training', 'trdone-' || a.id);
  elsif p_decision = 'return' then
    if length(btrim(coalesce(p_note,''))) = 0 then raise exception 'Say what they should work on.'; end if;
    if a.status = 'signed_off' then raise exception 'This module is already signed off.'; end if;
    update public.training_assignments set status = 'in_progress', return_note = left(btrim(p_note), 300), returned_name = public.my_name() where id = p_assignment;
    insert into public.training_practice (id, assignment_id, by_id, by_name, kind, note) values (gen_random_uuid(), p_assignment, auth.uid(), public.my_name(), 'returned', left(btrim(p_note), 500));
    perform public.perf_push(array[a.employee_id], '🎓 More practice: ' || m.title, btrim(p_note), '#training', 'trret-' || a.id);
  else raise exception 'bad value';
  end if;
end $$;

create or replace function public.training_cancel(p_assignment uuid)
returns void language plpgsql security definer set search_path = public as $$
declare a public.training_assignments;
begin
  select * into a from public.training_assignments where id = p_assignment;
  if a.id is null or not (public.has_perm('training.manage') and public.perf_can_at(a.employee_id, a.store)) then raise exception 'not allowed'; end if;
  if a.status = 'signed_off' then raise exception 'Signed-off training stays on their record.'; end if;
  delete from public.training_assignments where id = p_assignment;
  perform public.audit('training unassigned', a.employee_id, a.employee_name, jsonb_build_object('store', a.store));
end $$;

-- ---------- Reminders (only when turned on) ----------
create or replace function public.training_reminders()
returns void language plpgsql security definer set search_path = public as $$
declare x record;
begin
  if not (select reminders from public.training_settings where id = 1) then return; end if;
  for x in
    select a.*, m.title from public.training_assignments a join public.training_modules m on m.id = a.module_id
    where a.status in ('assigned','in_progress') and m.status = 'published' and a.due_date is not null
      and a.due_date <= public.store_today() + 2 and a.reminded_on is distinct from public.store_today()
  loop
    update public.training_assignments set reminded_on = public.store_today() where id = x.id;
    perform public.push_send(array[x.employee_id],
      case when x.due_date < public.store_today() then '🎓 Training overdue: ' else '🎓 Training due soon: ' end || x.title,
      'Due ' || to_char(x.due_date, 'Dy Mon FMDD') || case when x.return_note <> '' then '. Work on: ' || x.return_note else '.' end,
      '#training', 'trrem-' || x.id);
  end loop;
end $$;
revoke execute on function public.training_reminders() from public, anon, authenticated;
do $$
begin
  create extension if not exists pg_cron;
  perform cron.unschedule(jobid) from cron.job where jobname = 'training-reminders';
  perform cron.schedule('training-reminders', '0 15 * * *', 'select public.training_reminders()');   -- 9 AM Central
exception when others then
  raise notice 'Training reminders not scheduled (%).', sqlerrm;
end $$;

-- Assignments with module titles, for me or (managers) a store.
create or replace function public.training_list(p_store text default null, p_employee uuid default null)
returns table (id uuid, module_id uuid, title text, area text, employee_id uuid, employee_name text, store text, due_date date, status text,
  lesson_done_at timestamptz, quiz_score int, practiced jsonb, return_note text, returned_name text, signed_off_name text, signed_off_at timestamptz,
  signoff_note text, assigned_name text, assigned_at timestamptz, checklist_n int)
language sql stable security definer set search_path = public as $$
  select a.id, a.module_id, m.title, m.area, a.employee_id, a.employee_name, a.store, a.due_date, a.status, a.lesson_done_at, a.quiz_score,
         a.practiced, a.return_note, a.returned_name, a.signed_off_name, a.signed_off_at, a.signoff_note, a.assigned_name, a.assigned_at,
         jsonb_array_length(m.checklist)
  from public.training_assignments a join public.training_modules m on m.id = a.module_id
  where (p_employee is null and p_store is null and a.employee_id = auth.uid())
     or (p_employee is not null and (p_employee = auth.uid() and a.employee_id = auth.uid()
          or a.employee_id = p_employee and public.has_perm('training.manage') and public.perf_can_at(a.employee_id, a.store)))
     or (p_store is not null and p_employee is null and a.store = p_store and public.has_perm('training.manage') and public.perf_can_at(a.employee_id, a.store))
  order by case a.status when 'ready' then 0 when 'in_progress' then 1 when 'assigned' then 2 else 3 end, a.due_date nulls last, m.sort;
$$;
create or replace function public.training_log(p_assignment uuid)
returns setof public.training_practice language sql stable security definer set search_path = public as $$
  select p.* from public.training_practice p join public.training_assignments a on a.id = p.assignment_id
  where p.assignment_id = p_assignment
    and (a.employee_id = auth.uid() or (public.has_perm('training.manage') and public.perf_can_at(a.employee_id, a.store)))
  order by p.created_at desc;
$$;

do $$
declare f text;
begin
  foreach f in array array['training_save_module(uuid,text,text,text,jsonb,jsonb,integer,jsonb,text[],uuid,text,integer,text)',
    'training_set_reminders(boolean)','training_assign(uuid,uuid,uuid,text,date)','training_finish_lesson(uuid,integer[])',
    'training_practice_add(uuid,uuid,integer[],text)','training_ready(uuid)','training_decide(uuid,text,text)','training_cancel(uuid)',
    'training_list(text,uuid)','training_log(uuid)'] loop
    execute format('revoke execute on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;
grant select on public.training_modules, public.training_assignments, public.training_practice, public.training_settings to authenticated;

-- ---------- Starter modules (drafts; edit and publish when ready) ----------
insert into public.training_modules (starter_key, area, title, lesson, checklist, quiz, sort, status, updated_name) values
 ('nh-first-shift','new_hire','First-shift expectations',
  E'Welcome to Atomic Burger!\n\n• Arrive 5 minutes early, in full uniform, hair tied back, hat on.\n• Phones stay in your bag or locker during your shift.\n• Wash your hands when you start and every time you change tasks.\n• [Add store procedure here: where to put your things, where to find the manager on duty]',
  '[]','[{"q":"When should you arrive for your shift?","options":["Right at my start time","5 minutes early, ready to work","Whenever the manager texts me"],"answer":1}]',1,'draft','Starter'),
 ('nh-clock','new_hire','Clocking in and out',
  E'• Clock in in Homebase only when you''re in uniform and ready to work.\n• Take breaks when your manager tells you, and clock out for them.\n• Never clock in or out for someone else.\n• [Add store procedure here: which device to use, what to do if you forget]',
  '[]','[{"q":"Can you clock in for a coworker who is running late?","options":["Yes, if they ask","No, never"],"answer":1}]',2,'draft','Starter'),
 ('nh-guest','new_hire','Guest service basics',
  E'• Greet every guest within 5 seconds: "Welcome to Atomic Burger!"\n• Smile, make eye contact, and repeat the order back.\n• If something is wrong, apologize, fix it fast, and tell your manager.\n• [Add store procedure here: your greeting and closing lines]',
  '["Greets guests within 5 seconds","Repeats orders back correctly","Hands off a guest issue to the manager"]','[]',3,'draft','Starter'),
 ('nh-help','new_hire','Who to ask for help',
  E'• The manager on duty is your first stop for anything: questions, problems, safety.\n• Use Messages in this app to reach a manager when you''re not on shift.\n• Report injuries, spills and broken equipment right away.\n• [Add store procedure here: manager phone numbers, emergency steps]',
  '[]','[]',4,'draft','Starter'),
 ('foh-register','foh','Register and Toast',
  E'• Signing in to Toast, ringing up combos and modifiers, applying discounts with manager approval.\n• Cash handling: count back change, never leave the drawer open.\n• [Add station instructions here]',
  '["Rings up a combo with modifiers","Takes cash and counts back change","Splits a check","Voids an item with manager approval"]','[]',10,'draft','Starter'),
 ('foh-drive','foh','Drive-thru',
  E'• Headset greeting, upsell, repeat the order, total.\n• Window: confirm the order, hand off food bag-first, drinks second.\n• [Add station instructions here: speed targets]',
  '["Uses the headset greeting","Repeats the order and total","Checks the bag against the ticket","Keeps the line moving at rush"]','[]',11,'draft','Starter'),
 ('foh-shakes','foh','Shake station',
  E'• Recipes and cup sizes, mix-ins (chocolate chips, Oreos, strawberry, marshmallow, chocolate).\n• Cleaning the shake machine.\n• [Add station instructions here]',
  '["Makes each shake to recipe","Adds mix-ins correctly","Cleans and sanitizes the machine"]','[]',12,'draft','Starter'),
 ('foh-accuracy','foh','Order accuracy',
  E'• Read every ticket, check modifiers, check sauces and drinks before handing off.\n• [Add station instructions here]',
  '["Checks every bag against the ticket","Catches a missing modifier","Adds the right sauces and napkins"]','[]',13,'draft','Starter'),
 ('foh-stock','foh','FOH stocking',
  E'• Cups, lids, straws, sauces, napkins, bags: stock to par before rushes.\n• [Add station instructions here: par levels]',
  '["Stocks the front to par","Rotates product (first in, first out)"]','[]',14,'draft','Starter'),
 ('foh-open-close','foh','FOH opening and closing',
  E'• Opening: counts, stocking, Toast and drive-thru ready.\n• Closing: clean, restock, wipe and sanitize, shake machine, floors.\n• [Add store procedure here: the store''s opening and closing checklist]',
  '["Completes the FOH opening checklist","Completes the FOH closing checklist"]','[]',15,'draft','Starter'),
 ('boh-fries','boh','Fries',
  E'• Drop times, shaking, salting, holding times.\n• Oil safety.\n• [Add station instructions here]',
  '["Drops and pulls fries on time","Salts and holds correctly","Follows fryer safety"]','[]',20,'draft','Starter'),
 ('boh-grill','boh','Grill',
  E'• Patty cook times and temps, smashing, seasoning, cleaning the flat top.\n• [Add station instructions here]',
  '["Cooks patties to temp","Keeps the grill clean during service","Calls out times"]','[]',21,'draft','Starter'),
 ('boh-builds','boh','Burger builds',
  E'• Build order for every burger on the menu, AB sauce portions.\n• [Add station instructions here: build cards]',
  '["Builds each menu burger correctly","Portions AB sauce correctly","Handles allergy and special requests"]','[]',22,'draft','Starter'),
 ('boh-prep','boh','BOH prep',
  E'• Lettuce (AM), tomatoes, pickles, onions, mayo checks (PM), labeling and dating.\n• [Add station instructions here: prep amounts]',
  '["Preps lettuce to standard","Labels and dates everything","Records prep in the app"]','[]',23,'draft','Starter'),
 ('boh-assembly','boh','Order assembly',
  E'• Matching items to tickets, wrapping, bagging, expo call-outs.\n• [Add station instructions here]',
  '["Assembles orders to the ticket","Wraps and bags correctly"]','[]',24,'draft','Starter'),
 ('boh-open-close','boh','BOH opening and closing',
  E'• Opening: equipment on, temps, prep.\n• Closing: fryer filter, grill clean, floors, storage.\n• [Add store procedure here: the store''s opening and closing checklist]',
  '["Completes the BOH opening checklist","Completes the BOH closing checklist"]','[]',25,'draft','Starter'),
 ('sm-run','shift_mgr','Running a shift',
  E'• Deployment, breaks, rush plans, keeping the line moving.\n• [Add store procedure here]',
  '["Deploys the crew for a rush","Runs a shift start to finish"]','[]',30,'draft','Starter'),
 ('sm-labor','shift_mgr','Labor and breaks',
  E'• Watching labor against sales, cutting at the right time, scheduling breaks.\n• [Add store procedure here: labor targets]',
  '["Sends people home on time","Schedules breaks correctly"]','[]',31,'draft','Starter'),
 ('sm-guest','shift_mgr','Guest issues',
  E'• Listen, apologize, solve, follow up. When to comp and how to log it.\n• [Add store procedure here: comp limits]',
  '["Handles a guest complaint calmly","Logs the issue in the shift report"]','[]',32,'draft','Starter'),
 ('sm-verify','shift_mgr','Verifying checklists',
  E'• Using the close-out review in this app: verify finished work, mark what needs correcting, excuse or hand off.\n• [Add store procedure here]',
  '["Verifies a closing checklist","Marks a correction with a clear note"]','[]',33,'draft','Starter'),
 ('sm-reports','shift_mgr','Shift reports and work orders',
  E'• Submitting the AM/PM shift report before you leave, sending work orders for equipment and supplies.\n• [Add store procedure here]',
  '["Submits a complete shift report","Submits a work order with photos"]','[]',34,'draft','Starter'),
 ('sm-coach','shift_mgr','Coaching crew',
  E'• Giving specific feedback, logging notes and quality checks, recognizing with Gold Stars.\n• [Add store procedure here]',
  '["Gives specific, kind feedback","Logs a note or quality check","Awards a Gold Star with a reason"]','[]',35,'draft','Starter')
on conflict (starter_key) do nothing;
