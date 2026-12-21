// اختبارات المرحلة 0 + المرحلة 1:
// 1. معاينة فروقات المخزون (Dry-Run) بلا أي تعديل على SQLite.
// 2. قاطع الدائرة (StockCircuitBreaker) يمنع التحويل من موجب لصفر/سالب والتعديل الجماعي التلقائي.
// 3. منع جهاز عضو (غير مالك) من بث أو حقن مصالحة جماعية (__reconciled).
// 4. منع رسالة قديمة متأخرة (أقدم server_time أو بلا server_time أو بساعة جوال متقدمة)
//    من طمس رصيد أحدث.
// 5. تنفيذ لقطة الأمان المسبقة قبل اعتماد المدير وتوافقه مع meta/ledger_protocol.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/data/backup_engine.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/sync/apply_remote.dart';
import 'package:nexora_app/data/sync/conflict_resolver.dart';
import 'package:nexora_app/data/sync/inventory_reconcile_guard.dart';
import 'package:nexora_app/data/sync/operation.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory tmp;
  late Database db;
  late Repo repo;
  final now = DateTime.now();

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('phase1_guard_');
    db = await databaseFactory.openDatabase('${tmp.path}/test.db');
    await AppDatabase.createSchema(db);

    repo = Repo(databaseProvider: () async => db);
    await repo.setSetting('sync.deviceId', 'DEV-OWNER');
    await repo.initSyncInfra();

    final nowIso = now.toIso8601String();
    await db.insert(
      'users',
      {
        'id': 1,
        'name': 'المدير العام',
        'role': 'admin',
        'permissions': '',
        'active': 1,
        'is_me': 1,
        'created_at': nowIso,
        'updated_at': nowIso,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await db.insert(
      'devices',
      {
        'id': 'DEV-OWNER',
        'workspace_id': 'default',
        'name': 'جهاز المدير',
        'is_paired': 1,
        'is_owner': 1,
        'created_at': nowIso,
        'updated_at': nowIso,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await db.insert(
      'sync_meta',
      {'key': 'ownerDeviceId', 'value': 'DEV-OWNER'},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await db.insert(
      'sync_meta',
      {'key': 'workspaceMode', 'value': 'host'},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  });

  tearDown(() async {
    await db.close();
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  Future<int> makeItem(String name, double openingQty,
      {String unit = 'حبة'}) async {
    return repo.saveItem(Item(
      name: name,
      unit: unit,
      buyPrice: 10,
      sellPrice: 20,
      quantity: openingQty,
      createdAt: now,
      updatedAt: now,
    ));
  }

  Future<void> insertLegacySaleTx(int itemId, double qty) async {
    final txIso = now.add(const Duration(minutes: 5)).toIso8601String();
    final txId = 880000 + itemId + qty.round();
    await db.insert('transactions', {
      'id': txId,
      'workspace_id': 'default',
      'type': 'revenue',
      'amount': qty * 20,
      'currency': 'YER',
      'status': 'done',
      'sync_state': 'synced',
      'reference': 'LEG-$txId',
      'date': txIso,
      'created_at': txIso,
      'updated_at': txIso,
    });
    await db.insert('transaction_items', {
      'tx_id': txId,
      'workspace_id': 'default',
      'item_id': itemId,
      'name': 'صنف',
      'quantity': qty,
      'unit_price': 20,
      'total': qty * 20,
    });
  }

  Future<double> qtyOf(int itemId) async {
    final rows = await db.query(
      'items',
      columns: ['quantity'],
      where: 'id = ?',
      whereArgs: [itemId],
      limit: 1,
    );
    return (rows.single['quantity'] as num).toDouble();
  }

  test('١ — المعاينة (previewInventoryReconciliation) ترجع الفروقات بلا أي كتابة',
      () async {
    final itemId = await makeItem('زيت نباتي', 50, unit: 'لتر');
    await insertLegacySaleTx(itemId, 15);

    final beforeOpsCount =
        ((await db.rawQuery('SELECT COUNT(*) AS n FROM operations')).first['n']
                as int?) ??
            0;

    final preview = await repo.previewInventoryReconciliation();
    expect(preview.length, 1);
    expect(preview.single.itemId, itemId);
    expect(preview.single.itemName, 'زيت نباتي');
    expect(preview.single.unit, 'لتر');
    expect(preview.single.currentQty, 50.0);
    expect(preview.single.proposedQty, 35.0);
    expect(preview.single.delta, -15.0);
    expect(preview.single.reason, isNotEmpty);

    // تحقق صارم: صفر تعديلات على جدول items أو operations
    expect(await qtyOf(itemId), 50.0);
    final afterOpsCount =
        ((await db.rawQuery('SELECT COUNT(*) AS n FROM operations')).first['n']
                as int?) ??
            0;
    expect(afterOpsCount, beforeOpsCount);
  });

  test('٢ — قاطع الدائرة يمنع تحويل موجب إلى صفر/سالب أو تعديل عدة أصناف تلقائياً',
      () async {
    // أ) حالة تحويل صنف من موجب (10) إلى سالب (-5) عبر عملية تلقائية
    final itemDropId = await makeItem('سكر أبيض', 10);
    await insertLegacySaleTx(itemDropId, 15);

    final autoDropFixed = await ApplyRemoteOp.reconcileInventoryQuantities(
      db,
      automatic: true,
    );
    expect(autoDropFixed, 0);
    expect(await qtyOf(itemDropId), 10.0,
        reason: 'قاطع الدائرة يجب أن يمنع تحويل الصنف من موجب إلى سالب تلقائياً');

    // ب) حالة تعديل تلقائي جماعي (أكثر من صنف واحد) حتى لو كانت جميعها موجبة
    final itemA = await makeItem('أرز بسمتي', 100);
    final itemB = await makeItem('دقيق فاخر', 100);
    await insertLegacySaleTx(itemA, 10);
    await insertLegacySaleTx(itemB, 20);

    final autoBatchFixed = await ApplyRemoteOp.reconcileInventoryQuantities(
      db,
      automatic: true,
    );
    expect(autoBatchFixed, 0);
    expect(await qtyOf(itemA), 100.0);
    expect(await qtyOf(itemB), 100.0);

    // ج) عند maxAutoItems: 0 يُحظر حتى تعديل صنف واحد آمن تلقائياً
    final itemSingle = await makeItem('ملح طعام', 40);
    await insertLegacySaleTx(itemSingle, 5);
    final singleCheck = await ApplyRemoteOp.reconcileInventoryQuantities(
      db,
      automatic: true,
      maxAutoItems: 0,
    );
    expect(singleCheck, 0);
    expect(await qtyOf(itemSingle), 40.0);

    // د) تقييم الوحدة المباشر لـ StockCircuitBreaker
    final blockedDrop = StockCircuitBreaker.evaluate([
      const InventoryReconcilePreviewItem(
        itemId: 1,
        itemName: 'تجريبي',
        unit: 'حبة',
        currentQty: 5,
        proposedQty: 0,
        reason: 'اختبار',
      ),
    ]);
    expect(blockedDrop.allowed, isFalse);
    expect(blockedDrop.dangerousItemIds, [1]);

    final allowedWithManager = StockCircuitBreaker.evaluate(
      [
        const InventoryReconcilePreviewItem(
          itemId: 1,
          itemName: 'تجريبي',
          unit: 'حبة',
          currentQty: 5,
          proposedQty: -2,
          reason: 'اختبار',
        ),
      ],
      managerApproved: true,
    );
    expect(allowedWithManager.allowed, isTrue);
  });

  test('٣ — منع جهاز عضو من بث مصالحة جماعية للسحابة ورفض حقنها عن بُعد',
      () async {
    await repo.setSetting(
        'cloudBackendUrl', 'https://nexora-test-rtdb.firebaseio.com');
    final itemId = await makeItem('شاي أحمر', 60);
    await insertLegacySaleTx(itemId, 10);

    // تحويل الجهاز إلى عضو (غير مالك)
    await db.update(
      'devices',
      {'is_owner': 0},
      where: 'id = ?',
      whereArgs: ['DEV-OWNER'],
    );
    await db.insert(
      'sync_meta',
      {'key': 'workspaceMode', 'value': 'member'},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await db.insert(
      'sync_meta',
      {'key': 'ownerDeviceId', 'value': 'DEV-REAL-OWNER'},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );

    await expectLater(
      repo.reconcileInventory(pushToCloud: true, managerApproved: true),
      throwsA(isA<StateError>()),
    );

    // الرصيد لم يتغير ولم تُسجَّل أي عملية __reconciled
    expect(await qtyOf(itemId), 60.0);
    final recOps = await db.rawQuery(
      "SELECT COUNT(*) AS n FROM operations WHERE payload LIKE '%__reconciled%'",
    );
    expect((recOps.first['n'] as int?) ?? 0, 0);

    // وكذلك عند وصول عملية __reconciled من جهاز عضو غير مالك إلى جهاز المالك تُرفض وتُعزل
    await db.insert(
      'devices',
      {
        'id': 'DEV-MEMBER-1',
        'workspace_id': 'default',
        'name': 'جهاز عضو',
        'is_paired': 1,
        'is_owner': 0,
        'created_at': now.toIso8601String(),
        'updated_at': now.toIso8601String(),
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await db.insert(
      'sync_meta',
      {'key': 'workspaceMode', 'value': 'host'},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await db.insert(
      'sync_meta',
      {'key': 'ownerDeviceId', 'value': 'DEV-OWNER'},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await db.update(
      'devices',
      {'is_owner': 1},
      where: 'id = ?',
      whereArgs: ['DEV-OWNER'],
    );

    final appliedFromMember = await repo.applyRemoteOperation(
      db,
      SyncOperation(
        id: 'OP-MEMBER-RECONCILE',
        deviceId: 'DEV-MEMBER-1',
        workspaceId: 'default',
        userId: 2,
        entityType: EntityKind.item,
        entityId: '$itemId',
        opType: OpKind.update,
        version: 99,
        parentOpId: '',
        payload: {
          'id': itemId,
          'name': 'شاي أحمر',
          'quantity': 1.0,
          '__qty_changed': 1,
          '__reconciled': true,
          'updated_at': now.add(const Duration(hours: 2)).toIso8601String(),
        },
        deviceTime: now.add(const Duration(hours: 2)).toIso8601String(),
        timestamp: now.add(const Duration(hours: 2)).toIso8601String(),
        serverTime: '${now.add(const Duration(hours: 2)).millisecondsSinceEpoch}',
      ),
      ConflictResolver(),
    );
    expect(appliedFromMember, isFalse);
    expect(await qtyOf(itemId), 60.0);
  });

  test('٤ — رفض رسالة قديمة متأخرة من طمس رصيد أحدث بالاعتماد على server_time',
      () async {
    final itemId = await makeItem('قهوة عربية', 25);
    final tNew = now.add(const Duration(hours: 1));
    final tOld = now.subtract(const Duration(hours: 2));
    final tFuturePhoneClock = now.add(const Duration(days: 30));

    // تثبيت عملية أحدث موثقة بـ server_time من جهاز المالك
    final newerApplied = await repo.applyRemoteOperation(
      db,
      SyncOperation(
        id: 'OP-NEW-OWNER',
        deviceId: 'DEV-OWNER',
        workspaceId: 'default',
        userId: 1,
        entityType: EntityKind.item,
        entityId: '$itemId',
        opType: OpKind.update,
        version: 5,
        parentOpId: '',
        payload: {
          'id': itemId,
          'name': 'قهوة عربية',
          'quantity': 42.0,
          '__qty_changed': 1,
          'updated_at': tNew.toIso8601String(),
        },
        deviceTime: tNew.toIso8601String(),
        timestamp: tNew.toIso8601String(),
        serverTime: '${tNew.millisecondsSinceEpoch}',
      ),
      ConflictResolver(),
    );
    expect(newerApplied, isTrue);
    expect(await qtyOf(itemId), 42.0);

    // تسجيل جهاز مالك شريك لاختبار الترتيب عبر الأجهزة باستخدام server_time
    await db.insert(
      'devices',
      {
        'id': 'DEV-OWNER-2',
        'workspace_id': 'default',
        'name': 'جهاز المدير الثاني',
        'is_paired': 1,
        'is_owner': 1,
        'created_at': now.toIso8601String(),
        'updated_at': now.toIso8601String(),
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await db.insert(
      'sync_meta',
      {'key': 'coOwnerDeviceIds', 'value': 'DEV-OWNER,DEV-OWNER-2'},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );

    // أ) رسالة __reconciled متأخرة من مالك شريك بـ server_time أقدم لكن بساعة جوال متقدمة ونسخة أعلى (version: 99)
    final staleReconcileApplied = await repo.applyRemoteOperation(
      db,
      SyncOperation(
        id: 'OP-STALE-RECONCILE',
        deviceId: 'DEV-OWNER-2',
        workspaceId: 'default',
        userId: 1,
        entityType: EntityKind.item,
        entityId: '$itemId',
        opType: OpKind.update,
        version: 99,
        parentOpId: '',
        payload: {
          'id': itemId,
          'name': 'قهوة عربية',
          'quantity': 3.0,
          '__qty_changed': 1,
          '__reconciled': true,
          'updated_at': tFuturePhoneClock.toIso8601String(),
        },
        deviceTime: tFuturePhoneClock.toIso8601String(),
        timestamp: tFuturePhoneClock.toIso8601String(),
        serverTime: '${tOld.millisecondsSinceEpoch}',
      ),
      ConflictResolver(),
    );
    expect(staleReconcileApplied, isFalse);
    expect(await qtyOf(itemId), 42.0);

    // ب) رسالة __reconciled بلا server_time (ساعة جوال فقط في المستقبل) تُرفض أمام رصيد موثق بـ server_time
    final unverifiedReconcile = ConflictResolver().decide(
      incoming: SyncOperation(
        id: 'OP-NO-SERVER-TIME',
        deviceId: 'DEV-OWNER-2',
        workspaceId: 'default',
        userId: 1,
        entityType: EntityKind.item,
        entityId: '$itemId',
        opType: OpKind.update,
        version: 99,
        parentOpId: '',
        payload: const {
          'quantity': 0.0,
          '__reconciled': true,
        },
        deviceTime: tFuturePhoneClock.toIso8601String(),
        timestamp: tFuturePhoneClock.toIso8601String(),
        serverTime: null,
      ),
      exists: true,
      localVersion: 5,
      localLatest: SyncOperation(
        id: 'OP-NEW-OWNER',
        deviceId: 'DEV-OWNER',
        workspaceId: 'default',
        userId: 1,
        entityType: EntityKind.item,
        entityId: '$itemId',
        opType: OpKind.update,
        version: 5,
        parentOpId: '',
        payload: const {'quantity': 42.0},
        deviceTime: tNew.toIso8601String(),
        timestamp: tNew.toIso8601String(),
        serverTime: '${tNew.millisecondsSinceEpoch}',
      ),
    );
    expect(unverifiedReconcile, isFalse);

    // ج) رسالة __reconciled من المالك بـ server_time أحدث فعلياً تُقبل بنجاح
    final tNewest = now.add(const Duration(hours: 3));
    final freshOwnerApplied = await repo.applyRemoteOperation(
      db,
      SyncOperation(
        id: 'OP-FRESH-RECONCILE',
        deviceId: 'DEV-OWNER',
        workspaceId: 'default',
        userId: 1,
        entityType: EntityKind.item,
        entityId: '$itemId',
        opType: OpKind.update,
        version: 6,
        parentOpId: '',
        payload: {
          'id': itemId,
          'name': 'قهوة عربية',
          'quantity': 30.0,
          '__qty_changed': 1,
          '__reconciled': true,
          'updated_at': tNewest.toIso8601String(),
        },
        deviceTime: tNewest.toIso8601String(),
        timestamp: tNewest.toIso8601String(),
        serverTime: '${tNewest.millisecondsSinceEpoch}',
      ),
      ConflictResolver(),
    );
    expect(freshOwnerApplied, isTrue);
    expect(await qtyOf(itemId), 30.0);
  });

  test('٥ — اعتماد المدير ينفّذ لقطة الأمان المسبقة قبل تطبيق التعديلات',
      () async {
    final itemId = await makeItem('حليب مجفف', 50);
    await insertLegacySaleTx(itemId, 12);

    // عند managerApproved: false لا يُعدَّل شيء ولا تُؤخذ لقطة
    var snapshotCalled = false;
    final skipped = await repo.reconcileInventory(
      pushToCloud: false,
      managerApproved: false,
      onBeforeApply: () async {
        snapshotCalled = true;
      },
    );
    expect(skipped, 0);
    expect(snapshotCalled, isFalse);
    expect(await qtyOf(itemId), 50.0);

    // عند الاعتماد الصريح تُؤخذ لقطة الأمان أولاً ثم يُطبَّق التصحيح
    double qtyDuringSnapshot = -1;
    File? snapshotFile;
    final fixed = await repo.reconcileInventory(
      pushToCloud: false,
      managerApproved: true,
      onBeforeApply: () async {
        snapshotCalled = true;
        qtyDuringSnapshot = await qtyOf(itemId);
        snapshotFile = await BackupEngine.createSafetySnapshotBeforeRestore(
          repo,
          targetDir: tmp,
        );
      },
    );
    expect(fixed, 1);
    expect(snapshotCalled, isTrue);
    expect(qtyDuringSnapshot, 50.0,
        reason: 'لقطة الأمان يجب أن تُؤخذ قبل تعديل أي رصيد');
    expect(snapshotFile != null && await snapshotFile!.exists(), isTrue);
    expect(await qtyOf(itemId), 38.0);

    // توافق المسار الاختياري للبروتوكول على مستوى المنشأة
    expect(kWorkspaceLedgerProtocolPath, 'meta/ledger_protocol');
    final proto = WorkspaceLedgerProtocol.fromMap(null);
    expect(proto.minSchemaVersion, 1);
    expect(proto.mode, 'legacy_compatible');
  });
}
