import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/format.dart';
import '../../core/sfx.dart';
import '../../core/theme.dart';
import '../../data/providers.dart';
import '../../data/sync/error_localization_mapper.dart';
import '../../data/sync/sync_diagnostics.dart';
import '../../data/sync/sync_op_enricher.dart';
import '../../data/sync/quarantine_presenter.dart';
import '../../data/sync/sync_quarantine.dart';
import '../widgets.dart' show confirmDialog, showSnack;
import '../../core/l10n.dart';

/// نافذة معالجة تنبيهات وعمليات المزامنة بالتفصيل (Sync Resolution Dialog / Sheet).
///
/// تتيح للمستخدم:
///  1) رؤية العمليات أو العملية التي لم تتزامن بالتفصيل (النوع، البيان، المبلغ، الحساب، الوقت) مع سبب التعثر المترجم للعربية.
///  2) خيار حذف العمليات المتعارضة لفك التعليق فوراً.
///  3) خيار مسح البيانات المحلية واستيراد نسخة السحابة كما هي.
///  4) زر إعادة المحاولة والمزامنة فوراً.
class SyncResolutionDialog extends ConsumerStatefulWidget {
  const SyncResolutionDialog({super.key});

  static Future<void> show(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      clipBehavior: Clip.antiAlias,
      backgroundColor: isDark ? const Color(0xFF1E293B) : Colors.white,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (ctx) => const SyncResolutionDialog(),
    );
  }

  @override
  ConsumerState<SyncResolutionDialog> createState() =>
      _SyncResolutionDialogState();
}

class _SyncResolutionDialogState extends ConsumerState<SyncResolutionDialog> {
  bool _loading = true;
  bool _actionInProgress = false;
  List<Map<String, Object?>> _unsyncedOps = [];
  List<Map<String, Object?>> _quarantinedOps = [];
  bool _quarantineExpanded = false;

  @override
  void initState() {
    super.initState();
    _loadDetails();
  }

  Future<void> _loadDetails() async {
    setState(() => _loading = true);
    try {
      final repo = ref.read(repoProvider);
      final ops = await repo.getUnsyncedOperationsWithDetails();
      final db = await repo.database;
      final qOps = await SyncQuarantineStore.activeOps(
        db,
        workspaceId: repo.requireWorkspaceId,
      );
      final enrichedQOps = await SyncOpEnricher.enrichRows(
        db,
        qOps,
        workspaceId: repo.requireWorkspaceId,
      );
      if (mounted) {
        setState(() {
          _unsyncedOps = ops;
          _quarantinedOps = enrichedQOps;
          _loading = false;
        });
      }
    } catch (e) {
      if (mounted) setState(() => _loading = false);
    }
  }

  String _entityLabel(String? kind) {
    switch (kind) {
      case 'account':
        return 'حساب (عميل / مورد)';
      case 'tx':
      case 'transaction':
        return 'حركة مالية / فاتورة';
      case 'item':
        return 'صنف مخزني';
      case 'warehouse':
      case 'warehouses':
        return 'مخزن';
      case 'warehouse_stock':
      case 'warehouse_stocks':
      case 'warehouseStock':
        return 'رصيد مخزن';
      case 'warehouse_transfer':
      case 'warehouse_transfers':
      case 'warehouseTransfer':
        return 'تحويل مخزني';
      case 'stock_move':
      case 'stockMove':
        return 'حركة مخزون';
      case 'cashbox':
      case 'cashboxes':
        return 'صندوق / خزينة';
      case 'cashbox_move':
      case 'cashbox_moves':
      case 'cashboxMove':
      case 'cashbox_tx':
        return 'حركة صندوق';
      case 'section':
        return 'قسم';
      case 'category':
      case 'item_category':
      case 'itemCategory':
        return 'فئة أصناف';
      case 'voucher':
        return 'سند مالي (قبض / صرف)';
      case 'currency':
        return 'عملة';
      case 'user':
      case 'user_permission':
      case 'userPermission':
        return 'مستخدم / صلاحية';
      case 'setting':
        return 'إعداد منشأة';
      default:
        return QuarantinePresenter.entityLabel(kind);
    }
  }

  String _opLabel(String? op) {
    switch (op) {
      case 'create':
        return 'إضافة (+)';
      case 'update':
        return 'تعديل (✎)';
      case 'delete_':
      case 'delete':
        return 'حذف (×)';
      case 'restore':
        return 'استعادة (↺)';
      case 'settings':
        return 'ضبط إعداد';
      default:
        return 'تحديث';
    }
  }

  Color _opColor(String? op) {
    switch (op) {
      case 'create':
        return Colors.green.shade700;
      case 'update':
      case 'settings':
        return Colors.blue.shade700;
      case 'delete_':
      case 'delete':
        return Colors.red.shade700;
      default:
        return Colors.blueGrey;
    }
  }

  /// حذف العمليات المتعارضة
  Future<void> _handleDeleteConflicting() async {
    if (ref.read(isVisitModeProvider) || ref.read(repoProvider).isVisitMode) {
      showSnack(
        context,
        'وضع الزيارة للمعاينة فقط — أنهِ الزيارة لتنفيذ هذا الإجراء',
        error: true,
      );
      return;
    }
    final ok = await confirmDialog(
      context,
      title: 'حذف العمليات المتعارضة',
      message:
          'سيتم إلغاء العمليات العالقة في طابور المزامنة المحلي لفك التعارض، '
          'والسماح باستئناف المزامنة بشكل طبيعي.\n\nهل تريد المتابعة؟',
      confirmText: 'حذف وفك التعارض',
      danger: true,
    );
    if (ok != true || !mounted) return;

    setState(() => _actionInProgress = true);
    Sfx.click();
    try {
      final repo = ref.read(repoProvider);
      final engine = ref.read(syncEngineProvider);
      final count = await repo.cancelConflictingOperations();
      await engine.reconcileAndSyncNow();
      if (mounted) {
        showSnack(
          context,
          '✅ تم فك التعارض وإلغاء $count عملية عالقة بنجاح',
        );
        bump(ref);
        Navigator.of(context).pop();
      }
    } catch (e) {
      if (mounted) {
        showSnack(context, 'تعذّر فك التعارض: $e', error: true);
      }
    } finally {
      if (mounted) setState(() => _actionInProgress = false);
    }
  }

  /// حذف البيانات المحلية واستيراد نسخة السحابة كما هي
  Future<void> _handleWipeAndImportCloud() async {
    if (ref.read(isVisitModeProvider) || ref.read(repoProvider).isVisitMode) {
      showSnack(
        context,
        'وضع الزيارة للمعاينة فقط — أنهِ الزيارة لتنفيذ هذا الإجراء',
        error: true,
      );
      return;
    }
    final ok = await confirmDialog(
      context,
      title: 'استيراد نسخة السحابة كلياً',
      message:
          '⚠️ تحذير مهم:\n'
          'سيتم مسح البيانات المحلية غير المتزامنة وتنزيل أحدث نسخة مطابقة تماماً '
          'للسحابة لتوحيد كافة السجلات مع بقية الأجهزة.\n\n'
          'هل تريد بالتأكيد استبدال البيانات بنسخة السحابة؟',
      confirmText: 'استبدال بنسخة السحابة',
      danger: true,
    );
    if (ok != true || !mounted) return;

    setState(() => _actionInProgress = true);
    Sfx.click();
    try {
      final repo = ref.read(repoProvider);
      final engine = ref.read(syncEngineProvider);
      await repo.wipeLocalAndImportCloudSnapshot(engine: engine);
      if (mounted) {
        showSnack(context, '☁️ تم استيراد نسخة السحابة وتوحيد البيانات');
        bump(ref);
        Navigator.of(context).pop();
      }
    } catch (e) {
      if (mounted) {
        showSnack(context, 'تعذّر استيراد نسخة السحابة: $e', error: true);
      }
    } finally {
      if (mounted) setState(() => _actionInProgress = false);
    }
  }

  /// إعادة المحاولة والمزامنة فوراً
  Future<void> _handleRetryNow() async {
    setState(() => _actionInProgress = true);
    Sfx.click();
    try {
      final repo = ref.read(repoProvider);
      var healedTotal = 0;
      if (!ref.read(isVisitModeProvider) && !repo.isVisitMode) {
        final db = await repo.database;
        await SyncQuarantineStore.resetFailedManualToPending(
          db,
          workspaceId: repo.requireWorkspaceId,
        );
        final healRes = await SyncQuarantineStore.healAndReplayMissingParentOps(
          repo,
          workspaceId: repo.requireWorkspaceId,
        );
        healedTotal = healRes.healedWarehouses + healRes.replayedOps;
      }
      final engine = ref.read(syncEngineProvider);
      await engine.reconcileAndSyncNow();
      await _loadDetails();
      if (mounted) {
        showSnack(
          context,
          healedTotal > 0
              ? '✅ تمت معالجة $healedTotal عملية معلّقة ومزامنتها مع السحابة'
              : '🔄 جرت محاولة المزامنة مع السحابة',
        );
        bump(ref);
      }
    } catch (e) {
      if (mounted) {
        showSnack(context, 'تعذّرت المزامنة: $e', error: true);
      }
    } finally {
      if (mounted) setState(() => _actionInProgress = false);
    }
  }

  /// إغلاق سجلات الحجر الصحي لهذه المنشأة بعد مراجعتها دون حذف القيود المعتمدة.
  Future<void> _handleDismissQuarantine() async {
    final repoGuard = ref.read(repoProvider);
    final canDismiss =
        repoGuard.isVisitMode ? false : await repoGuard.isWorkspaceOwner();
    if (!canDismiss) {
      if (mounted) {
        showSnack(context, 'إغلاق سجلات الحجر الصحي متاح للمالك/المدير فقط.');
      }
      return;
    }
    if (!mounted) return;
    final ok = await confirmDialog(
      context,
      title: 'تصفير وإغلاق سجلات الحجر الصحي',
      message:
          'سيتم وسم ${_quarantinedOps.length} سجل في الحجر الصحي لهذه المنشأة كمُراجَع/مغلق محلياً دون حذف السجلات المحاسبية المعتمدة. هل تريد المتابعة؟',
      confirmText: 'إغلاق السجلات',
      danger: true,
    );
    if (ok != true || !mounted) return;
    setState(() => _actionInProgress = true);
    try {
      final repo = ref.read(repoProvider);
      final db = await repo.database;
      final cleared = await SyncQuarantineStore.dismissWorkspaceQuarantine(
        db,
        workspaceId: repo.requireWorkspaceId,
      );
      await _loadDetails();
      if (!mounted) return;
      showSnack(
        context,
        'تم إغلاق $cleared سجل من الحجر الصحي لهذه المنشأة',
      );
      bump(ref);
    } finally {
      if (mounted) {
        setState(() => _actionInProgress = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final diag = SyncDiagnostics.instance.snapshot;
    final isVisit = ref.watch(isVisitModeProvider);
    final wsModeAsync = ref.watch(workspaceModeProvider);
    final wsOwnerAsync = ref.watch(isOwnerProvider);
    final wsMode = wsModeAsync.valueOrNull ?? 'member';
    final isOwnerOrStandalone =
        wsMode == 'standalone' || (wsOwnerAsync.valueOrNull ?? false);

    final sheetBg = isDark ? const Color(0xFF1E293B) : Colors.white;
    return Directionality(
      textDirection: context.l10n.textDirection,
      child: Material(
        color: sheetBg,
        clipBehavior: Clip.antiAlias,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.of(context).size.height * 0.88,
          ),
          child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // مقبض السحب العلوي
            Center(
              child: Container(
                margin: const EdgeInsets.only(top: 10, bottom: 6),
                width: 44,
                height: 4.5,
                decoration: BoxDecoration(
                  color: isDark ? Colors.white24 : Colors.grey.shade300,
                  borderRadius: BorderRadius.circular(3),
                ),
              ),
            ),

            // شريط العنوان
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
              child: Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: Colors.amber.withValues(alpha: 0.15),
                      shape: BoxShape.circle,
                    ),
                    child: const Icon(
                      Icons.warning_amber_rounded,
                      color: Colors.amber,
                      size: 24,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text(
                          'تفاصيل العمليات العالقة وأسباب التعثر',
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          'إفصاح كامل عن كل عملية لم تتزامن وماهيتها وسبب تعليقها بالضبط',
                          style: TextStyle(
                            fontSize: 11.5,
                            color: AppColors.text3Of(context),
                          ),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),

            // محتوى العمليات والأسباب
            Flexible(
              child: _loading
                  ? const Center(
                      child: Padding(
                        padding: EdgeInsets.all(40),
                        child: CircularProgressIndicator(),
                      ),
                    )
                  : ListView(
                      padding: const EdgeInsets.all(16),
                      children: [
                        // تفاصيل العمليات العالقة
                        if (_unsyncedOps.isNotEmpty) ...[
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              Text(
                                'العمليات العالقة غير المتزامنة (${_unsyncedOps.length})',
                                style: const TextStyle(
                                  fontWeight: FontWeight.bold,
                                  fontSize: 14,
                                ),
                              ),
                              Text(
                                'مرتبة حسب حالة التعثر',
                                style: TextStyle(
                                  fontSize: 11,
                                  color: AppColors.text3Of(context),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 10),
                          for (final op in _unsyncedOps) ...[
                            _OperationCard(
                              op: op,
                              entityLabel:
                                  _entityLabel(op['entity_type'] as String?),
                              opLabel: _opLabel(op['op_type'] as String?),
                              opColor: _opColor(op['op_type'] as String?),
                              fallbackError: diag.lastPushError ?? diag.lastPullError,
                            ),
                            const SizedBox(height: 10),
                          ],
                        ] else if (_quarantinedOps.isNotEmpty) ...[
                          // (Note #4) لا نعرض الشارة الخضراء «نظيف» طالما توجد سجلات في الحجر الصحي.
                          Builder(
                            builder: (context) {
                              final grouped = QuarantinePresenter.groupRawRows(
                                _quarantinedOps,
                              );
                              final hasSecurity =
                                  grouped.any((g) => g.isSecurityRejected);
                              final warnColor = hasSecurity
                                  ? Colors.red
                                  : Colors.orange.shade800;
                              return Container(
                                padding: const EdgeInsets.all(14),
                                decoration: BoxDecoration(
                                  color: warnColor.withValues(alpha: 0.08),
                                  borderRadius: BorderRadius.circular(14),
                                  border: Border.all(
                                    color: warnColor.withValues(alpha: 0.35),
                                  ),
                                ),
                                child: Row(
                                  children: [
                                    Icon(
                                      hasSecurity
                                          ? Icons.shield_outlined
                                          : Icons.warning_amber_rounded,
                                      color: warnColor,
                                      size: 26,
                                    ),
                                    const SizedBox(width: 12),
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            hasSecurity
                                                ? 'توجد محاولات مرفوضة أمنياً في الحجر الصحي'
                                                : 'توجد عمليات محجوزة تحتاج مراجعة',
                                            style: TextStyle(
                                              fontWeight: FontWeight.bold,
                                              fontSize: 13.5,
                                              color: warnColor,
                                            ),
                                          ),
                                          const SizedBox(height: 2),
                                          Text(
                                            'طابور الإرسال نفسه خالٍ، لكن يوجد ${_quarantinedOps.length} سجل في الحجر الصحي (${grouped.length} مجموعة).',
                                            style: TextStyle(
                                              fontSize: 12,
                                              color: AppColors.text2Of(context),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ],
                                ),
                              );
                            },
                          ),
                        ] else ...[
                          // لا توجد عمليات عالقة ولا سجلات حجر صحي
                          Container(
                            padding: const EdgeInsets.all(16),
                            decoration: BoxDecoration(
                              color: Colors.green.withValues(alpha: 0.08),
                              borderRadius: BorderRadius.circular(14),
                              border: Border.all(
                                color: Colors.green.withValues(alpha: 0.25),
                              ),
                            ),
                            child: Row(
                              children: [
                                const Icon(
                                  Icons.check_circle_outline,
                                  color: Colors.green,
                                  size: 26,
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      const Text(
                                        'طابور المزامنة نظيف',
                                        style: TextStyle(
                                          fontWeight: FontWeight.bold,
                                          fontSize: 14,
                                          color: Colors.green,
                                        ),
                                      ),
                                      const SizedBox(height: 2),
                                      Text(
                                        diag.catalogMismatch
                                            ? (diag.catalogMismatchDetails ??
                                                'توجد فروق بين الأجهزة — يمكنك استيراد نسخة السحابة كلياً لتوحيد البيانات.')
                                            : 'جميع العمليات المحلية مسلّمة ومحدثة.',
                                        style: TextStyle(
                                          fontSize: 12,
                                          color: AppColors.text2Of(context),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],

                        if (_quarantinedOps.isNotEmpty) ...[
                          const SizedBox(height: 14),
                          Builder(
                            builder: (context) {
                              final grouped = QuarantinePresenter.groupRawRows(
                                _quarantinedOps,
                              );
                              return Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  InkWell(
                                    borderRadius: BorderRadius.circular(8),
                                    onTap: () => setState(
                                      () => _quarantineExpanded =
                                          !_quarantineExpanded,
                                    ),
                                    child: Padding(
                                      padding: const EdgeInsets.symmetric(
                                        vertical: 4,
                                      ),
                                      child: Row(
                                        children: [
                                          Expanded(
                                            child: Text(
                                              'سجلات الحجر الصحي (${_quarantinedOps.length} · ${grouped.length} مجموعة)',
                                              style: const TextStyle(
                                                fontWeight: FontWeight.bold,
                                                fontSize: 13.5,
                                              ),
                                            ),
                                          ),
                                          Text(
                                            _quarantineExpanded
                                                ? 'إخفاء'
                                                : 'عرض التفاصيل',
                                            style: TextStyle(
                                              fontSize: 12,
                                              fontWeight: FontWeight.w700,
                                              color: AppColors.primaryOf(context),
                                            ),
                                          ),
                                          Icon(
                                            _quarantineExpanded
                                                ? Icons.expand_less
                                                : Icons.expand_more,
                                            size: 20,
                                            color: AppColors.primaryOf(context),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                  if (_quarantineExpanded) ...[
                                    const SizedBox(height: 8),
                                    for (final g in grouped.take(25)) ...[
                                      Padding(
                                        padding: const EdgeInsets.only(bottom: 8),
                                        child: DecoratedBox(
                                          decoration: BoxDecoration(
                                            color: isDark
                                                ? const Color(0xFF0F172A)
                                                : (g.isSecurityRejected
                                                    ? const Color(0xFFFEF2F2)
                                                    : const Color(0xFFFFFBEB)),
                                            borderRadius:
                                                BorderRadius.circular(12),
                                            border: Border.all(
                                              width: 1.0,
                                              color: (g.isSecurityRejected ||
                                                      g.status ==
                                                          SyncQuarantineStore
                                                              .kStatusFailedManual)
                                                  ? Colors.red.shade300
                                                  : Colors.orange.shade300,
                                            ),
                                          ),
                                          child: ClipRRect(
                                            borderRadius:
                                                BorderRadius.circular(11),
                                            clipBehavior: Clip.antiAlias,
                                            child: Padding(
                                              padding: const EdgeInsets.all(11),
                                              child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: [
                                            Wrap(
                                              spacing: 8,
                                              runSpacing: 6,
                                              crossAxisAlignment:
                                                  WrapCrossAlignment.center,
                                              children: [
                                                Text(
                                                  '${_entityLabel(g.entityType)} · ${_opLabel(g.opType)} · ${g.summary}',
                                                  style: const TextStyle(
                                                    fontWeight: FontWeight.bold,
                                                    fontSize: 12.5,
                                                  ),
                                                ),
                                                Container(
                                                  padding: const EdgeInsets
                                                      .symmetric(
                                                    horizontal: 7,
                                                    vertical: 2,
                                                  ),
                                                  decoration: BoxDecoration(
                                                    color: (g.isSecurityRejected ||
                                                            g.status ==
                                                                SyncQuarantineStore
                                                                    .kStatusFailedManual)
                                                        ? Colors.red.withValues(
                                                            alpha: 0.14)
                                                        : Colors.orange
                                                            .withValues(
                                                                alpha: 0.14),
                                                    borderRadius:
                                                        BorderRadius.circular(
                                                            6),
                                                  ),
                                                  child: Text(
                                                    g.badgeLabel,
                                                    style: TextStyle(
                                                      fontSize: 10.5,
                                                      fontWeight:
                                                          FontWeight.w700,
                                                      color: (g.isSecurityRejected ||
                                                              g.status ==
                                                                  SyncQuarantineStore
                                                                      .kStatusFailedManual)
                                                          ? Colors.red.shade700
                                                          : Colors
                                                              .orange.shade900,
                                                    ),
                                                  ),
                                                ),
                                                if (g.count > 1)
                                                  Container(
                                                    padding: const EdgeInsets
                                                        .symmetric(
                                                      horizontal: 6,
                                                      vertical: 2,
                                                    ),
                                                    decoration: BoxDecoration(
                                                      color: Colors.red
                                                          .withValues(
                                                              alpha: 0.12),
                                                      borderRadius:
                                                          BorderRadius.circular(
                                                              6),
                                                    ),
                                                    child: Text(
                                                      '×${g.count}',
                                                      style: TextStyle(
                                                        fontSize: 10.5,
                                                        fontWeight:
                                                            FontWeight.w800,
                                                        color:
                                                            Colors.red.shade700,
                                                      ),
                                                    ),
                                                  ),
                                              ],
                                            ),
                                            const SizedBox(height: 3),
                                            Text(
                                              g.localizedReason,
                                              style: TextStyle(
                                                fontSize: 11.5,
                                                color: g.isSecurityRejected
                                                    ? Colors.red.shade700
                                                    : (isDark
                                                        ? AppColors.dAccent
                                                        : Colors
                                                            .orange.shade900),
                                                fontWeight: FontWeight.w600,
                                              ),
                                            ),
                                            if (g.deviceName.isNotEmpty) ...[
                                              const SizedBox(height: 2),
                                              Text(
                                                'الجهاز المرسِل: ${g.deviceName}',
                                                style: TextStyle(
                                                  fontSize: 11,
                                                  fontWeight: FontWeight.w600,
                                                  color: AppColors.text2Of(
                                                      context),
                                                ),
                                              ),
                                            ],
                                            if (g.missingParentTable
                                                .isNotEmpty) ...[
                                              const SizedBox(height: 2),
                                              Text(
                                                'المرجع الناقص: ${_entityLabel(g.missingParentTable)}',
                                                style: TextStyle(
                                                  fontSize: 11,
                                                  color: AppColors.text2Of(
                                                      context),
                                                ),
                                              ),
                                            ],
                                            if (g.localizedDetails
                                                .isNotEmpty) ...[
                                              const SizedBox(height: 3),
                                              Text(
                                                'تفاصيل العملية: ${g.localizedDetails}',
                                                style: TextStyle(
                                                  fontSize: 11.2,
                                                  height: 1.4,
                                                  color: AppColors.text2Of(
                                                      context),
                                                ),
                                              ),
                                            ],
                                          ],
                                              ),
                                            ),
                                          ),
                                        ),
                                      ),
                                    ],
                                  ],
                                  if (!isVisit && isOwnerOrStandalone) ...[
                                    const SizedBox(height: 4),
                                    Align(
                                      alignment:
                                          AlignmentDirectional.centerStart,
                                      child: TextButton.icon(
                                        onPressed: _actionInProgress
                                            ? null
                                            : _handleDismissQuarantine,
                                        icon: const Icon(
                                          Icons.cleaning_services_outlined,
                                          size: 16,
                                        ),
                                        label: Text(
                                          context.tr('إغلاق سجلات الحجر الصحي بعد المراجعة'),
                                        ),
                                      ),
                                    ),
                                  ],
                                ],
                              );
                            },
                          ),
                        ],

                        // خطأ الاتصال العام إن وُجد
                        if (diag.lastLocalizedError != null) ...[
                          const SizedBox(height: 14),
                          Container(
                            padding: const EdgeInsets.all(12),
                            decoration: BoxDecoration(
                              color: isDark
                                  ? const Color(0xFF2D1818)
                                  : const Color(0xFFFEF2F2),
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(
                                color: isDark
                                    ? const Color(0xFF7F1D1D)
                                    : const Color(0xFFFECACA),
                              ),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    const Icon(
                                      Icons.info_outline,
                                      color: Color(0xFFEF4444),
                                      size: 20,
                                    ),
                                    const SizedBox(width: 10),
                                    Expanded(
                                      child: Text(
                                        'تشخيص العرقلة العام:\n${diag.lastLocalizedError!.arabicExplanation}',
                                        style: TextStyle(
                                          color: isDark
                                              ? const Color(0xFFFCA5A5)
                                              : const Color(0xFF991B1B),
                                          fontSize: 12.5,
                                          fontWeight: FontWeight.w600,
                                          height: 1.45,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                                if (diag.lastPushCtx.isNotEmpty ||
                                    diag.lastPullCtx.isNotEmpty) ...[
                                  const SizedBox(height: 6),
                                  Text(
                                    'الموضع المتأثر: ${diag.lastPushCtx.isNotEmpty ? diag.lastPushCtx : diag.lastPullCtx}',
                                    style: TextStyle(
                                      fontSize: 11,
                                      color: isDark
                                          ? Colors.white60
                                          : Colors.grey.shade700,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ],
                      ],
                    ),
            ),

            // شريط الإجراءات والحلول (حذف العمليات المتعارضة / استيراد نسخة السحابة)
            Container(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 20),
              decoration: BoxDecoration(
                color: isDark ? const Color(0xFF0F172A) : const Color(0xFFF8FAFC),
                border: Border(
                  top: BorderSide(
                    color: Theme.of(context).dividerColor.withValues(alpha: 0.15),
                  ),
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (_actionInProgress)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      child: Center(
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            ),
                            const SizedBox(width: 10),
                            Text(context.tr('جارٍ المعالجة وتطبيق الحل...'),
                                style: const TextStyle(fontSize: 12.5)),
                          ],
                        ),
                      ),
                    )
                  else ...[
                    if (isVisit) ...[
                      Container(
                        margin: const EdgeInsets.only(bottom: 10),
                        padding: const EdgeInsets.symmetric(
                            horizontal: 12, vertical: 8),
                        decoration: BoxDecoration(
                          color: const Color(0xFFFEF3C7),
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(color: const Color(0xFFF59E0B)),
                        ),
                        child: const Row(
                          children: [
                            Icon(Icons.visibility_outlined,
                                size: 17, color: Color(0xFFB45309)),
                            SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                'وضع الزيارة نشط — إجراءات الحذف والاستيراد محجوبة للمعاينة فقط.',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w700,
                                  color: Color(0xFF92400E),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                    // زر حذف العمليات المتعارضة
                    SizedBox(
                      width: double.infinity,
                      child: FilledButton.tonalIcon(
                        onPressed: isVisit ? null : _handleDeleteConflicting,
                        icon: const Icon(Icons.delete_sweep_outlined, size: 18),
                        label: Text(context.tr('حذف العمليات المتعارضة وفك التعليق')),
                        style: FilledButton.styleFrom(
                          elevation: 0,
                          minimumSize: const Size.fromHeight(46),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 12,
                          ),
                          backgroundColor: AppColors.accentSoftOf(context),
                          foregroundColor: isDark
                              ? AppColors.dAccent
                              : Colors.amber.shade900,
                          side: BorderSide.none,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 8),

                    // زر استيراد نسخة السحابة كما هي ومسح البيانات المحلية
                    SizedBox(
                      width: double.infinity,
                      child: OutlinedButton.icon(
                        onPressed: isVisit ? null : _handleWipeAndImportCloud,
                        icon:
                            const Icon(Icons.cloud_download_outlined, size: 18),
                        label: Text(
                          context.tr('مسح البيانات المحلية واستيراد نسخة السحابة كلياً'),
                        ),
                        style: OutlinedButton.styleFrom(
                          elevation: 0,
                          minimumSize: const Size.fromHeight(46),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 12,
                          ),
                          foregroundColor: AppColors.primaryOf(context),
                          side: BorderSide(
                            width: 1.0,
                            color: AppColors.primaryOf(context)
                                .withValues(alpha: 0.55),
                          ),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 8),

                    // زر إعادة المحاولة والمزامنة فوراً
                    SizedBox(
                      width: double.infinity,
                      child: FilledButton.icon(
                        onPressed: _handleRetryNow,
                        icon: const Icon(Icons.sync, size: 18),
                        label: Text(context.tr('إعادة المحاولة والمزامنة فوراً')),
                        style: FilledButton.styleFrom(
                          elevation: 0,
                          minimumSize: const Size.fromHeight(46),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 12,
                          ),
                          side: BorderSide.none,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
        ),
      ),
    );
  }
}

class _OperationCard extends StatelessWidget {
  final Map<String, Object?> op;
  final String entityLabel;
  final String opLabel;
  final Color opColor;
  final String? fallbackError;

  const _OperationCard({
    required this.op,
    required this.entityLabel,
    required this.opLabel,
    required this.opColor,
    this.fallbackError,
  });

  /// استخراج تفاصيل مقروءة ومفصلة عن ماهية العملية من الصف المُثرى أو الحمولة (payload).
  List<(String, String)> _extractOperationDetails(Map<String, Object?> row) {
    final enrichedRaw = row['__enriched_details_list'];
    if (enrichedRaw is List && enrichedRaw.isNotEmpty) {
      final enrichedPairs = <(String, String)>[];
      for (final item in enrichedRaw) {
        if (item is Map) {
          final k = '${item['label'] ?? ''}'.trim();
          final v = '${item['value'] ?? ''}'.trim();
          if (k.isNotEmpty && v.isNotEmpty) {
            enrichedPairs.add((k, v));
          }
        }
      }
      if (enrichedPairs.isNotEmpty) return enrichedPairs;
    }

    final details = <(String, String)>[];
    final entityId = '${row['entity_id'] ?? ''}'.trim();

    Map<String, dynamic>? p;
    final rawPayload = row['payload'];
    if (rawPayload is Map) {
      p = Map<String, dynamic>.from(rawPayload);
    } else if (rawPayload is String && rawPayload.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(rawPayload);
        if (decoded is Map) p = Map<String, dynamic>.from(decoded);
      } catch (_) {}
    }

    if (p != null && p.isNotEmpty) {
      // اسم الصنف أو الطرف
      final itemName = '${p['item_name'] ?? ''}'.trim();
      if (itemName.isNotEmpty) {
        details.add(('الصنف', itemName));
      }

      final name = '${p['name'] ?? p['account_name'] ?? p['customer_name'] ?? p['party'] ?? p['title'] ?? ''}'.trim();
      if (name.isNotEmpty && name != itemName) {
        details.add(('الاسم / الطرف', name));
      }

      // نوع الحركة المخزنية أو المالية
      final rawKind = '${p['kind'] ?? ''}'.trim();
      final rawType = '${p['type'] ?? ''}'.trim();
      final docKind = '${p['doc_kind'] ?? ''}'.trim();
      final entKind = '${row['entity_type'] ?? ''}'.trim().toLowerCase();
      if ((entKind == 'stockmove' || entKind == 'stock_move') && rawKind.isNotEmpty) {
        details.add(('نوع الحركة المخزنية', SyncOpEnricher.stockMoveKindLabel(rawKind)));
      } else if (rawType.isNotEmpty || rawKind.isNotEmpty) {
        details.add((
          'تصنيف العملية',
          SyncOpEnricher.txTypeLabel(
            rawType.isNotEmpty ? rawType : rawKind,
            docKind: docKind,
          ),
        ));
      }

      // الكمية والأسعار
      if (p['quantity'] != null) {
        details.add(('الكمية', '${p['quantity']}'));
      }
      final rawAmount = p['amount'] ?? p['total'] ?? p['net_total'] ?? p['price'] ?? p['sale_price'] ?? p['sell_price'];
      if (rawAmount != null) {
        final amt = double.tryParse('$rawAmount');
        final curr = '${p['currency'] ?? 'YER'}'.trim();
        if (amt != null) {
          details.add(('المبلغ / القيمة', '${Fmt.money(amt)} $curr'));
        }
      }

      // البيان أو الملاحظة
      final desc = '${p['description'] ?? p['note'] ?? p['notes'] ?? p['body'] ?? ''}'.trim();
      if (desc.isNotEmpty) {
        details.add(('البيان / التفاصيل', desc));
      }

      // مفتاح الإعداد إن كانت عملية إعدادات
      final settingKey = '${p['key'] ?? ''}'.trim();
      if (settingKey.isNotEmpty) {
        details.add(('مفتاح الإعداد', settingKey));
      }

      // عدد أصناف الفاتورة إن وجدت
      final items = p['items'] ?? p['lines'];
      if (items is List && items.isNotEmpty) {
        details.add(('عدد الأصناف', '${items.length} أصناف'));
      }
    }

    if (entityId.isNotEmpty) {
      details.add(('رقم السجل المرجعي', '#$entityId'));
    }
    return details;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final rawError = ((op['last_error'] as String?)?.trim().isNotEmpty == true)
        ? (op['last_error'] as String).trim()
        : (fallbackError?.trim() ?? '');
    final attempts = (op['attempts'] as int?) ?? 0;
    final status = (op['status'] as String?) ?? 'pending';
    final rawTarget = '${op['target'] ?? ''}'.trim();
    final targetLabel = switch (rawTarget.toLowerCase()) {
      'cloud' || '' => 'السحابة',
      'lan' => 'الشبكة المحلية',
      _ => rawTarget,
    };
    final nextTryIso = '${op['next_try_at'] ?? ''}'.trim();
    final nextTryDate =
        nextTryIso.isNotEmpty ? DateTime.tryParse(nextTryIso) : null;
    final nextTryLabel =
        nextTryDate != null ? Fmt.dateTime(nextTryDate.toLocal()) : '';
    final dateIso = (op['op_created_at'] ?? op['queued_at']) as String?;
    final date = dateIso != null ? DateTime.tryParse(dateIso) : null;
    final opDetails = _extractOperationDetails(op);

    final String reasonText;
    String? authErrorCode;
    if (rawError.isNotEmpty) {
      final mapped = ErrorLocalizationMapper.map(rawError);
      reasonText = mapped.arabicExplanation;
      final lowerRaw = rawError.toLowerCase();
      if (lowerRaw.contains('cloud-auth-failed') ||
          lowerRaw.contains('cloud-http-401') ||
          lowerRaw.contains('cloud-http-403') ||
          lowerRaw.contains('permission denied') ||
          lowerRaw.contains('unauthorized') ||
          lowerRaw.contains('forbidden') ||
          lowerRaw.contains('http 401') ||
          lowerRaw.contains('http 403')) {
        authErrorCode = rawError.length > 120
            ? '${rawError.substring(0, 117)}...'
            : rawError;
      }
    } else {
      final queueMeta = <String>[
        'الهدف: $targetLabel',
        'عدد المحاولات: $attempts',
        if (nextTryLabel.isNotEmpty) 'المحاولة القادمة: $nextTryLabel',
      ].join(' · ');
      if (attempts > 0) {
        reasonText =
            'تعذّر إرسال العملية بسبب انقطاع أو ضعف الاتصال. ($queueMeta)';
      } else {
        reasonText = 'بانتظار الإرسال التلقائي. ($queueMeta)';
      }
    }

    final statusBadgeText = switch (status) {
      'failed' => 'متعثرة (تتطلب معالجة)',
      'syncing' => 'قيد الإرسال حالياً',
      _ => 'معلقة في الطابور',
    };
    final statusBadgeColor = status == 'failed'
        ? AppColors.dangerOf(context)
        : (status == 'syncing'
            ? AppColors.infoOf(context)
            : AppColors.accentOf(context));

    return Container(
      padding: const EdgeInsets.all(13),
      decoration: BoxDecoration(
        color: isDark ? const Color(0xFF0F172A) : const Color(0xFFF8FAFC),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: status == 'failed'
              ? Colors.red.withValues(alpha: 0.4)
              : Colors.amber.withValues(alpha: 0.35),
          width: 1.2,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: opColor.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  opLabel,
                  style: TextStyle(
                    color: opColor,
                    fontWeight: FontWeight.bold,
                    fontSize: 11,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  entityLabel,
                  style: const TextStyle(
                    fontWeight: FontWeight.bold,
                    fontSize: 13.5,
                  ),
                ),
              ),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
                decoration: BoxDecoration(
                  color: statusBadgeColor.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  statusBadgeText,
                  style: TextStyle(
                    color: statusBadgeColor,
                    fontWeight: FontWeight.w700,
                    fontSize: 10.5,
                  ),
                ),
              ),
            ],
          ),
          if ('${op['__enriched_summary'] ?? ''}'.trim().isNotEmpty) ...[
            const SizedBox(height: 5),
            Text(
              '${op['__enriched_summary']}'.trim(),
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w700,
                color: AppColors.primaryOf(context),
              ),
            ),
          ],
          if (date != null) ...[
            const SizedBox(height: 4),
            Text(
              'وقت تسجيل العملية: ${Fmt.dateTime(date)}',
              style: TextStyle(
                fontSize: 11,
                color: AppColors.text3Of(context),
              ),
            ),
          ],
          if (opDetails.isNotEmpty) ...[
            const SizedBox(height: 8),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: isDark
                    ? Colors.white.withValues(alpha: 0.04)
                    : Colors.white,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: isDark ? Colors.white12 : Colors.grey.shade200,
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'ماهية العملية وتفاصيلها:',
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w800,
                      color: Color(0xFF0EA5E9),
                    ),
                  ),
                  const SizedBox(height: 4),
                  for (final item in opDetails)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '• ${item.$1}: ',
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w700,
                              color: isDark
                                  ? Colors.white70
                                  : Colors.grey.shade800,
                            ),
                          ),
                          Expanded(
                            child: Text(
                              item.$2,
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w600,
                                color: isDark ? Colors.white : Colors.black87,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 8),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: status == 'failed'
                  ? Colors.red.withValues(alpha: 0.08)
                  : Colors.amber.withValues(alpha: 0.08),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  status == 'failed'
                      ? Icons.error_outline
                      : Icons.hourglass_top_outlined,
                  size: 17,
                  color: status == 'failed'
                      ? AppColors.dangerOf(context)
                      : AppColors.accentOf(context),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'سبب التعليق بالتفصيل:',
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w800,
                          color: status == 'failed'
                              ? AppColors.dangerOf(context)
                              : (isDark
                                  ? AppColors.dAccent
                                  : Colors.amber.shade900),
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        reasonText,
                        style: TextStyle(
                          fontSize: 12,
                          color: isDark ? Colors.white70 : Colors.black87,
                          height: 1.4,
                        ),
                      ),
                      if (authErrorCode != null && authErrorCode.isNotEmpty) ...[
                        const SizedBox(height: 4),
                        Text(
                          'رمز الخطأ: $authErrorCode',
                          textDirection: TextDirection.ltr,
                          style: TextStyle(
                            fontSize: 10.5,
                            fontWeight: FontWeight.w700,
                            color: AppColors.dangerOf(context),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),
          if (attempts > 0) ...[
            const SizedBox(height: 6),
            Text(
              'عدد محاولات الإرسال: $attempts',
              style: TextStyle(
                fontSize: 11,
                color: AppColors.text3Of(context),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
