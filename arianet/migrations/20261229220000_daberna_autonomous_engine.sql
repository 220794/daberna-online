-- Final autonomous Daberna game loop.
-- New room codes are five digits; server owns all draws and 30-second auto-marks.
ALTER TABLE public.daberna_rooms
  ADD COLUMN IF NOT EXISTS worker_wake_at timestamptz;

CREATE TABLE IF NOT EXISTS private.daberna_worker_config (
  singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
  token_hash text NOT NULL
);
INSERT INTO private.daberna_worker_config(singleton, token_hash)
VALUES (true, 'f4b152262aec29af3a216593f6b7946eaf969d371557be568d09081b47ed6f4c')
ON CONFLICT (singleton) DO UPDATE SET token_hash = EXCLUDED.token_hash;

CREATE TABLE IF NOT EXISTS private.daberna_worker_leases (
  room_id uuid NOT NULL REFERENCES public.daberna_rooms(id) ON DELETE CASCADE,
  expected_worker_wake_at timestamptz NOT NULL,
  claimed_until timestamptz NOT NULL,
  PRIMARY KEY (room_id, expected_worker_wake_at)
);
REVOKE ALL ON private.daberna_worker_config, private.daberna_worker_leases FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.daberna_worker_claim(
  p_room_id uuid,
  p_expected_next_draw_at timestamptz,
  p_expected_worker_wake_at timestamptz,
  p_token text
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, private, extensions, pg_temp
AS $$
DECLARE
  v_room public.daberna_rooms%rowtype;
  v_hash text;
  v_now timestamptz := clock_timestamp();
  v_claimed boolean := false;
BEGIN
  SELECT token_hash INTO v_hash FROM private.daberna_worker_config WHERE singleton = true;
  IF v_hash IS NULL OR encode(extensions.digest(convert_to(coalesce(p_token,''), 'UTF8'), 'sha256'), 'hex') <> v_hash THEN
    RAISE EXCEPTION 'worker_unauthorized';
  END IF;

  SELECT * INTO v_room FROM public.daberna_rooms WHERE id = p_room_id FOR UPDATE;
  IF NOT FOUND OR v_room.status <> 'playing'
     OR v_room.next_draw_at IS DISTINCT FROM p_expected_next_draw_at
     OR v_room.worker_wake_at IS DISTINCT FROM p_expected_worker_wake_at THEN
    RETURN jsonb_build_object('claimed', false, 'reason', 'stale_schedule');
  END IF;

  DELETE FROM private.daberna_worker_leases
  WHERE room_id = p_room_id AND claimed_until <= v_now - interval '1 day';

  INSERT INTO private.daberna_worker_leases(room_id, expected_worker_wake_at, claimed_until)
  VALUES (p_room_id, p_expected_worker_wake_at, v_now + interval '30 seconds')
  ON CONFLICT (room_id, expected_worker_wake_at) DO UPDATE
    SET claimed_until = EXCLUDED.claimed_until
    WHERE private.daberna_worker_leases.claimed_until <= v_now
  RETURNING true INTO v_claimed;

  IF NOT coalesce(v_claimed, false) THEN
    RETURN jsonb_build_object('claimed', false, 'reason', 'already_claimed');
  END IF;

  RETURN jsonb_build_object(
    'claimed', true,
    'wait_ms', greatest(0, ceil(extract(epoch FROM (v_room.worker_wake_at - v_now)) * 1000)::integer)
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.daberna_worker_tick(
  p_room_id uuid,
  p_expected_next_draw_at timestamptz,
  p_expected_worker_wake_at timestamptz,
  p_token text
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, private, extensions, pg_temp
AS $$
DECLARE
  v_room public.daberna_rooms%rowtype;
  v_hash text;
  v_now timestamptz := clock_timestamp();
  v_call record;
  v_number integer;
  v_winner uuid;
  v_next_auto_at timestamptz;
  v_next_wake_at timestamptz;
  v_processed integer := 0;
  v_drawn integer := NULL;
BEGIN
  SELECT token_hash INTO v_hash FROM private.daberna_worker_config WHERE singleton = true;
  IF v_hash IS NULL OR encode(extensions.digest(convert_to(coalesce(p_token,''), 'UTF8'), 'sha256'), 'hex') <> v_hash THEN
    RAISE EXCEPTION 'worker_unauthorized';
  END IF;

  SELECT * INTO v_room FROM public.daberna_rooms WHERE id = p_room_id FOR UPDATE;
  IF NOT FOUND OR v_room.status <> 'playing'
     OR v_room.next_draw_at IS DISTINCT FROM p_expected_next_draw_at
     OR v_room.worker_wake_at IS DISTINCT FROM p_expected_worker_wake_at THEN
    RETURN jsonb_build_object('processed', false, 'reason', 'stale_schedule');
  END IF;

  IF v_room.worker_wake_at > v_now THEN
    RETURN jsonb_build_object(
      'processed', false,
      'wait_ms', greatest(0, ceil(extract(epoch FROM (v_room.worker_wake_at - v_now)) * 1000)::integer),
      'next_draw_at', v_room.next_draw_at,
      'worker_wake_at', v_room.worker_wake_at
    );
  END IF;

  FOR v_call IN
    SELECT number
    FROM public.daberna_room_calls
    WHERE room_id = p_room_id
      AND called_at <= v_now - interval '30 seconds'
      AND auto_processed_at IS NULL
    ORDER BY called_at
    FOR UPDATE
  LOOP
    UPDATE public.daberna_room_members m
    SET marks = array_append(m.marks, v_call.number)
    WHERE m.room_id = p_room_id
      AND NOT (v_call.number = ANY(m.marks))
      AND EXISTS (
        SELECT 1
        FROM jsonb_array_elements(m.card) AS r(row_data)
        CROSS JOIN jsonb_array_elements(r.row_data) AS c(cell)
        WHERE c.cell <> 'null'::jsonb
          AND (c.cell #>> '{}')::integer = v_call.number
      );

    UPDATE public.daberna_room_calls
    SET auto_processed_at = v_now
    WHERE room_id = p_room_id AND number = v_call.number AND auto_processed_at IS NULL;
    v_processed := v_processed + 1;
  END LOOP;

  SELECT m.user_id INTO v_winner
  FROM public.daberna_room_members m
  WHERE m.room_id = p_room_id
    AND NOT EXISTS (
      SELECT 1
      FROM jsonb_array_elements(m.card) AS r(row_data)
      CROSS JOIN jsonb_array_elements(r.row_data) AS c(cell)
      WHERE c.cell <> 'null'::jsonb
        AND NOT ((c.cell #>> '{}')::integer = ANY(m.marks))
    )
  ORDER BY m.joined_at
  LIMIT 1;

  IF v_winner IS NOT NULL THEN
    UPDATE public.daberna_rooms
    SET status = 'finished', winner_id = v_winner, worker_wake_at = NULL
    WHERE id = p_room_id AND status = 'playing';
    RETURN jsonb_build_object('processed', true, 'winner_id', v_winner, 'auto_marked_calls', v_processed);
  END IF;

  IF v_room.next_draw_at <= v_now THEN
    SELECT n INTO v_number
    FROM generate_series(1,90) AS n
    WHERE NOT EXISTS (
      SELECT 1 FROM public.daberna_room_calls c
      WHERE c.room_id = p_room_id AND c.number = n
    )
    ORDER BY random()
    LIMIT 1;

    IF v_number IS NULL THEN
      UPDATE public.daberna_rooms
      SET status = 'finished', worker_wake_at = NULL
      WHERE id = p_room_id AND status = 'playing';
      RETURN jsonb_build_object('processed', true, 'status', 'finished', 'auto_marked_calls', v_processed);
    END IF;

    INSERT INTO public.daberna_room_calls(room_id, number, called_at)
    VALUES (p_room_id, v_number, v_now);
    v_drawn := v_number;
    v_room.next_draw_at := v_now + interval '7 seconds';
  END IF;

  SELECT min(c.called_at + interval '30 seconds') INTO v_next_auto_at
  FROM public.daberna_room_calls c
  WHERE c.room_id = p_room_id AND c.auto_processed_at IS NULL;

  v_next_wake_at := CASE
    WHEN v_next_auto_at IS NULL THEN v_room.next_draw_at
    WHEN v_room.next_draw_at IS NULL THEN v_next_auto_at
    ELSE least(v_room.next_draw_at, v_next_auto_at)
  END;

  UPDATE public.daberna_rooms
  SET next_draw_at = v_room.next_draw_at,
      worker_wake_at = v_next_wake_at
  WHERE id = p_room_id AND status = 'playing';

  RETURN jsonb_build_object(
    'processed', true,
    'drawn_number', v_drawn,
    'auto_marked_calls', v_processed,
    'winner_id', NULL,
    'next_draw_at', v_room.next_draw_at,
    'next_auto_at', v_next_auto_at,
    'worker_wake_at', v_next_wake_at
  );
END;
$$;

REVOKE ALL ON FUNCTION public.daberna_worker_claim(uuid,timestamptz,timestamptz,text) FROM PUBLIC, authenticated;
REVOKE ALL ON FUNCTION public.daberna_worker_tick(uuid,timestamptz,timestamptz,text) FROM PUBLIC, authenticated;
GRANT EXECUTE ON FUNCTION public.daberna_worker_claim(uuid,timestamptz,timestamptz,text) TO anon;
GRANT EXECUTE ON FUNCTION public.daberna_worker_tick(uuid,timestamptz,timestamptz,text) TO anon;

CREATE OR REPLACE FUNCTION public.create_daberna_room(p_card jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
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

  LOOP
    v_code := (floor(random() * 90000)::integer + 10000)::text;
    BEGIN
      INSERT INTO public.daberna_rooms(code, host_id)
      VALUES (v_code, v_user) RETURNING * INTO v_room;
      EXIT;
    EXCEPTION WHEN unique_violation THEN
      v_try := v_try + 1;
      IF v_try >= 20 THEN RAISE EXCEPTION 'room_code_generation_failed'; END IF;
    END;
  END LOOP;

  INSERT INTO public.daberna_room_members(room_id, user_id, username, card)
  VALUES (v_room.id, v_user, v_name, p_card);
  RETURN jsonb_build_object('room_id', v_room.id, 'code', v_room.code, 'status', v_room.status);
END;
$$;

CREATE OR REPLACE FUNCTION public.start_daberna_room(p_room_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE
  v_room public.daberna_rooms%rowtype;
  v_count integer;
  v_start timestamptz := clock_timestamp();
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'authentication_required'; END IF;
  SELECT * INTO v_room FROM public.daberna_rooms WHERE id = p_room_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'room_not_found'; END IF;
  IF v_room.host_id <> auth.uid() THEN RAISE EXCEPTION 'host_only'; END IF;
  IF v_room.status <> 'waiting' THEN RAISE EXCEPTION 'room_not_waiting'; END IF;
  SELECT count(*) INTO v_count FROM public.daberna_room_members WHERE room_id = p_room_id;
  IF v_count < 2 THEN RAISE EXCEPTION 'need_two_players'; END IF;

  UPDATE public.daberna_rooms
  SET status = 'playing',
      started_at = v_start,
      next_draw_at = v_start + interval '7 seconds',
      worker_wake_at = v_start + interval '7 seconds'
  WHERE id = p_room_id;
  RETURN jsonb_build_object('started', true, 'next_draw_at', v_start + interval '7 seconds');
END;
$$;

REVOKE ALL ON FUNCTION public.draw_daberna_number(uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.process_daberna_auto_marks(uuid) FROM PUBLIC, anon, authenticated;
