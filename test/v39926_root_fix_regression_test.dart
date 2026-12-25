// اختبارات الانحدار الشاملة — v3.99.26+441:
// (أ) توحيد المخزن والصندوق الرئيسي التراثيين ودمج warehouse_stocks دون فقدان أو تكرار.
// (ب) فك حجر tx / stock_move / cashbox_move بمعرفات تراثية (<= 1000) حتى مع تعدد المخازن/الصناديق النشطة،
//     مع رفض إعادة توجيه معرفات Snowflake المجهولة (> 1000).
// (ج) عدم إحياء الأصناف المحذوفة أو الكتابة فوق التعديلات الأحدث في healCorruptedItemCatalog
//     و CatalogSyncGuard.applyDeletedItemTombstones.
// (د) الحظر السيادي المركزي وتطهير طابور العضو لعمليات user / userPermission
//     ومنع تسرب workspace_id = 'default'.
// (هـ) منع تكرار المستخدمين النشطين لنفس device_id وتعليق الورديات المفتوحة للأجهزة المطرودة/المستبدلة/المكررة.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/sync/apply_remote.dart';
import 'package:nexora_app/data/sync/catalog_sync_guard.dart';
import 'package:nexora_app/data/sync/cloud_join.dart';
import 'package:nexora_app/data/sync/conflict_resolver.dart';
import 'package:nexora_app/data/sync/operation.dart';
import 'package:nexora_app/data/sync/recorder.dart';
import 'package:nexora_app/data/sync/sync_quarantine.dart';
import 'package:nexora_app/data/sync/sync_queue.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Future<({Directory tmp, Database db, Repo repo})> _openEnv(String prefix) async {
  final tmp = await Directory.systemTemp.createTemp(prefix);
  final db = await databaseFactory.openDatabase(
    '${tmp.path}/test.db',
    options: OpenDatabaseOptions(
      onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON'),
    ),
  );
  await AppDatabase.createSchema(db);
  final repo = Repo(databaseProvider: () async => db);
  await repo.initSyncInfra();
  await repo.setSetting('defaultCurrency', 'YER');
  return (tmp: tmp, db: db, repo: repo);
}

Future<void> _closeEnv(({Directory tmp, Database db, Repo repo}) env) async {
  await env.db.close();
  try {
    await env.tmp.delete(recursive: true);
  } catch (e) {
    // Best-effort temp directory cleanup.
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('v3.99.26+441 Root-Fix Regression Suite', () {
    test('(أ) توحيد المخزن/الصندوق الرئيسي ودمج warehouse_stocks دون فقدان أو تكرار', () async {
      final env = await _openEnv('v39926_consolidate_');
      try {
        final ws = env.repo.requireWorkspaceId;
        final canonWh = AppDatabase.canonicalMainWarehouseIdForWorkspace(ws);
        final canonCb = AppDatabase.canonicalMainCashboxIdForWorkspace(ws);
        expect(canonWh, isNot(equals(canonCb)));
        expect(canonWh, greaterThan(1000));
        expect(canonCb, greaterThan(1000));

        final now = DateTime.now();
        final oldIso = now.subtract(const Duration(hours: 2)).toIso8601String();
        final newIso = now.toIso8601String();

        // إنشاء مخزن تراثي id=2 وصناديق تراثية id IN (1, 2, 3)
        await env.db.insert('warehouses', {
          'id': 2,
          'workspace_id': ws,
          'name': 'المخزن الرئيسي القديم',
          'code': 'MAIN',
          'is_default': 1,
          'active': 1,
          'deleted_at': '',
          'created_at': oldIso,
          'updated_at': oldIso,
        });
        for (final cbId in [1, 2, 3]) {
          await env.db.insert('cashboxes', {
            'id': cbId,
            'workspace_id': ws,
            'name': 'الصندوق الرئيسي $cbId',
            'kind': 'main',
            'currency': 'YER',
            'is_main': cbId == 1 ? 1 : 0,
            'active': 1,
            'deleted_at': '',
            'created_at': oldIso,
            'updated_at': oldIso,
          });
        }

        final itemId = await env.repo.saveItem(
          Item(
            name: 'أرز بسمتي',
            sku: 'RICE-1',
            unit: 'كيس',
            buyPrice: 1000,
            sellPrice: 1200,
            quantity: 15,
            currency: 'YER',
            createdAt: now,
            updatedAt: now,
          ),
        );
        // صف رصيد أقدم على المخزن الرئيسي القانوني وصف أحدث على المخزن التراثي 2
        await env.db.insert(
          'warehouse_stocks',
          {
            'workspace_id': ws,
            'warehouse_id': canonWh,
            'item_id': itemId,
            'quantity': 5.0,
            'min_quantity': 1.0,
            'updated_at': oldIso,
          },
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
        await env.db.insert(
          'warehouse_stocks',
          {
            'workspace_id': ws,
            'warehouse_id': 2,
            'item_id': itemId,
            'quantity': 15.0,
            'min_quantity': 2.0,
            'updated_at': newIso,
          },
          conflictAlgorithm: ConflictAlgorithm.replace,
        );

        await AppDatabase.consolidateLegacyMainWarehouse(
          env.db,
          workspaceId: ws,
          allowCreateCanonical: true,
        );
        await AppDatabase.consolidateLegacyMainCashbox(
          env.db,
          workspaceId: ws,
          allowCreateCanonical: true,
        );

        final mergedStocks = await env.db.query(
          'warehouse_stocks',
          where: 'workspace_id = ? AND item_id = ?',
          whereArgs: [ws, itemId],
        );
        expect(mergedStocks.length, equals(1));
        expect(mergedStocks.first['warehouse_id'], equals(canonWh));
        expect((mergedStocks.first['quantity'] as num).toDouble(), equals(15.0));

        final activeLegacyWh = await env.db.query(
          'warehouses',
          where: "id = 2 AND COALESCE(deleted_at, '') = ''",
        );
        expect(activeLegacyWh, isEmpty);

        final legWhIds = await AppDatabase.legacyMainWarehouseIds(env.db, ws);
        expect(legWhIds, contains(2));

        final activeCanonCb = await env.db.query(
          'cashboxes',
          where: "id = ? AND COALESCE(deleted_at, '') = ''",
          whereArgs: [canonCb],
        );
        expect(activeCanonCb.length, equals(1));

        final activeLegacyCb = await env.db.query(
          'cashboxes',
          where: "id IN (1, 2, 3) AND COALESCE(deleted_at, '') = ''",
        );
        expect(activeLegacyCb, isEmpty);

        final legCbIds = await AppDatabase.legacyMainCashboxIds(env.db, ws);
        expect(legCbIds, containsAll([1, 2, 3]));
      } finally {
        await _closeEnv(env);
      }
    });

    test('(ب) فك حجر tx/stockMove/cashboxMove للمعرفات التراثية <=1000 مع تعدد الفروع النشطة ورفض Snowflake مجهول', () async {
      final env = await _openEnv('v39926_quarantine_');
      final resolver = ConflictResolver();
      try {
        final ws = env.repo.requireWorkspaceId;
        final canonWh = await env.repo.ensureCanonicalMainWarehouseSynced();
        final canonCb = await env.repo.ensureCanonicalMainCashboxSynced();
        expect(canonWh, isNotNull);
        expect(canonCb, isNotNull);

        final now = DateTime.now();
        final nowIso = now.toIso8601String();
        // إضافة مخزن فرعي وصندوق فرعي ثانٍ نشطين لاختبار الحارس المزدوج
        await env.repo.saveWarehouse(
          Warehouse(
            name: 'فرع عدن',
            code: 'BR-ADEN',
            isDefault: false,
            active: true,
            createdAt: now,
            updatedAt: now,
          ),
        );
        await env.db.insert('cashboxes', {
          'id': 1899999999998001,
          'workspace_id': ws,
          'name': 'درج الفرع',
          'kind': 'drawer',
          'currency': 'YER',
          'is_main': 0,
          'active': 1,
          'deleted_at': '',
          'created_at': nowIso,
          'updated_at': nowIso,
        });
        final itemId = await env.repo.saveItem(
          Item(
            name: 'دقيق',
            sku: 'FLOUR-1',
            unit: 'كيس',
            buyPrice: 200,
            sellPrice: 250,
            quantity: 20,
            currency: 'YER',
            createdAt: now,
            updatedAt: now,
          ),
        );

        final legacyMoveOp = SyncOperation(
          id: 'op-legacy-wh-2-move',
          deviceId: 'member-x',
          workspaceId: ws,
          userId: null,
          entityType: EntityKind.stockMove,
          entityId: '777001',
          opType: OpKind.create,
          version: 1,
          parentOpId: '',
          payload: {
            'id': 777001,
            'workspace_id': ws,
            'item_id': itemId,
            'warehouse_id': 2,
            'kind': 'sale',
            'quantity': 1.0,
            'unit_price': 250.0,
            'date': nowIso,
            'created_at': nowIso,
          },
          deviceTime: nowIso,
          timestamp: nowIso,
        );
        await SyncQuarantineStore.quarantineOp(
          env.db,
          op: legacyMoveOp,
          reason: SyncQuarantineStore.kReasonMissingParentFk,
          missingParentTable: 'warehouses',
          missingParentId: '2',
          details: 'legacy main warehouse id=2',
        );

        final legacyCbOp = SyncOperation(
          id: 'op-legacy-cb-2-move',
          deviceId: 'member-x',
          workspaceId: ws,
          userId: null,
          entityType: EntityKind.cashboxMove,
          entityId: '777002',
          opType: OpKind.create,
          version: 1,
          parentOpId: '',
          payload: {
            'id': 777002,
            'workspace_id': ws,
            'cashbox_id': 2,
            'direction': 'in',
            'amount': 250.0,
            'currency': 'YER',
            'kind': 'sale',
            'date': nowIso,
            'created_at': nowIso,
          },
          deviceTime: nowIso,
          timestamp: nowIso,
        );
        await SyncQuarantineStore.quarantineOp(
          env.db,
          op: legacyCbOp,
          reason: SyncQuarantineStore.kReasonMissingParentFk,
          missingParentTable: 'cashboxes',
          missingParentId: '2',
          details: 'legacy main cashbox id=2',
        );

        final unknownCbOp = SyncOperation(
          id: 'op-unknown-cb-sf',
          deviceId: 'member-x',
          workspaceId: ws,
          userId: null,
          entityType: EntityKind.cashboxMove,
          entityId: '777003',
          opType: OpKind.create,
          version: 1,
          parentOpId: '',
          payload: {
            'id': 777003,
            'workspace_id': ws,
            'cashbox_id': 1899999999999999,
            'direction': 'in',
            'amount': 100.0,
            'currency': 'YER',
            'kind': 'sale',
            'date': nowIso,
            'created_at': nowIso,
          },
          deviceTime: nowIso,
          timestamp: nowIso,
        );
        await SyncQuarantineStore.quarantineOp(
          env.db,
          op: unknownCbOp,
          reason: SyncQuarantineStore.kReasonMissingParentFk,
          missingParentTable: 'cashboxes',
          missingParentId: '1899999999999999',
          details: 'unknown snowflake cashbox',
        );

        final healedWh = await env.db.transaction((txn) {
          return SyncQuarantineStore.healDuplicateMainWarehouseQuarantine(
            txn,
            workspaceId: ws,
            applyOp: (op) => env.repo.applyRemoteOperation(txn, op, resolver),
          );
        });
        expect(healedWh, equals(1));

        final healedCb = await env.db.transaction((txn) {
          return SyncQuarantineStore.healDuplicateMainCashboxQuarantine(
            txn,
            workspaceId: ws,
            applyOp: (op) => env.repo.applyRemoteOperation(txn, op, resolver),
          );
        });
        expect(healedCb, equals(1));

        final cbMoveRow = await env.db.query(
          'cashbox_moves',
          where: 'id = ?',
          whereArgs: [777002],
          limit: 1,
        );
        expect(cbMoveRow.length, equals(1));
        expect(cbMoveRow.first['cashbox_id'], equals(canonCb));

        final stillQuarantined = await env.db.query(
          'sync_quarantine',
          where: "operation_id = ? AND status = 'pending'",
          whereArgs: ['op-unknown-cb-sf'],
        );
        expect(stillQuarantined.length, equals(1));
      } finally {
        await _closeEnv(env);
      }
    });

    test('(ج) عدم إحياء الأصناف المحذوفة وتطبيق شواهد deleted_items مع احترام التعديل الأحدث', () async {
      final env = await _openEnv('v39926_catalog_');
      try {
        final ws = env.repo.requireWorkspaceId;
        final oldDelIso = '2026-10-01T10:00:00.000Z';
        final newerEditIso = '2026-12-01T10:00:00.000Z';
        final tombIso = '2026-11-01T10:00:00.000Z';

        // صنف محذوف محلياً يجب أن يبقى محذوفاً بعد healCorruptedItemCatalog
        await env.db.insert('items', {
          'id': 5001,
          'workspace_id': ws,
          'name': 'صنف محذوف',
          'sku': 'DEL-5001',
          'unit': 'حبة',
          'buy_price': 10,
          'sell_price': 15,
          'quantity': 0,
          'currency': 'YER',
          'is_active': 0,
          'is_deleted': 1,
          'deleted_at': oldDelIso,
          'created_at': oldDelIso,
          'updated_at': oldDelIso,
        });
        // صنف نشط بشاهد حذف أحدث -> يُغلق
        await env.db.insert('items', {
          'id': 5002,
          'workspace_id': ws,
          'name': 'صنف سيُحذف بشاهد',
          'sku': 'TOMB-5002',
          'unit': 'حبة',
          'buy_price': 10,
          'sell_price': 15,
          'quantity': 0,
          'currency': 'YER',
          'is_active': 1,
          'is_deleted': 0,
          'deleted_at': '',
          'created_at': oldDelIso,
          'updated_at': oldDelIso,
        });
        // صنف نشط بتعديل محلي أحدث من شاهد الحذف -> لا يُحذف
        await env.db.insert('items', {
          'id': 5003,
          'workspace_id': ws,
          'name': 'صنف معدّل حديثاً',
          'sku': 'NEW-5003',
          'unit': 'حبة',
          'buy_price': 10,
          'sell_price': 15,
          'quantity': 3,
          'currency': 'YER',
          'is_active': 1,
          'is_deleted': 0,
          'deleted_at': '',
          'created_at': oldDelIso,
          'updated_at': newerEditIso,
        });

        await ApplyRemoteOp.healCorruptedItemCatalog(env.db);
        final delRow = (await env.db.query('items', where: 'id = 5001')).first;
        expect(delRow['is_deleted'], equals(1));
        expect('${delRow['deleted_at'] ?? ''}'.isNotEmpty, isTrue);

        final tombApplied = await env.db.transaction((txn) {
          return CatalogSyncGuard.applyDeletedItemTombstones(
            txn,
            {
              '5002': {'id': 5002, 'deleted_at': tombIso},
              '5003': {'id': 5003, 'deleted_at': tombIso},
            },
          );
        });
        expect(tombApplied, equals(1));

        final r5002 = (await env.db.query('items', where: 'id = 5002')).first;
        final r5003 = (await env.db.query('items', where: 'id = 5003')).first;
        expect(r5002['is_deleted'], equals(1));
        expect(r5003['is_deleted'], equals(0));
      } finally {
        await _closeEnv(env);
      }
    });

    test('(د) الحظر السيادي وتطهير طابور العضو ومنع تسرب workspace_id=default', () async {
      final env = await _openEnv('v39926_sovereign_');
      try {
        const realWs = 'WS-REAL-TEST-01';
        await env.db.insert(
          'sync_meta',
          {'key': 'workspaceMode', 'value': 'member'},
          conflictAlgorithm: ConflictAlgorithm.replace,
        );

        // 1) SyncRecorder يمنع العضو من إدراج user / userPermission
        await env.db.transaction((txn) async {
          final rec = await SyncRecorder.forTransaction(
            txn,
            deviceId: 'member-dev-1',
            workspaceId: realWs,
          );
          await rec.record(
            entityType: EntityKind.user,
            entityId: '9991',
            opType: OpKind.update,
            payload: {'id': 9991, 'name': 'محاولة عضو', 'workspace_id': 'default'},
          );
          await rec.record(
            entityType: EntityKind.userPermission,
            entityId: 'perm-9991',
            opType: OpKind.update,
            payload: {'user_id': 9991, 'workspace_id': 'default', 'store_id': 'default'},
          );
          // عملية عادية (account) تُحقن بـ workspace_id الفعلي بدل 'default'
          await rec.record(
            entityType: EntityKind.account,
            entityId: '8881',
            opType: OpKind.create,
            payload: {'id': 8881, 'name': 'عميل اختبار', 'workspace_id': 'default'},
          );
        });

        final queuedSovereign = await env.db.rawQuery('''
          SELECT o.id FROM sync_queue q
          INNER JOIN operations o ON o.id = q.operation_id
          WHERE o.entity_type IN ('user', 'userPermission', 'user_permission')
        ''');
        expect(queuedSovereign, isEmpty);

        final accOps = await env.db.query(
          'operations',
          where: "entity_type = 'account' AND entity_id = '8881'",
        );
        expect(accOps.length, equals(1));
        expect(accOps.first['payload'], contains(realWs));
        expect(accOps.first['payload'], isNot(contains('"workspace_id":"default"')));

        // 2) purgeMemberSovereignQueueOps يطهّر أي عمليات قديمة عالقة من إصدارات سابقة
        final nowIso = DateTime.now().toIso8601String();
        await env.db.insert('operations', {
          'id': 'stale-member-user-op',
          'device_id': 'member-dev-1',
          'workspace_id': realWs,
          'entity_type': 'user',
          'entity_id': '9992',
          'op_type': 'update',
          'version': 1,
          'parent_op_id': '',
          'payload': '{}',
          'device_time': nowIso,
          'timestamp': nowIso,
        });
        await env.db.insert('sync_queue', {
          'operation_id': 'stale-member-user-op',
          'target': 'cloud',
          'status': 'pending',
          'attempts': 0,
          'next_try_at': nowIso,
          'created_at': nowIso,
          'updated_at': nowIso,
        });

        final purged = await SyncQueueOps(env.db)
            .purgeMemberSovereignQueueOps(workspaceId: realWs);
        expect(purged, equals(1));
      } finally {
        await _closeEnv(env);
      }
    });

    test('(هـ) تعليق الورديات المفتوحة للأجهزة المطرودة/اليتيمة/المكررة مع بقاء وردية المالك النشطة', () async {
      final env = await _openEnv('v39926_shifts_');
      try {
        final ws = env.repo.requireWorkspaceId;
        final t1 = '2026-12-01T08:00:00.000Z';
        final t2 = '2026-12-01T10:00:00.000Z';
        const ownerDev = 'owner-dev';
        const activeMemberDev = 'member-active';
        const expelledDev = 'member-expelled';

        for (final row in [
          {
            'id': ownerDev,
            'workspace_id': ws,
            'name': 'جهاز المالك',
            'is_owner': 1,
            'is_paired': 1,
            'revoked_at': '',
            'expelled_at': '',
            'created_at': t1,
            'updated_at': t1,
          },
          {
            'id': activeMemberDev,
            'workspace_id': ws,
            'name': 'كاشير نشط',
            'is_owner': 0,
            'is_paired': 1,
            'revoked_at': '',
            'expelled_at': '',
            'created_at': t1,
            'updated_at': t1,
          },
          {
            'id': expelledDev,
            'workspace_id': ws,
            'name': 'جهاز مطرود',
            'is_owner': 0,
            'is_paired': 0,
            'revoked_at': t2,
            'expelled_at': t2,
            'created_at': t1,
            'updated_at': t2,
          },
        ]) {
          await env.db.insert('devices', row,
              conflictAlgorithm: ConflictAlgorithm.replace);
        }

        // 1. وردية المالك النشطة (تبقى open)
        await env.db.insert('work_shifts', {
          'id': 9101,
          'workspace_id': ws,
          'device_id': ownerDev,
          'user_name': 'المالك',
          'opened_at': t2,
          'status': 'open',
          'updated_at': t2,
        });
        // 2. وردية أقدم مكررة للعضو النشط (تُعلّق) والأحدث تبقى open
        await env.db.insert('work_shifts', {
          'id': 9102,
          'workspace_id': ws,
          'device_id': activeMemberDev,
          'user_name': 'كاشير',
          'opened_at': t1,
          'status': 'open',
          'updated_at': t1,
        });
        await env.db.insert('work_shifts', {
          'id': 9103,
          'workspace_id': ws,
          'device_id': activeMemberDev,
          'user_name': 'كاشير',
          'opened_at': t2,
          'status': 'open',
          'updated_at': t2,
        });
        // 3. وردية لجهاز مطرود (تُعلّق)
        await env.db.insert('work_shifts', {
          'id': 9104,
          'workspace_id': ws,
          'device_id': expelledDev,
          'user_name': 'مطرود',
          'opened_at': t1,
          'status': 'open',
          'updated_at': t1,
        });
        // 4. وردية يتيمة بلا جهاز (تُعلّق)
        await env.db.insert('work_shifts', {
          'id': 9105,
          'workspace_id': ws,
          'device_id': '',
          'user_name': 'يتيمة',
          'opened_at': t1,
          'status': 'open',
          'updated_at': t1,
        });

        final parkedCount = await CloudJoin.parkOrphanedWorkShiftsForWorkspace(
          env.db,
          workspaceId: ws,
          ownerDeviceId: ownerDev,
        );
        expect(parkedCount, equals(3));

        final shifts = await env.db.query(
          'work_shifts',
          where: 'workspace_id = ?',
          whereArgs: [ws],
          orderBy: 'id ASC',
        );
        final statusById = {
          for (final s in shifts) (s['id'] as num).toInt(): '${s['status']}',
        };
        expect(statusById[9101], equals('open'));
        expect(statusById[9102], equals('parked'));
        expect(statusById[9103], equals('open'));
        expect(statusById[9104], equals('parked'));
        expect(statusById[9105], equals('parked'));
      } finally {
        await _closeEnv(env);
      }
    });
  });
}
