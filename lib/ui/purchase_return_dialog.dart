import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/accounting.dart';
import '../core/format.dart';
import '../core/models.dart';
import '../core/sfx.dart';
import '../core/theme.dart';
import '../data/providers.dart';
import '../data/repository.dart';
import 'widgets.dart';
import '../core/l10n.dart';

const List<String> kPurchaseReturnReasons = <String>[
  'اتفاق سوق',
  'منتهي الصلاحية',
  'غير مطابق للمواصفات',
  'تالف مقبول للإرجاع من المورد',
];

/// نافذة موحدة لإنشاء مرتجع مشتريات للمورد (Purchase Return / Debit Note):
/// - مرتبط بفاتورة مشتريات أصلية ([originalPurchaseTx]) بسقف (المشترى − المُرجَع سابقاً)، أو
/// - مرتجع حر لمورد محدد ([presetSupplierId]).
Future<int?> openPurchaseReturnDialog(
  BuildContext context,
  WidgetRef ref, {
  Tx? originalPurchaseTx,
  int? presetSupplierId,
}) async {
  final repo = ref.read(repoProvider);
  final warehouses = await repo.warehouses();
  final cashboxes = await repo.cashboxes();
  final curs = ref.read(currenciesProvider).valueOrNull ?? kDefaultCurrencies;
  final accounts = (await repo.accounts())
      .where((a) => a.kind == AccountKind.supplier)
      .toList();
  final allItems = await repo.items();

  if (!context.mounted) return null;

  final linkedTx = (originalPurchaseTx != null && originalPurchaseTx.id != null)
      ? originalPurchaseTx
      : null;
  final isLinked = linkedTx != null;
  int? selectedSupplierId = linkedTx?.accountId ??
      presetSupplierId ??
      (accounts.isNotEmpty ? accounts.first.id : null);
  int? selectedWhId = linkedTx?.warehouseId ??
      (warehouses.isNotEmpty ? warehouses.first.id : null);
  int? selectedCashboxId = cashboxes.isNotEmpty ? cashboxes.first.id : null;
  bool refundCash = selectedSupplierId == null;
  String reason = kPurchaseReturnReasons.first;
  String currency = (linkedTx != null && linkedTx.currency.trim().isNotEmpty)
      ? linkedTx.currency.trim()
      : (curs.isNotEmpty ? curs.first.code : 'YER');
  final notesCtrl = TextEditingController();

  // لوضع الفاتورة المرتبطة: لكل سطر نحسب المتاح للإرجاع
  final linkedRows = <_LinkedReturnRow>[];
  if (linkedTx != null && linkedTx.id != null) {
    final origLines = await repo.transactionItems(linkedTx.id!);
    final usedBase =
        await repo.purchaseReturnUsedBaseQty(linkedTx.id!);
    // [R3-C06] حساب الرصيد المتبقي القابل للإرجاع كمجمع واحد لكل صنف
    // لمنع احتساب المرتجع السابق مرتين عند تكرار نفس الصنف في أكثر من سطر.
    final totalPurchasedByItem = <int, double>{};
    for (final l in origLines) {
      if (l.itemId == null || l.itemId! <= 0) continue;
      totalPurchasedByItem[l.itemId!] =
          (totalPurchasedByItem[l.itemId!] ?? 0.0) + l.baseQuantity;
    }
    final remainingPool = <int, double>{
      for (final e in totalPurchasedByItem.entries)
        e.key: (e.value - (usedBase[e.key] ?? 0.0)).clamp(0.0, e.value),
    };
    for (final l in origLines) {
      if (l.itemId == null || l.itemId! <= 0) continue;
      final factor = l.normalizedUnitFactor;
      final purchasedBase = l.baseQuantity;
      final pool = remainingPool[l.itemId!] ?? 0.0;
      final rowAvailable = pool < purchasedBase ? pool : purchasedBase;
      remainingPool[l.itemId!] = (pool - rowAvailable).clamp(0.0, pool);
      final maxQtyInUnit = factor > 0 ? rowAvailable / factor : rowAvailable;
      linkedRows.add(_LinkedReturnRow(
        line: l,
        maxQty: maxQtyInUnit,
        ctrl: TextEditingController(text: '0'),
      ));
    }
  }

  // لوضع المرتجع الحر
  final freeLines = <InvoiceLine>[];
  int? freeItemId = allItems.isNotEmpty ? allItems.first.id : null;
  final freeQtyCtrl = TextEditingController(text: '1');
  final freePriceCtrl = TextEditingController(
    text: allItems.isNotEmpty ? Fmt.qty(allItems.first.buyPrice) : '0',
  );

  // رصيد الأصناف في المخزن المحدد
  Map<int, double> whStocks = {};
  Future<void> reloadWhStocks(int? whId) async {
    if (whId == null) {
      whStocks = {};
      return;
    }
    try {
      final list = await repo.warehouseStocks(warehouseId: whId);
      whStocks = {for (final s in list) s.itemId: s.quantity};
    } catch (_) {
      whStocks = {};
    }
  }

  await reloadWhStocks(selectedWhId);
  if (!context.mounted) return null;

  int? createdTxId;

  await showDialog<void>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setS) {
        final curDef = curs.firstWhere(
          (c) => c.code.toUpperCase() == currency.toUpperCase(),
          orElse: () => kDefaultCurrencies.first,
        );
        final computedTotal = isLinked
            ? linkedRows.fold<double>(0.0, (s, r) {
                final q = Fmt.parseAmount(r.ctrl.text) ?? 0.0;
                return s + (q > 0 ? q * r.line.unitPrice : 0.0);
              })
            : freeLines.fold<double>(0.0, (s, l) => s + l.total);

        final isDamagedReason = reason.contains('تالف');

        return AlertDialog(
          title: Text(
            linkedTx != null
                ? 'مرتجع مشتريات — فاتورة #${linkedTx.reference}'
                : 'مرتجع مشتريات حر للمورد',
            style: const TextStyle(fontSize: 15.5, fontWeight: FontWeight.w900),
          ),
          content: SizedBox(
            width: 520,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (!isLinked) ...[
                    DropdownButtonFormField<int?>(
                      initialValue: selectedSupplierId,
                      isExpanded: true,
                      decoration: InputDecoration(
                        labelText: ctx.tr('المورد / تاجر الجملة'),
                        isDense: true,
                      ),
                      items: [
                        for (final a in accounts)
                          DropdownMenuItem<int?>(
                            value: a.id,
                            child: Text(
                              '${a.name} (${a.currency})',
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                      ],
                      onChanged: (v) {
                        setS(() {
                          selectedSupplierId = v;
                          final acc = accounts
                              .where((e) => e.id == v)
                              .firstOrNull;
                          if (acc != null && acc.currency.isNotEmpty) {
                            currency = acc.currency;
                          }
                        });
                      },
                    ),
                    const SizedBox(height: 10),
                  ],

                  if (warehouses.isNotEmpty) ...[
                    DropdownButtonFormField<int?>(
                      initialValue: selectedWhId,
                      isExpanded: true,
                      decoration: InputDecoration(
                        labelText: ctx.tr('المخزن الذي تُخصم منه البضاعة'),
                        isDense: true,
                      ),
                      items: [
                        for (final w in warehouses)
                          DropdownMenuItem<int?>(
                            value: w.id,
                            child: Text(w.name, overflow: TextOverflow.ellipsis),
                          ),
                      ],
                      onChanged: (v) async {
                        selectedWhId = v;
                        await reloadWhStocks(v);
                        setS(() {});
                      },
                    ),
                    const SizedBox(height: 10),
                  ],

                  // طريقة التسوية المالية
                  SegmentedButton<bool>(
                    segments: [
                      ButtonSegment<bool>(
                        value: false,
                        icon: const Icon(Icons.account_balance_wallet_outlined, size: 16),
                        label: Text(ctx.tr('خصم من الذمة'), style: const TextStyle(fontSize: 12)),
                      ),
                      ButtonSegment<bool>(
                        value: true,
                        icon: const Icon(Icons.payments_outlined, size: 16),
                        label: Text(ctx.tr('استرداد نقدي'), style: const TextStyle(fontSize: 12)),
                      ),
                    ],
                    selected: {refundCash},
                    onSelectionChanged: (s) {
                      setS(() => refundCash = s.first);
                    },
                  ),
                  if (refundCash && cashboxes.isNotEmpty) ...[
                    const SizedBox(height: 10),
                    DropdownButtonFormField<int?>(
                      initialValue: selectedCashboxId,
                      isExpanded: true,
                      decoration: InputDecoration(
                        labelText: ctx.tr('الصندوق المستلم للنقد'),
                        isDense: true,
                      ),
                      items: [
                        for (final cb in cashboxes)
                          DropdownMenuItem<int?>(
                            value: cb.id,
                            child: Text(
                              '${cb.name} (${cb.currency})',
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                      ],
                      onChanged: (v) => setS(() => selectedCashboxId = v),
                    ),
                  ],
                  const SizedBox(height: 10),

                  DropdownButtonFormField<String>(
                    initialValue: reason,
                    isExpanded: true,
                    decoration: InputDecoration(
                      labelText: ctx.tr('سبب الإرجاع'),
                      isDense: true,
                    ),
                    items: [
                      for (final r in kPurchaseReturnReasons)
                        DropdownMenuItem<String>(value: r, child: Text(r)),
                    ],
                    onChanged: (v) {
                      if (v != null) setS(() => reason = v);
                    },
                  ),
                  if (isDamagedReason) ...[
                    const SizedBox(height: 6),
                    Container(
                      padding: const EdgeInsets.all(8),
                      decoration: BoxDecoration(
                        color: Colors.amber.withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(
                          color: Colors.amber.shade700.withValues(alpha: 0.4),
                        ),
                      ),
                      child: const Text(
                        'ملاحظة: البضاعة التالفة غير المقبولة للإرجاع من المورد تُعالج عبر تسوية/إتلاف مخزون وليس كمرتجع مورد.',
                        style: TextStyle(fontSize: 11.5),
                      ),
                    ),
                  ],

                  const Divider(height: 20),

                  if (isLinked) ...[
                    const Text(
                      'أصناف الفاتورة المتاحة للإرجاع:',
                      style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w800),
                    ),
                    const SizedBox(height: 6),
                    if (linkedRows.isEmpty)
                      Text(ctx.tr('لا توجد أصناف متاحة للإرجاع.'))
                    else
                      for (final r in linkedRows) ...[
                        Builder(
                          builder: (_) {
                            final itemWhAvail = whStocks[r.line.itemId] ?? 0.0;
                            final factor = r.line.normalizedUnitFactor;
                            final maxByWh = factor > 0
                                ? itemWhAvail / factor
                                : itemWhAvail;
                            return Container(
                              margin: const EdgeInsets.only(bottom: 8),
                              padding: const EdgeInsets.all(8),
                              decoration: BoxDecoration(
                                color: AppColors.surface2Of(ctx),
                                borderRadius: BorderRadius.circular(8),
                              ),
                              child: Row(
                                children: [
                                  Expanded(
                                    flex: 5,
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          r.line.name,
                                          style: const TextStyle(
                                              fontWeight: FontWeight.w800,
                                              fontSize: 12.5),
                                        ),
                                        Text(
                                          'السعر: ${Fmt.moneyFor(r.line.unitPrice, curDef)} · المتاح من الفاتورة: ${Fmt.qty(r.maxQty)} ${r.line.unit} · بالمخزن: ${Fmt.qty(maxByWh)}',
                                          style: TextStyle(
                                            fontSize: 11,
                                            color: AppColors.text2Of(ctx),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  SizedBox(
                                    width: 78,
                                    child: TextField(
                                      controller: r.ctrl,
                                      enabled: r.maxQty > 0,
                                      keyboardType:
                                          const TextInputType.numberWithOptions(
                                              decimal: true),
                                      decoration: InputDecoration(
                                        labelText: ctx.tr('كمية'),
                                        isDense: true,
                                      ),
                                      onChanged: (_) => setS(() {}),
                                    ),
                                  ),
                                ],
                              ),
                            );
                          },
                        ),
                      ],
                  ] else ...[
                    Row(
                      children: [
                        Expanded(
                          flex: 5,
                          child: DropdownButtonFormField<int?>(
                            initialValue: freeItemId,
                            isExpanded: true,
                            decoration: InputDecoration(
                              labelText: ctx.tr('الصنف'),
                              isDense: true,
                            ),
                            items: [
                              for (final it in allItems)
                                DropdownMenuItem<int?>(
                                  value: it.id,
                                  child: Text(
                                    '${it.name} (${Fmt.qty(whStocks[it.id] ?? 0.0)})',
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                            ],
                            onChanged: (v) {
                              setS(() {
                                freeItemId = v;
                                final it = allItems
                                    .where((e) => e.id == v)
                                    .firstOrNull;
                                if (it != null) {
                                  freePriceCtrl.text = Fmt.qty(it.buyPrice);
                                }
                              });
                            },
                          ),
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          flex: 2,
                          child: TextField(
                            controller: freeQtyCtrl,
                            keyboardType: const TextInputType.numberWithOptions(
                                decimal: true),
                            decoration: InputDecoration(
                              labelText: ctx.tr('الكمية'),
                              isDense: true,
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          flex: 3,
                          child: TextField(
                            controller: freePriceCtrl,
                            keyboardType: const TextInputType.numberWithOptions(
                                decimal: true),
                            decoration: InputDecoration(
                              labelText: ctx.tr('سعر الإرجاع'),
                              isDense: true,
                            ),
                          ),
                        ),
                        IconButton(
                          icon: const Icon(Icons.add_circle_rounded),
                          color: AppColors.primaryOf(ctx),
                          onPressed: () {
                            final it = allItems
                                .where((e) => e.id == freeItemId)
                                .firstOrNull;
                            if (it == null) return;
                            final q = Fmt.parseAmount(freeQtyCtrl.text) ?? 0.0;
                            final p =
                                Fmt.parseAmount(freePriceCtrl.text) ?? 0.0;
                            if (q <= 0) {
                              showSnack(ctx, 'أدخل كمية أكبر من صفر.',
                                  error: true);
                              return;
                            }
                            final avail = whStocks[it.id] ?? 0.0;
                            if (q > avail) {
                              showSnack(
                                ctx,
                                'الكمية المطلوبة تتجاوز المتاح بالمخزن (${Fmt.qty(avail)}).',
                                error: true,
                              );
                              return;
                            }
                            setS(() {
                              freeLines.add(InvoiceLine(
                                itemId: it.id,
                                name: it.name,
                                unit: it.unit,
                                quantity: q,
                                unitPrice: p,
                                total: q * p,
                                costPrice: p,
                                costCurrency: currency,
                                unitFactor: 1.0,
                              ));
                              freeQtyCtrl.text = '1';
                            });
                          },
                        ),
                      ],
                    ),
                    if (freeLines.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      for (var i = 0; i < freeLines.length; i++)
                        ListTile(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          title: Text(freeLines[i].name),
                          subtitle: Text(
                            '${Fmt.qty(freeLines[i].quantity)} ${freeLines[i].unit} × ${Fmt.moneyFor(freeLines[i].unitPrice, curDef)}',
                          ),
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                '${Fmt.moneyFor(freeLines[i].total, curDef)} ${curDef.symbol}',
                                style: const TextStyle(
                                    fontWeight: FontWeight.w800),
                              ),
                              IconButton(
                                icon: const Icon(Icons.close, size: 16),
                                onPressed: () =>
                                    setS(() => freeLines.removeAt(i)),
                              ),
                            ],
                          ),
                        ),
                    ],
                  ],

                  const SizedBox(height: 10),
                  TextField(
                    controller: notesCtrl,
                    decoration: InputDecoration(
                      labelText: ctx.tr('ملاحظات إضافية (اختياري)'),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 12),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      const Text(
                        'إجمالي المرتجع:',
                        style: TextStyle(fontWeight: FontWeight.w800),
                      ),
                      Text(
                        '${Fmt.moneyFor(computedTotal, curDef)} ${curDef.symbol}',
                        style: TextStyle(
                          fontSize: 15.5,
                          fontWeight: FontWeight.w900,
                          color: AppColors.dangerOf(ctx),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(ctx.tr('إلغاء')),
            ),
            FilledButton.icon(
              icon: const Icon(Icons.assignment_return_outlined, size: 18),
              label: Text(ctx.tr('اعتماد مرتجع المشتريات')),
              onPressed: () async {
                final submitLines = <InvoiceLine>[];
                if (isLinked) {
                  for (final r in linkedRows) {
                    final q = Fmt.parseAmount(r.ctrl.text) ?? 0.0;
                    if (q <= 0) continue;
                    if (Fmt.moneyGt(q, r.maxQty)) {
                      showSnack(
                        ctx,
                        'كمية «${r.line.name}» تتجاوز المتاح للإرجاع من الفاتورة (${Fmt.qty(r.maxQty)}).',
                        error: true,
                      );
                      return;
                    }
                    submitLines.add(InvoiceLine(
                      itemId: r.line.itemId,
                      name: r.line.name,
                      unit: r.line.unit,
                      quantity: q,
                      unitPrice: r.line.unitPrice,
                      total: q * r.line.unitPrice,
                      costPrice: r.line.costPrice,
                      costCurrency: currency,
                      unitFactor: r.line.normalizedUnitFactor,
                    ));
                  }
                } else {
                  submitLines.addAll(freeLines);
                }
                if (submitLines.isEmpty) {
                  showSnack(ctx, 'حدد كمية لصنف واحد على الأقل للإرجاع.',
                      error: true);
                  return;
                }
                try {
                  createdTxId = await repo.createPurchaseReturn(
                    originalPurchaseTx: originalPurchaseTx,
                    supplierId: selectedSupplierId,
                    warehouseId: selectedWhId,
                    cashboxId: refundCash ? selectedCashboxId : null,
                    refundCash: refundCash,
                    items: submitLines,
                    currency: currency,
                    reason: reason,
                    notes: notesCtrl.text.trim(),
                  );
                  Sfx.success();
                  bump(ref);
                  if (ctx.mounted) Navigator.pop(ctx);
                } catch (e) {
                  if (ctx.mounted) showSnack(ctx, '$e', error: true);
                }
              },
            ),
          ],
        );
      },
    ),
  );

  notesCtrl.dispose();
  freeQtyCtrl.dispose();
  freePriceCtrl.dispose();
  for (final r in linkedRows) {
    r.ctrl.dispose();
  }
  return createdTxId;
}

class _LinkedReturnRow {
  final InvoiceLine line;
  final double maxQty;
  final TextEditingController ctrl;

  _LinkedReturnRow({
    required this.line,
    required this.maxQty,
    required this.ctrl,
  });
}
