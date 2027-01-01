-- SCU officer lists. Run once in Supabase > SQL Editor. Running it again is safe.
--
-- 1. Ticks the old "SCU agent" mark for every Head, Assistant Head, Detective
--    Supervisor and Detective, so Supervisors can add any of them to intel.
--    It does not change anyone's role, title or active status.
-- 2. Shows every officer, whether they appear in the lists, and if not, why.
update public.officers
set is_scu_agent = true
where is_scu_agent is distinct from true
  and (
    lower(trim(role)) in ('supervisor', 'officer')
    or (lower(trim(role)) = 'master'
        and lower(coalesce(nullif(trim(portal_title), ''), trim(rank)))
            in ('head of scu', 'assistant head of scu'))
  )
  and application_status is distinct from 'pending'
  and application_status is distinct from 'rejected';

with listed as (
  select
    o.full_name, o.callsign, o.active, o.application_status,
    case lower(trim(o.role))
      when 'supervisor' then 'Detective Supervisor'
      when 'officer' then 'Detective'
      when 'probationary' then 'Probationary'
      when 'master' then coalesce(nullif(trim(o.portal_title), ''), nullif(trim(o.rank), ''), 'High Command')
      else coalesce(o.role, 'No role')
    end as officer_role
  from public.officers o
)
select
  full_name as officer,
  callsign,
  officer_role as role,
  case
    when application_status = 'pending' then 'NO - application not approved yet'
    when application_status = 'rejected' then 'NO - application was rejected'
    when lower(officer_role) not in ('head of scu', 'assistant head of scu', 'detective supervisor', 'detective')
      then 'NO - role is ' || officer_role
    when active is distinct from true then 'NO - account is inactive'
    else 'YES'
  end as in_officer_lists
from listed
order by 4 desc, 3, 1;
