-- Optional phone for direct ambassador-program contact only.
-- Existing rows retain NULL phone/consent, and the prior cached submission RPC remains unchanged.
-- The existing admin-only SELECT RLS policy applies to these new fields. No public read/write policy is added.
ALTER TABLE public.ambassador_requests
 ADD COLUMN contact_phone text CHECK(contact_phone IS NULL OR contact_phone ~ '^([0-9]{7,15}|[+][1-9][0-9]{6,14})$'),
 ADD COLUMN phone_contact_consented_at timestamptz,
 ADD CONSTRAINT application_phone_consent_pair CHECK((contact_phone IS NULL)=(phone_contact_consented_at IS NULL));

CREATE FUNCTION portal_onboarding_private.submit_expanded_request_phone(applicant_email text, applicant_name text, applicant_social_url text, applicant_location text, applicant_motivation text, applicant_mission text, applicant_niche text, applicant_strengths text, applicant_agreed boolean, applicant_adult boolean, website text, applicant_phone text, applicant_phone_consent boolean)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE normalized_email text:=lower(btrim(coalesce(applicant_email,''))); profile_link text:=btrim(coalesce(applicant_social_url,'')); focus text:=nullif(btrim(coalesce(applicant_niche,'')),''); phone_raw text:=btrim(coalesce(applicant_phone,'')); normalized_phone text:=NULL;
BEGIN
 IF coalesce(website,'')<>'' THEN RETURN true; END IF;
 IF char_length(normalized_email) NOT BETWEEN 5 AND 254
 OR normalized_email !~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$'
 OR char_length(btrim(coalesce(applicant_name,''))) NOT BETWEEN 1 AND 100
 OR char_length(profile_link) NOT BETWEEN 10 AND 500
 OR profile_link !~ '^https://[A-Za-z0-9.-]+\.[A-Za-z0-9.-]+([/?#][^[:space:]]*)?$'
 OR char_length(btrim(coalesce(applicant_location,''))) NOT BETWEEN 1 AND 120
 OR char_length(btrim(coalesce(applicant_motivation,''))) NOT BETWEEN 20 AND 1500
 OR char_length(btrim(coalesce(applicant_mission,''))) NOT BETWEEN 10 AND 1500
 OR coalesce(char_length(focus),0)>200
 OR char_length(btrim(coalesce(applicant_strengths,''))) NOT BETWEEN 10 AND 1500
 OR applicant_agreed IS DISTINCT FROM true OR applicant_adult IS DISTINCT FROM true THEN RAISE EXCEPTION 'Complete all required application fields.'; END IF;
 IF phone_raw<>'' THEN
  IF applicant_phone_consent IS DISTINCT FROM true OR char_length(phone_raw)>40 OR phone_raw !~ '^[+0-9(). -]+$'
   THEN RAISE EXCEPTION 'Enter a valid optional phone number and acknowledge direct program contact.'; END IF;
  normalized_phone:=regexp_replace(phone_raw,'[(). -]','','g');
  IF normalized_phone !~ '^([0-9]{7,15}|[+][1-9][0-9]{6,14})$'
   THEN RAISE EXCEPTION 'Enter a valid optional phone number.'; END IF;
 END IF;
 IF EXISTS(SELECT 1 FROM auth.users WHERE lower(email)=normalized_email) OR EXISTS(SELECT 1 FROM public.ambassador_requests WHERE email=normalized_email) THEN RETURN true; END IF;
 PERFORM pg_advisory_xact_lock(712657902);
 IF (SELECT count(*) FROM public.ambassador_requests WHERE created_at>now()-interval '10 minutes')>=30 THEN RAISE EXCEPTION 'Too many applications right now. Please try again shortly.'; END IF;
 INSERT INTO public.ambassador_requests(email,full_name,instagram_handle,social_profile_url,location,motivation,mission_meaning,niche,ambassador_strengths,agreed,adult_attested,contact_phone,phone_contact_consented_at)
 VALUES(normalized_email,btrim(applicant_name),'Social profile link provided',profile_link,btrim(applicant_location),btrim(applicant_motivation),btrim(applicant_mission),focus,btrim(applicant_strengths),true,true,normalized_phone,CASE WHEN normalized_phone IS NOT NULL THEN now() ELSE NULL END) ON CONFLICT(email) DO NOTHING;
 RETURN true;
END $function$;
REVOKE ALL ON FUNCTION portal_onboarding_private.submit_expanded_request_phone(text,text,text,text,text,text,text,text,boolean,boolean,text,text,boolean) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION portal_onboarding_private.submit_expanded_request_phone(text,text,text,text,text,text,text,text,boolean,boolean,text,text,boolean) TO anon,authenticated;
CREATE FUNCTION public.submit_ambassador_expanded_request_phone(
 applicant_email text,applicant_name text,applicant_social_url text,applicant_location text,
 applicant_motivation text,applicant_mission text,applicant_niche text,applicant_strengths text,
 applicant_agreed boolean,applicant_adult boolean,website text,applicant_phone text,applicant_phone_consent boolean
) RETURNS boolean LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$
 SELECT portal_onboarding_private.submit_expanded_request_phone(applicant_email,applicant_name,applicant_social_url,applicant_location,applicant_motivation,applicant_mission,applicant_niche,applicant_strengths,applicant_agreed,applicant_adult,website,applicant_phone,applicant_phone_consent)
$$;
REVOKE ALL ON FUNCTION public.submit_ambassador_expanded_request_phone(text,text,text,text,text,text,text,text,boolean,boolean,text,text,boolean) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.submit_ambassador_expanded_request_phone(text,text,text,text,text,text,text,text,boolean,boolean,text,text,boolean) TO anon,authenticated;
-- Phone is self-reported, not verified; no SMS service, marketing, or automatic contact is configured.
