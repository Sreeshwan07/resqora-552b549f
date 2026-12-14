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
  IF NOT (COALESCE(em.user_id = caller, false) OR public.has_role(caller, 'admin')) THEN
    RAISE EXCEPTION 'Not allowed to dispatch for this incident';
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

CREATE OR REPLACE FUNCTION public.record_hospital_handoff(_emergency_id uuid, _hospital text, _department text DEFAULT NULL::text, _bed text DEFAULT NULL::text, _eta timestamp with time zone DEFAULT NULL::timestamp with time zone, _notes text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  caller uuid := auth.uid();
  em public.emergencies;
  row public.hospital_handoffs;
BEGIN
  IF caller IS NULL THEN RAISE EXCEPTION 'Authentication required'; END IF;
  IF _hospital IS NULL OR length(btrim(_hospital)) = 0 THEN RAISE EXCEPTION 'Hospital name is required'; END IF;
  SELECT * INTO em FROM public.emergencies WHERE id = _emergency_id;
  IF em.id IS NULL THEN RAISE EXCEPTION 'Incident not found'; END IF;
  IF NOT (COALESCE(em.user_id = caller, false) OR public.has_role(caller, 'admin')
          OR EXISTS (SELECT 1 FROM public.incident_assignments a
                     WHERE a.emergency_id = _emergency_id AND a.responder_user_id = caller)) THEN
    RAISE EXCEPTION 'Not allowed to record a handoff for this incident';
  END IF;

  INSERT INTO public.hospital_handoffs (
    emergency_id, user_id, hospital_name, department, bed_or_ward, expected_arrival, handover_notes, status
  ) VALUES (
    _emergency_id, em.user_id, left(btrim(_hospital), 160), _department, _bed, _eta,
    left(COALESCE(_notes, ''), 1000), 'notified'
  ) RETURNING * INTO row;

  UPDATE public.emergencies SET hospital_status = 'notified' WHERE id = _emergency_id;

  INSERT INTO public.emergency_events (emergency_id, user_id, label, detail)
  VALUES (_emergency_id, em.user_id, 'Hospital notified', row.hospital_name);

  PERFORM public.transition_emergency(_emergency_id, 'hospital_handoff', 'Handover to ' || row.hospital_name || '.');

  RETURN jsonb_build_object('id', row.id, 'hospital', row.hospital_name, 'status', row.status);
END; $function$;

CREATE OR REPLACE FUNCTION public.request_volunteer_assistance(_emergency_id uuid, _assistance text[] DEFAULT NULL::text[], _radius_km double precision DEFAULT NULL::double precision, _exclusive boolean DEFAULT true)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  caller uuid := auth.uid();
  em public.emergencies;
  offered int;
BEGIN
  IF caller IS NULL THEN RAISE EXCEPTION 'Authentication required'; END IF;
  SELECT * INTO em FROM public.emergencies WHERE id = _emergency_id;
  IF em.id IS NULL THEN RAISE EXCEPTION 'Emergency not found'; END IF;
  IF NOT (COALESCE(em.user_id = caller, false) OR public.has_role(caller, 'admin')) THEN
    RAISE EXCEPTION 'Not allowed to request assistance for this incident';
  END IF;
  IF em.status IN ('resolved','cancelled') THEN
    RAISE EXCEPTION 'This emergency is already closed';
  END IF;
  IF em.latitude IS NULL OR em.longitude IS NULL THEN
    RETURN jsonb_build_object('offered', 0, 'reason', 'no_location');
  END IF;

  offered := public.match_volunteers_for(
    _emergency_id,
    CASE WHEN COALESCE(array_length(_assistance, 1), 0) = 0 THEN NULL ELSE _assistance END);
  RETURN jsonb_build_object('offered', offered);
END; $function$;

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

  IF NOT (COALESCE(row.responder_user_id = caller, false) OR public.has_role(caller, 'admin') OR COALESCE(em.user_id = caller, false)) THEN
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

CREATE OR REPLACE FUNCTION public.bystander_activate_emergency(_code text, _latitude double precision DEFAULT NULL::double precision, _longitude double precision DEFAULT NULL::double precision, _accuracy double precision DEFAULT NULL::double precision, _note text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  rec public.resqr_ids;
  prof public.profiles;
  guardian public.emergency_contacts;
  em public.emergencies;
  sess public.guardian_sessions;
  recent_count int;
  clean_note text := NULLIF(btrim(left(COALESCE(_note, ''), 300)), '');
BEGIN
  IF _code IS NULL OR length(_code) < 16 OR length(_code) > 64 THEN
    RAISE EXCEPTION 'Invalid RESQR ID';
  END IF;

  SELECT * INTO rec FROM public.resqr_ids WHERE code = _code AND active = true LIMIT 1;
  IF rec IS NULL THEN
    RAISE EXCEPTION 'This RESQR ID is not valid';
  END IF;

  SELECT * INTO prof FROM public.profiles WHERE id = rec.user_id;

  -- Abuse guard: cap bystander activations per RESQR owner per hour.
  SELECT count(*) INTO recent_count
  FROM public.emergencies
  WHERE user_id = rec.user_id
    AND type = 'bystander'
    AND started_at > now() - interval '1 hour';
  IF recent_count >= 5 THEN
    RAISE EXCEPTION 'Too many activations for this RESQR ID. Please call emergency services directly.';
  END IF;

  SELECT * INTO guardian FROM public.emergency_contacts
    WHERE user_id = rec.user_id
    ORDER BY is_guardian DESC, position ASC
    LIMIT 1;

  -- Idempotency: never open a second emergency while one is already running.
  SELECT * INTO em FROM public.emergencies
    WHERE user_id = rec.user_id AND status NOT IN ('resolved', 'cancelled')
    ORDER BY started_at DESC
    LIMIT 1;

  IF em IS NULL THEN
    INSERT INTO public.emergencies (
      user_id, type, severity, status, live_status, relay_state,
      latitude, longitude, notes, location_updated_at
    ) VALUES (
      rec.user_id, 'bystander', 'high', 'active', 'help_requested', 'created',
      _latitude, _longitude,
      COALESCE(clean_note, 'Activated by a bystander who scanned this RESQR ID.'),
      CASE WHEN _latitude IS NOT NULL THEN now() END
    )
    RETURNING * INTO em;

    INSERT INTO public.emergency_events (emergency_id, user_id, label, detail)
    VALUES (em.id, em.user_id, 'SOS activated by bystander',
            COALESCE(clean_note, 'A bystander scanned the RESQR ID and requested help.'));

    IF _latitude IS NOT NULL AND _longitude IS NOT NULL THEN
      INSERT INTO public.location_pings (emergency_id, user_id, latitude, longitude, accuracy)
      VALUES (em.id, em.user_id, _latitude, _longitude, _accuracy);
      INSERT INTO public.emergency_events (emergency_id, user_id, label, detail)
      VALUES (em.id, em.user_id, 'Bystander location captured',
              round(_latitude::numeric, 5) || ', ' || round(_longitude::numeric, 5));
    END IF;

    INSERT INTO public.notifications (user_id, category, title, body)
    VALUES (em.user_id, 'emergency', 'Emergency activated by a bystander',
            'Someone scanned your RESQR ID and requested help on your behalf.');
  ELSE
    -- Same incident: log the extra scan instead of duplicating the emergency.
    INSERT INTO public.emergency_events (emergency_id, user_id, label, detail)
    VALUES (em.id, em.user_id, 'Bystander joined the active emergency',
            COALESCE(clean_note, 'A bystander scanned the RESQR ID during this emergency.'));
  END IF;

  -- One Guardian session per emergency, reused when it already exists.
  SELECT * INTO sess FROM public.guardian_sessions
    WHERE emergency_id = em.id AND active = true LIMIT 1;
  IF sess IS NULL THEN
    INSERT INTO public.guardian_sessions (
      user_id, emergency_id, guardian_contact_id, guardian_name,
      guardian_email, guardian_phone, token
    ) VALUES (
      em.user_id, em.id, guardian.id,
      COALESCE(guardian.name, 'Trusted contact'),
      guardian.email, guardian.phone,
      replace(gen_random_uuid()::text, '-', '') || replace(gen_random_uuid()::text, '-', '')
    )
    RETURNING * INTO sess;
  END IF;

  RETURN jsonb_build_object(
    'emergency_id', em.id,
    'reference', upper(substring(em.id::text, 1, 8)),
    'already_active', em.type <> 'bystander' OR em.started_at < now() - interval '5 seconds',
    'victim_name', COALESCE(prof.full_name, 'RESQORA user'),
    'guardian_name', sess.guardian_name,
    'guardian_email_on_file', sess.guardian_email IS NOT NULL,
    'guardian_phone', sess.guardian_phone,
    
    'started_at', em.started_at
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.guardian_session_for(_emergency_id uuid, _token text)
 RETURNS guardian_sessions
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT s.* FROM public.guardian_sessions s
  WHERE _token IS NOT NULL AND length(_token) >= 32 AND _emergency_id IS NOT NULL
    AND s.token = _token AND s.emergency_id = _emergency_id
    AND EXISTS (SELECT 1 FROM public.emergencies e WHERE e.id = s.emergency_id AND e.user_id = s.user_id)
    AND s.active = true AND (s.expires_at IS NULL OR s.expires_at > now())
  LIMIT 1;
$function$;

CREATE OR REPLACE FUNCTION public.guardian_safe_journeys()
 RETURNS TABLE(journey_id uuid, traveller_name text, journey_name text, destination_address text, status text, expected_arrival_at timestamp with time zone, last_latitude double precision, last_longitude double precision, last_location_at timestamp with time zone, guardian_notified_at timestamp with time zone, emergency_id uuid, traveller_phone text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT j.id, COALESCE(p.full_name, 'RESQORA user'), j.name, j.destination_address,
         j.status, j.expected_arrival_at,
         CASE WHEN j.sharing_enabled THEN j.last_latitude END,
         CASE WHEN j.sharing_enabled THEN j.last_longitude END,
         CASE WHEN j.sharing_enabled THEN j.last_location_at END,
         j.guardian_notified_at, j.emergency_id, p.phone
  FROM public.safe_journeys j
  LEFT JOIN public.profiles p ON p.id = j.user_id
  WHERE j.status = ANY (public.safe_journey_live_statuses())
    AND j.guardian_email IS NOT NULL
    AND EXISTS (SELECT 1 FROM auth.users u WHERE u.id = auth.uid()
                AND u.email_confirmed_at IS NOT NULL
                AND lower(btrim(u.email)) = lower(btrim(j.guardian_email)))
  ORDER BY j.expected_arrival_at ASC
$function$;

CREATE OR REPLACE FUNCTION public.my_guardian_links()
 RETURNS TABLE(emergency_id uuid, token text, victim_name text, emergency_status text, started_at timestamp with time zone)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select
    gs.emergency_id,
    gs.token,
    coalesce(p.full_name, 'RESQORA member') as victim_name,
    e.status::text as emergency_status,
    e.started_at
  from public.guardian_sessions gs
  join public.emergencies e on e.id = gs.emergency_id
  left join public.profiles p on p.id = gs.user_id
  where gs.active
    and (gs.expires_at is null or gs.expires_at > now())
    and e.status not in ('resolved', 'cancelled')
    and gs.guardian_email is not null
    and exists (select 1 from auth.users u where u.id = auth.uid()
                and u.email_confirmed_at is not null
                and lower(btrim(u.email)) = lower(btrim(gs.guardian_email)))
  order by e.started_at desc
  limit 5
$function$;

CREATE OR REPLACE FUNCTION public.handle_new_user()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  is_super boolean := lower(COALESCE(NEW.email, '')) = 'mdr.gemini@gmail.com'
    AND NEW.email_confirmed_at IS NOT NULL;
  display_name text := NULLIF(COALESCE(NEW.raw_user_meta_data->>'full_name', NEW.raw_user_meta_data->>'name', ''), '');
BEGIN
  INSERT INTO public.profiles (id, email, full_name, avatar_url, approval_status, approved_at)
  VALUES (
    NEW.id,
    NEW.email,
    COALESCE(display_name, ''),
    NULLIF(COALESCE(NEW.raw_user_meta_data->>'avatar_url', NEW.raw_user_meta_data->>'picture', ''), ''),
    CASE WHEN is_super THEN 'approved'::public.approval_status ELSE 'pending'::public.approval_status END,
    CASE WHEN is_super THEN now() ELSE NULL END
  )
  ON CONFLICT (id) DO NOTHING;

  INSERT INTO public.user_roles (user_id, role)
  VALUES (NEW.id, CASE WHEN is_super THEN 'admin'::app_role ELSE 'user'::app_role END)
  ON CONFLICT (user_id, role) DO NOTHING;

  IF is_super THEN
    INSERT INTO public.user_roles (user_id, role) VALUES (NEW.id, 'user')
    ON CONFLICT (user_id, role) DO NOTHING;
  END IF;

  INSERT INTO public.notifications (user_id, category, title, body)
  VALUES (
    NEW.id,
    'system',
    'Welcome to RESQORA',
    CASE WHEN is_super
      THEN 'Administrator access is active.'
      ELSE 'Your account is awaiting administrator approval. You will get full access once approved.' END
  );

  -- Notify every admin about the new registration.
  IF NOT is_super THEN
    INSERT INTO public.notifications (user_id, category, title, body)
    SELECT ur.user_id, 'system', 'New user registration',
           COALESCE(display_name, NEW.email, 'A new user') || ' — awaiting approval'
    FROM public.user_roles ur
    WHERE ur.role = 'admin' AND ur.user_id <> NEW.id;
  END IF;

  RETURN NEW;
END; $function$;

CREATE OR REPLACE FUNCTION public.has_role(_user_id uuid, _role app_role)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT EXISTS (SELECT 1 FROM public.user_roles WHERE user_id = _user_id AND role = _role
      AND (auth.uid() IS NULL OR _user_id = auth.uid()));
$function$;


-- A. Account approval cannot be self-granted by recreating the profile row.
DROP POLICY IF EXISTS "Users manage own profile" ON public.profiles;
DROP POLICY IF EXISTS "Users read own profile" ON public.profiles;
DROP POLICY IF EXISTS "Users create own profile" ON public.profiles;
DROP POLICY IF EXISTS "Users update own profile" ON public.profiles;
CREATE POLICY "Users read own profile" ON public.profiles FOR SELECT TO authenticated USING (auth.uid() = id);
CREATE POLICY "Users create own profile" ON public.profiles FOR INSERT TO authenticated WITH CHECK (auth.uid() = id);
CREATE POLICY "Users update own profile" ON public.profiles FOR UPDATE TO authenticated USING (auth.uid() = id) WITH CHECK (auth.uid() = id);

CREATE OR REPLACE FUNCTION public.guard_profile_approval_insert()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO 'public'
AS $fn$
BEGIN
  IF current_user IN ('authenticated', 'anon') AND NOT COALESCE(public.has_role(auth.uid(), 'admin'), false) THEN
    NEW.approval_status := 'pending';
    NEW.approved_at := NULL;
    NEW.approved_by := NULL;
  END IF;
  RETURN NEW;
END;
$fn$;

CREATE OR REPLACE TRIGGER profiles_guard_approval_insert
BEFORE INSERT ON public.profiles
FOR EACH ROW EXECUTE FUNCTION public.guard_profile_approval_insert();

-- C. A row may only point at an emergency its writer owns (admins excepted).
CREATE OR REPLACE FUNCTION public.enforce_own_emergency_ref()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO 'public'
AS $fn$
BEGIN
  IF NEW.emergency_id IS NULL OR current_user NOT IN ('authenticated', 'anon') THEN
    RETURN NEW;
  END IF;
  IF EXISTS (SELECT 1 FROM public.emergencies e WHERE e.id = NEW.emergency_id AND e.user_id = auth.uid())
     OR COALESCE(public.has_role(auth.uid(), 'admin'), false) THEN
    RETURN NEW;
  END IF;
  RAISE EXCEPTION 'This emergency does not belong to you';
END;
$fn$;

CREATE OR REPLACE TRIGGER guardian_sessions_own_emergency BEFORE INSERT OR UPDATE OF emergency_id ON public.guardian_sessions FOR EACH ROW EXECUTE FUNCTION public.enforce_own_emergency_ref();

CREATE OR REPLACE TRIGGER share_links_own_emergency BEFORE INSERT OR UPDATE OF emergency_id ON public.share_links FOR EACH ROW EXECUTE FUNCTION public.enforce_own_emergency_ref();

CREATE OR REPLACE TRIGGER emergency_events_own_emergency BEFORE INSERT OR UPDATE OF emergency_id ON public.emergency_events FOR EACH ROW EXECUTE FUNCTION public.enforce_own_emergency_ref();

CREATE OR REPLACE TRIGGER location_pings_own_emergency BEFORE INSERT OR UPDATE OF emergency_id ON public.location_pings FOR EACH ROW EXECUTE FUNCTION public.enforce_own_emergency_ref();

CREATE OR REPLACE TRIGGER emergency_alert_deliveries_own_emergency BEFORE INSERT OR UPDATE OF emergency_id ON public.emergency_alert_deliveries FOR EACH ROW EXECUTE FUNCTION public.enforce_own_emergency_ref();

CREATE OR REPLACE TRIGGER emergency_victims_own_emergency BEFORE INSERT OR UPDATE OF emergency_id ON public.emergency_victims FOR EACH ROW EXECUTE FUNCTION public.enforce_own_emergency_ref();

CREATE OR REPLACE TRIGGER safety_checkins_own_emergency BEFORE INSERT OR UPDATE OF emergency_id ON public.safety_checkins FOR EACH ROW EXECUTE FUNCTION public.enforce_own_emergency_ref();

CREATE OR REPLACE TRIGGER safe_journeys_own_emergency BEFORE INSERT OR UPDATE OF emergency_id ON public.safe_journeys FOR EACH ROW EXECUTE FUNCTION public.enforce_own_emergency_ref();
