CREATE OR REPLACE FUNCTION public.is_candidate_for_request(p_request_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
  select exists (
    select 1 from candidates
    where request_id = p_request_id
      and provider_id = auth.uid()
  );
$function$;