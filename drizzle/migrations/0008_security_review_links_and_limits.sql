-- 1. Tracking / guardian links must not outlive the emergency they belong to.
CREATE OR REPLACE FUNCTION public.expire_links_on_emergency_close()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $fn$
BEGIN
  IF NEW.status::text IN ('resolved', 'cancelled')
     AND OLD.status::text NOT IN ('resolved', 'cancelled') THEN
    UPDATE public.share_links
       SET expires_at = now() + interval '24 hours'
     WHERE emergency_id = NEW.id AND active = true
       AND (expires_at IS NULL OR expires_at > now() + interval '24 hours');
    UPDATE public.guardian_sessions
       SET expires_at = now() + interval '24 hours'
     WHERE emergency_id = NEW.id AND active = true
       AND (expires_at IS NULL OR expires_at > now() + interval '24 hours');
  END IF;
  RETURN NEW;
END;
$fn$;

REVOKE EXECUTE ON FUNCTION public.expire_links_on_emergency_close() FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE TRIGGER emergencies_expire_links
AFTER UPDATE OF status ON public.emergencies
FOR EACH ROW EXECUTE FUNCTION public.expire_links_on_emergency_close();

-- Backfill: links of emergencies that are already closed.
UPDATE public.share_links s
   SET expires_at = COALESCE(e.resolved_at, now()) + interval '24 hours'
  FROM public.emergencies e
 WHERE e.id = s.emergency_id
   AND e.status::text IN ('resolved', 'cancelled')
   AND s.active = true
   AND (s.expires_at IS NULL OR s.expires_at > COALESCE(e.resolved_at, now()) + interval '24 hours');

UPDATE public.guardian_sessions g
   SET expires_at = COALESCE(e.resolved_at, now()) + interval '24 hours'
  FROM public.emergencies e
 WHERE e.id = g.emergency_id
   AND e.status::text IN ('resolved', 'cancelled')
   AND g.active = true
   AND (g.expires_at IS NULL OR g.expires_at > COALESCE(e.resolved_at, now()) + interval '24 hours');

-- 2. Donor phone numbers: per-user hourly cap, counted in a log users cannot edit.
CREATE INDEX IF NOT EXISTS security_events_user_event_created_idx
  ON public.security_events (user_id, event, created_at DESC);

CREATE OR REPLACE FUNCTION public.get_donor_phone(_donor_id uuid)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $fn$
DECLARE
  target public.blood_donors;
  recent int;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;
  SELECT count(*) INTO recent
    FROM public.security_events
   WHERE user_id = auth.uid()
     AND event = 'donor_contact_revealed'
     AND created_at > now() - interval '1 hour';
  IF recent >= 20 THEN
    RAISE EXCEPTION 'Too many donor contacts viewed. Please try again in an hour.';
  END IF;
  SELECT * INTO target FROM public.blood_donors WHERE id = _donor_id AND available = true;
  IF target IS NULL THEN
    RETURN NULL;
  END IF;
  INSERT INTO public.security_events (user_id, event, detail)
  VALUES (auth.uid(), 'donor_contact_revealed', target.id::text);
  INSERT INTO public.activity_logs (user_id, action, detail)
  VALUES (auth.uid(), 'Donor contact revealed', target.full_name || ' (' || target.blood_group || ')');
  RETURN target.phone;
END;
$fn$;

-- 3. Signed-out visitors do not need these helpers.
REVOKE EXECUTE ON FUNCTION public.start_emergency_session(text, text, text) FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION public.safe_journey_can_transition(text, text) FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION public.safe_journey_live_statuses() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.start_emergency_session(text, text, text) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.safe_journey_can_transition(text, text) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.safe_journey_live_statuses() TO authenticated, service_role;