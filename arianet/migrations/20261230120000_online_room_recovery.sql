-- Restore a player's most recent room after a lost connection, page reload, or device restart.
-- Membership and room data remain server-owned; no wallet operation is performed here.

CREATE INDEX IF NOT EXISTS daberna_room_members_user_recent_idx
  ON public.daberna_room_members(user_id, joined_at DESC);

CREATE OR REPLACE FUNCTION public.get_my_daberna_recovery_room()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE
  v_room record;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'authentication_required';
  END IF;

  SELECT r.id, r.code, r.status, r.created_at
    INTO v_room
  FROM public.daberna_room_members m
  JOIN public.daberna_rooms r ON r.id = m.room_id
  WHERE m.user_id = auth.uid()
    AND r.status IN ('waiting', 'playing', 'finished')
  ORDER BY r.created_at DESC, m.joined_at DESC
  LIMIT 1;

  IF NOT FOUND THEN
    RETURN NULL;
  END IF;

  RETURN jsonb_build_object(
    'room_id', v_room.id,
    'code', v_room.code,
    'status', v_room.status,
    'created_at', v_room.created_at
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_my_daberna_recovery_room() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_my_daberna_recovery_room() TO authenticated;
