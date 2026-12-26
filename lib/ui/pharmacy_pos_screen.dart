// شاشة نقطة البيع الجدولية للصيدليات (Pharmacy POS Screen)
// تصميم جدولي احترافي يعتمد على الباركود والبحث المباشر دون شبكة كروت

import 'package:flutter/material.dart';

import '../core/pharmacy_rules.dart';
import '../core/rbac.dart';
import '../data/pharmacy_repository.dart';
import 'pharmacy_theme.dart';

class PharmacyPosScreen extends StatefulWidget {
  final PharmacyRepository repository;
  final EffectivePermissions permissions;
  final String currentPharmacist;

  const PharmacyPosScreen({
    super.key,
    required this.repository,
    required this.permissions,
    required this.currentPharmacist,
  });

  @override
  State<PharmacyPosScreen> createState() => _PharmacyPosScreenState();
}

class _PharmacyPosScreenState extends State<PharmacyPosScreen> {
  final TextEditingController _barcodeCtrl = TextEditingController();
  final FocusNode _barcodeFocus = FocusNode();

  List<PharmacyDrug> _drugs = [];
  List<PharmacyBatch> _batches = [];
  bool _loading = true;

  // حالة الفاتورة الحالية
  InvoiceType _invoiceType = InvoiceType.cash;
  String _paymentMethod = 'نقد';
  final TextEditingController _customerNameCtrl = TextEditingController(text: 'عميل نقدي');
  final TextEditingController _customerPhoneCtrl = TextEditingController();
  final TextEditingController _doctorNameCtrl = TextEditingController();
  final TextEditingController _prescriptionNoCtrl = TextEditingController();
  final TextEditingController _insuranceCompanyCtrl = TextEditingController();
  double _insurancePercent = 0.0;
  double _discountPercent = 0.0;
  final TextEditingController _discountPercentCtrl = TextEditingController(text: '0');
  final TextEditingController _extraFeesCtrl = TextEditingController(text: '0');

  // الدفع المختلط
  final TextEditingController _splitCashCtrl = TextEditingController(text: '0');
  final TextEditingController _splitTransferCtrl = TextEditingController(text: '0');
  final TextEditingController _splitCreditCtrl = TextEditingController(text: '0');

  // بنود الفاتورة
  final List<PharmacyInvoiceLine> _lines = [];

  @override
  void initState() {
    super.initState();
    _loadCatalog();
  }

  @override
  void dispose() {
    _barcodeCtrl.dispose();
    _barcodeFocus.dispose();
    _customerNameCtrl.dispose();
    _customerPhoneCtrl.dispose();
    _doctorNameCtrl.dispose();
    _prescriptionNoCtrl.dispose();
    _insuranceCompanyCtrl.dispose();
    _discountPercentCtrl.dispose();
    _extraFeesCtrl.dispose();
    _splitCashCtrl.dispose();
    _splitTransferCtrl.dispose();
    _splitCreditCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadCatalog() async {
    setState(() => _loading = true);
    try {
      await widget.repository.seedInitialDataIfEmpty();
      final drugs = await widget.repository.getDrugs(
        isAdmin: widget.permissions.isAdmin,
        permissions: widget.permissions,
      );
      final batches = await widget.repository.getBatches(
        isAdmin: widget.permissions.isAdmin,
        permissions: widget.permissions,
      );
      if (!mounted) return;
      setState(() {
        _drugs = drugs;
        _batches = batches;
        _loading = false;
      });
    } catch (e) {
      if (mounted) {
        setState(() => _loading = false);
        _showSnack('خطأ في تحميل بيانات الصيدلية: $e', isError: true);
      }
    }
  }

  void _showSnack(String message, {bool isError = false}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message, style: const TextStyle(fontFamily: 'Cairo')),
        backgroundColor: isError ? Colors.red.shade700 : PharmacyTheme.primary,
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // البحث وإضافة الأصناف عبر الباركود أو القائمة
  // ---------------------------------------------------------------------------

  void _onBarcodeSubmitted(String code) {
    final query = code.trim();
    if (query.isEmpty) return;

    final hits = searchPharmacyDrugs(_drugs, _batches, query);
    if (hits.isNotEmpty) {
      final hit = hits.first;
      _addLine(hit.drug, hit.matchedUnit, batchOverride: hit.fefoBatch);
      _barcodeCtrl.clear();
      _barcodeFocus.requestFocus();
    } else {
      _showSnack('لم يتم العثور على دواء بالباركود: $query', isError: true);
    }
  }

  void _addLine(PharmacyDrug drug, DrugUnitKind unit, {PharmacyBatch? batchOverride}) {
    final fefoBatch = batchOverride ?? pickFefoBatchForSale(_batches, drug.id);
    if (fefoBatch == null) {
      _showSnack('لا توجد تشغيلة صالحة ومتاحة من ${drug.tradeName}', isError: true);
      return;
    }

    final unitPrice = priceForUnit(drug, unit);

    setState(() {
      // فحص إذا كان الصنف والتشغيلة والوحدة موجودة مسبقاً
      final idx = _lines.indexWhere(
        (l) => l.drugId == drug.id && l.batchId == fefoBatch.id && l.unit == unit,
      );

      if (idx >= 0) {
        final old = _lines[idx];
        _lines[idx] = PharmacyInvoiceLine(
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
      } else {
        _lines.add(PharmacyInvoiceLine(
          lineId: '${DateTime.now().millisecondsSinceEpoch}_${_lines.length}',
          drugId: drug.id,
          batchId: fefoBatch.id,
          batchNo: fefoBatch.batchNo,
          expiryDate: fefoBatch.expiryDate,
          unit: unit,
          qty: 1,
          bonusQty: 0,
          unitPrice: unitPrice,
          note: '',
        ));
      }
    });
  }

  void _updateLineQty(int index, double newQty) {
    if (index < 0 || index >= _lines.length) return;
    setState(() {
      final old = _lines[index];
      _lines[index] = PharmacyInvoiceLine(
        lineId: old.lineId,
        drugId: old.drugId,
        batchId: old.batchId,
        batchNo: old.batchNo,
        expiryDate: old.expiryDate,
        unit: old.unit,
        qty: newQty,
        bonusQty: old.bonusQty,
        unitPrice: old.unitPrice,
        note: old.note,
      );
    });
  }

  void _updateLineUnit(int index, DrugUnitKind newUnit) {
    if (index < 0 || index >= _lines.length) return;
    final line = _lines[index];
    final matches = _drugs.where((d) => d.id == line.drugId);
    if (matches.isEmpty) return;
    final drug = matches.first;
    final newPrice = priceForUnit(drug, newUnit);

    setState(() {
      _lines[index] = PharmacyInvoiceLine(
        lineId: line.lineId,
        drugId: line.drugId,
        batchId: line.batchId,
        batchNo: line.batchNo,
        expiryDate: line.expiryDate,
        unit: newUnit,
        qty: line.qty,
        bonusQty: line.bonusQty,
        unitPrice: newPrice,
        note: line.note,
      );
    });
  }

  void _removeLine(int index) {
    if (index < 0 || index >= _lines.length) return;
    setState(() {
      _lines.removeAt(index);
    });
  }

  // ---------------------------------------------------------------------------
  // الحسابات والترحيل
  // ---------------------------------------------------------------------------

  InvoiceTotals get _totals {
    final extraFees = double.tryParse(_extraFeesCtrl.text.trim()) ?? 0.0;
    return calculateInvoiceTotals(
      _lines,
      _discountPercent,
      extraFees,
      _invoiceType,
      _insurancePercent,
    );
  }

  Future<void> _postInvoice() async {
    if (_lines.isEmpty) {
      _showSnack('يرجى إضافة صنف واحد على الأقل للفاتورة.', isError: true);
      return;
    }

    final invoiceNo = 'PH-${DateTime.now().millisecondsSinceEpoch.toString().substring(5)}';
    final nowIso = DateTime.now().toIso8601String();

    PaymentSplit? split;
    if (_paymentMethod == 'مختلط') {
      split = PaymentSplit(
        cash: double.tryParse(_splitCashCtrl.text.trim()) ?? 0.0,
        transfer: double.tryParse(_splitTransferCtrl.text.trim()) ?? 0.0,
        credit: double.tryParse(_splitCreditCtrl.text.trim()) ?? 0.0,
      );
    }

    final invoice = PharmacyInvoice(
      id: '',
      invoiceNo: invoiceNo,
      date: todayIso(),
      branchName: 'الفرع الرئيسي',
      warehouseName: 'مستودع الصيدلية',
      cashboxCode: '101',
      cashboxName: 'صندوق المبيعات',
      paymentMethod: _paymentMethod,
      invoiceType: _invoiceType,
      currency: 'YER',
      exchangeRate: 1.0,
      customerName: _customerNameCtrl.text.trim().isEmpty ? 'عميل نقدي' : _customerNameCtrl.text.trim(),
      customerPhone: _customerPhoneCtrl.text.trim(),
      doctorName: _doctorNameCtrl.text.trim(),
      prescriptionNo: _prescriptionNoCtrl.text.trim(),
      insuranceCompany: _insuranceCompanyCtrl.text.trim(),
      insurancePercent: _insurancePercent,
      discountPercent: _discountPercent,
      extraFees: double.tryParse(_extraFeesCtrl.text.trim()) ?? 0.0,
      paymentSplit: split,
      pharmacistName: widget.currentPharmacist,
      enteredAt: nowIso,
      updatedAt: nowIso,
      lines: List.from(_lines),
    );

    try {
      await widget.repository.postInvoice(
        invoice,
        permissions: widget.permissions,
      );

      if (!mounted) return;
      _showSnack('تم ترحيل الفاتورة $invoiceNo بنجاح!');
      _resetInvoice();
      _loadCatalog(); // تحديث أرصدة التشغيلات
    } catch (e) {
      if (!mounted) return;
      _showSnack(
        e.toString().replaceAll('Exception:', '').replaceAll('StateError:', '').trim(),
        isError: true,
      );
    }
  }

  void _resetInvoice() {
    setState(() {
      _lines.clear();
      _invoiceType = InvoiceType.cash;
      _paymentMethod = 'نقد';
      _customerNameCtrl.text = 'عميل نقدي';
      _customerPhoneCtrl.clear();
      _doctorNameCtrl.clear();
      _prescriptionNoCtrl.clear();
      _insuranceCompanyCtrl.clear();
      _insurancePercent = 0.0;
      _discountPercent = 0.0;
      _discountPercentCtrl.text = '0';
      _extraFeesCtrl.text = '0';
      _splitCashCtrl.text = '0';
      _splitTransferCtrl.text = '0';
      _splitCreditCtrl.text = '0';
    });
    _barcodeFocus.requestFocus();
  }

  // ---------------------------------------------------------------------------
  // واجهة العرض
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }

    final totals = _totals;

    return Directionality(
      textDirection: TextDirection.rtl,
      child: Scaffold(
        backgroundColor: PharmacyTheme.bgCanvas,
        body: Row(
          children: [
            // القسم الرئيسي الأيمن (الجدول والبحث)
            Expanded(
              flex: 7,
              child: Padding(
                padding: const EdgeInsets.all(12.0),
                child: Column(
                  children: [
                    _buildTopSearchBar(),
                    const SizedBox(height: 10),
                    _buildPatientInfoHeader(),
                    const SizedBox(height: 10),
                    Expanded(child: _buildLinesTable()),
                  ],
                ),
              ),
            ),

            // القسم الجانبي الأيسر (ملخص المبالغ والدفع)
            Container(
              width: 340,
              decoration: const BoxDecoration(
                color: Colors.white,
                border: Border(right: BorderSide(color: PharmacyTheme.borderSubtle)),
              ),
              padding: const EdgeInsets.all(14.0),
              child: _buildFinancialSidebar(totals),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildTopSearchBar() {
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: PharmacyTheme.compactCardDecoration,
      child: Row(
        children: [
          // حقل الباركود السريع
          Expanded(
            flex: 4,
            child: TextField(
              controller: _barcodeCtrl,
              focusNode: _barcodeFocus,
              onSubmitted: _onBarcodeSubmitted,
              style: const TextStyle(fontSize: 13, fontFamily: 'Cairo'),
              decoration: PharmacyTheme.compactInput(
                'مسح الباركود (علبة / شريط) ثم Enter...',
                prefixIcon: const Icon(Icons.qr_code_scanner, color: PharmacyTheme.primary, size: 20),
              ),
            ),
          ),
          const SizedBox(width: 10),
          // حقل البحث اليدوي والاسم
          Expanded(
            flex: 6,
            child: Autocomplete<DrugSearchHit>(
              optionsBuilder: (textEditingValue) {
                if (textEditingValue.text.isEmpty) return const [];
                return searchPharmacyDrugs(_drugs, _batches, textEditingValue.text);
              },
              displayStringForOption: (option) =>
                  '${option.drug.tradeName} - ${option.drug.scientificName} (${formatBrokenStock(option.drug, option.sellableBaseQty)})',
              onSelected: (hit) {
                _addLine(hit.drug, hit.matchedUnit, batchOverride: hit.fefoBatch);
                _barcodeFocus.requestFocus();
              },
              fieldViewBuilder: (context, controller, focusNode, onFieldSubmitted) {
                return TextField(
                  controller: controller,
                  focusNode: focusNode,
                  style: const TextStyle(fontSize: 13, fontFamily: 'Cairo'),
                  decoration: PharmacyTheme.compactInput(
                    'بحث سريع بالاسم التجاري، المادة الفعالة، أو التشغيلة...',
                    prefixIcon: const Icon(Icons.search, color: PharmacyTheme.primary, size: 20),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPatientInfoHeader() {
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: PharmacyTheme.compactCardDecoration,
      child: Row(
        children: [
          // نوع الفاتورة
          DropdownButton<InvoiceType>(
            value: _invoiceType,
            isDense: true,
            style: const TextStyle(fontFamily: 'Cairo', color: PharmacyTheme.primaryDark, fontWeight: FontWeight.bold),
            items: InvoiceType.values
                .map((t) => DropdownMenuItem(value: t, child: Text(invoiceTypeLabelAr(t))))
                .toList(),
            onChanged: (v) {
              if (v != null) {
                setState(() => _invoiceType = v);
              }
            },
          ),
          const SizedBox(width: 12),
          // اسم العميل/المريض
          Expanded(
            child: TextField(
              controller: _customerNameCtrl,
              style: const TextStyle(fontSize: 12, fontFamily: 'Cairo'),
              decoration: PharmacyTheme.compactInput('اسم المريض / العميل'),
            ),
          ),
          const SizedBox(width: 8),
          // إذا كان تأمين طبي
          if (_invoiceType == InvoiceType.insurance) ...[
            Expanded(
              child: TextField(
                controller: _insuranceCompanyCtrl,
                style: const TextStyle(fontSize: 12, fontFamily: 'Cairo'),
                decoration: PharmacyTheme.compactInput('شركة التأمين'),
              ),
            ),
            const SizedBox(width: 8),
            SizedBox(
              width: 85,
              child: TextField(
                keyboardType: TextInputType.number,
                style: const TextStyle(fontSize: 12, fontFamily: 'Cairo'),
                decoration: PharmacyTheme.compactInput('التأمين %'),
                onChanged: (v) {
                  setState(() => _insurancePercent = double.tryParse(v) ?? 0.0);
                },
              ),
            ),
            const SizedBox(width: 8),
          ],
          // رقم الوصفة
          SizedBox(
            width: 110,
            child: TextField(
              controller: _prescriptionNoCtrl,
              style: const TextStyle(fontSize: 12, fontFamily: 'Cairo'),
              decoration: PharmacyTheme.compactInput('رقم الوصفة'),
            ),
          ),
          const SizedBox(width: 8),
          // الطبيب
          SizedBox(
            width: 110,
            child: TextField(
              controller: _doctorNameCtrl,
              style: const TextStyle(fontSize: 12, fontFamily: 'Cairo'),
              decoration: PharmacyTheme.compactInput('الطبيب المعالج'),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildLinesTable() {
    if (_lines.isEmpty) {
      return Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.medication_outlined, size: 64, color: Colors.grey.shade300),
            const SizedBox(height: 12),
            Text('الفاتورة فارغة — امسح الباركود أو ابحث لإضافة الأدوية', style: PharmacyTheme.subtextStyle),
          ],
        ),
      );
    }

    return Container(
      decoration: PharmacyTheme.compactCardDecoration,
      child: Column(
        children: [
          // ترويسة الجدول
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            color: PharmacyTheme.primaryLight,
            child: Row(
              children: [
                const SizedBox(width: 30, child: Text('#', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12, fontFamily: 'Cairo'))),
                const Expanded(flex: 3, child: Text('اسم الدواء والشكل', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12, fontFamily: 'Cairo'))),
                const Expanded(flex: 2, child: Text('التشغيلة والصلاحية', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12, fontFamily: 'Cairo'))),
                const Expanded(flex: 2, child: Text('الوحدة', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12, fontFamily: 'Cairo'))),
                const Expanded(flex: 2, child: Text('الكمية', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12, fontFamily: 'Cairo'))),
                const Expanded(flex: 2, child: Text('السعر', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12, fontFamily: 'Cairo'))),
                const Expanded(flex: 2, child: Text('الإجمالي', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12, fontFamily: 'Cairo'))),
                const SizedBox(width: 36),
              ],
            ),
          ),
          // بنود الجدول
          Expanded(
            child: ListView.separated(
              itemCount: _lines.length,
              separatorBuilder: (_, __) => const Divider(height: 1, color: PharmacyTheme.borderSubtle),
              itemBuilder: (context, index) {
                final line = _lines[index];
                final drugMatches = _drugs.where((d) => d.id == line.drugId);
                final drug = drugMatches.isNotEmpty ? drugMatches.first : null;
                final lineTotal = line.qty * line.unitPrice;
                final expStatus = classifyExpiry(line.expiryDate);

                return Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                  child: Row(
                    children: [
                      SizedBox(width: 30, child: Text('${index + 1}', style: PharmacyTheme.subtextStyle)),
                      Expanded(
                        flex: 3,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(drug?.tradeName ?? 'دواء غير معروف', style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13, fontFamily: 'Cairo')),
                            Text(drug != null ? '${drug.dosageForm} • ${drug.strength}' : '', style: PharmacyTheme.subtextStyle),
                          ],
                        ),
                      ),
                      Expanded(
                        flex: 2,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(line.batchNo, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600, fontFamily: 'Cairo')),
                            Text(
                              line.expiryDate,
                              style: TextStyle(
                                fontSize: 11,
                                fontFamily: 'Cairo',
                                color: expStatus == ExpiryStatus.critical30 ? PharmacyTheme.statusCritical : Colors.grey.shade600,
                              ),
                            ),
                          ],
                        ),
                      ),
                      // اختيار الوحدة
                      Expanded(
                        flex: 2,
                        child: DropdownButton<DrugUnitKind>(
                          value: line.unit,
                          isDense: true,
                          underline: const SizedBox(),
                          style: const TextStyle(fontSize: 12, fontFamily: 'Cairo', color: PharmacyTheme.primaryDark),
                          items: drug == null
                              ? const []
                              : [
                                  DropdownMenuItem(value: DrugUnitKind.box, child: Text('علبة (${drug.sellPriceBox})')),
                                  DropdownMenuItem(value: DrugUnitKind.strip, child: Text('شريط (${priceForUnit(drug, DrugUnitKind.strip)})')),
                                  DropdownMenuItem(value: DrugUnitKind.unit, child: Text('حبة (${priceForUnit(drug, DrugUnitKind.unit)})')),
                                ],
                          onChanged: drug == null
                              ? null
                              : (u) {
                                  if (u != null) _updateLineUnit(index, u);
                                },
                        ),
                      ),
                      // تعديل الكمية
                      Expanded(
                        flex: 2,
                        child: Row(
                          children: [
                            IconButton(
                              icon: const Icon(Icons.remove_circle_outline, size: 18),
                              onPressed: () {
                                if (line.qty > 1) {
                                  _updateLineQty(index, line.qty - 1);
                                } else {
                                  _removeLine(index);
                                }
                              },
                            ),
                            Text('${line.qty.toInt()}', style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13, fontFamily: 'Cairo')),
                            IconButton(
                              icon: const Icon(Icons.add_circle_outline, size: 18),
                              onPressed: () => _updateLineQty(index, line.qty + 1),
                            ),
                          ],
                        ),
                      ),
                      Expanded(
                        flex: 2,
                        child: Text('${formatMoney(line.unitPrice)} YER', style: PharmacyTheme.cellStyle),
                      ),
                      Expanded(
                        flex: 2,
                        child: Text(
                          '${formatMoney(lineTotal)} YER',
                          style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13, color: PharmacyTheme.primary, fontFamily: 'Cairo'),
                        ),
                      ),
                      IconButton(
                        icon: const Icon(Icons.delete_outline, size: 18, color: Colors.red),
                        onPressed: () => _removeLine(index),
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildFinancialSidebar(InvoiceTotals totals) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Text('ملخص الحساب والسداد', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16, fontFamily: 'Cairo')),
        const Divider(color: PharmacyTheme.borderSubtle),
        const SizedBox(height: 8),

        _buildSummaryRow('المجموع الأولي', '${formatMoney(totals.subtotal)} YER'),
        const SizedBox(height: 8),

        // الخصم بالنسبة
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            const Text('نسبة الخصم %', style: TextStyle(fontSize: 13, fontFamily: 'Cairo')),
            SizedBox(
              width: 80,
              child: TextField(
                controller: _discountPercentCtrl,
                keyboardType: TextInputType.number,
                style: const TextStyle(fontSize: 12, fontFamily: 'Cairo'),
                decoration: PharmacyTheme.compactInput('0%'),
                onChanged: (v) {
                  setState(() => _discountPercent = double.tryParse(v) ?? 0.0);
                },
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        _buildSummaryRow('قيمة الخصم', '- ${formatMoney(totals.discountAmount)} YER', color: Colors.red),
        const SizedBox(height: 8),

        // رسوم إضافية
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            const Text('رسوم إضافية', style: TextStyle(fontSize: 13, fontFamily: 'Cairo')),
            SizedBox(
              width: 80,
              child: TextField(
                controller: _extraFeesCtrl,
                keyboardType: TextInputType.number,
                style: const TextStyle(fontSize: 12, fontFamily: 'Cairo'),
                decoration: PharmacyTheme.compactInput('0'),
                onChanged: (v) => setState(() {}),
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),

        if (_invoiceType == InvoiceType.insurance) ...[
          _buildSummaryRow('حصة التأمين', '- ${formatMoney(totals.insuranceShare)} YER', color: Colors.green),
          const SizedBox(height: 8),
        ],

        const Divider(color: PharmacyTheme.borderSubtle),
        // الصافي المستحق
        Container(
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: PharmacyTheme.primaryLight,
            borderRadius: BorderRadius.circular(8),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              const Text('المطلوب من العميل', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14, fontFamily: 'Cairo')),
              Text(
                '${formatMoney(totals.patientPayable)} YER',
                style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16, color: PharmacyTheme.primaryDark, fontFamily: 'Cairo'),
              ),
            ],
          ),
        ),

        const SizedBox(height: 14),
        // طريقة الدفع
        const Text('طريقة الدفع', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13, fontFamily: 'Cairo')),
        const SizedBox(height: 6),
        Wrap(
          spacing: 6,
          children: ['نقد', 'تحويل', 'آجل', 'مختلط'].map((m) {
            final selected = _paymentMethod == m;
            return ChoiceChip(
              label: Text(m, style: TextStyle(fontSize: 12, fontFamily: 'Cairo', color: selected ? Colors.white : Colors.black87)),
              selected: selected,
              selectedColor: PharmacyTheme.primary,
              onSelected: (val) {
                if (val) setState(() => _paymentMethod = m);
              },
            );
          }).toList(),
        ),

        if (_paymentMethod == 'مختلط') ...[
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _splitCashCtrl,
                  keyboardType: TextInputType.number,
                  style: const TextStyle(fontSize: 12, fontFamily: 'Cairo'),
                  decoration: PharmacyTheme.compactInput('نقد'),
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: TextField(
                  controller: _splitTransferCtrl,
                  keyboardType: TextInputType.number,
                  style: const TextStyle(fontSize: 12, fontFamily: 'Cairo'),
                  decoration: PharmacyTheme.compactInput('تحويل'),
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: TextField(
                  controller: _splitCreditCtrl,
                  keyboardType: TextInputType.number,
                  style: const TextStyle(fontSize: 12, fontFamily: 'Cairo'),
                  decoration: PharmacyTheme.compactInput('آجل'),
                ),
              ),
            ],
          ),
        ],

              ],
            ),
          ),
        ),
        const SizedBox(height: 8),
        // أزرار العمليات
        ElevatedButton.icon(
          icon: const Icon(Icons.check_circle_outline, size: 20),
          label: const Text('ترحيل الفاتورة (F9)', style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold, fontFamily: 'Cairo')),
          style: ElevatedButton.styleFrom(
            backgroundColor: PharmacyTheme.primary,
            foregroundColor: Colors.white,
            padding: const EdgeInsets.symmetric(vertical: 12),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
          ),
          onPressed: _postInvoice,
        ),
        const SizedBox(height: 8),
        OutlinedButton.icon(
          icon: const Icon(Icons.clear_all, size: 18),
          label: const Text('إلغاء / فاتورة جديدة', style: TextStyle(fontSize: 13, fontFamily: 'Cairo')),
          style: OutlinedButton.styleFrom(
            foregroundColor: Colors.grey.shade700,
            padding: const EdgeInsets.symmetric(vertical: 10),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
          ),
          onPressed: _resetInvoice,
        ),
      ],
    );
  }

  Widget _buildSummaryRow(String label, String value, {Color? color}) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Text(label, style: const TextStyle(fontSize: 13, fontFamily: 'Cairo')),
        Text(value, style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold, color: color ?? Colors.black87, fontFamily: 'Cairo')),
      ],
    );
  }
}
