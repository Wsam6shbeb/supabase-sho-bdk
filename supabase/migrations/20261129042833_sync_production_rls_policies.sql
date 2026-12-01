
-- Synchronize production RLS policies.
-- Add restrictive active-account policies to the 17 production tables.

DO $migration$
DECLARE
  v_table text;
  v_tables text[] := ARRAY[
    'agreements',
    'blocks',
    'candidates',
    'conversations',
    'ledger_entries',
    'messages',
    'notifications',
    'phone_shares',
    'provider_profiles',
    'provider_services',
    'provider_skills',
    'push_tokens',
    'ratings',
    'reports',
    'service_requests',
    'verifications',
    'wallets'
  ];
BEGIN
  FOREACH v_table IN ARRAY v_tables
  LOOP
    EXECUTE format(
      'DROP POLICY IF EXISTS active_account_required ON public.%I',
      v_table
    );

    EXECUTE format(
      'CREATE POLICY active_account_required ON public.%I
       AS RESTRICTIVE
       FOR ALL
       TO authenticated
       USING (public.current_user_is_active())
       WITH CHECK (public.current_user_is_active())',
      v_table
    );
  END LOOP;
END;
$migration$;

-- Match production message insertion permissions and checks.
DROP POLICY IF EXISTS messages_insert ON public.messages;

CREATE POLICY messages_insert
ON public.messages
AS PERMISSIVE
FOR INSERT
TO authenticated
WITH CHECK (
  public.current_user_is_active()
  AND sender_id = auth.uid()
  AND EXISTS (
    SELECT 1
    FROM public.conversations c
    WHERE c.id = messages.conversation_id
      AND (
        c.requester_id = auth.uid()
        OR c.provider_id = auth.uid()
      )
      AND c.state = ANY (
        ARRAY[
          'negotiating'::public.conversation_state,
          'agreement_pending'::public.conversation_state,
          'active'::public.conversation_state
        ]
      )
      AND (
        c.writable_until IS NULL
        OR c.writable_until > now()
      )
      AND NOT public.is_blocked_between(
        c.requester_id,
        c.provider_id
      )
  )
);

-- Match production candidate visibility policy.
DROP POLICY IF EXISTS sr_candidate_read ON public.service_requests;

CREATE POLICY sr_candidate_read
ON public.service_requests
AS PERMISSIVE
FOR SELECT
TO public
USING (
  public.is_candidate_for_request(id)
);
-- Match the explicit WITH CHECK expression used in production.
DROP POLICY IF EXISTS sr_owner_all ON public.service_requests;

CREATE POLICY sr_owner_all
ON public.service_requests
AS PERMISSIVE
FOR ALL
TO public
USING (auth.uid() = requester_id)
WITH CHECK (auth.uid() = requester_id);