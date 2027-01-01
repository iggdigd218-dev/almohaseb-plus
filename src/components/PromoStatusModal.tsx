import React, { useState } from 'react';
import { Download, Copy, Check, X, Share2 } from 'lucide-react';
import {
  WHATSAPP_PROMO_VARIANTS,
  YEAR_END_WHATSAPP_PROMO,
  getWhatsAppPromoVariant,
  buildWhatsAppPromoCaption,
} from '../utils/whatsappPromo';

interface PromoStatusModalProps {
  isOpen: boolean;
  onClose: () => void;
  onShowToast?: (message: string, type?: 'success' | 'error' | 'info') => void;
}

export const PromoStatusModal: React.FC<PromoStatusModalProps> = ({
  isOpen,
  onClose,
  onShowToast,
}) => {
  const [selectedId, setSelectedId] = useState<string>(YEAR_END_WHATSAPP_PROMO.id);
  const [copied, setCopied] = useState(false);

  if (!isOpen) return null;

  const activePromo = getWhatsAppPromoVariant(selectedId);
  const captionText = buildWhatsAppPromoCaption(activePromo);

  const handleCopyCaption = async () => {
    try {
      await navigator.clipboard.writeText(captionText);
      setCopied(true);
      onShowToast?.('تم نسخ نص الحالة بنجاح', 'success');
      setTimeout(() => setCopied(false), 2500);
    } catch {
      onShowToast?.('تعذر النسخ التلقائي — يمكنك نسخ النص يدوياً', 'info');
    }
  };

  return (
    <div
      className="fixed inset-0 bg-slate-950/75 backdrop-blur-xs flex items-center justify-center p-3 sm:p-5 z-50"
      dir="rtl"
      role="dialog"
      aria-modal="true"
      aria-labelledby="promo-modal-title"
    >
      <div className="bg-white rounded-3xl max-w-2xl w-full border border-slate-200 shadow-2xl overflow-hidden flex flex-col max-h-[94vh]">
        {/* Header */}
        <div className="px-5 py-4 border-b border-slate-100 flex items-center justify-between gap-3 shrink-0">
          <div className="flex items-center gap-3 min-w-0">
            <div className="w-10 h-10 rounded-2xl bg-emerald-50 text-emerald-700 border border-emerald-200 flex items-center justify-center shrink-0">
              <Share2 className="w-5 h-5" />
            </div>
            <div className="min-w-0">
              <h2 id="promo-modal-title" className="font-extrabold text-sm sm:text-base text-slate-900 truncate">
                {activePromo.title}
              </h2>
              <p className="text-xs text-slate-500 truncate">{activePromo.subtitle}</p>
            </div>
          </div>
          <button
            type="button"
            onClick={onClose}
            aria-label="إغلاق نافذة صورة حالة الواتساب"
            className="p-2 rounded-xl text-slate-400 hover:text-slate-700 hover:bg-slate-100 transition-colors shrink-0"
          >
            <X className="w-5 h-5" />
          </button>
        </div>

        {/* Body */}
        <div className="p-4 sm:p-6 overflow-y-auto grid grid-cols-1 md:grid-cols-12 gap-5 items-center">
          {/* 9:16 Image Preview */}
          <div className="md:col-span-6 flex justify-center">
            <div className="w-full max-w-[265px] aspect-[9/16] rounded-2xl overflow-hidden border-2 border-amber-400/70 shadow-xl bg-slate-950">
              <img
                src={activePromo.imagePath}
                alt={`${activePromo.label} — ${activePromo.offerHeadline} ${activePromo.offerDetails} للتواصل ${activePromo.contactPhone}`}
                referrerPolicy="no-referrer"
                className="w-full h-full object-cover"
              />
            </div>
          </div>

          {/* Actions, Variant Switcher & Caption */}
          <div className="md:col-span-6 space-y-4 text-right">
            <div className="space-y-2">
              <div className="text-xs font-extrabold text-slate-700">اختر التصميم المفضّل:</div>
              <div className="grid grid-cols-1 gap-2">
                {WHATSAPP_PROMO_VARIANTS.map((variant) => {
                  const isActive = variant.id === activePromo.id;
                  return (
                    <button
                      key={variant.id}
                      type="button"
                      onClick={() => setSelectedId(variant.id)}
                      aria-pressed={isActive}
                      className={`w-full px-3.5 py-2.5 rounded-xl text-xs font-bold border text-right transition-colors ${
                        isActive
                          ? 'bg-emerald-950 text-amber-300 border-amber-400/80 shadow-xs'
                          : 'bg-slate-50 text-slate-700 border-slate-200 hover:bg-slate-100'
                      }`}
                    >
                      {variant.label}
                    </button>
                  );
                })}
              </div>
            </div>

            <div className="p-3.5 rounded-2xl bg-emerald-50/70 border border-emerald-200 space-y-1.5">
              <div className="text-xs font-extrabold text-emerald-900">النصوص المعتمدة داخل التصميم:</div>
              <ul className="text-xs text-emerald-800 space-y-1 list-disc list-inside">
                <li>{activePromo.greeting}</li>
                <li>{activePromo.serviceDescription}</li>
                <li>{activePromo.offerHeadline}</li>
                <li>{activePromo.offerDetails}</li>
                <li dir="ltr" className="inline-block font-mono font-bold">
                  {activePromo.contactPhone}
                </li>
              </ul>
            </div>

            <div className="space-y-1.5">
              <label htmlFor="promo-caption-box" className="block text-xs font-bold text-slate-700">
                نص مرفق اختياري للحالة:
              </label>
              <textarea
                id="promo-caption-box"
                readOnly
                rows={4}
                value={captionText}
                className="w-full rounded-2xl border border-slate-200 bg-slate-50 p-3 text-xs text-slate-800 leading-relaxed focus:outline-none focus:ring-2 focus:ring-emerald-500"
              />
            </div>

            <div className="flex flex-col gap-2.5">
              <a
                href={activePromo.imagePath}
                download={activePromo.downloadFileName}
                className="w-full inline-flex items-center justify-center gap-2 py-2.5 px-4 rounded-xl bg-emerald-600 hover:bg-emerald-700 text-white text-xs font-bold shadow-sm transition-colors"
              >
                <Download className="w-4 h-4" />
                <span>تحميل التصميم المختار (JPG)</span>
              </a>

              <button
                type="button"
                onClick={handleCopyCaption}
                className="w-full inline-flex items-center justify-center gap-2 py-2.5 px-4 rounded-xl bg-slate-100 hover:bg-slate-200 text-slate-800 text-xs font-bold border border-slate-200 transition-colors"
              >
                {copied ? <Check className="w-4 h-4 text-emerald-600" /> : <Copy className="w-4 h-4" />}
                <span>{copied ? 'تم نسخ نص الحالة' : 'نسخ نص الحالة'}</span>
              </button>
            </div>
          </div>
        </div>
      </div>
    </div>
  );
};
