
CREATE SCHEMA IF NOT EXISTS portal_planner_private;
REVOKE ALL ON SCHEMA portal_planner_private FROM PUBLIC,anon,authenticated,service_role;
CREATE TABLE public.ambassador_posting_plan(
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
 planned_on date NOT NULL CHECK(planned_on>=date '2027-01-01' AND planned_on<date '2100-01-01'),
 kind text NOT NULL CHECK(kind IN('feed','story')),
 platform text NOT NULL DEFAULT 'Instagram' CHECK(char_length(btrim(platform)) BETWEEN 1 AND 50),
 idea text NOT NULL DEFAULT '' CHECK(char_length(idea)<=400),
 status text NOT NULL DEFAULT 'planned' CHECK(status IN('planned','done')),
 created_at timestamptz NOT NULL DEFAULT now(),
 updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX ambassador_posting_plan_user_date_idx ON public.ambassador_posting_plan(user_id,planned_on);
CREATE INDEX ambassador_posting_plan_date_idx ON public.ambassador_posting_plan(planned_on);
ALTER TABLE public.ambassador_posting_plan ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.ambassador_posting_plan FROM PUBLIC,anon,authenticated;
GRANT SELECT,INSERT(user_id,planned_on,kind,platform,idea,status),UPDATE(planned_on,kind,platform,idea,status),DELETE ON public.ambassador_posting_plan TO authenticated;
CREATE POLICY planner_admin_read ON public.ambassador_posting_plan FOR SELECT TO authenticated USING((SELECT public.is_active_administrator()));
CREATE POLICY planner_owner_read ON public.ambassador_posting_plan FOR SELECT TO authenticated USING(user_id=(SELECT auth.uid()) AND EXISTS(SELECT 1 FROM public.profiles p WHERE p.id=(SELECT auth.uid()) AND p.role='ambassador' AND p.status='approved'));
CREATE POLICY planner_owner_insert ON public.ambassador_posting_plan FOR INSERT TO authenticated WITH CHECK(user_id=(SELECT auth.uid()) AND EXISTS(SELECT 1 FROM public.profiles p WHERE p.id=(SELECT auth.uid()) AND p.role='ambassador' AND p.status='approved'));
CREATE POLICY planner_owner_update ON public.ambassador_posting_plan FOR UPDATE TO authenticated USING(user_id=(SELECT auth.uid()) AND EXISTS(SELECT 1 FROM public.profiles p WHERE p.id=(SELECT auth.uid()) AND p.role='ambassador' AND p.status='approved')) WITH CHECK(user_id=(SELECT auth.uid()) AND EXISTS(SELECT 1 FROM public.profiles p WHERE p.id=(SELECT auth.uid()) AND p.role='ambassador' AND p.status='approved'));
CREATE POLICY planner_owner_delete ON public.ambassador_posting_plan FOR DELETE TO authenticated USING(user_id=(SELECT auth.uid()) AND EXISTS(SELECT 1 FROM public.profiles p WHERE p.id=(SELECT auth.uid()) AND p.role='ambassador' AND p.status='approved'));
CREATE TABLE public.ambassador_posting_guide(
 id text PRIMARY KEY CHECK(id='2027'),
 title text NOT NULL CHECK(char_length(btrim(title)) BETWEEN 1 AND 100),
 body text NOT NULL CHECK(char_length(btrim(body)) BETWEEN 20 AND 8000),
 updated_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.ambassador_posting_guide ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.ambassador_posting_guide FROM PUBLIC,anon,authenticated;
GRANT SELECT,UPDATE(title,body) ON public.ambassador_posting_guide TO authenticated;
CREATE POLICY guide_admin_member_read ON public.ambassador_posting_guide FOR SELECT TO authenticated USING((SELECT public.is_active_administrator()) OR EXISTS(SELECT 1 FROM public.profiles p WHERE p.id=(SELECT auth.uid()) AND p.role='ambassador' AND p.status='approved'));
CREATE POLICY guide_admin_update ON public.ambassador_posting_guide FOR UPDATE TO authenticated USING((SELECT public.is_active_administrator())) WITH CHECK((SELECT public.is_active_administrator()));
CREATE FUNCTION portal_planner_private.touch_updated_at() RETURNS trigger LANGUAGE plpgsql SET search_path='' AS $$
BEGIN NEW.updated_at=now(); RETURN NEW; END $$;
REVOKE ALL ON FUNCTION portal_planner_private.touch_updated_at() FROM PUBLIC,anon,authenticated,service_role;
CREATE TRIGGER planner_touch BEFORE UPDATE ON public.ambassador_posting_plan FOR EACH ROW EXECUTE FUNCTION portal_planner_private.touch_updated_at();
CREATE TRIGGER guide_touch BEFORE UPDATE ON public.ambassador_posting_guide FOR EACH ROW EXECUTE FUNCTION portal_planner_private.touch_updated_at();
INSERT INTO public.ambassador_posting_guide(id,title,body) VALUES('2027','Your UA content guide',
$guide$OUR MISSION
Fashion is our medium, but human connection is our mission. Be careful who you overlook. They might just be an angel.

YOUR MONTHLY PLAN
Choose dates for 2 feed posts and 4–5 Instagram stories per month. Spread the content throughout the month. Try to schedule at least one feed post in each half of the month. You can customize the dates in your planner. A plan does not count as a submission: submit the completed links or story evidence for review.

MAKE IT AUTHENTIC
Feature actual UA merchandise in your own style. Use clear lighting, show how the piece fits into your real life, and tell a genuine story. No AI-generated promotional content. Keep your posts visible and follow the program agreement.

COLLABORATE AND DISCLOSE
Invite @unlikelyangelbrand as a collaborator on Instagram feed posts. Tag the brand in stories where appropriate. Clearly disclose your relationship with the brand in promotional posts, including compensation or discounts when applicable, and follow platform disclosure requirements.

SPORTS
Feed ideas: game-day outfit featuring UA; before or after practice look; how you style a UA piece for a sporting event.
Story ideas: packing for game day, outfit reveal, UA detail close-up, post-game reflection, team/community shout-out.

BEAUTY & GROOMING
Feed ideas: get-ready-with-me styling UA alongside your hair, makeup or grooming routine; show a finished look with a UA accessory or shirt.
Story ideas: outfit selection, getting ready, accessory details, finished look, personal confidence check-in.

FASHION & STREETWEAR
Feed ideas: style one UA piece two ways; outfit-of-the-day or a short lookbook; fit and texture details.
Story ideas: color palette poll, accessories check, close-up of design, outfit reveal, behind-the-scenes styling.

GYM & FITNESS
Feed ideas: pre- or post-workout outfit featuring actual UA merchandise; gym commute or recovery-day style; how you incorporate UA into your day.
Story ideas: packing your gym bag, outfit check, product detail, training-day reflection, rest-day fit. Don't claim UA garments provide performance, health or protective benefits unless expressly supported.

LIFESTYLE & EVERYDAY CREATORS
Feed ideas: a day-in-my-life featuring UA; coffee, work or weekend outfit; a story about how the brand's message connects to your life.
Story ideas: morning outfit, errands, detail shot, an honest thought on the message, evening recap.

COMMUNITY & MISSION-DRIVEN CREATORS
Feed ideas: share a personal reflection on the brand mission; document a genuine act of community care; show UA merchandise while talking about visibility and respect.
Story ideas: a meaningful quote, a reflection on kindness, an event you are attending, a call to uplift your community, an authentic behind-the-scenes moment. Respect people's dignity and obtain permission before sharing identifiable footage.

OTHER NICHES
Adapt any idea to your own audience, creative skills and personal voice. You do not need to fit a single category.

SUBMIT FOR REVIEW
Paste your completed post link in the ambassador portal and save evidence of temporary stories before they disappear. The five-day reminder is based on actual approved or pending submissions, not planned dates. Approved break months skip that reminder.

EARLY ACCESS
Sneak peeks are for approved ambassadors. Please don't repost or share unreleased product photos before UA publicly announces the release.$guide$);
