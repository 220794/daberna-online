-- Record the payer card suffix for easier manual bank-statement matching.
ALTER TABLE public.daberna_topup_requests
  ADD COLUMN IF NOT EXISTS source_card_last4 text;
UPDATE public.daberna_topup_requests SET source_card_last4='0000' WHERE source_card_last4 IS NULL;
ALTER TABLE public.daberna_topup_requests ALTER COLUMN source_card_last4 SET NOT NULL;
ALTER TABLE public.daberna_topup_requests
  DROP CONSTRAINT IF EXISTS daberna_topup_source_card_last4_check;
ALTER TABLE public.daberna_topup_requests
  ADD CONSTRAINT daberna_topup_source_card_last4_check
  CHECK (
    char_length(source_card_last4)=4 AND
    char_length(translate(source_card_last4,'0123456789',''))=0
  );

ALTER TABLE public.daberna_topup_requests
  DROP CONSTRAINT IF EXISTS daberna_topup_reference_unique;
ALTER TABLE public.daberna_topup_requests
  ADD CONSTRAINT daberna_topup_reference_card_amount_unique
  UNIQUE (source_card_last4, amount, transfer_reference);

DROP FUNCTION IF EXISTS public.daberna_create_topup_request(bigint,text,text);
CREATE FUNCTION public.daberna_create_topup_request(
  p_amount bigint,
  p_source_card_last4 text,
  p_transfer_reference text,
  p_receipt_object_path text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_id uuid;
  v_reference text := trim(coalesce(p_transfer_reference,''));
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'authentication_required'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.profiles WHERE id=v_uid) THEN RAISE EXCEPTION 'profile_required'; END IF;
  IF p_amount IS NULL OR p_amount<500000 OR p_amount>10000000 THEN RAISE EXCEPTION 'topup_amount_out_of_range'; END IF;
  IF p_source_card_last4 IS NULL OR char_length(p_source_card_last4)<>4
     OR char_length(translate(p_source_card_last4,'0123456789',''))<>0 THEN
    RAISE EXCEPTION 'source_card_last4_invalid';
  END IF;
  IF char_length(v_reference)<4 OR char_length(v_reference)>100 THEN RAISE EXCEPTION 'transfer_reference_required'; END IF;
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
      SELECT r.id,r.user_id,p.player_id,p.username,r.amount,r.source_card_last4,
        r.transfer_reference,r.receipt_object_path,r.status,r.created_at,r.reviewed_at,r.review_note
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
