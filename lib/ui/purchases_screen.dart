import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/accounting.dart';
import '../core/desktop.dart';
import '../core/format.dart';
import '../core/icon_catalog.dart';
import '../core/item_search.dart';
import '../core/models.dart';
import '../core/sfx.dart';
import '../core/theme.dart';
import '../data/providers.dart';
import '../data/purchase_cart.dart';
import '../data/repository.dart';
import 'account_form.dart';
import 'barcode_scanner.dart';
import 'desktop_widgets.dart';
import 'inventory_screen.dart' show openDraftItemForm;
import 'purchase_return_dialog.dart';
import 'widgets.dart';
import '../core/l10n.dart';

/// شاشة المشتريات: كتالوج أصناف مباشر مرتّب من الأصناف النافدة،
/// مسودة دائمة لا تضيع عند التنقل، وأصناف جديدة مؤجلة الحفظ حتى اعتماد الفاتورة.
class PurchasesScreen extends ConsumerStatefulWidget {
  const PurchasesScreen({super.key});

  @override
  ConsumerState<PurchasesScreen> createState() => _PurchasesScreenState();
}

class _PurchasesScreenState extends ConsumerState<PurchasesScreen>
    with SingleTickerProviderStateMixin {
  late final TabController _tabs;
  final _paidCtrl = TextEditingController();
  final _refCtrl = TextEditingController();
  final _notesCtrl = TextEditingController();
  final _catalogSearchCtrl = TextEditingController();

  int? _selectedSectionId; // null = الكل، -1 = عام
  String _catalogQuery = '';
  String _historyQuery = '';
  bool _showExtraHeaderFields = false;
  bool _saving = false;
  List<Warehouse> _warehouses = const [];
  List<Cashbox> _cashboxes = const [];
  int? _selectedWarehouseId;
  int? _selectedCashboxId;

  @override
  void initState() {
    super.initState();
    _tabs = TabController(length: 2, vsync: this);
    final initial = ref.read(purchaseDraftProvider);
    _paidCtrl.text = initial.paidText;
    _refCtrl.text = initial.refText;
    _notesCtrl.text = initial.notesText;
    Future.microtask(_loadErpSelectors);
  }

  Future<void> _loadErpSelectors() async {
    try {
      final repo = ref.read(repoProvider);
      final whs = await repo.warehouses();
      final cbs = await repo.cashboxes();
      final defWhId = await repo.defaultWarehouseId();
      if (!mounted) return;
      setState(() {
        _warehouses = whs;
        _cashboxes = cbs;
        _selectedWarehouseId ??= whs.any((w) => w.id == defWhId)
            ? defWhId
            : (whs.isNotEmpty ? whs.first.id : null);
      });
    } catch (_) {}
  }

  Widget _buildPurchaseErpSelectorsRow(PurchaseDraft draft) {
    final showWh = _warehouses.length > 1;
    final showCb = draft.paymentMode != 'credit' && _cashboxes.length > 1;
    if (!showWh && !showCb) return const SizedBox.shrink();
    final safeWh = _warehouses.any((w) => w.id == _selectedWarehouseId)
        ? _selectedWarehouseId
        : null;
    final safeCb = _cashboxes.any((c) => c.id == _selectedCashboxId)
        ? _selectedCashboxId
        : null;
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Row(
        children: [
          if (showWh)
            Expanded(
              child: DropdownButtonFormField<int?>(
                key: ValueKey('pur_wh_${safeWh}_${_warehouses.length}'),
                initialValue: safeWh,
                isExpanded: true,
                decoration: InputDecoration(
                  labelText: context.tr('المخزن'),
                  isDense: true,
                  contentPadding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                ),
                items: [
                  for (final w in _warehouses)
                    DropdownMenuItem<int?>(
                      value: w.id,
                      child: Text(
                        w.isDefault ? '${w.name} (رئيسي)' : w.name,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 12),
                      ),
                    ),
                ],
                onChanged: (v) => setState(() => _selectedWarehouseId = v),
              ),
            ),
          if (showWh && showCb) const SizedBox(width: 8),
          if (showCb)
            Expanded(
              child: DropdownButtonFormField<int?>(
                key: ValueKey('pur_cb_${safeCb}_${_cashboxes.length}'),
                initialValue: safeCb,
                isExpanded: true,
                decoration: InputDecoration(
                  labelText: context.tr('الصندوق / الخزينة'),
                  isDense: true,
                  contentPadding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                ),
                items: [
                  const DropdownMenuItem<int?>(
                    value: null,
                    child: Text(
                      'تلقائي (الافتراضي)',
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12),
                    ),
                  ),
                  for (final c in _cashboxes)
                    DropdownMenuItem<int?>(
                      value: c.id,
                      child: Text(
                        '${c.name} (${c.currency})',
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 12),
                      ),
                    ),
                ],
                onChanged: (v) => setState(() => _selectedCashboxId = v),
              ),
            ),
        ],
      ),
    );
  }

  @override
  void dispose() {
    _tabs.dispose();
    _paidCtrl.dispose();
    _refCtrl.dispose();
    _notesCtrl.dispose();
    _catalogSearchCtrl.dispose();
    super.dispose();
  }

  void _syncControllersFromDraft(PurchaseDraft d) {
    if (_paidCtrl.text != d.paidText) {
      _paidCtrl.value = TextEditingValue(
        text: d.paidText,
        selection: TextSelection.collapsed(offset: d.paidText.length),
      );
    }
    if (_refCtrl.text != d.refText) {
      _refCtrl.value = TextEditingValue(
        text: d.refText,
        selection: TextSelection.collapsed(offset: d.refText.length),
      );
    }
    if (_notesCtrl.text != d.notesText) {
      _notesCtrl.value = TextEditingValue(
        text: d.notesText,
        selection: TextSelection.collapsed(offset: d.notesText.length),
      );
    }
  }

  Future<void> _addNewDraftItem() async {
    Sfx.tap();
    final secId =
        _selectedSectionId == kGeneralSectionId ? null : _selectedSectionId;
    final draftItem = await openDraftItemForm(context, ref, sectionId: secId);
    if (draftItem == null || !mounted) return;
    ref.read(purchaseDraftProvider.notifier).addPendingNewItem(draftItem);
    Sfx.click();
    showSnack(
      context,
      'تمت إضافة «${draftItem.name}» لمسودة الفاتورة (سيُعتمد في المخزون عند حفظ الفاتورة)',
    );
  }

  Future<void> _editDraftLineSheet(int idx, PurchaseDraftLine line) async {
    final qtyCtrl = TextEditingController(text: _fmtNum(line.quantity));
    final buyCtrl = TextEditingController(text: _fmtNum(line.buyPrice));
    final sellCtrl = TextEditingController(text: _fmtNum(line.sellPrice));
    String expiry = line.expiryDate;
    final isRestaurant = ref.read(isRestaurantActivityProvider);
    final supportsMultiUnit =
        !isRestaurant && ref.read(supportsMultiUnitProvider);
    final updateSell = ref.read(purchaseDraftProvider).updateSell;
    final hasExtraUnits = supportsMultiUnit && line.item.units.isNotEmpty;
    var selectedUnitName = line.resolvedUnitName;
    var selectedFactor = line.effectiveUnitFactor;
    var selectedUnitIdx = -1;
    if (hasExtraUnits) {
      for (var k = 0; k < line.item.units.length; k++) {
        final u = line.item.units[k];
        if ((u.normalizedFactor - selectedFactor).abs() < 1e-6 &&
            u.name.trim() == selectedUnitName) {
          selectedUnitIdx = k;
          break;
        }
      }
    }

    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlg) {
          final parsedQtyNow = Fmt.parseAmount(qtyCtrl.text) ?? 0.0;
          return AlertDialog(
            title: Row(
              children: [
                Expanded(
                  child: Text(
                    line.item.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                ),
                if (line.isPendingNew)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: AppColors.primarySoftOf(ctx),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      'صنف جديد',
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w800,
                        color: AppColors.primaryOf(ctx),
                      ),
                    ),
                  ),
              ],
            ),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (hasExtraUnits) ...[
                    DropdownButtonFormField<int>(
                      initialValue: selectedUnitIdx,
                      isExpanded: true,
                      decoration: InputDecoration(
                        labelText: ctx.tr('وحدة الشراء'),
                        isDense: true,
                      ),
                      items: [
                        DropdownMenuItem<int>(
                          value: -1,
                          child: Text('${line.item.unit} (الوحدة الصغرى × 1)'),
                        ),
                        for (var k = 0; k < line.item.units.length; k++)
                          DropdownMenuItem<int>(
                            value: k,
                            child: Text(
                              '${line.item.units[k].name} (${Fmt.qty(line.item.units[k].normalizedFactor)} ${line.item.unit})',
                            ),
                          ),
                      ],
                      onChanged: (val) {
                        if (val == null) return;
                        setDlg(() {
                          selectedUnitIdx = val;
                          if (val < 0) {
                            selectedUnitName = line.item.unit.trim().isEmpty
                                ? 'حبة'
                                : line.item.unit.trim();
                            selectedFactor = 1.0;
                            buyCtrl.text = _fmtNum(line.item.buyPrice);
                            sellCtrl.text = _fmtNum(line.item.sellPrice);
                          } else {
                            final u = line.item.units[val];
                            selectedUnitName = u.name;
                            selectedFactor = u.normalizedFactor;
                            buyCtrl.text = _fmtNum(
                              line.item.buyPrice * u.normalizedFactor,
                            );
                            sellCtrl.text = _fmtNum(u.sellPrice);
                          }
                        });
                      },
                    ),
                    const SizedBox(height: 10),
                  ],
                  TextField(
                    controller: qtyCtrl,
                    autofocus: true,
                    keyboardType: const TextInputType.numberWithOptions(
                      decimal: true,
                    ),
                    onChanged: (_) => setDlg(() {}),
                    decoration: InputDecoration(
                      labelText: 'الكمية المشتراة ($selectedUnitName)',
                      isDense: true,
                    ),
                  ),
                  if (selectedFactor > 1.0001)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(
                        'سيُضاف للمخزون: ${Fmt.qty(parsedQtyNow * selectedFactor)} ${line.item.unit}',
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w700,
                          color: AppColors.primaryOf(ctx),
                        ),
                      ),
                    ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: buyCtrl,
                    keyboardType: const TextInputType.numberWithOptions(
                      decimal: true,
                    ),
                    inputFormatters: const [ThousandsFormatter()],
                    decoration: InputDecoration(
                      labelText: 'سعر الشراء ($selectedUnitName)',
                      isDense: true,
                    ),
                  ),
                  if (updateSell || line.isPendingNew) ...[
                    const SizedBox(height: 10),
                    TextField(
                      controller: sellCtrl,
                      keyboardType: const TextInputType.numberWithOptions(
                        decimal: true,
                      ),
                      inputFormatters: const [ThousandsFormatter()],
                      decoration: InputDecoration(
                        labelText: 'سعر البيع ($selectedUnitName)',
                        isDense: true,
                      ),
                    ),
                  ],
                  if (!isRestaurant) ...[
                    const SizedBox(height: 10),
                    Row(
                      children: [
                        Expanded(
                          child: ActionChip(
                            avatar: const Icon(Icons.event_outlined, size: 16),
                            label: Text(
                              expiry.isEmpty
                                  ? 'تاريخ الصلاحية (اختياري)'
                                  : 'الصلاحية: $expiry',
                              style: const TextStyle(fontSize: 11.5),
                            ),
                            onPressed: () async {
                              final initial =
                                  safeParseNullableDateTime(expiry) ??
                                      DateTime.now().add(
                                        const Duration(days: 180),
                                      );
                              final picked = await showDatePicker(
                                context: ctx,
                                initialDate: initial,
                                firstDate: DateTime(2020),
                                lastDate: DateTime(2100),
                              );
                              if (picked != null) {
                                setDlg(() {
                                  expiry =
                                      '${picked.year.toString().padLeft(4, '0')}-${picked.month.toString().padLeft(2, '0')}-${picked.day.toString().padLeft(2, '0')}';
                                });
                              }
                            },
                          ),
                        ),
                        if (expiry.isNotEmpty)
                          IconButton(
                            icon: const Icon(Icons.close, size: 16),
                            onPressed: () => setDlg(() => expiry = ''),
                          ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: Text(ctx.tr('إلغاء')),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: Text(ctx.tr('تحديث السطر')),
              ),
            ],
          );
        },
      ),
    );

    final newQty = Fmt.parseAmount(qtyCtrl.text);
    final newBuy = Fmt.parseAmount(ThousandsFormatter.strip(buyCtrl.text));
    final newSell = Fmt.parseAmount(ThousandsFormatter.strip(sellCtrl.text));
    qtyCtrl.dispose();
    buyCtrl.dispose();
    sellCtrl.dispose();

    if (saved != true || !mounted) return;
    if (newQty == null || newQty <= 0) {
      showSnack(context, 'أدخل كمية صحيحة أكبر من صفر.', error: true);
      return;
    }
    if (newBuy == null || newBuy < 0) {
      showSnack(context, 'أدخل سعر شراء صحيح.', error: true);
      return;
    }
    ref.read(purchaseDraftProvider.notifier).updateLine(
          idx,
          quantity: newQty,
          buyPrice: newBuy,
          sellPrice: newSell ?? line.sellPrice,
          expiryDate: expiry,
          unitName: selectedUnitName,
          unitFactor: selectedFactor,
        );
  }

  static String _fmtNum(double v) =>
      v == v.roundToDouble() ? '${v.toInt()}' : '$v';

  Future<bool> _saveInvoice() async {
    if (_saving) return false;
    final draft = ref.read(purchaseDraftProvider);
    if (draft.lines.isEmpty) {
      showSnack(context, 'أضف صنفاً واحداً على الأقل للفاتورة.', error: true);
      return false;
    }
    if ((draft.paymentMode == 'credit' || draft.paymentMode == 'partial') &&
        draft.supplierId == null) {
      showSnack(
        context,
        'اختر المورد عند الشراء الآجل أو الدفع الجزئي.',
        error: true,
      );
      return false;
    }
    final allAccounts =
        ref.read(allAccountsProvider).valueOrNull ?? const <Account>[];
    final selectedSupplier = draft.supplierId == null
        ? null
        : allAccounts.where((a) => a.id == draft.supplierId).firstOrNull;
    final supCurrency = selectedSupplier?.currency.trim() ?? '';
    final invoiceCurrency =
        supCurrency.isNotEmpty ? supCurrency : draft.currency;
    if (supCurrency.isNotEmpty &&
        supCurrency.toUpperCase() != draft.currency.trim().toUpperCase()) {
      ref.read(purchaseDraftProvider.notifier).setCurrency(supCurrency);
    }
    final inputs = <PurchaseLineInput>[];
    for (final l in draft.lines) {
      if (l.item.id == null) continue;
      if (l.quantity <= 0) {
        showSnack(context, 'أدخل كمية صحيحة للصنف «${l.item.name}».', error: true);
        return false;
      }
      if (l.buyPrice < 0) {
        showSnack(context, 'سعر الشراء غير صالح للصنف «${l.item.name}».', error: true);
        return false;
      }
      inputs.add(PurchaseLineInput(
        itemId: l.item.id!,
        name: l.item.name,
        unit: l.resolvedUnitName,
        unitFactor: l.effectiveUnitFactor,
        quantity: l.quantity,
        buyPrice: l.buyPrice,
        sellPrice: draft.updateSell ? l.sellPrice : null,
        expiryDate: l.expiryDate.trim().isEmpty ? null : l.expiryDate.trim(),
      ));
    }

    final total = draft.total;
    final paid = draft.paymentMode == 'partial'
        ? (Fmt.parseAmount(ThousandsFormatter.strip(draft.paidText)) ?? 0)
        : 0.0;
    if (draft.paymentMode == 'partial' && (paid <= 0 || paid >= total)) {
      showSnack(
        context,
        'في الدفع الجزئي يجب أن يكون المدفوع أكبر من 0 وأقل من الإجمالي.',
        error: true,
      );
      return false;
    }

    setState(() => _saving = true);
    try {
      final repo = ref.read(repoProvider);
      await repo.savePurchaseInvoice(
        supplierId: draft.supplierId,
        paymentMode: draft.paymentMode,
        paidAmount: paid,
        lines: inputs,
        date: draft.date,
        currency: invoiceCurrency,
        reference: draft.refText.trim(),
        notes: draft.notesText.trim(),
        updateItemCost: draft.updateCost,
        updateItemSellPrice: draft.updateSell,
        pendingNewItems: draft.pendingNewItems,
        warehouseId: _selectedWarehouseId,
        cashboxId: draft.paymentMode == 'credit' ? null : _selectedCashboxId,
      );
      ref.read(purchaseDraftProvider.notifier).clear();
      _paidCtrl.clear();
      _refCtrl.clear();
      _notesCtrl.clear();
      bump(ref);
      Sfx.opCreated();
      if (mounted) {
        showSnack(context, 'تم تسجيل فاتورة المشتريات وتحديث المخزون بنجاح ✅');
      }
      return true;
    } catch (e) {
      Sfx.error();
      if (mounted) {
        showSnack(
          context,
          e is StateError ? e.message : 'تعذّر حفظ فاتورة المشتريات: $e',
          error: true,
        );
      }
      return false;
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _openInvoicePreviewSheet() async {
    Sfx.tap();
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (sheetCtx) {
        return Consumer(
          builder: (ctx, rref, _) {
            final draft = rref.watch(purchaseDraftProvider);
            final allAccounts =
                rref.watch(allAccountsProvider).valueOrNull ?? const <Account>[];
            final supplier = draft.supplierId == null
                ? null
                : allAccounts
                    .where((a) => a.id == draft.supplierId)
                    .firstOrNull;
            final curs =
                rref.watch(currenciesProvider).valueOrNull ?? kDefaultCurrencies;
            final activeCur = curs.firstWhere(
              (c) => c.code == draft.currency,
              orElse: () => curs.first,
            );
            final paid = draft.paymentMode == 'partial'
                ? (Fmt.parseAmount(ThousandsFormatter.strip(draft.paidText)) ??
                    0.0)
                : (draft.paymentMode == 'cash' ? draft.total : 0.0);
            final rem = (draft.total - paid).clamp(0.0, double.infinity);
            final modeLabel = switch (draft.paymentMode) {
              'cash' => 'نقداً',
              'partial' => 'دفع جزئي',
              _ => 'آجل',
            };

            return Padding(
              padding: EdgeInsets.fromLTRB(
                14,
                4,
                14,
                16 + MediaQuery.viewInsetsOf(ctx).bottom,
              ),
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: MediaQuery.sizeOf(ctx).height * 0.85,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Icon(
                          Icons.receipt_long_rounded,
                          color: AppColors.primaryOf(ctx),
                        ),
                        const SizedBox(width: 8),
                        const Expanded(
                          child: Text(
                            'معاينة فاتورة المشتريات',
                            style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w900,
                            ),
                          ),
                        ),
                        if (draft.lines.isNotEmpty)
                          TextButton.icon(
                            onPressed: () {
                              rref.read(purchaseDraftProvider.notifier).clear();
                              _paidCtrl.clear();
                              _refCtrl.clear();
                              _notesCtrl.clear();
                              Navigator.pop(ctx);
                            },
                            icon: Icon(
                              Icons.delete_sweep_outlined,
                              size: 16,
                              color: AppColors.dangerOf(ctx),
                            ),
                            label: Text(
                              ctx.tr('تفريغ المسودة'),
                              style: TextStyle(
                                color: AppColors.dangerOf(ctx),
                                fontSize: 12,
                              ),
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Container(
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: AppColors.surface2Of(ctx),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: AppColors.borderOf(ctx)),
                      ),
                      child: Wrap(
                        spacing: 14,
                        runSpacing: 6,
                        children: [
                          Text(
                            'المورد: ${supplier?.name ?? 'شراء نقدي مباشر'}',
                            style: const TextStyle(
                                fontSize: 12.5, fontWeight: FontWeight.w700),
                          ),
                          Text(
                            'الدفع: $modeLabel',
                            style: const TextStyle(
                                fontSize: 12.5, fontWeight: FontWeight.w700),
                          ),
                          Text(
                            'التاريخ: ${Fmt.date(draft.date)}',
                            style: const TextStyle(fontSize: 12),
                          ),
                          if (draft.refText.trim().isNotEmpty)
                            Text(
                              'مرجع المورد: ${draft.refText.trim()}',
                              style: const TextStyle(fontSize: 12),
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 10),
                    Flexible(
                      child: draft.lines.isEmpty
                          ? const Padding(
                              padding: EdgeInsets.symmetric(vertical: 28),
                              child: EmptyState(
                                icon: Icons.shopping_bag_outlined,
                                title: 'الفاتورة فارغة',
                                message: 'اختر أصنافاً من القائمة لإضافتها هنا.',
                              ),
                            )
                          : ListView.separated(
                              shrinkWrap: true,
                              itemCount: draft.lines.length,
                              separatorBuilder: (_, __) =>
                                  const Divider(height: 8),
                              itemBuilder: (_, i) {
                                final l = draft.lines[i];
                                return Row(
                                  children: [
                                    Expanded(
                                      child: InkWell(
                                        onTap: () => _editDraftLineSheet(i, l),
                                        borderRadius: BorderRadius.circular(8),
                                        child: Padding(
                                          padding: const EdgeInsets.symmetric(
                                              vertical: 4),
                                          child: Column(
                                            crossAxisAlignment:
                                                CrossAxisAlignment.start,
                                            children: [
                                              Row(
                                                children: [
                                                  Flexible(
                                                    child: Text(
                                                      '${i + 1}. ${l.item.name}',
                                                      maxLines: 1,
                                                      overflow:
                                                          TextOverflow.ellipsis,
                                                      style: const TextStyle(
                                                        fontWeight:
                                                            FontWeight.w800,
                                                        fontSize: 13.5,
                                                      ),
                                                    ),
                                                  ),
                                                  if (l.isPendingNew) ...[
                                                    const SizedBox(width: 6),
                                                    Container(
                                                      padding: const EdgeInsets
                                                          .symmetric(
                                                          horizontal: 5,
                                                          vertical: 1),
                                                      decoration: BoxDecoration(
                                                        color: AppColors
                                                            .primarySoftOf(ctx),
                                                        borderRadius:
                                                            BorderRadius
                                                                .circular(6),
                                                      ),
                                                      child: Text(
                                                        'صنف جديد',
                                                        style: TextStyle(
                                                          fontSize: 9.5,
                                                          fontWeight:
                                                              FontWeight.w800,
                                                          color: AppColors
                                                              .primaryOf(ctx),
                                                        ),
                                                      ),
                                                    ),
                                                  ],
                                                ],
                                              ),
                                              const SizedBox(height: 2),
                                              Text(
                                                '${Fmt.qty(l.quantity)} ${l.resolvedUnitName}${l.effectiveUnitFactor > 1.0001 ? ' (${Fmt.qty(l.baseQuantity)} ${l.item.unit})' : ''} × ${Fmt.moneyFor(l.buyPrice, activeCur)} ${activeCur.symbol} · اضغط للتعديل',
                                                style: TextStyle(
                                                  fontSize: 11.5,
                                                  color:
                                                      AppColors.text2Of(ctx),
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                      ),
                                    ),
                                    Text(
                                      '${Fmt.moneyFor(l.subtotal, activeCur)} ${activeCur.symbol}',
                                      style: TextStyle(
                                        fontWeight: FontWeight.w900,
                                        color: AppColors.primaryOf(ctx),
                                      ),
                                    ),
                                    IconButton(
                                      visualDensity: VisualDensity.compact,
                                      icon: Icon(
                                        Icons.delete_outline,
                                        size: 18,
                                        color: AppColors.dangerOf(ctx),
                                      ),
                                      onPressed: () => rref
                                          .read(purchaseDraftProvider.notifier)
                                          .removeLine(i),
                                    ),
                                  ],
                                );
                              },
                            ),
                    ),
                    const Divider(height: 16),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        const Text(
                          'إجمالي فاتورة المشتريات:',
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                        Text(
                          '${Fmt.moneyFor(draft.total, activeCur)} ${activeCur.symbol}',
                          style: TextStyle(
                            fontSize: 17,
                            fontWeight: FontWeight.w900,
                            color: AppColors.primaryOf(ctx),
                          ),
                        ),
                      ],
                    ),
                    if (draft.paymentMode == 'partial') ...[
                      const SizedBox(height: 4),
                      Text(
                        'المدفوع: ${Fmt.moneyFor(paid, activeCur)} ${activeCur.symbol} · المتبقي: ${Fmt.moneyFor(rem, activeCur)} ${activeCur.symbol}',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          color: Colors.orange.shade800,
                        ),
                      ),
                    ],
                    const SizedBox(height: 12),
                    SizedBox(
                      height: 46,
                      child: FilledButton.icon(
                        key: const ValueKey('purchase_confirm_save_btn'),
                        onPressed: _saving || draft.lines.isEmpty
                            ? null
                            : () async {
                                final ok = await _saveInvoice();
                                if (ok && ctx.mounted) Navigator.pop(ctx);
                              },
                        icon: _saving
                            ? const SizedBox(
                                width: 17,
                                height: 17,
                                child: CircularProgressIndicator(
                                    strokeWidth: 2, color: Colors.white),
                              )
                            : const Icon(Icons.check_circle_outline),
                        label: Text(
                          _saving ? 'جارٍ الترحيل...' : 'تأكيد وحفظ المشتريات',
                          style: const TextStyle(
                            fontWeight: FontWeight.w800,
                            fontSize: 14.5,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  int _desktopTab = 0;

  @override
  Widget build(BuildContext context) {
    final isDesktop = isDesktopLayout(context);
    if (isDesktop) {
      return Column(
        children: [
          DesktopPageHeader(
            icon: Icons.shopping_bag_rounded,
            title: 'إدارة المشتريات والموردين',
            subtitle: 'تسجيل فواتير الشراء وتحديث المخزون ومتابعة السجل',
            actions: [
              SegmentedButton<int>(
                showSelectedIcon: false,
                style: ButtonStyle(
                  visualDensity: VisualDensity.compact,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  textStyle: WidgetStatePropertyAll(
                    TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w800,
                      color: AppColors.textOf(context),
                    ),
                  ),
                ),
                segments: [
                  ButtonSegment(
                    value: 0,
                    icon: const Icon(Icons.add_shopping_cart_rounded, size: 16),
                    label: Text(context.tr('فاتورة مشتريات جديدة')),
                  ),
                  ButtonSegment(
                    value: 1,
                    icon: const Icon(Icons.receipt_long_outlined, size: 16),
                    label: Text(context.tr('سجل المشتريات')),
                  ),
                ],
                selected: {_desktopTab},
                onSelectionChanged: (s) {
                  if (s.isNotEmpty) {
                    setState(() => _desktopTab = s.first);
                  }
                },
              ),
            ],
          ),
          Expanded(
            child: _desktopTab == 0
                ? _buildDesktopNewInvoiceTab()
                : _buildHistoryTab(desktop: true),
          ),
        ],
      );
    }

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

  Widget _buildDesktopNewInvoiceTab() {
    final draft = ref.watch(purchaseDraftProvider);
    final draftCtl = ref.read(purchaseDraftProvider.notifier);
    _syncControllersFromDraft(draft);

    final allAccounts =
        ref.watch(allAccountsProvider).valueOrNull ?? const <Account>[];
    final suppliers =
        allAccounts.where((a) => a.kind == AccountKind.supplier).toList();
    final selectedSupplier = draft.supplierId == null
        ? null
        : suppliers.where((s) => s.id == draft.supplierId).firstOrNull;
    final supCurCode = selectedSupplier?.currency.trim() ?? '';
    final effectiveCurCode =
        supCurCode.isNotEmpty ? supCurCode : draft.currency;
    if (supCurCode.isNotEmpty &&
        supCurCode.toUpperCase() != draft.currency.trim().toUpperCase()) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) draftCtl.setCurrency(supCurCode);
      });
    }
    final allItems = ref.watch(itemsProvider).valueOrNull ?? const <Item>[];
    final sections =
        ref.watch(sectionsProvider).valueOrNull ?? const <Section>[];
    final categories =
        ref.watch(itemCategoriesProvider).valueOrNull ?? const <ItemCategory>[];
    final curs =
        ref.watch(currenciesProvider).valueOrNull ?? kDefaultCurrencies;
    final activeCur = curs.firstWhere(
      (c) => c.code == effectiveCurCode,
      orElse: () => curs.first,
    );
    final isRestaurant = ref.watch(isRestaurantActivityProvider);
    final dark = Theme.of(context).brightness == Brightness.dark;
    final primary = AppColors.primaryOf(context);

    final catSectionById = <int, int?>{
      for (final c in categories)
        if (c.id != null) c.id!: c.sectionId,
    };
    final activeSecIds = sections.map((s) => s.id).toSet();
    final hasGeneralItems = allItems.any((it) {
      final sid = it.sectionId ??
          (it.categoryId != null ? catSectionById[it.categoryId!] : null);
      return sid == null ||
          sid == kGeneralSectionId ||
          !activeSecIds.contains(sid);
    });

    final supportsMultiUnit =
        !isRestaurant && ref.watch(supportsMultiUnitProvider);
    final q = _catalogQuery.trim();
    final filteredCatalog = allItems.where((it) {
      if (q.isNotEmpty) {
        return itemSearchTier(
              query: q,
              name: it.name,
              sku: it.sku,
              extraBarcodes: it.unitBarcodes,
              category: it.category,
              notes: it.notes,
              plu: it.plu,
              id: it.id,
            ) >
            ItemSearchTier.none;
      }
      if (_selectedSectionId != null) {
        final sid = it.sectionId ??
            (it.categoryId != null ? catSectionById[it.categoryId!] : null);
        if (_selectedSectionId == kGeneralSectionId) {
          return sid == null ||
              sid == kGeneralSectionId ||
              !activeSecIds.contains(sid);
        }
        return sid == _selectedSectionId;
      }
      return true;
    }).toList()
      ..sort((a, b) {
        final aOut = a.quantity <= 0 ? 0 : 1;
        final bOut = b.quantity <= 0 ? 0 : 1;
        if (aOut != bOut) return aOut.compareTo(bOut);
        final qtyCmp = a.quantity.compareTo(b.quantity);
        if (qtyCmp != 0) return qtyCmp;
        return a.name.compareTo(b.name);
      });

    final lineQtyByItemId = <int, double>{};
    for (final l in draft.lines) {
      final id = l.item.id;
      if (id != null) {
        lineQtyByItemId[id] = (lineQtyByItemId[id] ?? 0) + l.baseQuantity;
      }
    }

    final paid = draft.paymentMode == 'partial'
        ? (Fmt.parseAmount(ThousandsFormatter.strip(draft.paidText)) ?? 0.0)
        : (draft.paymentMode == 'cash' ? draft.total : 0.0);
    final rem = (draft.total - paid).clamp(0.0, double.infinity);

    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // ─── اللوحة اليمنى (الكتالوج والأصناف) ─────────────────────────
        Expanded(
          flex: 6,
          child: DesktopPanel(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: SizedBox(
                        height: 38,
                        child: TextField(
                          key: const ValueKey('purchase_catalog_search'),
                          controller: _catalogSearchCtrl,
                          style: TextStyle(
                              fontSize: 13, color: AppColors.textOf(context)),
                          decoration: InputDecoration(
                            hintText: context.tr('ابحث باسم الصنف أو الباركود أو الرقم…'),
                            prefixIcon:
                                const Icon(Icons.search_rounded, size: 18),
                            suffixIcon: _catalogQuery.isNotEmpty
                                ? IconButton(
                                    icon: const Icon(Icons.close, size: 16),
                                    onPressed: () {
                                      _catalogSearchCtrl.clear();
                                      setState(() => _catalogQuery = '');
                                    },
                                  )
                                : null,
                            isDense: true,
                            contentPadding: const EdgeInsets.symmetric(
                                horizontal: 10, vertical: 8),
                          ),
                          onChanged: (v) =>
                              setState(() => _catalogQuery = v.trim()),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    IconButton.filledTonal(
                      tooltip: context.tr('مسح باركود الصنف'),
                      onPressed: () async {
                        final code = await scanBarcode(context);
                        if (code == null || code.isEmpty) return;
                        final found =
                            await ref.read(repoProvider).items(q: code);
                        if (!mounted) return;
                        if (found.isEmpty) {
                          showSnack(context, 'لم يُعثر على صنف بالباركود $code',
                              error: true);
                          return;
                        }
                        final firstItem = found.first;
                        final match = firstItem.matchBarcode(code);
                        if (supportsMultiUnit && match.unit != null) {
                          draftCtl.addOrIncrementItem(
                            firstItem,
                            unitName: match.unit!.name,
                            unitFactor: match.unit!.normalizedFactor,
                            buyPrice: firstItem.buyPrice > 0
                                ? firstItem.buyPrice *
                                    match.unit!.normalizedFactor
                                : null,
                            sellPrice: match.unit!.sellPrice,
                          );
                        } else {
                          draftCtl.addOrIncrementItem(firstItem);
                        }
                        Sfx.click();
                      },
                      icon: const Icon(Icons.qr_code_scanner_rounded, size: 19),
                    ),
                    const SizedBox(width: 8),
                    FilledButton.tonalIcon(
                      key: const ValueKey('purchase_new_item_btn'),
                      onPressed: _addNewDraftItem,
                      icon: const Icon(Icons.add_box_outlined, size: 17),
                      label: Text(
                        context.tr('صنف جديد'),
                        style: const TextStyle(
                            fontSize: 12.5, fontWeight: FontWeight.w800),
                      ),
                    ),
                  ],
                ),
                if (sections.isNotEmpty && _catalogQuery.isEmpty) ...[
                  const SizedBox(height: 10),
                  SizedBox(
                    key: const ValueKey('purchase_sections_strip'),
                    height: 36,
                    child: ListView(
                      scrollDirection: Axis.horizontal,
                      children: [
                        _sectionChip(
                          label: 'كل الأقسام',
                          icon: Icons.apps_rounded,
                          selected: _selectedSectionId == null,
                          color: primary,
                          dark: dark,
                          onTap: () =>
                              setState(() => _selectedSectionId = null),
                        ),
                        for (var i = 0; i < sections.length; i++) ...[
                          const SizedBox(width: 6),
                          _sectionChip(
                            label: sections[i].name,
                            icon: IconCatalog.of(sections[i].iconKey),
                            selected: _selectedSectionId == sections[i].id,
                            color: IconCatalog.resolveTone(
                              colorHex: sections[i].colorHex,
                              iconKey: sections[i].iconKey,
                              fallbackSeed: sections[i].id ?? i,
                            ).foreground,
                            dark: dark,
                            onTap: () => setState(
                                () => _selectedSectionId = sections[i].id),
                          ),
                        ],
                        if (hasGeneralItems) ...[
                          const SizedBox(width: 6),
                          _sectionChip(
                            label: 'عام',
                            icon: Icons.category_outlined,
                            selected:
                                _selectedSectionId == kGeneralSectionId,
                            color: const Color(0xFF475569),
                            dark: dark,
                            onTap: () => setState(
                                () => _selectedSectionId = kGeneralSectionId),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
                const SizedBox(height: 10),
                Expanded(
                  child: filteredCatalog.isEmpty && draft.lines.isEmpty
                      ? const Center(
                          child: EmptyState(
                            icon: Icons.inventory_2_outlined,
                            title: 'لا توجد أصناف مطابقة',
                            message:
                                'غيّر نص البحث أو اضغط «صنف جديد» لإضافة صنف مباشرة إلى المسودة.',
                          ),
                        )
                      : LayoutBuilder(
                          builder: (context, c) {
                            final cols = c.maxWidth >= 640 ? 2 : 1;
                            if (cols == 1) {
                              return ListView.builder(
                                itemCount: filteredCatalog.length,
                                itemBuilder: (_, idx) => _buildCatalogRowCard(
                                  filteredCatalog[idx],
                                  lineQtyByItemId,
                                  curs,
                                  activeCur,
                                  draft,
                                  draftCtl,
                                  isRestaurant,
                                  dark,
                                  primary,
                                ),
                              );
                            }
                            return GridView.builder(
                              itemCount: filteredCatalog.length,
                              gridDelegate:
                                  const SliverGridDelegateWithFixedCrossAxisCount(
                                crossAxisCount: 2,
                                mainAxisSpacing: 8,
                                crossAxisSpacing: 8,
                                mainAxisExtent: 64,
                              ),
                              itemBuilder: (_, idx) => _buildCatalogRowCard(
                                filteredCatalog[idx],
                                lineQtyByItemId,
                                curs,
                                activeCur,
                                draft,
                                draftCtl,
                                isRestaurant,
                                dark,
                                primary,
                              ),
                            );
                          },
                        ),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(width: 12),
        // ─── اللوحة اليسرى (تفاصيل فاتورة المشتريات وبنود المسودة) ─────
        SizedBox(
          width: 400,
          child: DesktopPanel(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Icon(Icons.receipt_long_rounded, size: 18, color: primary),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'مسودة الفاتورة (${draft.lines.length})',
                        style: TextStyle(
                          fontSize: 14.5,
                          fontWeight: FontWeight.w900,
                          color: AppColors.textOf(context),
                        ),
                      ),
                    ),
                    if (draft.lines.isNotEmpty)
                      TextButton.icon(
                        style: TextButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                        ),
                        onPressed: () {
                          draftCtl.clear();
                          _paidCtrl.clear();
                          _refCtrl.clear();
                          _notesCtrl.clear();
                        },
                        icon: Icon(Icons.delete_sweep_outlined,
                            size: 16, color: AppColors.dangerOf(context)),
                        label: Text(
                          context.tr('تفريغ'),
                          style: TextStyle(
                            fontSize: 12,
                            color: AppColors.dangerOf(context),
                          ),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: DropdownButtonFormField<int?>(
                        initialValue: suppliers
                                .any((s) => s.id == draft.supplierId)
                            ? draft.supplierId
                            : null,
                        isExpanded: true,
                        decoration: InputDecoration(
                          labelText: context.tr('المورد / التاجر'),
                          isDense: true,
                          contentPadding:
                              const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                        ),
                        items: [
                          DropdownMenuItem<int?>(
                            value: null,
                            child: Text(context.tr('شراء نقدي مباشر (بدون مورد)')),
                          ),
                          for (final s in suppliers)
                            DropdownMenuItem<int?>(
                              value: s.id,
                              child: Text('${s.name} (${s.currency})',
                                  overflow: TextOverflow.ellipsis),
                            ),
                        ],
                        onChanged: (v) {
                          final sel =
                              suppliers.where((s) => s.id == v).firstOrNull;
                          final defCurRaw = (ref
                                      .read(settingsProvider)
                                      .valueOrNull?['defaultCurrency'] ??
                                  'YER')
                              .trim();
                          final defCur = defCurRaw.isEmpty ? 'YER' : defCurRaw;
                          draftCtl.setSupplier(
                            v,
                            currency: sel?.currency ?? defCur,
                          );
                        },
                      ),
                    ),
                    const SizedBox(width: 6),
                    IconButton.filledTonal(
                      tooltip: context.tr('إضافة مورد جديد'),
                      visualDensity: VisualDensity.compact,
                      onPressed: () => openAccountForm(
                        context,
                        ref,
                        presetKind: AccountKind.supplier,
                      ),
                      icon: const Icon(Icons.person_add_alt_1_rounded, size: 18),
                    ),
                    const SizedBox(width: 4),
                    IconButton(
                      tooltip: context.tr('خيارات إضافية'),
                      visualDensity: VisualDensity.compact,
                      onPressed: () => setState(
                        () => _showExtraHeaderFields = !_showExtraHeaderFields,
                      ),
                      icon: Icon(
                        _showExtraHeaderFields
                            ? Icons.expand_less_rounded
                            : Icons.tune_rounded,
                        size: 18,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: SegmentedButton<String>(
                        style: const ButtonStyle(
                          visualDensity: VisualDensity.compact,
                        ),
                        segments: [
                          ButtonSegment(value: 'cash', label: Text(context.tr('نقداً'))),
                          ButtonSegment(value: 'credit', label: Text(context.tr('آجل'))),
                          ButtonSegment(value: 'partial', label: Text(context.tr('جزئي'))),
                        ],
                        selected: {draft.paymentMode},
                        onSelectionChanged: (s) =>
                            draftCtl.setPaymentMode(s.first),
                      ),
                    ),
                    if (draft.paymentMode == 'partial') ...[
                      const SizedBox(width: 8),
                      SizedBox(
                        width: 110,
                        child: TextField(
                          controller: _paidCtrl,
                          keyboardType: const TextInputType.numberWithOptions(
                              decimal: true),
                          inputFormatters: const [ThousandsFormatter()],
                          decoration: InputDecoration(
                            labelText: 'المدفوع (${activeCur.symbol})',
                            isDense: true,
                            contentPadding: const EdgeInsets.symmetric(
                                horizontal: 8, vertical: 8),
                          ),
                          onChanged: draftCtl.setPaidText,
                        ),
                      ),
                    ],
                  ],
                ),
                _buildPurchaseErpSelectorsRow(draft),
                if (_showExtraHeaderFields) ...[
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: InkWell(
                          onTap: () async {
                            final picked = await showDatePicker(
                              context: context,
                              initialDate: draft.date,
                              firstDate: DateTime(2020),
                              lastDate: DateTime(2100),
                            );
                            if (picked != null) draftCtl.setDate(picked);
                          },
                          child: InputDecorator(
                            decoration: InputDecoration(
                              labelText: context.tr('التاريخ'),
                              isDense: true,
                              contentPadding: const EdgeInsets.symmetric(
                                  horizontal: 8, vertical: 6),
                            ),
                            child: Text(Fmt.date(draft.date),
                                style: const TextStyle(fontSize: 12)),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: DropdownButtonFormField<String>(
                          key: ValueKey('desktop_purchase_cur_$effectiveCurCode'),
                          initialValue:
                              curs.any((c) => c.code == effectiveCurCode)
                                  ? effectiveCurCode
                                  : curs.first.code,
                          isExpanded: true,
                          decoration: InputDecoration(
                            labelText: context.tr('العملة'),
                            isDense: true,
                            contentPadding: const EdgeInsets.symmetric(
                                horizontal: 8, vertical: 6),
                          ),
                          items: curs
                              .map((c) => DropdownMenuItem(
                                    value: c.code,
                                    child: Text('${c.symbol} ${c.code}',
                                        style: const TextStyle(fontSize: 12)),
                                  ))
                              .toList(),
                          onChanged: supCurCode.isNotEmpty
                              ? null
                              : (v) {
                                  if (v != null) draftCtl.setCurrency(v);
                                },
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: _refCtrl,
                          style: const TextStyle(fontSize: 12),
                          decoration: InputDecoration(
                            labelText: context.tr('رقم فاتورة المورد'),
                            isDense: true,
                            contentPadding: const EdgeInsets.symmetric(
                                horizontal: 8, vertical: 6),
                          ),
                          onChanged: draftCtl.setRefText,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: TextField(
                          controller: _notesCtrl,
                          style: const TextStyle(fontSize: 12),
                          decoration: InputDecoration(
                            labelText: context.tr('ملاحظات'),
                            isDense: true,
                            contentPadding: const EdgeInsets.symmetric(
                                horizontal: 8, vertical: 6),
                          ),
                          onChanged: draftCtl.setNotesText,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 6,
                    children: [
                      FilterChip(
                        visualDensity: VisualDensity.compact,
                        selected: draft.updateCost,
                        onSelected: draftCtl.setUpdateCost,
                        label: Text(context.tr('تحديث التكلفة'),
                            style: const TextStyle(fontSize: 11)),
                      ),
                      FilterChip(
                        visualDensity: VisualDensity.compact,
                        selected: draft.updateSell,
                        onSelected: draftCtl.setUpdateSell,
                        label: Text(context.tr('تحديث البيع'),
                            style: const TextStyle(fontSize: 11)),
                      ),
                    ],
                  ),
                ],
                const Divider(height: 16),
                Expanded(
                  child: draft.lines.isEmpty
                      ? const Center(
                          child: EmptyState(
                            icon: Icons.shopping_bag_outlined,
                            title: 'المسودة فارغة',
                            message:
                                'انقر على أي صنف من القائمة لإضافته إلى الفاتورة.',
                          ),
                        )
                      : ListView.separated(
                          itemCount: draft.lines.length,
                          separatorBuilder: (_, __) => const Divider(height: 8),
                          itemBuilder: (_, i) {
                            final l = draft.lines[i];
                            return Row(
                              children: [
                                Expanded(
                                  child: InkWell(
                                    onTap: () => _editDraftLineSheet(i, l),
                                    borderRadius: BorderRadius.circular(8),
                                    child: Padding(
                                      padding: const EdgeInsets.symmetric(
                                          vertical: 4),
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            '${i + 1}. ${l.item.name}',
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: const TextStyle(
                                              fontSize: 12.5,
                                              fontWeight: FontWeight.w800,
                                            ),
                                          ),
                                          Text(
                                            '${Fmt.qty(l.quantity)} ${l.resolvedUnitName} × ${Fmt.moneyFor(l.buyPrice, activeCur)}',
                                            style: TextStyle(
                                              fontSize: 11,
                                              color:
                                                  AppColors.text2Of(context),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                                Text(
                                  '${Fmt.moneyFor(l.subtotal, activeCur)} ${activeCur.symbol}',
                                  style: desktopTabularStyle(
                                    context,
                                    fontSize: 12.5,
                                    color: primary,
                                  ),
                                ),
                                IconButton(
                                  visualDensity: VisualDensity.compact,
                                  constraints: const BoxConstraints(
                                      minWidth: 28, minHeight: 28),
                                  padding: EdgeInsets.zero,
                                  icon: Icon(
                                    Icons.delete_outline,
                                    size: 16,
                                    color: AppColors.dangerOf(context),
                                  ),
                                  onPressed: () => draftCtl.removeLine(i),
                                ),
                              ],
                            );
                          },
                        ),
                ),
                const Divider(height: 14),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    const Text(
                      'الإجمالي:',
                      style:
                          TextStyle(fontSize: 14, fontWeight: FontWeight.w800),
                    ),
                    Text(
                      '${Fmt.moneyFor(draft.total, activeCur)} ${activeCur.symbol}',
                      style: desktopTabularStyle(
                        context,
                        fontSize: 18,
                        fontWeight: FontWeight.w900,
                        color: primary,
                      ),
                    ),
                  ],
                ),
                if (draft.paymentMode == 'partial') ...[
                  const SizedBox(height: 4),
                  Text(
                    'المدفوع: ${Fmt.moneyFor(paid, activeCur)} • المتبقي: ${Fmt.moneyFor(rem, activeCur)} ${activeCur.symbol}',
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w700,
                      color: Colors.orange.shade800,
                    ),
                  ),
                ],
                const SizedBox(height: 10),
                Row(
                  children: [
                    OutlinedButton(
                      key: const ValueKey('purchase_preview_invoice_btn'),
                      onPressed: _openInvoicePreviewSheet,
                      child: const Icon(Icons.visibility_outlined, size: 18),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: SizedBox(
                        height: 42,
                        child: FilledButton.icon(
                          key: const ValueKey('purchase_confirm_save_btn'),
                          onPressed: _saving || draft.lines.isEmpty
                              ? null
                              : () async {
                                  await _saveInvoice();
                                },
                          icon: _saving
                              ? const SizedBox(
                                  width: 16,
                                  height: 16,
                                  child: CircularProgressIndicator(
                                      strokeWidth: 2, color: Colors.white),
                                )
                              : const Icon(Icons.check_circle_outline,
                                  size: 18),
                          label: Text(
                            _saving
                                ? 'جارٍ الترحيل...'
                                : 'اعتماد وحفظ الفاتورة',
                            style: const TextStyle(
                              fontWeight: FontWeight.w800,
                              fontSize: 13.5,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildCatalogRowCard(
    Item it,
    Map<int, double> lineQtyByItemId,
    List<CurrencyDef> curs,
    CurrencyDef activeCur,
    PurchaseDraft draft,
    PurchaseDraftNotifier draftCtl,
    bool isRestaurant,
    bool dark,
    Color primary,
  ) {
    final inDraftQty = it.id != null ? (lineQtyByItemId[it.id!] ?? 0) : 0.0;
    final isOut = it.quantity <= 0;
    final stockColor = isOut
        ? AppColors.dangerOf(context)
        : (it.minQuantity > 0 && it.quantity <= it.minQuantity
            ? Colors.orange.shade700
            : AppColors.greenOf(context));
    final itemCur = curs.firstWhere(
      (c) => c.code.toUpperCase() == it.currency.trim().toUpperCase(),
      orElse: () => activeCur,
    );

    return Container(
      key: ValueKey('purchase_catalog_item_${it.id}'),
      margin: const EdgeInsets.only(bottom: 5),
      decoration: BoxDecoration(
        color: inDraftQty > 0
            ? primary.withValues(alpha: dark ? 0.14 : 0.06)
            : (dark ? AppColors.surface2Of(context) : Colors.white),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: inDraftQty > 0
              ? primary
              : (isOut
                  ? AppColors.dangerOf(context).withValues(alpha: 0.35)
                  : AppColors.borderOf(context)),
        ),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: () {
          draftCtl.addOrIncrementItem(it);
          Sfx.click();
        },
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
          child: Row(
            children: [
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                decoration: BoxDecoration(
                  color: stockColor.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(7),
                ),
                child: Text(
                  isOut ? 'نفد (0)' : Fmt.qty(it.quantity),
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w800,
                    color: stockColor,
                  ),
                ),
              ),
              const SizedBox(width: 9),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Text(
                      it.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontWeight: FontWeight.w800,
                        fontSize: 13,
                      ),
                    ),
                    if (!isRestaurant)
                      Text(
                        '${Fmt.moneyFor(it.buyPrice, itemCur)} ${itemCur.symbol} · ${it.unit}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11,
                          color: AppColors.text2Of(context),
                        ),
                      ),
                  ],
                ),
              ),
              if (inDraftQty > 0)
                InkWell(
                  borderRadius: BorderRadius.circular(8),
                  onTap: () {
                    final lineIdx =
                        draft.lines.indexWhere((l) => l.item.id == it.id);
                    if (lineIdx >= 0) {
                      _editDraftLineSheet(lineIdx, draft.lines[lineIdx]);
                    }
                  },
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    decoration: BoxDecoration(
                      color: primary,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      '×${Fmt.qty(inDraftQty)}',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w900,
                        color: Theme.of(context).colorScheme.onPrimary,
                      ),
                    ),
                  ),
                )
              else
                Icon(
                  Icons.add_circle_outline_rounded,
                  size: 19,
                  color: primary,
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildNewInvoiceTab() {
    final draft = ref.watch(purchaseDraftProvider);
    final draftCtl = ref.read(purchaseDraftProvider.notifier);
    _syncControllersFromDraft(draft);

    final allAccounts =
        ref.watch(allAccountsProvider).valueOrNull ?? const <Account>[];
    final suppliers =
        allAccounts.where((a) => a.kind == AccountKind.supplier).toList();
    final selectedSupplier = draft.supplierId == null
        ? null
        : suppliers.where((s) => s.id == draft.supplierId).firstOrNull;
    final supCurCode = selectedSupplier?.currency.trim() ?? '';
    final effectiveCurCode =
        supCurCode.isNotEmpty ? supCurCode : draft.currency;
    if (supCurCode.isNotEmpty &&
        supCurCode.toUpperCase() != draft.currency.trim().toUpperCase()) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) draftCtl.setCurrency(supCurCode);
      });
    }
    final allItems = ref.watch(itemsProvider).valueOrNull ?? const <Item>[];
    final sections =
        ref.watch(sectionsProvider).valueOrNull ?? const <Section>[];
    final categories =
        ref.watch(itemCategoriesProvider).valueOrNull ?? const <ItemCategory>[];
    final curs =
        ref.watch(currenciesProvider).valueOrNull ?? kDefaultCurrencies;
    final activeCur = curs.firstWhere(
      (c) => c.code == effectiveCurCode,
      orElse: () => curs.first,
    );
    final isRestaurant = ref.watch(isRestaurantActivityProvider);
    final dark = Theme.of(context).brightness == Brightness.dark;
    final primary = AppColors.primaryOf(context);

    final catSectionById = <int, int?>{
      for (final c in categories)
        if (c.id != null) c.id!: c.sectionId,
    };
    final activeSecIds = sections.map((s) => s.id).toSet();
    final hasGeneralItems = allItems.any((it) {
      final sid = it.sectionId ??
          (it.categoryId != null ? catSectionById[it.categoryId!] : null);
      return sid == null ||
          sid == kGeneralSectionId ||
          !activeSecIds.contains(sid);
    });

    // تصفية وترتيب الأصناف المباشرة:
    // 1) تصفية حسب البحث أو القسم (بدون فئات).
    // 2) ترتيب النافد (quantity <= 0) أولاً ثم تصاعدياً حسب الرصيد المتبقي.
    final supportsMultiUnit =
        !isRestaurant && ref.watch(supportsMultiUnitProvider);
    final q = _catalogQuery.trim();
    final filteredCatalog = allItems.where((it) {
      if (q.isNotEmpty) {
        return itemSearchTier(
              query: q,
              name: it.name,
              sku: it.sku,
              extraBarcodes: it.unitBarcodes,
              category: it.category,
              notes: it.notes,
              plu: it.plu,
              id: it.id,
            ) >
            ItemSearchTier.none;
      }
      if (_selectedSectionId != null) {
        final sid = it.sectionId ??
            (it.categoryId != null ? catSectionById[it.categoryId!] : null);
        if (_selectedSectionId == kGeneralSectionId) {
          return sid == null ||
              sid == kGeneralSectionId ||
              !activeSecIds.contains(sid);
        }
        return sid == _selectedSectionId;
      }
      return true;
    }).toList()
      ..sort((a, b) {
        final aOut = a.quantity <= 0 ? 0 : 1;
        final bOut = b.quantity <= 0 ? 0 : 1;
        if (aOut != bOut) return aOut.compareTo(bOut);
        final qtyCmp = a.quantity.compareTo(b.quantity);
        if (qtyCmp != 0) return qtyCmp;
        return a.name.compareTo(b.name);
      });

    final lineQtyByItemId = <int, double>{};
    for (final l in draft.lines) {
      final id = l.item.id;
      if (id != null) {
        lineQtyByItemId[id] = (lineQtyByItemId[id] ?? 0) + l.baseQuantity;
      }
    }

    return Column(
      children: [
        // 1) بيانات المورد والدفع المضغوطة أعلى الشاشة
        Container(
          color: dark ? AppColors.surfaceOf(context) : Colors.white,
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 6),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    flex: 5,
                    child: DropdownButtonFormField<int?>(
                      initialValue: suppliers
                              .any((s) => s.id == draft.supplierId)
                          ? draft.supplierId
                          : null,
                      isExpanded: true,
                      decoration: InputDecoration(
                        labelText: context.tr('المورد / التاجر'),
                        isDense: true,
                        contentPadding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 8),
                      ),
                      items: [
                        DropdownMenuItem<int?>(
                          value: null,
                          child: Text(context.tr('شراء نقدي مباشر (بدون مورد)')),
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
                        final sel =
                            suppliers.where((s) => s.id == v).firstOrNull;
                        final defCurRaw = (ref
                                    .read(settingsProvider)
                                    .valueOrNull?['defaultCurrency'] ??
                                'YER')
                            .trim();
                        final defCur =
                            defCurRaw.isEmpty ? 'YER' : defCurRaw;
                        draftCtl.setSupplier(
                          v,
                          currency: sel?.currency ?? defCur,
                        );
                      },
                    ),
                  ),
                  const SizedBox(width: 6),
                  IconButton.filledTonal(
                    tooltip: context.tr('إضافة مورد جديد'),
                    visualDensity: VisualDensity.compact,
                    onPressed: () async {
                      await openAccountForm(
                        context,
                        ref,
                        presetKind: AccountKind.supplier,
                      );
                    },
                    icon: const Icon(Icons.person_add_alt_1_rounded, size: 18),
                  ),
                  const SizedBox(width: 4),
                  IconButton(
                    tooltip: _showExtraHeaderFields
                        ? 'إخفاء التفاصيل الإضافية'
                        : 'تفاصيل الفاتورة (تاريخ/عملة/مرجع)',
                    visualDensity: VisualDensity.compact,
                    onPressed: () => setState(
                      () => _showExtraHeaderFields = !_showExtraHeaderFields,
                    ),
                    icon: Icon(
                      _showExtraHeaderFields
                          ? Icons.expand_less_rounded
                          : Icons.tune_rounded,
                      size: 20,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Row(
                children: [
                  Expanded(
                    child: SegmentedButton<String>(
                      style: const ButtonStyle(
                        visualDensity: VisualDensity.compact,
                      ),
                      segments: [
                        ButtonSegment(value: 'cash', label: Text(context.tr('نقداً'))),
                        ButtonSegment(value: 'credit', label: Text(context.tr('آجل'))),
                        ButtonSegment(value: 'partial', label: Text(context.tr('جزئي'))),
                      ],
                      selected: {draft.paymentMode},
                      onSelectionChanged: (s) =>
                          draftCtl.setPaymentMode(s.first),
                    ),
                  ),
                  if (draft.paymentMode == 'partial') ...[
                    const SizedBox(width: 8),
                    SizedBox(
                      width: 115,
                      child: TextField(
                        controller: _paidCtrl,
                        keyboardType: const TextInputType.numberWithOptions(
                            decimal: true),
                        inputFormatters: const [ThousandsFormatter()],
                        decoration: InputDecoration(
                          labelText: 'المدفوع (${activeCur.symbol})',
                          isDense: true,
                          contentPadding: const EdgeInsets.symmetric(
                              horizontal: 8, vertical: 8),
                        ),
                        onChanged: draftCtl.setPaidText,
                      ),
                    ),
                  ],
                ],
              ),
              _buildPurchaseErpSelectorsRow(draft),
              if (_showExtraHeaderFields) ...[
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: InkWell(
                        onTap: () async {
                          final picked = await showDatePicker(
                            context: context,
                            initialDate: draft.date,
                            firstDate: DateTime(2020),
                            lastDate: DateTime(2100),
                          );
                          if (picked != null) draftCtl.setDate(picked);
                        },
                        child: InputDecorator(
                          decoration: InputDecoration(
                            labelText: context.tr('التاريخ'),
                            isDense: true,
                            contentPadding: const EdgeInsets.symmetric(
                                horizontal: 10, vertical: 8),
                          ),
                          child: Text(Fmt.date(draft.date)),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: DropdownButtonFormField<String>(
                        key: ValueKey('purchase_cur_$effectiveCurCode'),
                        initialValue:
                            curs.any((c) => c.code == effectiveCurCode)
                                ? effectiveCurCode
                                : curs.first.code,
                        isExpanded: true,
                        decoration: InputDecoration(
                          labelText: supCurCode.isNotEmpty
                              ? 'العملة (مطابقة للمورد)'
                              : 'العملة',
                          isDense: true,
                          contentPadding: const EdgeInsets.symmetric(
                              horizontal: 10, vertical: 8),
                        ),
                        items: curs
                            .map((c) => DropdownMenuItem(
                                  value: c.code,
                                  child: Text('${c.symbol} ${c.code}'),
                                ))
                            .toList(),
                        onChanged: supCurCode.isNotEmpty
                            ? null
                            : (v) {
                                if (v != null) draftCtl.setCurrency(v);
                              },
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _refCtrl,
                        decoration: InputDecoration(
                          labelText: context.tr('رقم فاتورة المورد'),
                          isDense: true,
                          contentPadding: const EdgeInsets.symmetric(
                              horizontal: 10, vertical: 8),
                        ),
                        onChanged: draftCtl.setRefText,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: TextField(
                        controller: _notesCtrl,
                        decoration: InputDecoration(
                          labelText: context.tr('ملاحظات'),
                          isDense: true,
                          contentPadding: const EdgeInsets.symmetric(
                              horizontal: 10, vertical: 8),
                        ),
                        onChanged: draftCtl.setNotesText,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 6,
                  children: [
                    FilterChip(
                      visualDensity: VisualDensity.compact,
                      selected: draft.updateCost,
                      onSelected: draftCtl.setUpdateCost,
                      label: Text(context.tr('تحديث تكلفة الشراء'),
                          style: const TextStyle(fontSize: 11)),
                    ),
                    FilterChip(
                      visualDensity: VisualDensity.compact,
                      selected: draft.updateSell,
                      onSelected: draftCtl.setUpdateSell,
                      label: Text(context.tr('تحديث سعر البيع'),
                          style: const TextStyle(fontSize: 11)),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),

        // 2) البحث + الباركود + زر صنف جديد المؤجل
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 4, 12, 6),
          child: Row(
            children: [
              Expanded(
                child: TextField(
                  key: const ValueKey('purchase_catalog_search'),
                  controller: _catalogSearchCtrl,
                  decoration: InputDecoration(
                    hintText: context.tr('ابحث باسم الصنف أو الباركود أو الرقم…'),
                    prefixIcon: const Icon(Icons.search_rounded, size: 19),
                    suffixIcon: _catalogQuery.isNotEmpty
                        ? IconButton(
                            icon: const Icon(Icons.close, size: 17),
                            onPressed: () {
                              _catalogSearchCtrl.clear();
                              setState(() => _catalogQuery = '');
                            },
                          )
                        : null,
                    isDense: true,
                    contentPadding: const EdgeInsets.symmetric(
                        horizontal: 10, vertical: 8),
                  ),
                  onChanged: (v) => setState(() => _catalogQuery = v.trim()),
                ),
              ),
              const SizedBox(width: 6),
              IconButton.filledTonal(
                tooltip: context.tr('مسح باركود الصنف'),
                visualDensity: VisualDensity.compact,
                onPressed: () async {
                  final code = await scanBarcode(context);
                  if (code == null || code.isEmpty) return;
                  final found = await ref.read(repoProvider).items(q: code);
                  if (!mounted) return;
                  if (found.isEmpty) {
                    showSnack(context, 'لم يُعثر على صنف بالباركود $code',
                        error: true);
                    return;
                  }
                  final firstItem = found.first;
                  final match = firstItem.matchBarcode(code);
                  if (supportsMultiUnit && match.unit != null) {
                    draftCtl.addOrIncrementItem(
                      firstItem,
                      unitName: match.unit!.name,
                      unitFactor: match.unit!.normalizedFactor,
                      buyPrice: firstItem.buyPrice > 0
                          ? firstItem.buyPrice * match.unit!.normalizedFactor
                          : null,
                      sellPrice: match.unit!.sellPrice,
                    );
                  } else {
                    draftCtl.addOrIncrementItem(firstItem);
                  }
                  Sfx.click();
                },
                icon: const Icon(Icons.qr_code_scanner_rounded, size: 19),
              ),
              const SizedBox(width: 6),
              FilledButton.tonalIcon(
                key: const ValueKey('purchase_new_item_btn'),
                style: FilledButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
                ),
                onPressed: _addNewDraftItem,
                icon: const Icon(Icons.add_box_outlined, size: 17),
                label: Text(
                  context.tr('صنف جديد'),
                  style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w800),
                ),
              ),
            ],
          ),
        ),

        // 3) شريط الأقسام مباشرة أسفل البحث (بدون فئات نهائياً)
        if (sections.isNotEmpty && _catalogQuery.isEmpty)
          SizedBox(
            key: const ValueKey('purchase_sections_strip'),
            height: 38,
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              children: [
                _sectionChip(
                  label: 'كل الأقسام',
                  icon: Icons.apps_rounded,
                  selected: _selectedSectionId == null,
                  color: primary,
                  dark: dark,
                  onTap: () => setState(() => _selectedSectionId = null),
                ),
                for (var i = 0; i < sections.length; i++) ...[
                  const SizedBox(width: 6),
                  _sectionChip(
                    label: sections[i].name,
                    icon: IconCatalog.of(sections[i].iconKey),
                    selected: _selectedSectionId == sections[i].id,
                    color: IconCatalog.resolveTone(
                      colorHex: sections[i].colorHex,
                      iconKey: sections[i].iconKey,
                      fallbackSeed: sections[i].id ?? i,
                    ).foreground,
                    dark: dark,
                    onTap: () =>
                        setState(() => _selectedSectionId = sections[i].id),
                  ),
                ],
                if (hasGeneralItems) ...[
                  const SizedBox(width: 6),
                  _sectionChip(
                    label: 'عام',
                    icon: Icons.category_outlined,
                    selected: _selectedSectionId == kGeneralSectionId,
                    color: const Color(0xFF475569),
                    dark: dark,
                    onTap: () =>
                        setState(() => _selectedSectionId = kGeneralSectionId),
                  ),
                ],
              ],
            ),
          ),
        const SizedBox(height: 4),

        // 4) قائمة الأصناف المباشرة (النافدة أولاً ثم الأقل كمية) ببطاقات مدمجة
        Expanded(
          child: filteredCatalog.isEmpty && draft.lines.isEmpty
              ? const Center(
                  child: EmptyState(
                    icon: Icons.inventory_2_outlined,
                    title: 'لا توجد أصناف مطابقة',
                    message:
                        'غيّر نص البحث أو اضغط «صنف جديد» لإضافة صنف مباشرة إلى المسودة.',
                  ),
                )
              : ListView.builder(
                  padding: const EdgeInsets.fromLTRB(12, 4, 12, 16),
                  itemCount: filteredCatalog.length,
                  itemBuilder: (_, idx) {
                    final it = filteredCatalog[idx];
                    final inDraftQty =
                        it.id != null ? (lineQtyByItemId[it.id!] ?? 0) : 0.0;
                    final isOut = it.quantity <= 0;
                    final stockColor = isOut
                        ? AppColors.dangerOf(context)
                        : (it.minQuantity > 0 && it.quantity <= it.minQuantity
                            ? Colors.orange.shade700
                            : AppColors.greenOf(context));

                    return Container(
                      key: ValueKey('purchase_catalog_item_${it.id}'),
                      margin: const EdgeInsets.only(bottom: 5),
                      decoration: BoxDecoration(
                        color: inDraftQty > 0
                            ? primary.withValues(alpha: dark ? 0.14 : 0.06)
                            : (dark ? AppColors.surfaceOf(context) : Colors.white),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                          color: inDraftQty > 0
                              ? primary
                              : (isOut
                                  ? AppColors.dangerOf(context)
                                      .withValues(alpha: 0.35)
                                  : AppColors.borderOf(context)),
                        ),
                      ),
                      child: InkWell(
                        borderRadius: BorderRadius.circular(10),
                        onTap: () {
                          draftCtl.addOrIncrementItem(it);
                          Sfx.click();
                        },
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 10, vertical: 7),
                          child: Row(
                            children: [
                              Container(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 7, vertical: 3),
                                decoration: BoxDecoration(
                                  color: stockColor.withValues(alpha: 0.12),
                                  borderRadius: BorderRadius.circular(7),
                                ),
                                child: Text(
                                  isOut
                                      ? 'نفد (0)'
                                      : Fmt.qty(it.quantity),
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w800,
                                    color: stockColor,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 9),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      it.name,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        fontWeight: FontWeight.w800,
                                        fontSize: 13.5,
                                      ),
                                    ),
                                    if (!isRestaurant)
                                      () {
                                        final itemCur = curs.firstWhere(
                                          (c) =>
                                              c.code.toUpperCase() ==
                                              it.currency.trim().toUpperCase(),
                                          orElse: () => activeCur,
                                        );
                                        return Text(
                                          'شراء حالي: ${Fmt.moneyFor(it.buyPrice, itemCur)} ${itemCur.symbol} · ${it.unit}',
                                          style: TextStyle(
                                            fontSize: 11,
                                            color: AppColors.text2Of(context),
                                          ),
                                        );
                                      }(),
                                  ],
                                ),
                              ),
                              if (inDraftQty > 0) ...[
                                const SizedBox(width: 6),
                                InkWell(
                                  borderRadius: BorderRadius.circular(8),
                                  onTap: () {
                                    final lineIdx = draft.lines.indexWhere(
                                        (l) => l.item.id == it.id);
                                    if (lineIdx >= 0) {
                                      _editDraftLineSheet(
                                          lineIdx, draft.lines[lineIdx]);
                                    }
                                  },
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 8, vertical: 4),
                                    decoration: BoxDecoration(
                                      color: primary,
                                      borderRadius: BorderRadius.circular(8),
                                    ),
                                    child: Text(
                                      '×${Fmt.qty(inDraftQty)}',
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        fontWeight: FontWeight.w900,
                                        color: Theme.of(context)
                                            .colorScheme
                                            .onPrimary,
                                      ),
                                    ),
                                  ),
                                ),
                              ] else
                                Icon(
                                  Icons.add_circle_outline_rounded,
                                  size: 20,
                                  color: primary,
                                ),
                            ],
                          ),
                        ),
                      ),
                    );
                  },
                ),
        ),

        // 5) شريط سفلي مدمج يحتوي على زر «عرض فاتورة المشتريات»
        SafeArea(
          top: false,
          child: Container(
            key: const ValueKey('purchase_bottom_bar'),
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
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
                        '${draft.lines.length} أصناف في المسودة${draft.pendingNewItems.isNotEmpty ? ' (${draft.pendingNewItems.length} جديد)' : ''}',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                          color: AppColors.text2Of(context),
                        ),
                      ),
                      Text(
                        '${Fmt.moneyFor(draft.total, activeCur)} ${activeCur.symbol}',
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w900,
                          color: primary,
                        ),
                      ),
                    ],
                  ),
                ),
                FilledButton.icon(
                  key: const ValueKey('purchase_preview_invoice_btn'),
                  onPressed: _openInvoicePreviewSheet,
                  icon: const Icon(Icons.receipt_long_rounded, size: 18),
                  label: Text(context.tr('عرض فاتورة المشتريات')),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _sectionChip({
    required String label,
    required IconData icon,
    required bool selected,
    required Color color,
    required bool dark,
    required VoidCallback onTap,
  }) {
    final fg = selected
        ? (ThemeData.estimateBrightnessForColor(color) == Brightness.dark
            ? Colors.white
            : const Color(0xFF18181B))
        : (dark ? Colors.white70 : color);
    return Material(
      color: selected
          ? color
          : (dark
              ? color.withValues(alpha: 0.16)
              : color.withValues(alpha: 0.10)),
      borderRadius: BorderRadius.circular(10),
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: selected ? color : color.withValues(alpha: 0.28),
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 15, color: fg),
              const SizedBox(width: 5),
              Text(
                label,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w800,
                  color: fg,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildHistoryTab({bool desktop = false}) {
    final listAsync = ref.watch(purchaseInvoicesProvider);
    final curs =
        ref.watch(currenciesProvider).valueOrNull ?? kDefaultCurrencies;

    return Column(
      children: [
        if (desktop)
          DesktopToolbar(
            searchField: SizedBox(
              height: 38,
              child: TextField(
                style: TextStyle(fontSize: 13, color: AppColors.textOf(context)),
                decoration: InputDecoration(
                  hintText: context.tr('ابحث برقم الفاتورة أو اسم المورد…'),
                  prefixIcon: const Icon(Icons.search, size: 18),
                  isDense: true,
                ),
                onChanged: (v) => setState(() => _historyQuery = v.trim()),
              ),
            ),
            actions: [
              OutlinedButton.icon(
                onPressed: () => openPurchaseReturnDialog(context, ref),
                icon: const Icon(Icons.assignment_return_outlined, size: 17),
                label: Text(context.tr('مرتجع مشتريات حر')),
              ),
            ],
          )
        else
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 10, 14, 6),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    decoration: InputDecoration(
                      hintText: context.tr('ابحث برقم الفاتورة أو اسم المورد...'),
                      prefixIcon: const Icon(Icons.search, size: 19),
                      isDense: true,
                    ),
                    onChanged: (v) => setState(() => _historyQuery = v.trim()),
                  ),
                ),
                const SizedBox(width: 8),
                IconButton.filledTonal(
                  tooltip: context.tr('مرتجع مشتريات حر'),
                  icon: const Icon(Icons.assignment_return_outlined, size: 20),
                  onPressed: () => openPurchaseReturnDialog(context, ref),
                ),
              ],
            ),
          ),
        if (desktop) const SizedBox(height: 10),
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
              final q = _historyQuery.trim();
              final filtered = q.isEmpty
                  ? list
                  : list
                      .where((p) => Fmt.smartContains(
                            '${p.supplierName} ${p.tx.reference} ${p.tx.description}',
                            q,
                          ))
                      .toList();
              if (filtered.isEmpty) {
                return const EmptyState(
                  icon: Icons.receipt_long_outlined,
                  title: 'لا توجد فواتير مشتريات بعد',
                  message: 'ستظهر فواتير المشتريات المسجلة هنا.',
                );
              }
              if (desktop) {
                return DesktopDataTable(
                  shrinkWrap: false,
                  columns: const [
                    DesktopTableColumn(
                      label: 'المرجع',
                      minWidth: 96,
                      flex: 1,
                    ),
                    DesktopTableColumn(
                      label: 'المورد / التاجر',
                      minWidth: 160,
                      flex: 2,
                    ),
                    DesktopTableColumn(
                      label: 'الأصناف / الكمية',
                      minWidth: 130,
                      flex: 2,
                    ),
                    DesktopTableColumn(
                      label: 'التاريخ',
                      minWidth: 105,
                      flex: 1,
                    ),
                    DesktopTableColumn(
                      label: 'حالة الدفع',
                      minWidth: 100,
                      flex: 1,
                      alignment: AlignmentDirectional.center,
                    ),
                    DesktopTableColumn(
                      label: 'الإجمالي',
                      minWidth: 110,
                      flex: 1,
                      alignment: AlignmentDirectional.centerEnd,
                    ),
                  ],
                  rows: [
                    for (final p in filtered)
                      () {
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
                        return DesktopTableRowData(
                          onTap: () => _openPurchaseDetails(p, cur),
                          cells: [
                            Text(
                              '#${p.tx.reference}',
                              style: desktopTabularStyle(context,
                                  fontSize: 12.5, fontWeight: FontWeight.w800),
                            ),
                            Text(
                              p.supplierName,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                  fontSize: 13, fontWeight: FontWeight.w800),
                            ),
                            Text(
                              '${p.lineCount} أصناف (${Fmt.qty(p.totalQuantity)})',
                              style: TextStyle(
                                  fontSize: 12,
                                  color: AppColors.text2Of(context)),
                            ),
                            Text(
                              Fmt.date(p.tx.date),
                              style: desktopTabularStyle(context,
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                  color: AppColors.text3Of(context)),
                            ),
                            DesktopStatusBadge(
                                label: modeLabel, color: modeColor),
                            Text(
                              '${Fmt.moneyFor(p.tx.amount, cur)} ${cur.symbol}',
                              style: desktopTabularStyle(
                                context,
                                fontSize: 13,
                                fontWeight: FontWeight.w900,
                                color: AppColors.primaryOf(context),
                              ),
                            ),
                          ],
                        );
                      }(),
                  ],
                );
              }
              return RefreshIndicator(
                onRefresh: () async => bump(ref),
                child: ListView.separated(
                  padding: const EdgeInsets.fromLTRB(14, 6, 14, 24),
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
    final perms = ref.read(effectivePermissionsProvider).valueOrNull;
    final canDelete = perms?.canDeleteTx ?? (me?.can('delete_tx') ?? false);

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
                    tooltip: ctx.tr('حذف الفاتورة وعكس المخزون'),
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
                      final repo = ref.read(repoProvider);
                      final container = ProviderScope.containerOf(
                        context,
                        listen: false,
                      );
                      await repo.deleteTx(p.tx.id!);
                      final trashId = await repo.latestTrashIdForStore(
                        'transactions',
                      );
                      container.read(refreshProvider.notifier).state++;
                      if (ctx.mounted) Navigator.pop(ctx);
                      if (context.mounted && trashId != null) {
                        showUndoDeleteSnack(
                          context,
                          message: 'تم حذف فاتورة المشتريات وتحديث الرصيد',
                          onUndo: () async {
                            await repo.restoreFromTrash(trashId);
                            container.read(refreshProvider.notifier).state++;
                          },
                        );
                      }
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
            const Divider(height: 16),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(ctx.tr('إجمالي الفاتورة:'),
                    style: const TextStyle(fontWeight: FontWeight.w800)),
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
            if (p.tx.id != null) ...[
              const SizedBox(height: 12),
              OutlinedButton.icon(
                icon: const Icon(Icons.assignment_return_outlined, size: 18),
                label: Text(ctx.tr('إنشاء مرتجع مشتريات من هذه الفاتورة')),
                onPressed: () async {
                  Navigator.pop(ctx);
                  final created = await openPurchaseReturnDialog(
                    context,
                    ref,
                    originalPurchaseTx: p.tx,
                  );
                  if (created != null && mounted) {
                    showSnack(
                      context,
                      'تم اعتماد مرتجع المشتريات بنجاح (#$created)',
                    );
                  }
                },
              ),
            ],
          ],
        ),
      ),
    );
  }
}
