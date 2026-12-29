-- Private receipt storage for wallet top-up requests.
INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES (
  'daberna-topup-receipts',
  'daberna-topup-receipts',
  false,
  5242880,
  ARRAY['image/jpeg','image/png','application/pdf']
)
ON CONFLICT (id) DO UPDATE
SET public=false,
    file_size_limit=5242880,
    allowed_mime_types=EXCLUDED.allowed_mime_types;

DROP POLICY IF EXISTS daberna_topup_receipts_insert_own ON storage.objects;
CREATE POLICY daberna_topup_receipts_insert_own
ON storage.objects FOR INSERT TO authenticated
WITH CHECK (
  bucket_id='daberna-topup-receipts'
  AND (storage.foldername(name))[1]=auth.uid()::text
);

DROP POLICY IF EXISTS daberna_topup_receipts_read_own_or_owner ON storage.objects;
CREATE POLICY daberna_topup_receipts_read_own_or_owner
ON storage.objects FOR SELECT TO authenticated
USING (
  bucket_id='daberna-topup-receipts'
  AND (
    (storage.foldername(name))[1]=auth.uid()::text
    OR EXISTS (
      SELECT 1 FROM public.profiles p
      WHERE p.id=auth.uid() AND p.player_id=1000001
    )
  )
);
