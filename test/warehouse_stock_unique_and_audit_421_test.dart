import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexora_app/core/accounting.dart';
import 'package:nexora_app/core/app_error_mapper.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/models.dart';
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
    tmp = await Directory.systemTemp.createTemp('almohaseb_audit_421_');
    db = await databaseFactory.openDatabase(
      '${tmp.path}/audit421.db',
      options: OpenDatabaseOptions(
        onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON'),
      ),
    );
    await AppDatabase.createSchema(db);
    repo = Repo(databaseProvider: () async => db);
    await repo.initSyncInfra();
    await repo.bindWorkspaceId('WS-TENANT-A');
  });

  tearDown(() async {
    await db.close();
    if (tmp.existsSync()) {
      await tmp.delete(recursive: true);
    }
  });

  test('savePurchaseInvoice heals stale workspace_id in warehouse_stocks instead of hitting UNIQUE(warehouse_id, item_id)', () async {
    final now = DateTime.now();
    final ws = repo.requireWorkspaceId;

    final whId = await repo.saveWarehouse(
      Warehouse(
        name: 'المخزن الرئيسي',
        code: 'MAIN',
        isDefault: true,
        createdAt: now,
        updatedAt: now,
      ),
    );
    final supplierId = await repo.saveAccount(
      Account(
        name: 'عبدالرحمن الازرق - مورد',
        kind: AccountKind.supplier,
        currency: 'YER',
        createdAt: now,
        updatedAt: now,
      ),
    );
    final existingItemId = await repo.saveItem(
      Item(
        name: 'شاشة j327',
        buyPrice: 3700,
        sellPrice: 4500,
        quantity: 2,
        currency: 'YER',
        createdAt: now,
        updatedAt: now,
      ),
    );

    // Simulate stale legacy workspace_id on the existing warehouse_stocks row
    await db.update(
      'warehouse_stocks',
      {'workspace_id': 'default'},
      where: 'warehouse_id = ? AND item_id = ?',
      whereArgs: [whId, existingItemId],
    );

    // Include one existing item (with stale workspace_id) + one new pending item
    final pendingNew = Item(
      id: -1,
      name: 'شاشة نوت 20 الترا',
      buyPrice: 31300,
      sellPrice: 35000,
      quantity: 0,
      currency: 'YER',
      createdAt: now,
      updatedAt: now,
    );

    final txId = await repo.savePurchaseInvoice(
      supplierId: supplierId,
      paymentMode: 'credit',
      currency: 'YER',
      date: now,
      warehouseId: whId,
      pendingNewItems: [pendingNew],
      lines: [
        const PurchaseLineInput(
          itemId: -1,
          name: 'شاشة نوت 20 الترا',
          unit: 'حبة',
          quantity: 1,
          buyPrice: 31300,
          sellPrice: 35000,
        ),
        PurchaseLineInput(
          itemId: existingItemId,
          name: 'شاشة j327',
          unit: 'حبة',
          quantity: 1,
          buyPrice: 3700,
          sellPrice: 4500,
        ),
      ],
    );

    expect(txId, greaterThan(0));

    final wsRow = await db.query(
      'warehouse_stocks',
      where: 'warehouse_id = ? AND item_id = ?',
      whereArgs: [whId, existingItemId],
    );
    expect(wsRow.length, equals(1));
    expect(wsRow.first['workspace_id'], equals(ws));
    expect((wsRow.first['quantity'] as num).toDouble(), closeTo(3.0, 0.001));

    final itemRow = await db.query('items', where: 'id = ?', whereArgs: [existingItemId]);
    expect((itemRow.first['quantity'] as num).toDouble(), closeTo(3.0, 0.001));
  });

  test('healWarehouseStockWorkspaces aligns stale rows without crossing tenant boundaries', () async {
    final nowIso = DateTime.now().toIso8601String();
    const whA = 50001;
    const whB = 50002;
    const itemA = 60001;
    const itemB = 60002;

    await db.insert('warehouses', {
      'id': whA,
      'workspace_id': 'WS-A',
      'name': 'المخزن الرئيسي',
      'code': 'MAIN',
      'is_default': 1,
      'active': 1,
      'deleted_at': '',
      'created_at': nowIso,
      'updated_at': nowIso,
    });
    await db.insert('warehouses', {
      'id': whB,
      'workspace_id': 'WS-B',
      'name': 'المخزن الرئيسي',
      'code': 'MAIN',
      'is_default': 1,
      'active': 1,
      'deleted_at': '',
      'created_at': nowIso,
      'updated_at': nowIso,
    });
    await db.insert('items', {
      'id': itemA,
      'workspace_id': 'WS-A',
      'name': 'صنف أ',
      'quantity': 5,
      'created_at': nowIso,
      'updated_at': nowIso,
    });
    await db.insert('items', {
      'id': itemB,
      'workspace_id': 'WS-B',
      'name': 'صنف ب',
      'quantity': 8,
      'created_at': nowIso,
      'updated_at': nowIso,
    });
    await db.insert('warehouse_stocks', {
      'id': 70001,
      'workspace_id': 'default',
      'warehouse_id': whA,
      'item_id': itemA,
      'quantity': 5,
      'updated_at': nowIso,
    });
    await db.insert('warehouse_stocks', {
      'id': 70002,
      'workspace_id': 'WS-B',
      'warehouse_id': whB,
      'item_id': itemB,
      'quantity': 8,
      'updated_at': nowIso,
    });

    final healed = await ApplyRemoteOp.healWarehouseStockWorkspaces(db);
    expect(healed, equals(1));

    final a = await db.query('warehouse_stocks', where: 'id = 70001');
    final b = await db.query('warehouse_stocks', where: 'id = 70002');
    expect(a.first['workspace_id'], equals('WS-A'));
    expect(b.first['workspace_id'], equals('WS-B'));
  });

  test('credit purchase clears cashbox_id in synced tx payload and does not touch cashbox balance', () async {
    final now = DateTime.now();
    final whId = await repo.saveWarehouse(
      Warehouse(
        name: 'المخزن الرئيسي',
        code: 'MAIN',
        isDefault: true,
        createdAt: now,
        updatedAt: now,
      ),
    );
    final cbId = await repo.saveCashbox(
      Cashbox(
        name: 'الصندوق الرئيسي',
        currency: 'YER',
        openingBalance: 10000,
        isMain: true,
        createdAt: now,
        updatedAt: now,
      ),
    );
    final supplierId = await repo.saveAccount(
      Account(
        name: 'مورد اختبار',
        kind: AccountKind.supplier,
        currency: 'YER',
        createdAt: now,
        updatedAt: now,
      ),
    );
    final itemId = await repo.saveItem(
      Item(
        name: 'صنف شراء آجل',
        buyPrice: 1000,
        sellPrice: 1500,
        quantity: 0,
        currency: 'YER',
        createdAt: now,
        updatedAt: now,
      ),
    );

    final txId = await repo.savePurchaseInvoice(
      supplierId: supplierId,
      paymentMode: 'credit',
      currency: 'YER',
      date: now,
      warehouseId: whId,
      cashboxId: cbId,
      lines: [
        PurchaseLineInput(
          itemId: itemId,
          name: 'صنف شراء آجل',
          unit: 'حبة',
          quantity: 2,
          buyPrice: 1000,
        ),
      ],
    );

    final txRow = (await db.query('transactions', where: 'id = ?', whereArgs: [txId])).single;
    expect(txRow['cashbox_id'], isNull);

    final opRow = (await db.query(
      'operations',
      where: 'entity_type = ? AND entity_id = ?',
      whereArgs: ['tx', '$txId'],
    )).single;
    final payload = jsonDecode('${opRow['payload']}') as Map<String, dynamic>;
    expect(payload['cashbox_id'], isNull);

    final moves = await repo.cashboxMoves(cbId);
    expect(moves, isEmpty);
  });

  test('partial purchase creates cashbox outflow and deleteTx rolls back both stock and cashbox payment', () async {
    final now = DateTime.now();
    final whId = await repo.saveWarehouse(
      Warehouse(
        name: 'المخزن الرئيسي',
        code: 'MAIN',
        isDefault: true,
        createdAt: now,
        updatedAt: now,
      ),
    );
    final cbId = await repo.saveCashbox(
      Cashbox(
        name: 'الصندوق الرئيسي',
        currency: 'YER',
        openingBalance: 10000,
        isMain: true,
        createdAt: now,
        updatedAt: now,
      ),
    );
    final supplierId = await repo.saveAccount(
      Account(
        name: 'مورد جزئي',
        kind: AccountKind.supplier,
        currency: 'YER',
        createdAt: now,
        updatedAt: now,
      ),
    );
    final itemId = await repo.saveItem(
      Item(
        name: 'صنف جزئي',
        buyPrice: 2000,
        sellPrice: 3000,
        quantity: 0,
        currency: 'YER',
        createdAt: now,
        updatedAt: now,
      ),
    );

    final txId = await repo.savePurchaseInvoice(
      supplierId: supplierId,
      paymentMode: 'partial',
      paidAmount: 1500,
      currency: 'YER',
      date: now,
      warehouseId: whId,
      cashboxId: cbId,
      lines: [
        PurchaseLineInput(
          itemId: itemId,
          name: 'صنف جزئي',
          unit: 'حبة',
          quantity: 2,
          buyPrice: 2000,
        ),
      ],
    );

    final cbMovesBefore = await repo.cashboxMoves(cbId);
    expect(cbMovesBefore.length, equals(1));
    expect(cbMovesBefore.first.direction, equals('out'));
    expect(cbMovesBefore.first.amount, closeTo(1500.0, 0.001));

    await repo.deleteTx(txId);

    final cbMovesAfter = await repo.cashboxMoves(cbId);
    expect(cbMovesAfter, isEmpty);

    final itemAfter = (await db.query('items', where: 'id = ?', whereArgs: [itemId])).single;
    expect((itemAfter['quantity'] as num).toDouble(), closeTo(0.0, 0.001));
  });

  test('AppErrorMapper reports specific Arabic message for warehouse_stocks UNIQUE constraint', () {
    final msg = AppErrorMapper.toUserFriendlyMessage(
      'DatabaseException(SqliteException(2067): UNIQUE constraint failed: warehouse_stocks.warehouse_id, warehouse_stocks.item_id)',
    );
    expect(msg, contains('رصيد المخزن'));
    expect(msg, isNot(contains('عدّل القيمة')));

    final syncMsg = AppErrorMapper.toUserFriendlyMessage(
      'DatabaseException(SqliteException(2067): UNIQUE constraint failed: sync_queue.operation_id, sync_queue.target)',
    );
    expect(syncMsg, contains('طابور المزامنة'));
  });
}
