-- Daberna Online: player profiles
create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  username text not null unique check (char_length(username) between 2 and 24),
  avatar_url text,
  created_at timestamptz not null default now(),
  games_count integer not null default 0 check (games_count >= 0),
  wins_count integer not null default 0 check (wins_count >= 0 and wins_count <= games_count),
  wallet_balance numeric(12,2) not null default 0 check (wallet_balance >= 0)
);

create index if not exists profiles_username_idx on public.profiles (username);

alter table public.profiles enable row level security;

revoke all on public.profiles from anon, authenticated;
grant select on public.profiles to authenticated;
grant update (username, avatar_url) on public.profiles to authenticated;

drop policy if exists "Authenticated users can view player profiles" on public.profiles;
create policy "Authenticated users can view player profiles"
  on public.profiles for select
  to authenticated
  using (true);

drop policy if exists "Players can update their own profile" on public.profiles;
create policy "Players can update their own profile"
  on public.profiles for update
  to authenticated
  using (auth.uid() = id)
  with check (auth.uid() = id);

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

drop trigger if exists on_auth_user_created_daberna on auth.users;
create trigger on_auth_user_created_daberna
  after insert on auth.users
  for each row execute function public.handle_new_daberna_user();
