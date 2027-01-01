// منطق نشاط الصيدليات الخالص (مفصول تماماً عن واجهات العرض لسهولة الاختبار والدقة المحاسبية)

export type DrugUnitKind = 'box' | 'strip' | 'unit';
export type DrugControlLevel = 'otc' | 'rx' | 'controlled';
export type ExpiryStatus = 'expired' | 'critical_30' | 'soon_90' | 'ok';
export type InvoiceType = 'cash' | 'credit' | 'insurance' | 'return';

export interface PharmacyBatch {
  id: string;
  drugId: string;
  batchNo: string;
  mfgDate: string;      // YYYY-MM-DD
  expiryDate: string;   // YYYY-MM-DD
  baseUnitsQty: number; // الكمية بأصغر وحدة (حبة/أمبول/عبوة صغرى)
  buyPricePerBox: number;
  sellPricePerBox: number;
  supplierName: string;
  receivedAt: string;
  quarantined?: boolean;
}

export interface PharmacyDrug {
  id: string;
  code: string;
  tradeName: string;
  scientificName: string;
  strength: string;
  dosageForm: string;       // أقراص، كبسولات، شراب، أمبولات، كريم...
  manufacturer: string;
  category: string;
  barcodeBox: string;
  barcodeStrip: string;
  stripsPerBox: number;     // عدد الأشرطة في العلبة
  unitsPerStrip: number;    // عدد الحبات في الشريط
  shelfLocation: string;    // مثال: A-12 أو ثلاجة-02
  coldChain: boolean;       // يحتاج تبريد (٢ - ٨ م)
  controlLevel: DrugControlLevel;
  minStockBoxes: number;    // حد إعادة الطلب بالعلب
  preferredSupplier: string;
  buyPriceBox: number;
  sellPriceBox: number;
  sellPriceStrip: number;
  sellPriceUnit: number;
  dosageHint: string;
}

export interface PharmacyInvoiceLine {
  lineId: string;
  drugId: string;
  batchId: string;
  batchNo: string;
  expiryDate: string;
  unit: DrugUnitKind;
  qty: number;
  bonusQty: number;
  unitPrice: number;
  note: string;
}

export interface PaymentSplit {
  cash: number;
  transfer: number;
  credit: number;
}

export interface PharmacyInvoice {
  id: string;
  invoiceNo: string;
  date: string;
  branchName: string;
  warehouseName: string;
  cashboxCode: string;
  cashboxName: string;
  paymentMethod: string;
  invoiceType: InvoiceType;
  currency: string;
  exchangeRate: number;
  customerName: string;
  customerPhone: string;
  doctorName: string;
  prescriptionNo: string;
  insuranceCompany: string;
  insurancePercent: number; // نسبة تحمّل شركة التأمين 0..100
  referenceNo: string;
  linkedInvoiceNo: string;
  statement: string;
  pharmacistName: string;
  enteredDevice: string;
  enteredAt: string;
  updatedAt: string;
  printCount: number;
  discountPercent: number;
  extraFees: number;
  paymentSplit?: PaymentSplit;
  status: 'posted' | 'held';
  lines: PharmacyInvoiceLine[];
}

export interface PharmacyPurchaseLine {
  lineId: string;
  drugId: string;
  batchNo: string;
  mfgDate: string;
  expiryDate: string;
  unit: DrugUnitKind;
  qty: number;
  bonusQty: number;
  unitBuyPrice: number;
  sellPriceBox: number;
}

export interface PharmacyPurchase {
  id: string;
  docNo: string;
  supplierInvoiceNo: string;
  supplierName: string;
  warehouseName: string;
  date: string;
  paymentMethod: 'cash' | 'credit';
  notes: string;
  lines: PharmacyPurchaseLine[];
  netTotal: number;
  enteredBy: string;
  enteredAt: string;
}

export interface DisposalRecord {
  id: string;
  docNo: string;
  date: string;
  drugId: string;
  drugName: string;
  batchId: string;
  batchNo: string;
  expiryDate: string;
  baseUnitsQty: number;
  costValue: number;
  reason: string;
  approvedBy: string;
}

export interface PrescriptionLogEntry {
  id: string;
  date: string;
  invoiceNo: string;
  patientName: string;
  doctorName: string;
  prescriptionNo: string;
  drugCode: string;
  drugName: string;
  controlLevel: DrugControlLevel;
  batchNo: string;
  qtyLabel: string;
  pharmacistName: string;
}

export type MovementType =
  | 'sale'
  | 'sale_return'
  | 'purchase'
  | 'supplier_return'
  | 'disposal'
  | 'stocktake';

export interface DrugMovementRecord {
  id: string;
  date: string;
  time: string;
  type: MovementType;
  docNo: string;
  drugId: string;
  drugName: string;
  batchId: string;
  batchNo: string;
  deltaBaseUnits: number;
  balanceAfterBaseUnits: number;
  note: string;
  byUser: string;
}

export interface SupplierReturnRecord {
  id: string;
  docNo: string;
  date: string;
  supplierName: string;
  drugId: string;
  drugName: string;
  batchId: string;
  batchNo: string;
  expiryDate: string;
  boxesQty: number;
  baseUnitsQty: number;
  costValue: number;
  reason: string;
  enteredBy: string;
}

export interface StocktakeAdjustmentRecord {
  id: string;
  docNo: string;
  date: string;
  drugId: string;
  drugName: string;
  batchId: string;
  batchNo: string;
  bookBaseUnits: number;
  countedBaseUnits: number;
  diffBaseUnits: number;
  costImpact: number;
  reason: string;
  approvedBy: string;
}

export interface ShiftCloseRecord {
  id: string;
  docNo: string;
  date: string;
  closedAt: string;
  pharmacistName: string;
  deviceId: string;
  invoiceCount: number;
  cashSales: number;
  transferSales: number;
  creditSales: number;
  insuranceShare: number;
  returnsTotal: number;
  expectedCash: number;
  countedCash: number;
  variance: number;
  notes: string;
}

export function movementTypeLabelAr(type: MovementType): string {
  switch (type) {
    case 'sale':
      return 'بيع';
    case 'sale_return':
      return 'مرتجع بيع';
    case 'purchase':
      return 'شراء';
    case 'supplier_return':
      return 'مرتجع مورد';
    case 'disposal':
      return 'إتلاف';
    case 'stocktake':
      return 'تسوية جرد';
  }
}

export function unitLabelAr(unit: DrugUnitKind): string {
  switch (unit) {
    case 'box':
      return 'علبة';
    case 'strip':
      return 'شريط';
    case 'unit':
      return 'حبة';
  }
}

export function controlLabelAr(level: DrugControlLevel): string {
  switch (level) {
    case 'otc':
      return 'لا وصفي';
    case 'rx':
      return 'بوصفة طبية';
    case 'controlled':
      return 'دواء مراقب';
  }
}

export function invoiceTypeLabelAr(type: InvoiceType): string {
  switch (type) {
    case 'cash':
      return 'مبيعات نقدية';
    case 'credit':
      return 'مبيعات آجلة';
    case 'insurance':
      return 'تأمين طبي';
    case 'return':
      return 'مرتجع مبيعات';
  }
}

/** عدد الوحدات الصغرى (حبة) في العلبة الكاملة */
export function baseUnitsPerBox(drug: Pick<PharmacyDrug, 'stripsPerBox' | 'unitsPerStrip'>): number {
  const strips = Math.max(1, Math.floor(drug.stripsPerBox || 1));
  const units = Math.max(1, Math.floor(drug.unitsPerStrip || 1));
  return strips * units;
}

/** قيمة الشد للوحدة المختارة مقارنةً بأصغر وحدة */
export function packFactorForUnit(
  drug: Pick<PharmacyDrug, 'stripsPerBox' | 'unitsPerStrip'>,
  unit: DrugUnitKind
): number {
  if (unit === 'box') return baseUnitsPerBox(drug);
  if (unit === 'strip') return Math.max(1, Math.floor(drug.unitsPerStrip || 1));
  return 1;
}

/** تحويل كمية بوحدة معينة إلى وحدات صغرى */
export function toBaseUnits(
  drug: Pick<PharmacyDrug, 'stripsPerBox' | 'unitsPerStrip'>,
  qty: number,
  unit: DrugUnitKind
): number {
  if (!Number.isFinite(qty) || qty <= 0) return 0;
  return Math.round(qty * packFactorForUnit(drug, unit));
}

/** تحويل عدد الوحدات الصغرى إلى عرض متاح بالوحدة المطلوبة */
export function fromBaseUnits(
  drug: Pick<PharmacyDrug, 'stripsPerBox' | 'unitsPerStrip'>,
  baseUnitsQty: number,
  unit: DrugUnitKind
): number {
  const factor = packFactorForUnit(drug, unit);
  if (factor <= 0) return 0;
  return Math.floor(Math.max(0, baseUnitsQty) / factor);
}

/** تفكيك الرصيد بالوحدات الصغرى إلى (علبة / شريط / حبة) */
export function formatBrokenStock(
  drug: Pick<PharmacyDrug, 'stripsPerBox' | 'unitsPerStrip'>,
  baseUnitsQty: number
): string {
  const total = Math.max(0, Math.round(baseUnitsQty));
  const perBox = baseUnitsPerBox(drug);
  const perStrip = Math.max(1, Math.floor(drug.unitsPerStrip || 1));
  const boxes = Math.floor(total / perBox);
  const remAfterBox = total % perBox;
  const strips = Math.floor(remAfterBox / perStrip);
  const units = remAfterBox % perStrip;

  const parts: string[] = [];
  if (boxes > 0 || (strips === 0 && units === 0)) parts.push(`${boxes} علبة`);
  if (strips > 0) parts.push(`${strips} شريط`);
  if (units > 0) parts.push(`${units} حبة`);
  return parts.join(' + ');
}

/** السعر الافتراضي للوحدة المختارة */
export function priceForUnit(
  drug: Pick<PharmacyDrug, 'sellPriceBox' | 'sellPriceStrip' | 'sellPriceUnit' | 'stripsPerBox' | 'unitsPerStrip'>,
  unit: DrugUnitKind
): number {
  if (unit === 'box') return drug.sellPriceBox;
  if (unit === 'strip') {
    if (drug.sellPriceStrip > 0) return drug.sellPriceStrip;
    return Math.round((drug.sellPriceBox / Math.max(1, drug.stripsPerBox)) * 100) / 100;
  }
  if (drug.sellPriceUnit > 0) return drug.sellPriceUnit;
  return Math.round((drug.sellPriceBox / baseUnitsPerBox(drug)) * 100) / 100;
}

/** عدد الأيام المتبقية حتى انتهاء الصلاحية */
export function daysUntilExpiry(expiryDate: string, refDateIso = todayIso()): number {
  if (!expiryDate || !expiryDate.trim()) return -1;
  const exp = Date.parse(`${expiryDate.slice(0, 10)}T00:00:00Z`);
  const ref = Date.parse(`${refDateIso.slice(0, 10)}T00:00:00Z`);
  if (!Number.isFinite(exp) || !Number.isFinite(ref)) return -1;
  return Math.floor((exp - ref) / 86_400_000);
}

export function classifyExpiry(expiryDate: string, refDateIso = todayIso()): ExpiryStatus {
  const days = daysUntilExpiry(expiryDate, refDateIso);
  if (days < 0) return 'expired';
  if (days <= 30) return 'critical_30';
  if (days <= 90) return 'soon_90';
  return 'ok';
}

export function expiryStatusLabelAr(status: ExpiryStatus): string {
  switch (status) {
    case 'expired':
      return 'منتهي — محجور';
    case 'critical_30':
      return 'حرج (أقل من 30 يوماً)';
    case 'soon_90':
      return 'قريب الانتهاء (90 يوماً)';
    case 'ok':
      return 'ساري';
  }
}

export function todayIso(): string {
  const now = new Date();
  const y = now.getFullYear();
  const m = String(now.getMonth() + 1).padStart(2, '0');
  const d = String(now.getDate()).padStart(2, '0');
  return `${y}-${m}-${d}`;
}

/** ترتيب التشغيلات حسب قاعدة الأقرب صلاحية أولاً (FEFO) */
export function sortBatchesFEFO(batches: PharmacyBatch[]): PharmacyBatch[] {
  return [...batches].sort((a, b) => a.expiryDate.localeCompare(b.expiryDate));
}

/** اختيار أنسب تشغيلة صالحة للبيع تلقائياً (تستبعد المنتهية والمحجورة والفارغة) */
export function pickFefoBatchForSale(
  batches: PharmacyBatch[],
  drugId: string,
  refDateIso = todayIso()
): PharmacyBatch | null {
  const candidates = sortBatchesFEFO(
    batches.filter(
      (b) =>
        b.drugId === drugId &&
        !b.quarantined &&
        b.baseUnitsQty > 0 &&
        classifyExpiry(b.expiryDate, refDateIso) !== 'expired'
    )
  );
  return candidates[0] ?? null;
}

/** إجمالي الوحدات الصغرى المتاحة للبيع (يستبعد المنتهي والمحجور) */
export function sellableBaseUnits(
  batches: PharmacyBatch[],
  drugId: string,
  refDateIso = todayIso()
): number {
  return batches
    .filter(
      (b) =>
        b.drugId === drugId &&
        !b.quarantined &&
        b.baseUnitsQty > 0 &&
        classifyExpiry(b.expiryDate, refDateIso) !== 'expired'
    )
    .reduce((sum, b) => sum + b.baseUnitsQty, 0);
}

/** إجمالي الوحدات الصغرى في كل التشغيلات بما فيها المنتهية */
export function totalBaseUnits(batches: PharmacyBatch[], drugId: string): number {
  return batches
    .filter((b) => b.drugId === drugId && b.baseUnitsQty > 0)
    .reduce((sum, b) => sum + b.baseUnitsQty, 0);
}

/** البحث الذكي للصيدلية: باركود دقيق، رقم الصنف، الاسم التجاري، المادة الفعالة، الشركة، أو رقم التشغيلة */
export interface DrugSearchHit {
  drug: PharmacyDrug;
  matchedUnit: DrugUnitKind;
  exactBarcode: boolean;
  fefoBatch: PharmacyBatch | null;
  sellableBaseQty: number;
}

export function searchPharmacyDrugs(
  drugs: PharmacyDrug[],
  batches: PharmacyBatch[],
  rawQuery: string,
  refDateIso = todayIso()
): DrugSearchHit[] {
  const q = rawQuery.trim().toLowerCase();
  if (!q) return [];

  const exactHits: DrugSearchHit[] = [];
  const partialHits: DrugSearchHit[] = [];

  for (const drug of drugs) {
    const bBox = drug.barcodeBox.trim().toLowerCase();
    const bStrip = drug.barcodeStrip.trim().toLowerCase();
    const sellableBaseQty = sellableBaseUnits(batches, drug.id, refDateIso);
    const fefoBatch = pickFefoBatchForSale(batches, drug.id, refDateIso);

    if (q === bBox && bBox.length > 0) {
      exactHits.push({ drug, matchedUnit: 'box', exactBarcode: true, fefoBatch, sellableBaseQty });
      continue;
    }
    if (q === bStrip && bStrip.length > 0) {
      exactHits.push({ drug, matchedUnit: 'strip', exactBarcode: true, fefoBatch, sellableBaseQty });
      continue;
    }

    const drugBatches = batches.filter((b) => b.drugId === drug.id);
    const batchMatch = drugBatches.some((b) => b.batchNo.toLowerCase().includes(q));
    const textMatch =
      drug.code.toLowerCase().includes(q) ||
      drug.tradeName.toLowerCase().includes(q) ||
      drug.scientificName.toLowerCase().includes(q) ||
      drug.manufacturer.toLowerCase().includes(q) ||
      drug.shelfLocation.toLowerCase().includes(q) ||
      drug.barcodeBox.toLowerCase().includes(q) ||
      drug.barcodeStrip.toLowerCase().includes(q) ||
      batchMatch;

    if (textMatch) {
      partialHits.push({
        drug,
        matchedUnit: 'box',
        exactBarcode: false,
        fefoBatch,
        sellableBaseQty,
      });
    }
  }

  return [...exactHits, ...partialHits];
}

/** حساب صافي الفاتورة مع الخصم والتأمين الطبي والأعباء */
export interface InvoiceTotals {
  subtotal: number;
  discountAmount: number;
  afterDiscount: number;
  extraFees: number;
  grandTotal: number;
  insuranceShare: number;
  patientPayable: number;
  totalBonusUnits: number;
  lineCount: number;
}

export function calculateInvoiceTotals(
  lines: PharmacyInvoiceLine[],
  discountPercent: number,
  extraFees: number,
  invoiceType: InvoiceType,
  insurancePercent: number
): InvoiceTotals {
  const subtotal = roundMoney(lines.reduce((s, l) => s + l.qty * l.unitPrice, 0));
  const clampedDiscPct = Math.min(100, Math.max(0, Number.isFinite(discountPercent) ? discountPercent : 0));
  const discountAmount = roundMoney((subtotal * clampedDiscPct) / 100);
  const afterDiscount = roundMoney(Math.max(0, subtotal - discountAmount));
  const safeFees = Math.max(0, Number.isFinite(extraFees) ? extraFees : 0);
  const grandTotal = roundMoney(afterDiscount + safeFees);
  const clampedInsPct =
    invoiceType === 'insurance'
      ? Math.min(100, Math.max(0, Number.isFinite(insurancePercent) ? insurancePercent : 0))
      : 0;
  const insuranceShare = roundMoney((grandTotal * clampedInsPct) / 100);
  const patientPayable = roundMoney(Math.max(0, grandTotal - insuranceShare));
  const totalBonusUnits = lines.reduce((s, l) => s + (l.bonusQty || 0), 0);

  return {
    subtotal,
    discountAmount,
    afterDiscount,
    extraFees: roundMoney(safeFees),
    grandTotal,
    insuranceShare,
    patientPayable,
    totalBonusUnits,
    lineCount: lines.length,
  };
}

/** تحويل مبلغ الخصم إلى نسبة مئوية مرتبطة ثنائيّاً */
export function discountPercentFromAmount(subtotal: number, discountAmount: number): number {
  if (subtotal <= 0 || !Number.isFinite(discountAmount)) return 0;
  const pct = (Math.max(0, discountAmount) / subtotal) * 100;
  return Math.min(100, Math.round(pct * 100) / 100);
}

/** حساب تكلفة الوحدة الفعلية بعد احتساب الكمية المجانية (البونص) في فواتير الشراء */
export function effectiveUnitCostWithBonus(
  qty: number,
  bonusQty: number,
  unitBuyPrice: number
): number {
  const totalQty = Math.max(0, qty) + Math.max(0, bonusQty);
  if (totalQty <= 0) return 0;
  return roundMoney((Math.max(0, qty) * Math.max(0, unitBuyPrice)) / totalQty);
}

/** حساب متوسط التكلفة المرجّح للعلبة عند دمج أو استلام كميات بتكلفة جديدة */
export function computeWeightedAverageCost(
  oldBaseQty: number,
  oldBoxCost: number,
  addedBaseQty: number,
  newBoxCost: number
): number {
  const safeOldQty = Math.max(0, Number.isFinite(oldBaseQty) ? oldBaseQty : 0);
  const safeOldCost = Math.max(0, Number.isFinite(oldBoxCost) ? oldBoxCost : 0);
  const safeAddedQty = Math.max(0, Number.isFinite(addedBaseQty) ? addedBaseQty : 0);
  const safeNewCost = Math.max(0, Number.isFinite(newBoxCost) ? newBoxCost : 0);
  const totalQty = safeOldQty + safeAddedQty;
  if (totalQty <= 0) return roundMoney(safeOldCost || safeNewCost);
  return roundMoney((safeOldQty * safeOldCost + safeAddedQty * safeNewCost) / totalQty);
}

/** إيجاد البدائل العلمية التي تتشارك نفس المادة الفعالة */
export function findScientificSubstitutes(
  drugs: PharmacyDrug[],
  targetDrugId: string
): PharmacyDrug[] {
  const target = drugs.find((d) => d.id === targetDrugId);
  if (!target) return [];
  const key = target.scientificName.trim().toLowerCase();
  return drugs.filter(
    (d) => d.id !== target.id && d.scientificName.trim().toLowerCase() === key
  );
}

export type ValidateablePharmacyInvoice = Pick<
  PharmacyInvoice,
  'invoiceType' | 'doctorName' | 'prescriptionNo' | 'insuranceCompany' | 'lines'
> &
  Partial<
    Pick<
      PharmacyInvoice,
      | 'id'
      | 'paymentMethod'
      | 'customerName'
      | 'discountPercent'
      | 'extraFees'
      | 'insurancePercent'
      | 'paymentSplit'
      | 'linkedInvoiceNo'
    >
  >;

/** التحقق من جاهزية فاتورة الصيدلية للحفظ (صلاحية، كميات، دفع مختلط، آجل، مرتجع مرتبط، وصفة طبية) */
export function validatePharmacyInvoice(
  invoice: ValidateablePharmacyInvoice,
  drugs: PharmacyDrug[],
  batches: PharmacyBatch[],
  refDateIso = todayIso(),
  allInvoices: PharmacyInvoice[] = []
): { ok: boolean; errors: string[] } {
  const errors: string[] = [];
  if (invoice.lines.length === 0) {
    errors.push('أضف صنفاً واحداً على الأقل عبر البحث أو الباركود قبل الحفظ.');
    return { ok: false, errors };
  }

  let needsRx = false;
  let needsControlled = false;
  const requestedByBatch = new Map<string, number>();
  const returnedByKey = new Map<string, number>();

  for (let i = 0; i < invoice.lines.length; i++) {
    const line = invoice.lines[i];
    const drug = drugs.find((d) => d.id === line.drugId);
    const batch = batches.find((b) => b.id === line.batchId);
    const rowLabel = `السطر ${i + 1}`;
    if (!drug) {
      errors.push(`${rowLabel}: الدواء غير موجود.`);
      continue;
    }
    if (line.qty < 0 || line.bonusQty < 0 || line.unitPrice < 0) {
      errors.push(`${rowLabel} (${drug.tradeName}): لا يُسمح بكميات أو أسعار سالبة.`);
      continue;
    }
    if (line.qty <= 0 && line.bonusQty <= 0) {
      errors.push(`${rowLabel} (${drug.tradeName}): يجب أن تكون الكمية أكبر من صفر.`);
    }
    if (drug.controlLevel === 'rx') needsRx = true;
    if (drug.controlLevel === 'controlled') needsControlled = true;

    const lineBase = toBaseUnits(drug, line.qty + line.bonusQty, line.unit);
    if (!batch) {
      errors.push(`${rowLabel} (${drug.tradeName}): لم يتم اختيار تشغيلة صالحة.`);
      continue;
    }

    if (invoice.invoiceType !== 'return') {
      if (batch.quarantined || classifyExpiry(batch.expiryDate, refDateIso) === 'expired') {
        errors.push(
          `${rowLabel} (${drug.tradeName}): التشغيلة ${batch.batchNo} منتهية الصلاحية أو محجورة ويُمنع بيعها.`
        );
      }
      requestedByBatch.set(batch.id, (requestedByBatch.get(batch.id) ?? 0) + lineBase);
    } else {
      const key = `${line.drugId}::${line.batchId}`;
      returnedByKey.set(key, (returnedByKey.get(key) ?? 0) + lineBase);
    }
  }

  if (invoice.invoiceType !== 'return') {
    for (const [batchId, needBase] of requestedByBatch.entries()) {
      const batch = batches.find((b) => b.id === batchId);
      const drug = batch ? drugs.find((d) => d.id === batch.drugId) : undefined;
      if (batch && drug && needBase > batch.baseUnitsQty) {
        errors.push(
          `الكمية المطلوبة من ${drug.tradeName} (تشغيلة ${batch.batchNo}) تتجاوز المتاح (${formatBrokenStock(drug, batch.baseUnitsQty)}).`
        );
      }
    }
  } else if (invoice.linkedInvoiceNo?.trim() && allInvoices.length > 0) {
    const linkedNo = invoice.linkedInvoiceNo.trim();
    const orig = allInvoices.find(
      (i) => i.status === 'posted' && i.invoiceType !== 'return' && i.invoiceNo === linkedNo
    );
    if (!orig) {
      errors.push(`الفاتورة الأصلية المرتبطة (${linkedNo}) غير موجودة أو غير مرحّلة.`);
    } else {
      const soldByKey = new Map<string, number>();
      for (const l of orig.lines) {
        const drug = drugs.find((d) => d.id === l.drugId);
        if (!drug) continue;
        const k = `${l.drugId}::${l.batchId}`;
        soldByKey.set(k, (soldByKey.get(k) ?? 0) + toBaseUnits(drug, l.qty + (l.bonusQty || 0), l.unit));
      }
      const prevReturnedByKey = new Map<string, number>();
      for (const prior of allInvoices) {
        if (
          prior.status === 'posted' &&
          prior.invoiceType === 'return' &&
          prior.linkedInvoiceNo.trim() === linkedNo &&
          prior.id !== invoice.id
        ) {
          for (const l of prior.lines) {
            const drug = drugs.find((d) => d.id === l.drugId);
            if (!drug) continue;
            const k = `${l.drugId}::${l.batchId}`;
            prevReturnedByKey.set(
              k,
              (prevReturnedByKey.get(k) ?? 0) + toBaseUnits(drug, l.qty + (l.bonusQty || 0), l.unit)
            );
          }
        }
      }
      for (const [key, reqReturnBase] of returnedByKey.entries()) {
        const [drugId, batchId] = key.split('::');
        const drug = drugs.find((d) => d.id === drugId);
        const batch = batches.find((b) => b.id === batchId);
        const remaining = Math.max(0, (soldByKey.get(key) ?? 0) - (prevReturnedByKey.get(key) ?? 0));
        if (reqReturnBase > remaining) {
          errors.push(
            `الكمية المرتجعة من ${drug?.tradeName || 'الصنف'} (تشغيلة ${batch?.batchNo || batchId}) تتجاوز الكمية المتبقية القابلة للإرجاع في الفاتورة ${linkedNo}.`
          );
        }
      }
    }
  }

  if (invoice.invoiceType !== 'return') {
    if (needsControlled && (!invoice.doctorName.trim() || !invoice.prescriptionNo.trim())) {
      errors.push('تتضمن الفاتورة دواءً مراقباً: يجب إدخال اسم الطبيب ورقم الوصفة الطبية.');
    } else if (needsRx && !invoice.prescriptionNo.trim()) {
      errors.push('تتضمن الفاتورة دواءً بوصفة طبية: يرجى تسجيل رقم الوصفة الطبية في تبويب «التأمين والوصفة».');
    }
  }

  if (invoice.invoiceType === 'insurance' && !invoice.insuranceCompany.trim()) {
    errors.push('لفاتورة التأمين الطبي: يرجى تحديد شركة التأمين.');
  }

  const hasCredit =
    invoice.invoiceType === 'credit' ||
    invoice.paymentMethod === 'آجل' ||
    (invoice.paymentSplit?.credit ?? 0) > 0;
  if (hasCredit && invoice.customerName !== undefined) {
    const cust = invoice.customerName.trim();
    if (!cust || cust === 'عميل نقدي') {
      errors.push('لا يمكن ترحيل فاتورة آجلة باسم «عميل نقدي» — يرجى إدخال اسم العميل أو المريض الفعلي.');
    }
  }

  if (invoice.paymentMethod === 'مختلط') {
    const totals = calculateInvoiceTotals(
      invoice.lines,
      invoice.discountPercent ?? 0,
      invoice.extraFees ?? 0,
      invoice.invoiceType,
      invoice.insurancePercent ?? 0
    );
    const sp = invoice.paymentSplit;
    const sum = sp
      ? roundMoney((sp.cash || 0) + (sp.transfer || 0) + (sp.credit || 0))
      : -1;
    if (
      !sp ||
      sp.cash < 0 ||
      sp.transfer < 0 ||
      sp.credit < 0 ||
      Math.abs(sum - totals.patientPayable) > 0.01
    ) {
      errors.push(
        `في الدفع المختلط يجب أن يساوي مجموع (نقد + تحويل + آجل) صافي المستحق (${formatMoney(totals.patientPayable)}).`
      );
    }
  }

  return { ok: errors.length === 0, errors };
}

/** تطبيق خصم أو استرجاع كميات الفاتورة على التشغيلات بدقة الوحدات الصغرى */
export function applyInvoiceToBatches(
  batches: PharmacyBatch[],
  invoice: PharmacyInvoice,
  drugs: PharmacyDrug[]
): PharmacyBatch[] {
  const deltaByBatch = new Map<string, number>();
  const sign = invoice.invoiceType === 'return' ? 1 : -1;
  for (const line of invoice.lines) {
    const drug = drugs.find((d) => d.id === line.drugId);
    if (!drug) continue;
    const base = toBaseUnits(drug, line.qty + line.bonusQty, line.unit);
    deltaByBatch.set(line.batchId, (deltaByBatch.get(line.batchId) ?? 0) + sign * base);
  }
  return batches.map((b) => {
    const delta = deltaByBatch.get(b.id);
    if (delta === undefined) return b;
    return { ...b, baseUnitsQty: Math.max(0, b.baseUnitsQty + delta) };
  });
}

export function roundMoney(v: number): number {
  if (!Number.isFinite(v)) return 0;
  return Math.round(v * 100) / 100;
}

export function formatMoney(v: number): string {
  return roundMoney(v).toLocaleString('en-US', {
    minimumFractionDigits: 2,
    maximumFractionDigits: 2,
  });
}

export function nextDocNumber(prefix: string, existingNumbers: string[]): string {
  let max = 0;
  const re = new RegExp(`(\\d+)$`);
  for (const n of existingNumbers) {
    const m = n.match(re);
    if (m) {
      const val = parseInt(m[1], 10);
      if (val > max) max = val;
    }
  }
  return `${prefix}-${String(max + 1).padStart(5, '0')}`;
}

/** كشف تلقائي لنشاط الصيدلية لتفعيل القالب على المنشآت والمستخدمين الحاليين تلقائياً */
export function isPharmacyActivity(activity?: string | null): boolean {
  if (!activity) return false;
  const normalized = activity
    .trim()
    .toLowerCase()
    .replace(/[\u064B-\u065F]/g, '')
    .replace(/[أإآ]/g, 'ا')
    .replace(/ة/g, 'ه');
  return (
    normalized.includes('صيدلي') ||
    normalized.includes('صيدلاني') ||
    normalized.includes('صيدليات') ||
    normalized.includes('دوائي') ||
    normalized.includes('ادويه') ||
    normalized.includes('مستودع ادويه') ||
    normalized.includes('مستلزمات طبيه') ||
    normalized.includes('pharmacy') ||
    normalized.includes('pharma') ||
    normalized.includes('drugstore') ||
    normalized.includes('chemist') ||
    normalized.includes('medical supplies')
  );
}

/** حساب ملخص الوردية ومطابقة النقد المتوقع بالصندوق */
export interface ShiftSummary {
  invoiceCount: number;
  cashSales: number;
  transferSales: number;
  creditSales: number;
  insuranceShare: number;
  returnsTotal: number;
  cashReturns: number;
  expectedCash: number;
}

export function computeShiftSummary(
  invoices: PharmacyInvoice[],
  dateFilter?: string
): ShiftSummary {
  let invoiceCount = 0;
  let cashSales = 0;
  let transferSales = 0;
  let creditSales = 0;
  let insuranceShare = 0;
  let returnsTotal = 0;
  let cashReturns = 0;

  for (const inv of invoices) {
    if (inv.status !== 'posted') continue;
    if (dateFilter && inv.date !== dateFilter) continue;
    invoiceCount++;

    const t = calculateInvoiceTotals(
      inv.lines,
      inv.discountPercent,
      inv.extraFees,
      inv.invoiceType,
      inv.insurancePercent
    );

    if (inv.invoiceType === 'return') {
      returnsTotal += t.patientPayable;
      if (inv.paymentSplit) {
        cashReturns += Math.max(0, inv.paymentSplit.cash || 0);
      } else if (
        !inv.paymentMethod.includes('آجل') &&
        !inv.paymentMethod.includes('تحويل') &&
        !inv.paymentMethod.includes('بطاق')
      ) {
        cashReturns += t.patientPayable;
      }
      continue;
    }

    if (inv.invoiceType === 'insurance') {
      insuranceShare += t.insuranceShare;
    }

    if (inv.paymentSplit) {
      cashSales += Math.max(0, inv.paymentSplit.cash || 0);
      transferSales += Math.max(0, inv.paymentSplit.transfer || 0);
      creditSales += Math.max(0, inv.paymentSplit.credit || 0);
    } else if (inv.invoiceType === 'credit' || inv.paymentMethod.includes('آجل')) {
      creditSales += t.patientPayable;
    } else if (inv.paymentMethod.includes('تحويل') || inv.paymentMethod.includes('بطاق')) {
      transferSales += t.patientPayable;
    } else {
      cashSales += t.patientPayable;
    }
  }

  return {
    invoiceCount,
    cashSales: roundMoney(cashSales),
    transferSales: roundMoney(transferSales),
    creditSales: roundMoney(creditSales),
    insuranceShare: roundMoney(insuranceShare),
    returnsTotal: roundMoney(returnsTotal),
    cashReturns: roundMoney(cashReturns),
    expectedCash: roundMoney(cashSales - cashReturns),
  };
}

/** خصم كمية مرتجع مورد من التشغيلة بدقة الوحدات الصغرى */
export function applySupplierReturnToBatches(
  batches: PharmacyBatch[],
  batchId: string,
  baseUnitsToDeduct: number
): PharmacyBatch[] {
  const deduct = Math.max(0, Math.round(baseUnitsToDeduct));
  return batches.map((b) =>
    b.id === batchId
      ? { ...b, baseUnitsQty: Math.max(0, b.baseUnitsQty - deduct) }
      : b
  );
}

/** تحديث رصيد تشغيلة بعد الجرد الفعلي */
export function applyStocktakeToBatch(
  batches: PharmacyBatch[],
  batchId: string,
  countedBaseUnits: number
): PharmacyBatch[] {
  const safeCount = Math.max(0, Math.round(countedBaseUnits));
  return batches.map((b) =>
    b.id === batchId ? { ...b, baseUnitsQty: safeCount } : b
  );
}

/** حساب فرق الجرد والأثر المالي بالتكلفة */
export function computeStocktakeVariance(
  bookBaseUnits: number,
  countedBaseUnits: number,
  buyPricePerBox: number,
  unitsPerBox: number
): { diffBaseUnits: number; costImpact: number } {
  const diffBaseUnits = Math.round(countedBaseUnits) - Math.round(bookBaseUnits);
  const perBox = Math.max(1, unitsPerBox);
  const costImpact = roundMoney((diffBaseUnits / perBox) * Math.max(0, buyPricePerBox));
  return { diffBaseUnits, costImpact };
}

/** تحليل الربحية والأصناف الراكدة */
export interface DrugProfitabilityRow {
  drug: PharmacyDrug;
  soldBaseQty: number;
  revenue: number;
  estimatedCost: number;
  grossProfit: number;
  marginPercent: number;
  stockBaseQty: number;
  stockCostValue: number;
  earliestExpiry: string | null;
  isSlowMoving: boolean;
}

export function buildProfitabilityRows(
  drugs: PharmacyDrug[],
  batches: PharmacyBatch[],
  invoices: PharmacyInvoice[],
  refDateIso = todayIso()
): DrugProfitabilityRow[] {
  const soldBase = new Map<string, number>();
  const rev = new Map<string, number>();
  const cogs = new Map<string, number>();

  for (const inv of invoices) {
    if (inv.status !== 'posted') continue;
    const sign = inv.invoiceType === 'return' ? -1 : 1;
    const invTotals = calculateInvoiceTotals(
      inv.lines,
      inv.discountPercent,
      inv.extraFees,
      inv.invoiceType,
      inv.insurancePercent
    );
    const discountFactor = invTotals.subtotal > 0 ? invTotals.afterDiscount / invTotals.subtotal : 1;

    for (const line of inv.lines) {
      const drug = drugs.find((d) => d.id === line.drugId);
      if (!drug) continue;
      const perBox = baseUnitsPerBox(drug);
      const billedBase = toBaseUnits(drug, line.qty, line.unit);
      const totalOutBase = toBaseUnits(drug, line.qty + (line.bonusQty || 0), line.unit);
      const batch = batches.find((b) => b.id === line.batchId);
      const batchBoxCost = batch ? batch.buyPricePerBox : drug.buyPriceBox;

      soldBase.set(drug.id, (soldBase.get(drug.id) ?? 0) + sign * billedBase);
      rev.set(drug.id, (rev.get(drug.id) ?? 0) + sign * line.qty * line.unitPrice * discountFactor);
      cogs.set(drug.id, (cogs.get(drug.id) ?? 0) + sign * ((totalOutBase / perBox) * batchBoxCost));
    }
  }

  return drugs
    .map((drug) => {
      const perBox = baseUnitsPerBox(drug);
      const soldQty = Math.max(0, soldBase.get(drug.id) ?? 0);
      const revenue = roundMoney(Math.max(0, rev.get(drug.id) ?? 0));
      const estimatedCost = roundMoney(Math.max(0, cogs.get(drug.id) ?? 0));
      const grossProfit = roundMoney(revenue - estimatedCost);
      const marginPercent = revenue > 0 ? roundMoney((grossProfit / revenue) * 100) : 0;

      const sellableBatches = batches.filter(
        (b) =>
          b.drugId === drug.id &&
          !b.quarantined &&
          b.baseUnitsQty > 0 &&
          classifyExpiry(b.expiryDate, refDateIso) !== 'expired'
      );
      const stockBaseQty = sellableBatches.reduce((s, b) => s + b.baseUnitsQty, 0);
      const stockCostValue = roundMoney(
        sellableBatches.reduce((s, b) => s + (b.baseUnitsQty / perBox) * b.buyPricePerBox, 0)
      );
      const fefo = pickFefoBatchForSale(batches, drug.id, refDateIso);
      const isSlowMoving = soldQty === 0 && stockBaseQty > 0;

      return {
        drug,
        soldBaseQty: soldQty,
        revenue,
        estimatedCost,
        grossProfit,
        marginPercent,
        stockBaseQty,
        stockCostValue,
        earliestExpiry: fefo ? fefo.expiryDate : null,
        isSlowMoving,
      };
    })
    .sort((a, b) => b.grossProfit - a.grossProfit);
}


