import React, { useEffect, useMemo, useState } from 'react';
import {
  AlertTriangle,
  Building2,
  ClipboardList,
  Layers,
  LayoutDashboard,
  Lock,
  Menu,
  Package,
  ShoppingCart,
  SlidersHorizontal,
  Unlock,
  X,
} from 'lucide-react';
import {
  DisposalRecord,
  DrugMovementRecord,
  PharmacyBatch,
  PharmacyDrug,
  PharmacyInvoice,
  PharmacyPurchase,
  PrescriptionLogEntry,
  ShiftCloseRecord,
  StocktakeAdjustmentRecord,
  SupplierReturnRecord,
  applyInvoiceToBatches,
  applyStocktakeToBatch,
  applySupplierReturnToBatches,
  baseUnitsPerBox,
  classifyExpiry,
  computeShiftSummary,
  computeStocktakeVariance,
  computeWeightedAverageCost,
  nextDocNumber,
  roundMoney,
  sellableBaseUnits,
  toBaseUnits,
  todayIso,
  unitLabelAr,
} from '../../utils/pharmacyRules';
import {
  SEED_DISPOSAL_RECORDS,
  SEED_PHARMACY_BATCHES,
  SEED_PHARMACY_DRUGS,
  SEED_PHARMACY_INVOICES,
  SEED_PHARMACY_PURCHASES,
  SEED_PRESCRIPTION_LOG,
} from '../../data/pharmacySeed';
import { PharmacyPosView } from './PharmacyPosView';
import { PharmacyInventoryView } from './PharmacyInventoryView';
import { PharmacyAlertsView } from './PharmacyAlertsView';
import { PharmacyPurchasesView } from './PharmacyPurchasesView';
import { PharmacyClinicalView } from './PharmacyClinicalView';
import { PharmacyOperationsView } from './PharmacyOperationsView';

export type PharmacyTabId = 'pos' | 'inventory' | 'alerts' | 'purchases' | 'clinical' | 'operations';

interface PharmacyPersistedState {
  drugs: PharmacyDrug[];
  batches: PharmacyBatch[];
  invoices: PharmacyInvoice[];
  purchases: PharmacyPurchase[];
  prescriptionLog: PrescriptionLogEntry[];
  disposals: DisposalRecord[];
  movements: DrugMovementRecord[];
  supplierReturns: SupplierReturnRecord[];
  stocktakes: StocktakeAdjustmentRecord[];
  shifts: ShiftCloseRecord[];
}

function makeUniqueId(prefix: string): string {
  if (typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function') {
    return `${prefix}-${crypto.randomUUID()}`;
  }
  return `${prefix}-${Date.now()}-${Math.random().toString(36).slice(2, 8)}`;
}

function storageKeyForFacility(facilityId: string): string {
  return `nexora_pharmacy_erp_v1_${(facilityId || 'default').trim()}`;
}

function loadState(facilityId: string): PharmacyPersistedState {
  try {
    const raw = localStorage.getItem(storageKeyForFacility(facilityId));
    if (raw) {
      const parsed = JSON.parse(raw) as Partial<PharmacyPersistedState>;
      if (Array.isArray(parsed.drugs) && parsed.drugs.length > 0 && Array.isArray(parsed.batches)) {
        return {
          drugs: parsed.drugs,
          batches: parsed.batches,
          invoices: Array.isArray(parsed.invoices) ? parsed.invoices : SEED_PHARMACY_INVOICES,
          purchases: Array.isArray(parsed.purchases) ? parsed.purchases : SEED_PHARMACY_PURCHASES,
          prescriptionLog: Array.isArray(parsed.prescriptionLog)
            ? parsed.prescriptionLog
            : SEED_PRESCRIPTION_LOG,
          disposals: Array.isArray(parsed.disposals) ? parsed.disposals : SEED_DISPOSAL_RECORDS,
          movements: Array.isArray(parsed.movements) ? parsed.movements : [],
          supplierReturns: Array.isArray(parsed.supplierReturns) ? parsed.supplierReturns : [],
          stocktakes: Array.isArray(parsed.stocktakes) ? parsed.stocktakes : [],
          shifts: Array.isArray(parsed.shifts) ? parsed.shifts : [],
        };
      }
    }
  } catch (err) {
    console.warn('Pharmacy state load fallback:', err);
  }
  return {
    drugs: SEED_PHARMACY_DRUGS,
    batches: SEED_PHARMACY_BATCHES,
    invoices: SEED_PHARMACY_INVOICES,
    purchases: SEED_PHARMACY_PURCHASES,
    prescriptionLog: SEED_PRESCRIPTION_LOG,
    disposals: SEED_DISPOSAL_RECORDS,
    movements: [],
    supplierReturns: [],
    stocktakes: [],
    shifts: [],
  };
}

interface PharmacyTemplateWorkspaceProps {
  facilityId: string;
  facilityName: string;
  activityName?: string;
  autoApplied?: boolean;
  initialTab?: PharmacyTabId;
  pharmacistName: string;
  deviceId: string;
  canUnlockCosts?: boolean;
  desktopFullScreen?: boolean;
  onExitToSystem?: () => void;
  onOpenFacilities?: () => void;
  onShowToast: (message: string, type?: 'success' | 'error' | 'info') => void;
}

export const PharmacyTemplateWorkspace: React.FC<PharmacyTemplateWorkspaceProps> = ({
  facilityId,
  facilityName,
  activityName,
  autoApplied = false,
  initialTab = 'pos',
  pharmacistName,
  deviceId,
  canUnlockCosts = true,
  desktopFullScreen = false,
  onExitToSystem,
  onOpenFacilities,
  onShowToast,
}) => {
  const [activeTab, setActiveTab] = useState<PharmacyTabId>(initialTab);
  const [sidebarOpen, setSidebarOpen] = useState(false);
  const [pharmacistLocked, setPharmacistLocked] = useState<boolean>(() => {
    try {
      return localStorage.getItem('nexora_pharmacist_lock_v1') === '1';
    } catch {
      return false;
    }
  });
  const effectiveLocked = !canUnlockCosts || pharmacistLocked;
  const [state, setState] = useState<PharmacyPersistedState>(() => loadState(facilityId));
  const [pendingPurchaseDraft, setPendingPurchaseDraft] = useState<{
    drugId: string;
    qty: number;
  } | null>(null);

  const togglePharmacistLock = () => {
    if (!canUnlockCosts) {
      onShowToast('فك وضع الصيدلي والاطلاع على التكاليف مقتصر على صلاحية المدير فقط.', 'error');
      return;
    }
    setPharmacistLocked((prev) => {
      const next = !prev;
      try {
        localStorage.setItem('nexora_pharmacist_lock_v1', next ? '1' : '0');
      } catch (err) {
        console.warn('Lock mode persist warning:', err);
      }
      onShowToast(
        next
          ? 'تم تفعيل وضع الصيدلي: إخفاء أسعار الشراء والتكلفة ومنع تعديل سعر البيع.'
          : 'تم تفعيل وضع المدير: إظهار التكاليف والأرباح والسماح بتعديل الأسعار.',
        'info'
      );
      return next;
    });
  };

  useEffect(() => {
    setActiveTab(initialTab);
  }, [initialTab]);

  useEffect(() => {
    setState(loadState(facilityId));
  }, [facilityId]);

  useEffect(() => {
    try {
      localStorage.setItem(storageKeyForFacility(facilityId), JSON.stringify(state));
    } catch (err) {
      console.warn('Pharmacy state persist warning:', err);
    }
  }, [facilityId, state]);

  const alertCounts = useMemo(() => {
    let expired = 0;
    let soon = 0;
    for (const b of state.batches) {
      if (b.baseUnitsQty <= 0) continue;
      const st = classifyExpiry(b.expiryDate);
      if (st === 'expired') expired++;
      else if (st === 'critical_30' || st === 'soon_90') soon++;
    }
    const low = state.drugs.filter((d) => {
      const sellable = sellableBaseUnits(state.batches, d.id);
      return Math.floor(sellable / baseUnitsPerBox(d)) < d.minStockBoxes;
    }).length;
    return { expired, soon, low, total: expired + soon + low };
  }, [state.batches, state.drugs]);

  const handleSaveInvoice = (invoice: PharmacyInvoice, post: boolean) => {
    const alreadyPosted = state.invoices.some(
      (i) => i.id === invoice.id && i.status === 'posted'
    );
    if (post && alreadyPosted) {
      onShowToast(`الفاتورة ${invoice.invoiceNo} مرحّلة مسبقاً — تم منع تكرار الترحيل.`, 'error');
      return;
    }

    setState((prev) => {
      if (post && prev.invoices.some((i) => i.id === invoice.id && i.status === 'posted')) {
        return prev;
      }
      const nextInvoices = [...prev.invoices.filter((i) => i.id !== invoice.id), invoice];
      if (!post) {
        return { ...prev, invoices: nextInvoices };
      }
      const nextBatches = applyInvoiceToBatches(prev.batches, invoice, prev.drugs);
      const nowTime = new Date().toTimeString().slice(0, 8);
      const newMovements: DrugMovementRecord[] = [];
      const newRxEntries: PrescriptionLogEntry[] = [];
      const isReturn = invoice.invoiceType === 'return';
      for (const line of invoice.lines) {
        const drug = prev.drugs.find((d) => d.id === line.drugId);
        if (!drug) continue;
        const baseQty = toBaseUnits(drug, line.qty + (line.bonusQty || 0), line.unit);
        const updatedBatch = nextBatches.find((b) => b.id === line.batchId);
        newMovements.push({
          id: makeUniqueId('MOV'),
          date: invoice.date,
          time: nowTime,
          type: isReturn ? 'sale_return' : 'sale',
          docNo: invoice.invoiceNo,
          drugId: drug.id,
          drugName: drug.tradeName,
          batchId: line.batchId,
          batchNo: line.batchNo,
          deltaBaseUnits: isReturn ? baseQty : -baseQty,
          balanceAfterBaseUnits: updatedBatch ? updatedBatch.baseUnitsQty : 0,
          note: isReturn
            ? invoice.linkedInvoiceNo
              ? `مرتجع مرتبط بالفاتورة ${invoice.linkedInvoiceNo}`
              : 'مرتجع مبيعات'
            : `صرف ${line.qty} ${unitLabelAr(line.unit)}`,
          byUser: invoice.pharmacistName || pharmacistName,
        });
        if (drug.controlLevel !== 'otc') {
          newRxEntries.push({
            id: makeUniqueId('RXLOG'),
            date: invoice.date,
            invoiceNo: invoice.invoiceNo,
            patientName: invoice.customerName,
            doctorName: invoice.doctorName,
            prescriptionNo: invoice.prescriptionNo,
            drugCode: drug.code,
            drugName: drug.tradeName,
            controlLevel: drug.controlLevel,
            batchNo: line.batchNo,
            qtyLabel: `${isReturn ? 'مرتجع: ' : ''}${line.qty} ${unitLabelAr(line.unit)}`,
            pharmacistName: invoice.pharmacistName,
          });
        }
      }
      return {
        ...prev,
        batches: nextBatches,
        invoices: nextInvoices,
        prescriptionLog: [...newRxEntries, ...prev.prescriptionLog],
        movements: [...newMovements, ...prev.movements],
      };
    });
    onShowToast(
      post
        ? `تم حفظ وترحيل فاتورة الصيدلية ${invoice.invoiceNo} وخصم التشغيلات بنجاح.`
        : `تم تعليق الفاتورة ${invoice.invoiceNo} للعودة إليها لاحقاً.`,
      'success'
    );
  };

  const handlePrintInvoice = (invoiceId: string) => {
    setState((prev) => ({
      ...prev,
      invoices: prev.invoices.map((inv) =>
        inv.id === invoiceId ? { ...inv, printCount: inv.printCount + 1 } : inv
      ),
    }));
  };

  const handleAddDrug = (drug: PharmacyDrug) => {
    setState((prev) => ({ ...prev, drugs: [...prev.drugs, drug] }));
  };

  const handleAddBatch = (batch: PharmacyBatch) => {
    setState((prev) => {
      const drug = prev.drugs.find((d) => d.id === batch.drugId);
      const normBatchNo = batch.batchNo.trim().toUpperCase();
      const existing = prev.batches.find(
        (b) =>
          b.drugId === batch.drugId &&
          b.batchNo.trim().toUpperCase() === normBatchNo &&
          b.expiryDate === batch.expiryDate
      );

      let nextBatches: PharmacyBatch[];
      let targetBatchId = batch.id;
      let balanceAfter = batch.baseUnitsQty;

      if (existing) {
        targetBatchId = existing.id;
        balanceAfter = existing.baseUnitsQty + batch.baseUnitsQty;
        const mergedCost = computeWeightedAverageCost(
          existing.baseUnitsQty,
          existing.buyPricePerBox,
          batch.baseUnitsQty,
          batch.buyPricePerBox
        );
        nextBatches = prev.batches.map((b) =>
          b.id === existing.id
            ? {
                ...b,
                baseUnitsQty: balanceAfter,
                buyPricePerBox: mergedCost,
                sellPricePerBox: batch.sellPricePerBox || b.sellPricePerBox,
                supplierName: batch.supplierName || b.supplierName,
              }
            : b
        );
      } else {
        nextBatches = [...prev.batches, { ...batch, batchNo: normBatchNo }];
      }

      const mov: DrugMovementRecord = {
        id: makeUniqueId('MOV-BAT'),
        date: batch.receivedAt || todayIso(),
        time: new Date().toTimeString().slice(0, 8),
        type: 'purchase',
        docNo: 'BAT-DIRECT',
        drugId: batch.drugId,
        drugName: drug?.tradeName || batch.drugId,
        batchId: targetBatchId,
        batchNo: normBatchNo,
        deltaBaseUnits: batch.baseUnitsQty,
        balanceAfterBaseUnits: balanceAfter,
        note: existing
          ? `دمج إضافة مباشرة للتشغيلة من ${batch.supplierName}`
          : `إضافة تشغيلة مباشرة من ${batch.supplierName}`,
        byUser: pharmacistName || 'الصيدلي المناوب',
      };

      return {
        ...prev,
        batches: nextBatches,
        movements: [mov, ...prev.movements],
      };
    });
  };

  const handleToggleQuarantine = (batchId: string) => {
    setState((prev) => ({
      ...prev,
      batches: prev.batches.map((b) =>
        b.id === batchId ? { ...b, quarantined: !b.quarantined } : b
      ),
    }));
  };

  const handleDisposeBatch = (batchId: string, reason: string) => {
    setState((prev) => {
      const target = prev.batches.find((b) => b.id === batchId);
      const drug = target ? prev.drugs.find((d) => d.id === target.drugId) : undefined;
      if (!target || !drug || target.baseUnitsQty <= 0) return prev;
      const costValue = (target.baseUnitsQty / baseUnitsPerBox(drug)) * target.buyPricePerBox;
      const rec: DisposalRecord = {
        id: makeUniqueId('DSP'),
        docNo: nextDocNumber(
          'DSP',
          prev.disposals.map((d) => d.docNo)
        ),
        date: todayIso(),
        drugId: drug.id,
        drugName: drug.tradeName,
        batchId: target.id,
        batchNo: target.batchNo,
        expiryDate: target.expiryDate,
        baseUnitsQty: target.baseUnitsQty,
        costValue,
        reason,
        approvedBy: pharmacistName || 'الصيدلي المناوب',
      };
      const mov: DrugMovementRecord = {
        id: makeUniqueId('MOV-DSP'),
        date: todayIso(),
        time: new Date().toTimeString().slice(0, 8),
        type: 'disposal',
        docNo: rec.docNo,
        drugId: drug.id,
        drugName: drug.tradeName,
        batchId: target.id,
        batchNo: target.batchNo,
        deltaBaseUnits: -target.baseUnitsQty,
        balanceAfterBaseUnits: 0,
        note: reason,
        byUser: pharmacistName || 'الصيدلي المناوب',
      };
      return {
        ...prev,
        batches: prev.batches.map((b) =>
          b.id === batchId ? { ...b, baseUnitsQty: 0, quarantined: true } : b
        ),
        disposals: [rec, ...prev.disposals],
        movements: [mov, ...prev.movements],
      };
    });
    onShowToast('تم اعتماد محضر الإتلاف وتصفير رصيد التشغيلة.', 'info');
  };

  const handleSavePurchase = (purchase: PharmacyPurchase) => {
    setState((prev) => {
      let nextBatches = [...prev.batches];
      let nextDrugs = [...prev.drugs];
      const nowTime = new Date().toTimeString().slice(0, 8);
      const newMovements: DrugMovementRecord[] = [];
      for (const l of purchase.lines) {
        const drug = nextDrugs.find((d) => d.id === l.drugId);
        if (!drug) continue;
        const perBox = baseUnitsPerBox(drug);
        const totalBase = toBaseUnits(drug, l.qty + l.bonusQty, l.unit);
        if (totalBase <= 0) continue;

        const normBatchNo = l.batchNo.trim().toUpperCase();
        const isBonusOnly = l.qty <= 0 && l.bonusQty > 0;
        const lineBoxCost = isBonusOnly
          ? drug.buyPriceBox
          : roundMoney((l.qty * l.unitBuyPrice * perBox) / totalBase);

        const existingIdx = nextBatches.findIndex(
          (b) =>
            b.drugId === drug.id &&
            b.batchNo.trim().toUpperCase() === normBatchNo &&
            b.expiryDate === l.expiryDate
        );

        let batchId: string;
        let balanceAfter: number;

        if (existingIdx >= 0) {
          const existing = nextBatches[existingIdx];
          batchId = existing.id;
          balanceAfter = existing.baseUnitsQty + totalBase;
          const mergedBatchCost = isBonusOnly
            ? existing.buyPricePerBox
            : computeWeightedAverageCost(
                existing.baseUnitsQty,
                existing.buyPricePerBox,
                totalBase,
                lineBoxCost
              );
          nextBatches = nextBatches.map((b, idx) =>
            idx === existingIdx
              ? {
                  ...b,
                  baseUnitsQty: balanceAfter,
                  buyPricePerBox: mergedBatchCost,
                  sellPricePerBox: l.sellPriceBox || b.sellPricePerBox,
                  supplierName: purchase.supplierName || b.supplierName,
                }
              : b
          );
        } else {
          batchId = makeUniqueId('BAT');
          balanceAfter = totalBase;
          nextBatches.push({
            id: batchId,
            drugId: drug.id,
            batchNo: normBatchNo,
            mfgDate: l.mfgDate,
            expiryDate: l.expiryDate,
            baseUnitsQty: totalBase,
            buyPricePerBox: lineBoxCost,
            sellPricePerBox: l.sellPriceBox || drug.sellPriceBox,
            supplierName: purchase.supplierName,
            receivedAt: purchase.date,
          });
        }

        newMovements.push({
          id: makeUniqueId('MOV-PUR'),
          date: purchase.date,
          time: nowTime,
          type: 'purchase',
          docNo: purchase.docNo,
          drugId: drug.id,
          drugName: drug.tradeName,
          batchId,
          batchNo: normBatchNo,
          deltaBaseUnits: totalBase,
          balanceAfterBaseUnits: balanceAfter,
          note: `استلام من ${purchase.supplierName} (${l.qty} ${unitLabelAr(l.unit)}${l.bonusQty > 0 ? ` + ${l.bonusQty} بونص` : ''})`,
          byUser: purchase.enteredBy,
        });

        if (!isBonusOnly) {
          const oldDrugStockBase = prev.batches
            .filter((b) => b.drugId === drug.id && b.baseUnitsQty > 0)
            .reduce((s, b) => s + b.baseUnitsQty, 0);
          const avgDrugBoxCost = computeWeightedAverageCost(
            oldDrugStockBase,
            drug.buyPriceBox,
            totalBase,
            lineBoxCost
          );
          nextDrugs = nextDrugs.map((d) =>
            d.id === drug.id ? { ...d, buyPriceBox: avgDrugBoxCost } : d
          );
        }
      }
      return {
        ...prev,
        drugs: nextDrugs,
        batches: nextBatches,
        purchases: [purchase, ...prev.purchases],
        movements: [...newMovements, ...prev.movements],
      };
    });
  };

  const handleCloseShift = (shiftDate: string, countedCash: number, notes: string) => {
    const targetDate = (shiftDate || '').trim() || todayIso();
    setState((prev) => {
      const summary = computeShiftSummary(prev.invoices, targetDate);
      const rec: ShiftCloseRecord = {
        id: makeUniqueId('SHF'),
        docNo: nextDocNumber(
          'SHF',
          prev.shifts.map((s) => s.docNo)
        ),
        date: targetDate,
        closedAt: new Date().toTimeString().slice(0, 8),
        pharmacistName: pharmacistName || 'الصيدلي المناوب',
        deviceId: deviceId || 'PH-POS-01',
        invoiceCount: summary.invoiceCount,
        cashSales: summary.cashSales,
        transferSales: summary.transferSales,
        creditSales: summary.creditSales,
        insuranceShare: summary.insuranceShare,
        returnsTotal: summary.returnsTotal,
        expectedCash: summary.expectedCash,
        countedCash,
        variance: Math.round((countedCash - summary.expectedCash) * 100) / 100,
        notes: notes.trim(),
      };
      return { ...prev, shifts: [rec, ...prev.shifts] };
    });
    onShowToast('تم إغلاق الوردية وحفظ محضر مطابقة الصندوق.', 'success');
  };

  const handlePostStocktake = (batchId: string, countedBaseUnits: number, reason: string) => {
    setState((prev) => {
      const target = prev.batches.find((b) => b.id === batchId);
      const drug = target ? prev.drugs.find((d) => d.id === target.drugId) : undefined;
      if (!target || !drug) return prev;
      const perBox = baseUnitsPerBox(drug);
      const { diffBaseUnits, costImpact } = computeStocktakeVariance(
        target.baseUnitsQty,
        countedBaseUnits,
        target.buyPricePerBox,
        perBox
      );
      if (diffBaseUnits === 0) return prev;
      const docNo = nextDocNumber(
        'STK',
        prev.stocktakes.map((s) => s.docNo)
      );
      const adj: StocktakeAdjustmentRecord = {
        id: makeUniqueId('STK'),
        docNo,
        date: todayIso(),
        drugId: drug.id,
        drugName: drug.tradeName,
        batchId: target.id,
        batchNo: target.batchNo,
        bookBaseUnits: target.baseUnitsQty,
        countedBaseUnits: Math.max(0, Math.round(countedBaseUnits)),
        diffBaseUnits,
        costImpact,
        reason: reason.trim() || 'جرد فعلي دوري',
        approvedBy: pharmacistName || 'الصيدلي المناوب',
      };
      const mov: DrugMovementRecord = {
        id: makeUniqueId('MOV-STK'),
        date: todayIso(),
        time: new Date().toTimeString().slice(0, 8),
        type: 'stocktake',
        docNo,
        drugId: drug.id,
        drugName: drug.tradeName,
        batchId: target.id,
        batchNo: target.batchNo,
        deltaBaseUnits: diffBaseUnits,
        balanceAfterBaseUnits: Math.max(0, Math.round(countedBaseUnits)),
        note: adj.reason,
        byUser: pharmacistName || 'الصيدلي المناوب',
      };
      return {
        ...prev,
        batches: applyStocktakeToBatch(prev.batches, batchId, countedBaseUnits),
        stocktakes: [adj, ...prev.stocktakes],
        movements: [mov, ...prev.movements],
      };
    });
    onShowToast('تم اعتماد تسوية الجرد وتحديث رصيد التشغيلة وسجل الحركة.', 'success');
  };

  const handlePostSupplierReturn = (batchId: string, boxesQty: number, reason: string) => {
    setState((prev) => {
      const target = prev.batches.find((b) => b.id === batchId);
      const drug = target ? prev.drugs.find((d) => d.id === target.drugId) : undefined;
      if (!target || !drug || boxesQty <= 0) return prev;
      const perBox = baseUnitsPerBox(drug);
      const baseUnitsQty = Math.min(target.baseUnitsQty, Math.round(boxesQty * perBox));
      if (baseUnitsQty <= 0) return prev;
      const nextBatches = applySupplierReturnToBatches(prev.batches, batchId, baseUnitsQty);
      const after = nextBatches.find((b) => b.id === batchId)?.baseUnitsQty ?? 0;
      const docNo = nextDocNumber(
        'SRT',
        prev.supplierReturns.map((r) => r.docNo)
      );
      const ret: SupplierReturnRecord = {
        id: makeUniqueId('SRT'),
        docNo,
        date: todayIso(),
        supplierName: target.supplierName || drug.preferredSupplier,
        drugId: drug.id,
        drugName: drug.tradeName,
        batchId: target.id,
        batchNo: target.batchNo,
        expiryDate: target.expiryDate,
        boxesQty: Math.round((baseUnitsQty / perBox) * 100) / 100,
        baseUnitsQty,
        costValue: Math.round((baseUnitsQty / perBox) * target.buyPricePerBox * 100) / 100,
        reason: reason.trim() || 'إرجاع تشغيلة للمورد',
        enteredBy: pharmacistName || 'الصيدلي المناوب',
      };
      const mov: DrugMovementRecord = {
        id: makeUniqueId('MOV-SRT'),
        date: todayIso(),
        time: new Date().toTimeString().slice(0, 8),
        type: 'supplier_return',
        docNo,
        drugId: drug.id,
        drugName: drug.tradeName,
        batchId: target.id,
        batchNo: target.batchNo,
        deltaBaseUnits: -baseUnitsQty,
        balanceAfterBaseUnits: after,
        note: `إرجاع إلى ${ret.supplierName}: ${ret.reason}`,
        byUser: pharmacistName || 'الصيدلي المناوب',
      };
      return {
        ...prev,
        batches: nextBatches,
        supplierReturns: [ret, ...prev.supplierReturns],
        movements: [mov, ...prev.movements],
      };
    });
    onShowToast('تم ترحيل مرتجع المورد وخصم الكمية من التشغيلة.', 'success');
  };

  const handleCreateReorderPurchase = (drugId: string, suggestedBoxes: number) => {
    setPendingPurchaseDraft({ drugId, qty: suggestedBoxes });
    setActiveTab('purchases');
    onShowToast('تم نقل الصنف إلى مسودة فاتورة المشتريات — أدخل رقم التشغيلة والصلاحية عند الاستلام.', 'info');
  };

  const tabs: Array<{
    id: PharmacyTabId;
    label: string;
    icon: React.ComponentType<{ className?: string }>;
    count?: number;
  }> = [
    { id: 'pos', label: 'نقطة البيع', icon: ShoppingCart },
    { id: 'inventory', label: 'المخزون والتشغيلات', icon: Package },
    { id: 'alerts', label: 'الصلاحية والنواقص', icon: AlertTriangle, count: alertCounts.total },
    { id: 'purchases', label: 'المشتريات والبونص', icon: Layers },
    { id: 'clinical', label: 'البدائل والوصفات', icon: ClipboardList },
    { id: 'operations', label: 'الوردية والجرد والحركة', icon: SlidersHorizontal },
  ];

  const workspaceContent = (
    <>
      {activeTab === 'pos' && (
        <PharmacyPosView
          drugs={state.drugs}
          batches={state.batches}
          invoices={state.invoices}
          currentFacilityName={facilityName}
          pharmacistName={pharmacistName}
          deviceId={deviceId}
          lockPrices={effectiveLocked}
          onSaveInvoice={handleSaveInvoice}
          onPrintInvoice={handlePrintInvoice}
          onShowToast={onShowToast}
        />
      )}

      {activeTab === 'inventory' && (
        <PharmacyInventoryView
          drugs={state.drugs}
          batches={state.batches}
          hideCosts={effectiveLocked}
          onAddDrug={handleAddDrug}
          onAddBatch={handleAddBatch}
          onToggleQuarantine={handleToggleQuarantine}
          onDisposeBatch={handleDisposeBatch}
          onShowToast={onShowToast}
        />
      )}

      {activeTab === 'alerts' && (
        <PharmacyAlertsView
          drugs={state.drugs}
          batches={state.batches}
          disposals={state.disposals}
          hideCosts={effectiveLocked}
          onDisposeBatch={handleDisposeBatch}
          onCreateReorderPurchase={handleCreateReorderPurchase}
        />
      )}

      {activeTab === 'purchases' && (
        <PharmacyPurchasesView
          drugs={state.drugs}
          purchases={state.purchases}
          pharmacistName={pharmacistName}
          hideCosts={effectiveLocked}
          pendingDraft={pendingPurchaseDraft}
          onClearPendingDraft={() => setPendingPurchaseDraft(null)}
          onSavePurchase={handleSavePurchase}
          onShowToast={onShowToast}
        />
      )}

      {activeTab === 'clinical' && (
        <PharmacyClinicalView
          drugs={state.drugs}
          batches={state.batches}
          invoices={state.invoices}
          prescriptionLog={state.prescriptionLog}
        />
      )}

      {activeTab === 'operations' && (
        <PharmacyOperationsView
          drugs={state.drugs}
          batches={state.batches}
          invoices={state.invoices}
          movements={state.movements}
          supplierReturns={state.supplierReturns}
          stocktakes={state.stocktakes}
          shifts={state.shifts}
          pharmacistName={pharmacistName}
          deviceId={deviceId}
          hideCosts={effectiveLocked}
          onCloseShift={handleCloseShift}
          onPostStocktake={handlePostStocktake}
          onPostSupplierReturn={handlePostSupplierReturn}
          onShowToast={onShowToast}
        />
      )}
    </>
  );

  if (desktopFullScreen) {
    return (
      <div
        dir="rtl"
        data-testid="pharmacy-desktop-shell"
        className="h-screen w-full overflow-hidden flex flex-col bg-[#EBF1F7]"
      >
        {/* شريط عنوان نافذة نظام الكمبيوتر - مضغوط لأقصى مساحة عرض */}
        <header className="bg-[#0F4C81] text-white h-8 px-2.5 flex items-center justify-between gap-2 shrink-0 border-b border-[#0A355B]">
          <div className="flex items-center gap-1.5 min-w-0">
            <button
              type="button"
              onClick={() => setSidebarOpen(true)}
              aria-label="فتح قائمة النظام"
              className="p-1 rounded hover:bg-white/15 text-white shrink-0 transition-colors"
            >
              <Menu className="w-3.5 h-3.5" />
            </button>
            <h1 className="text-[11.5px] font-bold truncate leading-none">
              نظام إدارة الصيدليات — {facilityName}
            </h1>
            {autoApplied && (
              <span className="hidden md:inline text-[10px] text-[#CBE0F4] whitespace-nowrap shrink-0">
                (مفعّل تلقائياً لنشاط {activityName || 'صيدلية'})
              </span>
            )}
          </div>

          <div className="flex items-center gap-2 text-[10.5px] text-[#DCE9F5] tabular-nums shrink-0">
            <div className="hidden sm:flex items-center gap-2.5 whitespace-nowrap">
              <span>الأصناف: <strong className="text-white">{state.drugs.length}</strong></span>
              <span>منتهي: <strong className="text-[#FECACA]">{alertCounts.expired}</strong></span>
              <span>نواقص: <strong className="text-[#FDE68A]">{alertCounts.low}</strong></span>
            </div>
            <button
              type="button"
              data-testid="toggle-pharmacist-lock"
              onClick={togglePharmacistLock}
              className={`inline-flex items-center gap-1 px-2 py-0.5 rounded text-[10.5px] font-bold whitespace-nowrap transition-colors border ${
                effectiveLocked
                  ? 'bg-[#B45309] border-[#D97706] text-white hover:bg-[#92400E]'
                  : 'bg-white/10 border-white/20 text-white hover:bg-white/20'
              }`}
              title={
                effectiveLocked
                  ? canUnlockCosts
                    ? 'مفعّل: إخفاء التكاليف ومنع تعديل أسعار البيع'
                    : 'مقفل بصلاحية المدير فقط'
                  : 'انقر لتفعيل وضع الصيدلي (حماية التكاليف والأسعار)'
              }
            >
              {effectiveLocked ? <Lock className="w-3 h-3" /> : <Unlock className="w-3 h-3" />}
              <span>{effectiveLocked ? 'وضع الصيدلي' : 'وضع المدير'}</span>
            </button>
            {onOpenFacilities && (
              <button
                type="button"
                onClick={onOpenFacilities}
                className="hidden md:inline-flex items-center gap-1 px-2 py-0.5 rounded bg-white/10 hover:bg-white/20 text-white text-[10.5px] font-semibold whitespace-nowrap transition-colors"
              >
                <Building2 className="w-3 h-3" />
                <span>تبديل المنشأة</span>
              </button>
            )}
            {onExitToSystem && (
              <button
                type="button"
                onClick={onExitToSystem}
                className="inline-flex items-center gap-1 px-2 py-0.5 rounded bg-white/15 hover:bg-white/25 text-white text-[10.5px] font-semibold whitespace-nowrap transition-colors"
              >
                <LayoutDashboard className="w-3 h-3" />
                <span>النظام العام</span>
              </button>
            )}
          </div>
        </header>

        {/* شريط تبويب أقسام الصيدلية المضغوط */}
        <nav
          aria-label="أقسام قالب الصيدلية"
          className="bg-[#CFE0EF] border-b border-[#9BB7D0] px-1.5 pt-1 flex items-end justify-between gap-2 overflow-x-auto shrink-0"
        >
          <div className="flex items-end gap-0.5 min-w-0">
            {tabs.map((tab) => {
              const Icon = tab.icon;
              const active = activeTab === tab.id;
              return (
                <button
                  key={tab.id}
                  type="button"
                  onClick={() => setActiveTab(tab.id)}
                  className={`inline-flex items-center gap-1 px-2.5 py-1 text-[11px] font-bold rounded-t border-x border-t transition-colors whitespace-nowrap shrink-0 ${
                    active
                      ? 'bg-[#EBF1F7] text-[#0F4C81] border-[#9BB7D0] -mb-px'
                      : 'bg-[#DCE9F5] text-[#2A4763] border-transparent hover:bg-[#E7F0F9]'
                  }`}
                >
                  <Icon className="w-3 h-3 shrink-0" />
                  <span>{tab.label}</span>
                  {typeof tab.count === 'number' && tab.count > 0 && (
                    <span className="tabular-nums text-[10px] font-bold text-[#991B1B]">
                      ({tab.count})
                    </span>
                  )}
                </button>
              );
            })}
          </div>
          <div className="hidden lg:flex items-center gap-2.5 pb-1 px-1.5 text-[10px] text-[#335270] whitespace-nowrap shrink-0 tabular-nums">
            <span>الصيدلي: <strong className="text-[#0F3152]">{pharmacistName}</strong></span>
            <span>الجهاز: <strong className="text-[#0F3152]">{deviceId}</strong></span>
          </div>
        </nav>

        {/* منطقة العمل الرئيسية بعرض الشاشة الكامل */}
        <main className="flex-1 overflow-y-auto p-1.5 sm:p-2 min-h-0">
          {workspaceContent}
        </main>

        {/* شريط الحالة واختصارات لوحة المفاتيح المضغوط */}
        <footer className="bg-[#0F3152] text-[#DCE9F5] px-2.5 py-1 flex flex-wrap items-center justify-between gap-x-3 gap-y-0.5 text-[10px] shrink-0 border-t border-[#092138]">
          <div className="flex flex-wrap items-center gap-x-3 gap-y-0.5 tabular-nums">
            <span><kbd className="px-1 py-0 rounded bg-white/15 text-white font-mono text-[9.5px] ml-1">F2</kbd>جديد</span>
            <span><kbd className="px-1 py-0 rounded bg-white/15 text-white font-mono text-[9.5px] ml-1">F3</kbd>بحث وباركود</span>
            <span><kbd className="px-1 py-0 rounded bg-white/15 text-white font-mono text-[9.5px] ml-1">F4</kbd>البدائل</span>
            <span><kbd className="px-1 py-0 rounded bg-white/15 text-white font-mono text-[9.5px] ml-1">F6</kbd>الوحدة</span>
            <span><kbd className="px-1 py-0 rounded bg-white/15 text-white font-mono text-[9.5px] ml-1">F8</kbd>تعليق</span>
            <span><kbd className="px-1 py-0 rounded bg-white/15 text-white font-mono text-[9.5px] ml-1">F9</kbd>حفظ وترحيل</span>
            <span><kbd className="px-1 py-0 rounded bg-white/15 text-white font-mono text-[9.5px] ml-1">F10</kbd>طباعة</span>
          </div>
          <div className="text-[#A8C6E2] whitespace-nowrap">
            {effectiveLocked ? 'وضع الصيدلي مفعّل (التكاليف محجوبة)' : 'مسح الباركود التلقائي نشط'}
          </div>
        </footer>

        {/* درج القائمة الجانبية عند الضغط على أيقونة القائمة */}
        {sidebarOpen && (
          <div
            className="fixed inset-0 z-50 bg-slate-900/45 flex justify-start"
            onClick={() => setSidebarOpen(false)}
          >
            <aside
              className="w-72 max-w-[85vw] bg-white h-full border-l border-[#9BB7D0] shadow-2xl flex flex-col"
              onClick={(e) => e.stopPropagation()}
            >
              <div className="bg-[#0F4C81] text-white px-4 py-3 flex items-center justify-between">
                <div className="min-w-0">
                  <div className="text-sm font-bold truncate">{facilityName}</div>
                  <div className="text-[11px] text-[#DCE9F5]">قائمة نظام الصيدليات</div>
                </div>
                <button
                  type="button"
                  onClick={() => setSidebarOpen(false)}
                  aria-label="إغلاق القائمة"
                  className="p-1 rounded hover:bg-white/15 text-white"
                >
                  <X className="w-4 h-4" />
                </button>
              </div>
              <div className="flex-1 overflow-y-auto p-2 space-y-1 text-xs">
                {tabs.map((tab) => {
                  const Icon = tab.icon;
                  const active = activeTab === tab.id;
                  return (
                    <button
                      key={tab.id}
                      type="button"
                      onClick={() => {
                        setActiveTab(tab.id);
                        setSidebarOpen(false);
                      }}
                      className={`w-full flex items-center justify-between px-3 py-2.5 rounded text-right font-bold transition-colors ${
                        active
                          ? 'bg-[#DCE9F5] text-[#0F4C81]'
                          : 'text-[#234361] hover:bg-[#F1F6FB]'
                      }`}
                    >
                      <span className="inline-flex items-center gap-2">
                        <Icon className="w-4 h-4 shrink-0" />
                        <span>{tab.label}</span>
                      </span>
                      {typeof tab.count === 'number' && tab.count > 0 && (
                        <span className="tabular-nums text-[11px] font-bold text-[#991B1B]">
                          {tab.count}
                        </span>
                      )}
                    </button>
                  );
                })}
              </div>
              <div className="border-t border-[#CBD8E6] p-2 space-y-1.5 bg-[#F4F7FA]">
                {onOpenFacilities && (
                  <button
                    type="button"
                    onClick={() => {
                      setSidebarOpen(false);
                      onOpenFacilities();
                    }}
                    className="w-full inline-flex items-center justify-center gap-1.5 px-3 py-2 rounded border border-[#9BB7D0] bg-white hover:bg-[#EEF4FA] text-[#0F4C81] text-xs font-bold"
                  >
                    <Building2 className="w-3.5 h-3.5" />
                    <span>تبديل المنشأة / الفرع</span>
                  </button>
                )}
                {onExitToSystem && (
                  <button
                    type="button"
                    onClick={() => {
                      setSidebarOpen(false);
                      onExitToSystem();
                    }}
                    className="w-full inline-flex items-center justify-center gap-1.5 px-3 py-2 rounded bg-[#0F4C81] hover:bg-[#0B3B64] text-white text-xs font-bold"
                  >
                    <LayoutDashboard className="w-3.5 h-3.5" />
                    <span>العودة للوحة النظام العام</span>
                  </button>
                )}
              </div>
            </aside>
          </div>
        )}
      </div>
    );
  }

  return (
    <div
      dir="rtl"
      className="bg-[#F4F7FA] border border-[#B2C9DE] rounded-md overflow-hidden"
    >
      {/* ترويسة قالب الصيدليات */}
      <div className="bg-[#0F4C81] text-white px-3 py-1.5 flex flex-wrap items-center justify-between gap-2">
        <div>
          <h2 className="text-xs sm:text-sm font-bold leading-snug">
            نظام إدارة الصيدليات والمستلزمات الطبية — {facilityName}
          </h2>
          <p className="text-[10.5px] text-[#DCE9F5]">
            {autoApplied
              ? `مفعّل تلقائياً لهذا النشاط (${activityName || 'صيدلية'}) لجميع المستخدمين والمنشآت المطابقة`
              : 'نقطة بيع جدولية بالبحث والباركود فقط · تشغيلات وصلاحية بالأقرب انتهاءً · تعدد وحدات (علبة / شريط / حبة)'}
          </p>
        </div>
        <div className="flex items-center gap-3 text-[10.5px] text-[#DCE9F5] tabular-nums whitespace-nowrap">
          <span>الأصناف: <strong className="text-white">{state.drugs.length}</strong></span>
          <span>منتهي: <strong className="text-[#FECACA]">{alertCounts.expired}</strong></span>
          <span>نواقص: <strong className="text-[#FDE68A]">{alertCounts.low}</strong></span>
        </div>
      </div>

      {/* شريط تنقل أقسام الصيدلية */}
      <nav
        aria-label="أقسام قالب الصيدلية"
        className="bg-[#CFE0EF] border-b border-[#9BB7D0] px-1.5 pt-1 flex items-end gap-0.5 overflow-x-auto"
      >
        {tabs.map((tab) => {
          const Icon = tab.icon;
          const active = activeTab === tab.id;
          return (
            <button
              key={tab.id}
              type="button"
              onClick={() => setActiveTab(tab.id)}
              className={`inline-flex items-center gap-1 px-2.5 py-1 text-[11px] font-bold rounded-t border-x border-t transition-colors whitespace-nowrap shrink-0 ${
                active
                  ? 'bg-[#EBF1F7] text-[#0F4C81] border-[#9BB7D0] -mb-px'
                  : 'bg-[#DCE9F5] text-[#2A4763] border-transparent hover:bg-[#E7F0F9]'
              }`}
            >
              <Icon className="w-3 h-3 shrink-0" />
              <span>{tab.label}</span>
              {typeof tab.count === 'number' && tab.count > 0 && (
                <span className="tabular-nums text-[10px] font-bold text-[#991B1B]">
                  ({tab.count})
                </span>
              )}
            </button>
          );
        })}
      </nav>

      {/* محتوى القسم النشط */}
      <div className="p-2">{workspaceContent}</div>
    </div>
  );
};
