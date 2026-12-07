import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/accounting.dart';
import '../core/format.dart';
import '../core/models.dart';
import '../core/sfx.dart';
import '../core/theme.dart';
import '../data/providers.dart';
import '../data/repository.dart';
import 'account_form.dart';
import 'barcode_scanner.dart';
import 'inventory_screen.dart' show openItemForm;
import 'widgets.dart';

class _DraftPurchaseLine {
  final Item item;
  final TextEditingController qtyCtrl;
  final TextEditingController buyCtrl;
  final TextEditingController sellCtrl;
  String expiryDate;

  _DraftPurchaseLine({
    required this.item,
    double qty = 1,
    double? buyPrice,
    double? sellPrice,
    this.expiryDate = '',
  })  : qtyCtrl = TextEditingController(text: _fmt(qty)),
        buyCtrl = TextEditingController(text: _fmt(buyPrice ?? item.buyPrice)),
        sellCtrl =
            TextEditingController(text: _fmt(sellPrice ?? item.sellPrice));

  static String _fmt(double v) =>
      v == v.roundToDouble() ? '${v.toInt()}' : '$v';

  double get qty => Fmt.parseAmount(qtyCtrl.text) ?? 0;
  double get buyPrice => Fmt.parseAmount(buyCtrl.text) ?? 0;
  double get sellPrice => Fmt.parseAmount(sellCtrl.text) ?? 0;
  double get subtotal => qty * buyPrice;

  void dispose() {
    qtyCtrl.dispose();
    buyCtrl.dispose();
    sellCtrl.dispose();
  }
}

/// شاشة إدخال بضاعة الجملة والمشتريات وسجل الفواتير.
class PurchasesScreen extends ConsumerStatefulWidget {
  const PurchasesScreen({super.key});

  @override
  ConsumerState<PurchasesScreen> createState() => _PurchasesScreenState();
}

class _PurchasesScreenState extends ConsumerState<PurchasesScreen>
    with SingleTickerProviderStateMixin {
  late final TabController _tabs;

  final List<_DraftPurchaseLine> _lines = [];
  int? _supplierId;
  String _paymentMode = 'cash'; // cash | credit | partial
  final _paidCtrl = TextEditingController();
  final _refCtrl = TextEditingController();
  final _notesCtrl = TextEditingController();
  String _currency = 'YER';
  DateTime _date = DateTime.now();
  bool _updateCost = true;
  bool _updateSell = false;
  bool _saving = false;

  String _historyQuery = '';

  @override
  void initState() {
    super.initState();
    _tabs = TabController(length: 2, vsync: this);
    _paidCtrl.addListener(() {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _tabs.dispose();
    _paidCtrl.dispose();
    _refCtrl.dispose();
    _notesCtrl.dispose();
    for (final l in _lines) {
      l.dispose();
    }
    super.dispose();
  }

  double get _total => _lines.fold<double>(0, (s, l) => s + l.subtotal);

  void _addOrIncrementItem(Item it) {
    final idx = _lines.indexWhere((l) => l.item.id == it.id);
    setState(() {
      if (idx >= 0) {
        final existing = _lines[idx];
        final next = existing.qty + 1;
        existing.qtyCtrl.text =
            next == next.roundToDouble() ? '${next.toInt()}' : '$next';
      } else {
        final line = _DraftPurchaseLine(
          item: it,
          expiryDate: it.expiryDate,
        );
        line.qtyCtrl.addListener(() {
          if (mounted) setState(() {});
        });
        line.buyCtrl.addListener(() {
          if (mounted) setState(() {});
        });
        _lines.add(line);
      }
    });
    Sfx.click();
  }

  Future<void> _openItemPicker() async {
    final allItems = await ref.read(repoProvider).items();
    if (!mounted) return;
    var query = '';
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) {
          final q = query.trim().toLowerCase();
          final filtered = q.isEmpty
              ? allItems
              : allItems
                  .where((it) =>
                      it.name.toLowerCase().contains(q) ||
                      it.sku.toLowerCase().contains(q) ||
                      '${it.plu ?? ''}'.contains(q))
                  .toList();
          return SizedBox(
            height: MediaQuery.sizeOf(ctx).height * 0.78,
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                  child: Row(
                    children: [
                      const Expanded(
                        child: Text(
                          'إضافة صنف لفاتورة المشتريات',
                          style: TextStyle(
                            fontSize: 15.5,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                      ),
                      TextButton.icon(
                        onPressed: () async {
                          Navigator.pop(ctx);
                          await openItemForm(context, ref);
                          bump(ref);
                        },
                        icon: const Icon(Icons.add, size: 18),
                        label: const Text('صنف جديد'),
                      ),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: TextField(
                    autofocus: true,
                    decoration: InputDecoration(
                      hintText: 'ابحث باسم الصنف أو الباركود...',
                      prefixIcon: const Icon(Icons.search, size: 19),
                      isDense: true,
                      suffixIcon: IconButton(
                        tooltip: 'مسح باركود',
                        icon: const Icon(Icons.qr_code_scanner, size: 19),
                        onPressed: () async {
                          final code = await scanBarcode(ctx);
                          if (code != null && code.isNotEmpty) {
                            setModalState(() => query = code);
                          }
                        },
                      ),
                    ),
                    onChanged: (v) => setModalState(() => query = v),
                  ),
                ),
                const SizedBox(height: 8),
                Expanded(
                  child: filtered.isEmpty
                      ? const EmptyState(
                          icon: Icons.inventory_2_outlined,
                          title: 'لا توجد أصناف مطابقة',
                          message: 'أنشئ صنفاً جديداً أو جرّب كلمة أخرى.',
                        )
                      : ListView.separated(
                          padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
                          itemCount: filtered.length,
                          separatorBuilder: (_, __) =>
                              const SizedBox(height: 6),
                          itemBuilder: (_, i) {
                            final it = filtered[i];
                            final inCart = _lines.any((l) => l.item.id == it.id);
                            final isRestaurant =
                                ref.read(isRestaurantActivityProvider);
                            return ListTile(
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(12),
                                side: BorderSide(
                                  color: inCart
                                      ? AppColors.primaryOf(ctx)
                                      : AppColors.borderOf(ctx),
                                ),
                              ),
                              title: Text(
                                it.name,
                                style: const TextStyle(
                                  fontWeight: FontWeight.w800,
                                  fontSize: 14,
                                ),
                              ),
                              subtitle: Text(
                                isRestaurant
                                    ? 'شراء حالي: ${Fmt.money(it.buyPrice, 0)}'
                                    : 'متوفر: ${Fmt.qty(it.quantity)} ${it.unit} · شراء حالي: ${Fmt.money(it.buyPrice, 0)}',
                                style: const TextStyle(fontSize: 12),
                              ),
                              trailing: FilledButton.tonal(
                                onPressed: () {
                                  _addOrIncrementItem(it);
                                  setModalState(() {});
                                },
                                child: Text(inCart ? '+ زيادة' : '+ إضافة'),
                              ),
                            );
                          },
                        ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  Future<void> _saveInvoice() async {
    if (_saving) return;
    if (_lines.isEmpty) {
      showSnack(context, 'أضف صنفاً واحداً على الأقل للفاتورة.', error: true);
      return;
    }
    if ((_paymentMode == 'credit' || _paymentMode == 'partial') &&
        _supplierId == null) {
      showSnack(
        context,
        'اختر المورد عند الشراء الآجل أو الدفع الجزئي.',
        error: true,
      );
      return;
    }
    final inputs = <PurchaseLineInput>[];
    for (final l in _lines) {
      if (l.item.id == null) continue;
      if (l.qty <= 0) {
        showSnack(context, 'أدخل كمية صحيحة للصنف «${l.item.name}».', error: true);
        return;
      }
      if (l.buyPrice < 0) {
        showSnack(context, 'سعر الشراء غير صالح للصنف «${l.item.name}».', error: true);
        return;
      }
      inputs.add(PurchaseLineInput(
        itemId: l.item.id!,
        name: l.item.name,
        unit: l.item.unit,
        quantity: l.qty,
        buyPrice: l.buyPrice,
        sellPrice: _updateSell ? l.sellPrice : null,
        expiryDate: l.expiryDate.trim().isEmpty ? null : l.expiryDate.trim(),
      ));
    }

    final total = _total;
    final paid =
        _paymentMode == 'partial' ? (Fmt.parseAmount(_paidCtrl.text) ?? 0) : 0.0;
    if (_paymentMode == 'partial' && (paid <= 0 || paid >= total)) {
      showSnack(
        context,
        'في الدفع الجزئي يجب أن يكون المدفوع أكبر من 0 وأقل من الإجمالي.',
        error: true,
      );
      return;
    }

    setState(() => _saving = true);
    try {
      final repo = ref.read(repoProvider);
      await repo.savePurchaseInvoice(
        supplierId: _supplierId,
        paymentMode: _paymentMode,
        paidAmount: paid,
        lines: inputs,
        date: _date,
        currency: _currency,
        reference: _refCtrl.text.trim(),
        notes: _notesCtrl.text.trim(),
        updateItemCost: _updateCost,
        updateItemSellPrice: _updateSell,
      );
      bump(ref);
      Sfx.opCreated();
      if (!mounted) return;
      setState(() {
        for (final l in _lines) {
          l.dispose();
        }
        _lines.clear();
        _paidCtrl.clear();
        _refCtrl.clear();
        _notesCtrl.clear();
      });
      showSnack(context, 'تم تسجيل فاتورة المشتريات وتحديث المخزون بنجاح ✅');
    } catch (e) {
      Sfx.error();
      if (mounted) {
        showSnack(
          context,
          e is StateError ? e.message : 'تعذّر حفظ فاتورة المشتريات: $e',
          error: true,
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Container(
          color: AppColors.surfaceOf(context),
          child: TabBar(
            controller: _tabs,
            tabs: const [
              Tab(
                icon: Icon(Icons.add_shopping_cart_rounded, size: 18),
                text: 'فاتورة مشتريات جديدة',
              ),
              Tab(
                icon: Icon(Icons.receipt_long_outlined, size: 18),
                text: 'سجل المشتريات',
              ),
            ],
          ),
        ),
        Expanded(
          child: TabBarView(
            controller: _tabs,
            children: [
              _buildNewInvoiceTab(),
              _buildHistoryTab(),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildNewInvoiceTab() {
    final allAccounts =
        ref.watch(allAccountsProvider).valueOrNull ?? const <Account>[];
    final suppliers =
        allAccounts.where((a) => a.kind == AccountKind.supplier).toList();
    final curs =
        ref.watch(currenciesProvider).valueOrNull ?? kDefaultCurrencies;
    final activeCur = curs.firstWhere(
      (c) => c.code == _currency,
      orElse: () => curs.first,
    );
    final total = _total;
    final paid = Fmt.parseAmount(_paidCtrl.text) ?? 0;
    final remaining = (total - paid).clamp(0.0, double.infinity);

    return Column(
      children: [
        Expanded(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(14, 12, 14, 24),
            children: [
              // 1) بطاقة المورد وطريقة الدفع
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          Icon(Icons.local_shipping_outlined,
                              size: 19, color: AppColors.primaryOf(context)),
                          const SizedBox(width: 8),
                          const Expanded(
                            child: Text(
                              'بيانات المورد والدفع',
                              style: TextStyle(
                                fontWeight: FontWeight.w800,
                                fontSize: 14.5,
                              ),
                            ),
                          ),
                          TextButton.icon(
                            style: TextButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                            ),
                            onPressed: () async {
                              final created = await openAccountForm(
                                context,
                                ref,
                                presetKind: AccountKind.supplier,
                              );
                              if (created) bump(ref);
                            },
                            icon: const Icon(Icons.person_add_alt_1_outlined,
                                size: 16),
                            label: const Text('+ مورد جديد',
                                style: TextStyle(fontSize: 12)),
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      DropdownButtonFormField<int?>(
                        initialValue: suppliers.any((s) => s.id == _supplierId)
                            ? _supplierId
                            : null,
                        isExpanded: true,
                        decoration: const InputDecoration(
                          labelText: 'التاجر / المورد',
                          isDense: true,
                          prefixIcon: Icon(Icons.store_outlined, size: 19),
                        ),
                        items: [
                          const DropdownMenuItem<int?>(
                            value: null,
                            child: Text('شراء نقدي مباشر (بدون مورد)'),
                          ),
                          for (final s in suppliers)
                            DropdownMenuItem<int?>(
                              value: s.id,
                              child: Text(
                                '${s.name} (${s.currency})',
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                        ],
                        onChanged: (v) {
                          setState(() {
                            _supplierId = v;
                            if (v != null) {
                              final sup =
                                  suppliers.where((s) => s.id == v).firstOrNull;
                              if (sup != null) _currency = sup.currency;
                            }
                          });
                        },
                      ),
                      const SizedBox(height: 12),
                      SegmentedButton<String>(
                        segments: const [
                          ButtonSegment(value: 'cash', label: Text('نقداً')),
                          ButtonSegment(value: 'credit', label: Text('آجل')),
                          ButtonSegment(
                              value: 'partial', label: Text('دفع جزئي')),
                        ],
                        selected: {_paymentMode},
                        onSelectionChanged: (s) =>
                            setState(() => _paymentMode = s.first),
                      ),
                      if (_paymentMode == 'partial') ...[
                        const SizedBox(height: 10),
                        Row(
                          children: [
                            Expanded(
                              child: TextField(
                                controller: _paidCtrl,
                                keyboardType:
                                    const TextInputType.numberWithOptions(
                                        decimal: true),
                                inputFormatters: const [ThousandsFormatter()],
                                decoration: const InputDecoration(
                                  labelText: 'المدفوع مقدماً *',
                                  isDense: true,
                                  prefixIcon:
                                      Icon(Icons.payments_outlined, size: 18),
                                ),
                              ),
                            ),
                            const SizedBox(width: 10),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 12, vertical: 10),
                              decoration: BoxDecoration(
                                color: AppColors.dangerOf(context)
                                    .withValues(alpha: 0.08),
                                borderRadius: BorderRadius.circular(10),
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.end,
                                children: [
                                  const Text(
                                    'المتبقي للمورد',
                                    style: TextStyle(fontSize: 10.5),
                                  ),
                                  Text(
                                    Fmt.moneyFor(remaining, activeCur),
                                    style: TextStyle(
                                      fontSize: 13.5,
                                      fontWeight: FontWeight.w900,
                                      color: AppColors.dangerOf(context),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ],
                      const SizedBox(height: 10),
                      Row(
                        children: [
                          Expanded(
                            child: InkWell(
                              borderRadius: BorderRadius.circular(10),
                              onTap: () async {
                                final d = await showDatePicker(
                                  context: context,
                                  initialDate: _date,
                                  firstDate: DateTime(2015),
                                  lastDate: DateTime(2100),
                                );
                                if (d != null) setState(() => _date = d);
                              },
                              child: InputDecorator(
                                decoration: const InputDecoration(
                                  labelText: 'التاريخ',
                                  isDense: true,
                                  prefixIcon:
                                      Icon(Icons.event_outlined, size: 18),
                                ),
                                child: Text(Fmt.date(_date)),
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: DropdownButtonFormField<String>(
                              initialValue:
                                  curs.any((c) => c.code == _currency)
                                      ? _currency
                                      : curs.first.code,
                              isExpanded: true,
                              decoration: const InputDecoration(
                                labelText: 'العملة',
                                isDense: true,
                              ),
                              items: curs
                                  .map((c) => DropdownMenuItem(
                                        value: c.code,
                                        child: Text('${c.symbol} ${c.code}'),
                                      ))
                                  .toList(),
                              onChanged: (v) {
                                if (v != null) setState(() => _currency = v);
                              },
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Row(
                        children: [
                          Expanded(
                            child: TextField(
                              controller: _refCtrl,
                              decoration: const InputDecoration(
                                labelText: 'رقم فاتورة المورد (اختياري)',
                                isDense: true,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: TextField(
                              controller: _notesCtrl,
                              decoration: const InputDecoration(
                                labelText: 'ملاحظات',
                                isDense: true,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 8,
                        children: [
                          FilterChip(
                            selected: _updateCost,
                            onSelected: (v) => setState(() => _updateCost = v),
                            label: const Text('تحديث تكلفة الشراء للصنف',
                                style: TextStyle(fontSize: 11.5)),
                          ),
                          FilterChip(
                            selected: _updateSell,
                            onSelected: (v) => setState(() => _updateSell = v),
                            label: const Text('تحديث سعر البيع',
                                style: TextStyle(fontSize: 11.5)),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 12),

              // 2) أزرار إضافة أصناف
              Row(
                children: [
                  Expanded(
                    child: FilledButton.tonalIcon(
                      onPressed: _openItemPicker,
                      icon: const Icon(Icons.add_box_outlined),
                      label: const Text('إضافة أصناف للفاتورة'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  IconButton.filledTonal(
                    tooltip: 'مسح باركود الصنف',
                    onPressed: () async {
                      final code = await scanBarcode(context);
                      if (code == null || code.isEmpty) return;
                      final all = await ref.read(repoProvider).items(q: code);
                      if (!mounted) return;
                      if (all.isEmpty) {
                        showSnack(context, 'لم يُعثر على صنف بالباركود $code',
                            error: true);
                        return;
                      }
                      _addOrIncrementItem(all.first);
                    },
                    icon: const Icon(Icons.qr_code_scanner_rounded),
                  ),
                ],
              ),
              const SizedBox(height: 10),

              if (_lines.isEmpty)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 28),
                  child: EmptyState(
                    icon: Icons.inventory_2_outlined,
                    title: 'لم تُضف أصناف بعد',
                    message:
                        'اضغط «إضافة أصناف للفاتورة» أو امسح الباركود لإدخال بضاعة الجملة.',
                  ),
                )
              else
                for (var i = 0; i < _lines.length; i++)
                  _buildLineCard(i, _lines[i], activeCur),
            ],
          ),
        ),
        SafeArea(
          top: false,
          child: Container(
            padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
            decoration: BoxDecoration(
              color: AppColors.surfaceOf(context),
              border: Border(top: BorderSide(color: AppColors.borderOf(context))),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        '${_lines.length} أصناف · إجمالي الفاتورة',
                        style: TextStyle(
                          fontSize: 11.5,
                          color: AppColors.text2Of(context),
                        ),
                      ),
                      Text(
                        '${Fmt.moneyFor(total, activeCur)} ${activeCur.symbol}',
                        style: TextStyle(
                          fontSize: 17,
                          fontWeight: FontWeight.w900,
                          color: AppColors.primaryOf(context),
                        ),
                      ),
                    ],
                  ),
                ),
                FilledButton.icon(
                  onPressed: _saving ? null : _saveInvoice,
                  icon: _saving
                      ? const SizedBox(
                          width: 17,
                          height: 17,
                          child: CircularProgressIndicator(
                              strokeWidth: 2, color: Colors.white),
                        )
                      : const Icon(Icons.check_circle_outline),
                  label: Text(_saving ? 'جارٍ الترحيل...' : 'حفظ المشتريات'),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildLineCard(int idx, _DraftPurchaseLine l, CurrencyDef cur) {
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    '${idx + 1}. ${l.item.name} (${l.item.unit})',
                    style: const TextStyle(
                      fontWeight: FontWeight.w800,
                      fontSize: 14,
                    ),
                  ),
                ),
                Text(
                  '${Fmt.moneyFor(l.subtotal, cur)} ${cur.symbol}',
                  style: TextStyle(
                    fontWeight: FontWeight.w900,
                    color: AppColors.primaryOf(context),
                  ),
                ),
                IconButton(
                  visualDensity: VisualDensity.compact,
                  icon: Icon(Icons.delete_outline,
                      size: 19, color: AppColors.dangerOf(context)),
                  onPressed: () {
                    setState(() {
                      _lines.removeAt(idx).dispose();
                    });
                  },
                ),
              ],
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: l.qtyCtrl,
                    keyboardType:
                        const TextInputType.numberWithOptions(decimal: true),
                    decoration: const InputDecoration(
                      labelText: 'الكمية',
                      isDense: true,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: TextField(
                    controller: l.buyCtrl,
                    keyboardType:
                        const TextInputType.numberWithOptions(decimal: true),
                    inputFormatters: const [ThousandsFormatter()],
                    decoration: const InputDecoration(
                      labelText: 'سعر الشراء',
                      isDense: true,
                    ),
                  ),
                ),
                if (_updateSell) ...[
                  const SizedBox(width: 8),
                  Expanded(
                    child: TextField(
                      controller: l.sellCtrl,
                      keyboardType:
                          const TextInputType.numberWithOptions(decimal: true),
                      inputFormatters: const [ThousandsFormatter()],
                      decoration: const InputDecoration(
                        labelText: 'سعر البيع',
                        isDense: true,
                      ),
                    ),
                  ),
                ],
              ],
            ),
            if (!ref.watch(isRestaurantActivityProvider)) ...[
              const SizedBox(height: 6),
              Row(
                children: [
                  ActionChip(
                    visualDensity: VisualDensity.compact,
                    avatar: const Icon(Icons.event_outlined, size: 15),
                    label: Text(
                      l.expiryDate.isEmpty
                          ? 'صلاحية (اختياري)'
                          : 'صلاحية: ${l.expiryDate}',
                      style: const TextStyle(fontSize: 11),
                    ),
                    onPressed: () async {
                      final initial = safeParseNullableDateTime(l.expiryDate) ??
                          DateTime.now().add(const Duration(days: 180));
                      final picked = await showDatePicker(
                        context: context,
                        initialDate: initial,
                        firstDate: DateTime(2020),
                        lastDate: DateTime(2100),
                      );
                      if (picked != null && mounted) {
                        setState(() {
                          l.expiryDate =
                              '${picked.year.toString().padLeft(4, '0')}-${picked.month.toString().padLeft(2, '0')}-${picked.day.toString().padLeft(2, '0')}';
                        });
                      }
                    },
                  ),
                  if (l.expiryDate.isNotEmpty)
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      icon: const Icon(Icons.close, size: 15),
                      onPressed: () => setState(() => l.expiryDate = ''),
                    ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildHistoryTab() {
    final listAsync = ref.watch(purchaseInvoicesProvider);
    final curs =
        ref.watch(currenciesProvider).valueOrNull ?? kDefaultCurrencies;

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 10, 14, 6),
          child: TextField(
            decoration: const InputDecoration(
              hintText: 'ابحث برقم الفاتورة أو اسم المورد...',
              prefixIcon: Icon(Icons.search, size: 19),
              isDense: true,
            ),
            onChanged: (v) => setState(() => _historyQuery = v.trim()),
          ),
        ),
        Expanded(
          child: listAsync.when(
            skipLoadingOnReload: true,
            skipLoadingOnRefresh: true,
            loading: () => const Center(child: CircularProgressIndicator()),
            error: (e, _) => EmptyState(
              icon: Icons.error_outline,
              title: 'تعذّر تحميل المشتريات',
              message: '$e',
            ),
            data: (list) {
              final q = _historyQuery.toLowerCase();
              final filtered = q.isEmpty
                  ? list
                  : list
                      .where((p) =>
                          p.supplierName.toLowerCase().contains(q) ||
                          p.tx.reference.toLowerCase().contains(q) ||
                          p.tx.description.toLowerCase().contains(q))
                      .toList();
              if (filtered.isEmpty) {
                return const EmptyState(
                  icon: Icons.receipt_long_outlined,
                  title: 'لا توجد فواتير مشتريات',
                  message: 'سجّل أول فاتورة بضاعة جملة من تبويب «فاتورة مشتريات جديدة».',
                );
              }
              return RefreshIndicator(
                onRefresh: () async => bump(ref),
                child: ListView.separated(
                  padding: const EdgeInsets.fromLTRB(14, 6, 14, 80),
                  itemCount: filtered.length,
                  separatorBuilder: (_, __) => const SizedBox(height: 8),
                  itemBuilder: (_, i) {
                    final p = filtered[i];
                    final cur = curs.firstWhere(
                      (c) => c.code == p.tx.currency,
                      orElse: () => kDefaultCurrencies.first,
                    );
                    final modeLabel = switch (p.paymentMode) {
                      'cash' => 'نقداً',
                      'partial' => 'دفع جزئي',
                      _ => 'آجل',
                    };
                    final modeColor = switch (p.paymentMode) {
                      'cash' => AppColors.greenOf(context),
                      'partial' => Colors.orange.shade700,
                      _ => AppColors.primaryOf(context),
                    };
                    return Card(
                      child: ListTile(
                        onTap: () => _openPurchaseDetails(p, cur),
                        leading: Container(
                          width: 42,
                          height: 42,
                          decoration: BoxDecoration(
                            color: modeColor.withValues(alpha: 0.12),
                            borderRadius: BorderRadius.circular(11),
                          ),
                          child: Icon(Icons.inventory_rounded, color: modeColor),
                        ),
                        title: Row(
                          children: [
                            Expanded(
                              child: Text(
                                p.supplierName,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontWeight: FontWeight.w800,
                                  fontSize: 14,
                                ),
                              ),
                            ),
                            Pill(modeLabel, color: modeColor),
                          ],
                        ),
                        subtitle: Text(
                          '#${p.tx.reference} · ${p.lineCount} أصناف (${Fmt.qty(p.totalQuantity)}) · ${Fmt.date(p.tx.date)}',
                          style: const TextStyle(fontSize: 11.5),
                        ),
                        trailing: Text(
                          '${Fmt.moneyFor(p.tx.amount, cur)} ${cur.symbol}',
                          style: TextStyle(
                            fontWeight: FontWeight.w900,
                            fontSize: 14,
                            color: AppColors.primaryOf(context),
                          ),
                        ),
                      ),
                    );
                  },
                ),
              );
            },
          ),
        ),
      ],
    );
  }

  Future<void> _openPurchaseDetails(
    PurchaseInvoiceSummary p,
    CurrencyDef cur,
  ) async {
    final lines = p.tx.id == null
        ? const <InvoiceLine>[]
        : await ref.read(repoProvider).transactionItems(p.tx.id!);
    if (!mounted) return;
    final me = ref.read(currentUserProvider).valueOrNull;
    final isOwner = ref.read(isOwnerProvider).valueOrNull ?? false;
    final canDelete = isOwner || (me?.can('delete_tx') ?? true);

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (ctx) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    'فاتورة مشتريات #${p.tx.reference}',
                    style: const TextStyle(
                        fontSize: 16, fontWeight: FontWeight.w900),
                  ),
                ),
                if (canDelete && p.tx.id != null)
                  IconButton(
                    tooltip: 'حذف الفاتورة وعكس المخزون',
                    icon: Icon(Icons.delete_outline,
                        color: AppColors.dangerOf(ctx)),
                    onPressed: () async {
                      final ok = await confirmDialog(
                        ctx,
                        title: 'حذف فاتورة المشتريات',
                        message:
                            'سيتم حذف الفاتورة وعكس الكميات المضافة إلى المخزون والذمة المالية للمورد.',
                        danger: true,
                      );
                      if (!ok) return;
                      await ref.read(repoProvider).deleteTx(p.tx.id!);
                      bump(ref);
                      if (ctx.mounted) Navigator.pop(ctx);
                    },
                  ),
              ],
            ),
            Text(
              'المورد: ${p.supplierName} · التاريخ: ${Fmt.date(p.tx.date)}',
              style: TextStyle(fontSize: 12.5, color: AppColors.text2Of(ctx)),
            ),
            if (p.paymentMode == 'partial')
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  'المدفوع مقدماً: ${Fmt.moneyFor(p.paidAmount, cur)} ${cur.symbol} · المتبقي: ${Fmt.moneyFor(p.tx.amount - p.paidAmount, cur)} ${cur.symbol}',
                  style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                      color: Colors.orange.shade800),
                ),
              ),
            const Divider(height: 18),
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 280),
              child: ListView.separated(
                shrinkWrap: true,
                itemCount: lines.length,
                separatorBuilder: (_, __) => const Divider(height: 10),
                itemBuilder: (_, i) {
                  final l = lines[i];
                  return Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(l.name,
                                style: const TextStyle(
                                    fontWeight: FontWeight.w700)),
                            Text(
                              '${Fmt.qty(l.quantity)} ${l.unit} × ${Fmt.moneyFor(l.unitPrice, cur)}',
                              style: TextStyle(
                                  fontSize: 12, color: AppColors.text2Of(ctx)),
                            ),
                          ],
                        ),
                      ),
                      Text(
                        '${Fmt.moneyFor(l.total, cur)} ${cur.symbol}',
                        style: const TextStyle(fontWeight: FontWeight.w800),
                      ),
                    ],
                  );
                },
              ),
            ),
            const Divider(height: 18),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                const Text('الإجمالي النهائي',
                    style: TextStyle(fontWeight: FontWeight.w800)),
                Text(
                  '${Fmt.moneyFor(p.tx.amount, cur)} ${cur.symbol}',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w900,
                    color: AppColors.primaryOf(ctx),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
