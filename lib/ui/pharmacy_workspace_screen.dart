import 'dart:convert';

import 'package:flutter/foundation.dart' show debugPrint;

import 'package:flutter/material.dart';

import '../core/rbac.dart';
import '../core/pharmacy_rules.dart';
import '../data/pharmacy_repository.dart';
import 'barcode_scanner.dart';
import 'pharmacy_pos_screen.dart';
import 'pharmacy_theme.dart';
import '../core/l10n.dart';

T? _wsFindFirst<T>(Iterable<T> items, bool Function(T) test) {
  for (final item in items) {
    if (test(item)) return item;
  }
  return null;
}

String _wsNextDocNo(String prefix, Iterable<String> existing) {
  var maxNum = 0;
  final re = RegExp(r'(\d+)$');
  for (final no in existing) {
    final m = re.firstMatch(no.trim());
    if (m != null) {
      final n = int.tryParse(m.group(1) ?? '') ?? 0;
      if (n > maxNum) maxNum = n;
    }
  }
  return '$prefix-${(maxNum + 1).toString().padLeft(5, '0')}';
}

/// مساحة عمل نظام إدارة الصيدليات والمستلزمات الطبية (Onyx Pro ERP).
class PharmacyWorkspaceScreen extends StatefulWidget {
  final PharmacyRepository repository;
  final EffectivePermissions permissions;
  final String currentPharmacist;
  final String? workspaceTitle;
  final String facilityName;
  final String? deviceId;
  final bool isLocalStandalone;
  final bool? canManageWarehouses;
  final VoidCallback? onOpenSettings;
  final VoidCallback? onOpenSyncOps;
  final VoidCallback? onOpenBackup;
  final VoidCallback? onOpenGroup;
  final VoidCallback? onSwitchWorkspace;
  final VoidCallback? onOpenCustomers;
  final VoidCallback? onOpenSuppliers;
  final VoidCallback? onOpenVouchers;
  final VoidCallback? onOpenWarehouses;
  final VoidCallback? onOpenCashboxes;
  final VoidCallback? onOpenReports;

  const PharmacyWorkspaceScreen({
    super.key,
    required this.repository,
    required this.permissions,
    required this.currentPharmacist,
    this.workspaceTitle,
    this.facilityName = 'المركز الرئيسي - الإدارة العامة',
    this.deviceId,
    this.isLocalStandalone = false,
    this.canManageWarehouses,
    this.onOpenSettings,
    this.onOpenSyncOps,
    this.onOpenBackup,
    this.onOpenGroup,
    this.onSwitchWorkspace,
    this.onOpenCustomers,
    this.onOpenSuppliers,
    this.onOpenVouchers,
    this.onOpenWarehouses,
    this.onOpenCashboxes,
    this.onOpenReports,
  });

  @override
  State<PharmacyWorkspaceScreen> createState() => _PharmacyWorkspaceScreenState();
}

class _PharmacyWorkspaceScreenState extends State<PharmacyWorkspaceScreen> {
  // التبويبات: 0=POS, 1=Inventory, 2=Alerts, 3=Purchases, 4=Services/Accounts, 5=Clinical, 6=Operations
  int _activeTab = 0;
  bool _loading = true;
  // بيانات المستودع الفعلية
  List<PharmacyDrug> _drugs = [];
  List<PharmacyBatch> _batches = [];
  List<PharmacyInvoice> _invoices = [];
  List<PharmacyPurchaseRecord> _purchases = [];
  List<DrugMovementRecord> _movements = [];
  List<({int id, String name, bool isDefault})> _realWarehouses = [];
  List<({int id, String name, String currency, bool isMain})> _realCashboxes = [];
  List<({int id, String name, String kind, String phone, String currency})> _realCustomers = [];
  List<({int id, String name, String kind, String phone, String currency})> _realSuppliers = [];

  // حالة تبويب المخزون والتشغيلات
  String _invFilter = 'all'; // all | expired | soon | low | cold | controlled
  String _invQuery = '';
  String? _expandedDrugId;
  final TextEditingController _invSearchCtrl = TextEditingController();
  final ScrollController _invHScroll = ScrollController();

  // حالة تبويب البدائل والوصفات
  String _clinicalQuery = '';
  final TextEditingController _clinicalSearchCtrl = TextEditingController();

  bool get _canManageCatalog =>
      widget.permissions.isAdmin || widget.permissions.canManageItems;
  bool get _effectiveLocked => !widget.permissions.isAdmin;
  String get _effectiveDeviceId {
    final d = (widget.deviceId ?? widget.repository.deviceId).trim();
    return d.isEmpty ? 'PH-POS-01' : d;
  }

  @override
  void initState() {
    super.initState();
    _loadAllData();
  }

  @override
  void dispose() {
    _invSearchCtrl.dispose();
    _invHScroll.dispose();
    _clinicalSearchCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadAllData() async {
    if (!mounted) return;
    setState(() => _loading = true);
    try {
      await widget.repository.purgeUnusedDemoData();
      final results = await Future.wait([
        widget.repository.getDrugs(permissions: widget.permissions),
        widget.repository.getBatches(permissions: widget.permissions),
        widget.repository.getInvoices(permissions: widget.permissions),
        widget.repository.getPurchases(permissions: widget.permissions),
        widget.repository.getMovements(permissions: widget.permissions),
        widget.repository.getRealWarehouses(),
        widget.repository.getRealCashboxes(),
        widget.repository.getRealAccounts(kind: 'customer'),
        widget.repository.getRealAccounts(kind: 'supplier'),
      ]);
      if (!mounted) return;
      final drugs = results[0] as List<PharmacyDrug>;
      setState(() {
        _drugs = drugs;
        _batches = results[1] as List<PharmacyBatch>;
        _invoices = results[2] as List<PharmacyInvoice>;
        _purchases = results[3] as List<PharmacyPurchaseRecord>;
        _movements = results[4] as List<DrugMovementRecord>;
        _realWarehouses = results[5] as List<({int id, String name, bool isDefault})>;
        _realCashboxes = results[6] as List<({int id, String name, String currency, bool isMain})>;
        _realCustomers = results[7] as List<({int id, String name, String kind, String phone, String currency})>;
        _realSuppliers = results[8] as List<({int id, String name, String kind, String phone, String currency})>;
        if (_expandedDrugId == null && drugs.isNotEmpty) {
          _expandedDrugId = drugs.first.id;
        }
      });
    } catch (e) {
      _showToast('تعذّر تحميل بيانات الصيدلية: $e', isError: true);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  void _showToast(String msg, {bool isError = false, bool isSuccess = false}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).hideCurrentSnackBar();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(msg, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
        backgroundColor: isError
            ? PharmacyTheme.statusCritical
            : isSuccess
                ? PharmacyTheme.saveGreen
                : PharmacyTheme.primary,
        behavior: SnackBarBehavior.floating,
        duration: const Duration(seconds: 3),
      ),
    );
  }

  ({int expired, int soon, int low, int total}) _computeAlerts() {
    var expired = 0;
    var soon = 0;
    for (final b in _batches) {
      if (b.baseUnitsQty <= 0) continue;
      final st = classifyExpiry(b.expiryDate);
      if (st == ExpiryStatus.expired) {
        expired++;
      } else if (st == ExpiryStatus.critical30 || st == ExpiryStatus.soon90) {
        soon++;
      }
    }
    final low = _drugs.where((d) {
      final sellable = sellableBaseUnits(_batches, d.id);
      return sellable < d.minStockBoxes * baseUnitsPerBox(d);
    }).length;
    return (expired: expired, soon: soon, low: low, total: expired + soon + low);
  }

  // ---------------------------------------------------------------------------
  // التخطيط الرئيسي (رأس كحلي متدرج + شريط تبويبات المجلدات الكلاسيكي)
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final alerts = _computeAlerts();
    return PharmacyTheme.wrapLight(
      context,
      Directionality(
        textDirection: context.l10n.textDirection,
        child: Scaffold(
          backgroundColor: PharmacyTheme.bgCanvas,
          body: SafeArea(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _buildTopHeaderBanner(alerts),
                _buildFolderTabBar(alerts.total),
                Expanded(
                  child: _loading
                      ? const Center(
                          child: CircularProgressIndicator(color: PharmacyTheme.primary),
                        )
                      : _buildActiveTabContent(),
                ),
                if (MediaQuery.of(context).size.width >= 900) _buildShortcutFooterBar(),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildTopHeaderBanner(({int expired, int soon, int low, int total}) alerts) {
    final title = (widget.workspaceTitle ?? '').trim().isNotEmpty
        ? widget.workspaceTitle!.trim()
        : widget.facilityName;
    final hasMenu = widget.onOpenSettings != null ||
        widget.onOpenSyncOps != null ||
        widget.onOpenBackup != null ||
        widget.onOpenGroup != null ||
        widget.onSwitchWorkspace != null ||
        widget.onOpenCustomers != null ||
        widget.onOpenSuppliers != null ||
        widget.onOpenVouchers != null ||
        widget.onOpenWarehouses != null ||
        widget.onOpenCashboxes != null ||
        widget.onOpenReports != null;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          colors: [PharmacyTheme.primary, PharmacyTheme.primaryGradientEnd],
          begin: Alignment.centerRight,
          end: Alignment.centerLeft,
        ),
        border: Border(bottom: BorderSide(color: PharmacyTheme.primaryDark)),
      ),
      child: Row(
        children: [
          const Icon(Icons.local_pharmacy_outlined, size: 16, color: Colors.white),
          const SizedBox(width: 6),
          Flexible(
            child: Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w700,
                color: Colors.white,
              ),
            ),
          ),
          const SizedBox(width: 10),
          _headerStat('أصناف', '${_drugs.length}', Colors.white),
          const SizedBox(width: 8),
          _headerStat('منتهي', '${alerts.expired}', const Color(0xFFFECACA)),
          const SizedBox(width: 8),
          _headerStat('نواقص', '${alerts.low}', const Color(0xFFFDE68A)),
          const SizedBox(width: 8),
          InkWell(
            onTap: _loadAllData,
            borderRadius: BorderRadius.circular(2),
            child: Container(
              padding: const EdgeInsets.all(4),
              decoration: BoxDecoration(
                color: Colors.white.withOpacity(0.12),
                borderRadius: BorderRadius.circular(2),
                border: Border.all(color: Colors.white.withOpacity(0.24)),
              ),
              child: const Icon(Icons.refresh, size: 14, color: Colors.white),
            ),
          ),
          if (hasMenu) ...[
            const SizedBox(width: 6),
            PopupMenuButton<String>(
              key: const ValueKey('pharmacy_admin_menu'),
              tooltip: context.tr('الخدمات والإدارة'),
              padding: EdgeInsets.zero,
              position: PopupMenuPosition.under,
              offset: const Offset(0, 3),
              color: Colors.white,
              surfaceTintColor: Colors.transparent,
              elevation: 4,
              menuPadding: const EdgeInsets.symmetric(vertical: 2),
              constraints: const BoxConstraints(minWidth: 168, maxWidth: 208),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(3),
                side: const BorderSide(color: PharmacyTheme.borderOuter),
              ),
              onSelected: (val) {
                switch (val) {
                  case 'customers':
                    widget.onOpenCustomers?.call();
                  case 'suppliers':
                    widget.onOpenSuppliers?.call();
                  case 'vouchers':
                    widget.onOpenVouchers?.call();
                  case 'warehouses':
                    widget.onOpenWarehouses?.call();
                  case 'cashboxes':
                    widget.onOpenCashboxes?.call();
                  case 'reports':
                    widget.onOpenReports?.call();
                  case 'sync':
                    widget.onOpenSyncOps?.call();
                  case 'group':
                    widget.onOpenGroup?.call();
                  case 'backup':
                    widget.onOpenBackup?.call();
                  case 'settings':
                    widget.onOpenSettings?.call();
                  case 'workspace':
                    widget.onSwitchWorkspace?.call();
                }
              },
              itemBuilder: (_) {
                final opsItems = <PopupMenuEntry<String>>[
                  if (widget.onOpenCustomers != null)
                    _adminMenuItem('customers', 'العملاء والديون', Icons.people_outline),
                  if (widget.onOpenSuppliers != null)
                    _adminMenuItem('suppliers', 'الموردون والموزعون', Icons.local_shipping_outlined),
                  if (widget.onOpenVouchers != null)
                    _adminMenuItem('vouchers', 'سندات القبض والصرف', Icons.receipt_long_outlined),
                  if (widget.onOpenWarehouses != null)
                    _adminMenuItem('warehouses', 'المخازن', Icons.warehouse_outlined),
                  if (widget.onOpenCashboxes != null)
                    _adminMenuItem('cashboxes', 'الصناديق والخزائن', Icons.account_balance_wallet_outlined),
                  if (widget.onOpenReports != null)
                    _adminMenuItem('reports', 'التقارير المالية', Icons.bar_chart_outlined),
                ];
                final sysItems = <PopupMenuEntry<String>>[
                  if (widget.onOpenSyncOps != null)
                    _adminMenuItem('sync', 'المزامنة السحابية', Icons.cloud_sync_outlined),
                  if (widget.onOpenGroup != null)
                    _adminMenuItem('group', 'إدارة الأجهزة والمجموعة', Icons.devices_outlined),
                  if (widget.onOpenBackup != null)
                    _adminMenuItem('backup', 'النسخ الاحتياطي', Icons.backup_outlined),
                  if (widget.onSwitchWorkspace != null)
                    _adminMenuItem('workspace', 'تبديل المنشأة', Icons.swap_horiz),
                  if (widget.onOpenSettings != null)
                    _adminMenuItem('settings', 'الإعدادات', Icons.settings_outlined),
                ];
                return [
                  ...opsItems,
                  if (opsItems.isNotEmpty && sysItems.isNotEmpty)
                    const PopupMenuDivider(height: 6),
                  ...sysItems,
                ];
              },
              child: Container(
                padding: const EdgeInsets.all(4),
                decoration: BoxDecoration(
                  color: Colors.white.withOpacity(0.12),
                  borderRadius: BorderRadius.circular(2),
                  border: Border.all(color: Colors.white.withOpacity(0.24)),
                ),
                child: const Icon(Icons.more_vert, size: 14, color: Colors.white),
              ),
            ),
          ],
        ],
      ),
    );
  }

  PopupMenuItem<String> _adminMenuItem(String value, String label, IconData icon) {
    return PopupMenuItem<String>(
      value: value,
      height: 34,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 22,
            height: 22,
            decoration: BoxDecoration(
              color: PharmacyTheme.bgPanel,
              borderRadius: BorderRadius.circular(2),
              border: Border.all(color: PharmacyTheme.borderInner),
            ),
            child: Icon(icon, size: 13, color: PharmacyTheme.primary),
          ),
          const SizedBox(width: 8),
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                color: PharmacyTheme.textDark,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _headerStat(String label, String val, Color valueColor) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text('$label: ', style: const TextStyle(fontSize: 10.5, color: PharmacyTheme.textLightBlue)),
        Text(
          val,
          style: TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w700,
            color: valueColor,
            fontFeatures: PharmacyTheme.tabular,
          ),
        ),
      ],
    );
  }

  Widget _buildFolderTabBar(int alertCount) {
    final tabs = [
      (0, 'نقطة البيع', Icons.shopping_cart_outlined, 0),
      (1, 'المخزون', Icons.inventory_2_outlined, 0),
      (2, 'التنبيهات', Icons.warning_amber_rounded, alertCount),
      (3, 'المشتريات', Icons.layers_outlined, 0),
      (4, 'العملاء والإدارة', Icons.groups_outlined, 0),
      (5, 'البدائل', Icons.medication_outlined, 0),
      (
        6,
        'الحركات والربحية',
        Icons.receipt_long_outlined,
        0,
      ),
    ];

    return Container(
      decoration: const BoxDecoration(
        color: PharmacyTheme.bgTabBar,
        border: Border(bottom: BorderSide(color: PharmacyTheme.borderOuter)),
      ),
      padding: const EdgeInsets.only(right: 6, left: 6, top: 4),
      child: Row(
        children: [
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: tabs.map((t) {
                  final active = _activeTab == t.$1;
                  return Padding(
                    padding: const EdgeInsets.only(left: 2),
                    child: InkWell(
                      onTap: () => setState(() => _activeTab = t.$1),
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                        decoration: BoxDecoration(
                          color: active ? PharmacyTheme.bgCanvas : PharmacyTheme.bgToolbar,
                          borderRadius: const BorderRadius.vertical(top: Radius.circular(3)),
                          border: Border(
                            top: BorderSide(
                              color: active ? PharmacyTheme.borderOuter : Colors.transparent,
                            ),
                            left: BorderSide(
                              color: active ? PharmacyTheme.borderOuter : Colors.transparent,
                            ),
                            right: BorderSide(
                              color: active ? PharmacyTheme.borderOuter : Colors.transparent,
                            ),
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              t.$3,
                              size: 13,
                              color: active ? PharmacyTheme.primary : PharmacyTheme.textLabel,
                            ),
                            const SizedBox(width: 5),
                            Text(
                              t.$2,
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w700,
                                color: active ? PharmacyTheme.primary : PharmacyTheme.textLabel,
                              ),
                            ),
                            if (t.$4 > 0) ...[
                              const SizedBox(width: 4),
                              Text(
                                '(${t.$4})',
                                style: const TextStyle(
                                  fontSize: 10,
                                  fontWeight: FontWeight.w700,
                                  color: PharmacyTheme.statusCriticalDark,
                                  fontFeatures: PharmacyTheme.tabular,
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                  );
                }).toList(),
              ),
            ),
          ),
          if (!widget.isLocalStandalone && MediaQuery.of(context).size.width >= 900)
            Padding(
              padding: const EdgeInsets.only(bottom: 5, right: 8),
              child: Text(
                'المستخدم: ${widget.currentPharmacist}',
                style: const TextStyle(
                  fontSize: 10,
                  color: Color(0xFF335270),
                  fontWeight: FontWeight.w600,
                  fontFeatures: PharmacyTheme.tabular,
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildShortcutFooterBar() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: const BoxDecoration(
        color: PharmacyTheme.primaryDark,
        border: Border(top: BorderSide(color: Color(0xFF092138))),
      ),
      child: const Wrap(
        spacing: 12,
        runSpacing: 2,
        alignment: WrapAlignment.spaceBetween,
        children: [
          Wrap(
            spacing: 10,
            children: [
              _ShortcutChip('F2', 'جديد'),
              _ShortcutChip('F3', 'بحث وباركود'),
              _ShortcutChip('F6', 'الوحدة'),
              _ShortcutChip('F8', 'تعليق'),
              _ShortcutChip('F9', 'حفظ وترحيل'),
              _ShortcutChip('F10', 'طباعة'),
            ],
          ),
          Text(
            'مسح الباركود نشط',
            style: TextStyle(fontSize: 10, color: Color(0xFFA8C6E2)),
          ),
        ],
      ),
    );
  }

  Widget _buildActiveTabContent() {
    return switch (_activeTab) {
      0 => PharmacyPosScreen(
          repository: widget.repository,
          permissions: widget.permissions,
          currentPharmacist: widget.currentPharmacist,
          facilityName: widget.facilityName,
          deviceId: _effectiveDeviceId,
          isLocalStandalone: widget.isLocalStandalone,
          lockPrices: _effectiveLocked,
          canManageWarehouses: widget.canManageWarehouses,
          drugsOverride: _drugs,
          batchesOverride: _batches,
          invoicesOverride: _invoices,
          realWarehouses: _realWarehouses,
          realCashboxes: _realCashboxes,
          realCustomers: _realCustomers,
          onDataChanged: _loadAllData,
          onOpenInventoryTab: () => setState(() => _activeTab = 1),
        ),
      1 => _buildInventoryTab(),
      2 => _buildAlertsTab(),
      3 => _buildPurchasesTab(),
      4 => _buildServicesAndAccountsTab(),
      5 => _buildClinicalTab(),
      _ => _buildOperationsTab(),
    };
  }

  Widget _buildServicesAndAccountsTab() {
    final services = <({
      String title,
      String subtitle,
      IconData icon,
      Color color,
      VoidCallback? onTap,
    })>[
      (
        title: 'العملاء والديون',
        subtitle: 'إدارة العملاء، المبيعات الآجلة، كشوفات الحسابات (${_realCustomers.length})',
        icon: Icons.people_alt_outlined,
        color: PharmacyTheme.primary,
        onTap: widget.onOpenCustomers,
      ),
      (
        title: 'الموردون والموزعون',
        subtitle: 'شركات الأدوية والموزعون وأرصدة المشتريات (${_realSuppliers.length})',
        icon: Icons.local_shipping_outlined,
        color: PharmacyTheme.saveGreen,
        onTap: widget.onOpenSuppliers,
      ),
      (
        title: 'سندات القبض والصرف',
        subtitle: 'تحصيل الديون من العملاء أو سداد مستحقات الموردين',
        icon: Icons.receipt_long_outlined,
        color: const Color(0xFF1D4ED8),
        onTap: widget.onOpenVouchers,
      ),
      (
        title: 'المخازن الحقيقية',
        subtitle: 'عرض وإدارة مخازن الصيدلية (${_realWarehouses.length})',
        icon: Icons.warehouse_outlined,
        color: const Color(0xFF0F766E),
        onTap: widget.onOpenWarehouses,
      ),
      (
        title: 'الصناديق والخزائن',
        subtitle: 'إدارة أدراج الكاشير والصناديق (${_realCashboxes.length})',
        icon: Icons.account_balance_wallet_outlined,
        color: const Color(0xFF9333EA),
        onTap: widget.onOpenCashboxes,
      ),
      (
        title: 'التقارير المالية',
        subtitle: 'الأرباح، المبيعات، الديون وحركة المخزون',
        icon: Icons.analytics_outlined,
        color: PharmacyTheme.statusWarning,
        onTap: widget.onOpenReports,
      ),
      if (widget.onOpenBackup != null)
        (
          title: 'النسخ الاحتياطي',
          subtitle: 'حفظ واستعادة بيانات الصيدلية بأمان',
          icon: Icons.backup_outlined,
          color: const Color(0xFF334155),
          onTap: widget.onOpenBackup,
        ),
      if (widget.onOpenSyncOps != null)
        (
          title: 'المزامنة السحابية',
          subtitle: 'متابعة المزامنة بين أجهزة الصيدلية',
          icon: Icons.sync_outlined,
          color: const Color(0xFF0284C7),
          onTap: widget.onOpenSyncOps,
        ),
    ];

    return SingleChildScrollView(
      padding: const EdgeInsets.all(10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.all(10),
            decoration: PharmacyTheme.panelBox(),
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                const Text(
                  'إضافة سريعة للحسابات (عملاء / موردون / موزعون)',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: PharmacyTheme.primaryDark,
                  ),
                ),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    PharmacyToolButton(
                      icon: Icons.person_add_alt_1,
                      label: 'عميل جديد / دين',
                      bg: PharmacyTheme.saveGreen,
                      fg: Colors.white,
                      border: PharmacyTheme.saveGreenDark,
                      onPressed: () => _openQuickAddAccountDialog('customer'),
                    ),
                    PharmacyToolButton(
                      icon: Icons.local_shipping_outlined,
                      label: 'مورد / موزع جديد',
                      bg: PharmacyTheme.primary,
                      fg: Colors.white,
                      border: PharmacyTheme.primaryDark,
                      onPressed: () => _openQuickAddAccountDialog('supplier'),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),
          LayoutBuilder(
            builder: (context, constraints) {
              final cols = constraints.maxWidth >= 900
                  ? 4
                  : constraints.maxWidth >= 600
                      ? 2
                      : 1;
              const spacing = 8.0;
              final cardW = (constraints.maxWidth - spacing * (cols - 1)) / cols;
              return Wrap(
                spacing: spacing,
                runSpacing: spacing,
                children: services.map((svc) {
                  return SizedBox(
                    width: cardW,
                    child: InkWell(
                      onTap: svc.onTap,
                      borderRadius: BorderRadius.circular(3),
                      child: Container(
                        padding: const EdgeInsets.all(12),
                        decoration: PharmacyTheme.panelBox(color: Colors.white),
                        child: Row(
                          children: [
                            Container(
                              width: 36,
                              height: 36,
                              decoration: BoxDecoration(
                                color: svc.color.withOpacity(0.10),
                                borderRadius: BorderRadius.circular(3),
                                border: Border.all(color: svc.color.withOpacity(0.25)),
                              ),
                              child: Icon(svc.icon, color: svc.color, size: 19),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    svc.title,
                                    style: const TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w700,
                                      color: PharmacyTheme.textDark,
                                    ),
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    svc.subtitle,
                                    style: const TextStyle(
                                      fontSize: 10.5,
                                      color: PharmacyTheme.textMuted,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const Icon(Icons.chevron_left, size: 18, color: PharmacyTheme.textMuted),
                          ],
                        ),
                      ),
                    ),
                  );
                }).toList(),
              );
            },
          ),
        ],
      ),
    );
  }

  Future<void> _openQuickAddAccountDialog(String kind) async {
    final isSupplier = kind == 'supplier';
    final nameCtrl = TextEditingController();
    final phoneCtrl = TextEditingController();
    final balanceCtrl = TextEditingController();
    final notesCtrl = TextEditingController();
    await showDialog<void>(
      context: context,
      builder: (ctx) => PharmacyTheme.wrapLight(
        ctx,
        Directionality(
          textDirection: ctx.l10n.textDirection,
          child: AlertDialog(
            backgroundColor: Colors.white,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(3)),
          title: Text(
            isSupplier ? 'إضافة مورد / موزع جديد' : 'إضافة عميل جديد',
            style: const TextStyle(
              fontSize: 13.5,
              fontWeight: FontWeight.w700,
              color: PharmacyTheme.primaryDark,
            ),
          ),
          content: SizedBox(
            width: 340,
            child: SingleChildScrollView(
              child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: nameCtrl,
                  decoration: InputDecoration(
                    isDense: true,
                    labelText: isSupplier ? 'اسم المورد أو الموزع *' : 'اسم العميل *',
                    border: const OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: phoneCtrl,
                  keyboardType: TextInputType.phone,
                  decoration: InputDecoration(
                    isDense: true,
                    labelText: ctx.tr('رقم الهاتف / واتساب'),
                    border: const OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: balanceCtrl,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  decoration: InputDecoration(
                    isDense: true,
                    labelText: isSupplier ? 'رصيد افتتاحي مستحق للمورد (له)' : 'رصيد / دين افتتاحي على العميل',
                    border: const OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: notesCtrl,
                  decoration: InputDecoration(
                    isDense: true,
                    labelText: ctx.tr('ملاحظات (اختياري)'),
                    border: const OutlineInputBorder(),
                  ),
                ),
              ],
            ),
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.of(ctx).pop(), child: Text(ctx.tr('إلغاء'))),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: PharmacyTheme.saveGreen,
                foregroundColor: Colors.white,
              ),
              onPressed: () async {
                final name = nameCtrl.text.trim();
                if (name.isEmpty) {
                  _showToast('يرجى إدخال الاسم أولاً.', isError: true);
                  return;
                }
                final parsedOpening = double.tryParse(balanceCtrl.text.trim()) ?? 0;
                final opening = isSupplier && parsedOpening > 0 ? -parsedOpening : parsedOpening;
                try {
                  await widget.repository.createQuickAccount(
                    name: name,
                    kind: kind,
                    phone: phoneCtrl.text.trim(),
                    openingBalance: opening,
                    notes: notesCtrl.text.trim(),
                  );
                  if (ctx.mounted) Navigator.of(ctx).pop();
                  await _loadAllData();
                  _showToast(
                    isSupplier ? 'تم إضافة المورد «$name» بنجاح.' : 'تم إضافة العميل «$name» بنجاح.',
                  );
                } catch (e) {
                  _showToast('تعذّر الحفظ: $e', isError: true);
                }
              },
              child: Text(ctx.tr('حفظ')),
            ),
          ],
        ),
        ),
      ),
    );
    nameCtrl.dispose();
    phoneCtrl.dispose();
    balanceCtrl.dispose();
    notesCtrl.dispose();
  }

  // ===========================================================================
  // التبويب 2: المخزون والتشغيلات (جدول Onyx Pro ERP + سجل تشغيلات متداخل)
  // ===========================================================================

  Widget _buildInventoryTab() {
    final q = _invQuery.trim().toLowerCase();
    final filtered = _drugs.map((drug) {
      final drugBatches = sortBatchesFEFO(_batches.where((b) => b.drugId == drug.id).toList());
      final sellable = sellableBaseUnits(_batches, drug.id);
      final total = totalBaseUnits(_batches, drug.id);
      final minBase = drug.minStockBoxes * baseUnitsPerBox(drug);
      final hasExpired = drugBatches.any(
        (b) => b.baseUnitsQty > 0 && classifyExpiry(b.expiryDate) == ExpiryStatus.expired,
      );
      final hasSoon = drugBatches.any((b) {
        final s = classifyExpiry(b.expiryDate);
        return b.baseUnitsQty > 0 && (s == ExpiryStatus.critical30 || s == ExpiryStatus.soon90);
      });
      final earliestValid = _wsFindFirst(
        drugBatches,
        (b) => !b.quarantined && b.baseUnitsQty > 0 && classifyExpiry(b.expiryDate) != ExpiryStatus.expired,
      );
      final isLow = drugBatches.isNotEmpty && minBase > 0 && sellable < minBase;
      return (
        drug: drug,
        drugBatches: drugBatches,
        sellable: sellable,
        total: total,
        hasExpired: hasExpired,
        hasSoon: hasSoon,
        earliestValid: earliestValid,
        isLow: isLow,
      );
    }).where((r) {
      if (_invFilter == 'expired' && !r.hasExpired) return false;
      if (_invFilter == 'soon' && !r.hasSoon) return false;
      if (_invFilter == 'low' && !r.isLow) return false;
      if (_invFilter == 'cold' && !r.drug.coldChain) return false;
      if (_invFilter == 'controlled' && r.drug.controlLevel == DrugControlLevel.otc) return false;
      if (q.isEmpty) return true;
      return r.drug.code.toLowerCase().contains(q) ||
          r.drug.tradeName.toLowerCase().contains(q) ||
          r.drug.scientificName.toLowerCase().contains(q) ||
          r.drug.manufacturer.toLowerCase().contains(q) ||
          r.drug.shelfLocation.toLowerCase().contains(q) ||
          r.drugBatches.any((b) => b.batchNo.toLowerCase().contains(q));
    }).toList();

    const double invTableWidth = 1152;

    return SingleChildScrollView(
      padding: const EdgeInsets.all(6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // شريط الفلترة والبحث وإضافة صنف
          Container(
            padding: const EdgeInsets.all(6),
            decoration: PharmacyTheme.innerBox(color: PharmacyTheme.bgToolbar),
            child: Wrap(
              spacing: 6,
              runSpacing: 6,
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Wrap(
                  spacing: 4,
                  runSpacing: 4,
                  children: [
                    _filterChip('all', 'الكل'),
                    _filterChip('expired', 'منتهي الصلاحية'),
                    _filterChip('soon', 'قريب الانتهاء'),
                    _filterChip('low', 'النواقص'),
                    _filterChip('cold', 'سلسلة التبريد'),
                    _filterChip('controlled', 'بوصفة / مراقب'),
                  ],
                ),
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Material(
                          color: PharmacyTheme.primary,
                          borderRadius: BorderRadius.circular(2),
                          child: InkWell(
                            key: const ValueKey('pharmacy_inv_scan_barcode'),
                            borderRadius: BorderRadius.circular(2),
                            onTap: () async {
                              FocusManager.instance.primaryFocus?.unfocus();
                              try {
                                final code = await scanBarcode(context);
                                if (!mounted || code == null) return;
                                final cleaned = code.trim();
                                if (cleaned.isEmpty) return;
                                setState(() {
                                  _invSearchCtrl.text = cleaned;
                                  _invQuery = cleaned;
                                });
                              } catch (e) {
                                _showToast('تعذّر فتح ماسح الباركود: $e', isError: true);
                              }
                            },
                            child: const SizedBox(
                              width: 34,
                              height: 30,
                              child: Icon(
                                Icons.qr_code_scanner,
                                size: 17,
                                color: Colors.white,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 4),
                        SizedBox(
                          width: 224,
                          height: 30,
                          child: TextField(
                            controller: _invSearchCtrl,
                            onChanged: (v) => setState(() => _invQuery = v),
                            cursorColor: PharmacyTheme.primary,
                            style: const TextStyle(fontSize: 11, color: PharmacyTheme.textDark),
                            decoration: PharmacyTheme.erpFieldDecoration(
                              hint: 'بحث باسم الصنف / الباركود / التشغيلة',
                              borderColor: PharmacyTheme.borderOuter,
                              prefixIcon: const Icon(Icons.search, size: 14, color: PharmacyTheme.textMuted),
                              suffixIcon: _invQuery.isNotEmpty
                                  ? InkWell(
                                      onTap: () => setState(() {
                                        _invSearchCtrl.clear();
                                        _invQuery = '';
                                      }),
                                      child: const Icon(Icons.close, size: 14, color: PharmacyTheme.textMuted),
                                    )
                                  : null,
                            ),
                          ),
                        ),
                      ],
                    ),
                    PharmacyToolButton(
                      icon: Icons.add,
                      label: 'إضافة صنف جديد',
                      bg: PharmacyTheme.saveGreen,
                      fg: Colors.white,
                      border: PharmacyTheme.saveGreenDark,
                      onPressed: _canManageCatalog ? _openAddDrugDialog : null,
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 6),
          // جدول المخزون المضغوط مع Batch Ledger المتداخل
          Container(
            decoration: PharmacyTheme.panelBox(color: Colors.white),
            child: Scrollbar(
              controller: _invHScroll,
              thumbVisibility: true,
              child: SingleChildScrollView(
                controller: _invHScroll,
                scrollDirection: Axis.horizontal,
                child: SizedBox(
                  width: invTableWidth,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      const Row(
                        children: [
                          PharmacyHeaderCell(text: '', width: 28, align: TextAlign.center),
                          PharmacyHeaderCell(text: 'رقم الصنف', width: 78),
                          PharmacyHeaderCell(text: 'الاسم التجاري / التركيز', width: 224),
                          PharmacyHeaderCell(text: 'المادة الفعالة', width: 136),
                          PharmacyHeaderCell(text: 'الرقابة', width: 92, align: TextAlign.center),
                          PharmacyHeaderCell(text: 'الرف', width: 52, align: TextAlign.center),
                          PharmacyHeaderCell(text: 'التشغيلات', width: 62, align: TextAlign.center),
                          PharmacyHeaderCell(text: 'الرصيد الصالح', width: 144),
                          PharmacyHeaderCell(text: 'أقرب صلاحية', width: 94, align: TextAlign.center),
                          PharmacyHeaderCell(text: 'سعر العلبة', width: 78, align: TextAlign.left),
                          PharmacyHeaderCell(text: 'إجراء', width: 164, align: TextAlign.center, showLeftBorder: false),
                        ],
                      ),
                      if (filtered.isEmpty)
                        const Padding(
                          padding: EdgeInsets.symmetric(vertical: 28),
                          child: Center(
                            child: Text(
                              'لا توجد أصناف مطابقة للفلتر أو البحث المحدد.',
                              style: TextStyle(fontSize: 11.5, color: PharmacyTheme.textMuted),
                            ),
                          ),
                        )
                      else
                        ...filtered.map((r) {
                          final expanded = _expandedDrugId == r.drug.id;
                          final hasNoBatches = r.drugBatches.isEmpty;
                          final expStatus = r.earliestValid != null
                              ? classifyExpiry(r.earliestValid!.expiryDate)
                              : (hasNoBatches
                                  ? ExpiryStatus.ok
                                  : ExpiryStatus.expired);
                          final rowBg = r.hasExpired
                              ? const Color(0xCCFEF2F2)
                              : r.isLow
                                  ? const Color(0xCCFFFBEB)
                                  : Colors.white;
                          final expColor = hasNoBatches
                              ? PharmacyTheme.textMuted
                              : (expStatus == ExpiryStatus.expired
                                  ? PharmacyTheme.statusCritical
                                  : (expStatus == ExpiryStatus.critical30 ||
                                          expStatus == ExpiryStatus.soon90)
                                      ? PharmacyTheme.statusWarning
                                      : PharmacyTheme.statusOk);
                          return Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              InkWell(
                                onTap: () => setState(() {
                                  _expandedDrugId = expanded ? null : r.drug.id;
                                }),
                                child: Container(
                                  height: 30,
                                  decoration: BoxDecoration(
                                    color: rowBg,
                                    border: const Border(
                                      bottom: BorderSide(color: PharmacyTheme.borderCell),
                                    ),
                                  ),
                                  child: Row(
                                    children: [
                                      Container(
                                        width: 28,
                                        alignment: Alignment.center,
                                        decoration: const BoxDecoration(
                                          border: Border(left: BorderSide(color: PharmacyTheme.borderCell)),
                                        ),
                                        child: Icon(
                                          expanded ? Icons.keyboard_arrow_down : Icons.chevron_left,
                                          size: 16,
                                          color: PharmacyTheme.primary,
                                        ),
                                      ),
                                      _gridCell(r.drug.code, 78, color: PharmacyTheme.primary, bold: true),
                                      Container(
                                        width: 224,
                                        padding: const EdgeInsets.symmetric(horizontal: 6),
                                        alignment: Alignment.centerRight,
                                        decoration: const BoxDecoration(
                                          border: Border(left: BorderSide(color: PharmacyTheme.borderCell)),
                                        ),
                                        child: Text.rich(
                                          TextSpan(
                                            children: [
                                              TextSpan(
                                                text: r.drug.tradeName,
                                                style: const TextStyle(fontWeight: FontWeight.w700, color: PharmacyTheme.textDark),
                                              ),
                                              TextSpan(
                                                text: '  (${r.drug.stripsPerBox}×${r.drug.unitsPerStrip})',
                                                style: const TextStyle(fontSize: 9.5, color: PharmacyTheme.textMuted),
                                              ),
                                            ],
                                          ),
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(fontSize: 10.5),
                                        ),
                                      ),
                                      _gridCell(r.drug.scientificName, 136, color: PharmacyTheme.textLabel),
                                      _gridCell(
                                        '${controlLabelAr(r.drug.controlLevel)}${r.drug.coldChain ? ' •تبريد' : ''}',
                                        92,
                                        align: TextAlign.center,
                                        fontSize: 10,
                                        color: r.drug.coldChain ? PharmacyTheme.primary : PharmacyTheme.textDark,
                                      ),
                                      _gridCell(r.drug.shelfLocation, 52, align: TextAlign.center),
                                      _gridCell('${r.drugBatches.length}', 62, align: TextAlign.center, bold: true),
                                      Container(
                                        width: 144,
                                        padding: const EdgeInsets.symmetric(horizontal: 6),
                                        alignment: Alignment.centerRight,
                                        decoration: const BoxDecoration(
                                          border: Border(left: BorderSide(color: PharmacyTheme.borderCell)),
                                        ),
                                        child: Text.rich(
                                          TextSpan(
                                            children: [
                                              TextSpan(
                                                text: formatBrokenStock(r.drug, r.sellable),
                                                style: const TextStyle(fontWeight: FontWeight.w700),
                                              ),
                                              if (r.isLow)
                                                const TextSpan(
                                                  text: ' (نقص)',
                                                  style: TextStyle(fontSize: 9.5, fontWeight: FontWeight.w700, color: PharmacyTheme.statusWarning),
                                                ),
                                              if (r.total > r.sellable)
                                                const TextSpan(
                                                  text: ' (محجور)',
                                                  style: TextStyle(fontSize: 9.5, fontWeight: FontWeight.w700, color: PharmacyTheme.statusCritical),
                                                ),
                                            ],
                                          ),
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(fontSize: 10.5, fontFeatures: PharmacyTheme.tabular),
                                        ),
                                      ),
                                      _gridCell(
                                        r.earliestValid?.expiryDate ?? (hasNoBatches ? 'بلا تشغيلة' : '—'),
                                        94,
                                        align: TextAlign.center,
                                        color: expColor,
                                        bold: true,
                                      ),
                                      _gridCell(
                                        formatMoney(r.drug.sellPriceBox),
                                        78,
                                        align: TextAlign.left,
                                        bold: true,
                                      ),
                                      Container(
                                        width: 164,
                                        alignment: Alignment.center,
                                        child: Row(
                                          mainAxisAlignment: MainAxisAlignment.center,
                                          children: [
                                            InkWell(
                                              onTap: _canManageCatalog ? () => _openReceiveBatchDialog(r.drug) : null,
                                              child: Container(
                                                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 3),
                                                decoration: BoxDecoration(
                                                  color: Colors.white,
                                                  borderRadius: BorderRadius.circular(2),
                                                  border: Border.all(color: PharmacyTheme.borderOuter),
                                                ),
                                                child: Row(
                                                  mainAxisSize: MainAxisSize.min,
                                                  children: [
                                                    Icon(
                                                      Icons.add_box_outlined,
                                                      size: 12,
                                                      color: _canManageCatalog
                                                          ? PharmacyTheme.primary
                                                          : PharmacyTheme.textMuted,
                                                    ),
                                                    const SizedBox(width: 2),
                                                    Text(
                                                      'استلام تشغيلة',
                                                      style: TextStyle(
                                                        fontSize: 9.2,
                                                        fontWeight: FontWeight.w700,
                                                        color: _canManageCatalog
                                                            ? PharmacyTheme.primary
                                                            : PharmacyTheme.textMuted,
                                                      ),
                                                    ),
                                                  ],
                                                ),
                                              ),
                                            ),
                                            const SizedBox(width: 4),
                                            Tooltip(
                                              message: 'تعديل الصنف',
                                              child: InkWell(
                                                onTap: _canManageCatalog ? () => _openEditDrugDialog(r.drug) : null,
                                                child: Container(
                                                  padding: const EdgeInsets.all(3),
                                                  decoration: BoxDecoration(
                                                    color: Colors.white,
                                                    borderRadius: BorderRadius.circular(2),
                                                    border: Border.all(color: PharmacyTheme.borderOuter),
                                                  ),
                                                  child: Icon(
                                                    Icons.edit_outlined,
                                                    size: 13,
                                                    color: _canManageCatalog
                                                        ? PharmacyTheme.primary
                                                        : PharmacyTheme.textMuted,
                                                  ),
                                                ),
                                              ),
                                            ),
                                            const SizedBox(width: 3),
                                            Tooltip(
                                              message: r.total > 0 ? 'تعطيل الصنف' : 'حذف / تعطيل الصنف',
                                              child: InkWell(
                                                onTap: _canManageCatalog
                                                    ? () => _confirmDeleteOrDeactivateDrug(r.drug, r.total)
                                                    : null,
                                                child: Container(
                                                  padding: const EdgeInsets.all(3),
                                                  decoration: BoxDecoration(
                                                    color: r.total > 0
                                                        ? PharmacyTheme.statusWarningBg
                                                        : PharmacyTheme.statusCriticalBg,
                                                    borderRadius: BorderRadius.circular(2),
                                                    border: Border.all(
                                                      color: r.total > 0
                                                          ? const Color(0xFFFCD34D)
                                                          : const Color(0xFFF2C2C2),
                                                    ),
                                                  ),
                                                  child: Icon(
                                                    r.total > 0 ? Icons.visibility_off_outlined : Icons.delete_outline,
                                                    size: 13,
                                                    color: _canManageCatalog
                                                        ? (r.total > 0
                                                            ? PharmacyTheme.statusWarning
                                                            : PharmacyTheme.statusCritical)
                                                        : PharmacyTheme.textMuted,
                                                  ),
                                                ),
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                              if (expanded) _buildBatchLedgerSubTable(r.drug, r.drugBatches),
                            ],
                          );
                        }),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildBatchLedgerSubTable(PharmacyDrug drug, List<PharmacyBatch> drugBatches) {
    final showCost = !_effectiveLocked;
    return Container(
      color: PharmacyTheme.bgSubBody,
      padding: const EdgeInsets.all(6),
      child: Container(
        decoration: PharmacyTheme.innerBox(color: Colors.white, radius: 2),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // شريط عنوان سجل التشغيلات
            Container(
              color: PharmacyTheme.bgSubHeader,
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    'سجل تشغيلات: ${drug.tradeName} (الأقرب صلاحية أولاً)',
                    style: const TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w700,
                      color: PharmacyTheme.primaryDark,
                    ),
                  ),
                  Text(
                    'باركود العلبة: ${drug.barcodeBox}${drug.barcodeStrip.isNotEmpty ? ' · الشريط: ${drug.barcodeStrip}' : ''}',
                    style: const TextStyle(
                      fontSize: 10,
                      color: PharmacyTheme.primaryDark,
                      fontFeatures: PharmacyTheme.tabular,
                    ),
                  ),
                ],
              ),
            ),
            // رأس أعمدة التشغيلات
            Container(
              color: PharmacyTheme.bgSubTableHead,
              height: 24,
              child: Row(
                children: [
                  _subHead('رقم التشغيلة', 110),
                  _subHead('الإنتاج', 86, align: TextAlign.center),
                  _subHead('الانتهاء', 86, align: TextAlign.center),
                  _subHead('المتبقي', 142),
                  if (showCost) _subHead('تكلفة العلبة', 84, align: TextAlign.left),
                  _subHead('المورد', showCost ? 132 : 216),
                  _subHead('الحالة', 112, align: TextAlign.center),
                  const Expanded(
                    child: Center(
                      child: Text(
                        'تحكم',
                        style: TextStyle(fontSize: 10, fontWeight: FontWeight.w700, color: Color(0xFF234361)),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            if (drugBatches.isEmpty)
              const Padding(
                padding: EdgeInsets.all(10),
                child: Text(
                  'لا توجد تشغيلات مسجّلة لهذا الصنف حالياً.',
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 10.5, color: PharmacyTheme.textMuted),
                ),
              )
            else
              ...drugBatches.map((b) {
                final st = classifyExpiry(b.expiryDate);
                final statusColor = (b.quarantined || st == ExpiryStatus.expired)
                    ? PharmacyTheme.statusCritical
                    : (st == ExpiryStatus.critical30 || st == ExpiryStatus.soon90)
                        ? PharmacyTheme.statusWarning
                        : PharmacyTheme.statusOk;
                return Container(
                  height: 30,
                  decoration: const BoxDecoration(
                    border: Border(top: BorderSide(color: PharmacyTheme.borderSubCell)),
                  ),
                  child: Row(
                    children: [
                      _subCell(b.batchNo, 110, color: PharmacyTheme.primary, bold: true),
                      _subCell(b.mfgDate.isEmpty ? '—' : b.mfgDate, 86, align: TextAlign.center),
                      _subCell(b.expiryDate, 86, align: TextAlign.center, bold: true),
                      _subCell(formatBrokenStock(drug, b.baseUnitsQty), 142),
                      if (showCost)
                        _subCell(formatMoney(b.buyPricePerBox), 84, align: TextAlign.left),
                      _subCell(b.supplierName.isEmpty ? '—' : b.supplierName, showCost ? 132 : 216),
                      _subCell(
                        b.quarantined ? 'محجور يدوياً' : expiryStatusLabelAr(st),
                        112,
                        align: TextAlign.center,
                        color: statusColor,
                        bold: true,
                      ),
                      Expanded(
                        child: Wrap(
                          spacing: 3,
                          runSpacing: 2,
                          alignment: WrapAlignment.center,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            if (_canManageCatalog)
                              InkWell(
                                onTap: () => _openStocktakeDialog(b, drug),
                                child: Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                                  decoration: BoxDecoration(
                                    color: Colors.white,
                                    borderRadius: BorderRadius.circular(2),
                                    border: Border.all(color: const Color(0xFF93C5FD)),
                                  ),
                                  child: const Text(
                                    'جرد',
                                    style: TextStyle(
                                      fontSize: 9.2,
                                      fontWeight: FontWeight.w700,
                                      color: PharmacyTheme.primary,
                                    ),
                                  ),
                                ),
                              ),
                            if (_canManageCatalog && b.baseUnitsQty > 0)
                              InkWell(
                                onTap: () => _openSupplierReturnDialog(b, drug),
                                child: Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                                  decoration: BoxDecoration(
                                    color: PharmacyTheme.statusWarningBg,
                                    borderRadius: BorderRadius.circular(2),
                                    border: Border.all(color: const Color(0xFFFCD34D)),
                                  ),
                                  child: const Text(
                                    'مرتجع مورد',
                                    style: TextStyle(
                                      fontSize: 9.2,
                                      fontWeight: FontWeight.w700,
                                      color: PharmacyTheme.statusWarning,
                                    ),
                                  ),
                                ),
                              ),
                            if (st != ExpiryStatus.expired && b.baseUnitsQty > 0)
                              InkWell(
                                onTap: _canManageCatalog ? () => _toggleQuarantine(b) : null,
                                child: Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                                  decoration: BoxDecoration(
                                    color: Colors.white,
                                    borderRadius: BorderRadius.circular(2),
                                    border: Border.all(color: const Color(0xFFC3D4E4)),
                                  ),
                                  child: Text(
                                    b.quarantined ? 'فك الحجر' : 'حجر',
                                    style: const TextStyle(
                                      fontSize: 9.2,
                                      fontWeight: FontWeight.w700,
                                      color: Color(0xFF234361),
                                    ),
                                  ),
                                ),
                              ),
                            if (b.baseUnitsQty > 0)
                              InkWell(
                                onTap: _canManageCatalog ? () => _openDisposeDialog(b, drug) : null,
                                child: Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                                  decoration: BoxDecoration(
                                    color: PharmacyTheme.statusCriticalBg,
                                    borderRadius: BorderRadius.circular(2),
                                    border: Border.all(color: const Color(0xFFF2C2C2)),
                                  ),
                                  child: const Text(
                                    'إتلاف',
                                    style: TextStyle(
                                      fontSize: 9.2,
                                      fontWeight: FontWeight.w700,
                                      color: PharmacyTheme.statusCritical,
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ],
                  ),
                );
              }),
          ],
        ),
      ),
    );
  }

  Widget _filterChip(String id, String label) {
    final active = _invFilter == id;
    return InkWell(
      onTap: () => setState(() => _invFilter = id),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
        decoration: BoxDecoration(
          color: active ? PharmacyTheme.primary : Colors.white,
          borderRadius: BorderRadius.circular(2),
          border: Border.all(color: active ? PharmacyTheme.primary : PharmacyTheme.borderOuter),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 10.5,
            fontWeight: FontWeight.w700,
            color: active ? Colors.white : PharmacyTheme.textLabel,
          ),
        ),
      ),
    );
  }

  Widget _gridCell(
    String text,
    double width, {
    TextAlign align = TextAlign.right,
    Color? color,
    bool bold = false,
    double fontSize = 10.5,
  }) {
    return Container(
      width: width,
      height: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 6),
      alignment: align == TextAlign.center
          ? Alignment.center
          : align == TextAlign.left
              ? Alignment.centerLeft
              : Alignment.centerRight,
      decoration: const BoxDecoration(
        border: Border(left: BorderSide(color: PharmacyTheme.borderCell)),
      ),
      child: Text(
        text,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        textAlign: align,
        style: TextStyle(
          fontSize: fontSize,
          fontWeight: bold ? FontWeight.w700 : FontWeight.w500,
          color: color ?? PharmacyTheme.textDark,
          fontFeatures: PharmacyTheme.tabular,
        ),
      ),
    );
  }

  Widget _subHead(String text, double width, {TextAlign align = TextAlign.right}) {
    return Container(
      width: width,
      padding: const EdgeInsets.symmetric(horizontal: 6),
      alignment: align == TextAlign.center
          ? Alignment.center
          : align == TextAlign.left
              ? Alignment.centerLeft
              : Alignment.centerRight,
      decoration: const BoxDecoration(
        border: Border(left: BorderSide(color: PharmacyTheme.borderCell)),
      ),
      child: Text(
        text,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(fontSize: 10, fontWeight: FontWeight.w700, color: Color(0xFF234361)),
      ),
    );
  }

  Widget _subCell(
    String text,
    double width, {
    TextAlign align = TextAlign.right,
    Color? color,
    bool bold = false,
  }) {
    return Container(
      width: width,
      height: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 6),
      alignment: align == TextAlign.center
          ? Alignment.center
          : align == TextAlign.left
              ? Alignment.centerLeft
              : Alignment.centerRight,
      decoration: const BoxDecoration(
        border: Border(left: BorderSide(color: PharmacyTheme.borderSubCell)),
      ),
      child: Text(
        text,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: 10,
          fontWeight: bold ? FontWeight.w700 : FontWeight.w500,
          color: color ?? PharmacyTheme.textDark,
          fontFeatures: PharmacyTheme.tabular,
        ),
      ),
    );
  }

  Future<void> _toggleQuarantine(PharmacyBatch batch) async {
    try {
      final nextState = !batch.quarantined;
      await widget.repository.setBatchQuarantine(
        batchId: batch.id,
        quarantined: nextState,
        permissions: widget.permissions,
      );
      await _loadAllData();
      _showToast(
        nextState
            ? 'تم حجر التشغيلة ${batch.batchNo} يدوياً.'
            : 'تم فك الحجر عن التشغيلة ${batch.batchNo}.',
        isSuccess: true,
      );
    } catch (e) {
      _showToast('تعذّر تحديث حالة التشغيلة: $e', isError: true);
    }
  }

  Future<void> _openDisposeDialog(PharmacyBatch batch, PharmacyDrug drug) async {
    final qtyCtrl = TextEditingController(text: '${batch.baseUnitsQty}');
    final reasonCtrl = TextEditingController(text: 'إتلاف دواء منتهي الصلاحية بمحضر رسمي');
    var keepQuarantined = true;
    await showDialog<void>(
      context: context,
      builder: (ctx) => PharmacyTheme.wrapLight(
        ctx,
        StatefulBuilder(
          builder: (ctx, setDlg) => AlertDialog(
            backgroundColor: Colors.white,
            titlePadding: EdgeInsets.zero,
            contentPadding: const EdgeInsets.all(14),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(3),
              side: const BorderSide(color: Color(0xFFF2C2C2)),
            ),
            title: Container(
              color: const Color(0xFFFEE2E2),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Text(
                'محضر إتلاف تشغيلة ${batch.batchNo} (${drug.tradeName})',
                style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: PharmacyTheme.statusCriticalDark),
              ),
            ),
            content: SizedBox(
              width: 390,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    'الرصيد الحالي للتشغيلة: ${formatBrokenStock(drug, batch.baseUnitsQty)} (${batch.baseUnitsQty} وحدة أساسية).',
                    style: const TextStyle(fontSize: 11.2, fontWeight: FontWeight.w600, color: Color(0xFF451A1A)),
                  ),
                  const SizedBox(height: 8),
                  _dlgField(
                    'الكمية المراد إتلافها (بالوحدة الأساسية / حبة) *',
                    qtyCtrl,
                    isNumber: true,
                  ),
                  const SizedBox(height: 8),
                  _dlgField('سبب الإتلاف *', reasonCtrl),
                  const SizedBox(height: 4),
                  CheckboxListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    activeColor: PharmacyTheme.statusCritical,
                    value: keepQuarantined,
                    title: const Text(
                      'إبقاء المتبقي من التشغيلة محجوراً يدوياً',
                      style: TextStyle(fontSize: 11, color: PharmacyTheme.textDark),
                    ),
                    onChanged: (v) => setDlg(() => keepQuarantined = v ?? true),
                  ),
                ],
              ),
            ),
            actions: [
              PharmacyToolButton(
                icon: Icons.close,
                label: 'إلغاء',
                fg: PharmacyTheme.textDark,
                onPressed: () => Navigator.pop(ctx),
              ),
              PharmacyToolButton(
                icon: Icons.delete_forever,
                label: 'اعتماد محضر الإتلاف',
                bg: PharmacyTheme.statusCritical,
                fg: Colors.white,
                border: PharmacyTheme.statusCriticalDark,
                onPressed: () async {
                  final disposeQty = int.tryParse(qtyCtrl.text.trim()) ?? 0;
                  final reason = reasonCtrl.text.trim();
                  if (disposeQty <= 0 || disposeQty > batch.baseUnitsQty) {
                    _showToast('كمية الإتلاف يجب أن تكون بين 1 و ${batch.baseUnitsQty} وحدة.', isError: true);
                    return;
                  }
                  if (reason.isEmpty) {
                    _showToast('يرجى توثيق سبب الإتلاف.', isError: true);
                    return;
                  }
                  try {
                    await widget.repository.disposeBatch(
                      batchId: batch.id,
                      disposeBaseUnitsQty: disposeQty,
                      reason: reason,
                      permissions: widget.permissions,
                      byUser: widget.currentPharmacist,
                      keepQuarantined: keepQuarantined,
                    );
                    if (ctx.mounted) Navigator.pop(ctx);
                    await _loadAllData();
                    _showToast('تم تسجيل محضر إتلاف $disposeQty وحدة من التشغيلة ${batch.batchNo}.', isSuccess: true);
                  } catch (e) {
                    _showToast('تعذّر إتلاف التشغيلة: $e', isError: true);
                  }
                },
              ),
            ],
          ),
        ),
      ),
    );
    qtyCtrl.dispose();
    reasonCtrl.dispose();
  }

  Future<void> _openStocktakeDialog(PharmacyBatch batch, PharmacyDrug drug) async {
    final countedCtrl = TextEditingController(text: '${batch.baseUnitsQty}');
    final reasonCtrl = TextEditingController(text: 'جرد فعلي دوري');
    await showDialog<void>(
      context: context,
      builder: (ctx) => PharmacyTheme.wrapLight(
        ctx,
        StatefulBuilder(
          builder: (ctx, setDlg) {
            final counted = int.tryParse(countedCtrl.text.trim());
            final variance = counted != null && counted >= 0
                ? computeStocktakeVariance(
                    batch.baseUnitsQty,
                    counted,
                    batch.buyPricePerBox,
                    baseUnitsPerBox(drug),
                  )
                : null;
            final diff = (variance?['diffBaseUnits'] as int?) ?? 0;
            final impact = (variance?['costImpact'] as double?) ?? 0.0;
            return AlertDialog(
              backgroundColor: Colors.white,
              titlePadding: EdgeInsets.zero,
              contentPadding: const EdgeInsets.all(14),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(3),
                side: const BorderSide(color: PharmacyTheme.borderOuter),
              ),
              title: Container(
                color: PharmacyTheme.bgToolbar,
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                child: Text(
                  'جرد وتسوية تشغيلة ${batch.batchNo} (${drug.tradeName})',
                  style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: PharmacyTheme.primaryDark),
                ),
              ),
              content: SizedBox(
                width: 390,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      'الرصيد الدفتري الحالي: ${formatBrokenStock(drug, batch.baseUnitsQty)} (${batch.baseUnitsQty} وحدة أساسية)',
                      style: const TextStyle(fontSize: 11.2, fontWeight: FontWeight.w600, color: PharmacyTheme.textDark),
                    ),
                    const SizedBox(height: 8),
                    _dlgField(
                      'الكمية الفعلية المعدودة (وحدة أساسية / حبة) *',
                      countedCtrl,
                      isNumber: true,
                      onChanged: (_) => setDlg(() {}),
                    ),
                    const SizedBox(height: 8),
                    if (variance != null)
                      Container(
                        padding: const EdgeInsets.all(7),
                        decoration: PharmacyTheme.innerBox(
                          color: diff == 0
                              ? PharmacyTheme.bgToolbar
                              : diff > 0
                                  ? const Color(0xFFECFDF5)
                                  : PharmacyTheme.statusCriticalBg,
                        ),
                        child: Text(
                          diff == 0
                              ? 'لا يوجد فارق بين الجرد الفعلي والرصيد الدفتري.'
                              : 'الفارق: ${diff > 0 ? '+$diff' : '$diff'} وحدة أساسية${!_effectiveLocked ? ' • أثر التكلفة: ${formatMoney(impact)}' : ''}',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w700,
                            color: diff == 0
                                ? PharmacyTheme.primaryDark
                                : diff > 0
                                    ? PharmacyTheme.saveGreenDark
                                    : PharmacyTheme.statusCriticalDark,
                            fontFeatures: PharmacyTheme.tabular,
                          ),
                        ),
                      ),
                    const SizedBox(height: 8),
                    _dlgField('سبب التسوية *', reasonCtrl),
                  ],
                ),
              ),
              actions: [
                PharmacyToolButton(
                  icon: Icons.close,
                  label: 'إلغاء',
                  fg: PharmacyTheme.textDark,
                  onPressed: () => Navigator.pop(ctx),
                ),
                PharmacyToolButton(
                  icon: Icons.fact_check_outlined,
                  label: 'اعتماد تسوية الجرد',
                  bg: PharmacyTheme.primary,
                  fg: Colors.white,
                  border: PharmacyTheme.primaryDark,
                  onPressed: () async {
                    final safeCount = int.tryParse(countedCtrl.text.trim());
                    final reason = reasonCtrl.text.trim();
                    if (safeCount == null || safeCount < 0) {
                      _showToast('يرجى إدخال كمية فعلية صحيحة (0 أو أكثر).', isError: true);
                      return;
                    }
                    if (reason.isEmpty) {
                      _showToast('سبب تسوية الجرد إلزامي.', isError: true);
                      return;
                    }
                    try {
                      await widget.repository.recordStocktakeAdjustment(
                        batchId: batch.id,
                        countedBaseUnits: safeCount,
                        reason: reason,
                        permissions: widget.permissions,
                        byUser: widget.currentPharmacist,
                      );
                      if (ctx.mounted) Navigator.pop(ctx);
                      await _loadAllData();
                      _showToast('تم اعتماد تسوية الجرد للتشغيلة ${batch.batchNo}.', isSuccess: true);
                    } catch (e) {
                      _showToast('تعذّر اعتماد الجرد: $e', isError: true);
                    }
                  },
                ),
              ],
            );
          },
        ),
      ),
    );
    countedCtrl.dispose();
    reasonCtrl.dispose();
  }

  Future<void> _openSupplierReturnDialog(PharmacyBatch batch, PharmacyDrug drug) async {
    final qtyCtrl = TextEditingController(text: '${batch.baseUnitsQty}');
    final supplierCtrl = TextEditingController(
      text: batch.supplierName.isNotEmpty ? batch.supplierName : drug.preferredSupplier,
    );
    final reasonCtrl = TextEditingController(text: 'مرتجع قرب انتهاء الصلاحية');
    int? selectedSupplierId;
    final matchedSup = _wsFindFirst(
      _realSuppliers,
      (s) => s.name.trim().toLowerCase() == supplierCtrl.text.trim().toLowerCase(),
    );
    selectedSupplierId = matchedSup?.id;
    var isCashRefund = false;
    int? selectedCashboxId = _wsFindFirst(_realCashboxes, (c) => c.isMain)?.id ??
        (_realCashboxes.isNotEmpty ? _realCashboxes.first.id : null);

    await showDialog<void>(
      context: context,
      builder: (ctx) => PharmacyTheme.wrapLight(
        ctx,
        StatefulBuilder(
          builder: (ctx, setDlg) => AlertDialog(
            backgroundColor: Colors.white,
            titlePadding: EdgeInsets.zero,
            contentPadding: const EdgeInsets.all(14),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(3),
              side: const BorderSide(color: PharmacyTheme.borderOuter),
            ),
            title: Container(
              color: PharmacyTheme.statusWarningBg,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Text(
                'مرتجع لمورد — ${batch.batchNo} (${drug.tradeName})',
                style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: PharmacyTheme.statusWarning),
              ),
            ),
            content: SizedBox(
              width: 420,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      'المتاح في التشغيلة: ${formatBrokenStock(drug, batch.baseUnitsQty)} (${batch.baseUnitsQty} وحدة أساسية).',
                      style: const TextStyle(fontSize: 11.2, fontWeight: FontWeight.w600, color: PharmacyTheme.textDark),
                    ),
                    const SizedBox(height: 8),
                    if (_realSuppliers.isNotEmpty) ...[
                      _dlgDropdown<int>(
                        label: 'حساب المورد (للقيد المالي)',
                        value: selectedSupplierId ?? 0,
                        items: [
                          const DropdownMenuItem<int>(value: 0, child: Text('بدون ربط حساب مورد')),
                          ..._realSuppliers.map(
                            (s) => DropdownMenuItem<int>(value: s.id, child: Text(s.name, overflow: TextOverflow.ellipsis)),
                          ),
                        ],
                        onChanged: (v) {
                          setDlg(() {
                            final resolved = (v == null || v <= 0) ? null : v;
                            selectedSupplierId = resolved;
                            final found = resolved == null
                                ? null
                                : _wsFindFirst(_realSuppliers, (s) => s.id == resolved);
                            if (found != null) supplierCtrl.text = found.name;
                          });
                        },
                      ),
                      const SizedBox(height: 8),
                    ],
                    _dlgField('اسم المورد *', supplierCtrl),
                    const SizedBox(height: 8),
                    _dlgField('الكمية المرتجعة (وحدة أساسية / حبة) *', qtyCtrl, isNumber: true),
                    const SizedBox(height: 8),
                    _dlgField('سبب الإرجاع *', reasonCtrl),
                    const SizedBox(height: 6),
                    CheckboxListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      activeColor: PharmacyTheme.primary,
                      value: isCashRefund,
                      title: const Text(
                        'استرداد نقدي فوري إلى الصندوق (بدلاً من خصم مديونية المورد)',
                        style: TextStyle(fontSize: 11, color: PharmacyTheme.textDark),
                      ),
                      onChanged: (v) => setDlg(() => isCashRefund = v ?? false),
                    ),
                    if (isCashRefund && _realCashboxes.isNotEmpty)
                      _dlgDropdown<int>(
                        label: 'الصندوق المستلم',
                        value: selectedCashboxId ?? _realCashboxes.first.id,
                        items: _realCashboxes
                            .map((c) => DropdownMenuItem<int>(
                                  value: c.id,
                                  child: Text('${c.name} (${c.currency})', overflow: TextOverflow.ellipsis),
                                ))
                            .toList(),
                        onChanged: (v) => setDlg(() => selectedCashboxId = v),
                      ),
                  ],
                ),
              ),
            ),
            actions: [
              PharmacyToolButton(
                icon: Icons.close,
                label: 'إلغاء',
                fg: PharmacyTheme.textDark,
                onPressed: () => Navigator.pop(ctx),
              ),
              PharmacyToolButton(
                icon: Icons.assignment_return_outlined,
                label: 'اعتماد مرتجع المورد',
                bg: PharmacyTheme.statusWarning,
                fg: Colors.white,
                border: PharmacyTheme.statusWarning,
                onPressed: () async {
                  final qty = int.tryParse(qtyCtrl.text.trim()) ?? 0;
                  final sup = supplierCtrl.text.trim();
                  final reason = reasonCtrl.text.trim();
                  if (qty <= 0 || qty > batch.baseUnitsQty) {
                    _showToast('الكمية المرتجعة يجب أن تكون بين 1 و ${batch.baseUnitsQty} وحدة.', isError: true);
                    return;
                  }
                  if (sup.isEmpty || reason.isEmpty) {
                    _showToast('اسم المورد وسبب الإرجاع مطلوبان.', isError: true);
                    return;
                  }
                  try {
                    await widget.repository.recordSupplierReturn(
                      batchId: batch.id,
                      returnBaseUnitsQty: qty,
                      supplierName: sup,
                      reason: reason,
                      permissions: widget.permissions,
                      byUser: widget.currentPharmacist,
                      supplierAccountId: selectedSupplierId,
                      cashboxId: isCashRefund ? selectedCashboxId : null,
                      isCashRefund: isCashRefund,
                    );
                    if (ctx.mounted) Navigator.pop(ctx);
                    await _loadAllData();
                    _showToast('تم تسجيل مرتجع مورد ($qty وحدة) من التشغيلة ${batch.batchNo}.', isSuccess: true);
                  } catch (e) {
                    _showToast('تعذّر تسجيل مرتجع المورد: $e', isError: true);
                  }
                },
              ),
            ],
          ),
        ),
      ),
    );
    qtyCtrl.dispose();
    supplierCtrl.dispose();
    reasonCtrl.dispose();
  }

  Future<void> _confirmDeleteOrDeactivateDrug(PharmacyDrug drug, int totalStockBase) async {
    final hasStock = totalStockBase > 0;
    await showDialog<void>(
      context: context,
      builder: (ctx) => PharmacyTheme.wrapLight(
        ctx,
        AlertDialog(
          backgroundColor: Colors.white,
          titlePadding: EdgeInsets.zero,
          contentPadding: const EdgeInsets.all(14),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(3),
            side: const BorderSide(color: PharmacyTheme.borderOuter),
          ),
          title: Container(
            color: hasStock ? PharmacyTheme.statusWarningBg : const Color(0xFFFEE2E2),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: Text(
              hasStock ? 'تعطيل الصنف: ${drug.tradeName}' : 'حذف / تعطيل الصنف: ${drug.tradeName}',
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w700,
                color: hasStock ? PharmacyTheme.statusWarning : PharmacyTheme.statusCriticalDark,
              ),
            ),
          ),
          content: Text(
            hasStock
                ? 'لا يمكن حذف هذا الصنف لأن له رصيداً مخزنياً قائماً (${formatBrokenStock(drug, totalStockBase)}). يمكنك تعطيله لإيقاف ظهوره في البحث الجديد مع بقاء السجلات سليمة.'
                : 'هذا الصنف بلا رصيد مخزني حالي. يمكنك تعطيله أو حذفه نهائياً من القائمة النشطة (حذف ناعم محفوظ للتدقيق).',
            style: const TextStyle(fontSize: 11.5, color: PharmacyTheme.textDark),
          ),
          actions: [
            PharmacyToolButton(
              icon: Icons.close,
              label: 'إلغاء',
              fg: PharmacyTheme.textDark,
              onPressed: () => Navigator.pop(ctx),
            ),
            PharmacyToolButton(
              icon: Icons.visibility_off_outlined,
              label: 'تعطيل فقط',
              bg: PharmacyTheme.statusWarning,
              fg: Colors.white,
              border: PharmacyTheme.statusWarning,
              onPressed: () async {
                try {
                  await widget.repository.deleteDrug(
                    drug.id,
                    permissions: widget.permissions,
                    deactivateOnly: true,
                  );
                  if (ctx.mounted) Navigator.pop(ctx);
                  await _loadAllData();
                  _showToast('تم تعطيل الصنف: ${drug.tradeName}', isSuccess: true);
                } catch (e) {
                  _showToast('تعذّر تعطيل الصنف: $e', isError: true);
                }
              },
            ),
            if (!hasStock)
              PharmacyToolButton(
                icon: Icons.delete_outline,
                label: 'حذف الصنف',
                bg: PharmacyTheme.statusCritical,
                fg: Colors.white,
                border: PharmacyTheme.statusCriticalDark,
                onPressed: () async {
                  try {
                    await widget.repository.deleteDrug(
                      drug.id,
                      permissions: widget.permissions,
                      deactivateOnly: false,
                    );
                    if (ctx.mounted) Navigator.pop(ctx);
                    await _loadAllData();
                    _showToast('تم حذف الصنف: ${drug.tradeName}', isSuccess: true);
                  } catch (e) {
                    _showToast('تعذّر حذف الصنف: $e', isError: true);
                  }
                },
              ),
          ],
        ),
      ),
    );
  }

  Future<void> _openEditDrugDialog(PharmacyDrug drug) async {
    final nameCtrl = TextEditingController(text: drug.tradeName);
    final sciCtrl = TextEditingController(text: drug.scientificName);
    final strengthCtrl = TextEditingController(text: drug.strength);
    final mfgCtrl = TextEditingController(text: drug.manufacturer);
    final barcodeCtrl = TextEditingController(text: drug.barcodeBox);
    final stripBarcodeCtrl = TextEditingController(text: drug.barcodeStrip);
    final shelfCtrl = TextEditingController(text: drug.shelfLocation);
    final minBoxCtrl = TextEditingController(text: '${drug.minStockBoxes}');
    final buyCtrl = TextEditingController(text: '${drug.buyPriceBox}');
    final sellCtrl = TextEditingController(text: '${drug.sellPriceBox}');
    final sellStripCtrl = TextEditingController(text: '${drug.sellPriceStrip}');
    final sellUnitCtrl = TextEditingController(text: '${drug.sellPriceUnit}');
    final isMedicalSupply = drug.dosageForm.trim() == 'مستلزم طبي';
    final usesStrips = !isMedicalSupply && drugUsesStrips(drug.dosageForm);
    final hasSubUnit = drug.stripsPerBox > 1 || drug.unitsPerStrip > 1;
    final subUnitLabel = usesStrips
        ? 'الشريط'
        : (drug.dosageForm.trim() == 'أمبولات' ? 'الأمبولة' : 'الوحدة');
    final smallestLabel = usesStrips
        ? 'الحبة'
        : (drug.dosageForm.trim() == 'أمبولات' ? 'الأمبولة' : 'الوحدة الفرعية');
    final boxWord = isMedicalSupply
        ? 'القطعة'
        : ((drug.dosageForm.trim() == 'شراب' ||
                drug.dosageForm.trim() == 'قطرة' ||
                drug.dosageForm.trim() == 'بخاخ' ||
                drug.dosageForm.trim() == 'كريم / مرهم')
            ? 'العبوة'
            : 'العلبة');
    var controlLevel = drug.controlLevel;
    var coldChain = drug.coldChain;
    final showCost = !_effectiveLocked;

    await showDialog<void>(
      context: context,
      builder: (ctx) => PharmacyTheme.wrapLight(
        ctx,
        StatefulBuilder(
          builder: (ctx, setDlg) => AlertDialog(
            backgroundColor: Colors.white,
            titlePadding: EdgeInsets.zero,
            contentPadding: const EdgeInsets.all(12),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(3),
              side: const BorderSide(color: PharmacyTheme.borderOuter),
            ),
            title: Container(
              color: PharmacyTheme.bgToolbar,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      'تعديل الصنف (${drug.code})',
                      style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: PharmacyTheme.primaryDark),
                    ),
                  ),
                  InkWell(
                    onTap: () => Navigator.pop(ctx),
                    child: const Icon(Icons.close, size: 17, color: PharmacyTheme.textLabel),
                  ),
                ],
              ),
            ),
            content: SizedBox(
              width: 480,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _dlgRow([
                      _dlgField(isMedicalSupply ? 'اسم الصنف *' : 'الاسم التجاري *', nameCtrl),
                      if (!isMedicalSupply) _dlgField('المادة الفعالة', sciCtrl),
                    ]),
                    _dlgRow([
                      _dlgField('باركود $boxWord', barcodeCtrl),
                      if (hasSubUnit) _dlgField('باركود $subUnitLabel', stripBarcodeCtrl),
                    ]),
                    _dlgRow([
                      if (showCost) _dlgField('تكلفة $boxWord', buyCtrl, isNumber: true),
                      _dlgField('سعر بيع $boxWord', sellCtrl, isNumber: true),
                    ]),
                    if (hasSubUnit)
                      _dlgRow([
                        if (drug.stripsPerBox > 1)
                          _dlgField('سعر بيع $subUnitLabel', sellStripCtrl, isNumber: true),
                        if (drug.unitsPerStrip > 1)
                          _dlgField('سعر بيع $smallestLabel', sellUnitCtrl, isNumber: true),
                      ]),
                    Padding(
                      padding: const EdgeInsets.only(bottom: 4),
                      child: _dlgField('حد إعادة الطلب ($boxWord)', minBoxCtrl, isNumber: true),
                    ),
                    Theme(
                      data: Theme.of(ctx).copyWith(dividerColor: Colors.transparent),
                      child: ExpansionTile(
                        tilePadding: EdgeInsets.zero,
                        childrenPadding: const EdgeInsets.only(top: 6),
                        initiallyExpanded: false,
                        title: const Text(
                          'تفاصيل إضافية (اختياري)',
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w700,
                            color: PharmacyTheme.primaryDark,
                          ),
                        ),
                        children: [
                          _dlgRow([
                            if (!isMedicalSupply) _dlgField('التركيز', strengthCtrl),
                            _dlgField('الشركة المصنّعة', mfgCtrl),
                          ]),
                          _dlgRow([
                            _dlgField(isMedicalSupply ? 'التصنيف / القسم' : 'الموقع / الرف', shelfCtrl),
                            if (!isMedicalSupply)
                              _dlgDropdown<DrugControlLevel>(
                                label: 'مستوى الصرف',
                                value: controlLevel,
                                items: [
                                  DropdownMenuItem(value: DrugControlLevel.otc, child: Text(ctx.tr('لا وصفي'))),
                                  DropdownMenuItem(value: DrugControlLevel.rx, child: Text(ctx.tr('بوصفة طبية'))),
                                  DropdownMenuItem(value: DrugControlLevel.controlled, child: Text(ctx.tr('دواء مراقب'))),
                                ],
                                onChanged: (v) {
                                  if (v != null) setDlg(() => controlLevel = v);
                                },
                              ),
                          ]),
                          if (!isMedicalSupply)
                            CheckboxListTile(
                              dense: true,
                              contentPadding: EdgeInsets.zero,
                              activeColor: PharmacyTheme.primary,
                              value: coldChain,
                              title: Text(
                                context.tr('سلسلة التبريد (من 2 إلى 8°م)'),
                                style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: PharmacyTheme.textDark),
                              ),
                              onChanged: (v) => setDlg(() => coldChain = v ?? false),
                            ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
            actions: [
              PharmacyToolButton(
                icon: Icons.close,
                label: 'إلغاء',
                fg: PharmacyTheme.textDark,
                onPressed: () => Navigator.pop(ctx),
              ),
              PharmacyToolButton(
                icon: Icons.save,
                label: 'حفظ التعديلات',
                bg: PharmacyTheme.saveGreen,
                fg: Colors.white,
                border: PharmacyTheme.saveGreenDark,
                onPressed: () async {
                  final trade = nameCtrl.text.trim();
                  if (trade.isEmpty) {
                    _showToast('الاسم التجاري مطلوب.', isError: true);
                    return;
                  }
                  final barcode = barcodeCtrl.text.trim();
                  if (barcode.isNotEmpty &&
                      _drugs.any((d) => d.id != drug.id && d.barcodeBox.trim().toLowerCase() == barcode.toLowerCase())) {
                    _showToast('باركود $boxWord $barcode مستخدم بالفعل لصنف آخر.', isError: true);
                    return;
                  }
                  final sellBox = (double.tryParse(sellCtrl.text) ?? drug.sellPriceBox).clamp(0.0, 9999999.0);
                  final strips = drug.stripsPerBox > 0 ? drug.stripsPerBox : 1;
                  final unitsPerBox = baseUnitsPerBox(drug);
                  final sellStrip = (double.tryParse(sellStripCtrl.text) ?? (sellBox / strips)).clamp(0.0, 9999999.0);
                  final sellUnit = (double.tryParse(sellUnitCtrl.text) ?? (sellBox / unitsPerBox)).clamp(0.0, 9999999.0);
                  final updated = drug.copyWith(
                    tradeName: trade,
                    scientificName: isMedicalSupply ? '' : sciCtrl.text.trim(),
                    strength: isMedicalSupply ? '' : strengthCtrl.text.trim(),
                    manufacturer: mfgCtrl.text.trim(),
                    barcodeBox: barcode,
                    barcodeStrip: hasSubUnit ? stripBarcodeCtrl.text.trim() : '',
                    shelfLocation: shelfCtrl.text.trim().isEmpty ? 'A-01' : shelfCtrl.text.trim(),
                    minStockBoxes: (int.tryParse(minBoxCtrl.text) ?? drug.minStockBoxes).clamp(1, 99999),
                    buyPriceBox: showCost
                        ? (double.tryParse(buyCtrl.text) ?? drug.buyPriceBox).clamp(0.0, 9999999.0)
                        : drug.buyPriceBox,
                    sellPriceBox: sellBox,
                    sellPriceStrip: hasSubUnit ? roundMoney(sellStrip) : sellBox,
                    sellPriceUnit: hasSubUnit ? roundMoney(sellUnit) : sellBox,
                    controlLevel: isMedicalSupply ? DrugControlLevel.otc : controlLevel,
                    coldChain: isMedicalSupply ? false : coldChain,
                  );
                  try {
                    await widget.repository.saveDrug(updated, permissions: widget.permissions);
                    if (ctx.mounted) Navigator.pop(ctx);
                    await _loadAllData();
                    _showToast('تم تحديث بيانات الصنف: ${updated.tradeName}', isSuccess: true);
                  } catch (e) {
                    _showToast('تعذّر تعديل الصنف: $e', isError: true);
                  }
                },
              ),
            ],
          ),
        ),
      ),
    );
    nameCtrl.dispose();
    sciCtrl.dispose();
    strengthCtrl.dispose();
    mfgCtrl.dispose();
    barcodeCtrl.dispose();
    stripBarcodeCtrl.dispose();
    shelfCtrl.dispose();
    minBoxCtrl.dispose();
    buyCtrl.dispose();
    sellCtrl.dispose();
    sellStripCtrl.dispose();
    sellUnitCtrl.dispose();
  }

  Future<void> _openAddDrugDialog() async {
    final codeCtrl = TextEditingController();
    final nameCtrl = TextEditingController();
    final sciCtrl = TextEditingController();
    final strengthCtrl = TextEditingController();
    final mfgCtrl = TextEditingController();
    final barcodeCtrl = TextEditingController();
    final stripBarcodeCtrl = TextEditingController();
    final shelfCtrl = TextEditingController(text: 'A-01');
    final stripsCtrl = TextEditingController(text: '2');
    final unitsCtrl = TextEditingController(text: '10');
    final minBoxCtrl = TextEditingController(text: '5');
    final buyCtrl = TextEditingController(text: '0');
    final sellCtrl = TextEditingController(text: '0');
    var isMedicalSupply = false;
    var dosageForm = 'أقراص';
    var sellBySubUnit = true;
    var controlLevel = DrugControlLevel.otc;
    var coldChain = false;

    await showDialog<void>(
      context: context,
      builder: (ctx) => PharmacyTheme.wrapLight(
        ctx,
        StatefulBuilder(
          builder: (ctx, setDlg) {
            final usesStrips = !isMedicalSupply && drugUsesStrips(dosageForm);
            final boxWord = isMedicalSupply
                ? 'القطعة'
                : ((dosageForm == 'شراب' ||
                        dosageForm == 'قطرة' ||
                        dosageForm == 'بخاخ' ||
                        dosageForm == 'كريم / مرهم')
                    ? 'العبوة'
                    : 'العلبة');
            final isAmpoule = !isMedicalSupply && dosageForm == 'أمبولات';
            final subToggleLabel = usesStrips
                ? 'يُباع بالشريط / الحبة'
                : 'تجزئة داخل $boxWord (أكثر من وحدة)';
            final packCountLabel = usesStrips
                ? 'أشرطة لكل علبة'
                : (isAmpoule ? 'أمبولات لكل علبة' : 'وحدات لكل عبوة');
            final innerCountLabel = usesStrips ? 'حبات لكل شريط' : 'وحدات فرعية لكل وحدة';
            final subBarcodeLabel = usesStrips
                ? 'باركود الشريط'
                : (isAmpoule ? 'باركود الأمبولة' : 'باركود الوحدة');

            return AlertDialog(
              backgroundColor: Colors.white,
              titlePadding: EdgeInsets.zero,
              contentPadding: const EdgeInsets.all(12),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(3),
                side: const BorderSide(color: PharmacyTheme.borderOuter),
              ),
              title: Container(
                color: PharmacyTheme.bgToolbar,
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        ctx.tr('إضافة صنف جديد'),
                        style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: PharmacyTheme.primaryDark),
                      ),
                    ),
                    InkWell(
                      onTap: () => Navigator.pop(ctx),
                      child: const Icon(Icons.close, size: 17, color: PharmacyTheme.textLabel),
                    ),
                  ],
                ),
              ),
              content: SizedBox(
                width: 480,
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: SegmentedButton<bool>(
                          segments: [
                            ButtonSegment<bool>(
                              value: false,
                              icon: const Icon(Icons.medication_outlined, size: 15),
                              label: Text(
                                ctx.tr('دواء'),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontSize: 11),
                              ),
                            ),
                            ButtonSegment<bool>(
                              value: true,
                              icon: const Icon(Icons.medical_services_outlined, size: 15),
                              label: Text(
                                ctx.tr('مستلزم / غير دوائي'),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontSize: 11),
                              ),
                            ),
                          ],
                          selected: <bool>{isMedicalSupply},
                          onSelectionChanged: (sel) {
                            setDlg(() {
                              isMedicalSupply = sel.first;
                              if (isMedicalSupply) {
                                controlLevel = DrugControlLevel.otc;
                                coldChain = false;
                                sellBySubUnit = false;
                                stripsCtrl.text = '1';
                                unitsCtrl.text = '1';
                                stripBarcodeCtrl.text = '';
                              } else {
                                final canStrip = drugUsesStrips(dosageForm);
                                sellBySubUnit = canStrip;
                                stripsCtrl.text = canStrip ? '2' : '1';
                                unitsCtrl.text = canStrip ? '10' : '1';
                              }
                            });
                          },
                        ),
                      ),
                      _dlgRow([
                        _dlgField(isMedicalSupply ? 'اسم الصنف *' : 'الاسم التجاري *', nameCtrl),
                        if (!isMedicalSupply)
                          _dlgDropdown<String>(
                            label: 'الشكل الدوائي',
                            value: dosageForm,
                            items: const ['أقراص', 'كبسولات', 'شراب', 'أمبولات', 'كريم / مرهم', 'قطرة', 'بخاخ']
                                .map((f) => DropdownMenuItem(value: f, child: Text(f)))
                                .toList(),
                            onChanged: (v) {
                              if (v == null) return;
                              setDlg(() {
                                dosageForm = v;
                                final canStrip = drugUsesStrips(v);
                                sellBySubUnit = canStrip;
                                if (canStrip) {
                                  if ((int.tryParse(stripsCtrl.text) ?? 1) <= 1) stripsCtrl.text = '2';
                                  if ((int.tryParse(unitsCtrl.text) ?? 1) <= 1) unitsCtrl.text = '10';
                                } else {
                                  stripsCtrl.text = '1';
                                  unitsCtrl.text = '1';
                                  stripBarcodeCtrl.text = '';
                                }
                              });
                            },
                          ),
                      ]),
                      if (!isMedicalSupply)
                        _dlgRow([
                          _dlgField('المادة الفعالة (اختياري)', sciCtrl),
                          _dlgField('التركيز', strengthCtrl, hint: '500 مجم'),
                        ]),
                      _dlgRow([
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.end,
                          children: [
                            Expanded(child: _dlgField('باركود $boxWord', barcodeCtrl)),
                            const SizedBox(width: 4),
                            Material(
                              color: PharmacyTheme.primary,
                              borderRadius: BorderRadius.circular(2),
                              child: InkWell(
                                borderRadius: BorderRadius.circular(2),
                                onTap: () async {
                                  FocusManager.instance.primaryFocus?.unfocus();
                                  try {
                                    final code = await scanBarcode(ctx);
                                    if (code != null && code.trim().isNotEmpty) {
                                      barcodeCtrl.text = code.trim();
                                    }
                                  } catch (e) {
                                    _showToast('تعذّر فتح ماسح الباركود: $e', isError: true);
                                  }
                                },
                                child: const SizedBox(
                                  height: 30,
                                  width: 36,
                                  child: Icon(Icons.qr_code_scanner, size: 17, color: Colors.white),
                                ),
                              ),
                            ),
                          ],
                        ),
                        if (sellBySubUnit) _dlgField(subBarcodeLabel, stripBarcodeCtrl),
                      ]),
                      CheckboxListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        activeColor: PharmacyTheme.primary,
                        value: sellBySubUnit,
                        title: Text(
                          subToggleLabel,
                          style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: PharmacyTheme.textDark),
                        ),
                        onChanged: (v) {
                          setDlg(() {
                            sellBySubUnit = v ?? false;
                            if (sellBySubUnit) {
                              if (usesStrips) {
                                if ((int.tryParse(stripsCtrl.text) ?? 1) <= 1) stripsCtrl.text = '2';
                                if ((int.tryParse(unitsCtrl.text) ?? 1) <= 1) unitsCtrl.text = '10';
                              } else {
                                if ((int.tryParse(stripsCtrl.text) ?? 1) <= 1) stripsCtrl.text = '2';
                                unitsCtrl.text = '1';
                              }
                            } else {
                              stripsCtrl.text = '1';
                              unitsCtrl.text = '1';
                              stripBarcodeCtrl.text = '';
                            }
                          });
                        },
                      ),
                      if (sellBySubUnit)
                        _dlgRow([
                          _dlgField(packCountLabel, stripsCtrl, isNumber: true),
                          if (usesStrips) _dlgField(innerCountLabel, unitsCtrl, isNumber: true),
                        ]),
                      _dlgRow([
                        _dlgField('سعر شراء $boxWord', buyCtrl, isNumber: true),
                        _dlgField('سعر بيع $boxWord', sellCtrl, isNumber: true),
                      ]),
                      Padding(
                        padding: const EdgeInsets.only(bottom: 4),
                        child: _dlgField('حد إعادة الطلب ($boxWord)', minBoxCtrl, isNumber: true),
                      ),
                      Theme(
                        data: Theme.of(ctx).copyWith(dividerColor: Colors.transparent),
                        child: ExpansionTile(
                          tilePadding: EdgeInsets.zero,
                          childrenPadding: const EdgeInsets.only(top: 6),
                          initiallyExpanded: false,
                          title: const Text(
                            'تفاصيل إضافية (اختياري)',
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w700,
                              color: PharmacyTheme.primaryDark,
                            ),
                          ),
                          children: [
                            _dlgRow([
                              _dlgField('رقم الصنف', codeCtrl, hint: 'تلقائي إذا ترك فارغاً'),
                              _dlgField(
                                isMedicalSupply ? 'الشركة / العلامة التجارية' : 'الشركة المصنّعة',
                                mfgCtrl,
                              ),
                            ]),
                            _dlgRow([
                              _dlgField(isMedicalSupply ? 'التصنيف / القسم' : 'الموقع / الرف', shelfCtrl),
                              if (!isMedicalSupply)
                                _dlgDropdown<DrugControlLevel>(
                                  label: 'مستوى الصرف',
                                  value: controlLevel,
                                  items: [
                                    DropdownMenuItem(value: DrugControlLevel.otc, child: Text(ctx.tr('لا وصفي'))),
                                    DropdownMenuItem(value: DrugControlLevel.rx, child: Text(ctx.tr('بوصفة طبية'))),
                                    DropdownMenuItem(value: DrugControlLevel.controlled, child: Text(ctx.tr('دواء مراقب'))),
                                  ],
                                  onChanged: (v) {
                                    if (v != null) setDlg(() => controlLevel = v);
                                  },
                                ),
                            ]),
                            if (!isMedicalSupply)
                              CheckboxListTile(
                                dense: true,
                                contentPadding: EdgeInsets.zero,
                                activeColor: PharmacyTheme.primary,
                                value: coldChain,
                                title: Text(
                                  context.tr('سلسلة التبريد (من 2 إلى 8°م)'),
                                  style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: PharmacyTheme.textDark),
                                ),
                                onChanged: (v) => setDlg(() => coldChain = v ?? false),
                              ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              actions: [
                PharmacyToolButton(
                  icon: Icons.close,
                  label: 'إلغاء',
                  fg: PharmacyTheme.textDark,
                  onPressed: () => Navigator.pop(ctx),
                ),
                PharmacyToolButton(
                  icon: Icons.save,
                  label: 'حفظ الصنف',
                  bg: PharmacyTheme.saveGreen,
                  fg: Colors.white,
                  border: PharmacyTheme.saveGreenDark,
                  onPressed: () async {
                    final trade = nameCtrl.text.trim();
                    final sci = sciCtrl.text.trim();
                    if (trade.isEmpty) {
                      _showToast(isMedicalSupply ? 'اسم الصنف مطلوب.' : 'الاسم التجاري مطلوب.', isError: true);
                      return;
                    }
                    final code = codeCtrl.text.trim().isNotEmpty
                        ? codeCtrl.text.trim()
                        : '001-${DateTime.now().millisecondsSinceEpoch % 9000 + 1000}';
                    if (_drugs.any((d) => d.code.trim().toLowerCase() == code.toLowerCase())) {
                      _showToast('رقم الصنف $code مسجل مسبقاً لصنف آخر.', isError: true);
                      return;
                    }
                    final barcode = barcodeCtrl.text.trim().isNotEmpty
                        ? barcodeCtrl.text.trim()
                        : '${DateTime.now().millisecondsSinceEpoch}';
                    if (_drugs.any((d) => d.barcodeBox.trim().isNotEmpty && d.barcodeBox.trim().toLowerCase() == barcode.toLowerCase())) {
                      _showToast('باركود $boxWord $barcode مستخدم بالفعل لصنف آخر.', isError: true);
                      return;
                    }
                    final strips = sellBySubUnit ? (int.tryParse(stripsCtrl.text) ?? 1).clamp(1, 999) : 1;
                    final units = (sellBySubUnit && usesStrips) ? (int.tryParse(unitsCtrl.text) ?? 1).clamp(1, 999) : 1;
                    final sellBox = (double.tryParse(sellCtrl.text) ?? 0).clamp(0.0, 9999999.0);
                    final created = PharmacyDrug(
                      id: 'DRG-${DateTime.now().microsecondsSinceEpoch}',
                      code: code,
                      tradeName: trade,
                      scientificName: isMedicalSupply ? '' : sci,
                      strength: isMedicalSupply
                          ? ''
                          : (strengthCtrl.text.trim().isEmpty ? '—' : strengthCtrl.text.trim()),
                      dosageForm: isMedicalSupply ? 'مستلزم طبي' : dosageForm,
                      manufacturer: mfgCtrl.text.trim().isEmpty ? 'غير محدد' : mfgCtrl.text.trim(),
                      category: isMedicalSupply ? 'مستلزمات' : 'عام',
                      barcodeBox: barcode,
                      barcodeStrip: sellBySubUnit ? stripBarcodeCtrl.text.trim() : '',
                      stripsPerBox: strips,
                      unitsPerStrip: units,
                      shelfLocation: shelfCtrl.text.trim().isEmpty ? 'A-01' : shelfCtrl.text.trim(),
                      coldChain: isMedicalSupply ? false : coldChain,
                      controlLevel: isMedicalSupply ? DrugControlLevel.otc : controlLevel,
                      minStockBoxes: (int.tryParse(minBoxCtrl.text) ?? 1).clamp(1, 99999),
                      preferredSupplier: 'المورد الرئيسي',
                      buyPriceBox: (double.tryParse(buyCtrl.text) ?? 0).clamp(0.0, 9999999.0),
                      sellPriceBox: sellBox,
                      sellPriceStrip: strips > 0 ? roundMoney(sellBox / strips) : sellBox,
                      sellPriceUnit: (strips * units) > 0 ? roundMoney(sellBox / (strips * units)) : sellBox,
                    );
                    try {
                      await widget.repository.saveDrug(created, permissions: widget.permissions);
                      if (ctx.mounted) Navigator.pop(ctx);
                      await _loadAllData();
                      setState(() => _expandedDrugId = created.id);
                      _showToast('تمت إضافة الصنف: ${created.tradeName}', isSuccess: true);
                    } catch (e) {
                      _showToast('تعذّر حفظ الصنف: $e', isError: true);
                    }
                  },
                ),
              ],
            );
          },
        ),
      ),
    );
    codeCtrl.dispose();
    nameCtrl.dispose();
    sciCtrl.dispose();
    strengthCtrl.dispose();
    mfgCtrl.dispose();
    barcodeCtrl.dispose();
    stripBarcodeCtrl.dispose();
    shelfCtrl.dispose();
    stripsCtrl.dispose();
    unitsCtrl.dispose();
    minBoxCtrl.dispose();
    buyCtrl.dispose();
    sellCtrl.dispose();
  }

  Future<void> _openReceiveBatchDialog(PharmacyDrug drug) async {
    final batchNoCtrl = TextEditingController();
    final mfgCtrl = TextEditingController(text: todayIso());
    final expCtrl = TextEditingController();
    final boxesCtrl = TextEditingController(text: '1');
    final buyCtrl = TextEditingController(text: drug.buyPriceBox.toString());
    final supplierCtrl = TextEditingController(text: drug.preferredSupplier);

    await showDialog<void>(
      context: context,
      builder: (ctx) => PharmacyTheme.wrapLight(
        ctx,
        AlertDialog(
          backgroundColor: Colors.white,
          titlePadding: EdgeInsets.zero,
          contentPadding: const EdgeInsets.all(12),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(3),
            side: const BorderSide(color: PharmacyTheme.borderOuter),
          ),
          title: Container(
            color: PharmacyTheme.bgToolbar,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: Text(
              'استلام تشغيلة: ${drug.tradeName}',
            style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: PharmacyTheme.primaryDark),
          ),
        ),
        content: SizedBox(
          width: 400,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              _dlgField('رقم التشغيلة *', batchNoCtrl, hint: 'B-2026-01'),
              const SizedBox(height: 8),
              _dlgRow([
                _dlgField('تاريخ الإنتاج', mfgCtrl, hint: 'YYYY-MM-DD'),
                _dlgField('تاريخ الانتهاء *', expCtrl, hint: 'YYYY-MM-DD'),
              ]),
              _dlgRow([
                _dlgField('الكمية (بالعلب)', boxesCtrl, isNumber: true),
                _dlgField('تكلفة العلبة', buyCtrl, isNumber: true),
              ]),
              _dlgField('المورد', supplierCtrl),
            ],
          ),
        ),
        actions: [
          PharmacyToolButton(
            icon: Icons.close,
            label: 'إلغاء',
            fg: PharmacyTheme.textDark,
            onPressed: () => Navigator.pop(ctx),
          ),
          PharmacyToolButton(
            icon: Icons.add_box,
            label: 'إضافة للمخزون',
            bg: PharmacyTheme.saveGreen,
            fg: Colors.white,
            border: PharmacyTheme.saveGreenDark,
            onPressed: () async {
              final batchNo = batchNoCtrl.text.trim().toUpperCase();
              final exp = expCtrl.text.trim();
              if (batchNo.isEmpty || exp.isEmpty) {
                _showToast('رقم التشغيلة وتاريخ الانتهاء إلزاميان.', isError: true);
                return;
              }
              if (classifyExpiry(exp) == ExpiryStatus.expired) {
                _showToast('يُمنع إدخال تشغيلة منتهية الصلاحية إلى المخزون النشط.', isError: true);
                return;
              }
              final boxes = (int.tryParse(boxesCtrl.text) ?? 1).clamp(1, 99999);
              final baseUnits = boxes * baseUnitsPerBox(drug);
              final batch = PharmacyBatch(
                id: 'BAT-${DateTime.now().microsecondsSinceEpoch}',
                drugId: drug.id,
                batchNo: batchNo,
                mfgDate: mfgCtrl.text.trim().isEmpty ? todayIso() : mfgCtrl.text.trim(),
                expiryDate: exp,
                baseUnitsQty: baseUnits,
                buyPricePerBox: (double.tryParse(buyCtrl.text) ?? 0).clamp(0.0, 9999999.0),
                sellPricePerBox: drug.sellPriceBox,
                supplierName: supplierCtrl.text.trim().isEmpty ? drug.preferredSupplier : supplierCtrl.text.trim(),
                receivedAt: todayIso(),
              );
              try {
                await widget.repository.saveBatch(batch, permissions: widget.permissions);
                if (ctx.mounted) Navigator.pop(ctx);
                await _loadAllData();
                setState(() => _expandedDrugId = drug.id);
                _showToast('تمت إضافة التشغيلة $batchNo بنجاح.', isSuccess: true);
              } catch (e) {
                _showToast('تعذّر إضافة التشغيلة: $e', isError: true);
              }
            },
          ),
        ],
      ),
      ),
    );
    batchNoCtrl.dispose();
    mfgCtrl.dispose();
    expCtrl.dispose();
    boxesCtrl.dispose();
    buyCtrl.dispose();
    supplierCtrl.dispose();
  }

  // ===========================================================================
  // التبويب 3: الصلاحية والنواقص
  // ===========================================================================

  Widget _buildAlertsTab() {
    final expBatches = _batches
        .where((b) => b.baseUnitsQty > 0 && classifyExpiry(b.expiryDate) != ExpiryStatus.ok)
        .toList()
      ..sort((a, b) => a.expiryDate.compareTo(b.expiryDate));
    final lowDrugs = _drugs.where((d) {
      final sellable = sellableBaseUnits(_batches, d.id);
      return sellable < d.minStockBoxes * baseUnitsPerBox(d);
    }).toList();

    return SingleChildScrollView(
      padding: const EdgeInsets.all(6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _erpSectionPanel(
            title: 'التشغيلات المنتهية أو القريبة من الانتهاء (${expBatches.length})',
            child: expBatches.isEmpty
                ? _emptyRow('لا توجد تشغيلات منتهية أو قريبة من الانتهاء حالياً.')
                : SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: SizedBox(
                      width: 820,
                      child: Column(
                        children: [
                          const Row(
                            children: [
                              PharmacyHeaderCell(text: 'الصنف', width: 200),
                              PharmacyHeaderCell(text: 'رقم التشغيلة', width: 110),
                              PharmacyHeaderCell(text: 'الانتهاء', width: 100, align: TextAlign.center),
                              PharmacyHeaderCell(text: 'الحالة', width: 115, align: TextAlign.center),
                              PharmacyHeaderCell(text: 'المتبقي', width: 145),
                              PharmacyHeaderCell(text: 'إجراء', width: 150, align: TextAlign.center, showLeftBorder: false),
                            ],
                          ),
                          ...expBatches.map((b) {
                            final d = _wsFindFirst(_drugs, (x) => x.id == b.drugId);
                            final st = classifyExpiry(b.expiryDate);
                            final isExp = st == ExpiryStatus.expired;
                            return Container(
                              height: 30,
                              decoration: BoxDecoration(
                                color: isExp ? PharmacyTheme.statusCriticalBg : PharmacyTheme.statusWarningBg,
                                border: const Border(bottom: BorderSide(color: PharmacyTheme.borderCell)),
                              ),
                              child: Row(
                                children: [
                                  _gridCell(d?.tradeName ?? b.drugId, 200, bold: true),
                                  _gridCell(b.batchNo, 110, color: PharmacyTheme.primary, bold: true),
                                  _gridCell(b.expiryDate, 100, align: TextAlign.center, bold: true),
                                  _gridCell(
                                    b.quarantined ? 'محجور يدوياً' : expiryStatusLabelAr(st),
                                    115,
                                    align: TextAlign.center,
                                    color: isExp ? PharmacyTheme.statusCritical : PharmacyTheme.statusWarning,
                                    bold: true,
                                  ),
                                  _gridCell(d != null ? formatBrokenStock(d, b.baseUnitsQty) : '${b.baseUnitsQty}', 145),
                                  SizedBox(
                                    width: 150,
                                    child: Row(
                                      mainAxisAlignment: MainAxisAlignment.center,
                                      children: [
                                        if (!isExp && _canManageCatalog)
                                          Padding(
                                            padding: const EdgeInsets.only(left: 4),
                                            child: InkWell(
                                              onTap: () => _toggleQuarantine(b),
                                              child: const Text(
                                                'حجر',
                                                style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: PharmacyTheme.primary),
                                              ),
                                            ),
                                          ),
                                        if (d != null && _canManageCatalog)
                                          InkWell(
                                            onTap: () => _openDisposeDialog(b, d),
                                            child: const Text(
                                              'إتلاف',
                                              style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: PharmacyTheme.statusCritical),
                                            ),
                                          ),
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                            );
                          }),
                        ],
                      ),
                    ),
                  ),
          ),
          const SizedBox(height: 8),
          _erpSectionPanel(
            title: 'النواقص وأصناف إعادة الطلب (${lowDrugs.length})',
            child: lowDrugs.isEmpty
                ? _emptyRow('جميع الأصناف فوق حد إعادة الطلب.')
                : SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: SizedBox(
                      width: 780,
                      child: Column(
                        children: [
                          const Row(
                            children: [
                              PharmacyHeaderCell(text: 'رقم الصنف', width: 90),
                              PharmacyHeaderCell(text: 'الاسم التجاري', width: 220),
                              PharmacyHeaderCell(text: 'الرصيد الصالح', width: 160),
                              PharmacyHeaderCell(text: 'حد الطلب (علب)', width: 110, align: TextAlign.center),
                              PharmacyHeaderCell(text: 'المورد المفضل', width: 200, showLeftBorder: false),
                            ],
                          ),
                          ...lowDrugs.map((d) {
                            final sellable = sellableBaseUnits(_batches, d.id);
                            return Container(
                              height: 28,
                              decoration: const BoxDecoration(
                                color: PharmacyTheme.statusWarningBg,
                                border: Border(bottom: BorderSide(color: PharmacyTheme.borderCell)),
                              ),
                              child: Row(
                                children: [
                                  _gridCell(d.code, 90, color: PharmacyTheme.primary, bold: true),
                                  _gridCell(d.tradeName, 220, bold: true),
                                  _gridCell(formatBrokenStock(d, sellable), 160, color: PharmacyTheme.statusWarning, bold: true),
                                  _gridCell('${d.minStockBoxes}', 110, align: TextAlign.center, bold: true),
                                  _gridCell(d.preferredSupplier, 200),
                                ],
                              ),
                            );
                          }),
                        ],
                      ),
                    ),
                  ),
          ),
        ],
      ),
    );
  }

  // ===========================================================================
  // التبويب 4: المشتريات والبونص
  // ===========================================================================

  Widget _buildPurchasesTab() {
    final purchaseMoves = _movements.where((m) => m.type == MovementType.purchase).toList();
    return SingleChildScrollView(
      padding: const EdgeInsets.all(6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
            decoration: PharmacyTheme.innerBox(color: PharmacyTheme.bgToolbar),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                const Text(
                  'سجل فواتير وحركات المشتريات والبونص',
                  style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: PharmacyTheme.primaryDark),
                ),
                PharmacyToolButton(
                  icon: Icons.add,
                  label: 'تسجيل فاتورة شراء / بونص',
                  bg: PharmacyTheme.saveGreen,
                  fg: Colors.white,
                  border: PharmacyTheme.saveGreenDark,
                  onPressed: _canManageCatalog && _drugs.isNotEmpty ? _openPurchaseDialog : null,
                ),
              ],
            ),
          ),
          const SizedBox(height: 6),
          _erpSectionPanel(
            title: 'فواتير المشتريات المسجّلة (${_purchases.length})',
            child: _purchases.isEmpty
                ? _emptyRow('لا توجد فواتير مشتريات مسجّلة بعد.')
                : SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: SizedBox(
                      width: 960,
                      child: Column(
                        children: [
                          const Row(
                            children: [
                              PharmacyHeaderCell(text: 'التاريخ', width: 92, align: TextAlign.center),
                              PharmacyHeaderCell(text: 'رقم المستند', width: 98),
                              PharmacyHeaderCell(text: 'المورد', width: 170),
                              PharmacyHeaderCell(text: 'فاتورة المورد', width: 100),
                              PharmacyHeaderCell(text: 'المخزن', width: 130),
                              PharmacyHeaderCell(text: 'طريقة الدفع', width: 96, align: TextAlign.center),
                              PharmacyHeaderCell(text: 'الصافي', width: 104, align: TextAlign.left),
                              PharmacyHeaderCell(text: 'ملاحظات', width: 110),
                              PharmacyHeaderCell(text: 'البنود', width: 60, align: TextAlign.center, showLeftBorder: false),
                            ],
                          ),
                          ..._purchases.map((p) => Container(
                                height: 29,
                                decoration: const BoxDecoration(
                                  border: Border(bottom: BorderSide(color: PharmacyTheme.borderCell)),
                                ),
                                child: Row(
                                  children: [
                                    _gridCell(p.date, 92, align: TextAlign.center),
                                    _gridCell(p.docNo, 98, color: PharmacyTheme.primary, bold: true),
                                    _gridCell(p.supplierName, 170, bold: true),
                                    _gridCell(p.supplierInvoiceNo.isEmpty ? '—' : p.supplierInvoiceNo, 100),
                                    _gridCell(p.warehouseName.isEmpty ? '—' : p.warehouseName, 130),
                                    _gridCell(_purchasePaymentLabelAr(p.paymentMethod), 96, align: TextAlign.center),
                                    _gridCell(
                                      _effectiveLocked ? '—' : formatMoney(p.netTotal),
                                      104,
                                      align: TextAlign.left,
                                      bold: true,
                                    ),
                                    _gridCell(p.notes.isEmpty ? '—' : p.notes, 110),
                                    SizedBox(
                                      width: 60,
                                      child: Center(
                                        child: InkWell(
                                          onTap: () => _openPurchaseDetailsDialog(p),
                                          child: const Text(
                                            'عرض',
                                            style: TextStyle(
                                              fontSize: 10.2,
                                              fontWeight: FontWeight.w700,
                                              color: PharmacyTheme.primary,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              )),
                        ],
                      ),
                    ),
                  ),
          ),
          const SizedBox(height: 8),
          _erpSectionPanel(
            title: 'حركات التوريد والمشتريات التفصيلية (${purchaseMoves.length})',
            child: purchaseMoves.isEmpty
                ? _emptyRow('لا توجد حركات مشتريات مسجّلة بعد.')
                : SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: SizedBox(
                      width: 860,
                      child: Column(
                        children: [
                          const Row(
                            children: [
                              PharmacyHeaderCell(text: 'التاريخ', width: 96, align: TextAlign.center),
                              PharmacyHeaderCell(text: 'رقم المستند', width: 100),
                              PharmacyHeaderCell(text: 'الصنف', width: 200),
                              PharmacyHeaderCell(text: 'التشغيلة', width: 110),
                              PharmacyHeaderCell(text: 'الكمية المضافة', width: 104, align: TextAlign.center),
                              PharmacyHeaderCell(text: 'ملاحظات / بونص', width: 250, showLeftBorder: false),
                            ],
                          ),
                          ...purchaseMoves.map((m) => Container(
                                height: 28,
                                decoration: const BoxDecoration(
                                  border: Border(bottom: BorderSide(color: PharmacyTheme.borderCell)),
                                ),
                                child: Row(
                                  children: [
                                    _gridCell(m.date, 96, align: TextAlign.center),
                                    _gridCell(m.docNo, 100, color: PharmacyTheme.primary, bold: true),
                                    _gridCell(m.drugName, 200, bold: true),
                                    _gridCell(m.batchNo, 110),
                                    _gridCell('+${m.deltaBaseUnits}', 104, align: TextAlign.center, color: PharmacyTheme.saveGreen, bold: true),
                                    _gridCell(m.note, 250),
                                  ],
                                ),
                              )),
                        ],
                      ),
                    ),
                  ),
          ),
        ],
      ),
    );
  }

  String _purchasePaymentLabelAr(String method) {
    switch (normalizePurchasePaymentMethod(method)) {
      case 'credit':
        return 'آجل';
      case 'transfer':
        return 'تحويل / بطاقة';
      default:
        return 'نقد';
    }
  }

  void _openPurchaseDetailsDialog(PharmacyPurchaseRecord p) {
    List<dynamic> lines = const [];
    try {
      final decoded = jsonDecode(p.linesJson);
      if (decoded is List) lines = decoded;
    } catch (e) {
      debugPrint('تعذّر قراءة بنود فاتورة الشراء: $e');
    }
    showDialog<void>(
      context: context,
      builder: (ctx) => PharmacyTheme.wrapLight(
        ctx,
        AlertDialog(
          backgroundColor: Colors.white,
          titlePadding: EdgeInsets.zero,
          contentPadding: const EdgeInsets.all(12),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(3),
            side: const BorderSide(color: PharmacyTheme.borderOuter),
          ),
          title: Container(
            color: PharmacyTheme.bgToolbar,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: Text(
              'تفاصيل فاتورة الشراء ${p.docNo}',
              style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: PharmacyTheme.primaryDark),
            ),
          ),
          content: SizedBox(
            width: 520,
            child: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    'المورد: ${p.supplierName} • المخزن: ${p.warehouseName} • الدفع: ${_purchasePaymentLabelAr(p.paymentMethod)}',
                    style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: PharmacyTheme.textDark),
                  ),
                  if (!_effectiveLocked) ...[
                    const SizedBox(height: 4),
                    Text(
                      'إجمالي الفاتورة: ${formatMoney(p.netTotal)}',
                      style: const TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w700,
                        color: PharmacyTheme.primaryDark,
                        fontFeatures: PharmacyTheme.tabular,
                      ),
                    ),
                  ],
                  const SizedBox(height: 10),
                  if (lines.isEmpty)
                    const Text('لا توجد بنود تفصيلية مخزّنة.', style: TextStyle(fontSize: 11, color: PharmacyTheme.textMuted))
                  else
                    ...lines.map((raw) {
                      final m = raw is Map ? Map<String, dynamic>.from(raw) : <String, dynamic>{};
                      final dId = '${m['drugId'] ?? m['drug_id'] ?? ''}';
                      final drug = _wsFindFirst(_drugs, (d) => d.id == dId);
                      final name = drug?.tradeName ?? dId;
                      final batchNo = '${m['batchNo'] ?? m['batch_no'] ?? ''}';
                      final exp = '${m['expiryDate'] ?? m['expiry_date'] ?? ''}';
                      final qty = m['qty'] ?? 0;
                      final bonus = m['bonusQty'] ?? m['bonus_qty'] ?? 0;
                      final price = (m['unitBuyPrice'] ?? m['unit_buy_price'] ?? 0) as num;
                      return Container(
                        margin: const EdgeInsets.only(bottom: 5),
                        padding: const EdgeInsets.all(7),
                        decoration: PharmacyTheme.innerBox(color: PharmacyTheme.bgPanel),
                        child: Text(
                          '$name • تشغيلة: $batchNo • انتهاء: $exp • كمية: $qty + بونص: $bonus'
                          '${_effectiveLocked ? '' : ' • تكلفة: ${formatMoney(price.toDouble())}'}',
                          style: const TextStyle(fontSize: 10.8, color: PharmacyTheme.textDark, fontFeatures: PharmacyTheme.tabular),
                        ),
                      );
                    }),
                ],
              ),
            ),
          ),
          actions: [
            PharmacyToolButton(
              icon: Icons.close,
              label: 'إغلاق',
              fg: PharmacyTheme.textDark,
              onPressed: () => Navigator.pop(ctx),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _openPurchaseDialog() async {
    var selectedDrug = _drugs.first;
    final existingDocs = <String>[
      ..._purchases.map((p) => p.docNo),
      ..._movements.where((m) => m.type == MovementType.purchase).map((m) => m.docNo),
    ];
    final docCtrl = TextEditingController(text: _wsNextDocNo('PUR', existingDocs));
    final supplierInvCtrl = TextEditingController();
    final supplierCtrl = TextEditingController(text: selectedDrug.preferredSupplier);
    final batchCtrl = TextEditingController();
    final expCtrl = TextEditingController();
    final qtyCtrl = TextEditingController(text: '10');
    final bonusCtrl = TextEditingController(text: '0');
    final priceCtrl = TextEditingController(text: selectedDrug.buyPriceBox.toString());
    final notesCtrl = TextEditingController();

    int? selectedSupplierId = _wsFindFirst(
      _realSuppliers,
      (s) => s.name.trim().toLowerCase() == supplierCtrl.text.trim().toLowerCase(),
    )?.id;
    int? selectedWarehouseId = _wsFindFirst(_realWarehouses, (w) => w.isDefault)?.id ??
        (_realWarehouses.isNotEmpty ? _realWarehouses.first.id : null);
    String selectedWarehouseName = _wsFindFirst(_realWarehouses, (w) => w.id == selectedWarehouseId)?.name ??
        'المستودع الرئيسي';
    int? selectedCashboxId = _wsFindFirst(_realCashboxes, (c) => c.isMain)?.id ??
        (_realCashboxes.isNotEmpty ? _realCashboxes.first.id : null);
    var paymentMethod = 'نقد';

    await showDialog<void>(
      context: context,
      builder: (ctx) => PharmacyTheme.wrapLight(
        ctx,
        StatefulBuilder(
          builder: (ctx, setDlg) {
            final qty = double.tryParse(qtyCtrl.text) ?? 0;
            final bonus = double.tryParse(bonusCtrl.text) ?? 0;
            final price = double.tryParse(priceCtrl.text) ?? 0;
            final effCost = effectiveUnitCostWithBonus(qty, bonus, price);
            final lineNet = roundMoney(qty * price);
            return AlertDialog(
              backgroundColor: Colors.white,
              titlePadding: EdgeInsets.zero,
              contentPadding: const EdgeInsets.all(12),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(3),
                side: const BorderSide(color: PharmacyTheme.borderOuter),
              ),
              title: Container(
                color: PharmacyTheme.bgToolbar,
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                child: Text(
                  ctx.tr('تسجيل فاتورة شراء / بونص'),
                  style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: PharmacyTheme.primaryDark),
                ),
              ),
              content: SizedBox(
                width: 480,
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _dlgRow([
                        _dlgField('رقم المستند *', docCtrl),
                        _dlgField('رقم فاتورة المورد', supplierInvCtrl),
                      ]),
                      if (_realSuppliers.isNotEmpty) ...[
                        _dlgDropdown<int>(
                          label: 'اختيار مورد مسجّل',
                          value: selectedSupplierId ?? 0,
                          items: [
                            const DropdownMenuItem<int>(value: 0, child: Text('إدخال اسم مورد يدوياً')),
                            ..._realSuppliers.map(
                              (s) => DropdownMenuItem<int>(
                                value: s.id,
                                child: Text(s.name, overflow: TextOverflow.ellipsis),
                              ),
                            ),
                          ],
                          onChanged: (v) {
                            setDlg(() {
                              final resolved = (v == null || v <= 0) ? null : v;
                              selectedSupplierId = resolved;
                              final found = resolved == null
                                  ? null
                                  : _wsFindFirst(_realSuppliers, (s) => s.id == resolved);
                              if (found != null) supplierCtrl.text = found.name;
                            });
                          },
                        ),
                        const SizedBox(height: 8),
                      ],
                      _dlgField('المورد *', supplierCtrl),
                      const SizedBox(height: 8),
                      _dlgRow([
                        if (_realWarehouses.isNotEmpty)
                          _dlgDropdown<int>(
                            label: 'المخزن المستلم',
                            value: selectedWarehouseId ?? _realWarehouses.first.id,
                            items: _realWarehouses
                                .map((w) => DropdownMenuItem<int>(
                                      value: w.id,
                                      child: Text(w.name, overflow: TextOverflow.ellipsis),
                                    ))
                                .toList(),
                            onChanged: (v) {
                              if (v == null) return;
                              setDlg(() {
                                selectedWarehouseId = v;
                                selectedWarehouseName =
                                    _wsFindFirst(_realWarehouses, (w) => w.id == v)?.name ?? 'المستودع الرئيسي';
                              });
                            },
                          ),
                        _dlgDropdown<String>(
                          label: 'طريقة الدفع',
                          value: paymentMethod,
                          items: const [
                            DropdownMenuItem(value: 'نقد', child: Text('نقد')),
                            DropdownMenuItem(value: 'تحويل', child: Text('تحويل / بطاقة')),
                            DropdownMenuItem(value: 'آجل', child: Text('آجل على المورد')),
                          ],
                          onChanged: (v) {
                            if (v != null) setDlg(() => paymentMethod = v);
                          },
                        ),
                      ]),
                      if (paymentMethod != 'آجل' && _realCashboxes.isNotEmpty) ...[
                        _dlgDropdown<int>(
                          label: 'الصندوق المدفوع منه',
                          value: selectedCashboxId ?? _realCashboxes.first.id,
                          items: _realCashboxes
                              .map((c) => DropdownMenuItem<int>(
                                    value: c.id,
                                    child: Text('${c.name} (${c.currency})', overflow: TextOverflow.ellipsis),
                                  ))
                              .toList(),
                          onChanged: (v) => setDlg(() => selectedCashboxId = v),
                        ),
                        const SizedBox(height: 8),
                      ],
                      _dlgDropdown<String>(
                        label: 'الصنف الدوائي',
                        value: selectedDrug.id,
                        items: _drugs
                            .map((d) => DropdownMenuItem(
                                  value: d.id,
                                  child: Text('${d.code} - ${d.tradeName}', overflow: TextOverflow.ellipsis),
                                ))
                            .toList(),
                        onChanged: (id) {
                          final found = _wsFindFirst(_drugs, (d) => d.id == id);
                          if (found != null) {
                            setDlg(() {
                              selectedDrug = found;
                              supplierCtrl.text = found.preferredSupplier;
                              selectedSupplierId = _wsFindFirst(
                                _realSuppliers,
                                (s) => s.name.trim().toLowerCase() == found.preferredSupplier.trim().toLowerCase(),
                              )?.id;
                              priceCtrl.text = found.buyPriceBox.toString();
                            });
                          }
                        },
                      ),
                      const SizedBox(height: 8),
                      _dlgRow([
                        _dlgField('رقم التشغيلة *', batchCtrl, hint: 'B-2026-09'),
                        _dlgField('تاريخ الانتهاء *', expCtrl, hint: 'YYYY-MM-DD'),
                      ]),
                      _dlgRow([
                        _dlgField('الكمية (علب) *', qtyCtrl, isNumber: true, onChanged: (_) => setDlg(() {})),
                        _dlgField('البونص المجاني', bonusCtrl, isNumber: true, onChanged: (_) => setDlg(() {})),
                      ]),
                      _dlgRow([
                        _dlgField('سعر شراء العلبة', priceCtrl, isNumber: true, onChanged: (_) => setDlg(() {})),
                        _dlgField('ملاحظات', notesCtrl),
                      ]),
                      Container(
                        padding: const EdgeInsets.all(7),
                        decoration: PharmacyTheme.innerBox(color: PharmacyTheme.bgToolbar),
                        child: Text(
                          'إجمالي الفاتورة: ${formatMoney(lineNet)} • التكلفة الفعلية للعلبة بعد البونص: ${formatMoney(effCost)}',
                          style: const TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w700,
                            color: PharmacyTheme.primaryDark,
                            fontFeatures: PharmacyTheme.tabular,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              actions: [
                PharmacyToolButton(
                  icon: Icons.close,
                  label: 'إلغاء',
                  fg: PharmacyTheme.textDark,
                  onPressed: () => Navigator.pop(ctx),
                ),
                PharmacyToolButton(
                  icon: Icons.save,
                  label: 'حفظ واستلام',
                  bg: PharmacyTheme.saveGreen,
                  fg: Colors.white,
                  border: PharmacyTheme.saveGreenDark,
                  onPressed: () async {
                    final batchNo = batchCtrl.text.trim().toUpperCase();
                    final exp = expCtrl.text.trim();
                    final parsedQty = double.tryParse(qtyCtrl.text) ?? 0;
                    final parsedBonus = double.tryParse(bonusCtrl.text) ?? 0;
                    final parsedPrice = double.tryParse(priceCtrl.text) ?? -1;
                    if (batchNo.isEmpty || exp.isEmpty) {
                      _showToast('رقم التشغيلة وتاريخ الانتهاء إلزاميان.', isError: true);
                      return;
                    }
                    if (classifyExpiry(exp) == ExpiryStatus.expired) {
                      _showToast('يُمنع استلام تشغيلة منتهية الصلاحية أو بتاريخ غير صالح.', isError: true);
                      return;
                    }
                    if (parsedQty <= 0 || parsedBonus < 0 || parsedPrice < 0) {
                      _showToast('تحقق من صحة الكمية والبونص وسعر الشراء.', isError: true);
                      return;
                    }
                    try {
                      await widget.repository.savePurchase(
                        docNo: docCtrl.text.trim(),
                        supplierName: supplierCtrl.text.trim(),
                        supplierInvoiceNo: supplierInvCtrl.text.trim(),
                        date: todayIso(),
                        paymentMethod: paymentMethod,
                        notes: notesCtrl.text.trim().isEmpty ? 'توريد من واجهة الصيدلية' : notesCtrl.text.trim(),
                        warehouseName: selectedWarehouseName,
                        warehouseId: selectedWarehouseId,
                        supplierAccountId: selectedSupplierId,
                        cashboxId: paymentMethod == 'آجل' ? null : selectedCashboxId,
                        linesData: [
                          {
                            'drugId': selectedDrug.id,
                            'batchNo': batchNo,
                            'expiryDate': exp,
                            'unit': 'box',
                            'qty': parsedQty,
                            'bonusQty': parsedBonus,
                            'unitBuyPrice': parsedPrice,
                            'sellPriceBox': selectedDrug.sellPriceBox,
                          }
                        ],
                        permissions: widget.permissions,
                        enteredBy: widget.currentPharmacist,
                      );
                      if (ctx.mounted) Navigator.pop(ctx);
                      await _loadAllData();
                      _showToast('تم تسجيل فاتورة الشراء واستلام التشغيلة بنجاح.', isSuccess: true);
                    } catch (e) {
                      _showToast('تعذّر حفظ المشتريات: $e', isError: true);
                    }
                  },
                ),
              ],
            );
          },
        ),
      ),
    );
    docCtrl.dispose();
    supplierInvCtrl.dispose();
    supplierCtrl.dispose();
    batchCtrl.dispose();
    expCtrl.dispose();
    qtyCtrl.dispose();
    bonusCtrl.dispose();
    priceCtrl.dispose();
    notesCtrl.dispose();
  }

  // ===========================================================================
  // التبويب 5: البدائل العلمية وسجل الوصفات
  // ===========================================================================

  Widget _buildClinicalTab() {
    final q = _clinicalQuery.trim().toLowerCase();
    final matched = _drugs.where((d) {
      if (q.isEmpty) return true;
      return d.tradeName.toLowerCase().contains(q) || d.scientificName.toLowerCase().contains(q);
    }).toList();

    final rxLogs = <({String date, String invNo, String patient, String doctor, String rxNo, String drugName, String level, String batchNo})>[];
    for (final inv in _invoices.where((i) => i.status == 'posted')) {
      for (final l in inv.lines) {
        final d = _wsFindFirst(_drugs, (x) => x.id == l.drugId);
        if (d != null && d.controlLevel != DrugControlLevel.otc) {
          rxLogs.add((
            date: inv.date,
            invNo: inv.invoiceNo,
            patient: inv.customerName,
            doctor: inv.doctorName,
            rxNo: inv.prescriptionNo,
            drugName: d.tradeName,
            level: controlLabelAr(d.controlLevel),
            batchNo: l.batchNo,
          ));
        }
      }
    }

    return SingleChildScrollView(
      padding: const EdgeInsets.all(6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _erpSectionPanel(
            title: 'دليل البدائل العلمية حسب المادة الفعالة',
            trailing: SizedBox(
              width: 220,
              height: 26,
              child: TextField(
                controller: _clinicalSearchCtrl,
                onChanged: (v) => setState(() => _clinicalQuery = v),
                cursorColor: PharmacyTheme.primary,
                style: const TextStyle(fontSize: 10.5, color: PharmacyTheme.textDark),
                decoration: PharmacyTheme.erpFieldDecoration(
                  hint: 'بحث بالاسم أو المادة الفعالة...',
                  borderColor: PharmacyTheme.borderOuter,
                  prefixIcon: const Icon(Icons.search, size: 13, color: PharmacyTheme.textMuted),
                ),
              ),
            ),
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: SizedBox(
                width: 820,
                child: Column(
                  children: [
                    const Row(
                      children: [
                        PharmacyHeaderCell(text: 'الصنف', width: 200),
                        PharmacyHeaderCell(text: 'المادة الفعالة', width: 170),
                        PharmacyHeaderCell(text: 'البدائل المتاحة', width: 350),
                        PharmacyHeaderCell(text: 'المتاح', width: 100, align: TextAlign.center, showLeftBorder: false),
                      ],
                    ),
                    ...matched.map((d) {
                      final subs = findScientificSubstitutes(_drugs, d.id);
                      final avail = sellableBaseUnits(_batches, d.id);
                      return Container(
                        height: 28,
                        decoration: const BoxDecoration(
                          border: Border(bottom: BorderSide(color: PharmacyTheme.borderCell)),
                        ),
                        child: Row(
                          children: [
                            _gridCell('${d.tradeName} ${d.strength}', 200, bold: true),
                            _gridCell(d.scientificName, 170, color: PharmacyTheme.primary),
                            _gridCell(
                              subs.isEmpty ? 'لا توجد بدائل' : subs.map((s) => s.tradeName).join(' • '),
                              350,
                              color: PharmacyTheme.textLabel,
                            ),
                            _gridCell(formatBrokenStock(d, avail), 100, align: TextAlign.center, bold: true),
                          ],
                        ),
                      );
                    }),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(height: 8),
          _erpSectionPanel(
            title: 'سجل صرف الأدوية بوصفة طبية والمراقبة (${rxLogs.length})',
            child: rxLogs.isEmpty
                ? _emptyRow('لم يتم صرف أدوية بوصفة أو مراقبة في الفواتير المرحّلة بعد.')
                : SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: SizedBox(
                      width: 860,
                      child: Column(
                        children: [
                          const Row(
                            children: [
                              PharmacyHeaderCell(text: 'التاريخ', width: 90, align: TextAlign.center),
                              PharmacyHeaderCell(text: 'الفاتورة', width: 90),
                              PharmacyHeaderCell(text: 'المريض', width: 140),
                              PharmacyHeaderCell(text: 'الطبيب', width: 130),
                              PharmacyHeaderCell(text: 'رقم الوصفة', width: 96),
                              PharmacyHeaderCell(text: 'الدواء', width: 154),
                              PharmacyHeaderCell(text: 'الرقابة', width: 80, align: TextAlign.center),
                              PharmacyHeaderCell(text: 'التشغيلة', width: 80, align: TextAlign.center, showLeftBorder: false),
                            ],
                          ),
                          ...rxLogs.map((r) => Container(
                                height: 28,
                                decoration: const BoxDecoration(
                                  border: Border(bottom: BorderSide(color: PharmacyTheme.borderCell)),
                                ),
                                child: Row(
                                  children: [
                                    _gridCell(r.date, 90, align: TextAlign.center),
                                    _gridCell(r.invNo, 90, color: PharmacyTheme.primary, bold: true),
                                    _gridCell(r.patient, 140),
                                    _gridCell(r.doctor.isEmpty ? '—' : r.doctor, 130),
                                    _gridCell(r.rxNo.isEmpty ? '—' : r.rxNo, 96, bold: true),
                                    _gridCell(r.drugName, 154, bold: true),
                                    _gridCell(r.level, 80, align: TextAlign.center, color: PharmacyTheme.statusCritical),
                                    _gridCell(r.batchNo, 80, align: TextAlign.center),
                                  ],
                                ),
                              )),
                        ],
                      ),
                    ),
                  ),
          ),
        ],
      ),
    );
  }

  // ===========================================================================
  // التبويب 6: الحركات والربحية (بدون ورديات — الورديات تُدار في النظام الأساسي فقط)
  // ===========================================================================

  Widget _buildOperationsTab() {
    final today = todayIso();
    final summary = computeShiftSummary(_invoices, today);
    final profRows = _effectiveLocked
        ? const <DrugProfitabilityRow>[]
        : buildProfitabilityRows(_drugs, _batches, _invoices, today);
    return SingleChildScrollView(
      padding: const EdgeInsets.all(6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _erpSectionPanel(
            title: 'ملخص مبيعات اليوم ($today)',
            child: Padding(
              padding: const EdgeInsets.all(8),
              child: Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  _statCard('عدد الفواتير', '${summary.invoiceCount}', PharmacyTheme.primary),
                  _statCard('مبيعات نقدية', formatMoney(summary.cashSales), PharmacyTheme.saveGreen),
                  _statCard('تحويل / بطاقة', formatMoney(summary.transferSales), PharmacyTheme.primary),
                  _statCard('آجل', formatMoney(summary.creditSales), PharmacyTheme.statusWarning),
                  _statCard('حصة التأمين', formatMoney(summary.insuranceShare), PharmacyTheme.primary),
                  _statCard('المرتجعات', formatMoney(summary.returnsTotal), PharmacyTheme.statusCritical),
                  _statCard('صافي النقد', formatMoney(summary.expectedCash), PharmacyTheme.primaryDark),
                ],
              ),
            ),
          ),
          if (!_effectiveLocked) ...[
            const SizedBox(height: 8),
            _erpSectionPanel(
              title: 'تحليل الربحية والأصناف الراكدة (${profRows.length})',
              child: profRows.isEmpty
                  ? _emptyRow('لا توجد بيانات أصناف لعرض الربحية.')
                  : SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: SizedBox(
                        width: 900,
                        child: Column(
                          children: [
                            const Row(
                              children: [
                                PharmacyHeaderCell(text: 'الصنف', width: 190),
                                PharmacyHeaderCell(text: 'المباع (وحدة)', width: 90, align: TextAlign.center),
                                PharmacyHeaderCell(text: 'الإيراد', width: 96, align: TextAlign.left),
                                PharmacyHeaderCell(text: 'التكلفة التقديرية', width: 104, align: TextAlign.left),
                                PharmacyHeaderCell(text: 'مجمل الربح', width: 96, align: TextAlign.left),
                                PharmacyHeaderCell(text: 'الهامش %', width: 76, align: TextAlign.center),
                                PharmacyHeaderCell(text: 'قيمة المخزون', width: 104, align: TextAlign.left),
                                PharmacyHeaderCell(text: 'الحالة', width: 144, align: TextAlign.center, showLeftBorder: false),
                              ],
                            ),
                            ...profRows.take(50).map((p) => Container(
                                  height: 28,
                                  decoration: BoxDecoration(
                                    color: p.isSlowMoving ? PharmacyTheme.statusWarningBg : Colors.white,
                                    border: const Border(bottom: BorderSide(color: PharmacyTheme.borderCell)),
                                  ),
                                  child: Row(
                                    children: [
                                      _gridCell(p.drug.tradeName, 190, bold: true),
                                      _gridCell('${p.soldBaseQty}', 90, align: TextAlign.center),
                                      _gridCell(formatMoney(p.revenue), 96, align: TextAlign.left),
                                      _gridCell(formatMoney(p.estimatedCost), 104, align: TextAlign.left),
                                      _gridCell(
                                        formatMoney(p.grossProfit),
                                        96,
                                        align: TextAlign.left,
                                        color: p.grossProfit >= 0 ? PharmacyTheme.saveGreen : PharmacyTheme.statusCritical,
                                        bold: true,
                                      ),
                                      _gridCell('${p.marginPercent.toStringAsFixed(1)}%', 76, align: TextAlign.center),
                                      _gridCell(formatMoney(p.stockCostValue), 104, align: TextAlign.left),
                                      _gridCell(
                                        p.isSlowMoving ? 'راكد (يحتاج مراجعة)' : 'نشط',
                                        144,
                                        align: TextAlign.center,
                                        color: p.isSlowMoving ? PharmacyTheme.statusWarning : PharmacyTheme.saveGreen,
                                        bold: p.isSlowMoving,
                                      ),
                                    ],
                                  ),
                                )),
                          ],
                        ),
                      ),
                    ),
            ),
          ],
          const SizedBox(height: 8),
          _erpSectionPanel(
            title: 'سجل حركات الأدوية والتشغيلات (${_movements.length})',
            child: _movements.isEmpty
                ? _emptyRow('لا توجد حركات مسجّلة حتى الآن.')
                : SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: SizedBox(
                      width: 880,
                      child: Column(
                        children: [
                          const Row(
                            children: [
                              PharmacyHeaderCell(text: 'التاريخ', width: 90, align: TextAlign.center),
                              PharmacyHeaderCell(text: 'النوع', width: 92, align: TextAlign.center),
                              PharmacyHeaderCell(text: 'المستند', width: 94),
                              PharmacyHeaderCell(text: 'الدواء', width: 174),
                              PharmacyHeaderCell(text: 'التشغيلة', width: 96),
                              PharmacyHeaderCell(text: 'التغير', width: 70, align: TextAlign.center),
                              PharmacyHeaderCell(text: 'الرصيد بعد', width: 76, align: TextAlign.center),
                              PharmacyHeaderCell(text: 'البيان', width: 188, showLeftBorder: false),
                            ],
                          ),
                          ..._movements.take(100).map((m) => Container(
                                height: 28,
                                decoration: const BoxDecoration(
                                  border: Border(bottom: BorderSide(color: PharmacyTheme.borderCell)),
                                ),
                                child: Row(
                                  children: [
                                    _gridCell(m.date, 90, align: TextAlign.center),
                                    _gridCell(movementTypeLabelAr(m.type), 92, align: TextAlign.center, bold: true),
                                    _gridCell(m.docNo, 94, color: PharmacyTheme.primary, bold: true),
                                    _gridCell(m.drugName, 174, bold: true),
                                    _gridCell(m.batchNo, 96),
                                    _gridCell(
                                      m.deltaBaseUnits > 0 ? '+${m.deltaBaseUnits}' : '${m.deltaBaseUnits}',
                                      70,
                                      align: TextAlign.center,
                                      color: m.deltaBaseUnits >= 0 ? PharmacyTheme.saveGreen : PharmacyTheme.statusCritical,
                                      bold: true,
                                    ),
                                    _gridCell('${m.balanceAfterBaseUnits}', 76, align: TextAlign.center),
                                    _gridCell(m.note, 188),
                                  ],
                                ),
                              )),
                        ],
                      ),
                    ),
                  ),
          ),
        ],
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // عناصر مساعدة مشتركة لنمط Onyx Pro ERP
  // ---------------------------------------------------------------------------

  Widget _erpSectionPanel({
    required String title,
    required Widget child,
    Widget? trailing,
  }) {
    return Container(
      decoration: PharmacyTheme.panelBox(color: Colors.white),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            decoration: const BoxDecoration(
              color: PharmacyTheme.bgToolbar,
              border: Border(bottom: BorderSide(color: PharmacyTheme.borderGridHeader)),
            ),
            child: Wrap(
              spacing: 8,
              runSpacing: 4,
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(
                  title,
                  style: const TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w700,
                    color: PharmacyTheme.primaryDark,
                  ),
                ),
                if (trailing != null) trailing,
              ],
            ),
          ),
          child,
        ],
      ),
    );
  }

  Widget _emptyRow(String message) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 22),
      child: Center(
        child: Text(
          message,
          style: const TextStyle(fontSize: 11.5, color: PharmacyTheme.textMuted),
        ),
      ),
    );
  }

  Widget _statCard(String label, String value, Color accent) {
    return Container(
      width: 148,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: PharmacyTheme.innerBox(color: PharmacyTheme.bgPanel),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: const TextStyle(fontSize: 10, fontWeight: FontWeight.w700, color: PharmacyTheme.textLabel)),
          const SizedBox(height: 3),
          Text(
            value,
            style: TextStyle(
              fontSize: 13.5,
              fontWeight: FontWeight.w700,
              color: accent,
              fontFeatures: PharmacyTheme.tabular,
            ),
          ),
        ],
      ),
    );
  }

  Widget _dlgRow(List<Widget> children) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          for (var i = 0; i < children.length; i++) ...[
            if (i > 0) const SizedBox(width: 8),
            Expanded(child: children[i]),
          ],
        ],
      ),
    );
  }

  Widget _dlgField(
    String label,
    TextEditingController ctrl, {
    bool isNumber = false,
    String? hint,
    ValueChanged<String>? onChanged,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: PharmacyTheme.labelStyle),
        const SizedBox(height: 3),
        SizedBox(
          height: 30,
          child: TextField(
            controller: ctrl,
            keyboardType: isNumber
                ? const TextInputType.numberWithOptions(decimal: true)
                : TextInputType.text,
            cursorColor: PharmacyTheme.primary,
            style: const TextStyle(
              fontSize: 11.5,
              color: PharmacyTheme.textDark,
              fontFeatures: PharmacyTheme.tabular,
            ),
            onChanged: onChanged,
            decoration: PharmacyTheme.erpFieldDecoration(hint: hint),
          ),
        ),
      ],
    );
  }

  Widget _dlgDropdown<T>({
    required String label,
    required T value,
    required List<DropdownMenuItem<T>> items,
    required ValueChanged<T?> onChanged,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: PharmacyTheme.labelStyle),
        const SizedBox(height: 3),
        PharmacyDropdown<T>(
          value: value,
          items: items,
          onChanged: onChanged,
          height: 30,
          fontSize: 11.5,
          itemHeight: 32,
          extraMenuWidth: 44,
        ),
      ],
    );
  }
}

class _ShortcutChip extends StatelessWidget {
  final String keyLabel;
  final String text;
  const _ShortcutChip(this.keyLabel, this.text);

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
          decoration: BoxDecoration(
            color: Colors.white.withOpacity(0.16),
            borderRadius: BorderRadius.circular(2),
          ),
          child: Text(
            keyLabel,
            style: const TextStyle(
              fontSize: 9.5,
              fontWeight: FontWeight.w700,
              color: Colors.white,
              fontFeatures: PharmacyTheme.tabular,
            ),
          ),
        ),
        const SizedBox(width: 4),
        Text(text, style: const TextStyle(fontSize: 10, color: PharmacyTheme.textLightBlue)),
      ],
    );
  }
}
