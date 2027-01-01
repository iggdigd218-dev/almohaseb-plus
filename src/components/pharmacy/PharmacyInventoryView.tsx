import React, { useMemo, useState } from 'react';
import {
  ChevronDown,
  ChevronLeft,
  PackagePlus,
  Plus,
  Search,
  Trash2,
  X,
  ShieldAlert,
} from 'lucide-react';
import {
  PharmacyBatch,
  PharmacyDrug,
  DrugControlLevel,
  baseUnitsPerBox,
  classifyExpiry,
  controlLabelAr,
  expiryStatusLabelAr,
  formatBrokenStock,
  formatMoney,
  sellableBaseUnits,
  sortBatchesFEFO,
  todayIso,
  totalBaseUnits,
} from '../../utils/pharmacyRules';

function makeInvId(prefix: string): string {
  if (typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function') {
    return `${prefix}-${crypto.randomUUID()}`;
  }
  return `${prefix}-${Date.now()}-${Math.random().toString(36).slice(2, 8)}`;
}

interface PharmacyInventoryViewProps {
  drugs: PharmacyDrug[];
  batches: PharmacyBatch[];
  hideCosts?: boolean;
  onAddDrug: (drug: PharmacyDrug) => void;
  onAddBatch: (batch: PharmacyBatch) => void;
  onToggleQuarantine: (batchId: string) => void;
  onDisposeBatch: (batchId: string, reason: string) => void;
  onShowToast: (message: string, type?: 'success' | 'error' | 'info') => void;
}

type InventoryFilter = 'all' | 'expired' | 'soon' | 'low' | 'cold' | 'controlled';

export const PharmacyInventoryView: React.FC<PharmacyInventoryViewProps> = ({
  drugs,
  batches,
  hideCosts = false,
  onAddDrug,
  onAddBatch,
  onToggleQuarantine,
  onDisposeBatch,
  onShowToast,
}) => {
  const [filter, setFilter] = useState<InventoryFilter>('all');
  const [query, setQuery] = useState('');
  const [expandedDrugId, setExpandedDrugId] = useState<string | null>(drugs[0]?.id ?? null);
  const [showAddDrug, setShowAddDrug] = useState(false);
  const [batchModalDrug, setBatchModalDrug] = useState<PharmacyDrug | null>(null);
  const [disposeTarget, setDisposeTarget] = useState<PharmacyBatch | null>(null);
  const [disposeReason, setDisposeReason] = useState('إتلاف دواء منتهي الصلاحية بمحضر رسمي');

  // نموذج دواء جديد
  const [newDrug, setNewDrug] = useState({
    code: '',
    tradeName: '',
    scientificName: '',
    strength: '',
    dosageForm: 'أقراص',
    manufacturer: '',
    category: 'عام',
    barcodeBox: '',
    barcodeStrip: '',
    stripsPerBox: 2,
    unitsPerStrip: 10,
    shelfLocation: 'A-01',
    coldChain: false,
    controlLevel: 'otc' as DrugControlLevel,
    minStockBoxes: 10,
    preferredSupplier: '',
    buyPriceBox: 0,
    sellPriceBox: 0,
    sellPriceStrip: 0,
    sellPriceUnit: 0,
    dosageHint: '',
  });

  // نموذج تشغيلة جديدة
  const [newBatch, setNewBatch] = useState({
    batchNo: '',
    mfgDate: todayIso(),
    expiryDate: '',
    boxesQty: 1,
    buyPricePerBox: 0,
    sellPricePerBox: 0,
    supplierName: '',
  });

  const rows = useMemo(() => {
    const q = query.trim().toLowerCase();
    return drugs
      .map((drug) => {
        const drugBatches = sortBatchesFEFO(batches.filter((b) => b.drugId === drug.id));
        const sellable = sellableBaseUnits(batches, drug.id);
        const total = totalBaseUnits(batches, drug.id);
        const minBase = drug.minStockBoxes * baseUnitsPerBox(drug);
        const hasExpired = drugBatches.some(
          (b) => b.baseUnitsQty > 0 && classifyExpiry(b.expiryDate) === 'expired'
        );
        const hasSoon = drugBatches.some((b) => {
          const s = classifyExpiry(b.expiryDate);
          return b.baseUnitsQty > 0 && (s === 'critical_30' || s === 'soon_90');
        });
        const earliestValid = drugBatches.find(
          (b) =>
            !b.quarantined &&
            b.baseUnitsQty > 0 &&
            classifyExpiry(b.expiryDate) !== 'expired'
        );
        const isLow = sellable < minBase;
        return { drug, drugBatches, sellable, total, hasExpired, hasSoon, earliestValid, isLow };
      })
      .filter((r) => {
        if (filter === 'expired' && !r.hasExpired) return false;
        if (filter === 'soon' && !r.hasSoon) return false;
        if (filter === 'low' && !r.isLow) return false;
        if (filter === 'cold' && !r.drug.coldChain) return false;
        if (filter === 'controlled' && r.drug.controlLevel === 'otc') return false;
        if (!q) return true;
        return (
          r.drug.code.toLowerCase().includes(q) ||
          r.drug.tradeName.toLowerCase().includes(q) ||
          r.drug.scientificName.toLowerCase().includes(q) ||
          r.drug.manufacturer.toLowerCase().includes(q) ||
          r.drug.shelfLocation.toLowerCase().includes(q) ||
          r.drugBatches.some((b) => b.batchNo.toLowerCase().includes(q))
        );
      });
  }, [drugs, batches, filter, query]);

  const handleSubmitDrug = (e: React.FormEvent) => {
    e.preventDefault();
    if (!newDrug.tradeName.trim() || !newDrug.scientificName.trim()) {
      onShowToast('الاسم التجاري والمادة الفعالة مطلوبان.', 'error');
      return;
    }
    const candidateCode =
      newDrug.code.trim() || `001-${Math.floor(2000 + Math.random() * 7000)}`;
    const normCode = candidateCode.toLowerCase();
    if (drugs.some((d) => d.code.trim().toLowerCase() === normCode)) {
      onShowToast(`رقم الصنف ${candidateCode} مسجل مسبقاً لدواء آخر.`, 'error');
      return;
    }
    const candidateBarcode = newDrug.barcodeBox.trim() || `${Date.now()}`;
    if (
      candidateBarcode &&
      drugs.some((d) => d.barcodeBox.trim().toLowerCase() === candidateBarcode.toLowerCase())
    ) {
      onShowToast(`باركود العلبة ${candidateBarcode} مستخدم بالفعل لصنف آخر.`, 'error');
      return;
    }

    const created: PharmacyDrug = {
      id: makeInvId('DRG'),
      code: candidateCode,
      tradeName: newDrug.tradeName.trim(),
      scientificName: newDrug.scientificName.trim(),
      strength: newDrug.strength.trim() || '—',
      dosageForm: newDrug.dosageForm,
      manufacturer: newDrug.manufacturer.trim() || 'غير محدد',
      category: newDrug.category.trim() || 'عام',
      barcodeBox: candidateBarcode,
      barcodeStrip: newDrug.barcodeStrip.trim(),
      stripsPerBox: Math.max(1, Number(newDrug.stripsPerBox) || 1),
      unitsPerStrip: Math.max(1, Number(newDrug.unitsPerStrip) || 1),
      shelfLocation: newDrug.shelfLocation.trim() || 'A-01',
      coldChain: newDrug.coldChain,
      controlLevel: newDrug.controlLevel,
      minStockBoxes: Math.max(1, Number(newDrug.minStockBoxes) || 1),
      preferredSupplier: newDrug.preferredSupplier.trim() || 'المورد الرئيسي',
      buyPriceBox: Math.max(0, Number(newDrug.buyPriceBox) || 0),
      sellPriceBox: Math.max(0, Number(newDrug.sellPriceBox) || 0),
      sellPriceStrip: Math.max(0, Number(newDrug.sellPriceStrip) || 0),
      sellPriceUnit: Math.max(0, Number(newDrug.sellPriceUnit) || 0),
      dosageHint: newDrug.dosageHint.trim(),
    };
    onAddDrug(created);
    setShowAddDrug(false);
    setExpandedDrugId(created.id);
    onShowToast(`تم تعريف الصنف الدوائي: ${created.tradeName}`, 'success');
  };

  const openBatchModal = (drug: PharmacyDrug) => {
    setBatchModalDrug(drug);
    setNewBatch({
      batchNo: '',
      mfgDate: todayIso(),
      expiryDate: '',
      boxesQty: 1,
      buyPricePerBox: drug.buyPriceBox,
      sellPricePerBox: drug.sellPriceBox,
      supplierName: drug.preferredSupplier,
    });
  };

  const handleSubmitBatch = (e: React.FormEvent) => {
    e.preventDefault();
    if (!batchModalDrug) return;
    if (!newBatch.batchNo.trim() || !newBatch.expiryDate.trim()) {
      onShowToast('رقم التشغيلة وتاريخ الانتهاء إلزاميان.', 'error');
      return;
    }
    if (classifyExpiry(newBatch.expiryDate) === 'expired') {
      onShowToast('يُمنع إدخال تشغيلة منتهية الصلاحية إلى المخزون النشط.', 'error');
      return;
    }
    const baseUnitsQty =
      Math.max(1, Number(newBatch.boxesQty) || 1) * baseUnitsPerBox(batchModalDrug);
    onAddBatch({
      id: makeInvId('BAT'),
      drugId: batchModalDrug.id,
      batchNo: newBatch.batchNo.trim().toUpperCase(),
      mfgDate: newBatch.mfgDate,
      expiryDate: newBatch.expiryDate,
      baseUnitsQty,
      buyPricePerBox: Math.max(0, Number(newBatch.buyPricePerBox) || 0),
      sellPricePerBox: Math.max(0, Number(newBatch.sellPricePerBox) || 0),
      supplierName: newBatch.supplierName.trim() || batchModalDrug.preferredSupplier,
      receivedAt: todayIso(),
    });
    setBatchModalDrug(null);
    setExpandedDrugId(batchModalDrug.id);
    onShowToast(`تمت إضافة التشغيلة ${newBatch.batchNo.trim().toUpperCase()} بنجاح.`, 'success');
  };

  return (
    <div className="space-y-2 text-[#0F1E2E]" data-testid="pharmacy-inventory-view">
      {/* شريط الفلترة والبحث وإضافة صنف */}
      <div className="bg-[#DCE9F5] border border-[#B2C9DE] rounded p-1.5 flex flex-wrap items-center justify-between gap-1.5">
        <div className="flex flex-wrap items-center gap-1">
          {[
            { id: 'all', label: 'الكل' },
            { id: 'expired', label: 'منتهي الصلاحية' },
            { id: 'soon', label: 'قريب الانتهاء' },
            { id: 'low', label: 'النواقص' },
            { id: 'cold', label: 'سلسلة التبريد' },
            { id: 'controlled', label: 'بوصفة / مراقب' },
          ].map((tab) => (
            <button
              key={tab.id}
              type="button"
              onClick={() => setFilter(tab.id as InventoryFilter)}
              className={`px-2 py-1 text-[11px] font-bold rounded border transition-colors whitespace-nowrap shrink-0 ${
                filter === tab.id
                  ? 'bg-[#0F4C81] text-white border-[#0F4C81]'
                  : 'bg-white text-[#2A4763] border-[#9BB7D0] hover:bg-[#F0F6FC]'
              }`}
            >
              {tab.label}
            </button>
          ))}
        </div>

        <div className="flex flex-wrap items-center gap-1.5">
          <div className="relative">
            <Search className="w-3 h-3 text-[#54708A] absolute right-2 top-1/2 -translate-y-1/2" />
            <input
              type="text"
              value={query}
              onChange={(e) => setQuery(e.target.value)}
              placeholder="بحث باسم الدواء / المادة الفعالة / التشغيلة"
              className="h-7 pr-7 pl-2 w-60 max-w-full bg-white border border-[#9BB7D0] rounded text-[11px] focus:outline-none focus:border-[#0F4C81]"
            />
          </div>
          <button
            type="button"
            onClick={() => setShowAddDrug(true)}
            className="inline-flex items-center gap-1 h-7 px-2.5 rounded bg-[#0E7C6B] hover:bg-[#0B6658] text-white text-[11px] font-bold whitespace-nowrap shrink-0"
          >
            <Plus className="w-3 h-3" />
            <span>تعريف دواء جديد</span>
          </button>
        </div>
      </div>

      {/* جدول المخزون الدوائي المضغوط */}
      <div className="bg-white border border-[#9BB7D0] rounded overflow-hidden">
        <div className="overflow-x-auto">
          <table className="w-full text-[11px] border-collapse min-w-[1000px]">
            <thead>
              <tr className="bg-[#DCE9F5] text-[#0F3152]">
                <th className="border-b border-l border-[#B2C9DE] px-1.5 py-1 w-6"></th>
                <th className="border-b border-l border-[#B2C9DE] px-1.5 py-1 text-right font-bold w-20">رقم الصنف</th>
                <th className="border-b border-l border-[#B2C9DE] px-2 py-1 text-right font-bold min-w-[210px]">الاسم التجاري / التركيز</th>
                <th className="border-b border-l border-[#B2C9DE] px-1.5 py-1 text-right font-bold">المادة الفعالة</th>
                <th className="border-b border-l border-[#B2C9DE] px-1.5 py-1 text-center font-bold w-24">الرقابة</th>
                <th className="border-b border-l border-[#B2C9DE] px-1.5 py-1 text-center font-bold w-14">الرف</th>
                <th className="border-b border-l border-[#B2C9DE] px-1.5 py-1 text-center font-bold w-14">التشغيلات</th>
                <th className="border-b border-l border-[#B2C9DE] px-2 py-1 text-right font-bold">الرصيد الصالح</th>
                <th className="border-b border-l border-[#B2C9DE] px-1.5 py-1 text-center font-bold w-24">أقرب صلاحية</th>
                <th className="border-b border-l border-[#B2C9DE] px-1.5 py-1 text-left font-bold w-20">سعر العلبة</th>
                <th className="border-b border-[#B2C9DE] px-1.5 py-1 text-center font-bold w-24">إجراء</th>
              </tr>
            </thead>
            <tbody>
              {rows.length === 0 ? (
                <tr>
                  <td colSpan={11} className="py-8 text-center text-[#54708A]">
                    لا توجد أصناف مطابقة للفلتر أو البحث المحدد.
                  </td>
                </tr>
              ) : (
                rows.map((r) => {
                  const expanded = expandedDrugId === r.drug.id;
                  const expStatus = r.earliestValid
                    ? classifyExpiry(r.earliestValid.expiryDate)
                    : 'expired';
                  return (
                    <React.Fragment key={r.drug.id}>
                      <tr
                        onClick={() => setExpandedDrugId(expanded ? null : r.drug.id)}
                        className={`cursor-pointer border-b border-[#D5E1EC] transition-colors h-[28px] ${
                          r.hasExpired
                            ? 'bg-[#FEF2F2]/70 hover:bg-[#FEE2E2]/60'
                            : r.isLow
                              ? 'bg-[#FFFBEB]/70 hover:bg-[#FEF3C7]/60'
                              : 'hover:bg-[#F4F8FC]'
                        }`}
                      >
                        <td className="border-l border-[#D5E1EC] px-1 py-0.5 text-center text-[#0F4C81]">
                          {expanded ? (
                            <ChevronDown className="w-3.5 h-3.5 mx-auto" />
                          ) : (
                            <ChevronLeft className="w-3.5 h-3.5 mx-auto" />
                          )}
                        </td>
                        <td className="border-l border-[#D5E1EC] px-1.5 py-0.5 tabular-nums font-semibold text-[#0F4C81] whitespace-nowrap">
                          {r.drug.code}
                        </td>
                        <td
                          className="border-l border-[#D5E1EC] px-2 py-0.5 whitespace-nowrap"
                          title={`${r.drug.tradeName} — ${r.drug.dosageForm} · ${r.drug.manufacturer} · شد ${r.drug.stripsPerBox}×${r.drug.unitsPerStrip}`}
                        >
                          <span className="font-bold text-[#0F1E2E]">{r.drug.tradeName}</span>
                          <span className="text-[10px] text-[#55708A] mr-1.5">
                            ({r.drug.stripsPerBox}×{r.drug.unitsPerStrip})
                          </span>
                        </td>
                        <td className="border-l border-[#D5E1EC] px-1.5 py-0.5 text-[#234361] whitespace-nowrap">
                          {r.drug.scientificName}
                        </td>
                        <td className="border-l border-[#D5E1EC] px-1.5 py-0.5 text-center text-[10px] whitespace-nowrap">
                          {controlLabelAr(r.drug.controlLevel)}
                          {r.drug.coldChain && <span className="font-bold text-[#0F4C81] mr-1">•تبريد</span>}
                        </td>
                        <td className="border-l border-[#D5E1EC] px-1.5 py-0.5 text-center tabular-nums">
                          {r.drug.shelfLocation}
                        </td>
                        <td className="border-l border-[#D5E1EC] px-1.5 py-0.5 text-center tabular-nums font-bold">
                          {r.drugBatches.length}
                        </td>
                        <td className="border-l border-[#D5E1EC] px-2 py-0.5 tabular-nums whitespace-nowrap">
                          <span className="font-bold">{formatBrokenStock(r.drug, r.sellable)}</span>
                          {r.isLow && (
                            <span className="text-[10px] font-bold text-[#B45309] mr-1">(نقص)</span>
                          )}
                          {r.total > r.sellable && (
                            <span className="text-[10px] font-bold text-[#B91C1C] mr-1">(محجور)</span>
                          )}
                        </td>
                        <td
                          className={`border-l border-[#D5E1EC] px-1.5 py-0.5 text-center tabular-nums font-semibold whitespace-nowrap ${
                            expStatus === 'expired'
                              ? 'text-[#B91C1C]'
                              : expStatus === 'critical_30' || expStatus === 'soon_90'
                                ? 'text-[#B45309]'
                                : 'text-[#0E7C6B]'
                          }`}
                        >
                          {r.earliestValid ? r.earliestValid.expiryDate : '—'}
                        </td>
                        <td className="border-l border-[#D5E1EC] px-1.5 py-0.5 text-left tabular-nums font-bold whitespace-nowrap">
                          {formatMoney(r.drug.sellPriceBox)}
                        </td>
                        <td
                          className="px-1.5 py-0.5 text-center whitespace-nowrap"
                          onClick={(e) => e.stopPropagation()}
                        >
                          <button
                            type="button"
                            onClick={() => openBatchModal(r.drug)}
                            className="inline-flex items-center gap-1 px-1.5 py-0.5 rounded border border-[#9BB7D0] bg-white hover:bg-[#E5F0FB] text-[#0F4C81] text-[10px] font-bold whitespace-nowrap"
                          >
                            <PackagePlus className="w-3 h-3" />
                            <span>استلام تشغيلة</span>
                          </button>
                        </td>
                      </tr>

                      {/* جدول التشغيلات التفصيلي (Batch Ledger) */}
                      {expanded && (
                        <tr className="bg-[#F3F7FB] border-b border-[#B2C9DE]">
                          <td colSpan={11} className="p-1.5">
                            <div className="bg-white border border-[#B8CDE0] rounded-sm overflow-hidden">
                              <div className="bg-[#E6F0F8] px-2.5 py-1 text-[10.5px] font-bold text-[#0F3152] flex items-center justify-between">
                                <span>سجل تشغيلات: {r.drug.tradeName} (الأقرب صلاحية أولاً)</span>
                                <span className="tabular-nums">
                                  باركود العلبة: {r.drug.barcodeBox}
                                  {r.drug.barcodeStrip ? ` · الشريط: ${r.drug.barcodeStrip}` : ''}
                                </span>
                              </div>
                              <table className="w-full text-[10.5px] border-collapse">
                                <thead className="bg-[#F0F5FA] text-[#234361]">
                                  <tr>
                                    <th className="border-b border-l border-[#D5E1EC] px-2 py-1 text-right font-bold">رقم التشغيلة</th>
                                    <th className="border-b border-l border-[#D5E1EC] px-2 py-1 text-center font-bold">الإنتاج</th>
                                    <th className="border-b border-l border-[#D5E1EC] px-2 py-1 text-center font-bold">الانتهاء</th>
                                    <th className="border-b border-l border-[#D5E1EC] px-2 py-1 text-right font-bold">المتبقي</th>
                                    {!hideCosts && (
                                      <th className="border-b border-l border-[#D5E1EC] px-2 py-1 text-left font-bold">تكلفة العلبة</th>
                                    )}
                                    <th className="border-b border-l border-[#D5E1EC] px-2 py-1 text-right font-bold">المورد</th>
                                    <th className="border-b border-l border-[#D5E1EC] px-2 py-1 text-center font-bold">الحالة</th>
                                    <th className="border-b border-[#D5E1EC] px-2 py-1 text-center font-bold">تحكم</th>
                                  </tr>
                                </thead>
                                <tbody>
                                  {r.drugBatches.map((b) => {
                                    const st = classifyExpiry(b.expiryDate);
                                    return (
                                      <tr key={b.id} className="border-b border-[#E5ECF4]">
                                        <td className="border-l border-[#E5ECF4] px-2 py-1 tabular-nums font-bold text-[#0F4C81]">
                                          {b.batchNo}
                                        </td>
                                        <td className="border-l border-[#E5ECF4] px-2 py-1 text-center tabular-nums">
                                          {b.mfgDate}
                                        </td>
                                        <td className="border-l border-[#E5ECF4] px-2 py-1 text-center tabular-nums font-semibold">
                                          {b.expiryDate}
                                        </td>
                                        <td className="border-l border-[#E5ECF4] px-2 py-1 tabular-nums">
                                          {formatBrokenStock(r.drug, b.baseUnitsQty)}
                                        </td>
                                        {!hideCosts && (
                                          <td className="border-l border-[#E5ECF4] px-2 py-1 text-left tabular-nums">
                                            {formatMoney(b.buyPricePerBox)}
                                          </td>
                                        )}
                                        <td className="border-l border-[#E5ECF4] px-2 py-1">
                                          {b.supplierName}
                                        </td>
                                        <td
                                          className={`border-l border-[#E5ECF4] px-2 py-1 text-center font-bold ${
                                            b.quarantined || st === 'expired'
                                              ? 'text-[#B91C1C]'
                                              : st === 'critical_30' || st === 'soon_90'
                                                ? 'text-[#B45309]'
                                                : 'text-[#0E7C6B]'
                                          }`}
                                        >
                                          {b.quarantined
                                            ? 'محجور يدوياً'
                                            : expiryStatusLabelAr(st)}
                                        </td>
                                        <td className="px-2 py-0.5 text-center whitespace-nowrap">
                                          <div className="inline-flex items-center gap-1">
                                            {st !== 'expired' && b.baseUnitsQty > 0 && (
                                              <button
                                                type="button"
                                                onClick={() => onToggleQuarantine(b.id)}
                                                className="inline-flex items-center gap-1 px-1.5 py-0.5 rounded border border-[#C3D4E4] bg-white hover:bg-[#F4F8FC] text-[#234361] font-semibold"
                                              >
                                                <ShieldAlert className="w-3 h-3" />
                                                <span>{b.quarantined ? 'فك الحجر' : 'حجر'}</span>
                                              </button>
                                            )}
                                            {b.baseUnitsQty > 0 && (
                                              <button
                                                type="button"
                                                onClick={() => setDisposeTarget(b)}
                                                className="inline-flex items-center gap-1 px-1.5 py-0.5 rounded border border-[#F2C2C2] bg-[#FEF2F2] hover:bg-[#FEE2E2] text-[#B91C1C] font-semibold"
                                              >
                                                <Trash2 className="w-3 h-3" />
                                                <span>إتلاف</span>
                                              </button>
                                            )}
                                          </div>
                                        </td>
                                      </tr>
                                    );
                                  })}
                                </tbody>
                              </table>
                            </div>
                          </td>
                        </tr>
                      )}
                    </React.Fragment>
                  );
                })
              )}
            </tbody>
          </table>
        </div>
      </div>

      {/* نافذة تعريف دواء جديد */}
      {showAddDrug && (
        <div
          className="fixed inset-0 z-50 bg-slate-900/50 flex items-center justify-center p-4"
          onClick={() => setShowAddDrug(false)}
        >
          <form
            onSubmit={handleSubmitDrug}
            onClick={(e) => e.stopPropagation()}
            className="bg-white border border-[#9BB7D0] rounded-md shadow-2xl max-w-2xl w-full overflow-hidden"
          >
            <div className="bg-[#DCE9F5] border-b border-[#B2C9DE] px-4 py-2.5 flex items-center justify-between">
              <h3 className="text-sm font-bold text-[#0F3152]">تعريف صنف دوائي جديد</h3>
              <button
                type="button"
                aria-label="إغلاق"
                onClick={() => setShowAddDrug(false)}
                className="p-1 text-[#3B5978]"
              >
                <X className="w-4 h-4" />
              </button>
            </div>
            <div className="p-4 grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-3 gap-3 text-xs max-h-[75vh] overflow-y-auto">
              <label className="space-y-1">
                <span className="font-semibold">رقم الصنف</span>
                <input
                  value={newDrug.code}
                  onChange={(e) => setNewDrug({ ...newDrug, code: e.target.value })}
                  placeholder="تلقائي إذا ترك فارغاً"
                  className="w-full h-8 px-2 border border-[#B8CDE0] rounded-sm"
                />
              </label>
              <label className="space-y-1">
                <span className="font-semibold">الاسم التجاري *</span>
                <input
                  required
                  value={newDrug.tradeName}
                  onChange={(e) => setNewDrug({ ...newDrug, tradeName: e.target.value })}
                  className="w-full h-8 px-2 border border-[#B8CDE0] rounded-sm"
                />
              </label>
              <label className="space-y-1">
                <span className="font-semibold">المادة الفعالة *</span>
                <input
                  required
                  value={newDrug.scientificName}
                  onChange={(e) => setNewDrug({ ...newDrug, scientificName: e.target.value })}
                  className="w-full h-8 px-2 border border-[#B8CDE0] rounded-sm"
                />
              </label>
              <label className="space-y-1">
                <span className="font-semibold">التركيز</span>
                <input
                  value={newDrug.strength}
                  onChange={(e) => setNewDrug({ ...newDrug, strength: e.target.value })}
                  placeholder="500 مجم"
                  className="w-full h-8 px-2 border border-[#B8CDE0] rounded-sm"
                />
              </label>
              <label className="space-y-1">
                <span className="font-semibold">الشكل الدوائي</span>
                <select
                  value={newDrug.dosageForm}
                  onChange={(e) => setNewDrug({ ...newDrug, dosageForm: e.target.value })}
                  className="w-full h-8 px-2 border border-[#B8CDE0] rounded-sm bg-white"
                >
                  <option>أقراص</option>
                  <option>كبسولات</option>
                  <option>شراب</option>
                  <option>أمبولات</option>
                  <option>كريم / مرهم</option>
                  <option>قطرة</option>
                  <option>بخاخ</option>
                </select>
              </label>
              <label className="space-y-1">
                <span className="font-semibold">الشركة المصنّعة</span>
                <input
                  value={newDrug.manufacturer}
                  onChange={(e) => setNewDrug({ ...newDrug, manufacturer: e.target.value })}
                  className="w-full h-8 px-2 border border-[#B8CDE0] rounded-sm"
                />
              </label>
              <label className="space-y-1">
                <span className="font-semibold">باركود العلبة</span>
                <input
                  value={newDrug.barcodeBox}
                  onChange={(e) => setNewDrug({ ...newDrug, barcodeBox: e.target.value })}
                  className="w-full h-8 px-2 border border-[#B8CDE0] rounded-sm tabular-nums"
                />
              </label>
              <label className="space-y-1">
                <span className="font-semibold">باركود الشريط</span>
                <input
                  value={newDrug.barcodeStrip}
                  onChange={(e) => setNewDrug({ ...newDrug, barcodeStrip: e.target.value })}
                  className="w-full h-8 px-2 border border-[#B8CDE0] rounded-sm tabular-nums"
                />
              </label>
              <label className="space-y-1">
                <span className="font-semibold">الموقع / الرف</span>
                <input
                  value={newDrug.shelfLocation}
                  onChange={(e) => setNewDrug({ ...newDrug, shelfLocation: e.target.value })}
                  className="w-full h-8 px-2 border border-[#B8CDE0] rounded-sm"
                />
              </label>
              <label className="space-y-1">
                <span className="font-semibold">أشرطة لكل علبة</span>
                <input
                  type="number"
                  min={1}
                  value={newDrug.stripsPerBox}
                  onChange={(e) => setNewDrug({ ...newDrug, stripsPerBox: Number(e.target.value) })}
                  className="w-full h-8 px-2 border border-[#B8CDE0] rounded-sm tabular-nums"
                />
              </label>
              <label className="space-y-1">
                <span className="font-semibold">حبات لكل شريط</span>
                <input
                  type="number"
                  min={1}
                  value={newDrug.unitsPerStrip}
                  onChange={(e) => setNewDrug({ ...newDrug, unitsPerStrip: Number(e.target.value) })}
                  className="w-full h-8 px-2 border border-[#B8CDE0] rounded-sm tabular-nums"
                />
              </label>
              <label className="space-y-1">
                <span className="font-semibold">حد إعادة الطلب (علب)</span>
                <input
                  type="number"
                  min={1}
                  value={newDrug.minStockBoxes}
                  onChange={(e) => setNewDrug({ ...newDrug, minStockBoxes: Number(e.target.value) })}
                  className="w-full h-8 px-2 border border-[#B8CDE0] rounded-sm tabular-nums"
                />
              </label>
              <label className="space-y-1">
                <span className="font-semibold">سعر شراء العلبة</span>
                <input
                  type="number"
                  min={0}
                  value={newDrug.buyPriceBox}
                  onChange={(e) => setNewDrug({ ...newDrug, buyPriceBox: Number(e.target.value) })}
                  className="w-full h-8 px-2 border border-[#B8CDE0] rounded-sm tabular-nums"
                />
              </label>
              <label className="space-y-1">
                <span className="font-semibold">سعر بيع العلبة</span>
                <input
                  type="number"
                  min={0}
                  value={newDrug.sellPriceBox}
                  onChange={(e) => setNewDrug({ ...newDrug, sellPriceBox: Number(e.target.value) })}
                  className="w-full h-8 px-2 border border-[#B8CDE0] rounded-sm tabular-nums"
                />
              </label>
              <label className="space-y-1">
                <span className="font-semibold">مستوى الصرف</span>
                <select
                  value={newDrug.controlLevel}
                  onChange={(e) =>
                    setNewDrug({ ...newDrug, controlLevel: e.target.value as DrugControlLevel })
                  }
                  className="w-full h-8 px-2 border border-[#B8CDE0] rounded-sm bg-white"
                >
                  <option value="otc">لا وصفي</option>
                  <option value="rx">بوصفة طبية</option>
                  <option value="controlled">دواء مراقب</option>
                </select>
              </label>
              <label className="flex items-center gap-2 pt-5 sm:col-span-2">
                <input
                  type="checkbox"
                  checked={newDrug.coldChain}
                  onChange={(e) => setNewDrug({ ...newDrug, coldChain: e.target.checked })}
                />
                <span className="font-semibold">يحتاج حفظاً في سلسلة التبريد (2 - 8°م)</span>
              </label>
            </div>
            <div className="bg-[#EEF4FA] border-t border-[#B8CDE0] px-4 py-2.5 flex justify-end gap-2">
              <button
                type="button"
                onClick={() => setShowAddDrug(false)}
                className="px-4 py-1.5 rounded border border-[#9BB7D0] bg-white text-xs font-semibold"
              >
                إلغاء
              </button>
              <button
                type="submit"
                className="px-4 py-1.5 rounded bg-[#0E7C6B] text-white text-xs font-bold"
              >
                حفظ الصنف الدوائي
              </button>
            </div>
          </form>
        </div>
      )}

      {/* نافذة استلام تشغيلة جديدة */}
      {batchModalDrug && (
        <div
          className="fixed inset-0 z-50 bg-slate-900/50 flex items-center justify-center p-4"
          onClick={() => setBatchModalDrug(null)}
        >
          <form
            onSubmit={handleSubmitBatch}
            onClick={(e) => e.stopPropagation()}
            className="bg-white border border-[#9BB7D0] rounded-md shadow-2xl max-w-md w-full overflow-hidden"
          >
            <div className="bg-[#DCE9F5] border-b border-[#B2C9DE] px-4 py-2.5 flex items-center justify-between">
              <h3 className="text-sm font-bold text-[#0F3152]">
                استلام تشغيلة: {batchModalDrug.tradeName}
              </h3>
              <button
                type="button"
                aria-label="إغلاق"
                onClick={() => setBatchModalDrug(null)}
                className="p-1 text-[#3B5978]"
              >
                <X className="w-4 h-4" />
              </button>
            </div>
            <div className="p-4 space-y-3 text-xs">
              <label className="block space-y-1">
                <span className="font-semibold">رقم التشغيلة *</span>
                <input
                  required
                  value={newBatch.batchNo}
                  onChange={(e) => setNewBatch({ ...newBatch, batchNo: e.target.value })}
                  className="w-full h-8 px-2 border border-[#B8CDE0] rounded-sm tabular-nums"
                />
              </label>
              <div className="grid grid-cols-2 gap-3">
                <label className="block space-y-1">
                  <span className="font-semibold">تاريخ الإنتاج</span>
                  <input
                    type="date"
                    value={newBatch.mfgDate}
                    onChange={(e) => setNewBatch({ ...newBatch, mfgDate: e.target.value })}
                    className="w-full h-8 px-2 border border-[#B8CDE0] rounded-sm tabular-nums"
                  />
                </label>
                <label className="block space-y-1">
                  <span className="font-semibold">تاريخ الانتهاء *</span>
                  <input
                    type="date"
                    required
                    value={newBatch.expiryDate}
                    onChange={(e) => setNewBatch({ ...newBatch, expiryDate: e.target.value })}
                    className="w-full h-8 px-2 border border-[#B8CDE0] rounded-sm tabular-nums"
                  />
                </label>
              </div>
              <div className="grid grid-cols-2 gap-3">
                <label className="block space-y-1">
                  <span className="font-semibold">الكمية (بالعلب)</span>
                  <input
                    type="number"
                    min={1}
                    value={newBatch.boxesQty}
                    onChange={(e) => setNewBatch({ ...newBatch, boxesQty: Number(e.target.value) })}
                    className="w-full h-8 px-2 border border-[#B8CDE0] rounded-sm tabular-nums"
                  />
                </label>
                <label className="block space-y-1">
                  <span className="font-semibold">تكلفة العلبة</span>
                  <input
                    type="number"
                    min={0}
                    value={newBatch.buyPricePerBox}
                    onChange={(e) =>
                      setNewBatch({ ...newBatch, buyPricePerBox: Number(e.target.value) })
                    }
                    className="w-full h-8 px-2 border border-[#B8CDE0] rounded-sm tabular-nums"
                  />
                </label>
              </div>
              <label className="block space-y-1">
                <span className="font-semibold">المورد</span>
                <input
                  value={newBatch.supplierName}
                  onChange={(e) => setNewBatch({ ...newBatch, supplierName: e.target.value })}
                  className="w-full h-8 px-2 border border-[#B8CDE0] rounded-sm"
                />
              </label>
            </div>
            <div className="bg-[#EEF4FA] border-t border-[#B8CDE0] px-4 py-2.5 flex justify-end gap-2">
              <button
                type="button"
                onClick={() => setBatchModalDrug(null)}
                className="px-4 py-1.5 rounded border border-[#9BB7D0] bg-white text-xs font-semibold"
              >
                إلغاء
              </button>
              <button
                type="submit"
                className="px-4 py-1.5 rounded bg-[#0E7C6B] text-white text-xs font-bold"
              >
                إضافة للمخزون
              </button>
            </div>
          </form>
        </div>
      )}

      {/* نافذة إتلاف تشغيلة بمحضر رسمي */}
      {disposeTarget && (
        <div
          className="fixed inset-0 z-50 bg-slate-900/50 flex items-center justify-center p-4"
          onClick={() => setDisposeTarget(null)}
        >
          <div
            onClick={(e) => e.stopPropagation()}
            className="bg-white border border-[#F2C2C2] rounded-md shadow-2xl max-w-md w-full overflow-hidden"
          >
            <div className="bg-[#FEE2E2] border-b border-[#F2C2C2] px-4 py-2.5 flex items-center justify-between">
              <h3 className="text-sm font-bold text-[#991B1B]">
                تأكيد إتلاف تشغيلة {disposeTarget.batchNo}
              </h3>
              <button
                type="button"
                aria-label="إغلاق"
                onClick={() => setDisposeTarget(null)}
                className="p-1 text-[#991B1B]"
              >
                <X className="w-4 h-4" />
              </button>
            </div>
            <div className="p-4 space-y-3 text-xs">
              <p className="text-[#451A1A]">
                سيتم تصفير الرصيد المتبقي من التشغيلة وتسجيل محضر إتلاف رسمي بتاريخ اليوم.
              </p>
              <label className="block space-y-1">
                <span className="font-semibold">سبب الإتلاف</span>
                <input
                  value={disposeReason}
                  onChange={(e) => setDisposeReason(e.target.value)}
                  className="w-full h-8 px-2 border border-[#D5A3A3] rounded-sm"
                />
              </label>
            </div>
            <div className="bg-[#FEF2F2] border-t border-[#F2C2C2] px-4 py-2.5 flex justify-end gap-2">
              <button
                type="button"
                onClick={() => setDisposeTarget(null)}
                className="px-4 py-1.5 rounded border border-[#D5A3A3] bg-white text-xs font-semibold"
              >
                إلغاء
              </button>
              <button
                type="button"
                onClick={() => {
                  onDisposeBatch(disposeTarget.id, disposeReason);
                  setDisposeTarget(null);
                }}
                className="px-4 py-1.5 rounded bg-[#B91C1C] text-white text-xs font-bold"
              >
                اعتماد محضر الإتلاف
              </button>
            </div>
          </div>
        </div>
      )}
    </div>
  );
};
