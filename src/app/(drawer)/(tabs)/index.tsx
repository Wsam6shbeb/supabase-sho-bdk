// ===============================================================
// شرح الملف: هذا الشاشة الرئيسية/نقطة الدخول.
// الهدف: توضيح وظيفة الملف ومهام الدوال دون تغيير منطق البرنامج.
// الدوال/الوظائف المعرّفة هنا: HomeTab، handleRequestService، handleProvideService.
// ملاحظة: التعليقات التالية للشرح فقط؛ لا تغيّر سلوك الكود.
// ===============================================================

// ═══════════════════════════════════════════════════════════
// الشاشة الرئيسية
// ═══════════════════════════════════════════════════════════

import { HomeCardsSection, type HomeCardsHandle } from '@/components/home/HomeCardsSection';
import { AppCard } from '@/components/ui/AppCard';
import { GuardedPressable } from '@/components/ui/GuardedPressable';
import { Colors, FontSizes, FontWeights, Radii, Spacing } from '@/constants/theme';
import { useOrder } from '@/context/OrderContext';
import { useAuth } from '@/hooks/use-auth';
import { useTheme } from '@/hooks/use-theme';
import { buildHomeFeed, type FeedEntry, type HomeFeedItem } from '@/domain/homeFeed';
import { t } from '@/i18n/ar';
import { fetchHomeFeedEntries } from '@/services/homeFeed';
import { supabase } from '@/services/supabase';
import Ionicons from '@expo/vector-icons/Ionicons';
import { router, useFocusEffect } from 'expo-router';
import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import {
    Dimensions,
    StyleSheet,
    FlatList,
    NativeScrollEvent,
    NativeSyntheticEvent,
    Pressable,
    RefreshControl,
    ScrollView,
    Text,
    View,
} from 'react-native';
import { SafeAreaView } from 'react-native-safe-area-context';

const { width: SCREEN_WIDTH } = Dimensions.get('window');
const TIP_CARD_WIDTH = SCREEN_WIDTH - Spacing.four * 2 - Spacing.six;
const TIP_CARD_GAP = Spacing.three;

// كم قريباً من آخر المحتوى (بالنقاط) نبدأ جلب الصفحة التالية من البطاقات
const LOAD_MORE_THRESHOLD = 400;


// [شرح الدالة: HomeTab] يعرض الصفحة الرئيسية للمستخدم والإجراءات الأساسية مثل طلب أو تقديم خدمة.
export default function HomeTab() {
  const theme = useTheme();
  const scheme = Colors[theme];
  const { user } = useAuth();
  const { hasProviderProfile, myProviderProfile, toggleAvailability, unreadNotificationsCount } = useOrder();

  const fallbackTips = useMemo(() => [
    t('home.tip1'), t('home.tip2'), t('home.tip3'), t('home.tip4'),
    t('home.tip5'), t('home.tip6'), t('home.tip7'),
  ], []);
  const [tips, setTips] = useState<string[]>(fallbackTips);
  const [feedEntries, setFeedEntries] = useState<FeedEntry[]>([]);
  const feed = useMemo(() => buildHomeFeed(feedEntries, tips), [feedEntries, tips]);
  const [tipIntervalMs, setTipIntervalMs] = useState(6000);
  const [currentTipIndex, setCurrentTipIndex] = useState(0);
  // مفتاح تفعيل الرئيسية الجديدة (بطاقات). مطفي افتراضياً فتبقى الرئيسية القديمة كما هي.
  const [homeV2, setHomeV2] = useState(false);
  // الرئيسية الجديدة: السحب للتحديث والتحميل عند آخر القائمة (الـ ScrollView هنا، والبطاقات في HomeCardsSection)
  const homeCardsRef = useRef<HomeCardsHandle>(null);
  const [homeRefreshing, setHomeRefreshing] = useState(false);

  const flatListRef = useRef<FlatList<HomeFeedItem>>(null);

  const handleHomeRefresh = useCallback(async () => {
    setHomeRefreshing(true);
    try {
      await homeCardsRef.current?.refresh();
    } finally {
      setHomeRefreshing(false);
    }
  }, []);

  const handleHomeScroll = useCallback(
    (event: NativeSyntheticEvent<NativeScrollEvent>) => {
      if (!homeV2) return;
      const { layoutMeasurement, contentOffset, contentSize } = event.nativeEvent;
      if (layoutMeasurement.height + contentOffset.y >= contentSize.height - LOAD_MORE_THRESHOLD) {
        homeCardsRef.current?.loadMore();
      }
    },
    [homeV2],
  );

  // Reload public tip settings whenever the home tab becomes active.
  // This lets dashboard edits appear without restarting the Metro app.
  useFocusEffect(
    useCallback(() => {
      let active = true;
      const loadTips = async () => {
        try {
          const { data, error } = await supabase
            .from('app_settings')
            .select('key, value')
            .in('key', ['home_tips', 'home_tips_interval_seconds', 'home_v2_enabled']);
          if (error || !active || !data) return;
          const values = Object.fromEntries(data.map((row) => [row.key, row.value]));
          if (active) setHomeV2(values.home_v2_enabled === true);
          const configuredTips = values.home_tips;
          if (Array.isArray(configuredTips)) {
            const visibleTips = configuredTips
              .filter((tip): tip is { text: string; enabled: boolean } =>
                !!tip && typeof tip === 'object' &&
                typeof (tip as { text?: unknown }).text === 'string' &&
                (tip as { text: string }).text.trim().length > 0 &&
                (tip as { enabled?: unknown }).enabled === true)
              .map((tip) => tip.text.trim());
            if (active) {
              setTips(visibleTips);
              setCurrentTipIndex(0);
              flatListRef.current?.scrollToOffset({ offset: 0, animated: false });
            }
          }
          const seconds = values.home_tips_interval_seconds;
          if (active && typeof seconds === 'number' && Number.isInteger(seconds) && seconds >= 3 && seconds <= 60) {
            setTipIntervalMs(seconds * 1000);
          }
        } catch {
          // Keep local fallback tips and the default six-second interval.
        }
      };
      const loadFeedEntries = async () => {
        const entries = await fetchHomeFeedEntries();
        if (active) setFeedEntries(entries);
      };
      void loadTips();
      void loadFeedEntries();
      return () => { active = false; };
    }, []),
  );

  // دوران تلقائي كل 6 ثوانٍ
  useEffect(() => {
    if (feed.length === 0) return;
    const interval = setInterval(() => {
      setCurrentTipIndex((prev) => {
        const next = (prev + 1) % feed.length;
        flatListRef.current?.scrollToIndex({
          index: next,
          animated: true,
        });
        return next;
      });
    }, tipIntervalMs);

    return () => clearInterval(interval);
  }, [feed.length, tipIntervalMs]);

// [شرح الدالة: handleRequestService] ينقل المستخدم إلى مسار طلب خدمة جديد.
  const handleRequestService = () => {
    router.push('/orders/create');
  };

// [شرح الدالة: handleProvideService] ينقل المستخدم إلى مسار تقديم/عرض خدمة.
  const handleProvideService = () => {
    if (hasProviderProfile) {
      router.push('/orders/edit-provider-profile');
    } else {
      router.push('/orders/become-provider');
    }
  };

  const onViewableItemsChanged = useCallback(
    ({ viewableItems }: { viewableItems: { index: number | null }[] }) => {
      if (viewableItems.length > 0 && viewableItems[0].index != null) {
        setCurrentTipIndex(viewableItems[0].index);
      }
    },
    [],
  );

  const viewabilityConfig = useMemo(
    () => ({ itemVisiblePercentThreshold: 50 }),
    [],
  );

  return (
    <SafeAreaView
      style={[styles.safe, { backgroundColor: 'transparent' }]}
      edges={['top']}
    >
      <ScrollView
        contentContainerStyle={styles.content}
        showsVerticalScrollIndicator={false}
        onScroll={handleHomeScroll}
        scrollEventThrottle={200}
        refreshControl={
          homeV2 ? (
            <RefreshControl refreshing={homeRefreshing} onRefresh={handleHomeRefresh} />
          ) : undefined
        }
      >
        {/* Greeting */}
        <View style={styles.greetingSection}>
          <View style={styles.greetingText}>
            <Text style={[styles.greeting, { color: scheme.textSecondary }]}>أهلاً</Text>
            <Text style={[styles.userName, { color: scheme.text }]}>
              {user?.name ?? 'بك'} 👋
            </Text>
          </View>
          <GuardedPressable
            accessibilityRole="button"
            accessibilityLabel="الإشعارات"
            onPress={() => router.push('/(drawer)/notifications')}
            style={[styles.notificationButton, { backgroundColor: scheme.backgroundElevated, borderColor: scheme.border }]}
          >
            <Ionicons name="notifications-outline" size={22} color={scheme.text} />
            {unreadNotificationsCount > 0 && (
              <View style={[styles.notificationBadge, { backgroundColor: scheme.danger }]}>
                <Text style={styles.notificationBadgeText}>
                  {unreadNotificationsCount > 9 ? '9+' : unreadNotificationsCount}
                </Text>
              </View>
            )}
          </GuardedPressable>
        </View>

        {/* Provider Availability */}
        {hasProviderProfile && (myProviderProfile?.skills.length ?? 0) > 0 && (
          <View style={styles.availabilitySection}>
            <View style={styles.availabilityInfo}>
              <View
                style={[
                  styles.availabilityStatusDot,
                  {
                    backgroundColor: myProviderProfile?.is_available
                      ? scheme.success
                      : scheme.textTertiary,
                  },
                ]}
              />
              <View style={styles.availabilityTextWrap}>
                <Text style={[styles.availabilityTitle, { color: scheme.text }]}>
                  {myProviderProfile?.is_available ? 'متاح لاستقبال الطلبات' : 'غير متاح حالياً'}
                </Text>
                <Text style={[styles.availabilitySubtitle, { color: scheme.textSecondary }]}>
                  {myProviderProfile?.is_available
                    ? 'يمكن للناس العثور عليك وطلب خدمتك'
                    : 'لن تظهر للناس كمقدم خدمة متاح'}
                </Text>
              </View>
            </View>
            <GuardedPressable
              onPress={toggleAvailability}
              accessibilityRole="button"
              accessibilityLabel={myProviderProfile?.is_available ? 'تغيير الحالة إلى غير متاح' : 'تغيير الحالة إلى متاح'}
              style={({ pressed }) => [
                styles.availabilityPill,
                {
                  backgroundColor: myProviderProfile?.is_available
                    ? `${scheme.success}18`
                    : `${scheme.textTertiary}18`,
                  borderColor: myProviderProfile?.is_available ? scheme.success : scheme.border,
                  opacity: pressed ? 0.8 : 1,
                },
              ]}
            >
              <Text
                style={[
                  styles.availabilityPillText,
                  {
                    color: myProviderProfile?.is_available
                      ? scheme.success
                      : scheme.textSecondary,
                  },
                ]}
              >
                {myProviderProfile?.is_available ? 'متاح' : 'غير متاح'}
              </Text>
            </GuardedPressable>
          </View>
        )}

        {/* Action Cards */}
        <View style={styles.actionsGrid}>
          <GuardedPressable
            onPress={handleRequestService}
            style={({ pressed }) => [
              styles.actionCard,
              { backgroundColor: scheme.primary, opacity: pressed ? 0.9 : 1 },
            ]}
          >
            <View style={[styles.actionIcon, { backgroundColor: `${scheme.primaryContrast}25` }]}>
              <Ionicons name="search" size={32} color={scheme.primaryContrast} />
            </View>
            <Text style={[styles.actionTitle, { color: scheme.primaryContrast }]}>
              {t('home.requestServiceBtn')}
            </Text>
            <Text style={[styles.actionSubtitle, { color: `${scheme.primaryContrast}CC` }]}>
              بحث ذكي يطابق طلبك مع أنسب مقدّمي الخدمة
            </Text>
          </GuardedPressable>

          <GuardedPressable
            onPress={handleProvideService}
            style={({ pressed }) => [
              styles.actionCard,
              {
                backgroundColor: hasProviderProfile ? scheme.success : scheme.warning,
                opacity: pressed ? 0.9 : 1,
              },
            ]}
          >
            <View style={[styles.actionIcon, { backgroundColor: 'rgba(255,255,255,0.25)' }]}>
              <Ionicons
                name={hasProviderProfile ? 'briefcase' : 'construct'}
                size={32}
                color="#FFFFFF"
              />
            </View>
            <Text style={[styles.actionTitle, { color: '#FFFFFF' }]}>
              {hasProviderProfile ? 'خدماتي التي أقدمها' : t('home.provideServiceBtn')}
            </Text>
            <Text style={[styles.actionSubtitle, { color: 'rgba(255,255,255,0.85)' }]}>
              {hasProviderProfile ? 'إضافة أو حذف أو تعديل الخدمات التي تقدمها للآخرين' : t('home.provideServiceBtnSubtitle')}
            </Text>
          </GuardedPressable>
        </View>

        {/* الرئيسية الجديدة (بطاقات الطلبات والخدمات) عند تفعيل المفتاح، وإلا الشريط القديم */}
        {homeV2 ? (
          <HomeCardsSection ref={homeCardsRef} />
        ) : feed.length > 0 ? (
        /* Quick Tips — Carousel مع دوران تلقائي */
        <View style={styles.tipsSection}>
          <View style={styles.tipsHeader}>
            <Ionicons name="bulb-outline" size={20} color={scheme.warning} />
            <Text style={[styles.tipsTitle, { color: scheme.text }]}>
              {t('home.feedTitle')}
            </Text>
          </View>

          <FlatList
            ref={flatListRef}
            data={feed}
            keyExtractor={(item, i) => `${item.kind}_${i}`}
            horizontal
            showsHorizontalScrollIndicator={false}
            snapToInterval={TIP_CARD_WIDTH + TIP_CARD_GAP}
            decelerationRate="fast"
            contentContainerStyle={styles.tipsListContent}
            onViewableItemsChanged={onViewableItemsChanged}
            viewabilityConfig={viewabilityConfig}
            getItemLayout={(_, index) => ({
              length: TIP_CARD_WIDTH + TIP_CARD_GAP,
              offset: (TIP_CARD_WIDTH + TIP_CARD_GAP) * index,
              index,
            })}
            renderItem={({ item, index }) => (
              <AppCard
                padding="four"
                elevation="sm"
                style={StyleSheet.flatten([
                  styles.tipCard,
                  {
                    width: TIP_CARD_WIDTH,
                    marginEnd: index === feed.length - 1 ? 0 : TIP_CARD_GAP,
                  },
                ])}
              >
                <View style={styles.tipRow}>
                  <View
                    style={[
                      styles.tipDot,
                      {
                        backgroundColor:
                          item.kind === 'request' ? scheme.primary
                          : item.kind === 'offer' ? scheme.success
                          : scheme.warning,
                      },
                    ]}
                  />
                  {item.kind === 'tip' ? (
                    <Text style={[styles.tipText, { color: scheme.textSecondary }]}>
                      {item.text}
                    </Text>
                  ) : (
                    <View style={styles.tipBody}>
                      <Text
                        style={[
                          styles.requestLabel,
                          { color: item.kind === 'offer' ? scheme.success : scheme.primary },
                        ]}
                      >
                        {item.kind === 'offer' ? t('home.offerLabel') : t('home.recentRequestLabel')}
                      </Text>
                      <Text style={[styles.requestText, { color: scheme.text }]}>
                        {item.kind === 'offer' ? `${t('home.offerPrefix')} ${item.text}` : item.text}
                      </Text>
                    </View>
                  )}
                </View>
              </AppCard>
            )}
          />

          {/* Pagination Dots */}
          <View style={styles.paginationRow}>
            {feed.map((_, i) => (
              <View
                key={i}
                style={[
                  styles.paginationDot,
                  {
                    backgroundColor:
                      i === currentTipIndex ? scheme.primary : `${scheme.primary}30`,
                    width: i === currentTipIndex ? 18 : 6,
                  },
                ]}
              />
            ))}
          </View>
        </View>
        ) : null}
      </ScrollView>
    </SafeAreaView>
  );
}

const styles = StyleSheet.create({
  safe: { flex: 1 },
  content: { paddingBottom: Spacing.six },
  greetingSection: {
    flexDirection: 'row',
    alignItems: 'center',
    justifyContent: 'space-between',
    paddingHorizontal: Spacing.six,
    paddingTop: Spacing.five,
    paddingBottom: Spacing.six,
  },
  greetingText: {
    flex: 1,
  },
  notificationButton: {
    width: 46,
    height: 46,
    borderRadius: 23,
    borderWidth: 1,
    alignItems: 'center',
    justifyContent: 'center',
    position: 'relative',
  },
  notificationBadge: {
    position: 'absolute',
    top: -2,
    right: -2,
    minWidth: 18,
    height: 18,
    borderRadius: 9,
    alignItems: 'center',
    justifyContent: 'center',
    paddingHorizontal: 3,
  },
  notificationBadgeText: {
    color: '#FFFFFF',
    fontSize: 10,
    fontWeight: '700',
  },
  greeting: {
    fontSize: FontSizes.base,
    writingDirection: 'rtl',
    marginBottom: Spacing.one,
  },
  userName: {
    fontSize: FontSizes['3xl'],
    fontWeight: FontWeights.bold,
    writingDirection: 'rtl',
  },
  availabilitySection: {
    marginHorizontal: Spacing.four,
    marginBottom: Spacing.four,
    paddingHorizontal: Spacing.four,
    paddingVertical: Spacing.three,
    borderRadius: Radii.lg,
    borderWidth: 1,
    borderColor: 'rgba(128,128,128,0.18)',
    flexDirection: 'row',
    alignItems: 'center',
    justifyContent: 'space-between',
    gap: Spacing.three,
  },
  availabilityInfo: {
    flex: 1,
    flexDirection: 'row',
    alignItems: 'center',
    gap: Spacing.three,
  },
  availabilityStatusDot: {
    width: 10,
    height: 10,
    borderRadius: 5,
  },
  availabilityTextWrap: {
    flex: 1,
  },
  availabilityTitle: {
    fontSize: FontSizes.sm,
    fontWeight: FontWeights.semibold,
    writingDirection: 'rtl',
  },
  availabilitySubtitle: {
    fontSize: FontSizes.xs,
    writingDirection: 'rtl',
    marginTop: 2,
  },
  availabilityPill: {
    minWidth: 78,
    alignItems: 'center',
    justifyContent: 'center',
    paddingHorizontal: Spacing.three,
    paddingVertical: Spacing.two,
    borderRadius: Radii.full,
    borderWidth: 1,
  },
  availabilityPillText: {
    fontSize: FontSizes.xs,
    fontWeight: FontWeights.semibold,
    writingDirection: 'rtl',
  },
  actionsGrid: {
    flexDirection: 'row',
    paddingHorizontal: Spacing.four,
    gap: Spacing.three,
    marginBottom: Spacing.six,
  },
  actionCard: {
    flex: 1,
    borderRadius: Radii.xl,
    padding: Spacing.four,
    minHeight: 160,
    justifyContent: 'space-between',
  },
  actionIcon: {
    width: 56,
    height: 56,
    borderRadius: Radii.lg,
    alignItems: 'center',
    justifyContent: 'center',
    marginBottom: Spacing.three,
  },
  actionTitle: {
    fontSize: FontSizes.lg,
    fontWeight: FontWeights.bold,
    writingDirection: 'rtl',
    marginBottom: Spacing.one,
  },
  actionSubtitle: {
    fontSize: FontSizes.xs,
    writingDirection: 'rtl',
    lineHeight: FontSizes.sm + 4,
  },
  tipsSection: { paddingHorizontal: Spacing.four },
  tipsHeader: {
    flexDirection: 'row',
    alignItems: 'center',
    gap: Spacing.two,
    marginBottom: Spacing.three,
    paddingHorizontal: Spacing.two,
  },
  tipsTitle: {
    fontSize: FontSizes.lg,
    fontWeight: FontWeights.bold,
    writingDirection: 'rtl',
  },
  tipsListContent: { paddingEnd: Spacing.two },
  tipCard: { minHeight: 110 },
  tipRow: {
    flexDirection: 'row',
    alignItems: 'flex-start',
    gap: Spacing.three,
  },
  tipDot: {
    width: 8,
    height: 8,
    borderRadius: Radii.full,
    marginTop: Spacing.two,
  },
  tipBody: { flex: 1 },
  requestLabel: {
    fontSize: FontSizes.sm,
    fontWeight: FontWeights.semibold,
    marginBottom: Spacing.one,
    textAlign: 'right',
  },
  requestText: {
    fontSize: FontSizes.base,
    lineHeight: FontSizes.lg + 6,
    writingDirection: 'rtl',
    textAlign: 'right',
  },
  tipText: {
    flex: 1,
    fontSize: FontSizes.base,
    lineHeight: FontSizes.lg + 6,
    writingDirection: 'rtl',
  },
  paginationRow: {
    flexDirection: 'row',
    justifyContent: 'center',
    alignItems: 'center',
    gap: Spacing.one,
    marginTop: Spacing.three,
  },
  paginationDot: {
    height: 6,
    borderRadius: Radii.full,
  },
});
