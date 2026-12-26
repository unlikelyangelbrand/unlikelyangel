-- Application-first onboarding. Existing accounts and historical applications are unchanged.
CREATE TABLE public.ambassador_requests (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  email text NOT NULL UNIQUE CHECK (email=lower(btrim(email)) AND char_length(email) BETWEEN 5 AND 254),
  full_name text NOT NULL CHECK (char_length(btrim(full_name)) BETWEEN 1 AND 100),
  instagram_handle text NOT NULL CHECK (char_length(btrim(instagram_handle)) BETWEEN 1 AND 80),
  location text NOT NULL CHECK (char_length(btrim(location)) BETWEEN 1 AND 120),
  motivation text NOT NULL CHECK (char_length(btrim(motivation)) BETWEEN 20 AND 1500),
  agreed boolean NOT NULL CHECK (agreed IS TRUE),
  adult_attested boolean NOT NULL CHECK (adult_attested IS TRUE),
  status text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','approved','declined')),
  created_at timestamptz NOT NULL DEFAULT now(),
  reviewed_at timestamptz,
  invite_sent_at timestamptz,
  invite_claimed_at timestamptz
);
CREATE INDEX ambassador_requests_status_created_idx ON public.ambassador_requests(status,created_at DESC);
ALTER TABLE public.ambassador_requests ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.ambassador_requests FROM PUBLIC,anon,authenticated;
GRANT SELECT ON public.ambassador_requests TO authenticated;
GRANT SELECT,UPDATE ON public.ambassador_requests TO service_role;
CREATE POLICY admin_read_requests ON public.ambassador_requests FOR SELECT TO authenticated USING ((SELECT public.is_active_administrator()));

CREATE SCHEMA portal_onboarding_private;
REVOKE ALL ON SCHEMA portal_onboarding_private FROM PUBLIC,anon,authenticated;
GRANT USAGE ON SCHEMA portal_onboarding_private TO anon,authenticated,supabase_auth_admin;
CREATE FUNCTION portal_onboarding_private.submit_request(
  applicant_email text, applicant_name text, applicant_instagram text, applicant_location text,
  applicant_motivation text, applicant_agreed boolean, applicant_adult boolean, website text
) RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE normalized_email text:=lower(btrim(coalesce(applicant_email,'')));
BEGIN
  IF now()<timestamptz '2027-01-01 00:00:00-08' THEN
    RAISE EXCEPTION 'Applications are not open yet.';
  END IF;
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
REVOKE ALL ON FUNCTION portal_onboarding_private.submit_request(text,text,text,text,text,boolean,boolean,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION portal_onboarding_private.submit_request(text,text,text,text,text,boolean,boolean,text) TO anon,authenticated;
CREATE FUNCTION public.submit_ambassador_request(
  applicant_email text, applicant_name text, applicant_instagram text, applicant_location text,
  applicant_motivation text, applicant_agreed boolean, applicant_adult boolean, website text
) RETURNS boolean LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$
SELECT portal_onboarding_private.submit_request(applicant_email,applicant_name,applicant_instagram,applicant_location,applicant_motivation,applicant_agreed,applicant_adult,website);
$$;
REVOKE ALL ON FUNCTION public.submit_ambassador_request(text,text,text,text,text,boolean,boolean,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.submit_ambassador_request(text,text,text,text,text,boolean,boolean,text) TO anon,authenticated;
-- Only a previously approved application may create a new auth user after launch.
CREATE FUNCTION portal_onboarding_private.approved_signup_email(candidate text)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$
SELECT now()>=timestamptz '2027-01-01 00:00:00-08' AND EXISTS(
SELECT 1 FROM public.ambassador_requests WHERE email=lower(btrim(candidate)) AND status='approved');
$$;
REVOKE ALL ON FUNCTION portal_onboarding_private.approved_signup_email(text) FROM PUBLIC,anon,authenticated,supabase_auth_admin;
GRANT EXECUTE ON FUNCTION portal_onboarding_private.approved_signup_email(text) TO supabase_auth_admin;
CREATE OR REPLACE FUNCTION public.ua_launch_signup_gate(event jsonb)
RETURNS jsonb LANGUAGE sql STABLE SECURITY INVOKER SET search_path='' AS $$
SELECT CASE WHEN portal_onboarding_private.approved_signup_email(event->'user'->>'email')
  THEN '{}'::jsonb
  ELSE jsonb_build_object('error',jsonb_build_object('http_code',403,'message','Apply first and wait for your approved account invitation.')) END;
$$;
REVOKE ALL ON FUNCTION public.ua_launch_signup_gate(jsonb) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.ua_launch_signup_gate(jsonb) TO supabase_auth_admin;
-- New profiles stay pending until verified account activation and agreement acceptance.
CREATE OR REPLACE FUNCTION public.handle_new_user_profile()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE approved_request public.ambassador_requests%ROWTYPE;
BEGIN
  SELECT * INTO approved_request FROM public.ambassador_requests WHERE email=lower(NEW.email) AND status='approved';
  INSERT INTO public.profiles(id,email,full_name,role,status)
    VALUES(NEW.id,NEW.email,COALESCE(approved_request.full_name,NEW.raw_user_meta_data->>'full_name',''),
      'ambassador'::public.portal_role,
      'pending'::public.account_status)
    ON CONFLICT(id) DO NOTHING;
  RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.handle_new_user_profile() FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.handle_new_user_profile() TO supabase_auth_admin,service_role;
-- Verified invited account remains pending until password setup and agreement acceptance.
CREATE TABLE public.ambassador_agreement_acceptances (
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  agreement_version text NOT NULL CHECK (char_length(agreement_version) BETWEEN 1 AND 80),
  accepted_at timestamptz NOT NULL DEFAULT now(),
  agreement_path text NOT NULL,
  agreement_git_blob_sha text NOT NULL CHECK (char_length(agreement_git_blob_sha)=40),
  PRIMARY KEY(user_id,agreement_version)
);
ALTER TABLE public.ambassador_agreement_acceptances ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.ambassador_agreement_acceptances FROM PUBLIC,anon,authenticated;
GRANT SELECT ON public.ambassador_agreement_acceptances TO authenticated;
GRANT SELECT,INSERT ON public.ambassador_agreement_acceptances TO service_role;
CREATE POLICY read_agreement_acceptance ON public.ambassador_agreement_acceptances FOR SELECT TO authenticated
USING ((SELECT public.is_active_administrator()) OR user_id=(SELECT auth.uid()));

CREATE FUNCTION portal_onboarding_private.invitation_activation_status()
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$
SELECT coalesce((
 SELECT jsonb_build_object('eligible',true,'password_set',coalesce(u.encrypted_password,'')<>'')
 FROM auth.users u JOIN public.profiles p ON p.id=u.id
 JOIN public.ambassador_requests r ON r.email=lower(u.email)
 WHERE u.id=(SELECT auth.uid()) AND u.email_confirmed_at IS NOT NULL
 AND p.role='ambassador' AND p.status='pending' AND r.status='approved'
),jsonb_build_object('eligible',false,'password_set',false));
$$;
REVOKE ALL ON FUNCTION portal_onboarding_private.invitation_activation_status() FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION portal_onboarding_private.invitation_activation_status() TO authenticated;
CREATE FUNCTION public.ambassador_activation_status()
RETURNS jsonb LANGUAGE sql STABLE SECURITY INVOKER SET search_path='' AS $$
SELECT portal_onboarding_private.invitation_activation_status();
$$;
REVOKE ALL ON FUNCTION public.ambassador_activation_status() FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.ambassador_activation_status() TO authenticated;
-- Called only from the Edge Function after verifying the signed-in user and checkbox.
CREATE FUNCTION public.complete_ambassador_activation(target_user uuid,accepted_version text)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE current_profile public.profiles%ROWTYPE;
BEGIN
 IF accepted_version <> '2027-v1' THEN RAISE EXCEPTION 'Agreement version changed. Please reload and read the current agreement.'; END IF;
 SELECT p.* INTO current_profile FROM public.profiles p JOIN auth.users u ON u.id=p.id
 JOIN public.ambassador_requests r ON r.email=lower(u.email)
 WHERE p.id=target_user AND p.role='ambassador' AND p.status IN ('pending','approved')
 AND u.email_confirmed_at IS NOT NULL AND coalesce(u.encrypted_password,'')<>'' AND r.status='approved'
 FOR UPDATE OF p;
 IF current_profile.id IS NULL THEN RAISE EXCEPTION 'Complete verified account setup first.'; END IF;
 IF current_profile.status='approved' THEN
   IF EXISTS(SELECT 1 FROM public.ambassador_agreement_acceptances WHERE user_id=target_user AND agreement_version=accepted_version) THEN RETURN true; END IF;
   RAISE EXCEPTION 'Account is already active without this activation record.';
 END IF;
 INSERT INTO public.ambassador_agreement_acceptances(user_id,agreement_version,agreement_path,agreement_git_blob_sha)
 VALUES(target_user,accepted_version,'ambassador-agreement-2027-v1.html','26028a403352fdc35b515a72628298345160c99f') ON CONFLICT DO NOTHING;
 UPDATE public.profiles SET status='approved',updated_at=now() WHERE id=target_user AND status='pending';
 RETURN true;
END $$;
REVOKE ALL ON FUNCTION public.complete_ambassador_activation(uuid,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.complete_ambassador_activation(uuid,text) TO service_role;
-- Prevent manual profile approval from bypassing required agreement acceptance.
CREATE FUNCTION public.require_application_agreement()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
  IF NEW.role='ambassador' AND NEW.status='approved' AND EXISTS(
     SELECT 1 FROM auth.users u JOIN public.ambassador_requests r ON r.email=lower(u.email)
     WHERE u.id=NEW.id AND r.status='approved')
    AND NOT EXISTS(SELECT 1 FROM public.ambassador_agreement_acceptances a WHERE a.user_id=NEW.id AND a.agreement_version='2027-v1')
  THEN RAISE EXCEPTION 'The approved applicant must activate and accept the current agreement first.'; END IF;
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.require_application_agreement() FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.require_application_agreement() TO service_role,supabase_auth_admin;
CREATE TRIGGER require_application_agreement_before_profile_change BEFORE INSERT OR UPDATE ON public.profiles
FOR EACH ROW EXECUTE FUNCTION public.require_application_agreement();
-- Retire temporary test exception without deleting any account or application.
ALTER POLICY application_insert ON public.ambassador_applications WITH CHECK (
  now()>=timestamptz '2027-01-01 00:00:00-08' AND user_id=(SELECT auth.uid()) AND agreed
  AND EXISTS (SELECT 1 FROM public.profiles p WHERE p.id=(SELECT auth.uid()) AND p.role='ambassador' AND p.status='pending')
);
CREATE OR REPLACE FUNCTION public.prelaunch_application_access(candidate_email text)
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER SET search_path='' AS $$ SELECT false; $$;
CREATE OR REPLACE FUNCTION portal_test_private.prelaunch_application_access(candidate_email text)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$ SELECT false; $$;
