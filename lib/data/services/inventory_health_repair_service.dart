// خدمة إصلاح آمنة ومفصولة عن لوحة فحص صحة البيانات (القراءة فقط):
// 1. استبعاد قيود الرصيد الافتتاحي المكررة (Soft-Delete بـ deleted_at دون حذف فعلي).
// 2. ربط حركات المخزون القديمة بلا مخزن (`warehouse_id IS NULL OR <= 0`) بالمخزن الرئيسي
//    الوحيد فقط عندما يوجد مخزن رئيسي نشط واحد بالضبط.
// 3. لا تمس `items.quantity` أو `warehouse_stocks.quantity` إطلاقاً.
// 4. تتطلب المالك/المدير + الخروج من وضع الزيارة + لقطة أمان مسبقة قبل أي كتابة.
library;

import 'dart:io';

import 'package:sqflite/sqflite.dart';

import '../../core/database.dart';
import '../backup_engine.dart';
import '../repository.dart';
import '../sync/operation.dart';
import '../sync/stock_ledger_engine.dart';

class InventoryHealthRepairPreview {
  final String workspaceId;
  final int defaultWarehousesCount;
  final int? defaultWarehouseId;
  final String defaultWarehouseName;
  final List<int> duplicateOpeningMoveIds;
  final List<int> orphanWarehouseMoveIds;

  const InventoryHealthRepairPreview({
    required this.workspaceId,
    required this.defaultWarehousesCount,
    required this.defaultWarehouseId,
    required this.defaultWarehouseName,
    required this.duplicateOpeningMoveIds,
    required this.orphanWarehouseMoveIds,
  });

  bool get hasSingleDefaultWarehouse =>
      defaultWarehousesCount == 1 && defaultWarehouseId != null;

  int get duplicateOpeningCount => duplicateOpeningMoveIds.length;
  int get orphanWarehouseCount =>
      hasSingleDefaultWarehouse ? orphanWarehouseMoveIds.length : 0;
  bool get hasWork => duplicateOpeningCount > 0 || orphanWarehouseCount > 0;
}

class InventoryHealthRepairResult {
  final int softDeletedDuplicateOpenings;
  final int assignedWarehouseMoves;
  final File? safetySnapshotFile;

  const InventoryHealthRepairResult({
    required this.softDeletedDuplicateOpenings,
    required this.assignedWarehouseMoves,
    this.safetySnapshotFile,
  });
}

class InventoryHealthRepairService {
  InventoryHealthRepairService._();

  static Future<bool> _hasTable(DatabaseExecutor db, String table) async {
    final rows = await db.rawQuery(
      "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ? LIMIT 1",
      [table],
    );
    return rows.isNotEmpty;
  }

  /// معاينة قراءة فقط 100% لقيود الافتتاحي المكررة وحركات المخزون بلا مخزن.
  static Future<InventoryHealthRepairPreview> previewRepair(
    DatabaseExecutor db, {
    required String workspaceId,
  }) async {
    final ws = workspaceId.trim().isEmpty ? 'default' : workspaceId.trim();
    var defaultWarehousesCount = 0;
    int? defaultWhId;
    var defaultWhName = '';
    if (await _hasTable(db, 'warehouses')) {
      final whRows = await db.query(
        'warehouses',
        columns: const ['id', 'name'],
        where:
            "workspace_id = ? AND COALESCE(TRIM(deleted_at), '') = '' AND COALESCE(active, 1) = 1 AND COALESCE(is_default, 0) = 1",
        whereArgs: [ws],
        orderBy: 'id ASC',
      );
      defaultWarehousesCount = whRows.length;
      if (whRows.length == 1) {
        defaultWhId = (whRows.first['id'] as num?)?.toInt();
        defaultWhName = '${whRows.first['name'] ?? 'المخزن الرئيسي'}'.trim();
      }
    }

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
    final allOrphanIds = <int>{};
    for (final row in moveRows) {
      final rec = StockLedgerMoveRecord.fromMap(row);
      if (rec.id == null || rec.itemId <= 0) continue;
      rawMovesByItem.putIfAbsent(rec.itemId, () => []).add(rec);
      if (rec.warehouseId == null || rec.warehouseId! <= 0) {
        allOrphanIds.add(rec.id!);
      }
    }

    final dupIds = <int>{};
    for (final itemMoves in rawMovesByItem.values) {
      final dedup = StockLedgerFoldResult.deduplicateOpeningMoves(itemMoves);
      if (dedup.skippedCount <= 0) continue;
      final keptIds = <int>{
        for (final m in dedup.moves)
          if (m.id != null) m.id!,
      };
      for (final m in itemMoves) {
        if (m.id != null && !keptIds.contains(m.id!)) {
          dupIds.add(m.id!);
        }
      }
    }

    // استبعاد أي حركة افتتاحي مكررة من قائمة الربط بالمخزن الرئيسي حتى لا نربط حركة ملغاة.
    final orphanToAssign = allOrphanIds.difference(dupIds).toList()..sort();
    final sortedDups = dupIds.toList()..sort();

    return InventoryHealthRepairPreview(
      workspaceId: ws,
      defaultWarehousesCount: defaultWarehousesCount,
      defaultWarehouseId: defaultWhId,
      defaultWarehouseName: defaultWhName,
      duplicateOpeningMoveIds: sortedDups,
      orphanWarehouseMoveIds: orphanToAssign,
    );
  }

  static Future<InventoryHealthRepairPreview> previewRepo(Repo repo) async {
    final db = await repo.database;
    return previewRepair(db, workspaceId: repo.requireWorkspaceId);
  }

  /// ينفّذ الإصلاح الآمن (Soft-Delete للمكرر + ربط اليتيم بالمخزن الرئيسي الوحيد)
  /// دون المساس بأي رصيد في `items.quantity` أو `warehouse_stocks.quantity`.
  static Future<InventoryHealthRepairResult> executeRepair(
    Repo repo, {
    required bool ownerConfirmed,
    Directory? safetySnapshotDir,
    Future<void> Function()? onBeforeApply,
  }) async {
    if (!ownerConfirmed) {
      return const InventoryHealthRepairResult(
        softDeletedDuplicateOpenings: 0,
        assignedWarehouseMoves: 0,
      );
    }
    if (repo.isVisitMode) {
      throw StateError('وضع الزيارة للمعاينة فقط — أنهِ الزيارة قبل الإصلاح.');
    }
    final isOwner = await repo.isWorkspaceOwner();
    if (!isOwner) {
      throw StateError('تنظيف قيود الدفتر وربط المخزن محصور بحساب المالك/المدير فقط.');
    }

    final db = await repo.database;
    final ws = repo.requireWorkspaceId;
    final preview = await previewRepair(db, workspaceId: ws);
    if (!preview.hasWork) {
      return const InventoryHealthRepairResult(
        softDeletedDuplicateOpenings: 0,
        assignedWarehouseMoves: 0,
      );
    }

    File? snapshotFile;
    if (onBeforeApply != null) {
      await onBeforeApply();
    } else {
      snapshotFile = await BackupEngine.createSafetySnapshotBeforeRestore(
        repo,
        targetDir: safetySnapshotDir,
      );
    }

    var softDeleted = 0;
    var assigned = 0;
    final nowIso = DateTime.now().toIso8601String();

    await db.transaction((txn) async {
      final fresh = await previewRepair(txn, workspaceId: ws);
      if (!fresh.hasWork) return;

      await AppDatabase.runWithStockMoveResetAllowed(txn, () async {
        for (final id in fresh.duplicateOpeningMoveIds) {
          final updated = await txn.update(
            'stock_moves',
            {'deleted_at': nowIso},
            where:
                "id = ? AND workspace_id = ? AND COALESCE(TRIM(deleted_at), '') = ''",
            whereArgs: [id, ws],
          );
          softDeleted += updated;
          if (updated > 0 && repo.hasDeviceId) {
            await repo.queueOperation(
              entityType: EntityKind.stockMove,
              entityId: '$id',
              opType: OpKind.delete_,
              payload: {
                'id': id,
                'workspace_id': ws,
                'deleted_at': nowIso,
                '__no_stock_delta': 1,
                '__from_repair': 1,
              },
              executor: txn,
            );
          }
        }

        if (fresh.hasSingleDefaultWarehouse &&
            fresh.defaultWarehouseId != null &&
            fresh.orphanWarehouseMoveIds.isNotEmpty) {
          final whId = fresh.defaultWarehouseId!;
          for (final id in fresh.orphanWarehouseMoveIds) {
            final updated = await txn.update(
              'stock_moves',
              {'warehouse_id': whId},
              where:
                  "id = ? AND workspace_id = ? AND COALESCE(TRIM(deleted_at), '') = '' AND (warehouse_id IS NULL OR warehouse_id <= 0)",
              whereArgs: [id, ws],
            );
            assigned += updated;
            if (updated > 0 && repo.hasDeviceId) {
              await repo.queueOperation(
                entityType: EntityKind.stockMove,
                entityId: '$id',
                opType: OpKind.update,
                payload: {
                  'id': id,
                  'workspace_id': ws,
                  'warehouse_id': whId,
                  'updated_at': nowIso,
                  '__no_stock_delta': 1,
                  '__from_repair': 1,
                },
                executor: txn,
              );
            }
          }
        }
      });
    });

    return InventoryHealthRepairResult(
      softDeletedDuplicateOpenings: softDeleted,
      assignedWarehouseMoves: assigned,
      safetySnapshotFile: snapshotFile,
    );
  }
}
