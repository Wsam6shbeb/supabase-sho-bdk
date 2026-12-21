// ===============================================================
// شرح الملف: هذا صفحة إنشاء طلب خدمة.
// الهدف: توضيح وظيفة الملف ومهام الدوال دون تغيير منطق البرنامج.
// الدوال/الوظائف المعرّفة هنا: needsClarification، CreateOrderScreen، handleSubmit، proceed، handleClarificationConfirm، handleClarificationCancel.
// ملاحظة: التعليقات التالية للشرح فقط؛ لا تغيّر سلوك الكود.
// ===============================================================

// ═══════════════════════════════════════════════════════════
// شاشة إنشاء طلب جديد
// ═══════════════════════════════════════════════════════════

import { ScreenSafeArea } from '@/components/ui/ScreenSafeArea';
import { GuardedPressable } from '@/components/ui/GuardedPressable';
import { KEYBOARD_AVOIDING_BEHAVIOR } from '@/constants/keyboard';
import { AppButton } from '@/components/ui/AppButton';
import { AppCard } from '@/components/ui/AppCard';
import { AppTextInput } from '@/components/ui/AppTextInput';
import {
    BrandColors,
    Colors,
    FontSizes,
    FontWeights,
    Radii,
    Spacing,
} from '@/constants/theme';
import { useOrder } from '@/context/OrderContext';
import { getUserMessage } from '@/services/errors';
import { GEMINI_BUSY_MESSAGE } from '@/services/geminiRetry';
import { useAuth } from '@/hooks/use-auth';
import { useTheme } from '@/hooks/use-theme';
import { t } from '@/i18n/ar';
import Ionicons from '@expo/vector-icons/Ionicons';
import { router, useLocalSearchParams } from 'expo-router';
import { areaPlaceholder } from '@/domain/areaSuggestions';
import { PHONE_IN_TEXT_MESSAGE, containsPhoneNumber } from '@/domain/chatSafety';
import { containsBlockedWord } from '@/domain/textModeration';
import { usePreferredCity } from '@/hooks/use-preferred-city';
import { useState } from 'react';
import type { ServiceRequestAnalysis } from '@/context/OrderContext';
import {
    KeyboardAvoidingView,
    Pressable,
    ScrollView,
    StyleSheet,
    Text,
    View,
} from 'react-native';

// [شرح الدالة: CreateOrderScreen] يعرض نموذج إنشاء طلب خدمة جديد.
export default function CreateOrderScreen() {
  const theme = useTheme();
  const scheme = Colors[theme];
  const { user } = useAuth();
  const { startOrder, analyzeOrderRequest, hasAcceptedDisclaimer } = useOrder();

  // نص جاهز اختياري (مثلاً من زر «لم تجد طلبك؟ دعنا نبحث لك» في الرئيسية): نملأ به وصف الطلب، والمستخدم يعدّله.
  const { prefill } = useLocalSearchParams<{ prefill?: string }>();
  const [description, setDescription] = useState(() =>
    typeof prefill === 'string' ? prefill.trim().slice(0, 300) : '',
  );
  const [descriptionInputHeight, setDescriptionInputHeight] = useState(120);
  const [additionalInputHeight, setAdditionalInputHeight] = useState(90);
  const { city, setCity, remember: rememberCity } = usePreferredCity(user?.region?.id);
  const [serviceArea, setServiceArea] = useState('');
  const [additionalInfo, setAdditionalInfo] = useState('');
  const [isUrgent, setIsUrgent] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [showClarification, setShowClarification] = useState(false);
  const [clarificationQuestion, setClarificationQuestion] = useState('');
  const [clarificationAnswer, setClarificationAnswer] = useState('');
  const [clarificationContext, setClarificationContext] = useState('');
  const [clarificationAttempts, setClarificationAttempts] = useState(0);
  const [submitting, setSubmitting] = useState(false);

// [شرح الدالة: handleSubmit] يعالج إرسال النموذج الحالي بعد التحقق من البيانات وتنفيذ العملية المطلوبة.
  const analyzeAndContinue = async (answer = '') => {
    if (submitting) return;
    const original = description.trim();
    const finalDescription = [
      original,
      clarificationContext,
      answer.trim() ? `توضيح المستخدم: ${answer.trim()}` : '',
    ].filter(Boolean).join('\n');
    const area = [city.trim(), serviceArea.trim()].filter(Boolean).join(' - ');
    setSubmitting(true);
    setError(null);
    try {
      const analysis = await analyzeOrderRequest({
        description: finalDescription,
        service_area: area,
        additional_info: additionalInfo.trim(),
      }, () => setError(GEMINI_BUSY_MESSAGE));
      if (!analysis) {
        setError('تعذّر إكمال تحليل الطلب بعد عدة محاولات. لم ننشئ الطلب؛ يرجى المحاولة لاحقاً.');
        return;
      }
      if (analysis.needs_clarification) {
        if (clarificationAttempts >= 2) {
          setShowClarification(false);
          setError('ما زال الطلب غير واضح. عدّل الوصف وأضف نوع الخدمة أو المطلوب الأساسي.');
          return;
        }
        setClarificationAttempts((count) => count + 1);
        if (answer.trim()) {
          setClarificationContext((previous) =>
            [previous, `توضيح المستخدم: ${answer.trim()}`].filter(Boolean).join('\n'),
          );
        }
        setClarificationQuestion(analysis.clarification_question || 'هل يمكنك توضيح نوع الخدمة التي تحتاج إليها تحديداً؟');
        setClarificationAnswer('');
        setShowClarification(true);
        return;
      }
      setShowClarification(false);
      await proceed(finalDescription, analysis);
    } finally {
      setSubmitting(false);
    }
  };

  const handleSubmit = () => {
    if (submitting) return;
    setError(null);
    const trimmed = description.trim();
    const trimmedCity = city.trim();
    if (!trimmed) {
      setError(t('orders.create.required'));
      return;
    }
    if (!trimmedCity) {
      setError('يرجى كتابة المدينة.');
      return;
    }
    if (containsBlockedWord(trimmed, trimmedCity, serviceArea, additionalInfo)) {
      setError('النص يحتوي على ألفاظ غير مسموحة. عدّل النص وحاول مرة أخرى.');
      return;
    }
    if ([trimmed, trimmedCity, serviceArea, additionalInfo].some((value) => containsPhoneNumber(value))) {
      setError(PHONE_IN_TEXT_MESSAGE);
      return;
    }
    rememberCity(trimmedCity);
    if (!hasAcceptedDisclaimer) {
      router.push({
        pathname: '/orders/disclaimer',
        params: {
          description: trimmed,
          is_urgent: isUrgent.toString(),
          region_id: trimmedCity,
          service_area: serviceArea.trim(),
          additional_info: additionalInfo.trim(),
        },
      });
      return;
    }
    if (showClarification) {
      handleClarificationConfirm();
      return;
    }
    void analyzeAndContinue();
  };

  const proceed = async (trimmed: string, analysis: ServiceRequestAnalysis) => {
    setError(null);
    const area = [city.trim(), serviceArea.trim()].filter(Boolean).join(' - ');
    try {
      const order = await startOrder({
        description: trimmed,
        is_urgent: isUrgent,
        region_id: city.trim(),
        service_area: area,
        additional_info: additionalInfo.trim(),
        analysis,
      });
      router.push({
        pathname: '/orders/searching',
        params: {
          description: order.description,
          is_urgent: order.is_urgent.toString(),
          request_id: order.id,
        },
      });
    } catch (err) {
      setError(getUserMessage(err, 'createOrder'));
    }
  };

  const handleClarificationConfirm = () => {
    if (!clarificationAnswer.trim()) {
      setError('جاوب على سؤال التوضيح قبل المتابعة.');
      return;
    }
    if (containsBlockedWord(clarificationAnswer)) {
      setError('النص يحتوي على ألفاظ غير مسموحة. عدّل النص وحاول مرة أخرى.');
      return;
    }
    void analyzeAndContinue(clarificationAnswer);
  };

  const handleClarificationCancel = () => {
    setShowClarification(false);
    setClarificationAnswer('');
    setClarificationContext('');
    setClarificationAttempts(0);
  };

  return (
    <ScreenSafeArea
      style={[styles.safe, { backgroundColor: 'transparent' }]}
    >
      <KeyboardAvoidingView
        style={{ flex: 1 }}
        behavior={KEYBOARD_AVOIDING_BEHAVIOR}
      >
        <ScrollView
          style={{ flex: 1 }}
          contentContainerStyle={styles.content}
          keyboardShouldPersistTaps="handled"
        >
          <View style={styles.header}>
            <GuardedPressable onPress={() => router.back()} hitSlop={8}>
              <Text style={[styles.backText, { color: scheme.primary }]}>← رجوع</Text>
            </GuardedPressable>
          </View>

          <View style={styles.titleSection}>
            <Text style={[styles.title, { color: scheme.text }]}>
              {t('orders.create.title')}
            </Text>
            <Text style={[styles.subtitle, { color: scheme.textSecondary }]}>
              {t('orders.create.subtitle')}
            </Text>
          </View>

          <AppCard padding="four" elevation="sm">
            <Text style={[styles.fieldLabel, { color: scheme.text }]}>ما الخدمة التي تحتاج إليها؟</Text>
            <AppTextInput
              placeholder="مثال: أحتاج إلى معقّب معاملات"
              value={description}
              onChangeText={(val) => {
                setDescription(val);
                setError(null);
              }}
              multiline
              numberOfLines={4}
              onContentSizeChange={(event) => setDescriptionInputHeight(Math.min(240, Math.max(120, event.nativeEvent.contentSize.height)))}
              style={{ height: descriptionInputHeight, textAlignVertical: 'top' }}
              error={error === t('orders.create.required') ? error : null}
              containerStyle={styles.textInput}
            />

            <Text style={[styles.fieldLabel, { color: scheme.text }]}>في أي مدينة تحتاج إلى الخدمة؟</Text>
            <AppTextInput
              placeholder="مثال: اللاذقية"
              value={city}
              onChangeText={(val) => {
                setCity(val);
                setError(null);
              }}
              onBlur={() => rememberCity()}
              containerStyle={styles.areaInput}
            />

            <Text style={[styles.fieldLabel, { color: scheme.text }]}>بأي منطقة؟ (اختياري)</Text>
            <AppTextInput
              placeholder={areaPlaceholder(city)}
              value={serviceArea}
              onChangeText={(val) => {
                setServiceArea(val);
                setError(null);
              }}
              error={error === 'يرجى كتابة المدينة.' ? error : null}
              containerStyle={styles.areaInput}
            />

            <Text style={[styles.fieldLabel, { color: scheme.text }]}>معلومات إضافية (اختياري)</Text>
            <AppTextInput
              placeholder="مثال: أحتاج إلى متابعة معاملة تسجيل عقار"
              value={additionalInfo}
              onChangeText={setAdditionalInfo}
              multiline
              numberOfLines={3}
              onContentSizeChange={(event) => setAdditionalInputHeight(Math.min(150, Math.max(90, event.nativeEvent.contentSize.height)))}
              style={{ height: additionalInputHeight, textAlignVertical: 'top' }}
              containerStyle={styles.additionalInput}
            />

            <GuardedPressable
              onPress={() => setIsUrgent(!isUrgent)}
              style={({ pressed }) => [
                styles.urgentToggle,
                {
                  backgroundColor: isUrgent
                    ? `${scheme.urgent}15`
                    : scheme.backgroundElement,
                  borderColor: isUrgent ? scheme.urgent : scheme.border,
                  borderWidth: isUrgent ? 2 : 1,
                  opacity: pressed ? 0.8 : 1,
                },
              ]}
            >
              <View style={styles.urgentContent}>
                <Ionicons
                  name={isUrgent ? 'flash' : 'flash-outline'}
                  size={20}
                  color={isUrgent ? scheme.urgent : scheme.textSecondary}
                />
                <View style={styles.urgentTextContainer}>
                  <Text style={[styles.urgentTitle, { color: scheme.text }]}>
                    {t('orders.create.urgentToggle')}
                  </Text>
                </View>
                {isUrgent && (
                  <View
                    style={[styles.urgentBadge, { backgroundColor: scheme.urgent }]}
                  >
                    <Text
                      style={[styles.urgentBadgeText, { color: scheme.urgentContrast }]}
                    >
                      ⚡
                    </Text>
                  </View>
                )}
              </View>
            </GuardedPressable>
          </AppCard>

          {showClarification && (
            <AppCard padding="four" elevation="md" style={styles.clarificationCard}>
              <View style={styles.clarificationHeader}>
                <Ionicons name="help-circle" size={24} color={scheme.primary} />
                <Text style={[styles.clarificationTitle, { color: scheme.text }]}>
                  {t('orders.create.clarificationTitle')}
                </Text>
              </View>
              <Text
                style={[styles.clarificationBody, { color: scheme.textSecondary }]}
              >
                {clarificationQuestion}
              </Text>
              <AppTextInput
                placeholder="اكتب التوضيح هون..."
                value={clarificationAnswer}
                onChangeText={(value) => {
                  setClarificationAnswer(value);
                  setError(null);
                }}
                multiline
                numberOfLines={2}
                containerStyle={{ marginBottom: Spacing.three }}
              />
              <View style={styles.clarificationActions}>
                <AppButton
                  title="تعديل الطلب"
                  variant="secondary"
                  size="md"
                  onPress={handleClarificationCancel}
                  fullWidth={false}
                  style={{ flex: 1 }}
                />
                <AppButton
                  title="إرسال التوضيح"
                  variant="primary"
                  size="md"
                  onPress={handleClarificationConfirm}
                  loading={submitting}
                  disabled={submitting}
                  fullWidth={false}
                  style={{ flex: 1, marginStart: Spacing.two }}
                />
              </View>
            </AppCard>
          )}

          <View style={styles.actions}>
            <AppButton
              title={t('orders.create.submitBtn')}
              variant="primary"
              size="lg"
              onPress={handleSubmit}
              loading={submitting}
              disabled={submitting}
            />
            <AppButton
              title={t('orders.create.cancelBtn')}
              variant="secondary"
              size="lg"
              onPress={() => router.back()}
              disabled={submitting}
            />
          </View>
        </ScrollView>
      </KeyboardAvoidingView>
    </ScreenSafeArea>
  );
}

const styles = StyleSheet.create({
  safe: { flex: 1 },
  content: {
    padding: Spacing.six,
    paddingTop: Spacing.six,
    flexGrow: 1,
  },
  header: {
    marginBottom: Spacing.four,
    alignSelf: 'flex-start',
  },
  backText: {
    fontSize: FontSizes.base,
    fontWeight: FontWeights.semibold,
  },
  titleSection: {
    marginBottom: Spacing.six,
  },
  title: {
    fontSize: FontSizes['2xl'],
    fontWeight: FontWeights.bold,
    marginBottom: Spacing.two,
  },
  subtitle: {
    fontSize: FontSizes.base,
    lineHeight: FontSizes.lg + 2,
  },
  fieldLabel: {
    fontSize: FontSizes.sm,
    fontWeight: FontWeights.semibold,
    marginBottom: Spacing.two,
    textAlign: 'right',
    writingDirection: 'rtl',
  },
  textInput: {
    marginBottom: Spacing.two,
  },
  areaInput: {
    marginBottom: Spacing.four,
  },
  additionalInput: {
    marginBottom: 0,
  },
  urgentToggle: {
    alignSelf: 'flex-start',
    borderRadius: Radii.md,
    paddingHorizontal: Spacing.three,
    paddingVertical: Spacing.two,
    marginTop: Spacing.one,
    minHeight: 44,
  },
  urgentContent: {
    flexDirection: 'row',
    alignItems: 'center',
    gap: Spacing.two,
  },
  urgentTextContainer: {
    flexShrink: 1,
  },
  urgentTitle: {
    fontSize: FontSizes.sm,
    fontWeight: FontWeights.semibold,
  },
  urgentDescription: {
    fontSize: FontSizes.sm,
    lineHeight: FontSizes.base + 2,
  },
  urgentBadge: {
    width: 32,
    height: 32,
    borderRadius: Radii.full,
    alignItems: 'center',
    justifyContent: 'center',
  },
  urgentBadgeText: {
    fontSize: FontSizes.lg,
  },
  clarificationCard: {
    marginTop: Spacing.four,
    borderWidth: 2,
    borderColor: BrandColors.primary,
  },
  clarificationHeader: {
    flexDirection: 'row',
    alignItems: 'center',
    gap: Spacing.two,
    marginBottom: Spacing.three,
  },
  clarificationTitle: {
    fontSize: FontSizes.lg,
    fontWeight: FontWeights.bold,
    writingDirection: 'rtl',
  },
  clarificationBody: {
    fontSize: FontSizes.sm,
    lineHeight: FontSizes.base + 4,
    writingDirection: 'rtl',
    textAlign: 'right',
    marginBottom: Spacing.four,
  },
  clarificationActions: {
    flexDirection: 'row',
  },
  actions: {
    gap: Spacing.three,
    marginTop: Spacing.six,
  },
});
