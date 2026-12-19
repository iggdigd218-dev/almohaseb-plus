import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexora_app/core/accounting.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/data/backup_engine.dart';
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

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    tmp = await Directory.systemTemp.createTemp('nexora_audit_axis3_');
    db = await databaseFactory.openDatabase(
      '${tmp.path}/audit_axis3.db',
      options: OpenDatabaseOptions(
        onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON'),
      ),
    );
    await AppDatabase.createSchema(db);
    repo = Repo(databaseProvider: () async => db);
    await repo.initSyncInfra();
    await repo.setSetting('defaultCurrency', 'YER');
  });

  tearDown(() async {
    await db.close();
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  group('Axis 3 (حسابات الأطراف والمرتجعات والقفل والنسخ الاحتياطي)', () {
    test(
      '[LED-C1] recalculateCustomerBalance و allBalances يتطابقان للتحويل متعدد العملات بمعامل 1.0 و 530',
      () async {
        final now = DateTime.now();
        await repo.saveCurrency(
          const CurrencyDef('YER', 'الريال اليمني', 'ر.ي', 0, 1),
        );
        await repo.saveCurrency(
          const CurrencyDef('USD', 'الدولار الأمريكي', '\$', 2, 530),
        );
        final usdSenderId = await repo.saveAccount(
          Account(
            name: 'حساب مرسل دولار',
            kind: AccountKind.customer,
            currency: 'USD',
            createdAt: now,
            updatedAt: now,
          ),
        );
        final yerReceiverId = await repo.saveAccount(
          Account(
            name: 'حساب مستلم يمني',
            kind: AccountKind.customer,
            currency: 'YER',
            createdAt: now,
            updatedAt: now,
          ),
        );

        await repo.saveTx(
          Tx(
            type: OpType.transfer,
            fromId: usdSenderId,
            toId: yerReceiverId,
            amount: 100,
            currency: 'USD',
            rate: 530,
            date: now,
            description: 'تحويل دولار إلى يمني',
            createdAt: now,
            updatedAt: now,
          ),
        );
        await repo.saveTx(
          Tx(
            type: OpType.transfer,
            fromId: usdSenderId,
            toId: yerReceiverId,
            amount: 50,
            currency: 'USD',
            rate: 1.0,
            date: now,
            description: 'تحويل 1:1',
            createdAt: now,
            updatedAt: now,
          ),
        );

        final accReceiver = (await repo.account(yerReceiverId))!;
        final bal = await repo.recalculateCustomerBalance(yerReceiverId);
        final all = await repo.allBalances([accReceiver]);
        expect(accReceiver.balance, closeTo(53050.0, 0.01));
        expect(bal, closeTo(53050.0, 0.01));
        expect(all[yerReceiverId], closeTo(53050.0, 0.01));
      },
    );

    test(
      '[LED-C2 & LED-M1] saveAccount يحفظ الإيقاف الائتماني والصورة ويمنع تغيير العملة مع وجود عمليات',
      () async {
        final now = DateTime.now();
        final custId = await repo.saveAccount(
          Account(
            name: 'عميل موقوف',
            kind: AccountKind.customer,
            currency: 'YER',
            openingBalance: 100,
            image: 'media/acc_photo.jpg',
            isSuspended: true,
            suspendedAt: now.toIso8601String(),
            suspendedReason: 'تجاوز الحد الائتماني',
            suspendedBy: 1,
            createdAt: now,
            updatedAt: now,
          ),
        );

        // محاولة تعديل اسم العميل مع تمرير حقول إيقاف مفرغة كما تفعل النماذج القديمة
        await repo.saveAccount(
          Account(
            id: custId,
            name: 'عميل موقوف محدث',
            kind: AccountKind.customer,
            currency: 'YER',
            openingBalance: 100,
            createdAt: now,
            updatedAt: now,
          ),
        );

        final afterEdit = (await repo.account(custId))!;
        expect(afterEdit.isSuspended, isTrue);
        expect(afterEdit.suspendedReason, 'تجاوز الحد الائتماني');
        expect(afterEdit.image, 'media/acc_photo.jpg');

        await expectLater(
          repo.saveTx(
            Tx(
              accountId: custId,
              accountKind: AccountKind.customer,
              type: OpType.debit,
              amount: 500,
              currency: 'YER',
              date: now,
              createdAt: now,
              updatedAt: now,
            ),
          ),
          throwsA(isA<AccountCreditSuspendedException>()),
        );

        final activeCustId = await repo.saveAccount(
          Account(
            name: 'عميل نشط لتغيير العملة',
            kind: AccountKind.customer,
            currency: 'YER',
            createdAt: now,
            updatedAt: now,
          ),
        );
        final activeCust = (await repo.account(activeCustId))!;
        await repo.saveTx(
          Tx(
            accountId: activeCustId,
            accountKind: AccountKind.customer,
            type: OpType.debit,
            amount: 500,
            currency: 'YER',
            date: now,
            createdAt: now,
            updatedAt: now,
          ),
        );

        await expectLater(
          repo.saveAccount(
            activeCust.copyWith(currency: 'USD'),
          ),
          throwsStateError,
        );
      },
    );

    test(
      '[LED-C3] القفل التاريخي auditLockDays يمنع الإنشاء/السند/المرتجع/الاستعادة بتاريخ مقفل لغير المدير',
      () async {
        final now = DateTime.now();
        final existingUsers = await repo.users();
        final existingAdmin =
            existingUsers.where((u) => u.role == UserRole.admin).firstOrNull;
        final adminId = existingAdmin?.id ??
            await repo.saveUser(
              AppUser(
                name: 'المدير',
                role: UserRole.admin,
                createdAt: now,
                updatedAt: now,
              ),
            );
        final cashierId = await repo.saveUser(
          AppUser(
            name: 'كاشير',
            role: UserRole.cashier,
            createdAt: now,
            updatedAt: now,
          ),
        );
        await repo.upsertUserPermission(email: 'cashier@test.local', role: 'cashier', userId: cashierId, canDeleteTx: true, sync: false);
        await repo.setSetting('auditLockDays', '7');

        final custId = await repo.saveAccount(
          Account(
            name: 'عميل قفل',
            kind: AccountKind.customer,
            currency: 'YER',
            createdAt: now,
            updatedAt: now,
          ),
        );

        final lockedDate = now.subtract(const Duration(days: 15));
        final admin = (await repo.userById(adminId))!;
        await repo.setCurrentUser(admin.id!);
        final oldSaleId = await repo.saveTx(
          Tx(
            accountId: custId,
            accountKind: AccountKind.customer,
            type: OpType.debit,
            amount: 1000,
            currency: 'YER',
            date: lockedDate,
            createdAt: lockedDate,
            updatedAt: lockedDate,
          ),
        );

        final cashier = (await repo.userById(cashierId))!;
        await repo.setCurrentUser(cashier.id!);

        // 1) منع إنشاء عملية جديدة بتاريخ مقفل
        await expectLater(
          repo.saveTx(
            Tx(
              accountId: custId,
              accountKind: AccountKind.customer,
              type: OpType.debit,
              amount: 200,
              currency: 'YER',
              date: lockedDate,
              createdAt: now,
              updatedAt: now,
            ),
          ),
          throwsStateError,
        );

        // 2) منع إنشاء سند بتاريخ مقفل
        await expectLater(
          repo.saveVoucher(
            Voucher(
              kind: VoucherKind.receipt,
              number: 'R-OLD-1',
              accountId: custId,
              amount: 100,
              currency: 'YER',
              date: lockedDate,
              status: 'draft',
              createdAt: now,
              updatedAt: now,
            ),
          ),
          throwsStateError,
        );

        // 3) منع مرتجع على فاتورة بتاريخ مقفل
        final oldSale = (await repo.transactionById(oldSaleId))!;
        await expectLater(
          repo.processSalesReturn(
            originalTx: oldSale,
            refundCash: false,
            returnLines: [
              const InvoiceLine(name: 'صنف', quantity: 1, unitPrice: 100, total: 100),
            ],
          ),
          throwsStateError,
        );

        // 4) إشعار القفل المحاسبي عند وصول عملية بعيدة من عضو ضمن الفترة المقفلة
        await db.insert('devices', {
          'id': repo.requireDeviceId,
          'name': 'جهاز المدير',
          'is_owner': 1,
          'is_paired': 1,
          'created_at': now.toIso8601String(),
          'updated_at': now.toIso8601String(),
        }, conflictAlgorithm: ConflictAlgorithm.replace);
        await db.transaction((txn) async {
          await repo.applyRemoteOperation(
            txn,
            SyncOperation(
              id: 'op-remote-locked-tx',
              deviceId: 'peer_dev_2',
              workspaceId: repo.requireWorkspaceId,
              userId: null,
              entityType: EntityKind.tx,
              entityId: '991234',
              opType: OpKind.create,
              version: 1,
              parentOpId: '',
              payload: {
                'id': 991234,
                'workspace_id': repo.requireWorkspaceId,
                'type': OpType.revenue.code,
                'amount': 350.0,
                'currency': 'YER',
                'date': lockedDate.toIso8601String(),
                'created_at': now.toIso8601String(),
                'updated_at': now.toIso8601String(),
              },
              deviceTime: now.toIso8601String(),
              timestamp: now.toIso8601String(),
            ),
            ConflictResolver(),
          );
        });
        final lockAlerts = await db.query(
          'notifications',
          where: "entity_type = 'audit_lock_conflict'",
        );
        expect(lockAlerts.length, 1);
      },
    );

    test(
      '[LED-C4] مرتجع الفاتورة الجزئية يقيد الاسترداد النقدي بالمدفوع فعلياً ويخصم الباقي من ذمة العميل',
      () async {
        final now = DateTime.now();
        final cbId = await repo.saveCashbox(
          Cashbox(
            name: 'الصندوق الرئيسي',
            currency: 'YER',
            openingBalance: 1000,
            isMain: true,
            createdAt: now,
            updatedAt: now,
          ),
        );
        final custId = await repo.saveAccount(
          Account(
            name: 'عميل جزئي',
            kind: AccountKind.customer,
            currency: 'YER',
            createdAt: now,
            updatedAt: now,
          ),
        );
        final itemId = await repo.saveItem(
          Item(
            name: 'سماعة',
            unit: 'حبة',
            quantity: 10,
            buyPrice: 200,
            sellPrice: 500,
            createdAt: now,
            updatedAt: now,
          ),
        );

        final invId = await repo.saveTx(
          Tx(
            type: OpType.debit,
            accountId: custId,
            accountKind: AccountKind.customer,
            amount: 1000,
            currency: 'YER',
            cashboxId: cbId,
            date: now,
            description: 'فاتورة مبيعات جزئية #P1',
            createdAt: now,
            updatedAt: now,
          ),
          items: [
            InvoiceLine(
              itemId: itemId,
              name: 'سماعة',
              unit: 'حبة',
              quantity: 2,
              unitPrice: 500,
              total: 1000,
            ),
          ],
          companionTx: Tx(
            type: OpType.inflow,
            accountId: custId,
            accountKind: AccountKind.customer,
            amount: 300,
            currency: 'YER',
            cashboxId: cbId,
            docKind: 'sale_payment',
            date: now,
            description: 'دفعة مقدمة من فاتورة مبيعات #P1',
            createdAt: now,
            updatedAt: now,
          ),
        );

        expect(await repo.refundableCashRemainingForInvoice(invId), closeTo(300, 0.01));
        final saleTx = (await repo.transactionById(invId))!;

        // إرجاع حبة واحدة بـ 500 مع طلب استرداد نقدي: يُصرف من الصندوق 300 فقط ويُخصم 200 من ذمة العميل
        final retId = await repo.processSalesReturn(
          originalTx: saleTx,
          refundCash: true,
          cashboxId: cbId,
          returnLines: [
            InvoiceLine(
              itemId: itemId,
              name: 'سماعة',
              unit: 'حبة',
              quantity: 1,
              unitPrice: 500,
              total: 500,
            ),
          ],
        );

        final retRow = (await db.query('transactions', where: 'id = ?', whereArgs: [retId])).first;
        expect((retRow['amount'] as num).toDouble(), closeTo(300, 0.01));
        expect(retRow['type'], OpType.expense.code);

        final creditCompRows = await db.query(
          'transactions',
          where: "doc_kind = 'sale_return_credit' AND COALESCE(deleted_at,'') = ''",
        );
        expect(creditCompRows.length, 1);
        expect((creditCompRows.first['amount'] as num).toDouble(), closeTo(200, 0.01));

        // الصندوق: 1000 + 300 (دفعة) - 300 (استرداد) = 1000
        final cb = (await repo.cashboxes(respectScope: false)).firstWhere((c) => c.id == cbId);
        expect(cb.currentBalance, closeTo(1000, 0.01));

        // ذمة العميل: 1000 - 300 - 200 = 500
        final acc = (await repo.account(custId))!;
        expect(acc.balance, closeTo(500, 0.01));
        expect(await repo.returnedAmountForInvoice(invId), closeTo(500, 0.01));
      },
    );

    test(
      '[LED-H1 & LED-H2 & LED-H3 & LED-M2] عزل المساحات وتاريخ المخزون بالسلة وإلغاء اعتماد السند المبتور وفحص stock_moves عند المسح النهائي',
      () async {
        final now = DateTime.now();
        final ws = repo.requireWorkspaceId;

        // [LED-H1] إدخال حساب وعملية لمساحة أخرى لا يظهران في استعلامات المساحة الحالية
        await db.insert('accounts', {
          'id': 88001,
          'workspace_id': 'other_ws_999',
          'name': 'حساب غريب',
          'kind': 'customer',
          'currency': 'YER',
          'opening_balance': 9999,
          'created_at': now.toIso8601String(),
          'updated_at': now.toIso8601String(),
        });
        expect((await repo.accounts()).any((a) => a.id == 88001), isFalse);

        // [LED-H3] استعادة فاتورة مبيعات من السلة يحفظ تاريخ حركة المخزون بتاريخ الفاتورة الأصلي
        final itemId = await repo.saveItem(
          Item(
            name: 'كيبل شحن',
            quantity: 10,
            buyPrice: 100,
            sellPrice: 200,
            createdAt: now,
            updatedAt: now,
          ),
        );
        final pastDate = now.subtract(const Duration(days: 3));
        final saleId = await repo.saveTx(
          Tx(
            type: OpType.revenue,
            amount: 400,
            currency: 'YER',
            date: pastDate,
            createdAt: now,
            updatedAt: now,
          ),
          items: [
            InvoiceLine(
              itemId: itemId,
              name: 'كيبل شحن',
              quantity: 2,
              unitPrice: 200,
              total: 400,
            ),
          ],
        );
        await repo.deleteTx(saleId);
        final trashRows = await repo.trash();
        await repo.restoreFromTrash(trashRows.first['id'] as int);
        final restoredMoves = await db.query(
          'stock_moves',
          where: "kind = 'sale' AND notes LIKE '%[#sale:$saleId]%' AND COALESCE(deleted_at,'') = ''",
        );
        expect(restoredMoves, isNotEmpty);
        expect(restoredMoves.last['date'], pastDate.toIso8601String());

        // [LED-H3] استرجاع سند معتمد فقد قيده المرتبط يعود كمسودة (draft) وليس approved بلا أثر
        final vCust = await repo.saveAccount(
          Account(name: 'عميل سند', kind: AccountKind.customer, currency: 'YER', createdAt: now, updatedAt: now),
        );
        const orphanVoucherId = 77661;
        await db.insert('trash', {
          'store': 'vouchers',
          'label': 'سند قبض مبتور',
          'created_at': now.toIso8601String(),
          'payload': jsonEncode({
            'id': orphanVoucherId,
            'workspace_id': ws,
            'kind': 'receipt',
            'number': 'V-ORPHAN-1',
            'account_id': vCust,
            'amount': 500.0,
            'currency': 'YER',
            'date': now.toIso8601String(),
            'status': 'approved',
            'tx_id': 999888777, // غير موجود في transactions
            'created_at': now.toIso8601String(),
            'updated_at': now.toIso8601String(),
          }),
        });
        final vTrash = (await repo.trash()).firstWhere((r) => r['store'] == 'vouchers');
        await repo.restoreFromTrash(vTrash['id'] as int);
        final restoredV = (await db.query('vouchers', where: 'id = ?', whereArgs: [orphanVoucherId])).first;
        expect(restoredV['status'], 'draft');
        expect(restoredV['tx_id'], isNull);

        // [LED-M2] حساب مرتبط بحركة مخزون نشطة لا يُحذف نهائياً من قاعدة البيانات
        final supId = await repo.saveAccount(
          Account(name: 'مورد مخزون', kind: AccountKind.supplier, currency: 'YER', createdAt: now, updatedAt: now),
        );
        await db.insert('stock_moves', {
          'workspace_id': ws,
          'item_id': itemId,
          'kind': 'purchase',
          'quantity': 5,
          'unit_price': 100,
          'account_id': supId,
          'date': now.toIso8601String(),
          'created_at': now.toIso8601String(),
        });
        await db.update('accounts', {'deleted_at': now.toIso8601String()}, where: 'id = ?', whereArgs: [supId]);
        await db.insert('trash', {
          'store': 'accounts',
          'label': 'مورد مخزون',
          'created_at': now.toIso8601String(),
          'payload': jsonEncode({'id': supId, 'name': 'مورد مخزون'}),
        });
        final supTrash = (await repo.trash()).firstWhere((r) => r['store'] == 'accounts');
        await repo.deleteFromTrash(supTrash['id'] as int);
        final stillExists = await db.query('accounts', where: 'id = ?', whereArgs: [supId]);
        expect(stillExists, isNotEmpty);

        // [LED-H2] فحص تنظيف sync_queue و sync_meta عند replaceDatabaseFile
        final newDbFile = File('${tmp.path}/test_replace.db');
        final newDb = await databaseFactory.openDatabase(
          newDbFile.path,
          options: OpenDatabaseOptions(
            onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON'),
          ),
        );
        await AppDatabase.createSchema(newDb);
        await newDb.insert('operations', {
          'id': 'stale-op-1',
          'device_id': 'dev_test',
          'workspace_id': ws,
          'entity_type': 'tx',
          'entity_id': '1',
          'op_type': 'create',
          'payload': '{}',
          'device_time': now.toIso8601String(),
          'timestamp': now.toIso8601String(),
          'synced': 0,
          'is_synced': 0,
        });
        await newDb.insert('sync_queue', {
          'operation_id': 'stale-op-1',
          'status': 'pending',
          'target': 'cloud',
          'created_at': now.toIso8601String(),
          'updated_at': now.toIso8601String(),
        });
        await newDb.insert('sync_meta', {
          'key': 'last_synced_cursor_cloud',
          'value': 'cursor_abc_123',
        });
        await newDb.close();

        final replacedDb = await repo.replaceDatabaseFile(newDbFile, workspaceId: ws);
        final remainingQueue = await replacedDb.query(
          'sync_queue',
          where: "status IN ('pending', 'syncing')",
        );
        expect(remainingQueue, isEmpty);
        final remainingCursors = await replacedDb.query(
          'sync_meta',
          where: "key LIKE 'last_synced_cursor%'",
        );
        expect(remainingCursors, isEmpty);

        // فحص حجب الاستعادة عند وجود sync.groupId حتى دون عمليات (المنشأة غير فارغة)
        await replacedDb.insert('settings', {
          'key': 'sync.groupId',
          'value': 'grp_test_123',
        }, conflictAlgorithm: ConflictAlgorithm.replace);
        final foreignBackup = jsonEncode({
          'workspace_id': 'other_ws_diff',
          'created_at': now.toIso8601String(),
          'data': <String, Object?>{},
        });
        expect(
          () => BackupEngine.inspectBackupBytes(
            repo,
            utf8.encode(foreignBackup),
          ),
          throwsA(isA<BackupWorkspaceMismatchException>()),
        );
      },
    );
  });
}
