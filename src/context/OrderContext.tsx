// ===============================================================
// شرح الملف: هذا Context لإدارة الحالة المشتركة (OrderContext).
// الهدف: توضيح وظيفة الملف ومهام الدوال دون تغيير منطق البرنامج.
// الدوال/الوظائف المعرّفة هنا: systemMessage، OrderProvider، loadWallet، tick، checkRatingDeadlines، useOrder.
// ملاحظة: التعليقات التالية للشرح فقط؛ لا تغيّر سلوك الكود.
// ===============================================================

// ═══════════════════════════════════════════════════════════
// Context لإدارة الطلبات، المحادثات، الرصيد، والإشعارات
// ═══════════════════════════════════════════════════════════

import { DEFAULT_CITY } from '@/config/location';
import { logError, logInfo, logWarn } from '@/services/logger';
import { getUserMessage } from '@/services/errors';
import { sharePhone as shareMyPhone } from '@/services/phone';
import { api } from '@/services/api';
import { supabase } from '@/services/supabase';
import { invokeGeminiWithRetry } from '@/services/geminiRetry';
import { createRealtimeChannel } from '@/services/realtime';
import { useChatDelivery } from '@/hooks/use-chat-delivery';
import { openConversation } from '@/services/chat';
import {
  agreementErrorMessage,
  cancelAgreement,
  getConversationAgreement,
  requestAgreement,
  respondToAgreement,
  subscribeToAgreementChanges,
} from '@/services/agreements';
import { loadMyConversations, type HydratedChats } from '@/services/hydrateChats';
import { claimWelcomeBonus, requestTestTopUp, walletErrorMessage } from '@/services/wallet';
import {
  completeRequest,
  fetchOrderHistory,
  reportNonExecution as reportNonExecutionOnServer,
  orderErrorMessage,
  submitRating,
} from '@/services/orders';
import { ChatStatus, OrderStatus } from '@/types/common';
import { BUSINESS_CONFIG } from '@/config/business';
import { estimateCommissionFromChat, extractPriceFromChat } from '@/domain/commission';
import { canOpenChat, createNegotiationThread, createOrder, lockUnselectedThreads, reopenNegotiations, resetPendingAgreement } from '@/domain/orderWorkflow';
import type { AppNotification } from '@/types/notifications';
import type { Json } from '@/types/database';
import type {
    ChatMessage,
    ChatThread,
    Order,
    RatingDto,
    ServiceProvider,
} from '@/types/orders';
import type { CreateNonExecutionReportDto, CreateReportDto, Report } from '@/types/reports';
import { useOrderNotifications } from '@/hooks/order/useOrderNotifications';
import { useOrderSafety } from '@/hooks/order/useOrderSafety';
import { useAuth } from '@/hooks/use-auth';
import type {
    Transaction,
    TransactionReason,
    VerificationRequest,
    VerificationStatusType,
} from '@/types/wallet';
import {
    createContext,
    useCallback,
    useContext,
    useEffect,
    useMemo,
    useRef,
    useState,
    type ReactNode,
} from 'react';
import { Alert } from 'react-native';

// ═══════════════════════════════════════════════════════════
// الثوابت
// ═══════════════════════════════════════════════════════════
const DEV_FAST_TIMERS = false;

const APPROVAL_TIMEOUT_MS = DEV_FAST_TIMERS ? 20 * 1000 : 4 * 60 * 1000;
const RATING_TIMEOUT_MS = DEV_FAST_TIMERS ? 30 * 1000 : 48 * 60 * 60 * 1000;

// أقل من الحد الأدنى للعمولة = لا يستطيع مقدم الخدمة الموافقة على اتفاق
const CRITICAL_BALANCE_THRESHOLD = BUSINESS_CONFIG.commission.min;
const LOW_BALANCE_THRESHOLD = BUSINESS_CONFIG.commission.min * 3;

// ═══════════════════════════════════════════════════════════
// الأنواع
// ═══════════════════════════════════════════════════════════
export type OpenChatResult =
  | { ok: true; thread: ChatThread }
  | { ok: false; reason: 'MAX_CHATS' | 'ALREADY_AGREED' | 'BLOCKED' };

export interface ProviderSkill {
  id: string;
  name: string;
  years_of_experience?: number;
  description?: string;
  city?: string;
  area?: string;
  service_area?: string;
  additional_info?: string;
}

export interface MyProviderProfile {
  skills: ProviderSkill[];
  bio?: string;
  is_available: boolean;
  welcome_bonus_received: boolean;
}

export interface OrderContextValue {
  currentOrder: Order | null;
  candidates: ServiceProvider[];
  /** مرشحو البحث الحالي + مقدمو الخدمة المستعادون من المحادثات المحفوظة. */
  allProviders: ServiceProvider[];
  activeChats: ChatThread[];
  agreedProviderId: string | null;
  approvalRemainingSeconds: number;
  orderHistory: Order[];

  myProviderProfile: MyProviderProfile | null;
  providerProfileLoading: boolean;
  providerProfileLoadFailed: boolean;
  refreshMyProviderProfile: () => Promise<void>;
  hasProviderProfile: boolean;
  welcomeBonusReceived: boolean;

  balance: number;
  transactions: Transaction[];
  walletLoadFailed: boolean;
  refreshWallet: () => Promise<void>;
  isLowBalance: boolean;
  isCriticalBalance: boolean;

  verificationStatus: VerificationStatusType;
  isVerified: boolean;
  verificationRequest: VerificationRequest | null;

  reports: Report[];
  blockedProviderIds: string[];

  notifications: AppNotification[];
  unreadNotificationsCount: number;
  markNotificationRead: (id: string) => void;
  markAllNotificationsRead: () => void;
  clearNotification: (id: string) => void;
  clearAllNotifications: () => void;

  hasAcceptedDisclaimer: boolean;
  acceptDisclaimer: () => void;

  analyzeOrderRequest: (params: {
    description: string;
    service_area: string;
    additional_info?: string;
  }, onRetry?: (retryNumber: number) => void) => Promise<ServiceRequestAnalysis | null>;
  startOrder: (params: {
    description: string;
    service_area: string;
    additional_info?: string;
    is_urgent: boolean;
    region_id: string;
    analysis?: ServiceRequestAnalysis;
  }) => Promise<Order>;
  setCandidates: (providers: ServiceProvider[]) => void;
  resetOrder: () => void;

  openChat: (provider: ServiceProvider) => OpenChatResult;
  closeChat: (threadId: string) => void;
  getThreadByProviderId: (providerId: string) => ChatThread | undefined;
  getProviderById: (providerId: string) => ServiceProvider | undefined;
  /**
   * يركّز التطبيق على طلب محدد موجود في السيرفر (مثلاً طلب مباشر فُتح من بطاقة خدمة)
   * ويستعيد محادثاته واتفاقه، ويستبدل به الطلب الحالي (التطبيق يتعامل مع طلب واحد في كل مرة).
   * يرجع false إذا تعذر الاستعادة (الطلب لم يعد مفتوحاً أو فشل الاتصال)،
   * أو إذا بدأ المستخدم طلباً آخر/صفّر الطلب/ركّز على طلب ثانٍ أثناء الانتظار (نتيجة قديمة تُتجاهل).
   */
  focusOrder: (requestId: string) => Promise<boolean>;

  hasCompletedOrderWith: (providerId: string) => boolean;
  requestProviderAgain: (provider: ServiceProvider, description: string) => Order;

  /** يطلب الاتفاق من السيرفر (العمولة تُحسب هناك). يرجع ok=false مع رسالة مفهومة عند الفشل. */
  customerAgrees: (
    threadId: string,
    providerId: string,
    customerName: string,
    chatHistory: ChatMessage[],
    shareMyPhoneWithProvider?: boolean,
  ) => Promise<{ ok: boolean; error?: string }>;
  customerCancelsAgreement: () => Promise<void>;
  providerRespondsToAgreement: (approve: boolean) => Promise<{ ok: boolean; error?: string }>;

  /** ينهي الخدمة في السيرفر. يرجع ok=false مع رسالة مفهومة عند الفشل. */
  completeOrder: () => Promise<{ ok: boolean; error?: string }>;
  /** يحفظ التقييم في السيرفر (يغلق الطلب ويحدّث سمعة مقدم الخدمة). */
  rateOrder: (dto: RatingDto) => Promise<{ ok: boolean; error?: string }>;
  /** يعيد تحميل سجل الطلبات من السيرفر (يُستعمل بعد التقييم وعند فتح تبويب الطلبات). */
  refreshOrderHistory: () => Promise<void>;

  addFirstSkill: (skill: ProviderSkill & { price_min?: number; price_max?: number; service_area: string; additional_info?: string }, onRetry?: (retryNumber: number) => void) => Promise<{ welcomeBonus: boolean; clarificationQuestion?: string; error?: string }>;
  removeProviderSkill: (skillId: string) => Promise<{ ok: boolean; error?: string }>;
  updateProviderProfile: (patch: Partial<MyProviderProfile>) => Promise<{ ok: boolean; error?: string }>;
  toggleAvailability: () => void;

  /** يشحن الرصيد عبر السيرفر (مغلق افتراضياً حتى تتوفر بوابة دفع). */
  topUp: (amount: number, method: string) => Promise<{ ok: boolean; error?: string }>;

  submitVerification: (idPhotoUri: string, selfieUri: string) => void;
  resetVerification: () => void;

  /** يحفظ البلاغ في السيرفر؛ ok=false مع رسالة عند الفشل. */
  submitReport: (dto: CreateReportDto) => Promise<{ ok: boolean; error?: string }>;
  /** يسجّل البلاغ في السيرفر (يغلق الطلب ويُراجَع يدوياً). */
  reportNonExecution: (dto: CreateNonExecutionReportDto) => Promise<{ ok: boolean; error?: string }>;
  blockProvider: (providerId: string) => void;
  /** يلغي الحظر في السيرفر ويحدّث الحالة؛ يُحلّ الوعد بعد اكتمال العملية. */
  unblockProvider: (providerId: string) => Promise<void>;
  isProviderBlocked: (providerId: string) => boolean;

  estimateCommission: (messages: ChatMessage[]) => number;
  getOrderById: (orderId: string) => Order | undefined;
}

// ═══════════════════════════════════════════════════════════
// Context
// ═══════════════════════════════════════════════════════════
const OrderContext = createContext<OrderContextValue | null>(null);

// ═══════════════════════════════════════════════════════════
// System messages
// ═══════════════════════════════════════════════════════════
function systemMessage(orderId: string, content: string): ChatMessage {
  return {
    id: api.randomId('msg'),
    order_id: orderId,
    sender_id: 'system',
    receiver_id: '',
    content,
    is_system: true,
    created_at: new Date().toISOString(),
    read_at: null,
  };
}

const WELCOME_TEXT =
  'يرجى التواصل بالمحادثة لتحديد سعر الخدمة وباقي التفاصيل، وكتابة السعر المتفق عليه بشكل واضح. بعد الاتفاق بينكما اضغط (**تم الاتفاق**)، ويمكنك لاحقاً تقييم الطرف الآخر.';
// ═══════════════════════════════════════════════════════════
// Supabase sync (best-effort)
// ═══════════════════════════════════════════════════════════

export interface ServiceRequestAnalysis {
  structured_data: Json;
  ai_confidence: number | null;
  needs_clarification: boolean;
  clarification_question: string | null;
}

async function analyzeServiceRequest(
  input: {
    description: string;
    serviceArea: string;
    additionalInfo?: string;
  },
  onRetry?: (retryNumber: number) => void,
): Promise<ServiceRequestAnalysis | null> {
  const data = await invokeGeminiWithRetry<ServiceRequestAnalysis>(
    'analyze_service_request',
    () => supabase.functions.invoke('analyze-service-request', {
      body: {
        request_text: input.description,
        service_area: input.serviceArea,
        additional_info: input.additionalInfo ?? '',
      },
    }),
    onRetry,
  );

  if (!data?.structured_data) {
    logError('[Supabase][startOrder] تعذر تحليل طلب الخدمة بالذكاء الاصطناعي.');
    return null;
  }

  return {
    structured_data: data.structured_data,
    ai_confidence: typeof data.ai_confidence === 'number' ? data.ai_confidence : null,
    needs_clarification: data.needs_clarification === true,
    clarification_question:
      typeof data.clarification_question === 'string' && data.clarification_question.trim()
        ? data.clarification_question.trim()
        : null,
  };
}

async function createServiceRequestInSupabase(params: {
  requesterId: string;
  description: string;
  serviceArea: string;
  additionalInfo?: string;
  isUrgent: boolean;
  regionId: string;
  analysis?: ServiceRequestAnalysis;
}): Promise<{ id: string; ai_failed: boolean }> {
  try {
    const { data, error } = await supabase
      .from('service_requests')
      .insert({
        requester_id: params.requesterId,
        raw_text: params.description,
        service_area: params.serviceArea,
        additional_info: params.additionalInfo?.trim() || null,
        urgency: params.isUrgent ? 'urgent' : 'normal',
        region: params.regionId || null,
        structured_data: null,
        ai_confidence: null,
        needs_clarification: false,
        clarification_question: null,
      })
      .select('id')
      .single();

    if (error) {
      logError('[Supabase][startOrder] فشل إنشاء طلب الخدمة:', error.message, params);
      throw new Error('تعذر إنشاء طلب الخدمة في قاعدة البيانات. حاول مرة أخرى.');
    }

    logInfo('[Supabase][startOrder] تم إنشاء طلب الخدمة بنجاح.');

    const analysis = params.analysis ?? await analyzeServiceRequest({
      description: params.description,
      serviceArea: params.serviceArea,
      additionalInfo: params.additionalInfo,
    });

    // ⭐ إذا فشل AI: نكمل بـ fallback بدون ما نوقف العملية
    if (!analysis) {
      logWarn('[Supabase][startOrder] تحليل AI فشل، سيتم استخدام النص الخام كـ fallback.');

      const fallbackStructuredData: Json = {
        service: params.description,
        category: null,
        skills: [],
        synonyms: [],
        region: params.serviceArea || null,
        location: null,
        service_area: {
          raw: params.serviceArea,
          city: params.serviceArea,
          type: 'city',
          areas: [],
        },
        confidence: null,
        ai_failed: true,
      };

      const { error: fallbackUpdateError } = await supabase
        .from('service_requests')
        .update({
          structured_data: fallbackStructuredData,
          ai_confidence: null,
          needs_clarification: false,
          clarification_question: null,
        })
        .eq('id', data.id)
        .eq('requester_id', params.requesterId);

      if (fallbackUpdateError) {
        logError('[Supabase][startOrder] فشل حفظ fallback:', fallbackUpdateError.message);
      } else {
        logInfo('[Supabase][startOrder] تم حفظ المعالجة البديلة دون تحليل AI.');
      }

      return { id: data.id, ai_failed: true };
    }

    // ✅ AI نجح — نكمل عادي
    const { error: updateError } = await supabase
      .from('service_requests')
      .update({
        structured_data: analysis.structured_data,
        ai_confidence: analysis.ai_confidence,
        needs_clarification: analysis.needs_clarification,
        clarification_question: analysis.clarification_question,
      })
      .eq('id', data.id)
      .eq('requester_id', params.requesterId);

    if (updateError) {
      logError('[Supabase][startOrder] فشل حفظ تحليل طلب الخدمة:', updateError.message);
      throw new Error('تعذر حفظ تحليل طلب الخدمة. حاول مرة أخرى.');
    }

    logInfo('[Supabase][startOrder] تم حفظ تحليل طلب الخدمة بالذكاء الاصطناعي.');

    return { id: data.id, ai_failed: false };
  } catch (err) {
    logError('[Supabase][startOrder] خطأ أثناء إنشاء طلب الخدمة:', err);
    if (err instanceof Error && err.message.includes('تعذر إنشاء طلب الخدمة')) {
      throw err;
    }
    throw new Error('تعذر إنشاء طلب الخدمة بسبب خطأ غير متوقع. حاول مرة أخرى.');
  }
}

async function syncOpenChatToSupabase(
  thread: ChatThread,
  orderId: string,
  providerId: string,
  requesterId: string | undefined,
): Promise<string | null> {
  try {
    if (!requesterId) {
      logError('[Supabase][openChat] لا يوجد مستخدم مسجّل دخول، تم تجاوز إنشاء المحادثة.');
      return null;
    }

    const { id, error } = await openConversation(orderId, providerId);

    if (error || !id) {
      logError('[Supabase][openChat] فشل فتح المحادثة:', error, {
        threadId: thread.id,
        orderId,
        providerId,
      });
      return null;
    }

    console.log('[Supabase][openChat] المحادثة جاهزة:', id);
    return id;
  } catch (err) {
    logError('[Supabase][openChat] خطأ غير متوقع أثناء فتح المحادثة:', err);
    return null;
  }
}

// ═══════════════════════════════════════════════════════════
// Provider
// ═══════════════════════════════════════════════════════════
export function OrderProvider({ children }: { children: ReactNode }) {
  const { user } = useAuth();
  useChatDelivery(user?.id);
  const [currentOrder, setCurrentOrder] = useState<Order | null>(null);
  const [candidates, setCandidatesState] = useState<ServiceProvider[]>([]);
  const [activeChats, setActiveChats] = useState<ChatThread[]>([]);
  const [agreedProviderId, setAgreedProviderId] = useState<string | null>(null);
  const [approvalDeadline, setApprovalDeadline] = useState<number | null>(null);
  const [approvalRemainingSeconds, setApprovalRemainingSeconds] = useState(0);
  const [orderHistory, setOrderHistory] = useState<Order[]>([]);

  // مقدمو خدمة تمت استعادتهم من القاعدة (لا نخلطهم مع مرشحي البحث الحالي)
  const [knownProviders, setKnownProviders] = useState<ServiceProvider[]>([]);
  const currentOrderRef = useRef<Order | null>(null);
  useEffect(() => {
    currentOrderRef.current = currentOrder;
  }, [currentOrder]);

  // رقم "دورة الطلب": يزيد كلما استُبدل الطلب الحالي (طلب جديد / تصفير / تركيز على طلب)،
  // فنتجاهل نتيجة تركيز قديمة وصلت بعد أن بدأ المستخدم شيئاً أحدث.
  const orderEpochRef = useRef(0);

  // الاتفاق القائم على الخادم (للإلغاء) والمحادثة المرتبطة به (لإنهاء المهلة)
  const [pendingAgreementId, setPendingAgreementId] = useState<string | null>(null);
  const agreementConversationRef = useRef<string | null>(null);
  const lastAgreementRef = useRef<{ id: string; state: string } | null>(null);

  const [myProviderProfile, setMyProviderProfile] = useState<MyProviderProfile | null>(null);
  const [providerProfileLoading, setProviderProfileLoading] = useState(true);
  const [providerProfileLoadFailed, setProviderProfileLoadFailed] = useState(false);

  const loadMyProviderProfile = useCallback(async (userId: string) => {
    try {
      const [profileResult, servicesResult] = await Promise.all([
        supabase
          .from('provider_profiles')
          .select('user_id, bio, is_available')
          .eq('user_id', userId)
          .maybeSingle(),
        supabase
          .from('provider_services')
          .select('id, description, experience_years, structured_data')
          .eq('provider_id', userId)
          .order('created_at', { ascending: true }),
      ]);

      if (profileResult.error) {
        setProviderProfileLoadFailed(true);
        logError('[Supabase][providerProfile] فشل قراءة ملف مقدم الخدمة:', profileResult.error.message);
        return;
      }

      if (servicesResult.error) {
        setProviderProfileLoadFailed(true);
        logError('[Supabase][providerServices] فشل قراءة خدمات مقدم الخدمة:', servicesResult.error.message);
        return;
      }

      if (!profileResult.data && (servicesResult.data?.length ?? 0) === 0) {
        setMyProviderProfile(null);
        setProviderProfileLoadFailed(false);
        return;
      }

      setProviderProfileLoadFailed(false);
      setMyProviderProfile({
        skills: (servicesResult.data ?? []).map((service) => ({
          id: service.id,
          name: service.description,
          years_of_experience: service.experience_years,
          description: service.description,


        city:
  typeof service.structured_data === 'object' &&
  service.structured_data !== null &&
  !Array.isArray(service.structured_data) &&
  typeof service.structured_data.city === 'string'
    ? service.structured_data.city
    : DEFAULT_CITY,
area:
  typeof service.structured_data === 'object' &&
  service.structured_data !== null &&
  !Array.isArray(service.structured_data) &&
  typeof service.structured_data.area === 'string'
    ? service.structured_data.area
    : '',
service_area:
  typeof service.structured_data === 'object' &&
  service.structured_data !== null &&
  !Array.isArray(service.structured_data) &&
  typeof service.structured_data.service_area === 'string'
    ? service.structured_data.service_area
    : '',
additional_info:
  typeof service.structured_data === 'object' &&
  service.structured_data !== null &&
  !Array.isArray(service.structured_data) &&
  typeof service.structured_data.additional_info === 'string'
    ? service.structured_data.additional_info
    : undefined,



        })),
        bio: profileResult.data?.bio ?? undefined,
        is_available: profileResult.data?.is_available ?? true,
        welcome_bonus_received: false,
      });
    } catch (err) {
      setProviderProfileLoadFailed(true);
      logError('[Supabase][providerProfile] خطأ غير متوقع أثناء تحميل ملف مقدم الخدمة:', err);
    }
  }, []);

  useEffect(() => {
    let alive = true;
    const userId = user?.id;

    // تأجيل تحديثات الحالة إلى ما بعد تنفيذ التأثير لتجنب تحديث state أثناء effect مباشرة.
    void Promise.resolve().then(() => {
      if (!alive) return;

      if (!userId) {
        setProviderProfileLoading(false);
        setProviderProfileLoadFailed(false);
        setMyProviderProfile(null);
        return;
      }

      setProviderProfileLoading(true);
      setProviderProfileLoadFailed(false);

      void (async () => {
        try {
          await loadMyProviderProfile(userId);
          // أكمل تحليل أي خدمة محفوظة بدون بيانات منظمة (يحتاجها محرك المطابقة)، ثم أعد التحميل إن تغيّر شيء.
          const repaired = await api.providerServices.repairIncomplete();
          if (repaired) await loadMyProviderProfile(userId);
        } catch (error) {
          if (alive) setProviderProfileLoadFailed(true);
          logError('[Supabase][providerProfile] فشل إكمال تحميل ملف مقدم الخدمة:', error);
        } finally {
          if (alive) setProviderProfileLoading(false);
        }
      })();
    });

    return () => {
      alive = false;
    };
  }, [user?.id, loadMyProviderProfile]);

  const refreshMyProviderProfile = useCallback(async () => {
    if (!user?.id) return;
    setProviderProfileLoading(true);
    setProviderProfileLoadFailed(false);
    try {
      await loadMyProviderProfile(user.id);
    } finally {
      setProviderProfileLoading(false);
    }
  }, [user?.id, loadMyProviderProfile]);

  const [verificationStatus, setVerificationStatus] =
    useState<VerificationStatusType>('not_verified');
  const [verificationRequest, setVerificationRequest] =
    useState<VerificationRequest | null>(null);

  const {
    notifications,
    unreadNotificationsCount,
    pushNotification,
    markNotificationRead,
    markAllNotificationsRead,
    clearNotification,
    clearAllNotifications,
  } = useOrderNotifications(user?.id);

  const {
    reports,
    blockedProviderIds,
    submitReport,
    blockProvider,
    unblockProvider,
    isProviderBlocked,
  } = useOrderSafety(user?.id);

  const [balance, setBalance] = useState(0);
  const [transactions, setTransactions] = useState<Transaction[]>([]);
  const [walletLoadFailed, setWalletLoadFailed] = useState(false);
  const balanceRef = useRef<number | null>(null);

  const refreshWallet = useCallback(async () => {
    if (!api.wallet) {
      setWalletLoadFailed(true);
      return;
    }
    try {
      const [summary, ledger] = await Promise.all([
        api.wallet.getSummary(),
        api.wallet.getTransactions(),
      ]);
      setWalletLoadFailed(!summary.success || !ledger.success);
      if (!summary.success) logError('[wallet] فشل تحميل ملخص المحفظة:', summary.error);
      if (!ledger.success) logError('[wallet] فشل تحميل سجل الحركات:', ledger.error);
      if (summary.success) {
        const next = Number(summary.data.balance ?? 0);
        const prev = balanceRef.current;
        balanceRef.current = next;
        setBalance(next);
        // تنبيه عند هبوط الرصيد تحت الحد (لا عند أول تحميل)
        if (prev !== null && prev >= CRITICAL_BALANCE_THRESHOLD && next < CRITICAL_BALANCE_THRESHOLD) {
          pushNotification({
            type: 'balance_low',
            title: 'رصيدك منخفض',
            body: 'رصيدك أقل من الحد الأدنى. أضف رصيداً لتستمر في استقبال الطلبات.',
            route: '/(drawer)/(tabs)/wallet',
          });
        }
      }
      if (ledger.success) setTransactions(ledger.data);
    } catch (error) {
      logError('[wallet] فشل تحديث بيانات المحفظة:', error);
      setWalletLoadFailed(true);
    }
  }, [pushNotification]);

  // الرصيد والحركات من السيرفر عند الدخول، ولحظياً عند أي تغيير (موافقة اتفاق، شحن، مكافأة)
  useEffect(() => {
    if (!user?.id) {
      balanceRef.current = null;
      let alive = true;
      void Promise.resolve().then(() => {
        if (alive) {
          setBalance(0);
          setTransactions([]);
        }
      });
      return () => {
        alive = false;
      };
    }
    const userId = user.id;
    let cancelled = false;
    let timer: ReturnType<typeof setTimeout> | null = null;

    const refresh = () => {
      if (timer) clearTimeout(timer);
      timer = setTimeout(() => {
        if (!cancelled) void refreshWallet();
      }, 300);
    };

    void Promise.resolve().then(() => {
      if (!cancelled) void refreshWallet();
    });

    const channel = createRealtimeChannel(`wallet:${userId}`)
      .on(
        'postgres_changes',
        { event: '*', schema: 'public', table: 'wallets', filter: `user_id=eq.${userId}` },
        refresh,
      )
      .on(
        'postgres_changes',
        { event: 'INSERT', schema: 'public', table: 'ledger_entries', filter: `user_id=eq.${userId}` },
        refresh,
      )
      .subscribe((status) => {
        if (status === 'SUBSCRIBED') refresh();
      });

    return () => {
      cancelled = true;
      if (timer) clearTimeout(timer);
      void supabase.removeChannel(channel);
    };
  }, [user?.id, refreshWallet]);


  const [hasAcceptedDisclaimer, setHasAcceptedDisclaimer] = useState(false);

  const intervalRef = useRef<ReturnType<typeof setInterval> | null>(null);

  const clearTimer = useCallback(() => {
    if (intervalRef.current) {
      clearInterval(intervalRef.current);
      intervalRef.current = null;
    }
  }, []);

  const acceptDisclaimer = useCallback(() => {
    setHasAcceptedDisclaimer(true);
  }, []);

  const topUp = useCallback(
    async (amount: number, _method: string): Promise<{ ok: boolean; error?: string }> => {
      const { ok, error } = await requestTestTopUp(amount);
      if (!ok) return { ok: false, error: walletErrorMessage(error) };
      await refreshWallet();
      return { ok: true };
    },
    [refreshWallet],
  );

  const submitVerification = useCallback((idPhotoUri: string, selfieUri: string) => {
    const req: VerificationRequest = {
      id: api.randomId('ver'),
      user_id: 'me',
      status: 'under_review',
      submitted_at: new Date().toISOString(),
      id_photo_uri: idPhotoUri,
      selfie_photo_uri: selfieUri,
    };
    setVerificationRequest(req);
    setVerificationStatus('under_review');
  }, []);

  const resetVerification = useCallback(() => {
    setVerificationRequest(null);
    setVerificationStatus('not_verified');
  }, []);

  const handleTimeoutExpired = useCallback(() => {
    clearTimer();
    // ننهي الاتفاق في الخادم أيضاً (إرجاع الطلب والمحادثات إلى التفاوض)
    if (agreementConversationRef.current) {
      void getConversationAgreement(agreementConversationRef.current);
    }
    setPendingAgreementId(null);
    setAgreedProviderId(null);
    setApprovalDeadline(null);
    setApprovalRemainingSeconds(0);

    setCurrentOrder((prev) =>
      prev
        ? {
            ...prev,
            status: OrderStatus.POSTED,
            provider_id: null,
            commission_amount: null,
            updated_at: new Date().toISOString(),
          }
        : prev,
    );

    setActiveChats((prev) => reopenNegotiations(prev).map((thread) => ({ ...thread, updated_at: new Date().toISOString() })));

  }, [clearTimer]);

  useEffect(() => {
    let cancelled = false;

    if (!approvalDeadline) {
      void Promise.resolve().then(() => {
        if (!cancelled) setApprovalRemainingSeconds(0);
      });
      return () => {
        cancelled = true;
      };
    }

    const tick = () => {
      const remaining = Math.max(0, Math.floor((approvalDeadline - Date.now()) / 1000));
      setApprovalRemainingSeconds(remaining);
      if (remaining <= 0) handleTimeoutExpired();
    };

    tick();
    intervalRef.current = setInterval(tick, 1000);

    return () => {
      cancelled = true;
      if (intervalRef.current) clearInterval(intervalRef.current);
    };
  }, [approvalDeadline, handleTimeoutExpired]);

  // ═══════════════════════════════════════════════════════════
  // مزامنة حالة الطلب/المحادثات/الاتفاق مع Supabase (مصدر الحقيقة)
  // ═══════════════════════════════════════════════════════════
  const applyServerState = useCallback(
    (result: HydratedChats) => {
      const { agreement } = result;
      const pending = agreement?.state === 'pending';

      // إشعارات قبول/رفض/انتهاء الاتفاق يولّدها السيرفر (محفوظة ولحظية)، فلا نكررها محلياً
      lastAgreementRef.current = agreement ? { id: agreement.id, state: agreement.state } : null;
      agreementConversationRef.current = pending ? agreement.conversation_id : null;

      setKnownProviders(result.providers);

      setCurrentOrder((prev) => {
        if (!prev) return result.order;
        if (prev.id !== result.order.id) return prev;
        return {
          ...prev,
          status: result.order.status,
          provider_id: result.order.provider_id,
          provider_name: result.order.provider_name,
          my_role: result.order.my_role,
          other_user_id: result.order.other_user_id,
          other_user_name: result.order.other_user_name,
          commission_amount: result.order.commission_amount,
          agreed_price: result.order.agreed_price,
          updated_at: result.order.updated_at,
        };
      });

      setActiveChats((prev) => {
        const merged = prev.map((existing) => {
          const fromServer = result.threads.find(
            (t) =>
              t.conversation_id === existing.conversation_id ||
              (t.provider_id === existing.provider_id && t.order_id === existing.order_id),
          );
          return fromServer
            ? {
                ...existing,
                conversation_id: fromServer.conversation_id,
                status: fromServer.status,
                unread_count: fromServer.unread_count,
                updated_at: fromServer.updated_at,
              }
            : existing;
        });
        const added = result.threads.filter(
          (t) =>
            !prev.some(
              (p) =>
                p.conversation_id === t.conversation_id ||
                (p.provider_id === t.provider_id && p.order_id === t.order_id),
            ),
        );
        return [...merged, ...added];
      });

      setAgreedProviderId(result.agreedProviderId);
      setPendingAgreementId(pending ? agreement.id : null);
      setApprovalDeadline(pending ? new Date(agreement.expires_at).getTime() : null);
    },
    [pushNotification],
  );

  // عند تسجيل الدخول/فتح التطبيق: استعادة آخر طلب مفتوح ومحادثاته واتفاقه
  useEffect(() => {
    let cancelled = false;
    if (!user?.id) {
      void Promise.resolve().then(() => {
        if (!cancelled) setKnownProviders([]);
      });
      return () => {
        cancelled = true;
      };
    }

    void loadMyConversations(user.id).then((result) => {
      if (cancelled || !result) return;
      // إذا بدأ المستخدم طلباً جديداً قبل انتهاء الاستعادة فلا نستبدله
      const existing = currentOrderRef.current;
      if (existing && existing.id !== result.order.id) return;
      applyServerState(result);
    });

    return () => {
      cancelled = true;
    };
  }, [user?.id, applyServerState]);

  // لحظياً: أي تغيّر في اتفاق/محادثة يخصني (موافقة، رفض، إلغاء، انتهاء مهلة) يحدّث الشاشة
  useEffect(() => {
    if (!user?.id) return;
    const userId = user.id;
    let timer: ReturnType<typeof setTimeout> | null = null;
    let cancelled = false;

    const refresh = () => {
      if (timer) clearTimeout(timer);
      timer = setTimeout(() => {
        void loadMyConversations(userId).then((result) => {
          if (cancelled || !result) return;
          const existing = currentOrderRef.current;
          // نحدّث فقط الطلب الحالي (أو نستعيده إذا لم يكن هناك طلب)
          if (existing && existing.id !== result.order.id) return;
          applyServerState(result);
        });
      }, 400);
    };

    const unsubscribe = subscribeToAgreementChanges(refresh);
    return () => {
      cancelled = true;
      if (timer) clearTimeout(timer);
      unsubscribe();
    };
  }, [user?.id, applyServerState]);

  // تركيز التطبيق على طلب محدد (مثلاً طلب مباشر فُتح من بطاقة خدمة): نستبدل الطلب الحالي به
  // ونعيد بناء محادثاته واتفاقه من السيرفر. التطبيق يتعامل مع طلب واحد في كل مرة.
  // حماية التزامن: كل بدء طلب جديد/تصفير/تركيز آخر يرفع orderEpochRef، فإذا تغيّر الرقم أثناء انتظار
  // السيرفر نتجاهل هذه النتيجة القديمة بدل أن تستبدل شيئاً أحدث بدأه المستخدم.
  const focusOrder = useCallback(
    async (requestId: string): Promise<boolean> => {
      if (!user?.id) return false;
      const epoch = ++orderEpochRef.current;
      const result = await loadMyConversations(user.id, requestId);
      if (!result || epoch !== orderEpochRef.current) return false;
      clearTimer();
      // نضبط المرجع فوراً (لا ننتظر الـ effect) حتى لا يستبدل تحديث لحظي قادم من الخلفية هذا الطلب.
      currentOrderRef.current = result.order;
      setCurrentOrder(null);
      setCandidatesState([]);
      setActiveChats([]);
      applyServerState(result);
      return true;
    },
    [user?.id, clearTimer, applyServerState],
  );

  // ═══════════════════════════════════════════════════════════
  // Order
  // ═══════════════════════════════════════════════════════════
  const analyzeOrderRequest = useCallback(
    (
      params: { description: string; service_area: string; additional_info?: string },
      onRetry?: (retryNumber: number) => void,
    ) =>
      analyzeServiceRequest({
        description: params.description,
        serviceArea: params.service_area,
        additionalInfo: params.additional_info,
      }, onRetry),
    [],
  );

  const startOrder = useCallback(
    async (params: { description: string; service_area: string; additional_info?: string; is_urgent: boolean; region_id: string; analysis?: ServiceRequestAnalysis }): Promise<Order> => {
      clearTimer();
      orderEpochRef.current += 1;
      const requesterId = user?.id;

      if (!requesterId) {
        throw new Error('يجب تسجيل الدخول قبل إنشاء طلب الخدمة.');
      }

      const created = await createServiceRequestInSupabase({
        requesterId,
        description: params.description,
        serviceArea: params.service_area,
        additionalInfo: params.additional_info,
        isUrgent: params.is_urgent,
        regionId: params.region_id,
        analysis: params.analysis,
      });

      // ⭐ إذا فشل AI: نضيف إشعار (يظهر كـ banner بالجرس)
      if (created.ai_failed) {
        pushNotification({
          type: 'ai_unavailable',
          title: 'التحليل الذكي متوقف مؤقتاً',
          body: 'سيتم عرض النتائج بناءً على النص الخام. قد تكون أقل دقة.',
          route: '/(drawer)/(tabs)/orders',
        });
      }

      const order = {
        ...createOrder({ ...params, customer_id: requesterId }),
        id: created.id,
      };

      setCurrentOrder(order);
      setCandidatesState([]);
      setActiveChats([]);
      setAgreedProviderId(null);
      setApprovalDeadline(null);

      return order;
    },
    [clearTimer, user?.id, pushNotification],
  );

  const setCandidates = useCallback(
    (providers: ServiceProvider[]) => {
      setCandidatesState(providers.filter((p) => !blockedProviderIds.includes(p.id)));
    },
    [blockedProviderIds],
  );

  const resetOrder = useCallback(() => {
    clearTimer();
    orderEpochRef.current += 1;
    setCurrentOrder(null);
    setCandidatesState([]);
    setActiveChats([]);
    setAgreedProviderId(null);
    setApprovalDeadline(null);
  }, [clearTimer]);

  const hasCompletedOrderWith = useCallback(
    (providerId: string) =>
      orderHistory.some(
        (o) =>
        o.provider_id === providerId &&
        (o.status === OrderStatus.COMPLETED ||
          o.status === OrderStatus.COMPLETION_PENDING_RATING),
      ),
    [orderHistory],
  );

  const requestProviderAgain = useCallback(
    (provider: ServiceProvider, description: string): Order => {
      clearTimer();
      orderEpochRef.current += 1;

      const requesterId = user?.id;
      const order = createOrder({
        description,
        is_urgent: false,
        region_id: provider.region.id,
        customer_id: requesterId ?? 'me',
      });

      const thread = createNegotiationThread(order.id, provider, systemMessage(order.id, WELCOME_TEXT));

      setCurrentOrder(order);
      setCandidatesState([provider]);
      setActiveChats([thread]);
      setAgreedProviderId(null);
      setApprovalDeadline(null);

      if (requesterId) {
        void createServiceRequestInSupabase({
          requesterId,
          description,
          serviceArea: provider.region.name_ar || '',
          isUrgent: false,
          regionId: provider.region.id,
        }).then((created) => {
          if (!created) return;
          setCurrentOrder((prev) => (prev && prev.id === order.id ? { ...prev, id: created.id } : prev));
          // Keep the local thread linked to the persisted request ID used by Supabase.
          setActiveChats((prev) =>
            prev.map((t) => (t.id === thread.id ? { ...t, order_id: created.id } : t)),
          );
          void syncOpenChatToSupabase({ ...thread, order_id: created.id }, created.id, provider.id, requesterId).then((conversationId) => {
            if (!conversationId) return;
            setActiveChats((prev) =>
              prev.map((t) => (t.id === thread.id ? { ...t, conversation_id: conversationId } : t)),
            );
          });
        });
      } else {
        logError('[Supabase][requestProviderAgain] لا يوجد مستخدم مسجّل دخول، تم تجاوز إنشاء طلب الخدمة/المحادثة.');
      }

      return order;
    },
    [clearTimer, user?.id],
  );

  // ═══════════════════════════════════════════════════════════
  // Chat
  // ═══════════════════════════════════════════════════════════
  const openChat = useCallback(
    (provider: ServiceProvider): OpenChatResult => {
      if (blockedProviderIds.includes(provider.id)) {
        return { ok: false, reason: 'BLOCKED' };
      }

      const decision = canOpenChat(activeChats, provider.id, agreedProviderId);
      if (decision === 'EXISTING') {
        return { ok: true, thread: activeChats.find((t) => t.provider_id === provider.id)! };
      }
      if (decision === 'ALREADY_AGREED') return { ok: false, reason: 'ALREADY_AGREED' };
      if (decision === 'MAX_CHATS') return { ok: false, reason: 'MAX_CHATS' };

      const orderId = currentOrder?.id ?? '';
      const thread = createNegotiationThread(orderId, provider, systemMessage(orderId, WELCOME_TEXT));

      setActiveChats((prev) => [...prev, thread]);
      void syncOpenChatToSupabase(thread, orderId, provider.id, user?.id).then((conversationId) => {
        if (!conversationId) return;
        setActiveChats((prev) =>
          prev.map((t) => (t.id === thread.id ? { ...t, conversation_id: conversationId } : t)),
        );
      });
      return { ok: true, thread };
    },
    [activeChats, agreedProviderId, blockedProviderIds, currentOrder?.id, user?.id],
  );

  const closeChat = useCallback((threadId: string) => {
    setActiveChats((prev) => prev.filter((t) => t.id !== threadId));
  }, []);

  const getThreadByProviderId = useCallback(
    (providerId: string) => activeChats.find((t) => t.provider_id === providerId),
    [activeChats],
  );

  const getProviderById = useCallback(
    (providerId: string) =>
      candidates.find((p) => p.id === providerId) ?? knownProviders.find((p) => p.id === providerId),
    [candidates, knownProviders],
  );

  // كل مقدمي الخدمة المعروفين (مرشحو البحث الحالي + من استُعيدوا من القاعدة)
  const allProviders = useMemo(
    () => [...candidates, ...knownProviders.filter((k) => !candidates.some((c) => c.id === k.id))],
    [candidates, knownProviders],
  );

  // ═══════════════════════════════════════════════════════════
  // Agreement
  // ═══════════════════════════════════════════════════════════
  const customerAgrees = useCallback(
    async (
      threadId: string,
      providerId: string,
      customerName: string,
      chatHistory: ChatMessage[],
      shareMyPhoneWithProvider = false,
    ): Promise<{ ok: boolean; error?: string }> => {
      const thread = activeChats.find((t) => t.id === threadId);
      if (!thread) return { ok: false, error: agreementErrorMessage('CONVERSATION_NOT_FOUND') };

      // الاتفاق يحتاج المحادثة الحقيقية في السيرفر (نفتحها إن لم تكن جاهزة)
      let conversationId = thread.conversation_id ?? null;
      if (!conversationId) {
        const opened = await openConversation(thread.order_id, providerId);
        conversationId = opened.id;
        if (conversationId) {
          const readyId = conversationId;
          setActiveChats((prev) =>
            prev.map((t) => (t.id === threadId ? { ...t, conversation_id: readyId } : t)),
          );
        }
      }
      if (!conversationId) {
        return { ok: false, error: agreementErrorMessage(null) };
      }

      // لا نرسل اتفاقاً بسعر تخميني: يجب أن يظهر سعر صريح وواضح في رسائل التفاوض.
      const agreedPriceCandidate = extractPriceFromChat(chatHistory);
      if (agreedPriceCandidate == null) {
        return {
          ok: false,
          error: 'لم أستطع تحديد السعر النهائي بثقة. اكتبوا رسالة واضحة مثل «السعر النهائي 50000 ليرة» ثم اضغط «تم الاتفاق» مجدداً.',
        };
      }

      // العمولة النهائية تُحسب في الخادم؛ السعر يُستخرج فقط من عبارات سعر صريحة.
      const { agreement, error } = await requestAgreement(conversationId, agreedPriceCandidate);
      if (error || !agreement) {
        logError('[Supabase][customerAgrees] فشل طلب الاتفاق:', error);
        return { ok: false, error: agreementErrorMessage(error) };
      }

      // الزبون اختار "شارك رقمي": نسجّل ذلك؛ الطرف الآخر لا يراه إلا بعد موافقته على الاتفاق.
      if (shareMyPhoneWithProvider) {
        const shared = await shareMyPhone(conversationId);
        if (!shared.ok) logError('[Supabase][customerAgrees] تعذرت مشاركة الرقم:', shared.error);
      }

      clearTimer();
      const commission = Number(agreement.commission_amount);
      const agreedPrice = agreement.price != null ? Number(agreement.price) : null;
      const now = new Date().toISOString();
      const provider = getProviderById(providerId);

      agreementConversationRef.current = conversationId;
      lastAgreementRef.current = { id: agreement.id, state: agreement.state };
      setPendingAgreementId(agreement.id);
      setAgreedProviderId(providerId);
      setApprovalDeadline(new Date(agreement.expires_at).getTime());

      setCurrentOrder((prev) =>
        prev
          ? {
              ...prev,
              status: OrderStatus.AWAITING_AGREEMENT,
              provider_id: providerId,
              provider_name: provider?.name ?? null,
              provider_card_color: provider?.card_color ?? null,
              commission_amount: commission,
              agreed_price: agreedPrice,
              updated_at: now,
            }
          : prev,
      );

      // رسالة الاتفاق نفسها يضيفها السيرفر في المحادثة؛ هنا نقفل المحادثات الأخرى فقط
      setActiveChats((prev) =>
        lockUnselectedThreads(prev, providerId, (t) =>
          systemMessage(t.order_id, 'ربما يتم الاتفاق مع شخص آخر لإتمام هذه المهمة.'),
        ).map((t) => ({ ...t, updated_at: now })),
      );

      pushNotification({
        type: 'agreement_confirmed',
        title: 'بانتظار موافقة مقدم الخدمة',
        body: `تم إرسال طلب الاتفاق إلى ${provider?.name ?? 'مقدم الخدمة'}. بانتظار موافقته على الاتفاق.`,
        referenceId: providerId,
        route: '/orders/active',
      });

      void customerName;
      return { ok: true };
    },
    [activeChats, clearTimer, getProviderById, pushNotification],
  );

  const providerRespondsToAgreement = useCallback(
    async (approve: boolean): Promise<{ ok: boolean; error?: string }> => {
      if (!pendingAgreementId) {
        return { ok: false, error: agreementErrorMessage('AGREEMENT_UNAVAILABLE') };
      }
      const { agreement, error } = await respondToAgreement({
        agreementId: pendingAgreementId,
        approve,
        reason: approve ? undefined : 'مقدم الخدمة رفض الاتفاق',
      });
      if (error || !agreement) {
        return { ok: false, error: agreementErrorMessage(error) };
      }
      clearTimer();
      await refreshWallet();
      if (user?.id) {
        const refreshed = await loadMyConversations(user.id);
        if (refreshed) applyServerState(refreshed);
      }
      return { ok: true };
    },
    [pendingAgreementId, clearTimer, refreshWallet, user, applyServerState],
  );

  const customerCancelsAgreement = useCallback(async () => {
    // نلغي في السيرفر أولاً؛ إذا فشل لا نغيّر الحالة المحلية حتى لا تنفصل عن الحقيقة
    if (pendingAgreementId) {
      const { error } = await cancelAgreement(pendingAgreementId);
      if (error) {
        logError('[Supabase][cancelAgreement] فشل إلغاء الاتفاق:', error);
        Alert.alert('', agreementErrorMessage(error));
        return;
      }
    }

    clearTimer();
    const now = new Date().toISOString();
    agreementConversationRef.current = null;
    lastAgreementRef.current = null;
    setPendingAgreementId(null);
    setAgreedProviderId(null);
    setApprovalDeadline(null);
    setApprovalRemainingSeconds(0);

    setCurrentOrder((prev) => (prev ? { ...resetPendingAgreement(prev), updated_at: now } : prev));

    setActiveChats((prev) =>
      prev.map((t) => {
        if (
          t.status === ChatStatus.LOCKED_NOT_CHOSEN ||
          t.status === ChatStatus.AWAITING_APPROVAL
        ) {
          return { ...t, status: ChatStatus.NEGOTIATING, updated_at: now };
        }
        return t;
      }),
    );
  }, [clearTimer, pendingAgreementId]);

  const reportNonExecution = useCallback(async (dto: CreateNonExecutionReportDto): Promise<{ ok: boolean; error?: string }> => {
    // البلاغ يُسجَّل في السيرفر أولاً؛ لا نغلق الطلب محلياً إذا فشل
    const { ok, error } = await reportNonExecutionOnServer(dto.order_id, dto.reason);
    if (!ok) {
      logError('[Supabase][reportNonExecution] فشل تسجيل البلاغ:', error);
      return { ok: false, error: orderErrorMessage(error) };
    }

    const now = new Date().toISOString();
    const isProviderReport = dto.reporter_role === 'provider';
    // كلا الطرفين يجب أن يريا حالة مراجعة عدم التنفيذ كي يتمكنا من تقييم الطرف الآخر.
    const nextStatus = OrderStatus.NOT_EXECUTED_REVIEW;
    const workflowStatus = isProviderReport ? 'cancelled_no_refund' : 'pending_review';

    setCurrentOrder((prev) => {
      if (!prev || prev.id !== dto.order_id) return prev;
      const updated: Order = {
        ...prev,
        status: nextStatus,
        not_executed_reported_by: dto.reporter_role,
        non_execution_status: workflowStatus,
        updated_at: now,
      };
      setOrderHistory((history) => [updated, ...history.filter((item) => item.id !== updated.id)]);
      return null;
    });
    setActiveChats([]);
    setAgreedProviderId(null);

    if (dto.reporter_role === 'provider') {
      pushNotification({
        type: 'order_cancelled',
        title: 'تم تسجيل عدم تنفيذ الخدمة',
        body: 'تم إلغاء الطلب وفق بلاغ مقدم الخدمة. لا يتم إنشاء استرداد مالي تلقائي من التطبيق.',
        referenceId: dto.order_id,
        route: '/(drawer)/(tabs)/orders',
      });
    } else {
      pushNotification({
        type: 'order_cancelled',
        title: 'تم استلام بلاغ عدم تنفيذ الخدمة',
        body: 'تم تسجيل البلاغ للمراجعة. لا يتم حسم الاسترداد المالي من الواجهة قبل قرار النظام.',
        referenceId: dto.order_id,
        route: '/(drawer)/(tabs)/orders',
      });
    }
    return { ok: true };
  }, [pushNotification]);

  // ═══════════════════════════════════════════════════════════
  // Complete + Rate
  // ═══════════════════════════════════════════════════════════
  // سجل الطلبات من السيرفر: عند الدخول، وبعد اعتماد المتأخر منها (مهلة التقييم)
  const refreshOrderHistory = useCallback(async () => {
    if (!user?.id) return;
    const history = await fetchOrderHistory();
    if (!history) return;
    setOrderHistory((prev) => {
      // نحتفظ بأعلام التذكير المحلية فقط
      const reminders = new Map(prev.map((o) => [o.id, o.rating_reminder_sent]));
      const merged = history.map((o) => ({ ...o, rating_reminder_sent: reminders.get(o.id) ?? false }));
      // طلب أنهيته للتو ولم يظهر بعد في الرد يبقى ظاهراً
      const extras = prev.filter((o) => !merged.some((m) => m.id === o.id));
      return [...merged, ...extras];
    });
  }, [user?.id]);

  const completeOrder = useCallback(async (): Promise<{ ok: boolean; error?: string }> => {
    if (!currentOrder) return { ok: false, error: orderErrorMessage('REQUEST_NOT_FOUND') };

    // الإنهاء يتم في السيرفر أولاً؛ لا نغيّر الحالة المحلية إذا فشل
    const { ok, error } = await completeRequest(currentOrder.id);
    if (!ok) {
      logError('[Supabase][completeOrder] فشل إنهاء الخدمة:', error);
      return { ok: false, error: orderErrorMessage(error) };
    }

    const now = new Date().toISOString();
    const pendingRating: Order = {
      ...currentOrder,
      status: OrderStatus.COMPLETION_PENDING_RATING,
      completed_at: now,
      updated_at: now,
      rating_deadline: new Date(Date.now() + RATING_TIMEOUT_MS).toISOString(),
      rating_auto_approved: false,
      rating_reminder_sent: false,
    };

    setOrderHistory((prev) => [pendingRating, ...prev.filter((o) => o.id !== pendingRating.id)]);
    setCurrentOrder(null);
    setActiveChats([]);
    setAgreedProviderId(null);
    setPendingAgreementId(null);

    pushNotification({
      type: 'order_completed',
      title: 'تم إنهاء الخدمة',
      body: 'تم تسجيل إكمال الخدمة. لديك مهلة لتقييم مقدم الخدمة قبل اعتماد الطلب نهائياً.',
      referenceId: pendingRating.id,
      route: '/(drawer)/(tabs)/orders',
    });
    return { ok: true };
  }, [currentOrder, pushNotification]);

  const rateOrder = useCallback(
    async (dto: RatingDto): Promise<{ ok: boolean; error?: string }> => {
      const { ok, error } = await submitRating({
        requestId: dto.order_id,
        score: dto.stars,
        comment: dto.comment,
        tags: dto.tags,
      });
      // ALREADY_RATED: التقييم محفوظ سابقاً، نعتبرها نجاحاً ونزامن السجل
      if (!ok && !(error ?? '').includes('ALREADY_RATED')) {
        logError('[Supabase][rateOrder] فشل حفظ التقييم:', error);
        return { ok: false, error: orderErrorMessage(error) };
      }

      setOrderHistory((prev) =>
        prev.map((o) =>
          o.id === dto.order_id
            ? {
                ...o,
                customer_rating: dto.stars,
                customer_comment: dto.comment ?? null,
                customer_tags: dto.tags ?? [],
                // إرسال التقييم لا يعني أن الخدمة اكتملت؛ السيرفر وحده يغيّر الحالة عند اكتمال المسار.
                status: o.status,
                rating_deadline: null,
                rating_auto_approved: false,
                updated_at: new Date().toISOString(),
              }
            : o,
        ),
      );
      // السيرفر هو من يحدد الحالة النهائية (completed عند تقييم الزبون): نزامن السجل حتى ينتقل الطلب لمكانه الصحيح.
      void refreshOrderHistory();
      return { ok: true };
    },
    [refreshOrderHistory],
  );

  useEffect(() => {
    let cancelled = false;
    if (!user?.id) {
      void Promise.resolve().then(() => {
        if (!cancelled) setOrderHistory([]);
      });
      return () => {
        cancelled = true;
      };
    }
    void Promise.resolve().then(() => {
      if (!cancelled) void refreshOrderHistory();
    });
    return () => {
      cancelled = true;
    };
  }, [user?.id, refreshOrderHistory]);

  // رسائل النظام (إنهاء الخدمة / تقييم الطرفين / اعتماد الطلب) تعني أن حالة طلب تغيّرت عند الطرف الآخر:
  // نحدّث السجل ليظهر الطلب بمكانه الصحيح (بانتظار التقييم / السابقة) بدون إعادة تشغيل التطبيق.
  useEffect(() => {
    if (!user?.id) return;
    let timer: ReturnType<typeof setTimeout> | null = null;
    const channel = createRealtimeChannel(`order-state:${user.id}`)
      .on('postgres_changes', { event: 'INSERT', schema: 'public', table: 'messages' }, (payload) => {
        if ((payload.new as { message_type?: string } | undefined)?.message_type !== 'system') return;
        if (timer) clearTimeout(timer);
        timer = setTimeout(() => void refreshOrderHistory(), 500);
      })
      .subscribe();
    return () => {
      if (timer) clearTimeout(timer);
      void supabase.removeChannel(channel);
    };
  }, [user?.id, refreshOrderHistory]);

  // تذكير قبل 24 ساعة من انتهاء مهلة التقييم؛ وعند الانتهاء نترك السيرفر يعتمد الطلب
  useEffect(() => {
    const check = () => {
      const now = Date.now();
      let needsServerFinalize = false;

      setOrderHistory((prev) => {
        let changed = false;
        const next = prev.map((o) => {
          if (!o.rating_deadline || o.customer_rating) return o;
          const remainingMs = new Date(o.rating_deadline).getTime() - now;

          if (remainingMs > 0 && remainingMs <= 24 * 60 * 60 * 1000 && !o.rating_reminder_sent) {
            changed = true;
            pushNotification({
              type: 'rating_reminder',
              title: 'ما نسيت تقيّم؟',
              body: 'باقي أقل من 24 ساعة عشان تقيّم آخر طلب قبل ما يُعتمد تلقائياً.',
              referenceId: o.id,
              route: '/(drawer)/(tabs)/orders',
            });
            return { ...o, rating_reminder_sent: true };
          }

          if (remainingMs <= 0) needsServerFinalize = true;
          return o;
        });
        return changed ? next : prev;
      });

      if (needsServerFinalize) {
        void refreshOrderHistory().then(() =>
          pushNotification({
            type: 'rating_auto_approved',
            title: 'تم اعتماد الطلب تلقائياً',
            body: 'انتهت مهلة التقييم بدون تقييم فعلي، فتم اعتماد الطلب تلقائياً كمكتمل.',
            route: '/(drawer)/(tabs)/orders',
          }),
        );
      }
    };

    check();
    const interval = setInterval(check, 60 * 1000);
    return () => clearInterval(interval);
  }, [pushNotification, refreshOrderHistory]);

  const addFirstSkill = useCallback(
    async (skill: ProviderSkill & { price_min?: number; price_max?: number }, onRetry?: (retryNumber: number) => void): Promise<{ welcomeBonus: boolean; clarificationQuestion?: string; error?: string }> => {
      const currentProfile = myProviderProfile;
      const isFirstSkill = !currentProfile || currentProfile.skills.length === 0;

      const response = await api.providerServices.create({
        description: skill.description?.trim() || skill.name.trim(),
        experience_years: skill.years_of_experience ?? 0,
        price_min: skill.price_min ?? 0,
        price_max: skill.price_max ?? 0,
city: skill.city?.trim() || DEFAULT_CITY,
area: skill.area?.trim() || '',
service_area: skill.service_area?.trim() || '',
additional_info: skill.additional_info?.trim() || '',
      });

      if (!response.success) {
        pushNotification({
          type: 'order_cancelled',
          title: 'تعذر إضافة الخدمة',
          body: response.error.message,
          route: '/orders/become-provider',
        });
        return { welcomeBonus: false, error: response.error.message };
      }

      // مصدر الحقيقة هو قاعدة البيانات: أعد تحميل الملف بعد نجاح الحفظ بدل إضافة مهارة محلية.
      if (user?.id) {
        await loadMyProviderProfile(user.id);
      }

      // مكافأة الانضمام تُمنح من السيرفر (مرة واحدة، والمبلغ من الإعدادات)
      let welcomeBonus = false;
      if (isFirstSkill) {
        const bonus = await claimWelcomeBonus();
        if (bonus.error) {
          logError('[Supabase][welcomeBonus] فشل منح المكافأة:', bonus.error);
        } else if (bonus.granted) {
          welcomeBonus = true;
          setMyProviderProfile((prev) => (prev ? { ...prev, welcome_bonus_received: true } : prev));
          await refreshWallet();
          pushNotification({
            type: 'welcome_bonus',
            title: 'مبروك! مكافأة انضمام',
            body: `حصلت على ${bonus.amount} ل.س كمكافأة انضمام.`,
            route: '/(drawer)/(tabs)/wallet',
          });
        }
      }
      return { welcomeBonus };
    },
    [myProviderProfile, refreshWallet, pushNotification, loadMyProviderProfile, user],
  );

  const removeProviderSkill = useCallback(async (skillId: string): Promise<{ ok: boolean; error?: string }> => {
    const result = await api.providerServices.remove(skillId);
    if (!result.success) {
      return { ok: false, error: result.error.message };
    }

    setMyProviderProfile((prev) =>
      prev ? { ...prev, skills: prev.skills.filter((skill) => skill.id !== skillId) } : prev,
    );
    return { ok: true };
  }, []);

  const providerProfileUserId = user?.id;

  const updateProviderProfile = useCallback(
    async (patch: Partial<MyProviderProfile>): Promise<{ ok: boolean; error?: string }> => {
      if (!providerProfileUserId) {
        return { ok: false, error: 'انتهت جلسة الدخول. سجّل الدخول مجدداً ثم حاول مرة أخرى.' };
      }
      if (!myProviderProfile) {
        return { ok: false, error: 'لم يتم العثور على ملف مقدم الخدمة.' };
      }

      try {
        if (patch.skills !== undefined) {
          const persistedSkills = patch.skills.filter(
            (skill) => skill.id && !skill.id.startsWith('skill_'),
          );
          const results = await Promise.all(
            persistedSkills.map((skill) =>
              api.providerServices.update(skill.id, {
                description: skill.description?.trim() || skill.name.trim(),
                city: skill.city?.trim() || DEFAULT_CITY,
                area: skill.area?.trim() || '',
                service_area: skill.service_area?.trim() || '',
                additional_info: skill.additional_info,
              }),
            ),
          );
          const failed = results.find((result) => !result.success);
          if (failed && !failed.success) {
            logError('[Supabase][providerServices] فشل حفظ تعديلات المهارات:', failed.error.message);
            await loadMyProviderProfile(providerProfileUserId);
            return { ok: false, error: failed.error.message };
          }
        }

        if (patch.bio !== undefined || patch.is_available !== undefined) {
          const profileUpdates = {
            ...(patch.bio !== undefined ? { bio: patch.bio?.trim() || null } : {}),
            ...(patch.is_available !== undefined ? { is_available: patch.is_available } : {}),
          };

          // UPDATE فقط: لا نحدّث user_id ولا نحتاج صلاحية UPDATE عليه.
          let { data, error } = await supabase
            .from('provider_profiles')
            .update(profileUpdates)
            .eq('user_id', providerProfileUserId)
            .select('user_id')
            .single();

          // نسمح بالـ INSERT فقط عندما يؤكد PostgREST أن الصف غير موجود.
          const profileRowMissing =
            error?.code === 'PGRST116' &&
            /0 rows/i.test(`${error.details ?? ''} ${error.message ?? ''}`);

          if (profileRowMissing) {
            const { error: insertError } = await supabase
              .from('provider_profiles')
              .insert({ user_id: providerProfileUserId })
              .select('user_id')
              .single();

            if (insertError && insertError.code !== '23505') {
              error = insertError;
              data = null;
            } else {
              // إذا سبقنا طلب متزامن وأنشأ الصف، فالتحديث التالي يعالجه أيضاً.
              const retry = await supabase
                .from('provider_profiles')
                .update(profileUpdates)
                .eq('user_id', providerProfileUserId)
                .select('user_id')
                .single();
              data = retry.data;
              error = retry.error;
            }
          }

          if (error || !data) {
            logError('[Supabase][providerProfile] فشل حفظ تعديل الملف:', error);
            if (patch.skills !== undefined) await loadMyProviderProfile(providerProfileUserId);
            return {
              ok: false,
              error: error
                ? getUserMessage(error, 'generic')
                : 'لم يتم العثور على ملف مقدم الخدمة لحفظ التعديلات.',
            };
          }
        }

        setMyProviderProfile((prev) => (prev ? { ...prev, ...patch } : prev));
        return { ok: true };
      } catch (error) {
        logError('[Supabase][providerProfile] خطأ غير متوقع أثناء حفظ التعديلات:', error);
        if (patch.skills !== undefined) {
          try {
            await loadMyProviderProfile(providerProfileUserId);
          } catch (refreshError) {
            logError('[Supabase][providerProfile] تعذر تحديث البيانات بعد فشل الحفظ:', refreshError);
          }
        }
        return { ok: false, error: getUserMessage(error, 'generic') };
      }
    },
    [myProviderProfile, providerProfileUserId, loadMyProviderProfile],
  );

  const toggleAvailability = useCallback(() => {
    setMyProviderProfile((prev) => {
      if (!prev) return null;

      const nextAvailable = !prev.is_available;

      if (user?.id) {
        void supabase
          .from('provider_profiles')
          .update({ is_available: nextAvailable })
          .eq('user_id', user.id)
          .then(({ error }) => {
            if (error) {
              logError('[Supabase][providerProfile] فشل حفظ حالة التوفر:', error.message);
            }
          });
      }

      return { ...prev, is_available: nextAvailable };
    });
  }, [user]);

  const estimateCommission = useCallback(
    (messages: ChatMessage[]) => estimateCommissionFromChat(messages),
    [],
  );

  const getOrderById = useCallback(
    (orderId: string) => orderHistory.find((o) => o.id === orderId),
    [orderHistory],
  );

  const isLowBalance = balance > 0 && balance < LOW_BALANCE_THRESHOLD;
  const isCriticalBalance = balance < CRITICAL_BALANCE_THRESHOLD;
  const isVerified = verificationStatus === 'verified';

  const value = useMemo<OrderContextValue>(
    () => ({
      currentOrder,
      candidates,
      allProviders,
      activeChats,
      agreedProviderId,
      approvalRemainingSeconds,
      orderHistory,
      myProviderProfile,
      providerProfileLoading,
      providerProfileLoadFailed,
      refreshMyProviderProfile,
      hasProviderProfile: !!myProviderProfile && myProviderProfile.skills.length > 0,
      welcomeBonusReceived: myProviderProfile?.welcome_bonus_received ?? false,
      balance,
      transactions,
      walletLoadFailed,
      refreshWallet,
      isLowBalance,
      isCriticalBalance,
      verificationStatus,
      isVerified,
      verificationRequest,
      reports,
      blockedProviderIds,
      notifications,
      unreadNotificationsCount,
      markNotificationRead,
      markAllNotificationsRead,
      clearNotification,
      clearAllNotifications,
      hasAcceptedDisclaimer,
      acceptDisclaimer,
      analyzeOrderRequest,
      startOrder,
      setCandidates,
      resetOrder,
      openChat,
      closeChat,
      getThreadByProviderId,
      getProviderById,
      focusOrder,
      hasCompletedOrderWith,
      requestProviderAgain,
      customerAgrees,
      customerCancelsAgreement,
      providerRespondsToAgreement,
      completeOrder,
      refreshOrderHistory,
      rateOrder,
      addFirstSkill,
      removeProviderSkill,
      updateProviderProfile,
      toggleAvailability,
      topUp,
      submitVerification,
      resetVerification,
      submitReport,
      reportNonExecution,
      blockProvider,
      unblockProvider,
      isProviderBlocked,
      estimateCommission,
      getOrderById,
    }),
    [
      currentOrder,
      candidates,
      allProviders,
      activeChats,
      agreedProviderId,
      approvalRemainingSeconds,
      orderHistory,
      myProviderProfile,
      providerProfileLoading,
      providerProfileLoadFailed,
      refreshMyProviderProfile,
      balance,
      transactions,
      walletLoadFailed,
      refreshWallet,
      isLowBalance,
      isCriticalBalance,
      verificationStatus,
      isVerified,
      verificationRequest,
      reports,
      blockedProviderIds,
      notifications,
      unreadNotificationsCount,
      markNotificationRead,
      markAllNotificationsRead,
      clearNotification,
      clearAllNotifications,
      hasAcceptedDisclaimer,
      acceptDisclaimer,
      analyzeOrderRequest,
      startOrder,
      setCandidates,
      resetOrder,
      openChat,
      closeChat,
      getThreadByProviderId,
      getProviderById,
      focusOrder,
      hasCompletedOrderWith,
      requestProviderAgain,
      customerAgrees,
      customerCancelsAgreement,
      providerRespondsToAgreement,
      completeOrder,
      refreshOrderHistory,
      rateOrder,
      addFirstSkill,
      removeProviderSkill,
      updateProviderProfile,
      toggleAvailability,
      topUp,
      submitVerification,
      resetVerification,
      submitReport,
      reportNonExecution,
      blockProvider,
      unblockProvider,
      isProviderBlocked,
      estimateCommission,
      getOrderById,
    ],
  );

  return <OrderContext.Provider value={value}>{children}</OrderContext.Provider>;
}

export function useOrder(): OrderContextValue {
  const ctx = useContext(OrderContext);
  if (!ctx) {
    throw new Error('useOrder must be used within an <OrderProvider>');
  }
  return ctx;
}
