import 'package:flutter/material.dart';

import '../core/accounting.dart';
import '../core/app_error_mapper.dart';
import '../core/format.dart';
import '../core/l10n.dart';
import '../core/sfx.dart';
import '../core/theme.dart';
import '../core/words.dart';

/// أيقونة مربع السهم الملونة الموحدة للمبالغ:
/// - مربع أحمر بسهم أبيض للأسفل عند مديونية العميل («عليه»).
/// - مربع أخضر بسهم أبيض للأعلى عند دائنية العميل («له»).
class NatureArrowSquare extends StatelessWidget {
  final bool isDebit;
  final double size;
  const NatureArrowSquare({
    super.key,
    required this.isDebit,
    this.size = 24,
  });

  @override
  Widget build(BuildContext context) {
    final bg = isDebit ? const Color(0xFFEF4444) : const Color(0xFF10B981);
    final icon = isDebit
        ? Icons.keyboard_arrow_down_rounded
        : Icons.keyboard_arrow_up_rounded;
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(size * 0.28),
      ),
      alignment: Alignment.center,
      child: Icon(
        icon,
        size: size * 0.78,
        color: Colors.white,
      ),
    );
  }
}

/// شارة ملوّنة صغيرة.
class Pill extends StatelessWidget {
  final String text;
  final Color color;
  final IconData? icon;
  const Pill(this.text, {super.key, this.color = AppColors.teal, this.icon});

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (icon != null) ...[
              Icon(icon, size: 13, color: color),
              const SizedBox(width: 4),
            ],
            Text(
              context.tr(text),
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w700,
                color: color,
              ),
            ),
          ],
        ),
      );
}

/// عرض مبلغ الرصيد باللون الأسود (أو الأبيض في الوضع الليلي) مع طبيعته:
/// «عليه» باللون الأحمر، و«له» باللون الأخضر.
class BalanceText extends StatelessWidget {
  final double value;
  final CurrencyDef currency;
  final bool hidden;
  final double size;
  final bool showNature;

  const BalanceText({
    super.key,
    required this.value,
    required this.currency,
    this.hidden = false,
    this.size = 16,
    this.showNature = true,
  });

  @override
  Widget build(BuildContext context) {
    final zero = Fmt.isZeroMoney(value);
    final amountColor =
        zero ? Theme.of(context).hintColor : AppColors.textOf(context);
    final natureColor = zero
        ? Theme.of(context).hintColor
        : (value > 0 ? const Color(0xFFEF4444) : const Color(0xFF10B981));
    final nature = zero ? context.tr('متساوٍ', 'Even') : (value > 0 ? 'عليه' : 'له');

    if (hidden) {
      return Text(
        '••••••',
        style: TextStyle(
          fontSize: size,
          fontWeight: FontWeight.w800,
          color: amountColor,
        ),
      );
    }
    return Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.baseline,
      textBaseline: TextBaseline.alphabetic,
      children: [
        Text(
          Fmt.money(value.abs(), currency.decimal),
          style: TextStyle(
            fontSize: size,
            fontWeight: FontWeight.w800,
            color: amountColor,
          ),
        ),
        const SizedBox(width: 4),
        Text(
          currency.symbol,
          style: TextStyle(
            fontSize: size * 0.68,
            fontWeight: FontWeight.w600,
            color: amountColor,
          ),
        ),
        if (showNature && !zero) ...[
          const SizedBox(width: 6),
          Pill(nature, color: natureColor),
        ],
      ],
    );
  }
}

/// بطاقة إحصائية في لوحة التحكم — مطابقة لتصميم شاشة المعاينة (شريط علوي ملون + أيقونة بخلفية باستيل ناعمة).
class StatCard extends StatelessWidget {
  final String title;
  final String value;
  final String? sub;
  final IconData icon;
  final Color color;
  final VoidCallback? onTap;

  const StatCard({
    super.key,
    required this.title,
    required this.value,
    this.sub,
    required this.icon,
    this.color = AppColors.teal,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Card(
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: AppColors.borderOf(context), width: 1),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: onTap,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              height: 4,
              color: color,
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              context.tr(title),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w700,
                                color: AppColors.text2Of(context),
                              ),
                            ),
                            const SizedBox(height: 6),
                            FittedBox(
                              fit: BoxFit.scaleDown,
                              alignment: AlignmentDirectional.centerStart,
                              child: Text(
                                value,
                                style: TextStyle(
                                  fontSize: 22,
                                  fontWeight: FontWeight.w900,
                                  color: isDark
                                      ? Colors.white
                                      : AppColors.textOf(context),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      Container(
                        width: 40,
                        height: 40,
                        decoration: BoxDecoration(
                          color: color.withValues(alpha: isDark ? 0.18 : 0.10),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        alignment: Alignment.center,
                        child: Icon(icon, size: 20, color: color),
                      ),
                    ],
                  ),
                  if (sub != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      context.tr(sub!),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: AppColors.text3Of(context),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// حالة فارغة.
class EmptyState extends StatelessWidget {
  final IconData icon;
  final String title;
  final String? message;
  final Widget? action;

  const EmptyState({
    super.key,
    required this.icon,
    required this.title,
    this.message,
    this.action,
  });

  @override
  Widget build(BuildContext context) => Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, size: 54, color: Theme.of(context).disabledColor),
              const SizedBox(height: 14),
              Text(
                context.tr(title),
                textAlign: TextAlign.center,
                style: const TextStyle(
                    fontSize: 15.5, fontWeight: FontWeight.w700),
              ),
              if (message != null) ...[
                const SizedBox(height: 6),
                Text(
                  context.tr(message!),
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 13,
                    color: Theme.of(context).hintColor,
                  ),
                ),
              ],
              if (action != null) ...[const SizedBox(height: 18), action!],
            ],
          ),
        ),
      );
}

/// Two responsive columns with intrinsic height: long Arabic labels and large
/// text never have to fit into a fixed aspect-ratio cell.
class StatCardGrid extends StatelessWidget {
  final List<Widget> children;
  const StatCardGrid({super.key, required this.children});
  @override
  Widget build(BuildContext context) =>
      LayoutBuilder(builder: (context, constraints) {
        final columns = constraints.maxWidth < 280 ? 1 : 2;
        final width = (constraints.maxWidth - (columns - 1) * 10) / columns;
        return Wrap(spacing: 10, runSpacing: 10, children: [
          for (final child in children) SizedBox(width: width, child: child),
        ]);
      });
}

/// عنوان قسم مع إجراء اختياري.
class SectionTitle extends StatelessWidget {
  final String title;
  final String? actionLabel;
  final VoidCallback? onAction;

  const SectionTitle(this.title, {super.key, this.actionLabel, this.onAction});

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(4, 6, 4, 10),
        child: Row(
          children: [
            Expanded(
              child: Text(
                context.tr(title),
                style:
                    const TextStyle(fontSize: 15, fontWeight: FontWeight.w800),
              ),
            ),
            if (actionLabel != null)
              TextButton(
                onPressed: onAction,
                style: TextButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  minimumSize: Size.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                child: Text(
                  context.tr(actionLabel!),
                  style: const TextStyle(fontSize: 12.5),
                ),
              ),
          ],
        ),
      );
}

/// حوار إدخال نصي بسيط (إعادة تسمية، إلخ).
Future<String?> promptDialog(
  BuildContext context, {
  required String title,
  String initial = '',
  String label = '',
  String? confirmText,
  String? cancelText,
}) {
  final ctrl = TextEditingController(text: initial);
  return showDialog<String>(
    context: context,
    builder: (c) => AlertDialog(
      title: Text(c.tr(title)),
      content: TextField(
        controller: ctrl,
        autofocus: true,
        decoration: InputDecoration(
          labelText: label.isEmpty ? c.tr(title) : c.tr(label),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(c),
          child: Text(cancelText != null ? c.tr(cancelText) : c.tr('إلغاء', 'Cancel')),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(c, ctrl.text),
          child: Text(confirmText != null ? c.tr(confirmText) : c.tr('موافق', 'OK')),
        ),
      ],
    ),
  );
}

Future<bool> confirmDialog(
  BuildContext context, {
  required String title,
  required String message,
  String? confirmText,
  bool danger = false,
}) async {
  // لمسة اهتزاز عند فتح الحوار (نقرة خفيفة).
  Sfx.click();
  final r = await showDialog<bool>(
    context: context,
    builder: (c) => AlertDialog(
      title: Text(c.tr(title)),
      content: Text(c.tr(message), style: const TextStyle(height: 1.6)),
      actions: [
        TextButton(
          onPressed: () {
            Sfx.click();
            Navigator.pop(c, false);
          },
          child: Text(c.tr('إلغاء', 'Cancel')),
        ),
        FilledButton(
          onPressed: () {
            if (danger) {
              Sfx.dangerConfirm();
            } else {
              Sfx.pop();
            }
            Navigator.pop(c, true);
          },
          style: danger
              ? FilledButton.styleFrom(backgroundColor: AppColors.red)
              : null,
          child: Text(confirmText != null ? c.tr(confirmText) : c.tr('تأكيد', 'Confirm')),
        ),
      ],
    ),
  );
  return r ?? false;
}

void showSnack(
  BuildContext context,
  String message, {
  bool error = false,
  bool silent = false,
  String? actionLabel,
  VoidCallback? onAction,
  Duration? duration,
}) {
  if (!context.mounted) return;
  // رسائل الخطأ لم تعد شريطاً أحمر صغيراً أسفل الشاشة يختفي خلف النوافذ:
  // تظهر الآن نافذة منبثقة بارزة وسط الشاشة توضح للمستخدم سبب الخطأ.
  if (error) {
    if (!silent) Sfx.error();
    showProminentError(context, message);
    return;
  }
  final isEn = context.l10n.isEn;
  final lowerMsg = message.toLowerCase();
  // ردود فعل صوتية/اهتزازية تلقائية لجميع الرسائل ما لم يُطلب الصمت صراحة.
  if (!silent) {
    if (message.contains('حذف') ||
        message.contains('أرشفة') ||
        message.contains('طرد') ||
        lowerMsg.contains('deleted') ||
        lowerMsg.contains('archived') ||
        lowerMsg.contains('expelled') ||
        lowerMsg.contains('removed')) {
      // إجراءات تدميرية: اهتزاز ثقيل تحذيري.
      Sfx.delete();
    } else if (message.contains('⚠️') ||
        message.contains('تحذير') ||
        lowerMsg.contains('warning')) {
      Sfx.warning();
    } else if (message.contains('✅') ||
        message.contains('نجح') ||
        message.contains('حُفظ') ||
        message.contains('أُضيف') ||
        message.contains('تمت ') ||
        message.contains('اكتمل') ||
        message.startsWith('تم ') ||
        lowerMsg.contains('saved') ||
        lowerMsg.contains('added') ||
        lowerMsg.contains('success') ||
        lowerMsg.contains('completed')) {
      // رسائل النجاح — نغمة خفيفة. المواضع التي تُصدِر أصواتًا مخصّصة (كحفظ
      // العمليات في tx_form) تُمرّر silent: true لتجنب التكرار.
      Sfx.pop();
    } else {
      Sfx.click();
    }
  }
  final messenger = ScaffoldMessenger.maybeOf(context);
  if (messenger == null) return;
  final displayMessage =
      error ? friendlyErrorText(message, isEn: isEn) : context.tr(message);
  final hasAction =
      actionLabel != null && actionLabel.isNotEmpty && onAction != null;
  final effectiveDuration = duration ??
      Duration(milliseconds: hasAction ? 4500 : (error ? 2800 : 1400));
  messenger
    ..clearSnackBars()
    ..showSnackBar(
      SnackBar(
        behavior: SnackBarBehavior.floating,
        margin: const EdgeInsets.fromLTRB(16, 0, 16, 94),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        dismissDirection: DismissDirection.horizontal,
        content: Text(
          displayMessage,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(
            fontSize: 12.5,
            fontWeight: FontWeight.w700,
            color: Colors.white,
          ),
        ),
        action: hasAction
            ? SnackBarAction(
                label: context.tr(actionLabel),
                textColor: const Color(0xFFFCD34D),
                onPressed: onAction,
              )
            : null,
        backgroundColor: error ? AppColors.danger : null,
        duration: effectiveDuration,
      ),
    );
}

/// يعرض رسالة حذف ناعم مع زر «تراجع» آمن يستعيد السجل ذرياً عبر سلة المهملات.
void showUndoDeleteSnack(
  BuildContext context, {
  required String message,
  required Future<void> Function() onUndo,
  Duration duration = const Duration(milliseconds: 4500),
}) {
  if (!context.mounted) return;
  final messenger = ScaffoldMessenger.maybeOf(context);
  final isEn = context.l10n.isEn;
  final restoredText = isEn ? 'Restored successfully' : 'تم الاسترجاع بنجاح';
  showSnack(
    context,
    message,
    actionLabel: isEn ? 'Undo' : 'تراجع',
    duration: duration,
    onAction: () async {
      try {
        await onUndo();
        if (messenger == null) return;
        messenger
          ..clearSnackBars()
          ..showSnackBar(
            SnackBar(
              behavior: SnackBarBehavior.floating,
              margin: const EdgeInsets.fromLTRB(16, 0, 16, 94),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
              ),
              content: Text(
                restoredText,
                style: const TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w700,
                  color: Colors.white,
                ),
              ),
              duration: const Duration(milliseconds: 1800),
            ),
          );
      } catch (e) {
        if (messenger == null) return;
        messenger
          ..clearSnackBars()
          ..showSnackBar(
            SnackBar(
              behavior: SnackBarBehavior.floating,
              margin: const EdgeInsets.fromLTRB(16, 0, 16, 94),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
              ),
              backgroundColor: AppColors.danger,
              content: Text(
                friendlyErrorText(e, isEn: isEn),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w700,
                  color: Colors.white,
                ),
              ),
              duration: const Duration(milliseconds: 2800),
            ),
          );
      }
    },
  );
}

/// يترجم نصوص الأخطاء التقنية إلى شرح عربي مفهوم للمستخدم بدون أي أكواد خام أو StackTrace.
String friendlyErrorText(dynamic raw, {bool isEn = false}) {
  final str = (raw ?? '').toString().trim();
  if (str.isEmpty) {
    return isEn
        ? 'Could not complete the operation right now. Please try again.'
        : AppErrorMapper.genericErrorMessage;
  }
  final low = str.toLowerCase();

  if (low.contains('awaiting-offline-peers')) {
    return isEn
        ? 'Some group devices are currently offline — changes will reach them automatically once online.'
        : 'بعض أجهزة المجموعة غير متصلة الآن — ستصلها التغييرات تلقائياً فور اتصالها.';
  }
  if (low.contains('workspace-mismatch')) {
    return isEn
        ? 'This device belongs to a different workspace — cannot sync across different groups.'
        : 'هذا الجهاز يتبع مجموعة مختلفة — لا يمكن المزامنة بين مجموعتين مختلفتين.';
  }
  if (low.contains('expelled')) {
    return isEn
        ? 'This device has been removed from the group by the admin.'
        : 'تم إخراج هذا الجهاز من المجموعة من قِبل المدير.';
  }
  final isCloudToken = low.contains('id_token') ||
      low.contains('idtoken') ||
      low.contains('cloud') ||
      low.contains('firebase') ||
      low.contains('rtdb') ||
      str.contains('السحابة') ||
      str.contains('هوية');
  if (!isCloudToken &&
      low.contains('token') &&
      (low.contains('expired') || low.contains('invalid'))) {
    return isEn
        ? 'Pairing token is invalid or expired. Ask the admin to generate a new code and retry.'
        : 'رمز الاقتران غير صالح أو انتهت مدته. اطلب من المدير توليد رمز جديد وأعد المحاولة.';
  }
  return AppErrorMapper.toUserFriendlyMessage(raw, null, isEn);
}

/// نافذة خطأ بارزة وسط الشاشة (بدل الشريط الأحمر الصغير أسفل الشاشة
/// الذي كان يختفي خلف النوافذ): أيقونة تحذير كبيرة + سبب الخطأ موضحاً
/// بلغة مفهومة + زر إغلاق واضح.
void showProminentError(
  BuildContext context,
  String message, {
  String? title,
}) {
  final isEn = context.l10n.isEn;
  final resolvedTitle = title != null
      ? context.tr(title)
      : context.tr('حدث خطأ', 'An Error Occurred');
  final friendly = friendlyErrorText(message, isEn: isEn);
  showDialog<void>(
    context: context,
    barrierDismissible: true,
    useRootNavigator: true, // فوق كل النوافذ المفتوحة.
    builder: (ctx) {
      final danger = AppColors.dangerOf(ctx);
      final isDark = Theme.of(ctx).brightness == Brightness.dark;
      return Dialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
        insetPadding: const EdgeInsets.symmetric(horizontal: 28),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(22, 26, 22, 18),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 68,
                height: 68,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: danger.withValues(alpha: .12),
                  border: Border.all(color: danger.withValues(alpha: .75), width: 4),
                ),
                alignment: Alignment.center,
                child: Icon(Icons.priority_high_rounded, size: 34, color: danger),
              ),
              const SizedBox(height: 16),
              Text(
                resolvedTitle,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontWeight: FontWeight.w800,
                  fontSize: 17,
                  color: danger,
                ),
              ),
              const SizedBox(height: 10),
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 260),
                child: SingleChildScrollView(
                  child: Text(
                    friendly,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 13.5,
                      height: 1.7,
                      color: AppColors.textOf(ctx),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 18),
              SizedBox(
                width: double.infinity,
                child: FilledButton(
                  style: FilledButton.styleFrom(
                    backgroundColor: isDark ? AppColors.dDanger : AppColors.danger,
                    foregroundColor: isDark ? AppColors.dBg : Colors.white,
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(14),
                    ),
                  ),
                  onPressed: () => Navigator.of(ctx).pop(),
                  child: Text(
                    ctx.tr('حسناً، فهمت', 'OK, Got It'),
                    style: const TextStyle(fontWeight: FontWeight.w700),
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    },
  );
}

/// عرض المبلغ بالحروف العربية تحت حقول إدخال المبالغ.
///
/// يتتبّع حقل النص ويعرض تفقيطًا مباشرًا للقيمة (مثال: 450000 ← «أربعمائة
/// وخمسون ألف»). يختفي تلقائيًا عندما يكون الحقل فارغًا أو القيمة صفرًا.
/// لا يحفظ أي بيانات ولا يؤثر على المنطق — عرض مساعد فقط.
class AmountWords extends StatefulWidget {
  final TextEditingController controller;

  /// عدد الكسور العشرية المتوقعة (0 للريال اليمني مثلًا).
  final int decimals;
  const AmountWords({super.key, required this.controller, this.decimals = 0});

  @override
  State<AmountWords> createState() => _AmountWordsState();
}

class _AmountWordsState extends State<AmountWords> {
  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onChange);
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onChange);
    super.dispose();
  }

  void _onChange() => setState(() {});

  @override
  Widget build(BuildContext context) {
    final v = Fmt.parseAmount(widget.controller.text);
    if (v == null || v == 0) return const SizedBox.shrink();
    final dark = Theme.of(context).brightness == Brightness.dark;
    return Padding(
      padding: const EdgeInsetsDirectional.only(start: 12, top: 6, end: 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.spellcheck_rounded,
              size: 15, color: AppColors.primaryOf(context)),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              context.l10n.isEn ? numberToWordsEn(v) : numberToWords(v),
              style: TextStyle(
                fontSize: 12.5,
                height: 1.5,
                fontWeight: FontWeight.w700,
                color: dark ? AppColors.dText2 : AppColors.primary,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// لوحة إدخال رقمية سريعة (حوار سفلي): حقل رقمي بفواصل آلاف حية + أزرار
/// «+00» و«+000» لتسريع إدخال المبالغ والكميات الكبيرة بلا نقرات متكررة.
Future<double?> showQuickAmountPad(
  BuildContext context, {
  required String title,
  double? initial,
  String? hint,
}) {
  final ctl = TextEditingController(
    text: initial == null || initial == 0
        ? ''
        : (initial == initial.roundToDouble()
            ? Fmt.money(initial)
            : '$initial'),
  );
  return showModalBottomSheet<double>(
    context: context,
    isScrollControlled: true,
    builder: (ctx) {
      void appendZeros(String zeros) {
        final raw = ThousandsFormatter.strip(ctl.text);
        if (raw.isEmpty || raw == '0') return;
        final v = double.tryParse(raw);
        if (v == null) return;
        final next = '$raw$zeros';
        ctl.value = const ThousandsFormatter().formatEditUpdate(
          ctl.value,
          TextEditingValue(text: next),
        );
        Sfx.click();
      }

      void submit() {
        final v = Fmt.parseAmount(ThousandsFormatter.strip(ctl.text));
        Navigator.pop(ctx, v);
      }

      return Padding(
        padding: EdgeInsets.only(
          bottom: MediaQuery.of(ctx).viewInsets.bottom,
          left: 16,
          right: 16,
          top: 16,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(ctx.tr(title),
                style:
                    const TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
            const SizedBox(height: 10),
            TextField(
              controller: ctl,
              autofocus: true,
              keyboardType:
                  const TextInputType.numberWithOptions(decimal: true),
              inputFormatters: const [ThousandsFormatter()],
              textAlign: TextAlign.center,
              style:
                  const TextStyle(fontSize: 22, fontWeight: FontWeight.w800),
              decoration: InputDecoration(hintText: hint == null ? null : ctx.tr(hint), isDense: true),
              onSubmitted: (_) => submit(),
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    onPressed: () => appendZeros('00'),
                    child: const Text('+00',
                        style: TextStyle(fontWeight: FontWeight.w800)),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: OutlinedButton(
                    onPressed: () => appendZeros('000'),
                    child: const Text('+000',
                        style: TextStyle(fontWeight: FontWeight.w800)),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  flex: 2,
                  child: FilledButton.icon(
                    onPressed: submit,
                    icon: const Icon(Icons.check),
                    label: Text(ctx.tr('تم', 'Done')),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 16),
          ],
        ),
      );
    },
  );
}
