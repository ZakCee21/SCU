-- SCU case linking. This CHANGES the database.
-- Run it once in Supabase > SQL Editor. Running it again is safe.
-- If any step fails, nothing changes. Running it does not link or delete any
-- case: that only happens when someone uses LINK CASES on a case page.
--
--  * Head of SCU, Assistant Head of SCU, GOV and High Command can link cases.
--  * Linking makes one new case with its own number. Everything from active
--    cases is moved into it and those originals are deleted. Everything from
--    closed cases is copied into it, and the closed cases stay as they are.
--    It all happens in one step: if any part fails, nothing changes.
--  * Uploaded files stay where they are in storage. Officers on the combined
--    case can open and delete the files that came from the originals.
begin;

-- Remembers which cases each original went into, so its files still open there.
create table if not exists public.scu_linked_cases (
    old_case_id uuid not null,
    new_case_id uuid not null references public.cases(id) on delete cascade,
    old_case_number text,
    old_case_name text,
    linked_by uuid,
    linked_at timestamptz not null default now()
);
-- A closed case is kept, so it can be linked into more than one case.
alter table public.scu_linked_cases drop constraint if exists scu_linked_cases_pkey;
alter table public.scu_linked_cases add constraint scu_linked_cases_pkey primary key (old_case_id, new_case_id);
create index if not exists scu_linked_cases_new_case on public.scu_linked_cases (new_case_id);

-- No policies on purpose: only the functions below read or write it.
alter table public.scu_linked_cases enable row level security;
revoke all on public.scu_linked_cases from public, anon, authenticated;

-- Copies every row a table holds for one case to another case. Ids are made
-- fresh. p_changes gives an SQL expression for any column that should differ.
create or replace function public.scu_copy_case_rows(
    p_table regclass, p_case_column name, p_from uuid, p_to uuid, p_changes jsonb default '{}')
returns void language plpgsql security definer set search_path to 'public', 'pg_temp'
as $function$
declare
    columns text;
    vals text;
begin
    select string_agg(quote_ident(a.attname), ', ' order by a.attnum),
           string_agg(case when a.attname = p_case_column then '$2'
                           else coalesce(p_changes ->> a.attname, quote_ident(a.attname)) end,
                      ', ' order by a.attnum)
    into columns, vals
    from pg_attribute a
    where a.attrelid = p_table and a.attnum > 0 and not a.attisdropped
      and a.attgenerated = '' and a.attidentity = ''
      and not (a.atthasdef and exists (
          select 1 from pg_index i
          where i.indrelid = p_table and i.indisprimary and a.attnum = any (i.indkey)));

    execute format('insert into %s (%s) select %s from %s where %I = $1',
                   p_table, columns, vals, p_table, p_case_column)
    using p_from, p_to;
end;
$function$;

revoke execute on function public.scu_copy_case_rows(regclass, name, uuid, uuid, jsonb) from public, anon, authenticated;

create or replace function public.scu_link_cases(
    p_case_ids uuid[], p_case_name text, p_classification text)
returns uuid language plpgsql security definer set search_path to 'public', 'pg_temp'
as $function$
declare
    new_id uuid;
    new_number text;
    notes text;
    original record;
    other record;
    label text;
    deleted_ids uuid[] := '{}';
    deleted_labels text[] := '{}';
    kept_labels text[] := '{}';
    number_sql text;
    description_sql text;
    details_sql text;
    evidence_offset integer := 0;
begin
    if not public.is_master() then
        raise exception 'Only Head of SCU, Assistant Head of SCU, GOV and High Command can link cases';
    end if;

    if coalesce(trim(p_case_name), '') = '' or coalesce(trim(p_classification), '') = '' then
        raise exception 'The combined case needs a name and a classification';
    end if;

    if (select count(distinct id) from unnest(p_case_ids) as id) < 2
       or (select count(distinct id) from unnest(p_case_ids) as id) <> cardinality(p_case_ids) then
        raise exception 'Choose at least two different cases to link';
    end if;

    -- Hold the originals so nothing can be added to them while they are moved.
    perform 1 from public.cases where id = any (p_case_ids) order by id for update;
    if (select count(*) from public.cases where id = any (p_case_ids)) <> cardinality(p_case_ids) then
        raise exception 'One of these cases no longer exists. Refresh the page and try again';
    end if;

    select string_agg(
        '---- CASE ' || coalesce(nullif(trim(c.case_number), ''), c.case_name, 'UNNUMBERED') || ' NOTES -----'
        || E'\n\n' || coalesce(nullif(trim(c.description), ''), '(No notes)'),
        E'\n\n' order by ids.position)
    into notes
    from unnest(p_case_ids) with ordinality as ids(id, position)
    join public.cases c on c.id = ids.id;

    insert into public.cases (case_name, description, status, classification, created_by)
    values (trim(p_case_name), notes, 'active', trim(p_classification), auth.uid())
    returning id, case_number into new_id, new_number;

    update public.cases set case_name = new_number || ' - ' || trim(p_case_name) where id = new_id;

    -- Everyone who was on any of the originals is on the combined case.
    insert into public.case_access (case_id, officer_id, permission)
    select new_id, officer_id,
           case when bool_or(permission = 'lead') then 'lead' else min(permission) end
    from public.case_access
    where case_id = any (p_case_ids)
    group by officer_id;

    for original in
        select c.id, c.case_number, c.case_name,
               lower(trim(coalesce(c.status, ''))) = 'closed' as is_closed
        from unnest(p_case_ids) with ordinality as ids(id, position)
        join public.cases c on c.id = ids.id
        order by ids.position
    loop
        label := coalesce(nullif(trim(original.case_number), ''), original.case_name, 'UNNUMBERED');
        if original.is_closed then
            kept_labels := kept_labels || coalesce(original.case_name, label);
        else
            deleted_ids := deleted_ids || original.id;
            deleted_labels := deleted_labels || coalesce(original.case_name, label);
        end if;

        -- Evidence is numbered per case, so later cases carry on from the last
        -- number. Each item says where it came from, because notes may quote
        -- the old number.
        number_sql := format('evidence_number + %s', evidence_offset);
        description_sql := format(
            $sql$concat_ws(E'\n\n', nullif(description, ''), %L || coalesce(', was E-' || lpad(evidence_number::text, greatest(3, length(evidence_number::text)), '0'), ''))$sql$,
            'From ' || label);
        details_sql := format($sql$concat_ws(' ', %L, details)$sql$, '[' || label || ']');

        if original.is_closed then
            perform public.scu_copy_case_rows('public.evidence', 'case_id', original.id, new_id,
                jsonb_build_object('evidence_number', number_sql, 'description', description_sql));
            perform public.scu_copy_case_rows('public.activity_log', 'case_id', original.id, new_id,
                jsonb_build_object('details', details_sql));
        else
            execute format('update public.evidence set case_id = $1, evidence_number = %s, description = %s where case_id = $2',
                           number_sql, description_sql)
            using new_id, original.id;
            execute format('update public.activity_log set case_id = $1, details = %s where case_id = $2', details_sql)
            using new_id, original.id;
        end if;
        select coalesce(max(evidence_number), evidence_offset) into evidence_offset
        from public.evidence where case_id = new_id;

        -- Suspects, surveillance and intelligence, and anything else in the
        -- database that points at the case, so deleting the original can't
        -- take it away.
        for other in
            select tbl, 'case_id'::name as col
            from unnest(array['public.suspects', 'public.surveillance', 'public.intelligence']::regclass[]) as tbl
            union
            select con.conrelid::regclass, att.attname
            from pg_constraint con
            join pg_attribute att on att.attrelid = con.conrelid and att.attnum = con.conkey[1]
            where con.contype = 'f' and con.confrelid = 'public.cases'::regclass
              and cardinality(con.conkey) = 1
              and con.conrelid not in ('public.case_access'::regclass, 'public.evidence'::regclass,
                                       'public.activity_log'::regclass, 'public.scu_linked_cases'::regclass)
        loop
            if original.is_closed then
                perform public.scu_copy_case_rows(other.tbl, other.col, original.id, new_id);
            else
                execute format('update %s set %I = $1 where %I = $2', other.tbl, other.col, other.col)
                using new_id, original.id;
            end if;
        end loop;

        -- The original may itself hold files from cases linked into it earlier.
        insert into public.scu_linked_cases
            (old_case_id, new_case_id, old_case_number, old_case_name, linked_by, linked_at)
        select old_case_id, new_id, old_case_number, old_case_name, linked_by, linked_at
        from public.scu_linked_cases where new_case_id = original.id
        on conflict do nothing;
        insert into public.scu_linked_cases
            (old_case_id, new_case_id, old_case_number, old_case_name, linked_by)
        values (original.id, new_id, original.case_number, original.case_name, auth.uid())
        on conflict do nothing;
    end loop;

    insert into public.activity_log (case_id, officer_id, action, details)
    values (new_id, auth.uid(), 'CASES LINKED', concat_ws(' ',
        case when cardinality(deleted_labels) > 0 then
            'Moved in and deleted: ' || array_to_string(deleted_labels, '; ') || '.' end,
        case when cardinality(kept_labels) > 0 then
            'Copied from closed cases, which were kept: ' || array_to_string(kept_labels, '; ') || '.' end));

    delete from public.case_access where case_id = any (deleted_ids);
    delete from public.cases where id = any (deleted_ids);

    return new_id;
end;
$function$;

revoke execute on function public.scu_link_cases(uuid[], text, text) from public, anon;
grant execute on function public.scu_link_cases(uuid[], text, text) to authenticated;

-- Files are stored under the id of the case they were uploaded to. This lets
-- officers on the combined case open files from the originals.
create or replace function public.scu_linked_file_access(p_file_name text)
returns boolean language sql stable security definer set search_path to 'public', 'pg_temp'
as $function$
  select exists (
    select 1 from public.scu_linked_cases l
    where l.old_case_id::text = split_part(p_file_name, '/', 1)
      and public.has_case_access(l.new_case_id));
$function$;

revoke execute on function public.scu_linked_file_access(text) from public, anon;
grant execute on function public.scu_linked_file_access(text) to authenticated;

-- A file can only be deleted this way once no other case can be using it: the
-- original is gone, and it went into one combined case only.
create or replace function public.scu_linked_file_deletable(p_file_name text)
returns boolean language sql stable security definer set search_path to 'public', 'pg_temp'
as $function$
  select public.scu_linked_file_access(p_file_name)
    and not exists (select 1 from public.cases c where c.id::text = split_part(p_file_name, '/', 1))
    and (select count(*) from public.scu_linked_cases l
         where l.old_case_id::text = split_part(p_file_name, '/', 1)) = 1;
$function$;

revoke execute on function public.scu_linked_file_deletable(text) from public, anon;
grant execute on function public.scu_linked_file_deletable(text) to authenticated;

-- The case page asks this before deleting files, because a closed case and the
-- combined case share them. Deleting a whole case: gives the files that another
-- case still uses. Deleting one item (no case given): gives the files that more
-- than one item uses.
create or replace function public.scu_case_files_in_use(p_file_urls text[], p_case_id uuid default null)
returns setof text language sql stable security definer set search_path to 'public', 'pg_temp'
as $function$
  select e.file_url
  from public.evidence e
  where e.file_url = any (p_file_urls)
    and (p_case_id is null or e.case_id <> p_case_id)
    and exists (
      select 1 from public.officers o
      where o.id = auth.uid() and o.active = true and lower(trim(o.role)) <> 'probationary')
  group by e.file_url
  having count(*) > case when p_case_id is null then 1 else 0 end;
$function$;

revoke execute on function public.scu_case_files_in_use(text[], uuid) from public, anon;
grant execute on function public.scu_case_files_in_use(text[], uuid) to authenticated;

drop policy if exists "Officers can view files from linked cases" on storage.objects;
create policy "Officers can view files from linked cases" on storage.objects
for select to authenticated
using (bucket_id = 'case-evidence' and public.scu_linked_file_access(name));

drop policy if exists "Officers can delete files from linked cases" on storage.objects;
create policy "Officers can delete files from linked cases" on storage.objects
for delete to authenticated
using (bucket_id = 'case-evidence' and public.scu_linked_file_deletable(name));

commit;

-- Who will see the LINK CASES button.
select full_name, callsign, portal_title
from public.officers
where active = true and lower(trim(role)) = 'master'
order by portal_title desc, full_name;
