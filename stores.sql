-- Atomic Burger Team: add the Veterans store to a database that already has Baton Rouge and Prairieville.
-- Run once, AFTER every other SQL file you've run. Safe to run again.
-- (A fresh setup doesn't need this: the other files already include Veterans.)

-- 1. Every store rule on every table: allow Veterans too.
do $$
declare c record; def text;
begin
  for c in
    select con.conrelid::regclass tbl, con.conname, pg_get_constraintdef(con.oid) d
    from pg_constraint con join pg_namespace n on n.oid = con.connamespace
    where n.nspname = 'public' and con.contype = 'c'
      and pg_get_constraintdef(con.oid) like '%''Prairieville''%'
      and pg_get_constraintdef(con.oid) not like '%''Veterans''%'
  loop
    def := replace(c.d, '''Prairieville''::text', '''Prairieville''::text, ''Veterans''::text');
    execute format('alter table %s drop constraint %I', c.tbl, c.conname);
    execute format('alter table %s add constraint %I %s', c.tbl, c.conname, def);
  end loop;
end $$;

-- 2. Every function that lists the stores: add Veterans.
do $$
declare f record; def text;
begin
  for f in
    select p.oid, pg_get_functiondef(p.oid) d
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.prokind = 'f'
      and p.prosrc like '%''Prairieville''%' and p.prosrc not like '%''Veterans''%'
  loop
    def := replace(f.d, '''Baton Rouge'',''Prairieville'']', '''Baton Rouge'',''Prairieville'',''Veterans'']');
    def := replace(def, '''Baton Rouge'',''Prairieville'')', '''Baton Rouge'',''Prairieville'',''Veterans'')');
    def := replace(def, 'when ''Prairieville'' then ''prairieville'' end', 'when ''Prairieville'' then ''prairieville'' when ''Veterans'' then ''veterans'' end');
    if def <> f.d then execute def; end if;
  end loop;
end $$;

-- 3. Training stations for Veterans (same list as the other stores; the GM can edit it).
do $$
begin
  if to_regclass('public.stations') is not null then
    insert into public.stations (store, side, name, sort)
    select 'Veterans', x.side, x.name, x.sort
    from (values ('FOH','Front Counter/POS',1), ('FOH','Drive-Thru',2), ('FOH','Shakes & Drinks',3), ('FOH','FOH Prep & Stocking',4),
                 ('BOH','Grill',5), ('BOH','Fries',6), ('BOH','Burger Builds',7), ('BOH','BOH Prep & Stocking',8)) x(side, name, sort)
    on conflict (store, name) do nothing;
  end if;
end $$;

-- 4. Homebase: once you have the Veterans location ID, put it between the quotes and run this file again.
do $$
declare loc text := '';   -- Veterans Homebase location ID goes here
begin
  if loc <> '' and to_regclass('public.homebase_locations') is not null then
    insert into public.homebase_locations (store, location_uuid) values ('Veterans', loc)
    on conflict (store) do update set location_uuid = excluded.location_uuid;
  end if;
end $$;

-- Check: every row below should say true.
select 'stores rule updated' as check, not exists (
  select 1 from pg_constraint con join pg_namespace n on n.oid = con.connamespace
  where n.nspname = 'public' and con.contype = 'c' and pg_get_constraintdef(con.oid) like '%''Prairieville''%'
    and pg_get_constraintdef(con.oid) not like '%''Veterans''%') as ok
union all
select 'functions updated', not exists (
  select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'public' and p.prosrc like '%''Prairieville''%' and p.prosrc not like '%''Veterans''%');
