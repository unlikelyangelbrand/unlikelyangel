-- Apply after portal_early_application_intake.sql. Retain legacy handles and intake workflow while new submissions require a public https profile link.

ALTER TABLE public.ambassador_requests ADD COLUMN social_profile_url text CHECK (social_profile_url IS NULL OR (char_length(social_profile_url) BETWEEN 10 AND 500 AND social_profile_url ~ '^https://[A-Za-z0-9.-]+\.[A-Za-z0-9.-]+([/?#][^[:space:]]*)?$'));
CREATE OR REPLACE FUNCTION portal_onboarding_private.submit_request(applicant_email text, applicant_name text, applicant_instagram text, applicant_location text,applicant_motivation text, applicant_agreed boolean, applicant_adult boolean, website text)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE normalized_email text:=lower(btrim(coalesce(applicant_email,'')));
 profile_value text:=btrim(coalesce(applicant_instagram,''));
 is_link boolean:=profile_value ~ '^https://[A-Za-z0-9.-]+\.[A-Za-z0-9.-]+([/?#][^[:space:]]*)?$';
BEGIN
 IF coalesce(website,'')<>'' THEN RETURN true; END IF;
 IF char_length(normalized_email) NOT BETWEEN 5 AND 254
 OR normalized_email !~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$'
 OR char_length(btrim(coalesce(applicant_name,''))) NOT BETWEEN 1 AND 100
 OR NOT ((is_link AND char_length(profile_value) BETWEEN 10 AND 500) OR (NOT is_link AND char_length(profile_value) BETWEEN 1 AND 80 AND profile_value !~ '://'))
 OR char_length(btrim(coalesce(applicant_location,''))) NOT BETWEEN 1 AND 120
 OR char_length(btrim(coalesce(applicant_motivation,''))) NOT BETWEEN 20 AND 1500
 OR applicant_agreed IS DISTINCT FROM true OR applicant_adult IS DISTINCT FROM true THEN RAISE EXCEPTION 'Complete all required application fields.'; END IF;
 IF EXISTS (SELECT 1 FROM auth.users WHERE lower(email)=normalized_email) OR EXISTS (SELECT 1 FROM public.ambassador_requests WHERE email=normalized_email) THEN RETURN true; END IF;
 PERFORM pg_advisory_xact_lock(712657902);
 IF (SELECT count(*) FROM public.ambassador_requests WHERE created_at>now()-interval '10 minutes')>=30 THEN RAISE EXCEPTION 'Too many applications right now. Please try again shortly.'; END IF;
 INSERT INTO public.ambassador_requests(email,full_name,instagram_handle,social_profile_url,location,motivation,agreed,adult_attested)
 VALUES(normalized_email,btrim(applicant_name),CASE WHEN is_link THEN 'Social profile link provided' ELSE profile_value END,CASE WHEN is_link THEN profile_value ELSE NULL END,btrim(applicant_location),btrim(applicant_motivation),true,true)
 ON CONFLICT (email) DO NOTHING;
 RETURN true;
END $$;
CREATE FUNCTION public.submit_ambassador_social_request(applicant_email text, applicant_name text, applicant_social_url text, applicant_location text,applicant_motivation text, applicant_agreed boolean, applicant_adult boolean, website text)
RETURNS boolean LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
BEGIN
 IF coalesce(website,'')<>'' THEN RETURN true; END IF;
 IF char_length(btrim(coalesce(applicant_social_url,''))) NOT BETWEEN 10 AND 500 OR btrim(applicant_social_url) !~ '^https://[A-Za-z0-9.-]+\.[A-Za-z0-9.-]+([/?#][^[:space:]]*)?$' THEN RAISE EXCEPTION 'Provide a valid https social profile link.'; END IF;
 RETURN portal_onboarding_private.submit_request(applicant_email,applicant_name,applicant_social_url,applicant_location,applicant_motivation,applicant_agreed,applicant_adult,website);
END $$;
REVOKE ALL ON FUNCTION public.submit_ambassador_social_request(text,text,text,text,text,boolean,boolean,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.submit_ambassador_social_request(text,text,text,text,text,boolean,boolean,text) TO anon,authenticated;
