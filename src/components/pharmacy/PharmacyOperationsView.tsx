import React, { useEffect, useMemo, useState } from 'react';
import {
  Calculator,
  CheckCircle2,
  ClipboardCheck,
  Download,
  History,
  RotateCcw,
  Search,
  TrendingUp,
} from 'lucide-react';
import {
  DrugMovementRecord,
  PharmacyBatch,
  PharmacyDrug,
  PharmacyInvoice,
  ShiftCloseRecord,
  StocktakeAdjustmentRecord,
  SupplierReturnRecord,
  baseUnitsPerBox,
  buildProfitabilityRows,
  classifyExpiry,
  computeShiftSummary,
  computeStocktakeVariance,
  formatBrokenStock,
  formatMoney,
  movementTypeLabelAr,
  sortBatchesFEFO,
  todayIso,
} from '../../utils/pharmacyRules';
import { downloadCsvFile } from '../../utils/pharmacyExport';

type OpsSubTab = 'shift' | 'stocktake' | 'movement' | 'supplier_return' | 'profitability';

interface PharmacyOperationsViewProps {
  drugs: PharmacyDrug[];
  batches: PharmacyBatch[];
  invoices: PharmacyInvoice[];
  movements: DrugMovementRecord[];
  supplierReturns: SupplierReturnRecord[];
  stocktakes: StocktakeAdjustmentRecord[];
  shifts: ShiftCloseRecord[];
  pharmacistName: string;
  deviceId: string;
  hideCosts?: boolean;
  onCloseShift: (shiftDate: string, countedCash: number, notes: string) => void;
  onPostStocktake: (batchId: string, countedBaseUnits: number, reason: string) => void;
  onPostSupplierReturn: (batchId: string, boxesQty: number, reason: string) => void;
  onShowToast: (message: string, type?: 'success' | 'error' | 'info') => void;
}

export const PharmacyOperationsView: React.FC<PharmacyOperationsViewProps> = ({
  drugs,
  batches,
  invoices,
  movements,
  supplierReturns,
  stocktakes,
  shifts,
  pharmacistName,
  deviceId,
  hideCosts = false,
  onCloseShift,
  onPostStocktake,
  onPostSupplierReturn,
  onShowToast,
}) => {
  const [subTab, setSubTab] = useState<OpsSubTab>('shift');

  // 1) Shift close state
  const [shiftDate, setShiftDate] = useState(todayIso());
  const shiftSummary = useMemo(
    () => computeShiftSummary(invoices, shiftDate),
    [invoices, shiftDate]
  );
  const [countedCashInput, setCountedCashInput] = useState<string>('');
  const [shiftNotes, setShiftNotes] = useState('');
  const hasCountedCash = countedCashInput.trim() !== '';
  const parsedCountedCash = hasCountedCash ? Number(countedCashInput) : NaN;
  const isValidCountedCash = hasCountedCash && Number.isFinite(parsedCountedCash) && parsedCountedCash >= 0;
  const shiftVariance = isValidCountedCash
    ? Math.round((parsedCountedCash - shiftSummary.expectedCash) * 100) / 100
    : null;

  // 2) Stocktake state
  const [stQuery, setStQuery] = useState('');
  const [countsDraft, setCountsDraft] = useState<Record<string, string>>({});
  const [stReason, setStReason] = useState('جرد فعلي دوري للرف');

  const stocktakeBatches = useMemo(() => {
    const q = stQuery.trim().toLowerCase();
    return sortBatchesFEFO(batches)
      .map((b) => ({ batch: b, drug: drugs.find((d) => d.id === b.drugId) }))
      .filter((r): r is { batch: PharmacyBatch; drug: PharmacyDrug } => {
        if (!r.drug) return false;
        if (!q) return true;
        return (
          r.drug.tradeName.toLowerCase().includes(q) ||
          r.drug.code.toLowerCase().includes(q) ||
          r.drug.barcodeBox.toLowerCase().includes(q) ||
          r.drug.shelfLocation.toLowerCase().includes(q) ||
          r.batch.batchNo.toLowerCase().includes(q)
        );
      });
  }, [batches, drugs, stQuery]);

  // 3) Movement ledger state
  const [movDrugId, setMovDrugId] = useState<string>('all');
  const [movQuery, setMovQuery] = useState('');
  const filteredMovements = useMemo(() => {
    const q = movQuery.trim().toLowerCase();
    return movements.filter((m) => {
      if (movDrugId !== 'all' && m.drugId !== movDrugId) return false;
      if (!q) return true;
      return (
        m.drugName.toLowerCase().includes(q) ||
        m.docNo.toLowerCase().includes(q) ||
        m.batchNo.toLowerCase().includes(q) ||
        m.byUser.toLowerCase().includes(q)
      );
    });
  }, [movements, movDrugId, movQuery]);

  // 4) Supplier return state
  const [srBatchId, setSrBatchId] = useState<string>(() => {
    const expiredOrSoon = sortBatchesFEFO(batches).find(
      (b) => b.baseUnitsQty > 0 && classifyExpiry(b.expiryDate) !== 'ok'
    );
    return expiredOrSoon?.id || batches[0]?.id || '';
  });
  const [srBoxesQty, setSrBoxesQty] = useState<number>(1);
  const [srReason, setSrReason] = useState('إرجاع تشغيلة قريبة الانتهاء أو منتهية للمورد');

  const returnableBatches = useMemo(
    () =>
      sortBatchesFEFO(batches.filter((b) => b.baseUnitsQty > 0)).map((b) => ({
        batch: b,
        drug: drugs.find((d) => d.id === b.drugId),
      })),
    [batches, drugs]
  );

  useEffect(() => {
    if (returnableBatches.length === 0) {
      if (srBatchId !== '') setSrBatchId('');
      return;
    }
    if (!returnableBatches.some((r) => r.batch.id === srBatchId)) {
      setSrBatchId(returnableBatches[0].batch.id);
    }
  }, [returnableBatches, srBatchId]);

  // 5) Profitability & slow moving
  const [onlySlow, setOnlySlow] = useState(false);
  const profitRows = useMemo(() => {
    const all = buildProfitabilityRows(drugs, batches, invoices);
    return onlySlow ? all.filter((r) => r.isSlowMoving) : all;
  }, [drugs, batches, invoices, onlySlow]);

  const totalsProfit = useMemo(() => {
    const all = buildProfitabilityRows(drugs, batches, invoices);
    return {
      revenue: all.reduce((s, r) => s + r.revenue, 0),
      profit: all.reduce((s, r) => s + r.grossProfit, 0),
      slowCount: all.filter((r) => r.isSlowMoving).length,
      stockValue: all.reduce((s, r) => s + r.stockCostValue, 0),
    };
  }, [drugs, batches, invoices]);

  const handleConfirmCloseShift = () => {
    if (!isValidCountedCash) {
      onShowToast('أدخل النقد الفعلي المعدود قبل اعتماد إغلاق الوردية.', 'error');
      return;
    }
    onCloseShift(
      shiftDate,
      Math.round(parsedCountedCash * 100) / 100,
      shiftNotes.trim() || 'إغلاق وردية اعتيادي'
    );
    setCountedCashInput('');
    setShiftNotes('');
  };

  const handleApplyStocktakeRow = (batch: PharmacyBatch, drug: PharmacyDrug) => {
    const raw = countsDraft[batch.id];
    if (raw === undefined || raw.trim() === '') {
      onShowToast('أدخل الكمية الفعلية بالوحدات الصغرى (حبة) قبل الاعتماد.', 'error');
      return;
    }
    const counted = Math.max(0, Math.round(Number(raw) || 0));
    if (counted === batch.baseUnitsQty) {
      onShowToast(`الرصيد مطابق تماماً لتشغيلة ${batch.batchNo}.`, 'info');
      return;
    }
    onPostStocktake(batch.id, counted, stReason.trim() || 'تسوية جرد فعلي');
    setCountsDraft((prev) => {
      const next = { ...prev };
      delete next[batch.id];
      return next;
    });
  };

  const handleConfirmSupplierReturn = (e: React.FormEvent) => {
    e.preventDefault();
    const target = batches.find((b) => b.id === srBatchId);
    const drug = target ? drugs.find((d) => d.id === target.drugId) : undefined;
    if (!target || !drug) {
      onShowToast('اختر تشغيلة صالحة لإرجاعها للمورد.', 'error');
      return;
    }
    if (srBoxesQty <= 0) {
      onShowToast('أدخل كمية علب أكبر من صفر.', 'error');
      return;
    }
    const needBase = Math.round(srBoxesQty * baseUnitsPerBox(drug));
    if (needBase > target.baseUnitsQty) {
      onShowToast(
        `الكمية المطلوبة للإرجاع تتجاوز رصيد التشغيلة المتاح (${formatBrokenStock(drug, target.baseUnitsQty)}).`,
        'error'
      );
      return;
    }
    onPostSupplierReturn(target.id, srBoxesQty, srReason.trim() || 'مرتجع صلاحية للمورد');
    setSrBoxesQty(1);
  };

  const subTabs: Array<{ id: OpsSubTab; label: string; icon: React.ComponentType<{ className?: string }> }> = [
    { id: 'shift', label: 'إغلاق الوردية والصندوق', icon: Calculator },
    { id: 'stocktake', label: 'الجرد الفعلي والتسويات', icon: ClipboardCheck },
    { id: 'movement', label: 'بطاقة حركة الصنف', icon: History },
    { id: 'supplier_return', label: 'مرتجع الموردين', icon: RotateCcw },
    { id: 'profitability', label: 'الربحية والأصناف الراكدة', icon: TrendingUp },
  ];

  return (
    <div className="space-y-2 text-[#0F1E2E]" data-testid="pharmacy-operations-view">
      {/* شريط الأقسام الفرعية المضغوط */}
      <div className="bg-[#DCE9F5] border border-[#B2C9DE] rounded px-2 py-1 flex flex-wrap items-center gap-1">
        {subTabs.map((t) => {
          const Icon = t.icon;
          const active = subTab === t.id;
          return (
            <button
              key={t.id}
              type="button"
              onClick={() => setSubTab(t.id)}
              className={`inline-flex items-center gap-1 px-2.5 py-1 rounded text-[11px] font-bold border transition-colors whitespace-nowrap shrink-0 ${
                active
                  ? 'bg-[#0F4C81] text-white border-[#0F4C81]'
                  : 'bg-white text-[#234361] border-[#9BB7D0] hover:bg-[#F0F6FC]'
              }`}
            >
              <Icon className="w-3 h-3 shrink-0" />
              <span>{t.label}</span>
            </button>
          );
        })}
      </div>

      {/* 1. إغلاق الوردية وتسليم الصندوق */}
      {subTab === 'shift' && (
        <div className="space-y-2">
          <div className="bg-white border border-[#9BB7D0] rounded p-2.5 space-y-2">
            <div className="flex flex-wrap items-center justify-between gap-2 border-b border-[#DCE6F0] pb-1.5">
              <div className="text-xs font-bold text-[#0F3152]">
                مطابقة الصندوق وإغلاق الوردية ({pharmacistName} — {deviceId})
              </div>
              <label className="inline-flex items-center gap-1.5 text-[11px] text-[#335270]">
                <span>تاريخ الوردية:</span>
                <input
                  type="date"
                  value={shiftDate}
                  onChange={(e) => setShiftDate(e.target.value)}
                  className="h-6 px-1.5 bg-white border border-[#9BB7D0] rounded-sm text-[11px] tabular-nums"
                />
              </label>
            </div>

            <div className="grid grid-cols-2 sm:grid-cols-4 lg:grid-cols-7 gap-1.5 text-[11px]">
              {[
                { label: 'الفواتير', val: String(shiftSummary.invoiceCount), cls: 'text-[#0F3152]' },
                { label: 'مبيعات نقدية', val: formatMoney(shiftSummary.cashSales), cls: 'text-[#0E7C6B]' },
                { label: 'تحويل / بطاقة', val: formatMoney(shiftSummary.transferSales), cls: 'text-[#0F4C81]' },
                { label: 'مبيعات آجلة', val: formatMoney(shiftSummary.creditSales), cls: 'text-[#B45309]' },
                { label: 'تحمّل التأمين', val: formatMoney(shiftSummary.insuranceShare), cls: 'text-[#0F4C81]' },
                { label: 'المرتجعات', val: formatMoney(shiftSummary.returnsTotal), cls: 'text-[#B91C1C]' },
                { label: 'النقد المتوقع', val: formatMoney(shiftSummary.expectedCash), cls: 'text-white bg-[#0F4C81] border-[#0F4C81]' },
              ].map((k) => (
                <div
                  key={k.label}
                  className={`border border-[#C6D8E8] rounded px-2 py-1.5 bg-[#F6F9FC] ${
                    k.label === 'النقد المتوقع' ? '!bg-[#0F4C81] !border-[#0F4C81] text-white' : ''
                  }`}
                >
                  <div className={`text-[10px] ${k.label === 'النقد المتوقع' ? 'text-[#DCE9F5]' : 'text-[#4E6B87]'}`}>
                    {k.label}
                  </div>
                  <div className={`text-xs font-bold tabular-nums mt-0.5 ${k.cls}`}>{k.val}</div>
                </div>
              ))}
            </div>

            <div className="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-[170px_170px_1fr_auto] items-end gap-2.5 pt-1 text-[11px] bg-[#EEF4FA] border border-[#C6D8E8] rounded p-2.5">
              <label className="space-y-0.5 min-w-0">
                <span className="font-semibold text-[#234361] block">النقد الفعلي المعدود *</span>
                <input
                  type="number"
                  min={0}
                  step="0.01"
                  value={countedCashInput}
                  onChange={(e) => setCountedCashInput(e.target.value)}
                  placeholder={`المتوقع: ${formatMoney(shiftSummary.expectedCash)}`}
                  className="w-full h-7 px-2 bg-white border border-[#9BB7D0] rounded-sm text-[11px] font-bold tabular-nums"
                />
              </label>
              <div className="space-y-0.5 min-w-0">
                <span className="font-semibold text-[#234361] block">الفرق (عجز / زيادة)</span>
                <div
                  className={`h-7 px-2.5 flex items-center rounded-sm border font-bold tabular-nums whitespace-nowrap ${
                    shiftVariance === null
                      ? 'bg-white border-[#CBD8E6] text-[#54708A]'
                      : shiftVariance === 0
                        ? 'bg-[#EAF6F3] border-[#9AD1C5] text-[#0E7C6B]'
                        : shiftVariance > 0
                          ? 'bg-[#E5F0FB] border-[#9BB7D0] text-[#0F4C81]'
                          : 'bg-[#FEF2F2] border-[#F2B8B8] text-[#B91C1C]'
                  }`}
                >
                  {shiftVariance === null
                    ? 'بانتظار إدخال النقد'
                    : shiftVariance === 0
                      ? '0.00 (مطابق)'
                      : shiftVariance > 0
                        ? `+${formatMoney(shiftVariance)} (زيادة)`
                        : `${formatMoney(shiftVariance)} (عجز)`}
                </div>
              </div>
              <label className="space-y-0.5 min-w-0">
                <span className="font-semibold text-[#234361] block">ملاحظات تسليم الوردية</span>
                <input
                  type="text"
                  value={shiftNotes}
                  onChange={(e) => setShiftNotes(e.target.value)}
                  placeholder="ملاحظة للمستلم أو المدير..."
                  className="w-full h-7 px-2 bg-white border border-[#9BB7D0] rounded-sm text-[11px]"
                />
              </label>
              <button
                type="button"
                onClick={handleConfirmCloseShift}
                className="inline-flex items-center justify-center gap-1 h-7 px-3 rounded bg-[#0E7C6B] hover:bg-[#0B6658] text-white font-bold text-[11px] whitespace-nowrap shrink-0"
              >
                <CheckCircle2 className="w-3.5 h-3.5" />
                <span>اعتماد إغلاق الوردية</span>
              </button>
            </div>
          </div>

          <div className="bg-white border border-[#9BB7D0] rounded overflow-hidden">
            <div className="bg-[#DCE9F5] border-b border-[#B2C9DE] px-2.5 py-1 flex items-center justify-between text-[11px] font-bold text-[#0F3152]">
              <span>سجل الورديات المغلقة ({shifts.length})</span>
              <button
                type="button"
                onClick={() =>
                  downloadCsvFile(
                    'pharmacy-shifts.csv',
                    ['المستند', 'التاريخ', 'الوقت', 'الصيدلي', 'الفواتير', 'نقدي', 'تحويل', 'آجل', 'تأمين', 'مرتجع', 'متوقع', 'فعلي', 'الفرق'],
                    shifts.map((s) => [
                      s.docNo,
                      s.date,
                      s.closedAt,
                      s.pharmacistName,
                      s.invoiceCount,
                      s.cashSales,
                      s.transferSales,
                      s.creditSales,
                      s.insuranceShare,
                      s.returnsTotal,
                      s.expectedCash,
                      s.countedCash,
                      s.variance,
                    ])
                  )
                }
                className="inline-flex items-center gap-1 px-2 py-0.5 rounded bg-white border border-[#9BB7D0] text-[#0F4C81] text-[10.5px] font-bold"
              >
                <Download className="w-3 h-3" />
                <span>تصدير</span>
              </button>
            </div>
            <div className="overflow-x-auto">
              <table className="w-full text-[11px] border-collapse min-w-[780px]">
                <thead className="bg-[#EEF4FA] text-[#0F3152]">
                  <tr>
                    <th className="border-b border-l border-[#C6D8E8] px-2 py-1 text-center">المستند</th>
                    <th className="border-b border-l border-[#C6D8E8] px-2 py-1 text-center">التاريخ</th>
                    <th className="border-b border-l border-[#C6D8E8] px-2 py-1 text-right">الصيدلي</th>
                    <th className="border-b border-l border-[#C6D8E8] px-2 py-1 text-center">الفواتير</th>
                    <th className="border-b border-l border-[#C6D8E8] px-2 py-1 text-left">نقدي</th>
                    <th className="border-b border-l border-[#C6D8E8] px-2 py-1 text-left">تحويل</th>
                    <th className="border-b border-l border-[#C6D8E8] px-2 py-1 text-left">تأمين</th>
                    <th className="border-b border-l border-[#C6D8E8] px-2 py-1 text-left">المتوقع</th>
                    <th className="border-b border-l border-[#C6D8E8] px-2 py-1 text-left">الفعلي</th>
                    <th className="border-b border-[#C6D8E8] px-2 py-1 text-left">الفرق</th>
                  </tr>
                </thead>
                <tbody>
                  {shifts.length === 0 ? (
                    <tr>
                      <td colSpan={10} className="py-5 text-center text-[#54708A]">
                        لا توجد ورديات مغلقة بعد.
                      </td>
                    </tr>
                  ) : (
                    shifts.map((s) => (
                      <tr key={s.id} className="border-b border-[#DCE6F0] hover:bg-[#F5F9FD]">
                        <td className="border-l border-[#DCE6F0] px-2 py-1 text-center tabular-nums font-bold text-[#0F4C81]">{s.docNo}</td>
                        <td className="border-l border-[#DCE6F0] px-2 py-1 text-center tabular-nums">{s.date} {s.closedAt}</td>
                        <td className="border-l border-[#DCE6F0] px-2 py-1">{s.pharmacistName}</td>
                        <td className="border-l border-[#DCE6F0] px-2 py-1 text-center tabular-nums">{s.invoiceCount}</td>
                        <td className="border-l border-[#DCE6F0] px-2 py-1 text-left tabular-nums">{formatMoney(s.cashSales)}</td>
                        <td className="border-l border-[#DCE6F0] px-2 py-1 text-left tabular-nums">{formatMoney(s.transferSales)}</td>
                        <td className="border-l border-[#DCE6F0] px-2 py-1 text-left tabular-nums">{formatMoney(s.insuranceShare)}</td>
                        <td className="border-l border-[#DCE6F0] px-2 py-1 text-left tabular-nums font-semibold">{formatMoney(s.expectedCash)}</td>
                        <td className="border-l border-[#DCE6F0] px-2 py-1 text-left tabular-nums font-bold">{formatMoney(s.countedCash)}</td>
                        <td className={`px-2 py-1 text-left tabular-nums font-bold ${s.variance === 0 ? 'text-[#0E7C6B]' : s.variance > 0 ? 'text-[#0F4C81]' : 'text-[#B91C1C]'}`}>
                          {s.variance > 0 ? `+${formatMoney(s.variance)}` : formatMoney(s.variance)}
                        </td>
                      </tr>
                    ))
                  )}
                </tbody>
              </table>
            </div>
          </div>
        </div>
      )}

      {/* 2. الجرد الفعلي وتسوية الفروقات */}
      {subTab === 'stocktake' && (
        <div className="space-y-2">
          <div className="bg-[#EEF4FA] border border-[#B2C9DE] rounded p-2 flex flex-wrap items-center gap-2 text-[11px]">
            <div className="relative flex-1 min-w-[200px]">
              <Search className="w-3.5 h-3.5 text-[#54708A] absolute right-2 top-1/2 -translate-y-1/2" />
              <input
                type="text"
                value={stQuery}
                onChange={(e) => setStQuery(e.target.value)}
                placeholder="امسح الباركود أو ابحث بالدواء / الرف / التشغيلة للجرد السريع..."
                className="w-full h-6 pr-7 pl-2 bg-white border border-[#9BB7D0] rounded-sm text-[11px]"
              />
            </div>
            <label className="inline-flex items-center gap-1">
              <span className="font-semibold text-[#234361]">سبب التسوية:</span>
              <input
                type="text"
                value={stReason}
                onChange={(e) => setStReason(e.target.value)}
                className="w-44 h-6 px-2 bg-white border border-[#9BB7D0] rounded-sm text-[11px]"
              />
            </label>
          </div>

          <div className="bg-white border border-[#9BB7D0] rounded overflow-hidden">
            <div className="overflow-x-auto max-h-[420px] overflow-y-auto">
              <table className="w-full text-[11px] border-collapse min-w-[820px]">
                <thead className="bg-[#DCE9F5] text-[#0F3152] sticky top-0">
                  <tr>
                    <th className="border-b border-l border-[#B2C9DE] px-2 py-1 text-right">الدواء</th>
                    <th className="border-b border-l border-[#B2C9DE] px-1.5 py-1 text-center">الرف</th>
                    <th className="border-b border-l border-[#B2C9DE] px-1.5 py-1 text-center">التشغيلة</th>
                    <th className="border-b border-l border-[#B2C9DE] px-1.5 py-1 text-center">الانتهاء</th>
                    <th className="border-b border-l border-[#B2C9DE] px-2 py-1 text-right">الرصيد الدفتري</th>
                    <th className="border-b border-l border-[#B2C9DE] px-1.5 py-1 text-center w-24">العدّ الفعلي (حبة)</th>
                    <th className="border-b border-l border-[#B2C9DE] px-1.5 py-1 text-center w-20">الفرق</th>
                    {!hideCosts && (
                      <th className="border-b border-l border-[#B2C9DE] px-1.5 py-1 text-left w-24">أثر التكلفة</th>
                    )}
                    <th className="border-b border-[#B2C9DE] px-1.5 py-1 text-center w-20">اعتماد</th>
                  </tr>
                </thead>
                <tbody>
                  {stocktakeBatches.map(({ batch, drug }, idx) => {
                    const perBox = baseUnitsPerBox(drug);
                    const draftVal = countsDraft[batch.id];
                    const hasDraft = draftVal !== undefined && draftVal.trim() !== '';
                    const counted = hasDraft ? Math.max(0, Math.round(Number(draftVal) || 0)) : batch.baseUnitsQty;
                    const v = computeStocktakeVariance(batch.baseUnitsQty, counted, batch.buyPricePerBox, perBox);
                    return (
                      <tr key={batch.id} className={`border-b border-[#DCE6F0] ${idx % 2 === 1 ? 'bg-[#F8FBFE]' : 'bg-white'}`}>
                        <td className="border-l border-[#DCE6F0] px-2 py-0.5 font-bold truncate max-w-[200px]" title={drug.tradeName}>
                          {drug.tradeName}
                        </td>
                        <td className="border-l border-[#DCE6F0] px-1.5 py-0.5 text-center tabular-nums text-[#335270]">{drug.shelfLocation}</td>
                        <td className="border-l border-[#DCE6F0] px-1.5 py-0.5 text-center tabular-nums">{batch.batchNo}</td>
                        <td className="border-l border-[#DCE6F0] px-1.5 py-0.5 text-center tabular-nums">{batch.expiryDate}</td>
                        <td className="border-l border-[#DCE6F0] px-2 py-0.5 tabular-nums text-[#0F4C81]">
                          {batch.baseUnitsQty} حبة <span className="text-[10px] text-[#54708A]">({formatBrokenStock(drug, batch.baseUnitsQty)})</span>
                        </td>
                        <td className="border-l border-[#DCE6F0] px-1 py-0.5">
                          <input
                            type="number"
                            min={0}
                            step={1}
                            value={draftVal ?? ''}
                            placeholder={String(batch.baseUnitsQty)}
                            onChange={(e) =>
                              setCountsDraft((prev) => ({ ...prev, [batch.id]: e.target.value }))
                            }
                            className="w-full h-[22px] px-1 bg-white border border-[#9BB7D0] rounded-sm text-[11px] tabular-nums text-center font-bold"
                          />
                        </td>
                        <td className={`border-l border-[#DCE6F0] px-1.5 py-0.5 text-center tabular-nums font-bold ${v.diffBaseUnits === 0 ? 'text-[#54708A]' : v.diffBaseUnits > 0 ? 'text-[#0F4C81]' : 'text-[#B91C1C]'}`}>
                          {v.diffBaseUnits > 0 ? `+${v.diffBaseUnits}` : v.diffBaseUnits}
                        </td>
                        {!hideCosts && (
                          <td className="border-l border-[#DCE6F0] px-1.5 py-0.5 text-left tabular-nums">
                            {formatMoney(v.costImpact)}
                          </td>
                        )}
                        <td className="px-1 py-0.5 text-center">
                          <button
                            type="button"
                            disabled={!hasDraft || v.diffBaseUnits === 0}
                            onClick={() => handleApplyStocktakeRow(batch, drug)}
                            className="h-[22px] px-2 rounded bg-[#0E7C6B] hover:bg-[#0B6658] disabled:opacity-40 text-white text-[10px] font-bold"
                          >
                            تسوية
                          </button>
                        </td>
                      </tr>
                    );
                  })}
                </tbody>
              </table>
            </div>
          </div>

          {stocktakes.length > 0 && (
            <div className="bg-white border border-[#B2C9DE] rounded overflow-hidden">
              <div className="bg-[#EEF4FA] border-b border-[#B2C9DE] px-2.5 py-1 text-[11px] font-bold text-[#0F3152]">
                سجل تسويات الجرد ({stocktakes.length})
              </div>
              <div className="overflow-x-auto">
                <table className="w-full text-[11px] border-collapse">
                  <thead className="bg-[#F6F9FC]">
                    <tr>
                      <th className="border-b border-l border-[#DCE6F0] px-2 py-1">المستند</th>
                      <th className="border-b border-l border-[#DCE6F0] px-2 py-1">التاريخ</th>
                      <th className="border-b border-l border-[#DCE6F0] px-2 py-1 text-right">الدواء / التشغيلة</th>
                      <th className="border-b border-l border-[#DCE6F0] px-2 py-1">الدفتري ← الفعلي</th>
                      <th className="border-b border-l border-[#DCE6F0] px-2 py-1">الفرق</th>
                      <th className="border-b border-[#DCE6F0] px-2 py-1 text-right">السبب / المعتمد</th>
                    </tr>
                  </thead>
                  <tbody>
                    {stocktakes.map((st) => (
                      <tr key={st.id} className="border-b border-[#E5ECF4]">
                        <td className="border-l border-[#E5ECF4] px-2 py-1 text-center tabular-nums font-bold">{st.docNo}</td>
                        <td className="border-l border-[#E5ECF4] px-2 py-1 text-center tabular-nums">{st.date}</td>
                        <td className="border-l border-[#E5ECF4] px-2 py-1">{st.drugName} ({st.batchNo})</td>
                        <td className="border-l border-[#E5ECF4] px-2 py-1 text-center tabular-nums">{st.bookBaseUnits} ← {st.countedBaseUnits}</td>
                        <td className={`border-l border-[#E5ECF4] px-2 py-1 text-center tabular-nums font-bold ${st.diffBaseUnits > 0 ? 'text-[#0F4C81]' : 'text-[#B91C1C]'}`}>
                          {st.diffBaseUnits > 0 ? `+${st.diffBaseUnits}` : st.diffBaseUnits}
                        </td>
                        <td className="px-2 py-1">{st.reason} — {st.approvedBy}</td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              </div>
            </div>
          )}
        </div>
      )}

      {/* 3. بطاقة حركة الصنف */}
      {subTab === 'movement' && (
        <div className="space-y-2">
          <div className="bg-[#EEF4FA] border border-[#B2C9DE] rounded p-2 flex flex-wrap items-center justify-between gap-2 text-[11px]">
            <div className="flex flex-wrap items-center gap-2 flex-1">
              <select
                value={movDrugId}
                onChange={(e) => setMovDrugId(e.target.value)}
                className="h-6 px-2 bg-white border border-[#9BB7D0] rounded-sm text-[11px] font-semibold max-w-[240px]"
              >
                <option value="all">جميع الأصناف</option>
                {drugs.map((d) => (
                  <option key={d.id} value={d.id}>
                    {d.code} — {d.tradeName}
                  </option>
                ))}
              </select>
              <input
                type="text"
                value={movQuery}
                onChange={(e) => setMovQuery(e.target.value)}
                placeholder="فلتر برقم المستند أو التشغيلة أو المستخدم..."
                className="h-6 px-2 bg-white border border-[#9BB7D0] rounded-sm text-[11px] flex-1 min-w-[180px]"
              />
            </div>
            <button
              type="button"
              onClick={() =>
                downloadCsvFile(
                  'pharmacy-drug-movements.csv',
                  ['التاريخ', 'الوقت', 'الحركة', 'المستند', 'الدواء', 'التشغيلة', 'التغير (حبة)', 'الرصيد بعد', 'المستخدم', 'ملاحظة'],
                  filteredMovements.map((m) => [
                    m.date,
                    m.time,
                    movementTypeLabelAr(m.type),
                    m.docNo,
                    m.drugName,
                    m.batchNo,
                    m.deltaBaseUnits,
                    m.balanceAfterBaseUnits,
                    m.byUser,
                    m.note,
                  ])
                )
              }
              className="inline-flex items-center gap-1 h-6 px-2 rounded bg-white border border-[#9BB7D0] text-[#0F4C81] font-bold"
            >
              <Download className="w-3 h-3" />
              <span>تصدير الحركة</span>
            </button>
          </div>

          <div className="bg-white border border-[#9BB7D0] rounded overflow-hidden">
            <div className="overflow-x-auto max-h-[460px] overflow-y-auto">
              <table className="w-full text-[11px] border-collapse min-w-[780px]">
                <thead className="bg-[#DCE9F5] text-[#0F3152] sticky top-0">
                  <tr>
                    <th className="border-b border-l border-[#B2C9DE] px-2 py-1 text-center">التاريخ / الوقت</th>
                    <th className="border-b border-l border-[#B2C9DE] px-2 py-1 text-center">نوع الحركة</th>
                    <th className="border-b border-l border-[#B2C9DE] px-2 py-1 text-center">المستند</th>
                    <th className="border-b border-l border-[#B2C9DE] px-2 py-1 text-right">الدواء</th>
                    <th className="border-b border-l border-[#B2C9DE] px-2 py-1 text-center">التشغيلة</th>
                    <th className="border-b border-l border-[#B2C9DE] px-2 py-1 text-center">التغير (حبة)</th>
                    <th className="border-b border-l border-[#B2C9DE] px-2 py-1 text-center">الرصيد بعد</th>
                    <th className="border-b border-[#B2C9DE] px-2 py-1 text-right">المستخدم / البيان</th>
                  </tr>
                </thead>
                <tbody>
                  {filteredMovements.length === 0 ? (
                    <tr>
                      <td colSpan={8} className="py-6 text-center text-[#54708A]">
                        لا توجد حركات مسجلة بعد — تُسجَّل الحركات تلقائياً مع كل بيع أو مرتجع أو شراء أو جرد أو إتلاف.
                      </td>
                    </tr>
                  ) : (
                    filteredMovements.map((m, idx) => (
                      <tr key={m.id} className={`border-b border-[#DCE6F0] ${idx % 2 === 1 ? 'bg-[#F8FBFE]' : 'bg-white'}`}>
                        <td className="border-l border-[#DCE6F0] px-2 py-0.5 text-center tabular-nums">{m.date} {m.time}</td>
                        <td className="border-l border-[#DCE6F0] px-2 py-0.5 text-center font-bold">{movementTypeLabelAr(m.type)}</td>
                        <td className="border-l border-[#DCE6F0] px-2 py-0.5 text-center tabular-nums font-semibold text-[#0F4C81]">{m.docNo}</td>
                        <td className="border-l border-[#DCE6F0] px-2 py-0.5 font-bold">{m.drugName}</td>
                        <td className="border-l border-[#DCE6F0] px-2 py-0.5 text-center tabular-nums">{m.batchNo}</td>
                        <td className={`border-l border-[#DCE6F0] px-2 py-0.5 text-center tabular-nums font-bold ${m.deltaBaseUnits >= 0 ? 'text-[#0E7C6B]' : 'text-[#B91C1C]'}`}>
                          {m.deltaBaseUnits > 0 ? `+${m.deltaBaseUnits}` : m.deltaBaseUnits}
                        </td>
                        <td className="border-l border-[#DCE6F0] px-2 py-0.5 text-center tabular-nums font-semibold">{m.balanceAfterBaseUnits}</td>
                        <td className="px-2 py-0.5">{m.byUser}{m.note ? ` — ${m.note}` : ''}</td>
                      </tr>
                    ))
                  )}
                </tbody>
              </table>
            </div>
          </div>
        </div>
      )}

      {/* 4. مرتجع الموردين */}
      {subTab === 'supplier_return' && (
        <div className="space-y-2">
          <form onSubmit={handleConfirmSupplierReturn} className="bg-[#EEF4FA] border border-[#B2C9DE] rounded p-2.5 grid grid-cols-1 md:grid-cols-[1fr_110px_1fr_auto] gap-2 items-end text-[11px]">
            <label className="space-y-0.5">
              <span className="font-semibold text-[#234361] block">اختر الدواء والتشغيلة لإرجاعها للمورد</span>
              <select
                value={srBatchId}
                onChange={(e) => setSrBatchId(e.target.value)}
                className="w-full h-6 px-2 bg-white border border-[#9BB7D0] rounded-sm text-[11px]"
              >
                {returnableBatches.map(({ batch, drug }) => (
                  <option key={batch.id} value={batch.id}>
                    {drug?.tradeName} — تشغيلة {batch.batchNo} — انتهاء {batch.expiryDate} — {batch.supplierName} ({drug ? formatBrokenStock(drug, batch.baseUnitsQty) : batch.baseUnitsQty})
                  </option>
                ))}
              </select>
            </label>
            <label className="space-y-0.5">
              <span className="font-semibold text-[#234361] block">عدد العلب</span>
              <input
                type="number"
                min={0.5}
                step={0.5}
                value={srBoxesQty}
                onChange={(e) => setSrBoxesQty(Math.max(0, Number(e.target.value) || 0))}
                className="w-full h-6 px-2 bg-white border border-[#9BB7D0] rounded-sm text-[11px] font-bold text-center tabular-nums"
              />
            </label>
            <label className="space-y-0.5">
              <span className="font-semibold text-[#234361] block">سبب الإرجاع</span>
              <input
                type="text"
                value={srReason}
                onChange={(e) => setSrReason(e.target.value)}
                className="w-full h-6 px-2 bg-white border border-[#9BB7D0] rounded-sm text-[11px]"
              />
            </label>
            <button
              type="submit"
              className="h-6 px-3 rounded bg-[#0F4C81] hover:bg-[#0B3B64] text-white font-bold whitespace-nowrap"
            >
              ترحيل مرتجع المورد
            </button>
          </form>

          <div className="bg-white border border-[#9BB7D0] rounded overflow-hidden">
            <div className="bg-[#DCE9F5] border-b border-[#B2C9DE] px-2.5 py-1 flex items-center justify-between text-[11px] font-bold text-[#0F3152]">
              <span>سجل مرتجعات الموردين ({supplierReturns.length})</span>
              <button
                type="button"
                onClick={() =>
                  downloadCsvFile(
                    'pharmacy-supplier-returns.csv',
                    ['المستند', 'التاريخ', 'المورد', 'الدواء', 'التشغيلة', 'الانتهاء', 'العلب', 'القيمة بالتكلفة', 'السبب'],
                    supplierReturns.map((r) => [
                      r.docNo,
                      r.date,
                      r.supplierName,
                      r.drugName,
                      r.batchNo,
                      r.expiryDate,
                      r.boxesQty,
                      r.costValue.toFixed(2),
                      r.reason,
                    ])
                  )
                }
                className="inline-flex items-center gap-1 px-2 py-0.5 rounded bg-white border border-[#9BB7D0] text-[#0F4C81] text-[10.5px] font-bold"
              >
                <Download className="w-3 h-3" />
                <span>تصدير</span>
              </button>
            </div>
            <div className="overflow-x-auto">
              <table className="w-full text-[11px] border-collapse min-w-[720px]">
                <thead className="bg-[#EEF4FA] text-[#0F3152]">
                  <tr>
                    <th className="border-b border-l border-[#C6D8E8] px-2 py-1 text-center">المستند</th>
                    <th className="border-b border-l border-[#C6D8E8] px-2 py-1 text-center">التاريخ</th>
                    <th className="border-b border-l border-[#C6D8E8] px-2 py-1 text-right">المورد</th>
                    <th className="border-b border-l border-[#C6D8E8] px-2 py-1 text-right">الدواء</th>
                    <th className="border-b border-l border-[#C6D8E8] px-2 py-1 text-center">التشغيلة</th>
                    <th className="border-b border-l border-[#C6D8E8] px-2 py-1 text-center">العلب</th>
                    {!hideCosts && <th className="border-b border-l border-[#C6D8E8] px-2 py-1 text-left">القيمة</th>}
                    <th className="border-b border-[#C6D8E8] px-2 py-1 text-right">السبب</th>
                  </tr>
                </thead>
                <tbody>
                  {supplierReturns.length === 0 ? (
                    <tr>
                      <td colSpan={hideCosts ? 7 : 8} className="py-5 text-center text-[#54708A]">
                        لا توجد مرتجعات موردين مسجلة بعد.
                      </td>
                    </tr>
                  ) : (
                    supplierReturns.map((r) => (
                      <tr key={r.id} className="border-b border-[#DCE6F0]">
                        <td className="border-l border-[#DCE6F0] px-2 py-1 text-center tabular-nums font-bold text-[#0F4C81]">{r.docNo}</td>
                        <td className="border-l border-[#DCE6F0] px-2 py-1 text-center tabular-nums">{r.date}</td>
                        <td className="border-l border-[#DCE6F0] px-2 py-1">{r.supplierName}</td>
                        <td className="border-l border-[#DCE6F0] px-2 py-1 font-bold">{r.drugName}</td>
                        <td className="border-l border-[#DCE6F0] px-2 py-1 text-center tabular-nums">{r.batchNo}</td>
                        <td className="border-l border-[#DCE6F0] px-2 py-1 text-center tabular-nums font-bold">{r.boxesQty}</td>
                        {!hideCosts && (
                          <td className="border-l border-[#DCE6F0] px-2 py-1 text-left tabular-nums font-bold">{formatMoney(r.costValue)}</td>
                        )}
                        <td className="px-2 py-1">{r.reason}</td>
                      </tr>
                    ))
                  )}
                </tbody>
              </table>
            </div>
          </div>
        </div>
      )}

      {/* 5. الربحية والأصناف الراكدة */}
      {subTab === 'profitability' && (
        <div className="space-y-2">
          <div className="grid grid-cols-2 sm:grid-cols-4 gap-2 text-[11px]">
            <div className="bg-white border border-[#B2C9DE] rounded px-2.5 py-1.5">
              <div className="text-[#4E6B87] text-[10px]">إجمالي المبيعات المسجلة</div>
              <div className="text-sm font-bold text-[#0F4C81] tabular-nums">{formatMoney(totalsProfit.revenue)}</div>
            </div>
            {!hideCosts && (
              <div className="bg-white border border-[#B2C9DE] rounded px-2.5 py-1.5">
                <div className="text-[#4E6B87] text-[10px]">مجمل الربح التقديري</div>
                <div className="text-sm font-bold text-[#0E7C6B] tabular-nums">{formatMoney(totalsProfit.profit)}</div>
              </div>
            )}
            {!hideCosts && (
              <div className="bg-white border border-[#B2C9DE] rounded px-2.5 py-1.5">
                <div className="text-[#4E6B87] text-[10px]">قيمة المخزون الصالح بالتكلفة</div>
                <div className="text-sm font-bold text-[#0F3152] tabular-nums">{formatMoney(totalsProfit.stockValue)}</div>
              </div>
            )}
            <div className="bg-white border border-[#EBD29F] rounded px-2.5 py-1.5">
              <div className="text-[#92400E] text-[10px]">أصناف راكدة (دون مبيعات)</div>
              <div className="text-sm font-bold text-[#B45309] tabular-nums">{totalsProfit.slowCount} صنف</div>
            </div>
          </div>

          <div className="bg-white border border-[#9BB7D0] rounded overflow-hidden">
            <div className="bg-[#DCE9F5] border-b border-[#B2C9DE] px-2.5 py-1 flex flex-wrap items-center justify-between gap-2 text-[11px]">
              <div className="flex items-center gap-2 font-bold text-[#0F3152]">
                <span>تحليل الربحية والأصناف الراكدة</span>
                <label className="inline-flex items-center gap-1 font-semibold text-[#234361] cursor-pointer">
                  <input
                    type="checkbox"
                    checked={onlySlow}
                    onChange={(e) => setOnlySlow(e.target.checked)}
                    className="w-3.5 h-3.5"
                  />
                  <span>عرض الراكد فقط</span>
                </label>
              </div>
              <button
                type="button"
                onClick={() =>
                  downloadCsvFile(
                    'pharmacy-profitability.csv',
                    ['الصنف', 'الإيرادات', 'التكلفة التقديرية', 'الربح', 'الهامش %', 'المخزون المتاح', 'أقرب صلاحية', 'راكد'],
                    profitRows.map((r) => [
                      r.drug.tradeName,
                      r.revenue.toFixed(2),
                      hideCosts ? '-' : r.estimatedCost.toFixed(2),
                      hideCosts ? '-' : r.grossProfit.toFixed(2),
                      hideCosts ? '-' : `${r.marginPercent}%`,
                      formatBrokenStock(r.drug, r.stockBaseQty),
                      r.earliestExpiry || '-',
                      r.isSlowMoving ? 'نعم' : 'لا',
                    ])
                  )
                }
                className="inline-flex items-center gap-1 px-2 py-0.5 rounded bg-white border border-[#9BB7D0] text-[#0F4C81] text-[10.5px] font-bold"
              >
                <Download className="w-3 h-3" />
                <span>تصدير</span>
              </button>
            </div>
            <div className="overflow-x-auto max-h-[420px] overflow-y-auto">
              <table className="w-full text-[11px] border-collapse min-w-[760px]">
                <thead className="bg-[#EEF4FA] text-[#0F3152] sticky top-0">
                  <tr>
                    <th className="border-b border-l border-[#C6D8E8] px-2 py-1 text-right">الصنف</th>
                    <th className="border-b border-l border-[#C6D8E8] px-2 py-1 text-left">الإيرادات</th>
                    {!hideCosts && <th className="border-b border-l border-[#C6D8E8] px-2 py-1 text-left">التكلفة</th>}
                    {!hideCosts && <th className="border-b border-l border-[#C6D8E8] px-2 py-1 text-left">الربح</th>}
                    {!hideCosts && <th className="border-b border-l border-[#C6D8E8] px-2 py-1 text-center">الهامش %</th>}
                    <th className="border-b border-l border-[#C6D8E8] px-2 py-1 text-right">المتاح الصالح</th>
                    <th className="border-b border-l border-[#C6D8E8] px-2 py-1 text-center">أقرب صلاحية</th>
                    <th className="border-b border-[#C6D8E8] px-2 py-1 text-center">الحالة</th>
                  </tr>
                </thead>
                <tbody>
                  {profitRows.map((r, idx) => (
                    <tr key={r.drug.id} className={`border-b border-[#DCE6F0] ${idx % 2 === 1 ? 'bg-[#F8FBFE]' : 'bg-white'}`}>
                      <td className="border-l border-[#DCE6F0] px-2 py-0.5 font-bold">{r.drug.tradeName}</td>
                      <td className="border-l border-[#DCE6F0] px-2 py-0.5 text-left tabular-nums">{formatMoney(r.revenue)}</td>
                      {!hideCosts && <td className="border-l border-[#DCE6F0] px-2 py-0.5 text-left tabular-nums">{formatMoney(r.estimatedCost)}</td>}
                      {!hideCosts && <td className="border-l border-[#DCE6F0] px-2 py-0.5 text-left tabular-nums font-bold text-[#0E7C6B]">{formatMoney(r.grossProfit)}</td>}
                      {!hideCosts && <td className="border-l border-[#DCE6F0] px-2 py-0.5 text-center tabular-nums">{r.marginPercent}%</td>}
                      <td className="border-l border-[#DCE6F0] px-2 py-0.5 tabular-nums">{formatBrokenStock(r.drug, r.stockBaseQty)}</td>
                      <td className="border-l border-[#DCE6F0] px-2 py-0.5 text-center tabular-nums">{r.earliestExpiry || '—'}</td>
                      <td className={`px-2 py-0.5 text-center font-bold ${r.isSlowMoving ? 'text-[#B45309]' : 'text-[#0E7C6B]'}`}>
                        {r.isSlowMoving ? 'راكد' : 'نشط'}
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          </div>
        </div>
      )}
    </div>
  );
};
