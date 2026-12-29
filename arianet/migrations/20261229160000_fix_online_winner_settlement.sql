CREATE OR REPLACE FUNCTION public.daberna_settle_room_winners(p_room_id uuid, p_call_number integer)
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_room public.daberna_rooms%rowtype;
  v_winners uuid[];
  v_winner_count integer;
  v_admin_id uuid;
  v_total numeric(12,2);
  v_site_fee numeric(12,2);
  v_prize_pool numeric(12,2);
  v_each numeric(12,2);
  v_remainder numeric(12,2);
  v_user_id uuid;
  v_rank integer;
BEGIN
  SELECT * INTO v_room FROM public.daberna_rooms WHERE id=p_room_id FOR UPDATE;
  IF NOT FOUND OR v_room.status<>'playing' THEN
    RETURN jsonb_build_object('settled',false,'reason','room_not_playing');
  END IF;
  SELECT array_agg(m.user_id ORDER BY m.joined_at,m.user_id) INTO v_winners
  FROM public.daberna_room_members m
  WHERE m.room_id=p_room_id
    AND NOT EXISTS (SELECT 1 FROM public.daberna_room_winners w
      WHERE w.room_id=p_room_id AND w.user_id=m.user_id)
    AND NOT EXISTS (
      SELECT 1 FROM jsonb_array_elements(m.card) r(row_data)
      CROSS JOIN jsonb_array_elements(r.row_data) c(cell)
      WHERE c.cell<>'null'::jsonb AND NOT ((c.cell #>> '{}')::integer=ANY(m.marks))
    );
  v_winner_count:=COALESCE(cardinality(v_winners),0);
  IF v_winner_count=0 THEN RETURN jsonb_build_object('settled',false,'reason','no_winner'); END IF;

  SELECT COALESCE(sum(r.entry_fee),0) INTO v_total
  FROM public.daberna_room_members m CROSS JOIN public.daberna_rooms r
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
    VALUES (p_room_id,v_user_id,p_call_number,v_rank,v_each);
    IF v_each>0 THEN
      PERFORM public.wallet_post_transaction(v_user_id,v_each,'prize',p_room_id,
        'room_prize:'||p_room_id::text||':'||v_user_id::text,'جایزه مسابقه میز '||v_room.code);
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
  UPDATE public.daberna_rooms SET status='finished',winner_id=v_winners[1],worker_wake_at=NULL
  WHERE id=p_room_id AND status='playing';
  RETURN jsonb_build_object('settled',true,'winner_ids',to_jsonb(v_winners),
    'call_number',p_call_number,'prize_each',v_each,'site_revenue',v_site_fee+v_remainder);
END;
$function$;
REVOKE ALL ON FUNCTION public.daberna_settle_room_winners(uuid,integer) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.daberna_settle_room_winners(uuid,integer) FROM anon, authenticated;
CREATE OR REPLACE FUNCTION public.mark_daberna_number(p_room_id uuid, p_number integer)
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
 SET search_path TO 'public', 'auth', 'pg_temp'
AS $function$
DECLARE
  v_call public.daberna_room_calls%rowtype;
  v_member public.daberna_room_members%rowtype;
  v_settlement jsonb;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'authentication_required'; END IF;
  PERFORM 1 FROM public.daberna_rooms WHERE id=p_room_id AND status='playing' FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'room_not_playing'; END IF;
  SELECT * INTO v_member FROM public.daberna_room_members
    WHERE room_id=p_room_id AND user_id=auth.uid() FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'room_membership_required'; END IF;
  SELECT * INTO v_call FROM public.daberna_room_calls WHERE room_id=p_room_id AND number=p_number;
  IF NOT FOUND THEN RAISE EXCEPTION 'number_not_called'; END IF;
  IF v_call.called_at+interval '30 seconds'<=clock_timestamp() THEN RAISE EXCEPTION 'mark_window_expired'; END IF;
  IF NOT EXISTS (
    SELECT 1 FROM jsonb_array_elements(v_member.card) r(row_data)
    CROSS JOIN jsonb_array_elements(r.row_data) c(cell)
    WHERE c.cell<>'null'::jsonb AND (c.cell #>> '{}')::integer=p_number
  ) THEN RAISE EXCEPTION 'number_not_on_your_card'; END IF;
  UPDATE public.daberna_room_members
    SET marks=CASE WHEN p_number=ANY(marks) THEN marks ELSE array_append(marks,p_number) END
    WHERE room_id=p_room_id AND user_id=auth.uid();
  v_settlement:=public.daberna_settle_room_winners(p_room_id,p_number);
  RETURN jsonb_build_object('marked',true,'settlement',v_settlement,
    'evaluation_at',v_call.called_at+interval '30 seconds');
END;
$function$;

CREATE OR REPLACE FUNCTION public.process_daberna_auto_marks(p_room_id uuid)
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
 SET search_path TO 'public', 'auth', 'pg_temp'
AS $function$
DECLARE
  v_call_number integer;
  v_marked_rows integer:=0;
  v_settlement jsonb;
BEGIN
  IF auth.uid() IS NULL OR NOT public.is_daberna_room_member(p_room_id) THEN
    RAISE EXCEPTION 'room_membership_required';
  END IF;
  PERFORM 1 FROM public.daberna_rooms WHERE id=p_room_id AND status='playing' FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'room_not_playing'; END IF;
  SELECT min(number) INTO v_call_number FROM public.daberna_room_calls
  WHERE room_id=p_room_id AND called_at<=clock_timestamp()-interval '30 seconds'
    AND auto_processed_at IS NULL;
  UPDATE public.daberna_room_members m
  SET marks=CASE WHEN c.number=ANY(m.marks) THEN m.marks ELSE array_append(m.marks,c.number) END
  FROM public.daberna_room_calls c
  WHERE c.room_id=p_room_id AND c.called_at<=clock_timestamp()-interval '30 seconds'
    AND c.auto_processed_at IS NULL AND m.room_id=p_room_id
    AND EXISTS (
      SELECT 1 FROM jsonb_array_elements(m.card) r(row_data)
      CROSS JOIN jsonb_array_elements(r.row_data) cell(cell)
      WHERE cell.cell<>'null'::jsonb AND (cell.cell #>> '{}')::integer=c.number
    );
  GET DIAGNOSTICS v_marked_rows=ROW_COUNT;
  UPDATE public.daberna_room_calls SET auto_processed_at=clock_timestamp()
  WHERE room_id=p_room_id AND called_at<=clock_timestamp()-interval '30 seconds'
    AND auto_processed_at IS NULL;
  IF v_call_number IS NOT NULL THEN
    v_settlement:=public.daberna_settle_room_winners(p_room_id,v_call_number);
  ELSE
    v_settlement:=jsonb_build_object('settled',false,'reason','no_matured_calls');
  END IF;
  RETURN jsonb_build_object('processed',true,'marked_member_rows',v_marked_rows,'settlement',v_settlement);
END;
$function$;

CREATE OR REPLACE FUNCTION public.daberna_worker_tick(p_room_id uuid, p_expected_next_draw_at timestamp with time zone, p_expected_worker_wake_at timestamp with time zone, p_token text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'extensions', 'pg_temp'
AS $function$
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
  v_settlement jsonb;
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
    FROM public.daberna_room_calls WHERE room_id=p_room_id AND called_at=v_call.called_at;
    v_settlement:=public.daberna_settle_room_winners(p_room_id,v_settlement_number);
    IF COALESCE((v_settlement->>'settled')::boolean,false) THEN
      RETURN v_settlement || jsonb_build_object('processed',true,'auto_marked_calls',v_processed);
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
    UPDATE public.daberna_room_members m
    SET marks=CASE WHEN v_number=ANY(m.marks) THEN m.marks ELSE array_append(m.marks,v_number) END
    WHERE m.room_id=p_room_id AND NOT (v_number=ANY(m.marks))
      AND EXISTS (
        SELECT 1 FROM jsonb_array_elements(m.card) r(row_data)
        CROSS JOIN jsonb_array_elements(r.row_data) c(cell)
        WHERE c.cell<>'null'::jsonb AND (c.cell #>> '{}')::integer=v_number
      )
      AND (
        SELECT count(*) FROM jsonb_array_elements(m.card) r(row_data)
        CROSS JOIN jsonb_array_elements(r.row_data) c(cell)
        WHERE c.cell<>'null'::jsonb AND NOT ((c.cell #>> '{}')::integer=ANY(m.marks))
      )=1;
    v_settlement:=public.daberna_settle_room_winners(p_room_id,v_number);
    IF COALESCE((v_settlement->>'settled')::boolean,false) THEN
      RETURN v_settlement || jsonb_build_object('processed',true,'drawn_number',v_drawn,
        'auto_marked_calls',v_processed,'automatic_last_number',true);
    END IF;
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
$function$
