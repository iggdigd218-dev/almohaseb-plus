// منطق نشاط الصيدليات الخالص في Dart (مفصول تماماً عن واجهات العرض لسهولة الاختبار والدقة المحاسبية)

import 'dart:math' as math;

enum DrugUnitKind {
  box,
  strip,
  unit;

  static DrugUnitKind fromName(String name) {
    switch (name.trim().toLowerCase()) {
      case 'box':
      case 'علبة':
        return DrugUnitKind.box;
      case 'strip':
      case 'شريط':
        return DrugUnitKind.strip;
      case 'unit':
      case 'حبة':
      default:
        return DrugUnitKind.unit;
    }
  }
}

enum DrugControlLevel {
  otc,
  rx,
  controlled;

  static DrugControlLevel fromName(String name) {
    switch (name.trim().toLowerCase()) {
      case 'controlled':
      case 'مراقب':
        return DrugControlLevel.controlled;
      case 'rx':
      case 'بوصفة':
        return DrugControlLevel.rx;
      case 'otc':
      case 'لا وصفي':
      default:
        return DrugControlLevel.otc;
    }
  }
}

enum ExpiryStatus {
  expired,
  critical30,
  soon90,
  ok;

  String get key {
    switch (this) {
      case ExpiryStatus.expired:
        return 'expired';
      case ExpiryStatus.critical30:
        return 'critical_30';
      case ExpiryStatus.soon90:
        return 'soon_90';
      case ExpiryStatus.ok:
        return 'ok';
    }
  }
}

enum InvoiceType {
  cash,
  credit,
  insurance,
  return_;

  static InvoiceType fromName(String name) {
    switch (name.trim().toLowerCase()) {
      case 'credit':
      case 'آجل':
        return InvoiceType.credit;
      case 'insurance':
      case 'تأمين':
        return InvoiceType.insurance;
      case 'return':
      case 'return_':
      case 'مرتجع':
        return InvoiceType.return_;
      case 'cash':
      case 'نقدي':
      default:
        return InvoiceType.cash;
    }
  }

  String get key => this == InvoiceType.return_ ? 'return' : name;
}

enum MovementType {
  sale,
  saleReturn,
  purchase,
  supplierReturn,
  disposal,
  stocktake;

  static MovementType fromName(String name) {
    switch (name.trim().toLowerCase()) {
      case 'sale_return':
      case 'salereturn':
        return MovementType.saleReturn;
      case 'purchase':
        return MovementType.purchase;
      case 'supplier_return':
      case 'supplierreturn':
        return MovementType.supplierReturn;
      case 'disposal':
        return MovementType.disposal;
      case 'stocktake':
        return MovementType.stocktake;
      case 'sale':
      default:
        return MovementType.sale;
    }
  }

  String get key {
    switch (this) {
      case MovementType.sale:
        return 'sale';
      case MovementType.saleReturn:
        return 'sale_return';
      case MovementType.purchase:
        return 'purchase';
      case MovementType.supplierReturn:
        return 'supplier_return';
      case MovementType.disposal:
        return 'disposal';
      case MovementType.stocktake:
        return 'stocktake';
    }
  }
}

int _parseInt(Object? raw, {int fallback = 0}) {
  if (raw is int) return raw;
  if (raw is num) return raw.isFinite ? raw.toInt() : fallback;
  final parsed = int.tryParse('${raw ?? ''}'.trim());
  if (parsed != null) return parsed;
  final dbl = double.tryParse('${raw ?? ''}'.trim());
  return (dbl != null && dbl.isFinite) ? dbl.toInt() : fallback;
}

double _parseDouble(Object? raw, {double fallback = 0.0}) {
  if (raw is num) {
    final v = raw.toDouble();
    return v.isFinite ? v : fallback;
  }
  final parsed = double.tryParse('${raw ?? ''}'.trim());
  return (parsed != null && parsed.isFinite) ? parsed : fallback;
}

class PharmacyDrug {
  final String id;
  final String code;
  final String tradeName;
  final String scientificName;
  final String strength;
  final String dosageForm;
  final String manufacturer;
  final String category;
  final String barcodeBox;
  final String barcodeStrip;
  final int stripsPerBox;
  final int unitsPerStrip;
  final String shelfLocation;
  final bool coldChain;
  final DrugControlLevel controlLevel;
  final int minStockBoxes;
  final String preferredSupplier;
  final double buyPriceBox;
  final double sellPriceBox;
  final double sellPriceStrip;
  final double sellPriceUnit;
  final String dosageHint;
  final bool isActive;

  const PharmacyDrug({
    required this.id,
    required this.code,
    required this.tradeName,
    this.scientificName = '',
    this.strength = '',
    this.dosageForm = '',
    this.manufacturer = '',
    this.category = '',
    this.barcodeBox = '',
    this.barcodeStrip = '',
    this.stripsPerBox = 1,
    this.unitsPerStrip = 1,
    this.shelfLocation = '',
    this.coldChain = false,
    this.controlLevel = DrugControlLevel.otc,
    this.minStockBoxes = 5,
    this.preferredSupplier = '',
    this.buyPriceBox = 0.0,
    this.sellPriceBox = 0.0,
    this.sellPriceStrip = 0.0,
    this.sellPriceUnit = 0.0,
    this.dosageHint = '',
    this.isActive = true,
  });

  PharmacyDrug copyWith({
    String? id,
    String? code,
    String? tradeName,
    String? scientificName,
    String? strength,
    String? dosageForm,
    String? manufacturer,
    String? category,
    String? barcodeBox,
    String? barcodeStrip,
    int? stripsPerBox,
    int? unitsPerStrip,
    String? shelfLocation,
    bool? coldChain,
    DrugControlLevel? controlLevel,
    int? minStockBoxes,
    String? preferredSupplier,
    double? buyPriceBox,
    double? sellPriceBox,
    double? sellPriceStrip,
    double? sellPriceUnit,
    String? dosageHint,
    bool? isActive,
  }) =>
      PharmacyDrug(
        id: id ?? this.id,
        code: code ?? this.code,
        tradeName: tradeName ?? this.tradeName,
        scientificName: scientificName ?? this.scientificName,
        strength: strength ?? this.strength,
        dosageForm: dosageForm ?? this.dosageForm,
        manufacturer: manufacturer ?? this.manufacturer,
        category: category ?? this.category,
        barcodeBox: barcodeBox ?? this.barcodeBox,
        barcodeStrip: barcodeStrip ?? this.barcodeStrip,
        stripsPerBox: stripsPerBox ?? this.stripsPerBox,
        unitsPerStrip: unitsPerStrip ?? this.unitsPerStrip,
        shelfLocation: shelfLocation ?? this.shelfLocation,
        coldChain: coldChain ?? this.coldChain,
        controlLevel: controlLevel ?? this.controlLevel,
        minStockBoxes: minStockBoxes ?? this.minStockBoxes,
        preferredSupplier: preferredSupplier ?? this.preferredSupplier,
        buyPriceBox: buyPriceBox ?? this.buyPriceBox,
        sellPriceBox: sellPriceBox ?? this.sellPriceBox,
        sellPriceStrip: sellPriceStrip ?? this.sellPriceStrip,
        sellPriceUnit: sellPriceUnit ?? this.sellPriceUnit,
        dosageHint: dosageHint ?? this.dosageHint,
        isActive: isActive ?? this.isActive,
      );

  Map<String, dynamic> toMap() => {
        'id': id,
        'code': code,
        'trade_name': tradeName,
        'scientific_name': scientificName,
        'strength': strength,
        'dosage_form': dosageForm,
        'manufacturer': manufacturer,
        'category': category,
        'barcode_box': barcodeBox,
        'barcode_strip': barcodeStrip,
        'strips_per_box': stripsPerBox,
        'units_per_strip': unitsPerStrip,
        'shelf_location': shelfLocation,
        'cold_chain': coldChain ? 1 : 0,
        'control_level': controlLevel.name,
        'min_stock_boxes': minStockBoxes,
        'preferred_supplier': preferredSupplier,
        'buy_price_box': buyPriceBox,
        'sell_price_box': sellPriceBox,
        'sell_price_strip': sellPriceStrip,
        'sell_price_unit': sellPriceUnit,
        'dosage_hint': dosageHint,
        'is_active': isActive ? 1 : 0,
      };

  factory PharmacyDrug.fromMap(Map<String, dynamic> map) => PharmacyDrug(
        id: (map['id'] ?? '').toString(),
        code: (map['code'] ?? '').toString(),
        tradeName: (map['trade_name'] ?? '').toString(),
        scientificName: (map['scientific_name'] ?? '').toString(),
        strength: (map['strength'] ?? '').toString(),
        dosageForm: (map['dosage_form'] ?? '').toString(),
        manufacturer: (map['manufacturer'] ?? '').toString(),
        category: (map['category'] ?? '').toString(),
        barcodeBox: (map['barcode_box'] ?? '').toString(),
        barcodeStrip: (map['barcode_strip'] ?? '').toString(),
        stripsPerBox: math.max(1, _parseInt(map['strips_per_box'], fallback: 1)),
        unitsPerStrip: math.max(1, _parseInt(map['units_per_strip'], fallback: 1)),
        shelfLocation: (map['shelf_location'] ?? '').toString(),
        coldChain: _parseInt(map['cold_chain']) == 1,
        controlLevel: DrugControlLevel.fromName((map['control_level'] ?? 'otc').toString()),
        minStockBoxes: math.max(0, _parseInt(map['min_stock_boxes'], fallback: 5)),
        preferredSupplier: (map['preferred_supplier'] ?? '').toString(),
        buyPriceBox: _parseDouble(map['buy_price_box']),
        sellPriceBox: _parseDouble(map['sell_price_box']),
        sellPriceStrip: _parseDouble(map['sell_price_strip']),
        sellPriceUnit: _parseDouble(map['sell_price_unit']),
        dosageHint: (map['dosage_hint'] ?? '').toString(),
        isActive: _parseInt(map['is_active'], fallback: 1) != 0,
      );
}

class PharmacyBatch {
  final String id;
  final String drugId;
  final String batchNo;
  final String mfgDate;
  final String expiryDate;
  final int baseUnitsQty;
  final double buyPricePerBox;
  final double sellPricePerBox;
  final String supplierName;
  final String receivedAt;
  final bool quarantined;

  const PharmacyBatch({
    required this.id,
    required this.drugId,
    required this.batchNo,
    this.mfgDate = '',
    required this.expiryDate,
    required this.baseUnitsQty,
    this.buyPricePerBox = 0.0,
    this.sellPricePerBox = 0.0,
    this.supplierName = '',
    this.receivedAt = '',
    this.quarantined = false,
  });

  PharmacyBatch copyWith({
    String? id,
    String? drugId,
    String? batchNo,
    String? mfgDate,
    String? expiryDate,
    int? baseUnitsQty,
    double? buyPricePerBox,
    double? sellPricePerBox,
    String? supplierName,
    String? receivedAt,
    bool? quarantined,
  }) {
    return PharmacyBatch(
      id: id ?? this.id,
      drugId: drugId ?? this.drugId,
      batchNo: batchNo ?? this.batchNo,
      mfgDate: mfgDate ?? this.mfgDate,
      expiryDate: expiryDate ?? this.expiryDate,
      baseUnitsQty: baseUnitsQty ?? this.baseUnitsQty,
      buyPricePerBox: buyPricePerBox ?? this.buyPricePerBox,
      sellPricePerBox: sellPricePerBox ?? this.sellPricePerBox,
      supplierName: supplierName ?? this.supplierName,
      receivedAt: receivedAt ?? this.receivedAt,
      quarantined: quarantined ?? this.quarantined,
    );
  }

  Map<String, dynamic> toMap() => {
        'id': id,
        'drug_id': drugId,
        'batch_no': batchNo,
        'mfg_date': mfgDate,
        'expiry_date': expiryDate,
        'base_units_qty': baseUnitsQty,
        'buy_price_per_box': buyPricePerBox,
        'sell_price_per_box': sellPricePerBox,
        'supplier_name': supplierName,
        'received_at': receivedAt,
        'quarantined': quarantined ? 1 : 0,
      };

  factory PharmacyBatch.fromMap(Map<String, dynamic> map) => PharmacyBatch(
        id: (map['id'] ?? '').toString(),
        drugId: (map['drug_id'] ?? '').toString(),
        batchNo: (map['batch_no'] ?? '').toString(),
        mfgDate: (map['mfg_date'] ?? '').toString(),
        expiryDate: (map['expiry_date'] ?? '').toString(),
        baseUnitsQty: _parseInt(map['base_units_qty']),
        buyPricePerBox: _parseDouble(map['buy_price_per_box']),
        sellPricePerBox: _parseDouble(map['sell_price_per_box']),
        supplierName: (map['supplier_name'] ?? '').toString(),
        receivedAt: (map['received_at'] ?? '').toString(),
        quarantined: _parseInt(map['quarantined']) == 1,
      );
}

class PharmacyInvoiceLine {
  final String lineId;
  final String drugId;
  final String batchId;
  final String batchNo;
  final String expiryDate;
  final DrugUnitKind unit;
  final double qty;
  final double bonusQty;
  final double unitPrice;
  final String note;

  const PharmacyInvoiceLine({
    required this.lineId,
    required this.drugId,
    required this.batchId,
    required this.batchNo,
    required this.expiryDate,
    required this.unit,
    required this.qty,
    this.bonusQty = 0.0,
    required this.unitPrice,
    this.note = '',
  });

  Map<String, dynamic> toMap(String invoiceId) => {
        'id': lineId,
        'invoice_id': invoiceId,
        'drug_id': drugId,
        'batch_id': batchId,
        'batch_no': batchNo,
        'expiry_date': expiryDate,
        'unit': unit.name,
        'qty': qty,
        'bonus_qty': bonusQty,
        'unit_price': unitPrice,
        'note': note,
      };

  factory PharmacyInvoiceLine.fromMap(Map<String, dynamic> map) => PharmacyInvoiceLine(
        lineId: (map['id'] ?? map['lineId'] ?? '').toString(),
        drugId: (map['drug_id'] ?? map['drugId'] ?? '').toString(),
        batchId: (map['batch_id'] ?? map['batchId'] ?? '').toString(),
        batchNo: (map['batch_no'] ?? map['batchNo'] ?? '').toString(),
        expiryDate: (map['expiry_date'] ?? map['expiryDate'] ?? '').toString(),
        unit: DrugUnitKind.fromName((map['unit'] ?? 'unit').toString()),
        qty: _parseDouble(map['qty']),
        bonusQty: _parseDouble(map['bonus_qty'] ?? map['bonusQty']),
        unitPrice: _parseDouble(map['unit_price'] ?? map['unitPrice']),
        note: (map['note'] ?? '').toString(),
      );
}

class PaymentSplit {
  final double cash;
  final double transfer;
  final double credit;

  const PaymentSplit({
    this.cash = 0.0,
    this.transfer = 0.0,
    this.credit = 0.0,
  });

  Map<String, dynamic> toMap() => {
        'cash': cash,
        'transfer': transfer,
        'credit': credit,
      };

  factory PaymentSplit.fromMap(Map<String, dynamic> map) => PaymentSplit(
        cash: _parseDouble(map['cash']),
        transfer: _parseDouble(map['transfer']),
        credit: _parseDouble(map['credit']),
      );
}

class PharmacyInvoice {
  final String id;
  final String invoiceNo;
  final String date;
  final String branchName;
  final String warehouseName;
  final String cashboxCode;
  final String cashboxName;
  final String paymentMethod;
  final InvoiceType invoiceType;
  final String currency;
  final double exchangeRate;
  final String customerName;
  final String customerPhone;
  final String doctorName;
  final String prescriptionNo;
  final String insuranceCompany;
  final double insurancePercent;
  final String referenceNo;
  final String linkedInvoiceNo;
  final String statement;
  final String pharmacistName;
  final String enteredDevice;
  final String enteredAt;
  final String updatedAt;
  final int printCount;
  final double discountPercent;
  final double extraFees;
  final PaymentSplit? paymentSplit;
  final String status; // 'posted' | 'held'
  final List<PharmacyInvoiceLine> lines;
  final int? customerAccountId;
  final int? cashboxId;
  final int? warehouseId;
  final int? coreTxId;

  const PharmacyInvoice({
    required this.id,
    required this.invoiceNo,
    required this.date,
    this.branchName = '',
    this.warehouseName = '',
    this.cashboxCode = '',
    this.cashboxName = '',
    this.paymentMethod = 'نقد',
    this.invoiceType = InvoiceType.cash,
    this.currency = 'YER',
    this.exchangeRate = 1.0,
    this.customerName = 'عميل نقدي',
    this.customerPhone = '',
    this.doctorName = '',
    this.prescriptionNo = '',
    this.insuranceCompany = '',
    this.insurancePercent = 0.0,
    this.referenceNo = '',
    this.linkedInvoiceNo = '',
    this.statement = '',
    this.pharmacistName = '',
    this.enteredDevice = '',
    required this.enteredAt,
    required this.updatedAt,
    this.printCount = 0,
    this.discountPercent = 0.0,
    this.extraFees = 0.0,
    this.paymentSplit,
    this.status = 'posted',
    this.lines = const [],
    this.customerAccountId,
    this.cashboxId,
    this.warehouseId,
    this.coreTxId,
  });

  PharmacyInvoice copyWith({
    String? id,
    String? invoiceNo,
    String? date,
    String? branchName,
    String? warehouseName,
    String? cashboxCode,
    String? cashboxName,
    String? paymentMethod,
    InvoiceType? invoiceType,
    String? currency,
    double? exchangeRate,
    String? customerName,
    String? customerPhone,
    String? doctorName,
    String? prescriptionNo,
    String? insuranceCompany,
    double? insurancePercent,
    String? referenceNo,
    String? linkedInvoiceNo,
    String? statement,
    String? pharmacistName,
    String? enteredDevice,
    String? enteredAt,
    String? updatedAt,
    int? printCount,
    double? discountPercent,
    double? extraFees,
    PaymentSplit? paymentSplit,
    bool clearPaymentSplit = false,
    String? status,
    List<PharmacyInvoiceLine>? lines,
    int? customerAccountId,
    bool clearCustomerAccountId = false,
    int? cashboxId,
    bool clearCashboxId = false,
    int? warehouseId,
    bool clearWarehouseId = false,
    int? coreTxId,
  }) {
    return PharmacyInvoice(
      id: id ?? this.id,
      invoiceNo: invoiceNo ?? this.invoiceNo,
      date: date ?? this.date,
      branchName: branchName ?? this.branchName,
      warehouseName: warehouseName ?? this.warehouseName,
      cashboxCode: cashboxCode ?? this.cashboxCode,
      cashboxName: cashboxName ?? this.cashboxName,
      paymentMethod: paymentMethod ?? this.paymentMethod,
      invoiceType: invoiceType ?? this.invoiceType,
      currency: currency ?? this.currency,
      exchangeRate: exchangeRate ?? this.exchangeRate,
      customerName: customerName ?? this.customerName,
      customerPhone: customerPhone ?? this.customerPhone,
      doctorName: doctorName ?? this.doctorName,
      prescriptionNo: prescriptionNo ?? this.prescriptionNo,
      insuranceCompany: insuranceCompany ?? this.insuranceCompany,
      insurancePercent: insurancePercent ?? this.insurancePercent,
      referenceNo: referenceNo ?? this.referenceNo,
      linkedInvoiceNo: linkedInvoiceNo ?? this.linkedInvoiceNo,
      statement: statement ?? this.statement,
      pharmacistName: pharmacistName ?? this.pharmacistName,
      enteredDevice: enteredDevice ?? this.enteredDevice,
      enteredAt: enteredAt ?? this.enteredAt,
      updatedAt: updatedAt ?? this.updatedAt,
      printCount: printCount ?? this.printCount,
      discountPercent: discountPercent ?? this.discountPercent,
      extraFees: extraFees ?? this.extraFees,
      paymentSplit: clearPaymentSplit ? null : (paymentSplit ?? this.paymentSplit),
      status: status ?? this.status,
      lines: lines ?? this.lines,
      customerAccountId: clearCustomerAccountId
          ? null
          : (customerAccountId ?? this.customerAccountId),
      cashboxId: clearCashboxId ? null : (cashboxId ?? this.cashboxId),
      warehouseId: clearWarehouseId ? null : (warehouseId ?? this.warehouseId),
      coreTxId: coreTxId ?? this.coreTxId,
    );
  }
}

class PharmacyPurchaseRecord {
  final String id;
  final String docNo;
  final String supplierInvoiceNo;
  final String supplierName;
  final String warehouseName;
  final String date;
  final String paymentMethod;
  final String notes;
  final double netTotal;
  final String enteredBy;
  final String enteredAt;
  final String linesJson;
  final int? supplierAccountId;
  final int? cashboxId;
  final int? warehouseId;
  final int? coreTxId;

  const PharmacyPurchaseRecord({
    required this.id,
    required this.docNo,
    this.supplierInvoiceNo = '',
    required this.supplierName,
    this.warehouseName = '',
    required this.date,
    this.paymentMethod = 'cash',
    this.notes = '',
    this.netTotal = 0.0,
    this.enteredBy = '',
    this.enteredAt = '',
    this.linesJson = '[]',
    this.supplierAccountId,
    this.cashboxId,
    this.warehouseId,
    this.coreTxId,
  });
}

class InvoiceTotals {
  final double subtotal;
  final double discountAmount;
  final double afterDiscount;
  final double extraFees;
  final double grandTotal;
  final double insuranceShare;
  final double patientPayable;
  final double totalBonusUnits;
  final int lineCount;

  const InvoiceTotals({
    required this.subtotal,
    required this.discountAmount,
    required this.afterDiscount,
    required this.extraFees,
    required this.grandTotal,
    required this.insuranceShare,
    required this.patientPayable,
    required this.totalBonusUnits,
    required this.lineCount,
  });
}

class ShiftSummary {
  final int invoiceCount;
  final double cashSales;
  final double transferSales;
  final double creditSales;
  final double insuranceShare;
  final double returnsTotal;
  final double cashReturns;
  final double expectedCash;

  const ShiftSummary({
    required this.invoiceCount,
    required this.cashSales,
    required this.transferSales,
    required this.creditSales,
    required this.insuranceShare,
    required this.returnsTotal,
    required this.cashReturns,
    required this.expectedCash,
  });
}

class ShiftCloseRecord {
  final String id;
  final String docNo;
  final String date;
  final String closedAt;
  final String pharmacistName;
  final String deviceId;
  final int invoiceCount;
  final double cashSales;
  final double transferSales;
  final double creditSales;
  final double insuranceShare;
  final double returnsTotal;
  final double expectedCash;
  final double countedCash;
  final double variance;
  final String notes;

  const ShiftCloseRecord({
    required this.id,
    required this.docNo,
    required this.date,
    required this.closedAt,
    this.pharmacistName = '',
    this.deviceId = '',
    this.invoiceCount = 0,
    this.cashSales = 0.0,
    this.transferSales = 0.0,
    this.creditSales = 0.0,
    this.insuranceShare = 0.0,
    this.returnsTotal = 0.0,
    this.expectedCash = 0.0,
    this.countedCash = 0.0,
    this.variance = 0.0,
    this.notes = '',
  });
}

class DrugMovementRecord {
  final String id;
  final String date;
  final String time;
  final MovementType type;
  final String docNo;
  final String drugId;
  final String drugName;
  final String batchId;
  final String batchNo;
  final int deltaBaseUnits;
  final int balanceAfterBaseUnits;
  final String note;
  final String byUser;

  const DrugMovementRecord({
    required this.id,
    required this.date,
    this.time = '',
    required this.type,
    required this.docNo,
    required this.drugId,
    this.drugName = '',
    this.batchId = '',
    this.batchNo = '',
    required this.deltaBaseUnits,
    this.balanceAfterBaseUnits = 0,
    this.note = '',
    this.byUser = '',
  });
}

class DrugSearchHit {
  final PharmacyDrug drug;
  final DrugUnitKind matchedUnit;
  final bool exactBarcode;
  final PharmacyBatch? fefoBatch;
  final int sellableBaseQty;

  const DrugSearchHit({
    required this.drug,
    required this.matchedUnit,
    required this.exactBarcode,
    this.fefoBatch,
    required this.sellableBaseQty,
  });
}

class DrugProfitabilityRow {
  final PharmacyDrug drug;
  final int soldBaseQty;
  final double revenue;
  final double estimatedCost;
  final double grossProfit;
  final double marginPercent;
  final int stockBaseQty;
  final double stockCostValue;
  final String? earliestExpiry;
  final bool isSlowMoving;

  const DrugProfitabilityRow({
    required this.drug,
    required this.soldBaseQty,
    required this.revenue,
    required this.estimatedCost,
    required this.grossProfit,
    required this.marginPercent,
    required this.stockBaseQty,
    required this.stockCostValue,
    this.earliestExpiry,
    required this.isSlowMoving,
  });
}

// ---------------------------------------------------------------------------
// دوال المنطق والتحويل
// ---------------------------------------------------------------------------

String movementTypeLabelAr(MovementType type) {
  switch (type) {
    case MovementType.sale:
      return 'بيع';
    case MovementType.saleReturn:
      return 'مرتجع بيع';
    case MovementType.purchase:
      return 'شراء';
    case MovementType.supplierReturn:
      return 'مرتجع مورد';
    case MovementType.disposal:
      return 'إتلاف';
    case MovementType.stocktake:
      return 'تسوية جرد';
  }
}

bool drugUsesStrips(String dosageForm) {
  final f = dosageForm.trim();
  return f == 'أقراص' || f == 'كبسولات';
}

String unitLabelAr(DrugUnitKind unit) {
  switch (unit) {
    case DrugUnitKind.box:
      return 'علبة';
    case DrugUnitKind.strip:
      return 'شريط';
    case DrugUnitKind.unit:
      return 'حبة';
  }
}

String drugUnitLabelAr(PharmacyDrug drug, DrugUnitKind unit) {
  if (unit == DrugUnitKind.box) {
    final form = drug.dosageForm.trim();
    if (form == 'شراب' || form == 'قطرة' || form == 'بخاخ' || form == 'كريم / مرهم') {
      return 'عبوة';
    }
    if (form == 'مستلزم طبي') return 'قطعة';
    return 'علبة';
  }
  final usesStrips = drugUsesStrips(drug.dosageForm);
  if (unit == DrugUnitKind.strip) {
    if (usesStrips) return 'شريط';
    if (drug.dosageForm.trim() == 'أمبولات') return 'أمبولة';
    return 'وحدة';
  }
  if (usesStrips) return 'حبة';
  if (drug.dosageForm.trim() == 'أمبولات') return 'أمبولة';
  return 'وحدة';
}

String controlLabelAr(DrugControlLevel level) {
  switch (level) {
    case DrugControlLevel.otc:
      return 'لا وصفي';
    case DrugControlLevel.rx:
      return 'بوصفة طبية';
    case DrugControlLevel.controlled:
      return 'دواء مراقب';
  }
}

String invoiceTypeLabelAr(InvoiceType type) {
  switch (type) {
    case InvoiceType.cash:
      return 'مبيعات نقدية';
    case InvoiceType.credit:
      return 'مبيعات آجلة';
    case InvoiceType.insurance:
      return 'تأمين طبي';
    case InvoiceType.return_:
      return 'مرتجع مبيعات';
  }
}

String expiryStatusLabelAr(ExpiryStatus status) {
  switch (status) {
    case ExpiryStatus.expired:
      return 'منتهي — محجور';
    case ExpiryStatus.critical30:
      return 'حرج (أقل من 30 يوماً)';
    case ExpiryStatus.soon90:
      return 'قريب الانتهاء (90 يوماً)';
    case ExpiryStatus.ok:
      return 'ساري';
  }
}

int baseUnitsPerBox(dynamic drugOrSpecs) {
  int strips = 1;
  int units = 1;
  if (drugOrSpecs is PharmacyDrug) {
    strips = drugOrSpecs.stripsPerBox;
    units = drugOrSpecs.unitsPerStrip;
  } else if (drugOrSpecs is Map) {
    strips = _parseInt(drugOrSpecs['stripsPerBox'] ?? drugOrSpecs['strips_per_box'], fallback: 1);
    units = _parseInt(drugOrSpecs['unitsPerStrip'] ?? drugOrSpecs['units_per_strip'], fallback: 1);
  }
  return math.max(1, strips) * math.max(1, units);
}

int packFactorForUnit(dynamic drugOrSpecs, DrugUnitKind unit) {
  if (unit == DrugUnitKind.box) return baseUnitsPerBox(drugOrSpecs);
  if (unit == DrugUnitKind.strip) {
    int units = 1;
    if (drugOrSpecs is PharmacyDrug) {
      units = drugOrSpecs.unitsPerStrip;
    } else if (drugOrSpecs is Map) {
      units = _parseInt(drugOrSpecs['unitsPerStrip'] ?? drugOrSpecs['units_per_strip'], fallback: 1);
    }
    return math.max(1, units);
  }
  return 1;
}

int toBaseUnits(dynamic drugOrSpecs, num qty, DrugUnitKind unit) {
  if (qty <= 0 || !qty.isFinite) return 0;
  return (qty * packFactorForUnit(drugOrSpecs, unit)).round();
}

int fromBaseUnits(dynamic drugOrSpecs, num baseUnitsQty, DrugUnitKind unit) {
  final factor = packFactorForUnit(drugOrSpecs, unit);
  if (factor <= 0) return 0;
  return (math.max(0, baseUnitsQty) ~/ factor);
}

String formatBrokenStock(dynamic drugOrSpecs, num baseUnitsQty) {
  final total = math.max(0, baseUnitsQty.round());
  final perBox = baseUnitsPerBox(drugOrSpecs);
  int perStrip = 1;
  String dosageForm = '';
  if (drugOrSpecs is PharmacyDrug) {
    perStrip = drugOrSpecs.unitsPerStrip;
    dosageForm = drugOrSpecs.dosageForm.trim();
  } else if (drugOrSpecs is Map) {
    perStrip = _parseInt(drugOrSpecs['unitsPerStrip'] ?? drugOrSpecs['units_per_strip'], fallback: 1);
    dosageForm = (drugOrSpecs['dosageForm'] ?? drugOrSpecs['dosage_form'] ?? '').toString().trim();
  }
  perStrip = math.max(1, perStrip);

  final boxLabel = (dosageForm == 'مستلزم طبي')
      ? 'قطعة'
      : ((dosageForm == 'شراب' || dosageForm == 'قطرة' || dosageForm == 'بخاخ' || dosageForm == 'كريم / مرهم')
          ? 'عبوة'
          : 'علبة');
  final usesStrips = dosageForm.isEmpty || drugUsesStrips(dosageForm);
  final stripLabel = usesStrips
      ? 'شريط'
      : (dosageForm == 'أمبولات' ? 'أمبولة' : 'وحدة');
  final unitLabel = usesStrips
      ? 'حبة'
      : (dosageForm == 'أمبولات' ? 'أمبولة' : 'وحدة');

  if (perBox <= 1) {
    return '$total $boxLabel';
  }

  final boxes = total ~/ perBox;
  final remAfterBox = total % perBox;
  final strips = remAfterBox ~/ perStrip;
  final units = remAfterBox % perStrip;

  final parts = <String>[];
  if (boxes > 0 || (strips == 0 && units == 0)) parts.add('$boxes $boxLabel');
  if (strips > 0) parts.add('$strips $stripLabel');
  if (units > 0) parts.add('$units $unitLabel');
  return parts.join(' + ');
}

double priceForUnit(
  PharmacyDrug drug,
  DrugUnitKind unit, {
  PharmacyBatch? batch,
}) {
  final hasBatchSellOverride = batch != null &&
      batch.sellPricePerBox > 0 &&
      (drug.sellPriceBox <= 0 || (batch.sellPricePerBox - drug.sellPriceBox).abs() > 0.009);
  final effectiveBoxPrice = hasBatchSellOverride ? batch.sellPricePerBox : drug.sellPriceBox;
  if (unit == DrugUnitKind.box) return effectiveBoxPrice;
  if (unit == DrugUnitKind.strip) {
    if (!hasBatchSellOverride && drug.sellPriceStrip > 0) return drug.sellPriceStrip;
    if (hasBatchSellOverride && drug.sellPriceBox > 0 && drug.sellPriceStrip > 0) {
      return roundMoney(drug.sellPriceStrip * (effectiveBoxPrice / drug.sellPriceBox));
    }
    return ((effectiveBoxPrice / math.max(1, drug.stripsPerBox)) * 100).round() / 100.0;
  }
  if (!hasBatchSellOverride && drug.sellPriceUnit > 0) return drug.sellPriceUnit;
  if (hasBatchSellOverride && drug.sellPriceBox > 0 && drug.sellPriceUnit > 0) {
    return roundMoney(drug.sellPriceUnit * (effectiveBoxPrice / drug.sellPriceBox));
  }
  return ((effectiveBoxPrice / baseUnitsPerBox(drug)) * 100).round() / 100.0;
}

String todayIso([DateTime? now]) {
  final d = now ?? DateTime.now();
  final y = d.year.toString().padLeft(4, '0');
  final m = d.month.toString().padLeft(2, '0');
  final day = d.day.toString().padLeft(2, '0');
  return '$y-$m-$day';
}

int daysUntilExpiry(String expiryDate, [String? refDateIso]) {
  final rawExp = expiryDate.trim();
  if (rawExp.isEmpty) return -1;
  final expClean = rawExp.length >= 10 ? rawExp.substring(0, 10) : rawExp;
  final refClean = (refDateIso ?? todayIso()).trim();
  final refPrefix = refClean.length >= 10 ? refClean.substring(0, 10) : refClean;

  final exp = DateTime.tryParse('${expClean}T00:00:00Z');
  final ref = DateTime.tryParse('${refPrefix}T00:00:00Z');
  if (exp == null || ref == null) return -1;

  final diffMs = exp.millisecondsSinceEpoch - ref.millisecondsSinceEpoch;
  return (diffMs / 86400000.0).floor();
}

ExpiryStatus classifyExpiry(String expiryDate, [String? refDateIso]) {
  final days = daysUntilExpiry(expiryDate, refDateIso);
  if (days < 0) return ExpiryStatus.expired;
  if (days <= 30) return ExpiryStatus.critical30;
  if (days <= 90) return ExpiryStatus.soon90;
  return ExpiryStatus.ok;
}

List<PharmacyBatch> sortBatchesFEFO(List<PharmacyBatch> batches) {
  final copy = List<PharmacyBatch>.from(batches);
  copy.sort((a, b) => a.expiryDate.compareTo(b.expiryDate));
  return copy;
}

PharmacyBatch? pickFefoBatchForSale(
  List<PharmacyBatch> batches,
  String drugId, [
  String? refDateIso,
]) {
  final candidates = sortBatchesFEFO(
    batches.where((b) {
      return b.drugId == drugId &&
          !b.quarantined &&
          b.baseUnitsQty > 0 &&
          classifyExpiry(b.expiryDate, refDateIso) != ExpiryStatus.expired;
    }).toList(),
  );
  return candidates.isEmpty ? null : candidates.first;
}

int sellableBaseUnits(
  List<PharmacyBatch> batches,
  String drugId, [
  String? refDateIso,
]) {
  return batches
      .where((b) =>
          b.drugId == drugId &&
          !b.quarantined &&
          b.baseUnitsQty > 0 &&
          classifyExpiry(b.expiryDate, refDateIso) != ExpiryStatus.expired)
      .fold<int>(0, (sum, b) => sum + b.baseUnitsQty);
}

int totalBaseUnits(List<PharmacyBatch> batches, String drugId) {
  return batches
      .where((b) => b.drugId == drugId && b.baseUnitsQty > 0)
      .fold<int>(0, (sum, b) => sum + b.baseUnitsQty);
}

List<DrugSearchHit> searchPharmacyDrugs(
  List<PharmacyDrug> drugs,
  List<PharmacyBatch> batches,
  String rawQuery, [
  String? refDateIso,
]) {
  final q = rawQuery.trim().toLowerCase();
  if (q.isEmpty) return const [];

  final exactHits = <DrugSearchHit>[];
  final partialHits = <DrugSearchHit>[];

  for (final drug in drugs) {
    final bBox = drug.barcodeBox.trim().toLowerCase();
    final bStrip = drug.barcodeStrip.trim().toLowerCase();
    final sellableBaseQty = sellableBaseUnits(batches, drug.id, refDateIso);
    final fefoBatch = pickFefoBatchForSale(batches, drug.id, refDateIso);

    if (bBox.isNotEmpty && q == bBox) {
      exactHits.add(DrugSearchHit(
        drug: drug,
        matchedUnit: DrugUnitKind.box,
        exactBarcode: true,
        fefoBatch: fefoBatch,
        sellableBaseQty: sellableBaseQty,
      ));
      continue;
    }
    if (bStrip.isNotEmpty && q == bStrip) {
      exactHits.add(DrugSearchHit(
        drug: drug,
        matchedUnit: DrugUnitKind.strip,
        exactBarcode: true,
        fefoBatch: fefoBatch,
        sellableBaseQty: sellableBaseQty,
      ));
      continue;
    }

    final drugBatches = batches.where((b) => b.drugId == drug.id);
    final batchMatch = drugBatches.any((b) => b.batchNo.toLowerCase().contains(q));
    final textMatch = drug.code.toLowerCase().contains(q) ||
        drug.tradeName.toLowerCase().contains(q) ||
        drug.scientificName.toLowerCase().contains(q) ||
        drug.manufacturer.toLowerCase().contains(q) ||
        drug.shelfLocation.toLowerCase().contains(q) ||
        drug.barcodeBox.toLowerCase().contains(q) ||
        drug.barcodeStrip.toLowerCase().contains(q) ||
        batchMatch;

    if (textMatch) {
      partialHits.add(DrugSearchHit(
        drug: drug,
        matchedUnit: DrugUnitKind.box,
        exactBarcode: false,
        fefoBatch: fefoBatch,
        sellableBaseQty: sellableBaseQty,
      ));
    }
  }

  return [...exactHits, ...partialHits];
}

double roundMoney(num v) {
  if (!v.isFinite) return 0.0;
  return (v * 100.0).round() / 100.0;
}

String formatMoney(num v) {
  final rounded = roundMoney(v);
  final parts = rounded.toStringAsFixed(2).split('.');
  final whole = parts[0];
  final dec = parts[1];
  final reg = RegExp(r'\B(?=(\d{3})+(?!\d))');
  return '${whole.replaceAll(reg, ',')}.$dec';
}

InvoiceTotals calculateInvoiceTotals(
  List<PharmacyInvoiceLine> lines,
  double discountPercent,
  double extraFees,
  InvoiceType invoiceType,
  double insurancePercent,
) {
  final subtotal = roundMoney(lines.fold<double>(0.0, (s, l) => s + (l.qty * l.unitPrice)));
  final clampedDiscPct = math.min(100.0, math.max(0.0, discountPercent.isFinite ? discountPercent : 0.0));
  final discountAmount = roundMoney((subtotal * clampedDiscPct) / 100.0);
  final afterDiscount = roundMoney(math.max(0.0, subtotal - discountAmount));
  final safeFees = math.max(0.0, extraFees.isFinite ? extraFees : 0.0);
  final grandTotal = roundMoney(afterDiscount + safeFees);
  final clampedInsPct = invoiceType == InvoiceType.insurance
      ? math.min(100.0, math.max(0.0, insurancePercent.isFinite ? insurancePercent : 0.0))
      : 0.0;
  final insuranceShare = roundMoney((grandTotal * clampedInsPct) / 100.0);
  final patientPayable = roundMoney(math.max(0.0, grandTotal - insuranceShare));
  final totalBonusUnits = lines.fold<double>(0.0, (s, l) => s + l.bonusQty);

  return InvoiceTotals(
    subtotal: subtotal,
    discountAmount: discountAmount,
    afterDiscount: afterDiscount,
    extraFees: roundMoney(safeFees),
    grandTotal: grandTotal,
    insuranceShare: insuranceShare,
    patientPayable: patientPayable,
    totalBonusUnits: totalBonusUnits,
    lineCount: lines.length,
  );
}

double discountPercentFromAmount(num subtotal, num discountAmount) {
  if (subtotal <= 0 || !discountAmount.isFinite) return 0.0;
  final pct = (math.max(0.0, discountAmount) / subtotal) * 100.0;
  return math.min(100.0, (pct * 100.0).round() / 100.0);
}

double effectiveUnitCostWithBonusUnrounded(num qty, num bonusQty, num unitBuyPrice) {
  final safeQty = qty.isFinite ? math.max(0.0, qty.toDouble()) : 0.0;
  final safeBonus = bonusQty.isFinite ? math.max(0.0, bonusQty.toDouble()) : 0.0;
  final safePrice = unitBuyPrice.isFinite ? math.max(0.0, unitBuyPrice.toDouble()) : 0.0;
  final totalQty = safeQty + safeBonus;
  if (totalQty <= 0) return 0.0;
  return (safeQty * safePrice) / totalQty;
}

double effectiveUnitCostWithBonus(num qty, num bonusQty, num unitBuyPrice) {
  final unrounded = effectiveUnitCostWithBonusUnrounded(qty, bonusQty, unitBuyPrice);
  return roundMoney(unrounded);
}

double computeWeightedAverageCost(
  num oldBaseQty,
  num oldBoxCost,
  num addedBaseQty,
  num newBoxCost,
) {
  final safeOldQty = math.max(0.0, oldBaseQty.isFinite ? oldBaseQty.toDouble() : 0.0);
  final safeOldCost = math.max(0.0, oldBoxCost.isFinite ? oldBoxCost.toDouble() : 0.0);
  final safeAddedQty = math.max(0.0, addedBaseQty.isFinite ? addedBaseQty.toDouble() : 0.0);
  final safeNewCost = math.max(0.0, newBoxCost.isFinite ? newBoxCost.toDouble() : 0.0);
  final totalQty = safeOldQty + safeAddedQty;
  if (totalQty <= 0) return roundMoney(safeOldCost > 0 ? safeOldCost : safeNewCost);
  return roundMoney((safeOldQty * safeOldCost + safeAddedQty * safeNewCost) / totalQty);
}

List<PharmacyDrug> findScientificSubstitutes(
  List<PharmacyDrug> drugs,
  String targetDrugId,
) {
  final target = drugs.where((d) => d.id == targetDrugId).firstOrNull;
  if (target == null) return const [];
  final key = target.scientificName.trim().toLowerCase();
  return drugs
      .where((d) => d.id != target.id && d.scientificName.trim().toLowerCase() == key)
      .toList();
}

class ValidationResult {
  final bool ok;
  final List<String> errors;

  const ValidationResult({required this.ok, required this.errors});
}

Map<String, int> computeRemainingReturnableQtyByKey({
  required PharmacyInvoice originalInvoice,
  required List<PharmacyInvoice> allInvoices,
  required List<PharmacyDrug> drugs,
  String? excludeInvoiceId,
}) {
  final linkedNo = originalInvoice.invoiceNo.trim();
  final soldByKey = <String, int>{};
  for (final l in originalInvoice.lines) {
    final drug = drugs.where((d) => d.id == l.drugId).firstOrNull;
    if (drug == null) continue;
    final k = '${l.drugId}::${l.batchId}';
    soldByKey[k] = (soldByKey[k] ?? 0) + toBaseUnits(drug, l.qty + l.bonusQty, l.unit);
  }
  final returnedByKey = <String, int>{};
  for (final prior in allInvoices) {
    if (prior.status == 'posted' &&
        prior.invoiceType == InvoiceType.return_ &&
        prior.linkedInvoiceNo.trim() == linkedNo &&
        prior.id != excludeInvoiceId) {
      for (final l in prior.lines) {
        final drug = drugs.where((d) => d.id == l.drugId).firstOrNull;
        if (drug == null) continue;
        final k = '${l.drugId}::${l.batchId}';
        returnedByKey[k] = (returnedByKey[k] ?? 0) + toBaseUnits(drug, l.qty + l.bonusQty, l.unit);
      }
    }
  }
  final remaining = <String, int>{};
  for (final entry in soldByKey.entries) {
    remaining[entry.key] = math.max(0, entry.value - (returnedByKey[entry.key] ?? 0));
  }
  return remaining;
}

String normalizePurchasePaymentMethod(String raw) {
  final q = raw.trim().toLowerCase();
  if (q == 'credit' || q.contains('آجل')) return 'credit';
  if (q == 'transfer' || q.contains('تحويل') || q.contains('بنك') || q.contains('بطاق')) {
    return 'transfer';
  }
  return 'cash';
}

ValidationResult validatePharmacyInvoice({
  required InvoiceType invoiceType,
  String paymentMethod = 'نقد',
  String customerName = 'عميل نقدي',
  String doctorName = '',
  String prescriptionNo = '',
  String insuranceCompany = '',
  double insurancePercent = 0.0,
  double discountPercent = 0.0,
  double extraFees = 0.0,
  double exchangeRate = 1.0,
  PaymentSplit? paymentSplit,
  String linkedInvoiceNo = '',
  String? invoiceId,
  required List<PharmacyInvoiceLine> lines,
  required List<PharmacyDrug> drugs,
  required List<PharmacyBatch> batches,
  String? refDateIso,
  List<PharmacyInvoice> allInvoices = const [],
  bool requireLinkedReturnInvoice = false,
}) {
  final errors = <String>[];
  if (lines.isEmpty) {
    errors.add('أضف صنفاً واحداً على الأقل عبر البحث أو الباركود قبل الحفظ.');
    return ValidationResult(ok: false, errors: errors);
  }

  if (!exchangeRate.isFinite || exchangeRate <= 0) {
    errors.add('سعر الصرف يجب أن يكون رقماً أكبر من صفر.');
  }
  if (!discountPercent.isFinite || discountPercent < 0 || discountPercent > 100) {
    errors.add('نسبة الخصم يجب أن تكون بين 0% و 100%.');
  }
  if (!extraFees.isFinite || extraFees < 0) {
    errors.add('الرسوم الإضافية لا يمكن أن تكون سالبة.');
  }
  if (invoiceType == InvoiceType.insurance &&
      (!insurancePercent.isFinite || insurancePercent <= 0 || insurancePercent > 100)) {
    errors.add('نسبة تغطية التأمين يجب أن تكون أكبر من 0% ولا تتجاوز 100%.');
  }
  if (invoiceType == InvoiceType.return_ &&
      requireLinkedReturnInvoice &&
      linkedInvoiceNo.trim().isEmpty) {
    errors.add('يجب ربط فاتورة المرتجع بفاتورة مبيعات أصلية مرحّلة.');
  }

  bool needsRx = false;
  bool needsControlled = false;
  final requestedByBatch = <String, int>{};
  final returnedByKey = <String, int>{};

  for (int i = 0; i < lines.length; i++) {
    final line = lines[i];
    final drug = drugs.where((d) => d.id == line.drugId).firstOrNull;
    final batch = batches.where((b) => b.id == line.batchId).firstOrNull;
    final rowLabel = 'السطر ${i + 1}';

    if (drug == null) {
      errors.add('$rowLabel: الدواء غير موجود.');
      continue;
    }
    if (!line.qty.isFinite ||
        !line.bonusQty.isFinite ||
        !line.unitPrice.isFinite ||
        line.qty < 0 ||
        line.bonusQty < 0 ||
        line.unitPrice < 0) {
      errors.add('$rowLabel (${drug.tradeName}): لا يُسمح بكميات أو أسعار سالبة أو غير صالحة.');
      continue;
    }
    if (line.qty <= 0 && line.bonusQty <= 0) {
      errors.add('$rowLabel (${drug.tradeName}): يجب أن تكون الكمية أكبر من صفر.');
    }
    if (drug.controlLevel == DrugControlLevel.rx) needsRx = true;
    if (drug.controlLevel == DrugControlLevel.controlled) needsControlled = true;

    final lineBase = toBaseUnits(drug, line.qty + line.bonusQty, line.unit);
    if (batch == null) {
      errors.add('$rowLabel (${drug.tradeName}): لم يتم اختيار تشغيلة صالحة.');
      continue;
    }

    if (invoiceType != InvoiceType.return_) {
      if (batch.quarantined || classifyExpiry(batch.expiryDate, refDateIso) == ExpiryStatus.expired) {
        errors.add(
          '$rowLabel (${drug.tradeName}): التشغيلة ${batch.batchNo} منتهية الصلاحية أو محجورة ويُمنع بيعها.',
        );
      }
      requestedByBatch[batch.id] = (requestedByBatch[batch.id] ?? 0) + lineBase;
    } else {
      final key = '${line.drugId}::${line.batchId}';
      returnedByKey[key] = (returnedByKey[key] ?? 0) + lineBase;
    }
  }

  if (invoiceType != InvoiceType.return_) {
    for (final entry in requestedByBatch.entries) {
      final batch = batches.where((b) => b.id == entry.key).firstOrNull;
      final drug = batch != null ? drugs.where((d) => d.id == batch.drugId).firstOrNull : null;
      if (batch != null && drug != null && entry.value > batch.baseUnitsQty) {
        errors.add(
          'الكمية المطلوبة من ${drug.tradeName} (تشغيلة ${batch.batchNo}) تتجاوز المتاح (${formatBrokenStock(drug, batch.baseUnitsQty)}).',
        );
      }
    }
  } else if (linkedInvoiceNo.trim().isNotEmpty && allInvoices.isNotEmpty) {
    final linkedNo = linkedInvoiceNo.trim();
    final orig = allInvoices
        .where((i) => i.status == 'posted' && i.invoiceType != InvoiceType.return_ && i.invoiceNo == linkedNo)
        .firstOrNull;
    if (orig == null) {
      errors.add('الفاتورة الأصلية المرتبطة ($linkedNo) غير موجودة أو غير مرحّلة.');
    } else {
      final remainingByKey = computeRemainingReturnableQtyByKey(
        originalInvoice: orig,
        allInvoices: allInvoices,
        drugs: drugs,
        excludeInvoiceId: invoiceId,
      );
      for (final entry in returnedByKey.entries) {
        final parts = entry.key.split('::');
        final drug = drugs.where((d) => d.id == parts[0]).firstOrNull;
        final batch = batches.where((b) => b.id == parts[1]).firstOrNull;
        final remaining = remainingByKey[entry.key] ?? 0;
        if (entry.value > remaining) {
          errors.add(
            'الكمية المرتجعة من ${drug?.tradeName ?? 'الصنف'} (تشغيلة ${batch?.batchNo ?? parts[1]}) تتجاوز الكمية المتبقية القابلة للإرجاع في الفاتورة $linkedNo.',
          );
        }
      }
    }
  }

  if (invoiceType != InvoiceType.return_) {
    if (needsControlled && (doctorName.trim().isEmpty || prescriptionNo.trim().isEmpty)) {
      errors.add('تتضمن الفاتورة دواءً مراقباً: يجب إدخال اسم الطبيب ورقم الوصفة الطبية.');
    } else if (needsRx && prescriptionNo.trim().isEmpty) {
      errors.add('تتضمن الفاتورة دواءً بوصفة طبية: يرجى تسجيل رقم الوصفة الطبية في تبويب «التأمين والوصفة».');
    }
  }

  if (invoiceType == InvoiceType.insurance && insuranceCompany.trim().isEmpty) {
    errors.add('لفاتورة التأمين الطبي: يرجى تحديد شركة التأمين.');
  }

  final hasCredit = invoiceType == InvoiceType.credit ||
      paymentMethod.contains('آجل') ||
      (paymentSplit != null && paymentSplit.credit > 0);
  if (hasCredit) {
    final cust = customerName.trim();
    if (cust.isEmpty || cust == 'عميل نقدي') {
      errors.add('لا يمكن ترحيل فاتورة آجلة باسم «عميل نقدي» — يرجى إدخال اسم العميل أو المريض الفعلي.');
    }
  }

  if (paymentMethod == 'مختلط') {
    final totals = calculateInvoiceTotals(
      lines,
      discountPercent,
      extraFees,
      invoiceType,
      insurancePercent,
    );
    final sp = paymentSplit;
    final sum = sp != null ? roundMoney(sp.cash + sp.transfer + sp.credit) : -1.0;
    if (sp == null ||
        !sp.cash.isFinite ||
        !sp.transfer.isFinite ||
        !sp.credit.isFinite ||
        sp.cash < 0 ||
        sp.transfer < 0 ||
        sp.credit < 0 ||
        (sum - totals.patientPayable).abs() > 0.01) {
      errors.add(
        'في الدفع المختلط يجب أن يساوي مجموع (نقد + تحويل + آجل) صافي المستحق (${formatMoney(totals.patientPayable)}).',
      );
    }
  }

  return ValidationResult(ok: errors.isEmpty, errors: errors);
}

List<PharmacyBatch> applyInvoiceToBatches(
  List<PharmacyBatch> batches,
  PharmacyInvoice invoice,
  List<PharmacyDrug> drugs,
) {
  final deltaByBatch = <String, int>{};
  final sign = invoice.invoiceType == InvoiceType.return_ ? 1 : -1;
  for (final line in invoice.lines) {
    final drug = drugs.where((d) => d.id == line.drugId).firstOrNull;
    if (drug == null) continue;
    final base = toBaseUnits(drug, line.qty + line.bonusQty, line.unit);
    deltaByBatch[line.batchId] = (deltaByBatch[line.batchId] ?? 0) + (sign * base);
  }
  return batches.map((b) {
    final delta = deltaByBatch[b.id];
    if (delta == null) return b;
    return b.copyWith(baseUnitsQty: math.max(0, b.baseUnitsQty + delta));
  }).toList();
}

bool isPharmacyActivity(String? activity) {
  if (activity == null) return false;
  final normalized = activity
      .trim()
      .toLowerCase()
      .replaceAll(RegExp(r'[\u064B-\u065F]'), '')
      .replaceAll(RegExp(r'[أإآ]'), 'ا')
      .replaceAll('ة', 'ه');

  return normalized.contains('صيدلي') ||
      normalized.contains('صيدلاني') ||
      normalized.contains('صيدليات') ||
      normalized.contains('دوائي') ||
      normalized.contains('ادويه') ||
      normalized.contains('مستودع ادويه') ||
      normalized.contains('مستلزمات طبيه') ||
      normalized.contains('pharmacy') ||
      normalized.contains('pharma') ||
      normalized.contains('drugstore') ||
      normalized.contains('chemist') ||
      normalized.contains('medical supplies');
}

ShiftSummary computeShiftSummary(
  List<PharmacyInvoice> invoices, [
  String? dateFilter,
  String? sinceIso,
]) {
  int invoiceCount = 0;
  double cashSales = 0.0;
  double transferSales = 0.0;
  double creditSales = 0.0;
  double insuranceShare = 0.0;
  double returnsTotal = 0.0;
  double cashReturns = 0.0;

  final cutoff = (sinceIso != null && sinceIso.trim().isNotEmpty)
      ? DateTime.tryParse(sinceIso.trim())
      : null;

  for (final inv in invoices) {
    if (inv.status != 'posted') continue;
    if (dateFilter != null && inv.date != dateFilter) continue;
    if (cutoff != null) {
      final invTs = DateTime.tryParse(inv.enteredAt.trim()) ??
          DateTime.tryParse(inv.updatedAt.trim());
      if (invTs != null && !invTs.isAfter(cutoff)) continue;
      if (invTs == null &&
          inv.enteredAt.trim().isNotEmpty &&
          inv.enteredAt.trim().compareTo(sinceIso!.trim()) <= 0) {
        continue;
      }
    }
    invoiceCount++;

    final t = calculateInvoiceTotals(
      inv.lines,
      inv.discountPercent,
      inv.extraFees,
      inv.invoiceType,
      inv.insurancePercent,
    );

    if (inv.invoiceType == InvoiceType.return_) {
      returnsTotal += t.patientPayable;
      if (inv.paymentSplit != null) {
        cashReturns += math.max(0.0, inv.paymentSplit!.cash);
      } else if (!inv.paymentMethod.contains('آجل') &&
          !inv.paymentMethod.contains('تحويل') &&
          !inv.paymentMethod.contains('بطاق')) {
        cashReturns += t.patientPayable;
      }
      continue;
    }

    if (inv.invoiceType == InvoiceType.insurance) {
      insuranceShare += t.insuranceShare;
    }

    if (inv.paymentSplit != null) {
      cashSales += math.max(0.0, inv.paymentSplit!.cash);
      transferSales += math.max(0.0, inv.paymentSplit!.transfer);
      creditSales += math.max(0.0, inv.paymentSplit!.credit);
    } else if (inv.invoiceType == InvoiceType.credit || inv.paymentMethod.contains('آجل')) {
      creditSales += t.patientPayable;
    } else if (inv.paymentMethod.contains('تحويل') || inv.paymentMethod.contains('بطاق')) {
      transferSales += t.patientPayable;
    } else {
      cashSales += t.patientPayable;
    }
  }

  return ShiftSummary(
    invoiceCount: invoiceCount,
    cashSales: roundMoney(cashSales),
    transferSales: roundMoney(transferSales),
    creditSales: roundMoney(creditSales),
    insuranceShare: roundMoney(insuranceShare),
    returnsTotal: roundMoney(returnsTotal),
    cashReturns: roundMoney(cashReturns),
    expectedCash: roundMoney(cashSales - cashReturns),
  );
}

List<PharmacyBatch> applySupplierReturnToBatches(
  List<PharmacyBatch> batches,
  String batchId,
  num baseUnitsToDeduct,
) {
  final deduct = math.max(0, baseUnitsToDeduct.round());
  return batches.map((b) {
    if (b.id != batchId) return b;
    return b.copyWith(baseUnitsQty: math.max(0, b.baseUnitsQty - deduct));
  }).toList();
}

List<PharmacyBatch> applyStocktakeToBatch(
  List<PharmacyBatch> batches,
  String batchId,
  num countedBaseUnits,
) {
  final safeCount = math.max(0, countedBaseUnits.round());
  return batches.map((b) {
    if (b.id != batchId) return b;
    return b.copyWith(baseUnitsQty: safeCount);
  }).toList();
}

Map<String, dynamic> computeStocktakeVariance(
  num bookBaseUnits,
  num countedBaseUnits,
  num buyPricePerBox,
  num unitsPerBox,
) {
  final diffBaseUnits = countedBaseUnits.round() - bookBaseUnits.round();
  final perBox = math.max(1, unitsPerBox.round());
  final costImpact = roundMoney((diffBaseUnits / perBox) * math.max(0.0, buyPricePerBox.toDouble()));
  return {
    'diffBaseUnits': diffBaseUnits,
    'costImpact': costImpact,
  };
}

List<DrugProfitabilityRow> buildProfitabilityRows(
  List<PharmacyDrug> drugs,
  List<PharmacyBatch> batches,
  List<PharmacyInvoice> invoices, [
  String? refDateIso,
]) {
  final soldBase = <String, int>{};
  final rev = <String, double>{};
  final cogs = <String, double>{};

  for (final inv in invoices) {
    if (inv.status != 'posted') continue;
    final sign = inv.invoiceType == InvoiceType.return_ ? -1 : 1;
    final invTotals = calculateInvoiceTotals(
      inv.lines,
      inv.discountPercent,
      inv.extraFees,
      inv.invoiceType,
      inv.insurancePercent,
    );
    final discountFactor = invTotals.subtotal > 0 ? (invTotals.afterDiscount / invTotals.subtotal) : 1.0;

    for (final line in inv.lines) {
      final drug = drugs.where((d) => d.id == line.drugId).firstOrNull;
      if (drug == null) continue;
      final perBox = baseUnitsPerBox(drug);
      final billedBase = toBaseUnits(drug, line.qty, line.unit);
      final totalOutBase = toBaseUnits(drug, line.qty + line.bonusQty, line.unit);
      final batch = batches.where((b) => b.id == line.batchId).firstOrNull;
      final batchBoxCost = batch != null ? batch.buyPricePerBox : drug.buyPriceBox;

      soldBase[drug.id] = (soldBase[drug.id] ?? 0) + (sign * billedBase);
      rev[drug.id] = (rev[drug.id] ?? 0.0) + (sign * line.qty * line.unitPrice * discountFactor);
      cogs[drug.id] = (cogs[drug.id] ?? 0.0) + (sign * ((totalOutBase / perBox) * batchBoxCost));
    }
  }

  final rows = drugs.map((drug) {
    final perBox = baseUnitsPerBox(drug);
    final soldQty = math.max(0, soldBase[drug.id] ?? 0);
    final revenue = roundMoney(math.max(0.0, rev[drug.id] ?? 0.0));
    final estimatedCost = roundMoney(math.max(0.0, cogs[drug.id] ?? 0.0));
    final grossProfit = roundMoney(revenue - estimatedCost);
    final marginPercent = revenue > 0 ? roundMoney((grossProfit / revenue) * 100.0) : 0.0;

    final sellableBatches = batches.where((b) {
      return b.drugId == drug.id &&
          !b.quarantined &&
          b.baseUnitsQty > 0 &&
          classifyExpiry(b.expiryDate, refDateIso) != ExpiryStatus.expired;
    }).toList();

    final stockBaseQty = sellableBatches.fold<int>(0, (s, b) => s + b.baseUnitsQty);
    final stockCostValue = roundMoney(
      sellableBatches.fold<double>(0.0, (s, b) => s + (b.baseUnitsQty / perBox) * b.buyPricePerBox),
    );
    final fefo = pickFefoBatchForSale(batches, drug.id, refDateIso);
    final isSlowMoving = soldQty == 0 && stockBaseQty > 0;

    return DrugProfitabilityRow(
      drug: drug,
      soldBaseQty: soldQty,
      revenue: revenue,
      estimatedCost: estimatedCost,
      grossProfit: grossProfit,
      marginPercent: marginPercent,
      stockBaseQty: stockBaseQty,
      stockCostValue: stockCostValue,
      earliestExpiry: fefo?.expiryDate,
      isSlowMoving: isSlowMoving,
    );
  }).toList();

  rows.sort((a, b) => b.grossProfit.compareTo(a.grossProfit));
  return rows;
}
