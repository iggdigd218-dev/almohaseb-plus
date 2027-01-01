import React, { useMemo, useState } from 'react';
import { Download, Search } from 'lucide-react';
import { downloadCsvFile } from '../../utils/pharmacyExport';
import {
  PharmacyBatch,
  PharmacyDrug,
  PharmacyInvoice,
  PrescriptionLogEntry,
  calculateInvoiceTotals,
  controlLabelAr,
  formatBrokenStock,
  formatMoney,
  pickFefoBatchForSale,
  sellableBaseUnits,
} from '../../utils/pharmacyRules';

interface PharmacyClinicalViewProps {
  drugs: PharmacyDrug[];
  batches: PharmacyBatch[];
  invoices: PharmacyInvoice[];
  prescriptionLog: PrescriptionLogEntry[];
}

type ClinicalTab = 'substitutes' | 'rx_log' | 'insurance';

export const PharmacyClinicalView: React.FC<PharmacyClinicalViewProps> = ({
  drugs,
  batches,
  invoices,
  prescriptionLog,
}) => {
  const [tab, setTab] = useState<ClinicalTab>('substitutes');
  const [sciQuery, setSciQuery] = useState('');

  const groupedByScientific = useMemo(() => {
    const q = sciQuery.trim().toLowerCase();
    const map = new Map<string, PharmacyDrug[]>();
    for (const d of drugs) {
      if (
        q &&
        !d.scientificName.toLowerCase().includes(q) &&
        !d.tradeName.toLowerCase().includes(q)
      ) {
        continue;
      }
      const key = d.scientificName.trim();
      const arr = map.get(key) ?? [];
      arr.push(d);
      map.set(key, arr);
    }
    return [...map.entries()].sort((a, b) => b[1].length - a[1].length);
  }, [drugs, sciQuery]);

  const insuranceInvoices = useMemo(
    () => invoices.filter((i) => i.status === 'posted' && i.invoiceType === 'insurance'),
    [invoices]
  );

  return (
    <div className="space-y-2 text-[#0F1E2E]" data-testid="pharmacy-clinical-view">
      <div className="bg-[#DCE9F5] border border-[#B2C9DE] rounded p-1.5 flex flex-wrap items-center gap-1">
        {[
          { id: 'substitutes', label: 'البدائل العلمية (المادة الفعالة)' },
          { id: 'rx_log', label: `سجل الوصفات والمراقبة (${prescriptionLog.length})` },
          { id: 'insurance', label: `مطالبات التأمين الطبي (${insuranceInvoices.length})` },
        ].map((item) => (
          <button
            key={item.id}
            type="button"
            onClick={() => setTab(item.id as ClinicalTab)}
            className={`px-2.5 py-1 text-[11px] font-bold rounded border transition-colors whitespace-nowrap shrink-0 ${
              tab === item.id
                ? 'bg-[#0F4C81] text-white border-[#0F4C81]'
                : 'bg-white text-[#2A4763] border-[#9BB7D0] hover:bg-[#F0F6FC]'
            }`}
          >
            {item.label}
          </button>
        ))}
      </div>

      {tab === 'substitutes' && (
        <div className="space-y-2">
          <div className="relative max-w-md">
            <Search className="w-3.5 h-3.5 text-[#54708A] absolute right-2 top-1/2 -translate-y-1/2" />
            <input
              type="text"
              value={sciQuery}
              onChange={(e) => setSciQuery(e.target.value)}
              placeholder="ابحث بالمادة الفعالة أو الاسم التجاري للمقارنة..."
              className="w-full h-7 pr-8 pl-2.5 bg-white border border-[#9BB7D0] rounded text-[11px] focus:outline-none focus:border-[#0F4C81]"
            />
          </div>

          <div className="space-y-2">
            {groupedByScientific.map(([sciName, list]) => (
              <div key={sciName} className="bg-white border border-[#9BB7D0] rounded overflow-hidden">
                <div className="bg-[#EEF4FA] border-b border-[#B8CDE0] px-2.5 py-1 text-[11px] font-bold text-[#0F3152] flex items-center justify-between">
                  <span>المادة الفعالة: {sciName}</span>
                  <span className="tabular-nums text-[#3B5978]">{list.length} أصناف</span>
                </div>
                <div className="overflow-x-auto">
                  <table className="w-full text-[11px] border-collapse">
                    <thead className="bg-[#F6F9FC] text-[#234361]">
                      <tr>
                        <th className="border-b border-l border-[#D5E1EC] px-2 py-1 text-right">الاسم التجاري</th>
                        <th className="border-b border-l border-[#D5E1EC] px-2 py-1 text-right">الشركة</th>
                        <th className="border-b border-l border-[#D5E1EC] px-2 py-1 text-center">التركيز</th>
                        <th className="border-b border-l border-[#D5E1EC] px-2 py-1 text-right">المتاح للبيع</th>
                        <th className="border-b border-l border-[#D5E1EC] px-2 py-1 text-center">أقرب صلاحية</th>
                        <th className="border-b border-[#D5E1EC] px-2 py-1 text-left">سعر العلبة</th>
                      </tr>
                    </thead>
                    <tbody>
                      {list.map((d) => {
                        const avail = sellableBaseUnits(batches, d.id);
                        const fefo = pickFefoBatchForSale(batches, d.id);
                        return (
                          <tr key={d.id} className="border-b border-[#E5ECF4]">
                            <td className="border-l border-[#E5ECF4] px-2 py-1 font-bold">{d.tradeName}</td>
                            <td className="border-l border-[#E5ECF4] px-2 py-1">{d.manufacturer}</td>
                            <td className="border-l border-[#E5ECF4] px-2 py-1 text-center tabular-nums">{d.strength}</td>
                            <td className="border-l border-[#E5ECF4] px-2 py-1 tabular-nums">{formatBrokenStock(d, avail)}</td>
                            <td className="border-l border-[#E5ECF4] px-2 py-1 text-center tabular-nums">
                              {fefo ? fefo.expiryDate : 'غير متوفر'}
                            </td>
                            <td className="px-2 py-1 text-left tabular-nums font-bold">{formatMoney(d.sellPriceBox)}</td>
                          </tr>
                        );
                      })}
                    </tbody>
                  </table>
                </div>
              </div>
            ))}
          </div>
        </div>
      )}

      {tab === 'rx_log' && (
        <div className="bg-white border border-[#9BB7D0] rounded overflow-hidden">
          <div className="bg-[#EEF4FA] border-b border-[#B8CDE0] px-2.5 py-1 flex items-center justify-between gap-2 text-[11px] font-bold text-[#0F3152]">
            <span>سجل صرف الوصفات الطبية والأدوية المراقبة</span>
            <button
              type="button"
              onClick={() =>
                downloadCsvFile(
                  'pharmacy-rx-log.csv',
                  ['التاريخ', 'الفاتورة', 'المريض', 'الطبيب', 'رقم الوصفة', 'الدواء', 'التصنيف', 'التشغيلة', 'الصيدلي'],
                  prescriptionLog.map((r) => [
                    r.date,
                    r.invoiceNo,
                    r.patientName,
                    r.doctorName,
                    r.prescriptionNo,
                    r.drugName,
                    controlLabelAr(r.controlLevel),
                    r.batchNo,
                    r.pharmacistName,
                  ])
                )
              }
              className="inline-flex items-center gap-1 px-2 py-0.5 rounded bg-white border border-[#9BB7D0] text-[#0F4C81] hover:bg-[#F0F6FC] text-[10.5px] font-bold whitespace-nowrap"
            >
              <Download className="w-3 h-3" />
              <span>تصدير السجل</span>
            </button>
          </div>
          <div className="overflow-x-auto">
            <table className="w-full text-[11px] border-collapse min-w-[780px]">
              <thead className="bg-[#DCE9F5] text-[#0F3152]">
                <tr>
                  <th className="border-b border-l border-[#B2C9DE] px-2 py-1 text-center font-bold">التاريخ</th>
                  <th className="border-b border-l border-[#B2C9DE] px-2 py-1 text-center font-bold">الفاتورة</th>
                  <th className="border-b border-l border-[#B2C9DE] px-2 py-1 text-right font-bold">المريض</th>
                  <th className="border-b border-l border-[#B2C9DE] px-2 py-1 text-right font-bold">الطبيب</th>
                  <th className="border-b border-l border-[#B2C9DE] px-2 py-1 text-center font-bold">رقم الوصفة</th>
                  <th className="border-b border-l border-[#B2C9DE] px-2 py-1 text-right font-bold">الدواء</th>
                  <th className="border-b border-l border-[#B2C9DE] px-2 py-1 text-center font-bold">التصنيف</th>
                  <th className="border-b border-l border-[#B2C9DE] px-2 py-1 text-center font-bold">التشغيلة</th>
                  <th className="border-b border-[#B2C9DE] px-2 py-1 text-right font-bold">الصيدلي الصارف</th>
                </tr>
              </thead>
              <tbody>
                {prescriptionLog.length === 0 ? (
                  <tr>
                    <td colSpan={9} className="py-6 text-center text-[#54708A]">
                      لا توجد عمليات صرف بوصفة أو أدوية مراقبة بعد.
                    </td>
                  </tr>
                ) : (
                  prescriptionLog.map((row) => (
                    <tr key={row.id} className="border-b border-[#D5E1EC]">
                      <td className="border-l border-[#D5E1EC] px-2 py-1 text-center tabular-nums">{row.date}</td>
                      <td className="border-l border-[#D5E1EC] px-2 py-1 text-center tabular-nums font-bold text-[#0F4C81]">{row.invoiceNo}</td>
                      <td className="border-l border-[#D5E1EC] px-2 py-1">{row.patientName}</td>
                      <td className="border-l border-[#D5E1EC] px-2 py-1">{row.doctorName || '—'}</td>
                      <td className="border-l border-[#D5E1EC] px-2 py-1 text-center tabular-nums font-semibold">{row.prescriptionNo}</td>
                      <td className="border-l border-[#D5E1EC] px-2 py-1 font-bold">{row.drugName}</td>
                      <td className="border-l border-[#D5E1EC] px-2 py-1 text-center font-semibold">
                        {controlLabelAr(row.controlLevel)}
                      </td>
                      <td className="border-l border-[#D5E1EC] px-2 py-1 text-center tabular-nums">{row.batchNo}</td>
                      <td className="px-2 py-1">{row.pharmacistName}</td>
                    </tr>
                  ))
                )}
              </tbody>
            </table>
          </div>
        </div>
      )}

      {tab === 'insurance' && (
        <div className="bg-white border border-[#9BB7D0] rounded overflow-hidden">
          <div className="bg-[#EEF4FA] border-b border-[#B8CDE0] px-2.5 py-1 flex items-center justify-between gap-2 text-[11px] font-bold text-[#0F3152]">
            <span>سجل مطالبات التأمين الطبي</span>
            <button
              type="button"
              onClick={() =>
                downloadCsvFile(
                  'pharmacy-insurance-claims.csv',
                  ['الفاتورة', 'التاريخ', 'شركة التأمين', 'المريض', 'رقم المطالبة', 'الإجمالي', 'حصة الشركة', 'تحمل المريض'],
                  insuranceInvoices.map((inv) => {
                    const t = calculateInvoiceTotals(
                      inv.lines,
                      inv.discountPercent,
                      inv.extraFees,
                      inv.invoiceType,
                      inv.insurancePercent
                    );
                    return [
                      inv.invoiceNo,
                      inv.date,
                      inv.insuranceCompany,
                      inv.customerName,
                      inv.referenceNo,
                      t.grandTotal.toFixed(2),
                      t.insuranceShare.toFixed(2),
                      t.patientPayable.toFixed(2),
                    ];
                  })
                )
              }
              className="inline-flex items-center gap-1 px-2 py-0.5 rounded bg-white border border-[#9BB7D0] text-[#0F4C81] hover:bg-[#F0F6FC] text-[10.5px] font-bold whitespace-nowrap"
            >
              <Download className="w-3 h-3" />
              <span>تصدير المطالبات</span>
            </button>
          </div>
          <div className="overflow-x-auto">
            <table className="w-full text-[11px] border-collapse min-w-[740px]">
              <thead className="bg-[#DCE9F5] text-[#0F3152]">
                <tr>
                  <th className="border-b border-l border-[#B2C9DE] px-2 py-1 text-center font-bold">الفاتورة</th>
                  <th className="border-b border-l border-[#B2C9DE] px-2 py-1 text-center font-bold">التاريخ</th>
                  <th className="border-b border-l border-[#B2C9DE] px-2 py-1 text-right font-bold">شركة التأمين</th>
                  <th className="border-b border-l border-[#B2C9DE] px-2 py-1 text-right font-bold">المريض</th>
                  <th className="border-b border-l border-[#B2C9DE] px-2 py-1 text-center font-bold">رقم المطالبة</th>
                  <th className="border-b border-l border-[#B2C9DE] px-2 py-1 text-left font-bold">الإجمالي</th>
                  <th className="border-b border-l border-[#B2C9DE] px-2 py-1 text-left font-bold">حصة الشركة</th>
                  <th className="border-b border-[#B2C9DE] px-2 py-1 text-left font-bold">تحمّل المريض</th>
                </tr>
              </thead>
              <tbody>
                {insuranceInvoices.length === 0 ? (
                  <tr>
                    <td colSpan={8} className="py-6 text-center text-[#54708A]">
                      لا توجد فواتير تأمين طبي مسجلة بعد.
                    </td>
                  </tr>
                ) : (
                  insuranceInvoices.map((inv) => {
                    const t = calculateInvoiceTotals(
                      inv.lines,
                      inv.discountPercent,
                      inv.extraFees,
                      inv.invoiceType,
                      inv.insurancePercent
                    );
                    return (
                      <tr key={inv.id} className="border-b border-[#D5E1EC]">
                        <td className="border-l border-[#D5E1EC] px-2 py-1 text-center tabular-nums font-bold text-[#0F4C81]">{inv.invoiceNo}</td>
                        <td className="border-l border-[#D5E1EC] px-2 py-1 text-center tabular-nums">{inv.date}</td>
                        <td className="border-l border-[#D5E1EC] px-2 py-1 font-semibold">{inv.insuranceCompany}</td>
                        <td className="border-l border-[#D5E1EC] px-2 py-1">{inv.customerName}</td>
                        <td className="border-l border-[#D5E1EC] px-2 py-1 text-center tabular-nums">{inv.referenceNo || '—'}</td>
                        <td className="border-l border-[#D5E1EC] px-2 py-1 text-left tabular-nums">{formatMoney(t.grandTotal)}</td>
                        <td className="border-l border-[#D5E1EC] px-2 py-1 text-left tabular-nums font-bold text-[#0F4C81]">{formatMoney(t.insuranceShare)}</td>
                        <td className="px-2 py-1 text-left tabular-nums font-bold">{formatMoney(t.patientPayable)}</td>
                      </tr>
                    );
                  })
                )}
              </tbody>
            </table>
          </div>
        </div>
      )}
    </div>
  );
};
