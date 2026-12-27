-- Daberna Online: harden profile column privileges.
-- RLS controls which rows a player may update; SQL grants control which columns.
-- Remove table-level and column-level privileges before granting safe access.

revoke all privileges on table public.profiles from anon, authenticated;

revoke select (id, username, avatar_url, created_at, games_count, wins_count, wallet_balance),
       insert (id, username, avatar_url, created_at, games_count, wins_count, wallet_balance),
       update (id, username, avatar_url, created_at, games_count, wins_count, wallet_balance),
       references (id, username, avatar_url, created_at, games_count, wins_count, wallet_balance)
  on table public.profiles
  from anon, authenticated;

grant select on table public.profiles to authenticated;

grant update (username, avatar_url)
  on table public.profiles
  to authenticated;
