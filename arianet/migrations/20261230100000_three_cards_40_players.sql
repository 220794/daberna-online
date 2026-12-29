-- Three cards per player and a hard 40-player room limit.
-- Each member.card stores three consecutive 3x9 cards (9x9 JSON array).
-- Existing room RPCs and the server worker already traverse all rows in member.card,
-- so manual marking, 30-second auto-marking, and winner settlement cover all 45 numbers.

CREATE OR REPLACE FUNCTION public.generate_daberna_card()
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
SET search_path = public, pg_temp
AS $$
DECLARE
  v_grid integer[][] := array_fill(NULL::integer, ARRAY[3,9]);
  v_selected boolean[][] := array_fill(false, ARRAY[3,9]);
  v_cols integer[];
  v_rows integer[];
  v_values integer[];
  v_col integer;
  v_row integer;
  v_i integer;
  v_min integer;
  v_max integer;
  v_number integer;
BEGIN
  -- Exactly five occupied cells in each row.
  FOR v_row IN 1..3 LOOP
    v_cols := ARRAY[]::integer[];
    WHILE cardinality(v_cols) < 5 LOOP
      v_col := floor(random() * 9)::integer + 1;
      IF NOT (v_col = ANY(v_cols)) THEN
        v_cols := array_append(v_cols, v_col);
        v_selected[v_row][v_col] := true;
      END IF;
    END LOOP;
  END LOOP;

  -- Values are unique and ascending within each column.
  FOR v_col IN 1..9 LOOP
    v_rows := ARRAY[]::integer[];
    FOR v_row IN 1..3 LOOP
      IF v_selected[v_row][v_col] THEN
        v_rows := array_append(v_rows, v_row);
      END IF;
    END LOOP;

    v_min := CASE WHEN v_col = 1 THEN 1 ELSE (v_col - 1) * 10 END;
    v_max := CASE WHEN v_col = 9 THEN 90 ELSE v_col * 10 - 1 END;
    v_values := ARRAY[]::integer[];

    WHILE cardinality(v_values) < cardinality(v_rows) LOOP
      v_number := floor(random() * (v_max - v_min + 1))::integer + v_min;
      IF NOT (v_number = ANY(v_values)) THEN
        v_values := array_append(v_values, v_number);
      END IF;
    END LOOP;

    SELECT array_agg(x ORDER BY x) INTO v_values
    FROM unnest(v_values) AS x;

    FOR v_i IN 1..cardinality(v_rows) LOOP
      v_grid[v_rows[v_i]][v_col] := v_values[v_i];
    END LOOP;
  END LOOP;

  RETURN to_jsonb(v_grid);
END;
$$;

REVOKE ALL ON FUNCTION public.generate_daberna_card() FROM PUBLIC, anon, authenticated;

-- Preserve existing waiting rooms and give their current members two additional cards.
UPDATE public.daberna_room_members m
SET card = m.card || public.generate_daberna_card() || public.generate_daberna_card()
WHERE jsonb_typeof(m.card) = 'array'
  AND jsonb_array_length(m.card) = 3
  AND EXISTS (
    SELECT 1 FROM public.daberna_rooms r
    WHERE r.id = m.room_id AND r.status = 'waiting'
  );

-- Increase the enforced capacity, not merely the displayed value.
DO $$
DECLARE
  v_constraint record;
BEGIN
  FOR v_constraint IN
    SELECT conname
    FROM pg_constraint
    WHERE conrelid = 'public.daberna_rooms'::regclass
      AND contype = 'c'
      AND pg_get_constraintdef(oid) ILIKE '%max_players%'
  LOOP
    EXECUTE format('ALTER TABLE public.daberna_rooms DROP CONSTRAINT %I', v_constraint.conname);
  END LOOP;
END;
$$;

ALTER TABLE public.daberna_rooms
  ALTER COLUMN max_players SET DEFAULT 40;

UPDATE public.daberna_rooms
SET max_players = 40
WHERE max_players <> 40;

ALTER TABLE public.daberna_rooms
  ADD CONSTRAINT daberna_rooms_max_players_check
  CHECK (max_players BETWEEN 2 AND 40);

-- Validate exactly three 3x9 cards, each containing exactly 15 distinct numbers.
CREATE OR REPLACE FUNCTION public.is_valid_daberna_card(p_card jsonb)
RETURNS boolean
LANGUAGE plpgsql
IMMUTABLE
SET search_path = public, pg_temp
AS $$
DECLARE
  v_row jsonb;
  v_cell jsonb;
  v_numbers integer[] := ARRAY[]::integer[];
  v_number integer;
  v_row_index integer := 0;
  v_row_count integer;
BEGIN
  IF p_card IS NULL
     OR jsonb_typeof(p_card) <> 'array'
     OR jsonb_array_length(p_card) <> 9 THEN
    RETURN false;
  END IF;

  FOR v_row IN SELECT value FROM jsonb_array_elements(p_card)
  LOOP
    v_row_index := v_row_index + 1;
    IF jsonb_typeof(v_row) <> 'array' OR jsonb_array_length(v_row) <> 9 THEN
      RETURN false;
    END IF;

    IF mod(v_row_index - 1, 3) = 0 THEN
      v_numbers := ARRAY[]::integer[];
    END IF;

    v_row_count := 0;
    FOR v_cell IN SELECT value FROM jsonb_array_elements(v_row)
    LOOP
      IF v_cell <> 'null'::jsonb THEN
        IF jsonb_typeof(v_cell) <> 'number' THEN
          RETURN false;
        END IF;
        v_number := (v_cell #>> '{}')::integer;
        IF v_number < 1 OR v_number > 90 OR v_number = ANY(v_numbers) THEN
          RETURN false;
        END IF;
        v_numbers := array_append(v_numbers, v_number);
        v_row_count := v_row_count + 1;
      END IF;
    END LOOP;

    IF v_row_count <> 5 THEN
      RETURN false;
    END IF;

    IF mod(v_row_index, 3) = 0 AND cardinality(v_numbers) <> 15 THEN
      RETURN false;
    END IF;
  END LOOP;

  RETURN v_row_index = 9;
END;
$$;

REVOKE ALL ON FUNCTION public.is_valid_daberna_card(jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_valid_daberna_card(jsonb) TO authenticated;
