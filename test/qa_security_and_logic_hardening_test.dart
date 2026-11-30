import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexora_app/core/accounting.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/format.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/core/security.dart';
import 'package:nexora_app/data/providers.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/sync/apply_remote.dart';
import 'package:nexora_app/data/sync/conflict_resolver.dart';
import 'package:nexora_app/data/sync/operation.dart';
import 'package:nexora_app/ui/reports_screen.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _FakePathProvider extends PathProviderPlatform
    with MockPlatformInterfaceMixin {
  _FakePathProvider(this.root);
  final String root;

  @override
  Future<String?> getApplicationDocumentsPath() async => root;

  @override
  Future<String?> getApplicationSupportPath() async => root;

  @override
  Future<String?> getTemporaryPath() async => root;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  final now = DateTime.utc(2026, 11, 30, 10, 0, 0);

  group('QA Security & Accounting Logic Hardening (3.98.64)', () {
    late Directory tempDir;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      tempDir = await Directory.systemTemp.createTemp('nexora_sec_hardening_');
    });

    tearDown(() async {
      await AppDatabase.instance.closeAndResetWorkspace();
      try {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      } catch (_) {}
    });

    test('SEC-01 Security.constantTimeEquals & POS Master PIN hashing + legacy upgrade', () async {
      expect(Security.constantTimeEquals('1234', '1234'), isTrue);
      expect(Security.constantTimeEquals('1234', '1235'), isFalse);
      expect(Security.constantTimeEquals('1234', '123'), isFalse);

      final db = await databaseFactory.openDatabase(
        p.join(tempDir.path, 'pin.db'),
        options: OpenDatabaseOptions(
          onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON'),
        ),
      );
      await AppDatabase.createSchema(db);
      final repo = Repo(databaseProvider: () async => db);
      await repo.initSyncInfra();

      await expectLater(
        () => repo.setPosMasterPin('123'),
        throwsArgumentError,
      );

      await repo.setPosMasterPin('4321');
      final rawStored = await repo.getSetting('pos.master_pin');
      expect(rawStored, isNotNull);
      expect(rawStored, startsWith('v2\$'));
      expect(rawStored, isNot('4321'));

      expect(await repo.verifyPosMasterPin('4321'), isTrue);
      expect(await repo.verifyPosMasterPin('9999'), isFalse);
      expect(await repo.verifyPosMasterPin(''), isFalse);

      // توافق خلفي: قيمة نصية قديمة تُقبل مع ترقية صامتة إلى v2$ للمالك
      await repo.setSetting('pos.master_pin', '8765');
      expect(await repo.verifyPosMasterPin('8765'), isTrue);
      final upgraded = await repo.getSetting('pos.master_pin');
      expect(upgraded, startsWith('v2\$'));
      expect(await repo.verifyPosMasterPin('8765'), isTrue);

      await repo.setPosMasterPin('');
      expect((await repo.getSetting('pos.master_pin') ?? '').trim(), isEmpty);
      expect(await repo.verifyPosMasterPin('8765'), isFalse);

      await db.close();
    });

    test('SEC-02 Biometric & AutoLock settings mirror cleanly to SharedPreferences', () async {
      final db = await databaseFactory.openDatabase(
        p.join(tempDir.path, 'mirror.db'),
        options: OpenDatabaseOptions(
          onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON'),
        ),
      );
      await AppDatabase.createSchema(db);
      final repo = Repo(databaseProvider: () async => db);
      await repo.initSyncInfra();

      await repo.setSetting('biometric', '1');
      await repo.setSetting('autoLock', '1');
      var prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool(Security.kPrefBiometricMirror), isTrue);
      expect(prefs.getBool(Security.kPrefAutoLockMirror), isTrue);

      await repo.setSetting('biometric', '0');
      await repo.setSetting('autoLock', '0');
      prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool(Security.kPrefBiometricMirror), isFalse);
      expect(prefs.getBool(Security.kPrefAutoLockMirror), isFalse);

      await db.close();
    });

    test('ISOL-01 AppDatabase.replaceDatabaseFile isolates target workspace DB file', () async {
      final origPathProvider = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _FakePathProvider(tempDir.path);
      try {
        // تحضير ملف قاعدة مصدر جاهز للاستعادة لمنشأة beta
        final srcPath = p.join(tempDir.path, 'restore_src.db');
        final srcDb = await databaseFactory.openDatabase(
          srcPath,
          options: OpenDatabaseOptions(
            version: AppDatabase.schemaVersion,
            onCreate: (d, _) => AppDatabase.createSchema(d),
          ),
        );
        await AppDatabase.ensureFullSchema(srcDb);
        await srcDb.insert(
          'settings',
          {'key': 'businessName', 'value': 'متجر بيتا'},
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
        await srcDb.close();

        // فتح قاعدة منشأة alpha النشطة أولاً
        final dbA = await AppDatabase.instance.openForWorkspace('ws_alpha');
        expect(dbA, isNull);
        final openedA = await AppDatabase.instance.database;
        await openedA.insert(
          'settings',
          {'key': 'businessName', 'value': 'متجر ألفا'},
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
        final pathA = openedA.path;
        expect(p.basename(pathA), 'nexora_ws_alpha.db');

        // استعادة نسخة تعود إلى ws_beta أثناء تفعيل ws_alpha
        final restoredB = await AppDatabase.instance.replaceDatabaseFile(
          File(srcPath),
          workspaceId: 'ws_beta',
        );
        expect(p.basename(restoredB.path), 'nexora_ws_beta.db');
        expect(AppDatabase.activeWorkspaceId, 'ws_beta');

        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getString(AppDatabase.kPrefActiveWorkspaceId), 'ws_beta');

        final bSettings = await restoredB.query(
          'settings',
          where: 'key = ?',
          whereArgs: ['businessName'],
        );
        expect(bSettings.single['value'], 'متجر بيتا');

        // التأكد من بقاء قاعدة ws_alpha سليمة ولم يُستبدل ملفها
        await AppDatabase.instance.close();
        final verifyA = await databaseFactory.openDatabase(
          pathA,
          options: OpenDatabaseOptions(readOnly: true),
        );
        final aSettings = await verifyA.query(
          'settings',
          where: 'key = ?',
          whereArgs: ['businessName'],
        );
        expect(aSettings.single['value'], 'متجر ألفا');
        await verifyA.close();
      } finally {
        await AppDatabase.instance.closeAndResetWorkspace();
        PathProviderPlatform.instance = origPathProvider;
      }
    });

    test('SYNC-01 OpKind.restore inserts missing deleted tx and restores invoice lines', () async {
      final db = await databaseFactory.openDatabase(
        p.join(tempDir.path, 'restore_op.db'),
        options: OpenDatabaseOptions(
          onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON'),
        ),
      );
      await AppDatabase.createSchema(db);
      final repo = Repo(databaseProvider: () async => db);
      await repo.initSyncInfra();

      await db.insert('accounts', {
        'id': 501,
        'name': 'عميل الاستعادة',
        'kind': 'customer',
        'currency': 'YER',
        'created_at': now.toIso8601String(),
        'updated_at': now.toIso8601String(),
      });

      final op = SyncOperation(
        id: 'OP-RESTORE-TX-1',
        deviceId: 'DEVICE-REMOTE-A',
        workspaceId: 'default',
        userId: null,
        entityType: EntityKind.tx,
        entityId: '7001',
        opType: OpKind.restore,
        version: 2,
        parentOpId: '',
        payload: {
          'row': {
            'id': 7001,
            'account_id': 501,
            'type': 'revenue',
            'amount': 2500.0,
            'currency': 'YER',
            'description': 'فاتورة مستعادة',
            'date': now.toIso8601String(),
            'deleted_at': now.toIso8601String(),
            'created_at': now.toIso8601String(),
            'updated_at': now.toIso8601String(),
          },
          'lines': [
            {
              'name': 'صنف مستعاد',
              'unit': 'حبة',
              'quantity': 2.0,
              'unit_price': 1250.0,
              'total': 2500.0,
            },
          ],
        },
        deviceTime: now.toIso8601String(),
        timestamp: now.toIso8601String(),
      );

      await db.transaction((txn) async {
        final applied =
            await repo.applyRemoteOperation(txn, op, ConflictResolver());
        expect(applied, isTrue);
      });

      final txRows = await db.query(
        'transactions',
        where: 'id = ?',
        whereArgs: [7001],
      );
      expect(txRows, hasLength(1));
      expect(txRows.first['deleted_at'], '');
      expect(txRows.first['description'], 'فاتورة مستعادة');

      final lineRows = await db.query(
        'transaction_items',
        where: 'tx_id = ?',
        whereArgs: [7001],
      );
      expect(lineRows, hasLength(1));
      expect(lineRows.first['name'], 'صنف مستعاد');
      expect((lineRows.first['total'] as num).toDouble(), 2500.0);

      await db.close();
    });

    test('REP-01 Multi-currency normalization & P&L cash inflow/outflow isolation', () {
      const currencies = [
        CurrencyDef('YER', 'الريال اليمني', 'ر.ي', 0, 1.0),
        CurrencyDef('USD', 'الدولار الأمريكي', r'$', 2, 530.0),
      ];
      final accounts = [
        Account(
          id: 1,
          name: 'عميل دولار',
          kind: AccountKind.customer,
          currency: 'USD',
          createdAt: now,
          updatedAt: now,
        ),
        Account(
          id: 2,
          name: 'عميل ريال',
          kind: AccountKind.customer,
          currency: 'YER',
          createdAt: now,
          updatedAt: now,
        ),
      ];
      final txs = [
        Tx(
          id: 1,
          accountId: 1,
          type: OpType.revenue,
          amount: 100,
          currency: 'USD',
          rate: 530,
          description: 'مبيعات دولار',
          date: now,
          createdAt: now,
          updatedAt: now,
        ),
        Tx(
          id: 2,
          accountId: 2,
          type: OpType.expense,
          amount: 10000,
          currency: 'YER',
          description: 'إيجار',
          date: now,
          createdAt: now,
          updatedAt: now,
        ),
        // القبض والصرف النقدي لتسوية الذمم لا يُحسب كإيراد أو مصروف في P&L
        Tx(
          id: 3,
          accountId: 2,
          type: OpType.inflow,
          amount: 40000,
          currency: 'YER',
          description: 'سند قبض',
          date: now,
          createdAt: now,
          updatedAt: now,
        ),
        Tx(
          id: 4,
          accountId: 2,
          type: OpType.outflow,
          amount: 5000,
          currency: 'YER',
          description: 'سند صرف',
          date: now,
          createdAt: now,
          updatedAt: now,
        ),
      ];

      final reportData = ReportData(
        txs: txs,
        accounts: accounts,
        balances: const {1: 100.0, 2: 2000.0},
        txCount: const {1: 1, 2: 3},
      );

      final summary = buildReport(
        ReportTab.summary,
        reportData,
        currencies,
        PeriodUnit.month,
      );
      expect(summary.summary[0], ('إجمالي المبيعات', Fmt.money(53000)));
      expect(summary.summary[1], ('إجمالي المستحق لنا', Fmt.money(55000)));

      final pl = buildReport(
        ReportTab.pl,
        reportData,
        currencies,
        PeriodUnit.month,
      );
      expect(pl.summary[1], ('الإيرادات', Fmt.money(53000)));
      expect(pl.summary[2], ('المصروفات', Fmt.money(10000)));
      expect(pl.summary[3], ('صافي الربح/الخسارة', Fmt.money(43000)));
      expect(
        pl.rows.any((r) => r[0] == 'التحصيلات النقدية (قبض)' && r[1] == Fmt.money(40000)),
        isTrue,
      );
      expect(
        pl.rows.any((r) => r[0] == 'المدفوعات النقدية (صرف)' && r[1] == Fmt.money(5000)),
        isTrue,
      );
    });
  });
}
