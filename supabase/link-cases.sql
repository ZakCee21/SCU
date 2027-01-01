-- SCU case linking. This CHANGES the database.
-- Run it once in Supabase > SQL Editor. Running it again is safe.
-- If any step fails, nothing changes. Running it does not link or delete any
-- case: that only happens when someone uses LINK CASES on a case page.
--
--  * Only the Head of SCU and Assistant Head of SCU can link cases.
--  * Linking makes one new case with its own number, moves everything from the
--    original cases into it, then deletes the originals. It all happens in one
--    step: if any part fails, the originals are left exactly as they were.
--  * Uploaded files stay where they are in storage. Officers on the combined
--    case can open and delete the files that came from the originals.
begin;

-- Remembers which case each deleted original went into, so its files still open.
create table if not exists public.scu_linked_cases (
    old_case_id uuid primary key,
    new_case_id uuid not null references public.cases(id) on delete cascade,
    old_case_number text,
    old_case_name text,
    linked_by uuid,
    linked_at timestamptz not null default now()
);
create index if not exists scu_linked_cases_new_case on public.scu_linked_cases (new_case_id);

-- No policies on purpose: only the functions below read or write it.
alter table public.scu_linked_cases enable row level security;
revoke all on public.scu_linked_cases from public, anon, authenticated;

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
    labels text[] := '{}';
    evidence_offset integer := 0;
begin
    if not exists (
        select 1 from public.officers
        where id = auth.uid() and active = true
          and lower(trim(role)) = 'master'
          and lower(trim(portal_title)) in ('head of scu', 'assistant head of scu')
    ) then
        raise exception 'Only the Head of SCU and Assistant Head of SCU can link cases';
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
        select c.id, c.case_number, c.case_name
        from unnest(p_case_ids) with ordinality as ids(id, position)
        join public.cases c on c.id = ids.id
        order by ids.position
    loop
        label := coalesce(nullif(trim(original.case_number), ''), original.case_name, 'UNNUMBERED');
        labels := labels || coalesce(original.case_name, label);

        -- Evidence is numbered per case, so later cases carry on from the last
        -- number. Each item says where it came from, because notes may quote
        -- the old number.
        update public.evidence
        set case_id = new_id,
            evidence_number = evidence_number + evidence_offset,
            description = concat_ws(E'\n\n', nullif(description, ''),
                'From ' || label || coalesce(', was E-' || lpad(evidence_number::text, greatest(3, length(evidence_number::text)), '0'), ''))
        where case_id = original.id;
        select coalesce(max(evidence_number), evidence_offset) into evidence_offset
        from public.evidence where case_id = new_id;

        update public.activity_log
        set case_id = new_id, details = concat_ws(' ', '[' || label || ']', details)
        where case_id = original.id;

        update public.suspects set case_id = new_id where case_id = original.id;
        update public.surveillance set case_id = new_id where case_id = original.id;
        update public.intelligence set case_id = new_id where case_id = original.id;

        -- Anything else in the database that points at the case moves as well,
        -- so deleting the original can't take it away.
        for other in
            select con.conrelid::regclass as tbl, att.attname as col
            from pg_constraint con
            join pg_attribute att on att.attrelid = con.conrelid and att.attnum = con.conkey[1]
            where con.contype = 'f' and con.confrelid = 'public.cases'::regclass
              and cardinality(con.conkey) = 1
              and con.conrelid <> 'public.case_access'::regclass
        loop
            execute format('update %s set %I = $1 where %I = $2', other.tbl, other.col, other.col)
            using new_id, original.id;
        end loop;

        insert into public.scu_linked_cases
            (old_case_id, new_case_id, old_case_number, old_case_name, linked_by)
        values (original.id, new_id, original.case_number, original.case_name, auth.uid());
    end loop;

    insert into public.activity_log (case_id, officer_id, action, details)
    values (new_id, auth.uid(), 'CASES LINKED',
            'Combined from: ' || array_to_string(labels, '; ') || '. The original cases were deleted.');

    delete from public.case_access where case_id = any (p_case_ids);
    delete from public.cases where id = any (p_case_ids);

    return new_id;
end;
$function$;

revoke execute on function public.scu_link_cases(uuid[], text, text) from public, anon;
grant execute on function public.scu_link_cases(uuid[], text, text) to authenticated;

-- Files are stored under the id of the case they were uploaded to. This lets
-- officers on the combined case reach files from the originals.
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

drop policy if exists "Officers can view files from linked cases" on storage.objects;
create policy "Officers can view files from linked cases" on storage.objects
for select to authenticated
using (bucket_id = 'case-evidence' and public.scu_linked_file_access(name));

drop policy if exists "Officers can delete files from linked cases" on storage.objects;
create policy "Officers can delete files from linked cases" on storage.objects
for delete to authenticated
using (bucket_id = 'case-evidence' and public.scu_linked_file_access(name));

commit;

-- Who will see the LINK CASES button.
select full_name, callsign, portal_title
from public.officers
where active = true and lower(trim(role)) = 'master'
  and lower(trim(portal_title)) in ('head of scu', 'assistant head of scu')
order by portal_title desc, full_name;
