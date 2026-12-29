-- Daberna owner-only admin panel and server-enforced controls.
-- The owner is the profile with immutable public player_id 1000001.

ALTER TABLE public.profiles
  ADD COLUMN IF NOT EXISTS is_suspended boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS suspended_until timestamptz,
  ADD COLUMN IF NOT EXISTS suspension_reason text;

-- Remove broad profile UPDATE grants; restore only harmless self-service fields.
REVOKE UPDATE ON public.profiles FROM PUBLIC, anon, authenticated;
REVOKE UPDATE (wallet_balance, player_id, games_count, wins_count,
  is_suspended, suspended_until, suspension_reason)
  ON public.profiles FROM PUBLIC, anon, authenticated;
GRANT UPDATE (username, avatar_url) ON public.profiles TO authenticated;

CREATE TABLE IF NOT EXISTS public.daberna_admin_settings (
  singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
  max_players_per_room smallint NOT NULL DEFAULT 20 CHECK (max_players_per_room BETWEEN 2 AND 20),
  max_active_rooms smallint NOT NULL DEFAULT 3 CHECK (max_active_rooms BETWEEN 1 AND 10),
  entry_fee_options bigint[] NOT NULL DEFAULT ARRAY[50000,100000,500000]::bigint[],
  updated_at timestamptz NOT NULL DEFAULT now(),
  updated_by uuid REFERENCES auth.users(id)
);
INSERT INTO public.daberna_admin_settings(singleton)
VALUES (true) ON CONFLICT (singleton) DO NOTHING;
ALTER TABLE public.daberna_admin_settings ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.daberna_admin_settings FROM PUBLIC, anon, authenticated;

CREATE TABLE IF NOT EXISTS public.daberna_admin_audit (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  actor_id uuid NOT NULL REFERENCES auth.users(id),
  action text NOT NULL,
  target_type text NOT NULL,
  target_id text,
  reason text,
  details jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX IF NOT EXISTS daberna_admin_audit_created_idx
  ON public.daberna_admin_audit(created_at DESC);
ALTER TABLE public.daberna_admin_audit ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.daberna_admin_audit FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.daberna_admin_require()
RETURNS uuid
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE v_uid uuid := auth.uid();
BEGIN
  IF v_uid IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.profiles p
    WHERE p.id = v_uid AND p.player_id = 1000001
  ) THEN RAISE EXCEPTION 'admin_only'; END IF;
  RETURN v_uid;
END;
$$;
REVOKE ALL ON FUNCTION public.daberna_admin_require() FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.daberna_admin_audit_write(
  p_action text, p_target_type text, p_target_id text,
  p_reason text DEFAULT NULL, p_details jsonb DEFAULT '{}'::jsonb
) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
BEGIN
  PERFORM public.daberna_admin_require();
  INSERT INTO public.daberna_admin_audit(actor_id,action,target_type,target_id,reason,details)
  VALUES (auth.uid(),p_action,p_target_type,p_target_id,nullif(trim(p_reason),''),coalesce(p_details,'{}'::jsonb));
END;
$$;
REVOKE ALL ON FUNCTION public.daberna_admin_audit_write(text,text,text,text,jsonb) FROM PUBLIC, anon, authenticated;

-- Every new room must respect owner-controlled global capacity and entry-fee options.
CREATE OR REPLACE FUNCTION public.daberna_admin_enforce_room_settings()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE s public.daberna_admin_settings%rowtype; n integer;
BEGIN
  SELECT * INTO s FROM public.daberna_admin_settings WHERE singleton=true;
  IF NOT FOUND THEN RAISE EXCEPTION 'admin_settings_missing'; END IF;
  PERFORM pg_advisory_xact_lock(716205291);
  IF NEW.entry_fee <> 0 AND NOT (NEW.entry_fee = ANY(s.entry_fee_options)) THEN
    RAISE EXCEPTION 'entry_fee_disabled';
  END IF;
  SELECT count(*) INTO n FROM public.daberna_rooms WHERE status IN ('waiting','playing');
  IF n >= s.max_active_rooms THEN RAISE EXCEPTION 'active_room_limit'; END IF;
  NEW.max_players := s.max_players_per_room;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS daberna_admin_room_settings ON public.daberna_rooms;
CREATE TRIGGER daberna_admin_room_settings
BEFORE INSERT ON public.daberna_rooms
FOR EACH ROW EXECUTE FUNCTION public.daberna_admin_enforce_room_settings();

-- Suspended accounts cannot join rooms or alter their marks.
CREATE OR REPLACE FUNCTION public.daberna_admin_guard_member()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
BEGIN
  IF auth.uid() = NEW.user_id AND EXISTS (
    SELECT 1 FROM public.profiles p
    WHERE p.id=NEW.user_id AND p.is_suspended
      AND (p.suspended_until IS NULL OR p.suspended_until > now())
  ) THEN RAISE EXCEPTION 'player_suspended'; END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS daberna_admin_member_guard ON public.daberna_room_members;
CREATE TRIGGER daberna_admin_member_guard
BEFORE INSERT OR UPDATE OF marks ON public.daberna_room_members
FOR EACH ROW EXECUTE FUNCTION public.daberna_admin_guard_member();

CREATE OR REPLACE FUNCTION public.daberna_admin_overview()
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
BEGIN
  PERFORM public.daberna_admin_require();
  RETURN jsonb_build_object(
    'total_users',(SELECT count(*) FROM public.profiles),
    'active_rooms',(SELECT count(*) FROM public.daberna_rooms WHERE status IN ('waiting','playing')),
    'waiting_rooms',(SELECT count(*) FROM public.daberna_rooms WHERE status='waiting'),
    'playing_rooms',(SELECT count(*) FROM public.daberna_rooms WHERE status='playing'),
    'finished_rooms',(SELECT count(*) FROM public.daberna_rooms WHERE status='finished'),
    'suspended_users',(SELECT count(*) FROM public.profiles WHERE is_suspended AND (suspended_until IS NULL OR suspended_until>now())),
    'wallet_total',(SELECT coalesce(sum(wallet_balance),0) FROM public.profiles),
    'entry_fees_total',(SELECT coalesce(sum(-amount),0) FROM public.wallet_transactions WHERE transaction_type='entry_fee'),
    'site_revenue_total',(SELECT coalesce(sum(amount),0) FROM public.wallet_transactions WHERE transaction_type='site_revenue'),
    'prizes_total',(SELECT coalesce(sum(amount),0) FROM public.wallet_transactions WHERE transaction_type='prize'),
    'today_revenue',(SELECT coalesce(sum(amount),0) FROM public.wallet_transactions WHERE transaction_type='site_revenue' AND (created_at AT TIME ZONE 'Asia/Tehran')::date=(now() AT TIME ZONE 'Asia/Tehran')::date),
    'month_revenue',(SELECT coalesce(sum(amount),0) FROM public.wallet_transactions WHERE transaction_type='site_revenue' AND date_trunc('month',created_at AT TIME ZONE 'Asia/Tehran')=date_trunc('month',now() AT TIME ZONE 'Asia/Tehran'))
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.daberna_admin_list_users(p_search text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
BEGIN
  PERFORM public.daberna_admin_require();
  RETURN coalesce((
    SELECT jsonb_agg(to_jsonb(q) ORDER BY q.player_id)
    FROM (
      SELECT p.id,p.player_id,p.username,p.created_at,p.games_count,p.wins_count,
        p.wallet_balance,
        (p.is_suspended AND (p.suspended_until IS NULL OR p.suspended_until>now())) AS is_suspended,
        p.suspended_until,p.suspension_reason
      FROM public.profiles p
      WHERE p_search IS NULL OR p.username ILIKE '%'||p_search||'%'
        OR p.player_id::text=p_search OR p.id::text=p_search
      ORDER BY p.player_id DESC LIMIT 200
    ) q
  ),'[]'::jsonb);
END;
$$;

CREATE OR REPLACE FUNCTION public.daberna_admin_list_rooms(p_status text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
BEGIN
  PERFORM public.daberna_admin_require();
  RETURN coalesce((
    SELECT jsonb_agg(q.data ORDER BY q.created_at DESC)
    FROM (
      SELECT r.created_at,jsonb_build_object(
        'id',r.id,'code',r.code,'status',r.status,'host_id',r.host_id,
        'host_name',hp.username,'host_player_id',hp.player_id,
        'players_count',(SELECT count(*) FROM public.daberna_room_members m WHERE m.room_id=r.id),
        'max_players',r.max_players,'entry_fee',r.entry_fee,
        'created_at',r.created_at,'started_at',r.started_at,'winner_id',r.winner_id,
        'members',(SELECT coalesce(jsonb_agg(jsonb_build_object(
          'user_id',m.user_id,'username',m.username,'player_id',p.player_id,
          'entry_fee_paid',m.entry_fee_paid,'joined_at',m.joined_at
        ) ORDER BY m.joined_at),'[]'::jsonb)
        FROM public.daberna_room_members m LEFT JOIN public.profiles p ON p.id=m.user_id
        WHERE m.room_id=r.id)
      ) AS data
      FROM public.daberna_rooms r LEFT JOIN public.profiles hp ON hp.id=r.host_id
      WHERE p_status IS NULL OR r.status=p_status
    ) q
  ),'[]'::jsonb);
END;
$$;

CREATE OR REPLACE FUNCTION public.daberna_admin_list_transactions(
  p_from timestamptz DEFAULT NULL, p_to timestamptz DEFAULT NULL,
  p_type text DEFAULT NULL, p_limit integer DEFAULT 200
) RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
BEGIN
  PERFORM public.daberna_admin_require();
  RETURN coalesce((
    SELECT jsonb_agg(to_jsonb(q) ORDER BY q.created_at DESC)
    FROM (
      SELECT t.id,t.user_id,p.player_id,p.username,t.room_id,r.code AS room_code,
        t.transaction_type,t.amount,t.balance_after,t.description,t.created_at
      FROM public.wallet_transactions t
      LEFT JOIN public.profiles p ON p.id=t.user_id
      LEFT JOIN public.daberna_rooms r ON r.id=t.room_id
      WHERE (p_from IS NULL OR t.created_at>=p_from)
        AND (p_to IS NULL OR t.created_at<p_to)
        AND (p_type IS NULL OR t.transaction_type=p_type)
      ORDER BY t.created_at DESC LIMIT greatest(1,least(coalesce(p_limit,200),500))
    ) q
  ),'[]'::jsonb);
END;
$$;

CREATE OR REPLACE FUNCTION public.daberna_admin_financial_report(
  p_from timestamptz DEFAULT NULL, p_to timestamptz DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
BEGIN
  PERFORM public.daberna_admin_require();
  RETURN jsonb_build_object(
    'entry_fees',(SELECT coalesce(sum(-amount),0) FROM public.wallet_transactions WHERE transaction_type='entry_fee' AND (p_from IS NULL OR created_at>=p_from) AND (p_to IS NULL OR created_at<p_to)),
    'refunds',(SELECT coalesce(sum(amount),0) FROM public.wallet_transactions WHERE transaction_type='entry_refund' AND (p_from IS NULL OR created_at>=p_from) AND (p_to IS NULL OR created_at<p_to)),
    'prizes',(SELECT coalesce(sum(amount),0) FROM public.wallet_transactions WHERE transaction_type='prize' AND (p_from IS NULL OR created_at>=p_from) AND (p_to IS NULL OR created_at<p_to)),
    'site_revenue',(SELECT coalesce(sum(amount),0) FROM public.wallet_transactions WHERE transaction_type='site_revenue' AND (p_from IS NULL OR created_at>=p_from) AND (p_to IS NULL OR created_at<p_to)),
    'admin_credits',(SELECT coalesce(sum(amount),0) FROM public.wallet_transactions WHERE transaction_type='admin_credit' AND (p_from IS NULL OR created_at>=p_from) AND (p_to IS NULL OR created_at<p_to)),
    'admin_debits',(SELECT coalesce(sum(-amount),0) FROM public.wallet_transactions WHERE transaction_type='admin_debit' AND (p_from IS NULL OR created_at>=p_from) AND (p_to IS NULL OR created_at<p_to))
  );
END;
$$;


-- Extend the existing wallet posting primitive so administrative adjustments
-- still use the same atomic balance + ledger path.
CREATE OR REPLACE FUNCTION public.wallet_post_transaction(
  p_user_id uuid, p_amount numeric, p_type text, p_room_id uuid,
  p_idempotency_key text, p_description text
) RETURNS numeric
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_balance numeric(12,2);
  v_old_balance numeric(12,2);
  v_old_amount numeric(12,2);
  v_old_type text;
  v_old_room_id uuid;
  v_old_description text;
  v_old_user_id uuid;
BEGIN
  IF p_user_id IS NULL OR p_amount IS NULL OR p_amount = 0
     OR p_idempotency_key IS NULL OR length(p_idempotency_key) < 8 THEN
    RAISE EXCEPTION 'invalid_wallet_transaction';
  END IF;

  IF p_type IS NULL OR p_type NOT IN (
    'entry_fee','entry_refund','prize','site_revenue',
    'test_credit','test_debit','admin_credit','admin_debit'
  ) THEN
    RAISE EXCEPTION 'invalid_wallet_transaction_type';
  END IF;

  -- Serialize identical idempotency keys before checking the ledger.
  -- A hash collision only causes harmless extra serialization.
  PERFORM pg_advisory_xact_lock(74123, hashtext(p_idempotency_key));

  SELECT balance_after, amount, transaction_type, room_id, description, user_id
  INTO v_old_balance, v_old_amount, v_old_type, v_old_room_id, v_old_description, v_old_user_id
  FROM public.wallet_transactions
  WHERE idempotency_key = p_idempotency_key;

  IF FOUND THEN
    IF v_old_user_id IS DISTINCT FROM p_user_id
       OR v_old_amount IS DISTINCT FROM p_amount
       OR v_old_type IS DISTINCT FROM p_type
       OR v_old_room_id IS DISTINCT FROM p_room_id
       OR v_old_description IS DISTINCT FROM p_description THEN
      RAISE EXCEPTION 'idempotency_key_conflict';
    END IF;
    RETURN v_old_balance;
  END IF;

  SELECT wallet_balance INTO v_balance
  FROM public.profiles WHERE id = p_user_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'wallet_profile_not_found'; END IF;

  v_balance := COALESCE(v_balance, 0) + p_amount;
  IF v_balance < 0 THEN RAISE EXCEPTION 'insufficient_wallet_balance'; END IF;

  UPDATE public.profiles SET wallet_balance = v_balance WHERE id = p_user_id;

  INSERT INTO public.wallet_transactions (
    user_id, room_id, transaction_type, amount, balance_after,
    idempotency_key, description
  ) VALUES (
    p_user_id, p_room_id, p_type, p_amount, v_balance,
    p_idempotency_key, p_description
  );

  RETURN v_balance;
END;
$function$;

-- Prevent direct API invocation; SECURITY DEFINER server-side callers retain their owner context.
REVOKE ALL ON FUNCTION public.wallet_post_transaction(
  uuid, numeric, text, uuid, text, text
) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.daberna_admin_wallet_adjust(
  p_player_id bigint, p_amount numeric, p_reason text
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE v_uid uuid; v_target uuid; v_type text; v_key text; v_balance numeric(12,2);
BEGIN
  v_uid:=public.daberna_admin_require();
  IF p_amount IS NULL OR p_amount=0 OR p_amount<>trunc(p_amount) OR abs(p_amount)>1000000000 THEN RAISE EXCEPTION 'invalid_amount'; END IF;
  IF nullif(trim(p_reason),'') IS NULL THEN RAISE EXCEPTION 'reason_required'; END IF;
  SELECT id INTO v_target FROM public.profiles WHERE player_id=p_player_id FOR UPDATE;
  IF v_target IS NULL THEN RAISE EXCEPTION 'player_not_found'; END IF;
  v_type:=CASE WHEN p_amount>0 THEN 'admin_credit' ELSE 'admin_debit' END;
  v_key:='admin_wallet:'||gen_random_uuid()::text;
  PERFORM public.wallet_post_transaction(v_target,p_amount,v_type,NULL,v_key,trim(p_reason));
  PERFORM public.daberna_admin_audit_write('wallet_adjust', 'player',p_player_id::text,p_reason,
    jsonb_build_object('amount',p_amount,'transaction_type',v_type));
  RETURN jsonb_build_object('ok',true,'player_id',p_player_id,'amount',p_amount);
END;
$$;

CREATE OR REPLACE FUNCTION public.daberna_admin_set_suspension(
  p_player_id bigint, p_suspended boolean,
  p_until timestamptz DEFAULT NULL, p_reason text DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE v_uid uuid; v_target uuid;
BEGIN
  v_uid:=public.daberna_admin_require();
  SELECT id INTO v_target FROM public.profiles WHERE player_id=p_player_id FOR UPDATE;
  IF v_target IS NULL THEN RAISE EXCEPTION 'player_not_found'; END IF;
  IF v_target=v_uid THEN RAISE EXCEPTION 'cannot_suspend_owner'; END IF;
  IF p_suspended AND nullif(trim(p_reason),'') IS NULL THEN RAISE EXCEPTION 'reason_required'; END IF;
  IF p_suspended AND p_until IS NOT NULL AND p_until<=now() THEN RAISE EXCEPTION 'invalid_suspension_expiry'; END IF;
  UPDATE public.profiles SET is_suspended=p_suspended,
    suspended_until=CASE WHEN p_suspended THEN p_until ELSE NULL END,
    suspension_reason=CASE WHEN p_suspended THEN trim(p_reason) ELSE NULL END
  WHERE id=v_target;
  PERFORM public.daberna_admin_audit_write(
    CASE WHEN p_suspended THEN 'suspend_player' ELSE 'unsuspend_player' END,
    'player',p_player_id::text,p_reason,
    jsonb_build_object('until',p_until));
  RETURN jsonb_build_object('ok',true,'player_id',p_player_id,'suspended',p_suspended);
END;
$$;

CREATE OR REPLACE FUNCTION public.daberna_admin_update_settings(
  p_max_players smallint, p_max_rooms smallint, p_entry_fees bigint[]
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE v_uid uuid;
BEGIN
  v_uid:=public.daberna_admin_require();
  IF p_max_players NOT BETWEEN 2 AND 20 OR p_max_rooms NOT BETWEEN 1 AND 10
    OR p_entry_fees IS NULL OR cardinality(p_entry_fees)=0
    OR EXISTS (SELECT 1 FROM unnest(p_entry_fees) AS fee(value) WHERE fee.value NOT IN (50000,100000,500000))
  THEN RAISE EXCEPTION 'invalid_settings'; END IF;
  UPDATE public.daberna_admin_settings SET max_players_per_room=p_max_players,
    max_active_rooms=p_max_rooms,entry_fee_options=p_entry_fees,
    updated_at=now(),updated_by=v_uid WHERE singleton=true;
  PERFORM public.daberna_admin_audit_write('update_settings','settings','global',NULL,
    jsonb_build_object('max_players',p_max_players,'max_rooms',p_max_rooms,'entry_fees',p_entry_fees));
  RETURN jsonb_build_object('ok',true);
END;
$$;

CREATE OR REPLACE FUNCTION public.daberna_admin_room_action(
  p_room_id uuid, p_action text, p_reason text DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE
  v_uid uuid;
  v_room public.daberna_rooms%rowtype;
  m record;
  v_refunds integer:=0;
  v_refund_key text;
BEGIN
  v_uid:=public.daberna_admin_require();
  IF p_action IS NULL OR p_action NOT IN ('stop','delete') THEN
    RAISE EXCEPTION 'invalid_action';
  END IF;

  SELECT * INTO v_room FROM public.daberna_rooms WHERE id=p_room_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'room_not_found'; END IF;

  IF p_action='stop' THEN
    IF v_room.status='finished' THEN
      RETURN jsonb_build_object('ok',true,'already_finished',true,'refunds',0);
    END IF;
    IF EXISTS (SELECT 1 FROM public.daberna_room_winners WHERE room_id=p_room_id) THEN
      RAISE EXCEPTION 'room_already_settled';
    END IF;

    FOR m IN
      SELECT user_id,entry_id,entry_fee_paid
      FROM public.daberna_room_members
      WHERE room_id=p_room_id ORDER BY user_id FOR UPDATE
    LOOP
      v_refund_key:='admin_room_refund:'||p_room_id::text||':'||m.entry_id::text;
      IF m.entry_fee_paid AND v_room.entry_fee>0 AND NOT EXISTS (
        SELECT 1 FROM public.wallet_transactions t
        WHERE t.idempotency_key IN (
          'room_refund:'||p_room_id::text||':'||m.entry_id::text,
          'admin_stop_refund:'||p_room_id::text||':'||m.entry_id::text,
          'admin_delete_refund:'||p_room_id::text||':'||m.entry_id::text,
          v_refund_key
        )
      ) THEN
        PERFORM public.wallet_post_transaction(
          m.user_id,v_room.entry_fee,'entry_refund',p_room_id,v_refund_key,
          'بازگشت ورودی میز '||v_room.code
        );
        v_refunds:=v_refunds+1;
      END IF;
    END LOOP;

    UPDATE public.daberna_rooms
    SET status='finished',worker_wake_at=NULL,next_draw_at=NULL
    WHERE id=p_room_id;

    PERFORM public.daberna_admin_audit_write(
      'stop_room','room',p_room_id::text,p_reason,
      jsonb_build_object('room_code',v_room.code,'refunds',v_refunds)
    );
    RETURN jsonb_build_object('ok',true,'refunds',v_refunds,'status','finished');
  END IF;

  IF v_room.status<>'waiting' THEN
    RAISE EXCEPTION 'only_waiting_room_can_be_deleted';
  END IF;

  FOR m IN
    SELECT user_id,entry_id,entry_fee_paid
    FROM public.daberna_room_members
    WHERE room_id=p_room_id ORDER BY user_id FOR UPDATE
  LOOP
    v_refund_key:='admin_room_refund:'||p_room_id::text||':'||m.entry_id::text;
    IF m.entry_fee_paid AND v_room.entry_fee>0 AND NOT EXISTS (
      SELECT 1 FROM public.wallet_transactions t
      WHERE t.idempotency_key IN (
        'room_refund:'||p_room_id::text||':'||m.entry_id::text,
        'admin_stop_refund:'||p_room_id::text||':'||m.entry_id::text,
        'admin_delete_refund:'||p_room_id::text||':'||m.entry_id::text,
        v_refund_key
      )
    ) THEN
      PERFORM public.wallet_post_transaction(
        m.user_id,v_room.entry_fee,'entry_refund',p_room_id,v_refund_key,
        'بازگشت ورودی میز '||v_room.code
      );
      v_refunds:=v_refunds+1;
    END IF;
  END LOOP;

  DELETE FROM public.daberna_rooms WHERE id=p_room_id;
  PERFORM public.daberna_admin_audit_write(
    'delete_room','room',p_room_id::text,p_reason,
    jsonb_build_object('room_code',v_room.code,'refunds',v_refunds)
  );
  RETURN jsonb_build_object('ok',true,'refunds',v_refunds,'deleted',true);
END;
$$;

CREATE OR REPLACE FUNCTION public.daberna_admin_audit_list(p_limit integer DEFAULT 200)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
BEGIN
  PERFORM public.daberna_admin_require();
  RETURN coalesce((SELECT jsonb_agg(to_jsonb(q) ORDER BY q.created_at DESC)
    FROM (SELECT action,target_type,target_id,reason,details,created_at
      FROM public.daberna_admin_audit ORDER BY created_at DESC
      LIMIT greatest(1,least(coalesce(p_limit,200),500))) q),'[]'::jsonb);
END;
$$;

CREATE OR REPLACE FUNCTION public.daberna_admin_get_settings()
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
BEGIN
  PERFORM public.daberna_admin_require();
  RETURN (SELECT to_jsonb(s) FROM public.daberna_admin_settings s WHERE singleton=true);
END;
$$;

-- Only the signed-in owner can execute administrative RPCs.
REVOKE ALL ON FUNCTION public.daberna_admin_overview() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.daberna_admin_list_users(text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.daberna_admin_list_rooms(text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.daberna_admin_list_transactions(timestamptz,timestamptz,text,integer) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.daberna_admin_financial_report(timestamptz,timestamptz) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.daberna_admin_wallet_adjust(bigint,numeric,text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.daberna_admin_set_suspension(bigint,boolean,timestamptz,text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.daberna_admin_update_settings(smallint,smallint,bigint[]) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.daberna_admin_room_action(uuid,text,text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.daberna_admin_audit_list(integer) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.daberna_admin_get_settings() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.daberna_admin_overview() TO authenticated;
GRANT EXECUTE ON FUNCTION public.daberna_admin_list_users(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.daberna_admin_list_rooms(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.daberna_admin_list_transactions(timestamptz,timestamptz,text,integer) TO authenticated;
GRANT EXECUTE ON FUNCTION public.daberna_admin_financial_report(timestamptz,timestamptz) TO authenticated;
GRANT EXECUTE ON FUNCTION public.daberna_admin_wallet_adjust(bigint,numeric,text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.daberna_admin_set_suspension(bigint,boolean,timestamptz,text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.daberna_admin_update_settings(smallint,smallint,bigint[]) TO authenticated;
GRANT EXECUTE ON FUNCTION public.daberna_admin_room_action(uuid,text,text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.daberna_admin_audit_list(integer) TO authenticated;
GRANT EXECUTE ON FUNCTION public.daberna_admin_get_settings() TO authenticated;
