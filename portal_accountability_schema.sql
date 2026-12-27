-- Manual accountability records. No automated strikes, sanctions, emails, or account-status changes.
-- A first written warning, final written warning/review, and third-strike review are explicit administrator actions.
-- All reasons are ambassador-facing: do not add confidential third-party information.

CREATE TABLE public.ambassador_strikes (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  strike_number smallint NOT NULL CHECK (strike_number BETWEEN 1 AND 3),
  reason text NOT NULL CHECK (char_length(btrim(reason)) BETWEEN 10 AND 1000),
  created_at timestamptz NOT NULL DEFAULT now(),
  issued_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL DEFAULT auth.uid(),
  voided_at timestamptz,
  void_reason text CHECK (void_reason IS NULL OR char_length(btrim(void_reason)) BETWEEN 5 AND 500),
  voided_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  CHECK ((voided_at IS NULL) = (void_reason IS NULL))
);
CREATE UNIQUE INDEX ambassador_strikes_one_active_stage ON public.ambassador_strikes(user_id,strike_number) WHERE voided_at IS NULL;
CREATE INDEX ambassador_strikes_member_history ON public.ambassador_strikes(user_id,created_at DESC);
ALTER TABLE public.ambassador_strikes ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.ambassador_strikes FROM PUBLIC,anon,authenticated;
GRANT SELECT (id,user_id,strike_number,reason,created_at,voided_at,void_reason),
      INSERT (user_id,strike_number,reason), UPDATE (void_reason)
      ON public.ambassador_strikes TO authenticated;
CREATE POLICY strikes_read ON public.ambassador_strikes FOR SELECT TO authenticated
 USING (
   (SELECT public.is_active_administrator())
   OR (user_id=(SELECT auth.uid()) AND EXISTS (
      SELECT 1 FROM public.profiles p WHERE p.id=(SELECT auth.uid()) AND p.role='ambassador' AND p.status='approved'
   ))
 );
CREATE POLICY strikes_admin_insert ON public.ambassador_strikes FOR INSERT TO authenticated
 WITH CHECK (
  (SELECT public.is_active_administrator())
  AND EXISTS (SELECT 1 FROM public.profiles p WHERE p.id=user_id AND p.role='ambassador' AND p.status='approved')
  AND voided_at IS NULL
 );
CREATE POLICY strikes_admin_void ON public.ambassador_strikes FOR UPDATE TO authenticated
 USING ((SELECT public.is_active_administrator()) AND voided_at IS NULL)
 WITH CHECK ((SELECT public.is_active_administrator()) AND voided_at IS NOT NULL);

-- Trigger is SECURITY INVOKER; all operations remain behind the actor's RLS.
-- The transaction lock prevents simultaneous administrator actions from skipping or doubling stages.
CREATE FUNCTION public.guard_ambassador_strike() RETURNS trigger
LANGUAGE plpgsql SECURITY INVOKER SET search_path TO '' AS $fn$
DECLARE latest smallint;
BEGIN
  IF NOT public.is_active_administrator() THEN RAISE EXCEPTION 'Administrator authorization required'; END IF;
  -- Do not create prelaunch discipline records. No changes to testing exclusions.
  IF TG_OP='INSERT' AND (now() AT TIME ZONE 'America/Los_Angeles')::date < date '2027-01-01' THEN
    RAISE EXCEPTION 'Formal warnings open January 1, 2027';
  END IF;
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(NEW.user_id::text,42));
  SELECT COALESCE(max(s.strike_number),0) INTO latest FROM public.ambassador_strikes s
    WHERE s.user_id=NEW.user_id AND s.voided_at IS NULL;
  IF TG_OP='INSERT' THEN
    IF latest>=3 OR NEW.strike_number<>latest+1 THEN
      RAISE EXCEPTION 'Refresh to record the next strike in sequence';
    END IF;
    NEW.reason:=btrim(NEW.reason);
    NEW.issued_by:=auth.uid();
    NEW.created_at:=now();
    RETURN NEW;
  END IF;
  IF OLD.voided_at IS NOT NULL OR OLD.strike_number<>latest OR NEW.void_reason IS NULL OR char_length(btrim(NEW.void_reason))<5 THEN
    RAISE EXCEPTION 'Only the latest active record can be voided; a correction reason is required';
  END IF;
  NEW.void_reason:=btrim(NEW.void_reason);
  NEW.voided_at:=now();
  NEW.voided_by:=auth.uid();
  RETURN NEW;
END
$fn$;
REVOKE ALL ON FUNCTION public.guard_ambassador_strike() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER guard_ambassador_strike BEFORE INSERT OR UPDATE ON public.ambassador_strikes
FOR EACH ROW EXECUTE FUNCTION public.guard_ambassador_strike();
