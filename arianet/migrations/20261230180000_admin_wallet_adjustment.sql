-- Secure, auditable owner-only wallet corrections.
-- Keep the older disabled RPC disabled; expose a separately named, explicitly audited operation.
CREATE OR REPLACE FUNCTION public.daberna_admin_adjust_wallet(
  p_player_id bigint,
  p_amount numeric,
  p_reason text
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE
  v_admin uuid;
  v_target uuid;
  v_before numeric(12,2);
  v_after numeric(12,2);
  v_type text;
  v_key text;
BEGIN
  v_admin := public.daberna_admin_require();

  IF p_amount IS NULL OR p_amount = 0 OR p_amount <> trunc(p_amount)
     OR abs(p_amount) > 1000000000 THEN
    RAISE EXCEPTION 'invalid_amount';
  END IF;
  IF nullif(trim(p_reason), '') IS NULL OR char_length(trim(p_reason)) > 500 THEN
    RAISE EXCEPTION 'reason_required_or_too_long';
  END IF;

  SELECT id, wallet_balance
    INTO v_target, v_before
  FROM public.profiles
  WHERE player_id = p_player_id
  FOR UPDATE;

  IF v_target IS NULL THEN
    RAISE EXCEPTION 'player_not_found';
  END IF;

  v_type := CASE WHEN p_amount > 0 THEN 'admin_credit' ELSE 'admin_debit' END;
  v_key := 'admin_wallet_adjustment:' || gen_random_uuid()::text;

  PERFORM public.wallet_post_transaction(
    v_target, p_amount, v_type, NULL, v_key, trim(p_reason)
  );

  SELECT wallet_balance INTO v_after
  FROM public.profiles
  WHERE id = v_target;

  PERFORM public.daberna_admin_audit_write(
    'wallet_adjust', 'player', p_player_id::text, trim(p_reason),
    jsonb_build_object(
      'amount', p_amount,
      'transaction_type', v_type,
      'balance_before', v_before,
      'balance_after', v_after
    )
  );

  RETURN jsonb_build_object(
    'ok', true,
    'player_id', p_player_id,
    'amount', p_amount,
    'transaction_type', v_type,
    'balance_before', v_before,
    'balance_after', v_after
  );
END;
$$;

REVOKE ALL ON FUNCTION public.daberna_admin_adjust_wallet(bigint,numeric,text)
FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.daberna_admin_adjust_wallet(bigint,numeric,text)
TO authenticated;
