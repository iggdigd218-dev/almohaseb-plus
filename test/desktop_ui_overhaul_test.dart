import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:nexora_app/core/accounting.dart';
import 'package:nexora_app/core/cloud_config.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/core/sfx.dart';
import 'package:nexora_app/core/theme.dart';
import 'package:nexora_app/data/providers.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/sync/cloud_control_service.dart';
import 'package:nexora_app/data/sync/subscription_guard.dart';
import 'package:nexora_app/data/sync/sync_engine.dart';
import 'package:nexora_app/ui/account_detail.dart';
import 'package:nexora_app/ui/accounts_screen.dart';
import 'package:nexora_app/ui/appearance_screen.dart';
import 'package:nexora_app/ui/backup_screen.dart';
import 'package:nexora_app/ui/cashboxes_screen.dart';
import 'package:nexora_app/ui/currencies_screen.dart';
import 'package:nexora_app/ui/dashboard_screen.dart';
import 'package:nexora_app/ui/desktop_widgets.dart';
import 'package:nexora_app/ui/employees_screen.dart';
import 'package:nexora_app/ui/home_shell.dart';
import 'package:nexora_app/ui/inventory_screen.dart';
import 'package:nexora_app/ui/purchases_screen.dart';
import 'package:nexora_app/ui/reminders_screen.dart';
import 'package:nexora_app/ui/reports_screen.dart';
import 'package:nexora_app/ui/settings_screen.dart';
import 'package:nexora_app/ui/sync_ops_screen.dart';
import 'package:nexora_app/ui/transactions_screen.dart';
import 'package:nexora_app/ui/trash_screen.dart';
import 'package:nexora_app/ui/vouchers_screen.dart';
import 'package:nexora_app/ui/warehouses_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Future<(Repo, Database, Directory, SyncEngine, int)> _openDesktopFixture(
  String prefix, {
  Map<String, String> extraSettings = const {},
}) async {
  final dir =
      await Directory.systemTemp.createTemp('nexora_desktop_ui_${prefix}_');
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
  await AppDatabase.ensureLatestColumns(db);
  final repo = Repo(databaseProvider: () async => db);
  await repo.initSyncInfra();

  final initialSettings = <String, String>{
    'orgName': 'مؤسسة الاختبار للتجارة',
    'orgAddress': 'صنعاء - شارع الستين',
    'defaultCurrency': 'YER',
    'businessActivity': 'تجارة عامة',
    'phone': '777000111',
    'email': 'admin@test.com',
    ...extraSettings,
  };
  for (final e in initialSettings.entries) {
    await repo.setSetting(e.key, e.value);
  }

  final now = DateTime(2026, 12, 16, 10, 30);
  final accId = await repo.saveAccount(
    Account(
      name: 'شركة النور التجارية',
      kind: AccountKind.customer,
      phone: '777000111',
      openingBalance: 1500,
      notifyChannel: 'none',
      createdAt: now,
      updatedAt: now,
    ),
  );
  await repo.saveTx(
    Tx(
      accountId: accId,
      type: OpType.debit,
      amount: 2500,
      description: 'فاتورة مبيعات رقم 101',
      date: now,
      createdAt: now,
      updatedAt: now,
    ),
  );
  await repo.saveItem(
    Item(
      name: 'جهاز قارئ باركود',
      quantity: 14,
      buyPrice: 400,
      sellPrice: 650,
      createdAt: now,
      updatedAt: now,
    ),
  );
  await repo.saveCashbox(
    Cashbox(
      name: 'الصندوق الرئيسي',
      kind: CashboxKind.main,
      currency: 'YER',
      openingBalance: 50000,
      isMain: true,
      createdAt: now,
      updatedAt: now,
    ),
  );
  await repo.saveWarehouse(
    Warehouse(
      name: 'المستودع المركزي',
      code: 'WH-01',
      isDefault: true,
      createdAt: now,
      updatedAt: now,
    ),
  );
  await repo.saveEmployee(
    Employee(
      name: 'أحمد علي صالح',
      jobTitle: 'محاسب مبيعات',
      baseSalary: 120000,
      currency: 'YER',
      createdAt: now,
      updatedAt: now,
    ),
  );
  await repo.saveReminder(
    Reminder(
      accountId: accId,
      title: 'تحصيل دفعة ديسمبر',
      note: 'التواصل صباحاً',
      dueAt: now.add(const Duration(days: 1)),
      createdAt: now,
      updatedAt: now,
    ),
  );
  await repo.saveVoucher(
    Voucher(
      number: 'VCH-001',
      kind: VoucherKind.receipt,
      accountId: accId,
      amount: 1500,
      statement: 'سند قبض تجريبي',
      date: now,
      createdAt: now,
      updatedAt: now,
    ),
  );

  final engine = SyncEngine(repo: repo, dbProvider: () async => db);
  return (repo, db, dir, engine, accId);
}

Future<ProviderContainer> _warmDesktopContainer(
  Repo repo,
  SyncEngine engine,
) async {
  final c = ProviderContainer(
    overrides: [
      repoProvider.overrideWithValue(repo),
      syncEngineProvider.overrideWithValue(engine),
      subscriptionProvider.overrideWith((ref) async => SubscriptionState.none),
    ],
  );
  Future<void> warm(Future<Object?> future) async {
    try {
      await future.timeout(const Duration(seconds: 5));
    } catch (_) {}
  }

  await Future.wait([
    warm(c.read(settingsProvider.future)),
    warm(c.read(currenciesProvider.future)),
    warm(c.read(currentUserProvider.future)),
    warm(c.read(isOwnerProvider.future)),
    warm(c.read(effectivePermissionsProvider.future)),
    warm(c.read(canManageGroupProvider.future)),
    warm(c.read(googleLinkedProvider.future)),
    warm(c.read(workspaceModeProvider.future)),
    warm(c.read(deviceRoleProvider.future)),
    warm(c.read(accountsProvider.future)),
    warm(c.read(allAccountsProvider.future)),
    warm(c.read(accountTxCountsProvider.future)),
    warm(c.read(accountLatestTxDatesProvider.future)),
    warm(c.read(sectionsProvider.future)),
    warm(c.read(itemCategoriesProvider.future)),
    warm(c.read(itemsProvider.future)),
    warm(c.read(inventoryItemsProvider.future)),
    warm(c.read(inventorySummaryProvider.future)),
    warm(c.read(summaryProvider.future)),
    warm(c.read(txPageProvider.future)),
    warm(c.read(reportDataProvider.future)),
    warm(c.read(countsProvider.future)),
    warm(c.read(usersProvider.future)),
    warm(c.read(devicesProvider.future)),
    warm(c.read(ownDeviceNameProvider.future)),
    warm(c.read(ownerDisplayNameProvider.future)),
    warm(c.read(drawerPhotoProvider.future)),
    warm(c.read(pendingItemConflictsProvider.future)),
    warm(c.read(pendingRemindersCountProvider.future)),
    warm(c.read(notificationsProvider.future)),
    warm(c.read(unreadCountProvider.future)),
    warm(c.read(unreadChatProvider.future)),
    warm(c.read(purchaseInvoicesProvider.future)),
    warm(c.read(expiryAlertsProvider.future)),
    warm(c.read(remindersProvider.future)),
    warm(c.read(alertsProvider.future)),
    warm(c.read(recentTxProvider.future)),
    warm(c.read(vouchersProvider.future)),
    warm(c.read(cashboxesProvider.future)),
    warm(c.read(warehousesProvider.future)),
    warm(c.read(employeesProvider.future)),
    warm(c.read(syncOpsProvider.future)),
    warm(c.read(trashProvider.future)),
    warm(c.read(activityProvider.future)),
    warm(c.read(subscriptionProvider.future)),
  ]);
  c.read(customAccountCategoriesProvider);
  return c;
}

Future<void> _drainUi(WidgetTester tester, {int cycles = 3}) async {
  for (var i = 0; i < cycles; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pump(const Duration(milliseconds: 80));
  }
}

Future<void> _waitForWidget(
  WidgetTester tester,
  Finder finder, {
  int maxTries = 80,
}) async {
  for (var i = 0; i < maxTries && finder.evaluate().isEmpty; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pump(const Duration(milliseconds: 80));
  }
}

Future<void> _cleanupFixture(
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
    () => Future<void>.delayed(const Duration(milliseconds: 100)),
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

Widget _wrapDesktopApp(ProviderContainer container, Widget child) {
  return UncontrolledProviderScope(
    container: container,
    child: MaterialApp(
      locale: const Locale('ar'),
      supportedLocales: const [Locale('ar')],
      localizationsDelegates: const [
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      theme: AppTheme.light(),
      home: Directionality(
        textDirection: TextDirection.rtl,
        child: Scaffold(body: child),
      ),
    ),
  );
}

void main() {
  debugDefaultBackendUrlOverride = '';
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  setUpAll(() async {
    await initializeDateFormatting('ar');
    Sfx.setMuted(true);
    await (FontLoader('AppNaskh')
          ..addFont(rootBundle.load('assets/fonts/NotoNaskhArabic-Regular.ttf'))
          ..addFont(rootBundle.load('assets/fonts/NotoNaskhArabic-Bold.ttf')))
        .load();
  });

  group('Desktop Shared Widgets', () {
    testWidgets(
        'DesktopPageHeader, DesktopHeroStatCard, DesktopToolbar and DesktopDataTable handle wide and narrow widths cleanly',
        (tester) async {
      addTearDown(tester.view.reset);
      tester.view.devicePixelRatio = 1.0;

      for (final width in <double>[620, 1280]) {
        tester.view.physicalSize = Size(width, 900);
        await tester.pumpWidget(
          MaterialApp(
            locale: const Locale('ar'),
            supportedLocales: const [Locale('ar')],
            localizationsDelegates: GlobalMaterialLocalizations.delegates,
            theme: AppTheme.light(),
            home: Directionality(
              textDirection: TextDirection.rtl,
              child: Scaffold(
                body: SingleChildScrollView(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      DesktopPageHeader(
                        icon: Icons.account_balance_rounded,
                        title: 'الحسابات والأرصدة',
                        subtitle: 'متابعة ذمم العملاء والموردين',
                        countLabel: '12 حساب',
                        actions: [
                          FilledButton.icon(
                            onPressed: () {},
                            icon: const Icon(Icons.add),
                            label: const Text('إضافة جديد'),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      DesktopToolbar(
                        searchField: const TextField(
                          decoration: InputDecoration(hintText: 'بحث سريع...'),
                        ),
                        filters: [
                          ChoiceChip(
                            label: const Text('الكل'),
                            selected: true,
                            onSelected: (_) {},
                          ),
                        ],
                        actions: [
                          OutlinedButton.icon(
                            onPressed: () {},
                            icon: const Icon(Icons.filter_alt_outlined),
                            label: const Text('تصفية'),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      const DesktopHeroStatCard(
                        title: 'لك (مستحق للتحصيل)',
                        value: '125,000',
                        currencyLabel: 'ر.ي',
                        icon: Icons.arrow_downward_rounded,
                        color: AppColors.green,
                      ),
                      const SizedBox(height: 12),
                      DesktopDataTable(
                        columns: const [
                          DesktopTableColumn(label: '#', minWidth: 60),
                          DesktopTableColumn(
                              label: 'البيان والحساب', minWidth: 220, flex: 2),
                          DesktopTableColumn(label: 'المبلغ', minWidth: 140),
                          DesktopTableColumn(label: 'التاريخ', minWidth: 140),
                          DesktopTableColumn(label: 'الحالة', minWidth: 140),
                        ],
                        rows: [
                          DesktopTableRowData(
                            onTap: () {},
                            cells: const [
                              Text('1'),
                              Text('شركة النور التجارية'),
                              Text('2,500'),
                              Text('2026/12/16'),
                              DesktopStatusBadge(
                                label: 'ناجحة',
                                color: AppColors.green,
                              ),
                            ],
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(tester.takeException(), isNull);
        expect(find.byType(DesktopPageHeader), findsOneWidget);
        expect(find.byType(DesktopDataTable), findsOneWidget);
      }
    });
  });

  group('Desktop Windows UI Overhaul Screens', () {
    testWidgets(
        'HomeShell renders RTL enterprise sidebar + top bar + status bar + Dashboard at 1280x800 and 1000x900',
        (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'profileNudge.lastShownAt': DateTime.now().millisecondsSinceEpoch,
      });
      addTearDown(tester.view.reset);
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(1280, 800);

      Repo? repo;
      Database? db;
      Directory? dir;
      SyncEngine? engine;
      ProviderContainer? container;
      await tester.runAsync(() async {
        (repo, db, dir, engine, _) = await _openDesktopFixture('homeshell');
        container = await _warmDesktopContainer(repo!, engine!);
      });

      try {
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container!,
            child: MaterialApp(
              locale: const Locale('ar'),
              supportedLocales: const [Locale('ar')],
              localizationsDelegates: GlobalMaterialLocalizations.delegates,
              theme: AppTheme.light(),
              home: const Directionality(
                textDirection: TextDirection.rtl,
                child: HomeShell(),
              ),
            ),
          ),
        );
        await _drainUi(tester);

        expect(find.byKey(const ValueKey('desktop_sidebar')), findsOneWidget);
        expect(find.byKey(const ValueKey('desktop_top_bar')), findsOneWidget);
        expect(
            find.byKey(const ValueKey('desktop_status_bar')), findsOneWidget);
        expect(find.byType(NavigationRail), findsNothing);
        final scaffold = tester.widget<Scaffold>(find.byType(Scaffold).first);
        expect(scaffold.drawer, isNull);
        expect(tester.takeException(), isNull);

        await tester.tap(
          find.byKey(const ValueKey('desktop_nav_dashboard')),
          warnIfMissed: false,
        );
        await _waitForWidget(
          tester,
          find.byKey(const ValueKey('toggle_hide_balances_btn')),
        );
        expect(
          find.byKey(const ValueKey('toggle_hide_balances_btn')),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);

        for (final navKey in const [
          'desktop_nav_transactions',
          'desktop_nav_inventory',
          'desktop_nav_reports',
        ]) {
          await tester.tap(find.byKey(ValueKey(navKey)));
          await _drainUi(tester);
          expect(tester.takeException(), isNull,
              reason: '$navKey overflowed inside HomeShell');
        }

        // Resize to compact desktop boundary (1000x900) and verify zero overflow.
        tester.view.physicalSize = const Size(1000, 900);
        await _drainUi(tester);
        expect(tester.takeException(), isNull);
      } finally {
        await _cleanupFixture(
          tester,
          engine: engine,
          container: container,
          db: db,
          dir: dir,
        );
      }
    });

    testWidgets(
        'All overhauled ERP screens render DesktopPageHeader/DesktopDataTable without overflow at 1280x800',
        (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      addTearDown(tester.view.reset);
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(1280, 800);

      Repo? repo;
      Database? db;
      Directory? dir;
      SyncEngine? engine;
      late int accId;
      ProviderContainer? container;
      await tester.runAsync(() async {
        (repo, db, dir, engine, accId) = await _openDesktopFixture('all_views');
        container = await _warmDesktopContainer(repo!, engine!);
      });

      final screens = <(String, Widget, bool expectHeader, bool expectTable)>[
        ('DashboardScreen', const DashboardScreen(), false, true),
        ('TransactionsScreen', const TransactionsScreen(), true, true),
        ('AccountsScreen', const AccountsScreen(), true, true),
        ('AccountDetailScreen', AccountDetailScreen(accountId: accId), true, true),
        ('InventoryScreen', const InventoryScreen(), false, true),
        ('PurchasesScreen', const PurchasesScreen(), true, false),
        ('VouchersScreen', const VouchersScreen(), true, true),
        ('CashboxesScreen', const CashboxesScreen(), true, true),
        ('WarehousesScreen', const WarehousesScreen(), true, true),
        ('EmployeesScreen', const EmployeesScreen(), true, true),
        ('ReportsScreen', const ReportsScreen(), true, false),
        ('SettingsScreen', const SettingsScreen(), true, false),
        ('CurrenciesScreen', const CurrenciesScreen(), true, false),
        ('RemindersScreen', const RemindersScreen(), true, true),
        ('TrashScreen', const TrashScreen(), true, true),
        ('AppearanceScreen', const AppearanceScreen(), true, false),
        ('SyncOpsScreen', const SyncOpsScreen(), true, false),
        ('ActivityScreen', const ActivityScreen(), true, true),
      ];

      try {
        for (final entry in screens) {
          final (name, widget, expectHeader, expectTable) = entry;
          await tester.pumpWidget(_wrapDesktopApp(container!, widget));
          await _drainUi(tester);

          final err = tester.takeException();
          expect(err, isNull, reason: '$name threw render exception: $err');
          expect(
            find.byType(ErrorWidget),
            findsNothing,
            reason: '$name rendered ErrorWidget',
          );
          if (expectHeader) {
            expect(
              find.byType(DesktopPageHeader),
              findsWidgets,
              reason: '$name missing DesktopPageHeader on desktop',
            );
          }
          if (expectTable) {
            expect(
              find.byType(DesktopDataTable),
              findsWidgets,
              reason: '$name missing DesktopDataTable on desktop',
            );
          }
        }
      } finally {
        await _cleanupFixture(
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
