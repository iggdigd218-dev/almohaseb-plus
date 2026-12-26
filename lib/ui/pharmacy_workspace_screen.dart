// مساحة عمل نشاط الصيدليات والمستودعات الطبية (Pharmacy Workspace Screen)
// تتضمن التبويبات الستة الكاملة لمنظومة الصيدليات المتكاملة

import 'package:flutter/material.dart';

import '../core/pharmacy_rules.dart';
import '../core/rbac.dart';
import '../data/pharmacy_repository.dart';
import 'pharmacy_pos_screen.dart';
import 'pharmacy_theme.dart';

class PharmacyWorkspaceScreen extends StatefulWidget {
  final PharmacyRepository repository;
  final EffectivePermissions permissions;
  final String currentPharmacist;
  final String? workspaceTitle;
  final VoidCallback? onOpenSettings;
  final VoidCallback? onOpenSyncOps;
  final VoidCallback? onOpenBackup;
  final VoidCallback? onOpenGroup;
  final VoidCallback? onSwitchWorkspace;

  const PharmacyWorkspaceScreen({
    super.key,
    required this.repository,
    required this.permissions,
    required this.currentPharmacist,
    this.workspaceTitle,
    this.onOpenSettings,
    this.onOpenSyncOps,
    this.onOpenBackup,
    this.onOpenGroup,
    this.onSwitchWorkspace,
  });

  @override
  State<PharmacyWorkspaceScreen> createState() =>
      _PharmacyWorkspaceScreenState();
}

class _PharmacyWorkspaceScreenState extends State<PharmacyWorkspaceScreen>
    with SingleTickerProviderStateMixin {
  late final TabController _tabController;

  List<PharmacyDrug> _drugs = [];
  List<PharmacyBatch> _batches = [];
  List<PharmacyInvoice> _invoices = [];
  List<ShiftCloseRecord> _shifts = [];
  List<DrugMovementRecord> _movements = [];
  bool _loading = true;

  // فلاتر البحث في المخزون
  String _inventorySearch = '';

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 6, vsync: this);
    _loadAllData();
  }

  @override
  void dispose() {
    _tabController.dispose();
    super.dispose();
  }

  void _showSnack(String message, {bool isError = false}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message, style: const TextStyle(fontFamily: 'Cairo')),
        backgroundColor:
            isError ? Colors.red.shade700 : PharmacyTheme.primary,
      ),
    );
  }

  Future<void> _loadAllData() async {
    if (mounted) setState(() => _loading = true);
    try {
      await widget.repository.seedInitialDataIfEmpty();
      final drugs = await widget.repository.getDrugs(
        includeInactive: true,
        isAdmin: widget.permissions.isAdmin,
        permissions: widget.permissions,
      );
      final batches = await widget.repository.getBatches(
        isAdmin: widget.permissions.isAdmin,
        permissions: widget.permissions,
      );
      final invoices = await widget.repository.getInvoices(
        permissions: widget.permissions,
      );
      final shifts = await widget.repository.getShifts(
        permissions: widget.permissions,
      );
      final movements = await widget.repository.getMovements(
        permissions: widget.permissions,
      );

      if (!mounted) return;
      setState(() {
        _drugs = drugs;
        _batches = batches;
        _invoices = invoices;
        _shifts = shifts;
        _movements = movements;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _loading = false);
      _showSnack('خطأ أثناء تحميل بيانات الصيدلية: $e', isError: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Directionality(
      textDirection: TextDirection.rtl,
      child: Scaffold(
        backgroundColor: PharmacyTheme.bgCanvas,
        appBar: AppBar(
          automaticallyImplyLeading: false,
          backgroundColor: PharmacyTheme.primaryDark,
          title: Row(
            children: [
              const Icon(Icons.local_pharmacy, color: Colors.white, size: 24),
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  (widget.workspaceTitle ?? '').trim().isNotEmpty
                      ? widget.workspaceTitle!.trim()
                      : 'منظومة الصيدلية والمستلزمات الطبية',
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontFamily: 'Cairo',
                    fontSize: 16,
                    fontWeight: FontWeight.bold,
                    color: Colors.white,
                  ),
                ),
              ),
              const Spacer(),
              if (widget.permissions.isAdmin)
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  decoration: BoxDecoration(
                    color: Colors.amber.shade700,
                    borderRadius: BorderRadius.circular(4),
                  ),
                  child: const Text(
                    'وضع المدير (التكاليف متاحة)',
                    style: TextStyle(
                      fontSize: 11,
                      fontFamily: 'Cairo',
                      color: Colors.white,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
              const SizedBox(width: 8),
              IconButton(
                icon: const Icon(Icons.refresh, color: Colors.white),
                tooltip: 'تحديث البيانات',
                onPressed: _loadAllData,
              ),
              if (widget.onOpenSettings != null ||
                  widget.onOpenSyncOps != null ||
                  widget.onOpenBackup != null ||
                  widget.onOpenGroup != null ||
                  widget.onSwitchWorkspace != null)
                PopupMenuButton<String>(
                  key: const ValueKey('pharmacy_admin_menu'),
                  tooltip: 'إدارة المنشأة',
                  icon: const Icon(Icons.more_vert, color: Colors.white),
                  onSelected: (val) {
                    switch (val) {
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
                  itemBuilder: (_) => [
                    if (widget.onOpenSyncOps != null)
                      const PopupMenuItem(
                        value: 'sync',
                        child: Text('المزامنة السحابية',
                            style: TextStyle(fontFamily: 'Cairo')),
                      ),
                    if (widget.onOpenGroup != null)
                      const PopupMenuItem(
                        value: 'group',
                        child: Text('إدارة الأجهزة والمجموعة',
                            style: TextStyle(fontFamily: 'Cairo')),
                      ),
                    if (widget.onOpenBackup != null)
                      const PopupMenuItem(
                        value: 'backup',
                        child: Text('النسخ الاحتياطي',
                            style: TextStyle(fontFamily: 'Cairo')),
                      ),
                    if (widget.onSwitchWorkspace != null)
                      const PopupMenuItem(
                        value: 'workspace',
                        child: Text('تبديل المنشأة',
                            style: TextStyle(fontFamily: 'Cairo')),
                      ),
                    if (widget.onOpenSettings != null)
                      const PopupMenuItem(
                        value: 'settings',
                        child: Text('الإعدادات',
                            style: TextStyle(fontFamily: 'Cairo')),
                      ),
                  ],
                ),
            ],
          ),
          bottom: TabBar(
            controller: _tabController,
            isScrollable: true,
            indicatorColor: Colors.white,
            indicatorWeight: 3,
            labelStyle: const TextStyle(
              fontFamily: 'Cairo',
              fontWeight: FontWeight.bold,
              fontSize: 13,
            ),
            tabs: const [
              Tab(
                icon: Icon(Icons.point_of_sale, size: 18),
                text: 'نقطة البيع (POS)',
              ),
              Tab(
                icon: Icon(Icons.medication, size: 18),
                text: 'المخزون والتشغيلات',
              ),
              Tab(
                icon: Icon(Icons.warning_amber, size: 18),
                text: 'التنبيهات والصلاحية',
              ),
              Tab(
                icon: Icon(Icons.shopping_bag, size: 18),
                text: 'المشتريات والبونص',
              ),
              Tab(
                icon: Icon(Icons.science, size: 18),
                text: 'البدائل والوصفات',
              ),
              Tab(
                icon: Icon(Icons.lock_clock, size: 18),
                text: 'الورديات والحركات',
              ),
            ],
          ),
        ),
        body: _loading
            ? const Center(child: CircularProgressIndicator())
            : TabBarView(
                controller: _tabController,
                children: [
                  PharmacyPosScreen(
                    repository: widget.repository,
                    permissions: widget.permissions,
                    currentPharmacist: widget.currentPharmacist,
                  ),
                  _buildInventoryTab(),
                  _buildAlertsTab(),
                  _buildPurchasesTab(),
                  _buildClinicalTab(),
                  _buildOperationsTab(),
                ],
              ),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // تبويب 2: المخزون والتشغيلات
  // ---------------------------------------------------------------------------

  Widget _buildInventoryTab() {
    final filtered = _drugs.where((d) {
      if (_inventorySearch.isEmpty) return true;
      final q = _inventorySearch.toLowerCase();
      return d.tradeName.toLowerCase().contains(q) ||
          d.scientificName.toLowerCase().contains(q) ||
          d.code.toLowerCase().contains(q) ||
          d.barcodeBox.contains(q);
    }).toList();

    return Padding(
      padding: const EdgeInsets.all(12.0),
      child: Column(
        children: [
          Row(
            children: [
              Expanded(
                child: TextField(
                  style: const TextStyle(fontSize: 13, fontFamily: 'Cairo'),
                  decoration: PharmacyTheme.compactInput(
                    'بحث في دليل الأدوية بالاسم، المادة، أو الباركود...',
                    prefixIcon: const Icon(Icons.search, size: 20),
                  ),
                  onChanged: (v) => setState(() => _inventorySearch = v),
                ),
              ),
              const SizedBox(width: 12),
              if (widget.permissions.isAdmin || widget.permissions.canManageItems)
                ElevatedButton.icon(
                  icon: const Icon(Icons.add, size: 18),
                  label: const Text(
                    'إضافة دواء جديد',
                    style: TextStyle(fontFamily: 'Cairo'),
                  ),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: PharmacyTheme.primary,
                    foregroundColor: Colors.white,
                  ),
                  onPressed: _openAddDrugDialog,
                ),
            ],
          ),
          const SizedBox(height: 12),
          Expanded(
            child: Container(
              decoration: PharmacyTheme.compactCardDecoration,
              child: ListView.separated(
                itemCount: filtered.length,
                separatorBuilder: (_, __) => const Divider(
                  height: 1,
                  color: PharmacyTheme.borderSubtle,
                ),
                itemBuilder: (context, idx) {
                  final drug = filtered[idx];
                  final drugBatches =
                      _batches.where((b) => b.drugId == drug.id).toList();
                  final totalBase = drugBatches.fold<int>(
                    0,
                    (s, b) => s + b.baseUnitsQty,
                  );
                  final brokenStock = formatBrokenStock(drug, totalBase);

                  return ExpansionTile(
                    title: Row(
                      children: [
                        Text(
                          drug.tradeName,
                          style: const TextStyle(
                            fontWeight: FontWeight.bold,
                            fontSize: 14,
                            fontFamily: 'Cairo',
                          ),
                        ),
                        const SizedBox(width: 8),
                        Flexible(
                          child: Text(
                            '(${drug.scientificName})',
                            overflow: TextOverflow.ellipsis,
                            style: PharmacyTheme.subtextStyle,
                          ),
                        ),
                        const Spacer(),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: PharmacyTheme.primaryLight,
                            borderRadius: BorderRadius.circular(4),
                          ),
                          child: Text(
                            brokenStock,
                            style: const TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.bold,
                              color: PharmacyTheme.primaryDark,
                              fontFamily: 'Cairo',
                            ),
                          ),
                        ),
                      ],
                    ),
                    subtitle: Text(
                      'الرمز: ${drug.code} • العلبة: ${drug.sellPriceBox} YER • الشريط: ${drug.sellPriceStrip} YER • الحبة: ${drug.sellPriceUnit} YER • الرف: ${drug.shelfLocation}',
                      style: PharmacyTheme.subtextStyle,
                    ),
                    children: [
                      Container(
                        color: Colors.grey.shade50,
                        padding: const EdgeInsets.all(12),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text(
                              'التشغيلات المسجلة لهذا الدواء:',
                              style: TextStyle(
                                fontWeight: FontWeight.bold,
                                fontSize: 12,
                                fontFamily: 'Cairo',
                              ),
                            ),
                            const SizedBox(height: 6),
                            if (drugBatches.isEmpty)
                              const Text(
                                'لا توجد تشغيلات مسجلة حالياً.',
                                style: TextStyle(
                                  fontSize: 11,
                                  fontFamily: 'Cairo',
                                  color: Colors.grey,
                                ),
                              )
                            else
                              ...drugBatches.map(
                                (b) => Padding(
                                  padding:
                                      const EdgeInsets.symmetric(vertical: 2),
                                  child: Row(
                                    children: [
                                      Text(
                                        'رقم التشغيلة: ${b.batchNo}',
                                        style: const TextStyle(
                                          fontSize: 12,
                                          fontWeight: FontWeight.bold,
                                          fontFamily: 'Cairo',
                                        ),
                                      ),
                                      const SizedBox(width: 12),
                                      Text(
                                        'الصلاحية: ${b.expiryDate}',
                                        style: const TextStyle(
                                          fontSize: 12,
                                          fontFamily: 'Cairo',
                                        ),
                                      ),
                                      const SizedBox(width: 12),
                                      Text(
                                        'الرصيد: ${formatBrokenStock(drug, b.baseUnitsQty)}',
                                        style: const TextStyle(
                                          fontSize: 12,
                                          fontFamily: 'Cairo',
                                        ),
                                      ),
                                      const Spacer(),
                                      if (widget.permissions.isAdmin)
                                        Text(
                                          'تكلفة العلبة: ${b.buyPricePerBox} YER',
                                          style: const TextStyle(
                                            fontSize: 11,
                                            color: Colors.blueGrey,
                                            fontFamily: 'Cairo',
                                          ),
                                        ),
                                    ],
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ],
                  );
                },
              ),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _openAddDrugDialog() async {
    final saved = await showDialog<bool>(
      context: context,
      builder: (_) => _AddDrugDialog(
        repository: widget.repository,
        permissions: widget.permissions,
      ),
    );
    if (saved == true && mounted) {
      await _loadAllData();
    }
  }

  // ---------------------------------------------------------------------------
  // تبويب 3: التنبيهات والصلاحية
  // ---------------------------------------------------------------------------

  Widget _buildAlertsTab() {
    final nowStr = todayIso();
    final drugById = {for (final d in _drugs) d.id: d};
    final criticalBatches = _batches.where((b) {
      final st = classifyExpiry(b.expiryDate, nowStr);
      return st == ExpiryStatus.expired ||
          st == ExpiryStatus.critical30 ||
          st == ExpiryStatus.soon90;
    }).toList();

    return Padding(
      padding: const EdgeInsets.all(12.0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'تنبيهات الصلاحية (الأقرب انتهاءً أولاً):',
            style: TextStyle(
              fontWeight: FontWeight.bold,
              fontSize: 15,
              fontFamily: 'Cairo',
            ),
          ),
          const SizedBox(height: 10),
          Expanded(
            child: criticalBatches.isEmpty
                ? const Center(
                    child: Text(
                      'لا توجد تشغيلات قريبة أو منتهية الصلاحية — المخزون سليم تماماً.',
                      style: TextStyle(fontFamily: 'Cairo', color: Colors.green),
                    ),
                  )
                : Container(
                    decoration: PharmacyTheme.compactCardDecoration,
                    child: ListView.separated(
                      itemCount: criticalBatches.length,
                      separatorBuilder: (_, __) => const Divider(height: 1),
                      itemBuilder: (context, idx) {
                        final b = criticalBatches[idx];
                        final drug = drugById[b.drugId];
                        final st = classifyExpiry(b.expiryDate, nowStr);
                        final days = daysUntilExpiry(b.expiryDate, nowStr);
                        final badgeColor = st == ExpiryStatus.expired
                            ? PharmacyTheme.statusCritical
                            : PharmacyTheme.statusWarning;
                        final drugTitle = drug?.tradeName ?? 'دواء غير معروف';
                        final stockLabel = drug != null
                            ? formatBrokenStock(drug, b.baseUnitsQty)
                            : '${b.baseUnitsQty} وحدة';

                        return ListTile(
                          leading: CircleAvatar(
                            backgroundColor: badgeColor.withAlpha(40),
                            child: Icon(Icons.timer, color: badgeColor),
                          ),
                          title: Text(
                            '$drugTitle (تشغيلة: ${b.batchNo})',
                            style: const TextStyle(
                              fontWeight: FontWeight.bold,
                              fontFamily: 'Cairo',
                            ),
                          ),
                          subtitle: Text(
                            'الصلاحية: ${b.expiryDate} (متبقي: $days يوماً) • الرصيد: $stockLabel',
                            style: PharmacyTheme.subtextStyle,
                          ),
                          trailing: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 4,
                            ),
                            decoration: BoxDecoration(
                              color: badgeColor,
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: Text(
                              expiryStatusLabelAr(st),
                              style: const TextStyle(
                                fontSize: 11,
                                color: Colors.white,
                                fontFamily: 'Cairo',
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  ),
          ),
        ],
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // تبويب 4: المشتريات والبونص
  // ---------------------------------------------------------------------------

  Widget _buildPurchasesTab() {
    final purchaseMovements =
        _movements.where((m) => m.type == MovementType.purchase).toList();

    return Padding(
      padding: const EdgeInsets.all(12.0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              const Text(
                'سجل فواتير التوريد واستلام البونص:',
                style: TextStyle(
                  fontWeight: FontWeight.bold,
                  fontSize: 15,
                  fontFamily: 'Cairo',
                ),
              ),
              if (widget.permissions.isAdmin || widget.permissions.canManageItems)
                ElevatedButton.icon(
                  icon: const Icon(Icons.add_shopping_cart, size: 18),
                  label: const Text(
                    'تسجيل فاتورة شراء جديدة',
                    style: TextStyle(fontFamily: 'Cairo'),
                  ),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: PharmacyTheme.primary,
                    foregroundColor: Colors.white,
                  ),
                  onPressed: _openAddPurchaseDialog,
                ),
            ],
          ),
          const SizedBox(height: 10),
          Expanded(
            child: purchaseMovements.isEmpty
                ? const Center(
                    child: Text(
                      'لم يتم تسجيل فواتير شراء بعد.',
                      style: TextStyle(fontFamily: 'Cairo', color: Colors.grey),
                    ),
                  )
                : Container(
                    decoration: PharmacyTheme.compactCardDecoration,
                    child: ListView.separated(
                      itemCount: purchaseMovements.length,
                      separatorBuilder: (_, __) => const Divider(height: 1),
                      itemBuilder: (context, idx) {
                        final m = purchaseMovements[idx];
                        return ListTile(
                          title: Text(
                            '${m.drugName} (تشغيلة: ${m.batchNo})',
                            style: const TextStyle(
                              fontWeight: FontWeight.bold,
                              fontFamily: 'Cairo',
                            ),
                          ),
                          subtitle: Text(
                            'التاريخ: ${m.date} ${m.time} • المستند: ${m.docNo} • ${m.note}',
                            style: PharmacyTheme.subtextStyle,
                          ),
                          trailing: Text(
                            '+ ${m.deltaBaseUnits} حبة',
                            style: const TextStyle(
                              fontWeight: FontWeight.bold,
                              color: Colors.green,
                              fontFamily: 'Cairo',
                            ),
                          ),
                        );
                      },
                    ),
                  ),
          ),
        ],
      ),
    );
  }

  Future<void> _openAddPurchaseDialog() async {
    if (_drugs.isEmpty) {
      _showSnack('يرجى إضافة دواء واحد على الأقل قبل تسجيل فاتورة شراء.',
          isError: true);
      return;
    }
    final saved = await showDialog<bool>(
      context: context,
      builder: (_) => _AddPurchaseDialog(
        drugs: _drugs,
        repository: widget.repository,
        permissions: widget.permissions,
      ),
    );
    if (saved == true && mounted) {
      await _loadAllData();
    }
  }

  // ---------------------------------------------------------------------------
  // تبويب 5: البدائل العلمية والوصفات الطبية
  // ---------------------------------------------------------------------------

  Widget _buildClinicalTab() {
    return Padding(
      padding: const EdgeInsets.all(12.0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'دليل البدائل العلمية التلقائي (نفس المادة الفعالة):',
            style: TextStyle(
              fontWeight: FontWeight.bold,
              fontSize: 15,
              fontFamily: 'Cairo',
            ),
          ),
          const SizedBox(height: 10),
          Expanded(
            child: Container(
              decoration: PharmacyTheme.compactCardDecoration,
              child: ListView.separated(
                itemCount: _drugs.length,
                separatorBuilder: (_, __) => const Divider(height: 1),
                itemBuilder: (context, idx) {
                  final drug = _drugs[idx];
                  final subs = findScientificSubstitutes(_drugs, drug.id);

                  return ListTile(
                    title: Text(
                      drug.tradeName,
                      style: const TextStyle(
                        fontWeight: FontWeight.bold,
                        fontFamily: 'Cairo',
                      ),
                    ),
                    subtitle: Text(
                      'المادة الفعالة: ${drug.scientificName} • العلبة: ${drug.sellPriceBox} YER',
                      style: PharmacyTheme.subtextStyle,
                    ),
                    trailing: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: subs.isNotEmpty
                            ? Colors.teal.shade50
                            : Colors.grey.shade100,
                        borderRadius: BorderRadius.circular(4),
                        border: Border.all(
                          color: subs.isNotEmpty
                              ? Colors.teal
                              : Colors.grey.shade300,
                        ),
                      ),
                      child: Text(
                        subs.isNotEmpty
                            ? '${subs.length} بدائل متاحة (${subs.map((s) => s.tradeName).join(', ')})'
                            : 'لا يوجد بدائل مسجلة',
                        style: TextStyle(
                          fontSize: 11,
                          fontFamily: 'Cairo',
                          fontWeight: FontWeight.bold,
                          color: subs.isNotEmpty
                              ? Colors.teal.shade800
                              : Colors.grey.shade600,
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
        ],
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // تبويب 6: الورديات والمطابقة النقدية
  // ---------------------------------------------------------------------------

  Widget _buildOperationsTab() {
    final summary = computeShiftSummary(_invoices, todayIso());

    return Padding(
      padding: const EdgeInsets.all(12.0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              const Text(
                'ملخص وردية اليوم والمطابقة النقدية:',
                style: TextStyle(
                  fontWeight: FontWeight.bold,
                  fontSize: 15,
                  fontFamily: 'Cairo',
                ),
              ),
              ElevatedButton.icon(
                icon: const Icon(Icons.lock, size: 18),
                label: const Text(
                  'إغلاق الوردية والمطابقة',
                  style: TextStyle(fontFamily: 'Cairo'),
                ),
                style: ElevatedButton.styleFrom(
                  backgroundColor: Colors.indigo.shade800,
                  foregroundColor: Colors.white,
                ),
                onPressed: () => _openCloseShiftDialog(summary),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              _buildStatCard(
                'مبيعات نقدية',
                '${formatMoney(summary.cashSales)} YER',
                Colors.green,
              ),
              const SizedBox(width: 8),
              _buildStatCard(
                'مبيعات تحويل',
                '${formatMoney(summary.transferSales)} YER',
                Colors.blue,
              ),
              const SizedBox(width: 8),
              _buildStatCard(
                'مبيعات آجلة',
                '${formatMoney(summary.creditSales)} YER',
                Colors.orange,
              ),
              const SizedBox(width: 8),
              _buildStatCard(
                'حصة التأمين',
                '${formatMoney(summary.insuranceShare)} YER',
                Colors.purple,
              ),
              const SizedBox(width: 8),
              _buildStatCard(
                'النقد المتوقع بالدرج',
                '${formatMoney(summary.expectedCash)} YER',
                PharmacyTheme.primaryDark,
              ),
            ],
          ),
          const SizedBox(height: 16),
          const Text(
            'سجل الورديات السابقة:',
            style: TextStyle(
              fontWeight: FontWeight.bold,
              fontSize: 14,
              fontFamily: 'Cairo',
            ),
          ),
          const SizedBox(height: 8),
          Expanded(
            child: _shifts.isEmpty
                ? const Center(
                    child: Text(
                      'لا توجد ورديات سابقة مغلقة.',
                      style: TextStyle(fontFamily: 'Cairo', color: Colors.grey),
                    ),
                  )
                : Container(
                    decoration: PharmacyTheme.compactCardDecoration,
                    child: ListView.separated(
                      itemCount: _shifts.length,
                      separatorBuilder: (_, __) => const Divider(height: 1),
                      itemBuilder: (context, idx) {
                        final s = _shifts[idx];
                        return ListTile(
                          title: Text(
                            'وردية: ${s.docNo} (${s.pharmacistName})',
                            style: const TextStyle(
                              fontWeight: FontWeight.bold,
                              fontFamily: 'Cairo',
                            ),
                          ),
                          subtitle: Text(
                            'تاريخ الإغلاق: ${s.closedAt} • الفواتير: ${s.invoiceCount}',
                            style: PharmacyTheme.subtextStyle,
                          ),
                          trailing: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            crossAxisAlignment: CrossAxisAlignment.end,
                            children: [
                              Text(
                                'المعدود: ${formatMoney(s.countedCash)} YER',
                                style: const TextStyle(
                                  fontWeight: FontWeight.bold,
                                  fontSize: 13,
                                  fontFamily: 'Cairo',
                                ),
                              ),
                              Text(
                                'الفارق: ${formatMoney(s.variance)} YER',
                                style: TextStyle(
                                  fontSize: 11,
                                  color: s.variance < 0
                                      ? Colors.red
                                      : Colors.green,
                                  fontFamily: 'Cairo',
                                ),
                              ),
                            ],
                          ),
                        );
                      },
                    ),
                  ),
          ),
        ],
      ),
    );
  }

  Widget _buildStatCard(String label, String value, Color color) {
    return Expanded(
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
        decoration: BoxDecoration(
          color: color.withAlpha(20),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: color.withAlpha(80)),
        ),
        child: Column(
          children: [
            Text(label, style: const TextStyle(fontSize: 11, fontFamily: 'Cairo')),
            const SizedBox(height: 4),
            Text(
              value,
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.bold,
                color: color,
                fontFamily: 'Cairo',
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _openCloseShiftDialog(ShiftSummary summary) async {
    final saved = await showDialog<bool>(
      context: context,
      builder: (_) => _CloseShiftDialog(
        summary: summary,
        repository: widget.repository,
        permissions: widget.permissions,
        currentPharmacist: widget.currentPharmacist,
      ),
    );
    if (saved == true && mounted) {
      await _loadAllData();
    }
  }
}

// =============================================================================
// حوارات مستقلة (StatefulWidget) لضمان تحرير جميع TextEditingController بأمان
// =============================================================================

class _AddDrugDialog extends StatefulWidget {
  final PharmacyRepository repository;
  final EffectivePermissions permissions;

  const _AddDrugDialog({
    required this.repository,
    required this.permissions,
  });

  @override
  State<_AddDrugDialog> createState() => _AddDrugDialogState();
}

class _AddDrugDialogState extends State<_AddDrugDialog> {
  late final TextEditingController _codeCtrl;
  final _tradeNameCtrl = TextEditingController();
  final _sciNameCtrl = TextEditingController();
  final _dosageFormCtrl = TextEditingController(text: 'كبسولات');
  final _strengthCtrl = TextEditingController();
  final _stripsCtrl = TextEditingController(text: '2');
  final _unitsCtrl = TextEditingController(text: '10');
  final _buyBoxCtrl = TextEditingController(text: '0');
  final _sellBoxCtrl = TextEditingController(text: '0');
  final _sellStripCtrl = TextEditingController(text: '0');
  final _sellUnitCtrl = TextEditingController(text: '0');
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    final ts = DateTime.now().millisecondsSinceEpoch.toString();
    _codeCtrl = TextEditingController(
      text: 'DRUG-${ts.substring(ts.length > 6 ? ts.length - 6 : 0)}',
    );
  }

  @override
  void dispose() {
    _codeCtrl.dispose();
    _tradeNameCtrl.dispose();
    _sciNameCtrl.dispose();
    _dosageFormCtrl.dispose();
    _strengthCtrl.dispose();
    _stripsCtrl.dispose();
    _unitsCtrl.dispose();
    _buyBoxCtrl.dispose();
    _sellBoxCtrl.dispose();
    _sellStripCtrl.dispose();
    _sellUnitCtrl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_tradeNameCtrl.text.trim().isEmpty || _saving) return;
    setState(() => _saving = true);
    final newDrug = PharmacyDrug(
      id: '',
      code: _codeCtrl.text.trim(),
      tradeName: _tradeNameCtrl.text.trim(),
      scientificName: _sciNameCtrl.text.trim(),
      dosageForm: _dosageFormCtrl.text.trim(),
      strength: _strengthCtrl.text.trim(),
      stripsPerBox: int.tryParse(_stripsCtrl.text.trim()) ?? 1,
      unitsPerStrip: int.tryParse(_unitsCtrl.text.trim()) ?? 1,
      buyPriceBox: double.tryParse(_buyBoxCtrl.text.trim()) ?? 0.0,
      sellPriceBox: double.tryParse(_sellBoxCtrl.text.trim()) ?? 0.0,
      sellPriceStrip: double.tryParse(_sellStripCtrl.text.trim()) ?? 0.0,
      sellPriceUnit: double.tryParse(_sellUnitCtrl.text.trim()) ?? 0.0,
    );
    try {
      await widget.repository.saveDrug(
        newDrug,
        permissions: widget.permissions,
      );
      if (!mounted) return;
      Navigator.pop(context, true);
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('خطأ: $e', style: const TextStyle(fontFamily: 'Cairo')),
          backgroundColor: Colors.red.shade700,
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text(
        'إضافة صنف دوائي جديد',
        style: TextStyle(fontFamily: 'Cairo'),
      ),
      content: SizedBox(
        width: 500,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: _tradeNameCtrl,
                decoration: PharmacyTheme.compactInput(
                  'الاسم التجاري (مثال: بنادول إكسترا)',
                ),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _sciNameCtrl,
                decoration: PharmacyTheme.compactInput(
                  'الاسم العلمي / المادة الفعالة',
                ),
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _codeCtrl,
                      decoration: PharmacyTheme.compactInput('رمز الصنف'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: TextField(
                      controller: _dosageFormCtrl,
                      decoration:
                          PharmacyTheme.compactInput('الشكل الصيدلاني'),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _stripsCtrl,
                      keyboardType: TextInputType.number,
                      decoration: PharmacyTheme.compactInput('أشرطة بالعلبة'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: TextField(
                      controller: _unitsCtrl,
                      keyboardType: TextInputType.number,
                      decoration: PharmacyTheme.compactInput('حبات بالشريط'),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  if (widget.permissions.isAdmin) ...[
                    Expanded(
                      child: TextField(
                        controller: _buyBoxCtrl,
                        keyboardType: TextInputType.number,
                        decoration: PharmacyTheme.compactInput(
                          'تكلفة الشراء (علبة)',
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                  ],
                  Expanded(
                    child: TextField(
                      controller: _sellBoxCtrl,
                      keyboardType: TextInputType.number,
                      decoration: PharmacyTheme.compactInput('سعر بيع العلبة'),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _sellStripCtrl,
                      keyboardType: TextInputType.number,
                      decoration: PharmacyTheme.compactInput(
                        'سعر الشريط (اختياري)',
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: TextField(
                      controller: _sellUnitCtrl,
                      keyboardType: TextInputType.number,
                      decoration: PharmacyTheme.compactInput(
                        'سعر الحبة (اختياري)',
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _saving ? null : () => Navigator.pop(context, false),
          child: const Text('إلغاء', style: TextStyle(fontFamily: 'Cairo')),
        ),
        ElevatedButton(
          style: ElevatedButton.styleFrom(
            backgroundColor: PharmacyTheme.primary,
            foregroundColor: Colors.white,
          ),
          onPressed: _saving ? null : _submit,
          child: const Text('حفظ الدواء', style: TextStyle(fontFamily: 'Cairo')),
        ),
      ],
    );
  }
}

class _AddPurchaseDialog extends StatefulWidget {
  final List<PharmacyDrug> drugs;
  final PharmacyRepository repository;
  final EffectivePermissions permissions;

  const _AddPurchaseDialog({
    required this.drugs,
    required this.repository,
    required this.permissions,
  });

  @override
  State<_AddPurchaseDialog> createState() => _AddPurchaseDialogState();
}

class _AddPurchaseDialogState extends State<_AddPurchaseDialog> {
  late PharmacyDrug _selectedDrug;
  final _supplierCtrl = TextEditingController(text: 'شركة الأدوية المتحدة');
  late final TextEditingController _batchNoCtrl;
  final _expiryCtrl = TextEditingController(text: '2028-01-01');
  final _qtyCtrl = TextEditingController(text: '10');
  final _bonusCtrl = TextEditingController(text: '2');
  late final TextEditingController _buyPriceCtrl;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _selectedDrug = widget.drugs.first;
    final ts = DateTime.now().millisecondsSinceEpoch.toString();
    _batchNoCtrl = TextEditingController(
      text: 'BATCH-${ts.substring(ts.length > 5 ? ts.length - 5 : 0)}',
    );
    _buyPriceCtrl = TextEditingController(
      text: '${_selectedDrug.buyPriceBox > 0 ? _selectedDrug.buyPriceBox : 1000}',
    );
  }

  @override
  void dispose() {
    _supplierCtrl.dispose();
    _batchNoCtrl.dispose();
    _expiryCtrl.dispose();
    _qtyCtrl.dispose();
    _bonusCtrl.dispose();
    _buyPriceCtrl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_saving) return;
    setState(() => _saving = true);
    final qty = double.tryParse(_qtyCtrl.text.trim()) ?? 0.0;
    final bonus = double.tryParse(_bonusCtrl.text.trim()) ?? 0.0;
    final price = double.tryParse(_buyPriceCtrl.text.trim()) ?? 0.0;
    final ts = DateTime.now().millisecondsSinceEpoch.toString();
    final docSuffix = ts.substring(ts.length > 6 ? ts.length - 6 : 0);

    try {
      await widget.repository.savePurchase(
        docNo: 'PUR-$docSuffix',
        supplierName: _supplierCtrl.text.trim(),
        supplierInvoiceNo: 'SUP-INV',
        date: todayIso(),
        paymentMethod: 'cash',
        notes: 'توريد مع بونص',
        permissions: widget.permissions,
        linesData: [
          {
            'drugId': _selectedDrug.id,
            'batchNo': _batchNoCtrl.text.trim(),
            'expiryDate': _expiryCtrl.text.trim(),
            'unit': 'box',
            'qty': qty,
            'bonusQty': bonus,
            'unitBuyPrice': price,
          },
        ],
      );
      if (!mounted) return;
      Navigator.pop(context, true);
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('خطأ: $e', style: const TextStyle(fontFamily: 'Cairo')),
          backgroundColor: Colors.red.shade700,
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text(
        'توريد دواء جديد مع كمية بونص مجانية',
        style: TextStyle(fontFamily: 'Cairo'),
      ),
      content: SizedBox(
        width: 480,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              DropdownButton<PharmacyDrug>(
                value: _selectedDrug,
                isExpanded: true,
                items: widget.drugs
                    .map(
                      (d) => DropdownMenuItem(
                        value: d,
                        child: Text(
                          d.tradeName,
                          style: const TextStyle(fontFamily: 'Cairo'),
                        ),
                      ),
                    )
                    .toList(),
                onChanged: (d) {
                  if (d != null) {
                    setState(() {
                      _selectedDrug = d;
                      _buyPriceCtrl.text =
                          '${d.buyPriceBox > 0 ? d.buyPriceBox : 1000}';
                    });
                  }
                },
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _supplierCtrl,
                decoration: PharmacyTheme.compactInput('اسم المورد'),
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _batchNoCtrl,
                      decoration: PharmacyTheme.compactInput('رقم التشغيلة'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: TextField(
                      controller: _expiryCtrl,
                      decoration: PharmacyTheme.compactInput(
                        'الصلاحية (YYYY-MM-DD)',
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _qtyCtrl,
                      keyboardType: TextInputType.number,
                      decoration: PharmacyTheme.compactInput('الكمية (علب)'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: TextField(
                      controller: _bonusCtrl,
                      keyboardType: TextInputType.number,
                      decoration: PharmacyTheme.compactInput(
                        'بونص مجاني (علب)',
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _buyPriceCtrl,
                keyboardType: TextInputType.number,
                decoration: PharmacyTheme.compactInput(
                  'سعر شراء العلبة الأساسي',
                ),
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _saving ? null : () => Navigator.pop(context, false),
          child: const Text('إلغاء', style: TextStyle(fontFamily: 'Cairo')),
        ),
        ElevatedButton(
          style: ElevatedButton.styleFrom(
            backgroundColor: PharmacyTheme.primary,
            foregroundColor: Colors.white,
          ),
          onPressed: _saving ? null : _submit,
          child: const Text(
            'حفظ التوريد وتحديث متوسط التكلفة',
            style: TextStyle(fontFamily: 'Cairo'),
          ),
        ),
      ],
    );
  }
}

class _CloseShiftDialog extends StatefulWidget {
  final ShiftSummary summary;
  final PharmacyRepository repository;
  final EffectivePermissions permissions;
  final String currentPharmacist;

  const _CloseShiftDialog({
    required this.summary,
    required this.repository,
    required this.permissions,
    required this.currentPharmacist,
  });

  @override
  State<_CloseShiftDialog> createState() => _CloseShiftDialogState();
}

class _CloseShiftDialogState extends State<_CloseShiftDialog> {
  late final TextEditingController _countedCtrl;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _countedCtrl = TextEditingController(
      text: '${widget.summary.expectedCash.toInt()}',
    );
  }

  @override
  void dispose() {
    _countedCtrl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_saving) return;
    setState(() => _saving = true);
    final counted = double.tryParse(_countedCtrl.text.trim()) ?? 0.0;
    final variance = counted - widget.summary.expectedCash;
    final ts = DateTime.now().millisecondsSinceEpoch.toString();
    final docSuffix = ts.substring(ts.length > 6 ? ts.length - 6 : 0);

    final shift = ShiftCloseRecord(
      id: '',
      docNo: 'SHIFT-$docSuffix',
      date: todayIso(),
      closedAt: DateTime.now().toIso8601String(),
      pharmacistName: widget.currentPharmacist,
      invoiceCount: widget.summary.invoiceCount,
      cashSales: widget.summary.cashSales,
      transferSales: widget.summary.transferSales,
      creditSales: widget.summary.creditSales,
      insuranceShare: widget.summary.insuranceShare,
      returnsTotal: widget.summary.returnsTotal,
      expectedCash: widget.summary.expectedCash,
      countedCash: counted,
      variance: variance,
      notes: 'إغلاق نظامي للوردية',
    );

    try {
      await widget.repository.saveShiftClose(
        shift,
        permissions: widget.permissions,
      );
      if (!mounted) return;
      Navigator.pop(context, true);
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('خطأ: $e', style: const TextStyle(fontFamily: 'Cairo')),
          backgroundColor: Colors.red.shade700,
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text(
        'إغلاق وردية الصيدلية',
        style: TextStyle(fontFamily: 'Cairo'),
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'النقد المتوقع في الدرج: ${formatMoney(widget.summary.expectedCash)} YER',
            style: const TextStyle(
              fontWeight: FontWeight.bold,
              fontFamily: 'Cairo',
            ),
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _countedCtrl,
            keyboardType: TextInputType.number,
            decoration: PharmacyTheme.compactInput(
              'أدخل النقد الفعلي المعدود بالصندوق',
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: _saving ? null : () => Navigator.pop(context, false),
          child: const Text('إلغاء', style: TextStyle(fontFamily: 'Cairo')),
        ),
        ElevatedButton(
          style: ElevatedButton.styleFrom(
            backgroundColor: PharmacyTheme.primary,
            foregroundColor: Colors.white,
          ),
          onPressed: _saving ? null : _submit,
          child: const Text(
            'تأكيد وإغلاق الوردية',
            style: TextStyle(fontFamily: 'Cairo'),
          ),
        ),
      ],
    );
  }
}
