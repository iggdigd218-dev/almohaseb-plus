import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/diagnostic_logger.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/services/inventory_health_repair_service.dart';
import 'package:nexora_app/data/services/inventory_ledger_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  const wsId = 'WS-HEALTH-DEDUP';
  late Directory tmp;
  late Database db;
  late Repo repo;
  late int mainWhId;

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    DiagnosticLogger.instance.clearForTest();
    DiagnosticLogger.instance.debugSink = (_) {};
    tmp = await Directory.systemTemp.createTemp('nexora_health_dedup_');
    db = await databaseFactory.openDatabase(
      '${tmp.path}/app.db',
      options: OpenDatabaseOptions(
        onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON'),
      ),
    );
    await AppDatabase.createSchema(db);
    repo = Repo(databaseProvider: () async => db);
    await db.delete('workspaces');
    final now = DateTime.now().toIso8601String();
    await db.insert('workspaces', {
      'id': wsId,
      'name': 'منشأة اختبار صحة البيانات',
      'created_at': now,
      'updated_at': now,
    });
    await repo.setSetting('sync.deviceId', 'dev-owner');
    await repo.setSetting('sync.workspaceId', wsId);
    await db.insert(
      'sync_meta',
      {'key': 'workspaceId', 'value': wsId},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await db.insert(
      'sync_meta',
      {'key': 'workspaceMode', 'value': 'host'},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await db.insert(
      'sync_meta',
      {'key': 'ownerDeviceId', 'value': 'dev-owner'},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await repo.initSyncInfra();
    repo.debugSetWorkspaceId(wsId);
    await db.insert('warehouses', {
      'id': 10,
      'workspace_id': wsId,
      'name': 'المخزن الرئيسي',
      'is_default': 1,
      'active': 1,
      'created_at': now,
      'updated_at': now,
      'deleted_at': '',
    });
    mainWhId = 10;
  });

  tearDown(() async {
    DiagnosticLogger.instance.debugSink = null;
    await db.close();
    await tmp.delete(recursive: true);
  });

  Future<void> seedItemWithDuplicateOpening(int id, String name, double qty) async {
    const now = '2026-01-01T10:00:00.000Z';
    const later = '2026-01-02T10:00:00.000Z';
    await db.insert('items', {
      'id': id,
      'workspace_id': wsId,
      'name': name,
      'quantity': qty,
      'unit': 'حبة',
      'sell_price': 100.0,
      'buy_price': 50.0,
      'currency': 'YER',
      'is_active': 1,
      'is_deleted': 0,
      'created_at': now,
      'updated_at': now,
      'deleted_at': '',
    });
    await db.insert('warehouse_stocks', {
      'workspace_id': wsId,
      'warehouse_id': mainWhId,
      'item_id': id,
      'quantity': qty,
      'updated_at': now,
    });
    await db.insert('stock_moves', {
      'id': id * 100 + 1,
      'workspace_id': wsId,
      'item_id': id,
      'warehouse_id': mainWhId,
      'kind': 'opening',
      'quantity': qty,
      'move_uid': 'opening_init_${wsId}_$id',
      'notes': 'رصيد افتتاحي عند إنشاء الصنف',
      'date': now,
      'created_at': now,
      'deleted_at': '',
    });
    await db.insert('stock_moves', {
      'id': id * 100 + 2,
      'workspace_id': wsId,
      'item_id': id,
      'warehouse_id': mainWhId,
      'kind': 'opening',
      'quantity': qty,
      'move_uid': 'opening_backfill_${wsId}_$id',
      'notes': 'تأسيس قيد رصيد افتتاحي من الرصيد الحالي (بدون تغيير الأرصدة)',
      'date': later,
      'created_at': later,
      'deleted_at': '',
    });
  }

  test('inspectDetailedHealth deduplicates duplicate opening moves (4+4->4, 5+5->5, 3+3->3)', () async {
    await seedItemWithDuplicateOpening(1, 'توصيلات LT 12a', 4);
    await seedItemWithDuplicateOpening(2, 'توصيلات LT 9a', 5);
    await seedItemWithDuplicateOpening(3, 'توصيلات LT 2a', 3);

    final report = await InventoryLedgerService.inspectDetailedHealth(
      db,
      workspaceId: wsId,
    );

    expect(report.mismatchedPairsCount, 0);
    expect(report.matchedPairsCount, 3);
    expect(report.duplicateOpeningsSkippedCount, 3);
    expect(report.itemTotalMismatchesCount, 0);
  });

  test('inspectDetailedHealth deduplicates null-warehouse duplicate opening against concrete opening', () async {
    await seedItemWithDuplicateOpening(4, 'خازن اصفر قوة 20الف', 4);
    await db.insert('stock_moves', {
      'id': 499,
      'workspace_id': wsId,
      'item_id': 4,
      'warehouse_id': null,
      'kind': 'opening',
      'quantity': 4,
      'move_uid': '',
      'notes': 'رصيد افتتاحي عند إنشاء الصنف',
      'date': '2026-01-03T10:00:00.000Z',
      'created_at': '2026-01-03T10:00:00.000Z',
      'deleted_at': '',
    });

    final report = await InventoryLedgerService.inspectDetailedHealth(
      db,
      workspaceId: wsId,
    );

    expect(report.mismatchedPairsCount, 0);
    expect(report.matchedPairsCount, 1);
    expect(report.duplicateOpeningsSkippedCount, 2);
    expect(report.missingWarehouseMovesCount, 1);
  });

  test('InventoryHealthRepairService soft-deletes duplicates and links orphan moves without altering balances', () async {
    await seedItemWithDuplicateOpening(5, 'اشتراك الوحش 7', 5);
    // حركة قديمة صالحة بلا warehouse_id (ليست مكررة)
    await db.insert('stock_moves', {
      'id': 598,
      'workspace_id': wsId,
      'item_id': 5,
      'warehouse_id': null,
      'kind': 'purchase',
      'quantity': 0,
      'move_uid': 'legacy_purch_5',
      'notes': 'حركة شراء قديمة بلا مخزن',
      'date': '2026-01-04T10:00:00.000Z',
      'created_at': '2026-01-04T10:00:00.000Z',
      'deleted_at': '',
    });

    expect(repo.requireWorkspaceId, wsId);
    final preview = await InventoryHealthRepairService.previewRepair(
      db,
      workspaceId: wsId,
    );
    expect(preview.duplicateOpeningCount, 1);
    expect(preview.orphanWarehouseCount, 1);

    final res = await InventoryHealthRepairService.executeRepair(
      repo,
      ownerConfirmed: true,
      onBeforeApply: () async {},
    );
    expect(res.softDeletedDuplicateOpenings, 1);
    expect(res.assignedWarehouseMoves, 1);

    // الأرصدة الفعلية لم تُمس مطلقاً
    final itemRow = await db.query('items', where: 'id = ?', whereArgs: [5]);
    expect((itemRow.first['quantity'] as num).toDouble(), 5.0);
    final whRow = await db.query('warehouse_stocks', where: 'item_id = ?', whereArgs: [5]);
    expect((whRow.first['quantity'] as num).toDouble(), 5.0);

    // بعد الإصلاح: صفر مكررات وصفر حركات بلا مخزن وصفر فروقات
    final after = await InventoryLedgerService.inspectDetailedHealth(
      db,
      workspaceId: wsId,
    );
    expect(after.duplicateOpeningsSkippedCount, 0);
    expect(after.missingWarehouseMovesCount, 0);
    expect(after.mismatchedPairsCount, 0);
    expect(after.matchedPairsCount, 1);
  });
}
