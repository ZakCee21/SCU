-- SCU chat access by rank. This CHANGES the database.
-- Run it once in Supabase > SQL Editor, in the project whose web address contains
-- mtlozyseibrefhxnocvb. Running it again is safe. If any step fails, nothing changes.
--
--  * Only High Command, GOV, Head of SCU and Assistant Head of SCU can see every
--    chat and make groups. It goes by the role picked on the Officers page.
--  * Callsigns 001, 401 and 402 no longer count, and neither does the typed-in
--    rank box. Everyone else sees only the chats they are in.
begin;

-- Those four roles are saved as "master". No other role is.
create or replace function public.scu_chat_has_full_access()
returns boolean language sql stable security definer set search_path to 'public', 'pg_temp'
as $function$
  select public.is_master();
$function$;

create or replace function public.scu_chat_can_create_group()
returns boolean language sql stable security definer set search_path to 'public', 'pg_temp'
as $function$
  select public.scu_chat_has_full_access();
$function$;

-- Someone who was only looking in does not count as being in the chat.
create or replace function public.scu_chat_is_member(target_room uuid)
returns boolean language sql stable security definer set search_path to 'public', 'pg_temp'
as $function$
  select public.scu_chat_has_full_access()
    or exists (
      select 1 from public.chat_room_members m
      where m.room_id = target_room and m.user_id = auth.uid() and not m.observer);
$function$;

-- Take out anyone who was only looking in and no longer can.
delete from public.chat_room_members m
where m.observer
  and not exists (select 1 from public.officers o
                  where o.id = m.user_id and lower(trim(o.role)) = 'master');

commit;

-- Result to send back to Claude: everyone who loses access to all chats, and any older
-- chats they may have been put in automatically (they did not start them or write in
-- them). An empty result means nobody was getting in by callsign or typed-in rank.
select o.full_name, o.callsign, o.portal_title as role, o.rank as typed_rank, o.active,
       (select string_agg(coalesce(r.name, 'Private chat'), ', ')
        from public.chat_room_members m join public.chat_rooms r on r.id = m.room_id
        where m.user_id = o.id
          and r.created_by is distinct from o.id
          and not exists (select 1 from public.chat_messages msg
                          where msg.room_id = r.id and msg.sender_id = o.id)
          and (r.room_type = 'group'
               or (select count(*) from public.chat_room_members m2
                   where m2.room_id = r.id and not m2.observer) > 2)) as chats_to_check
from public.officers o
where lower(trim(coalesce(o.role, ''))) <> 'master'
  and (trim(coalesce(o.callsign, '')) in ('001', '401', '402')
       or lower(trim(coalesce(o.rank, ''))) in ('gov', 'high command', 'head of scu', 'assistant head of scu')
       or lower(trim(coalesce(o.portal_title, ''))) in ('gov', 'high command', 'head of scu', 'assistant head of scu'))
order by 1;
