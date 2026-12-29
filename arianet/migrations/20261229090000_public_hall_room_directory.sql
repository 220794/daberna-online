-- Public directory for waiting Daberna rooms. Only safe lobby metadata is exposed.
-- Entry is currently free; the amount is returned as zero until a server-side fee system exists.
CREATE OR REPLACE FUNCTION public.list_daberna_open_rooms()
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT COALESCE(
    jsonb_agg(
      jsonb_build_object(
        'room_id', r.id,
        'code', r.code,
        'players_count', COALESCE(m.player_count, 0),
        'remaining', GREATEST(0, r.max_players - COALESCE(m.player_count, 0)),
        'entry_fee', 0,
        'created_at', r.created_at
      )
      ORDER BY r.created_at DESC
    ),
    '[]'::jsonb
  )
  FROM public.daberna_rooms r
  LEFT JOIN LATERAL (
    SELECT count(*)::integer AS player_count
    FROM public.daberna_room_members rm
    WHERE rm.room_id = r.id
  ) m ON true
  WHERE r.status = 'waiting'
    AND COALESCE(m.player_count, 0) < r.max_players;
$$;

REVOKE ALL ON FUNCTION public.list_daberna_open_rooms() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.list_daberna_open_rooms() TO authenticated;
