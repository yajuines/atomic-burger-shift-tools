-- Atomic Burger Team: edit a form, survey or poll after it's sent.
-- Run AFTER forms.sql. Safe to run again.
--
-- Who can edit: the same people who can close it (whoever sent it, or anyone with
-- "Send forms, surveys and polls"). No permission changes.
--
-- Once someone has answered, answers are protected:
--   - existing questions can't be removed or change answer type
--   - existing choices can't be removed or renamed (new choices can be added)
--   - an anonymous survey stays anonymous
-- Editing doesn't send a new notification.

-- The full form for the edit screen, plus how many people have answered.
create or replace function public.form_for_edit(p_form uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare f public.forms;
begin
  select * into f from public.forms where forms.id = p_form;
  if f.id is null or not public.form_owner(f) then raise exception 'not allowed'; end if;
  return to_jsonb(f) || jsonb_build_object('responded', (select count(*) from public.form_responses r where r.form_id = f.id));
end $$;
revoke execute on function public.form_for_edit(uuid) from public, anon;
grant execute on function public.form_for_edit(uuid) to authenticated;

create or replace function public.update_form(p_form uuid, p_title text, p_description text, p_questions jsonb,
  p_audience text, p_store text, p_role text, p_people uuid[], p_deadline timestamptz, p_anonymous boolean, p_show_results boolean)
returns void language plpgsql security definer set search_path = public as $$
declare f public.forms; q jsonb; oq jsonb; nq jsonb; answered boolean;
begin
  select * into f from public.forms where forms.id = p_form for update;
  if f.id is null or not public.form_owner(f) then raise exception 'not allowed'; end if;
  if length(btrim(coalesce(p_title,''))) = 0 then raise exception 'Add a title'; end if;
  if jsonb_typeof(p_questions) <> 'array' or jsonb_array_length(p_questions) = 0 then raise exception 'Add at least one question'; end if;
  if jsonb_array_length(p_questions) > 30 then raise exception 'Up to 30 questions'; end if;
  if f.kind = 'poll' and jsonb_array_length(p_questions) <> 1 then raise exception 'A poll has one question'; end if;
  for q in select * from jsonb_array_elements(p_questions) loop
    if coalesce(q->>'type','') not in ('short','long','choice','multi','rating','yesno') then raise exception 'Unknown question type'; end if;
    if length(btrim(coalesce(q->>'label',''))) = 0 then raise exception 'Every question needs a question'; end if;
    if q->>'type' in ('choice','multi') and coalesce(jsonb_array_length(q->'options'),0) < 2 then raise exception 'Give "%" at least two choices', q->>'label'; end if;
  end loop;
  if (select count(distinct x->>'id') from jsonb_array_elements(p_questions) x) <> jsonb_array_length(p_questions) then raise exception 'Duplicate question'; end if;
  if p_audience not in ('everyone','store','role','people') then raise exception 'Pick who it goes to'; end if;
  if p_audience = 'people' and coalesce(cardinality(p_people),0) = 0 then raise exception 'Pick at least one person'; end if;
  if p_audience = 'store' and p_store is null then raise exception 'Pick a store'; end if;
  if p_audience = 'role' and p_role is null then raise exception 'Pick a role'; end if;
  if p_deadline is not null and p_deadline is distinct from f.deadline and p_deadline < now() then raise exception 'The deadline has already passed'; end if;

  answered := exists (select 1 from public.form_responses r where r.form_id = f.id);
  if answered then
    for oq in select * from jsonb_array_elements(f.questions) loop
      select x into nq from jsonb_array_elements(p_questions) x where x->>'id' = oq->>'id';
      if nq is null then raise exception 'People already answered "%", so it can''t be removed', oq->>'label'; end if;
      if nq->>'type' <> oq->>'type' then raise exception 'People already answered "%", so its answer type can''t change', oq->>'label'; end if;
      if oq->>'type' in ('choice','multi') and not ((nq->'options') @> (oq->'options')) then
        raise exception 'People already picked from the choices in "%". You can add choices but not remove or rename them', oq->>'label';
      end if;
    end loop;
  end if;

  update public.forms set
    title = btrim(p_title),
    description = coalesce(btrim(p_description), ''),
    questions = p_questions,
    audience = p_audience,
    store = case when p_audience in ('store','role') then p_store end,
    role = case when p_audience = 'role' then p_role end,
    people = case when p_audience = 'people' then p_people else '{}' end,
    deadline = p_deadline,
    reminded = case when p_deadline is distinct from f.deadline then false else f.reminded end,
    anonymous = case when answered and f.anonymous then true else coalesce(p_anonymous,false) and f.kind <> 'form' end,
    show_results = coalesce(p_show_results,false) and f.kind = 'poll'
  where forms.id = f.id;
  perform public.audit('form edited', null, btrim(p_title), jsonb_build_object('kind', f.kind, 'audience', p_audience));
end $$;
revoke execute on function public.update_form(uuid,text,text,jsonb,text,text,text,uuid[],timestamptz,boolean,boolean) from public, anon;
grant execute on function public.update_form(uuid,text,text,jsonb,text,text,text,uuid[],timestamptz,boolean,boolean) to authenticated;
