// خدمة تأسيس قيود الرصيد الافتتاحي المفقودة (`StockKind.opening`) لمرة واحدة.
//
// مفصولة بالكامل عن `DataHealthService` لضمان بقاء لوحة الصحة 100% قراءة فقط.
// الشروط السيادية الإلزامية قبل أي تنفيذ:
// 1. المالك/المدير فقط (`isWorkspaceOwner == true`) وخارج وضع الزيارة.
// 2. وجود مخزن رئيسي واحد فقط (`defaultWarehousesCount == 1`).
// 3. لكل صنف مرشّح:
//    - رصيد موجب متطابق (`warehouse_stocks.quantity == items.quantity > 0`).
//    - صفر صفوف في `stock_moves` وصفر صفوف في `warehouse_transfers`.
// 4. أخذ لقطة أمان مسبقة (`Safety_Snapshot_Before_Restore`) قبل المعاملة.
// 5. إنشاء صف `StockKind.opening` بنفس الكمية الحالية دون المساس بـ `items.quantity`
//    أو `warehouse_stocks.quantity`، ومع وسم `__opening_already_applied: 1` عند المزامنة
//    كي لا يضاعف أي جهاز شريك الرصيد.
library;

import 'dart:io';

import 'package:sqflite/sqflite.dart';

import '../../core/ids.dart';
import '../../core/models.dart';
import '../backup_engine.dart';
import '../repository.dart';
import '../sync/ledger_protocol_sync.dart';
import '../sync/operation.dart';
import '../sync/stock_ledger_engine.dart';

/// عنصر مرشّح لتأسيس قيد رصيد افتتاحي (`StockKind.opening`) بدون تعديل رصيده.
class OpeningLedgerBackfillCandidate {
  final int itemId;
  final String itemName;
  final int warehouseId;
  final String warehouseName;
  final double quantity;
  final double buyPrice;
  final String currency;
  final DateTime? openingDate;
  final bool isMissingHistoricalOpening;

  const OpeningLedgerBackfillCandidate({
    required this.itemId,
    required this.itemName,
    required this.warehouseId,
    required this.warehouseName,
    required this.quantity,
    required this.buyPrice,
    required this.currency,
    this.openingDate,
    this.isMissingHistoricalOpening = false,
  });
}

/// نتيجة معاينة أو تنفيذ تأسيس القيود الافتتاحية.
class OpeningLedgerBackfillPreview {
  final String workspaceId;
  final int defaultWarehousesCount;
  final int? defaultWarehouseId;
  final String defaultWarehouseName;
  final bool allPeersUnderstandOpeningFlag;
  final List<OpeningLedgerBackfillCandidate> candidates;

  const OpeningLedgerBackfillPreview({
    required this.workspaceId,
    required this.defaultWarehousesCount,
    required this.defaultWarehouseId,
    required this.defaultWarehouseName,
    required this.allPeersUnderstandOpeningFlag,
    required this.candidates,
  });

  bool get hasSingleDefaultWarehouse => defaultWarehousesCount == 1;
  bool get canExecute => hasSingleDefaultWarehouse && candidates.isNotEmpty;
}

/// نتيجة تنفيذ التأسيس.
class OpeningLedgerBackfillResult {
  final int createdCount;
  final bool syncedToPeers;
  final File? safetySnapshotFile;
  final List<OpeningLedgerBackfillCandidate> createdItems;

  const OpeningLedgerBackfillResult({
    required this.createdCount,
    required this.syncedToPeers,
    this.safetySnapshotFile,
    required this.createdItems,
  });
}

/// خدمة مستقلة لتأسيس قيود `StockKind.opening` للأرصدة التأسيسية بدون تغيير الأرصدة.
class OpeningLedgerBackfillService {
  const OpeningLedgerBackfillService._();

  static Future<bool> _hasTable(DatabaseExecutor db, String table) async {
    final rows = await db.rawQuery(
      "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ? LIMIT 1",
      [table],
    );
    return rows.isNotEmpty;
  }

  /// معاينة قراءة فقط للأصناف المؤهلة لتأسيس `StockKind.opening`.
  static Future<OpeningLedgerBackfillPreview> previewCandidates(
    DatabaseExecutor db, {
    required String workspaceId,
    double epsilon = 1e-4,
  }) async {
    final ws = workspaceId.trim().isEmpty ? 'default' : workspaceId.trim();

    int defaultWarehousesCount = 0;
    int? defaultWhId;
    String defaultWhName = '';
    if (await _hasTable(db, 'warehouses')) {
      final whRows = await db.query(
        'warehouses',
        columns: const ['id', 'name', 'is_default'],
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

    final peersSafe = await allActiveDevicesSupportSingleStockMove(db, ws);

    if (defaultWarehousesCount != 1 || defaultWhId == null) {
      return OpeningLedgerBackfillPreview(
        workspaceId: ws,
        defaultWarehousesCount: defaultWarehousesCount,
        defaultWarehouseId: defaultWhId,
        defaultWarehouseName: defaultWhName,
        allPeersUnderstandOpeningFlag: peersSafe,
        candidates: const [],
      );
    }

    final itemRows = await db.query(
      'items',
      columns: const ['id', 'name', 'quantity', 'buy_price', 'currency'],
      where:
          "workspace_id = ? AND COALESCE(deleted_at, '') = '' AND COALESCE(is_deleted, 0) = 0",
      whereArgs: [ws],
      orderBy: 'id ASC',
    );

    final wsRows = await db.query(
      'warehouse_stocks',
      columns: const ['item_id', 'warehouse_id', 'quantity'],
      where: 'workspace_id = ?',
      whereArgs: [ws],
    );
    final wsQtyOnDefault = <int, double>{};
    final wsSumByItem = <int, double>{};
    for (final r in wsRows) {
      final itemId = (r['item_id'] as num).toInt();
      final whId = (r['warehouse_id'] as num).toInt();
      final q = StockLedgerMath.roundQty(
        ((r['quantity'] as num?) ?? 0).toDouble(),
      );
      wsSumByItem[itemId] =
          StockLedgerMath.roundQty((wsSumByItem[itemId] ?? 0.0) + q);
      if (whId == defaultWhId) {
        wsQtyOnDefault[itemId] = q;
      }
    }

    final itemsWithMoves = <int>{};
    final movesByPair = <String, List<Map<String, Object?>>>{};
    final earliestMoveByItem = <int, DateTime>{};
    final moveRows = await db.query(
      'stock_moves',
      columns: const [
        'id',
        'item_id',
        'warehouse_id',
        'kind',
        'quantity',
        'date',
        'created_at',
      ],
      where: "workspace_id = ? AND COALESCE(TRIM(deleted_at), '') = ''",
      whereArgs: [ws],
      orderBy: 'date ASC, created_at ASC, id ASC',
    );
    for (final m in moveRows) {
      final itemId = (m['item_id'] as num?)?.toInt();
      final whId = (m['warehouse_id'] as num?)?.toInt();
      if (itemId == null || itemId <= 0 || whId == null || whId <= 0) {
        continue;
      }
      itemsWithMoves.add(itemId);
      movesByPair.putIfAbsent('$itemId:$whId', () => []).add(m);
      final rawDate = '${m['date'] ?? m['created_at'] ?? ''}'.trim();
      final parsedDate = DateTime.tryParse(rawDate);
      if (parsedDate != null) {
        final prevEarliest = earliestMoveByItem[itemId];
        if (prevEarliest == null || parsedDate.isBefore(prevEarliest)) {
          earliestMoveByItem[itemId] = parsedDate;
        }
      }
    }

    final ledgerByPair = <String, double>{};
    final hasOpeningOrAdjustByPair = <String>{};
    for (final entry in movesByPair.entries) {
      var bal = 0.0;
      for (final m in entry.value) {
        final kind = '${m['kind'] ?? ''}'.trim();
        if (kind == StockKind.opening.code || kind == StockKind.adjust.code) {
          hasOpeningOrAdjustByPair.add(entry.key);
        }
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

    final itemsWithTransfers = <int>{};
    if (await _hasTable(db, 'warehouse_transfers') &&
        await _hasTable(db, 'warehouse_transfer_items')) {
      final trRows = await db.rawQuery(
        '''
        SELECT t.from_warehouse_id, t.to_warehouse_id, t.date, t.created_at,
               ti.item_id, ti.qty, ti.unit_factor
        FROM warehouse_transfers t
        INNER JOIN warehouse_transfer_items ti ON ti.transfer_id = t.id
        WHERE t.workspace_id = ? AND COALESCE(TRIM(t.deleted_at), '') = ''
        ''',
        [ws],
      );
      for (final tr in trRows) {
        final fromWh = (tr['from_warehouse_id'] as num).toInt();
        final toWh = (tr['to_warehouse_id'] as num).toInt();
        final itemId = (tr['item_id'] as num).toInt();
        itemsWithTransfers.add(itemId);
        final qty = ((tr['qty'] as num?) ?? 0).toDouble();
        final factor = ((tr['unit_factor'] as num?) ?? 1).toDouble();
        final safeFactor = (factor.isFinite && factor > 0) ? factor : 1.0;
        final baseQty = StockLedgerMath.roundQty(qty * safeFactor);
        final fromKey = '$itemId:$fromWh';
        final toKey = '$itemId:$toWh';
        ledgerByPair[fromKey] =
            StockLedgerMath.roundQty((ledgerByPair[fromKey] ?? 0.0) - baseQty);
        ledgerByPair[toKey] =
            StockLedgerMath.roundQty((ledgerByPair[toKey] ?? 0.0) + baseQty);
        final rawDate = '${tr['date'] ?? tr['created_at'] ?? ''}'.trim();
        final parsedDate = DateTime.tryParse(rawDate);
        if (parsedDate != null) {
          final prevEarliest = earliestMoveByItem[itemId];
          if (prevEarliest == null || parsedDate.isBefore(prevEarliest)) {
            earliestMoveByItem[itemId] = parsedDate;
          }
        }
      }
    }

    final candidates = <OpeningLedgerBackfillCandidate>[];
    for (final it in itemRows) {
      final itemId = (it['id'] as num).toInt();
      final itemQty = StockLedgerMath.roundQty(
        ((it['quantity'] as num?) ?? 0).toDouble(),
      );
      if (itemQty < -epsilon) continue;
      final defQty = wsQtyOnDefault[itemId];
      final sumQty = wsSumByItem[itemId] ?? 0.0;
      if (defQty == null) continue;
      if ((defQty - itemQty).abs() > epsilon) continue;
      if ((sumQty - itemQty).abs() > epsilon) continue;

      final pairKey = '$itemId:$defaultWhId';
      final hasAnyHistory =
          itemsWithMoves.contains(itemId) || itemsWithTransfers.contains(itemId);
      double openingQty;
      DateTime? openingDate;
      bool isHistorical = false;
      if (!hasAnyHistory) {
        if (itemQty <= epsilon) continue;
        openingQty = itemQty;
      } else {
        if (hasOpeningOrAdjustByPair.contains(pairKey)) continue;
        final ledgerQty = ledgerByPair[pairKey] ?? 0.0;
        final missingDelta = StockLedgerMath.roundQty(defQty - ledgerQty);
        if (missingDelta <= epsilon) continue;
        openingQty = missingDelta;
        final earliest = earliestMoveByItem[itemId];
        openingDate = earliest?.subtract(const Duration(seconds: 1));
        isHistorical = true;
      }

      final buyPrice = StockLedgerMath.roundQty(
        ((it['buy_price'] as num?) ?? 0).toDouble(),
      );
      final rawCur = '${it['currency'] ?? 'YER'}'.trim().toUpperCase();
      candidates.add(
        OpeningLedgerBackfillCandidate(
          itemId: itemId,
          itemName: '${it['name'] ?? '#$itemId'}',
          warehouseId: defaultWhId,
          warehouseName: defaultWhName.isEmpty ? 'المخزن الرئيسي' : defaultWhName,
          quantity: openingQty,
          buyPrice: buyPrice.isFinite && buyPrice >= 0 ? buyPrice : 0.0,
          currency: rawCur.isEmpty ? 'YER' : rawCur,
          openingDate: openingDate,
          isMissingHistoricalOpening: isHistorical,
        ),
      );
    }

    return OpeningLedgerBackfillPreview(
      workspaceId: ws,
      defaultWarehousesCount: defaultWarehousesCount,
      defaultWarehouseId: defaultWhId,
      defaultWarehouseName: defaultWhName,
      allPeersUnderstandOpeningFlag: peersSafe,
      candidates: candidates,
    );
  }

  /// معاينة مباشرة عبر [Repo] بدون أي تعديل.
  static Future<OpeningLedgerBackfillPreview> previewRepo(
    Repo repo, {
    double epsilon = 1e-4,
  }) async {
    final db = await repo.database;
    return previewCandidates(
      db,
      workspaceId: repo.requireWorkspaceId,
      epsilon: epsilon,
    );
  }

  /// ينفّذ تأسيس قيود `StockKind.opening` للأصناف المؤهلة فقط بدون تغيير أي رصيد:
  /// - يشترط `ownerConfirmed == true` وملكية المالك وخروج من وضع الزيارة.
  /// - يأخذ لقطة أمان مسبقة `Safety_Snapshot_Before_Restore` قبل بدء المعاملة.
  /// - يضيف `stock_moves(kind='opening')` بنفس الكمية دون المساس بـ `items.quantity`
  ///   أو `warehouse_stocks.quantity`.
  static Future<OpeningLedgerBackfillResult> executeBackfill(
    Repo repo, {
    required bool ownerConfirmed,
    bool pushToCloud = true,
    Directory? safetySnapshotDir,
    Future<void> Function()? onBeforeApply,
    double epsilon = 1e-4,
  }) async {
    if (!ownerConfirmed) {
      return const OpeningLedgerBackfillResult(
        createdCount: 0,
        syncedToPeers: false,
        createdItems: [],
      );
    }
    if (repo.isVisitMode) {
      throw StateError('وضع الزيارة للمعاينة فقط — أنهِ الزيارة للتأسيس.');
    }
    final isOwner = await repo.isWorkspaceOwner();
    if (!isOwner) {
      throw StateError(
        'تأسيس قيود الرصيد الافتتاحي محصور بحساب المالك/المدير فقط.',
      );
    }

    final db = await repo.database;
    final ws = repo.requireWorkspaceId;
    final preview = await previewCandidates(
      db,
      workspaceId: ws,
      epsilon: epsilon,
    );
    if (!preview.hasSingleDefaultWarehouse) {
      throw StateError(
        'يتطلب التأسيس وجود مخزن رئيسي واحد فقط (الحالي: ${preview.defaultWarehousesCount}).',
      );
    }
    if (preview.candidates.isEmpty) {
      return const OpeningLedgerBackfillResult(
        createdCount: 0,
        syncedToPeers: false,
        createdItems: [],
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

    final created = <OpeningLedgerBackfillCandidate>[];
    var syncedToPeers = false;

    await db.transaction((txn) async {
      // إعادة تحقق ذرية داخل المعاملة لضمان عدم وجود سباق أو تكرار.
      final freshPreview = await previewCandidates(
        txn,
        workspaceId: ws,
        epsilon: epsilon,
      );
      if (!freshPreview.hasSingleDefaultWarehouse ||
          freshPreview.candidates.isEmpty) {
        return;
      }
      final peersUnderstand =
          pushToCloud && await allActiveDevicesSupportSingleStockMove(txn, ws);
      final singleOp =
          peersUnderstand && await repo.isSingleStockMoveProtocolActive(txn);
      final rec = peersUnderstand ? await repo.newRecorder(txn) : null;
      final now = DateTime.now();

      for (final c in freshPreview.candidates) {
        final moveId = newGlobalId();
        final moveDate = c.openingDate ?? now;
        final moveMap = StockMove(
          id: moveId,
          itemId: c.itemId,
          kind: StockKind.opening,
          quantity: c.quantity,
          unitPrice: c.buyPrice,
          unitCost: c.buyPrice,
          wacAfter: c.buyPrice,
          qtyAfter: c.quantity,
          warehouseId: c.warehouseId,
          moveUid: 'opening_backfill_${ws}_${c.itemId}',
          notes: c.isMissingHistoricalOpening
              ? 'استكمال قيد رصيد افتتاحي مفقود (بدون تغيير الأرصدة)'
              : 'تأسيس قيد رصيد افتتاحي من الرصيد الحالي (بدون تغيير الأرصدة)',
          date: moveDate,
          createdAt: moveDate,
        ).toMap()
          ..['workspace_id'] = ws;
        await txn.insert('stock_moves', moveMap);

        if (rec != null) {
          syncedToPeers = true;
          await rec.record(
            entityType: EntityKind.stockMove,
            entityId: '$moveId',
            opType: OpKind.create,
            payload: <String, Object?>{
              ...moveMap,
              'id': moveId,
              if (singleOp) '__ledger_protocol': kLedgerProtocolModeV2Immutable,
              if (singleOp) '__single_op': 1,
              '__opening_already_applied': 1,
            },
          );
        }
        created.add(c);
      }
    });

    return OpeningLedgerBackfillResult(
      createdCount: created.length,
      syncedToPeers: syncedToPeers,
      safetySnapshotFile: snapshotFile,
      createdItems: created,
    );
  }
}
