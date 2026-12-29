import 'dart:math' as math;

import 'package:sqflite/sqflite.dart';

import '../../core/format.dart';
import '../../core/models.dart';

import '../../core/diagnostic_logger.dart';
/// الثوابت الحسابية لدفتر أستاذ المخزون الموحد وطبقات التكلفة المرجحة (WAC).
class StockLedgerMath {
  StockLedgerMath._();

  /// عدد المنازل العشرية المعتمد للكميات لمنع تراكم أخطاء الفاصلة العائمة.
  static const int kQtyDecimals = 6;

  /// الحد الأدنى للمنازل العشرية المعتمدة لتكلفة الوحدة (WAC / unit_cost).
  static const int kCostMinDecimals = 4;

  /// عدد المنازل العشرية المعتمدة لإجمالي تقييم المخزون الداخلي.
  static const int kValuationDecimals = 6;

  /// تسامح مقارنة الكميات (1e-6).
  static const double kQtyEpsilon = 1e-6;

  static const double _qtyScale = 1000000.0; // 10^6

  /// تقريب صارم للكمية إلى 6 منازل عشرية مع تطبيع `-0.0` والقيم القريبة جداً من الصفر.
  static double roundQty(double v) {
    if (!v.isFinite) return 0.0;
    final rounded = (v * _qtyScale).roundToDouble() / _qtyScale;
    if (rounded.abs() < kQtyEpsilon) return 0.0;
    return rounded;
  }

  /// تقريب صارم لتكلفة الوحدة إلى 4 منازل على الأقل (أو منازل العملة إن زادت، حتى 6).
  static double roundCost(double v, {int currencyDecimals = 2}) {
    if (!v.isFinite) return 0.0;
    final effectiveDec =
        currencyDecimals < kCostMinDecimals ? kCostMinDecimals : currencyDecimals;
    final clamped = effectiveDec > 6 ? 6 : effectiveDec;
    final r = Fmt.roundMoney(v, clamped);
    return r == 0 ? 0.0 : r;
  }

  /// تقريب صارم لإجمالي قيمة المخزون على طبقة التكلفة (6 منازل عشرية).
  static double roundValuation(double v) {
    if (!v.isFinite) return 0.0;
    final r = Fmt.roundMoney(v, kValuationDecimals);
    return r == 0 ? 0.0 : r;
  }

  static bool sameQty(double a, double b) => (a - b).abs() <= kQtyEpsilon;
}

/// مفتاح زوج المخزون الموحّد: (item_id, warehouse_id).
class StockLedgerPairKey {
  final int itemId;
  final int warehouseId;

  const StockLedgerPairKey(this.itemId, this.warehouseId);

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is StockLedgerPairKey &&
          other.itemId == itemId &&
          other.warehouseId == warehouseId;

  @override
  int get hashCode => Object.hash(itemId, warehouseId);

  @override
  String toString() => '($itemId,$warehouseId)';
}

/// تمثيل خفيف ومحايد لصف في دفتر أستاذ المخزون (`stock_moves`).
class StockLedgerMoveRecord {
  final int? id;
  final int itemId;
  final int? warehouseId;
  final StockKind kind;
  final double quantity;
  final double unitPrice;
  final double unitCost;
  final int? reversesMoveId;
  final String moveUid;
  final String notes;
  final int dateMs;
  final int createdAtMs;
  final String deletedAt;

  const StockLedgerMoveRecord({
    this.id,
    required this.itemId,
    this.warehouseId,
    required this.kind,
    required this.quantity,
    this.unitPrice = 0,
    this.unitCost = 0,
    this.reversesMoveId,
    this.moveUid = '',
    this.notes = '',
    this.dateMs = 0,
    this.createdAtMs = 0,
    this.deletedAt = '',
  });

  bool get isSoftDeleted => deletedAt.trim().isNotEmpty;

  factory StockLedgerMoveRecord.fromMap(Map<String, Object?> m) {
    final d = safeParseNullableDateTime(m['date']);
    final c = safeParseNullableDateTime(m['created_at']) ?? d;
    return StockLedgerMoveRecord(
      id: (m['id'] as num?)?.toInt(),
      itemId: ((m['item_id'] ?? 0) as num).toInt(),
      warehouseId: (m['warehouse_id'] as num?)?.toInt(),
      kind: StockKind.fromCode('${m['kind'] ?? 'purchase'}'),
      quantity: ((m['quantity'] ?? 0) as num).toDouble(),
      unitPrice: ((m['unit_price'] ?? 0) as num).toDouble(),
      unitCost: ((m['unit_cost'] ?? 0) as num).toDouble(),
      reversesMoveId: (m['reverses_move_id'] as num?)?.toInt(),
      moveUid: '${m['move_uid'] ?? ''}'.trim(),
      notes: '${m['notes'] ?? ''}',
      dateMs: d?.millisecondsSinceEpoch ?? 0,
      createdAtMs: c?.millisecondsSinceEpoch ?? 0,
      deletedAt: '${m['deleted_at'] ?? ''}'.trim(),
    );
  }
}

/// حالة طبقة متوسط التكلفة المرجح (WAC) المنفصلة عن الرصيد الفعلي في المخازن.
///
/// فصل `valuationQty` (>= 0) و`totalValue` (>= 0) عن كمية المخزون الفعلية يضمن:
/// 1. عدم تلوّث متوسط التكلفة عند البيع السالب (أوفلاين) ثم الشراء لاحقاً.
/// 2. عدم تأثر WAC عند التحويلات المخزنية أو المبيعات أو التسويات الكمية.
/// 3. استعادة WAC بدقة صارمة عند عكس فاتورة شراء عبر قيد `reversal`.
class WacState {
  final double wacCost;
  final double valuationQty;
  final double totalValue;
  final int currencyDecimals;

  const WacState({
    required this.wacCost,
    required this.valuationQty,
    required this.totalValue,
    this.currencyDecimals = 2,
  });

  factory WacState.initial({
    double wacCost = 0,
    double valuationQty = 0,
    int currencyDecimals = 2,
  }) {
    final safeWac = wacCost.isFinite && wacCost > 0
        ? StockLedgerMath.roundCost(wacCost, currencyDecimals: currencyDecimals)
        : 0.0;
    final safeQty =
        valuationQty.isFinite && valuationQty > StockLedgerMath.kQtyEpsilon
            ? StockLedgerMath.roundQty(valuationQty)
            : 0.0;
    final safeVal =
        StockLedgerMath.roundValuation(safeQty * safeWac);
    return WacState(
      wacCost: safeWac,
      valuationQty: safeQty,
      totalValue: safeVal,
      currencyDecimals: currencyDecimals,
    );
  }

  /// تأسيس رصيد افتتاحي في طبقة التكلفة.
  WacState applyOpening({
    required double qty,
    required double unitCost,
    int? currencyDecimals,
  }) {
    final dec = currencyDecimals ?? this.currencyDecimals;
    if (!qty.isFinite || qty <= StockLedgerMath.kQtyEpsilon) {
      return WacState(
        wacCost: unitCost.isFinite && unitCost > 0
            ? StockLedgerMath.roundCost(unitCost, currencyDecimals: dec)
            : wacCost,
        valuationQty: 0.0,
        totalValue: 0.0,
        currencyDecimals: dec,
      );
    }
    return applyPurchase(
      qty: qty,
      unitCost: unitCost > 0 ? unitCost : wacCost,
      currencyDecimals: dec,
    );
  }

  /// شراء جديد يحدّث التقييم وWAC باستخدام كمية التقييم الموجبة المعزولة فقط.
  WacState applyPurchase({
    required double qty,
    required double unitCost,
    int? currencyDecimals,
  }) {
    final dec = currencyDecimals ?? this.currencyDecimals;
    if (!qty.isFinite || qty <= StockLedgerMath.kQtyEpsilon) {
      return this;
    }
    final incomingQty = StockLedgerMath.roundQty(qty);
    final safeUnitCost = unitCost.isFinite && unitCost > 0
        ? unitCost
        : (wacCost > 0 ? wacCost : 0.0);

    final prevQty = valuationQty > StockLedgerMath.kQtyEpsilon
        ? valuationQty
        : 0.0;
    final prevVal = prevQty > 0
        ? (totalValue > 0
            ? totalValue
            : StockLedgerMath.roundValuation(prevQty * wacCost))
        : 0.0;

    final nextQty = StockLedgerMath.roundQty(prevQty + incomingQty);
    final addedVal = incomingQty * safeUnitCost;
    final nextVal = StockLedgerMath.roundValuation(prevVal + addedVal);
    final nextWac = nextQty > StockLedgerMath.kQtyEpsilon
        ? StockLedgerMath.roundCost(
            (prevQty > 0 && wacCost > 0)
                ? (prevVal + addedVal) / nextQty
                : safeUnitCost,
            currencyDecimals: dec,
          )
        : StockLedgerMath.roundCost(safeUnitCost, currencyDecimals: dec);

    return WacState(
      wacCost: nextWac,
      valuationQty: nextQty,
      totalValue: nextVal,
      currencyDecimals: dec,
    );
  }

  /// بيع يستهلك من طبقة الكمية التقييمية دون تغيير WAC إطلاقاً (حتى عند السالب).
  WacState applySale({required double qty}) {
    if (!qty.isFinite || qty <= StockLedgerMath.kQtyEpsilon) return this;
    final nextQty =
        StockLedgerMath.roundQty(math.max(0.0, valuationQty - qty));
    final nextVal = StockLedgerMath.roundValuation(nextQty * wacCost);
    return WacState(
      wacCost: wacCost,
      valuationQty: nextQty,
      totalValue: nextVal,
      currencyDecimals: currencyDecimals,
    );
  }

  /// مرتجع مبيعات يعيد الكمية للطبقة التقييمية مع الحفاظ على ثبات WAC.
  WacState applySaleReturn({required double qty}) {
    if (!qty.isFinite || qty <= StockLedgerMath.kQtyEpsilon) return this;
    final nextQty = StockLedgerMath.roundQty(valuationQty + qty);
    final nextVal = StockLedgerMath.roundValuation(nextQty * wacCost);
    return WacState(
      wacCost: wacCost,
      valuationQty: nextQty,
      totalValue: nextVal,
      currencyDecimals: currencyDecimals,
    );
  }

  /// مرتجع مشتريات يخصم الكمية والتكلفة الراجعة مع حماية WAC من القسمة على صفر أو السالب.
  WacState applyPurchaseReturn({
    required double qty,
    required double unitCost,
    int? currencyDecimals,
  }) {
    final dec = currencyDecimals ?? this.currencyDecimals;
    if (!qty.isFinite || qty <= StockLedgerMath.kQtyEpsilon) return this;
    final effectiveCost =
        unitCost.isFinite && unitCost > 0 ? unitCost : wacCost;
    if (effectiveCost <= 0) return this;

    final nextQty = StockLedgerMath.roundQty(valuationQty - qty);
    final nextVal = StockLedgerMath.roundValuation(totalValue - (qty * effectiveCost));
    if (nextQty <= StockLedgerMath.kQtyEpsilon || nextVal <= 0) {
      return WacState(
        wacCost: wacCost,
        valuationQty: 0.0,
        totalValue: 0.0,
        currencyDecimals: dec,
      );
    }
    return WacState(
      wacCost: StockLedgerMath.roundCost(nextVal / nextQty, currencyDecimals: dec),
      valuationQty: nextQty,
      totalValue: nextVal,
      currencyDecimals: dec,
    );
  }

  /// تسوية جردية كمية أو إعادة مطابقة: تعيد ضبط `valuationQty` مع الحفاظ على `wacCost`.
  WacState applyAdjust({required double newTotalQty}) {
    final nextQty = newTotalQty.isFinite && newTotalQty > StockLedgerMath.kQtyEpsilon
        ? StockLedgerMath.roundQty(newTotalQty)
        : 0.0;
    return WacState(
      wacCost: wacCost,
      valuationQty: nextQty,
      totalValue: StockLedgerMath.roundValuation(nextQty * wacCost),
      currencyDecimals: currencyDecimals,
    );
  }

  /// حساب القيود غير المعكوسة فعلياً (باحتساب أزواج `reversal` ↔ `reverses_move_id`
  /// بما فيها إعادة العكس المتداخلة).
  static Set<int> resolveCancelledMoveIds(List<StockLedgerMoveRecord> moves) {
    final byId = <int, StockLedgerMoveRecord>{};
    final childrenByTarget = <int, List<StockLedgerMoveRecord>>{};
    for (final m in moves) {
      if (m.isSoftDeleted) continue;
      if (m.id != null) {
        byId[m.id!] = m;
      }
      if (m.kind == StockKind.reversal && m.reversesMoveId != null) {
        (childrenByTarget[m.reversesMoveId!] ??= <StockLedgerMoveRecord>[])
            .add(m);
      }
    }
    bool isEffectivelyCancelled(int moveId, Set<int> visiting) {
      if (!visiting.add(moveId)) return false;
      final revs = childrenByTarget[moveId];
      if (revs == null || revs.isEmpty) return false;
      var activeRevCount = 0;
      for (final rev in revs) {
        final rid = rev.id;
        if (rid == null || !isEffectivelyCancelled(rid, visiting)) {
          activeRevCount++;
        }
      }
      return activeRevCount.isOdd;
    }

    final cancelled = <int>{};
    for (final id in byId.keys) {
      if (isEffectivelyCancelled(id, <int>{})) {
        cancelled.add(id);
      }
    }
    return cancelled;
  }

  /// إعادة احتساب حالة WAC الكاملة من دفتر حركات المخزون مع تجاهل أي قيد معكوس بـ `reversal`.
  static WacState recomputeFromMoves(
    List<StockLedgerMoveRecord> moves, {
    double fallbackWac = 0.0,
    int currencyDecimals = 2,
    double Function(StockLedgerMoveRecord move)? unitPriceConverter,
  }) {
    final sorted = moves.where((m) => !m.isSoftDeleted).toList()
      ..sort((a, b) {
        final c1 = a.dateMs.compareTo(b.dateMs);
        if (c1 != 0) return c1;
        final c2 = a.createdAtMs.compareTo(b.createdAtMs);
        if (c2 != 0) return c2;
        return (a.id ?? 0).compareTo(b.id ?? 0);
      });

    final cancelledIds = resolveCancelledMoveIds(sorted);
    var state = WacState.initial(
      wacCost: fallbackWac,
      valuationQty: 0.0,
      currencyDecimals: currencyDecimals,
    );
    var appliedAnyCostLayerMove = false;

    for (final m in sorted) {
      if (m.id != null && cancelledIds.contains(m.id)) continue;
      if (m.kind == StockKind.reversal) continue;
      final q = m.quantity.abs();
      if (!q.isFinite || q <= StockLedgerMath.kQtyEpsilon) continue;

      switch (m.kind) {
        case StockKind.opening:
          final rawCost = m.unitCost > 0 ? m.unitCost : m.unitPrice;
          final c = unitPriceConverter != null
              ? unitPriceConverter(m)
              : rawCost;
          if (c > 0) {
            state = state.applyOpening(
              qty: m.quantity,
              unitCost: c,
              currencyDecimals: currencyDecimals,
            );
            appliedAnyCostLayerMove = true;
          } else {
            state = state.applySaleReturn(qty: m.quantity > 0 ? m.quantity : 0);
          }
          break;
        case StockKind.purchase:
          final rawCost = m.unitPrice > 0 ? m.unitPrice : m.unitCost;
          final c = unitPriceConverter != null
              ? unitPriceConverter(m)
              : rawCost;
          if (c > 0) {
            state = state.applyPurchase(
              qty: q,
              unitCost: c,
              currencyDecimals: currencyDecimals,
            );
            appliedAnyCostLayerMove = true;
          } else {
            state = state.applySaleReturn(qty: q);
          }
          break;
        case StockKind.purchaseReturn:
          final rawCost = m.unitPrice > 0 ? m.unitPrice : m.unitCost;
          final c = unitPriceConverter != null
              ? unitPriceConverter(m)
              : rawCost;
          state = state.applyPurchaseReturn(
            qty: q,
            unitCost: c > 0 ? c : state.wacCost,
            currencyDecimals: currencyDecimals,
          );
          if (c > 0) appliedAnyCostLayerMove = true;
          break;
        case StockKind.sale:
          state = state.applySale(qty: q);
          break;
        case StockKind.ret:
          state = state.applySaleReturn(qty: q);
          break;
        case StockKind.adjust:
          state = state.applyAdjust(newTotalQty: m.quantity);
          break;
        case StockKind.reversal:
          break;
      }
    }

    if (!appliedAnyCostLayerMove && fallbackWac > 0 && state.wacCost <= 0) {
      return WacState(
        wacCost: StockLedgerMath.roundCost(
          fallbackWac,
          currencyDecimals: currencyDecimals,
        ),
        valuationQty: state.valuationQty,
        totalValue: StockLedgerMath.roundValuation(
          state.valuationQty * fallbackWac,
        ),
        currencyDecimals: currencyDecimals,
      );
    }
    return state;
  }
}

/// نتيجة طيّ دفتر الأستاذ الموحد لزوج `(item_id, warehouse_id)`.
class StockLedgerFoldResult {
  final double balanceQty;
  final bool hasExplicitOpening;
  final double openingQty;
  final bool hasAdjust;
  final int lastAdjustMs;
  final double moveSalesSum;
  final double moveReturnsSum;
  final int duplicateOpeningsSkipped;

  const StockLedgerFoldResult({
    required this.balanceQty,
    required this.hasExplicitOpening,
    required this.openingQty,
    required this.hasAdjust,
    required this.lastAdjustMs,
    required this.moveSalesSum,
    required this.moveReturnsSum,
    this.duplicateOpeningsSkipped = 0,
  });

  static bool _isSystemOpeningMove(StockLedgerMoveRecord m) {
    final uid = m.moveUid.trim().toLowerCase();
    if (uid.startsWith('opening_backfill_') || uid.startsWith('opening_init_')) {
      return true;
    }
    final n = m.notes.trim().toLowerCase();
    return n.contains('رصيد افتتاحي عند إنشاء الصنف') ||
        n.contains('تأسيس قيد رصيد افتتاحي') ||
        n.contains('استكمال قيد رصيد افتتاحي') ||
        n.contains('opening balance');
  }

  /// يزيل قيود الرصيد الافتتاحي المكررة (نفس `move_uid`، أو تكرار قيد التأسيس/
  /// الاستكمال لنفس الصنف والمخزن، أو تكرار نفس الكمية والملاحظة) لمنع مضاعفة
  /// الرصيد المقترح (مثل 4→8، 3→6، 6→12، 8→16).
  static ({List<StockLedgerMoveRecord> moves, int skippedCount})
      deduplicateOpeningMoves(List<StockLedgerMoveRecord> sortedActive) {
    final seenMoveUids = <String>{};
    final systemOpeningWarehouses = <int>{};
    final openingQtyNoteKeys = <String>{};
    final concreteOpeningQtyKeys = <String>{};
    final out = <StockLedgerMoveRecord>[];
    var skipped = 0;

    // نمر على القيود ذات warehouse_id المحدد أولاً حتى تُكتشف قيود warehouse_id = null المكررة.
    for (final m in sortedActive) {
      if (m.kind == StockKind.opening && m.warehouseId != null) {
        final normNote = m.notes.trim().toLowerCase();
        final qKey = StockLedgerMath.roundQty(m.quantity).toStringAsFixed(6);
        final isSys = _isSystemOpeningMove(m);
        concreteOpeningQtyKeys.add('$qKey|${isSys ? "__sys__" : normNote}');
      }
    }

    for (final m in sortedActive) {
      if (m.kind != StockKind.opening) {
        out.add(m);
        continue;
      }

      final uid = m.moveUid.trim();
      if (uid.isNotEmpty) {
        if (!seenMoveUids.add(uid)) {
          skipped++;
          continue;
        }
      }

      final whKey = m.warehouseId ?? -1;
      final isSys = _isSystemOpeningMove(m);
      final qKey = StockLedgerMath.roundQty(m.quantity).toStringAsFixed(6);
      final normNote = m.notes.trim().toLowerCase();

      // قيد افتتاحي بلا warehouse_id يطابق قيداً موجوداً بالفعل داخل مخزن محدد ⇒ مكرر تاريخي.
      if (m.warehouseId == null &&
          concreteOpeningQtyKeys
              .contains('$qKey|${isSys ? "__sys__" : normNote}')) {
        skipped++;
        continue;
      }

      if (isSys) {
        if (!systemOpeningWarehouses.add(whKey)) {
          skipped++;
          continue;
        }
      }

      final dupKey = '$whKey|$qKey|$normNote';
      if (!openingQtyNoteKeys.add(dupKey)) {
        skipped++;
        continue;
      }

      out.add(m);
    }

    return (moves: out, skippedCount: skipped);
  }

  /// طيّ قائمة حركات لزوج `(item_id, warehouse_id)` من الأقدم للأحدث بدقة صارمة.
  static StockLedgerFoldResult foldPair(
    List<StockLedgerMoveRecord> moves, {
    double? legacyInitialQty,
    int ignoreAtOrBeforeMs = 0,
  }) {
    final sortedActive = moves.where((m) => !m.isSoftDeleted).toList()
      ..sort((a, b) {
        final c1 = a.dateMs.compareTo(b.dateMs);
        if (c1 != 0) return c1;
        final c2 = a.createdAtMs.compareTo(b.createdAtMs);
        if (c2 != 0) return c2;
        return (a.id ?? 0).compareTo(b.id ?? 0);
      });
    final dedup = deduplicateOpeningMoves(sortedActive);
    final active = dedup.moves;

    var hasExplicitOpening = false;
    var explicitOpeningTotal = 0.0;
    for (final m in active) {
      if (m.kind == StockKind.opening) {
        hasExplicitOpening = true;
        explicitOpeningTotal =
            StockLedgerMath.roundQty(explicitOpeningTotal + m.quantity);
      }
    }

    final cancelledIds = WacState.resolveCancelledMoveIds(active);
    var running = hasExplicitOpening
        ? 0.0
        : StockLedgerMath.roundQty(legacyInitialQty ?? 0.0);
    var hasAdjust = false;
    var lastAdjustMs = 0;
    var moveSalesSum = 0.0;
    var moveReturnsSum = 0.0;

    for (final m in active) {
      final isCancelled = m.id != null && cancelledIds.contains(m.id);
      final moveMs = m.createdAtMs > 0 ? m.createdAtMs : m.dateMs;
      if (ignoreAtOrBeforeMs > 0 &&
          !hasExplicitOpening &&
          legacyInitialQty == null &&
          moveMs <= ignoreAtOrBeforeMs) {
        continue;
      }

      switch (m.kind) {
        case StockKind.opening:
          running = StockLedgerMath.roundQty(running + m.quantity);
          break;
        case StockKind.adjust:
          running = StockLedgerMath.roundQty(m.quantity);
          hasAdjust = true;
          moveSalesSum = 0.0;
          moveReturnsSum = 0.0;
          if (moveMs > lastAdjustMs) lastAdjustMs = moveMs;
          break;
        case StockKind.reversal:
          running = StockLedgerMath.roundQty(running + m.quantity);
          break;
        case StockKind.purchase:
        case StockKind.ret:
          running = StockLedgerMath.roundQty(running + m.quantity);
          if (!isCancelled && m.kind == StockKind.ret) {
            moveReturnsSum = StockLedgerMath.roundQty(moveReturnsSum + m.quantity);
          }
          break;
        case StockKind.sale:
        case StockKind.purchaseReturn:
          running = StockLedgerMath.roundQty(running - m.quantity);
          if (!isCancelled && m.kind == StockKind.sale) {
            moveSalesSum = StockLedgerMath.roundQty(moveSalesSum + m.quantity);
          }
          break;
      }
    }

    return StockLedgerFoldResult(
      balanceQty: running,
      hasExplicitOpening: hasExplicitOpening,
      openingQty: hasExplicitOpening
          ? explicitOpeningTotal
          : StockLedgerMath.roundQty(legacyInitialQty ?? 0.0),
      hasAdjust: hasAdjust,
      lastAdjustMs: lastAdjustMs,
      moveSalesSum: moveSalesSum,
      moveReturnsSum: moveReturnsSum,
      duplicateOpeningsSkipped: dedup.skippedCount,
    );
  }
}

/// مستودع مساعد لطبقة WAC المنفصلة وقراءة/حفظ قيود العكس في SQLite داخل المعاملة.
class StockLedgerStore {
  StockLedgerStore._();

  /// هل يوجد قيد عكس (`reversal`) مرتبط مسبقاً بالمعرّف [origMoveId]؟
  static Future<bool> hasAnyReversalFor(
    DatabaseExecutor db,
    int origMoveId,
  ) async {
    try {
      final rows = await db.query(
        'stock_moves',
        columns: const ['id'],
        where: 'reverses_move_id = ?',
        whereArgs: [origMoveId],
        limit: 1,
      );
      return rows.isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  /// إرجاع آخر قيد عكس نشط غير معكوس بدوره للمعرّف [origMoveId] (لدعم `restore` متماثل).
  static Future<Map<String, Object?>?> findActiveReversalFor(
    DatabaseExecutor db,
    int origMoveId,
  ) async {
    try {
      final rows = await db.query(
        'stock_moves',
        where: "kind = 'reversal' AND reverses_move_id = ?",
        whereArgs: [origMoveId],
        orderBy: 'id DESC',
      );
      for (final r in rows) {
        final rid = (r['id'] as num?)?.toInt();
        if (rid == null) continue;
        final counterRows = await db.query(
          'stock_moves',
          columns: const ['id'],
          where: 'reverses_move_id = ?',
          whereArgs: [rid],
          limit: 1,
        );
        if (counterRows.isEmpty) {
          return r;
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('stock_ledger_engine.L696', e, stackTrace: st);
    }
    return null;
  }

  /// التحقق هل سبق إنشاء قيد `opening` لهذا الصنف في أي مخزن أو مخزن محدد.
  static Future<bool> hasOpeningMove(
    DatabaseExecutor db, {
    required int itemId,
    int? warehouseId,
  }) async {
    try {
      final where = warehouseId != null
          ? "item_id = ? AND warehouse_id = ? AND kind = 'opening' AND COALESCE(deleted_at,'') = ''"
          : "item_id = ? AND kind = 'opening' AND COALESCE(deleted_at,'') = ''";
      final args = warehouseId != null ? [itemId, warehouseId] : [itemId];
      final rows = await db.query(
        'stock_moves',
        columns: const ['id'],
        where: where,
        whereArgs: args,
        limit: 1,
      );
      return rows.isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  /// تحميل حالة طبقة WAC المنفصلة للصنف أو تهيئتها بأمان من `items`.
  static Future<WacState> loadItemValuation(
    DatabaseExecutor db, {
    required String workspaceId,
    required int itemId,
    required double fallbackBuyPrice,
    required double fallbackQty,
    int currencyDecimals = 2,
  }) async {
    try {
      final rows = await db.query(
        'item_valuations',
        where: 'workspace_id = ? AND item_id = ?',
        whereArgs: [workspaceId, itemId],
        limit: 1,
      );
      if (rows.isNotEmpty) {
        final r = rows.first;
        final wac = ((r['wac_cost'] as num?) ?? fallbackBuyPrice).toDouble();
        final vQty = ((r['valuation_qty'] as num?) ?? 0.0).toDouble();
        final totVal = ((r['total_value'] as num?) ?? (vQty * wac)).toDouble();
        return WacState(
          wacCost: StockLedgerMath.roundCost(wac, currencyDecimals: currencyDecimals),
          valuationQty: StockLedgerMath.roundQty(math.max(0.0, vQty)),
          totalValue: StockLedgerMath.roundValuation(math.max(0.0, totVal)),
          currencyDecimals: currencyDecimals,
        );
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('stock_ledger_engine.L752', e, stackTrace: st);
    }
    return WacState.initial(
      wacCost: fallbackBuyPrice,
      valuationQty: fallbackQty,
      currencyDecimals: currencyDecimals,
    );
  }

  /// حفظ طبقة WAC المنفصلة في `item_valuations`.
  static Future<void> saveItemValuation(
    DatabaseExecutor db, {
    required String workspaceId,
    required int itemId,
    required String currency,
    required WacState state,
    int? lastMoveId,
    required String nowIso,
  }) async {
    try {
      final existing = await db.query(
        'item_valuations',
        columns: const ['id'],
        where: 'workspace_id = ? AND item_id = ?',
        whereArgs: [workspaceId, itemId],
        limit: 1,
      );
      final values = <String, Object?>{
        'workspace_id': workspaceId,
        'item_id': itemId,
        'currency': currency.trim().isEmpty ? 'YER' : currency.trim().toUpperCase(),
        'wac_cost': state.wacCost,
        'valuation_qty': state.valuationQty,
        'total_value': state.totalValue,
        if (lastMoveId != null) 'last_move_id': lastMoveId,
        'updated_at': nowIso,
      };
      if (existing.isNotEmpty) {
        await db.update(
          'item_valuations',
          values,
          where: 'id = ?',
          whereArgs: [existing.first['id']],
        );
      } else {
        await db.insert('item_valuations', values);
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('stock_ledger_engine.L798', e, stackTrace: st);
    }
  }
}
