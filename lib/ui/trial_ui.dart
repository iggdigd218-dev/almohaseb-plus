// 🔒 واجهات الفترة التجريبية: نافذة الترحيب (مرة واحدة) + الشريط العلوي
// الأنيق للوقت المتبقي + بطاقة انتهاء التجربة مع خيارات التجديد والتواصل.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../core/app_version.dart';
import '../core/cloud_config.dart';
import '../core/license_model.dart';
import '../core/platform_info.dart';
import '../core/sfx.dart';
import '../core/theme.dart';
import '../data/providers.dart';
import '../data/repository.dart';
import '../data/sync/cloud_control_service.dart';
import '../data/sync/device_id.dart';
import '../data/sync/firebase_auth_service.dart';
import '../data/sync/google_auth_service.dart';
import '../data/sync/subscription_guard.dart';
import '../data/sync/workspace_service.dart';
import '../data/update_service.dart';
import 'onboarding_screen.dart' show OnboardingScreen;
import 'update_section.dart';
import 'widgets.dart' show showSnack;
import '../core/l10n.dart';

/// رقم التواصل المباشر للتفعيل (واتساب المدير/الدعم).
const String kActivationContact = '+967774190040';

/// نافذة الترحيب بالفترة التجريبية — تظهر مرة واحدة فقط عند أول تفعيل.
Future<void> showTrialWelcomeDialog(BuildContext context) async {
  Sfx.notify();
  await showDialog<void>(
    context: context,
    builder: (ctx) => Dialog(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      child: Padding(
        padding: const EdgeInsets.all(22),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 72,
              height: 72,
              decoration: BoxDecoration(
                gradient: const LinearGradient(
                  colors: [Color(0xFF7C3AED), Color(0xFF2563EB)],
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                ),
                borderRadius: BorderRadius.circular(20),
              ),
              child: const Icon(Icons.workspace_premium,
                  color: Colors.white, size: 40),
            ),
            const SizedBox(height: 16),
            Text(
              ctx.tr('🎉 تجربتك المجانية بدأت!', '🎉 Your Free Trial Has Started!'),
              style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w800),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 10),
            Text(
              ctx.tr(
                'استمتع بكافة المزايا المحاسبية والسحابية مجاناً لمدة شهر كامل (30 يوماً) على جهاز واحد ضمن المنشأة:\n🏷️ التصنيفات والبحث الشامل والتقارير المتقدمة\n🔔 الإشعارات ورسائل التنبيه للعملاء\n💾 نسخ احتياطي سحابي آمن واسترجاع مرن\n\nملاحظة: ربط أجهزة إضافية وموظفين متاح عند ترقية الاشتراك.\nالعدّاد يُحتسب بتوقيت الخادم ويظهر أعلى الشاشة الرئيسية.',
                'Enjoy all accounting and cloud features free for 30 days on 1 device:\n🏷️ Categories, global search & advanced reports\n🔔 Alerts and customer balance reminders\n💾 Secure cloud backup and recovery points\n\nNote: Adding extra devices and staff requires upgrading.\nThe countdown runs on server time at the top of the home screen.',
              ),
              style: const TextStyle(fontSize: 13.5, height: 1.7),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 18),
            SizedBox(
              width: double.infinity,
              child: FilledButton(
                style: FilledButton.styleFrom(
                  backgroundColor: const Color(0xFF7C3AED),
                  padding: const EdgeInsets.symmetric(vertical: 13),
                ),
                onPressed: () => Navigator.pop(ctx),
                child: Text(ctx.tr('ابدأ الاستخدام', 'Get Started'),
                    style: const TextStyle(fontWeight: FontWeight.w700)),
              ),
            ),
          ],
        ),
      ),
    ),
  );
}

/// صياغة الوقت المتبقي: «X يوماً وY ساعة» فوق اليومين، «X ساعة وY دقيقة»
/// دونهما — للاستخدام الموحد في الشريط وقسم تفاصيل الاشتراك.
String formatTrialRemaining(Duration rem, {bool isEn = false}) {
  if (rem.inHours >= 48) {
    final d = rem.inDays;
    final h = rem.inHours % 24;
    if (isEn) return h == 0 ? '$d days' : '$d days ${h}h';
    return h == 0 ? '$d أيام' : '$d أيام و$h ساعة';
  }
  final h = rem.inHours;
  final m = rem.inMinutes % 60;
  if (isEn) {
    if (h == 0) return '$m min';
    return '${h}h ${m}m';
  }
  if (h == 0) return '$m دقيقة';
  return '$h ساعة و$m دقيقة';
}

/// الشريط الدائم أعلى الشاشة الرئيسية (للمدير فقط): عدّاد تنازلي حي
/// يحسب الفارق بين expires_at ووقت الخادم اللحظي، ويتجدد كل دقيقة.
/// يبقى ظاهراً طوال سريان التجربة — عبر كل الإقلاعات — ولا يختفي إلا
/// عند اشتراك مدفوع (active) أو بعد الانتهاء (تحل محله بطاقة الانتهاء).
class TrialCountdownBanner extends ConsumerStatefulWidget {
  const TrialCountdownBanner({super.key});

  @override
  ConsumerState<TrialCountdownBanner> createState() =>
      _TrialCountdownBannerState();
}

class _TrialCountdownBannerState extends ConsumerState<TrialCountdownBanner> {
  // نبضة عرض محلية كل 30 ثانية: تعيد بناء النص من نفس حالة المزود
  // (التي تسند وقت الخادم لحظياً) دون انتظار دورة المزود الدقيقية.
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    _tick = Timer.periodic(const Duration(seconds: 30), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // (المتطلب) الشريط للمدير فقط — تحصين مزدوج كبقية واجهات المالك.
    final isOwner = (ref.watch(isOwnerProvider).valueOrNull ?? false) ||
        ref.watch(workspaceModeProvider).valueOrNull == 'host';
    if (!isOwner) return const SizedBox.shrink();
    final sub = ref.watch(subscriptionProvider).valueOrNull;
    if (sub == null) return const SizedBox.shrink();
    final isUnactivated = sub.status == 'unactivated';
    if (!isUnactivated && (sub.status != 'trial' || sub.expiresAtMs <= 0)) {
      return const SizedBox.shrink();
    }
    if (isUnactivated || sub.expired) {
      // شريط انتهاء أو عدم تفعيل مصغر دائم (بدل الاختفاء): تفعيل بنقرة.
      const color = Color(0xFFDC2626);
      return Container(
        margin: const EdgeInsets.fromLTRB(12, 6, 12, 0),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.10),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: color.withValues(alpha: 0.35)),
        ),
        child: Row(
          children: [
            const Icon(Icons.lock_clock, size: 16, color: color),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                isUnactivated
                    ? context.tr('الاشتراك غير مفعل — فعّل الترخيص لتشغيل المزامنة السحابية', 'Subscription inactive — activate license to enable cloud sync')
                    : context.tr('انتهت الفترة التجريبية — المزايا السحابية متوقفة', 'Free trial ended — cloud features paused'),
                style: const TextStyle(
                    fontSize: 11.5, fontWeight: FontWeight.w700, color: color),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            TextButton(
              style: TextButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                minimumSize: Size.zero,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              onPressed: () => showTrialExpiredSheet(context),
              child: Text(context.tr('تفعيل الآن', 'Activate Now'),
                  style: const TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w800,
                      color: color)),
            ),
          ],
        ),
      );
    }
    final rem = sub.remaining;
    final urgent = rem < const Duration(hours: 3);
    final color = urgent ? const Color(0xFFDC2626) : const Color(0xFF7C3AED);
    return Container(
      margin: const EdgeInsets.fromLTRB(12, 6, 12, 0),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: Row(
        children: [
          Icon(urgent ? Icons.hourglass_bottom : Icons.workspace_premium,
              size: 16, color: color),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              urgent
                  ? (context.l10n.isEn ? '⏳ Trial ends in ${formatTrialRemaining(rem, isEn: true)} — activate now' : '⏳ تنتهي تجربتك خلال ${formatTrialRemaining(rem)} — فعّل اشتراكك الآن')
                  : (context.l10n.isEn ? 'Free Trial: ${formatTrialRemaining(rem, isEn: true)} left' : 'الفترة التجريبية: متبقٍ ${formatTrialRemaining(rem)}'),
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w700,
                color: color,
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          TextButton(
            style: TextButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              minimumSize: Size.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            onPressed: () => showTrialExpiredSheet(context, expired: false),
            child: Text(urgent ? context.tr('تفعيل', 'Activate') : context.tr('ترقية', 'Upgrade'),
                style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w800,
                    color: color)),
          ),
        ],
      ),
    );
  }
}

/// (الإعدادات — للمدير) قسم «تفاصيل الاشتراك»: حالة الترخيص، تاريخ
/// الانتهاء، الوقت المتبقي، وزر تجديد/ترقية الاشتراك.
/// (الإعدادات — للمدير) قسم «تفاصيل الاشتراك»: حالة الترخيص، تاريخ
/// الانتهاء، الوقت المتبقي، وزر التحقق من حالة الاشتراك.
class SubscriptionDetailsSection extends ConsumerStatefulWidget {
  const SubscriptionDetailsSection({super.key});

  @override
  ConsumerState<SubscriptionDetailsSection> createState() =>
      _SubscriptionDetailsSectionState();
}

class _SubscriptionDetailsSectionState
    extends ConsumerState<SubscriptionDetailsSection> {
  bool _checking = false;

  String _fmtDate(int ms) {
    if (ms <= 0) return '—';
    final d = DateTime.fromMillisecondsSinceEpoch(ms);
    two(int v) => v.toString().padLeft(2, '0');
    return '${d.year}/${two(d.month)}/${two(d.day)}';
  }

  bool _isLifetime(SubscriptionState sub) {
    return sub.status == 'active' &&
        (sub.expiresAtMs <= 0 ||
            sub.expiresAtMs >= DateTime(2090).millisecondsSinceEpoch ||
            sub.planType == 'lifetime');
  }

  Future<void> _checkSubscription() async {
    setState(() => _checking = true);
    Sfx.tap();
    ref.invalidate(subscriptionProvider);
    final sub = await ref.read(subscriptionProvider.future);
    if (!mounted) return;
    setState(() => _checking = false);

    final isLifetime = _isLifetime(sub);
    final expDate = _fmtDate(sub.expiresAtMs);
    final days = (sub.expiresAtMs > sub.serverNowMs
            ? ((sub.expiresAtMs - sub.serverNowMs) / 86400000).ceil()
            : 0)
        .clamp(0, 99999);

    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: Row(
          children: [
            const Icon(Icons.verified_user_outlined, color: AppColors.primary),
            const SizedBox(width: 8),
            Text(ctx.tr('حالة الاشتراك والترخيص', 'Subscription & License Status')),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (isLifetime)
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                decoration: BoxDecoration(
                  gradient: const LinearGradient(
                    colors: [Color(0xFFB45309), Color(0xFFF59E0B)],
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                  ),
                  borderRadius: BorderRadius.circular(16),
                  boxShadow: [
                    BoxShadow(
                      color: const Color(0xFFF59E0B).withValues(alpha: .3),
                      blurRadius: 10,
                      offset: const Offset(0, 4),
                    ),
                  ],
                ),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    const Icon(Icons.workspace_premium, color: Colors.white, size: 24),
                    const SizedBox(width: 8),
                    Flexible(
                      child: Text(
                        ctx.tr('اشتراك مفعّل مدى الحياة — ترخيص دائم', 'Lifetime License — Permanently Active'),
                        style: const TextStyle(
                          color: Colors.white,
                          fontWeight: FontWeight.w900,
                          fontSize: 13.5,
                        ),
                        textAlign: TextAlign.center,
                      ),
                    ),
                  ],
                ),
              )
            else if (sub.status == 'active')
              Container(
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: AppColors.greenSoftOf(ctx),
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: AppColors.greenOf(ctx).withValues(alpha: .3)),
                ),
                child: Column(
                  children: [
                    Icon(Icons.verified, color: AppColors.greenOf(ctx), size: 32),
                    const SizedBox(height: 6),
                    Text(
                      ctx.l10n.isEn ? 'Subscription renewal in: $days days\n(Expires on: $expDate)' : 'متبقي على تجديد الاشتراك: $days يوم\n(ينتهي في: $expDate)',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontWeight: FontWeight.w800,
                        fontSize: 14,
                        height: 1.5,
                        color: AppColors.greenOf(ctx),
                      ),
                    ),
                  ],
                ),
              )
            else if (sub.status == 'trial' && !sub.expired)
              Container(
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: const Color(0xFF7C3AED).withValues(alpha: .1),
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: const Color(0xFF7C3AED).withValues(alpha: .3)),
                ),
                child: Column(
                  children: [
                    const Icon(Icons.workspace_premium, color: Color(0xFF7C3AED), size: 32),
                    const SizedBox(height: 6),
                    Text(
                      ctx.l10n.isEn ? 'Trial remaining: $days days\n(Ends on: $expDate)' : 'متبقي من فترتك التجريبية: $days يوم\n(تاريخ الانتهاء: $expDate)',
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        fontWeight: FontWeight.w800,
                        fontSize: 14,
                        height: 1.5,
                        color: Color(0xFF7C3AED),
                      ),
                    ),
                  ],
                ),
              )
            else
              Container(
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: AppColors.dangerSoftOf(ctx),
                  borderRadius: BorderRadius.circular(16),
                ),
                child: Text(
                  ctx.l10n.isEn ? 'Free trial ended (Expired: $expDate)\nRenew your subscription to continue cloud sync.' : 'انتهت الفترة التجريبية (انتهت في: $expDate)\nجدّد اشتراكك لمتابعة المزامنة.',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontWeight: FontWeight.w800,
                    fontSize: 13.5,
                    height: 1.5,
                    color: AppColors.dangerOf(ctx),
                  ),
                ),
              ),
          ],
        ),
        actions: [
          FilledButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(ctx.tr('حسناً', 'OK')),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final subAsync = ref.watch(subscriptionProvider);
    final sub = subAsync.valueOrNull;
    if (sub == null || sub.status == 'none') {
      return Card(
        child: ListTile(
          dense: true,
          leading: const Icon(Icons.workspace_premium_outlined, size: 20),
          title: Text(
            subAsync.isLoading
                ? context.tr('جارٍ تحميل حالة الاشتراك…', 'Loading subscription status…')
                : context.tr('فعّل المزامنة السحابية لبدء الاشتراك', 'Enable cloud sync to start subscription'),
            style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
          ),
        ),
      );
    }

    final isLifetime = _isLifetime(sub);
    final days = (sub.expiresAtMs > sub.serverNowMs
            ? ((sub.expiresAtMs - sub.serverNowMs) / 86400000).ceil()
            : 0)
        .clamp(0, 99999);
    final expDate = _fmtDate(sub.expiresAtMs);

    final (label, color, icon) = switch ((isLifetime, sub.status, sub.expired)) {
      (true, _, _) => (
          context.tr('اشتراك مفعّل مدى الحياة — ترخيص دائم', 'Lifetime License — Permanently Active'),
          const Color(0xFFD97706),
          Icons.workspace_premium,
        ),
      (_, 'active', _) => (
          context.l10n.isEn ? 'Active Paid Plan ($days days left)' : 'اشتراك مدفوع فعّال (متبقي $days يوم)',
          const Color(0xFF16A34A),
          Icons.verified,
        ),
      (_, 'trial', false) => (
          context.l10n.isEn ? 'Free Trial ($days days left)' : 'فترة تجريبية مجانية (متبقي $days يوم)',
          const Color(0xFF7C3AED),
          Icons.workspace_premium,
        ),
      _ => (
          context.tr('انتهت الفترة التجريبية', 'Free Trial Ended'),
          const Color(0xFFDC2626),
          Icons.lock_clock,
        ),
    };

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Container(
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: color.withValues(alpha: .12),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Icon(icon, color: color, size: 22),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    label,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w800,
                      color: color,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            if (isLifetime)
              Container(
                margin: const EdgeInsets.symmetric(vertical: 6),
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                decoration: BoxDecoration(
                  gradient: const LinearGradient(
                    colors: [Color(0xFFB45309), Color(0xFFF59E0B)],
                  ),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    const Icon(Icons.stars_rounded, color: Colors.white, size: 20),
                    const SizedBox(width: 8),
                    Text(
                      context.tr('اشتراك مفعّل مدى الحياة — ترخيص دائم', 'Lifetime License Active'),
                      style: const TextStyle(
                        color: Colors.white,
                        fontWeight: FontWeight.w900,
                        fontSize: 12.5,
                      ),
                    ),
                  ],
                ),
              )
            else ...[
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Row(
                  children: [
                    Text(context.tr('تاريخ الانتهاء', 'Expiry Date'),
                        style: TextStyle(
                            fontSize: 12.5, color: AppColors.text2Of(context))),
                    const Spacer(),
                    Text(expDate,
                        style: const TextStyle(
                            fontSize: 12.5, fontWeight: FontWeight.w800)),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Row(
                  children: [
                    Text(
                      sub.status == 'active'
                          ? context.tr('متبقي على التجديد', 'Days to Renewal')
                          : context.tr('المتبقي من التجربة', 'Trial Remaining'),
                      style: TextStyle(
                          fontSize: 12.5, color: AppColors.text2Of(context)),
                    ),
                    const Spacer(),
                    Text(context.l10n.isEn ? '$days days' : '$days يوم',
                        style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w800,
                            color: color)),
                  ],
                ),
              ),
            ],
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(14),
                      ),
                    ),
                    onPressed: _checking ? null : _checkSubscription,
                    icon: _checking
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.sync_rounded, size: 18),
                    label: Text(
                      context.tr('التحقق من حالة الاشتراك', 'Check Subscription Status'),
                      style: const TextStyle(fontWeight: FontWeight.w800),
                    ),
                  ),
                ),
                if (!isLifetime) ...[
                  const SizedBox(width: 8),
                  FilledButton.icon(
                    style: FilledButton.styleFrom(
                      backgroundColor:
                          sub.expired ? const Color(0xFFDC2626) : color,
                      padding: const EdgeInsets.symmetric(
                          vertical: 12, horizontal: 16),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(14),
                      ),
                    ),
                    onPressed: () =>
                        showTrialExpiredSheet(context, expired: sub.expired),
                    icon: const Icon(Icons.rocket_launch_outlined, size: 18),
                    label: Text(
                      sub.status == 'active' ? context.tr('إدارة', 'Manage') : context.tr('ترقية', 'Upgrade'),
                      style: const TextStyle(fontWeight: FontWeight.w800),
                    ),
                  ),
                ],
              ],
            ),
            if (!isLifetime) ...[
              const SizedBox(height: 10),
              OutlinedButton.icon(
                style: OutlinedButton.styleFrom(
                  padding: const EdgeInsets.symmetric(vertical: 11),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14),
                  ),
                ),
                onPressed: () => showVoucherRedeemDialog(context),
                icon: const Icon(Icons.confirmation_number_outlined, size: 18),
                label: Text(
                  context.tr('شحن كود تمديد أو ترقية', 'Redeem Extension / Upgrade Code'),
                  style: const TextStyle(fontWeight: FontWeight.w800),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// نافذة «الترقية» السفلية لميزة مقيدة (دفعة 65): تشرح الميزة وتوجّه
/// المستخدم لتسجيل الدخول (لفتح فترة تجريبية) أو تجديد اشتراكه.
Future<void> showFeatureUpgradeSheet(
  BuildContext context, {
  required String featureName,
  required String description,
  required bool expired,
}) {
  Sfx.warning();
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
    ),
    builder: (ctx) => Padding(
      padding: EdgeInsets.fromLTRB(
          20, 20, 20, 20 + MediaQuery.viewInsetsOf(ctx).bottom),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Icon(Icons.lock_open_outlined,
              size: 48, color: AppColors.primaryOf(ctx)),
          const SizedBox(height: 12),
          Text(featureName,
              style:
                  const TextStyle(fontSize: 18, fontWeight: FontWeight.w800),
              textAlign: TextAlign.center),
          const SizedBox(height: 8),
          Text(description,
              style: const TextStyle(fontSize: 12.5, height: 1.6),
              textAlign: TextAlign.center),
          const SizedBox(height: 12),
          Text(
            expired
                ? context.tr('انتهت فترتك التجريبية — جدّد اشتراكك لاستعادة هذه الميزة. بياناتك المحلية محفوظة كما هي.', 'Your free trial has ended — renew to restore this feature. Your local data remains intact.')
                : context.tr('الوضع المحلي المجاني يوفّر العمل الأساسي والنسخ الاحتياطي.\nسجّل الدخول بالبريد / Google للحصول تلقائياً على تجربة شهر (30 يوماً) لجهاز واحد بمعظم المزايا، أو فعّل الباقة المدفوعة لربط عدة أجهزة وموظفين.', 'Free local mode includes core features and backups.\nSign in with Email / Google for an automatic 30-day single-device trial, or upgrade for multi-device team sync.'),
            style: TextStyle(
                fontSize: 12.5, height: 1.6, color: AppColors.text2Of(ctx)),
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 16),
          FilledButton.icon(
            onPressed: () {
              Navigator.pop(ctx);
              showTrialExpiredSheet(context, expired: expired);
            },
            icon: const Icon(Icons.rocket_launch_outlined, size: 18),
            label: Text(
                expired ? context.tr('تجديد الاشتراك', 'Renew Subscription') : context.tr('تفاصيل التجربة والترقية', 'Trial & Upgrade Details')),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(ctx.tr('لاحقاً', 'Later')),
          ),
        ],
      ),
    ),
  );
}

/// (دفعة 65-ب) هل تُوسم مخرجات هذه الميزة بختم التطبيق؟
///
/// القاعدة الجديدة: **لا حظر**. الحساب المقيد — غير المربوط بالسحابة أو
/// منتهية تجربته — يستخدم الميزة كاملة، وتُختم مخرجاتها وحدها:
///   • إشعارات الواتساب: تُرسل فوراً، بالإجمالي لا بالتفصيل، مع ختم.
///   • شعار المتجر: مسموح (الشعارات الجمالية لا تُحجب).
///   • تصدير PDF: متاح، وعليه ختم مائي على كل صفحة.
/// هكذا يبقى المستخدم منتجاً، ويبقى دافع الترقية ظاهراً ولطيفاً.
Future<bool> featureNeedsStamp(WidgetRef ref, Feature feature) async {
  try {
    final sub = await ref.read(subscriptionProvider.future);
    return FeatureAccessGuard.shouldWatermark(sub, feature);
  } catch (_) {
    // تعذّر حسم حالة الاشتراك: لا نختم عقاباً على خطأ عارض.
    return false;
  }
}

/// بطاقة التفعيل/التجديد: تُستخدم بعد الانتهاء (تجديد) وأثناء السريان
/// (ترقية مبكرة) — العنوان والنبرة يتكيفان مع الحالة.
Future<void> showTrialExpiredSheet(BuildContext context,
    {bool expired = true}) async {
  if (expired) {
    Sfx.warning();
  } else {
    Sfx.notify();
  }
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
    ),
    builder: (ctx) => Padding(
      padding: EdgeInsets.fromLTRB(
          20, 20, 20, 20 + MediaQuery.viewInsetsOf(ctx).bottom),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Icon(expired ? Icons.lock_clock : Icons.rocket_launch,
              size: 52,
              color: expired
                  ? const Color(0xFFDC2626)
                  : const Color(0xFF7C3AED)),
          const SizedBox(height: 12),
          Text(
            expired ? context.tr('انتهت الفترة التجريبية', 'Free Trial Ended') : context.tr('ترقية / تجديد الاشتراك', 'Upgrade / Renew Subscription'),
            style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w800),
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 8),
          Text(
            expired
                ? ctx.tr('بياناتك المحلية بأمان ويمكنك مواصلة العمل عليها، لكن المزايا السحابية توقفت:\n• المزامنة اللحظية بين الأجهزة\n• ربط أجهزة جديدة\n• النسخ الاحتياطي السحابي\n\nفعّل اشتراكك لاستئناف كل شيء فوراً من حيث توقف.', 'Your local data is safe, while cloud features are paused:\n• Live device sync\n• Link new devices\n• Cloud backups\n\nActivate your subscription to resume immediately.')
                : ctx.tr('فعّل اشتراكك الدائم قبل انتهاء التجربة لتستمر كل المزايا السحابية دون أي انقطاع:\n• المزامنة اللحظية بين الأجهزة\n• ربط أجهزة الفريق\n• النسخ الاحتياطي السحابي', 'Activate your subscription before the trial ends to keep all cloud features running:\n• Live device sync\n• Link team devices\n• Cloud backups'),
            style: const TextStyle(fontSize: 13, height: 1.7),
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 18),
          FilledButton.icon(
            style: FilledButton.styleFrom(
              backgroundColor: const Color(0xFF16A34A),
              padding: const EdgeInsets.symmetric(vertical: 13),
            ),
            onPressed: () {
              Navigator.pop(ctx);
              Navigator.of(context).push(MaterialPageRoute(
                  builder: (_) => const PurchaseScreen()));
            },
            icon: const Icon(Icons.verified_outlined),
            label: Text(ctx.tr('طلب الترخيص وتفعيل الحساب', 'Request License & Activate'),
                style: const TextStyle(fontWeight: FontWeight.w700)),
          ),
          const SizedBox(height: 8),
          OutlinedButton.icon(
            style: OutlinedButton.styleFrom(
              padding: const EdgeInsets.symmetric(vertical: 13),
            ),
            onPressed: () async {
              final tel = Uri.parse('tel:$kActivationContact');
              try {
                await launchUrl(tel);
              } catch (_) {}
            },
            icon: const Icon(Icons.call_outlined),
            label: Text(ctx.tr('اتصال مباشر', 'Direct Call')),
          ),
          const SizedBox(height: 8),
          // شاشة الشراء الكاملة: المزايا + إرسال كود التفعيل + تأكيد الشراء.
          FilledButton.tonalIcon(
            style: FilledButton.styleFrom(
              padding: const EdgeInsets.symmetric(vertical: 13),
            ),
            onPressed: () {
              Navigator.pop(ctx);
              Navigator.of(context).push(MaterialPageRoute(
                  builder: (_) => const PurchaseScreen()));
            },
            icon: const Icon(Icons.workspace_premium),
            label: Text(ctx.tr('شراء التطبيق — عرض كل المزايا', 'Buy App — View All Features'),
                style: const TextStyle(fontWeight: FontWeight.w700)),
          ),
          const SizedBox(height: 6),
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(expired ? ctx.tr('متابعة بالعمل المحلي فقط', 'Continue Offline Only') : ctx.tr('لاحقاً', 'Later'),
                style: TextStyle(color: AppColors.text3Of(ctx))),
          ),
        ],
      ),
    ),
  );
}


bool Function(String text)? debugLaunchActivationWhatsAppOverride;

/// فتح محادثة واتساب على رقم التفعيل — متانة أندرويد 11+:
/// (1) الرابط المباشر whatsapp://send (يتطلب <queries> المصرّح بها)،
/// (2) احتياط wa.me في المتصفح الخارجي، (3) احتياط أخير بالوضع الافتراضي.
Future<bool> launchActivationWhatsApp(String text) async {
  if (debugLaunchActivationWhatsAppOverride != null) {
    return debugLaunchActivationWhatsAppOverride!(text);
  }
  final phone = kActivationContact.replaceAll('+', '');
  final encoded = Uri.encodeComponent(text);
  final direct = Uri.parse('whatsapp://send?phone=$phone&text=$encoded');
  final web = Uri.parse('https://wa.me/$phone?text=$encoded');
  try {
    if (await canLaunchUrl(direct).timeout(const Duration(milliseconds: 500))) {
      if (await launchUrl(direct, mode: LaunchMode.externalApplication).timeout(const Duration(seconds: 1))) {
        return true;
      }
    }
  } catch (_) {}
  try {
    return await launchUrl(web, mode: LaunchMode.externalApplication)
        .timeout(const Duration(seconds: 1));
  } catch (_) {
    return false;
  }
}

// ==================== شاشة شراء التطبيق (الخطة الفردية) ====================

/// صف ميزة في شاشة الشراء.
class _FeatureRow extends StatelessWidget {
  final IconData icon;
  final String title;
  final String desc;
  const _FeatureRow(this.icon, this.title, this.desc);

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 7),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              padding: const EdgeInsets.all(7),
              decoration: BoxDecoration(
                color: const Color(0xFF7C3AED).withValues(alpha: .10),
                borderRadius: BorderRadius.circular(9),
              ),
              child: Icon(icon, size: 18, color: const Color(0xFF7C3AED)),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title,
                      style: const TextStyle(
                          fontSize: 13, fontWeight: FontWeight.w800)),
                  Text(desc,
                      style: TextStyle(
                          fontSize: 11.5,
                          height: 1.5,
                          color: AppColors.text2Of(context))),
                ],
              ),
            ),
          ],
        ),
      );
}

/// شاشة «طلب الترخيص وتفعيل الحساب»: جمع بيانات المنشأة والمشترك (إلزامية)
/// + [إرسال طلب الترخيص] عبر واتساب برسالة مجهزة مع معرف الجهاز وكود الترخيص
/// + [تأكيد عملية الشراء] بفحص التفعيل السحابي فوراً دون مسح بيانات.
class PurchaseScreen extends ConsumerStatefulWidget {
  /// اسم الميزة التي قادت المستخدم هنا (للعنوان التسويقي) — اختياري.
  final String? lockedFeature;
  final String? initialDeviceId;
  final String? initialLicenseKey;

  const PurchaseScreen({
    super.key,
    this.lockedFeature,
    this.initialDeviceId,
    this.initialLicenseKey,
  });

  @override
  ConsumerState<PurchaseScreen> createState() => _PurchaseScreenState();
}

class _PurchaseScreenState extends ConsumerState<PurchaseScreen> {
  final _formKey = GlobalKey<FormState>();
  late final TextEditingController _clientNameCtrl;
  late final TextEditingController _storeNameCtrl;
  late final TextEditingController _phoneCtrl;

  String _deviceId = '';
  String _licenseKey = '';
  bool _verifying = false;
  bool _submitted = false;
  bool _loadingDev = true;

  @override
  void initState() {
    super.initState();
    final user = ref.read(currentUserProvider).valueOrNull;
    final devName = ref.read(ownDeviceNameProvider).valueOrNull?.trim() ?? '';
    final st = ref.read(settingsProvider).valueOrNull ?? const {};

    final rawClient = (devName.isNotEmpty
            ? devName
            : (st['profile.owner_name'] ??
                st['account.name'] ??
                user?.name ??
                ''))
        .trim();
    final initialClient = (rawClient == 'المدير' ||
            rawClient == 'المالك' ||
            rawClient == 'مدير النظام')
        ? ''
        : rawClient;

    final rawStore = (st['businessName'] ?? '').trim();
    final initialStore =
        (rawStore == 'متجري' || rawStore == 'منشأتي') ? '' : rawStore;

    _clientNameCtrl = TextEditingController(text: initialClient);
    _storeNameCtrl = TextEditingController(text: initialStore);
    _phoneCtrl = TextEditingController(
      text: (st['phone'] ?? st['whatsapp'] ?? '').trim(),
    );

    if (widget.initialDeviceId != null && widget.initialDeviceId!.isNotEmpty) {
      _deviceId = widget.initialDeviceId!;
      _licenseKey = widget.initialLicenseKey ?? generateLicenseKey(_deviceId);
      _loadingDev = false;
    } else {
      _initIds();
    }
  }

  Future<void> _initIds() async {
    try {
      final repo = ref.read(repoProvider);
      final id = await ensureDeviceId(repo);
      final key = generateLicenseKey(id);
      if (mounted) {
        setState(() {
          _deviceId = id;
          _licenseKey = key;
          _loadingDev = false;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _loadingDev = false);
    }
  }

  Future<String> _resolveRegisteredEmail(Repo repo) async {
    try {
      final st = await repo.settings();
      var em = (st['account.email'] ?? st['email'] ?? '').trim().toLowerCase();
      if (em.isNotEmpty && em.contains('@')) return em;
      em = (await FirebaseAuthRest.savedEmail(repo)).trim().toLowerCase();
      if (em.isNotEmpty && em.contains('@')) {
        await repo.setSetting('account.email', em);
        await repo.setSetting('email', em);
        return em;
      }
      final db = await repo.database;
      final gu = await GoogleAuthService(db).currentUserFromDb();
      if (gu != null && gu.email.trim().contains('@')) {
        em = gu.email.trim().toLowerCase();
        await repo.setSetting('account.email', em);
        await repo.setSetting('email', em);
        return em;
      }
    } catch (_) {}
    return '';
  }

  @override
  void dispose() {
    _clientNameCtrl.dispose();
    _storeNameCtrl.dispose();
    _phoneCtrl.dispose();
    super.dispose();
  }

  /// إرسال طلب الترخيص: التحقق الصارم من الحقول الإجبارية (الاسم، المنشأة، الهاتف)
  /// واشتراط التسجيل بالبريد الإلكتروني أولاً لضمان وجود مساحة عمل سحابية في تطبيق الإدارة.
  Future<void> _sendActivationRequest() async {
    setState(() => _submitted = true);
    Sfx.click();

    if (!_formKey.currentState!.validate()) {
      Sfx.warning();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(context.tr('يرجى إدخال اسم المنشأة والمستخدم ورقم الهاتف للمتابعة', 'Please enter workspace name, user name, and phone to continue')),
          backgroundColor: const Color(0xFFDC2626),
        ),
      );
      return;
    }

    final clientName = _clientNameCtrl.text.trim();
    final storeName = _storeNameCtrl.text.trim();
    final phone = _phoneCtrl.text.trim();

    try {
      final repo = ref.read(repoProvider);
      final isEn = context.l10n.isEn;
      final cachedSt = ref.read(settingsProvider).valueOrNull;
      final cachedWsMode = ref.read(workspaceModeProvider).valueOrNull;
      final cachedGoogleLinked =
          ref.read(googleLinkedProvider).valueOrNull ?? false;

      final String wsMode = cachedWsMode ?? await repo.workspaceMode();
      String email =
          (cachedSt?['account.email'] ?? cachedSt?['email'] ?? '')
              .trim()
              .toLowerCase();
      if (email.isEmpty && cachedSt == null) {
        email = await _resolveRegisteredEmail(repo);
      }

      if (wsMode != 'member' &&
          !cachedGoogleLinked &&
          (email.isEmpty || !email.contains('@'))) {
        Sfx.warning();
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                context.tr('لا يمكن إرسال طلب الاشتراك قبل التسجيل بالبريد الإلكتروني. يرجى إكمال التسجيل بالبريد الإلكتروني أولاً لتظهر منشأتك لدى الإدارة.', 'Please complete email registration first before submitting a subscription request.'),
              ),
              backgroundColor: const Color(0xFFDC2626),
              duration: const Duration(seconds: 5),
            ),
          );
        }
        return;
      }

      final devId =
          _deviceId.isNotEmpty ? _deviceId : await ensureDeviceId(repo);
      final licenseKey = _licenseKey.isNotEmpty
          ? _licenseKey
          : generateLicenseKey(devId);

      // حفظ البيانات وتسجيل الطلب في الخلفية أو تسلسلياً
      unawaited(() async {
        try {
          await repo.setSetting('businessName', storeName);
          await repo.setSetting('phone', phone);
          await repo.setSetting('whatsapp', phone);
          await repo.setSetting('account.name', clientName);
          await repo.setSetting('profile.owner_name', clientName);
          if (clientName.isNotEmpty) {
            await repo.renameSelfDevice(clientName);
          }
          var ws = await SubscriptionGuard.workspaceIdFor(repo);
          if (ws.isEmpty || ws == 'default') {
            final db = await repo.database;
            ws = await ensureWorkspace(db, repo: repo);
          }
          if (email.isNotEmpty && ws.isNotEmpty && ws != 'default') {
            await repo.setSetting('cloudWorkspaceProvisioned', '1');
            await repo.setSetting('account.type', 'enterprise');
          }
          final st = await repo.settings();
          final url = effectiveBackendUrl(st['cloudBackendUrl']);
          if (url.isNotEmpty && ws.isNotEmpty && ws != 'default') {
            await SubscriptionGuard.registerLicenseRequest(
              repo,
              backendUrl: url,
              workspaceId: ws,
              clientName: clientName,
              storeName: storeName,
              phone: phone,
              deviceId: devId,
              licenseKey: licenseKey,
            );
          }
        } catch (_) {}
      }());

      // رسالة قصيرة مطمئنة: تقتصر على البيانات الضرورية لإصدار التفعيل
      // (اسم المنشأة + كود التفعيل الواحد). لا تُرسل بيانات تقنية مربكة
      // (Device ID، بصمة التفعيل، معرف المنشأة، البريد، الهاتف) — فكلها
      // مُسجلّة سلفاً في طلب التسجيل الخاطفي ولا حاجة لتكرارها للمستخدم.
      final msg =
          isEn
              ? 'Hello, I would like to activate my Almohaseb subscription:\n🏢 Workspace: $storeName\n👤 Name: $clientName\n${email.isNotEmpty ? '📧 Email: $email\n' : ''}⚡ Activation Code: $licenseKey'
              : 'السلام عليكم، أود طلب تفعيل اشتراك تطبيق المحاسب (Almohaseb):\n🏢 اسم المنشأة: $storeName\n👤 الاسم: $clientName\n${email.isNotEmpty ? '📧 البريد الإلكتروني: $email\n' : ''}⚡ كود التفعيل: $licenseKey';

      final ok = await launchActivationWhatsApp(msg);
      if (!ok) throw Exception('wa-launch-failed');
    } catch (_) {
      if (mounted) {
        showSnack(context, context.tr('تعذّر فتح واتساب — تأكد من تثبيته.', 'Failed to open WhatsApp — check if installed.'), error: true);
      }
    }
  }

  /// التحقق من التفعيل السحابي: فحص قسري لعقدة الاشتراك — إن قلبها
  /// المشغّل إلى active تسري الترقية فوراً على هذا الجهاز.
  Future<void> _confirmPurchase() async {
    setState(() => _verifying = true);
    Sfx.click();
    try {
      final repo = ref.read(repoProvider);
      final wsMode = await repo.workspaceMode();
      final email = await _resolveRegisteredEmail(repo);
      if (wsMode != 'member' && (email.isEmpty || !email.contains('@'))) {
        Sfx.warning();
        if (mounted) {
          showSnack(
            context,
            context.tr('يرجى إكمال التسجيل بالبريد الإلكتروني أولاً قبل تفعيل الاشتراك.', 'Please complete email sign-up before activating subscription.'),
            error: true,
          );
        }
        return;
      }
      final st = await repo.settings();
      final url = effectiveBackendUrl(st['cloudBackendUrl']);
      if (url.isEmpty) {
        if (mounted) {
          showSnack(context,
              context.tr('فعّل المزامنة السحابية أولاً من الإعدادات ليكتمل التحقق.', 'Enable cloud sync in Settings first to verify.'),
              error: true);
        }
        return;
      }
      final ws = await SubscriptionGuard.workspaceIdFor(repo);
      if (ws.isEmpty || ws == 'default') {
        if (mounted) {
          showSnack(
            context,
            context.tr('يرجى إكمال التسجيل بالبريد الإلكتروني أولاً لإنشاء مساحة عمل المنشأة.', 'Please complete email sign-up first to create a workspace.'),
            error: true,
          );
        }
        return;
      }
      SubscriptionGuard.debugReset(); // تجاوز الكاش — قراءة حقيقية الآن.
      final sub = await SubscriptionGuard.check(repo,
          backendUrl: url, workspaceId: ws, force: true);
      if (!mounted) return;
      if (sub.isSubscribed) {
        Sfx.success();
        bump(ref);
        await showDialog<void>(
          context: context,
          builder: (ctx) => AlertDialog(
            icon: const Icon(Icons.verified,
                color: Color(0xFF16A34A), size: 44),
            title: Text(ctx.tr('🎉 تم تفعيل اشتراكك بنجاح', '🎉 Subscription Activated!')),
            content: Text(
              ctx.tr('كل المزايا فُتحت فوراً على هذا الجهاز — دون مسح بيانات أو إعادة تثبيت. شكراً لثقتك!', 'All features are now unlocked on this device without erasing any data. Thank you!'),
              style: const TextStyle(height: 1.6),
              textAlign: TextAlign.center,
            ),
            actions: [
              FilledButton(
                onPressed: () => Navigator.pop(ctx),
                child: Text(ctx.tr('ابدأ الاستخدام', 'Get Started')),
              ),
            ],
          ),
        );
        if (mounted) Navigator.of(context).maybePop();
      } else {
        Sfx.warning();
        showSnack(
            context,
            context.tr('لم يُرصد تفعيل بعد. أرسل كود التفعيل عبر واتساب وسيُفعَّل اشتراكك خلال دقائق، ثم اضغط هنا مجدداً.', 'Activation not detected yet. Send the code via WhatsApp and tap here again in a few minutes.'),
            error: true);
      }
    } catch (_) {
      if (mounted) {
        showSnack(context, context.tr('تعذّر التحقق — تأكد من اتصال الإنترنت.', 'Verification failed — check your internet connection.'),
            error: true);
      }
    } finally {
      if (mounted) setState(() => _verifying = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(context.tr('طلب الترخيص وتفعيل الحساب', 'Request License & Activate Account'))),
      body: Form(
        key: _formKey,
        autovalidateMode: _submitted
            ? AutovalidateMode.onUserInteraction
            : AutovalidateMode.disabled,
        child: ListView(
          padding: const EdgeInsets.fromLTRB(18, 14, 18, 30),
          children: [
            Container(
              padding: const EdgeInsets.all(18),
              decoration: BoxDecoration(
                gradient: const LinearGradient(
                  colors: [Color(0xFF7C3AED), Color(0xFF2563EB)],
                  begin: Alignment.topRight,
                  end: Alignment.bottomLeft,
                ),
                borderRadius: BorderRadius.circular(18),
              ),
              child: Column(
                children: [
                  const Icon(Icons.workspace_premium,
                      color: Colors.white, size: 44),
                  const SizedBox(height: 8),
                  Text(
                    widget.lockedFeature == null
                        ? context.tr('طلب ترخيص وتفعيل الاشتراك', 'Request License & Activation')
                        : (context.l10n.isEn ? '«${context.l10n.text(widget.lockedFeature!)}» is a Paid Feature' : '«${widget.lockedFeature}» ميزة مدفوعة'),
                    style: const TextStyle(
                        color: Colors.white,
                        fontSize: 16.5,
                        fontWeight: FontWeight.w800),
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 4),
                  Text(
                    context.tr('أدخل بيانات المنشأة والمسؤول لإصدار رخصة التشغيل وتفعيل كافة القدرات فوراً.', 'Enter workspace and manager info to issue your license and unlock all features.'),
                    style: const TextStyle(color: Colors.white70, fontSize: 12),
                    textAlign: TextAlign.center,
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),

            // تنبيه إلزامية التسجيل بالبريد الإلكتروني قبل طلب الاشتراك
            Consumer(
              builder: (ctx, rref, _) {
                final st =
                    rref.watch(settingsProvider).valueOrNull ?? const {};
                final wsMode =
                    rref.watch(workspaceModeProvider).valueOrNull ??
                        'standalone';
                final googleLinked =
                    rref.watch(googleLinkedProvider).valueOrNull ?? false;
                final email =
                    (st['account.email'] ?? st['email'] ?? '').trim();
                final hasEmail =
                    wsMode == 'member' || googleLinked || email.contains('@');
                if (hasEmail) return const SizedBox.shrink();
                return Container(
                  margin: const EdgeInsets.only(bottom: 14),
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: const Color(0xFFFEF2F2),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                      color: const Color(0xFFDC2626).withValues(alpha: .35),
                      width: 1.2,
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          const Icon(Icons.mark_email_unread_outlined,
                              color: const Color(0xFFDC2626), size: 20),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              context.tr('يجب التسجيل بالبريد الإلكتروني أولاً قبل طلب الاشتراك', 'Email sign-up is required before requesting a subscription'),
                              style: const TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w800,
                                color: const Color(0xFFDC2626),
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      Text(
                        context.tr('حسابك يعمل حالياً بالوضع المحلي بدون بريد إلكتروني، لذلك لا توجد له مساحة عمل في نظام التراخيص. يرجى ربط بريدك الإلكتروني أولاً لتظهر منشأتك لدى الإدارة ويتم تفعيل اشتراكك فوراً.', 'Your account is currently local-only with no email. Link your email first to appear in the license system and activate your subscription.'),
                        style: const TextStyle(
                          fontSize: 11.5,
                          height: 1.5,
                          color: const Color(0xFF7F1D1D),
                        ),
                      ),
                      const SizedBox(height: 10),
                      FilledButton.icon(
                        style: FilledButton.styleFrom(
                          backgroundColor: const Color(0xFFDC2626),
                          padding: const EdgeInsets.symmetric(vertical: 10),
                        ),
                        onPressed: () {
                          Navigator.of(context).push(
                            MaterialPageRoute<void>(
                              builder: (_) => const OnboardingScreen(),
                            ),
                          );
                        },
                        icon: const Icon(Icons.login_rounded, size: 18),
                        label: Text(
                          context.tr('إكمال التسجيل بالبريد الإلكتروني الآن', 'Complete Email Sign-Up Now'),
                          style: const TextStyle(fontWeight: FontWeight.w800),
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),

            // كرت البيانات الإجبارية
            Card(
              elevation: 0,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(16),
                side: BorderSide(
                  color: AppColors.primary.withValues(alpha: .25),
                  width: 1.2,
                ),
              ),
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Container(
                          padding: const EdgeInsets.all(6),
                          decoration: BoxDecoration(
                            color: AppColors.primary.withValues(alpha: .12),
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: const Icon(Icons.badge_outlined,
                              size: 18, color: AppColors.primary),
                        ),
                        const SizedBox(width: 8),
                        Text(
                          context.tr('بيانات المشترك والمنشأة (إلزامية)', 'Subscriber & Workspace Info (Required)'),
                          style: const TextStyle(
                              fontSize: 14, fontWeight: FontWeight.w800),
                        ),
                        const Spacer(),
                        Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 8, vertical: 3),
                          decoration: BoxDecoration(
                            color: const Color(0xFFDC2626)
                                .withValues(alpha: .10),
                            borderRadius: BorderRadius.circular(20),
                          ),
                          child: Text(
                            context.tr('مطلوب *', 'Required *'),
                            style: const TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w800,
                              color: const Color(0xFFDC2626),
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Text(
                      context.tr('يرجى ملء الحقول التالية لمتابعة طلب الترخيص وإرسال معرف الجهاز:', 'Fill in the following fields to submit your license request and device ID:'),
                      style: TextStyle(
                          fontSize: 11.5, color: AppColors.text2Of(context)),
                    ),
                    const SizedBox(height: 14),

                    // 1. اسم العميل / المسؤول
                    TextFormField(
                      controller: _clientNameCtrl,
                      decoration: InputDecoration(
                        labelText: context.tr('اسم العميل / المسؤول *', 'Client / Manager Name *'),
                        hintText: context.tr('مثال: محمد عبدالله', 'e.g. John Doe'),
                        prefixIcon: const Icon(Icons.person_outline, size: 20),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(AppRadius.field),
                        ),
                        isDense: true,
                      ),
                      validator: (val) {
                        final t = val?.trim() ?? '';
                        if (t.isEmpty) {
                          return context.tr('يرجى إدخال اسم المنشأة والمستخدم ورقم الهاتف للمتابعة', 'Please enter workspace name, user name, and phone to continue');
                        }
                        if (t == 'المدير' ||
                            t == 'المالك' ||
                            t == 'مدير النظام') {
                          return context.l10n.isEn ? 'Please enter the actual manager name instead of ($t)' : 'يرجى إدخال اسم المسؤول الفعلي بدلاً من ($t)';
                        }
                        return null;
                      },
                    ),
                    const SizedBox(height: 12),

                    // 2. اسم المنشأة / المحل
                    TextFormField(
                      controller: _storeNameCtrl,
                      decoration: InputDecoration(
                        labelText: context.tr('اسم المنشأة / المحل *', 'Workspace / Store Name *'),
                        hintText: context.tr('مثال: سوبرماركت النور', 'e.g. Al-Noor Supermarket'),
                        prefixIcon:
                            const Icon(Icons.storefront_outlined, size: 20),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(AppRadius.field),
                        ),
                        isDense: true,
                      ),
                      validator: (val) {
                        final t = val?.trim() ?? '';
                        if (t.isEmpty) {
                          return context.tr('يرجى إدخال اسم المنشأة والمستخدم ورقم الهاتف للمتابعة', 'Please enter workspace name, user name, and phone to continue');
                        }
                        if (t == 'متجري' || t == 'منشأتي') {
                          return context.l10n.isEn ? 'Please enter the actual business name instead of ($t)' : 'يرجى إدخال الاسم التجاري الفعلي للمنشأة بدلاً من ($t)';
                        }
                        return null;
                      },
                    ),
                    const SizedBox(height: 12),

                    // 3. رقم الهاتف / الواتساب
                    TextFormField(
                      controller: _phoneCtrl,
                      keyboardType: TextInputType.phone,
                      decoration: InputDecoration(
                        labelText: context.tr('رقم الهاتف / الواتساب *', 'Phone / WhatsApp *'),
                        hintText: context.tr('مثال: 771234567 أو +967771234567', 'e.g. +967771234567'),
                        prefixIcon: const Icon(Icons.phone_outlined, size: 20),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(AppRadius.field),
                        ),
                        isDense: true,
                      ),
                      validator: (val) {
                        final text = val?.trim() ?? '';
                        if (text.isEmpty) {
                          return context.tr('يرجى إدخال اسم المنشأة والمستخدم ورقم الهاتف للمتابعة', 'Please enter workspace name, user name, and phone to continue');
                        }
                        final digits =
                            text.replaceAll(RegExp(r'[^0-9]'), '');
                        if (digits.length < 7 || digits.length > 15) {
                          return context.tr('يرجى إدخال رقم هاتف صحيح للمتابعة', 'Please enter a valid phone number');
                        }
                        return null;
                      },
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 12),

            // بطاقة معرف الجهاز وكود الترخيص
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: AppColors.bgOf(context),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(
                  color: AppColors.borderOf(context),
                  width: 1,
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const Icon(Icons.devices,
                          size: 16, color: AppColors.primary),
                      const SizedBox(width: 6),
                      Text(context.tr('معرف الجهاز (Device ID):', 'Device ID:'),
                          style: const TextStyle(
                              fontSize: 12, fontWeight: FontWeight.w700)),
                      const Spacer(),
                      if (_deviceId.isNotEmpty)
                        IconButton(
                          tooltip: context.tr('نسخ معرف الجهاز', 'Copy Device ID'),
                          visualDensity: VisualDensity.compact,
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints(
                              minWidth: 26, minHeight: 26),
                          icon: const Icon(Icons.copy, size: 14),
                          onPressed: () {
                            Clipboard.setData(ClipboardData(text: _deviceId));
                            showSnack(context, context.tr('نُسخ معرف الجهاز ✓', 'Device ID copied ✓'));
                          },
                        ),
                    ],
                  ),
                  Text(
                    _loadingDev
                        ? context.tr('جارٍ قراءة معرف الجهاز…', 'Reading Device ID…')
                        : (_deviceId.isNotEmpty
                            ? _deviceId
                            : context.tr('تعذّر تحديد المعرف', 'Could not determine ID')),
                    textDirection: TextDirection.ltr,
                    style: const TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w800,
                      fontFamily: 'monospace',
                    ),
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      const Icon(Icons.key,
                          size: 16, color: Color(0xFF7C3AED)),
                      const SizedBox(width: 6),
                      Text(context.tr('كود الترخيص:', 'License Key:'),
                          style: const TextStyle(
                              fontSize: 12, fontWeight: FontWeight.w700)),
                      const Spacer(),
                      if (_licenseKey.isNotEmpty)
                        IconButton(
                          tooltip: context.tr('نسخ كود الترخيص', 'Copy License Key'),
                          visualDensity: VisualDensity.compact,
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints(
                              minWidth: 26, minHeight: 26),
                          icon: const Icon(Icons.copy, size: 14),
                          onPressed: () {
                            Clipboard.setData(
                                ClipboardData(text: _licenseKey));
                            showSnack(context, context.tr('نُسخ كود الترخيص ✓', 'License key copied ✓'));
                          },
                        ),
                    ],
                  ),
                  Text(
                    _licenseKey.isNotEmpty ? _licenseKey : 'NX-PENDING',
                    textDirection: TextDirection.ltr,
                    style: const TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w800,
                      fontFamily: 'monospace',
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),

            // زر إرسال طلب الترخيص ومعرف الجهاز (واتساب)
            FilledButton.icon(
              style: FilledButton.styleFrom(
                backgroundColor: const Color(0xFF16A34A),
                padding: const EdgeInsets.symmetric(vertical: 14),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(AppRadius.button),
                ),
              ),
              onPressed: _sendActivationRequest,
              icon: const Icon(Icons.send_rounded),
              label: Text(context.tr('إرسال طلب الترخيص ومعرف الجهاز (واتساب)', 'Send License Request & Device ID (WhatsApp)'),
                  style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 13.5)),
            ),
            const SizedBox(height: 10),

            // زر تأكيد عملية الشراء والتحقق من التفعيل
            OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                padding: const EdgeInsets.symmetric(vertical: 14),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(AppRadius.button),
                ),
              ),
              onPressed: _verifying ? null : _confirmPurchase,
              icon: _verifying
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2.2))
                  : const Icon(Icons.verified_outlined),
              label: Text(
                  _verifying
                      ? context.tr('جارٍ التحقق من التفعيل…', 'Checking activation…')
                      : context.tr('اضغط هنا لتأكيد عملية الشراء والتحقق من التفعيل', 'Tap here to confirm purchase & check activation'),
                  style: const TextStyle(fontWeight: FontWeight.w700)),
            ),
            const SizedBox(height: 8),
            Center(
              child: Text(
                context.tr('بعد إرسال الطلب واعتماده من المدير يُفعَّل اشتراكك سحابياً — اضغط زر التأكيد ليسري فوراً دون مسح بيانات.', 'Once approved, your cloud subscription activates — tap Confirm to apply immediately without data loss.'),
                style:
                    TextStyle(fontSize: 11, color: AppColors.text3Of(context)),
                textAlign: TextAlign.center,
              ),
            ),
            const SizedBox(height: 18),

            // بطاقة شحن كود التمديد أو الترقية — مخفية تماماً لاشتراكات مدى الحياة
            Builder(
              builder: (context) {
                final sub = SubscriptionGuard.lastState;
                final isLifetime = sub.status == 'active' &&
                    (sub.planType == 'lifetime' ||
                        sub.expiresAtMs >=
                            DateTime(2090).millisecondsSinceEpoch);
                if (isLifetime) return const SizedBox.shrink();
                return Container(
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: const Color(0xFF7C3AED).withValues(alpha: .06),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                      color: const Color(0xFF7C3AED).withValues(alpha: .25),
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          const Icon(Icons.confirmation_number_outlined,
                              color: const Color(0xFF7C3AED), size: 20),
                          const SizedBox(width: 8),
                          Text(
                            context.tr('شحن كود تمديد أو ترقية', 'Redeem Extension / Upgrade Code'),
                            style: const TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w800,
                              color: const Color(0xFF7C3AED),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      Text(
                        context.tr('إذا حصلت على كود مسبق الدفع، اشحنه هنا لتمديد أو ترقية اشتراكك فورياً دون انتظار.', 'If you have a prepaid code, redeem it here to extend or upgrade immediately.'),
                        style: TextStyle(
                          fontSize: 11.5,
                          color: AppColors.text2Of(context),
                          height: 1.4,
                        ),
                      ),
                      const SizedBox(height: 10),
                      FilledButton.tonalIcon(
                        style: FilledButton.styleFrom(
                          padding: const EdgeInsets.symmetric(vertical: 12),
                        ),
                        onPressed: () => showVoucherRedeemDialog(context),
                        icon: const Icon(Icons.qr_code_2_rounded, size: 18),
                        label: Text(
                          context.tr('شحن كود تمديد أو ترقية', 'Redeem Extension / Upgrade Code'),
                          style: const TextStyle(fontWeight: FontWeight.w800),
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
            const SizedBox(height: 18),
            const Divider(height: 1),
            const SizedBox(height: 16),

            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: AppColors.bgOf(context),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: AppColors.borderOf(context)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    context.tr('مقارنة أوضاع الاستخدام:', 'Plan Comparison:'),
                    style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w800),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    context.tr('• الاستخدام المحلي المجاني: تقييد الديون والعمليات اليومية والنسخ/الاستعادة محلياً وعلى Google Drive دون اشتراك.\n• التجربة التلقائية بالبريد (30 يوماً): فتح المزايا المتقدمة والنسخ السحابي لجهاز واحد ضمن المنشأة.\n• الباقات المدفوعة: تعدد الأجهزة، ربط الموظفين بصلاحيات محددة، والمزامنة الفورية المستمرة.', '• Free Local Mode: Core accounting & local/Drive backup with no subscription.\n• Email Trial (30 days): Advanced features & cloud backup for 1 device.\n• Paid Plans: Multi-device, staff roles & permissions, and real-time sync.'),
                    style: TextStyle(
                      fontSize: 11.5,
                      height: 1.55,
                      color: AppColors.text2Of(context),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),

            Text(context.tr('✨ المزايا المفتوحة بالاشتراك:', '✨ Features Unlocked with Subscription:'),
                style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w800)),
            const SizedBox(height: 8),
            _FeatureRow(Icons.category_outlined, context.tr('التصنيفات', 'Categories'),
                context.tr('إنشاء واستخدام تصنيفات الحسابات والأصناف بلا حدود.', 'Create and use unlimited account & item categories.')),
            _FeatureRow(Icons.notifications_active_outlined,
                context.tr('الإشعارات والرسائل التلقائية', 'Alerts & Auto Messages'),
                context.tr('رسائل الرصيد للعملاء وتنبيهات تلقائية ذكية.', 'Customer balance messages and smart automated alerts.')),
            _FeatureRow(Icons.cloud_upload_outlined,
                context.tr('النسخ الاحتياطي السحابي', 'Cloud Backup'),
                context.tr('نسخة يومية آمنة ومزامنة بياناتك عبر السحابة.', 'Safe daily backups and cloud data sync.')),
            _FeatureRow(Icons.settings_backup_restore_outlined,
                context.tr('نقاط الاسترجاع', 'Recovery Points'),
                context.tr('استرجاع بياناتك لأي نقطة محددة أو دمج قواعد البيانات.', 'Restore data to any snapshot or merge databases.')),
            _FeatureRow(Icons.manage_search_outlined,
                context.tr('البحث الشامل المتقدم', 'Advanced Global Search'),
                context.tr('بحث فوري عميق في الحسابات والعمليات والتصنيفات.', 'Instant deep search across accounts, transactions, and categories.')),
            _FeatureRow(Icons.devices_other_outlined,
                context.tr('تعدد الأجهزة (باقة المؤسسات)', 'Multi-Device (Business Plan)'),
                context.tr('فريق كامل بأدوار وصلاحيات ومزامنة لحظية وسجل تدقيق.', 'Full team with roles, permissions, live sync, and audit log.')),
          ],
        ),
      ),
    );
  }
}

// ==================== ودجة القفل 🔒 للمزايا المدفوعة ====================

/// تغلّف أي قسم/بلاطة ميزة مدفوعة: مفتوحة = تُعرض كما هي؛ مقفلة = تبقى
/// ظاهرة بتدرج رمادي ومؤشر 🔒، والضغط يعرض رسالة تعريفية ثم شاشة الشراء.
class FeatureGate extends ConsumerWidget {
  /// مفتاح الميزة في featureUnlockedProvider.
  final String featureKey;

  /// اسم الميزة للعرض في الرسالة التعريفية.
  final String featureName;

  /// وصف تسويقي قصير يظهر في الرسالة التعريفية.
  final String description;
  final Widget child;

  const FeatureGate({
    super.key,
    required this.featureKey,
    required this.featureName,
    required this.description,
    required this.child,
  });

  static Future<void> showLockedNotice(
    BuildContext context, {
    required String featureName,
    required String description,
    bool localUnregistered = false,
  }) async {
    Sfx.warning();
    // (توضيح للوضع المحلي) مستخدم الوضع المحلي المستقل (`status == 'none'`)
    // لم يربط حسابه بالسحابة، فتكون الميزة مقفلة حتى **تفعيل** الاشتراك
    // (تسجيل للحصول على التجربة المجانية) أو **اشتراك** مدفوع. نحافظ على
    // مبدأ التقييد نفسه (البوابة لا تُفتح) ونوضّح السبب فقط.
    final isLocal = localUnregistered;
    final buy = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        icon: const Icon(Icons.lock_outline,
            color: Color(0xFF7C3AED), size: 42),
        title: Text(isLocal
            ? (ctx.l10n.isEn ? '«${ctx.l10n.text(featureName)}» requires a subscription' : '«$featureName» تتطلب تفعيل اشتراك')
            : (ctx.l10n.isEn ? '«${ctx.l10n.text(featureName)}» is a Paid Feature' : '«$featureName» ميزة مدفوعة')),
        content: Text(isLocal
            ? '${ctx.l10n.text(description)}\n\n'
                '${ctx.tr('هذه الميزة تتطلب تفعيل الاشتراك: سجّل حسابك لتفعيل التجربة المجانية (30 يوماً)، أو اشترك لفتحها فوراً — بياناتك الحالية تبقى كما هي دون أي مسح.', 'This feature requires a subscription: sign up for your 30-day free trial or subscribe now — your current data stays completely intact.')}'
            : '${ctx.l10n.text(description)}\n\n'
                '${ctx.tr('فعّل اشتراكك لفتحها فوراً — بياناتك الحالية تبقى كما هي دون أي مسح.', 'Activate your subscription to unlock it immediately — your current data stays intact.')}'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(ctx.tr('لاحقاً', 'Later')),
          ),
          FilledButton.icon(
            style: FilledButton.styleFrom(
                backgroundColor: const Color(0xFF7C3AED)),
            onPressed: () => Navigator.pop(ctx, true),
            icon: const Icon(Icons.workspace_premium, size: 18),
            label: Text(ctx.tr('شراء التطبيق', 'Buy App')),
          ),
        ],
      ),
    );
    if (buy == true && context.mounted) {
      await Navigator.of(context).push(MaterialPageRoute(
          builder: (_) => PurchaseScreen(lockedFeature: featureName)));
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final unlocked =
        ref.watch(featureUnlockedProvider(featureKey)).valueOrNull ?? true;
    if (unlocked) return child;
    // مقفلة: تظل ظاهرة (تشويق) بتدرج رمادي + قفل، والضغط يفتح التعريف.
    return Stack(
      children: [
        // امتصاص كل النقرات الداخلية ثم تحويلها لرسالة التعريف.
        AbsorbPointer(
          child: Opacity(
            opacity: 0.45,
            child: ColorFiltered(
              colorFilter: const ColorFilter.matrix(<double>[
                0.2126, 0.7152, 0.0722, 0, 0, //
                0.2126, 0.7152, 0.0722, 0, 0,
                0.2126, 0.7152, 0.0722, 0, 0,
                0, 0, 0, 1, 0,
              ]),
              child: child,
            ),
          ),
        ),
        Positioned.fill(
          child: Material(
            color: Colors.transparent,
            child: InkWell(
              borderRadius: BorderRadius.circular(14),
              onTap: () => showLockedNotice(context,
                  featureName: featureName,
                  description: description,
                  localUnregistered:
                      SubscriptionGuard.lastState.status == 'none'),
              child: Align(
                alignment: Alignment.topLeft,
                child: Container(
                  margin: const EdgeInsets.all(8),
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  decoration: BoxDecoration(
                    color: const Color(0xFF7C3AED),
                    borderRadius: BorderRadius.circular(20),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.lock, size: 12, color: Colors.white),
                      const SizedBox(width: 4),
                      Text(context.tr('مدفوعة', 'Paid'),
                          style: const TextStyle(
                              fontSize: 10,
                              fontWeight: FontWeight.w800,
                              color: Colors.white)),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// (باقة المؤسسات) شارة عدّاد المقاعد: «الأجهزة 3/5» — تظهر للمدير في
/// شاشة إدارة المجموعة وتفاصيل الاشتراك.
class SeatUsageBadge extends ConsumerWidget {
  const SeatUsageBadge({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final usage = ref.watch(seatUsageProvider).valueOrNull;
    if (usage == null) return const SizedBox.shrink();
    final (connected, maxSeats) = usage;
    final full = connected >= maxSeats;
    final color = full ? const Color(0xFFDC2626) : const Color(0xFF0EA5E9);
    return Tooltip(
      message: full
          ? context.tr('استُنفدت مقاعد الباقة (المالك والأعضاء) — رقِّ الاشتراك لإضافة أجهزة', 'Plan seats are full (owner & members) — upgrade to add more devices')
          : context.tr('إجمالي الأجهزة النشطة في المجموعة (المالك والأعضاء) من الحد الأقصى للباقة', 'Active group devices (owner & members) out of plan limit'),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
        decoration: BoxDecoration(
          color: color.withValues(alpha: .10),
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: color.withValues(alpha: .35)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(full ? Icons.event_busy : Icons.devices, size: 13,
                color: color),
            const SizedBox(width: 5),
            Text(
              context.l10n.isEn ? '$connected / $maxSeats devices' : '\u2066$connected\u2069 من \u2066$maxSeats\u2069 أجهزة',
              textDirection: context.l10n.textDirection,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w800,
                color: color,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// بوابة نقرة لميزة مدفوعة: true = مفتوحة فامضِ؛ false = عُرضت رسالة
/// التعريف (مع زر شاشة الشراء) وعلى المستدعي التوقف.
Future<bool> ensureFeatureUnlocked(
  BuildContext context,
  WidgetRef ref, {
  required String featureKey,
  required String featureName,
  required String description,
}) async {
  bool ok = true;
  try {
    ok = await ref.read(featureUnlockedProvider(featureKey).future);
  } catch (_) {}
  if (ok) return true;
  if (context.mounted) {
    await FeatureGate.showLockedNotice(context,
        featureName: featureName,
        description: description,
        localUnregistered: SubscriptionGuard.lastState.status == 'none');
  }
  return false;
}

/// حوار شحن وتفعيل كود التمديد أو الترقية (محجوب لاشتراكات مدى الحياة).
Future<void> showVoucherRedeemDialog(BuildContext context) async {
  final current = SubscriptionGuard.lastState;
  final isLifetime = current.status == 'active' &&
      (current.planType == 'lifetime' ||
          current.expiresAtMs >= DateTime(2090).millisecondsSinceEpoch);
  if (isLifetime) {
    if (context.mounted) {
      showSnack(
        context,
        context.tr('اشتراك هذه المنشأة مفعّل مدى الحياة بالفعل ولا يحتاج إلى شحن كود.', 'This workspace already has an active lifetime license and does not need a code.'),
      );
    }
    return;
  }
  final ctrl = TextEditingController();
  bool submitting = false;

  await showDialog<void>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (context, setState) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: Row(
          children: [
            const Icon(Icons.confirmation_number_outlined, color: const Color(0xFF7C3AED)),
            const SizedBox(width: 8),
            Text(ctx.tr('شحن كود الترخيص', 'Redeem License Code')),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              ctx.tr('أدخل كود الشحن مسبق الدفع لتمديد وتفعيل حسابك فوراً:', 'Enter your prepaid code to extend and activate your account immediately:'),
              style: const TextStyle(fontSize: 12.5, height: 1.5),
            ),
            const SizedBox(height: 14),
            TextField(
              controller: ctrl,
              textCapitalization: TextCapitalization.characters,
              decoration: InputDecoration(
                labelText: ctx.tr('كود الشحن والتفعيل', 'Activation / Voucher Code'),
                hintText: 'VCH-XXXX-XXXX-XXXX',
                prefixIcon: const Icon(Icons.vpn_key_outlined),
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: submitting ? null : () => Navigator.pop(ctx),
            child: Text(ctx.tr('إلغاء', 'Cancel')),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: const Color(0xFF7C3AED),
            ),
            onPressed: submitting
                ? null
                : () async {
                    final code = ctrl.text.trim();
                    if (code.isEmpty) return;
                    setState(() => submitting = true);
                    try {
                      final container = ProviderScope.containerOf(context);
                      final repo = container.read(repoProvider);
                      final wsMode = await repo.workspaceMode();
                      final st = await repo.settings();
                      final email =
                          (st['account.email'] ?? st['email'] ?? '').trim();
                      if (wsMode != 'member' &&
                          (email.isEmpty || !email.contains('@'))) {
                        throw StateError(
                          'يرجى إكمال التسجيل بالبريد الإلكتروني أولاً قبل شحن كود الترخيص.',
                        );
                      }
                      final backendUrl = effectiveBackendUrl(
                          (st['cloudBackendUrl'] ?? '').toString());
                      if (backendUrl.isEmpty) {
                        throw StateError('يرجى تفعيل المزامنة السحابية أولاً');
                      }
                      final wsId = await SubscriptionGuard.workspaceIdFor(repo);
                      if (wsId.isEmpty || wsId == 'default') {
                        throw StateError(
                          'يرجى إكمال التسجيل بالبريد الإلكتروني أولاً لإنشاء مساحة عمل المنشأة.',
                        );
                      }
                      final voucher =
                          await CloudControlService.instance.redeemVoucherKey(
                        repo,
                        backendUrl: backendUrl,
                        workspaceId: wsId,
                        rawVoucherCode: code,
                      );
                      if (context.mounted) {
                        Navigator.pop(ctx);
                        Sfx.success();
                        container.read(refreshProvider.notifier).state++;
                        await showDialog<void>(
                          context: context,
                          builder: (c) => AlertDialog(
                            icon: const Icon(Icons.verified, color: Color(0xFF16A34A), size: 48),
                            title: Text(c.tr('🎉 تم التفعيل بنجاح!', '🎉 Activated Successfully!')),
                            content: Text(
                              c.l10n.isEn
                                  ? 'Account extended successfully (${c.l10n.text(voucher.durationLabel)}).\nAll features are now active.'
                                  : 'تم شحن الحساب بنجاح لمدة ${voucher.durationLabel}.\nكافة المزايا مفعلة الآن.',
                              textAlign: TextAlign.center,
                              style: const TextStyle(height: 1.6),
                            ),
                            actions: [
                              FilledButton(
                                onPressed: () => Navigator.pop(c),
                                child: Text(c.tr('رائع', 'Great')),
                              ),
                            ],
                          ),
                        );
                      }
                    } catch (e) {
                      if (context.mounted) {
                        showSnack(context, '$e', error: true);
                        setState(() => submitting = false);
                      }
                    }
                  },
            child: submitting
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                  )
                : Text(ctx.tr('تفعيل وشحن', 'Redeem & Activate')),
          ),
        ],
      ),
    ),
  );
}

/// شاشة حظر وتجميد الحساب عن بعد (Remote Kill Switch / Freeze Barrier).
class FrozenAccountBarrier extends StatelessWidget {
  const FrozenAccountBarrier({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.white,
      body: Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 28),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Container(
                width: 90,
                height: 90,
                decoration: BoxDecoration(
                  color: const Color(0xFFDC2626).withValues(alpha: .12),
                  shape: BoxShape.circle,
                ),
                child: const Icon(Icons.lock_rounded, size: 50, color: Color(0xFFDC2626)),
              ),
              const SizedBox(height: 22),
              Text(
                context.tr('تم تعليق الحساب مؤقتاً', 'Account Temporarily Suspended'),
                style: const TextStyle(
                  fontSize: 22,
                  fontWeight: FontWeight.w900,
                  color: const Color(0xFFDC2626),
                ),
              ),
              const SizedBox(height: 12),
              Text(
                context.tr('تم إيقاف صلاحيات الوصول لهذا التطبيق عن بُعد بواسطة إدارة النظام.\nيرجى مراجعة الإدارة لتسوية الحساب واستئناف الخدمة.', 'Remote access for this app was paused by administration.\nPlease contact Admin to restore service.'),
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 14, height: 1.6, color: const Color(0xFF4B5563)),
              ),
              const SizedBox(height: 28),
              FilledButton.icon(
                style: FilledButton.styleFrom(
                  backgroundColor: const Color(0xFF16A34A),
                  padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 14),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                ),
                onPressed: () => launchActivationWhatsApp(
                    'السلام عليكم، تم تعليق حساب المنشأة في تطبيق المحاسب (Almohaseb)، نرجو المساعدة.'),
                icon: const Icon(Icons.chat_outlined),
                label: Text(context.tr('تواصل مع الإدارة (واتساب)', 'Contact Admin (WhatsApp)'), style: const TextStyle(fontWeight: FontWeight.w800)),
              ),
              const SizedBox(height: 10),
              OutlinedButton.icon(
                style: OutlinedButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 14),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                ),
                onPressed: () async {
                  final tel = Uri.parse('tel:$kActivationContact');
                  try {
                    await launchUrl(tel);
                  } catch (_) {}
                },
                icon: const Icon(Icons.phone),
                label: Text(context.tr('اتصال مباشر بالإدارة', 'Call Admin Directly')),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// شاشة التحديث الإجباري عن بعد (Force Update Barrier).
class ForceUpdateBarrier extends ConsumerWidget {
  const ForceUpdateBarrier({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final updateInfo = ref.watch(updateCheckProvider).valueOrNull;
    final fallbackInfo = UpdateInfo(
      status: UpdateStatus.required_,
      current: AppSemVer.current,
      downloadUrl: PlatformInfo.isWindows
          ? 'https://github.com/iggdigd218-dev/almohaseb-plus/releases/download/latest/NexoraSetup.exe'
          : 'https://github.com/iggdigd218-dev/almohaseb-plus/releases/download/latest/nexora-arm64.apk',
    );
    final info = updateInfo ?? fallbackInfo;

    return Scaffold(
      backgroundColor: Colors.white,
      body: Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 28),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Container(
                width: 90,
                height: 90,
                decoration: BoxDecoration(
                  color: const Color(0xFF2563EB).withValues(alpha: .12),
                  shape: BoxShape.circle,
                ),
                child: const Icon(
                  Icons.system_update_rounded,
                  size: 50,
                  color: Color(0xFF2563EB),
                ),
              ),
              const SizedBox(height: 22),
              Text(
                context.tr('تحديث إجباري مطلوب', 'Mandatory Update Required'),
                style: const TextStyle(
                  fontSize: 22,
                  fontWeight: FontWeight.w900,
                  color: const Color(0xFF2563EB),
                ),
              ),
              const SizedBox(height: 12),
              Text(
                context.tr('أصبح إصدار التطبيق المثبت قديماً ولم يعد متوافقاً مع المنظومة السحابية.\nيرجى تنزيل الإصدار الأحدث لمتابعة العمل بأمان.', 'Your installed version is outdated and incompatible with the cloud.\nPlease download the latest version to continue safely.'),
                textAlign: TextAlign.center,
                style: const TextStyle(
                  fontSize: 14,
                  height: 1.6,
                  color: const Color(0xFF4B5563),
                ),
              ),
              const SizedBox(height: 28),
              FilledButton.icon(
                style: FilledButton.styleFrom(
                  backgroundColor: const Color(0xFF2563EB),
                  padding:
                      const EdgeInsets.symmetric(horizontal: 28, vertical: 14),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14),
                  ),
                ),
                onPressed: () => startOneClickUpdate(context, ref, info),
                icon: const Icon(Icons.download_rounded),
                label: Text(
                  context.tr('التنزيل والتثبيت داخل التطبيق', 'Download & Install In-App'),
                  style: const TextStyle(fontWeight: FontWeight.w800),
                ),
              ),
              const SizedBox(height: 12),
              OutlinedButton.icon(
                style: OutlinedButton.styleFrom(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 24, vertical: 12),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14),
                  ),
                ),
                onPressed: () => openUpdateLink(info),
                icon: const Icon(Icons.open_in_browser),
                label: Text(
                  context.tr('التنزيل المباشر عبر المتصفح', 'Direct Browser Download'),
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// شاشة وضع الصيانة السحابي المؤقت (Maintenance Mode Barrier).
class MaintenanceModeBarrier extends ConsumerStatefulWidget {
  const MaintenanceModeBarrier({super.key});

  @override
  ConsumerState<MaintenanceModeBarrier> createState() =>
      _MaintenanceModeBarrierState();
}

class _MaintenanceModeBarrierState
    extends ConsumerState<MaintenanceModeBarrier> {
  bool _checking = false;

  Future<void> _recheck() async {
    if (_checking) return;
    setState(() => _checking = true);
    try {
      final repo = ref.read(repoProvider);
      await CloudControlService.instance.checkControlCenter(repo);
    } finally {
      if (mounted) setState(() => _checking = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<String>(
      valueListenable:
          CloudControlService.instance.maintenanceMessageNotifier,
      builder: (ctx, msg, _) {
        final displayMsg = msg.trim().isNotEmpty
            ? msg.trim()
            : ctx.tr('الخوادم السحابية قيد الصيانة المؤقتة لتحديث الخدمات وترقية قواعد البيانات.\nنعتذر عن الإزعاج المؤقت، يرجى المحاولة بعد قليل.', 'Cloud servers are temporarily under maintenance for upgrades.\nWe apologize for the inconvenience; please try again shortly.');

        return Scaffold(
          backgroundColor: Colors.white,
          body: Center(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 28),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Container(
                    width: 90,
                    height: 90,
                    decoration: BoxDecoration(
                      color: const Color(0xFFD97706).withValues(alpha: .12),
                      shape: BoxShape.circle,
                    ),
                    child: const Icon(Icons.construction_rounded,
                        size: 50, color: Color(0xFFD97706)),
                  ),
                  const SizedBox(height: 22),
                  Text(
                    ctx.tr('النظام قيد الصيانة المؤقتة', 'System Under Maintenance'),
                    style: const TextStyle(
                      fontSize: 22,
                      fontWeight: FontWeight.w900,
                      color: const Color(0xFFD97706),
                    ),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    displayMsg,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                        fontSize: 14, height: 1.6, color: Color(0xFF4B5563)),
                  ),
                  const SizedBox(height: 28),
                  FilledButton.icon(
                    style: FilledButton.styleFrom(
                      backgroundColor: const Color(0xFFD97706),
                      padding: const EdgeInsets.symmetric(
                          horizontal: 28, vertical: 14),
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14)),
                    ),
                    onPressed: _checking ? null : _recheck,
                    icon: _checking
                        ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: Colors.white,
                            ),
                          )
                        : const Icon(Icons.refresh_rounded),
                    label: Text(
                      _checking ? ctx.tr('جارِ التحقق...', 'Checking...') : ctx.tr('إعادة الفحص الآن', 'Check Again Now'),
                      style: const TextStyle(fontWeight: FontWeight.w800),
                    ),
                  ),
                  const SizedBox(height: 12),
                  OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 24, vertical: 14),
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14)),
                    ),
                    onPressed: () => launchActivationWhatsApp(
                        'السلام عليكم، أحتاج مساعدة بخصوص وضع صيانة نظام تطبيق المحاسب (Almohaseb).'),
                    icon: const Icon(Icons.chat_outlined),
                    label: Text(context.tr('تواصل مع الدعم الفني', 'Contact Technical Support')),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

/// نافذة التنبيهات السحابية الحية (In-App Cloud Alerts Sheet).
Future<void> showCloudAlertsSheet(BuildContext context, WidgetRef ref) async {
  final alerts = CloudControlService.instance.cloudAlertsNotifier.value;
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
    ),
    builder: (ctx) => SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 20, 16, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                const Icon(Icons.notifications_active_rounded,
                    color: Color(0xFF7C3AED)),
                const SizedBox(width: 8),
                Text(
                  context.tr('التنبيهات والإشعارات السحابية', 'Cloud Alerts & Notifications'),
                  style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800),
                ),
                const Spacer(),
                IconButton(
                  onPressed: () => Navigator.pop(ctx),
                  icon: const Icon(Icons.close),
                ),
              ],
            ),
            const SizedBox(height: 12),
            if (alerts.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 30),
                child: Center(
                  child: Text(context.tr('لا توجد تنبيهات جديدة في الوقت الحالي', 'No new alerts at this time')),
                ),
              )
            else
              ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: MediaQuery.of(ctx).size.height * 0.55,
                ),
                child: ListView.separated(
                  shrinkWrap: true,
                  itemCount: alerts.length,
                  separatorBuilder: (_, __) => const Divider(height: 1),
                  itemBuilder: (c, i) {
                    final a = alerts[i];
                    return ListTile(
                      contentPadding: const EdgeInsets.symmetric(vertical: 6),
                      leading: CircleAvatar(
                        backgroundColor:
                            a.isRead ? Colors.grey.shade200 : const Color(0xFFEDE9FE),
                        child: Icon(
                          Icons.campaign_rounded,
                          color: a.isRead
                              ? Colors.grey
                              : const Color(0xFF7C3AED),
                          size: 20,
                        ),
                      ),
                      title: Text(
                        a.title,
                        style: TextStyle(
                          fontWeight:
                              a.isRead ? FontWeight.w600 : FontWeight.w800,
                          fontSize: 13.5,
                        ),
                      ),
                      subtitle: Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: Text(
                          a.body,
                          style: const TextStyle(fontSize: 12, height: 1.4),
                        ),
                      ),
                    );
                  },
                ),
              ),
          ],
        ),
      ),
    ),
  );
}
