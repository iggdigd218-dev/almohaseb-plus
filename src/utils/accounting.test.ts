import test from 'node:test';
import assert from 'node:assert/strict';
import {
  normalizeArabicText,
  computeAccountBalance,
  computeCartTotals,
  computeInventoryValuation,
} from './accounting';

test('normalizeArabicText normalizes hamza, ta marbuta, and Eastern Arabic digits', () => {
  assert.equal(normalizeArabicText('أحمد مُحَمَّد ١٢٣'), 'احمد محمد 123');
  assert.equal(normalizeArabicText('فاتورة مبيعات آجل'), 'فاتوره مبيعات اجل');
});

test('computeAccountBalance aggregates opening balance with debits and credits', () => {
  const balance = computeAccountBalance(
    { id: 2, opening_balance: 50000 },
    [
      { account_id: 2, type: 'debit', amount: 30000 },
      { account_id: 2, type: 'credit', amount: 15000 },
      { account_id: 99, type: 'debit', amount: 99999 },
    ]
  );
  assert.equal(balance, 65000);
});

test('computeCartTotals calculates fixed and percentage discounts without negative totals', () => {
  const percentRes = computeCartTotals({
    lines: [
      { quantity: 2, unitPrice: 500 },
      { quantity: 1, unitPrice: 1000 },
    ],
    discountType: 'percent',
    discountValue: 10,
    paidAmount: 1200,
  });
  assert.equal(percentRes.subtotal, 2000);
  assert.equal(percentRes.discountAmount, 200);
  assert.equal(percentRes.netTotal, 1800);
  assert.equal(percentRes.remainingDebt, 600);

  const clampedRes = computeCartTotals({
    lines: [{ quantity: 1, unitPrice: 500 }],
    discountType: 'fixed',
    discountValue: 900,
    paidAmount: 0,
  });
  assert.equal(clampedRes.discountAmount, 500);
  assert.equal(clampedRes.netTotal, 0);
});

test('computeInventoryValuation computes cost, retail value, and expected profit', () => {
  const res = computeInventoryValuation([
    { quantity: 10, buy_price: 350, sell_price: 500 },
    { quantity: 5, buy_price: 600, sell_price: 800 },
  ]);
  assert.equal(res.costValue, 6500);
  assert.equal(res.retailValue, 9000);
  assert.equal(res.expectedProfit, 2500);
});
