import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:nexora_app/core/accounting.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/format.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/data/providers.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/sync/cloud_control_service.dart';
import 'package:nexora_app/data/sync/subscription_guard.dart';
import 'package:nexora_app/data/sync/sync_engine.dart';
import 'package:nexora_app/ui/home_shell.dart';
import 'package:nexora_app/ui/reports_screen.dart';
import 'package:nexora_app/ui/settings_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Future<(Repo, Database, Directory, SyncEngine)> _openTestRepo(
  String prefix,
) async {
  final dir = await Directory.systemTemp.createTemp('nexora_${prefix}_');
  final db = await databaseFactory.openDatabase(
    '${dir.path}/test.db',
    options: OpenDatabaseOptions(
      onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON'),
    ),
  );
  await AppDatabase.createSchema(db);
  await AppDatabase.migrateToV23(db);
  await AppDatabase.migrateToV24(db);
  await AppDatabase.migrateToV25(db);
  await AppDatabase.migrateToV26(db);
  await AppDatabase.migrateToV27(db);
  await AppDatabase.migrateToV29(db);
  await AppDatabase.migrateToV30(db);
  await AppDatabase.migrateToV31(db);
  await AppDatabase.migrateToV32(db);
  await AppDatabase.migrateToV33(db);
  await AppDatabase.migrateToV34(db);
  await AppDatabase.migrateToV35(db);
  await AppDatabase.ensureLatestColumns(db);
  final repo = Repo(databaseProvider: () async => db);
  await repo.initSyncInfra();
  final engine = SyncEngine(repo: repo, dbProvider: () async => db);
  return (repo, db, dir, engine);
}

Future<void> _cleanupTest(
  WidgetTester tester, {
  SyncEngine? engine,
  ProviderContainer? container,
  Database? db,
  Directory? dir,
}) async {
  CloudControlService.instance.stop();
  engine?.stop();
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.runAsync(
    () => Future<void>.delayed(const Duration(milliseconds: 80)),
  );
  await tester.pump(const Duration(seconds: 15));
  await tester.runAsync(() async {
    container?.dispose();
    await Future<void>.delayed(const Duration(milliseconds: 40));
    if (db != null) {
      await db.close().timeout(const Duration(seconds: 5), onTimeout: () {});
    }
    if (dir != null && await dir.exists()) {
      await dir.delete(recursive: true);
    }
  });
}

void main() {
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await initializeDateFormatting('ar');
  });

  group('Reports Hub, Device/User Report & Member Settings RBAC (v3.99.0)', () {
    test('DrawerItems.of exposes AppScreen.settings for all member roles', () {
      for (final role in UserRole.values) {
        final u = AppUser(
          id: 10 + role.index,
          name: 'مستخدم ${role.label}',
          role: role,
          permissions: defaultPerms(role),
          createdAt: DateTime(2026, 12, 1),
          updatedAt: DateTime(2026, 12, 1),
        );
        final memberScreens = DrawerItems.of(
          user: u,
          isOwner: false,
          workspaceMode: 'member',
        );
        expect(
          memberScreens.contains(AppScreen.settings),
          isTrue,
          reason: 'Role ${role.name} in member mode must retain AppScreen.settings',
        );
        final sys = DrawerItems.systemMenuScreens(
          allowed: memberScreens,
          allowGroup: false,
        );
        expect(sys.contains(AppScreen.settings), isTrue);
      }
    });

    test('allowedReportTabs hides manager-only profit tabs for non-manager members', () {
      final nonManagerTabs = allowedReportTabs(
        restaurantSimple: false,
        isManager: false,
      );
      expect(nonManagerTabs, isNot(contains(ReportTab.pl)));
      expect(nonManagerTabs, isNot(contains(ReportTab.itemProfits)));
      expect(nonManagerTabs, contains(ReportTab.deviceUserSales));
      expect(nonManagerTabs, contains(ReportTab.customerBalances));
      expect(nonManagerTabs, contains(ReportTab.supplierBalances));
      expect(nonManagerTabs, contains(ReportTab.inventoryValuation));

      final managerTabs = allowedReportTabs(
        restaurantSimple: false,
        isManager: true,
      );
      expect(managerTabs, contains(ReportTab.pl));
      expect(managerTabs, contains(ReportTab.itemProfits));
      expect(managerTabs, contains(ReportTab.deviceUserSales));

      final restSimpleNonMgr = allowedReportTabs(
        restaurantSimple: true,
        isManager: false,
      );
      expect(restSimpleNonMgr, contains(ReportTab.deviceUserSales));
      expect(restSimpleNonMgr, isNot(contains(ReportTab.pl)));
    });

    test('buildReport(deviceUserSales) aggregates cash, credit, returns & net per device and user', () {
      final t1 = DateTime(2026, 12, 10, 10, 0);
      final t2 = DateTime(2026, 12, 10, 12, 0);
      final t3 = DateTime(2026, 12, 10, 14, 0);
      final t4 = DateTime(2026, 12, 10, 15, 0);

      final data = ReportData(
        txs: [
          Tx(
            id: 1,
            type: OpType.revenue,
            amount: 5000,
            currency: 'YER',
            date: t1,
            description: 'فاتورة نقدية',
            deviceId: 'DEV-A',
            cashierName: 'أحمد الكاشير',
            createdAt: t1,
            updatedAt: t1,
          ),
          Tx(
            id: 2,
            type: OpType.debit,
            accountId: 10,
            accountKind: AccountKind.customer,
            amount: 3000,
            currency: 'YER',
            date: t2,
            description: 'فاتورة آجلة',
            deviceId: '',
            createdByUserId: 7,
            createdAt: t2,
            updatedAt: t2,
          ),
          Tx(
            id: 3,
            type: OpType.outflow,
            amount: 1000,
            currency: 'YER',
            date: t3,
            description: 'مرتجع مبيعات #1',
            category: 'مرتجع مبيعات',
            deviceId: 'DEV-A',
            cashierName: 'أحمد الكاشير',
            createdAt: t3,
            updatedAt: t3,
          ),
          Tx(
            id: 4,
            type: OpType.outflow,
            docKind: 'purchase',
            amount: 9000,
            currency: 'YER',
            date: t4,
            description: 'فاتورة مشتريات',
            deviceId: 'DEV-A',
            cashierName: 'أحمد الكاشير',
            createdAt: t4,
            updatedAt: t4,
          ),
        ],
        accounts: [
          Account(
            id: 10,
            name: 'عميل التجزئة',
            kind: AccountKind.customer,
            currency: 'YER',
            createdAt: t1,
            updatedAt: t1,
          ),
        ],
        balances: const {10: 3000},
        txCount: const {10: 1},
        deviceNames: const {
          'DEV-A': 'كاشير الصالة 1',
          'DEV-B': 'جهاز التوصيل',
        },
        userNames: const {
          7: 'سالم الموظف',
        },
        opDeviceByTxId: const {
          2: 'DEV-B',
        },
      );

      final table = buildReport(
        ReportTab.deviceUserSales,
        data,
        kDefaultCurrencies,
        PeriodUnit.month,
        defaultCurrency: 'YER',
      );

      expect(table.rows.length, 4);
      final devARow = table.rows.firstWhere((r) => r[0] == 'كاشير الصالة 1');
      expect(devARow[1], 'جهاز نقطة بيع');
      expect(devARow[2], Fmt.money(5000));
      expect(devARow[3], Fmt.money(0));
      expect(devARow[4], Fmt.money(1000));
      expect(devARow[5], Fmt.money(4000));
      expect(devARow[6], '2');

      final devBRow = table.rows.firstWhere((r) => r[0] == 'جهاز التوصيل');
      expect(devBRow[3], Fmt.money(3000));
      expect(devBRow[5], Fmt.money(3000));

      final userAhmed = table.rows.firstWhere((r) => r[0] == 'أحمد الكاشير');
      expect(userAhmed[1], 'كاشير / مستخدم');
      expect(userAhmed[5], Fmt.money(4000));

      final userSalem = table.rows.firstWhere((r) => r[0] == 'سالم الموظف');
      expect(userSalem[5], Fmt.money(3000));

      final sumMap = {for (final e in table.summary) e.$1: e.$2};
      expect(sumMap['صافي مبيعات الأجهزة'], Fmt.money(7000));
      expect(sumMap['المبيعات النقدية'], Fmt.money(5000));
      expect(sumMap['المبيعات الآجلة'], Fmt.money(3000));
      expect(sumMap['إجمالي المرتجعات'], Fmt.money(1000));
    });

    test('buildReport builds customerBalances, supplierBalances, itemProfits and inventoryValuation cleanly', () {
      final now = DateTime(2026, 12, 12);
      final data = ReportData(
        txs: [
          Tx(
            id: 1,
            type: OpType.revenue,
            amount: 4000,
            currency: 'YER',
            date: now,
            description: 'مبيع نقدي',
            createdAt: now,
            updatedAt: now,
          ),
        ],
        accounts: [
          Account(
            id: 1,
            name: 'عميل الوفاء',
            kind: AccountKind.customer,
            currency: 'YER',
            createdAt: now,
            updatedAt: now,
          ),
          Account(
            id: 2,
            name: 'مورد الجملة',
            kind: AccountKind.supplier,
            currency: 'YER',
            createdAt: now,
            updatedAt: now,
          ),
        ],
        balances: const {1: 1500, 2: -2200},
        txCount: const {1: 2, 2: 1},
        items: [
          Item(
            id: 1,
            name: 'شاي عدني',
            buyPrice: 400,
            sellPrice: 600,
            quantity: 10,
            createdAt: now,
            updatedAt: now,
          ),
        ],
        inventoryStats: const {
          'stockCost': 4000.0,
          'stockValue': 6000.0,
          'expectedProfit': 2000.0,
          'realisedProfit': 1200.0,
        },
        salesSummary: const {
          'allowed': true,
          'costByCurrency': <String, double>{'YER': 2800.0},
          'profitByCurrency': <String, double>{'YER': 1200.0},
          'byItem': <Map<String, Object?>>[
            {'name': 'شاي عدني', 'qty': 6.0, 'amount': 3600.0, 'percent': 90.0},
          ],
        },
      );

      final custTable = buildReport(
        ReportTab.customerBalances,
        data,
        kDefaultCurrencies,
        PeriodUnit.month,
      );
      expect(custTable.rows.single[1], 'عميل الوفاء');
      expect(custTable.rows.single[2], Fmt.money(1500));

      final suppTable = buildReport(
        ReportTab.supplierBalances,
        data,
        kDefaultCurrencies,
        PeriodUnit.month,
      );
      expect(suppTable.rows.single[1], 'مورد الجملة');
      expect(suppTable.rows.single[2], Fmt.money(2200));

      final profitTable = buildReport(
        ReportTab.itemProfits,
        data,
        kDefaultCurrencies,
        PeriodUnit.month,
        defaultCurrency: 'YER',
      );
      expect(
        profitTable.rows.any(
          (r) => r[0] == 'صافي الربح الفعلي من المبيعات' && r[1] == Fmt.money(1200),
        ),
        isTrue,
      );

      final invTable = buildReport(
        ReportTab.inventoryValuation,
        data,
        kDefaultCurrencies,
        PeriodUnit.month,
        defaultCurrency: 'YER',
      );
      expect(invTable.rows.single[0], 'شاي عدني');
      expect(invTable.rows.single[6], isNotEmpty); // العملة
      expect(invTable.rows.single[7], 'متوفر');
    });

    testWidgets(
        'SettingsScreen exposes Appearance & Device cards to cashier while hiding admin sections',
        (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      Repo? repo;
      Database? db;
      Directory? dir;
      SyncEngine? engine;
      ProviderContainer? container;

      final cashierUser = AppUser(
        id: 22,
        name: 'كاشير الفترة الصباحية',
        role: UserRole.cashier,
        permissions: defaultPerms(UserRole.cashier),
        createdAt: DateTime(2026, 12, 1),
        updatedAt: DateTime(2026, 12, 1),
      );

      await tester.runAsync(() async {
        (repo, db, dir, engine) = await _openTestRepo('member_settings');
        container = ProviderContainer(
          overrides: [
            repoProvider.overrideWithValue(repo!),
            syncEngineProvider.overrideWithValue(engine!),
            subscriptionProvider.overrideWith((ref) async => SubscriptionState.none),
            workspaceModeProvider.overrideWith((ref) async => 'member'),
            isOwnerProvider.overrideWith((ref) async => false),
            currentUserProvider.overrideWith((ref) async => cashierUser),
            ownDeviceNameProvider.overrideWith((ref) async => 'كاشير البوابة'),
          ],
        );
        await Future.wait([
          container!.read(settingsProvider.future),
          container!.read(workspaceModeProvider.future),
          container!.read(isOwnerProvider.future),
          container!.read(currentUserProvider.future),
          container!.read(ownDeviceNameProvider.future),
          container!.read(deviceRoleProvider.future),
        ]);
      });

      try {
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container!,
            child: const MaterialApp(
              locale: Locale('ar'),
              supportedLocales: [Locale('ar'), Locale('en')],
              localizationsDelegates: [
                GlobalMaterialLocalizations.delegate,
                GlobalWidgetsLocalizations.delegate,
                GlobalCupertinoLocalizations.delegate,
              ],
              home: Scaffold(body: SettingsScreen()),
            ),
          ),
        );
        for (var i = 0; i < 4; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump(const Duration(milliseconds: 80));
        }

        expect(find.byKey(const ValueKey('settings_language_card')), findsOneWidget);
        expect(find.text('المظهر والأصوات'), findsOneWidget);
        expect(find.text('جهاز العمل والتحديثات'), findsOneWidget);

        expect(find.text('بيانات المؤسسة'), findsNothing);
        expect(find.text('الأمان'), findsNothing);
        expect(find.text('النظام والمزامنة'), findsNothing);
        expect(find.text('المساعد الذكي (Gemini)'), findsNothing);
      } finally {
        await _cleanupTest(
          tester,
          engine: engine,
          container: container,
          db: db,
          dir: dir,
        );
      }
    });

    testWidgets(
        'ReportsScreen renders Report Directory Hub and hides manager profit reports for non-managers',
        (tester) async {
      tester.view.physicalSize = const Size(430, 1400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      SharedPreferences.setMockInitialValues(<String, Object>{});
      Repo? repo;
      Database? db;
      Directory? dir;
      SyncEngine? engine;
      ProviderContainer? container;

      final dataEntryUser = AppUser(
        id: 23,
        name: 'مدخل بيانات',
        role: UserRole.dataentry,
        permissions: {
          ...defaultPerms(UserRole.dataentry),
          'view_reports': true,
        },
        createdAt: DateTime(2026, 12, 1),
        updatedAt: DateTime(2026, 12, 1),
      );

      await tester.runAsync(() async {
        (repo, db, dir, engine) = await _openTestRepo('reports_hub');
        container = ProviderContainer(
          overrides: [
            repoProvider.overrideWithValue(repo!),
            syncEngineProvider.overrideWithValue(engine!),
            subscriptionProvider.overrideWith((ref) async => SubscriptionState.none),
            workspaceModeProvider.overrideWith((ref) async => 'member'),
            isOwnerProvider.overrideWith((ref) async => false),
            currentUserProvider.overrideWith((ref) async => dataEntryUser),
          ],
        );
        await Future.wait([
          container!.read(settingsProvider.future),
          container!.read(currenciesProvider.future),
          container!.read(allAccountsProvider.future),
          container!.read(reportDataProvider.future),
        ]);
      });

      try {
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container!,
            child: const MaterialApp(
              locale: Locale('ar'),
              supportedLocales: [Locale('ar'), Locale('en')],
              localizationsDelegates: [
                GlobalMaterialLocalizations.delegate,
                GlobalWidgetsLocalizations.delegate,
                GlobalCupertinoLocalizations.delegate,
              ],
              home: Scaffold(body: ReportsScreen()),
            ),
          ),
        );
        for (var i = 0; i < 4; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump(const Duration(milliseconds: 80));
        }

        expect(find.text('دليل التقارير المحاسبية'), findsOneWidget);
        expect(find.text('إحصائيات المستخدمين والأجهزة'), findsOneWidget);
        expect(find.text('الأستاذ العام'), findsOneWidget);
        expect(find.text('رصيد العميل'), findsOneWidget);
        expect(find.text('رصيد المورد'), findsOneWidget);
        expect(find.text('رصيد المخزون'), findsOneWidget);

        // التقارير الربحية الحساسة محجوبة عن غير المدير
        expect(find.text('أرباح البيع'), findsNothing);
        expect(find.text('الأرباح والخسائر'), findsNothing);
      } finally {
        await _cleanupTest(
          tester,
          engine: engine,
          container: container,
          db: db,
          dir: dir,
        );
      }
    });
  });
}
