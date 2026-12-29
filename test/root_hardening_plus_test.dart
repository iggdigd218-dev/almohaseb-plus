import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexora_app/core/accounting.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/services/cashbox_ledger_service.dart';
import 'package:nexora_app/data/sync/cloud_write_guard.dart';
import 'package:nexora_app/data/sync/device_id.dart';
import 'package:nexora_app/data/sync/snapshot_apply.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  group('CloudWriteGuard & INT64-safe snapshot checksums', () {
    test('clampCanonicalInt and sanitizeFinancialLimit bound extreme values', () {
      expect(
        CloudWriteGuard.clampCanonicalInt(2e19),
        CloudWriteGuard.kInt64Max,
      );
      expect(
        CloudWriteGuard.clampCanonicalInt(-2e19),
        CloudWriteGuard.kInt64Min,
      );
      expect(CloudWriteGuard.clampCanonicalInt(double.nan), 0);
      expect(CloudWriteGuard.clampCanonicalInt(double.infinity), 0);
      expect(CloudWriteGuard.clampCanonicalInt(42.0), 42);

      expect(
        CloudWriteGuard.sanitizeFinancialLimit(2e19),
        CloudWriteGuard.kMaxSafeFinancialValue,
      );
      expect(CloudWriteGuard.sanitizeFinancialLimit(-50), 0);
      expect(CloudWriteGuard.sanitizeFinancialLimit(double.nan), 0);
      expect(CloudWriteGuard.sanitizeFinancialLimit(5000), 5000);
    });

    test('evaluateOverwriteGuard blocks destructive overwrites and allows valid sync', () {
      const richRemote = CloudDatasetCounts(
        accounts: 63,
        transactions: 485,
        vouchers: 10,
        items: 50,
        currencies: 3,
      );
      const degradedLocal = CloudDatasetCounts(
        accounts: 12,
        transactions: 31,
        vouchers: 0,
        items: 2,
        currencies: 0,
      );

      expect(
        CloudWriteGuard.evaluateOverwriteGuard(
          local: const CloudDatasetCounts(),
          remote: richRemote,
        ).reasonCode,
        'empty_over_populated',
      );
      expect(
        CloudWriteGuard.evaluateOverwriteGuard(
          local: richRemote,
          remote: richRemote,
          remoteAuthDenied: true,
        ).reasonCode,
        'remote_auth_denied',
      );
      expect(
        CloudWriteGuard.evaluateOverwriteGuard(
          local: degradedLocal,
          remote: richRemote,
        ).reasonCode,
        'missing_currencies',
      );
      expect(
        CloudWriteGuard.evaluateOverwriteGuard(
          local: const CloudDatasetCounts(
            accounts: 12,
            transactions: 31,
            currencies: 3,
          ),
          remote: richRemote,
        ).reasonCode,
        'accounts_sharp_drop',
      );
      expect(
        CloudWriteGuard.evaluateOverwriteGuard(
          local: const CloudDatasetCounts(
            accounts: 60,
            transactions: 50,
            currencies: 3,
          ),
          remote: richRemote,
        ).reasonCode,
        'transactions_sharp_drop',
      );
      expect(
        CloudWriteGuard.evaluateOverwriteGuard(
          local: richRemote,
          remote: richRemote,
          localBuild: 454,
          remoteBuild: 456,
        ).reasonCode,
        'older_app_build',
      );
      expect(
        CloudWriteGuard.evaluateOverwriteGuard(
          local: const CloudDatasetCounts(
            accounts: 64,
            transactions: 490,
            vouchers: 10,
            items: 51,
            currencies: 3,
          ),
          remote: richRemote,
          localBuild: 456,
          remoteBuild: 455,
        ).allowed,
        isTrue,
      );
    });

    test('isWipeBurstBlocked enforces owner and non-owner delete caps', () {
      expect(
        CloudWriteGuard.isWipeBurstBlocked(
          deleteCountInWindow: 0,
          isAuthorizedOwner: false,
        ),
        isFalse,
      );
      expect(
        CloudWriteGuard.isWipeBurstBlocked(
          deleteCountInWindow: 6,
          isAuthorizedOwner: false,
        ),
        isTrue,
      );
      expect(
        CloudWriteGuard.isWipeBurstBlocked(
          deleteCountInWindow: 6,
          isAuthorizedOwner: true,
        ),
        isFalse,
      );
      expect(
        CloudWriteGuard.isWipeBurstBlocked(
          deleteCountInWindow: 11,
          isAuthorizedOwner: true,
        ),
        isTrue,
      );
    });

    test('SnapshotApply.computeSnapshotChecksum stays deterministic with 2e19', () {
      final snapA = <String, Object?>{
        'accounts': [
          {'id': 1, 'credit_limit': 2e19},
        ],
      };
      final snapB = <String, Object?>{
        'accounts': [
          {'id': 1, 'credit_limit': CloudWriteGuard.kInt64Max},
        ],
      };
      expect(
        SnapshotApply.computeSnapshotChecksum(snapA),
        SnapshotApply.computeSnapshotChecksum(snapB),
      );
    });
  });

  group('Android hardware identity validation', () {
    test('isUsableAndroidId rejects blank, unknown, short, and emulator IDs', () {
      expect(isUsableAndroidId(null), isFalse);
      expect(isUsableAndroidId(''), isFalse);
      expect(isUsableAndroidId('   '), isFalse);
      expect(isUsableAndroidId('unknown'), isFalse);
      expect(isUsableAndroidId('12345'), isFalse);
      expect(isUsableAndroidId('9774d56d682e549c'), isFalse);
      expect(isUsableAndroidId('9774D56D682E549C'), isFalse);
      expect(isUsableAndroidId('a1b2c3d4e5f60718'), isTrue);
    });
  });

  group('Cashbox integrity & Expense separation/drill-down', () {
    late Directory tmp;
    late Database db;
    late Repo repo;

    setUp(() async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      tmp = await Directory.systemTemp.createTemp('nexora_root_hardening_');
      db = await databaseFactory.openDatabase(
        '${tmp.path}/test.db',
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
      if (await tmp.exists()) {
        await tmp.delete(recursive: true);
      }
    });

    test('CashboxLedgerService flags zero-move cashbox when cashflow transactions exist', () async {
      final ws = repo.requireWorkspaceId;
      final now = DateTime.now().toIso8601String();
      await db.insert('transactions', {
        'workspace_id': ws,
        'type': 'inflow',
        'amount': 15000.0,
        'currency': 'YER',
        'rate': 1.0,
        'description': 'مقبوض نقدي غير مربوط',
        'date': now,
        'deleted_at': '',
        'created_at': now,
        'updated_at': now,
      });

      final report = await CashboxLedgerService.inspectDetailedHealth(
        db,
        workspaceId: ws,
      );
      expect(report.isValid, isFalse);
      expect(report.unlinkedCashflowTxCount, 1);
      expect(report.anomalyCount, greaterThan(0));
      expect(
        report.anomalies.any(
          (a) => a.contains('missing_cashbox_moves_vs_transactions=1(YER)'),
        ),
        isTrue,
      );
    });

    test('expenseBreakdown separates expense from outflow and provides full details', () async {
      final now = DateTime.now();
      final boxes = await repo.cashboxes(respectScope: false);
      final mainBox = boxes.firstWhere((c) => c.isMain);
      await repo.addManualCashboxMove(
        cashboxId: mainBox.id!,
        direction: 'in',
        amount: 50000,
        description: 'تغذية اختبارية للصندوق',
      );

      await repo.saveTx(
        Tx(
          type: OpType.expense,
          amount: 12000,
          currency: 'YER',
          cashboxId: mainBox.id,
          description: 'فاتورة كهرباء المحل',
          reference: 'EXP-101',
          cashierName: 'أحمد',
          date: now,
          createdAt: now,
          updatedAt: now,
        ),
      );
      await repo.saveTx(
        Tx(
          type: OpType.outflow,
          amount: 35100,
          currency: 'YER',
          description: 'سحب نقدي عام',
          date: now,
          createdAt: now,
          updatedAt: now,
        ),
      );

      final defaultBreakdown = await repo.expenseBreakdown();
      final generalDefault =
          defaultBreakdown.where((b) => b.label == 'مصروفات عامة').toList();
      expect(generalDefault, hasLength(1));
      expect(generalDefault.first.count, 1);
      expect(generalDefault.first.total, closeTo(12000.0, 0.001));

      final withOutflow = await repo.expenseBreakdown(includeOutflow: true);
      final generalAll =
          withOutflow.where((b) => b.label == 'مصروفات عامة').toList();
      expect(generalAll.first.count, 2);
      expect(generalAll.first.total, closeTo(47100.0, 0.001));

      final details = await repo.expenseBreakdownDetails(onlyGeneral: true);
      expect(details, hasLength(1));
      expect(details.first.description, 'فاتورة كهرباء المحل');
      expect(details.first.reference, 'EXP-101');
      expect(details.first.cashierName, 'أحمد');
      expect(details.first.type, 'expense');
      expect(details.first.convertedAmount, closeTo(12000.0, 0.001));
    });
  });

  group('Firebase rules non-breaking additive isolation', () {
    test('database.rules.json and rules.license-hardened.json match and add isolated namespaces', () {
      final f1 = File('firebase/database.rules.json');
      final f2 = File('firebase/rules.license-hardened.json');
      expect(f1.existsSync(), isTrue);
      expect(f2.existsSync(), isTrue);
      final s1 = f1.readAsStringSync();
      final s2 = f2.readAsStringSync();
      expect(s1, s2);
      final decoded = jsonDecode(s1) as Map<String, dynamic>;
      final rules = decoded['rules'] as Map<String, dynamic>;
      expect(rules.containsKey('workspaces'), isTrue);
      expect(rules.containsKey('backups_vault'), isTrue);
      expect(rules.containsKey('plus_ledgers'), isTrue);
    });
  });
}
