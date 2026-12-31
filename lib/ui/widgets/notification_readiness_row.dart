// صف جاهزية وصول الإشعارات في الخلفية (مختصر وذكي).
// - عند تفعيل الإعدادات الثلاثة: سطر أخضر واحد هادئ «جاهزية الإشعارات في الخلفية: مفعّلة».
// - عند نقص أي إعداد: سطر تحذير هادئ يبيّن العدد الناقص فقط.
// - عند الضغط: يفتح نافذة سفلية نظيفة تعرض العناصر الثلاثة وزر التحديث وملاحظة البطارية.
library;

import 'package:flutter/material.dart';

import '../../core/theme.dart';
import '../../core/l10n.dart';

/// حالة أذونات جاهزية الإشعارات في الخلفية.
class NotificationReadinessItem {
  final String title;
  final bool granted;
  final String actionLabel;
  final Future<void> Function() onAction;

  const NotificationReadinessItem({
    required this.title,
    required this.granted,
    required this.actionLabel,
    required this.onAction,
  });
}

class NotificationReadinessRow extends StatelessWidget {
  final bool notificationsGranted;
  final bool batteryExempt;
  final bool exactAlarmOk;
  final bool checking;
  final Future<void> Function() onRefresh;
  final Future<void> Function() onRequestNotifications;
  final Future<void> Function() onRequestBatteryExempt;
  final Future<void> Function() onOpenExactAlarm;

  const NotificationReadinessRow({
    super.key,
    required this.notificationsGranted,
    required this.batteryExempt,
    required this.exactAlarmOk,
    required this.checking,
    required this.onRefresh,
    required this.onRequestNotifications,
    required this.onRequestBatteryExempt,
    required this.onOpenExactAlarm,
  });

  int get missingCount =>
      (notificationsGranted ? 0 : 1) +
      (batteryExempt ? 0 : 1) +
      (exactAlarmOk ? 0 : 1);

  bool get allGranted => missingCount == 0;

  static String missingSummaryText(int missing, {bool isEn = false}) {
    if (isEn) {
      if (missing <= 0) return 'Background Notification Readiness: Enabled';
      if (missing == 1) return 'Notification Readiness: 1 setting missing';
      if (missing == 2) return 'Notification Readiness: 2 settings missing';
      return 'Notification Readiness: $missing settings missing';
    }
    if (missing <= 0) return 'جاهزية الإشعارات في الخلفية: مفعّلة';
    if (missing == 1) return 'جاهزية الإشعارات: ينقصها إعداد واحد';
    if (missing == 2) return 'جاهزية الإشعارات: ينقصها إعدادان';
    return 'جاهزية الإشعارات: ينقصها $missing إعدادات';
  }

  Future<void> showDetailsSheet(BuildContext context) {
    final items = <NotificationReadinessItem>[
      NotificationReadinessItem(
        title: context.tr('إذن إشعارات النظام', 'System Notification Permission'),
        granted: notificationsGranted,
        actionLabel: context.tr('تفعيل', 'Enable'),
        onAction: onRequestNotifications,
      ),
      NotificationReadinessItem(
        title: context.tr('استثناء تحسينات البطارية', 'Battery Optimization Exemption'),
        granted: batteryExempt,
        actionLabel: context.tr('استثناء', 'Exempt'),
        onAction: onRequestBatteryExempt,
      ),
      NotificationReadinessItem(
        title: context.tr('المنبّهات الدقيقة', 'Exact Alarms'),
        granted: exactAlarmOk,
        actionLabel: context.tr('ضبط', 'Configure'),
        onAction: onOpenExactAlarm,
      ),
    ];
    return showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      backgroundColor: Theme.of(context).brightness == Brightness.dark
          ? AppColors.dSurface
          : Colors.white,
      builder: (ctx) {
        const okColor = Color(0xFF059669);
        const warnColor = Color(0xFFD97706);
        final missing = missingCount;
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 18),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Icon(
                      missing == 0
                          ? Icons.verified_user_outlined
                          : Icons.notifications_paused_outlined,
                      size: 20,
                      color: missing == 0 ? okColor : warnColor,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        ctx.tr('جاهزية الإشعارات في الخلفية', 'Background Notification Readiness'),
                        style: const TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ),
                    IconButton(
                      tooltip: ctx.tr('تحديث الحالة', 'Refresh Status'),
                      onPressed: checking
                          ? null
                          : () async {
                              await onRefresh();
                              if (ctx.mounted) Navigator.pop(ctx);
                            },
                      icon: checking
                          ? const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.refresh_rounded, size: 19),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                const Divider(height: 1),
                for (var i = 0; i < items.length; i++) ...[
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: Row(
                      children: [
                        Icon(
                          items[i].granted
                              ? Icons.check_circle_rounded
                              : Icons.warning_amber_rounded,
                          size: 18,
                          color: items[i].granted ? okColor : warnColor,
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            items[i].title,
                            style: const TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        if (items[i].granted)
                          Text(
                            ctx.tr('مفعّل', 'Enabled'),
                            style: const TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w700,
                              color: okColor,
                            ),
                          )
                        else
                          TextButton(
                            onPressed: () async {
                              await items[i].onAction();
                              if (ctx.mounted) Navigator.pop(ctx);
                            },
                            style: TextButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              padding: const EdgeInsets.symmetric(horizontal: 10),
                            ),
                            child: Text(
                              items[i].actionLabel,
                              style: const TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                  if (i < items.length - 1) const Divider(height: 1),
                ],
                if (missing > 0) ...[
                  const SizedBox(height: 10),
                  Text(
                    ctx.tr(
                      'في أجهزة توفير الطاقة الصارمة، يضمن استثناء البطارية والسماح بالتشغيل التلقائي وصول الإشعارات حتى عند إغلاق التطبيق.',
                      'On strict power-saving devices, battery exemption and autostart ensure notifications arrive even when the app is closed.',
                    ),
                    style: TextStyle(
                      fontSize: 11.5,
                      height: 1.45,
                      color: AppColors.text2Of(ctx),
                    ),
                  ),
                ],
              ],
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ok = allGranted;
    const okColor = Color(0xFF059669);
    const warnColor = Color(0xFFD97706);
    final accent = ok ? okColor : warnColor;
    final bg = ok
        ? (isDark ? const Color(0xFF052E22) : const Color(0xFFECFDF5))
        : (isDark ? const Color(0xFF451A03) : const Color(0xFFFFFBEB));
    final border = ok
        ? (isDark ? const Color(0xFF047857) : const Color(0xFFA7F3D0))
        : (isDark ? const Color(0xFFB45309) : const Color(0xFFFDE68A));

    return Material(
      color: bg,
      borderRadius: BorderRadius.circular(10),
      child: InkWell(
        key: const ValueKey('notification_readiness_compact_row'),
        borderRadius: BorderRadius.circular(10),
        onTap: () => showDetailsSheet(context),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: border),
          ),
          child: Row(
            children: [
              if (checking)
                SizedBox(
                  width: 17,
                  height: 17,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: accent,
                  ),
                )
              else
                Icon(
                  ok ? Icons.check_circle_rounded : Icons.warning_amber_rounded,
                  size: 18,
                  color: accent,
                ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  missingSummaryText(missingCount, isEn: context.l10n.isEn),
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                    color: accent,
                  ),
                ),
              ),
              Icon(
                Directionality.of(context) == TextDirection.ltr
                    ? Icons.chevron_right_rounded
                    : Icons.chevron_left_rounded,
                size: 18,
                color: accent,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
