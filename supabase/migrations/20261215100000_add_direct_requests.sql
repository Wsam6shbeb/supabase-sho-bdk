-- ===============================================================
-- الطلب المباشر (Direct request) — طُبّق على قاعدة الاختبار فقط، ولم يُطبَّق على الإنتاج.
--
-- الفكرة: زر "تواصل معي" على بطاقة خدمة معروضة يستدعي start_direct_conversation(service_id).
-- الدالة تنشئ للزبون طلباً عادياً موجّهاً لهذا المقدّم بالذات (معلَّماً is_direct = true)،
-- تضع المقدّم مرشحاً عليه، وتفتح المحادثة عبر open_conversation الحالية.
-- بعدها المحادثة والاتفاق والعمولة والخصم تمشي على مسارها الحالي بدون أي تغيير.
-- الطلب المباشر لا يُبحث له عن مرشحين آخرين (لا يمرّ على المطابقة) ويُخفى من الفيد.
--
-- قاعدة إعادة استخدام المحادثة (المعتمدة):
--   نرجع لمحادثة قديمة فقط إذا كانت (مفتوحة) و(لنفس الخدمة بالضبط: نفس service_id)
--   و(الخدمة لم تنتهِ: الطلب مفتوح ولم يُعلِن المقدّم إنهاء الخدمة).
--   - منتهية باتفاق (أُنجزت، أو بانتظار التقييم) / مغلقة دون اتفاق => محادثة جديدة
--   - مفتوحة لكن لخدمة مختلفة                                         => محادثة جديدة
--   - مفتوحة ولنفس الخدمة (تفاوض / اتفاق معلّق / اتفاق فعّال جارٍ)    => نفس المحادثة القديمة
--   تمييز الخدمة: معرّف الخدمة محفوظ على الطلب المباشر (structured_data.provider_service_id)،
--   والمحادثات التي أنشأتها المطابقة العادية ليس لها خدمة محددة فلا يُعاد استخدامها هنا.
--   ملاحظة: بعد إنهاء الخدمة تبقى المحادثة القديمة بحالة active في النظام الحالي (سلوك قائم)،
--   لذلك لا نعتمد على حالة المحادثة وحدها بل على حالة الطلب أيضاً.
--
-- ما يلمسه هذا الملف (كله إضافات صغيرة، لا حذف ولا تغيير بالسلوك الحالي):
--  1) عمود is_direct على service_requests (افتراضي false، فكل الطلبات القديمة لا تتأثر).
--  2) تريغر يمنع العميل (authenticated/anon) من كتابة is_direct بنفسه؛ فقط الدوال الداخلية.
--     (صلاحيات الأعمدة الحالية تمنعه أصلاً من الكتابة؛ التريغر طبقة حماية ثانية.)
--  3) private.retire_stale_requests_on_new_request: الطلب المباشر لا يلغي طلبات الزبون الأخرى
--     ولا تُلغى به. بدون هذا التعديل كان كل "تواصل معي" جديد يغلق محادثات الزبون السابقة.
--  4) get_home_feed (الفيد القديم للنسخة المنشورة) و get_home_cards: استبعاد الطلبات المباشرة.
--  5) الدالة الجديدة start_direct_conversation.
-- الإحصائيات في ملف منفصل: 20261215100100_exclude_direct_from_admin_stats.sql
-- ===============================================================

-- 1) العمود
alter table public.service_requests
  add column if not exists is_direct boolean not null default false;

comment on column public.service_requests.is_direct is
  'طلب مباشر أنشأه التطبيق عند ضغط "تواصل معي" على بطاقة خدمة معروضة؛ لا يظهر بالفيد ولا يدخل المطابقة.';

-- 2) حماية العمود: لا يكتبه إلا السيرفر (الدوال SECURITY DEFINER)، وليس العميل.
create or replace function public.force_is_direct_server_only()
returns trigger
language plpgsql
set search_path to 'public'
as $function$
begin
  if current_user in ('authenticated', 'anon') then
    if tg_op = 'INSERT' then
      new.is_direct := false;
    else
      new.is_direct := old.is_direct;
    end if;
  end if;
  return new;
end;
$function$;

drop trigger if exists trg_force_is_direct_server_only on public.service_requests;
create trigger trg_force_is_direct_server_only
  before insert or update on public.service_requests
  for each row execute function public.force_is_direct_server_only();
-- ترتيب التريغرات أبجدي: هذا يشتغل قبل trg_retire_stale_requests فيقرأ القيمة النهائية.

-- 3) التريغر الحالي لإغلاق الطلبات القديمة: يتجاهل الطلبات المباشرة (نفس النص القديم + سطرين فقط).
create or replace function private.retire_stale_requests_on_new_request()
returns trigger
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $function$
declare
  r record;
  c record;
begin
  -- [جديد] الطلب المباشر لا يغلق طلبات الزبون الأخرى.
  if new.is_direct then
    return new;
  end if;

  -- أي خطأ هنا يجب ألا يمنع الزبون من إنشاء طلبه: نسجّل تحذيراً ونكمل.
  begin
    for r in
      select sr.id
        from public.service_requests sr
       where sr.requester_id = new.requester_id
         and not sr.is_direct -- [جديد] لا نغلق الطلبات المباشرة القائمة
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
$function$;

-- 4) استبعاد الطلبات المباشرة من الفيد القديم ومن بطاقات الرئيسية.
-- نعدّل التعريف الموجود بسطر واحد، وإن لم يوجد النص المتوقع (أو وُجد أكثر من مرة) تفشل المايغريشن بدل أن تعدّل شيئاً غلط.
do $patch$
declare
  v_fn text;
  v_def text;
  v_target constant text := 'and r.raw_text is not null';
  v_hits integer;
begin
  foreach v_fn in array array['public.get_home_feed(integer)', 'public.get_home_cards(integer, text)'] loop
    v_def := pg_get_functiondef(v_fn::regprocedure);
    if position('not r.is_direct' in v_def) > 0 then
      continue; -- مطبّق مسبقاً
    end if;
    v_hits := (length(v_def) - length(replace(v_def, v_target, ''))) / length(v_target);
    if v_hits <> 1 then
      raise exception 'patch target found % times in %, expected exactly 1', v_hits, v_fn;
    end if;
    execute replace(v_def, v_target, v_target || E'\n       and not r.is_direct');
  end loop;
end
$patch$;

-- 5) الدالة: "تواصل معي" على بطاقة خدمة معروضة.
-- الأخطاء (رموز للتطبيق): NOT_AUTHENTICATED, ACCOUNT_INACTIVE, CANNOT_CONTACT_SELF,
--   BLOCKED_BY_ME (الزبون حاظر المقدّم: "لقد حظرت مقدم الخدمة هذا. فك الحظر لتتمكن من التواصل معه."),
--   PROVIDER_UNAVAILABLE (الخدمة غير متاحة، أو المقدّم حاظر الزبون — لا نكشف الحظر العكسي).
create or replace function public.start_direct_conversation(p_service_id uuid)
returns jsonb
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $function$
declare
  v_uid uuid := auth.uid();
  v_service public.provider_services;
  v_provider uuid;
  v_commission_max numeric;
  v_title text;
  v_region text;
  v_my_name text;
  v_request_id uuid;
  v_conv uuid;
begin
  if v_uid is null then
    raise exception 'NOT_AUTHENTICATED' using errcode = '28000';
  end if;
  if not public.current_user_is_active() then
    raise exception 'ACCOUNT_INACTIVE' using errcode = '42501';
  end if;

  select * into v_service from public.provider_services where id = p_service_id and is_active = true;
  if not found then
    raise exception 'PROVIDER_UNAVAILABLE' using errcode = 'P0002';
  end if;
  v_provider := v_service.provider_id;

  if v_provider = v_uid then
    raise exception 'CANNOT_CONTACT_SELF' using errcode = 'P0001';
  end if;

  -- الحظر: أول فحص، قبل إنشاء أي طلب أو محادثة.
  if exists (select 1 from public.blocks b where b.blocker_id = v_uid and b.blocked_id = v_provider) then
    raise exception 'BLOCKED_BY_ME' using errcode = 'P0001';
  end if;
  if exists (select 1 from public.blocks b where b.blocker_id = v_provider and b.blocked_id = v_uid) then
    raise exception 'PROVIDER_UNAVAILABLE' using errcode = 'P0002';
  end if;

  -- ضغطتان متتاليتان لا تنشئان محادثتين.
  perform pg_advisory_xact_lock(hashtextextended(v_uid::text || ':' || v_provider::text, 0));

  -- نرجع لمحادثة قديمة فقط إذا كانت مفتوحة ولنفس الخدمة بالضبط، والخدمة نفسها لم تنتهِ:
  -- الطلب بحالة مفتوحة (ليس بانتظار التقييم ولا منجزاً ولا ملغى) ولم يُعلِن المقدّم إنهاء الخدمة.
  select cv.id, cv.request_id into v_conv, v_request_id
    from public.conversations cv
    join public.service_requests sr on sr.id = cv.request_id
   where cv.requester_id = v_uid
     and cv.provider_id = v_provider
     and cv.state in ('negotiating', 'agreement_pending', 'active', 'locked_temp')
     and sr.is_direct
     and sr.structured_data->>'provider_service_id' = v_service.id::text
     and sr.state in ('candidates_ready', 'negotiating', 'agreement_pending_provider', 'active')
     and sr.provider_finished_at is null
   order by cv.created_at desc
   limit 1;
  if v_conv is not null then
    return jsonb_build_object('conversation_id', v_conv, 'request_id', v_request_id,
                              'provider_id', v_provider, 'reused', true);
  end if;

  -- نفس شروط ظهور البطاقة: مقدّم نشط ومتاح ورصيده يكفي العمولة العظمى.
  if not exists (select 1 from public.users u where u.id = v_provider and u.status = 'active' and u.deleted_at is null)
     or not exists (select 1 from public.provider_profiles pp where pp.user_id = v_provider and pp.is_available = true) then
    raise exception 'PROVIDER_UNAVAILABLE' using errcode = 'P0002';
  end if;
  v_commission_max := coalesce((select (value)::text::numeric from public.app_settings where key = 'commission_max'), 50);
  if coalesce((select w.available_balance from public.wallets w where w.user_id = v_provider), 0) < v_commission_max then
    raise exception 'PROVIDER_UNAVAILABLE' using errcode = 'P0002';
  end if;

  v_title := btrim(left(regexp_replace(coalesce(v_service.structured_data->>'service', ''), '\s+', ' ', 'g'), 120));
  if char_length(v_title) < 2 then
    raise exception 'PROVIDER_UNAVAILABLE' using errcode = 'P0002';
  end if;
  select u.region into v_region from public.users u where u.id = v_provider;

  -- الطلب المباشر: طلب عادي موجّه لهذا المقدّم، جاهز بمرحلة المرشحين، ولا يمرّ على المطابقة.
  insert into public.service_requests (requester_id, raw_text, structured_data, region, state, matched_at, is_direct)
  values (
    v_uid, v_title,
    jsonb_build_object('service', v_title, 'direct', true, 'provider_service_id', v_service.id),
    v_region, 'candidates_ready', now(), true
  )
  returning id into v_request_id;

  insert into public.candidates (request_id, provider_id, rank, match_score, match_metadata)
  values (v_request_id, v_provider, 1, null,
          jsonb_build_object('source', 'direct', 'service_id', v_service.id));

  v_conv := public.open_conversation(v_request_id, v_provider);

  perform public._post_system_message(
    v_conv, v_uid, 'بدأت هذه المحادثة من بطاقة الخدمة: ' || v_title
  );

  select coalesce(nullif(display_name, ''), nullif(full_name, ''), 'مستخدم') into v_my_name
    from public.users where id = v_uid;
  perform public._notify(
    v_provider, 'new_message', 'شخص يريد التواصل معك', 'بدأ ' || v_my_name || ' محادثة معك بخصوص خدمتك: ' || v_title,
    jsonb_build_object(
      'conversation_id', v_conv,
      'reference_id', v_conv,
      'route', '/orders/conversation?conversation_id=' || v_conv::text || '&name=' || coalesce(v_my_name, ''),
      'count', 1
    )
  );

  return jsonb_build_object('conversation_id', v_conv, 'request_id', v_request_id,
                            'provider_id', v_provider, 'reused', false);
end;
$function$;

revoke all on function public.start_direct_conversation(uuid) from public, anon;
grant execute on function public.start_direct_conversation(uuid) to authenticated, service_role;
