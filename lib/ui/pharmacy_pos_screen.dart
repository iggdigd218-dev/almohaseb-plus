import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:printing/printing.dart';
import 'package:share_plus/share_plus.dart';

import '../core/l10n.dart';
import '../core/pdf_fonts.dart';
import '../core/pharmacy_rules.dart';
import '../core/rbac.dart';
import '../data/pharmacy_repository.dart';
import 'barcode_scanner.dart';
import 'pharmacy_theme.dart';

T? _findFirst<T>(Iterable<T> items, bool Function(T) test) {
  for (final item in items) {
    if (test(item)) return item;
  }
  return null;
}

String _nextInvoiceNo(String prefix, Iterable<String> existing) {
  var maxNum = 0;
  final re = RegExp(r'(\d+)$');
  for (final no in existing) {
    final m = re.firstMatch(no.trim());
    if (m != null) {
      final n = int.tryParse(m.group(1) ?? '') ?? 0;
      if (n > maxNum) maxNum = n;
    }
  }
  final next = maxNum + 1;
  return '$prefix-${next.toString().padLeft(5, '0')}';
}

String _nowStamp() {
  final now = DateTime.now();
  final h = now.hour.toString().padLeft(2, '0');
  final m = now.minute.toString().padLeft(2, '0');
  final s = now.second.toString().padLeft(2, '0');
  return '${todayIso(now)} $h:$m:$s';
}

/// شاشة نقطة بيع الصيدليات (Onyx Pro ERP).
/// لا تُعرض الأصناف في شبكة أبداً — الإدراج عبر البحث أو مسح الباركود فقط.
class PharmacyPosScreen extends StatefulWidget {
  final PharmacyRepository repository;
  final EffectivePermissions permissions;
  final String currentPharmacist;
  final String facilityName;
  final String? deviceId;
  final bool isLocalStandalone;
  final bool lockPrices;
  final bool? canManageWarehouses;
  final List<PharmacyDrug>? drugsOverride;
  final List<PharmacyBatch>? batchesOverride;
  final List<PharmacyInvoice>? invoicesOverride;
  final List<({int id, String name, bool isDefault})>? realWarehouses;
  final List<({int id, String name, String currency, bool isMain})>? realCashboxes;
  final List<({int id, String name, String kind, String phone, String currency})>? realCustomers;
  final Future<void> Function()? onDataChanged;
  final VoidCallback? onOpenInventoryTab;

  const PharmacyPosScreen({
    super.key,
    required this.repository,
    required this.permissions,
    required this.currentPharmacist,
    this.facilityName = 'المركز الرئيسي - الإدارة العامة',
    this.deviceId,
    this.isLocalStandalone = false,
    this.lockPrices = false,
    this.canManageWarehouses,
    this.drugsOverride,
    this.batchesOverride,
    this.invoicesOverride,
    this.realWarehouses,
    this.realCashboxes,
    this.realCustomers,
    this.onDataChanged,
    this.onOpenInventoryTab,
  });

  @override
  State<PharmacyPosScreen> createState() => _PharmacyPosScreenState();
}

class _PharmacyPosScreenState extends State<PharmacyPosScreen> {
  // التبويب النشط في رأس الفاتورة: 0=الرئيسية، 1=التأمين والوصفة، 2=إضافية/مرجع
  int _headerTab = 0;

  // بيانات محلية عند التشغيل المستقل
  List<PharmacyDrug> _localDrugs = [];
  List<PharmacyBatch> _localBatches = [];
  List<PharmacyInvoice> _localInvoices = [];
  List<({int id, String name, bool isDefault})> _localWarehouses = [];
  List<({int id, String name, String currency, bool isMain})> _localCashboxes = [];
  List<({int id, String name, String kind, String phone, String currency})> _localCustomers = [];

  bool _loading = false;
  bool _isPosting = false;
  int? _viewingIndex; // null = فاتورة جديدة
  String? _activeLineId;
  List<String> _validationErrors = [];

  late PharmacyInvoice _draft;

  // البحث والباركود
  final TextEditingController _searchCtrl = TextEditingController();
  final FocusNode _searchFocus = FocusNode();
  bool _searchOpen = false;
  List<DrugSearchHit> _searchHits = [];

  // حقول الرأس والتذييل
  final TextEditingController _branchCtrl = TextEditingController();
  final TextEditingController _cashboxCodeCtrl = TextEditingController();
  final TextEditingController _cashboxNameCtrl = TextEditingController();
  final TextEditingController _customerCtrl = TextEditingController();
  final TextEditingController _customerPhoneCtrl = TextEditingController();
  final TextEditingController _doctorCtrl = TextEditingController();
  final TextEditingController _rxNoCtrl = TextEditingController();
  final TextEditingController _insuranceCoCtrl = TextEditingController();
  final TextEditingController _insurancePctCtrl = TextEditingController();
  final TextEditingController _refNoCtrl = TextEditingController();
  final TextEditingController _linkedInvCtrl = TextEditingController();
  final TextEditingController _statementCtrl = TextEditingController();
  final TextEditingController _pharmacistCtrl = TextEditingController();
  final TextEditingController _exchangeRateCtrl = TextEditingController();
  final TextEditingController _discountPctCtrl = TextEditingController();
  final TextEditingController _discountAmtCtrl = TextEditingController();
  final TextEditingController _extraFeesCtrl = TextEditingController();
  final TextEditingController _splitCashCtrl = TextEditingController();
  final TextEditingController _splitTransferCtrl = TextEditingController();
  final TextEditingController _splitCreditCtrl = TextEditingController();

  final ScrollController _tableHScroll = ScrollController();

  bool _syncingDiscount = false;

  List<PharmacyDrug> get _drugs => widget.drugsOverride ?? _localDrugs;
  List<PharmacyBatch> get _batches => widget.batchesOverride ?? _localBatches;
  List<PharmacyInvoice> get _invoices => widget.invoicesOverride ?? _localInvoices;
  List<({int id, String name, bool isDefault})> get _warehouses =>
      widget.realWarehouses ?? _localWarehouses;
  List<({int id, String name, String currency, bool isMain})> get _cashboxes =>
      widget.realCashboxes ?? _localCashboxes;
  List<({int id, String name, String kind, String phone, String currency})> get _customers =>
      widget.realCustomers ?? _localCustomers;
  String get _defaultWarehouseName =>
      _warehouses.isNotEmpty ? _warehouses.first.name : 'المخزن الرئيسي';
  String get _defaultCashboxCode =>
      _cashboxes.isNotEmpty ? '${_cashboxes.first.id}' : '1';
  String get _defaultCashboxName =>
      _cashboxes.isNotEmpty ? _cashboxes.first.name : 'الصندوق الرئيسي';
  List<PharmacyInvoice> get _postedInvoices =>
      _invoices.where((i) => i.status == 'posted').toList();
  List<PharmacyInvoice> get _heldInvoices =>
      _invoices.where((i) => i.status == 'held').toList();

  String get _effectiveDeviceId {
    final d = (widget.deviceId ?? widget.repository.deviceId).trim();
    return d.isEmpty ? 'PH-POS-01' : d;
  }

  bool get _isViewingSaved => _viewingIndex != null;

  @override
  void initState() {
    super.initState();
    _draft = _makeEmptyInvoice(const []);
    _applyDraftToControllers(_draft);
    if (widget.drugsOverride == null) {
      _loadStandaloneData();
    }
  }

  @override
  void didUpdateWidget(covariant PharmacyPosScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!_isViewingSaved && oldWidget.facilityName != widget.facilityName) {
      _draft = _draft.copyWith(branchName: '1 - ${widget.facilityName}');
      _branchCtrl.text = _draft.branchName;
    }
    if (!_isViewingSaved && _draft.lines.isEmpty) {
      final whNames = _warehouses.map((w) => w.name).toSet();
      if (_warehouses.isNotEmpty && !whNames.contains(_draft.warehouseName)) {
        _draft = _draft.copyWith(
          warehouseName: _warehouses.first.name,
          warehouseId: _warehouses.first.id,
        );
      }
      if (_cashboxes.isNotEmpty) {
        final cbIds = _cashboxes.map((c) => c.id).toSet();
        final cbNames = _cashboxes.map((c) => c.name).toSet();
        final currentValid = (_draft.cashboxId != null && cbIds.contains(_draft.cashboxId)) ||
            cbNames.contains(_draft.cashboxName);
        if (!currentValid) {
          final firstCb = _cashboxes.first;
          _draft = _draft.copyWith(
            cashboxId: firstCb.id,
            cashboxCode: '${firstCb.id}',
            cashboxName: firstCb.name,
          );
          _cashboxCodeCtrl.text = _draft.cashboxCode;
          _cashboxNameCtrl.text = _draft.cashboxName;
        }
      }
    }
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    _searchFocus.dispose();
    _branchCtrl.dispose();
    _cashboxCodeCtrl.dispose();
    _cashboxNameCtrl.dispose();
    _customerCtrl.dispose();
    _customerPhoneCtrl.dispose();
    _doctorCtrl.dispose();
    _rxNoCtrl.dispose();
    _insuranceCoCtrl.dispose();
    _insurancePctCtrl.dispose();
    _refNoCtrl.dispose();
    _linkedInvCtrl.dispose();
    _statementCtrl.dispose();
    _pharmacistCtrl.dispose();
    _exchangeRateCtrl.dispose();
    _discountPctCtrl.dispose();
    _discountAmtCtrl.dispose();
    _extraFeesCtrl.dispose();
    _splitCashCtrl.dispose();
    _splitTransferCtrl.dispose();
    _splitCreditCtrl.dispose();
    _tableHScroll.dispose();
    super.dispose();
  }

  Future<void> _loadStandaloneData() async {
    setState(() => _loading = true);
    try {
      await widget.repository.purgeUnusedDemoData();
      final drugs = await widget.repository.getDrugs(permissions: widget.permissions);
      final batches = await widget.repository.getBatches(permissions: widget.permissions);
      final invoices = await widget.repository.getInvoices(permissions: widget.permissions);
      final whs = await widget.repository.getRealWarehouses();
      final cbs = await widget.repository.getRealCashboxes();
      final custs = await widget.repository.getRealAccounts(kind: 'customer');
      if (!mounted) return;
      setState(() {
        _localDrugs = drugs;
        _localBatches = batches;
        _localInvoices = invoices;
        _localWarehouses = whs;
        _localCashboxes = cbs;
        _localCustomers = custs;
        if (!_isViewingSaved && _draft.lines.isEmpty) {
          _draft = _makeEmptyInvoice(invoices);
          _applyDraftToControllers(_draft);
        }
      });
    } catch (e) {
      _showToast('تعذّر تحميل بيانات نقطة البيع: $e', isError: true);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  PharmacyInvoice _makeEmptyInvoice(List<PharmacyInvoice> existing) {
    final stamp = _nowStamp();
    final defaultWh = _warehouses.isNotEmpty ? _warehouses.first : null;
    final defaultCb = _cashboxes.isNotEmpty ? _cashboxes.first : null;
    return PharmacyInvoice(
      id: 'PH-INV-${DateTime.now().microsecondsSinceEpoch}',
      invoiceNo: _nextInvoiceNo('PH', existing.map((e) => e.invoiceNo)),
      date: todayIso(),
      branchName: '1 - ${widget.facilityName}',
      warehouseName: defaultWh?.name ?? _defaultWarehouseName,
      warehouseId: defaultWh?.id,
      cashboxCode: defaultCb != null ? '${defaultCb.id}' : _defaultCashboxCode,
      cashboxName: defaultCb?.name ?? _defaultCashboxName,
      cashboxId: defaultCb?.id,
      paymentMethod: 'نقد',
      invoiceType: InvoiceType.cash,
      currency: 'YER',
      exchangeRate: 1.0,
      customerName: 'عميل نقدي',
      insurancePercent: 0.0,
      statement: 'مبيعات نقدية',
      pharmacistName: widget.currentPharmacist.trim().isEmpty
          ? 'الصيدلي المناوب'
          : widget.currentPharmacist.trim(),
      enteredDevice: _effectiveDeviceId,
      enteredAt: stamp,
      updatedAt: stamp,
      status: 'posted',
      lines: const [],
    );
  }

  InvoiceTotals _currentTotals() {
    return calculateInvoiceTotals(
      _draft.lines,
      _draft.discountPercent,
      _draft.extraFees,
      _draft.invoiceType,
      _draft.insurancePercent,
    );
  }

  void _applyDraftToControllers(PharmacyInvoice inv) {
    _branchCtrl.text = inv.branchName;
    _cashboxCodeCtrl.text = inv.cashboxCode;
    _cashboxNameCtrl.text = inv.cashboxName;
    _customerCtrl.text = inv.customerName;
    _customerPhoneCtrl.text = inv.customerPhone;
    _doctorCtrl.text = inv.doctorName;
    _rxNoCtrl.text = inv.prescriptionNo;
    _insuranceCoCtrl.text = inv.insuranceCompany;
    _insurancePctCtrl.text = inv.insurancePercent.toStringAsFixed(0);
    _refNoCtrl.text = inv.referenceNo;
    _linkedInvCtrl.text = inv.linkedInvoiceNo;
    _statementCtrl.text = inv.statement;
    _pharmacistCtrl.text = inv.pharmacistName;
    _exchangeRateCtrl.text = inv.exchangeRate.toString();
    _discountPctCtrl.text = inv.discountPercent == 0 ? '0' : inv.discountPercent.toString();
    final t = calculateInvoiceTotals(
      inv.lines,
      inv.discountPercent,
      inv.extraFees,
      inv.invoiceType,
      inv.insurancePercent,
    );
    _discountAmtCtrl.text = t.discountAmount == 0 ? '0' : t.discountAmount.toStringAsFixed(2);
    _extraFeesCtrl.text = inv.extraFees == 0 ? '0' : inv.extraFees.toString();
    _splitCashCtrl.text = (inv.paymentSplit?.cash ?? 0).toString();
    _splitTransferCtrl.text = (inv.paymentSplit?.transfer ?? 0).toString();
    _splitCreditCtrl.text = (inv.paymentSplit?.credit ?? 0).toString();
  }

  void _syncDiscountAmountFromPercent() {
    if (_syncingDiscount) return;
    _syncingDiscount = true;
    final t = _currentTotals();
    _discountAmtCtrl.text = t.discountAmount == 0 ? '0' : t.discountAmount.toStringAsFixed(2);
    _syncingDiscount = false;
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

  void _focusSearch() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _searchFocus.requestFocus();
    });
  }

  void _handleNewInvoice() {
    setState(() {
      _viewingIndex = null;
      _validationErrors = [];
      _activeLineId = null;
      _headerTab = 0;
      _draft = _makeEmptyInvoice(_invoices);
      _applyDraftToControllers(_draft);
      _searchCtrl.clear();
      _searchOpen = false;
      _searchHits = [];
    });
    _focusSearch();
  }

  void _loadSavedInvoiceAt(int idx) {
    final posted = _postedInvoices;
    if (posted.isEmpty) return;
    final clamped = idx.clamp(0, posted.length - 1);
    setState(() {
      _viewingIndex = clamped;
      _draft = posted[clamped];
      _applyDraftToControllers(_draft);
      _validationErrors = [];
      _searchOpen = false;
    });
  }

  void _onSearchChanged(String raw) {
    final q = raw.trim();
    if (q.isEmpty) {
      setState(() {
        _searchHits = [];
        _searchOpen = false;
      });
      return;
    }
    final hits = searchPharmacyDrugs(_drugs, _batches, q);
    setState(() {
      _searchHits = hits;
      _searchOpen = true;
    });
  }

  void _onSearchSubmitted(String raw) {
    final q = raw.trim();
    if (q.isEmpty) return;
    final hits = searchPharmacyDrugs(_drugs, _batches, q);
    if (hits.isEmpty) {
      _showToast('لا يوجد دواء مطابق للباركود أو عبارة البحث.', isError: true);
      return;
    }
    final exact = _findFirst(hits, (h) => h.exactBarcode);
    final picked = exact ?? hits.first;
    _addDrugToInvoice(picked.drug, picked.matchedUnit, explicitBatchId: picked.fefoBatch?.id);
  }

  Future<void> _handleScanBarcode() async {
    _searchFocus.unfocus();
    FocusManager.instance.primaryFocus?.unfocus();
    try {
      final scanned = await scanBarcode(context);
      if (!mounted || scanned == null) return;
      final code = scanned.trim();
      if (code.isEmpty) return;
      setState(() => _searchCtrl.text = code);
      _onSearchChanged(code);
      if (_searchHits.isEmpty) {
        _showToast('لم يُعثر على صنف مطابق للباركود: $code', isError: true);
        return;
      }
      _onSearchSubmitted(code);
    } catch (e) {
      _showToast('تعذّر فتح ماسح الباركود: $e', isError: true);
    }
  }

  Future<void> _openCustomerPickerDialog() async {
    var list = List.of(_customers);
    if (list.isEmpty) {
      try {
        list = await widget.repository.getRealAccounts(kind: 'customer');
      } catch (e) {
        debugPrint('فشل تحميل حسابات العملاء: $e');
      }
    }
    if (!mounted) return;
    final nameCtrl = TextEditingController();
    final phoneCtrl = TextEditingController();
    final debtCtrl = TextEditingController();
    try {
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
            ctx.tr('اختيار أو إضافة عميل'),
            style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: PharmacyTheme.primaryDark),
          ),
          content: SizedBox(
            width: 340,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (list.isNotEmpty) ...[
                    Text(ctx.tr('العملاء المسجلون:'), style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: PharmacyTheme.textLabel)),
                    const SizedBox(height: 4),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxHeight: 150),
                      child: ListView.separated(
                        shrinkWrap: true,
                        itemCount: list.length,
                        separatorBuilder: (_, __) => const Divider(height: 1),
                        itemBuilder: (_, i) {
                          final c = list[i];
                          return ListTile(
                            dense: true,
                            contentPadding: const EdgeInsets.symmetric(horizontal: 6),
                            title: Text(c.name, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
                            subtitle: c.phone.isNotEmpty ? Text(c.phone, style: const TextStyle(fontSize: 10.5)) : null,
                            onTap: () {
                              setState(() {
                                _draft = _draft.copyWith(
                                  customerAccountId: c.id,
                                  customerName: c.name,
                                  customerPhone: c.phone,
                                );
                                _customerCtrl.text = c.name;
                                _customerPhoneCtrl.text = c.phone;
                              });
                              Navigator.of(ctx).pop();
                            },
                          );
                        },
                      ),
                    ),
                    const Divider(height: 16),
                  ],
                  Text(ctx.tr('إضافة عميل جديد:'), style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: PharmacyTheme.textLabel)),
                  const SizedBox(height: 6),
                  TextField(
                    controller: nameCtrl,
                    style: const TextStyle(fontSize: 12, color: PharmacyTheme.textDark),
                    cursorColor: PharmacyTheme.primary,
                    decoration: InputDecoration(isDense: true, labelText: ctx.tr('اسم العميل *'), border: const OutlineInputBorder()),
                  ),
                  const SizedBox(height: 6),
                  TextField(
                    controller: phoneCtrl,
                    keyboardType: TextInputType.phone,
                    style: const TextStyle(fontSize: 12, color: PharmacyTheme.textDark),
                    cursorColor: PharmacyTheme.primary,
                    decoration: InputDecoration(isDense: true, labelText: ctx.tr('رقم الهاتف'), border: const OutlineInputBorder()),
                  ),
                  const SizedBox(height: 6),
                  TextField(
                    controller: debtCtrl,
                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                    style: const TextStyle(fontSize: 12, color: PharmacyTheme.textDark),
                    cursorColor: PharmacyTheme.primary,
                    decoration: InputDecoration(isDense: true, labelText: ctx.tr('رصيد/دين سابق (اختياري)'), border: const OutlineInputBorder()),
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.of(ctx).pop(), child: Text(ctx.tr('إغلاق'))),
            ElevatedButton(
              style: ElevatedButton.styleFrom(backgroundColor: PharmacyTheme.saveGreen, foregroundColor: Colors.white),
              onPressed: () async {
                final cname = nameCtrl.text.trim();
                if (cname.isEmpty) {
                  _showToast('أدخل اسم العميل أولاً.', isError: true);
                  return;
                }
                final phone = phoneCtrl.text.trim();
                final opening = double.tryParse(debtCtrl.text.trim()) ?? 0;
                try {
                  final newCustId = await widget.repository.createQuickAccount(
                    name: cname,
                    kind: 'customer',
                    phone: phone,
                    openingBalance: opening,
                    currency: _draft.currency,
                  );
                  if (!mounted) return;
                  setState(() {
                    _draft = _draft.copyWith(
                      customerAccountId: newCustId,
                      customerName: cname,
                      customerPhone: phone,
                    );
                    _customerCtrl.text = cname;
                    _customerPhoneCtrl.text = phone;
                  });
                  await widget.onDataChanged?.call();
                  if (ctx.mounted) Navigator.of(ctx).pop();
                  _showToast('تم إضافة العميل «$cname» بنجاح.', isSuccess: true);
                } catch (e) {
                  _showToast('تعذّر إضافة العميل: $e', isError: true);
                }
              },
              child: Text(ctx.tr('حفظ واختيار')),
            ),
          ],
        ),
        ),
      ),
    );
    } finally {
      nameCtrl.dispose();
      phoneCtrl.dispose();
      debtCtrl.dispose();
    }
  }

  void _addDrugToInvoice(
    PharmacyDrug drug,
    DrugUnitKind unit, {
    String? explicitBatchId,
  }) {
    if (_isViewingSaved) {
      _showToast('أنت تستعرض فاتورة محفوظة. اضغط «جديد» لإنشاء فاتورة بيع.');
      return;
    }

    final isReturn = _draft.invoiceType == InvoiceType.return_;
    PharmacyBatch? chosenBatch;
    if (explicitBatchId != null) {
      chosenBatch = _findFirst(_batches, (b) => b.id == explicitBatchId);
    } else if (isReturn) {
      final sorted = sortBatchesFEFO(_batches.where((b) => b.drugId == drug.id).toList());
      chosenBatch = sorted.isNotEmpty ? sorted.last : null;
    } else {
      chosenBatch = pickFefoBatchForSale(_batches, drug.id);
    }

    if (chosenBatch == null) {
      final subs = findScientificSubstitutes(_drugs, drug.id);
      _showToast(
        subs.isNotEmpty
            ? 'لا توجد تشغيلة صالحة من ${drug.tradeName}. يوجد ${subs.length} بديل علمي.'
            : 'لا توجد تشغيلة صالحة للبيع من ${drug.tradeName} (نفد أو منتهي الصلاحية).',
        isError: true,
      );
      if (subs.isNotEmpty) {
        _openSubstitutesDialog(drug);
      }
      return;
    }

    setState(() {
      _validationErrors = [];
      final lines = List<PharmacyInvoiceLine>.from(_draft.lines);
      final existingIdx = lines.indexWhere(
        (l) => l.drugId == drug.id && l.batchId == chosenBatch!.id && l.unit == unit,
      );
      if (existingIdx >= 0) {
        final old = lines[existingIdx];
        lines[existingIdx] = PharmacyInvoiceLine(
          lineId: old.lineId,
          drugId: old.drugId,
          batchId: old.batchId,
          batchNo: old.batchNo,
          expiryDate: old.expiryDate,
          unit: old.unit,
          qty: old.qty + 1,
          bonusQty: old.bonusQty,
          unitPrice: old.unitPrice,
          note: old.note,
        );
        _activeLineId = old.lineId;
      } else {
        final newId = 'LN-${DateTime.now().microsecondsSinceEpoch}';
        lines.add(PharmacyInvoiceLine(
          lineId: newId,
          drugId: drug.id,
          batchId: chosenBatch!.id,
          batchNo: chosenBatch.batchNo,
          expiryDate: chosenBatch.expiryDate,
          unit: unit,
          qty: 1,
          bonusQty: 0,
          unitPrice: priceForUnit(drug, unit, batch: chosenBatch),
          note: drug.dosageHint,
        ));
        _activeLineId = newId;
      }
      _draft = _draft.copyWith(lines: lines);
      _syncDiscountAmountFromPercent();
      _searchCtrl.clear();
      _searchHits = [];
      _searchOpen = false;
      if (drug.controlLevel == DrugControlLevel.controlled) {
        _headerTab = 1;
      }
    });

    if (drug.controlLevel == DrugControlLevel.controlled) {
      _showToast('تنبيه: ${drug.tradeName} دواء مراقب — يرجى إدخال اسم الطبيب ورقم الوصفة.');
    } else if (drug.controlLevel == DrugControlLevel.rx && _draft.prescriptionNo.trim().isEmpty) {
      _showToast('تمت إضافة ${drug.tradeName} (يتطلب رقم وصفة طبية قبل الحفظ).');
    } else {
      _showToast(
        'أُضيف ${drug.tradeName} (${drugUnitLabelAr(drug, unit)}) — تشغيلة ${chosenBatch.batchNo}',
        isSuccess: true,
      );
    }
    _focusSearch();
  }

  void _updateLine(
    String lineId, {
    String? batchId,
    DrugUnitKind? unit,
    double? qty,
    double? bonusQty,
    double? unitPrice,
    String? note,
  }) {
    if (_isViewingSaved) return;
    setState(() {
      _validationErrors = [];
      final lines = _draft.lines.map((l) {
        if (l.lineId != lineId) return l;
        final drug = _findFirst(_drugs, (d) => d.id == l.drugId);
        final nextUnit = unit ?? l.unit;
        final nextBatch = batchId != null ? _findFirst(_batches, (b) => b.id == batchId) : null;
        final effectiveBatch = nextBatch ?? _findFirst(_batches, (b) => b.id == l.batchId);
        final shouldReprice =
            unitPrice == null && drug != null && ((unit != null && unit != l.unit) || (batchId != null && batchId != l.batchId));
        final nextPrice = unitPrice ??
            (shouldReprice
                ? priceForUnit(drug, nextUnit, batch: effectiveBatch)
                : l.unitPrice);
        return PharmacyInvoiceLine(
          lineId: l.lineId,
          drugId: l.drugId,
          batchId: nextBatch?.id ?? l.batchId,
          batchNo: nextBatch?.batchNo ?? l.batchNo,
          expiryDate: nextBatch?.expiryDate ?? l.expiryDate,
          unit: nextUnit,
          qty: qty ?? l.qty,
          bonusQty: bonusQty ?? l.bonusQty,
          unitPrice: nextPrice,
          note: note ?? l.note,
        );
      }).toList();
      _draft = _draft.copyWith(lines: lines);
      _syncDiscountAmountFromPercent();
    });
  }

  void _removeLine(String lineId) {
    if (_isViewingSaved) return;
    setState(() {
      _draft = _draft.copyWith(
        lines: _draft.lines.where((l) => l.lineId != lineId).toList(),
      );
      _syncDiscountAmountFromPercent();
    });
  }

  Future<void> _handleHoldInvoice() async {
    if (_isViewingSaved) {
      _showToast('الفاتورة محفوظة مسبقاً.');
      return;
    }
    if (_draft.lines.isEmpty) {
      _showToast('لا توجد أصناف لتعليقها.', isError: true);
      return;
    }
    final held = _draft.copyWith(status: 'held', updatedAt: _nowStamp());
    try {
      await widget.repository.saveHeldInvoice(
        held,
        permissions: widget.permissions,
        enteredDevice: _effectiveDeviceId,
      );
      if (widget.onDataChanged != null) {
        await widget.onDataChanged!();
      } else {
        await _loadStandaloneData();
      }
      if (!mounted) return;
      setState(() {
        _draft = _makeEmptyInvoice(_invoices);
        _applyDraftToControllers(_draft);
        _validationErrors = [];
        _headerTab = 0;
      });
      _showToast(
        widget.isLocalStandalone
            ? 'تم تعليق الفاتورة ${held.invoiceNo} وحفظها بنجاح.'
            : 'تم تعليق الفاتورة ${held.invoiceNo} وحفظها ومزامنتها بنجاح.',
        isSuccess: true,
      );
      _focusSearch();
    } catch (e) {
      if (!mounted) return;
      _showToast(e.toString().replaceFirst('Bad state: ', ''), isError: true);
    }
  }

  Future<void> _handlePostInvoice() async {
    if (_isViewingSaved || _isPosting) {
      if (_isViewingSaved) _showToast('الفاتورة محفوظة مسبقاً.');
      return;
    }
    final check = validatePharmacyInvoice(
      invoiceType: _draft.invoiceType,
      paymentMethod: _draft.paymentMethod,
      customerName: _draft.customerName,
      doctorName: _draft.doctorName,
      prescriptionNo: _draft.prescriptionNo,
      insuranceCompany: _draft.insuranceCompany,
      insurancePercent: _draft.insurancePercent,
      discountPercent: _draft.discountPercent,
      extraFees: _draft.extraFees,
      exchangeRate: _draft.exchangeRate,
      paymentSplit: _draft.paymentSplit,
      linkedInvoiceNo: _draft.linkedInvoiceNo,
      invoiceId: _draft.id,
      lines: _draft.lines,
      drugs: _drugs,
      batches: _batches,
      refDateIso: _draft.date,
      allInvoices: _invoices,
    );
    if (!check.ok) {
      setState(() => _validationErrors = check.errors);
      _showToast(check.errors.first, isError: true);
      return;
    }

    setState(() => _isPosting = true);
    try {
      final saved = _draft.copyWith(status: 'posted', updatedAt: _nowStamp());
      await widget.repository.postInvoice(
        saved,
        permissions: widget.permissions,
        enteredDevice: _effectiveDeviceId,
      );
      if (widget.onDataChanged != null) {
        await widget.onDataChanged!();
      } else {
        await _loadStandaloneData();
      }
      if (!mounted) return;
      setState(() {
        _viewingIndex = null;
        _validationErrors = [];
        _headerTab = 0;
        _activeLineId = null;
        _draft = _makeEmptyInvoice(_invoices);
        _applyDraftToControllers(_draft);
      });
      _showToast(
        'تم حفظ وترحيل فاتورة الصيدلية ${saved.invoiceNo} وخصم التشغيلات بنجاح.',
        isSuccess: true,
      );
      _focusSearch();
    } catch (e) {
      _showToast('تعذّر حفظ الفاتورة: $e', isError: true);
    } finally {
      if (mounted) setState(() => _isPosting = false);
    }
  }

  void _handleInvoiceTypeChange(InvoiceType nextType) {
    final pm = switch (nextType) {
      InvoiceType.cash => 'نقد',
      InvoiceType.credit => 'آجل',
      InvoiceType.insurance => 'تأمين طبي',
      InvoiceType.return_ => 'مرتجع نقدي',
    };
    setState(() {
      final nextInsPct = nextType == InvoiceType.insurance
          ? (_draft.insurancePercent > 0 ? _draft.insurancePercent : 80.0)
          : 0.0;
      _draft = _draft.copyWith(
        invoiceType: nextType,
        statement: invoiceTypeLabelAr(nextType),
        paymentMethod: pm,
        insurancePercent: nextInsPct,
        clearPaymentSplit: true,
      );
      _statementCtrl.text = _draft.statement;
      _insurancePctCtrl.text = nextInsPct.toStringAsFixed(0);
      if (nextType == InvoiceType.insurance) _headerTab = 1;
      _syncDiscountAmountFromPercent();
    });
  }

  void _handlePaymentMethodChange(String pm) {
    final t = _currentTotals();
    setState(() {
      final split = pm == 'مختلط'
          ? (_draft.paymentSplit ?? PaymentSplit(cash: t.patientPayable))
          : null;
      _draft = _draft.copyWith(
        paymentMethod: pm,
        paymentSplit: split,
        clearPaymentSplit: split == null,
      );
      if (split != null) {
        _splitCashCtrl.text = split.cash.toString();
        _splitTransferCtrl.text = split.transfer.toString();
        _splitCreditCtrl.text = split.credit.toString();
      }
    });
  }

  void _cycleActiveUnit() {
    if (_isViewingSaved || _draft.lines.isEmpty) return;
    final line = _findFirst(_draft.lines, (l) => l.lineId == _activeLineId) ?? _draft.lines.last;
    final drug = _findFirst(_drugs, (d) => d.id == line.drugId);
    if (drug == null) return;
    final allowed = <DrugUnitKind>[DrugUnitKind.box];
    if (drug.stripsPerBox > 1) allowed.add(DrugUnitKind.strip);
    if (drug.unitsPerStrip > 1) allowed.add(DrugUnitKind.unit);
    if (allowed.length <= 1) {
      _showToast('${drug.tradeName} يُباع بالعلبة فقط.');
      return;
    }
    final nextUnit = allowed[(allowed.indexOf(line.unit) + 1) % allowed.length];
    _updateLine(line.lineId, unit: nextUnit);
    _showToast('تم تحويل وحدة ${drug.tradeName} إلى: ${drugUnitLabelAr(drug, nextUnit)}');
  }

  Future<void> _pickDate() async {
    if (_isViewingSaved) return;
    final current = DateTime.tryParse(_draft.date) ?? DateTime.now();
    final picked = await showDatePicker(
      context: context,
      initialDate: current,
      firstDate: DateTime(2020),
      lastDate: DateTime(2035),
      builder: (ctx, child) => PharmacyTheme.wrapLight(
        ctx,
        Directionality(
          textDirection: ctx.l10n.textDirection,
          child: child ?? const SizedBox.shrink(),
        ),
      ),
    );
    if (picked == null || !mounted) return;
    setState(() => _draft = _draft.copyWith(date: todayIso(picked)));
  }

  // ---------------------------------------------------------------------------
  // نوافذ مساعدة: المعلّقة، الاسترجاع، البدائل العلمية، معاينة الطباعة
  // ---------------------------------------------------------------------------

  void _openHeldModal() {
    showDialog<void>(
      context: context,
      builder: (ctx) => PharmacyTheme.wrapLight(
        ctx,
        AlertDialog(
          backgroundColor: Colors.white,
          titlePadding: EdgeInsets.zero,
          contentPadding: const EdgeInsets.all(10),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(3),
          side: const BorderSide(color: PharmacyTheme.borderOuter),
        ),
        title: Container(
          color: PharmacyTheme.bgToolbar,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: Row(
            children: [
              const Icon(Icons.history, size: 16, color: PharmacyTheme.primary),
              const SizedBox(width: 6),
              const Expanded(
                child: Text(
                  'الفواتير المعلّقة',
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: PharmacyTheme.primaryDark),
                ),
              ),
              IconButton(
                onPressed: () => Navigator.pop(ctx),
                icon: const Icon(Icons.close, size: 16, color: PharmacyTheme.textLabel),
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(),
              ),
            ],
          ),
        ),
        content: SizedBox(
          width: 440,
          child: _heldInvoices.isEmpty
              ? const Padding(
                  padding: EdgeInsets.symmetric(vertical: 20),
                  child: Center(
                    child: Text(
                      'لا توجد فواتير معلّقة حالياً.',
                      style: TextStyle(fontSize: 12, color: PharmacyTheme.textMuted),
                    ),
                  ),
                )
              : ListView.separated(
                  shrinkWrap: true,
                  itemCount: _heldInvoices.length,
                  separatorBuilder: (_, __) => const Divider(height: 1, color: PharmacyTheme.borderCell),
                  itemBuilder: (_, i) {
                    final inv = _heldInvoices[i];
                    final t = calculateInvoiceTotals(
                      inv.lines,
                      inv.discountPercent,
                      inv.extraFees,
                      inv.invoiceType,
                      inv.insurancePercent,
                    );
                    return ListTile(
                      dense: true,
                      title: Text(
                        '${inv.invoiceNo} — ${inv.customerName}',
                        style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700),
                      ),
                      subtitle: Text(
                        '${inv.lines.length} صنف · الصافي: ${formatMoney(t.patientPayable)} · ${inv.updatedAt}',
                        style: const TextStyle(fontSize: 10.5, fontFeatures: PharmacyTheme.tabular),
                      ),
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          PharmacyToolButton(
                            icon: Icons.play_arrow,
                            label: 'استرجاع',
                            bg: PharmacyTheme.primary,
                            fg: Colors.white,
                            border: PharmacyTheme.primaryDark,
                            onPressed: () {
                              Navigator.pop(ctx);
                              setState(() {
                                _draft = inv;
                                _viewingIndex = null;
                                _validationErrors = [];
                                _applyDraftToControllers(inv);
                              });
                              _showToast('تم استرجاع الفاتورة المعلّقة ${inv.invoiceNo}.');
                              _focusSearch();
                            },
                          ),
                          const SizedBox(width: 6),
                          IconButton(
                            tooltip: ctx.tr('حذف المسودة المعلّقة'),
                            visualDensity: VisualDensity.compact,
                            icon: const Icon(Icons.delete_outline, size: 18, color: PharmacyTheme.statusCritical),
                            onPressed: () async {
                              try {
                                await widget.repository.deleteHeldInvoice(
                                  inv.id,
                                  permissions: widget.permissions,
                                );
                                if (widget.onDataChanged != null) {
                                  await widget.onDataChanged!();
                                } else {
                                  await _loadStandaloneData();
                                }
                                if (ctx.mounted) Navigator.pop(ctx);
                                if (mounted) {
                                  _showToast('تم حذف الفاتورة المعلّقة ${inv.invoiceNo}.');
                                }
                              } catch (e) {
                                if (mounted) {
                                  _showToast(e.toString().replaceFirst('Bad state: ', ''), isError: true);
                                }
                              }
                            },
                          ),
                        ],
                      ),
                    );
                  },
                ),
        ),
      ),
      ),
    );
  }

  void _openReturnPickerModal() {
    String q = '';
    showDialog<void>(
      context: context,
      builder: (ctx) => PharmacyTheme.wrapLight(
        ctx,
        StatefulBuilder(
          builder: (ctx, setDlg) {
          final candidates = _postedInvoices
              .where((i) => i.invoiceType != InvoiceType.return_)
              .where((i) {
                final s = q.trim().toLowerCase();
                if (s.isEmpty) return true;
                return i.invoiceNo.toLowerCase().contains(s) ||
                    i.customerName.toLowerCase().contains(s) ||
                    i.date.contains(s);
              })
              .toList()
              .reversed
              .toList();

          return AlertDialog(
            backgroundColor: Colors.white,
            titlePadding: EdgeInsets.zero,
            contentPadding: const EdgeInsets.all(10),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(3),
              side: const BorderSide(color: PharmacyTheme.borderOuter),
            ),
            title: Container(
              color: PharmacyTheme.statusCriticalBg,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Row(
                children: [
                  const Icon(Icons.replay, size: 16, color: PharmacyTheme.statusCriticalDark),
                  const SizedBox(width: 6),
                  const Expanded(
                    child: Text(
                      'استرجاع من فاتورة مبيعات سابقة',
                      style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: PharmacyTheme.statusCriticalDark),
                    ),
                  ),
                  IconButton(
                    onPressed: () => Navigator.pop(ctx),
                    icon: const Icon(Icons.close, size: 16, color: PharmacyTheme.statusCriticalDark),
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(),
                  ),
                ],
              ),
            ),
            content: SizedBox(
              width: 480,
              height: 340,
              child: Column(
                children: [
                  TextField(
                    onChanged: (v) => setDlg(() => q = v),
                    style: const TextStyle(fontSize: 11.5, color: PharmacyTheme.textDark),
                    cursorColor: PharmacyTheme.primary,
                    decoration: PharmacyTheme.erpFieldDecoration(
                      hint: 'بحث برقم الفاتورة أو اسم العميل أو التاريخ...',
                      prefixIcon: const Icon(Icons.search, size: 14, color: PharmacyTheme.textMuted),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Expanded(
                    child: candidates.isEmpty
                        ? const Center(
                            child: Text(
                              'لا توجد فواتير مبيعات مطابقة للاسترجاع.',
                              style: TextStyle(fontSize: 11.5, color: PharmacyTheme.textMuted),
                            ),
                          )
                        : ListView.separated(
                            itemCount: candidates.length,
                            separatorBuilder: (_, __) => const Divider(height: 1, color: PharmacyTheme.borderCell),
                            itemBuilder: (_, i) {
                              final src = candidates[i];
                              final remainingByKey = computeRemainingReturnableQtyByKey(
                                originalInvoice: src,
                                allInvoices: _invoices,
                                drugs: _drugs,
                              );
                              final totalRemainingBase = remainingByKey.values.fold<int>(0, (s, v) => s + v);
                              final fullyReturned = src.lines.isNotEmpty && totalRemainingBase <= 0;
                              final t = calculateInvoiceTotals(
                                src.lines,
                                src.discountPercent,
                                src.extraFees,
                                src.invoiceType,
                                src.insurancePercent,
                              );
                              return ListTile(
                                dense: true,
                                title: Text(
                                  '${src.invoiceNo} — ${src.customerName}',
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.w700,
                                    color: fullyReturned ? PharmacyTheme.textMuted : PharmacyTheme.textDark,
                                  ),
                                ),
                                subtitle: Text(
                                  fullyReturned
                                      ? '${src.date} · تم إرجاعها بالكامل'
                                      : '${src.date} · متبقٍ للإرجاع: $totalRemainingBase وحدة أساسية · ${formatMoney(t.patientPayable)}',
                                  style: TextStyle(
                                    fontSize: 10.5,
                                    color: fullyReturned ? PharmacyTheme.statusCritical : PharmacyTheme.textMuted,
                                    fontFeatures: PharmacyTheme.tabular,
                                  ),
                                ),
                                trailing: PharmacyToolButton(
                                  icon: Icons.undo,
                                  label: fullyReturned ? 'مرتجعة' : 'تحميل',
                                  bg: fullyReturned
                                      ? PharmacyTheme.bgReadOnly
                                      : PharmacyTheme.statusCriticalBtnBg,
                                  fg: fullyReturned
                                      ? PharmacyTheme.textMuted
                                      : PharmacyTheme.statusCriticalDark,
                                  border: fullyReturned
                                      ? PharmacyTheme.borderInner
                                      : PharmacyTheme.statusCriticalBorder,
                                  onPressed: fullyReturned
                                      ? null
                                      : () {
                                          Navigator.pop(ctx);
                                          final fresh = _makeEmptyInvoice(_invoices);
                                          final refundMethod = src.invoiceType == InvoiceType.credit
                                              ? 'مرتجع آجل'
                                              : 'مرتجع نقدي';
                                          final remBudget = Map<String, int>.from(remainingByKey);
                                          final retLines = <PharmacyInvoiceLine>[];
                                          for (final l in src.lines) {
                                            final drug = _findFirst(_drugs, (d) => d.id == l.drugId);
                                            final k = '${l.drugId}::${l.batchId}';
                                            final remBase = remBudget[k] ?? 0;
                                            if (remBase <= 0) continue;
                                            final factor = drug != null ? packFactorForUnit(drug, l.unit) : 1;
                                            final lineBase = drug != null ? toBaseUnits(drug, l.qty, l.unit) : 0;
                                            final takeBase = lineBase > 0 ? lineBase.clamp(0, remBase) : remBase;
                                            remBudget[k] = remBase - takeBase;
                                            final takeQty = factor > 0 ? (takeBase / factor) : l.qty;
                                            if (takeQty <= 0) continue;
                                            retLines.add(PharmacyInvoiceLine(
                                              lineId: 'RET-${DateTime.now().microsecondsSinceEpoch}-${l.lineId}',
                                              drugId: l.drugId,
                                              batchId: l.batchId,
                                              batchNo: l.batchNo,
                                              expiryDate: l.expiryDate,
                                              unit: l.unit,
                                              qty: takeQty,
                                              bonusQty: 0,
                                              unitPrice: l.unitPrice,
                                              note: l.note,
                                            ));
                                          }
                                          setState(() {
                                            _viewingIndex = null;
                                            _validationErrors = [];
                                            _draft = fresh.copyWith(
                                              invoiceType: InvoiceType.return_,
                                              paymentMethod: refundMethod,
                                              currency: src.currency,
                                              exchangeRate: src.exchangeRate,
                                              customerAccountId: src.customerAccountId,
                                              customerName: src.customerName,
                                              customerPhone: src.customerPhone,
                                              cashboxId: src.cashboxId,
                                              cashboxCode: src.cashboxCode,
                                              cashboxName: src.cashboxName,
                                              warehouseId: src.warehouseId,
                                              warehouseName: src.warehouseName,
                                              doctorName: src.doctorName,
                                              prescriptionNo: src.prescriptionNo,
                                              insuranceCompany: src.insuranceCompany,
                                              insurancePercent: src.insurancePercent,
                                              discountPercent: src.discountPercent,
                                              linkedInvoiceNo: src.invoiceNo,
                                              statement: 'مرتجع من فاتورة ${src.invoiceNo}',
                                              lines: retLines,
                                              clearPaymentSplit: true,
                                            );
                                            _applyDraftToControllers(_draft);
                                          });
                                          _showToast('تم تحميل الكميات المتبقية القابلة للإرجاع من ${src.invoiceNo}.');
                                        },
                                ),
                              );
                            },
                          ),
                  ),
                ],
              ),
            ),
          );
        },
        ),
      ),
    );
  }

  void _openSubstitutesDialog(PharmacyDrug target) {
    final subs = findScientificSubstitutes(_drugs, target.id);
    showDialog<void>(
      context: context,
      builder: (ctx) => PharmacyTheme.wrapLight(
        ctx,
        AlertDialog(
          backgroundColor: Colors.white,
          titlePadding: EdgeInsets.zero,
          contentPadding: const EdgeInsets.all(10),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(3),
            side: const BorderSide(color: PharmacyTheme.borderOuter),
          ),
          title: Container(
            color: PharmacyTheme.bgToolbar,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: Row(
              children: [
                const Icon(Icons.swap_horiz, size: 16, color: PharmacyTheme.primary),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  'البدائل العلمية لـ ${target.tradeName} (${target.scientificName})',
                  style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: PharmacyTheme.primaryDark),
                ),
              ),
              IconButton(
                onPressed: () => Navigator.pop(ctx),
                icon: const Icon(Icons.close, size: 16, color: PharmacyTheme.textLabel),
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(),
              ),
            ],
          ),
        ),
        content: SizedBox(
          width: 480,
          child: subs.isEmpty
              ? const Padding(
                  padding: EdgeInsets.symmetric(vertical: 16),
                  child: Text(
                    'لا توجد بدائل علمية بنفس المادة الفعالة في الدليل.',
                    style: TextStyle(fontSize: 12, color: PharmacyTheme.textMuted),
                  ),
                )
              : ListView.separated(
                  shrinkWrap: true,
                  itemCount: subs.length,
                  separatorBuilder: (_, __) => const Divider(height: 1, color: PharmacyTheme.borderCell),
                  itemBuilder: (_, i) {
                    final s = subs[i];
                    final avail = sellableBaseUnits(_batches, s.id);
                    return ListTile(
                      dense: true,
                      title: Text(
                        '${s.tradeName} ${s.strength}',
                        style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700),
                      ),
                      subtitle: Text(
                        'المتاح: ${formatBrokenStock(s, avail)} · سعر ${drugUnitLabelAr(s, DrugUnitKind.box)}: ${formatMoney(s.sellPriceBox)} · رف ${s.shelfLocation}',
                        style: const TextStyle(fontSize: 10.5, fontFeatures: PharmacyTheme.tabular),
                      ),
                      trailing: PharmacyToolButton(
                        icon: Icons.add,
                        label: 'إدراج',
                        bg: avail > 0 ? PharmacyTheme.saveGreen : PharmacyTheme.bgReadOnly,
                        fg: avail > 0 ? Colors.white : PharmacyTheme.textMuted,
                        border: avail > 0 ? PharmacyTheme.saveGreenDark : PharmacyTheme.borderInner,
                        onPressed: avail > 0
                            ? () {
                                Navigator.pop(ctx);
                                _addDrugToInvoice(s, DrugUnitKind.box);
                              }
                            : null,
                      ),
                    );
                  },
                ),
        ),
      ),
      ),
    );
  }

  void _openPrintPreview() {
    if (_draft.lines.isEmpty) {
      _showToast('أضف أصنافاً أو افتح فاتورة محفوظة للطباعة.');
      return;
    }
    final t = _currentTotals();
    showDialog<void>(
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
            color: PharmacyTheme.primary,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: Row(
            children: [
              const Icon(Icons.print, size: 16, color: Colors.white),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  'معاينة طباعة فاتورة ${_draft.invoiceNo}',
                  style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: Colors.white),
                ),
              ),
              IconButton(
                onPressed: () => Navigator.pop(ctx),
                icon: const Icon(Icons.close, size: 16, color: Colors.white),
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(),
              ),
            ],
          ),
        ),
        content: SizedBox(
          width: 420,
          child: SingleChildScrollView(
            child: Container(
              padding: const EdgeInsets.all(12),
              decoration: PharmacyTheme.innerBox(color: Colors.white),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    widget.facilityName,
                    textAlign: TextAlign.center,
                    style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: PharmacyTheme.primaryDark),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    'فاتورة ${invoiceTypeLabelAr(_draft.invoiceType)} — ${_draft.invoiceNo}',
                    textAlign: TextAlign.center,
                    style: const TextStyle(fontSize: 11, color: PharmacyTheme.textMuted),
                  ),
                  const Divider(height: 14, color: PharmacyTheme.borderGridHeader),
                  Text('التاريخ: ${_draft.date}   |   العميل: ${_draft.customerName}', style: const TextStyle(fontSize: 11)),
                  Text('الصيدلي: ${_draft.pharmacistName}   |   الدفع: ${_draft.paymentMethod}', style: const TextStyle(fontSize: 11)),
                  const Divider(height: 12, color: PharmacyTheme.borderCell),
                  ..._draft.lines.map((l) {
                    final d = _findFirst(_drugs, (x) => x.id == l.drugId);
                    return Padding(
                      padding: const EdgeInsets.symmetric(vertical: 2),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              '${d?.tradeName ?? l.drugId} (${d != null ? drugUnitLabelAr(d, l.unit) : unitLabelAr(l.unit)} × ${l.qty.toStringAsFixed(0)})',
                              style: const TextStyle(fontSize: 10.5),
                            ),
                          ),
                          Text(
                            formatMoney(l.qty * l.unitPrice),
                            style: const TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, fontFeatures: PharmacyTheme.tabular),
                          ),
                        ],
                      ),
                    );
                  }),
                  const Divider(height: 14, color: PharmacyTheme.borderGridHeader),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(ctx.tr('الإجمالي:'), style: const TextStyle(fontSize: 11)),
                      Text(formatMoney(t.subtotal), style: const TextStyle(fontSize: 11, fontFeatures: PharmacyTheme.tabular)),
                    ],
                  ),
                  if (t.discountAmount > 0)
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(ctx.tr('الخصم:'), style: const TextStyle(fontSize: 11)),
                        Text(formatMoney(t.discountAmount), style: const TextStyle(fontSize: 11, fontFeatures: PharmacyTheme.tabular)),
                      ],
                    ),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(ctx.tr('الصافي المستحق:'), style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: PharmacyTheme.primaryDark)),
                      Text(
                        '${formatMoney(t.patientPayable)} ${_draft.currency}',
                        style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: PharmacyTheme.primary, fontFeatures: PharmacyTheme.tabular),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
        actions: [
          PharmacyToolButton(
            icon: Icons.share_outlined,
            label: 'مشاركة PDF',
            bg: PharmacyTheme.primaryLight,
            fg: PharmacyTheme.primaryDark,
            border: PharmacyTheme.borderOuter,
            onPressed: () async {
              try {
                final bytes = await _buildReceiptPdfBytes(t);
                final dir = await getTemporaryDirectory();
                final safeNo = _draft.invoiceNo.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');
                final file = File('${dir.path}/pharmacy_inv_$safeNo.pdf');
                await file.writeAsBytes(bytes, flush: true);
                await Share.shareXFiles(
                  [XFile(file.path, mimeType: 'application/pdf')],
                  text: 'فاتورة صيدلية ${_draft.invoiceNo}',
                );
              } catch (e) {
                _showToast('تعذّر تصدير ملف PDF: $e', isError: true);
              }
            },
          ),
          PharmacyToolButton(
            icon: Icons.print,
            label: 'طباعة فعلية',
            bg: PharmacyTheme.saveGreen,
            fg: Colors.white,
            border: PharmacyTheme.saveGreenDark,
            onPressed: () async {
              try {
                final bytes = await _buildReceiptPdfBytes(t);
                await Printing.layoutPdf(
                  name: 'pharmacy_invoice_${_draft.invoiceNo}',
                  onLayout: (_) async => bytes,
                );
                if (_isViewingSaved) {
                  await widget.repository.incrementInvoicePrintCount(
                    _draft.id,
                    permissions: widget.permissions,
                  );
                  if (widget.onDataChanged != null) {
                    await widget.onDataChanged!();
                  } else {
                    await _loadStandaloneData();
                  }
                  if (mounted) {
                    setState(() => _draft = _draft.copyWith(printCount: _draft.printCount + 1));
                  }
                }
              } catch (e) {
                _showToast('تعذّرت الطباعة: $e', isError: true);
              }
            },
          ),
          PharmacyToolButton(
            icon: Icons.close,
            label: 'إغلاق',
            onPressed: () => Navigator.pop(ctx),
          ),
        ],
      ),
      ),
    );
  }

  Future<Uint8List> _buildReceiptPdfBytes(InvoiceTotals t) async {
    final fonts = await PdfFonts.load();
    final doc = pw.Document(theme: fonts.theme);
    String s(String v) => PdfFonts.sanitize(v);
    String lineLabel(PharmacyInvoiceLine l) {
      final d = _findFirst(_drugs, (x) => x.id == l.drugId);
      final name = d?.tradeName ?? l.drugId;
      final unit = d != null ? drugUnitLabelAr(d, l.unit) : unitLabelAr(l.unit);
      final qtyStr = l.qty.toStringAsFixed(l.qty == l.qty.truncateToDouble() ? 0 : 1);
      return '$name ($unit × $qtyStr)';
    }

    doc.addPage(
      pw.Page(
        pageTheme: pw.PageTheme(
          pageFormat: const PdfPageFormat(
            80 * PdfPageFormat.mm,
            double.infinity,
            marginAll: 3.5 * PdfPageFormat.mm,
          ),
          textDirection: pw.TextDirection.rtl,
          theme: fonts.theme,
        ),
        build: (_) => PdfFonts.rtl(
          child: pw.Column(
            crossAxisAlignment: pw.CrossAxisAlignment.stretch,
            children: [
              pw.Text(
                s(widget.facilityName),
                textAlign: pw.TextAlign.center,
                style: pw.TextStyle(fontSize: 12, fontWeight: pw.FontWeight.bold),
              ),
              pw.SizedBox(height: 2),
              pw.Text(
                s('فاتورة ${invoiceTypeLabelAr(_draft.invoiceType)} — ${_draft.invoiceNo}'),
                textAlign: pw.TextAlign.center,
                style: const pw.TextStyle(fontSize: 9.5),
              ),
              pw.Divider(thickness: 0.7),
              pw.Text(s('التاريخ: ${_draft.date}'), style: const pw.TextStyle(fontSize: 8.5)),
              pw.Text(s('العميل: ${_draft.customerName}'), style: const pw.TextStyle(fontSize: 8.5)),
              pw.Text(s('الصيدلي: ${_draft.pharmacistName} | الدفع: ${_draft.paymentMethod}'), style: const pw.TextStyle(fontSize: 8.5)),
              if (_draft.prescriptionNo.trim().isNotEmpty)
                pw.Text(s('الوصفة: ${_draft.prescriptionNo} (${_draft.doctorName})'), style: const pw.TextStyle(fontSize: 8.5)),
              if (_draft.insuranceCompany.trim().isNotEmpty)
                pw.Text(s('التأمين: ${_draft.insuranceCompany} (${_draft.insurancePercent.toStringAsFixed(0)}%)'), style: const pw.TextStyle(fontSize: 8.5)),
              pw.Divider(thickness: 0.5),
              for (final l in _draft.lines) ...[
                pw.Row(
                  mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                  children: [
                    pw.Expanded(
                      child: pw.Text(
                        s(lineLabel(l)),
                        style: const pw.TextStyle(fontSize: 8.5),
                      ),
                    ),
                    pw.Text(formatMoney(l.qty * l.unitPrice), style: pw.TextStyle(fontSize: 8.5, fontWeight: pw.FontWeight.bold)),
                  ],
                ),
                pw.Text(
                  s('تشغيلة: ${l.batchNo} | انتهاء: ${l.expiryDate}${l.note.isNotEmpty ? ' | ${l.note}' : ''}'),
                  style: const pw.TextStyle(fontSize: 7, color: PdfColors.grey700),
                ),
                pw.SizedBox(height: 3),
              ],
              pw.Divider(thickness: 0.7),
              pw.Row(
                mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                children: [
                  pw.Text(s('الإجمالي:'), style: const pw.TextStyle(fontSize: 9)),
                  pw.Text(formatMoney(t.subtotal), style: const pw.TextStyle(fontSize: 9)),
                ],
              ),
              if (t.discountAmount > 0)
                pw.Row(
                  mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                  children: [
                    pw.Text(s('الخصم:'), style: const pw.TextStyle(fontSize: 9)),
                    pw.Text(formatMoney(t.discountAmount), style: const pw.TextStyle(fontSize: 9)),
                  ],
                ),
              if (t.extraFees > 0)
                pw.Row(
                  mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                  children: [
                    pw.Text(s('أعباء إضافية:'), style: const pw.TextStyle(fontSize: 9)),
                    pw.Text(formatMoney(t.extraFees), style: const pw.TextStyle(fontSize: 9)),
                  ],
                ),
              if (t.insuranceShare > 0)
                pw.Row(
                  mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                  children: [
                    pw.Text(s('تحمل التأمين:'), style: const pw.TextStyle(fontSize: 9)),
                    pw.Text(formatMoney(t.insuranceShare), style: const pw.TextStyle(fontSize: 9)),
                  ],
                ),
              pw.SizedBox(height: 2),
              pw.Row(
                mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                children: [
                  pw.Text(s('الصافي المستحق:'), style: pw.TextStyle(fontSize: 10.5, fontWeight: pw.FontWeight.bold)),
                  pw.Text(s('${formatMoney(t.patientPayable)} ${_draft.currency}'), style: pw.TextStyle(fontSize: 10.5, fontWeight: pw.FontWeight.bold)),
                ],
              ),
              pw.SizedBox(height: 6),
              pw.Text(
                s('نتمنى لكم الشفاء العاجل'),
                textAlign: pw.TextAlign.center,
                style: const pw.TextStyle(fontSize: 8, color: PdfColors.grey700),
              ),
            ],
          ),
        ),
      ),
    );
    return doc.save();
  }

  // ---------------------------------------------------------------------------
  // البناء الرئيسي (مطابق تماماً لتخطيط Onyx Pro ERP بالصور المرجعية)
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final totals = _currentTotals();
    return Directionality(
      textDirection: context.l10n.textDirection,
      child: CallbackShortcuts(
        bindings: {
          const SingleActivator(LogicalKeyboardKey.f2): _handleNewInvoice,
          const SingleActivator(LogicalKeyboardKey.f3): _focusSearch,
          const SingleActivator(LogicalKeyboardKey.f6): _cycleActiveUnit,
          const SingleActivator(LogicalKeyboardKey.f8): _handleHoldInvoice,
          const SingleActivator(LogicalKeyboardKey.f9): () => _handlePostInvoice(),
          const SingleActivator(LogicalKeyboardKey.f10): _openPrintPreview,
        },
        child: Focus(
          autofocus: true,
          child: Container(
            color: PharmacyTheme.bgCanvas,
            child: _loading
                ? const Center(
                    child: CircularProgressIndicator(color: PharmacyTheme.primary),
                  )
                : SingleChildScrollView(
                    padding: const EdgeInsets.all(6),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        _buildDocumentToolbar(),
                        const SizedBox(height: 5),
                        _buildHeaderPanel(),
                        const SizedBox(height: 5),
                        _buildExclusiveBarcodeSearch(),
                        if (_validationErrors.isNotEmpty) ...[
                          const SizedBox(height: 5),
                          _buildValidationBanner(),
                        ],
                        const SizedBox(height: 5),
                        _buildInvoiceGrid(),
                        const SizedBox(height: 5),
                        _buildTotalsFooterPanel(totals),
                        const SizedBox(height: 4),
                        _buildAuditStrip(),
                      ],
                    ),
                  ),
          ),
        ),
      ),
    );
  }

  Widget _buildDocumentToolbar() {
    final posted = _postedInvoices;
    final statusLabel = _isViewingSaved
        ? 'استعراض ${_viewingIndex! + 1} من ${posted.length}'
        : _draft.invoiceType == InvoiceType.return_
            ? 'فاتورة مرتجع مبيعات'
            : 'فاتورة بيع جديدة';

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 5),
      decoration: PharmacyTheme.innerBox(color: PharmacyTheme.bgToolbar),
      child: Wrap(
        spacing: 5,
        runSpacing: 5,
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Wrap(
            spacing: 4,
            runSpacing: 4,
            children: [
              PharmacyToolButton(
                icon: Icons.add,
                label: 'جديد',
                shortcut: 'F2',
                onPressed: _handleNewInvoice,
              ),
              PharmacyToolButton(
                icon: Icons.save,
                label: _isPosting ? 'جارٍ الحفظ...' : 'حفظ وترحيل',
                shortcut: 'F9',
                bg: PharmacyTheme.saveGreen,
                fg: Colors.white,
                border: PharmacyTheme.saveGreenDark,
                shortcutColor: const Color(0xFFC6EFE8),
                onPressed: (_isViewingSaved || _isPosting) ? null : _handlePostInvoice,
              ),
              PharmacyToolButton(
                icon: Icons.pause_circle_outline,
                label: 'تعليق',
                shortcut: 'F8',
                fg: const Color(0xFF1E3A54),
                onPressed: _isViewingSaved ? null : _handleHoldInvoice,
              ),
              PharmacyToolButton(
                icon: Icons.history,
                label: 'المعلّقة (${_heldInvoices.length})',
                fg: const Color(0xFF1E3A54),
                onPressed: _openHeldModal,
              ),
              PharmacyToolButton(
                icon: Icons.replay,
                label: 'استرجاع من فاتورة',
                bg: PharmacyTheme.statusCriticalBtnBg,
                fg: PharmacyTheme.statusCriticalDark,
                border: PharmacyTheme.statusCriticalBorder,
                onPressed: _openReturnPickerModal,
              ),
              PharmacyToolButton(
                icon: Icons.print,
                label: 'طباعة',
                shortcut: 'F10',
                fg: const Color(0xFF1E3A54),
                onPressed: _openPrintPreview,
              ),
            ],
          ),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                statusLabel,
                style: const TextStyle(
                  fontSize: 10.5,
                  fontWeight: FontWeight.w700,
                  color: Color(0xFF335270),
                  fontFeatures: PharmacyTheme.tabular,
                ),
              ),
              const SizedBox(width: 6),
              Container(
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(2),
                  border: Border.all(color: PharmacyTheme.borderOuter),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _navBtn(Icons.last_page, posted.isEmpty ? null : () => _loadSavedInvoiceAt(0)),
                    _navBtn(
                      Icons.chevron_right,
                      posted.isEmpty
                          ? null
                          : () => _loadSavedInvoiceAt(
                              _viewingIndex == null ? posted.length - 1 : _viewingIndex! - 1),
                    ),
                    _navBtn(
                      Icons.chevron_left,
                      posted.isEmpty ? null : () => _loadSavedInvoiceAt((_viewingIndex ?? -1) + 1),
                    ),
                    _navBtn(
                      Icons.first_page,
                      posted.isEmpty ? null : () => _loadSavedInvoiceAt(posted.length - 1),
                      showLeftBorder: false,
                    ),
                  ],
                ),
              ),
              if (_isViewingSaved) ...[
                const SizedBox(width: 6),
                PharmacyToolButton(
                  icon: Icons.undo,
                  label: 'العودة للبيع',
                  bg: PharmacyTheme.primary,
                  fg: Colors.white,
                  border: PharmacyTheme.primaryDark,
                  onPressed: _handleNewInvoice,
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }

  Widget _navBtn(IconData icon, VoidCallback? onTap, {bool showLeftBorder = true}) {
    return InkWell(
      onTap: onTap,
      child: Container(
        width: 24,
        height: 24,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          border: showLeftBorder
              ? const Border(left: BorderSide(color: Color(0xFFD0DFEE)))
              : null,
        ),
        child: Icon(
          icon,
          size: 15,
          color: onTap == null ? PharmacyTheme.borderOuter : PharmacyTheme.primary,
        ),
      ),
    );
  }

  Widget _buildHeaderPanel() {
    return Container(
      decoration: PharmacyTheme.innerBox(color: PharmacyTheme.bgPanel),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // تبويبات رأس المستند
          Container(
            padding: const EdgeInsets.only(right: 6, left: 6, top: 4),
            decoration: const BoxDecoration(
              color: PharmacyTheme.bgToolbar,
              border: Border(bottom: BorderSide(color: PharmacyTheme.borderInner)),
            ),
            child: Row(
              children: [
                _headerSubTab(0, 'البيانات الرئيسية'),
                const SizedBox(width: 3),
                _headerSubTab(1, 'التأمين والوصفة'),
                const SizedBox(width: 3),
                _headerSubTab(2, 'إضافية / مرجع'),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
            child: LayoutBuilder(
              builder: (_, constraints) {
                final cols = constraints.maxWidth >= 820
                    ? 3
                    : constraints.maxWidth >= 520
                        ? 2
                        : 1;
                if (_headerTab == 0) {
                  return _responsiveGrid(cols, [
                    if (!widget.isLocalStandalone)
                      _labeledField('الفرع', _textBox(_branchCtrl, readOnly: _isViewingSaved, onChanged: (v) => _draft = _draft.copyWith(branchName: v))),
                    _labeledField('رقم الفاتورة', _readOnlyBox(_draft.invoiceNo, accent: true)),
                    _labeledField(
                      'نوع الفاتورة',
                      _dropdownBox<InvoiceType>(
                        value: _draft.invoiceType,
                        enabled: !_isViewingSaved,
                        items: [
                          DropdownMenuItem(value: InvoiceType.cash, child: Text(context.tr('1 - مبيعات نقدية'))),
                          DropdownMenuItem(value: InvoiceType.credit, child: Text(context.tr('2 - مبيعات آجلة'))),
                          DropdownMenuItem(value: InvoiceType.insurance, child: Text(context.tr('3 - تأمين طبي'))),
                          DropdownMenuItem(value: InvoiceType.return_, child: Text(context.tr('4 - مرتجع مبيعات'))),
                        ],
                        onChanged: (v) {
                          if (v != null) _handleInvoiceTypeChange(v);
                        },
                      ),
                    ),
                    _labeledField(
                      'المخزن',
                      Builder(
                        builder: (_) {
                          final names = <String>[
                            for (final w in _warehouses) w.name,
                            if (_warehouses.isEmpty) 'المخزن الرئيسي',
                          ];
                          if (!names.contains(_draft.warehouseName)) {
                            names.insert(0, _draft.warehouseName);
                          }
                          final items = names
                              .map((n) => DropdownMenuItem<String>(value: n, child: Text(n)))
                              .toList();
                          final canSwitchWarehouse =
                              widget.canManageWarehouses ??
                                  widget.permissions.canManageWarehouses;
                          return _dropdownBox<String>(
                            value: _draft.warehouseName,
                            enabled: !_isViewingSaved && canSwitchWarehouse,
                            items: items,
                            onChanged: (v) {
                              if (v != null && canSwitchWarehouse) {
                                final matched = _findFirst(_warehouses, (w) => w.name == v);
                                setState(() => _draft = _draft.copyWith(
                                      warehouseName: v,
                                      warehouseId: matched?.id,
                                    ));
                              }
                            },
                          );
                        },
                      ),
                    ),
                    _labeledField(
                      'التاريخ',
                      InkWell(
                        onTap: _isViewingSaved ? null : _pickDate,
                        child: Container(
                          height: 24,
                          padding: const EdgeInsets.symmetric(horizontal: 6),
                          alignment: Alignment.centerRight,
                          decoration: BoxDecoration(
                            color: _isViewingSaved ? PharmacyTheme.bgReadOnly : Colors.white,
                            borderRadius: BorderRadius.circular(2),
                            border: Border.all(color: PharmacyTheme.borderInner),
                          ),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              Text(_draft.date, style: PharmacyTheme.cellStyle),
                              const Icon(Icons.calendar_today, size: 12, color: PharmacyTheme.textMuted),
                            ],
                          ),
                        ),
                      ),
                    ),
                    _labeledField(
                      'العملة / السعر',
                      Row(
                        children: [
                          Expanded(
                            child: _dropdownBox<String>(
                              value: _draft.currency,
                              enabled: !_isViewingSaved,
                              items: [
                                DropdownMenuItem(value: 'YER', child: Text(context.tr('YER - ريال يمني'))),
                                DropdownMenuItem(value: 'SAR', child: Text(context.tr('SAR - ريال سعودي'))),
                                DropdownMenuItem(value: 'USD', child: Text(context.tr('USD - دولار'))),
                              ],
                              onChanged: (v) {
                                if (v != null) setState(() => _draft = _draft.copyWith(currency: v));
                              },
                            ),
                          ),
                          const SizedBox(width: 4),
                          SizedBox(
                            width: 52,
                            child: _textBox(
                              _exchangeRateCtrl,
                              readOnly: _isViewingSaved,
                              isNumber: true,
                              align: TextAlign.left,
                              onChanged: (v) {
                                final r = double.tryParse(v) ?? 1.0;
                                _draft = _draft.copyWith(exchangeRate: r > 0 ? r : 1.0);
                              },
                            ),
                          ),
                        ],
                      ),
                    ),
                    _labeledField(
                      'الصندوق',
                      _cashboxes.isEmpty
                          ? Row(
                              children: [
                                SizedBox(
                                  width: 42,
                                  child: _textBox(
                                    _cashboxCodeCtrl,
                                    readOnly: _isViewingSaved,
                                    align: TextAlign.center,
                                    onChanged: (v) => _draft = _draft.copyWith(cashboxCode: v),
                                  ),
                                ),
                                const SizedBox(width: 4),
                                Expanded(
                                  child: _textBox(
                                    _cashboxNameCtrl,
                                    readOnly: _isViewingSaved,
                                    onChanged: (v) => _draft = _draft.copyWith(cashboxName: v),
                                  ),
                                ),
                              ],
                            )
                          : Builder(
                              builder: (_) {
                                final selectedId = _cashboxes.any((c) => c.id == _draft.cashboxId)
                                    ? _draft.cashboxId!
                                    : (_findFirst(_cashboxes, (c) => c.name == _draft.cashboxName)?.id ??
                                        _cashboxes.first.id);
                                return _dropdownBox<int>(
                                  value: selectedId,
                                  enabled: !_isViewingSaved,
                                  items: _cashboxes
                                      .map((c) => DropdownMenuItem<int>(
                                            value: c.id,
                                            child: Text(
                                              '${c.name} (${c.currency})',
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                            ),
                                          ))
                                      .toList(),
                                  onChanged: (id) {
                                    if (id == null) return;
                                    final cb = _findFirst(_cashboxes, (c) => c.id == id);
                                    if (cb == null) return;
                                    setState(() {
                                      _draft = _draft.copyWith(
                                        cashboxId: cb.id,
                                        cashboxCode: '${cb.id}',
                                        cashboxName: cb.name,
                                      );
                                      _cashboxCodeCtrl.text = '${cb.id}';
                                      _cashboxNameCtrl.text = cb.name;
                                    });
                                  },
                                );
                              },
                            ),
                    ),
                    _labeledField(
                      'العميل',
                      Row(
                        children: [
                          Expanded(
                            child: _textBox(
                              _customerCtrl,
                              readOnly: _isViewingSaved,
                              hint: 'اسم المريض أو العميل',
                              onChanged: (v) => _draft = _draft.copyWith(customerName: v),
                            ),
                          ),
                          if (!_isViewingSaved) ...[
                            const SizedBox(width: 4),
                            InkWell(
                              onTap: _openCustomerPickerDialog,
                              borderRadius: BorderRadius.circular(2),
                              child: Tooltip(
                                message: 'اختيار أو إضافة عميل',
                                child: Container(
                                  height: 24,
                                  width: 24,
                                  decoration: BoxDecoration(
                                    color: PharmacyTheme.primary,
                                    borderRadius: BorderRadius.circular(2),
                                  ),
                                  child: const Icon(Icons.person_add_alt_1, size: 13, color: Colors.white),
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                    _labeledField(
                      'طريقة الدفع',
                      _dropdownBox<String>(
                        value: _draft.paymentMethod,
                        enabled: !_isViewingSaved,
                        items: [
                          DropdownMenuItem(value: 'نقد', child: Text(context.tr('نقد'))),
                          const DropdownMenuItem(value: 'تحويل / بطاقة', child: Text('تحويل / بطاقة')),
                          const DropdownMenuItem(value: 'آجل', child: Text('آجل')),
                          const DropdownMenuItem(value: 'مختلط', child: Text('دفع مختلط (نقد + تحويل + آجل)')),
                          const DropdownMenuItem(value: 'تأمين طبي', child: Text('تأمين طبي')),
                          const DropdownMenuItem(value: 'مرتجع نقدي', child: Text('مرتجع نقدي')),
                          const DropdownMenuItem(value: 'مرتجع تحويل', child: Text('مرتجع تحويل')),
                          const DropdownMenuItem(value: 'مرتجع آجل', child: Text('مرتجع آجل')),
                        ],
                        onChanged: (v) {
                          if (v != null) _handlePaymentMethodChange(v);
                        },
                      ),
                    ),
                  ]);
                } else if (_headerTab == 1) {
                  return _responsiveGrid(cols >= 2 ? 2 : 1, [
                    _labeledField('الطبيب الواصف', _textBox(_doctorCtrl, readOnly: _isViewingSaved, hint: 'د. خالد العريقي', onChanged: (v) => _draft = _draft.copyWith(doctorName: v))),
                    _labeledField('رقم الوصفة', _textBox(_rxNoCtrl, readOnly: _isViewingSaved, hint: 'RX-99201', onChanged: (v) => _draft = _draft.copyWith(prescriptionNo: v))),
                    _labeledField('شركة التأمين', _textBox(_insuranceCoCtrl, readOnly: _isViewingSaved, hint: 'تأمين التضامن الطبي', onChanged: (v) => _draft = _draft.copyWith(insuranceCompany: v))),
                    _labeledField(
                      'التحمّل %',
                      _textBox(
                        _insurancePctCtrl,
                        readOnly: _isViewingSaved || _draft.invoiceType != InvoiceType.insurance,
                        isNumber: true,
                        onChanged: (v) {
                          final pct = (double.tryParse(v) ?? 0).clamp(0.0, 100.0);
                          setState(() => _draft = _draft.copyWith(insurancePercent: pct));
                        },
                      ),
                    ),
                  ]);
                } else {
                  return _responsiveGrid(cols, [
                    _labeledField('هاتف المريض', _textBox(_customerPhoneCtrl, readOnly: _isViewingSaved, onChanged: (v) => _draft = _draft.copyWith(customerPhone: v))),
                    _labeledField('رقم المرجع', _textBox(_refNoCtrl, readOnly: _isViewingSaved, onChanged: (v) => _draft = _draft.copyWith(referenceNo: v))),
                    _labeledField('فاتورة المرتجع', _textBox(_linkedInvCtrl, readOnly: _isViewingSaved, hint: 'PH-00001', onChanged: (v) => _draft = _draft.copyWith(linkedInvoiceNo: v))),
                  ]);
                }
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _headerSubTab(int idx, String label) {
    final active = _headerTab == idx;
    return InkWell(
      onTap: () => setState(() => _headerTab = idx),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        decoration: BoxDecoration(
          color: active ? PharmacyTheme.bgPanel : PharmacyTheme.bgTabBar,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(3)),
          border: Border(
            top: BorderSide(color: active ? PharmacyTheme.borderInner : Colors.transparent),
            left: BorderSide(color: active ? PharmacyTheme.borderInner : Colors.transparent),
            right: BorderSide(color: active ? PharmacyTheme.borderInner : Colors.transparent),
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 10.5,
            fontWeight: FontWeight.w700,
            color: active ? PharmacyTheme.primary : const Color(0xFF335270),
          ),
        ),
      ),
    );
  }

  Widget _responsiveGrid(int cols, List<Widget> items) {
    final rows = <Widget>[];
    for (var i = 0; i < items.length; i += cols) {
      final slice = items.sublist(i, (i + cols).clamp(0, items.length));
      rows.add(
        Padding(
          padding: EdgeInsets.only(bottom: i + cols < items.length ? 4 : 0),
          child: Row(
            children: [
              for (var j = 0; j < cols; j++) ...[
                if (j > 0) const SizedBox(width: 10),
                Expanded(child: j < slice.length ? slice[j] : const SizedBox.shrink()),
              ],
            ],
          ),
        ),
      );
    }
    return Column(children: rows);
  }

  Widget _labeledField(String label, Widget field, {double labelWidth = 74}) {
    return Row(
      children: [
        SizedBox(
          width: labelWidth,
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: PharmacyTheme.labelStyle,
          ),
        ),
        const SizedBox(width: 4),
        Expanded(child: field),
      ],
    );
  }

  Widget _textBox(
    TextEditingController ctrl, {
    bool readOnly = false,
    bool isNumber = false,
    String? hint,
    TextAlign align = TextAlign.right,
    ValueChanged<String>? onChanged,
  }) {
    return SizedBox(
      height: 24,
      child: TextField(
        controller: ctrl,
        readOnly: readOnly,
        textAlign: align,
        keyboardType: isNumber
            ? const TextInputType.numberWithOptions(decimal: true)
            : TextInputType.text,
        style: PharmacyTheme.cellStyle,
        cursorColor: PharmacyTheme.primary,
        onChanged: onChanged,
        decoration: PharmacyTheme.erpFieldDecoration(
          hint: hint,
          fillColor: readOnly ? PharmacyTheme.bgReadOnly : Colors.white,
          padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 3),
        ),
      ),
    );
  }

  Widget _readOnlyBox(String text, {bool accent = false}) {
    return Container(
      height: 24,
      padding: const EdgeInsets.symmetric(horizontal: 6),
      alignment: Alignment.centerRight,
      decoration: BoxDecoration(
        color: PharmacyTheme.bgReadOnly,
        borderRadius: BorderRadius.circular(2),
        border: Border.all(color: PharmacyTheme.borderInner),
      ),
      child: Text(
        text,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: 10.5,
          fontWeight: FontWeight.w700,
          color: accent ? PharmacyTheme.primary : PharmacyTheme.textDark,
          fontFeatures: PharmacyTheme.tabular,
        ),
      ),
    );
  }

  Widget _dropdownBox<T>({
    required T value,
    required List<DropdownMenuItem<T>> items,
    required ValueChanged<T?> onChanged,
    bool enabled = true,
  }) {
    return PharmacyDropdown<T>(
      value: value,
      items: items,
      onChanged: onChanged,
      enabled: enabled,
      height: 24,
      fontSize: 10.5,
      itemHeight: 30,
      extraMenuWidth: 48,
    );
  }

  Widget _buildExclusiveBarcodeSearch() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          height: 38,
          padding: const EdgeInsets.symmetric(horizontal: 4),
          decoration: BoxDecoration(
            color: _isViewingSaved ? PharmacyTheme.bgReadOnly : Colors.white,
            borderRadius: BorderRadius.circular(3),
            border: Border.all(color: PharmacyTheme.primary, width: 1.2),
          ),
          child: Row(
            children: [
              Material(
                color: _isViewingSaved
                    ? PharmacyTheme.borderInner
                    : PharmacyTheme.primary,
                borderRadius: BorderRadius.circular(2),
                child: InkWell(
                  key: const ValueKey('pharmacy_pos_scan_barcode'),
                  borderRadius: BorderRadius.circular(2),
                  onTap: _isViewingSaved ? null : _handleScanBarcode,
                  child: const SizedBox(
                    width: 42,
                    height: 32,
                    child: Center(
                      child: Icon(
                        Icons.qr_code_scanner,
                        size: 19,
                        color: Colors.white,
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 7),
              const Icon(Icons.search, size: 15, color: PharmacyTheme.textMuted),
              const SizedBox(width: 6),
              Expanded(
                child: TextField(
                  controller: _searchCtrl,
                  focusNode: _searchFocus,
                  enabled: !_isViewingSaved,
                  style: const TextStyle(fontSize: 11.5, color: PharmacyTheme.textDark),
                  cursorColor: PharmacyTheme.primary,
                  onChanged: _onSearchChanged,
                  onSubmitted: _onSearchSubmitted,
                  decoration: InputDecoration(
                    isDense: true,
                    filled: false,
                    fillColor: Colors.transparent,
                    border: InputBorder.none,
                    enabledBorder: InputBorder.none,
                    focusedBorder: InputBorder.none,
                    disabledBorder: InputBorder.none,
                    errorBorder: InputBorder.none,
                    focusedErrorBorder: InputBorder.none,
                    contentPadding: EdgeInsets.zero,
                    hintText: context.tr('امسح الباركود أو ابحث بالاسم التجاري / المادة الفعالة / رقم الصنف / التشغيلة ثم Enter...'),
                    hintStyle: const TextStyle(fontSize: 11, color: Color(0xFF6B849B)),
                  ),
                ),
              ),
              if (_searchCtrl.text.isNotEmpty)
                InkWell(
                  onTap: () {
                    setState(() {
                      _searchCtrl.clear();
                      _searchHits = [];
                      _searchOpen = false;
                    });
                    _focusSearch();
                  },
                  child: const Padding(
                    padding: EdgeInsets.all(2),
                    child: Icon(Icons.close, size: 15, color: PharmacyTheme.textMuted),
                  ),
                ),
            ],
          ),
        ),
        if (_searchOpen && _searchCtrl.text.trim().isNotEmpty)
          Container(
            margin: const EdgeInsets.only(top: 2),
            constraints: const BoxConstraints(maxHeight: 240),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(3),
              border: Border.all(color: const Color(0xFF8BAAC6)),
              boxShadow: const [
                BoxShadow(color: Color(0x1F0F3152), blurRadius: 8, offset: Offset(0, 3)),
              ],
            ),
            child: _searchHits.isEmpty
                ? Padding(
                    padding: const EdgeInsets.all(14),
                    child: Text(
                      'لا توجد أصناف دوائية مطابقة لعبارة «${_searchCtrl.text}».',
                      textAlign: TextAlign.center,
                      style: const TextStyle(fontSize: 11.5, color: PharmacyTheme.textMuted),
                    ),
                  )
                : SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: SingleChildScrollView(
                      child: SizedBox(
                        width: 820,
                        child: Column(
                          children: [
                            const Row(
                              children: [
                                PharmacyHeaderCell(text: 'رقم الصنف', width: 76),
                                PharmacyHeaderCell(text: 'الاسم التجاري / التركيز', width: 200),
                                PharmacyHeaderCell(text: 'المادة الفعالة', width: 130),
                                PharmacyHeaderCell(text: 'أقرب تشغيلة', width: 88, align: TextAlign.center),
                                PharmacyHeaderCell(text: 'الصلاحية', width: 96, align: TextAlign.center),
                                PharmacyHeaderCell(text: 'المتاح للبيع', width: 96),
                                PharmacyHeaderCell(text: 'سعر العلبة', width: 70, align: TextAlign.left),
                                PharmacyHeaderCell(text: 'بدائل', width: 64, align: TextAlign.center, showLeftBorder: false),
                              ],
                            ),
                            ..._searchHits.map((hit) {
                              final fefo = hit.fefoBatch;
                              final st = fefo != null ? classifyExpiry(fefo.expiryDate) : ExpiryStatus.expired;
                              final expColor = st == ExpiryStatus.expired
                                  ? PharmacyTheme.statusCritical
                                  : (st == ExpiryStatus.critical30 || st == ExpiryStatus.soon90)
                                      ? PharmacyTheme.statusWarning
                                      : PharmacyTheme.statusOk;
                              final subsCount = findScientificSubstitutes(_drugs, hit.drug.id).length;
                              return InkWell(
                                onTap: () => _addDrugToInvoice(
                                  hit.drug,
                                  hit.matchedUnit,
                                  explicitBatchId: fefo?.id,
                                ),
                                child: Container(
                                  height: 30,
                                  decoration: const BoxDecoration(
                                    border: Border(bottom: BorderSide(color: PharmacyTheme.borderCell)),
                                  ),
                                  child: Row(
                                    children: [
                                      _cellText(hit.drug.code, 76, color: PharmacyTheme.primary, bold: true),
                                      _cellText(
                                        '${hit.drug.tradeName} ${hit.drug.strength}',
                                        200,
                                        bold: true,
                                      ),
                                      _cellText(hit.drug.scientificName, 130, color: PharmacyTheme.textLabel),
                                      _cellText(fefo?.batchNo ?? '—', 88, align: TextAlign.center),
                                      _cellText(
                                        fefo != null ? fefo.expiryDate : 'نفد/منتهي',
                                        96,
                                        align: TextAlign.center,
                                        color: expColor,
                                        bold: true,
                                      ),
                                      _cellText(formatBrokenStock(hit.drug, hit.sellableBaseQty), 96),
                                      _cellText(formatMoney(hit.drug.sellPriceBox), 70, align: TextAlign.left, bold: true),
                                      Container(
                                        width: 64,
                                        alignment: Alignment.center,
                                        child: subsCount > 0
                                            ? InkWell(
                                                onTap: () => _openSubstitutesDialog(hit.drug),
                                                child: Text(
                                                  'بدائل ($subsCount)',
                                                  style: const TextStyle(
                                                    fontSize: 10,
                                                    fontWeight: FontWeight.w700,
                                                    color: PharmacyTheme.primary,
                                                  ),
                                                ),
                                              )
                                            : const Text('—', style: TextStyle(fontSize: 10, color: PharmacyTheme.textMuted)),
                                      ),
                                    ],
                                  ),
                                ),
                              );
                            }),
                          ],
                        ),
                      ),
                    ),
                  ),
          ),
      ],
    );
  }

  Widget _buildValidationBanner() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: PharmacyTheme.statusCriticalBg,
        borderRadius: BorderRadius.circular(3),
        border: Border.all(color: const Color(0xFFF5B7B7)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Row(
            children: [
              Icon(Icons.warning_amber_rounded, size: 15, color: PharmacyTheme.statusCriticalDark),
              SizedBox(width: 5),
              Text(
                'تعذّر حفظ الفاتورة قبل استكمال الضوابط التالية:',
                style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: PharmacyTheme.statusCriticalDark),
              ),
            ],
          ),
          const SizedBox(height: 3),
          ..._validationErrors.map(
            (e) => Text(
              '• $e',
              style: const TextStyle(fontSize: 10.5, color: PharmacyTheme.statusCriticalDark),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildInvoiceGrid() {
    const double totalGridWidth = 1138;
    return Container(
      decoration: PharmacyTheme.panelBox(color: Colors.white),
      child: Scrollbar(
        controller: _tableHScroll,
        thumbVisibility: true,
        child: SingleChildScrollView(
          controller: _tableHScroll,
          scrollDirection: Axis.horizontal,
          child: SizedBox(
            width: totalGridWidth,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // رأس الـ 15 عمود
                const Row(
                  children: [
                    PharmacyHeaderCell(text: 'م', width: 30, align: TextAlign.center),
                    PharmacyHeaderCell(text: 'الرمز', width: 64),
                    PharmacyHeaderCell(text: 'اسم الصنف (الفعالة / التركيز)', width: 204),
                    PharmacyHeaderCell(text: 'التشغيلة', width: 148),
                    PharmacyHeaderCell(text: 'الانتهاء', width: 96, align: TextAlign.center),
                    PharmacyHeaderCell(text: 'الوحدة', width: 62, align: TextAlign.center),
                    PharmacyHeaderCell(text: 'الشد', width: 36, align: TextAlign.center),
                    PharmacyHeaderCell(text: 'متاح', width: 40, align: TextAlign.center),
                    PharmacyHeaderCell(text: 'كمية', width: 48, align: TextAlign.center),
                    PharmacyHeaderCell(text: 'مجاني', width: 44, align: TextAlign.center),
                    PharmacyHeaderCell(text: 'السعر', width: 66, align: TextAlign.left),
                    PharmacyHeaderCell(text: 'الإجمالي', width: 72, align: TextAlign.left),
                    PharmacyHeaderCell(text: 'الرف', width: 44, align: TextAlign.center),
                    PharmacyHeaderCell(text: 'الجرعة / البيان', width: 132),
                    PharmacyHeaderCell(text: 'أدوات', width: 52, align: TextAlign.center, showLeftBorder: false),
                  ],
                ),
                if (_draft.lines.isEmpty)
                  Container(
                    color: PharmacyTheme.bgEmpty,
                    padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 30),
                    child: Column(
                      children: [
                        Text(
                          _drugs.isEmpty
                              ? 'دليل الأصناف فارغ حالياً — ابدأ بإضافة أول دواء أو مستلزم'
                              : 'الفاتورة فارغة — لا تُعرض الأصناف إلا بالبحث أو الباركود',
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                            color: PharmacyTheme.primary,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          _drugs.isEmpty
                              ? 'انتقل إلى تبويب «المخزون» لإضافة الأصناف والتشغيلات ثم عُد إلى نقطة البيع.'
                              : 'امسح باركود العلبة أو الشريط، أو ابحث بالاسم التجاري أو المادة الفعالة أو التشغيلة أعلاه لإدراج الدواء تلقائياً بأقرب صلاحية صالحة.',
                          textAlign: TextAlign.center,
                          style: const TextStyle(fontSize: 11, color: PharmacyTheme.textMuted),
                        ),
                        if (_drugs.isEmpty && widget.onOpenInventoryTab != null) ...[
                          const SizedBox(height: 10),
                          PharmacyToolButton(
                            icon: Icons.inventory_2_outlined,
                            label: 'الانتقال إلى المخزون لإضافة الأصناف',
                            bg: PharmacyTheme.primary,
                            fg: Colors.white,
                            border: PharmacyTheme.primaryDark,
                            onPressed: widget.onOpenInventoryTab,
                          ),
                        ],
                      ],
                    ),
                  )
                else
                  ...List.generate(_draft.lines.length, (i) {
                    final line = _draft.lines[i];
                    final drug = _findFirst(_drugs, (d) => d.id == line.drugId);
                    if (drug == null) return const SizedBox.shrink();
                    final drugBatches = sortBatchesFEFO(
                      _batches.where((b) => b.drugId == drug.id && b.baseUnitsQty > 0).toList(),
                    );
                    final selBatch = _findFirst(_batches, (b) => b.id == line.batchId);
                    final availInUnit = selBatch != null
                        ? fromBaseUnits(drug, selBatch.baseUnitsQty, line.unit)
                        : 0;
                    final expStatus = classifyExpiry(line.expiryDate);
                    final packFactor = packFactorForUnit(drug, line.unit);
                    final lineTotal = line.qty * line.unitPrice;
                    final hasSubs = findScientificSubstitutes(_drugs, drug.id).isNotEmpty;
                    final isActive = _activeLineId == line.lineId;

                    final rowBg = isActive
                        ? PharmacyTheme.bgRowActive
                        : expStatus == ExpiryStatus.expired
                            ? PharmacyTheme.statusCriticalBg
                            : expStatus == ExpiryStatus.critical30
                                ? PharmacyTheme.statusWarningBg
                                : i.isOdd
                                    ? PharmacyTheme.bgRowAlt
                                    : Colors.white;

                    final expColor = expStatus == ExpiryStatus.expired
                        ? PharmacyTheme.statusCritical
                        : (expStatus == ExpiryStatus.critical30 || expStatus == ExpiryStatus.soon90)
                            ? PharmacyTheme.statusWarning
                            : PharmacyTheme.statusOk;

                    final shortExp = expStatus == ExpiryStatus.expired
                        ? ' (منتهي)'
                        : expStatus == ExpiryStatus.critical30
                            ? ' (حرج)'
                            : expStatus == ExpiryStatus.soon90
                                ? ' (قريب)'
                                : '';

                    return InkWell(
                      onTap: () => setState(() => _activeLineId = line.lineId),
                      child: Container(
                        height: 29,
                        decoration: BoxDecoration(
                          color: rowBg,
                          border: const Border(bottom: BorderSide(color: PharmacyTheme.borderCell)),
                        ),
                        child: Row(
                          children: [
                            _cellText('${i + 1}', 30, align: TextAlign.center, color: const Color(0xFF3B5978), bold: true),
                            _cellText(drug.code, 64, color: PharmacyTheme.primary, bold: true),
                            Container(
                              width: 204,
                              padding: const EdgeInsets.symmetric(horizontal: 5),
                              alignment: Alignment.centerRight,
                              decoration: const BoxDecoration(
                                border: Border(left: BorderSide(color: PharmacyTheme.borderCell)),
                              ),
                              child: Text.rich(
                                TextSpan(
                                  children: [
                                    TextSpan(
                                      text: drug.tradeName,
                                      style: const TextStyle(fontWeight: FontWeight.w700, color: PharmacyTheme.textDark),
                                    ),
                                    TextSpan(
                                      text: '  ${drug.scientificName} · ${drug.strength}',
                                      style: const TextStyle(fontSize: 9.5, color: PharmacyTheme.textMuted),
                                    ),
                                  ],
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontSize: 10.5),
                              ),
                            ),
                            // اختيار التشغيلة
                            Container(
                              width: 148,
                              padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 3),
                              decoration: const BoxDecoration(
                                border: Border(left: BorderSide(color: PharmacyTheme.borderCell)),
                              ),
                              child: _dropdownBox<String>(
                                value: line.batchId,
                                enabled: !_isViewingSaved && drugBatches.isNotEmpty,
                                items: (drugBatches.isEmpty
                                        ? [
                                            PharmacyBatch(
                                              id: line.batchId,
                                              drugId: drug.id,
                                              batchNo: line.batchNo,
                                              expiryDate: line.expiryDate,
                                              baseUnitsQty: 0,
                                            )
                                          ]
                                        : drugBatches)
                                    .map((b) => DropdownMenuItem(
                                          value: b.id,
                                          child: Text(
                                            '${b.batchNo} (${b.expiryDate})',
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: const TextStyle(fontSize: 9.5, fontFeatures: PharmacyTheme.tabular),
                                          ),
                                        ))
                                    .toList(),
                                onChanged: (v) {
                                  if (v != null) _updateLine(line.lineId, batchId: v);
                                },
                              ),
                            ),
                            _cellText('${line.expiryDate}$shortExp', 96, align: TextAlign.center, color: expColor, bold: true),
                            // الوحدة
                            Container(
                              width: 62,
                              padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 3),
                              decoration: const BoxDecoration(
                                border: Border(left: BorderSide(color: PharmacyTheme.borderCell)),
                              ),
                              child: _dropdownBox<DrugUnitKind>(
                                value: line.unit,
                                enabled: !_isViewingSaved,
                                items: [
                                  DropdownMenuItem(value: DrugUnitKind.box, child: Text(drugUnitLabelAr(drug, DrugUnitKind.box), style: const TextStyle(fontSize: 10))),
                                  if (drug.stripsPerBox > 1)
                                    DropdownMenuItem(value: DrugUnitKind.strip, child: Text(drugUnitLabelAr(drug, DrugUnitKind.strip), style: const TextStyle(fontSize: 10))),
                                  if (drug.unitsPerStrip > 1)
                                    DropdownMenuItem(value: DrugUnitKind.unit, child: Text(drugUnitLabelAr(drug, DrugUnitKind.unit), style: const TextStyle(fontSize: 10))),
                                ],
                                onChanged: (v) {
                                  if (v != null) _updateLine(line.lineId, unit: v);
                                },
                              ),
                            ),
                            _cellText('$packFactor', 36, align: TextAlign.center, color: const Color(0xFF335270)),
                            _cellText('$availInUnit', 40, align: TextAlign.center, color: PharmacyTheme.primary, bold: true),
                            _inlineNumCell(
                              cellKey: 'qty-${line.lineId}',
                              width: 48,
                              value: line.qty.toStringAsFixed(line.qty == line.qty.truncateToDouble() ? 0 : 1),
                              enabled: !_isViewingSaved,
                              bold: true,
                              borderColor: PharmacyTheme.borderOuter,
                              onChanged: (v) => _updateLine(
                                line.lineId,
                                qty: (double.tryParse(v) ?? 0).clamp(0.0, 999999.0),
                              ),
                            ),
                            _inlineNumCell(
                              cellKey: 'bonus-${line.lineId}',
                              width: 44,
                              value: line.bonusQty.toStringAsFixed(line.bonusQty == line.bonusQty.truncateToDouble() ? 0 : 1),
                              enabled: !_isViewingSaved,
                              onChanged: (v) => _updateLine(
                                line.lineId,
                                bonusQty: (double.tryParse(v) ?? 0).clamp(0.0, 999999.0),
                              ),
                            ),
                            _inlineNumCell(
                              cellKey: 'price-${line.lineId}',
                              width: 66,
                              value: line.unitPrice.toStringAsFixed(2),
                              enabled: !_isViewingSaved && !widget.lockPrices,
                              align: TextAlign.left,
                              onChanged: (v) => _updateLine(
                                line.lineId,
                                unitPrice: (double.tryParse(v) ?? 0).clamp(0.0, 9999999.0),
                              ),
                            ),
                            _cellText(formatMoney(lineTotal), 72, align: TextAlign.left, bold: true),
                            _cellText(drug.shelfLocation, 44, align: TextAlign.center, color: const Color(0xFF335270)),
                            Container(
                              width: 132,
                              padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 3),
                              decoration: const BoxDecoration(
                                border: Border(left: BorderSide(color: PharmacyTheme.borderCell)),
                              ),
                              child: TextFormField(
                                key: ValueKey('note-${line.lineId}'),
                                initialValue: line.note,
                                enabled: !_isViewingSaved,
                                style: const TextStyle(fontSize: 10),
                                onChanged: (v) => _updateLine(line.lineId, note: v),
                                decoration: PharmacyTheme.erpFieldDecoration(
                                  borderColor: PharmacyTheme.borderCell,
                                  padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                                ),
                              ),
                            ),
                            SizedBox(
                              width: 52,
                              child: Row(
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: [
                                  if (hasSubs)
                                    InkWell(
                                      onTap: () => _openSubstitutesDialog(drug),
                                      child: const Padding(
                                        padding: EdgeInsets.all(2),
                                        child: Icon(Icons.swap_horiz, size: 14, color: PharmacyTheme.primary),
                                      ),
                                    ),
                                  InkWell(
                                    onTap: _isViewingSaved ? null : () => _removeLine(line.lineId),
                                    child: Padding(
                                      padding: const EdgeInsets.all(2),
                                      child: Icon(
                                        Icons.delete_outline,
                                        size: 14,
                                        color: _isViewingSaved
                                            ? PharmacyTheme.borderOuter
                                            : PharmacyTheme.statusCritical,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  }),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _cellText(
    String text,
    double width, {
    TextAlign align = TextAlign.right,
    Color? color,
    bool bold = false,
  }) {
    return Container(
      width: width,
      height: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 5),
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
          fontSize: 10.5,
          fontWeight: bold ? FontWeight.w700 : FontWeight.w500,
          color: color ?? PharmacyTheme.textDark,
          fontFeatures: PharmacyTheme.tabular,
        ),
      ),
    );
  }

  Widget _inlineNumCell({
    required String cellKey,
    required double width,
    required String value,
    required bool enabled,
    required ValueChanged<String> onChanged,
    TextAlign align = TextAlign.center,
    bool bold = false,
    Color borderColor = const Color(0xFFC3D4E4),
  }) {
    return _InlineNumberCell(
      key: ValueKey('num-$cellKey'),
      width: width,
      value: value,
      enabled: enabled,
      onChanged: onChanged,
      align: align,
      bold: bold,
      borderColor: borderColor,
    );
  }

  Widget _buildTotalsFooterPanel(InvoiceTotals totals) {
    return Container(
      padding: const EdgeInsets.all(8),
      decoration: PharmacyTheme.innerBox(color: PharmacyTheme.bgPanel),
      child: LayoutBuilder(
        builder: (_, constraints) {
          final wide = constraints.maxWidth >= 720;
          final leftDetails = Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _labeledField(
                'البيان',
                _textBox(
                  _statementCtrl,
                  readOnly: _isViewingSaved,
                  onChanged: (v) => _draft = _draft.copyWith(statement: v),
                ),
                labelWidth: 60,
              ),
              const SizedBox(height: 4),
              Row(
                children: [
                  Expanded(
                    child: _labeledField(
                      'الصيدلي',
                      _textBox(
                        _pharmacistCtrl,
                        readOnly: _isViewingSaved,
                        onChanged: (v) => _draft = _draft.copyWith(pharmacistName: v),
                      ),
                      labelWidth: 60,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: _labeledField(
                      'المرجع',
                      _textBox(
                        _refNoCtrl,
                        readOnly: _isViewingSaved,
                        onChanged: (v) => _draft = _draft.copyWith(referenceNo: v),
                      ),
                      labelWidth: 50,
                    ),
                  ),
                ],
              ),
              if (_draft.paymentMethod == 'مختلط') ...[
                const SizedBox(height: 5),
                Builder(
                  builder: (_) {
                    final sp = _draft.paymentSplit ?? const PaymentSplit();
                    final splitSum = roundMoney(sp.cash + sp.transfer + sp.credit);
                    final diff = roundMoney(totals.patientPayable - splitSum);
                    final balanced = diff.abs() <= 0.01;
                    return Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
                      decoration: PharmacyTheme.innerBox(
                        color: balanced ? Colors.white : PharmacyTheme.statusWarningBg,
                      ),
                      child: Wrap(
                        spacing: 10,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          const Text(
                            'توزيع الدفع:',
                            style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: PharmacyTheme.primary),
                          ),
                          _splitField('نقد', _splitCashCtrl, (v) {
                            final cur = _draft.paymentSplit ?? const PaymentSplit();
                            setState(() => _draft = _draft.copyWith(
                                  paymentSplit: PaymentSplit(cash: v, transfer: cur.transfer, credit: cur.credit),
                                ));
                          }),
                          _splitField('تحويل', _splitTransferCtrl, (v) {
                            final cur = _draft.paymentSplit ?? const PaymentSplit();
                            setState(() => _draft = _draft.copyWith(
                                  paymentSplit: PaymentSplit(cash: cur.cash, transfer: v, credit: cur.credit),
                                ));
                          }),
                          _splitField('آجل', _splitCreditCtrl, (v) {
                            final cur = _draft.paymentSplit ?? const PaymentSplit();
                            setState(() => _draft = _draft.copyWith(
                                  paymentSplit: PaymentSplit(cash: cur.cash, transfer: cur.transfer, credit: v),
                                ));
                          }),
                          Text(
                            balanced
                                ? '✓ متوازن (${formatMoney(splitSum)})'
                                : diff > 0
                                    ? 'المتبقي للتوزيع: ${formatMoney(diff)}'
                                    : 'فائض بالتوزيع: ${formatMoney(-diff)}',
                            style: TextStyle(
                              fontSize: 10.5,
                              fontWeight: FontWeight.w700,
                              color: balanced ? PharmacyTheme.saveGreen : PharmacyTheme.statusCriticalDark,
                              fontFeatures: PharmacyTheme.tabular,
                            ),
                          ),
                        ],
                      ),
                    );
                  },
                ),
              ],
              const SizedBox(height: 6),
              Wrap(
                spacing: 14,
                children: [
                  Text('عدد الأصناف: ${totals.lineCount}', style: PharmacyTheme.labelStyle.copyWith(fontFeatures: PharmacyTheme.tabular)),
                  Text('المجانية: ${totals.totalBonusUnits.toStringAsFixed(0)}', style: PharmacyTheme.labelStyle.copyWith(fontFeatures: PharmacyTheme.tabular)),
                  if (_draft.linkedInvoiceNo.isNotEmpty)
                    Text('مرتبطة بـ: ${_draft.linkedInvoiceNo}', style: PharmacyTheme.labelStyle.copyWith(color: PharmacyTheme.statusCriticalDark)),
                  if (_draft.prescriptionNo.isNotEmpty)
                    Text('الوصفة: ${_draft.prescriptionNo}', style: PharmacyTheme.labelStyle.copyWith(color: PharmacyTheme.primary)),
                ],
              ),
            ],
          );

          final rightTotals = SizedBox(
            width: wide ? 292 : double.infinity,
            child: Column(
              children: [
                _totalRow('الإجمالي', _readOnlyNumBox(formatMoney(totals.subtotal))),
                const SizedBox(height: 4),
                _totalRow(
                  'الخصم / %',
                  SizedBox(
                    width: 120,
                    child: Row(
                      children: [
                        SizedBox(
                          width: 44,
                          child: _textBox(
                            _discountPctCtrl,
                            readOnly: _isViewingSaved,
                            isNumber: true,
                            align: TextAlign.left,
                            onChanged: (v) {
                              if (_syncingDiscount) return;
                              final pct = (double.tryParse(v) ?? 0).clamp(0.0, 100.0);
                              setState(() {
                                _draft = _draft.copyWith(discountPercent: pct);
                                _syncDiscountAmountFromPercent();
                              });
                            },
                          ),
                        ),
                        const SizedBox(width: 4),
                        Expanded(
                          child: _textBox(
                            _discountAmtCtrl,
                            readOnly: _isViewingSaved,
                            isNumber: true,
                            align: TextAlign.left,
                            onChanged: (v) {
                              if (_syncingDiscount) return;
                              _syncingDiscount = true;
                              final amt = double.tryParse(v) ?? 0;
                              final pct = discountPercentFromAmount(totals.subtotal, amt);
                              setState(() {
                                _draft = _draft.copyWith(discountPercent: pct);
                                _discountPctCtrl.text = pct.toStringAsFixed(2);
                              });
                              _syncingDiscount = false;
                            },
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 4),
                _totalRow(
                  'أعباء إضافية',
                  SizedBox(
                    width: 120,
                    child: _textBox(
                      _extraFeesCtrl,
                      readOnly: _isViewingSaved,
                      isNumber: true,
                      align: TextAlign.left,
                      onChanged: (v) {
                        final fees = (double.tryParse(v) ?? 0).clamp(0.0, 9999999.0);
                        setState(() => _draft = _draft.copyWith(extraFees: fees));
                      },
                    ),
                  ),
                ),
                if (_draft.invoiceType == InvoiceType.insurance) ...[
                  const SizedBox(height: 4),
                  _totalRow(
                    'تحمّل التأمين (${_draft.insurancePercent.toStringAsFixed(0)}%)',
                    Container(
                      width: 120,
                      height: 24,
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                      alignment: Alignment.centerLeft,
                      decoration: BoxDecoration(
                        color: const Color(0xFFE3EFFA),
                        borderRadius: BorderRadius.circular(2),
                        border: Border.all(color: PharmacyTheme.borderOuter),
                      ),
                      child: Text(
                        formatMoney(totals.insuranceShare),
                        style: const TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                          color: PharmacyTheme.primary,
                          fontFeatures: PharmacyTheme.tabular,
                        ),
                      ),
                    ),
                  ),
                ],
                const SizedBox(height: 5),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      _draft.invoiceType == InvoiceType.insurance
                          ? 'الصافي على المريض'
                          : 'الصافي المستحق',
                      style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: PharmacyTheme.primaryDark,
                      ),
                    ),
                    Container(
                      width: 120,
                      height: 28,
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      alignment: Alignment.centerLeft,
                      decoration: BoxDecoration(
                        color: PharmacyTheme.primary,
                        borderRadius: BorderRadius.circular(2),
                      ),
                      child: Text(
                        formatMoney(totals.patientPayable),
                        style: const TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w700,
                          color: Colors.white,
                          fontFeatures: PharmacyTheme.tabular,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          );

          if (wide) {
            return Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(child: leftDetails),
                Container(
                  width: 1,
                  height: 112,
                  margin: const EdgeInsets.symmetric(horizontal: 10),
                  color: PharmacyTheme.borderInner,
                ),
                rightTotals,
              ],
            );
          }
          return Column(
            children: [
              leftDetails,
              const Divider(height: 14, color: PharmacyTheme.borderInner),
              rightTotals,
            ],
          );
        },
      ),
    );
  }

  Widget _splitField(String label, TextEditingController ctrl, ValueChanged<double> onVal) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text('$label:', style: const TextStyle(fontSize: 10.5, fontWeight: FontWeight.w600)),
        const SizedBox(width: 4),
        SizedBox(
          width: 72,
          child: _textBox(
            ctrl,
            readOnly: _isViewingSaved,
            isNumber: true,
            align: TextAlign.left,
            onChanged: (v) => onVal((double.tryParse(v) ?? 0).clamp(0.0, 99999999.0)),
          ),
        ),
      ],
    );
  }

  Widget _totalRow(String label, Widget value) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Text(label, style: PharmacyTheme.labelStyle),
        value,
      ],
    );
  }

  Widget _readOnlyNumBox(String text) {
    return Container(
      width: 120,
      height: 24,
      padding: const EdgeInsets.symmetric(horizontal: 6),
      alignment: Alignment.centerLeft,
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(2),
        border: Border.all(color: PharmacyTheme.borderInner),
      ),
      child: Text(
        text,
        style: const TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w700,
          color: PharmacyTheme.textDark,
          fontFeatures: PharmacyTheme.tabular,
        ),
      ),
    );
  }

  Widget _buildAuditStrip() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: PharmacyTheme.innerBox(color: PharmacyTheme.bgToolbar),
      child: Wrap(
        spacing: 14,
        runSpacing: 2,
        alignment: WrapAlignment.spaceBetween,
        children: [
          Wrap(
            spacing: 14,
            children: [
              if (!widget.isLocalStandalone)
                Text('المستخدم: ${_draft.pharmacistName}', style: _auditStyle),
              if (MediaQuery.of(context).size.width >= 900)
                Text('الوقت: ${_draft.updatedAt}', style: _auditStyle),
              if (_draft.printCount > 0 || MediaQuery.of(context).size.width >= 900)
                Text('الطباعات: ${_draft.printCount}', style: _auditStyle),
            ],
          ),

        ],
      ),
    );
  }

  TextStyle get _auditStyle => const TextStyle(
        fontSize: 10,
        color: Color(0xFF335270),
        fontFeatures: PharmacyTheme.tabular,
      );
}

/// خلية إدخال رقمي مستقرة لا تفقد التركيز عند كل ضغطة مفتاح.
class _InlineNumberCell extends StatefulWidget {
  final double width;
  final String value;
  final bool enabled;
  final ValueChanged<String> onChanged;
  final TextAlign align;
  final bool bold;
  final Color borderColor;

  const _InlineNumberCell({
    super.key,
    required this.width,
    required this.value,
    required this.enabled,
    required this.onChanged,
    this.align = TextAlign.center,
    this.bold = false,
    this.borderColor = const Color(0xFFC3D4E4),
  });

  @override
  State<_InlineNumberCell> createState() => _InlineNumberCellState();
}

class _InlineNumberCellState extends State<_InlineNumberCell> {
  late final TextEditingController _ctrl;
  late final FocusNode _focus;

  @override
  void initState() {
    super.initState();
    _ctrl = TextEditingController(text: widget.value);
    _focus = FocusNode()..addListener(_onFocusChanged);
  }

  void _onFocusChanged() {
    if (!_focus.hasFocus && _ctrl.text != widget.value) {
      _ctrl.text = widget.value;
    }
  }

  @override
  void didUpdateWidget(covariant _InlineNumberCell oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!_focus.hasFocus && widget.value != _ctrl.text) {
      _ctrl.text = widget.value;
    }
  }

  @override
  void dispose() {
    _focus.removeListener(_onFocusChanged);
    _focus.dispose();
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      width: widget.width,
      padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 3),
      decoration: const BoxDecoration(
        border: Border(left: BorderSide(color: PharmacyTheme.borderCell)),
      ),
      child: TextField(
        controller: _ctrl,
        focusNode: _focus,
        enabled: widget.enabled,
        textAlign: widget.align,
        keyboardType: const TextInputType.numberWithOptions(decimal: true),
        cursorColor: PharmacyTheme.primary,
        style: TextStyle(
          fontSize: 10.5,
          fontWeight: widget.bold ? FontWeight.w700 : FontWeight.w600,
          color: PharmacyTheme.textDark,
          fontFeatures: PharmacyTheme.tabular,
        ),
        onSubmitted: widget.onChanged,
        onChanged: widget.onChanged,
        decoration: PharmacyTheme.erpFieldDecoration(
          borderColor: widget.borderColor,
          fillColor: widget.enabled ? Colors.white : const Color(0xFFF2F6FA),
          padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 2),
        ),
      ),
    );
  }
}
