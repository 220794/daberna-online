-- Let the host return to their existing active room instead of hitting the
-- partial unique index and receiving room_code_generation_failed.
CREATE OR REPLACE FUNCTION public.create_daberna_room(p_card jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'auth', 'pg_temp'
AS $function$
DECLARE
  v_user uuid := auth.uid();
  v_name text;
  v_room public.daberna_rooms%rowtype;
  v_code text;
  v_try integer := 0;
BEGIN
  IF v_user IS NULL THEN RAISE EXCEPTION 'authentication_required'; END IF;
  IF NOT public.is_valid_daberna_card(p_card) THEN RAISE EXCEPTION 'invalid_card'; END IF;
  SELECT username INTO v_name FROM public.profiles WHERE id = v_user;
  IF v_name IS NULL THEN RAISE EXCEPTION 'profile_required'; END IF;

  SELECT * INTO v_room
  FROM public.daberna_rooms
  WHERE host_id = v_user AND status IN ('waiting', 'playing')
  ORDER BY created_at DESC
  LIMIT 1
  FOR UPDATE;
  IF FOUND THEN
    RETURN jsonb_build_object('room_id', v_room.id, 'code', v_room.code, 'status', v_room.status, 'already_exists', true);
  END IF;

  LOOP
    v_code := (floor(random() * 90000)::integer + 10000)::text;
    BEGIN
      INSERT INTO public.daberna_rooms(code, host_id)
      VALUES (v_code, v_user) RETURNING * INTO v_room;
      EXIT;
    EXCEPTION WHEN unique_violation THEN
      SELECT * INTO v_room
      FROM public.daberna_rooms
      WHERE host_id = v_user AND status IN ('waiting', 'playing')
      ORDER BY created_at DESC
      LIMIT 1;
      IF FOUND THEN
        RETURN jsonb_build_object('room_id', v_room.id, 'code', v_room.code, 'status', v_room.status, 'already_exists', true);
      END IF;
      v_try := v_try + 1;
      IF v_try >= 20 THEN RAISE EXCEPTION 'room_code_generation_failed'; END IF;
    END;
  END LOOP;

  INSERT INTO public.daberna_room_members(room_id, user_id, username, card)
  VALUES (v_room.id, v_user, v_name, p_card);
  RETURN jsonb_build_object('room_id', v_room.id, 'code', v_room.code, 'status', v_room.status, 'already_exists', false);
END;
$function$;

-- Return the current user's own waiting room and its player count.
CREATE OR REPLACE FUNCTION public.get_my_daberna_waiting_room()
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT jsonb_build_object(
    'room_id', r.id,
    'code', r.code,
    'status', r.status,
    'players_count', count(m.user_id),
    'created_at', r.created_at
  )
  FROM public.daberna_rooms r
  LEFT JOIN public.daberna_room_members m ON m.room_id = r.id
  WHERE r.host_id = auth.uid() AND r.status = 'waiting'
  GROUP BY r.id
  ORDER BY r.created_at DESC
  LIMIT 1;
$$;

-- Only the creator may delete their own room, and only before the game starts.
CREATE OR REPLACE FUNCTION public.delete_daberna_room(p_room_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_room public.daberna_rooms%rowtype;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'authentication_required'; END IF;
  SELECT * INTO v_room
  FROM public.daberna_rooms
  WHERE id = p_room_id
  FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('deleted', true); END IF;
  IF v_room.host_id <> auth.uid() THEN RAISE EXCEPTION 'host_only'; END IF;
  IF v_room.status <> 'waiting' THEN RAISE EXCEPTION 'cannot_delete_started_room'; END IF;

  DELETE FROM public.daberna_rooms WHERE id = p_room_id;
  RETURN jsonb_build_object('deleted', true, 'room_id', p_room_id);
END;
$$;

REVOKE ALL ON FUNCTION public.get_my_daberna_waiting_room() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_my_daberna_waiting_room() TO authenticated;
REVOKE ALL ON FUNCTION public.delete_daberna_room(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.delete_daberna_room(uuid) TO authenticated;
REVOKE ALL ON FUNCTION public.create_daberna_room(jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_daberna_room(jsonb) TO authenticated;
