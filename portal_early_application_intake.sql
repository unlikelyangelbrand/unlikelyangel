-- Apply after the application-first and administrator alert schemas. Reviews, account creation and alert sending remain gated to January 1, 2027.
CREATE OR REPLACE FUNCTION portal_onboarding_private.submit_request(
  applicant_email text, applicant_name text, applicant_instagram text, applicant_location text,
  applicant_motivation text, applicant_agreed boolean, applicant_adult boolean, website text
) RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE normalized_email text:=lower(btrim(coalesce(applicant_email,'')));
BEGIN
  IF coalesce(website,'')<>'' THEN RETURN true; END IF;
  IF char_length(normalized_email) NOT BETWEEN 5 AND 254
    OR normalized_email !~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$'
    OR char_length(btrim(coalesce(applicant_name,''))) NOT BETWEEN 1 AND 100
    OR char_length(btrim(coalesce(applicant_instagram,''))) NOT BETWEEN 1 AND 80
    OR char_length(btrim(coalesce(applicant_location,''))) NOT BETWEEN 1 AND 120
    OR char_length(btrim(coalesce(applicant_motivation,''))) NOT BETWEEN 20 AND 1500
    OR applicant_agreed IS DISTINCT FROM true OR applicant_adult IS DISTINCT FROM true
  THEN RAISE EXCEPTION 'Complete all required application fields.'; END IF;
  -- Do not disclose whether an address is already registered or has applied.
  IF EXISTS (SELECT 1 FROM auth.users WHERE lower(email)=normalized_email)
    OR EXISTS (SELECT 1 FROM public.ambassador_requests WHERE email=normalized_email) THEN RETURN true; END IF;
  PERFORM pg_advisory_xact_lock(712657902);
  IF (SELECT count(*) FROM public.ambassador_requests WHERE created_at>now()-interval '10 minutes')>=30
  THEN RAISE EXCEPTION 'Too many applications right now. Please try again shortly.'; END IF;
  INSERT INTO public.ambassador_requests(email,full_name,instagram_handle,location,motivation,agreed,adult_attested)
    VALUES(normalized_email,btrim(applicant_name),btrim(applicant_instagram),btrim(applicant_location),btrim(applicant_motivation),true,true)
    ON CONFLICT (email) DO NOTHING;
  RETURN true;
END $$;
CREATE OR REPLACE FUNCTION portal_admin_alerts_private.pending_items(as_of timestamptz)
RETURNS TABLE(kind text,source_id text) LANGUAGE sql STABLE SET search_path='' AS $$
 SELECT 'application'::text,r.id::text
 FROM public.ambassador_requests r
 WHERE r.status='pending' AND r.created_at<=as_of
 AND NOT EXISTS(SELECT 1 FROM auth.users u JOIN portal_reminders_private.test_accounts t ON t.user_id=u.id AND t.excluded WHERE lower(u.email)=r.email)
 UNION ALL
 SELECT 'content'::text,c.id::text
 FROM public.ambassador_content c JOIN public.profiles p ON p.id=c.user_id
 WHERE p.role='ambassador' AND p.status='approved' AND c.review_status='pending' AND c.created_at>=timestamptz '2027-01-01 00:00:00-08' AND c.created_at<=as_of
 AND NOT EXISTS(SELECT 1 FROM portal_reminders_private.test_accounts t WHERE t.user_id=p.id AND t.excluded)
$$;