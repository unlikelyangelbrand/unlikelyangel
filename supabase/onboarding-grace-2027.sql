-- Extra onboarding grace is separate from annual breaks, and private to member/admin.
create table public.ambassador_onboarding_grace (
 user_id uuid primary key references public.profiles(id) on delete cascade,
 grace_until date not null check (grace_until >= date '2027-01-01' and grace_until <= date '2100-12-31')
);
alter table public.ambassador_onboarding_grace enable row level security;
revoke all on public.ambassador_onboarding_grace from public, anon, authenticated;
grant select, insert, update on public.ambassador_onboarding_grace to authenticated;
create policy grace_read on public.ambassador_onboarding_grace for select to authenticated
 using ((select public.is_active_administrator()) or user_id=(select auth.uid()));
create policy grace_insert on public.ambassador_onboarding_grace for insert to authenticated
 with check ((select public.is_active_administrator())
 and grace_until >= (now() at time zone 'America/Los_Angeles')::date
 and exists (select 1 from public.profiles p where p.id=user_id and p.role='ambassador' and p.status='approved'));
create policy grace_update on public.ambassador_onboarding_grace for update to authenticated
 using ((select public.is_active_administrator()))
 with check ((select public.is_active_administrator())
 and grace_until >= (now() at time zone 'America/Los_Angeles')::date
 and exists (select 1 from public.profiles p where p.id=user_id and p.role='ambassador' and p.status='approved'));
create function portal_reminders_private.effective_posting_start(target_user uuid, activated_at timestamptz)
 returns date language sql stable strict set search_path to '' as $$
 select greatest(portal_reminders_private.posting_start_date(activated_at),
 coalesce((select portal_reminders_private.posting_start_date((g.grace_until+1+time '12:00') at time zone 'America/Los_Angeles')
 from public.ambassador_onboarding_grace g where g.user_id=target_user),date '2027-01-01'));
 $$;
revoke all on function portal_reminders_private.effective_posting_start(uuid,timestamptz) from public, anon, authenticated;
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
 CROSS JOIN LATERAL (SELECT portal_reminders_private.effective_posting_start(p.id,a.accepted_at) AS start_on) s
 LEFT JOIN public.ambassador_content c ON c.user_id=p.id AND c.published_on>=greatest(b.start_month,s.start_on) AND c.published_on<=as_of AND c.review_status IN ('approved','pending')
 WHERE p.role='ambassador' AND p.status='approved' AND u.email_confirmed_at IS NOT NULL AND u.email IS NOT NULL
 AND s.start_on<=as_of
 AND NOT EXISTS(SELECT 1 FROM portal_reminders_private.test_accounts t WHERE t.user_id=p.id AND t.excluded)
 AND NOT EXISTS(SELECT 1 FROM public.ambassador_break_months m WHERE m.user_id=p.id AND m.month_start=b.start_month)
 GROUP BY p.id,u.email,p.full_name
 )
 SELECT id,email,first_name,feed,story FROM eligible WHERE feed>0 OR story>0
$function$;
CREATE OR REPLACE FUNCTION portal_reminders_private.evening_candidates(as_of timestamp with time zone)
 RETURNS TABLE(user_id uuid, email text, reminder_on date, missing_feed integer, missing_story integer)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
 WITH bounds AS (SELECT (as_of AT TIME ZONE 'America/Los_Angeles')::date AS today),
 planned AS (
 SELECT plan.user_id,
 count(*) FILTER(WHERE plan.kind='feed')::integer AS feed,
 count(*) FILTER(WHERE plan.kind='story')::integer AS story
 FROM bounds b JOIN public.ambassador_posting_plan plan ON plan.planned_on=b.today
 WHERE plan.status='planned' AND plan.created_at<=as_of
 AND plan.created_at<=((b.today+time '19:00') AT TIME ZONE 'America/Los_Angeles')
 GROUP BY plan.user_id
 ),
 submitted AS (
 SELECT c.user_id,count(*) FILTER(WHERE c.kind='feed')::integer AS feed,
 count(*) FILTER(WHERE c.kind='story')::integer AS story
 FROM bounds b JOIN public.ambassador_content c ON c.published_on=b.today
 WHERE c.review_status IN ('approved','pending') AND c.created_at<=as_of
 GROUP BY c.user_id
 ),
 eligible AS (
 SELECT p.id,u.email::text,b.today,
 greatest(0,pl.feed-coalesce(s.feed,0))::integer AS feed,
 greatest(0,pl.story-coalesce(s.story,0))::integer AS story
 FROM bounds b CROSS JOIN planned pl
 JOIN public.profiles p ON p.id=pl.user_id
 JOIN auth.users u ON u.id=p.id
 JOIN public.ambassador_agreement_acceptances a ON a.user_id=p.id AND a.agreement_version='2027-v1'
 LEFT JOIN submitted s ON s.user_id=p.id
 WHERE b.today>=date '2027-01-01'
 AND p.role='ambassador' AND p.status='approved'
 AND u.email_confirmed_at IS NOT NULL AND u.email_confirmed_at<=as_of
 AND nullif(btrim(u.email),'') IS NOT NULL AND u.deleted_at IS NULL
 AND NOT COALESCE(u.is_anonymous,false) AND (u.banned_until IS NULL OR u.banned_until<=as_of)
 AND a.accepted_at<=as_of
 AND NOT EXISTS(SELECT 1 FROM public.ambassador_onboarding_grace g
   WHERE g.user_id=p.id AND portal_reminders_private.effective_posting_start(p.id,a.accepted_at)>b.today)
 AND NOT EXISTS(SELECT 1 FROM portal_reminders_private.test_accounts t WHERE t.user_id=p.id AND t.excluded)
 AND NOT EXISTS(SELECT 1 FROM public.ambassador_break_months m WHERE m.user_id=p.id AND m.month_start=date_trunc('month',b.today::timestamp)::date)
 AND NOT EXISTS(SELECT 1 FROM portal_reminders_private.evening_attempts e WHERE e.user_id=p.id AND e.reminder_on=b.today)
 )
 SELECT id,email,today,feed,story FROM eligible WHERE feed+story>0
$function$;
CREATE OR REPLACE FUNCTION portal_reminders_private.plan_candidates(as_of timestamp with time zone)
 RETURNS TABLE(user_id uuid, email text, first_name text, planned_for date, feed_count integer, story_count integer)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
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
 AND NOT EXISTS(SELECT 1 FROM public.ambassador_onboarding_grace g
   WHERE g.user_id=p.id AND portal_reminders_private.effective_posting_start(p.id,a.accepted_at)>b.today)
 AND NOT EXISTS(SELECT 1 FROM portal_reminders_private.test_accounts t WHERE t.user_id=p.id AND t.excluded)
 AND NOT EXISTS(SELECT 1 FROM public.ambassador_break_months m
   WHERE m.user_id=p.id AND m.month_start IN
   (date_trunc('month',b.today::timestamp)::date,date_trunc('month',(b.today+1)::timestamp)::date))
 GROUP BY p.id,u.email,p.full_name,b.today
$function$;
