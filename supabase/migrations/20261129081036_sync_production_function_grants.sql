
-- Synchronize public function grants with production.
-- Remove direct grants to API roles, then restore only production grants.
-- Keep PostgreSQL owner privileges unchanged.

REVOKE EXECUTE ON ALL FUNCTIONS IN SCHEMA public
FROM anon, authenticated, service_role;

-- These two functions must not be executable by PUBLIC.
REVOKE EXECUTE ON FUNCTION public.current_user_is_active()
FROM PUBLIC;

REVOKE EXECUTE ON FUNCTION public.prevent_user_self_changing_privileged_fields()
FROM PUBLIC;


-- Restore the exact authenticated function allowlist from production.
DO $sync_authenticated$
DECLARE
  v_names text[] := ARRAY[
    'admin_add_job_blocked_word',
    'admin_adjust_wallet',
    'admin_delete_job',
    'admin_delete_job_ad',
    'admin_delete_job_blocked_word',
    'admin_find_users',
    'admin_force_complete_request',
    'admin_get_jobs_settings',
    'admin_get_report_case',
    'admin_get_request',
    'admin_get_user',
    'admin_jobs_stats',
    'admin_list_admins',
    'admin_list_job_ads',
    'admin_list_job_blocked_words',
    'admin_list_job_reports',
    'admin_list_jobs',
    'admin_list_ledger',
    'admin_list_reports',
    'admin_list_requests',
    'admin_resolve_job_report',
    'admin_resolve_report',
    'admin_set_admin_role',
    'admin_set_job_status',
    'admin_set_jobs_settings',
    'admin_topup_wallet',
    'admin_upsert_job_ad',
    'admin_wallet_summary',
    'cancel_agreement',
    'claim_welcome_bonus',
    'complete_request',
    'current_user_is_active',
    'delete_my_account',
    'get_conversation_agreement',
    'get_conversation_rating_status',
    'get_conversation_write_status',
    'get_counterparty_rating',
    'get_counterparty_verification',
    'get_home_feed',
    'get_job_contact',
    'get_my_blocked_users',
    'get_my_conversations',
    'get_my_order_history',
    'get_my_order_history_v2',
    'get_my_provider_jobs',
    'get_phone_share_status',
    'get_provider_candidates',
    'get_request_candidates',
    'is_blocked_between',
    'is_candidate_for_request',
    'job_ad_event',
    'mark_all_my_messages_delivered',
    'mark_messages_delivered',
    'mark_messages_read',
    'open_conversation',
    'provider_finish_service',
    'register_push_token',
    'report_problem',
    'request_agreement',
    'request_counterparty_verification',
    'request_test_topup',
    'respond_agreement',
    'set_my_display_name',
    'set_my_phone',
    'share_my_phone',
    'skip_my_display_name_prompt',
    'submit_rating',
    'unregister_push_token'
  ];
  v_total integer;
  v_distinct integer;
  r record;
BEGIN
  SELECT count(*), count(DISTINCT p.proname)
  INTO v_total, v_distinct
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public'
    AND p.proname = ANY(v_names);

  IF v_total <> cardinality(v_names)
     OR v_distinct <> cardinality(v_names) THEN
    RAISE EXCEPTION
      'Authenticated function allowlist mismatch: expected %, found % functions and % distinct names',
      cardinality(v_names), v_total, v_distinct;
  END IF;

  FOR r IN
    SELECT p.oid::regprocedure AS signature
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.proname = ANY(v_names)
  LOOP
    EXECUTE format(
      'GRANT EXECUTE ON FUNCTION %s TO authenticated',
      r.signature
    );
  END LOOP;
END
$sync_authenticated$;


-- Restore the exact service_role function allowlist from production.
DO $sync_service_role$
DECLARE
  v_names text[] := ARRAY[
    'admin_dashboard_stats',
    'admin_delete_user',
    'admin_services_stats',
    'approve_agreement',
    'bound_provider_service_json',
    'bound_text_array',
    'clear_expired_verification_file_urls',
    'consume_ai_rate_limit',
    'consume_match_rate_limit',
    'create_agreement',
    'current_user_is_active',
    'decide_verification',
    'get_push_secret',
    'get_push_targets',
    'get_verification_cleanup_secret',
    'refund_ai_daily_rate_limit',
    'reject_agreement',
    'remove_push_tokens'
  ];
  v_total integer;
  v_distinct integer;
  r record;
BEGIN
  SELECT count(*), count(DISTINCT p.proname)
  INTO v_total, v_distinct
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public'
    AND p.proname = ANY(v_names);

  IF v_total <> cardinality(v_names)
     OR v_distinct <> cardinality(v_names) THEN
    RAISE EXCEPTION
      'Service role function allowlist mismatch: expected %, found % functions and % distinct names',
      cardinality(v_names), v_total, v_distinct;
  END IF;

  FOR r IN
    SELECT p.oid::regprocedure AS signature
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.proname = ANY(v_names)
  LOOP
    EXECUTE format(
      'GRANT EXECUTE ON FUNCTION %s TO service_role',
      r.signature
    );
  END LOOP;
END
$sync_service_role$;
