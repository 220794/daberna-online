-- Wallet balances are read-only in both user and admin interfaces.
-- Credits are issued only by approved top-ups and server-controlled game settlement.
REVOKE ALL ON FUNCTION public.daberna_admin_wallet_adjust(bigint,numeric,text)
FROM PUBLIC, anon, authenticated;
