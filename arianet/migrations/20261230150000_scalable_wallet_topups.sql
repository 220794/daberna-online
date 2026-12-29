-- Scalable, auditable wallet top-up requests.
-- Card details are stored only in a private database row, never in public source code.
CREATE TABLE IF NOT EXISTS public.daberna_topup_settings (
  singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
  destination_card text NOT NULL DEFAULT '',
  destination_name text NOT NULL DEFAULT '',
  updated_at timestamptz NOT NULL DEFAULT now(),
  updated_by uuid REFERENCES auth.users(id)
);
INSERT INTO public.daberna_topup_settings(singleton)
VALUES (true) ON CONFLICT (singleton) DO NOTHING;
ALTER TABLE public.daberna_topup_settings ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.daberna_topup_settings FROM PUBLIC, anon, authenticated;

CREATE TABLE IF NOT EXISTS public.daberna_topup_requests (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES auth.users(id),
  amount bigint NOT NULL CHECK (amount BETWEEN 500000 AND 10000000),
  source_card_last4 text NOT NULL CHECK (source_card_last4 ~ '^[0-9]{4}
  receipt_object_path text,
  status text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','approved','rejected')),
  created_at timestamptz NOT NULL DEFAULT now(),
  reviewed_at timestamptz,
  reviewed_by uuid REFERENCES auth.users(id),
  review_note text,
  wallet_transaction_key text UNIQUE,
  CONSTRAINT daberna_topup_reference_unique UNIQUE (transfer_reference)
);
CREATE INDEX IF NOT EXISTS daberna_topup_user_created_idx
  ON public.daberna_topup_requests(user_id, created_at DESC);
CREATE INDEX IF NOT EXISTS daberna_topup_pending_created_idx
  ON public.daberna_topup_requests(created_at ASC) WHERE status='pending';
ALTER TABLE public.daberna_topup_requests ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.daberna_topup_requests FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.daberna_get_topup_instructions()
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE v_uid uuid := auth.uid(); v_card text; v_name text;
BEGIN
  IF v_uid IS NULL OR NOT EXISTS (SELECT 1 FROM public.profiles WHERE id=v_uid) THEN
    RAISE EXCEPTION 'authentication_required';
  END IF;
  SELECT destination_card,destination_name INTO v_card,v_name
  FROM public.daberna_topup_settings WHERE singleton=true;
  RETURN jsonb_build_object(
    'destination_card',coalesce(v_card,''),
    'destination_name',coalesce(v_name,''),
    'minimum_amount',500000,
    'maximum_amount',10000000,
    'review_hours','۹ صبح لغایت ۲۴ (۱۲ شب)'
  );
END;
$$;
REVOKE ALL ON FUNCTION public.daberna_get_topup_instructions() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.daberna_get_topup_instructions() TO authenticated;

CREATE OR REPLACE FUNCTION public.daberna_create_topup_request(
  p_amount bigint, p_source_card_last4 text, p_transfer_reference text, p_receipt_object_path text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE v_uid uuid := auth.uid(); v_id uuid; v_reference text := trim(coalesce(p_transfer_reference,''));
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'authentication_required'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.profiles WHERE id=v_uid) THEN RAISE EXCEPTION 'profile_required'; END IF;
  IF p_amount IS NULL OR p_amount<500000 OR p_amount>10000000 THEN RAISE EXCEPTION 'topup_amount_out_of_range'; END IF;
  IF coalesce(p_source_card_last4,'') !~ '^[0-9]{4}
  IF p_receipt_object_path IS NOT NULL AND (
    char_length(p_receipt_object_path)>300 OR p_receipt_object_path LIKE '/%' OR
    p_receipt_object_path LIKE '%..%' OR p_receipt_object_path LIKE '%://%'
  ) THEN RAISE EXCEPTION 'invalid_receipt_path'; END IF;

  INSERT INTO public.daberna_topup_requests(user_id,amount,source_card_last4,transfer_reference,receipt_object_path)
  VALUES(v_uid,p_amount,p_source_card_last4,v_reference,nullif(p_receipt_object_path,''))
  RETURNING id INTO v_id;
  RETURN jsonb_build_object('ok',true,'request_id',v_id,'status','pending',
    'message','درخواست ثبت شد؛ شارژ پس از بررسی و تأیید انجام می‌شود.');
EXCEPTION WHEN unique_violation THEN
  RAISE EXCEPTION 'duplicate_transfer_reference';
END;
$$;
REVOKE ALL ON FUNCTION public.daberna_create_topup_request(bigint,text,text,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.daberna_create_topup_request(bigint,text,text,text) TO authenticated;

CREATE OR REPLACE FUNCTION public.daberna_get_my_topup_requests(p_limit integer DEFAULT 20)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE v_uid uuid := auth.uid();
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'authentication_required'; END IF;
  RETURN coalesce((
    SELECT jsonb_agg(to_jsonb(q) ORDER BY q.created_at DESC)
    FROM (
      SELECT id,amount,source_card_last4,transfer_reference,status,created_at,reviewed_at,review_note
      FROM public.daberna_topup_requests
      WHERE user_id=v_uid
      ORDER BY created_at DESC
      LIMIT greatest(1,least(coalesce(p_limit,20),50))
    ) q
  ),'[]'::jsonb);
END;
$$;
REVOKE ALL ON FUNCTION public.daberna_get_my_topup_requests(integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.daberna_get_my_topup_requests(integer) TO authenticated;

CREATE OR REPLACE FUNCTION public.daberna_admin_set_topup_destination(
  p_destination_card text, p_destination_name text
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE v_admin uuid;
BEGIN
  v_admin:=public.daberna_admin_require();
  IF length(regexp_replace(coalesce(p_destination_card,''),'\D','','g'))<>16
     OR nullif(trim(p_destination_name),'') IS NULL THEN
    RAISE EXCEPTION 'invalid_topup_destination';
  END IF;
  UPDATE public.daberna_topup_settings
  SET destination_card=regexp_replace(p_destination_card,'\s','','g'),
      destination_name=trim(p_destination_name),updated_at=now(),updated_by=v_admin
  WHERE singleton=true;
  PERFORM public.daberna_admin_audit_write('topup_destination_updated','wallet_topup','settings',NULL,
    jsonb_build_object('card_last_four',right(regexp_replace(p_destination_card,'\D','','g'),4)));
  RETURN jsonb_build_object('ok',true);
END;
$$;
REVOKE ALL ON FUNCTION public.daberna_admin_set_topup_destination(text,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.daberna_admin_set_topup_destination(text,text) TO authenticated;

CREATE OR REPLACE FUNCTION public.daberna_admin_list_topup_requests(
  p_status text DEFAULT 'pending', p_limit integer DEFAULT 50, p_offset integer DEFAULT 0
) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
BEGIN
  PERFORM public.daberna_admin_require();
  IF p_status IS NOT NULL AND p_status NOT IN ('pending','approved','rejected') THEN
    RAISE EXCEPTION 'invalid_topup_status';
  END IF;
  RETURN coalesce((
    SELECT jsonb_agg(to_jsonb(q) ORDER BY q.created_at ASC)
    FROM (
      SELECT r.id,r.user_id,p.player_id,p.username,r.amount,r.transfer_reference,
        r.receipt_object_path,r.status,r.created_at,r.reviewed_at,r.review_note
      FROM public.daberna_topup_requests r
      JOIN public.profiles p ON p.id=r.user_id
      WHERE p_status IS NULL OR r.status=p_status
      ORDER BY r.created_at ASC
      LIMIT greatest(1,least(coalesce(p_limit,50),100))
      OFFSET greatest(0,coalesce(p_offset,0))
    ) q
  ),'[]'::jsonb);
END;
$$;
REVOKE ALL ON FUNCTION public.daberna_admin_list_topup_requests(text,integer,integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.daberna_admin_list_topup_requests(text,integer,integer) TO authenticated;

CREATE OR REPLACE FUNCTION public.daberna_admin_decide_topup_request(
  p_request_id uuid, p_decision text, p_reason text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE v_admin uuid; v_req public.daberna_topup_requests%rowtype;
  v_key text; v_balance numeric(12,2);
BEGIN
  v_admin:=public.daberna_admin_require();
  IF p_decision NOT IN ('approve','reject') THEN RAISE EXCEPTION 'invalid_topup_decision'; END IF;
  SELECT * INTO v_req FROM public.daberna_topup_requests
  WHERE id=p_request_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'topup_request_not_found'; END IF;
  IF v_req.status<>'pending' THEN RAISE EXCEPTION 'topup_request_already_reviewed'; END IF;
  IF p_decision='reject' AND nullif(trim(p_reason),'') IS NULL THEN
    RAISE EXCEPTION 'rejection_reason_required';
  END IF;

  IF p_decision='approve' THEN
    v_key:='wallet_topup_request:'||v_req.id::text;
    v_balance:=public.wallet_post_transaction(
      v_req.user_id,v_req.amount,'admin_credit',NULL,v_key,
      'شارژ کیف پول با کارت‌به‌کارت؛ درخواست '||v_req.id::text
    );
    UPDATE public.daberna_topup_requests
    SET status='approved',reviewed_at=now(),reviewed_by=v_admin,
        review_note=nullif(trim(p_reason),''),wallet_transaction_key=v_key
    WHERE id=v_req.id;
  ELSE
    UPDATE public.daberna_topup_requests
    SET status='rejected',reviewed_at=now(),reviewed_by=v_admin,review_note=trim(p_reason)
    WHERE id=v_req.id;
  END IF;

  PERFORM public.daberna_admin_audit_write(
    CASE WHEN p_decision='approve' THEN 'topup_approved' ELSE 'topup_rejected' END,
    'wallet_topup',v_req.id::text,p_reason,
    jsonb_build_object('user_id',v_req.user_id,'amount',v_req.amount,
      'source_card_last4',v_req.source_card_last4,'transfer_reference',v_req.transfer_reference)
  );
  RETURN jsonb_build_object('ok',true,'request_id',v_req.id,'status',
    CASE WHEN p_decision='approve' THEN 'approved' ELSE 'rejected' END,
    'balance_after',v_balance);
END;
$$;
REVOKE ALL ON FUNCTION public.daberna_admin_decide_topup_request(uuid,text,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.daberna_admin_decide_topup_request(uuid,text,text) TO authenticated;
),
  transfer_reference text NOT NULL CHECK (char_length(trim(transfer_reference)) BETWEEN 4 AND 100),
  receipt_object_path text,
  status text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','approved','rejected')),
  created_at timestamptz NOT NULL DEFAULT now(),
  reviewed_at timestamptz,
  reviewed_by uuid REFERENCES auth.users(id),
  review_note text,
  wallet_transaction_key text UNIQUE,
  CONSTRAINT daberna_topup_reference_unique UNIQUE (transfer_reference)
);
CREATE INDEX IF NOT EXISTS daberna_topup_user_created_idx
  ON public.daberna_topup_requests(user_id, created_at DESC);
CREATE INDEX IF NOT EXISTS daberna_topup_pending_created_idx
  ON public.daberna_topup_requests(created_at ASC) WHERE status='pending';
ALTER TABLE public.daberna_topup_requests ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.daberna_topup_requests FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.daberna_get_topup_instructions()
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE v_uid uuid := auth.uid(); v_card text; v_name text;
BEGIN
  IF v_uid IS NULL OR NOT EXISTS (SELECT 1 FROM public.profiles WHERE id=v_uid) THEN
    RAISE EXCEPTION 'authentication_required';
  END IF;
  SELECT destination_card,destination_name INTO v_card,v_name
  FROM public.daberna_topup_settings WHERE singleton=true;
  RETURN jsonb_build_object(
    'destination_card',coalesce(v_card,''),
    'destination_name',coalesce(v_name,''),
    'minimum_amount',500000,
    'maximum_amount',10000000,
    'review_hours','۹ صبح لغایت ۲۴ (۱۲ شب)'
  );
END;
$$;
REVOKE ALL ON FUNCTION public.daberna_get_topup_instructions() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.daberna_get_topup_instructions() TO authenticated;

CREATE OR REPLACE FUNCTION public.daberna_create_topup_request(
  p_amount bigint, p_transfer_reference text, p_receipt_object_path text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE v_uid uuid := auth.uid(); v_id uuid; v_reference text := trim(coalesce(p_transfer_reference,''));
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'authentication_required'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.profiles WHERE id=v_uid) THEN RAISE EXCEPTION 'profile_required'; END IF;
  IF p_amount IS NULL OR p_amount<500000 OR p_amount>10000000 THEN RAISE EXCEPTION 'topup_amount_out_of_range'; END IF;
  IF char_length(v_reference)<4 OR char_length(v_reference)>100 THEN RAISE EXCEPTION 'transfer_reference_required'; END IF;
  IF p_receipt_object_path IS NOT NULL AND (
    char_length(p_receipt_object_path)>300 OR p_receipt_object_path LIKE '/%' OR
    p_receipt_object_path LIKE '%..%' OR p_receipt_object_path LIKE '%://%'
  ) THEN RAISE EXCEPTION 'invalid_receipt_path'; END IF;

  INSERT INTO public.daberna_topup_requests(user_id,amount,transfer_reference,receipt_object_path)
  VALUES(v_uid,p_amount,v_reference,nullif(p_receipt_object_path,''))
  RETURNING id INTO v_id;
  RETURN jsonb_build_object('ok',true,'request_id',v_id,'status','pending',
    'message','درخواست ثبت شد؛ شارژ پس از بررسی و تأیید انجام می‌شود.');
EXCEPTION WHEN unique_violation THEN
  RAISE EXCEPTION 'duplicate_transfer_reference';
END;
$$;
REVOKE ALL ON FUNCTION public.daberna_create_topup_request(bigint,text,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.daberna_create_topup_request(bigint,text,text) TO authenticated;

CREATE OR REPLACE FUNCTION public.daberna_get_my_topup_requests(p_limit integer DEFAULT 20)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE v_uid uuid := auth.uid();
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'authentication_required'; END IF;
  RETURN coalesce((
    SELECT jsonb_agg(to_jsonb(q) ORDER BY q.created_at DESC)
    FROM (
      SELECT id,amount,transfer_reference,status,created_at,reviewed_at,review_note
      FROM public.daberna_topup_requests
      WHERE user_id=v_uid
      ORDER BY created_at DESC
      LIMIT greatest(1,least(coalesce(p_limit,20),50))
    ) q
  ),'[]'::jsonb);
END;
$$;
REVOKE ALL ON FUNCTION public.daberna_get_my_topup_requests(integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.daberna_get_my_topup_requests(integer) TO authenticated;

CREATE OR REPLACE FUNCTION public.daberna_admin_set_topup_destination(
  p_destination_card text, p_destination_name text
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE v_admin uuid;
BEGIN
  v_admin:=public.daberna_admin_require();
  IF length(regexp_replace(coalesce(p_destination_card,''),'\D','','g'))<>16
     OR nullif(trim(p_destination_name),'') IS NULL THEN
    RAISE EXCEPTION 'invalid_topup_destination';
  END IF;
  UPDATE public.daberna_topup_settings
  SET destination_card=regexp_replace(p_destination_card,'\s','','g'),
      destination_name=trim(p_destination_name),updated_at=now(),updated_by=v_admin
  WHERE singleton=true;
  PERFORM public.daberna_admin_audit_write('topup_destination_updated','wallet_topup','settings',NULL,
    jsonb_build_object('card_last_four',right(regexp_replace(p_destination_card,'\D','','g'),4)));
  RETURN jsonb_build_object('ok',true);
END;
$$;
REVOKE ALL ON FUNCTION public.daberna_admin_set_topup_destination(text,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.daberna_admin_set_topup_destination(text,text) TO authenticated;

CREATE OR REPLACE FUNCTION public.daberna_admin_list_topup_requests(
  p_status text DEFAULT 'pending', p_limit integer DEFAULT 50, p_offset integer DEFAULT 0
) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
BEGIN
  PERFORM public.daberna_admin_require();
  IF p_status IS NOT NULL AND p_status NOT IN ('pending','approved','rejected') THEN
    RAISE EXCEPTION 'invalid_topup_status';
  END IF;
  RETURN coalesce((
    SELECT jsonb_agg(to_jsonb(q) ORDER BY q.created_at ASC)
    FROM (
      SELECT r.id,r.user_id,p.player_id,p.username,r.amount,r.transfer_reference,
        r.receipt_object_path,r.status,r.created_at,r.reviewed_at,r.review_note
      FROM public.daberna_topup_requests r
      JOIN public.profiles p ON p.id=r.user_id
      WHERE p_status IS NULL OR r.status=p_status
      ORDER BY r.created_at ASC
      LIMIT greatest(1,least(coalesce(p_limit,50),100))
      OFFSET greatest(0,coalesce(p_offset,0))
    ) q
  ),'[]'::jsonb);
END;
$$;
REVOKE ALL ON FUNCTION public.daberna_admin_list_topup_requests(text,integer,integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.daberna_admin_list_topup_requests(text,integer,integer) TO authenticated;

CREATE OR REPLACE FUNCTION public.daberna_admin_decide_topup_request(
  p_request_id uuid, p_decision text, p_reason text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE v_admin uuid; v_req public.daberna_topup_requests%rowtype;
  v_key text; v_balance numeric(12,2);
BEGIN
  v_admin:=public.daberna_admin_require();
  IF p_decision NOT IN ('approve','reject') THEN RAISE EXCEPTION 'invalid_topup_decision'; END IF;
  SELECT * INTO v_req FROM public.daberna_topup_requests
  WHERE id=p_request_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'topup_request_not_found'; END IF;
  IF v_req.status<>'pending' THEN RAISE EXCEPTION 'topup_request_already_reviewed'; END IF;
  IF p_decision='reject' AND nullif(trim(p_reason),'') IS NULL THEN
    RAISE EXCEPTION 'rejection_reason_required';
  END IF;

  IF p_decision='approve' THEN
    v_key:='wallet_topup_request:'||v_req.id::text;
    v_balance:=public.wallet_post_transaction(
      v_req.user_id,v_req.amount,'admin_credit',NULL,v_key,
      'شارژ کیف پول با کارت‌به‌کارت؛ درخواست '||v_req.id::text
    );
    UPDATE public.daberna_topup_requests
    SET status='approved',reviewed_at=now(),reviewed_by=v_admin,
        review_note=nullif(trim(p_reason),''),wallet_transaction_key=v_key
    WHERE id=v_req.id;
  ELSE
    UPDATE public.daberna_topup_requests
    SET status='rejected',reviewed_at=now(),reviewed_by=v_admin,review_note=trim(p_reason)
    WHERE id=v_req.id;
  END IF;

  PERFORM public.daberna_admin_audit_write(
    CASE WHEN p_decision='approve' THEN 'topup_approved' ELSE 'topup_rejected' END,
    'wallet_topup',v_req.id::text,p_reason,
    jsonb_build_object('user_id',v_req.user_id,'amount',v_req.amount,
      'transfer_reference',v_req.transfer_reference)
  );
  RETURN jsonb_build_object('ok',true,'request_id',v_req.id,'status',
    CASE WHEN p_decision='approve' THEN 'approved' ELSE 'rejected' END,
    'balance_after',v_balance);
END;
$$;
REVOKE ALL ON FUNCTION public.daberna_admin_decide_topup_request(uuid,text,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.daberna_admin_decide_topup_request(uuid,text,text) TO authenticated;
 THEN RAISE EXCEPTION 'source_card_last4_invalid'; END IF;
  IF char_length(v_reference)<4 OR char_length(v_reference)>100 THEN RAISE EXCEPTION 'transfer_reference_required'; END IF;
  IF p_receipt_object_path IS NOT NULL AND (
    char_length(p_receipt_object_path)>300 OR p_receipt_object_path LIKE '/%' OR
    p_receipt_object_path LIKE '%..%' OR p_receipt_object_path LIKE '%://%'
  ) THEN RAISE EXCEPTION 'invalid_receipt_path'; END IF;

  INSERT INTO public.daberna_topup_requests(user_id,amount,transfer_reference,receipt_object_path)
  VALUES(v_uid,p_amount,v_reference,nullif(p_receipt_object_path,''))
  RETURNING id INTO v_id;
  RETURN jsonb_build_object('ok',true,'request_id',v_id,'status','pending',
    'message','درخواست ثبت شد؛ شارژ پس از بررسی و تأیید انجام می‌شود.');
EXCEPTION WHEN unique_violation THEN
  RAISE EXCEPTION 'duplicate_transfer_reference';
END;
$$;
REVOKE ALL ON FUNCTION public.daberna_create_topup_request(bigint,text,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.daberna_create_topup_request(bigint,text,text) TO authenticated;

CREATE OR REPLACE FUNCTION public.daberna_get_my_topup_requests(p_limit integer DEFAULT 20)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE v_uid uuid := auth.uid();
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'authentication_required'; END IF;
  RETURN coalesce((
    SELECT jsonb_agg(to_jsonb(q) ORDER BY q.created_at DESC)
    FROM (
      SELECT id,amount,transfer_reference,status,created_at,reviewed_at,review_note
      FROM public.daberna_topup_requests
      WHERE user_id=v_uid
      ORDER BY created_at DESC
      LIMIT greatest(1,least(coalesce(p_limit,20),50))
    ) q
  ),'[]'::jsonb);
END;
$$;
REVOKE ALL ON FUNCTION public.daberna_get_my_topup_requests(integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.daberna_get_my_topup_requests(integer) TO authenticated;

CREATE OR REPLACE FUNCTION public.daberna_admin_set_topup_destination(
  p_destination_card text, p_destination_name text
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE v_admin uuid;
BEGIN
  v_admin:=public.daberna_admin_require();
  IF length(regexp_replace(coalesce(p_destination_card,''),'\D','','g'))<>16
     OR nullif(trim(p_destination_name),'') IS NULL THEN
    RAISE EXCEPTION 'invalid_topup_destination';
  END IF;
  UPDATE public.daberna_topup_settings
  SET destination_card=regexp_replace(p_destination_card,'\s','','g'),
      destination_name=trim(p_destination_name),updated_at=now(),updated_by=v_admin
  WHERE singleton=true;
  PERFORM public.daberna_admin_audit_write('topup_destination_updated','wallet_topup','settings',NULL,
    jsonb_build_object('card_last_four',right(regexp_replace(p_destination_card,'\D','','g'),4)));
  RETURN jsonb_build_object('ok',true);
END;
$$;
REVOKE ALL ON FUNCTION public.daberna_admin_set_topup_destination(text,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.daberna_admin_set_topup_destination(text,text) TO authenticated;

CREATE OR REPLACE FUNCTION public.daberna_admin_list_topup_requests(
  p_status text DEFAULT 'pending', p_limit integer DEFAULT 50, p_offset integer DEFAULT 0
) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
BEGIN
  PERFORM public.daberna_admin_require();
  IF p_status IS NOT NULL AND p_status NOT IN ('pending','approved','rejected') THEN
    RAISE EXCEPTION 'invalid_topup_status';
  END IF;
  RETURN coalesce((
    SELECT jsonb_agg(to_jsonb(q) ORDER BY q.created_at ASC)
    FROM (
      SELECT r.id,r.user_id,p.player_id,p.username,r.amount,r.transfer_reference,
        r.receipt_object_path,r.status,r.created_at,r.reviewed_at,r.review_note
      FROM public.daberna_topup_requests r
      JOIN public.profiles p ON p.id=r.user_id
      WHERE p_status IS NULL OR r.status=p_status
      ORDER BY r.created_at ASC
      LIMIT greatest(1,least(coalesce(p_limit,50),100))
      OFFSET greatest(0,coalesce(p_offset,0))
    ) q
  ),'[]'::jsonb);
END;
$$;
REVOKE ALL ON FUNCTION public.daberna_admin_list_topup_requests(text,integer,integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.daberna_admin_list_topup_requests(text,integer,integer) TO authenticated;

CREATE OR REPLACE FUNCTION public.daberna_admin_decide_topup_request(
  p_request_id uuid, p_decision text, p_reason text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE v_admin uuid; v_req public.daberna_topup_requests%rowtype;
  v_key text; v_balance numeric(12,2);
BEGIN
  v_admin:=public.daberna_admin_require();
  IF p_decision NOT IN ('approve','reject') THEN RAISE EXCEPTION 'invalid_topup_decision'; END IF;
  SELECT * INTO v_req FROM public.daberna_topup_requests
  WHERE id=p_request_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'topup_request_not_found'; END IF;
  IF v_req.status<>'pending' THEN RAISE EXCEPTION 'topup_request_already_reviewed'; END IF;
  IF p_decision='reject' AND nullif(trim(p_reason),'') IS NULL THEN
    RAISE EXCEPTION 'rejection_reason_required';
  END IF;

  IF p_decision='approve' THEN
    v_key:='wallet_topup_request:'||v_req.id::text;
    v_balance:=public.wallet_post_transaction(
      v_req.user_id,v_req.amount,'admin_credit',NULL,v_key,
      'شارژ کیف پول با کارت‌به‌کارت؛ درخواست '||v_req.id::text
    );
    UPDATE public.daberna_topup_requests
    SET status='approved',reviewed_at=now(),reviewed_by=v_admin,
        review_note=nullif(trim(p_reason),''),wallet_transaction_key=v_key
    WHERE id=v_req.id;
  ELSE
    UPDATE public.daberna_topup_requests
    SET status='rejected',reviewed_at=now(),reviewed_by=v_admin,review_note=trim(p_reason)
    WHERE id=v_req.id;
  END IF;

  PERFORM public.daberna_admin_audit_write(
    CASE WHEN p_decision='approve' THEN 'topup_approved' ELSE 'topup_rejected' END,
    'wallet_topup',v_req.id::text,p_reason,
    jsonb_build_object('user_id',v_req.user_id,'amount',v_req.amount,
      'transfer_reference',v_req.transfer_reference)
  );
  RETURN jsonb_build_object('ok',true,'request_id',v_req.id,'status',
    CASE WHEN p_decision='approve' THEN 'approved' ELSE 'rejected' END,
    'balance_after',v_balance);
END;
$$;
REVOKE ALL ON FUNCTION public.daberna_admin_decide_topup_request(uuid,text,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.daberna_admin_decide_topup_request(uuid,text,text) TO authenticated;
),
  transfer_reference text NOT NULL CHECK (char_length(trim(transfer_reference)) BETWEEN 4 AND 100),
  receipt_object_path text,
  status text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','approved','rejected')),
  created_at timestamptz NOT NULL DEFAULT now(),
  reviewed_at timestamptz,
  reviewed_by uuid REFERENCES auth.users(id),
  review_note text,
  wallet_transaction_key text UNIQUE,
  CONSTRAINT daberna_topup_reference_unique UNIQUE (transfer_reference)
);
CREATE INDEX IF NOT EXISTS daberna_topup_user_created_idx
  ON public.daberna_topup_requests(user_id, created_at DESC);
CREATE INDEX IF NOT EXISTS daberna_topup_pending_created_idx
  ON public.daberna_topup_requests(created_at ASC) WHERE status='pending';
ALTER TABLE public.daberna_topup_requests ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.daberna_topup_requests FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.daberna_get_topup_instructions()
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE v_uid uuid := auth.uid(); v_card text; v_name text;
BEGIN
  IF v_uid IS NULL OR NOT EXISTS (SELECT 1 FROM public.profiles WHERE id=v_uid) THEN
    RAISE EXCEPTION 'authentication_required';
  END IF;
  SELECT destination_card,destination_name INTO v_card,v_name
  FROM public.daberna_topup_settings WHERE singleton=true;
  RETURN jsonb_build_object(
    'destination_card',coalesce(v_card,''),
    'destination_name',coalesce(v_name,''),
    'minimum_amount',500000,
    'maximum_amount',10000000,
    'review_hours','۹ صبح لغایت ۲۴ (۱۲ شب)'
  );
END;
$$;
REVOKE ALL ON FUNCTION public.daberna_get_topup_instructions() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.daberna_get_topup_instructions() TO authenticated;

CREATE OR REPLACE FUNCTION public.daberna_create_topup_request(
  p_amount bigint, p_transfer_reference text, p_receipt_object_path text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE v_uid uuid := auth.uid(); v_id uuid; v_reference text := trim(coalesce(p_transfer_reference,''));
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'authentication_required'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.profiles WHERE id=v_uid) THEN RAISE EXCEPTION 'profile_required'; END IF;
  IF p_amount IS NULL OR p_amount<500000 OR p_amount>10000000 THEN RAISE EXCEPTION 'topup_amount_out_of_range'; END IF;
  IF char_length(v_reference)<4 OR char_length(v_reference)>100 THEN RAISE EXCEPTION 'transfer_reference_required'; END IF;
  IF p_receipt_object_path IS NOT NULL AND (
    char_length(p_receipt_object_path)>300 OR p_receipt_object_path LIKE '/%' OR
    p_receipt_object_path LIKE '%..%' OR p_receipt_object_path LIKE '%://%'
  ) THEN RAISE EXCEPTION 'invalid_receipt_path'; END IF;

  INSERT INTO public.daberna_topup_requests(user_id,amount,transfer_reference,receipt_object_path)
  VALUES(v_uid,p_amount,v_reference,nullif(p_receipt_object_path,''))
  RETURNING id INTO v_id;
  RETURN jsonb_build_object('ok',true,'request_id',v_id,'status','pending',
    'message','درخواست ثبت شد؛ شارژ پس از بررسی و تأیید انجام می‌شود.');
EXCEPTION WHEN unique_violation THEN
  RAISE EXCEPTION 'duplicate_transfer_reference';
END;
$$;
REVOKE ALL ON FUNCTION public.daberna_create_topup_request(bigint,text,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.daberna_create_topup_request(bigint,text,text) TO authenticated;

CREATE OR REPLACE FUNCTION public.daberna_get_my_topup_requests(p_limit integer DEFAULT 20)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE v_uid uuid := auth.uid();
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'authentication_required'; END IF;
  RETURN coalesce((
    SELECT jsonb_agg(to_jsonb(q) ORDER BY q.created_at DESC)
    FROM (
      SELECT id,amount,transfer_reference,status,created_at,reviewed_at,review_note
      FROM public.daberna_topup_requests
      WHERE user_id=v_uid
      ORDER BY created_at DESC
      LIMIT greatest(1,least(coalesce(p_limit,20),50))
    ) q
  ),'[]'::jsonb);
END;
$$;
REVOKE ALL ON FUNCTION public.daberna_get_my_topup_requests(integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.daberna_get_my_topup_requests(integer) TO authenticated;

CREATE OR REPLACE FUNCTION public.daberna_admin_set_topup_destination(
  p_destination_card text, p_destination_name text
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE v_admin uuid;
BEGIN
  v_admin:=public.daberna_admin_require();
  IF length(regexp_replace(coalesce(p_destination_card,''),'\D','','g'))<>16
     OR nullif(trim(p_destination_name),'') IS NULL THEN
    RAISE EXCEPTION 'invalid_topup_destination';
  END IF;
  UPDATE public.daberna_topup_settings
  SET destination_card=regexp_replace(p_destination_card,'\s','','g'),
      destination_name=trim(p_destination_name),updated_at=now(),updated_by=v_admin
  WHERE singleton=true;
  PERFORM public.daberna_admin_audit_write('topup_destination_updated','wallet_topup','settings',NULL,
    jsonb_build_object('card_last_four',right(regexp_replace(p_destination_card,'\D','','g'),4)));
  RETURN jsonb_build_object('ok',true);
END;
$$;
REVOKE ALL ON FUNCTION public.daberna_admin_set_topup_destination(text,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.daberna_admin_set_topup_destination(text,text) TO authenticated;

CREATE OR REPLACE FUNCTION public.daberna_admin_list_topup_requests(
  p_status text DEFAULT 'pending', p_limit integer DEFAULT 50, p_offset integer DEFAULT 0
) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
BEGIN
  PERFORM public.daberna_admin_require();
  IF p_status IS NOT NULL AND p_status NOT IN ('pending','approved','rejected') THEN
    RAISE EXCEPTION 'invalid_topup_status';
  END IF;
  RETURN coalesce((
    SELECT jsonb_agg(to_jsonb(q) ORDER BY q.created_at ASC)
    FROM (
      SELECT r.id,r.user_id,p.player_id,p.username,r.amount,r.transfer_reference,
        r.receipt_object_path,r.status,r.created_at,r.reviewed_at,r.review_note
      FROM public.daberna_topup_requests r
      JOIN public.profiles p ON p.id=r.user_id
      WHERE p_status IS NULL OR r.status=p_status
      ORDER BY r.created_at ASC
      LIMIT greatest(1,least(coalesce(p_limit,50),100))
      OFFSET greatest(0,coalesce(p_offset,0))
    ) q
  ),'[]'::jsonb);
END;
$$;
REVOKE ALL ON FUNCTION public.daberna_admin_list_topup_requests(text,integer,integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.daberna_admin_list_topup_requests(text,integer,integer) TO authenticated;

CREATE OR REPLACE FUNCTION public.daberna_admin_decide_topup_request(
  p_request_id uuid, p_decision text, p_reason text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE v_admin uuid; v_req public.daberna_topup_requests%rowtype;
  v_key text; v_balance numeric(12,2);
BEGIN
  v_admin:=public.daberna_admin_require();
  IF p_decision NOT IN ('approve','reject') THEN RAISE EXCEPTION 'invalid_topup_decision'; END IF;
  SELECT * INTO v_req FROM public.daberna_topup_requests
  WHERE id=p_request_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'topup_request_not_found'; END IF;
  IF v_req.status<>'pending' THEN RAISE EXCEPTION 'topup_request_already_reviewed'; END IF;
  IF p_decision='reject' AND nullif(trim(p_reason),'') IS NULL THEN
    RAISE EXCEPTION 'rejection_reason_required';
  END IF;

  IF p_decision='approve' THEN
    v_key:='wallet_topup_request:'||v_req.id::text;
    v_balance:=public.wallet_post_transaction(
      v_req.user_id,v_req.amount,'admin_credit',NULL,v_key,
      'شارژ کیف پول با کارت‌به‌کارت؛ درخواست '||v_req.id::text
    );
    UPDATE public.daberna_topup_requests
    SET status='approved',reviewed_at=now(),reviewed_by=v_admin,
        review_note=nullif(trim(p_reason),''),wallet_transaction_key=v_key
    WHERE id=v_req.id;
  ELSE
    UPDATE public.daberna_topup_requests
    SET status='rejected',reviewed_at=now(),reviewed_by=v_admin,review_note=trim(p_reason)
    WHERE id=v_req.id;
  END IF;

  PERFORM public.daberna_admin_audit_write(
    CASE WHEN p_decision='approve' THEN 'topup_approved' ELSE 'topup_rejected' END,
    'wallet_topup',v_req.id::text,p_reason,
    jsonb_build_object('user_id',v_req.user_id,'amount',v_req.amount,
      'transfer_reference',v_req.transfer_reference)
  );
  RETURN jsonb_build_object('ok',true,'request_id',v_req.id,'status',
    CASE WHEN p_decision='approve' THEN 'approved' ELSE 'rejected' END,
    'balance_after',v_balance);
END;
$$;
REVOKE ALL ON FUNCTION public.daberna_admin_decide_topup_request(uuid,text,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.daberna_admin_decide_topup_request(uuid,text,text) TO authenticated;
