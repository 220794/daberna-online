-- Public hall with a global cap of three active rooms, five-digit room codes, and one active room per host.
-- Transaction-scoped advisory lock serializes all room creation attempts.
select pg_advisory_xact_lock(74839201, 1);
with ranked_rooms as (
  select id, row_number() over (partition by host_id order by created_at desc, id desc) as rn
  from public.daberna_rooms where status in ('waiting','playing')
)
update public.daberna_rooms r set status='finished'
from ranked_rooms x where r.id=x.id and x.rn>1;

create unique index if not exists daberna_one_active_room_per_host
  on public.daberna_rooms(host_id)
  where status in ('waiting','playing');

create or replace function public.create_daberna_room(p_card jsonb)
returns jsonb language plpgsql security definer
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
  perform pg_advisory_xact_lock(74839201,1);
  if exists(select 1 from public.daberna_rooms where host_id=v_user and status in ('waiting','playing')) then
    raise exception 'room_already_active';
  end if;
  select count(*) into v_active_count from public.daberna_rooms where status in ('waiting','playing');
  if v_active_count>=3 then raise exception 'room_limit_reached'; end if;
  loop
    v_code := (floor(random()*90000)::integer+10000)::text;
    begin
      insert into public.daberna_rooms(code,host_id) values(v_code,v_user) returning * into v_room;
      exit;
    exception when unique_violation then
      v_try:=v_try+1;
      if v_try>=20 then raise exception 'room_code_generation_failed'; end if;
    end;
  end loop;
  insert into public.daberna_room_members(room_id,user_id,username,card) values(v_room.id,v_user,v_name,p_card);
  return jsonb_build_object('room_id',v_room.id,'code',v_room.code,'status',v_room.status);
end;
$$;

create or replace function public.get_daberna_public_hall()
returns jsonb language plpgsql stable security definer
set search_path = public, auth, pg_temp
as $$
declare v_active_count integer; v_rooms jsonb;
begin
  if auth.uid() is null then raise exception 'authentication_required'; end if;
  select count(*) into v_active_count from public.daberna_rooms where status in ('waiting','playing');
  select coalesce(jsonb_agg(jsonb_build_object(
    'id',r.id,'host_name',coalesce(m.username,'بازیکن'),
    'member_count',(select count(*) from public.daberna_room_members x where x.room_id=r.id),
    'max_players',r.max_players,'status',r.status,'created_at',r.created_at
  ) order by r.created_at),'[]'::jsonb)
  into v_rooms
  from public.daberna_rooms r
  left join public.daberna_room_members m on m.room_id=r.id and m.user_id=r.host_id
  where r.status in ('waiting','playing');
  return jsonb_build_object('active_count',v_active_count,'max_active_rooms',3,'rooms',v_rooms);
end;
$$;

create or replace function public.join_daberna_room_by_id(p_room_id uuid,p_card jsonb)
returns jsonb language plpgsql security definer
set search_path = public, auth, pg_temp
as $$
declare
  v_user uuid:=auth.uid(); v_name text; v_room public.daberna_rooms%rowtype; v_count integer;
begin
  if v_user is null then raise exception 'authentication_required'; end if;
  if not public.is_valid_daberna_card(p_card) then raise exception 'invalid_card'; end if;
  select username into v_name from public.profiles where id=v_user;
  if v_name is null then raise exception 'profile_required'; end if;
  select * into v_room from public.daberna_rooms where id=p_room_id for update;
  if not found then raise exception 'room_not_found'; end if;
  if v_room.status<>'waiting' then raise exception 'room_not_waiting'; end if;
  if exists(select 1 from public.daberna_room_members where room_id=v_room.id and user_id=v_user) then
    return jsonb_build_object('room_id',v_room.id,'code',v_room.code,'already_joined',true);
  end if;
  select count(*) into v_count from public.daberna_room_members where room_id=v_room.id;
  if v_count>=v_room.max_players then raise exception 'room_full'; end if;
  insert into public.daberna_room_members(room_id,user_id,username,card) values(v_room.id,v_user,v_name,p_card);
  return jsonb_build_object('room_id',v_room.id,'code',v_room.code,'already_joined',false);
end;
$$;

revoke all on function public.create_daberna_room(jsonb) from public,anon;
revoke all on function public.get_daberna_public_hall() from public,anon;
revoke all on function public.join_daberna_room_by_id(uuid,jsonb) from public,anon;
grant execute on function public.create_daberna_room(jsonb) to authenticated;
grant execute on function public.get_daberna_public_hall() to authenticated;
grant execute on function public.join_daberna_room_by_id(uuid,jsonb) to authenticated;
