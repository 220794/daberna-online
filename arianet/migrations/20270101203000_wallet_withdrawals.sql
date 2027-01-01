-- Secure wallet withdrawals: debit immediately, keep an auditable pending payout request.
CREATE TABLE IF NOT EXISTS public.daberna_withdrawal_requests (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  amount bigint NOT NULL CHECK (amount > 0),
  card_last4 text NOT NULL CHECK (card_last4 ~ '^[0-9]{4}$'),
  status text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','paid','rejected')),
  wallet_transaction_key text NOT NULL UNIQUE,
  created_at timestamptz NOT NULL DEFAULT now(),
  reviewed_at timestamptz,
  reviewed_by uuid REFERENCES auth.users(id),
  review_note text
);
CREATE INDEX IF NOT EXISTS daberna_withdrawal_user_created_idx
  ON public.daberna_withdrawal_requests(user_id,created_at DESC);
CREATE INDEX IF NOT EXISTS daberna_withdrawal_pending_idx
  ON public.daberna_withdrawal_requests(created_at ASC) WHERE status='pending';
ALTER TABLE public.daberna_withdrawal_requests ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.daberna_withdrawal_requests FROM PUBLIC,anon,authenticated;

CREATE OR REPLACE FUNCTION public.daberna_create_withdrawal_request(
  p_amount bigint, p_card_last4 text
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public,auth,pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_id uuid := gen_random_uuid();
  v_last4 text := regexp_replace(coalesce(p_card_last4,''),'\D','','g');
  v_key text;
  v_balance numeric(12,2);
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'authentication_required'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.profiles WHERE id=v_uid) THEN
    RAISE EXCEPTION 'profile_required';
  END IF;
  IF p_amount IS NULL OR p_amount<=0 THEN RAISE EXCEPTION 'invalid_withdrawal_amount'; END IF;
  IF char_length(v_last4)<>4 THEN RAISE EXCEPTION 'withdrawal_card_last4_invalid'; END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.daberna_topup_requests
    WHERE user_id=v_uid AND source_card_last4=v_last4 AND status='approved'
  ) THEN
    RAISE EXCEPTION 'withdrawal_card_mismatch';
  END IF;
  v_key:='wallet_withdrawal:'||v_id::text;
  INSERT INTO public.daberna_withdrawal_requests(
    id,user_id,amount,card_last4,wallet_transaction_key
  ) VALUES(v_id,v_uid,p_amount,v_last4,v_key);
  v_balance:=public.wallet_post_transaction(
    v_uid,-p_amount,'admin_debit',NULL,v_key,
    'برداشت کیف پول؛ درخواست '||v_id::text
  );
  RETURN jsonb_build_object(
    'ok',true,'request_id',v_id,'status','pending',
    'amount',p_amount,'balance_after',v_balance,
    'message','درخواست برداشت ثبت شد و مبلغ از کیف پول کسر شد.'
  );
END;
$$;
REVOKE ALL ON FUNCTION public.daberna_create_withdrawal_request(bigint,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.daberna_create_withdrawal_request(bigint,text) TO authenticated;

CREATE OR REPLACE FUNCTION public.daberna_get_my_withdrawal_requests(p_limit integer DEFAULT 20)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public,auth,pg_temp
AS $$
DECLARE v_uid uuid := auth.uid();
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'authentication_required'; END IF;
  RETURN coalesce((
    SELECT jsonb_agg(to_jsonb(q) ORDER BY q.created_at DESC)
    FROM (
      SELECT id,amount,card_last4,status,created_at,reviewed_at,review_note
      FROM public.daberna_withdrawal_requests
      WHERE user_id=v_uid
      ORDER BY created_at DESC
      LIMIT greatest(1,least(coalesce(p_limit,20),50))
    ) q
  ),'[]'::jsonb);
END;
$$;
REVOKE ALL ON FUNCTION public.daberna_get_my_withdrawal_requests(integer) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.daberna_get_my_withdrawal_requests(integer) TO authenticated;

CREATE OR REPLACE FUNCTION public.daberna_admin_list_withdrawal_requests(
  p_status text DEFAULT 'pending', p_limit integer DEFAULT 50
) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public,auth,pg_temp
AS $$
BEGIN
  PERFORM public.daberna_admin_require();
  IF p_status IS NOT NULL AND p_status NOT IN ('pending','paid','rejected') THEN
    RAISE EXCEPTION 'invalid_withdrawal_status';
  END IF;
  RETURN coalesce((
    SELECT jsonb_agg(to_jsonb(q) ORDER BY q.created_at ASC)
    FROM (
      SELECT w.id,w.user_id,p.player_id,p.username,w.amount,w.card_last4,
        w.status,w.created_at,w.reviewed_at,w.review_note
      FROM public.daberna_withdrawal_requests w
      JOIN public.profiles p ON p.id=w.user_id
      WHERE p_status IS NULL OR w.status=p_status
      ORDER BY w.created_at ASC
      LIMIT greatest(1,least(coalesce(p_limit,50),100))
    ) q
  ),'[]'::jsonb);
END;
$$;
REVOKE ALL ON FUNCTION public.daberna_admin_list_withdrawal_requests(text,integer) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.daberna_admin_list_withdrawal_requests(text,integer) TO authenticated;

CREATE OR REPLACE FUNCTION public.daberna_admin_decide_withdrawal_request(
  p_request_id uuid,p_decision text,p_reason text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public,auth,pg_temp
AS $$
DECLARE
  v_admin uuid;
  v_req public.daberna_withdrawal_requests%rowtype;
  v_balance numeric(12,2);
BEGIN
  v_admin:=public.daberna_admin_require();
  IF p_decision NOT IN ('paid','reject') THEN RAISE EXCEPTION 'invalid_withdrawal_decision'; END IF;
  SELECT * INTO v_req FROM public.daberna_withdrawal_requests
  WHERE id=p_request_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'withdrawal_request_not_found'; END IF;
  IF v_req.status<>'pending' THEN RAISE EXCEPTION 'withdrawal_request_already_reviewed'; END IF;
  IF p_decision='reject' THEN
    v_balance:=public.wallet_post_transaction(
      v_req.user_id,v_req.amount,'admin_credit',NULL,
      'withdrawal_refund:'||v_req.id::text,
      'بازگشت وجه درخواست برداشت ردشده '||v_req.id::text
    );
    UPDATE public.daberna_withdrawal_requests
    SET status='rejected',reviewed_at=now(),reviewed_by=v_admin,
        review_note=coalesce(nullif(trim(p_reason),''),'درخواست برداشت رد شد')
    WHERE id=v_req.id;
  ELSE
    UPDATE public.daberna_withdrawal_requests
    SET status='paid',reviewed_at=now(),reviewed_by=v_admin,
        review_note=nullif(trim(p_reason),'')
    WHERE id=v_req.id;
    SELECT wallet_balance INTO v_balance FROM public.profiles WHERE id=v_req.user_id;
  END IF;
  PERFORM public.daberna_admin_audit_write(
    CASE WHEN p_decision='paid' THEN 'withdrawal_paid' ELSE 'withdrawal_rejected' END,
    'wallet_withdrawal',v_req.id::text,p_reason,
    jsonb_build_object('user_id',v_req.user_id,'amount',v_req.amount,'card_last4',v_req.card_last4)
  );
  RETURN jsonb_build_object('ok',true,'request_id',v_req.id,
    'status',CASE WHEN p_decision='paid' THEN 'paid' ELSE 'rejected' END,
    'balance_after',v_balance);
END;
$$;
REVOKE ALL ON FUNCTION public.daberna_admin_decide_withdrawal_request(uuid,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.daberna_admin_decide_withdrawal_request(uuid,text,text) TO authenticated;
