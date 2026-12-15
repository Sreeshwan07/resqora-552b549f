CREATE OR REPLACE FUNCTION public.guard_emergency_requires_approval()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO 'public'
AS $fn$
BEGIN
  -- Nested so the approval lookup only runs for browser sessions; server-side
  -- writers (SMS intake, bystander activation, maintenance) are never blocked.
  IF current_user = 'authenticated' THEN
    IF NOT public.caller_is_approved() THEN
      RAISE EXCEPTION 'Your account is not approved yet. Call 112 now for emergency help.';
    END IF;
  END IF;
  RETURN NEW;
END; $fn$;