import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:printing/printing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

import '../core/accounting.dart';
import '../core/accounting_settings.dart';
import '../core/business_activity.dart';
import '../core/category_tree.dart';
import '../core/desktop.dart';
import '../core/diagnostic_logger.dart';
import '../core/format.dart';
import '../core/item_search.dart';
import '../core/icon_catalog.dart';
import '../core/l10n.dart';
import '../core/currency_math.dart';
import '../core/models.dart';
import '../core/workspace_mode.dart';
import '../core/restaurant_ops.dart';
import '../core/sales_return_math.dart';
import '../core/thermal_invoice_doc.dart';
import '../core/shell_nav.dart';
import '../core/sfx.dart';
import '../core/theme.dart';
import '../data/pos_cart.dart';
import '../data/providers.dart';
import '../data/repository.dart';
import '../data/sync/subscription_guard.dart' show Feature;
import 'barcode_scanner.dart';
import 'pos_gate.dart';
import 'pos_items_grid.dart';
import 'inventory_screen.dart'
    show inventoryShortagesModeProvider, openShortagesListSheet;
import 'transactions_screen.dart' show showTxDetails;
import 'trial_ui.dart' show featureNeedsStamp;
import 'tx_share.dart';
import 'users_screen.dart';
import 'widgets.dart';
import 'widgets/restaurant_shift_close_sheet.dart';
import '../core/data_change.dart';

enum _PosPayment {
  cash('نقداً', 'cash'),
  electronic('الدفع الإلكتروني', 'electronic'),
  credit('آجل', 'credit'),
  partial('جزئي', 'partial');

  final String label;
  final String code;
  const _PosPayment(this.label, this.code);

  static _PosPayment fromCode(String c) => _PosPayment.values
      .firstWhere((p) => p.code == c, orElse: () => _PosPayment.cash);
}

/// شاشة نقطة البيع ونظام المبيعات المتكامل
class PosScreen extends ConsumerStatefulWidget {
  const PosScreen({super.key});

  /// جسر الزر المركزي (Omni): عندما تكون شاشة POS ظاهرة يفتح زر
  /// الإجراء الموحد درج الدفع مباشرة عبر هذا المرجع.
  static void Function()? openCheckoutBridge;

  @override
  ConsumerState<PosScreen> createState() => _PosScreenState();
}

class _PosScreenState extends ConsumerState<PosScreen>
    with SingleTickerProviderStateMixin {
  late final TabController _tabController;
  int? _selectedCategoryId;
  // (2026-09-22) القسم المختار في الشريط اللمسي (null = الكل، -1 = عام).
  int? _selectedSectionId;

  /// وضع عرض الأصناف: الافتراضي للمستخدم هو عدم عرض الأصناف (`false`).
  bool _showItemsMode = false;

  /// هل لوحة الأقسام المنسدلة مفتوحة؟ (مطوية افتراضياً لتوفير مساحة لشبكة الأصناف).
  bool _atSectionsGate = false;

  /// الوضع المدمج التدريجي للترويسة العلوية عند تمرير شبكة الأصناف لأسفل.
  bool _isScrolledCompact = false;

  String _searchQuery = '';

  /// (2026-09-24) ترتيب شبكة الأصناف: 0 الاسم · 1 السعر · 2 الكمية.
  int _posSort = 0;
  final TextEditingController _searchCtrl = TextEditingController();
  bool _saving = false;

  /// «السماح بالبيع عند نفاد الرصيد الدفتري» — إعداد المخزون.
  bool get _allowNegative =>
      (ref.read(settingsProvider).valueOrNull ?? const {})['allowNegativeStock'] ==
      '1';

  /// نشاط «مطعم / كافيه / مأكولات» — يُفعّل القالب المخصص والبيع غير المقيد بالمخزون.
  bool get _isRestaurantActivity {
    final act =
        (ref.read(settingsProvider).valueOrNull ?? const {})['businessActivity'];
    return isRestaurantBusinessActivity(act);
  }

  /// السماح بالبيع بغض النظر عن رصيد المخزون (إعداد عام أو نشاط مطاعم).
  bool get _canSellUnrestricted => _allowNegative || _isRestaurantActivity;

  // السلة الحية تعيش في Riverpod (pos_cart.dart) — التنقل لا يفقدها.
  PosDraft get _draft => ref.read(posDraftProvider);
  PosDraftNotifier get _cartCtl => ref.read(posDraftProvider.notifier);

  // جسور قراءة من المسودة — تبقي بقية الشيفرة كما هي.
  Map<int, CartEntry> get _cart => _draft.cart;
  int? get _selectedCustomerId => _draft.customerId;
  _PosPayment get _payment => _PosPayment.fromCode(_draft.payment);
  double get _subtotal => _draft.subtotal;
  double get _discount => _draft.discountValue;
  double get _effectiveDeliveryFee =>
      _isRestaurantActivity ? _draft.deliveryFeeValue : 0.0;
  double _effectiveNetTotalOf(PosDraft draft) => _isRestaurantActivity
      ? draft.netTotal
      : Fmt.roundMoney(
          (draft.subtotal - draft.discountValue).clamp(0.0, double.infinity),
          draft.currencyDecimals,
        );
  double get _netTotal => _effectiveNetTotalOf(_draft);
  int get _itemCount => _draft.itemCount;
  // حقول نصية تُستعاد من المسودة عند إعادة بناء الشاشة (تُهيأ في
  // initState — التهيئة الكسولة تنفجر لو أول وصول كان في dispose).
  late final TextEditingController _paidCtrl;
  late final TextEditingController _discountCtrl;
  late final TextEditingController _notesCtrl;
  late final TextEditingController _cashCustomerNameCtrl;
  late final TextEditingController _deliveryFeeCtrl;
  late final TextEditingController _deliveryInfoCtrl;

  /// (3.70) صلاحية الخصم المحلية — تُحجب عن الكاشير فوراً (بلا شبكة).
  bool _canDiscount = true;
  /// اعتماد المشرف لتخطي حجب الخصم في الفاتورة الحالية فقط (Supervisor Override)
  bool _supervisorOverride = false;
  List<Warehouse> _warehouses = const [];
  List<Cashbox> _cashboxes = const [];
  int? _selectedWarehouseId;
  bool _canManageWarehouses = false;
  int? _selectedCashboxId;
  Future<void>? _posSelectorsFuture;

  bool get _hasDiscountPermission {
    if (_supervisorOverride) return true;
    final user = ref.read(currentUserProvider).valueOrNull;
    if (user != null) {
      return user.role == UserRole.admin ||
          user.role == UserRole.agent ||
          user.can('can_discount');
    }
    return _canDiscount;
  }

  CurrencyDef _resolveDefaultCurrency(List<CurrencyDef> currencies) {
    if (currencies.isEmpty) return kDefaultCurrencies.first;
    final settings = ref.read(settingsProvider).valueOrNull ?? const {};
    final defCode = (settings['defaultCurrency'] ?? '').trim().toUpperCase();
    if (defCode.isNotEmpty) {
      final hit = currencies
          .where((c) => c.code.trim().toUpperCase() == defCode)
          .firstOrNull;
      if (hit != null) return hit;
    }
    return currencies.first;
  }

  void _syncCurrencyDecimals(CurrencyDef cur) {
    if (_draft.currencyDecimals == cur.decimal) return;
    Future.microtask(() {
      if (mounted) _cartCtl.setCurrencyDecimals(cur.decimal);
    });
  }

  double _availableQtyForItem(Item item) {
    if (_warehouses.length > 1 &&
        _selectedWarehouseId != null &&
        item.id != null) {
      final allWhStocks = ref.read(warehouseStocksProvider(null)).valueOrNull;
      if (allWhStocks != null) {
        final itemRows =
            allWhStocks.where((s) => s.itemId == item.id!).toList();
        if (itemRows.isNotEmpty) {
          final whRow = itemRows
              .where((s) => s.warehouseId == _selectedWarehouseId)
              .firstOrNull;
          return whRow?.quantity ?? 0.0;
        }
        final selWh =
            _warehouses.where((w) => w.id == _selectedWarehouseId).firstOrNull;
        if (selWh != null && !selWh.isDefault) {
          return 0.0;
        }
      }
    }
    return item.quantity;
  }

  Map<int, double>? _buildStockByItemId(
    List<Item> items,
    List<WarehouseStock>? allWhStocks,
  ) {
    if (_warehouses.length <= 1 ||
        _selectedWarehouseId == null ||
        allWhStocks == null) {
      return null;
    }
    final selWh =
        _warehouses.where((w) => w.id == _selectedWarehouseId).firstOrNull;
    final isDefaultWh = selWh?.isDefault ?? true;
    final itemsWithWhRows = <int>{};
    final selectedWhMap = <int, double>{};
    for (final s in allWhStocks) {
      itemsWithWhRows.add(s.itemId);
      if (s.warehouseId == _selectedWarehouseId) {
        selectedWhMap[s.itemId] = s.quantity;
      }
    }
    return {
      for (final it in items)
        if (it.id != null)
          it.id!: itemsWithWhRows.contains(it.id!)
              ? (selectedWhMap[it.id!] ?? 0.0)
              : (isDefaultWh ? it.quantity : 0.0),
    };
  }

  Future<void> _promptSupervisorOverride(StateSetter setSheetState) async {
    final pinCtrl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(ctx.tr('الموافقة على الخصم (مشرف/مدير)')),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(ctx.tr('أدخل رمز PIN للمشرف أو المدير لتخطي حجب الخصم لهذه الفاتورة:')),
            const SizedBox(height: 12),
            TextField(
              controller: pinCtrl,
              obscureText: true,
              keyboardType: TextInputType.number,
              autofocus: true,
              maxLength: 6,
              decoration: InputDecoration(
                labelText: ctx.tr('رمز PIN'),
                counterText: '',
                border: const OutlineInputBorder(),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(ctx.tr('إلغاء')),
          ),
          FilledButton(
            onPressed: () async {
              final repo = ref.read(repoProvider);
              final okPin = await repo.verifyPosMasterPin(pinCtrl.text);
              if (okPin) {
                if (ctx.mounted) Navigator.pop(ctx, true);
              } else {
                final st = await repo.settings();
                final configured = (st['pos.master_pin'] ?? '').trim().isNotEmpty;
                if (ctx.mounted) {
                  showSnack(
                    ctx,
                    configured
                        ? 'رمز PIN غير صحيح'
                        : 'لم يتم تعيين رمز PIN للمشرف في الإعدادات بعد',
                    error: true,
                  );
                }
              }
            },
            child: Text(ctx.tr('تأكيد')),
          ),
        ],
      ),
    );
    if (ok == true && mounted) {
      setState(() {
        _supervisorOverride = true;
      });
      setSheetState(() {});
      showSnack(context, 'تمت الموافقة على الخصم بواسطة المشرف ✅');
    }
  }

  @override
  void initState() {
    super.initState();
    final d = ref.read(posDraftProvider);
    _paidCtrl = TextEditingController(text: d.paidText);
    _discountCtrl = TextEditingController(text: d.discountText);
    _notesCtrl = TextEditingController(text: d.notesText);
    _cashCustomerNameCtrl = TextEditingController(
      text: d.cashCustomerName.trim().isEmpty
          ? 'عميل نقدي'
          : d.cashCustomerName,
    );
    _deliveryFeeCtrl = TextEditingController(text: d.deliveryFeeText);
    _deliveryInfoCtrl = TextEditingController(text: d.deliveryInfoText);
    _tabController = TabController(length: 2, vsync: this);
    _tabController.addListener(() {
      if (mounted) setState(() {});
    });
    // (2026-09-24) بيع من الزر العائم ⇒ حدّث الأرصدة والمسودة فوراً.
    dataChangeTick.addListener(_onExternalDataChange);
    // (3.70 — المرحلة 4) RBAC محلي Offline-Ready: حقل الخصم يظهر فقط
    // لصاحب صلاحية can_discount.
    ref.read(repoProvider).effectivePermissions().then((p) {
      if (mounted && p.canDiscount != _canDiscount) {
        setState(() => _canDiscount = p.canDiscount);
      }
    });
    _posSelectorsFuture = Future.microtask(_loadPosErpSelectors);
    // ربط الزر المركزي الموحد: على شاشة POS يفتح درج الدفع مباشرة.
    PosScreen.openCheckoutBridge = () {
      if (!mounted) return;
      if (_draft.isEmpty) {
        Sfx.reject();
        showSnack(context, 'السلة فارغة — أضف أصنافاً أولاً', error: true);
        return;
      }
      _openCheckoutSheet();
    };
    // مستمع عالمي لأحداث لوحة المفاتيح (سطح المكتب وقارئات الباركود):
    HardwareKeyboard.instance.addHandler(_onGlobalKeyEvent);
    _loadShowItemsMode();
  }

  String _showItemsPrefKey() {
    final userId = ref.read(currentUserProvider).valueOrNull?.id;
    return userId == null
        ? 'pos_show_items_mode_default'
        : 'pos_show_items_mode_$userId';
  }

  Future<void> _loadShowItemsMode() async {
    try {
      final sp = await SharedPreferences.getInstance();
      final key = _showItemsPrefKey();
      bool? stored = sp.containsKey(key) ? sp.getBool(key) : null;
      stored ??= sp.containsKey('pos_show_items_mode')
          ? sp.getBool('pos_show_items_mode')
          : null;
      if (stored == null) {
        final dbVal =
            (ref.read(settingsProvider).valueOrNull ?? const {})['pos.showItemsMode'];
        if (dbVal == '1') stored = true;
        if (dbVal == '0') stored = false;
      }
      if (stored != null && mounted && stored != _showItemsMode) {
        setState(() => _showItemsMode = stored!);
      }
    } catch (_) {}
  }

  Future<void> _toggleShowItemsMode() async {
    final next = !_showItemsMode;
    setState(() {
      _showItemsMode = next;
      if (!next) {
        _atSectionsGate = false;
        _isScrolledCompact = false;
      }
    });
    Sfx.click();
    try {
      final sp = await SharedPreferences.getInstance();
      await sp.setBool(_showItemsPrefKey(), next);
      await sp.setBool('pos_show_items_mode', next);
    } catch (_) {}
    try {
      await ref
          .read(repoProvider)
          .setSetting('pos.showItemsMode', next ? '1' : '0');
    } catch (_) {}
  }

  /// (2026-09-24) كتابة خارجية (الزر العائم): أعد قراءة الأصناف فتظهر
  /// الأرصدة الحديثة، وحدّث المسودة المعروضة.
  void _onExternalDataChange() {
    if (!mounted) return;
    bump(ref);
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_onGlobalKeyEvent);
    dataChangeTick.removeListener(_onExternalDataChange);
    if (PosScreen.openCheckoutBridge != null) {
      PosScreen.openCheckoutBridge = null;
    }
    _tabController.dispose();
    _searchCtrl.dispose();
    _paidCtrl.dispose();
    _discountCtrl.dispose();
    _notesCtrl.dispose();
    _cashCustomerNameCtrl.dispose();
    _deliveryFeeCtrl.dispose();
    _deliveryInfoCtrl.dispose();
    _shortcutFocus.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  /// يضيف الصنف إلى السلة بكمية ووحدة اختيارية (الافتراضي الوحدة الصغرى).
  void _addItem(
    Item item, {
    double quantity = 1,
    String? unitName,
    double unitFactor = 1.0,
    double? overrideUnitPrice,
  }) {
    final allowNeg = _canSellUnrestricted;
    final factor = (unitFactor.isFinite && unitFactor > 0) ? unitFactor : 1.0;
    final availQty = _availableQtyForItem(item);
    if (!allowNeg && availQty <= 0) {
      Sfx.reject();
      showSnack(context, 'الصنف «${item.name}» نفد من المخزن المحدد', error: true);
      return;
    }
    if (overrideUnitPrice == null && item.sellPrice <= 0) {
      showSnack(
        context,
        '⚠️ تنبيه: الصنف «${item.name}» مسجّل بسعر بيع 0 — راجع السعر قبل الحفظ',
        silent: true,
      );
    }
    final ok = _cartCtl.addItem(
      item,
      allowNegative: allowNeg,
      quantity: quantity,
      unitName: unitName,
      unitFactor: factor,
      overrideUnitPrice: overrideUnitPrice,
      availableQuantity: availQty,
    );
    if (!ok) {
      Sfx.reject();
      showSnack(
        context,
        'الكمية المتاحة من «${item.name}»: ${Fmt.qty(availQty)} ${item.unit} فقط',
        error: true,
      );
      return;
    }
    if (!_isRestaurantActivity && item.id != null) {
      if (allowNeg && availQty - _draft.baseQuantityForItem(item.id!) < 0) {
        showSnack(context,
            '⚠️ «${item.name}»: البيع تجاوز الرصيد الدفتري (رصيد سالب)',
            error: true, silent: true);
      } else if (item.isExpired) {
        showSnack(
          context,
          '⚠️ تنبيه: الصنف «${item.name}» منتهي الصلاحية (${item.expiryDate})',
          error: true,
          silent: true,
        );
      } else if (item.isExpiringSoon()) {
        showSnack(
          context,
          '⏳ تنبيه: صلاحية «${item.name}» قريبة الانتهاء (${item.expiryDate})',
          silent: true,
        );
      }
    }
    Sfx.click();
  }

  /// إدخال كمية مباشر: نقرة على رقم الكمية تفتح لوحة إدخال سريعة بدل
  /// تكرار «+» للأعداد الكبيرة.
  Future<void> _editQuantity(int entryIndex, CartEntry entry) async {
    final availQty = _availableQtyForItem(entry.item);
    final qty = await showQuickAmountPad(
      context,
      title: 'كمية «${entry.item.name}» (${entry.resolvedUnitName})',
      initial: entry.quantity,
      hint: _isRestaurantActivity
          ? 'أدخل الكمية المطلوبة'
          : 'المتاح: ${Fmt.qty(availQty)} ${entry.item.unit}',
    );
    if (qty == null) return;
    final ok = _cartCtl.setEntryQuantity(
      entryIndex,
      qty,
      allowNegative: _canSellUnrestricted,
      availableQuantity: availQty,
    );
    if (!ok) {
      Sfx.reject();
      if (mounted) {
        showSnack(
          context,
          'الكمية المتاحة: ${Fmt.qty(availQty)} ${entry.item.unit} فقط',
          error: true,
        );
      }
    }
  }

  /// تعديل سعر بيع الوحدة لصنف داخل الفاتورة الحالية (محمي بصلاحية override_pos_price أو can_discount/مدير).
  Future<void> _editUnitPrice(int entryIndex, CartEntry entry) async {
    final repo = ref.read(repoProvider);
    final allowed = await repo.can('override_pos_price') ||
        await repo.can('can_discount') ||
        await repo.isWorkspaceOwner();
    if (!allowed) {
      Sfx.reject();
      if (mounted) {
        showSnack(
          context,
          'ليس لديك صلاحية تعديل سعر بيع الوحدة في الفاتورة',
          error: true,
        );
      }
      return;
    }
    if (!mounted) return;
    final price = await showQuickAmountPad(
      context,
      title: 'سعر «${entry.item.name}» (${entry.resolvedUnitName})',
      initial: entry.unitPrice,
      hint: 'السعر الأصلي: ${Fmt.money(entry.unitPrice)}',
    );
    if (price == null || price <= 0) return;
    _cartCtl.setEntryUnitPrice(entryIndex, price);
    if (mounted) setState(() {});
  }

  /// محول الوحدات داخل السلة للأنشطة الداعمة للوحدات المتعددة فقط.
  Widget _buildCartEntryUnitSelector(
    int entryIndex,
    CartEntry entry,
    CurrencyDef cur, {
    bool compact = false,
    VoidCallback? onUpdated,
  }) {
    final supportsMultiUnit =
        !_isRestaurantActivity && ref.watch(supportsMultiUnitProvider);
    if (!supportsMultiUnit || entry.item.units.isEmpty) {
      return const SizedBox.shrink();
    }
    final primary = AppColors.primaryOf(context);
    final onPrimary = Theme.of(context).colorScheme.onPrimary;
    final baseUnitName =
        entry.item.unit.trim().isEmpty ? 'حبة' : entry.item.unit.trim();
    final options = <({String name, double factor, double price})>[
      (name: baseUnitName, factor: 1.0, price: entry.item.sellPrice),
      for (final u in entry.item.units)
        (name: u.name, factor: u.normalizedFactor, price: u.sellPrice),
    ];

    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Wrap(
        spacing: 4,
        runSpacing: 4,
        children: [
          for (final opt in options)
            Builder(
              builder: (ctx) {
                final selected =
                    (entry.effectiveUnitFactor - opt.factor).abs() < 1e-6 &&
                        entry.resolvedUnitName == opt.name;
                return InkWell(
                  borderRadius: BorderRadius.circular(7),
                  onTap: selected
                      ? null
                      : () {
                          final availQty = _availableQtyForItem(entry.item);
                          final ok = _cartCtl.setEntryUnit(
                            entryIndex,
                            unitName: opt.name,
                            unitFactor: opt.factor,
                            unitPrice: opt.price,
                            allowNegative: _canSellUnrestricted,
                            availableQuantity: availQty,
                          );
                          if (!ok) {
                            Sfx.reject();
                            showSnack(
                              context,
                              'الكمية المتاحة (${Fmt.qty(availQty)} ${entry.item.unit}) لا تكفي لوحدة «${opt.name}»',
                              error: true,
                            );
                            return;
                          }
                          Sfx.click();
                          setState(() {});
                          onUpdated?.call();
                        },
                  child: Container(
                    padding: EdgeInsets.symmetric(
                      horizontal: compact ? 6 : 8,
                      vertical: compact ? 2 : 3,
                    ),
                    decoration: BoxDecoration(
                      color: selected
                          ? primary
                          : primary.withValues(alpha: 0.08),
                      borderRadius: BorderRadius.circular(7),
                      border: Border.all(
                        color: selected
                            ? primary
                            : primary.withValues(alpha: 0.25),
                      ),
                    ),
                    child: Text(
                      opt.factor > 1.0001
                          ? '${opt.name} (${Fmt.qty(opt.factor)})'
                          : opt.name,
                      style: TextStyle(
                        fontSize: compact ? 10 : 11,
                        fontWeight: FontWeight.w800,
                        color: selected ? onPrimary : primary,
                      ),
                    ),
                  ),
                );
              },
            ),
        ],
      ),
    );
  }

  void _clearCart() {
    _cartCtl.clear();
    _paidCtrl.clear();
    _discountCtrl.clear();
    _notesCtrl.clear();
    _cashCustomerNameCtrl.text = 'عميل نقدي';
    _deliveryFeeCtrl.clear();
    _deliveryInfoCtrl.clear();
    _supervisorOverride = false;
    setState(() {});
  }

  // ---------------- اختصارات لوحة مفاتيح سطح المكتب العالمية ----------------
  // F1 دفع نقدي فوري • F2 آجل • F3 تركيز بحث العميل/الأصناف •
  // F9 تعليق وفاتورة جديدة • F12 تعليق الفاتورة • Esc مسح البحث / إفراغ السلة
  // • الكتابة المباشرة توجّه تلقائياً لحقل البحث والباركود/PLU دون نقر الفأرة
  // • Enter يضيف أول صنف مطابق أو يفتح إتمام البيع السريع.
  final FocusNode _shortcutFocus = FocusNode();
  final FocusNode _searchFocus = FocusNode();

  bool _onGlobalKeyEvent(KeyEvent event) {
    if (!mounted) return false;
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) return false;

    // لا نتدخل إذا كانت هناك نافذة حوارية أو شريحة منبثقة مفتوحة فوق شاشة المبيعات.
    final route = ModalRoute.of(context);
    if (route != null && !route.isCurrent) return false;

    // لا نتدخل إذا كان المستخدم في تبويب سجل المبيعات على الجوال/التابلت.
    if (!isDesktopLayout(context) && _tabController.index != 0) return false;

    // إذا كان التركيز داخل حقل نصي آخر غير حقل البحث (مثل ملاحظات أو خصم)، نتركه يعمل طبيعياً.
    final primaryFocus = FocusManager.instance.primaryFocus;
    final isOtherEditableFocused = primaryFocus != null &&
        primaryFocus != _searchFocus &&
        primaryFocus.context != null &&
        primaryFocus.context!.findAncestorWidgetOfExactType<EditableText>() !=
            null;
    if (isOtherEditableFocused) return false;

    final key = event.logicalKey;

    if (event is KeyDownEvent) {
      if (key == LogicalKeyboardKey.f1) {
        _quickSettle(_PosPayment.cash);
        return true;
      }
      if (key == LogicalKeyboardKey.f2) {
        _quickSettle(_PosPayment.credit);
        return true;
      }
      if (key == LogicalKeyboardKey.f3 || key == LogicalKeyboardKey.f4) {
        _searchFocus.requestFocus();
        _searchCtrl.selection = TextSelection(
          baseOffset: 0,
          extentOffset: _searchCtrl.text.length,
        );
        return true;
      }
      if (key == LogicalKeyboardKey.f9) {
        _quickHoldAndNewBill();
        return true;
      }
      if (key == LogicalKeyboardKey.f12) {
        _holdInvoice();
        return true;
      }
      if (key == LogicalKeyboardKey.escape) {
        if (_searchCtrl.text.isNotEmpty || _searchQuery.isNotEmpty) {
          _searchCtrl.clear();
          setState(() => _searchQuery = '');
          return true;
        }
        if (_atSectionsGate ||
            _selectedCategoryId != null ||
            _selectedSectionId != null) {
          setState(() {
            _atSectionsGate = false;
            _selectedCategoryId = null;
            _selectedSectionId = null;
          });
          return true;
        }
        if (_draft.isNotEmpty) {
          _clearCart();
          return true;
        }
        return false;
      }
      if (key == LogicalKeyboardKey.enter ||
          key == LogicalKeyboardKey.numpadEnter) {
        // إذا كان حقل البحث مركزاً فسيقوم onSubmitted بمعالجة الحدث، وإلا نعالج الإدخال فوراً.
        if (!_searchFocus.hasFocus) {
          _handleSearchOrQuickSubmit(_searchCtrl.text);
          return true;
        }
        return false;
      }
    }

    // إذا كان حقل البحث يمتلك التركيز حالياً، يكتب فيه فلاتر مباشرة دون تكرار.
    if (_searchFocus.hasFocus) return false;

    final hw = HardwareKeyboard.instance;
    if (hw.isControlPressed || hw.isAltPressed || hw.isMetaPressed) {
      return false;
    }

    if (key == LogicalKeyboardKey.backspace) {
      if (_searchCtrl.text.isNotEmpty) {
        final next =
            _searchCtrl.text.substring(0, _searchCtrl.text.length - 1);
        _searchCtrl.value = TextEditingValue(
          text: next,
          selection: TextSelection.collapsed(offset: next.length),
        );
        setState(() => _searchQuery = next.trim());
        _searchFocus.requestFocus();
        return true;
      }
      return false;
    }

    // التقاط الأحرف والأرقام والرموز القابلة للطباعة وتوجيهها تلقائياً لحقل البحث.
    final ch = event.character;
    if (ch != null &&
        ch.isNotEmpty &&
        ch.runes.every((r) => r >= 0x20 && r != 0x7F)) {
      final next = '${_searchCtrl.text}$ch';
      _searchCtrl.value = TextEditingValue(
        text: next,
        selection: TextSelection.collapsed(offset: next.length),
      );
      setState(() => _searchQuery = next.trim());
      _searchFocus.requestFocus();
      return true;
    }

    return false;
  }

  KeyEventResult _handleDesktopKey(FocusNode node, KeyEvent event) {
    // المعالجة تتم عبر المستمع العالمي _onGlobalKeyEvent لضمان العمل مع أو بدون تركيز مسبق.
    return KeyEventResult.ignored;
  }

  /// معالجة الضغط على Enter في البحث أو الشاشة:
  /// 1) إن وُجد نص بحث: يطابق الباركود أو PLU أولاً، وإلا يضيف أول صنف مطابق في الشبكة.
  /// 2) إن كان البحث فارغاً والسلة تحتوي أصنافاً: يفتح نافذة إتمام البيع السريع.
  void _handleSearchOrQuickSubmit(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isNotEmpty) {
      if (_handleQuickIndex(trimmed)) return;
      final allItems = ref.read(itemsProvider).valueOrNull ?? const <Item>[];
      final categories =
          ref.read(itemCategoriesProvider).valueOrNull ?? const <ItemCategory>[];
      final filtered = _computeFilteredItems(allItems, categories);
      if (filtered.isNotEmpty) {
        final first = filtered.first;
        _addItem(first);
        _searchCtrl.clear();
        setState(() => _searchQuery = '');
        _searchFocus.requestFocus();
        return;
      }
      setState(() => _searchQuery = trimmed);
      return;
    }
    if (_draft.isNotEmpty && !_saving) {
      _openCheckoutSheet();
    }
  }

  /// تسوية سريعة من الاختصار: نقدي ينفّذ فوراً؛ آجل يتطلب عميلاً —
  /// إن لم يُحدد نفتح درج الدفع على وضع الآجل ليختار.
  void _quickSettle(_PosPayment mode) {
    if (_draft.isEmpty) {
      Sfx.reject();
      showSnack(context, 'السلة فارغة — أضف أصنافاً أولاً', error: true);
      return;
    }
    _cartCtl.setPayment(mode.code);
    if (mode == _PosPayment.cash || mode == _PosPayment.electronic) {
      _executeSale(null);
    } else if (_selectedCustomerId != null) {
      _executeSale(null);
    } else {
      _openCheckoutSheet();
    }
  }

  /// تعليق الفاتورة الحالية (F12) — تُحفظ في قائمة المعلّقات وتُفرغ السلة.
  /// تعليق الفاتورة الحالية برمجياً (أو عبر F12).
  void _holdInvoice() {
    _promptHoldInvoice();
  }

  /// زر «تعليق / فاتورة جديدة» بضغطة واحدة بجانب زر الفواتير المعلقة.
  void _quickHoldAndNewBill() {
    if (_draft.isEmpty) {
      if (_selectedCustomerId != null ||
          _discountCtrl.text.isNotEmpty ||
          _notesCtrl.text.isNotEmpty ||
          _paidCtrl.text.isNotEmpty) {
        _clearCart();
        Sfx.pop();
        showSnack(context, 'فاتورة جديدة جاهزة ✨');
      } else {
        Sfx.tap();
        showSnack(context, 'الفاتورة جاهزة ✨');
      }
      return;
    }
    final heldList = ref.read(heldInvoicesProvider);
    final customers =
        ref.read(allAccountsProvider).valueOrNull ?? const <Account>[];
    String? custName;
    if (_selectedCustomerId != null) {
      for (final c in customers) {
        if (c.id == _selectedCustomerId) {
          custName = c.name;
          break;
        }
      }
    }
    final autoLabel = (custName != null && custName.trim().isNotEmpty)
        ? '$custName (#${heldList.length + 1})'
        : 'فاتورة #${heldList.length + 1}';
    _cartCtl.holdCurrentDraft(label: autoLabel);
    _paidCtrl.clear();
    _discountCtrl.clear();
    _notesCtrl.clear();
    _cashCustomerNameCtrl.text = 'عميل نقدي';
    _deliveryFeeCtrl.clear();
    _deliveryInfoCtrl.clear();
    _supervisorOverride = false;
    setState(() {});
    Sfx.pop();
    showSnack(context, 'عُلّقت «$autoLabel» ⏸️');
  }

  /// تعليق الفاتورة مع طلب تسمية اختيارية (مثل: زبون رقم 1 أو طاولة 4).
  Future<void> _promptHoldInvoice() async {
    if (_draft.isEmpty) {
      Sfx.reject();
      showSnack(context, 'لا توجد فاتورة لتعليقها', error: true);
      return;
    }
    final heldList = ref.read(heldInvoicesProvider);
    final defaultLabel = 'فاتورة #${heldList.length + 1}';
    final ctrl = TextEditingController(text: defaultLabel);

    final ok = await showDialog<bool>(
      context: context,
      builder: (dlgCtx) => AlertDialog(
        title: Row(
          children: [
            const Icon(Icons.pause_circle_outline_rounded, color: AppColors.primary),
            const SizedBox(width: 8),
            Text(dlgCtx.tr('تعليق الفاتورة الحالية')),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'أدخل اسماً أو وصفاً اختيارياً للفاتورة المعلقة (مثل: اسم الزبون أو رقم الطلب):',
              style: TextStyle(fontSize: 13.5),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: ctrl,
              autofocus: true,
              decoration: InputDecoration(
                labelText: dlgCtx.tr('تسمية الفاتورة المعلقة'),
                prefixIcon: const Icon(Icons.label_outline_rounded),
              ),
              onSubmitted: (_) => Navigator.of(dlgCtx).pop(true),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dlgCtx).pop(false),
            child: Text(dlgCtx.tr('إلغاء')),
          ),
          FilledButton.icon(
            onPressed: () => Navigator.of(dlgCtx).pop(true),
            icon: const Icon(Icons.pause_rounded),
            label: Text(dlgCtx.tr('تعليق الفاتورة')),
          ),
        ],
      ),
    );

    if (ok != true || !mounted) return;
    final label = ctrl.text.trim();
    _cartCtl.holdCurrentDraft(label: label.isEmpty ? defaultLabel : label);
    _paidCtrl.clear();
    _discountCtrl.clear();
    _notesCtrl.clear();
    _cashCustomerNameCtrl.text = 'عميل نقدي';
    _deliveryFeeCtrl.clear();
    _deliveryInfoCtrl.clear();
    _supervisorOverride = false;
    setState(() {});
    Sfx.pop();
    showSnack(context, 'تم تعليق الفاتورة ⏸️');
  }

  /// استئناف فاتورة معلّقة (تحل محل السلة الحالية إن كانت فارغة).
  void _resumeHeld(int index) {
    final held = ref.read(heldInvoicesProvider);
    if (index < 0 || index >= held.length) return;
    if (_draft.isNotEmpty) {
      Sfx.reject();
      showSnack(context, 'أفرغ السلة الحالية أو علّقها أولاً لاستئناف هذه الفاتورة', error: true);
      return;
    }
    final d = _cartCtl.resumeDraft(index);
    if (d != null) {
      _supervisorOverride = false;
      final liveItems = ref.read(itemsProvider).valueOrNull;
      final syncRes = (liveItems != null && liveItems.isNotEmpty)
          ? _cartCtl.syncItemsMetadata(liveItems)
          : (removedNames: const <String>[], priceChangedNames: const <String>[]);
      _paidCtrl.text = d.paidText;
      _discountCtrl.text = d.discountText;
      _notesCtrl.text = d.notesText;
      _cashCustomerNameCtrl.text = d.cashCustomerName.trim().isEmpty
          ? 'عميل نقدي'
          : d.cashCustomerName;
      _deliveryFeeCtrl.text = d.deliveryFeeText;
      _deliveryInfoCtrl.text = d.deliveryInfoText;
      setState(() {});
      Sfx.pop();
      if (syncRes.removedNames.isNotEmpty) {
        showSnack(
          context,
          '⚠️ استُعيدت الفاتورة مع حذف أصناف مؤرشفة/محذوفة: ${syncRes.removedNames.join('، ')}',
          error: true,
        );
      } else if (syncRes.priceChangedNames.isNotEmpty) {
        showSnack(
          context,
          'تم استئناف الفاتورة وتحديث أسعار: ${syncRes.priceChangedNames.join('، ')}',
        );
      } else {
        showSnack(context, 'تم استئناف الفاتورة ▶️');
      }
    }
  }

  /// حذف فاتورة معلّقة نهائياً من القائمة والتخزين.
  void _discardHeld(int index) {
    final held = ref.read(heldInvoicesProvider);
    if (index < 0 || index >= held.length) return;
    final d = _cartCtl.discardDraft(index);
    if (d != null) {
      setState(() {});
      Sfx.pop();
      showSnack(context, 'تم حذف المعلّقة 🗑️');
    }
  }

  @override
  Widget build(BuildContext context) {
    // مراقبة المسودة: أي تغيير في السلة (حتى من جلسة سابقة قبل تنقل
    // عرضي بين التبويبات) يعيد بناء الشريط السفلي فوراً.
    ref.watch(posDraftProvider);
    // سطح المكتب (>900dp): مركز قيادة ثنائي اللوحين مع اختصارات لوحة
    // المفاتيح؛ الهاتف يعرض واجهة المبيعات المرجعية مباشرة.
    if (isDesktopLayout(context)) {
      return Focus(
        focusNode: _shortcutFocus,
        onKeyEvent: _handleDesktopKey,
        autofocus: true,
        child: _buildDesktopPos(),
      );
    }
    if (_tabController.index == 1) {
      final onPrimary = Theme.of(context).colorScheme.onPrimary;
      return Scaffold(
        appBar: AppBar(
          backgroundColor: AppColors.primaryOf(context),
          foregroundColor: onPrimary,
          leading: IconButton(
            icon: Icon(Icons.arrow_back_rounded, color: onPrimary),
            onPressed: () => setState(() => _tabController.animateTo(0)),
          ),
          title: Text(
            context.tr('المرتجعات وسجل فواتير المبيعات'),
            style: TextStyle(
              color: onPrimary,
              fontSize: 16.5,
              fontWeight: FontWeight.w800,
            ),
          ),
        ),
        body: const _PosHistoryTab(),
      );
    }
    final dark = Theme.of(context).brightness == Brightness.dark;
    return Scaffold(
      backgroundColor: dark ? null : Colors.white,
      body: _buildPosSaleTab(),
      bottomNavigationBar: _buildCartBottomBar(),
    );
  }

  /// تخطيط سطح المكتب للكمبيوتر والويندوز:
  /// - شريط أقسام بارز ومميّز لونياً أعلى الشاشة.
  /// - عمود أدوات رأسي بمستطيلات طولية ملونة بين قائمة الأصناف ولوح الفاتورة.
  /// - لوح فاتورة حي مدمج يساراً بدون تكرار زر القائمة الجانبية.
  Widget _buildDesktopPos() {
    final currencies =
        ref.watch(currenciesProvider).valueOrNull ?? kDefaultCurrencies;
    final cur = _resolveDefaultCurrency(currencies);
    _syncCurrencyDecimals(cur);
    final held = ref.watch(heldInvoicesProvider);
    final isRestaurant = ref.watch(isRestaurantActivityProvider);
    final sections =
        ref.watch(sectionsProvider).valueOrNull ?? const <Section>[];
    final allItems = ref.watch(itemsProvider).valueOrNull ?? const <Item>[];
    final categories =
        ref.watch(itemCategoriesProvider).valueOrNull ?? const <ItemCategory>[];
    final dark = Theme.of(context).brightness == Brightness.dark;
    final screenWidth = MediaQuery.sizeOf(context).width;
    final cartPaneWidth = (screenWidth * 0.25).clamp(285.0, 340.0);

    final activeSecIds = sections.map((s) => s.id).toSet();
    final hasGeneralItems = allItems.any((it) {
      final sid = it.sectionId ?? _sectionOfCat(categories, it.categoryId);
      return sid == null ||
          sid == kGeneralSectionId ||
          !activeSecIds.contains(sid);
    });

    return Scaffold(
      backgroundColor: Colors.transparent,
      body: Padding(
        padding: const EdgeInsets.fromLTRB(4, 2, 4, 4),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // ---- شريط الأقسام العلوي البارز والمميّز لونياً ----
            _buildDesktopTopSectionsBar(
              sections: sections,
              hasGeneralItems: hasGeneralItems,
              isRestaurant: isRestaurant,
              dark: dark,
            ),
            const SizedBox(height: 8),
            // ---- تقسيم أفقي: الأصناف | عمود الأدوات الرأسي | لوح الفاتورة ----
            Expanded(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(
                    child: Container(
                      decoration: desktopPanelDecoration(context, radius: 14),
                      clipBehavior: Clip.antiAlias,
                      child: _buildPosSaleTab(hideTopSectionsStrip: true),
                    ),
                  ),
                  const SizedBox(width: 8),
                  _buildDesktopVerticalToolsColumn(
                    heldCount: held.length,
                    isRestaurant: isRestaurant,
                    dark: dark,
                  ),
                  const SizedBox(width: 8),
                  SizedBox(
                    width: cartPaneWidth,
                    child: Container(
                      decoration: desktopPanelDecoration(context, radius: 14),
                      clipBehavior: Clip.antiAlias,
                      child: _buildDesktopInvoicePane(
                        cur,
                        isRestaurant: isRestaurant,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildDesktopTopSectionsBar({
    required List<Section> sections,
    required bool hasGeneralItems,
    required bool isRestaurant,
    required bool dark,
  }) {
    final primary = AppColors.primaryOf(context);
    final onPrimary = Theme.of(context).colorScheme.onPrimary;
    const secColors = <Color>[
      Color(0xFF0284C7),
      Color(0xFF059669),
      Color(0xFFD97706),
      Color(0xFF7C3AED),
      Color(0xFFE11D48),
      Color(0xFF0F766E),
      Color(0xFF4F46E5),
    ];

    Widget buildChip({
      required String label,
      required IconData icon,
      required bool selected,
      required Color toneColor,
      required VoidCallback onTap,
      Key? chipKey,
    }) {
      final bg = selected
          ? toneColor
          : (dark
              ? toneColor.withValues(alpha: 0.18)
              : toneColor.withValues(alpha: 0.10));
      final fg = selected
          ? (toneColor == primary
              ? onPrimary
              : (ThemeData.estimateBrightnessForColor(toneColor) ==
                      Brightness.dark
                  ? Colors.white
                  : const Color(0xFF18181B)))
          : (dark ? Colors.white : toneColor);
      return Material(
        key: chipKey,
        color: bg,
        borderRadius: BorderRadius.circular(10),
        elevation: selected ? 2 : 0,
        child: InkWell(
          borderRadius: BorderRadius.circular(10),
          onTap: onTap,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color: selected
                    ? toneColor
                    : toneColor.withValues(alpha: dark ? 0.45 : 0.32),
                width: selected ? 1.8 : 1.1,
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(icon, size: 17, color: fg),
                const SizedBox(width: 7),
                Text(
                  label,
                  style: TextStyle(
                    fontSize: 13,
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

    return Container(
      key: const ValueKey('desktop_pos_sections_bar'),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: dark
            ? AppColors.surfaceOf(context)
            : (isRestaurant ? const Color(0xFFFFF7ED) : const Color(0xFFF8FAFC)),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: dark
              ? AppColors.borderOf(context)
              : primary.withValues(alpha: 0.25),
        ),
      ),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: [
            buildChip(
              chipKey: const ValueKey('desktop_sec_all'),
              label: 'كل الأقسام',
              icon: Icons.apps_rounded,
              selected: _selectedSectionId == null,
              toneColor: primary,
              onTap: () => setState(() {
                _selectedSectionId = null;
                _selectedCategoryId = null;
                _atSectionsGate = false;
                if (!isRestaurant && !_showItemsMode) {
                  _showItemsMode = true;
                }
              }),
            ),
            for (int i = 0; i < sections.length; i++) ...[
              const SizedBox(width: 8),
              Builder(builder: (_) {
                final sec = sections[i];
                final tone = sec.colorHex.trim().isNotEmpty
                    ? IconCatalog.resolveTone(
                        colorHex: sec.colorHex,
                        iconKey: sec.iconKey,
                        fallbackSeed: sec.id ?? i,
                      ).foreground
                    : secColors[i % secColors.length];
                return buildChip(
                  chipKey: ValueKey('desktop_sec_${sec.id}'),
                  label: sec.name,
                  icon: IconCatalog.of(sec.iconKey),
                  selected: _selectedSectionId == sec.id,
                  toneColor: tone,
                  onTap: () => setState(() {
                    _selectedSectionId = sec.id;
                    _selectedCategoryId = null;
                    _atSectionsGate = false;
                    if (!isRestaurant) _showItemsMode = true;
                  }),
                );
              }),
            ],
            if (hasGeneralItems && sections.isNotEmpty) ...[
              const SizedBox(width: 8),
              buildChip(
                chipKey: const ValueKey('desktop_sec_general'),
                label: 'أصناف عامة',
                icon: Icons.category_outlined,
                selected: _selectedSectionId == kGeneralSectionId,
                toneColor: const Color(0xFF475569),
                onTap: () => setState(() {
                  _selectedSectionId = kGeneralSectionId;
                  _selectedCategoryId = null;
                  _atSectionsGate = false;
                  if (!isRestaurant) _showItemsMode = true;
                }),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildDesktopVerticalToolsColumn({
    required int heldCount,
    required bool isRestaurant,
    required bool dark,
  }) {
    Widget toolRect({
      Key? btnKey,
      required IconData icon,
      required String label,
      required Color color,
      required VoidCallback onTap,
      VoidCallback? onLongPress,
      String? badge,
    }) {
      return SizedBox(
        width: 84,
        height: 92,
        child: Material(
          key: btnKey,
          color: color,
          borderRadius: BorderRadius.circular(11),
          elevation: 1,
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onTap,
            onLongPress: onLongPress,
            child: Stack(
              children: [
                Center(
                  child: Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(icon, color: Colors.white, size: 22),
                        const SizedBox(height: 6),
                        Text(
                          label,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 11,
                            fontWeight: FontWeight.w800,
                            height: 1.15,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                if (badge != null)
                  PositionedDirectional(
                    top: 5,
                    end: 5,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 5, vertical: 1),
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.35),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Text(
                        badge,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 10,
                          fontWeight: FontWeight.w900,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      );
    }

    return SizedBox(
      key: const ValueKey('desktop_pos_tools_column'),
      width: 90,
      child: SingleChildScrollView(
        child: Column(
          children: [
            if (!isRestaurant) ...[
              toolRect(
                btnKey: const ValueKey('pos_toggle_show_items_btn'),
                icon: _showItemsMode
                    ? Icons.visibility_off_outlined
                    : Icons.grid_view_rounded,
                label: _showItemsMode ? 'إخفاء\nالأصناف' : 'عرض\nالأصناف',
                color: _showItemsMode
                    ? const Color(0xFF475569)
                    : const Color(0xFF4F46E5),
                onTap: _toggleShowItemsMode,
              ),
              const SizedBox(height: 8),
            ],
            toolRect(
              btnKey: const ValueKey('desktop_pos_hold_new_btn'),
              icon: Icons.post_add_rounded,
              label: _draft.isNotEmpty ? 'تعليق\nوجديد' : 'فاتورة\nجديدة',
              color: const Color(0xFF0D9488),
              onTap: _quickHoldAndNewBill,
              onLongPress: _promptHoldInvoice,
            ),
            const SizedBox(height: 8),
            toolRect(
              btnKey: const ValueKey('desktop_pos_held_btn'),
              icon: Icons.pause_circle_filled_rounded,
              label: 'المعلّقة',
              badge: heldCount > 0 ? '$heldCount' : null,
              color: const Color(0xFFD97706),
              onTap: _showHeldSheet,
            ),
            const SizedBox(height: 8),
            toolRect(
              btnKey: const ValueKey('pos_returns_history_btn'),
              icon: Icons.assignment_return_outlined,
              label: 'سجل\nومرتجعات',
              color: const Color(0xFFE11D48),
              onTap: () => showModalBottomSheet(
                context: context,
                isScrollControlled: true,
                useSafeArea: true,
                builder: (_) => const FractionallySizedBox(
                  heightFactor: 0.85,
                  child: _PosHistoryTab(),
                ),
              ),
            ),
            const SizedBox(height: 8),
            Consumer(
              builder: (ctx, rref, _) {
                final perms =
                    rref.watch(effectivePermissionsProvider).valueOrNull;
                final user = rref.watch(currentUserProvider).valueOrNull;
                final canViewSales = perms?.canViewSalesSummary ??
                    (user?.can('can_view_sales_summary') ?? false);
                if (!canViewSales) return const SizedBox.shrink();
                return Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: toolRect(
                    btnKey: const ValueKey('pos_sales_summary_btn'),
                    icon: Icons.bar_chart_rounded,
                    label: 'ملخص\nالمبيعات',
                    color: const Color(0xFF0284C7),
                    onTap: _openPosSalesSummarySheet,
                  ),
                );
              },
            ),
            toolRect(
              btnKey: const ValueKey('desktop_pos_sort_btn'),
              icon: Icons.tune_rounded,
              label: 'ترتيب\nوتصفية',
              color: const Color(0xFF7C3AED),
              onTap: _openPosSortSheet,
            ),
            if (isRestaurant) ...[
              const SizedBox(height: 8),
              toolRect(
                btnKey: const ValueKey('pos_shift_close_btn'),
                icon: Icons.event_available_rounded,
                label: 'إقفال\nاليومية',
                color: const Color(0xFF0F766E),
                onTap: () {
                  Sfx.tap();
                  showRestaurantShiftCloseSheet(context);
                },
              ),
            ],
          ],
        ),
      ),
    );
  }

  /// قائمة الفواتير المعلّقة مع الإجماليات والتوقيت وخياري [استئناف] و [حذف].
  void _showHeldSheet() {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) {
        return Consumer(
          builder: (context, ref, _) {
            final held = ref.watch(heldInvoicesProvider);
            final currencies =
                ref.watch(currenciesProvider).valueOrNull ?? kDefaultCurrencies;
            final cur = _resolveDefaultCurrency(currencies);

            final allAccounts =
                ref.watch(allAccountsProvider).valueOrNull ?? const <Account>[];

            return SafeArea(
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: MediaQuery.sizeOf(context).height * 0.78,
                ),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          const Icon(Icons.pause_circle_filled_rounded,
                              color: AppColors.primary, size: 24),
                          const SizedBox(width: 8),
                          Text(
                            'الفواتير المعلقة (${held.length})',
                            style: const TextStyle(
                              fontSize: 17,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                          const Spacer(),
                          IconButton(
                            icon: const Icon(Icons.close_rounded),
                            onPressed: () => Navigator.pop(ctx),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      if (held.isEmpty)
                        const Padding(
                          padding: EdgeInsets.symmetric(vertical: 36),
                          child: EmptyState(
                            icon: Icons.pause_circle_outline_rounded,
                            title: 'لا توجد فواتير معلقة',
                            message:
                                'يمكنك تعليق أي فاتورة مفتوحة للعودة إليها واستئنافها لاحقاً.',
                          ),
                        )
                      else
                        Flexible(
                          child: ListView.separated(
                            shrinkWrap: true,
                            itemCount: held.length,
                            separatorBuilder: (_, __) => const SizedBox(height: 8),
                            itemBuilder: (c, i) {
                              final d = held[i];
                              final custName = d.customerId == null
                                  ? null
                                  : allAccounts
                                      .where((a) => a.id == d.customerId)
                                      .firstOrNull
                                      ?.name;
                              final label = (d.holdLabel != null && d.holdLabel!.trim().isNotEmpty)
                                  ? d.holdLabel!
                                  : 'فاتورة معلقة #${i + 1}';
                              final timeStr = d.heldAt != null ? Fmt.dateTime(d.heldAt!) : '';

                              return InkWell(
                                borderRadius: BorderRadius.circular(AppRadius.card),
                                onTap: () async {
                                  if (_draft.isNotEmpty) {
                                    final switchOk = await showDialog<bool>(
                                      context: context,
                                      builder: (dCtx) => AlertDialog(
                                        title: Text(c.tr('السلة الحالية غير فارغة')),
                                        content: const Text(
                                            'هل تريد تعليق الفاتورة الحالية واستئناف هذه الفاتورة المعلقة؟'),
                                        actions: [
                                          TextButton(
                                            onPressed: () =>
                                                Navigator.of(dCtx).pop(false),
                                            child: Text(c.tr('إلغاء')),
                                          ),
                                          FilledButton(
                                            onPressed: () =>
                                                Navigator.of(dCtx).pop(true),
                                            child: Text(c.tr('تعليق الحالية واستئناف')),
                                          ),
                                        ],
                                      ),
                                    );
                                    if (switchOk == true) {
                                      _cartCtl.holdCurrentDraft();
                                      if (ctx.mounted) Navigator.pop(ctx);
                                      _resumeHeld(i);
                                    }
                                  } else {
                                    Navigator.pop(ctx);
                                    _resumeHeld(i);
                                  }
                                },
                                child: Container(
                                padding: const EdgeInsets.all(12),
                                decoration: BoxDecoration(
                                  color: AppColors.surfaceOf(context),
                                  borderRadius: BorderRadius.circular(AppRadius.card),
                                  border: Border.all(
                                    color: AppColors.borderOf(context),
                                    width: 1,
                                  ),
                                ),
                                child: Row(
                                  children: [
                                    Container(
                                      width: 40,
                                      height: 40,
                                      decoration: BoxDecoration(
                                        color: AppTone.blue.foreground.withValues(alpha: 0.14),
                                        borderRadius: BorderRadius.circular(10),
                                      ),
                                      child: const Icon(
                                        Icons.receipt_long_rounded,
                                        color: AppColors.primary,
                                        size: 20,
                                      ),
                                    ),
                                    const SizedBox(width: 12),
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment: CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            label,
                                            style: const TextStyle(
                                              fontWeight: FontWeight.w800,
                                              fontSize: 14.5,
                                            ),
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                          ),
                                          if (custName != null && custName.trim().isNotEmpty) ...[
                                            const SizedBox(height: 2),
                                            Text(
                                              '👤 العميل: $custName',
                                              style: TextStyle(
                                                fontSize: 12,
                                                fontWeight: FontWeight.w700,
                                                color: AppColors.text2Of(context),
                                              ),
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                            ),
                                          ],
                                          const SizedBox(height: 3),
                                          Wrap(
                                            spacing: 8,
                                            crossAxisAlignment: WrapCrossAlignment.center,
                                            children: [
                                              Text(
                                                '${d.itemCount} أصناف • ${Fmt.money(_effectiveNetTotalOf(d))} ${cur.symbol}',
                                                style: TextStyle(
                                                  fontSize: 12.5,
                                                  fontWeight: FontWeight.w700,
                                                  color: AppColors.greenOf(context),
                                                ),
                                              ),
                                              if (timeStr.isNotEmpty)
                                                Text(
                                                  '• $timeStr',
                                                  style: TextStyle(
                                                    fontSize: 11,
                                                    color: AppColors.text3Of(context),
                                                  ),
                                                ),
                                            ],
                                          ),
                                        ],
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    // زر استئناف
                                    FilledButton.tonalIcon(
                                      style: FilledButton.styleFrom(
                                        padding: const EdgeInsets.symmetric(
                                            horizontal: 10, vertical: 8),
                                        visualDensity: VisualDensity.compact,
                                      ),
                                      onPressed: () async {
                                        if (_draft.isNotEmpty) {
                                          final switchOk = await showDialog<bool>(
                                            context: context,
                                            builder: (dCtx) => AlertDialog(
                                              title: Text(c.tr('السلة الحالية غير فارغة')),
                                              content: const Text(
                                                  'هل تريد تعليق الفاتورة الحالية واستئناف هذه الفاتورة المعلقة؟'),
                                              actions: [
                                                TextButton(
                                                  onPressed: () =>
                                                      Navigator.of(dCtx).pop(false),
                                                  child: Text(c.tr('إلغاء')),
                                                ),
                                                FilledButton(
                                                  onPressed: () =>
                                                      Navigator.of(dCtx).pop(true),
                                                  child: Text(c.tr('تعليق الحالية واستئناف')),
                                                ),
                                              ],
                                            ),
                                          );
                                          if (switchOk == true) {
                                            _cartCtl.holdCurrentDraft();
                                            if (ctx.mounted) Navigator.pop(ctx);
                                            _resumeHeld(i);
                                          }
                                        } else {
                                          Navigator.pop(ctx);
                                          _resumeHeld(i);
                                        }
                                      },
                                      icon: const Icon(Icons.play_arrow_rounded, size: 17),
                                      label: Text(c.tr('استئناف')),
                                    ),
                                    const SizedBox(width: 4),
                                    // زر حذف
                                    IconButton(
                                      tooltip: c.tr('حذف الفاتورة المعلقة'),
                                      icon: const Icon(
                                        Icons.delete_outline_rounded,
                                        color: AppColors.red,
                                        size: 20,
                                      ),
                                      onPressed: () async {
                                        final delOk = await showDialog<bool>(
                                          context: context,
                                          builder: (dCtx) => AlertDialog(
                                            title: Text(c.tr('حذف الفاتورة المعلقة؟')),
                                            content: Text('هل أنت متأكد من حذف "$label" نهائياً؟'),
                                            actions: [
                                              TextButton(
                                                onPressed: () =>
                                                    Navigator.of(dCtx).pop(false),
                                                child: Text(c.tr('إلغاء')),
                                              ),
                                              FilledButton(
                                                style: FilledButton.styleFrom(
                                                  backgroundColor: AppColors.dangerOf(context),
                                                ),
                                                onPressed: () =>
                                                    Navigator.of(dCtx).pop(true),
                                                child: Text(c.tr('حذف')),
                                              ),
                                            ],
                                          ),
                                        );
                                        if (delOk == true) {
                                          _discardHeld(i);
                                        }
                                      },
                                    ),
                                  ],
                                ),
                              ),
                              );
                            },
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  /// لوح الفاتورة المكتبي المدمج: بنود السلة + محددات كمية مباشرة + ملخص مالي
  /// حي وأزرار تسوية متوازنة الحجم للويندوز.
  Widget _buildDesktopInvoicePane(
    CurrencyDef cur, {
    bool isRestaurant = false,
  }) {
    final entries = _draft.allEntries;
    final held = ref.watch(heldInvoicesProvider);
    final dark = Theme.of(context).brightness == Brightness.dark;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          decoration: BoxDecoration(
            color: dark
                ? AppColors.surface2Of(context)
                : AppColors.primaryOf(context).withValues(alpha: 0.05),
            border: Border(
              bottom: BorderSide(
                color: dark
                    ? AppColors.borderOf(context)
                    : const Color(0xFFE2E8F0),
              ),
            ),
          ),
          child: Row(
            children: [
              const Icon(Icons.receipt_long_outlined, size: 17),
              const SizedBox(width: 6),
              Text(
                'الفاتورة',
                style: Theme.of(context)
                    .textTheme
                    .titleSmall
                    ?.copyWith(fontWeight: FontWeight.w800),
              ),
              const SizedBox(width: 6),
              Text(
                '($_itemCount)',
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w700,
                  color: AppColors.text2Of(context),
                ),
              ),
              const Spacer(),
              if (isRestaurant) ...[
                IconButton(
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  constraints:
                      const BoxConstraints(minWidth: 28, minHeight: 28),
                  tooltip: context.tr('المرتجعات وسجل المبيعات'),
                  icon: const Icon(Icons.history_edu_outlined, size: 17),
                  onPressed: () => showModalBottomSheet(
                    context: context,
                    isScrollControlled: true,
                    useSafeArea: true,
                    builder: (_) => const FractionallySizedBox(
                      heightFactor: 0.85,
                      child: _PosHistoryTab(),
                    ),
                  ),
                ),
                if (held.isNotEmpty)
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints:
                        const BoxConstraints(minWidth: 28, minHeight: 28),
                    tooltip: context.tr('الفواتير المعلقة (${held.length})', 'Held Invoices (${held.length})'),
                    icon: const Icon(Icons.pause_circle_outline, size: 17),
                    onPressed: _showHeldSheet,
                  ),
              ],
              if (_draft.isNotEmpty)
                IconButton(
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  constraints:
                      const BoxConstraints(minWidth: 28, minHeight: 28),
                  tooltip: context.tr('إفراغ السلة (Esc)'),
                  icon: const Icon(Icons.delete_sweep_outlined,
                      color: AppColors.red, size: 18),
                  onPressed: _clearCart,
                ),
            ],
          ),
        ),
        Expanded(
          child: entries.isEmpty
              ? const EmptyState(
                  icon: Icons.shopping_cart_outlined,
                  title: 'السلة فارغة',
                  message: 'اختر صنفاً لإضافته إلى الفاتورة.',
                )
              : ListView.separated(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                  itemCount: entries.length,
                  separatorBuilder: (_, __) => const Divider(height: 1),
                  itemBuilder: (c, i) {
                    final e = entries[i];
                    return Padding(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 2, vertical: 5),
                      child: Row(
                        children: [
                          Expanded(
                            child: GestureDetector(
                              behavior: HitTestBehavior.opaque,
                              onLongPress: !isRestaurant &&
                                      PosItemTile.hasDisplayableImage(e.item)
                                  ? () {
                                      HapticFeedback.mediumImpact();
                                      showPosItemImagePreviewDialog(
                                        context,
                                        item: e.item,
                                      );
                                    }
                                  : null,
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    e.item.name,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      fontWeight: FontWeight.w700,
                                      fontSize: 12.5,
                                    ),
                                  ),
                                  if (isRestaurant && e.note.trim().isNotEmpty)
                                    Padding(
                                      padding: const EdgeInsets.only(top: 1),
                                      child: Text(
                                        'ملاحظة: ${e.note.trim()}',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 10.5,
                                          fontWeight: FontWeight.w700,
                                          color: AppColors.primaryOf(context),
                                        ),
                                      ),
                                    ),
                                  const SizedBox(height: 1),
                                  InkWell(
                                    onTap: () async {
                                      await _editUnitPrice(i, e);
                                      setState(() {});
                                    },
                                    borderRadius: BorderRadius.circular(4),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Flexible(
                                          child: Text(
                                            '${Fmt.money(e.unitPrice)} × ${Fmt.money(e.quantity)} ${e.resolvedUnitName} = ${Fmt.money(e.total)} ${cur.symbol}',
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontSize: 11,
                                              color:
                                                  AppColors.text2Of(context),
                                            ),
                                          ),
                                        ),
                                        const SizedBox(width: 3),
                                        Icon(
                                          Icons.edit_outlined,
                                          size: 11.5,
                                          color: AppColors.text2Of(context)
                                              .withValues(alpha: 0.7),
                                        ),
                                      ],
                                    ),
                                  ),
                                  _buildCartEntryUnitSelector(
                                    i,
                                    e,
                                    cur,
                                    compact: true,
                                  ),
                                ],
                              ),
                            ),
                          ),
                          if (isRestaurant)
                            IconButton(
                              key: ValueKey('pos_line_note_btn_$i'),
                              tooltip: c.tr('ملاحظة المطبخ'),
                              visualDensity: VisualDensity.compact,
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints(
                                  minWidth: 26, minHeight: 26),
                              iconSize: 17,
                              icon: Icon(
                                Icons.edit_note_rounded,
                                color: e.note.trim().isNotEmpty
                                    ? AppColors.primaryOf(context)
                                    : AppColors.text2Of(context),
                              ),
                              onPressed: () => _editCartLineNote(i, e),
                            ),
                          IconButton(
                            tooltip: c.tr('إنقاص'),
                            visualDensity: VisualDensity.compact,
                            padding: EdgeInsets.zero,
                            constraints: const BoxConstraints(
                                minWidth: 26, minHeight: 26),
                            iconSize: 17,
                            icon: const Icon(Icons.remove_circle_outline),
                            onPressed: () {
                              _cartCtl.setEntryQuantity(i, e.quantity - 1,
                                  allowNegative: _canSellUnrestricted);
                              setState(() {});
                            },
                          ),
                          InkWell(
                            onTap: () async {
                              await _editQuantity(i, e);
                              setState(() {});
                            },
                            borderRadius: BorderRadius.circular(6),
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 7, vertical: 3),
                              decoration: BoxDecoration(
                                color: AppColors.primaryOf(context)
                                    .withValues(alpha: 0.1),
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: Text(
                                Fmt.money(e.quantity),
                                style: const TextStyle(
                                  fontWeight: FontWeight.w800,
                                  fontSize: 12,
                                ),
                              ),
                            ),
                          ),
                          IconButton(
                            tooltip: c.tr('زيادة'),
                            visualDensity: VisualDensity.compact,
                            padding: EdgeInsets.zero,
                            constraints: const BoxConstraints(
                                minWidth: 26, minHeight: 26),
                            iconSize: 17,
                            icon: const Icon(Icons.add_circle_outline),
                            onPressed: () => _addItem(
                              e.item,
                              unitName: e.resolvedUnitName,
                              unitFactor: e.effectiveUnitFactor,
                              overrideUnitPrice: e.unitPrice,
                            ),
                          ),
                        ],
                      ),
                    );
                  },
                ),
        ),
        // الملخص المالي وخيارات الطلب والدفع المدمجة للويندوز.
        Container(
          padding: const EdgeInsets.all(8),
          decoration: BoxDecoration(
            border: BorderDirectional(
              top: BorderSide(
                color:
                    Theme.of(context).dividerColor.withValues(alpha: 0.18),
                width: 1,
              ),
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (isRestaurant) ...[
                _buildOrderTypeSelector(compact: true),
                if (_draft.orderType == 'delivery') ...[
                  const SizedBox(height: 6),
                  _buildDeliveryMetaRow(compact: true),
                ],
                const SizedBox(height: 6),
              ],
              _buildCompactPaymentSelector(compact: true),
              const SizedBox(height: 6),
              _summaryRow('الإجمالي', _subtotal, cur),
              if (_discount > 0) _summaryRow('الخصم', -_discount, cur),
              if (_effectiveDeliveryFee > 0)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 1),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(
                        'شامل رسوم توصيل:',
                        style: TextStyle(
                          fontSize: 11.5,
                          color: AppColors.text2Of(context),
                        ),
                      ),
                      Text(
                        '${Fmt.money(_effectiveDeliveryFee, cur.decimal)} ${cur.symbol}',
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                          color: AppColors.text2Of(context),
                        ),
                      ),
                    ],
                  ),
                ),
              const SizedBox(height: 2),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    'الصافي',
                    style: Theme.of(context).textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.w800,
                        ),
                  ),
                  Text(
                    '${Fmt.money(_netTotal)} ${cur.symbol}',
                    style: Theme.of(context).textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.w900,
                          color: AppColors.primaryOf(context),
                        ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Row(
                children: [
                  Expanded(
                    child: FilledButton.icon(
                      style: FilledButton.styleFrom(
                        padding: const EdgeInsets.symmetric(
                            vertical: 9, horizontal: 6),
                      ),
                      onPressed: _saving || _draft.isEmpty
                          ? null
                          : () => _quickSettle(
                                _payment == _PosPayment.electronic
                                    ? _PosPayment.electronic
                                    : _PosPayment.cash,
                              ),
                      icon: Icon(
                        _payment == _PosPayment.electronic
                            ? Icons.account_balance_wallet_outlined
                            : Icons.payments_outlined,
                        size: 15,
                      ),
                      label: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          _payment == _PosPayment.electronic
                              ? 'إتمام (${_draft.electronicProvider})'
                              : 'نقدي (F1)',
                          style: const TextStyle(fontSize: 11.5),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 5),
                  Expanded(
                    child: FilledButton.tonalIcon(
                      style: FilledButton.styleFrom(
                        padding: const EdgeInsets.symmetric(
                            vertical: 9, horizontal: 6),
                      ),
                      onPressed: _saving || _draft.isEmpty
                          ? null
                          : () => _quickSettle(_PosPayment.credit),
                      icon: const Icon(Icons.schedule_outlined, size: 15),
                      label: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(context.tr('آجل (F2)'), style: const TextStyle(fontSize: 11.5)),
                      ),
                    ),
                  ),
                  const SizedBox(width: 5),
                  IconButton.filledTonal(
                    tooltip: context.tr('تعليق الفاتورة (F12)'),
                    visualDensity: VisualDensity.compact,
                    style: IconButton.styleFrom(
                      padding: const EdgeInsets.all(8),
                    ),
                    icon: const Icon(Icons.pause_circle_outline_rounded,
                        size: 18),
                    onPressed: _saving || _draft.isEmpty
                        ? null
                        : _promptHoldInvoice,
                  ),
                ],
              ),
              const SizedBox(height: 5),
              OutlinedButton.icon(
                style: OutlinedButton.styleFrom(
                  padding:
                      const EdgeInsets.symmetric(vertical: 6, horizontal: 8),
                  visualDensity: VisualDensity.compact,
                ),
                onPressed:
                    _saving || _draft.isEmpty ? null : _openCheckoutSheet,
                icon: const Icon(Icons.tune, size: 14),
                label: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(context.tr('خيارات الدفع الكاملة (خصم/جزئي)'),
                      style: const TextStyle(fontSize: 11)),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  /// محدد نوع الطلب لنشاط المأكولات والمطاعم: «محلي» / «سفري».
  Widget _buildOrderTypeSelector({
    VoidCallback? onChanged,
    bool compact = false,
  }) {
    final primary = AppColors.primaryOf(context);
    final onPrimary = Theme.of(context).colorScheme.onPrimary;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final current = _draft.orderType;

    Widget chip(String code, String label, IconData icon) {
      final selected = current == code;
      return Expanded(
        child: Material(
          color: selected
              ? primary
              : (dark
                  ? AppColors.surface2Of(context)
                  : const Color(0xFFF8FAFC)),
          borderRadius: BorderRadius.circular(8),
          child: InkWell(
            key: ValueKey('pos_order_type_$code'),
            borderRadius: BorderRadius.circular(8),
            onTap: () {
              _cartCtl.setOrderType(code);
              setState(() {});
              onChanged?.call();
            },
            child: Container(
              padding: EdgeInsets.symmetric(
                vertical: compact ? 5 : 7,
                horizontal: compact ? 4 : 6,
              ),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: selected
                      ? primary
                      : (dark
                          ? AppColors.borderOf(context)
                          : const Color(0xFFE2E8F0)),
                ),
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(
                    icon,
                    size: compact ? 14 : 16,
                    color: selected ? onPrimary : AppColors.text2Of(context),
                  ),
                  const SizedBox(width: 4),
                  Flexible(
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: compact ? 11 : 12,
                        fontWeight: FontWeight.w800,
                        color: selected ? onPrimary : AppColors.textOf(context),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    return Row(
      children: [
        chip('dine_in', 'محلي', Icons.restaurant_rounded),
        const SizedBox(width: 5),
        chip('takeaway', 'سفري', Icons.takeout_dining_rounded),
        const SizedBox(width: 5),
        chip('delivery', 'توصيل', Icons.delivery_dining_rounded),
      ],
    );
  }

  /// حقول التوصيل الاختيارية (تظهر فقط عند اختيار نوع الطلب «توصيل»).
  Widget _buildDeliveryMetaRow({bool compact = false}) {
    final borderRadius = BorderRadius.circular(8);
    final pad = EdgeInsets.symmetric(
      horizontal: 8,
      vertical: compact ? 6 : 8,
    );
    final fontSize = compact ? 11.5 : 12.5;
    return Row(
      children: [
        SizedBox(
          width: compact ? 105 : 125,
          child: TextField(
            key: const ValueKey('pos_delivery_fee_field'),
            controller: _deliveryFeeCtrl,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            style: TextStyle(fontSize: fontSize, fontWeight: FontWeight.w700),
            decoration: InputDecoration(
              isDense: true,
              contentPadding: pad,
              labelText: context.tr('رسوم التوصيل'),
              hintText: '0',
              border: OutlineInputBorder(borderRadius: borderRadius),
            ),
            onChanged: _cartCtl.setDeliveryFee,
          ),
        ),
        const SizedBox(width: 6),
        Expanded(
          child: TextField(
            key: const ValueKey('pos_delivery_info_field'),
            controller: _deliveryInfoCtrl,
            style: TextStyle(fontSize: fontSize),
            decoration: InputDecoration(
              isDense: true,
              contentPadding: pad,
              labelText: context.tr('السائق / العنوان / الهاتف'),
              border: OutlineInputBorder(borderRadius: borderRadius),
            ),
            onChanged: _cartCtl.setDeliveryInfo,
          ),
        ),
      ],
    );
  }

  /// نافذة سريعة لإضافة ملاحظة مطبخ على مستوى السطر (شرائح جاهزة + نص حر).
  Future<void> _editCartLineNote(
    int index,
    CartEntry entry, {
    VoidCallback? onUpdated,
  }) async {
    final ctrl = TextEditingController(text: entry.note);
    try {
      final result = await showDialog<String>(
        context: context,
        builder: (dlgCtx) {
          return StatefulBuilder(
            builder: (ctx, setDlgState) {
              final currentTokens = ctrl.text
                  .split('،')
                  .map((s) => s.trim())
                  .where((s) => s.isNotEmpty)
                  .toList();
              return AlertDialog(
                key: const ValueKey('pos_kitchen_note_dialog'),
                title: Row(
                  children: [
                    Icon(Icons.edit_note_rounded,
                        color: AppColors.primaryOf(ctx)),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'ملاحظة التحضير — ${entry.item.name}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 14.5,
                          fontWeight: FontWeight.w800,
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
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: [
                          for (final preset in kQuickKitchenNotesAr)
                            FilterChip(
                              label: Text(
                                preset,
                                style: const TextStyle(fontSize: 12),
                              ),
                              selected: currentTokens.contains(preset),
                              onSelected: (selected) {
                                final next = List<String>.from(currentTokens);
                                if (selected) {
                                  if (!next.contains(preset)) next.add(preset);
                                } else {
                                  next.remove(preset);
                                }
                                ctrl.text = next.join('، ');
                                ctrl.selection = TextSelection.collapsed(
                                  offset: ctrl.text.length,
                                );
                                setDlgState(() {});
                              },
                            ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        key: const ValueKey('pos_kitchen_note_input'),
                        controller: ctrl,
                        maxLines: 2,
                        decoration: InputDecoration(
                          labelText: ctx.tr('ملاحظة خاصة للمطبخ أو الباريستا'),
                          hintText: ctx.tr('مثال: بدون ثوم، تسوية جيدة...'),
                          border: const OutlineInputBorder(),
                        ),
                        onChanged: (_) => setDlgState(() {}),
                      ),
                    ],
                  ),
                ),
                actions: [
                  if (ctrl.text.trim().isNotEmpty)
                    TextButton(
                      onPressed: () => Navigator.of(dlgCtx).pop(''),
                      child: Text(ctx.tr('مسح')),
                    ),
                  TextButton(
                    onPressed: () => Navigator.of(dlgCtx).pop(),
                    child: Text(ctx.tr('إلغاء')),
                  ),
                  FilledButton(
                    key: const ValueKey('pos_kitchen_note_save_btn'),
                    onPressed: () => Navigator.of(dlgCtx).pop(ctrl.text),
                    child: Text(ctx.tr('حفظ')),
                  ),
                ],
              );
            },
          );
        },
      );
      if (result == null || !mounted) return;
      _cartCtl.setEntryNote(index, result);
      Sfx.click();
      setState(() {});
      onUpdated?.call();
    } finally {
      ctrl.dispose();
    }
  }

  Future<void> _loadPosErpSelectors() async {
    try {
      final repo = ref.read(repoProvider);
      final whs = await repo.warehouses();
      final cbs = await repo.cashboxes();
      final defWhId = await repo.defaultWarehouseId();
      final isOwner = await repo.isWorkspaceOwner();
      final canWh = isOwner || await repo.can('manage_warehouses');
      final assignedWhId = whs.any((w) => w.id == defWhId)
          ? defWhId
          : (whs.isNotEmpty ? whs.first.id : null);
      if (!mounted) return;
      setState(() {
        _warehouses = whs;
        _cashboxes = cbs;
        _canManageWarehouses = canWh;
        if (!canWh) {
          _selectedWarehouseId = assignedWhId;
        } else {
          _selectedWarehouseId ??= assignedWhId;
        }
      });
    } catch (_) {}
  }

  /// محدد طرق الدفع المدمج مع قنوات «الدفع الإلكتروني» الخمس المعتمدة.
  Widget _buildCompactPaymentSelector({
    VoidCallback? onChanged,
    bool compact = false,
  }) {
    final primary = AppColors.primaryOf(context);
    final onPrimary = Theme.of(context).colorScheme.onPrimary;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final current = _payment;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Wrap(
          spacing: 5,
          runSpacing: 5,
          children: [
            for (final p in _PosPayment.values)
              Builder(builder: (_) {
                final selected = current == p;
                return Material(
                  color: selected
                      ? primary
                      : (dark
                          ? AppColors.surface2Of(context)
                          : const Color(0xFFF8FAFC)),
                  borderRadius: BorderRadius.circular(8),
                  child: InkWell(
                    key: ValueKey('pos_pay_${p.code}'),
                    borderRadius: BorderRadius.circular(8),
                    onTap: () {
                      _cartCtl.setPayment(p.code);
                      if (p == _PosPayment.cash ||
                          p == _PosPayment.electronic) {
                        _cartCtl.setCustomer(null);
                      }
                      setState(() {});
                      onChanged?.call();
                    },
                    child: Container(
                      padding: EdgeInsets.symmetric(
                        horizontal: compact ? 8 : 10,
                        vertical: compact ? 4.5 : 6,
                      ),
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(
                          color: selected
                              ? primary
                              : (dark
                                  ? AppColors.borderOf(context)
                                  : const Color(0xFFE2E8F0)),
                        ),
                      ),
                      child: Text(
                        p.label,
                        style: TextStyle(
                          fontSize: compact ? 11 : 12,
                          fontWeight: FontWeight.w800,
                          color:
                              selected ? onPrimary : AppColors.textOf(context),
                        ),
                      ),
                    ),
                  ),
                );
              }),
          ],
        ),
        if (current == _PosPayment.electronic) ...[
          const SizedBox(height: 6),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
            decoration: BoxDecoration(
              color: primary.withValues(alpha: dark ? 0.14 : 0.07),
              borderRadius: BorderRadius.circular(9),
              border: Border.all(color: primary.withValues(alpha: 0.30)),
            ),
            child: Wrap(
              spacing: 5,
              runSpacing: 5,
              children: [
                for (final ch in PosDraft.electronicProviders)
                  Builder(builder: (_) {
                    final sel = _draft.electronicProvider == ch;
                    return Material(
                      color: sel
                          ? primary
                          : (dark ? AppColors.surfaceOf(context) : Colors.white),
                      borderRadius: BorderRadius.circular(7),
                      child: InkWell(
                        key: ValueKey('pos_elec_$ch'),
                        borderRadius: BorderRadius.circular(7),
                        onTap: () {
                          _cartCtl.setElectronicProvider(ch);
                          setState(() {});
                          onChanged?.call();
                        },
                        child: Container(
                          padding: EdgeInsets.symmetric(
                            horizontal: compact ? 8 : 10,
                            vertical: compact ? 4 : 5,
                          ),
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(7),
                            border: Border.all(
                              color: sel
                                  ? primary
                                  : (dark
                                      ? AppColors.borderOf(context)
                                      : const Color(0xFFCBD5E1)),
                            ),
                          ),
                          child: Text(
                            ch,
                            style: TextStyle(
                              fontSize: compact ? 11 : 12,
                              fontWeight: FontWeight.w800,
                              color:
                                  sel ? onPrimary : AppColors.textOf(context),
                            ),
                          ),
                        ),
                      ),
                    );
                  }),
              ],
            ),
          ),
        ],
        if (_warehouses.length > 1 ||
            (_cashboxes.length > 1 && current != _PosPayment.credit)) ...[
          const SizedBox(height: 6),
          Row(
            children: [
              if (_warehouses.length > 1)
                Expanded(
                  child: DropdownButtonFormField<int?>(
                    key: ValueKey(
                        'pos_wh_${_selectedWarehouseId ?? 0}_${_warehouses.length}'),
                    initialValue:
                        _warehouses.any((w) => w.id == _selectedWarehouseId)
                            ? _selectedWarehouseId
                            : null,
                    isExpanded: true,
                    decoration: InputDecoration(
                      labelText: _canManageWarehouses
                          ? 'المخزن'
                          : 'المخزن (مقفل)',
                      isDense: true,
                      contentPadding:
                          const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                    ),
                    items: [
                      for (final w in _warehouses)
                        DropdownMenuItem<int?>(
                          value: w.id,
                          child: Text(
                            w.isDefault ? '${w.name} (رئيسي)' : w.name,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 11),
                          ),
                        ),
                    ],
                    onChanged: !_canManageWarehouses ? null : (v) {
                      setState(() => _selectedWarehouseId = v);
                      if (!_canSellUnrestricted && _draft.isNotEmpty) {
                        final overNames = <String>[];
                        for (final e in _draft.allEntries) {
                          final avail = _availableQtyForItem(e.item);
                          if (e.item.id != null &&
                              _draft.baseQuantityForItem(e.item.id!) >
                                  avail + 1e-6) {
                            overNames.add(e.item.name);
                          }
                        }
                        if (overNames.isNotEmpty) {
                          showSnack(
                            context,
                            '⚠️ كمية السلة تتجاوز رصيد المخزن المحدد للأصناف: ${overNames.join('، ')}',
                            error: true,
                          );
                        }
                      }
                      onChanged?.call();
                    },
                  ),
                ),
              if (_warehouses.length > 1 &&
                  _cashboxes.length > 1 &&
                  current != _PosPayment.credit)
                const SizedBox(width: 6),
              if (_cashboxes.length > 1 && current != _PosPayment.credit)
                Expanded(
                  child: DropdownButtonFormField<int?>(
                    key: ValueKey(
                        'pos_cb_${_selectedCashboxId ?? 0}_${_cashboxes.length}_${current.code}'),
                    initialValue:
                        _cashboxes.any((c) => c.id == _selectedCashboxId)
                            ? _selectedCashboxId
                            : null,
                    isExpanded: true,
                    decoration: InputDecoration(
                      labelText: context.tr('الصندوق / الحساب'),
                      isDense: true,
                      contentPadding:
                          const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                    ),
                    items: [
                      DropdownMenuItem<int?>(
                        value: null,
                        child: Text(
                          current == _PosPayment.electronic
                              ? 'تلقائي (قناة الدفع)'
                              : 'تلقائي (الدرج الافتراضي)',
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 11),
                        ),
                      ),
                      for (final c in _cashboxes)
                        DropdownMenuItem<int?>(
                          value: c.id,
                          child: Text(
                            '${c.name} (${c.currency})',
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 11),
                          ),
                        ),
                    ],
                    onChanged: (v) {
                      setState(() => _selectedCashboxId = v);
                      onChanged?.call();
                    },
                  ),
                ),
            ],
          ),
        ],
      ],
    );
  }

  Widget _summaryRow(String label, double value, CurrencyDef cur) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 1.5),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(label,
                style: TextStyle(
                    fontSize: 12, color: AppColors.text2Of(context))),
            Text(
              '${Fmt.money(value)} ${cur.symbol}',
              style: const TextStyle(
                  fontSize: 12, fontWeight: FontWeight.w700),
            ),
          ],
        ),
      );

  List<Item> _computeFilteredItems(
    List<Item> allItems,
    List<ItemCategory> categories,
  ) {
    final hasSearch = _searchQuery.trim().isNotEmpty;

    final catsInSection = <int>{
      for (final c in categories)
        if (_sectionMatches(c.sectionId) && c.id != null) c.id!,
    };

    final allowedCatIds = <int>{};
    if (!hasSearch && _selectedCategoryId != null) {
      allowedCatIds.addAll(
        getCategoryAndAllDescendantIds(_selectedCategoryId!, categories),
      );
    }

    // (3.98.39 / الملاحظة 4) البحث في POS يشمل الملاحظات بأولوية درجتين:
    // الاسم/الباركود/PLU/رقم الصنف/الفئة أولاً، ثم الملاحظات وحدها.
    int tierOf(Item item) => itemSearchTier(
          query: _searchQuery,
          name: item.name,
          sku: item.sku,
          extraBarcodes: item.unitBarcodes,
          category: item.category,
          notes: item.notes,
          plu: item.plu,
          id: item.id,
        );
    final filteredItems = allItems.where((item) {
      if (hasSearch) {
        return tierOf(item) > ItemSearchTier.none;
      }

      if (_selectedCategoryId != null) {
        return item.categoryId != null && allowedCatIds.contains(item.categoryId);
      }
      if (_selectedSectionId != null && _selectedCategoryId == null) {
        if (_selectedSectionId == kGeneralSectionId) {
          final allSecs =
              ref.read(sectionsProvider).valueOrNull ?? const <Section>[];
          final activeSecIds = allSecs.map((s) => s.id).toSet();
          final effectiveSecId =
              item.sectionId ?? _sectionOfCat(categories, item.categoryId);
          return effectiveSecId == null ||
              effectiveSecId == kGeneralSectionId ||
              !activeSecIds.contains(effectiveSecId) ||
              item.categoryId == null ||
              catsInSection.contains(item.categoryId);
        } else {
          return item.sectionId == _selectedSectionId ||
              (item.categoryId != null &&
                  catsInSection.contains(item.categoryId));
        }
      }
      return true;
    }).toList();

    // (2026-09-24) الترتيب المختار من زر الفلاتر — **لا يغيّر أرقام PLU**:
    // الأرقام ثابتة للأبد ومستقلة عن أي فرز معروض.
    // (3.98.39) عند وجود بحث: نتائج الدرجة الأولى (اسم/باركود/PLU/رقم) تسبق
    // دائماً نتائج الملاحظات، والفرز المختار يُطبَّق داخل كل درجة.
    switch (_posSort) {
      case 1:
        filteredItems.sort((a, b) => b.sellPrice.compareTo(a.sellPrice));
      case 2:
        filteredItems.sort((a, b) => b.quantity.compareTo(a.quantity));
      default:
        filteredItems.sort((a, b) => a.name.compareTo(b.name));
    }
    if (hasSearch) {
      // قسمة صريحة تحفظ الفرز المختار داخل كل درجة (الدرجة الأولى أولاً).
      final primary = <Item>[];
      final notesOnly = <Item>[];
      for (final i in filteredItems) {
        final tier = tierOf(i);
        (tier >= ItemSearchTier.primary ? primary : notesOnly).add(i);
      }
      return [...primary, ...notesOnly];
    }
    return filteredItems;
  }

  Widget _buildPosSaleTab({bool hideTopSectionsStrip = false}) {
    final categories = ref.watch(itemCategoriesProvider).valueOrNull ?? [];
    final allItems = ref.watch(itemsProvider).valueOrNull ?? [];
    final sections =
        ref.watch(sectionsProvider).valueOrNull ?? const <Section>[];
    final roots =
        ref.watch(itemCategoryTreeProvider).valueOrNull ?? const <ItemCategory>[];
    final currencies =
        ref.watch(currenciesProvider).valueOrNull ?? kDefaultCurrencies;
    final cur = _resolveDefaultCurrency(currencies);
    _syncCurrencyDecimals(cur);
    final allWhStocks = _warehouses.length > 1
        ? ref.watch(warehouseStocksProvider(null)).valueOrNull
        : null;
    final stockByItemId = _buildStockByItemId(allItems, allWhStocks);
    final isRestaurant = ref.watch(isRestaurantActivityProvider);
    final isDesktop = isDesktopLayout(context);
    final dark = Theme.of(context).brightness == Brightness.dark;

    final hasSearch = _searchQuery.trim().isNotEmpty;
    final hideItemsView = !isRestaurant && !_showItemsMode && !hasSearch;
    final filteredItems = _computeFilteredItems(allItems, categories);
    final sectionCategories = _categoriesOfSection(roots, categories);

    final activeSecIds = sections.map((s) => s.id).toSet();
    final hasGeneralItems = allItems.any((it) {
      final sid = it.sectionId ?? _sectionOfCat(categories, it.categoryId);
      return sid == null ||
          sid == kGeneralSectionId ||
          !activeSecIds.contains(sid);
    });

    final catById = <int, ItemCategory>{
      for (final c in categories)
        if (c.id != null) c.id!: c,
    };
    final secById = <int, Section>{
      for (final s in sections)
        if (s.id != null) s.id!: s,
    };

    final selectedCat = findCategoryInTree(_selectedCategoryId, roots);
    final categoryPath = getCategoryPath(_selectedCategoryId, roots);

    // تحديد الفئات المعروضة في شريط الفئات وزر «الكل»
    final List<ItemCategory> activeCategoriesToShow;
    final ItemCategory? activeDrillParent;
    final String allChipLabel;
    final bool isAllChipActive;

    if (_selectedCategoryId != null && selectedCat != null) {
      if (selectedCat.hasChildren) {
        activeCategoriesToShow = selectedCat.children;
        activeDrillParent = selectedCat;
        allChipLabel = 'كل ${selectedCat.name}';
        isAllChipActive = true;
      } else {
        final parent = categoryPath.length >= 2
            ? categoryPath[categoryPath.length - 2]
            : null;
        if (parent != null && parent.hasChildren) {
          activeCategoriesToShow = parent.children;
          activeDrillParent = parent;
          allChipLabel = 'كل ${parent.name}';
          isAllChipActive = false;
        } else {
          activeCategoriesToShow = [selectedCat];
          activeDrillParent = selectedCat;
          allChipLabel = 'كل ${selectedCat.name}';
          isAllChipActive = true;
        }
      }
    } else {
      activeCategoriesToShow = sectionCategories;
      activeDrillParent = null;
      allChipLabel = 'الكل';
      isAllChipActive = _selectedCategoryId == null;
    }

    return PopScope(
      canPop: !hasSearch &&
          !_atSectionsGate &&
          _selectedSectionId == null &&
          _selectedCategoryId == null,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) {
          if (hasSearch) {
            setState(() {
              _searchQuery = '';
              _searchCtrl.clear();
            });
          } else if (_selectedCategoryId != null) {
            final path = getCategoryPath(_selectedCategoryId, roots);
            if (path.length > 1) {
              setState(() => _selectedCategoryId = path[path.length - 2].id);
            } else {
              setState(() => _selectedCategoryId = null);
            }
          } else if (_selectedSectionId != null) {
            setState(() => _selectedSectionId = null);
          } else if (_atSectionsGate) {
            setState(() => _atSectionsGate = false);
          }
        }
      },
      child: Container(
        color: dark ? AppColors.surfaceOf(context) : Colors.white,
        child: Column(
          children: [
            // 1) شريط العنوان العلوي للنسخة المحمولة فقط (سطح المكتب له شريطه الخاص).
            if (!isDesktop) _buildPosHeader(isRestaurant: isRestaurant),

            // 2) حقل البحث المستقل (ينزل قليلاً في وضع عدم عرض الأصناف لسهولة الوصول باليد).
            Container(
              color: dark ? AppColors.surfaceOf(context) : Colors.white,
              padding: hideItemsView
                  ? const EdgeInsets.fromLTRB(14, 18, 14, 8)
                  : const EdgeInsets.fromLTRB(12, 6, 12, 5),
              child: _buildPillSearch(),
            ),

            // 3) محتوى وضع «عدم عرض الأصناف» (الافتراضي): نظيف بلا بطاقات، ويفتح السلة فور أول صنف.
            if (hideItemsView)
              Expanded(
                child: _draft.isEmpty
                    ? Center(
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 28),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Container(
                                width: 56,
                                height: 56,
                                decoration: BoxDecoration(
                                  color: dark
                                      ? AppColors.surface2Of(context)
                                      : const Color(0xFFF8FAFC),
                                  borderRadius: BorderRadius.circular(16),
                                  border: Border.all(
                                    color: dark
                                        ? AppColors.borderOf(context)
                                        : const Color(0xFFE2E8F0),
                                  ),
                                ),
                                child: Icon(
                                  Icons.qr_code_scanner_rounded,
                                  size: 28,
                                  color: AppColors.primaryOf(context),
                                ),
                              ),
                              const SizedBox(height: 12),
                              Text(
                                'ابدأ بالبحث أو مسح الباركود',
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  fontSize: 15,
                                  fontWeight: FontWeight.w800,
                                  color: AppColors.textOf(context),
                                ),
                              ),
                              const SizedBox(height: 4),
                              Text(
                                'ابحث باسم الصنف أو رقمه لإضافته إلى السلة فوراً',
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  fontSize: 12.5,
                                  color: AppColors.text3Of(context),
                                ),
                              ),
                            ],
                          ),
                        ),
                      )
                    : _buildInlineLiveCart(cur, isRestaurant: isRestaurant),
              )
            else if (isRestaurant) ...[
              // 3أ) شريط أقسام المطاعم والكافيهات المدمج (بدون فئات أو أعداد).
              if (!hasSearch && !hideTopSectionsStrip)
                RestaurantSectionsStrip(
                  sections: sections,
                  selectedId: _selectedSectionId,
                  hasGeneralItems: hasGeneralItems,
                  onSelect: (sid) => setState(() {
                    _selectedSectionId = sid;
                    _selectedCategoryId = null;
                    _atSectionsGate = false;
                  }),
                ),
              // 3ب) شبكة المربعات المتلاصقة الشطرنجية خالية الصور.
              Expanded(
                child: filteredItems.isEmpty
                    ? const SingleChildScrollView(
                        child: EmptyState(
                          icon: Icons.restaurant_menu_rounded,
                          title: 'لا توجد أصناف مطابقة',
                          message:
                              'أضف أصنافاً من شاشة المنتجات أو غيّر نص البحث.',
                        ),
                      )
                    : RestaurantPosItemsGrid(
                        items: filteredItems,
                        symbol: cur.symbol,
                        quantityInCart: (it) => _cart[it.id]?.quantity ?? 0,
                        onAdd: (it) => _addItem(it),
                        sectionSeed: _selectedSectionId ?? 0,
                      ),
              ),
            ] else ...[
              if (!hasSearch) ...[
                if (!hideTopSectionsStrip)
                  AnimatedSize(
                    duration: const Duration(milliseconds: 180),
                    curve: Curves.easeOutCubic,
                    child: _isScrolledCompact
                        ? const SizedBox.shrink()
                        : Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              PosSectionsStrip(
                              sections: sections,
                              categories: categories,
                              selectedId: _selectedSectionId,
                              onSelect: (sid) => setState(() {
                                _selectedSectionId = sid;
                                _selectedCategoryId = null;
                                _atSectionsGate = false;
                              }),
                              onAllTap: () => setState(() {
                                if (_selectedSectionId == null) {
                                  _atSectionsGate = !_atSectionsGate;
                                } else {
                                  _selectedSectionId = null;
                                  _selectedCategoryId = null;
                                  _atSectionsGate = false;
                                }
                              }),
                              onShowAll: () => setState(
                                () => _atSectionsGate = !_atSectionsGate,
                              ),
                            ),
                            if (_atSectionsGate)
                              SizedBox(
                                height: 112,
                                child: PosSectionsGate(
                                  sections: sections,
                                  roots: roots,
                                  items: allItems,
                                  padding:
                                      const EdgeInsets.fromLTRB(12, 4, 12, 6),
                                  childAspectRatio: 1.25,
                                  onOpen: (sid) => setState(() {
                                    _selectedSectionId = sid;
                                    _selectedCategoryId = null;
                                    _atSectionsGate = false;
                                  }),
                                ),
                              ),
                            ],
                          ),
                  ),
                if (!_atSectionsGate &&
                    (_selectedSectionId != null ||
                        _selectedCategoryId != null)) ...[
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 10, vertical: 5),
                      decoration: BoxDecoration(
                        color: dark
                            ? AppColors.surfaceOf(context)
                            : Colors.white,
                        borderRadius: BorderRadius.circular(8),
                        border:
                            Border.all(color: AppColors.borderOf(context)),
                      ),
                      child: Row(
                        children: [
                          Icon(
                            Icons.account_tree_outlined,
                            size: 13,
                            color: AppColors.primaryOf(context),
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: SingleChildScrollView(
                              scrollDirection: Axis.horizontal,
                              child: Row(
                                children: [
                                  _PosCrumb(
                                    label: 'الكل',
                                    active: _selectedSectionId == null &&
                                        _selectedCategoryId == null,
                                    onTap: () => setState(() {
                                      _selectedSectionId = null;
                                      _selectedCategoryId = null;
                                    }),
                                  ),
                                  if (_selectedSectionId != null) ...[
                                    const _PosCrumbSep(),
                                    _PosCrumb(
                                      label: _selectedSectionId ==
                                              kGeneralSectionId
                                          ? 'عام'
                                          : (secById[_selectedSectionId]
                                                  ?.name ??
                                              'القسم'),
                                      active: categoryPath.isEmpty,
                                      onTap: () => setState(() {
                                        _selectedCategoryId = null;
                                      }),
                                    ),
                                  ],
                                  for (int i = 0; i < categoryPath.length; i++) ...[
                                    const _PosCrumbSep(),
                                    _PosCrumb(
                                      label: categoryPath[i].name,
                                      active: i == categoryPath.length - 1,
                                      onTap: () => setState(() {
                                        _selectedCategoryId =
                                            categoryPath[i].id;
                                      }),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                          ),
                          InkWell(
                            borderRadius: BorderRadius.circular(6),
                            onTap: () => setState(() {
                              _selectedCategoryId = null;
                              _selectedSectionId = null;
                            }),
                            child: Padding(
                              padding: const EdgeInsets.all(2),
                              child: Icon(
                                Icons.close_rounded,
                                size: 15,
                                color: AppColors.text3Of(context),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
                if (!_atSectionsGate)
                  PosCategoryStrip(
                    categories: activeCategoriesToShow,
                    selectedId: _selectedCategoryId,
                    allLabel: allChipLabel,
                    isAllActive: isAllChipActive,
                    showHeader: true,
                    allItemsCount: activeDrillParent != null
                        ? _countCategoryItems(
                            activeDrillParent, allItems, categories)
                        : _countSectionItems(allItems, categories),
                    itemCountOf: (cat) =>
                        _countCategoryItems(cat, allItems, categories),
                    onPick: (cid) => setState(() {
                      if (cid == null) {
                        if (activeDrillParent != null) {
                          _selectedCategoryId = activeDrillParent.id;
                        } else {
                          _selectedCategoryId = null;
                        }
                      } else {
                        _selectedCategoryId = cid;
                      }
                    }),
                  ),
              ],
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 6, 12, 2),
                child: Row(
                  children: [
                    Icon(
                      Icons.inventory_2_outlined,
                      size: 19,
                      color: AppColors.primaryOf(context),
                    ),
                    const SizedBox(width: 6),
                    Text(
                      'الأصناف',
                      style: TextStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w900,
                        color: AppColors.textOf(context),
                      ),
                    ),
                    const Spacer(),
                    InkWell(
                      borderRadius: BorderRadius.circular(8),
                      onTap: () => setState(() {
                        _selectedCategoryId = null;
                        _selectedSectionId = null;
                        _searchQuery = '';
                        _searchCtrl.clear();
                      }),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 4, vertical: 2),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              'عرض الكل',
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w800,
                                color: AppColors.primaryOf(context),
                              ),
                            ),
                            const SizedBox(width: 3),
                            Icon(
                              Icons.arrow_forward_rounded,
                              size: 14,
                              color: AppColors.primaryOf(context),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: filteredItems.isEmpty
                    ? const SingleChildScrollView(
                        child: EmptyState(
                          icon: Icons.inventory_2_outlined,
                          title: 'لا توجد أصناف مطابقة',
                          message:
                              'أضف أصنافاً من شاشة المخزون أو غيّر نص البحث.',
                        ),
                      )
                    : NotificationListener<ScrollNotification>(
                        onNotification: (notif) {
                          if (notif is ScrollUpdateNotification &&
                              notif.metrics.axis == Axis.vertical) {
                            final px = notif.metrics.pixels;
                            if (px > 28 && !_isScrolledCompact) {
                              setState(() {
                                _isScrolledCompact = true;
                                _atSectionsGate = false;
                              });
                            } else if (px <= 8 && _isScrolledCompact) {
                              setState(() => _isScrolledCompact = false);
                            }
                          }
                          return false;
                        },
                        child: PosItemsGrid(
                          items: filteredItems,
                          symbol: cur.symbol,
                          stockByItemId: stockByItemId,
                          quantityInCart: (it) => _cart[it.id]?.quantity ?? 0,
                          canAdd: (it) {
                            final q = it.id != null && stockByItemId != null
                                ? (stockByItemId[it.id!] ?? 0.0)
                                : it.quantity;
                            return q > 0 || _canSellUnrestricted;
                          },
                          onAdd: (it) => _addItem(it),
                          canLongPress: PosItemTile.hasDisplayableImage,
                          onLongPress: (it) {
                            HapticFeedback.mediumImpact();
                            showPosItemImagePreviewDialog(context, item: it);
                          },
                          toneFor: (it) {
                            final cat = it.categoryId != null
                                ? catById[it.categoryId!]
                                : null;
                            final secId = it.sectionId ?? cat?.sectionId;
                            final sec = secId != null ? secById[secId] : null;
                            return IconCatalog.resolveTone(
                              colorHex: cat?.colorHex ?? sec?.colorHex,
                              iconKey: cat?.iconKey ?? sec?.iconKey,
                              fallbackSeed: it.id ?? it.name.hashCode,
                            );
                          },
                          iconFor: (it) {
                            final cat = it.categoryId != null
                                ? catById[it.categoryId!]
                                : null;
                            final secId = it.sectionId ?? cat?.sectionId;
                            final sec = secId != null ? secById[secId] : null;
                            return IconCatalog.of(
                                cat?.iconKey ?? sec?.iconKey);
                          },
                        ),
                      ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  /// سلة البيع المفتوحة أسفل مربع البحث في وضع «عدم عرض الأصناف» فور إضافة أول صنف.
  Widget _buildInlineLiveCart(
    CurrencyDef cur, {
    required bool isRestaurant,
  }) {
    final entries = _draft.allEntries;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final borderColor =
        dark ? AppColors.borderOf(context) : const Color(0xFFE2E8F0);
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
      child: Container(
        key: const ValueKey('pos_inline_live_cart'),
        decoration: BoxDecoration(
          color: dark ? AppColors.surface2Of(context) : Colors.white,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: borderColor),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: dark ? 0.18 : 0.04),
              blurRadius: 12,
              offset: const Offset(0, 3),
            ),
          ],
        ),
        clipBehavior: Clip.antiAlias,
        child: Column(
          children: [
            Container(
              padding:
                  const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                color: dark
                    ? AppColors.surfaceOf(context)
                    : const Color(0xFFF8FAFC),
                border: Border(bottom: BorderSide(color: borderColor)),
              ),
              child: Row(
                children: [
                  Icon(
                    Icons.shopping_cart_checkout_rounded,
                    size: 18,
                    color: AppColors.primaryOf(context),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      'سلة البيع الحالية ($_itemCount)',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  TextButton.icon(
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      foregroundColor: AppColors.dangerOf(context),
                      padding: const EdgeInsets.symmetric(
                          horizontal: 8, vertical: 2),
                    ),
                    onPressed: _clearCart,
                    icon: const Icon(Icons.delete_outline_rounded, size: 16),
                    label: Text(context.tr('إفراغ'), style: const TextStyle(fontSize: 12)),
                  ),
                ],
              ),
            ),
            Expanded(
              child: ListView.separated(
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                itemCount: entries.length,
                separatorBuilder: (_, __) => const Divider(height: 1),
                itemBuilder: (ctx, i) {
                  final e = entries[i];
                  return Padding(
                    padding: const EdgeInsets.symmetric(vertical: 6),
                    child: Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                e.item.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontWeight: FontWeight.w700,
                                  fontSize: 13.5,
                                ),
                              ),
                              if (isRestaurant && e.note.trim().isNotEmpty)
                                Padding(
                                  padding: const EdgeInsets.only(top: 1),
                                  child: Text(
                                    'ملاحظة: ${e.note.trim()}',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w700,
                                      color: AppColors.primaryOf(context),
                                    ),
                                  ),
                                ),
                              const SizedBox(height: 2),
                              InkWell(
                                onTap: () async {
                                  await _editUnitPrice(i, e);
                                  setState(() {});
                                },
                                borderRadius: BorderRadius.circular(4),
                                child: Text(
                                  '${Fmt.money(e.unitPrice)} ${cur.symbol} × ${Fmt.money(e.quantity)} ${e.resolvedUnitName} = ${Fmt.money(e.total)} ${cur.symbol}',
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: AppColors.text2Of(context),
                                  ),
                                ),
                              ),
                              _buildCartEntryUnitSelector(
                                i,
                                e,
                                cur,
                                compact: true,
                              ),
                            ],
                          ),
                        ),
                        if (isRestaurant)
                          IconButton(
                            key: ValueKey('pos_mobile_line_note_btn_$i'),
                            tooltip: ctx.tr('ملاحظة المطبخ'),
                            visualDensity: VisualDensity.compact,
                            padding: EdgeInsets.zero,
                            constraints: const BoxConstraints(
                                minWidth: 28, minHeight: 28),
                            icon: Icon(
                              Icons.edit_note_rounded,
                              size: 19,
                              color: e.note.trim().isNotEmpty
                                  ? AppColors.primaryOf(context)
                                  : AppColors.text2Of(context),
                            ),
                            onPressed: () => _editCartLineNote(i, e),
                          ),
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints(
                              minWidth: 28, minHeight: 28),
                          icon: const Icon(Icons.remove_circle_outline,
                              size: 19),
                          onPressed: () {
                            _cartCtl.setEntryQuantity(i, e.quantity - 1,
                                allowNegative: _canSellUnrestricted);
                            setState(() {});
                          },
                        ),
                        InkWell(
                          onTap: () async {
                            await _editQuantity(i, e);
                            setState(() {});
                          },
                          borderRadius: BorderRadius.circular(7),
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 9, vertical: 3),
                            decoration: BoxDecoration(
                              color: AppColors.primaryOf(context)
                                  .withValues(alpha: 0.1),
                              borderRadius: BorderRadius.circular(7),
                            ),
                            child: Text(
                              Fmt.money(e.quantity),
                              style: const TextStyle(
                                fontWeight: FontWeight.w800,
                                fontSize: 12.5,
                              ),
                            ),
                          ),
                        ),
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints(
                              minWidth: 28, minHeight: 28),
                          icon: const Icon(Icons.add_circle_outline, size: 19),
                          onPressed: () => _addItem(
                            e.item,
                            unitName: e.resolvedUnitName,
                            unitFactor: e.effectiveUnitFactor,
                            overrideUnitPrice: e.unitPrice,
                          ),
                        ),
                      ],
                    ),
                  );
                },
              ),
            ),
            if (!isDesktopLayout(context))
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                decoration: BoxDecoration(
                  color: dark
                      ? AppColors.surfaceOf(context)
                      : const Color(0xFFF8FAFC),
                  border: Border(top: BorderSide(color: borderColor)),
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (isRestaurant) ...[
                      _buildOrderTypeSelector(compact: true),
                      if (_draft.orderType == 'delivery') ...[
                        const SizedBox(height: 6),
                        _buildDeliveryMetaRow(compact: true),
                      ],
                      const SizedBox(height: 6),
                    ],
                    _buildCompactPaymentSelector(compact: true),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              'الصافي',
                              style: TextStyle(
                                fontSize: 11,
                                color: AppColors.text3Of(context),
                              ),
                            ),
                            Text(
                              '${Fmt.money(_netTotal)} ${cur.symbol}',
                              style: TextStyle(
                                fontSize: 15,
                                fontWeight: FontWeight.w900,
                                color: AppColors.primaryOf(context),
                              ),
                            ),
                          ],
                        ),
                        const Spacer(),
                        FilledButton.icon(
                          onPressed: _openCheckoutSheet,
                          icon: const Icon(Icons.payments_outlined, size: 17),
                          label: Text(context.tr('إتمام البيع')),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }

  int _countSectionItems(List<Item> allItems, List<ItemCategory> categories) {
    if (_selectedSectionId == null) return allItems.length;
    final catsInSection = <int>{
      for (final c in categories)
        if (_sectionMatches(c.sectionId) && c.id != null) c.id!,
    };
    var count = 0;
    for (final it in allItems) {
      if (_selectedSectionId == kGeneralSectionId) {
        final effectiveSecId =
            it.sectionId ?? _sectionOfCat(categories, it.categoryId);
        if (effectiveSecId == null ||
            effectiveSecId == kGeneralSectionId ||
            it.categoryId == null ||
            catsInSection.contains(it.categoryId)) {
          count++;
        }
      } else if (it.sectionId == _selectedSectionId ||
          (it.categoryId != null && catsInSection.contains(it.categoryId))) {
        count++;
      }
    }
    return count;
  }

  int _countCategoryItems(
    ItemCategory cat,
    List<Item> allItems,
    List<ItemCategory> categories,
  ) {
    if (cat.id == null) return 0;
    final allowed = getCategoryAndAllDescendantIds(cat.id!, categories);
    var count = 0;
    for (final it in allItems) {
      if (it.categoryId != null && allowed.contains(it.categoryId)) {
        count++;
      }
    }
    return count;
  }

  /// فئات القسم النشط مرتّبة للعرض في الشريط العلوي.
  List<ItemCategory> _categoriesOfSection(
    List<ItemCategory> roots,
    List<ItemCategory> flat,
  ) {
    final out = <ItemCategory>[];
    void collect(ItemCategory c) {
      if (_sectionMatches(c.sectionId)) out.add(c);
    }

    if (roots.isNotEmpty) {
      for (final c in roots) {
        collect(c);
      }
    } else {
      for (final c in flat) {
        collect(c);
      }
    }
    out.sort((a, b) => a.name.compareTo(b.name));
    return out;
  }

  int? _sectionOfCat(List<ItemCategory> cats, int? catId) {
    if (catId == null) return null;
    for (final c in cats) {
      if (c.id == catId) return c.sectionId;
    }
    return null;
  }

  /// هل تنتمي الفئة إلى القسم المختار حالياً؟
  bool _sectionMatches(int? sectionId) {
    if (_selectedSectionId == null) return true;
    return _selectedSectionId == kGeneralSectionId
        ? sectionId == null
        : sectionId == _selectedSectionId;
  }

  void _openMainDrawer(BuildContext ctx) {
    ScaffoldState? drawerScaffold;
    ctx.visitAncestorElements((element) {
      if (element is StatefulElement && element.state is ScaffoldState) {
        final s = element.state as ScaffoldState;
        if (s.hasDrawer) {
          drawerScaffold = s;
          return false;
        }
      }
      return true;
    });
    if (drawerScaffold != null) {
      drawerScaffold!.openDrawer();
    } else if (Scaffold.maybeOf(ctx)?.hasDrawer == true) {
      Scaffold.of(ctx).openDrawer();
    } else {
      ShellNav.go(ShellNav.home);
    }
  }

  /// الشريط العلوي الموحّد لنقطة البيع (نسخة الهاتف):
  /// - أقصى اليمين: القائمة الجانبية + "المبيعات".
  /// - الترتيب إلى أقصى اليسار (بدون أي تكرار):
  ///   [المرتجعات وسجل الفواتير] → [عرض/إخفاء الأصناف] → [ملخص المبيعات] → [⋮ في أقصى اليسار]
  Widget _buildPosHeader({bool isRestaurant = false}) {
    final held = ref.watch(heldInvoicesProvider);
    final hasCartItems = _draft.isNotEmpty;
    final onPrimary = Theme.of(context).colorScheme.onPrimary;
    return Container(
      decoration: BoxDecoration(
        color: AppColors.primaryOf(context),
        boxShadow: [
          BoxShadow(
            color: AppColors.primaryOf(context).withValues(alpha: .16),
            blurRadius: 6,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: SafeArea(
        bottom: false,
        child: SizedBox(
          height: 48.0,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6),
            child: Row(
              children: [
                // 1) أقصى اليمين: القائمة الجانبية + بجانبها المرتجعات وسجل المبيعات بتباعد مريح
                IconButton(
                  key: const ValueKey('pos_main_menu_btn'),
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(minWidth: 34, minHeight: 34),
                  tooltip: context.tr('القائمة الجانبية'),
                  icon: Icon(Icons.menu, color: onPrimary, size: 22),
                  onPressed: () => _openMainDrawer(context),
                ),
                const SizedBox(width: 8),
                IconButton(
                  key: const ValueKey('pos_returns_history_btn'),
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(minWidth: 34, minHeight: 34),
                  tooltip: context.tr('المرتجعات وسجل فواتير المبيعات'),
                  icon: Icon(Icons.assignment_return_outlined,
                      color: onPrimary, size: 20),
                  onPressed: () => setState(() => _tabController.animateTo(1)),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    'المبيعات',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: onPrimary,
                      fontSize: 15,
                      fontWeight: FontWeight.w900,
                      height: 1.05,
                    ),
                  ),
                ),

                // 3) زر التحويل السريع بين وضع عدم عرض الأصناف ووضع عرض الأصناف (للنشاط التجاري)
                if (!isRestaurant) ...[
                  const SizedBox(width: 2),
                  Material(
                    color: onPrimary.withValues(
                      alpha: _showItemsMode ? 0.20 : 0.12,
                    ),
                    borderRadius: BorderRadius.circular(8),
                    clipBehavior: Clip.antiAlias,
                    child: InkWell(
                      key: const ValueKey('pos_toggle_show_items_btn'),
                      onTap: _toggleShowItemsMode,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 8, vertical: 5),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              _showItemsMode
                                  ? Icons.visibility_off_outlined
                                  : Icons.grid_view_rounded,
                              color: onPrimary,
                              size: 16,
                            ),
                            const SizedBox(width: 4),
                            Text(
                              _showItemsMode
                                  ? 'إخفاء الأصناف'
                                  : 'عرض الأصناف',
                              style: TextStyle(
                                color: onPrimary,
                                fontSize: 11,
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ],

                // 4) على يمين زر الثلاث نقاط مباشرة: ملخص وتقارير مبيعات نقطة البيع
                Consumer(
                  builder: (ctx, rref, _) {
                    final perms =
                        rref.watch(effectivePermissionsProvider).valueOrNull;
                    final user = rref.watch(currentUserProvider).valueOrNull;
                    final canViewSales = perms?.canViewSalesSummary ??
                        (user?.can('can_view_sales_summary') ?? false);
                    if (!canViewSales) return const SizedBox.shrink();
                    return IconButton(
                      key: const ValueKey('pos_sales_summary_btn'),
                      visualDensity: VisualDensity.compact,
                      padding: EdgeInsets.zero,
                      constraints:
                          const BoxConstraints(minWidth: 34, minHeight: 34),
                      tooltip: ctx.tr('ملخص وتقارير مبيعات نقطة البيع'),
                      icon: Icon(Icons.bar_chart_rounded,
                          color: onPrimary, size: 21),
                      onPressed: _openPosSalesSummarySheet,
                    );
                  },
                ),

                if (isRestaurant)
                  IconButton(
                    key: const ValueKey('pos_shift_close_btn'),
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints:
                        const BoxConstraints(minWidth: 34, minHeight: 34),
                    tooltip: context.tr('إقفال اليومية السريع'),
                    icon: Icon(Icons.event_available_rounded,
                        color: onPrimary, size: 21),
                    onPressed: () {
                      Sfx.tap();
                      showRestaurantShiftCloseSheet(context);
                    },
                  ),
                // 5) أقصى اليسار: قائمة الثلاث نقاط (⋮) بخيارات ثانوية غير مكررة
                Consumer(
                  builder: (ctx, rref, _) {
                    final wsMode =
                        rref.watch(workspaceModeProvider).valueOrNull ??
                            'standalone';
                    final isOwnerAsync =
                        rref.watch(isOwnerProvider).valueOrNull;
                    final isOwner =
                        (wsMode == 'member') ? false : (isOwnerAsync ?? true);
                    final rawUser = rref.watch(currentUserProvider).valueOrNull;
                    final devRole =
                        rref.watch(deviceRoleProvider).valueOrNull?.role;
                    final canManageGroup =
                        rref.watch(canManageGroupProvider).valueOrNull ?? false;
                    final rawRole = rawUser?.role ??
                        devRole ??
                        (canManageGroup && !isOwner ? UserRole.agent : null);
                    final effectiveRole = isOwner
                        ? (rawUser?.role ?? devRole ?? UserRole.admin)
                        : ((rawRole == UserRole.admin)
                            ? (canManageGroup
                                ? UserRole.agent
                                : UserRole.cashier)
                            : (rawRole ??
                                (canManageGroup
                                    ? UserRole.agent
                                    : UserRole.cashier)));
                    final googleLinked =
                        rref.watch(googleLinkedProvider).valueOrNull ?? false;
                    final stMenu =
                        rref.watch(settingsProvider).valueOrNull ?? const {};
                    final isLocalStandalone = isPureLocalStandaloneState(
                      workspaceMode: wsMode,
                      settings: stMenu,
                      googleLinked: googleLinked,
                    );
                    final effectiveWsMode = isLocalStandalone
                        ? 'standalone'
                        : ((wsMode == 'standalone' && googleLinked)
                            ? 'host'
                            : wsMode);
                    final accountingMode =
                        rref.watch(restaurantAccountingModeProvider);
                    final isAdmin = effectiveRole == UserRole.admin ||
                        effectiveRole == UserRole.agent ||
                        (isOwner &&
                            effectiveRole != UserRole.cashier &&
                            effectiveRole != UserRole.viewer);
                    bool canPerm(String p) =>
                        isAdmin || (rawUser?.can(p) ?? false);
                    final allowGroup = !isLocalStandalone &&
                        isOwner &&
                        wsMode != 'member' &&
                        effectiveRole != UserRole.agent &&
                        (googleLinked || wsMode == 'host' || wsMode == 'lan');
                    final allowBackup = wsMode != 'member' &&
                        !(rawUser != null &&
                            (effectiveRole == UserRole.cashier ||
                                effectiveRole == UserRole.dataentry ||
                                effectiveRole == UserRole.viewer ||
                                effectiveRole == UserRole.accountant)) &&
                        (effectiveWsMode == 'standalone' ||
                            isOwner ||
                            rawUser == null ||
                            effectiveRole == UserRole.admin ||
                            effectiveRole == UserRole.agent);
                    final allowTrash = canPerm('delete_tx');
                    final allowActivity = !isLocalStandalone && isAdmin;
                    const allowSettings = true;
                    final hasSystemMenu = allowGroup ||
                        allowBackup ||
                        allowTrash ||
                        allowActivity ||
                        allowSettings;
                    final canToggleAccounting = wsMode == 'standalone' ||
                        isOwner ||
                        effectiveRole == UserRole.admin;

                    return PopupMenuButton<String>(
                      key: const ValueKey('pos_more_menu_btn'),
                      tooltip: ctx.tr('خيارات إضافية'),
                      padding: EdgeInsets.zero,
                      constraints:
                          const BoxConstraints(minWidth: 34, minHeight: 34),
                      icon: Stack(
                        clipBehavior: Clip.none,
                        children: [
                          Icon(Icons.more_vert, color: onPrimary, size: 21),
                          if (held.isNotEmpty)
                            PositionedDirectional(
                              top: -3,
                              end: -3,
                              child: Container(
                                width: 8,
                                height: 8,
                                decoration: const BoxDecoration(
                                  color: Color(0xFFB45309),
                                  shape: BoxShape.circle,
                                ),
                              ),
                            ),
                        ],
                      ),
                      onSelected: (val) {
                        switch (val) {
                          case 'new_hold':
                            _quickHoldAndNewBill();
                          case 'name_hold':
                            if (hasCartItems) _promptHoldInvoice();
                          case 'held_list':
                            _showHeldSheet();
                          case 'pos_sort':
                            _openPosSortSheet();
                          case 'shortages':
                            openShortagesListSheet(context, ref);
                          case 'shortages_screen':
                            ref
                                .read(inventoryShortagesModeProvider.notifier)
                                .state = true;
                            ShellNav.go(ShellNav.inventory);
                          case 'sections_gate':
                            setState(() => _atSectionsGate = !_atSectionsGate);
                          case 'toggle_accounting':
                            ShellNav.go(ShellNav.toggleAccounting);
                          case 'users_switch':
                            openUsersSwitcherSheet(context, ref);
                          case 'group':
                            ShellNav.go(ShellNav.group);
                          case 'backup':
                            ShellNav.go(ShellNav.backup);
                          case 'trash':
                            ShellNav.go(ShellNav.trash);
                          case 'activity':
                            ShellNav.go(ShellNav.activity);
                          case 'settings':
                            ShellNav.go(ShellNav.settings);
                          case 'home':
                            ShellNav.go(ShellNav.home);
                          case 'user_guide':
                            _showPosUserGuideSheet();
                          case 'tech_support':
                            _showTechSupportSheet();
                        }
                      },
                      itemBuilder: (c) => [
                        PopupMenuItem<String>(
                          value: 'new_hold',
                          child: ListTile(
                            dense: true,
                            contentPadding: EdgeInsets.zero,
                            leading: Icon(
                              hasCartItems
                                  ? Icons.post_add_rounded
                                  : Icons.note_add_outlined,
                            ),
                            title: Text(
                              hasCartItems
                                  ? 'تعليق الفاتورة وبدء فاتورة جديدة'
                                  : 'فاتورة جديدة فارغة',
                            ),
                          ),
                        ),
                        if (hasCartItems)
                          PopupMenuItem<String>(
                            value: 'name_hold',
                            child: ListTile(
                              dense: true,
                              contentPadding: EdgeInsets.zero,
                              leading: const Icon(Icons.bookmark_add_outlined),
                              title: Text(ctx.tr('تعليق الفاتورة باسم...')),
                            ),
                          ),
                        PopupMenuItem<String>(
                          value: 'held_list',
                          child: ListTile(
                            dense: true,
                            contentPadding: EdgeInsets.zero,
                            leading:
                                const Icon(Icons.pause_circle_outline_rounded),
                            title: Text('الفواتير المعلقة (${held.length})'),
                          ),
                        ),
                        if (_showItemsMode ||
                            isRestaurant ||
                            _searchQuery.isNotEmpty)
                          PopupMenuItem<String>(
                            value: 'pos_sort',
                            child: ListTile(
                              dense: true,
                              contentPadding: EdgeInsets.zero,
                              leading: const Icon(Icons.tune_rounded),
                              title: Text(ctx.tr('ترتيب وتصفية الأصناف')),
                            ),
                          ),
                        if (!isRestaurant && _showItemsMode)
                          PopupMenuItem<String>(
                            value: 'sections_gate',
                            child: ListTile(
                              dense: true,
                              contentPadding: EdgeInsets.zero,
                              leading: const Icon(Icons.grid_view_rounded),
                              title: Text(ctx.tr('تصفح شبكة الأقسام')),
                            ),
                          ),
                        if (!isRestaurant) ...[
                          PopupMenuItem<String>(
                            value: 'shortages',
                            child: ListTile(
                              dense: true,
                              contentPadding: EdgeInsets.zero,
                              leading: const Icon(Icons.assignment_late_outlined),
                              title: Text(ctx.tr('قائمة النواقص (حفظ كصورة / PDF)')),
                            ),
                          ),
                          PopupMenuItem<String>(
                            value: 'shortages_screen',
                            child: ListTile(
                              dense: true,
                              contentPadding: EdgeInsets.zero,
                              leading: const Icon(Icons.warning_amber_rounded),
                              title: Text(ctx.tr(
                                  'قسم النواقص (الأصناف تحت حد التنبيه)')),
                            ),
                          ),
                        ],
                        const PopupMenuDivider(),
                        if (isRestaurant && canToggleAccounting)
                          PopupMenuItem<String>(
                            value: 'toggle_accounting',
                            child: ListTile(
                              dense: true,
                              contentPadding: EdgeInsets.zero,
                              leading: Icon(
                                accountingMode
                                    ? Icons.visibility_off_outlined
                                    : Icons.account_balance_wallet_outlined,
                                color: AppColors.primaryOf(c),
                              ),
                              title: Text(
                                accountingMode
                                    ? 'إخفاء وضع المحاسبة'
                                    : 'تفعيل وضع المحاسبة',
                              ),
                            ),
                          ),
                        if (rref.watch(subscriptionProvider).valueOrNull?.isSubscribed == true)
                          PopupMenuItem<String>(
                            value: 'users_switch',
                            child: ListTile(
                              dense: true,
                              contentPadding: EdgeInsets.zero,
                              leading: const Icon(
                                Icons.switch_account_outlined,
                                color: Color(0xFF0284C7),
                              ),
                              title: Text(ctx.tr('المستخدمون والورديات')),
                            ),
                          ),
                        if (hasSystemMenu) const PopupMenuDivider(),
                        if (allowGroup)
                          PopupMenuItem<String>(
                            value: 'group',
                            child: ListTile(
                              dense: true,
                              contentPadding: EdgeInsets.zero,
                              leading: const Icon(Icons.groups_outlined),
                              title: Text(ctx.tr('إدارة الأجهزة')),
                            ),
                          ),
                        if (allowBackup)
                          PopupMenuItem<String>(
                            value: 'backup',
                            child: ListTile(
                              dense: true,
                              contentPadding: EdgeInsets.zero,
                              leading: const Icon(Icons.backup_outlined),
                              title: Text(ctx.tr('النسخ الاحتياطي')),
                            ),
                          ),
                        if (allowTrash)
                          PopupMenuItem<String>(
                            value: 'trash',
                            child: ListTile(
                              dense: true,
                              contentPadding: EdgeInsets.zero,
                              leading: const Icon(Icons.delete_outline),
                              title: Text(ctx.tr('سلة المهملات')),
                            ),
                          ),
                        if (allowActivity)
                          PopupMenuItem<String>(
                            value: 'activity',
                            child: ListTile(
                              dense: true,
                              contentPadding: EdgeInsets.zero,
                              leading: const Icon(Icons.history),
                              title: Text(ctx.tr('سجل النشاط')),
                            ),
                          ),
                        if (allowSettings)
                          PopupMenuItem<String>(
                            value: 'settings',
                            child: ListTile(
                              dense: true,
                              contentPadding: EdgeInsets.zero,
                              leading: const Icon(Icons.settings_outlined),
                              title: Text(ctx.tr('الإعدادات')),
                            ),
                          ),
                        if (!isRestaurant) ...[
                          const PopupMenuDivider(),
                          PopupMenuItem<String>(
                            value: 'home',
                            child: ListTile(
                              dense: true,
                              contentPadding: EdgeInsets.zero,
                              leading: const Icon(Icons.home_outlined),
                              title: Text(ctx.tr('الرئيسية')),
                            ),
                          ),
                          PopupMenuItem<String>(
                            value: 'user_guide',
                            child: ListTile(
                              dense: true,
                              contentPadding: EdgeInsets.zero,
                              leading: const Icon(Icons.help_outline_rounded),
                              title: Text(ctx.tr('التعليمات')),
                            ),
                          ),
                          PopupMenuItem<String>(
                            value: 'tech_support',
                            child: ListTile(
                              dense: true,
                              contentPadding: EdgeInsets.zero,
                              leading: const Icon(Icons.support_agent_rounded),
                              title: Text(ctx.tr('الدعم الفني')),
                            ),
                          ),
                        ],
                      ],
                    );
                  },
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  void _openPosSalesSummarySheet() {
    Sfx.click();
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => const _PosSalesSummarySheet(),
      ),
    );
  }

  void _showPosUserGuideSheet() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      shape: RoundedRectangleBorder(borderRadius: AppRadius.sheetTop),
      builder: (ctx) => Padding(
        padding: const EdgeInsets.fromLTRB(18, 14, 18, 24),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(
                    Icons.menu_book_rounded,
                    color: AppColors.primaryOf(ctx),
                  ),
                  const SizedBox(width: 8),
                  const Expanded(
                    child: Text(
                      'التعليمات ودليل الاستخدام السريع',
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close),
                    onPressed: () => Navigator.pop(ctx),
                  ),
                ],
              ),
              const Divider(height: 16),
              _guideItem(
                ctx,
                icon: Icons.point_of_sale_rounded,
                title: 'البيع السريع ونقطة البيع (POS)',
                body:
                    'اضغط على الصنف لإضافته فوراً إلى السلة، أو استخدم ماسح الباركود والبحث الفوري. يمكنك تعليق الفاتورة الحالية وبدء فاتورة جديدة لخدمة أكثر من عميل في نفس الوقت.',
              ),
              _guideItem(
                ctx,
                icon: Icons.account_balance_wallet_outlined,
                title: 'إدارة الديون والبيع الآجل والجزئي',
                body:
                    'عند إتمام الفاتورة يمكنك اختيار (نقداً، آجل، أو جزئي) مع تحديد حساب العميل ليتم قيد المبلغ المتبقي في كشف حسابه وإصدار سند إشعار مصور عالي الدقة.',
              ),
              _guideItem(
                ctx,
                icon: Icons.cloud_done_rounded,
                title: 'العمل دون إنترنت والمزامنة السحابية',
                body:
                    'يعمل التطبيق بكفاءة كاملة دون اتصال بالإنترنت (Offline-First)، وبمجرد توفر الاتصال تتم مزامنة الفواتير والمخزون والحسابات تلقائياً بين جميع أجهزتك المرتبطة.',
              ),
              _guideItem(
                ctx,
                icon: Icons.assignment_return_outlined,
                title: 'المرتجعات وقائمة النواقص',
                body:
                    'من القائمة العلوية (⋮) يمكنك البحث برقم الفاتورة لتنفيذ مرتجع مبيعات يعيد الكمية للمخزون تلقائياً، أو استعراض وتصدير قائمة النواقص كصورة أو ملف PDF.',
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _guideItem(
    BuildContext context, {
    required IconData icon,
    required String title,
    required String body,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: AppColors.primaryOf(context).withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Icon(icon, size: 20, color: AppColors.primaryOf(context)),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: const TextStyle(
                    fontWeight: FontWeight.w800,
                    fontSize: 13.5,
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  body,
                  style: TextStyle(
                    fontSize: 12.5,
                    height: 1.55,
                    color: AppColors.text2Of(context),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  void _showTechSupportSheet() {
    const supportPhone = '+967774190040';
    const supportWa = '967774190040';
    showModalBottomSheet<void>(
      context: context,
      shape: RoundedRectangleBorder(borderRadius: AppRadius.sheetTop),
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(18, 14, 18, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(
                    Icons.support_agent_rounded,
                    color: AppColors.primaryOf(ctx),
                  ),
                  const SizedBox(width: 8),
                  const Expanded(
                    child: Text(
                      'الدعم الفني وخدمة العملاء',
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close),
                    onPressed: () => Navigator.pop(ctx),
                  ),
                ],
              ),
              const Divider(height: 16),
              Text(
                'نسعد بخدمتكم والرد على استفساراتكم الفنية على الرقم: $supportPhone',
                style: TextStyle(
                  fontSize: 13,
                  color: AppColors.text2Of(ctx),
                ),
              ),
              const SizedBox(height: 14),
              FilledButton.icon(
                style: FilledButton.styleFrom(
                  backgroundColor: const Color(0xFF16A34A),
                  foregroundColor: Colors.white,
                  minimumSize: const Size.fromHeight(46),
                ),
                onPressed: () async {
                  Navigator.pop(ctx);
                  final uri = Uri.parse('https://wa.me/$supportWa');
                  await launchUrl(uri, mode: LaunchMode.externalApplication);
                },
                icon: const Icon(Icons.chat_bubble_outline_rounded),
                label: Text(ctx.tr('مراسلة الدعم الفني عبر واتساب')),
              ),
              const SizedBox(height: 10),
              OutlinedButton.icon(
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size.fromHeight(46),
                ),
                onPressed: () async {
                  Navigator.pop(ctx);
                  final uri = Uri.parse('tel:$supportPhone');
                  await launchUrl(uri, mode: LaunchMode.externalApplication);
                },
                icon: const Icon(Icons.call_outlined),
                label: const Text('اتصال مباشر ($supportPhone)'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// حقل البحث بزوايا دائرية (12dp) وخلفية واضحة وإطار رمادي ناعم فوق الخلفية البيضاء.
  Widget _buildPillSearch() {
    final dark = Theme.of(context).brightness == Brightness.dark;
    return Container(
      height: 42,
      decoration: BoxDecoration(
        color: dark ? const Color(0xFF1E293B) : Colors.white,
        borderRadius: BorderRadius.circular(12),
        boxShadow: dark
            ? null
            : [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.04),
                  blurRadius: 8,
                  offset: const Offset(0, 2),
                ),
              ],
      ),
      child: TextField(
        controller: _searchCtrl,
        focusNode: _searchFocus,
        autofocus: isDesktopLayout(context),
        style: TextStyle(
          fontSize: 14,
          color: dark ? Colors.white : const Color(0xFF12223A),
        ),
        textAlignVertical: TextAlignVertical.center,
        decoration: InputDecoration(
          filled: true,
          fillColor: dark ? const Color(0xFF1E293B) : Colors.white,
          hintText: context.tr('ابحث عن صنف ...'),
          hintStyle: const TextStyle(color: Color(0xFF94A3B8), fontSize: 13),
          contentPadding: const EdgeInsets.symmetric(horizontal: 14),
          prefixIcon: const Icon(
            Icons.search_rounded,
            size: 20,
            color: Color(0xFF94A3B8),
          ),
          prefixIconConstraints:
              const BoxConstraints(minWidth: 40, minHeight: 40),
          border: _searchBorder(
            dark ? const Color(0xFF334155) : const Color(0xFFCBD5E1),
          ),
          enabledBorder: _searchBorder(
            dark ? const Color(0xFF334155) : const Color(0xFFCBD5E1),
          ),
          focusedBorder: _searchBorder(AppColors.primaryOf(context)),
          suffixIcon: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              IconButton(
                tooltip: context.tr('مسح الباركود'),
                icon: const Icon(
                  Icons.barcode_reader,
                  size: 19,
                  color: Color(0xFF94A3B8),
                ),
                onPressed: () async {
                  final code = await scanBarcode(context);
                  if (code != null && code.isNotEmpty) {
                    if (_handleQuickIndex(code.trim())) return;
                    _searchCtrl.text = code;
                    setState(() => _searchQuery = code.trim());
                  }
                },
              ),
              if (_searchQuery.isNotEmpty)
                IconButton(
                  icon: const Icon(
                    Icons.clear,
                    size: 19,
                    color: Color(0xFF94A3B8),
                  ),
                  onPressed: () {
                    _searchCtrl.clear();
                    setState(() => _searchQuery = '');
                  },
                ),
            ],
          ),
        ),
        onChanged: (v) => setState(() => _searchQuery = v.trim()),
        onSubmitted: _handleSearchOrQuickSubmit,
      ),
    );
  }

  OutlineInputBorder _searchBorder(Color c) => OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide(color: c, width: 1),
      );

  /// نافذة مصغرة فورية لاختيار الصنف المقصود عند مسح باركود مشترك بين أكثر من صنف.
  Future<void> _showSharedBarcodePickerDialog(
    List<({Item item, ItemUnit? unit})> candidates, {
    required String barcode,
    double quantity = 1.0,
  }) async {
    if (!mounted || candidates.isEmpty) return;
    final supportsMultiUnit =
        !_isRestaurantActivity && ref.read(supportsMultiUnitProvider);
    final picked = await showDialog<({Item item, ItemUnit? unit})>(
      context: context,
      builder: (ctx) {
        final cs = Theme.of(ctx).colorScheme;
        return AlertDialog(
          key: const ValueKey('pos_shared_barcode_picker_dialog'),
          titlePadding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
          contentPadding: const EdgeInsets.fromLTRB(12, 6, 12, 12),
          title: Row(
            children: [
              const Icon(Icons.qr_code_scanner_rounded, color: AppColors.amber),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  'باركود مشترك ($barcode) — اختر الصنف المقصود',
                  style: const TextStyle(
                    fontSize: 14.5,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
            ],
          ),
          content: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 400, maxHeight: 340),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (final cand in candidates)
                    Card(
                      key: ValueKey('shared_barcode_option_${cand.item.id}'),
                      margin: const EdgeInsets.symmetric(vertical: 4),
                      elevation: 0,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(10),
                        side: BorderSide(
                          color: cs.outlineVariant.withValues(alpha: 0.6),
                        ),
                      ),
                      child: ListTile(
                        dense: true,
                        leading: CircleAvatar(
                          radius: 17,
                          backgroundColor:
                              AppColors.primary.withValues(alpha: 0.12),
                          child: Text(
                            '#${cand.item.plu ?? cand.item.id ?? ''}',
                            style: const TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w800,
                              color: AppColors.primary,
                            ),
                          ),
                        ),
                        title: Text(
                          supportsMultiUnit && cand.unit != null
                              ? '${cand.item.name} — ${cand.unit!.name}'
                              : cand.item.name,
                          style: const TextStyle(
                            fontWeight: FontWeight.w800,
                            fontSize: 13.5,
                          ),
                        ),
                        subtitle: Text(
                          supportsMultiUnit && cand.unit != null
                              ? 'السعر: ${Fmt.money(cand.unit!.sellPrice)} • المتاح: ${Fmt.qty(cand.item.quantity)} ${cand.item.unit}'
                              : 'السعر: ${Fmt.money(cand.item.sellPrice)} • المتاح: ${Fmt.qty(cand.item.quantity)} ${cand.item.unit}',
                          style: const TextStyle(fontSize: 11.5),
                        ),
                        trailing: const Icon(
                          Icons.add_shopping_cart_rounded,
                          color: AppColors.primary,
                          size: 20,
                        ),
                        onTap: () => Navigator.of(ctx).pop(cand),
                      ),
                    ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(null),
              child: Text(ctx.tr('إلغاء')),
            ),
          ],
        );
      },
    );
    if (!mounted || picked == null) return;
    final u = supportsMultiUnit ? picked.unit : null;
    _addItem(
      picked.item,
      quantity: quantity,
      unitName: u?.name,
      unitFactor: u?.normalizedFactor ?? 1.0,
      overrideUnitPrice: u?.sellPrice,
    );
    _searchFocus.requestFocus();
    showSnack(
      context,
      'أُضيف ${Fmt.qty(quantity)} ${u?.name ?? picked.item.unit} من «${picked.item.name}» (باركود)',
      silent: true,
    );
  }

  /// (2026-09-24) **نظام الترقيم السريع (PLU) ودعم قارئ الباركود**.
  ///
  /// • يدعم مسح الباركود مباشرة (USB/Bluetooth) بالبحث المطابق للـ SKU وباركود الوحدات وإضافته فوراً للسلة.
  /// • إذا اشترك أكثر من صنف في نفس الباركود (اعتماد الفصل بعد تعارض أوفلاين)، يعرض نافذة مصغرة فورية للكاشير لاختيار الصنف المقصود.
  /// • يدعم الترقيم السريع: `7` + Enter يضيف حبة واحدة، و `7*3` أو `7×3` يضيف 3 حبات.
  /// • يدعم الأرقام العربية/الفارسية تلقائياً عبر التطبيع.
  bool _handleQuickIndex(String raw, [List<Item>? itemsList]) {
    final q = Fmt.normArabic(raw).replaceAll('×', '*').trim();
    if (q.isEmpty) return false;

    final items =
        itemsList ?? (ref.read(itemsProvider).valueOrNull ?? const <Item>[]);
    final supportsMultiUnit =
        !_isRestaurantActivity && ref.read(supportsMultiUnitProvider);

    // أولاً: فحص مطابقة باركود صنف أو باركود وحدة تعبئة
    final barcodeHits = <({Item item, ItemUnit? unit})>[];
    for (final it in items) {
      if (it.isDeleted) continue;
      final match = it.matchBarcode(q);
      if (match.matched) {
        barcodeHits.add((item: it, unit: supportsMultiUnit ? match.unit : null));
      }
    }
    if (barcodeHits.length > 1) {
      _searchCtrl.clear();
      setState(() => _searchQuery = '');
      unawaited(
        _showSharedBarcodePickerDialog(barcodeHits, barcode: raw.trim()),
      );
      return true;
    }
    if (barcodeHits.length == 1) {
      final hit = barcodeHits.first;
      final u = hit.unit;
      _addItem(
        hit.item,
        quantity: 1,
        unitName: u?.name,
        unitFactor: u?.normalizedFactor ?? 1.0,
        overrideUnitPrice: u?.sellPrice,
      );
      _searchCtrl.clear();
      setState(() => _searchQuery = '');
      _searchFocus.requestFocus();
      showSnack(
        context,
        'أُضيف 1 ${u?.name ?? hit.item.unit} من «${hit.item.name}» (باركود)',
        silent: true,
      );
      return true;
    }

    // ثانياً: مطابقة نمط الترقيم السريع PLU أو PLU*QTY
    final m = RegExp(r'^(\d+)(?:\*(\d+(?:\.\d+)?))?$').firstMatch(q);
    if (m != null) {
      final idx = int.tryParse(m.group(1)!);
      final qty = m.group(2) != null
          ? (double.tryParse(m.group(2)!) ?? 1.0)
          : 1.0;
      if (idx != null && qty > 0) {
        final pluHits = <({Item item, ItemUnit? unit})>[];
        for (final it in items) {
          if (!it.isDeleted && it.plu == idx) {
            pluHits.add((item: it, unit: null));
          }
        }
        if (pluHits.length > 1) {
          _searchCtrl.clear();
          setState(() => _searchQuery = '');
          unawaited(
            _showSharedBarcodePickerDialog(
              pluHits,
              barcode: '#$idx',
              quantity: qty,
            ),
          );
          return true;
        }
        if (pluHits.length == 1) {
          final hit = pluHits.first.item;
          _addItem(hit, quantity: qty);
          _searchCtrl.clear();
          setState(() => _searchQuery = '');
          _searchFocus.requestFocus();
          showSnack(
            context,
            'أُضيف ${Fmt.money(qty)} ${hit.unit} من «${hit.name}» (رقم $idx)',
            silent: true,
          );
          return true;
        }
      }
    }

    return false;
  }

  /// ترتيب شبكة الأصناف — شريحة سفلية صغيرة.
  void _openPosSortSheet() {
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      useSafeArea: true,
      builder: (ctx) => Container(
        decoration: BoxDecoration(
          color: AppColors.surfaceOf(ctx),
          borderRadius: AppRadius.sheetTop,
        ),
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 22),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Center(
              child: Container(
                width: 44,
                height: 4,
                decoration: BoxDecoration(
                  color: AppColors.borderOf(ctx),
                  borderRadius: BorderRadius.circular(99),
                ),
              ),
            ),
            const SizedBox(height: 14),
            Text(ctx.tr('ترتيب الأصناف'),
                style: Theme.of(ctx).textTheme.titleLarge),
            const SizedBox(height: 8),
            for (final e in <(int, String, IconData)>[
              (0, 'بالاسم', Icons.sort_by_alpha),
              (1, 'الأعلى سعراً', Icons.trending_up),
              if (!ref.read(isRestaurantActivityProvider))
                (2, 'الأكثر توفراً', Icons.inventory_2_outlined),
            ])
              ListTile(
                leading: Icon(e.$3),
                title: Text(e.$2),
                trailing: _posSort == e.$1
                    ? Icon(Icons.check_circle,
                        color: AppColors.primaryOf(ctx))
                    : null,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(AppRadius.card),
                ),
                onTap: () {
                  setState(() => _posSort = e.$1);
                  Navigator.pop(ctx);
                },
              ),
          ],
        ),
      ),
    );
  }

  /// شريط السلة السفلي الثابت (مطابق للصورة المرفقة: عدد الأصناف يميناً، الإجمالي بالوسط، وزر عرض السلة الأزرق يساراً).
  Widget _buildCartBottomBar() {
    final currencies =
        ref.watch(currenciesProvider).valueOrNull ?? kDefaultCurrencies;
    final cur = _resolveDefaultCurrency(currencies);
    _syncCurrencyDecimals(cur);
    final dark = Theme.of(context).brightness == Brightness.dark;

    return Container(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
      decoration: BoxDecoration(
        color: AppColors.surfaceOf(context),
        border: Border(
          top: BorderSide(
            color: dark ? const Color(0xFF283548) : const Color(0xFFE5EAF2),
          ),
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: .06),
            blurRadius: 16,
            offset: const Offset(0, -4),
          ),
        ],
      ),
      child: SafeArea(
        top: false,
        child: Row(
          children: [
            // جهة اليمين (في RTL): مربع فاتح لأيقونة الفاتورة + "عدد الأصناف" والعدد
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
              decoration: BoxDecoration(
                color: dark ? const Color(0xFF1E293B) : const Color(0xFFF3F6FB),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: dark ? const Color(0xFF334155) : const Color(0xFFE2E8F0),
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.receipt_long_outlined,
                    size: 19,
                    color: AppColors.primaryOf(context),
                  ),
                  const SizedBox(width: 6),
                  Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      Text(
                        'عدد الأصناف',
                        style: TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w600,
                          color: AppColors.text3Of(context),
                        ),
                      ),
                      Text(
                        '$_itemCount',
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w900,
                          color: AppColors.textOf(context),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),

            // المنتصف: "الإجمالي" وقيمة المبلغ + زر حذف السلة بجانب الإجمالي
            Expanded(
              child: Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  Expanded(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        Text(
                          'الإجمالي',
                          style: TextStyle(
                            fontSize: 10.5,
                            fontWeight: FontWeight.w600,
                            color: AppColors.text3Of(context),
                          ),
                        ),
                        const SizedBox(height: 1),
                        FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Text(
                            '${Fmt.money(_netTotal)} ${cur.symbol}',
                            style: TextStyle(
                              fontSize: 14.5,
                              fontWeight: FontWeight.w900,
                              color: AppColors.textOf(context),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (_draft.isNotEmpty) ...[
                    const SizedBox(width: 4),
                    Tooltip(
                      message: 'حذف وإفراغ السلة',
                      child: Material(
                        color: AppColors.dangerOf(context).withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(9),
                        clipBehavior: Clip.antiAlias,
                        child: InkWell(
                          onTap: _clearCart,
                          child: Padding(
                            padding: const EdgeInsets.all(6),
                            child: Icon(
                              Icons.delete_outline_rounded,
                              size: 19,
                              color: AppColors.dangerOf(context),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: 6),
            Container(
              width: 1,
              height: 30,
              color: dark ? const Color(0xFF334155) : const Color(0xFFE2E8F0),
            ),
            const SizedBox(width: 6),

            // جهة اليسار (في RTL): زر أزرق بارز "عرض السلة (0)" مع أيقونة عربة التسوق
            SizedBox(
              height: 42,
              child: FilledButton.icon(
                onPressed: _openCheckoutSheet,
                icon: const Icon(Icons.shopping_cart_outlined, size: 17),
                label: Text(
                  'عرض السلة ($_itemCount)',
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w800,
                  ),
                ),
                style: FilledButton.styleFrom(
                  backgroundColor: const Color(0xFF0D6EFD),
                  foregroundColor: Colors.white,
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// درج الدفع المنزلق (Slide-to-Pay): قائمة الأصناف تبقى ملء الشاشة،
  /// وكل الإدخال المالي في درج سفلي موسع — لا تغطية من لوحة المفاتيح.
  void _openCheckoutSheet() {
    ref.read(repoProvider).effectivePermissions().then((p) {
      if (mounted && p.canDiscount != _canDiscount) {
        setState(() => _canDiscount = p.canDiscount);
      }
    });
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Theme.of(context).colorScheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) {
        final kb = MediaQuery.viewInsetsOf(ctx).bottom;
        final bottomSysPad = MediaQuery.of(ctx).viewPadding.bottom;
        final h = MediaQuery.sizeOf(ctx).height;
        final maxH = (h - kb - 20).clamp(260.0, h * 0.78);
        return SafeArea(
          bottom: true,
          child: Padding(
            padding: EdgeInsets.only(bottom: kb + bottomSysPad),
            child: ConstrainedBox(
              constraints: BoxConstraints(maxHeight: maxH),
              child: StatefulBuilder(
                builder: (context, setSheetState) {
                  final accounts =
                      ref.watch(allAccountsProvider).valueOrNull ?? [];
                  final currencies =
                      ref.watch(currenciesProvider).valueOrNull ??
                          kDefaultCurrencies;
                  final cur = _resolveDefaultCurrency(currencies);
                  _syncCurrencyDecimals(cur);
                  final customers = accounts
                      .where(
                        (a) =>
                            a.kind == AccountKind.customer ||
                            a.kind == AccountKind.general,
                      )
                      .toList();
                  final selectedAccount = customers
                      .where((c) => c.id == _selectedCustomerId)
                      .firstOrNull;
                  final isGenericCashCustomer = selectedAccount != null &&
                      (selectedAccount.name.trim() == 'عميل نقدي' ||
                          selectedAccount.name.trim() == 'عميل نقدي عام');
                  final needsAccount = _payment == _PosPayment.credit ||
                      _payment == _PosPayment.partial;
                  final accountMissing = needsAccount &&
                      (_selectedCustomerId == null || isGenericCashCustomer);
                  final accountSuspended = needsAccount &&
                      selectedAccount != null &&
                      selectedAccount.kind != AccountKind.supplier &&
                      selectedAccount.isSuspended;
                  final isOwnerNow =
                      ref.watch(isOwnerProvider).valueOrNull ?? false;
                  final paidNow = _payment == _PosPayment.partial
                      ? (Fmt.parseAmount(
                              ThousandsFormatter.strip(_paidCtrl.text)) ??
                          0.0)
                      : ((_payment == _PosPayment.cash ||
                              _payment == _PosPayment.electronic)
                          ? _netTotal
                          : 0.0);
                  final remainingNow =
                      (_netTotal - paidNow).clamp(0.0, double.infinity);
                  final minStep = cur.decimal <= 0
                      ? 1.0
                      : (1.0 / math.pow(10, cur.decimal));
                  final partialInvalid = _payment == _PosPayment.partial &&
                      (_netTotal <= minStep ||
                          paidNow < minStep ||
                          paidNow > (_netTotal - minStep) ||
                          paidNow >= _netTotal);

                  final heldCount = ref.watch(heldInvoicesProvider).length;

                  return Padding(
                    padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                      Row(
                        children: [
                          const Expanded(
                            child: Text(
                              'إتمام الفاتورة 🛒',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 15,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                          IconButton(
                            visualDensity: VisualDensity.compact,
                            icon: const Icon(Icons.close, size: 20),
                            onPressed: () => Navigator.pop(context),
                          ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: [
                          // زر فاتورة جديدة (+): يعلّق الفاتورة الحالية تلقائياً ويفتح سلة جديدة فارغة
                          FilledButton.tonalIcon(
                            style: FilledButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 9,
                                vertical: 5,
                              ),
                              textStyle: const TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                            onPressed: () {
                              _quickHoldAndNewBill();
                              setSheetState(() {});
                              setState(() {});
                              if (_draft.isEmpty && Navigator.canPop(ctx)) {
                                Navigator.pop(ctx);
                              }
                            },
                            icon: const Icon(Icons.add_circle_outline_rounded, size: 15),
                            label: Text(context.tr('فاتورة جديدة (+)')),
                          ),
                          // زر / شارة الفواتير المعلقة ⏸️ المعلقة (X)
                          OutlinedButton.icon(
                            style: OutlinedButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 9,
                                vertical: 5,
                              ),
                              textStyle: const TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                            onPressed: () {
                              Navigator.pop(ctx);
                              _showHeldSheet();
                            },
                            icon: const Icon(Icons.pause_circle_outline_rounded, size: 15),
                            label: Text('⏸️ المعلقة ($heldCount)'),
                          ),
                        ],
                      ),
                      const Divider(height: 8),
                      Flexible(
                        child: SingleChildScrollView(
                          keyboardDismissBehavior:
                              ScrollViewKeyboardDismissBehavior.onDrag,
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              // قائمة أصناف السلة — الكمية قابلة للنقر لإدخال مباشر.
                              for (var i = 0; i < _draft.allEntries.length; i++) ...[
                                Builder(
                                  builder: (rowCtx) {
                                    final entry = _draft.allEntries[i];
                                    return Column(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Row(
                                          children: [
                                            Expanded(
                                              child: GestureDetector(
                                                behavior: HitTestBehavior.opaque,
                                                onLongPress: !_isRestaurantActivity &&
                                                        PosItemTile.hasDisplayableImage(entry.item)
                                                    ? () {
                                                        HapticFeedback.mediumImpact();
                                                        showPosItemImagePreviewDialog(
                                                          context,
                                                          item: entry.item,
                                                        );
                                                      }
                                                    : null,
                                                child: Column(
                                                  crossAxisAlignment: CrossAxisAlignment.start,
                                                  children: [
                                                    Text(
                                                      entry.item.name,
                                                      overflow: TextOverflow.ellipsis,
                                                      style: const TextStyle(
                                                        fontWeight: FontWeight.w600,
                                                      ),
                                                    ),
                                                    if (_isRestaurantActivity &&
                                                        entry.note.trim().isNotEmpty)
                                                      Padding(
                                                        padding: const EdgeInsets.only(top: 1),
                                                        child: Text(
                                                          'ملاحظة: ${entry.note.trim()}',
                                                          maxLines: 2,
                                                          overflow: TextOverflow.ellipsis,
                                                          style: TextStyle(
                                                            fontSize: 11.5,
                                                            fontWeight: FontWeight.w700,
                                                            color: AppColors.primaryOf(context),
                                                          ),
                                                        ),
                                                      ),
                                                    if (_isRestaurantActivity)
                                                      Text(
                                                        'الكمية الحالية: ${Fmt.money(entry.quantity)}',
                                                        style: TextStyle(
                                                          fontSize: 12,
                                                          fontWeight: FontWeight.w600,
                                                          color: AppColors.primaryOf(context),
                                                        ),
                                                      ),
                                                    InkWell(
                                                      onTap: () async {
                                                        await _editUnitPrice(i, entry);
                                                        setSheetState(() {});
                                                        setState(() {});
                                                      },
                                                      borderRadius: BorderRadius.circular(4),
                                                      child: Padding(
                                                        padding: const EdgeInsets.symmetric(vertical: 2),
                                                        child: Row(
                                                          mainAxisSize: MainAxisSize.min,
                                                          children: [
                                                            Text(
                                                              _isRestaurantActivity
                                                                  ? '${Fmt.money(entry.unitPrice)} ${cur.symbol}'
                                                                  : '${Fmt.money(entry.unitPrice)} ${cur.symbol} / ${entry.resolvedUnitName}',
                                                              style: TextStyle(
                                                                fontSize: 12,
                                                                color: AppColors.text2Of(context),
                                                              ),
                                                            ),
                                                            const SizedBox(width: 4),
                                                            Icon(
                                                              Icons.edit_outlined,
                                                              size: 13,
                                                              color: AppColors.text2Of(context).withValues(alpha: 0.7),
                                                            ),
                                                          ],
                                                        ),
                                                      ),
                                                    ),
                                                    _buildCartEntryUnitSelector(
                                                      i,
                                                      entry,
                                                      cur,
                                                      onUpdated: () => setSheetState(() {}),
                                                    ),
                                                  ],
                                                ),
                                              ),
                                            ),
                                            if (_isRestaurantActivity)
                                              IconButton(
                                                tooltip: rowCtx.tr('ملاحظة المطبخ'),
                                                visualDensity: VisualDensity.compact,
                                                padding: EdgeInsets.zero,
                                                constraints: const BoxConstraints(
                                                  minWidth: 28,
                                                  minHeight: 28,
                                                ),
                                                icon: Icon(
                                                  Icons.edit_note_rounded,
                                                  size: 19,
                                                  color: entry.note.trim().isNotEmpty
                                                      ? AppColors.primaryOf(context)
                                                      : AppColors.text2Of(context),
                                                ),
                                                onPressed: () => _editCartLineNote(
                                                  i,
                                                  entry,
                                                  onUpdated: () => setSheetState(() {}),
                                                ),
                                              ),
                                            Row(
                                              mainAxisSize: MainAxisSize.min,
                                              children: [
                                                IconButton(
                                                  icon: const Icon(
                                                    Icons.remove_circle_outline,
                                                    size: 20,
                                                  ),
                                                  onPressed: () {
                                                    final q = entry.quantity - 1;
                                                    _cartCtl.setEntryQuantity(i, q,
                                                        allowNegative: _canSellUnrestricted);
                                                    setSheetState(() {});
                                                    setState(() {});
                                                  },
                                                ),
                                                // نقرة على الكمية = لوحة إدخال رقمي سريعة.
                                                InkWell(
                                                  onTap: () async {
                                                    await _editQuantity(i, entry);
                                                    setSheetState(() {});
                                                    setState(() {});
                                                  },
                                                  borderRadius: BorderRadius.circular(8),
                                                  child: Container(
                                                    padding: const EdgeInsets.symmetric(
                                                        horizontal: 10, vertical: 4),
                                                    decoration: BoxDecoration(
                                                      border: Border.all(
                                                          color: AppColors.primaryOf(context)
                                                              .withValues(alpha: .4)),
                                                      borderRadius: BorderRadius.circular(8),
                                                    ),
                                                    child: Text(
                                                      Fmt.money(entry.quantity),
                                                      style: const TextStyle(
                                                        fontWeight: FontWeight.bold,
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                                IconButton(
                                                  icon: const Icon(
                                                    Icons.add_circle_outline,
                                                    size: 20,
                                                  ),
                                                  onPressed: () {
                                                    final availQty =
                                                        _availableQtyForItem(
                                                            entry.item);
                                                    final ok = _cartCtl.setEntryQuantity(
                                                        i, entry.quantity + 1,
                                                        allowNegative: _canSellUnrestricted,
                                                        availableQuantity: availQty);
                                                    if (!ok) {
                                                      Sfx.reject();
                                                      showSnack(
                                                        context,
                                                        'الكمية المتاحة: ${Fmt.qty(availQty)} ${entry.item.unit} فقط',
                                                        error: true,
                                                      );
                                                      return;
                                                    }
                                                    setSheetState(() {});
                                                    setState(() {});
                                                  },
                                                ),
                                              ],
                                            ),
                                            SizedBox(
                                              width: 75,
                                              child: Text(
                                                '${Fmt.money(entry.total)} ${cur.symbol}',
                                                textAlign: TextAlign.end,
                                                overflow: TextOverflow.ellipsis,
                                                style: const TextStyle(
                                                  fontWeight: FontWeight.w700,
                                                ),
                                              ),
                                            ),
                                          ],
                                        ),
                                        const Divider(height: 12),
                                      ],
                                    );
                                  },
                                ),
                              ],

                    const SizedBox(height: 10),

                    if (_isRestaurantActivity) ...[
                      _buildOrderTypeSelector(
                        onChanged: () => setSheetState(() {}),
                      ),
                      if (_draft.orderType == 'delivery') ...[
                        const SizedBox(height: 8),
                        _buildDeliveryMetaRow(),
                      ],
                      const SizedBox(height: 10),
                    ],
                    // طريقة الدفع أولاً — تحدد هل نحتاج حساب عميل أو قناة دفع إلكتروني.
                    _buildCompactPaymentSelector(
                      onChanged: () => setSheetState(() {}),
                    ),

                    // عند اختيار «نقداً» أو «الدفع الإلكتروني»: حقل مدمج لاسم العميل مع مسح سريع
                    if (_payment == _PosPayment.cash ||
                        _payment == _PosPayment.electronic) ...[
                      const SizedBox(height: 10),
                      TextField(
                        controller: _cashCustomerNameCtrl,
                        textInputAction: TextInputAction.done,
                        onTap: () {
                          if (_cashCustomerNameCtrl.text.trim() == 'عميل نقدي') {
                            _cashCustomerNameCtrl.selection = TextSelection(
                              baseOffset: 0,
                              extentOffset: _cashCustomerNameCtrl.text.length,
                            );
                          }
                        },
                        decoration: InputDecoration(
                          isDense: true,
                          labelText: _payment == _PosPayment.electronic
                              ? 'اسم العميل (${_draft.electronicProvider})'
                              : 'اسم العميل (نقداً)',
                          hintText: context.tr('عميل نقدي'),
                          prefixIcon: const Icon(
                            Icons.person_outline_rounded,
                            size: 20,
                          ),
                          suffixIcon: _cashCustomerNameCtrl.text.isNotEmpty
                              ? IconButton(
                                  visualDensity: VisualDensity.compact,
                                  tooltip: context.tr('مسح الاسم'),
                                  icon: const Icon(Icons.close_rounded, size: 18),
                                  onPressed: () {
                                    _cashCustomerNameCtrl.clear();
                                    _cartCtl.setCashCustomerName('');
                                    setSheetState(() {});
                                    setState(() {});
                                  },
                                )
                              : null,
                        ),
                        onChanged: (val) {
                          _cartCtl.setCashCustomerName(val);
                          setSheetState(() {});
                          setState(() {});
                        },
                      ),
                    ],

                    // اختيار العميل — يظهر فقط عند تحديد العملية آجل أو جزئي،
                    // ويتوهج بالأحمر إذا لم يُحدَّد حساب عميل.
                    if (needsAccount) ...[
                      const SizedBox(height: 12),
                      Container(
                        decoration: accountMissing
                            ? BoxDecoration(
                                border: Border.all(
                                    color: AppColors.dangerOf(context),
                                    width: 2),
                                borderRadius: BorderRadius.circular(10),
                              )
                            : null,
                        padding:
                            accountMissing ? const EdgeInsets.all(6) : null,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            if (accountMissing)
                              Padding(
                                padding: const EdgeInsets.only(bottom: 6),
                                child: Text(
                                  'يجب اختيار أو تسجيل حساب عميل لتسجيل المديونية/المتبقي الآجل',
                                  style: TextStyle(
                                    color: AppColors.dangerOf(context),
                                    fontWeight: FontWeight.w700,
                                    fontSize: 12.5,
                                  ),
                                ),
                              ),
                            // آخر 3 مدينين — اختيار بنقرة واحدة في وضع الآجل.
                            FutureBuilder<List<Account>>(
                              future: _recentDebtors(customers),
                              builder: (c, snap) {
                                final recents = snap.data ?? const <Account>[];
                                if (recents.isEmpty) {
                                  return const SizedBox.shrink();
                                }
                                return Padding(
                                  padding: const EdgeInsets.only(bottom: 8),
                                  child: SizedBox(
                                    height: 38,
                                    child: ListView(
                                      scrollDirection: Axis.horizontal,
                                      children: [
                                        for (final a in recents)
                                          Padding(
                                            padding: const EdgeInsets.only(
                                                left: 6),
                                            child: ChoiceChip(
                                              label: Text(a.name,
                                                  overflow:
                                                      TextOverflow.ellipsis),
                                              selected:
                                                  _selectedCustomerId == a.id,
                                              onSelected: (_) {
                                                _cartCtl.setCustomer(a.id);
                                                setSheetState(() {});
                                                setState(() {});
                                              },
                                            ),
                                          ),
                                      ],
                                    ),
                                  ),
                                );
                              },
                            ),
                            DropdownButtonFormField<int?>(
                              initialValue: _selectedCustomerId,
                              decoration: InputDecoration(
                                isDense: true,
                                labelText: context.tr('العميل'),
                                prefixIcon: const Icon(Icons.person_outline),
                              ),
                              items: [
                                DropdownMenuItem<int?>(
                                  value: null,
                                  child: Text(context.tr('بيع نقدي')),
                                ),
                                for (final c in customers)
                                  DropdownMenuItem<int?>(
                                    value: c.id,
                                    child: Text(
                                      c.name,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                              ],
                              onChanged: (val) {
                                _cartCtl.setCustomer(val);
                                setSheetState(() {});
                                setState(() {});
                              },
                            ),
                          ],
                        ),
                      ),
                    ],

                    // تحذير إيقاف البيع الآجل المؤقت — يمنع البيع الآجل/الجزئي مع إمكانية طلب التفعيل.
                    if (accountSuspended)
                      Container(
                        margin: const EdgeInsets.only(top: 10),
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: AppColors.dangerOf(context)
                              .withValues(alpha: .10),
                          border:
                              Border.all(color: AppColors.dangerOf(context)),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Row(
                              children: [
                                Icon(Icons.block_rounded,
                                    size: 18,
                                    color: AppColors.dangerOf(context)),
                                const SizedBox(width: 6),
                                Expanded(
                                  child: Text(
                                    'البيع الآجل موقوف مؤقتاً لهذا العميل',
                                    style: TextStyle(
                                      color: AppColors.dangerOf(context),
                                      fontWeight: FontWeight.w800,
                                      fontSize: 12.5,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            if (selectedAccount.suspendedReason.trim().isNotEmpty) ...[
                              const SizedBox(height: 4),
                              Text(
                                'السبب: ${selectedAccount.suspendedReason.trim()}',
                                style: TextStyle(
                                  color: AppColors.dangerOf(context),
                                  fontSize: 11.5,
                                ),
                              ),
                            ],
                            const SizedBox(height: 6),
                            Row(
                              children: [
                                if (!isOwnerNow)
                                  Expanded(
                                    child: OutlinedButton.icon(
                                      style: OutlinedButton.styleFrom(
                                        visualDensity: VisualDensity.compact,
                                        foregroundColor:
                                            AppColors.dangerOf(context),
                                      ),
                                      onPressed: () async {
                                        try {
                                          await ref
                                              .read(repoProvider)
                                              .requestCreditReactivation(
                                                selectedAccount.id!,
                                              );
                                          if (ctx.mounted) {
                                            showSnack(
                                              ctx,
                                              'تم إرسال طلب إعادة التفعيل لمدير المنشأة ✅',
                                            );
                                          }
                                        } catch (e) {
                                          if (ctx.mounted) {
                                            showSnack(ctx, '$e', error: true);
                                          }
                                        }
                                      },
                                      icon: const Icon(
                                        Icons.notifications_active_outlined,
                                        size: 16,
                                      ),
                                      label: Text(
                                        context.tr('طلب تفعيل من المدير'),
                                        style: const TextStyle(fontSize: 11.5),
                                      ),
                                    ),
                                  )
                                else
                                  Expanded(
                                    child: OutlinedButton.icon(
                                      style: OutlinedButton.styleFrom(
                                        visualDensity: VisualDensity.compact,
                                      ),
                                      onPressed: () async {
                                        await ref
                                            .read(repoProvider)
                                            .setAccountCreditSuspended(
                                              selectedAccount.id!,
                                              suspended: false,
                                            );
                                        bump(ref);
                                        setSheetState(() {});
                                      },
                                      icon: const Icon(
                                        Icons.lock_open_rounded,
                                        size: 16,
                                      ),
                                      label: Text(
                                        context.tr('إعادة تفعيل الآجل'),
                                        style: const TextStyle(fontSize: 11.5),
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                          ],
                        ),
                      ),

                    // تحذير تجاوز حد الائتمان — قبل السماح بالتأكيد.
                    if (needsAccount && _selectedCustomerId != null)
                      FutureBuilder<_CreditCheck?>(
                        future: _checkCreditLimit(),
                        builder: (c, snap) {
                          final chk = snap.data;
                          if (chk == null || !chk.exceeded) {
                            return const SizedBox.shrink();
                          }
                          return Container(
                            margin: const EdgeInsets.only(top: 10),
                            padding: const EdgeInsets.all(10),
                            decoration: BoxDecoration(
                              color: AppColors.dangerOf(context)
                                  .withValues(alpha: .1),
                              border: Border.all(
                                  color: AppColors.dangerOf(context)),
                              borderRadius: BorderRadius.circular(10),
                            ),
                            child: Text(
                              '🚨 هذه الفاتورة تتجاوز حد الائتمان للعميل!\n'
                              'الحد: ${Fmt.money(chk.limit)} ${cur.symbol} — '
                              'الدين الحالي: ${Fmt.money(chk.currentDebt)} ${cur.symbol}\n'
                              'المتبقي من الحد: ${Fmt.money(chk.remaining)} ${cur.symbol}',
                              style: TextStyle(
                                color: AppColors.dangerOf(context),
                                fontWeight: FontWeight.w700,
                                fontSize: 12.5,
                                height: 1.6,
                              ),
                            ),
                          );
                        },
                      ),

                    if (_payment == _PosPayment.partial) ...[
                      const SizedBox(height: 12),
                      TextFormField(
                        controller: _paidCtrl,
                        autovalidateMode: AutovalidateMode.always,
                        keyboardType: const TextInputType.numberWithOptions(
                            decimal: true),
                        inputFormatters: const [ThousandsFormatter()],
                        validator: (val) {
                          final raw = ThousandsFormatter.strip(val ?? '').trim();
                          final p = Fmt.parseAmount(raw);
                          final minLabel = Fmt.money(minStep, cur.decimal);
                          final maxVal = (_netTotal - minStep).clamp(minStep, double.infinity);
                          if (p == null || !p.isFinite) {
                            return 'أدخل المبلغ المدفوع مقدماً (من $minLabel إلى ${Fmt.money(maxVal, cur.decimal)})';
                          }
                          if (p < 0) {
                            return 'لا يُسمح بإدخال مبلغ مدفوع بالسالب';
                          }
                          if (p < minStep) {
                            return 'المبلغ المدفوع يجب أن يكون $minLabel على الأقل (أو اختر آجل كامل)';
                          }
                          if (p > (_netTotal - minStep) || p >= _netTotal) {
                            return 'المبلغ المدفوع يجب أن يكون أقل من الصافي (${Fmt.money(maxVal, cur.decimal)}) — أو اختر نقداً';
                          }
                          return null;
                        },
                        decoration: InputDecoration(
                          labelText: context.tr('المبلغ المدفوع مقدماً'),
                          prefixIcon: const Icon(Icons.payments_outlined),
                          isDense: true,
                          // أزرار الأصفار السريعة داخل الحقل.
                          suffixIcon: _ZeroButtons(controller: _paidCtrl,
                              onChanged: () {
                            _cartCtl.setPaid(_paidCtrl.text);
                            setSheetState(() {});
                            setState(() {});
                          }),
                        ),
                        onChanged: (v) {
                          _cartCtl.setPaid(v);
                          setSheetState(() {});
                          setState(() {});
                        },
                      ),
                      AmountWords(controller: _paidCtrl),
                    ],

                    const SizedBox(height: 12),

                    // الخصم المزدوج: نسبة % أو مبلغ مقطوع — صلاحية الخصم مع تخطي المشرف (Supervisor Override)
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(
                          child: InkWell(
                            borderRadius: BorderRadius.circular(12),
                            onTap: _hasDiscountPermission
                                ? null
                                : () => _promptSupervisorOverride(setSheetState),
                            child: IgnorePointer(
                              ignoring: !_hasDiscountPermission,
                              child: TextField(
                                controller: _discountCtrl,
                                enabled: _hasDiscountPermission,
                                keyboardType:
                                    const TextInputType.numberWithOptions(
                                        decimal: true),
                                inputFormatters: _draft.discountIsPercent
                                    ? null
                                    : const [ThousandsFormatter()],
                                decoration: InputDecoration(
                                  labelText: _draft.discountIsPercent
                                      ? 'نسبة الخصم %'
                                      : 'مبلغ الخصم',
                                  prefixIcon:
                                      const Icon(Icons.discount_outlined),
                                  suffixIcon: !_hasDiscountPermission
                                      ? Tooltip(
                                          message:
                                              'طلب إذن المشرف لتطبيق الخصم',
                                          child: IconButton(
                                            icon: const Icon(
                                              Icons.lock_outline_rounded,
                                              color: Colors.amber,
                                            ),
                                            onPressed: () =>
                                                _promptSupervisorOverride(
                                                    setSheetState),
                                          ),
                                        )
                                      : (_supervisorOverride
                                          ? const Icon(Icons.verified,
                                              color: Colors.green)
                                          : null),
                                  helperText: !_hasDiscountPermission
                                      ? 'الخصم مقفل — انقر لطلب إذن المشرف برمز PIN'
                                      : (_supervisorOverride
                                          ? 'معتمد من المشرف ✅'
                                          : null),
                                  helperStyle: !_hasDiscountPermission
                                      ? const TextStyle(
                                          color: Colors.amber, fontSize: 11)
                                      : const TextStyle(
                                          color: Colors.green, fontSize: 11),
                                  isDense: true,
                                  filled: !_hasDiscountPermission,
                                  fillColor: !_hasDiscountPermission
                                      ? (Theme.of(context).brightness ==
                                              Brightness.dark
                                          ? Colors.white10
                                          : Colors.black.withValues(alpha: .04))
                                      : null,
                                ),
                                onChanged: (v) {
                                  _cartCtl.setDiscount(v);
                                  setSheetState(() {});
                                  setState(() {});
                                },
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Opacity(
                          opacity: _hasDiscountPermission ? 1.0 : 0.5,
                          child: IgnorePointer(
                            ignoring: !_hasDiscountPermission,
                            child: SegmentedButton<bool>(
                              style: const ButtonStyle(
                                visualDensity: VisualDensity.compact,
                              ),
                              segments: [
                                ButtonSegment(value: false, label: Text(context.tr('مبلغ'))),
                                const ButtonSegment(value: true, label: Text('٪')),
                              ],
                              selected: {_draft.discountIsPercent},
                              onSelectionChanged: (set) {
                                _cartCtl.setDiscountIsPercent(set.first);
                                setSheetState(() {});
                                setState(() {});
                              },
                            ),
                          ),
                        ),
                      ],
                    ),

                    const SizedBox(height: 10),
                  ],
                ),
              ),
            ),
            // الملخص المالي وزر التأكيد مثبتان أسفل النافذة وفوق الكيبورد دائماً
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: AppColors.primarySoftOf(context),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(context.tr('المجموع الفرعي:'),
                          style: const TextStyle(fontSize: 12.5)),
                      Text('${Fmt.money(_subtotal)} ${cur.symbol}',
                          style: const TextStyle(fontSize: 12.5)),
                    ],
                  ),
                  if (_discount > 0) ...[
                    const SizedBox(height: 2),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(
                          _draft.discountIsPercent
                              ? 'الخصم (${_draft.discountText.trim()}٪):'
                              : 'الخصم:',
                          style: const TextStyle(
                              color: AppColors.red, fontSize: 12.5),
                        ),
                        Text(
                          '-${Fmt.money(_discount)} ${cur.symbol}',
                          style: const TextStyle(
                              color: AppColors.red, fontSize: 12.5),
                        ),
                      ],
                    ),
                  ],
                  if (_effectiveDeliveryFee > 0) ...[
                    const SizedBox(height: 2),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(
                          'شامل رسوم توصيل:',
                          style: TextStyle(
                            fontSize: 12,
                            color: AppColors.text2Of(context),
                          ),
                        ),
                        Text(
                          '${Fmt.money(_effectiveDeliveryFee, cur.decimal)} ${cur.symbol}',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: AppColors.text2Of(context),
                          ),
                        ),
                      ],
                    ),
                  ],
                  const Divider(height: 8),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      const Text(
                        'الصافي الإجمالي:',
                        style: TextStyle(
                          fontWeight: FontWeight.bold,
                          fontSize: 15,
                        ),
                      ),
                      Text(
                        '${Fmt.money(_netTotal)} ${cur.symbol}',
                        style: TextStyle(
                          fontWeight: FontWeight.w900,
                          fontSize: 17,
                          color: AppColors.primaryOf(context),
                        ),
                      ),
                    ],
                  ),
                  if (_payment == _PosPayment.partial) ...[
                    const Divider(height: 8),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        const Text(
                          'المبلغ المدفوع مقدماً:',
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w700,
                            color: AppColors.green,
                          ),
                        ),
                        Text(
                          '${Fmt.money(paidNow, cur.decimal)} ${cur.symbol}',
                          style: const TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w800,
                            color: AppColors.green,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 2),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        const Text(
                          'المبلغ المتبقي (آجل):',
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w700,
                            color: AppColors.red,
                          ),
                        ),
                        Text(
                          '${Fmt.money(remainingNow, cur.decimal)} ${cur.symbol}',
                          style: const TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w800,
                            color: AppColors.red,
                          ),
                        ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 8),
            // زر تأكيد عريض مع قفل فوري ضد النقر المزدوج وحظر عند غياب العميل أو عدم صحة الدفعة الجزئية.
            SizedBox(
              width: double.infinity,
              height: 46,
              child: FilledButton.icon(
                onPressed: (_saving ||
                        accountMissing ||
                        accountSuspended ||
                        partialInvalid)
                    ? null
                    : () => _executeSale(ctx),
                icon: _saving
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: Colors.white,
                        ),
                      )
                    : const Icon(Icons.check_circle_outline, size: 20),
                label: Text(
                  _saving ? 'جارٍ الحفظ…' : 'تأكيد وإصدار الفاتورة',
                  style: const TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
            ),
          ],
        ),
      );
    },
  ),
),
),
);
      },
    );
  }

  /// أحدث 3 عملاء لهم مبيعات آجلة — للاختيار بنقرة واحدة بدون مسح جدول العمليات كاملاً.
  Future<List<Account>> _recentDebtors(List<Account> customers) async {
    try {
      final repo = ref.read(repoProvider);
      final ids = await repo.recentDebtorAccountIds(limit: 3);
      final out = <Account>[];
      for (final id in ids) {
        final a = customers.where((c) => c.id == id).firstOrNull;
        if (a != null) out.add(a);
        if (out.length >= 3) break;
      }
      return out;
    } catch (_) {
      return const [];
    }
  }

  /// فحص حد الائتمان للعميل المحدد مقابل صافي الفاتورة الحالية.
  Future<_CreditCheck?> _checkCreditLimit() async {
    final id = _selectedCustomerId;
    if (id == null) return null;
    try {
      final repo = ref.read(repoProvider);
      final acc = await repo.account(id);
      if (acc == null || acc.creditLimit == null || acc.creditLimit! <= 0) {
        return null;
      }
      final curs = await repo.currencies();
      final posCur = _resolveDefaultCurrency(curs);
      final baseRates = <String, double>{
        for (final c in kDefaultCurrencies)
          c.code.trim().toUpperCase():
              (c.rate.isFinite && c.rate > 0) ? c.rate : 1.0,
        for (final c in curs)
          c.code.trim().toUpperCase():
              (c.rate.isFinite && c.rate > 0) ? c.rate : 1.0,
      };
      final balance = await repo.balanceOf(acc);
      // الرصيد الموجب = دين على العميل. الجزئي يضيف المتبقي فقط، مع توحيد العملة.
      final debt = balance > 0 ? balance : 0.0;
      var addedInPosCur = _netTotal;
      if (_payment == _PosPayment.partial) {
        final paid =
            Fmt.parseAmount(ThousandsFormatter.strip(_paidCtrl.text)) ?? 0.0;
        addedInPosCur = (_netTotal - paid).clamp(0.0, double.infinity);
      }
      final accCurCode = acc.currency.trim().toUpperCase();
      final posCurCode = posCur.code.trim().toUpperCase();
      final added = (accCurCode.isNotEmpty &&
              posCurCode.isNotEmpty &&
              accCurCode != posCurCode)
          ? CurrencyMath.convertWithBaseRate(
              addedInPosCur,
              fromCurrency: posCurCode,
              toCurrency: accCurCode,
              baseRates: baseRates,
            )
          : addedInPosCur;
      final limit = acc.creditLimit!;
      return _CreditCheck(
        limit: limit,
        currentDebt: debt,
        exceeded: debt + added > limit,
        remaining: (limit - debt).clamp(0.0, double.infinity),
      );
    } catch (_) {
      return null;
    }
  }

  /// ينفّذ البيع. [sheetCtx] سياق درج الدفع ليُغلق بعد النجاح —
  /// null عند التنفيذ المباشر (اختصارات سطح المكتب F1/F2) بلا درج.
  Future<void> _executeSale(BuildContext? sheetCtx) async {
    if (_draft.isEmpty || _saving) return;

    final repo = ref.read(repoProvider);
    await (_posSelectorsFuture ??= _loadPosErpSelectors());
    _selectedWarehouseId ??= await repo.defaultWarehouseId();
    if (_discount > 0 && !_hasDiscountPermission) {
      _cartCtl.setDiscount('');
      _discountCtrl.clear();
      Sfx.reject();
      if (mounted) {
        showSnack(
          context,
          'ليس لديك صلاحية تطبيق خصم — أُلغي الخصم غير المصرح به',
          error: true,
          silent: true,
        );
      }
      return;
    }

    final currenciesList = await repo.currencies();
    final stNow = await repo.settings();
    // (PR-D) فرض سقف خصم الكاشير بدون رمز مشرف عند تفعيل pos.master_pin أو تحديد السقف.
    if (_discount > 0 && !_supervisorOverride) {
      final curUser = ref.read(currentUserProvider).valueOrNull;
      final isManager = curUser == null ||
          curUser.role == UserRole.admin ||
          curUser.role == UserRole.agent;
      final maxPct = parseMaxCashierDiscountPct(
        stNow[kSettingPosMaxCashierDiscountPct],
      );
      if (!isManager &&
          exceedsCashierDiscountCap(
            discountPct: _draft.discountPercentOfSubtotal,
            maxCapPct: maxPct,
          )) {
        final hasPin = (stNow[kSettingPosMasterPin] ?? '').trim().isNotEmpty;
        if (hasPin && mounted) {
          await _promptSupervisorOverride((_) {});
        }
        if (!_supervisorOverride) {
          Sfx.reject();
          if (mounted) {
            showSnack(
              context,
              hasPin
                  ? 'تجاوز الخصم السقف المسموح (${maxPct.toStringAsFixed(maxPct % 1 == 0 ? 0 : 1)}%) — يلزم رمز مشرف نقطة البيع'
                  : 'تجاوز الخصم السقف المسموح للكاشير (${maxPct.toStringAsFixed(maxPct % 1 == 0 ? 0 : 1)}%)',
              error: true,
              silent: true,
            );
          }
          return;
        }
      }
    }
    final defCodeNow = (stNow['defaultCurrency'] ?? 'YER').trim().toUpperCase();
    final cur = currenciesList
            .where((c) => c.code.trim().toUpperCase() == defCodeNow)
            .firstOrNull ??
        (currenciesList.isNotEmpty
            ? currenciesList.first
            : kDefaultCurrencies.first);
    final minStep =
        cur.decimal <= 0 ? 1.0 : (1.0 / math.pow(10, cur.decimal));

    if (_payment == _PosPayment.credit || _payment == _PosPayment.partial) {
      if (_selectedCustomerId == null) {
        Sfx.reject();
        if (mounted) {
          showSnack(
            context,
            'يجب اختيار أو تسجيل حساب عميل لتسجيل المديونية/المتبقي الآجل',
            error: true,
            silent: true,
          );
        }
        return;
      }
      final acc = await repo.account(_selectedCustomerId!);
      final accName = acc?.name.trim() ?? '';
      if (acc == null || accName == 'عميل نقدي' || accName == 'عميل نقدي عام') {
        Sfx.reject();
        if (!mounted) return;
        showSnack(
          context,
          'يجب اختيار أو تسجيل حساب عميل لتسجيل المديونية/المتبقي الآجل',
          error: true,
          silent: true,
        );
        return;
      }
      // [R3-C08] منع ترحيل فاتورة آجلة أو جزئية بعملة تخالف عملة حساب العميل.
      final accCurCode = acc.currency.trim().toUpperCase();
      final posCurCode = cur.code.trim().toUpperCase();
      if (accCurCode.isNotEmpty &&
          posCurCode.isNotEmpty &&
          accCurCode != posCurCode) {
        Sfx.reject();
        if (!mounted) return;
        showSnack(
          context,
          'عملة نقطة البيع ($posCurCode) لا تطابق عملة حساب العميل «${acc.name}» ($accCurCode). '
          'لا يمكن ترحيل فاتورة آجلة بعملة مختلفة.',
          error: true,
          silent: true,
        );
        return;
      }
      if (acc.isSuspended && acc.kind != AccountKind.supplier) {
        Sfx.reject();
        if (!mounted) return;
        showSnack(
          context,
          AccountCreditSuspendedException(
            accountId: acc.id!,
            accountName: acc.name,
            reason: acc.suspendedReason,
          ).toString(),
          error: true,
          silent: true,
        );
        return;
      }
      // (منع صارم) تجاوز حد الائتمان يوقف إتمام الفاتورة الآجلة/الجزئية —
      // كان مجرد تحذير بصري في درج الدفع لا يمنع التنفيذ إطلاقًا.
      final creditLimit = acc.creditLimit ?? 0;
      if (creditLimit > 0) {
        final balance = await repo.balanceOf(acc);
        final debtNow = balance > 0 ? balance : 0.0;
        var added = _netTotal;
        if (_payment == _PosPayment.partial) {
          final paidNow = Fmt.parseAmount(
              ThousandsFormatter.strip(_paidCtrl.text));
          final paidVal = paidNow ?? 0.0;
          added = (_netTotal - paidVal).clamp(0.0, double.infinity);
        }
        if (debtNow + added > creditLimit) {
          Sfx.reject();
          if (!mounted) return;
          showSnack(
            context,
            '🚨 تجاوز حد الائتمان للعميل «${acc.name}»: الحد ${Fmt.money(creditLimit, cur.decimal)} — '
            'الدين الحالي ${Fmt.money(debtNow, cur.decimal)} — المتاح من الحد '
            '${Fmt.money((creditLimit - debtNow).clamp(0.0, double.infinity), cur.decimal)}. '
            'عدّل حد الائتمان أو اختر الدفع النقدي.',
            error: true,
            silent: true,
          );
          return;
        }
      }
      if (_payment == _PosPayment.partial) {
        final paidRaw =
            Fmt.parseAmount(ThousandsFormatter.strip(_paidCtrl.text));
        if (paidRaw == null || !paidRaw.isFinite || paidRaw < 0) {
          Sfx.reject();
          if (!mounted) return;
          showSnack(
            context,
            'لا يمكن إدخال مبلغ مدفوع سالب أو غير صالح في الدفع الجزئي',
            error: true,
            silent: true,
          );
          return;
        }
        if (paidRaw < minStep) {
          Sfx.reject();
          if (!mounted) return;
          showSnack(
            context,
            'في الدفع الجزئي يجب أن يكون المبلغ المدفوع ${Fmt.money(minStep, cur.decimal)} على الأقل (أو اختر البيع الآجل الكامل)',
            error: true,
            silent: true,
          );
          return;
        }
        if (paidRaw > (_netTotal - minStep) || paidRaw >= _netTotal) {
          Sfx.reject();
          if (!mounted) return;
          showSnack(
            context,
            'المبلغ المدفوع يساوي أو يتجاوز إجمالي الفاتورة — اختر الدفع النقدي الكامل أو أدخل مبلغاً أقل من الإجمالي',
            error: true,
            silent: true,
          );
          return;
        }
      }
    }

    if (!mounted) return;
    setState(() => _saving = true);

    ({int number, String dateKey})? allocatedDailyOrder;
    var txSaved = false;
    try {
      // رقم فاتورة تسلسلي رقمي بحت (بدون أحرف)
      final refNum = await repo.nextTxNumber();

      // 1. تجهيز أسطر الفاتورة (تُلحق ملاحظات المطبخ داخل اسم السطر في المطاعم فقط)
      allocatedDailyOrder = _isRestaurantActivity
          ? await repo.nextDailyRestaurantOrderNumber(now: DateTime.now())
          : null;
      final int? dailyOrderNo = allocatedDailyOrder?.number;
      final lines = _draft.allEntries.map((e) {
        return InvoiceLine(
          itemId: e.item.id,
          name: _isRestaurantActivity
              ? formatItemKitchenNote(e.item.name, e.note)
              : e.item.name,
          unit: e.resolvedUnitName,
          unitFactor: e.effectiveUnitFactor,
          quantity: e.quantity,
          unitPrice: e.unitPrice,
          total: e.total,
        );
      }).toList();

      // 2. حفظ الفاتورة وخصم المخزون في معاملة ذرية موحدة (Single DB Transaction)
      // إذا فشل خصم أي صنف (بسبب نفاد الكمية أو غيره)، يتم التراجع عن المعاملة بالكامل (Rollback) تلقائياً.
      late final int txId;
      final now = DateTime.now();
      final user = ref.read(activeShiftOperatorProvider).valueOrNull ??
          ref.read(currentUserProvider).valueOrNull;
      final int? creatorId = user?.id;
      final cashierName = user?.name.trim().isNotEmpty == true ? user!.name : 'الكاشير';
      final discountNote = _discount > 0
          ? '\nالخصم: ${Fmt.money(_discount, cur.decimal)} ${cur.symbol}'
          : '';
      final supNote = _supervisorOverride
          ? '\n[تم اعتماد الخصم بواسطة المشرف]'
          : '';
      final selectedAcc = _selectedCustomerId == null
          ? null
          : await repo.account(_selectedCustomerId!);
      final selectedAccKind = selectedAcc?.kind ?? AccountKind.customer;
      final orderTypeLine = _isRestaurantActivity
          ? 'نوع الطلب: ${_draft.orderTypeLabel}\n'
          : '';
      final double effectiveDeliveryFee = _effectiveDeliveryFee;
      final double? parsedDeliveryFee =
          _isRestaurantActivity && effectiveDeliveryFee > 0
              ? effectiveDeliveryFee
              : null;
      final String deliveryInfoText = _isRestaurantActivity &&
              _draft.orderType == 'delivery'
          ? _deliveryInfoCtrl.text.trim()
          : '';
      String buildTxNotes(String rawNotes) {
        if (!_isRestaurantActivity) return rawNotes;
        return appendRestaurantOrderMeta(
          rawNotes,
          dailyOrderNo: dailyOrderNo,
          orderTypeCode: _draft.orderType,
          deliveryFee: parsedDeliveryFee,
          deliveryInfo: deliveryInfoText,
        );
      }
      final zeroStr = Fmt.money(0, cur.decimal);

      if (_payment == _PosPayment.cash) {
        // مبيعات نقدية: إيراد بصفر أثر على مديونية العميل (فاتورة نقدية مدفوعة)
        final rawCashCust = _cashCustomerNameCtrl.text.trim();
        final cashCustomerName =
            rawCashCust.isEmpty ? 'عميل نقدي' : rawCashCust;
        final tx = Tx(
          accountId: _selectedCustomerId,
          accountKind: selectedAccKind,
          amount: _netTotal,
          currency: cur.code,
          type: OpType.revenue,
          date: now,
          description: 'فاتورة نقدية مدفوعة رقم #$refNum',
          reference: refNum,
          notes: buildTxNotes(
              '$orderTypeLineاسم العميل: $cashCustomerName\nطريقة الدفع: مدفوع نقداً\nالمبلغ المدفوع: ${Fmt.money(_netTotal, cur.decimal)} ${cur.symbol}\nالمتبقي: $zeroStr ${cur.symbol}$discountNote$supNote',
          ),
          createdByUserId: creatorId,
          cashierName: cashierName,
          warehouseId: _selectedWarehouseId,
          cashboxId: _selectedCashboxId,
          createdAt: now,
          updatedAt: now,
        );
        txId = await repo.saveTx(tx, items: lines, deductStock: true);
      } else if (_payment == _PosPayment.electronic) {
        // مبيعات بالدفع الإلكتروني: إيراد فوري مع اسم القناة الإلكترونية المعتمدة
        final rawCashCust = _cashCustomerNameCtrl.text.trim();
        final cashCustomerName =
            rawCashCust.isEmpty ? 'عميل نقدي' : rawCashCust;
        final provider = _draft.electronicProvider;
        final tx = Tx(
          accountId: _selectedCustomerId,
          accountKind: selectedAccKind,
          amount: _netTotal,
          currency: cur.code,
          type: OpType.revenue,
          date: now,
          description: 'فاتورة إلكترونية ($provider) رقم #$refNum',
          reference: refNum,
          notes: buildTxNotes(
              '$orderTypeLineاسم العميل: $cashCustomerName\nطريقة الدفع: الدفع الإلكتروني ($provider)\n[PAY_CHANNEL:$provider]\nالمبلغ المدفوع: ${Fmt.money(_netTotal, cur.decimal)} ${cur.symbol}\nالمتبقي: $zeroStr ${cur.symbol}$discountNote$supNote',
          ),
          createdByUserId: creatorId,
          cashierName: cashierName,
          warehouseId: _selectedWarehouseId,
          cashboxId: _selectedCashboxId,
          createdAt: now,
          updatedAt: now,
        );
        txId = await repo.saveTx(tx, items: lines, deductStock: true);
      } else if (_payment == _PosPayment.credit) {
        // مبيعات آجلة: قيد مدين على العميل (عليه)
        final tx = Tx(
          accountId: _selectedCustomerId!,
          accountKind: selectedAccKind,
          amount: _netTotal,
          currency: cur.code,
          type: OpType.debit,
          date: now,
          description: 'فاتورة مبيعات آجلة',
          reference: refNum,
          notes: buildTxNotes(
              '$orderTypeLineطريقة الدفع: آجل (على الحساب)\nالمبلغ المدفوع: $zeroStr ${cur.symbol}\nالمبلغ المتبقي: ${Fmt.money(_netTotal, cur.decimal)} ${cur.symbol}$discountNote$supNote',
          ),
          createdByUserId: creatorId,
          cashierName: cashierName,
          warehouseId: _selectedWarehouseId,
          createdAt: now,
          updatedAt: now,
        );
        txId = await repo.saveTx(tx, items: lines, deductStock: true);
      } else {
        // مبيعات جزئية: قيد بالباقي + قبض بالمقدم + خصم المخزون في معاملة ذرية واحدة
        final paid =
            Fmt.parseAmount(ThousandsFormatter.strip(_paidCtrl.text)) ?? 0.0;
        final remainder = (_netTotal - paid).clamp(0.0, double.infinity);

        final debitTx = Tx(
          accountId: _selectedCustomerId!,
          accountKind: selectedAccKind,
          amount: _netTotal,
          currency: cur.code,
          type: OpType.debit,
          date: now,
          description:
              'فاتورة مبيعات جزئية (إجمالي ${Fmt.money(_netTotal, cur.decimal)} ${cur.symbol} — مدفوع ${Fmt.money(paid, cur.decimal)} ${cur.symbol} — متبقي ${Fmt.money(remainder, cur.decimal)} ${cur.symbol})',
          reference: refNum,
          notes: buildTxNotes(
              '$orderTypeLineطريقة الدفع: جزئي (مقدم + آجل)\nالمبلغ المدفوع: ${Fmt.money(paid, cur.decimal)} ${cur.symbol}\nالمبلغ المتبقي: ${Fmt.money(remainder, cur.decimal)} ${cur.symbol}$discountNote$supNote',
          ),
          createdByUserId: creatorId,
          cashierName: cashierName,
          warehouseId: _selectedWarehouseId,
          createdAt: now,
          updatedAt: now,
        );

        final payTx = Tx(
          accountId: _selectedCustomerId!,
          accountKind: selectedAccKind,
          amount: paid,
          currency: cur.code,
          type: OpType.inflow,
          date: now,
          description:
              'دفعة مقدمة من فاتورة مبيعات (المتبقي: ${Fmt.money(remainder, cur.decimal)} ${cur.symbol})',
          reference: '',
          docKind: 'sale_payment',
          cashboxId: _selectedCashboxId,
          createdByUserId: creatorId,
          cashierName: cashierName,
          createdAt: now,
          updatedAt: now,
        );

        txId = await repo.saveTx(
          debitTx,
          items: lines,
          deductStock: true,
          companionTx: payTx,
        );
      }
      txSaved = true;

      // تحديث البيانات
      bump(ref);
      if (mounted && (await repo.settings())['warnLowStock'] != '0') {
        final low = <String>[];
        for (final line in lines) {
          if (line.itemId == null) continue;
          final it = await repo.item(line.itemId!);
          if (it != null &&
              it.minQuantity > 0 &&
              it.quantity <= it.minQuantity) {
            low.add(
              '${it.name} (${it.quantity.toStringAsFixed(0)} ${it.unit})',
            );
          }
        }
        if (low.isNotEmpty && mounted) {
          Sfx.warning();
          showSnack(
            context,
            '⚠️ أصناف وصلت حد إعادة الطلب:\n${low.join('، ')}',
            error: true,
            silent: true,
          );
        }
      }

      if (mounted) {
        final isPartialSale = _payment == _PosPayment.partial;
        final paidAmt = isPartialSale
            ? (Fmt.parseAmount(ThousandsFormatter.strip(_paidCtrl.text)) ?? 0.0)
            : ((_payment == _PosPayment.cash ||
                    _payment == _PosPayment.electronic)
                ? _netTotal
                : 0.0);
        final remAmt = (_netTotal - paidAmt).clamp(0.0, double.infinity);
        final totAmt = _netTotal;
        final sym = cur.symbol;
        if (sheetCtx != null && sheetCtx.mounted) Navigator.pop(sheetCtx);
        Sfx.opCreated(); // صوت الدفع + اهتزاز طويل (1.5 ث) عند إنشاء العملية.
        _clearCart();

        if (isRealDesktop) {
          // في نسخة الويندوز: إرسال أمر الطباعة في الخلفية فوراً دون إرباك الموظف بنوافذ إضافية.
          showSnack(
            context,
            'تم حفظ الفاتورة #$refNum وإرسال أمر الطباعة في الخلفية ✅',
            silent: true,
          );
          unawaited(_printThermalInvoiceInBackground(txId, selectedAcc, lines));
        } else if (ref.read(subscriptionProvider).valueOrNull?.status != 'none' &&
            TxShare.isAutoShareConfigured(selectedAcc)) {
          final savedTx = await repo.transactionById(txId);
          if (savedTx != null && mounted) {
            unawaited(
              TxShare.sendNow(
                context,
                ref,
                tx: savedTx,
                account: selectedAcc,
              ),
            );
          }
        } else {
          _showSuccessDialog(
            txId,
            refNum,
            lines,
            totalAmount: totAmt,
            paidAmount: isPartialSale ? paidAmt : null,
            remainingAmount: isPartialSale ? remAmt : null,
            currencySymbol: sym,
          );
        }
      }
    } catch (e) {
      if (!txSaved && _isRestaurantActivity && allocatedDailyOrder != null) {
        try {
          await repo.rollbackDailyRestaurantOrderNumber(
            allocatedNumber: allocatedDailyOrder.number,
            dateKey: allocatedDailyOrder.dateKey,
          );
        } catch (rbErr, rbSt) {
          DiagnosticLogger.instance.recordError(
            'pos.rollbackDailyOrderNumber',
            rbErr,
            stackTrace: rbSt,
          );
        }
      }
      if (mounted) {
        Sfx.error();
        final msg = e is AccountCreditSuspendedException
            ? e.toString()
            : (e is StateError ? e.message : 'تعذّر إتمام الفاتورة: $e');
        showSnack(
          context,
          msg,
          error: true,
          silent: true,
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  // طباعة الفواتير الحرارية: تستخدم buildThermalInvoicePdf عبر buildSplitThermalPrintJobs
  Future<void> _printThermalInvoiceInBackground(
    int txId,
    Account? account,
    List<InvoiceLine> lines,
  ) async {
    try {
      final repo = ref.read(repoProvider);
      final tx = await repo.transactionById(txId);
      if (tx == null) return;
      final acc = account ??
          (tx.accountId == null ? null : await repo.account(tx.accountId!));
      final stamp = await featureNeedsStamp(ref, Feature.reportsExport);
      final st = await repo.settings();
      final orgName = (st['businessName'] ?? 'المتجر').trim();
      final orgPhone = (st['phone'] ?? '').trim().isNotEmpty
          ? st['phone']!.trim()
          : (st['whatsapp'] ?? '').trim();
      final orgAddress =
          (st['address'] ?? st['businessAddress'] ?? st['orgAddress'] ?? '')
              .trim();
      var sellerOrDevice = (st['user.name'] ??
              st['currentUserName'] ??
              st['cashierName'] ??
              st['ownerName'] ??
              st['devicePrefix'] ??
              '')
          .trim();
      if (sellerOrDevice.isEmpty) {
        sellerOrDevice = 'الجهاز الرئيسي';
      }
      final footer = (st['voucherFooter'] ?? 'شكراً لزيارتكم!').trim();
      final logoPath = (st['logo'] ??
              st['logoPath'] ??
              st['account.photoPath'] ??
              '')
          .trim();
      final logoBase64 =
          (st['org.icon.b64'] ?? st['logoBase64'] ?? '').trim();

      final orgActivity = (st['businessActivity'] ?? '').trim();
      final isRestaurant = isRestaurantBusinessActivity(orgActivity);
      final splitEnabled = isRestaurant &&
          (st[kRestaurantSplitPrintBySectionKey] ?? '1') != '0';
      final splitOrder =
          (st[kRestaurantSplitPrintOrderKey] ?? 'sections_first') ==
                  'customer_first'
              ? 'customer_first'
              : 'sections_first';
      final itemsList = await repo.items();
      final catsList = await repo.itemCategories();
      final secsList = await repo.sections();
      final itemsById = <int, Item>{
        for (final it in itemsList)
          if (it.id != null) it.id!: it,
      };
      final catsById = <int, ItemCategory>{
        for (final c in catsList)
          if (c.id != null) c.id!: c,
      };
      final secsById = <int, Section>{
        for (final s in secsList)
          if (s.id != null) s.id!: s,
      };
      bool isPaid = false;
      try {
        isPaid = (await ref.read(subscriptionProvider.future)).isSubscribed;
      } catch (_) {}
      final jobs = await buildSplitThermalPrintJobs(
        tx: tx,
        account: acc,
        lines: lines,
        itemsById: itemsById,
        categoriesById: catsById,
        sectionsById: secsById,
        splitEnabled: splitEnabled,
        splitOrder: splitOrder,
        orgName: orgName,
        orgPhone: orgPhone,
        orgActivity: orgActivity,
        footer: footer,
        orgAddress: orgAddress,
        sellerOrDevice: sellerOrDevice,
        logoPath: logoPath,
        logoBase64: logoBase64,
        stamp: stamp,
        isPaidSubscription: isPaid,
      );

      Printer? defaultPrinter;
      try {
        final printers = await Printing.listPrinters();
        defaultPrinter = printers.where((p) => p.isDefault).firstOrNull ??
            printers.firstOrNull;
      } catch (_) {}

      for (final job in jobs) {
        var printedDirect = false;
        if (defaultPrinter != null) {
          try {
            printedDirect = await Printing.directPrintPdf(
              printer: defaultPrinter,
              onLayout: (_) async => job.bytes,
              name: job.jobName,
            );
          } catch (_) {}
        }
        if (!printedDirect) {
          await Printing.layoutPdf(
            onLayout: (_) async => job.bytes,
            name: job.jobName,
          );
        }
      }
    } catch (_) {}
  }

  void _showSuccessDialog(
    int txId,
    String refNum,
    List<InvoiceLine> lines, {
    double? totalAmount,
    double? paidAmount,
    double? remainingAmount,
    String currencySymbol = '',
  }) {
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) {
        bool sharing = false;
        return StatefulBuilder(
          builder: (ctx, setDialogState) => AlertDialog(
            title: Row(
              children: [
                const Icon(Icons.check_circle, color: AppColors.green),
                const SizedBox(width: 8),
                Text(ctx.tr('تمت العملية بنجاح ✅')),
              ],
            ),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('رقم الفاتورة: $refNum'),
                Text('عدد الأصناف: ${lines.length}'),
                if (totalAmount != null) ...[
                  const SizedBox(height: 6),
                  Text(
                    'إجمالي الفاتورة: ${Fmt.money(totalAmount)} $currencySymbol',
                    style: const TextStyle(fontWeight: FontWeight.bold),
                  ),
                ],
                if (paidAmount != null && remainingAmount != null) ...[
                  const SizedBox(height: 6),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: Colors.orange.withValues(alpha: 0.1),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                        color: Colors.orange.withValues(alpha: 0.4),
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '✅ المبلغ المدفوع: ${Fmt.money(paidAmount)} $currencySymbol',
                          style: const TextStyle(
                            fontWeight: FontWeight.w800,
                            color: AppColors.green,
                            fontSize: 13,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '🔴 المبلغ المتبقي (آجل): ${Fmt.money(remainingAmount)} $currencySymbol',
                          style: const TextStyle(
                            fontWeight: FontWeight.w800,
                            color: AppColors.red,
                            fontSize: 13,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
                const SizedBox(height: 12),
                const Text(
                  'يمكنك طباعة الإيصال الحراري أو مشاركة الفاتورة وصورة السند عالية الدقة عبر نافذة مشاركة النظام:',
                ),
              ],
            ),
            actions: [
              OutlinedButton.icon(
                icon: const Icon(Icons.print_outlined),
                label: Text(ctx.tr('طباعة إيصال حراري (80mm)')),
                onPressed: sharing
                    ? null
                    : () async {
                        final repo = ref.read(repoProvider);
                        final tx = await repo.transactionById(txId);
                        if (tx == null) return;
                        final acc = tx.accountId == null
                            ? null
                            : await repo.account(tx.accountId!);
                        final stamp =
                            await featureNeedsStamp(ref, Feature.reportsExport);
                        if (context.mounted) {
                          await _printThermalInvoice(
                            tx,
                            acc,
                            lines,
                            stamp: stamp,
                          );
                        }
                      },
              ),
              FilledButton.icon(
                icon: sharing
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: Colors.white,
                        ),
                      )
                    : const Icon(Icons.share_outlined),
                label: Text(sharing ? 'جارٍ التجهيز…' : 'مشاركة'),
                onPressed: sharing
                    ? null
                    : () async {
                        setDialogState(() => sharing = true);
                        try {
                          final repo = ref.read(repoProvider);
                          final tx = await repo.transactionById(txId);
                          if (!mounted || tx == null) return;
                          final acc = tx.accountId == null
                              ? null
                              : await repo.account(tx.accountId!);
                          if (!mounted) return;
                          if (TxShare.isAutoShareConfigured(acc)) {
                            await TxShare.sendNow(
                              context,
                              ref,
                              tx: tx,
                              account: acc,
                            );
                          } else {
                            await TxShare.shareViaSystemSheet(
                              context,
                              ref,
                              tx: tx,
                              account: acc,
                            );
                          }
                          if (ctx.mounted) {
                            Navigator.pop(ctx);
                          }
                        } finally {
                          if (ctx.mounted) {
                            setDialogState(() => sharing = false);
                          }
                        }
                      },
              ),
              TextButton(
                onPressed: sharing ? null : () => Navigator.pop(ctx),
                child: Text(ctx.tr('فاتورة جديدة')),
              ),
            ],
          ),
        );
      },
    );
  }

  Future<void> _printThermalInvoice(
    Tx tx,
    Account? account,
    List<InvoiceLine> lines, {
    bool stamp = false,
  }) async {
    final repo = ref.read(repoProvider);
    final st = await repo.settings();
    final orgName = (st['businessName'] ?? 'المتجر').trim();
    final orgPhone = (st['phone'] ?? '').trim().isNotEmpty
        ? st['phone']!.trim()
        : (st['whatsapp'] ?? '').trim();
    final orgAddress =
        (st['address'] ?? st['businessAddress'] ?? st['orgAddress'] ?? '')
            .trim();
    var sellerOrDevice = (st['user.name'] ??
            st['currentUserName'] ??
            st['cashierName'] ??
            st['ownerName'] ??
            st['devicePrefix'] ??
            '')
        .trim();
    if (sellerOrDevice.isEmpty) {
      sellerOrDevice = 'الجهاز الرئيسي';
    }
    final footer = (st['voucherFooter'] ?? 'شكراً لزيارتكم!').trim();
    final logoPath = (st['logo'] ??
            st['logoPath'] ??
            st['account.photoPath'] ??
            '')
        .trim();
    final logoBase64 =
        (st['org.icon.b64'] ?? st['logoBase64'] ?? '').trim();

    // (2026-09-24) بناء الفاتورة انتقل إلى thermal_invoice_doc.dart: المستند
    // صار يحمل الخط العربي المدمج (AppNaskh) واتجاه RTL، بدل مستند بلا ثيم
    // الذي كان يُخرج الحروف العربية مربعات «▯» في المعاينة والطباعة.
    final orgActivity = (st['businessActivity'] ?? '').trim();
    final isRestaurant = isRestaurantBusinessActivity(orgActivity);
    final splitEnabled = isRestaurant &&
        (st[kRestaurantSplitPrintBySectionKey] ?? '1') != '0';
    final splitOrder =
        (st[kRestaurantSplitPrintOrderKey] ?? 'sections_first') ==
                'customer_first'
            ? 'customer_first'
            : 'sections_first';
    final itemsList = await repo.items();
    final catsList = await repo.itemCategories();
    final secsList = await repo.sections();
    final itemsById = <int, Item>{
      for (final it in itemsList)
        if (it.id != null) it.id!: it,
    };
    final catsById = <int, ItemCategory>{
      for (final c in catsList)
        if (c.id != null) c.id!: c,
    };
    final secsById = <int, Section>{
      for (final s in secsList)
        if (s.id != null) s.id!: s,
    };
    bool isPaid = false;
    try {
      isPaid = (await ref.read(subscriptionProvider.future)).isSubscribed;
    } catch (_) {}
    final jobs = await buildSplitThermalPrintJobs(
      tx: tx,
      account: account,
      lines: lines,
      itemsById: itemsById,
      categoriesById: catsById,
      sectionsById: secsById,
      splitEnabled: splitEnabled,
      splitOrder: splitOrder,
      orgName: orgName,
      orgPhone: orgPhone,
      orgActivity: orgActivity,
      footer: footer,
      orgAddress: orgAddress,
      sellerOrDevice: sellerOrDevice,
      logoPath: logoPath,
      logoBase64: logoBase64,
      stamp: stamp,
      isPaidSubscription: isPaid,
    );

    for (final job in jobs) {
      await Printing.layoutPdf(
        onLayout: (_) async => job.bytes,
        name: job.jobName,
      );
    }
  }
}
/// تبويب المرتجعات وسجل فواتير المبيعات (البحث برقم الفاتورة أو اسم العميل وإرجاع صنف أو فاتورة كاملة).
class _PosHistoryTab extends ConsumerStatefulWidget {
  const _PosHistoryTab();

  @override
  ConsumerState<_PosHistoryTab> createState() => _PosHistoryTabState();
}

class _PosHistoryTabState extends ConsumerState<_PosHistoryTab> {
  final TextEditingController _searchCtrl = TextEditingController();
  String _query = '';
  int _revision = 0;

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  Future<void> _openReturnForInvoice(Tx tx, Account? account) async {
    final returned = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (ctx) => FractionallySizedBox(
        heightFactor: 0.88,
        child: _SalesReturnSheet(tx: tx, account: account),
      ),
    );
    if (returned == true && mounted) {
      setState(() => _revision++);
    }
  }

  @override
  Widget build(BuildContext context) {
    // مراقبة التغييرات العامة لتحديث قائمة الفواتير تلقائياً بعد أي بيع أو مرتجع
    ref.watch(txPageProvider);
    final allAccounts =
        ref.watch(allAccountsProvider).valueOrNull ?? const <Account>[];
    final accountById = <int, Account>{
      for (final a in allAccounts)
        if (a.id != null) a.id!: a,
    };

    return Column(
      children: [
        // شريط البحث برقم الفاتورة أو اسم العميل لعمل مرتجع سريع
        Container(
          padding: const EdgeInsets.fromLTRB(12, 12, 12, 10),
          decoration: BoxDecoration(
            color: AppColors.surfaceOf(context),
            border: Border(
              bottom: BorderSide(color: AppColors.borderOf(context)),
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(
                    Icons.assignment_return_rounded,
                    color: AppColors.primaryOf(context),
                    size: 20,
                  ),
                  const SizedBox(width: 6),
                  const Expanded(
                    child: Text(
                      'البحث عن فاتورة لإرجاع صنف أو إرجاع الفاتورة بالكامل',
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _searchCtrl,
                textInputAction: TextInputAction.search,
                decoration: InputDecoration(
                  isDense: true,
                  filled: true,
                  fillColor: Theme.of(context).brightness == Brightness.dark
                      ? const Color(0xFF1E293B)
                      : const Color(0xFFF3F6FB),
                  hintText: context.tr('ادخل رقم الفاتورة (مثال: 105) أو اسم العميل...'),
                  prefixIcon: const Icon(Icons.search_rounded, size: 20),
                  suffixIcon: _query.isEmpty
                      ? null
                      : IconButton(
                          icon: const Icon(Icons.clear, size: 18),
                          onPressed: () {
                            _searchCtrl.clear();
                            setState(() => _query = '');
                          },
                        ),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: BorderSide(color: AppColors.borderOf(context)),
                  ),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: BorderSide(color: AppColors.borderOf(context)),
                  ),
                ),
                onChanged: (v) => setState(() => _query = v.trim()),
              ),
            ],
          ),
        ),

        // نتائج فواتير المبيعات
        Expanded(
          child: FutureBuilder<List<Tx>>(
            key: ValueKey('sales_inv_${_query}_$_revision'),
            future: ref.read(repoProvider).searchSalesInvoices(query: _query),
            builder: (context, snap) {
              if (snap.connectionState == ConnectionState.waiting &&
                  !snap.hasData) {
                return const Center(child: CircularProgressIndicator());
              }
              if (snap.hasError) {
                return EmptyState(
                  icon: Icons.error_outline,
                  title: 'تعذّر تحميل سجل الفواتير',
                  message: '${snap.error}',
                );
              }
              final posTxs = snap.data ?? const <Tx>[];
              if (posTxs.isEmpty) {
                return EmptyState(
                  icon: Icons.receipt_long_outlined,
                  title: _query.isEmpty
                      ? 'لا توجد فواتير مبيعات مسجلة'
                      : 'لا توجد فاتورة مطابقة للرقم أو الاسم «$_query»',
                  message: _query.isEmpty
                      ? 'قم بإجراء عمليات بيع من نقطة البيع وستظهر هنا مع إمكانية عمل مرتجع.'
                      : 'تأكد من رقم الفاتورة أو امسح نص البحث لعرض جميع الفواتير.',
                );
              }

              final totalsScope =
                  ref.watch(totalsScopeContextProvider).valueOrNull;
              final scopedTxs = (totalsScope == null || totalsScope.isManagerScope)
                  ? posTxs
                  : posTxs
                      .where(
                        (t) => Repo.txBelongsToTotalsScope(
                          t,
                          isManagerScope: false,
                          deviceId: totalsScope.deviceId,
                          userId: totalsScope.userId,
                          opDeviceByTxId: totalsScope.opDeviceByTxId,
                        ),
                      )
                      .toList();
              final isDeviceScoped =
                  totalsScope != null && !totalsScope.isManagerScope;

              // (دفعة الواجهات) الفواتير المعروضة قد تحمل عملات مختلفة، وكان
              // الجمع يخلطها ثم يسمّي الناتج بعملة أحدث فاتورة — رقم لا معنى له.
              // الآن: العمود الرئيسي بعملة أحدث فاتورة، وبقية العملات مفصّلة.
              final primaryCur = (scopedTxs.isNotEmpty
                      ? scopedTxs.first.currency
                      : posTxs.first.currency);
              final salesByCur = <String, double>{};
              final cashByCur = <String, double>{};
              final creditByCur = <String, double>{};
              for (final t in scopedTxs) {
                salesByCur[t.currency] =
                    (salesByCur[t.currency] ?? 0) + t.amount;
                if (t.type == OpType.revenue) {
                  cashByCur[t.currency] =
                      (cashByCur[t.currency] ?? 0) + t.amount;
                } else {
                  creditByCur[t.currency] =
                      (creditByCur[t.currency] ?? 0) + t.amount;
                }
              }
              final totalSales = salesByCur[primaryCur] ?? 0.0;
              final cashSales = cashByCur[primaryCur] ?? 0.0;
              final creditSales = creditByCur[primaryCur] ?? 0.0;
              final otherCurrencies = salesByCur.entries
                  .where((e) => e.key != primaryCur && e.value != 0)
                  .map((e) => '${Fmt.money(e.value)} ${e.key}')
                  .toList();

              final perms =
                  ref.watch(effectivePermissionsProvider).valueOrNull;
              final curUser = ref.watch(currentUserProvider).valueOrNull;
              final canViewSales = perms?.canViewSalesSummary ??
                  (curUser?.can('can_view_sales_summary') ?? false);

              return Column(
                children: [
                  if (canViewSales)
                    Container(
                      margin: const EdgeInsets.fromLTRB(12, 10, 12, 0),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 10,
                      ),
                      decoration: BoxDecoration(
                        color: AppColors.primarySoftOf(context),
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(
                          color: AppColors.primaryOf(context)
                              .withValues(alpha: 0.25),
                        ),
                      ),
                      child: Row(
                        children: [
                          Icon(
                            Icons.trending_up_rounded,
                            color: AppColors.primaryOf(context),
                            size: 22,
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  isDeviceScoped
                                      ? 'مبيعات هذا الجهاز (${scopedTxs.length} فاتورة)'
                                      : 'إجمالي المبيعات (${scopedTxs.length} فاتورة)',
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w800,
                                    color: AppColors.text2Of(context),
                                  ),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  'نقداً: ${Fmt.money(cashSales)} • آجل: ${Fmt.money(creditSales)}',
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w600,
                                    color: AppColors.text3Of(context),
                                  ),
                                ),
                                if (otherCurrencies.isNotEmpty)
                                  Text(
                                    'عملات أخرى: ${otherCurrencies.join(' • ')}',
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w600,
                                      color: AppColors.text3Of(context),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                          Text(
                            '${Fmt.money(totalSales)} $primaryCur',
                            style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w900,
                              color: AppColors.primaryOf(context),
                            ),
                          ),
                        ],
                      ),
                    ),
                  Expanded(
                    child: ListView.separated(
                      padding: const EdgeInsets.all(12),
                      itemCount: posTxs.length,
                      separatorBuilder: (_, __) => const SizedBox(height: 8),
                      itemBuilder: (context, i) {
                        final tx = posTxs[i];
                        final account = tx.accountId != null
                            ? accountById[tx.accountId!]
                            : null;
                        final isCash = tx.type == OpType.revenue;
                        final isPartial =
                      !isCash && tx.notes.contains('طريقة الدفع: جزئي');
                  final hasReturnNote = tx.notes.contains('تم إرجاع (');
                  final customerName = tx.resolvedPartyName(
                    account,
                    fallback: isCash ? 'عميل نقدي' : 'عميل مسجل',
                  );
                  final customerPhone = account?.phone.trim().isNotEmpty == true
                      ? ' • ${account!.phone}'
                      : '';
                  final badgeText = isCash
                      ? 'مدفوع نقداً'
                      : (isPartial ? 'جزئي (عليه)' : 'آجل (عليه)');
                  final badgeColor = isCash
                      ? AppColors.greenOf(context)
                      : (isPartial
                          ? Colors.deepOrange
                          : AppColors.dangerOf(context));
                  final invNumber = tx.reference.trim().isNotEmpty
                      ? tx.reference.trim()
                      : '${tx.id ?? ''}';

                  return Card(
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          InkWell(
                            borderRadius: BorderRadius.circular(8),
                            onTap: () => showTxDetails(
                              context,
                              ref,
                              tx: tx,
                              account: account,
                            ),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                CircleAvatar(
                                  radius: 19,
                                  backgroundColor:
                                      badgeColor.withValues(alpha: 0.14),
                                  child: Icon(
                                    isCash
                                        ? Icons.payments_outlined
                                        : (isPartial
                                            ? Icons.pie_chart_outline
                                            : Icons.receipt_long_outlined),
                                    color: badgeColor,
                                    size: 20,
                                  ),
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Row(
                                        children: [
                                          Expanded(
                                            child: Text(
                                              invNumber.isNotEmpty
                                                  ? 'فاتورة #$invNumber'
                                                  : tx.description,
                                              overflow: TextOverflow.ellipsis,
                                              style: const TextStyle(
                                                fontWeight: FontWeight.w900,
                                                fontSize: 14.5,
                                              ),
                                            ),
                                          ),
                                          const SizedBox(width: 6),
                                          if (tx.notes.contains('نوع الطلب:'))
                                            Builder(
                                              builder: (_) {
                                                var ordVal = '';
                                                for (final l in tx.notes.split('\n')) {
                                                  final t = l.trim();
                                                  if (t.startsWith('نوع الطلب:')) {
                                                    ordVal = t
                                                        .substring('نوع الطلب:'.length)
                                                        .trim();
                                                    break;
                                                  }
                                                }
                                                if (ordVal.isEmpty) {
                                                  return const SizedBox.shrink();
                                                }
                                                final isTakeaway =
                                                    ordVal.contains('سفري');
                                                final ordColor = isTakeaway
                                                    ? const Color(0xFF0284C7)
                                                    : const Color(0xFF0D9488);
                                                return Padding(
                                                  padding:
                                                      const EdgeInsetsDirectional.only(
                                                    end: 4,
                                                  ),
                                                  child: Container(
                                                    padding: const EdgeInsets
                                                        .symmetric(
                                                      horizontal: 7,
                                                      vertical: 2,
                                                    ),
                                                    decoration: BoxDecoration(
                                                      color: ordColor.withValues(
                                                          alpha: 0.12),
                                                      borderRadius:
                                                          BorderRadius.circular(
                                                              12),
                                                      border: Border.all(
                                                        color: ordColor
                                                            .withValues(
                                                                alpha: 0.35),
                                                      ),
                                                    ),
                                                    child: Text(
                                                      ordVal,
                                                      style: TextStyle(
                                                        fontSize: 10.5,
                                                        fontWeight:
                                                            FontWeight.w800,
                                                        color: ordColor,
                                                      ),
                                                    ),
                                                  ),
                                                );
                                              },
                                            ),
                                          Container(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 8,
                                              vertical: 2,
                                            ),
                                            decoration: BoxDecoration(
                                              color: badgeColor.withValues(
                                                  alpha: 0.12),
                                              borderRadius:
                                                  BorderRadius.circular(12),
                                              border: Border.all(
                                                color: badgeColor.withValues(
                                                    alpha: 0.35),
                                              ),
                                            ),
                                            child: Text(
                                              badgeText,
                                              style: TextStyle(
                                                fontSize: 10.5,
                                                fontWeight: FontWeight.w800,
                                                color: badgeColor,
                                              ),
                                            ),
                                          ),
                                        ],
                                      ),
                                      const SizedBox(height: 3),
                                      Text(
                                        '$customerName$customerPhone • ${Fmt.date(tx.date)}',
                                        style: TextStyle(
                                          fontSize: 12,
                                          fontWeight: FontWeight.w600,
                                          color: AppColors.text2Of(context),
                                        ),
                                      ),
                                      if (hasReturnNote)
                                        Padding(
                                          padding:
                                              const EdgeInsets.only(top: 3),
                                          child: Text(
                                            tx.notes
                                                .split('\n')
                                                .where((l) =>
                                                    l.contains('تم إرجاع ('))
                                                .join('\n'),
                                            style: const TextStyle(
                                              fontSize: 11,
                                              fontWeight: FontWeight.w800,
                                              color: Color(0xFFD97706),
                                            ),
                                          ),
                                        ),
                                    ],
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Text(
                                  '${Fmt.money(tx.amount)} ${tx.currency}',
                                  style: TextStyle(
                                    fontWeight: FontWeight.w900,
                                    fontSize: 14,
                                    color: AppColors.primaryOf(context),
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(height: 8),
                          Row(
                            mainAxisAlignment: MainAxisAlignment.end,
                            children: [
                              TextButton.icon(
                                style: TextButton.styleFrom(
                                  visualDensity: VisualDensity.compact,
                                ),
                                onPressed: () => showTxDetails(
                                  context,
                                  ref,
                                  tx: tx,
                                  account: account,
                                ),
                                icon: const Icon(
                                    Icons.visibility_outlined, size: 16),
                                label: Text(
                                  context.tr('التفاصيل'),
                                  style: const TextStyle(fontSize: 12),
                                ),
                              ),
                              const SizedBox(width: 4),
                              TextButton.icon(
                                style: TextButton.styleFrom(
                                  visualDensity: VisualDensity.compact,
                                ),
                                onPressed: () async {
                                  if (TxShare.isAutoShareConfigured(account)) {
                                    await TxShare.sendNow(
                                      context,
                                      ref,
                                      tx: tx,
                                      account: account,
                                    );
                                  } else {
                                    await TxShare.shareViaSystemSheet(
                                      context,
                                      ref,
                                      tx: tx,
                                      account: account,
                                    );
                                  }
                                },
                                icon:
                                    const Icon(Icons.share_outlined, size: 16),
                                label: Text(
                                  context.tr('مشاركة'),
                                  style: const TextStyle(fontSize: 12),
                                ),
                              ),
                              const SizedBox(width: 6),
                              FilledButton.tonalIcon(
                                style: FilledButton.styleFrom(
                                  visualDensity: VisualDensity.compact,
                                  backgroundColor: const Color(0xFFD97706)
                                      .withValues(alpha: 0.15),
                                  foregroundColor: const Color(0xFFB45309),
                                ),
                                onPressed: () =>
                                    _openReturnForInvoice(tx, account),
                                icon: const Icon(
                                  Icons.assignment_return_rounded,
                                  size: 17,
                                ),
                                label: Text(
                                  context.tr('إرجاع صنف / الفاتورة'),
                                  style: const TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w900,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
                ),
              ],
            );
            },
          ),
        ),
      ],
    );
  }
}

class _ReturnLineState {
  final InvoiceLine originalLine;
  final double previouslyReturned;
  final double discountRatio;
  double returnQty;

  _ReturnLineState({
    required this.originalLine,
    required this.previouslyReturned,
    this.discountRatio = 1.0,
    required this.returnQty,
  });

  double get maxReturnable {
    final rem = originalLine.quantity - previouslyReturned;
    return rem > 0 ? rem : 0;
  }

  double get unitRawPrice => originalLine.quantity > 0
      ? originalLine.total / originalLine.quantity
      : originalLine.unitPrice;

  double get unitNetPrice => unitRawPrice * discountRatio;

  double get returnSubtotal => returnQty * unitNetPrice;
}

/// نافذة إرجاع الفاتورة (إرجاع صنف محدد أو إرجاع الفاتورة بالكامل مع إعادة الكميات للمبيعات).
class _SalesReturnSheet extends ConsumerStatefulWidget {
  final Tx tx;
  final Account? account;

  const _SalesReturnSheet({required this.tx, required this.account});

  @override
  ConsumerState<_SalesReturnSheet> createState() => _SalesReturnSheetState();
}

class _SalesReturnSheetState extends ConsumerState<_SalesReturnSheet> {
  final List<_ReturnLineState> _lines = [];
  List<InvoiceLine> _origItems = const [];
  final TextEditingController _reasonCtrl = TextEditingController();
  bool _loading = true;
  bool _submitting = false;
  late bool _refundCash;
  double _discountRatio = 1.0;
  double _origGrossTotal = 0.0;
  double _prevReturnedAmount = 0.0;
  double _refundableCashCap = 0.0;
  int _curDecimals = 0;

  @override
  void initState() {
    super.initState();
    _refundCash = widget.tx.accountId == null ||
        widget.tx.type == OpType.revenue;
    _loadInvoiceItems();
  }

  @override
  void dispose() {
    _reasonCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadInvoiceItems() async {
    try {
      final repo = ref.read(repoProvider);
      final id = widget.tx.id!;
      final items = await repo.transactionItems(id);
      final prevMap = await repo.returnedQuantitiesForInvoice(id);
      final prevAmount = await repo.returnedAmountForInvoice(id);
      final cashCap = await repo.refundableCashRemainingForInvoice(id);
      final curs = await repo.currencies();
      final curDec = curs
          .firstWhere(
            (c) => c.code == widget.tx.currency,
            orElse: () => kDefaultCurrencies.first,
          )
          .decimal;
      final grossTotal = items.fold<double>(0.0, (s, l) => s + l.total);
      final ratio = SalesReturnMath.invoiceNetRatio(
        invoiceNetAmount: widget.tx.amount,
        originalLines: items,
      );
      if (!mounted) return;
      setState(() {
        _origItems = items;
        _origGrossTotal = grossTotal;
        _discountRatio = ratio;
        _prevReturnedAmount = prevAmount;
        _refundableCashCap = cashCap;
        if (widget.tx.accountId != null &&
            widget.tx.type != OpType.revenue &&
            cashCap <= 1e-6) {
          _refundCash = false;
        }
        _curDecimals = curDec;
        _lines.clear();
        if (items.isEmpty) {
          // في حال كانت الفاتورة مسجلة بدون تفصيل أسطر، ننشئ سطراً يمثل إجمالي الفاتورة
          final key = 'name:${widget.tx.description.trim().toLowerCase()}';
          final prev = prevMap[key] ?? 0;
          final remainingNet =
              (widget.tx.amount - prevAmount).clamp(0.0, widget.tx.amount);
          _lines.add(
            _ReturnLineState(
              originalLine: InvoiceLine(
                name: widget.tx.description.isNotEmpty
                    ? widget.tx.description
                    : 'كامل الفاتورة',
                quantity: 1,
                unitPrice: widget.tx.amount,
              ),
              previouslyReturned: prev > 0 ? prev : (remainingNet <= 0 ? 1 : 0),
              returnQty: remainingNet > 1e-6 && prev < 1 ? 1 - prev : 0,
            ),
          );
        } else {
          for (final l in items) {
            final unitKey = l.itemId != null
                ? 'id:${l.itemId}@${l.unit.trim()}:${l.normalizedUnitFactor}'
                : 'name:${l.name.trim().toLowerCase()}';
            final fallbackKey = l.itemId != null
                ? 'id:${l.itemId}'
                : 'name:${l.name.trim().toLowerCase()}';
            final prev = prevMap[unitKey] ?? prevMap[fallbackKey] ?? 0;
            final rem = (l.quantity - prev) > 0 ? (l.quantity - prev) : 0.0;
            _lines.add(
              _ReturnLineState(
                originalLine: l,
                previouslyReturned: prev,
                discountRatio: ratio,
                returnQty: rem, // افتراضياً محدد للإرجاع السريع مع إمكانية التعديل
              ),
            );
          }
        }
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _loading = false);
      showSnack(context, 'تعذر قراءة أصناف الفاتورة: $e', error: true);
    }
  }

  double get _remainingReturnableAmount => Fmt.roundMoney(
        (widget.tx.amount - _prevReturnedAmount).clamp(0.0, double.infinity),
        _curDecimals,
      );

  bool get _hasInvoiceDiscount =>
      _discountRatio < 1.0 - 1e-6 && _origGrossTotal > widget.tx.amount + 1e-6;

  bool get _isReturningAllRemaining {
    final returnable = _lines.where((l) => l.maxReturnable > 1e-6).toList();
    if (returnable.isEmpty) return false;
    return returnable.every(
      (l) => (l.returnQty - l.maxReturnable).abs() <= 1e-6,
    );
  }

  double get _totalReturnAmount {
    final chosen = _lines
        .where((l) => l.returnQty > 0 && l.returnQty <= l.maxReturnable + 1e-6)
        .map(
          (l) => InvoiceLine(
            itemId: l.originalLine.itemId,
            name: l.originalLine.name,
            unit: l.originalLine.unit,
            unitFactor: l.originalLine.normalizedUnitFactor,
            quantity: l.returnQty,
            unitPrice: l.unitNetPrice,
          ),
        )
        .toList();
    if (chosen.isEmpty) return 0.0;
    if (_origItems.isEmpty) {
      final raw = chosen.fold<double>(0.0, (s, l) => s + l.total);
      return Fmt.roundMoney(raw, _curDecimals)
          .clamp(0.0, _remainingReturnableAmount);
    }
    return SalesReturnMath.resolve(
      invoiceNetAmount: widget.tx.amount,
      prevReturnedAmount: _prevReturnedAmount,
      originalLines: _origItems,
      requestedLines: chosen,
      decimals: _curDecimals,
      isReturningAllRemaining: _isReturningAllRemaining,
    ).returnAmount.clamp(0.0, _remainingReturnableAmount);
  }

  bool get _hasReturnableItems =>
      _lines.any((l) => l.maxReturnable > 0) &&
      _remainingReturnableAmount > 1e-6;

  Future<void> _submitReturn() async {
    final chosen = _lines
        .where((l) => l.returnQty > 0 && l.returnQty <= l.maxReturnable + 1e-6)
        .map(
          (l) => InvoiceLine(
            itemId: l.originalLine.itemId,
            name: l.originalLine.name,
            unit: l.originalLine.unit,
            unitFactor: l.originalLine.normalizedUnitFactor,
            quantity: l.returnQty,
            unitPrice: l.unitNetPrice,
          ),
        )
        .toList();

    if (chosen.isEmpty) {
      showSnack(
        context,
        'يرجى تحديد كمية أكبر من صفر لصنف واحد على الأقل لإتمام المرتجع.',
        error: true,
      );
      return;
    }

    setState(() => _submitting = true);
    try {
      final repo = ref.read(repoProvider);
      await repo.processSalesReturn(
        originalTx: widget.tx,
        returnLines: chosen,
        refundCash: _refundCash,
        reason: _reasonCtrl.text.trim(),
      );

      // تحديث فوري للمخزون وشاشة المبيعات وكافة المزودات المالية
      ref.invalidate(itemsProvider);
      ref.invalidate(inventorySummaryProvider);
      ref.invalidate(txPageProvider);
      ref.invalidate(allAccountsProvider);
      ref.invalidate(summaryProvider);
      bump(ref);

      if (!mounted) return;
      Navigator.pop(context, true);
      showSnack(
        context,
        '✅ تم تسجيل المرتجع بنجاح وإعادة الأصناف المرتجعة إلى شاشة المبيعات والمخزون',
      );
    } catch (e) {
      if (!mounted) return;
      showSnack(context, 'تعذر تنفيذ المرتجع: $e', error: true);
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final invRef = widget.tx.reference.trim().isNotEmpty
        ? widget.tx.reference.trim()
        : '${widget.tx.id ?? ''}';

    return Padding(
      padding: EdgeInsets.only(
        left: 16,
        right: 16,
        top: 4,
        bottom: MediaQuery.viewInsetsOf(context).bottom + 16,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // ترويسة نافذة المرتجع
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: const Color(0xFFD97706).withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: const Icon(
                  Icons.assignment_return_rounded,
                  color: Color(0xFFD97706),
                  size: 22,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'مرتجع مبيعات — فاتورة #$invRef',
                      style: const TextStyle(
                        fontSize: 16.5,
                        fontWeight: FontWeight.w900,
                      ),
                    ),
                    Text(
                      'الأصناف المرتجعة تعود تلقائياً إلى رصيد المبيعات والمخزون',
                      style: TextStyle(
                        fontSize: 12,
                        color: AppColors.text2Of(context),
                      ),
                    ),
                  ],
                ),
              ),
              IconButton(
                onPressed: () => Navigator.pop(context, false),
                icon: const Icon(Icons.close_rounded),
              ),
            ],
          ),
          const SizedBox(height: 10),

          if (_loading)
            const Expanded(
              child: Center(child: CircularProgressIndicator()),
            )
          else if (!_hasReturnableItems)
            const Expanded(
              child: EmptyState(
                icon: Icons.check_circle_outline_rounded,
                title: 'تم إرجاع هذه الفاتورة بالكامل مسبقاً',
                message: 'لا توجد كميات متبقية قابلة للإرجاع في هذه الفاتورة.',
              ),
            )
          else ...[
            if (_hasInvoiceDiscount || _prevReturnedAmount > 0)
              Container(
                margin: const EdgeInsets.only(bottom: 8),
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: const Color(0xFFD97706).withValues(alpha: 0.10),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: const Color(0xFFD97706).withValues(alpha: 0.30),
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (_hasInvoiceDiscount)
                      Text(
                        'صافي الفاتورة بعد الخصم: ${Fmt.money(widget.tx.amount, _curDecimals)} ${widget.tx.currency} '
                        '(خصم ${Fmt.money(_origGrossTotal - widget.tx.amount, _curDecimals)}) — تُحتسب المرتجعات بصافي السعر بعد الخصم',
                        style: const TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    if (_prevReturnedAmount > 0)
                      Padding(
                        padding: EdgeInsets.only(top: _hasInvoiceDiscount ? 2 : 0),
                        child: Text(
                          'مرتجعات سابقة: ${Fmt.money(_prevReturnedAmount, _curDecimals)} ${widget.tx.currency} • '
                          'المتبقي القابل للإرجاع: ${Fmt.money(_remainingReturnableAmount, _curDecimals)} ${widget.tx.currency}',
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w700,
                            color: AppColors.text2Of(context),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            // أزرار سريعة: إرجاع الفاتورة بالكامل / تصفير التحديد
            Row(
              children: [
                FilledButton.tonalIcon(
                  style: FilledButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                  ),
                  onPressed: () {
                    setState(() {
                      for (final l in _lines) {
                        l.returnQty = l.maxReturnable;
                      }
                    });
                  },
                  icon: const Icon(Icons.select_all_rounded, size: 17),
                  label: Text(
                    context.tr('إرجاع الفاتورة بالكامل'),
                    style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w800),
                  ),
                ),
                const SizedBox(width: 8),
                OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                  ),
                  onPressed: () {
                    setState(() {
                      for (final l in _lines) {
                        l.returnQty = 0;
                      }
                    });
                  },
                  icon: const Icon(Icons.deselect_outlined, size: 17),
                  label: Text(
                    context.tr('تصفير الكميات'),
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),

            // قائمة أصناف الفاتورة
            Expanded(
              child: ListView.separated(
                itemCount: _lines.length,
                separatorBuilder: (_, __) => const SizedBox(height: 8),
                itemBuilder: (context, i) {
                  final l = _lines[i];
                  final maxQ = l.maxReturnable;
                  final active = l.returnQty > 0;
                  return Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: active
                          ? AppColors.surfaceOf(context)
                          : AppColors.surfaceOf(context).withValues(alpha: 0.55),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                        color: active
                            ? const Color(0xFFD97706).withValues(alpha: 0.5)
                            : AppColors.borderOf(context),
                      ),
                    ),
                    child: Row(
                      children: [
                        Checkbox(
                          value: active,
                          visualDensity: VisualDensity.compact,
                          onChanged: maxQ <= 0
                              ? null
                              : (v) {
                                  setState(() {
                                    l.returnQty =
                                        (v ?? false) ? maxQ : 0;
                                  });
                                },
                        ),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                l.originalLine.name,
                                style: const TextStyle(
                                  fontWeight: FontWeight.w800,
                                  fontSize: 13.5,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                'المباع: ${Fmt.qty(l.originalLine.quantity)} ${l.originalLine.unit}'
                                '${l.previouslyReturned > 0 ? ' • مرتجع سابق: ${Fmt.qty(l.previouslyReturned)}' : ''}'
                                ' • صافي الوحدة: ${Fmt.money(l.unitNetPrice, _curDecimals)} ${widget.tx.currency}',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  color: AppColors.text2Of(context),
                                ),
                              ),
                            ],
                          ),
                        ),
                        if (maxQ <= 0)
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 4,
                            ),
                            decoration: BoxDecoration(
                              color: Colors.grey.withValues(alpha: 0.15),
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: const Text(
                              'مرتجع بالكامل',
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                          )
                        else
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              IconButton(
                                visualDensity: VisualDensity.compact,
                                iconSize: 20,
                                icon: const Icon(Icons.remove_circle_outline),
                                onPressed: l.returnQty > 0
                                    ? () {
                                        setState(() {
                                          l.returnQty = (l.returnQty - 1)
                                              .clamp(0.0, maxQ);
                                        });
                                      }
                                    : null,
                              ),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 4,
                                ),
                                decoration: BoxDecoration(
                                  color: const Color(0xFFD97706)
                                      .withValues(alpha: 0.12),
                                  borderRadius: BorderRadius.circular(8),
                                ),
                                child: Text(
                                  Fmt.qty(l.returnQty),
                                  style: const TextStyle(
                                    fontWeight: FontWeight.w900,
                                    fontSize: 13.5,
                                  ),
                                ),
                              ),
                              IconButton(
                                visualDensity: VisualDensity.compact,
                                iconSize: 20,
                                icon: const Icon(Icons.add_circle_outline),
                                onPressed: l.returnQty < maxQ
                                    ? () {
                                        setState(() {
                                          l.returnQty = (l.returnQty + 1)
                                              .clamp(0.0, maxQ);
                                        });
                                      }
                                    : null,
                              ),
                            ],
                          ),
                      ],
                    ),
                  );
                },
              ),
            ),

            const SizedBox(height: 8),
            // خيار طريقة التسوية المالية إذا كانت الفاتورة مرتبطة بحساب عميل
            if (widget.tx.accountId != null && widget.tx.type != OpType.revenue)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    SegmentedButton<bool>(
                      segments: [
                        ButtonSegment<bool>(
                          value: false,
                          icon: const Icon(Icons.account_balance_wallet_outlined, size: 17),
                          label: Text(context.tr('خصم من حساب العميل (له)')),
                        ),
                        ButtonSegment<bool>(
                          value: true,
                          enabled: _refundableCashCap > 1e-6,
                          icon: const Icon(Icons.payments_outlined, size: 17),
                          label: Text(context.tr('استرداد نقدي')),
                        ),
                      ],
                      selected: <bool>{
                        _refundableCashCap > 1e-6 ? _refundCash : false,
                      },
                      onSelectionChanged: (s) => setState(() {
                        _refundCash =
                            s.first && _refundableCashCap > 1e-6;
                      }),
                    ),
                    if (_refundableCashCap <= 1e-6)
                      Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: Text(
                          'فاتورة آجلة بدون دفعة نقدية — يُخصم المرتجع من حساب العميل.',
                          style: TextStyle(
                            fontSize: 11.5,
                            color: AppColors.text2Of(context),
                          ),
                        ),
                      )
                    else if (_refundCash &&
                        _totalReturnAmount > _refundableCashCap + 1e-6)
                      Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: Text(
                          'الحد الأقصى للاسترداد النقدي ${Fmt.money(_refundableCashCap, _curDecimals)} ${widget.tx.currency}، والمتبقي (${Fmt.money(_totalReturnAmount - _refundableCashCap, _curDecimals)}) سيُخصم تلقائياً من ذمة العميل.',
                          style: const TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w700,
                            color: Color(0xFFD97706),
                          ),
                        ),
                      ),
                  ],
                ),
              ),

            TextField(
              controller: _reasonCtrl,
              decoration: InputDecoration(
                isDense: true,
                hintText: context.tr('سبب الإرجاع أو ملاحظة (اختياري)...'),
                prefixIcon: const Icon(Icons.notes_rounded, size: 18),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
              ),
            ),
            const SizedBox(height: 10),

            // ملخص المبلغ وزر التأكيد
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: AppColors.surfaceOf(context),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: AppColors.borderOf(context)),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'إجمالي قيمة المرتجع',
                          style: TextStyle(
                            fontSize: 11.5,
                            color: AppColors.text2Of(context),
                          ),
                        ),
                        Text(
                          '${Fmt.money(_totalReturnAmount, _curDecimals)} ${widget.tx.currency}',
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w900,
                            color: AppColors.dangerOf(context),
                          ),
                        ),
                      ],
                    ),
                  ),
                  FilledButton.icon(
                    style: FilledButton.styleFrom(
                      backgroundColor: AppColors.primaryOf(context),
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 18,
                        vertical: 12,
                      ),
                    ),
                    onPressed: _submitting ? null : _submitReturn,
                    icon: _submitting
                        ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: Colors.white,
                            ),
                          )
                        : const Icon(Icons.assignment_return_rounded, size: 19),
                    label: Text(
                      context.tr('تأكيد المرتجع وإعادة الأصناف'),
                      style: const TextStyle(
                        fontWeight: FontWeight.w900,
                        fontSize: 13.5,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// نتيجة فحص حد الائتمان للعميل قبل تأكيد فاتورة آجلة.
class _CreditCheck {
  final double limit;
  final double currentDebt;
  final double remaining;
  final bool exceeded;
  const _CreditCheck({
    required this.limit,
    required this.currentDebt,
    required this.remaining,
    required this.exceeded,
  });
}

/// زرا «+00» و«+000» المدمجان في حقول المبالغ لتسريع الإدخال.
class _ZeroButtons extends StatelessWidget {
  final TextEditingController controller;
  final VoidCallback onChanged;
  const _ZeroButtons({required this.controller, required this.onChanged});

  void _append(String zeros) {
    final raw = ThousandsFormatter.strip(controller.text);
    if (raw.isEmpty || raw == '0' || raw.contains('.')) return;
    controller.value = const ThousandsFormatter().formatEditUpdate(
      controller.value,
      TextEditingValue(text: '$raw$zeros'),
    );
    Sfx.click();
    onChanged();
  }

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        TextButton(
          style: TextButton.styleFrom(
            minimumSize: const Size(38, 32),
            padding: const EdgeInsets.symmetric(horizontal: 6),
          ),
          onPressed: () => _append('00'),
          child: const Text('+00',
              style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800)),
        ),
        TextButton(
          style: TextButton.styleFrom(
            minimumSize: const Size(38, 32),
            padding: const EdgeInsets.symmetric(horizontal: 6),
          ),
          onPressed: () => _append('000'),
          child: const Text('+000',
              style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800)),
        ),
      ],
    );
  }
}

enum _SalesRangePreset { today, week, month, custom }

/// شاشة مستقلة وكاملة لتقارير وملخص مبيعات نقطة البيع مع مخطط بياني زمني وفلاتر متقدمة
/// محمية بصلاحية `can_view_sales_summary`.
class _PosSalesSummarySheet extends ConsumerStatefulWidget {
  const _PosSalesSummarySheet();

  @override
  ConsumerState<_PosSalesSummarySheet> createState() =>
      _PosSalesSummarySheetState();
}

class _PosSalesSummarySheetState extends ConsumerState<_PosSalesSummarySheet> {
  _SalesRangePreset _preset = _SalesRangePreset.today;
  DateTimeRange? _customRange;
  bool _loading = true;
  Map<String, dynamic> _data = const {};

  // الفلاتر المتعددة (Multi-dimensional filters)
  String _invoiceType = 'all'; // 'all' | 'sale' | 'return'
  String _paymentKind = 'all'; // 'all' | 'cash' | 'credit'
  String _selectedCurrency = 'all';
  int? _selectedSectionId;
  int? _selectedCategoryId;
  int? _selectedItemId;
  String? _selectedDeviceId;
  int? _selectedUserId;
  String _breakdownTab = 'timeline'; // 'timeline' | 'section' | 'category' | 'item' | 'device' | 'user'
  int? _selectedTimelineIndex;

  @override
  void initState() {
    super.initState();
    _load();
  }

  (DateTime, DateTime) _effectiveDates() {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    switch (_preset) {
      case _SalesRangePreset.today:
        return (today, today);
      case _SalesRangePreset.week:
        final start = today.subtract(const Duration(days: 6));
        return (start, today);
      case _SalesRangePreset.month:
        final start = DateTime(now.year, now.month, 1);
        return (start, today);
      case _SalesRangePreset.custom:
        if (_customRange != null) {
          return (_customRange!.start, _customRange!.end);
        }
        return (today, today);
    }
  }

  Future<void> _load() async {
    setState(() => _loading = true);
    try {
      final repo = ref.read(repoProvider);
      final (from, to) = _effectiveDates();
      final res = await repo.posSalesSummary(
        from: from,
        to: to,
        sectionId: _selectedSectionId,
        categoryId: _selectedCategoryId,
        itemId: _selectedItemId,
        deviceId: _selectedDeviceId,
        userId: _selectedUserId,
        paymentKind: _paymentKind,
        invoiceType: _invoiceType,
        currency: _selectedCurrency == 'all' ? null : _selectedCurrency,
      );
      if (!mounted) return;
      final tl = (res['timeline'] as List?) ?? const [];
      setState(() {
        _data = res;
        _selectedTimelineIndex = tl.isNotEmpty ? tl.length - 1 : null;
        _loading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _loading = false);
    }
  }

  Future<void> _pickCustomRange() async {
    final now = DateTime.now();
    final picked = await showDateRangePicker(
      context: context,
      firstDate: DateTime(2020),
      lastDate: DateTime(now.year + 1),
      initialDateRange: _customRange ??
          DateTimeRange(
            start: now.subtract(const Duration(days: 7)),
            end: now,
          ),
    );
    if (picked == null || !mounted) return;
    setState(() {
      _customRange = picked;
      _preset = _SalesRangePreset.custom;
    });
    await _load();
  }

  void _resetAllFilters() {
    setState(() {
      _invoiceType = 'all';
      _paymentKind = 'all';
      _selectedCurrency = 'all';
      _selectedSectionId = null;
      _selectedCategoryId = null;
      _selectedItemId = null;
      _selectedDeviceId = null;
      _selectedUserId = null;
    });
    _load();
  }

  bool get _hasActiveFilters =>
      _invoiceType != 'all' ||
      _paymentKind != 'all' ||
      _selectedCurrency != 'all' ||
      _selectedSectionId != null ||
      _selectedCategoryId != null ||
      _selectedItemId != null ||
      _selectedDeviceId != null ||
      _selectedUserId != null;

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final allowed = _data['allowed'] == true;
    final isOwner = (ref.watch(isOwnerProvider).valueOrNull ?? false) &&
        (_data['isOwner'] == true);
    final invoiceCount = (_data['invoiceCount'] as int?) ?? 0;
    final returnCount = (_data['returnCount'] as int?) ?? 0;
    final grossByCur =
        (_data['grossByCurrency'] as Map<String, double>?) ?? const {};
    final returnsByCur =
        (_data['returnsByCurrency'] as Map<String, double>?) ?? const {};
    final netByCur =
        (_data['netByCurrency'] as Map<String, double>?) ?? const {};
    final cashByCur =
        (_data['cashByCurrency'] as Map<String, double>?) ?? const {};
    final creditByCur =
        (_data['creditByCurrency'] as Map<String, double>?) ?? const {};
    final isRestaurant = ref.watch(isRestaurantActivityProvider);
    final accountingMode = ref.watch(restaurantAccountingModeProvider);
    final showProfit = isOwner && (!isRestaurant || accountingMode);
    final showCategoryBreakdown = !isRestaurant || accountingMode;
    final profitByCur = showProfit
        ? ((_data['profitByCurrency'] as Map<String, double>?) ?? const {})
        : const <String, double>{};
    final currencies = {
      ...grossByCur.keys,
      ...netByCur.keys,
      ...returnsByCur.keys,
    }.toList();
    final availableCurrencies =
        ((_data['availableCurrencies'] as List?) ?? const [])
            .map((e) => '$e')
            .toList();
    final availableSections =
        ((_data['availableSections'] as List?) ?? const [])
            .whereType<Map>()
            .map((m) => Map<String, Object?>.from(m))
            .toList();
    final availableCategories =
        ((_data['availableCategories'] as List?) ?? const [])
            .whereType<Map>()
            .map((m) => Map<String, Object?>.from(m))
            .toList();
    final availableItems = ((_data['availableItems'] as List?) ?? const [])
        .whereType<Map>()
        .map((m) => Map<String, Object?>.from(m))
        .toList();
    final availableDevices = ((_data['availableDevices'] as List?) ?? const [])
        .whereType<Map>()
        .map((m) => Map<String, Object?>.from(m))
        .toList();
    final availableUsers = ((_data['availableUsers'] as List?) ?? const [])
        .whereType<Map>()
        .map((m) => Map<String, Object?>.from(m))
        .toList();
    final timeline = ((_data['timeline'] as List?) ?? const [])
        .whereType<Map>()
        .map((m) => Map<String, Object?>.from(m))
        .toList();
    final bySection = ((_data['bySection'] as List?) ?? const [])
        .whereType<Map>()
        .map((m) => Map<String, Object?>.from(m))
        .toList();
    final byCategory = ((_data['byCategory'] as List?) ?? const [])
        .whereType<Map>()
        .map((m) => Map<String, Object?>.from(m))
        .toList();
    final byItem = ((_data['byItem'] as List?) ?? const [])
        .whereType<Map>()
        .map((m) => Map<String, Object?>.from(m))
        .toList();
    final byDevice = ((_data['byDevice'] as List?) ?? const [])
        .whereType<Map>()
        .map((m) => Map<String, Object?>.from(m))
        .toList();
    final byUser = ((_data['byUser'] as List?) ?? const [])
        .whereType<Map>()
        .map((m) => Map<String, Object?>.from(m))
        .toList();
    final invoices = ((_data['invoices'] as List?) ?? const [])
        .whereType<Map>()
        .map((m) => Map<String, Object?>.from(m))
        .toList();

    final (from, to) = _effectiveDates();
    final rangeLabel =
        '${from.year}-${from.month.toString().padLeft(2, '0')}-${from.day.toString().padLeft(2, '0')}'
        ' ← '
        '${to.year}-${to.month.toString().padLeft(2, '0')}-${to.day.toString().padLeft(2, '0')}';

    return Scaffold(
      backgroundColor: AppColors.bgOf(context),
      appBar: AppBar(
        title: Text(
          l10n.tr(
            'ملخص وتقارير مبيعات نقطة البيع',
            'POS Sales Summary & Analytics',
          ),
          style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w900),
        ),
        actions: [
          if (_hasActiveFilters)
            TextButton.icon(
              onPressed: _resetAllFilters,
              icon: const Icon(Icons.filter_alt_off_rounded, size: 18),
              label: Text(l10n.tr('مسح الفلاتر', 'Clear Filters')),
            ),
          IconButton(
            tooltip: l10n.tr('تحديث', 'Refresh'),
            onPressed: _load,
            icon: const Icon(Icons.refresh_rounded),
          ),
        ],
      ),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 10, 14, 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // 1) شريط التاريخ السريع
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    ChoiceChip(
                      label: Text(l10n.tr('اليوم', 'Today')),
                      selected: _preset == _SalesRangePreset.today,
                      onSelected: (_) {
                        setState(() => _preset = _SalesRangePreset.today);
                        _load();
                      },
                    ),
                    const SizedBox(width: 8),
                    ChoiceChip(
                      label: Text(l10n.tr('هذا الأسبوع', 'This Week')),
                      selected: _preset == _SalesRangePreset.week,
                      onSelected: (_) {
                        setState(() => _preset = _SalesRangePreset.week);
                        _load();
                      },
                    ),
                    const SizedBox(width: 8),
                    ChoiceChip(
                      label: Text(l10n.tr('هذا الشهر', 'This Month')),
                      selected: _preset == _SalesRangePreset.month,
                      onSelected: (_) {
                        setState(() => _preset = _SalesRangePreset.month);
                        _load();
                      },
                    ),
                    const SizedBox(width: 8),
                    ActionChip(
                      avatar: const Icon(Icons.date_range_rounded, size: 17),
                      label: Text(
                        _preset == _SalesRangePreset.custom
                            ? '${l10n.tr('نطاق مخصص', 'Custom')} ($rangeLabel)'
                            : l10n.tr(
                                'تحديد نطاق تاريخ مخصص',
                                'Custom Date Range',
                              ),
                      ),
                      onPressed: _pickCustomRange,
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 8),
              // 2) شريط الفلاتر المتعددة (طريقة الدفع، نوع الفاتورة، العملة، التصنيف، الجهاز، الكاشير)
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    ChoiceChip(
                      label: Text(l10n.tr('الكل', 'All')),
                      selected: _paymentKind == 'all' && _invoiceType == 'all',
                      onSelected: (_) {
                        setState(() {
                          _paymentKind = 'all';
                          _invoiceType = 'all';
                        });
                        _load();
                      },
                    ),
                    const SizedBox(width: 6),
                    ChoiceChip(
                      label: Text(l10n.tr('نقداً', 'Cash')),
                      selected: _paymentKind == 'cash',
                      onSelected: (v) {
                        setState(() => _paymentKind = v ? 'cash' : 'all');
                        _load();
                      },
                    ),
                    const SizedBox(width: 6),
                    ChoiceChip(
                      label: Text(l10n.tr('آجل', 'Credit')),
                      selected: _paymentKind == 'credit',
                      onSelected: (v) {
                        setState(() => _paymentKind = v ? 'credit' : 'all');
                        _load();
                      },
                    ),
                    if (availableCurrencies.length > 1) ...[
                      const SizedBox(width: 8),
                      DropdownButtonHideUnderline(
                        child: DropdownButton<String>(
                          value: availableCurrencies.contains(_selectedCurrency)
                              ? _selectedCurrency
                              : 'all',
                          isDense: true,
                          items: [
                            DropdownMenuItem(
                              value: 'all',
                              child: Text(l10n.tr('كل العملات', 'All Currencies')),
                            ),
                            for (final c in availableCurrencies)
                              DropdownMenuItem(value: c, child: Text(c)),
                          ],
                          onChanged: (v) {
                            setState(() => _selectedCurrency = v ?? 'all');
                            _load();
                          },
                        ),
                      ),
                    ],
                    if (availableSections.isNotEmpty) ...[
                      const SizedBox(width: 8),
                      DropdownButtonHideUnderline(
                        child: DropdownButton<int?>(
                          value: availableSections
                                  .any((s) => s['id'] == _selectedSectionId)
                              ? _selectedSectionId
                              : null,
                          hint: Text(l10n.tr('القسم', 'Section')),
                          isDense: true,
                          items: [
                            DropdownMenuItem<int?>(
                              value: null,
                              child: Text(l10n.tr('كل الأقسام', 'All Sections')),
                            ),
                            for (final s in availableSections)
                              DropdownMenuItem<int?>(
                                value: s['id'] as int?,
                                child: Text('${s['name'] ?? ''}'),
                              ),
                          ],
                          onChanged: (v) {
                            setState(() {
                              _selectedSectionId = v;
                              _selectedCategoryId = null;
                              _selectedItemId = null;
                            });
                            _load();
                          },
                        ),
                      ),
                    ],
                    if (showCategoryBreakdown && availableCategories.isNotEmpty) ...[
                      const SizedBox(width: 8),
                      DropdownButtonHideUnderline(
                        child: DropdownButton<int?>(
                          value: availableCategories
                                  .any((c) => c['id'] == _selectedCategoryId)
                              ? _selectedCategoryId
                              : null,
                          hint: Text(l10n.tr('الفئة', 'Category')),
                          isDense: true,
                          items: [
                            DropdownMenuItem<int?>(
                              value: null,
                              child:
                                  Text(l10n.tr('كل الفئات', 'All Categories')),
                            ),
                            for (final c in availableCategories.where((c) =>
                                _selectedSectionId == null ||
                                c['sectionId'] == _selectedSectionId))
                              DropdownMenuItem<int?>(
                                value: c['id'] as int?,
                                child: Text('${c['name'] ?? ''}'),
                              ),
                          ],
                          onChanged: (v) {
                            setState(() {
                              _selectedCategoryId = v;
                              _selectedItemId = null;
                            });
                            _load();
                          },
                        ),
                      ),
                    ],
                    if (availableItems.isNotEmpty) ...[
                      const SizedBox(width: 8),
                      DropdownButtonHideUnderline(
                        child: DropdownButton<int?>(
                          value: availableItems
                                  .any((it) => it['id'] == _selectedItemId)
                              ? _selectedItemId
                              : null,
                          hint: Text(l10n.tr('الصنف', 'Product')),
                          isDense: true,
                          items: [
                            DropdownMenuItem<int?>(
                              value: null,
                              child: Text(l10n.tr('كل الأصناف', 'All Products')),
                            ),
                            for (final it in availableItems.where((it) =>
                                (_selectedSectionId == null ||
                                    it['sectionId'] == _selectedSectionId) &&
                                (_selectedCategoryId == null ||
                                    it['categoryId'] == _selectedCategoryId)))
                              DropdownMenuItem<int?>(
                                value: it['id'] as int?,
                                child: Text('${it['name'] ?? ''}'),
                              ),
                          ],
                          onChanged: (v) {
                            setState(() => _selectedItemId = v);
                            _load();
                          },
                        ),
                      ),
                    ],
                    if (availableDevices.isNotEmpty) ...[
                      const SizedBox(width: 8),
                      DropdownButtonHideUnderline(
                        child: DropdownButton<String?>(
                          value: availableDevices
                                  .any((d) => d['id'] == _selectedDeviceId)
                              ? _selectedDeviceId
                              : null,
                          hint: Text(l10n.tr('الجهاز', 'Device')),
                          isDense: true,
                          items: [
                            DropdownMenuItem<String?>(
                              value: null,
                              child: Text(l10n.tr('كل الأجهزة', 'All Devices')),
                            ),
                            for (final d in availableDevices)
                              DropdownMenuItem<String?>(
                                value: '${d['id'] ?? ''}',
                                child: Text('${d['name'] ?? ''}'),
                              ),
                          ],
                          onChanged: (v) {
                            setState(() => _selectedDeviceId = v);
                            _load();
                          },
                        ),
                      ),
                    ],
                    if (availableUsers.isNotEmpty) ...[
                      const SizedBox(width: 8),
                      DropdownButtonHideUnderline(
                        child: DropdownButton<int?>(
                          value: availableUsers
                                  .any((u) => u['id'] == _selectedUserId)
                              ? _selectedUserId
                              : null,
                          hint: Text(l10n.tr('الكاشير', 'Cashier')),
                          isDense: true,
                          items: [
                            DropdownMenuItem<int?>(
                              value: null,
                              child: Text(
                                l10n.tr('كل الموظفين', 'All Staff'),
                              ),
                            ),
                            for (final u in availableUsers)
                              DropdownMenuItem<int?>(
                                value: u['id'] as int?,
                                child: Text('${u['name'] ?? ''}'),
                              ),
                          ],
                          onChanged: (v) {
                            setState(() => _selectedUserId = v);
                            _load();
                          },
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(height: 10),
              if (_loading)
                const Expanded(
                  child: Center(child: CircularProgressIndicator()),
                )
              else if (!allowed)
                Expanded(
                  child: EmptyState(
                    icon: Icons.lock_outline_rounded,
                    title: l10n.tr(
                      'صلاحية عرض ملخص المبيعات غير مفعّلة لهذا الحساب',
                      'Sales summary permission is not enabled for this account',
                    ),
                    message: l10n.tr(
                      'يمكن لمدير المنشأة تفعيل صلاحية «عرض ملخص وتقارير المبيعات» من إدارة الصلاحيات.',
                      'The workspace manager can enable sales summary access in permissions management.',
                    ),
                  ),
                )
              else
                Expanded(
                  child: ListView(
                    children: [
                      // 3) البطاقات الإحصائية التفاعلية القابلة للضغط (عدد فواتير البيع / فواتير المرتجع)
                      Row(
                        children: [
                          Expanded(
                            child: InkWell(
                              borderRadius: BorderRadius.circular(14),
                              onTap: () {
                                setState(() {
                                  _invoiceType =
                                      _invoiceType == 'sale' ? 'all' : 'sale';
                                  _breakdownTab = 'timeline';
                                });
                                _load();
                              },
                              child: Container(
                                decoration: BoxDecoration(
                                  borderRadius: BorderRadius.circular(14),
                                  border: Border.all(
                                    color: _invoiceType == 'sale'
                                        ? AppColors.primaryOf(context)
                                        : Colors.transparent,
                                    width: 2,
                                  ),
                                ),
                                child: StatCard(
                                  title: l10n.tr(
                                    'عدد فواتير البيع',
                                    'Sales Invoices',
                                  ),
                                  value: '$invoiceCount',
                                  icon: Icons.receipt_long_rounded,
                                  color: AppColors.primaryOf(context),
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: InkWell(
                              borderRadius: BorderRadius.circular(14),
                              onTap: () {
                                setState(() {
                                  _invoiceType = _invoiceType == 'return'
                                      ? 'all'
                                      : 'return';
                                  _breakdownTab = 'timeline';
                                });
                                _load();
                              },
                              child: Container(
                                decoration: BoxDecoration(
                                  borderRadius: BorderRadius.circular(14),
                                  border: Border.all(
                                    color: _invoiceType == 'return'
                                        ? const Color(0xFFD97706)
                                        : Colors.transparent,
                                    width: 2,
                                  ),
                                ),
                                child: StatCard(
                                  title: l10n.tr(
                                    'فواتير المرتجع',
                                    'Return Invoices',
                                  ),
                                  value: '$returnCount',
                                  icon: Icons.assignment_return_rounded,
                                  color: const Color(0xFFD97706),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      if (currencies.isEmpty && invoices.isEmpty)
                        EmptyState(
                          icon: Icons.receipt_long_outlined,
                          title: l10n.tr(
                            'لا توجد فواتير مبيعات مطابقة في هذه الفترة',
                            'No matching sales invoices in this period',
                          ),
                          message: l10n.tr(
                            'اختر فترة زمنية أخرى أو عدّل الفلاتر لعرض إحصائيات الفواتير.',
                            'Choose another date range or adjust filters to view invoice statistics.',
                          ),
                        )
                      else ...[
                        // بطاقة إجمالي / صافي الأرباح — حصرية لمدير المنشأة فقط ومخفية تماماً عن الأعضاء
                        if (showProfit && currencies.isNotEmpty)
                          Container(
                            margin: const EdgeInsets.only(bottom: 12),
                            padding: const EdgeInsets.all(14),
                            decoration: BoxDecoration(
                              gradient: LinearGradient(
                                begin: Alignment.topRight,
                                end: Alignment.bottomLeft,
                                colors: [
                                  const Color(0xFF059669)
                                      .withValues(alpha: 0.14),
                                  const Color(0xFF0EA5E9)
                                      .withValues(alpha: 0.08),
                                ],
                              ),
                              borderRadius: BorderRadius.circular(16),
                              border: Border.all(
                                color: const Color(0xFF059669)
                                    .withValues(alpha: 0.35),
                              ),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                Row(
                                  children: [
                                    const Icon(
                                      Icons.insights_rounded,
                                      color: Color(0xFF059669),
                                      size: 20,
                                    ),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: Text(
                                        l10n.tr(
                                          'إجمالي / صافي الأرباح',
                                          'Total / Net Profit',
                                        ),
                                        style: const TextStyle(
                                          fontWeight: FontWeight.w900,
                                          fontSize: 14.5,
                                        ),
                                      ),
                                    ),
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 8,
                                        vertical: 3,
                                      ),
                                      decoration: BoxDecoration(
                                        color: const Color(0xFF059669)
                                            .withValues(alpha: 0.16),
                                        borderRadius: BorderRadius.circular(8),
                                      ),
                                      child: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          const Icon(
                                            Icons.admin_panel_settings_outlined,
                                            size: 13,
                                            color: Color(0xFF047857),
                                          ),
                                          const SizedBox(width: 4),
                                          Text(
                                            l10n.tr('للمدير فقط', 'Owner Only'),
                                            style: const TextStyle(
                                              fontSize: 10.5,
                                              fontWeight: FontWeight.w800,
                                              color: Color(0xFF047857),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 10),
                                for (final code in currencies) ...[
                                  () {
                                    final prof = profitByCur[code] ?? 0.0;
                                    final isNeg = prof < 0;
                                    return Padding(
                                      padding: const EdgeInsets.only(bottom: 4),
                                      child: Row(
                                        mainAxisAlignment:
                                            MainAxisAlignment.spaceBetween,
                                        children: [
                                          Text(
                                            '${l10n.tr('صافي الربح', 'Net Profit')} ($code)',
                                            style: TextStyle(
                                              fontSize: 12.5,
                                              fontWeight: FontWeight.w700,
                                              color: AppColors.text2Of(context),
                                            ),
                                          ),
                                          Text(
                                            '${Fmt.money(prof)} $code',
                                            style: TextStyle(
                                              fontSize: 18,
                                              fontWeight: FontWeight.w900,
                                              color: isNeg
                                                  ? AppColors.dangerOf(context)
                                                  : const Color(0xFF059669),
                                            ),
                                          ),
                                        ],
                                      ),
                                    );
                                  }(),
                                ],
                                const SizedBox(height: 4),
                                Text(
                                  l10n.tr(
                                    'يُحسب من فرق سعر البيع وتكلفة الصنف مع خصم المرتجعات والخصومات ضمن الفلاتر الحالية.',
                                    'Calculated from sale price minus item cost after returns & discounts.',
                                  ),
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: AppColors.text2Of(context),
                                  ),
                                ),
                              ],
                            ),
                          ),

                        // ملخص العملات (صافي المبيعات، نقداً، آجل، المرتجعات)
                        for (final code in currencies) ...[
                          Container(
                            margin: const EdgeInsets.only(bottom: 12),
                            padding: const EdgeInsets.all(14),
                            decoration: BoxDecoration(
                              color: AppColors.surfaceOf(context),
                              borderRadius: BorderRadius.circular(16),
                              border:
                                  Border.all(color: AppColors.borderOf(context)),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                Row(
                                  children: [
                                    Icon(
                                      Icons.trending_up_rounded,
                                      color: AppColors.primaryOf(context),
                                    ),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: Text(
                                        '${l10n.tr('صافي المبيعات', 'Net Sales')} ($code)',
                                        style: const TextStyle(
                                          fontWeight: FontWeight.w900,
                                          fontSize: 14.5,
                                        ),
                                      ),
                                    ),
                                    () {
                                      final netVal = netByCur[code] ?? 0;
                                      return Text(
                                        '${Fmt.money(netVal)} $code',
                                        style: TextStyle(
                                          fontWeight: FontWeight.w900,
                                          fontSize: 18,
                                          color: netVal < 0
                                              ? AppColors.dangerOf(context)
                                              : AppColors.textOf(context),
                                        ),
                                      );
                                    }(),
                                  ],
                                ),
                                const Divider(height: 20),
                                Row(
                                  children: [
                                    Expanded(
                                      child: Text(
                                        '${l10n.tr('نقداً', 'Cash')}: ${Fmt.money(cashByCur[code] ?? 0)} $code',
                                        style: TextStyle(
                                          fontSize: 12.5,
                                          fontWeight: FontWeight.w700,
                                          color: AppColors.greenOf(context),
                                        ),
                                      ),
                                    ),
                                    Expanded(
                                      child: Text(
                                        '${l10n.tr('آجل', 'Credit')}: ${Fmt.money(creditByCur[code] ?? 0)} $code',
                                        style: TextStyle(
                                          fontSize: 12.5,
                                          fontWeight: FontWeight.w700,
                                          color: AppColors.dangerOf(context),
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                                if ((returnsByCur[code] ?? 0) > 0) ...[
                                  const SizedBox(height: 6),
                                  Text(
                                    '${l10n.tr('إجمالي قبل المرتجع', 'Gross')}: ${Fmt.money(grossByCur[code] ?? 0)} $code • ${l10n.tr('المرتجعات', 'Returns')}: ${Fmt.money(returnsByCur[code] ?? 0)} $code',
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      color: AppColors.text2Of(context),
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ],
                        // 4) المخطط البياني الزمني وتبويبات التحليل بالنسب المئوية (%)
                        Container(
                          margin: const EdgeInsets.only(bottom: 12),
                          padding: const EdgeInsets.all(14),
                          decoration: BoxDecoration(
                            color: AppColors.surfaceOf(context),
                            borderRadius: BorderRadius.circular(16),
                            border:
                                Border.all(color: AppColors.borderOf(context)),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              SingleChildScrollView(
                                scrollDirection: Axis.horizontal,
                                child: Row(
                                  children: [
                                    for (final tab in [
                                      (
                                        'timeline',
                                        l10n.tr(
                                          'المخطط الزمني (%)',
                                          'Timeline (%)',
                                        ),
                                        Icons.timeline_rounded
                                      ),
                                      (
                                        'section',
                                        l10n.tr('حسب القسم (%)', 'By Section (%)'),
                                        Icons.storefront_outlined
                                      ),
                                      if (showCategoryBreakdown)
                                        (
                                          'category',
                                          l10n.tr(
                                            'حسب الفئة (%)',
                                            'By Category (%)',
                                          ),
                                          Icons.category_outlined
                                        ),
                                      (
                                        'item',
                                        l10n.tr('حسب الصنف (%)', 'By Product (%)'),
                                        Icons.inventory_2_outlined
                                      ),
                                      (
                                        'device',
                                        l10n.tr('حسب الجهاز (%)', 'By Device (%)'),
                                        Icons.devices_rounded
                                      ),
                                      (
                                        'user',
                                        l10n.tr('حسب الموظف (%)', 'By Staff (%)'),
                                        Icons.person_outline_rounded
                                      ),
                                    ])
                                      Padding(
                                        padding:
                                            const EdgeInsetsDirectional.only(
                                          end: 6,
                                        ),
                                        child: ChoiceChip(
                                          avatar: Icon(tab.$3, size: 15),
                                          label: Text(tab.$2),
                                          selected: _breakdownTab == tab.$1,
                                          onSelected: (_) => setState(
                                            () => _breakdownTab = tab.$1,
                                          ),
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                              const SizedBox(height: 12),
                              if (_breakdownTab == 'timeline' ||
                                  (!showCategoryBreakdown &&
                                      _breakdownTab == 'category'))
                                _buildTimelineChart(
                                  context,
                                  timeline,
                                  l10n,
                                  isOwner: showProfit,
                                )
                              else if (_breakdownTab == 'section')
                                _buildPercentageList(context, bySection, l10n)
                              else if (showCategoryBreakdown &&
                                  _breakdownTab == 'category')
                                _buildPercentageList(context, byCategory, l10n)
                              else if (_breakdownTab == 'item')
                                _buildPercentageList(context, byItem, l10n)
                              else if (_breakdownTab == 'device')
                                _buildPercentageList(context, byDevice, l10n)
                              else
                                _buildPercentageList(context, byUser, l10n),
                            ],
                          ),
                        ),
                        // 5) قائمة الفواتير المطابقة (عند النقر على عدد فواتير البيع أو المرتجع أو الفلترة)
                        if (invoices.isNotEmpty) ...[
                          Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 4,
                              vertical: 6,
                            ),
                            child: Text(
                              '${l10n.tr('سجل الفواتير التفصيلي', 'Detailed Invoices')} (${invoices.length})',
                              style: const TextStyle(
                                fontWeight: FontWeight.w900,
                                fontSize: 14,
                              ),
                            ),
                          ),
                          for (final inv in invoices.take(60))
                            Container(
                              margin: const EdgeInsets.only(bottom: 8),
                              padding: const EdgeInsets.all(12),
                              decoration: BoxDecoration(
                                color: AppColors.surfaceOf(context),
                                borderRadius: BorderRadius.circular(12),
                                border: Border.all(
                                  color: AppColors.borderOf(context),
                                ),
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    children: [
                                      Icon(
                                        inv['isReturn'] == true
                                            ? Icons.assignment_return_rounded
                                            : Icons.receipt_long_rounded,
                                        size: 18,
                                        color: inv['isReturn'] == true
                                            ? const Color(0xFFD97706)
                                            : AppColors.primaryOf(context),
                                      ),
                                      const SizedBox(width: 6),
                                      Expanded(
                                        child: Text(
                                          '#${inv['reference'] ?? inv['id']} • ${inv['accountName'] ?? ''}',
                                          style: const TextStyle(
                                            fontWeight: FontWeight.w800,
                                            fontSize: 13,
                                          ),
                                        ),
                                      ),
                                      Text(
                                        '${Fmt.money((inv['amount'] as num?)?.toDouble() ?? 0)} ${inv['currency'] ?? ''}',
                                        style: TextStyle(
                                          fontWeight: FontWeight.w900,
                                          fontSize: 13.5,
                                          color: AppColors.textOf(context),
                                        ),
                                      ),
                                    ],
                                  ),
                                  if ('${inv['itemsSummary'] ?? ''}'
                                      .trim()
                                      .isNotEmpty) ...[
                                    const SizedBox(height: 4),
                                    Text(
                                      '${inv['itemsSummary']}',
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        color: AppColors.text2Of(context),
                                      ),
                                    ),
                                  ],
                                  const SizedBox(height: 4),
                                  Text(
                                    '${(inv['date'] as String? ?? '').replaceFirst('T', ' ').split('.').first} • ${inv['deviceName'] ?? ''} • ${inv['userName'] ?? ''}',
                                    style: TextStyle(
                                      fontSize: 10.5,
                                      color: AppColors.text3Of(context),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                        ],
                      ],
                    ],
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildTimelineChart(
    BuildContext context,
    List<Map<String, Object?>> timeline,
    L10n l10n, {
    required bool isOwner,
  }) {
    if (timeline.isEmpty) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 16),
        child: Center(
          child: Text(
            l10n.tr('لا توجد بيانات زمنية في هذه الفترة', 'No timeline data'),
            style: TextStyle(color: AppColors.text2Of(context), fontSize: 12),
          ),
        ),
      );
    }

    final isRetFocus = _invoiceType == 'return';
    final values = <double>[
      for (final r in timeline)
        ((isRetFocus ? r['returns'] : r['net']) as num?)?.toDouble() ?? 0.0,
    ];
    final returnValues = <double>[
      for (final r in timeline) ((r['returns']) as num?)?.toDouble() ?? 0.0,
    ];
    final hasAnyReturns = !isRetFocus && returnValues.any((v) => v > 0);
    final selIdx = (_selectedTimelineIndex != null &&
            _selectedTimelineIndex! >= 0 &&
            _selectedTimelineIndex! < timeline.length)
        ? _selectedTimelineIndex!
        : (timeline.length - 1);
    final selRow = timeline[selIdx];
    final selLabel = '${selRow['label'] ?? ''}';
    final selSales = ((selRow['sales'] as num?) ?? 0).toDouble();
    final selReturns = ((selRow['returns'] as num?) ?? 0).toDouble();
    final selNet = ((selRow['net'] as num?) ?? 0).toDouble();
    final selCount = ((selRow['count'] as num?) ?? 0).toInt();
    final selRetCount = ((selRow['returnCount'] as num?) ?? 0).toInt();
    final selPct = ((selRow['percent'] as num?) ?? 0).toDouble();
    final selDelta = ((selRow['delta'] as num?) ?? 0).toDouble();
    final selDeltaPct = (selRow['deltaPercent'] as num?)?.toDouble();
    final selProfit = isOwner ? (selRow['profit'] as num?)?.toDouble() : null;

    final primaryColor =
        isRetFocus ? const Color(0xFFD97706) : AppColors.primaryOf(context);
    const returnLineColor = Color(0xFFD97706);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // بطاقة تفاصيل النقطة المحددة باللمس مع سهم ونسبة التغير
        Container(
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: AppColors.surface2Of(context),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: AppColors.borderOf(context)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(Icons.touch_app_outlined,
                      size: 15, color: primaryColor),
                  const SizedBox(width: 6),
                  Text(
                    selLabel,
                    style: const TextStyle(
                      fontWeight: FontWeight.w900,
                      fontSize: 13,
                    ),
                  ),
                  const SizedBox(width: 8),
                  if (selDeltaPct != null)
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: (selDelta >= 0
                                ? const Color(0xFF10B981)
                                : const Color(0xFFEF4444))
                            .withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(
                        selDelta == 0
                            ? '• 0%'
                            : '${selDelta > 0 ? '▲' : '▼'} ${Fmt.money(selDelta.abs())} (${selDeltaPct >= 0 ? '+' : ''}${selDeltaPct.toStringAsFixed(1)}%)',
                        style: TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w800,
                          color: selDelta > 0
                              ? const Color(0xFF059669)
                              : (selDelta < 0
                                  ? const Color(0xFFDC2626)
                                  : AppColors.text2Of(context)),
                        ),
                      ),
                    ),
                  const Spacer(),
                  Text(
                    '${selPct.toStringAsFixed(1)}%',
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w800,
                      color: primaryColor,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 12,
                runSpacing: 4,
                children: [
                  Text(
                    '${l10n.tr('المبيعات', 'Sales')}: ${Fmt.money(selSales)} ($selCount)',
                    style: const TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  if (selReturns > 0 || selRetCount > 0)
                    Text(
                      '${l10n.tr('المرتجع', 'Returns')}: ${Fmt.money(selReturns)} ($selRetCount)',
                      style: const TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w700,
                        color: Color(0xFFD97706),
                      ),
                    ),
                  Text(
                    '${l10n.tr('الصافي', 'Net')}: ${Fmt.money(selNet)}',
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w900,
                      color: selNet < 0
                          ? AppColors.dangerOf(context)
                          : primaryColor,
                    ),
                  ),
                  if (selProfit != null)
                    Text(
                      '${l10n.tr('الربح', 'Profit')}: ${Fmt.money(selProfit)}',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w900,
                        color: selProfit < 0
                            ? AppColors.dangerOf(context)
                            : const Color(0xFF059669),
                      ),
                    ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 10),
        LayoutBuilder(
          builder: (ctx, box) {
            final minChartWidth = box.maxWidth;
            final desiredWidth =
                math.max(minChartWidth, timeline.length * 42.0);
            void pickAt(double dx) {
              if (timeline.isEmpty) return;
              const hPad = 18.0;
              final usable = (desiredWidth - hPad * 2).clamp(1.0, desiredWidth);
              final ratio = ((dx - hPad) / usable).clamp(0.0, 1.0);
              final idx = timeline.length == 1
                  ? 0
                  : (ratio * (timeline.length - 1)).round();
              if (idx != _selectedTimelineIndex) {
                setState(() => _selectedTimelineIndex = idx);
              }
            }

            return Directionality(
              textDirection: TextDirection.ltr,
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTapDown: (d) => pickAt(d.localPosition.dx),
                  onHorizontalDragUpdate: (d) => pickAt(d.localPosition.dx),
                  child: SizedBox(
                    width: desiredWidth,
                    height: 205,
                    child: CustomPaint(
                      painter: _SalesTimelinePainter(
                        timeline: timeline,
                        values: values,
                        secondaryValues: hasAnyReturns ? returnValues : null,
                        selectedIndex: selIdx,
                        primaryColor: primaryColor,
                        secondaryColor: returnLineColor,
                        gridColor: AppColors.borderOf(context),
                        labelColor: AppColors.text2Of(context),
                        surfaceColor: AppColors.surfaceOf(context),
                      ),
                    ),
                  ),
                ),
              ),
            );
          },
        ),
        const SizedBox(height: 6),
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Container(
              width: 10,
              height: 3,
              decoration: BoxDecoration(
                color: primaryColor,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            const SizedBox(width: 4),
            Text(
              isRetFocus
                  ? l10n.tr('المرتجعات', 'Returns')
                  : l10n.tr('صافي المبيعات', 'Net Sales'),
              style: TextStyle(fontSize: 11, color: AppColors.text2Of(context)),
            ),
            if (hasAnyReturns) ...[
              const SizedBox(width: 14),
              Container(
                width: 10,
                height: 3,
                decoration: BoxDecoration(
                  color: returnLineColor,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              const SizedBox(width: 4),
              Text(
                l10n.tr('المرتجعات', 'Returns'),
                style:
                    TextStyle(fontSize: 11, color: AppColors.text2Of(context)),
              ),
            ],
            const SizedBox(width: 10),
            Text(
              l10n.tr('• المس النقاط للتفاصيل', '• Touch points for details'),
              style: TextStyle(fontSize: 10.5, color: AppColors.text3Of(context)),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildPercentageList(
    BuildContext context,
    List<Map<String, Object?>> list,
    L10n l10n,
  ) {
    if (list.isEmpty) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 16),
        child: Center(
          child: Text(
            l10n.tr('لا توجد بيانات مطابقة', 'No matching data'),
            style: TextStyle(color: AppColors.text2Of(context), fontSize: 12),
          ),
        ),
      );
    }
    return Column(
      children: [
        for (final row in list) ...[
          () {
            final name = '${row['name'] ?? ''}';
            final amt = ((row['amount'] as num?) ?? 0).toDouble();
            final count = ((row['count'] as num?) ?? 0).toInt();
            final pct = ((row['percent'] as num?) ?? 0).toDouble();
            return Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          '$name ($count)',
                          style: const TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                      Text(
                        '${Fmt.money(amt)} (${pct.toStringAsFixed(1)}%)',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w900,
                          color: AppColors.textOf(context),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(6),
                    child: LinearProgressIndicator(
                      value: (pct / 100.0).clamp(0.0, 1.0),
                      minHeight: 8,
                      backgroundColor: AppColors.borderOf(context),
                      color: AppColors.primaryOf(context),
                    ),
                  ),
                ],
              ),
            );
          }(),
        ],
      ],
    );
  }
}

class _PosCrumb extends StatelessWidget {
  final String label;
  final bool active;
  final VoidCallback onTap;

  const _PosCrumb({
    required this.label,
    required this.active,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(6),
      onTap: active ? null : onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 11,
            fontWeight: active ? FontWeight.w800 : FontWeight.w600,
            color: active
                ? AppColors.primaryOf(context)
                : AppColors.text2Of(context),
          ),
        ),
      ),
    );
  }
}

class _PosCrumbSep extends StatelessWidget {
  const _PosCrumbSep();

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 2),
      child: Icon(
        Icons.chevron_left_rounded,
        size: 14,
        color: AppColors.text3Of(context),
      ),
    );
  }
}

class _SalesTimelinePainter extends CustomPainter {
  final List<Map<String, Object?>> timeline;
  final List<double> values;
  final List<double>? secondaryValues;
  final int selectedIndex;
  final Color primaryColor;
  final Color secondaryColor;
  final Color gridColor;
  final Color labelColor;
  final Color surfaceColor;

  const _SalesTimelinePainter({
    required this.timeline,
    required this.values,
    this.secondaryValues,
    required this.selectedIndex,
    required this.primaryColor,
    required this.secondaryColor,
    required this.gridColor,
    required this.labelColor,
    required this.surfaceColor,
  });

  @override
  void paint(Canvas canvas, Size size) {
    if (values.isEmpty) return;
    const topPad = 18.0;
    const bottomPad = 30.0;
    const hPad = 18.0;
    final chartH = math.max(10.0, size.height - topPad - bottomPad);
    final chartW = math.max(10.0, size.width - hPad * 2);

    var maxVal = 0.0;
    for (final v in values) {
      if (v > maxVal) maxVal = v;
    }
    if (secondaryValues != null) {
      for (final v in secondaryValues!) {
        if (v > maxVal) maxVal = v;
      }
    }
    if (maxVal <= 0) maxVal = 1.0;

    final gridPaint = Paint()
      ..color = gridColor.withValues(alpha: 0.55)
      ..strokeWidth = 1;
    for (var i = 0; i <= 3; i++) {
      final y = topPad + (chartH * i / 3.0);
      canvas.drawLine(
        Offset(hPad, y),
        Offset(size.width - hPad, y),
        gridPaint,
      );
      if (i == 0 || i == 2) {
        final vLabel = Fmt.money(maxVal * (1.0 - i / 3.0), 0);
        final tp = TextPainter(
          text: TextSpan(
            text: vLabel,
            style: TextStyle(color: labelColor, fontSize: 9.5),
          ),
          textDirection: TextDirection.ltr,
        )..layout();
        tp.paint(canvas, Offset(hPad, y - tp.height - 1));
      }
    }

    Offset pointAt(int i, double val) {
      final x = values.length == 1
          ? hPad + chartW / 2
          : hPad + (chartW * i / (values.length - 1));
      final norm = (val / maxVal).clamp(0.0, 1.0);
      final y = topPad + chartH - (norm * chartH);
      return Offset(x, y);
    }

    final pts = <Offset>[
      for (var i = 0; i < values.length; i++) pointAt(i, values[i]),
    ];

    // خط ثانوي للمرتجعات عند وجودها
    if (secondaryValues != null && secondaryValues!.length == values.length) {
      final secPts = <Offset>[
        for (var i = 0; i < secondaryValues!.length; i++)
          pointAt(i, secondaryValues![i]),
      ];
      final secPath = Path()..moveTo(secPts.first.dx, secPts.first.dy);
      for (var i = 1; i < secPts.length; i++) {
        secPath.lineTo(secPts[i].dx, secPts[i].dy);
      }
      canvas.drawPath(
        secPath,
        Paint()
          ..color = secondaryColor.withValues(alpha: 0.85)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.0
          ..strokeCap = StrokeCap.round
          ..strokeJoin = StrokeJoin.round,
      );
    }

    // مساحة التدرج أسفل المنحنى الأساسي
    final areaPath = Path()..moveTo(pts.first.dx, topPad + chartH);
    for (final p in pts) {
      areaPath.lineTo(p.dx, p.dy);
    }
    areaPath.lineTo(pts.last.dx, topPad + chartH);
    areaPath.close();
    canvas.drawPath(
      areaPath,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            primaryColor.withValues(alpha: 0.28),
            primaryColor.withValues(alpha: 0.02),
          ],
        ).createShader(Rect.fromLTWH(hPad, topPad, chartW, chartH)),
    );

    // المنحنى الرئيسي
    final linePath = Path()..moveTo(pts.first.dx, pts.first.dy);
    for (var i = 1; i < pts.length; i++) {
      final prev = pts[i - 1];
      final cur = pts[i];
      final midX = (prev.dx + cur.dx) / 2;
      linePath.cubicTo(midX, prev.dy, midX, cur.dy, cur.dx, cur.dy);
    }
    canvas.drawPath(
      linePath,
      Paint()
        ..color = primaryColor
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.6
        ..strokeCap = StrokeCap.round,
    );

    // خط عمودي على النقطة المحددة
    final selPt = pts[selectedIndex.clamp(0, pts.length - 1)];
    canvas.drawLine(
      Offset(selPt.dx, topPad),
      Offset(selPt.dx, topPad + chartH),
      Paint()
        ..color = primaryColor.withValues(alpha: 0.45)
        ..strokeWidth = 1.2,
    );

    // نقاط البيانات والتسميات السفلية
    final step = values.length <= 8
        ? 1
        : (values.length <= 16 ? 2 : (values.length / 8).ceil());
    for (var i = 0; i < pts.length; i++) {
      final p = pts[i];
      final isSel = i == selectedIndex;
      if (isSel || values[i] > 0 || values.length <= 14) {
        canvas.drawCircle(
          p,
          isSel ? 5.5 : 3.0,
          Paint()..color = isSel ? primaryColor : surfaceColor,
        );
        canvas.drawCircle(
          p,
          isSel ? 5.5 : 3.0,
          Paint()
            ..color = isSel ? surfaceColor : primaryColor
            ..style = PaintingStyle.stroke
            ..strokeWidth = isSel ? 2.2 : 1.8,
        );
      }

      if (i % step == 0 || i == pts.length - 1 || isSel) {
        final rawLabel = '${timeline[i]['label'] ?? ''}';
        final shortLabel = rawLabel.length >= 10
            ? rawLabel.substring(5) // MM-DD
            : rawLabel;
        final tp = TextPainter(
          text: TextSpan(
            text: shortLabel,
            style: TextStyle(
              color: isSel ? primaryColor : labelColor,
              fontSize: 9.5,
              fontWeight: isSel ? FontWeight.w900 : FontWeight.w500,
            ),
          ),
          textDirection: TextDirection.ltr,
        )..layout();
        tp.paint(
          canvas,
          Offset(
            (p.dx - tp.width / 2).clamp(2.0, size.width - tp.width - 2.0),
            topPad + chartH + 8,
          ),
        );
      }
    }
  }

  @override
  bool shouldRepaint(covariant _SalesTimelinePainter oldDelegate) =>
      oldDelegate.selectedIndex != selectedIndex ||
      oldDelegate.values != values ||
      oldDelegate.primaryColor != primaryColor;
}
