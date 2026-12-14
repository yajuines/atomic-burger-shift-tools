-- Atomic Burger Team: shift report notifications
-- Owners and General Managers get a phone notification for EVERY shift report.
-- A report with a handoff also notifies the other managers at that store (same as before).
-- Run in Supabase SQL Editor after reports.sql. Safe to run more than once.

create or replace function public.notify_shift_report()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  ids uuid[];
  who text := coalesce(nullif(new.submitted_name, ''), 'A manager');
begin
  if to_regprocedure('public.push_send(uuid[],text,text,text,text)') is null then return null; end if;

  -- Owners and GMs: every report
  ids := array(select id from public.profiles p
               where p.status = 'active' and p.id <> new.submitted_by and p.role in ('owner', 'gm'));
  if array_length(ids, 1) > 0 then
    perform public.push_send(ids,
      'Shift report · ' || new.store,
      new.shift || ' shift report from ' || who || case when new.needs_action then ' · has a handoff' else '' end,
      '#reports', 'reports');
  end if;

  -- Handoffs: the other managers at that store (not Owners/GMs, who were already told)
  if new.needs_action then
    ids := array(select id from public.profiles p
                 where p.status = 'active' and p.id <> new.submitted_by and p.role not in ('owner', 'gm')
                   and (public.user_has_perm(p.id, 'reports.review') or public.user_has_perm(p.id, 'reports.submit'))
                   and public.user_can_store(p.id, new.store));
    if array_length(ids, 1) > 0 then
      perform public.push_send(ids, 'Shift report · ' || new.store,
        new.shift || ' shift report has a handoff for the next manager', '#reports', 'reports');
    end if;
  end if;
  return null;
end $$;

drop trigger if exists notify_shift_report on public.shift_reports;
create trigger notify_shift_report after insert on public.shift_reports
  for each row execute function public.notify_shift_report();
