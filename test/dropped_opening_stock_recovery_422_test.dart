import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/format.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/sync/apply_remote.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory tmp;
  late Database db;
  late Repo repo;

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    tmp = await Directory.systemTemp.createTemp('almohaseb_opening_422_');
    db = await databaseFactory.openDatabase(
      '${tmp.path}/opening422.db',
      options: OpenDatabaseOptions(
        onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON'),
      ),
    );
    await AppDatabase.createSchema(db);
    repo = Repo(databaseProvider: () async => db);
    await repo.initSyncInfra();
    await repo.bindWorkspaceId('WS-OPEN-422');
  });

  tearDown(() async {
    await db.close();
    if (tmp.existsSync()) {
      await tmp.delete(recursive: true);
    }
  });

  test('healDuplicateMainWarehouses never drops opening stock when create op is pre-snapshot', () async {
    final now = DateTime.now().toIso8601String();
    final ws = repo.requireWorkspaceId;
    await db.delete('warehouses');

    const winnerId = 1001;
    const dupId = 1002;
    const itemId = 2001;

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

    await db.insert('items', {
      'id': itemId,
      'workspace_id': ws,
      'name': 'حامل شريحة LG-استايل5',
      'quantity': 4.0,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('operations', {
      'id': 'op-pre-create-2001',
      'parent_op_id': '',
      'workspace_id': ws,
      'device_id': 'DEV-1',
      'user_id': 1,
      'entity_type': 'item',
      'entity_id': '$itemId',
      'op_type': 'create',
      'version': 1,
      'is_pre_snapshot': 1,
      'payload': jsonEncode({
        'id': itemId,
        'name': 'حامل شريحة LG-استايل5',
        'quantity': 5.0,
      }),
      'device_time': now,
      'timestamp': now,
    });
    await db.insert('stock_moves', {
      'id': 3001,
      'workspace_id': ws,
      'item_id': itemId,
      'warehouse_id': winnerId,
      'kind': 'sale',
      'quantity': 1.0,
      'date': now,
      'created_at': now,
    });
    await db.insert('warehouse_stocks', {
      'id': 4001,
      'workspace_id': ws,
      'warehouse_id': winnerId,
      'item_id': itemId,
      'quantity': 4.0,
      'updated_at': now,
    });
    await db.insert('warehouse_stocks', {
      'id': 4002,
      'workspace_id': ws,
      'warehouse_id': dupId,
      'item_id': itemId,
      'quantity': 4.0,
      'updated_at': now,
    });

    final merged = await ApplyRemoteOp.healDuplicateMainWarehouses(db, workspaceId: ws);
    expect(merged, 1);

    final item = (await db.query('items', where: 'id = ?', whereArgs: [itemId])).single;
    final wsRow = (await db.query('warehouse_stocks', where: 'item_id = ?', whereArgs: [itemId])).single;
    expect((item['quantity'] as num).toDouble(), closeTo(4.0, 0.001));
    expect((wsRow['quantity'] as num).toDouble(), closeTo(4.0, 0.001));
  });

  test('healDroppedOpeningStock recovers -1 back to 4 (idempotently) and skips genuine negative items', () async {
    final now = DateTime.now().toIso8601String();
    final ws = repo.requireWorkspaceId;
    await db.delete('warehouses');

    const whId = 1001;
    const droppedItemId = 2001;
    const genuineNegId = 2002;
    const preSnapDiffNameId = 2003;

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

    // Case 1: opening 5 (is_pre_snapshot=1), sale 1, corrupted to -1 by previous v3.99.5 heal
    await db.insert('items', {
      'id': droppedItemId,
      'workspace_id': ws,
      'name': 'حامل شريحة LG-استايل5',
      'quantity': -1.0,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('warehouse_stocks', {
      'id': 4001,
      'workspace_id': ws,
      'warehouse_id': whId,
      'item_id': droppedItemId,
      'quantity': -1.0,
      'updated_at': now,
    });
    await db.insert('operations', {
      'id': 'op-create-2001',
      'parent_op_id': '',
      'workspace_id': ws,
      'device_id': 'DEV-1',
      'user_id': 1,
      'entity_type': 'item',
      'entity_id': '$droppedItemId',
      'op_type': 'create',
      'version': 1,
      'is_pre_snapshot': 1,
      'payload': jsonEncode({
        'id': droppedItemId,
        'name': 'حامل شريحة LG-استايل5',
        'quantity': 5.0,
      }),
      'device_time': now,
      'timestamp': now,
    });
    await db.insert('operations', {
      'id': 'op-rec-2001',
      'parent_op_id': '',
      'workspace_id': ws,
      'device_id': 'DEV-1',
      'user_id': 1,
      'entity_type': 'item',
      'entity_id': '$droppedItemId',
      'op_type': 'update',
      'version': 2,
      'payload': jsonEncode({
        'id': droppedItemId,
        'name': 'حامل شريحة LG-استايل5',
        'quantity': -1.0,
        '__qty_changed': 1,
        '__reconciled': true,
      }),
      'device_time': now,
      'timestamp': now,
    });
    await db.insert('stock_moves', {
      'id': 3001,
      'workspace_id': ws,
      'item_id': droppedItemId,
      'warehouse_id': whId,
      'kind': 'sale',
      'quantity': 1.0,
      'date': now,
      'created_at': now,
    });

    // Case 2: genuinely oversold (opening 5, sale 6, qty -1 -> -1 != -6)
    await db.insert('items', {
      'id': genuineNegId,
      'workspace_id': ws,
      'name': 'صنف مباع بالسالب فعلاً',
      'quantity': -1.0,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('warehouse_stocks', {
      'id': 4002,
      'workspace_id': ws,
      'warehouse_id': whId,
      'item_id': genuineNegId,
      'quantity': -1.0,
      'updated_at': now,
    });
    await db.insert('operations', {
      'id': 'op-create-2002',
      'parent_op_id': '',
      'workspace_id': ws,
      'device_id': 'DEV-1',
      'user_id': 1,
      'entity_type': 'item',
      'entity_id': '$genuineNegId',
      'op_type': 'create',
      'version': 1,
      'is_pre_snapshot': 1,
      'payload': jsonEncode({
        'id': genuineNegId,
        'name': 'صنف مباع بالسالب فعلاً',
        'quantity': 5.0,
      }),
      'device_time': now,
      'timestamp': now,
    });
    await db.insert('stock_moves', {
      'id': 3002,
      'workspace_id': ws,
      'item_id': genuineNegId,
      'warehouse_id': whId,
      'kind': 'sale',
      'quantity': 6.0,
      'date': now,
      'created_at': now,
    });

    // Case 3: BARRIER-02 style pre-snapshot create op with DIFFERENT item name -> must never touch
    await db.insert('items', {
      'id': preSnapDiffNameId,
      'workspace_id': ws,
      'name': 'سماعة الملك',
      'quantity': -2.0,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('operations', {
      'id': 'op-create-2003',
      'parent_op_id': '',
      'workspace_id': ws,
      'device_id': 'DEV-1',
      'user_id': 1,
      'entity_type': 'item',
      'entity_id': '$preSnapDiffNameId',
      'op_type': 'create',
      'version': 1,
      'is_pre_snapshot': 1,
      'payload': jsonEncode({
        'id': preSnapDiffNameId,
        'name': 'صنف قديم مختلف',
        'quantity': 99.0,
      }),
      'device_time': now,
      'timestamp': now,
    });
    await db.insert('stock_moves', {
      'id': 3003,
      'workspace_id': ws,
      'item_id': preSnapDiffNameId,
      'warehouse_id': whId,
      'kind': 'sale',
      'quantity': 2.0,
      'date': now,
      'created_at': now,
    });

    final fixed = await ApplyRemoteOp.healDroppedOpeningStock(db, workspaceId: ws);
    expect(fixed, 1);

    final healedItem = (await db.query('items', where: 'id = ?', whereArgs: [droppedItemId])).single;
    final healedWs = (await db.query('warehouse_stocks', where: 'item_id = ?', whereArgs: [droppedItemId])).single;
    expect((healedItem['quantity'] as num).toDouble(), closeTo(4.0, 0.001));
    expect((healedWs['quantity'] as num).toDouble(), closeTo(4.0, 0.001));

    final genItem = (await db.query('items', where: 'id = ?', whereArgs: [genuineNegId])).single;
    expect((genItem['quantity'] as num).toDouble(), closeTo(-1.0, 0.001));

    final diffNameItem = (await db.query('items', where: 'id = ?', whereArgs: [preSnapDiffNameId])).single;
    expect((diffNameItem['quantity'] as num).toDouble(), closeTo(-2.0, 0.001));

    // Idempotent second run
    final second = await ApplyRemoteOp.healDroppedOpeningStock(db, workspaceId: ws);
    expect(second, 0);
  });

  test('reconcileInventoryQuantities also recovers verified dropped opening stock', () async {
    final now = DateTime.now().toIso8601String();
    final ws = repo.requireWorkspaceId;
    await db.delete('warehouses');

    const whId = 1001;
    const itemId = 2010;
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
      'name': 'سماعة رقبة kim - kL118',
      'quantity': -6.0,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('warehouse_stocks', {
      'id': 4010,
      'workspace_id': ws,
      'warehouse_id': whId,
      'item_id': itemId,
      'quantity': -6.0,
      'updated_at': now,
    });
    await db.insert('operations', {
      'id': 'op-create-2010',
      'parent_op_id': '',
      'workspace_id': ws,
      'device_id': 'DEV-1',
      'user_id': 1,
      'entity_type': 'item',
      'entity_id': '$itemId',
      'op_type': 'create',
      'version': 1,
      'is_pre_snapshot': 1,
      'payload': jsonEncode({
        'id': itemId,
        'name': 'سماعة رقبة kim - kL118',
        'quantity': 10.0,
      }),
      'device_time': now,
      'timestamp': now,
    });
    await db.insert('stock_moves', {
      'id': 3010,
      'workspace_id': ws,
      'item_id': itemId,
      'warehouse_id': whId,
      'kind': 'sale',
      'quantity': 6.0,
      'date': now,
      'created_at': now,
    });

    final fixed = await ApplyRemoteOp.reconcileInventoryQuantities(db);
    expect(fixed, 1);

    final item = (await db.query('items', where: 'id = ?', whereArgs: [itemId])).single;
    final wsRow = (await db.query('warehouse_stocks', where: 'item_id = ?', whereArgs: [itemId])).single;
    expect((item['quantity'] as num).toDouble(), closeTo(4.0, 0.001));
    expect((wsRow['quantity'] as num).toDouble(), closeTo(4.0, 0.001));
  });

  test('healDuplicateMainWarehouses uses last adjust move when no create op exists', () async {
    final now = DateTime.now().toIso8601String();
    final ws = repo.requireWorkspaceId;
    await db.delete('warehouses');

    const winnerId = 1001;
    const dupId = 1002;
    const itemId = 2020;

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
    await db.insert('items', {
      'id': itemId,
      'workspace_id': ws,
      'name': 'ذاكرة 32جيجا',
      'quantity': 14.0,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('warehouse_stocks', {
      'id': 4020,
      'workspace_id': ws,
      'warehouse_id': winnerId,
      'item_id': itemId,
      'quantity': 7.0,
      'updated_at': now,
    });
    await db.insert('warehouse_stocks', {
      'id': 4021,
      'workspace_id': ws,
      'warehouse_id': dupId,
      'item_id': itemId,
      'quantity': 7.0,
      'updated_at': now,
    });
    await db.insert('stock_moves', {
      'id': 3020,
      'workspace_id': ws,
      'item_id': itemId,
      'warehouse_id': winnerId,
      'kind': 'sale',
      'quantity': 3.0,
      'date': '2026-12-01T10:00:00.000',
      'created_at': '2026-12-01T10:00:00.000',
    });
    await db.insert('stock_moves', {
      'id': 3021,
      'workspace_id': ws,
      'item_id': itemId,
      'warehouse_id': winnerId,
      'kind': 'adjust',
      'quantity': 10.0,
      'date': '2026-12-02T10:00:00.000',
      'created_at': '2026-12-02T10:00:00.000',
    });
    await db.insert('stock_moves', {
      'id': 3022,
      'workspace_id': ws,
      'item_id': itemId,
      'warehouse_id': winnerId,
      'kind': 'sale',
      'quantity': 3.0,
      'date': '2026-12-03T10:00:00.000',
      'created_at': '2026-12-03T10:00:00.000',
    });

    final merged = await ApplyRemoteOp.healDuplicateMainWarehouses(db, workspaceId: ws);
    expect(merged, 1);

    final item = (await db.query('items', where: 'id = ?', whereArgs: [itemId])).single;
    expect((item['quantity'] as num).toDouble(), closeTo(7.0, 0.001));
  });

  test('Fmt.stripInternalTags hides [#sale:...] while preserving visible invoice text', () {
    const raw = 'مبيع فاتورة #L.07069 [#sale:1885131722608138752]';
    expect(Fmt.stripInternalTags(raw), 'مبيع فاتورة #L.07069');
  });
}
