CREATE OR REPLACE FUNCTION portal_reminders_private.posting_start_date(activated_at timestamptz) RETURNS date
LANGUAGE sql STABLE STRICT SET search_path TO ''
AS $fn$
 SELECT greatest(date '2027-01-01', CASE WHEN extract(day FROM activated_at AT TIME ZONE 'America/Los_Angeles')<=15
 THEN (activated_at AT TIME ZONE 'America/Los_Angeles')::date
 ELSE (date_trunc('month',activated_at AT TIME ZONE 'America/Los_Angeles')+interval '1 month')::date END)
$fn$;
REVOKE ALL ON FUNCTION portal_reminders_private.posting_start_date(timestamptz) FROM PUBLIC,anon,authenticated,service_role;
CREATE OR REPLACE FUNCTION portal_reminders_private.candidates(as_of date)
 RETURNS TABLE(user_id uuid, email text, first_name text, missing_feed smallint, missing_story smallint)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
 WITH bounds AS (SELECT date_trunc('month',as_of::timestamp)::date AS start_month),
 eligible AS (
 SELECT p.id,u.email,COALESCE(NULLIF(split_part(btrim(p.full_name),' ',1),''),'Angel') AS first_name,
 greatest(0,2-count(c.id) FILTER(WHERE c.kind='feed'))::smallint AS feed,
 greatest(0,4-count(c.id) FILTER(WHERE c.kind='story'))::smallint AS story
 FROM public.profiles p JOIN auth.users u ON u.id=p.id
 JOIN public.ambassador_agreement_acceptances a ON a.user_id=p.id AND a.agreement_version='2027-v1'
 CROSS JOIN bounds b
 CROSS JOIN LATERAL (SELECT portal_reminders_private.posting_start_date(a.accepted_at) AS start_on) s
 LEFT JOIN public.ambassador_content c ON c.user_id=p.id AND c.published_on>=greatest(b.start_month,s.start_on) AND c.published_on<=as_of AND c.review_status IN ('approved','pending')
 WHERE p.role='ambassador' AND p.status='approved' AND u.email_confirmed_at IS NOT NULL AND u.email IS NOT NULL
 AND s.start_on<=as_of
 AND NOT EXISTS(SELECT 1 FROM portal_reminders_private.test_accounts t WHERE t.user_id=p.id AND t.excluded)
 AND NOT EXISTS(SELECT 1 FROM public.ambassador_break_months m WHERE m.user_id=p.id AND m.month_start=b.start_month)
 GROUP BY p.id,u.email,p.full_name
 )
 SELECT id,email,first_name,feed,story FROM eligible WHERE feed>0 OR story>0
$function$
;
-- Preserve previously accepted agreement text; brand grants onboarding grace on the program and activation pages.
UPDATE public.ambassador_posting_guide SET body=replace(body, 'Your first full calendar month after account activation is your first required posting month. If you activate on the first day, that month counts. A partial first month is optional for onboarding and planning, does not use your annual break, and has no five-day reminder.', 'Your required posting starts on the day you activate your account if it is the 1st–15th of the month. If you activate on the 16th or later, posting goals start on the first of the next month. Before your start date, posting is optional and does not use your annual break or trigger a five-day reminder.') WHERE id='2027';
