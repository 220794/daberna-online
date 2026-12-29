-- Raise the owner-configurable room capacity from 20 to 40.
-- Keep the existing active-room limit and entry-fee options unchanged.

ALTER TABLE public.daberna_admin_settings
  DROP CONSTRAINT IF EXISTS daberna_admin_settings_max_players_per_room_check;

ALTER TABLE public.daberna_admin_settings
  ADD CONSTRAINT daberna_admin_settings_max_players_per_room_check
  CHECK (max_players_per_room BETWEEN 2 AND 40);

CREATE OR REPLACE FUNCTION public.daberna_admin_update_settings(
  p_max_players smallint, p_max_rooms smallint, p_entry_fees bigint[]
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE v_uid uuid;
BEGIN
  v_uid:=public.daberna_admin_require();
  IF p_max_players NOT BETWEEN 2 AND 40 OR p_max_rooms NOT BETWEEN 1 AND 10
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

-- Set the requested current capacity to 40. Preserve the active-room cap and fees.
UPDATE public.daberna_admin_settings
SET max_players_per_room=40, updated_at=now()
WHERE singleton=true;
