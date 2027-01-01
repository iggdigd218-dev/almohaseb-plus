// خدمة دفتر أستاذ المخزون المستقلة (المرحلة 4).
//
// توحّد المسؤوليات الخاصة بـ:
// - حسابات الكمية الدقيقة والوحدات المتعددة (baseQuantityForUnit).
// - الجرد بالفرق النسبي (computeDeltaAdjustment) لمنع طمس مبيعات أوفلاين.
// - التحويل بين المخازن وعكس التحويل مع الحفاظ على ثبات الإجمالي الكلي.
// - طبقة متوسط التكلفة المرجح (WAC) المعزولة عن البيع السالب والتحويلات.
// - التحقق الرياضي الصارم من ثوابت المخزون الثلاثية:
//   SUM(دفتر المخزن + التحويلات) == warehouse_stocks.quantity == items.quantity
library;

import 'package:sqflite/sqflite.dart';

import '../../core/models.dart';
import '../repository.dart';
import '../sync/stock_ledger_engine.dart';

export '../sync/stock_ledger_engine.dart'
    show
        StockLedgerFoldResult,
        StockLedgerMath,
        StockLedgerMoveRecord,
        StockLedgerPairKey,
        StockLedgerStore,
        WacState;

/// نتيجة فحص ثلاثية القراءة فقط لزوج `(صنف + مخزن)`.
class InventoryPairHealthCheck {
  final int itemId;
  final String itemName;
  final int warehouseId;
  final String warehouseName;
  final double ledgerQty;
  final double warehouseStockQty;
  final double itemTotalQty;
  final double warehouseSumQty;
  final bool pairMatched;
  final bool itemTotalMatched;
  final bool isBaselineWithoutLedger;
  final bool isMissingHistoricalOpening;
  final double missingOpeningDelta;
  final bool isOrphanItem;
  final int orphanMovesCount;

  const InventoryPairHealthCheck({
    required this.itemId,
    required this.itemName,
    required this.warehouseId,
    required this.warehouseName,
    required this.ledgerQty,
    required this.warehouseStockQty,
    required this.itemTotalQty,
    required this.warehouseSumQty,
    required this.pairMatched,
    required this.itemTotalMatched,
    this.isBaselineWithoutLedger = false,
    this.isMissingHistoricalOpening = false,
    this.missingOpeningDelta = 0.0,
    this.isOrphanItem = false,
    this.orphanMovesCount = 0,
  });

  bool get isMatched => pairMatched && itemTotalMatched;

  bool get needsOpeningBackfill =>
      isBaselineWithoutLedger || isMissingHistoricalOpening;

  /// (ب) اختلاف الدفتر عن رصيد مخزن متوازن على صنف نشط
  bool get isLedgerVsBalancedMismatch =>
      !isOrphanItem &&
      (needsOpeningBackfill || (itemTotalMatched && !pairMatched));

  /// (ج) انحراف حرج فعلي بين مجموع المخازن وإجمالي الصنف النشط
  bool get isCriticalWarehouseVsItemMismatch =>
      !isOrphanItem && !itemTotalMatched;

  bool get isRealMismatch => !isMatched && !needsOpeningBackfill;
}

/// ملخص مخزن نشط لأغراض لوحة صحة البيانات (قراءة فقط).
class WarehouseHealthItem {
  final int id;
  final String name;
  final bool isDefault;
  final bool active;

  const WarehouseHealthItem({
    required this.id,
    required this.name,
    required this.isDefault,
    required this.active,
  });
}

/// تقرير تفصيلي شامل لصحة المخزون والمخازن (قراءة فقط 100%).
class InventoryDetailedHealthReport {
  final String workspaceId;
  final int itemsChecked;
  final int warehousePairsChecked;
  final int matchedPairsCount;
  final int mismatchedPairsCount;
  final int baselineWithoutLedgerCount;
  final int missingHistoricalOpeningCount;
  final int missingWarehouseMovesCount;
  final int duplicateOpeningsSkippedCount;
  final int itemTotalMismatchesCount;
  final int valuationAnomaliesCount;
  final List<InventoryPairHealthCheck> pairs;
  final List<WarehouseHealthItem> activeWarehouses;
  final int defaultWarehousesCount;
  final List<String> mismatches;

  const InventoryDetailedHealthReport({
    required this.workspaceId,
    required this.itemsChecked,
    required this.warehousePairsChecked,
    required this.matchedPairsCount,
    required this.mismatchedPairsCount,
    this.baselineWithoutLedgerCount = 0,
    this.missingHistoricalOpeningCount = 0,
    this.missingWarehouseMovesCount = 0,
    this.duplicateOpeningsSkippedCount = 0,
    required this.itemTotalMismatchesCount,
    required this.valuationAnomaliesCount,
    required this.pairs,
    required this.activeWarehouses,
    required this.defaultWarehousesCount,
    required this.mismatches,
  });

  int get activeWarehousesCount => activeWarehouses.length;
  int get pendingOpeningBackfillCount =>
      baselineWithoutLedgerCount + missingHistoricalOpeningCount;
  bool get hasDuplicateMainWarehouse => defaultWarehousesCount > 1;
  bool get isValid => mismatches.isEmpty;

  /// (أ) حركات/أرصدة يتيمة لأصناف محذوفة أو مفقودة
  List<InventoryPairHealthCheck> get orphanPairs =>
      pairs.where((p) => p.isOrphanItem).toList(growable: false);

  /// (ب) اختلاف الدفتر عن الرصيد المتطابق على أصناف نشطة (غير متطابقة)
  List<InventoryPairHealthCheck> get ledgerVsBalancedMismatchPairs =>
      pairs
          .where((p) => !p.isOrphanItem && !p.isMatched && p.itemTotalMatched)
          .toList(growable: false);

  /// (ج) انحراف حرج فعلي بين مجموع المخازن وإجمالي الصنف النشط
  List<InventoryPairHealthCheck> get criticalWarehouseVsItemPairs =>
      pairs
          .where((p) => p.isCriticalWarehouseVsItemMismatch)
          .toList(growable: false);

  int get totalOrphanMovesCount =>
      orphanPairs.fold<int>(0, (acc, p) => acc + p.orphanMovesCount);

  List<InventoryPairHealthCheck> get mismatchedPairs =>
      pairs.where((p) => p.isRealMismatch).toList(growable: false);

  List<InventoryPairHealthCheck> get baselineWithoutLedgerPairs =>
      pairs.where((p) => p.isBaselineWithoutLedger).toList(growable: false);

  List<InventoryPairHealthCheck> get missingHistoricalOpeningPairs =>
      pairs.where((p) => p.isMissingHistoricalOpening).toList(growable: false);

  List<InventoryPairHealthCheck> get pendingOpeningBackfillPairs =>
      pairs.where((p) => p.needsOpeningBackfill).toList(growable: false);

  InventoryLedgerInvariantReport toInvariantReport() =>
      InventoryLedgerInvariantReport(
        workspaceId: workspaceId,
        itemsChecked: itemsChecked,
        warehousePairsChecked: warehousePairsChecked,
        mismatches: mismatches,
      );
}

/// تقرير فحص الثوابت الرياضية لدفتر المخزون داخل منشأة واحدة.
class InventoryLedgerInvariantReport {
  final String workspaceId;
  final int itemsChecked;
  final int warehousePairsChecked;
  final List<String> mismatches;

  const InventoryLedgerInvariantReport({
    required this.workspaceId,
    required this.itemsChecked,
    required this.warehousePairsChecked,
    required this.mismatches,
  });

  bool get isValid => mismatches.isEmpty;

  @override
  String toString() => isValid
      ? 'OK(ws=$workspaceId, items=$itemsChecked, pairs=$warehousePairsChecked)'
      : 'MISMATCH(ws=$workspaceId, count=${mismatches.length}): ${mismatches.join(' | ')}';
}

/// خدمة موحّدة لعمليات دفتر المخزون، تفوّض التنفيذ الذري لـ [Repo]
/// دون تغيير أي واجهة قائمة أو كسر العمل أوفلاين.
class InventoryLedgerService {
  final Repo repo;

  const InventoryLedgerService(this.repo);

  /// تحويل كمية بوحدة فرعية (مثل كرتون × 12) إلى الكمية الأساسية بدقة 6 خانات عشرية.
  static double baseQuantityForUnit(double quantity, double unitFactor) {
    final safeFactor =
        (unitFactor.isFinite && unitFactor > 0) ? unitFactor : 1.0;
    return StockLedgerMath.roundQty(quantity * safeFactor);
  }

  /// حساب فرق الجرد النسبي الآمن مقارنةً بالرصيد المسجّل فعلياً داخل المخزن.
  static double computeDeltaAdjustment({
    required double currentWarehouseQty,
    required double countedQty,
  }) =>
      StockLedgerMath.roundQty(countedQty - currentWarehouseQty);

  /// هل وضع العملية الواحدة لحركات المخزون (`v2_immutable` + كل الأجهزة >= 3.99.11) نشط؟
  Future<bool> isSingleOpModeActive(DatabaseExecutor ex) =>
      repo.isSingleStockMoveProtocolActive(ex);

  /// تسجيل حركة مخزون ذرية (بيع / شراء / مرتجع / تسوية / عكس).
  Future<int> addMove(StockMove move) => repo.addStockMove(move);

  /// تسجيل جرد بالفرق (delta) لمخزن وصنف محددين بحيث لا تُطمس الحركات المتزامنة.
  Future<int> recordDeltaAdjust({
    required int itemId,
    required int warehouseId,
    required double deltaQty,
    double unitPrice = 0,
    String notes = 'تسوية جرد بالفرق',
    DateTime? date,
  }) async {
    final safeDelta = StockLedgerMath.roundQty(deltaQty);
    if (safeDelta.abs() <= StockLedgerMath.kQtyEpsilon) {
      return 0;
    }
    final dt = date ?? DateTime.now();
    final kind = safeDelta > 0 ? StockKind.purchase : StockKind.sale;
    return repo.addStockMove(
      StockMove(
        itemId: itemId,
        warehouseId: warehouseId,
        kind: kind,
        quantity: safeDelta.abs(),
        unitPrice: unitPrice,
        notes: '$notes [delta:${safeDelta >= 0 ? '+' : ''}$safeDelta]',
        date: dt,
        createdAt: dt,
      ),
    );
  }

  /// تنفيذ تحويل مخزني ذري بين مخزنين مع حظر التحويل بالسالب من المخزن المصدر.
  Future<int> transferBetweenWarehouses({
    required int fromWarehouseId,
    required int toWarehouseId,
    required List<WarehouseTransferItem> items,
    String notes = '',
    DateTime? date,
  }) =>
      repo.createWarehouseTransfer(
        fromWarehouseId: fromWarehouseId,
        toWarehouseId: toWarehouseId,
        items: items,
        notes: notes,
        date: date,
      );

  /// عكس سند تحويل مخزني معتمد بسند عكسي موثّق.
  Future<int> reverseTransfer(int transferId, {String reason = ''}) =>
      repo.reverseWarehouseTransfer(transferId, reason: reason);

  /// تحميل حالة متوسط التكلفة المرجح (WAC) لصنف محدد.
  Future<WacState> loadValuation(
    DatabaseExecutor ex, {
    required String workspaceId,
    required int itemId,
    required double fallbackBuyPrice,
    required double fallbackQty,
    int currencyDecimals = 2,
  }) =>
      StockLedgerStore.loadItemValuation(
        ex,
        workspaceId: workspaceId,
        itemId: itemId,
        fallbackBuyPrice: fallbackBuyPrice,
        fallbackQty: fallbackQty,
        currencyDecimals: currencyDecimals,
      );

  /// يتحقق من وجود جدول داخل SQLite بقراءة خالصة (صفر كتابة).
  static Future<bool> _hasTable(DatabaseExecutor db, String table) async {
    final rows = await db.rawQuery(
      "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ? LIMIT 1",
      [table],
    );
    return rows.isNotEmpty;
  }

  /// فحص تفصيلي ثلاثي قراءة فقط 100% لجميع `(صنف + مخزن)` والمخازن النشطة.
  /// لا يفتح أي معاملة كتابة ولا ينشئ أو يعدّل أي جدول أو سجل.
  static Future<InventoryDetailedHealthReport> inspectDetailedHealth(
    DatabaseExecutor db, {
    required String workspaceId,
    double epsilon = 1e-4,
  }) async {
    final ws = workspaceId.trim().isEmpty ? 'default' : workspaceId.trim();
    final mismatches = <String>[];

    final itemRows = await db.query(
      'items',
      columns: const ['id', 'name', 'quantity'],
      where:
          "COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ? "
          "AND COALESCE(archived, 0) = 0 "
          "AND (is_deleted = 0 OR is_deleted IS NULL) "
          "AND (deleted_at IS NULL OR TRIM(deleted_at) = '' OR LOWER(TRIM(deleted_at)) = 'null')",
      whereArgs: [ws, ws],
    );
    final itemNameById = <int, String>{};
    final itemQtyById = <int, double>{};
    for (final it in itemRows) {
      final id = (it['id'] as num).toInt();
      itemNameById[id] = '${it['name'] ?? '#$id'}';
      itemQtyById[id] = StockLedgerMath.roundQty(
        ((it['quantity'] as num?) ?? 0).toDouble(),
      );
    }

    final activeWarehouses = <WarehouseHealthItem>[];
    final warehouseNameById = <int, String>{};
    var defaultWarehousesCount = 0;
    if (await _hasTable(db, 'warehouses')) {
      final whRows = await db.query(
        'warehouses',
        columns: const ['id', 'name', 'is_default', 'active'],
        where:
            "workspace_id = ? AND COALESCE(TRIM(deleted_at), '') = '' AND COALESCE(active, 1) = 1",
        whereArgs: [ws],
        orderBy: 'is_default DESC, id ASC',
      );
      for (final w in whRows) {
        final id = (w['id'] as num).toInt();
        final name = '${w['name'] ?? '#$id'}';
        final isDef = ((w['is_default'] as num?) ?? 0).toInt() == 1;
        final active = ((w['active'] as num?) ?? 1).toInt() == 1;
        warehouseNameById[id] = name;
        if (isDef) defaultWarehousesCount++;
        activeWarehouses.add(
          WarehouseHealthItem(
            id: id,
            name: name,
            isDefault: isDef,
            active: active,
          ),
        );
      }
    }

    final whStockRows = await db.query(
      'warehouse_stocks',
      columns: const ['item_id', 'warehouse_id', 'quantity'],
      where: 'workspace_id = ?',
      whereArgs: [ws],
    );
    final wsQtyByPair = <String, double>{};
    final wsSumByItem = <int, double>{};
    for (final r in whStockRows) {
      final itemId = (r['item_id'] as num).toInt();
      final whId = (r['warehouse_id'] as num).toInt();
      final q = StockLedgerMath.roundQty(
        ((r['quantity'] as num?) ?? 0).toDouble(),
      );
      wsQtyByPair['$itemId:$whId'] = q;
      wsSumByItem[itemId] = StockLedgerMath.roundQty(
        (wsSumByItem[itemId] ?? 0.0) + q,
      );
    }

    // 1. حساب رصيد كل `(item_id, warehouse_id)` من دفتر الحركات غير المحذوفة،
    //    مع إزالة قيود الافتتاحي المكررة (نفس move_uid أو نفس القيد التأسيسي) عبر
    //    StockLedgerFoldResult.deduplicateOpeningMoves لمنع المضاعفة الكاذبة (4→8، 3→6، 5→10).
    List<Map<String, Object?>> moveRows;
    try {
      moveRows = await db.query(
        'stock_moves',
        columns: const [
          'id',
          'item_id',
          'warehouse_id',
          'kind',
          'quantity',
          'reverses_move_id',
          'move_uid',
          'notes',
          'date',
          'created_at',
        ],
        where: "workspace_id = ? AND COALESCE(TRIM(deleted_at), '') = ''",
        whereArgs: [ws],
        orderBy: 'date ASC, created_at ASC, id ASC',
      );
    } on DatabaseException catch (e) {
      if (!'$e'.contains('move_uid')) rethrow;
      moveRows = await db.query(
        'stock_moves',
        columns: const [
          'id',
          'item_id',
          'warehouse_id',
          'kind',
          'quantity',
          'reverses_move_id',
          'notes',
          'date',
          'created_at',
        ],
        where: "workspace_id = ? AND COALESCE(TRIM(deleted_at), '') = ''",
        whereArgs: [ws],
        orderBy: 'date ASC, created_at ASC, id ASC',
      );
    }
    final rawMovesByItem = <int, List<StockLedgerMoveRecord>>{};
    final itemsWithAnyMoves = <int>{};
    final movesCountByPair = <String, int>{};
    var missingWarehouseMovesCount = 0;
    for (final m in moveRows) {
      final rec = StockLedgerMoveRecord.fromMap(m);
      if (rec.itemId <= 0) continue;
      if (rec.warehouseId == null || rec.warehouseId! <= 0) {
        missingWarehouseMovesCount++;
      } else {
        itemsWithAnyMoves.add(rec.itemId);
        final pk = '${rec.itemId}:${rec.warehouseId}';
        movesCountByPair[pk] = (movesCountByPair[pk] ?? 0) + 1;
      }
      rawMovesByItem.putIfAbsent(rec.itemId, () => []).add(rec);
    }

    final movesByPair = <String, List<StockLedgerMoveRecord>>{};
    var duplicateOpeningsSkippedCount = 0;
    for (final itemMoves in rawMovesByItem.values) {
      final dedup = StockLedgerFoldResult.deduplicateOpeningMoves(itemMoves);
      duplicateOpeningsSkippedCount += dedup.skippedCount;
      for (final rec in dedup.moves) {
        final whId = rec.warehouseId;
        if (whId == null || whId <= 0) continue;
        movesByPair.putIfAbsent('${rec.itemId}:$whId', () => []).add(rec);
      }
    }

    final ledgerByPair = <String, double>{};
    final hasOpeningOrAdjustByPair = <String>{};
    for (final entry in movesByPair.entries) {
      var bal = 0.0;
      for (final m in entry.value) {
        if (m.kind == StockKind.opening || m.kind == StockKind.adjust) {
          hasOpeningOrAdjustByPair.add(entry.key);
        }
        if (m.kind == StockKind.adjust) {
          bal = m.quantity;
        } else if (m.kind == StockKind.reversal) {
          bal += m.quantity;
        } else {
          bal += StockKind.signForCode(m.kind.code) * m.quantity;
        }
      }
      ledgerByPair[entry.key] = StockLedgerMath.roundQty(bal);
    }

    // 2. إضافة أثر التحويلات المخزنية المعتمدة (بما فيها السندات العكسية التي تلغي الأصل).
    final itemsWithAnyTransfers = <int>{};
    if (await _hasTable(db, 'warehouse_transfers') &&
        await _hasTable(db, 'warehouse_transfer_items')) {
      final transferRows = await db.rawQuery(
        '''
        SELECT t.from_warehouse_id, t.to_warehouse_id, ti.item_id, ti.qty, ti.unit_factor
        FROM warehouse_transfers t
        INNER JOIN warehouse_transfer_items ti ON ti.transfer_id = t.id
        WHERE t.workspace_id = ? AND COALESCE(TRIM(t.deleted_at), '') = ''
        ''',
        [ws],
      );
      for (final tr in transferRows) {
        final fromWh = (tr['from_warehouse_id'] as num).toInt();
        final toWh = (tr['to_warehouse_id'] as num).toInt();
        final itemId = (tr['item_id'] as num).toInt();
        itemsWithAnyTransfers.add(itemId);
        final qty = ((tr['qty'] as num?) ?? 0).toDouble();
        final factor = ((tr['unit_factor'] as num?) ?? 1).toDouble();
        final baseQty = baseQuantityForUnit(qty, factor);
        final fromKey = '$itemId:$fromWh';
        final toKey = '$itemId:$toWh';
        ledgerByPair[fromKey] =
            StockLedgerMath.roundQty((ledgerByPair[fromKey] ?? 0.0) - baseQty);
        ledgerByPair[toKey] =
            StockLedgerMath.roundQty((ledgerByPair[toKey] ?? 0.0) + baseQty);
      }
    }

    final itemTotalMatchedById = <int, bool>{};
    var itemTotalMismatchesCount = 0;
    for (final it in itemRows) {
      final itemId = (it['id'] as num).toInt();
      final itemQty = itemQtyById[itemId] ?? 0.0;
      final wsSum = wsSumByItem[itemId] ?? 0.0;
      final ok = (itemQty - wsSum).abs() <= epsilon;
      itemTotalMatchedById[itemId] = ok;
      if (!ok) {
        itemTotalMismatchesCount++;
        mismatches.add(
          'item=$itemId items.quantity=$itemQty sum(warehouse_stocks)=$wsSum',
        );
      }
    }

    final allPairs = <String>{...ledgerByPair.keys, ...wsQtyByPair.keys};
    final sortedPairs = allPairs.toList()..sort();
    final pairChecks = <InventoryPairHealthCheck>[];
    var matchedPairs = 0;
    var mismatchedPairs = 0;
    var baselineWithoutLedgerCount = 0;
    var missingHistoricalOpeningCount = 0;

    for (final pair in sortedPairs) {
      final parts = pair.split(':');
      final itemId = int.tryParse(parts[0]) ?? 0;
      final whId = parts.length > 1 ? (int.tryParse(parts[1]) ?? 0) : 0;
      final itemQty = itemQtyById[itemId] ?? 0.0;
      final ledgerQty = ledgerByPair[pair] ?? 0.0;
      final stockQty = wsQtyByPair[pair] ?? 0.0;
      final pairMatched = (ledgerQty - stockQty).abs() <= epsilon;
      final itemTotalOk = itemTotalMatchedById[itemId] ?? true;
      final hasAnyItemHistory =
          itemsWithAnyMoves.contains(itemId) || itemsWithAnyTransfers.contains(itemId);
      final hasOpeningOrAdjust = hasOpeningOrAdjustByPair.contains(pair);
      final missingOpeningDelta = StockLedgerMath.roundQty(stockQty - ledgerQty);

      // رصيد تأسيسي بلا دفتر حركات: صفر صفوف في stock_moves وصفر تحويلات للصنف،
      // مع تطابق رصيد warehouse_stocks مع items.quantity (رصيد سابق لتطبيق دفتر الحركات).
      final isBaselineNoLedger = !pairMatched &&
          itemTotalOk &&
          stockQty > epsilon &&
          (stockQty - itemQty).abs() <= epsilon &&
          !hasAnyItemHistory;

      // رصيد متطابق ينقصه قيد افتتاحي: يملك حركات بيع/شراء/تحويل تاريخية لكن بلا
      // قيد opening أو adjust، والفرق `warehouse_stocks - ledger > 0` يمثل القيد الافتتاحي المفقود
      // (يشمل الأصناف التي نفدت وأصبح رصيدها الفعلي صفراً بينما دفترها سالب مثل -1).
      final isMissingHistoricalOpening = !pairMatched &&
          !isBaselineNoLedger &&
          itemTotalOk &&
          stockQty >= -epsilon &&
          (stockQty - itemQty).abs() <= epsilon &&
          !hasOpeningOrAdjust &&
          missingOpeningDelta > epsilon;

      if (!pairMatched && !isBaselineNoLedger && !isMissingHistoricalOpening) {
        mismatches.add(
          'pair=$pair ledger=$ledgerQty warehouse_stocks=$stockQty',
        );
      }
      final isOrphanItem = !itemNameById.containsKey(itemId);
      final orphanMoves = isOrphanItem ? (movesCountByPair[pair] ?? 0) : 0;
      final check = InventoryPairHealthCheck(
        itemId: itemId,
        itemName: itemNameById[itemId] ?? 'صنف #$itemId',
        warehouseId: whId,
        warehouseName: warehouseNameById[whId] ?? 'مخزن #$whId',
        ledgerQty: ledgerQty,
        warehouseStockQty: stockQty,
        itemTotalQty: itemQty,
        warehouseSumQty: wsSumByItem[itemId] ?? 0.0,
        pairMatched: pairMatched,
        itemTotalMatched: itemTotalOk,
        isBaselineWithoutLedger: !isOrphanItem && isBaselineNoLedger,
        isMissingHistoricalOpening: !isOrphanItem && isMissingHistoricalOpening,
        missingOpeningDelta:
            (!isOrphanItem && (isBaselineNoLedger || isMissingHistoricalOpening))
                ? missingOpeningDelta
                : 0.0,
        isOrphanItem: isOrphanItem,
        orphanMovesCount: orphanMoves,
      );
      pairChecks.add(check);
      if (check.isBaselineWithoutLedger) {
        baselineWithoutLedgerCount++;
      } else if (check.isMissingHistoricalOpening) {
        missingHistoricalOpeningCount++;
      } else if (check.isMatched) {
        matchedPairs++;
      } else {
        mismatchedPairs++;
      }
    }

    var valuationAnomaliesCount = 0;
    if (await _hasTable(db, 'item_valuations')) {
      final valRows = await db.query(
        'item_valuations',
        columns: const ['item_id', 'wac_cost'],
        where: 'workspace_id = ?',
        whereArgs: [ws],
      );
      for (final v in valRows) {
        final cost = ((v['wac_cost'] as num?) ?? 0).toDouble();
        if (!cost.isFinite || cost < -epsilon) {
          valuationAnomaliesCount++;
          mismatches.add(
            'item_valuations item=${v['item_id']} invalid wac_cost=$cost',
          );
        }
      }
    }

    return InventoryDetailedHealthReport(
      workspaceId: ws,
      itemsChecked: itemRows.length,
      warehousePairsChecked: allPairs.length,
      matchedPairsCount: matchedPairs,
      mismatchedPairsCount: mismatchedPairs,
      baselineWithoutLedgerCount: baselineWithoutLedgerCount,
      missingHistoricalOpeningCount: missingHistoricalOpeningCount,
      missingWarehouseMovesCount: missingWarehouseMovesCount,
      duplicateOpeningsSkippedCount: duplicateOpeningsSkippedCount,
      itemTotalMismatchesCount: itemTotalMismatchesCount,
      valuationAnomaliesCount: valuationAnomaliesCount,
      pairs: pairChecks,
      activeWarehouses: activeWarehouses,
      defaultWarehousesCount: defaultWarehousesCount,
      mismatches: mismatches,
    );
  }

  /// يتحقق من الثوابت المحاسبية الثلاثية داخل المنشأة:
  /// 1. لكل `(item_id, warehouse_id)`: مجموع دفتر الحركات والتحويلات == `warehouse_stocks.quantity`.
  /// 2. لكل `item_id`: مجموع `warehouse_stocks.quantity` == `items.quantity`.
  /// 3. لكل `item_valuations`: قيمة `wac_cost` محدودة وغير سالبة.
  static Future<InventoryLedgerInvariantReport> verifyWorkspaceInvariants(
    DatabaseExecutor db, {
    required String workspaceId,
    double epsilon = 1e-4,
  }) async {
    final detailed = await inspectDetailedHealth(
      db,
      workspaceId: workspaceId,
      epsilon: epsilon,
    );
    return detailed.toInvariantReport();
  }
}
