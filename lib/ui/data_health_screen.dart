// شاشة «فحص صحة البيانات» (المرحلة 5 — للمالك/المدير فقط، قراءة فقط 100%).
//
// تعرض تشخيصاً فورياً بدون أي كتابة أو قفل على SQLite:
// - المطابقة الثلاثية للمخزون لكل (صنف + مخزن) مع فصل «رصيد تأسيسي بلا دفتر حركات».
// - مطابقة أرصدة الصناديق والحركات اليتيمة.
// - عدد المخازن النشطة وتنبيه فوري عند تكرار المخزن الرئيسي.
// - حالة المزامنة (pending/syncing)، تفاصيل الحجر الصحي، وضع البروتوكول، وجاهزية الأجهزة.
// - أدوات المالك الاختيارية الصريحة (تأسيس قيود الافتتاحي المفقودة + تبديل البروتوكول للمنشأة).
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/app_version.dart';
import '../core/format.dart';
import '../core/theme.dart';
import '../data/providers.dart';
import '../data/services/cashbox_ledger_service.dart';
import '../data/services/data_health_service.dart';
import '../data/services/inventory_ledger_service.dart';
import '../data/services/opening_ledger_backfill_service.dart';
import '../data/services/inventory_health_repair_service.dart';
import '../data/services/sync_orchestration_service.dart';
import '../data/sync/quarantine_presenter.dart';
import '../data/sync/sync_quarantine.dart';
import 'dialogs/cashbox_recovery_dialog.dart';
import 'dialogs/inventory_reconcile_dialog.dart';
import 'dialogs/sync_resolution_dialog.dart';
import 'widgets.dart' show showSnack;
import '../core/l10n.dart';

/// شاشة فحص صحة البيانات (قراءة فقط 100% للفحص — متاحة للمالك/المدير فقط).
class DataHealthScreen extends ConsumerStatefulWidget {
  const DataHealthScreen({super.key});

  @override
  ConsumerState<DataHealthScreen> createState() => _DataHealthScreenState();
}

class _DataHealthScreenState extends ConsumerState<DataHealthScreen> {
  final ScrollController _scrollController = ScrollController();
  ProviderSubscription<AsyncValue<String>>? _wsModeSub;
  ProviderSubscription<AsyncValue<bool>>? _isOwnerSub;

  DataHealthReport? _report;
  bool _loading = false;
  bool _initialLoadTriggered = false;
  bool _showBaselineWithoutLedger = false;
  bool _quarantineExpanded = false;
  bool _backfilling = false;
  bool _repairing = false;
  bool _archivingOrphans = false;
  bool _recoveringCashbox = false;
  bool _baseliningTruth = false;
  bool _cashboxExpanded = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _wsModeSub = ref.listenManual<AsyncValue<String>>(
      workspaceModeProvider,
      (_, __) => _scheduleAuthorizedLoadIfReady(),
      fireImmediately: true,
    );
    _isOwnerSub = ref.listenManual<AsyncValue<bool>>(
      isOwnerProvider,
      (_, __) => _scheduleAuthorizedLoadIfReady(),
    );
  }

  @override
  void dispose() {
    _wsModeSub?.close();
    _isOwnerSub?.close();
    _scrollController.dispose();
    super.dispose();
  }

  void _scheduleAuthorizedLoadIfReady() {
    if (_initialLoadTriggered || !mounted) return;
    final wsModeAsync = ref.read(workspaceModeProvider);
    final wsOwnerAsync = ref.read(isOwnerProvider);
    final roleResolving =
        (!wsModeAsync.hasValue && wsModeAsync.isLoading) ||
        (!wsOwnerAsync.hasValue && wsOwnerAsync.isLoading);
    if (roleResolving) return;

    final wsMode = wsModeAsync.valueOrNull ?? 'standalone';
    final wsOwner = wsOwnerAsync.valueOrNull ?? false;
    final canView = wsMode == 'standalone' || wsOwner;
    if (!canView) return;

    _initialLoadTriggered = true;
    _loading = true;
    Future<void>.microtask(() {
      if (mounted) _load();
    });
  }

  Future<void> _load() async {
    if (mounted) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final repo = ref.read(repoProvider);
      final report = await DataHealthService.inspectRepo(repo);
      if (!mounted) return;
      setState(() {
        _report = report;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '$e';
        _loading = false;
      });
    }
  }

  static String _fmtQty(double v) {
    if (!v.isFinite) return 'غير صالح';
    if ((v - v.roundToDouble()).abs() < 0.0001) {
      return v.round().toString();
    }
    return v.toStringAsFixed(2);
  }

  static String _fmtMoney(double v) {
    if (!v.isFinite) return 'غير صالح';
    return Fmt.money(v, 2);
  }

  static String _fmtTime(DateTime dt) {
    final h = dt.hour.toString().padLeft(2, '0');
    final m = dt.minute.toString().padLeft(2, '0');
    final s = dt.second.toString().padLeft(2, '0');
    return '$h:$m:$s';
  }

  static String _fmtIsoShort(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return 'غير محدد';
    final parsed = DateTime.tryParse(trimmed);
    if (parsed == null) return trimmed;
    final local = parsed.toLocal();
    final y = local.year.toString().padLeft(4, '0');
    final mo = local.month.toString().padLeft(2, '0');
    final d = local.day.toString().padLeft(2, '0');
    final h = local.hour.toString().padLeft(2, '0');
    final mi = local.minute.toString().padLeft(2, '0');
    return '$y-$mo-$d $h:$mi';
  }

  static String _entityLabel(String kind) {
    switch (kind) {
      case 'account':
        return 'حساب (عميل/مورد)';
      case 'tx':
      case 'transaction':
        return 'فاتورة / حركة مالية';
      case 'item':
        return 'صنف';
      case 'items':
        return 'إجمالي الصنف';
      case 'stock_move':
      case 'stock_moves':
      case 'stockMove':
        return 'دفتر الحركات';
      case 'warehouse_stocks':
      case 'warehouseStock':
        return 'رصيد المخزن';
      case 'warehouse':
      case 'warehouses':
        return 'مخزن';
      case 'warehouse_transfer':
      case 'warehouse_transfers':
      case 'warehouseTransfer':
        return 'تحويل مخزني';
      case 'devices':
        return 'الأجهزة';
      case 'voucher':
        return 'سند مالي';
      case 'cashbox':
      case 'cashboxes':
        return 'صندوق / خزينة';
      case 'cashbox_move':
      case 'cashbox_moves':
      case 'cashboxMove':
      case 'cashbox_tx':
        return 'حركة صندوق';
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

  static String _opLabel(String op) {
    switch (op) {
      case 'create':
        return 'إضافة';
      case 'update':
        return 'تعديل';
      case 'delete_':
      case 'delete':
        return 'حذف';
      case 'restore':
        return 'استعادة';
      default:
        return op.trim().isEmpty ? 'تحديث' : op.trim();
    }
  }

  static String _platformLabel(String raw) {
    switch (raw.trim().toLowerCase()) {
      case 'android':
        return 'أندرويد';
      case 'windows':
        return 'ويندوز';
      case 'ios':
        return 'آيفون';
      case 'macos':
        return 'ماك';
      case 'linux':
        return 'لينكس';
      default:
        return raw.trim();
    }
  }

  Future<void> _openSyncResolution() async {
    await SyncResolutionDialog.show(context);
    if (!mounted) return;
    await _load();
  }

  Future<void> _runOpeningBackfillDialog(BuildContext context) async {
    if (_backfilling) return;
    final repo = ref.read(repoProvider);
    if (ref.read(isVisitModeProvider) || repo.isVisitMode) {
      showSnack(
        context,
        'وضع الزيارة للمعاينة فقط — أنهِ الزيارة قبل التأسيس.',
        error: true,
      );
      return;
    }

    setState(() => _backfilling = true);
    try {
      final preview = await OpeningLedgerBackfillService.previewRepo(repo);
      if (!context.mounted) return;

      if (!preview.hasSingleDefaultWarehouse) {
        await showDialog<void>(
          context: context,
          builder: (ctx) => Directionality(
            textDirection: ctx.l10n.textDirection,
            child: AlertDialog(
              title: Text(context.tr('تعذّر بدء التأسيس')),
              content: Text(
                'يتطلب تأسيس قيود الرصيد الافتتاحي وجود مخزن رئيسي واحد فقط '
                '(الحالي: ${preview.defaultWarehousesCount}). وحّد المخزن الرئيسي أولاً.',
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(ctx).pop(),
                  child: Text(context.tr('إغلاق')),
                ),
              ],
            ),
          ),
        );
        return;
      }

      if (preview.candidates.isEmpty) {
        showSnack(
          context,
          'لا توجد أصناف مؤهلة للتأسيس — الأرصدة التأسيسية تملك قيوداً بالفعل أو بها حركات.',
        );
        return;
      }

      final confirmed = await showDialog<bool>(
        context: context,
        builder: (ctx) => Directionality(
          textDirection: ctx.l10n.textDirection,
          child: AlertDialog(
            title: Text(
              'معاينة تأسيس القيود الافتتاحية (${preview.candidates.length} صنف)',
            ),
            content: SizedBox(
              width: double.maxFinite,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Text(
                    'ستُنشئ هذه الأداة قيد رصيد افتتاحي لكل صنف أدناه دون تعديل '
                    'رصيد المخزن أو إجمالي الصنف، وبعد حفظ لقطة أمان مسبقة تلقائياً.',
                    style: TextStyle(fontSize: 12.5, height: 1.5),
                  ),
                  if (!preview.allPeersUnderstandOpeningFlag) ...[
                    const SizedBox(height: 8),
                    Container(
                      padding: const EdgeInsets.all(8),
                      decoration: BoxDecoration(
                        color: const Color(0xFFFFFBEB),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: const Color(0xFFF59E0B)),
                      ),
                      child: const Text(
                        'ملاحظة توافق: يوجد جهاز شريك قديم (< 3.99.11)، لذا سيُحفظ '
                        'القيد محلياً فقط دون دفعه للسحابة حتى لا تتضاعف الكمية لديه.',
                        style: TextStyle(fontSize: 11.5, height: 1.4),
                      ),
                    ),
                  ],
                  const SizedBox(height: 10),
                  Flexible(
                    child: ListView.separated(
                      shrinkWrap: true,
                      itemCount: preview.candidates.length,
                      separatorBuilder: (_, __) => const Divider(height: 8),
                      itemBuilder: (_, idx) {
                        final c = preview.candidates[idx];
                        return Row(
                          children: [
                            Expanded(
                              child: Text(
                                '${c.itemName} (${c.warehouseName})',
                                style: const TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                            Text(
                              c.isMissingHistoricalOpening
                                  ? 'افتتاحي: ${_fmtQty(c.quantity)}'
                                  : _fmtQty(c.quantity),
                              style: const TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                          ],
                        );
                      },
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(false),
                child: Text(context.tr('إلغاء')),
              ),
              FilledButton.icon(
                onPressed: () => Navigator.of(ctx).pop(true),
                icon: const Icon(Icons.playlist_add_check_rounded, size: 18),
                label: Text(context.tr('تأكيد وإنشاء القيود دون تغيير الرصيد')),
              ),
            ],
          ),
        ),
      );

      if (confirmed != true || !context.mounted) return;

      final res = await OpeningLedgerBackfillService.executeBackfill(
        repo,
        ownerConfirmed: true,
      );
      if (res.syncedToPeers) {
        try {
          ref.read(syncEngineProvider).notifyNewOperation();
        } catch (_) {}
      }
      if (!context.mounted) return;
      bump(ref);
      await _load();
      if (!context.mounted) return;
      showSnack(
        context,
        'تم تأسيس ${res.createdCount} قيد رصيد افتتاحي بأمان دون تغيير أي رصيد.',
      );
    } catch (e) {
      if (!context.mounted) return;
      showSnack(context, 'تعذّر تنفيذ التأسيس: $e', error: true);
    } finally {
      if (mounted) setState(() => _backfilling = false);
    }
  }

  Future<void> _runHealthRepairDialog(BuildContext context) async {
    final repo = ref.read(repoProvider);
    if (repo.isVisitMode) {
      showSnack(
        context,
        'وضع الزيارة للمعاينة فقط — أنهِ الزيارة قبل الإصلاح.',
        error: true,
      );
      return;
    }
    setState(() => _repairing = true);
    try {
      final preview = await InventoryHealthRepairService.previewRepo(repo);
      if (!context.mounted) return;
      if (!preview.hasWork) {
        showSnack(
          context,
          'لا توجد قيود افتتاحي مكررة أو حركات بلا مخزن تحتاج إصلاحاً.',
        );
        return;
      }
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (ctx) => Directionality(
          textDirection: ctx.l10n.textDirection,
          child: AlertDialog(
            title: Text(context.tr('إصلاح دفتر المخزون بأمان')),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Text(
                  'ستحفظ الأداة لقطة أمان مسبقة تلقائياً، ولن تغيّر أي رصيد في الأصناف أو المخازن:',
                  style: TextStyle(fontSize: 12.5, height: 1.5),
                ),
                const SizedBox(height: 10),
                if (preview.duplicateOpeningCount > 0)
                  Text(
                    '• إلغاء وتنظيف ${preview.duplicateOpeningCount} قيد رصيد افتتاحي مكرر.',
                    style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700),
                  ),
                if (preview.orphanWarehouseCount > 0)
                  Text(
                    '• ربط ${preview.orphanWarehouseCount} حركة قديمة بلا مخزن بالمخزن الرئيسي (${preview.defaultWarehouseName}).',
                    style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700),
                  ),
                if (!preview.hasSingleDefaultWarehouse &&
                    preview.orphanWarehouseMoveIds.isNotEmpty)
                  const Padding(
                    padding: EdgeInsets.only(top: 6),
                    child: Text(
                      '• ملاحظة: لن تُربط الحركات بلا مخزن تلقائياً لأن عدد المخازن الرئيسية النشطة ليس واحداً.',
                      style: TextStyle(fontSize: 11.5, height: 1.4),
                    ),
                  ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(false),
                child: Text(context.tr('إلغاء')),
              ),
              FilledButton.icon(
                onPressed: () => Navigator.of(ctx).pop(true),
                icon: const Icon(Icons.cleaning_services_rounded, size: 18),
                label: Text(context.tr('تأكيد الإصلاح دون تغيير الأرصدة')),
              ),
            ],
          ),
        ),
      );
      if (confirmed != true || !context.mounted) return;
      final res = await InventoryHealthRepairService.executeRepair(
        repo,
        ownerConfirmed: true,
      );
      if (!context.mounted) return;
      bump(ref);
      await _load();
      if (!context.mounted) return;
      showSnack(
        context,
        'تم استبعاد ${res.softDeletedDuplicateOpenings} قيد مكرر وربط ${res.assignedWarehouseMoves} حركة بالمخزن الرئيسي دون تغيير الأرصدة.',
      );
    } catch (e) {
      if (!context.mounted) return;
      showSnack(context, 'تعذّر تنفيذ الإصلاح: $e', error: true);
    } finally {
      if (mounted) setState(() => _repairing = false);
    }
  }

  Future<void> _archiveOrphanMovesDialog(
    BuildContext context,
    List<InventoryPairHealthCheck> orphanPairs,
  ) async {
    if (_archivingOrphans || orphanPairs.isEmpty) return;
    final repo = ref.read(repoProvider);
    if (ref.read(isVisitModeProvider) || repo.isVisitMode) {
      showSnack(
        context,
        'وضع الزيارة للمعاينة فقط — أنهِ الزيارة قبل الأرشفة.',
        error: true,
      );
      return;
    }
    final orphanItemIds =
        orphanPairs.map((p) => p.itemId).toSet().toList(growable: false);
    final totalMoves = orphanPairs.fold<int>(
      0,
      (acc, p) => acc + p.orphanMovesCount,
    );
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => Directionality(
        textDirection: ctx.l10n.textDirection,
        child: AlertDialog(
          title: Text(ctx.tr('أرشفة الحركات اليتيمة')),
          content: Text(
            'سيتم أخذ لقطة أمان مسبقة ثم تنفيذ حذف ناعم (deleted_at) لعدد '
            '$totalMoves حركة تتبع ${orphanItemIds.length} صنفاً محذوفاً/مفقوداً '
            'دون المساس بأي رصيد نشط.',
            style: const TextStyle(fontSize: 13, height: 1.5),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: Text(ctx.tr('إلغاء')),
            ),
            FilledButton.icon(
              onPressed: () => Navigator.of(ctx).pop(true),
              icon: const Icon(Icons.archive_outlined, size: 18),
              label: Text(ctx.tr('تأكيد الأرشفة')),
            ),
          ],
        ),
      ),
    );
    if (confirmed != true || !context.mounted) return;
    setState(() => _archivingOrphans = true);
    try {
      final archived = await repo.softDeleteOrphanStockMoves(
        orphanItemIds,
        createSafetySnapshot: true,
      );
      if (!context.mounted) return;
      bump(ref);
      await _load();
      if (!context.mounted) return;
      showSnack(
        context,
        'تمت أرشفة $archived حركة يتيمة بأمان دون تغيير أي رصيد.',
      );
    } catch (e) {
      if (!context.mounted) return;
      showSnack(context, 'تعذّرت الأرشفة: $e', error: true);
    } finally {
      if (mounted) setState(() => _archivingOrphans = false);
    }
  }

  Future<void> _runBaselineTruthDialog(BuildContext context) async {
    if (_baseliningTruth) return;
    final repo = ref.read(repoProvider);
    if (ref.read(isVisitModeProvider) || repo.isVisitMode) {
      showSnack(
        context,
        'وضع الزيارة للمعاينة فقط — أنهِ الزيارة قبل الاعتماد.',
        error: true,
      );
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => Directionality(
        textDirection: ctx.l10n.textDirection,
        child: AlertDialog(
          title: Text(context.tr('اعتماد الرصيد الحالي كحقيقة')),
          content: const Text(
            'سيتم أخذ لقطة أمان مسبقة ثم توثيق أرصدة الأصناف الحالية كخط أساس رسمي '
            'في دفتر الحركات دون تعديل الكميات الظاهرة.',
            style: TextStyle(fontSize: 13, height: 1.5),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: Text(context.tr('إلغاء')),
            ),
            FilledButton.icon(
              onPressed: () => Navigator.of(ctx).pop(true),
              icon: const Icon(Icons.verified_outlined, size: 18),
              label: Text(context.tr('اعتماد')),
            ),
          ],
        ),
      ),
    );
    if (confirmed != true || !context.mounted) return;
    setState(() => _baseliningTruth = true);
    try {
      final count = await repo.baselineCurrentInventoryAsTruth(
        createSafetySnapshot: true,
      );
      if (!context.mounted) return;
      bump(ref);
      await _load();
      if (!context.mounted) return;
      showSnack(
        context,
        count > 0
            ? 'تم اعتماد الرصيد الحالي كخط أساس لـ $count صنفاً.'
            : 'لا توجد فروقات تحتاج اعتماد خط أساس.',
      );
    } catch (e) {
      if (!context.mounted) return;
      showSnack(context, 'تعذّر اعتماد خط الأساس: $e', error: true);
    } finally {
      if (mounted) setState(() => _baseliningTruth = false);
    }
  }

  Future<void> _runReconcileDialog(BuildContext context) async {
    final repo = ref.read(repoProvider);
    if (ref.read(isVisitModeProvider) || repo.isVisitMode) {
      showSnack(
        context,
        'وضع الزيارة للمعاينة فقط — أنهِ الزيارة قبل التصحيح.',
        error: true,
      );
      return;
    }
    try {
      final isOwner = await repo.isWorkspaceOwner();
      final preview = await repo.previewInventoryReconciliation();
      if (!context.mounted) return;
      if (preview.isEmpty) {
        showSnack(context, 'لا توجد فروقات قابلة للتصحيح حالياً.');
        return;
      }
      var baselined = 0;
      final selectedIds = await InventoryReconcileDialog.show(
        context,
        preview: preview,
        isOwner: isOwner,
        onBaselineCurrentInventory: isOwner
            ? () async {
                baselined = await repo.baselineCurrentInventoryAsTruth(
                  createSafetySnapshot: true,
                );
              }
            : null,
      );
      if (baselined > 0) {
        if (!context.mounted) return;
        bump(ref);
        await _load();
        if (!context.mounted) return;
        showSnack(context, 'تم اعتماد خط الأساس لـ $baselined صنفاً.');
        return;
      }
      if (selectedIds == null || selectedIds.isEmpty || !isOwner) return;
      final fixed = await repo.reconcileInventory(
        pushToCloud: true,
        managerApproved: true,
        createSafetySnapshot: true,
        selectedItemIds: selectedIds,
      );
      if (!context.mounted) return;
      bump(ref);
      await _load();
      if (!context.mounted) return;
      showSnack(context, 'تم تصحيح $fixed صنفاً بنجاح.');
    } catch (e) {
      if (!context.mounted) return;
      showSnack(context, 'تعذّر التصحيح: $e', error: true);
    }
  }

  Future<void> _showItemMovesSheet(
    BuildContext context,
    InventoryPairHealthCheck p,
  ) async {
    final repo = ref.read(repoProvider);
    final moves = await repo.stockMovesForHealthAudit(p.itemId);
    if (!context.mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => Directionality(
        textDirection: ctx.l10n.textDirection,
        child: SafeArea(
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.of(ctx).size.height * 0.72,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        p.itemName,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 14.5,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        'رقم الصنف: #${p.itemId} · ${p.warehouseName} · ${moves.length} حركة',
                        style: TextStyle(
                          fontSize: 11.5,
                          color: AppColors.of(
                            ctx,
                            AppColors.text2,
                            AppColors.dText2,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const Divider(height: 1),
                if (moves.isEmpty)
                  Padding(
                    padding: const EdgeInsets.all(24),
                    child: Center(
                      child: Text(ctx.tr('لا توجد حركات مسجلة لهذا الصنف في الدفتر.')),
                    ),
                  )
                else
                  Flexible(
                    child: ListView.separated(
                      shrinkWrap: true,
                      padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
                      itemCount: moves.length,
                      separatorBuilder: (_, __) => const Divider(height: 1),
                      itemBuilder: (_, i) {
                        final m = moves[i];
                        final qty = ((m['quantity'] as num?) ?? 0).toDouble();
                        final kind = '${m['kind'] ?? ''}'.trim();
                        final date = '${m['date'] ?? m['created_at'] ?? ''}'.trim();
                        final notes = '${m['notes'] ?? ''}'.trim();
                        return ListTile(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          title: Text(
                            '$kind · الكمية: ${_fmtQty(qty)}',
                            style: const TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          subtitle: Text(
                            [
                              if (date.isNotEmpty) _fmtIsoShort(date),
                              if (notes.isNotEmpty) notes,
                            ].join(' · '),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 11.5),
                          ),
                          trailing: Text(
                            '#${m['id'] ?? ''}',
                            style: const TextStyle(fontSize: 10.5),
                          ),
                        );
                      },
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final wsModeAsync = ref.watch(workspaceModeProvider);
    final wsOwnerAsync = ref.watch(isOwnerProvider);
    final isVisit = ref.watch(isVisitModeProvider);
    final roleResolving =
        (!wsModeAsync.hasValue && wsModeAsync.isLoading) ||
        (!wsOwnerAsync.hasValue && wsOwnerAsync.isLoading);
    final wsMode = wsModeAsync.valueOrNull ?? 'standalone';
    final wsOwner = wsOwnerAsync.valueOrNull ?? false;
    final canView = wsMode == 'standalone' || wsOwner;

    return Scaffold(
      appBar: AppBar(
        title: Text(context.tr('فحص صحة البيانات')),
        actions: [
          if (!roleResolving && canView)
            IconButton(
              tooltip: context.tr('تحديث الفحص'),
              icon: _loading
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.refresh_rounded),
              onPressed: _loading ? null : _load,
            ),
        ],
      ),
      body: roleResolving
          ? const Center(child: CircularProgressIndicator())
          : !canView
              ? _buildRestricted(context)
              : (_loading && _report == null) || (_report == null && _error == null)
                  ? const Center(child: CircularProgressIndicator())
                  : _error != null && _report == null
                      ? _buildError(context, _error!)
                      : _buildContent(
                          context,
                          _report!,
                          isOwnerOrStandalone: canView,
                          isVisitMode: isVisit,
                        ),
    );
  }

  Widget _buildRestricted(BuildContext context) {
    final danger = AppColors.of(context, AppColors.danger, AppColors.dDanger);
    final text2 = AppColors.of(context, AppColors.text2, AppColors.dText2);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Card(
          child: Padding(
            padding: const EdgeInsets.all(20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.lock_outline_rounded, size: 44, color: danger),
                const SizedBox(height: 12),
                const Text(
                  'مخصص للمالك أو مدير المنشأة فقط',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 8),
                Text(
                  'لوحة فحص صحة البيانات وجاهزية البروتوكول متاحة فقط لصاحب المنشأة '
                  'أو الجهاز الرئيسي المستقل.',
                  style: TextStyle(fontSize: 13, height: 1.5, color: text2),
                  textAlign: TextAlign.center,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildError(BuildContext context, String error) {
    final danger = AppColors.of(context, AppColors.danger, AppColors.dDanger);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Card(
          child: Padding(
            padding: const EdgeInsets.all(20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.error_outline_rounded, size: 44, color: danger),
                const SizedBox(height: 12),
                const Text(
                  'تعذّر إتمام فحص صحة البيانات',
                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 8),
                Text(
                  error,
                  style: const TextStyle(fontSize: 12.5, height: 1.45),
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 16),
                FilledButton.icon(
                  onPressed: _load,
                  icon: const Icon(Icons.refresh_rounded, size: 18),
                  label: Text(context.tr('إعادة المحاولة')),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildContent(
    BuildContext context,
    DataHealthReport report, {
    required bool isOwnerOrStandalone,
    required bool isVisitMode,
  }) {
    final green = AppColors.of(context, AppColors.green, AppColors.dGreen);
    final greenSoft =
        AppColors.of(context, AppColors.greenSoft, AppColors.dGreenSoft);
    final danger = AppColors.of(context, AppColors.danger, AppColors.dDanger);
    final dangerSoft =
        AppColors.of(context, AppColors.dangerSoft, AppColors.dDangerSoft);
    final accent = AppColors.of(context, AppColors.accent, AppColors.dAccent);
    final accentSoft =
        AppColors.of(context, AppColors.accentSoft, AppColors.dAccentSoft);
    final primary =
        AppColors.of(context, AppColors.primary, AppColors.dPrimary);
    final primarySoft =
        AppColors.of(context, AppColors.primarySoft, AppColors.dPrimarySoft);
    final text2 = AppColors.of(context, AppColors.text2, AppColors.dText2);

    final healthy = report.isHealthy;
    final totalQuarantine =
        report.sync.quarantineCount + report.sync.quarantineFailedManualCount;
    final groupedAll =
        QuarantinePresenter.groupEntries(report.sync.quarantineEntries);
    final securityBlockedTotal = groupedAll
        .where((g) => g.isSecurityRejected)
        .fold<int>(0, (acc, g) => acc + g.count);
    final onlySecurityBlocked = totalQuarantine > 0 &&
        groupedAll.isNotEmpty &&
        securityBlockedTotal >= totalQuarantine;
    final isSecurityNoticeOnly =
        !healthy && !report.hasDataIntegrityIssues && onlySecurityBlocked;
    final bannerColor = healthy
        ? green
        : isSecurityNoticeOnly
            ? primary
            : danger;
    final bannerBg = healthy
        ? greenSoft
        : isSecurityNoticeOnly
            ? primarySoft
            : dangerSoft;

    return RefreshIndicator(
      onRefresh: _load,
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 960),
          child: ListView(
            key: const PageStorageKey<String>('data_health_list'),
            controller: _scrollController,
            physics: const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 36),
            children: [
              // 1. شريط الحالة العامة وشارة القراءة فقط
              Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: bannerBg,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: bannerColor.withValues(alpha: 0.35)),
                ),
                child: Row(
                  children: [
                    Icon(
                      healthy
                          ? Icons.verified_rounded
                          : isSecurityNoticeOnly
                              ? Icons.verified_user_rounded
                              : Icons.warning_amber_rounded,
                      color: bannerColor,
                      size: 32,
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            healthy
                                ? 'سلامة البيانات مطابقة 100%'
                                : isSecurityNoticeOnly
                                    ? 'بياناتك وأرصدتك سليمة 100% — تم حجب $totalQuarantine طلب غير مخوّل'
                                    : 'توجد ${report.totalIssuesCount} ملاحظة تستوجب المراجعة',
                            style: TextStyle(
                              fontSize: 15.5,
                              fontWeight: FontWeight.w800,
                              color: bannerColor,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            isSecurityNoticeOnly
                                ? 'لا يوجد خلل أو انهيار في التطبيق؛ قام النظام بحماية حسابك تلقائياً. '
                                    'قراءة فقط 100% — صفر تعديل على قاعدة البيانات · '
                                    'آخر فحص: ${_fmtTime(report.checkedAt)} · '
                                    'المساحة: ${report.workspaceId}'
                                : 'قراءة فقط 100% — صفر تعديل على قاعدة البيانات · '
                                    'آخر فحص: ${_fmtTime(report.checkedAt)} · '
                                    'المساحة: ${report.workspaceId}',
                            style: TextStyle(
                              fontSize: 11.5,
                              color: text2,
                              height: 1.4,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),

              // 2. تنبيه عند غياب مخزن رئيسي أو تكراره فقط
              if (report.inventory.defaultWarehousesCount != 1) ...[
                const SizedBox(height: 12),
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: dangerSoft,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: danger),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(Icons.report_rounded, color: danger, size: 22),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          report.inventory.defaultWarehousesCount == 0
                              ? 'تنبيه فوري: لا يوجد مخزن رئيسي افتراضي محدد حالياً.'
                              : 'تنبيه فوري: تم رصد ${report.inventory.defaultWarehousesCount} مخازن رئيسية نشطة — يجب وجود مخزن رئيسي واحد فقط.',
                          style: TextStyle(
                            color: danger,
                            fontSize: 12.5,
                            fontWeight: FontWeight.w700,
                            height: 1.4,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],

              const SizedBox(height: 14),

              // 3. مؤشرات سريعة (KPI)
              Wrap(
                spacing: 10,
                runSpacing: 10,
                children: [
                  _KpiCard(
                    title: 'مخزون مطابق',
                    value: '${report.inventory.matchedPairsCount}',
                    icon: Icons.inventory_2_outlined,
                    color: green,
                    bg: greenSoft,
                  ),
                  _KpiCard(
                    title: 'مخزون مختلف',
                    value: '${report.inventory.mismatchedPairsCount}',
                    icon: Icons.difference_outlined,
                    color: report.inventory.mismatchedPairsCount == 0
                        ? green
                        : danger,
                    bg: report.inventory.mismatchedPairsCount == 0
                        ? greenSoft
                        : dangerSoft,
                  ),
                  if (report.inventory.baselineWithoutLedgerCount > 0)
                    _KpiCard(
                      title: 'رصيد تأسيسي بلا دفتر حركات',
                      value: '${report.inventory.baselineWithoutLedgerCount}',
                      icon: Icons.inventory_outlined,
                      color: primary,
                      bg: primarySoft,
                    ),
                  if (report.inventory.missingHistoricalOpeningCount > 0)
                    _KpiCard(
                      title: 'رصيد متطابق ينقصه قيد افتتاحي',
                      value: '${report.inventory.missingHistoricalOpeningCount}',
                      icon: Icons.playlist_add_outlined,
                      color: primary,
                      bg: primarySoft,
                    ),
                  _KpiCard(
                    title: 'الصناديق',
                    value:
                        '${report.cashboxes.matchedCount} من ${report.cashboxes.cashboxesChecked}',
                    icon: Icons.account_balance_wallet_outlined,
                    color: report.cashboxes.isValid ? green : danger,
                    bg: report.cashboxes.isValid ? greenSoft : dangerSoft,
                  ),
                  _KpiCard(
                    title: 'معلّقة للرفع',
                    value: '${report.sync.totalInFlightCount}',
                    icon: Icons.cloud_upload_outlined,
                    color:
                        report.sync.totalInFlightCount == 0 ? green : accent,
                    bg: report.sync.totalInFlightCount == 0
                        ? greenSoft
                        : accentSoft,
                  ),
                  _KpiCard(
                    title: onlySecurityBlocked ? 'تنبيهات الحماية' : 'الحجر الصحي',
                    value: '$totalQuarantine',
                    icon: Icons.health_and_safety_outlined,
                    color: totalQuarantine == 0
                        ? green
                        : onlySecurityBlocked
                            ? primary
                            : danger,
                    bg: totalQuarantine == 0
                        ? greenSoft
                        : onlySecurityBlocked
                            ? primarySoft
                            : dangerSoft,
                  ),
                ],
              ),

              const SizedBox(height: 18),

              // 4. المطابقة الثلاثية للمخزون
              _buildInventorySection(
                context,
                report.inventory,
                isOwnerOrStandalone: isOwnerOrStandalone,
                isVisitMode: isVisitMode,
              ),

              const SizedBox(height: 14),

              // 5. الصناديق والخزائن
              _buildCashboxSection(context, report.cashboxes),

              const SizedBox(height: 14),

              // 7. المزامنة والبروتوكول وجاهزية الأجهزة
              _buildSyncSection(context, report.sync),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildInventorySection(
    BuildContext context,
    InventoryDetailedHealthReport inv, {
    required bool isOwnerOrStandalone,
    required bool isVisitMode,
  }) {
    final green = AppColors.of(context, AppColors.green, AppColors.dGreen);
    final danger = AppColors.of(context, AppColors.danger, AppColors.dDanger);
    final accent = AppColors.of(context, AppColors.accent, AppColors.dAccent);
    final accentSoft =
        AppColors.of(context, AppColors.accentSoft, AppColors.dAccentSoft);
    final primary =
        AppColors.of(context, AppColors.primary, AppColors.dPrimary);
    final primarySoft =
        AppColors.of(context, AppColors.primarySoft, AppColors.dPrimarySoft);
    final dangerSoft =
        AppColors.of(context, AppColors.dangerSoft, AppColors.dDangerSoft);
    final text2 = AppColors.of(context, AppColors.text2, AppColors.dText2);

    final orphanPairs = inv.orphanPairs;
    final ledgerMismatchPairs = inv.ledgerVsBalancedMismatchPairs;
    final criticalPairs = inv.criticalWarehouseVsItemPairs;
    final baselinePairs = inv.pendingOpeningBackfillPairs;
    final hasAnyIssue = orphanPairs.isNotEmpty ||
        ledgerMismatchPairs.isNotEmpty ||
        criticalPairs.isNotEmpty ||
        inv.valuationAnomaliesCount > 0;

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(
                  Icons.fact_check_outlined,
                  color: hasAnyIssue ? danger : green,
                  size: 20,
                ),
                const SizedBox(width: 8),
                const Expanded(
                  child: Text(
                    'صحة المخزون',
                    style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w800),
                  ),
                ),
                Text(
                  '${inv.itemsChecked} صنف · ${inv.matchedPairsCount} مطابق',
                  style: TextStyle(fontSize: 11.5, color: text2),
                ),
              ],
            ),
            if (isOwnerOrStandalone &&
                !isVisitMode &&
                (inv.duplicateOpeningsSkippedCount > 0 ||
                    (inv.missingWarehouseMovesCount > 0 &&
                        inv.defaultWarehousesCount == 1))) ...[
              const SizedBox(height: 8),
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: FilledButton.tonalIcon(
                  onPressed: _repairing
                      ? null
                      : () => _runHealthRepairDialog(context),
                  icon: _repairing
                      ? const SizedBox(
                          width: 15,
                          height: 15,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.cleaning_services_rounded, size: 17),
                  label: Text(
                    inv.duplicateOpeningsSkippedCount > 0 &&
                            inv.missingWarehouseMovesCount > 0 &&
                            inv.defaultWarehousesCount == 1
                        ? 'تنظيف الافتتاحي المكرر (${inv.duplicateOpeningsSkippedCount}) وربط الحركات (${inv.missingWarehouseMovesCount})'
                        : inv.duplicateOpeningsSkippedCount > 0
                            ? 'تنظيف الافتتاحي المكرر (${inv.duplicateOpeningsSkippedCount})'
                            : 'ربط الحركات بلا مخزن (${inv.missingWarehouseMovesCount})',
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
              ),
            ],
            if (!hasAnyIssue && baselinePairs.isEmpty) ...[
              const SizedBox(height: 8),
              Row(
                children: [
                  Icon(Icons.check_circle_rounded, color: green, size: 17),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      'جميع أرصدة المخزون متطابقة وسليمة.',
                      style: TextStyle(
                        fontSize: 12.5,
                        color: green,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
            ],
            if (orphanPairs.isNotEmpty) ...[
              const SizedBox(height: 10),
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: accentSoft,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: accent.withValues(alpha: 0.4)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Icon(Icons.link_off_rounded, color: accent, size: 18),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            '(أ) حركات يتيمة لأصناف محذوفة/مفقودة (${orphanPairs.length})',
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w800,
                              color: accent,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    for (final p in orphanPairs.take(40))
                      _pairRow(context, p, categoryTag: 'يتيم'),
                    if (isOwnerOrStandalone && !isVisitMode) ...[
                      const SizedBox(height: 4),
                      Align(
                        alignment: AlignmentDirectional.centerStart,
                        child: FilledButton.tonalIcon(
                          onPressed: _archivingOrphans
                              ? null
                              : () => _archiveOrphanMovesDialog(
                                    context,
                                    orphanPairs,
                                  ),
                          icon: _archivingOrphans
                              ? const SizedBox(
                                  width: 15,
                                  height: 15,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                )
                              : const Icon(Icons.archive_outlined, size: 17),
                          label: Text(
                            context.tr('حذف ناعم/أرشفة الحركات اليتيمة'),
                            style: const TextStyle(fontSize: 12),
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
            if (ledgerMismatchPairs.isNotEmpty) ...[
              const SizedBox(height: 10),
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: primarySoft,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: primary.withValues(alpha: 0.35)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Icon(
                          Icons.compare_arrows_rounded,
                          color: primary,
                          size: 18,
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            '(ب) اختلاف الدفتر عن الرصيد المتطابق (${ledgerMismatchPairs.length})',
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w800,
                              color: primary,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      children: [
                        TextButton.icon(
                          onPressed: () => setState(
                            () => _showBaselineWithoutLedger =
                                !_showBaselineWithoutLedger,
                          ),
                          icon: Icon(
                            _showBaselineWithoutLedger
                                ? Icons.expand_less_rounded
                                : Icons.expand_more_rounded,
                            size: 18,
                          ),
                          label: Text(
                            _showBaselineWithoutLedger
                                ? 'إخفاء القائمة'
                                : 'عرض (${ledgerMismatchPairs.length})',
                          ),
                        ),
                        if (isOwnerOrStandalone && !isVisitMode) ...[
                          FilledButton.tonalIcon(
                            onPressed: _baseliningTruth
                                ? null
                                : () => _runBaselineTruthDialog(context),
                            icon: const Icon(Icons.verified_outlined, size: 17),
                            label: Text(
                              context.tr('اعتماد الرصيد الحالي كحقيقة'),
                              style: const TextStyle(fontSize: 12),
                            ),
                          ),
                          OutlinedButton.icon(
                            onPressed: () => _runReconcileDialog(context),
                            icon: const Icon(Icons.tune_rounded, size: 17),
                            label: Text(
                              context.tr('تصحيح / جرد'),
                              style: const TextStyle(fontSize: 12),
                            ),
                          ),
                          if (baselinePairs.isNotEmpty)
                            OutlinedButton.icon(
                              onPressed:
                                  _backfilling || inv.hasDuplicateMainWarehouse
                                      ? null
                                      : () => _runOpeningBackfillDialog(context),
                              icon: const Icon(
                                Icons.playlist_add_check_rounded,
                                size: 17,
                              ),
                              label: Text(
                                context.tr('تأسيس الافتتاحي المفقود'),
                                style: const TextStyle(fontSize: 12),
                              ),
                            ),
                        ],
                      ],
                    ),
                    if (_showBaselineWithoutLedger) ...[
                      const SizedBox(height: 6),
                      for (final p in ledgerMismatchPairs.take(40))
                        _pairRow(context, p, categoryTag: 'دفتر'),
                    ],
                  ],
                ),
              ),
            ],
            if (criticalPairs.isNotEmpty ||
                inv.valuationAnomaliesCount > 0) ...[
              const SizedBox(height: 10),
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: dangerSoft,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: danger.withValues(alpha: 0.45)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Icon(Icons.error_rounded, color: danger, size: 18),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            '(ج) انحراف حرج بين المخزن وإجمالي الصنف (${criticalPairs.length})',
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w800,
                              color: danger,
                            ),
                          ),
                        ),
                      ],
                    ),
                    if (inv.valuationAnomaliesCount > 0) ...[
                      const SizedBox(height: 4),
                      Text(
                        'خلل متوسط التكلفة: ${inv.valuationAnomaliesCount}',
                        style: TextStyle(
                          fontSize: 11.5,
                          color: danger,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ],
                    const SizedBox(height: 6),
                    for (final p in criticalPairs.take(50))
                      _pairRow(context, p, categoryTag: 'حرج'),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _pairRow(
    BuildContext context,
    InventoryPairHealthCheck p, {
    String? categoryTag,
  }) {
    final danger = AppColors.of(context, AppColors.danger, AppColors.dDanger);
    final accent = AppColors.of(context, AppColors.accent, AppColors.dAccent);
    final primary =
        AppColors.of(context, AppColors.primary, AppColors.dPrimary);
    final border = AppColors.of(context, AppColors.border, AppColors.dBorder);
    final text2 = AppColors.of(context, AppColors.text2, AppColors.dText2);

    final Color iconColor = p.isOrphanItem
        ? accent
        : (p.isCriticalWarehouseVsItemMismatch ? danger : primary);
    final IconData iconData = p.isOrphanItem
        ? Icons.link_off_rounded
        : (p.isCriticalWarehouseVsItemMismatch
            ? Icons.error_rounded
            : Icons.info_outline_rounded);

    return Container(
      margin: const EdgeInsets.only(bottom: 6),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: p.isCriticalWarehouseVsItemMismatch
              ? danger.withValues(alpha: 0.45)
              : border,
        ),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: () => _showItemMovesSheet(context, p),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(top: 1.5),
                    child: Icon(iconData, size: 16, color: iconColor),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      p.itemName,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 1.5,
                    ),
                    decoration: BoxDecoration(
                      color: iconColor.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      categoryTag ?? '#${p.itemId}',
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w800,
                        color: iconColor,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 3),
              Text(
                'صنف #${p.itemId} · ${p.warehouseName}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11, color: text2),
              ),
              const SizedBox(height: 2),
              Text(
                'الدفتر: ${_fmtQty(p.ledgerQty)} | المخزن: ${_fmtQty(p.warehouseStockQty)}'
                '${p.isOrphanItem ? ' | حركات يتيمة: ${p.orphanMovesCount}' : ' | الصنف: ${_fmtQty(p.itemTotalQty)}'}'
                '${p.needsOpeningBackfill && p.missingOpeningDelta > 0 ? ' | افتتاحي مفقود: ${_fmtQty(p.missingOpeningDelta)}' : ''}',
                style: TextStyle(
                  fontSize: 11,
                  color: p.isCriticalWarehouseVsItemMismatch ? danger : text2,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildCashboxSection(
    BuildContext context,
    CashboxDetailedHealthReport cb,
  ) {
    final green = AppColors.of(context, AppColors.green, AppColors.dGreen);
    final danger = AppColors.of(context, AppColors.danger, AppColors.dDanger);
    final text2 = AppColors.of(context, AppColors.text2, AppColors.dText2);
    final isClean = cb.isValid && cb.orphanMovesCount == 0 && cb.anomalyCount == 0;

    if (isClean && !_cashboxExpanded) {
      return Card(
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: cb.items.isEmpty
              ? null
              : () => setState(() => _cashboxExpanded = true),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
            child: Row(
              children: [
                Icon(Icons.check_circle_rounded, color: green, size: 18),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'مطابقة الصناديق والخزائن سليمة (${cb.matchedCount} من ${cb.cashboxesChecked})',
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      color: green,
                    ),
                  ),
                ),
                if (cb.items.isNotEmpty)
                  Icon(Icons.expand_more_rounded, color: text2, size: 18),
              ],
            ),
          ),
        ),
      );
    }

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(
                  Icons.account_balance_wallet_outlined,
                  color: isClean ? green : danger,
                  size: 20,
                ),
                const SizedBox(width: 8),
                const Expanded(
                  child: Text(
                    'مطابقة الصناديق والخزائن',
                    style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w800),
                  ),
                ),
                if (isClean)
                  IconButton(
                    icon: const Icon(Icons.expand_less_rounded, size: 20),
                    onPressed: () => setState(() => _cashboxExpanded = false),
                  ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              'المفحوصة: ${cb.cashboxesChecked} · المطابق: ${cb.matchedCount} · '
              'الملاحظات: ${cb.anomalyCount} · يتيمة: ${cb.orphanMovesCount}'
              '${cb.unlinkedCashflowTxCount > 0 ? ' · عمليات نقدية بلا حركة صندوق: ${cb.unlinkedCashflowTxCount}' : ''}',
              style: TextStyle(fontSize: 11.5, color: text2),
            ),
            const SizedBox(height: 8),
            if (cb.items.isEmpty)
              Text(
                'لا توجد صناديق نشطة مسجلة حالياً.',
                style: TextStyle(fontSize: 12, color: text2),
              )
            else
              for (final box in cb.items)
                ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(
                    box.isValid
                        ? Icons.check_circle_rounded
                        : Icons.error_rounded,
                    color: box.isValid ? green : danger,
                    size: 18,
                  ),
                  title: Text(
                    box.name,
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  subtitle: Text(
                    'الافتتاحي: ${_fmtMoney(box.openingBalance)} · صافي الحركات: ${_fmtMoney(box.movesNet)}'
                    '${box.note.isEmpty ? '' : ' · ${box.note}'}',
                    style: TextStyle(fontSize: 11.5, color: text2),
                  ),
                  trailing: Text(
                    '${_fmtMoney(box.ledgerBalance)} ${box.currency}',
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w800,
                      color: box.isValid ? green : danger,
                    ),
                  ),
                ),
            if (cb.unlinkedCashflowTxCount > 0 || cb.orphanMovesCount > 0) ...[
              const SizedBox(height: 10),
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: FilledButton.icon(
                  onPressed: _recoveringCashbox
                      ? null
                      : () async {
                          setState(() => _recoveringCashbox = true);
                          try {
                            final changed = await showCashboxRecoveryDialog(
                              context,
                              ref,
                            );
                            if (changed && mounted) {
                              await _load();
                            }
                          } catch (e) {
                            if (context.mounted) {
                              showSnack(context, 'تعذّر إعادة بناء الدفتر: $e', error: true);
                            }
                          } finally {
                            if (mounted) {
                              setState(() => _recoveringCashbox = false);
                            }
                          }
                        },
                  icon: const Icon(Icons.fact_check_outlined, size: 18),
                  label: Text(context.tr('معاينة وإعادة بناء دفتر الصندوق بأمان')),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildSyncSection(
    BuildContext context,
    SyncHealthSnapshot sync,
  ) {
    final green = AppColors.of(context, AppColors.green, AppColors.dGreen);
    final danger = AppColors.of(context, AppColors.danger, AppColors.dDanger);
    final accent = AppColors.of(context, AppColors.accent, AppColors.dAccent);
    final accentSoft =
        AppColors.of(context, AppColors.accentSoft, AppColors.dAccentSoft);
    final dangerSoft =
        AppColors.of(context, AppColors.dangerSoft, AppColors.dDangerSoft);
    final primary =
        AppColors.of(context, AppColors.primary, AppColors.dPrimary);
    final primarySoft =
        AppColors.of(context, AppColors.primarySoft, AppColors.dPrimarySoft);
    final text2 = AppColors.of(context, AppColors.text2, AppColors.dText2);

    final totalQuarantine =
        sync.quarantineCount + sync.quarantineFailedManualCount;
    final groupedQuarantine =
        QuarantinePresenter.groupEntries(sync.quarantineEntries);
    final securityRejectedCount =
        groupedQuarantine.where((g) => g.isSecurityRejected).fold<int>(
              0,
              (acc, g) => acc + g.count,
            );
    final allSecurityBlocked = totalQuarantine > 0 &&
        groupedQuarantine.isNotEmpty &&
        securityRejectedCount >= totalQuarantine;
    final qBoxColor = allSecurityBlocked ? primary : danger;
    final qBoxBg = allSecurityBlocked ? primarySoft : dangerSoft;

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(Icons.sync_outlined, color: primary, size: 20),
                const SizedBox(width: 8),
                const Expanded(
                  child: Text(
                    'المزامنة والأجهزة',
                    style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w800),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            if (sync.pendingCount == 0 &&
                sync.syncingCount == 0 &&
                sync.quarantineCount == 0 &&
                sync.quarantineFailedManualCount == 0)
              Row(
                children: [
                  Icon(Icons.check_circle_rounded, color: green, size: 17),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      'طابور المزامنة سليم — لا توجد عمليات معلّقة أو محجوزة.',
                      style: TextStyle(
                        fontSize: 12.5,
                        color: green,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              )
            else
              Text(
                'المعلّقة: ${sync.pendingCount} · قيد الإرسال: ${sync.syncingCount} · '
                'الحجر الصحي: ${sync.quarantineCount} · مراجعة يدوية: ${sync.quarantineFailedManualCount}',
                style: TextStyle(fontSize: 12, color: text2, height: 1.45),
              ),

            // تفاصيل الحجر الصحي المجمّعة والمطوية افتراضياً مع زر المراجعة المباشر
            if (totalQuarantine > 0 || groupedQuarantine.isNotEmpty) ...[
              const SizedBox(height: 12),
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: qBoxBg,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: qBoxColor.withValues(alpha: 0.38)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    InkWell(
                      borderRadius: BorderRadius.circular(8),
                      onTap: () => setState(
                        () => _quarantineExpanded = !_quarantineExpanded,
                      ),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 2),
                        child: Row(
                          children: [
                            Icon(
                              allSecurityBlocked
                                  ? Icons.verified_user_outlined
                                  : Icons.health_and_safety_outlined,
                              color: qBoxColor,
                              size: 20,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                securityRejectedCount > 0
                                    ? 'سجلات الحجر الصحي ($totalQuarantine · مرفوض أمنياً: $securityRejectedCount)'
                                    : 'سجلات الحجر الصحي ($totalQuarantine)',
                                style: TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w800,
                                  color: qBoxColor,
                                ),
                              ),
                            ),
                            Text(
                              _quarantineExpanded ? 'إخفاء' : 'عرض التفاصيل',
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w700,
                                color: qBoxColor,
                              ),
                            ),
                            Icon(
                              _quarantineExpanded
                                  ? Icons.expand_less
                                  : Icons.expand_more,
                              color: qBoxColor,
                              size: 20,
                            ),
                          ],
                        ),
                      ),
                    ),
                    if (securityRejectedCount > 0) ...[
                      const SizedBox(height: 6),
                      Text(
                        'اطمئن — لا يوجد خلل في التطبيق أو فقدان بيانات. هذه محاولات تعديل إعدادات/صلاحيات '
                        'وصلت من أجهزة غير مخوّلة، فقام النظام بحجبها تلقائياً لحماية حساب المالك.',
                        style: TextStyle(
                          fontSize: 11.5,
                          color: text2,
                          height: 1.45,
                        ),
                      ),
                    ],
                    if (_quarantineExpanded) ...[
                      const SizedBox(height: 8),
                      for (final g in groupedQuarantine.take(25))
                        Container(
                          margin: const EdgeInsets.only(bottom: 8),
                          padding: const EdgeInsets.all(10),
                          decoration: BoxDecoration(
                            color: Theme.of(context).cardColor,
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(
                              color: g.isSecurityRejected
                                  ? primary.withValues(alpha: 0.4)
                                  : g.status ==
                                          SyncQuarantineStore
                                              .kStatusFailedManual
                                      ? danger.withValues(alpha: 0.5)
                                      : accent.withValues(alpha: 0.45),
                            ),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Wrap(
                                spacing: 8,
                                runSpacing: 6,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                children: [
                                  Text(
                                    '${_entityLabel(g.entityType)} · ${_opLabel(g.opType)} · ${g.summary}',
                                    style: const TextStyle(
                                      fontSize: 12.5,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 7,
                                      vertical: 2,
                                    ),
                                    decoration: BoxDecoration(
                                      color: g.isSecurityRejected
                                          ? primarySoft
                                          : g.status ==
                                                  SyncQuarantineStore
                                                      .kStatusFailedManual
                                              ? dangerSoft
                                              : accentSoft,
                                      borderRadius: BorderRadius.circular(6),
                                    ),
                                    child: Text(
                                      g.badgeLabel,
                                      style: TextStyle(
                                        fontSize: 10.5,
                                        fontWeight: FontWeight.w700,
                                        color: g.isSecurityRejected
                                            ? primary
                                            : g.status ==
                                                    SyncQuarantineStore
                                                        .kStatusFailedManual
                                                ? danger
                                                : accent,
                                      ),
                                    ),
                                  ),
                                  if (g.count > 1)
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 6,
                                        vertical: 2,
                                      ),
                                      decoration: BoxDecoration(
                                        color: (g.isSecurityRejected ? primary : danger).withValues(alpha: 0.12),
                                        borderRadius: BorderRadius.circular(6),
                                      ),
                                      child: Text(
                                        '×${g.count}',
                                        style: TextStyle(
                                          fontSize: 10.5,
                                          fontWeight: FontWeight.w800,
                                          color: g.isSecurityRejected ? primary : danger,
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                              const SizedBox(height: 4),
                              Text(
                                'السبب: ${g.localizedReason}',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w600,
                                  color: g.isSecurityRejected ? primary : danger,
                                ),
                              ),
                              if (g.deviceName.isNotEmpty) ...[
                                const SizedBox(height: 2),
                                Text(
                                  'الجهاز المرسِل: ${g.deviceName}',
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w600,
                                    color: text2,
                                  ),
                                ),
                              ],
                              if (g.missingParentTable.isNotEmpty) ...[
                                const SizedBox(height: 2),
                                Text(
                                  'المرجع الناقص: ${_entityLabel(g.missingParentTable)}',
                                  style: TextStyle(fontSize: 11, color: text2),
                                ),
                              ],
                              if (g.localizedDetails.isNotEmpty) ...[
                                const SizedBox(height: 3),
                                Text(
                                  'تفاصيل العملية: ${g.localizedDetails}',
                                  style: TextStyle(
                                    fontSize: 11.2,
                                    height: 1.4,
                                    color: text2,
                                  ),
                                ),
                              ],
                              const SizedBox(height: 2),
                              Text(
                                'التكرار: ${g.count} · المحاولات: ${g.totalAttempts} · آخر تحديث: ${_fmtIsoShort(g.latestAt)}',
                                style: TextStyle(fontSize: 10.5, color: text2),
                              ),
                            ],
                          ),
                        ),
                    ],
                    const SizedBox(height: 6),
                    Align(
                      alignment: AlignmentDirectional.centerStart,
                      child: FilledButton.icon(
                        onPressed: _openSyncResolution,
                        icon: const Icon(
                          Icons.build_circle_outlined,
                          size: 18,
                        ),
                        label: Text(context.tr('مراجعة ومعالجة الحجر الصحي والمزامنة')),
                      ),
                    ),
                  ],
                ),
              ),
            ] else if (sync.totalInFlightCount > 0) ...[
              const SizedBox(height: 8),
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: OutlinedButton.icon(
                  onPressed: _openSyncResolution,
                  icon: const Icon(Icons.sync_problem_outlined, size: 18),
                  label: Text(context.tr('مراجعة العمليات المعلّقة')),
                ),
              ),
            ],

            const SizedBox(height: 12),
            const Text(
              'الأجهزة النشطة وإصداراتها:',
              style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 6),
            if (sync.activeDevices.isEmpty)
              Text(
                'لا توجد أجهزة نشطة مسجّلة محلياً بعد.',
                style: TextStyle(fontSize: 12, color: text2),
              )
            else
              for (final d in sync.activeDevices)
                ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(
                    d.versionStatus == DeviceVersionStatus.upToDate
                        ? Icons.verified_rounded
                        : d.versionStatus == DeviceVersionStatus.needsUpdate
                            ? Icons.system_update_alt_rounded
                            : Icons.error_outline_rounded,
                    color: d.versionStatus == DeviceVersionStatus.upToDate
                        ? green
                        : d.versionStatus == DeviceVersionStatus.needsUpdate
                            ? const Color(0xFFD97706)
                            : danger,
                    size: 18,
                  ),
                  title: Text(
                    '${d.name}${d.isOwner ? ' (المالك)' : ''}',
                    style: const TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  subtitle: Wrap(
                    spacing: 4,
                    runSpacing: 2,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        'الإصدار:',
                        style: TextStyle(fontSize: 11.5, color: text2),
                      ),
                      d.appVersion.isEmpty
                          ? Text(
                              'غير معروف',
                              style: TextStyle(fontSize: 11.5, color: text2),
                            )
                          : Directionality(
                              textDirection: TextDirection.ltr,
                              child: Text(
                                d.appVersion,
                                style: TextStyle(fontSize: 11.5, color: text2),
                              ),
                            ),
                      if (d.platform.isNotEmpty)
                        Text(
                          '· ${_platformLabel(d.platform)}',
                          style: TextStyle(fontSize: 11.5, color: text2),
                        ),
                      if (d.lastSeenAt.trim().isNotEmpty)
                        Text(
                          '· آخر ظهور: ${_fmtIsoShort(d.lastSeenAt)}',
                          style: TextStyle(fontSize: 11.5, color: text2),
                        ),
                    ],
                  ),
                  trailing: Text(
                    d.versionStatus == DeviceVersionStatus.upToDate
                        ? 'محدّث'
                        : d.versionStatus == DeviceVersionStatus.needsUpdate
                            ? 'يحتاج تحديثاً'
                            : 'غير متوافق',
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w700,
                      color: d.versionStatus == DeviceVersionStatus.upToDate
                          ? green
                          : d.versionStatus == DeviceVersionStatus.needsUpdate
                              ? const Color(0xFFD97706)
                              : danger,
                    ),
                  ),
                ),
          ],
        ),
      ),
    );
  }
}

class _KpiCard extends StatelessWidget {
  final String title;
  final String value;
  final IconData icon;
  final Color color;
  final Color bg;

  const _KpiCard({
    required this.title,
    required this.value,
    required this.icon,
    required this.color,
    required this.bg,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 146,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: color.withValues(alpha: 0.28)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, color: color, size: 20),
          const SizedBox(height: 6),
          Text(
            value,
            style: TextStyle(
              fontSize: 18,
              fontWeight: FontWeight.w800,
              color: color,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            title,
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w600,
              color: color.withValues(alpha: 0.9),
            ),
          ),
        ],
      ),
    );
  }
}
