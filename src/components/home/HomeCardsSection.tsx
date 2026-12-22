// ===============================================================
// شرح الملف: قسم بطاقات الرئيسية (النسخة 2): طلبات الناس وخدمات المقدّمين كبطاقات.
// يظهر فقط عندما يكون مفتاح home_v2_enabled مفعّلاً في app_settings؛ وإلا تبقى الرئيسية القديمة كما هي.
// بطاقة الطلب: بدون أي زر، وتحتها سطر صغير؛ لأن الطلب يُبحث له عن مقدّمين تلقائياً عبر نظام المطابقة.
// بطاقة الخدمة المعروضة: زر "تواصل معي" يفتح محادثة مع مقدّم الخدمة (طلب مباشر مُنشأ في السيرفر)،
// ثم نركّز التطبيق على هذا الطلب (focusOrder) ونفتح شاشة المحادثة المعتادة التي فيها «تم الاتفاق».
// التطبيق يتعامل مع طلب واحد في كل مرة: فتح محادثة مباشرة جديدة يستبدل الطلب الحالي في الواجهة.
//
// التمرير اللانهائي والتحديث:
//  - الصفحة PAGE_SIZE بطاقة؛ الصفحة التالية بمؤشر (تاريخ ومعرّف آخر بطاقة) فلا تتكرر بطاقة ولا تنقص.
//  - الشاشة الأم (index.tsx) تملك الـ ScrollView، وتستدعي loadMore() قرب آخر القائمة و refresh() عند السحب للتحديث،
//    عبر الـ ref (HomeCardsHandle).
//  - لا تحديث لحظي تلقائي: تُجلب الصفحة الأولى عند فتح الشاشة (إذا مرّ أكثر من دقيقة)، وعند تغيير البحث/الفلتر، وعند السحب للتحديث.
//  - نتيجة قديمة (بعد تغيّر البحث/الفلتر/التحديث) تُهمَل عبر رقم الجيل generationRef.
//
// بحث الرئيسية يبحث في الخدمات والطلبات المعروضة فقط. عند انتهاء نتائج البحث (أو عدم وجودها) نعرض
// زر «لم تجد طلبك ؟ دعنا نبحث لك» الذي يفتح شاشة «اطلب خدمة» (البحث الذكي) ونص البحث جاهز في حقل الوصف.
// ===============================================================

import { AppButton } from '@/components/ui/AppButton';
import { AppCard } from '@/components/ui/AppCard';
import { GuardedPressable } from '@/components/ui/GuardedPressable';
import { Colors, FontSizes, FontWeights, Radii, Spacing } from '@/constants/theme';
import { useOrder } from '@/context/OrderContext';
import { useTheme } from '@/hooks/use-theme';
import {
  fetchHomeCardsPage,
  homeCardId,
  startDirectConversation,
  type DirectConversationErrorCode,
  type HomeCard,
} from '@/services/homeCards';
import Ionicons from '@expo/vector-icons/Ionicons';
import { router, useFocusEffect } from 'expo-router';
import {
  forwardRef,
  useCallback,
  useEffect,
  useImperativeHandle,
  useRef,
  useState,
} from 'react';
import { ActivityIndicator, StyleSheet, Text, TextInput, View } from 'react-native';

/** ما تستدعيه الشاشة الأم على القسم. */
export interface HomeCardsHandle {
  /** سحب للتحديث: يجلب الصفحة الأولى من جديد؛ يكتمل الوعد بعد وصول النتيجة. */
  refresh: () => Promise<void>;
  /** يجلب الصفحة التالية إن وُجدت (يتجاهل الاستدعاء إذا كان هناك جلب جارٍ أو لا يوجد المزيد). */
  loadMore: () => void;
}

type Filter = 'all' | 'request' | 'offer';

/** عدد البطاقات في كل صفحة (السيرفر لا يسمح بأكثر من 50). للتجربة بقاعدة بيانات صغيرة يمكن خفضه مؤقتاً (مثلاً 3). */
const PAGE_SIZE = 30;
/** إذا عدنا للشاشة خلال هذه المدة ولم يتغير البحث/الفلتر لا نعيد الجلب (يحافظ على مكان التمرير). */
const FRESH_MS = 60_000;

const FILTERS: { key: Filter; label: string }[] = [
  { key: 'all', label: 'الكل' },
  { key: 'request', label: 'مطلوب' },
  { key: 'offer', label: 'معروض' },
];

// رسائل الأخطاء للمستخدم. نقص رصيد مقدّم الخدمة يظهر كـ "غير متاحة" بدون كشف محفظته.
const DIRECT_ERROR_TEXT: Record<DirectConversationErrorCode | 'open_failed', string> = {
  blocked_by_me: 'لقد حظرت مقدم الخدمة هذا. فك الحظر لتتمكن من التواصل معه.',
  unavailable: 'هذه الخدمة غير متاحة حالياً.',
  own_service: 'هذه خدمتك أنت.',
  inactive: 'حسابك غير نشط حالياً، لا يمكنك بدء محادثة.',
  not_authenticated: 'انتهت جلسة الدخول. سجّل الدخول من جديد.',
  error: 'تعذر فتح المحادثة، حاول مرة أخرى.',
  open_failed: 'فُتحت المحادثة لكن تعذّر عرضها الآن، حاول مرة أخرى بعد قليل.',
};

const cardKey = (card: HomeCard): string =>
  card.kind === 'request' ? `r_${card.requestId}` : `o_${card.serviceId}`;

const kindFor = (filter: Filter): 'request' | 'offer' | undefined =>
  filter === 'all' ? undefined : filter;

function timeAgo(iso: string): string {
  const minutes = Math.floor((Date.now() - new Date(iso).getTime()) / 60000);
  if (!Number.isFinite(minutes) || minutes < 1) return 'الآن';
  if (minutes < 60) return `قبل ${minutes} دقيقة`;
  const hours = Math.floor(minutes / 60);
  if (hours < 24) return `قبل ${hours} ساعة`;
  return `قبل ${Math.floor(hours / 24)} يوم`;
}

export const HomeCardsSection = forwardRef<HomeCardsHandle>(function HomeCardsSection(_props, ref) {
  const theme = useTheme();
  const scheme = Colors[theme];
  const { focusOrder } = useOrder();

  const [cards, setCards] = useState<HomeCard[]>([]);
  const [loading, setLoading] = useState(true);
  const [loadFailed, setLoadFailed] = useState(false);
  const [loadingMore, setLoadingMore] = useState(false);
  const [loadMoreFailed, setLoadMoreFailed] = useState(false);
  const [hasMore, setHasMore] = useState(false);
  const [query, setQuery] = useState('');
  const [debouncedQuery, setDebouncedQuery] = useState('');
  const [filter, setFilter] = useState<Filter>('all');
  const [busyKey, setBusyKey] = useState<string | null>(null);
  const [notes, setNotes] = useState<Record<string, string>>({});

  // مراجع تحمل آخر قيمة (الدوال تُستدعى من الشاشة الأم أثناء التمرير، فنتجنب القيم القديمة)
  const generationRef = useRef(0);
  const cardsRef = useRef<HomeCard[]>([]);
  const hasMoreRef = useRef(false);
  const loadingFirstRef = useRef(true);
  const loadingMoreRef = useRef(false);
  const loadMoreFailedRef = useRef(false);
  const queryRef = useRef('');
  const filterRef = useRef<Filter>('all');
  const lastLoadedRef = useRef<{ at: number; query: string; filter: Filter } | null>(null);

  useEffect(() => {
    cardsRef.current = cards;
  }, [cards]);
  useEffect(() => {
    queryRef.current = debouncedQuery;
  }, [debouncedQuery]);
  useEffect(() => {
    filterRef.current = filter;
  }, [filter]);

  const updateHasMore = useCallback((value: boolean) => {
    hasMoreRef.current = value;
    setHasMore(value);
  }, []);

  // تأخير بسيط للبحث حتى لا نرسل طلباً مع كل حرف.
  useEffect(() => {
    const id = setTimeout(() => setDebouncedQuery(query.trim()), 350);
    return () => clearTimeout(id);
  }, [query]);

  // جلب الصفحة الأولى. reset=true: بحث/فلتر جديد (نفرّغ القائمة ونُظهر التحميل)؛ false: تحديث مع إبقاء القائمة الحالية حتى تصل النتيجة.
  const reload = useCallback(
    async (searchText: string, activeFilter: Filter, reset: boolean): Promise<void> => {
      const generation = ++generationRef.current;
      // أي جلب "المزيد" جارٍ صار قديماً
      loadingMoreRef.current = false;
      setLoadingMore(false);
      loadMoreFailedRef.current = false;
      setLoadMoreFailed(false);
      setLoadFailed(false);
      if (reset) {
        cardsRef.current = [];
        setCards([]);
        updateHasMore(false);
      }
      loadingFirstRef.current = true;
      if (reset || cardsRef.current.length === 0) setLoading(true);

      const result = await fetchHomeCardsPage({
        query: searchText,
        kind: kindFor(activeFilter),
        limit: PAGE_SIZE,
      });
      if (generation !== generationRef.current) return; // نتيجة قديمة

      loadingFirstRef.current = false;
      setLoading(false);
      if (!result) {
        setLoadFailed(true);
        return;
      }
      cardsRef.current = result;
      setCards(result);
      updateHasMore(result.length >= PAGE_SIZE);
      lastLoadedRef.current = { at: Date.now(), query: searchText, filter: activeFilter };
    },
    [updateHasMore],
  );

  // الصفحة التالية بالمؤشر (تاريخ ومعرّف آخر بطاقة)
  const loadMore = useCallback(() => {
    if (
      loadingFirstRef.current ||
      loadingMoreRef.current ||
      loadMoreFailedRef.current ||
      !hasMoreRef.current
    ) {
      return;
    }
    const last = cardsRef.current[cardsRef.current.length - 1];
    const lastId = last ? homeCardId(last) : null;
    if (!last || !lastId) return;

    const generation = generationRef.current;
    loadingMoreRef.current = true;
    setLoadingMore(true);

    void (async () => {
      const result = await fetchHomeCardsPage({
        query: queryRef.current,
        kind: kindFor(filterRef.current),
        limit: PAGE_SIZE,
        before: { createdAt: last.createdAt, id: lastId },
      });
      if (generation !== generationRef.current) return; // تغيّر البحث/الفلتر/التحديث أثناء الانتظار

      loadingMoreRef.current = false;
      setLoadingMore(false);
      if (!result) {
        // نوقف التحميل التلقائي حتى يضغط المستخدم "إعادة المحاولة" (لا نكرر الطلب مع كل تمرير)
        loadMoreFailedRef.current = true;
        setLoadMoreFailed(true);
        return;
      }
      const seen = new Set(cardsRef.current.map(cardKey));
      const next = [...cardsRef.current, ...result.filter((c) => !seen.has(cardKey(c)))];
      cardsRef.current = next;
      setCards(next);
      updateHasMore(result.length >= PAGE_SIZE);
    })();
  }, [updateHasMore]);

  const retryLoadMore = useCallback(() => {
    loadMoreFailedRef.current = false;
    setLoadMoreFailed(false);
    loadMore();
  }, [loadMore]);

  useImperativeHandle(
    ref,
    () => ({
      refresh: () => reload(queryRef.current, filterRef.current, false),
      loadMore,
    }),
    [reload, loadMore],
  );

  // عند فتح الشاشة أو تغيّر البحث/الفلتر
  useFocusEffect(
    useCallback(() => {
      const last = lastLoadedRef.current;
      const sameQuery = !!last && last.query === debouncedQuery && last.filter === filter;
      const fresh = sameQuery && Date.now() - (last?.at ?? 0) < FRESH_MS && cardsRef.current.length > 0;
      if (!fresh) void reload(debouncedQuery, filter, !sameQuery);
      return undefined;
    }, [debouncedQuery, filter, reload]),
  );

  // "تواصل معي" على بطاقة خدمة: نفتح المحادثة في السيرفر، نركّز التطبيق على طلبها، ثم نفتح شاشة المحادثة.
  const handleContact = async (card: HomeCard) => {
    const key = cardKey(card);
    if (busyKey || !card.serviceId) return;
    setBusyKey(key);
    setNotes((prev) => {
      const next = { ...prev };
      delete next[key];
      return next;
    });

    const result = await startDirectConversation(card.serviceId);
    if (!result.ok) {
      setBusyKey(null);
      if (result.code === 'unavailable') {
        const next = cardsRef.current.filter((c) => cardKey(c) !== key);
        cardsRef.current = next;
        setCards(next);
      }
      setNotes((prev) => ({ ...prev, [key]: DIRECT_ERROR_TEXT[result.code] }));
      return;
    }

    const focused = await focusOrder(result.requestId);
    setBusyKey(null);
    if (!focused) {
      setNotes((prev) => ({ ...prev, [key]: DIRECT_ERROR_TEXT.open_failed }));
      return;
    }
    router.push({ pathname: '/orders/chat', params: { provider_id: result.providerId } });
  };

  // «لم تجد طلبك ؟ دعنا نبحث لك»: ننقل المستخدم لشاشة «اطلب خدمة» ونص بحثه جاهز في حقل الوصف
  const handleSearchForMe = () => {
    router.push({ pathname: '/orders/create', params: { prefill: debouncedQuery } });
  };

  // نعرض الزر فقط عندما يكون هناك نص بحث وانتهت النتائج (أو لا توجد نتائج) وبدون أخطاء تحميل
  const showSearchCta =
    debouncedQuery.length > 0 && !loading && !loadingMore && !hasMore && !loadFailed && !loadMoreFailed;

  const renderCard = (card: HomeCard) => {
    const key = cardKey(card);
    const isRequest = card.kind === 'request';
    const accent = isRequest ? scheme.primary : scheme.success;
    const hasRating = !isRequest && card.ratingAvg !== null && (card.ratingCount ?? 0) > 0;
    const note = notes[key];

    return (
      <AppCard key={key} padding="four" elevation="sm" style={styles.card}>
        <View style={styles.cardTop}>
          <View style={[styles.chip, { backgroundColor: `${accent}18` }]}>
            <Text style={[styles.chipText, { color: accent }]}>{isRequest ? 'مطلوب' : 'معروض'}</Text>
          </View>
          {card.urgency === 'urgent' && (
            <View style={[styles.chip, { backgroundColor: `${scheme.danger}18` }]}>
              <Text style={[styles.chipText, { color: scheme.danger }]}>عاجل</Text>
            </View>
          )}
          <Text style={[styles.timeText, { color: scheme.textTertiary }]}>{timeAgo(card.createdAt)}</Text>
        </View>

        <Text style={[styles.cardTitle, { color: scheme.text }]}>{card.title}</Text>

        {(card.region || hasRating) && (
          <View style={styles.metaRow}>
            {card.region ? (
              <View style={styles.metaItem}>
                <Ionicons name="location-outline" size={14} color={scheme.textSecondary} />
                <Text style={[styles.metaText, { color: scheme.textSecondary }]}>{card.region}</Text>
              </View>
            ) : null}
            {hasRating ? (
              <View style={styles.metaItem}>
                <Ionicons name="star" size={14} color={scheme.warning} />
                <Text style={[styles.metaText, { color: scheme.textSecondary }]}>
                  {(card.ratingAvg as number).toFixed(1)}
                </Text>
              </View>
            ) : null}
          </View>
        )}

        {isRequest && (
          <Text style={[styles.infoText, { color: scheme.textTertiary }]}>
            {card.isMine ? 'هذا طلبك. تم عرضه على مقدمي الخدمة' : 'تم عرض هذا الطلب على مقدمي الخدمة'}
          </Text>
        )}
        {!isRequest && card.isMine && (
          <Text style={[styles.infoText, { color: scheme.textTertiary }]}>هذه خدمتك</Text>
        )}
        {!isRequest && !card.isMine && card.serviceId ? (
          <AppButton
            title="تواصل معي"
            size="sm"
            variant="primary"
            fullWidth={false}
            disabled={busyKey !== null}
            loading={busyKey === key}
            onPress={() => void handleContact(card)}
            style={styles.cardButton}
          />
        ) : null}
        {note ? <Text style={[styles.noteText, { color: scheme.danger }]}>{note}</Text> : null}
      </AppCard>
    );
  };

  return (
    <View style={styles.section}>
      <View style={styles.header}>
        <Ionicons name="apps-outline" size={20} color={scheme.primary} />
        <Text style={[styles.headerTitle, { color: scheme.text }]}>الطلبات والخدمات</Text>
      </View>

      <TextInput
        value={query}
        onChangeText={setQuery}
        placeholder="ابحث في الخدمات والطلبات المعروضة"
        placeholderTextColor={scheme.textTertiary}
        returnKeyType="search"
        maxLength={50}
        style={[
          styles.searchInput,
          { color: scheme.text, borderColor: scheme.border, backgroundColor: scheme.backgroundElevated },
        ]}
      />

      <View style={styles.filtersRow}>
        {FILTERS.map((f) => {
          const selected = filter === f.key;
          return (
            <GuardedPressable
              key={f.key}
              accessibilityRole="button"
              accessibilityLabel={f.label}
              onPress={() => setFilter(f.key)}
              style={[
                styles.filterChip,
                {
                  backgroundColor: selected ? scheme.primary : 'transparent',
                  borderColor: selected ? scheme.primary : scheme.border,
                },
              ]}
            >
              <Text
                style={[
                  styles.filterText,
                  { color: selected ? scheme.primaryContrast : scheme.textSecondary },
                ]}
              >
                {f.label}
              </Text>
            </GuardedPressable>
          );
        })}
      </View>

      {loadFailed && cards.length > 0 ? (
        <Text style={[styles.noteText, styles.failNote, { color: scheme.danger }]}>
          تعذر تحديث القائمة. اسحب للأسفل لإعادة المحاولة.
        </Text>
      ) : null}

      {loading && cards.length === 0 ? (
        <ActivityIndicator style={styles.loader} color={scheme.primary} />
      ) : cards.length === 0 ? (
        <Text style={[styles.emptyText, { color: scheme.textSecondary }]}>
          {loadFailed
            ? 'تعذر تحميل القائمة. اسحب للأسفل لإعادة المحاولة.'
            : debouncedQuery
              ? 'لا توجد نتائج مطابقة لبحثك'
              : 'لا توجد طلبات أو خدمات حالياً'}
        </Text>
      ) : (
        <View style={styles.list}>{cards.map(renderCard)}</View>
      )}

      {loadingMore ? <ActivityIndicator style={styles.footer} color={scheme.primary} /> : null}
      {loadMoreFailed ? (
        <GuardedPressable
          accessibilityRole="button"
          accessibilityLabel="إعادة المحاولة"
          onPress={retryLoadMore}
          style={styles.footer}
        >
          <Text style={[styles.footerText, { color: scheme.primary }]}>
            تعذر تحميل المزيد. اضغط للمحاولة مرة أخرى
          </Text>
        </GuardedPressable>
      ) : null}
      {!hasMore && !loadingMore && !loadMoreFailed && cards.length > PAGE_SIZE ? (
        <Text style={[styles.footerText, styles.footer, { color: scheme.textTertiary }]}>
          وصلت لنهاية القائمة
        </Text>
      ) : null}

      {showSearchCta ? (
        <View style={styles.ctaWrap}>
          <AppButton
            title="لم تجد طلبك ؟ دعنا نبحث لك"
            size="md"
            variant="secondary"
            onPress={handleSearchForMe}
          />
        </View>
      ) : null}
    </View>
  );
});

const styles = StyleSheet.create({
  section: { paddingHorizontal: Spacing.four },
  header: {
    flexDirection: 'row',
    alignItems: 'center',
    gap: Spacing.two,
    marginBottom: Spacing.three,
    paddingHorizontal: Spacing.two,
  },
  headerTitle: {
    fontSize: FontSizes.lg,
    fontWeight: FontWeights.bold,
    writingDirection: 'rtl',
  },
  searchInput: {
    height: 44,
    borderWidth: 1,
    borderRadius: Radii.lg,
    paddingHorizontal: Spacing.four,
    fontSize: FontSizes.base,
    textAlign: 'right',
    writingDirection: 'rtl',
    marginBottom: Spacing.three,
  },
  filtersRow: {
    flexDirection: 'row',
    gap: Spacing.two,
    marginBottom: Spacing.four,
  },
  filterChip: {
    paddingHorizontal: Spacing.four,
    paddingVertical: Spacing.two,
    borderRadius: Radii.full,
    borderWidth: 1,
  },
  filterText: {
    fontSize: FontSizes.sm,
    fontWeight: FontWeights.semibold,
    writingDirection: 'rtl',
  },
  loader: { marginVertical: Spacing.six },
  emptyText: {
    textAlign: 'center',
    fontSize: FontSizes.base,
    writingDirection: 'rtl',
    marginVertical: Spacing.six,
  },
  list: { gap: Spacing.three },
  card: { gap: Spacing.two },
  cardTop: {
    flexDirection: 'row',
    alignItems: 'center',
    gap: Spacing.two,
  },
  chip: {
    paddingHorizontal: Spacing.three,
    paddingVertical: Spacing.one,
    borderRadius: Radii.full,
  },
  chipText: {
    fontSize: FontSizes.xs,
    fontWeight: FontWeights.semibold,
    writingDirection: 'rtl',
  },
  timeText: {
    flex: 1,
    fontSize: FontSizes.xs,
    textAlign: 'left',
    writingDirection: 'rtl',
  },
  cardTitle: {
    fontSize: FontSizes.base,
    lineHeight: FontSizes.lg + 6,
    textAlign: 'right',
    writingDirection: 'rtl',
  },
  metaRow: {
    flexDirection: 'row',
    alignItems: 'center',
    gap: Spacing.four,
  },
  metaItem: {
    flexDirection: 'row',
    alignItems: 'center',
    gap: Spacing.one,
  },
  metaText: {
    fontSize: FontSizes.xs,
    writingDirection: 'rtl',
  },
  infoText: {
    fontSize: FontSizes.xs,
    textAlign: 'right',
    writingDirection: 'rtl',
  },
  cardButton: { marginTop: Spacing.one },
  noteText: {
    fontSize: FontSizes.xs,
    lineHeight: FontSizes.sm + 4,
    textAlign: 'right',
    writingDirection: 'rtl',
  },
  failNote: { marginBottom: Spacing.three },
  footer: {
    alignItems: 'center',
    justifyContent: 'center',
    paddingVertical: Spacing.four,
  },
  footerText: {
    fontSize: FontSizes.xs,
    textAlign: 'center',
    writingDirection: 'rtl',
  },
  ctaWrap: { marginTop: Spacing.four },
});
