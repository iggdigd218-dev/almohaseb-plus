import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/diagnostic_logger.dart';
import '../../core/models.dart';
import '../../core/theme.dart';
import '../../data/providers.dart';
import '../../data/services/onboarding_demo_service.dart';
import '../home_shell.dart' show AppScreen;
import '../widgets.dart' show showSnack;
import 'first_visit_tip.dart';
import '../../core/l10n.dart';

/// حالة خطوات «بدايتك السريعة» المقروءة حياً من المزوّدات التفاعلية.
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
/// - تقرأ الحالة مباشرة من المزوّدات القائمة (دون استعلامات SQLite إضافية في initState).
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

  @override
  void initState() {
    super.initState();
    FirstVisitTips.revision.addListener(_reloadDismissed);
    _reloadDismissed();
  }

  @override
  void dispose() {
    FirstVisitTips.revision.removeListener(_reloadDismissed);
    super.dispose();
  }

  Future<void> _reloadDismissed() async {
    final dismissed = await FirstVisitTips.isQuickStartDismissed();
    if (!mounted) return;
    if (_dismissed != dismissed) {
      setState(() => _dismissed = dismissed);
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
        showSnack(context, context.tr('تم حذف البيانات التجريبية بأمان ($count سجل)', 'Demo data safely deleted ($count records)'));
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError(
        'quick_start.clear_demo',
        e,
        stackTrace: st,
      );
      if (mounted) {
        showSnack(context, context.tr('تعذّر مسح البيانات التجريبية', 'Failed to clear demo data'), error: true);
      }
    } finally {
      if (mounted) setState(() => _clearingDemo = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_dismissed) return const SizedBox.shrink();

    final stAsync = ref.watch(settingsProvider);
    final accAsync = ref.watch(allAccountsProvider);
    final itemsAsync = ref.watch(itemsProvider);
    final txAsync = ref.watch(recentTxProvider);
    final wsMode = ref.watch(workspaceModeProvider).valueOrNull ?? 'standalone';

    final st = stAsync.valueOrNull;
    final accounts = accAsync.valueOrNull;
    if (st == null || accounts == null) {
      return const SizedBox.shrink();
    }

    final items = itemsAsync.valueOrNull ?? const <Item>[];
    final txs = txAsync.valueOrNull ?? const <Tx>[];
    final demoActive = st[OnboardingDemoService.kDemoActiveKey] == '1';
    final hasBackup = (st['lastBackupAt'] ?? '').trim().isNotEmpty ||
        (st['drive.lastBackupAt'] ?? '').trim().isNotEmpty ||
        (st['drive.autoBackup'] ?? '0') == '1';
    final hasGroup = wsMode != 'standalone';
    final isMatureWorkspace =
        !demoActive && accounts.length > 3 && txs.length >= 5;

    final p = QuickStartProgress(
      hasAccount: accounts.isNotEmpty,
      hasItem: items.isNotEmpty,
      hasTransaction: txs.isNotEmpty,
      hasBackupOrGroup: hasBackup || hasGroup,
      demoActive: demoActive,
      eligibleForNewUser: !isMatureWorkspace,
    );

    if (!p.eligibleForNewUser || p.isComplete) {
      return const SizedBox.shrink();
    }

    final isDark = Theme.of(context).brightness == Brightness.dark;
    final primary = AppColors.primaryOf(context);
    final surface = isDark ? AppColors.dSurface : Colors.white;
    final border = isDark ? AppColors.borderOf(context) : const Color(0xFFE2E8F0);
    final doneCount = p.completedCount;

    final steps = <(String, bool, AppScreen, bool)>[
      (context.tr('إضافة أول عميل أو مورد', 'Add first customer or supplier'), p.hasAccount, AppScreen.accounts, false),
      (context.tr('إضافة أول صنف للمخزون', 'Add first inventory item'), p.hasItem, AppScreen.inventory, false),
      (context.tr('تسجيل أول عملية أو فاتورة', 'Record first transaction or invoice'), p.hasTransaction, AppScreen.transactions, false),
      (context.tr('تفعيل النسخ الاحتياطي أو ربط جهاز', 'Enable backup or link a device'), p.hasBackupOrGroup, AppScreen.backup, true),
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
              Expanded(
                child: Text(
                  context.tr('بدايتك السريعة', 'Quick Start'),
                  style: const TextStyle(fontSize: 14.5, fontWeight: FontWeight.w800),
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
                tooltip: context.tr('إخفاء البطاقة', 'Hide Card'),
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
                        s.$4 ? '${s.$1} ${context.tr('(اختياري)', '(Optional)')}' : s.$1,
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
                    context.tr('أنت تتصفح بيانات تجريبية', 'You are browsing demo data'),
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
                  label: Text(
                    context.tr('مسح التجريبي', 'Clear Demo'),
                    style: const TextStyle(fontSize: 12),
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
