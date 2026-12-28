// بوابة الكتابة الوحيدة للمخزون (Single Write Gateway) — المرحلة 2.
//
// المبدأ المحاسبي السيادي:
// كل تعديل كمي على `warehouse_stocks.quantity` أو `items.quantity` داخل
// المحرك الأساسي يمر عبر هذه البوابة فقط، داخل `Transaction` ذرية:
//   1. تسجيل حركة موثّقة غير قابلة للتعديل في `stock_moves` بمعرّف `move_uid`
//      فريد لكل `(workspace_id, move_uid)` (مانع تكرار Idempotent).
//   2. إعادة احتساب `warehouse_stocks.quantity` و`items.quantity` ذرياً من
//      دفتر المخزون/أرصدة المخازن داخل نفس المعاملة.
library;

import 'package:sqflite/sqflite.dart';

import '../../core/diagnostic_logger.dart';
import '../../core/ids.dart';
import 'stock_ledger_engine.dart';

/// نتيجة تنفيذ عملية كتابة كمية عبر بوابة المخزون الوحيدة.
class StockWriteResult {
  final int? moveId;
  final String moveUid;
  final bool deduplicated;
  final double? warehouseQty;
  final double itemTotalQty;

  const StockWriteResult({
    required this.moveId,
    required this.moveUid,
    required this.deduplicated,
    required this.warehouseQty,
    required this.itemTotalQty,
  });
}

/// بوابة الكتابة الوحيدة لتعديلات كميات المخزون (`stock_moves` -> `warehouse_stocks` -> `items`).
class StockWriteGateway {
  StockWriteGateway._();

  /// يضمن وجود قيمة غير فارغة لـ `move_uid` في كل حركة مخزون.
  static String ensureMoveUid(
    String? candidate, {
    required String workspaceId,
    required int itemId,
    required String kind,
    required int moveId,
  }) {
    final clean = (candidate ?? '').trim();
    if (clean.isNotEmpty) return clean;
    final ws = workspaceId.trim().isEmpty ? 'default' : workspaceId.trim();
    return 'mv_${ws}_${itemId}_${kind}_$moveId';
  }

  /// إدراج حركة في `stock_moves` مع احترام قيد `UNIQUE(workspace_id, move_uid)`.
  /// عند تكرار `(workspace_id, move_uid)` تُعيد `deduplicated: true` مع معرّف الصف الموجود
  /// دون مضاعفة أي رصيد.
  static Future<({int moveId, String moveUid, bool deduplicated})>
      insertStockMoveIdempotent(
    DatabaseExecutor txn, {
    required Map<String, Object?> moveMap,
  }) async {
    final ws = '${moveMap['workspace_id'] ?? 'default'}'.trim().isEmpty
        ? 'default'
        : '${moveMap['workspace_id'] ?? 'default'}'.trim();
    final itemId = (moveMap['item_id'] as num?)?.toInt() ?? 0;
    final kind = '${moveMap['kind'] ?? 'adjust'}'.trim();
    final moveId = (moveMap['id'] as num?)?.toInt() ?? newGlobalId();
    final moveUid = ensureMoveUid(
      moveMap['move_uid'] as String?,
      workspaceId: ws,
      itemId: itemId,
      kind: kind,
      moveId: moveId,
    );

    final existing = await txn.query(
      'stock_moves',
      columns: const ['id'],
      where: 'workspace_id = ? AND move_uid = ?',
      whereArgs: [ws, moveUid],
      limit: 1,
    );
    if (existing.isNotEmpty) {
      return (
        moveId: (existing.first['id'] as num).toInt(),
        moveUid: moveUid,
        deduplicated: true,
      );
    }

    final row = Map<String, Object?>.from(moveMap)
      ..['id'] = moveId
      ..['workspace_id'] = ws
      ..['move_uid'] = moveUid;
    final insertedId = await txn.insert('stock_moves', row);
    return (moveId: insertedId, moveUid: moveUid, deduplicated: false);
  }

  /// كتابة كمية `items.quantity` حصراً عبر البوابة الوحيدة داخل معاملة قائمة.
  static Future<void> writeItemQuantityInTxn(
    DatabaseExecutor txn, {
    required Object itemId,
    required double quantity,
    required String updatedAt,
    Map<String, Object?>? extraColumns,
  }) async {
    final rounded = StockLedgerMath.roundQty(quantity);
    if (extraColumns == null || extraColumns.isEmpty) {
      await txn.rawUpdate(
        'UPDATE items SET quantity = ?, updated_at = ? WHERE id = ?',
        [rounded, updatedAt, itemId],
      );
      return;
    }
    final payload = <String, Object?>{
      ...extraColumns,
      'quantity': rounded,
      'updated_at': updatedAt,
    };
    await txn.update(
      'items',
      payload,
      where: 'id = ?',
      whereArgs: [itemId],
    );
  }

  /// كتابة كمية `warehouse_stocks.quantity` حصراً عبر البوابة الوحيدة داخل معاملة قائمة.
  static Future<void> writeWarehouseStockQuantityInTxn(
    DatabaseExecutor txn, {
    required Object rowId,
    required double quantity,
    required String updatedAt,
    Map<String, Object?>? extraColumns,
  }) async {
    final rounded = StockLedgerMath.roundQty(quantity);
    if (extraColumns == null || extraColumns.isEmpty) {
      await txn.rawUpdate(
        'UPDATE warehouse_stocks SET quantity = ?, updated_at = ? WHERE id = ?',
        [rounded, updatedAt, rowId],
      );
      return;
    }
    final payload = <String, Object?>{
      ...extraColumns,
      'quantity': rounded,
      'updated_at': updatedAt,
    };
    await txn.update(
      'warehouse_stocks',
      payload,
      where: 'id = ?',
      whereArgs: [rowId],
    );
  }

  /// إعادة احتساب إجمالي `items.quantity` من مجموع `warehouse_stocks` للمخازن غير المحذوفة.
  /// يحافظ على المخازن ذات `active = 0` دون حذفها أو دمجها تلقائياً.
  static Future<double?> recomputeItemQtyFromWarehousesInTxn(
    DatabaseExecutor txn, {
    required Object itemId,
    required String nowIso,
    bool includeDisabledWarehouses = true,
  }) async {
    try {
      final rows = includeDisabledWarehouses
          ? await txn.rawQuery(
              '''
              SELECT ws.id, ws.warehouse_id, ws.quantity, ws.updated_at,
                     COALESCE(w.is_default, 0) AS is_default
              FROM warehouse_stocks ws
              INNER JOIN warehouses w ON w.id = ws.warehouse_id
              WHERE ws.item_id = ?
                AND COALESCE(TRIM(w.deleted_at), '') = ''
              ''',
              [itemId],
            )
          : await txn.rawQuery(
              '''
              SELECT ws.id, ws.warehouse_id, ws.quantity, ws.updated_at,
                     COALESCE(w.is_default, 0) AS is_default
              FROM warehouse_stocks ws
              INNER JOIN warehouses w ON w.id = ws.warehouse_id
              WHERE ws.item_id = ?
                AND COALESCE(TRIM(w.deleted_at), '') = ''
                AND COALESCE(w.active, 1) = 1
              ''',
              [itemId],
            );
      if (rows.isEmpty) return null;
      var sum = 0.0;
      for (final r in rows) {
        sum = StockLedgerMath.roundQty(
          sum + ((r['quantity'] as num?)?.toDouble() ?? 0.0),
        );
      }
      await writeItemQuantityInTxn(
        txn,
        itemId: itemId,
        quantity: sum,
        updatedAt: nowIso,
      );
      return sum;
    } catch (e, st) {
      DiagnosticLogger.instance.recordError(
        'stock_write_gateway.recomputeItemQty',
        e,
        stackTrace: st,
      );
      return null;
    }
  }

  /// بوابة ذرية واحدة: تسجّل حركة في `stock_moves` بـ `UNIQUE(workspace_id, move_uid)`،
  /// وتعيد احتساب `warehouse_stocks.quantity` و`items.quantity` داخل نفس المعاملة.
  static Future<StockWriteResult> recordMoveAndRecomputeInTxn(
    DatabaseExecutor txn, {
    required Map<String, Object?> moveMap,
    required double? nextWarehouseQty,
    required double nextItemTotalQty,
    required String nowIso,
  }) async {
    final ins = await insertStockMoveIdempotent(txn, moveMap: moveMap);
    if (ins.deduplicated) {
      final curItem = await txn.query(
        'items',
        columns: const ['quantity'],
        where: 'id = ?',
        whereArgs: [moveMap['item_id']],
        limit: 1,
      );
      final curQty = curItem.isEmpty
          ? 0.0
          : StockLedgerMath.roundQty(
              ((curItem.first['quantity'] as num?) ?? 0.0).toDouble(),
            );
      return StockWriteResult(
        moveId: ins.moveId,
        moveUid: ins.moveUid,
        deduplicated: true,
        warehouseQty: nextWarehouseQty,
        itemTotalQty: curQty,
      );
    }

    final ws = '${moveMap['workspace_id'] ?? 'default'}'.trim().isEmpty
        ? 'default'
        : '${moveMap['workspace_id'] ?? 'default'}'.trim();
    final itemId = moveMap['item_id'];
    final whId = (moveMap['warehouse_id'] as num?)?.toInt();

    if (whId != null && whId > 0 && nextWarehouseQty != null) {
      final whRows = await txn.query(
        'warehouse_stocks',
        columns: const ['id'],
        where: 'workspace_id = ? AND warehouse_id = ? AND item_id = ?',
        whereArgs: [ws, whId, itemId],
        limit: 1,
      );
      if (whRows.isNotEmpty) {
        await writeWarehouseStockQuantityInTxn(
          txn,
          rowId: whRows.first['id']!,
          quantity: nextWarehouseQty,
          updatedAt: nowIso,
        );
      } else {
        await txn.insert('warehouse_stocks', {
          'id': newGlobalId(),
          'workspace_id': ws,
          'warehouse_id': whId,
          'item_id': itemId,
          'quantity': StockLedgerMath.roundQty(nextWarehouseQty),
          'min_quantity': 0.0,
          'updated_at': nowIso,
        });
      }
    }

    final roundedTotal = StockLedgerMath.roundQty(nextItemTotalQty);
    await writeItemQuantityInTxn(
      txn,
      itemId: itemId!,
      quantity: roundedTotal,
      updatedAt: nowIso,
    );

    return StockWriteResult(
      moveId: ins.moveId,
      moveUid: ins.moveUid,
      deduplicated: false,
      warehouseQty: nextWarehouseQty == null
          ? null
          : StockLedgerMath.roundQty(nextWarehouseQty),
      itemTotalQty: roundedTotal,
    );
  }
}
