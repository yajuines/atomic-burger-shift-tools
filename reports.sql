-- Atomic Burger Team: shift reports.
-- Run AFTER schema.sql, roles.sql, rbac.sql and writeups.sql (notify.sql is optional). Safe to run again.
--
-- Shift Managers and up submit. Lead Managers and up review. Crew never see reports.
-- Everyone sees only their own stores. Nobody can edit or delete a submitted report;
-- the next manager marks handoff items handled, and that is recorded in the audit log.

insert into public.permissions (perm, label, sort) values
  ('reports.submit', 'Submit shift reports and see them for their stores', 34),
  ('reports.review', 'Review shift reports and dashboards for their stores', 36)
on conflict (perm) do update set label = excluded.label, sort = excluded.sort;
insert into public.role_permissions (role, perm) values
  ('owner','reports.submit'), ('owner','reports.review'),
  ('gm','reports.submit'), ('gm','reports.review'),
  ('lead_manager','reports.submit'), ('lead_manager','reports.review'),
  ('shift_manager','reports.submit')
on conflict do nothing;

create table if not exists public.shift_reports (
  id uuid primary key,                         -- made by the phone, so a double tap can't save twice
  store text not null check (store in ('Baton Rouge','Prairieville','Veterans')),
  business_date date not null,
  shift text not null check (shift in ('AM','PM')),
  submitted_by uuid not null default auth.uid(),
  submitted_name text not null default '',
  created_at timestamptz not null default now(),   -- submission time
  summary text not null check (length(btrim(summary)) between 1 and 2000),
  -- Each issue section is empty when the manager tapped None.
  staffing text check (length(staffing) <= 2000),
  guest_issues text check (length(guest_issues) <= 2000),
  equipment text check (length(equipment) <= 2000),
  handoff text check (length(handoff) <= 2000),
  needs_action boolean not null default false,     -- set by the server: true when there's a handoff
  photo_paths text[] not null default '{}' check (cardinality(photo_paths) <= 6),
  checklist jsonb not null default '{}'::jsonb,    -- for the store checklists, once added
  resolved_at timestamptz,
  resolved_by uuid,
  resolved_name text,
  resolve_note text
);
create index if not exists shift_reports_store_date on public.shift_reports (store, business_date desc, created_at desc);
create index if not exists shift_reports_date on public.shift_reports (business_date desc, created_at desc);
create index if not exists shift_reports_open on public.shift_reports (store) where needs_action and resolved_at is null;
alter table public.shift_reports enable row level security;

-- The server fills in who submitted and when, and starts every report unresolved.
create or replace function public.stamp_shift_report()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  new.submitted_by := auth.uid();
  new.submitted_name := coalesce((select full_name from public.profiles where id = auth.uid()), '');
  new.created_at := now();
  new.resolved_at := null; new.resolved_by := null; new.resolved_name := null; new.resolve_note := null;
  new.staffing := nullif(btrim(new.staffing), ''); new.guest_issues := nullif(btrim(new.guest_issues), '');
  new.equipment := nullif(btrim(new.equipment), ''); new.handoff := nullif(btrim(new.handoff), '');
  new.summary := btrim(new.summary);
  new.needs_action := new.handoff is not null;
  return new;
end $$;
drop trigger if exists stamp_shift_report on public.shift_reports;
create trigger stamp_shift_report before insert on public.shift_reports
  for each row execute function public.stamp_shift_report();

drop policy if exists "read shift reports" on public.shift_reports;
create policy "read shift reports" on public.shift_reports for select to authenticated
  using ((public.has_perm('reports.submit') or public.has_perm('reports.review')) and public.can_store(store));
drop policy if exists "submit shift reports" on public.shift_reports;
create policy "submit shift reports" on public.shift_reports for insert to authenticated
  with check (public.has_perm('reports.submit') and public.can_store(store)
              and business_date between public.store_today() - 1 and public.store_today());
revoke all on public.shift_reports from anon;
revoke update, delete on public.shift_reports from authenticated;
grant select, insert on public.shift_reports to authenticated;

-- The next manager marks an action item handled. Recorded in the audit log.
create or replace function public.resolve_shift_report(p_id uuid, p_note text)
returns void language plpgsql security definer set search_path = public as $$
declare r public.shift_reports;
begin
  select * into r from public.shift_reports where id = p_id;
  if r.id is null or not ((public.has_perm('reports.submit') or public.has_perm('reports.review')) and public.can_store(r.store)) then
    raise exception 'not allowed';
  end if;
  if not r.needs_action or r.resolved_at is not null then return; end if;  -- already handled: nothing to do
  update public.shift_reports set resolved_at = now(), resolved_by = auth.uid(),
    resolved_name = coalesce((select full_name from public.profiles where id = auth.uid()), ''),
    resolve_note = left(coalesce(p_note, ''), 1000)
  where id = p_id;
  perform public.audit('shift report handled', r.submitted_by, r.submitted_name, jsonb_build_object('report', p_id,
    'store', r.store, 'date', r.business_date, 'shift', r.shift, 'note', left(coalesce(p_note, ''), 200)));
end $$;
revoke execute on function public.resolve_shift_report(uuid,text) from public, anon;
grant execute on function public.resolve_shift_report(uuid,text) to authenticated;

-- Report photos live in their own private bucket: only report readers at that store see them.
-- Path: <store-slug>/<business_date>/<report_id>/<n>.jpg
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('report-photos', 'report-photos', false, 10485760, array['image/jpeg','image/png','image/webp','image/heic','image/heif'])
on conflict (id) do nothing;
drop policy if exists "upload report photos" on storage.objects;
create policy "upload report photos" on storage.objects for insert to authenticated
  with check (bucket_id = 'report-photos' and public.has_perm('reports.submit') and public.can_store_slug((storage.foldername(name))[1]));
drop policy if exists "view report photos" on storage.objects;
create policy "view report photos" on storage.objects for select to authenticated
  using (bucket_id = 'report-photos' and (public.has_perm('reports.submit') or public.has_perm('reports.review'))
         and public.can_store_slug((storage.foldername(name))[1]));

-- A report that needs action notifies the reviewers at that store (if notifications are set up).
create or replace function public.notify_shift_report()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if not new.needs_action or to_regprocedure('public.push_send(uuid[],text,text,text,text)') is null then return null; end if;
  perform public.push_send(
    array(select id from public.profiles p
          where p.status = 'active' and p.id <> new.submitted_by
            and (public.user_has_perm(p.id, 'reports.review') or public.user_has_perm(p.id, 'reports.submit'))
            and public.user_can_store(p.id, new.store)),
    'Shift report · ' || new.store, new.shift || ' shift report has a handoff for the next manager', '#reports', 'reports');
  return null;
end $$;
drop trigger if exists notify_shift_report on public.shift_reports;
create trigger notify_shift_report after insert on public.shift_reports
  for each row execute function public.notify_shift_report();
