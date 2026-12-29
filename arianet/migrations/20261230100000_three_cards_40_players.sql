-- Three cards per player and a hard 40-player room limit.
-- Each member.card stores three consecutive 3x9 cards (9x9 JSON array).
-- Existing room RPCs and the server worker already traverse all rows in member.card,
-- so manual marking, 30-second auto-marking, and winner settlement cover all 45 numbers.

CREATE OR REPLACE FUNCTION public.generate_daberna_card()
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
SET search_path = public, pg_temp
AS $$
DECLARE
  v_grid integer[][] := array_fill(NULL::integer, ARRAY[3,9]);
  v_selected boolean[][] := array_fill(false, ARRAY[3,9]);
  v_cols integer[];
  v_rows integer[];
  v_values integer[];
  v_col integer;
  v_row integer;
  v_i integer;
  v_min integer;
  v_max integer;
  v_number integer;
BEGIN
  -- Exactly five occupied cells in each row.
  FOR v_row IN 1..3 LOOP
    v_cols := ARRAY[]::integer[];
    WHILE cardinality(v_cols) < 5 LOOP
      v_col := floor(random() * 9)::integer + 1;
      IF NOT (v_col = ANY(v_cols)) THEN
        v_cols := array_append(v_cols, v_col);
        v_selected[v_row][v_col] := true;
      END IF;
    END LOOP;
  END LOOP;

  -- Values are unique and ascending within each column.
  FOR v_col IN 1..9 LOOP
    v_rows := ARRAY[]::integer[];
    FOR v_row IN 1..3 LOOP
      IF v_selected[v_row][v_col] THEN
        v_rows := array_append(v_rows, v_row);
      END IF;
    END LOOP;

    v_min := CASE WHEN v_col = 1 THEN 1 ELSE (v_col - 1) * 10 END;
    v_max := CASE WHEN v_col = 9 THEN 90 ELSE v_col * 10 - 1 END;
    v_values := ARRAY[]::integer[];

    WHILE cardinality(v_values) < cardinality(v_rows) LOOP
      v_number := floor(random() * (v_max - v_min + 1))::integer + v_min;
      IF NOT (v_number = ANY(v_values)) THEN
        v_values := array_append(v_values, v_number);
      END IF;
    END LOOP;

    SELECT array_agg(x ORDER BY x) INTO v_values
    FROM unnest(v_values) AS x;

    FOR v_i IN 1..cardinality(v_rows) LOOP
      v_grid[v_rows[v_i]][v_col] := v_values[v_i];
    END LOOP;
  END LOOP;

  RETURN to_jsonb(v_grid);
END;
$$;

REVOKE ALL ON FUNCTION public.generate_daberna_card() FROM PUBLIC, anon, authenticated;

-- Preserve existing waiting rooms and give their current members two additional cards.
UPDATE public.daberna_room_members m
SET card = m.card || public.generate_daberna_card() || public.generate_daberna_card()
WHERE jsonb_typeof(m.card) = 'array'
  AND jsonb_array_length(m.card) = 3
  AND EXISTS (
    SELECT 1 FROM public.daberna_rooms r
    WHERE r.id = m.room_id AND r.status = 'waiting'
  );

-- Increase the enforced capacity, not merely the displayed value.
DO $$
DECLARE
  v_constraint record;
BEGIN
  FOR v_constraint IN
    SELECT conname
    FROM pg_constraint
    WHERE conrelid = 'public.daberna_rooms'::regclass
      AND contype = 'c'
      AND pg_get_constraintdef(oid) ILIKE '%max_players%'
  LOOP
    EXECUTE format('ALTER TABLE public.daberna_rooms DROP CONSTRAINT %I', v_constraint.conname);
  END LOOP;
END;
$$;

ALTER TABLE public.daberna_rooms
  ALTER COLUMN max_players SET DEFAULT 40;

UPDATE public.daberna_rooms
SET max_players = 40
WHERE max_players <> 40;

ALTER TABLE public.daberna_rooms
  ADD CONSTRAINT daberna_rooms_max_players_check
  CHECK (max_players BETWEEN 2 AND 40);

-- Validate exactly three 3x9 cards, each containing exactly 15 distinct numbers.
CREATE OR REPLACE FUNCTION public.is_valid_daberna_card(p_card jsonb)
RETURNS boolean
LANGUAGE plpgsql
IMMUTABLE
SET search_path = public, pg_temp
AS $$
DECLARE
  v_row jsonb;
  v_cell jsonb;
  v_numbers integer[] := ARRAY[]::integer[];
  v_number integer;
  v_row_index integer := 0;
  v_row_count integer;
BEGIN
  IF p_card IS NULL
     OR jsonb_typeof(p_card) <> 'array'
     OR jsonb_array_length(p_card) <> 9 THEN
    RETURN false;
  END IF;

  FOR v_row IN SELECT value FROM jsonb_array_elements(p_card)
  LOOP
    v_row_index := v_row_index + 1;
    IF jsonb_typeof(v_row) <> 'array' OR jsonb_array_length(v_row) <> 9 THEN
      RETURN false;
    END IF;

    IF mod(v_row_index - 1, 3) = 0 THEN
      v_numbers := ARRAY[]::integer[];
    END IF;

    v_row_count := 0;
    FOR v_cell IN SELECT value FROM jsonb_array_elements(v_row)
    LOOP
      IF v_cell <> 'null'::jsonb THEN
        IF jsonb_typeof(v_cell) <> 'number' THEN
          RETURN false;
        END IF;
        v_number := (v_cell #>> '{}')::integer;
        IF v_number < 1 OR v_number > 90 OR v_number = ANY(v_numbers) THEN
          RETURN false;
        END IF;
        v_numbers := array_append(v_numbers, v_number);
        v_row_count := v_row_count + 1;
      END IF;
    END LOOP;

    IF v_row_count <> 5 THEN
      RETURN false;
    END IF;

    IF mod(v_row_index, 3) = 0 AND cardinality(v_numbers) <> 15 THEN
      RETURN false;
    END IF;
  END LOOP;

  RETURN v_row_index = 9;
END;
$$;

REVOKE ALL ON FUNCTION public.is_valid_daberna_card(jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_valid_daberna_card(jsonb) TO authenticated;


-- A player wins when ANY ONE of their three 3x9 cards is complete,
-- not only when all 45 numbers across all three cards are complete.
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
  v_call record;
  v_number integer;
  v_settlement_number integer;
  v_winners uuid[];
  v_winner_count integer;
  v_winner_id uuid;
  v_user_id uuid;
  v_admin_id uuid;
  v_member record;
  v_total numeric(12,2);
  v_site_fee numeric(12,2);
  v_prize_pool numeric(12,2);
  v_each numeric(12,2);
  v_remainder numeric(12,2);
  v_rank integer;
  v_next_auto_at timestamptz;
  v_next_wake_at timestamptz;
  v_processed integer := 0;
  v_drawn integer := NULL;
BEGIN
  SELECT token_hash INTO v_hash FROM private.daberna_worker_config WHERE singleton=true;
  IF v_hash IS NULL OR encode(extensions.digest(convert_to(coalesce(p_token,''),'UTF8'),'sha256'),'hex')<>v_hash THEN
    RAISE EXCEPTION 'worker_unauthorized';
  END IF;

  SELECT * INTO v_room FROM public.daberna_rooms WHERE id=p_room_id FOR UPDATE;
  v_now := clock_timestamp();
  IF NOT FOUND OR v_room.status<>'playing'
    OR v_room.next_draw_at IS DISTINCT FROM p_expected_next_draw_at
    OR v_room.worker_wake_at IS DISTINCT FROM p_expected_worker_wake_at THEN
    RETURN jsonb_build_object('processed',false,'reason','stale_schedule');
  END IF;
  IF v_room.worker_wake_at>v_now THEN
    -- The edge worker waits at most eight seconds per invocation. If the true
    -- deadline is farther away, schedule a seven-second heartbeat so another
    -- webhook invocation continues the wait instead of leaving the room asleep.
    IF v_room.worker_wake_at>v_now+interval '8 seconds' THEN
      v_next_wake_at:=v_now+interval '7 seconds';
      UPDATE public.daberna_rooms SET worker_wake_at=v_next_wake_at
      WHERE id=p_room_id AND status='playing';
      RETURN jsonb_build_object('processed',false,'rescheduled',true,'wait_ms',7000,
        'next_draw_at',v_room.next_draw_at,'worker_wake_at',v_next_wake_at);
    END IF;
    RETURN jsonb_build_object('processed',false,
      'wait_ms',greatest(0,ceil(extract(epoch FROM(v_room.worker_wake_at-v_now))*1000)::integer),
      'next_draw_at',v_room.next_draw_at,'worker_wake_at',v_room.worker_wake_at);
  END IF;

  -- Calls sharing the exact same called_at timestamp share one 30-second
  -- deadline. Process the entire timestamp group before evaluating winners,
  -- so a same-deadline call can never be excluded by loop order.
  FOR v_call IN
    SELECT called_at
    FROM public.daberna_room_calls
    WHERE room_id=p_room_id AND called_at<=v_now-interval '30 seconds'
      AND auto_processed_at IS NULL
    GROUP BY called_at
    ORDER BY called_at
  LOOP
    FOR v_number IN
      SELECT number FROM public.daberna_room_calls
      WHERE room_id=p_room_id AND called_at=v_call.called_at
        AND auto_processed_at IS NULL
      ORDER BY number
      FOR UPDATE
    LOOP
      UPDATE public.daberna_room_members m
      SET marks=CASE WHEN v_number=ANY(m.marks) THEN m.marks ELSE array_append(m.marks,v_number) END
      WHERE m.room_id=p_room_id
        AND EXISTS (
          SELECT 1 FROM jsonb_array_elements(m.card) r(row_data)
          CROSS JOIN jsonb_array_elements(r.row_data) c(cell)
          WHERE c.cell<>'null'::jsonb AND (c.cell #>> '{}')::integer=v_number
        );

      UPDATE public.daberna_room_calls SET auto_processed_at=v_now
      WHERE room_id=p_room_id AND number=v_number AND auto_processed_at IS NULL;
      v_processed:=v_processed+1;
    END LOOP;

    SELECT min(number) INTO v_settlement_number
    FROM public.daberna_room_calls
    WHERE room_id=p_room_id AND called_at=v_call.called_at;

    SELECT array_agg(m.user_id ORDER BY m.joined_at) INTO v_winners
    FROM public.daberna_room_members m
    WHERE m.room_id=p_room_id
      AND NOT EXISTS (SELECT 1 FROM public.daberna_room_winners w
        WHERE w.room_id=p_room_id AND w.user_id=m.user_id)
      AND EXISTS (
        SELECT 1
        FROM generate_series(0,2) AS card_index(card_no)
        WHERE NOT EXISTS (
          SELECT 1
          FROM jsonb_array_elements(m.card) WITH ORDINALITY r(row_data,row_no)
          CROSS JOIN jsonb_array_elements(r.row_data) c(cell)
          WHERE r.row_no BETWEEN card_index.card_no*3+1 AND card_index.card_no*3+3
            AND c.cell<>'null'::jsonb
            AND NOT (
              (c.cell #>> '{}')::integer=ANY(m.marks)
              AND EXISTS (
                SELECT 1 FROM public.daberna_room_calls matured_call
                WHERE matured_call.room_id=p_room_id
                  AND matured_call.number=(c.cell #>> '{}')::integer
                  AND matured_call.auto_processed_at IS NOT NULL
              )
            )
        )
      );

    v_winner_count:=COALESCE(cardinality(v_winners),0);
    IF v_winner_count>0 THEN
      SELECT COALESCE(sum(r.entry_fee),0) INTO v_total
      FROM public.daberna_room_members m
      CROSS JOIN public.daberna_rooms r
      WHERE m.room_id=p_room_id AND r.id=p_room_id AND m.entry_fee_paid;

      v_site_fee:=trunc(v_total*0.10,0);
      v_prize_pool:=v_total-v_site_fee;
      v_each:=floor((v_prize_pool/v_winner_count)/5000)*5000;
      v_remainder:=v_prize_pool-(v_each*v_winner_count);

      IF v_total>0 THEN
        SELECT id INTO v_admin_id FROM public.profiles WHERE player_id=1000001;
        IF v_admin_id IS NULL THEN RAISE EXCEPTION 'site_admin_wallet_missing'; END IF;
      END IF;

      FOR v_rank IN 1..v_winner_count LOOP
        v_user_id:=v_winners[v_rank];
        INSERT INTO public.daberna_room_winners(room_id,user_id,call_number,winner_rank,prize_amount)
        VALUES (p_room_id,v_user_id,v_settlement_number,v_rank,v_each);
        IF v_each>0 THEN
          PERFORM public.wallet_post_transaction(v_user_id,v_each,'prize',p_room_id,
            'room_prize:'||p_room_id::text||':'||v_user_id::text,
            'جایزه مسابقه میز '||v_room.code);
        END IF;
      END LOOP;

      IF v_total>0 AND v_site_fee+v_remainder>0 THEN
        PERFORM public.wallet_post_transaction(v_admin_id,v_site_fee+v_remainder,'site_revenue',p_room_id,
          'room_revenue:'||p_room_id::text,'سهم سایت و باقیمانده جایزه میز '||v_room.code);
      END IF;

      UPDATE public.profiles p
      SET games_count=p.games_count+1,
          wins_count=p.wins_count+CASE WHEN p.id=ANY(v_winners) THEN 1 ELSE 0 END
      WHERE p.id IN (SELECT user_id FROM public.daberna_room_members WHERE room_id=p_room_id);

      v_winner_id:=v_winners[1];
      UPDATE public.daberna_rooms SET status='finished',winner_id=v_winner_id,worker_wake_at=NULL
      WHERE id=p_room_id AND status='playing';
      RETURN jsonb_build_object('processed',true,'winner_ids',to_jsonb(v_winners),
        'call_number',v_settlement_number,'prize_each',v_each,'site_revenue',v_site_fee+v_remainder,
        'auto_marked_calls',v_processed);
    END IF;
  END LOOP;

  -- If all 90 calls have passed their marking windows but no valid winner
  -- was found, refund the paid entries instead of leaving funds locked.
  IF (SELECT count(*) FROM public.daberna_room_calls WHERE room_id=p_room_id)=90
     AND NOT EXISTS (
       SELECT 1 FROM public.daberna_room_calls
       WHERE room_id=p_room_id AND auto_processed_at IS NULL
     ) THEN
    FOR v_member IN
      SELECT user_id,entry_fee_paid,entry_id
      FROM public.daberna_room_members
      WHERE room_id=p_room_id ORDER BY user_id
    LOOP
      IF v_member.entry_fee_paid AND v_room.entry_fee>0 THEN
        PERFORM public.wallet_post_transaction(v_member.user_id,v_room.entry_fee,'entry_refund',p_room_id,
          'room_refund:'||p_room_id::text||':'||v_member.entry_id::text,
          'بازپرداخت ورودی؛ مسابقه بدون برنده '||v_room.code);
      END IF;
    END LOOP;
    UPDATE public.daberna_rooms SET status='finished',worker_wake_at=NULL
    WHERE id=p_room_id AND status='playing';
    RETURN jsonb_build_object('processed',true,'status','finished_no_winner_refunded',
      'auto_marked_calls',v_processed);
  END IF;

  IF v_room.next_draw_at<=v_now THEN
    SELECT n INTO v_number FROM generate_series(1,90) n
    WHERE NOT EXISTS (SELECT 1 FROM public.daberna_room_calls c WHERE c.room_id=p_room_id AND c.number=n)
    ORDER BY random() LIMIT 1;
    IF v_number IS NULL THEN
      -- All 90 numbers have been drawn. Keep the room alive until every
      -- outstanding 30-second marking window has been processed.
      SELECT min(c.called_at+interval '30 seconds') INTO v_next_auto_at
      FROM public.daberna_room_calls c
      WHERE c.room_id=p_room_id AND c.auto_processed_at IS NULL;

      IF v_next_auto_at IS NOT NULL THEN
        v_room.next_draw_at:=v_now+interval '1 day';
        UPDATE public.daberna_rooms
        SET next_draw_at=v_room.next_draw_at,worker_wake_at=v_next_auto_at
        WHERE id=p_room_id AND status='playing';
        RETURN jsonb_build_object('processed',true,'status','waiting_for_final_marks',
          'next_auto_at',v_next_auto_at,'auto_marked_calls',v_processed);
      END IF;

      -- With valid cards, all players should have completed by number 90.
      -- If data is inconsistent and no winner exists, refund every paid entry.
      FOR v_member IN
        SELECT user_id,entry_fee_paid,entry_id
        FROM public.daberna_room_members
        WHERE room_id=p_room_id ORDER BY user_id
      LOOP
        IF v_member.entry_fee_paid AND v_room.entry_fee>0 THEN
          PERFORM public.wallet_post_transaction(v_member.user_id,v_room.entry_fee,'entry_refund',p_room_id,
            'room_refund:'||p_room_id::text||':'||v_member.entry_id::text,
            'بازپرداخت ورودی؛ مسابقه بدون برنده '||v_room.code);
        END IF;
      END LOOP;
      UPDATE public.daberna_rooms SET status='finished',worker_wake_at=NULL
      WHERE id=p_room_id AND status='playing';
      RETURN jsonb_build_object('processed',true,'status','finished_no_winner_refunded',
        'auto_marked_calls',v_processed);
    END IF;
    INSERT INTO public.daberna_room_calls(room_id,number,called_at) VALUES(p_room_id,v_number,v_now);
    v_drawn:=v_number;
    v_room.next_draw_at:=v_now+interval '7 seconds';
  END IF;

  SELECT min(c.called_at+interval '30 seconds') INTO v_next_auto_at
  FROM public.daberna_room_calls c
  WHERE c.room_id=p_room_id AND c.auto_processed_at IS NULL;
  v_next_wake_at:=CASE
    WHEN v_next_auto_at IS NULL THEN v_room.next_draw_at
    WHEN v_room.next_draw_at IS NULL THEN v_next_auto_at
    ELSE least(v_room.next_draw_at,v_next_auto_at)
  END;

  UPDATE public.daberna_rooms SET next_draw_at=v_room.next_draw_at,worker_wake_at=v_next_wake_at
  WHERE id=p_room_id AND status='playing';
  RETURN jsonb_build_object('processed',true,'drawn_number',v_drawn,
    'auto_marked_calls',v_processed,'winner_ids','[]'::jsonb,
    'next_draw_at',v_room.next_draw_at,'next_auto_at',v_next_auto_at,'worker_wake_at',v_next_wake_at);
END;
$$;
