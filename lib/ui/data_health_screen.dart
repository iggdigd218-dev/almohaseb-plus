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

import '../core/theme.dart';
import '../data/providers.dart';
import '../data/services/cashbox_ledger_service.dart';
import '../data/services/data_health_service.dart';
import '../data/services/inventory_ledger_service.dart';
import '../data/services/opening_ledger_backfill_service.dart';
import '../data/services/inventory_health_repair_service.dart';
import '../data/services/sync_orchestration_service.dart';
import '../data/sync/ledger_protocol_sync.dart';
import '../data/sync/quarantine_presenter.dart';
import '../data/sync/sync_quarantine.dart';
import 'dialogs/sync_resolution_dialog.dart';
import 'widgets.dart' show showSnack;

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
  bool _showMatchedPairs = false;
  bool _showBaselineWithoutLedger = false;
  bool _quarantineExpanded = false;
  bool _togglingProtocol = false;
  bool _backfilling = false;
  bool _repairing = false;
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
    return v.toStringAsFixed(2);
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
      case 'user':
      case 'user_permission':
      case 'userPermission':
        return 'مستخدم / صلاحية';
      case 'setting':
        return 'إعداد منشأة';
      default:
        return kind.trim().isEmpty ? 'عملية' : kind.trim();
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

  static String _protocolLabel(String mode) =>
      mode == kLedgerProtocolModeV2Immutable
          ? 'البروتوكول الموحّد المعتمد'
          : 'قيد الترقية للبروتوكول الموحّد المعتمد';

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
            textDirection: TextDirection.rtl,
            child: AlertDialog(
              title: const Text('تعذّر بدء التأسيس'),
              content: Text(
                'يتطلب تأسيس قيود الرصيد الافتتاحي وجود مخزن رئيسي واحد فقط '
                '(الحالي: ${preview.defaultWarehousesCount}). وحّد المخزن الرئيسي أولاً.',
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(ctx).pop(),
                  child: const Text('إغلاق'),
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
          textDirection: TextDirection.rtl,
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
                child: const Text('إلغاء'),
              ),
              FilledButton.icon(
                onPressed: () => Navigator.of(ctx).pop(true),
                icon: const Icon(Icons.playlist_add_check_rounded, size: 18),
                label: const Text('تأكيد وإنشاء القيود دون تغيير الرصيد'),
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
          textDirection: TextDirection.rtl,
          child: AlertDialog(
            title: const Text('إصلاح دفتر المخزون بأمان'),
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
                child: const Text('إلغاء'),
              ),
              FilledButton.icon(
                onPressed: () => Navigator.of(ctx).pop(true),
                icon: const Icon(Icons.cleaning_services_rounded, size: 18),
                label: const Text('تأكيد الإصلاح دون تغيير الأرصدة'),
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

  Future<void> _confirmAndEnableV2(
    BuildContext context,
    SyncHealthSnapshot sync,
  ) async {
    if (_togglingProtocol) return;
    final repo = ref.read(repoProvider);
    if (ref.read(isVisitModeProvider) || repo.isVisitMode) {
      showSnack(
        context,
        'وضع الزيارة للمعاينة فقط — لا يمكن تعديل البروتوكول.',
        error: true,
      );
      return;
    }
    if (!sync.allDevicesReady) return;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => Directionality(
        textDirection: TextDirection.rtl,
        child: AlertDialog(
          title: const Text('تفعيل الوضع الموحّد السريع'),
          content: const Text(
            'تأكد من تحديث جميع أجهزة المنشأة وعدم وجود جهاز على الإصدار الأقدم قبل التفعيل. '
            'سيتم اعتماد البروتوكول الموحّد المعتمد لهذه المنشأة.',
            style: TextStyle(fontSize: 13.5, height: 1.55),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('إلغاء'),
            ),
            FilledButton.icon(
              onPressed: () => Navigator.of(ctx).pop(true),
              icon: const Icon(Icons.verified_user_outlined, size: 18),
              label: const Text('اعتماد وتفعيل الوضع الموحّد السريع'),
            ),
          ],
        ),
      ),
    );
    if (confirmed != true || !context.mounted) return;

    await _applyProtocolMode(context, kLedgerProtocolModeV2Immutable);
  }

  Future<void> _applyProtocolMode(BuildContext context, String targetMode) async {
    setState(() => _togglingProtocol = true);
    try {
      final repo = ref.read(repoProvider);
      final res = await SyncOrchestrationService.updateWorkspaceLedgerProtocol(
        repo,
        mode: targetMode,
      );
      if (!context.mounted) return;
      bump(ref);
      await _load();
      if (!context.mounted) return;
      final label = targetMode == kLedgerProtocolModeV2Immutable
          ? 'تم اعتماد البروتوكول الموحّد المعتمد لهذه المنشأة'
          : 'تم تحديث إعدادات البروتوكول';
      final cloudSuffix = res.cloudSynced
          ? ' ومزامنته مع السحابة.'
          : (res.cloudError != null
              ? ' (حُفظ محلياً وسيرفع للسحابة عند التزامن التالي).'
              : ' محلياً.');
      showSnack(context, '$label$cloudSuffix');
    } catch (e) {
      if (!context.mounted) return;
      showSnack(context, 'تعذّر تحديث البروتوكول: $e', error: true);
    } finally {
      if (mounted) setState(() => _togglingProtocol = false);
    }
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
        title: const Text('فحص صحة البيانات'),
        actions: [
          if (!roleResolving && canView)
            IconButton(
              tooltip: 'تحديث الفحص',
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
                  label: const Text('إعادة المحاولة'),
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

              // 2. تنبيه فوري عند وجود أكثر من مخزن رئيسي
              if (report.inventory.hasDuplicateMainWarehouse) ...[
                const SizedBox(height: 12),
                Container(
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: dangerSoft,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: danger),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(Icons.report_rounded, color: danger, size: 24),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          'تنبيه فوري: تم رصد ${report.inventory.defaultWarehousesCount} مخازن '
                          'رئيسية نشطة. يجب وجود مخزن رئيسي واحد فقط '
                          'لتجنب تشتت الأرصدة بين الأجهزة.',
                          style: TextStyle(
                            color: danger,
                            fontSize: 12.5,
                            fontWeight: FontWeight.w700,
                            height: 1.45,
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
                    title: 'المخازن النشطة',
                    value: '${report.inventory.activeWarehousesCount}',
                    icon: Icons.warehouse_outlined,
                    color: report.inventory.hasDuplicateMainWarehouse
                        ? danger
                        : primary,
                    bg: report.inventory.hasDuplicateMainWarehouse
                        ? dangerSoft
                        : primarySoft,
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

              // 6. المخازن النشطة
              _buildWarehousesSection(context, report.inventory),

              const SizedBox(height: 14),

              // 7. المزامنة والبروتوكول وجاهزية الأجهزة
              _buildSyncSection(
                context,
                report.sync,
                isOwnerOrStandalone: isOwnerOrStandalone,
                isVisitMode: isVisitMode,
              ),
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
    final primary =
        AppColors.of(context, AppColors.primary, AppColors.dPrimary);
    final primarySoft =
        AppColors.of(context, AppColors.primarySoft, AppColors.dPrimarySoft);
    final text2 = AppColors.of(context, AppColors.text2, AppColors.dText2);
    final mismatched = inv.mismatchedPairs;
    final baselinePairs = inv.pendingOpeningBackfillPairs;

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(
                  Icons.fact_check_outlined,
                  color: inv.isValid ? green : danger,
                ),
                const SizedBox(width: 8),
                const Expanded(
                  child: Text(
                    'المطابقة الثلاثية للمخزون (لكل صنف + مخزن)',
                    style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w800),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              'المطابقة: دفتر الحركات = رصيد المخزن = إجمالي الصنف\n'
              'الأصناف: ${inv.itemsChecked} · المطابق: ${inv.matchedPairsCount} · '
              'تأسيسي بلا دفتر: ${inv.baselineWithoutLedgerCount} · '
              'ينقصه افتتاحي: ${inv.missingHistoricalOpeningCount} · '
              'المختلف: ${inv.mismatchedPairsCount}'
              '${inv.duplicateOpeningsSkippedCount > 0 ? ' · افتتاحي مكرر مستبعد: ${inv.duplicateOpeningsSkippedCount}' : ''}'
              '${inv.missingWarehouseMovesCount > 0 ? ' · حركات بلا مخزن: ${inv.missingWarehouseMovesCount}' : ''}',
              style: TextStyle(fontSize: 11.5, color: text2, height: 1.5),
            ),
            if (isOwnerOrStandalone &&
                !isVisitMode &&
                (inv.duplicateOpeningsSkippedCount > 0 ||
                    (inv.missingWarehouseMovesCount > 0 &&
                        inv.defaultWarehousesCount == 1))) ...[
              const SizedBox(height: 10),
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: FilledButton.tonalIcon(
                  onPressed: _repairing
                      ? null
                      : () => _runHealthRepairDialog(context),
                  icon: _repairing
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.cleaning_services_rounded, size: 18),
                  label: Text(
                    inv.duplicateOpeningsSkippedCount > 0 &&
                            inv.missingWarehouseMovesCount > 0 &&
                            inv.defaultWarehousesCount == 1
                        ? 'تنظيف الافتتاحي المكرر (${inv.duplicateOpeningsSkippedCount}) وربط الحركات بلا مخزن (${inv.missingWarehouseMovesCount})'
                        : inv.duplicateOpeningsSkippedCount > 0
                            ? 'تنظيف قيود الافتتاحي المكررة (${inv.duplicateOpeningsSkippedCount}) دون تغيير الرصيد'
                            : 'ربط الحركات بلا مخزن (${inv.missingWarehouseMovesCount}) بالمخزن الرئيسي',
                  ),
                ),
              ),
            ],
            if (inv.itemTotalMismatchesCount > 0 ||
                inv.valuationAnomaliesCount > 0) ...[
              const SizedBox(height: 8),
              Text(
                'فروقات إجمالي الصنف: ${inv.itemTotalMismatchesCount} · '
                'خلل متوسط التكلفة: ${inv.valuationAnomaliesCount}',
                style: TextStyle(
                  fontSize: 12,
                  color: danger,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
            const SizedBox(height: 12),
            if (mismatched.isNotEmpty) ...[
              Text(
                'قائمة الفروقات المرصودة (${mismatched.length}):',
                style: TextStyle(
                  fontSize: 12.5,
                  color: danger,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 6),
              for (final p in mismatched.take(50)) _pairRow(context, p),
            ] else if (inv.mismatches.isNotEmpty) ...[
              for (final m in inv.mismatches.take(30))
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 3),
                  child: Text(
                    '• $m',
                    style: TextStyle(fontSize: 12, color: danger),
                  ),
                ),
            ] else ...[
              Row(
                children: [
                  Icon(Icons.check_circle_outline, color: green, size: 18),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      baselinePairs.isEmpty
                          ? 'جميع أزواج الأصناف والمخازن متطابقة تماماً عبر الطبقات الثلاث.'
                          : 'لا توجد فروقات فعلية في أرصدة المخزون — كل الكميات متطابقة بين الأصناف والمخازن.',
                      style: TextStyle(fontSize: 12.5, color: green),
                    ),
                  ),
                ],
              ),
            ],
            if (baselinePairs.isNotEmpty) ...[
              const SizedBox(height: 12),
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: primarySoft,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: primary.withValues(alpha: 0.3)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Icon(Icons.info_outline_rounded, color: primary, size: 20),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            inv.missingHistoricalOpeningCount > 0 &&
                                    inv.baselineWithoutLedgerCount == 0
                                ? 'رصيد متطابق ينقصه قيد افتتاحي (${baselinePairs.length})'
                                : 'رصيد تأسيسي بلا دفتر حركات / ينقصه افتتاحي (${baselinePairs.length})',
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w800,
                              color: primary,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Text(
                      'أصناف متطابقة بين رصيد المخزن وإجمالي الصنف دون قيود افتتاحية في دفتر الحركات. '
                      'هذا لا يؤثر على البيع أو الحسابات.',
                      style: TextStyle(fontSize: 11.5, color: text2, height: 1.45),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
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
                                : 'عرض الأصناف (${baselinePairs.length})',
                          ),
                        ),
                        if (isOwnerOrStandalone && !isVisitMode)
                          FilledButton.tonalIcon(
                            onPressed: _backfilling || inv.hasDuplicateMainWarehouse
                                ? null
                                : () => _runOpeningBackfillDialog(context),
                            icon: _backfilling
                                ? const SizedBox(
                                    width: 16,
                                    height: 16,
                                    child: CircularProgressIndicator(strokeWidth: 2),
                                  )
                                : const Icon(
                                    Icons.playlist_add_check_rounded,
                                    size: 18,
                                  ),
                            label: const Text(
                              'تأسيس قيود الافتتاحي المفقودة (بدون تغيير الرصيد)',
                            ),
                          ),
                      ],
                    ),
                    if (_showBaselineWithoutLedger) ...[
                      const SizedBox(height: 8),
                      for (final p in baselinePairs.take(40))
                        _pairRow(context, p),
                    ],
                  ],
                ),
              ),
            ],
            if (inv.pairs.isNotEmpty && inv.matchedPairsCount > 0) ...[
              const SizedBox(height: 8),
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: TextButton.icon(
                  onPressed: () =>
                      setState(() => _showMatchedPairs = !_showMatchedPairs),
                  icon: Icon(
                    _showMatchedPairs
                        ? Icons.expand_less_rounded
                        : Icons.expand_more_rounded,
                    size: 18,
                  ),
                  label: Text(
                    _showMatchedPairs
                        ? 'إخفاء الأزواج المطابقة'
                        : 'عرض الأزواج المطابقة (${inv.matchedPairsCount})',
                  ),
                ),
              ),
              if (_showMatchedPairs)
                for (final p in inv.pairs.where((e) => e.isMatched).take(40))
                  _pairRow(context, p),
            ],
          ],
        ),
      ),
    );
  }

  Widget _pairRow(BuildContext context, InventoryPairHealthCheck p) {
    final green = AppColors.of(context, AppColors.green, AppColors.dGreen);
    final danger = AppColors.of(context, AppColors.danger, AppColors.dDanger);
    final primary =
        AppColors.of(context, AppColors.primary, AppColors.dPrimary);
    final border = AppColors.of(context, AppColors.border, AppColors.dBorder);
    final text2 = AppColors.of(context, AppColors.text2, AppColors.dText2);
    final ok = p.isMatched;
    final baseline = p.needsOpeningBackfill;

    final Color iconColor = ok ? green : (baseline ? primary : danger);
    final IconData iconData = ok
        ? Icons.check_circle_rounded
        : (baseline ? Icons.info_outline_rounded : Icons.error_rounded);

    return Container(
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: (ok || baseline) ? border : danger.withValues(alpha: 0.5),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(iconData, size: 16, color: iconColor),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '${p.itemName} · ${p.warehouseName}',
                  style: const TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            'الدفتر: ${_fmtQty(p.ledgerQty)} | المخزن: ${_fmtQty(p.warehouseStockQty)} '
            '| إجمالي الصنف: ${_fmtQty(p.itemTotalQty)} (مجموع المخازن: ${_fmtQty(p.warehouseSumQty)})'
            '${p.needsOpeningBackfill && p.missingOpeningDelta > 0 ? ' | قيد افتتاحي مفقود: ${_fmtQty(p.missingOpeningDelta)}' : ''}',
            style: TextStyle(
              fontSize: 11.5,
              color: (ok || baseline) ? text2 : danger,
            ),
          ),
        ],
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

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(
                  Icons.account_balance_wallet_outlined,
                  color: cb.isValid ? green : danger,
                ),
                const SizedBox(width: 8),
                const Expanded(
                  child: Text(
                    'مطابقة الصناديق والخزائن (دفتر الحركات مقابل الرصيد)',
                    style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w800),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              'الصناديق المفحوصة: ${cb.cashboxesChecked} · المطابق: ${cb.matchedCount} · '
              'الملاحظات: ${cb.anomalyCount} · حركات يتيمة: ${cb.orphanMovesCount}',
              style: TextStyle(fontSize: 11.5, color: text2, height: 1.4),
            ),
            const SizedBox(height: 10),
            if (cb.items.isEmpty)
              Text(
                'لا توجد صناديق نشطة مسجلة حالياً.',
                style: TextStyle(fontSize: 12.5, color: text2),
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
          ],
        ),
      ),
    );
  }

  Widget _buildWarehousesSection(
    BuildContext context,
    InventoryDetailedHealthReport inv,
  ) {
    final primary =
        AppColors.of(context, AppColors.primary, AppColors.dPrimary);
    final danger = AppColors.of(context, AppColors.danger, AppColors.dDanger);
    final green = AppColors.of(context, AppColors.green, AppColors.dGreen);
    final text2 = AppColors.of(context, AppColors.text2, AppColors.dText2);

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(
                  Icons.warehouse_outlined,
                  color: inv.hasDuplicateMainWarehouse ? danger : primary,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'المخازن النشطة (${inv.activeWarehousesCount})',
                    style: const TextStyle(
                      fontSize: 14.5,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                ),
                Text(
                  'الرئيسي: ${inv.defaultWarehousesCount}',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: inv.hasDuplicateMainWarehouse ? danger : green,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            if (inv.activeWarehouses.isEmpty)
              Text(
                'لا توجد مخازن نشطة مسجلة حالياً.',
                style: TextStyle(fontSize: 12.5, color: text2),
              )
            else
              for (final w in inv.activeWarehouses)
                ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(
                    w.isDefault
                        ? Icons.star_rounded
                        : Icons.storefront_outlined,
                    color: w.isDefault
                        ? (inv.hasDuplicateMainWarehouse ? danger : green)
                        : text2,
                    size: 18,
                  ),
                  title: Text(
                    w.name,
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  trailing: w.isDefault
                      ? Text(
                          'مخزن رئيسي',
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w700,
                            color:
                                inv.hasDuplicateMainWarehouse ? danger : green,
                          ),
                        )
                      : Text(
                          'فرعي',
                          style: TextStyle(fontSize: 11.5, color: text2),
                        ),
                ),
          ],
        ),
      ),
    );
  }

  Widget _buildSyncSection(
    BuildContext context,
    SyncHealthSnapshot sync, {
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

    final outdated = sync.outdatedDevices;
    final protocolIsV2 = sync.protocolMode == kLedgerProtocolModeV2Immutable;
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
                Icon(Icons.sync_outlined, color: primary),
                const SizedBox(width: 8),
                const Expanded(
                  child: Text(
                    'حالة المزامنة وبروتوكول المنشأة وجاهزية الأجهزة',
                    style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w800),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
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
                              if (g.missingParentTable.isNotEmpty) ...[
                                const SizedBox(height: 2),
                                Text(
                                  'المرجع الناقص: ${_entityLabel(g.missingParentTable)}',
                                  style: TextStyle(fontSize: 11, color: text2),
                                ),
                              ],
                              if (g.localizedDetails.isNotEmpty) ...[
                                const SizedBox(height: 2),
                                Text(
                                  'التفاصيل: ${g.localizedDetails}',
                                  style: TextStyle(fontSize: 11, color: text2),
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
                        label: const Text('مراجعة ومعالجة الحجر الصحي والمزامنة'),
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
                  label: const Text('مراجعة العمليات المعلّقة'),
                ),
              ),
            ],

            const SizedBox(height: 10),
            Text(
              'وضع المزامنة الحالي: ${_protocolLabel(sync.protocolMode)} · '
              'التشغيل الفعلي: ${sync.isSingleOpActive ? 'البروتوكول الموحّد المعتمد مفعّل' : 'بانتظار تحديث الأجهزة القديمة'}',
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w700,
                color: protocolIsV2 && !sync.allDevicesReady
                    ? danger
                    : (sync.isSingleOpActive ? green : primary),
              ),
            ),
            const SizedBox(height: 6),
            Text(
              outdated.isEmpty
                  ? 'جميع الأجهزة النشطة محدّثة وجاهزة لتفعيل الوضع الموحّد السريع.'
                  : 'يوجد ${outdated.length} جهاز قديم يمنع تفعيل الوضع الموحّد السريع (أقل إصدار مطلوب: $kLedgerProtocolMinSingleOpVersion).',
              style: TextStyle(
                fontSize: 12,
                color: outdated.isEmpty ? green : accent,
                fontWeight: FontWeight.w600,
                height: 1.45,
              ),
            ),

            // أداة المالك للتحكم في بروتوكول المنشأة الحالية فقط
            if (isOwnerOrStandalone) ...[
              const SizedBox(height: 12),
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: protocolIsV2 ? greenSoft : accentSoft,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                    color: (protocolIsV2 ? green : accent)
                        .withValues(alpha: 0.35),
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    const Text(
                      'التحكم بوضع المزامنة للمنشأة — للمالك فقط',
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    const SizedBox(height: 8),
                    if (!protocolIsV2) ...[
                      FilledButton.icon(
                        onPressed: (isVisitMode ||
                                _togglingProtocol ||
                                !sync.allDevicesReady)
                            ? null
                            : () => _confirmAndEnableV2(context, sync),
                        icon: _togglingProtocol
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(strokeWidth: 2),
                              )
                            : const Icon(Icons.bolt_rounded, size: 18),
                        label: const Text(
                          'تفعيل الوضع الموحّد السريع لهذه المنشأة',
                        ),
                      ),
                      if (!sync.allDevicesReady) ...[
                        const SizedBox(height: 6),
                        Text(
                          'الزر معطّل تلقائياً حتى تحديث جميع الأجهزة النشطة إلى '
                          'الإصدار $kLedgerProtocolMinSingleOpVersion على الأقل.',
                          style: TextStyle(fontSize: 11.5, color: text2),
                        ),
                      ],
                    ] else ...[
                      Row(
                        children: [
                          Icon(Icons.verified_rounded, size: 18, color: green),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              'البروتوكول الموحّد المعتمد',
                              style: TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w800,
                                color: green,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ],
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
                    d.supportsSingleOp
                        ? Icons.verified_rounded
                        : Icons.warning_amber_rounded,
                    color: d.supportsSingleOp ? green : danger,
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
                    d.supportsSingleOp ? 'جاهز' : 'يحتاج تحديث',
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w700,
                      color: d.supportsSingleOp ? green : danger,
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
