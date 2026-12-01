-- Keep provider search eligibility aligned with the dashboard's maximum commission setting.
-- Providers whose available wallet balance is below commission_max are excluded before AI matching.
DO $migration$
DECLARE
  v_definition text;
  v_marker text := 'and not exists (select 1 from public.users ur';
  v_replacement text := $new$and coalesce((select w.available_balance from public.wallets w where w.user_id=pd.provider_id), 0) >= coalesce((select (value)::text::numeric from public.app_settings where key='commission_max'), 50)
      and not exists (select 1 from public.users ur$new$;
BEGIN
  SELECT pg_get_functiondef('public.get_provider_candidates(uuid,integer)'::regprocedure)
  INTO v_definition;

  IF position(v_marker in v_definition) = 0 THEN
    RAISE EXCEPTION 'Could not find provider rating eligibility condition; no change made';
  END IF;

  v_definition := replace(v_definition, v_marker, v_replacement);

  EXECUTE v_definition;
END
$migration$;
