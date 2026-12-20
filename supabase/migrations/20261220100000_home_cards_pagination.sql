-- ===============================================================
-- ترقيم صفحات بطاقات الرئيسية (تحميل المزيد) + فلتر النوع على السيرفر.
-- طُبّق على قاعدة الاختبار فقط، ولم يُطبَّق على الإنتاج.
--
-- ما يتغير في get_home_cards:
--  - p_kind  : 'request' | 'offer' | null (قيمة غير معروفة تُهمَل). الفلتر صار على السيرفر،
--              فكل نوع يجلب صفحات كاملة من نوعه بدل أن يفلتر أول 30 فقط.
--  - p_before_ts + p_before_id : مؤشر (cursor) = تاريخ ومعرّف آخر بطاقة وصلت؛ نرجع الأقدم منها.
--              اخترنا المؤشر بدل رقم الصفحة حتى لا تتكرر بطاقة أو تنقص إذا أُضيفت بطاقات جديدة أثناء التمرير.
--              الترتيب: created_at تنازلياً ثم المعرّف تنازلياً (فلا تضيع بطاقتان بنفس الوقت).
--  - بقية المنطق كما هو: الخصوصية، الحظر، حد 3 بطاقات لكل شخص، منع التكرار، إخفاء الطلبات المباشرة.
--  - الاستدعاء القديم (p_limit, p_query فقط) يبقى يعمل لأن الباقي له قيم افتراضية.
-- نحذف التوقيع القديم (integer, text) حتى لا يبقى نسختان (التباس في PostgREST).
-- get_home_feed القديمة (للنسخة المنشورة) لا تُمَس.
-- ===============================================================

drop function if exists public.get_home_cards(integer, text);

create or replace function public.get_home_cards(
  p_limit integer default 30,
  p_query text default null,
  p_kind text default null,
  p_before_ts timestamptz default null,
  p_before_id uuid default null
)
returns table(
  kind text,
  request_id uuid,
  provider_id uuid,
  service_id uuid,
  title text,
  region text,
  urgency text,
  created_at timestamptz,
  is_mine boolean,
  already_interested boolean,
  rating_avg numeric,
  rating_count integer
)
language sql
stable
security definer
set search_path to 'public', 'pg_temp'
as $function$
  with settings as (
    select
      coalesce((select (value)::text::numeric from public.app_settings where key = 'commission_max'), 50) as commission_max,
      coalesce((select (value)::text::integer from public.app_settings where key = 'hide_provider_min_ratings'), 5) as hide_min_ratings,
      coalesce((select (value)::text::numeric from public.app_settings where key = 'hide_provider_below_rating'), 3) as hide_below_rating
  ),
  q as (
    select nullif(btrim(left(coalesce(p_query, ''), 50)), '') as term
  ),
  request_candidates as (
    select r.id as request_id,
           r.requester_id as owner_id,
           r.created_at,
           r.region,
           r.urgency::text as urgency,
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
       and not r.is_direct
       and r.state in ('submitted', 'matching', 'candidates_ready', 'negotiating')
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
    select distinct on (owner_id, lower(txt)) *
      from request_safe
     order by owner_id, lower(txt), created_at desc
  ),
  request_capped as (
    select *, row_number() over (partition by owner_id order by created_at desc) as rn
      from request_dedup
  ),
  offer_candidates as (
    select ps.id as service_id,
           ps.provider_id as owner_id,
           ps.created_at,
           u.region,
           u.rating_avg,
           u.rating_count,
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
    select distinct on (owner_id, lower(txt)) *
      from offer_safe
     order by owner_id, lower(txt), created_at desc
  ),
  offer_capped as (
    select *, row_number() over (partition by owner_id order by created_at desc) as rn
      from offer_dedup
  ),
  merged as (
    select 'request'::text as kind,
           c.request_id,
           null::uuid as provider_id,
           null::uuid as service_id,
           c.txt as title,
           c.region,
           c.urgency,
           c.created_at,
           (c.owner_id = auth.uid()) as is_mine,
           exists (
             select 1 from public.candidates cd
              where cd.request_id = c.request_id and cd.provider_id = auth.uid()
           ) as already_interested,
           null::numeric as rating_avg,
           null::integer as rating_count
      from request_capped c
     where c.rn <= 3
    union all
    select 'offer'::text,
           null::uuid,
           c.owner_id,
           c.service_id,
           c.txt,
           c.region,
           null::text,
           c.created_at,
           (c.owner_id = auth.uid()),
           false,
           c.rating_avg,
           c.rating_count
      from offer_capped c
     where c.rn <= 3
  )
  select m.kind, m.request_id, m.provider_id, m.service_id, m.title, m.region, m.urgency,
         m.created_at, m.is_mine, m.already_interested, m.rating_avg, m.rating_count
    from merged m
    cross join q
   where (q.term is null or position(lower(q.term) in lower(m.title)) > 0)
     and (p_kind is null or p_kind not in ('request', 'offer') or m.kind = p_kind)
     and (
       p_before_ts is null
       or m.created_at < p_before_ts
       or (m.created_at = p_before_ts and coalesce(m.request_id, m.service_id) < p_before_id)
     )
   order by m.created_at desc, coalesce(m.request_id, m.service_id) desc
   limit greatest(1, least(coalesce(p_limit, 30), 50));
$function$;

revoke all on function public.get_home_cards(integer, text, text, timestamptz, uuid) from public, anon;
grant execute on function public.get_home_cards(integer, text, text, timestamptz, uuid) to authenticated, service_role;
