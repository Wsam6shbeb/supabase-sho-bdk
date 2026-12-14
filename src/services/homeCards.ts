// ===============================================================
// شرح الملف: خدمة بطاقات الرئيسية (النسخة 2).
// - fetchHomeCards: تجلب طلبات الناس وخدمات المقدّمين كبطاقات (بدون أسماء أو أرقام؛ التنظيف كله في دالة قاعدة البيانات).
// - expressInterest: زر "تواصل معي" على بطاقة الطلب = إبداء اهتمام (المستخدم يصير مرشحاً ويصل صاحب الطلب إشعار).
// أي فشل في الجلب يعيد قائمة فارغة، وأخطاء الاهتمام تُرجَع كرموز واضحة بدل رمي استثناء.
// ===============================================================
import { logError } from '@/services/logger';
import { supabase } from '@/services/supabase';

export interface HomeCard {
  kind: 'request' | 'offer';
  requestId: string | null;
  providerId: string | null;
  serviceId: string | null;
  title: string;
  region: string | null;
  urgency: string | null;
  createdAt: string;
  isMine: boolean;
  alreadyInterested: boolean;
  ratingAvg: number | null;
  ratingCount: number | null;
}

export type ExpressInterestResult =
  | 'sent'
  | 'already_sent'
  | 'not_provider'
  | 'insufficient_balance'
  | 'unavailable'
  | 'own_request'
  | 'error';

type RpcResult = Promise<{ data: unknown; error: { message: string } | null }>;
const rpc = (fn: string, args?: Record<string, unknown>): RpcResult =>
  (supabase.rpc as unknown as (fn: string, args?: Record<string, unknown>) => RpcResult)(fn, args);

const asString = (v: unknown): string | null => (typeof v === 'string' && v.length > 0 ? v : null);
const asNumber = (v: unknown): number | null => {
  if (v === null || v === undefined) return null;
  const n = Number(v);
  return Number.isFinite(n) ? n : null;
};

export async function fetchHomeCards(query?: string, limit = 30): Promise<HomeCard[]> {
  try {
    const term = query?.trim();
    const { data, error } = await rpc('get_home_cards', {
      p_limit: limit,
      p_query: term ? term : null,
    });
    if (error || !Array.isArray(data)) return [];
    const cards: HomeCard[] = [];
    for (const raw of data) {
      const row = raw as Record<string, unknown>;
      const kind = row.kind;
      const title = typeof row.title === 'string' ? row.title.trim() : '';
      if ((kind !== 'request' && kind !== 'offer') || title.length === 0) continue;
      const requestId = asString(row.request_id);
      if (kind === 'request' && !requestId) continue;
      cards.push({
        kind,
        requestId,
        providerId: asString(row.provider_id),
        serviceId: asString(row.service_id),
        title,
        region: asString(row.region),
        urgency: asString(row.urgency),
        createdAt: asString(row.created_at) ?? new Date().toISOString(),
        isMine: row.is_mine === true,
        alreadyInterested: row.already_interested === true,
        ratingAvg: asNumber(row.rating_avg),
        ratingCount: asNumber(row.rating_count),
      });
    }
    return cards;
  } catch (err) {
    logError('[homeCards] تعذر جلب بطاقات الرئيسية:', err);
    return [];
  }
}

export async function expressInterest(requestId: string): Promise<ExpressInterestResult> {
  try {
    const { data, error } = await rpc('express_interest', { p_request_id: requestId });
    if (error) {
      const message = error.message ?? '';
      if (message.includes('NOT_AN_AVAILABLE_PROVIDER')) return 'not_provider';
      if (message.includes('INSUFFICIENT_BALANCE')) return 'insufficient_balance';
      if (message.includes('REQUEST_UNAVAILABLE')) return 'unavailable';
      if (message.includes('CANNOT_INTEREST_OWN_REQUEST')) return 'own_request';
      logError('[homeCards] تعذر إبداء الاهتمام:', error);
      return 'error';
    }
    const status = (data as { status?: unknown } | null)?.status;
    return status === 'already_sent' ? 'already_sent' : 'sent';
  } catch (err) {
    logError('[homeCards] تعذر إبداء الاهتمام:', err);
    return 'error';
  }
}
