import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexora_app/core/accounting.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/sync/apply_remote.dart';
import 'package:nexora_app/data/sync/conflict_resolver.dart';
import 'package:nexora_app/data/sync/operation.dart';
import 'package:nexora_app/data/sync/sync_queue.dart';
import 'package:nexora_app/ui/employees_screen.dart' show pickMatchingCashboxId;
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
    tmp = await Directory.systemTemp.createTemp('nexora_audit_409_412_');
    db = await databaseFactory.openDatabase(
      '${tmp.path}/audit_test.db',
      options: OpenDatabaseOptions(
        onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON'),
      ),
    );
    await AppDatabase.createSchema(db);
    repo = Repo(databaseProvider: () async => db);
    await repo.initSyncInfra();
  });

  tearDown(() async {
    await db.close();
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  group('Audit #1: استعادة السلة تعيد حركات الصناديق وتولّد عمليات المزامنة', () {
    test('restoreFromTrash تعيد cashbox_moves للعملية الأساسية وللفاتورة الجزئية مع الدفعة المرافقة', () async {
      final now = DateTime.now();
      final mainBox = (await repo.cashboxes(respectScope: false))
          .firstWhere((c) => c.isMain);
      final accId = await repo.saveAccount(
        Account(
          name: 'عميل سلة مهملات',
          kind: AccountKind.customer,
          createdAt: now,
          updatedAt: now,
        ),
      );

      // 1) عملية إيراد نقدي مباشرة مرتبطة بالصندوق الرئيسي
      final cashTxId = await repo.saveTx(
        Tx(
          accountId: accId,
          accountKind: AccountKind.customer,
          type: OpType.revenue,
          amount: 5000,
          currency: 'YER',
          cashboxId: mainBox.id,
          description: 'تحصيل مبيعات نقدية',
          date: now,
          createdAt: now,
          updatedAt: now,
        ),
      );
      var cb = (await repo.cashboxes(respectScope: false))
          .firstWhere((c) => c.id == mainBox.id);
      expect(cb.currentBalance, closeTo(5000.0, 0.001));

      await repo.deleteTx(cashTxId);
      cb = (await repo.cashboxes(respectScope: false))
          .firstWhere((c) => c.id == mainBox.id);
      expect(cb.currentBalance, closeTo(0.0, 0.001));

      final trashRows1 = await repo.trash();
      final txTrashId = trashRows1.first['id'] as int;
      await repo.restoreFromTrash(txTrashId);

      cb = (await repo.cashboxes(respectScope: false))
          .firstWhere((c) => c.id == mainBox.id);
      expect(cb.currentBalance, closeTo(5000.0, 0.001));

      final activeMoves1 = await db.query(
        'cashbox_moves',
        where: "tx_id = ? AND COALESCE(deleted_at,'') = ''",
        whereArgs: [cashTxId],
      );
      expect(activeMoves1.length, 1);

      final restoreMoveOps1 = await db.query(
        'operations',
        where: "entity_type = 'cashboxMove' AND op_type = 'restore' AND entity_id = ?",
        whereArgs: ['${activeMoves1.first['id']}'],
      );
      expect(restoreMoveOps1, isNotEmpty);

      // 2) فاتورة مبيعات جزئية مع دفعة مرافقة
      final partialTxId = await repo.saveTx(
        Tx(
          accountId: accId,
          accountKind: AccountKind.customer,
          type: OpType.debit,
          amount: 8000,
          currency: 'YER',
          cashboxId: mainBox.id,
          description: 'فاتورة مبيعات جزئية — عميل',
          notes: 'طريقة الدفع: جزئي',
          date: now,
          createdAt: now,
          updatedAt: now,
        ),
        companionTx: Tx(
          accountId: accId,
          accountKind: AccountKind.customer,
          type: OpType.inflow,
          amount: 2500,
          currency: 'YER',
          cashboxId: mainBox.id,
          docKind: 'sale_payment',
          description: 'دفعة مقدمة من فاتورة مبيعات',
          date: now,
          createdAt: now,
          updatedAt: now,
        ),
      );
      cb = (await repo.cashboxes(respectScope: false))
          .firstWhere((c) => c.id == mainBox.id);
      expect(cb.currentBalance, closeTo(7500.0, 0.001));

      await repo.deleteTx(partialTxId);
      cb = (await repo.cashboxes(respectScope: false))
          .firstWhere((c) => c.id == mainBox.id);
      expect(cb.currentBalance, closeTo(5000.0, 0.001));

      final trashRows2 = await repo.trash();
      await repo.restoreFromTrash(trashRows2.first['id'] as int);
      cb = (await repo.cashboxes(respectScope: false))
          .firstWhere((c) => c.id == mainBox.id);
      expect(cb.currentBalance, closeTo(7500.0, 0.001));
    });

    test('restoreFromTrash للسند المعتمد تعيد linkedTxId و cashbox_moves مع عمليات المزامنة', () async {
      final now = DateTime.now();
      final mainBox = (await repo.cashboxes(respectScope: false))
          .firstWhere((c) => c.isMain);
      final accId = await repo.saveAccount(
        Account(
          name: 'مورد سند صرف',
          kind: AccountKind.supplier,
          createdAt: now,
          updatedAt: now,
        ),
      );
      await repo.addManualCashboxMove(
        cashboxId: mainBox.id!,
        direction: 'in',
        amount: 10000,
        description: 'إيداع افتتاحي',
      );

      final vId = await repo.saveVoucher(
        Voucher(
          number: 'PV-RESTORE-1',
          kind: VoucherKind.payment,
          accountId: accId,
          amount: 3000,
          currency: 'YER',
          cashboxId: mainBox.id,
          statement: 'سند صرف للمورد',
          status: 'approved',
          date: now,
          createdAt: now,
          updatedAt: now,
        ),
      );
      var cb = (await repo.cashboxes(respectScope: false))
          .firstWhere((c) => c.id == mainBox.id);
      expect(cb.currentBalance, closeTo(7000.0, 0.001));

      final vRowBefore =
          (await db.query('vouchers', where: 'id = ?', whereArgs: [vId])).first;
      final linkedTxId = vRowBefore['tx_id'] as int;

      await repo.deleteVoucher(vId);
      cb = (await repo.cashboxes(respectScope: false))
          .firstWhere((c) => c.id == mainBox.id);
      expect(cb.currentBalance, closeTo(10000.0, 0.001));

      final trashRows = await repo.trash();
      await repo.restoreFromTrash(trashRows.first['id'] as int);

      cb = (await repo.cashboxes(respectScope: false))
          .firstWhere((c) => c.id == mainBox.id);
      expect(cb.currentBalance, closeTo(7000.0, 0.001));

      final txRestoreOps = await db.query(
        'operations',
        where: "entity_type = 'tx' AND op_type = 'restore' AND entity_id = ?",
        whereArgs: ['$linkedTxId'],
      );
      expect(txRestoreOps, isNotEmpty);

      final cbMoves = await db.query(
        'cashbox_moves',
        where: "tx_id = ? AND COALESCE(deleted_at,'') = ''",
        whereArgs: [linkedTxId],
      );
      expect(cbMoves.length, 1);

      final cbMoveRestoreOps = await db.query(
        'operations',
        where: "entity_type = 'cashboxMove' AND op_type = 'restore' AND entity_id = ?",
        whereArgs: ['${cbMoves.first['id']}'],
      );
      expect(cbMoveRestoreOps, isNotEmpty);
    });
  });

  group('Audit #2 & #3: حماية warehouse_stocks من تصادم المعرفات والتحويلات البعيدة', () {
    test('تضارب AUTOINCREMENT id=1 بين الأجهزة لا يمسح مخزون صنف آخر ويعزل المفاتيح المفقودة', () async {
      final now = DateTime.now();
      final wh1 = (await repo.defaultWarehouseId())!;
      final wh2 = await repo.saveWarehouse(
        Warehouse(
          name: 'مخزن 2',
          code: 'WH-2',
          createdAt: now,
          updatedAt: now,
        ),
      );
      final itemA = await repo.saveItem(
        Item(
          name: 'صنف أ',
          sku: 'ITEM-A',
          unit: 'حبة',
          buyPrice: 100,
          sellPrice: 150,
          quantity: 12,
          createdAt: now,
          updatedAt: now,
        ),
      );
      final itemB = await repo.saveItem(
        Item(
          name: 'صنف ب',
          sku: 'ITEM-B',
          unit: 'حبة',
          buyPrice: 200,
          sellPrice: 300,
          quantity: 5,
          createdAt: now,
          updatedAt: now,
        ),
      );

      // محاكاة صف محلي بمعرّف قديم id=1 للصنف A في المخزن الرئيسي
      await db.delete('warehouse_stocks', where: 'item_id = ?', whereArgs: [itemA]);
      await db.insert('warehouse_stocks', {
        'id': 1,
        'workspace_id': repo.requireWorkspaceId,
        'warehouse_id': wh1,
        'item_id': itemA,
        'quantity': 12.0,
        'min_quantity': 0.0,
        'updated_at': now.toIso8601String(),
      });

      final resolver = ConflictResolver();
      final nowIso = now.toIso8601String();

      // وصول عملية warehouseStock بعيدة من جهاز آخر تحمل id=1 لكنها تخص (wh2, itemB)!
      final remoteStockOp = SyncOperation(
        id: 'op-ws-collision-1',
        deviceId: 'REMOTE-DEV-1',
        workspaceId: repo.requireWorkspaceId,
        userId: null,
        entityType: EntityKind.warehouseStock,
        entityId: '1',
        opType: OpKind.create,
        version: 1,
        parentOpId: '',
        payload: {
          'id': 1,
          'workspace_id': repo.requireWorkspaceId,
          'warehouse_id': wh2,
          'item_id': itemB,
          'quantity': 7.0,
          'min_quantity': 1.0,
          'updated_at': nowIso,
        },
        deviceTime: nowIso,
        timestamp: nowIso,
      );

      await db.transaction((txn) async {
        final applied = await repo.applyRemoteOperation(txn, remoteStockOp, resolver);
        expect(applied, isTrue);
      });

      final rowA = await db.query(
        'warehouse_stocks',
        where: 'warehouse_id = ? AND item_id = ?',
        whereArgs: [wh1, itemA],
      );
      final rowB = await db.query(
        'warehouse_stocks',
        where: 'warehouse_id = ? AND item_id = ?',
        whereArgs: [wh2, itemB],
      );
      expect(rowA.length, 1);
      expect((rowA.first['quantity'] as num).toDouble(), closeTo(12.0, 0.001));
      expect(rowB.length, 1);
      expect((rowB.first['quantity'] as num).toDouble(), closeTo(7.0, 0.001));
      expect(rowB.first['id'], isNot(1));

      // عملية warehouseTransfer مستقلة دون __stock_synced تعدل المخزنين والإجمالي تلقائياً
      // مع تعقيم qty=0 -> 1.0 لمنع CHECK (qty > 0)
      final standaloneTransferOp = SyncOperation(
        id: 'op-tr-standalone-1',
        deviceId: 'REMOTE-DEV-LEGACY',
        workspaceId: repo.requireWorkspaceId,
        userId: null,
        entityType: EntityKind.warehouseTransfer,
        entityId: '990011',
        opType: OpKind.create,
        version: 1,
        parentOpId: '',
        payload: {
          'id': 990011,
          'workspace_id': repo.requireWorkspaceId,
          'number': 'TR-REMOTE-1',
          'from_warehouse_id': wh1,
          'to_warehouse_id': wh2,
          'status': 'completed',
          'date': nowIso,
          'items': [
            {
              'item_id': itemA,
              'item_name': 'صنف أ',
              'qty': 4.0,
              'unit': 'حبة',
              'unit_factor': 1.0,
            },
            {
              'item_id': itemB,
              'item_name': 'صنف ب',
              'qty': 0.0, // سيتم تعقيمه إلى 1.0 دون كسر قيد CHECK (qty > 0)
              'unit': 'حبة',
              'unit_factor': 1.0,
            },
          ],
        },
        deviceTime: nowIso,
        timestamp: nowIso,
      );

      await db.transaction((txn) async {
        final applied =
            await repo.applyRemoteOperation(txn, standaloneTransferOp, resolver);
        expect(applied, isTrue);
      });

      final wh1A = await db.query(
        'warehouse_stocks',
        where: 'warehouse_id = ? AND item_id = ?',
        whereArgs: [wh1, itemA],
      );
      final wh2A = await db.query(
        'warehouse_stocks',
        where: 'warehouse_id = ? AND item_id = ?',
        whereArgs: [wh2, itemA],
      );
      expect((wh1A.first['quantity'] as num).toDouble(), closeTo(8.0, 0.001));
      expect((wh2A.first['quantity'] as num).toDouble(), closeTo(4.0, 0.001));

      // تحويل يحمل __stock_synced: 1 لا يخصم/يضيف مرة ثانية
      final syncedTransferOp = SyncOperation(
        id: 'op-tr-synced-2',
        deviceId: 'REMOTE-DEV-1',
        workspaceId: repo.requireWorkspaceId,
        userId: null,
        entityType: EntityKind.warehouseTransfer,
        entityId: '990012',
        opType: OpKind.create,
        version: 1,
        parentOpId: '',
        payload: {
          'id': 990012,
          'workspace_id': repo.requireWorkspaceId,
          'number': 'TR-REMOTE-2',
          'from_warehouse_id': wh1,
          'to_warehouse_id': wh2,
          'status': 'completed',
          '__stock_synced': 1,
          'date': nowIso,
          'items': [
            {
              'item_id': itemA,
              'item_name': 'صنف أ',
              'qty': 3.0,
              'unit': 'حبة',
              'unit_factor': 1.0,
            },
          ],
        },
        deviceTime: nowIso,
        timestamp: nowIso,
      );

      await db.transaction((txn) async {
        final applied =
            await repo.applyRemoteOperation(txn, syncedTransferOp, resolver);
        expect(applied, isTrue);
      });
      final wh1AAfter = await db.query(
        'warehouse_stocks',
        where: 'warehouse_id = ? AND item_id = ?',
        whereArgs: [wh1, itemA],
      );
      expect((wh1AAfter.first['quantity'] as num).toDouble(), closeTo(8.0, 0.001));

      // تحويل يحمل item_id غير موجود يُعزل في sync_quarantine بدل انهيار SQLite FK
      final orphanTransferOp = SyncOperation(
        id: 'op-tr-orphan-3',
        deviceId: 'REMOTE-DEV-1',
        workspaceId: repo.requireWorkspaceId,
        userId: null,
        entityType: EntityKind.warehouseTransfer,
        entityId: '990013',
        opType: OpKind.create,
        version: 1,
        parentOpId: '',
        payload: {
          'id': 990013,
          'workspace_id': repo.requireWorkspaceId,
          'number': 'TR-REMOTE-3',
          'from_warehouse_id': wh1,
          'to_warehouse_id': wh2,
          'status': 'completed',
          'date': nowIso,
          'items': [
            {
              'item_id': 777888999,
              'item_name': 'صنف غير موجود بعد',
              'qty': 2.0,
            },
          ],
        },
        deviceTime: nowIso,
        timestamp: nowIso,
      );

      await db.transaction((txn) async {
        final applied =
            await repo.applyRemoteOperation(txn, orphanTransferOp, resolver);
        expect(applied, isFalse);
      });
      final qRows = await db.query(
        'sync_quarantine',
        where: 'op_id = ?',
        whereArgs: ['op-tr-orphan-3'],
      );
      expect(qRows.length, 1);
      expect(qRows.first['missing_parent_table'], 'items');
    });
  });

  group('Audit #4 & مسح الانضمام: عزل workspace_id في ERP و migrateToV35 و wipeLocalDataForJoin', () {
    test('عزل expenseCategories و expenseBreakdown و migrateToV35 وتصفير جداول v35 عند wipeLocalDataForJoin', () async {
      final now = DateTime.now();
      final ws1 = repo.requireWorkspaceId;
      await db.insert('expense_categories', {
        'id': 990101,
        'workspace_id': 'other_ws_isolated',
        'name': 'مصروف منشأة أخرى',
        'monthly_budget': 5000,
        'active': 1,
        'deleted_at': '',
        'created_at': now.toIso8601String(),
        'updated_at': now.toIso8601String(),
      });
      final cats = await repo.expenseCategories();
      expect(cats.any((c) => c.name == 'مصروف منشأة أخرى'), isFalse);

      // الترحيل لمنشأة ثانية لا يتلوث ببيانات المنشأة الأولى ولا يتركها بلا بذر
      await AppDatabase.migrateToV35(db, workspaceId: 'ws_second_tenant');
      final ws2Boxes = await db.query(
        'cashboxes',
        where: 'workspace_id = ?',
        whereArgs: ['ws_second_tenant'],
      );
      expect(ws2Boxes, isNotEmpty);

      // إضافة سجلات ERP ثم استدعاء wipeLocalDataForJoin يجب أن يصفر كافة جداول v35 التسعة
      await repo.saveEmployee(
        Employee(
          name: 'موظف قبل الانضمام',
          baseSalary: 60000,
          createdAt: now,
          updatedAt: now,
        ),
      );
      expect(
        (await db.query('employees', where: 'workspace_id = ?', whereArgs: [ws1]))
            .length,
        1,
      );
      await repo.wipeLocalDataForJoin();
      for (final tbl in const [
        'cashboxes',
        'cashbox_moves',
        'expense_categories',
        'warehouses',
        'warehouse_stocks',
        'warehouse_transfers',
        'warehouse_transfer_items',
        'employees',
        'employee_ledger',
      ]) {
        final rows = await db.query(tbl);
        expect(rows, isEmpty, reason: 'Table $tbl must be wiped on join');
      }
    });
  });

  group('Audit #5, #8, #10: الرواتب الصفرية والطابور وتحديد الفاعل', () {
    test('تسوية راتب بصافي صفر (netPaid == 0) لا تسجل cashbox_id وترفض القيم السالبة', () async {
      final now = DateTime.now();
      final mainBox = (await repo.cashboxes(respectScope: false))
          .firstWhere((c) => c.isMain);
      final empId = await repo.saveEmployee(
        Employee(
          name: 'موظف تسوية سلفة',
          baseSalary: 50000,
          currency: 'YER',
          createdAt: now,
          updatedAt: now,
        ),
      );

      await expectLater(
        repo.payEmployeeSalary(
          employeeId: empId,
          periodMonth: '2026-12',
          bonus: -100,
          cashboxId: mainBox.id,
        ),
        throwsA(isA<StateError>()),
      );

      await repo.addEmployeeLedgerEntry(
        employeeId: empId,
        kind: EmployeeLedgerKind.advance,
        amount: 50000,
        currency: 'YER',
      );
      final res = await repo.payEmployeeSalary(
        employeeId: empId,
        periodMonth: '2026-12',
        advanceDeduction: 50000,
        cashboxId: mainBox.id,
      );
      expect(res.netPaid, closeTo(0.0, 0.001));

      final rows = await db.query(
        'employee_ledger',
        where: 'id = ?',
        whereArgs: [res.salaryEntryId],
      );
      expect(rows.length, 1);
      expect(rows.first['cashbox_id'], isNull);
      expect(rows.first['tx_id'], isNull);
    });

    test('SyncQueueOps.pickPending تؤخّر العمليات المتعثرة (attempts >= 3) خلف الجديدة', () async {
      final tOld = DateTime(2026, 1, 1, 10, 0).toIso8601String();
      final tNew = DateTime(2026, 1, 1, 12, 0).toIso8601String();
      for (final entry in [
        ('op-poison-old', tOld, 4),
        ('op-fresh-new', tNew, 0),
      ]) {
        await db.insert('operations', {
          'id': entry.$1,
          'device_id': repo.requireDeviceId,
          'workspace_id': repo.requireWorkspaceId,
          'user_id': null,
          'entity_type': 'tx',
          'entity_id': entry.$1,
          'op_type': 'create',
          'version': 1,
          'parent_op_id': '',
          'payload': jsonEncode({'id': entry.$1}),
          'device_time': entry.$2,
          'server_time': '',
          'timestamp': entry.$2,
          'synced': 0,
          'is_synced': 0,
          'is_pre_snapshot': 0,
        });
        await db.insert('sync_queue', {
          'operation_id': entry.$1,
          'status': 'pending',
          'target': 'cloud',
          'attempts': entry.$3,
          'last_error': '',
          'next_try_at': '',
          'created_at': entry.$2,
          'updated_at': entry.$2,
        });
      }

      final picked = await SyncQueueOps(db).pickPending(limit: 1);
      expect(picked.length, 1);
      expect(picked.first['operation_id'], 'op-fresh-new');
    });

    test('حفظ حركة صندوق يدوية يستنتج معرف المستخدم من devices.user_id حتى عند غياب is_me = 1', () async {
      final now = DateTime.now();
      final uid = await repo.saveUser(
        AppUser(
          name: 'محاسب مرتبط بالجهاز',
          email: 'linked@erp.test',
          role: UserRole.admin,
          permissions: defaultPerms(UserRole.admin),
          isMe: false,
          createdAt: now,
          updatedAt: now,
        ),
      );
      await db.update('users', {'is_me': 0});
      await db.insert(
        'devices',
        {
          'id': repo.requireDeviceId,
          'workspace_id': repo.requireWorkspaceId,
          'name': 'جهاز مرتبط',
          'platform': 'android',
          'is_paired': 1,
          'is_owner': 1,
          'user_id': uid,
          'revoked_at': '',
          'expelled_at': '',
          'created_at': now.toIso8601String(),
          'updated_at': now.toIso8601String(),
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );

      final mainBox = (await repo.cashboxes(respectScope: false))
          .firstWhere((c) => c.isMain);
      final mvId = await repo.addManualCashboxMove(
        cashboxId: mainBox.id!,
        direction: 'in',
        amount: 250,
        description: 'اختبار استنتاج المستخدم الفاعل',
      );
      final mvRows = await db.query(
        'cashbox_moves',
        where: 'id = ?',
        whereArgs: [mvId],
      );
      expect(mvRows.first['created_by_user_id'], uid);
    });
  });

  group('Report 2 — #1 & عزل المنشآت في ERP', () {
    test('حذف بند مصروف/صندوق/مخزن/موظف لا يمس سجلات منشأة أخرى ويرفض التحويل العابر للمنشآت', () async {
      final now = DateTime.now().toIso8601String();
      await db.insert('expense_categories', {
        'id': 880101,
        'workspace_id': 'other_ws_isolated',
        'name': 'مصروف منشأة معزولة',
        'monthly_budget': 1000,
        'active': 1,
        'deleted_at': '',
        'created_at': now,
        'updated_at': now,
      });
      await db.insert('cashboxes', {
        'id': 880102,
        'workspace_id': 'other_ws_isolated',
        'name': 'صندوق معزول',
        'kind': 'drawer',
        'currency': 'YER',
        'opening_balance': 5000,
        'is_main': 0,
        'active': 1,
        'deleted_at': '',
        'created_at': now,
        'updated_at': now,
      });
      await db.insert('warehouses', {
        'id': 880103,
        'workspace_id': 'other_ws_isolated',
        'name': 'مخزن معزول',
        'code': 'ISO-1',
        'is_default': 0,
        'active': 1,
        'deleted_at': '',
        'created_at': now,
        'updated_at': now,
      });
      await db.insert('employees', {
        'id': 880104,
        'workspace_id': 'other_ws_isolated',
        'name': 'موظف معزول',
        'base_salary': 40000,
        'currency': 'YER',
        'active': 1,
        'deleted_at': '',
        'created_at': now,
        'updated_at': now,
      });

      await repo.deleteExpenseCategory(880101);
      await repo.deleteCashbox(880102);
      await repo.deleteWarehouse(880103);
      await repo.deleteEmployee(880104);

      expect(
        (await db.query('expense_categories', where: 'id = ?', whereArgs: [880101]))
            .first['deleted_at'],
        '',
      );
      expect(
        (await db.query('cashboxes', where: 'id = ?', whereArgs: [880102]))
            .first['deleted_at'],
        '',
      );
      expect(
        (await db.query('warehouses', where: 'id = ?', whereArgs: [880103]))
            .first['deleted_at'],
        '',
      );
      expect(
        (await db.query('employees', where: 'id = ?', whereArgs: [880104]))
            .first['deleted_at'],
        '',
      );

      final mainBox = (await repo.cashboxes(respectScope: false))
          .firstWhere((c) => c.isMain);
      await repo.addManualCashboxMove(
        cashboxId: mainBox.id!,
        direction: 'in',
        amount: 2000,
      );
      await expectLater(
        repo.transferBetweenCashboxes(
          fromCashboxId: mainBox.id!,
          toCashboxId: 880102,
          amount: 100,
        ),
        throwsA(isA<StateError>()),
      );
    });
  });

  group('Report 2 — #2: مسح voucher_id و shift_id المتقادمين في cashbox_moves', () {
    test('تحديث عملية مالية بدون سند/وردية يفرّغ voucher_id و shift_id القديمة في cashbox_moves', () async {
      final now = DateTime.now();
      final mainBox = (await repo.cashboxes(respectScope: false))
          .firstWhere((c) => c.isMain);
      final cb2Id = await repo.saveCashbox(
        Cashbox(
          name: 'صندوق ثاني',
          currency: 'YER',
          createdAt: now,
          updatedAt: now,
        ),
      );
      final accId = await repo.saveAccount(
        Account(
          name: 'عميل سند معتمد',
          kind: AccountKind.customer,
          createdAt: now,
          updatedAt: now,
        ),
      );

      final voucherId = await repo.saveVoucher(
        Voucher(
          number: 'V-R2-01',
          kind: VoucherKind.receipt,
          accountId: accId,
          amount: 1500,
          currency: 'YER',
          statement: 'سند قبض',
          status: 'approved',
          cashboxId: mainBox.id,
          date: now,
          createdAt: now,
          updatedAt: now,
        ),
      );

      final vRow = (await db.query(
        'vouchers',
        where: 'id = ?',
        whereArgs: [voucherId],
        limit: 1,
      ))
          .first;
      final linkedTxId = (vRow['tx_id'] as num).toInt();

      var moves = await db.query(
        'cashbox_moves',
        where: "tx_id = ? AND COALESCE(deleted_at,'') = ''",
        whereArgs: [linkedTxId],
      );
      expect(moves.length, 1);
      expect(moves.first['voucher_id'], voucherId);

      // تصفير shift_id على المعاملة وترك قيمة shift_id قديمة في الحركة للتحقق من تنظيفهما معاً
      await db.update(
        'transactions',
        {'shift_id': null},
        where: 'id = ?',
        whereArgs: [linkedTxId],
      );
      await db.update(
        'cashbox_moves',
        {'shift_id': 998877},
        where: 'id = ?',
        whereArgs: [moves.first['id']],
      );

      final txRow = (await db.query(
        'transactions',
        where: 'id = ?',
        whereArgs: [linkedTxId],
        limit: 1,
      ))
          .first;
      await repo.saveTx(
        Tx.fromMap(txRow).copyWith(
          cashboxId: cb2Id,
          description: 'إعادة ربط بصندوق آخر بدون سند',
        ),
      );

      moves = await db.query(
        'cashbox_moves',
        where: "tx_id = ? AND COALESCE(deleted_at,'') = ''",
        whereArgs: [linkedTxId],
      );
      expect(moves.length, 1);
      expect(moves.first['cashbox_id'], cb2Id);
      expect(moves.first['voucher_id'], isNull);
      expect(moves.first['shift_id'], isNull);
    });
  });

  group('Report 2 — #3 & #4: المزامنة الواردة لحذف tx واستعادتها وتحديث cashbox_moves', () {
    test('حذف واستعادة tx واردان يحدّثان cashbox_moves مع احترام الحذف المستقل الأحدث للحركة', () async {
      final now = DateTime.now();
      final mainBox = (await repo.cashboxes(respectScope: false))
          .firstWhere((c) => c.isMain);
      final accId = await repo.saveAccount(
        Account(
          name: 'عميل مزامنة نقدية',
          kind: AccountKind.customer,
          createdAt: now,
          updatedAt: now,
        ),
      );
      final txId = await repo.saveTx(
        Tx(
          accountId: accId,
          accountKind: AccountKind.customer,
          type: OpType.revenue,
          amount: 3000,
          currency: 'YER',
          cashboxId: mainBox.id,
          description: 'بيع نقدي للمزامنة',
          date: now,
          createdAt: now,
          updatedAt: now,
        ),
      );

      var cb = (await repo.cashboxes(respectScope: false))
          .firstWhere((c) => c.id == mainBox.id);
      expect(cb.currentBalance, closeTo(3000.0, 0.001));

      final resolver = ConflictResolver();
      final tDel = now.add(const Duration(seconds: 2)).toIso8601String();
      await db.transaction((txn) async {
        await repo.applyRemoteOperation(
          txn,
          SyncOperation(
            id: 'op-r2-tx-del-1',
            deviceId: 'peer_dev',
            workspaceId: repo.requireWorkspaceId,
            userId: null,
            entityType: EntityKind.tx,
            entityId: '$txId',
            opType: OpKind.delete_,
            version: 2,
            parentOpId: '',
            payload: {'id': txId},
            deviceTime: tDel,
            timestamp: tDel,
          ),
          resolver,
        );
      });

      var txRows = await db.query('transactions', where: 'id = ?', whereArgs: [txId]);
      expect('${txRows.first['deleted_at']}'.trim(), isNotEmpty);
      var mvRows = await db.query('cashbox_moves', where: 'tx_id = ?', whereArgs: [txId]);
      expect(mvRows.length, 1);
      expect('${mvRows.first['deleted_at']}'.trim(), isNotEmpty);
      cb = (await repo.cashboxes(respectScope: false))
          .firstWhere((c) => c.id == mainBox.id);
      expect(cb.currentBalance, closeTo(0.0, 0.001));

      final tRest = now.add(const Duration(seconds: 4)).toIso8601String();
      await db.transaction((txn) async {
        await repo.applyRemoteOperation(
          txn,
          SyncOperation(
            id: 'op-r2-tx-rest-1',
            deviceId: 'peer_dev',
            workspaceId: repo.requireWorkspaceId,
            userId: null,
            entityType: EntityKind.tx,
            entityId: '$txId',
            opType: OpKind.restore,
            version: 3,
            parentOpId: 'op-r2-tx-del-1',
            payload: {...txRows.first, 'deleted_at': ''},
            deviceTime: tRest,
            timestamp: tRest,
          ),
          resolver,
        );
      });

      txRows = await db.query('transactions', where: 'id = ?', whereArgs: [txId]);
      expect('${txRows.first['deleted_at'] ?? ''}'.trim(), isEmpty);
      mvRows = await db.query('cashbox_moves', where: 'tx_id = ?', whereArgs: [txId]);
      expect('${mvRows.first['deleted_at'] ?? ''}'.trim(), isEmpty);
      cb = (await repo.cashboxes(respectScope: false))
          .firstWhere((c) => c.id == mainBox.id);
      expect(cb.currentBalance, closeTo(3000.0, 0.001));

      // وجود عملية حذف مستقلة أحدث على حركة الصندوق يمنع إحياءها عند استعادة العملية
      final moveId = mvRows.first['id'];
      final tDel2 = now.add(const Duration(seconds: 6)).toIso8601String();
      final tRest2 = now.add(const Duration(seconds: 10)).toIso8601String();
      final tIndepDel = now.add(const Duration(seconds: 30)).toIso8601String();
      await db.transaction((txn) async {
        await repo.applyRemoteOperation(
          txn,
          SyncOperation(
            id: 'op-r2-tx-del-2',
            deviceId: 'peer_dev',
            workspaceId: repo.requireWorkspaceId,
            userId: null,
            entityType: EntityKind.tx,
            entityId: '$txId',
            opType: OpKind.delete_,
            version: 4,
            parentOpId: '',
            payload: {'id': txId},
            deviceTime: tDel2,
            timestamp: tDel2,
          ),
          resolver,
        );
      });
      await db.insert('operations', {
        'id': 'op-r2-move-indep-del',
        'device_id': 'peer_dev',
        'workspace_id': repo.requireWorkspaceId,
        'entity_type': 'cashboxMove',
        'entity_id': '$moveId',
        'op_type': 'delete_',
        'version': 1,
        'parent_op_id': '',
        'payload': jsonEncode({'id': moveId}),
        'device_time': tIndepDel,
        'server_time': '${now.add(const Duration(seconds: 30)).millisecondsSinceEpoch}',
        'timestamp': tIndepDel,
        'synced': 1,
        'is_synced': 1,
        'is_pre_snapshot': 0,
      });
      await db.transaction((txn) async {
        await repo.applyRemoteOperation(
          txn,
          SyncOperation(
            id: 'op-r2-tx-rest-2',
            deviceId: 'peer_dev',
            workspaceId: repo.requireWorkspaceId,
            userId: null,
            entityType: EntityKind.tx,
            entityId: '$txId',
            opType: OpKind.restore,
            version: 5,
            parentOpId: 'op-r2-tx-del-2',
            payload: {...txRows.first, 'deleted_at': ''},
            deviceTime: tRest2,
            timestamp: tRest2,
          ),
          resolver,
        );
      });
      mvRows = await db.query('cashbox_moves', where: 'id = ?', whereArgs: [moveId]);
      expect('${mvRows.first['deleted_at']}'.trim(), isNotEmpty);
    });
  });

  group('Report 2 — #5, #6, #7: مطابقة عملة صندوق الموظف وحماية الصناديق من السالب', () {
    test('pickMatchingCashboxId يطابق عملة الموظف ومنع السحب والتحويل بما يتجاوز الرصيد', () async {
      final now = DateTime.now();
      final mainBox = (await repo.cashboxes(respectScope: false))
          .firstWhere((c) => c.isMain);
      final usdBoxId = await repo.saveCashbox(
        Cashbox(
          name: 'خزينة الدولار',
          currency: 'USD',
          createdAt: now,
          updatedAt: now,
        ),
      );
      final boxes = await repo.cashboxes(respectScope: false);
      expect(pickMatchingCashboxId(boxes, 'USD'), usdBoxId);
      expect(pickMatchingCashboxId(boxes, 'SAR'), boxes.first.id);
      expect(pickMatchingCashboxId(const <Cashbox>[], 'USD'), isNull);

      await repo.addManualCashboxMove(
        cashboxId: mainBox.id!,
        direction: 'in',
        amount: 100,
      );

      await expectLater(
        repo.addManualCashboxMove(
          cashboxId: mainBox.id!,
          direction: 'out',
          amount: 500,
        ),
        throwsA(isA<StateError>()),
      );
      await expectLater(
        repo.transferBetweenCashboxes(
          fromCashboxId: mainBox.id!,
          toCashboxId: usdBoxId,
          amount: 500,
        ),
        throwsA(isA<StateError>()),
      );

      var refreshedMain = (await repo.cashboxes(respectScope: false))
          .firstWhere((c) => c.id == mainBox.id);
      expect(refreshedMain.currentBalance, closeTo(100.0, 0.001));

      // مع allowNegative = true يُسمح استثنائياً
      await repo.addManualCashboxMove(
        cashboxId: mainBox.id!,
        direction: 'out',
        amount: 150,
        allowNegative: true,
      );
      refreshedMain = (await repo.cashboxes(respectScope: false))
          .firstWhere((c) => c.id == mainBox.id);
      expect(refreshedMain.currentBalance, closeTo(-50.0, 0.001));
    });
  });

  group('Report 2 — #8 & #9: حماية حذف المخزن بالرصيد السالب واحتساب المخازن المعطّلة', () {
    test('deleteWarehouse يرفض الرصيد السالب والمتعادل و _adjustWarehouseStockInTxn يحسب active=0', () async {
      final now = DateTime.now();
      final itemId = await repo.saveItem(
        Item(
          name: 'صنف مخزن متعدد',
          quantity: 8,
          createdAt: now,
          updatedAt: now,
        ),
      );
      final item2Id = await repo.saveItem(
        Item(
          name: 'صنف ثاني للتعادل',
          quantity: 0,
          createdAt: now,
          updatedAt: now,
        ),
      );
      final mainWhId = (await repo.defaultWarehouseId())!;
      final whNegId = await repo.saveWarehouse(
        Warehouse(name: 'مخزن سالب', createdAt: now, updatedAt: now),
      );
      final whActive2Id = await repo.saveWarehouse(
        Warehouse(name: 'مخزن نشط ٢', createdAt: now, updatedAt: now),
      );
      final whDisabledId = await repo.saveWarehouse(
        Warehouse(
          name: 'مخزن معطل',
          active: false,
          createdAt: now,
          updatedAt: now,
        ),
      );

      // حالة 1: رصيد سالب (-50) في مخزن مستقل
      await db.insert('warehouse_stocks', {
        'id': 771001,
        'workspace_id': repo.requireWorkspaceId,
        'warehouse_id': whNegId,
        'item_id': item2Id,
        'quantity': -50.0,
        'min_quantity': 0.0,
        'updated_at': now.toIso8601String(),
      });
      await expectLater(
        repo.deleteWarehouse(whNegId),
        throwsA(isA<StateError>()),
      );

      // حالة 2: رصيد +10 و -10 (مجموع جبري 0 لكن حركة فعلية 20) يجب أن يرفض الحذف أيضاً
      await db.update(
        'warehouse_stocks',
        {'quantity': -10.0},
        where: 'id = ?',
        whereArgs: [771001],
      );
      await db.insert('warehouse_stocks', {
        'id': 771002,
        'workspace_id': repo.requireWorkspaceId,
        'warehouse_id': whNegId,
        'item_id': itemId,
        'quantity': 10.0,
        'min_quantity': 0.0,
        'updated_at': now.toIso8601String(),
      });
      await expectLater(
        repo.deleteWarehouse(whNegId),
        throwsA(isA<StateError>()),
      );

      // اختبار #9: مخزن معطّل يحتوي 10 وحدات + الرئيسي 8 + الثاني 4 = 22
      final itemSingleId = await repo.saveItem(
        Item(
          name: 'صنف بمخزن معطل',
          quantity: 12,
          createdAt: now,
          updatedAt: now,
        ),
      );
      await db.insert('warehouse_stocks', {
        'id': 771010,
        'workspace_id': repo.requireWorkspaceId,
        'warehouse_id': mainWhId,
        'item_id': itemSingleId,
        'quantity': 8.0,
        'min_quantity': 0.0,
        'updated_at': now.toIso8601String(),
      });
      await db.insert('warehouse_stocks', {
        'id': 771011,
        'workspace_id': repo.requireWorkspaceId,
        'warehouse_id': whActive2Id,
        'item_id': itemSingleId,
        'quantity': 4.0,
        'min_quantity': 0.0,
        'updated_at': now.toIso8601String(),
      });
      await db.insert('warehouse_stocks', {
        'id': 771012,
        'workspace_id': repo.requireWorkspaceId,
        'warehouse_id': whDisabledId,
        'item_id': itemSingleId,
        'quantity': 10.0,
        'min_quantity': 0.0,
        'updated_at': now.toIso8601String(),
      });

      await repo.createWarehouseTransfer(
        fromWarehouseId: mainWhId,
        toWarehouseId: whActive2Id,
        items: [
          WarehouseTransferItem(
            itemId: itemSingleId,
            itemName: 'صنف بمخزن معطل',
            qty: 2.0,
          ),
        ],
      );

      final itemRows = await db.query(
        'items',
        columns: ['quantity'],
        where: 'id = ?',
        whereArgs: [itemSingleId],
        limit: 1,
      );
      expect(((itemRows.first['quantity'] as num?) ?? 0).toDouble(), closeTo(22.0, 0.001));

      final breakdown = await repo.itemWarehouseBreakdown(itemSingleId);
      expect(
        breakdown.any(
          (b) => b.warehouse.id == whDisabledId && (b.quantity - 10.0).abs() < 0.001,
        ),
        isTrue,
      );

      // المسار البعيد warehouseStock يحتسب أيضاً رصيد المخزن المعطّل (active=0)
      final resolver = ConflictResolver();
      final tWs = now.add(const Duration(seconds: 3)).toIso8601String();
      await db.transaction((txn) async {
        await repo.applyRemoteOperation(
          txn,
          SyncOperation(
            id: 'op-r2-ws-inactive-sum',
            deviceId: 'peer_dev',
            workspaceId: repo.requireWorkspaceId,
            userId: null,
            entityType: EntityKind.warehouseStock,
            entityId: '771011',
            opType: OpKind.update,
            version: 2,
            parentOpId: '',
            payload: {
              'id': 771011,
              'workspace_id': repo.requireWorkspaceId,
              'warehouse_id': whActive2Id,
              'item_id': itemSingleId,
              'quantity': 9.0,
              'min_quantity': 0.0,
              'updated_at': tWs,
            },
            deviceTime: tWs,
            timestamp: tWs,
          ),
          resolver,
        );
      });
      final itemRowsAfter = await db.query(
        'items',
        columns: ['quantity'],
        where: 'id = ?',
        whereArgs: [itemSingleId],
        limit: 1,
      );
      expect(
        ((itemRowsAfter.first['quantity'] as num?) ?? 0).toDouble(),
        closeTo(25.0, 0.001),
      );
    });
  });

  group('Report 2 — #10: حماية أعمدة ERP في كشف التعديلات الإعلامية فقط', () {
    test('تحديث صورة الإيصال مع تغيير cashbox_id لا يُكبت كـ image-only ويُسجّل إشعاراً', () async {
      final now = DateTime.now();
      final mainBox = (await repo.cashboxes(respectScope: false))
          .firstWhere((c) => c.isMain);
      final cb2Id = await repo.saveCashbox(
        Cashbox(name: 'صندوق التنبيه', currency: 'YER', createdAt: now, updatedAt: now),
      );
      final accId = await repo.saveAccount(
        Account(name: 'عميل تنبيه', kind: AccountKind.customer, createdAt: now, updatedAt: now),
      );

      await db.insert(
        'devices',
        {
          'id': repo.requireDeviceId,
          'workspace_id': repo.requireWorkspaceId,
          'name': 'جهاز المدير',
          'platform': 'android',
          'is_paired': 1,
          'is_owner': 1,
          'revoked_at': '',
          'expelled_at': '',
          'created_at': now.toIso8601String(),
          'updated_at': now.toIso8601String(),
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );

      final txId = await repo.saveTx(
        Tx(
          accountId: accId,
          accountKind: AccountKind.customer,
          type: OpType.revenue,
          amount: 1000,
          currency: 'YER',
          cashboxId: mainBox.id,
          description: 'عملية اختبار الإشعار',
          date: now,
          createdAt: now,
          updatedAt: now,
        ),
      );
      await db.delete('notifications');

      final resolver = ConflictResolver();
      final t1 = now.add(const Duration(seconds: 2)).toIso8601String();
      await db.transaction((txn) async {
        await repo.applyRemoteOperation(
          txn,
          SyncOperation(
            id: 'op-r2-img-only',
            deviceId: 'peer_dev',
            workspaceId: repo.requireWorkspaceId,
            userId: null,
            entityType: EntityKind.tx,
            entityId: '$txId',
            opType: OpKind.update,
            version: 2,
            parentOpId: '',
            payload: {
              'id': txId,
              'image': 'receipts/img1.jpg',
              'cashbox_id': mainBox.id,
              'updated_at': t1,
            },
            deviceTime: t1,
            timestamp: t1,
          ),
          resolver,
        );
      });
      expect(await db.query('notifications'), isEmpty);

      final t2 = now.add(const Duration(seconds: 5)).toIso8601String();
      await db.transaction((txn) async {
        await repo.applyRemoteOperation(
          txn,
          SyncOperation(
            id: 'op-r2-img-and-cashbox',
            deviceId: 'peer_dev',
            workspaceId: repo.requireWorkspaceId,
            userId: null,
            entityType: EntityKind.tx,
            entityId: '$txId',
            opType: OpKind.update,
            version: 3,
            parentOpId: '',
            payload: {
              'id': txId,
              'image': 'receipts/img2.jpg',
              'cashbox_id': cb2Id,
              'updated_at': t2,
            },
            deviceTime: t2,
            timestamp: t2,
          ),
          resolver,
        );
      });
      final notifs = await db.query('notifications');
      expect(notifs.length, 1);
      expect('${notifs.first['entity_id']}', '$txId');
    });
  });
}
