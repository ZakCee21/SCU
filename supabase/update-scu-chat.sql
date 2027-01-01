-- SCU chat update. This CHANGES the database.
-- Run it once in Supabase > SQL Editor, in the project whose web address contains
-- mtlozyseibrefhxnocvb. Running it again is safe. If any step fails, nothing changes.
--
--  * Lets every logged-in officer see every active officer in the chat list.
--  * Separates people who are in a chat from GOV, High Command and Heads who can
--    only look in on it, so they don't get sounds for other people's chats.
--  * Lets people be added to and removed from a group after it has been made.
begin;

-- 1. Full officer list ---------------------------------------------------------
-- Before this, an active officer whose old application was still marked pending
-- or rejected was hidden from everyone except Masters.
drop policy if exists "Officers can view active officers" on public.officers;
create policy "Officers can view active officers" on public.officers
  for select to authenticated
  using (active = true and public.scu_chat_is_active_officer());

-- 2. Who is really in a chat ---------------------------------------------------
alter table public.chat_room_members
  add column if not exists observer boolean not null default false;

-- A private chat has two people in it. Where two others clearly are those two
-- (they started it, wrote in it, or don't have full access), anyone else in it
-- with full access is only looking in.
with direct_members as (
  select m.room_id, m.user_id,
         r.created_by is not distinct from m.user_id
         or exists (select 1 from public.chat_messages msg
                    where msg.room_id = m.room_id and msg.sender_id = m.user_id)
         or not exists (
           select 1 from public.officers o
           where o.id = m.user_id
             and (lower(trim(coalesce(o.role, ''))) = 'master'
                  or lower(trim(coalesce(o.portal_title, ''))) in ('gov', 'high command')
                  or lower(trim(coalesce(o.rank, ''))) in ('gov', 'high command')
                  or trim(coalesce(o.callsign, '')) in ('001', '401', '402'))
         ) as takes_part
  from public.chat_room_members m
  join public.chat_rooms r on r.id = m.room_id
  where r.room_type = 'direct'
)
update public.chat_room_members m
set observer = true
from direct_members d
where d.room_id = m.room_id and d.user_id = m.user_id
  and not d.takes_part
  and (select count(*) from direct_members other
       where other.room_id = m.room_id and other.takes_part) >= 2;

-- 3. Add and remove people in a group ------------------------------------------
-- Allowed for the same people as before: whoever made the group, Head and
-- Assistant Head of SCU, GOV and High Command.
create or replace function public.scu_chat_change_members(p_room uuid, p_add uuid[], p_remove uuid[])
returns void language plpgsql security definer set search_path to 'public', 'pg_temp'
as $function$
begin
    if not (public.scu_chat_can_manage_room(p_room) and public.scu_chat_is_member(p_room)) then
        raise exception 'You do not have permission to change who is in this group';
    end if;

    -- Also stops two people changing the same group at the same moment.
    perform 1 from public.chat_rooms where id = p_room and room_type = 'group' for update;
    if not found then
        raise exception 'People can only be added to or removed from group rooms';
    end if;

    delete from public.chat_room_members
    where room_id = p_room and user_id = any (coalesce(p_remove, '{}'));

    -- Someone who was only looking in becomes a full member.
    update public.chat_room_members set observer = false
    where room_id = p_room and observer and user_id = any (coalesce(p_add, '{}'));

    insert into public.chat_room_members (room_id, user_id, last_read_at)
    select p_room, o.id, now()
    from public.officers o
    where o.id = any (coalesce(p_add, '{}'))
      and o.active = true
      and not exists (select 1 from public.chat_room_members m
                      where m.room_id = p_room and m.user_id = o.id);

    if not exists (select 1 from public.chat_room_members
                   where room_id = p_room and not observer) then
        raise exception 'A group needs at least one person in it';
    end if;
end;
$function$;

revoke execute on function public.scu_chat_change_members(uuid, uuid[], uuid[]) from public, anon;
grant execute on function public.scu_chat_change_members(uuid, uuid[], uuid[]) to authenticated;

commit;

-- Makes the new column available to the website straight away.
notify pgrst, 'reload schema';

-- Result to send back to Claude. active_officers is how many people the list should
-- show, plus you. live_tables are the chat tables that update instantly.
select (select count(*) from public.officers where active = true) as active_officers,
       (select count(*) from public.officers where active = true
          and application_status in ('pending', 'rejected')) as were_hidden_from_detectives,
       (select count(*) from public.chat_room_members where observer) as looking_in_only,
       (select string_agg(tablename, ', ') from pg_publication_tables
         where pubname = 'supabase_realtime' and tablename like 'chat%') as live_tables;
