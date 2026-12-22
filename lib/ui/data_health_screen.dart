// شاشة «فحص صحة البيانات» (المرحلة 5 — للمالك/المدير فقط، قراءة فقط 100%).
//
// تعرض تشخيصاً فورياً بدون أي كتابة أو قفل على SQLite:
// - المطابقة الثلاثية للمخزون لكل (صنف + مخزن).
// - مطابقة أرصدة الصناديق والحركات اليتيمة.
// - عدد المخازن النشطة وتنبيه فوري عند تكرار المخزن الرئيسي.
// - حالة المزامنة (pending/syncing)، الحجر الصحي، وضع البروتوكول، وجاهزية الأجهزة.
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/theme.dart';
import '../data/providers.dart';
import '../data/services/cashbox_ledger_service.dart';
import '../data/services/data_health_service.dart';
import '../data/services/inventory_ledger_service.dart';
import '../data/services/sync_orchestration_service.dart';
import '../data/sync/ledger_protocol_sync.dart';

/// شاشة فحص صحة البيانات (قراءة فقط 100% — متاحة للمالك/المدير فقط).
class DataHealthScreen extends ConsumerStatefulWidget {
  const DataHealthScreen({super.key});

  @override
  ConsumerState<DataHealthScreen> createState() => _DataHealthScreenState();
}

class _DataHealthScreenState extends ConsumerState<DataHealthScreen> {
  DataHealthReport? _report;
  bool _loading = true;
  bool _showMatchedPairs = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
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

  @override
  Widget build(BuildContext context) {
    final wsModeAsync = ref.watch(workspaceModeProvider);
    final wsOwnerAsync = ref.watch(isOwnerProvider);
    final roleResolving = wsModeAsync.isLoading || wsOwnerAsync.isLoading;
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
              : _loading && _report == null
                  ? const Center(child: CircularProgressIndicator())
                  : _error != null
                      ? _buildError(context, _error!)
                      : _buildContent(context, _report!),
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

  Widget _buildContent(BuildContext context, DataHealthReport report) {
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
    final bannerColor = healthy ? green : danger;
    final bannerBg = healthy ? greenSoft : dangerSoft;

    return RefreshIndicator(
      onRefresh: _load,
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 960),
          child: ListView(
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
                                : 'توجد ${report.totalIssuesCount} ملاحظة تستوجب المراجعة',
                            style: TextStyle(
                              fontSize: 15.5,
                              fontWeight: FontWeight.w800,
                              color: bannerColor,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            'قراءة فقط 100% — صفر تعديل على قاعدة البيانات · '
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
                          'رئيسية نشطة (is_default = 1). يجب وجود مخزن رئيسي واحد فقط '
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
                        '${report.cashboxes.matchedCount}/${report.cashboxes.cashboxesChecked}',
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
                    title: 'الحجر الصحي',
                    value:
                        '${report.sync.quarantineCount + report.sync.quarantineFailedManualCount}',
                    icon: Icons.health_and_safety_outlined,
                    color: (report.sync.quarantineCount +
                                report.sync.quarantineFailedManualCount) ==
                            0
                        ? green
                        : danger,
                    bg: (report.sync.quarantineCount +
                                report.sync.quarantineFailedManualCount) ==
                            0
                        ? greenSoft
                        : dangerSoft,
                  ),
                ],
              ),

              const SizedBox(height: 18),

              // 4. المطابقة الثلاثية للمخزون
              _buildInventorySection(context, report.inventory),

              const SizedBox(height: 14),

              // 5. الصناديق والخزائن
              _buildCashboxSection(context, report.cashboxes),

              const SizedBox(height: 14),

              // 6. المخازن النشطة
              _buildWarehousesSection(context, report.inventory),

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
    InventoryDetailedHealthReport inv,
  ) {
    final green = AppColors.of(context, AppColors.green, AppColors.dGreen);
    final danger = AppColors.of(context, AppColors.danger, AppColors.dDanger);
    final text2 = AppColors.of(context, AppColors.text2, AppColors.dText2);
    final mismatched = inv.mismatchedPairs;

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
              'المعادلة: مجموع دفتر stock_moves (مع التحويلات) = warehouse_stocks.quantity = items.quantity · '
              'الأصناف المفحوصة: ${inv.itemsChecked} · الأزواج: ${inv.warehousePairsChecked} · '
              'المطابق: ${inv.matchedPairsCount} · المختلف: ${inv.mismatchedPairsCount}',
              style: TextStyle(fontSize: 11.5, color: text2, height: 1.45),
            ),
            if (inv.itemTotalMismatchesCount > 0 ||
                inv.valuationAnomaliesCount > 0) ...[
              const SizedBox(height: 8),
              Text(
                'فروقات إجمالي الأصناف (items.quantity): ${inv.itemTotalMismatchesCount} · '
                'شذوذ تقييم WAC: ${inv.valuationAnomaliesCount}',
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
                  Text(
                    'جميع أزواج الأصناف والمخازن متطابقة تماماً عبر الطبقات الثلاث.',
                    style: TextStyle(fontSize: 12.5, color: green),
                  ),
                ],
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
    final border = AppColors.of(context, AppColors.border, AppColors.dBorder);
    final text2 = AppColors.of(context, AppColors.text2, AppColors.dText2);
    final ok = p.isMatched;

    return Container(
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: ok ? border : danger.withValues(alpha: 0.5),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                ok ? Icons.check_circle_rounded : Icons.error_rounded,
                size: 16,
                color: ok ? green : danger,
              ),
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
            '| إجمالي الصنف: ${_fmtQty(p.itemTotalQty)} (مجموع المخازن: ${_fmtQty(p.warehouseSumQty)})',
            style: TextStyle(fontSize: 11.5, color: ok ? text2 : danger),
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

  Widget _buildSyncSection(BuildContext context, SyncHealthSnapshot sync) {
    final green = AppColors.of(context, AppColors.green, AppColors.dGreen);
    final danger = AppColors.of(context, AppColors.danger, AppColors.dDanger);
    final accent = AppColors.of(context, AppColors.accent, AppColors.dAccent);
    final primary =
        AppColors.of(context, AppColors.primary, AppColors.dPrimary);
    final text2 = AppColors.of(context, AppColors.text2, AppColors.dText2);

    final outdated = sync.outdatedDevices;
    final protocolIsV2 = sync.protocolMode == kLedgerProtocolModeV2Immutable;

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
              'المعلّقة (pending): ${sync.pendingCount} · قيد الإرسال (syncing): ${sync.syncingCount} · '
              'الحجر الصحي: ${sync.quarantineCount} · مراجعة يدوية: ${sync.quarantineFailedManualCount}',
              style: TextStyle(fontSize: 12, color: text2, height: 1.45),
            ),
            const SizedBox(height: 8),
            Text(
              'وضع البروتوكول الحالي: ${sync.protocolMode} · '
              'وضع العملية الواحدة الفعلي: ${sync.isSingleOpActive ? 'مفعّل' : 'متوقف (legacy_compatible)'}',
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
                  ? 'جميع الأجهزة النشطة تدعم الإصدار >= $kLedgerProtocolMinSingleOpVersion — المنشأة جاهزة لتفعيل v2_immutable.'
                  : 'يوجد ${outdated.length} جهاز قديم/غير معروف الإصدار يمنع تفعيل v2_immutable (أقل إصدار مطلوب: $kLedgerProtocolMinSingleOpVersion).',
              style: TextStyle(
                fontSize: 12,
                color: outdated.isEmpty ? green : accent,
                fontWeight: FontWeight.w600,
                height: 1.45,
              ),
            ),
            const SizedBox(height: 10),
            const Text(
              'الأجهزة النشطة وإصداراتها:',
              style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 6),
            if (sync.activeDevices.isEmpty)
              Text(
                'لا توجد أجهزة مسجّلة في جدول devices محلياً بعد.',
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
                  subtitle: Text(
                    'الإصدار: ${d.appVersion.isEmpty ? 'غير معروف' : d.appVersion}'
                    '${d.platform.isEmpty ? '' : ' · ${d.platform}'}',
                    style: TextStyle(fontSize: 11.5, color: text2),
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
