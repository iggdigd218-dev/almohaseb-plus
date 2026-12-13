import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/database.dart';
import '../core/models.dart';

/// سطر في مسودة فاتورة المشتريات.
class PurchaseDraftLine {
  final Item item;
  final double quantity;
  final double buyPrice;
  final double sellPrice;
  final String expiryDate;
  final bool isPendingNew;
  final String unitName;
  final double unitFactor;

  const PurchaseDraftLine({
    required this.item,
    this.quantity = 1,
    required this.buyPrice,
    required this.sellPrice,
    this.expiryDate = '',
    this.isPendingNew = false,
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

  double get subtotal => quantity * buyPrice;

  PurchaseDraftLine copyWith({
    Item? item,
    double? quantity,
    double? buyPrice,
    double? sellPrice,
    String? expiryDate,
    bool? isPendingNew,
    String? unitName,
    double? unitFactor,
  }) =>
      PurchaseDraftLine(
        item: item ?? this.item,
        quantity: quantity ?? this.quantity,
        buyPrice: buyPrice ?? this.buyPrice,
        sellPrice: sellPrice ?? this.sellPrice,
        expiryDate: expiryDate ?? this.expiryDate,
        isPendingNew: isPendingNew ?? this.isPendingNew,
        unitName: unitName ?? this.unitName,
        unitFactor: unitFactor ?? this.unitFactor,
      );

  Map<String, dynamic> toJson() => {
        'item': item.toMap(),
        'quantity': quantity,
        'buyPrice': buyPrice,
        'sellPrice': sellPrice,
        'expiryDate': expiryDate,
        'isPendingNew': isPendingNew,
        'unitName': unitName,
        'unitFactor': effectiveUnitFactor,
      };

  factory PurchaseDraftLine.fromJson(Map<String, dynamic> json) {
    final rawFactor = (json['unitFactor'] as num?)?.toDouble() ?? 1.0;
    return PurchaseDraftLine(
      item: Item.fromMap(Map<String, Object?>.from(json['item'] as Map)),
      quantity: (json['quantity'] as num?)?.toDouble() ?? 1.0,
      buyPrice: (json['buyPrice'] as num?)?.toDouble() ?? 0.0,
      sellPrice: (json['sellPrice'] as num?)?.toDouble() ?? 0.0,
      expiryDate: json['expiryDate'] as String? ?? '',
      isPendingNew: json['isPendingNew'] as bool? ?? false,
      unitName: '${json['unitName'] ?? ''}'.trim(),
      unitFactor: (rawFactor.isFinite && rawFactor > 0) ? rawFactor : 1.0,
    );
  }
}

/// مسودة فاتورة المشتريات الدائمة عبر Riverpod و SharedPreferences.
/// لا تُمسح عند التنقل بين الشاشات — تُفرَّغ فقط عند الحفظ النهائي أو المسح الصريح.
class PurchaseDraft {
  final List<PurchaseDraftLine> lines;
  final int? supplierId;
  final String paymentMode; // cash | credit | partial
  final String paidText;
  final String refText;
  final String notesText;
  final String currency;
  final DateTime date;
  final bool updateCost;
  final bool updateSell;
  final int nextTempId;

  const PurchaseDraft({
    this.lines = const [],
    this.supplierId,
    this.paymentMode = 'cash',
    this.paidText = '',
    this.refText = '',
    this.notesText = '',
    this.currency = 'YER',
    required this.date,
    this.updateCost = true,
    this.updateSell = false,
    this.nextTempId = -1,
  });

  factory PurchaseDraft.initial() => PurchaseDraft(date: DateTime.now());

  static const _sentinel = Object();

  double get total => lines.fold<double>(0.0, (s, l) => s + l.subtotal);

  List<Item> get pendingNewItems => [
        for (final l in lines)
          if (l.isPendingNew) l.item,
      ];

  PurchaseDraft copyWith({
    List<PurchaseDraftLine>? lines,
    Object? supplierId = _sentinel,
    String? paymentMode,
    String? paidText,
    String? refText,
    String? notesText,
    String? currency,
    DateTime? date,
    bool? updateCost,
    bool? updateSell,
    int? nextTempId,
  }) =>
      PurchaseDraft(
        lines: lines ?? this.lines,
        supplierId: identical(supplierId, _sentinel)
            ? this.supplierId
            : supplierId as int?,
        paymentMode: paymentMode ?? this.paymentMode,
        paidText: paidText ?? this.paidText,
        refText: refText ?? this.refText,
        notesText: notesText ?? this.notesText,
        currency: currency ?? this.currency,
        date: date ?? this.date,
        updateCost: updateCost ?? this.updateCost,
        updateSell: updateSell ?? this.updateSell,
        nextTempId: nextTempId ?? this.nextTempId,
      );

  Map<String, dynamic> toJson() => {
        'lines': lines.map((l) => l.toJson()).toList(),
        'supplierId': supplierId,
        'paymentMode': paymentMode,
        'paidText': paidText,
        'refText': refText,
        'notesText': notesText,
        'currency': currency,
        'date': date.toIso8601String(),
        'updateCost': updateCost,
        'updateSell': updateSell,
        'nextTempId': nextTempId,
      };

  factory PurchaseDraft.fromJson(Map<String, dynamic> json) {
    final rawLines = json['lines'] as List? ?? const [];
    return PurchaseDraft(
      lines: rawLines
          .whereType<Map>()
          .map((m) => PurchaseDraftLine.fromJson(Map<String, dynamic>.from(m)))
          .toList(),
      supplierId: json['supplierId'] as int?,
      paymentMode: json['paymentMode'] as String? ?? 'cash',
      paidText: json['paidText'] as String? ?? '',
      refText: json['refText'] as String? ?? '',
      notesText: json['notesText'] as String? ?? '',
      currency: json['currency'] as String? ?? 'YER',
      date: DateTime.tryParse('${json['date'] ?? ''}') ?? DateTime.now(),
      updateCost: json['updateCost'] as bool? ?? true,
      updateSell: json['updateSell'] as bool? ?? false,
      nextTempId: json['nextTempId'] as int? ?? -1,
    );
  }
}

class PurchaseDraftNotifier extends StateNotifier<PurchaseDraft> {
  Future<void> _chain = Future<void>.value();
  bool _dirty = false;

  PurchaseDraftNotifier() : super(PurchaseDraft.initial()) {
    _load();
  }

  static String get _prefsKey {
    final ws = AppDatabase.activeWorkspaceId.trim();
    if (ws.isEmpty || ws == 'default') return 'purchase_draft_v1';
    return 'purchase_draft_v1_$ws';
  }

  void _load() {
    final key = _prefsKey;
    _chain = _chain.then((_) async {
      try {
        final sp = await SharedPreferences.getInstance();
        final raw = sp.getString(key);
        if (_dirty || raw == null || raw.isEmpty) return;
        final dec = jsonDecode(raw);
        if (dec is Map) {
          state = PurchaseDraft.fromJson(Map<String, dynamic>.from(dec));
        }
      } catch (_) {}
    });
  }

  void _persist() {
    _dirty = true;
    final snap = state;
    final key = _prefsKey;
    _chain = _chain.then((_) async {
      try {
        final sp = await SharedPreferences.getInstance();
        if (snap.lines.isEmpty &&
            snap.supplierId == null &&
            snap.paidText.isEmpty &&
            snap.refText.isEmpty &&
            snap.notesText.isEmpty) {
          await sp.remove(key);
        } else {
          await sp.setString(key, jsonEncode(snap.toJson()));
        }
      } catch (_) {}
    });
  }

  void addOrIncrementItem(
    Item item, {
    String? unitName,
    double unitFactor = 1.0,
    double? buyPrice,
    double? sellPrice,
  }) {
    final factor = (unitFactor.isFinite && unitFactor > 0) ? unitFactor : 1.0;
    final resolvedUnit = (unitName != null && unitName.trim().isNotEmpty)
        ? unitName.trim()
        : (item.unit.trim().isNotEmpty ? item.unit.trim() : 'حبة');
    final idx = state.lines.indexWhere(
      (l) =>
          l.item.id == item.id &&
          (l.effectiveUnitFactor - factor).abs() < 1e-6 &&
          l.resolvedUnitName == resolvedUnit,
    );
    final next = List<PurchaseDraftLine>.from(state.lines);
    if (idx >= 0) {
      final ex = next[idx];
      next[idx] = ex.copyWith(quantity: ex.quantity + 1);
    } else {
      next.add(
        PurchaseDraftLine(
          item: item,
          quantity: 1,
          buyPrice: buyPrice ?? (item.buyPrice * factor),
          sellPrice: sellPrice ?? item.sellPrice,
          expiryDate: item.expiryDate,
          unitName: resolvedUnit,
          unitFactor: factor,
        ),
      );
    }
    state = state.copyWith(lines: next);
    _persist();
  }

  void addPendingNewItem(Item draftItem) {
    final tempId = state.nextTempId;
    final withTempId = draftItem.copyWith(id: tempId);
    final qty = draftItem.quantity > 0 ? draftItem.quantity : 1.0;
    final next = List<PurchaseDraftLine>.from(state.lines)
      ..add(
        PurchaseDraftLine(
          item: withTempId,
          quantity: qty,
          buyPrice: draftItem.buyPrice,
          sellPrice: draftItem.sellPrice,
          expiryDate: draftItem.expiryDate,
          isPendingNew: true,
          unitName: draftItem.unit,
          unitFactor: 1.0,
        ),
      );
    state = state.copyWith(lines: next, nextTempId: tempId - 1);
    _persist();
  }

  void updateLine(
    int index, {
    double? quantity,
    double? buyPrice,
    double? sellPrice,
    String? expiryDate,
    String? unitName,
    double? unitFactor,
  }) {
    if (index < 0 || index >= state.lines.length) return;
    final next = List<PurchaseDraftLine>.from(state.lines);
    next[index] = next[index].copyWith(
      quantity: quantity,
      buyPrice: buyPrice,
      sellPrice: sellPrice,
      expiryDate: expiryDate,
      unitName: unitName,
      unitFactor: unitFactor,
    );
    state = state.copyWith(lines: next);
    _persist();
  }

  void removeLine(int index) {
    if (index < 0 || index >= state.lines.length) return;
    final next = List<PurchaseDraftLine>.from(state.lines)..removeAt(index);
    state = state.copyWith(lines: next);
    _persist();
  }

  void setSupplier(int? id, {String? currency}) {
    final nextCur = (currency != null && currency.trim().isNotEmpty)
        ? currency.trim()
        : state.currency;
    state = state.copyWith(
      supplierId: id,
      currency: nextCur,
    );
    _persist();
  }

  void setPaymentMode(String mode) {
    state = state.copyWith(paymentMode: mode);
    _persist();
  }

  void setPaidText(String v) {
    state = state.copyWith(paidText: v);
    _persist();
  }

  void setRefText(String v) {
    state = state.copyWith(refText: v);
    _persist();
  }

  void setNotesText(String v) {
    state = state.copyWith(notesText: v);
    _persist();
  }

  void setCurrency(String code) {
    state = state.copyWith(currency: code);
    _persist();
  }

  void setDate(DateTime d) {
    state = state.copyWith(date: d);
    _persist();
  }

  void setUpdateCost(bool v) {
    state = state.copyWith(updateCost: v);
    _persist();
  }

  void setUpdateSell(bool v) {
    state = state.copyWith(updateSell: v);
    _persist();
  }

  void clear() {
    state = PurchaseDraft.initial();
    _persist();
  }
}

final purchaseDraftProvider =
    StateNotifierProvider<PurchaseDraftNotifier, PurchaseDraft>(
  (ref) => PurchaseDraftNotifier(),
);
