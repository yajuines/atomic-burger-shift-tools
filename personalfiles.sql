-- Atomic Burger: personal employee files.
-- Run in Supabase > SQL Editor AFTER rbac.sql and writeups.sql. Safe to run more than once.
--
-- Each employee has one personal file: details (hire date, birthday, address, emergency contact,
-- pay rate, notes) and uploaded documents (photos, PDFs, Word files).
--
-- Who can open a file (enforced by the database, not just the website):
--   Owner:            everyone's file.
--   General Manager:  files for Lead Managers, Shift Managers, Crew and Commissary staff.
--                     Not their own, not another GM's, not an Owner's.
--   Everyone else:    no access, including to their own file.
-- This is tied to the role, not to a custom permission, so it can't be granted to anyone below GM.
-- Every save, upload and removal is recorded in the audit log.

create or replace function public.can_open_file(p_emp uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.profiles me, public.profiles p
    where me.id = auth.uid() and me.status = 'active' and p.id = p_emp
      and (me.role = 'owner'
           or (me.role = 'gm' and p.id <> me.id and public.rank_of(p.role) < public.rank_of('gm')))
  );
$$;

-- Same check, from a storage folder name (which is text and might not be a uuid).
create or replace function public.can_open_file_folder(p_folder text)
returns boolean language plpgsql stable security definer set search_path = public as $$
begin
  return public.can_open_file(p_folder::uuid);
exception when others then
  return false;
end $$;

-- ============ Details ============
create table if not exists public.employee_files (
  employee_id uuid primary key references public.profiles(id) on delete cascade,
  hire_date date,
  birth_date date,
  address text check (length(address) <= 400),
  emergency_name text check (length(emergency_name) <= 120),
  emergency_relation text check (length(emergency_relation) <= 60),
  emergency_phone text check (length(emergency_phone) <= 40),
  pay_rate text check (length(pay_rate) <= 60),
  notes text check (length(notes) <= 8000),
  updated_at timestamptz not null default now(),
  updated_by uuid,
  updated_by_name text not null default ''
);
alter table public.employee_files enable row level security;

drop policy if exists "read employee files" on public.employee_files;
create policy "read employee files" on public.employee_files for select to authenticated
  using (public.can_open_file(employee_id));

create or replace function public.save_employee_file(
  p_emp uuid, p_hire date, p_birth date, p_address text, p_em_name text, p_em_rel text, p_em_phone text,
  p_pay text, p_notes text)
returns void language plpgsql security definer set search_path = public as $$
declare nm text;
begin
  if not public.can_open_file(p_emp) then raise exception 'You can''t open this person''s file.'; end if;
  select full_name into nm from public.profiles where id = p_emp;
  insert into public.employee_files as f (employee_id, hire_date, birth_date, address, emergency_name, emergency_relation,
                                          emergency_phone, pay_rate, notes, updated_at, updated_by, updated_by_name)
  values (p_emp, p_hire, p_birth, nullif(trim(p_address),''), nullif(trim(p_em_name),''), nullif(trim(p_em_rel),''),
          nullif(trim(p_em_phone),''), nullif(trim(p_pay),''), nullif(trim(p_notes),''), now(), auth.uid(), public.my_name())
  on conflict (employee_id) do update set
    hire_date = excluded.hire_date, birth_date = excluded.birth_date, address = excluded.address,
    emergency_name = excluded.emergency_name, emergency_relation = excluded.emergency_relation,
    emergency_phone = excluded.emergency_phone, pay_rate = excluded.pay_rate, notes = excluded.notes,
    updated_at = now(), updated_by = auth.uid(), updated_by_name = public.my_name();
  perform public.audit('personal file updated', p_emp, nm, '{}'::jsonb);
end $$;

-- ============ Documents ============
create table if not exists public.employee_docs (
  id uuid primary key,                          -- made by the phone, so a double tap can't save twice
  employee_id uuid not null references public.profiles(id) on delete cascade,
  title text not null check (length(title) between 1 and 120),
  category text not null check (category in ('ID','Tax or payroll','Certification','Signed form','Write-up or note','Other')),
  path text not null,
  file_name text not null default '',
  mime text not null default '',
  size_bytes int not null default 0,
  uploaded_by uuid not null,
  uploaded_by_name text not null default '',
  created_at timestamptz not null default now()
);
create index if not exists employee_docs_emp on public.employee_docs (employee_id, created_at desc);
alter table public.employee_docs enable row level security;

drop policy if exists "read employee docs" on public.employee_docs;
create policy "read employee docs" on public.employee_docs for select to authenticated
  using (public.can_open_file(employee_id));

create or replace function public.add_employee_doc(
  p_id uuid, p_emp uuid, p_title text, p_category text, p_path text, p_file_name text, p_mime text, p_size int)
returns void language plpgsql security definer set search_path = public as $$
declare nm text;
begin
  if not public.can_open_file(p_emp) then raise exception 'You can''t open this person''s file.'; end if;
  if p_path not like p_emp::text || '/%' then raise exception 'bad file'; end if;
  if exists (select 1 from public.employee_docs where id = p_id) then return; end if;   -- already saved (double tap)
  select full_name into nm from public.profiles where id = p_emp;
  insert into public.employee_docs (id, employee_id, title, category, path, file_name, mime, size_bytes, uploaded_by, uploaded_by_name)
  values (p_id, p_emp, trim(p_title), p_category, p_path, coalesce(p_file_name,''), coalesce(p_mime,''), coalesce(p_size,0),
          auth.uid(), public.my_name());
  perform public.audit('personal file document added', p_emp, nm, jsonb_build_object('title', trim(p_title), 'category', p_category));
end $$;

-- Removes the record and returns the stored file's path so the app can delete the file too.
create or replace function public.remove_employee_doc(p_id uuid)
returns text language plpgsql security definer set search_path = public as $$
declare d public.employee_docs; nm text;
begin
  select * into d from public.employee_docs where id = p_id;
  if d.id is null or not public.can_open_file(d.employee_id) then raise exception 'not allowed'; end if;
  delete from public.employee_docs where id = p_id;
  select full_name into nm from public.profiles where id = d.employee_id;
  perform public.audit('personal file document removed', d.employee_id, nm, jsonb_build_object('title', d.title, 'category', d.category));
  return d.path;
end $$;

-- Private bucket: employee-files/<employee id>/<file>. 10 MB per file.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('employee-files', 'employee-files', false, 10485760,
        array['image/jpeg','image/png','image/webp','image/heic','image/heif','application/pdf',
              'application/msword','application/vnd.openxmlformats-officedocument.wordprocessingml.document'])
on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists "upload employee files" on storage.objects;
create policy "upload employee files" on storage.objects for insert to authenticated
  with check (bucket_id = 'employee-files' and public.can_open_file_folder((storage.foldername(name))[1]));
drop policy if exists "view employee files" on storage.objects;
create policy "view employee files" on storage.objects for select to authenticated
  using (bucket_id = 'employee-files' and public.can_open_file_folder((storage.foldername(name))[1]));
drop policy if exists "remove employee files" on storage.objects;
create policy "remove employee files" on storage.objects for delete to authenticated
  using (bucket_id = 'employee-files' and public.can_open_file_folder((storage.foldername(name))[1]));

revoke all on public.employee_files from anon, authenticated;
revoke all on public.employee_docs from anon, authenticated;
grant select on public.employee_files to authenticated;
grant select on public.employee_docs to authenticated;
revoke all on function public.can_open_file(uuid) from public, anon;
revoke all on function public.can_open_file_folder(text) from public, anon;
revoke all on function public.save_employee_file(uuid, date, date, text, text, text, text, text, text) from public, anon;
revoke all on function public.add_employee_doc(uuid, uuid, text, text, text, text, text, int) from public, anon;
revoke all on function public.remove_employee_doc(uuid) from public, anon;
grant execute on function public.can_open_file(uuid) to authenticated;
grant execute on function public.can_open_file_folder(text) to authenticated;
grant execute on function public.save_employee_file(uuid, date, date, text, text, text, text, text, text) to authenticated;
grant execute on function public.add_employee_doc(uuid, uuid, text, text, text, text, text, int) to authenticated;
grant execute on function public.remove_employee_doc(uuid) to authenticated;
