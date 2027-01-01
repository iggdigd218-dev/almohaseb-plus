import test from 'node:test';
import assert from 'node:assert/strict';
import {
  YEAR_END_WHATSAPP_PROMO,
  WHATSAPP_PROMO_VARIANTS,
  getWhatsAppPromoVariant,
  buildWhatsAppPromoCaption,
} from './whatsappPromo';

test('all WhatsApp promo variants include exact requested Arabic copy and phone number', () => {
  assert.ok(WHATSAPP_PROMO_VARIANTS.length >= 2);
  for (const variant of WHATSAPP_PROMO_VARIANTS) {
    assert.equal(variant.greeting, 'جمعتكم مباركة');
    assert.equal(variant.offerHeadline, 'عرض بمناسبة نهاية السنة');
    assert.equal(variant.offerDetails, 'تفعيل سنوي مجاناً');
    assert.equal(variant.contactPhone, '774190040');
    assert.ok(variant.title.includes('المحاسب سوفت'));
    assert.ok(variant.serviceDescription.includes('المبيعات'));
    assert.ok(variant.imagePath.startsWith('/src/assets/images/'));
    assert.ok(variant.downloadFileName.endsWith('.jpg'));
  }
});

test('getWhatsAppPromoVariant returns matching variant or defaults to primary', () => {
  const marble = getWhatsAppPromoVariant('marble-champagne-gold');
  assert.equal(marble.id, 'marble-champagne-gold');
  assert.equal(getWhatsAppPromoVariant('unknown-id').id, YEAR_END_WHATSAPP_PROMO.id);
});

test('buildWhatsAppPromoCaption formats clean RTL Arabic WhatsApp status text', () => {
  const caption = buildWhatsAppPromoCaption();
  assert.ok(caption.includes('جمعتكم مباركة'));
  assert.ok(caption.includes('عرض بمناسبة نهاية السنة'));
  assert.ok(caption.includes('تفعيل سنوي مجاناً'));
  assert.ok(caption.includes('المحاسب سوفت'));
  assert.ok(caption.includes('774190040'));
});
