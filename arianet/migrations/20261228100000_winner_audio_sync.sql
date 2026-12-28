-- Synchronize winner announcement audio across all room members.
-- The server records one immutable winner timestamp; clients schedule playback
-- against this timestamp rather than playing immediately when their poll returns.
alter table public.daberna_rooms
  add column if not exists winner_at timestamptz;

update public.daberna_rooms
set winner_at = now()
where status = 'finished' and winner_id is not null and winner_at is null;

create or replace function public.process_daberna_auto_marks(p_room_id uuid)
returns jsonb
language plpgsql security definer
set search_path = public, auth, pg_temp
as $$
declare
  v_winner uuid;
  v_call record;
begin
  if auth.uid() is null or not public.is_daberna_room_member(p_room_id) then
    raise exception 'room_membership_required';
  end if;
  perform 1 from public.daberna_rooms where id=p_room_id and status='playing' for update;
  if not found then raise exception 'room_not_playing'; end if;

  for v_call in
    select number from public.daberna_room_calls
    where room_id = p_room_id and called_at <= now() - interval '30 seconds' and auto_processed_at is null
  loop
    update public.daberna_room_members m
    set marks = array_append(m.marks, v_call.number)
    where m.room_id = p_room_id
      and not (v_call.number = any(m.marks))
      and exists (
        select 1
        from jsonb_array_elements(m.card) as r(row_data)
        cross join jsonb_array_elements(r.row_data) as c(cell)
        where c.cell <> 'null'::jsonb
          and (c.cell #>> '{}')::integer = v_call.number
      );
  end loop;

  update public.daberna_room_calls
  set auto_processed_at = now()
  where room_id = p_room_id
    and called_at <= now() - interval '30 seconds'
    and auto_processed_at is null;

  select m.user_id into v_winner
  from public.daberna_room_members m
  where m.room_id = p_room_id
    and not exists (
      select 1
      from jsonb_array_elements(m.card) as r(row_data)
      cross join jsonb_array_elements(r.row_data) as c(cell)
      where c.cell <> 'null'::jsonb
        and not ((c.cell #>> '{}')::integer = any(m.marks))
    )
  order by m.joined_at
  limit 1;

  if v_winner is not null then
    update public.daberna_rooms
    set status = 'finished', winner_id = v_winner, winner_at = clock_timestamp()
    where id = p_room_id and status = 'playing';
  end if;

  return jsonb_build_object('processed', true, 'winner_id', v_winner);
end;
$$;

create or replace function public.get_daberna_room_state(p_room_id uuid)
returns jsonb
language plpgsql stable security definer
set search_path = public, auth, pg_temp
as $$
declare
  v_room public.daberna_rooms%rowtype;
  v_members jsonb;
  v_calls jsonb;
begin
  if auth.uid() is null or not public.is_daberna_room_member(p_room_id) then
    raise exception 'room_membership_required';
  end if;
  select * into v_room from public.daberna_rooms where id = p_room_id;
  if not found then raise exception 'room_not_found'; end if;

  select coalesce(jsonb_agg(jsonb_build_object(
    'user_id', m.user_id, 'username', m.username, 'card', case when m.user_id = auth.uid() then m.card else null end,
    'marks', to_jsonb(m.marks), 'joined_at', m.joined_at,
    'is_host', m.user_id = v_room.host_id
  ) order by m.joined_at), '[]'::jsonb)
  into v_members
  from public.daberna_room_members m where m.room_id = p_room_id;

  select coalesce(jsonb_agg(jsonb_build_object(
    'number', c.number, 'called_at', c.called_at, 'auto_processed_at', c.auto_processed_at
  ) order by c.called_at), '[]'::jsonb)
  into v_calls
  from public.daberna_room_calls c where c.room_id = p_room_id;

  return jsonb_build_object(
    'server_now', now(),
    'room', jsonb_build_object(
      'id', v_room.id, 'code', v_room.code, 'host_id', v_room.host_id,
      'status', v_room.status, 'max_players', v_room.max_players,
      'next_draw_at', v_room.next_draw_at, 'winner_id', v_room.winner_id,
      'winner_at', v_room.winner_at
    ),
    'members', v_members, 'calls', v_calls
  );
end;
$$;

-- Include the canonical winner timestamp in realtime room notifications.
create or replace function public.broadcast_daberna_room_change()
returns trigger
language plpgsql security definer
set search_path = public, realtime, pg_temp
as $$
declare
  v_room_id uuid;
  v_host_id uuid;
  v_payload jsonb;
begin
  if tg_table_name = 'daberna_rooms' then
    if tg_op = 'DELETE' then
      v_room_id := old.id;
      v_payload := jsonb_build_object('table','daberna_rooms','op','DELETE','id',old.id);
    else
      v_room_id := new.id;
      v_payload := jsonb_build_object('table','daberna_rooms','op',tg_op,'data',jsonb_build_object(
        'id',new.id,'code',new.code,'host_id',new.host_id,'status',new.status,
        'max_players',new.max_players,'next_draw_at',new.next_draw_at,'winner_id',new.winner_id,
        'winner_at',new.winner_at
      ));
    end if;
  elsif tg_table_name = 'daberna_room_members' then
    if tg_op = 'DELETE' then v_room_id := old.room_id; else v_room_id := new.room_id; end if;
    select host_id into v_host_id from public.daberna_rooms where id=v_room_id;
    if tg_op = 'DELETE' then
      v_payload := jsonb_build_object('table','daberna_room_members','op','DELETE','id',old.user_id);
    else
      v_payload := jsonb_build_object('table','daberna_room_members','op',tg_op,'data',jsonb_build_object(
        'user_id',new.user_id,'username',new.username,'marks',to_jsonb(new.marks),
        'joined_at',new.joined_at,'is_host',new.user_id=v_host_id
      ));
    end if;
  else
    if tg_op = 'DELETE' then
      v_room_id := old.room_id;
      v_payload := jsonb_build_object('table','daberna_room_calls','op','DELETE','id',old.number);
    else
      v_room_id := new.room_id;
      v_payload := jsonb_build_object('table','daberna_room_calls','op',tg_op,'data',jsonb_build_object(
        'number',new.number,'called_at',new.called_at,'auto_processed_at',new.auto_processed_at
      ));
    end if;
  end if;

  perform realtime.broadcast(
    'daberna-room-' || v_room_id::text,
    'room_changed',
    v_payload,
    false
  );

  if tg_op = 'DELETE' then return old; else return new; end if;
end;
$$;

 
-- Manual marking can also complete a card; persist the same canonical winner timestamp.
create or replace function public.mark_daberna_number(p_room_id uuid, p_number integer)
returns jsonb
language plpgsql security definer
set search_path = public, auth, pg_temp
as $$
declare
  v_call public.daberna_room_calls%rowtype;
  v_member public.daberna_room_members%rowtype;
  v_winner uuid;
begin
  if auth.uid() is null then raise exception 'authentication_required'; end if;
  perform 1 from public.daberna_rooms where id=p_room_id and status='playing' for update;
  if not found then raise exception 'room_not_playing'; end if;

  select * into v_member from public.daberna_room_members
  where room_id = p_room_id and user_id = auth.uid() for update;
  if not found then raise exception 'room_membership_required'; end if;

  select * into v_call from public.daberna_room_calls
  where room_id = p_room_id and number = p_number;
  if not found then raise exception 'number_not_called'; end if;
  if v_call.called_at + interval '30 seconds' <= now() then
    raise exception 'mark_window_expired';
  end if;

  if not exists (
    select 1
    from jsonb_array_elements(v_member.card) as r(row_data)
    cross join jsonb_array_elements(r.row_data) as c(cell)
    where c.cell <> 'null'::jsonb and (c.cell #>> '{}')::integer = p_number
  ) then raise exception 'number_not_on_your_card'; end if;

  update public.daberna_room_members
  set marks = case when p_number = any(marks) then marks else array_append(marks, p_number) end
  where room_id = p_room_id and user_id = auth.uid();

  select m.user_id into v_winner
  from public.daberna_room_members m
  where m.room_id = p_room_id
    and not exists (
      select 1
      from jsonb_array_elements(m.card) as r(row_data)
      cross join jsonb_array_elements(r.row_data) as c(cell)
      where c.cell <> 'null'::jsonb
        and not ((c.cell #>> '{}')::integer = any(m.marks))
    )
  order by m.joined_at
  limit 1;

  if v_winner is not null then
    update public.daberna_rooms
    set status = 'finished',
        winner_id = v_winner,
        winner_at = clock_timestamp()
    where id = p_room_id and status = 'playing';
  end if;

  return jsonb_build_object('marked', true, 'winner_id', v_winner);
end;
$$;

revoke all on function public.mark_daberna_number(uuid,integer) from public, anon;
grant execute on function public.mark_daberna_number(uuid,integer) to authenticated;
