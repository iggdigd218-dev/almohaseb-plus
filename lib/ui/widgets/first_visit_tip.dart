import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/diagnostic_logger.dart';
import '../../core/theme.dart';
import '../../core/l10n.dart';

/// إدارة حالة تلميحات الزيارة الأولى محلياً في [SharedPreferences].
///
/// غير حاصرة للتفاعل (`non-blocking`) ولا تعود بعد إغلاقها أو «تخطي الكل»،
/// مع إمكانية إعادة تفعيلها عبر «إعادة الجولة التعريفية».
class FirstVisitTips {
  static const String _kSkipAllKey = 'first_visit_tips.skip_all';
  static const String _kSeenPrefix = 'first_visit_tips.seen.';
  static const String _kQuickStartDismissedKey = 'quick_start.dismissed';

  /// قائمة مفاتيح الشاشات المعتمدة لتسهيل إعادة التفعيل.
  static const List<String> knownTipIds = <String>[
    'accounts',
    'inventory',
    'transactions',
    'vouchers',
    'debit_credit_hint',
  ];

  /// إشعار لحظي للواجهات المفتوحة عند ضغط «إعادة الجولة التعريفية».
  static final ValueNotifier<int> revision = ValueNotifier<int>(0);

  const FirstVisitTips._();

  static Future<bool> shouldShow(String tipId) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getBool(_kSkipAllKey) == true) return false;
      return prefs.getBool('$_kSeenPrefix$tipId') != true;
    } catch (e, st) {
      DiagnosticLogger.instance.recordError(
        'tips.should_show',
        e,
        stackTrace: st,
      );
      return false;
    }
  }

  static Future<void> markSeen(String tipId) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('$_kSeenPrefix$tipId', true);
    } catch (e, st) {
      DiagnosticLogger.instance.recordError(
        'tips.mark_seen',
        e,
        stackTrace: st,
      );
    }
    revision.value++;
  }

  static Future<void> skipAll() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_kSkipAllKey, true);
    } catch (e, st) {
      DiagnosticLogger.instance.recordError(
        'tips.skip_all',
        e,
        stackTrace: st,
      );
    }
    revision.value++;
  }

  /// يعيد تفعيل كافة التلميحات وبطاقة «بدايتك السريعة».
  static Future<void> resetAll() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_kSkipAllKey);
      await prefs.remove(_kQuickStartDismissedKey);
      for (final id in knownTipIds) {
        await prefs.remove('$_kSeenPrefix$id');
      }
      final keys = prefs.getKeys().where((k) => k.startsWith(_kSeenPrefix)).toList();
      for (final k in keys) {
        await prefs.remove(k);
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError(
        'tips.reset_all',
        e,
        stackTrace: st,
      );
    }
    revision.value++;
  }

  static Future<bool> isQuickStartDismissed() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getBool(_kQuickStartDismissedKey) == true;
    } catch (e, st) {
      DiagnosticLogger.instance.recordError(
        'tips.quick_start_read',
        e,
        stackTrace: st,
      );
      return false;
    }
  }

  static Future<void> dismissQuickStart() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_kQuickStartDismissedKey, true);
    } catch (e, st) {
      DiagnosticLogger.instance.recordError(
        'tips.quick_start_dismiss',
        e,
        stackTrace: st,
      );
    }
    revision.value++;
  }
}

/// بنر تلميح سياقي خفيف غير حاصر يظهر في الزيارة الأولى فقط للشاشات الرئيسية.
class FirstVisitTip extends StatefulWidget {
  final String tipId;
  final String message;
  final IconData icon;
  final EdgeInsetsGeometry margin;

  const FirstVisitTip({
    super.key,
    required this.tipId,
    required this.message,
    this.icon = Icons.lightbulb_outline_rounded,
    this.margin = const EdgeInsets.fromLTRB(12, 6, 12, 4),
  });

  @override
  State<FirstVisitTip> createState() => _FirstVisitTipState();
}

class _FirstVisitTipState extends State<FirstVisitTip> {
  bool _visible = false;

  @override
  void initState() {
    super.initState();
    FirstVisitTips.revision.addListener(_reload);
    _reload();
  }

  @override
  void dispose() {
    FirstVisitTips.revision.removeListener(_reload);
    super.dispose();
  }

  Future<void> _reload() async {
    final show = await FirstVisitTips.shouldShow(widget.tipId);
    if (!mounted) return;
    if (_visible != show) {
      setState(() => _visible = show);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!_visible) return const SizedBox.shrink();
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final primary = AppColors.primaryOf(context);
    final bg = isDark ? AppColors.dSurface : const Color(0xFFF8FAFC);
    final border = isDark ? AppColors.borderOf(context) : const Color(0xFFE2E8F0);

    return Container(
      margin: widget.margin,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: border),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Icon(widget.icon, size: 18, color: primary),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              widget.message,
              style: TextStyle(
                fontSize: 12.5,
                height: 1.35,
                color: isDark ? Colors.white : const Color(0xFF0F172A),
              ),
            ),
          ),
          TextButton(
            style: TextButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              minimumSize: Size.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            onPressed: () {
              setState(() => _visible = false);
              FirstVisitTips.markSeen(widget.tipId);
            },
            child: Text(context.tr('فهمت', 'Got it'), style: const TextStyle(fontSize: 12)),
          ),
          TextButton(
            style: TextButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
              minimumSize: Size.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              foregroundColor: AppColors.text3Of(context),
            ),
            onPressed: () {
              setState(() => _visible = false);
              FirstVisitTips.skipAll();
            },
            child: Text(context.tr('تخطي الكل', 'Skip All'), style: const TextStyle(fontSize: 11.5)),
          ),
        ],
      ),
    );
  }
}

/// تلميح هادئ مدمج يوضح معنى «عليه» و«له» عند أول استخدام للحسابات أو العمليات.
class DebitCreditFirstUseNote extends StatefulWidget {
  final EdgeInsetsGeometry margin;

  const DebitCreditFirstUseNote({
    super.key,
    this.margin = const EdgeInsets.fromLTRB(12, 2, 12, 4),
  });

  @override
  State<DebitCreditFirstUseNote> createState() =>
      _DebitCreditFirstUseNoteState();
}

class _DebitCreditFirstUseNoteState extends State<DebitCreditFirstUseNote> {
  bool _visible = false;

  @override
  void initState() {
    super.initState();
    FirstVisitTips.revision.addListener(_reload);
    _reload();
  }

  @override
  void dispose() {
    FirstVisitTips.revision.removeListener(_reload);
    super.dispose();
  }

  Future<void> _reload() async {
    final show = await FirstVisitTips.shouldShow('debit_credit_hint');
    if (!mounted) return;
    if (_visible != show) {
      setState(() => _visible = show);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!_visible) return const SizedBox.shrink();
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Container(
      margin: widget.margin,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: BoxDecoration(
        color: isDark ? AppColors.dSurface : Colors.white,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: isDark ? AppColors.borderOf(context) : const Color(0xFFE2E8F0),
        ),
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(
              context.tr('«عليه» = مستحق لنا   •   «له» = مستحق له', 'Debit = Receivable   •   Credit = Payable'),
              style: TextStyle(
                fontSize: 11.5,
                color: AppColors.text2Of(context),
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          InkWell(
            onTap: () {
              setState(() => _visible = false);
              FirstVisitTips.markSeen('debit_credit_hint');
            },
            child: Padding(
              padding: const EdgeInsets.all(2),
              child: Icon(
                Icons.close_rounded,
                size: 16,
                color: AppColors.text3Of(context),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
