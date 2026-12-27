-- Private online Daberna rooms (up to 20 authenticated players).
create table if not exists public.daberna_rooms (
  id uuid primary key default gen_random_uuid(),
  code text not null unique,
  host_id uuid not null references auth.users(id) on delete cascade,
  status text not null default 'waiting' check (status in ('waiting','playing','finished')),
  max_players smallint not null default 20 check (max_players = 20),
  created_at timestamptz not null default now(),
  started_at timestamptz,
  next_draw_at timestamptz,
  winner_id uuid references auth.users(id)
);

create table if not exists public.daberna_room_members (
  room_id uuid not null references public.daberna_rooms(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  username text not null,
  card jsonb not null,
  marks integer[] not null default '{}',
  joined_at timestamptz not null default now(),
  primary key (room_id, user_id)
);

create table if not exists public.daberna_room_calls (
  room_id uuid not null references public.daberna_rooms(id) on delete cascade,
  number smallint not null check (number between 1 and 90),
  called_at timestamptz not null default now(),
  auto_processed_at timestamptz,
  primary key (room_id, number)
);

create index if not exists daberna_room_members_user_idx
  on public.daberna_room_members(user_id, joined_at desc);
create index if not exists daberna_room_calls_due_idx
  on public.daberna_room_calls(room_id, called_at);

alter table public.daberna_rooms enable row level security;
alter table public.daberna_room_members enable row level security;
alter table public.daberna_room_calls enable row level security;

revoke all on public.daberna_rooms, public.daberna_room_members, public.daberna_room_calls from anon, authenticated;
-- All room reads go through the membership-checked RPC; never expose other players' cards via REST.

create or replace function public.is_daberna_room_member(p_room_id uuid)
returns boolean
language sql stable security definer
set search_path = public, pg_temp
as $$
  select exists (
    select 1 from public.daberna_room_members m
    where m.room_id = p_room_id and m.user_id = auth.uid()
  );
$$;

revoke all on function public.is_daberna_room_member(uuid) from public, anon;
grant execute on function public.is_daberna_room_member(uuid) to authenticated;

drop policy if exists "Room members can read their rooms" on public.daberna_rooms;
create policy "Room members can read their rooms"
  on public.daberna_rooms for select to authenticated
  using (public.is_daberna_room_member(id));

drop policy if exists "Room members can read the roster" on public.daberna_room_members;
create policy "Room members can read the roster"
  on public.daberna_room_members for select to authenticated
  using (public.is_daberna_room_member(room_id));

drop policy if exists "Room members can read called numbers" on public.daberna_room_calls;
create policy "Room members can read called numbers"
  on public.daberna_room_calls for select to authenticated
  using (public.is_daberna_room_member(room_id));


create or replace function public.is_valid_daberna_card(p_card jsonb)
returns boolean
language plpgsql immutable
set search_path = public, pg_temp
as $$
declare
  v_row jsonb;
  v_cell jsonb;
  v_numbers integer[] := '{}';
  v_number integer;
begin
  if jsonb_typeof(p_card) <> 'array' or jsonb_array_length(p_card) <> 3 then return false; end if;
  for v_row in select value from jsonb_array_elements(p_card)
  loop
    if jsonb_typeof(v_row) <> 'array' or jsonb_array_length(v_row) <> 9 then return false; end if;
    for v_cell in select value from jsonb_array_elements(v_row)
    loop
      if v_cell <> 'null'::jsonb then
        if jsonb_typeof(v_cell) <> 'number' then return false; end if;
        v_number := (v_cell #>> '{}')::integer;
        if v_number < 1 or v_number > 90 or v_number = any(v_numbers) then return false; end if;
        v_numbers := array_append(v_numbers, v_number);
      end if;
    end loop;
  end loop;
  return cardinality(v_numbers) = 15;
end;
$$;

revoke all on function public.is_valid_daberna_card(jsonb) from public, anon;
grant execute on function public.is_valid_daberna_card(jsonb) to authenticated;

create or replace function public.create_daberna_room(p_card jsonb)
returns jsonb
language plpgsql security definer
set search_path = public, auth, pg_temp
as $$
declare
  v_user uuid := auth.uid();
  v_name text;
  v_room public.daberna_rooms%rowtype;
  v_code text;
  v_try integer := 0;
begin
  if v_user is null then raise exception 'authentication_required'; end if;
  if not public.is_valid_daberna_card(p_card) then raise exception 'invalid_card'; end if;
  select username into v_name from public.profiles where id = v_user;
  if v_name is null then raise exception 'profile_required'; end if;

  loop
    v_code := upper(substr(md5(gen_random_uuid()::text), 1, 6));
    begin
      insert into public.daberna_rooms(code, host_id)
      values (v_code, v_user) returning * into v_room;
      exit;
    exception when unique_violation then
      v_try := v_try + 1;
      if v_try >= 10 then raise exception 'room_code_generation_failed'; end if;
    end;
  end loop;

  insert into public.daberna_room_members(room_id, user_id, username, card)
  values (v_room.id, v_user, v_name, p_card);

  return jsonb_build_object('room_id', v_room.id, 'code', v_room.code, 'status', v_room.status);
end;
$$;

create or replace function public.join_daberna_room(p_code text, p_card jsonb)
returns jsonb
language plpgsql security definer
set search_path = public, auth, pg_temp
as $$
declare
  v_user uuid := auth.uid();
  v_name text;
  v_room public.daberna_rooms%rowtype;
  v_count integer;
begin
  if v_user is null then raise exception 'authentication_required'; end if;
  if not public.is_valid_daberna_card(p_card) then raise exception 'invalid_card'; end if;
  select username into v_name from public.profiles where id = v_user;
  if v_name is null then raise exception 'profile_required'; end if;

  select * into v_room
  from public.daberna_rooms
  where code = upper(trim(p_code))
  for update;
  if not found then raise exception 'room_not_found'; end if;
  if v_room.status <> 'waiting' then raise exception 'room_not_waiting'; end if;

  if exists (
    select 1 from public.daberna_room_members
    where room_id = v_room.id and user_id = v_user
  ) then
    return jsonb_build_object('room_id', v_room.id, 'code', v_room.code, 'already_joined', true);
  end if;

  select count(*) into v_count
  from public.daberna_room_members where room_id = v_room.id;
  if v_count >= 20 then raise exception 'room_full'; end if;

  insert into public.daberna_room_members(room_id, user_id, username, card)
  values (v_room.id, v_user, v_name, p_card);

  return jsonb_build_object('room_id', v_room.id, 'code', v_room.code, 'already_joined', false);
end;
$$;

create or replace function public.start_daberna_room(p_room_id uuid)
returns jsonb
language plpgsql security definer
set search_path = public, auth, pg_temp
as $$
declare
  v_room public.daberna_rooms%rowtype;
  v_count integer;
begin
  if auth.uid() is null then raise exception 'authentication_required'; end if;
  select * into v_room from public.daberna_rooms where id = p_room_id for update;
  if not found then raise exception 'room_not_found'; end if;
  if v_room.host_id <> auth.uid() then raise exception 'host_only'; end if;
  if v_room.status <> 'waiting' then raise exception 'room_not_waiting'; end if;
  select count(*) into v_count from public.daberna_room_members where room_id = p_room_id;
  if v_count < 2 then raise exception 'need_two_players'; end if;

  update public.daberna_rooms
  set status = 'playing', started_at = now(), next_draw_at = now() + interval '7 seconds'
  where id = p_room_id;
  return jsonb_build_object('started', true, 'next_draw_at', now() + interval '7 seconds');
end;
$$;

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
    update public.daberna_rooms set status = 'finished', winner_id = v_winner
    where id = p_room_id and status = 'playing';
  end if;

  return jsonb_build_object('processed', true, 'winner_id', v_winner);
end;
$$;

create or replace function public.draw_daberna_number(p_room_id uuid)
returns jsonb
language plpgsql security definer
set search_path = public, auth, pg_temp
as $$
declare
  v_room public.daberna_rooms%rowtype;
  v_number integer;
begin
  if auth.uid() is null or not public.is_daberna_room_member(p_room_id) then
    raise exception 'room_membership_required';
  end if;

  perform public.process_daberna_auto_marks(p_room_id);

  select * into v_room from public.daberna_rooms where id = p_room_id for update;
  if not found then raise exception 'room_not_found'; end if;
  if v_room.status <> 'playing' then
    return jsonb_build_object('drawn', false, 'status', v_room.status);
  end if;
  if v_room.next_draw_at > now() then
    return jsonb_build_object('drawn', false, 'next_draw_at', v_room.next_draw_at);
  end if;

  select n into v_number
  from generate_series(1,90) as n
  where not exists (
    select 1 from public.daberna_room_calls c
    where c.room_id = p_room_id and c.number = n
  )
  order by random()
  limit 1;

  if v_number is null then
    update public.daberna_rooms set status = 'finished' where id = p_room_id;
    return jsonb_build_object('drawn', false, 'status', 'finished');
  end if;

  insert into public.daberna_room_calls(room_id, number, called_at)
  values (p_room_id, v_number, now());

  update public.daberna_rooms
  set next_draw_at = now() + interval '7 seconds'
  where id = p_room_id;

  return jsonb_build_object('drawn', true, 'number', v_number, 'called_at', now(),
                            'next_draw_at', now() + interval '7 seconds');
end;
$$;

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
    update public.daberna_rooms set status = 'finished', winner_id = v_winner
    where id = p_room_id and status = 'playing';
  end if;

  return jsonb_build_object('marked', true, 'winner_id', v_winner);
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
    'room', jsonb_build_object(
      'id', v_room.id, 'code', v_room.code, 'host_id', v_room.host_id,
      'status', v_room.status, 'max_players', v_room.max_players,
      'next_draw_at', v_room.next_draw_at, 'winner_id', v_room.winner_id
    ),
    'members', v_members, 'calls', v_calls
  );
end;
$$;

revoke all on function public.create_daberna_room(jsonb) from public, anon;
revoke all on function public.join_daberna_room(text,jsonb) from public, anon;
revoke all on function public.start_daberna_room(uuid) from public, anon;
revoke all on function public.draw_daberna_number(uuid) from public, anon;
revoke all on function public.mark_daberna_number(uuid,integer) from public, anon;
revoke all on function public.process_daberna_auto_marks(uuid) from public, anon;
revoke all on function public.get_daberna_room_state(uuid) from public, anon;
grant execute on function public.create_daberna_room(jsonb) to authenticated;
grant execute on function public.join_daberna_room(text,jsonb) to authenticated;
grant execute on function public.start_daberna_room(uuid) to authenticated;
grant execute on function public.draw_daberna_number(uuid) to authenticated;
grant execute on function public.mark_daberna_number(uuid,integer) to authenticated;
grant execute on function public.process_daberna_auto_marks(uuid) to authenticated;
grant execute on function public.get_daberna_room_state(uuid) to authenticated;

create or replace function public.leave_daberna_room(p_room_id uuid)
returns jsonb
language plpgsql security definer
set search_path = public, auth, pg_temp
as $$
declare
  v_room public.daberna_rooms%rowtype;
  v_count integer;
  v_next_host uuid;
begin
  if auth.uid() is null then raise exception 'authentication_required'; end if;
  select * into v_room from public.daberna_rooms where id = p_room_id for update;
  if not found then return jsonb_build_object('left', true); end if;
  if v_room.status <> 'waiting' then raise exception 'cannot_leave_started_room'; end if;
  if not exists (select 1 from public.daberna_room_members where room_id=p_room_id and user_id=auth.uid()) then
    raise exception 'room_membership_required';
  end if;

  select count(*) into v_count from public.daberna_room_members where room_id=p_room_id;
  if v_room.host_id = auth.uid() and v_count > 1 then
    select user_id into v_next_host from public.daberna_room_members
    where room_id=p_room_id and user_id<>auth.uid() order by joined_at limit 1;
    update public.daberna_rooms set host_id=v_next_host where id=p_room_id;
  end if;

  delete from public.daberna_room_members where room_id=p_room_id and user_id=auth.uid();
  if v_room.host_id = auth.uid() and v_count = 1 then
    delete from public.daberna_rooms where id=p_room_id;
  end if;
  return jsonb_build_object('left', true, 'new_host_id', v_next_host);
end;
$$;

revoke all on function public.leave_daberna_room(uuid) from public, anon;
grant execute on function public.leave_daberna_room(uuid) to authenticated;

-- Broadcast a non-sensitive change notification to members listening on the room topic.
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
        'max_players',new.max_players,'next_draw_at',new.next_draw_at,'winner_id',new.winner_id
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

drop trigger if exists daberna_rooms_broadcast on public.daberna_rooms;
create trigger daberna_rooms_broadcast
after insert or update or delete on public.daberna_rooms
for each row execute function public.broadcast_daberna_room_change();

drop trigger if exists daberna_members_broadcast on public.daberna_room_members;
create trigger daberna_members_broadcast
after insert or update or delete on public.daberna_room_members
for each row execute function public.broadcast_daberna_room_change();

drop trigger if exists daberna_calls_broadcast on public.daberna_room_calls;
create trigger daberna_calls_broadcast
after insert or update or delete on public.daberna_room_calls
for each row execute function public.broadcast_daberna_room_change();
