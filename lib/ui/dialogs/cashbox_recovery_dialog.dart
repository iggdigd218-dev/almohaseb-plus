// حوار معاينة وإعادة بناء دفتر الصندوق بأمان (Dry-Run + Safety Snapshot).
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/format.dart';
import '../../data/providers.dart';
import '../../data/services/cashbox_ledger_service.dart';
import '../widgets.dart' show showSnack;
import '../../core/l10n.dart';

/// يعرض معاينة قراءة فقط (Dry-Run) للحركات المفقودة أو اليتيمة في دفتر الصندوق،
/// ولا ينفّذ أي تعديل إلا بعد تأكيد المالك الصريح مع أخذ لقطة أمان مسبقة.
/// يعيد `true` إذا تم تنفيذ الإصلاح فعلياً.
Future<bool> showCashboxRecoveryDialog(
  BuildContext context,
  WidgetRef ref,
) async {
  final repo = ref.read(repoProvider);
  if (ref.read(isVisitModeProvider) || repo.isVisitMode) {
    showSnack(
      context,
      'وضع الزيارة للمعاينة فقط — أنهِ الزيارة قبل الإصلاح.',
      error: true,
    );
    return false;
  }
  final isOwner = await repo.isWorkspaceOwner();
  if (!context.mounted) return false;
  if (!isOwner) {
    showSnack(
      context,
      'إعادة بناء دفتر الصندوق وإصلاح الحركات محصور بحساب المالك/المدير فقط.',
      error: true,
    );
    return false;
  }

  final preview = await CashboxLedgerService.previewRepo(repo);
  if (!context.mounted) return false;
  if (!preview.hasWork) {
    if (!preview.canRepair &&
        (preview.unlinkedTxCount > 0 || preview.orphanMovesCount > 0)) {
      showSnack(
        context,
        'لا يوجد صندوق نشط لربط العمليات به — أنشئ الصندوق الرئيسي أولاً.',
        error: true,
      );
    } else {
      showSnack(
        context,
        'دفتر الصندوق سليم ومتطابق بالكامل ولا توجد حركات مفقودة أو يتيمة.',
      );
    }
    return false;
  }

  final confirmed = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (ctx) => Directionality(
      textDirection: ctx.l10n.textDirection,
      child: AlertDialog(
        title: Text(ctx.tr('معاينة إعادة بناء دفتر الصندوق')),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'سيتم أخذ لقطة أمان تلقائية مسبقاً (Safety_Snapshot_Before_Restore) '
                'قبل إجراء أي تحديث على دفتر الصندوق، مع تجنّب أي تكرار للعمليات المربوطة مسبقاً.',
                style: TextStyle(fontSize: 13, height: 1.5),
              ),
              const SizedBox(height: 10),
              Text(
                '• الصندوق المعتمد: ${preview.targetMainCashboxName}',
                style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700),
              ),
              if (preview.orphanMovesCount > 0) ...[
                const SizedBox(height: 4),
                Text(
                  '• حركات يتيمة أو ناقصة المساحة ستُربط بالصندوق المعتمد: ${preview.orphanMovesCount} حركة',
                  style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700),
                ),
              ],
              if (preview.unlinkedTxCount > 0) ...[
                const SizedBox(height: 4),
                Text(
                  '• عمليات نقدية تاريخية بلا حركة صندوق: ${preview.unlinkedTxCount} عملية',
                  style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 6),
                for (final d in preview.deltasByCurrency)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: Text(
                      '  - ${d.currency}: مقبوضات +${Fmt.money(d.inflowTotal)} (${d.inflowCount}) '
                      '| مصروفات -${Fmt.money(d.outflowTotal)} (${d.outflowCount}) '
                      '← الصافي: ${d.netDelta >= 0 ? '+' : ''}${Fmt.money(d.netDelta)} ${d.currency}',
                      style: const TextStyle(fontSize: 12, height: 1.4),
                    ),
                  ),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(ctx.tr('إلغاء')),
          ),
          FilledButton.icon(
            onPressed: () => Navigator.of(ctx).pop(true),
            icon: const Icon(Icons.fact_check_outlined, size: 18),
            label: Text(ctx.tr('تأكيد وإعادة بناء الدفتر')),
          ),
        ],
      ),
    ),
  );

  if (confirmed != true || !context.mounted) return false;

  final res = await CashboxLedgerService.executeRecovery(
    repo,
    ownerConfirmed: true,
  );
  if (!context.mounted) return true;
  bump(ref);
  showSnack(
    context,
    'تم إنشاء ${res.createdMovesCount} حركة صندوق وإصلاح ${res.repairedOrphanMoves} حركة يتيمة بنجاح.',
  );
  return true;
}
