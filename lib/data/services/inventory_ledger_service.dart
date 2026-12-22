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

  /// يتحقق من الثوابت المحاسبية الثلاثية داخل المنشأة:
  /// 1. لكل `(item_id, warehouse_id)`: مجموع دفتر الحركات والتحويلات == `warehouse_stocks.quantity`.
  /// 2. لكل `item_id`: مجموع `warehouse_stocks.quantity` == `items.quantity`.
  /// 3. لكل `item_valuations`: قيمة `wac_cost` محدودة وغير سالبة.
  static Future<InventoryLedgerInvariantReport> verifyWorkspaceInvariants(
    DatabaseExecutor db, {
    required String workspaceId,
    double epsilon = 1e-4,
  }) async {
    final ws = workspaceId.trim().isEmpty ? 'default' : workspaceId.trim();
    final mismatches = <String>[];

    final itemRows = await db.query(
      'items',
      columns: const ['id', 'quantity'],
      where:
          "workspace_id = ? AND COALESCE(deleted_at, '') = '' AND COALESCE(is_deleted, 0) = 0",
      whereArgs: [ws],
    );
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
      final q = StockLedgerMath.roundQty(((r['quantity'] as num?) ?? 0).toDouble());
      wsQtyByPair['$itemId:$whId'] = q;
      wsSumByItem[itemId] = StockLedgerMath.roundQty((wsSumByItem[itemId] ?? 0.0) + q);
    }

    // 1. حساب رصيد كل `(item_id, warehouse_id)` من دفتر الحركات غير المحذوفة.
    final moveRows = await db.query(
      'stock_moves',
      columns: const [
        'id',
        'item_id',
        'warehouse_id',
        'kind',
        'quantity',
        'reverses_move_id',
        'date',
        'created_at',
      ],
      where: "workspace_id = ? AND COALESCE(TRIM(deleted_at), '') = ''",
      whereArgs: [ws],
      orderBy: 'date ASC, created_at ASC, id ASC',
    );
    final movesByPair = <String, List<Map<String, Object?>>>{};
    for (final m in moveRows) {
      final itemId = (m['item_id'] as num?)?.toInt();
      final whId = (m['warehouse_id'] as num?)?.toInt();
      if (itemId == null || whId == null || whId <= 0) continue;
      movesByPair.putIfAbsent('$itemId:$whId', () => []).add(m);
    }

    final ledgerByPair = <String, double>{};
    for (final entry in movesByPair.entries) {
      var bal = 0.0;
      for (final m in entry.value) {
        final kind = '${m['kind'] ?? ''}'.trim();
        final q = ((m['quantity'] as num?) ?? 0).toDouble();
        if (kind == StockKind.adjust.code) {
          bal = q;
        } else if (kind == StockKind.reversal.code) {
          bal += q;
        } else {
          bal += StockKind.signForCode(kind) * q;
        }
      }
      ledgerByPair[entry.key] = StockLedgerMath.roundQty(bal);
    }

    // 2. إضافة أثر التحويلات المخزنية المعتمدة (بما فيها السندات العكسية التي تلغي الأصل).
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

    final allPairs = <String>{...ledgerByPair.keys, ...wsQtyByPair.keys};
    for (final pair in allPairs) {
      final ledgerQty = ledgerByPair[pair] ?? 0.0;
      final stockQty = wsQtyByPair[pair] ?? 0.0;
      if ((ledgerQty - stockQty).abs() > epsilon) {
        mismatches.add(
          'pair=$pair ledger=$ledgerQty warehouse_stocks=$stockQty',
        );
      }
    }

    for (final it in itemRows) {
      final itemId = (it['id'] as num).toInt();
      final itemQty = StockLedgerMath.roundQty(((it['quantity'] as num?) ?? 0).toDouble());
      final wsSum = wsSumByItem[itemId] ?? 0.0;
      if ((itemQty - wsSum).abs() > epsilon) {
        mismatches.add(
          'item=$itemId items.quantity=$itemQty sum(warehouse_stocks)=$wsSum',
        );
      }
    }

    try {
      final valRows = await db.query(
        'item_valuations',
        columns: const ['item_id', 'wac_cost'],
        where: 'workspace_id = ?',
        whereArgs: [ws],
      );
      for (final v in valRows) {
        final cost = ((v['wac_cost'] as num?) ?? 0).toDouble();
        if (!cost.isFinite || cost < -epsilon) {
          mismatches.add('item_valuations item=${v['item_id']} invalid wac_cost=$cost');
        }
      }
    } catch (_) {}

    return InventoryLedgerInvariantReport(
      workspaceId: ws,
      itemsChecked: itemRows.length,
      warehousePairsChecked: allPairs.length,
      mismatches: mismatches,
    );
  }
}
