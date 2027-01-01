import React, { useEffect, useState } from 'react';
import { Plus, Save, Trash2 } from 'lucide-react';
import {
  DrugUnitKind,
  PharmacyDrug,
  PharmacyPurchase,
  PharmacyPurchaseLine,
  baseUnitsPerBox,
  classifyExpiry,
  effectiveUnitCostWithBonus,
  formatMoney,
  nextDocNumber,
  packFactorForUnit,
  roundMoney,
  todayIso,
} from '../../utils/pharmacyRules';

function makePurchaseId(prefix: string): string {
  if (typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function') {
    return `${prefix}-${crypto.randomUUID()}`;
  }
  return `${prefix}-${Date.now()}-${Math.random().toString(36).slice(2, 8)}`;
}

interface PharmacyPurchasesViewProps {
  drugs: PharmacyDrug[];
  purchases: PharmacyPurchase[];
  pharmacistName: string;
  hideCosts?: boolean;
  pendingDraft?: { drugId: string; qty: number } | null;
  onClearPendingDraft: () => void;
  onSavePurchase: (purchase: PharmacyPurchase) => void;
  onShowToast: (message: string, type?: 'success' | 'error' | 'info') => void;
}

export const PharmacyPurchasesView: React.FC<PharmacyPurchasesViewProps> = ({
  drugs,
  purchases,
  pharmacistName,
  hideCosts = false,
  pendingDraft,
  onClearPendingDraft,
  onSavePurchase,
  onShowToast,
}) => {
  const [supplierName, setSupplierName] = useState('الشركة الدوائية اليمنية');
  const [supplierInvoiceNo, setSupplierInvoiceNo] = useState('');
  const [date, setDate] = useState(todayIso());
  const [paymentMethod, setPaymentMethod] = useState<'cash' | 'credit'>('credit');
  const [notes, setNotes] = useState('');
  const [lines, setLines] = useState<PharmacyPurchaseLine[]>([]);
  const [selectedDrugId, setSelectedDrugId] = useState(drugs[0]?.id ?? '');

  useEffect(() => {
    if (!pendingDraft) return;
    const drug = drugs.find((d) => d.id === pendingDraft.drugId);
    if (!drug) return;
    setLines((prev) => {
      if (prev.length === 0 && drug.preferredSupplier) {
        setSupplierName(drug.preferredSupplier);
      }
      return [
        ...prev,
        {
          lineId: makePurchaseId('PL'),
          drugId: drug.id,
          batchNo: '',
          mfgDate: todayIso(),
          expiryDate: '',
          unit: 'box',
          qty: pendingDraft.qty,
          bonusQty: 0,
          unitBuyPrice: drug.buyPriceBox,
          sellPriceBox: drug.sellPriceBox,
        },
      ];
    });
    onClearPendingDraft();
  }, [pendingDraft, drugs, onClearPendingDraft]);

  const addLine = () => {
    const drug = drugs.find((d) => d.id === selectedDrugId);
    if (!drug) return;
    setLines((prev) => [
      ...prev,
      {
        lineId: makePurchaseId('PL'),
        drugId: drug.id,
        batchNo: '',
        mfgDate: todayIso(),
        expiryDate: '',
        unit: 'box',
        qty: 10,
        bonusQty: 0,
        unitBuyPrice: drug.buyPriceBox,
        sellPriceBox: drug.sellPriceBox,
      },
    ]);
  };

  const updateLine = (lineId: string, patch: Partial<PharmacyPurchaseLine>) => {
    setLines((prev) =>
      prev.map((l) => {
        if (l.lineId !== lineId) return l;
        const next = { ...l, ...patch };
        if (patch.unit && patch.unit !== l.unit) {
          const drug = drugs.find((d) => d.id === l.drugId);
          if (drug) {
            const perBox = baseUnitsPerBox(drug);
            const factor = packFactorForUnit(drug, patch.unit);
            next.unitBuyPrice = roundMoney((drug.buyPriceBox * factor) / perBox);
          }
        }
        return next;
      })
    );
  };

  const netTotal = lines.reduce((s, l) => s + l.qty * l.unitBuyPrice, 0);

  const handleSave = () => {
    if (lines.length === 0) {
      onShowToast('أضف صنفاً واحداً على الأقل في فاتورة الشراء.', 'error');
      return;
    }
    for (let i = 0; i < lines.length; i++) {
      const l = lines[i];
      const drug = drugs.find((d) => d.id === l.drugId);
      if (!l.batchNo.trim() || !l.expiryDate.trim()) {
        onShowToast(
          `السطر ${i + 1} (${drug?.tradeName}): رقم التشغيلة وتاريخ الانتهاء إلزاميان.`,
          'error'
        );
        return;
      }
      if (classifyExpiry(l.expiryDate) === 'expired') {
        onShowToast(
          `السطر ${i + 1} (${drug?.tradeName}): يُمنع استلام دواء منتهي الصلاحية.`,
          'error'
        );
        return;
      }
      if (l.qty <= 0 && l.bonusQty <= 0) {
        onShowToast(`السطر ${i + 1}: أدخل الكمية المشتراة.`, 'error');
        return;
      }
    }

    const purchase: PharmacyPurchase = {
      id: makePurchaseId('PH-PUR'),
      docNo: nextDocNumber(
        'PUR',
        purchases.map((p) => p.docNo)
      ),
      supplierInvoiceNo: supplierInvoiceNo.trim() || `SUP-${Date.now().toString().slice(-4)}`,
      supplierName: supplierName.trim() || 'مورد رئيسي',
      warehouseName: 'مخزن الصيدلية الرئيسي',
      date,
      paymentMethod,
      notes: notes.trim(),
      lines,
      netTotal,
      enteredBy: pharmacistName || 'الصيدلي المناوب',
      enteredAt: `${todayIso()} ${new Date().toTimeString().slice(0, 8)}`,
    };
    onSavePurchase(purchase);
    setLines([]);
    setSupplierInvoiceNo('');
    setNotes('');
    onShowToast(`تم ترحيل فاتورة الشراء ${purchase.docNo} وإضافة التشغيلات للمخزون.`, 'success');
  };

  return (
    <div className="space-y-2.5 text-[#0F1E2E]" data-testid="pharmacy-purchases-view">
      {/* ترويسة فاتورة الشراء */}
      <div className="bg-[#EEF4FA] border border-[#B8CDE0] rounded p-2 space-y-2 text-[11px]">
        <div className="flex flex-wrap items-center justify-between gap-2 border-b border-[#B8CDE0] pb-1.5">
          <h3 className="text-xs font-bold text-[#0F3152]">فاتورة شراء واستلام تشغيلات جديدة</h3>
          <div className="flex items-center gap-2">
            {hideCosts && (
              <span className="text-[10.5px] font-bold text-[#92400E]">
                (وضع الصيدلي مفعّل: أسعار الشراء مخفية)
              </span>
            )}
            <button
              type="button"
              onClick={handleSave}
              disabled={hideCosts}
              className="inline-flex items-center gap-1 px-3 py-1 rounded bg-[#0E7C6B] hover:bg-[#0B6658] disabled:opacity-50 text-white font-bold"
            >
              <Save className="w-3 h-3" />
              <span>ترحيل الشراء للمخزون</span>
            </button>
          </div>
        </div>

        <div className="grid grid-cols-1 md:grid-cols-4 gap-2">
          <label className="space-y-0.5">
            <span className="font-semibold text-[#2A4763] block">المورد / الوكالة</span>
            <input
              value={supplierName}
              onChange={(e) => setSupplierName(e.target.value)}
              className="w-full h-6 px-2 bg-white border border-[#B8CDE0] rounded-sm"
            />
          </label>
          <label className="space-y-0.5">
            <span className="font-semibold text-[#2A4763] block">رقم فاتورة المورد</span>
            <input
              value={supplierInvoiceNo}
              onChange={(e) => setSupplierInvoiceNo(e.target.value)}
              className="w-full h-6 px-2 bg-white border border-[#B8CDE0] rounded-sm tabular-nums"
            />
          </label>
          <label className="space-y-0.5">
            <span className="font-semibold text-[#2A4763] block">تاريخ الاستلام</span>
            <input
              type="date"
              value={date}
              onChange={(e) => setDate(e.target.value)}
              className="w-full h-6 px-2 bg-white border border-[#B8CDE0] rounded-sm tabular-nums"
            />
          </label>
          <label className="space-y-0.5">
            <span className="font-semibold text-[#2A4763] block">طريقة الدفع</span>
            <select
              value={paymentMethod}
              onChange={(e) => setPaymentMethod(e.target.value as 'cash' | 'credit')}
              className="w-full h-6 px-2 bg-white border border-[#B8CDE0] rounded-sm"
            >
              <option value="credit">آجل على حساب المورد</option>
              <option value="cash">نقد من الصندوق</option>
            </select>
          </label>
        </div>

        <div className="flex flex-wrap items-center gap-1.5">
          <select
            aria-label="اختيار الدواء للاستلام"
            value={selectedDrugId}
            onChange={(e) => setSelectedDrugId(e.target.value)}
            className="h-7 px-2 bg-white border border-[#9BB7D0] rounded-sm flex-1 min-w-[220px]"
          >
            {drugs.map((d) => (
              <option key={d.id} value={d.id}>
                {d.code} — {d.tradeName} ({d.scientificName})
              </option>
            ))}
          </select>
          <button
            type="button"
            onClick={addLine}
            className="inline-flex items-center gap-1 h-7 px-2.5 rounded bg-[#0F4C81] hover:bg-[#0A3B66] text-white font-bold whitespace-nowrap"
          >
            <Plus className="w-3 h-3" />
            <span>إضافة سطر تشغيلة</span>
          </button>
        </div>
      </div>

      {/* جدول بنود الشراء والبونص */}
      <div className="bg-white border border-[#9BB7D0] rounded overflow-hidden">
        <div className="overflow-x-auto">
          <table className="w-full text-[11px] border-collapse min-w-[940px]">
            <thead className="bg-[#DCE9F5] text-[#0F3152]">
              <tr>
                <th className="border-b border-l border-[#B2C9DE] px-1.5 py-1 text-right font-bold">الدواء</th>
                <th className="border-b border-l border-[#B2C9DE] px-1.5 py-1 text-center font-bold w-24">رقم التشغيلة *</th>
                <th className="border-b border-l border-[#B2C9DE] px-1.5 py-1 text-center font-bold w-28">تاريخ الإنتاج</th>
                <th className="border-b border-l border-[#B2C9DE] px-1.5 py-1 text-center font-bold w-28">تاريخ الانتهاء *</th>
                <th className="border-b border-l border-[#B2C9DE] px-1.5 py-1 text-center font-bold w-16">الوحدة</th>
                <th className="border-b border-l border-[#B2C9DE] px-1.5 py-1 text-center font-bold w-16">الكمية</th>
                <th className="border-b border-l border-[#B2C9DE] px-1.5 py-1 text-center font-bold w-16">بونص</th>
                <th className="border-b border-l border-[#B2C9DE] px-1.5 py-1 text-left font-bold w-20">سعر الشراء</th>
                <th className="border-b border-l border-[#B2C9DE] px-1.5 py-1 text-left font-bold w-24">التكلفة الفعلية</th>
                <th className="border-b border-l border-[#B2C9DE] px-1.5 py-1 text-left font-bold w-20">الإجمالي</th>
                <th className="border-b border-[#B2C9DE] px-1.5 py-1 text-center font-bold w-10">حذف</th>
              </tr>
            </thead>
            <tbody>
              {lines.length === 0 ? (
                <tr>
                  <td colSpan={11} className="py-7 text-center text-[#54708A]">
                    اختر دواءً واضغط «إضافة سطر تشغيلة» لبدء استلام فاتورة المشتريات.
                  </td>
                </tr>
              ) : (
                lines.map((l) => {
                  const drug = drugs.find((d) => d.id === l.drugId);
                  const effCost = effectiveUnitCostWithBonus(l.qty, l.bonusQty, l.unitBuyPrice);
                  return (
                    <tr key={l.lineId} className="border-b border-[#D5E1EC]">
                      <td className="border-l border-[#D5E1EC] px-1.5 py-0.5 font-bold whitespace-nowrap">
                        {drug?.tradeName}
                      </td>
                      <td className="border-l border-[#D5E1EC] px-1 py-0.5">
                        <input
                          value={l.batchNo}
                          onChange={(e) => updateLine(l.lineId, { batchNo: e.target.value })}
                          placeholder="BATCH-01"
                          className="w-full h-6 px-1.5 border border-[#9BB7D0] rounded-sm tabular-nums"
                        />
                      </td>
                      <td className="border-l border-[#D5E1EC] px-1 py-0.5">
                        <input
                          type="date"
                          value={l.mfgDate}
                          onChange={(e) => updateLine(l.lineId, { mfgDate: e.target.value })}
                          className="w-full h-6 px-1 border border-[#C3D4E4] rounded-sm tabular-nums"
                        />
                      </td>
                      <td className="border-l border-[#D5E1EC] px-1 py-0.5">
                        <input
                          type="date"
                          value={l.expiryDate}
                          onChange={(e) => updateLine(l.lineId, { expiryDate: e.target.value })}
                          className="w-full h-6 px-1 border border-[#9BB7D0] rounded-sm tabular-nums"
                        />
                      </td>
                      <td className="border-l border-[#D5E1EC] px-1 py-0.5">
                        <select
                          aria-label="وحدة الشراء"
                          value={l.unit}
                          onChange={(e) =>
                            updateLine(l.lineId, { unit: e.target.value as DrugUnitKind })
                          }
                          className="w-full h-6 px-0.5 border border-[#9BB7D0] rounded-sm bg-white text-[10.5px] font-semibold"
                        >
                          <option value="box">علبة</option>
                          {(drug?.stripsPerBox ?? 1) > 1 && <option value="strip">شريط</option>}
                          {(drug?.unitsPerStrip ?? 1) > 1 && <option value="unit">حبة</option>}
                        </select>
                      </td>
                      <td className="border-l border-[#D5E1EC] px-1 py-0.5">
                        <input
                          type="number"
                          min={0}
                          value={l.qty}
                          onChange={(e) => updateLine(l.lineId, { qty: Math.max(0, Number(e.target.value) || 0) })}
                          className="w-full h-6 px-1 border border-[#9BB7D0] rounded-sm text-center tabular-nums font-bold"
                        />
                      </td>
                      <td className="border-l border-[#D5E1EC] px-1 py-0.5">
                        <input
                          type="number"
                          min={0}
                          value={l.bonusQty}
                          onChange={(e) =>
                            updateLine(l.lineId, { bonusQty: Math.max(0, Number(e.target.value) || 0) })
                          }
                          className="w-full h-6 px-1 border border-[#C3D4E4] rounded-sm text-center tabular-nums text-[#0E7C6B] font-bold"
                        />
                      </td>
                      <td className="border-l border-[#D5E1EC] px-1 py-0.5">
                        {hideCosts ? (
                          <span className="block text-center text-[#54708A]">•••</span>
                        ) : (
                          <input
                            type="number"
                            min={0}
                            value={l.unitBuyPrice}
                            onChange={(e) =>
                              updateLine(l.lineId, { unitBuyPrice: Math.max(0, Number(e.target.value) || 0) })
                            }
                            className="w-full h-6 px-1 border border-[#C3D4E4] rounded-sm text-left tabular-nums"
                          />
                        )}
                      </td>
                      <td className="border-l border-[#D5E1EC] px-1.5 py-0.5 text-left tabular-nums font-bold text-[#0E7C6B]">
                        {hideCosts ? '•••' : formatMoney(effCost)}
                      </td>
                      <td className="border-l border-[#D5E1EC] px-1.5 py-0.5 text-left tabular-nums font-bold">
                        {hideCosts ? '•••' : formatMoney(l.qty * l.unitBuyPrice)}
                      </td>
                      <td className="px-1 py-0.5 text-center">
                        <button
                          type="button"
                          aria-label="حذف السطر"
                          onClick={() => setLines((prev) => prev.filter((x) => x.lineId !== l.lineId))}
                          className="p-0.5 text-[#B91C1C] hover:bg-[#FEE2E2] rounded"
                        >
                          <Trash2 className="w-3 h-3" />
                        </button>
                      </td>
                    </tr>
                  );
                })
              )}
            </tbody>
          </table>
        </div>
        <div className="bg-[#EEF4FA] border-t border-[#B8CDE0] px-2.5 py-1.5 flex flex-wrap items-center justify-between gap-2 text-[11px]">
          <input
            value={notes}
            onChange={(e) => setNotes(e.target.value)}
            placeholder="ملاحظات فاتورة الشراء / اتفاق البونص..."
            className="h-6 px-2 bg-white border border-[#B8CDE0] rounded-sm flex-1 min-w-[200px]"
          />
          <div className="tabular-nums font-bold text-xs text-[#0F3152]">
            إجمالي الفاتورة: {hideCosts ? '•••' : `${formatMoney(netTotal)} YER`}
          </div>
        </div>
      </div>

      {/* سجل المشتريات المرحلة */}
      <div className="bg-white border border-[#B8CDE0] rounded overflow-hidden">
        <div className="bg-[#DCE9F5] border-b border-[#B2C9DE] px-2.5 py-1 text-[11px] font-bold text-[#0F3152]">
          سجل فواتير المشتريات المرحلة ({purchases.length})
        </div>
        <div className="overflow-x-auto">
          <table className="w-full text-[11px] border-collapse">
            <thead className="bg-[#EEF4FA]">
              <tr>
                <th className="border-b border-l border-[#D5E1EC] px-2 py-1 text-right">رقم المستند</th>
                <th className="border-b border-l border-[#D5E1EC] px-2 py-1 text-right">المورد</th>
                <th className="border-b border-l border-[#D5E1EC] px-2 py-1 text-center">فاتورة المورد</th>
                <th className="border-b border-l border-[#D5E1EC] px-2 py-1 text-center">التاريخ</th>
                <th className="border-b border-l border-[#D5E1EC] px-2 py-1 text-center">البنود</th>
                <th className="border-b border-[#D5E1EC] px-2 py-1 text-left">الصافي</th>
              </tr>
            </thead>
            <tbody>
              {purchases.map((p) => (
                <tr key={p.id} className="border-b border-[#E5ECF4]">
                  <td className="border-l border-[#E5ECF4] px-2 py-1 tabular-nums font-bold text-[#0F4C81]">
                    {p.docNo}
                  </td>
                  <td className="border-l border-[#E5ECF4] px-2 py-1">{p.supplierName}</td>
                  <td className="border-l border-[#E5ECF4] px-2 py-1 text-center tabular-nums">
                    {p.supplierInvoiceNo}
                  </td>
                  <td className="border-l border-[#E5ECF4] px-2 py-1 text-center tabular-nums">{p.date}</td>
                  <td className="border-l border-[#E5ECF4] px-2 py-1 text-center tabular-nums">{p.lines.length}</td>
                  <td className="px-2 py-1 text-left tabular-nums font-bold">
                    {hideCosts ? '•••' : formatMoney(p.netTotal)}
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      </div>
    </div>
  );
};
