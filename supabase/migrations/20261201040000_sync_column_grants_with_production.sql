-- Column-level privileges for role `authenticated`, copied from the production catalog
-- (pg_attribute.attacl) on 2026-12-01.
--
-- Why this file exists: a database rebuilt from the earlier migrations had NO column-level
-- INSERT/UPDATE/SELECT grants on these tables, so the app could not create the `users` row
-- (error 42501 "permission denied for table users") and later writes to the tables below failed.
--
-- GRANT is idempotent, so applying this file to a database that already has these grants is a no-op.
-- Do NOT `supabase db push` this repository to production; production already has these grants.

-- public.users (insert + update by the signed-in user)
GRANT INSERT (id, full_name, phone, region, avatar_url, is_provider) ON public.users TO authenticated;
GRANT UPDATE (full_name, phone, region, avatar_url, is_provider) ON public.users TO authenticated;

-- other tables
GRANT INSERT (attempt_count, error_code, http_status, operation, platform) ON public.app_error_log TO authenticated;
GRANT SELECT (id, image_url, link_url, priority, title) ON public.job_ads TO authenticated;
GRANT INSERT (area, contact_type, contact_value, description, job_type, region, salary_text, skills, title, user_id) ON public.job_posts TO authenticated;
GRANT SELECT (area, contact_type, created_at, description, expires_at, id, job_type, region, salary_text, skills, status, title, updated_at, user_id) ON public.job_posts TO authenticated;
GRANT UPDATE (area, contact_type, contact_value, description, job_type, region, salary_text, skills, status, title) ON public.job_posts TO authenticated;
GRANT INSERT (details, job_id, reason, reporter_id) ON public.job_reports TO authenticated;
GRANT SELECT (created_at, id, job_id, reason, status) ON public.job_reports TO authenticated;
GRANT INSERT (body, client_dedupe_key, conversation_id, sender_id) ON public.messages TO authenticated;
GRANT UPDATE (expires_at, read_at) ON public.notifications TO authenticated;
GRANT INSERT (bio, is_available, user_id) ON public.provider_profiles TO authenticated;
GRANT UPDATE (bio, is_available) ON public.provider_profiles TO authenticated;
GRANT INSERT (additional_info, ai_confidence, clarification_question, needs_clarification, raw_text, region, requester_id, service_area, state, structured_data, urgency) ON public.service_requests TO authenticated;
GRANT UPDATE (ai_confidence, clarification_question, needs_clarification, structured_data) ON public.service_requests TO authenticated;
GRANT INSERT (id_document_url, selfie_url, user_id) ON public.verifications TO authenticated;
