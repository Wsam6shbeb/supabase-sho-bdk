
CREATE OR REPLACE FUNCTION public.prevent_user_self_changing_privileged_fields()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
BEGIN
  IF auth.uid() IS NOT NULL AND auth.uid() = OLD.id THEN
    IF NEW.status IS DISTINCT FROM OLD.status
       OR NEW.is_admin IS DISTINCT FROM OLD.is_admin
       OR (NEW.deleted_at IS DISTINCT FROM OLD.deleted_at AND NOT (
         NEW.deleted_at IS NOT NULL
         AND NEW.full_name = 'حساب محذوف'
         AND NEW.is_provider = false
         AND NEW.phone IS NULL
       )) THEN
      RAISE EXCEPTION 'PRIVILEGED_USER_FIELDS_CANNOT_BE_CHANGED_BY_SELF'
        USING ERRCODE = '42501';
    END IF;
  END IF;
  RETURN NEW;
END;
$function$;

CREATE TRIGGER prevent_user_self_changing_privileged_fields_trg
BEFORE UPDATE ON public.users
FOR EACH ROW
EXECUTE FUNCTION public.prevent_user_self_changing_privileged_fields();
