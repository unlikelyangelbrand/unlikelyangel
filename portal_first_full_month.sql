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
 LEFT JOIN public.ambassador_content c ON c.user_id=p.id AND c.published_on>=b.start_month AND c.published_on<=as_of AND c.review_status IN ('approved','pending')
 WHERE p.role='ambassador' AND p.status='approved' AND u.email_confirmed_at IS NOT NULL AND u.email IS NOT NULL
 AND (a.accepted_at AT TIME ZONE 'America/Los_Angeles')::date<=b.start_month
 AND NOT EXISTS(SELECT 1 FROM portal_reminders_private.test_accounts t WHERE t.user_id=p.id AND t.excluded)
 AND NOT EXISTS(SELECT 1 FROM public.ambassador_break_months m WHERE m.user_id=p.id AND m.month_start=b.start_month)
 GROUP BY p.id,u.email,p.full_name
 )
 SELECT id,email,first_name,feed,story FROM eligible WHERE feed>0 OR story>0
$function$
;

-- Brand-granted onboarding grace: first required calendar month begins on activation if the day is 1, otherwise next calendar month. Preserve the signed agreement text and version.
UPDATE public.ambassador_posting_guide SET body=replace(body, 'YOUR MONTHLY PLAN', E'YOUR MONTHLY PLAN\nYour first full calendar month after account activation is your first required posting month. If you activate on the first day, that month counts. A partial first month is optional for onboarding and planning, does not use your annual break, and has no five-day reminder.') WHERE id='2027' AND strpos(body,'Your first full calendar month after account activation')=0;
