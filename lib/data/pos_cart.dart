import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/database.dart';
import '../core/format.dart';
import '../core/models.dart';

/// سطر في سلة نقطة البيع.
class CartEntry {
  final Item item;
  final double quantity;
  final double unitPrice;
  final String unitName;
  final double unitFactor;

  const CartEntry({
    required this.item,
    this.quantity = 1.0,
    required this.unitPrice,
    this.unitName = '',
    this.unitFactor = 1.0,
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
  }) =>
      CartEntry(
        item: item ?? this.item,
        quantity: quantity ?? this.quantity,
        unitPrice: unitPrice ?? this.unitPrice,
        unitName: unitName ?? this.unitName,
        unitFactor: unitFactor ?? this.unitFactor,
      );

  Map<String, dynamic> toJson() => {
        'item': item.toMap(),
        'quantity': quantity,
        'unitPrice': unitPrice,
        'unitName': unitName,
        'unitFactor': effectiveUnitFactor,
      };

  factory CartEntry.fromJson(Map<String, dynamic> json) {
    final rawFactor = (json['unitFactor'] as num?)?.toDouble() ?? 1.0;
    return CartEntry(
      item: Item.fromMap(Map<String, Object?>.from(json['item'] as Map)),
      quantity: (json['quantity'] as num?)?.toDouble() ?? 1.0,
      unitPrice: (json['unitPrice'] as num?)?.toDouble() ?? 0.0,
      unitName: '${json['unitName'] ?? ''}'.trim(),
      unitFactor: (rawFactor.isFinite && rawFactor > 0) ? rawFactor : 1.0,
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
  final String orderType; // dine_in | takeaway
  final String paidText;
  final String discountText;
  final bool discountIsPercent;
  final String notesText;
  final String cashCustomerName;
  final String? holdLabel;
  final DateTime? heldAt;
  final String? holdId;

  const PosDraft({
    this.cart = const {},
    this.extraUnitEntries = const [],
    this.customerId,
    this.payment = 'cash',
    this.electronicProvider = 'جيب',
    this.orderType = 'dine_in',
    this.paidText = '',
    this.discountText = '',
    this.discountIsPercent = false,
    this.notesText = '',
    this.cashCustomerName = 'عميل نقدي',
    this.holdLabel,
    this.heldAt,
    this.holdId,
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

  String get orderTypeLabel => orderType == 'takeaway' ? 'سفري' : 'محلي';

  static const _sentinel = Object();

  PosDraft copyWith({
    Map<int, CartEntry>? cart,
    List<CartEntry>? extraUnitEntries,
    Object? customerId = _sentinel,
    String? payment,
    String? electronicProvider,
    String? orderType,
    String? paidText,
    String? discountText,
    bool? discountIsPercent,
    String? notesText,
    String? cashCustomerName,
    String? holdLabel,
    DateTime? heldAt,
    String? holdId,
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
        paidText: paidText ?? this.paidText,
        discountText: discountText ?? this.discountText,
        discountIsPercent: discountIsPercent ?? this.discountIsPercent,
        notesText: notesText ?? this.notesText,
        cashCustomerName: cashCustomerName ?? this.cashCustomerName,
        holdLabel: holdLabel ?? this.holdLabel,
        heldAt: heldAt ?? this.heldAt,
        holdId: holdId ?? this.holdId,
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
        'paidText': paidText,
        'discountText': discountText,
        'discountIsPercent': discountIsPercent,
        'notesText': notesText,
        'cashCustomerName': cashCustomerName,
        'holdLabel': holdLabel,
        'heldAt': heldAt?.toIso8601String(),
        'holdId': holdId,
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
    return PosDraft(
      cart: cart,
      extraUnitEntries: extra,
      customerId: json['customerId'] as int?,
      payment: json['payment'] as String? ?? 'cash',
      electronicProvider: json['electronicProvider'] as String? ?? 'جيب',
      orderType: json['orderType'] as String? ?? 'dine_in',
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
    );
  }

  double get subtotal =>
      allEntries.fold<double>(0.0, (sum, e) => sum + e.total);

  /// قيمة الخصم الفعلية وفق النمط: نسبة مئوية من المجموع أو مبلغ مقطوع.
  double get discountValue {
    final raw = Fmt.parseAmount(discountText) ?? 0.0;
    if (raw <= 0) return 0.0;
    if (discountIsPercent) {
      final pct = raw.clamp(0.0, 100.0);
      final disc = subtotal * pct / 100.0;
      return (disc * 100).roundToDouble() / 100.0;
    }
    final disc = raw.clamp(0.0, subtotal);
    return (disc * 100).roundToDouble() / 100.0;
  }

  double get netTotal {
    final net = (subtotal - discountValue).clamp(0.0, double.infinity);
    return (net * 100).roundToDouble() / 100.0;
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

    final existingBase = state.baseQuantityForItem(id);
    if (!allowNegative && existingBase + qty * factor > item.quantity + 1e-6) {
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

  /// تحديد كمية سطر مباشرة (إدخال رقمي سريع). يعيد false إن رُفضت.
  bool setQuantity(int itemId, double qty, {required bool allowNegative}) {
    final entry = state.cart[itemId];
    if (entry == null) return false;
    if (qty <= 0) {
      removeItem(itemId);
      return true;
    }
    final otherBase =
        state.baseQuantityForItem(itemId) - entry.baseQuantity;
    final neededBase = otherBase + qty * entry.effectiveUnitFactor;
    if (!allowNegative && neededBase > entry.item.quantity + 1e-6) {
      return false;
    }
    final next = Map<int, CartEntry>.from(state.cart);
    next[itemId] = entry.copyWith(quantity: qty);
    state = state.copyWith(cart: next);
    return true;
  }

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
  bool setEntryQuantity(int index, double qty, {required bool allowNegative}) {
    final entries = state.allEntries;
    if (index < 0 || index >= entries.length) return false;
    final cartLen = state.cart.length;
    if (index < cartLen) {
      final itemId = state.cart.keys.elementAt(index);
      return setQuantity(itemId, qty, allowNegative: allowNegative);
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
      if (otherBase + qty * entry.effectiveUnitFactor >
          entry.item.quantity + 1e-6) {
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
      if (otherBase + entry.quantity * factor > entry.item.quantity + 1e-6) {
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
  void setPaid(String t) => state = state.copyWith(paidText: t);
  void setDiscount(String t) => state = state.copyWith(discountText: t);
  void setDiscountIsPercent(bool v) =>
      state = state.copyWith(discountIsPercent: v);
  void setNotes(String t) => state = state.copyWith(notesText: t);
  void setCashCustomerName(String name) =>
      state = state.copyWith(cashCustomerName: name);

  void clear() => state = const PosDraft();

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
