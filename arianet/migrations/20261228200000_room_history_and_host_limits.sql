-- Enforce one active room per host and preserve room history on exit.
-- Safe to apply after earlier room migrations have already run.

select pg_advisory_xact_lock(74839201, 1);

with ranked_rooms as (
  select id,
         row_number() over (partition by host_id order by created_at desc, id desc) as rn
  from public.daberna_rooms
  where status in ('waiting','playing')
)
update public.daberna_rooms r
set status='finished'
from ranked_rooms x
where r.id=x.id and x.rn>1;

create unique index if not exists daberna_one_active_room_per_host
  on public.daberna_rooms(host_id)
  where status in ('waiting','playing');

create or replace function public.create_daberna_room(p_card jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public, auth, pg_temp
as $$
declare
  v_user uuid := auth.uid();
  v_name text;
  v_room public.daberna_rooms%rowtype;
  v_code text;
  v_try integer := 0;
  v_active_count integer;
begin
  if v_user is null then raise exception 'authentication_required'; end if;
  if not public.is_valid_daberna_card(p_card) then raise exception 'invalid_card'; end if;
  select username into v_name from public.profiles where id=v_user;
  if v_name is null then raise exception 'profile_required'; end if;

  perform pg_advisory_xact_lock(74839201, 1);

  if exists(select 1 from public.daberna_rooms
            where host_id=v_user and status in ('waiting','playing')) then
    raise exception 'room_already_active';
  end if;

  select count(*) into v_active_count
  from public.daberna_rooms where status in ('waiting','playing');
  if v_active_count>=3 then raise exception 'room_limit_reached'; end if;

  loop
    v_code := (floor(random()*90000)::integer+10000)::text;
    begin
      insert into public.daberna_rooms(code,host_id)
      values(v_code,v_user) returning * into v_room;
      exit;
    exception when unique_violation then
      if exists(select 1 from public.daberna_rooms
                where host_id=v_user and status in ('waiting','playing')) then
        raise exception 'room_already_active';
      end if;
      v_try:=v_try+1;
      if v_try>=10 then raise exception 'room_code_generation_failed'; end if;
    end;
  end loop;

  insert into public.daberna_room_members(room_id,user_id,username,card)
  values(v_room.id,v_user,v_name,p_card);
  return jsonb_build_object('room_id',v_room.id,'code',v_room.code,'status',v_room.status);
end;
$$;

create or replace function public.leave_daberna_room(p_room_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public, auth, pg_temp
as $$
declare
  v_room public.daberna_rooms%rowtype;
  v_count integer;
  v_next_host uuid;
begin
  if auth.uid() is null then raise exception 'authentication_required'; end if;
  select * into v_room from public.daberna_rooms where id=p_room_id for update;
  if not found then return jsonb_build_object('left',true); end if;
  if v_room.status<>'waiting' then raise exception 'cannot_leave_started_room'; end if;
  if not exists(select 1 from public.daberna_room_members
                where room_id=p_room_id and user_id=auth.uid()) then
    raise exception 'room_membership_required';
  end if;

  select count(*) into v_count from public.daberna_room_members where room_id=p_room_id;
  if v_room.host_id=auth.uid() and v_count>1 then
    select user_id into v_next_host from public.daberna_room_members
    where room_id=p_room_id and user_id<>auth.uid()
    order by joined_at limit 1;
    update public.daberna_rooms set host_id=v_next_host where id=p_room_id;
  elsif v_room.host_id=auth.uid() and v_count=1 then
    update public.daberna_rooms set status='finished' where id=p_room_id;
  end if;

  delete from public.daberna_room_members
  where room_id=p_room_id and user_id=auth.uid();
  return jsonb_build_object('left',true,'new_host_id',v_next_host,'room_preserved',true);
end;
$$;

revoke all on function public.create_daberna_room(jsonb) from public,anon;
revoke all on function public.leave_daberna_room(uuid) from public,anon;
grant execute on function public.create_daberna_room(jsonb) to authenticated;
grant execute on function public.leave_daberna_room(uuid) to authenticated;

notify pgrst, 'reload schema';
