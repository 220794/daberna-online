-- Store and validate the selected per-card entry fee for online rooms.
ALTER TABLE public.daberna_rooms
  ADD COLUMN IF NOT EXISTS entry_fee bigint NOT NULL DEFAULT 0;

ALTER TABLE public.daberna_rooms
  DROP CONSTRAINT IF EXISTS daberna_rooms_entry_fee_check;
ALTER TABLE public.daberna_rooms
  ADD CONSTRAINT daberna_rooms_entry_fee_check
  CHECK (entry_fee IN (0, 50000, 100000, 500000));

DROP FUNCTION IF EXISTS public.create_daberna_room(jsonb);

CREATE OR REPLACE FUNCTION public.create_daberna_room(p_card jsonb, p_entry_fee bigint)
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
  IF p_entry_fee NOT IN (50000, 100000, 500000) THEN RAISE EXCEPTION 'invalid_entry_fee'; END IF;
  SELECT username INTO v_name FROM public.profiles WHERE id = v_user;
  IF v_name IS NULL THEN RAISE EXCEPTION 'profile_required'; END IF;

  SELECT * INTO v_room
  FROM public.daberna_rooms
  WHERE host_id = v_user AND status IN ('waiting', 'playing')
  ORDER BY created_at DESC
  LIMIT 1
  FOR UPDATE;
  IF FOUND THEN
    RETURN jsonb_build_object('room_id', v_room.id, 'code', v_room.code, 'status', v_room.status, 'entry_fee', v_room.entry_fee, 'already_exists', true);
  END IF;

  LOOP
    v_code := (floor(random() * 90000)::integer + 10000)::text;
    BEGIN
      INSERT INTO public.daberna_rooms(code, host_id, entry_fee)
      VALUES (v_code, v_user, p_entry_fee) RETURNING * INTO v_room;
      EXIT;
    EXCEPTION WHEN unique_violation THEN
      SELECT * INTO v_room
      FROM public.daberna_rooms
      WHERE host_id = v_user AND status IN ('waiting', 'playing')
      ORDER BY created_at DESC
      LIMIT 1;
      IF FOUND THEN
        RETURN jsonb_build_object('room_id', v_room.id, 'code', v_room.code, 'status', v_room.status, 'entry_fee', v_room.entry_fee, 'already_exists', true);
      END IF;
      v_try := v_try + 1;
      IF v_try >= 20 THEN RAISE EXCEPTION 'room_code_generation_failed'; END IF;
    END;
  END LOOP;

  INSERT INTO public.daberna_room_members(room_id, user_id, username, card)
  VALUES (v_room.id, v_user, v_name, p_card);
  RETURN jsonb_build_object('room_id', v_room.id, 'code', v_room.code, 'status', v_room.status, 'entry_fee', v_room.entry_fee, 'already_exists', false);
END;
$function$;

REVOKE ALL ON FUNCTION public.create_daberna_room(jsonb, bigint) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_daberna_room(jsonb, bigint) TO authenticated;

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
    'entry_fee', r.entry_fee,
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

CREATE OR REPLACE FUNCTION public.list_daberna_open_rooms()
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT COALESCE(
    jsonb_agg(
      jsonb_build_object(
        'room_id', r.id,
        'code', r.code,
        'players_count', COALESCE(m.player_count, 0),
        'remaining', GREATEST(0, r.max_players - COALESCE(m.player_count, 0)),
        'entry_fee', r.entry_fee,
        'created_at', r.created_at
      )
      ORDER BY r.created_at DESC
    ),
    '[]'::jsonb
  )
  FROM public.daberna_rooms r
  LEFT JOIN LATERAL (
    SELECT count(*)::integer AS player_count
    FROM public.daberna_room_members rm
    WHERE rm.room_id = r.id
  ) m ON true
  WHERE r.status = 'waiting'
    AND COALESCE(m.player_count, 0) < r.max_players;
$$;
