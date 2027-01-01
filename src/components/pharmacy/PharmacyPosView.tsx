import React, { useEffect, useMemo, useRef, useState } from 'react';
import {
  Barcode,
  ChevronLeft,
  ChevronRight,
  ChevronsLeft,
  ChevronsRight,
  PauseCircle,
  Plus,
  Printer,
  RotateCcw,
  Save,
  Search,
  Trash2,
  X,
  ArrowLeftRight,
  AlertTriangle,
  History,
} from 'lucide-react';
import {
  DrugUnitKind,
  InvoiceType,
  PharmacyBatch,
  PharmacyDrug,
  PharmacyInvoice,
  PharmacyInvoiceLine,
  calculateInvoiceTotals,
  classifyExpiry,
  controlLabelAr,
  discountPercentFromAmount,
  expiryStatusLabelAr,
  findScientificSubstitutes,
  formatBrokenStock,
  formatMoney,
  fromBaseUnits,
  invoiceTypeLabelAr,
  nextDocNumber,
  packFactorForUnit,
  pickFefoBatchForSale,
  priceForUnit,
  searchPharmacyDrugs,
  sellableBaseUnits,
  sortBatchesFEFO,
  todayIso,
  unitLabelAr,
  validatePharmacyInvoice,
} from '../../utils/pharmacyRules';

interface PharmacyPosViewProps {
  drugs: PharmacyDrug[];
  batches: PharmacyBatch[];
  invoices: PharmacyInvoice[];
  currentFacilityName: string;
  pharmacistName: string;
  deviceId: string;
  lockPrices?: boolean;
  onSaveInvoice: (invoice: PharmacyInvoice, post: boolean) => void;
  onPrintInvoice: (invoiceId: string) => void;
  onShowToast: (message: string, type?: 'success' | 'error' | 'info') => void;
}

type HeaderTab = 'main' | 'insurance' | 'extra';

function makePosId(prefix: string): string {
  if (typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function') {
    return `${prefix}-${crypto.randomUUID()}`;
  }
  return `${prefix}-${Date.now()}-${Math.random().toString(36).slice(2, 8)}`;
}

function makeEmptyInvoice(
  existing: PharmacyInvoice[],
  facilityName: string,
  pharmacistName: string,
  deviceId: string
): PharmacyInvoice {
  const now = new Date();
  const stamp = `${todayIso()} ${String(now.getHours()).padStart(2, '0')}:${String(now.getMinutes()).padStart(2, '0')}:${String(now.getSeconds()).padStart(2, '0')}`;
  return {
    id: makePosId('PH-INV'),
    invoiceNo: nextDocNumber(
      'PH',
      existing.map((i) => i.invoiceNo)
    ),
    date: todayIso(),
    branchName: `1 - ${facilityName || 'الفرع الرئيسي'}`,
    warehouseName: 'مخزن الصيدلية الرئيسي',
    cashboxCode: '101',
    cashboxName: 'صندوق الصيدلية الرئيسي',
    paymentMethod: 'نقد',
    invoiceType: 'cash',
    currency: 'YER',
    exchangeRate: 1,
    customerName: 'عميل نقدي',
    customerPhone: '',
    doctorName: '',
    prescriptionNo: '',
    insuranceCompany: '',
    insurancePercent: 80,
    referenceNo: '',
    linkedInvoiceNo: '',
    statement: 'مبيعات نقدية',
    pharmacistName: pharmacistName || 'الصيدلي المناوب',
    enteredDevice: deviceId || 'PH-POS-01',
    enteredAt: stamp,
    updatedAt: stamp,
    printCount: 0,
    discountPercent: 0,
    extraFees: 0,
    status: 'posted',
    lines: [],
  };
}

export const PharmacyPosView: React.FC<PharmacyPosViewProps> = ({
  drugs,
  batches,
  invoices,
  currentFacilityName,
  pharmacistName,
  deviceId,
  lockPrices = false,
  onSaveInvoice,
  onPrintInvoice,
  onShowToast,
}) => {
  const [headerTab, setHeaderTab] = useState<HeaderTab>('main');
  const [draft, setDraft] = useState<PharmacyInvoice>(() =>
    makeEmptyInvoice(invoices, currentFacilityName, pharmacistName, deviceId)
  );
  const [viewingIndex, setViewingIndex] = useState<number | null>(null);
  const [searchQuery, setSearchQuery] = useState('');
  const [searchOpen, setSearchOpen] = useState(false);
  const [activeHitIdx, setActiveHitIdx] = useState(0);
  const [validationErrors, setValidationErrors] = useState<string[]>([]);
  const [subTargetDrugId, setSubTargetDrugId] = useState<string | null>(null);
  const [showHeldModal, setShowHeldModal] = useState(false);
  const [showReturnPicker, setShowReturnPicker] = useState(false);
  const [returnSearch, setReturnSearch] = useState('');
  const [printPreviewInv, setPrintPreviewInv] = useState<PharmacyInvoice | null>(null);
  const [printMode, setPrintMode] = useState<'invoice' | 'thermal' | 'labels' | 'barcode'>('invoice');
  const [activeLineId, setActiveLineId] = useState<string | null>(null);
  const searchInputRef = useRef<HTMLInputElement>(null);
  const wedgeBufRef = useRef<string>('');
  const wedgeLastTimeRef = useRef<number>(0);
  const keyHandlersRef = useRef<{
    newInv: () => void;
    focusSearch: () => void;
    openSubs: () => void;
    cycleUnit: () => void;
    holdInv: () => void;
    saveInv: () => void;
    printInv: () => void;
    closeModals: () => void;
  }>({
    newInv: () => {},
    focusSearch: () => {},
    openSubs: () => {},
    cycleUnit: () => {},
    holdInv: () => {},
    saveInv: () => {},
    printInv: () => {},
    closeModals: () => {},
  });

  const postedInvoices = useMemo(
    () => invoices.filter((i) => i.status === 'posted'),
    [invoices]
  );
  const heldInvoices = useMemo(
    () => invoices.filter((i) => i.status === 'held'),
    [invoices]
  );

  const searchHits = useMemo(
    () => searchPharmacyDrugs(drugs, batches, searchQuery),
    [drugs, batches, searchQuery]
  );

  useEffect(() => {
    setActiveHitIdx(0);
  }, [searchQuery]);

  useEffect(() => {
    if (!isViewingSaved && currentFacilityName) {
      setDraft((prev) => ({
        ...prev,
        branchName: `1 - ${currentFacilityName}`,
      }));
    }
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [currentFacilityName]);

  const totals = useMemo(
    () =>
      calculateInvoiceTotals(
        draft.lines,
        draft.discountPercent,
        draft.extraFees,
        draft.invoiceType,
        draft.insurancePercent
      ),
    [draft.lines, draft.discountPercent, draft.extraFees, draft.invoiceType, draft.insurancePercent]
  );

  const isViewingSaved = viewingIndex !== null;

  const focusSearch = () => {
    requestAnimationFrame(() => searchInputRef.current?.focus());
  };

  const handleNewInvoice = () => {
    setViewingIndex(null);
    setValidationErrors([]);
    setDraft(makeEmptyInvoice(invoices, currentFacilityName, pharmacistName, deviceId));
    setSearchQuery('');
    setSearchOpen(false);
    focusSearch();
  };

  const loadSavedInvoiceAt = (idx: number) => {
    if (postedInvoices.length === 0) return;
    const clamped = Math.max(0, Math.min(postedInvoices.length - 1, idx));
    setViewingIndex(clamped);
    setDraft(postedInvoices[clamped]);
    setValidationErrors([]);
    setSearchOpen(false);
  };

  const addDrugToInvoice = (drug: PharmacyDrug, unit: DrugUnitKind, explicitBatchId?: string) => {
    if (isViewingSaved) {
      onShowToast('أنت تستعرض فاتورة محفوظة. اضغط «جديد» لإنشاء فاتورة بيع.', 'info');
      return;
    }

    const isReturn = draft.invoiceType === 'return';
    const chosenBatch = explicitBatchId
      ? batches.find((b) => b.id === explicitBatchId) || null
      : isReturn
        ? sortBatchesFEFO(batches.filter((b) => b.drugId === drug.id)).slice(-1)[0] || null
        : pickFefoBatchForSale(batches, drug.id);

    if (!chosenBatch) {
      const subs = findScientificSubstitutes(drugs, drug.id);
      onShowToast(
        subs.length > 0
          ? `لا توجد تشغيلة صالحة من ${drug.tradeName}. يوجد ${subs.length} بديل علمي.`
          : `لا توجد تشغيلة صالحة للبيع من ${drug.tradeName} (الكمية نفدت أو منتهية الصلاحية).`,
        'error'
      );
      if (subs.length > 0) setSubTargetDrugId(drug.id);
      return;
    }

    setValidationErrors([]);
    setDraft((prev) => {
      const existingIdx = prev.lines.findIndex(
        (l) => l.drugId === drug.id && l.batchId === chosenBatch.id && l.unit === unit
      );
      if (existingIdx >= 0) {
        const targetId = prev.lines[existingIdx].lineId;
        setActiveLineId(targetId);
        const nextLines = prev.lines.map((l, idx) =>
          idx === existingIdx ? { ...l, qty: l.qty + 1 } : l
        );
        return { ...prev, lines: nextLines };
      }
      const newLineId = makePosId('LN');
      setActiveLineId(newLineId);
      const newLine: PharmacyInvoiceLine = {
        lineId: newLineId,
        drugId: drug.id,
        batchId: chosenBatch.id,
        batchNo: chosenBatch.batchNo,
        expiryDate: chosenBatch.expiryDate,
        unit,
        qty: 1,
        bonusQty: 0,
        unitPrice: priceForUnit(drug, unit),
        note: drug.dosageHint,
      };
      return { ...prev, lines: [...prev.lines, newLine] };
    });

    if (drug.controlLevel === 'controlled') {
      setHeaderTab('insurance');
      onShowToast(`تنبيه: ${drug.tradeName} دواء مراقب — يرجى إدخال اسم الطبيب ورقم الوصفة.`, 'info');
    } else if (drug.controlLevel === 'rx' && !draft.prescriptionNo.trim()) {
      onShowToast(`تمت إضافة ${drug.tradeName} (يتطلب رقم وصفة طبية قبل الحفظ).`, 'info');
    } else {
      onShowToast(
        `أُضيف ${drug.tradeName} (${unitLabelAr(unit)}) — تشغيلة ${chosenBatch.batchNo}`,
        'success'
      );
    }

    setSearchQuery('');
    setSearchOpen(false);
    focusSearch();
  };

  const handleSearchKeyDown = (e: React.KeyboardEvent<HTMLInputElement>) => {
    if (e.key === 'Escape') {
      setSearchOpen(false);
      return;
    }
    if (e.key === 'ArrowDown' && searchHits.length > 0) {
      e.preventDefault();
      setSearchOpen(true);
      setActiveHitIdx((prev) => (prev + 1) % searchHits.length);
      return;
    }
    if (e.key === 'ArrowUp' && searchHits.length > 0) {
      e.preventDefault();
      setSearchOpen(true);
      setActiveHitIdx((prev) => (prev - 1 + searchHits.length) % searchHits.length);
      return;
    }
    if (e.key === 'Enter') {
      e.preventDefault();
      if (!searchQuery.trim()) return;
      if (searchHits.length === 0) {
        onShowToast('لا يوجد دواء مطابق للباركود أو عبارة البحث.', 'error');
        return;
      }
      const exact = searchHits.find((h) => h.exactBarcode);
      const picked = exact || searchHits[activeHitIdx] || searchHits[0];
      addDrugToInvoice(picked.drug, picked.matchedUnit, picked.fefoBatch?.id);
    }
  };

  const updateLine = (lineId: string, patch: Partial<PharmacyInvoiceLine>) => {
    if (isViewingSaved) return;
    setValidationErrors([]);
    setDraft((prev) => ({
      ...prev,
      lines: prev.lines.map((l) => {
        if (l.lineId !== lineId) return l;
        const drug = drugs.find((d) => d.id === l.drugId);
        let next = { ...l, ...patch };
        if (patch.unit && drug && patch.unit !== l.unit) {
          next.unitPrice = priceForUnit(drug, patch.unit);
        }
        if (patch.batchId) {
          const b = batches.find((x) => x.id === patch.batchId);
          if (b) {
            next.batchNo = b.batchNo;
            next.expiryDate = b.expiryDate;
          }
        }
        return next;
      }),
    }));
  };

  const removeLine = (lineId: string) => {
    if (isViewingSaved) return;
    setDraft((prev) => ({
      ...prev,
      lines: prev.lines.filter((l) => l.lineId !== lineId),
    }));
  };

  const handleSave = (post: boolean) => {
    if (isViewingSaved) {
      onShowToast('الفاتورة محفوظة مسبقاً.', 'info');
      return;
    }
    if (post) {
      const check = validatePharmacyInvoice(draft, drugs, batches, todayIso(), invoices);
      if (!check.ok) {
        setValidationErrors(check.errors);
        onShowToast(check.errors[0], 'error');
        return;
      }
    } else if (draft.lines.length === 0) {
      onShowToast('لا توجد أصناف لتعليقها.', 'error');
      return;
    }

    const now = new Date();
    const stamp = `${todayIso()} ${String(now.getHours()).padStart(2, '0')}:${String(now.getMinutes()).padStart(2, '0')}:${String(now.getSeconds()).padStart(2, '0')}`;
    const saved: PharmacyInvoice = {
      ...draft,
      status: post ? 'posted' : 'held',
      updatedAt: stamp,
    };
    onSaveInvoice(saved, post);
    const nextList = [...invoices.filter((i) => i.id !== saved.id), saved];
    setDraft(makeEmptyInvoice(nextList, currentFacilityName, pharmacistName, deviceId));
    setViewingIndex(null);
    setValidationErrors([]);
    setHeaderTab('main');
    focusSearch();
  };

  const handleRecallHeld = (inv: PharmacyInvoice) => {
    setDraft({ ...inv, status: 'held' });
    setViewingIndex(null);
    setShowHeldModal(false);
    setValidationErrors([]);
    onShowToast(`تم استرجاع الفاتورة المعلقة ${inv.invoiceNo}.`, 'info');
    focusSearch();
  };

  const handlePrint = () => {
    if (draft.lines.length === 0) {
      onShowToast('أضف أصنافاً أو افتح فاتورة محفوظة للطباعة.', 'info');
      return;
    }
    setPrintMode('invoice');
    setPrintPreviewInv(draft);
  };

  const getTargetLine = () => {
    if (draft.lines.length === 0) return null;
    return draft.lines.find((l) => l.lineId === activeLineId) || draft.lines[draft.lines.length - 1];
  };

  const handleCycleActiveUnit = () => {
    if (isViewingSaved) return;
    const line = getTargetLine();
    if (!line) {
      onShowToast('أضف صنفاً أولاً لتبديل وحدته.', 'info');
      return;
    }
    const drug = drugs.find((d) => d.id === line.drugId);
    if (!drug) return;
    const allowed: DrugUnitKind[] = ['box'];
    if (drug.stripsPerBox > 1) allowed.push('strip');
    if (drug.unitsPerStrip > 1) allowed.push('unit');
    if (allowed.length <= 1) {
      onShowToast(`${drug.tradeName} يُباع بالعلبة فقط.`, 'info');
      return;
    }
    const idx = allowed.indexOf(line.unit);
    const nextUnit = allowed[(idx + 1) % allowed.length];
    setActiveLineId(line.lineId);
    updateLine(line.lineId, { unit: nextUnit });
    onShowToast(`تم تحويل وحدة ${drug.tradeName} إلى: ${unitLabelAr(nextUnit)}`, 'info');
  };

  const handleOpenActiveSubstitutes = () => {
    const line = getTargetLine();
    if (!line) {
      onShowToast('حدد سطراً أو أضف صنفاً لعرض بدائله العلمية.', 'info');
      return;
    }
    setActiveLineId(line.lineId);
    setSubTargetDrugId(line.drugId);
  };

  keyHandlersRef.current = {
    newInv: handleNewInvoice,
    focusSearch,
    openSubs: handleOpenActiveSubstitutes,
    cycleUnit: handleCycleActiveUnit,
    holdInv: () => handleSave(false),
    saveInv: () => handleSave(true),
    printInv: handlePrint,
    closeModals: () => {
      setSubTargetDrugId(null);
      setShowHeldModal(false);
      setShowReturnPicker(false);
      setPrintPreviewInv(null);
      setSearchOpen(false);
    },
  };

  useEffect(() => {
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === 'F2') {
        e.preventDefault();
        keyHandlersRef.current.newInv();
        return;
      }
      if (e.key === 'F3') {
        e.preventDefault();
        keyHandlersRef.current.focusSearch();
        return;
      }
      if (e.key === 'F4') {
        e.preventDefault();
        keyHandlersRef.current.openSubs();
        return;
      }
      if (e.key === 'F6') {
        e.preventDefault();
        keyHandlersRef.current.cycleUnit();
        return;
      }
      if (e.key === 'F8') {
        e.preventDefault();
        keyHandlersRef.current.holdInv();
        return;
      }
      if (e.key === 'F9') {
        e.preventDefault();
        keyHandlersRef.current.saveInv();
        return;
      }
      if (e.key === 'F10') {
        e.preventDefault();
        keyHandlersRef.current.printInv();
        return;
      }
      if (e.key === 'Escape') {
        keyHandlersRef.current.closeModals();
        return;
      }

      // توجيه مسح قارئ الباركود السريع تلقائياً إلى حقل البحث عندما لا يكون المؤشر داخل حقل إدخال
      const target = e.target as HTMLElement | null;
      const tag = target?.tagName?.toLowerCase();
      const isEditable =
        tag === 'input' ||
        tag === 'textarea' ||
        tag === 'select' ||
        Boolean(target?.isContentEditable);
      if (isEditable || e.ctrlKey || e.metaKey || e.altKey) return;

      const now = Date.now();
      if (now - wedgeLastTimeRef.current > 180) {
        wedgeBufRef.current = '';
      }
      wedgeLastTimeRef.current = now;

      if (e.key.length === 1) {
        wedgeBufRef.current += e.key;
        if (wedgeBufRef.current.length >= 2 && searchInputRef.current && !searchInputRef.current.disabled) {
          e.preventDefault();
          const captured = wedgeBufRef.current;
          searchInputRef.current.focus();
          setSearchQuery((prev) => (prev ? prev + e.key : captured));
          setSearchOpen(true);
          wedgeBufRef.current = '';
        }
      }
    };
    window.addEventListener('keydown', onKeyDown);
    return () => window.removeEventListener('keydown', onKeyDown);
  }, []);

  const handleInvoiceTypeChange = (nextType: InvoiceType) => {
    setDraft((prev) => ({
      ...prev,
      invoiceType: nextType,
      statement: invoiceTypeLabelAr(nextType),
      paymentMethod:
        nextType === 'cash'
          ? 'نقد'
          : nextType === 'credit'
            ? 'آجل'
            : nextType === 'insurance'
              ? 'تأمين طبي'
              : 'مرتجع نقدي',
    }));
    if (nextType === 'insurance') setHeaderTab('insurance');
  };

  const subTargetDrug = subTargetDrugId
    ? drugs.find((d) => d.id === subTargetDrugId) || null
    : null;
  const substitutes = subTargetDrugId
    ? findScientificSubstitutes(drugs, subTargetDrugId)
    : [];

  const returnableInvoices = useMemo(() => {
    const q = returnSearch.trim().toLowerCase();
    return postedInvoices
      .filter((i) => i.invoiceType !== 'return')
      .filter(
        (i) =>
          !q ||
          i.invoiceNo.toLowerCase().includes(q) ||
          i.customerName.toLowerCase().includes(q) ||
          i.date.includes(q)
      )
      .slice()
      .reverse();
  }, [postedInvoices, returnSearch]);

  const handleLoadReturnFromInvoice = (src: PharmacyInvoice) => {
    const fresh = makeEmptyInvoice(invoices, currentFacilityName, pharmacistName, deviceId);
    const refundMethod =
      src.invoiceType === 'credit' || src.paymentMethod === 'آجل'
        ? 'مرتجع آجل'
        : src.paymentMethod.includes('تحويل') || src.paymentMethod.includes('بطاق')
          ? 'مرتجع تحويل'
          : 'مرتجع نقدي';
    setViewingIndex(null);
    setDraft({
      ...fresh,
      invoiceType: 'return',
      paymentMethod: refundMethod,
      currency: src.currency,
      exchangeRate: src.exchangeRate,
      customerName: src.customerName,
      customerPhone: src.customerPhone,
      doctorName: src.doctorName,
      prescriptionNo: src.prescriptionNo,
      insuranceCompany: src.insuranceCompany,
      insurancePercent: src.insurancePercent,
      discountPercent: src.discountPercent,
      extraFees: 0,
      linkedInvoiceNo: src.invoiceNo,
      statement: `مرتجع من فاتورة ${src.invoiceNo}`,
      lines: src.lines.map((l) => ({
        ...l,
        lineId: makePosId('RET'),
        bonusQty: 0,
      })),
    });
    setShowReturnPicker(false);
    setValidationErrors([]);
    onShowToast(`تم تحميل بنود الفاتورة ${src.invoiceNo} — عدّل الكميات المرتجعة ثم احفظ.`, 'info');
  };

  return (
    <div className="space-y-1.5 text-[#0F1E2E]" data-testid="pharmacy-pos-view">
      {/* شريط أدوات المستند الكلاسيكي المضغوط */}
      <div className="bg-[#DCE9F5] border border-[#B2C9DE] rounded px-2 py-1 flex flex-wrap items-center justify-between gap-1.5">
        <div className="flex flex-wrap items-center gap-1">
          <button
            type="button"
            onClick={handleNewInvoice}
            title="فاتورة جديدة (F2)"
            className="inline-flex items-center gap-1 h-6 px-2 rounded-sm border border-[#9BB7D0] bg-white hover:bg-[#F0F6FC] text-[11px] font-bold text-[#0F4C81] whitespace-nowrap shrink-0 transition-colors"
          >
            <Plus className="w-3 h-3" />
            <span>جديد</span>
            <kbd className="hidden sm:inline text-[9.5px] font-mono text-[#5B7894]">F2</kbd>
          </button>
          <button
            type="button"
            onClick={() => handleSave(true)}
            disabled={isViewingSaved}
            title="حفظ وترحيل الفاتورة (F9)"
            className="inline-flex items-center gap-1 h-6 px-2.5 rounded-sm border border-[#0A6254] bg-[#0E7C6B] hover:bg-[#0B6658] disabled:opacity-50 text-[11px] font-bold text-white whitespace-nowrap shrink-0 transition-colors"
          >
            <Save className="w-3 h-3" />
            <span>حفظ وترحيل</span>
            <kbd className="hidden sm:inline text-[9.5px] font-mono text-[#C6EFE8]">F9</kbd>
          </button>
          <button
            type="button"
            onClick={() => handleSave(false)}
            disabled={isViewingSaved}
            title="تعليق الفاتورة (F8)"
            className="inline-flex items-center gap-1 h-6 px-2 rounded-sm border border-[#9BB7D0] bg-white hover:bg-[#F0F6FC] disabled:opacity-50 text-[11px] font-semibold text-[#1E3A54] whitespace-nowrap shrink-0 transition-colors"
          >
            <PauseCircle className="w-3 h-3" />
            <span>تعليق</span>
            <kbd className="hidden sm:inline text-[9.5px] font-mono text-[#5B7894]">F8</kbd>
          </button>
          <button
            type="button"
            onClick={() => setShowHeldModal(true)}
            className="inline-flex items-center gap-1 h-6 px-2 rounded-sm border border-[#9BB7D0] bg-white hover:bg-[#F0F6FC] text-[11px] font-semibold text-[#1E3A54] whitespace-nowrap shrink-0 transition-colors"
          >
            <History className="w-3 h-3" />
            <span>المعلّقة ({heldInvoices.length})</span>
          </button>
          <button
            type="button"
            onClick={() => setShowReturnPicker(true)}
            className="inline-flex items-center gap-1 h-6 px-2 rounded-sm border border-[#D4A5A5] bg-[#FFF8F8] hover:bg-[#FEECEC] text-[11px] font-semibold text-[#991B1B] whitespace-nowrap shrink-0 transition-colors"
          >
            <RotateCcw className="w-3 h-3" />
            <span>استرجاع من فاتورة</span>
          </button>
          <button
            type="button"
            onClick={handlePrint}
            title="طباعة الفاتورة أو الإيصال الحراري أو الملصقات (F10)"
            className="inline-flex items-center gap-1 h-6 px-2 rounded-sm border border-[#9BB7D0] bg-white hover:bg-[#F0F6FC] text-[11px] font-semibold text-[#1E3A54] whitespace-nowrap shrink-0 transition-colors"
          >
            <Printer className="w-3 h-3" />
            <span>طباعة</span>
            <kbd className="hidden sm:inline text-[9.5px] font-mono text-[#5B7894]">F10</kbd>
          </button>
        </div>

        <div className="flex items-center gap-1.5">
          <span className="text-[10.5px] font-semibold text-[#335270] ml-0.5 whitespace-nowrap">
            {isViewingSaved
              ? `استعراض ${viewingIndex + 1} من ${postedInvoices.length}`
              : draft.invoiceType === 'return'
                ? 'فاتورة مرتجع مبيعات'
                : 'فاتورة بيع جديدة'}
          </span>
          <div className="flex items-center border border-[#9BB7D0] rounded-sm bg-white overflow-hidden">
            <button
              type="button"
              onClick={() => loadSavedInvoiceAt(0)}
              disabled={postedInvoices.length === 0}
              aria-label="أول فاتورة"
              className="p-1.5 hover:bg-[#EBF3FA] disabled:opacity-40 text-[#0F4C81] border-l border-[#D0DFEE]"
            >
              <ChevronsRight className="w-3.5 h-3.5" />
            </button>
            <button
              type="button"
              onClick={() =>
                loadSavedInvoiceAt(
                  viewingIndex === null ? postedInvoices.length - 1 : viewingIndex - 1
                )
              }
              disabled={postedInvoices.length === 0}
              aria-label="الفاتورة السابقة"
              className="p-1.5 hover:bg-[#EBF3FA] disabled:opacity-40 text-[#0F4C81] border-l border-[#D0DFEE]"
            >
              <ChevronRight className="w-3.5 h-3.5" />
            </button>
            <button
              type="button"
              onClick={() => loadSavedInvoiceAt((viewingIndex ?? -1) + 1)}
              disabled={postedInvoices.length === 0}
              aria-label="الفاتورة التالية"
              className="p-1.5 hover:bg-[#EBF3FA] disabled:opacity-40 text-[#0F4C81] border-l border-[#D0DFEE]"
            >
              <ChevronLeft className="w-3.5 h-3.5" />
            </button>
            <button
              type="button"
              onClick={() => loadSavedInvoiceAt(postedInvoices.length - 1)}
              disabled={postedInvoices.length === 0}
              aria-label="آخر فاتورة"
              className="p-1.5 hover:bg-[#EBF3FA] disabled:opacity-40 text-[#0F4C81]"
            >
              <ChevronsLeft className="w-3.5 h-3.5" />
            </button>
          </div>
          {isViewingSaved && (
            <button
              type="button"
              onClick={handleNewInvoice}
              className="inline-flex items-center gap-1 px-2.5 py-1.5 rounded bg-[#0F4C81] text-white text-[11px] font-bold whitespace-nowrap"
            >
              <RotateCcw className="w-3 h-3" />
              <span>العودة للبيع</span>
            </button>
          )}
        </div>
      </div>

      {/* تبويبات رأس الفاتورة المضغوطة */}
      <div className="bg-[#EEF4FA] border border-[#B8CDE0] rounded overflow-hidden">
        <div className="flex items-center gap-1 px-1.5 pt-1 bg-[#DCE9F5] border-b border-[#B8CDE0]">
          {[
            { id: 'main', label: 'البيانات الرئيسية' },
            { id: 'insurance', label: 'التأمين والوصفة' },
            { id: 'extra', label: 'إضافية / مرجع' },
          ].map((tab) => (
            <button
              key={tab.id}
              type="button"
              onClick={() => setHeaderTab(tab.id as HeaderTab)}
              className={`px-2.5 py-1 text-[10.5px] font-bold rounded-t border-x border-t transition-colors whitespace-nowrap shrink-0 ${
                headerTab === tab.id
                  ? 'bg-[#EEF4FA] text-[#0F4C81] border-[#B8CDE0] -mb-px'
                  : 'bg-[#CFE0EF] text-[#335270] border-transparent hover:bg-[#E1ECF6]'
              }`}
            >
              {tab.label}
            </button>
          ))}
        </div>

        {headerTab === 'main' && (
          <div className="px-2 py-1.5 grid grid-cols-1 md:grid-cols-2 lg:grid-cols-3 gap-x-3 gap-y-1 text-[11px]">
            <label className="grid grid-cols-[72px_1fr] items-center gap-1.5">
              <span className="font-semibold text-[#2A4763]">الفرع</span>
              <input
                type="text"
                value={draft.branchName}
                disabled={isViewingSaved}
                onChange={(e) => setDraft({ ...draft, branchName: e.target.value })}
                className="h-6 px-1.5 bg-white border border-[#B8CDE0] rounded-sm text-[11px] focus:outline-none focus:border-[#0F4C81]"
              />
            </label>
            <label className="grid grid-cols-[72px_1fr] items-center gap-1.5">
              <span className="font-semibold text-[#2A4763]">رقم الفاتورة</span>
              <input
                type="text"
                value={draft.invoiceNo}
                readOnly
                className="h-6 px-1.5 bg-[#F6F9FC] border border-[#B8CDE0] rounded-sm text-[11px] font-mono tabular-nums font-bold text-[#0F4C81]"
              />
            </label>
            <label className="grid grid-cols-[72px_1fr] items-center gap-1.5">
              <span className="font-semibold text-[#2A4763]">نوع الفاتورة</span>
              <select
                value={draft.invoiceType}
                disabled={isViewingSaved}
                onChange={(e) => handleInvoiceTypeChange(e.target.value as InvoiceType)}
                className="h-6 px-1.5 bg-white border border-[#B8CDE0] rounded-sm text-[11px] font-semibold focus:outline-none focus:border-[#0F4C81]"
              >
                <option value="cash">1 - مبيعات نقدية</option>
                <option value="credit">2 - مبيعات آجلة</option>
                <option value="insurance">3 - تأمين طبي</option>
                <option value="return">4 - مرتجع مبيعات</option>
              </select>
            </label>

            <label className="grid grid-cols-[72px_1fr] items-center gap-1.5">
              <span className="font-semibold text-[#2A4763]">المخزن</span>
              <select
                value={draft.warehouseName}
                disabled={isViewingSaved}
                onChange={(e) => setDraft({ ...draft, warehouseName: e.target.value })}
                className="h-6 px-1.5 bg-white border border-[#B8CDE0] rounded-sm text-[11px] focus:outline-none focus:border-[#0F4C81]"
              >
                <option value="مخزن الصيدلية الرئيسي">101 - مخزن الصيدلية الرئيسي</option>
                <option value="ثلاجة الأدوية والمستلزمات">102 - ثلاجة الأدوية والمستلزمات</option>
                <option value="المستودع الفرعي">103 - المستودع الفرعي</option>
              </select>
            </label>
            <label className="grid grid-cols-[72px_1fr] items-center gap-1.5">
              <span className="font-semibold text-[#2A4763]">التاريخ</span>
              <input
                type="date"
                value={draft.date}
                disabled={isViewingSaved}
                onChange={(e) => setDraft({ ...draft, date: e.target.value })}
                className="h-6 px-1.5 bg-white border border-[#B8CDE0] rounded-sm text-[11px] tabular-nums focus:outline-none focus:border-[#0F4C81]"
              />
            </label>
            <label className="grid grid-cols-[72px_1fr] items-center gap-1.5">
              <span className="font-semibold text-[#2A4763]">العملة / السعر</span>
              <div className="grid grid-cols-[1fr_54px] gap-1">
                <select
                  value={draft.currency}
                  disabled={isViewingSaved}
                  onChange={(e) => setDraft({ ...draft, currency: e.target.value })}
                  className="h-6 px-1.5 bg-white border border-[#B8CDE0] rounded-sm text-[11px] focus:outline-none focus:border-[#0F4C81]"
                >
                  <option value="YER">YER - ريال يمني</option>
                  <option value="SAR">SAR - ريال سعودي</option>
                  <option value="USD">USD - دولار</option>
                </select>
                <input
                  type="number"
                  step="0.01"
                  value={draft.exchangeRate}
                  disabled={isViewingSaved}
                  onChange={(e) =>
                    setDraft({ ...draft, exchangeRate: Math.max(0.01, Number(e.target.value) || 1) })
                  }
                  className="h-6 px-1 bg-white border border-[#B8CDE0] rounded-sm text-[11px] tabular-nums text-left focus:outline-none focus:border-[#0F4C81]"
                />
              </div>
            </label>

            <label className="grid grid-cols-[72px_1fr] items-center gap-1.5">
              <span className="font-semibold text-[#2A4763]">الصندوق</span>
              <div className="grid grid-cols-[44px_1fr] gap-1">
                <input
                  type="text"
                  value={draft.cashboxCode}
                  disabled={isViewingSaved}
                  onChange={(e) => setDraft({ ...draft, cashboxCode: e.target.value })}
                  className="h-6 px-1 bg-white border border-[#B8CDE0] rounded-sm text-[11px] tabular-nums text-center focus:outline-none focus:border-[#0F4C81]"
                />
                <input
                  type="text"
                  value={draft.cashboxName}
                  disabled={isViewingSaved}
                  onChange={(e) => setDraft({ ...draft, cashboxName: e.target.value })}
                  className="h-6 px-1.5 bg-white border border-[#B8CDE0] rounded-sm text-[11px] focus:outline-none focus:border-[#0F4C81]"
                />
              </div>
            </label>
            <label className="grid grid-cols-[72px_1fr] items-center gap-1.5">
              <span className="font-semibold text-[#2A4763]">العميل</span>
              <input
                type="text"
                value={draft.customerName}
                disabled={isViewingSaved}
                onChange={(e) => setDraft({ ...draft, customerName: e.target.value })}
                placeholder="اسم المريض أو العميل"
                className="h-6 px-1.5 bg-white border border-[#B8CDE0] rounded-sm text-[11px] focus:outline-none focus:border-[#0F4C81]"
              />
            </label>
            <label className="grid grid-cols-[72px_1fr] items-center gap-1.5">
              <span className="font-semibold text-[#2A4763]">طريقة الدفع</span>
              <select
                value={draft.paymentMethod}
                disabled={isViewingSaved}
                onChange={(e) => {
                  const pm = e.target.value;
                  setDraft((prev) => ({
                    ...prev,
                    paymentMethod: pm,
                    paymentSplit:
                      pm === 'مختلط'
                        ? prev.paymentSplit || { cash: totals.patientPayable, transfer: 0, credit: 0 }
                        : undefined,
                  }));
                }}
                className="h-6 px-1.5 bg-white border border-[#B8CDE0] rounded-sm text-[11px] font-semibold focus:outline-none focus:border-[#0F4C81]"
              >
                <option value="نقد">نقد</option>
                <option value="تحويل / بطاقة">تحويل / بطاقة</option>
                <option value="آجل">آجل</option>
                <option value="مختلط">دفع مختلط (نقد + تحويل + آجل)</option>
                <option value="تأمين طبي">تأمين طبي</option>
                <option value="مرتجع نقدي">مرتجع نقدي</option>
                <option value="مرتجع تحويل">مرتجع تحويل</option>
                <option value="مرتجع آجل">مرتجع آجل</option>
              </select>
            </label>
          </div>
        )}

        {headerTab === 'insurance' && (
          <div className="px-2 py-1.5 grid grid-cols-1 md:grid-cols-2 lg:grid-cols-4 gap-2 text-[11px]">
            <label className="grid grid-cols-[76px_1fr] items-center gap-1.5">
              <span className="font-semibold text-[#2A4763]">الطبيب الواصف</span>
              <input
                type="text"
                value={draft.doctorName}
                disabled={isViewingSaved}
                onChange={(e) => setDraft({ ...draft, doctorName: e.target.value })}
                placeholder="د. خالد العريقي"
                className="h-6 px-1.5 bg-white border border-[#B8CDE0] rounded-sm text-[11px] focus:outline-none focus:border-[#0F4C81]"
              />
            </label>
            <label className="grid grid-cols-[76px_1fr] items-center gap-1.5">
              <span className="font-semibold text-[#2A4763]">رقم الوصفة</span>
              <input
                type="text"
                value={draft.prescriptionNo}
                disabled={isViewingSaved}
                onChange={(e) => setDraft({ ...draft, prescriptionNo: e.target.value })}
                placeholder="RX-99201"
                className="h-6 px-1.5 bg-white border border-[#B8CDE0] rounded-sm text-[11px] tabular-nums focus:outline-none focus:border-[#0F4C81]"
              />
            </label>
            <label className="grid grid-cols-[76px_1fr] items-center gap-1.5">
              <span className="font-semibold text-[#2A4763]">شركة التأمين</span>
              <input
                type="text"
                value={draft.insuranceCompany}
                disabled={isViewingSaved}
                onChange={(e) => setDraft({ ...draft, insuranceCompany: e.target.value })}
                placeholder="تأمين التضامن الطبي"
                className="h-6 px-1.5 bg-white border border-[#B8CDE0] rounded-sm text-[11px] focus:outline-none focus:border-[#0F4C81]"
              />
            </label>
            <label className="grid grid-cols-[76px_1fr] items-center gap-1.5">
              <span className="font-semibold text-[#2A4763]">التحمّل %</span>
              <input
                type="number"
                min={0}
                max={100}
                value={draft.insurancePercent}
                disabled={isViewingSaved || draft.invoiceType !== 'insurance'}
                onChange={(e) =>
                  setDraft({
                    ...draft,
                    insurancePercent: Math.min(100, Math.max(0, Number(e.target.value) || 0)),
                  })
                }
                className="h-6 px-1.5 bg-white border border-[#B8CDE0] rounded-sm text-[11px] tabular-nums disabled:bg-[#F2F5F8] focus:outline-none focus:border-[#0F4C81]"
              />
            </label>
          </div>
        )}

        {headerTab === 'extra' && (
          <div className="px-2 py-1.5 grid grid-cols-1 md:grid-cols-3 gap-2 text-[11px]">
            <label className="grid grid-cols-[80px_1fr] items-center gap-1.5">
              <span className="font-semibold text-[#2A4763]">هاتف المريض</span>
              <input
                type="text"
                value={draft.customerPhone}
                disabled={isViewingSaved}
                onChange={(e) => setDraft({ ...draft, customerPhone: e.target.value })}
                className="h-6 px-1.5 bg-white border border-[#B8CDE0] rounded-sm text-[11px] tabular-nums focus:outline-none focus:border-[#0F4C81]"
              />
            </label>
            <label className="grid grid-cols-[80px_1fr] items-center gap-1.5">
              <span className="font-semibold text-[#2A4763]">رقم المرجع</span>
              <input
                type="text"
                value={draft.referenceNo}
                disabled={isViewingSaved}
                onChange={(e) => setDraft({ ...draft, referenceNo: e.target.value })}
                className="h-6 px-1.5 bg-white border border-[#B8CDE0] rounded-sm text-[11px] tabular-nums focus:outline-none focus:border-[#0F4C81]"
              />
            </label>
            <label className="grid grid-cols-[80px_1fr] items-center gap-1.5">
              <span className="font-semibold text-[#2A4763]">فاتورة المرتجع</span>
              <input
                type="text"
                value={draft.linkedInvoiceNo}
                disabled={isViewingSaved}
                onChange={(e) => setDraft({ ...draft, linkedInvoiceNo: e.target.value })}
                placeholder="PH-00091"
                className="h-6 px-1.5 bg-white border border-[#B8CDE0] rounded-sm text-[11px] tabular-nums focus:outline-none focus:border-[#0F4C81]"
              />
            </label>
          </div>
        )}
      </div>

      {/* شريط البحث والباركود الحصري المضغوط — لا توجد شبكة أصناف ولا يوجد زر عرض/إخفاء الأصناف نهائياً */}
      <div className="relative">
        <div className="flex items-center gap-1.5 bg-white border border-[#0F4C81] rounded px-2 py-1 focus-within:ring-1 focus-within:ring-[#0F4C81]/30">
          <Barcode className="w-4 h-4 text-[#0F4C81] shrink-0" />
          <Search className="w-3.5 h-3.5 text-[#5A7690] shrink-0" />
          <input
            ref={searchInputRef}
            type="text"
            aria-label="بحث أو مسح باركود الدواء"
            data-testid="pharmacy-barcode-search"
            disabled={isViewingSaved}
            value={searchQuery}
            onChange={(e) => {
              setSearchQuery(e.target.value);
              setSearchOpen(e.target.value.trim().length > 0);
            }}
            onFocus={() => {
              if (searchQuery.trim().length > 0) setSearchOpen(true);
            }}
            onKeyDown={handleSearchKeyDown}
            placeholder="امسح الباركود أو ابحث بالاسم التجاري / المادة الفعالة / رقم الصنف / التشغيلة ثم Enter..."
            className="flex-1 text-xs bg-transparent text-[#0F1E2E] placeholder:text-[#6B849B] focus:outline-none"
          />
          {searchQuery && (
            <button
              type="button"
              onClick={() => {
                setSearchQuery('');
                setSearchOpen(false);
                focusSearch();
              }}
              aria-label="مسح البحث"
              className="p-0.5 text-[#5A7690] hover:text-[#0F1E2E]"
            >
              <X className="w-3.5 h-3.5" />
            </button>
          )}
        </div>

        {/* جدول نتائج البحث المنبثق — يظهر فقط أثناء الكتابة أو المسح */}
        {searchOpen && searchQuery.trim().length > 0 && (
          <div className="absolute inset-x-0 top-full mt-1 z-30 bg-white border border-[#8BAAC6] rounded-md shadow-xl overflow-hidden">
            {searchHits.length === 0 ? (
              <div className="p-4 text-center text-xs text-[#5A7690]">
                لا توجد أصناف دوائية مطابقة لعبارة «{searchQuery}».
              </div>
            ) : (
              <div className="overflow-x-auto max-h-72 overflow-y-auto">
                <table className="w-full text-xs border-collapse min-w-[780px]">
                  <thead className="bg-[#DCE9F5] text-[#0F3152] sticky top-0">
                    <tr>
                      <th className="border-b border-l border-[#B8CDE0] px-2.5 py-2 text-right font-bold">رقم الصنف</th>
                      <th className="border-b border-l border-[#B8CDE0] px-2.5 py-2 text-right font-bold">الاسم التجاري / التركيز</th>
                      <th className="border-b border-l border-[#B8CDE0] px-2.5 py-2 text-right font-bold">المادة الفعالة</th>
                      <th className="border-b border-l border-[#B8CDE0] px-2.5 py-2 text-right font-bold">أقرب تشغيلة</th>
                      <th className="border-b border-l border-[#B8CDE0] px-2.5 py-2 text-right font-bold">الصلاحية</th>
                      <th className="border-b border-l border-[#B8CDE0] px-2.5 py-2 text-right font-bold">المتاح للبيع</th>
                      <th className="border-b border-l border-[#B8CDE0] px-2.5 py-2 text-right font-bold">الرف</th>
                      <th className="border-b border-l border-[#B8CDE0] px-2.5 py-2 text-right font-bold">سعر العلبة</th>
                      <th className="border-b border-[#B8CDE0] px-2.5 py-2 text-center font-bold">إجراء</th>
                    </tr>
                  </thead>
                  <tbody>
                    {searchHits.map((hit, idx) => {
                      const fefo = hit.fefoBatch;
                      const expStatus = fefo ? classifyExpiry(fefo.expiryDate) : 'expired';
                      const subsCount = findScientificSubstitutes(drugs, hit.drug.id).length;
                      return (
                        <tr
                          key={hit.drug.id}
                          onClick={() => addDrugToInvoice(hit.drug, hit.matchedUnit, fefo?.id)}
                          className={`cursor-pointer border-b border-[#DCE6F0] transition-colors ${
                            idx === activeHitIdx ? 'bg-[#E5F0FB]' : 'hover:bg-[#F4F8FC]'
                          }`}
                        >
                          <td className="border-l border-[#E1EAF3] px-2.5 py-2 tabular-nums font-semibold text-[#0F4C81]">
                            {hit.drug.code}
                          </td>
                          <td className="border-l border-[#E1EAF3] px-2.5 py-2">
                            <div className="font-bold text-[#0F1E2E]">{hit.drug.tradeName}</div>
                            <div className="text-[11px] text-[#55708A]">
                              {hit.drug.dosageForm} · {hit.drug.manufacturer}
                              {hit.drug.controlLevel !== 'otc' && ` · ${controlLabelAr(hit.drug.controlLevel)}`}
                              {hit.drug.coldChain && ' · تبريد'}
                            </div>
                          </td>
                          <td className="border-l border-[#E1EAF3] px-2.5 py-2 text-[#234361]">
                            {hit.drug.scientificName}
                          </td>
                          <td className="border-l border-[#E1EAF3] px-2.5 py-2 tabular-nums">
                            {fefo ? fefo.batchNo : '—'}
                          </td>
                          <td
                            className={`border-l border-[#E1EAF3] px-2.5 py-2 tabular-nums font-semibold ${
                              expStatus === 'expired'
                                ? 'text-[#B91C1C]'
                                : expStatus === 'critical_30' || expStatus === 'soon_90'
                                  ? 'text-[#B45309]'
                                  : 'text-[#0E7C6B]'
                            }`}
                          >
                            {fefo ? `${fefo.expiryDate} (${expiryStatusLabelAr(expStatus)})` : 'نفد أو منتهي'}
                          </td>
                          <td className="border-l border-[#E1EAF3] px-2.5 py-2 tabular-nums">
                            {formatBrokenStock(hit.drug, hit.sellableBaseQty)}
                          </td>
                          <td className="border-l border-[#E1EAF3] px-2.5 py-2 tabular-nums">
                            {hit.drug.shelfLocation}
                          </td>
                          <td className="border-l border-[#E1EAF3] px-2.5 py-2 tabular-nums font-bold text-left">
                            {formatMoney(hit.drug.sellPriceBox)}
                          </td>
                          <td className="px-2 py-2 text-center whitespace-nowrap">
                            {subsCount > 0 && (
                              <button
                                type="button"
                                onClick={(e) => {
                                  e.stopPropagation();
                                  setSubTargetDrugId(hit.drug.id);
                                }}
                                className="px-2 py-1 text-[11px] font-semibold text-[#0F4C81] hover:bg-[#D5E6F6] rounded"
                              >
                                بدائل ({subsCount})
                              </button>
                            )}
                          </td>
                        </tr>
                      );
                    })}
                  </tbody>
                </table>
              </div>
            )}
          </div>
        )}
      </div>

      {/* أخطاء التحقق عند محاولة الحفظ */}
      {validationErrors.length > 0 && (
        <div
          role="alert"
          className="bg-[#FEF2F2] border border-[#F5B7B7] rounded-md px-3.5 py-2.5 text-xs text-[#991B1B] space-y-1"
        >
          <div className="font-bold flex items-center gap-1.5">
            <AlertTriangle className="w-4 h-4 shrink-0" />
            <span>تعذّر حفظ الفاتورة قبل استكمال الضوابط التالية:</span>
          </div>
          <ul className="list-disc pr-5 space-y-0.5">
            {validationErrors.map((err, i) => (
              <li key={i}>{err}</li>
            ))}
          </ul>
        </div>
      )}

      {/* جدول بنود فاتورة المبيعات الدوائية — صف مضغوط بارتفاع سطر واحد */}
      <div className="bg-white border border-[#9BB7D0] rounded overflow-hidden">
        <div className="overflow-x-auto">
          <table className="w-full text-[10.5px] border-collapse min-w-[980px]" data-testid="pharmacy-invoice-table">
            <thead>
              <tr className="bg-[#DCE9F5] text-[#0F3152]">
                <th className="border-b border-l border-[#B2C9DE] px-1 py-1 text-center font-bold w-7">م</th>
                <th className="border-b border-l border-[#B2C9DE] px-1 py-1 text-right font-bold w-[62px]">الرمز</th>
                <th className="border-b border-l border-[#B2C9DE] px-1.5 py-1 text-right font-bold min-w-[200px]">اسم الصنف (الفعالة / التركيز)</th>
                <th className="border-b border-l border-[#B2C9DE] px-1 py-1 text-right font-bold w-[158px]">التشغيلة</th>
                <th className="border-b border-l border-[#B2C9DE] px-1 py-1 text-center font-bold w-[106px]">الانتهاء</th>
                <th className="border-b border-l border-[#B2C9DE] px-1 py-1 text-center font-bold w-[58px]">الوحدة</th>
                <th className="border-b border-l border-[#B2C9DE] px-1 py-1 text-center font-bold w-8">الشد</th>
                <th className="border-b border-l border-[#B2C9DE] px-1 py-1 text-center font-bold w-9">متاح</th>
                <th className="border-b border-l border-[#B2C9DE] px-1 py-1 text-center font-bold w-11">كمية</th>
                <th className="border-b border-l border-[#B2C9DE] px-1 py-1 text-center font-bold w-10">مجاني</th>
                <th className="border-b border-l border-[#B2C9DE] px-1 py-1 text-left font-bold w-[66px]">السعر</th>
                <th className="border-b border-l border-[#B2C9DE] px-1 py-1 text-left font-bold w-[72px]">الإجمالي</th>
                <th className="border-b border-l border-[#B2C9DE] px-1 py-1 text-center font-bold w-10">الرف</th>
                <th className="border-b border-l border-[#B2C9DE] px-1 py-1 text-right font-bold min-w-[115px]">الجرعة / البيان</th>
                <th className="border-b border-[#B2C9DE] px-1 py-1 text-center font-bold w-12">أدوات</th>
              </tr>
            </thead>
            <tbody>
              {draft.lines.length === 0 ? (
                <tr>
                  <td colSpan={15} className="px-4 py-8 text-center text-[#54708A] bg-[#FAFCFE]">
                    <div className="max-w-md mx-auto space-y-0.5">
                      <div className="text-xs font-bold text-[#0F4C81]">
                        الفاتورة فارغة — لا تُعرض الأصناف إلا بالبحث أو الباركود
                      </div>
                      <p className="text-[11px] leading-snug">
                        امسح باركود العلبة أو الشريط، أو ابحث بالاسم التجاري أو المادة الفعالة أو التشغيلة أعلاه لإدراج الدواء تلقائياً بأقرب صلاحية صالحة.
                      </p>
                    </div>
                  </td>
                </tr>
              ) : (
                draft.lines.map((line, index) => {
                  const drug = drugs.find((d) => d.id === line.drugId);
                  if (!drug) return null;
                  const drugBatches = sortBatchesFEFO(
                    batches.filter((b) => b.drugId === drug.id && b.baseUnitsQty > 0)
                  );
                  const selectedBatch = batches.find((b) => b.id === line.batchId);
                  const availInUnit = selectedBatch
                    ? fromBaseUnits(drug, selectedBatch.baseUnitsQty, line.unit)
                    : 0;
                  const expStatus = classifyExpiry(line.expiryDate);
                  const packFactor = packFactorForUnit(drug, line.unit);
                  const lineTotal = line.qty * line.unitPrice;
                  const hasSubs = findScientificSubstitutes(drugs, drug.id).length > 0;
                  const shortExpLabel =
                    expStatus === 'expired'
                      ? 'منتهي'
                      : expStatus === 'critical_30'
                        ? 'حرج'
                        : expStatus === 'soon_90'
                          ? 'قريب'
                          : '';

                  return (
                    <tr
                      key={line.lineId}
                      onClick={() => setActiveLineId(line.lineId)}
                      data-active-row={activeLineId === line.lineId ? 'true' : 'false'}
                      className={`h-[26px] border-b border-[#D5E1EC] transition-colors ${
                        activeLineId === line.lineId
                          ? 'bg-[#E3F0FC]'
                          : expStatus === 'expired'
                            ? 'bg-[#FEF2F2]'
                            : expStatus === 'critical_30'
                              ? 'bg-[#FFFBEB]'
                              : index % 2 === 1
                                ? 'bg-[#F8FBFE]'
                                : 'bg-white'
                      }`}
                    >
                      <td className="border-l border-[#D5E1EC] px-1 py-0.5 text-center tabular-nums font-semibold text-[#3B5978]">
                        {index + 1}
                      </td>
                      <td className="border-l border-[#D5E1EC] px-1 py-0.5 tabular-nums font-semibold text-[#0F4C81] whitespace-nowrap">
                        {drug.code}
                      </td>
                      <td
                        className="border-l border-[#D5E1EC] px-1.5 py-0.5 whitespace-nowrap max-w-[260px] truncate"
                        title={`${drug.tradeName} — ${drug.scientificName} · ${drug.strength}${drug.controlLevel !== 'otc' ? ` · ${controlLabelAr(drug.controlLevel)}` : ''}`}
                      >
                        <span className="font-bold text-[#0F1E2E]">{drug.tradeName}</span>
                        <span className="text-[10px] text-[#55708A] mr-1">
                          {drug.scientificName} · {drug.strength}
                          {drug.controlLevel !== 'otc' ? ` · ${controlLabelAr(drug.controlLevel)}` : ''}
                        </span>
                      </td>
                      <td className="border-l border-[#D5E1EC] px-1 py-0.5">
                        <select
                          aria-label={`تشغيلة ${drug.tradeName}`}
                          value={line.batchId}
                          disabled={isViewingSaved}
                          onChange={(e) => updateLine(line.lineId, { batchId: e.target.value })}
                          className="w-full h-[21px] px-1 bg-white border border-[#C3D4E4] rounded-sm text-[10px] tabular-nums focus:outline-none focus:border-[#0F4C81]"
                        >
                          {drugBatches.map((b) => (
                            <option
                              key={b.id}
                              value={b.id}
                              disabled={
                                draft.invoiceType !== 'return' &&
                                (b.quarantined || classifyExpiry(b.expiryDate) === 'expired')
                              }
                            >
                              {b.batchNo} ({b.expiryDate})
                            </option>
                          ))}
                        </select>
                      </td>
                      <td
                        className={`border-l border-[#D5E1EC] px-1 py-0.5 text-center tabular-nums font-semibold whitespace-nowrap ${
                          expStatus === 'expired'
                            ? 'text-[#B91C1C]'
                            : expStatus === 'critical_30' || expStatus === 'soon_90'
                              ? 'text-[#B45309]'
                              : 'text-[#0E7C6B]'
                        }`}
                        title={expiryStatusLabelAr(expStatus)}
                      >
                        <span>{line.expiryDate}</span>
                        {shortExpLabel && (
                          <span className="mr-1 text-[9.5px] font-bold">({shortExpLabel})</span>
                        )}
                      </td>
                      <td className="border-l border-[#D5E1EC] px-0.5 py-0.5">
                        <select
                          aria-label={`وحدة ${drug.tradeName}`}
                          value={line.unit}
                          disabled={isViewingSaved}
                          onChange={(e) =>
                            updateLine(line.lineId, { unit: e.target.value as DrugUnitKind })
                          }
                          className="w-full h-[21px] px-0.5 bg-white border border-[#C3D4E4] rounded-sm text-[10.5px] font-semibold focus:outline-none focus:border-[#0F4C81]"
                        >
                          <option value="box">علبة</option>
                          {drug.stripsPerBox > 1 && <option value="strip">شريط</option>}
                          {drug.unitsPerStrip > 1 && <option value="unit">حبة</option>}
                        </select>
                      </td>
                      <td className="border-l border-[#D5E1EC] px-1 py-0.5 text-center tabular-nums text-[#335270]">
                        {packFactor}
                      </td>
                      <td className="border-l border-[#D5E1EC] px-1 py-0.5 text-center tabular-nums font-semibold text-[#0F4C81]">
                        {availInUnit}
                      </td>
                      <td className="border-l border-[#D5E1EC] px-0.5 py-0.5">
                        <input
                          type="number"
                          min={0}
                          step={1}
                          aria-label={`كمية ${drug.tradeName}`}
                          value={line.qty}
                          disabled={isViewingSaved}
                          onChange={(e) =>
                            updateLine(line.lineId, { qty: Math.max(0, Number(e.target.value) || 0) })
                          }
                          className="w-full h-[21px] px-0.5 bg-white border border-[#9BB7D0] rounded-sm text-[10.5px] tabular-nums font-bold text-center focus:outline-none focus:border-[#0F4C81]"
                        />
                      </td>
                      <td className="border-l border-[#D5E1EC] px-0.5 py-0.5">
                        <input
                          type="number"
                          min={0}
                          step={1}
                          aria-label={`كمية مجانية ${drug.tradeName}`}
                          value={line.bonusQty}
                          disabled={isViewingSaved}
                          onChange={(e) =>
                            updateLine(line.lineId, {
                              bonusQty: Math.max(0, Number(e.target.value) || 0),
                            })
                          }
                          className="w-full h-[21px] px-0.5 bg-white border border-[#C3D4E4] rounded-sm text-[10.5px] tabular-nums text-center focus:outline-none focus:border-[#0F4C81]"
                        />
                      </td>
                      <td className="border-l border-[#D5E1EC] px-0.5 py-0.5">
                        <input
                          type="number"
                          min={0}
                          step="0.01"
                          aria-label={`سعر ${drug.tradeName}`}
                          value={line.unitPrice}
                          disabled={isViewingSaved || lockPrices}
                          title={lockPrices ? 'تعديل السعر مقفل في وضع الصيدلي' : undefined}
                          onChange={(e) =>
                            updateLine(line.lineId, {
                              unitPrice: Math.max(0, Number(e.target.value) || 0),
                            })
                          }
                          className="w-full h-[21px] px-1 bg-white disabled:bg-[#F2F6FA] border border-[#C3D4E4] rounded-sm text-[10.5px] tabular-nums text-left focus:outline-none focus:border-[#0F4C81]"
                        />
                      </td>
                      <td className="border-l border-[#D5E1EC] px-1 py-0.5 tabular-nums font-bold text-left text-[#0F1E2E] whitespace-nowrap">
                        {formatMoney(lineTotal)}
                      </td>
                      <td className="border-l border-[#D5E1EC] px-1 py-0.5 text-center tabular-nums text-[#335270] whitespace-nowrap">
                        {drug.shelfLocation}
                      </td>
                      <td className="border-l border-[#D5E1EC] px-0.5 py-0.5">
                        <input
                          type="text"
                          aria-label={`ملاحظة وجرعة ${drug.tradeName}`}
                          value={line.note}
                          disabled={isViewingSaved}
                          onChange={(e) => updateLine(line.lineId, { note: e.target.value })}
                          className="w-full h-[21px] px-1 bg-white border border-[#D5E1EC] rounded-sm text-[10px] focus:outline-none focus:border-[#0F4C81]"
                        />
                      </td>
                      <td className="px-0.5 py-0.5 text-center whitespace-nowrap">
                        <div className="inline-flex items-center gap-0.5">
                          {hasSubs && (
                            <button
                              type="button"
                              onClick={() => setSubTargetDrugId(drug.id)}
                              title="البدائل العلمية (F4)"
                              aria-label={`بدائل ${drug.tradeName}`}
                              className="p-0.5 text-[#0F4C81] hover:bg-[#DCE9F5] rounded"
                            >
                              <ArrowLeftRight className="w-3 h-3" />
                            </button>
                          )}
                          <button
                            type="button"
                            disabled={isViewingSaved}
                            onClick={() => removeLine(line.lineId)}
                            title="حذف السطر"
                            aria-label={`حذف ${drug.tradeName}`}
                            className="p-0.5 text-[#B91C1C] hover:bg-[#FEE2E2] disabled:opacity-40 rounded"
                          >
                            <Trash2 className="w-3 h-3" />
                          </button>
                        </div>
                      </td>
                    </tr>
                  );
                })
              )}
            </tbody>
          </table>
        </div>
      </div>

      {/* لوحة الإجماليات والبيان السفلية المضغوطة */}
      <div className="bg-[#EEF4FA] border border-[#B8CDE0] rounded px-2.5 py-1.5 grid grid-cols-1 lg:grid-cols-[1fr_320px] gap-3 text-[11px]">
        <div className="grid grid-cols-1 sm:grid-cols-2 gap-x-3 gap-y-1 content-start">
          <label className="sm:col-span-2 grid grid-cols-[72px_1fr] items-center gap-1.5">
            <span className="font-semibold text-[#2A4763]">البيان</span>
            <input
              type="text"
              value={draft.statement}
              disabled={isViewingSaved}
              onChange={(e) => setDraft({ ...draft, statement: e.target.value })}
              className="h-6 px-1.5 bg-white border border-[#B8CDE0] rounded-sm text-[11px] focus:outline-none focus:border-[#0F4C81]"
            />
          </label>
          <label className="grid grid-cols-[72px_1fr] items-center gap-1.5">
            <span className="font-semibold text-[#2A4763]">الصيدلي</span>
            <input
              type="text"
              value={draft.pharmacistName}
              disabled={isViewingSaved}
              onChange={(e) => setDraft({ ...draft, pharmacistName: e.target.value })}
              className="h-6 px-1.5 bg-white border border-[#B8CDE0] rounded-sm text-[11px] focus:outline-none focus:border-[#0F4C81]"
            />
          </label>
          <label className="grid grid-cols-[72px_1fr] items-center gap-1.5">
            <span className="font-semibold text-[#2A4763]">المرجع</span>
            <input
              type="text"
              value={draft.referenceNo}
              disabled={isViewingSaved}
              onChange={(e) => setDraft({ ...draft, referenceNo: e.target.value })}
              className="h-6 px-1.5 bg-white border border-[#B8CDE0] rounded-sm text-[11px] tabular-nums focus:outline-none focus:border-[#0F4C81]"
            />
          </label>
          {draft.paymentMethod === 'مختلط' && (
            <div className="sm:col-span-2 flex flex-wrap items-center gap-2 bg-white border border-[#C6D8E8] rounded-sm px-2 py-1">
              <span className="font-bold text-[#0F4C81]">توزيع الدفع:</span>
              <label className="inline-flex items-center gap-1">
                <span>نقد</span>
                <input
                  type="number"
                  min={0}
                  value={draft.paymentSplit?.cash ?? 0}
                  disabled={isViewingSaved}
                  onChange={(e) =>
                    setDraft((prev) => ({
                      ...prev,
                      paymentSplit: {
                        cash: Math.max(0, Number(e.target.value) || 0),
                        transfer: prev.paymentSplit?.transfer ?? 0,
                        credit: prev.paymentSplit?.credit ?? 0,
                      },
                    }))
                  }
                  className="w-20 h-5 px-1 border border-[#9BB7D0] rounded-sm tabular-nums text-left"
                />
              </label>
              <label className="inline-flex items-center gap-1">
                <span>تحويل</span>
                <input
                  type="number"
                  min={0}
                  value={draft.paymentSplit?.transfer ?? 0}
                  disabled={isViewingSaved}
                  onChange={(e) =>
                    setDraft((prev) => ({
                      ...prev,
                      paymentSplit: {
                        cash: prev.paymentSplit?.cash ?? 0,
                        transfer: Math.max(0, Number(e.target.value) || 0),
                        credit: prev.paymentSplit?.credit ?? 0,
                      },
                    }))
                  }
                  className="w-20 h-5 px-1 border border-[#9BB7D0] rounded-sm tabular-nums text-left"
                />
              </label>
              <label className="inline-flex items-center gap-1">
                <span>آجل</span>
                <input
                  type="number"
                  min={0}
                  value={draft.paymentSplit?.credit ?? 0}
                  disabled={isViewingSaved}
                  onChange={(e) =>
                    setDraft((prev) => ({
                      ...prev,
                      paymentSplit: {
                        cash: prev.paymentSplit?.cash ?? 0,
                        transfer: prev.paymentSplit?.transfer ?? 0,
                        credit: Math.max(0, Number(e.target.value) || 0),
                      },
                    }))
                  }
                  className="w-20 h-5 px-1 border border-[#9BB7D0] rounded-sm tabular-nums text-left"
                />
              </label>
            </div>
          )}
          <div className="sm:col-span-2 flex flex-wrap items-center gap-x-4 gap-y-0.5 text-[10.5px] text-[#3B5978] tabular-nums">
            <span>عدد الأصناف: <strong>{totals.lineCount}</strong></span>
            <span>المجانية: <strong>{totals.totalBonusUnits}</strong></span>
            {draft.linkedInvoiceNo && <span>مرتبطة بـ: <strong>{draft.linkedInvoiceNo}</strong></span>}
            {draft.prescriptionNo && <span>الوصفة: <strong>{draft.prescriptionNo}</strong></span>}
          </div>
        </div>

        <div className="space-y-1 border-t lg:border-t-0 lg:border-r border-[#B8CDE0] pt-1.5 lg:pt-0 lg:pr-3">
          <div className="flex items-center justify-between">
            <span className="font-semibold text-[#2A4763]">الإجمالي</span>
            <span className="w-28 h-6 px-1.5 flex items-center justify-end bg-white border border-[#B8CDE0] rounded-sm tabular-nums font-bold">
              {formatMoney(totals.subtotal)}
            </span>
          </div>
          <div className="flex items-center justify-between gap-2">
            <span className="font-semibold text-[#2A4763]">الخصم / %</span>
            <div className="flex items-center gap-1">
              <input
                type="number"
                min={0}
                max={100}
                step="0.1"
                aria-label="نسبة الخصم"
                value={draft.discountPercent}
                disabled={isViewingSaved}
                onChange={(e) =>
                  setDraft({
                    ...draft,
                    discountPercent: Math.min(100, Math.max(0, Number(e.target.value) || 0)),
                  })
                }
                className="w-12 h-6 px-1 bg-white border border-[#B8CDE0] rounded-sm text-[11px] tabular-nums text-left focus:outline-none focus:border-[#0F4C81]"
              />
              <input
                type="number"
                min={0}
                step="0.01"
                aria-label="قيمة الخصم"
                value={totals.discountAmount}
                disabled={isViewingSaved}
                onChange={(e) =>
                  setDraft({
                    ...draft,
                    discountPercent: discountPercentFromAmount(
                      totals.subtotal,
                      Number(e.target.value) || 0
                    ),
                  })
                }
                className="w-20 h-6 px-1 bg-white border border-[#B8CDE0] rounded-sm text-[11px] tabular-nums text-left focus:outline-none focus:border-[#0F4C81]"
              />
            </div>
          </div>
          <div className="flex items-center justify-between">
            <span className="font-semibold text-[#2A4763]">أعباء إضافية</span>
            <input
              type="number"
              min={0}
              step="0.01"
              aria-label="الأعباء"
              value={draft.extraFees}
              disabled={isViewingSaved}
              onChange={(e) =>
                setDraft({ ...draft, extraFees: Math.max(0, Number(e.target.value) || 0) })
              }
              className="w-28 h-6 px-1.5 bg-white border border-[#B8CDE0] rounded-sm text-[11px] tabular-nums text-left focus:outline-none focus:border-[#0F4C81]"
            />
          </div>
          {draft.invoiceType === 'insurance' && (
            <div className="flex items-center justify-between text-[#0F4C81]">
              <span className="font-semibold">تحمّل التأمين ({draft.insurancePercent}%)</span>
              <span className="w-28 h-6 px-1.5 flex items-center justify-end bg-[#E3EFFA] border border-[#9BB7D0] rounded-sm tabular-nums font-bold">
                {formatMoney(totals.insuranceShare)}
              </span>
            </div>
          )}
          <div className="flex items-center justify-between pt-0.5">
            <span className="font-bold text-xs text-[#0F3152]">
              {draft.invoiceType === 'insurance' ? 'الصافي على المريض' : 'الصافي المستحق'}
            </span>
            <span
              data-testid="pharmacy-net-total"
              className="w-28 h-7 px-2 flex items-center justify-end bg-[#0F4C81] text-white rounded-sm tabular-nums font-bold text-xs"
            >
              {formatMoney(totals.patientPayable)}
            </span>
          </div>
        </div>
      </div>

      {/* شريط التدقيق السفلي المضغوط */}
      <div className="bg-[#DCE9F5] border border-[#B2C9DE] rounded px-2.5 py-1 flex flex-wrap items-center justify-between gap-x-4 gap-y-0.5 text-[10px] text-[#2A4763] tabular-nums">
        <span>مدخل السجل: <strong>{draft.pharmacistName}</strong></span>
        <span>الجهاز: <strong>{draft.enteredDevice}</strong></span>
        <span>الإدخال: <strong>{draft.enteredAt}</strong></span>
        <span>آخر تعديل: <strong>{draft.updatedAt}</strong></span>
        <span>الطباعة: <strong>{draft.printCount}</strong></span>
      </div>

      {/* نافذة البدائل العلمية */}
      {subTargetDrug && (
        <div
          className="fixed inset-0 z-50 bg-slate-900/50 flex items-center justify-center p-4"
          onClick={() => setSubTargetDrugId(null)}
        >
          <div
            className="bg-white border border-[#9BB7D0] rounded-md shadow-2xl max-w-2xl w-full overflow-hidden"
            onClick={(e) => e.stopPropagation()}
          >
            <div className="bg-[#DCE9F5] border-b border-[#B2C9DE] px-4 py-2.5 flex items-center justify-between">
              <div>
                <h3 className="text-sm font-bold text-[#0F3152]">
                  البدائل العلمية للدواء: {subTargetDrug.tradeName}
                </h3>
                <p className="text-[11px] text-[#3B5978]">
                  المادة الفعالة المشتركة: {subTargetDrug.scientificName} · {subTargetDrug.strength}
                </p>
              </div>
              <button
                type="button"
                aria-label="إغلاق البدائل العلمية"
                onClick={() => setSubTargetDrugId(null)}
                className="p-1 text-[#3B5978] hover:text-[#0F1E2E]"
              >
                <X className="w-4 h-4" />
              </button>
            </div>
            <div className="p-4 overflow-x-auto">
              {substitutes.length === 0 ? (
                <p className="text-xs text-[#54708A] text-center py-6">
                  لا توجد بدائل علمية مسجلة بنفس المادة الفعالة.
                </p>
              ) : (
                <table className="w-full text-xs border-collapse">
                  <thead className="bg-[#EEF4FA] text-[#0F3152]">
                    <tr>
                      <th className="border border-[#B8CDE0] px-2.5 py-2 text-right font-bold">الاسم التجاري</th>
                      <th className="border border-[#B8CDE0] px-2.5 py-2 text-right font-bold">الشركة</th>
                      <th className="border border-[#B8CDE0] px-2.5 py-2 text-right font-bold">المتاح</th>
                      <th className="border border-[#B8CDE0] px-2.5 py-2 text-right font-bold">أقرب صلاحية</th>
                      <th className="border border-[#B8CDE0] px-2.5 py-2 text-left font-bold">سعر العلبة</th>
                      <th className="border border-[#B8CDE0] px-2.5 py-2 text-center font-bold">إضافة</th>
                    </tr>
                  </thead>
                  <tbody>
                    {substitutes.map((s) => {
                      const fefo = pickFefoBatchForSale(batches, s.id);
                      const avail = sellableBaseUnits(batches, s.id);
                      return (
                        <tr key={s.id} className="hover:bg-[#F4F8FC]">
                          <td className="border border-[#D5E1EC] px-2.5 py-2 font-bold">{s.tradeName}</td>
                          <td className="border border-[#D5E1EC] px-2.5 py-2">{s.manufacturer}</td>
                          <td className="border border-[#D5E1EC] px-2.5 py-2 tabular-nums">
                            {formatBrokenStock(s, avail)}
                          </td>
                          <td className="border border-[#D5E1EC] px-2.5 py-2 tabular-nums">
                            {fefo ? fefo.expiryDate : 'غير متوفر'}
                          </td>
                          <td className="border border-[#D5E1EC] px-2.5 py-2 tabular-nums text-left font-bold">
                            {formatMoney(s.sellPriceBox)}
                          </td>
                          <td className="border border-[#D5E1EC] px-2 py-1.5 text-center">
                            <button
                              type="button"
                              disabled={!fefo}
                              onClick={() => {
                                addDrugToInvoice(s, 'box', fefo?.id);
                                setSubTargetDrugId(null);
                              }}
                              className="px-2.5 py-1 rounded bg-[#0E7C6B] hover:bg-[#0B6658] disabled:opacity-40 text-white text-[11px] font-bold"
                            >
                              إدراج
                            </button>
                          </td>
                        </tr>
                      );
                    })}
                  </tbody>
                </table>
              )}
            </div>
          </div>
        </div>
      )}

      {/* نافذة الفواتير المعلقة */}
      {showHeldModal && (
        <div
          className="fixed inset-0 z-50 bg-slate-900/50 flex items-center justify-center p-4"
          onClick={() => setShowHeldModal(false)}
        >
          <div
            className="bg-white border border-[#9BB7D0] rounded-md shadow-2xl max-w-xl w-full overflow-hidden"
            onClick={(e) => e.stopPropagation()}
          >
            <div className="bg-[#DCE9F5] border-b border-[#B2C9DE] px-4 py-2.5 flex items-center justify-between">
              <h3 className="text-sm font-bold text-[#0F3152]">الفواتير المعلّقة</h3>
              <button
                type="button"
                aria-label="إغلاق الفواتير المعلقة"
                onClick={() => setShowHeldModal(false)}
                className="p-1 text-[#3B5978] hover:text-[#0F1E2E]"
              >
                <X className="w-4 h-4" />
              </button>
            </div>
            <div className="p-4">
              {heldInvoices.length === 0 ? (
                <p className="text-xs text-[#54708A] text-center py-6">لا توجد فواتير معلّقة حالياً.</p>
              ) : (
                <table className="w-full text-xs border-collapse">
                  <thead className="bg-[#EEF4FA] text-[#0F3152]">
                    <tr>
                      <th className="border border-[#B8CDE0] px-2.5 py-2 text-right font-bold">الرقم</th>
                      <th className="border border-[#B8CDE0] px-2.5 py-2 text-right font-bold">العميل</th>
                      <th className="border border-[#B8CDE0] px-2.5 py-2 text-center font-bold">الأصناف</th>
                      <th className="border border-[#B8CDE0] px-2.5 py-2 text-left font-bold">الصافي</th>
                      <th className="border border-[#B8CDE0] px-2.5 py-2 text-center font-bold">استرجاع</th>
                    </tr>
                  </thead>
                  <tbody>
                    {heldInvoices.map((inv) => {
                      const t = calculateInvoiceTotals(
                        inv.lines,
                        inv.discountPercent,
                        inv.extraFees,
                        inv.invoiceType,
                        inv.insurancePercent
                      );
                      return (
                        <tr key={inv.id} className="hover:bg-[#F4F8FC]">
                          <td className="border border-[#D5E1EC] px-2.5 py-2 tabular-nums font-bold">
                            {inv.invoiceNo}
                          </td>
                          <td className="border border-[#D5E1EC] px-2.5 py-2">{inv.customerName}</td>
                          <td className="border border-[#D5E1EC] px-2.5 py-2 text-center tabular-nums">
                            {inv.lines.length}
                          </td>
                          <td className="border border-[#D5E1EC] px-2.5 py-2 text-left tabular-nums font-bold">
                            {formatMoney(t.patientPayable)}
                          </td>
                          <td className="border border-[#D5E1EC] px-2 py-1.5 text-center">
                            <button
                              type="button"
                              onClick={() => handleRecallHeld(inv)}
                              className="px-2.5 py-1 rounded bg-[#0F4C81] text-white text-[11px] font-bold"
                            >
                              استرجاع
                            </button>
                          </td>
                        </tr>
                      );
                    })}
                  </tbody>
                </table>
              )}
            </div>
          </div>
        </div>
      )}

      {/* معاينة طباعة فاتورة الصيدلية */}
      {printPreviewInv && (() => {
        const previewTotals = calculateInvoiceTotals(
          printPreviewInv.lines,
          printPreviewInv.discountPercent,
          printPreviewInv.extraFees,
          printPreviewInv.invoiceType,
          printPreviewInv.insurancePercent
        );
        return (
        <div
          className="fixed inset-0 z-50 bg-slate-900/50 flex items-center justify-center p-4"
          onClick={() => setPrintPreviewInv(null)}
        >
          <div
            className="bg-white border border-[#9BB7D0] rounded-md shadow-2xl max-w-2xl w-full overflow-hidden"
            onClick={(e) => e.stopPropagation()}
          >
            <div className="bg-[#DCE9F5] border-b border-[#B2C9DE] px-4 py-2.5 flex items-center justify-between gap-2">
              <div className="flex items-center gap-3 flex-wrap">
                <h3 className="text-sm font-bold text-[#0F3152]">
                  {printMode === 'invoice'
                    ? `معاينة طباعة فاتورة ${printPreviewInv.invoiceNo}`
                    : printMode === 'thermal'
                      ? `الإيصال الحراري — فاتورة ${printPreviewInv.invoiceNo}`
                      : `ملصقات — فاتورة ${printPreviewInv.invoiceNo}`}
                </h3>
                <div className="inline-flex rounded border border-[#9BB7D0] overflow-hidden bg-white text-[10.5px]">
                  {[
                    { id: 'invoice', label: 'الفاتورة' },
                    { id: 'thermal', label: 'إيصال حراري' },
                    { id: 'labels', label: 'ملصقات الجرعات' },
                    { id: 'barcode', label: 'ملصقات باركود' },
                  ].map((m, idx) => (
                    <button
                      key={m.id}
                      type="button"
                      onClick={() => setPrintMode(m.id as 'invoice' | 'thermal' | 'labels' | 'barcode')}
                      className={`px-2 py-1 font-bold ${idx > 0 ? 'border-r border-[#9BB7D0]' : ''} ${
                        printMode === m.id
                          ? 'bg-[#0F4C81] text-white'
                          : 'text-[#234361] hover:bg-[#EEF4FA]'
                      }`}
                    >
                      {m.label}
                    </button>
                  ))}
                </div>
              </div>
              <button
                type="button"
                aria-label="إغلاق معاينة الطباعة"
                onClick={() => setPrintPreviewInv(null)}
                className="p-1 text-[#3B5978]"
              >
                <X className="w-4 h-4" />
              </button>
            </div>
            <div className="p-4 space-y-2.5 text-xs max-h-[75vh] overflow-y-auto">
              {printMode === 'thermal' ? (
                <div className="mx-auto w-[300px] border border-dashed border-[#8CA7C0] bg-white p-3 font-mono text-[11px] space-y-1.5">
                  <div className="text-center border-b border-dashed border-[#8CA7C0] pb-1.5">
                    <div className="font-bold text-xs text-[#0F3152]">{currentFacilityName}</div>
                    <div className="text-[10px] text-[#4E6B87]">{printPreviewInv.invoiceNo} · {printPreviewInv.date}</div>
                    <div className="text-[10px] text-[#4E6B87]">الصيدلي: {printPreviewInv.pharmacistName}</div>
                  </div>
                  <div className="space-y-1 border-b border-dashed border-[#8CA7C0] pb-1.5">
                    {printPreviewInv.lines.map((l) => {
                      const d = drugs.find((x) => x.id === l.drugId);
                      return (
                        <div key={l.lineId} className="flex justify-between gap-1 text-[10.5px]">
                          <div className="min-w-0">
                            <div className="font-bold truncate">{d?.tradeName}</div>
                            <div className="text-[9.5px] text-[#54708A]">
                              {l.qty} {unitLabelAr(l.unit)}
                              {l.bonusQty > 0 ? ` (+${l.bonusQty} مجانية)` : ''} × {formatMoney(l.unitPrice)} · {l.expiryDate}
                            </div>
                          </div>
                          <div className="font-bold tabular-nums shrink-0">{formatMoney(l.qty * l.unitPrice)}</div>
                        </div>
                      );
                    })}
                  </div>
                  <div className="space-y-0.5 border-b border-dashed border-[#8CA7C0] pb-1.5 text-[10px] tabular-nums text-[#234361]">
                    <div className="flex justify-between">
                      <span>الإجمالي:</span>
                      <span>{formatMoney(previewTotals.subtotal)}</span>
                    </div>
                    {previewTotals.discountAmount > 0 && (
                      <div className="flex justify-between text-[#0E7C6B]">
                        <span>الخصم ({printPreviewInv.discountPercent}%):</span>
                        <span>-{formatMoney(previewTotals.discountAmount)}</span>
                      </div>
                    )}
                    {previewTotals.extraFees > 0 && (
                      <div className="flex justify-between">
                        <span>أعباء إضافية:</span>
                        <span>{formatMoney(previewTotals.extraFees)}</span>
                      </div>
                    )}
                    {printPreviewInv.invoiceType === 'insurance' && (
                      <div className="flex justify-between text-[#0F4C81]">
                        <span>تحمّل التأمين ({printPreviewInv.insurancePercent}%):</span>
                        <span>-{formatMoney(previewTotals.insuranceShare)}</span>
                      </div>
                    )}
                  </div>
                  <div className="flex justify-between text-xs font-bold text-[#0F3152] tabular-nums">
                    <span>الصافي المستحق:</span>
                    <span>{formatMoney(previewTotals.patientPayable)} {printPreviewInv.currency}</span>
                  </div>
                  <div className="text-center text-[10px] text-[#54708A] pt-1">
                    نتمنى لكم تمام الصحة والعافية
                  </div>
                </div>
              ) : printMode === 'barcode' ? (
                <div className="space-y-2">
                  <div className="grid grid-cols-2 sm:grid-cols-3 gap-2">
                    {printPreviewInv.lines.map((l) => {
                      const d = drugs.find((x) => x.id === l.drugId);
                      const code = d?.barcodeBox || d?.code || '6281001001';
                      return (
                        <div key={l.lineId} className="border border-dashed border-[#0F4C81] rounded p-2 text-center bg-white space-y-1">
                          <div className="text-[9.5px] font-bold text-[#0F4C81] truncate">{currentFacilityName}</div>
                          <div className="text-[11px] font-bold text-[#0F1E2E] truncate">{d?.tradeName}</div>
                          <div className="h-7 mx-auto w-32 flex items-stretch justify-center gap-[1.5px] py-0.5 overflow-hidden">
                            {code.split('').map((ch, idx) => {
                              const charCode = ch.charCodeAt(0);
                              const barWidth = ((charCode % 3) * 0.75 + 1.25).toFixed(2);
                              return (
                                <span
                                  key={idx}
                                  className="bg-[#0F1E2E] block shrink-0"
                                  style={{ width: `${barWidth}px` }}
                                />
                              );
                            })}
                          </div>
                          <div className="text-[9.5px] font-mono tabular-nums text-[#335270]">{code}</div>
                          <div className="flex items-center justify-between text-[10px] font-bold tabular-nums border-t border-[#E1EAF3] pt-0.5">
                            <span>{formatMoney(l.unitPrice)}</span>
                            <span className="text-[#54708A]">{l.expiryDate}</span>
                          </div>
                        </div>
                      );
                    })}
                  </div>
                  <p className="text-[10px] text-[#54708A] text-center">
                    تنبيه: الطباعة الحالية تخطيطية إرشادية وتتطلب ترميز Code128/EAN13 للمسح الضوئي.
                  </p>
                </div>
              ) : printMode === 'labels' ? (
                <div className="grid grid-cols-1 sm:grid-cols-2 gap-2.5">
                  {printPreviewInv.lines.map((l) => {
                    const d = drugs.find((x) => x.id === l.drugId);
                    return (
                      <div
                        key={l.lineId}
                        className="border-2 border-dashed border-[#0F4C81] rounded p-2.5 bg-[#FAFCFE] space-y-1"
                      >
                        <div className="flex items-center justify-between border-b border-[#CBD8E6] pb-1">
                          <strong className="text-[#0F3152] text-[11px]">{currentFacilityName}</strong>
                          <span className="text-[10px] tabular-nums text-[#4E6B87]">{printPreviewInv.date}</span>
                        </div>
                        <div className="text-xs font-bold text-[#0F1E2E]">
                          {d?.tradeName} <span className="text-[10.5px] font-semibold text-[#3B5978]">({d?.strength})</span>
                        </div>
                        <div className="text-[11px] font-bold text-[#0E7C6B] bg-[#EAF6F3] px-2 py-0.5 rounded">
                          الجرعة: {l.note || 'حسب إرشادات الطبيب'}
                        </div>
                        <div className="flex items-center justify-between text-[10px] text-[#3B5978] tabular-nums">
                          <span>المريض: {printPreviewInv.customerName}</span>
                          <span>الانتهاء: {l.expiryDate}</span>
                        </div>
                        <div className="text-[9.5px] text-[#647E97] tabular-nums">
                          تشغيلة: {l.batchNo} · الكمية: {l.qty} {unitLabelAr(l.unit)}
                        </div>
                      </div>
                    );
                  })}
                </div>
              ) : (
                <>
                  <div className="flex items-start justify-between border-b border-[#CBD8E6] pb-3">
                    <div>
                      <div className="text-base font-bold text-[#0F3152]">{currentFacilityName}</div>
                      <div className="text-[#4E6B87]">
                        {printPreviewInv.branchName} · الصيدلي: {printPreviewInv.pharmacistName}
                      </div>
                    </div>
                    <div className="text-left tabular-nums">
                      <div className="font-bold">{printPreviewInv.invoiceNo}</div>
                      <div className="text-[#4E6B87]">{printPreviewInv.date}</div>
                    </div>
                  </div>
                  <div className="flex flex-wrap justify-between gap-2 text-[#234361]">
                    <span>العميل: <strong>{printPreviewInv.customerName}</strong></span>
                    <span>نوع الفاتورة: <strong>{invoiceTypeLabelAr(printPreviewInv.invoiceType)}</strong></span>
                    {printPreviewInv.prescriptionNo && (
                      <span>الوصفة: <strong>{printPreviewInv.prescriptionNo}</strong></span>
                    )}
                  </div>
                  <table className="w-full text-xs border-collapse">
                    <thead className="bg-[#EEF4FA]">
                      <tr>
                        <th className="border border-[#B8CDE0] px-2 py-1.5 text-right">الدواء / الجرعة</th>
                        <th className="border border-[#B8CDE0] px-2 py-1.5 text-center">التشغيلة</th>
                        <th className="border border-[#B8CDE0] px-2 py-1.5 text-center">الصلاحية</th>
                        <th className="border border-[#B8CDE0] px-2 py-1.5 text-center">الوحدة والكمية</th>
                        <th className="border border-[#B8CDE0] px-2 py-1.5 text-left">الإجمالي</th>
                      </tr>
                    </thead>
                    <tbody>
                      {printPreviewInv.lines.map((l) => {
                        const d = drugs.find((x) => x.id === l.drugId);
                        return (
                          <tr key={l.lineId}>
                            <td className="border border-[#D5E1EC] px-2 py-1.5">
                              <div className="font-bold">{d?.tradeName}</div>
                              {l.note && <div className="text-[11px] text-[#4E6B87]">{l.note}</div>}
                            </td>
                            <td className="border border-[#D5E1EC] px-2 py-1.5 text-center tabular-nums">
                              {l.batchNo}
                            </td>
                            <td className="border border-[#D5E1EC] px-2 py-1.5 text-center tabular-nums">
                              {l.expiryDate}
                            </td>
                            <td className="border border-[#D5E1EC] px-2 py-1.5 text-center tabular-nums">
                              {l.qty} {unitLabelAr(l.unit)}
                              {l.bonusQty > 0 ? ` (+${l.bonusQty} مجانية)` : ''}
                            </td>
                            <td className="border border-[#D5E1EC] px-2 py-1.5 text-left tabular-nums font-bold">
                              {formatMoney(l.qty * l.unitPrice)}
                            </td>
                          </tr>
                        );
                      })}
                    </tbody>
                  </table>
                  <div className="flex justify-end pt-2">
                    <div className="w-64 space-y-1 tabular-nums">
                      <div className="flex justify-between">
                        <span>الإجمالي</span>
                        <strong>{formatMoney(previewTotals.subtotal)}</strong>
                      </div>
                      {previewTotals.discountAmount > 0 && (
                        <div className="flex justify-between">
                          <span>الخصم</span>
                          <strong>{formatMoney(previewTotals.discountAmount)}</strong>
                        </div>
                      )}
                      {previewTotals.extraFees > 0 && (
                        <div className="flex justify-between">
                          <span>أعباء إضافية</span>
                          <strong>{formatMoney(previewTotals.extraFees)}</strong>
                        </div>
                      )}
                      {printPreviewInv.invoiceType === 'insurance' && (
                        <div className="flex justify-between text-[#0F4C81]">
                          <span>تحمّل التأمين</span>
                          <strong>{formatMoney(previewTotals.insuranceShare)}</strong>
                        </div>
                      )}
                      <div className="flex justify-between border-t border-[#9BB7D0] pt-1 text-sm font-bold text-[#0F3152]">
                        <span>الصافي المستحق</span>
                        <span>{formatMoney(previewTotals.patientPayable)} {printPreviewInv.currency}</span>
                      </div>
                    </div>
                  </div>
                </>
              )}
              <div className="flex justify-end gap-2 pt-3 border-t border-[#DCE6F0]">
                <button
                  type="button"
                  onClick={() => {
                    if (invoices.some((i) => i.id === printPreviewInv.id)) {
                      onPrintInvoice(printPreviewInv.id);
                      setPrintPreviewInv((prev) =>
                        prev ? { ...prev, printCount: prev.printCount + 1 } : prev
                      );
                      if (draft.id === printPreviewInv.id) {
                        setDraft((prev) => ({ ...prev, printCount: prev.printCount + 1 }));
                      }
                    }
                    window.print();
                  }}
                  className="px-4 py-1.5 rounded bg-[#0F4C81] text-white font-bold"
                >
                  {printMode === 'invoice'
                    ? 'طباعة الفاتورة الآن'
                    : printMode === 'thermal'
                      ? 'طباعة الإيصال الحراري'
                      : 'طباعة الملصقات الآن'}
                </button>
                <button
                  type="button"
                  onClick={() => setPrintPreviewInv(null)}
                  className="px-4 py-1.5 rounded border border-[#B2C9DE] text-[#234361] font-semibold"
                >
                  إغلاق
                </button>
              </div>
            </div>
          </div>
        </div>
        );
      })()}

      {/* نافذة الاسترجاع المرتبط بفاتورة سابقة */}
      {showReturnPicker && (
        <div
          className="fixed inset-0 z-50 bg-slate-900/50 flex items-center justify-center p-4"
          onClick={() => setShowReturnPicker(false)}
        >
          <div
            className="bg-white border border-[#9BB7D0] rounded shadow-2xl max-w-2xl w-full overflow-hidden"
            onClick={(e) => e.stopPropagation()}
          >
            <div className="bg-[#DCE9F5] border-b border-[#B2C9DE] px-3 py-2 flex items-center justify-between">
              <h3 className="text-xs font-bold text-[#0F3152]">
                استرجاع أصناف من فاتورة بيع سابقة
              </h3>
              <button
                type="button"
                aria-label="إغلاق الاسترجاع"
                onClick={() => setShowReturnPicker(false)}
                className="p-0.5 text-[#3B5978]"
              >
                <X className="w-4 h-4" />
              </button>
            </div>
            <div className="p-3 space-y-2 text-[11px]">
              <input
                type="text"
                value={returnSearch}
                onChange={(e) => setReturnSearch(e.target.value)}
                placeholder="ابحث برقم الفاتورة أو اسم العميل أو التاريخ..."
                className="w-full h-7 px-2 bg-white border border-[#9BB7D0] rounded-sm text-[11px]"
              />
              <div className="max-h-72 overflow-y-auto border border-[#C6D8E8] rounded">
                <table className="w-full text-[11px] border-collapse">
                  <thead className="bg-[#EEF4FA] text-[#0F3152] sticky top-0">
                    <tr>
                      <th className="border-b border-l border-[#C6D8E8] px-2 py-1 text-center">الفاتورة</th>
                      <th className="border-b border-l border-[#C6D8E8] px-2 py-1 text-center">التاريخ</th>
                      <th className="border-b border-l border-[#C6D8E8] px-2 py-1 text-right">العميل</th>
                      <th className="border-b border-l border-[#C6D8E8] px-2 py-1 text-center">البنود</th>
                      <th className="border-b border-l border-[#C6D8E8] px-2 py-1 text-left">الصافي</th>
                      <th className="border-b border-[#C6D8E8] px-2 py-1 text-center">اختيار</th>
                    </tr>
                  </thead>
                  <tbody>
                    {returnableInvoices.length === 0 ? (
                      <tr>
                        <td colSpan={6} className="py-5 text-center text-[#54708A]">
                          لا توجد فواتير بيع سابقة مطابقة.
                        </td>
                      </tr>
                    ) : (
                      returnableInvoices.map((inv) => {
                        const t = calculateInvoiceTotals(
                          inv.lines,
                          inv.discountPercent,
                          inv.extraFees,
                          inv.invoiceType,
                          inv.insurancePercent
                        );
                        return (
                          <tr key={inv.id} className="border-b border-[#E5ECF4] hover:bg-[#F4F8FC]">
                            <td className="border-l border-[#E5ECF4] px-2 py-1 text-center tabular-nums font-bold text-[#0F4C81]">{inv.invoiceNo}</td>
                            <td className="border-l border-[#E5ECF4] px-2 py-1 text-center tabular-nums">{inv.date}</td>
                            <td className="border-l border-[#E5ECF4] px-2 py-1">{inv.customerName}</td>
                            <td className="border-l border-[#E5ECF4] px-2 py-1 text-center tabular-nums">{inv.lines.length}</td>
                            <td className="border-l border-[#E5ECF4] px-2 py-1 text-left tabular-nums font-bold">{formatMoney(t.patientPayable)}</td>
                            <td className="px-2 py-1 text-center">
                              <button
                                type="button"
                                onClick={() => handleLoadReturnFromInvoice(inv)}
                                className="px-2 py-0.5 rounded bg-[#991B1B] hover:bg-[#7F1D1D] text-white text-[10px] font-bold"
                              >
                                تحميل للاسترجاع
                              </button>
                            </td>
                          </tr>
                        );
                      })
                    )}
                  </tbody>
                </table>
              </div>
            </div>
          </div>
        </div>
      )}
    </div>
  );
};
