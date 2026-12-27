-- Staged personal planning reminders. Apply after the posting planner + existing month-end
-- and admin alert migrations. The existing scoped sender key is read only at dispatch.
-- No email addresses for members, secrets or actual member data belong in this file.

CREATE TABLE portal_reminders_private.plan_attempts(
 user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
 reminder_on date NOT NULL,
 planned_for date NOT NULL CHECK(planned_for=reminder_on+1),
 attempted_at timestamptz NOT NULL DEFAULT now(),
 feed_count integer NOT NULL CHECK(feed_count>=0),
 story_count integer NOT NULL CHECK(story_count>=0),
 status text NOT NULL CHECK(status IN ('sending','accepted','rejected','uncertain')),
 provider_status integer,
 provider_id text,
 PRIMARY KEY(user_id,reminder_on),
 CHECK(feed_count+story_count>0)
);
ALTER TABLE portal_reminders_private.plan_attempts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE portal_reminders_private.plan_attempts FROM PUBLIC,anon,authenticated,service_role;
CREATE INDEX plan_attempts_day_idx ON portal_reminders_private.plan_attempts(reminder_on);

-- A member's own planned date can be optional onboarding activity. It is not a
-- required monthly target. Only recorded activation/verified accounts are eligible.
-- One row per member for tomorrow, ignoring plans marked done and breaks in either month.
CREATE FUNCTION portal_reminders_private.plan_candidates(as_of timestamptz)
RETURNS TABLE(user_id uuid,email text,first_name text,planned_for date,feed_count integer,story_count integer)
LANGUAGE sql STABLE SET search_path='' AS $plan$
 WITH bounds AS (SELECT (as_of AT TIME ZONE 'America/Los_Angeles')::date AS today)
 SELECT p.id,u.email::text,COALESCE(NULLIF(split_part(btrim(p.full_name),' ',1),''),'Angel'),
 b.today+1,count(*) FILTER(WHERE plan.kind='feed')::integer,
 count(*) FILTER(WHERE plan.kind='story')::integer
 FROM bounds b
 JOIN public.ambassador_posting_plan plan ON plan.planned_on=b.today+1 AND plan.status='planned'
 JOIN public.profiles p ON p.id=plan.user_id
 JOIN auth.users u ON u.id=p.id
 JOIN public.ambassador_agreement_acceptances a ON a.user_id=p.id AND a.agreement_version='2027-v1'
 WHERE as_of>=timestamptz '2027-01-01 00:00:00-08'
 AND p.role='ambassador' AND p.status='approved'
 AND u.email_confirmed_at IS NOT NULL AND u.email_confirmed_at<=as_of AND nullif(btrim(u.email),'') IS NOT NULL
 AND u.deleted_at IS NULL AND NOT COALESCE(u.is_anonymous,false)
 AND (u.banned_until IS NULL OR u.banned_until<=as_of)
 AND a.accepted_at<=as_of AND plan.created_at<=as_of
 AND NOT EXISTS(SELECT 1 FROM portal_reminders_private.test_accounts t WHERE t.user_id=p.id AND t.excluded)
 AND NOT EXISTS(SELECT 1 FROM public.ambassador_break_months m
   WHERE m.user_id=p.id AND m.month_start IN
   (date_trunc('month',b.today::timestamp)::date,date_trunc('month',(b.today+1)::timestamp)::date))
 GROUP BY p.id,u.email,p.full_name,b.today
$plan$;

CREATE FUNCTION portal_reminders_private.planned_count_phrase(feed_count integer,story_count integer)
RETURNS text LANGUAGE sql IMMUTABLE SET search_path='' AS $phrase$
 SELECT concat_ws(' and ',
   CASE WHEN feed_count>0 THEN format('%s feed post%s',feed_count,CASE WHEN feed_count=1 THEN '' ELSE 's' END) END,
   CASE WHEN story_count>0 THEN format('%s %s',story_count,CASE WHEN story_count=1 THEN 'story' ELSE 'stories' END) END)
$phrase$;

CREATE FUNCTION portal_reminders_private.plan_payload(recipient text,first_name text,planned_for date,feed_count integer,story_count integer)
RETURNS jsonb LANGUAGE sql STABLE SET search_path='' AS $payload$
 SELECT jsonb_build_object(
 'from','Unlikely Angel Brand <noreply@auth.unlikelyangelbrand.com>',
 'to',jsonb_build_array(recipient),'reply_to','info@unlikelyangelbrand.com',
 'subject','Your posting plans for tomorrow, Angel!',
 'text',format(E'Hey %s,\n\nA quick reminder from your posting calendar: tomorrow (%s), you have %s planned.\n\nIf your plans change, update your dates in your Ambassador Portal. Once you post, submit your content for review.\n\nOpen Ambassador Portal: https://unlikelyangelbrand.com/ambassador-login.html\n\nUnlikely Angel Brand\ninfo@unlikelyangelbrand.com',
 first_name,to_char(planned_for,'FMMonth FMDD'),portal_reminders_private.planned_count_phrase(feed_count,story_count)))
$payload$;

-- On the five-day reminder date, members still missing monthly goals receive
-- the usual email with the relevant tomorrow plan appended. This replaces a separate plan email.
CREATE FUNCTION portal_reminders_private.month_end_payload_with_plan(target_user uuid,recipient text,first_name text,missing_feed integer,missing_story integer,as_of timestamptz)
RETURNS jsonb LANGUAGE sql STABLE SET search_path='' AS $combine$
 WITH base AS (
  SELECT portal_reminders_private.send_payload(recipient,first_name,missing_feed,missing_story) AS payload
 )
 SELECT CASE WHEN due.user_id IS NULL THEN base.payload ELSE
 jsonb_set(base.payload,'{text}',to_jsonb(replace(base.payload->>'text','Open Ambassador Portal:',
 format(E'Your posting calendar also has %s planned for tomorrow (%s).\n\nOpen Ambassador Portal:',
 portal_reminders_private.planned_count_phrase(due.feed_count,due.story_count),to_char(due.planned_for,'FMMonth FMDD')))))
 END
 FROM base LEFT JOIN LATERAL
 (SELECT c.user_id,c.planned_for,c.feed_count,c.story_count FROM portal_reminders_private.plan_candidates(as_of) c WHERE c.user_id=target_user) due ON true
$combine$;

-- The private ledgers contain no addresses or content. Inspect counts only.
-- Count attempts, including refused/uncertain calls, against a conservative combined
-- new-sending budget in both local and UTC days. The original monthly/alert limits
-- remain unchanged except the monthly limit includes overlapping personal attempts.
CREATE FUNCTION portal_reminders_private.automated_attempts_today(as_of timestamptz)
RETURNS integer LANGUAGE sql STABLE SET search_path='' AS $cap$
 WITH attempts AS (
 SELECT attempted_at FROM portal_reminders_private.attempts
 UNION ALL SELECT attempted_at FROM portal_reminders_private.plan_attempts
 UNION ALL SELECT attempted_at FROM portal_admin_alerts_private.batches WHERE attempted_at IS NOT NULL
 )
 SELECT greatest(
  count(*) FILTER(WHERE (attempted_at AT TIME ZONE 'America/Los_Angeles')::date=(as_of AT TIME ZONE 'America/Los_Angeles')::date),
  count(*) FILTER(WHERE (attempted_at AT TIME ZONE 'UTC')::date=(as_of AT TIME ZONE 'UTC')::date)
 )::integer
 FROM attempts
$cap$;

-- At most one delivery attempt per tick, and one per member/date. No catch-up
-- on a missed day; edits after a reminder do not generate another email that day.
-- The same advisory lock as month-end serializes the two member workflows.
CREATE FUNCTION portal_reminders_private.run_plan_reminder()
RETURNS text LANGUAGE plpgsql SET search_path='' AS $send$
DECLARE
 v_as_of timestamptz:=now();
 v_today date:=(v_as_of AT TIME ZONE 'America/Los_Angeles')::date;
 v_month date:=date_trunc('month',v_today::timestamp)::date;
 v_overlap boolean:=v_today=portal_reminders_private.due_date(v_today);
 member record;
 send_key text;
 reply extensions.http_response;
 provider_email_id text;
BEGIN
 IF v_today<date '2027-01-01' THEN RETURN 'prelaunch'; END IF;
 IF extract(hour FROM v_as_of AT TIME ZONE 'UTC') NOT BETWEEN 16 AND 23 THEN RETURN 'outside_send_window'; END IF;
 IF NOT pg_try_advisory_xact_lock(713998321) THEN RETURN 'busy'; END IF;
 IF (SELECT count(*) FROM portal_reminders_private.plan_attempts a WHERE a.reminder_on=v_today)>=40
 OR portal_reminders_private.automated_attempts_today(v_as_of)>=72 THEN RETURN 'daily_safety_cap'; END IF;

 IF v_overlap THEN
  -- Month-end takes priority. Only once its pending recipients are exhausted
  -- can members who did not need that reminder receive a standalone plan email.
  IF EXISTS(SELECT 1 FROM portal_reminders_private.candidates(v_today) c
    WHERE NOT EXISTS(SELECT 1 FROM portal_reminders_private.attempts a WHERE a.user_id=c.user_id AND a.month_start=v_month)
      AND NOT EXISTS(SELECT 1 FROM portal_reminders_private.plan_attempts a WHERE a.user_id=c.user_id AND a.reminder_on=v_today))
  THEN RETURN 'month_end_priority'; END IF;
 END IF;
 SELECT c.* INTO member FROM portal_reminders_private.plan_candidates(v_as_of) c
 WHERE NOT EXISTS(SELECT 1 FROM portal_reminders_private.plan_attempts a WHERE a.user_id=c.user_id AND a.reminder_on=v_today)
 AND (NOT v_overlap OR (
  NOT EXISTS(SELECT 1 FROM portal_reminders_private.attempts a WHERE a.user_id=c.user_id AND a.month_start=v_month)
  AND NOT EXISTS(SELECT 1 FROM portal_reminders_private.candidates(v_today) m WHERE m.user_id=c.user_id)))
 ORDER BY c.user_id LIMIT 1;
 IF NOT FOUND THEN RETURN 'no_eligible_plans'; END IF;
 SELECT decrypted_secret INTO send_key FROM vault.decrypted_secrets WHERE name='ua_monthly_reminder_resend';
 IF send_key IS NULL OR length(send_key)<20 THEN RAISE EXCEPTION 'Portal notification credential unavailable'; END IF;
 INSERT INTO portal_reminders_private.plan_attempts(user_id,reminder_on,planned_for,feed_count,story_count,status)
 VALUES(member.user_id,v_today,member.planned_for,member.feed_count,member.story_count,'sending')
 ON CONFLICT DO NOTHING;
 IF NOT FOUND THEN RETURN 'already_attempted'; END IF;
 BEGIN
  SELECT * INTO reply FROM extensions.http(ROW('POST','https://api.resend.com/emails',
  ARRAY[extensions.http_header('Authorization','Bearer '||send_key),extensions.http_header('Idempotency-Key','ua-plan-reminder/'||v_today::text||'/'||member.user_id::text)],'application/json',
  portal_reminders_private.plan_payload(member.email,member.first_name,member.planned_for,member.feed_count,member.story_count)::text)::extensions.http_request);
  IF reply.status BETWEEN 200 AND 299 THEN
   BEGIN provider_email_id:=reply.content::jsonb->>'id'; EXCEPTION WHEN OTHERS THEN provider_email_id:=NULL; END;
   UPDATE portal_reminders_private.plan_attempts a SET status='accepted',provider_status=reply.status,provider_id=provider_email_id WHERE a.user_id=member.user_id AND a.reminder_on=v_today;
   RETURN 'accepted';
  ELSE
   UPDATE portal_reminders_private.plan_attempts a SET status='rejected',provider_status=reply.status WHERE a.user_id=member.user_id AND a.reminder_on=v_today;
   RETURN 'provider_rejected';
  END IF;
 EXCEPTION WHEN OTHERS THEN
  UPDATE portal_reminders_private.plan_attempts a SET status='uncertain' WHERE a.user_id=member.user_id AND a.reminder_on=v_today;
  RETURN 'delivery_uncertain';
 END;
END
$send$;

REVOKE ALL ON FUNCTION portal_reminders_private.plan_candidates(timestamptz) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION portal_reminders_private.planned_count_phrase(integer,integer) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION portal_reminders_private.plan_payload(text,text,date,integer,integer) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION portal_reminders_private.month_end_payload_with_plan(uuid,text,text,integer,integer,timestamptz) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION portal_reminders_private.automated_attempts_today(timestamptz) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION portal_reminders_private.run_plan_reminder() FROM PUBLIC,anon,authenticated,service_role;

-- Replace only the existing month-end job implementation; preserve its schedule,
-- original message and candidate logic. A member voluntarily changing statuses
-- after a personal reminder will not receive a second member mail on overlap day.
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
 IF (SELECT count(*) FROM portal_reminders_private.attempts a WHERE a.month_start=v_month_start)+(SELECT count(*) FROM portal_reminders_private.plan_attempts a WHERE a.reminder_on=local_today)>=80 THEN RETURN 'daily_safety_cap'; END IF;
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
REVOKE ALL ON FUNCTION portal_reminders_private.run_monthly_reminder() FROM PUBLIC,anon,authenticated,service_role;

-- Do not enable until the owner approves the message and rollout and tests pass.
-- SELECT cron.schedule('ua-personal-posting-plan-reminders','2,12,22,32,42,52 16-23 * * *',$job$SELECT portal_reminders_private.run_plan_reminder();$job$);
