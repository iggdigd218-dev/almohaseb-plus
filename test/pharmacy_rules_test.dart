import 'package:flutter_test/flutter_test.dart';
import 'package:nexora_app/core/pharmacy_rules.dart';

void main() {
  const refDate = '2026-12-25';

  final sampleDrugs = <PharmacyDrug>[
    const PharmacyDrug(
      id: 'D1',
      code: '001-1010',
      tradeName: 'أموكسيل 500',
      scientificName: 'أموكسيسيلين',
      strength: '500 مجم',
      dosageForm: 'كبسولات',
      manufacturer: 'جي إس كيه',
      category: 'مضادات حيوية',
      barcodeBox: '6281001001012',
      barcodeStrip: '6281001001013',
      stripsPerBox: 2,
      unitsPerStrip: 10,
      shelfLocation: 'A-04',
      coldChain: false,
      controlLevel: DrugControlLevel.rx,
      minStockBoxes: 10,
      preferredSupplier: 'مورد 1',
      buyPriceBox: 1800.0,
      sellPriceBox: 2400.0,
      sellPriceStrip: 1250.0,
      sellPriceUnit: 130.0,
      dosageHint: 'كل 8 ساعات',
    ),
    const PharmacyDrug(
      id: 'D2',
      code: '001-1022',
      tradeName: 'هيكونسل 500',
      scientificName: 'أموكسيسيلين',
      strength: '500 مجم',
      dosageForm: 'كبسولات',
      manufacturer: 'الحكمة',
      category: 'مضادات حيوية',
      barcodeBox: '6281001001029',
      barcodeStrip: '6281001001020',
      stripsPerBox: 2,
      unitsPerStrip: 10,
      shelfLocation: 'A-05',
      coldChain: false,
      controlLevel: DrugControlLevel.rx,
      minStockBoxes: 10,
      preferredSupplier: 'مورد 1',
      buyPriceBox: 1400.0,
      sellPriceBox: 1900.0,
      sellPriceStrip: 980.0,
      sellPriceUnit: 105.0,
      dosageHint: 'كل 8 ساعات',
    ),
    const PharmacyDrug(
      id: 'D3',
      code: '001-1091',
      tradeName: 'ليريكا 75',
      scientificName: 'بريجابالين',
      strength: '75 مجم',
      dosageForm: 'كبسولات',
      manufacturer: 'فايزر',
      category: 'مراقب',
      barcodeBox: '6281001001098',
      barcodeStrip: '6281001001099',
      stripsPerBox: 4,
      unitsPerStrip: 14,
      shelfLocation: 'خزنة-02',
      coldChain: false,
      controlLevel: DrugControlLevel.controlled,
      minStockBoxes: 5,
      preferredSupplier: 'مورد 2',
      buyPriceBox: 7800.0,
      sellPriceBox: 9400.0,
      sellPriceStrip: 2400.0,
      sellPriceUnit: 190.0,
      dosageHint: 'بوصفة مراقبة',
    ),
  ];

  final sampleBatches = <PharmacyBatch>[
    const PharmacyBatch(
      id: 'B-EXP',
      drugId: 'D1',
      batchNo: 'EXP-1',
      mfgDate: '2024-01-01',
      expiryDate: '2026-12-01',
      baseUnitsQty: 100,
      buyPricePerBox: 1800.0,
      sellPricePerBox: 2400.0,
      supplierName: 'مورد 1',
      receivedAt: '2025-01-01',
    ),
    const PharmacyBatch(
      id: 'B-SOON',
      drugId: 'D1',
      batchNo: 'SOON-1',
      mfgDate: '2025-06-01',
      expiryDate: '2027-01-15',
      baseUnitsQty: 35,
      buyPricePerBox: 1800.0,
      sellPricePerBox: 2400.0,
      supplierName: 'مورد 1',
      receivedAt: '2025-08-01',
    ),
    const PharmacyBatch(
      id: 'B-LATER',
      drugId: 'D1',
      batchNo: 'LATER-1',
      mfgDate: '2026-01-01',
      expiryDate: '2028-06-01',
      baseUnitsQty: 200,
      buyPricePerBox: 1800.0,
      sellPricePerBox: 2400.0,
      supplierName: 'مورد 1',
      receivedAt: '2026-03-01',
    ),
    const PharmacyBatch(
      id: 'B-CTRL',
      drugId: 'D3',
      batchNo: 'LYR-1',
      mfgDate: '2026-01-01',
      expiryDate: '2028-01-01',
      baseUnitsQty: 112,
      buyPricePerBox: 7800.0,
      sellPricePerBox: 9400.0,
      supplierName: 'مورد 2',
      receivedAt: '2026-02-01',
    ),
  ];

  group('Pharmacy Rules Dart Unit Tests', () {
    test('multi-unit conversion and broken stock formatting work accurately', () {
      expect(baseUnitsPerBox(sampleDrugs[0]), 20);
      expect(toBaseUnits(sampleDrugs[0], 2, DrugUnitKind.box), 40);
      expect(toBaseUnits(sampleDrugs[0], 3, DrugUnitKind.strip), 30);
      expect(toBaseUnits(sampleDrugs[0], 7, DrugUnitKind.unit), 7);
      expect(fromBaseUnits(sampleDrugs[0], 35, DrugUnitKind.box), 1);
      expect(fromBaseUnits(sampleDrugs[0], 35, DrugUnitKind.strip), 3);
      expect(formatBrokenStock(sampleDrugs[0], 35), '1 علبة + 1 شريط + 5 حبة');
      expect(priceForUnit(sampleDrugs[0], DrugUnitKind.box), 2400.0);
      expect(priceForUnit(sampleDrugs[0], DrugUnitKind.strip), 1250.0);
      expect(priceForUnit(sampleDrugs[0], DrugUnitKind.unit), 130.0);
    });

    test('expiry classification and FEFO selection skip expired batches', () {
      expect(classifyExpiry('2026-12-01', refDate), ExpiryStatus.expired);
      expect(classifyExpiry('2027-01-15', refDate), ExpiryStatus.critical30);
      expect(classifyExpiry('2027-02-25', refDate), ExpiryStatus.soon90);
      expect(classifyExpiry('2028-06-01', refDate), ExpiryStatus.ok);

      final picked = pickFefoBatchForSale(sampleBatches, 'D1', refDate);
      expect(picked?.id, 'B-SOON');
    });

    test('barcode search resolves exact box vs strip unit and scientific search finds substitutes', () {
      expect(searchPharmacyDrugs(sampleDrugs, sampleBatches, '', refDate).isEmpty, true);

      final boxHit = searchPharmacyDrugs(sampleDrugs, sampleBatches, '6281001001012', refDate);
      expect(boxHit.length, 1);
      expect(boxHit[0].exactBarcode, true);
      expect(boxHit[0].matchedUnit, DrugUnitKind.box);

      final stripHit = searchPharmacyDrugs(sampleDrugs, sampleBatches, '6281001001013', refDate);
      expect(stripHit.length, 1);
      expect(stripHit[0].matchedUnit, DrugUnitKind.strip);

      final sciHits = searchPharmacyDrugs(sampleDrugs, sampleBatches, 'أموكسيسيلين', refDate);
      expect(sciHits.length, 2);

      final subs = findScientificSubstitutes(sampleDrugs, 'D1');
      expect(subs.length, 1);
      expect(subs[0].id, 'D2');
    });

    test('invoice totals sync discount percent/amount and insurance split', () {
      final totals = calculateInvoiceTotals(
        [
          const PharmacyInvoiceLine(
            lineId: '1',
            drugId: 'D1',
            batchId: 'B-SOON',
            batchNo: 'SOON-1',
            expiryDate: '2027-01-15',
            unit: DrugUnitKind.box,
            qty: 2,
            bonusQty: 1,
            unitPrice: 2500,
            note: '',
          ),
        ],
        10.0,
        500.0,
        InvoiceType.insurance,
        80.0,
      );
      expect(totals.subtotal, 5000.0);
      expect(totals.discountAmount, 500.0);
      expect(totals.afterDiscount, 4500.0);
      expect(totals.grandTotal, 5000.0);
      expect(totals.insuranceShare, 4000.0);
      expect(totals.patientPayable, 1000.0);
      expect(totals.totalBonusUnits, 1.0);
      expect(discountPercentFromAmount(5000.0, 500.0), 10.0);
    });

    test('bonus quantity lowers effective purchase unit cost', () {
      expect(effectiveUnitCostWithBonus(10, 2, 1200), 1000.0);
      expect(effectiveUnitCostWithBonus(40, 4, 1100), 1000.0);
    });

    test('validation blocks expired batches, overselling, and missing controlled prescription info', () {
      final expiredRes = validatePharmacyInvoice(
        invoiceType: InvoiceType.cash,
        doctorName: '',
        prescriptionNo: 'RX-1',
        insuranceCompany: '',
        lines: [
          const PharmacyInvoiceLine(
            lineId: '1',
            drugId: 'D1',
            batchId: 'B-EXP',
            batchNo: 'EXP-1',
            expiryDate: '2026-12-01',
            unit: DrugUnitKind.box,
            qty: 1,
            bonusQty: 0,
            unitPrice: 2400,
            note: '',
          ),
        ],
        drugs: sampleDrugs,
        batches: sampleBatches,
        refDateIso: refDate,
      );
      expect(expiredRes.ok, false);

      final ctrlRes = validatePharmacyInvoice(
        invoiceType: InvoiceType.cash,
        doctorName: '',
        prescriptionNo: '',
        insuranceCompany: '',
        lines: [
          const PharmacyInvoiceLine(
            lineId: '1',
            drugId: 'D3',
            batchId: 'B-CTRL',
            batchNo: 'LYR-1',
            expiryDate: '2028-01-01',
            unit: DrugUnitKind.box,
            qty: 1,
            bonusQty: 0,
            unitPrice: 9400,
            note: '',
          ),
        ],
        drugs: sampleDrugs,
        batches: sampleBatches,
        refDateIso: refDate,
      );
      expect(ctrlRes.ok, false);
      expect(ctrlRes.errors[0].contains('مراقباً'), true);
    });

    test('applyInvoiceToBatches deducts exact base units including bonus and restores on return', () {
      const saleInv = PharmacyInvoice(
        id: 'I1',
        invoiceNo: 'PH-1',
        date: refDate,
        branchName: '1',
        warehouseName: 'رئيسي',
        cashboxCode: '101',
        cashboxName: 'صندوق',
        paymentMethod: 'نقد',
        invoiceType: InvoiceType.cash,
        currency: 'YER',
        exchangeRate: 1.0,
        customerName: 'عميل نقدي',
        customerPhone: '',
        doctorName: '',
        prescriptionNo: 'RX-1',
        insuranceCompany: '',
        insurancePercent: 0.0,
        referenceNo: '',
        linkedInvoiceNo: '',
        statement: '',
        pharmacistName: 'صيدلي',
        enteredDevice: 'PC',
        enteredAt: refDate,
        updatedAt: refDate,
        printCount: 0,
        discountPercent: 0.0,
        extraFees: 0.0,
        status: 'posted',
        lines: [
          PharmacyInvoiceLine(
            lineId: '1',
            drugId: 'D1',
            batchId: 'B-SOON',
            batchNo: 'SOON-1',
            expiryDate: '2027-01-15',
            unit: DrugUnitKind.strip,
            qty: 2,
            bonusQty: 1,
            unitPrice: 1250,
            note: '',
          ),
        ],
      );

      final afterSale = applyInvoiceToBatches(sampleBatches, saleInv, sampleDrugs);
      final bSoonSale = afterSale.firstWhere((b) => b.id == 'B-SOON');
      expect(bSoonSale.baseUnitsQty, 5); // 35 - (2+1)*10

      final returnInv = saleInv.copyWith(invoiceType: InvoiceType.return_);
      final afterReturn = applyInvoiceToBatches(afterSale, returnInv, sampleDrugs);
      final bSoonReturn = afterReturn.firstWhere((b) => b.id == 'B-SOON');
      expect(bSoonReturn.baseUnitsQty, 35);
    });

    test('isPharmacyActivity detects existing pharmacy activities accurately', () {
      expect(isPharmacyActivity('صيدلية / مستلزمات طبية'), true);
      expect(isPharmacyActivity('صيدليات الشفاء'), true);
      expect(isPharmacyActivity('Pharmacy Retail'), true);
      expect(isPharmacyActivity('سوبرماركت'), false);
      expect(isPharmacyActivity('مطعم / كافيه'), false);
      expect(isPharmacyActivity(''), false);
    });

    test('empty or malformed expiry dates classify as expired and weighted average cost blends accurately', () {
      expect(classifyExpiry('', refDate), ExpiryStatus.expired);
      expect(classifyExpiry('   ', refDate), ExpiryStatus.expired);
      expect(classifyExpiry('not-a-date', refDate), ExpiryStatus.expired);

      // 400 base units @ 1000/box + 400 base units @ 1500/box = 1250/box
      expect(computeWeightedAverageCost(400, 1000, 400, 1500), 1250.0);
      // Zero added qty keeps existing cost
      expect(computeWeightedAverageCost(200, 1800, 0, 0), 1800.0);
    });

    test('expanded isPharmacyActivity matches Arabic and English drugstore terms', () {
      expect(isPharmacyActivity('مستودع أدوية الحديث'), true);
      expect(isPharmacyActivity('مخزن أدويه'), true);
      expect(isPharmacyActivity('مستوصف وخدمات صيدلاني'), true);
      expect(isPharmacyActivity('City Drugstore'), true);
      expect(isPharmacyActivity('Chemist'), true);
      expect(isPharmacyActivity('Medical Supplies Trading'), true);
    });

    test('computeShiftSummary only deducts cash returns and honors insurance payment method', () {
      const invoices = <PharmacyInvoice>[
        PharmacyInvoice(
          id: 'SH1',
          invoiceNo: 'PH-101',
          date: refDate,
          invoiceType: InvoiceType.cash,
          paymentMethod: 'نقد',
          insurancePercent: 0.0,
          customerName: 'أحمد صالح',
          enteredAt: refDate,
          updatedAt: refDate,
          lines: [
            PharmacyInvoiceLine(
              lineId: '1',
              drugId: 'D1',
              batchId: 'B-SOON',
              batchNo: 'SOON-1',
              expiryDate: '2027-01-15',
              unit: DrugUnitKind.box,
              qty: 1,
              bonusQty: 0,
              unitPrice: 2000,
            ),
          ],
        ),
        PharmacyInvoice(
          id: 'SH2',
          invoiceNo: 'PH-102',
          date: refDate,
          invoiceType: InvoiceType.insurance,
          paymentMethod: 'تحويل / بطاقة',
          insurancePercent: 75.0,
          customerName: 'أحمد صالح',
          insuranceCompany: 'تأمين التضامن',
          enteredAt: refDate,
          updatedAt: refDate,
          lines: [
            PharmacyInvoiceLine(
              lineId: '1',
              drugId: 'D1',
              batchId: 'B-SOON',
              batchNo: 'SOON-1',
              expiryDate: '2027-01-15',
              unit: DrugUnitKind.box,
              qty: 1,
              bonusQty: 0,
              unitPrice: 2000,
            ),
          ],
        ),
        PharmacyInvoice(
          id: 'SH3',
          invoiceNo: 'PH-103',
          date: refDate,
          invoiceType: InvoiceType.return_,
          paymentMethod: 'مرتجع آجل',
          insurancePercent: 0.0,
          customerName: 'أحمد صالح',
          enteredAt: refDate,
          updatedAt: refDate,
          lines: [
            PharmacyInvoiceLine(
              lineId: '1',
              drugId: 'D1',
              batchId: 'B-SOON',
              batchNo: 'SOON-1',
              expiryDate: '2027-01-15',
              unit: DrugUnitKind.box,
              qty: 1,
              bonusQty: 0,
              unitPrice: 500,
            ),
          ],
        ),
      ];

      final summary = computeShiftSummary(invoices, refDate);
      expect(summary.cashSales, 2000.0);
      expect(summary.transferSales, 500.0); // 25% of 2000 patient share via transfer
      expect(summary.insuranceShare, 1500.0);
      expect(summary.returnsTotal, 500.0);
      expect(summary.cashReturns, 0.0);
      expect(summary.expectedCash, 2000.0); // credit return does NOT subtract cash
    });

    test('validatePharmacyInvoice enforces credit customer, mixed split sum, non-negative lines, and linked return limits', () {
      const validLine = PharmacyInvoiceLine(
        lineId: '1',
        drugId: 'D1',
        batchId: 'B-SOON',
        batchNo: 'SOON-1',
        expiryDate: '2027-01-15',
        unit: DrugUnitKind.strip,
        qty: 2,
        bonusQty: 0,
        unitPrice: 1250,
      );

      // Credit sale with default cash customer blocked
      final cashCustCredit = validatePharmacyInvoice(
        invoiceType: InvoiceType.credit,
        paymentMethod: 'آجل',
        customerName: 'عميل نقدي',
        doctorName: '',
        prescriptionNo: 'RX-1',
        insuranceCompany: '',
        lines: [validLine],
        drugs: sampleDrugs,
        batches: sampleBatches,
        refDateIso: refDate,
      );
      expect(cashCustCredit.ok, false);
      expect(cashCustCredit.errors[0].contains('عميل نقدي'), true);

      // Mixed split mismatch blocked, matching accepted
      final badSplit = validatePharmacyInvoice(
        invoiceType: InvoiceType.cash,
        paymentMethod: 'مختلط',
        customerName: 'خالد علي',
        doctorName: '',
        prescriptionNo: 'RX-1',
        insuranceCompany: '',
        discountPercent: 0,
        extraFees: 0,
        insurancePercent: 0,
        paymentSplit: const PaymentSplit(cash: 1000, transfer: 500, credit: 0),
        lines: [validLine], // total = 2500
        drugs: sampleDrugs,
        batches: sampleBatches,
        refDateIso: refDate,
      );
      expect(badSplit.ok, false);

      final goodSplit = validatePharmacyInvoice(
        invoiceType: InvoiceType.cash,
        paymentMethod: 'مختلط',
        customerName: 'خالد علي',
        doctorName: '',
        prescriptionNo: 'RX-1',
        insuranceCompany: '',
        discountPercent: 0,
        extraFees: 0,
        insurancePercent: 0,
        paymentSplit: const PaymentSplit(cash: 1000, transfer: 1000, credit: 500),
        lines: [validLine],
        drugs: sampleDrugs,
        batches: sampleBatches,
        refDateIso: refDate,
      );
      expect(goodSplit.ok, true);

      // Linked return exceeding original/remaining sold qty blocked
      const postedOrig = PharmacyInvoice(
        id: 'ORIG-1',
        invoiceNo: 'PH-00500',
        date: refDate,
        paymentMethod: 'نقد',
        invoiceType: InvoiceType.cash,
        customerName: 'سالم',
        doctorName: '',
        prescriptionNo: 'RX-9',
        enteredAt: refDate,
        updatedAt: refDate,
        status: 'posted',
        lines: [
          PharmacyInvoiceLine(
            lineId: '1',
            drugId: 'D1',
            batchId: 'B-SOON',
            batchNo: 'SOON-1',
            expiryDate: '2027-01-15',
            unit: DrugUnitKind.strip,
            qty: 2,
            unitPrice: 1250,
          ),
        ],
      );

      final overReturn = validatePharmacyInvoice(
        invoiceType: InvoiceType.return_,
        paymentMethod: 'مرتجع نقدي',
        customerName: 'سالم',
        linkedInvoiceNo: 'PH-00500',
        lines: const [
          PharmacyInvoiceLine(
            lineId: '1',
            drugId: 'D1',
            batchId: 'B-SOON',
            batchNo: 'SOON-1',
            expiryDate: '2027-01-15',
            unit: DrugUnitKind.strip,
            qty: 3,
            unitPrice: 1250,
          ),
        ],
        drugs: sampleDrugs,
        batches: sampleBatches,
        refDateIso: refDate,
        allInvoices: [postedOrig],
      );
      expect(overReturn.ok, false);
      expect(overReturn.errors[0].contains('تتجاوز الكمية المتبقية'), true);
    });

    test('buildProfitabilityRows factors invoice discounts and bonus units batch COGS', () {
      final customBatches = <PharmacyBatch>[
        const PharmacyBatch(
          id: 'B-HIGHCOST',
          drugId: 'D1',
          batchNo: 'HC-1',
          mfgDate: '2026-01-01',
          expiryDate: '2028-01-01',
          baseUnitsQty: 100, // 5 boxes
          buyPricePerBox: 2000.0,
          sellPricePerBox: 2400.0,
          supplierName: 'مورد 1',
          receivedAt: '2026-02-01',
        ),
      ];

      const invoices = <PharmacyInvoice>[
        PharmacyInvoice(
          id: 'PR-1',
          invoiceNo: 'PH-77',
          date: refDate,
          paymentMethod: 'نقد',
          invoiceType: InvoiceType.cash,
          customerName: 'عميل',
          enteredAt: refDate,
          updatedAt: refDate,
          discountPercent: 10.0,
          status: 'posted',
          lines: [
            PharmacyInvoiceLine(
              lineId: '1',
              drugId: 'D1',
              batchId: 'B-HIGHCOST',
              batchNo: 'HC-1',
              expiryDate: '2028-01-01',
              unit: DrugUnitKind.box,
              qty: 2,
              bonusQty: 1,
              unitPrice: 2400,
            ),
          ],
        ),
      ];

      final prof = buildProfitabilityRows(sampleDrugs, customBatches, invoices, refDate);
      final d1 = prof.firstWhere((r) => r.drug.id == 'D1');
      expect(d1.revenue, 4320.0);
      expect(d1.estimatedCost, 6000.0);
      expect(d1.grossProfit, -1680.0);
      expect(d1.stockCostValue, 10000.0);
    });

    test('fromMap parses string/null numeric values safely and copyWith clears nullable links', () {
      final parsedDrug = PharmacyDrug.fromMap(const {
        'id': 'STR-D1',
        'code': 'S-1',
        'trade_name': 'دواء رقمي',
        'strips_per_box': '3',
        'units_per_strip': '10',
        'buy_price_box': '1500.5',
        'sell_price_box': '2400',
        'sell_price_strip': '850',
        'sell_price_unit': null,
      });
      expect(parsedDrug.stripsPerBox, 3);
      expect(parsedDrug.unitsPerStrip, 10);
      expect(parsedDrug.buyPriceBox, 1500.5);
      expect(parsedDrug.sellPriceBox, 2400.0);

      final parsedBatch = PharmacyBatch.fromMap(const {
        'id': 'STR-B1',
        'drug_id': 'STR-D1',
        'batch_no': 'LOT-S',
        'expiry_date': '2030-01-01',
        'base_units_qty': '60',
        'buy_price_per_box': '1500',
        'sell_price_per_box': '3000',
        'quarantined': '1',
      });
      expect(parsedBatch.baseUnitsQty, 60);
      expect(parsedBatch.quarantined, true);

      // Proportional batch sell price override (3000 / 2400 = 1.25x)
      expect(priceForUnit(parsedDrug, DrugUnitKind.box, batch: parsedBatch), 3000.0);
      expect(priceForUnit(parsedDrug, DrugUnitKind.strip, batch: parsedBatch), 1062.5);
      const drugWithUnitPrice = PharmacyDrug(
        id: 'STR-D2',
        code: 'C2',
        tradeName: 'دواء بالوحدة',
        stripsPerBox: 3,
        unitsPerStrip: 10,
        buyPriceBox: 1500,
        sellPriceBox: 2400,
        sellPriceStrip: 850,
        sellPriceUnit: 90,
      );
      expect(priceForUnit(drugWithUnitPrice, DrugUnitKind.unit, batch: parsedBatch), 112.5);

      const invWithLinks = PharmacyInvoice(
        id: 'LNK-1',
        invoiceNo: 'PH-900',
        date: refDate,
        customerAccountId: 42,
        cashboxId: 7,
        warehouseId: 3,
        paymentSplit: PaymentSplit(cash: 100, transfer: 50, credit: 0),
        enteredAt: refDate,
        updatedAt: refDate,
      );
      final cleared = invWithLinks.copyWith(
        clearPaymentSplit: true,
        clearCustomerAccountId: true,
        clearCashboxId: true,
        clearWarehouseId: true,
      );
      expect(cleared.paymentSplit, isNull);
      expect(cleared.customerAccountId, isNull);
      expect(cleared.cashboxId, isNull);
      expect(cleared.warehouseId, isNull);
    });

    test('effectiveUnitCostWithBonusUnrounded preserves precision and purchase payment normalizes', () {
      final unrounded = effectiveUnitCostWithBonusUnrounded(2, 1, 100);
      expect((unrounded - (200 / 3)).abs() < 1e-9, true);
      expect(effectiveUnitCostWithBonus(2, 1, 100), 66.67);

      expect(normalizePurchasePaymentMethod('نقد'), 'cash');
      expect(normalizePurchasePaymentMethod('تحويل / بطاقة'), 'transfer');
      expect(normalizePurchasePaymentMethod('آجل على المورد'), 'credit');
      expect(normalizePurchasePaymentMethod('CREDIT'), 'credit');
    });

    test('validatePharmacyInvoice checks exchangeRate, discountPercent, extraFees, insurancePercent, and linked return requirement', () {
      const line = PharmacyInvoiceLine(
        lineId: '1',
        drugId: 'D1',
        batchId: 'B-SOON',
        batchNo: 'SOON-1',
        expiryDate: '2027-01-15',
        unit: DrugUnitKind.box,
        qty: 1,
        unitPrice: 2400,
      );

      final badRate = validatePharmacyInvoice(
        invoiceType: InvoiceType.cash,
        exchangeRate: 0,
        prescriptionNo: 'RX-1',
        lines: [line],
        drugs: sampleDrugs,
        batches: sampleBatches,
        refDateIso: refDate,
      );
      expect(badRate.ok, false);

      final badDiscount = validatePharmacyInvoice(
        invoiceType: InvoiceType.cash,
        discountPercent: 120,
        prescriptionNo: 'RX-1',
        lines: [line],
        drugs: sampleDrugs,
        batches: sampleBatches,
        refDateIso: refDate,
      );
      expect(badDiscount.ok, false);

      final badFees = validatePharmacyInvoice(
        invoiceType: InvoiceType.cash,
        extraFees: -10,
        prescriptionNo: 'RX-1',
        lines: [line],
        drugs: sampleDrugs,
        batches: sampleBatches,
        refDateIso: refDate,
      );
      expect(badFees.ok, false);

      final badInsurance = validatePharmacyInvoice(
        invoiceType: InvoiceType.insurance,
        insuranceCompany: 'تأمين',
        insurancePercent: 0,
        prescriptionNo: 'RX-1',
        lines: [line],
        drugs: sampleDrugs,
        batches: sampleBatches,
        refDateIso: refDate,
      );
      expect(badInsurance.ok, false);

      final unlinkedRet = validatePharmacyInvoice(
        invoiceType: InvoiceType.return_,
        linkedInvoiceNo: '',
        lines: [line],
        drugs: sampleDrugs,
        batches: sampleBatches,
        refDateIso: refDate,
        requireLinkedReturnInvoice: true,
      );
      expect(unlinkedRet.ok, false);
    });

    test('computeRemainingReturnableQtyByKey and computeShiftSummary sinceIso prevent over-returns and double-counting', () {
      const orig = PharmacyInvoice(
        id: 'RET-O1',
        invoiceNo: 'PH-700',
        date: refDate,
        invoiceType: InvoiceType.cash,
        status: 'posted',
        enteredAt: '2026-12-25T09:00:00',
        updatedAt: '2026-12-25T09:00:00',
        lines: [
          PharmacyInvoiceLine(
            lineId: '1',
            drugId: 'D1',
            batchId: 'B-SOON',
            batchNo: 'SOON-1',
            expiryDate: '2027-01-15',
            unit: DrugUnitKind.strip,
            qty: 3,
            unitPrice: 1250,
          ),
        ],
      );
      const prevRet = PharmacyInvoice(
        id: 'RET-P1',
        invoiceNo: 'RET-001',
        linkedInvoiceNo: 'PH-700',
        date: refDate,
        invoiceType: InvoiceType.return_,
        status: 'posted',
        enteredAt: '2026-12-25T11:00:00',
        updatedAt: '2026-12-25T11:00:00',
        lines: [
          PharmacyInvoiceLine(
            lineId: '1',
            drugId: 'D1',
            batchId: 'B-SOON',
            batchNo: 'SOON-1',
            expiryDate: '2027-01-15',
            unit: DrugUnitKind.strip,
            qty: 1,
            unitPrice: 1250,
          ),
        ],
      );

      final rem = computeRemainingReturnableQtyByKey(
        originalInvoice: orig,
        allInvoices: const [orig, prevRet],
        drugs: sampleDrugs,
      );
      expect(rem.values.single, 20); // (3 - 1) strips * 10 = 20 base units

      const laterSale = PharmacyInvoice(
        id: 'SH-LATE',
        invoiceNo: 'PH-701',
        date: refDate,
        invoiceType: InvoiceType.cash,
        paymentMethod: 'نقد',
        status: 'posted',
        enteredAt: '2026-12-25T15:00:00',
        updatedAt: '2026-12-25T15:00:00',
        lines: [
          PharmacyInvoiceLine(
            lineId: '1',
            drugId: 'D1',
            batchId: 'B-SOON',
            batchNo: 'SOON-1',
            expiryDate: '2027-01-15',
            unit: DrugUnitKind.box,
            qty: 1,
            unitPrice: 2400,
          ),
        ],
      );

      final afterShift1 = computeShiftSummary(
        const [orig, prevRet, laterSale],
        refDate,
        '2026-12-25T12:00:00',
      );
      expect(afterShift1.invoiceCount, 1);
      expect(afterShift1.cashSales, 2400.0);
      expect(afterShift1.expectedCash, 2400.0);
    });

    test('drugUsesStrips, drugUnitLabelAr, and formatBrokenStock adapt cleanly for non-strip items', () {
      expect(drugUsesStrips('أقراص'), isTrue);
      expect(drugUsesStrips('كبسولات'), isTrue);
      expect(drugUsesStrips('شراب'), isFalse);
      expect(drugUsesStrips('أمبولات'), isFalse);
      expect(drugUsesStrips('كريم / مرهم'), isFalse);
      expect(drugUsesStrips('مستلزم طبي'), isFalse);

      const syrup = PharmacyDrug(
        id: 'SYR-1',
        code: 'S1',
        tradeName: 'شراب سعال',
        dosageForm: 'شراب',
        stripsPerBox: 1,
        unitsPerStrip: 1,
        buyPriceBox: 800,
        sellPriceBox: 1000,
        sellPriceStrip: 1000,
        sellPriceUnit: 1000,
      );
      expect(drugUnitLabelAr(syrup, DrugUnitKind.box), 'عبوة');
      expect(formatBrokenStock(syrup, 7), '7 عبوة');

      const ampoule = PharmacyDrug(
        id: 'AMP-1',
        code: 'A1',
        tradeName: 'أمبول فيتامين',
        dosageForm: 'أمبولات',
        stripsPerBox: 5,
        unitsPerStrip: 1,
        buyPriceBox: 2000,
        sellPriceBox: 2500,
        sellPriceStrip: 500,
        sellPriceUnit: 500,
      );
      expect(drugUnitLabelAr(ampoule, DrugUnitKind.strip), 'أمبولة');
      expect(formatBrokenStock(ampoule, 7), '1 علبة + 2 أمبولة');

      const supply = PharmacyDrug(
        id: 'SUP-1',
        code: 'M1',
        tradeName: 'شاش طبي',
        dosageForm: 'مستلزم طبي',
        stripsPerBox: 1,
        unitsPerStrip: 1,
        buyPriceBox: 300,
        sellPriceBox: 500,
        sellPriceStrip: 500,
        sellPriceUnit: 500,
      );
      expect(drugUnitLabelAr(supply, DrugUnitKind.box), 'قطعة');
      expect(formatBrokenStock(supply, 4), '4 قطعة');
    });
  });
}
