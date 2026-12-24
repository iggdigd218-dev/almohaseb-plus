import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:nexora_app/core/accounting.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/data/providers.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/sync/cloud_control_service.dart';
import 'package:nexora_app/data/sync/subscription_guard.dart';
import 'package:nexora_app/data/sync/sync_engine.dart';
import 'package:nexora_app/ui/dashboard_screen.dart';
import 'package:nexora_app/ui/home_shell.dart';
import 'package:nexora_app/ui/settings_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const List<AppScreen> _expectedHiddenInSimpleRestaurant = <AppScreen>[
  AppScreen.purchases,
  AppScreen.suppliers,
  AppScreen.accounts,
  AppScreen.vouchers,
  AppScreen.cashboxes,
  AppScreen.warehouses,
  AppScreen.employees,
  AppScreen.currencies,
  AppScreen.reminders,
];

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
    () => Future<void>.delayed(const Duration(milliseconds: 60)),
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

Widget _wrapApp(ProviderContainer container, Widget body) =>
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        locale: const Locale('ar'),
        supportedLocales: const [Locale('ar'), Locale('en')],
        localizationsDelegates: const [
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        home: Scaffold(body: body),
      ),
    );

void main() {
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await initializeDateFormatting('ar');
  });

  group('عزل الواجهات المحاسبية في وضع المطاعم البسيط', () {
    test('مصدر الحقيقة الموحد يحجب الشاشات المحاسبية التسع بما فيها التذكيرات', () {
      expect(
        DrawerItems.simpleRestaurantHiddenScreens,
        containsAll(_expectedHiddenInSimpleRestaurant),
      );
      expect(
        DrawerItems.simpleRestaurantHiddenScreens.length,
        _expectedHiddenInSimpleRestaurant.length,
      );

      for (final screen in _expectedHiddenInSimpleRestaurant) {
        expect(
          DrawerItems.isHiddenInSimpleRestaurant(screen),
          isTrue,
          reason: 'يجب حجب ${screen.name} في وضع المطاعم البسيط',
        );
      }

      for (final screen in const <AppScreen>[
        AppScreen.pos,
        AppScreen.inventory,
        AppScreen.transactions,
        AppScreen.reports,
        AppScreen.settings,
      ]) {
        expect(
          DrawerItems.isHiddenInSimpleRestaurant(screen),
          isFalse,
          reason: 'يجب إبقاء ${screen.name} متاحاً في وضع المطاعم البسيط',
        );
      }
    });

    test('DrawerItems.of يحجب التسع شاشات ويعيدها تلقائياً عند تفعيل وضع المحاسبة أو تغيير النشاط', () {
      final simple = DrawerItems.of(
        isOwner: true,
        workspaceMode: 'standalone',
        isRestaurant: true,
        accountingMode: false,
      );
      for (final hidden in _expectedHiddenInSimpleRestaurant) {
        expect(simple, isNot(contains(hidden)));
      }
      expect(simple, containsAll(const <AppScreen>[
        AppScreen.pos,
        AppScreen.inventory,
        AppScreen.transactions,
        AppScreen.reports,
        AppScreen.settings,
      ]));

      final restaurantAccounting = DrawerItems.of(
        isOwner: true,
        workspaceMode: 'standalone',
        isRestaurant: true,
        accountingMode: true,
      );
      expect(restaurantAccounting, containsAll(_expectedHiddenInSimpleRestaurant));

      final generalActivity = DrawerItems.of(
        isOwner: true,
        workspaceMode: 'standalone',
        isRestaurant: false,
        accountingMode: false,
      );
      expect(generalActivity, containsAll(_expectedHiddenInSimpleRestaurant));
    });

    testWidgets(
      'DashboardScreen يحجب البلاطات المحاسبية والتذكيرات ويعرض مؤشرات المطعم في سطح المكتب البسيط',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        SharedPreferences.setMockInitialValues(<String, Object>{});
        Repo? repo;
        Database? db;
        Directory? dir;
        SyncEngine? engine;
        ProviderContainer? container;
        final now = DateTime.now();

        final todayOrder = Tx(
          id: 1,
          type: OpType.revenue,
          amount: 1500,
          currency: 'YER',
          description: 'فاتورة نقدية مدفوعة #1',
          docKind: 'sale',
          date: now,
          createdAt: now,
          updatedAt: now,
        );
        final todayPurchase = Tx(
          id: 2,
          type: OpType.expense,
          amount: 500,
          currency: 'YER',
          description: 'فاتورة مشتريات',
          docKind: 'purchase',
          date: now,
          createdAt: now,
          updatedAt: now,
        );
        final yesterdayOrder = Tx(
          id: 3,
          type: OpType.revenue,
          amount: 900,
          currency: 'YER',
          description: 'فاتورة نقدية مدفوعة أمس',
          docKind: 'sale',
          date: now.subtract(const Duration(days: 1)),
          createdAt: now.subtract(const Duration(days: 1)),
          updatedAt: now.subtract(const Duration(days: 1)),
        );

        await tester.runAsync(() async {
          (repo, db, dir, engine) = await _openTestRepo('dash_rest_simple');
          container = ProviderContainer(
            overrides: [
              repoProvider.overrideWithValue(repo!),
              syncEngineProvider.overrideWithValue(engine!),
              subscriptionProvider.overrideWith((ref) async => SubscriptionState.none),
              workspaceModeProvider.overrideWith((ref) async => 'standalone'),
              isOwnerProvider.overrideWith((ref) async => true),
              currentUserProvider.overrideWith((ref) async => null),
              googleLinkedProvider.overrideWith((ref) async => false),
              settingsProvider.overrideWith((ref) async => const <String, String>{
                'businessActivity': 'مطعم',
                kRestaurantAccountingModeKey: '0',
              }),
              summaryProvider.overrideWith((ref) async => const Summary(
                owedToUs: {'YER': 10000},
                owedByUs: {'YER': 4000},
                net: {'YER': 6000},
                salesByCurrency: {'YER': 1500},
                totalSales: 1500,
                inflow: 1500,
                outflow: 0,
                accountsCount: 3,
                txCount: 3,
              )),
              recentTxProvider.overrideWith((ref) async => <Tx>[
                todayOrder,
                todayPurchase,
                yesterdayOrder,
              ]),
              todayRestaurantOrdersCountProvider.overrideWith((ref) async => 1),
              pendingRemindersCountProvider.overrideWith((ref) async => 2),
              alertsProvider.overrideWith((ref) async => const <AccountWithBalance>[]),
              allAccountsProvider.overrideWith((ref) async => const <Account>[]),
              cashboxesProvider.overrideWith((ref) async => const <Cashbox>[]),
              inventorySummaryProvider.overrideWith((ref) async => const <String, double>{}),
              currenciesProvider.overrideWith((ref) async => kDefaultCurrencies),
            ],
          );
          await Future.wait([
            container!.read(settingsProvider.future),
            container!.read(summaryProvider.future),
            container!.read(recentTxProvider.future),
            container!.read(todayRestaurantOrdersCountProvider.future),
            container!.read(currenciesProvider.future),
          ]);
        });

        try {
          await tester.pumpWidget(_wrapApp(container!, const DashboardScreen()));
          for (var i = 0; i < 4; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 50)),
            );
            await tester.pump(const Duration(milliseconds: 80));
          }

          // استبدال بطاقتي الديون بمؤشرات المطعم البسيط
          expect(find.text('مبيعات اليوم'), findsOneWidget);
          expect(find.text('عدد الطلبات اليوم'), findsOneWidget);
          expect(find.text('1'), findsWidgets);
          expect(find.text('لك'), findsNothing);
          expect(find.text('عليك'), findsNothing);

          // حجب البلاطات المحاسبية بما فيها التذكيرات (بما في ذلك العناصر خارج الشاشة)
          expect(find.text('المشتريات', skipOffstage: false), findsNothing);
          expect(find.text('الموردون', skipOffstage: false), findsNothing);
          expect(find.text('السندات والديون', skipOffstage: false), findsNothing);
          expect(find.text('التنبيهات والتذكيرات', skipOffstage: false), findsNothing);
          expect(find.text('العملات', skipOffstage: false), findsNothing);
          expect(find.text('الصناديق والمصروفات', skipOffstage: false), findsNothing);
          expect(find.text('المخازن والتحويلات', skipOffstage: false), findsNothing);
          expect(find.text('الموظفون والرواتب', skipOffstage: false), findsNothing);
        } finally {
          await _cleanupTest(
            tester,
            engine: engine,
            container: container,
            db: db,
            dir: dir,
          );
        }
      },
    );

    testWidgets(
      'DashboardScreen يعيد بطاقتي الديون والبلاطات المحاسبية عند تفعيل وضع المحاسبة',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        SharedPreferences.setMockInitialValues(<String, Object>{});
        Repo? repo;
        Database? db;
        Directory? dir;
        SyncEngine? engine;
        ProviderContainer? container;

        await tester.runAsync(() async {
          (repo, db, dir, engine) = await _openTestRepo('dash_rest_acc');
          container = ProviderContainer(
            overrides: [
              repoProvider.overrideWithValue(repo!),
              syncEngineProvider.overrideWithValue(engine!),
              subscriptionProvider.overrideWith((ref) async => SubscriptionState.none),
              workspaceModeProvider.overrideWith((ref) async => 'standalone'),
              isOwnerProvider.overrideWith((ref) async => true),
              currentUserProvider.overrideWith((ref) async => null),
              googleLinkedProvider.overrideWith((ref) async => false),
              settingsProvider.overrideWith((ref) async => const <String, String>{
                'businessActivity': 'مطعم',
                kRestaurantAccountingModeKey: '1',
              }),
              summaryProvider.overrideWith((ref) async => const Summary(
                owedToUs: {'YER': 10000},
                owedByUs: {'YER': 4000},
                net: {'YER': 6000},
                salesByCurrency: {'YER': 1500},
                totalSales: 1500,
                inflow: 1500,
                outflow: 0,
                accountsCount: 3,
                txCount: 3,
              )),
              recentTxProvider.overrideWith((ref) async => const <Tx>[]),
              pendingRemindersCountProvider.overrideWith((ref) async => 2),
              alertsProvider.overrideWith((ref) async => const <AccountWithBalance>[]),
              allAccountsProvider.overrideWith((ref) async => const <Account>[]),
              cashboxesProvider.overrideWith((ref) async => const <Cashbox>[]),
              inventorySummaryProvider.overrideWith((ref) async => const <String, double>{}),
              currenciesProvider.overrideWith((ref) async => kDefaultCurrencies),
            ],
          );
          await Future.wait([
            container!.read(settingsProvider.future),
            container!.read(summaryProvider.future),
            container!.read(recentTxProvider.future),
            container!.read(currenciesProvider.future),
          ]);
        });

        try {
          await tester.pumpWidget(_wrapApp(container!, const DashboardScreen()));
          for (var i = 0; i < 4; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 50)),
            );
            await tester.pump(const Duration(milliseconds: 80));
          }

          expect(find.text('لك'), findsOneWidget);
          expect(find.text('عليك'), findsOneWidget);
          expect(find.text('مبيعات اليوم'), findsNothing);
          expect(find.text('عدد الطلبات اليوم'), findsNothing);
          expect(find.text('المشتريات'), findsOneWidget);
          expect(find.text('الموردون'), findsWidgets);
          final tilesScrollable = find.ancestor(
            of: find.text('المشتريات'),
            matching: find.byType(Scrollable),
          ).first;
          await tester.scrollUntilVisible(
            find.text('التنبيهات والتذكيرات'),
            120,
            scrollable: tilesScrollable,
          );
          expect(find.text('التنبيهات والتذكيرات'), findsOneWidget);
        } finally {
          await _cleanupTest(
            tester,
            engine: engine,
            container: container,
            db: db,
            dir: dir,
          );
        }
      },
    );

    testWidgets(
      'SettingsScreen يخفي إعدادات المحاسبة في وضع المطاعم البسيط ويعيدها عند التفعيل',
      (tester) async {
        SharedPreferences.setMockInitialValues(<String, Object>{});
        Repo? repo;
        Database? db;
        Directory? dir;
        SyncEngine? engine;
        ProviderContainer? simpleContainer;
        ProviderContainer? accContainer;

        await tester.runAsync(() async {
          (repo, db, dir, engine) = await _openTestRepo('settings_rest');
          simpleContainer = ProviderContainer(
            overrides: [
              repoProvider.overrideWithValue(repo!),
              syncEngineProvider.overrideWithValue(engine!),
              subscriptionProvider.overrideWith((ref) async => SubscriptionState.none),
              workspaceModeProvider.overrideWith((ref) async => 'standalone'),
              isOwnerProvider.overrideWith((ref) async => true),
              currentUserProvider.overrideWith((ref) async => null),
              ownDeviceNameProvider.overrideWith((ref) async => 'جهاز المطعم'),
              settingsProvider.overrideWith((ref) async => const <String, String>{
                'businessActivity': 'مطعم',
                kRestaurantAccountingModeKey: '0',
              }),
            ],
          );
          await Future.wait([
            simpleContainer!.read(settingsProvider.future),
            simpleContainer!.read(workspaceModeProvider.future),
            simpleContainer!.read(isOwnerProvider.future),
            simpleContainer!.read(currentUserProvider.future),
            simpleContainer!.read(ownDeviceNameProvider.future),
            simpleContainer!.read(deviceRoleProvider.future),
          ]);
        });

        try {
          await tester.pumpWidget(_wrapApp(simpleContainer!, const SettingsScreen()));
          for (var i = 0; i < 4; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 50)),
            );
            await tester.pump(const Duration(milliseconds: 80));
          }
          expect(find.text('إعدادات المحاسبة'), findsNothing);

          await tester.runAsync(() async {
            accContainer = ProviderContainer(
              overrides: [
                repoProvider.overrideWithValue(repo!),
                syncEngineProvider.overrideWithValue(engine!),
                subscriptionProvider.overrideWith((ref) async => SubscriptionState.none),
                workspaceModeProvider.overrideWith((ref) async => 'standalone'),
                isOwnerProvider.overrideWith((ref) async => true),
                currentUserProvider.overrideWith((ref) async => null),
                ownDeviceNameProvider.overrideWith((ref) async => 'جهاز المطعم'),
                settingsProvider.overrideWith((ref) async => const <String, String>{
                  'businessActivity': 'مطعم',
                  kRestaurantAccountingModeKey: '1',
                }),
              ],
            );
            await Future.wait([
              accContainer!.read(settingsProvider.future),
              accContainer!.read(workspaceModeProvider.future),
              accContainer!.read(isOwnerProvider.future),
              accContainer!.read(currentUserProvider.future),
              accContainer!.read(ownDeviceNameProvider.future),
              accContainer!.read(deviceRoleProvider.future),
            ]);
          });

          await tester.pumpWidget(_wrapApp(accContainer!, const SettingsScreen()));
          for (var i = 0; i < 4; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 50)),
            );
            await tester.pump(const Duration(milliseconds: 80));
          }
          expect(find.text('إعدادات المحاسبة'), findsOneWidget);
        } finally {
          CloudControlService.instance.stop();
          engine?.stop();
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 60)),
          );
          await tester.pump(const Duration(seconds: 15));
          final dbToClose = db;
          final dirToDelete = dir;
          await tester.runAsync(() async {
            simpleContainer?.dispose();
            accContainer?.dispose();
            await Future<void>.delayed(const Duration(milliseconds: 40));
            if (dbToClose != null) {
              await dbToClose.close().timeout(const Duration(seconds: 5), onTimeout: () {});
            }
            if (dirToDelete != null && await dirToDelete.exists()) {
              await dirToDelete.delete(recursive: true);
            }
          });
        }
      },
    );
  });
}
