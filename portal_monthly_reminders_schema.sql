-- Reminder migrations: create after the application-first schema; provision the scoped Resend key using Vault as ua_monthly_reminder_resend, and privately mark all test accounts before scheduling. No secret or private address belongs here.
CREATE EXTENSION IF NOT EXISTS pg_cron;
CREATE EXTENSION IF NOT EXISTS http WITH SCHEMA extensions;
GRANT SELECT (id, role, status) ON TABLE public.profiles TO service_role;

DO $restrictions$
DECLARE fn record;
BEGIN
 FOR fn IN SELECT p.oid::regprocedure AS signature FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace WHERE n.nspname='extensions' AND p.proname LIKE 'http%' LOOP
   EXECUTE format('REVOKE EXECUTE ON FUNCTION %s FROM PUBLIC, anon, authenticated, service_role',fn.signature);
 END LOOP;
END $restrictions$;
CREATE SCHEMA IF NOT EXISTS portal_reminders_private;
REVOKE ALL ON SCHEMA portal_reminders_private FROM PUBLIC,anon,authenticated,service_role;
CREATE TABLE portal_reminders_private.test_accounts(
 user_id uuid PRIMARY KEY REFERENCES public.profiles(id) ON DELETE CASCADE,
 excluded boolean NOT NULL DEFAULT true
);
CREATE TABLE public.ambassador_break_months(
 id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
 user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
 month_start date NOT NULL CHECK(month_start>=date '2027-01-01' AND extract(day FROM month_start)=1),
 break_year integer GENERATED ALWAYS AS (extract(year FROM month_start)::integer) STORED,
 approved_at timestamptz NOT NULL DEFAULT now(),
 UNIQUE(user_id,break_year)
);
ALTER TABLE public.ambassador_break_months ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.ambassador_break_months FROM PUBLIC,anon,authenticated;
GRANT SELECT, INSERT (user_id,month_start), UPDATE (month_start) ON public.ambassador_break_months TO authenticated;
CREATE POLICY break_read ON public.ambassador_break_months FOR SELECT TO authenticated
 USING ((SELECT public.is_active_administrator()) OR user_id=(SELECT auth.uid()));
CREATE POLICY break_insert ON public.ambassador_break_months FOR INSERT TO authenticated
 WITH CHECK ((SELECT public.is_active_administrator()) AND EXISTS(SELECT 1 FROM public.profiles p WHERE p.id=user_id AND p.role='ambassador' AND p.status='approved'));
CREATE POLICY break_update ON public.ambassador_break_months FOR UPDATE TO authenticated
 USING ((SELECT public.is_active_administrator())) WITH CHECK ((SELECT public.is_active_administrator()));
CREATE TABLE portal_reminders_private.attempts(
 user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
 month_start date NOT NULL,
 attempted_at timestamptz NOT NULL DEFAULT now(),
 missing_feed smallint NOT NULL CHECK(missing_feed BETWEEN 0 AND 2),
 missing_story smallint NOT NULL CHECK(missing_story BETWEEN 0 AND 4),
 status text NOT NULL CHECK(status IN ('sending','accepted','rejected','uncertain')),
 provider_status integer,
 provider_id text,
 PRIMARY KEY(user_id,month_start)
);
CREATE FUNCTION portal_reminders_private.due_date(as_of date) RETURNS date
LANGUAGE sql IMMUTABLE SET search_path='' AS $$
 SELECT (date_trunc('month', as_of::timestamp) + interval '1 month - 6 days')::date
$$;
CREATE FUNCTION portal_reminders_private.candidates(as_of date)
RETURNS TABLE(user_id uuid,email text,first_name text,missing_feed smallint,missing_story smallint)
LANGUAGE sql STABLE SET search_path='' AS $$
 WITH bounds AS (SELECT date_trunc('month',as_of::timestamp)::date AS start_month),
 eligible AS (
 SELECT p.id,u.email,COALESCE(NULLIF(split_part(btrim(p.full_name),' ',1),''),'Angel') AS first_name,
 greatest(0,2-count(c.id) FILTER(WHERE c.kind='feed'))::smallint AS feed,
 greatest(0,4-count(c.id) FILTER(WHERE c.kind='story'))::smallint AS story
 FROM public.profiles p JOIN auth.users u ON u.id=p.id
 JOIN public.ambassador_agreement_acceptances a ON a.user_id=p.id AND a.agreement_version='2027-v1'
 CROSS JOIN bounds b
 LEFT JOIN public.ambassador_content c ON c.user_id=p.id AND c.published_on>=b.start_month AND c.published_on<=as_of AND c.review_status IN ('approved','pending')
 WHERE p.role='ambassador' AND p.status='approved' AND u.email_confirmed_at IS NOT NULL AND u.email IS NOT NULL
 AND (a.accepted_at AT TIME ZONE 'America/Los_Angeles')::date<=as_of
 AND NOT EXISTS(SELECT 1 FROM portal_reminders_private.test_accounts t WHERE t.user_id=p.id AND t.excluded)
 AND NOT EXISTS(SELECT 1 FROM public.ambassador_break_months m WHERE m.user_id=p.id AND m.month_start=b.start_month)
 GROUP BY p.id,u.email,p.full_name
 )
 SELECT id,email,first_name,feed,story FROM eligible WHERE feed>0 OR story>0
$$;
CREATE INDEX IF NOT EXISTS ambassador_content_reminder_lookup ON public.ambassador_content(user_id,published_on,review_status);
CREATE FUNCTION portal_reminders_private.send_payload(recipient text, first_name text, missing_feed int, missing_story int)
RETURNS jsonb LANGUAGE sql IMMUTABLE SET search_path='' AS $$
 SELECT jsonb_build_object(
  'from','Unlikely Angel Brand <noreply@auth.unlikelyangelbrand.com>',
  'to',jsonb_build_array(recipient),
  'reply_to','info@unlikelyangelbrand.com',
  'subject','Five days left, Angel!',
  'text',format(E'Hey %s,\n\nThere are five days left in the month. You still have %s feed post%s and %s Instagram %s remaining to meet your ambassador goals.\n\nSubmit your content through your Ambassador Portal before the month ends. We appreciate you representing Unlikely Angel Brand!\n\nOpen Ambassador Portal: https://unlikelyangelbrand.com/ambassador-login.html\n\nUnlikely Angel Brand\ninfo@unlikelyangelbrand.com',first_name,missing_feed,CASE WHEN missing_feed=1 THEN '' ELSE 's' END,missing_story,CASE WHEN missing_story=1 THEN 'story' ELSE 'stories' END)
 )
$$;
CREATE FUNCTION portal_reminders_private.run_monthly_reminder()
RETURNS text LANGUAGE plpgsql SET search_path='' AS $$
DECLARE local_today date:=(now() AT TIME ZONE 'America/Los_Angeles')::date;
 month_start date:=date_trunc('month',local_today::timestamp)::date;
 member record;
 send_key text;
 reply extensions.http_response;
 provider_email_id text;
BEGIN
 IF local_today<date '2027-01-01' OR local_today<>portal_reminders_private.due_date(local_today) THEN RETURN 'not_due'; END IF;
 IF NOT pg_try_advisory_xact_lock(713998321) THEN RETURN 'busy'; END IF;
 IF (SELECT count(*) FROM portal_reminders_private.attempts a WHERE a.month_start=run_monthly_reminder.month_start)>=80 THEN RETURN 'daily_safety_cap'; END IF;
 SELECT c.* INTO member FROM portal_reminders_private.candidates(local_today) c WHERE NOT EXISTS
 (SELECT 1 FROM portal_reminders_private.attempts a WHERE a.user_id=c.user_id AND a.month_start=run_monthly_reminder.month_start) ORDER BY c.user_id LIMIT 1;
 IF NOT FOUND THEN RETURN 'no_eligible_reminders'; END IF;
 SELECT decrypted_secret INTO send_key FROM vault.decrypted_secrets WHERE name='ua_monthly_reminder_resend';
 IF send_key IS NULL OR length(send_key)<20 THEN RAISE EXCEPTION 'Reminder credential unavailable'; END IF;
 INSERT INTO portal_reminders_private.attempts(user_id,month_start,missing_feed,missing_story,status)
 VALUES(member.user_id,month_start,member.missing_feed,member.missing_story,'sending');
 BEGIN
  SELECT * INTO reply FROM extensions.http(ROW('POST','https://api.resend.com/emails',
      ARRAY[extensions.http_header('Authorization','Bearer '||send_key),extensions.http_header('Idempotency-Key','ua-monthly-reminder/'||month_start::text||'/'||member.user_id::text)],'application/json',
      portal_reminders_private.send_payload(member.email,member.first_name,member.missing_feed,member.missing_story)::text)::extensions.http_request);
  IF reply.status BETWEEN 200 AND 299 THEN
   BEGIN provider_email_id:=reply.content::jsonb->>'id'; EXCEPTION WHEN OTHERS THEN provider_email_id:=NULL; END;
   UPDATE portal_reminders_private.attempts a SET status='accepted',provider_status=reply.status,provider_id=provider_email_id WHERE a.user_id=member.user_id AND a.month_start=run_monthly_reminder.month_start;
   RETURN 'accepted';
  ELSE
   UPDATE portal_reminders_private.attempts a SET status='rejected',provider_status=reply.status WHERE a.user_id=member.user_id AND a.month_start=run_monthly_reminder.month_start;
   RETURN 'provider_rejected';
  END IF;
 EXCEPTION WHEN OTHERS THEN
  UPDATE portal_reminders_private.attempts a SET status='uncertain' WHERE a.user_id=member.user_id AND a.month_start=run_monthly_reminder.month_start;
  RETURN 'delivery_uncertain';
 END;
END
$$;
REVOKE ALL ON ALL TABLES IN SCHEMA portal_reminders_private FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA portal_reminders_private FROM PUBLIC,anon,authenticated,service_role;

CREATE FUNCTION portal_reminders_private.enforce_break_month() RETURNS trigger LANGUAGE plpgsql SET search_path='' AS $$
DECLARE current_month date:=date_trunc('month',now() AT TIME ZONE 'America/Los_Angeles')::date;
BEGIN
 IF NEW.month_start<current_month THEN RAISE EXCEPTION 'Break month cannot be backdated.'; END IF;
 IF TG_OP='UPDATE' AND (OLD.month_start<current_month OR extract(year FROM OLD.month_start)<>extract(year FROM NEW.month_start)) THEN RAISE EXCEPTION 'A past or different-year break cannot be changed.'; END IF;
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION portal_reminders_private.enforce_break_month() FROM PUBLIC,anon,authenticated,service_role;
CREATE TRIGGER validate_break_month BEFORE INSERT OR UPDATE ON public.ambassador_break_months FOR EACH ROW EXECUTE FUNCTION portal_reminders_private.enforce_break_month();
-- Verify candidates and mark real test IDs in portal_reminders_private.test_accounts before activating:
-- SELECT cron.schedule('ua-ambassador-month-end-reminders','*/5 16-23 23-26 * *',$job$SELECT portal_reminders_private.run_monthly_reminder();$job$);
