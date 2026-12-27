-- Daberna Online: permanent sequential public player IDs
-- Existing accounts are numbered by their account creation time, so the first
-- registered player receives 1000001. New accounts receive the next sequence value.

create sequence if not exists public.daberna_player_id_seq
  start with 1000001
  increment by 1
  minvalue 1000001
  no cycle;

alter table public.profiles
  add column if not exists player_id bigint;

-- Backfill profiles for any existing auth users that do not yet have one.
insert into public.profiles (id, username, created_at)
select
  u.id,
  coalesce(
    nullif(trim(u.raw_user_meta_data ->> 'display_name'), ''),
    'بازیکن-' || left(u.id::text, 8)
  ),
  u.created_at
from auth.users u
left join public.profiles p on p.id = u.id
where p.id is null
order by u.created_at, u.id
on conflict (id) do nothing;

-- Assign stable IDs to all existing players in registration order.
with numbered as (
  select id, row_number() over (order by created_at, id) as rn
  from public.profiles
  where player_id is null
)
update public.profiles p
set player_id = 1000000 + numbered.rn
from numbered
where p.id = numbered.id;

create unique index if not exists profiles_player_id_uidx
  on public.profiles (player_id);

alter table public.profiles
  alter column player_id set default nextval('public.daberna_player_id_seq'),
  alter column player_id set not null;

alter sequence public.daberna_player_id_seq
  owned by public.profiles.player_id;

select setval(
  'public.daberna_player_id_seq',
  greatest(coalesce((select max(player_id) from public.profiles), 1000000), 1000000),
  true
);

-- Keep profile creation automatic for every future signup.
create or replace function public.handle_new_daberna_user()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  chosen_username text;
begin
  chosen_username := coalesce(
    nullif(trim(new.raw_user_meta_data ->> 'display_name'), ''),
    'بازیکن-' || left(new.id::text, 8)
  );

  insert into public.profiles (id, username)
  values (new.id, chosen_username)
  on conflict (id) do nothing;

  return new;
end;
$$;
