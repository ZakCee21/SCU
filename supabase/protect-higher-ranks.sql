-- SCU higher rank protection. This CHANGES the database.
-- Run it once in Supabase > SQL Editor, after update-scu-roles.sql.
-- Running it again is safe. If any step fails, nothing changes.
--
--  * On cases, Detectives and Detective Supervisors can add officers, but
--    anyone of a higher rank always stays on the case.
--  * On intel, Detective Supervisors can't remove anyone of a higher rank.
--  * Head of SCU, Assistant Head, GOV and High Command are not restricted.
begin;

create or replace function public.scu_rank_level(p_officer_id uuid)
returns integer language sql stable security definer set search_path to 'public'
as $function$
  select coalesce((
    select case lower(trim(o.role))
      when 'master' then 3 when 'supervisor' then 2 when 'officer' then 1 else 0 end
    from public.officers o where o.id = p_officer_id), 0);
$function$;

revoke execute on function public.scu_rank_level(uuid) from public, anon, authenticated;

create or replace function public.update_case_access(p_case_id uuid, p_officer_ids uuid[])
returns void language plpgsql security definer set search_path to 'public'
as $function$
declare
    my_level integer := public.scu_rank_level(auth.uid());
begin
    if not exists (
        select 1 from public.officers
        where id = auth.uid() and active = true and lower(trim(role)) <> 'probationary'
    ) then
        raise exception 'You do not have permission to change case access';
    end if;

    if not exists (select 1 from public.cases where id = p_case_id) then
        raise exception 'Case not found';
    end if;

    if not (
        public.is_master()
        or exists (select 1 from public.cases where id = p_case_id and created_by = auth.uid())
        or exists (select 1 from public.case_access where case_id = p_case_id and officer_id = auth.uid())
    ) then
        raise exception 'You do not have permission to change case access';
    end if;

    -- Higher ranks are kept rather than refused, because the page does not list
    -- everyone (GOV and High Command), so it can't say they should stay.
    delete from public.case_access ca
    where ca.case_id = p_case_id
      and not (ca.officer_id = any (coalesce(p_officer_ids, '{}')))
      and public.scu_rank_level(ca.officer_id) <= my_level;

    insert into public.case_access (case_id, officer_id, permission)
    select p_case_id, o.id, 'view'
    from public.officers o
    where o.id = any (coalesce(p_officer_ids, '{}'))
      and o.active = true and lower(trim(o.role)) <> 'probationary'
    on conflict (case_id, officer_id) do nothing;
end;
$function$;

create or replace function public.scu_change_intel_recipients(p_intel_key uuid, p_add uuid[], p_remove uuid[])
returns void language plpgsql security definer set search_path to 'public'
as $function$
declare
    source_row public.intel_submissions;
    new_officer uuid;
begin
    if not exists (
        select 1 from public.officers o
        where o.id = auth.uid() and o.active = true and lower(trim(o.role)) = 'supervisor'
    ) then
        raise exception 'Only Detective Supervisors can change officers this way';
    end if;

    -- Stops two people changing the same intel at the same moment.
    perform 1 from public.intel_submissions
    where coalesce(intel_group_id, id) = p_intel_key for update;

    select * into source_row from public.intel_submissions
    where coalesce(intel_group_id, id) = p_intel_key and recipient_id = auth.uid()
    limit 1;

    if not found then
        raise exception 'You can only change officers on intelligence sent to you';
    end if;

    update public.intel_submissions set intel_group_id = p_intel_key
    where id = p_intel_key and intel_group_id is null;

    for new_officer in
        select o.id from public.officers o
        where o.id = any (coalesce(p_add, '{}'))
          and o.active = true and o.is_scu_agent = true
          and lower(trim(o.role)) <> 'probationary'
          and not exists (
            select 1 from public.intel_submissions i
            where i.intel_group_id = p_intel_key and i.recipient_id = o.id)
    loop
        insert into public.intel_submissions
        select (jsonb_populate_record(source_row, jsonb_build_object(
            'id', gen_random_uuid(), 'recipient_id', new_officer, 'intel_group_id', p_intel_key))).*;
    end loop;

    if exists (
        select 1 from public.intel_submissions i
        where i.intel_group_id = p_intel_key
          and i.recipient_id = any (coalesce(p_remove, '{}'))
          and public.scu_rank_level(i.recipient_id) > public.scu_rank_level(auth.uid())
    ) then
        raise exception 'You cannot remove an officer of a higher rank';
    end if;

    delete from public.intel_submissions
    where intel_group_id = p_intel_key and recipient_id = any (coalesce(p_remove, '{}'));

    if not exists (
        select 1 from public.intel_submissions
        where intel_group_id = p_intel_key and recipient_id is not null
    ) then
        raise exception 'At least one officer must keep this intelligence';
    end if;
end;
$function$;

commit;

select 'Higher rank protection is on' as result;
