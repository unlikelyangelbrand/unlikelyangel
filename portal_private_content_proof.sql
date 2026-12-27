-- Private story proof. Existing URL-only submissions remain valid; no existing records rewritten.
-- Files must be uploaded through Storage API, never directly into the Storage metadata table.
CREATE SCHEMA IF NOT EXISTS portal_proof_private;
REVOKE ALL ON SCHEMA portal_proof_private FROM PUBLIC,anon,authenticated,service_role;

ALTER TABLE public.ambassador_content ALTER COLUMN content_url DROP NOT NULL;
ALTER TABLE public.ambassador_content
  ADD COLUMN evidence_path text UNIQUE,
  ADD COLUMN evidence_object_id uuid UNIQUE REFERENCES storage.objects(id) ON DELETE RESTRICT,
  ADD CONSTRAINT content_proof_path CHECK(evidence_path IS NULL OR (
    evidence_path ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.(jpg|png|webp)$'
    AND split_part(evidence_path,'/',1)=user_id::text)),
  ADD CONSTRAINT content_link_or_proof CHECK(content_url IS NOT NULL OR (kind='story' AND evidence_path IS NOT NULL)),
  ADD CONSTRAINT content_proof_pair CHECK((evidence_path IS NULL)=(evidence_object_id IS NULL));
-- The pre-existing HTTPS URL CHECK still applies to any non-null content_url.
GRANT SELECT (evidence_path), INSERT (evidence_path) ON public.ambassador_content TO authenticated;
-- evidence_object_id is populated server-side only. No ambassador UPDATE/DELETE permissions are added.

INSERT INTO storage.buckets(id,name,public,file_size_limit,allowed_mime_types)
VALUES('ua-ambassador-proof','ua-ambassador-proof',false,2097152,ARRAY['image/jpeg','image/png','image/webp']);

CREATE FUNCTION portal_proof_private.validate_submission() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
  IF NEW.evidence_path IS NULL THEN
    NEW.evidence_object_id := NULL;
    RETURN NEW;
  END IF;
  IF auth.uid() IS NULL OR auth.uid()<>NEW.user_id OR NOT EXISTS(
    SELECT 1 FROM public.profiles p WHERE p.id=auth.uid() AND p.role='ambassador' AND p.status='approved')
    THEN RAISE EXCEPTION 'An approved ambassador must submit their own screenshot.'; END IF;
  SELECT o.id INTO NEW.evidence_object_id
  FROM storage.objects o
  WHERE o.bucket_id='ua-ambassador-proof' AND o.name=NEW.evidence_path
    AND o.owner_id=NEW.user_id::text AND NOT o.is_delete_marker
    AND o.metadata->>'mimetype' IN ('image/jpeg','image/png','image/webp')
    AND (o.metadata->>'size') ~ '^[0-9]{1,8}$'
    AND (o.metadata->>'size')::bigint BETWEEN 1 AND 2097152;
  IF NEW.evidence_object_id IS NULL THEN RAISE EXCEPTION 'Private screenshot upload must finish before submission.'; END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER content_validate_proof BEFORE INSERT ON public.ambassador_content
FOR EACH ROW EXECUTE FUNCTION portal_proof_private.validate_submission();

-- Bound unsubmitted storage and the daily upload volume. This helper accepts no identity parameter
-- and inspects only the active JWT subject. It is not in an exposed Data API schema.
CREATE FUNCTION portal_proof_private.may_upload() RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$
  SELECT auth.uid() IS NOT NULL
    AND EXISTS(SELECT 1 FROM public.profiles p WHERE p.id=auth.uid() AND p.role='ambassador' AND p.status='approved')
    AND (SELECT count(*) FROM storage.objects o WHERE o.bucket_id='ua-ambassador-proof'
         AND o.owner_id=auth.uid()::text AND o.created_at>=now()-interval '24 hours')<20
    AND (SELECT count(*) FROM storage.objects o WHERE o.bucket_id='ua-ambassador-proof'
         AND o.owner_id=auth.uid()::text
         AND NOT EXISTS(SELECT 1 FROM public.ambassador_content c WHERE c.evidence_path=o.name))<5
$$;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA portal_proof_private FROM PUBLIC,anon,authenticated,service_role;
GRANT USAGE ON SCHEMA portal_proof_private TO authenticated;
GRANT EXECUTE ON FUNCTION portal_proof_private.may_upload() TO authenticated;

-- Disallow signed upload URLs, copies and upserts. Only normal authenticated uploads.
CREATE POLICY proof_owner_upload ON storage.objects FOR INSERT TO authenticated WITH CHECK(
  bucket_id='ua-ambassador-proof'
  AND storage.allow_only_operation('storage.object.upload')
  AND owner_id=(SELECT auth.uid())::text
  AND split_part(name,'/',1)=(SELECT auth.uid())::text
  AND name ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.(jpg|png|webp)$'
  AND (SELECT portal_proof_private.may_upload())
);
-- Only a linked screenshot can be viewed. No anonymous access, no signed URLs, no member
-- access to other users' proof. Existing content RLS independently enforces these same roles.
CREATE POLICY proof_linked_download ON storage.objects FOR SELECT TO authenticated USING(
  bucket_id='ua-ambassador-proof'
  AND storage.allow_only_operation('storage.object.get_authenticated')
  AND EXISTS(SELECT 1 FROM public.ambassador_content c WHERE c.evidence_path=name
    AND ((SELECT public.is_active_administrator()) OR (
      c.user_id=(SELECT auth.uid()) AND EXISTS(SELECT 1 FROM public.profiles p
        WHERE p.id=(SELECT auth.uid()) AND p.role='ambassador' AND p.status='approved'))))
);
-- Owner can list and delete ONLY their own unlinked files for abandoned-upload recovery.
-- Linked object FK independently protects against a concurrent delete after association.
CREATE POLICY proof_orphan_select ON storage.objects FOR SELECT TO authenticated USING(
  bucket_id='ua-ambassador-proof'
  AND owner_id=(SELECT auth.uid())::text AND split_part(name,'/',1)=(SELECT auth.uid())::text
  AND storage.allow_any_operation(ARRAY['storage.object.list','storage.object.list_v2','object.list','storage.object.delete','storage.object.delete_many'])
  AND EXISTS(SELECT 1 FROM public.profiles p WHERE p.id=(SELECT auth.uid()) AND p.role='ambassador' AND p.status='approved')
  AND NOT EXISTS(SELECT 1 FROM public.ambassador_content c WHERE c.evidence_path=name)
);
CREATE POLICY proof_orphan_delete ON storage.objects FOR DELETE TO authenticated USING(
  bucket_id='ua-ambassador-proof'
  AND owner_id=(SELECT auth.uid())::text AND split_part(name,'/',1)=(SELECT auth.uid())::text
  AND storage.allow_any_operation(ARRAY['storage.object.delete','storage.object.delete_many'])
  AND EXISTS(SELECT 1 FROM public.profiles p WHERE p.id=(SELECT auth.uid()) AND p.role='ambassador' AND p.status='approved')
  AND NOT EXISTS(SELECT 1 FROM public.ambassador_content c WHERE c.evidence_path=name)
);
-- No UPDATE policy: submitted screenshots are immutable. No lifecycle job deletes associated evidence.
-- If an abandoned upload cannot be cleaned by its owner, an administrator may use the Storage Dashboard after verifying
-- that the path is unlinked; never delete Storage rows in SQL.
