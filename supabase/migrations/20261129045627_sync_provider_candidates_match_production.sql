-- Match provider candidate location logic with production.
-- Ensure the provider service_area scalar fallback exists exactly once.

DO $migration$
DECLARE
  v_definition text;
  v_marker text := 'public.norm_region(ps.structured_data->>''location'')';
  v_condition text := 'public.norm_region(ps.structured_data->>''service_area'')';
  v_count integer;
BEGIN
  SELECT pg_get_functiondef(
    'public.get_provider_candidates(uuid,integer)'::regprocedure
  )
  INTO v_definition;

  SELECT count(*)
  INTO v_count
  FROM regexp_matches(
    v_definition,
    'public\.norm_region\(ps\.structured_data->>''service_area''\)',
    'g'
  );

  IF v_count > 1 THEN
    RAISE EXCEPTION
      'Expected at most one provider service_area condition, found %. No changes made.',
      v_count;
  END IF;

  IF v_count = 0 THEN
    IF position(v_marker IN v_definition) = 0 THEN
      RAISE EXCEPTION
        'Could not find provider location marker. No changes made.';
    END IF;

    v_definition := replace(
      v_definition,
      v_marker,
      v_marker || ', ' || v_condition
    );

    EXECUTE v_definition;
  END IF;
END
$migration$;