-- SCU role update. This CHANGES the database.
-- Run it once in Supabase > SQL Editor, in the project whose web address contains
-- mtlozyseibrefhxnocvb. Running it again is safe. If any step fails, nothing changes.
--
--  * Removes Head of Gangs, Head of Drugs and Head of Weapons.
--  * Adds Detective Supervisor.
--  * Lets Probationary officers view documents (not add, edit or delete them).
--  * Makes intel evidence files open only for logged-in, active officers.
begin;

-- 1. Accounts -----------------------------------------------------------------
-- Anyone still holding a removed Head role becomes a Detective.
-- Active or inactive status is not touched.
update public.officers
set role = 'Officer', portal_title = 'Detective', rank = 'Detective'
where lower(trim(role)) in ('investigator', 'case lead', 'case_lead');

-- The Assistant Head's rank should match their title instead of saying Detective.
update public.officers
set rank = 'Assistant Head of SCU'
where lower(trim(role)) = 'master'
  and lower(trim(portal_title)) = 'assistant head of scu'
  and lower(trim(rank)) = 'detective';

-- Only these roles can be saved from now on. Older rules that still mention the
-- removed roles can no longer match anyone. (New applicants have no role yet.)
alter table public.officers drop constraint if exists officers_role_allowed;
alter table public.officers add constraint officers_role_allowed
  check (lower(trim(role)) in ('master', 'supervisor', 'officer', 'probationary'));

-- 2. Approving applications ---------------------------------------------------
create or replace function public.approve_scu_application(p_officer_id uuid, p_role text)
returns void language plpgsql security definer set search_path to 'public'
as $function$
declare
    selected_title text;
begin
    if not public.is_master() then
        raise exception 'Only active Masters can approve applications';
    end if;

    case lower(trim(p_role))
        when 'officer' then
            selected_title := 'Detective';
            p_role := 'Officer';
        when 'supervisor' then
            selected_title := 'Detective Supervisor';
            p_role := 'supervisor';
        when 'probationary' then
            selected_title := 'Probationary';
            p_role := 'probationary';
        else
            raise exception 'Invalid role selected';
    end case;

    update public.officers
    set role = p_role,
        portal_title = selected_title,
        rank = selected_title,
        active = true,
        is_scu_agent = true,
        application_status = 'approved'
    where id = p_officer_id
      and application_status = 'pending'
      and active = false
      and role is null;

    if not found then
        raise exception 'Applicant not found or is no longer pending';
    end if;
end;
$function$;

-- 3. Group chats: the removed Head titles no longer count ---------------------
create or replace function public.scu_chat_can_create_group()
returns boolean language sql stable security definer set search_path to 'public', 'pg_temp'
as $function$
  select exists (
    select 1 from public.officers o
    where o.id = auth.uid()
      and coalesce(o.active, false) = true
      and (
        public.scu_chat_has_full_access()
        or lower(trim(coalesce(o.portal_title, ''))) in ('head of scu', 'assistant head of scu')
        or lower(trim(coalesce(o.rank, ''))) in ('head of scu', 'assistant head of scu')
      )
  );
$function$;

-- 4. Detective Supervisors: choose who has the intel they were sent -----------
-- Lists who else has each piece of intel the supervisor has.
create or replace function public.scu_intel_recipients()
returns table (intel_key uuid, officer_id uuid)
language sql stable security definer set search_path to 'public'
as $function$
  select distinct coalesce(i.intel_group_id, i.id), i.recipient_id
  from public.intel_submissions i
  where i.recipient_id is not null
    and exists (
      select 1 from public.officers o
      where o.id = auth.uid() and o.active = true and lower(trim(o.role)) = 'supervisor')
    and exists (
      select 1 from public.intel_submissions mine
      where mine.recipient_id = auth.uid()
        and coalesce(mine.intel_group_id, mine.id) = coalesce(i.intel_group_id, i.id));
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

revoke execute on function public.scu_intel_recipients() from public, anon;
revoke execute on function public.scu_change_intel_recipients(uuid, uuid[], uuid[]) from public, anon;
grant execute on function public.scu_intel_recipients() to authenticated;
grant execute on function public.scu_change_intel_recipients(uuid, uuid[], uuid[]) to authenticated;

-- 5. Documents: every active officer can view, Masters still manage -----------
drop policy if exists "Active officers can view documents" on public.documents;
create policy "Active officers can view documents" on public.documents
  for select to authenticated
  using (exists (select 1 from public.officers
                 where officers.id = auth.uid() and officers.active = true));

drop policy if exists "Active officers can view document files" on storage.objects;
create policy "Active officers can view document files" on storage.objects
  for select to authenticated
  using (bucket_id = 'documents'
         and exists (select 1 from public.officers
                     where officers.id = auth.uid() and officers.active = true));

-- 6. Intel evidence: private. People outside SCU can still send files in. ------
update storage.buckets set public = false where id = 'intel-evidence';

drop policy if exists "Anyone can view intel evidence" on storage.objects;
drop policy if exists "Active officers can view intel evidence" on storage.objects;
create policy "Active officers can view intel evidence" on storage.objects
  for select to authenticated
  using (bucket_id = 'intel-evidence'
         and exists (select 1 from public.officers
                     where officers.id = auth.uid() and officers.active = true));

commit;

-- Result to send back to Claude: role counts and whether intel evidence is private.
select coalesce(role, 'no role yet') as role, portal_title, active, count(*) as officers,
       (select not public from storage.buckets where id = 'intel-evidence') as intel_evidence_private
from public.officers group by 1, 2, 3 order by 1, 2, 3;
