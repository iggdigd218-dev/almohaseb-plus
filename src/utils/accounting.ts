import type { Account, Item, Transaction } from '../types';

export function normalizeArabicText(value: string): string {
  return value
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
}

export function computeAccountBalance(
  account: Pick<Account, 'id' | 'opening_balance'>,
  transactions: Array<Pick<Transaction, 'account_id' | 'type' | 'amount'>>
): number {
  let delta = 0;
  for (const tx of transactions) {
    if (tx.account_id !== account.id) continue;
    if (tx.type === 'debit' || tx.type === 'inflow') {
      delta += Number(tx.amount) || 0;
    } else if (tx.type === 'credit' || tx.type === 'outflow') {
      delta -= Number(tx.amount) || 0;
    }
  }
  return (Number(account.opening_balance) || 0) + delta;
}

export function computeCartTotals(params: {
  lines: Array<{ quantity: number; unitPrice: number }>;
  discountType: 'fixed' | 'percent';
  discountValue: number;
  paidAmount?: number;
}): {
  subtotal: number;
  discountAmount: number;
  netTotal: number;
  remainingDebt: number;
} {
  const subtotal = params.lines.reduce((sum, line) => {
    const qty = Math.max(0, Number(line.quantity) || 0);
    const price = Math.max(0, Number(line.unitPrice) || 0);
    return sum + qty * price;
  }, 0);

  let rawDiscount = 0;
  if (params.discountType === 'percent') {
    const pct = Math.min(100, Math.max(0, Number(params.discountValue) || 0));
    rawDiscount = (subtotal * pct) / 100;
  } else {
    rawDiscount = Math.max(0, Number(params.discountValue) || 0);
  }

  const discountAmount = Math.min(subtotal, rawDiscount);
  const netTotal = Math.max(0, subtotal - discountAmount);
  const paid = Math.max(0, Number(params.paidAmount) || 0);
  const remainingDebt = Math.max(0, netTotal - paid);

  return {
    subtotal,
    discountAmount,
    netTotal,
    remainingDebt,
  };
}

export function computeInventoryValuation(
  items: Array<Pick<Item, 'quantity' | 'buy_price' | 'sell_price'>>
): { costValue: number; retailValue: number; expectedProfit: number } {
  let costValue = 0;
  let retailValue = 0;
  for (const item of items) {
    const qty = Math.max(0, Number(item.quantity) || 0);
    costValue += qty * (Number(item.buy_price) || 0);
    retailValue += qty * (Number(item.sell_price) || 0);
  }
  return {
    costValue,
    retailValue,
    expectedProfit: retailValue - costValue,
  };
}
