import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/diagnostic_logger.dart';
import '../../core/theme.dart';
import '../../data/providers.dart';
import '../../data/services/onboarding_demo_service.dart';
import '../home_shell.dart' show AppScreen;
import '../widgets.dart' show showSnack;
import 'first_visit_tip.dart';

/// حالة خطوات «بدايتك السريعة» المقروءة حياً من المستودع.
class QuickStartProgress {
  final bool hasAccount;
  final bool hasItem;
  final bool hasTransaction;
  final bool hasBackupOrGroup;
  final bool demoActive;
  final bool eligibleForNewUser;

  const QuickStartProgress({
    required this.hasAccount,
    required this.hasItem,
    required this.hasTransaction,
    required this.hasBackupOrGroup,
    required this.demoActive,
    required this.eligibleForNewUser,
  });

  int get completedCount =>
      (hasAccount ? 1 : 0) +
      (hasItem ? 1 : 0) +
      (hasTransaction ? 1 : 0) +
      (hasBackupOrGroup ? 1 : 0);

  bool get isComplete => completedCount >= 4;
}

/// بطاقة «بدايتك السريعة» على لوحة التحكم للمستخدمين الجدد فقط.
///
/// - قابلة للإغلاق بضغطة واحدة.
/// - تختفي تلقائياً عند اكتمال الخطوات الأربع.
/// - لا تزعج المستخدمين القدامى أو قواعد البيانات المليئة بالسجلات.
/// - تعرض زر مسح البيانات التجريبية بضغطة واحدة عند تفعيل وضع الاستكشاف.
class QuickStartCard extends ConsumerStatefulWidget {
  final void Function(AppScreen)? onOpen;

  const QuickStartCard({super.key, this.onOpen});

  @override
  ConsumerState<QuickStartCard> createState() => _QuickStartCardState();
}

class _QuickStartCardState extends ConsumerState<QuickStartCard> {
  bool _dismissed = true;
  bool _clearingDemo = false;
  QuickStartProgress? _progress;
  int _lastRefresh = -1;

  @override
  void initState() {
    super.initState();
    FirstVisitTips.revision.addListener(_load);
    _load();
  }

  @override
  void dispose() {
    FirstVisitTips.revision.removeListener(_load);
    super.dispose();
  }

  Future<void> _load() async {
    final dismissed = await FirstVisitTips.isQuickStartDismissed();
    if (dismissed) {
      if (mounted) setState(() => _dismissed = true);
      return;
    }

    try {
      final repo = ref.read(repoProvider);
      final st = await repo.settings();
      final accounts =
          await repo.accounts(includeArchived: false, includeDeleted: false);
      final items =
          await repo.items(includeArchived: false, includeDeleted: false);
      final txs = await repo.transactions(limit: 5);
      final wsMode = await repo.workspaceMode();
      final demoActive = st[OnboardingDemoService.kDemoActiveKey] == '1';
      final hasBackup = (st['lastBackupAt'] ?? '').trim().isNotEmpty ||
          (st['drive.lastBackupAt'] ?? '').trim().isNotEmpty ||
          (st['drive.autoBackup'] ?? '0') == '1';
      final hasGroup = wsMode != 'standalone';

      // تظهر فقط للمستخدم الجديد القابل للإرشاد: أكمل الإعداد الأول أو قاعدته
      // صغيرة جداً (أو في وضع التجربة).
      final isMatureWorkspace =
          !demoActive && accounts.length > 3 && txs.length >= 5;
      final eligible = !isMatureWorkspace;

      if (!mounted) return;
      setState(() {
        _dismissed = false;
        _progress = QuickStartProgress(
          hasAccount: accounts.isNotEmpty,
          hasItem: items.isNotEmpty,
          hasTransaction: txs.isNotEmpty,
          hasBackupOrGroup: hasBackup || hasGroup,
          demoActive: demoActive,
          eligibleForNewUser: eligible,
        );
      });
    } catch (e, st) {
      DiagnosticLogger.instance.recordError(
        'quick_start.load',
        e,
        stackTrace: st,
      );
    }
  }

  Future<void> _clearDemo() async {
    if (_clearingDemo) return;
    setState(() => _clearingDemo = true);
    try {
      final repo = ref.read(repoProvider);
      final count = await OnboardingDemoService.clearDemoData(repo);
      bump(ref);
      if (mounted) {
        showSnack(context, 'تم حذف البيانات التجريبية بأمان ($count سجل)');
      }
      await _load();
    } catch (e, st) {
      DiagnosticLogger.instance.recordError(
        'quick_start.clear_demo',
        e,
        stackTrace: st,
      );
      if (mounted) {
        showSnack(context, 'تعذّر مسح البيانات التجريبية', error: true);
      }
    } finally {
      if (mounted) setState(() => _clearingDemo = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final tick = ref.watch(refreshProvider);
    if (tick != _lastRefresh) {
      _lastRefresh = tick;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _load();
      });
    }

    final p = _progress;
    if (_dismissed || p == null || !p.eligibleForNewUser || p.isComplete) {
      return const SizedBox.shrink();
    }

    final isDark = Theme.of(context).brightness == Brightness.dark;
    final primary = AppColors.primaryOf(context);
    final surface = isDark ? AppColors.dSurface : Colors.white;
    final border = isDark ? AppColors.borderOf(context) : const Color(0xFFE2E8F0);
    final doneCount = p.completedCount;

    final steps = <(String, bool, AppScreen, bool)>[
      ('إضافة أول عميل أو مورد', p.hasAccount, AppScreen.accounts, false),
      ('إضافة أول صنف للمخزون', p.hasItem, AppScreen.inventory, false),
      ('تسجيل أول عملية أو فاتورة', p.hasTransaction, AppScreen.transactions, false),
      ('تفعيل النسخ الاحتياطي أو ربط جهاز', p.hasBackupOrGroup, AppScreen.backup, true),
    ];

    return Container(
      margin: const EdgeInsets.only(bottom: 14),
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
      decoration: BoxDecoration(
        color: surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(Icons.rocket_launch_outlined, size: 18, color: primary),
              const SizedBox(width: 8),
              const Expanded(
                child: Text(
                  'بدايتك السريعة',
                  style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w800),
                ),
              ),
              Text(
                '$doneCount / 4',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                  color: primary,
                ),
              ),
              const SizedBox(width: 4),
              IconButton(
                tooltip: 'إخفاء البطاقة',
                visualDensity: VisualDensity.compact,
                iconSize: 18,
                icon: Icon(Icons.close_rounded, color: AppColors.text3Of(context)),
                onPressed: () {
                  setState(() => _dismissed = true);
                  FirstVisitTips.dismissQuickStart();
                },
              ),
            ],
          ),
          const SizedBox(height: 6),
          ClipRRect(
            borderRadius: BorderRadius.circular(99),
            child: LinearProgressIndicator(
              value: doneCount / 4.0,
              minHeight: 5,
              backgroundColor: border,
              valueColor: AlwaysStoppedAnimation<Color>(primary),
            ),
          ),
          const SizedBox(height: 8),
          for (final s in steps)
            InkWell(
              borderRadius: BorderRadius.circular(8),
              onTap: widget.onOpen == null ? null : () => widget.onOpen!(s.$3),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 4),
                child: Row(
                  children: [
                    Icon(
                      s.$2
                          ? Icons.check_circle_rounded
                          : Icons.radio_button_unchecked_rounded,
                      size: 18,
                      color: s.$2
                          ? AppColors.greenOf(context)
                          : AppColors.text3Of(context),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        s.$4 ? '${s.$1} (اختياري)' : s.$1,
                        style: TextStyle(
                          fontSize: 13,
                          decoration: s.$2 ? TextDecoration.lineThrough : null,
                          color: s.$2
                              ? AppColors.text3Of(context)
                              : (isDark ? Colors.white : const Color(0xFF0F172A)),
                        ),
                      ),
                    ),
                    if (!s.$2)
                      Icon(
                        Icons.chevron_left_rounded,
                        size: 18,
                        color: AppColors.text3Of(context),
                      ),
                  ],
                ),
              ),
            ),
          if (p.demoActive) ...[
            const Divider(height: 14),
            Row(
              children: [
                Icon(
                  Icons.science_outlined,
                  size: 16,
                  color: AppColors.text2Of(context),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    'أنت تتصفح بيانات تجريبية',
                    style: TextStyle(
                      fontSize: 12,
                      color: AppColors.text2Of(context),
                    ),
                  ),
                ),
                TextButton.icon(
                  onPressed: _clearingDemo ? null : _clearDemo,
                  icon: _clearingDemo
                      ? const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.delete_outline_rounded, size: 16),
                  label: const Text(
                    'مسح التجريبي',
                    style: TextStyle(fontSize: 12),
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}
