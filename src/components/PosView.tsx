import React, { useState, useMemo } from 'react';
import {
  Search,
  ShoppingCart,
  Plus,
  Minus,
  Trash2,
  Check,
  CreditCard,
  Banknote,
  Package,
  Printer,
  MessageCircle,
  Copy,
  Barcode,
  LayoutGrid,
  List,
  Sparkles,
  User as UserIcon,
  Tag,
  Percent,
  Coins,
  ChevronDown,
  RotateCcw,
} from 'lucide-react';
import { Item, Account } from '../types';
import { api } from '../api';
import { usePermissions } from '../hooks/usePermissions';

interface PosViewProps {
  items: Item[];
  accounts: Account[];
  businessName?: string;
  onRefreshItems: () => void;
  onShowToast: (msg: string, type?: 'success' | 'error' | 'info') => void;
}

interface CartItem {
  item: Item;
  quantity: number;
  unitPrice: number;
}

type PaymentMethod = 'cash' | 'card' | 'credit' | 'split';
type ViewMode = 'grid' | 'compact';

export const PosView: React.FC<PosViewProps> = ({
  items,
  accounts,
  businessName = 'سجل المبيعات والديون',
  onRefreshItems,
  onShowToast,
}) => {
  const [search, setSearch] = useState('');
  const [selectedCategory, setSelectedCategory] = useState<string>('all');
  const [cart, setCart] = useState<CartItem[]>([]);
  const [discount, setDiscount] = useState<number>(0);
  const [discountType, setDiscountType] = useState<'fixed' | 'percent'>('fixed');
  const [discountPercent, setDiscountPercent] = useState<number>(0);
  const [selectedAccountId, setSelectedAccountId] = useState<string>('');
  const [paymentMethod, setPaymentMethod] = useState<PaymentMethod>('cash');
  const [receivedAmount, setReceivedAmount] = useState<string>('');
  const [orderNote, setOrderNote] = useState('');
  const [viewMode, setViewMode] = useState<ViewMode>('grid');
  const [isCheckingOut, setIsCheckingOut] = useState(false);
  const [lastReceipt, setLastReceipt] = useState<any | null>(null);
  const [copied, setCopied] = useState(false);

  const { canDiscount } = usePermissions();

  // Categories with count
  const categories = useMemo(() => {
    const map = new Map<string, number>();
    items.forEach((item) => {
      const cat = item.category?.trim() || 'عام';
      map.set(cat, (map.get(cat) || 0) + 1);
    });
    return [
      { id: 'all', name: 'الكل', count: items.length },
      ...Array.from(map.entries()).map(([name, count]) => ({ id: name, name, count })),
    ];
  }, [items]);

  const normArabic = (s: string) => {
    return s
      .toLowerCase()
      .replace(/[\u064B-\u0652\u0670\u0640]/g, '')
      .replace(/[أإآٱ]/g, 'ا')
      .replace(/ة/g, 'ه')
      .replace(/[ىئ]/g, 'ي')
      .replace(/ؤ/g, 'و')
      .replace(/[٠۰]/g, '0')
      .replace(/[١۱]/g, '1')
      .replace(/[٢۲]/g, '2')
      .replace(/[٣۳]/g, '3')
      .replace(/[٤۴]/g, '4')
      .replace(/[٥۵]/g, '5')
      .replace(/[٦۶]/g, '6')
      .replace(/[٧۷]/g, '7')
      .replace(/[٨۸]/g, '8')
      .replace(/[٩۹]/g, '9')
      .trim();
  };

  const filteredItems = useMemo(() => {
    const rawSearch = search.trim();
    if (!rawSearch) {
      return items.filter((item) => {
        return (
          selectedCategory === 'all' ||
          (item.category?.trim() || 'عام') === selectedCategory
        );
      });
    }

    const normQ = normArabic(rawSearch);
    const tokens = normQ.split(/\s+/).filter(Boolean);

    return items.filter((item) => {
      // Barcode exact/contains
      const normSku = normArabic(item.sku || '');
      if (normSku && normSku.includes(normQ)) return true;

      // Multi-token name & category
      const haystack = normArabic(`${item.name} ${item.category || ''}`);
      if (tokens.length > 0 && tokens.every((t) => haystack.includes(t))) {
        return true;
      }

      return false;
    });
  }, [items, search, selectedCategory]);

  const addToCart = (item: Item, delta = 1) => {
    setCart((prev) => {
      const existing = prev.find((c) => c.item.id === item.id);
      if (existing) {
        return prev.map((c) =>
          c.item.id === item.id ? { ...c, quantity: Math.max(1, c.quantity + delta) } : c
        );
      }
      return [...prev, { item, quantity: Math.max(1, delta), unitPrice: item.sell_price }];
    });
  };

  const handleBarcodeOrEnter = (e: React.KeyboardEvent<HTMLInputElement>) => {
    if (e.key === 'Enter' && search.trim()) {
      const q = normArabic(search).replace(/×/g, '*').trim();
      if (!q) return;

      // 1. Barcode check
      const barcodeHit = items.find(
        (i) => i.sku && i.sku.trim().toLowerCase() === q.toLowerCase()
      );
      if (barcodeHit) {
        addToCart(barcodeHit, 1);
        onShowToast(`تمت إضافة "${barcodeHit.name}" (باركود)`, 'success');
        setSearch('');
        return;
      }

      // 2. PLU / PLU*QTY pattern
      const pluMatch = q.match(/^(\d+)(?:\*(\d+(?:\.\d+)?))?$/);
      if (pluMatch) {
        const idx = parseInt(pluMatch[1], 10);
        const qty = pluMatch[2] ? parseFloat(pluMatch[2]) : 1;
        if (!isNaN(idx) && qty > 0) {
          const hit = items.find((i) => (i as any).plu === idx || i.id === idx);
          if (hit) {
            addToCart(hit, qty);
            onShowToast(`تمت إضافة ${qty} من "${hit.name}"`, 'success');
            setSearch('');
            return;
          }
        }
      }

      if (filteredItems.length === 1) {
        addToCart(filteredItems[0]);
        onShowToast(`تمت إضافة "${filteredItems[0].name}" إلى الفاتورة`, 'success');
        setSearch('');
        return;
      }
    }
  };

  const updateQuantity = (itemId: number, delta: number) => {
    setCart((prev) =>
      prev
        .map((c) => {
          if (c.item.id === itemId) {
            const newQty = c.quantity + delta;
            return newQty > 0 ? { ...c, quantity: newQty } : null;
          }
          return c;
        })
        .filter(Boolean) as CartItem[]
    );
  };

  const removeFromCart = (itemId: number) => {
    setCart((prev) => prev.filter((c) => c.item.id !== itemId));
  };

  const clearCart = () => {
    setCart([]);
    setDiscount(0);
    setDiscountPercent(0);
    setSelectedAccountId('');
    setReceivedAmount('');
    setOrderNote('');
  };

  const subtotal = useMemo(
    () => cart.reduce((sum, c) => sum + c.quantity * c.unitPrice, 0),
    [cart]
  );

  const effectiveDiscount = useMemo(() => {
    if (discountType === 'percent') {
      return Math.round((subtotal * (discountPercent || 0)) / 100);
    }
    return discount || 0;
  }, [subtotal, discount, discountPercent, discountType]);

  const total = Math.max(0, subtotal - effectiveDiscount);

  const parsedReceived = parseFloat(receivedAmount) || 0;
  const changeDue = parsedReceived > total ? parsedReceived - total : 0;

  const handleApplyPercentDiscount = (pct: number) => {
    setDiscountType('percent');
    setDiscountPercent(pct);
  };

  const handleApplyFixedDiscount = (val: number) => {
    setDiscountType('fixed');
    setDiscount(val);
  };

  const selectedAccount = useMemo(
    () => accounts.find((a) => String(a.id) === selectedAccountId) || null,
    [accounts, selectedAccountId]
  );

  const isValidDebtCustomer = useMemo(() => {
    if (!selectedAccount) return false;
    const name = selectedAccount.name.trim();
    return name.length > 0 && name !== 'عميل نقدي' && name !== 'عميل نقدي عام';
  }, [selectedAccount]);

  const requiresCustomerForDebt = paymentMethod === 'credit' || paymentMethod === 'split';
  const isBlockedByMissingCustomer = requiresCustomerForDebt && !isValidDebtCustomer;

  const remainingDebtAmount = useMemo(() => {
    if (paymentMethod === 'credit') return total;
    if (paymentMethod === 'split') return Math.max(0, total - parsedReceived);
    return 0;
  }, [paymentMethod, total, parsedReceived]);

  const handleCheckout = async () => {
    if (cart.length === 0) {
      onShowToast('السلة فارغة، يرجى اختيار أصناف أولاً', 'error');
      return;
    }

    if (isBlockedByMissingCustomer) {
      onShowToast('يجب اختيار أو تسجيل حساب عميل لتسجيل المديونية/المتبقي الآجل', 'error');
      return;
    }

    if (paymentMethod === 'split' && (parsedReceived <= 0 || parsedReceived >= total)) {
      onShowToast('في الدفع الجزئي يجب إدخال المبلغ المدفوع بحيث يكون أقل من إجمالي الفاتورة وأكبر من صفر', 'error');
      return;
    }

    setIsCheckingOut(true);
    try {
      const customerName = selectedAccount ? selectedAccount.name : 'عميل نقدي';

      const txItems = cart.map((c) => ({
        name: c.item.name,
        quantity: c.quantity,
        unit_price: c.unitPrice,
        total: c.quantity * c.unitPrice,
      }));

      // Cash & Card sales use 'revenue' so Net Impact on customer balance = 0
      const isCashOrCard = paymentMethod === 'cash' || paymentMethod === 'card';
      const txType = isCashOrCard ? 'revenue' : 'debit';
      const txAmount = paymentMethod === 'split' ? remainingDebtAmount : total;
      const paidNow = isCashOrCard ? total : paymentMethod === 'split' ? parsedReceived : 0;

      const paymentLabel =
        paymentMethod === 'cash'
          ? 'مدفوع نقداً'
          : paymentMethod === 'card'
          ? 'مدفوع (شبكة / بنك)'
          : paymentMethod === 'credit'
          ? 'آجل (عليه)'
          : 'دفع جزئي (عليه)';

      const notesParts = [
        `طريقة الدفع: ${paymentMethod === 'cash' ? 'نقداً' : paymentMethod === 'card' ? 'شبكة' : paymentMethod === 'credit' ? 'آجل' : 'جزئي'}`,
        `إجمالي الفاتورة: ${total}`,
        `الخصم: ${effectiveDiscount}`,
        `المبلغ المدفوع: ${paidNow}`,
        `المتبقي: ${remainingDebtAmount.toFixed(2)}`,
      ];
      if (orderNote) notesParts.push(`ملاحظة: ${orderNote}`);

      const res = await api.createTransaction({
        account_id: selectedAccount ? selectedAccount.id : undefined,
        type: txType,
        amount: txAmount,
        currency: 'YER',
        description: isCashOrCard
          ? `فاتورة نقدية مدفوعة (${paymentLabel}) - ${cart.length} أصناف`
          : `فاتورة مبيعات (${paymentLabel}) - ${cart.length} أصناف`,
        reference: `POS-${Date.now().toString().slice(-6)}`,
        notes: notesParts.join(' | '),
        items: txItems,
        date: new Date().toISOString(),
      });

      if (paymentMethod === 'split' && paidNow > 0) {
        await api.createTransaction({
          account_id: selectedAccount ? selectedAccount.id : undefined,
          type: 'revenue',
          amount: paidNow,
          currency: 'YER',
          description: `الدفعة النقدية من فاتورة جزئية #${res.id} (مدفوع نقداً)`,
          reference: `POS-CASH-${res.id}`,
          notes: `دفعة مقدمة للفاتورة #${res.id} | المتبقي الآجل: ${remainingDebtAmount.toFixed(2)}`,
          date: new Date().toISOString(),
        });
      }

      setLastReceipt({
        id: res.id,
        date: new Date().toLocaleString('ar-YE'),
        customerName,
        customerPhone: selectedAccount?.phone || selectedAccount?.whatsapp || '',
        customerKind: selectedAccount ? (selectedAccount.kind === 'customer' ? 'حساب عميل مسجل' : 'حساب مورد') : 'عميل نقدي عام',
        paymentMode: paymentLabel,
        isCash: isCashOrCard,
        badgeLabel: isCashOrCard ? 'مدفوع نقداً' : 'عليه',
        items: [...cart],
        subtotal,
        discount: effectiveDiscount,
        total,
        paid: paidNow,
        remainingDebt: remainingDebtAmount,
        received: isCashOrCard ? (parsedReceived > 0 ? parsedReceived : total) : paidNow,
        change: isCashOrCard ? changeDue : 0,
        note: orderNote,
      });

      onShowToast(`✅ تم إصدار الفاتورة رقم #${res.id} بنجاح!`, 'success');
      clearCart();
      onRefreshItems();
    } catch (err: any) {
      onShowToast(err.message || 'فشلت عملية إصدار الفاتورة', 'error');
    } finally {
      setIsCheckingOut(false);
    }
  };

  const generateReceiptWhatsAppText = () => {
    if (!lastReceipt) return '';
    const itemsList = lastReceipt.items
      .map(
        (it: CartItem) =>
          `• ${it.item.name} × ${it.quantity} = ${(it.quantity * it.unitPrice).toLocaleString()} ر.ي`
      )
      .join('\n');

    return `🧾 *فاتورة مبيعات* — ${businessName}
━━━━━━━━━━━━━━━━━━
رقم الفاتورة: #${lastReceipt.id}
التاريخ: ${lastReceipt.date}
العميل: ${lastReceipt.customerName}
طريقة الدفع: ${lastReceipt.paymentMode}
━━━━━━━━━━━━━━━━━━
الأصناف:
${itemsList}
━━━━━━━━━━━━━━━━━━
المجموع: ${lastReceipt.subtotal.toLocaleString()} ر.ي
${lastReceipt.discount > 0 ? `الخصم: -${lastReceipt.discount.toLocaleString()} ر.ي\n` : ''}*الإجمالي الصافي:* ${lastReceipt.total.toLocaleString()} ر.ي
${lastReceipt.received ? `المستلم: ${lastReceipt.received.toLocaleString()} ر.ي\n` : ''}${lastReceipt.change > 0 ? `المتبقي للعميل: ${lastReceipt.change.toLocaleString()} ر.ي\n` : ''}━━━━━━━━━━━━━━━━━━
شكراً لتعاملكم معنا! نتطلع لخدمتكم مجدداً.`;
  };

  const handleShareReceiptWhatsApp = () => {
    const text = generateReceiptWhatsAppText();
    const phone = (lastReceipt?.customerPhone || '').replace(/[^0-9]/g, '');
    const url = phone
      ? `https://wa.me/${phone}?text=${encodeURIComponent(text)}`
      : `https://wa.me/?text=${encodeURIComponent(text)}`;
    window.open(url, '_blank');
    onShowToast('تم فتح واتساب لمشاركة الفاتورة', 'success');
  };

  const handleCopyReceiptText = () => {
    const text = generateReceiptWhatsAppText();
    navigator.clipboard.writeText(text);
    setCopied(true);
    setTimeout(() => setCopied(false), 2000);
    onShowToast('تم نسخ نص الفاتورة إلى الحافظة', 'success');
  };

  // Helper map for quick cart item lookup
  const cartMap = useMemo(() => {
    const m = new Map<number, number>();
    cart.forEach((c) => m.set(c.item.id, c.quantity));
    return m;
  }, [cart]);

  return (
    <div className="space-y-4">
      {/* Receipt Modal */}
      {lastReceipt && (
        <div className="fixed inset-0 bg-slate-900/60 backdrop-blur-xs flex items-center justify-center p-4 z-50 animate-in fade-in duration-200">
          <div className="bg-white rounded-3xl p-6 max-w-sm w-full border border-slate-200 shadow-2xl space-y-4 text-right">
            <div className="text-center pb-3 border-b border-dashed border-slate-200">
              <div className="w-10 h-10 rounded-full border border-slate-900 bg-white text-slate-900 flex items-center justify-center mx-auto mb-2 text-sm font-black shadow-xs">
                ▲
              </div>
              <h3 className="font-extrabold text-base text-slate-900">{businessName}</h3>
              <p className="text-[11px] text-slate-500 font-medium">فاتورة مبيعات حرارية (80مم)</p>
              <p className="text-xs text-slate-400 font-mono">#{lastReceipt.id}</p>
            </div>

            <div className="text-xs space-y-1.5 text-slate-600">
              <div className="flex justify-between items-center">
                <span>العميل:</span>
                <span className="font-bold text-slate-900">{lastReceipt.customerName}</span>
              </div>
              {lastReceipt.customerPhone && (
                <div className="flex justify-between items-center">
                  <span>الهاتف:</span>
                  <span className="font-mono text-slate-800">{lastReceipt.customerPhone}</span>
                </div>
              )}
              {lastReceipt.customerKind && (
                <div className="flex justify-between items-center">
                  <span>نوع الحساب:</span>
                  <span className="font-bold text-slate-700">{lastReceipt.customerKind}</span>
                </div>
              )}
              <div className="flex justify-between items-center">
                <span>حالة السند:</span>
                <span
                  className={`px-2 py-0.5 rounded-full text-[11px] font-extrabold border ${
                    lastReceipt.isCash
                      ? 'bg-emerald-50 text-emerald-700 border-emerald-200'
                      : 'bg-rose-50 text-rose-700 border-rose-200'
                  }`}
                >
                  {lastReceipt.isCash ? 'مدفوع نقداً' : 'عليه'}
                </span>
              </div>
              <div className="flex justify-between">
                <span>التاريخ:</span>
                <span className="font-mono text-[11px]">{lastReceipt.date}</span>
              </div>
            </div>

            <div className="border-t border-b border-dashed border-slate-200 py-3 space-y-2 max-h-48 overflow-y-auto text-xs">
              {lastReceipt.items.map((it: CartItem, idx: number) => (
                <div key={idx} className="flex justify-between items-center">
                  <div>
                    <span className="font-semibold text-slate-800">{it.item.name}</span>
                    <span className="text-slate-400 text-[11px] mr-1">× {it.quantity}</span>
                  </div>
                  <span className="font-mono font-bold">
                    {(it.quantity * it.unitPrice).toLocaleString()} ر.ي
                  </span>
                </div>
              ))}
            </div>

            <div className="space-y-1 text-xs">
              {lastReceipt.discount > 0 && (
                <div className="flex justify-between text-slate-500">
                  <span>الخصم:</span>
                  <span className="font-mono text-rose-600">
                    -{lastReceipt.discount.toLocaleString()} ر.ي
                  </span>
                </div>
              )}
              <div className="flex justify-between text-base font-extrabold text-slate-900 pt-1">
                <span>الإجمالي:</span>
                <span className="text-emerald-600 font-mono font-bold">
                  {lastReceipt.total.toLocaleString()} ر.ي
                </span>
              </div>
              <div className="flex justify-between text-slate-700">
                <span>المبلغ المدفوع:</span>
                <span className="font-mono font-bold text-emerald-700">
                  {(lastReceipt.paid ?? lastReceipt.total).toLocaleString()} ر.ي
                </span>
              </div>
              <div className="flex justify-between text-slate-800 bg-slate-50 px-2.5 py-1.5 rounded-lg border border-slate-200/80">
                <span className="font-bold">المتبقي:</span>
                <span
                  className={`font-mono font-extrabold ${
                    lastReceipt.isCash ? 'text-emerald-700' : 'text-rose-600'
                  }`}
                >
                  {lastReceipt.isCash
                    ? '0.00 ر.ي'
                    : `${Number(lastReceipt.remainingDebt || 0).toFixed(2)} ر.ي`}
                </span>
              </div>
              {lastReceipt.change > 0 && (
                <div className="flex justify-between text-sky-700 bg-sky-50 px-2 py-1 rounded-lg">
                  <span>الباقي للعميل:</span>
                  <span className="font-mono font-bold">
                    {lastReceipt.change.toLocaleString()} ر.ي
                  </span>
                </div>
              )}
            </div>

            <div className="grid grid-cols-2 gap-2 pt-1">
              <button
                onClick={handleShareReceiptWhatsApp}
                className="py-2.5 px-3 rounded-xl bg-emerald-600 hover:bg-emerald-700 text-white text-xs font-bold flex items-center justify-center gap-1.5 transition-colors shadow-xs"
              >
                <MessageCircle className="w-4 h-4" />
                <span>واتساب</span>
              </button>
              <button
                onClick={handleCopyReceiptText}
                className="py-2.5 px-3 rounded-xl border border-slate-200 bg-slate-50 hover:bg-slate-100 text-slate-700 text-xs font-bold flex items-center justify-center gap-1.5 transition-colors"
              >
                {copied ? <Check className="w-4 h-4 text-emerald-600" /> : <Copy className="w-4 h-4" />}
                <span>{copied ? 'تم النسخ' : 'نسخ النص'}</span>
              </button>
            </div>

            <div className="flex gap-2">
              <button
                onClick={() => window.print()}
                className="flex-1 py-2.5 rounded-xl border border-slate-300 text-xs font-bold text-slate-700 hover:bg-slate-50 flex items-center justify-center gap-1.5"
              >
                <Printer className="w-4 h-4" />
                <span>طباعة حرارية</span>
              </button>
              <button
                onClick={() => setLastReceipt(null)}
                className="py-2.5 px-4 rounded-xl bg-slate-800 hover:bg-slate-900 text-white text-xs font-bold"
              >
                إغلاق
              </button>
            </div>
          </div>
        </div>
      )}

      {/* Main Responsive Layout: Catalog Grid + Cart Panel */}
      <div className="grid grid-cols-1 lg:grid-cols-12 gap-5 items-start">
        {/* Left/Main Column: Items Catalog (7 or 8 columns on large screens) */}
        <div className="lg:col-span-7 xl:col-span-8 space-y-4">
          {/* Top Search & Controls Bar */}
          <div className="bg-white rounded-2xl p-3.5 border border-slate-200 shadow-xs flex flex-col sm:flex-row items-stretch sm:items-center justify-between gap-3">
            {/* Search Input with Barcode support */}
            <div className="relative flex-1">
              <Search className="w-4 h-4 absolute right-3.5 top-3.5 text-slate-400" />
              <input
                type="text"
                value={search}
                onChange={(e) => setSearch(e.target.value)}
                onKeyDown={handleBarcodeOrEnter}
                placeholder="ابحث بالاسم، الكود، أو امسح الباركود..."
                className="w-full pr-10 pl-10 py-2.5 bg-slate-50 border border-slate-200/80 rounded-xl text-xs sm:text-sm font-medium focus:bg-white focus:border-sky-500 focus:outline-hidden transition-all"
              />
              <div className="absolute left-3 top-3 text-slate-400" title="ماسح الباركود نشط">
                <Barcode className="w-4 h-4" />
              </div>
            </div>

            {/* View Mode Toggle & Active Item Count */}
            <div className="flex items-center justify-between sm:justify-end gap-2">
              <span className="text-xs font-bold text-slate-500 px-2 py-1 bg-slate-100 rounded-lg">
                {filteredItems.length} صنف
              </span>

              <div className="flex items-center bg-slate-100 p-1 rounded-xl border border-slate-200/60">
                <button
                  type="button"
                  onClick={() => setViewMode('grid')}
                  className={`p-1.5 rounded-lg text-xs transition-colors ${
                    viewMode === 'grid'
                      ? 'bg-white text-sky-600 shadow-xs font-bold'
                      : 'text-slate-500 hover:text-slate-900'
                  }`}
                  title="عرض كروت كبيرة"
                >
                  <LayoutGrid className="w-4 h-4" />
                </button>
                <button
                  type="button"
                  onClick={() => setViewMode('compact')}
                  className={`p-1.5 rounded-lg text-xs transition-colors ${
                    viewMode === 'compact'
                      ? 'bg-white text-sky-600 shadow-xs font-bold'
                      : 'text-slate-500 hover:text-slate-900'
                  }`}
                  title="عرض سريع مدمج"
                >
                  <List className="w-4 h-4" />
                </button>
              </div>
            </div>
          </div>

          {/* Category Filter Pills */}
          <div className="flex items-center gap-2 overflow-x-auto pb-1 scrollbar-none">
            {categories.map((cat) => {
              const active = selectedCategory === cat.id;
              return (
                <button
                  key={cat.id}
                  onClick={() => setSelectedCategory(cat.id)}
                  className={`px-3.5 py-2 rounded-xl text-xs font-bold whitespace-nowrap transition-all flex items-center gap-1.5 shrink-0 ${
                    active
                      ? 'bg-sky-600 text-white shadow-xs scale-102'
                      : 'bg-white text-slate-600 hover:bg-slate-100 border border-slate-200/80'
                  }`}
                >
                  <span>{cat.name}</span>
                  <span
                    className={`text-[10px] px-1.5 py-0.2 rounded-full ${
                      active ? 'bg-sky-700 text-white' : 'bg-slate-100 text-slate-500'
                    }`}
                  >
                    {cat.count}
                  </span>
                </button>
              );
            })}
          </div>

          {/* Pinned Favorites Quick-Add Row */}
          {!search.trim() && items.length > 0 && (
            <div className="bg-sky-50/50 border border-sky-100 rounded-2xl p-3 mb-4">
              <div className="flex items-center justify-between mb-2">
                <div className="flex items-center gap-1.5 text-xs font-bold text-slate-800">
                  <span className="text-amber-500">⭐</span>
                  <span>المفضلة والأكثر طلباً</span>
                </div>
                <span className="text-[10px] text-slate-400">إضافة سريعة بنقرة واحدة</span>
              </div>
              <div className="flex items-center gap-2 overflow-x-auto pb-1 scrollbar-none">
                {items
                  .filter((i) => i.quantity > 0)
                  .slice(0, 8)
                  .map((fav) => {
                    const inCart = cartMap.get(fav.id) || 0;
                    const isLow = fav.quantity <= (fav.min_quantity || 3);
                    return (
                      <button
                        key={`fav-${fav.id}`}
                        type="button"
                        onClick={() => addToCart(fav)}
                        className={`shrink-0 flex items-center gap-2 px-3 py-1.5 rounded-full text-xs font-bold border transition-all cursor-pointer ${
                          inCart > 0
                            ? 'bg-sky-600 text-white border-sky-600 shadow-xs'
                            : 'bg-white text-slate-700 border-slate-200 hover:border-sky-300 hover:bg-sky-50/50'
                        }`}
                      >
                        <span
                          className={`w-2 h-2 rounded-full ${
                            fav.quantity <= 0
                              ? 'bg-red-500'
                              : isLow
                              ? 'bg-amber-500'
                              : 'bg-emerald-500'
                          }`}
                        />
                        <span className="truncate max-w-[110px]">{fav.name}</span>
                        <span className={inCart > 0 ? 'text-sky-100' : 'text-emerald-600 font-mono'}>
                          {fav.sell_price.toLocaleString()} ر.ي
                        </span>
                        {inCart > 0 && (
                          <span className="bg-white/20 text-white rounded-full px-1.5 text-[10px]">
                            {inCart}
                          </span>
                        )}
                      </button>
                    );
                  })}
              </div>
            </div>
          )}

          {/* Items Container */}
          {filteredItems.length === 0 ? (
            <div className="bg-white rounded-2xl border border-slate-200 p-12 text-center text-slate-400 space-y-2">
              <Package className="w-12 h-12 mx-auto text-slate-300 stroke-1" />
              <p className="font-bold text-sm text-slate-600">لم يتم العثور على أي أصناف</p>
              <p className="text-xs text-slate-400">جرّب تغيير عبارة البحث أو الفئة المحددة</p>
            </div>
          ) : viewMode === 'grid' ? (
            /* Visual Grid Mode */
            <div className="grid grid-cols-2 sm:grid-cols-3 xl:grid-cols-4 gap-3">
              {filteredItems.map((item) => {
                const qtyInCart = cartMap.get(item.id) || 0;
                const isOutOfStock = item.quantity <= 0;
                const isLowStock = item.quantity > 0 && item.quantity <= (item.min_quantity || 3);

                return (
                  <div
                    key={item.id}
                    onClick={() => addToCart(item)}
                    className={`group relative bg-white rounded-2xl p-3.5 border transition-all cursor-pointer flex flex-col justify-between hover:shadow-md hover:-translate-y-0.5 active:scale-98 select-none ${
                      qtyInCart > 0
                        ? 'border-sky-500 ring-2 ring-sky-500/20 bg-sky-50/20'
                        : 'border-slate-200/80 hover:border-sky-300'
                    }`}
                  >
                    {/* Top Row: Category tag & Stock Badge */}
                    <div className="flex items-center justify-between gap-1 mb-2">
                      <span className="text-[10px] font-bold text-slate-400 truncate max-w-[80px]">
                        {item.category || 'عام'}
                      </span>
                      <span
                        className={`text-[10px] font-extrabold px-1.5 py-0.5 rounded-md ${
                          isOutOfStock
                            ? 'bg-rose-50 text-rose-600'
                            : isLowStock
                            ? 'bg-amber-50 text-amber-600'
                            : 'bg-emerald-50 text-emerald-600'
                        }`}
                      >
                        {isOutOfStock ? 'نفد' : `${item.quantity} متوفر`}
                      </span>
                    </div>

                    {/* Item Name */}
                    <div className="my-1 flex-1">
                      <h4 className="font-bold text-slate-800 text-xs sm:text-sm line-clamp-2 group-hover:text-sky-600 transition-colors">
                        {item.name}
                      </h4>
                      {item.sku && (
                        <p className="text-[10px] text-slate-400 font-mono mt-0.5">{item.sku}</p>
                      )}
                    </div>

                    {/* Bottom Row: Price & Cart Counter */}
                    <div className="mt-3 pt-2 border-t border-slate-100 flex items-center justify-between">
                      <div>
                        <span className="text-sm sm:text-base font-extrabold font-mono text-emerald-600">
                          {item.sell_price.toLocaleString()}
                        </span>
                        <span className="text-[10px] text-slate-400 mr-1 font-bold">ر.ي</span>
                      </div>

                      {qtyInCart > 0 ? (
                        <div className="flex items-center gap-1 bg-sky-600 text-white px-2 py-0.5 rounded-lg text-xs font-bold shadow-xs">
                          <span>{qtyInCart}</span>
                        </div>
                      ) : (
                        <button
                          type="button"
                          className="w-7 h-7 rounded-xl bg-slate-100 group-hover:bg-sky-600 group-hover:text-white text-slate-600 flex items-center justify-center transition-all"
                        >
                          <Plus className="w-3.5 h-3.5" />
                        </button>
                      )}
                    </div>
                  </div>
                );
              })}
            </div>
          ) : (
            /* High-Speed Compact List Mode */
            <div className="bg-white rounded-2xl border border-slate-200 divide-y divide-slate-100 overflow-hidden shadow-xs">
              {filteredItems.map((item) => {
                const qtyInCart = cartMap.get(item.id) || 0;
                return (
                  <div
                    key={item.id}
                    onClick={() => addToCart(item)}
                    className="p-3 flex items-center justify-between hover:bg-slate-50 transition-colors cursor-pointer group"
                  >
                    <div className="flex items-center gap-3">
                      <div className="w-8 h-8 rounded-xl bg-slate-100 flex items-center justify-center text-slate-600 font-bold group-hover:bg-sky-600 group-hover:text-white transition-colors">
                        <Package className="w-4 h-4" />
                      </div>
                      <div>
                        <div className="font-bold text-slate-800 text-xs sm:text-sm">{item.name}</div>
                        <div className="text-[10px] text-slate-400 font-mono flex items-center gap-2">
                          <span>{item.category || 'عام'}</span>
                          {item.sku && <span>• {item.sku}</span>}
                          <span>• المخزون: {item.quantity}</span>
                        </div>
                      </div>
                    </div>

                    <div className="flex items-center gap-3">
                      <span className="font-bold font-mono text-sm text-emerald-600">
                        {item.sell_price.toLocaleString()} ر.ي
                      </span>
                      {qtyInCart > 0 ? (
                        <span className="px-2.5 py-1 rounded-lg bg-sky-600 text-white font-bold text-xs">
                          {qtyInCart} في السلة
                        </span>
                      ) : (
                        <button
                          type="button"
                          className="w-7 h-7 rounded-lg bg-slate-100 text-slate-600 group-hover:bg-sky-600 group-hover:text-white flex items-center justify-center transition-colors"
                        >
                          <Plus className="w-3.5 h-3.5" />
                        </button>
                      )}
                    </div>
                  </div>
                );
              })}
            </div>
          )}
        </div>

        {/* Right/Cart Column: Smart Checkout Sidebar (5 or 4 columns) */}
        <div className="lg:col-span-5 xl:col-span-4 bg-white rounded-3xl p-4 sm:p-5 border border-slate-200/90 shadow-sm space-y-4 sticky top-4">
          {/* Cart Header */}
          <div className="flex items-center justify-between pb-3 border-b border-slate-100">
            <div className="flex items-center gap-2">
              <div className="w-8 h-8 rounded-xl bg-sky-50 text-sky-600 flex items-center justify-center font-bold">
                <ShoppingCart className="w-4 h-4" />
              </div>
              <h3 className="font-extrabold text-slate-900 text-sm sm:text-base">سلة البيع</h3>
              <span className="text-xs px-2 py-0.5 rounded-full bg-slate-100 text-slate-600 font-bold">
                {cart.length} أصناف
              </span>
            </div>

            {cart.length > 0 && (
              <button
                onClick={clearCart}
                className="text-xs text-rose-500 hover:text-rose-700 flex items-center gap-1 font-bold p-1 rounded-lg hover:bg-rose-50 transition-colors"
                title="إفراغ السلة"
              >
                <Trash2 className="w-3.5 h-3.5" />
                <span>إفراغ</span>
              </button>
            )}
          </div>

          {/* Customer Picker */}
          <div className="space-y-1.5">
            <label className="text-xs font-bold text-slate-600 flex items-center justify-between">
              <span className="flex items-center gap-1.5">
                <UserIcon className="w-3.5 h-3.5 text-slate-400" />
                <span>العميل / الحساب:</span>
              </span>
              {selectedAccountId && (
                <button
                  type="button"
                  onClick={() => setSelectedAccountId('')}
                  className="text-[11px] text-sky-600 hover:underline"
                >
                  تعيين كعميل نقدي
                </button>
              )}
            </label>
            <select
              value={selectedAccountId}
              onChange={(e) => setSelectedAccountId(e.target.value)}
              className="w-full px-3 py-2 bg-slate-50 border border-slate-200 rounded-xl text-xs font-medium focus:bg-white focus:border-sky-500 focus:outline-hidden"
            >
              <option value="">عميل نقدي (بدون حساب)</option>
              {accounts.map((acc) => (
                <option key={acc.id} value={acc.id}>
                  {acc.name} ({acc.kind === 'customer' ? 'عميل' : 'مورد'} • {acc.currency})
                </option>
              ))}
            </select>
          </div>

          {/* Cart Items List */}
          <div className="space-y-2 max-h-60 overflow-y-auto pr-1">
            {cart.length === 0 ? (
              <div className="py-8 text-center text-slate-400 space-y-1 border border-dashed border-slate-200 rounded-2xl">
                <ShoppingCart className="w-8 h-8 mx-auto text-slate-300 stroke-1" />
                <p className="text-xs font-bold text-slate-500">السلة فارغة</p>
                <p className="text-[11px] text-slate-400">انقر على أي صنف لإضافته فوراً</p>
              </div>
            ) : (
              cart.map((c) => (
                <div
                  key={c.item.id}
                  className="flex items-center justify-between p-2.5 rounded-xl bg-slate-50/80 border border-slate-100 gap-2"
                >
                  <div className="min-w-0 flex-1">
                    <div className="font-bold text-xs text-slate-800 truncate">{c.item.name}</div>
                    <div className="text-[10px] text-sky-600 font-medium">
                      الكمية المتوفرة بالمخزن: {c.item.quantity}
                    </div>
                    <button
                      type="button"
                      onClick={() => {
                        const newPriceStr = prompt('أدخل سعر بيع الوحدة الجديد لهذا الصنف:', String(c.unitPrice));
                        if (newPriceStr !== null) {
                          const p = parseFloat(newPriceStr);
                          if (!isNaN(p) && p > 0) {
                            setCart((prev) =>
                              prev.map((item) =>
                                item.item.id === c.item.id ? { ...item, unitPrice: p } : item
                              )
                            );
                            onShowToast(`تم تعديل سعر بيع "${c.item.name}" إلى ${p.toLocaleString()} ر.ي`, 'info');
                          }
                        }
                      }}
                      className="text-[11px] text-slate-500 hover:text-indigo-600 font-mono mt-0.5 flex items-center gap-1 group text-right cursor-pointer"
                      title="انقر لتعديل سعر بيع الوحدة"
                    >
                      <span>{c.unitPrice.toLocaleString()} ر.ي</span>
                      <span className="text-[10px] text-slate-400 group-hover:text-indigo-500">✎</span>
                      <span>× {c.quantity} = </span>
                      <span className="font-bold text-slate-700">
                        {(c.quantity * c.unitPrice).toLocaleString()} ر.ي
                      </span>
                    </button>
                  </div>

                  <div className="flex items-center gap-1 shrink-0">
                    <button
                      onClick={() => updateQuantity(c.item.id, -1)}
                      className="w-6 h-6 rounded-lg bg-white border border-slate-200 hover:bg-slate-100 flex items-center justify-center text-slate-600 transition-colors"
                    >
                      <Minus className="w-3 h-3" />
                    </button>
                    <span className="w-6 text-center font-bold text-xs font-mono text-slate-800">
                      {c.quantity}
                    </span>
                    <button
                      onClick={() => updateQuantity(c.item.id, 1)}
                      className="w-6 h-6 rounded-lg bg-white border border-slate-200 hover:bg-slate-100 flex items-center justify-center text-slate-600 transition-colors"
                    >
                      <Plus className="w-3 h-3" />
                    </button>
                    <button
                      onClick={() => removeFromCart(c.item.id)}
                      className="w-6 h-6 rounded-lg hover:bg-rose-50 text-slate-400 hover:text-rose-600 flex items-center justify-center transition-colors mr-1"
                    >
                      <Trash2 className="w-3.5 h-3.5" />
                    </button>
                  </div>
                </div>
              ))
            )}
          </div>

          {/* Quick Discount Presets */}
          {canDiscount && (
            <div className="space-y-1.5 pt-2 border-t border-slate-100">
              <div className="flex items-center justify-between text-xs font-bold text-slate-600">
                <span className="flex items-center gap-1.5">
                  <Percent className="w-3.5 h-3.5 text-slate-400" />
                  <span>الخصم:</span>
                </span>
                <span className="font-mono text-rose-600">
                  {effectiveDiscount > 0 ? `-${effectiveDiscount.toLocaleString()} ر.ي` : 'لا يوجد'}
                </span>
              </div>

              <div className="flex items-center gap-1.5">
                {[0, 5, 10, 15, 20].map((pct) => (
                  <button
                    key={pct}
                    type="button"
                    onClick={() => handleApplyPercentDiscount(pct)}
                    className={`flex-1 py-1 rounded-lg text-xs font-bold transition-colors ${
                      discountType === 'percent' && discountPercent === pct
                        ? 'bg-rose-600 text-white shadow-xs'
                        : 'bg-slate-100 text-slate-600 hover:bg-slate-200'
                    }`}
                  >
                    {pct === 0 ? 'بدون' : `${pct}%`}
                  </button>
                ))}
              </div>
            </div>
          )}

          {/* Payment Method Selector */}
          <div className="space-y-1.5 pt-2 border-t border-slate-100">
            <label className="text-xs font-bold text-slate-600 flex items-center gap-1.5">
              <Coins className="w-3.5 h-3.5 text-slate-400" />
              <span>طريقة الدفع:</span>
            </label>
            <div className="grid grid-cols-4 gap-1.5">
              <button
                type="button"
                onClick={() => setPaymentMethod('cash')}
                className={`py-2 px-1 rounded-xl text-xs font-bold flex flex-col items-center gap-1 transition-all ${
                  paymentMethod === 'cash'
                    ? 'bg-emerald-600 text-white shadow-xs scale-102'
                    : 'bg-slate-50 text-slate-600 hover:bg-slate-100 border border-slate-200/80'
                }`}
              >
                <Banknote className="w-4 h-4" />
                <span>نقداً</span>
              </button>

              <button
                type="button"
                onClick={() => setPaymentMethod('card')}
                className={`py-2 px-1 rounded-xl text-xs font-bold flex flex-col items-center gap-1 transition-all ${
                  paymentMethod === 'card'
                    ? 'bg-sky-600 text-white shadow-xs scale-102'
                    : 'bg-slate-50 text-slate-600 hover:bg-slate-100 border border-slate-200/80'
                }`}
              >
                <CreditCard className="w-4 h-4" />
                <span>شبكة/بنك</span>
              </button>

              <button
                type="button"
                onClick={() => setPaymentMethod('credit')}
                className={`py-2 px-1 rounded-xl text-xs font-bold flex flex-col items-center gap-1 transition-all ${
                  paymentMethod === 'credit'
                    ? 'bg-amber-600 text-white shadow-xs scale-102'
                    : 'bg-slate-50 text-slate-600 hover:bg-slate-100 border border-slate-200/80'
                }`}
              >
                <Tag className="w-4 h-4" />
                <span>آجل</span>
              </button>

              <button
                type="button"
                onClick={() => setPaymentMethod('split')}
                className={`py-2 px-1 rounded-xl text-xs font-bold flex flex-col items-center gap-1 transition-all ${
                  paymentMethod === 'split'
                    ? 'bg-purple-600 text-white shadow-xs scale-102'
                    : 'bg-slate-50 text-slate-600 hover:bg-slate-100 border border-slate-200/80'
                }`}
              >
                <Sparkles className="w-4 h-4" />
                <span>جزئي</span>
              </button>
            </div>
          </div>

          {/* Quick Cash Numpad / Tendered Amount */}
          {(paymentMethod === 'cash' || paymentMethod === 'split') && cart.length > 0 && (
            <div className="space-y-1.5 bg-slate-50 p-2.5 rounded-2xl border border-slate-200/80 text-xs">
              <div className="flex items-center justify-between text-slate-600 font-bold">
                <span>
                  {paymentMethod === 'split'
                    ? 'المبلغ المدفوع مقدماً:'
                    : 'المبلغ المستلم من العميل:'}
                </span>
                <input
                  type="number"
                  value={receivedAmount}
                  onChange={(e) => setReceivedAmount(e.target.value)}
                  placeholder={paymentMethod === 'split' ? '0' : `${total}`}
                  className="w-28 text-left font-mono font-bold px-2 py-1 bg-white border border-slate-300 rounded-lg text-xs"
                />
              </div>

              {paymentMethod === 'cash' && (
                <>
                  {/* Quick Cash Presets */}
                  <div className="flex items-center gap-1 pt-1">
                    {[total, 1000, 2000, 5000, 10000, 20000]
                      .filter((v, i, a) => v >= total && a.indexOf(v) === i)
                      .slice(0, 4)
                      .map((amount) => (
                        <button
                          key={amount}
                          type="button"
                          onClick={() => setReceivedAmount(String(amount))}
                          className="flex-1 py-1 rounded-lg bg-white border border-slate-200 text-slate-700 font-mono font-bold text-[11px] hover:bg-slate-100"
                        >
                          {amount.toLocaleString()}
                        </button>
                      ))}
                  </div>

                  {changeDue > 0 && (
                    <div className="flex items-center justify-between pt-1 text-emerald-700 font-bold">
                      <span>الباقي للعميل:</span>
                      <span className="font-mono text-sm">{changeDue.toLocaleString()} ر.ي</span>
                    </div>
                  )}
                </>
              )}

              {paymentMethod === 'split' && (
                <div className="flex items-center justify-between pt-1 text-rose-700 font-bold">
                  <span>المتبقي كمديونية (عليه):</span>
                  <span className="font-mono text-sm">
                    {remainingDebtAmount.toLocaleString()} ر.ي
                  </span>
                </div>
              )}
            </div>
          )}

          {/* Strict Customer Validation Banner for Credit/Partial Sales */}
          {isBlockedByMissingCustomer && (
            <div className="p-3 rounded-2xl bg-rose-50 border border-rose-200 text-rose-700 text-xs font-bold leading-relaxed">
              ⚠️ يجب اختيار أو تسجيل حساب عميل لتسجيل المديونية/المتبقي الآجل
            </div>
          )}

          {/* Financial Totals Summary */}
          <div className="space-y-1.5 pt-2 border-t border-slate-200 text-xs">
            <div className="flex justify-between text-slate-500">
              <span>المجموع الفرعي:</span>
              <span className="font-mono font-bold">{subtotal.toLocaleString()} ر.ي</span>
            </div>

            {effectiveDiscount > 0 && (
              <div className="flex justify-between text-rose-600">
                <span>الخصم:</span>
                <span className="font-mono font-bold">-{effectiveDiscount.toLocaleString()} ر.ي</span>
              </div>
            )}

            <div className="flex justify-between text-base font-extrabold text-slate-900 pt-1 border-t border-dashed border-slate-200">
              <span>الإجمالي الصافي:</span>
              <span className="text-emerald-600 font-mono text-lg font-black">
                {total.toLocaleString()} ر.ي
              </span>
            </div>
          </div>

          {/* Action Checkout Button */}
          <button
            id="btn-complete-pos-checkout"
            onClick={handleCheckout}
            disabled={isCheckingOut || cart.length === 0 || isBlockedByMissingCustomer}
            className={`w-full py-3.5 rounded-2xl text-white font-extrabold text-sm sm:text-base flex items-center justify-center gap-2 shadow-md transition-all active:scale-98 cursor-pointer ${
              cart.length === 0 || isBlockedByMissingCustomer
                ? 'bg-slate-300 cursor-not-allowed shadow-none'
                : paymentMethod === 'credit' || paymentMethod === 'split'
                ? 'bg-amber-600 hover:bg-amber-700 shadow-amber-600/20'
                : 'bg-emerald-600 hover:bg-emerald-700 shadow-emerald-600/20'
            }`}
          >
            {isCheckingOut ? (
              <span>جارٍ إصدار الفاتورة...</span>
            ) : (
              <>
                <Check className="w-5 h-5 stroke-2" />
                <span>تأكيد وإصدار الفاتورة ({total.toLocaleString()} ر.ي)</span>
              </>
            )}
          </button>
        </div>
      </div>
    </div>
  );
};
