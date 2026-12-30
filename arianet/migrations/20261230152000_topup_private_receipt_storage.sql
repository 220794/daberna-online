-- Private receipt storage policies. The bucket itself is managed declaratively in config.toml.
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
