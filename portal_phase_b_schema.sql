-- Phase B: ambassador portal. Review and apply in Supabase before publishing frontend.
-- All records are private to approved owners or an approved administrator.
CREATE TABLE public.ambassador_applications (
  user_id uuid PRIMARY KEY REFERENCES public.profiles(id) ON DELETE CASCADE,
  instagram_handle text NOT NULL CHECK (char_length(btrim(instagram_handle)) BETWEEN 1 AND 80),
  location text NOT NULL CHECK (char_length(btrim(location)) BETWEEN 1 AND 120),
  motivation text NOT NULL CHECK (char_length(btrim(motivation)) BETWEEN 20 AND 1500),
  agreed boolean NOT NULL CHECK (agreed IS TRUE),
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE public.ambassador_content (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  kind text NOT NULL CHECK (kind IN ('feed','story')),
  content_url text NOT NULL CHECK (char_length(content_url) BETWEEN 9 AND 1000 AND content_url ~ '^https://[^[:space:]]+$'),
  published_on date NOT NULL,
  review_status text NOT NULL DEFAULT 'pending' CHECK (review_status IN ('pending','approved','rejected')),
  review_note text CHECK (review_note IS NULL OR char_length(review_note)<=500),
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE public.ambassador_commissions (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  order_ref text NOT NULL CHECK (char_length(btrim(order_ref)) BETWEEN 1 AND 80),
  eligible_cents integer NOT NULL CHECK (eligible_cents BETWEEN 1 AND 10000000),
  commission_cents integer GENERATED ALWAYS AS ((eligible_cents + 5) / 10) STORED,
  ordered_on date NOT NULL,
  payment_status text NOT NULL DEFAULT 'pending' CHECK (payment_status IN ('pending','paid','void')),
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX ambassador_commissions_order_ref_unique ON public.ambassador_commissions (lower(btrim(order_ref)));
CREATE TABLE public.ambassador_rewards (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  item text NOT NULL CHECK (item IN ('tote','hat','shirt','hoodie')),
  reason text NOT NULL CHECK (char_length(btrim(reason)) BETWEEN 1 AND 250),
  reward_status text NOT NULL DEFAULT 'pending' CHECK (reward_status IN ('pending','fulfilled')),
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX ambassador_content_owner_idx ON public.ambassador_content (user_id,created_at DESC);
CREATE INDEX ambassador_commissions_owner_idx ON public.ambassador_commissions (user_id,created_at DESC);
CREATE INDEX ambassador_rewards_owner_idx ON public.ambassador_rewards (user_id,created_at DESC);

ALTER TABLE public.ambassador_applications ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.ambassador_content ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.ambassador_commissions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.ambassador_rewards ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.ambassador_applications, public.ambassador_content, public.ambassador_commissions, public.ambassador_rewards FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.ambassador_applications, public.ambassador_content, public.ambassador_commissions, public.ambassador_rewards TO authenticated;
GRANT INSERT (user_id,instagram_handle,location,motivation,agreed) ON public.ambassador_applications TO authenticated;
GRANT INSERT (user_id,kind,content_url,published_on) ON public.ambassador_content TO authenticated;
GRANT UPDATE (review_status,review_note) ON public.ambassador_content TO authenticated;
GRANT INSERT (user_id,order_ref,eligible_cents,ordered_on) ON public.ambassador_commissions TO authenticated;
GRANT UPDATE (payment_status) ON public.ambassador_commissions TO authenticated;
GRANT INSERT (user_id,item,reason) ON public.ambassador_rewards TO authenticated;
GRANT UPDATE (reward_status) ON public.ambassador_rewards TO authenticated;

CREATE POLICY application_read ON public.ambassador_applications FOR SELECT TO authenticated USING (
  (SELECT public.is_active_administrator()) OR
  (user_id=(SELECT auth.uid()) AND EXISTS (SELECT 1 FROM public.profiles p WHERE p.id=(SELECT auth.uid()) AND p.role='ambassador' AND p.status IN ('pending','approved')))
);
CREATE POLICY application_insert ON public.ambassador_applications FOR INSERT TO authenticated WITH CHECK (
  now() >= timestamptz '2027-01-01 00:00:00-08'
  AND user_id=(SELECT auth.uid()) AND agreed
  AND EXISTS (SELECT 1 FROM public.profiles p WHERE p.id=(SELECT auth.uid()) AND p.role='ambassador' AND p.status='pending')
);
CREATE POLICY content_read ON public.ambassador_content FOR SELECT TO authenticated USING (
  (SELECT public.is_active_administrator()) OR
  (user_id=(SELECT auth.uid()) AND EXISTS (SELECT 1 FROM public.profiles p WHERE p.id=(SELECT auth.uid()) AND p.role='ambassador' AND p.status='approved'))
);
CREATE POLICY content_submit ON public.ambassador_content FOR INSERT TO authenticated WITH CHECK (
  user_id=(SELECT auth.uid()) AND review_status='pending' AND review_note IS NULL
  AND published_on <= (now() AT TIME ZONE 'America/Los_Angeles')::date
  AND EXISTS (SELECT 1 FROM public.profiles p WHERE p.id=(SELECT auth.uid()) AND p.role='ambassador' AND p.status='approved')
);
CREATE POLICY content_review ON public.ambassador_content FOR UPDATE TO authenticated
USING ((SELECT public.is_active_administrator())) WITH CHECK ((SELECT public.is_active_administrator()));
CREATE POLICY commission_read ON public.ambassador_commissions FOR SELECT TO authenticated USING (
  (SELECT public.is_active_administrator()) OR
  (user_id=(SELECT auth.uid()) AND EXISTS (SELECT 1 FROM public.profiles p WHERE p.id=(SELECT auth.uid()) AND p.role='ambassador' AND p.status='approved'))
);
CREATE POLICY commission_record ON public.ambassador_commissions FOR INSERT TO authenticated WITH CHECK (
  (SELECT public.is_active_administrator()) AND payment_status='pending'
  AND ordered_on <= (now() AT TIME ZONE 'America/Los_Angeles')::date
  AND EXISTS (SELECT 1 FROM public.profiles p WHERE p.id=user_id AND p.role='ambassador' AND p.status='approved')
);
CREATE POLICY commission_update ON public.ambassador_commissions FOR UPDATE TO authenticated
USING ((SELECT public.is_active_administrator()) AND payment_status='pending')
WITH CHECK ((SELECT public.is_active_administrator()) AND payment_status IN ('paid','void'));
CREATE POLICY reward_read ON public.ambassador_rewards FOR SELECT TO authenticated USING (
  (SELECT public.is_active_administrator()) OR
  (user_id=(SELECT auth.uid()) AND EXISTS (SELECT 1 FROM public.profiles p WHERE p.id=(SELECT auth.uid()) AND p.role='ambassador' AND p.status='approved'))
);
CREATE POLICY reward_grant ON public.ambassador_rewards FOR INSERT TO authenticated WITH CHECK (
  (SELECT public.is_active_administrator()) AND reward_status='pending'
  AND EXISTS (SELECT 1 FROM public.profiles p WHERE p.id=user_id AND p.role='ambassador' AND p.status='approved')
);
CREATE POLICY reward_fulfill ON public.ambassador_rewards FOR UPDATE TO authenticated
USING ((SELECT public.is_active_administrator()) AND reward_status='pending')
WITH CHECK ((SELECT public.is_active_administrator()) AND reward_status='fulfilled');
