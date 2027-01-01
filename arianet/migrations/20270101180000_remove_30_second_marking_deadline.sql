-- Remove the 30-second marking window and all blanket auto-marking.
-- Human marks are accepted for any number already called. The only automatic
-- marks are the player's own final two numbers, submitted through mark_daberna_number.
-- The server continues drawing exactly one number every seven seconds.

CREATE OR REPLACE FUNCTION public.mark_daberna_number(p_room_id uuid, p_number integer)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE
  v_call public.daberna_room_calls%rowtype;
  v_member public.daberna_room_members%rowtype;
  v_settlement jsonb;
  v_last_call integer;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'authentication_required'; END IF;

  PERFORM 1 FROM public.daberna_rooms
  WHERE id=p_room_id AND status='playing'
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'room_not_playing'; END IF;

  SELECT * INTO v_member
  FROM public.daberna_room_members
  WHERE room_id=p_room_id AND user_id=auth.uid()
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'room_membership_required'; END IF;

  SELECT * INTO v_call
  FROM public.daberna_room_calls
  WHERE room_id=p_room_id AND number=p_number;
  IF NOT FOUND THEN RAISE EXCEPTION 'number_not_called'; END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM jsonb_array_elements(v_member.card) AS r(row_data)
    CROSS JOIN jsonb_array_elements(r.row_data) AS c(cell)
    WHERE c.cell <> 'null'::jsonb
      AND (c.cell #>> '{}')::integer=p_number
  ) THEN
    RAISE EXCEPTION 'number_not_on_your_card';
  END IF;

  UPDATE public.daberna_room_members
  SET marks=CASE WHEN p_number=ANY(marks) THEN marks ELSE array_append(marks,p_number) END
  WHERE room_id=p_room_id AND user_id=auth.uid();

  -- Settle immediately after a valid mark; this records every simultaneous winner.
  SELECT number INTO v_last_call
  FROM public.daberna_room_calls
  WHERE room_id=p_room_id
  ORDER BY called_at DESC, number
  LIMIT 1;
  v_settlement:=public.daberna_settle_room_winners(p_room_id,COALESCE(v_last_call,p_number));

  RETURN jsonb_build_object(
    'marked',true,
    'settlement',v_settlement,
    'winner_ids',COALESCE(v_settlement->'winner_ids','[]'::jsonb)
  );
END;
$$;

REVOKE ALL ON FUNCTION public.mark_daberna_number(uuid,integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.mark_daberna_number(uuid,integer) TO authenticated;

-- Keep the existing worker authentication/lease protocol, but remove every
-- 30-second dependency. It now checks for completed cards, settles immediately,
-- draws every seven seconds, and refunds only after all 90 calls if nobody won.
CREATE OR REPLACE FUNCTION public.daberna_worker_tick(
  p_room_id uuid,
  p_expected_next_draw_at timestamptz,
  p_expected_worker_wake_at timestamptz,
  p_token text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, private, extensions, pg_temp
AS $$
DECLARE
  v_room public.daberna_rooms%rowtype;
  v_hash text;
  v_now timestamptz;
  v_number integer;
  v_last_call integer;
  v_settlement jsonb;
  v_member record;
  v_next_wake_at timestamptz;
BEGIN
  SELECT token_hash INTO v_hash
  FROM private.daberna_worker_config
  WHERE singleton=true;

  IF v_hash IS NULL OR
     encode(extensions.digest(convert_to(coalesce(p_token,''),'UTF8'),'sha256'),'hex')<>v_hash THEN
    RAISE EXCEPTION 'worker_unauthorized';
  END IF;

  SELECT * INTO v_room
  FROM public.daberna_rooms
  WHERE id=p_room_id
  FOR UPDATE;
  v_now:=clock_timestamp();

  IF NOT FOUND OR v_room.status<>'playing'
     OR v_room.next_draw_at IS DISTINCT FROM p_expected_next_draw_at
     OR v_room.worker_wake_at IS DISTINCT FROM p_expected_worker_wake_at THEN
    RETURN jsonb_build_object('processed',false,'reason','stale_schedule');
  END IF;

  IF v_room.worker_wake_at>v_now THEN
    IF v_room.worker_wake_at>v_now+interval '8 seconds' THEN
      v_next_wake_at:=v_now+interval '7 seconds';
      UPDATE public.daberna_rooms
      SET worker_wake_at=v_next_wake_at
      WHERE id=p_room_id AND status='playing';
      RETURN jsonb_build_object('processed',false,'rescheduled',true,'wait_ms',7000,
        'next_draw_at',v_room.next_draw_at,'worker_wake_at',v_next_wake_at);
    END IF;
    RETURN jsonb_build_object('processed',false,
      'wait_ms',greatest(0,ceil(extract(epoch FROM(v_room.worker_wake_at-v_now))*1000)::integer),
      'next_draw_at',v_room.next_draw_at,'worker_wake_at',v_room.worker_wake_at);
  END IF;

  SELECT number INTO v_last_call
  FROM public.daberna_room_calls
  WHERE room_id=p_room_id
  ORDER BY called_at DESC, number
  LIMIT 1;

  v_settlement:=public.daberna_settle_room_winners(p_room_id,COALESCE(v_last_call,0));
  IF COALESCE((v_settlement->>'settled')::boolean,false) THEN
    RETURN jsonb_build_object('processed',true,'settlement',v_settlement);
  END IF;

  IF (SELECT count(*) FROM public.daberna_room_calls WHERE room_id=p_room_id)>=90 THEN
    -- No winner after all 90 called numbers: refund each paid entry exactly once.
    FOR v_member IN
      SELECT user_id,entry_fee_paid,entry_id
      FROM public.daberna_room_members
      WHERE room_id=p_room_id
      ORDER BY user_id
    LOOP
      IF v_member.entry_fee_paid AND v_room.entry_fee>0 THEN
        PERFORM public.wallet_post_transaction(
          v_member.user_id,v_room.entry_fee,'entry_refund',p_room_id,
          'room_refund:'||p_room_id::text||':'||v_member.entry_id::text,
          'بازپرداخت ورودی؛ مسابقه بدون برنده '||v_room.code
        );
      END IF;
    END LOOP;

    UPDATE public.daberna_rooms
    SET status='finished',worker_wake_at=NULL
    WHERE id=p_room_id AND status='playing';

    RETURN jsonb_build_object('processed',true,'status','finished_no_winner_refunded');
  END IF;

  IF v_room.next_draw_at<=v_now THEN
    SELECT n INTO v_number
    FROM generate_series(1,90) AS n
    WHERE NOT EXISTS (
      SELECT 1 FROM public.daberna_room_calls c
      WHERE c.room_id=p_room_id AND c.number=n
    )
    ORDER BY random()
    LIMIT 1;

    IF v_number IS NULL THEN
      RETURN jsonb_build_object('processed',false,'reason','draw_exhausted');
    END IF;

    INSERT INTO public.daberna_room_calls(room_id,number,called_at)
    VALUES(p_room_id,v_number,v_now);

    v_next_wake_at:=v_now+interval '7 seconds';
    UPDATE public.daberna_rooms
    SET next_draw_at=v_next_wake_at,worker_wake_at=v_next_wake_at
    WHERE id=p_room_id AND status='playing';

    RETURN jsonb_build_object('processed',true,'drawn_number',v_number,
      'next_draw_at',v_next_wake_at,'worker_wake_at',v_next_wake_at);
  END IF;

  v_next_wake_at:=v_room.next_draw_at;
  UPDATE public.daberna_rooms
  SET worker_wake_at=v_next_wake_at
  WHERE id=p_room_id AND status='playing';

  RETURN jsonb_build_object('processed',true,'drawn_number',NULL,
    'next_draw_at',v_room.next_draw_at,'worker_wake_at',v_next_wake_at);
END;
$$;

REVOKE ALL ON FUNCTION public.daberna_worker_tick(uuid,timestamptz,timestamptz,text)
  FROM PUBLIC, authenticated;
GRANT EXECUTE ON FUNCTION public.daberna_worker_tick(uuid,timestamptz,timestamptz,text)
  TO anon;
