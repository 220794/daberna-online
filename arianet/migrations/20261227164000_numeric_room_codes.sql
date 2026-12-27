-- Switch private room invitation codes to six numeric digits.
-- Existing rooms retain their current codes; newly created rooms use digits only.
create or replace function public.create_daberna_room(p_card jsonb)
returns jsonb
language plpgsql security definer
set search_path = public, auth, pg_temp
as $$
declare
  v_user uuid := auth.uid();
  v_name text;
  v_room public.daberna_rooms%rowtype;
  v_code text;
  v_try integer := 0;
begin
  if v_user is null then raise exception 'authentication_required'; end if;
  if not public.is_valid_daberna_card(p_card) then raise exception 'invalid_card'; end if;
  select username into v_name from public.profiles where id = v_user;
  if v_name is null then raise exception 'profile_required'; end if;

  loop
    v_code := (floor(random() * 900000)::integer + 100000)::text;
    begin
      insert into public.daberna_rooms(code, host_id)
      values (v_code, v_user) returning * into v_room;
      exit;
    exception when unique_violation then
      v_try := v_try + 1;
      if v_try >= 20 then raise exception 'room_code_generation_failed'; end if;
    end;
  end loop;

  insert into public.daberna_room_members(room_id, user_id, username, card)
  values (v_room.id, v_user, v_name, p_card);

  return jsonb_build_object('room_id', v_room.id, 'code', v_room.code, 'status', v_room.status);
end;
$$;
