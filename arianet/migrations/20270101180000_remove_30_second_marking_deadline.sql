-- Remove the 30-second marking deadline and blanket auto-marking.
-- Human marks remain valid for any previously called number, indefinitely while
-- the room is playing. Winner evaluation happens on the normal seven-second
-- server tick, giving all players the same interval to complete a card.

CREATE OR REPLACE FUNCTION public.daberna_settle_room_winners(p_room_id uuid, p_call_number integer)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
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

  -- A player wins by completing any one of their three 15-number cards.
  -- Evaluate every player in one query so simultaneous winners are retained.
  SELECT array_agg(m.user_id ORDER BY m.joined_at,m.user_id) INTO v_winners
  FROM public.daberna_room_members m
  WHERE m.room_id=p_room_id
    AND NOT EXISTS (
      SELECT 1 FROM public.daberna_room_winners w
      WHERE w.room_id=p_room_id AND w.user_id=m.user_id
    )
    AND EXISTS (
      SELECT 1
      FROM generate_series(0,2) AS card_index(card_no)
      WHERE NOT EXISTS (
        SELECT 1
        FROM jsonb_array_elements(m.card) WITH ORDINALITY r(row_data,row_no)
        CROSS JOIN jsonb_array_elements(r.row_data) c(cell)
        WHERE r.row_no BETWEEN card_index.card_no*3+1 AND card_index.card_no*3+3
          AND c.cell<>'null'::jsonb
          AND NOT ((c.cell #>> '{}')::integer=ANY(m.marks))
      )
    );

  v_winner_count:=COALESCE(cardinality(v_winners),0);
  IF v_winner_count=0 THEN
    RETURN jsonb_build_object('settled',false,'reason','no_winner');
  END IF;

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
    VALUES(p_room_id,v_user_id,p_call_number,v_rank,v_each);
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

  UPDATE public.daberna_rooms
  SET status='finished',winner_id=v_winners[1],worker_wake_at=NULL
  WHERE id=p_room_id AND status='playing';

  RETURN jsonb_build_object('settled',true,'winner_ids',to_jsonb(v_winners),
    'call_number',p_call_number,'prize_each',v_each,'site_revenue',v_site_fee+v_remainder);
END;
$$;

CREATE OR REPLACE FUNCTION public.mark_daberna_number(p_room_id uuid, p_number integer)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE
  v_call public.daberna_room_calls%rowtype;
  v_member public.daberna_room_members%rowtype;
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
    SELECT 1 FROM jsonb_array_elements(v_member.card) AS r(row_data)
    CROSS JOIN jsonb_array_elements(r.row_data) AS c(cell)
    WHERE c.cell<>'null'::jsonb AND (c.cell #>> '{}')::integer=p_number
  ) THEN
    RAISE EXCEPTION 'number_not_on_your_card';
  END IF;

  UPDATE public.daberna_room_members
  SET marks=CASE WHEN p_number=ANY(marks) THEN marks ELSE array_append(marks,p_number) END
  WHERE room_id=p_room_id AND user_id=auth.uid();

  RETURN jsonb_build_object('marked',true,'winner_id',NULL);
END;
$$;

REVOKE ALL ON FUNCTION public.mark_daberna_number(uuid,integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.mark_daberna_number(uuid,integer) TO authenticated;

-- Keep the existing worker authentication/lease protocol. The worker now checks
-- winners every seven seconds, draws every seven seconds, and refunds only once
-- all 90 numbers have been called and no card has won.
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

  SELECT * INTO v_room FROM public.daberna_rooms WHERE id=p_room_id FOR UPDATE;
  v_now:=clock_timestamp();
  IF NOT FOUND OR v_room.status<>'playing'
     OR v_room.next_draw_at IS DISTINCT FROM p_expected_next_draw_at
     OR v_room.worker_wake_at IS DISTINCT FROM p_expected_worker_wake_at THEN
    RETURN jsonb_build_object('processed',false,'reason','stale_schedule');
  END IF;

  IF v_room.worker_wake_at>v_now THEN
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

  SELECT number INTO v_last_call
  FROM public.daberna_room_calls
  WHERE room_id=p_room_id
  ORDER BY called_at DESC,number
  LIMIT 1;

  v_settlement:=public.daberna_settle_room_winners(p_room_id,COALESCE(v_last_call,0));
  IF COALESCE((v_settlement->>'settled')::boolean,false) THEN
    RETURN jsonb_build_object('processed',true,'settlement',v_settlement);
  END IF;

  IF (SELECT count(*) FROM public.daberna_room_calls WHERE room_id=p_room_id)>=90 THEN
    FOR v_member IN
      SELECT user_id,entry_fee_paid,entry_id
      FROM public.daberna_room_members
      WHERE room_id=p_room_id
      ORDER BY user_id
    LOOP
      IF v_member.entry_fee_paid AND v_room.entry_fee>0 THEN
        PERFORM public.wallet_post_transaction(v_member.user_id,v_room.entry_fee,'entry_refund',p_room_id,
          'room_refund:'||p_room_id::text||':'||v_member.entry_id::text,
          'بازپرداخت ورودی؛ مسابقه بدون برنده '||v_room.code);
      END IF;
    END LOOP;

    UPDATE public.daberna_rooms SET status='finished',worker_wake_at=NULL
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
  UPDATE public.daberna_rooms SET worker_wake_at=v_next_wake_at
  WHERE id=p_room_id AND status='playing';

  RETURN jsonb_build_object('processed',true,'drawn_number',NULL,
    'next_draw_at',v_room.next_draw_at,'worker_wake_at',v_next_wake_at);
END;
$$;

REVOKE ALL ON FUNCTION public.daberna_worker_tick(uuid,timestamptz,timestamptz,text)
  FROM PUBLIC, authenticated;
GRANT EXECUTE ON FUNCTION public.daberna_worker_tick(uuid,timestamptz,timestamptz,text)
  TO anon;
