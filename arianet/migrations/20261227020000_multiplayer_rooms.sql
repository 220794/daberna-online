-- Daberna Online: multiplayer rooms (MVP, no payments or wallet operations).
-- All game mutations are performed by authenticated SECURITY DEFINER RPCs.
-- Clients cannot read or write room tables directly.

create table if not exists public.daberna_rooms (
  id uuid primary key default gen_random_uuid(),
  code text not null unique check (code ~ '^[0-9]{6}$'),
  host_user_id uuid not null references auth.users(id) on delete cascade,
  status text not null default 'waiting' check (status in ('waiting','playing','finished')),
  called_numbers integer[] not null default '{}',
  winner_user_id uuid references auth.users(id),
  winner_user_ids uuid[] not null default '{}',
  created_at timestamptz not null default now(),
  started_at timestamptz,
  updated_at timestamptz not null default now(),
  check (cardinality(called_numbers) <= 90)
);

create table if not exists public.daberna_room_players (
  id uuid primary key default gen_random_uuid(),
  room_id uuid not null references public.daberna_rooms(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  username text not null,
  cards jsonb not null,
  joined_at timestamptz not null default now(),
  unique (room_id, user_id)
);

create index if not exists daberna_room_players_room_idx
  on public.daberna_room_players(room_id, joined_at);

alter table public.daberna_rooms enable row level security;
alter table public.daberna_room_players enable row level security;
revoke all on public.daberna_rooms from anon, authenticated;
revoke all on public.daberna_room_players from anon, authenticated;

create or replace function public._daberna_validate_cards(p_cards jsonb)
returns boolean
language plpgsql
immutable
set search_path = ''
as $$
declare
  v_card jsonb;
  v_row jsonb;
  v_cell jsonb;
  v_col integer;
  v_row_count integer;
  v_card_numbers integer[];
  v_number integer;
  v_distinct_count integer;
  v_text text;
begin
  if p_cards is null then return false; end if;
  if jsonb_typeof(p_cards) <> 'array' then return false; end if;
  if jsonb_array_length(p_cards) < 1 or jsonb_array_length(p_cards) > 3 then
    return false;
  end if;

  for v_card in select value from jsonb_array_elements(p_cards)
  loop
    if jsonb_typeof(v_card) <> 'array' then return false; end if;
    if jsonb_array_length(v_card) <> 3 then return false; end if;
    v_card_numbers := array[]::integer[];

    for v_row in select value from jsonb_array_elements(v_card)
    loop
      if jsonb_typeof(v_row) <> 'array' then return false; end if;
      if jsonb_array_length(v_row) <> 9 then return false; end if;
      v_row_count := 0;

      for v_col in 1..9
      loop
        v_cell := v_row -> (v_col - 1);
        if v_cell is null or jsonb_typeof(v_cell) = 'null' then
          continue;
        end if;
        if jsonb_typeof(v_cell) <> 'number' then
          return false;
        end if;
        v_text := v_cell #>> '{}';
        if v_text !~ '^[0-9]{1,2}$' then
          return false;
        end if;
        v_number := v_text::integer;
        if v_number < case when v_col = 1 then 1 else (v_col - 1) * 10 end
           or v_number > case when v_col = 1 then 9 when v_col = 9 then 90 else v_col * 10 - 1 end then
          return false;
        end if;
        v_row_count := v_row_count + 1;
        v_card_numbers := array_append(v_card_numbers, v_number);
      end loop;

      if v_row_count <> 5 then
        return false;
      end if;
    end loop;

    select count(distinct value) into v_distinct_count from unnest(v_card_numbers) as numbers(value);
    if cardinality(v_card_numbers) <> 15 or v_distinct_count <> 15 then
      return false;
    end if;
  end loop;

  return true;
end;
$$;

create or replace function public._daberna_room_state(p_room_id uuid)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select jsonb_build_object(
    'id', r.id,
    'code', r.code,
    'host_user_id', r.host_user_id,
    'status', r.status,
    'called_numbers', to_jsonb(r.called_numbers),
    'winner_user_id', r.winner_user_id,
    'winner_user_ids', to_jsonb(r.winner_user_ids),
    'started_at', r.started_at,
    'players', coalesce((
      select jsonb_agg(jsonb_build_object(
        'user_id', rp.user_id,
        'username', rp.username,
        'card_count', jsonb_array_length(rp.cards),
        'cards', case when rp.user_id = auth.uid() then rp.cards else null end,
        'joined_at', rp.joined_at
      ) order by rp.joined_at)
      from public.daberna_room_players rp
      where rp.room_id = r.id
    ), '[]'::jsonb)
  )
  from public.daberna_rooms r
  where r.id = p_room_id;
$$;

create or replace function public.create_daberna_room(p_cards jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user_id uuid := auth.uid();
  v_username text;
  v_room_id uuid;
  v_code text;
begin
  if v_user_id is null then raise exception 'برای ساخت اتاق ابتدا وارد حساب شو.'; end if;
  if not public._daberna_validate_cards(p_cards) then raise exception 'کارت بازی معتبر نیست.'; end if;

  select p.username into v_username from public.profiles p where p.id = v_user_id;
  if v_username is null then v_username := 'بازیکن-' || left(v_user_id::text, 8); end if;

  loop
    v_code := lpad(floor(random() * 1000000)::integer::text, 6, '0');
    exit when not exists (select 1 from public.daberna_rooms r where r.code = v_code);
  end loop;

  insert into public.daberna_rooms(code, host_user_id)
  values (v_code, v_user_id)
  returning id into v_room_id;

  insert into public.daberna_room_players(room_id, user_id, username, cards)
  values (v_room_id, v_user_id, v_username, p_cards);

  return public._daberna_room_state(v_room_id);
end;
$$;

create or replace function public.join_daberna_room(p_code text, p_cards jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user_id uuid := auth.uid();
  v_username text;
  v_room public.daberna_rooms%rowtype;
  v_count integer;
begin
  if v_user_id is null then raise exception 'برای پیوستن به اتاق ابتدا وارد حساب شو.'; end if;
  if not public._daberna_validate_cards(p_cards) then raise exception 'کارت بازی معتبر نیست.'; end if;

  select * into v_room
  from public.daberna_rooms r
  where r.code = upper(trim(p_code))
  for update;
  if not found then raise exception 'اتاقی با این کد پیدا نشد.'; end if;
  if v_room.status <> 'waiting' then raise exception 'این مسابقه شروع شده یا پایان یافته است.'; end if;

  if exists (
    select 1 from public.daberna_room_players rp
    where rp.room_id = v_room.id and rp.user_id = v_user_id
  ) then
    return public._daberna_room_state(v_room.id);
  end if;

  select count(*) into v_count from public.daberna_room_players rp where rp.room_id = v_room.id;
  if v_count >= 10 then raise exception 'ظرفیت این اتاق تکمیل شده است.'; end if;

  select p.username into v_username from public.profiles p where p.id = v_user_id;
  if v_username is null then v_username := 'بازیکن-' || left(v_user_id::text, 8); end if;

  insert into public.daberna_room_players(room_id, user_id, username, cards)
  values (v_room.id, v_user_id, v_username, p_cards);

  return public._daberna_room_state(v_room.id);
end;
$$;

create or replace function public.get_daberna_room(p_code text)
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
  select * into v_room from public.daberna_rooms r where r.code = upper(trim(p_code));
  if not found then raise exception 'اتاق پیدا نشد.'; end if;
  if not exists (
    select 1 from public.daberna_room_players rp
    where rp.room_id = v_room.id and rp.user_id = v_user_id
  ) then raise exception 'شما عضو این اتاق نیستی.'; end if;
  return public._daberna_room_state(v_room.id);
end;
$$;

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
begin
  if v_user_id is null then raise exception 'ابتدا وارد حساب شو.'; end if;
  select * into v_room from public.daberna_rooms r where r.code = upper(trim(p_code)) for update;
  if not found then raise exception 'اتاق پیدا نشد.'; end if;
  if v_room.host_user_id <> v_user_id then raise exception 'فقط سازنده اتاق می‌تواند بازی را شروع کند.'; end if;
  if v_room.status <> 'waiting' then raise exception 'این اتاق در وضعیت انتظار نیست.'; end if;
  select count(*) into v_count from public.daberna_room_players rp where rp.room_id = v_room.id;
  if v_count < 2 then raise exception 'برای شروع، حداقل دو بازیکن لازم است.'; end if;
  update public.daberna_rooms set status = 'playing', started_at = now(), updated_at = now()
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
  select * into v_room from public.daberna_rooms r where r.code = upper(trim(p_code)) for update;
  if not found then raise exception 'اتاق پیدا نشد.'; end if;
  if v_room.host_user_id <> v_user_id then raise exception 'فقط میزبان قرعه‌کشی را انجام می‌دهد.'; end if;
  if v_room.status <> 'playing' then raise exception 'مسابقه در حال اجرا نیست.'; end if;

  select n into v_number
  from generate_series(1, 90) as n
  where not (n = any(v_room.called_numbers))
  order by random()
  limit 1;

  if v_number is null then
    update public.daberna_rooms set status = 'finished', updated_at = now() where id = v_room.id;
    return public._daberna_room_state(v_room.id);
  end if;

  v_called := array_append(v_room.called_numbers, v_number);

  select coalesce(array_agg(rp.user_id order by rp.joined_at), '{}'::uuid[]) into v_winners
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
      updated_at = now()
  where id = v_room.id;

  return public._daberna_room_state(v_room.id);
end;
$$;

revoke all on function public._daberna_validate_cards(jsonb) from public, anon, authenticated;
revoke all on function public._daberna_room_state(uuid) from public, anon, authenticated;
revoke all on function public.create_daberna_room(jsonb) from public, anon, authenticated;
revoke all on function public.join_daberna_room(text, jsonb) from public, anon, authenticated;
revoke all on function public.get_daberna_room(text) from public, anon, authenticated;
revoke all on function public.start_daberna_room(text) from public, anon, authenticated;
revoke all on function public.draw_daberna_number(text) from public, anon, authenticated;

grant execute on function public.create_daberna_room(jsonb) to authenticated;
grant execute on function public.join_daberna_room(text, jsonb) to authenticated;
grant execute on function public.get_daberna_room(text) to authenticated;
grant execute on function public.start_daberna_room(text) to authenticated;
grant execute on function public.draw_daberna_number(text) to authenticated;


create or replace function public.leave_daberna_room(p_code text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user_id uuid := auth.uid();
  v_room public.daberna_rooms%rowtype;
  v_next_host uuid;
begin
  if v_user_id is null then raise exception 'ابتدا وارد حساب شو.'; end if;
  select * into v_room
  from public.daberna_rooms r
  where r.code = upper(trim(p_code))
  for update;
  if not found then return jsonb_build_object('left', true, 'room_deleted', true); end if;

  delete from public.daberna_room_players
  where room_id = v_room.id and user_id = v_user_id;
  if not found then raise exception 'شما عضو این اتاق نیستی.'; end if;

  select rp.user_id into v_next_host
  from public.daberna_room_players rp
  where rp.room_id = v_room.id
  order by rp.joined_at
  limit 1;

  if v_next_host is null then
    delete from public.daberna_rooms where id = v_room.id;
    return jsonb_build_object('left', true, 'room_deleted', true);
  end if;

  update public.daberna_rooms
  set host_user_id = case when host_user_id = v_user_id then v_next_host else host_user_id end,
      winner_user_id = case when winner_user_id = v_user_id then null else winner_user_id end,
      winner_user_ids = array_remove(winner_user_ids, v_user_id),
      updated_at = now()
  where id = v_room.id;

  return jsonb_build_object('left', true, 'room_deleted', false);
end;
$$;

revoke all on function public.leave_daberna_room(text) from public, anon, authenticated;
grant execute on function public.leave_daberna_room(text) to authenticated;
