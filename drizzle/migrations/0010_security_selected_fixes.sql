-- Approval is enforced by the database, not only by the screens.
CREATE OR REPLACE FUNCTION public.caller_is_approved()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path TO 'public'
AS $fn$
  SELECT auth.uid() IS NOT NULL AND (
    COALESCE((SELECT p.approval_status = 'approved' FROM public.profiles p WHERE p.id = auth.uid()), false)
    OR COALESCE(public.has_role(auth.uid(), 'admin'), false)
  );
$fn$;
REVOKE EXECUTE ON FUNCTION public.caller_is_approved() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.caller_is_approved() TO authenticated, service_role;

-- Owners reach their emergencies only while their account is approved.
DROP POLICY IF EXISTS "Users manage own emergencies" ON public.emergencies;
CREATE POLICY "Approved users read own emergencies" ON public.emergencies
  FOR SELECT TO authenticated
  USING (user_id = (SELECT auth.uid()) AND (SELECT public.caller_is_approved()));
CREATE POLICY "Approved users create own emergencies" ON public.emergencies
  FOR INSERT TO authenticated
  WITH CHECK (user_id = (SELECT auth.uid()) AND (SELECT public.caller_is_approved()));
CREATE POLICY "Approved users update own emergencies" ON public.emergencies
  FOR UPDATE TO authenticated
  USING (user_id = (SELECT auth.uid()) AND (SELECT public.caller_is_approved()))
  WITH CHECK (user_id = (SELECT auth.uid()) AND (SELECT public.caller_is_approved()));
CREATE POLICY "Approved users delete own emergencies" ON public.emergencies
  FOR DELETE TO authenticated
  USING (user_id = (SELECT auth.uid()) AND (SELECT public.caller_is_approved()));

-- Clear message for an unapproved account that tries to start an emergency.
CREATE OR REPLACE FUNCTION public.guard_emergency_requires_approval()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO 'public'
AS $fn$
BEGIN
  IF current_user = 'authenticated' AND NOT public.caller_is_approved() THEN
    RAISE EXCEPTION 'Your account is not approved yet. Call 112 now for emergency help.';
  END IF;
  RETURN NEW;
END; $fn$;
DROP TRIGGER IF EXISTS emergencies_require_approval ON public.emergencies;
CREATE TRIGGER emergencies_require_approval
  BEFORE INSERT ON public.emergencies
  FOR EACH ROW EXECUTE FUNCTION public.guard_emergency_requires_approval();

-- Only coordinators dispatch shared responders.
CREATE OR REPLACE FUNCTION public.dispatch_resource(_emergency_id uuid, _resource_id uuid, _eta_minutes integer DEFAULT NULL::integer, _notes text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  caller uuid := auth.uid();
  em public.emergencies;
  res public.response_resources;
  row public.incident_assignments;
BEGIN
  IF caller IS NULL THEN RAISE EXCEPTION 'Authentication required'; END IF;
  SELECT * INTO em FROM public.emergencies WHERE id = _emergency_id FOR UPDATE;
  IF em.id IS NULL THEN RAISE EXCEPTION 'Incident not found'; END IF;
  IF NOT COALESCE(public.has_role(caller, 'admin'), false) THEN
    RAISE EXCEPTION 'Only a coordinator can send responders to an incident';
  END IF;

  SELECT * INTO res FROM public.response_resources WHERE id = _resource_id AND active = true FOR UPDATE;
  IF res.id IS NULL THEN RAISE EXCEPTION 'Resource not found'; END IF;
  IF res.status <> 'available' OR (res.assigned_emergency_id IS NOT NULL AND res.assigned_emergency_id <> _emergency_id) THEN
    RAISE EXCEPTION '% is already committed to another incident', res.name;
  END IF;

  UPDATE public.response_resources
     SET status = 'dispatched', assigned_emergency_id = _emergency_id
   WHERE id = res.id;

  INSERT INTO public.incident_assignments (
    emergency_id, resource_id, responder_user_id, resource_name, resource_type,
    status, eta_minutes, notes, assigned_by
  ) VALUES (
    _emergency_id, res.id, res.responder_user_id, res.name, res.resource_type,
    'assigned', _eta_minutes, left(COALESCE(_notes, ''), 300), caller
  ) RETURNING * INTO row;

  INSERT INTO public.emergency_events (emergency_id, user_id, label, detail)
  VALUES (_emergency_id, em.user_id, 'Resource dispatched',
          res.name || COALESCE(' — ETA ' || _eta_minutes || ' min', ''));

  UPDATE public.emergencies
     SET responder_status = 'dispatched'
   WHERE id = _emergency_id;

  PERFORM public.transition_emergency(_emergency_id, 'dispatched', res.name || ' assigned to this incident.');

  RETURN jsonb_build_object('assignment_id', row.id, 'resource', res.name, 'status', row.status);
END; $function$;

-- Only the assigned responder or a coordinator changes an assignment.
CREATE OR REPLACE FUNCTION public.update_assignment_status(_assignment_id uuid, _status text, _eta_minutes integer DEFAULT NULL::integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  caller uuid := auth.uid();
  row public.incident_assignments;
  em public.emergencies;
BEGIN
  IF caller IS NULL THEN RAISE EXCEPTION 'Authentication required'; END IF;
  IF _status NOT IN ('assigned','accepted','declined','en_route','on_scene','completed') THEN
    RAISE EXCEPTION 'Unknown assignment status';
  END IF;

  SELECT * INTO row FROM public.incident_assignments WHERE id = _assignment_id FOR UPDATE;
  IF row.id IS NULL THEN RAISE EXCEPTION 'Assignment not found'; END IF;
  SELECT * INTO em FROM public.emergencies WHERE id = row.emergency_id;

  IF NOT (COALESCE(row.responder_user_id = caller, false) OR COALESCE(public.has_role(caller, 'admin'), false)) THEN
    RAISE EXCEPTION 'Not allowed to update this assignment';
  END IF;

  UPDATE public.incident_assignments
     SET status = _status,
         eta_minutes = COALESCE(_eta_minutes, eta_minutes),
         accepted_at = CASE WHEN _status = 'accepted' AND accepted_at IS NULL THEN now() ELSE accepted_at END,
         completed_at = CASE WHEN _status IN ('completed','declined') THEN now() ELSE completed_at END
   WHERE id = row.id
  RETURNING * INTO row;

  INSERT INTO public.emergency_events (emergency_id, user_id, label, detail)
  VALUES (row.emergency_id, em.user_id, 'Assignment ' || replace(_status, '_', ' '), row.resource_name);

  IF _status IN ('declined','completed') THEN
    UPDATE public.response_resources
       SET status = 'available', assigned_emergency_id = NULL
     WHERE id = row.resource_id;
  ELSIF _status = 'en_route' THEN
    UPDATE public.response_resources SET status = 'en_route' WHERE id = row.resource_id;
    PERFORM public.transition_emergency(row.emergency_id, 'en_route', row.resource_name || ' is on the way.');
  ELSIF _status = 'on_scene' THEN
    UPDATE public.response_resources SET status = 'on_scene' WHERE id = row.resource_id;
    PERFORM public.transition_emergency(row.emergency_id, 'arrived', row.resource_name || ' reached the scene.');
  ELSIF _status = 'accepted' THEN
    UPDATE public.emergencies SET responder_status = 'accepted' WHERE id = row.emergency_id;
  END IF;

  RETURN jsonb_build_object('id', row.id, 'status', row.status);
END; $function$;

-- Donor phone numbers: approved accounts only (hourly cap and audit log kept).
CREATE OR REPLACE FUNCTION public.get_donor_phone(_donor_id uuid)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  target public.blood_donors;
  recent int;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;
  IF NOT public.caller_is_approved() THEN
    RAISE EXCEPTION 'Donor contacts are available once your account is approved.';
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
$function$;
