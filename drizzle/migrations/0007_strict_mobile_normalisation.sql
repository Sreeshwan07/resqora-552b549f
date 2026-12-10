CREATE OR REPLACE FUNCTION public.normalise_mobile(_phone text)
 RETURNS text
 LANGUAGE plpgsql
 IMMUTABLE
 SET search_path TO 'public'
AS $function$
DECLARE
  digits text := regexp_replace(COALESCE(_phone, ''), '[^0-9]', '', 'g');
BEGIN
  -- Only a known country/trunk prefix may be dropped; a longer number is never truncated.
  IF length(digits) > 10 THEN
    digits := regexp_replace(digits, '^(0091|91|0)([0-9]{10})$', '\2');
  END IF;
  IF digits ~ '^[6-9][0-9]{9}$' THEN
    RETURN digits;
  END IF;
  RETURN NULL;
END; $function$;