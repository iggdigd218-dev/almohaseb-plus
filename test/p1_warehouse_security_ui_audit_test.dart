import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexora_app/core/app_version.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/diagnostic_logger.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/services/inventory_ledger_service.dart';
import 'package:nexora_app/data/sync/apply_remote.dart';
import 'package:nexora_app/data/sync/conflict_resolver.dart';
import 'package:nexora_app/data/sync/operation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  const wsId = 'WS-P1-AUDIT';
  late Directory tmp;
  late Database db;
  late Repo repo;

  Future<void> seedWorkspace({required bool asOwner}) async {
    final now = DateTime.now().toIso8601String();
    await db.delete('workspaces');
    await db.insert('workspaces', {
      'id': wsId,
      'name': 'منشأة اختبار P1',
      'created_at': now,
      'updated_at': now,
    });
    await repo.setSetting('sync.deviceId', asOwner ? 'dev-owner' : 'dev-member');
    await repo.setSetting('sync.workspaceId', wsId);
    await db.insert(
      'sync_meta',
      {'key': 'workspaceId', 'value': wsId},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await db.insert(
      'sync_meta',
      {'key': 'workspaceMode', 'value': asOwner ? 'host' : 'member'},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await db.insert(
      'sync_meta',
      {'key': 'ownerDeviceId', 'value': 'dev-owner'},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await db.insert(
      'devices',
      {
        'id': 'dev-owner',
        'workspace_id': wsId,
        'name': 'جهاز المالك',
        'platform': 'android',
        'is_owner': 1,
        'is_paired': 1,
        'app_version': appFullVersion,
        'last_seen_at': now,
        'created_at': now,
        'updated_at': now,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await db.insert(
      'devices',
      {
        'id': 'dev-member',
        'workspace_id': wsId,
        'name': 'جهاز عضو',
        'platform': 'android',
        'is_owner': 0,
        'is_paired': 1,
        'app_version': '3.99.15+430',
        'last_seen_at': now,
        'created_at': now,
        'updated_at': now,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await repo.initSyncInfra();
    repo.debugSetWorkspaceId(wsId);
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    DiagnosticLogger.instance.clearForTest();
    DiagnosticLogger.instance.debugSink = (_) {};
    tmp = await Directory.systemTemp.createTemp('nexora_p1_audit_');
    db = await databaseFactory.openDatabase(
      '${tmp.path}/app.db',
      options: OpenDatabaseOptions(
        onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON'),
      ),
    );
    await AppDatabase.createSchema(db);
    repo = Repo(databaseProvider: () async => db);
  });

  tearDown(() async {
    await db.close();
    if (tmp.existsSync()) {
      await tmp.delete(recursive: true);
    }
  });

  group('1. صلاحية manage_warehouses الافتراضية والتحقق من الدور', () {
    test('false لجميع الأدوار غير المدير (بما فيها agent) وtrue لـ admin فقط', () {
      expect(defaultPerms(UserRole.admin)['manage_warehouses'], isTrue);
      for (final role in [
        UserRole.agent,
        UserRole.accountant,
        UserRole.cashier,
        UserRole.dataentry,
        UserRole.viewer,
      ]) {
        expect(
          defaultPerms(role)['manage_warehouses'],
          isFalse,
          reason: 'الدور ${role.name} يجب أن يكون بدون صلاحية المخازن افتراضياً',
        );
        final u = AppUser(
          name: 'مستخدم ${role.name}',
          role: role,
          permissions: const {},
          createdAt: DateTime(2026),
          updatedAt: DateTime(2026),
        );
        expect(u.can('manage_warehouses'), isFalse);
      }

      final explicitUser = AppUser(
        name: 'أمين مخزن',
        role: UserRole.cashier,
        permissions: const {'manage_warehouses': true},
        createdAt: DateTime(2026),
        updatedAt: DateTime(2026),
      );
      expect(explicitUser.can('manage_warehouses'), isTrue);
    });

    test('Repository يمنع العضو من تعديل المخازن أو التحويلات أو الجرد أو المواءمة', () async {
      await seedWorkspace(asOwner: false);
      final now = DateTime.now();
      final nowIso = now.toIso8601String();
      await db.delete('users');
      await db.insert('users', {
        'id': 20,
        'workspace_id': wsId,
        'name': 'كاشير محدود',
        'role': 'cashier',
        'permissions': '{}',
        'is_me': 1,
        'active': 1,
        'device_id': 'dev-member',
        'created_at': nowIso,
        'updated_at': nowIso,
      });
      await db.insert('warehouses', {
        'id': 1,
        'workspace_id': wsId,
        'name': 'الرئيسي',
        'is_default': 1,
        'active': 1,
        'created_at': nowIso,
        'updated_at': nowIso,
      });
      await db.insert('warehouses', {
        'id': 2,
        'workspace_id': wsId,
        'name': 'فرعي',
        'is_default': 0,
        'active': 1,
        'created_at': nowIso,
        'updated_at': nowIso,
      });
      await db.insert('items', {
        'id': 101,
        'workspace_id': wsId,
        'name': 'صنف اختبار',
        'quantity': 5,
        'created_at': nowIso,
        'updated_at': nowIso,
      });

      expect(
        () => repo.saveWarehouse(
          Warehouse(
            name: 'مخزن غير مصرح',
            createdAt: now,
            updatedAt: now,
          ),
        ),
        throwsA(isA<Object>()),
      );
      expect(() => repo.deleteWarehouse(2), throwsA(isA<Object>()));
      expect(() => repo.setDefaultWarehouseId(2), throwsA(isA<Object>()));
      expect(
        () => repo.createWarehouseTransfer(
          fromWarehouseId: 1,
          toWarehouseId: 2,
          items: const [WarehouseTransferItem(itemId: 101, itemName: 'صنف اختبار', qty: 1)],
        ),
        throwsA(isA<Object>()),
      );
      expect(
        () => repo.addStockMove(
          StockMove(
            itemId: 101,
            warehouseId: 1,
            kind: StockKind.adjust,
            quantity: 99,
            date: now,
            createdAt: now,
          ),
        ),
        throwsA(isA<Object>()),
      );
      expect(
        () => repo.alignSingleWarehouseMirrorFromItems(emitSync: false),
        throwsA(isA<StateError>()),
      );
      expect(
        () => repo.softDeleteOrphanStockMoves([999], createSafetySnapshot: false),
        throwsA(isA<StateError>()),
      );
    });

    test('ApplyRemote يحجر عملية warehouse/adjust/bypass غير مصرح بها من عضو ويسجل تنبيهاً للمالك', () async {
      await seedWorkspace(asOwner: true);
      final nowIso = DateTime.now().toIso8601String();
      await db.insert('users', {
        'id': 21,
        'workspace_id': wsId,
        'name': 'عضو بدون صلاحية مخازن',
        'role': 'agent',
        'permissions': '{"add_tx": true, "manage_warehouses": false}',
        'active': 1,
        'device_id': 'dev-member',
        'created_at': nowIso,
        'updated_at': nowIso,
      });
      await db.insert('warehouses', {
        'id': 1,
        'workspace_id': wsId,
        'name': 'المخزن الرئيسي',
        'is_default': 1,
        'active': 1,
        'created_at': nowIso,
        'updated_at': nowIso,
      });
      await db.insert('items', {
        'id': 201,
        'workspace_id': wsId,
        'name': 'صنف محمي',
        'quantity': 10,
        'created_at': nowIso,
        'updated_at': nowIso,
      });
      await db.insert('warehouse_stocks', {
        'id': 301,
        'workspace_id': wsId,
        'warehouse_id': 1,
        'item_id': 201,
        'quantity': 10,
        'updated_at': nowIso,
      });

      final quarantinedReasons = <String>[];
      final unauthorizedOps = [
        SyncOperation(
          id: 'op-unauth-wh-1',
          deviceId: 'dev-member',
          workspaceId: wsId,
          userId: 21,
          entityType: EntityKind.warehouse,
          entityId: '99',
          opType: OpKind.create,
          version: 1,
          parentOpId: '',
          payload: {'id': 99, 'name': 'مخزن دخيل', 'workspace_id': wsId},
          deviceTime: nowIso,
          timestamp: nowIso,
        ),
        SyncOperation(
          id: 'op-unauth-bypass-1',
          deviceId: 'dev-member',
          workspaceId: wsId,
          userId: 21,
          entityType: EntityKind.stockMove,
          entityId: '9001',
          opType: OpKind.create,
          version: 1,
          parentOpId: '',
          payload: {
            'id': 9001,
            'workspace_id': wsId,
            'item_id': 201,
            'warehouse_id': 1,
            'kind': 'adjust',
            'quantity': 999,
            '__no_stock_delta': 1,
          },
          deviceTime: nowIso,
          timestamp: nowIso,
        ),
      ];

      for (final op in unauthorizedOps) {
        final applied = await db.transaction(
          (txn) => repo.applyRemoteOperation(
            txn,
            op,
            ConflictResolver(),
            onQuarantined: (reason, _) => quarantinedReasons.add(reason),
          ),
        );
        expect(applied, isFalse);
      }

      expect(quarantinedReasons.length, 2);
      final wh99 = await db.query('warehouses', where: 'id = 99');
      expect(wh99, isEmpty);
      final itemAfter = await db.query('items', where: 'id = 201');
      expect((itemAfter.first['quantity'] as num).toDouble(), 10.0);
      final alerts = await db.query(
        'notifications',
        where: "entity_type = 'security_warehouse'",
      );
      expect(alerts.length, 2);
    });
  });

  group('2. تصنيف فحص صحة البيانات (أ، ب، ج) وأرشفة الحركات اليتيمة', () {
    test('يفصل الحركات اليتيمة واختلاف الدفتر والانحراف الحرج بدقة دون تغيير الرصيد', () async {
      await seedWorkspace(asOwner: true);
      final nowIso = DateTime.now().toIso8601String();
      await db.insert('warehouses', {
        'id': 1,
        'workspace_id': wsId,
        'name': 'الرئيسي',
        'is_default': 1,
        'active': 1,
        'created_at': nowIso,
        'updated_at': nowIso,
      });

      // (أ) حركة يتيمة لصنف مفقود #1880 (محاكاة صف يتيم موروث مع إيقاف فحص المفتاح الأجنبي مؤقتاً)
      await db.execute('PRAGMA foreign_keys = OFF');
      try {
        await db.insert('stock_moves', {
          'id': 5001,
          'workspace_id': wsId,
          'item_id': 1880,
          'warehouse_id': 1,
          'kind': 'sale',
          'quantity': 2,
          'unit_price': 10,
          'date': nowIso,
          'created_at': nowIso,
        });
      } finally {
        await db.execute('PRAGMA foreign_keys = ON');
      }

      // (ب) صنف نشط رصيده متوازن (10 == 10) لكن بلا دفتر حركات
      await db.insert('items', {
        'id': 601,
        'workspace_id': wsId,
        'name': 'صنف تأسيسي متوازن',
        'quantity': 10,
        'created_at': nowIso,
        'updated_at': nowIso,
      });
      await db.insert('warehouse_stocks', {
        'id': 601,
        'workspace_id': wsId,
        'warehouse_id': 1,
        'item_id': 601,
        'quantity': 10,
        'updated_at': nowIso,
      });

      // (ج) انحراف حرج بين مجموع المخزن (4) وإجمالي الصنف (9)
      await db.insert('items', {
        'id': 602,
        'workspace_id': wsId,
        'name': 'صنف بانحراف حرج',
        'quantity': 9,
        'created_at': nowIso,
        'updated_at': nowIso,
      });
      await db.insert('warehouse_stocks', {
        'id': 602,
        'workspace_id': wsId,
        'warehouse_id': 1,
        'item_id': 602,
        'quantity': 4,
        'updated_at': nowIso,
      });

      final report = await InventoryLedgerService.inspectDetailedHealth(
        db,
        workspaceId: wsId,
      );
      expect(report.orphanPairs.map((e) => e.itemId), contains(1880));
      expect(report.orphanPairs.single.orphanMovesCount, 1);
      expect(
        report.ledgerVsBalancedMismatchPairs.map((e) => e.itemId),
        contains(601),
      );
      expect(
        report.criticalWarehouseVsItemPairs.map((e) => e.itemId),
        contains(602),
      );

      // أرشفة الحركات اليتيمة للمالك فقط دون المساس بأي رصيد نشط
      final archived = await repo.softDeleteOrphanStockMoves(
        [1880],
        createSafetySnapshot: false,
      );
      expect(archived, 1);
      final moveAfter = await db.query('stock_moves', where: 'id = 5001');
      expect('${moveAfter.first['deleted_at'] ?? ''}'.trim().isNotEmpty, isTrue);
      final item601 = await db.query('items', where: 'id = 601');
      expect((item601.first['quantity'] as num).toDouble(), 10.0);
    });
  });

  group('3. مقارنة الإصدارات رقمياً (SemVer + Build)', () {
    test('يقارن الأجزاء الرقمية وبناء التطبيق بدقة وليس نصياً', () {
      expect(
        compareDeviceVersion(
          '3.99.34+451',
          referenceVersion: '3.99.34+451',
          minCompatibleVersion: '3.99.11',
        ),
        DeviceVersionStatus.upToDate,
      );
      expect(
        compareDeviceVersion(
          '3.99.34+450',
          referenceVersion: '3.99.34+451',
          minCompatibleVersion: '3.99.11',
        ),
        DeviceVersionStatus.needsUpdate,
      );
      expect(
        compareDeviceVersion(
          '3.99.10',
          referenceVersion: '3.99.9',
          minCompatibleVersion: '3.99.8',
        ),
        DeviceVersionStatus.upToDate,
      );
      expect(
        compareDeviceVersion(
          '3.99.9',
          referenceVersion: '3.99.34+451',
          minCompatibleVersion: '3.99.11',
        ),
        DeviceVersionStatus.incompatible,
      );
      expect(
        compareDeviceVersion(
          '',
          referenceVersion: '3.99.34+451',
          minCompatibleVersion: '3.99.11',
        ),
        DeviceVersionStatus.incompatible,
      );
    });

    test('alignSingleWarehouseMirrorWithReason يعيد سبباً صريحاً مع المخازن المعطّلة ويستبعد المؤرشف', () async {
      await seedWorkspace(asOwner: true);
      final nowIso = DateTime.now().toIso8601String();
      await db.insert('warehouses', {
        'id': 1,
        'workspace_id': wsId,
        'name': 'الرئيسي',
        'is_default': 1,
        'active': 1,
        'created_at': nowIso,
        'updated_at': nowIso,
      });
      await db.insert('items', {
        'id': 901,
        'workspace_id': wsId,
        'name': 'صنف نشط',
        'quantity': 5,
        'archived': 0,
        'created_at': nowIso,
        'updated_at': nowIso,
      });
      await db.insert('items', {
        'id': 902,
        'workspace_id': wsId,
        'name': 'صنف مؤرشف',
        'quantity': 7,
        'archived': 1,
        'created_at': nowIso,
        'updated_at': nowIso,
      });

      final activeOnly = await repo.alignSingleWarehouseMirrorWithReason(emitSync: false);
      expect(activeOnly.updated, 1);
      expect(activeOnly.blockedReason, isNull);
      final archivedWs = await db.query(
        'warehouse_stocks',
        where: 'item_id = 902',
      );
      expect(archivedWs, isEmpty);

      // إضافة مخزن قديم غير نشط (active = 0) بدون دمجه أو حذفه تلقائياً
      await db.insert('warehouses', {
        'id': 2,
        'workspace_id': wsId,
        'name': 'مخزن قديم معطل',
        'is_default': 0,
        'active': 0,
        'created_at': nowIso,
        'updated_at': nowIso,
      });
      final withInactive = await repo.alignSingleWarehouseMirrorWithReason(emitSync: false);
      expect(withInactive.updated, 0);
      expect(withInactive.blockedReason, contains('غير نشط'));
      final inactiveStillThere = await db.query(
        'warehouses',
        where: 'id = 2 AND active = 0',
      );
      expect(inactiveStillThere.length, 1);
    });

    test('تطابق pubspec.yaml مع app_version.dart', () {
      final pubspec = File('pubspec.yaml').readAsStringSync();
      expect(pubspec, contains('version: $kAppVersion+$kAppBuild'));
    });
  });
}
