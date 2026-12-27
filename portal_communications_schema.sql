-- Private portal communications with immutable audiences and read/acknowledgement receipts.
-- Apply only after authorization. Scheduling is separate; no email is sent by migration.
CREATE TABLE public.ambassador_messages(
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 subject text NOT NULL CHECK(char_length(btrim(subject)) BETWEEN 3 AND 120),
 body text NOT NULL CHECK(char_length(btrim(body)) BETWEEN 5 AND 3000),
 audience text NOT NULL CHECK(audience IN ('all','selected')),
 requires_ack boolean NOT NULL DEFAULT false,
 created_at timestamptz NOT NULL DEFAULT now(),
 sender_id uuid NOT NULL
);
CREATE TABLE public.ambassador_message_receipts(
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 message_id uuid NOT NULL REFERENCES public.ambassador_messages(id) ON DELETE CASCADE,
 user_id uuid NOT NULL, -- Snapshot retained even if the profile is later removed.
 created_at timestamptz NOT NULL DEFAULT now(),
 read_at timestamptz,
 acknowledged_at timestamptz,
 UNIQUE(message_id,user_id),
 CHECK(acknowledged_at IS NULL OR read_at IS NOT NULL)
);
CREATE INDEX ua_message_receipts_member ON public.ambassador_message_receipts(user_id,created_at DESC);
ALTER TABLE public.ambassador_messages ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.ambassador_message_receipts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.ambassador_messages,public.ambassador_message_receipts FROM PUBLIC,anon,authenticated;
GRANT SELECT(id,subject,body,audience,requires_ack,created_at) ON public.ambassador_messages TO authenticated;
GRANT SELECT(id,message_id,user_id,created_at,read_at,acknowledged_at) ON public.ambassador_message_receipts TO authenticated;
CREATE POLICY ua_receipts_read ON public.ambassador_message_receipts FOR SELECT TO authenticated USING(
 (SELECT public.is_active_administrator()) OR (
 user_id=(SELECT auth.uid()) AND EXISTS(SELECT 1 FROM public.profiles p WHERE p.id=(SELECT auth.uid()) AND p.role='ambassador' AND p.status='approved')
 ));
CREATE POLICY ua_messages_read ON public.ambassador_messages FOR SELECT TO authenticated USING(
 (SELECT public.is_active_administrator()) OR EXISTS(
 SELECT 1 FROM public.ambassador_message_receipts r WHERE r.message_id=ambassador_messages.id AND r.user_id=(SELECT auth.uid())
 ));

CREATE SCHEMA portal_communications_private;
REVOKE ALL ON SCHEMA portal_communications_private FROM PUBLIC,anon,authenticated,service_role;
CREATE FUNCTION portal_communications_private.publish(target_audience text, recipient_ids uuid[], message_subject text, message_body text, require_ack boolean)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path TO '' AS $fn$
DECLARE v_message_id uuid; targets uuid[];
BEGIN
 IF auth.uid() IS NULL OR NOT public.is_active_administrator() THEN RAISE EXCEPTION 'Administrator access required'; END IF;
 IF target_audience NOT IN ('all','selected') OR target_audience IS NULL OR require_ack IS NULL OR
    message_subject IS NULL OR char_length(btrim(message_subject)) NOT BETWEEN 3 AND 120 OR
    message_body IS NULL OR char_length(btrim(message_body)) NOT BETWEEN 5 AND 3000 THEN RAISE EXCEPTION 'Invalid message'; END IF;
 IF target_audience='all' THEN
  SELECT array_agg(p.id) INTO targets FROM public.profiles p WHERE p.role='ambassador' AND p.status='approved'
  AND NOT EXISTS(SELECT 1 FROM portal_reminders_private.test_accounts t WHERE t.user_id=p.id AND t.excluded);
 ELSE
  IF recipient_ids IS NULL OR cardinality(recipient_ids)=0 OR cardinality(recipient_ids)>5000 OR array_position(recipient_ids,NULL) IS NOT NULL THEN RAISE EXCEPTION 'Choose approved ambassadors'; END IF;
  SELECT array_agg(p.id) INTO targets FROM public.profiles p WHERE p.role='ambassador' AND p.status='approved' AND p.id=ANY(recipient_ids);
  IF COALESCE(cardinality(targets),0)<>(SELECT count(DISTINCT t) FROM unnest(recipient_ids) t) THEN RAISE EXCEPTION 'A selected recipient is no longer approved. Refresh and choose recipients again.'; END IF;
 END IF;
 IF COALESCE(cardinality(targets),0)=0 THEN RAISE EXCEPTION 'No approved ambassadors to receive the message'; END IF;
 -- One transaction publishes the message and snapshots every currently approved recipient.
 INSERT INTO public.ambassador_messages(subject,body,audience,requires_ack,sender_id)
 VALUES(btrim(message_subject),btrim(message_body),target_audience,require_ack,auth.uid()) RETURNING id INTO v_message_id;
 INSERT INTO public.ambassador_message_receipts(message_id,user_id)
 SELECT v_message_id,t FROM unnest(targets) t;
 RETURN v_message_id;
END $fn$;
CREATE FUNCTION portal_communications_private.record_receipt(target_message uuid, acknowledge boolean)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path TO '' AS $fn$
BEGIN
 IF auth.uid() IS NULL OR acknowledge IS NULL OR NOT EXISTS(
 SELECT 1 FROM public.profiles p WHERE p.id=auth.uid() AND p.role='ambassador' AND p.status='approved') THEN RAISE EXCEPTION 'Approved ambassador access required'; END IF;
 UPDATE public.ambassador_message_receipts r SET
 read_at=COALESCE(r.read_at,now()),
 acknowledged_at=CASE WHEN acknowledge THEN COALESCE(r.acknowledged_at,now()) ELSE r.acknowledged_at END
 FROM public.ambassador_messages m
 WHERE m.id=r.message_id AND r.message_id=target_message AND r.user_id=auth.uid()
 AND (NOT acknowledge OR m.requires_ack);
 IF NOT FOUND THEN RAISE EXCEPTION 'Message unavailable'; END IF;
 RETURN true;
END $fn$;

-- Exposed wrappers do not bypass RLS themselves; private definer functions check verified identity.
CREATE FUNCTION public.publish_ambassador_message(target_audience text, recipient_ids uuid[], message_subject text, message_body text, require_ack boolean)
RETURNS uuid LANGUAGE sql SECURITY INVOKER SET search_path TO '' AS $fn$
 SELECT portal_communications_private.publish(target_audience,recipient_ids,message_subject,message_body,require_ack)
$fn$;
CREATE FUNCTION public.record_ambassador_message_receipt(target_message uuid, acknowledge boolean)
RETURNS boolean LANGUAGE sql SECURITY INVOKER SET search_path TO '' AS $fn$
 SELECT portal_communications_private.record_receipt(target_message,acknowledge)
$fn$;
REVOKE ALL ON FUNCTION public.publish_ambassador_message(text,uuid[],text,text,boolean),public.record_ambassador_message_receipt(uuid,boolean) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.publish_ambassador_message(text,uuid[],text,text,boolean),public.record_ambassador_message_receipt(uuid,boolean) TO authenticated;

-- Email backup: one privacy-preserving grouped digest per person per local day, only for unread messages.
-- No message title/body, names of other recipients, or email addresses in the portal receipts.
CREATE TABLE portal_communications_private.email_attempts(
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 user_id uuid NOT NULL,
 attempt_day date NOT NULL,
 attempted_at timestamptz NOT NULL DEFAULT now(),
 status text NOT NULL CHECK(status IN ('sending','accepted','rejected','uncertain')),
 provider_status integer,provider_id text,
 UNIQUE(user_id,attempt_day)
);
CREATE TABLE portal_communications_private.email_items(
 receipt_id uuid PRIMARY KEY,
 attempt_id uuid NOT NULL REFERENCES portal_communications_private.email_attempts(id) ON DELETE CASCADE
);
ALTER TABLE portal_communications_private.email_attempts ENABLE ROW LEVEL SECURITY;
ALTER TABLE portal_communications_private.email_items ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON portal_communications_private.email_attempts,portal_communications_private.email_items FROM PUBLIC,anon,authenticated,service_role;
CREATE FUNCTION portal_communications_private.notification_payload(recipient text)
RETURNS jsonb LANGUAGE sql IMMUTABLE SET search_path TO '' AS $fn$
 SELECT jsonb_build_object('from','Unlikely Angel Brand <noreply@auth.unlikelyangelbrand.com>','to',jsonb_build_array(recipient),'reply_to','info@unlikelyangelbrand.com',
 'subject','New update in your Ambassador Portal',
 'text',E'Hey Angel,\n\nYou have a new update from Unlikely Angel Brand in your private Ambassador Portal. Please sign in to read it and acknowledge any important announcements.\n\nOpen Ambassador Portal: https://unlikelyangelbrand.com/ambassador-login.html\n\nUnlikely Angel Brand\ninfo@unlikelyangelbrand.com')
$fn$;
CREATE FUNCTION portal_communications_private.email_candidates(as_of timestamptz)
RETURNS TABLE(user_id uuid,email text,oldest_at timestamptz)
LANGUAGE sql STABLE SET search_path TO '' AS $fn$
 SELECT r.user_id,u.email::text,min(r.created_at)
 FROM public.ambassador_message_receipts r
 JOIN public.profiles p ON p.id=r.user_id
 JOIN auth.users u ON u.id=r.user_id
 JOIN public.ambassador_agreement_acceptances a ON a.user_id=r.user_id AND a.agreement_version='2027-v1'
 WHERE p.role='ambassador' AND p.status='approved' AND u.email_confirmed_at IS NOT NULL AND u.email_confirmed_at<=as_of AND a.accepted_at<=as_of AND nullif(btrim(u.email),'') IS NOT NULL AND u.deleted_at IS NULL AND NOT COALESCE(u.is_anonymous,false) AND (u.banned_until IS NULL OR u.banned_until<=as_of)
 AND as_of>=timestamptz '2027-01-01 00:00:00-08' AND r.created_at>=timestamptz '2027-01-01 00:00:00-08' AND r.created_at<=as_of
 AND r.read_at IS NULL AND NOT EXISTS(SELECT 1 FROM portal_reminders_private.test_accounts t WHERE t.user_id=r.user_id AND t.excluded)
 AND NOT EXISTS(SELECT 1 FROM portal_communications_private.email_items i WHERE i.receipt_id=r.id)
 AND NOT EXISTS(SELECT 1 FROM portal_communications_private.email_attempts a WHERE a.user_id=r.user_id AND a.attempt_day=(as_of AT TIME ZONE 'America/Los_Angeles')::date)
 GROUP BY r.user_id,u.email
$fn$;
-- Include communication digest attempts in the shared UTC/PT notification budget already used by plan reminders.
CREATE OR REPLACE FUNCTION portal_reminders_private.automated_attempts_today(as_of timestamp with time zone)
RETURNS integer LANGUAGE sql STABLE SET search_path TO '' AS $fn$
 WITH attempts AS (
  SELECT attempted_at FROM portal_reminders_private.attempts
  UNION ALL SELECT attempted_at FROM portal_reminders_private.plan_attempts
  UNION ALL SELECT attempted_at FROM portal_admin_alerts_private.batches WHERE attempted_at IS NOT NULL
  UNION ALL SELECT attempted_at FROM portal_communications_private.email_attempts
 )
 SELECT greatest(
  count(*) FILTER(WHERE (attempted_at AT TIME ZONE 'America/Los_Angeles')::date=(as_of AT TIME ZONE 'America/Los_Angeles')::date),
  count(*) FILTER(WHERE (attempted_at AT TIME ZONE 'UTC')::date=(as_of AT TIME ZONE 'UTC')::date)
 )::integer FROM attempts
$fn$;
CREATE FUNCTION portal_communications_private.dispatch_email()
RETURNS text LANGUAGE plpgsql SET search_path TO '' AS $fn$
DECLARE v_now timestamptz:=now(); v_day date:=(v_now AT TIME ZONE 'America/Los_Angeles')::date;
 member record; attempt uuid; send_key text; reply extensions.http_response; v_provider_id text;
BEGIN
 IF v_now<timestamptz '2027-01-01 00:00:00-08' THEN RETURN 'prelaunch'; END IF;
 IF extract(hour FROM v_now AT TIME ZONE 'UTC') NOT BETWEEN 16 AND 23 THEN RETURN 'outside_send_window'; END IF;
 -- Same advisory lock as the two posting reminder jobs; shared limits are not raced.
 IF NOT pg_try_advisory_xact_lock(713998321) THEN RETURN 'busy'; END IF;
 IF portal_reminders_private.automated_attempts_today(v_now)>=72 OR
 (SELECT count(*) FROM portal_communications_private.email_attempts a WHERE a.attempt_day=v_day)>=24 THEN RETURN 'daily_safety_cap'; END IF;
 -- Month-end reminder capacity has priority on its due day.
 IF v_day=portal_reminders_private.due_date(v_day) AND EXISTS(
 SELECT 1 FROM portal_reminders_private.candidates(v_day) c WHERE NOT EXISTS(
 SELECT 1 FROM portal_reminders_private.attempts a WHERE a.user_id=c.user_id AND a.month_start=date_trunc('month',v_day::timestamp)::date)
 AND NOT EXISTS(SELECT 1 FROM portal_reminders_private.plan_attempts a WHERE a.user_id=c.user_id AND a.reminder_on=v_day)
 ) THEN RETURN 'month_end_priority'; END IF;
 SELECT c.* INTO member FROM portal_communications_private.email_candidates(v_now)c ORDER BY c.oldest_at,c.user_id LIMIT 1;
 IF NOT FOUND THEN RETURN 'no_unread_updates'; END IF;
 SELECT decrypted_secret INTO send_key FROM vault.decrypted_secrets WHERE name='ua_monthly_reminder_resend';
 IF send_key IS NULL OR length(send_key)<20 THEN RAISE EXCEPTION 'Portal notification credential unavailable'; END IF;
 INSERT INTO portal_communications_private.email_attempts(user_id,attempt_day,status) VALUES(member.user_id,v_day,'sending')
 ON CONFLICT DO NOTHING RETURNING id INTO attempt;
 IF attempt IS NULL THEN RETURN 'already_attempted'; END IF;
 INSERT INTO portal_communications_private.email_items(receipt_id,attempt_id)
 SELECT r.id,attempt FROM public.ambassador_message_receipts r WHERE r.user_id=member.user_id
 AND r.created_at>=timestamptz '2027-01-01 00:00:00-08' AND r.created_at<=v_now AND r.read_at IS NULL
 AND NOT EXISTS(SELECT 1 FROM portal_communications_private.email_items i WHERE i.receipt_id=r.id)
 ON CONFLICT DO NOTHING;
 IF NOT FOUND THEN DELETE FROM portal_communications_private.email_attempts WHERE id=attempt; RETURN 'already_read'; END IF;
 BEGIN
  SELECT * INTO reply FROM extensions.http(ROW('POST','https://api.resend.com/emails',
  ARRAY[extensions.http_header('Authorization','Bearer '||send_key),extensions.http_header('Idempotency-Key','ua-communications/'||v_day::text||'/'||member.user_id::text)],
  'application/json',portal_communications_private.notification_payload(member.email)::text)::extensions.http_request);
  IF reply.status BETWEEN 200 AND 299 THEN
   BEGIN v_provider_id:=reply.content::jsonb->>'id'; EXCEPTION WHEN OTHERS THEN v_provider_id:=NULL; END;
   UPDATE portal_communications_private.email_attempts a SET status='accepted',provider_status=reply.status,provider_id=v_provider_id WHERE a.id=attempt;
   RETURN 'accepted';
  ELSE
   UPDATE portal_communications_private.email_attempts a SET status='rejected',provider_status=reply.status WHERE a.id=attempt; RETURN 'provider_rejected';
  END IF;
 EXCEPTION WHEN OTHERS THEN
  UPDATE portal_communications_private.email_attempts a SET status='uncertain' WHERE a.id=attempt; RETURN 'delivery_uncertain';
 END;
END $fn$;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA portal_communications_private FROM PUBLIC,anon,authenticated,service_role;
GRANT USAGE ON SCHEMA portal_communications_private TO authenticated;
GRANT EXECUTE ON FUNCTION portal_communications_private.publish(text,uuid[],text,text,boolean),portal_communications_private.record_receipt(uuid,boolean) TO authenticated;
CREATE OR REPLACE FUNCTION portal_reminders_private.run_monthly_reminder()
 RETURNS text
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE local_today date:=(now() AT TIME ZONE 'America/Los_Angeles')::date;
 v_month_start date:=date_trunc('month',local_today::timestamp)::date;
 member record;
 send_key text;
 reply extensions.http_response;
 provider_email_id text;
BEGIN
 IF local_today<date '2027-01-01' OR local_today<>portal_reminders_private.due_date(local_today) THEN RETURN 'not_due'; END IF;
 IF NOT pg_try_advisory_xact_lock(713998321) THEN RETURN 'busy'; END IF;
 IF (SELECT count(*) FROM portal_reminders_private.attempts a WHERE a.month_start=v_month_start)+(SELECT count(*) FROM portal_reminders_private.plan_attempts a WHERE a.reminder_on=local_today)>=80 OR portal_reminders_private.automated_attempts_today(now())>=80 THEN RETURN 'daily_safety_cap'; END IF;
 SELECT c.* INTO member FROM portal_reminders_private.candidates(local_today) c WHERE NOT EXISTS
 (SELECT 1 FROM portal_reminders_private.attempts a WHERE a.user_id=c.user_id AND a.month_start=v_month_start)
 AND NOT EXISTS(SELECT 1 FROM portal_reminders_private.plan_attempts a WHERE a.user_id=c.user_id AND a.reminder_on=local_today) ORDER BY c.user_id LIMIT 1;
 IF NOT FOUND THEN RETURN 'no_eligible_reminders'; END IF;
 SELECT decrypted_secret INTO send_key FROM vault.decrypted_secrets WHERE name='ua_monthly_reminder_resend';
 IF send_key IS NULL OR length(send_key)<20 THEN RAISE EXCEPTION 'Reminder credential unavailable'; END IF;
 INSERT INTO portal_reminders_private.attempts(user_id,month_start,missing_feed,missing_story,status)
 VALUES(member.user_id,v_month_start,member.missing_feed,member.missing_story,'sending');
 BEGIN
  SELECT * INTO reply FROM extensions.http(ROW('POST','https://api.resend.com/emails',
      ARRAY[extensions.http_header('Authorization','Bearer '||send_key),extensions.http_header('Idempotency-Key','ua-monthly-reminder/'||v_month_start::text||'/'||member.user_id::text)],'application/json',
      portal_reminders_private.month_end_payload_with_plan(member.user_id,member.email,member.first_name,member.missing_feed,member.missing_story,now())::text)::extensions.http_request);
  IF reply.status BETWEEN 200 AND 299 THEN
   BEGIN provider_email_id:=reply.content::jsonb->>'id'; EXCEPTION WHEN OTHERS THEN provider_email_id:=NULL; END;
   UPDATE portal_reminders_private.attempts a SET status='accepted',provider_status=reply.status,provider_id=provider_email_id WHERE a.user_id=member.user_id AND a.month_start=v_month_start;
   RETURN 'accepted';
  ELSE
   UPDATE portal_reminders_private.attempts a SET status='rejected',provider_status=reply.status WHERE a.user_id=member.user_id AND a.month_start=v_month_start;
   RETURN 'provider_rejected';
  END IF;
 EXCEPTION WHEN OTHERS THEN
  UPDATE portal_reminders_private.attempts a SET status='uncertain' WHERE a.user_id=member.user_id AND a.month_start=v_month_start;
  RETURN 'delivery_uncertain';
 END;
END
$function$
;
-- Do NOT activate cron in this migration. After explicit approval, schedule job:
-- SELECT cron.schedule('ua-communications-email-backup','4,14,24,34,44,54 16-23 * * *','SELECT portal_communications_private.dispatch_email()');
