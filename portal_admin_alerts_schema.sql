-- Apply after portal_application_first_schema.sql and portal_monthly_reminders_schema.sql. Requires the separately provisioned scoped sending credential in Vault and private test account exclusions. Run the cron statements only after verifying the email recipient and testing.

CREATE SCHEMA IF NOT EXISTS portal_admin_alerts_private;
REVOKE ALL ON SCHEMA portal_admin_alerts_private FROM PUBLIC,anon,authenticated,service_role;
CREATE TABLE portal_admin_alerts_private.batches(
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 created_at timestamptz NOT NULL DEFAULT now(),
 attempted_at timestamptz,
 status text NOT NULL DEFAULT 'queued' CHECK(status IN ('queued','accepted','rejected','uncertain','skipped')),
 applications integer NOT NULL DEFAULT 0 CHECK(applications>=0),
 content integer NOT NULL DEFAULT 0 CHECK(content>=0),
 provider_status integer,
 provider_id text
);
CREATE TABLE portal_admin_alerts_private.items(
 kind text NOT NULL CHECK(kind IN ('application','content')),
 source_id text NOT NULL,
 batch_id uuid NOT NULL REFERENCES portal_admin_alerts_private.batches(id) ON DELETE CASCADE,
 PRIMARY KEY(kind,source_id)
);
CREATE INDEX alert_batch_items_lookup ON portal_admin_alerts_private.items(batch_id);
CREATE INDEX alert_batches_status_created ON portal_admin_alerts_private.batches(status,created_at);
CREATE FUNCTION portal_admin_alerts_private.pending_items(as_of timestamptz)
RETURNS TABLE(kind text,source_id text) LANGUAGE sql STABLE SET search_path='' AS $$
 SELECT 'application'::text,r.id::text
 FROM public.ambassador_requests r
 WHERE r.status='pending' AND r.created_at>=timestamptz '2027-01-01 00:00:00-08' AND r.created_at<=as_of
 AND NOT EXISTS(SELECT 1 FROM auth.users u JOIN portal_reminders_private.test_accounts t ON t.user_id=u.id AND t.excluded WHERE lower(u.email)=r.email)
 UNION ALL
 SELECT 'content'::text,c.id::text
 FROM public.ambassador_content c JOIN public.profiles p ON p.id=c.user_id
 WHERE p.role='ambassador' AND p.status='approved' AND c.review_status='pending' AND c.created_at>=timestamptz '2027-01-01 00:00:00-08' AND c.created_at<=as_of
 AND NOT EXISTS(SELECT 1 FROM portal_reminders_private.test_accounts t WHERE t.user_id=p.id AND t.excluded)
$$;
CREATE FUNCTION portal_admin_alerts_private.queue_alerts(as_of timestamptz DEFAULT now())
RETURNS text LANGUAGE plpgsql SET search_path='' AS $$
DECLARE selected_batch uuid; new_count integer;
BEGIN
 IF as_of<timestamptz '2027-01-01 00:00:00-08' THEN RETURN 'prelaunch'; END IF;
 IF NOT pg_try_advisory_xact_lock(713998322) THEN RETURN 'busy'; END IF;
 IF NOT EXISTS(SELECT 1 FROM portal_admin_alerts_private.pending_items(as_of) p WHERE NOT EXISTS(SELECT 1 FROM portal_admin_alerts_private.items i WHERE i.kind=p.kind AND i.source_id=p.source_id)) THEN RETURN 'no_new_items'; END IF;
 SELECT b.id INTO selected_batch FROM portal_admin_alerts_private.batches b WHERE b.status='queued' ORDER BY b.created_at LIMIT 1;
 IF selected_batch IS NULL THEN INSERT INTO portal_admin_alerts_private.batches DEFAULT VALUES RETURNING id INTO selected_batch; END IF;
 INSERT INTO portal_admin_alerts_private.items(kind,source_id,batch_id)
 SELECT p.kind,p.source_id,selected_batch FROM portal_admin_alerts_private.pending_items(as_of) p
 WHERE NOT EXISTS(SELECT 1 FROM portal_admin_alerts_private.items i WHERE i.kind=p.kind AND i.source_id=p.source_id)
 ON CONFLICT DO NOTHING;
 GET DIAGNOSTICS new_count=ROW_COUNT;
 RETURN 'queued '||new_count::text;
END $$;
CREATE FUNCTION portal_admin_alerts_private.payload(recipient text, application_count integer, content_count integer)
RETURNS jsonb LANGUAGE sql IMMUTABLE SET search_path='' AS $$
 SELECT jsonb_build_object('from','Unlikely Angel Brand <noreply@auth.unlikelyangelbrand.com>',
 'to',jsonb_build_array(recipient),'reply_to','info@unlikelyangelbrand.com','subject','New Ambassador Portal activity',
 'text',format(E'You have %s new application%s and %s new content submission%s awaiting review.\n\nOpen Administrator Portal: https://unlikelyangelbrand.com/ambassador-admin.html\n\nUnlikely Angel Brand',application_count,CASE WHEN application_count=1 THEN '' ELSE 's' END,content_count,CASE WHEN content_count=1 THEN '' ELSE 's' END))
$$;
CREATE FUNCTION portal_admin_alerts_private.dispatch_alert()
RETURNS text LANGUAGE plpgsql SET search_path='' AS $$
DECLARE selected_batch uuid; local_today date:=(now() AT TIME ZONE 'America/Los_Angeles')::date;
 application_count integer; content_count integer; send_key text; reply extensions.http_response; provider_email_id text;
BEGIN
 IF now()<timestamptz '2027-01-01 00:00:00-08' THEN RETURN 'prelaunch'; END IF;
 IF NOT pg_try_advisory_xact_lock(713998322) THEN RETURN 'busy'; END IF;
 IF NOT EXISTS(SELECT 1 FROM public.profiles p JOIN auth.users u ON u.id=p.id WHERE p.role='administrator' AND p.status='approved' AND u.email_confirmed_at IS NOT NULL AND lower(u.email)='info@unlikelyangelbrand.com') THEN RETURN 'brand_admin_unavailable'; END IF;
 IF (SELECT count(*) FROM portal_admin_alerts_private.batches b WHERE (b.attempted_at AT TIME ZONE 'America/Los_Angeles')::date=local_today)>=12 THEN RETURN 'daily_safety_cap'; END IF;
 SELECT b.id INTO selected_batch FROM portal_admin_alerts_private.batches b WHERE b.status='queued' ORDER BY b.created_at LIMIT 1 FOR UPDATE;
 IF selected_batch IS NULL THEN RETURN 'no_queued_alert'; END IF;
 SELECT count(*) FILTER(WHERE i.kind='application'),count(*) FILTER(WHERE i.kind='content') INTO application_count,content_count
 FROM portal_admin_alerts_private.items i JOIN portal_admin_alerts_private.pending_items(now()) p ON p.kind=i.kind AND p.source_id=i.source_id WHERE i.batch_id=selected_batch;
 IF application_count+content_count=0 THEN UPDATE portal_admin_alerts_private.batches SET status='skipped' WHERE id=selected_batch; RETURN 'already_reviewed'; END IF;
 SELECT decrypted_secret INTO send_key FROM vault.decrypted_secrets WHERE name='ua_monthly_reminder_resend';
 IF send_key IS NULL OR length(send_key)<20 THEN RAISE EXCEPTION 'Portal notification credential unavailable'; END IF;
 UPDATE portal_admin_alerts_private.batches SET attempted_at=now(),applications=application_count,content=content_count WHERE id=selected_batch;
 BEGIN
  SELECT * INTO reply FROM extensions.http(ROW('POST','https://api.resend.com/emails',
  ARRAY[extensions.http_header('Authorization','Bearer '||send_key),extensions.http_header('Idempotency-Key','ua-admin-alert/'||selected_batch::text)],'application/json',
  portal_admin_alerts_private.payload('info@unlikelyangelbrand.com',application_count,content_count)::text)::extensions.http_request);
  IF reply.status BETWEEN 200 AND 299 THEN
   BEGIN provider_email_id:=reply.content::jsonb->>'id'; EXCEPTION WHEN OTHERS THEN provider_email_id:=NULL; END;
   UPDATE portal_admin_alerts_private.batches SET status='accepted',provider_status=reply.status,provider_id=provider_email_id WHERE id=selected_batch;
   RETURN 'accepted';
  ELSE
   UPDATE portal_admin_alerts_private.batches SET status='rejected',provider_status=reply.status WHERE id=selected_batch;
   RETURN 'provider_rejected';
  END IF;
 EXCEPTION WHEN OTHERS THEN
  UPDATE portal_admin_alerts_private.batches SET status='uncertain' WHERE id=selected_batch;
  RETURN 'delivery_uncertain';
 END;
END $$;
REVOKE ALL ON ALL TABLES IN SCHEMA portal_admin_alerts_private FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA portal_admin_alerts_private FROM PUBLIC,anon,authenticated,service_role;
-- SELECT cron.schedule('ua-admin-alert-queue','*/15 * * * *',$job$SELECT portal_admin_alerts_private.queue_alerts();$job$);
-- SELECT cron.schedule('ua-admin-alert-dispatch','1,16,31,46 * * * *',$job$SELECT portal_admin_alerts_private.dispatch_alert();$job$);
