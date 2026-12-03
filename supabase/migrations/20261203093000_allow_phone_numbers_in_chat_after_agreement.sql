-- v2: phone numbers are allowed in a chat only after the agreement is approved
-- (state = 'active', which is when approve_agreement deducts the commission).
-- Before that, the existing guard keeps rejecting phone numbers (protects the commission flow).
--
-- Applied and tested on the test project (sho-bdk-test) on 2026-12-03.
-- Safe to re-run: every statement is CREATE OR REPLACE / idempotent.
-- Do NOT `supabase db push` this repository to production; apply this file deliberately,
-- after a verified backup.

-- 1) Is a phone number allowed in this conversation? Yes only if an active agreement exists.
create or replace function public.phone_numbers_allowed_in_conversation(p_conversation_id uuid)
returns boolean
language sql
stable
security definer
set search_path to 'public', 'pg_temp'
as $$
  select exists (
    select 1
      from public.agreements a
     where a.conversation_id = p_conversation_id
       and a.state = 'active'
       and (auth.uid() is null or a.requester_id = auth.uid() or a.provider_id = auth.uid())
  );
$$;

revoke all on function public.phone_numbers_allowed_in_conversation(uuid) from public, anon;
grant execute on function public.phone_numbers_allowed_in_conversation(uuid) to authenticated, service_role;

-- 2) Chat guard: reject a phone number only when it is not allowed in this conversation.
create or replace function public.reject_phone_numbers_in_chat_message()
returns trigger
language plpgsql
set search_path to 'public'
as $function$
begin
  if coalesce(new.message_type, 'text') <> 'text' then
    if current_user in ('postgres', 'service_role', 'supabase_admin') then
      return new;
    end if;
    raise exception 'INVALID_MESSAGE_TYPE'
      using errcode = '23514',
            detail = 'Clients may only send text chat messages.';
  end if;

  if public.contains_phone_number(new.body)
     and not public.phone_numbers_allowed_in_conversation(new.conversation_id) then
    raise exception 'PHONE_NUMBER_NOT_ALLOWED'
      using errcode = '23514',
            detail = 'Phone numbers are allowed in chat only after the agreement is approved and the commission is deducted.';
  end if;

  return new;
end;
$function$;

-- 3) Second system message when the agreement becomes active (after the commission is deducted).
create or replace function public.respond_agreement(p_agreement_id uuid, p_approve boolean, p_reason text default null::text, p_share_phone boolean default false)
returns agreements
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $function$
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
      perform public._post_system_message(
        v_after.conversation_id, v_uid, 'تم خصم العمولة. يمكنكما الآن تبادل أرقام الهواتف داخل المحادثة.'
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
$function$;

-- 4) Write status also tells the app whether phone numbers are allowed in this conversation.
create or replace function public.get_conversation_write_status(p_conversation_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'public', 'pg_temp'
as $function$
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

  return jsonb_build_object(
    'writable', true,
    'reason', null,
    'other_user_id', v_other,
    'phone_numbers_allowed', public.phone_numbers_allowed_in_conversation(p_conversation_id)
  );
end;
$function$;
