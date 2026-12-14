-- "تواصل معي" = إبداء اهتمام: مقدم الخدمة يصير مرشحاً عند صاحب الطلب (جدول candidates)
-- وصاحب الطلب يوصله إشعار مجمّع. المحادثة والاتفاق والعمولة تبقى على مسارها الحالي.
create or replace function public.express_interest(p_request_id uuid)
returns jsonb
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $function$
declare
  v_uid uuid := auth.uid();
  v_req public.service_requests;
  v_commission_max numeric;
  v_rank integer;
  v_cid uuid;
  v_count integer;
  v_existing uuid;
  v_title text;
  v_body text;
begin
  if v_uid is null then
    raise exception 'NOT_AUTHENTICATED' using errcode = '28000';
  end if;
  if not public.current_user_is_active() then
    raise exception 'ACCOUNT_INACTIVE' using errcode = '42501';
  end if;

  select * into v_req from public.service_requests where id = p_request_id;
  if not found
     or v_req.state not in ('submitted', 'matching', 'candidates_ready', 'negotiating')
     or exists (
       select 1 from public.blocks b
        where (b.blocker_id = v_uid and b.blocked_id = v_req.requester_id)
           or (b.blocker_id = v_req.requester_id and b.blocked_id = v_uid)
     ) then
    raise exception 'REQUEST_UNAVAILABLE' using errcode = 'P0002';
  end if;

  if v_req.requester_id = v_uid then
    raise exception 'CANNOT_INTEREST_OWN_REQUEST' using errcode = 'P0001';
  end if;

  if not exists (select 1 from public.provider_profiles pp where pp.user_id = v_uid and pp.is_available = true)
     or not exists (select 1 from public.provider_services ps where ps.provider_id = v_uid and ps.is_active = true) then
    raise exception 'NOT_AN_AVAILABLE_PROVIDER' using errcode = 'P0001';
  end if;

  v_commission_max := coalesce((select (value)::text::numeric from public.app_settings where key = 'commission_max'), 50);
  if coalesce((select w.available_balance from public.wallets w where w.user_id = v_uid), 0) < v_commission_max then
    raise exception 'INSUFFICIENT_BALANCE' using errcode = 'P0001';
  end if;

  select coalesce(max(c.rank), 0) + 1 into v_rank from public.candidates c where c.request_id = p_request_id;

  -- إن كان مقدم الخدمة مرشحاً أصلاً (من المطابقة الذكية) نكتفي بتسجيل اهتمامه على صفه.
  -- شرط where يمنع التكرار (ضغطتين متتاليتين = إشعار واحد).
  insert into public.candidates (request_id, provider_id, rank, match_score, match_metadata)
  values (p_request_id, v_uid, v_rank, null,
          jsonb_build_object('source', 'express_interest', 'interested_at', now()))
  on conflict (request_id, provider_id) do update
    set match_metadata = coalesce(public.candidates.match_metadata, '{}'::jsonb)
                         || jsonb_build_object('interested_at', now())
    where (public.candidates.match_metadata ->> 'interested_at') is null
  returning id into v_cid;

  if v_cid is null then
    return jsonb_build_object('status', 'already_sent');
  end if;

  select count(*) into v_count
    from public.candidates c
   where c.request_id = p_request_id and c.match_metadata ? 'interested_at';

  v_title := case when v_count > 1 then v_count::text || ' أشخاص مهتمون بطلبك' else 'شخص مهتم بطلبك' end;
  v_body := 'أبدى مقدّم خدمة اهتمامه بطلبك. افتح قائمة المرشحين لتتواصل معه.';

  -- إشعار واحد مجمّع لكل طلب (نحدّث العدد بدل إشعار جديد لكل شخص).
  select n.id into v_existing
    from public.notifications n
   where n.user_id = v_req.requester_id
     and n.type = 'request_interest'
     and n.read_at is null
     and n.expires_at > now()
     and n.payload ->> 'request_id' = p_request_id::text
   order by n.created_at desc
   limit 1;

  if v_existing is not null then
    update public.notifications
       set payload = payload || jsonb_build_object('count', v_count, 'title', v_title, 'body', v_body),
           created_at = now()
     where id = v_existing;
  else
    perform public._notify(
      v_req.requester_id, 'request_interest', v_title, v_body,
      jsonb_build_object(
        'request_id', p_request_id,
        'reference_id', p_request_id,
        'route', '/orders/candidates?request_id=' || p_request_id::text,
        'count', v_count
      )
    );
  end if;

  return jsonb_build_object('status', 'sent');
end;
$function$;

revoke all on function public.express_interest(uuid) from public, anon;
grant execute on function public.express_interest(uuid) to authenticated, service_role;
