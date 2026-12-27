-- Private, non-binding purchase requests. No payments or checkout are processed by the portal.
ALTER TABLE public.ambassador_preview_items ADD COLUMN requests_open boolean NOT NULL DEFAULT false,
 ADD CONSTRAINT preview_requests_require_price CHECK(NOT requests_open OR exclusive_cents IS NOT NULL);
GRANT SELECT(requests_open), INSERT(requests_open), UPDATE(requests_open) ON public.ambassador_preview_items TO authenticated;
CREATE SCHEMA IF NOT EXISTS portal_purchase_private;
REVOKE ALL ON SCHEMA portal_purchase_private FROM PUBLIC,anon,authenticated,service_role;
CREATE TABLE public.ambassador_preview_purchases(
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
 item_id uuid NOT NULL REFERENCES public.ambassador_preview_items(id) ON DELETE RESTRICT,
 item_title text NOT NULL CHECK(char_length(btrim(item_title)) BETWEEN 1 AND 100),
 unit_cents integer NOT NULL CHECK(unit_cents BETWEEN 1 AND 10000000),
 size_label text NOT NULL CHECK(char_length(btrim(size_label)) BETWEEN 1 AND 60),
 color_label text NOT NULL CHECK(char_length(btrim(color_label)) BETWEEN 1 AND 60),
 quantity smallint NOT NULL CHECK(quantity BETWEEN 1 AND 10),
 status text NOT NULL DEFAULT 'pending' CHECK(status IN ('pending','approved','declined','cancelled','paid','fulfilled')),
 payment_url text CHECK(payment_url IS NULL OR (char_length(payment_url)<=1000 AND payment_url ~ '^https://[^[:space:]/?#@]+([/?#][^[:space:]]*)?$')),
 admin_note text NOT NULL DEFAULT '' CHECK(char_length(admin_note)<=500),
 created_at timestamptz NOT NULL DEFAULT now(), updated_at timestamptz NOT NULL DEFAULT now(),
 CHECK(status<>'approved' OR payment_url IS NOT NULL)
);
CREATE INDEX preview_purchases_member_idx ON public.ambassador_preview_purchases(user_id,created_at DESC);
CREATE INDEX preview_purchases_status_idx ON public.ambassador_preview_purchases(status,created_at);
CREATE UNIQUE INDEX preview_purchases_active_variant_idx ON public.ambassador_preview_purchases(user_id,item_id,lower(btrim(size_label)),lower(btrim(color_label))) WHERE status IN ('pending','approved');
ALTER TABLE public.ambassador_preview_purchases ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.ambassador_preview_purchases FROM PUBLIC,anon,authenticated;
GRANT SELECT ON public.ambassador_preview_purchases TO authenticated;
GRANT INSERT(id,user_id,item_id,unit_cents,size_label,color_label,quantity),UPDATE(status,payment_url,admin_note) ON public.ambassador_preview_purchases TO authenticated;
CREATE POLICY purchase_member_or_admin_read ON public.ambassador_preview_purchases FOR SELECT TO authenticated USING(
 (SELECT public.is_active_administrator()) OR
 (user_id=(SELECT auth.uid()) AND EXISTS(SELECT 1 FROM public.profiles p WHERE p.id=(SELECT auth.uid()) AND p.role='ambassador' AND p.status='approved')));
CREATE POLICY purchase_member_insert ON public.ambassador_preview_purchases FOR INSERT TO authenticated WITH CHECK(
 user_id=(SELECT auth.uid()) AND status='pending' AND payment_url IS NULL
 AND EXISTS(SELECT 1 FROM public.profiles p WHERE p.id=(SELECT auth.uid()) AND p.role='ambassador' AND p.status='approved'));
CREATE POLICY purchase_admin_update ON public.ambassador_preview_purchases FOR UPDATE TO authenticated USING((SELECT public.is_active_administrator())) WITH CHECK((SELECT public.is_active_administrator()));
CREATE POLICY purchase_member_cancel ON public.ambassador_preview_purchases FOR UPDATE TO authenticated USING(
 user_id=(SELECT auth.uid()) AND status='pending' AND EXISTS(SELECT 1 FROM public.profiles p WHERE p.id=(SELECT auth.uid()) AND p.role='ambassador' AND p.status='approved')) WITH CHECK(user_id=(SELECT auth.uid()) AND status='cancelled');
CREATE FUNCTION portal_purchase_private.guard_purchase() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $fn$
DECLARE item public.ambassador_preview_items%ROWTYPE; is_admin boolean; valid_member boolean;
BEGIN
 IF auth.uid() IS NULL THEN RAISE EXCEPTION 'Sign in first'; END IF;
 SELECT EXISTS(SELECT 1 FROM public.profiles p WHERE p.id=auth.uid() AND p.role='ambassador' AND p.status='approved') INTO valid_member;
 SELECT EXISTS(SELECT 1 FROM public.profiles p WHERE p.id=auth.uid() AND p.role='administrator' AND p.status='approved') INTO is_admin;
 IF TG_OP='INSERT' THEN
  IF NOT valid_member OR NEW.user_id<>auth.uid() THEN RAISE EXCEPTION 'Approved ambassador required'; END IF;
  IF (now() AT TIME ZONE 'America/Los_Angeles')::date<date '2027-01-01'
    AND NOT EXISTS(SELECT 1 FROM portal_reminders_private.test_accounts t WHERE t.user_id=auth.uid() AND t.excluded) THEN RAISE EXCEPTION 'Purchase requests open January 1'; END IF;
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(NEW.user_id::text,918));
  IF (SELECT count(*) FROM public.ambassador_preview_purchases p WHERE p.user_id=NEW.user_id AND p.created_at>=now()-interval '24 hours')>=10 THEN RAISE EXCEPTION 'Daily request limit reached'; END IF;
  SELECT * INTO item FROM public.ambassador_preview_items WHERE id=NEW.item_id AND status='published' AND requests_open AND exclusive_cents IS NOT NULL FOR SHARE;
  IF NOT FOUND THEN RAISE EXCEPTION 'This exclusive item is not currently accepting purchase requests'; END IF;
  IF NEW.unit_cents IS DISTINCT FROM item.exclusive_cents THEN RAISE EXCEPTION 'Exclusive price changed; refresh and review the new price'; END IF;
  NEW.item_title:=item.title; NEW.unit_cents:=item.exclusive_cents; NEW.status:='pending'; NEW.payment_url:=NULL; NEW.admin_note:='';
  NEW.size_label:=btrim(NEW.size_label); NEW.color_label:=btrim(NEW.color_label);
  NEW.created_at:=now(); NEW.updated_at:=now();
  RETURN NEW;
 END IF;
 -- Immutable request snapshot. Only status and payment instructions can change.
 IF NEW.id<>OLD.id OR NEW.user_id<>OLD.user_id OR NEW.item_id<>OLD.item_id OR NEW.unit_cents<>OLD.unit_cents OR NEW.item_title<>OLD.item_title
 OR NEW.size_label<>OLD.size_label OR NEW.color_label<>OLD.color_label OR NEW.quantity<>OLD.quantity OR NEW.created_at<>OLD.created_at THEN RAISE EXCEPTION 'Request details cannot be rewritten'; END IF;
 IF NOT is_admin THEN
   IF NOT valid_member OR OLD.user_id<>auth.uid() OR OLD.status<>'pending' OR NEW.status<>'cancelled' OR NEW.payment_url IS DISTINCT FROM OLD.payment_url OR NEW.admin_note IS DISTINCT FROM OLD.admin_note THEN RAISE EXCEPTION 'Only a pending request can be cancelled'; END IF;
 ELSE
  IF NOT ((OLD.status='pending' AND NEW.status IN ('approved','declined','cancelled')) OR
          (OLD.status='approved' AND NEW.status IN ('approved','paid','cancelled')) OR
          (OLD.status='paid' AND NEW.status='fulfilled')) THEN RAISE EXCEPTION 'Invalid purchase status transition'; END IF;
  IF NEW.status='approved' AND NOT EXISTS(SELECT 1 FROM public.profiles p WHERE p.id=NEW.user_id AND p.role='ambassador' AND p.status='approved') THEN RAISE EXCEPTION 'Ambassador is not currently approved'; END IF;
 END IF;
 IF NEW.status='approved' AND NEW.payment_url IS NULL THEN RAISE EXCEPTION 'Add an HTTPS payment link before approving'; END IF;
 IF NEW.status<>'approved' THEN NEW.payment_url:=NULL; END IF;
 NEW.updated_at:=now(); RETURN NEW;
END $fn$;
REVOKE ALL ON FUNCTION portal_purchase_private.guard_purchase() FROM PUBLIC,anon,authenticated,service_role;
CREATE TRIGGER preview_purchase_guard BEFORE INSERT OR UPDATE ON public.ambassador_preview_purchases FOR EACH ROW EXECUTE FUNCTION portal_purchase_private.guard_purchase();
