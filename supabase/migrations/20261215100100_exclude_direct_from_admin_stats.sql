-- ===============================================================
-- استبعاد الطلبات المباشرة من إحصائيات لوحة التحكم — لمراجعة وسام قبل التطبيق (لم تُطبَّق).
-- يعتمد على عمود is_direct من 20261215100000_add_direct_requests.sql، فيُطبَّق بعده.
--
-- ما يتغيّر (سطر واحد بكل دالة):
--  - admin_dashboard_stats: عدّاد الطلبات (CTE الطلبات) لا يحسب المباشر.
--  - admin_services_stats: إحصاءات الطلب على الخدمات لا تحسب المباشر.
-- ما يبقى كما هو عمداً:
--  - admin_list_requests / admin_get_request: الأدمن يشوف كل الطلبات بما فيها المباشرة (للدعم).
--  - التقييمات: تقييم خدمة منفّذة عبر طلب مباشر تقييم حقيقي، فيبقى محسوباً.
-- طريقة التعديل: نقرأ التعريف الحالي ونبدّل سطراً واحداً؛ وإن لم يوجد النص المتوقع مرة واحدة بالضبط تفشل المايغريشن.
-- ===============================================================

do $patch$
declare
  v_fn text;
  v_target text;
  v_replacement text;
  v_def text;
  v_hits integer;
begin
  for v_fn, v_target, v_replacement in
    select * from (values
      ('public.admin_dashboard_stats(integer, integer, boolean)',
       'where sr.created_at >= v_req_from',
       'where not sr.is_direct and sr.created_at >= v_req_from'),
      ('public.admin_services_stats(integer, text, text)',
       'from public.service_requests sr',
       'from public.service_requests sr where not sr.is_direct')
    ) as t(fn, target, replacement)
  loop
    v_def := pg_get_functiondef(v_fn::regprocedure);
    if position('not sr.is_direct' in v_def) > 0 then
      continue; -- مطبّق مسبقاً
    end if;
    v_hits := (length(v_def) - length(replace(v_def, v_target, ''))) / length(v_target);
    if v_hits <> 1 then
      raise exception 'patch target "%" found % times in %, expected exactly 1', v_target, v_hits, v_fn;
    end if;
    execute replace(v_def, v_target, v_replacement);
  end loop;
end
$patch$;
