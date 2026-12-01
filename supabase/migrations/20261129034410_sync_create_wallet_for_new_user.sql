CREATE OR REPLACE FUNCTION public.create_wallet_for_new_user()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
BEGIN
  INSERT INTO wallets(user_id, currency)
  VALUES (NEW.id, 'SYP')
  ON CONFLICT (user_id) DO NOTHING;

  RETURN NEW;
END;
$function$;