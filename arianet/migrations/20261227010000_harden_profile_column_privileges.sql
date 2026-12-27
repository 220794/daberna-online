-- Daberna Online: harden profile column privileges.
-- RLS controls which rows a player may update; SQL grants control which columns.
-- Remove both table-level and column-level privileges, then grant only the
-- public profile read access and the two safe self-editable fields.

revoke all privileges on table public.profiles from anon, authenticated;

revoke all privileges (id, username, avatar_url, created_at, games_count, wins_count, wallet_balance)
  on table public.profiles
  from anon, authenticated;

grant select on table public.profiles to authenticated;

grant update (username, avatar_url)
  on table public.profiles
  to authenticated;
