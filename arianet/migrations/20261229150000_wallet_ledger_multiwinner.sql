-- Wallet ledger, paid room entry/refunds, and simultaneous multi-winner settlement.
-- Amounts are exact Toman values; wallet_balance remains NUMERIC for backwards compatibility.

ALTER TABLE public.daberna_room_members
  ADD COLUMN IF NOT EXISTS entry_fee_paid boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS entry_id uuid NOT NULL DEFAULT gen_random_uuid();

CREATE TABLE IF NOT EXISTS public.wallet_transactions (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  room_id uuid NULL REFERENCES public.daberna_rooms(id) ON DELETE SET NULL,
  transaction_type text NOT NULL CHECK (transaction_type IN ('entry_fee','entry_refund','prize','site_revenue')),
  amount numeric(12,2) NOT NULL CHECK (amount <> 0),
  balance_after numeric(12,2) NOT NULL CHECK (balance_after >= 0),
  idempotency_key text NOT NULL UNIQUE,
  description text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX IF NOT EXISTS wallet_transactions_user_created_idx
  ON public.wallet_transactions(user_id, created_at DESC);

ALTER TABLE public.wallet_transactions ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "Users read their own wallet transactions" ON public.wallet_transactions;
CREATE POLICY "Users read their own wallet transactions"
  ON public.wallet_transactions FOR SELECT TO authenticated
  USING (user_id = auth.uid());
REVOKE ALL ON public.wallet_transactions FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.wallet_transactions TO authenticated;

CREATE TABLE IF NOT EXISTS public.daberna_room_winners (
  room_id uuid NOT NULL REFERENCES public.daberna_rooms(id) ON DELETE CASCADE,
  user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  call_number smallint NOT NULL,
  winner_rank smallint NOT NULL CHECK (winner_rank > 0),
  prize_amount numeric(12,2) NOT NULL DEFAULT 0 CHECK (prize_amount >= 0),
  created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY (room_id, user_id),
  UNIQUE (room_id, winner_rank)
);
ALTER TABLE public.daberna_room_winners ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "Room members can read room winners" ON public.daberna_room_winners;
CREATE POLICY "Room members can read room winners"
  ON public.daberna_room_winners FOR SELECT TO authenticated
  USING (public.is_daberna_room_member(room_id));
REVOKE ALL ON public.daberna_room_winners FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.daberna_room_winners TO authenticated;

-- Keep public player-card fields readable by authenticated users, but never
-- grant direct SELECT on wallet_balance. Wallet amounts are exposed only by
-- get_my_wallet(), which checks auth.uid().
ALTER TABLE public.profiles ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Authenticated users can view player profiles" ON public.profiles;
CREATE POLICY "Authenticated users can view player profiles"
  ON public.profiles FOR SELECT TO authenticated USING (true);

DROP POLICY IF EXISTS "Players can update their own profile" ON public.profiles;
CREATE POLICY "Players can update their own profile"
  ON public.profiles FOR UPDATE TO authenticated
  USING (auth.uid() = id) WITH CHECK (auth.uid() = id);

REVOKE ALL ON public.profiles FROM PUBLIC, anon, authenticated;
GRANT SELECT (id, username, avatar_url, created_at, games_count, wins_count, player_id)
  ON public.profiles TO authenticated;
GRANT UPDATE (username) ON public.profiles TO authenticated;

CREATE OR REPLACE FUNCTION public.wallet_post_transaction(
  p_user_id uuid,
  p_amount numeric,
  p_type text,
  p_room_id uuid,
  p_idempotency_key text,
  p_description text
)
RETURNS numeric
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_balance numeric(12,2);
  v_existing numeric(12,2);
BEGIN
  IF p_user_id IS NULL OR p_amount = 0 OR p_idempotency_key IS NULL OR length(p_idempotency_key) < 8 THEN
    RAISE EXCEPTION 'invalid_wallet_transaction';
  END IF;
  IF p_type NOT IN ('entry_fee','entry_refund','prize','site_revenue') THEN
    RAISE EXCEPTION 'invalid_wallet_transaction_type';
  END IF;

  -- Lock the user's wallet row before checking idempotency. This serializes
  -- concurrent retries for the same user and prevents duplicate debits.
  SELECT COALESCE(wallet_balance,0)::numeric(12,2) INTO v_balance
  FROM public.profiles WHERE id = p_user_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'wallet_profile_not_found'; END IF;

  SELECT balance_after INTO v_existing
  FROM public.wallet_transactions
  WHERE idempotency_key = p_idempotency_key AND user_id = p_user_id;
  IF FOUND THEN RETURN v_existing; END IF;
  IF v_balance + p_amount < 0 THEN RAISE EXCEPTION 'insufficient_funds'; END IF;

  v_balance := (v_balance + p_amount)::numeric(12,2);
  UPDATE public.profiles SET wallet_balance = v_balance WHERE id = p_user_id;
  INSERT INTO public.wallet_transactions
    (user_id, room_id, transaction_type, amount, balance_after, idempotency_key, description)
  VALUES
    (p_user_id, p_room_id, p_type, p_amount, v_balance, p_idempotency_key, p_description);
  RETURN v_balance;
END;
$$;
REVOKE ALL ON FUNCTION public.wallet_post_transaction(uuid,numeric,text,uuid,text,text) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.get_my_wallet()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE
  v_user uuid := auth.uid();
  v_balance numeric(12,2);
  v_transactions jsonb;
BEGIN
  IF v_user IS NULL THEN RAISE EXCEPTION 'authentication_required'; END IF;
  SELECT wallet_balance INTO v_balance FROM public.profiles WHERE id = v_user;
  IF NOT FOUND THEN RAISE EXCEPTION 'profile_required'; END IF;

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'type', x.transaction_type,
    'amount', x.amount,
    'balance_after', x.balance_after,
    'description', x.description,
    'created_at', x.created_at
  ) ORDER BY x.created_at DESC), '[]'::jsonb)
  INTO v_transactions
  FROM (
    SELECT transaction_type, amount, balance_after, description, created_at
    FROM public.wallet_transactions
    WHERE user_id = v_user
    ORDER BY created_at DESC
    LIMIT 25
  ) x;

  RETURN jsonb_build_object('balance', v_balance, 'transactions', v_transactions);
END;
$$;
REVOKE ALL ON FUNCTION public.get_my_wallet() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_my_wallet() TO authenticated;

-- Rooms created before wallet enforcement were never charged. Keep waiting rooms free
-- rather than blocking users or issuing refunds for fees that were never collected.
UPDATE public.daberna_rooms r
SET entry_fee = 0
WHERE r.status IN ('waiting','playing') AND r.entry_fee > 0
  AND NOT EXISTS (
    SELECT 1 FROM public.daberna_room_members m
    WHERE m.room_id=r.id AND m.entry_fee_paid
  );
UPDATE public.daberna_room_members m
SET entry_fee_paid = true
FROM public.daberna_rooms r
WHERE r.id = m.room_id AND r.status IN ('waiting','playing') AND r.entry_fee = 0;

CREATE OR REPLACE FUNCTION public.create_daberna_room(p_card jsonb, p_entry_fee bigint)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE
  v_user uuid := auth.uid();
  v_name text;
  v_room public.daberna_rooms%rowtype;
  v_code text;
  v_try integer := 0;
  v_entry_id uuid := gen_random_uuid();
BEGIN
  IF v_user IS NULL THEN RAISE EXCEPTION 'authentication_required'; END IF;
  IF NOT public.is_valid_daberna_card(p_card) THEN RAISE EXCEPTION 'invalid_card'; END IF;
  IF p_entry_fee NOT IN (50000, 100000, 500000) THEN RAISE EXCEPTION 'invalid_entry_fee'; END IF;
  SELECT username INTO v_name FROM public.profiles WHERE id = v_user;
  IF v_name IS NULL THEN RAISE EXCEPTION 'profile_required'; END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended(v_user::text, 0));

  SELECT * INTO v_room FROM public.daberna_rooms
  WHERE host_id = v_user AND status IN ('waiting','playing')
  ORDER BY created_at DESC LIMIT 1 FOR UPDATE;
  IF FOUND THEN
    RETURN jsonb_build_object('room_id',v_room.id,'code',v_room.code,'status',v_room.status,
      'entry_fee',v_room.entry_fee,'already_exists',true);
  END IF;

  LOOP
    v_code := (floor(random() * 90000)::integer + 10000)::text;
    BEGIN
      INSERT INTO public.daberna_rooms(code,host_id,entry_fee)
      VALUES (v_code,v_user,p_entry_fee) RETURNING * INTO v_room;
      EXIT;
    EXCEPTION WHEN unique_violation THEN
      SELECT * INTO v_room FROM public.daberna_rooms
      WHERE host_id=v_user AND status IN ('waiting','playing')
      ORDER BY created_at DESC LIMIT 1;
      IF FOUND THEN
        RETURN jsonb_build_object('room_id',v_room.id,'code',v_room.code,'status',v_room.status,
          'entry_fee',v_room.entry_fee,'already_exists',true);
      END IF;
      v_try := v_try + 1;
      IF v_try >= 20 THEN RAISE EXCEPTION 'room_code_generation_failed'; END IF;
    END;
  END LOOP;

  PERFORM public.wallet_post_transaction(v_user,-p_entry_fee,'entry_fee',v_room.id,
    'room_entry:'||v_room.id::text||':'||v_entry_id::text,'ورودی میز '||v_room.code);
  INSERT INTO public.daberna_room_members(room_id,user_id,username,card,entry_fee_paid,entry_id)
  VALUES (v_room.id,v_user,v_name,p_card,true,v_entry_id);

  RETURN jsonb_build_object('room_id',v_room.id,'code',v_room.code,'status',v_room.status,
    'entry_fee',v_room.entry_fee,'already_exists',false);
END;
$$;
REVOKE ALL ON FUNCTION public.create_daberna_room(jsonb,bigint) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_daberna_room(jsonb,bigint) TO authenticated;

CREATE OR REPLACE FUNCTION public.join_daberna_room_by_id(p_room_id uuid,p_card jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE
  v_user uuid := auth.uid();
  v_name text;
  v_room public.daberna_rooms%rowtype;
  v_count integer;
  v_entry_id uuid := gen_random_uuid();
BEGIN
  IF v_user IS NULL THEN RAISE EXCEPTION 'authentication_required'; END IF;
  IF NOT public.is_valid_daberna_card(p_card) THEN RAISE EXCEPTION 'invalid_card'; END IF;
  SELECT username INTO v_name FROM public.profiles WHERE id=v_user;
  IF v_name IS NULL THEN RAISE EXCEPTION 'profile_required'; END IF;

  SELECT * INTO v_room FROM public.daberna_rooms WHERE id=p_room_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'room_not_found'; END IF;
  IF v_room.status <> 'waiting' THEN RAISE EXCEPTION 'room_not_waiting'; END IF;
  IF EXISTS (SELECT 1 FROM public.daberna_room_members WHERE room_id=v_room.id AND user_id=v_user) THEN
    RETURN jsonb_build_object('room_id',v_room.id,'code',v_room.code,'already_joined',true);
  END IF;
  SELECT count(*) INTO v_count FROM public.daberna_room_members WHERE room_id=v_room.id;
  IF v_count >= v_room.max_players THEN RAISE EXCEPTION 'room_full'; END IF;

  IF v_room.entry_fee > 0 THEN
    PERFORM public.wallet_post_transaction(v_user,-v_room.entry_fee,'entry_fee',v_room.id,
      'room_entry:'||v_room.id::text||':'||v_entry_id::text,'ورودی میز '||v_room.code);
  END IF;
  INSERT INTO public.daberna_room_members(room_id,user_id,username,card,entry_fee_paid,entry_id)
  VALUES (v_room.id,v_user,v_name,p_card,true,v_entry_id);
  RETURN jsonb_build_object('room_id',v_room.id,'code',v_room.code,'already_joined',false);
END;
$$;
REVOKE ALL ON FUNCTION public.join_daberna_room_by_id(uuid,jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.join_daberna_room_by_id(uuid,jsonb) TO authenticated;

CREATE OR REPLACE FUNCTION public.join_daberna_room(p_code text,p_card jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE v_room_id uuid;
BEGIN
  SELECT id INTO v_room_id FROM public.daberna_rooms WHERE code=upper(trim(p_code));
  IF v_room_id IS NULL THEN RAISE EXCEPTION 'room_not_found'; END IF;
  RETURN public.join_daberna_room_by_id(v_room_id,p_card);
END;
$$;
REVOKE ALL ON FUNCTION public.join_daberna_room(text,jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.join_daberna_room(text,jsonb) TO authenticated;

CREATE OR REPLACE FUNCTION public.delete_daberna_room(p_room_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE
  v_room public.daberna_rooms%rowtype;
  v_member record;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'authentication_required'; END IF;
  SELECT * INTO v_room FROM public.daberna_rooms WHERE id=p_room_id FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('deleted',true); END IF;
  IF v_room.host_id <> auth.uid() THEN RAISE EXCEPTION 'host_only'; END IF;
  IF v_room.status <> 'waiting' THEN RAISE EXCEPTION 'cannot_delete_started_room'; END IF;

  FOR v_member IN SELECT user_id,entry_fee_paid,entry_id FROM public.daberna_room_members
    WHERE room_id=p_room_id ORDER BY user_id FOR UPDATE
  LOOP
    IF v_member.entry_fee_paid AND v_room.entry_fee > 0 THEN
      PERFORM public.wallet_post_transaction(v_member.user_id,v_room.entry_fee,'entry_refund',p_room_id,
        'room_refund:'||p_room_id::text||':'||v_member.entry_id::text,'بازگشت ورودی میز '||v_room.code);
    END IF;
  END LOOP;
  DELETE FROM public.daberna_rooms WHERE id=p_room_id;
  RETURN jsonb_build_object('deleted',true,'room_id',p_room_id);
END;
$$;
REVOKE ALL ON FUNCTION public.delete_daberna_room(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.delete_daberna_room(uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.leave_daberna_room(p_room_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE
  v_room public.daberna_rooms%rowtype;
  v_member public.daberna_room_members%rowtype;
  v_count integer;
  v_next_host uuid;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'authentication_required'; END IF;
  SELECT * INTO v_room FROM public.daberna_rooms WHERE id=p_room_id FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('left',true); END IF;
  IF v_room.status <> 'waiting' THEN RAISE EXCEPTION 'cannot_leave_started_room'; END IF;
  SELECT * INTO v_member FROM public.daberna_room_members
    WHERE room_id=p_room_id AND user_id=auth.uid() FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'room_membership_required'; END IF;
  SELECT count(*) INTO v_count FROM public.daberna_room_members WHERE room_id=p_room_id;

  IF v_member.entry_fee_paid AND v_room.entry_fee > 0 THEN
    PERFORM public.wallet_post_transaction(auth.uid(),v_room.entry_fee,'entry_refund',p_room_id,
      'room_refund:'||p_room_id::text||':'||v_member.entry_id::text,'بازگشت ورودی میز '||v_room.code);
  END IF;

  IF v_room.host_id=auth.uid() AND v_count>1 THEN
    SELECT user_id INTO v_next_host FROM public.daberna_room_members
      WHERE room_id=p_room_id AND user_id<>auth.uid() ORDER BY joined_at LIMIT 1;
    UPDATE public.daberna_rooms SET host_id=v_next_host WHERE id=p_room_id;
  END IF;
  DELETE FROM public.daberna_room_members WHERE room_id=p_room_id AND user_id=auth.uid();
  IF v_room.host_id=auth.uid() AND v_count=1 THEN
    DELETE FROM public.daberna_rooms WHERE id=p_room_id;
  END IF;
  RETURN jsonb_build_object('left',true,'new_host_id',v_next_host);
END;
$$;
REVOKE ALL ON FUNCTION public.leave_daberna_room(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.leave_daberna_room(uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.start_daberna_room(p_room_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE
  v_room public.daberna_rooms%rowtype;
  v_count integer;
  v_unpaid integer;
  v_start timestamptz := clock_timestamp();
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'authentication_required'; END IF;
  SELECT * INTO v_room FROM public.daberna_rooms WHERE id=p_room_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'room_not_found'; END IF;
  IF v_room.host_id<>auth.uid() THEN RAISE EXCEPTION 'host_only'; END IF;
  IF v_room.status<>'waiting' THEN RAISE EXCEPTION 'room_not_waiting'; END IF;
  SELECT count(*),count(*) FILTER (WHERE NOT entry_fee_paid)
    INTO v_count,v_unpaid FROM public.daberna_room_members WHERE room_id=p_room_id;
  IF v_count<2 THEN RAISE EXCEPTION 'need_two_players'; END IF;
  IF v_unpaid>0 THEN RAISE EXCEPTION 'room_entry_unpaid'; END IF;

  UPDATE public.daberna_rooms SET status='playing',started_at=v_start,
    next_draw_at=v_start+interval '7 seconds',worker_wake_at=v_start+interval '7 seconds'
  WHERE id=p_room_id;
  RETURN jsonb_build_object('started',true,'next_draw_at',v_start+interval '7 seconds');
END;
$$;
REVOKE ALL ON FUNCTION public.start_daberna_room(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.start_daberna_room(uuid) TO authenticated;

-- Manual marks are accepted only during the 30-second window. A winner is never
-- declared here: all eligible players are evaluated together when that call expires.
CREATE OR REPLACE FUNCTION public.mark_daberna_number(p_room_id uuid,p_number integer)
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
  RETURN jsonb_build_object('marked',true,'winner_id',NULL,'evaluation_at',v_call.called_at+interval '30 seconds');
END;
$$;
REVOKE ALL ON FUNCTION public.mark_daberna_number(uuid,integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.mark_daberna_number(uuid,integer) TO authenticated;

CREATE OR REPLACE FUNCTION public.get_daberna_room_state(p_room_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE
  v_room public.daberna_rooms%rowtype;
  v_members jsonb;
  v_calls jsonb;
  v_winners jsonb;
BEGIN
  IF auth.uid() IS NULL OR NOT public.is_daberna_room_member(p_room_id) THEN
    RAISE EXCEPTION 'room_membership_required';
  END IF;
  SELECT * INTO v_room FROM public.daberna_rooms WHERE id=p_room_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'room_not_found'; END IF;

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'user_id',m.user_id,'username',m.username,
    'card',CASE WHEN m.user_id=auth.uid() THEN m.card ELSE NULL END,
    'marks',to_jsonb(m.marks),'joined_at',m.joined_at,'is_host',m.user_id=v_room.host_id
  ) ORDER BY m.joined_at),'[]'::jsonb)
  INTO v_members FROM public.daberna_room_members m WHERE m.room_id=p_room_id;

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'number',c.number,'called_at',c.called_at,'auto_processed_at',c.auto_processed_at
  ) ORDER BY c.called_at),'[]'::jsonb)
  INTO v_calls FROM public.daberna_room_calls c WHERE c.room_id=p_room_id;

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'user_id',w.user_id,'username',m.username,'call_number',w.call_number,
    'rank',w.winner_rank,'prize_amount',w.prize_amount
  ) ORDER BY w.winner_rank),'[]'::jsonb)
  INTO v_winners
  FROM public.daberna_room_winners w
  JOIN public.daberna_room_members m ON m.room_id=w.room_id AND m.user_id=w.user_id
  WHERE w.room_id=p_room_id;

  RETURN jsonb_build_object(
    'room',jsonb_build_object('id',v_room.id,'code',v_room.code,'host_id',v_room.host_id,
      'status',v_room.status,'max_players',v_room.max_players,'entry_fee',v_room.entry_fee,
      'next_draw_at',v_room.next_draw_at,'winner_id',v_room.winner_id),
    'members',v_members,'calls',v_calls,'winners',v_winners
  );
END;
$$;
REVOKE ALL ON FUNCTION public.get_daberna_room_state(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_daberna_room_state(uuid) TO authenticated;

-- The Edge Worker authenticates to PostgREST with the anon key. Its claim RPC
-- independently validates the same private worker token before returning a claim.
REVOKE ALL ON FUNCTION public.daberna_worker_claim(
  uuid,timestamptz,timestamptz,text
) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.daberna_worker_claim(
  uuid,timestamptz,timestamptz,text
) TO anon;

-- The worker processes each call only after its own 30-second deadline. It marks
-- that number for everyone at once, then settles every newly-complete card in one batch.
CREATE OR REPLACE FUNCTION public.daberna_worker_claim(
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
  v_claimed boolean := false;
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
    RETURN jsonb_build_object('claimed',false,'reason','stale_schedule');
  END IF;

  DELETE FROM private.daberna_worker_leases
  WHERE room_id=p_room_id AND claimed_until<=v_now-interval '1 day';

  INSERT INTO private.daberna_worker_leases(room_id,expected_worker_wake_at,claimed_until)
  VALUES (p_room_id,p_expected_worker_wake_at,v_now+interval '9 seconds')
  ON CONFLICT (room_id,expected_worker_wake_at) DO UPDATE
    SET claimed_until=EXCLUDED.claimed_until
    WHERE private.daberna_worker_leases.claimed_until<=v_now
  RETURNING true INTO v_claimed;

  IF NOT coalesce(v_claimed,false) THEN
    RETURN jsonb_build_object('claimed',false,'reason','already_claimed');
  END IF;

  RETURN jsonb_build_object(
    'claimed',true,
    'wait_ms',greatest(0,ceil(extract(epoch FROM(v_room.worker_wake_at-v_now))*1000)::integer)
  );
END;
$$;
REVOKE ALL ON FUNCTION public.daberna_worker_claim(uuid,timestamptz,timestamptz,text) FROM PUBLIC, authenticated;
GRANT EXECUTE ON FUNCTION public.daberna_worker_claim(uuid,timestamptz,timestamptz,text) TO anon;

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
      AND NOT EXISTS (
        SELECT 1 FROM jsonb_array_elements(m.card) r(row_data)
        CROSS JOIN jsonb_array_elements(r.row_data) c(cell)
        WHERE c.cell<>'null'::jsonb
          AND NOT (
            (c.cell #>> '{}')::integer=ANY(m.marks)
            AND EXISTS (
              SELECT 1 FROM public.daberna_room_calls matured_call
              WHERE matured_call.room_id=p_room_id
                AND matured_call.number=(c.cell #>> '{}')::integer
                AND matured_call.auto_processed_at IS NOT NULL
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
REVOKE ALL ON FUNCTION public.daberna_worker_tick(uuid,timestamptz,timestamptz,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.daberna_worker_tick(uuid,timestamptz,timestamptz,text) TO anon;


-- Close the legacy one-argument room-creation overload, if an older deployment left it behind.
DO $$
BEGIN
  IF to_regprocedure('public.create_daberna_room(jsonb)') IS NOT NULL THEN
    EXECUTE 'REVOKE ALL ON FUNCTION public.create_daberna_room(jsonb) FROM PUBLIC, anon, authenticated';
  END IF;
END;
$$;
