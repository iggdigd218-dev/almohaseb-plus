import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexora_app/core/activity_templates.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/diagnostic_logger.dart';
import 'package:nexora_app/core/rbac.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/services/phase2_baseline_migration_service.dart';
import 'package:nexora_app/data/sync/cloud_firebase_transport.dart';
import 'package:nexora_app/data/sync/ledger_protocol_sync.dart';
import 'package:nexora_app/data/sync/operation.dart';
import 'package:nexora_app/data/sync/stock_write_gateway.dart';
import 'package:nexora_app/data/sync/sync_quarantine.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  const wsId = 'WS-P2-CORE';
  late Directory tmp;
  late Database db;
  late Repo repo;

  Future<void> seedOwnerWorkspace() async {
    final now = DateTime.now().toIso8601String();
    await db.insert('workspaces', {
      'id': wsId,
      'name': 'منشأة المرحلة الثانية',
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
    await db.insert('devices', {
      'id': 'dev-owner',
      'name': 'جهاز المالك',
      'is_owner': 1,
      'is_paired': 1,
      'created_at': now,
      'last_seen_at': now,
    });
    await db.insert('warehouses', {
      'id': 1,
      'workspace_id': wsId,
      'name': 'المخزن الرئيسي',
      'is_default': 1,
      'active': 1,
      'created_at': now,
      'updated_at': now,
    });
    await repo.initSyncInfra();
    repo.debugSetWorkspaceId(wsId);
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    DiagnosticLogger.instance.debugSink = (_) {};
    tmp = await Directory.systemTemp.createTemp('nexora_p2_core_');
    db = await databaseFactory.openDatabase(
      '${tmp.path}/app.db',
      options: OpenDatabaseOptions(
        onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON'),
      ),
    );
    await AppDatabase.createSchema(db);
    repo = Repo(databaseProvider: () async => db);
    await seedOwnerWorkspace();
  });

  tearDown(() async {
    await db.close();
    if (tmp.existsSync()) {
      await tmp.delete(recursive: true);
    }
  });

  test('ترحيل خط الأساس على قاعدة ملفّية حقيقية ينشئ لقطة VACUUM INTO ويزيل التكرار ويحمي الأرصدة', () async {
    final now = DateTime.now().toIso8601String();
    // مخزن معطّل active = 0 يجب ألا يُحذف أو يُدمج
    await db.insert('warehouses', {
      'id': 2,
      'workspace_id': wsId,
      'name': 'مخزن مؤرشف',
      'is_default': 0,
      'active': 0,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('items', {
      'id': 101,
      'workspace_id': wsId,
      'name': 'صنف اختبار',
      'quantity': 15,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('warehouse_stocks', {
      'id': 201,
      'workspace_id': wsId,
      'warehouse_id': 1,
      'item_id': 101,
      'quantity': 12,
      'updated_at': now,
    });
    await db.insert('warehouse_stocks', {
      'id': 202,
      'workspace_id': wsId,
      'warehouse_id': 2,
      'item_id': 101,
      'quantity': 3,
      'updated_at': now,
    });
    // نشاط قديم يجب ترحيله تلقائياً إلى templateId = restaurant
    await repo.setSetting('businessActivity', 'مطاعم ومأكولات');

    // محاكاة فهرس غير مفروض سابقاً وحركتين بنفس (workspace_id, move_uid)
    await db.execute(
      'DROP INDEX IF EXISTS ${Phase2BaselineMigrationService.kUniqueMoveUidIndexName}',
    );
    await db.insert('stock_moves', {
      'id': 301,
      'workspace_id': wsId,
      'item_id': 101,
      'warehouse_id': 1,
      'kind': 'purchase',
      'quantity': 10,
      'unit_price': 5,
      'move_uid': 'DUP-UID-001',
      'date': now,
      'created_at': now,
    });
    await db.insert('stock_moves', {
      'id': 302,
      'workspace_id': wsId,
      'item_id': 101,
      'warehouse_id': 1,
      'kind': 'purchase',
      'quantity': 5,
      'unit_price': 5,
      'move_uid': 'DUP-UID-001',
      'date': now,
      'created_at': now,
    });

    final snapDir = Directory('${tmp.path}/snapshots');
    final res = await Phase2BaselineMigrationService.runOnce(
      db,
      snapshotDir: snapDir,
    );
    expect(res.ran, isTrue);
    expect(res.alreadyMigrated, isFalse);
    expect(res.dedupedMoveUids, 1);
    expect(res.uniqueIndexCreated, isTrue);
    expect(res.migratedTemplateId, 'restaurant');
    expect(res.snapshotPath, isNotNull);

    // التحقق من لقطة VACUUM INTO الفعلية على القرص
    final snapFile = File(res.snapshotPath!);
    expect(snapFile.existsSync(), isTrue);
    final snapDb = await databaseFactory.openDatabase(
      snapFile.path,
      options: OpenDatabaseOptions(readOnly: true),
    );
    final snapMoves = await snapDb.query('stock_moves');
    expect(snapMoves.length, 2);
    await snapDb.close();

    // التحقق من إعادة التسمية دون فقدان صفوف
    final moves = await db.query('stock_moves', orderBy: 'id ASC');
    expect(moves.length, 2);
    expect(moves[0]['move_uid'], 'DUP-UID-001');
    expect(moves[1]['move_uid'], 'DUP-UID-001__legacy_dup_302');

    // فهرس التفرد يمنع التكرار غير الفارغ بعد الترحيل
    expect(
      () => db.insert('stock_moves', {
        'id': 303,
        'workspace_id': wsId,
        'item_id': 101,
        'warehouse_id': 1,
        'kind': 'purchase',
        'quantity': 1,
        'unit_price': 5,
        'move_uid': 'DUP-UID-001',
        'date': now,
        'created_at': now,
      }),
      throwsA(anything),
    );

    // الأرصدة والمخزن المعطّل active = 0 لم تُمسّ
    final itemRow = (await db.query('items', where: 'id = 101')).single;
    expect((itemRow['quantity'] as num).toDouble(), 15.0);
    final disabledWh = (await db.query('warehouses', where: 'id = 2')).single;
    expect((disabledWh['active'] as num).toInt(), 0);
    expect(await repo.getSetting(kTemplateIdSettingKey), 'restaurant');
    expect(await repo.getSetting(kAllowNegativeStockSettingKey), '1');
    expect(await repo.getSetting(kSuppressNegativeAlertSettingKey), '1');
    // بعد اكتمال الترحيل يصبح الجيل المحلي الافتراضي kCurrentSyncEpoch (2)
    expect(
      await getLocalWorkspaceSyncEpoch(db, wsId),
      kCurrentSyncEpoch,
    );

    // التشغيل الثاني متكافئ ولا يُعيد الترحيل
    final secondRun = await Phase2BaselineMigrationService.runOnce(
      db,
      snapshotDir: snapDir,
    );
    expect(secondRun.ran, isFalse);
    expect(secondRun.alreadyMigrated, isTrue);
  });

  test('verifyWarehouseStockDerivationInDb يحبط التزوير ويسمح بالحركة المشتقة الحقيقية فقط', () async {
    final now = DateTime.now().toIso8601String();
    await db.insert('items', {
      'id': 501,
      'workspace_id': wsId,
      'name': 'دواء اختبار',
      'quantity': 20,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('stock_moves', {
      'id': 701,
      'workspace_id': wsId,
      'item_id': 501,
      'warehouse_id': 1,
      'kind': 'sale',
      'quantity': 2,
      'unit_price': 10,
      'date': now,
      'created_at': now,
    });
    await db.insert('stock_moves', {
      'id': 702,
      'workspace_id': wsId,
      'item_id': 501,
      'warehouse_id': 1,
      'kind': 'adjust',
      'quantity': 99,
      'unit_price': 10,
      'date': now,
      'created_at': now,
    });
    await db.insert('stock_moves', {
      'id': 703,
      'workspace_id': wsId,
      'item_id': 501,
      'warehouse_id': 1,
      'kind': 'sale',
      'quantity': 1,
      'unit_price': 10,
      'deleted_at': now,
      'date': now,
      'created_at': now,
    });

    SyncOperation makeWhStockOp(Map<String, Object?> payload) => SyncOperation(
          id: 'OP-WH-${DateTime.now().microsecondsSinceEpoch}',
          deviceId: 'dev-member',
          workspaceId: wsId,
          userId: 1,
          entityType: EntityKind.warehouseStock,
          entityId: '10',
          opType: OpKind.update,
          version: 1,
          parentOpId: '',
          payload: payload,
          deviceTime: now,
          timestamp: now,
        );

    expect(
      SovereignAuthorityGuard.isWarehousePrivilegeMutation(
        makeWhStockOp({'item_id': 501, 'warehouse_id': 1, '__from_stock_move': 701}),
      ),
      isTrue,
    );
    // مزوّر: حركة غير موجودة
    expect(
      await SovereignAuthorityGuard.verifyWarehouseStockDerivationInDb(
        db,
        makeWhStockOp({'item_id': 501, 'warehouse_id': 1, '__from_stock_move': 99999}),
      ),
      isFalse,
    );
    // مزوّر: نوع adjust يتطلب صلاحية manage_warehouses صراحةً
    expect(
      await SovereignAuthorityGuard.verifyWarehouseStockDerivationInDb(
        db,
        makeWhStockOp({'item_id': 501, 'warehouse_id': 1, '__from_stock_move': 702}),
      ),
      isFalse,
    );
    // مزوّر: __is_wh_seed و __from_warehouse_transfer
    expect(
      await SovereignAuthorityGuard.verifyWarehouseStockDerivationInDb(
        db,
        makeWhStockOp({'item_id': 501, 'warehouse_id': 1, '__is_wh_seed': 1}),
      ),
      isFalse,
    );
    expect(
      await SovereignAuthorityGuard.verifyWarehouseStockDerivationInDb(
        db,
        makeWhStockOp({'item_id': 501, 'warehouse_id': 1, '__from_warehouse_transfer': 1}),
      ),
      isFalse,
    );
    // مزوّر: item_id غير مطابق
    expect(
      await SovereignAuthorityGuard.verifyWarehouseStockDerivationInDb(
        db,
        makeWhStockOp({'item_id': 999, 'warehouse_id': 1, '__from_stock_move': 701}),
      ),
      isFalse,
    );
    // حقيقي: حركة sale غير محذوفة مطابقة
    expect(
      await SovereignAuthorityGuard.verifyWarehouseStockDerivationInDb(
        db,
        makeWhStockOp({'item_id': 501, 'warehouse_id': 1, '__from_stock_move': 701}),
      ),
      isTrue,
    );
    // حقيقي: حذف حركة sale محذوفة ناعماً
    expect(
      await SovereignAuthorityGuard.verifyWarehouseStockDerivationInDb(
        db,
        makeWhStockOp({'item_id': 501, 'warehouse_id': 1, '__from_stock_move_delete': 703}),
      ),
      isTrue,
    );
  });

  test('softDeleteOrphanStockMoves يؤرشف الحركات اليتيمة ويحذف warehouse_stocks اليتيمة لنفس الصنف فقط', () async {
    final now = DateTime.now().toIso8601String();
    await db.execute('PRAGMA foreign_keys = OFF');
    try {
      await db.insert('stock_moves', {
        'id': 8001,
        'workspace_id': wsId,
        'item_id': 9991,
        'warehouse_id': 1,
        'kind': 'sale',
        'quantity': 2,
        'unit_price': 10,
        'date': now,
        'created_at': now,
      });
      await db.insert('warehouse_stocks', {
        'id': 8002,
        'workspace_id': wsId,
        'warehouse_id': 1,
        'item_id': 9991,
        'quantity': 7,
        'updated_at': now,
      });
    } finally {
      await db.execute('PRAGMA foreign_keys = ON');
    }
    await db.insert('items', {
      'id': 9992,
      'workspace_id': wsId,
      'name': 'صنف نشط',
      'quantity': 5,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('warehouse_stocks', {
      'id': 8003,
      'workspace_id': wsId,
      'warehouse_id': 1,
      'item_id': 9992,
      'quantity': 5,
      'updated_at': now,
    });

    final count = await repo.softDeleteOrphanStockMoves(
      [9991, 9992],
      createSafetySnapshot: false,
    );
    expect(count, 2);

    final orphanMove =
        (await db.query('stock_moves', where: 'id = 8001')).single;
    expect('${orphanMove['deleted_at'] ?? ''}'.trim(), isNotEmpty);

    final orphanWh =
        await db.query('warehouse_stocks', where: 'item_id = 9991');
    expect(orphanWh, isEmpty);

    final activeWh =
        await db.query('warehouse_stocks', where: 'item_id = 9992');
    expect(activeWh.length, 1);
    expect((activeWh.first['quantity'] as num).toDouble(), 5.0);
  });

  test('حاجز syncEpoch يمنع الدفع القديم ويطلب لقطة أمان محلية', () async {
    // قبل الترحيل وبلا صف صريح يجب أن يرجع الجيل المحلي 1 (وليس 2)
    expect(await getLocalWorkspaceSyncEpoch(db, wsId), 1);
    final autoFence = await handleRemoteSyncEpochFence(
      db,
      workspaceId: wsId,
      remoteEpoch: kCurrentSyncEpoch,
    );
    expect(autoFence.fenced, isTrue);
    await clearWorkspaceSyncEpochFenceRequired(db, workspaceId: wsId);

    await setLocalWorkspaceSyncEpoch(db, workspaceId: wsId, epoch: 1);
    var snapshotCalled = false;
    final fence = await handleRemoteSyncEpochFence(
      db,
      workspaceId: wsId,
      remoteEpoch: 3,
      createLocalSafetySnapshot: () async {
        snapshotCalled = true;
      },
    );
    expect(fence.fenced, isTrue);
    expect(fence.requiredEpoch, 3);
    expect(fence.message, contains('لقطة حديثة'));
    expect(snapshotCalled, isTrue);

    final transport = CloudFirebaseTransport(
      repo: repo,
      dbProvider: () async => db,
      backendUrl: 'https://example.invalid',
      workspaceId: wsId,
    );
    final op = SyncOperation(
      id: 'OP-EPOCH-BLOCK',
      deviceId: 'dev-owner',
      workspaceId: wsId,
      userId: 1,
      entityType: EntityKind.account,
      entityId: '1',
      opType: OpKind.create,
      version: 1,
      parentOpId: '',
      payload: {'id': 1, 'name': 'blocked'},
      deviceTime: DateTime.now().toIso8601String(),
      timestamp: DateTime.now().toIso8601String(),
    );
    expect(
      () => transport.push(op),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('SYNC_EPOCH_FENCE_REQUIRED:3'),
        ),
      ),
    );
  });

  test('سجل القوالب الموحّد يحل الأنشطة الستة ويمنع منح agent صلاحية manage_warehouses تلقائياً', () {
    expect(
      ActivityTemplateRegistry.resolveTemplateId(legacyBusinessActivity: 'مأكولات'),
      ActivityTemplateId.restaurant,
    );
    expect(
      ActivityTemplateRegistry.resolveTemplateId(
        legacyBusinessActivity: 'إلكترونيات وصيانة',
      ),
      ActivityTemplateId.electronics,
    );
    expect(
      ActivityTemplateRegistry.resolveTemplateId(
        legacyBusinessActivity: 'سوبرماركت/بقالة',
      ),
      ActivityTemplateId.supermarket,
    );
    expect(
      ActivityTemplateRegistry.resolveTemplateId(
        legacyBusinessActivity: 'صيدلية/مستلزمات طبية',
      ),
      ActivityTemplateId.pharmacy,
    );
    expect(
      ActivityTemplateRegistry.resolveTemplateId(
        legacyBusinessActivity: 'ملابس وأزياء',
      ),
      ActivityTemplateId.clothing,
    );
    expect(
      ActivityTemplateRegistry.resolveTemplateId(
        legacyBusinessActivity: 'نشاط تجاري عام',
      ),
      ActivityTemplateId.general,
    );
    // templateId الصريح يتقدّم على الاسم النصي القديم
    expect(
      ActivityTemplateRegistry.resolveTemplateId(
        templateId: 'pharmacy',
        legacyBusinessActivity: 'مطاعم',
      ),
      ActivityTemplateId.pharmacy,
    );

    final agentPerms = deriveFromRolePerms('a@x.com', 'agent', '');
    expect(agentPerms.canManageWarehouses, isFalse);
    final explicitPerms =
        deriveFromRolePerms('a@x.com', 'agent', 'manage_warehouses');
    expect(explicitPerms.canManageWarehouses, isTrue);
    final ownerPerms = EffectivePermissions.owner('owner@x.com');
    expect(ownerPerms.canManageWarehouses, isTrue);
  });

  test('StockWriteGateway يضمن عدم مضاعفة الكمية عند تكرار move_uid', () async {
    final now = DateTime.now().toIso8601String();
    await db.insert('items', {
      'id': 910,
      'workspace_id': wsId,
      'name': 'صنف البوابة',
      'quantity': 10,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('warehouse_stocks', {
      'id': 911,
      'workspace_id': wsId,
      'warehouse_id': 1,
      'item_id': 910,
      'quantity': 10,
      'updated_at': now,
    });

    final first = await db.transaction(
      (txn) => StockWriteGateway.recordMoveAndRecomputeInTxn(
        txn,
        moveMap: {
          'id': 920,
          'workspace_id': wsId,
          'item_id': 910,
          'warehouse_id': 1,
          'kind': 'purchase',
          'quantity': 5,
          'unit_price': 10,
          'move_uid': 'GW-UID-001',
          'date': now,
          'created_at': now,
        },
        nextWarehouseQty: 15,
        nextItemTotalQty: 15,
        nowIso: now,
      ),
    );
    expect(first.deduplicated, isFalse);

    final second = await db.transaction(
      (txn) => StockWriteGateway.recordMoveAndRecomputeInTxn(
        txn,
        moveMap: {
          'id': 921,
          'workspace_id': wsId,
          'item_id': 910,
          'warehouse_id': 1,
          'kind': 'purchase',
          'quantity': 5,
          'unit_price': 10,
          'move_uid': 'GW-UID-001',
          'date': now,
          'created_at': now,
        },
        nextWarehouseQty: 20,
        nextItemTotalQty: 20,
        nowIso: now,
      ),
    );
    expect(second.deduplicated, isTrue);

    final itemRow = (await db.query('items', where: 'id = 910')).single;
    expect((itemRow['quantity'] as num).toDouble(), 15.0);
    final whRow = (await db.query('warehouse_stocks', where: 'id = 911')).single;
    expect((whRow['quantity'] as num).toDouble(), 15.0);
  });
}
