import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexora_app/core/accounting.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/data/sync/subscription_guard.dart';
import 'package:nexora_app/data/backup_engine.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/shift_service.dart';
import 'package:nexora_app/data/sync/apply_remote.dart';
import 'package:nexora_app/data/sync/conflict_resolver.dart';
import 'package:nexora_app/data/sync/operation.dart';
import 'package:nexora_app/data/sync/recorder.dart';
import 'package:nexora_app/data/sync/snapshot_apply.dart';
import 'package:nexora_app/data/sync/sync_queue.dart';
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
    tmp = await Directory.systemTemp.createTemp('almohaseb_audit_r3_');
    db = await databaseFactory.openDatabase(
      '${tmp.path}/audit_r3.db',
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

  group('R3-1: CASCADE safety & multi-warehouse stock integrity', () {
    test('restoreFromTrash preserves stock_moves, warehouse_stocks & transaction_items', () async {
      final now = DateTime.now();
      final itemId = await repo.saveItem(
        Item(
          name: 'صنف اختبار كاسكيد',
          buyPrice: 100,
          sellPrice: 150,
          quantity: 10,
          currency: 'YER',
          createdAt: now,
          updatedAt: now,
        ),
      );
      final accId = await repo.saveAccount(
        Account(
          name: 'عميل كاسكيد',
          kind: AccountKind.customer,
          currency: 'YER',
          createdAt: now,
          updatedAt: now,
        ),
      );
      final txId = await repo.saveTx(
        Tx(
          accountId: accId,
          accountKind: AccountKind.customer,
          type: OpType.revenue,
          amount: 450,
          currency: 'YER',
          docKind: 'sale',
          description: 'بيع اختبار',
          date: now,
          createdAt: now,
          updatedAt: now,
        ),
        items: [
          InvoiceLine(
            itemId: itemId,
            name: 'صنف اختبار كاسكيد',
            quantity: 3,
            unitPrice: 150,
            total: 450,
          ),
        ],
      );

      final movesBefore = await db.query(
        'stock_moves',
        where: "item_id = ? AND COALESCE(deleted_at,'') = ''",
        whereArgs: [itemId],
      );
      expect(movesBefore.isNotEmpty, isTrue);

      await repo.deleteTx(txId);
      final trashRows = await repo.trash();
      expect(trashRows.isNotEmpty, isTrue);
      await repo.restoreFromTrash(trashRows.first['id'] as int);

      final tiAfter = await db.query(
        'transaction_items',
        where: 'tx_id = ?',
        whereArgs: [txId],
      );
      expect(tiAfter.length, 1);

      final itemAfter = (await repo.items()).where((i) => i.id == itemId).firstOrNull;
      expect(itemAfter?.quantity, closeTo(7.0, 0.001));
    });

    test('multi-warehouse adjust without warehouseId is blocked and reconcileInventoryQuantities sums warehouses', () async {
      final now = DateTime.now();
      final ws = repo.requireWorkspaceId;
      final w1 = await repo.saveWarehouse(
        Warehouse(
          name: 'المخزن الرئيسي',
          isDefault: true,
          createdAt: now,
          updatedAt: now,
        ),
      );
      final w2 = await repo.saveWarehouse(
        Warehouse(
          name: 'مخزن الفرع',
          createdAt: now,
          updatedAt: now,
        ),
      );
      final itemId = await repo.saveItem(
        Item(
          name: 'صنف متعدد المخازن',
          buyPrice: 50,
          sellPrice: 80,
          quantity: 0,
          currency: 'YER',
          createdAt: now,
          updatedAt: now,
        ),
      );
      await db.insert(
        'warehouse_stocks',
        {
          'workspace_id': ws,
          'warehouse_id': w1,
          'item_id': itemId,
          'quantity': 4.0,
          'updated_at': now.toIso8601String(),
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      await db.insert(
        'warehouse_stocks',
        {
          'workspace_id': ws,
          'warehouse_id': w2,
          'item_id': itemId,
          'quantity': 6.0,
          'updated_at': now.toIso8601String(),
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );

      await expectLater(
        repo.addStockMove(
          StockMove(
            itemId: itemId,
            kind: StockKind.adjust,
            quantity: 20,
            notes: 'جرد بدون تحديد مخزن',
            date: now,
            createdAt: now,
          ),
        ),
        throwsA(isA<StateError>()),
      );

      await db.insert('stock_moves', {
        'workspace_id': ws,
        'item_id': itemId,
        'warehouse_id': w1,
        'kind': StockKind.purchase.code,
        'quantity': 5.0,
        'unit_price': 50.0,
        'date': now.toIso8601String(),
        'created_at': now.toIso8601String(),
      });
      await db.insert('stock_moves', {
        'workspace_id': ws,
        'item_id': itemId,
        'warehouse_id': w2,
        'kind': StockKind.purchase.code,
        'quantity': 7.0,
        'unit_price': 50.0,
        'date': now.toIso8601String(),
        'created_at': now.toIso8601String(),
      });

      await ApplyRemoteOp.reconcileInventoryQuantities(db);
      final updated = (await repo.items()).where((i) => i.id == itemId).firstOrNull;
      // مجموع أرصدة المخزنين النشطين (4 + 6 = 10).
      expect(updated?.quantity, closeTo(10.0, 0.001));
    });
  });

  group('R3-2: Cloud sync guards, queue ordering & ownerRestore atomicity', () {
    test('isLiveCloudSyncActive detects cloud-bound workspace even without live engine', () async {
      BackupEngine.debugForceCloudSyncActive = null;
      await repo.setSetting('workspace.mode', 'owner');
      await repo.setSetting('cloudEnabled', 'true');
      await repo.setSetting('cloudGroupId', 'WS-CLOUD-1');
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final activeSub = SubscriptionState(
        status: 'active',
        planType: 'enterprise',
        maxDevices: 5,
        createdAtMs: nowMs,
        expiresAtMs: nowMs + const Duration(days: 30).inMilliseconds,
        isActive: true,
        isFrozen: false,
        deviceFingerprint: 'TEST-FP',
        serverNowMs: nowMs,
      );
      final active = await BackupEngine.isLiveCloudSyncActive(
        repo,
        sub: activeSub,
      );
      expect(active, isTrue);
    });

    test('sanitizeOperationPayload preserves file_b64 when preserveChatAttachment is true', () {
      final kept = sanitizeOperationPayload(
        <String, Object?>{
          'body': 'مرفق',
          'file_b64': 'AAAA',
          'thumb_b64': 'BBBB',
        },
        entityType: EntityKind.message,
        entityId: 'm1',
        preserveChatAttachment: true,
      );
      expect(kept['file_b64'], 'AAAA');
    });

    test('SyncQueueOps.pickPending blocks newer op while older op on same entity is pending', () async {
      final ws = repo.requireWorkspaceId;
      final q = SyncQueueOps(db);
      final rec = SyncRecorder(
        db: db,
        deviceId: repo.requireDeviceId,
        workspaceId: ws,
      );
      final t1 = DateTime.utc(2026, 12, 1, 10, 0, 0);
      final t2 = DateTime.utc(2026, 12, 1, 10, 0, 5);
      final op1 = await rec.record(
        entityType: EntityKind.account,
        entityId: '999',
        opType: OpKind.create,
        payload: {'id': 999, 'name': 'أول'},
        explicitTime: t1,
      );
      final op2 = await rec.record(
        entityType: EntityKind.account,
        entityId: '999',
        opType: OpKind.update,
        payload: {'id': 999, 'name': 'ثاني'},
        explicitTime: t2,
      );
      final q1 = await q.enqueue(op1, target: SyncTarget.cloud);
      await q.enqueue(op2, target: SyncTarget.cloud);
      // حين تكون العملية الأقدم قيد المزامنة أو مؤجّلة (backoff)، تُحجب العملية الأحدث لنفس الكيان.
      await q.markSyncing(q1);
      final blocked = await q.pickPending(limit: 10, target: SyncTarget.cloud);
      expect(blocked.map((r) => r['operation_id']).toList(), isNot(contains(op2)));
      // وبعد إعادتها لحالة pending جاهزة، تظهر العمليتان بترتيبهما الزمني الصحيح.
      await q.retryNow(id: q1);
      final pending = await q.pickPending(limit: 10, target: SyncTarget.cloud);
      final ids = pending.map((r) => r['operation_id']).toList();
      expect(ids, containsAllInOrder([op1, op2]));
    });

    test('ownerRestore atomically marks admin user is_me = 1', () async {
      final ws = repo.requireWorkspaceId;
      final now = DateTime.now().toIso8601String();
      final snap = <String, Object?>{
        'schemaVersion': AppDatabase.schemaVersion,
        'users': [
          {
            'id': 10,
            'workspace_id': ws,
            'name': 'المالك',
            'email': 'owner@test.com',
            'role': 'admin',
            'is_active': 1,
            'is_me': 0,
            'created_at': now,
            'updated_at': now,
          },
        ],
      };
      await SnapshotApply.applySnapshot(
        () async => db,
        repo.requireDeviceId,
        snap,
        mode: SnapshotApplyMode.ownerRestore,
      );
      final rows = await db.query('users', where: 'id = 10');
      expect(rows.length, 1);
      expect(rows.first['is_me'], 1);
    });
  });

  group('R3-3: Sales lifecycle, active-return block & linked voucher soft-delete', () {
    test('sale -> edit lines -> deleteTx keeps exact stock & blocks delete when return active', () async {
      final now = DateTime.now();
      final itemId = await repo.saveItem(
        Item(
          name: 'صنف دورة بيع',
          buyPrice: 10,
          sellPrice: 20,
          quantity: 10,
          currency: 'YER',
          createdAt: now,
          updatedAt: now,
        ),
      );
      final accId = await repo.saveAccount(
        Account(
          name: 'عميل بيع',
          kind: AccountKind.customer,
          currency: 'YER',
          createdAt: now,
          updatedAt: now,
        ),
      );
      final txId = await repo.saveTx(
        Tx(
          accountId: accId,
          accountKind: AccountKind.customer,
          type: OpType.revenue,
          amount: 40,
          currency: 'YER',
          docKind: 'sale',
          date: now,
          createdAt: now,
          updatedAt: now,
        ),
        items: [
          InvoiceLine(
            itemId: itemId,
            name: 'صنف دورة بيع',
            quantity: 2,
            unitPrice: 20,
            total: 40,
          ),
        ],
      );
      expect(((await repo.items()).where((i) => i.id == itemId).firstOrNull)?.quantity, closeTo(8.0, 0.001));

      // Edit sale invoice lines: quantity 2 -> 5
      final saved = await repo.transactionById(txId);
      await repo.saveTx(
        saved!.copyWith(amount: 100),
        items: [
          InvoiceLine(
            itemId: itemId,
            name: 'صنف دورة بيع',
            quantity: 5,
            unitPrice: 20,
            total: 100,
          ),
        ],
      );
      expect(((await repo.items()).where((i) => i.id == itemId).firstOrNull)?.quantity, closeTo(5.0, 0.001));

      // Create linked voucher -> delete sale should soft-delete voucher -> restore brings it back
      final vId = await repo.saveVoucher(
        Voucher(
          number: 'V-R3-1',
          kind: VoucherKind.receipt,
          accountId: accId,
          txId: txId,
          amount: 100,
          currency: 'YER',
          status: 'approved',
          date: now,
          createdAt: now,
          updatedAt: now,
        ),
      );

      final retId = await repo.processSalesReturn(
        originalTx: (await repo.transactionById(txId))!,
        returnLines: [
          InvoiceLine(
            itemId: itemId,
            name: 'صنف دورة بيع',
            quantity: 1,
            unitPrice: 20,
            total: 20,
          ),
        ],
        refundCash: false,
      );
      // Delete sale blocked while active return exists
      await expectLater(repo.deleteTx(txId), throwsA(isA<StateError>()));

      // Delete return first, then deleting sale succeeds and soft-deletes linked voucher
      await repo.deleteTx(retId);
      await repo.deleteTx(txId);
      expect(((await repo.items()).where((i) => i.id == itemId).firstOrNull)?.quantity, closeTo(10.0, 0.001));
      final vDeleted = await db.query('vouchers', where: 'id = ?', whereArgs: [vId]);
      expect('${vDeleted.first['deleted_at'] ?? ''}'.isNotEmpty, isTrue);

      final txTrash = (await repo.trash()).firstWhere((r) {
        if ('${r['store'] ?? ''}' != 'transactions') return false;
        final raw = '${r['payload'] ?? ''}';
        if (raw.isEmpty) return false;
        final decoded = jsonDecode(raw);
        return decoded is Map &&
            decoded['transaction'] is Map &&
            (decoded['transaction'] as Map)['id'] == txId;
      });
      await repo.restoreFromTrash(txTrash['id'] as int);
      final vRestored = await db.query('vouchers', where: 'id = ?', whereArgs: [vId]);
      expect('${vRestored.first['deleted_at'] ?? ''}', isEmpty);
    });
  });

  group('R3-4: Purchase return, WAC, sales summary & ShiftService isolation', () {
    test('purchase_return excluded from posSalesSummary & ShiftMetrics salesTotal, and added to receiptsTotal', () async {
      final now = DateTime.now();
      final itemId = await repo.saveItem(
        Item(
          name: 'صنف مشتريات ومرتجع',
          buyPrice: 100,
          sellPrice: 150,
          quantity: 10,
          currency: 'YER',
          createdAt: now,
          updatedAt: now,
        ),
      );
      final supId = await repo.saveAccount(
        Account(
          name: 'مورد رئيسي',
          kind: AccountKind.supplier,
          currency: 'YER',
          createdAt: now,
          updatedAt: now,
        ),
      );
      final ownerUser = (await repo.activeShiftOperatorUser())!;
      final shift = await ShiftService.ensureOpenShift(
        db,
        workspaceId: repo.requireWorkspaceId,
        deviceId: repo.requireDeviceId,
        user: ownerUser,
      );
      final prDate = DateTime.now();
      final prId = await repo.createPurchaseReturn(
        supplierId: supId,
        refundCash: true,
        items: [
          InvoiceLine(
            itemId: itemId,
            name: 'صنف مشتريات ومرتجع',
            quantity: 2,
            unitPrice: 100,
            total: 200,
          ),
        ],
        currency: 'YER',
        date: prDate,
      );
      expect(prId, greaterThan(0));
      final prRows = await db.query('transactions', where: 'id = ?', whereArgs: [prId]);
      expect(prRows.length, 1);

      final sum = await repo.posSalesSummary(
        from: now.subtract(const Duration(days: 1)),
        to: now.add(const Duration(days: 1)),
      );
      expect(sum['invoiceCount'], 0);
      expect(sum['returnCount'], 0);
      final metrics = await ShiftService.computeShiftMetrics(
        db,
        shift,
        until: prDate.add(const Duration(hours: 1)),
      );
      expect(metrics.salesTotal, closeTo(0.0, 0.001));
      expect(metrics.returnsTotal, closeTo(0.0, 0.001));
      expect(
        metrics.receiptsTotal,
        closeTo(200.0, 0.001),
        reason: 'prRow=${prRows.first}, shift=${shift.toMap()}',
      );

      // Manual unlinked StockKind.ret subtracted from inventorySummary
      final beforeInv = await repo.inventorySummary();
      await repo.addStockMove(
        StockMove(
          itemId: itemId,
          kind: StockKind.ret,
          quantity: 1,
          unitPrice: 150,
          notes: 'مرتجع يدوي بدون رابط',
          date: now,
          createdAt: now,
        ),
      );
      final afterInv = await repo.inventorySummary();
      expect(
        (beforeInv['sales'] ?? 0.0) - (afterInv['sales'] ?? 0.0),
        closeTo(150.0, 0.001),
      );
    });
  });

  group('R3-5: Currency matching, credit limit, cashbox & employee advance guards', () {
    test('saveTx rejects mismatched currency and credit limit overflow', () async {
      final now = DateTime.now();
      final accId = await repo.saveAccount(
        Account(
          name: 'عميل بحد ائتماني',
          kind: AccountKind.customer,
          currency: 'YER',
          creditLimit: 500,
          createdAt: now,
          updatedAt: now,
        ),
      );

      await expectLater(
        repo.saveTx(
          Tx(
            accountId: accId,
            accountKind: AccountKind.customer,
            type: OpType.credit,
            amount: 100,
            currency: 'USD',
            date: now,
            createdAt: now,
            updatedAt: now,
          ),
        ),
        throwsA(isA<StateError>()),
      );

      await expectLater(
        repo.saveTx(
          Tx(
            accountId: accId,
            accountKind: AccountKind.customer,
            type: OpType.debit,
            amount: 600,
            currency: 'YER',
            date: now,
            createdAt: now,
            updatedAt: now,
          ),
        ),
        throwsA(isA<StateError>()),
      );
    });

    test('employee repayment cannot exceed advance balance and cashbox blocks negative balance', () async {
      final now = DateTime.now();
      final mainBox = (await repo.cashboxes(respectScope: false))
          .firstWhere((c) => c.isMain);
      final empId = await repo.saveEmployee(
        Employee(
          name: 'موظف اختبار',
          baseSalary: 50000,
          currency: 'YER',
          createdAt: now,
          updatedAt: now,
        ),
      );
      await expectLater(
        repo.addEmployeeLedgerEntry(
          employeeId: empId,
          kind: EmployeeLedgerKind.repayment,
          amount: 1000,
          currency: 'YER',
          cashboxId: mainBox.id,
          date: now,
        ),
        throwsA(isA<StateError>()),
      );

      final supId = await repo.saveAccount(
        Account(
          name: 'مورد صرف',
          kind: AccountKind.supplier,
          currency: 'YER',
          createdAt: now,
          updatedAt: now,
        ),
      );
      await expectLater(
        repo.saveTx(
          Tx(
            accountId: supId,
            accountKind: AccountKind.supplier,
            type: OpType.expense,
            amount: 99999,
            currency: 'YER',
            cashboxId: mainBox.id,
            date: now,
            createdAt: now,
            updatedAt: now,
          ),
        ),
        throwsA(isA<StateError>()),
      );
    });

    test('balanceOf, allBalances and recalculateCustomerBalance agree on transfers', () async {
      final now = DateTime.now();
      final accId = await repo.saveAccount(
        Account(
          name: 'حساب تحويل',
          kind: AccountKind.customer,
          currency: 'YER',
          createdAt: now,
          updatedAt: now,
        ),
      );
      await repo.saveTx(
        Tx(
          accountId: accId,
          accountKind: AccountKind.customer,
          type: OpType.credit,
          amount: 1000,
          currency: 'YER',
          date: now,
          createdAt: now,
          updatedAt: now,
        ),
      );
      final acc = (await repo.accounts()).firstWhere((a) => a.id == accId);
      final b1 = await repo.balanceOf(acc);
      final b2 = (await repo.allBalances([acc]))[accId] ?? 0.0;
      final b3 = await repo.recalculateCustomerBalance(accId);
      expect(b1, closeTo(b2, 0.001));
      expect(b1, closeTo(b3, 0.001));
    });

    test('BackupEngine.formatBackupFileName uses Almohaseb_ prefix', () {
      final name = BackupEngine.formatBackupFileName(
        auto: true,
        timestamp: DateTime(2026, 12, 19, 10, 30, 0),
      );
      expect(name, startsWith('Almohaseb_Auto_V2_'));
    });

    test('refundableCashRemainingForInvoice ignores sale_payment rows on revenue sale', () async {
      final now = DateTime.now();
      final ws = repo.requireWorkspaceId;
      await db.insert('transactions', {
        'id': 5001,
        'workspace_id': ws,
        'account_kind': 'customer',
        'type': 'revenue',
        'amount': 1000.0,
        'currency': 'YER',
        'doc_kind': 'sale',
        'description': 'فاتورة نقدية',
        'reference': '',
        'notes': '',
        'category': 'مبيعات',
        'image': '',
        'status': 'done',
        'sync_state': 'synced',
        'date': now.toIso8601String(),
        'created_at': now.toIso8601String(),
        'updated_at': now.toIso8601String(),
      });
      await db.insert('transactions', {
        'id': 5002,
        'workspace_id': ws,
        'account_kind': 'customer',
        'type': 'credit',
        'amount': 600.0,
        'currency': 'YER',
        'doc_kind': 'sale_payment',
        'original_tx_id': '5001',
        'description': 'سداد فاتورة',
        'reference': '',
        'notes': '[ORIG_TX:5001]',
        'category': '',
        'image': '',
        'status': 'done',
        'sync_state': 'synced',
        'date': now.toIso8601String(),
        'created_at': now.toIso8601String(),
        'updated_at': now.toIso8601String(),
      });

      expect(await repo.refundableCashRemainingForInvoice(5001), closeTo(1000.0, 0.001));

      await db.insert('transactions', {
        'id': 5003,
        'workspace_id': ws,
        'account_kind': 'customer',
        'type': 'expense',
        'amount': 250.0,
        'currency': 'YER',
        'doc_kind': 'sale_return',
        'original_tx_id': '5001',
        'description': 'مرتجع مبيعات',
        'reference': '',
        'notes': '[ORIG_TX:5001]',
        'category': 'مرتجع مبيعات',
        'image': '',
        'status': 'done',
        'sync_state': 'synced',
        'date': now.toIso8601String(),
        'created_at': now.toIso8601String(),
        'updated_at': now.toIso8601String(),
      });

      expect(await repo.refundableCashRemainingForInvoice(5001), closeTo(750.0, 0.001));
    });

    test('sumRows and reconcileInventoryQuantities isolate warehouse_stocks by workspace_id', () async {
      final now = DateTime.now();
      final ws = repo.requireWorkspaceId;
      final w1 = await repo.saveWarehouse(
        Warehouse(
          name: 'مخزن المنشأة 1',
          isDefault: true,
          createdAt: now,
          updatedAt: now,
        ),
      );
      final w2 = await repo.saveWarehouse(
        Warehouse(
          name: 'مخزن المنشأة 2',
          createdAt: now,
          updatedAt: now,
        ),
      );
      const otherWhId = 987654;
      await db.insert('warehouses', {
        'id': otherWhId,
        'workspace_id': 'OTHER-WS',
        'name': 'مخزن منشأة أخرى',
        'is_default': 0,
        'created_at': now.toIso8601String(),
        'updated_at': now.toIso8601String(),
      });

      final itemId = await repo.saveItem(
        Item(
          name: 'صنف عزل مخازن',
          buyPrice: 20,
          sellPrice: 30,
          quantity: 10,
          currency: 'YER',
          createdAt: now,
          updatedAt: now,
        ),
      );

      await db.delete('warehouse_stocks', where: 'item_id = ?', whereArgs: [itemId]);
      await db.insert('warehouse_stocks', {
        'workspace_id': ws,
        'warehouse_id': w1,
        'item_id': itemId,
        'quantity': 4.0,
        'updated_at': now.toIso8601String(),
      });
      await db.insert('warehouse_stocks', {
        'workspace_id': ws,
        'warehouse_id': w2,
        'item_id': itemId,
        'quantity': 6.0,
        'updated_at': now.toIso8601String(),
      });
      await db.insert('warehouse_stocks', {
        'workspace_id': 'OTHER-WS',
        'warehouse_id': otherWhId,
        'item_id': itemId,
        'quantity': 50.0,
        'updated_at': now.toIso8601String(),
      });

      await repo.addStockMove(
        StockMove(
          itemId: itemId,
          warehouseId: w1,
          kind: StockKind.purchase,
          quantity: 2,
          unitPrice: 20,
          date: now,
          createdAt: now,
        ),
      );
      final afterMove = (await repo.items()).firstWhere((i) => i.id == itemId);
      expect(afterMove.quantity, closeTo(12.0, 0.001));

      await ApplyRemoteOp.reconcileInventoryQuantities(db);
      final afterReconcile = (await repo.items()).firstWhere((i) => i.id == itemId);
      expect(afterReconcile.quantity, closeTo(12.0, 0.001));
    });

    test('applyRemoteOperation preserves child rows and updates warehouse_stocks without replace', () async {
      final now = DateTime.now();
      final ws = repo.requireWorkspaceId;
      final w1 = await repo.saveWarehouse(
        Warehouse(
          name: 'مخزن المزامنة',
          isDefault: true,
          createdAt: now,
          updatedAt: now,
        ),
      );
      final w2 = await repo.saveWarehouse(
        Warehouse(
          name: 'مخزن تصادم PK',
          createdAt: now,
          updatedAt: now,
        ),
      );
      final itemId = await repo.saveItem(
        Item(
          name: 'صنف بدون حذف تتابعي',
          buyPrice: 10,
          sellPrice: 20,
          quantity: 5,
          currency: 'YER',
          createdAt: now,
          updatedAt: now,
        ),
      );
      await db.delete('warehouse_stocks', where: 'item_id = ?', whereArgs: [itemId]);
      await db.insert('warehouse_stocks', {
        'id': 7701,
        'workspace_id': ws,
        'warehouse_id': w1,
        'item_id': itemId,
        'quantity': 5.0,
        'updated_at': now.toIso8601String(),
      });
      await db.insert('stock_moves', {
        'id': 8801,
        'workspace_id': ws,
        'item_id': itemId,
        'warehouse_id': w1,
        'kind': StockKind.purchase.code,
        'quantity': 5.0,
        'unit_price': 10.0,
        'date': now.toIso8601String(),
        'created_at': now.toIso8601String(),
      });

      final wsOp = SyncOperation(
        id: 'op-ws-create-collide',
        deviceId: 'DEVICE-REMOTE',
        workspaceId: ws,
        userId: null,
        version: 1,
        parentOpId: '',
        timestamp: now.add(const Duration(seconds: 2)).toIso8601String(),
        entityType: EntityKind.warehouseStock,
        entityId: '9999',
        opType: OpKind.create,
        payload: {
          'id': 9999,
          'workspace_id': ws,
          'warehouse_id': w1,
          'item_id': itemId,
          'quantity': 14.0,
          'min_quantity': 0.0,
          'updated_at': now.add(const Duration(seconds: 2)).toIso8601String(),
        },
        deviceTime: now.add(const Duration(seconds: 2)).toIso8601String(),
      );
      await db.transaction(
        (txn) => repo.applyRemoteOperation(txn, wsOp, ConflictResolver()),
      );

      final wsRows = await db.query(
        'warehouse_stocks',
        where: 'warehouse_id = ? AND item_id = ?',
        whereArgs: [w1, itemId],
      );
      expect(wsRows.length, 1);
      expect(wsRows.first['id'], 7701);
      expect((wsRows.first['quantity'] as num).toDouble(), closeTo(14.0, 0.001));

      // تصادم PK في مسار الإدراج العام على مخزن مختلف (w2) باستخدام id = 7701:
      // يجب إعادة تعيين PK جديد دون استبدال صف w1 أو كسر البيانات.
      final wsOpPkCollide = SyncOperation(
        id: 'op-ws-pk-collide-w2',
        deviceId: 'DEVICE-REMOTE',
        workspaceId: ws,
        userId: null,
        version: 1,
        parentOpId: '',
        timestamp: now.add(const Duration(seconds: 3)).toIso8601String(),
        entityType: EntityKind.warehouseStock,
        entityId: '7701',
        opType: OpKind.create,
        payload: {
          'id': 7701,
          'workspace_id': ws,
          'warehouse_id': w2,
          'item_id': itemId,
          'quantity': 9.0,
          'min_quantity': 0.0,
          'updated_at': now.add(const Duration(seconds: 3)).toIso8601String(),
        },
        deviceTime: now.add(const Duration(seconds: 3)).toIso8601String(),
      );
      await db.transaction(
        (txn) => repo.applyRemoteOperation(txn, wsOpPkCollide, ConflictResolver()),
      );

      final w1After = await db.query(
        'warehouse_stocks',
        where: 'warehouse_id = ? AND item_id = ?',
        whereArgs: [w1, itemId],
      );
      final w2After = await db.query(
        'warehouse_stocks',
        where: 'warehouse_id = ? AND item_id = ?',
        whereArgs: [w2, itemId],
      );
      expect(w1After.length, 1);
      expect(w1After.first['id'], 7701);
      expect((w1After.first['quantity'] as num).toDouble(), closeTo(14.0, 0.001));
      expect(w2After.length, 1);
      expect(w2After.first['id'], isNot(7701));
      expect((w2After.first['quantity'] as num).toDouble(), closeTo(9.0, 0.001));

      final movesAfter = await db.query('stock_moves', where: 'id = 8801');
      expect(movesAfter.length, 1);
    });
  });
}
