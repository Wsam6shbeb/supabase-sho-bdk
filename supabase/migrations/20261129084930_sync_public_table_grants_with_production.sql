
-- Synchronize direct public table grants with production.
-- This migration affects only anon, authenticated and service_role.
-- It does not change postgres ownership or privileges, sequences,
-- default privileges, storage objects, or function privileges.

REVOKE ALL PRIVILEGES ON ALL TABLES IN SCHEMA public
FROM anon, authenticated, service_role;

DO $sync_table_grants$
DECLARE
  r record;
BEGIN
  FOR r IN
    SELECT *
    FROM (VALUES
      ('agreements', 'anon', 'MAINTAIN'),
      ('agreements', 'authenticated', 'MAINTAIN, SELECT'),
      ('agreements', 'service_role', 'MAINTAIN, REFERENCES, TRIGGER, TRUNCATE'),

      ('app_error_log', 'service_role', 'MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE'),

      ('app_settings', 'anon', 'MAINTAIN'),
      ('app_settings', 'authenticated', 'MAINTAIN, SELECT'),
      ('app_settings', 'service_role', 'INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE'),

      ('audit_log', 'anon', 'MAINTAIN'),
      ('audit_log', 'authenticated', 'MAINTAIN'),
      ('audit_log', 'service_role', 'INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE'),

      ('blocks', 'anon', 'MAINTAIN'),
      ('blocks', 'authenticated', 'DELETE, INSERT, MAINTAIN, SELECT'),
      ('blocks', 'service_role', 'MAINTAIN, REFERENCES, TRIGGER, TRUNCATE'),

      ('candidates', 'anon', 'MAINTAIN'),
      ('candidates', 'authenticated', 'MAINTAIN, SELECT'),
      ('candidates', 'service_role', 'INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE'),

      ('conversation_user_archives', 'anon', 'MAINTAIN, REFERENCES, TRIGGER, TRUNCATE'),
      ('conversation_user_archives', 'authenticated', 'DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE'),
      ('conversation_user_archives', 'service_role', 'MAINTAIN, REFERENCES, TRIGGER, TRUNCATE'),

      ('conversations', 'anon', 'MAINTAIN'),
      ('conversations', 'authenticated', 'MAINTAIN, SELECT'),
      ('conversations', 'service_role', 'MAINTAIN, REFERENCES, TRIGGER, TRUNCATE'),

      ('job_ads', 'service_role', 'MAINTAIN, REFERENCES, TRIGGER, TRUNCATE'),
      ('job_blocked_words', 'service_role', 'MAINTAIN, REFERENCES, TRIGGER, TRUNCATE'),

      ('job_posts', 'authenticated', 'DELETE'),
      ('job_posts', 'service_role', 'MAINTAIN, REFERENCES, TRIGGER, TRUNCATE'),

      ('job_reports', 'service_role', 'MAINTAIN, REFERENCES, TRIGGER, TRUNCATE'),

      ('ledger_entries', 'anon', 'MAINTAIN'),
      ('ledger_entries', 'authenticated', 'MAINTAIN, SELECT'),
      ('ledger_entries', 'service_role', 'MAINTAIN, REFERENCES, TRIGGER, TRUNCATE'),

      ('messages', 'anon', 'MAINTAIN'),
      ('messages', 'authenticated', 'MAINTAIN, SELECT'),
      ('messages', 'service_role', 'MAINTAIN, REFERENCES, TRIGGER, TRUNCATE'),

      ('notifications', 'anon', 'MAINTAIN'),
      ('notifications', 'authenticated', 'MAINTAIN, SELECT'),
      ('notifications', 'service_role', 'MAINTAIN, REFERENCES, TRIGGER, TRUNCATE'),

      ('phone_shares', 'anon', 'MAINTAIN, REFERENCES, TRIGGER, TRUNCATE'),
      ('phone_shares', 'authenticated', 'MAINTAIN, REFERENCES, TRIGGER, TRUNCATE'),
      ('phone_shares', 'service_role', 'MAINTAIN, REFERENCES, TRIGGER, TRUNCATE'),

      ('provider_profiles', 'anon', 'MAINTAIN'),
      ('provider_profiles', 'authenticated', 'DELETE, MAINTAIN, SELECT'),
      ('provider_profiles', 'service_role', 'MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE'),

      ('provider_services', 'anon', 'MAINTAIN'),
      ('provider_services', 'authenticated', 'DELETE, INSERT, MAINTAIN, SELECT, UPDATE'),
      ('provider_services', 'service_role', 'MAINTAIN, REFERENCES, TRIGGER, TRUNCATE'),

      ('provider_skills', 'anon', 'MAINTAIN'),
      ('provider_skills', 'authenticated', 'DELETE, INSERT, MAINTAIN, SELECT, UPDATE'),
      ('provider_skills', 'service_role', 'MAINTAIN, REFERENCES, TRIGGER, TRUNCATE'),

      ('push_tokens', 'authenticated', 'DELETE, SELECT'),
      ('push_tokens', 'service_role', 'MAINTAIN, REFERENCES, TRIGGER, TRUNCATE'),

      ('ratings', 'anon', 'MAINTAIN'),
      ('ratings', 'authenticated', 'MAINTAIN, SELECT'),
      ('ratings', 'service_role', 'MAINTAIN, REFERENCES, TRIGGER, TRUNCATE'),

      ('reports', 'anon', 'MAINTAIN'),
      ('reports', 'authenticated', 'INSERT, MAINTAIN, SELECT'),
      ('reports', 'service_role', 'MAINTAIN, REFERENCES, TRIGGER, TRUNCATE'),

      ('service_requests', 'anon', 'MAINTAIN'),
      ('service_requests', 'authenticated', 'MAINTAIN, SELECT'),
      ('service_requests', 'service_role', 'MAINTAIN, REFERENCES, TRIGGER, TRUNCATE'),

      ('skills', 'anon', 'MAINTAIN'),
      ('skills', 'authenticated', 'MAINTAIN, SELECT'),
      ('skills', 'service_role', 'MAINTAIN, REFERENCES, TRIGGER, TRUNCATE'),

      ('users', 'anon', 'MAINTAIN'),
      ('users', 'authenticated', 'MAINTAIN, SELECT'),
      ('users', 'service_role', 'MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE'),

      ('verifications', 'anon', 'MAINTAIN'),
      ('verifications', 'authenticated', 'MAINTAIN, SELECT'),
      ('verifications', 'service_role', 'MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE'),

      ('wallets', 'anon', 'MAINTAIN'),
      ('wallets', 'authenticated', 'MAINTAIN, SELECT'),
      ('wallets', 'service_role', 'MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE')
    ) AS grants(table_name, grantee, privileges)
  LOOP
    IF to_regclass('public.' || quote_ident(r.table_name)) IS NULL THEN
      RAISE EXCEPTION 'Expected public table does not exist: %', r.table_name;
    END IF;

    EXECUTE format(
      'GRANT %s ON TABLE public.%I TO %I',
      r.privileges,
      r.table_name,
      r.grantee
    );
  END LOOP;
END
$sync_table_grants$;
