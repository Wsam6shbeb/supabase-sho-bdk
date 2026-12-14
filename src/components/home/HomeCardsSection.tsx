// ===============================================================
// شرح الملف: قسم بطاقات الرئيسية (النسخة 2): طلبات الناس وخدمات المقدّمين كبطاقات.
// يظهر فقط عندما يكون مفتاح home_v2_enabled مفعّلاً في app_settings؛ وإلا تبقى الرئيسية القديمة كما هي.
// زر "تواصل معي" على بطاقة الطلب = إبداء اهتمام (يصير المستخدم مرشحاً ويصل صاحب الطلب إشعار، بلا ضمان للرد).
// زر "تواصل معي" على بطاقة الخدمة المعروضة لم يُربط بعد (بانتظار قرار آلية عمله).
// ===============================================================

import { AppButton } from '@/components/ui/AppButton';
import { AppCard } from '@/components/ui/AppCard';
import { GuardedPressable } from '@/components/ui/GuardedPressable';
import { Colors, FontSizes, FontWeights, Radii, Spacing } from '@/constants/theme';
import { useTheme } from '@/hooks/use-theme';
import {
  expressInterest,
  fetchHomeCards,
  type ExpressInterestResult,
  type HomeCard,
} from '@/services/homeCards';
import Ionicons from '@expo/vector-icons/Ionicons';
import { useFocusEffect } from 'expo-router';
import { useCallback, useEffect, useState } from 'react';
import { ActivityIndicator, StyleSheet, Text, TextInput, View } from 'react-native';

type Filter = 'all' | 'request' | 'offer';

const FILTERS: { key: Filter; label: string }[] = [
  { key: 'all', label: 'الكل' },
  { key: 'request', label: 'مطلوب' },
  { key: 'offer', label: 'معروض' },
];

const RESULT_TEXT: Record<ExpressInterestResult, string> = {
  sent: 'تم إرسال اهتمامك لصاحب الطلب. سيصله إشعار، ولا يوجد ضمان للرد.',
  already_sent: 'سبق أن أبديت اهتمامك بهذا الطلب.',
  not_provider: 'فعّل ملف مقدّم الخدمة أولاً من زر «أقدّم خدمة» بالأعلى، وكن متاحاً لاستقبال الطلبات.',
  insufficient_balance: 'رصيدك لا يكفي لإبداء الاهتمام. اشحن رصيدك أولاً.',
  unavailable: 'هذا الطلب لم يعد متاحاً.',
  own_request: 'هذا طلبك أنت.',
  error: 'تعذر إرسال اهتمامك، حاول مرة أخرى.',
};

const cardKey = (card: HomeCard): string =>
  card.kind === 'request' ? `r_${card.requestId}` : `o_${card.serviceId}`;

function timeAgo(iso: string): string {
  const minutes = Math.floor((Date.now() - new Date(iso).getTime()) / 60000);
  if (!Number.isFinite(minutes) || minutes < 1) return 'الآن';
  if (minutes < 60) return `قبل ${minutes} دقيقة`;
  const hours = Math.floor(minutes / 60);
  if (hours < 24) return `قبل ${hours} ساعة`;
  return `قبل ${Math.floor(hours / 24)} يوم`;
}

export function HomeCardsSection() {
  const theme = useTheme();
  const scheme = Colors[theme];

  const [cards, setCards] = useState<HomeCard[]>([]);
  const [loading, setLoading] = useState(true);
  const [query, setQuery] = useState('');
  const [debouncedQuery, setDebouncedQuery] = useState('');
  const [filter, setFilter] = useState<Filter>('all');
  const [busyKey, setBusyKey] = useState<string | null>(null);
  const [interested, setInterested] = useState<Record<string, boolean>>({});
  const [notes, setNotes] = useState<Record<string, { text: string; ok: boolean }>>({});

  // تأخير بسيط للبحث حتى لا نرسل طلباً مع كل حرف.
  useEffect(() => {
    const id = setTimeout(() => setDebouncedQuery(query.trim()), 350);
    return () => clearTimeout(id);
  }, [query]);

  useFocusEffect(
    useCallback(() => {
      let active = true;
      setLoading(true);
      void (async () => {
        const result = await fetchHomeCards(debouncedQuery);
        if (!active) return;
        setCards(result);
        setLoading(false);
      })();
      return () => {
        active = false;
      };
    }, [debouncedQuery]),
  );

  const handleInterest = async (card: HomeCard) => {
    const key = cardKey(card);
    if (busyKey || !card.requestId) return;
    setBusyKey(key);
    const result = await expressInterest(card.requestId);
    setBusyKey(null);
    if (result === 'sent' || result === 'already_sent') {
      setInterested((prev) => ({ ...prev, [key]: true }));
    }
    if (result === 'unavailable') {
      setCards((prev) => prev.filter((c) => cardKey(c) !== key));
    }
    setNotes((prev) => ({
      ...prev,
      [key]: { text: RESULT_TEXT[result], ok: result === 'sent' || result === 'already_sent' },
    }));
  };

  const visible = filter === 'all' ? cards : cards.filter((c) => c.kind === filter);

  const renderCard = (card: HomeCard) => {
    const key = cardKey(card);
    const isRequest = card.kind === 'request';
    const accent = isRequest ? scheme.primary : scheme.success;
    const done = interested[key] === true || card.alreadyInterested;
    const note = notes[key];
    const hasRating = !isRequest && card.ratingAvg !== null && (card.ratingCount ?? 0) > 0;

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

        {isRequest && !card.isMine && (
          <AppButton
            title={done ? 'تم إرسال اهتمامك' : 'تواصل معي'}
            size="sm"
            variant={done ? 'secondary' : 'primary'}
            fullWidth={false}
            disabled={done}
            loading={busyKey === key}
            onPress={() => void handleInterest(card)}
            style={styles.cardButton}
          />
        )}
        {card.isMine && (
          <Text style={[styles.mineText, { color: scheme.textTertiary }]}>
            {isRequest ? 'هذا طلبك' : 'هذه خدمتك'}
          </Text>
        )}
        {note ? (
          <Text style={[styles.noteText, { color: note.ok ? scheme.success : scheme.danger }]}>
            {note.text}
          </Text>
        ) : null}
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
        placeholder="ابحث عن خدمة أو طلب"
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

      {loading && cards.length === 0 ? (
        <ActivityIndicator style={styles.loader} color={scheme.primary} />
      ) : visible.length === 0 ? (
        <Text style={[styles.emptyText, { color: scheme.textSecondary }]}>
          {debouncedQuery ? 'لا توجد نتائج مطابقة لبحثك' : 'لا توجد طلبات أو خدمات حالياً'}
        </Text>
      ) : (
        <View style={styles.list}>{visible.map(renderCard)}</View>
      )}
    </View>
  );
}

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
  cardButton: { marginTop: Spacing.one },
  mineText: {
    fontSize: FontSizes.xs,
    textAlign: 'right',
    writingDirection: 'rtl',
  },
  noteText: {
    fontSize: FontSizes.xs,
    lineHeight: FontSizes.sm + 4,
    textAlign: 'right',
    writingDirection: 'rtl',
  },
});
