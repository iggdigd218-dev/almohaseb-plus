import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/sync/apply_remote.dart';
import 'package:nexora_app/data/sync/conflict_resolver.dart';
import 'package:nexora_app/data/sync/operation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory tmp;
  late Database db;
  late Repo repo;
  late ConflictResolver resolver;

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    tmp = await Directory.systemTemp.createTemp('almohaseb_wh_dedup_');
    db = await databaseFactory.openDatabase(
      '${tmp.path}/wh_dedup.db',
      options: OpenDatabaseOptions(
        onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON'),
      ),
    );
    await AppDatabase.createSchema(db);
    repo = Repo(databaseProvider: () async => db);
    await repo.initSyncInfra();
    resolver = ConflictResolver();
  });

  tearDown(() async {
    await db.close();
    if (tmp.existsSync()) {
      await tmp.delete(recursive: true);
    }
  });

  test('canonicalMainWarehouseIdForWorkspace is deterministic, disjoint, and JS-safe', () {
    const wsA = 'workspace-alpha-001';
    const wsB = 'workspace-beta-002';
    final a1 = AppDatabase.canonicalMainWarehouseIdForWorkspace(wsA);
    final a2 = AppDatabase.canonicalMainWarehouseIdForWorkspace(wsA);
    final b1 = AppDatabase.canonicalMainWarehouseIdForWorkspace(wsB);

    expect(a1, equals(a2));
    expect(a1, isNot(equals(b1)));
    expect(a1, greaterThanOrEqualTo(900000000000000));
    expect(a1, lessThan(999999999999999));
    expect(b1, greaterThanOrEqualTo(900000000000000));
    expect(b1, lessThan(999999999999999));
  });

  test('healDuplicateMainWarehouses merges duplicate MAIN without doubling overlapping stock or touching real branches', () async {
    final now = DateTime.now().toIso8601String();
    final ws = repo.requireWorkspaceId;

    await db.delete('warehouses');
    const winnerId = 1001;
    const dupId = 1002;
    const branchId = 1003;
    const otherItemId = 2001;
    const elegantItemId = 2002;

    await db.insert('warehouses', {
      'id': winnerId,
      'workspace_id': ws,
      'name': 'المخزن الرئيسي',
      'code': 'MAIN',
      'is_default': 1,
      'active': 1,
      'deleted_at': '',
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('warehouses', {
      'id': dupId,
      'workspace_id': ws,
      'name': 'المخزن الرئيسي',
      'code': 'WH-01',
      'is_default': 1,
      'active': 1,
      'deleted_at': '',
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('warehouses', {
      'id': branchId,
      'workspace_id': ws,
      'name': 'مخزن الفرع الثاني',
      'code': 'BR-02',
      'is_default': 0,
      'active': 1,
      'deleted_at': '',
      'created_at': now,
      'updated_at': now,
    });

    await db.insert('items', {
      'id': otherItemId,
      'workspace_id': ws,
      'name': 'صنف أول',
      'quantity': 10.0,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('items', {
      'id': elegantItemId,
      'workspace_id': ws,
      'name': 'الرجل الانيق',
      'quantity': 46.0,
      'created_at': now,
      'updated_at': now,
    });
    // Record item.create(0) + purchase(+23)
    await db.insert('operations', {
      'id': 'op-create-elegant',
      'parent_op_id': '',
      'workspace_id': ws,
      'device_id': 'DEV-1',
      'user_id': 1,
      'entity_type': 'item',
      'entity_id': '$elegantItemId',
      'op_type': 'create',
      'version': 1,
      'payload': jsonEncode({'id': elegantItemId, 'name': 'الرجل الانيق', 'quantity': 0.0}),
      'device_time': now,
      'timestamp': now,
    });
    await db.insert('stock_moves', {
      'id': 3001,
      'workspace_id': ws,
      'item_id': elegantItemId,
      'warehouse_id': dupId,
      'kind': 'purchase',
      'quantity': 23.0,
      'date': now,
      'created_at': now,
    });

    // winnerId has 2 rows, dupId has 1 overlapping row (23 each -> must NOT become 46!)
    await db.insert('warehouse_stocks', {
      'id': 4001,
      'workspace_id': ws,
      'warehouse_id': winnerId,
      'item_id': otherItemId,
      'quantity': 10.0,
      'updated_at': now,
    });
    await db.insert('warehouse_stocks', {
      'id': 4002,
      'workspace_id': ws,
      'warehouse_id': winnerId,
      'item_id': elegantItemId,
      'quantity': 23.0,
      'updated_at': now,
    });
    await db.insert('warehouse_stocks', {
      'id': 4003,
      'workspace_id': ws,
      'warehouse_id': dupId,
      'item_id': elegantItemId,
      'quantity': 23.0,
      'updated_at': now,
    });

    // Transfer referencing dupId must be relinked to winnerId
    await db.insert('warehouse_transfers', {
      'id': 5001,
      'workspace_id': ws,
      'number': 'TR-1',
      'from_warehouse_id': dupId,
      'to_warehouse_id': branchId,
      'date': now,
      'created_at': now,
      'updated_at': now,
    });

    final merged = await ApplyRemoteOp.healDuplicateMainWarehouses(db, workspaceId: ws);
    expect(merged, equals(1));

    // Active warehouses should be winner + real branch only (dup soft-deleted)
    final activeWhs = await db.query(
      'warehouses',
      where: "workspace_id = ? AND COALESCE(TRIM(deleted_at), '') = ''",
      whereArgs: [ws],
    );
    expect(activeWhs.map((e) => e['id']).toSet(), equals({winnerId, branchId}));

    // Transfer & stock_move relinked to winnerId
    final tr = await db.query('warehouse_transfers', where: 'id = 5001');
    expect(tr.first['from_warehouse_id'], equals(winnerId));
    expect(tr.first['to_warehouse_id'], equals(branchId));

    final mv = await db.query('stock_moves', where: 'id = 3001');
    expect(mv.first['warehouse_id'], equals(winnerId));

    // Item quantity recomputed accurately to 23 (NOT 46!)
    final item = await db.query('items', where: 'id = ?', whereArgs: [elegantItemId]);
    expect((item.first['quantity'] as num).toDouble(), closeTo(23.0, 0.001));

    final wsRows = await db.query(
      'warehouse_stocks',
      where: 'workspace_id = ? AND item_id = ?',
      whereArgs: [ws, elegantItemId],
    );
    expect(wsRows.length, equals(1));
    expect(wsRows.first['warehouse_id'], equals(winnerId));
    expect((wsRows.first['quantity'] as num).toDouble(), closeTo(23.0, 0.001));

    // Alias stored
    final alias = await db.query(
      'settings',
      where: 'key = ?',
      whereArgs: ['warehouse_id_alias:$dupId'],
    );
    expect(alias.first['value'], equals('$winnerId'));
  });

  test('remote duplicate MAIN warehouse creates alias and prevents missing_parent_fk quarantine', () async {
    final now = DateTime.now().toIso8601String();
    final ws = repo.requireWorkspaceId;
    await db.delete('warehouses');
    const localMainId = 6001;
    const remoteDupId = 6002;
    const itemId = 6100;

    await db.insert('warehouses', {
      'id': localMainId,
      'workspace_id': ws,
      'name': 'المخزن الرئيسي',
      'code': 'MAIN',
      'is_default': 1,
      'active': 1,
      'deleted_at': '',
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('items', {
      'id': itemId,
      'workspace_id': ws,
      'name': 'صنف اختبار',
      'quantity': 0.0,
      'created_at': now,
      'updated_at': now,
    });

    await db.transaction((txn) async {
      final appliedWh = await repo.applyRemoteOperation(
        txn,
        SyncOperation(
          id: 'op-remote-dup-wh',
          parentOpId: '',
          workspaceId: ws,
          deviceId: 'DEV-PEER',
          userId: 1,
          entityType: EntityKind.warehouse,
          entityId: '$remoteDupId',
          opType: OpKind.create,
          version: 1,
          timestamp: now,
          deviceTime: now,
          payload: {
            'id': remoteDupId,
            'workspace_id': ws,
            'name': 'المخزن الرئيسي',
            'code': 'WH-01',
            'is_default': 1,
            'active': 1,
            'created_at': now,
            'updated_at': now,
          },
        ),
        resolver,
      );
      expect(appliedWh, isTrue);

      final appliedMove = await repo.applyRemoteOperation(
        txn,
        SyncOperation(
          id: 'op-remote-move-via-alias',
          parentOpId: '',
          workspaceId: ws,
          deviceId: 'DEV-PEER',
          userId: 1,
          entityType: EntityKind.stockMove,
          entityId: '6200',
          opType: OpKind.create,
          version: 1,
          timestamp: now,
          deviceTime: now,
          payload: {
            'id': 6200,
            'workspace_id': ws,
            'item_id': itemId,
            'warehouse_id': remoteDupId,
            'kind': 'purchase',
            'quantity': 5.0,
            'date': now,
            'created_at': now,
          },
        ),
        resolver,
      );
      expect(appliedMove, isTrue);
    });

    final whs = await db.query(
      'warehouses',
      where: "workspace_id = ? AND COALESCE(TRIM(deleted_at), '') = ''",
      whereArgs: [ws],
    );
    expect(whs.length, equals(1));
    expect(whs.first['id'], equals(localMainId));

    final mv = await db.query('stock_moves', where: 'id = 6200');
    expect(mv.length, equals(1));
    expect(mv.first['warehouse_id'], equals(localMainId));
  });

  test('remote purchase +23 does not double to 46 when item.create was 0 and items.quantity was prematurely 23', () async {
    final now = DateTime.now().toIso8601String();
    final ws = repo.requireWorkspaceId;
    await db.delete('warehouses');
    const whId = 7001;
    const itemId = 7002;

    await db.insert('warehouses', {
      'id': whId,
      'workspace_id': ws,
      'name': 'المخزن الرئيسي',
      'code': 'MAIN',
      'is_default': 1,
      'active': 1,
      'deleted_at': '',
      'created_at': now,
      'updated_at': now,
    });
    // Simulate premature items.quantity = 23 with no warehouse_stocks row yet
    await db.insert('items', {
      'id': itemId,
      'workspace_id': ws,
      'name': 'الرجل الانيق',
      'quantity': 23.0,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('operations', {
      'id': 'op-item-create-0',
      'parent_op_id': '',
      'workspace_id': ws,
      'device_id': 'DEV-PEER',
      'user_id': 1,
      'entity_type': 'item',
      'entity_id': '$itemId',
      'op_type': 'create',
      'version': 1,
      'payload': jsonEncode({'id': itemId, 'name': 'الرجل الانيق', 'quantity': 0.0}),
      'device_time': now,
      'timestamp': now,
    });

    await db.transaction((txn) async {
      await repo.applyRemoteOperation(
        txn,
        SyncOperation(
          id: 'op-purchase-23',
          parentOpId: '',
          workspaceId: ws,
          deviceId: 'DEV-PEER',
          userId: 1,
          entityType: EntityKind.stockMove,
          entityId: '7100',
          opType: OpKind.create,
          version: 1,
          timestamp: now,
          deviceTime: now,
          payload: {
            'id': 7100,
            'workspace_id': ws,
            'item_id': itemId,
            'warehouse_id': whId,
            'kind': 'purchase',
            'quantity': 23.0,
            'date': now,
            'created_at': now,
          },
        ),
        resolver,
      );
    });

    final item = await db.query('items', where: 'id = ?', whereArgs: [itemId]);
    expect((item.first['quantity'] as num).toDouble(), closeTo(23.0, 0.001));

    final wsRow = await db.query(
      'warehouse_stocks',
      where: 'workspace_id = ? AND warehouse_id = ? AND item_id = ?',
      whereArgs: [ws, whId, itemId],
    );
    expect((wsRow.first['quantity'] as num).toDouble(), closeTo(23.0, 0.001));
  });

  test('__is_wh_seed and uncontrolled item update are blocked when active stock_moves exist', () async {
    final now = DateTime.now().toIso8601String();
    final ws = repo.requireWorkspaceId;
    await db.delete('warehouses');
    const whId = 8001;
    const itemId = 8002;

    await db.insert('warehouses', {
      'id': whId,
      'workspace_id': ws,
      'name': 'المخزن الرئيسي',
      'code': 'MAIN',
      'is_default': 1,
      'active': 1,
      'deleted_at': '',
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('items', {
      'id': itemId,
      'workspace_id': ws,
      'name': 'صنف محمي',
      'quantity': 23.0,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('stock_moves', {
      'id': 8100,
      'workspace_id': ws,
      'item_id': itemId,
      'warehouse_id': whId,
      'kind': 'purchase',
      'quantity': 23.0,
      'date': now,
      'created_at': now,
    });

    await db.transaction((txn) async {
      // __is_wh_seed as string '1' with no existing warehouse_stocks row must be skipped
      await repo.applyRemoteOperation(
        txn,
        SyncOperation(
          id: 'op-seed-skip',
          parentOpId: '',
          workspaceId: ws,
          deviceId: 'DEV-PEER',
          userId: 1,
          entityType: EntityKind.warehouseStock,
          entityId: '8200',
          opType: OpKind.create,
          version: 1,
          timestamp: now,
          deviceTime: now,
          payload: {
            'id': 8200,
            'workspace_id': ws,
            'warehouse_id': whId,
            'item_id': itemId,
            'quantity': 99.0,
            '__is_wh_seed': '1',
            'updated_at': now,
          },
        ),
        resolver,
      );

      // Uncontrolled item update without __qty_changed or __reconciled must not overwrite 23 -> 46
      await repo.applyRemoteOperation(
        txn,
        SyncOperation(
          id: 'op-item-uncontrolled',
          parentOpId: '',
          workspaceId: ws,
          deviceId: 'DEV-PEER',
          userId: 1,
          entityType: EntityKind.item,
          entityId: '$itemId',
          opType: OpKind.update,
          version: 5,
          timestamp: now,
          deviceTime: now,
          payload: {
            'id': itemId,
            'name': 'صنف محمي محدث',
            'quantity': 46.0,
            'updated_at': now,
          },
        ),
        resolver,
      );
    });

    final wsRows = await db.query(
      'warehouse_stocks',
      where: 'warehouse_id = ? AND item_id = ?',
      whereArgs: [whId, itemId],
    );
    expect(wsRows, isEmpty);

    final item = await db.query('items', where: 'id = ?', whereArgs: [itemId]);
    expect(item.first['name'], equals('صنف محمي محدث'));
    expect((item.first['quantity'] as num).toDouble(), closeTo(23.0, 0.001));
  });

  test('reconcileInventory fixes both items.quantity and single warehouse_stocks.quantity and emits warehouseStock op', () async {
    final now = DateTime.now().toIso8601String();
    final ws = repo.requireWorkspaceId;
    await db.delete('warehouses');
    const whId = 9001;
    const itemId = 9002;
    const wsRowId = 9003;

    await db.insert('warehouses', {
      'id': whId,
      'workspace_id': ws,
      'name': 'المخزن الرئيسي',
      'code': 'MAIN',
      'is_default': 1,
      'active': 1,
      'deleted_at': '',
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('items', {
      'id': itemId,
      'workspace_id': ws,
      'name': 'صنف متضاعف',
      'quantity': 46.0,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('warehouse_stocks', {
      'id': wsRowId,
      'workspace_id': ws,
      'warehouse_id': whId,
      'item_id': itemId,
      'quantity': 46.0,
      'updated_at': now,
    });
    await db.insert('operations', {
      'id': 'op-9002-create',
      'parent_op_id': '',
      'workspace_id': ws,
      'device_id': 'DEV-1',
      'user_id': 1,
      'entity_type': 'item',
      'entity_id': '$itemId',
      'op_type': 'create',
      'version': 1,
      'payload': jsonEncode({'id': itemId, 'name': 'صنف متضاعف', 'quantity': 0.0}),
      'device_time': now,
      'timestamp': now,
    });
    await db.insert('stock_moves', {
      'id': 9100,
      'workspace_id': ws,
      'item_id': itemId,
      'warehouse_id': whId,
      'kind': 'purchase',
      'quantity': 23.0,
      'date': now,
      'created_at': now,
    });

    final fixed = await repo.reconcileInventory(pushToCloud: true);
    expect(fixed, equals(1));

    final item = await db.query('items', where: 'id = ?', whereArgs: [itemId]);
    expect((item.first['quantity'] as num).toDouble(), closeTo(23.0, 0.001));

    final wsRow = await db.query('warehouse_stocks', where: 'id = ?', whereArgs: [wsRowId]);
    expect((wsRow.first['quantity'] as num).toDouble(), closeTo(23.0, 0.001));

    final wsOps = await db.query(
      'operations',
      where: 'entity_type = ? AND entity_id = ?',
      whereArgs: ['warehouseStock', '$wsRowId'],
    );
    expect(wsOps.length, equals(1));
  });

  test('saveWarehouse with isDefault=true emits sync op clearing previous default warehouse', () async {
    final now = DateTime.now();
    final wh1 = await repo.saveWarehouse(
      Warehouse(
        name: 'المخزن الأول',
        code: 'W1',
        isDefault: true,
        createdAt: now,
        updatedAt: now,
      ),
    );
    final wh2 = await repo.saveWarehouse(
      Warehouse(
        name: 'المخزن الثاني',
        code: 'W2',
        isDefault: true,
        createdAt: now,
        updatedAt: now,
      ),
    );

    final row1 = await db.query('warehouses', where: 'id = ?', whereArgs: [wh1]);
    final row2 = await db.query('warehouses', where: 'id = ?', whereArgs: [wh2]);
    expect(row1.first['is_default'], equals(0));
    expect(row2.first['is_default'], equals(1));

    final wh1Ops = await db.query(
      'operations',
      where: 'entity_type = ? AND entity_id = ? AND op_type = ?',
      whereArgs: ['warehouse', '$wh1', 'update'],
    );
    expect(wh1Ops.length, equals(1));
    final decoded = jsonDecode('${wh1Ops.first['payload']}') as Map<String, dynamic>;
    expect(decoded['is_default'], equals(0));
  });
}
