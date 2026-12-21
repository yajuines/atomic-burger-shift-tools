-- Atomic Burger Team: Training Academy (FOH learning path, certifications, videos, 90% quizzes).
-- Run AFTER training_modules.sql. Safe to run again: Academy modules are only added if they aren't there yet,
-- and nothing already saved (modules, assignments, sign-offs) is removed.
--
-- What this adds on top of Training
--   phase / phase_sort  groups modules into the 12-phase Academy learning path (empty = not part of the path)
--   cert                marks a module as a station certification (shows on Certifications)
--   90% to pass         every knowledge check now needs at least 90%
--   videos              lesson videos can be uploaded to the private training-media bucket (mp4, mov, webm, up to 50 MB)
--   self-start          crew can start any published Academy module for their own store from the Module library
--   reminders           the daily 9 AM reminder also tells managers how many checkoffs are waiting for them
-- Who can see what is unchanged: crew see only their own records, managers see people below them at their
-- stores (perf_can_at), and the Owner and GMs cover every store.

alter table public.training_modules add column if not exists phase text check (phase is null or length(btrim(phase)) between 1 and 60);
alter table public.training_modules add column if not exists phase_sort int not null default 0;
alter table public.training_modules add column if not exists cert boolean not null default false;
alter table public.training_assignments add column if not exists mgr_reminded_on date;

-- ---------- 90% passing score ----------
update public.training_modules set pass_pct = 90 where pass_pct < 90;
alter table public.training_modules alter column pass_pct set default 90;
alter table public.training_modules drop constraint if exists training_modules_pass_90;
alter table public.training_modules add constraint training_modules_pass_90 check (pass_pct between 90 and 100);

-- ---------- Videos in the private training bucket ----------
update storage.buckets set file_size_limit = 52428800,
  allowed_mime_types = array['image/jpeg','image/png','image/webp','video/mp4','video/quicktime','video/webm']
where id = 'training-media';

-- ---------- Saving modules (adds phase, cert; enforces 90%) ----------
drop function if exists public.training_save_module(uuid,text,text,text,jsonb,jsonb,integer,jsonb,text[],uuid,text,integer,text,text,boolean);
create or replace function public.training_save_module(p_id uuid, p_area text, p_title text, p_lesson text, p_media jsonb,
  p_quiz jsonb, p_pass int, p_checklist jsonb, p_stores text[], p_station uuid, p_part text, p_due int, p_status text,
  p_phase text, p_cert boolean)
returns uuid language plpgsql security definer set search_path = public as $$
declare nid uuid; ph text := nullif(btrim(coalesce(p_phase,'')), ''); psort int;
begin
  if not public.has_perm('training.edit') then raise exception 'not allowed'; end if;
  if p_pass is not null and p_pass < 90 then raise exception 'The passing score must be at least 90%%.'; end if;
  nid := public.training_save_module(p_id, p_area, p_title, p_lesson, p_media, p_quiz, greatest(coalesce(p_pass, 90), 90),
    p_checklist, p_stores, p_station, p_part, p_due, p_status);
  select coalesce((select phase_sort from public.training_modules where phase = ph and id <> nid limit 1),
                  (select coalesce(max(phase_sort), 0) + 1 from public.training_modules)) into psort;
  update public.training_modules set phase = ph, phase_sort = case when ph is null then 0 else psort end,
    cert = coalesce(p_cert, false) where id = nid;
  return nid;
end $$;

-- The original 13-argument version stays callable (older open apps), but can no longer save below 90%.
create or replace function public.training_pass_floor()
returns trigger language plpgsql as $$
begin
  if new.pass_pct < 90 then new.pass_pct := 90; end if;
  return new;
end $$;
drop trigger if exists training_pass_floor on public.training_modules;
create trigger training_pass_floor before insert or update of pass_pct on public.training_modules
  for each row execute function public.training_pass_floor();

-- ---------- Crew start a published module themselves ----------
create or replace function public.training_start(p_id uuid, p_module uuid, p_store text)
returns uuid language plpgsql security definer set search_path = public as $$
declare m public.training_modules; existing uuid;
begin
  if exists (select 1 from public.training_assignments where id = p_id) then return p_id; end if;   -- second tap
  select id into existing from public.training_assignments where module_id = p_module and employee_id = auth.uid() order by (status <> 'signed_off') desc, assigned_at desc limit 1;
  if existing is not null then return existing; end if;
  select * into m from public.training_modules where id = p_module;
  if m.id is null or m.status <> 'published' then raise exception 'This module isn''t published yet.'; end if;
  if not (public.is_approved() and public.user_can_store(auth.uid(), p_store)) then raise exception 'not allowed'; end if;
  if not (p_store = any (m.stores)) then raise exception '% isn''t used at %.', m.title, p_store; end if;
  insert into public.training_assignments (id, module_id, employee_id, employee_name, store, due_date, assigned_by, assigned_name, status)
  values (p_id, p_module, auth.uid(), public.my_name(), p_store, public.store_today() + m.due_days, auth.uid(), 'Self-started', 'in_progress');
  insert into public.training_practice (id, assignment_id, by_id, by_name, kind, note)
  values (gen_random_uuid(), p_id, auth.uid(), public.my_name(), 'assigned', 'Started from the Module library');
  return p_id;
end $$;

-- ---------- Academy progress for managers (people they can review at a store) ----------
create or replace function public.training_academy_team(p_store text)
returns table (employee_id uuid, full_name text, role text, done int, ready int, open int, certs int, total int)
language sql stable security definer set search_path = public as $$
  with mods as (select id, cert from public.training_modules where phase is not null and status = 'published' and p_store = any (stores))
  select p.id, p.full_name, p.role,
    (select count(*) from public.training_assignments a join mods on mods.id = a.module_id where a.employee_id = p.id and a.status = 'signed_off')::int,
    (select count(*) from public.training_assignments a join mods on mods.id = a.module_id where a.employee_id = p.id and a.status = 'ready')::int,
    (select count(*) from public.training_assignments a join mods on mods.id = a.module_id where a.employee_id = p.id and a.status in ('assigned','in_progress'))::int,
    (select count(*) from public.training_assignments a join mods on mods.id = a.module_id where a.employee_id = p.id and a.status = 'signed_off' and mods.cert)::int,
    (select count(*) from mods)::int
  from public.profiles p
  where public.has_perm('training.manage') and p.status = 'active' and public.perf_can_at(p.id, p_store)
  order by p.full_name;
$$;

-- ---------- Reminders: outstanding training (crew) + waiting checkoffs (managers) ----------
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
  -- One nudge per manager per day with the number of people waiting for a checkoff at their stores.
  for x in
    select mgr, count(*)::int n, string_agg(distinct store, ' & ') stores
    from (select unnest(public.perf_managers(a.employee_id, a.store)) mgr, a.store
          from public.training_assignments a join public.training_modules m on m.id = a.module_id
          where a.status = 'ready' and m.status = 'published' and a.mgr_reminded_on is distinct from public.store_today()) q
    where mgr is not null group by mgr
  loop
    perform public.push_send(array[x.mgr], '🎓 ' || x.n || ' training checkoff' || case when x.n > 1 then 's' else '' end || ' waiting',
      x.stores || ': open Training → Team to approve or return.', '#training', 'trmgr-' || x.mgr);
  end loop;
  update public.training_assignments set mgr_reminded_on = public.store_today() where status = 'ready';
end $$;
revoke execute on function public.training_reminders() from public, anon, authenticated;

-- You asked for training and approval notifications, so reminders are turned on here (Training → Modules can turn them off).
update public.training_settings set reminders = true where id = 1;

do $$
declare f text;
begin
  foreach f in array array['training_save_module(uuid,text,text,text,jsonb,jsonb,integer,jsonb,text[],uuid,text,integer,text,text,boolean)',
    'training_start(uuid,uuid,text)','training_academy_team(text)'] loop
    execute format('revoke execute on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;

-- ---------- Academy curriculum (drafts; add your procedures, photos, videos and quizzes, then publish) ----------
-- Lesson modules complete after the lesson (and quiz). Certification / evaluation modules have a hands-on
-- checklist, so the employee taps "I'm ready for checkoff" and a manager approves or returns it.
do $$
declare
  cur jsonb := $j$[
  ["Orientation & expectations","Welcome to Atomic Burger|Company culture, mission and expectations;Employee Handbook|Workplace policies and responsibilities;Uniform & Appearance|Dress code, hygiene and appearance;Attendance & Punctuality|Call-outs, running late and attendance points;Using the Atomic Burger App|Announcements, tasks and communication;Workplace Conduct|Teamwork, phone usage and professionalism;Restaurant Tour|Workstations, storage and emergency exits"],
  ["Food safety & sanitation","Personal Hygiene|Handwashing, glove usage and illness reporting;Food Safety Fundamentals|Food handling, cross-contamination and temperature awareness;Cleaning & Sanitizing|Approved chemicals, sanitation and test strips;Food Allergies|Cross-contact prevention and escalation;Workplace Safety|Spills, injuries and emergencies;Clean, Pretty & Kind (CPK)|Restaurant standards"],
  ["Menu knowledge","Burger Knowledge|Ingredients and modifications;Chicken & Other Menu Items|Product knowledge and standards;Sides & Fries|Options, portions and packaging;Shake Knowledge|Flavors, ingredients and modifications;Beverages|Drink sizes, refills and kids' cups;Sauces & Condiments|Sauce options and serving standards;Menu Modifications|Substitutions and add-ons;Promotions & Discounts|Offers and authorization;Complete Menu Assessment|Comprehensive menu assessment"],
  ["Customer service","Welcoming Guests|Greetings, body language and first impressions;Order Taking|Accuracy, communication and confirmation;Upselling|Recommend combos, shakes and add-ons;Guest Communication|Professional language and positive interactions;Handling Complaints|Listening and escalating concerns;Order Errors|Reporting and correcting errors;Difficult Customers|Professional conduct during difficult interactions;Guest Recovery|Restoring guest satisfaction"],
  ["Cashier & Toast POS","Toast POS Introduction|Navigating the point-of-sale system;Entering Orders|Items, modifiers and instructions;Processing Payments|Approved payment methods;Cash Handling|Counting change and securing the drawer;Gift Cards|Selling and redeeming gift cards;Refunds & Voids|Procedures and manager authorization;Online & Delivery Orders|Processing incoming orders;Cashier Certification|Hands-on station assessment"],
  ["Drive-thru operations","Drive-Thru Introduction|Workstation roles and service flow;Headset Operations|Headset usage and communication;Drive-Thru Order Taking|Greeting, confirmation and accuracy;Drive-Thru Window|Payments and handoffs;HME Timer System|Understanding service metrics;Speed of Service|Six-minute average ticket-time goal;Rush Management|High-volume periods;Drive-Thru Certification|Hands-on station assessment"],
  ["Shake station","Shake Station Setup|Equipment, ingredients and organization;Signature Shake Recipes|Approved recipes and preparation;Shake Presentation|Appearance and consistency;Shake Station Prep|Ingredients and preparation;Equipment Operations|Approved ice cream machine procedures;Shake Station Cleaning|Equipment cleaning and sanitation;Shake Station Certification|Hands-on station assessment"],
  ["FOH preparation","Produce Preparation|Lettuce, tomatoes, onions and pickles;Sauce Preparation|Portioning and storage;Labeling & Dating|Identification and expiration procedures;FIFO & Product Rotation|Product rotation and storage;Prep Levels & Par Sheets|Determining required quantities;Waste Management|Reporting and preventing waste;Restocking Procedures|Maintaining stocked workstations;FOH Prep Certification|Hands-on station assessment"],
  ["Expo & order fulfillment","Expo Responsibilities|Coordinating completed orders;Order Accuracy|Verifying every item;Food Presentation|Product quality standards;Dine-In Orders|Food delivery and guest interaction;To-Go Packaging|Packaging and condiments;Delivery Order Packaging|Verification and driver handoff;Kitchen Communication|Missing items and special requests;Expo Certification|Hands-on station assessment"],
  ["Restaurant maintenance","Dining Room Standards|Tables, floors and trash cans;Restroom Standards|Cleanliness and supplies;Drink & Sauce Station|Cleaning and stocking;Exterior Cleanliness|Parking lot, entrance and garden;Daily Cleaning Tasks|Shift cleaning responsibilities;Weekly & Monthly Cleaning|Deep-cleaning responsibilities;Task Completion in the App|Completing assigned tasks"],
  ["Opening & closing","FOH Opening Procedures|Preparing for business;Opening Stock Verification|Products and supplies;Shift Transition|Restocking and handoff;FOH Closing Procedures|Cleaning and securing stations;Closing Checklist|Verifying closing responsibilities;Opening & Closing Certification|Manager-verified assessment"],
  ["Final certification","FOH Final Knowledge Exam|Comprehensive written assessment;Customer Service Evaluation|Observed guest interactions;Speed & Accuracy Evaluation|Shift performance;Independent Shift Evaluation|Independent workstation performance;Final Manager Approval|Official FOH certification"]
  ]$j$;
  ph jsonb; item text; t text; d text; i int := 0; k int := 0; practical boolean; certm boolean; quiz jsonb;
begin
  for ph in select value from jsonb_array_elements(cur) loop
    i := i + 1;
    foreach item in array string_to_array(ph->>1, ';') loop
      k := k + 1;
      t := split_part(item, '|', 1); d := split_part(item, '|', 2);
      practical := t ~ '(Certification|Evaluation|Manager Approval)';
      certm := t ~ 'Certification$' or t = 'Final Manager Approval';
      quiz := case when t = 'Upselling' then
        '[{"q":"A guest orders a burger only. What is an appropriate way to upsell?","options":["Automatically add fries to the order","Ask if they would like to add fries or a shake","Insist they purchase a combo"],"answer":1}]'::jsonb
        else '[]'::jsonb end;
      insert into public.training_modules (starter_key, area, title, lesson, checklist, quiz, pass_pct, stores, status, updated_name, sort, phase, phase_sort, cert)
      values ('ta-' || lower(regexp_replace(t, '[^A-Za-z0-9]+', '-', 'g')), 'foh', t,
        d || E'.\n\n' || case when practical
          then E'This is a hands-on assessment. Practice each skill with a trainer, then tap "I''m ready for checkoff" so a manager can watch you and approve it.\n\n[Add assessment criteria here]'
          else E'• [Add approved Atomic Burger procedure here]\n• [Add photos or a video above]' end,
        case when practical then jsonb_build_array('Demonstrates every skill for ' || t || ' without help', 'Follows Atomic Burger standards and food safety') else '[]'::jsonb end,
        quiz, 90, array['Baton Rouge','Prairieville'], 'draft', 'Training Academy', 100 + k, ph->>0, i, certm)
      on conflict (starter_key) do nothing;
    end loop;
  end loop;
end $$;
