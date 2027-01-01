// QA — (2026-09-22) سلامة تطبيق العمليات الواردة: FOREIGN KEY 787
//  FK    : فاتورة تصل قبل حسابها/صنفها لا تُسقط السحب (سجل مؤقت للآباء).
//  ORDER : فرز واعٍ بالتبعية (حسابات ← أصناف ← فواتير ← بنود، والحذف أخيراً).
//  OWNER : المالك لا يظهر له «بلا صلاحية» أبداً + صف صلاحيات فعّال.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/core/rbac.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/sync/apply_remote.dart';
import 'package:nexora_app/data/sync/cloud_firebase_transport.dart';
import 'package:nexora_app/data/sync/conflict_resolver.dart';
import 'package:nexora_app/data/sync/operation.dart';
import 'package:nexora_app/data/sync/sync_quarantine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Database testDb;
  late Repo repo;
  setUp(() async {
    testDb = await databaseFactory.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        singleInstance: false,
        onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON'),
      ),
    );
    await AppDatabase.createSchema(testDb);
    repo = Repo(databaseProvider: () async => testDb);
    await repo.initSyncInfra();
    repo.debugSetWorkspaceId('WS-QA');
  });

  tearDown(() async {
    await testDb.close();
  });

  SyncOperation op({
    required EntityKind kind,
    required OpKind type,
    required String id,
    required Map<String, Object?> payload,
  }) =>
      SyncOperation(
        id: 'op-${kind.name}-$id-${type.name}',
        deviceId: 'DEVICE-OTHER',
        workspaceId: 'WS-QA',
        userId: null,
        version: 1,
        parentOpId: '',
        timestamp: DateTime.now().toIso8601String(),
        entityType: kind,
        entityId: id,
        opType: type,
        payload: payload,
        deviceTime: DateTime.now().toIso8601String(),
      );

  test('FK-01 فاتورة قبل حسابها: لا 787 وتُعزل في الحجر الصحي بدون سجلات وهمية ثم تُطبَّق عند وصول الآباء', () async {
    final db = await repo.database;
    // لا يوجد حساب 77 أو صنف 555 محلياً — الفاتورة تصل أولاً (ترتيب عشوائي حقيقي).
    final txOp = op(
      kind: EntityKind.tx,
      type: OpKind.create,
      id: '900',
      payload: {
        'id': 900,
        'workspace_id': 'WS-QA',
        'account_id': 77,
        'type': 'sale',
        'amount': 1500,
        'currency': 'YER',
        'date': DateTime.now().toIso8601String(),
        'status': 'done',
        'sync_state': 'synced',
        'items': [
          {
            'id': 1,
            'workspace_id': 'WS-QA',
            'item_id': 555, // صنف غير موجود أيضاً
            'name': 'صنف وارد',
            'unit': 'حبة',
            'quantity': 2,
            'unit_price': 750,
            'total': 1500,
          }
        ],
      },
    );
    final ok = await db.transaction(
        (txn) => repo.applyRemoteOperation(txn, txOp, ConflictResolver()));
    expect(ok, isFalse, reason: 'العملية تُعزل في الحجر الصحي بانتظار الأب الحقيقي');

    expect(await db.query('transactions', where: 'id = ?', whereArgs: [900]), isEmpty);
    expect(await db.query('accounts', where: 'id = ?', whereArgs: [77]), isEmpty,
        reason: 'يُمنع إنشاء حساب مؤقت وهمي');
    expect(await db.query('items', where: 'id = ?', whereArgs: [555]), isEmpty,
        reason: 'يُمنع إنشاء صنف مؤقت وهمي');

    final q = await SyncQuarantineStore.pendingOps(db, workspaceId: 'WS-QA');
    expect(q, hasLength(1));
    expect(q.first['reason'], SyncQuarantineStore.kReasonMissingParentFk);

    // الآن يصل الحساب الحقيقي 77 والصنف الحقيقي 555
    await db.transaction((txn) => repo.applyRemoteOperation(
          txn,
          op(
            kind: EntityKind.account,
            type: OpKind.create,
            id: '77',
            payload: {
              'id': 77,
              'workspace_id': 'WS-QA',
              'name': 'عميل 77',
              'kind': 'customer',
              'notify_channel': 'none',
            },
          ),
          ConflictResolver(),
        ));
    await db.transaction((txn) => repo.applyRemoteOperation(
          txn,
          op(
            kind: EntityKind.item,
            type: OpKind.create,
            id: '555',
            payload: {
              'id': 555,
              'workspace_id': 'WS-QA',
              'name': 'صنف وارد',
              'sell_price': 750,
            },
          ),
          ConflictResolver(),
        ));

    final replayed = await SyncQuarantineStore.autoReplayResolvedQuarantine(
      repo,
      workspaceId: 'WS-QA',
    );
    expect(replayed, 1);

    final rows = await db.query('transactions', where: 'id = ?', whereArgs: [900]);
    expect(rows.length, 1, reason: 'الفاتورة أُدرجت بعد وصول الآباء');
    final lines =
        await db.query('transaction_items', where: 'tx_id = ?', whereArgs: [900]);
    expect(lines.length, 1, reason: 'بنود الفاتورة أُدرجت بالكامل');
    expect(await SyncQuarantineStore.countPending(db, workspaceId: 'WS-QA'), 0);
  });

  test('FK-02 الحساب الأصلي يصل لاحقاً فيُعاد تشغيل الفاتورة المعزولة تلقائياً', () async {
    final db = await repo.database;
    final okBefore = await db.transaction((txn) => repo.applyRemoteOperation(
        txn,
        op(
          kind: EntityKind.tx,
          type: OpKind.create,
          id: '901',
          payload: {
            'id': 901,
            'workspace_id': 'WS-QA',
            'account_id': 88,
            'type': 'sale',
            'amount': 10,
            'currency': 'YER',
            'date': DateTime.now().toIso8601String(),
          },
        ),
        ConflictResolver()));
    expect(okBefore, isFalse);
    expect(await db.query('accounts', where: 'id = ?', whereArgs: [88]), isEmpty);

    await db.transaction((txn) => repo.applyRemoteOperation(
        txn,
        op(
          kind: EntityKind.account,
          type: OpKind.create,
          id: '88',
          payload: {
            'id': 88,
            'workspace_id': 'WS-QA',
            'name': 'عميل حقيقي',
            'kind': 'customer',
            'notify_channel': 'none',
          },
        ),
        ConflictResolver()));

    final replayed = await SyncQuarantineStore.autoReplayResolvedQuarantine(
      repo,
      workspaceId: 'WS-QA',
    );
    expect(replayed, 1);

    final acc = await db.query('accounts', where: 'id = ?', whereArgs: [88]);
    expect(acc.first['name'], 'عميل حقيقي');
    final txRows = await db.query('transactions', where: 'id = ?', whereArgs: [901]);
    expect(txRows.length, 1);
  });

  test('CAT-DEDUP-01 تصنيف مكرر الاسم لا يرمي UNIQUE constraint failed', () async {
    final db = await repo.database;
    // إضافة تصنيف باسم معين
    await db.insert('item_categories', {
      'id': 10,
      'name': 'إلكترونيات',
      'created_at': DateTime.now().toIso8601String(),
      'updated_at': DateTime.now().toIso8601String(),
    });

    // وصول تصنيف بمعرف مختلف لكن بنفس الاسم من جهاز آخر
    final catOp = op(
      kind: EntityKind.itemCategory,
      type: OpKind.create,
      id: '20',
      payload: {
        'id': 20,
        'name': 'إلكترونيات',
        'created_at': DateTime.now().toIso8601String(),
        'updated_at': DateTime.now().toIso8601String(),
      },
    );

    final ok = await db.transaction(
        (txn) => repo.applyRemoteOperation(txn, catOp, ConflictResolver()));
    expect(ok, isTrue, reason: 'تم تطبيق العملية بنجاح ودون خطأ تعارض');

    final cat20 = await db.query('item_categories', where: 'id = ?', whereArgs: [20]);
    expect(cat20.length, 1);
    expect(cat20.first['name'], contains('إلكترونيات'));
  });

  test('ORDER-01 الفرز بالتبعية: آباء قبل أبناء والحذف أخيراً', () {
    final ops = [
      op(kind: EntityKind.tx, type: OpKind.create, id: '1', payload: {}),
      op(kind: EntityKind.item, type: OpKind.create, id: '2', payload: {}),
      op(kind: EntityKind.account, type: OpKind.delete_, id: '3', payload: {}),
      op(kind: EntityKind.account, type: OpKind.create, id: '4', payload: {}),
      op(kind: EntityKind.itemCategory, type: OpKind.create, id: '5',
          payload: {}),
    ];
    final sorted = sortOperationsByDependency(ops);
    expect(
      sorted.map((o) => o.entityId).toList(),
      ['4', '5', '2', '1', '3'],
      reason: 'حساب ← تصنيف ← صنف ← فاتورة، ثم الحذف أخيراً',
    );
  });

  test('OWNER-01 المالك بلا مستخدم: مدير كامل وصف صلاحيات فعّال', () async {
    final db = await repo.database;
    final devId = repo.requireDeviceId;
    await db.insert(
      'workspaces',
      {
        'id': 'WS-QA',
        'name': 'مساحة تحقق',
        'created_at': DateTime.now().toIso8601String(),
        'updated_at': DateTime.now().toIso8601String(),
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    // التهيئة تُنشئ صف الجهاز — نرفعه إلى مالك (is_owner=1).
    await db.update(
      'devices',
      {
        'workspace_id': 'WS-QA',
        'name': 'جهاز المدير',
        'is_paired': 1,
        'is_owner': 1,
        'revoked_at': '',
        'expelled_at': '',
      },
      where: 'id = ?',
      whereArgs: [devId],
    );
    await repo.setSetting('account.email', 'owner@qa.test');
    await repo.setSetting('account.type', 'enterprise');

    final me = await repo.currentUser();
    expect(me, isNotNull, reason: 'المالك لا يُقفل: لا شارة «بلا صلاحية»');
    expect(me!.role, UserRole.admin);
    final perms = await repo.effectivePermissions();
    expect(perms.isActive, isTrue);
    expect(perms.isAdmin, isTrue);
    expect(perms.canDeleteTx, isTrue);

    final rows =
        await db.query('user_permissions', where: 'user_email = ?', whereArgs: [
      'owner@qa.test'
    ]);
    expect(rows.length, 1, reason: 'صف الصلاحيات يُحقن تلقائياً');
    expect(rows.first['is_active'], 1);
    expect(rows.first['role'], 'admin');
  });

  test('OWNER-02 EffectivePermissions.owner صلاحيات كاملة', () {
    final p = EffectivePermissions.owner('a@b.test');
    expect(p.isAdmin && p.isActive && p.canViewReports, isTrue);
  });

  test('ORDER-02 تسلسل الاستيعاب الصارم: أقسام ← فئات ← أصناف', () {
    final ops = [
      op(kind: EntityKind.item, type: OpKind.create, id: 'item-1', payload: {}),
      op(kind: EntityKind.itemCategory, type: OpKind.create, id: 'cat-1', payload: {}),
      op(kind: EntityKind.section, type: OpKind.create, id: 'sec-1', payload: {}),
    ];
    final sorted = sortOperationsByDependency(ops);
    expect(
      sorted.map((o) => o.entityId).toList(),
      ['sec-1', 'cat-1', 'item-1'],
      reason: 'القسم أولاً ثم الفئة ثم الصنف/المنتج',
    );
  });

  test('CATALOG-SYNC-01 استيعاب صنف بفرز بدون قسم وافتراضات نشط وغير محذوف', () async {
    final db = await repo.database;
    final itemOp = op(
      kind: EntityKind.item,
      type: OpKind.create,
      id: '999',
      payload: {
        'id': 999,
        'name': 'منتج سحابي جديد',
        'buy_price': 100,
        'sell_price': 150,
      },
    );
    final ok = await db.transaction(
        (txn) => repo.applyRemoteOperation(txn, itemOp, ConflictResolver()));
    expect(ok, isTrue);

    final items = await repo.items();
    final item = items.firstWhere((i) => i.id == 999);
    expect(item.name, 'منتج سحابي جديد');
    expect(item.isDeleted, isFalse);
    expect(item.isActive, isTrue);
    expect(item.category, isEmpty);
    expect(item.categoryId, isNull);
  });

  test('DEVICES-FK-01 إدراج أو تحديث سجل جهاز بعد الموافقة على ربط العضو لا يرمي FOREIGN KEY 787', () async {
    final db = await repo.database;
    const newWsId = 'WS-MEMBER-JOIN-787';
    await AppDatabase.ensureWorkspaceRow(db, newWsId, name: 'منشأة العضو');

    // إدراج سجل جهاز يشير إلى workspace_id جديد أو user_id لم يصل بعد في الدلتا
    final now = DateTime.now().toIso8601String();
    await db.insert(
      'devices',
      {
        'id': 'DEV-MEMBER-787',
        'workspace_id': newWsId,
        'name': 'جهاز الكاشير',
        'is_paired': 1,
        'is_owner': 0,
        'user_id': 987654321,
        'revoked_at': '',
        'expelled_at': '',
        'created_at': now,
        'updated_at': now,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );

    final devRows = await db.query(
      'devices',
      where: 'id = ?',
      whereArgs: ['DEV-MEMBER-787'],
    );
    expect(devRows.length, 1);
    expect(devRows.first['workspace_id'], newWsId);

    final wsRows = await db.query(
      'workspaces',
      where: 'id = ?',
      whereArgs: [newWsId],
    );
    expect(wsRows.length, 1);
  });

  test('FK-03 القيم الفارغة والصفرية في المفاتيح الاختيارية (account_id / item_id في الفاتورة) تُطبع لـ NULL دون 787', () async {
    final db = await repo.database;
    final txOp = op(
      kind: EntityKind.tx,
      type: OpKind.create,
      id: '910',
      payload: {
        'id': 910,
        'workspace_id': 'WS-QA',
        'account_id': '',
        'from_id': '0',
        'to_id': 0,
        'type': 'sale',
        'amount': 500,
        'currency': 'YER',
        'date': DateTime.now().toIso8601String(),
        'items': [
          {
            'id': 9101,
            'workspace_id': 'WS-QA',
            'item_id': '',
            'name': 'خدمة سريعة',
            'unit': 'حبة',
            'quantity': 1,
            'unit_price': 500,
            'total': 500,
          },
          {
            'id': 9102,
            'workspace_id': 'WS-QA',
            'item_id': '0',
            'name': 'خدمة إضافية',
            'unit': 'حبة',
            'quantity': 1,
            'unit_price': 0,
            'total': 0,
          },
        ],
      },
    );
    final ok = await db.transaction(
      (txn) => repo.applyRemoteOperation(txn, txOp, ConflictResolver()),
    );
    expect(ok, isTrue);
    final tx = (await db.query('transactions', where: 'id = ?', whereArgs: [910])).single;
    expect(tx['account_id'], isNull);
    expect(tx['from_id'], isNull);
    expect(tx['to_id'], isNull);
    final lines = await db.query('transaction_items', where: 'tx_id = ?', whereArgs: [910]);
    expect(lines, hasLength(2));
    expect(lines.every((l) => l['item_id'] == null), isTrue);
  });

  test('FK-04 القيم الفارغة أو الناقصة في المفاتيح الإلزامية (stock_moves / warehouse_transfers) تُعزل في الحجر الصحي ولا ترمي 787', () async {
    final db = await repo.database;
    final badMoveEmpty = op(
      kind: EntityKind.stockMove,
      type: OpKind.create,
      id: '920',
      payload: {
        'id': 920,
        'workspace_id': 'WS-QA',
        'item_id': '',
        'kind': 'sale',
        'quantity': 1,
        'date': DateTime.now().toIso8601String(),
      },
    );
    final ok1 = await db.transaction(
      (txn) => repo.applyRemoteOperation(txn, badMoveEmpty, ConflictResolver()),
    );
    expect(ok1, isFalse);

    final badMoveMissing = op(
      kind: EntityKind.stockMove,
      type: OpKind.create,
      id: '921',
      payload: {
        'id': 921,
        'workspace_id': 'WS-QA',
        'kind': 'sale',
        'quantity': 1,
        'date': DateTime.now().toIso8601String(),
      },
    );
    final ok2 = await db.transaction(
      (txn) => repo.applyRemoteOperation(txn, badMoveMissing, ConflictResolver()),
    );
    expect(ok2, isFalse);

    final badTransferMissingWh = op(
      kind: EntityKind.warehouseTransfer,
      type: OpKind.create,
      id: '922',
      payload: {
        'id': 922,
        'workspace_id': 'WS-QA',
        'date': DateTime.now().toIso8601String(),
      },
    );
    final ok3 = await db.transaction(
      (txn) => repo.applyRemoteOperation(txn, badTransferMissingWh, ConflictResolver()),
    );
    expect(ok3, isFalse);

    final pending = await SyncQuarantineStore.pendingOps(db, workspaceId: 'WS-QA');
    expect(pending.length, greaterThanOrEqualTo(3));
    expect(
      pending.every((q) => q['reason'] == SyncQuarantineStore.kReasonMissingParentFk),
      isTrue,
    );
  });

  test('FK-05 item_categories.parent_id يعزل الفئة الفرعية قبل وصول الأب ويعالج الصفر/الفراغ/الحلقة الذاتية دون 787', () async {
    final db = await repo.database;
    final nowIso = DateTime.now().toIso8601String();

    // فئة فرعية تصل قبل فئتها الأب 401 -> تُعزل بأمان ثم تُعاد عند وصول الأب
    final childOp = op(
      kind: EntityKind.itemCategory,
      type: OpKind.create,
      id: '402',
      payload: {
        'id': 402,
        'workspace_id': 'WS-QA',
        'name': 'فرعي 402',
        'parent_id': 401,
        'created_at': nowIso,
        'updated_at': nowIso,
      },
    );
    final okChild = await db.transaction(
      (txn) => repo.applyRemoteOperation(txn, childOp, ConflictResolver()),
    );
    expect(okChild, isFalse);

    // حلقة ذاتية أو فراغ -> تطبيع آمن لـ NULL
    final selfLoopOp = op(
      kind: EntityKind.itemCategory,
      type: OpKind.create,
      id: '403',
      payload: {
        'id': 403,
        'workspace_id': 'WS-QA',
        'name': 'جذر 403',
        'parent_id': 403,
        'created_at': nowIso,
        'updated_at': nowIso,
      },
    );
    final okSelf = await db.transaction(
      (txn) => repo.applyRemoteOperation(txn, selfLoopOp, ConflictResolver()),
    );
    expect(okSelf, isTrue);
    final cat403 = (await db.query('item_categories', where: 'id = ?', whereArgs: [403])).single;
    expect(cat403['parent_id'], isNull);

    // وصول الأب 401 -> فك حجر الفرعي 402 وتطبيقه
    final parentOp = op(
      kind: EntityKind.itemCategory,
      type: OpKind.create,
      id: '401',
      payload: {
        'id': 401,
        'workspace_id': 'WS-QA',
        'name': 'رئيسي 401',
        'parent_id': '',
        'created_at': nowIso,
        'updated_at': nowIso,
      },
    );
    final okParent = await db.transaction(
      (txn) => repo.applyRemoteOperation(txn, parentOp, ConflictResolver()),
    );
    expect(okParent, isTrue);

    final replayed = await SyncQuarantineStore.autoReplayResolvedQuarantine(
      repo,
      workspaceId: 'WS-QA',
    );
    expect(replayed, 1);
    final cat402 = (await db.query('item_categories', where: 'id = ?', whereArgs: [402])).single;
    expect(cat402['parent_id'], 401);
  });

  test('FK-06 pharmacy_batches.drug_id قبل pharmacy_drugs يعزل ولا يرمي 787 ثم يطبق تلقائياً', () async {
    final db = await repo.database;
    final nowIso = DateTime.now().toIso8601String();
    final batchOp = op(
      kind: EntityKind.pharmacyBatch,
      type: OpKind.create,
      id: 'batch-1',
      payload: {
        'id': 'batch-1',
        'workspace_id': 'WS-QA',
        'drug_id': 'drug-1',
        'batch_no': 'B-100',
        'expiry_date': '2028-12-31',
        'base_units_qty': 10,
        'updated_at': nowIso,
      },
    );
    final okBatch = await db.transaction(
      (txn) => repo.applyRemoteOperation(txn, batchOp, ConflictResolver()),
    );
    expect(okBatch, isFalse);

    final drugOp = op(
      kind: EntityKind.pharmacyDrug,
      type: OpKind.create,
      id: 'drug-1',
      payload: {
        'id': 'drug-1',
        'workspace_id': 'WS-QA',
        'code': 'DRG-1',
        'trade_name': 'باراسيتامول',
        'scientific_name': 'Paracetamol',
        'updated_at': nowIso,
      },
    );
    final okDrug = await db.transaction(
      (txn) => repo.applyRemoteOperation(txn, drugOp, ConflictResolver()),
    );
    expect(okDrug, isTrue);

    final replayed = await SyncQuarantineStore.autoReplayResolvedQuarantine(
      repo,
      workspaceId: 'WS-QA',
    );
    expect(replayed, 1);
    final batchRows = await db.query('pharmacy_batches', where: 'id = ?', whereArgs: ['batch-1']);
    expect(batchRows, hasLength(1));
  });

  test('FK-07 OpKind.restore يحجز عند غياب الفاتورة الأم أو بنود الأصناف بدلاً من كسر 787', () async {
    final db = await repo.database;
    final nowIso = DateTime.now().toIso8601String();

    // 1) restore لبنود فاتورة دون وجود الفاتورة الأم محلياً ودون حمولة كافية -> حجز صحي
    final orphanRestore = op(
      kind: EntityKind.tx,
      type: OpKind.restore,
      id: '950',
      payload: {
        'id': 950,
        'items': [
          {
            'id': 9501,
            'name': 'صنف يتيم',
            'quantity': 1,
            'unit_price': 100,
            'total': 100,
          },
        ],
      },
    );
    final okOrphan = await db.transaction(
      (txn) => repo.applyRemoteOperation(txn, orphanRestore, ConflictResolver()),
    );
    expect(okOrphan, isFalse);

    // 2) restore لفاتورة موجودة لكنها تحمل بنداً لصنف مفقود محلياً -> حجز صحي دون 787
    await db.insert('transactions', {
      'id': 951,
      'workspace_id': 'WS-QA',
      'type': 'sale',
      'amount': 200,
      'currency': 'YER',
      'date': nowIso,
      'deleted_at': nowIso,
      'created_at': nowIso,
      'updated_at': nowIso,
    });
    final restoreMissingLineItem = op(
      kind: EntityKind.tx,
      type: OpKind.restore,
      id: '951',
      payload: {
        'id': 951,
        'deleted_at': '',
        'items': [
          {
            'id': 9511,
            'item_id': 999888,
            'name': 'صنف غائب',
            'quantity': 1,
            'unit_price': 200,
            'total': 200,
          },
        ],
      },
    );
    final okMissingItem = await db.transaction(
      (txn) => repo.applyRemoteOperation(
        txn,
        restoreMissingLineItem,
        ConflictResolver(),
      ),
    );
    expect(okMissingItem, isFalse);
    final tx951 = (await db.query('transactions', where: 'id = ?', whereArgs: [951])).single;
    expect('${tx951['deleted_at']}', isNotEmpty);
  });

  test('PULL-FK-ISO-01 عزل العملية السحابية المسببة لـ FK 787 دون إسقاط الدفعة أو تعطيل المؤشر', () async {
    final db = await repo.database;
    await AppDatabase.ensureWorkspaceRow(db, 'WS-QA', name: 'مساحة العزل');
    await repo.setSetting('sync.deviceId', 'DEV-LOCAL-PULL');

    // محاكاة قيد FK 787 مفاجئ على صف سحابي محدد (999787) أثناء السحب
    await db.execute('''
      CREATE TRIGGER IF NOT EXISTS qa_trigger_force_fk787
      BEFORE INSERT ON accounts
      WHEN NEW.id = 999787
      BEGIN
        SELECT RAISE(ABORT, 'FOREIGN KEY constraint failed (code 787)');
      END;
    ''');

    final ops = <String, Map<String, Object?>>{};
    final nowIso = DateTime.now().toIso8601String();
    ops['OP-GOOD-1'] = {
      'id': 'OP-GOOD-1',
      'device_id': 'DEV-PEER',
      'workspace_id': 'WS-QA',
      'entity_type': 'account',
      'entity_id': '801',
      'op_type': 'create',
      'version': 1,
      'parent_op_id': '',
      'payload': jsonEncode({
        'id': 801,
        'workspace_id': 'WS-QA',
        'name': 'عميل سليم 1',
        'kind': 'customer',
        'updated_at': nowIso,
      }),
      'device_time': nowIso,
      'timestamp': nowIso,
      'server_time': 1761000001000,
    };
    ops['OP-POISON-787'] = {
      'id': 'OP-POISON-787',
      'device_id': 'DEV-PEER',
      'workspace_id': 'WS-QA',
      'entity_type': 'account',
      'entity_id': '999787',
      'op_type': 'create',
      'version': 1,
      'parent_op_id': '',
      'payload': jsonEncode({
        'id': 999787,
        'workspace_id': 'WS-QA',
        'name': 'سجل مكسور 787',
        'kind': 'customer',
        'updated_at': nowIso,
      }),
      'device_time': nowIso,
      'timestamp': nowIso,
      'server_time': 1761000002000,
    };
    ops['OP-GOOD-2'] = {
      'id': 'OP-GOOD-2',
      'device_id': 'DEV-PEER',
      'workspace_id': 'WS-QA',
      'entity_type': 'account',
      'entity_id': '803',
      'op_type': 'create',
      'version': 1,
      'parent_op_id': '',
      'payload': jsonEncode({
        'id': 803,
        'workspace_id': 'WS-QA',
        'name': 'عميل سليم 2',
        'kind': 'customer',
        'updated_at': nowIso,
      }),
      'device_time': nowIso,
      'timestamp': nowIso,
      'server_time': 1761000003000,
    };

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      if (RegExp(r'^/workspaces/[^/]+/operations\.json$').hasMatch(req.uri.path) &&
          req.method == 'GET') {
        req.response.statusCode = 200;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode(ops));
        await req.response.close();
        return;
      }
      req.response.statusCode = 200;
      req.response.headers.contentType = ContentType.json;
      req.response.write('null');
      await req.response.close();
    });

    try {
      final transport = CloudFirebaseTransport(
        repo: repo,
        dbProvider: () async => db,
        backendUrl: 'http://127.0.0.1:${server.port}',
        workspaceId: 'WS-QA',
      );
      final applied = await transport.pull();
      expect(applied, 2, reason: 'العمليتان السليمتان يجب أن تُطبَّقا رغم تعثر العملية 999787');
      final qRows = await SyncQuarantineStore.pendingOps(db, workspaceId: 'WS-QA');
      expect(
        transport.lastPullMissingParentQuarantined,
        1,
        reason:
            'quarantine rows: ${qRows.map((r) => '${r['op_id']}:${r['reason']}:${r['missing_parent_table']}').toList()}',
      );

      expect(await db.query('accounts', where: 'id = ?', whereArgs: [801]), hasLength(1));
      expect(await db.query('accounts', where: 'id = ?', whereArgs: [803]), hasLength(1));
      expect(await db.query('accounts', where: 'id = ?', whereArgs: [999787]), isEmpty);

      expect(qRows.any((r) => r['op_id'] == 'OP-POISON-787'), isTrue);
      expect(await transport.getLastSyncedCursor(), 1761000003000);
    } finally {
      await server.close(force: true);
    }
  });
}
