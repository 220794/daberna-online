-- Keep the original room creator as the room owner; never transfer host ownership.
-- Once the creator leaves, any remaining member may start a waiting room.
-- During play, any connected member may request a draw. Row locking and
-- last_draw_at ensure only one number is drawn per four-second interval.

alter table public.daberna_rooms
  add column if not exists last_draw_at timestamptz;

create or replace function public.start_daberna_room(p_code text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user_id uuid := auth.uid();
  v_room public.daberna_rooms%rowtype;
  v_count integer;
  v_host_is_present boolean;
begin
  if v_user_id is null then raise exception 'ابتدا وارد حساب شو.'; end if;
  select * into v_room
  from public.daberna_rooms r
  where r.code = upper(trim(p_code))
  for update;
  if not found then raise exception 'اتاق پیدا نشد.'; end if;

  if not exists (
    select 1 from public.daberna_room_players rp
    where rp.room_id = v_room.id and rp.user_id = v_user_id
  ) then raise exception 'شما عضو این اتاق نیستی.'; end if;

  if v_room.status <> 'waiting' then raise exception 'این اتاق در وضعیت انتظار نیست.'; end if;

  select exists (
    select 1 from public.daberna_room_players rp
    where rp.room_id = v_room.id and rp.user_id = v_room.host_user_id
  ) into v_host_is_present;

  if v_host_is_present and v_room.host_user_id <> v_user_id then
    raise exception 'تا وقتی سازنده اتاق حضور دارد، فقط او می‌تواند بازی را شروع کند.';
  end if;

  select count(*) into v_count
  from public.daberna_room_players rp where rp.room_id = v_room.id;
  if v_count < 2 then raise exception 'برای شروع، حداقل دو بازیکن لازم است.'; end if;

  update public.daberna_rooms
  set status = 'playing', started_at = now(), last_draw_at = null, updated_at = now()
  where id = v_room.id;

  return public._daberna_room_state(v_room.id);
end;
$$;

create or replace function public.draw_daberna_number(p_code text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user_id uuid := auth.uid();
  v_room public.daberna_rooms%rowtype;
  v_number integer;
  v_called integer[];
  v_winners uuid[] := '{}';
begin
  if v_user_id is null then raise exception 'ابتدا وارد حساب شو.'; end if;

  select * into v_room
  from public.daberna_rooms r
  where r.code = upper(trim(p_code))
  for update;
  if not found then raise exception 'اتاق پیدا نشد.'; end if;

  if not exists (
    select 1 from public.daberna_room_players rp
    where rp.room_id = v_room.id and rp.user_id = v_user_id
  ) then raise exception 'شما عضو این اتاق نیستی.'; end if;

  if v_room.status <> 'playing' then
    return public._daberna_room_state(v_room.id);
  end if;

  -- Calls from all clients are serialized by FOR UPDATE. Only the first
  -- request in each four-second window advances the game.
  if v_room.last_draw_at is not null
     and v_room.last_draw_at > now() - interval '4 seconds' then
    return public._daberna_room_state(v_room.id);
  end if;

  select n into v_number
  from generate_series(1, 90) as n
  where not (n = any(v_room.called_numbers))
  order by random()
  limit 1;

  if v_number is null then
    update public.daberna_rooms
    set status = 'finished', updated_at = now()
    where id = v_room.id;
    return public._daberna_room_state(v_room.id);
  end if;

  v_called := array_append(v_room.called_numbers, v_number);

  select coalesce(array_agg(rp.user_id order by rp.joined_at), '{}'::uuid[])
  into v_winners
  from public.daberna_room_players rp
  where rp.room_id = v_room.id
    and exists (
      select 1
      from jsonb_array_elements(rp.cards) as c(card)
      where not exists (
        select 1
        from jsonb_array_elements(c.card) as row_data(row_json)
        cross join lateral jsonb_array_elements(row_data.row_json) as cell(value)
        where jsonb_typeof(cell.value) <> 'null'
          and not ((cell.value #>> '{}')::integer = any(v_called))
      )
    );

  update public.daberna_rooms
  set called_numbers = v_called,
      status = case when cardinality(v_winners) = 0 then 'playing' else 'finished' end,
      winner_user_id = v_winners[1],
      winner_user_ids = v_winners,
      last_draw_at = now(),
      updated_at = now()
  where id = v_room.id;

  return public._daberna_room_state(v_room.id);
end;
$$;

create or replace function public.leave_daberna_room(p_code text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user_id uuid := auth.uid();
  v_room public.daberna_rooms%rowtype;
begin
  if v_user_id is null then raise exception 'ابتدا وارد حساب شو.'; end if;

  select * into v_room
  from public.daberna_rooms r
  where r.code = upper(trim(p_code))
  for update;

  if not found then
    return jsonb_build_object('left', true, 'room_deleted', true);
  end if;

  delete from public.daberna_room_players
  where room_id = v_room.id and user_id = v_user_id;
  if not found then raise exception 'شما عضو این اتاق نیستی.'; end if;

  if not exists (
    select 1 from public.daberna_room_players rp where rp.room_id = v_room.id
  ) then
    delete from public.daberna_rooms where id = v_room.id;
    return jsonb_build_object('left', true, 'room_deleted', true);
  end if;

  -- Deliberately keep host_user_id unchanged. No host handoff occurs.
  update public.daberna_rooms
  set updated_at = now()
  where id = v_room.id;

  return jsonb_build_object('left', true, 'room_deleted', false);
end;
$$;

revoke all on function public.start_daberna_room(text) from public, anon, authenticated;
revoke all on function public.draw_daberna_number(text) from public, anon, authenticated;
revoke all on function public.leave_daberna_room(text) from public, anon, authenticated;

grant execute on function public.start_daberna_room(text) to authenticated;
grant execute on function public.draw_daberna_number(text) to authenticated;
grant execute on function public.leave_daberna_room(text) to authenticated;
