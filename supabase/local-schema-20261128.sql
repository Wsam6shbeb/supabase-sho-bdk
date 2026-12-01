


SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;


CREATE EXTENSION IF NOT EXISTS "pg_cron" WITH SCHEMA "pg_catalog";






CREATE EXTENSION IF NOT EXISTS "pg_net" WITH SCHEMA "extensions";






CREATE SCHEMA IF NOT EXISTS "private";


ALTER SCHEMA "private" OWNER TO "postgres";


COMMENT ON SCHEMA "public" IS 'standard public schema';



CREATE EXTENSION IF NOT EXISTS "pg_stat_statements" WITH SCHEMA "extensions";






CREATE EXTENSION IF NOT EXISTS "pgcrypto" WITH SCHEMA "extensions";






CREATE EXTENSION IF NOT EXISTS "supabase_vault" WITH SCHEMA "vault";






CREATE EXTENSION IF NOT EXISTS "uuid-ossp" WITH SCHEMA "extensions";






CREATE TYPE "public"."agreement_state" AS ENUM (
    'pending',
    'active',
    'rejected',
    'expired',
    'cancelled'
);


ALTER TYPE "public"."agreement_state" OWNER TO "postgres";


CREATE TYPE "public"."conversation_state" AS ENUM (
    'negotiating',
    'agreement_pending',
    'active',
    'locked_temp',
    'read_only'
);


ALTER TYPE "public"."conversation_state" OWNER TO "postgres";


CREATE TYPE "public"."ledger_entry_type" AS ENUM (
    'commission_debit',
    'topup_credit',
    'bonus_credit',
    'refund_credit',
    'adjustment_credit',
    'adjustment_debit'
);


ALTER TYPE "public"."ledger_entry_type" OWNER TO "postgres";


CREATE TYPE "public"."message_type" AS ENUM (
    'text',
    'system'
);


ALTER TYPE "public"."message_type" OWNER TO "postgres";


CREATE TYPE "public"."report_status" AS ENUM (
    'open',
    'reviewed',
    'resolved',
    'dismissed'
);


ALTER TYPE "public"."report_status" OWNER TO "postgres";


CREATE TYPE "public"."request_state" AS ENUM (
    'draft',
    'submitted',
    'clarification',
    'matching',
    'candidates_ready',
    'negotiating',
    'agreement_pending_provider',
    'active',
    'completion_pending_rating',
    'completed',
    'cancelled',
    'expired'
);


ALTER TYPE "public"."request_state" OWNER TO "postgres";


CREATE TYPE "public"."request_urgency" AS ENUM (
    'normal',
    'urgent'
);


ALTER TYPE "public"."request_urgency" OWNER TO "postgres";


CREATE TYPE "public"."verification_status" AS ENUM (
    'pending',
    'approved',
    'rejected'
);


ALTER TYPE "public"."verification_status" OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "private"."guard_app_error_log_insert"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog'
    AS $$
BEGIN
  IF auth.uid() IS NULL OR NEW.user_id IS DISTINCT FROM auth.uid() THEN
    RAISE EXCEPTION 'app_error_log user mismatch';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended(NEW.user_id::text, 0));

  IF EXISTS (
    SELECT 1
    FROM public.app_error_log AS existing
    WHERE existing.user_id = NEW.user_id
      AND existing.created_at >= clock_timestamp() - interval '1 hour'
  ) THEN
    RETURN NULL;
  END IF;

  RETURN NEW;
END;
$$;


ALTER FUNCTION "private"."guard_app_error_log_insert"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "private"."retire_stale_requests_on_new_request"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
declare
  r record;
  c record;
begin
  -- أي خطأ هنا يجب ألا يمنع الزبون من إنشاء طلبه: نسجّل تحذيراً ونكمل.
  begin
    for r in
      select sr.id
        from public.service_requests sr
       where sr.requester_id = new.requester_id
         and sr.state in ('draft', 'submitted', 'clarification', 'matching', 'candidates_ready', 'negotiating')
         and not exists (
           select 1 from public.agreements a
            where a.request_id = sr.id and a.state in ('pending', 'active')
         )
       for update of sr skip locked
    loop
      update public.service_requests
         set state = 'cancelled', cancelled_at = now()
       where id = r.id;

      for c in
        select cv.id, cv.requester_id
          from public.conversations cv
         where cv.request_id = r.id
           and cv.state in ('negotiating', 'locked_temp')
      loop
        update public.conversations
           set state = 'read_only', locked_reason = null
         where id = c.id;

        perform public._post_system_message(
          c.id, c.requester_id, 'تم إغلاق هذه المحادثة لأن الزبون بدأ طلباً جديداً.'
        );
      end loop;
    end loop;
  exception when others then
    raise warning 'retire_stale_requests_on_new_request failed: %', sqlerrm;
  end;

  return new;
end;
$$;


ALTER FUNCTION "private"."retire_stale_requests_on_new_request"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."_credit_wallet"("p_user" "uuid", "p_amount" numeric, "p_type" "public"."ledger_entry_type", "p_reference_type" "text", "p_reference_id" "uuid", "p_key" "text") RETURNS numeric
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
declare
  v_balance numeric;
begin
  if p_amount is null or p_amount <= 0 then
    raise exception 'INVALID_AMOUNT' using errcode = 'P0001';
  end if;

  perform pg_advisory_xact_lock(hashtext(p_key));
  if exists (select 1 from ledger_entries where idempotency_key = p_key) then
    return null;
  end if;

  update wallets
     set available_balance = available_balance + p_amount, updated_at = now()
   where user_id = p_user
   returning available_balance into v_balance;
  if not found then
    raise exception 'WALLET_NOT_FOUND' using errcode = 'P0002';
  end if;

  insert into ledger_entries (user_id, entry_type, amount, balance_after, reference_type, reference_id, idempotency_key, created_by)
  values (p_user, p_type, p_amount, v_balance, p_reference_type, p_reference_id, p_key, p_user);

  return v_balance;
end;
$$;


ALTER FUNCTION "public"."_credit_wallet"("p_user" "uuid", "p_amount" numeric, "p_type" "public"."ledger_entry_type", "p_reference_type" "text", "p_reference_id" "uuid", "p_key" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."_job_audit"("p_action" "text", "p_entity_type" "text", "p_entity_id" "uuid", "p_metadata" "jsonb") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
begin
  insert into public.audit_log (actor_id, action, entity_type, entity_id, metadata)
  values (auth.uid(), p_action, p_entity_type, p_entity_id, p_metadata);
end;
$$;


ALTER FUNCTION "public"."_job_audit"("p_action" "text", "p_entity_type" "text", "p_entity_id" "uuid", "p_metadata" "jsonb") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."_job_clean_note"("p_text" "text", "p_max" integer DEFAULT 200) RETURNS "text"
    LANGUAGE "sql" IMMUTABLE
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
  select left(nullif(btrim(coalesce(p_text, '')), ''), p_max);
$$;


ALTER FUNCTION "public"."_job_clean_note"("p_text" "text", "p_max" integer) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."_job_setting_int"("p_key" "text", "p_default" integer) RETURNS integer
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
  select coalesce((select (value)::text::int from public.app_settings where key = p_key), p_default);
$$;


ALTER FUNCTION "public"."_job_setting_int"("p_key" "text", "p_default" integer) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."_like_escape"("p" "text") RETURNS "text"
    LANGUAGE "sql" IMMUTABLE
    AS $$ select regexp_replace(coalesce(p, ''), '([\\%_])', '\\\1', 'g') $$;


ALTER FUNCTION "public"."_like_escape"("p" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."_notify"("p_user" "uuid", "p_type" "text", "p_title" "text", "p_body" "text", "p_payload" "jsonb" DEFAULT '{}'::"jsonb") RETURNS "uuid"
    LANGUAGE "sql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
  insert into public.notifications (user_id, type, payload)
  values (p_user, p_type, coalesce(p_payload, '{}'::jsonb) || jsonb_build_object('title', p_title, 'body', p_body))
  returning id;
$$;


ALTER FUNCTION "public"."_notify"("p_user" "uuid", "p_type" "text", "p_title" "text", "p_body" "text", "p_payload" "jsonb") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."_post_system_message"("p_conversation_id" "uuid", "p_sender" "uuid", "p_body" "text") RETURNS "void"
    LANGUAGE "sql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
  insert into public.messages (conversation_id, sender_id, body, message_type)
  values (p_conversation_id, p_sender, p_body, 'system');
$$;


ALTER FUNCTION "public"."_post_system_message"("p_conversation_id" "uuid", "p_sender" "uuid", "p_body" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."_recompute_user_rating"("p_user" "uuid") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  v_virtual int;
  v_sum numeric;
  v_cnt int;
  v_avg numeric;
begin
  if p_user is null then
    return;
  end if;
  v_virtual := coalesce((select (value)::text::integer from public.app_settings where key = 'rating_virtual_count'), 4);
  select coalesce(sum(r.score), 0), count(*) into v_sum, v_cnt from public.ratings r where r.to_user_id = p_user;
  v_avg := round((v_sum + v_virtual * 5)::numeric / (v_cnt + v_virtual), 2);

  update public.users set rating_avg = v_avg, rating_count = v_cnt where id = p_user;
  update public.provider_profiles set rating_avg = v_avg, rating_count = v_cnt where user_id = p_user;
end;
$$;


ALTER FUNCTION "public"."_recompute_user_rating"("p_user" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."_require_admin"() RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  v_mfa boolean;
begin
  if auth.uid() is null
     or not exists (select 1 from public.users u
                     where u.id = auth.uid() and u.is_admin
                       and u.deleted_at is null and coalesce(u.status, 'active') = 'active') then
    raise exception 'FORBIDDEN' using errcode = '42501';
  end if;

  select coalesce((select (value)::text::boolean from public.app_settings where key = 'dashboard_require_mfa'), false)
    into v_mfa;
  if v_mfa and coalesce(auth.jwt() ->> 'aal', 'aal1') <> 'aal2' then
    raise exception 'MFA_REQUIRED' using errcode = '42501';
  end if;
end;
$$;


ALTER FUNCTION "public"."_require_admin"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."_require_dashboard_operator"() RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  v_mfa_count integer;
  v_mfa_enabled boolean;
begin
  if auth.uid() is null or not exists (
    select 1
    from public.users u
    where u.id = auth.uid()
      and u.is_admin = true
      and u.admin_role in ('owner', 'support')
      and u.deleted_at is null
      and coalesce(u.status, 'active') = 'active'
  ) then
    raise exception 'FORBIDDEN' using errcode = '42501';
  end if;

  select count(*), coalesce(bool_and(value = 'true'::jsonb), false)
    into v_mfa_count, v_mfa_enabled
  from public.app_settings
  where key = 'dashboard_require_mfa';

  if v_mfa_count <> 1
     or not v_mfa_enabled
     or coalesce(auth.jwt() ->> 'aal', 'aal1') <> 'aal2' then
    raise exception 'MFA_REQUIRED' using errcode = '42501';
  end if;
end;
$$;


ALTER FUNCTION "public"."_require_dashboard_operator"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."_require_owner"() RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
begin
  perform public._require_admin();
  if not exists (select 1 from public.users u where u.id = auth.uid() and coalesce(u.admin_role, 'owner') = 'owner') then
    raise exception 'OWNER_ONLY' using errcode = '42501';
  end if;
end;
$$;


ALTER FUNCTION "public"."_require_owner"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."admin_add_job_blocked_word"("p_word" "text", "p_whole_word" boolean DEFAULT false) RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
declare
  v_word text := btrim(coalesce(p_word, ''));
  v_id uuid;
begin
  perform public._require_owner();
  if char_length(v_word) not between 2 and 60 or char_length(public.job_normalize_text(v_word)) < 2 then
    raise exception 'WORD_TOO_SHORT' using errcode = '22023';
  end if;
  if exists (select 1 from public.job_blocked_words w
              where public.job_normalize_text(w.word) = public.job_normalize_text(v_word)) then
    raise exception 'WORD_EXISTS' using errcode = 'P0001';
  end if;

  insert into public.job_blocked_words (word, whole_word)
  values (v_word, coalesce(p_whole_word, false))
  returning id into v_id;

  perform public._job_audit('admin_add_job_blocked_word', 'job_blocked_word', v_id,
    jsonb_build_object('whole_word', coalesce(p_whole_word, false)));
  return jsonb_build_object('id', v_id, 'word', v_word, 'whole_word', coalesce(p_whole_word, false));
end;
$$;


ALTER FUNCTION "public"."admin_add_job_blocked_word"("p_word" "text", "p_whole_word" boolean) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."admin_adjust_wallet"("p_user" "uuid", "p_amount" numeric, "p_reason" "text") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  v_max numeric;
  v_w public.wallets;
  v_new numeric;
  v_ref uuid := gen_random_uuid();
  v_ledger uuid;
begin
  perform public._require_owner();
  if p_amount is null or p_amount = 0 then
    raise exception 'INVALID_AMOUNT' using errcode = 'P0001';
  end if;
  v_max := coalesce((select (value)::text::numeric from public.app_settings where key = 'admin_adjust_wallet_max'), 100000);
  if abs(p_amount) > v_max then
    raise exception 'AMOUNT_TOO_LARGE' using errcode = 'P0001';
  end if;
  if length(btrim(coalesce(p_reason, ''))) < 5 then
    raise exception 'REASON_REQUIRED' using errcode = 'P0001';
  end if;

  select * into v_w from public.wallets where user_id = p_user for update;
  if not found then
    raise exception 'WALLET_NOT_FOUND' using errcode = 'P0002';
  end if;
  v_new := v_w.available_balance + p_amount;
  if v_new < 0 then
    raise exception 'INSUFFICIENT_BALANCE' using errcode = 'P0001';
  end if;

  update public.wallets set available_balance = v_new, updated_at = now() where user_id = p_user;

  insert into public.ledger_entries
    (user_id, entry_type, amount, currency, balance_after, reference_type, reference_id, idempotency_key, created_by)
  values
    (p_user,
     (case when p_amount > 0 then 'adjustment_credit' else 'adjustment_debit' end)::public.ledger_entry_type,
     abs(p_amount), v_w.currency, v_new, 'admin_adjustment', v_ref, 'admin_adjust_' || v_ref::text, auth.uid())
  returning id into v_ledger;

  insert into public.audit_log (actor_id, action, entity_type, entity_id, metadata)
  values (auth.uid(), 'admin_adjust_wallet', 'user', p_user,
          jsonb_build_object('amount', p_amount, 'balance_after', v_new, 'reason', btrim(p_reason), 'ledger_id', v_ledger));

  return jsonb_build_object('user_id', p_user, 'balance_after', v_new, 'ledger_id', v_ledger);
end;
$$;


ALTER FUNCTION "public"."admin_adjust_wallet"("p_user" "uuid", "p_amount" numeric, "p_reason" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."admin_dashboard_stats"("p_days" integer DEFAULT 30, "p_stale_hours" integer DEFAULT 48, "p_include_owner" boolean DEFAULT false) RETURNS "jsonb"
    LANGUAGE "plpgsql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
declare
  v_tz constant text := 'Asia/Damascus';
  v_categories constant text[] := array[
    'تعليم', 'تصليح وصيانة', 'نقل', 'تنظيف', 'معاملات وخدمات حكومية', 'ترجمة',
    'تصميم وبرمجة', 'صحة وجمال', 'منزل وحديقة', 'سيارات ومركبات', 'خدمات تجارية',
    'خدمات شخصية', 'أخرى'
  ];
  v_regions constant text[] := array[
    'دمشق', 'حلب', 'حمص', 'حماه', 'اللاذقية', 'طرطوس', 'إدلب', 'درعا', 'السويداء',
    'القنيطرة', 'دير الزور', 'الرقة', 'الحسكة'
  ];
  v_days integer := greatest(0, least(coalesce(p_days, 30), 3650));
  v_stale integer := greatest(1, least(coalesce(p_stale_hours, 48), 720));
  v_gran text;
  v_step interval;
  v_fmt text;
  v_local_now timestamp;
  v_series_start timestamp;
  v_series_end timestamp;
  v_series_truncated boolean := false;
  v_since timestamptz;
  v_req_from timestamptz;
  v_commission_max numeric;
  v_hide_below numeric;
  v_hide_min integer;
  v_result jsonb;
begin
  v_gran := case when v_days between 1 and 90 then 'day' else 'month' end;
  v_step := case when v_gran = 'day' then interval '1 day' else interval '1 month' end;
  v_fmt := case when v_gran = 'day' then 'YYYY-MM-DD' else 'YYYY-MM' end;
  v_local_now := now() at time zone v_tz;
  v_series_end := date_trunc(v_gran, v_local_now);

  if v_days > 0 then
    v_series_start := date_trunc(v_gran, v_local_now - make_interval(days => greatest(v_days - 1, 0)));
  else
    v_series_start := date_trunc('month', coalesce(
      least(
        (select min(created_at) from public.service_requests),
        (select min(created_at) from public.users)
      ),
      now()
    ) at time zone v_tz);
    -- كل التاريخ: لا نبني سلسلة زمنية أطول من 36 شهراً.
    if v_series_start < date_trunc('month', v_local_now) - interval '35 months' then
      v_series_start := date_trunc('month', v_local_now) - interval '35 months';
      v_series_truncated := true;
    end if;
  end if;

  v_since := case
    when v_days = 0 then '-infinity'::timestamptz
    when v_gran = 'day' then v_series_start at time zone v_tz
    else now() - make_interval(days => v_days)
  end;
  -- نافذة الفترة السابقة (بالطول نفسه) لمقارنة نمو الطلب؛ لا تُستعمل مع "كل التاريخ".
  v_req_from := case
    when v_days = 0 then v_since
    else v_since - make_interval(days => v_days)
  end;

  -- إعدادات تحدد ظهور مقدمي الخدمة في البحث (نفس تعبيرات القراءة في migrations المطابقة وقيمها الافتراضية).
  begin
    select (value)::text::numeric into v_commission_max
      from public.app_settings where key = 'commission_max';
  exception when others then
    v_commission_max := null;
  end;
  begin
    select (value)::text::numeric into v_hide_below
      from public.app_settings where key = 'hide_provider_below_rating';
    select (value)::text::integer into v_hide_min
      from public.app_settings where key = 'hide_provider_min_ratings';
  exception when others then
    v_hide_below := null;
    v_hide_min := null;
  end;
  v_hide_below := coalesce(v_hide_below, 3);
  v_hide_min := coalesce(v_hide_min, 5);

  with
  -- ---------------------------------------------------------------- الطلبات
  req as (
    select sr.id,
           sr.created_at,
           (sr.created_at >= v_since) as in_current,
           sr.state::text as state,
           case when btrim(sr.region) = any (v_regions) then btrim(sr.region) end as region,
           case when (sr.structured_data->>'category') = any (v_categories)
                then sr.structured_data->>'category' end as category,
           (coalesce(sr.structured_data, 'null'::jsonb) = 'null'::jsonb) as analysis_missing,
           coalesce(sr.structured_data->'ai_failed' = 'true'::jsonb, false) as ai_failed
      from public.service_requests sr
     where sr.created_at >= v_req_from
  ),
  flags as (
    select r.*,
           exists (select 1 from public.candidates c where c.request_id = r.id) as has_cand,
           exists (select 1 from public.conversations cv where cv.request_id = r.id) as has_conv
      from req r
  ),
  -- فئات متبادلة الاستبعاد: أول شرط ينطبق يحسم الصنف، فلا يُحسب الطلب في أكثر من نتيجة.
  classified as (
    select f.*,
           case
             when f.state = 'completed' then 'completed'
             when f.state in ('active', 'completion_pending_rating') then 'agreed_active'
             when f.state = 'cancelled' then 'cancelled'
             when f.state = 'expired' then 'expired'
             when f.created_at > now() - make_interval(hours => v_stale) then 'in_progress'
             when f.has_conv then 'contact_no_agreement'
             when f.has_cand then 'candidates_no_contact'
             when f.ai_failed then 'no_candidates_ai_failed'
             when f.analysis_missing then 'no_candidates_incomplete'
             else 'no_candidates_unconfirmed'
           end as outcome
      from flags f
  ),
  cur as (select * from classified where in_current),
  prev_by_cat as (
    select category, count(*) as n from classified where not in_current and category is not null group by category
  ),
  -- ---------------------------------------------------------------- مقدمو الخدمة
  prov as (
    select u.id,
           case when btrim(u.region) = any (v_regions) then btrim(u.region) end as region,
           (pp.user_id is not null) as has_profile,
           coalesce(pp.is_available, false) as is_available,
           coalesce(w.available_balance, 0) as balance,
           (u.rating_count >= v_hide_min and u.rating_avg < v_hide_below) as hidden_low_rating,
           exists (select 1 from public.provider_services ps where ps.provider_id = u.id and ps.is_active) as has_service
      from public.users u
      left join public.provider_profiles pp on pp.user_id = u.id
      left join public.wallets w on w.user_id = u.id
     where not u.is_admin and u.is_provider and u.status = 'active' and u.deleted_at is null
  ),
  prov_state as (
    select p.*,
           case
             when not p.has_profile then 'no_profile'
             when not p.has_service then 'no_active_service'
             when not p.is_available then 'unavailable'
             when v_commission_max is not null and p.balance < v_commission_max then 'low_balance'
             when p.hidden_low_rating then 'hidden_low_rating'
             else 'searchable'
           end as search_state
      from prov p
  ),
  -- محافظة الخدمة نفسها (structured_data.region) إن كانت من القائمة المعتمدة. وإن لم تُحدَّد تُستعمل محافظة حساب المقدم.
  -- (تحقق من قاعدة الإنتاج: users.region فارغ لمقدمي الخدمة بينما structured_data.region معبّأ في معظم الخدمات.)
  provider_cats as (
    select distinct ps.provider_id,
           ps.structured_data->>'category' as category,
           case when btrim(ps.structured_data->>'region') = any (v_regions) then btrim(ps.structured_data->>'region') end as service_region
      from public.provider_services ps
     where ps.is_active and (ps.structured_data->>'category') = any (v_categories)
  ),
  -- المحافظات التي يعمل فيها كل مقدم: محافظات خدماته الفعّالة، وإن لم تحدد أي خدمة محافظة فمحافظة حسابه.
  -- المقدم الذي يخدم أكثر من محافظة يُحسب في كل منها.
  provider_regions_raw as (
    select p.id as provider_id,
           p.search_state,
           coalesce(
             case when btrim(ps.structured_data->>'region') = any (v_regions) then btrim(ps.structured_data->>'region') end,
             p.region
           ) as region
      from prov_state p
      left join public.provider_services ps on ps.provider_id = p.id and ps.is_active
  ),
  provider_regions as (
    select distinct rg.provider_id, rg.search_state, rg.region
      from provider_regions_raw rg
     where rg.region is not null
        or not exists (select 1 from provider_regions_raw rg2 where rg2.provider_id = rg.provider_id and rg2.region is not null)
  ),
  supply_by_cat as (
    select pc.category, count(distinct p.id) as providers
      from prov_state p join provider_cats pc on pc.provider_id = p.id
     where p.search_state = 'searchable'
     group by pc.category
  ),
  supply_by_cat_region as (
    select pc.category, coalesce(pc.service_region, p.region) as region, count(distinct p.id) as providers
      from prov_state p join provider_cats pc on pc.provider_id = p.id
     where p.search_state = 'searchable'
     group by pc.category, coalesce(pc.service_region, p.region)
  ),
  supply_by_region as (
    select pr.region,
           count(distinct pr.provider_id) as active,
           count(distinct pr.provider_id) filter (where pr.search_state = 'searchable') as searchable
      from provider_regions pr group by pr.region
  ),
  -- ---------------------------------------------------------------- جداول الطلب
  cat_stats as (
    select c.category,
           count(*) as requests,
           count(*) filter (where c.outcome in ('completed', 'agreed_active')) as agreed,
           count(*) filter (where c.outcome <> 'in_progress') as resolved,
           count(*) filter (where c.outcome in ('no_candidates_unconfirmed', 'no_candidates_ai_failed', 'no_candidates_incomplete')) as no_candidates
      from cur c where c.category is not null group by c.category
  ),
  region_stats as (
    select c.region,
           count(*) as requests,
           count(*) filter (where c.outcome in ('completed', 'agreed_active')) as agreed,
           count(*) filter (where c.outcome <> 'in_progress') as resolved,
           count(*) filter (where c.outcome in ('no_candidates_unconfirmed', 'no_candidates_ai_failed', 'no_candidates_incomplete')) as no_candidates
      from cur c group by c.region
  ),
  cell_stats as (
    select c.category, c.region,
           count(*) as requests,
           count(*) filter (where c.outcome in ('no_candidates_unconfirmed', 'no_candidates_ai_failed', 'no_candidates_incomplete')) as no_candidates
      from cur c where c.category is not null group by c.category, c.region
  ),
  -- ---------------------------------------------------------------- السلاسل الزمنية
  buckets as (
    select b from generate_series(v_series_start, v_series_end, v_step) as b
  )
  select jsonb_build_object(
    'meta', jsonb_build_object(
      'generated_at', now(),
      'days', v_days,
      'granularity', v_gran,
      'timezone', v_tz,
      'stale_hours', v_stale,
      'series_truncated', v_series_truncated,
      'commission_max', v_commission_max
    ),
    'users', jsonb_build_object(
      'accounts_total', (select count(*) from public.users where not is_admin),
      'active_customers', (select count(*) from public.users where not is_admin and not is_provider and status = 'active' and deleted_at is null),
      'active_providers', (select count(*) from public.users where not is_admin and is_provider and status = 'active' and deleted_at is null),
      'suspended', (select count(*) from public.users where not is_admin and status = 'suspended' and deleted_at is null),
      'deleted', (select count(*) from public.users where not is_admin and (deleted_at is not null or status = 'deleted')),
      'new_in_period', (select count(*) from public.users where not is_admin and created_at >= v_since),
      'series', (
        select coalesce(jsonb_agg(jsonb_build_object('d', to_char(t.b, v_fmt), 'n', t.n) order by t.b), '[]'::jsonb)
          from (
            select bk.b, count(u.id) as n
              from buckets bk
              left join public.users u
                on date_trunc(v_gran, u.created_at at time zone v_tz) = bk.b
               and not u.is_admin and u.created_at >= v_since
             group by bk.b
          ) t
      )
    ),
    'providers', jsonb_build_object(
      'states', (
        select coalesce(jsonb_object_agg(t.search_state, t.n), '{}'::jsonb)
          from (select search_state, count(*) as n from prov_state group by search_state) t
      ),
      'searchable_without_category', (
        select count(*) from prov_state p
         where p.search_state = 'searchable'
           and not exists (select 1 from provider_cats pc where pc.provider_id = p.id)
      ),
      'by_region', (
        select coalesce(jsonb_agg(jsonb_build_object(
                 'region', coalesce(s.region, 'غير محدد'), 'active', s.active, 'searchable', s.searchable
               ) order by s.active desc, s.region), '[]'::jsonb)
          from supply_by_region s
      )
    ),
    'requests', jsonb_build_object(
      'total', (select count(*) from cur),
      'outcomes', (
        select coalesce(jsonb_object_agg(t.outcome, t.n), '{}'::jsonb)
          from (select outcome, count(*) as n from cur group by outcome) t
      ),
      'uncategorized', jsonb_build_object(
        'analysis_missing', (select count(*) from cur where category is null and analysis_missing),
        'ai_failed', (select count(*) from cur where category is null and not analysis_missing and ai_failed),
        'other', (select count(*) from cur where category is null and not analysis_missing and not ai_failed)
      ),
      'series', (
        select coalesce(jsonb_agg(jsonb_build_object(
                 'd', to_char(t.b, v_fmt), 'created', t.created, 'agreements', t.agreements
               ) order by t.b), '[]'::jsonb)
          from (
            select bk.b,
                   (select count(*) from cur c where date_trunc(v_gran, c.created_at at time zone v_tz) = bk.b) as created,
                   (select count(*) from public.agreements a
                     where a.state = 'active' and a.responded_at is not null and a.responded_at >= v_since
                       and date_trunc(v_gran, a.responded_at at time zone v_tz) = bk.b) as agreements
              from buckets bk
          ) t
      ),
      'by_hour', (
        select coalesce(jsonb_agg(t.n order by t.h), '[]'::jsonb)
          from (
            select h, count(c.id) as n
              from generate_series(0, 23) h
              left join cur c on extract(hour from c.created_at at time zone v_tz)::int = h
             group by h
          ) t
      ),
      'by_dow', (
        select coalesce(jsonb_agg(t.n order by t.d), '[]'::jsonb)
          from (
            select d, count(c.id) as n
              from generate_series(0, 6) d
              left join cur c on extract(dow from c.created_at at time zone v_tz)::int = d
             group by d
          ) t
      ),
      'by_dow_period', (
        select coalesce(jsonb_agg(jsonb_build_object('dow', t.d, 'period', t.p, 'n', t.n)), '[]'::jsonb)
          from (
            select extract(dow from c.created_at at time zone v_tz)::int as d,
                   case
                     when extract(hour from c.created_at at time zone v_tz) < 6 then 0
                     when extract(hour from c.created_at at time zone v_tz) < 12 then 1
                     when extract(hour from c.created_at at time zone v_tz) < 18 then 2
                     else 3
                   end as p,
                   count(*) as n
              from cur c group by 1, 2
          ) t
      )
    ),
    'categories', (
      select coalesce(jsonb_agg(jsonb_build_object(
               'category', s.category,
               'requests', s.requests,
               'prev_requests', case when v_days > 0 then coalesce(pv.n, 0) end,
               'agreed', s.agreed,
               'resolved', s.resolved,
               'no_candidates', s.no_candidates,
               'searchable_providers', coalesce(sp.providers, 0)
             ) order by s.requests desc, s.category), '[]'::jsonb)
        from cat_stats s
        left join prev_by_cat pv on pv.category = s.category
        left join supply_by_cat sp on sp.category = s.category
    ),
    'regions', (
      select coalesce(jsonb_agg(jsonb_build_object(
               'region', coalesce(s.region, 'غير محدد'),
               'requests', s.requests,
               'agreed', s.agreed,
               'resolved', s.resolved,
               'no_candidates', s.no_candidates,
               'searchable_providers', coalesce(sr.searchable, 0)
             ) order by s.requests desc, s.region), '[]'::jsonb)
        from region_stats s
        left join supply_by_region sr on sr.region is not distinct from s.region
    ),
    'cells', (
      select coalesce(jsonb_agg(jsonb_build_object(
               'category', t.category,
               'region', coalesce(t.region, 'غير محدد'),
               'requests', t.requests,
               'no_candidates', t.no_candidates,
               'searchable_providers', t.providers
             ) order by t.requests desc, t.category, t.region), '[]'::jsonb)
        from (
          select s.category, s.region, s.requests, s.no_candidates, coalesce(sp.providers, 0) as providers
            from cell_stats s
            left join supply_by_cat_region sp on sp.category = s.category and sp.region = s.region
           order by s.requests desc, s.category, s.region
           limit 40
        ) t
    ),
    'agreements', jsonb_build_object(
      'by_state', (
        select coalesce(jsonb_object_agg(t.s, t.n), '{}'::jsonb)
          from (select a.state::text as s, count(*) as n from public.agreements a where a.created_at >= v_since group by 1) t
      )
    ),
    'verification', jsonb_build_object(
      'latest_by_status', (
        select coalesce(jsonb_object_agg(t.s, t.n), '{}'::jsonb)
          from (
            select v.status::text as s, count(*) as n
              from (select distinct on (user_id) user_id, status
                      from public.verifications order by user_id, created_at desc) v
             group by 1
          ) t
      )
    ),
    'reports', jsonb_build_object(
      'open_total', (select count(*) from public.reports where status = 'open'),
      'by_status', (
        select coalesce(jsonb_object_agg(t.s, t.n), '{}'::jsonb)
          from (select status::text as s, count(*) as n from public.reports where created_at >= v_since group by 1) t
      )
    ),
    -- تقييمات الزبائن لمقدمي الخدمة فقط (from = صاحب الطلب)، دون التقييمات التلقائية.
    'ratings', (
      select jsonb_build_object(
               'count', count(*),
               'avg', round(avg(t.score)::numeric, 2),
               'satisfied', count(*) filter (where t.score >= 4),
               'distribution', coalesce(
                 (select jsonb_object_agg(d.score::text, d.n)
                    from (
                      select r2.score, count(*) as n
                        from public.ratings r2
                        join public.service_requests s2 on s2.id = r2.request_id
                       where r2.from_user_id = s2.requester_id and not r2.auto_completed and r2.created_at >= v_since
                       group by r2.score
                    ) d),
                 '{}'::jsonb)
             )
        from (
          select r.score
            from public.ratings r
            join public.service_requests s on s.id = r.request_id
           where r.from_user_id = s.requester_id and not r.auto_completed and r.created_at >= v_since
        ) t
    )
  ) into v_result;

  if p_include_owner then
    v_result := v_result || jsonb_build_object('owner', jsonb_build_object(
      'finance', jsonb_build_object(
        'commission_total', (
          select coalesce(sum(l.amount), 0) from public.ledger_entries l
           where l.entry_type = 'commission_debit' and l.created_at >= v_since
        ),
        'topup_total', (
          select coalesce(sum(l.amount), 0) from public.ledger_entries l
           where l.entry_type = 'topup_credit' and l.created_at >= v_since
        ),
        'wallets_total', (
          select coalesce(sum(w.available_balance), 0)
            from public.wallets w join public.users u on u.id = w.user_id and not u.is_admin
        )
      ),
      'ai', jsonb_build_object(
        'rate_limit_events', (
          select count(*) from public.app_error_log e
           where e.operation = 'analyze_service_request' and e.created_at >= v_since
        )
      )
    ));
  end if;

  return v_result;
end;
$$;


ALTER FUNCTION "public"."admin_dashboard_stats"("p_days" integer, "p_stale_hours" integer, "p_include_owner" boolean) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."admin_delete_job"("p_job_id" "uuid", "p_reason" "text" DEFAULT NULL::"text") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
declare
  v_job public.job_posts;
begin
  perform public._require_admin();
  select * into v_job from public.job_posts where id = p_job_id for update;
  if not found then
    raise exception 'JOB_NOT_FOUND' using errcode = 'P0002';
  end if;

  perform public._job_audit('admin_delete_job', 'job_post', p_job_id,
    jsonb_build_object('title', v_job.title, 'owner_id', v_job.user_id, 'region', v_job.region,
                       'status', v_job.status, 'reason', public._job_clean_note(p_reason)));
  delete from public.job_posts where id = p_job_id;
  return jsonb_build_object('job_id', p_job_id, 'deleted', true);
end;
$$;


ALTER FUNCTION "public"."admin_delete_job"("p_job_id" "uuid", "p_reason" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."admin_delete_job_ad"("p_id" "uuid") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
declare
  v_ad public.job_ads;
begin
  perform public._require_owner();
  delete from public.job_ads where id = p_id returning * into v_ad;
  if not found then
    raise exception 'AD_NOT_FOUND' using errcode = 'P0002';
  end if;
  perform public._job_audit('admin_delete_job_ad', 'job_ad', p_id, jsonb_build_object('title', v_ad.title));
  return jsonb_build_object('id', p_id, 'deleted', true);
end;
$$;


ALTER FUNCTION "public"."admin_delete_job_ad"("p_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."admin_delete_job_blocked_word"("p_id" "uuid") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
begin
  perform public._require_owner();
  delete from public.job_blocked_words where id = p_id;
  if not found then
    raise exception 'WORD_NOT_FOUND' using errcode = 'P0002';
  end if;
  perform public._job_audit('admin_delete_job_blocked_word', 'job_blocked_word', p_id, '{}'::jsonb);
  return jsonb_build_object('id', p_id, 'deleted', true);
end;
$$;


ALTER FUNCTION "public"."admin_delete_job_blocked_word"("p_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."admin_delete_user"("p_user_id" "uuid") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
declare
  v_target public.users%rowtype;
  v_ongoing int;
begin
  if p_user_id is null then
    raise exception 'INVALID_USER_ID' using errcode = '22023';
  end if;

  select * into v_target
    from public.users
   where id = p_user_id
   for update;

  if not found then
    raise exception 'USER_NOT_FOUND' using errcode = 'P0002';
  end if;

  if v_target.is_admin then
    raise exception 'ADMIN_ACCOUNT_PROTECTED' using errcode = '42501';
  end if;

  if v_target.deleted_at is not null or v_target.status = 'deleted' then
    raise exception 'USER_ALREADY_DELETED' using errcode = 'P0001';
  end if;

  select count(*) into v_ongoing
    from public.agreements a
    join public.service_requests sr on sr.id = a.request_id
   where (a.requester_id = p_user_id or a.provider_id = p_user_id)
     and (
       a.state = 'pending'
       or (a.state = 'active' and sr.state in ('active', 'agreement_pending_provider'))
     );

  if v_ongoing > 0 then
    raise exception 'ACTIVE_WORK_IN_PROGRESS' using errcode = 'P0001';
  end if;

  delete from public.push_tokens where user_id = p_user_id;
  delete from public.notifications where user_id = p_user_id;
  delete from public.phone_shares where from_user_id = p_user_id;
  delete from public.provider_services where provider_id = p_user_id;

  update public.provider_profiles
     set bio = null, is_available = false
   where user_id = p_user_id;

  update public.users
     set full_name = 'حساب محذوف',
         display_name = null,
         display_name_normalized = null,
         phone = null,
         region = null,
         avatar_url = null,
         is_provider = false,
         status = 'deleted',
         deleted_at = now()
   where id = p_user_id;

  delete from auth.identities where user_id = p_user_id;
  delete from auth.sessions where user_id = p_user_id;
  update auth.users
     set email = 'deleted+' || id::text || '@deleted.invalid',
         phone = null,
         raw_user_meta_data = '{}'::jsonb,
         raw_app_meta_data = jsonb_build_object('deleted', true),
         banned_until = 'infinity'
   where id = p_user_id;
end;
$$;


ALTER FUNCTION "public"."admin_delete_user"("p_user_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."admin_find_users"("p_q" "text") RETURNS "jsonb"
    LANGUAGE "plpgsql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  v_q text := btrim(coalesce(p_q, ''));
  v_like text;
  v_digits text;
begin
  perform public._require_admin();
  if length(v_q) < 2 then
    return '[]'::jsonb;
  end if;
  v_like := '%' || regexp_replace(v_q, '([\\%_])', '\\\1', 'g') || '%';
  v_digits := regexp_replace(regexp_replace(regexp_replace(v_q, '\D', '', 'g'), '^00963', ''), '^(963|0+)', '');

  return coalesce((
    select jsonb_agg(x.j)
    from (
      select jsonb_build_object(
               'id', u.id, 'name', coalesce(nullif(u.display_name, ''), nullif(u.full_name, ''), '—'), 'phone', u.phone,
               'email', au.email, 'is_provider', u.is_provider, 'status', u.status,
               'deleted', u.deleted_at is not null) as j
        from public.users u
        left join auth.users au on au.id = u.id
       where coalesce(nullif(u.display_name, ''), u.full_name) ilike v_like or u.full_name ilike v_like
          or au.email ilike v_like
          or (length(v_digits) >= 3 and u.phone like '%' || v_digits || '%')
       order by u.created_at desc
       limit 10
    ) x), '[]'::jsonb);
end;
$$;


ALTER FUNCTION "public"."admin_find_users"("p_q" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."admin_force_complete_request"("p_request_id" "uuid", "p_reason" "text") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  v_sr public.service_requests;
  v_ag public.agreements;
  v_days int;
begin
  perform public._require_owner();
  if length(btrim(coalesce(p_reason, ''))) < 5 then
    raise exception 'REASON_REQUIRED' using errcode = 'P0001';
  end if;

  select * into v_sr from public.service_requests where id = p_request_id for update;
  if not found then
    raise exception 'REQUEST_NOT_FOUND' using errcode = 'P0002';
  end if;
  if v_sr.state::text not in ('active', 'completion_pending_rating') then
    raise exception 'INVALID_STATE' using errcode = 'P0001';
  end if;
  select * into v_ag from public.agreements a
   where a.request_id = p_request_id and a.state = 'active' order by a.created_at desc limit 1;
  if not found then
    raise exception 'NO_ACTIVE_AGREEMENT' using errcode = 'P0001';
  end if;

  v_days := coalesce((select (value)::text::integer from public.app_settings
                       where key = 'chat_writable_after_completion_days'), 7);

  update public.service_requests
     set state = 'completed', completed_at = coalesce(completed_at, now())
   where id = p_request_id;
  update public.provider_profiles
     set completed_services_count = completed_services_count + 1
   where user_id = v_ag.provider_id;
  update public.conversations
     set writable_until = now() + make_interval(days => v_days)
   where id = v_ag.conversation_id;
  perform public._post_system_message(v_ag.conversation_id, auth.uid(), 'اعتمدت الإدارة إنهاء الطلب.');

  insert into public.audit_log (actor_id, action, entity_type, entity_id, metadata)
  values (auth.uid(), 'admin_force_complete_request', 'service_request', p_request_id,
          jsonb_build_object('reason', btrim(p_reason), 'previous_state', v_sr.state::text));

  return jsonb_build_object('request_id', p_request_id, 'state', 'completed');
end;
$$;


ALTER FUNCTION "public"."admin_force_complete_request"("p_request_id" "uuid", "p_reason" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."admin_get_jobs_settings"() RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
begin
  perform public._require_admin();
  return jsonb_build_object(
    'jobs_enabled', coalesce((select (value)::text::boolean from public.app_settings where key = 'jobs_enabled'), false),
    'jobs_ad_every_n', public._job_setting_int('jobs_ad_every_n', 5),
    'jobs_max_active_per_user', public._job_setting_int('jobs_max_active_per_user', 5),
    'jobs_expiry_days', public._job_setting_int('jobs_expiry_days', 30),
    'jobs_report_auto_hide_threshold', public._job_setting_int('jobs_report_auto_hide_threshold', 3));
end;
$$;


ALTER FUNCTION "public"."admin_get_jobs_settings"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."admin_get_report_case"("p_report_id" "uuid") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  v_r public.reports;
  v_ag public.agreements;
  v_sr public.service_requests;
begin
  perform public._require_admin();

  select * into v_r from public.reports where id = p_report_id;
  if not found then
    raise exception 'REPORT_NOT_FOUND' using errcode = 'P0002';
  end if;

  select * into v_sr from public.service_requests where id = v_r.request_id;
  select * into v_ag from public.agreements a where a.request_id = v_r.request_id order by a.created_at desc limit 1;

  insert into public.audit_log (actor_id, action, entity_type, entity_id, metadata)
  values (auth.uid(), 'admin_view_report_case', 'report', p_report_id, jsonb_build_object('request_id', v_r.request_id));

  return jsonb_build_object(
    'report_id', v_r.id,
    'parties', (
      select coalesce(jsonb_agg(x.j order by x.ord), '[]'::jsonb)
      from (
        select p.ord,
          jsonb_build_object(
            'id', u.id,
            'name', coalesce(nullif(coalesce(nullif(u.display_name, ''), u.full_name), ''), '—'),
            'phone', u.phone,
            'role', case when u.id = v_ag.requester_id then 'زبون' when u.id = v_ag.provider_id then 'مقدم خدمة' else null end,
            'is_reporter', u.id = v_r.reporter_id,
            'rating_avg', u.rating_avg,
            'rating_count', u.rating_count,
            'shared_phone', v_ag.id is not null and exists (
              select 1 from public.phone_shares s where s.agreement_id = v_ag.id and s.from_user_id = u.id),
            'reports_against', (select count(*) from public.reports x2 where x2.target_user_id = u.id and x2.id <> v_r.id)
          ) as j
        from (values (1, v_r.reporter_id), (2, v_r.target_user_id)) as p(ord, uid)
        join public.users u on u.id = p.uid
      ) x
    ),
    'timeline', jsonb_build_object(
      'agreement_created_at', v_ag.created_at,
      'agreement_responded_at', v_ag.responded_at,
      'provider_finished_at', v_sr.provider_finished_at,
      'completed_at', v_sr.completed_at,
      'report_created_at', v_r.created_at,
      'request_state', v_sr.state::text
    ),
    'ratings', coalesce((
      select jsonb_agg(jsonb_build_object(
               'from_name', coalesce(nullif(coalesce(nullif(fu.display_name, ''), fu.full_name), ''), '—'),
               'to_name', coalesce(nullif(coalesce(nullif(tu.display_name, ''), tu.full_name), ''), '—'),
               'score', r.score, 'comment', r.comment, 'created_at', r.created_at) order by r.created_at)
        from public.ratings r
        join public.users fu on fu.id = r.from_user_id
        join public.users tu on tu.id = r.to_user_id
       where r.request_id = v_r.request_id), '[]'::jsonb),
    'messages', coalesce((
      select jsonb_agg(m.j order by m.created_at)
        from (
          select ms.created_at,
                 jsonb_build_object(
                   'sender', case when ms.message_type::text = 'system' then 'النظام'
                                  else coalesce(nullif(coalesce(nullif(su.display_name, ''), su.full_name), ''), '—') end,
                   'body', ms.body,
                   'created_at', ms.created_at,
                   'is_system', ms.message_type::text = 'system') as j
            from public.messages ms
            left join public.users su on su.id = ms.sender_id
           where ms.conversation_id = v_ag.conversation_id
           order by ms.created_at desc
           limit 80
        ) m), '[]'::jsonb)
  );
end;
$$;


ALTER FUNCTION "public"."admin_get_report_case"("p_report_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."admin_get_request"("p_request_id" "uuid") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  v_sr public.service_requests;
  v_conv uuid;
begin
  perform public._require_admin();
  select * into v_sr from public.service_requests where id = p_request_id;
  if not found then
    raise exception 'REQUEST_NOT_FOUND' using errcode = 'P0002';
  end if;
  select a.conversation_id into v_conv from public.agreements a
   where a.request_id = p_request_id order by a.created_at desc limit 1;

  insert into public.audit_log (actor_id, action, entity_type, entity_id, metadata)
  values (auth.uid(), 'admin_view_request', 'service_request', p_request_id, '{}'::jsonb);

  return jsonb_build_object(
    'request', jsonb_build_object(
      'id', v_sr.id, 'state', v_sr.state::text, 'raw_text', v_sr.raw_text, 'region', v_sr.region,
      'created_at', v_sr.created_at, 'completed_at', v_sr.completed_at,
      'provider_finished_at', v_sr.provider_finished_at,
      'requester', (select jsonb_build_object('id', u.id, 'name', coalesce(nullif(u.display_name, ''), u.full_name), 'phone', u.phone)
                      from public.users u where u.id = v_sr.requester_id)),
    'agreements', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', a.id, 'state', a.state::text, 'price', a.price, 'commission_amount', a.commission_amount,
               'currency', a.currency, 'created_at', a.created_at, 'responded_at', a.responded_at,
               'provider', (select jsonb_build_object('id', u.id, 'name', coalesce(nullif(u.display_name, ''), u.full_name), 'phone', u.phone)
                              from public.users u where u.id = a.provider_id),
               'ledger', coalesce((select jsonb_agg(jsonb_build_object(
                                     'type', le.entry_type::text, 'amount', le.amount, 'at', le.created_at)
                                   order by le.created_at)
                                     from public.ledger_entries le where le.reference_id = a.id), '[]'::jsonb))
             order by a.created_at desc)
        from public.agreements a where a.request_id = p_request_id), '[]'::jsonb),
    'ratings', coalesce((
      select jsonb_agg(jsonb_build_object(
               'from_name', coalesce(nullif(coalesce(nullif(fu.display_name, ''), fu.full_name), ''), '—'), 'to_name', coalesce(nullif(coalesce(nullif(tu.display_name, ''), tu.full_name), ''), '—'),
               'score', r.score, 'comment', r.comment, 'created_at', r.created_at) order by r.created_at)
        from public.ratings r
        join public.users fu on fu.id = r.from_user_id
        join public.users tu on tu.id = r.to_user_id
       where r.request_id = p_request_id), '[]'::jsonb),
    'reports', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', rp.id, 'status', rp.status::text, 'reason', rp.reason, 'details', rp.details,
               'created_at', rp.created_at, 'reporter', coalesce(nullif(coalesce(nullif(ru.display_name, ''), ru.full_name), ''), '—'),
               'target', coalesce(nullif(coalesce(nullif(tu.display_name, ''), tu.full_name), ''), '—')) order by rp.created_at)
        from public.reports rp
        left join public.users ru on ru.id = rp.reporter_id
        left join public.users tu on tu.id = rp.target_user_id
       where rp.request_id = p_request_id), '[]'::jsonb),
    'messages', coalesce((
      select jsonb_agg(m.j order by m.created_at)
        from (select ms.created_at,
                     jsonb_build_object(
                       'sender', case when ms.message_type::text = 'system' then 'النظام'
                                      else coalesce(nullif(coalesce(nullif(su.display_name, ''), su.full_name), ''), '—') end,
                       'body', ms.body, 'created_at', ms.created_at,
                       'is_system', ms.message_type::text = 'system') as j
                from public.messages ms
                left join public.users su on su.id = ms.sender_id
               where ms.conversation_id = v_conv
               order by ms.created_at desc limit 60) m), '[]'::jsonb)
  );
end;
$$;


ALTER FUNCTION "public"."admin_get_request"("p_request_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."admin_get_user"("p_user" "uuid") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  v_u public.users;
  v_au auth.users;
begin
  perform public._require_admin();
  select * into v_u from public.users where id = p_user;
  if not found then
    raise exception 'USER_NOT_FOUND' using errcode = 'P0002';
  end if;
  select * into v_au from auth.users where id = p_user;

  insert into public.audit_log (actor_id, action, entity_type, entity_id, metadata)
  values (auth.uid(), 'admin_view_user', 'user', p_user, '{}'::jsonb);

  return jsonb_build_object(
    'id', v_u.id,
    'name', coalesce(nullif(v_u.display_name, ''), v_u.full_name),
    'email', v_au.email,
    'phone', v_u.phone,
    'phone_verified', v_u.phone_verified_at is not null,
    'region', v_u.region,
    'status', v_u.status,
    'deleted_at', v_u.deleted_at,
    'is_provider', v_u.is_provider,
    'is_admin', v_u.is_admin,
    'admin_role', v_u.admin_role,
    'verification_status', v_u.verification_status::text,
    'created_at', v_u.created_at,
    'last_sign_in_at', v_au.last_sign_in_at,
    'rating_avg', v_u.rating_avg,
    'rating_count', v_u.rating_count,
    'wallet_balance', (select w.available_balance from public.wallets w where w.user_id = p_user),
    'requests_as_customer', (select count(*) from public.service_requests sr where sr.requester_id = p_user),
    'agreements_as_provider', (select count(*) from public.agreements a where a.provider_id = p_user),
    'completed_as_provider', (select pp.completed_services_count from public.provider_profiles pp where pp.user_id = p_user),
    'reports_against', (select count(*) from public.reports r where r.target_user_id = p_user),
    'reports_filed', (select count(*) from public.reports r where r.reporter_id = p_user),
    'services', coalesce((
      select jsonb_agg(jsonb_build_object('description', ps.description, 'active', ps.is_active,
                                          'city', ps.structured_data ->> 'city', 'area', ps.structured_data ->> 'area')
                       order by ps.created_at desc)
        from public.provider_services ps where ps.provider_id = p_user), '[]'::jsonb),
    'recent_requests', coalesce((
      select jsonb_agg(r2.j order by r2.created_at desc)
        from (select sr.created_at,
                     jsonb_build_object('id', sr.id, 'state', sr.state::text, 'text', left(sr.raw_text, 120),
                                        'created_at', sr.created_at) as j
                from public.service_requests sr where sr.requester_id = p_user
               order by sr.created_at desc limit 5) r2), '[]'::jsonb)
  );
end;
$$;


ALTER FUNCTION "public"."admin_get_user"("p_user" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."admin_jobs_stats"() RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
begin
  perform public._require_admin();
  return jsonb_build_object(
    'active', (select count(*) from public.job_posts where status = 'active' and expires_at > now()),
    'expired', (select count(*) from public.job_posts where status = 'active' and expires_at <= now()),
    'closed', (select count(*) from public.job_posts where status = 'closed'),
    'hidden', (select count(*) from public.job_posts where status = 'hidden'),
    'open_reports', (select count(*) from public.job_reports where status = 'open'),
    'ads_live', (select count(*) from public.job_ads
                  where is_active and (starts_at is null or starts_at <= now()) and (ends_at is null or ends_at > now())),
    'ads_total', (select count(*) from public.job_ads),
    'impressions', (select coalesce(sum(impressions), 0) from public.job_ads),
    'clicks', (select coalesce(sum(clicks), 0) from public.job_ads));
end;
$$;


ALTER FUNCTION "public"."admin_jobs_stats"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."admin_list_admins"() RETURNS "jsonb"
    LANGUAGE "plpgsql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
begin
  perform public._require_admin();
  return coalesce((
    select jsonb_agg(jsonb_build_object(
             'id', u.id, 'name', coalesce(nullif(coalesce(nullif(u.display_name, ''), u.full_name), ''), '—'), 'email', au.email,
             'role', coalesce(u.admin_role, 'owner'), 'status', u.status, 'created_at', u.created_at)
           order by u.created_at)
      from public.users u
      left join auth.users au on au.id = u.id
     where u.is_admin), '[]'::jsonb);
end;
$$;


ALTER FUNCTION "public"."admin_list_admins"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."admin_list_job_ads"() RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
begin
  perform public._require_admin();
  return coalesce((
    select jsonb_agg(to_jsonb(t) order by t.priority desc, t.created_at desc)
      from (
        select a.id, a.title, a.image_url, a.link_url, a.is_active, a.starts_at, a.ends_at,
               a.priority, a.impressions, a.clicks, a.created_at,
               (a.is_active
                and (a.starts_at is null or a.starts_at <= now())
                and (a.ends_at is null or a.ends_at > now())) as is_live
          from public.job_ads a) t), '[]'::jsonb);
end;
$$;


ALTER FUNCTION "public"."admin_list_job_ads"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."admin_list_job_blocked_words"() RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
begin
  perform public._require_admin();
  return coalesce((
    select jsonb_agg(jsonb_build_object('id', w.id, 'word', w.word, 'whole_word', w.whole_word,
                                        'created_at', w.created_at) order by w.created_at desc)
      from public.job_blocked_words w), '[]'::jsonb);
end;
$$;


ALTER FUNCTION "public"."admin_list_job_blocked_words"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."admin_list_job_reports"("p_status" "text" DEFAULT 'open'::"text", "p_limit" integer DEFAULT 50, "p_offset" integer DEFAULT 0) RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
declare
  v_limit int := least(greatest(coalesce(p_limit, 50), 1), 100);
  v_offset int := greatest(coalesce(p_offset, 0), 0);
  v_result jsonb;
begin
  perform public._require_admin();
  if p_status is not null and p_status not in ('open', 'resolved', 'dismissed') then
    raise exception 'INVALID_STATUS' using errcode = '22023';
  end if;

  with filtered as (
    select r.* from public.job_reports r where p_status is null or r.status = p_status
  ), page as (
    select f.id, f.reason, f.details, f.status, f.created_at,
           f.reporter_id, coalesce(nullif(ru.display_name, ''), ru.full_name) as reporter_name,
           j.id as job_id, j.title as job_title, j.status as job_status, j.region as job_region,
           j.user_id as job_owner_id, coalesce(nullif(ou.display_name, ''), ou.full_name) as job_owner_name
      from filtered f
      join public.job_posts j on j.id = f.job_id
      join public.users ru on ru.id = f.reporter_id
      join public.users ou on ou.id = j.user_id
     order by f.created_at desc
     limit v_limit offset v_offset
  )
  select jsonb_build_object(
           'total', (select count(*) from filtered),
           'items', coalesce((select jsonb_agg(to_jsonb(page) order by page.created_at desc) from page), '[]'::jsonb))
    into v_result;
  return v_result;
end;
$$;


ALTER FUNCTION "public"."admin_list_job_reports"("p_status" "text", "p_limit" integer, "p_offset" integer) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."admin_list_jobs"("p_status" "text" DEFAULT NULL::"text", "p_q" "text" DEFAULT NULL::"text", "p_limit" integer DEFAULT 30, "p_offset" integer DEFAULT 0) RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
declare
  v_limit int := least(greatest(coalesce(p_limit, 30), 1), 100);
  v_offset int := greatest(coalesce(p_offset, 0), 0);
  v_q text := nullif(btrim(coalesce(p_q, '')), '');
  v_like text;
  v_result jsonb;
begin
  perform public._require_admin();
  if p_status is not null and p_status not in ('active', 'closed', 'hidden', 'expired') then
    raise exception 'INVALID_STATUS' using errcode = '22023';
  end if;
  v_like := case when v_q is null then null
                 else '%' || replace(replace(replace(v_q, '\', '\\'), '%', '\%'), '_', '\_') || '%' end;

  with filtered as (
    select j.* from public.job_posts j
     where (p_status is null
            or (p_status = 'active' and j.status = 'active' and j.expires_at > now())
            or (p_status = 'expired' and j.status = 'active' and j.expires_at <= now())
            or (p_status in ('closed', 'hidden') and j.status = p_status))
       and (v_like is null
            or j.title ilike v_like or j.description ilike v_like
            or j.region ilike v_like or coalesce(j.area, '') ilike v_like)
  ), page as (
    select f.*, coalesce(nullif(u.display_name, ''), u.full_name) as user_name,
           (select count(*) from public.job_reports r where r.job_id = f.id and r.status = 'open') as open_reports
      from filtered f
      join public.users u on u.id = f.user_id
     order by f.created_at desc
     limit v_limit offset v_offset
  )
  select jsonb_build_object(
           'total', (select count(*) from filtered),
           'items', coalesce((select jsonb_agg(to_jsonb(page) order by page.created_at desc) from page), '[]'::jsonb))
    into v_result;
  return v_result;
end;
$$;


ALTER FUNCTION "public"."admin_list_jobs"("p_status" "text", "p_q" "text", "p_limit" integer, "p_offset" integer) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."admin_list_ledger"("p_user" "uuid" DEFAULT NULL::"uuid", "p_type" "text" DEFAULT NULL::"text", "p_limit" integer DEFAULT 25, "p_offset" integer DEFAULT 0) RETURNS "jsonb"
    LANGUAGE "plpgsql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  v_limit int := least(100, greatest(1, coalesce(p_limit, 25)));
  v_offset int := greatest(0, coalesce(p_offset, 0));
  v_total bigint;
  v_rows jsonb;
begin
  perform public._require_admin();
  with base as (
    select le.id, le.created_at, le.user_id, coalesce(nullif(coalesce(nullif(u.display_name, ''), u.full_name), ''), '—') as user_name,
           le.entry_type::text as entry_type, le.amount, le.currency, le.balance_after,
           le.reference_type, le.reference_id, coalesce(nullif(coalesce(nullif(cb.display_name, ''), cb.full_name), ''), null) as created_by_name
      from public.ledger_entries le
      left join public.users u on u.id = le.user_id
      left join public.users cb on cb.id = le.created_by
     where (p_user is null or le.user_id = p_user)
       and (coalesce(p_type, '') in ('', 'all') or le.entry_type::text = p_type)
  )
  select (select count(*) from base),
         coalesce((select jsonb_agg(to_jsonb(x) order by x.created_at desc)
                     from (select * from base order by created_at desc limit v_limit offset v_offset) x), '[]'::jsonb)
    into v_total, v_rows;
  return jsonb_build_object('total', v_total, 'rows', v_rows, 'limit', v_limit, 'offset', v_offset);
end;
$$;


ALTER FUNCTION "public"."admin_list_ledger"("p_user" "uuid", "p_type" "text", "p_limit" integer, "p_offset" integer) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."admin_list_reports"("p_status" "text" DEFAULT 'open'::"text") RETURNS "jsonb"
    LANGUAGE "plpgsql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
declare
  v jsonb;
begin
  perform public._require_admin();

  select coalesce(jsonb_agg(x.j order by x.created_at desc), '[]'::jsonb) into v
  from (
    select r.created_at,
      jsonb_build_object(
        'id', r.id,
        'status', r.status::text,
        'created_at', r.created_at,
        'reason', r.reason,
        'details', r.details,
        'resolution', r.resolution,
        'resolution_note', r.resolution_note,
        'resolved_at', r.resolved_at,
        'request_id', r.request_id,
        'request_text', sr.raw_text,
        'request_state', sr.state::text,
        'reporter_id', r.reporter_id,
        'reporter_name', coalesce(nullif(coalesce(nullif(ru.display_name, ''), ru.full_name), ''), '—'),
        'target_id', r.target_user_id,
        'target_name', coalesce(nullif(coalesce(nullif(tu.display_name, ''), tu.full_name), ''), '—'),
        'agreement_id', ag.id,
        'price', ag.price,
        'commission_amount', ag.commission_amount,
        'currency', ag.currency,
        'provider_id', ag.provider_id,
        'provider_name', coalesce(nullif(coalesce(nullif(pu.display_name, ''), pu.full_name), ''), '—'),
        'requester_name', coalesce(nullif(coalesce(nullif(cu.display_name, ''), cu.full_name), ''), '—'),
        'commission_charged', ag.id is not null and exists (
          select 1 from public.ledger_entries le where le.idempotency_key = 'agreement_commission_' || ag.id::text),
        'commission_refunded', ag.id is not null and exists (
          select 1 from public.ledger_entries le where le.idempotency_key = 'commission_refund_' || ag.id::text)
      ) as j
    from public.reports r
    left join public.service_requests sr on sr.id = r.request_id
    left join public.users ru on ru.id = r.reporter_id
    left join public.users tu on tu.id = r.target_user_id
    left join lateral (
      select a.* from public.agreements a where a.request_id = r.request_id order by a.created_at desc limit 1
    ) ag on true
    left join public.users pu on pu.id = ag.provider_id
    left join public.users cu on cu.id = ag.requester_id
    where p_status = 'all' or r.status::text = p_status
  ) x;

  return v;
end;
$$;


ALTER FUNCTION "public"."admin_list_reports"("p_status" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."admin_list_requests"("p_state" "text" DEFAULT NULL::"text", "p_q" "text" DEFAULT NULL::"text", "p_limit" integer DEFAULT 25, "p_offset" integer DEFAULT 0) RETURNS "jsonb"
    LANGUAGE "plpgsql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  v_limit int := least(100, greatest(1, coalesce(p_limit, 25)));
  v_offset int := greatest(0, coalesce(p_offset, 0));
  v_q text := btrim(coalesce(p_q, ''));
  v_like text;
  v_total bigint;
  v_rows jsonb;
begin
  perform public._require_admin();
  v_like := '%' || public._like_escape(v_q) || '%';

  with base as (
    select sr.id, sr.created_at, sr.state::text as state, left(sr.raw_text, 160) as raw_text, sr.region,
           sr.completed_at, sr.provider_finished_at,
           ag.id as agreement_id, ag.state::text as agreement_state, ag.price, ag.commission_amount,
           coalesce(nullif(coalesce(nullif(ru.display_name, ''), ru.full_name), ''), '—') as requester_name,
           coalesce(nullif(coalesce(nullif(pu.display_name, ''), pu.full_name), ''), '—') as provider_name
      from public.service_requests sr
      left join lateral (
        select a.* from public.agreements a where a.request_id = sr.id order by a.created_at desc limit 1
      ) ag on true
      left join public.users ru on ru.id = sr.requester_id
      left join public.users pu on pu.id = ag.provider_id
     where (coalesce(p_state, '') in ('', 'all') or sr.state::text = p_state)
       and (v_q = '' or sr.raw_text ilike v_like or coalesce(nullif(ru.display_name, ''), ru.full_name) ilike v_like or coalesce(nullif(pu.display_name, ''), pu.full_name) ilike v_like
            or starts_with(sr.id::text, lower(v_q)))
  )
  select (select count(*) from base),
         coalesce((select jsonb_agg(to_jsonb(x) order by x.created_at desc)
                     from (select * from base order by created_at desc limit v_limit offset v_offset) x), '[]'::jsonb)
    into v_total, v_rows;

  return jsonb_build_object('total', v_total, 'rows', v_rows, 'limit', v_limit, 'offset', v_offset);
end;
$$;


ALTER FUNCTION "public"."admin_list_requests"("p_state" "text", "p_q" "text", "p_limit" integer, "p_offset" integer) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."admin_resolve_job_report"("p_report_id" "uuid", "p_action" "text", "p_note" "text" DEFAULT NULL::"text") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
declare
  v_r public.job_reports;
  v_job public.job_posts;
  v_note text := public._job_clean_note(p_note);
begin
  perform public._require_admin();
  if p_action is null or p_action not in ('hide_job', 'delete_job', 'dismiss') then
    raise exception 'INVALID_ACTION' using errcode = '22023';
  end if;

  select * into v_r from public.job_reports where id = p_report_id for update;
  if not found then
    raise exception 'REPORT_NOT_FOUND' using errcode = 'P0002';
  end if;
  if v_r.status <> 'open' then
    raise exception 'ALREADY_RESOLVED' using errcode = 'P0001';
  end if;

  if p_action = 'dismiss' then
    update public.job_reports set status = 'dismissed' where id = p_report_id;
  elsif p_action = 'hide_job' then
    update public.job_posts
       set status = 'hidden', hidden_reason = coalesce(v_note, 'report')
     where id = v_r.job_id and status <> 'hidden';
    update public.job_reports set status = 'resolved' where job_id = v_r.job_id and status = 'open';
  else
    select * into v_job from public.job_posts where id = v_r.job_id;
    perform public._job_audit('admin_delete_job', 'job_post', v_r.job_id,
      jsonb_build_object('title', v_job.title, 'owner_id', v_job.user_id, 'region', v_job.region,
                         'status', v_job.status, 'reason', coalesce(v_note, 'report'), 'report_id', p_report_id));
    delete from public.job_posts where id = v_r.job_id;
  end if;

  perform public._job_audit('admin_resolve_job_report', 'job_report', p_report_id,
    jsonb_build_object('action', p_action, 'job_id', v_r.job_id, 'note', v_note));
  return jsonb_build_object('report_id', p_report_id, 'action', p_action);
end;
$$;


ALTER FUNCTION "public"."admin_resolve_job_report"("p_report_id" "uuid", "p_action" "text", "p_note" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."admin_resolve_report"("p_report_id" "uuid", "p_refund" boolean, "p_note" "text" DEFAULT NULL::"text") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  v_r public.reports;
  v_ag public.agreements;
  v_balance numeric;
  v_refunded boolean := false;
begin
  perform public._require_owner();

  select * into v_r from public.reports where id = p_report_id for update;
  if not found then
    raise exception 'REPORT_NOT_FOUND' using errcode = 'P0002';
  end if;
  if v_r.status in ('resolved', 'dismissed') then
    raise exception 'ALREADY_RESOLVED' using errcode = 'P0001';
  end if;

  if p_refund then
    select * into v_ag from public.agreements a where a.request_id = v_r.request_id order by a.created_at desc limit 1;
    if not found or coalesce(v_ag.commission_amount, 0) <= 0 then
      raise exception 'NO_COMMISSION_TO_REFUND' using errcode = 'P0001';
    end if;
    if not exists (select 1 from public.ledger_entries where idempotency_key = 'agreement_commission_' || v_ag.id::text) then
      raise exception 'COMMISSION_NOT_CHARGED' using errcode = 'P0001';
    end if;
    v_balance := public._credit_wallet(
      v_ag.provider_id, v_ag.commission_amount, 'refund_credit', 'agreement', v_ag.id,
      'commission_refund_' || v_ag.id::text);
    v_refunded := v_balance is not null;
  end if;

  update public.reports
     set status = (case when p_refund then 'resolved' else 'dismissed' end)::public.report_status,
         resolution = case when p_refund then 'commission_refunded' else 'no_refund' end,
         resolved_by = auth.uid(),
         resolved_at = now(),
         resolution_note = nullif(btrim(p_note), '')
   where id = p_report_id;

  insert into public.audit_log (actor_id, action, entity_type, entity_id, metadata)
  values (auth.uid(), 'admin_resolve_report', 'report', p_report_id,
          jsonb_build_object('refund', p_refund, 'refunded', v_refunded, 'note', nullif(btrim(p_note), '')));

  return jsonb_build_object('report_id', p_report_id, 'refunded', v_refunded);
end;
$$;


ALTER FUNCTION "public"."admin_resolve_report"("p_report_id" "uuid", "p_refund" boolean, "p_note" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."admin_services_stats"("p_days" integer DEFAULT 30, "p_region" "text" DEFAULT NULL::"text", "p_area" "text" DEFAULT NULL::"text") RETURNS "jsonb"
    LANGUAGE "plpgsql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
declare
  v_tz constant text := 'Asia/Damascus';
  v_regions constant text[] := array[
    'دمشق', 'حلب', 'حمص', 'حماه', 'اللاذقية', 'طرطوس', 'إدلب', 'درعا', 'السويداء',
    'القنيطرة', 'دير الزور', 'الرقة', 'الحسكة', 'اونلاين'
  ];
  v_top constant integer := 25;
  v_days integer := greatest(0, least(coalesce(p_days, 30), 3650));
  v_region text := nullif(btrim(coalesce(p_region, '')), '');
  v_area text := nullif(left(btrim(coalesce(p_area, '')), 60), '');
  v_area_none boolean := (nullif(left(btrim(coalesce(p_area, '')), 60), '') = '__none__');
  v_area_key text;
  v_local_now timestamp;
  v_since timestamptz;
  v_commission_max numeric;
  v_hide_below numeric;
  v_hide_min integer;
  v_result jsonb;
begin
  if v_region is not null and not (v_region = any (v_regions)) then
    raise exception 'invalid region';
  end if;
  if v_area is not null and v_region is null then
    raise exception 'area requires region';
  end if;
  v_area_key := case when v_area is null or v_area_none then null else public.admin_stats_area_key(v_area) end;
  if v_area is not null and not v_area_none and v_area_key is null then
    raise exception 'invalid area';
  end if;

  -- نفس تعريف بداية الفترة في admin_dashboard_stats، فتتطابق الإجماليات.
  v_local_now := now() at time zone v_tz;
  v_since := case
    when v_days = 0 then '-infinity'::timestamptz
    when v_days between 1 and 90 then date_trunc('day', v_local_now - make_interval(days => greatest(v_days - 1, 0))) at time zone v_tz
    else now() - make_interval(days => v_days)
  end;

  begin
    select (value)::text::numeric into v_commission_max
      from public.app_settings where key = 'commission_max';
  exception when others then
    v_commission_max := null;
  end;
  begin
    select (value)::text::numeric into v_hide_below
      from public.app_settings where key = 'hide_provider_below_rating';
    select (value)::text::integer into v_hide_min
      from public.app_settings where key = 'hide_provider_min_ratings';
  exception when others then
    v_hide_below := null;
    v_hide_min := null;
  end;
  v_hide_below := coalesce(v_hide_below, 3);
  v_hide_min := coalesce(v_hide_min, 5);

  with
  -- ---------------------------------------------------------------- الطلبات
  req0 as (
    select sr.id,
           sr.created_at,
           case when btrim(sr.region) = any (v_regions) then btrim(sr.region) end as region,
           nullif(btrim(sr.structured_data->>'service'), '') as raw_name,
           (sr.state::text in ('completed', 'active', 'completion_pending_rating')) as agreed,
           left(coalesce(
             nullif(btrim(case when jsonb_typeof(sr.structured_data->'service_area'->'areas') = 'array'
                               then sr.structured_data->'service_area'->'areas'->>0 end), ''),
             case when public.admin_stats_area_key(sr.structured_data->'service_area'->>'city')
                       is distinct from public.admin_stats_area_key(sr.region)
                  then nullif(btrim(sr.structured_data->'service_area'->>'city'), '') end
           ), 60) as area_raw
      from public.service_requests sr
  ),
  req1 as (
    select r.*,
           public.admin_stats_service_group(r.raw_name) as grp,
           case when r.region = 'اونلاين' then null else nullif(
             regexp_replace(public.admin_stats_area_key(r.area_raw), '^' || coalesce(public.admin_stats_area_key(r.region), '@@') || ' ', ''),
             coalesce(public.admin_stats_area_key(r.region), '@@')
           ) end as area_key
      from req0 r
  ),
  -- ---------------------------------------------------------------- مقدمو الخدمة (نفس شروط الظهور في المطابقة)
  prov as (
    select u.id,
           case when btrim(u.region) = any (v_regions) then btrim(u.region) end as region,
           (pp.user_id is not null) as has_profile,
           coalesce(pp.is_available, false) as is_available,
           coalesce(w.available_balance, 0) as balance,
           (u.rating_count >= v_hide_min and u.rating_avg < v_hide_below) as hidden_low_rating
      from public.users u
      left join public.provider_profiles pp on pp.user_id = u.id
      left join public.wallets w on w.user_id = u.id
     where not u.is_admin and u.is_provider and u.status = 'active' and u.deleted_at is null
  ),
  prov_state as (
    select p.id, p.region,
           case
             when not p.has_profile then 'no_profile'
             when not p.is_available then 'unavailable'
             when v_commission_max is not null and p.balance < v_commission_max then 'low_balance'
             when p.hidden_low_rating then 'hidden_low_rating'
             else 'searchable'
           end as search_state
      from prov p
  ),
  svc0 as (
    select ps.id as service_id,
           ps.provider_id,
           p.search_state,
           coalesce(nullif(btrim(ps.structured_data->>'service'), ''), nullif(btrim(ps.description), '')) as raw_name,
           coalesce(
             case when btrim(ps.structured_data->>'region') = any (v_regions) then btrim(ps.structured_data->>'region') end,
             p.region
           ) as region,
           left(coalesce(
             nullif(btrim(ps.structured_data->>'location'), ''),
             nullif(btrim(case when jsonb_typeof(ps.structured_data->'service_area'->'areas') = 'array'
                               then ps.structured_data->'service_area'->'areas'->>0 end), ''),
             nullif(btrim(ps.structured_data->'service_area'->>'city'), '')
           ), 60) as area_raw
      from public.provider_services ps
      join prov_state p on p.id = ps.provider_id
     where ps.is_active
  ),
  svc1 as (
    select s.*,
           public.admin_stats_service_group(s.raw_name) as grp,
           case when s.region = 'اونلاين' then null else nullif(
             regexp_replace(public.admin_stats_area_key(s.area_raw), '^' || coalesce(public.admin_stats_area_key(s.region), '@@') || ' ', ''),
             coalesce(public.admin_stats_area_key(s.region), '@@')
           ) end as area_key
      from svc0 s
  ),
  -- ---------------------------------------------------------------- نطاق العرض (الفترة، ثم المحافظة، ثم المنطقة)
  req_region as (
    select * from req1 where created_at >= v_since and (v_region is null or region = v_region)
  ),
  req_scope as (
    select * from req_region
     where v_area is null or (v_area_none and area_key is null) or (not v_area_none and area_key = v_area_key)
  ),
  svc_region as (
    select * from svc1 where v_region is null or region = v_region
  ),
  svc_scope as (
    select * from svc_region
     where v_area is null or (v_area_none and area_key is null) or (not v_area_none and area_key = v_area_key)
  ),
  -- اسم العرض لكل مجموعة: اسم القاعدة نفسه، أو أشيع اسم أصلي للمجموعات بلا قاعدة.
  name_counts as (
    select x.grp, x.raw_name, count(*) as n
      from (
        select grp, raw_name from req_scope where grp is not null
        union all
        select grp, raw_name from svc_scope where grp is not null
      ) x
     group by x.grp, x.raw_name
  ),
  labels as (
    select distinct on (nc.grp) nc.grp,
           case when nc.grp like '~%' then nc.raw_name else nc.grp end as label
      from name_counts nc
     order by nc.grp, nc.n desc, nc.raw_name
  ),
  demand as (
    select r.grp, count(*) as requests, count(*) filter (where r.agreed) as agreed
      from req_scope r where r.grp is not null group by r.grp
  ),
  supply as (
    select s.grp,
           count(distinct s.provider_id) as providers,
           count(distinct s.provider_id) filter (where s.search_state = 'searchable') as searchable,
           count(*) as services
      from svc_scope s where s.grp is not null group by s.grp
  ),
  demand_ranked as (
    select d.grp, d.requests, d.agreed,
           coalesce(su.providers, 0) as providers, coalesce(su.searchable, 0) as searchable,
           row_number() over (order by d.requests desc, d.grp) as rn
      from demand d left join supply su on su.grp = d.grp
  ),
  supply_ranked as (
    select su.grp, su.providers, su.searchable, su.services, coalesce(d.requests, 0) as requests,
           row_number() over (order by su.providers desc, su.services desc, su.grp) as rn
      from supply su left join demand d on d.grp = su.grp
  ),
  -- ---------------------------------------------------------------- خيارات الفلاتر (كل التاريخ، لا تتأثر بالفترة)
  opt_rows as (
    select region, area_key, area_raw from req1 where region is not null
    union all
    select region, area_key, area_raw from svc1 where region is not null
  ),
  opt_regions as (
    select region, count(*) as n from opt_rows group by region
  ),
  opt_area_names as (
    select region, area_key, area_raw, count(*) as n
      from opt_rows where area_key is not null group by region, area_key, area_raw
  ),
  opt_areas as (
    select distinct on (region, area_key) region, area_key, area_raw as name,
           sum(n) over (partition by region, area_key) as total
      from opt_area_names
     order by region, area_key, n desc, area_raw
  )
  select jsonb_build_object(
    'meta', jsonb_build_object('generated_at', now(), 'days', v_days, 'region', v_region, 'area', v_area),
    'filters', jsonb_build_object('regions', (
      select coalesce(jsonb_agg(jsonb_build_object(
               'name', o.region,
               'n', o.n,
               'areas', (
                 select coalesce(jsonb_agg(jsonb_build_object('name', a.name, 'n', a.total) order by a.total desc, a.name), '[]'::jsonb)
                   from opt_areas a where a.region = o.region
               )
             ) order by o.n desc, o.region), '[]'::jsonb)
        from opt_regions o
    )),
    'coverage', jsonb_build_object(
      'requests', (select count(*) from req_region),
      'requests_unnamed', (select count(*) from req_region where grp is null),
      'requests_with_area', (select count(*) from req_region where area_key is not null),
      'services', (select count(*) from svc_region),
      'services_with_area', (select count(*) from svc_region where area_key is not null)
    ),
    'scope', jsonb_build_object(
      'requests', (select count(*) from req_scope),
      'requests_named', (select count(*) from req_scope where grp is not null),
      'services', (select count(*) from svc_scope),
      'providers', (select count(distinct provider_id) from svc_scope)
    ),
    'demand', (
      select coalesce(jsonb_agg(jsonb_build_object(
               'service', l.label,
               'requests', d.requests,
               'agreed', d.agreed,
               'providers', d.providers,
               'searchable', d.searchable,
               'variants', (
                 select coalesce(jsonb_agg(jsonb_build_object('name', v.raw_name, 'n', v.n) order by v.n desc, v.raw_name), '[]'::jsonb)
                   from (
                     select r.raw_name, count(*) as n from req_scope r
                      where r.grp = d.grp and r.raw_name is not null
                      group by r.raw_name order by count(*) desc, r.raw_name limit 6
                   ) v
               )
             ) order by d.rn), '[]'::jsonb)
        from demand_ranked d join labels l on l.grp = d.grp
       where d.rn <= v_top
    ),
    'demand_other', (
      select jsonb_build_object('groups', count(*), 'requests', coalesce(sum(requests), 0))
        from demand_ranked where rn > v_top
    ),
    'supply', (
      select coalesce(jsonb_agg(jsonb_build_object(
               'service', l.label,
               'providers', s.providers,
               'searchable', s.searchable,
               'services', s.services,
               'requests', s.requests,
               'variants', (
                 select coalesce(jsonb_agg(jsonb_build_object('name', v.raw_name, 'n', v.n) order by v.n desc, v.raw_name), '[]'::jsonb)
                   from (
                     select x.raw_name, count(*) as n from svc_scope x
                      where x.grp = s.grp and x.raw_name is not null
                      group by x.raw_name order by count(*) desc, x.raw_name limit 6
                   ) v
               )
             ) order by s.rn), '[]'::jsonb)
        from supply_ranked s join labels l on l.grp = s.grp
       where s.rn <= v_top
    ),
    'supply_other', (
      select jsonb_build_object('groups', count(*), 'providers', coalesce(sum(providers), 0))
        from supply_ranked where rn > v_top
    )
  ) into v_result;

  return v_result;
end;
$$;


ALTER FUNCTION "public"."admin_services_stats"("p_days" integer, "p_region" "text", "p_area" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."admin_set_admin_role"("p_user" "uuid", "p_role" "text") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  v_target public.users;
  v_before text;
  v_owner_count int;
begin
  perform public._require_owner();

  if p_role is not null and p_role not in ('owner', 'support', 'none') then
    raise exception 'INVALID_ROLE' using errcode = 'P0001';
  end if;
  if p_user = auth.uid() then
    raise exception 'CANNOT_CHANGE_SELF' using errcode = 'P0001';
  end if;

  select * into v_target from public.users where id = p_user for update;
  if not found or v_target.deleted_at is not null then
    raise exception 'USER_NOT_FOUND' using errcode = 'P0002';
  end if;
  if coalesce(v_target.status, 'active') <> 'active' and p_role in ('owner', 'support') then
    raise exception 'USER_NOT_ACTIVE' using errcode = 'P0001';
  end if;

  v_before := case when v_target.is_admin then coalesce(v_target.admin_role, 'owner') else null end;

  -- never leave the system without an owner
  if v_before = 'owner' and coalesce(p_role, 'none') <> 'owner' then
    select count(*) into v_owner_count from public.users u
     where u.is_admin and coalesce(u.admin_role, 'owner') = 'owner' and u.id <> p_user and u.deleted_at is null;
    if v_owner_count = 0 then
      raise exception 'LAST_OWNER' using errcode = 'P0001';
    end if;
  end if;

  if p_role in ('owner', 'support') then
    update public.users set is_admin = true, admin_role = p_role where id = p_user;
  else
    update public.users set is_admin = false, admin_role = null where id = p_user;
  end if;

  insert into public.audit_log (actor_id, action, entity_type, entity_id, metadata)
  values (auth.uid(), 'admin_set_admin_role', 'user', p_user,
          jsonb_build_object('from', v_before, 'to', case when p_role in ('owner', 'support') then p_role else null end));

  return jsonb_build_object('user_id', p_user, 'role', case when p_role in ('owner', 'support') then p_role else null end);
end;
$$;


ALTER FUNCTION "public"."admin_set_admin_role"("p_user" "uuid", "p_role" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."admin_set_job_status"("p_job_id" "uuid", "p_status" "text", "p_reason" "text" DEFAULT NULL::"text") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
declare
  v_job public.job_posts;
  v_reason text := public._job_clean_note(p_reason);
begin
  perform public._require_admin();
  if p_status is null or p_status not in ('active', 'hidden', 'closed') then
    raise exception 'INVALID_STATUS' using errcode = '22023';
  end if;

  select * into v_job from public.job_posts where id = p_job_id for update;
  if not found then
    raise exception 'JOB_NOT_FOUND' using errcode = 'P0002';
  end if;

  update public.job_posts
     set status = p_status,
         hidden_reason = case when p_status = 'hidden' then coalesce(v_reason, 'admin') else null end
   where id = p_job_id;

  -- restoring a job closes its open reports, otherwise the next report would hide it again at once
  if p_status = 'active' then
    update public.job_reports set status = 'dismissed' where job_id = p_job_id and status = 'open';
  end if;

  perform public._job_audit('admin_set_job_status', 'job_post', p_job_id,
    jsonb_build_object('from', v_job.status, 'to', p_status, 'reason', v_reason));
  return jsonb_build_object('job_id', p_job_id, 'status', p_status);
end;
$$;


ALTER FUNCTION "public"."admin_set_job_status"("p_job_id" "uuid", "p_status" "text", "p_reason" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."admin_set_jobs_settings"("p_enabled" boolean DEFAULT NULL::boolean, "p_ad_every_n" integer DEFAULT NULL::integer, "p_max_active" integer DEFAULT NULL::integer, "p_expiry_days" integer DEFAULT NULL::integer, "p_report_threshold" integer DEFAULT NULL::integer) RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
begin
  perform public._require_owner();
  if (p_ad_every_n is not null and p_ad_every_n not between 2 and 20)
     or (p_max_active is not null and p_max_active not between 1 and 50)
     or (p_expiry_days is not null and p_expiry_days not between 1 and 365)
     or (p_report_threshold is not null and p_report_threshold not between 0 and 50) then
    raise exception 'INVALID_SETTING' using errcode = '22023';
  end if;

  if p_enabled is not null then
    insert into public.app_settings (key, value) values ('jobs_enabled', to_jsonb(p_enabled))
    on conflict (key) do update set value = excluded.value;
  end if;
  if p_ad_every_n is not null then
    insert into public.app_settings (key, value) values ('jobs_ad_every_n', to_jsonb(p_ad_every_n))
    on conflict (key) do update set value = excluded.value;
  end if;
  if p_max_active is not null then
    insert into public.app_settings (key, value) values ('jobs_max_active_per_user', to_jsonb(p_max_active))
    on conflict (key) do update set value = excluded.value;
  end if;
  if p_expiry_days is not null then
    insert into public.app_settings (key, value) values ('jobs_expiry_days', to_jsonb(p_expiry_days))
    on conflict (key) do update set value = excluded.value;
  end if;
  if p_report_threshold is not null then
    insert into public.app_settings (key, value) values ('jobs_report_auto_hide_threshold', to_jsonb(p_report_threshold))
    on conflict (key) do update set value = excluded.value;
  end if;

  perform public._job_audit('admin_set_jobs_settings', 'app_settings', null,
    jsonb_strip_nulls(jsonb_build_object('enabled', p_enabled, 'ad_every_n', p_ad_every_n,
      'max_active', p_max_active, 'expiry_days', p_expiry_days, 'report_threshold', p_report_threshold)));
  return public.admin_get_jobs_settings();
end;
$$;


ALTER FUNCTION "public"."admin_set_jobs_settings"("p_enabled" boolean, "p_ad_every_n" integer, "p_max_active" integer, "p_expiry_days" integer, "p_report_threshold" integer) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."admin_stats_area_key"("p_text" "text") RETURNS "text"
    LANGUAGE "sql" IMMUTABLE
    SET "search_path" TO 'pg_catalog', 'public'
    AS $$
  select nullif(btrim(regexp_replace(public.admin_stats_norm_text(p_text), '(^| )ال(?=[^ ]{2,})', '\1', 'g')), '');
$$;


ALTER FUNCTION "public"."admin_stats_area_key"("p_text" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."admin_stats_norm_text"("p_text" "text") RETURNS "text"
    LANGUAGE "sql" IMMUTABLE
    SET "search_path" TO 'pg_catalog', 'public'
    AS $$
  select btrim(regexp_replace(
           regexp_replace(
             translate(lower(coalesce(p_text, '')), 'أإآٱىة', 'اااايه'),
             '[\u064B-\u065F\u0670\u0640]', '', 'g'),
           '[^\u0621-\u064Aa-z0-9]+', ' ', 'g'));
$$;


ALTER FUNCTION "public"."admin_stats_norm_text"("p_text" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."admin_stats_service_group"("p_name" "text") RETURNS "text"
    LANGUAGE "plpgsql" IMMUTABLE
    SET "search_path" TO 'pg_catalog', 'public'
    AS $_$
declare
  n text := public.admin_stats_norm_text(p_name);
  teach boolean;
  s text;
begin
  if n = '' then
    return null;
  end if;

  teach := n ~ '(تعليم|تدريس|مدرس|معلم|دوره|دورات|درس|كورس|استاذ)';

  if n ~ 'قياد' then return 'تعليم قيادة السيارات'; end if;
  if n ~ 'ترجم' then return 'ترجمة'; end if;

  if teach or n ~ 'لغه' then
    if n ~ 'المان' then return 'تعليم اللغة الألمانية'; end if;
    if n ~ '(انجليز|انكليز|english)' then return 'تعليم اللغة الإنجليزية'; end if;
    if n ~ 'فرنس' then return 'تعليم اللغة الفرنسية'; end if;
    if n ~ 'تركي' then return 'تعليم اللغة التركية'; end if;
    if n ~ 'روسي' then return 'تعليم اللغة الروسية'; end if;
    if n ~ 'اسباني' then return 'تعليم اللغة الإسبانية'; end if;
    if n ~ 'ايطالي' then return 'تعليم اللغة الإيطالية'; end if;
  end if;

  if teach then
    if n ~ 'رياضيات' then return 'تدريس رياضيات'; end if;
    if n ~ 'فيزيا' then return 'تدريس فيزياء'; end if;
    if n ~ 'كيميا' then return 'تدريس كيمياء'; end if;
    if n ~ '(احياء|علوم)' then return 'تدريس علوم وأحياء'; end if;
    if n ~ '(برمج|تطبيق|حاسوب|كمبيوتر|اكسل|وورد)' then return 'تعليم برمجة وحاسوب'; end if;
  end if;

  if n ~ '(صيان|تصليح|اصلاح|تعمير)' then
    if n ~ '(موبايل|جوال|هاتف|هواتف|تلفون)' then return 'صيانة موبايلات'; end if;
    if n ~ '(كمبيوتر|لابتوب|حاسوب|حواسيب)' then return 'صيانة كمبيوتر'; end if;
    if n ~ '(سيار|ميكانيك|بنشر)' then return 'صيانة سيارات'; end if;
    if n ~ '(غسال|براد|تلفزيون|شاشه|مكيف|تكييف|فرن|سخان)' then return 'صيانة أجهزة منزلية'; end if;
  end if;

  if n ~ '(برمج|تطبيق|مطور|تطوير|برنامج|موقع الكتروني|مواقع|ويب)' then return 'برمجة وتطبيقات'; end if;
  if n ~ '(رسم|رسوم|كاريكاتير)' then return 'رسم'; end if;
  if n ~ '(تصميم|جرافيك|شعار|لوغو|مونتاج)' then return 'تصميم وجرافيك'; end if;
  if n ~ 'تاكسي' or (n ~ 'سيار' and n ~ '(اجره|طلب|توصيل)') then return 'سيارة أجرة / طلب سيارة'; end if;
  if n ~ '(توصيل|دليفري|ديليفري)' then return 'توصيل'; end if;
  if n ~ 'معقب' then return 'تعقيب معاملات'; end if;
  if n ~ '(سباك|تمديد|معلم.*صحي|صحي.*معلم)' then return 'سباكة (معلم صحية)'; end if;
  if n ~ '(دهان|دهن|طلاء)' then return 'دهان'; end if;
  if n ~ 'كهرب' then return 'كهرباء'; end if;
  if n ~ 'نجار' then return 'نجارة'; end if;
  if n ~ 'حداد' then return 'حدادة'; end if;
  if n ~ '(بلاط|سيراميك|تبليط)' then return 'تبليط'; end if;
  if n ~ '(تنظيف|نظافه|جلي)' then return 'تنظيف'; end if;
  if n ~ '(تصوير|مصور|فوتوغراف)' then return 'تصوير'; end if;
  if n ~ '(خياط|تفصيل)' then return 'خياطة'; end if;
  if n ~ '(تكييف|مكيف|تبريد)' then return 'تكييف وتبريد'; end if;
  if n ~ '(اثاث|عتال|شحن|نقل)' then return 'نقل أثاث وشحن'; end if;

  -- بلا قاعدة: مجموعة بنفسها باسمها المطبَّع بعد حذف كلمات الطلب الشائعة (مفتاحها يبدأ بـ ~).
  s := regexp_replace(n, '(^| )(طلب|احتاج|محتاج|اريد|ابحث|عن|مع|في|على|من|الى|بدي|مطلوب|خدمه|توفير|لدي|ممكن|بحاجه)(?= |$)', '\1', 'g');
  s := regexp_replace(s, '(^| )ال(?=[^ ]{2,})', '\1', 'g');
  s := btrim(regexp_replace(s, ' +', ' ', 'g'));
  return '~' || coalesce(nullif(s, ''), n);
end;
$_$;


ALTER FUNCTION "public"."admin_stats_service_group"("p_name" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."admin_topup_wallet"("p_user" "uuid", "p_amount" numeric, "p_reason" "text", "p_request_id" "uuid", "p_sham_cash_transaction_id" "text", "p_thank_you_message" "text" DEFAULT NULL::"text") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $_$
declare
  v_max numeric;
  v_wallet public.wallets;
  v_new numeric;
  v_reference uuid := gen_random_uuid();
  v_ledger uuid;
  v_existing public.ledger_entries;
  v_idempotency_key text;
  v_transaction_id text := upper(btrim(coalesce(p_sham_cash_transaction_id, '')));
  v_thank_you text := nullif(btrim(coalesce(p_thank_you_message, '')), '');
begin
  perform public._require_dashboard_operator();

  if p_user is null then raise exception 'USER_NOT_FOUND' using errcode = 'P0002'; end if;
  if p_amount is null or p_amount <= 0 or trunc(p_amount) <> p_amount then
    raise exception 'INVALID_AMOUNT' using errcode = 'P0001';
  end if;
  if length(btrim(coalesce(p_reason, ''))) < 5 or length(btrim(p_reason)) > 300 then
    raise exception 'REASON_REQUIRED' using errcode = 'P0001';
  end if;
  if p_request_id is null then raise exception 'REQUEST_ID_REQUIRED' using errcode = 'P0001'; end if;
  if length(v_transaction_id) < 4 or length(v_transaction_id) > 100
     or v_transaction_id !~ '^[A-Z0-9-]+$' then
    raise exception 'INVALID_SHAM_CASH_TRANSACTION_ID' using errcode = 'P0001';
  end if;

  v_max := coalesce(
    (select (value)::text::numeric from public.app_settings where key = 'admin_adjust_wallet_max'),
    100000
  );
  if p_amount > v_max then raise exception 'AMOUNT_TOO_LARGE' using errcode = 'P0001'; end if;

  if not exists (
    select 1 from public.users
    where id = p_user and status = 'active' and deleted_at is null and is_admin = false
  ) then raise exception 'USER_NOT_ELIGIBLE' using errcode = 'P0001'; end if;

  select * into v_wallet from public.wallets where user_id = p_user for update;
  if not found then raise exception 'WALLET_NOT_FOUND' using errcode = 'P0002'; end if;

  v_idempotency_key := 'manual_topup_' || p_request_id::text;
  select * into v_existing from public.ledger_entries
  where idempotency_key = v_idempotency_key for update;
  if found then
    return jsonb_build_object(
      'user_id', p_user, 'amount', v_existing.amount,
      'balance_after', v_existing.balance_after, 'ledger_id', v_existing.id,
      'already_processed', true
    );
  end if;

  v_new := v_wallet.available_balance + p_amount;
  update public.wallets set available_balance = v_new, updated_at = now()
  where user_id = p_user;

  begin
    insert into public.ledger_entries (
      user_id, entry_type, amount, currency, balance_after,
      reference_type, reference_id, idempotency_key, created_by,
      sham_cash_transaction_id
    ) values (
      p_user, 'topup_credit'::public.ledger_entry_type, p_amount, v_wallet.currency, v_new,
      'manual_topup', v_reference, v_idempotency_key, auth.uid(),
      v_transaction_id
    ) returning id into v_ledger;
  exception when unique_violation then
    raise exception 'DUPLICATE_SHAM_CASH_TRANSACTION' using errcode = 'P0001';
  end;

  insert into public.notifications (user_id, type, payload)
  values (
    p_user, 'wallet_topup',
    jsonb_build_object(
      'title', 'تمت إضافة رصيد',
      'body', coalesce(v_thank_you, 'شكراً لثقتك بنا! تمت إضافة رصيدك بنجاح.'),
      'amount', p_amount, 'balance_after', v_new,
      'route', '/(drawer)/(tabs)/wallet'
    )
  );

  insert into public.audit_log (actor_id, action, entity_type, entity_id, metadata)
  values (
    auth.uid(), 'admin_topup_wallet', 'user', p_user,
    jsonb_build_object(
      'amount', p_amount, 'balance_after', v_new,
      'reason', btrim(p_reason), 'ledger_id', v_ledger,
      'sham_cash_transaction_id', v_transaction_id
    )
  );

  return jsonb_build_object(
    'user_id', p_user, 'amount', p_amount, 'balance_after', v_new,
    'ledger_id', v_ledger, 'already_processed', false
  );
end;
$_$;


ALTER FUNCTION "public"."admin_topup_wallet"("p_user" "uuid", "p_amount" numeric, "p_reason" "text", "p_request_id" "uuid", "p_sham_cash_transaction_id" "text", "p_thank_you_message" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."admin_upsert_job_ad"("p_title" "text", "p_image_url" "text", "p_link_url" "text" DEFAULT NULL::"text", "p_is_active" boolean DEFAULT true, "p_starts_at" timestamp with time zone DEFAULT NULL::timestamp with time zone, "p_ends_at" timestamp with time zone DEFAULT NULL::timestamp with time zone, "p_priority" integer DEFAULT 0, "p_id" "uuid" DEFAULT NULL::"uuid") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $_$
declare
  v_title text := btrim(coalesce(p_title, ''));
  v_image text := btrim(coalesce(p_image_url, ''));
  v_link text := nullif(btrim(coalesce(p_link_url, '')), '');
  v_ad public.job_ads;
begin
  perform public._require_owner();
  if char_length(v_title) not between 1 and 80 then
    raise exception 'INVALID_TITLE' using errcode = '22023';
  end if;
  if char_length(v_image) > 500 or v_image !~* '^https://[^\s]+$' then
    raise exception 'INVALID_IMAGE_URL' using errcode = '22023';
  end if;
  if v_link is not null and (char_length(v_link) > 500 or v_link !~* '^https?://[^\s]+$') then
    raise exception 'INVALID_LINK_URL' using errcode = '22023';
  end if;
  if p_starts_at is not null and p_ends_at is not null and p_ends_at <= p_starts_at then
    raise exception 'INVALID_DATES' using errcode = '22023';
  end if;
  if coalesce(p_priority, 0) not between -1000 and 1000 then
    raise exception 'INVALID_PRIORITY' using errcode = '22023';
  end if;

  if p_id is null then
    insert into public.job_ads (title, image_url, link_url, is_active, starts_at, ends_at, priority)
    values (v_title, v_image, v_link, coalesce(p_is_active, true), p_starts_at, p_ends_at, coalesce(p_priority, 0))
    returning * into v_ad;
  else
    update public.job_ads
       set title = v_title, image_url = v_image, link_url = v_link,
           is_active = coalesce(p_is_active, true), starts_at = p_starts_at, ends_at = p_ends_at,
           priority = coalesce(p_priority, 0)
     where id = p_id
    returning * into v_ad;
    if not found then
      raise exception 'AD_NOT_FOUND' using errcode = 'P0002';
    end if;
  end if;

  perform public._job_audit(case when p_id is null then 'admin_create_job_ad' else 'admin_update_job_ad' end,
    'job_ad', v_ad.id, jsonb_build_object('title', v_ad.title, 'is_active', v_ad.is_active));
  return to_jsonb(v_ad);
end;
$_$;


ALTER FUNCTION "public"."admin_upsert_job_ad"("p_title" "text", "p_image_url" "text", "p_link_url" "text", "p_is_active" boolean, "p_starts_at" timestamp with time zone, "p_ends_at" timestamp with time zone, "p_priority" integer, "p_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."admin_wallet_summary"() RETURNS "jsonb"
    LANGUAGE "plpgsql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
begin
  perform public._require_admin();
  return jsonb_build_object(
    'total_balance', coalesce((select sum(available_balance) from public.wallets), 0),
    'wallets_count', (select count(*) from public.wallets),
    'entries_count', (select count(*) from public.ledger_entries),
    'by_type', coalesce((select jsonb_object_agg(t.entry_type, t.total)
                           from (select entry_type::text as entry_type, sum(amount) as total
                                   from public.ledger_entries group by 1) t), '{}'::jsonb));
end;
$$;


ALTER FUNCTION "public"."admin_wallet_summary"() OWNER TO "postgres";

SET default_tablespace = '';

SET default_table_access_method = "heap";


CREATE TABLE IF NOT EXISTS "public"."agreements" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "request_id" "uuid" NOT NULL,
    "conversation_id" "uuid" NOT NULL,
    "requester_id" "uuid" NOT NULL,
    "provider_id" "uuid" NOT NULL,
    "price" numeric(14,2),
    "price_confidence" numeric(4,3),
    "price_source" "text",
    "commission_amount" numeric(14,2) NOT NULL,
    "currency" "text" DEFAULT 'SYP'::"text" NOT NULL,
    "state" "public"."agreement_state" DEFAULT 'pending'::"public"."agreement_state" NOT NULL,
    "phone_shared" boolean DEFAULT false NOT NULL,
    "expires_at" timestamp with time zone NOT NULL,
    "responded_at" timestamp with time zone,
    "rejection_reason" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "agreements_commission_amount_check" CHECK ((("commission_amount" >= (50)::numeric) AND ("commission_amount" <= (1000)::numeric))),
    CONSTRAINT "agreements_price_source_check" CHECK (("price_source" = ANY (ARRAY['ai_extracted'::"text", 'user_confirmed'::"text", 'default'::"text"])))
);


ALTER TABLE "public"."agreements" OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."approve_agreement"("p_agreement_id" "uuid", "p_provider_id" "uuid") RETURNS "public"."agreements"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
declare
  v_agreement public.agreements;
  v_wallet public.wallets;
begin
  select * into v_agreement from public.agreements where id = p_agreement_id for update;
  if not found then
    raise exception 'AGREEMENT_NOT_FOUND';
  end if;

  if v_agreement.provider_id <> p_provider_id then
    raise exception 'FORBIDDEN';
  end if;

  -- Idempotent: repeated approval returns the current state without duplicate charges.
  if v_agreement.state <> 'pending' then
    return v_agreement;
  end if;

  if v_agreement.expires_at < now() then
    update public.agreements set state = 'expired' where id = p_agreement_id
      returning * into v_agreement;
    update public.service_requests set state = 'negotiating' where id = v_agreement.request_id;
    update public.conversations set state = 'negotiating', locked_reason = null
      where request_id = v_agreement.request_id and state = 'locked_temp';
    return v_agreement;
  end if;

  select * into v_wallet from public.wallets where user_id = p_provider_id for update;
  if v_wallet.available_balance < v_agreement.commission_amount then
    raise exception 'INSUFFICIENT_BALANCE';
  end if;

  update public.wallets
    set available_balance = available_balance - v_agreement.commission_amount,
        updated_at = now()
    where user_id = p_provider_id;

  insert into public.ledger_entries(
    user_id, entry_type, amount, currency, balance_after,
    reference_type, reference_id, idempotency_key
  ) values (
    p_provider_id, 'commission_debit', v_agreement.commission_amount, v_agreement.currency,
    v_wallet.available_balance - v_agreement.commission_amount,
    'agreement', v_agreement.id,
    'agreement_commission_' || v_agreement.id::text
  ) on conflict (idempotency_key) do nothing;

  update public.agreements
    set state = 'active', responded_at = now()
    where id = p_agreement_id
    returning * into v_agreement;

  update public.service_requests set state = 'active' where id = v_agreement.request_id;
  update public.conversations set state = 'active', locked_reason = null
    where id = v_agreement.conversation_id;

  -- Once one provider accepts, all other negotiations for this request become read-only.
  update public.conversations
    set state = 'read_only', locked_reason = 'request_agreed'
    where request_id = v_agreement.request_id
      and id <> v_agreement.conversation_id
      and state in ('locked_temp', 'negotiating', 'agreement_pending');

  return v_agreement;
end;
$$;


ALTER FUNCTION "public"."approve_agreement"("p_agreement_id" "uuid", "p_provider_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."bound_provider_service_json"("p_structured_data" "jsonb", "p_description" "text") RETURNS "jsonb"
    LANGUAGE "sql" IMMUTABLE
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
  SELECT jsonb_strip_nulls(jsonb_build_object(
    'service', left(coalesce(nullif(s.d->>'service', ''), p_description, ''), 200),
    'category', nullif(left(coalesce(s.d->>'category', ''), 80), ''),
    'skills', public.bound_text_array(s.d->'skills', 20, 80),
    'synonyms', public.bound_text_array(s.d->'synonyms', 30, 60),
    'region', nullif(left(coalesce(s.d->>'region', ''), 120), ''),
    'city', nullif(left(coalesce(s.d->>'city', ''), 120), ''),
    'area', nullif(left(coalesce(s.d->>'area', ''), 120), ''),
    'location', nullif(left(coalesce(s.d->>'location', ''), 200), ''),
    'service_area', CASE jsonb_typeof(s.d->'service_area')
      WHEN 'string' THEN to_jsonb(left(s.d->>'service_area', 200))
      WHEN 'object' THEN jsonb_build_object(
        'type', nullif(left(coalesce(s.d->'service_area'->>'type', ''), 40), ''),
        'city', nullif(left(coalesce(s.d->'service_area'->>'city', ''), 120), ''),
        'raw', nullif(left(coalesce(s.d->'service_area'->>'raw', ''), 200), ''),
        'areas', public.bound_text_array(s.d->'service_area'->'areas', 30, 60)
      )
      ELSE NULL
    END,
    'delivery_mode', nullif(left(coalesce(s.d->>'delivery_mode', ''), 120), ''),
    'additional_info', nullif(left(coalesce(s.d->>'additional_info', ''), 1000), '')
  ))
  FROM (
    SELECT CASE WHEN jsonb_typeof(p_structured_data) = 'object' THEN p_structured_data ELSE '{}'::jsonb END AS d
  ) s;
$$;


ALTER FUNCTION "public"."bound_provider_service_json"("p_structured_data" "jsonb", "p_description" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."bound_text_array"("p_value" "jsonb", "p_max_items" integer, "p_max_len" integer) RETURNS "jsonb"
    LANGUAGE "sql" IMMUTABLE
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
  SELECT coalesce(jsonb_agg(to_jsonb(left(t.v, p_max_len)) ORDER BY t.ord), '[]'::jsonb)
  FROM (
    SELECT e.value #>> '{}' AS v, e.ord
    FROM jsonb_array_elements(
      CASE WHEN jsonb_typeof(p_value) = 'array' THEN p_value ELSE '[]'::jsonb END
    ) WITH ORDINALITY AS e(value, ord)
    WHERE jsonb_typeof(e.value) = 'string'
    ORDER BY e.ord
    LIMIT greatest(p_max_items, 0)
  ) t;
$$;


ALTER FUNCTION "public"."bound_text_array"("p_value" "jsonb", "p_max_items" integer, "p_max_len" integer) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."cancel_agreement"("p_agreement_id" "uuid") RETURNS "public"."agreements"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
declare
  v_uid uuid := auth.uid();
  v_agreement public.agreements;
begin
  if v_uid is null then
    raise exception 'NOT_AUTHENTICATED' using errcode = '28000';
  end if;

  select * into v_agreement from agreements
   where id = p_agreement_id and requester_id = v_uid
   for update;
  if not found then
    raise exception 'AGREEMENT_NOT_FOUND' using errcode = 'P0002';
  end if;

  if v_agreement.state <> 'pending' then
    return v_agreement;
  end if;

  update agreements set state = 'cancelled', responded_at = now()
   where id = p_agreement_id
   returning * into v_agreement;

  update service_requests set state = 'negotiating' where id = v_agreement.request_id;
  update conversations
     set state = 'negotiating', locked_reason = null
   where request_id = v_agreement.request_id
     and state in ('locked_temp', 'agreement_pending');

  perform public._post_system_message(
    v_agreement.conversation_id, v_uid, 'ألغى الزبون طلب الاتفاق.'
  );

  return v_agreement;
end;
$$;


ALTER FUNCTION "public"."cancel_agreement"("p_agreement_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."claim_welcome_bonus"() RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
declare
  v_uid uuid := auth.uid();
  v_amount numeric;
  v_new numeric;
begin
  if v_uid is null then
    raise exception 'NOT_AUTHENTICATED' using errcode = '28000';
  end if;

  if not exists (select 1 from provider_services where provider_id = v_uid and is_active) then
    raise exception 'NOT_A_PROVIDER' using errcode = 'P0001';
  end if;

  v_amount := coalesce((select (value)::text::numeric from app_settings where key = 'signup_bonus_amount'), 0);
  if v_amount <= 0 then
    return jsonb_build_object('granted', false, 'amount', 0,
      'balance', (select available_balance from wallets where user_id = v_uid));
  end if;

  v_new := public._credit_wallet(v_uid, v_amount, 'bonus_credit', 'welcome_bonus', null, 'welcome_bonus:' || v_uid::text);

  return jsonb_build_object(
    'granted', v_new is not null,
    'amount', v_amount,
    'balance', coalesce(v_new, (select available_balance from wallets where user_id = v_uid)));
end;
$$;


ALTER FUNCTION "public"."claim_welcome_bonus"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."clear_expired_verification_file_urls"("p_user_id" "uuid") RETURNS integer
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO ''
    AS $$
declare
  v_count integer := 0;
begin
  if p_user_id is null then
    raise exception 'INVALID_USER_ID' using errcode = '22023';
  end if;

  update public.verifications v
     set id_document_url = null,
         selfie_url = null
   where v.user_id = p_user_id
     and (v.id_document_url is not null or v.selfie_url is not null)
     and exists (
       select 1
         from public.users u
        where u.id = p_user_id
          and u.deleted_at is not null
          and u.deleted_at <= now() - interval '3 months'
     );

  get diagnostics v_count = row_count;
  return v_count;
end;
$$;


ALTER FUNCTION "public"."clear_expired_verification_file_urls"("p_user_id" "uuid") OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."service_requests" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "requester_id" "uuid" NOT NULL,
    "raw_text" "text" NOT NULL,
    "structured_data" "jsonb",
    "urgency" "public"."request_urgency" DEFAULT 'normal'::"public"."request_urgency" NOT NULL,
    "region" "text",
    "state" "public"."request_state" DEFAULT 'draft'::"public"."request_state" NOT NULL,
    "needs_clarification" boolean DEFAULT false NOT NULL,
    "clarification_question" "text",
    "ai_confidence" numeric(4,3),
    "matched_at" timestamp with time zone,
    "completed_at" timestamp with time zone,
    "cancelled_at" timestamp with time zone,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "service_area" "text",
    "additional_info" "text",
    "provider_finished_at" timestamp with time zone
);


ALTER TABLE "public"."service_requests" OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."complete_request"("p_request_id" "uuid") RETURNS "public"."service_requests"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
declare
  v_uid uuid := auth.uid();
  v_req public.service_requests;
  v_ag public.agreements;
  v_days integer;
begin
  if v_uid is null then
    raise exception 'NOT_AUTHENTICATED' using errcode = '28000';
  end if;

  select * into v_req from service_requests
   where id = p_request_id and requester_id = v_uid
   for update;
  if not found then
    raise exception 'REQUEST_NOT_FOUND' using errcode = 'P0002';
  end if;

  if v_req.state in ('completion_pending_rating', 'completed') then
    return v_req;
  end if;
  if v_req.state <> 'active' then
    raise exception 'INVALID_STATE' using errcode = 'P0001';
  end if;

  select * into v_ag from agreements
   where request_id = p_request_id and state = 'active'
   order by created_at desc limit 1;
  if not found then
    raise exception 'NO_ACTIVE_AGREEMENT' using errcode = 'P0001';
  end if;

  update service_requests
     set state = 'completion_pending_rating', completed_at = now()
   where id = p_request_id
   returning * into v_req;

  v_days := coalesce(
    (select (value)::text::integer from app_settings where key = 'chat_writable_after_completion_days'), 7);

  update conversations
     set writable_until = now() + make_interval(days => v_days)
   where id = v_ag.conversation_id;

  update conversations
     set state = 'read_only'
   where request_id = p_request_id
     and id <> v_ag.conversation_id
     and state in ('negotiating', 'locked_temp');

  perform public._post_system_message(
    v_ag.conversation_id, v_uid, 'أنهى الزبون الخدمة. بتقدروا تقيّموا بعض.');

  return v_req;
end;
$$;


ALTER FUNCTION "public"."complete_request"("p_request_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."consume_ai_rate_limit"("p_user_id" "uuid", "p_bucket" "text", "p_per_minute" integer, "p_per_day" integer) RETURNS TABLE("allowed" boolean, "retry_after_seconds" integer, "minute_count" integer, "day_count" integer)
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'private'
    AS $$
DECLARE
  v_now timestamptz := clock_timestamp();
  v_minute_window timestamptz := to_timestamp(floor(extract(epoch FROM clock_timestamp()) / 60) * 60);
  v_day_window timestamptz := date_trunc('day', clock_timestamp() AT TIME ZONE 'UTC') AT TIME ZONE 'UTC';
  v_minute_count integer;
  v_day_count integer;
  v_retry integer;
BEGIN
  IF p_user_id IS NULL OR p_bucket IS NULL OR p_per_minute < 1 OR p_per_day < 1 THEN
    RAISE EXCEPTION 'Invalid rate limit arguments';
  END IF;

  INSERT INTO private.ai_rate_limits AS l (user_id, bucket, minute_window_start, minute_count, day_window_start, day_count)
  VALUES (p_user_id, p_bucket, v_minute_window, 1, v_day_window, 1)
  ON CONFLICT (user_id, bucket) DO UPDATE SET
    minute_count = CASE WHEN l.minute_window_start = EXCLUDED.minute_window_start THEN l.minute_count + 1 ELSE 1 END,
    minute_window_start = EXCLUDED.minute_window_start,
    day_count = CASE WHEN l.day_window_start = EXCLUDED.day_window_start THEN l.day_count + 1 ELSE 1 END,
    day_window_start = EXCLUDED.day_window_start
  RETURNING l.minute_count, l.day_count INTO v_minute_count, v_day_count;

  v_retry := GREATEST(
    CASE WHEN v_minute_count > p_per_minute
         THEN ceil(extract(epoch FROM (v_minute_window + interval '1 minute' - v_now))::numeric)::integer ELSE 0 END,
    CASE WHEN v_day_count > p_per_day
         THEN ceil(extract(epoch FROM (v_day_window + interval '1 day' - v_now))::numeric)::integer ELSE 0 END
  );

  RETURN QUERY SELECT (v_minute_count <= p_per_minute AND v_day_count <= p_per_day), v_retry, v_minute_count, v_day_count;
END;
$$;


ALTER FUNCTION "public"."consume_ai_rate_limit"("p_user_id" "uuid", "p_bucket" "text", "p_per_minute" integer, "p_per_day" integer) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."consume_match_rate_limit"("p_user_id" "uuid") RETURNS TABLE("allowed" boolean, "retry_after_seconds" integer, "minute_count" integer, "day_count" integer)
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'private'
    AS $$
DECLARE
  v_now timestamptz := clock_timestamp();
  v_minute_window timestamptz;
  v_day_window timestamptz;
  v_minute_count integer;
  v_day_count integer;
  v_retry integer;
BEGIN
  IF p_user_id IS NULL THEN
    RAISE EXCEPTION 'User ID is required';
  END IF;

  v_minute_window :=
    to_timestamp(floor(extract(epoch FROM v_now) / 60) * 60);

  v_day_window :=
    date_trunc('day', v_now AT TIME ZONE 'UTC') AT TIME ZONE 'UTC';

  INSERT INTO private.match_service_provider_rate_limits AS limits (
    user_id,
    minute_window_start,
    minute_count,
    day_window_start,
    day_count
  )
  VALUES (
    p_user_id,
    v_minute_window,
    1,
    v_day_window,
    1
  )
  ON CONFLICT (user_id)
  DO UPDATE SET
    minute_count = CASE
      WHEN limits.minute_window_start = EXCLUDED.minute_window_start
      THEN limits.minute_count + 1
      ELSE 1
    END,
    minute_window_start = EXCLUDED.minute_window_start,
    day_count = CASE
      WHEN limits.day_window_start = EXCLUDED.day_window_start
      THEN limits.day_count + 1
      ELSE 1
    END,
    day_window_start = EXCLUDED.day_window_start
  RETURNING
    limits.minute_count,
    limits.day_count
  INTO
    v_minute_count,
    v_day_count;

  v_retry := GREATEST(
    CASE
      WHEN v_minute_count > 5
      THEN ceil(extract(epoch FROM (v_minute_window + interval '1 minute' - v_now))::numeric)::integer
      ELSE 0
    END,
    CASE
      WHEN v_day_count > 30
      THEN ceil(extract(epoch FROM (v_day_window + interval '1 day' - v_now))::numeric)::integer
      ELSE 0
    END
  );

  RETURN QUERY
  SELECT
    (v_minute_count <= 5 AND v_day_count <= 30),
    v_retry,
    v_minute_count,
    v_day_count;
END;
$$;


ALTER FUNCTION "public"."consume_match_rate_limit"("p_user_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."contains_phone_number"("p_text" "text") RETURNS boolean
    LANGUAGE "plpgsql" IMMUTABLE
    SET "search_path" TO 'public'
    AS $_$
declare
  v text;
  m text;
  v_digits integer;
  v_singles integer;
begin
  if p_text is null then
    return false;
  end if;

  v := public.normalize_phone_text(p_text);

  if v ~ '(^|[^0-9])09[[:space:]().-]*[0-9][0-9[:space:]().-]{6,}[0-9]([^0-9]|$)'
     or v ~ '(^|[^0-9])(([+]|00)?963)[[:space:]().-]*9[[:space:]().-]*[0-9][0-9[:space:]().-]{6,}[0-9]([^0-9]|$)'
     or v ~ '(^|[^0-9])[+][[:space:]]*[1-9][0-9[:space:]().-]{7,}[0-9]([^0-9]|$)'
     or v ~ '(^|[^0-9])00[[:space:]]*[1-9][0-9[:space:]().-]{7,}[0-9]([^0-9]|$)'
     or v ~ '(^|[^0-9])[0-9]{9,15}([^0-9]|$)'
     or v ~ '(^|[^0-9])[0-9]([[:space:]().-]+[0-9]){8,14}([^0-9]|$)'
     or v ~ '(^|[^0-9])0[[:space:]().-]*9[[:space:]().-]*[0-9][0-9[:space:]().-]{6,}[0-9]([^0-9]|$)'
     or v ~ '(^|[^0-9])([+]|00)?[[:space:]().-]*9[[:space:]().-]*6[[:space:]().-]*3[[:space:]().-]*9[[:space:]().-]*[0-9][0-9[:space:]().-]{6,}[0-9]([^0-9]|$)' then
    return true;
  end if;

  -- Catch mixed single digits and grouped digits, e.g. "0 9 4 4 5 3 1 345".
  for m in
    select (regexp_matches(v, '[0-9][0-9[:space:]().-]*[0-9]', 'g'))[1]
  loop
    v_digits := length(regexp_replace(m, '[^0-9]', '', 'g'));
    if v_digits >= 9 then
      select count(*) into v_singles
      from unnest(regexp_split_to_array(m, '[[:space:]().-]+')) as token
      where length(token) = 1 and token ~ '^[0-9]$';

      if v_singles >= 3 then
        return true;
      end if;
    end if;
  end loop;

  return false;
end;
$_$;


ALTER FUNCTION "public"."contains_phone_number"("p_text" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."create_agreement"("p_request_id" "uuid", "p_conversation_id" "uuid", "p_requester_id" "uuid", "p_provider_id" "uuid", "p_price" numeric, "p_price_source" "text", "p_commission" numeric) RETURNS "public"."agreements"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
declare
  v_agreement       agreements;
  v_timeout_seconds integer;
begin
  select (value)::text::integer into v_timeout_seconds
  from app_settings where key = 'agreement_approval_timeout_seconds';

  if v_timeout_seconds is null then
    v_timeout_seconds := 240;
  end if;

  insert into agreements(
    request_id, conversation_id, requester_id, provider_id,
    price, price_source, commission_amount, expires_at
  ) values (
    p_request_id, p_conversation_id, p_requester_id, p_provider_id,
    p_price, p_price_source, p_commission,
    now() + (v_timeout_seconds || ' seconds')::interval
  ) returning * into v_agreement;

  update service_requests
    set state = 'agreement_pending_provider'
    where id = p_request_id;

  update conversations
    set state = 'agreement_pending'
    where id = p_conversation_id;

  -- تُصبح المحادثات الأخرى للقراءة فقط مؤقتًا (PRD §10)
  update conversations
    set state = 'locked_temp', locked_reason = 'other_conversation_pending_agreement'
    where request_id = p_request_id
      and id <> p_conversation_id
      and state = 'negotiating';

  return v_agreement;
end;
$$;


ALTER FUNCTION "public"."create_agreement"("p_request_id" "uuid", "p_conversation_id" "uuid", "p_requester_id" "uuid", "p_provider_id" "uuid", "p_price" numeric, "p_price_source" "text", "p_commission" numeric) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."create_wallet_for_new_user"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
begin
  insert into wallets(user_id, currency) values (new.id, 'SYP');
  return new;
end;
$$;


ALTER FUNCTION "public"."create_wallet_for_new_user"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."current_user_is_active"() RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.users u
    WHERE u.id = auth.uid()
      AND u.status = 'active'
      AND u.deleted_at IS NULL
  );
$$;


ALTER FUNCTION "public"."current_user_is_active"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."decide_verification"("p_id" "uuid", "p_decision" "text", "p_reason" "text", "p_admin" "uuid") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
declare
  v public.verifications;
  v_reason text := nullif(btrim(coalesce(p_reason, '')), '');
begin
  if p_admin is null or not exists (
    select 1
    from public.users u
    where u.id = p_admin
      and u.is_admin = true
      and u.admin_role in ('owner', 'support')
      and u.deleted_at is null
      and coalesce(u.status, 'active') = 'active'
  ) then
    raise exception 'FORBIDDEN' using errcode = '42501';
  end if;

  if p_decision not in ('approved', 'rejected') then
    raise exception 'INVALID_DECISION' using errcode = 'P0001';
  end if;
  if p_decision = 'rejected' and v_reason is null then
    raise exception 'REASON_REQUIRED' using errcode = 'P0001';
  end if;

  select * into v from public.verifications where id = p_id for update;
  if not found then
    raise exception 'VERIFICATION_NOT_FOUND' using errcode = 'P0002';
  end if;
  if v.status <> 'pending' then
    raise exception 'ALREADY_DECIDED' using errcode = 'P0001';
  end if;

  update public.verifications
     set status = p_decision::public.verification_status,
         rejection_reason = case when p_decision = 'rejected' then v_reason else null end,
         reviewed_by = p_admin,
         reviewed_at = now()
   where id = p_id;

  update public.users
     set verification_status = p_decision::public.verification_status
   where id = v.user_id;

  insert into public.audit_log (actor_id, action, entity_type, entity_id, metadata)
  values (p_admin, 'admin_decide_verification', 'verification', p_id,
          jsonb_build_object('decision', p_decision, 'user_id', v.user_id, 'reason', v_reason));

  perform public._notify(
    v.user_id,
    case when p_decision = 'approved' then 'verification_approved' else 'verification_rejected' end,
    case when p_decision = 'approved' then 'تم توثيق حسابك' else 'تعذّر توثيق حسابك' end,
    case when p_decision = 'approved'
         then 'أصبح حسابك موثّقاً وتظهر شارة التوثيق للآخرين.'
         else v_reason end,
    jsonb_build_object('route', '/orders/verify-account', 'reference_id', p_id)
  );

  return jsonb_build_object('id', p_id, 'user_id', v.user_id, 'status', p_decision);
end;
$$;


ALTER FUNCTION "public"."decide_verification"("p_id" "uuid", "p_decision" "text", "p_reason" "text", "p_admin" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."delete_my_account"() RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
declare
  v_uid uuid := auth.uid();
  v_ongoing int;
begin
  if v_uid is null then
    raise exception 'NOT_AUTHENTICATED' using errcode = '28000';
  end if;

  -- Refuse while there is work in progress with another person.
  select count(*) into v_ongoing
    from public.agreements a
    join public.service_requests sr on sr.id = a.request_id
   where (a.requester_id = v_uid or a.provider_id = v_uid)
     and (
       a.state = 'pending'
       or (a.state = 'active' and sr.state in ('active', 'agreement_pending_provider'))
     );
  if v_ongoing > 0 then
    raise exception 'ACTIVE_WORK_IN_PROGRESS' using errcode = 'P0001';
  end if;

  -- Personal data owned by the user: delete.
  delete from public.push_tokens where user_id = v_uid;
  delete from public.notifications where user_id = v_uid;
  delete from public.phone_shares where from_user_id = v_uid;
  -- verifications: kept on purpose (safety / legal requests). Do not delete.
  delete from public.provider_services where provider_id = v_uid;

  -- Provider profile row must stay (agreements/conversations reference it): clear text, stop matching.
  update public.provider_profiles set bio = null, is_available = false where user_id = v_uid;

  -- Public profile: anonymize (including the public display name, which also frees it for reuse).
  update public.users
     set full_name = 'حساب محذوف',
         display_name = null,
         display_name_normalized = null,
         phone = null,
         region = null,
         avatar_url = null,
         is_provider = false,
         deleted_at = now()
   where id = v_uid;

  -- Sign-in identity: scrub email/metadata (name, Google picture...), unlink Google, end all sessions, block login.
  delete from auth.identities where user_id = v_uid;
  delete from auth.sessions where user_id = v_uid;
  update auth.users
     set email = 'deleted+' || id::text || '@deleted.invalid',
         phone = null,
         raw_user_meta_data = '{}'::jsonb,
         raw_app_meta_data = jsonb_build_object('deleted', true),
         banned_until = 'infinity'
   where id = v_uid;
end;
$$;


ALTER FUNCTION "public"."delete_my_account"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."enforce_conversation_limit"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    SET "search_path" TO 'public'
    AS $$
declare
  open_count integer;
begin
  select count(*) into open_count
  from conversations
  where request_id = new.request_id
    and state in ('negotiating','agreement_pending','active','locked_temp');

  if open_count >= 3 then
    raise exception 'CONVERSATION_LIMIT_REACHED' using errcode = 'P0001';
  end if;

  return new;
end;
$$;


ALTER FUNCTION "public"."enforce_conversation_limit"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."enforce_provider_service_limit"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  v_count integer;
BEGIN
  IF TG_OP = 'UPDATE' AND NEW.provider_id IS NOT DISTINCT FROM OLD.provider_id THEN
    RETURN NEW;
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended(NEW.provider_id::text, 0));
  SELECT count(*) INTO v_count FROM public.provider_services WHERE provider_id = NEW.provider_id;
  IF v_count >= 30 THEN
    RAISE EXCEPTION 'PROVIDER_SERVICE_LIMIT_REACHED'
      USING ERRCODE = '23514', DETAIL = 'A provider may have at most 30 services';
  END IF;
  RETURN NEW;
END;
$$;


ALTER FUNCTION "public"."enforce_provider_service_limit"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."expire_pending_agreements"() RETURNS integer
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
declare
  r record;
  v_n integer := 0;
begin
  for r in
    select a.id, a.request_id, a.conversation_id, a.requester_id
      from public.agreements a
     where a.state = 'pending'
       and a.expires_at < now()
     order by a.expires_at
     limit 200
     for update of a skip locked
  loop
    update public.agreements
       set state = 'expired', responded_at = now()
     where id = r.id and state = 'pending';

    if found then
      update public.service_requests
         set state = 'negotiating'
       where id = r.request_id and state = 'agreement_pending_provider';

      update public.conversations
         set state = 'negotiating', locked_reason = null
       where request_id = r.request_id
         and state in ('locked_temp', 'agreement_pending');

      perform public._post_system_message(
        r.conversation_id, r.requester_id, 'انتهت مهلة الموافقة على الاتفاق.'
      );
      v_n := v_n + 1;
    end if;
  end loop;

  return v_n;
end;
$$;


ALTER FUNCTION "public"."expire_pending_agreements"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."finalize_overdue_requests"() RETURNS integer
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
declare
  v_hours integer;
  v_finish_hours integer;
  v_noaction_hours integer;
  v_days integer;
  v_n integer := 0;
  r record;
begin
  v_hours := coalesce(
    (select (value)::text::integer from app_settings where key = 'rating_window_hours'), 48);
  v_finish_hours := coalesce(
    (select (value)::text::integer from app_settings where key = 'auto_complete_after_provider_finish_hours'), 48);
  v_noaction_hours := coalesce(
    (select (value)::text::integer from app_settings where key = 'auto_complete_no_action_hours'), 48);
  v_days := coalesce(
    (select (value)::text::integer from app_settings where key = 'chat_writable_after_completion_days'), 7);

  -- (existing) customer pressed "done" but never rated
  for r in
    select sr.id, a.provider_id, a.requester_id, a.conversation_id
      from service_requests sr
      join agreements a on a.request_id = sr.id and a.state = 'active'
     where sr.state = 'completion_pending_rating'
       and sr.completed_at < now() - make_interval(hours => v_hours)
     for update of sr skip locked
  loop
    update service_requests set state = 'completed'
     where id = r.id and state = 'completion_pending_rating';
    if found then
      update provider_profiles
         set completed_services_count = completed_services_count + 1
       where user_id = r.provider_id;
      perform public._post_system_message(
        r.conversation_id, r.requester_id, 'تم اعتماد الطلب تلقائياً لانتهاء مهلة التقييم.');
      v_n := v_n + 1;
    end if;
  end loop;

  -- (new) still "active": provider finished and the customer never answered, or nobody acted at all
  for r in
    select sr.id, a.provider_id, a.requester_id, a.conversation_id
      from service_requests sr
      join agreements a on a.request_id = sr.id and a.state = 'active'
     where sr.state = 'active'
       and (
         (sr.provider_finished_at is not null
            and sr.provider_finished_at < now() - make_interval(hours => v_finish_hours))
         or (sr.provider_finished_at is null and a.responded_at is not null
            and a.responded_at < now() - make_interval(hours => v_noaction_hours))
       )
     for update of sr skip locked
  loop
    update service_requests set state = 'completed', completed_at = now()
     where id = r.id and state = 'active';
    if found then
      update provider_profiles
         set completed_services_count = completed_services_count + 1
       where user_id = r.provider_id;
      update conversations set writable_until = now() + make_interval(days => v_days)
       where id = r.conversation_id;
      perform public._post_system_message(
        r.conversation_id, r.requester_id, 'تم اعتماد الطلب تلقائياً بعد انتهاء المهلة. بتقدروا تقيّموا بعض.');
      v_n := v_n + 1;
    end if;
  end loop;

  update conversations set state = 'read_only'
   where state = 'active' and writable_until is not null and writable_until < now();

  return v_n;
end;
$$;


ALTER FUNCTION "public"."finalize_overdue_requests"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."force_initial_request_state"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    SET "search_path" TO 'public'
    AS $$
begin
  if current_user in ('authenticated', 'anon') then
    new.state := 'submitted';
    new.matched_at := null;
    new.completed_at := null;
    new.cancelled_at := null;
  end if;
  return new;
end;
$$;


ALTER FUNCTION "public"."force_initial_request_state"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."get_conversation_agreement"("p_conversation_id" "uuid") RETURNS SETOF "public"."agreements"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
declare
  v_uid uuid := auth.uid();
  v_agreement public.agreements;
begin
  if v_uid is null then
    return;
  end if;

  select * into v_agreement from agreements a
   where a.conversation_id = p_conversation_id
     and (a.requester_id = v_uid or a.provider_id = v_uid)
   order by a.created_at desc
   limit 1;
  if not found then
    return;
  end if;

  if v_agreement.state = 'pending' and v_agreement.expires_at < now() then
    update agreements set state = 'expired', responded_at = now()
     where id = v_agreement.id and state = 'pending'
     returning * into v_agreement;

    update service_requests set state = 'negotiating' where id = v_agreement.request_id;
    update conversations
       set state = 'negotiating', locked_reason = null
     where request_id = v_agreement.request_id
       and state in ('locked_temp', 'agreement_pending');

    perform public._post_system_message(
      v_agreement.conversation_id, v_agreement.requester_id, 'انتهت مهلة الموافقة على الاتفاق.'
    );
  end if;

  return next v_agreement;
end;
$$;


ALTER FUNCTION "public"."get_conversation_agreement"("p_conversation_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."get_conversation_rating_status"("p_conversation_id" "uuid") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  v_uid uuid := auth.uid();
  v_conv public.conversations;
  v_req public.service_requests;
  v_ag public.agreements;
  v_has_ag boolean;
  v_score smallint;
  v_other_rated boolean := false;
  v_has_non_execution_report boolean := false;
  v_is_provider boolean := false;
  v_reported boolean := false;
  v_window integer;
  v_can_rate boolean := false;
  v_can_report boolean := false;
  v_can_finish boolean := false;
begin
  if v_uid is null then
    return null;
  end if;

  select * into v_conv
    from public.conversations
   where id = p_conversation_id
     and (requester_id = v_uid or provider_id = v_uid);
  if not found then
    return null;
  end if;

  select * into v_req from public.service_requests sr where sr.id = v_conv.request_id;

  select r.score into v_score
    from public.ratings r
   where r.request_id = v_conv.request_id
     and r.from_user_id = v_uid;

  select exists (
    select 1 from public.ratings r
     where r.request_id = v_conv.request_id
       and r.from_user_id <> v_uid
  ) into v_other_rated;

  select exists (
    select 1 from public.reports rep
     where rep.request_id = v_conv.request_id
       and rep.reason = 'non_execution'
  ) into v_has_non_execution_report;

  select * into v_ag from public.agreements a
   where a.request_id = v_conv.request_id and a.state = 'active'
     and (a.requester_id = v_uid or a.provider_id = v_uid)
   order by a.created_at desc limit 1;
  v_has_ag := found;
  v_is_provider := v_has_ag and v_ag.provider_id = v_uid;

  select exists (select 1 from public.reports r where r.request_id = v_conv.request_id and r.reporter_id = v_uid)
    into v_reported;

  v_window := coalesce((select (value)::text::integer from public.app_settings
                         where key = 'problem_report_window_hours'), 48);

  if v_has_ag and v_score is null then
    if v_req.state in ('completion_pending_rating', 'completed') then
      v_can_rate := true;
    elsif v_req.state = 'active' then
      if (v_is_provider and v_req.provider_finished_at is not null) or v_reported then
        v_can_rate := true;
      end if;
    end if;
  end if;

  if v_has_ag and not v_reported and v_req.state in ('active', 'completion_pending_rating', 'completed')
     and (v_req.state = 'active' or v_req.completed_at is null
          or v_req.completed_at >= now() - make_interval(hours => v_window)) then
    v_can_report := true;
  end if;

  if v_is_provider and v_req.state = 'active' and v_req.provider_finished_at is null then
    v_can_finish := true;
  end if;

  return jsonb_build_object(
    'request_id', v_conv.request_id,
    'request_state', v_req.state::text,
    'i_rated', v_score is not null,
    'my_score', v_score,
    'other_rated', v_other_rated,
    'both_rated', (v_score is not null and v_other_rated),
    'has_non_execution_report', v_has_non_execution_report,
    'is_provider', v_is_provider,
    'provider_finished', v_req.provider_finished_at is not null,
    'i_reported', v_reported,
    'can_rate', v_can_rate,
    'can_report', v_can_report,
    'can_finish', v_can_finish
  );
end;
$$;


ALTER FUNCTION "public"."get_conversation_rating_status"("p_conversation_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."get_conversation_write_status"("p_conversation_id" "uuid") RETURNS "jsonb"
    LANGUAGE "plpgsql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
declare
  v_uid uuid := auth.uid();
  v_conv public.conversations;
  v_other uuid;
begin
  if v_uid is null then
    return null;
  end if;

  select * into v_conv from conversations
   where id = p_conversation_id and (requester_id = v_uid or provider_id = v_uid);
  if not found then
    return null;
  end if;

  v_other := case when v_conv.requester_id = v_uid then v_conv.provider_id else v_conv.requester_id end;

  if exists (select 1 from blocks where blocker_id = v_uid and blocked_id = v_other) then
    return jsonb_build_object('writable', false, 'reason', 'blocked_by_me', 'other_user_id', v_other);
  end if;

  if exists (select 1 from blocks where blocker_id = v_other and blocked_id = v_uid) then
    return jsonb_build_object('writable', false, 'reason', 'unavailable', 'other_user_id', v_other);
  end if;

  if v_conv.state not in ('negotiating', 'agreement_pending', 'active')
     or (v_conv.writable_until is not null and v_conv.writable_until <= now()) then
    return jsonb_build_object('writable', false, 'reason', 'closed', 'other_user_id', v_other);
  end if;

  return jsonb_build_object('writable', true, 'reason', null, 'other_user_id', v_other);
end;
$$;


ALTER FUNCTION "public"."get_conversation_write_status"("p_conversation_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."get_counterparty_rating"("p_conversation_id" "uuid") RETURNS "jsonb"
    LANGUAGE "plpgsql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  v_uid uuid := auth.uid();
  v_conv public.conversations;
  v_other uuid;
begin
  if v_uid is null then
    return null;
  end if;
  select * into v_conv from public.conversations c
   where c.id = p_conversation_id and (c.requester_id = v_uid or c.provider_id = v_uid);
  if not found then
    return null;
  end if;
  v_other := case when v_conv.requester_id = v_uid then v_conv.provider_id else v_conv.requester_id end;
  return (select jsonb_build_object('avg', u.rating_avg, 'count', u.rating_count) from public.users u where u.id = v_other);
end;
$$;


ALTER FUNCTION "public"."get_counterparty_rating"("p_conversation_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."get_counterparty_verification"("p_conversation_id" "uuid") RETURNS "jsonb"
    LANGUAGE "plpgsql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
declare
  v_uid uuid := auth.uid();
  v_conv public.conversations;
  v_other uuid;
begin
  if v_uid is null then
    return null;
  end if;

  select * into v_conv from public.conversations c
   where c.id = p_conversation_id
     and (c.requester_id = v_uid or c.provider_id = v_uid);
  if not found then
    return null;
  end if;

  v_other := case when v_conv.requester_id = v_uid then v_conv.provider_id else v_conv.requester_id end;

  return jsonb_build_object(
    'verified', coalesce((select u.verification_status = 'approved' from public.users u where u.id = v_other), false),
    'requested_by_me', exists (
      select 1 from public.messages m
       where m.conversation_id = p_conversation_id
         and m.message_type = 'system'
         and m.sender_id = v_uid
         and m.body = 'طُلب من الطرف الآخر توثيق حسابه لزيادة الأمان.'
    )
  );
end;
$$;


ALTER FUNCTION "public"."get_counterparty_verification"("p_conversation_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."get_home_feed"("p_limit" integer DEFAULT 20) RETURNS TABLE("kind" "text", "body" "text")
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $_$
  with settings as (
    select
      coalesce((select (value)::text::numeric from public.app_settings where key = 'commission_max'), 50) as commission_max,
      coalesce((select (value)::text::integer from public.app_settings where key = 'hide_provider_min_ratings'), 5) as hide_min_ratings,
      coalesce((select (value)::text::numeric from public.app_settings where key = 'hide_provider_below_rating'), 3) as hide_below_rating
  ),
  request_candidates as (
    select r.requester_id as owner_id,
           r.created_at,
           btrim(left(btrim(regexp_replace(
             case
               when r.raw_text like '%توضيح المستخدم:%'
                 then coalesce(
                        nullif(btrim(substring(r.raw_text from '.*توضيح المستخدم:(.*)$')), ''),
                        split_part(r.raw_text, E'\n', 1)
                      )
               else r.raw_text
             end,
             '\s+', ' ', 'g')), 120)) as txt
      from public.service_requests r
      join public.users u
        on u.id = r.requester_id and u.status = 'active' and u.deleted_at is null
     where public.current_user_is_active()
       and r.raw_text is not null
       and r.state <> 'draft'
       and r.created_at > now() - interval '30 days'
       and not exists (
         select 1 from public.blocks b
          where (b.blocker_id = auth.uid() and b.blocked_id = r.requester_id)
             or (b.blocker_id = r.requester_id and b.blocked_id = auth.uid())
       )
  ),
  request_safe as (
    select * from request_candidates
     where char_length(txt) >= 2
       and txt !~* '(https?:|www\.|@)'
       and txt !~* '(واتس|وتساب|whats|تيليجرام|تلغرام|تليجرام|telegram|فايبر|viber|انستغرام|انستقرام|instagram|فيسبوك|فيس بوك|facebook)'
       and char_length(regexp_replace(txt, '[^0-9٠-٩۰-۹]', '', 'g')) < 7
  ),
  request_dedup as (
    select distinct on (owner_id, lower(txt)) owner_id, created_at, txt
      from request_safe
     order by owner_id, lower(txt), created_at desc
  ),
  request_capped as (
    select txt, created_at,
           row_number() over (partition by owner_id order by created_at desc) as rn
      from request_dedup
  ),
  offer_candidates as (
    select ps.provider_id as owner_id,
           ps.created_at,
           btrim(left(btrim(regexp_replace(coalesce(ps.structured_data->>'service', ''), '\s+', ' ', 'g')), 80)) as txt
      from public.provider_services ps
      join public.users u
        on u.id = ps.provider_id and u.status = 'active' and u.deleted_at is null
      join public.provider_profiles pp
        on pp.user_id = ps.provider_id and pp.is_available = true
      cross join settings s
     where public.current_user_is_active()
       and ps.is_active = true
       and coalesce((select w.available_balance from public.wallets w where w.user_id = ps.provider_id), 0) >= s.commission_max
       and not (u.rating_count >= s.hide_min_ratings and u.rating_avg < s.hide_below_rating)
       and not exists (
         select 1 from public.blocks b
          where (b.blocker_id = auth.uid() and b.blocked_id = ps.provider_id)
             or (b.blocker_id = ps.provider_id and b.blocked_id = auth.uid())
       )
  ),
  offer_safe as (
    select * from offer_candidates
     where char_length(txt) >= 2
       and txt !~* '(https?:|www\.|@)'
       and txt !~* '(واتس|وتساب|whats|تيليجرام|تلغرام|تليجرام|telegram|فايبر|viber|انستغرام|انستقرام|instagram|فيسبوك|فيس بوك|facebook)'
       and char_length(regexp_replace(txt, '[^0-9٠-٩۰-۹]', '', 'g')) < 7
  ),
  offer_dedup as (
    select distinct on (lower(txt)) owner_id, created_at, txt
      from offer_safe
     order by lower(txt), created_at desc
  ),
  offer_capped as (
    select txt, created_at,
           row_number() over (partition by owner_id order by created_at desc) as rn
      from offer_dedup
  ),
  merged as (
    select 'request'::text as kind, txt, created_at from request_capped where rn <= 3
    union all
    select 'offer'::text as kind, txt, created_at from offer_capped where rn <= 3
  )
  select m.kind, m.txt
    from merged m
   order by m.created_at desc
   limit greatest(1, least(coalesce(p_limit, 20), 20));
$_$;


ALTER FUNCTION "public"."get_home_feed"("p_limit" integer) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."get_job_contact"("p_job_id" "uuid") RETURNS TABLE("contact_type" "text", "contact_value" "text")
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
declare
  v_owner uuid;
  v_limit record;
begin
  if auth.uid() is null or not public.current_user_is_active() then
    raise exception 'FORBIDDEN' using errcode = '42501';
  end if;

  -- نفس شرط الرؤية السابق: وظيفة فعّالة غير منتهية، أو وظيفة المستخدم نفسه
  select j.user_id into v_owner
    from public.job_posts j
   where j.id = p_job_id
     and ((j.status = 'active' and j.expires_at > now()) or j.user_id = auth.uid());
  if not found then
    return;
  end if;

  -- صاحب الوظيفة يقرأ وسيلة تواصله هو: لا خصوصية معرّضة ولا حد
  if v_owner is distinct from auth.uid() then
    select * into v_limit
      from public.consume_ai_rate_limit(
        auth.uid(),
        'job_contact',
        public._job_setting_int('jobs_contact_per_minute', 10),
        public._job_setting_int('jobs_contact_per_day', 100));
    if not v_limit.allowed then
      -- الاستثناء يتراجع عن زيادة العدّاد، فيبقى العدّاد عند الحد ولا تتراكم محاولات المحجوب
      raise exception 'RATE_LIMITED' using errcode = 'P0001', hint = v_limit.retry_after_seconds::text;
    end if;
  end if;

  return query
    select j.contact_type, j.contact_value
      from public.job_posts j
     where j.id = p_job_id;
end;
$$;


ALTER FUNCTION "public"."get_job_contact"("p_job_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."get_my_blocked_users"() RETURNS TABLE("user_id" "uuid", "full_name" "text", "region" "text", "blocked_at" timestamp with time zone)
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
  select b.blocked_id, coalesce(nullif(u.display_name, ''), nullif(u.full_name, ''), 'مستخدم'), u.region, b.created_at
  from public.blocks b
  join public.users u on u.id = b.blocked_id
  where b.blocker_id = auth.uid()
  order by b.created_at desc;
$$;


ALTER FUNCTION "public"."get_my_blocked_users"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."get_my_conversations"() RETURNS TABLE("conversation_id" "uuid", "request_id" "uuid", "state" "text", "my_role" "text", "other_user_id" "uuid", "other_name" "text", "other_avatar_url" "text", "other_region" "text", "other_verification_status" "text", "request_text" "text", "last_message_body" "text", "last_message_at" timestamp with time zone, "last_message_sender" "uuid", "unread_count" integer, "updated_at" timestamp with time zone)
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
  select
    c.id,
    c.request_id,
    c.state::text,
    case when c.requester_id = auth.uid() then 'requester' else 'provider' end,
    o.id,
    coalesce(nullif(o.display_name, ''), o.full_name),
    o.avatar_url,
    o.region,
    o.verification_status::text,
    sr.raw_text,
    lm.body,
    lm.created_at,
    lm.sender_id,
    (select count(*)::int from public.messages m
      where m.conversation_id = c.id
        and m.sender_id <> auth.uid()
        and m.read_at is null),
    c.updated_at
  from public.conversations c
  join public.users o
    on o.id = case when c.requester_id = auth.uid() then c.provider_id else c.requester_id end
  join public.service_requests sr on sr.id = c.request_id
  left join lateral (
    select m.body, m.created_at, m.sender_id
    from public.messages m
    where m.conversation_id = c.id
    order by m.created_at desc
    limit 1
  ) lm on true
  where c.requester_id = auth.uid() or c.provider_id = auth.uid()
  order by coalesce(lm.created_at, c.updated_at) desc;
$$;


ALTER FUNCTION "public"."get_my_conversations"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."get_my_order_history"() RETURNS TABLE("request_id" "uuid", "description" "text", "state" "text", "region" "text", "is_urgent" boolean, "created_at" timestamp with time zone, "updated_at" timestamp with time zone, "completed_at" timestamp with time zone, "rating_deadline" timestamp with time zone, "provider_id" "uuid", "provider_name" "text", "agreed_price" numeric, "commission_amount" numeric, "my_rating" integer, "my_comment" "text", "my_tags" "text"[])
    LANGUAGE "sql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
  select
    sr.id,
    sr.raw_text,
    case
      when sr.state = 'cancelled' and exists (
        select 1 from public.reports rep
         where rep.request_id = sr.id and rep.reason = 'non_execution'
      ) then 'not_executed_review'
      else sr.state::text
    end,
    sr.region,
    sr.urgency::text = 'urgent',
    sr.created_at,
    sr.updated_at,
    sr.completed_at,
    case when sr.state = 'completion_pending_rating'
         then sr.completed_at + make_interval(hours => coalesce(
              (select (value)::text::integer from public.app_settings where key = 'rating_window_hours'), 48))
    end,
    a.provider_id,
    coalesce(nullif(u.display_name, ''), u.full_name),
    a.price,
    a.commission_amount,
    r.score::int,
    r.comment,
    r.tags
  from public.service_requests sr
  left join lateral (
    select * from public.agreements ag
     where ag.request_id = sr.id
       and (
         ag.state = 'active'
         or (ag.state = 'cancelled' and exists (
           select 1 from public.reports rep
            where rep.request_id = sr.id and rep.reason = 'non_execution'
         ))
       )
     order by ag.created_at desc limit 1
  ) a on true
  left join public.users u on u.id = a.provider_id
  left join public.ratings r on r.request_id = sr.id and r.from_user_id = auth.uid()
  where sr.requester_id = auth.uid()
    and sr.state in ('completion_pending_rating', 'completed', 'cancelled', 'expired')
  order by coalesce(sr.completed_at, sr.updated_at) desc;
$$;


ALTER FUNCTION "public"."get_my_order_history"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."get_my_order_history_v2"() RETURNS TABLE("request_id" "uuid", "description" "text", "state" "text", "region" "text", "is_urgent" boolean, "created_at" timestamp with time zone, "updated_at" timestamp with time zone, "completed_at" timestamp with time zone, "rating_deadline" timestamp with time zone, "provider_id" "uuid", "provider_name" "text", "agreed_price" numeric, "commission_amount" numeric, "my_rating" integer, "my_comment" "text", "my_tags" "text"[], "customer_id" "uuid", "customer_name" "text", "my_role" "text")
    LANGUAGE "sql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
  select sr.id, sr.raw_text,
    case when sr.state = 'cancelled' and exists (
      select 1 from public.reports rep where rep.request_id = sr.id and rep.reason = 'non_execution'
    ) then 'not_executed_review' else sr.state::text end,
    sr.region, sr.urgency::text = 'urgent', sr.created_at, sr.updated_at, sr.completed_at,
    case when sr.state = 'completion_pending_rating'
      then sr.completed_at + make_interval(hours => coalesce(
        (select (value)::text::integer from public.app_settings where key = 'rating_window_hours'), 48))
    end,
    a.provider_id, coalesce(nullif(pu.display_name, ''), pu.full_name), a.price, a.commission_amount,
    r.score::int, r.comment, r.tags, sr.requester_id, coalesce(nullif(cu.display_name, ''), cu.full_name),
    case when sr.requester_id = auth.uid() then 'customer' else 'provider' end
  from public.service_requests sr
  join lateral (
    select ag.* from public.agreements ag
    where ag.request_id = sr.id
      and (ag.requester_id = auth.uid() or ag.provider_id = auth.uid())
      and (ag.state = 'active' or (ag.state = 'cancelled' and exists (
        select 1 from public.reports rep where rep.request_id = sr.id and rep.reason = 'non_execution'
      )))
    order by ag.created_at desc limit 1
  ) a on true
  left join public.users pu on pu.id = a.provider_id
  left join public.users cu on cu.id = sr.requester_id
  left join public.ratings r on r.request_id = sr.id and r.from_user_id = auth.uid()
  where auth.uid() is not null
    and (sr.requester_id = auth.uid() or a.provider_id = auth.uid())
    and sr.state in ('active', 'completion_pending_rating', 'completed', 'cancelled', 'expired')
  order by coalesce(sr.completed_at, sr.updated_at) desc;
$$;


ALTER FUNCTION "public"."get_my_order_history_v2"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."get_my_provider_jobs"() RETURNS TABLE("agreement_id" "uuid", "request_id" "uuid", "conversation_id" "uuid", "agreement_state" "text", "request_state" "text", "requester_id" "uuid", "requester_name" "text", "request_text" "text", "region" "text", "price" numeric, "commission_amount" numeric, "created_at" timestamp with time zone, "expires_at" timestamp with time zone, "completed_at" timestamp with time zone, "rating_received" integer, "rating_given" integer)
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
  select
    a.id,
    a.request_id,
    a.conversation_id,
    a.state::text,
    sr.state::text,
    a.requester_id,
    coalesce(nullif(coalesce(nullif(u.display_name, ''), u.full_name), ''), 'زبون'),
    sr.raw_text,
    sr.region,
    a.price,
    a.commission_amount,
    a.created_at,
    a.expires_at,
    sr.completed_at,
    null::int,
    rg.score::int
  from public.agreements a
  join public.service_requests sr on sr.id = a.request_id
  join public.users u on u.id = a.requester_id
  left join public.ratings rg
         on rg.request_id = a.request_id and rg.from_user_id = a.provider_id
  where a.provider_id = auth.uid()
  order by a.created_at desc
  limit 100;
$$;


ALTER FUNCTION "public"."get_my_provider_jobs"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."get_phone_share_status"("p_conversation_id" "uuid") RETURNS "jsonb"
    LANGUAGE "plpgsql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
declare
  v_uid uuid := auth.uid();
  v_ag public.agreements;
  v_other uuid;
  v_i_shared boolean;
  v_other_shared boolean;
  v_phone text;
  v_name text;
  v_conv_state text;
  v_conv_open boolean;
begin
  if v_uid is null then
    return jsonb_build_object('available', false);
  end if;

  select * into v_ag
    from public.agreements a
   where a.conversation_id = p_conversation_id
     and a.state in ('pending', 'active')
     and (a.requester_id = v_uid or a.provider_id = v_uid)
   order by a.created_at desc
   limit 1;
  if not found then
    return jsonb_build_object('available', false);
  end if;

  v_other := case when v_ag.requester_id = v_uid then v_ag.provider_id else v_ag.requester_id end;

  select exists (select 1 from public.phone_shares s where s.agreement_id = v_ag.id and s.from_user_id = v_uid) into v_i_shared;
  select exists (select 1 from public.phone_shares s where s.agreement_id = v_ag.id and s.from_user_id = v_other) into v_other_shared;

  select c.state::text, (c.writable_until is null or c.writable_until > now())
    into v_conv_state, v_conv_open
    from public.conversations c where c.id = p_conversation_id;

  if v_other_shared and v_ag.state = 'active' then
    select u.phone, nullif(coalesce(nullif(u.display_name, ''), u.full_name), '') into v_phone, v_name from public.users u where u.id = v_other;
  end if;

  return jsonb_build_object(
    'available', true,
    'agreement_state', v_ag.state::text,
    'i_shared', v_i_shared,
    'other_shared', (v_other_shared and v_ag.state = 'active'),
    'other_phone', v_phone,
    'other_name', v_name,
    'i_have_phone', exists (select 1 from public.users u where u.id = v_uid and coalesce(u.phone, '') <> ''),
    'conversation_state', v_conv_state,
    'can_share', (v_ag.state = 'active' and v_conv_state = 'active' and coalesce(v_conv_open, false) and not v_i_shared)
  );
end;
$$;


ALTER FUNCTION "public"."get_phone_share_status"("p_conversation_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."get_provider_candidates"("p_request_id" "uuid", "p_limit" integer DEFAULT 50) RETURNS TABLE("provider_id" "uuid", "rating_avg" numeric, "rating_count" integer, "completed_services_count" integer, "full_name" "text", "avatar_url" "text", "region" "text", "verification_status" "text", "services" "jsonb", "preliminary_score" integer)
    LANGUAGE "sql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
with request_row as (
  select sr.id, sr.requester_id, coalesce(sr.structured_data,'{}'::jsonb) data,
    array_remove(array[
      public.norm_region(u.region), public.norm_region(sr.region),
      public.norm_region(sr.structured_data->>'region'),
      public.norm_region(sr.structured_data->>'city'),
      public.norm_region(sr.structured_data->'service_area'->>'city')
    ],'') cities,
    array_remove(array[
      public.norm_region(sr.structured_data->>'area'),
      public.norm_region(sr.structured_data->>'location'),
      public.norm_region(sr.service_area),
      public.norm_region(sr.structured_data->>'service_area')
    ] || coalesce((select array_agg(public.norm_region(x)) from unnest(public.jsonb_place_texts(sr.structured_data->'service_area')) x),'{}'::text[]),'') places
  from public.service_requests sr
  join public.users u on u.id=sr.requester_id
  where sr.id=p_request_id and sr.requester_id=auth.uid()
  limit 1
),
request_terms as (
  select distinct t.term from request_row r
  cross join lateral (
    select regexp_split_to_table(
      public.norm_ar(concat_ws(' ',r.data->>'service',r.data->>'category',
        public.jsonb_text_list(r.data->'skills'),public.jsonb_text_list(r.data->'synonyms'))),
      ' +'
    ) raw
  ) w
  cross join lateral (select regexp_replace(w.raw,'^ال','') base) b
  cross join lateral (values (b.base),(case when length(b.base)>=5 then left(b.base,greatest(4,length(b.base)-1)) end)) t(term)
  where t.term is not null and length(t.term)>=3
    and b.base not in ('خدمه','خدمات','عام','عامه','اعمال','مهام','مهارات','مدرس','معلم','معلمه','استاذ','استاذه','مدرسه','تعليم','تدريس','تعلم','لغه','لغات','مطلوب','بدي','اريد','احتاج','خدماتي','خدمتي','دروس','درس','خصوصي','خصوصيه','خاص','خاصه','دورات','دوره','كورس','كورسات','تدريب','تعليمي','تعليميه','تدريسي','فني','عمل','شغل')
    and t.term not in ('خدمه','خدمات','عام','عامه','اعمال','مهام','مهارات','مدرس','معلم','معلمه','استاذ','استاذه','مدرسه','تعليم','تدريس','تعلم','لغه','لغات','مطلوب','بدي','اريد','احتاج','خدماتي','خدمتي','دروس','درس','خصوصي','خصوصيه','خاص','خاصه','دورات','دوره','كورس','كورسات','تدريب','تعليمي','تعليميه','تدريسي','فني','عمل','شغل')
),
provider_docs as (
  select ps.provider_id,
    public.norm_ar(concat_ws(' ',ps.description,ps.structured_data->>'service',
      ps.structured_data->>'category',public.jsonb_text_list(ps.structured_data->'skills'),
      public.jsonb_text_list(ps.structured_data->'synonyms'))) doc,
    public.norm_ar(ps.structured_data->>'category') category,
    array_remove(array[
      public.norm_region(u.region), public.norm_region(ps.structured_data->>'city'),
      public.norm_region(ps.structured_data->>'region'),
      public.norm_region(ps.structured_data->'service_area'->>'city')
    ],'') cities,
    array_remove(array[
      public.norm_region(ps.structured_data->>'area'),
      public.norm_region(ps.structured_data->>'location'),
      public.norm_region(ps.structured_data->>'service_area')
    ] || coalesce((select array_agg(public.norm_region(x)) from unnest(public.jsonb_place_texts(ps.structured_data->'service_area')) x),'{}'::text[]),'') places
  from public.provider_services ps
  join public.users u on u.id=ps.provider_id
  where ps.is_active=true
),
provider_scored as (
  select pd.provider_id,
    count(distinct rt.term)::integer word_matches,
    case when (select public.norm_ar(data->>'category') from request_row)<>'' 
      and bool_or(pd.category=(select public.norm_ar(data->>'category') from request_row))
      then 1 else 0 end category_match,
    max(case
      when exists(select 1 from unnest(pd.places) pp_place, unnest((select places from request_row)) rp_place where public.region_matches(pp_place,rp_place)) then 2
      when exists(select 1 from unnest(pd.cities) pc, unnest((select cities from request_row)) rc where public.region_matches(pc,rc)) then 1
      else 0
    end)::integer location_tier
  from provider_docs pd
  join public.provider_profiles pp on pp.user_id=pd.provider_id
  left join request_terms rt on pd.doc like '%'||rt.term||'%'
  where pp.is_available=true and pd.provider_id<>(select requester_id from request_row)
    and coalesce((select w.available_balance from public.wallets w where w.user_id=pd.provider_id), 0) >= coalesce((select (value)::text::numeric from public.app_settings where key='commission_max'), 50)
      and not exists (select 1 from public.users ur where ur.id=pd.provider_id
      and ur.rating_count >= coalesce((select (value)::text::integer from public.app_settings where key='hide_provider_min_ratings'),5)
      and ur.rating_avg < coalesce((select (value)::text::numeric from public.app_settings where key='hide_provider_below_rating'),3))
  group by pd.provider_id
),
eligible as (
  select s.provider_id,s.word_matches,
    (s.category_match*60+s.word_matches*10+
      case when s.location_tier=2 then 40 when s.location_tier=1 then 20 else 0 end) preliminary_score
  from provider_scored s
  where s.word_matches > 0
    and (cardinality((select cities from request_row))=0 or s.location_tier>0)
),
final_chosen as (
  select e.provider_id,e.preliminary_score,e.word_matches
  from eligible e
  order by e.preliminary_score desc,e.word_matches desc,e.provider_id
  limit greatest(1,least(coalesce(p_limit,50),100))
),
chosen as (
  select * from final_chosen
)
select c.provider_id,pp.rating_avg,pp.rating_count,pp.completed_services_count,coalesce(nullif(u.display_name, ''), u.full_name),u.avatar_url,u.region,
  u.verification_status::text,
  coalesce((
    select jsonb_agg(
      public.bound_provider_service_json(ps2.structured_data, ps2.description)
      order by ps2.word_matches desc, ps2.category_match desc, ps2.created_at desc
    )
    from (
      select ps3.structured_data, ps3.description, ps3.created_at,
        (select count(distinct rt.term)
         from request_terms rt
         where public.norm_ar(concat_ws(' ', ps3.description,
           ps3.structured_data->>'service', ps3.structured_data->>'category',
           public.jsonb_text_list(ps3.structured_data->'skills'),
           public.jsonb_text_list(ps3.structured_data->'synonyms')
         )) like '%' || rt.term || '%') as word_matches,
        case
          when nullif((select public.norm_ar(r.data->>'category') from request_row r), '') is not null
           and public.norm_ar(ps3.structured_data->>'category') =
             (select public.norm_ar(r.data->>'category') from request_row r)
          then 1 else 0
        end as category_match
      from public.provider_services ps3
      where ps3.provider_id=c.provider_id and ps3.is_active=true
      order by word_matches desc, category_match desc, ps3.created_at desc
      limit 5
    ) ps2
  ),'[]'::jsonb) services,
  c.preliminary_score
from chosen c
join public.provider_profiles pp on pp.user_id=c.provider_id
join public.users u on u.id=c.provider_id
order by c.preliminary_score desc,c.word_matches desc,c.provider_id;
$$;


ALTER FUNCTION "public"."get_provider_candidates"("p_request_id" "uuid", "p_limit" integer) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."get_push_secret"() RETURNS "text"
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
  select decrypted_secret from vault.decrypted_secrets where name = 'push_webhook_secret' limit 1;
$$;


ALTER FUNCTION "public"."get_push_secret"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."get_push_targets"("p_notification_id" "uuid") RETURNS "jsonb"
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
  select jsonb_build_object(
    'notification_id', n.id,
    'user_id', n.user_id,
    'type', n.type,
    'payload', n.payload,
    'tokens', coalesce((select jsonb_agg(t.token) from push_tokens t where t.user_id = n.user_id), '[]'::jsonb)
  )
  from notifications n
  where n.id = p_notification_id;
$$;


ALTER FUNCTION "public"."get_push_targets"("p_notification_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."get_request_candidates"("p_request_id" "uuid") RETURNS TABLE("provider_id" "uuid", "rank" integer, "match_score" numeric, "rating_avg" numeric, "rating_count" integer, "completed_services_count" integer, "full_name" "text", "avatar_url" "text", "region" "text", "verification_status" "text")
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
  select
    c.provider_id,
    c.rank,
    c.match_score,
    pp.rating_avg,
    pp.rating_count,
    pp.completed_services_count,
    coalesce(nullif(u.display_name, ''), u.full_name),
    u.avatar_url,
    u.region,
    u.verification_status::text
  from public.candidates c
  join public.service_requests sr on sr.id = c.request_id
  join public.provider_profiles pp on pp.user_id = c.provider_id
  join public.users u on u.id = c.provider_id
  where c.request_id = p_request_id
    and sr.requester_id = auth.uid()
  order by c.rank asc;
$$;


ALTER FUNCTION "public"."get_request_candidates"("p_request_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."get_verification_cleanup_secret"() RETURNS "text"
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO ''
    AS $$
  select decrypted_secret
  from vault.decrypted_secrets
  where name = 'verification_cleanup_secret'
  limit 1;
$$;


ALTER FUNCTION "public"."get_verification_cleanup_secret"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."guard_display_name_write"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
declare
  v_rpc_owner name;
begin
  if new.display_name is distinct from old.display_name
      or new.display_name_normalized is distinct from old.display_name_normalized
      or new.display_name_changed_at is distinct from old.display_name_changed_at
      or new.display_name_prompted_at is distinct from old.display_name_prompted_at then
    select pg_get_userbyid(p.proowner)
      into v_rpc_owner
      from pg_proc p
     where p.oid = 'public.set_my_display_name(text)'::regprocedure;

    if current_user is distinct from v_rpc_owner then
      raise exception 'DISPLAY_NAME_WRITE_NOT_ALLOWED' using errcode = '42501';
    end if;
  end if;
  return new;
end;
$$;


ALTER FUNCTION "public"."guard_display_name_write"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."is_blocked_between"("p_a" "uuid", "p_b" "uuid") RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
  select auth.uid() is not null
     and auth.uid() in (p_a, p_b)
     and exists (
       select 1 from blocks
       where (blocker_id = p_a and blocked_id = p_b)
          or (blocker_id = p_b and blocked_id = p_a)
     );
$$;


ALTER FUNCTION "public"."is_blocked_between"("p_a" "uuid", "p_b" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."is_candidate_for_request"("p_request_id" "uuid") RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
  select exists (
    select 1 from candidates
    where request_id = p_request_id
      and provider_id = auth.uid()
  );
$$;


ALTER FUNCTION "public"."is_candidate_for_request"("p_request_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."job_ad_event"("p_ad_id" "uuid", "p_event" "text") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
declare
  v_uid uuid := auth.uid();
  v_limit record;
  v_counted boolean;
begin
  if v_uid is null or not public.current_user_is_active() then
    raise exception 'FORBIDDEN' using errcode = '42501';
  end if;
  if p_event is null or p_event not in ('impression', 'click') then
    raise exception 'INVALID_EVENT' using errcode = 'P0001';
  end if;

  -- حد عام على الاستدعاءات. عند تجاوزه نتجاهل الحدث بصمت (العميل لا ينتظر ولا يعرض خطأ)
  select * into v_limit
    from public.consume_ai_rate_limit(v_uid, 'job_ad_event', 60, 2000);
  if not v_limit.allowed then
    return;
  end if;

  -- الإعلان يجب أن يكون فعّالاً الآن (نفس تعريف is_live في admin_list_job_ads)
  if not exists (
    select 1 from public.job_ads a
     where a.id = p_ad_id
       and a.is_active
       and (a.starts_at is null or a.starts_at <= now())
       and (a.ends_at is null or a.ends_at > now())
  ) then
    return;
  end if;

  -- حدث واحد محسوب لكل (مستخدم، إعلان، نوع) كل 24 ساعة
  insert into private.job_ad_event_log as l (user_id, ad_id, event, last_counted_at)
  values (v_uid, p_ad_id, p_event, now())
  on conflict (user_id, ad_id, event) do update
    set last_counted_at = now()
    where l.last_counted_at <= now() - interval '1 day'
  returning true into v_counted;

  if v_counted is not true then
    return;
  end if;

  if p_event = 'impression' then
    update public.job_ads set impressions = impressions + 1 where id = p_ad_id;
  else
    update public.job_ads set clicks = clicks + 1 where id = p_ad_id;
  end if;
end;
$$;


ALTER FUNCTION "public"."job_ad_event"("p_ad_id" "uuid", "p_event" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."job_normalize_text"("p_text" "text", "p_keep_spaces" boolean DEFAULT false) RETURNS "text"
    LANGUAGE "sql" IMMUTABLE
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
  select btrim(
    regexp_replace(
      regexp_replace(
        regexp_replace(
          translate(
            translate(lower(coalesce(p_text, '')), '٠١٢٣٤٥٦٧٨٩', '0123456789'),
            'أإآٱىةؤئـ', 'اااايهوي'),
          '[\u064B-\u065F\u0670]', '', 'g'),
        case when p_keep_spaces then '[^\u0621-\u064Aa-z0-9]+' else '[^\u0621-\u064Aa-z0-9]' end,
        case when p_keep_spaces then ' ' else '' end,
        'g'),
      '(.)\1+', '\1', 'g'));
$$;


ALTER FUNCTION "public"."job_normalize_text"("p_text" "text", "p_keep_spaces" boolean) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."job_posts_before_write"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
declare
  v_is_admin boolean;
  v_check_text boolean := (tg_op = 'INSERT');
  v_active int;
begin
  if pg_trigger_depth() > 1 then
    return new;
  end if;

  v_is_admin := auth.uid() is null
    or exists (select 1 from public.users u
                where u.id = auth.uid() and u.is_admin and u.deleted_at is null);

  new.title := btrim(new.title);
  new.description := btrim(new.description);
  new.region := btrim(new.region);
  new.area := nullif(btrim(coalesce(new.area, '')), '');
  new.salary_text := nullif(btrim(coalesce(new.salary_text, '')), '');
  new.skills := coalesce((
    select array_agg(x order by x)
      from (select distinct left(btrim(regexp_replace(s, '\s+', ' ', 'g')), 30) as x
              from unnest(coalesce(new.skills, '{}'::text[])) as s) q
     where x <> ''), '{}'::text[]);

  if new.contact_type in ('phone', 'whatsapp') then
    new.contact_value := regexp_replace(
      translate(coalesce(new.contact_value, ''), '٠١٢٣٤٥٦٧٨٩', '0123456789'),
      '[\s\-().]', '', 'g');
  else
    new.contact_value := btrim(coalesce(new.contact_value, ''));
  end if;

  if tg_op = 'UPDATE' then
    v_check_text := new.title is distinct from old.title
      or new.description is distinct from old.description
      or new.area is distinct from old.area
      or new.salary_text is distinct from old.salary_text
      or new.skills is distinct from old.skills
      or new.contact_value is distinct from old.contact_value;
  end if;
  if v_check_text and public.job_text_is_blocked(concat_ws(' ', new.title, new.description,
       new.area, new.salary_text, array_to_string(new.skills, ' '), new.contact_value)) then
    raise exception 'JOB_CONTENT_BLOCKED' using errcode = 'P0001';
  end if;

  if tg_op = 'INSERT' then
    if not v_is_admin and not coalesce(
         (select (value)::text::boolean from public.app_settings where key = 'jobs_enabled'), false) then
      raise exception 'JOBS_DISABLED' using errcode = 'P0001';
    end if;
    new.status := 'active';
    new.hidden_reason := null;
    new.created_at := now();
    new.expires_at := now() + make_interval(days => public._job_setting_int('jobs_expiry_days', 30));
    if not v_is_admin then
      perform pg_advisory_xact_lock(hashtext('job_posts:' || new.user_id::text));
      select count(*) into v_active from public.job_posts
       where user_id = new.user_id and status = 'active' and expires_at > now();
      if v_active >= public._job_setting_int('jobs_max_active_per_user', 5) then
        raise exception 'JOB_LIMIT_REACHED' using errcode = 'P0001';
      end if;
    end if;
  else
    if not v_is_admin then
      new.user_id := old.user_id;
      new.created_at := old.created_at;
      new.hidden_reason := old.hidden_reason;
      new.expires_at := old.expires_at;
      if old.status = 'hidden' then
        new.status := 'hidden';
      elsif new.status = 'hidden' then
        raise exception 'FORBIDDEN' using errcode = '42501';
      end if;
    end if;
    if new.status = 'active' and (old.status <> 'active' or old.expires_at <= now()) then
      if not v_is_admin then
        perform pg_advisory_xact_lock(hashtext('job_posts:' || new.user_id::text));
        select count(*) into v_active from public.job_posts
         where user_id = new.user_id and status = 'active' and expires_at > now() and id <> new.id;
        if v_active >= public._job_setting_int('jobs_max_active_per_user', 5) then
          raise exception 'JOB_LIMIT_REACHED' using errcode = 'P0001';
        end if;
      end if;
      new.expires_at := now() + make_interval(days => public._job_setting_int('jobs_expiry_days', 30));
      new.hidden_reason := null;
    end if;
  end if;

  return new;
end;
$$;


ALTER FUNCTION "public"."job_posts_before_write"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."job_reports_after_insert"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
declare
  v_threshold int := public._job_setting_int('jobs_report_auto_hide_threshold', 3);
begin
  if v_threshold > 0
     and (select count(*) from public.job_reports where job_id = new.job_id and status = 'open') >= v_threshold then
    update public.job_posts
       set status = 'hidden', hidden_reason = 'auto_reports'
     where id = new.job_id and status = 'active';
  end if;
  return new;
end;
$$;


ALTER FUNCTION "public"."job_reports_after_insert"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."job_text_is_blocked"("p_text" "text") RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
  select exists (
    select 1
      from public.job_blocked_words w
     where char_length(public.job_normalize_text(w.word)) >= 2
       and (
         (not w.whole_word
            and position(public.job_normalize_text(w.word) in public.job_normalize_text(p_text)) > 0)
         or (w.whole_word
            and (' ' || public.job_normalize_text(p_text, true) || ' ')
                like ('% ' || public.job_normalize_text(w.word, true) || ' %'))
       )
  );
$$;


ALTER FUNCTION "public"."job_text_is_blocked"("p_text" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."jsonb_place_texts"("j" "jsonb") RETURNS "text"[]
    LANGUAGE "sql" IMMUTABLE PARALLEL SAFE
    SET "search_path" TO 'public'
    AS $$
  select case jsonb_typeof(j)
    when 'string' then array[j #>> '{}']
    when 'object' then
      array_remove(array[j->>'city', j->>'raw'], null)
      || coalesce(
           case when jsonb_typeof(j->'areas') = 'array'
                then (select array_agg(a) from jsonb_array_elements_text(j->'areas') a) end,
           '{}'::text[])
    else '{}'::text[]
  end;
$$;


ALTER FUNCTION "public"."jsonb_place_texts"("j" "jsonb") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."jsonb_text_list"("j" "jsonb") RETURNS "text"
    LANGUAGE "sql" IMMUTABLE PARALLEL SAFE
    SET "search_path" TO 'public'
    AS $$
  select case jsonb_typeof(j)
    when 'array' then (select string_agg(x, ' ') from jsonb_array_elements_text(j) x)
    when 'string' then j #>> '{}'
    else ''
  end;
$$;


ALTER FUNCTION "public"."jsonb_text_list"("j" "jsonb") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."mark_all_my_messages_delivered"() RETURNS integer
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
declare
  v_uid uuid := auth.uid();
  v_n integer;
begin
  if v_uid is null then return 0; end if;

  update messages m
     set delivered_at = now()
    from conversations c
   where c.id = m.conversation_id
     and (c.requester_id = v_uid or c.provider_id = v_uid)
     and m.sender_id <> v_uid
     and m.delivered_at is null;
  get diagnostics v_n = row_count;
  return v_n;
end;
$$;


ALTER FUNCTION "public"."mark_all_my_messages_delivered"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."mark_messages_delivered"("p_conversation_id" "uuid") RETURNS integer
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
declare
  v_uid uuid := auth.uid();
  v_n integer;
begin
  if v_uid is null then return 0; end if;
  if not exists (
    select 1 from conversations c
    where c.id = p_conversation_id and (c.requester_id = v_uid or c.provider_id = v_uid)
  ) then
    return 0;
  end if;

  update messages
     set delivered_at = now()
   where conversation_id = p_conversation_id
     and sender_id <> v_uid
     and delivered_at is null;
  get diagnostics v_n = row_count;
  return v_n;
end;
$$;


ALTER FUNCTION "public"."mark_messages_delivered"("p_conversation_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."mark_messages_read"("p_conversation_id" "uuid") RETURNS integer
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
declare
  v_uid uuid := auth.uid();
  v_n integer;
begin
  if v_uid is null then return 0; end if;
  if not exists (
    select 1 from conversations c
    where c.id = p_conversation_id and (c.requester_id = v_uid or c.provider_id = v_uid)
  ) then
    return 0;
  end if;

  update messages
     set read_at = now(),
         delivered_at = coalesce(delivered_at, now())
   where conversation_id = p_conversation_id
     and sender_id <> v_uid
     and read_at is null;
  get diagnostics v_n = row_count;
  return v_n;
end;
$$;


ALTER FUNCTION "public"."mark_messages_read"("p_conversation_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."norm_ar"("p" "text") RETURNS "text"
    LANGUAGE "sql" IMMUTABLE PARALLEL SAFE
    SET "search_path" TO 'public'
    AS $$
  select btrim(regexp_replace(
    regexp_replace(
      translate(lower(coalesce(p, '')), 'أإآٱىةؤئ', 'اااايهوي'),
      '[\u064B-\u065F\u0670\u0640]', '', 'g'),
    '[^a-z0-9\u0621-\u064A]+', ' ', 'g'));
$$;


ALTER FUNCTION "public"."norm_ar"("p" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."norm_region"("p" "text") RETURNS "text"
    LANGUAGE "sql" IMMUTABLE PARALLEL SAFE
    SET "search_path" TO 'public'
    AS $$
  select btrim(regexp_replace(
    regexp_replace(translate(public.norm_ar(p), 'ذ', 'د'), '(^| )(مدينه|محافظه) ', '\1', 'g'),
    '(^| )ال', '\1', 'g'));
$$;


ALTER FUNCTION "public"."norm_region"("p" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."normalize_phone_text"("p_text" "text") RETURNS "text"
    LANGUAGE "plpgsql" IMMUTABLE
    SET "search_path" TO 'public'
    AS $$
declare
  v text := coalesce(p_text, '');
begin
  v := regexp_replace(v, U&'[\200B-\200F\202A-\202E\2060\FEFF\064B-\065F\0670\0640]', '', 'g');
  v := translate(v, '٠١٢٣٤٥٦٧٨٩۰۱۲۳۴۵۶۷۸۹', '01234567890123456789');
  v := regexp_replace(v, '\m(صفر|زيرو|zero)\M', '0', 'gi');
  v := regexp_replace(v, '\m(واحده|واحدة|واحد|أحد|احد|one)\M', '1', 'gi');
  v := regexp_replace(v, '\m(اثنين|اتنين|تنين|ثنين|two)\M', '2', 'gi');
  v := regexp_replace(v, '\m(ثلاثة|ثلاثه|تلاتة|تلاته|three)\M', '3', 'gi');
  v := regexp_replace(v, '\m(أربعة|اربعة|أربعه|اربعه|four)\M', '4', 'gi');
  v := regexp_replace(v, '\m(خمسة|خمسه|five)\M', '5', 'gi');
  v := regexp_replace(v, '\m(ستة|سته|six)\M', '6', 'gi');
  v := regexp_replace(v, '\m(سبعة|سبعه|seven)\M', '7', 'gi');
  v := regexp_replace(v, '\m(ثمانية|ثمانيه|تمانية|تمانه|تمانة|تمنية|تمنيه|eight)\M', '8', 'gi');
  v := regexp_replace(v, '\m(تسعة|تسعه|nine)\M', '9', 'gi');
  return v;
end;
$$;


ALTER FUNCTION "public"."normalize_phone_text"("p_text" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."normalize_syrian_phone"("p_phone" "text") RETURNS "text"
    LANGUAGE "plpgsql" IMMUTABLE
    AS $_$
declare
  d text;
begin
  if p_phone is null then
    return null;
  end if;
  d := translate(p_phone, '٠١٢٣٤٥٦٧٨٩۰۱۲۳۴۵۶۷۸۹', '01234567890123456789');
  d := regexp_replace(d, '[^0-9]', '', 'g');
  if d like '00963%' then
    d := substr(d, 6);
  elsif d like '963%' then
    d := substr(d, 4);
  elsif d like '0%' then
    d := substr(d, 2);
  end if;
  if d ~ '^9[0-9]{8}$' then
    return '+963' || d;
  end if;
  return null;
end;
$_$;


ALTER FUNCTION "public"."normalize_syrian_phone"("p_phone" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."notify_on_agreement_change"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
declare
  v_requester_name text;
  v_provider_name text;
begin
  select coalesce(nullif(display_name, ''), nullif(full_name, ''), 'الزبون') into v_requester_name from users where id = new.requester_id;
  select coalesce(nullif(display_name, ''), nullif(full_name, ''), 'مقدم الخدمة') into v_provider_name from users where id = new.provider_id;

  if tg_op = 'INSERT' then
    if new.state = 'pending' then
      perform public._notify(
        new.provider_id, 'agreement_confirmed', 'طلب اتفاق جديد',
        v_requester_name || ' أكّد الاتفاق معك. وافق أو ارفض قبل انتهاء المهلة.',
        jsonb_build_object('conversation_id', new.conversation_id, 'reference_id', new.id,
          'route', '/orders/conversation?conversation_id=' || new.conversation_id::text || '&name=' || v_requester_name));
    end if;
    return new;
  end if;

  if old.state = 'pending' and new.state <> 'pending' then
    if new.state = 'active' then
      perform public._notify(
        new.requester_id, 'agreement_approved', 'تم قبول الاتفاق!',
        v_provider_name || ' وافق على الاتفاق. الطلب صار نشطاً.',
        jsonb_build_object('conversation_id', new.conversation_id, 'reference_id', new.id,
          'route', '/orders/chat?provider_id=' || new.provider_id::text));
    elsif new.state = 'rejected' then
      perform public._notify(
        new.requester_id, 'agreement_rejected', 'تم رفض الاتفاق',
        v_provider_name || ' رفض الاتفاق. تقدر تكمل التفاوض مع مرشح آخر.',
        jsonb_build_object('conversation_id', new.conversation_id, 'reference_id', new.id,
          'route', '/orders/chat?provider_id=' || new.provider_id::text));
    elsif new.state = 'cancelled' then
      perform public._notify(
        new.provider_id, 'agreement_rejected', 'ألغى الزبون طلب الاتفاق',
        v_requester_name || ' ألغى طلب الاتفاق.',
        jsonb_build_object('conversation_id', new.conversation_id, 'reference_id', new.id,
          'route', '/orders/conversation?conversation_id=' || new.conversation_id::text || '&name=' || v_requester_name));
    elsif new.state = 'expired' then
      perform public._notify(
        new.requester_id, 'agreement_rejected', 'انتهت مهلة الموافقة',
        'تم إلغاء الاتفاق تلقائياً لأن ' || v_provider_name || ' لم يرد.',
        jsonb_build_object('conversation_id', new.conversation_id, 'reference_id', new.id,
          'route', '/orders/chat?provider_id=' || new.provider_id::text));
      perform public._notify(
        new.provider_id, 'agreement_rejected', 'انتهت مهلة الموافقة',
        'انتهت مهلة طلب الاتفاق من ' || v_requester_name || '.',
        jsonb_build_object('conversation_id', new.conversation_id, 'reference_id', new.id,
          'route', '/orders/conversation?conversation_id=' || new.conversation_id::text || '&name=' || v_requester_name));
    end if;
  end if;

  return new;
end;
$$;


ALTER FUNCTION "public"."notify_on_agreement_change"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."notify_on_new_message"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
declare
  v_conv public.conversations;
  v_recipient uuid;
  v_sender_name text;
  v_route text;
  v_existing uuid;
  v_count integer;
begin
  if new.message_type <> 'text' then
    return new;
  end if;

  select * into v_conv from conversations where id = new.conversation_id;
  if not found then return new; end if;

  v_recipient := case when new.sender_id = v_conv.requester_id then v_conv.provider_id else v_conv.requester_id end;
  select coalesce(nullif(display_name, ''), nullif(full_name, ''), 'مستخدم') into v_sender_name from users where id = new.sender_id;

  v_route := case
    when v_recipient = v_conv.provider_id
      then '/orders/conversation?conversation_id=' || v_conv.id::text || '&name=' || coalesce(v_sender_name, '')
    -- [تعديل] نضيف معرّف المحادثة: بين الحسابين نفسيهما قد توجد عدة محادثات، ومعرّف مقدم الخدمة وحده لا يحدد أيّها
    else '/orders/chat?provider_id=' || v_conv.provider_id::text || '&conversation_id=' || v_conv.id::text
  end;

  select id, coalesce((payload->>'count')::int, 1) into v_existing, v_count
    from notifications
   where user_id = v_recipient
     and type = 'new_message'
     and read_at is null
     and expires_at > now()
     and payload->>'conversation_id' = v_conv.id::text
   order by created_at desc limit 1;

  if v_existing is not null then
    update notifications
       set payload = payload || jsonb_build_object(
             'count', v_count + 1,
             'body', left(new.body, 80),
             'title', case when v_count + 1 > 1
                           then 'رسائل جديدة من ' || v_sender_name || ' (' || (v_count + 1)::text || ')'
                           else 'رسالة جديدة من ' || v_sender_name end),
           created_at = now()
     where id = v_existing;
  else
    perform public._notify(
      v_recipient, 'new_message', 'رسالة جديدة من ' || v_sender_name, left(new.body, 80),
      jsonb_build_object('conversation_id', v_conv.id, 'reference_id', v_conv.id, 'route', v_route, 'count', 1));
  end if;

  return new;
end;
$$;


ALTER FUNCTION "public"."notify_on_new_message"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."notify_on_request_completed"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
declare
  v_ag public.agreements;
  v_name text;
begin
  if new.state = 'completion_pending_rating' and old.state is distinct from new.state then
    select * into v_ag from agreements
     where request_id = new.id and state = 'active' order by created_at desc limit 1;
    if found then
      select coalesce(nullif(display_name, ''), nullif(full_name, ''), 'الزبون') into v_name from users where id = v_ag.requester_id;
      perform public._notify(
        v_ag.provider_id, 'order_completed', 'تم إنهاء الخدمة',
        v_name || ' أنهى الخدمة. بتقدر تقيّمه.',
        jsonb_build_object('conversation_id', v_ag.conversation_id, 'reference_id', new.id,
          'route', '/orders/conversation?conversation_id=' || v_ag.conversation_id::text || '&name=' || v_name));
    end if;
  end if;
  return new;
end;
$$;


ALTER FUNCTION "public"."notify_on_request_completed"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."open_conversation"("p_request_id" "uuid", "p_provider_id" "uuid") RETURNS "uuid"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
declare
  v_uid uuid := auth.uid();
  v_conv uuid;
begin
  if v_uid is null then
    raise exception 'NOT_AUTHENTICATED' using errcode = '28000';
  end if;

  if not exists (select 1 from service_requests where id = p_request_id and requester_id = v_uid) then
    raise exception 'REQUEST_NOT_FOUND' using errcode = 'P0002';
  end if;

  if p_provider_id = v_uid then
    raise exception 'CANNOT_CHAT_WITH_SELF' using errcode = 'P0001';
  end if;

  if not exists (select 1 from candidates where request_id = p_request_id and provider_id = p_provider_id)
     and not exists (select 1 from conversations where requester_id = v_uid and provider_id = p_provider_id) then
    raise exception 'NOT_A_CANDIDATE' using errcode = 'P0001';
  end if;

  if exists (
    select 1 from blocks
    where (blocker_id = v_uid and blocked_id = p_provider_id)
       or (blocker_id = p_provider_id and blocked_id = v_uid)
  ) then
    raise exception 'BLOCKED' using errcode = 'P0001';
  end if;

  select id into v_conv from conversations
   where request_id = p_request_id and provider_id = p_provider_id;

  if v_conv is not null then
    return v_conv;
  end if;

  insert into conversations (request_id, requester_id, provider_id)
  values (p_request_id, v_uid, p_provider_id)
  returning id into v_conv;

  return v_conv;
end;
$$;


ALTER FUNCTION "public"."open_conversation"("p_request_id" "uuid", "p_provider_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."prevent_user_self_changing_privileged_fields"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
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
$$;


ALTER FUNCTION "public"."prevent_user_self_changing_privileged_fields"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."protect_user_topup_code"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
begin
  if tg_op = 'INSERT' then
    if auth.uid() is not null and new.topup_code is not null then
      raise exception 'TOPUP_CODE_MANAGED_BY_SYSTEM';
    end if;
    if new.topup_code is null then
      new.topup_code := 'SHB-' || upper(substr(md5(gen_random_uuid()::text), 1, 10));
    end if;
  elsif new.topup_code is distinct from old.topup_code then
    if auth.uid() is not null then
      raise exception 'TOPUP_CODE_CANNOT_BE_CHANGED';
    end if;
    if new.topup_code is null then
      raise exception 'TOPUP_CODE_REQUIRED';
    end if;
  end if;
  return new;
end;
$$;


ALTER FUNCTION "public"."protect_user_topup_code"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."provider_finish_service"("p_request_id" "uuid") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
declare
  v_uid uuid := auth.uid();
  v_req public.service_requests;
  v_ag public.agreements;
  v_hours integer;
begin
  if v_uid is null then
    raise exception 'NOT_AUTHENTICATED' using errcode = '28000';
  end if;

  select * into v_req from public.service_requests where id = p_request_id for update;
  if not found then
    raise exception 'REQUEST_NOT_FOUND' using errcode = 'P0002';
  end if;

  select * into v_ag from public.agreements a
   where a.request_id = p_request_id and a.state = 'active' and a.provider_id = v_uid
   order by a.created_at desc limit 1;
  if not found then
    raise exception 'FORBIDDEN' using errcode = '42501';
  end if;

  if v_req.provider_finished_at is not null then
    return; -- idempotent
  end if;
  if v_req.state <> 'active' then
    raise exception 'INVALID_STATE' using errcode = 'P0001';
  end if;

  update public.service_requests set provider_finished_at = now() where id = p_request_id;

  v_hours := coalesce((select (value)::text::integer from public.app_settings
                        where key = 'auto_complete_after_provider_finish_hours'), 48);

  perform public._post_system_message(
    v_ag.conversation_id, v_uid,
    'أنهى مقدم الخدمة الخدمة. بانتظار تأكيدك، وإن لم تردّ يُعتمد الطلب تلقائياً بعد ' || v_hours::text || ' ساعة.');

  perform public._notify(
    v_ag.requester_id, 'provider_finished', 'مقدم الخدمة أنهى الخدمة',
    'أكّد تنفيذ الخدمة وقيّم مقدم الخدمة. إن لم تردّ يُعتمد الطلب تلقائياً بعد ' || v_hours::text || ' ساعة.',
    jsonb_build_object(
      'conversation_id', v_ag.conversation_id,
      'reference_id', p_request_id,
      'route', '/orders/chat?provider_id=' || v_ag.provider_id::text));
end;
$$;


ALTER FUNCTION "public"."provider_finish_service"("p_request_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."push_on_notification"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
declare
  v_url text;
  v_secret text;
begin
  if tg_op = 'UPDATE' then
    if new.read_at is not null
       or coalesce(new.payload->>'count', '') = coalesce(old.payload->>'count', '') then
      return new;
    end if;
  end if;

  if not exists (select 1 from push_tokens where user_id = new.user_id) then
    return new;
  end if;

  begin
    select decrypted_secret into v_url from vault.decrypted_secrets where name = 'push_function_url' limit 1;
    select decrypted_secret into v_secret from vault.decrypted_secrets where name = 'push_webhook_secret' limit 1;
    if v_url is not null and v_secret is not null then
      perform net.http_post(
        url := v_url,
        body := jsonb_build_object('notification_id', new.id),
        headers := jsonb_build_object('Content-Type', 'application/json', 'x-push-secret', v_secret)
      );
    end if;
  exception when others then
    raise warning 'push_on_notification failed: %', sqlerrm;
  end;

  return new;
end;
$$;


ALTER FUNCTION "public"."push_on_notification"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."ratings_refresh_user_rating"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
begin
  if tg_op in ('INSERT', 'UPDATE') then
    perform public._recompute_user_rating(new.to_user_id);
  end if;
  if tg_op = 'DELETE' or (tg_op = 'UPDATE' and old.to_user_id is distinct from new.to_user_id) then
    perform public._recompute_user_rating(old.to_user_id);
  end if;
  return null;
end;
$$;


ALTER FUNCTION "public"."ratings_refresh_user_rating"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."refund_ai_daily_rate_limit"("p_user_id" "uuid", "p_bucket" "text") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'private'
    AS $$
DECLARE
  v_day_window timestamptz := date_trunc('day', clock_timestamp() AT TIME ZONE 'UTC') AT TIME ZONE 'UTC';
BEGIN
  IF p_user_id IS NULL OR p_bucket IS NULL THEN
    RAISE EXCEPTION 'Invalid rate limit refund arguments';
  END IF;

  UPDATE private.ai_rate_limits
  SET day_count = GREATEST(day_count - 1, 0)
  WHERE user_id = p_user_id
    AND bucket = p_bucket
    AND day_window_start = v_day_window;
END;
$$;


ALTER FUNCTION "public"."refund_ai_daily_rate_limit"("p_user_id" "uuid", "p_bucket" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."region_matches"("a" "text", "b" "text") RETURNS boolean
    LANGUAGE "sql" IMMUTABLE PARALLEL SAFE
    SET "search_path" TO 'public'
    AS $$
  select case
    when public.norm_region(a) = '' or public.norm_region(b) = '' then false
    else public.norm_region(a) = public.norm_region(b)
      or (length(public.norm_region(a)) >= 4 and position(public.norm_region(a) in public.norm_region(b)) > 0)
      or (length(public.norm_region(b)) >= 4 and position(public.norm_region(b) in public.norm_region(a)) > 0)
  end;
$$;


ALTER FUNCTION "public"."region_matches"("a" "text", "b" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."register_push_token"("p_token" "text", "p_platform" "text" DEFAULT NULL::"text") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
begin
  if auth.uid() is null then
    raise exception 'NOT_AUTHENTICATED' using errcode = '28000';
  end if;
  if p_token is null or length(trim(p_token)) < 10 then
    raise exception 'INVALID_TOKEN' using errcode = 'P0001';
  end if;

  insert into push_tokens (user_id, token, platform)
  values (auth.uid(), trim(p_token), p_platform)
  on conflict (token) do update
    set user_id = excluded.user_id, platform = excluded.platform, updated_at = now();
end;
$$;


ALTER FUNCTION "public"."register_push_token"("p_token" "text", "p_platform" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."reject_agreement"("p_agreement_id" "uuid", "p_provider_id" "uuid", "p_reason" "text" DEFAULT NULL::"text") RETURNS "public"."agreements"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
declare
  v_agreement agreements;
begin
  select * into v_agreement from agreements where id = p_agreement_id for update;

  if not found then
    raise exception 'AGREEMENT_NOT_FOUND';
  end if;

  if v_agreement.provider_id <> p_provider_id then
    raise exception 'FORBIDDEN';
  end if;

  if v_agreement.state <> 'pending' then
    return v_agreement;
  end if;

  update agreements
    set state = 'rejected', responded_at = now(), rejection_reason = p_reason
    where id = p_agreement_id
    returning * into v_agreement;

  update service_requests set state = 'negotiating' where id = v_agreement.request_id;

  update conversations
    set state = 'negotiating', locked_reason = null
    where request_id = v_agreement.request_id
      and state in ('locked_temp','agreement_pending');

  return v_agreement;
end;
$$;


ALTER FUNCTION "public"."reject_agreement"("p_agreement_id" "uuid", "p_provider_id" "uuid", "p_reason" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."reject_agreement_without_price"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    SET "search_path" TO 'public'
    AS $$
begin
  if new.price is null then
    raise exception 'AGREED_PRICE_REQUIRED'
      using errcode = '23514',
            detail = 'A confirmed service price is required before creating an agreement.';
  end if;
  return new;
end;
$$;


ALTER FUNCTION "public"."reject_agreement_without_price"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."reject_phone_numbers_in_chat_message"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    SET "search_path" TO 'public'
    AS $$
begin
  if coalesce(new.message_type, 'text') <> 'text' then
    if current_user in ('postgres', 'service_role', 'supabase_admin') then
      return new;
    end if;
    raise exception 'INVALID_MESSAGE_TYPE'
      using errcode = '23514',
            detail = 'Clients may only send text chat messages.';
  end if;

  if public.contains_phone_number(new.body) then
    raise exception 'PHONE_NUMBER_NOT_ALLOWED'
      using errcode = '23514',
            detail = 'Phone numbers are not allowed in chat messages.';
  end if;

  return new;
end;
$$;


ALTER FUNCTION "public"."reject_phone_numbers_in_chat_message"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."reject_phone_numbers_in_text_columns"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    SET "search_path" TO 'public'
    AS $$
declare
  col text;
  v_new text;
  v_old text;
begin
  foreach col in array tg_argv loop
    v_new := to_jsonb(new) #>> string_to_array(col, '.');
    v_old := case when tg_op = 'UPDATE' then to_jsonb(old) #>> string_to_array(col, '.') else null end;
    if v_new is not null and v_new is distinct from v_old and public.contains_phone_number(v_new) then
      raise exception 'PHONE_NUMBER_NOT_ALLOWED' using errcode = '23514', detail = 'Phone numbers are not allowed in ' || col;
    end if;
  end loop;
  return new;
end;
$$;


ALTER FUNCTION "public"."reject_phone_numbers_in_text_columns"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."reject_suspended_user_writes"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    SET "search_path" TO 'public'
    AS $$
BEGIN
  IF auth.uid() IS NOT NULL AND NOT public.current_user_is_active() THEN
    RAISE EXCEPTION 'ACCOUNT_SUSPENDED' USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END;
$$;


ALTER FUNCTION "public"."reject_suspended_user_writes"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."remove_push_tokens"("p_tokens" "text"[]) RETURNS integer
    LANGUAGE "sql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
  with deleted as (delete from push_tokens where token = any(p_tokens) returning 1)
  select count(*)::int from deleted;
$$;


ALTER FUNCTION "public"."remove_push_tokens"("p_tokens" "text"[]) OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."reports" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "reporter_id" "uuid" NOT NULL,
    "target_user_id" "uuid",
    "request_id" "uuid",
    "reason" "text" NOT NULL,
    "details" "text",
    "status" "public"."report_status" DEFAULT 'open'::"public"."report_status" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "resolution" "text",
    "resolved_by" "uuid",
    "resolved_at" timestamp with time zone,
    "resolution_note" "text"
);


ALTER TABLE "public"."reports" OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."report_non_execution"("p_request_id" "uuid", "p_reason" "text") RETURNS "public"."reports"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
declare
  v_uid uuid := auth.uid();
  v_req public.service_requests;
  v_ag public.agreements;
  v_other uuid;
  v_report public.reports;
  v_reporter_name text;
begin
  if v_uid is null then
    raise exception 'NOT_AUTHENTICATED' using errcode = '28000';
  end if;
  if p_reason is null or length(trim(p_reason)) = 0 then
    raise exception 'REASON_REQUIRED' using errcode = 'P0001';
  end if;

  select * into v_req from service_requests where id = p_request_id for update;
  if not found then
    raise exception 'REQUEST_NOT_FOUND' using errcode = 'P0002';
  end if;

  select * into v_ag from agreements
   where request_id = p_request_id and state in ('active', 'cancelled')
   order by created_at desc limit 1;
  if not found then
    raise exception 'NO_ACTIVE_AGREEMENT' using errcode = 'P0001';
  end if;

  if v_uid = v_ag.requester_id then
    v_other := v_ag.provider_id;
  elsif v_uid = v_ag.provider_id then
    v_other := v_ag.requester_id;
  else
    raise exception 'FORBIDDEN' using errcode = '42501';
  end if;

  select * into v_report from reports
   where request_id = p_request_id and reporter_id = v_uid and reason = 'non_execution'
   limit 1;
  if found then
    return v_report;
  end if;

  if v_req.state <> 'active' then
    raise exception 'INVALID_STATE' using errcode = 'P0001';
  end if;

  insert into reports (reporter_id, target_user_id, request_id, reason, details)
  values (v_uid, v_other, p_request_id, 'non_execution', trim(p_reason))
  returning * into v_report;

  update service_requests set state = 'cancelled', cancelled_at = now() where id = p_request_id;
  update agreements set state = 'cancelled', responded_at = coalesce(responded_at, now())
   where id = v_ag.id and state = 'active';
  update conversations set state = 'read_only'
   where request_id = p_request_id and state in ('active', 'negotiating', 'agreement_pending', 'locked_temp');

  select coalesce(nullif(display_name, ''), nullif(full_name, ''), 'مستخدم') into v_reporter_name from users where id = v_uid;

  perform public._post_system_message(
    v_ag.conversation_id, v_uid,
    'تم تسجيل بلاغ عدم تنفيذ الخدمة. أُغلق الطلب وسيراجع الفريق البلاغ.');

  perform public._notify(
    v_other, 'order_cancelled', 'بلاغ عدم تنفيذ الخدمة',
    v_reporter_name || ' سجّل بلاغ عدم تنفيذ للخدمة. تم إغلاق الطلب وسيراجعه الفريق.',
    jsonb_build_object('conversation_id', v_ag.conversation_id, 'reference_id', p_request_id));

  return v_report;
end;
$$;


ALTER FUNCTION "public"."report_non_execution"("p_request_id" "uuid", "p_reason" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."report_problem"("p_request_id" "uuid", "p_details" "text") RETURNS "uuid"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
declare
  v_uid uuid := auth.uid();
  v_req public.service_requests;
  v_ag public.agreements;
  v_target uuid;
  v_window integer;
  v_id uuid;
begin
  if v_uid is null then
    raise exception 'NOT_AUTHENTICATED' using errcode = '28000';
  end if;
  if length(btrim(coalesce(p_details, ''))) < 3 then
    raise exception 'DETAILS_REQUIRED' using errcode = 'P0001';
  end if;

  select * into v_req from public.service_requests where id = p_request_id;
  if not found then
    raise exception 'REQUEST_NOT_FOUND' using errcode = 'P0002';
  end if;

  select * into v_ag from public.agreements a
   where a.request_id = p_request_id and a.state = 'active'
     and (a.requester_id = v_uid or a.provider_id = v_uid)
   order by a.created_at desc limit 1;
  if not found then
    raise exception 'FORBIDDEN' using errcode = '42501';
  end if;

  if v_req.state not in ('active', 'completion_pending_rating', 'completed') then
    raise exception 'INVALID_STATE' using errcode = 'P0001';
  end if;

  v_window := coalesce((select (value)::text::integer from public.app_settings
                         where key = 'problem_report_window_hours'), 48);
  if v_req.state <> 'active' and v_req.completed_at is not null
     and v_req.completed_at < now() - make_interval(hours => v_window) then
    raise exception 'REPORT_WINDOW_CLOSED' using errcode = 'P0001';
  end if;

  if exists (select 1 from public.reports r where r.request_id = p_request_id and r.reporter_id = v_uid) then
    raise exception 'ALREADY_REPORTED' using errcode = 'P0001';
  end if;

  v_target := case when v_ag.requester_id = v_uid then v_ag.provider_id else v_ag.requester_id end;

  insert into public.reports (reporter_id, target_user_id, request_id, reason, details)
  values (v_uid, v_target, p_request_id, 'problem', btrim(p_details))
  returning id into v_id;

  return v_id;
end;
$$;


ALTER FUNCTION "public"."report_problem"("p_request_id" "uuid", "p_details" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."request_agreement"("p_conversation_id" "uuid", "p_price" numeric DEFAULT NULL::numeric) RETURNS "public"."agreements"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
declare
  v_uid uuid := auth.uid();
  v_conv public.conversations;
  v_agreement public.agreements;
  v_min numeric;
  v_max numeric;
  v_default numeric;
  v_commission numeric;
begin
  if v_uid is null then
    raise exception 'NOT_AUTHENTICATED' using errcode = '28000';
  end if;

  select * into v_conv from conversations
   where id = p_conversation_id and requester_id = v_uid
   for update;
  if not found then
    raise exception 'CONVERSATION_NOT_FOUND' using errcode = 'P0002';
  end if;

  if v_conv.state <> 'negotiating' then
    raise exception 'INVALID_STATE' using errcode = 'P0001';
  end if;

  if public.is_blocked_between(v_conv.requester_id, v_conv.provider_id) then
    raise exception 'BLOCKED' using errcode = 'P0001';
  end if;

  if p_price is not null and p_price <= 0 then
    raise exception 'INVALID_PRICE' using errcode = 'P0001';
  end if;

  if exists (
    select 1 from agreements
     where request_id = v_conv.request_id and state in ('pending', 'active')
  ) then
    raise exception 'ALREADY_AGREED' using errcode = 'P0001';
  end if;

  select coalesce((select (value)::text::numeric from app_settings where key = 'commission_min'), 50),
         coalesce((select (value)::text::numeric from app_settings where key = 'commission_max'), 1000),
         coalesce((select (value)::text::numeric from app_settings where key = 'commission_default'), 100)
    into v_min, v_max, v_default;

  if p_price is null then
    v_commission := v_default;
  else
    v_commission := least(v_max, greatest(v_min, round(p_price * coalesce((select (value)::text::numeric from app_settings where key = 'commission_percent'), 5) / 100)));
  end if;

  v_agreement := public.create_agreement(
    v_conv.request_id, v_conv.id, v_uid, v_conv.provider_id,
    p_price,
    case when p_price is null then 'default' else 'user_confirmed' end,
    v_commission
  );

  perform public._post_system_message(
    v_conv.id, v_uid,
    'أرسل الزبون طلب تأكيد الاتفاق. قيمة الخدمة: ' ||
    coalesce(v_agreement.price::text || ' ل.س', 'غير محددة') ||
    '. بانتظار موافقة مقدم الخدمة.'
  );

  return v_agreement;
end;
$$;


ALTER FUNCTION "public"."request_agreement"("p_conversation_id" "uuid", "p_price" numeric) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."request_counterparty_verification"("p_conversation_id" "uuid") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
declare
  v_uid uuid := auth.uid();
  v_conv public.conversations;
  v_other uuid;
  v_name text;
  v_body constant text := 'طُلب من الطرف الآخر توثيق حسابه لزيادة الأمان.';
begin
  if v_uid is null then
    raise exception 'NOT_AUTHENTICATED' using errcode = '28000';
  end if;
  if not public.current_user_is_active() then
    raise exception 'ACCOUNT_SUSPENDED' using errcode = 'P0001';
  end if;

  select * into v_conv from public.conversations c
   where c.id = p_conversation_id
     and (c.requester_id = v_uid or c.provider_id = v_uid);
  if not found then
    raise exception 'FORBIDDEN' using errcode = 'P0001';
  end if;
  if v_conv.state::text in ('locked_temp', 'read_only')
     or (v_conv.writable_until is not null and v_conv.writable_until <= now()) then
    raise exception 'CONVERSATION_CLOSED' using errcode = 'P0001';
  end if;

  v_other := case when v_conv.requester_id = v_uid then v_conv.provider_id else v_conv.requester_id end;

  if public.is_blocked_between(v_uid, v_other) then
    raise exception 'BLOCKED' using errcode = 'P0001';
  end if;
  if exists (select 1 from public.users u where u.id = v_other and u.verification_status = 'approved') then
    raise exception 'ALREADY_VERIFIED' using errcode = 'P0001';
  end if;
  if exists (
    select 1 from public.messages m
     where m.conversation_id = p_conversation_id
       and m.message_type = 'system'
       and m.sender_id = v_uid
       and m.body = v_body
  ) then
    raise exception 'ALREADY_REQUESTED' using errcode = 'P0001';
  end if;

  select coalesce(nullif(coalesce(nullif(u.display_name, ''), u.full_name), ''), 'مستخدم') into v_name from public.users u where u.id = v_uid;

  perform public._post_system_message(p_conversation_id, v_uid, v_body);

  perform public._notify(
    v_other,
    'new_message',
    'طلب توثيق حساب',
    'طلب منك ' || v_name || ' توثيق حسابك. اضغط للبدء.',
    jsonb_build_object('route', '/orders/verify-account', 'reference_id', p_conversation_id)
  );

  return jsonb_build_object('ok', true);
end;
$$;


ALTER FUNCTION "public"."request_counterparty_verification"("p_conversation_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."request_test_topup"("p_amount" numeric) RETURNS numeric
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
declare
  v_uid uuid := auth.uid();
  v_new numeric;
begin
  if v_uid is null then
    raise exception 'NOT_AUTHENTICATED' using errcode = '28000';
  end if;

  if coalesce((select (value)::text::boolean from app_settings where key = 'test_topup_enabled'), false) is not true then
    raise exception 'TOPUP_NOT_AVAILABLE' using errcode = 'P0001';
  end if;

  if p_amount is null or p_amount <= 0 or p_amount > 100000 then
    raise exception 'INVALID_AMOUNT' using errcode = 'P0001';
  end if;

  v_new := public._credit_wallet(v_uid, p_amount, 'topup_credit', 'test_topup', null,
                                 'test_topup:' || gen_random_uuid()::text);
  return v_new;
end;
$$;


ALTER FUNCTION "public"."request_test_topup"("p_amount" numeric) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."respond_agreement"("p_agreement_id" "uuid", "p_approve" boolean, "p_reason" "text" DEFAULT NULL::"text", "p_share_phone" boolean DEFAULT false) RETURNS "public"."agreements"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
declare
  v_uid uuid := auth.uid();
  v_before public.agreements;
  v_after public.agreements;
begin
  if v_uid is null then
    raise exception 'NOT_AUTHENTICATED' using errcode = '28000';
  end if;

  select * into v_before from agreements where id = p_agreement_id;
  if not found then
    raise exception 'AGREEMENT_NOT_FOUND' using errcode = 'P0002';
  end if;
  if v_before.provider_id <> v_uid then
    raise exception 'FORBIDDEN' using errcode = '42501';
  end if;

  if p_approve and v_before.state = 'pending'
     and public.is_blocked_between(v_before.requester_id, v_before.provider_id) then
    raise exception 'AGREEMENT_UNAVAILABLE' using errcode = 'P0001';
  end if;

  if p_approve then
    v_after := public.approve_agreement(p_agreement_id, v_uid);
  else
    v_after := public.reject_agreement(p_agreement_id, v_uid, p_reason);
  end if;

  if v_before.state = 'pending' then
    if v_after.state = 'active' then
      if p_share_phone then
        update agreements set phone_shared = true where id = p_agreement_id returning * into v_after;
      end if;
      perform public._post_system_message(
        v_after.conversation_id, v_uid, 'وافق مقدم الخدمة على الاتفاق. بدأت الخدمة.'
      );
    elsif v_after.state = 'rejected' then
      perform public._post_system_message(
        v_after.conversation_id, v_uid, 'رفض مقدم الخدمة الاتفاق. تقدر تكمل التفاوض.'
      );
    elsif v_after.state = 'expired' then
      perform public._post_system_message(
        v_after.conversation_id, v_uid, 'انتهت مهلة الموافقة على الاتفاق.'
      );
    end if;
  end if;

  return v_after;
end;
$$;


ALTER FUNCTION "public"."respond_agreement"("p_agreement_id" "uuid", "p_approve" boolean, "p_reason" "text", "p_share_phone" boolean) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."rls_auto_enable"() RETURNS "event_trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog'
    AS $$
DECLARE
  cmd record;
BEGIN
  FOR cmd IN
    SELECT *
    FROM pg_event_trigger_ddl_commands()
    WHERE command_tag IN ('CREATE TABLE', 'CREATE TABLE AS', 'SELECT INTO')
      AND object_type IN ('table', 'partitioned table')
  LOOP
    IF cmd.schema_name IS NOT NULL
       AND cmd.schema_name IN ('public')
       AND cmd.schema_name NOT IN ('pg_catalog', 'information_schema')
       AND cmd.schema_name NOT LIKE 'pg_toast%'
       AND cmd.schema_name NOT LIKE 'pg_temp%' THEN
      BEGIN
        EXECUTE format(
          'alter table if exists %s enable row level security',
          cmd.object_identity
        );
        RAISE LOG 'rls_auto_enable: enabled RLS on %', cmd.object_identity;
      EXCEPTION
        WHEN OTHERS THEN
          RAISE LOG 'rls_auto_enable: failed to enable RLS on %', cmd.object_identity;
      END;
    ELSE
      RAISE LOG 'rls_auto_enable: skip % (either system schema or not in enforced list: %.)',
        cmd.object_identity, cmd.schema_name;
    END IF;
  END LOOP;
END;
$$;


ALTER FUNCTION "public"."rls_auto_enable"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."set_my_display_name"("p_display_name" "text") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
declare
  v_user_id uuid := auth.uid();
  v_name text;
  v_normalized text;
  v_digits text;
begin
  if v_user_id is null or not public.current_user_is_active() then
    raise exception 'FORBIDDEN' using errcode = '42501';
  end if;

  v_name := nullif(regexp_replace(btrim(coalesce(p_display_name, '')), '\s+', ' ', 'g'), '');
  if v_name is not null then
    if char_length(v_name) < 2 or char_length(v_name) > 40 then
      raise exception 'DISPLAY_NAME_LENGTH' using errcode = '22023';
    end if;
    if v_name ~ '[[:cntrl:]]' or v_name ~* 'https?://' then
      raise exception 'DISPLAY_NAME_INVALID' using errcode = '22023';
    end if;
    v_digits := regexp_replace(translate(v_name, '٠١٢٣٤٥٦٧٨٩۰۱۲۳۴۵۶۷۸۹', '01234567890123456789'), '[^0-9]', '', 'g');
    if char_length(v_digits) >= 7 then
      raise exception 'DISPLAY_NAME_PHONE_NOT_ALLOWED' using errcode = '22023';
    end if;
  end if;

  v_normalized := case when v_name is null then null else lower(v_name) end;
  begin
    update public.users
       set display_name = v_name,
           display_name_normalized = v_normalized,
           display_name_changed_at = now(),
           display_name_prompted_at = coalesce(display_name_prompted_at, now())
     where id = v_user_id;
  exception when unique_violation then
    raise exception 'DISPLAY_NAME_TAKEN' using errcode = '23505';
  end;

  return jsonb_build_object(
    'display_name', v_name,
    'display_name_prompted_at', (select u.display_name_prompted_at from public.users u where u.id = v_user_id)
  );
end;
$$;


ALTER FUNCTION "public"."set_my_display_name"("p_display_name" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."set_my_phone"("p_phone" "text") RETURNS "text"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
declare
  v_uid uuid := auth.uid();
  v_phone text;
begin
  if v_uid is null then
    raise exception 'NOT_AUTHENTICATED' using errcode = '28000';
  end if;
  if public.normalize_syrian_phone(p_phone) is null then
    raise exception 'INVALID_PHONE' using errcode = 'P0001';
  end if;
  update public.users set phone = p_phone where id = v_uid returning phone into v_phone;
  if not found then
    raise exception 'USER_NOT_FOUND' using errcode = 'P0002';
  end if;
  return v_phone;
end;
$$;


ALTER FUNCTION "public"."set_my_phone"("p_phone" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."set_updated_at"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    SET "search_path" TO 'public'
    AS $$
begin
  new.updated_at = now();
  return new;
end;
$$;


ALTER FUNCTION "public"."set_updated_at"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."share_my_phone"("p_conversation_id" "uuid") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
declare
  v_uid uuid := auth.uid();
  v_ag public.agreements;
  v_phone text;
  v_name text;
  v_inserted int;
  v_conv_state text;
  v_conv_open boolean;
begin
  if v_uid is null then
    raise exception 'NOT_AUTHENTICATED' using errcode = '28000';
  end if;

  select * into v_ag
    from public.agreements a
   where a.conversation_id = p_conversation_id
     and a.state in ('pending', 'active')
     and (a.requester_id = v_uid or a.provider_id = v_uid)
   order by a.created_at desc
   limit 1;
  if not found then
    raise exception 'NO_ACTIVE_AGREEMENT' using errcode = 'P0001';
  end if;

  select c.state::text, (c.writable_until is null or c.writable_until > now())
    into v_conv_state, v_conv_open
    from public.conversations c where c.id = p_conversation_id;
  if v_ag.state = 'active' and (coalesce(v_conv_state, '') <> 'active' or not coalesce(v_conv_open, false)) then
    raise exception 'CONVERSATION_CLOSED' using errcode = 'P0001';
  end if;

  select u.phone, nullif(coalesce(nullif(u.display_name, ''), u.full_name), '') into v_phone, v_name from public.users u where u.id = v_uid;
  if coalesce(v_phone, '') = '' then
    raise exception 'PHONE_REQUIRED' using errcode = 'P0001';
  end if;

  insert into public.phone_shares (agreement_id, from_user_id)
  values (v_ag.id, v_uid)
  on conflict do nothing;
  get diagnostics v_inserted = row_count;

  if v_inserted > 0 and v_ag.state = 'active' then
    perform public._post_system_message(
      p_conversation_id, v_uid,
      'شارك ' || coalesce(v_name, 'الطرف الآخر') || ' رقم هاتفه معك.'
    );
  end if;
end;
$$;


ALTER FUNCTION "public"."share_my_phone"("p_conversation_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."skip_my_display_name_prompt"() RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
declare
  v_user_id uuid := auth.uid();
  v_prompted_at timestamptz;
begin
  if v_user_id is null or not public.current_user_is_active() then
    raise exception 'FORBIDDEN' using errcode = '42501';
  end if;

  update public.users
     set display_name_prompted_at = coalesce(display_name_prompted_at, now())
   where id = v_user_id
  returning display_name_prompted_at into v_prompted_at;

  return jsonb_build_object('display_name_prompted_at', v_prompted_at);
end;
$$;


ALTER FUNCTION "public"."skip_my_display_name_prompt"() OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."ratings" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "request_id" "uuid" NOT NULL,
    "from_user_id" "uuid" NOT NULL,
    "to_user_id" "uuid" NOT NULL,
    "score" smallint NOT NULL,
    "comment" "text",
    "tags" "text"[],
    "auto_completed" boolean DEFAULT false NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "ratings_score_check" CHECK ((("score" >= 1) AND ("score" <= 5)))
);


ALTER TABLE "public"."ratings" OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."submit_rating"("p_request_id" "uuid", "p_score" integer, "p_comment" "text" DEFAULT NULL::"text", "p_tags" "text"[] DEFAULT NULL::"text"[]) RETURNS "public"."ratings"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  v_uid uuid := auth.uid();
  v_req public.service_requests;
  v_ag public.agreements;
  v_to uuid;
  v_rating public.ratings;
  v_non_execution boolean;
  v_allowed boolean := false;
  v_state_now text;
begin
  if v_uid is null then
    raise exception 'NOT_AUTHENTICATED' using errcode = '28000';
  end if;
  if p_score is null or p_score < 1 or p_score > 5 then
    raise exception 'INVALID_SCORE' using errcode = 'P0001';
  end if;

  select * into v_req from public.service_requests where id = p_request_id for update;
  if not found then
    raise exception 'REQUEST_NOT_FOUND' using errcode = 'P0002';
  end if;

  select exists (
    select 1 from public.reports
    where request_id = p_request_id and reason = 'non_execution'
  ) into v_non_execution;

  select * into v_ag
    from public.agreements
   where request_id = p_request_id
     and (
       state = 'active'
       or (state = 'cancelled' and v_non_execution)
     )
   order by created_at desc
   limit 1;

  if not found then
    raise exception 'NO_ACTIVE_AGREEMENT' using errcode = 'P0001';
  end if;

  if v_uid = v_ag.requester_id then
    v_to := v_ag.provider_id;
  elsif v_uid = v_ag.provider_id then
    v_to := v_ag.requester_id;
  else
    raise exception 'FORBIDDEN' using errcode = '42501';
  end if;

  if v_req.state in ('completion_pending_rating', 'completed') then
    v_allowed := true;
  elsif v_req.state = 'cancelled' and v_non_execution then
    v_allowed := true;
  elsif v_req.state = 'active' then
    if v_uid = v_ag.provider_id and v_req.provider_finished_at is not null then
      v_allowed := true;
    elsif exists (select 1 from public.reports r where r.request_id = p_request_id and r.reporter_id = v_uid) then
      v_allowed := true;
    end if;
  end if;
  if not v_allowed then
    raise exception 'INVALID_STATE' using errcode = 'P0001';
  end if;

  if exists (
    select 1 from public.ratings
    where request_id = p_request_id and from_user_id = v_uid
  ) then
    raise exception 'ALREADY_RATED' using errcode = 'P0001';
  end if;

  insert into public.ratings (request_id, from_user_id, to_user_id, score, comment, tags)
  values (p_request_id, v_uid, v_to, p_score, nullif(trim(p_comment), ''), p_tags)
  returning * into v_rating;

  -- The customer's rating closes the request (only completed work increments the provider's count).
  if v_uid = v_ag.requester_id and v_req.state = 'completion_pending_rating' then
    update public.service_requests set state = 'completed' where id = p_request_id;
    update public.provider_profiles
       set completed_services_count = completed_services_count + 1
     where user_id = v_to;
  end if;

  -- Both rated and the order is completed: close the loop in the chat.
  select sr.state::text into v_state_now from public.service_requests sr where sr.id = p_request_id;
  if v_state_now = 'completed'
     and (select count(distinct r.from_user_id) from public.ratings r where r.request_id = p_request_id) >= 2 then
    perform public._post_system_message(
      v_ag.conversation_id, v_uid,
      case when v_non_execution then 'تم التقييم من الطرفين.' else 'تم تقييم الطرفين. اكتملت الخدمة.' end
    );
  end if;

  return v_rating;
end;
$$;


ALTER FUNCTION "public"."submit_rating"("p_request_id" "uuid", "p_score" integer, "p_comment" "text", "p_tags" "text"[]) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."touch_conversation_on_message"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
begin
  update public.conversations set updated_at = now() where id = new.conversation_id;
  return new;
end;
$$;


ALTER FUNCTION "public"."touch_conversation_on_message"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."unarchive_conversation_recipient_after_message"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public'
    AS $$
declare
  v_recipient_id uuid;
begin
  select case
    when new.sender_id = c.requester_id then c.provider_id
    when new.sender_id = c.provider_id then c.requester_id
    else null
  end
  into v_recipient_id
  from public.conversations c
  where c.id = new.conversation_id;

  if v_recipient_id is not null then
    delete from public.conversation_user_archives a
    where a.conversation_id = new.conversation_id
      and a.user_id = v_recipient_id;
  end if;

  return new;
end;
$$;


ALTER FUNCTION "public"."unarchive_conversation_recipient_after_message"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."unregister_push_token"("p_token" "text") RETURNS "void"
    LANGUAGE "sql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
  delete from public.push_tokens where token = trim(p_token) and user_id = auth.uid();
$$;


ALTER FUNCTION "public"."unregister_push_token"("p_token" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."users_normalize_phone"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    AS $$
begin
  if new.phone is null or btrim(new.phone) = '' then
    new.phone := null;
  elsif tg_op = 'INSERT' or new.phone is distinct from old.phone then
    new.phone := public.normalize_syrian_phone(new.phone);
    if new.phone is null then
      raise exception 'INVALID_PHONE' using errcode = 'P0001';
    end if;
  end if;
  if tg_op = 'UPDATE' and new.phone is distinct from old.phone then
    new.phone_verified_at := null;
  end if;
  return new;
end;
$$;


ALTER FUNCTION "public"."users_normalize_phone"() OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "private"."ai_rate_limits" (
    "user_id" "uuid" NOT NULL,
    "bucket" "text" NOT NULL,
    "minute_window_start" timestamp with time zone NOT NULL,
    "minute_count" integer DEFAULT 0 NOT NULL,
    "day_window_start" timestamp with time zone NOT NULL,
    "day_count" integer DEFAULT 0 NOT NULL
);


ALTER TABLE "private"."ai_rate_limits" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "private"."job_ad_event_log" (
    "user_id" "uuid" NOT NULL,
    "ad_id" "uuid" NOT NULL,
    "event" "text" NOT NULL,
    "last_counted_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "job_ad_event_log_event_check" CHECK (("event" = ANY (ARRAY['impression'::"text", 'click'::"text"])))
);


ALTER TABLE "private"."job_ad_event_log" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "private"."match_service_provider_rate_limits" (
    "user_id" "uuid" NOT NULL,
    "minute_window_start" timestamp with time zone NOT NULL,
    "minute_count" integer DEFAULT 0 NOT NULL,
    "day_window_start" timestamp with time zone NOT NULL,
    "day_count" integer DEFAULT 0 NOT NULL
);


ALTER TABLE "private"."match_service_provider_rate_limits" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."app_error_log" (
    "id" bigint NOT NULL,
    "user_id" "uuid" DEFAULT "auth"."uid"() NOT NULL,
    "operation" "text" NOT NULL,
    "error_code" "text" NOT NULL,
    "http_status" integer NOT NULL,
    "attempt_count" smallint NOT NULL,
    "platform" "text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "app_error_log_attempt_count_check" CHECK ((("attempt_count" >= 1) AND ("attempt_count" <= 4))),
    CONSTRAINT "app_error_log_error_code_check" CHECK (("error_code" = 'GEMINI_RATE_LIMITED'::"text")),
    CONSTRAINT "app_error_log_http_status_check" CHECK (("http_status" = 429)),
    CONSTRAINT "app_error_log_operation_check" CHECK (("operation" = ANY (ARRAY['analyze_service_request'::"text", 'analyze_provider_service'::"text"]))),
    CONSTRAINT "app_error_log_platform_check" CHECK (("platform" = ANY (ARRAY['android'::"text", 'ios'::"text", 'web'::"text", 'windows'::"text", 'macos'::"text"])))
);


ALTER TABLE "public"."app_error_log" OWNER TO "postgres";


COMMENT ON TABLE "public"."app_error_log" IS 'Privacy-safe operational log for Gemini rate-limit failures after automatic retries are exhausted.';



ALTER TABLE "public"."app_error_log" ALTER COLUMN "id" ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME "public"."app_error_log_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);



CREATE TABLE IF NOT EXISTS "public"."app_settings" (
    "key" "text" NOT NULL,
    "value" "jsonb" NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."app_settings" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."audit_log" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "actor_id" "uuid",
    "action" "text" NOT NULL,
    "entity_type" "text" NOT NULL,
    "entity_id" "uuid",
    "metadata" "jsonb",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."audit_log" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."blocks" (
    "blocker_id" "uuid" NOT NULL,
    "blocked_id" "uuid" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "blocks_check" CHECK (("blocker_id" <> "blocked_id"))
);


ALTER TABLE "public"."blocks" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."candidates" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "request_id" "uuid" NOT NULL,
    "provider_id" "uuid" NOT NULL,
    "rank" integer NOT NULL,
    "match_score" numeric(6,3),
    "match_metadata" "jsonb",
    "excluded_reason" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."candidates" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."conversation_user_archives" (
    "user_id" "uuid" DEFAULT "auth"."uid"() NOT NULL,
    "conversation_id" "uuid" NOT NULL,
    "archived_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."conversation_user_archives" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."conversations" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "request_id" "uuid" NOT NULL,
    "requester_id" "uuid" NOT NULL,
    "provider_id" "uuid" NOT NULL,
    "state" "public"."conversation_state" DEFAULT 'negotiating'::"public"."conversation_state" NOT NULL,
    "locked_reason" "text",
    "writable_until" timestamp with time zone,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."conversations" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."job_ads" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "title" "text" NOT NULL,
    "image_url" "text" NOT NULL,
    "link_url" "text",
    "is_active" boolean DEFAULT true NOT NULL,
    "starts_at" timestamp with time zone,
    "ends_at" timestamp with time zone,
    "priority" integer DEFAULT 0 NOT NULL,
    "impressions" bigint DEFAULT 0 NOT NULL,
    "clicks" bigint DEFAULT 0 NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "job_ads_link_url_check" CHECK ((("link_url" IS NULL) OR ("link_url" ~* '^https?://[^\s]+$'::"text"))),
    CONSTRAINT "job_ads_title_check" CHECK ((("char_length"("title") >= 1) AND ("char_length"("title") <= 80)))
);


ALTER TABLE "public"."job_ads" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."job_blocked_words" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "word" "text" NOT NULL,
    "whole_word" boolean DEFAULT false NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "job_blocked_words_word_check" CHECK ((("char_length"("btrim"("word")) >= 2) AND ("char_length"("btrim"("word")) <= 60)))
);


ALTER TABLE "public"."job_blocked_words" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."job_posts" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "user_id" "uuid" NOT NULL,
    "title" "text" NOT NULL,
    "description" "text" NOT NULL,
    "region" "text" NOT NULL,
    "area" "text",
    "skills" "text"[] DEFAULT '{}'::"text"[] NOT NULL,
    "job_type" "text" DEFAULT 'full_time'::"text" NOT NULL,
    "salary_text" "text",
    "contact_type" "text" NOT NULL,
    "contact_value" "text" NOT NULL,
    "status" "text" DEFAULT 'active'::"text" NOT NULL,
    "hidden_reason" "text",
    "expires_at" timestamp with time zone DEFAULT ("now"() + '30 days'::interval) NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "job_posts_area_check" CHECK ((("area" IS NULL) OR ("char_length"("area") <= 60))),
    CONSTRAINT "job_posts_contact_format" CHECK (
CASE "contact_type"
    WHEN 'phone'::"text" THEN ("contact_value" ~ '^\+?[0-9]{9,15}$'::"text")
    WHEN 'whatsapp'::"text" THEN ("contact_value" ~ '^\+?[0-9]{9,15}$'::"text")
    WHEN 'email'::"text" THEN ("contact_value" ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$'::"text")
    WHEN 'link'::"text" THEN ("contact_value" ~* '^https?://[^\s]+$'::"text")
    ELSE false
END),
    CONSTRAINT "job_posts_contact_type_check" CHECK (("contact_type" = ANY (ARRAY['phone'::"text", 'whatsapp'::"text", 'email'::"text", 'link'::"text"]))),
    CONSTRAINT "job_posts_contact_value_check" CHECK ((("char_length"("contact_value") >= 5) AND ("char_length"("contact_value") <= 200))),
    CONSTRAINT "job_posts_description_check" CHECK ((("char_length"("description") >= 10) AND ("char_length"("description") <= 2000))),
    CONSTRAINT "job_posts_hidden_reason_check" CHECK ((("hidden_reason" IS NULL) OR ("char_length"("hidden_reason") <= 200))),
    CONSTRAINT "job_posts_job_type_check" CHECK (("job_type" = ANY (ARRAY['full_time'::"text", 'part_time'::"text", 'freelance'::"text"]))),
    CONSTRAINT "job_posts_region_check" CHECK ((("char_length"("region") >= 2) AND ("char_length"("region") <= 40))),
    CONSTRAINT "job_posts_salary_text_check" CHECK ((("salary_text" IS NULL) OR ("char_length"("salary_text") <= 60))),
    CONSTRAINT "job_posts_skills_check" CHECK (("cardinality"("skills") <= 10)),
    CONSTRAINT "job_posts_status_check" CHECK (("status" = ANY (ARRAY['active'::"text", 'closed'::"text", 'hidden'::"text"]))),
    CONSTRAINT "job_posts_title_check" CHECK ((("char_length"("title") >= 3) AND ("char_length"("title") <= 80)))
);


ALTER TABLE "public"."job_posts" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."job_reports" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "job_id" "uuid" NOT NULL,
    "reporter_id" "uuid" NOT NULL,
    "reason" "text" NOT NULL,
    "details" "text",
    "status" "text" DEFAULT 'open'::"text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "job_reports_details_check" CHECK ((("details" IS NULL) OR ("char_length"("details") <= 500))),
    CONSTRAINT "job_reports_reason_check" CHECK (("reason" = ANY (ARRAY['scam'::"text", 'inappropriate'::"text", 'spam'::"text", 'other'::"text"]))),
    CONSTRAINT "job_reports_status_check" CHECK (("status" = ANY (ARRAY['open'::"text", 'resolved'::"text", 'dismissed'::"text"])))
);


ALTER TABLE "public"."job_reports" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."ledger_entries" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "user_id" "uuid" NOT NULL,
    "entry_type" "public"."ledger_entry_type" NOT NULL,
    "amount" numeric(14,2) NOT NULL,
    "currency" "text" DEFAULT 'SYP'::"text" NOT NULL,
    "balance_after" numeric(14,2) NOT NULL,
    "reference_type" "text",
    "reference_id" "uuid",
    "idempotency_key" "text" NOT NULL,
    "created_by" "uuid",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "sham_cash_transaction_id" "text",
    CONSTRAINT "ledger_entries_amount_check" CHECK (("amount" > (0)::numeric))
);


ALTER TABLE "public"."ledger_entries" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."messages" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "conversation_id" "uuid" NOT NULL,
    "sender_id" "uuid" NOT NULL,
    "body" "text" NOT NULL,
    "message_type" "public"."message_type" DEFAULT 'text'::"public"."message_type" NOT NULL,
    "client_dedupe_key" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "delivered_at" timestamp with time zone,
    "read_at" timestamp with time zone
);


ALTER TABLE "public"."messages" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."notifications" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "user_id" "uuid" NOT NULL,
    "type" "text" NOT NULL,
    "payload" "jsonb" DEFAULT '{}'::"jsonb" NOT NULL,
    "read_at" timestamp with time zone,
    "expires_at" timestamp with time zone DEFAULT ("now"() + '30 days'::interval) NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."notifications" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."phone_shares" (
    "agreement_id" "uuid" NOT NULL,
    "from_user_id" "uuid" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."phone_shares" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."provider_profiles" (
    "user_id" "uuid" NOT NULL,
    "bio" "text",
    "is_available" boolean DEFAULT true NOT NULL,
    "rating_avg" numeric(3,2) DEFAULT 0 NOT NULL,
    "completed_services_count" integer DEFAULT 0 NOT NULL,
    "commitment_rate" numeric(5,2),
    "response_speed_avg_sec" integer,
    "cancellations_count" integer DEFAULT 0 NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "rating_count" integer DEFAULT 0 NOT NULL
);


ALTER TABLE "public"."provider_profiles" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."provider_services" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "provider_id" "uuid" NOT NULL,
    "skill_id" "uuid",
    "description" "text" NOT NULL,
    "experience_years" integer DEFAULT 0 NOT NULL,
    "price_min" numeric(12,2) DEFAULT 0 NOT NULL,
    "price_max" numeric(12,2) DEFAULT 0 NOT NULL,
    "is_active" boolean DEFAULT true NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "structured_data" "jsonb",
    CONSTRAINT "provider_services_check" CHECK (("price_max" >= "price_min")),
    CONSTRAINT "provider_services_experience_years_check" CHECK (("experience_years" >= 0)),
    CONSTRAINT "provider_services_price_min_check" CHECK (("price_min" >= (0)::numeric))
);


ALTER TABLE "public"."provider_services" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."provider_skills" (
    "provider_id" "uuid" NOT NULL,
    "skill_id" "uuid" NOT NULL
);


ALTER TABLE "public"."provider_skills" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."push_tokens" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "user_id" "uuid" NOT NULL,
    "token" "text" NOT NULL,
    "platform" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."push_tokens" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."skills" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "name" "text" NOT NULL
);


ALTER TABLE "public"."skills" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."users" (
    "id" "uuid" NOT NULL,
    "full_name" "text" NOT NULL,
    "phone" "text",
    "region" "text",
    "avatar_url" "text",
    "is_provider" boolean DEFAULT false NOT NULL,
    "is_admin" boolean DEFAULT false NOT NULL,
    "verification_status" "public"."verification_status" DEFAULT 'pending'::"public"."verification_status" NOT NULL,
    "status" "text" DEFAULT 'active'::"text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "phone_verified_at" timestamp with time zone,
    "deleted_at" timestamp with time zone,
    "rating_avg" numeric(3,2) DEFAULT 5.00 NOT NULL,
    "rating_count" integer DEFAULT 0 NOT NULL,
    "admin_role" "text",
    "topup_code" "text",
    "display_name" "text",
    "display_name_normalized" "text",
    "display_name_changed_at" timestamp with time zone,
    "display_name_prompted_at" timestamp with time zone,
    CONSTRAINT "users_admin_role_check" CHECK ((("admin_role" IS NULL) OR ("admin_role" = ANY (ARRAY['owner'::"text", 'support'::"text"])))),
    CONSTRAINT "users_status_check" CHECK (("status" = ANY (ARRAY['active'::"text", 'suspended'::"text", 'deleted'::"text"])))
);


ALTER TABLE "public"."users" OWNER TO "postgres";


COMMENT ON COLUMN "public"."users"."admin_role" IS 'Dashboard role for users with is_admin = true: owner (everything) or support (read-only). NULL is treated as owner.';



CREATE TABLE IF NOT EXISTS "public"."verifications" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "user_id" "uuid" NOT NULL,
    "id_document_url" "text",
    "selfie_url" "text",
    "status" "public"."verification_status" DEFAULT 'pending'::"public"."verification_status" NOT NULL,
    "rejection_reason" "text",
    "reviewed_by" "uuid",
    "reviewed_at" timestamp with time zone,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "verifications_paths_own_folder" CHECK ((("id_document_url" ~~ (("user_id")::"text" || '/%'::"text")) AND ("selfie_url" ~~ (("user_id")::"text" || '/%'::"text"))))
);


ALTER TABLE "public"."verifications" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."wallets" (
    "user_id" "uuid" NOT NULL,
    "currency" "text" DEFAULT 'SYP'::"text" NOT NULL,
    "available_balance" numeric(14,2) DEFAULT 0 NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "wallets_available_balance_check" CHECK (("available_balance" >= (0)::numeric))
);


ALTER TABLE "public"."wallets" OWNER TO "postgres";


ALTER TABLE ONLY "private"."ai_rate_limits"
    ADD CONSTRAINT "ai_rate_limits_pkey" PRIMARY KEY ("user_id", "bucket");



ALTER TABLE ONLY "private"."job_ad_event_log"
    ADD CONSTRAINT "job_ad_event_log_pkey" PRIMARY KEY ("user_id", "ad_id", "event");



ALTER TABLE ONLY "private"."match_service_provider_rate_limits"
    ADD CONSTRAINT "match_service_provider_rate_limits_pkey" PRIMARY KEY ("user_id");



ALTER TABLE ONLY "public"."agreements"
    ADD CONSTRAINT "agreements_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."app_error_log"
    ADD CONSTRAINT "app_error_log_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."app_settings"
    ADD CONSTRAINT "app_settings_pkey" PRIMARY KEY ("key");



ALTER TABLE ONLY "public"."audit_log"
    ADD CONSTRAINT "audit_log_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."blocks"
    ADD CONSTRAINT "blocks_pkey" PRIMARY KEY ("blocker_id", "blocked_id");



ALTER TABLE ONLY "public"."candidates"
    ADD CONSTRAINT "candidates_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."candidates"
    ADD CONSTRAINT "candidates_request_id_provider_id_key" UNIQUE ("request_id", "provider_id");



ALTER TABLE ONLY "public"."conversation_user_archives"
    ADD CONSTRAINT "conversation_user_archives_pkey" PRIMARY KEY ("user_id", "conversation_id");



ALTER TABLE ONLY "public"."conversations"
    ADD CONSTRAINT "conversations_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."conversations"
    ADD CONSTRAINT "conversations_request_id_provider_id_key" UNIQUE ("request_id", "provider_id");



ALTER TABLE ONLY "public"."job_ads"
    ADD CONSTRAINT "job_ads_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."job_blocked_words"
    ADD CONSTRAINT "job_blocked_words_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."job_blocked_words"
    ADD CONSTRAINT "job_blocked_words_word_key" UNIQUE ("word");



ALTER TABLE ONLY "public"."job_posts"
    ADD CONSTRAINT "job_posts_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."job_reports"
    ADD CONSTRAINT "job_reports_one_per_user" UNIQUE ("job_id", "reporter_id");



ALTER TABLE ONLY "public"."job_reports"
    ADD CONSTRAINT "job_reports_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."ledger_entries"
    ADD CONSTRAINT "ledger_entries_idempotency_key_key" UNIQUE ("idempotency_key");



ALTER TABLE ONLY "public"."ledger_entries"
    ADD CONSTRAINT "ledger_entries_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."messages"
    ADD CONSTRAINT "messages_conversation_id_client_dedupe_key_key" UNIQUE ("conversation_id", "client_dedupe_key");



ALTER TABLE ONLY "public"."messages"
    ADD CONSTRAINT "messages_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."notifications"
    ADD CONSTRAINT "notifications_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."phone_shares"
    ADD CONSTRAINT "phone_shares_pkey" PRIMARY KEY ("agreement_id", "from_user_id");



ALTER TABLE ONLY "public"."provider_profiles"
    ADD CONSTRAINT "provider_profiles_pkey" PRIMARY KEY ("user_id");



ALTER TABLE "public"."provider_services"
    ADD CONSTRAINT "provider_services_description_length_chk" CHECK (("char_length"("description") <= 1000)) NOT VALID;



ALTER TABLE ONLY "public"."provider_services"
    ADD CONSTRAINT "provider_services_pkey" PRIMARY KEY ("id");



ALTER TABLE "public"."provider_services"
    ADD CONSTRAINT "provider_services_structured_data_size_chk" CHECK ((("structured_data" IS NULL) OR ("octet_length"(("structured_data")::"text") <= 32768))) NOT VALID;



ALTER TABLE ONLY "public"."provider_skills"
    ADD CONSTRAINT "provider_skills_pkey" PRIMARY KEY ("provider_id", "skill_id");



ALTER TABLE ONLY "public"."push_tokens"
    ADD CONSTRAINT "push_tokens_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."push_tokens"
    ADD CONSTRAINT "push_tokens_token_key" UNIQUE ("token");



ALTER TABLE ONLY "public"."ratings"
    ADD CONSTRAINT "ratings_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."ratings"
    ADD CONSTRAINT "ratings_request_id_from_user_id_key" UNIQUE ("request_id", "from_user_id");



ALTER TABLE ONLY "public"."reports"
    ADD CONSTRAINT "reports_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."service_requests"
    ADD CONSTRAINT "service_requests_pkey" PRIMARY KEY ("id");



ALTER TABLE "public"."service_requests"
    ADD CONSTRAINT "service_requests_structured_data_size_chk" CHECK ((("structured_data" IS NULL) OR ("octet_length"(("structured_data")::"text") <= 32768))) NOT VALID;



ALTER TABLE ONLY "public"."skills"
    ADD CONSTRAINT "skills_name_key" UNIQUE ("name");



ALTER TABLE ONLY "public"."skills"
    ADD CONSTRAINT "skills_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."users"
    ADD CONSTRAINT "users_phone_key" UNIQUE ("phone");



ALTER TABLE ONLY "public"."users"
    ADD CONSTRAINT "users_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."verifications"
    ADD CONSTRAINT "verifications_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."wallets"
    ADD CONSTRAINT "wallets_pkey" PRIMARY KEY ("user_id");



CREATE INDEX "app_error_log_created_at_idx" ON "public"."app_error_log" USING "btree" ("created_at" DESC);



CREATE INDEX "app_error_log_user_created_at_idx" ON "public"."app_error_log" USING "btree" ("user_id", "created_at" DESC);



CREATE UNIQUE INDEX "conversations_request_provider_uidx" ON "public"."conversations" USING "btree" ("request_id", "provider_id");



CREATE INDEX "idx_agreements_provider" ON "public"."agreements" USING "btree" ("provider_id");



CREATE INDEX "idx_agreements_request" ON "public"."agreements" USING "btree" ("request_id");



CREATE INDEX "idx_audit_entity" ON "public"."audit_log" USING "btree" ("entity_type", "entity_id");



CREATE INDEX "idx_candidates_request_rank" ON "public"."candidates" USING "btree" ("request_id", "rank");



CREATE INDEX "idx_conversations_provider" ON "public"."conversations" USING "btree" ("provider_id");



CREATE INDEX "idx_conversations_request" ON "public"."conversations" USING "btree" ("request_id");



CREATE INDEX "idx_ledger_user_created" ON "public"."ledger_entries" USING "btree" ("user_id", "created_at" DESC);



CREATE INDEX "idx_messages_conversation_created" ON "public"."messages" USING "btree" ("conversation_id", "created_at");



CREATE INDEX "idx_notifications_user_read" ON "public"."notifications" USING "btree" ("user_id", "read_at");



CREATE INDEX "idx_provider_services_provider" ON "public"."provider_services" USING "btree" ("provider_id");



CREATE INDEX "idx_requests_requester" ON "public"."service_requests" USING "btree" ("requester_id");



CREATE INDEX "idx_requests_state" ON "public"."service_requests" USING "btree" ("state");



CREATE INDEX "idx_verifications_user_created" ON "public"."verifications" USING "btree" ("user_id", "created_at" DESC);



CREATE INDEX "job_posts_feed_idx" ON "public"."job_posts" USING "btree" ("region", "created_at" DESC) WHERE ("status" = 'active'::"text");



CREATE INDEX "job_posts_skills_idx" ON "public"."job_posts" USING "gin" ("skills");



CREATE INDEX "job_posts_user_idx" ON "public"."job_posts" USING "btree" ("user_id", "status");



CREATE INDEX "job_reports_job_idx" ON "public"."job_reports" USING "btree" ("job_id", "status");



CREATE UNIQUE INDEX "ledger_sham_cash_transaction_unique" ON "public"."ledger_entries" USING "btree" ("upper"("btrim"("sham_cash_transaction_id"))) WHERE ("sham_cash_transaction_id" IS NOT NULL);



CREATE INDEX "messages_conversation_created_idx" ON "public"."messages" USING "btree" ("conversation_id", "created_at");



CREATE UNIQUE INDEX "messages_dedupe_uidx" ON "public"."messages" USING "btree" ("conversation_id", "sender_id", "client_dedupe_key") WHERE ("client_dedupe_key" IS NOT NULL);



CREATE INDEX "messages_unread_idx" ON "public"."messages" USING "btree" ("conversation_id") WHERE ("read_at" IS NULL);



CREATE INDEX "notifications_user_created_idx" ON "public"."notifications" USING "btree" ("user_id", "created_at" DESC);



CREATE INDEX "push_tokens_user_idx" ON "public"."push_tokens" USING "btree" ("user_id");



CREATE UNIQUE INDEX "uq_one_open_agreement_per_request" ON "public"."agreements" USING "btree" ("request_id") WHERE ("state" = ANY (ARRAY['pending'::"public"."agreement_state", 'active'::"public"."agreement_state"]));



CREATE UNIQUE INDEX "users_display_name_normalized_key" ON "public"."users" USING "btree" ("display_name_normalized") WHERE ("display_name_normalized" IS NOT NULL);



CREATE UNIQUE INDEX "users_phone_verified_unique" ON "public"."users" USING "btree" ("phone") WHERE ("phone_verified_at" IS NOT NULL);



CREATE UNIQUE INDEX "users_topup_code_unique" ON "public"."users" USING "btree" ("topup_code");



CREATE UNIQUE INDEX "verifications_one_pending_per_user" ON "public"."verifications" USING "btree" ("user_id") WHERE ("status" = 'pending'::"public"."verification_status");



CREATE OR REPLACE TRIGGER "agreements_notify_trg" AFTER INSERT OR UPDATE OF "state" ON "public"."agreements" FOR EACH ROW EXECUTE FUNCTION "public"."notify_on_agreement_change"();



CREATE OR REPLACE TRIGGER "agreements_require_confirmed_price" BEFORE INSERT OR UPDATE OF "price" ON "public"."agreements" FOR EACH ROW EXECUTE FUNCTION "public"."reject_agreement_without_price"();



CREATE OR REPLACE TRIGGER "app_error_log_insert_throttle" BEFORE INSERT ON "public"."app_error_log" FOR EACH ROW EXECUTE FUNCTION "private"."guard_app_error_log_insert"();



CREATE OR REPLACE TRIGGER "enforce_provider_service_limit" BEFORE INSERT OR UPDATE OF "provider_id" ON "public"."provider_services" FOR EACH ROW EXECUTE FUNCTION "public"."enforce_provider_service_limit"();



CREATE OR REPLACE TRIGGER "job_ads_set_updated_at" BEFORE UPDATE ON "public"."job_ads" FOR EACH ROW EXECUTE FUNCTION "public"."set_updated_at"();



CREATE OR REPLACE TRIGGER "job_posts_before_write" BEFORE INSERT OR UPDATE ON "public"."job_posts" FOR EACH ROW EXECUTE FUNCTION "public"."job_posts_before_write"();



CREATE OR REPLACE TRIGGER "job_posts_set_updated_at" BEFORE UPDATE ON "public"."job_posts" FOR EACH ROW EXECUTE FUNCTION "public"."set_updated_at"();



CREATE OR REPLACE TRIGGER "job_reports_after_insert" AFTER INSERT ON "public"."job_reports" FOR EACH ROW EXECUTE FUNCTION "public"."job_reports_after_insert"();



CREATE OR REPLACE TRIGGER "messages_notify_trg" AFTER INSERT ON "public"."messages" FOR EACH ROW EXECUTE FUNCTION "public"."notify_on_new_message"();



CREATE OR REPLACE TRIGGER "messages_touch_conversation_trg" AFTER INSERT ON "public"."messages" FOR EACH ROW EXECUTE FUNCTION "public"."touch_conversation_on_message"();



CREATE OR REPLACE TRIGGER "notifications_push_trg" AFTER INSERT OR UPDATE OF "payload" ON "public"."notifications" FOR EACH ROW EXECUTE FUNCTION "public"."push_on_notification"();



CREATE OR REPLACE TRIGGER "ratings_refresh_user_rating_trg" AFTER INSERT OR DELETE OR UPDATE OF "score", "to_user_id" ON "public"."ratings" FOR EACH ROW EXECUTE FUNCTION "public"."ratings_refresh_user_rating"();



CREATE OR REPLACE TRIGGER "reject_phone_numbers_in_chat_message" BEFORE INSERT OR UPDATE OF "body" ON "public"."messages" FOR EACH ROW EXECUTE FUNCTION "public"."reject_phone_numbers_in_chat_message"();



CREATE OR REPLACE TRIGGER "reject_phone_numbers_provider_profiles" BEFORE INSERT OR UPDATE ON "public"."provider_profiles" FOR EACH ROW EXECUTE FUNCTION "public"."reject_phone_numbers_in_text_columns"('bio');



CREATE OR REPLACE TRIGGER "reject_phone_numbers_provider_services" BEFORE INSERT OR UPDATE ON "public"."provider_services" FOR EACH ROW EXECUTE FUNCTION "public"."reject_phone_numbers_in_text_columns"('description', 'structured_data.additional_info', 'structured_data.service', 'structured_data.category', 'structured_data.skills', 'structured_data.synonyms', 'structured_data.location', 'structured_data.region', 'structured_data.city', 'structured_data.area', 'structured_data.service_area', 'structured_data.delivery_mode');



CREATE OR REPLACE TRIGGER "reject_phone_numbers_ratings" BEFORE INSERT OR UPDATE ON "public"."ratings" FOR EACH ROW EXECUTE FUNCTION "public"."reject_phone_numbers_in_text_columns"('comment');



CREATE OR REPLACE TRIGGER "reject_phone_numbers_reports" BEFORE INSERT OR UPDATE ON "public"."reports" FOR EACH ROW EXECUTE FUNCTION "public"."reject_phone_numbers_in_text_columns"('details');



CREATE OR REPLACE TRIGGER "reject_phone_numbers_service_requests" BEFORE INSERT OR UPDATE ON "public"."service_requests" FOR EACH ROW EXECUTE FUNCTION "public"."reject_phone_numbers_in_text_columns"('raw_text', 'additional_info', 'service_area', 'region', 'structured_data.additional_info', 'structured_data.service', 'structured_data.category', 'structured_data.skills', 'structured_data.synonyms', 'structured_data.location', 'structured_data.region', 'structured_data.city', 'structured_data.area', 'structured_data.service_area', 'structured_data.delivery_mode');



CREATE OR REPLACE TRIGGER "reject_phone_numbers_users" BEFORE INSERT OR UPDATE ON "public"."users" FOR EACH ROW EXECUTE FUNCTION "public"."reject_phone_numbers_in_text_columns"('full_name');



CREATE OR REPLACE TRIGGER "reject_suspended_user_writes_trg" BEFORE INSERT OR UPDATE ON "public"."agreements" FOR EACH ROW EXECUTE FUNCTION "public"."reject_suspended_user_writes"();



CREATE OR REPLACE TRIGGER "reject_suspended_user_writes_trg" BEFORE INSERT OR UPDATE ON "public"."blocks" FOR EACH ROW EXECUTE FUNCTION "public"."reject_suspended_user_writes"();



CREATE OR REPLACE TRIGGER "reject_suspended_user_writes_trg" BEFORE INSERT OR UPDATE ON "public"."candidates" FOR EACH ROW EXECUTE FUNCTION "public"."reject_suspended_user_writes"();



CREATE OR REPLACE TRIGGER "reject_suspended_user_writes_trg" BEFORE INSERT OR UPDATE ON "public"."conversations" FOR EACH ROW EXECUTE FUNCTION "public"."reject_suspended_user_writes"();



CREATE OR REPLACE TRIGGER "reject_suspended_user_writes_trg" BEFORE INSERT OR UPDATE ON "public"."ledger_entries" FOR EACH ROW EXECUTE FUNCTION "public"."reject_suspended_user_writes"();



CREATE OR REPLACE TRIGGER "reject_suspended_user_writes_trg" BEFORE INSERT OR UPDATE ON "public"."messages" FOR EACH ROW EXECUTE FUNCTION "public"."reject_suspended_user_writes"();



CREATE OR REPLACE TRIGGER "reject_suspended_user_writes_trg" BEFORE INSERT OR UPDATE ON "public"."notifications" FOR EACH ROW EXECUTE FUNCTION "public"."reject_suspended_user_writes"();



CREATE OR REPLACE TRIGGER "reject_suspended_user_writes_trg" BEFORE INSERT OR UPDATE ON "public"."phone_shares" FOR EACH ROW EXECUTE FUNCTION "public"."reject_suspended_user_writes"();



CREATE OR REPLACE TRIGGER "reject_suspended_user_writes_trg" BEFORE INSERT OR UPDATE ON "public"."provider_profiles" FOR EACH ROW EXECUTE FUNCTION "public"."reject_suspended_user_writes"();



CREATE OR REPLACE TRIGGER "reject_suspended_user_writes_trg" BEFORE INSERT OR UPDATE ON "public"."provider_services" FOR EACH ROW EXECUTE FUNCTION "public"."reject_suspended_user_writes"();



CREATE OR REPLACE TRIGGER "reject_suspended_user_writes_trg" BEFORE INSERT OR UPDATE ON "public"."provider_skills" FOR EACH ROW EXECUTE FUNCTION "public"."reject_suspended_user_writes"();



CREATE OR REPLACE TRIGGER "reject_suspended_user_writes_trg" BEFORE INSERT OR UPDATE ON "public"."push_tokens" FOR EACH ROW EXECUTE FUNCTION "public"."reject_suspended_user_writes"();



CREATE OR REPLACE TRIGGER "reject_suspended_user_writes_trg" BEFORE INSERT OR UPDATE ON "public"."ratings" FOR EACH ROW EXECUTE FUNCTION "public"."reject_suspended_user_writes"();



CREATE OR REPLACE TRIGGER "reject_suspended_user_writes_trg" BEFORE INSERT OR UPDATE ON "public"."reports" FOR EACH ROW EXECUTE FUNCTION "public"."reject_suspended_user_writes"();



CREATE OR REPLACE TRIGGER "reject_suspended_user_writes_trg" BEFORE INSERT OR UPDATE ON "public"."service_requests" FOR EACH ROW EXECUTE FUNCTION "public"."reject_suspended_user_writes"();



CREATE OR REPLACE TRIGGER "reject_suspended_user_writes_trg" BEFORE INSERT OR UPDATE ON "public"."verifications" FOR EACH ROW EXECUTE FUNCTION "public"."reject_suspended_user_writes"();



CREATE OR REPLACE TRIGGER "reject_suspended_user_writes_trg" BEFORE INSERT OR UPDATE ON "public"."wallets" FOR EACH ROW EXECUTE FUNCTION "public"."reject_suspended_user_writes"();



CREATE OR REPLACE TRIGGER "service_requests_notify_trg" AFTER UPDATE OF "state" ON "public"."service_requests" FOR EACH ROW EXECUTE FUNCTION "public"."notify_on_request_completed"();



CREATE OR REPLACE TRIGGER "trg_conversation_limit" BEFORE INSERT ON "public"."conversations" FOR EACH ROW EXECUTE FUNCTION "public"."enforce_conversation_limit"();



CREATE OR REPLACE TRIGGER "trg_conversations_updated_at" BEFORE UPDATE ON "public"."conversations" FOR EACH ROW EXECUTE FUNCTION "public"."set_updated_at"();



CREATE OR REPLACE TRIGGER "trg_create_wallet_for_new_user" AFTER INSERT ON "public"."users" FOR EACH ROW EXECUTE FUNCTION "public"."create_wallet_for_new_user"();



CREATE OR REPLACE TRIGGER "trg_force_initial_request_state" BEFORE INSERT ON "public"."service_requests" FOR EACH ROW EXECUTE FUNCTION "public"."force_initial_request_state"();



CREATE OR REPLACE TRIGGER "trg_guard_display_name_write" BEFORE UPDATE ON "public"."users" FOR EACH ROW EXECUTE FUNCTION "public"."guard_display_name_write"();



CREATE OR REPLACE TRIGGER "trg_protect_user_topup_code" BEFORE INSERT OR UPDATE OF "topup_code" ON "public"."users" FOR EACH ROW EXECUTE FUNCTION "public"."protect_user_topup_code"();



CREATE OR REPLACE TRIGGER "trg_provider_profiles_updated_at" BEFORE UPDATE ON "public"."provider_profiles" FOR EACH ROW EXECUTE FUNCTION "public"."set_updated_at"();



CREATE OR REPLACE TRIGGER "trg_provider_services_updated_at" BEFORE UPDATE ON "public"."provider_services" FOR EACH ROW EXECUTE FUNCTION "public"."set_updated_at"();



CREATE OR REPLACE TRIGGER "trg_retire_stale_requests" BEFORE INSERT ON "public"."service_requests" FOR EACH ROW EXECUTE FUNCTION "private"."retire_stale_requests_on_new_request"();



CREATE OR REPLACE TRIGGER "trg_service_requests_updated_at" BEFORE UPDATE ON "public"."service_requests" FOR EACH ROW EXECUTE FUNCTION "public"."set_updated_at"();



CREATE OR REPLACE TRIGGER "trg_users_updated_at" BEFORE UPDATE ON "public"."users" FOR EACH ROW EXECUTE FUNCTION "public"."set_updated_at"();



CREATE OR REPLACE TRIGGER "trg_wallets_updated_at" BEFORE UPDATE ON "public"."wallets" FOR EACH ROW EXECUTE FUNCTION "public"."set_updated_at"();



CREATE OR REPLACE TRIGGER "unarchive_conversation_recipient_after_message" AFTER INSERT ON "public"."messages" FOR EACH ROW EXECUTE FUNCTION "public"."unarchive_conversation_recipient_after_message"();



CREATE OR REPLACE TRIGGER "users_normalize_phone_trg" BEFORE INSERT OR UPDATE OF "phone" ON "public"."users" FOR EACH ROW EXECUTE FUNCTION "public"."users_normalize_phone"();



ALTER TABLE ONLY "private"."job_ad_event_log"
    ADD CONSTRAINT "job_ad_event_log_ad_id_fkey" FOREIGN KEY ("ad_id") REFERENCES "public"."job_ads"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "private"."job_ad_event_log"
    ADD CONSTRAINT "job_ad_event_log_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "auth"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."agreements"
    ADD CONSTRAINT "agreements_conversation_id_fkey" FOREIGN KEY ("conversation_id") REFERENCES "public"."conversations"("id");



ALTER TABLE ONLY "public"."agreements"
    ADD CONSTRAINT "agreements_provider_id_fkey" FOREIGN KEY ("provider_id") REFERENCES "public"."provider_profiles"("user_id");



ALTER TABLE ONLY "public"."agreements"
    ADD CONSTRAINT "agreements_request_id_fkey" FOREIGN KEY ("request_id") REFERENCES "public"."service_requests"("id");



ALTER TABLE ONLY "public"."agreements"
    ADD CONSTRAINT "agreements_requester_id_fkey" FOREIGN KEY ("requester_id") REFERENCES "public"."users"("id");



ALTER TABLE ONLY "public"."audit_log"
    ADD CONSTRAINT "audit_log_actor_id_fkey" FOREIGN KEY ("actor_id") REFERENCES "public"."users"("id");



ALTER TABLE ONLY "public"."blocks"
    ADD CONSTRAINT "blocks_blocked_id_fkey" FOREIGN KEY ("blocked_id") REFERENCES "public"."users"("id");



ALTER TABLE ONLY "public"."blocks"
    ADD CONSTRAINT "blocks_blocker_id_fkey" FOREIGN KEY ("blocker_id") REFERENCES "public"."users"("id");



ALTER TABLE ONLY "public"."candidates"
    ADD CONSTRAINT "candidates_provider_id_fkey" FOREIGN KEY ("provider_id") REFERENCES "public"."provider_profiles"("user_id");



ALTER TABLE ONLY "public"."candidates"
    ADD CONSTRAINT "candidates_request_id_fkey" FOREIGN KEY ("request_id") REFERENCES "public"."service_requests"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."conversation_user_archives"
    ADD CONSTRAINT "conversation_user_archives_conversation_id_fkey" FOREIGN KEY ("conversation_id") REFERENCES "public"."conversations"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."conversation_user_archives"
    ADD CONSTRAINT "conversation_user_archives_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."conversations"
    ADD CONSTRAINT "conversations_provider_id_fkey" FOREIGN KEY ("provider_id") REFERENCES "public"."provider_profiles"("user_id");



ALTER TABLE ONLY "public"."conversations"
    ADD CONSTRAINT "conversations_request_id_fkey" FOREIGN KEY ("request_id") REFERENCES "public"."service_requests"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."conversations"
    ADD CONSTRAINT "conversations_requester_id_fkey" FOREIGN KEY ("requester_id") REFERENCES "public"."users"("id");



ALTER TABLE ONLY "public"."job_posts"
    ADD CONSTRAINT "job_posts_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."job_reports"
    ADD CONSTRAINT "job_reports_job_id_fkey" FOREIGN KEY ("job_id") REFERENCES "public"."job_posts"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."job_reports"
    ADD CONSTRAINT "job_reports_reporter_id_fkey" FOREIGN KEY ("reporter_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."ledger_entries"
    ADD CONSTRAINT "ledger_entries_created_by_fkey" FOREIGN KEY ("created_by") REFERENCES "public"."users"("id");



ALTER TABLE ONLY "public"."ledger_entries"
    ADD CONSTRAINT "ledger_entries_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id");



ALTER TABLE ONLY "public"."messages"
    ADD CONSTRAINT "messages_conversation_id_fkey" FOREIGN KEY ("conversation_id") REFERENCES "public"."conversations"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."messages"
    ADD CONSTRAINT "messages_sender_id_fkey" FOREIGN KEY ("sender_id") REFERENCES "public"."users"("id");



ALTER TABLE ONLY "public"."notifications"
    ADD CONSTRAINT "notifications_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id");



ALTER TABLE ONLY "public"."phone_shares"
    ADD CONSTRAINT "phone_shares_agreement_id_fkey" FOREIGN KEY ("agreement_id") REFERENCES "public"."agreements"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."phone_shares"
    ADD CONSTRAINT "phone_shares_from_user_id_fkey" FOREIGN KEY ("from_user_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."provider_profiles"
    ADD CONSTRAINT "provider_profiles_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."provider_services"
    ADD CONSTRAINT "provider_services_provider_id_fkey" FOREIGN KEY ("provider_id") REFERENCES "public"."provider_profiles"("user_id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."provider_services"
    ADD CONSTRAINT "provider_services_skill_id_fkey" FOREIGN KEY ("skill_id") REFERENCES "public"."skills"("id");



ALTER TABLE ONLY "public"."provider_skills"
    ADD CONSTRAINT "provider_skills_provider_id_fkey" FOREIGN KEY ("provider_id") REFERENCES "public"."provider_profiles"("user_id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."provider_skills"
    ADD CONSTRAINT "provider_skills_skill_id_fkey" FOREIGN KEY ("skill_id") REFERENCES "public"."skills"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."push_tokens"
    ADD CONSTRAINT "push_tokens_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."ratings"
    ADD CONSTRAINT "ratings_from_user_id_fkey" FOREIGN KEY ("from_user_id") REFERENCES "public"."users"("id");



ALTER TABLE ONLY "public"."ratings"
    ADD CONSTRAINT "ratings_request_id_fkey" FOREIGN KEY ("request_id") REFERENCES "public"."service_requests"("id");



ALTER TABLE ONLY "public"."ratings"
    ADD CONSTRAINT "ratings_to_user_id_fkey" FOREIGN KEY ("to_user_id") REFERENCES "public"."users"("id");



ALTER TABLE ONLY "public"."reports"
    ADD CONSTRAINT "reports_reporter_id_fkey" FOREIGN KEY ("reporter_id") REFERENCES "public"."users"("id");



ALTER TABLE ONLY "public"."reports"
    ADD CONSTRAINT "reports_request_id_fkey" FOREIGN KEY ("request_id") REFERENCES "public"."service_requests"("id");



ALTER TABLE ONLY "public"."reports"
    ADD CONSTRAINT "reports_target_user_id_fkey" FOREIGN KEY ("target_user_id") REFERENCES "public"."users"("id");



ALTER TABLE ONLY "public"."service_requests"
    ADD CONSTRAINT "service_requests_requester_id_fkey" FOREIGN KEY ("requester_id") REFERENCES "public"."users"("id");



ALTER TABLE ONLY "public"."users"
    ADD CONSTRAINT "users_id_fkey" FOREIGN KEY ("id") REFERENCES "auth"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."verifications"
    ADD CONSTRAINT "verifications_reviewed_by_fkey" FOREIGN KEY ("reviewed_by") REFERENCES "public"."users"("id");



ALTER TABLE ONLY "public"."verifications"
    ADD CONSTRAINT "verifications_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id");



ALTER TABLE ONLY "public"."wallets"
    ADD CONSTRAINT "wallets_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE "private"."ai_rate_limits" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "private"."job_ad_event_log" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "private"."match_service_provider_rate_limits" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "active_account_required" ON "public"."job_ads" AS RESTRICTIVE TO "authenticated" USING ("public"."current_user_is_active"()) WITH CHECK ("public"."current_user_is_active"());



CREATE POLICY "active_account_required" ON "public"."job_posts" AS RESTRICTIVE TO "authenticated" USING ("public"."current_user_is_active"()) WITH CHECK ("public"."current_user_is_active"());



CREATE POLICY "active_account_required" ON "public"."job_reports" AS RESTRICTIVE TO "authenticated" USING ("public"."current_user_is_active"()) WITH CHECK ("public"."current_user_is_active"());



ALTER TABLE "public"."agreements" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "agreements_parties_read" ON "public"."agreements" FOR SELECT USING ((("auth"."uid"() = "requester_id") OR ("auth"."uid"() = "provider_id")));



ALTER TABLE "public"."app_error_log" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "app_error_log_insert_own" ON "public"."app_error_log" FOR INSERT TO "authenticated" WITH CHECK (("user_id" = ( SELECT "auth"."uid"() AS "uid")));



ALTER TABLE "public"."app_settings" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "app_settings_public_read" ON "public"."app_settings" FOR SELECT USING (true);



ALTER TABLE "public"."audit_log" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."blocks" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "blocks_owner_all" ON "public"."blocks" USING (("auth"."uid"() = "blocker_id"));



ALTER TABLE "public"."candidates" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "candidates_read" ON "public"."candidates" FOR SELECT USING ((("auth"."uid"() = "provider_id") OR (EXISTS ( SELECT 1
   FROM "public"."service_requests" "r"
  WHERE (("r"."id" = "candidates"."request_id") AND ("r"."requester_id" = "auth"."uid"()))))));



CREATE POLICY "conv_parties_select" ON "public"."conversations" FOR SELECT USING ((("auth"."uid"() = "requester_id") OR ("auth"."uid"() = "provider_id")));



CREATE POLICY "conv_parties_update" ON "public"."conversations" FOR UPDATE USING ((("auth"."uid"() = "requester_id") OR ("auth"."uid"() = "provider_id")));



CREATE POLICY "conv_requester_insert" ON "public"."conversations" FOR INSERT WITH CHECK (("auth"."uid"() = "requester_id"));



ALTER TABLE "public"."conversation_user_archives" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "conversation_user_archives_delete_own" ON "public"."conversation_user_archives" FOR DELETE TO "authenticated" USING ((( SELECT "auth"."uid"() AS "uid") = "user_id"));



CREATE POLICY "conversation_user_archives_insert_own" ON "public"."conversation_user_archives" FOR INSERT TO "authenticated" WITH CHECK (((( SELECT "auth"."uid"() AS "uid") = "user_id") AND (EXISTS ( SELECT 1
   FROM "public"."conversations" "c"
  WHERE (("c"."id" = "conversation_user_archives"."conversation_id") AND (("c"."requester_id" = ( SELECT "auth"."uid"() AS "uid")) OR ("c"."provider_id" = ( SELECT "auth"."uid"() AS "uid"))))))));



CREATE POLICY "conversation_user_archives_select_own" ON "public"."conversation_user_archives" FOR SELECT TO "authenticated" USING ((( SELECT "auth"."uid"() AS "uid") = "user_id"));



ALTER TABLE "public"."conversations" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."job_ads" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "job_ads_read_live" ON "public"."job_ads" FOR SELECT TO "authenticated" USING (("is_active" AND (("starts_at" IS NULL) OR ("starts_at" <= "now"())) AND (("ends_at" IS NULL) OR ("ends_at" > "now"()))));



ALTER TABLE "public"."job_blocked_words" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."job_posts" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "job_posts_delete_own" ON "public"."job_posts" FOR DELETE TO "authenticated" USING (("user_id" = "auth"."uid"()));



CREATE POLICY "job_posts_insert_own" ON "public"."job_posts" FOR INSERT TO "authenticated" WITH CHECK (("user_id" = "auth"."uid"()));



CREATE POLICY "job_posts_read_active" ON "public"."job_posts" FOR SELECT TO "authenticated" USING ((("status" = 'active'::"text") AND ("expires_at" > "now"())));



CREATE POLICY "job_posts_read_own" ON "public"."job_posts" FOR SELECT TO "authenticated" USING (("user_id" = "auth"."uid"()));



CREATE POLICY "job_posts_update_own" ON "public"."job_posts" FOR UPDATE TO "authenticated" USING (("user_id" = "auth"."uid"())) WITH CHECK (("user_id" = "auth"."uid"()));



ALTER TABLE "public"."job_reports" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "job_reports_insert_own" ON "public"."job_reports" FOR INSERT TO "authenticated" WITH CHECK ((("reporter_id" = "auth"."uid"()) AND (NOT (EXISTS ( SELECT 1
   FROM "public"."job_posts" "j"
  WHERE (("j"."id" = "job_reports"."job_id") AND ("j"."user_id" = "auth"."uid"())))))));



CREATE POLICY "job_reports_read_own" ON "public"."job_reports" FOR SELECT TO "authenticated" USING (("reporter_id" = "auth"."uid"()));



ALTER TABLE "public"."ledger_entries" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "ledger_owner_read" ON "public"."ledger_entries" FOR SELECT USING (("auth"."uid"() = "user_id"));



ALTER TABLE "public"."messages" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "messages_insert" ON "public"."messages" FOR INSERT WITH CHECK ((("sender_id" = "auth"."uid"()) AND (EXISTS ( SELECT 1
   FROM "public"."conversations" "c"
  WHERE (("c"."id" = "messages"."conversation_id") AND (("c"."requester_id" = "auth"."uid"()) OR ("c"."provider_id" = "auth"."uid"())) AND ("c"."state" = ANY (ARRAY['negotiating'::"public"."conversation_state", 'agreement_pending'::"public"."conversation_state", 'active'::"public"."conversation_state"])) AND (("c"."writable_until" IS NULL) OR ("c"."writable_until" > "now"())) AND (NOT "public"."is_blocked_between"("c"."requester_id", "c"."provider_id")))))));



CREATE POLICY "messages_read" ON "public"."messages" FOR SELECT USING ((EXISTS ( SELECT 1
   FROM "public"."conversations" "c"
  WHERE (("c"."id" = "messages"."conversation_id") AND (("c"."requester_id" = "auth"."uid"()) OR ("c"."provider_id" = "auth"."uid"()))))));



ALTER TABLE "public"."notifications" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "notifications_owner_all" ON "public"."notifications" USING (("auth"."uid"() = "user_id"));



ALTER TABLE "public"."phone_shares" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "phone_shares_select_own" ON "public"."phone_shares" FOR SELECT TO "authenticated" USING (("auth"."uid"() = "from_user_id"));



ALTER TABLE "public"."provider_profiles" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "provider_profiles_owner_write" ON "public"."provider_profiles" USING (("auth"."uid"() = "user_id"));



CREATE POLICY "provider_profiles_public_read" ON "public"."provider_profiles" FOR SELECT USING (true);



ALTER TABLE "public"."provider_services" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "provider_services_owner_write" ON "public"."provider_services" USING (("auth"."uid"() = "provider_id")) WITH CHECK (("auth"."uid"() = "provider_id"));



CREATE POLICY "provider_services_public_read" ON "public"."provider_services" FOR SELECT USING (true);



ALTER TABLE "public"."provider_skills" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "provider_skills_owner_write" ON "public"."provider_skills" USING (("auth"."uid"() = "provider_id"));



CREATE POLICY "provider_skills_read" ON "public"."provider_skills" FOR SELECT USING (true);



ALTER TABLE "public"."push_tokens" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "push_tokens_owner_delete" ON "public"."push_tokens" FOR DELETE USING (("user_id" = "auth"."uid"()));



CREATE POLICY "push_tokens_owner_read" ON "public"."push_tokens" FOR SELECT USING (("user_id" = "auth"."uid"()));



ALTER TABLE "public"."ratings" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "ratings_read" ON "public"."ratings" FOR SELECT TO "authenticated" USING (("auth"."uid"() = "from_user_id"));



ALTER TABLE "public"."reports" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "reports_insert" ON "public"."reports" FOR INSERT WITH CHECK (("auth"."uid"() = "reporter_id"));



CREATE POLICY "reports_reporter_read" ON "public"."reports" FOR SELECT USING (("auth"."uid"() = "reporter_id"));



ALTER TABLE "public"."service_requests" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."skills" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "skills_read" ON "public"."skills" FOR SELECT USING (true);



CREATE POLICY "sr_candidate_read" ON "public"."service_requests" FOR SELECT USING ((EXISTS ( SELECT 1
   FROM "public"."candidates" "c"
  WHERE (("c"."request_id" = "service_requests"."id") AND ("c"."provider_id" = "auth"."uid"())))));



CREATE POLICY "sr_owner_all" ON "public"."service_requests" USING (("auth"."uid"() = "requester_id"));



ALTER TABLE "public"."users" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "users_insert_own" ON "public"."users" FOR INSERT WITH CHECK (("auth"."uid"() = "id"));



CREATE POLICY "users_select_own" ON "public"."users" FOR SELECT USING (("auth"."uid"() = "id"));



CREATE POLICY "users_update_own" ON "public"."users" FOR UPDATE USING (("auth"."uid"() = "id"));



ALTER TABLE "public"."verifications" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "verifications_owner_insert" ON "public"."verifications" FOR INSERT WITH CHECK (("auth"."uid"() = "user_id"));



CREATE POLICY "verifications_owner_read" ON "public"."verifications" FOR SELECT USING (("auth"."uid"() = "user_id"));



CREATE POLICY "wallet_owner_read" ON "public"."wallets" FOR SELECT USING (("auth"."uid"() = "user_id"));



ALTER TABLE "public"."wallets" ENABLE ROW LEVEL SECURITY;




ALTER PUBLICATION "supabase_realtime" OWNER TO "postgres";


ALTER PUBLICATION "supabase_realtime" ADD TABLE ONLY "public"."agreements";



ALTER PUBLICATION "supabase_realtime" ADD TABLE ONLY "public"."conversations";



ALTER PUBLICATION "supabase_realtime" ADD TABLE ONLY "public"."ledger_entries";



ALTER PUBLICATION "supabase_realtime" ADD TABLE ONLY "public"."messages";



ALTER PUBLICATION "supabase_realtime" ADD TABLE ONLY "public"."notifications";



ALTER PUBLICATION "supabase_realtime" ADD TABLE ONLY "public"."wallets";









GRANT USAGE ON SCHEMA "public" TO "postgres";
GRANT USAGE ON SCHEMA "public" TO "anon";
GRANT USAGE ON SCHEMA "public" TO "authenticated";
GRANT USAGE ON SCHEMA "public" TO "service_role";

















































































































































































REVOKE ALL ON FUNCTION "private"."guard_app_error_log_insert"() FROM PUBLIC;



REVOKE ALL ON FUNCTION "private"."retire_stale_requests_on_new_request"() FROM PUBLIC;



REVOKE ALL ON FUNCTION "public"."_credit_wallet"("p_user" "uuid", "p_amount" numeric, "p_type" "public"."ledger_entry_type", "p_reference_type" "text", "p_reference_id" "uuid", "p_key" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."_credit_wallet"("p_user" "uuid", "p_amount" numeric, "p_type" "public"."ledger_entry_type", "p_reference_type" "text", "p_reference_id" "uuid", "p_key" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."_job_audit"("p_action" "text", "p_entity_type" "text", "p_entity_id" "uuid", "p_metadata" "jsonb") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."_job_audit"("p_action" "text", "p_entity_type" "text", "p_entity_id" "uuid", "p_metadata" "jsonb") TO "service_role";



REVOKE ALL ON FUNCTION "public"."_job_clean_note"("p_text" "text", "p_max" integer) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."_job_clean_note"("p_text" "text", "p_max" integer) TO "service_role";



REVOKE ALL ON FUNCTION "public"."_job_setting_int"("p_key" "text", "p_default" integer) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."_job_setting_int"("p_key" "text", "p_default" integer) TO "service_role";



GRANT ALL ON FUNCTION "public"."_like_escape"("p" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."_like_escape"("p" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."_like_escape"("p" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."_notify"("p_user" "uuid", "p_type" "text", "p_title" "text", "p_body" "text", "p_payload" "jsonb") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."_notify"("p_user" "uuid", "p_type" "text", "p_title" "text", "p_body" "text", "p_payload" "jsonb") TO "service_role";



REVOKE ALL ON FUNCTION "public"."_post_system_message"("p_conversation_id" "uuid", "p_sender" "uuid", "p_body" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."_post_system_message"("p_conversation_id" "uuid", "p_sender" "uuid", "p_body" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."_recompute_user_rating"("p_user" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."_recompute_user_rating"("p_user" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."_require_admin"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."_require_admin"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."_require_dashboard_operator"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."_require_dashboard_operator"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."_require_owner"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."_require_owner"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."admin_add_job_blocked_word"("p_word" "text", "p_whole_word" boolean) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."admin_add_job_blocked_word"("p_word" "text", "p_whole_word" boolean) TO "authenticated";
GRANT ALL ON FUNCTION "public"."admin_add_job_blocked_word"("p_word" "text", "p_whole_word" boolean) TO "service_role";



REVOKE ALL ON FUNCTION "public"."admin_adjust_wallet"("p_user" "uuid", "p_amount" numeric, "p_reason" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."admin_adjust_wallet"("p_user" "uuid", "p_amount" numeric, "p_reason" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."admin_adjust_wallet"("p_user" "uuid", "p_amount" numeric, "p_reason" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."admin_dashboard_stats"("p_days" integer, "p_stale_hours" integer, "p_include_owner" boolean) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."admin_dashboard_stats"("p_days" integer, "p_stale_hours" integer, "p_include_owner" boolean) TO "service_role";



REVOKE ALL ON FUNCTION "public"."admin_delete_job"("p_job_id" "uuid", "p_reason" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."admin_delete_job"("p_job_id" "uuid", "p_reason" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."admin_delete_job"("p_job_id" "uuid", "p_reason" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."admin_delete_job_ad"("p_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."admin_delete_job_ad"("p_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."admin_delete_job_ad"("p_id" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."admin_delete_job_blocked_word"("p_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."admin_delete_job_blocked_word"("p_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."admin_delete_job_blocked_word"("p_id" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."admin_delete_user"("p_user_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."admin_delete_user"("p_user_id" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."admin_find_users"("p_q" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."admin_find_users"("p_q" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."admin_find_users"("p_q" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."admin_force_complete_request"("p_request_id" "uuid", "p_reason" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."admin_force_complete_request"("p_request_id" "uuid", "p_reason" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."admin_force_complete_request"("p_request_id" "uuid", "p_reason" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."admin_get_jobs_settings"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."admin_get_jobs_settings"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."admin_get_jobs_settings"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."admin_get_report_case"("p_report_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."admin_get_report_case"("p_report_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."admin_get_report_case"("p_report_id" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."admin_get_request"("p_request_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."admin_get_request"("p_request_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."admin_get_request"("p_request_id" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."admin_get_user"("p_user" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."admin_get_user"("p_user" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."admin_get_user"("p_user" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."admin_jobs_stats"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."admin_jobs_stats"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."admin_jobs_stats"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."admin_list_admins"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."admin_list_admins"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."admin_list_admins"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."admin_list_job_ads"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."admin_list_job_ads"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."admin_list_job_ads"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."admin_list_job_blocked_words"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."admin_list_job_blocked_words"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."admin_list_job_blocked_words"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."admin_list_job_reports"("p_status" "text", "p_limit" integer, "p_offset" integer) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."admin_list_job_reports"("p_status" "text", "p_limit" integer, "p_offset" integer) TO "authenticated";
GRANT ALL ON FUNCTION "public"."admin_list_job_reports"("p_status" "text", "p_limit" integer, "p_offset" integer) TO "service_role";



REVOKE ALL ON FUNCTION "public"."admin_list_jobs"("p_status" "text", "p_q" "text", "p_limit" integer, "p_offset" integer) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."admin_list_jobs"("p_status" "text", "p_q" "text", "p_limit" integer, "p_offset" integer) TO "authenticated";
GRANT ALL ON FUNCTION "public"."admin_list_jobs"("p_status" "text", "p_q" "text", "p_limit" integer, "p_offset" integer) TO "service_role";



REVOKE ALL ON FUNCTION "public"."admin_list_ledger"("p_user" "uuid", "p_type" "text", "p_limit" integer, "p_offset" integer) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."admin_list_ledger"("p_user" "uuid", "p_type" "text", "p_limit" integer, "p_offset" integer) TO "authenticated";
GRANT ALL ON FUNCTION "public"."admin_list_ledger"("p_user" "uuid", "p_type" "text", "p_limit" integer, "p_offset" integer) TO "service_role";



REVOKE ALL ON FUNCTION "public"."admin_list_reports"("p_status" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."admin_list_reports"("p_status" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."admin_list_reports"("p_status" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."admin_list_requests"("p_state" "text", "p_q" "text", "p_limit" integer, "p_offset" integer) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."admin_list_requests"("p_state" "text", "p_q" "text", "p_limit" integer, "p_offset" integer) TO "authenticated";
GRANT ALL ON FUNCTION "public"."admin_list_requests"("p_state" "text", "p_q" "text", "p_limit" integer, "p_offset" integer) TO "service_role";



REVOKE ALL ON FUNCTION "public"."admin_resolve_job_report"("p_report_id" "uuid", "p_action" "text", "p_note" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."admin_resolve_job_report"("p_report_id" "uuid", "p_action" "text", "p_note" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."admin_resolve_job_report"("p_report_id" "uuid", "p_action" "text", "p_note" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."admin_resolve_report"("p_report_id" "uuid", "p_refund" boolean, "p_note" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."admin_resolve_report"("p_report_id" "uuid", "p_refund" boolean, "p_note" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."admin_resolve_report"("p_report_id" "uuid", "p_refund" boolean, "p_note" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."admin_services_stats"("p_days" integer, "p_region" "text", "p_area" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."admin_services_stats"("p_days" integer, "p_region" "text", "p_area" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."admin_set_admin_role"("p_user" "uuid", "p_role" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."admin_set_admin_role"("p_user" "uuid", "p_role" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."admin_set_admin_role"("p_user" "uuid", "p_role" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."admin_set_job_status"("p_job_id" "uuid", "p_status" "text", "p_reason" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."admin_set_job_status"("p_job_id" "uuid", "p_status" "text", "p_reason" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."admin_set_job_status"("p_job_id" "uuid", "p_status" "text", "p_reason" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."admin_set_jobs_settings"("p_enabled" boolean, "p_ad_every_n" integer, "p_max_active" integer, "p_expiry_days" integer, "p_report_threshold" integer) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."admin_set_jobs_settings"("p_enabled" boolean, "p_ad_every_n" integer, "p_max_active" integer, "p_expiry_days" integer, "p_report_threshold" integer) TO "authenticated";
GRANT ALL ON FUNCTION "public"."admin_set_jobs_settings"("p_enabled" boolean, "p_ad_every_n" integer, "p_max_active" integer, "p_expiry_days" integer, "p_report_threshold" integer) TO "service_role";



REVOKE ALL ON FUNCTION "public"."admin_stats_area_key"("p_text" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."admin_stats_area_key"("p_text" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."admin_stats_norm_text"("p_text" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."admin_stats_norm_text"("p_text" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."admin_stats_service_group"("p_name" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."admin_stats_service_group"("p_name" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."admin_topup_wallet"("p_user" "uuid", "p_amount" numeric, "p_reason" "text", "p_request_id" "uuid", "p_sham_cash_transaction_id" "text", "p_thank_you_message" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."admin_topup_wallet"("p_user" "uuid", "p_amount" numeric, "p_reason" "text", "p_request_id" "uuid", "p_sham_cash_transaction_id" "text", "p_thank_you_message" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."admin_topup_wallet"("p_user" "uuid", "p_amount" numeric, "p_reason" "text", "p_request_id" "uuid", "p_sham_cash_transaction_id" "text", "p_thank_you_message" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."admin_upsert_job_ad"("p_title" "text", "p_image_url" "text", "p_link_url" "text", "p_is_active" boolean, "p_starts_at" timestamp with time zone, "p_ends_at" timestamp with time zone, "p_priority" integer, "p_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."admin_upsert_job_ad"("p_title" "text", "p_image_url" "text", "p_link_url" "text", "p_is_active" boolean, "p_starts_at" timestamp with time zone, "p_ends_at" timestamp with time zone, "p_priority" integer, "p_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."admin_upsert_job_ad"("p_title" "text", "p_image_url" "text", "p_link_url" "text", "p_is_active" boolean, "p_starts_at" timestamp with time zone, "p_ends_at" timestamp with time zone, "p_priority" integer, "p_id" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."admin_wallet_summary"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."admin_wallet_summary"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."admin_wallet_summary"() TO "service_role";



GRANT SELECT,INSERT,DELETE,MAINTAIN,UPDATE ON TABLE "public"."agreements" TO "anon";
GRANT SELECT,INSERT,DELETE,MAINTAIN,UPDATE ON TABLE "public"."agreements" TO "authenticated";
GRANT ALL ON TABLE "public"."agreements" TO "service_role";



REVOKE ALL ON FUNCTION "public"."approve_agreement"("p_agreement_id" "uuid", "p_provider_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."approve_agreement"("p_agreement_id" "uuid", "p_provider_id" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."bound_provider_service_json"("p_structured_data" "jsonb", "p_description" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."bound_provider_service_json"("p_structured_data" "jsonb", "p_description" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."bound_text_array"("p_value" "jsonb", "p_max_items" integer, "p_max_len" integer) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."bound_text_array"("p_value" "jsonb", "p_max_items" integer, "p_max_len" integer) TO "service_role";



REVOKE ALL ON FUNCTION "public"."cancel_agreement"("p_agreement_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."cancel_agreement"("p_agreement_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."cancel_agreement"("p_agreement_id" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."claim_welcome_bonus"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."claim_welcome_bonus"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."claim_welcome_bonus"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."clear_expired_verification_file_urls"("p_user_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."clear_expired_verification_file_urls"("p_user_id" "uuid") TO "service_role";



GRANT SELECT,INSERT,DELETE,MAINTAIN,UPDATE ON TABLE "public"."service_requests" TO "anon";
GRANT SELECT,MAINTAIN ON TABLE "public"."service_requests" TO "authenticated";
GRANT ALL ON TABLE "public"."service_requests" TO "service_role";



GRANT INSERT("requester_id") ON TABLE "public"."service_requests" TO "authenticated";



GRANT INSERT("raw_text") ON TABLE "public"."service_requests" TO "authenticated";



GRANT INSERT("structured_data"),UPDATE("structured_data") ON TABLE "public"."service_requests" TO "authenticated";



GRANT INSERT("urgency") ON TABLE "public"."service_requests" TO "authenticated";



GRANT INSERT("region") ON TABLE "public"."service_requests" TO "authenticated";



GRANT INSERT("state") ON TABLE "public"."service_requests" TO "authenticated";



GRANT INSERT("needs_clarification"),UPDATE("needs_clarification") ON TABLE "public"."service_requests" TO "authenticated";



GRANT INSERT("clarification_question"),UPDATE("clarification_question") ON TABLE "public"."service_requests" TO "authenticated";



GRANT INSERT("ai_confidence"),UPDATE("ai_confidence") ON TABLE "public"."service_requests" TO "authenticated";



GRANT INSERT("service_area") ON TABLE "public"."service_requests" TO "authenticated";



GRANT INSERT("additional_info") ON TABLE "public"."service_requests" TO "authenticated";



REVOKE ALL ON FUNCTION "public"."complete_request"("p_request_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."complete_request"("p_request_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."complete_request"("p_request_id" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."consume_ai_rate_limit"("p_user_id" "uuid", "p_bucket" "text", "p_per_minute" integer, "p_per_day" integer) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."consume_ai_rate_limit"("p_user_id" "uuid", "p_bucket" "text", "p_per_minute" integer, "p_per_day" integer) TO "service_role";



REVOKE ALL ON FUNCTION "public"."consume_match_rate_limit"("p_user_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."consume_match_rate_limit"("p_user_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."contains_phone_number"("p_text" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."contains_phone_number"("p_text" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."contains_phone_number"("p_text" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."create_agreement"("p_request_id" "uuid", "p_conversation_id" "uuid", "p_requester_id" "uuid", "p_provider_id" "uuid", "p_price" numeric, "p_price_source" "text", "p_commission" numeric) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."create_agreement"("p_request_id" "uuid", "p_conversation_id" "uuid", "p_requester_id" "uuid", "p_provider_id" "uuid", "p_price" numeric, "p_price_source" "text", "p_commission" numeric) TO "service_role";



REVOKE ALL ON FUNCTION "public"."create_wallet_for_new_user"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."create_wallet_for_new_user"() TO "service_role";



GRANT ALL ON FUNCTION "public"."current_user_is_active"() TO "anon";
GRANT ALL ON FUNCTION "public"."current_user_is_active"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."current_user_is_active"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."decide_verification"("p_id" "uuid", "p_decision" "text", "p_reason" "text", "p_admin" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."decide_verification"("p_id" "uuid", "p_decision" "text", "p_reason" "text", "p_admin" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."delete_my_account"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."delete_my_account"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."delete_my_account"() TO "service_role";



GRANT ALL ON FUNCTION "public"."enforce_conversation_limit"() TO "anon";
GRANT ALL ON FUNCTION "public"."enforce_conversation_limit"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."enforce_conversation_limit"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."enforce_provider_service_limit"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."enforce_provider_service_limit"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."expire_pending_agreements"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."expire_pending_agreements"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."finalize_overdue_requests"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."finalize_overdue_requests"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."force_initial_request_state"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."force_initial_request_state"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."get_conversation_agreement"("p_conversation_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."get_conversation_agreement"("p_conversation_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."get_conversation_agreement"("p_conversation_id" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."get_conversation_rating_status"("p_conversation_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."get_conversation_rating_status"("p_conversation_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."get_conversation_rating_status"("p_conversation_id" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."get_conversation_write_status"("p_conversation_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."get_conversation_write_status"("p_conversation_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."get_conversation_write_status"("p_conversation_id" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."get_counterparty_rating"("p_conversation_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."get_counterparty_rating"("p_conversation_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."get_counterparty_rating"("p_conversation_id" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."get_counterparty_verification"("p_conversation_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."get_counterparty_verification"("p_conversation_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."get_counterparty_verification"("p_conversation_id" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."get_home_feed"("p_limit" integer) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."get_home_feed"("p_limit" integer) TO "authenticated";
GRANT ALL ON FUNCTION "public"."get_home_feed"("p_limit" integer) TO "service_role";



REVOKE ALL ON FUNCTION "public"."get_job_contact"("p_job_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."get_job_contact"("p_job_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."get_job_contact"("p_job_id" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."get_my_blocked_users"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."get_my_blocked_users"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."get_my_blocked_users"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."get_my_conversations"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."get_my_conversations"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."get_my_conversations"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."get_my_order_history"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."get_my_order_history"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."get_my_order_history"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."get_my_order_history_v2"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."get_my_order_history_v2"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."get_my_order_history_v2"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."get_my_provider_jobs"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."get_my_provider_jobs"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."get_my_provider_jobs"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."get_phone_share_status"("p_conversation_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."get_phone_share_status"("p_conversation_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."get_phone_share_status"("p_conversation_id" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."get_provider_candidates"("p_request_id" "uuid", "p_limit" integer) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."get_provider_candidates"("p_request_id" "uuid", "p_limit" integer) TO "authenticated";
GRANT ALL ON FUNCTION "public"."get_provider_candidates"("p_request_id" "uuid", "p_limit" integer) TO "service_role";



REVOKE ALL ON FUNCTION "public"."get_push_secret"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."get_push_secret"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."get_push_targets"("p_notification_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."get_push_targets"("p_notification_id" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."get_request_candidates"("p_request_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."get_request_candidates"("p_request_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."get_request_candidates"("p_request_id" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."get_verification_cleanup_secret"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."get_verification_cleanup_secret"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."guard_display_name_write"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."guard_display_name_write"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."is_blocked_between"("p_a" "uuid", "p_b" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."is_blocked_between"("p_a" "uuid", "p_b" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."is_blocked_between"("p_a" "uuid", "p_b" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."is_candidate_for_request"("p_request_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."is_candidate_for_request"("p_request_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."is_candidate_for_request"("p_request_id" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."job_ad_event"("p_ad_id" "uuid", "p_event" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."job_ad_event"("p_ad_id" "uuid", "p_event" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."job_ad_event"("p_ad_id" "uuid", "p_event" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."job_normalize_text"("p_text" "text", "p_keep_spaces" boolean) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."job_normalize_text"("p_text" "text", "p_keep_spaces" boolean) TO "service_role";



REVOKE ALL ON FUNCTION "public"."job_posts_before_write"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."job_posts_before_write"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."job_reports_after_insert"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."job_reports_after_insert"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."job_text_is_blocked"("p_text" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."job_text_is_blocked"("p_text" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."jsonb_place_texts"("j" "jsonb") TO "anon";
GRANT ALL ON FUNCTION "public"."jsonb_place_texts"("j" "jsonb") TO "authenticated";
GRANT ALL ON FUNCTION "public"."jsonb_place_texts"("j" "jsonb") TO "service_role";



GRANT ALL ON FUNCTION "public"."jsonb_text_list"("j" "jsonb") TO "anon";
GRANT ALL ON FUNCTION "public"."jsonb_text_list"("j" "jsonb") TO "authenticated";
GRANT ALL ON FUNCTION "public"."jsonb_text_list"("j" "jsonb") TO "service_role";



REVOKE ALL ON FUNCTION "public"."mark_all_my_messages_delivered"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."mark_all_my_messages_delivered"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."mark_all_my_messages_delivered"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."mark_messages_delivered"("p_conversation_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."mark_messages_delivered"("p_conversation_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."mark_messages_delivered"("p_conversation_id" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."mark_messages_read"("p_conversation_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."mark_messages_read"("p_conversation_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."mark_messages_read"("p_conversation_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."norm_ar"("p" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."norm_ar"("p" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."norm_ar"("p" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."norm_region"("p" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."norm_region"("p" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."norm_region"("p" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."normalize_phone_text"("p_text" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."normalize_phone_text"("p_text" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."normalize_phone_text"("p_text" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."normalize_syrian_phone"("p_phone" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."normalize_syrian_phone"("p_phone" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."normalize_syrian_phone"("p_phone" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."notify_on_agreement_change"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."notify_on_agreement_change"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."notify_on_new_message"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."notify_on_new_message"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."notify_on_request_completed"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."notify_on_request_completed"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."open_conversation"("p_request_id" "uuid", "p_provider_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."open_conversation"("p_request_id" "uuid", "p_provider_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."open_conversation"("p_request_id" "uuid", "p_provider_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."prevent_user_self_changing_privileged_fields"() TO "anon";
GRANT ALL ON FUNCTION "public"."prevent_user_self_changing_privileged_fields"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."prevent_user_self_changing_privileged_fields"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."protect_user_topup_code"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."protect_user_topup_code"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."provider_finish_service"("p_request_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."provider_finish_service"("p_request_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."provider_finish_service"("p_request_id" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."push_on_notification"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."push_on_notification"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."ratings_refresh_user_rating"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."ratings_refresh_user_rating"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."refund_ai_daily_rate_limit"("p_user_id" "uuid", "p_bucket" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."refund_ai_daily_rate_limit"("p_user_id" "uuid", "p_bucket" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."region_matches"("a" "text", "b" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."region_matches"("a" "text", "b" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."region_matches"("a" "text", "b" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."register_push_token"("p_token" "text", "p_platform" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."register_push_token"("p_token" "text", "p_platform" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."register_push_token"("p_token" "text", "p_platform" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."reject_agreement"("p_agreement_id" "uuid", "p_provider_id" "uuid", "p_reason" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."reject_agreement"("p_agreement_id" "uuid", "p_provider_id" "uuid", "p_reason" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."reject_agreement_without_price"() TO "anon";
GRANT ALL ON FUNCTION "public"."reject_agreement_without_price"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."reject_agreement_without_price"() TO "service_role";



GRANT ALL ON FUNCTION "public"."reject_phone_numbers_in_chat_message"() TO "anon";
GRANT ALL ON FUNCTION "public"."reject_phone_numbers_in_chat_message"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."reject_phone_numbers_in_chat_message"() TO "service_role";



GRANT ALL ON FUNCTION "public"."reject_phone_numbers_in_text_columns"() TO "anon";
GRANT ALL ON FUNCTION "public"."reject_phone_numbers_in_text_columns"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."reject_phone_numbers_in_text_columns"() TO "service_role";



GRANT ALL ON FUNCTION "public"."reject_suspended_user_writes"() TO "anon";
GRANT ALL ON FUNCTION "public"."reject_suspended_user_writes"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."reject_suspended_user_writes"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."remove_push_tokens"("p_tokens" "text"[]) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."remove_push_tokens"("p_tokens" "text"[]) TO "service_role";



GRANT SELECT,INSERT,DELETE,MAINTAIN,UPDATE ON TABLE "public"."reports" TO "anon";
GRANT SELECT,INSERT,DELETE,MAINTAIN,UPDATE ON TABLE "public"."reports" TO "authenticated";
GRANT ALL ON TABLE "public"."reports" TO "service_role";



REVOKE ALL ON FUNCTION "public"."report_non_execution"("p_request_id" "uuid", "p_reason" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."report_non_execution"("p_request_id" "uuid", "p_reason" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."report_problem"("p_request_id" "uuid", "p_details" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."report_problem"("p_request_id" "uuid", "p_details" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."report_problem"("p_request_id" "uuid", "p_details" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."request_agreement"("p_conversation_id" "uuid", "p_price" numeric) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."request_agreement"("p_conversation_id" "uuid", "p_price" numeric) TO "authenticated";
GRANT ALL ON FUNCTION "public"."request_agreement"("p_conversation_id" "uuid", "p_price" numeric) TO "service_role";



REVOKE ALL ON FUNCTION "public"."request_counterparty_verification"("p_conversation_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."request_counterparty_verification"("p_conversation_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."request_counterparty_verification"("p_conversation_id" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."request_test_topup"("p_amount" numeric) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."request_test_topup"("p_amount" numeric) TO "authenticated";
GRANT ALL ON FUNCTION "public"."request_test_topup"("p_amount" numeric) TO "service_role";



REVOKE ALL ON FUNCTION "public"."respond_agreement"("p_agreement_id" "uuid", "p_approve" boolean, "p_reason" "text", "p_share_phone" boolean) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."respond_agreement"("p_agreement_id" "uuid", "p_approve" boolean, "p_reason" "text", "p_share_phone" boolean) TO "authenticated";
GRANT ALL ON FUNCTION "public"."respond_agreement"("p_agreement_id" "uuid", "p_approve" boolean, "p_reason" "text", "p_share_phone" boolean) TO "service_role";



REVOKE ALL ON FUNCTION "public"."rls_auto_enable"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."rls_auto_enable"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."set_my_display_name"("p_display_name" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."set_my_display_name"("p_display_name" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."set_my_display_name"("p_display_name" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."set_my_phone"("p_phone" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."set_my_phone"("p_phone" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."set_my_phone"("p_phone" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."set_updated_at"() TO "anon";
GRANT ALL ON FUNCTION "public"."set_updated_at"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."set_updated_at"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."share_my_phone"("p_conversation_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."share_my_phone"("p_conversation_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."share_my_phone"("p_conversation_id" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."skip_my_display_name_prompt"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."skip_my_display_name_prompt"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."skip_my_display_name_prompt"() TO "service_role";



GRANT SELECT,INSERT,DELETE,MAINTAIN,UPDATE ON TABLE "public"."ratings" TO "anon";
GRANT SELECT,DELETE,MAINTAIN,UPDATE ON TABLE "public"."ratings" TO "authenticated";
GRANT ALL ON TABLE "public"."ratings" TO "service_role";



REVOKE ALL ON FUNCTION "public"."submit_rating"("p_request_id" "uuid", "p_score" integer, "p_comment" "text", "p_tags" "text"[]) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."submit_rating"("p_request_id" "uuid", "p_score" integer, "p_comment" "text", "p_tags" "text"[]) TO "authenticated";
GRANT ALL ON FUNCTION "public"."submit_rating"("p_request_id" "uuid", "p_score" integer, "p_comment" "text", "p_tags" "text"[]) TO "service_role";



REVOKE ALL ON FUNCTION "public"."touch_conversation_on_message"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."touch_conversation_on_message"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."unarchive_conversation_recipient_after_message"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."unarchive_conversation_recipient_after_message"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."unregister_push_token"("p_token" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."unregister_push_token"("p_token" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."unregister_push_token"("p_token" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."users_normalize_phone"() TO "anon";
GRANT ALL ON FUNCTION "public"."users_normalize_phone"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."users_normalize_phone"() TO "service_role";
























GRANT ALL ON TABLE "public"."app_error_log" TO "service_role";



GRANT INSERT("operation") ON TABLE "public"."app_error_log" TO "authenticated";



GRANT INSERT("error_code") ON TABLE "public"."app_error_log" TO "authenticated";



GRANT INSERT("http_status") ON TABLE "public"."app_error_log" TO "authenticated";



GRANT INSERT("attempt_count") ON TABLE "public"."app_error_log" TO "authenticated";



GRANT INSERT("platform") ON TABLE "public"."app_error_log" TO "authenticated";



GRANT ALL ON SEQUENCE "public"."app_error_log_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."app_error_log_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."app_error_log_id_seq" TO "service_role";



GRANT SELECT,INSERT,DELETE,MAINTAIN,UPDATE ON TABLE "public"."app_settings" TO "anon";
GRANT SELECT,INSERT,DELETE,MAINTAIN,UPDATE ON TABLE "public"."app_settings" TO "authenticated";
GRANT ALL ON TABLE "public"."app_settings" TO "service_role";



GRANT SELECT,INSERT,DELETE,MAINTAIN,UPDATE ON TABLE "public"."audit_log" TO "anon";
GRANT SELECT,INSERT,DELETE,MAINTAIN,UPDATE ON TABLE "public"."audit_log" TO "authenticated";
GRANT ALL ON TABLE "public"."audit_log" TO "service_role";



GRANT SELECT,INSERT,DELETE,MAINTAIN,UPDATE ON TABLE "public"."blocks" TO "anon";
GRANT SELECT,INSERT,DELETE,MAINTAIN,UPDATE ON TABLE "public"."blocks" TO "authenticated";
GRANT ALL ON TABLE "public"."blocks" TO "service_role";



GRANT SELECT,MAINTAIN ON TABLE "public"."candidates" TO "anon";
GRANT SELECT,MAINTAIN ON TABLE "public"."candidates" TO "authenticated";
GRANT ALL ON TABLE "public"."candidates" TO "service_role";



GRANT ALL ON TABLE "public"."conversation_user_archives" TO "anon";
GRANT ALL ON TABLE "public"."conversation_user_archives" TO "authenticated";
GRANT ALL ON TABLE "public"."conversation_user_archives" TO "service_role";



GRANT SELECT,INSERT,DELETE,MAINTAIN,UPDATE ON TABLE "public"."conversations" TO "anon";
GRANT SELECT,DELETE,MAINTAIN ON TABLE "public"."conversations" TO "authenticated";
GRANT ALL ON TABLE "public"."conversations" TO "service_role";



GRANT ALL ON TABLE "public"."job_ads" TO "service_role";



GRANT SELECT("id") ON TABLE "public"."job_ads" TO "authenticated";



GRANT SELECT("title") ON TABLE "public"."job_ads" TO "authenticated";



GRANT SELECT("image_url") ON TABLE "public"."job_ads" TO "authenticated";



GRANT SELECT("link_url") ON TABLE "public"."job_ads" TO "authenticated";



GRANT SELECT("priority") ON TABLE "public"."job_ads" TO "authenticated";



GRANT ALL ON TABLE "public"."job_blocked_words" TO "service_role";



GRANT ALL ON TABLE "public"."job_posts" TO "service_role";
GRANT DELETE ON TABLE "public"."job_posts" TO "authenticated";



GRANT SELECT("id") ON TABLE "public"."job_posts" TO "authenticated";



GRANT SELECT("user_id"),INSERT("user_id") ON TABLE "public"."job_posts" TO "authenticated";



GRANT SELECT("title"),INSERT("title"),UPDATE("title") ON TABLE "public"."job_posts" TO "authenticated";



GRANT SELECT("description"),INSERT("description"),UPDATE("description") ON TABLE "public"."job_posts" TO "authenticated";



GRANT SELECT("region"),INSERT("region"),UPDATE("region") ON TABLE "public"."job_posts" TO "authenticated";



GRANT SELECT("area"),INSERT("area"),UPDATE("area") ON TABLE "public"."job_posts" TO "authenticated";



GRANT SELECT("skills"),INSERT("skills"),UPDATE("skills") ON TABLE "public"."job_posts" TO "authenticated";



GRANT SELECT("job_type"),INSERT("job_type"),UPDATE("job_type") ON TABLE "public"."job_posts" TO "authenticated";



GRANT SELECT("salary_text"),INSERT("salary_text"),UPDATE("salary_text") ON TABLE "public"."job_posts" TO "authenticated";



GRANT SELECT("contact_type"),INSERT("contact_type"),UPDATE("contact_type") ON TABLE "public"."job_posts" TO "authenticated";



GRANT INSERT("contact_value"),UPDATE("contact_value") ON TABLE "public"."job_posts" TO "authenticated";



GRANT SELECT("status"),UPDATE("status") ON TABLE "public"."job_posts" TO "authenticated";



GRANT SELECT("expires_at") ON TABLE "public"."job_posts" TO "authenticated";



GRANT SELECT("created_at") ON TABLE "public"."job_posts" TO "authenticated";



GRANT SELECT("updated_at") ON TABLE "public"."job_posts" TO "authenticated";



GRANT ALL ON TABLE "public"."job_reports" TO "service_role";



GRANT SELECT("id") ON TABLE "public"."job_reports" TO "authenticated";



GRANT SELECT("job_id"),INSERT("job_id") ON TABLE "public"."job_reports" TO "authenticated";



GRANT INSERT("reporter_id") ON TABLE "public"."job_reports" TO "authenticated";



GRANT SELECT("reason"),INSERT("reason") ON TABLE "public"."job_reports" TO "authenticated";



GRANT INSERT("details") ON TABLE "public"."job_reports" TO "authenticated";



GRANT SELECT("status") ON TABLE "public"."job_reports" TO "authenticated";



GRANT SELECT("created_at") ON TABLE "public"."job_reports" TO "authenticated";



GRANT SELECT,INSERT,DELETE,MAINTAIN,UPDATE ON TABLE "public"."ledger_entries" TO "anon";
GRANT SELECT,INSERT,DELETE,MAINTAIN,UPDATE ON TABLE "public"."ledger_entries" TO "authenticated";
GRANT ALL ON TABLE "public"."ledger_entries" TO "service_role";



GRANT SELECT,INSERT,DELETE,MAINTAIN,UPDATE ON TABLE "public"."messages" TO "anon";
GRANT SELECT,DELETE,MAINTAIN,UPDATE ON TABLE "public"."messages" TO "authenticated";
GRANT ALL ON TABLE "public"."messages" TO "service_role";



GRANT INSERT("conversation_id") ON TABLE "public"."messages" TO "authenticated";



GRANT INSERT("sender_id") ON TABLE "public"."messages" TO "authenticated";



GRANT INSERT("body") ON TABLE "public"."messages" TO "authenticated";



GRANT INSERT("client_dedupe_key") ON TABLE "public"."messages" TO "authenticated";



GRANT SELECT,INSERT,DELETE,MAINTAIN,UPDATE ON TABLE "public"."notifications" TO "anon";
GRANT SELECT,DELETE,MAINTAIN ON TABLE "public"."notifications" TO "authenticated";
GRANT ALL ON TABLE "public"."notifications" TO "service_role";



GRANT UPDATE("read_at") ON TABLE "public"."notifications" TO "authenticated";



GRANT UPDATE("expires_at") ON TABLE "public"."notifications" TO "authenticated";



GRANT ALL ON TABLE "public"."phone_shares" TO "anon";
GRANT ALL ON TABLE "public"."phone_shares" TO "authenticated";
GRANT ALL ON TABLE "public"."phone_shares" TO "service_role";



GRANT SELECT,INSERT,DELETE,MAINTAIN,UPDATE ON TABLE "public"."provider_profiles" TO "anon";
GRANT SELECT,DELETE,MAINTAIN ON TABLE "public"."provider_profiles" TO "authenticated";
GRANT ALL ON TABLE "public"."provider_profiles" TO "service_role";



GRANT INSERT("user_id") ON TABLE "public"."provider_profiles" TO "authenticated";



GRANT INSERT("bio"),UPDATE("bio") ON TABLE "public"."provider_profiles" TO "authenticated";



GRANT INSERT("is_available"),UPDATE("is_available") ON TABLE "public"."provider_profiles" TO "authenticated";



GRANT SELECT,INSERT,DELETE,MAINTAIN,UPDATE ON TABLE "public"."provider_services" TO "anon";
GRANT SELECT,INSERT,DELETE,MAINTAIN,UPDATE ON TABLE "public"."provider_services" TO "authenticated";
GRANT ALL ON TABLE "public"."provider_services" TO "service_role";



GRANT SELECT,INSERT,DELETE,MAINTAIN,UPDATE ON TABLE "public"."provider_skills" TO "anon";
GRANT SELECT,INSERT,DELETE,MAINTAIN,UPDATE ON TABLE "public"."provider_skills" TO "authenticated";
GRANT ALL ON TABLE "public"."provider_skills" TO "service_role";



GRANT ALL ON TABLE "public"."push_tokens" TO "service_role";
GRANT SELECT,DELETE ON TABLE "public"."push_tokens" TO "authenticated";



GRANT SELECT,INSERT,DELETE,MAINTAIN,UPDATE ON TABLE "public"."skills" TO "anon";
GRANT SELECT,INSERT,DELETE,MAINTAIN,UPDATE ON TABLE "public"."skills" TO "authenticated";
GRANT ALL ON TABLE "public"."skills" TO "service_role";



GRANT SELECT,INSERT,DELETE,MAINTAIN,UPDATE ON TABLE "public"."users" TO "anon";
GRANT SELECT,DELETE,MAINTAIN ON TABLE "public"."users" TO "authenticated";
GRANT ALL ON TABLE "public"."users" TO "service_role";



GRANT INSERT("id") ON TABLE "public"."users" TO "authenticated";



GRANT INSERT("full_name"),UPDATE("full_name") ON TABLE "public"."users" TO "authenticated";



GRANT INSERT("phone"),UPDATE("phone") ON TABLE "public"."users" TO "authenticated";



GRANT INSERT("region"),UPDATE("region") ON TABLE "public"."users" TO "authenticated";



GRANT INSERT("avatar_url"),UPDATE("avatar_url") ON TABLE "public"."users" TO "authenticated";



GRANT INSERT("is_provider"),UPDATE("is_provider") ON TABLE "public"."users" TO "authenticated";



GRANT SELECT,DELETE,MAINTAIN,UPDATE ON TABLE "public"."verifications" TO "anon";
GRANT SELECT,DELETE,MAINTAIN,UPDATE ON TABLE "public"."verifications" TO "authenticated";
GRANT ALL ON TABLE "public"."verifications" TO "service_role";



GRANT INSERT("user_id") ON TABLE "public"."verifications" TO "authenticated";



GRANT INSERT("id_document_url") ON TABLE "public"."verifications" TO "authenticated";



GRANT INSERT("selfie_url") ON TABLE "public"."verifications" TO "authenticated";



GRANT SELECT,INSERT,DELETE,MAINTAIN,UPDATE ON TABLE "public"."wallets" TO "anon";
GRANT SELECT,DELETE,MAINTAIN ON TABLE "public"."wallets" TO "authenticated";
GRANT ALL ON TABLE "public"."wallets" TO "service_role";









ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON SEQUENCES TO "postgres";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON SEQUENCES TO "anon";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON SEQUENCES TO "authenticated";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON SEQUENCES TO "service_role";






ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON FUNCTIONS TO "postgres";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON FUNCTIONS TO "anon";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON FUNCTIONS TO "authenticated";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON FUNCTIONS TO "service_role";






ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON TABLES TO "postgres";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON TABLES TO "anon";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON TABLES TO "authenticated";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON TABLES TO "service_role";



































