-- Private gallery metadata and authenticated Storage access. Product images are uploaded separately, never committed to GitHub.

CREATE SCHEMA IF NOT EXISTS portal_gallery_private;
REVOKE ALL ON SCHEMA portal_gallery_private FROM PUBLIC,anon,authenticated,service_role;
CREATE TABLE public.ambassador_preview_items(
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 title text NOT NULL CHECK(char_length(btrim(title)) BETWEEN 1 AND 100),
 description text NOT NULL DEFAULT '' CHECK(char_length(description)<=800),
 regular_cents integer CHECK(regular_cents BETWEEN 1 AND 10000000),
 exclusive_cents integer CHECK(exclusive_cents BETWEEN 1 AND 10000000),
 release_on date,
 status text NOT NULL DEFAULT 'draft' CHECK(status IN('draft','published','archived')),
 created_at timestamptz NOT NULL DEFAULT now(),
 updated_at timestamptz NOT NULL DEFAULT now(),
 CHECK(regular_cents IS NULL OR exclusive_cents IS NULL OR exclusive_cents<=regular_cents)
);
CREATE TABLE public.ambassador_preview_images(
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 item_id uuid NOT NULL REFERENCES public.ambassador_preview_items(id) ON DELETE RESTRICT,
 storage_path text NOT NULL UNIQUE CHECK(storage_path ~ '^[0-9a-f-]{36}/[0-9a-f-]{36}\.(jpg|png|webp)$' AND split_part(storage_path,'/',1)=item_id::text),
 alt_text text NOT NULL DEFAULT '' CHECK(char_length(alt_text)<=100),
 visible boolean NOT NULL DEFAULT true,
 created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX ambassador_preview_images_item_idx ON public.ambassador_preview_images(item_id,visible,created_at);
ALTER TABLE public.ambassador_preview_items ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.ambassador_preview_images ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.ambassador_preview_items,public.ambassador_preview_images FROM PUBLIC,anon,authenticated;
GRANT SELECT, INSERT (title,description,regular_cents,exclusive_cents,release_on,status), UPDATE (title,description,regular_cents,exclusive_cents,release_on,status) ON public.ambassador_preview_items TO authenticated;
GRANT SELECT, INSERT (item_id,storage_path,alt_text,visible), UPDATE (alt_text,visible) ON public.ambassador_preview_images TO authenticated;
CREATE POLICY preview_item_admin_read ON public.ambassador_preview_items FOR SELECT TO authenticated USING ((SELECT public.is_active_administrator()));
CREATE POLICY preview_item_member_read ON public.ambassador_preview_items FOR SELECT TO authenticated USING(status='published' AND EXISTS(SELECT 1 FROM public.profiles p WHERE p.id=(SELECT auth.uid()) AND p.role='ambassador' AND p.status='approved'));
CREATE POLICY preview_item_admin_insert ON public.ambassador_preview_items FOR INSERT TO authenticated WITH CHECK((SELECT public.is_active_administrator()) AND status='draft');
CREATE POLICY preview_item_admin_update ON public.ambassador_preview_items FOR UPDATE TO authenticated USING((SELECT public.is_active_administrator())) WITH CHECK((SELECT public.is_active_administrator()));
CREATE POLICY preview_image_admin_read ON public.ambassador_preview_images FOR SELECT TO authenticated USING((SELECT public.is_active_administrator()));
CREATE POLICY preview_image_member_read ON public.ambassador_preview_images FOR SELECT TO authenticated USING(visible AND EXISTS(SELECT 1 FROM public.ambassador_preview_items p WHERE p.id=item_id AND p.status='published') AND EXISTS(SELECT 1 FROM public.profiles p WHERE p.id=(SELECT auth.uid()) AND p.role='ambassador' AND p.status='approved'));
CREATE POLICY preview_image_admin_insert ON public.ambassador_preview_images FOR INSERT TO authenticated WITH CHECK((SELECT public.is_active_administrator()) AND EXISTS(SELECT 1 FROM public.ambassador_preview_items p WHERE p.id=item_id AND p.status<>'archived'));
CREATE POLICY preview_image_admin_update ON public.ambassador_preview_images FOR UPDATE TO authenticated USING((SELECT public.is_active_administrator())) WITH CHECK((SELECT public.is_active_administrator()));
INSERT INTO storage.buckets(id,name,public,file_size_limit,allowed_mime_types)
 VALUES('ua-ambassador-previews','ua-ambassador-previews',false,2097152,ARRAY['image/jpeg','image/png','image/webp']);
CREATE POLICY preview_storage_admin_read ON storage.objects FOR SELECT TO authenticated USING(bucket_id='ua-ambassador-previews' AND (SELECT public.is_active_administrator()));
CREATE POLICY preview_storage_member_download ON storage.objects FOR SELECT TO authenticated USING(
 bucket_id='ua-ambassador-previews'
 AND storage.allow_any_operation(ARRAY['storage.object.get_authenticated','storage.object.get_authenticated_info'])
 AND EXISTS(SELECT 1 FROM public.profiles p WHERE p.id=(SELECT auth.uid()) AND p.role='ambassador' AND p.status='approved')
 AND EXISTS(SELECT 1 FROM public.ambassador_preview_images i JOIN public.ambassador_preview_items p ON p.id=i.item_id WHERE i.storage_path=name AND i.visible AND p.status='published'));
CREATE POLICY preview_storage_admin_upload ON storage.objects FOR INSERT TO authenticated WITH CHECK(
 bucket_id='ua-ambassador-previews' AND (SELECT public.is_active_administrator())
 AND name ~ '^[0-9a-f-]{36}/[0-9a-f-]{36}\.(jpg|png|webp)$'
 AND EXISTS(SELECT 1 FROM public.ambassador_preview_items p WHERE p.id::text=split_part(name,'/',1) AND p.status<>'archived'));
CREATE POLICY preview_storage_remove_failed_upload ON storage.objects FOR DELETE TO authenticated USING(
 bucket_id='ua-ambassador-previews' AND (SELECT public.is_active_administrator())
 AND NOT EXISTS(SELECT 1 FROM public.ambassador_preview_images i WHERE i.storage_path=name));
CREATE FUNCTION portal_gallery_private.validate_item() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 IF NEW.status='published' AND NOT EXISTS(SELECT 1 FROM public.ambassador_preview_images i JOIN storage.objects o ON o.bucket_id='ua-ambassador-previews' AND o.name=i.storage_path WHERE i.item_id=NEW.id AND i.visible) THEN RAISE EXCEPTION 'Add at least one visible photo before publishing.'; END IF;
 NEW.updated_at=now();
 RETURN NEW;
END $$;
CREATE TRIGGER preview_item_validate BEFORE INSERT OR UPDATE ON public.ambassador_preview_items FOR EACH ROW EXECUTE FUNCTION portal_gallery_private.validate_item();
CREATE FUNCTION portal_gallery_private.validate_image() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE item_status text;
BEGIN
 SELECT status INTO item_status FROM public.ambassador_preview_items WHERE id=NEW.item_id FOR UPDATE;
 IF TG_OP='INSERT' THEN
  IF item_status='archived' THEN RAISE EXCEPTION 'Restore the item as a draft before adding photos.'; END IF;
  IF NOT EXISTS(SELECT 1 FROM storage.objects o WHERE o.bucket_id='ua-ambassador-previews' AND o.name=NEW.storage_path) THEN RAISE EXCEPTION 'Photo upload must finish first.'; END IF;
 END IF;
 IF TG_OP='UPDATE' AND item_status='published' AND OLD.visible AND NOT NEW.visible AND NOT EXISTS(SELECT 1 FROM public.ambassador_preview_images i WHERE i.item_id=NEW.item_id AND i.id<>NEW.id AND i.visible) THEN RAISE EXCEPTION 'Hide the product before hiding its last photo.'; END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER preview_image_validate BEFORE INSERT OR UPDATE ON public.ambassador_preview_images FOR EACH ROW EXECUTE FUNCTION portal_gallery_private.validate_image();
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA portal_gallery_private FROM PUBLIC,anon,authenticated,service_role;