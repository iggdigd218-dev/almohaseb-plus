import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/sync/conflict_resolver.dart';
import 'package:nexora_app/data/sync/operation.dart';
import 'package:nexora_app/data/sync/snapshot_apply.dart';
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
    SharedPreferences.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('nexora_r4r5_');
    db = await databaseFactory.openDatabase(
      '${tmp.path}/r4r5.db',
      options: OpenDatabaseOptions(
        onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON'),
      ),
    );
    await AppDatabase.createSchema(db);
    await AppDatabase.ensureFullSchema(db);
    AppDatabase.overrideForTest(db);
    repo = Repo(databaseProvider: () async => db);
    await repo.initSyncInfra();
    await repo.bindWorkspaceId('WS-R45');
  });

  tearDown(() async {
    if (db.isOpen) await db.close();
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  group('Round 5 — ConflictResolver', () {
    test('[CR-C1] ignores cross-device version when server_time is missing on either side', () {
      final resolver = ConflictResolver();
      const localOp = SyncOperation(
        id: 'op-local-1',
        deviceId: 'DEV-A',
        workspaceId: 'WS-R45',
        userId: 1,
        parentOpId: '',
        entityType: EntityKind.account,
        entityId: '10',
        opType: OpKind.update,
        version: 1,
        deviceTime: '2026-12-01T12:00:00.000Z',
        timestamp: '2026-12-01T12:00:00.000Z',
        serverTime: '',
        payload: {'id': 10, 'name': 'الأحدث زمنياً'},
      );
      const staleRemoteHigherVersion = SyncOperation(
        id: 'op-remote-1',
        deviceId: 'DEV-B',
        workspaceId: 'WS-R45',
        userId: 1,
        parentOpId: '',
        entityType: EntityKind.account,
        entityId: '10',
        opType: OpKind.update,
        version: 99,
        deviceTime: '2026-12-01T11:00:00.000Z',
        timestamp: '2026-12-01T11:00:00.000Z',
        serverTime: '',
        payload: {'id': 10, 'name': 'أقدم زمنياً برقم إصدار أكبر'},
      );
      final shouldApply = resolver.decide(
        incoming: staleRemoteHigherVersion,
        exists: true,
        localVersion: 1,
        localLatest: localOp,
      );
      expect(shouldApply, isFalse);
    });

    test('[CR-H2] blocks tombstone resurrection for non-restore updates even with newer clock', () {
      final resolver = ConflictResolver();
      const localDelete = SyncOperation(
        id: 'op-del-1',
        deviceId: 'DEV-A',
        workspaceId: 'WS-R45',
        userId: 1,
        parentOpId: '',
        entityType: EntityKind.item,
        entityId: '42',
        opType: OpKind.delete_,
        version: 2,
        deviceTime: '2026-12-01T10:00:00.000Z',
        timestamp: '2026-12-01T10:00:00.000Z',
        payload: {'id': 42},
      );
      const lateUpdate = SyncOperation(
        id: 'op-upd-skew',
        deviceId: 'DEV-B',
        workspaceId: 'WS-R45',
        userId: 1,
        parentOpId: '',
        entityType: EntityKind.item,
        entityId: '42',
        opType: OpKind.update,
        version: 3,
        deviceTime: '2026-12-01T12:00:00.000Z',
        timestamp: '2026-12-01T12:00:00.000Z',
        payload: {'id': 42, 'name': 'إحياء خاطئ'},
      );
      expect(
        resolver.decide(
          incoming: lateUpdate,
          exists: false,
          localVersion: 2,
          localLatest: localDelete,
        ),
        isFalse,
      );

      const explicitRestore = SyncOperation(
        id: 'op-rest-1',
        deviceId: 'DEV-B',
        workspaceId: 'WS-R45',
        userId: 1,
        parentOpId: 'op-del-1',
        entityType: EntityKind.item,
        entityId: '42',
        opType: OpKind.restore,
        version: 4,
        deviceTime: '2026-12-01T12:05:00.000Z',
        timestamp: '2026-12-01T12:05:00.000Z',
        payload: {'id': 42, 'name': 'استعادة صريحة', 'deleted_at': ''},
      );
      expect(
        resolver.decide(
          incoming: explicitRestore,
          exists: false,
          localVersion: 2,
          localLatest: localDelete,
        ),
        isTrue,
      );
    });
  });

  group('Round 4 — Payroll, Advances & RBAC', () {
    test('[EMP-C1][EMP-H2] duplicate salary guard, advance cap, currency check & reversePayroll', () async {
      final now = DateTime.now();
      final existingBoxes = await repo.cashboxes(respectScope: false);
      final Cashbox mainBox;
      if (existingBoxes.any((c) => c.isMain)) {
        mainBox = existingBoxes.firstWhere((c) => c.isMain);
      } else {
        final boxId = await repo.saveCashbox(
          Cashbox(
            name: 'الصندوق الرئيسي',
            kind: CashboxKind.main,
            currency: 'YER',
            isMain: true,
            createdAt: now,
            updatedAt: now,
          ),
        );
        mainBox = (await repo.cashboxes(respectScope: false))
            .firstWhere((c) => c.id == boxId);
      }
      await repo.addManualCashboxMove(
        cashboxId: mainBox.id!,
        direction: 'in',
        amount: 200000,
        description: 'رصيد افتتاحي',
      );

      final empId = await repo.saveEmployee(
        Employee(
          name: 'أحمد الموظف',
          baseSalary: 100000,
          currency: 'YER',
          createdAt: now,
          updatedAt: now,
        ),
      );

      // رفض عملة غير مطابقة لعملة الموظف
      await expectLater(
        repo.addEmployeeLedgerEntry(
          employeeId: empId,
          kind: EmployeeLedgerKind.advance,
          amount: 100,
          currency: 'USD',
          cashboxId: mainBox.id,
        ),
        throwsA(isA<StateError>()),
      );

      await repo.addEmployeeLedgerEntry(
        employeeId: empId,
        kind: EmployeeLedgerKind.advance,
        amount: 20000,
        currency: 'YER',
        cashboxId: mainBox.id,
      );

      // رفض استقطاع سلفة يتجاوز الرصيد الفعلي
      await expectLater(
        repo.payEmployeeSalary(
          employeeId: empId,
          periodMonth: '2026-12',
          advanceDeduction: 25000,
          cashboxId: mainBox.id,
        ),
        throwsA(isA<StateError>()),
      );

      final paid = await repo.payEmployeeSalary(
        employeeId: empId,
        periodMonth: '2026-12',
        bonus: 10000,
        advanceDeduction: 20000,
        cashboxId: mainBox.id,
      );
      expect(paid.netPaid, closeTo(90000.0, 0.001));

      // رفض صرف نفس الشهر مرتين
      await expectLater(
        repo.payEmployeeSalary(
          employeeId: empId,
          periodMonth: '2026-12',
          cashboxId: mainBox.id,
        ),
        throwsA(isA<StateError>()),
      );

      // عكس مسير الراتب يعيد رصيد الصندوق ورصيد السلف
      final reversedCount = await repo.reversePayroll(paid.salaryEntryId);
      expect(reversedCount, 3); // salary + bonus + repayment

      final cbAfterReverse = (await repo.cashboxes(respectScope: false))
          .firstWhere((c) => c.id == mainBox.id);
      expect(cbAfterReverse.currentBalance, closeTo(180000.0, 0.001));

      final byCur = await repo.employeeOutstandingAdvancesByCurrency();
      expect(byCur[empId]?['YER'], closeTo(20000.0, 0.001));
    });

    test('[EMP-H1] cashier cannot manage employees or payroll', () async {
      final now = DateTime.now();
      final cashierPerms = defaultPerms(UserRole.cashier);
      expect(cashierPerms['manage_employees'], isFalse);
      expect(cashierPerms['manage_payroll'], isFalse);
      expect(defaultPerms(UserRole.admin)['manage_employees'], isTrue);
      expect(defaultPerms(UserRole.admin)['manage_payroll'], isTrue);
      expect(defaultPerms(UserRole.agent)['manage_employees'], isTrue);
      expect(defaultPerms(UserRole.agent)['manage_payroll'], isTrue);

      final cashierId = await repo.saveUser(
        AppUser(
          name: 'كاشير اختبار',
          email: 'cashier-r4@test.local',
          role: UserRole.cashier,
          permissions: cashierPerms,
          isMe: true,
          createdAt: now,
          updatedAt: now,
        ),
      );
      await repo.setCurrentUser(cashierId);

      await expectLater(
        repo.saveEmployee(
          Employee(
            name: 'محاولة غير مصرح بها',
            baseSalary: 50000,
            createdAt: now,
            updatedAt: now,
          ),
        ),
        throwsA(isA<StateError>()),
      );
      await expectLater(
        repo.payEmployeeSalary(
          employeeId: 1,
          periodMonth: '2026-12',
        ),
        throwsA(isA<StateError>()),
      );
    });
  });

  group('Round 5 — SnapshotApply ERP Atomicity & FK Order', () {
    test('[SNP-C1][SNP-H1] applies ERP tables with FK ON and rolls back on critical ERP error', () async {
      final ws = repo.requireWorkspaceId;
      final nowIso = DateTime.now().toIso8601String();
      final okSnap = <String, Object?>{
        'workspaces': [
          {'id': ws, 'name': 'منشأة اللقطة'}
        ],
        'devices': [
          {'id': 'DEV-HOST', 'workspace_id': ws, 'name': 'المالك', 'is_owner': 1, 'is_paired': 1}
        ],
        'cashboxes': [
          {'id': 11, 'workspace_id': ws, 'name': 'الصندوق الرئيسي', 'currency': 'YER', 'is_main': 1, 'active': 1, 'created_at': nowIso, 'updated_at': nowIso}
        ],
        'expense_categories': [
          {'id': 21, 'workspace_id': ws, 'name': 'رواتب وأجور', 'active': 1, 'created_at': nowIso, 'updated_at': nowIso}
        ],
        'warehouses': [
          {'id': 31, 'workspace_id': ws, 'name': 'المخزن الرئيسي', 'is_default': 1, 'active': 1, 'created_at': nowIso, 'updated_at': nowIso}
        ],
        'employees': [
          {'id': 41, 'workspace_id': ws, 'name': 'موظف اللقطة', 'base_salary': 50000, 'currency': 'YER', 'active': 1, 'created_at': nowIso, 'updated_at': nowIso}
        ],
        'employee_ledger': [
          {'id': 51, 'workspace_id': ws, 'employee_id': 41, 'kind': 'advance', 'amount': 5000, 'currency': 'YER', 'cashbox_id': 11, 'date': nowIso, 'created_at': nowIso, 'updated_at': nowIso}
        ],
        'accounts': const [],
        'items': const [],
        'users': const [],
      };

      await SnapshotApply.applySnapshot(() async => db, 'DEV-MEMBER', okSnap);
      expect((await db.query('employee_ledger')).length, 1);

      final badSnap = <String, Object?>{
        ...okSnap,
        'employee_ledger': [
          // amount <= 0 ينتهك قيد CHECK (amount > 0) في جدول employee_ledger الحرج
          {'id': 52, 'workspace_id': ws, 'employee_id': 41, 'kind': 'advance', 'amount': -100, 'currency': 'YER', 'date': nowIso, 'created_at': nowIso, 'updated_at': nowIso}
        ],
      };

      await expectLater(
        SnapshotApply.applySnapshot(() async => db, 'DEV-MEMBER', badSnap),
        throwsA(anything),
      );
      // التحقق من التراجع الذري الكامل وبقاء البيانات السابقة سليمة
      final ledAfter = await db.query('employee_ledger');
      expect(ledAfter.length, 1);
      expect(ledAfter.first['id'], 51);
    });
  });
}
