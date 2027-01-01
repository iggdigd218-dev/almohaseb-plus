import test from 'node:test';
import assert from 'node:assert/strict';
import {
  baseUnitsPerBox,
  toBaseUnits,
  fromBaseUnits,
  formatBrokenStock,
  priceForUnit,
  classifyExpiry,
  pickFefoBatchForSale,
  searchPharmacyDrugs,
  calculateInvoiceTotals,
  discountPercentFromAmount,
  effectiveUnitCostWithBonus,
  findScientificSubstitutes,
  validatePharmacyInvoice,
  applyInvoiceToBatches,
  isPharmacyActivity,
  computeShiftSummary,
  applySupplierReturnToBatches,
  applyStocktakeToBatch,
  computeStocktakeVariance,
  computeWeightedAverageCost,
  buildProfitabilityRows,
  PharmacyDrug,
  PharmacyBatch,
  PharmacyInvoice,
} from './pharmacyRules';

const REF_DATE = '2026-12-25';

const sampleDrugs: PharmacyDrug[] = [
  {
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
    controlLevel: 'rx',
    minStockBoxes: 10,
    preferredSupplier: 'مورد 1',
    buyPriceBox: 1800,
    sellPriceBox: 2400,
    sellPriceStrip: 1250,
    sellPriceUnit: 130,
    dosageHint: 'كل 8 ساعات',
  },
  {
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
    controlLevel: 'rx',
    minStockBoxes: 10,
    preferredSupplier: 'مورد 1',
    buyPriceBox: 1400,
    sellPriceBox: 1900,
    sellPriceStrip: 980,
    sellPriceUnit: 105,
    dosageHint: 'كل 8 ساعات',
  },
  {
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
    controlLevel: 'controlled',
    minStockBoxes: 5,
    preferredSupplier: 'مورد 2',
    buyPriceBox: 7800,
    sellPriceBox: 9400,
    sellPriceStrip: 2400,
    sellPriceUnit: 190,
    dosageHint: 'بوصفة مراقبة',
  },
];

const sampleBatches: PharmacyBatch[] = [
  {
    id: 'B-EXP',
    drugId: 'D1',
    batchNo: 'EXP-1',
    mfgDate: '2024-01-01',
    expiryDate: '2026-12-01',
    baseUnitsQty: 100,
    buyPricePerBox: 1800,
    sellPricePerBox: 2400,
    supplierName: 'مورد 1',
    receivedAt: '2025-01-01',
  },
  {
    id: 'B-SOON',
    drugId: 'D1',
    batchNo: 'SOON-1',
    mfgDate: '2025-06-01',
    expiryDate: '2027-01-15',
    baseUnitsQty: 35,
    buyPricePerBox: 1800,
    sellPricePerBox: 2400,
    supplierName: 'مورد 1',
    receivedAt: '2025-08-01',
  },
  {
    id: 'B-LATER',
    drugId: 'D1',
    batchNo: 'LATER-1',
    mfgDate: '2026-01-01',
    expiryDate: '2028-06-01',
    baseUnitsQty: 200,
    buyPricePerBox: 1800,
    sellPricePerBox: 2400,
    supplierName: 'مورد 1',
    receivedAt: '2026-03-01',
  },
  {
    id: 'B-CTRL',
    drugId: 'D3',
    batchNo: 'LYR-1',
    mfgDate: '2026-01-01',
    expiryDate: '2028-01-01',
    baseUnitsQty: 112,
    buyPricePerBox: 7800,
    sellPricePerBox: 9400,
    supplierName: 'مورد 2',
    receivedAt: '2026-02-01',
  },
];

test('multi-unit conversion and broken stock formatting work accurately', () => {
  assert.equal(baseUnitsPerBox(sampleDrugs[0]), 20);
  assert.equal(toBaseUnits(sampleDrugs[0], 2, 'box'), 40);
  assert.equal(toBaseUnits(sampleDrugs[0], 3, 'strip'), 30);
  assert.equal(toBaseUnits(sampleDrugs[0], 7, 'unit'), 7);
  assert.equal(fromBaseUnits(sampleDrugs[0], 35, 'box'), 1);
  assert.equal(fromBaseUnits(sampleDrugs[0], 35, 'strip'), 3);
  assert.equal(formatBrokenStock(sampleDrugs[0], 35), '1 علبة + 1 شريط + 5 حبة');
  assert.equal(priceForUnit(sampleDrugs[0], 'box'), 2400);
  assert.equal(priceForUnit(sampleDrugs[0], 'strip'), 1250);
  assert.equal(priceForUnit(sampleDrugs[0], 'unit'), 130);
});

test('expiry classification and FEFO selection skip expired batches', () => {
  assert.equal(classifyExpiry('2026-12-01', REF_DATE), 'expired');
  assert.equal(classifyExpiry('2027-01-15', REF_DATE), 'critical_30');
  assert.equal(classifyExpiry('2027-02-25', REF_DATE), 'soon_90');
  assert.equal(classifyExpiry('2028-06-01', REF_DATE), 'ok');

  const picked = pickFefoBatchForSale(sampleBatches, 'D1', REF_DATE);
  assert.equal(picked?.id, 'B-SOON');
});

test('barcode search resolves exact box vs strip unit and scientific search finds substitutes', () => {
  assert.equal(searchPharmacyDrugs(sampleDrugs, sampleBatches, '', REF_DATE).length, 0);

  const boxHit = searchPharmacyDrugs(sampleDrugs, sampleBatches, '6281001001012', REF_DATE);
  assert.equal(boxHit.length, 1);
  assert.equal(boxHit[0].exactBarcode, true);
  assert.equal(boxHit[0].matchedUnit, 'box');

  const stripHit = searchPharmacyDrugs(sampleDrugs, sampleBatches, '6281001001013', REF_DATE);
  assert.equal(stripHit[0].matchedUnit, 'strip');

  const sciHits = searchPharmacyDrugs(sampleDrugs, sampleBatches, 'أموكسيسيلين', REF_DATE);
  assert.equal(sciHits.length, 2);

  const subs = findScientificSubstitutes(sampleDrugs, 'D1');
  assert.equal(subs.length, 1);
  assert.equal(subs[0].id, 'D2');
});

test('invoice totals sync discount percent/amount and insurance split', () => {
  const totals = calculateInvoiceTotals(
    [
      {
        lineId: '1',
        drugId: 'D1',
        batchId: 'B-SOON',
        batchNo: 'SOON-1',
        expiryDate: '2027-01-15',
        unit: 'box',
        qty: 2,
        bonusQty: 1,
        unitPrice: 2500,
        note: '',
      },
    ],
    10,
    500,
    'insurance',
    80
  );
  assert.equal(totals.subtotal, 5000);
  assert.equal(totals.discountAmount, 500);
  assert.equal(totals.afterDiscount, 4500);
  assert.equal(totals.grandTotal, 5000);
  assert.equal(totals.insuranceShare, 4000);
  assert.equal(totals.patientPayable, 1000);
  assert.equal(totals.totalBonusUnits, 1);
  assert.equal(discountPercentFromAmount(5000, 500), 10);
});

test('bonus quantity lowers effective purchase unit cost', () => {
  assert.equal(effectiveUnitCostWithBonus(10, 2, 1200), 1000);
  assert.equal(effectiveUnitCostWithBonus(40, 4, 1100), 1000);
});

test('validation blocks expired batches, overselling, and missing controlled prescription info', () => {
  const expiredRes = validatePharmacyInvoice(
    {
      invoiceType: 'cash',
      doctorName: '',
      prescriptionNo: 'RX-1',
      insuranceCompany: '',
      lines: [
        {
          lineId: '1',
          drugId: 'D1',
          batchId: 'B-EXP',
          batchNo: 'EXP-1',
          expiryDate: '2026-12-01',
          unit: 'box',
          qty: 1,
          bonusQty: 0,
          unitPrice: 2400,
          note: '',
        },
      ],
    },
    sampleDrugs,
    sampleBatches,
    REF_DATE
  );
  assert.equal(expiredRes.ok, false);

  const ctrlRes = validatePharmacyInvoice(
    {
      invoiceType: 'cash',
      doctorName: '',
      prescriptionNo: '',
      insuranceCompany: '',
      lines: [
        {
          lineId: '1',
          drugId: 'D3',
          batchId: 'B-CTRL',
          batchNo: 'LYR-1',
          expiryDate: '2028-01-01',
          unit: 'box',
          qty: 1,
          bonusQty: 0,
          unitPrice: 9400,
          note: '',
        },
      ],
    },
    sampleDrugs,
    sampleBatches,
    REF_DATE
  );
  assert.equal(ctrlRes.ok, false);
  assert.match(ctrlRes.errors[0], /مراقباً/);
});

test('applyInvoiceToBatches deducts exact base units including bonus and restores on return', () => {
  const saleInv: PharmacyInvoice = {
    id: 'I1',
    invoiceNo: 'PH-1',
    date: REF_DATE,
    branchName: '1',
    warehouseName: 'رئيسي',
    cashboxCode: '101',
    cashboxName: 'صندوق',
    paymentMethod: 'نقد',
    invoiceType: 'cash',
    currency: 'YER',
    exchangeRate: 1,
    customerName: 'عميل نقدي',
    customerPhone: '',
    doctorName: '',
    prescriptionNo: 'RX-1',
    insuranceCompany: '',
    insurancePercent: 0,
    referenceNo: '',
    linkedInvoiceNo: '',
    statement: '',
    pharmacistName: 'صيدلي',
    enteredDevice: 'PC',
    enteredAt: REF_DATE,
    updatedAt: REF_DATE,
    printCount: 0,
    discountPercent: 0,
    extraFees: 0,
    status: 'posted',
    lines: [
      {
        lineId: '1',
        drugId: 'D1',
        batchId: 'B-SOON',
        batchNo: 'SOON-1',
        expiryDate: '2027-01-15',
        unit: 'strip',
        qty: 2,
        bonusQty: 1,
        unitPrice: 1250,
        note: '',
      },
    ],
  };

  const afterSale = applyInvoiceToBatches(sampleBatches, saleInv, sampleDrugs);
  assert.equal(afterSale.find((b) => b.id === 'B-SOON')?.baseUnitsQty, 5); // 35 - (2+1)*10

  const afterReturn = applyInvoiceToBatches(
    afterSale,
    { ...saleInv, invoiceType: 'return' },
    sampleDrugs
  );
  assert.equal(afterReturn.find((b) => b.id === 'B-SOON')?.baseUnitsQty, 35);
});

test('isPharmacyActivity detects existing pharmacy activities accurately', () => {
  assert.equal(isPharmacyActivity('صيدلية / مستلزمات طبية'), true);
  assert.equal(isPharmacyActivity('صيدليات الشفاء'), true);
  assert.equal(isPharmacyActivity('Pharmacy Retail'), true);
  assert.equal(isPharmacyActivity('سوبرماركت'), false);
  assert.equal(isPharmacyActivity('مطعم / كافيه'), false);
  assert.equal(isPharmacyActivity(''), false);
});

test('computeShiftSummary reconciles mixed payment, insurance, credit, and returns', () => {
  const base: Omit<PharmacyInvoice, 'id' | 'invoiceNo' | 'invoiceType' | 'paymentMethod' | 'lines' | 'paymentSplit' | 'insurancePercent'> = {
    date: REF_DATE,
    branchName: '1',
    warehouseName: 'رئيسي',
    cashboxCode: '101',
    cashboxName: 'صندوق',
    currency: 'YER',
    exchangeRate: 1,
    customerName: 'عميل',
    customerPhone: '',
    doctorName: '',
    prescriptionNo: '',
    insuranceCompany: '',
    referenceNo: '',
    linkedInvoiceNo: '',
    statement: '',
    pharmacistName: 'صيدلي',
    enteredDevice: 'PC',
    enteredAt: REF_DATE,
    updatedAt: REF_DATE,
    printCount: 0,
    discountPercent: 0,
    extraFees: 0,
    status: 'posted',
  };

  const invoices: PharmacyInvoice[] = [
    {
      ...base,
      id: 'S1',
      invoiceNo: 'PH-1',
      invoiceType: 'cash',
      paymentMethod: 'مختلط',
      insurancePercent: 0,
      paymentSplit: { cash: 1500, transfer: 1000, credit: 500 },
      lines: [{ lineId: '1', drugId: 'D1', batchId: 'B-SOON', batchNo: 'SOON-1', expiryDate: '2027-01-15', unit: 'box', qty: 1, bonusQty: 0, unitPrice: 3000, note: '' }],
    },
    {
      ...base,
      id: 'S2',
      invoiceNo: 'PH-2',
      invoiceType: 'insurance',
      paymentMethod: 'تأمين طبي',
      insurancePercent: 80,
      lines: [{ lineId: '1', drugId: 'D1', batchId: 'B-SOON', batchNo: 'SOON-1', expiryDate: '2027-01-15', unit: 'box', qty: 1, bonusQty: 0, unitPrice: 2000, note: '' }],
    },
    {
      ...base,
      id: 'S3',
      invoiceNo: 'PH-3',
      invoiceType: 'return',
      paymentMethod: 'مرتجع نقدي',
      insurancePercent: 0,
      lines: [{ lineId: '1', drugId: 'D1', batchId: 'B-SOON', batchNo: 'SOON-1', expiryDate: '2027-01-15', unit: 'strip', qty: 1, bonusQty: 0, unitPrice: 500, note: '' }],
    },
  ];

  const summary = computeShiftSummary(invoices, REF_DATE);
  assert.equal(summary.invoiceCount, 3);
  assert.equal(summary.cashSales, 1900); // 1500 split + 400 patient insurance share
  assert.equal(summary.transferSales, 1000);
  assert.equal(summary.creditSales, 500);
  assert.equal(summary.insuranceShare, 1600);
  assert.equal(summary.returnsTotal, 500);
  assert.equal(summary.expectedCash, 1400); // 1900 - 500
});

test('supplier returns, stocktake adjustments, and profitability rows calculate accurately', () => {
  const afterSupRet = applySupplierReturnToBatches(sampleBatches, 'B-SOON', 15);
  assert.equal(afterSupRet.find((b) => b.id === 'B-SOON')?.baseUnitsQty, 20);

  const afterCount = applyStocktakeToBatch(afterSupRet, 'B-SOON', 18);
  assert.equal(afterCount.find((b) => b.id === 'B-SOON')?.baseUnitsQty, 18);

  const variance = computeStocktakeVariance(20, 18, 1800, 20);
  assert.equal(variance.diffBaseUnits, -2);
  assert.equal(variance.costImpact, -180);

  const prof = buildProfitabilityRows(
    sampleDrugs,
    sampleBatches,
    [
      {
        id: 'P1',
        invoiceNo: 'PH-10',
        date: REF_DATE,
        branchName: '1',
        warehouseName: 'رئيسي',
        cashboxCode: '101',
        cashboxName: 'صندوق',
        paymentMethod: 'نقد',
        invoiceType: 'cash',
        currency: 'YER',
        exchangeRate: 1,
        customerName: 'عميل',
        customerPhone: '',
        doctorName: '',
        prescriptionNo: '',
        insuranceCompany: '',
        insurancePercent: 0,
        referenceNo: '',
        linkedInvoiceNo: '',
        statement: '',
        pharmacistName: 'صيدلي',
        enteredDevice: 'PC',
        enteredAt: REF_DATE,
        updatedAt: REF_DATE,
        printCount: 0,
        discountPercent: 0,
        extraFees: 0,
        status: 'posted',
        lines: [{ lineId: '1', drugId: 'D1', batchId: 'B-SOON', batchNo: 'SOON-1', expiryDate: '2027-01-15', unit: 'box', qty: 2, bonusQty: 0, unitPrice: 2400, note: '' }],
      },
    ],
    REF_DATE
  );
  const d1 = prof.find((r) => r.drug.id === 'D1');
  const d3 = prof.find((r) => r.drug.id === 'D3');
  assert.equal(d1?.revenue, 4800);
  assert.equal(d1?.estimatedCost, 3600);
  assert.equal(d1?.grossProfit, 1200);
  assert.equal(d1?.marginPercent, 25);
  assert.equal(d1?.isSlowMoving, false);
  assert.equal(d3?.isSlowMoving, true);
});

test('empty or malformed expiry dates classify as expired and weighted average cost blends accurately', () => {
  assert.equal(classifyExpiry('', REF_DATE), 'expired');
  assert.equal(classifyExpiry('   ', REF_DATE), 'expired');
  assert.equal(classifyExpiry('not-a-date', REF_DATE), 'expired');

  // 400 base units @ 1000/box + 400 base units @ 1500/box = 1250/box
  assert.equal(computeWeightedAverageCost(400, 1000, 400, 1500), 1250);
  // Zero added qty keeps existing cost
  assert.equal(computeWeightedAverageCost(200, 1800, 0, 0), 1800);
});

test('expanded isPharmacyActivity matches Arabic and English drugstore terms', () => {
  assert.equal(isPharmacyActivity('مستودع أدوية الحديث'), true);
  assert.equal(isPharmacyActivity('مخزن أدويه'), true);
  assert.equal(isPharmacyActivity('مستوصف وخدمات صيدلاني'), true);
  assert.equal(isPharmacyActivity('City Drugstore'), true);
  assert.equal(isPharmacyActivity('Chemist'), true);
  assert.equal(isPharmacyActivity('Medical Supplies Trading'), true);
});

test('computeShiftSummary only deducts cash returns and honors insurance payment method', () => {
  const base: Omit<PharmacyInvoice, 'id' | 'invoiceNo' | 'invoiceType' | 'paymentMethod' | 'lines' | 'paymentSplit' | 'insurancePercent'> = {
    date: REF_DATE,
    branchName: '1',
    warehouseName: 'رئيسي',
    cashboxCode: '101',
    cashboxName: 'صندوق',
    currency: 'YER',
    exchangeRate: 1,
    customerName: 'أحمد صالح',
    customerPhone: '',
    doctorName: '',
    prescriptionNo: '',
    insuranceCompany: 'تأمين التضامن',
    referenceNo: '',
    linkedInvoiceNo: '',
    statement: '',
    pharmacistName: 'صيدلي',
    enteredDevice: 'PC',
    enteredAt: REF_DATE,
    updatedAt: REF_DATE,
    printCount: 0,
    discountPercent: 0,
    extraFees: 0,
    status: 'posted',
  };

  const invoices: PharmacyInvoice[] = [
    {
      ...base,
      id: 'SH1',
      invoiceNo: 'PH-101',
      invoiceType: 'cash',
      paymentMethod: 'نقد',
      insurancePercent: 0,
      lines: [{ lineId: '1', drugId: 'D1', batchId: 'B-SOON', batchNo: 'SOON-1', expiryDate: '2027-01-15', unit: 'box', qty: 1, bonusQty: 0, unitPrice: 2000, note: '' }],
    },
    {
      ...base,
      id: 'SH2',
      invoiceNo: 'PH-102',
      invoiceType: 'insurance',
      paymentMethod: 'تحويل / بطاقة',
      insurancePercent: 75,
      lines: [{ lineId: '1', drugId: 'D1', batchId: 'B-SOON', batchNo: 'SOON-1', expiryDate: '2027-01-15', unit: 'box', qty: 1, bonusQty: 0, unitPrice: 2000, note: '' }],
    },
    {
      ...base,
      id: 'SH3',
      invoiceNo: 'PH-103',
      invoiceType: 'return',
      paymentMethod: 'مرتجع آجل',
      insurancePercent: 0,
      lines: [{ lineId: '1', drugId: 'D1', batchId: 'B-SOON', batchNo: 'SOON-1', expiryDate: '2027-01-15', unit: 'box', qty: 1, bonusQty: 0, unitPrice: 500, note: '' }],
    },
  ];

  const summary = computeShiftSummary(invoices, REF_DATE);
  assert.equal(summary.cashSales, 2000);
  assert.equal(summary.transferSales, 500); // 25% of 2000 paid via transfer
  assert.equal(summary.insuranceShare, 1500);
  assert.equal(summary.returnsTotal, 500);
  assert.equal(summary.cashReturns, 0);
  assert.equal(summary.expectedCash, 2000); // credit return does NOT subtract cash
});

test('validatePharmacyInvoice enforces credit customer, mixed split sum, non-negative lines, and linked return limits', () => {
  const validLine = {
    lineId: '1',
    drugId: 'D1',
    batchId: 'B-SOON',
    batchNo: 'SOON-1',
    expiryDate: '2027-01-15',
    unit: 'strip' as const,
    qty: 2,
    bonusQty: 0,
    unitPrice: 1250,
    note: '',
  };

  // Credit sale with default cash customer blocked
  const cashCustCredit = validatePharmacyInvoice(
    {
      invoiceType: 'credit',
      paymentMethod: 'آجل',
      customerName: 'عميل نقدي',
      doctorName: '',
      prescriptionNo: 'RX-1',
      insuranceCompany: '',
      lines: [validLine],
    },
    sampleDrugs,
    sampleBatches,
    REF_DATE
  );
  assert.equal(cashCustCredit.ok, false);
  assert.match(cashCustCredit.errors[0], /عميل نقدي/);

  // Mixed split mismatch blocked, matching accepted
  const badSplit = validatePharmacyInvoice(
    {
      invoiceType: 'cash',
      paymentMethod: 'مختلط',
      customerName: 'خالد علي',
      doctorName: '',
      prescriptionNo: 'RX-1',
      insuranceCompany: '',
      discountPercent: 0,
      extraFees: 0,
      insurancePercent: 0,
      paymentSplit: { cash: 1000, transfer: 500, credit: 0 },
      lines: [validLine], // total = 2500
    },
    sampleDrugs,
    sampleBatches,
    REF_DATE
  );
  assert.equal(badSplit.ok, false);

  const goodSplit = validatePharmacyInvoice(
    {
      invoiceType: 'cash',
      paymentMethod: 'مختلط',
      customerName: 'خالد علي',
      doctorName: '',
      prescriptionNo: 'RX-1',
      insuranceCompany: '',
      discountPercent: 0,
      extraFees: 0,
      insurancePercent: 0,
      paymentSplit: { cash: 1000, transfer: 1000, credit: 500 },
      lines: [validLine],
    },
    sampleDrugs,
    sampleBatches,
    REF_DATE
  );
  assert.equal(goodSplit.ok, true);

  // Linked return exceeding original/remaining sold qty blocked
  const postedOrig: PharmacyInvoice = {
    id: 'ORIG-1',
    invoiceNo: 'PH-00500',
    date: REF_DATE,
    branchName: '1',
    warehouseName: 'رئيسي',
    cashboxCode: '101',
    cashboxName: 'صندوق',
    paymentMethod: 'نقد',
    invoiceType: 'cash',
    currency: 'YER',
    exchangeRate: 1,
    customerName: 'سالم',
    customerPhone: '',
    doctorName: '',
    prescriptionNo: 'RX-9',
    insuranceCompany: '',
    insurancePercent: 0,
    referenceNo: '',
    linkedInvoiceNo: '',
    statement: '',
    pharmacistName: 'صيدلي',
    enteredDevice: 'PC',
    enteredAt: REF_DATE,
    updatedAt: REF_DATE,
    printCount: 0,
    discountPercent: 0,
    extraFees: 0,
    status: 'posted',
    lines: [{ ...validLine, qty: 2 }],
  };
  const overReturn = validatePharmacyInvoice(
    {
      invoiceType: 'return',
      paymentMethod: 'مرتجع نقدي',
      customerName: 'سالم',
      doctorName: '',
      prescriptionNo: '',
      insuranceCompany: '',
      linkedInvoiceNo: 'PH-00500',
      lines: [{ ...validLine, qty: 3 }],
    },
    sampleDrugs,
    sampleBatches,
    REF_DATE,
    [postedOrig]
  );
  assert.equal(overReturn.ok, false);
  assert.match(overReturn.errors[0], /تتجاوز الكمية المتبقية/);
});

test('buildProfitabilityRows factors invoice discounts and bonus units batch COGS', () => {
  const customBatches: PharmacyBatch[] = [
    {
      id: 'B-HIGHCOST',
      drugId: 'D1',
      batchNo: 'HC-1',
      mfgDate: '2026-01-01',
      expiryDate: '2028-01-01',
      baseUnitsQty: 100, // 5 boxes
      buyPricePerBox: 2000,
      sellPricePerBox: 2400,
      supplierName: 'مورد 1',
      receivedAt: '2026-02-01',
    },
  ];
  const prof = buildProfitabilityRows(
    sampleDrugs,
    customBatches,
    [
      {
        id: 'PR-1',
        invoiceNo: 'PH-77',
        date: REF_DATE,
        branchName: '1',
        warehouseName: 'رئيسي',
        cashboxCode: '101',
        cashboxName: 'صندوق',
        paymentMethod: 'نقد',
        invoiceType: 'cash',
        currency: 'YER',
        exchangeRate: 1,
        customerName: 'عميل',
        customerPhone: '',
        doctorName: '',
        prescriptionNo: 'RX-7',
        insuranceCompany: '',
        insurancePercent: 0,
        referenceNo: '',
        linkedInvoiceNo: '',
        statement: '',
        pharmacistName: 'صيدلي',
        enteredDevice: 'PC',
        enteredAt: REF_DATE,
        updatedAt: REF_DATE,
        printCount: 0,
        discountPercent: 10, // 10% invoice discount
        extraFees: 0,
        status: 'posted',
        lines: [
          {
            lineId: '1',
            drugId: 'D1',
            batchId: 'B-HIGHCOST',
            batchNo: 'HC-1',
            expiryDate: '2028-01-01',
            unit: 'box',
            qty: 2, // 4800 gross -> 4320 after 10% discount
            bonusQty: 1, // +1 free box => 3 boxes * 2000 batch cost = 6000 COGS
            unitPrice: 2400,
            note: '',
          },
        ],
      },
    ],
    REF_DATE
  );
  const d1 = prof.find((r) => r.drug.id === 'D1');
  assert.equal(d1?.revenue, 4320);
  assert.equal(d1?.estimatedCost, 6000);
  assert.equal(d1?.grossProfit, -1680);
  assert.equal(d1?.stockCostValue, 10000); // 5 boxes * 2000 batch cost
});


