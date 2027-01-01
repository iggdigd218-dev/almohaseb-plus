import React, { useMemo } from 'react';
import { Trash2, ShoppingBag, Download } from 'lucide-react';
import { downloadCsvFile } from '../../utils/pharmacyExport';
import {
  DisposalRecord,
  PharmacyBatch,
  PharmacyDrug,
  baseUnitsPerBox,
  classifyExpiry,
  daysUntilExpiry,
  formatBrokenStock,
  formatMoney,
  sellableBaseUnits,
  sortBatchesFEFO,
} from '../../utils/pharmacyRules';

interface PharmacyAlertsViewProps {
  drugs: PharmacyDrug[];
  batches: PharmacyBatch[];
  disposals: DisposalRecord[];
  hideCosts?: boolean;
  onDisposeBatch: (batchId: string, reason: string) => void;
  onCreateReorderPurchase: (drugId: string, suggestedBoxes: number) => void;
}

export const PharmacyAlertsView: React.FC<PharmacyAlertsViewProps> = ({
  drugs,
  batches,
  disposals,
  hideCosts = false,
  onDisposeBatch,
  onCreateReorderPurchase,
}) => {
  const { expiredRows, soonRows, lowRows, expiredValue, soonValue } = useMemo(() => {
    const expired: Array<{ batch: PharmacyBatch; drug: PharmacyDrug; value: number; days: number }> = [];
    const soon: Array<{ batch: PharmacyBatch; drug: PharmacyDrug; value: number; days: number }> = [];

    for (const b of sortBatchesFEFO(batches)) {
      if (b.baseUnitsQty <= 0) continue;
      const drug = drugs.find((d) => d.id === b.drugId);
      if (!drug) continue;
      const st = classifyExpiry(b.expiryDate);
      const boxesEq = b.baseUnitsQty / baseUnitsPerBox(drug);
      const value = boxesEq * b.buyPricePerBox;
      const days = daysUntilExpiry(b.expiryDate);
      if (st === 'expired') expired.push({ batch: b, drug, value, days });
      else if (st === 'critical_30' || st === 'soon_90') soon.push({ batch: b, drug, value, days });
    }

    const low = drugs
      .map((drug) => {
        const sellable = sellableBaseUnits(batches, drug.id);
        const perBox = baseUnitsPerBox(drug);
        const currentBoxes = Math.floor(sellable / perBox);
        const deficit = drug.minStockBoxes - currentBoxes;
        return { drug, sellable, currentBoxes, suggestedBoxes: Math.max(deficit, Math.ceil(drug.minStockBoxes * 0.5)) };
      })
      .filter((r) => r.currentBoxes < r.drug.minStockBoxes);

    return {
      expiredRows: expired,
      soonRows: soon,
      lowRows: low,
      expiredValue: expired.reduce((s, r) => s + r.value, 0),
      soonValue: soon.reduce((s, r) => s + r.value, 0),
    };
  }, [drugs, batches]);

  return (
    <div className="space-y-2.5 text-[#0F1E2E]" data-testid="pharmacy-alerts-view">
      {/* شريط ملخص المخاطر */}
      <div className="grid grid-cols-1 sm:grid-cols-3 gap-2 text-[11px]">
        <div className="bg-white border border-[#EAB6B6] rounded px-2.5 py-2 flex items-center justify-between">
          <div>
            <div className="text-[#991B1B] font-bold">تشغيلات منتهية (محجورة)</div>
            <div className="text-[#6B2D2D] tabular-nums font-semibold">
              {hideCosts ? 'التكلفة محجوبة' : `${formatMoney(expiredValue)} YER`}
            </div>
          </div>
          <span className="text-xl font-bold text-[#991B1B] tabular-nums">{expiredRows.length}</span>
        </div>
        <div className="bg-white border border-[#EBD29F] rounded px-2.5 py-2 flex items-center justify-between">
          <div>
            <div className="text-[#92400E] font-bold">قريب الانتهاء (90 يوماً)</div>
            <div className="text-[#78350F] tabular-nums font-semibold">
              {hideCosts ? 'التكلفة محجوبة' : `${formatMoney(soonValue)} YER`}
            </div>
          </div>
          <span className="text-xl font-bold text-[#B45309] tabular-nums">{soonRows.length}</span>
        </div>
        <div className="bg-white border border-[#B2C9DE] rounded px-2.5 py-2 flex items-center justify-between">
          <div>
            <div className="text-[#0F4C81] font-bold">تحت حد إعادة الطلب</div>
            <div className="text-[#3B5978] font-semibold">جاهزة لتحويلها لطلب شراء</div>
          </div>
          <span className="text-xl font-bold text-[#0F4C81] tabular-nums">{lowRows.length}</span>
        </div>
      </div>

      {/* 1. منتهي الصلاحية */}
      <section className="bg-white border border-[#EAB6B6] rounded overflow-hidden">
        <div className="bg-[#FEE2E2] border-b border-[#EAB6B6] px-2.5 py-1 text-[11px] font-bold text-[#991B1B] flex items-center justify-between gap-2">
          <span>1. الأدوية المنتهية الصلاحية (ممنوعة تلقائياً من نقطة البيع)</span>
          <button
            type="button"
            onClick={() =>
              downloadCsvFile(
                'pharmacy-expiry-report.csv',
                ['الحالة', 'الدواء', 'التشغيلة', 'تاريخ الانتهاء', 'الأيام', 'الكمية', 'القيمة بالتكلفة'],
                [
                  ...expiredRows.map((r) => [
                    'منتهي',
                    r.drug.tradeName,
                    r.batch.batchNo,
                    r.batch.expiryDate,
                    r.days,
                    formatBrokenStock(r.drug, r.batch.baseUnitsQty),
                    hideCosts ? '' : r.value.toFixed(2),
                  ]),
                  ...soonRows.map((r) => [
                    'قريب الانتهاء',
                    r.drug.tradeName,
                    r.batch.batchNo,
                    r.batch.expiryDate,
                    r.days,
                    formatBrokenStock(r.drug, r.batch.baseUnitsQty),
                    hideCosts ? '' : r.value.toFixed(2),
                  ]),
                ]
              )
            }
            className="inline-flex items-center gap-1 px-2 py-0.5 rounded bg-white border border-[#EAB6B6] text-[#991B1B] hover:bg-[#FEF2F2] text-[10.5px] font-bold whitespace-nowrap"
          >
            <Download className="w-3 h-3" />
            <span>تصدير تقرير الصلاحية</span>
          </button>
        </div>
        <div className="overflow-x-auto">
          <table className="w-full text-[11px] border-collapse min-w-[680px]">
            <thead className="bg-[#FEF2F2] text-[#7F1D1D]">
              <tr>
                <th className="border-b border-l border-[#F2C2C2] px-2 py-1 text-right font-bold">الدواء</th>
                <th className="border-b border-l border-[#F2C2C2] px-2 py-1 text-center font-bold">التشغيلة</th>
                <th className="border-b border-l border-[#F2C2C2] px-2 py-1 text-center font-bold">تاريخ الانتهاء</th>
                <th className="border-b border-l border-[#F2C2C2] px-2 py-1 text-right font-bold">الكمية المحجورة</th>
                <th className="border-b border-l border-[#F2C2C2] px-2 py-1 text-left font-bold">القيمة بالتكلفة</th>
                <th className="border-b border-[#F2C2C2] px-2 py-1 text-center font-bold">إجراء</th>
              </tr>
            </thead>
            <tbody>
              {expiredRows.length === 0 ? (
                <tr>
                  <td colSpan={6} className="py-4 text-center text-[#54708A]">
                    لا توجد تشغيلات منتهية الصلاحية حالياً.
                  </td>
                </tr>
              ) : (
                expiredRows.map((r) => (
                  <tr key={r.batch.id} className="border-b border-[#F5D6D6]">
                    <td className="border-l border-[#F5D6D6] px-2 py-1 font-bold">{r.drug.tradeName}</td>
                    <td className="border-l border-[#F5D6D6] px-2 py-1 text-center tabular-nums">{r.batch.batchNo}</td>
                    <td className="border-l border-[#F5D6D6] px-2 py-1 text-center tabular-nums text-[#B91C1C] font-bold">
                      {r.batch.expiryDate} (منذ {Math.abs(r.days)} يوم)
                    </td>
                    <td className="border-l border-[#F5D6D6] px-2 py-1 tabular-nums">
                      {formatBrokenStock(r.drug, r.batch.baseUnitsQty)}
                    </td>
                    <td className="border-l border-[#F5D6D6] px-2 py-1 text-left tabular-nums font-bold">
                      {hideCosts ? '•••' : formatMoney(r.value)}
                    </td>
                    <td className="px-2 py-0.5 text-center">
                      <button
                        type="button"
                        onClick={() =>
                          onDisposeBatch(r.batch.id, 'إتلاف تشغيلة منتهية الصلاحية من مركز التنبيهات')
                        }
                        className="inline-flex items-center gap-1 px-2 py-0.5 rounded bg-[#B91C1C] hover:bg-[#991B1B] text-white text-[10.5px] font-bold"
                      >
                        <Trash2 className="w-3 h-3" />
                        <span>إتلاف بمحضر</span>
                      </button>
                    </td>
                  </tr>
                ))
              )}
            </tbody>
          </table>
        </div>
      </section>

      {/* 2. قريب الانتهاء */}
      <section className="bg-white border border-[#EBD29F] rounded overflow-hidden">
        <div className="bg-[#FEF3C7] border-b border-[#EBD29F] px-2.5 py-1 text-[11px] font-bold text-[#92400E]">
          2. قريب الانتهاء خلال 90 يوماً (أولوية الصرف التلقائي)
        </div>
        <div className="overflow-x-auto">
          <table className="w-full text-[11px] border-collapse min-w-[680px]">
            <thead className="bg-[#FFFBEB] text-[#78350F]">
              <tr>
                <th className="border-b border-l border-[#F0DCA8] px-2 py-1 text-right font-bold">الدواء</th>
                <th className="border-b border-l border-[#F0DCA8] px-2 py-1 text-center font-bold">التشغيلة</th>
                <th className="border-b border-l border-[#F0DCA8] px-2 py-1 text-center font-bold">تاريخ الانتهاء</th>
                <th className="border-b border-l border-[#F0DCA8] px-2 py-1 text-center font-bold">المتبقي</th>
                <th className="border-b border-l border-[#F0DCA8] px-2 py-1 text-right font-bold">المخزون</th>
                <th className="border-b border-[#F0DCA8] px-2 py-1 text-left font-bold">القيمة المعرّضة</th>
              </tr>
            </thead>
            <tbody>
              {soonRows.length === 0 ? (
                <tr>
                  <td colSpan={6} className="py-4 text-center text-[#54708A]">
                    لا توجد تشغيلات قريبة الانتهاء خلال 90 يوماً.
                  </td>
                </tr>
              ) : (
                soonRows.map((r) => (
                  <tr key={r.batch.id} className="border-b border-[#F5E7C3]">
                    <td className="border-l border-[#F5E7C3] px-2 py-1 font-bold">{r.drug.tradeName}</td>
                    <td className="border-l border-[#F5E7C3] px-2 py-1 text-center tabular-nums">{r.batch.batchNo}</td>
                    <td className="border-l border-[#F5E7C3] px-2 py-1 text-center tabular-nums font-semibold">
                      {r.batch.expiryDate}
                    </td>
                    <td className="border-l border-[#F5E7C3] px-2 py-1 text-center tabular-nums font-bold text-[#B45309]">
                      {r.days} يوم
                    </td>
                    <td className="border-l border-[#F5E7C3] px-2 py-1 tabular-nums">
                      {formatBrokenStock(r.drug, r.batch.baseUnitsQty)}
                    </td>
                    <td className="px-2 py-1 text-left tabular-nums font-bold">
                      {hideCosts ? '•••' : formatMoney(r.value)}
                    </td>
                  </tr>
                ))
              )}
            </tbody>
          </table>
        </div>
      </section>

      {/* 3. النواقص وإعادة الطلب */}
      <section className="bg-white border border-[#9BB7D0] rounded overflow-hidden">
        <div className="bg-[#DCE9F5] border-b border-[#B2C9DE] px-2.5 py-1 text-[11px] font-bold text-[#0F3152] flex items-center justify-between gap-2">
          <span>3. النواقص والطلب التلقائي (تحت الحد الأدنى)</span>
          <button
            type="button"
            onClick={() =>
              downloadCsvFile(
                'pharmacy-reorder-list.csv',
                ['الدواء', 'المورد المفضّل', 'المتاح الصالح', 'الحد الأدنى (علب)', 'المقترح للطلب (علب)'],
                lowRows.map((r) => [
                  r.drug.tradeName,
                  r.drug.preferredSupplier,
                  formatBrokenStock(r.drug, r.sellable),
                  r.drug.minStockBoxes,
                  r.suggestedBoxes,
                ])
              )
            }
            className="inline-flex items-center gap-1 px-2 py-0.5 rounded bg-white border border-[#9BB7D0] text-[#0F4C81] hover:bg-[#F0F6FC] text-[10.5px] font-bold whitespace-nowrap"
          >
            <Download className="w-3 h-3" />
            <span>تصدير قائمة الطلب</span>
          </button>
        </div>
        <div className="overflow-x-auto">
          <table className="w-full text-[11px] border-collapse min-w-[680px]">
            <thead className="bg-[#EEF4FA] text-[#0F3152]">
              <tr>
                <th className="border-b border-l border-[#B8CDE0] px-2 py-1 text-right font-bold">الدواء</th>
                <th className="border-b border-l border-[#B8CDE0] px-2 py-1 text-right font-bold">المورد المفضّل</th>
                <th className="border-b border-l border-[#B8CDE0] px-2 py-1 text-center font-bold">المتاح الصالح</th>
                <th className="border-b border-l border-[#B8CDE0] px-2 py-1 text-center font-bold">الحد الأدنى</th>
                <th className="border-b border-l border-[#B8CDE0] px-2 py-1 text-center font-bold">المقترح للطلب</th>
                <th className="border-b border-[#B8CDE0] px-2 py-1 text-center font-bold">إجراء</th>
              </tr>
            </thead>
            <tbody>
              {lowRows.length === 0 ? (
                <tr>
                  <td colSpan={6} className="py-4 text-center text-[#54708A]">
                    جميع الأصناف فوق حد إعادة الطلب الآمن.
                  </td>
                </tr>
              ) : (
                lowRows.map((r) => (
                  <tr key={r.drug.id} className="border-b border-[#D5E1EC]">
                    <td className="border-l border-[#D5E1EC] px-2 py-1 font-bold">{r.drug.tradeName}</td>
                    <td className="border-l border-[#D5E1EC] px-2 py-1">{r.drug.preferredSupplier}</td>
                    <td className="border-l border-[#D5E1EC] px-2 py-1 text-center tabular-nums">
                      {formatBrokenStock(r.drug, r.sellable)}
                    </td>
                    <td className="border-l border-[#D5E1EC] px-2 py-1 text-center tabular-nums">
                      {r.drug.minStockBoxes} علبة
                    </td>
                    <td className="border-l border-[#D5E1EC] px-2 py-1 text-center tabular-nums font-bold text-[#0F4C81]">
                      {r.suggestedBoxes} علبة
                    </td>
                    <td className="px-2 py-0.5 text-center">
                      <button
                        type="button"
                        onClick={() => onCreateReorderPurchase(r.drug.id, r.suggestedBoxes)}
                        className="inline-flex items-center gap-1 px-2 py-0.5 rounded bg-[#0F4C81] hover:bg-[#0A3B66] text-white text-[10.5px] font-bold"
                      >
                        <ShoppingBag className="w-3 h-3" />
                        <span>مسودة طلب شراء</span>
                      </button>
                    </td>
                  </tr>
                ))
              )}
            </tbody>
          </table>
        </div>
      </section>

      {/* سجل محاضر الإتلاف */}
      {disposals.length > 0 && (
        <section className="bg-white border border-[#B8CDE0] rounded overflow-hidden">
          <div className="bg-[#EEF4FA] border-b border-[#B8CDE0] px-2.5 py-1 text-[11px] font-bold text-[#0F3152]">
            سجل محاضر الإتلاف المعتمدة ({disposals.length})
          </div>
          <div className="overflow-x-auto">
            <table className="w-full text-[11px] border-collapse">
              <thead className="bg-[#F6F9FC]">
                <tr>
                  <th className="border-b border-l border-[#D5E1EC] px-2 py-1 text-right">رقم المحضر</th>
                  <th className="border-b border-l border-[#D5E1EC] px-2 py-1 text-center">التاريخ</th>
                  <th className="border-b border-l border-[#D5E1EC] px-2 py-1 text-right">الدواء</th>
                  <th className="border-b border-l border-[#D5E1EC] px-2 py-1 text-center">التشغيلة</th>
                  <th className="border-b border-l border-[#D5E1EC] px-2 py-1 text-left">القيمة</th>
                  <th className="border-b border-[#D5E1EC] px-2 py-1 text-right">السبب</th>
                </tr>
              </thead>
              <tbody>
                {disposals.map((d) => (
                  <tr key={d.id} className="border-b border-[#E5ECF4]">
                    <td className="border-l border-[#E5ECF4] px-2 py-1 tabular-nums font-bold">{d.docNo}</td>
                    <td className="border-l border-[#E5ECF4] px-2 py-1 text-center tabular-nums">{d.date}</td>
                    <td className="border-l border-[#E5ECF4] px-2 py-1">{d.drugName}</td>
                    <td className="border-l border-[#E5ECF4] px-2 py-1 text-center tabular-nums">{d.batchNo}</td>
                    <td className="border-l border-[#E5ECF4] px-2 py-1 text-left tabular-nums">
                      {hideCosts ? '•••' : formatMoney(d.costValue)}
                    </td>
                    <td className="px-2 py-1">{d.reason}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        </section>
      )}
    </div>
  );
};
