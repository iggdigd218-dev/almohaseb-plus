export interface WhatsAppPromoAsset {
  id: string;
  label: string;
  title: string;
  subtitle: string;
  imagePath: string;
  downloadFileName: string;
  contactPhone: string;
  greeting: string;
  serviceDescription: string;
  offerHeadline: string;
  offerDetails: string;
}

export const WHATSAPP_PROMO_VARIANTS: WhatsAppPromoAsset[] = [
  {
    id: 'executive-dark-gold',
    label: 'النسخة التنفيذية (داكن وذهبي)',
    title: 'تصميم حالة الواتساب — المحاسب سوفت',
    subtitle: 'تصوير استوديو واقعي (9:16) — نسخة الكمبيوتر والجوال',
    imagePath: '/src/assets/images/promo_realistic_gold_1798154271352.jpg',
    downloadFileName: 'almohaseb-soft-executive-gold-774190040.jpg',
    contactPhone: '774190040',
    greeting: 'جمعتكم مباركة',
    serviceDescription: 'المبيعات • المخزون • الفواتير • الحسابات والديون',
    offerHeadline: 'عرض بمناسبة نهاية السنة',
    offerDetails: 'تفعيل سنوي مجاناً',
  },
  {
    id: 'marble-champagne-gold',
    label: 'النسخة الذهبية (رخامي مضيء)',
    title: 'تصميم حالة الواتساب — المحاسب سوفت',
    subtitle: 'تصوير استوديو ذهبي واقعي (9:16) — نسخة الكمبيوتر والجوال',
    imagePath: '/src/assets/images/promo_realistic_marble_1798154271757.jpg',
    downloadFileName: 'almohaseb-soft-marble-gold-774190040.jpg',
    contactPhone: '774190040',
    greeting: 'جمعتكم مباركة',
    serviceDescription: 'المبيعات • المخزون • الفواتير • الحسابات والديون',
    offerHeadline: 'عرض بمناسبة نهاية السنة',
    offerDetails: 'تفعيل سنوي مجاناً',
  },
];

export const YEAR_END_WHATSAPP_PROMO: WhatsAppPromoAsset = WHATSAPP_PROMO_VARIANTS[0];

export function getWhatsAppPromoVariant(id: string): WhatsAppPromoAsset {
  return WHATSAPP_PROMO_VARIANTS.find((v) => v.id === id) || YEAR_END_WHATSAPP_PROMO;
}

export function buildWhatsAppPromoCaption(promo: WhatsAppPromoAsset = YEAR_END_WHATSAPP_PROMO): string {
  return [
    `${promo.greeting} 🌟`,
    `${promo.offerHeadline}: ${promo.offerDetails} لنظام المحاسب سوفت!`,
    promo.serviceDescription,
    'يعمل على الكمبيوتر والجوال بكفاءة عالية.',
    `للتواصل: ${promo.contactPhone}`,
  ].join('\n');
}
