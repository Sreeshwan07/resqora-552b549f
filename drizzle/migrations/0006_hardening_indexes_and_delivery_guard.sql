CREATE INDEX IF NOT EXISTS emergency_events_user_idx ON public.emergency_events (user_id, created_at DESC);
CREATE INDEX IF NOT EXISTS guardian_notes_session_idx ON public.guardian_notes (guardian_session_id);
CREATE INDEX IF NOT EXISTS guardian_notes_emergency_idx ON public.guardian_notes (emergency_id);
CREATE INDEX IF NOT EXISTS guardian_sessions_contact_idx ON public.guardian_sessions (guardian_contact_id);
CREATE INDEX IF NOT EXISTS incident_assignments_resource_idx ON public.incident_assignments (resource_id);
CREATE INDEX IF NOT EXISTS medai_messages_user_idx ON public.medai_messages (user_id);
CREATE INDEX IF NOT EXISTS response_resources_assigned_emergency_idx ON public.response_resources (assigned_emergency_id);
CREATE INDEX IF NOT EXISTS response_resources_responder_idx ON public.response_resources (responder_user_id);
CREATE INDEX IF NOT EXISTS safe_journeys_guardian_contact_idx ON public.safe_journeys (guardian_contact_id);
CREATE INDEX IF NOT EXISTS safe_journeys_emergency_idx ON public.safe_journeys (emergency_id);
CREATE INDEX IF NOT EXISTS safety_checkins_emergency_idx ON public.safety_checkins (emergency_id);
CREATE INDEX IF NOT EXISTS safety_circle_members_contact_idx ON public.safety_circle_members (contact_id);
CREATE INDEX IF NOT EXISTS sms_webhook_events_emergency_idx ON public.sms_webhook_events (emergency_id);
CREATE INDEX IF NOT EXISTS volunteer_incident_matches_volunteer_idx ON public.volunteer_incident_matches (volunteer_id);
CREATE INDEX IF NOT EXISTS emergency_alert_deliveries_provider_msg_idx ON public.emergency_alert_deliveries (provider_message_id) WHERE provider_message_id IS NOT NULL;

ALTER FUNCTION public.safe_journey_live_statuses() SET search_path = public;
ALTER FUNCTION public.safe_journey_can_transition(text, text) SET search_path = public;

CREATE OR REPLACE FUNCTION public.guard_email_delivery_writes()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
BEGIN
  IF coalesce(auth.role(), '') = 'service_role' OR current_user IN ('postgres','supabase_admin') THEN
    RETURN COALESCE(NEW, OLD);
  END IF;
  IF TG_OP = 'INSERT' AND NEW.channel = 'email' THEN
    RAISE EXCEPTION 'Email notifications are created by the server only' USING ERRCODE = '42501';
  END IF;
  IF TG_OP = 'UPDATE' AND (OLD.channel = 'email' OR NEW.channel = 'email') THEN
    RAISE EXCEPTION 'Email notifications are updated by the server only' USING ERRCODE = '42501';
  END IF;
  IF TG_OP = 'DELETE' AND OLD.channel = 'email' THEN
    RAISE EXCEPTION 'Email notifications cannot be deleted' USING ERRCODE = '42501';
  END IF;
  -- "delivered" needs a verified provider receipt, which only the server holds.
  IF TG_OP = 'INSERT' AND NEW.status = 'delivered' THEN
    RAISE EXCEPTION 'Delivery can only be confirmed by the server' USING ERRCODE = '42501';
  END IF;
  IF TG_OP = 'UPDATE' AND NEW.status = 'delivered' AND OLD.status IS DISTINCT FROM 'delivered' THEN
    RAISE EXCEPTION 'Delivery can only be confirmed by the server' USING ERRCODE = '42501';
  END IF;
  RETURN COALESCE(NEW, OLD);
END $function$;