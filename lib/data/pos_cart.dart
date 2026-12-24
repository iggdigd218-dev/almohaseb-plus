import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/database.dart';
import '../core/accounting_settings.dart';
import '../core/format.dart';
import '../core/models.dart';
import '../core/restaurant_ops.dart';

/// سطر في سلة نقطة البيع.
class CartEntry {
  final Item item;
  final double quantity;
  final double unitPrice;
  final String unitName;
  final double unitFactor;
  final String note;

  const CartEntry({
    required this.item,
    this.quantity = 1.0,
    required this.unitPrice,
    this.unitName = '',
    this.unitFactor = 1.0,
    this.note = '',
  });

  String get resolvedUnitName {
    final u = unitName.trim();
    if (u.isNotEmpty) return u;
    final iu = item.unit.trim();
    return iu.isNotEmpty ? iu : 'حبة';
  }

  double get effectiveUnitFactor =>
      (unitFactor.isFinite && unitFactor > 0) ? unitFactor : 1.0;

  double get baseQuantity => quantity * effectiveUnitFactor;

  double get total => quantity * unitPrice;

  CartEntry copyWith({
    Item? item,
    double? quantity,
    double? unitPrice,
    String? unitName,
    double? unitFactor,
    String? note,
  }) =>
      CartEntry(
        item: item ?? this.item,
        quantity: quantity ?? this.quantity,
        unitPrice: unitPrice ?? this.unitPrice,
        unitName: unitName ?? this.unitName,
        unitFactor: unitFactor ?? this.unitFactor,
        note: note ?? this.note,
      );

  Map<String, dynamic> toJson() => {
        'item': item.toMap(),
        'quantity': quantity,
        'unitPrice': unitPrice,
        'unitName': unitName,
        'unitFactor': effectiveUnitFactor,
        if (note.trim().isNotEmpty) 'note': note.trim(),
      };

  factory CartEntry.fromJson(Map<String, dynamic> json) {
    final rawFactor = (json['unitFactor'] as num?)?.toDouble() ?? 1.0;
    return CartEntry(
      item: Item.fromMap(Map<String, Object?>.from(json['item'] as Map)),
      quantity: (json['quantity'] as num?)?.toDouble() ?? 1.0,
      unitPrice: (json['unitPrice'] as num?)?.toDouble() ?? 0.0,
      unitName: '${json['unitName'] ?? ''}'.trim(),
      unitFactor: (rawFactor.isFinite && rawFactor > 0) ? rawFactor : 1.0,
      note: '${json['note'] ?? ''}'.trim(),
    );
  }
}

/// حالة مسودة فاتورة نقطة البيع كاملة — تعيش في Riverpod لا في حالة
/// الشاشة، فالتنقل بعيداً عن تبويب POS (حتى بالخطأ) لا يُفقد السلة؛
/// تُصفَّر فقط عند إتمام البيع أو الإفراغ الصريح.
class PosDraft {
  final Map<int, CartEntry> cart;
  final List<CartEntry> extraUnitEntries;
  final int? customerId;
  static const List<String> electronicProviders = <String>[
    'جيب',
    'جوالي',
    'ون كاش',
    'كريمي',
    'حاسب',
  ];

  final String payment; // cash | electronic | credit | partial
  final String electronicProvider; // جيب | جوالي | ون كاش | كريمي | حاسب
  final String orderType; // dine_in | takeaway | delivery
  final String deliveryFeeText;
  final String deliveryInfoText;
  final String paidText;
  final String discountText;
  final bool discountIsPercent;
  final String notesText;
  final String cashCustomerName;
  final String? holdLabel;
  final DateTime? heldAt;
  final String? holdId;
  final int currencyDecimals;

  const PosDraft({
    this.cart = const {},
    this.extraUnitEntries = const [],
    this.customerId,
    this.payment = 'cash',
    this.electronicProvider = 'جيب',
    this.orderType = 'dine_in',
    this.deliveryFeeText = '',
    this.deliveryInfoText = '',
    this.paidText = '',
    this.discountText = '',
    this.discountIsPercent = false,
    this.notesText = '',
    this.cashCustomerName = 'عميل نقدي',
    this.holdLabel,
    this.heldAt,
    this.holdId,
    this.currencyDecimals = 2,
  });

  List<CartEntry> get allEntries => <CartEntry>[
        ...cart.values,
        ...extraUnitEntries,
      ];

  bool get isEmpty => cart.isEmpty && extraUnitEntries.isEmpty;
  bool get isNotEmpty => !isEmpty;

  double baseQuantityForItem(int itemId) {
    var sum = 0.0;
    for (final e in allEntries) {
      if (e.item.id == itemId) {
        sum += e.baseQuantity;
      }
    }
    return sum;
  }

  String get orderTypeLabel => restaurantOrderTypeLabelAr(orderType);

  static const _sentinel = Object();

  PosDraft copyWith({
    Map<int, CartEntry>? cart,
    List<CartEntry>? extraUnitEntries,
    Object? customerId = _sentinel,
    String? payment,
    String? electronicProvider,
    String? orderType,
    String? deliveryFeeText,
    String? deliveryInfoText,
    String? paidText,
    String? discountText,
    bool? discountIsPercent,
    String? notesText,
    String? cashCustomerName,
    String? holdLabel,
    DateTime? heldAt,
    String? holdId,
    int? currencyDecimals,
  }) =>
      PosDraft(
        cart: cart ?? this.cart,
        extraUnitEntries: extraUnitEntries ?? this.extraUnitEntries,
        customerId: identical(customerId, _sentinel)
            ? this.customerId
            : customerId as int?,
        payment: payment ?? this.payment,
        electronicProvider: electronicProvider ?? this.electronicProvider,
        orderType: orderType ?? this.orderType,
        deliveryFeeText: deliveryFeeText ?? this.deliveryFeeText,
        deliveryInfoText: deliveryInfoText ?? this.deliveryInfoText,
        paidText: paidText ?? this.paidText,
        discountText: discountText ?? this.discountText,
        discountIsPercent: discountIsPercent ?? this.discountIsPercent,
        notesText: notesText ?? this.notesText,
        cashCustomerName: cashCustomerName ?? this.cashCustomerName,
        holdLabel: holdLabel ?? this.holdLabel,
        heldAt: heldAt ?? this.heldAt,
        holdId: holdId ?? this.holdId,
        currencyDecimals: currencyDecimals ?? this.currencyDecimals,
      );

  Map<String, dynamic> toJson() => {
        'cart': cart.map((k, v) => MapEntry(k.toString(), v.toJson())),
        if (extraUnitEntries.isNotEmpty)
          'extraUnitEntries':
              extraUnitEntries.map((e) => e.toJson()).toList(),
        'customerId': customerId,
        'payment': payment,
        'electronicProvider': electronicProvider,
        'orderType': orderType,
        if (deliveryFeeText.trim().isNotEmpty) 'deliveryFeeText': deliveryFeeText,
        if (deliveryInfoText.trim().isNotEmpty) 'deliveryInfoText': deliveryInfoText,
        'paidText': paidText,
        'discountText': discountText,
        'discountIsPercent': discountIsPercent,
        'notesText': notesText,
        'cashCustomerName': cashCustomerName,
        'holdLabel': holdLabel,
        'heldAt': heldAt?.toIso8601String(),
        'holdId': holdId,
        'currencyDecimals': currencyDecimals,
      };

  factory PosDraft.fromJson(Map<String, dynamic> json) {
    final rawCart = json['cart'] as Map<String, dynamic>? ?? {};
    final cart = <int, CartEntry>{};
    rawCart.forEach((k, v) {
      final id = int.tryParse(k);
      if (id != null && v is Map) {
        cart[id] = CartEntry.fromJson(Map<String, dynamic>.from(v));
      }
    });
    final rawExtra = json['extraUnitEntries'] as List? ?? const [];
    final extra = rawExtra
        .whereType<Map>()
        .map((m) => CartEntry.fromJson(Map<String, dynamic>.from(m)))
        .toList();
    final rawDec = (json['currencyDecimals'] as num?)?.toInt() ?? 2;
    return PosDraft(
      cart: cart,
      extraUnitEntries: extra,
      customerId: json['customerId'] as int?,
      payment: json['payment'] as String? ?? 'cash',
      electronicProvider: json['electronicProvider'] as String? ?? 'جيب',
      orderType: json['orderType'] as String? ?? 'dine_in',
      deliveryFeeText: json['deliveryFeeText'] as String? ?? '',
      deliveryInfoText: json['deliveryInfoText'] as String? ?? '',
      paidText: json['paidText'] as String? ?? '',
      discountText: json['discountText'] as String? ?? '',
      discountIsPercent: json['discountIsPercent'] as bool? ?? false,
      notesText: json['notesText'] as String? ?? '',
      cashCustomerName: json['cashCustomerName'] as String? ?? 'عميل نقدي',
      holdLabel: json['holdLabel'] as String?,
      heldAt: json['heldAt'] != null
          ? DateTime.tryParse(json['heldAt'] as String)
          : null,
      holdId: json['holdId'] as String?,
      currencyDecimals: rawDec.clamp(0, 6),
    );
  }

  double get subtotal => Fmt.roundMoney(
        allEntries.fold<double>(0.0, (sum, e) => sum + e.total),
        currencyDecimals,
      );

  /// قيمة الخصم الفعلية وفق النمط: نسبة مئوية من المجموع أو مبلغ مقطوع (مقربة بعدد منازل العملة النشطة).
  double get discountValue {
    final raw = Fmt.parseAmount(discountText) ?? 0.0;
    if (raw <= 0) return 0.0;
    if (discountIsPercent) {
      final pct = raw.clamp(0.0, 100.0);
      final disc = subtotal * pct / 100.0;
      return Fmt.roundMoney(disc, currencyDecimals);
    }
    final disc = raw.clamp(0.0, subtotal);
    return Fmt.roundMoney(disc, currencyDecimals);
  }

  /// قيمة رسوم التوصيل الفعلية المضافة للإجمالي (لطلب «توصيل» فقط وبقيمة موجبة).
  /// عند التبديل إلى «محلي» أو «سفري» تعود 0.0 دون حذف [deliveryFeeText] المحفوظ.
  double get deliveryFeeValue {
    if (orderType != 'delivery') return 0.0;
    final raw = deliveryFeeText.trim();
    if (raw.isEmpty) return 0.0;
    final parsed = Fmt.parseAmount(raw);
    if (parsed == null || !parsed.isFinite || parsed <= 0) return 0.0;
    return Fmt.roundMoney(parsed, currencyDecimals);
  }

  double get netTotal {
    final net =
        (subtotal - discountValue).clamp(0.0, double.infinity) +
        deliveryFeeValue;
    return Fmt.roundMoney(net, currencyDecimals);
  }

  /// نسبة الخصم الفعلية من إجمالي السلة (0..100).
  double get discountPercentOfSubtotal {
    final sub = subtotal;
    if (sub <= 0) return 0.0;
    return (discountValue / sub * 100.0).clamp(0.0, 100.0);
  }

  /// قيمة الضريبة المحسوبة اختيارياً (تكون صفراً تماماً عند التعطيل أو نسبة 0).
  double taxAmountFor({
    required bool taxEnabled,
    required double taxRatePct,
    String roundingMode = 'nearest',
  }) =>
      computeTaxAmount(
        baseAmount: netTotal,
        enabled: taxEnabled,
        ratePct: taxRatePct,
        decimals: currencyDecimals,
        roundingMode: roundingMode,
      );

  /// الإجمالي الصافي بعد الضريبة الاختيارية (مطابق تماماً لـ [netTotal] عند تعطيل الضريبة).
  double netTotalWithTax({
    required bool taxEnabled,
    required double taxRatePct,
    String roundingMode = 'nearest',
  }) {
    final tax = taxAmountFor(
      taxEnabled: taxEnabled,
      taxRatePct: taxRatePct,
      roundingMode: roundingMode,
    );
    if (tax <= 0) return netTotal;
    return Fmt.roundMoneyWithMode(netTotal + tax, currencyDecimals, roundingMode);
  }

  /// إجمالي الكميات الفعلية شاملة الأوزان والكسور العشرية بدقة.
  double get totalQuantity => allEntries.fold<double>(
        0.0,
        (sum, e) => sum + (e.quantity > 0 ? e.quantity : 0.0),
      );

  /// عداد الوحدات/الأصناف في السلة: يجبر الكسور والأوزان للأعلى (`ceil`)
  /// لضمان عدم تقريب كمية مثل `1.2` كجم إلى `1` أو `0.4` كجم إلى `0`.
  int get itemCount => allEntries.fold<int>(
        0,
        (sum, e) => sum + (e.quantity <= 0 ? 0 : e.quantity.ceil()),
      );
}

class PosDraftNotifier extends StateNotifier<PosDraft> {
  final Ref? _ref;
  List<PosDraft> _heldDrafts = [];
  Future<void> _storageChain = Future<void>.value();
  bool _hasLocalHeldMutation = false;

  PosDraftNotifier([this._ref]) : super(const PosDraft()) {
    _loadHeldFromStorage();
  }

  static const String _kHeldDraftsPrefsKey = 'pos_held_invoices_v1';

  static String get _activePrefsKey {
    final ws = AppDatabase.activeWorkspaceId.trim();
    if (ws.isEmpty || ws == 'default') return _kHeldDraftsPrefsKey;
    return '${_kHeldDraftsPrefsKey}_$ws';
  }

  Future<void> _loadHeldFromStorage() {
    final prefsKey = _activePrefsKey;
    _storageChain = _storageChain.then((_) async {
      try {
        final prefs = await SharedPreferences.getInstance();
        final raw = prefs.getString(prefsKey);
        if (_hasLocalHeldMutation) return;
        if (raw != null && raw.trim().isNotEmpty) {
          final list = jsonDecode(raw) as List;
          _heldDrafts = list
              .whereType<Map>()
              .map((m) => PosDraft.fromJson(Map<String, dynamic>.from(m)))
              .toList();
          _syncHeldState(saveToPrefs: false);
        }
      } catch (_) {
        // Ignored in unit tests or non-shared_preferences environments
      }
    });
    return _storageChain;
  }

  Future<void> _saveHeldToStorage([List<PosDraft>? snapshot]) {
    final target = List<PosDraft>.unmodifiable(snapshot ?? _heldDrafts);
    final prefsKey = _activePrefsKey;
    _storageChain = _storageChain.then((_) async {
      try {
        final prefs = await SharedPreferences.getInstance();
        if (target.isEmpty) {
          await prefs.remove(prefsKey);
        } else {
          final list = target.map((d) => d.toJson()).toList();
          await prefs.setString(prefsKey, jsonEncode(list));
        }
      } catch (_) {
        // Ignored in unit tests or non-shared_preferences environments
      }
    });
    return _storageChain;
  }

  void _syncHeldState({bool saveToPrefs = true}) {
    final snapshot = List<PosDraft>.unmodifiable(_heldDrafts);
    if (saveToPrefs) {
      _hasLocalHeldMutation = true;
      _saveHeldToStorage(snapshot);
    }
    if (_ref != null) {
      _ref.read(heldInvoicesProvider.notifier).state = snapshot;
    }
  }

  bool _sameUnit(CartEntry entry, String unitName, double unitFactor) =>
      (entry.effectiveUnitFactor - unitFactor).abs() < 1e-6 &&
      entry.resolvedUnitName == unitName;

  /// إضافة صنف (أو زيادة كميته). يعيد false إذا مُنع لنفاد الرصيد.
  ///
  /// يدعم الوحدات المتعددة ومعامل التحويل: يتم التحقق دائماً من الرصيد
  /// بالوحدة الصغرى الأساسية (`quantity * unitFactor`) عبر كافة سطور الصنف.
  bool addItem(
    Item item, {
    required bool allowNegative,
    double quantity = 1,
    String? unitName,
    double unitFactor = 1.0,
    double? overrideUnitPrice,
    double? availableQuantity,
  }) {
    final id = item.id;
    final qty = quantity <= 0 ? 1.0 : quantity;
    if (id == null) return false;
    final factor = (unitFactor.isFinite && unitFactor > 0) ? unitFactor : 1.0;
    final resolvedUnit = (unitName != null && unitName.trim().isNotEmpty)
        ? unitName.trim()
        : (item.unit.trim().isNotEmpty ? item.unit.trim() : 'حبة');
    final defaultPrice = overrideUnitPrice ??
        (item.sellPrice > 0 ? item.sellPrice : item.buyPrice);

    final stockLimit = availableQuantity ?? item.quantity;
    final existingBase = state.baseQuantityForItem(id);
    if (!allowNegative && existingBase + qty * factor > stockLimit + 1e-6) {
      return false;
    }

    final nextCart = Map<int, CartEntry>.from(state.cart);
    final nextExtra = List<CartEntry>.from(state.extraUnitEntries);

    final primary = nextCart[id];
    if (primary == null) {
      nextCart[id] = CartEntry(
        item: item,
        quantity: qty,
        unitPrice: defaultPrice,
        unitName: resolvedUnit,
        unitFactor: factor,
      );
    } else if (_sameUnit(primary, resolvedUnit, factor)) {
      nextCart[id] = primary.copyWith(quantity: primary.quantity + qty);
    } else {
      final extraIdx = nextExtra.indexWhere(
        (e) => e.item.id == id && _sameUnit(e, resolvedUnit, factor),
      );
      if (extraIdx >= 0) {
        final ex = nextExtra[extraIdx];
        nextExtra[extraIdx] = ex.copyWith(quantity: ex.quantity + qty);
      } else {
        nextExtra.add(
          CartEntry(
            item: item,
            quantity: qty,
            unitPrice: defaultPrice,
            unitName: resolvedUnit,
            unitFactor: factor,
          ),
        );
      }
    }
    state = state.copyWith(cart: nextCart, extraUnitEntries: nextExtra);
    return true;
  }

  /// تحديد كمية السطر الرئيسي للصنف مباشرة (`cart[itemId]`). يعيد false إن رُفضت.
  /// لتعديل سطور الوحدات الإضافية، استخدم [setEntryQuantity] بالفهرس.
  bool setQuantity(
    int itemId,
    double qty, {
    required bool allowNegative,
    double? availableQuantity,
  }) {
    final entry = state.cart[itemId];
    if (entry == null) return false;
    if (qty <= 0) {
      removeItem(itemId);
      return true;
    }
    final otherBase =
        state.baseQuantityForItem(itemId) - entry.baseQuantity;
    final neededBase = otherBase + qty * entry.effectiveUnitFactor;
    final stockLimit = availableQuantity ?? entry.item.quantity;
    if (!allowNegative && neededBase > stockLimit + 1e-6) {
      return false;
    }
    final next = Map<int, CartEntry>.from(state.cart);
    next[itemId] = entry.copyWith(quantity: qty);
    state = state.copyWith(cart: next);
    return true;
  }

  /// تعديل سعر الوحدة للسطر الرئيسي للصنف (`cart[itemId]`).
  /// لتعديل سطور الوحدات الإضافية، استخدم [setEntryUnitPrice] بالفهرس.
  void setUnitPrice(int itemId, double price) {
    final entry = state.cart[itemId];
    if (entry == null || price <= 0) return;
    final next = Map<int, CartEntry>.from(state.cart);
    next[itemId] = entry.copyWith(unitPrice: price);
    state = state.copyWith(cart: next);
  }

  void removeItem(int itemId) {
    final next = Map<int, CartEntry>.from(state.cart)..remove(itemId);
    final nextExtra = List<CartEntry>.from(state.extraUnitEntries);
    final promoteIdx = nextExtra.indexWhere((e) => e.item.id == itemId);
    if (promoteIdx >= 0) {
      next[itemId] = nextExtra.removeAt(promoteIdx);
    }
    state = state.copyWith(cart: next, extraUnitEntries: nextExtra);
  }

  /// تحديد كمية سطر حسب فهرسه في [PosDraft.allEntries].
  bool setEntryQuantity(
    int index,
    double qty, {
    required bool allowNegative,
    double? availableQuantity,
  }) {
    final entries = state.allEntries;
    if (index < 0 || index >= entries.length) return false;
    final cartLen = state.cart.length;
    if (index < cartLen) {
      final itemId = state.cart.keys.elementAt(index);
      return setQuantity(
        itemId,
        qty,
        allowNegative: allowNegative,
        availableQuantity: availableQuantity,
      );
    }
    final extraIdx = index - cartLen;
    final entry = state.extraUnitEntries[extraIdx];
    final nextExtra = List<CartEntry>.from(state.extraUnitEntries);
    if (qty <= 0) {
      nextExtra.removeAt(extraIdx);
      state = state.copyWith(extraUnitEntries: nextExtra);
      return true;
    }
    final itemId = entry.item.id;
    if (itemId != null && !allowNegative) {
      final otherBase =
          state.baseQuantityForItem(itemId) - entry.baseQuantity;
      final stockLimit = availableQuantity ?? entry.item.quantity;
      if (otherBase + qty * entry.effectiveUnitFactor > stockLimit + 1e-6) {
        return false;
      }
    }
    nextExtra[extraIdx] = entry.copyWith(quantity: qty);
    state = state.copyWith(extraUnitEntries: nextExtra);
    return true;
  }

  void setEntryUnitPrice(int index, double price) {
    if (price <= 0) return;
    final cartLen = state.cart.length;
    if (index < 0 || index >= cartLen + state.extraUnitEntries.length) return;
    if (index < cartLen) {
      final itemId = state.cart.keys.elementAt(index);
      setUnitPrice(itemId, price);
      return;
    }
    final extraIdx = index - cartLen;
    final nextExtra = List<CartEntry>.from(state.extraUnitEntries);
    nextExtra[extraIdx] = nextExtra[extraIdx].copyWith(unitPrice: price);
    state = state.copyWith(extraUnitEntries: nextExtra);
  }

  /// تغيير وحدة البيع لسطر محدد في السلة (مع التحقق من المخزون بالوحدة الصغرى).
  bool setEntryUnit(
    int index, {
    required String unitName,
    required double unitFactor,
    required double unitPrice,
    required bool allowNegative,
    double? availableQuantity,
  }) {
    final entries = state.allEntries;
    if (index < 0 || index >= entries.length) return false;
    final entry = entries[index];
    final factor = (unitFactor.isFinite && unitFactor > 0) ? unitFactor : 1.0;
    final resolvedUnit = unitName.trim().isNotEmpty
        ? unitName.trim()
        : (entry.item.unit.trim().isNotEmpty ? entry.item.unit.trim() : 'حبة');
    final itemId = entry.item.id;
    if (itemId != null && !allowNegative) {
      final otherBase =
          state.baseQuantityForItem(itemId) - entry.baseQuantity;
      final stockLimit = availableQuantity ?? entry.item.quantity;
      if (otherBase + entry.quantity * factor > stockLimit + 1e-6) {
        return false;
      }
    }

    final cartLen = state.cart.length;
    final nextCart = Map<int, CartEntry>.from(state.cart);
    final nextExtra = List<CartEntry>.from(state.extraUnitEntries);
    final updated = entry.copyWith(
      unitName: resolvedUnit,
      unitFactor: factor,
      unitPrice: unitPrice >= 0 ? unitPrice : entry.unitPrice,
    );
    if (index < cartLen) {
      final keyId = nextCart.keys.elementAt(index);
      // دمج تلقائي إذا كانت الوحدة المختارة موجودة أصلاً في السطور الإضافية
      final dupExtra = nextExtra.indexWhere(
        (e) => e.item.id == keyId && _sameUnit(e, resolvedUnit, factor),
      );
      if (dupExtra >= 0) {
        final mergedQty = entry.quantity + nextExtra[dupExtra].quantity;
        nextExtra.removeAt(dupExtra);
        nextCart[keyId] = updated.copyWith(quantity: mergedQty);
      } else {
        nextCart[keyId] = updated;
      }
    } else {
      final extraIdx = index - cartLen;
      final primary = itemId != null ? nextCart[itemId] : null;
      if (primary != null && _sameUnit(primary, resolvedUnit, factor)) {
        nextCart[itemId!] = primary.copyWith(
          quantity: primary.quantity + entry.quantity,
        );
        nextExtra.removeAt(extraIdx);
      } else {
        nextExtra[extraIdx] = updated;
      }
    }
    state = state.copyWith(cart: nextCart, extraUnitEntries: nextExtra);
    return true;
  }

  void removeEntry(int index) {
    final cartLen = state.cart.length;
    if (index < 0 || index >= cartLen + state.extraUnitEntries.length) return;
    if (index < cartLen) {
      final itemId = state.cart.keys.elementAt(index);
      removeItem(itemId);
      return;
    }
    final extraIdx = index - cartLen;
    final nextExtra = List<CartEntry>.from(state.extraUnitEntries)
      ..removeAt(extraIdx);
    state = state.copyWith(extraUnitEntries: nextExtra);
  }

  void setCustomer(int? id) => state = state.copyWith(customerId: id);
  void setPayment(String p) => state = state.copyWith(payment: p);
  void setElectronicProvider(String provider) =>
      state = state.copyWith(electronicProvider: provider);
  void setOrderType(String orderType) =>
      state = state.copyWith(orderType: orderType);
  void setDeliveryFee(String t) =>
      state = state.copyWith(deliveryFeeText: t);
  void setDeliveryInfo(String t) =>
      state = state.copyWith(deliveryInfoText: t);

  void setEntryNote(int index, String note) {
    final clean = note.replaceAll('\r', ' ').replaceAll('\n', ' ').trim();
    final cartLen = state.cart.length;
    if (index < 0 || index >= cartLen + state.extraUnitEntries.length) return;
    if (index < cartLen) {
      final itemId = state.cart.keys.elementAt(index);
      final entry = state.cart[itemId];
      if (entry == null) return;
      final next = Map<int, CartEntry>.from(state.cart);
      next[itemId] = entry.copyWith(note: clean);
      state = state.copyWith(cart: next);
      return;
    }
    final extraIdx = index - cartLen;
    final nextExtra = List<CartEntry>.from(state.extraUnitEntries);
    nextExtra[extraIdx] = nextExtra[extraIdx].copyWith(note: clean);
    state = state.copyWith(extraUnitEntries: nextExtra);
  }
  void setPaid(String t) => state = state.copyWith(paidText: t);
  void setDiscount(String t) => state = state.copyWith(discountText: t);
  void setDiscountIsPercent(bool v) =>
      state = state.copyWith(discountIsPercent: v);
  void setNotes(String t) => state = state.copyWith(notesText: t);
  void setCashCustomerName(String name) =>
      state = state.copyWith(cashCustomerName: name);
  void setCurrencyDecimals(int decimals) {
    final clamped = decimals.clamp(0, 6);
    if (state.currencyDecimals != clamped) {
      state = state.copyWith(currencyDecimals: clamped);
    }
  }

  void clear() => state = PosDraft(currencyDecimals: state.currencyDecimals);

  /// [POS-H2] تصفير مسودة السلة والفواتير المعلّقة وإعادة تحميلها عند تسجيل الخروج أو تبديل المنشأة.
  Future<void> resetForWorkspaceChange({bool clearPersisted = true}) async {
    state = const PosDraft();
    _heldDrafts = [];
    _hasLocalHeldMutation = false;
    if (_ref != null) {
      _ref.read(heldInvoicesProvider.notifier).state = const [];
    }
    if (clearPersisted) {
      await _saveHeldToStorage(const []);
    }
    await _loadHeldFromStorage();
  }

  /// [POS-H3] تحديث بيانات الأصناف الحية داخل السلة (بعد استئناف فاتورة معلّقة) وإرجاع أسماء المحذوفة أو المتغير سعرها.
  ({List<String> removedNames, List<String> priceChangedNames})
      syncItemsMetadata(List<Item> liveItems) {
    if (state.isEmpty) {
      return (removedNames: const <String>[], priceChangedNames: const <String>[]);
    }
    final byId = <int, Item>{
      for (final it in liveItems)
        if (it.id != null) it.id!: it,
    };
    final removed = <String>[];
    final priceChanged = <String>[];
    final nextCart = <int, CartEntry>{};
    for (final entry in state.cart.entries) {
      final live = byId[entry.key];
      if (live == null || live.archived) {
        removed.add(entry.value.item.name);
        continue;
      }
      final updatedPrice = entry.value.effectiveUnitFactor > 1.0001
          ? (live.units
                  .where((u) =>
                      u.name == entry.value.resolvedUnitName &&
                      (u.normalizedFactor - entry.value.effectiveUnitFactor)
                              .abs() <
                          1e-6)
                  .firstOrNull
                  ?.sellPrice ??
              entry.value.unitPrice)
          : (live.sellPrice > 0 ? live.sellPrice : live.buyPrice);
      if ((updatedPrice - entry.value.unitPrice).abs() > 0.0001 &&
          updatedPrice > 0) {
        priceChanged.add(live.name);
        nextCart[entry.key] =
            entry.value.copyWith(item: live, unitPrice: updatedPrice);
      } else {
        nextCart[entry.key] = entry.value.copyWith(item: live);
      }
    }
    final nextExtra = <CartEntry>[];
    for (final e in state.extraUnitEntries) {
      final id = e.item.id;
      final live = id != null ? byId[id] : null;
      if (live == null || live.archived) {
        removed.add(e.item.name);
        continue;
      }
      nextExtra.add(e.copyWith(item: live));
    }
    state = state.copyWith(cart: nextCart, extraUnitEntries: nextExtra);
    return (removedNames: removed, priceChangedNames: priceChanged);
  }

  /// استعادة مسودة كاملة (استئناف فاتورة معلّقة — F12 على سطح المكتب).
  void restore(PosDraft d) => state = d;

  /// تعليق السلة الحالية وحفظها في قائمة المسودات المعلقة، وتصفير السلة الحالية.
  PosDraft? holdCurrentDraft({String? label}) {
    if (state.isEmpty) return null;
    final now = DateTime.now();
    final customLabel = label?.trim();
    final assignedLabel = (customLabel != null && customLabel.isNotEmpty)
        ? customLabel
        : 'فاتورة #${_heldDrafts.length + 1}';
    final held = state.copyWith(
      holdLabel: assignedLabel,
      heldAt: now,
      holdId: '${now.millisecondsSinceEpoch}',
    );
    _heldDrafts.add(held);
    _syncHeldState();
    clear();
    return held;
  }

  /// قائمة الفواتير المعلقة.
  List<PosDraft> get heldDrafts => getHeldDrafts();

  /// يعيد قائمة الفواتير المعلقة.
  List<PosDraft> getHeldDrafts() {
    if (_heldDrafts.isEmpty && _ref != null) {
      final ext = _ref.read(heldInvoicesProvider);
      if (ext.isNotEmpty) return ext;
    }
    return List.unmodifiable(_heldDrafts);
  }

  /// يستعيد فاتورة معلقة إلى السلة النشطة ويحذفها من قائمة المعلقات.
  PosDraft? resumeDraft(int index) {
    if (_heldDrafts.isEmpty && _ref != null) {
      final ext = _ref.read(heldInvoicesProvider);
      if (ext.isNotEmpty) _heldDrafts = List.of(ext);
    }
    if (index < 0 || index >= _heldDrafts.length) return null;
    final draft = _heldDrafts.removeAt(index);
    _syncHeldState();
    restore(draft);
    return draft;
  }

  /// يحذف فاتورة معلقة نهائياً.
  PosDraft? discardDraft(int index) {
    if (_heldDrafts.isEmpty && _ref != null) {
      final ext = _ref.read(heldInvoicesProvider);
      if (ext.isNotEmpty) _heldDrafts = List.of(ext);
    }
    if (index < 0 || index >= _heldDrafts.length) return null;
    final draft = _heldDrafts.removeAt(index);
    _syncHeldState();
    return draft;
  }

  /// مزامنة المسودات يدوياً إن تم تعديل heldInvoicesProvider من الخارج.
  void syncHeldDrafts(List<PosDraft> drafts) {
    _heldDrafts = List.of(drafts);
    _syncHeldState();
  }
}

/// فواتير معلّقة (تعليق/استئناف — F12): الأحدث آخر القائمة.
final heldInvoicesProvider =
    StateProvider<List<PosDraft>>((ref) => const []);

/// مسودة نقطة البيع الحية — تبقى عبر التنقل بين التبويبات.
final posDraftProvider =
    StateNotifierProvider<PosDraftNotifier, PosDraft>(
        (ref) => PosDraftNotifier(ref));
