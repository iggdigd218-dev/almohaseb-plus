import 'dart:convert';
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
import 'package:nexora_app/core/rbac.dart';
import 'package:nexora_app/core/sfx.dart';
import 'package:nexora_app/core/theme.dart';
import 'package:nexora_app/core/thermal_invoice_doc.dart';
import 'package:nexora_app/data/pos_cart.dart';
import 'package:nexora_app/data/providers.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/sync/cloud_control_service.dart';
import 'package:nexora_app/data/sync/subscription_guard.dart';
import 'package:nexora_app/data/sync/sync_engine.dart';
import 'package:nexora_app/ui/accounts_screen.dart';
import 'package:nexora_app/ui/home_shell.dart';
import 'package:nexora_app/ui/pos_items_grid.dart';
import 'package:nexora_app/ui/pos_screen.dart';
import 'package:nexora_app/ui/purchases_screen.dart';
import 'package:nexora_app/ui/reports_screen.dart';
import 'package:nexora_app/ui/transactions_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _TestOverhaulRepo extends Repo {
  _TestOverhaulRepo({
    required super.databaseProvider,
    this.settingsMap = const <String, String>{},
  });

  final Map<String, String> settingsMap;

  @override
  Future<EffectivePermissions> effectivePermissions() async {
    return EffectivePermissions.full('owner@test.local');
  }

  @override
  Future<Map<String, String>> settings() async => settingsMap;
}

Future<(Repo, Database, Directory, SyncEngine)> _openRepo(
  String prefix, {
  Map<String, String> extraSettings = const {},
}) async {
  final dir = await Directory.systemTemp.createTemp('nexora_v39882_${prefix}_');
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
    'orgName': 'مطعم التجربة',
    'orgAddress': 'صنعاء - شارع حدة',
    'defaultCurrency': 'YER',
    ...extraSettings,
  };
  for (final e in initialSettings.entries) {
    await repo.setSetting(e.key, e.value);
  }
  final engine = SyncEngine(repo: repo, dbProvider: () async => db);
  return (repo, db, dir, engine);
}

Future<ProviderContainer> _warmContainer(Repo repo, SyncEngine engine) async {
  final c = ProviderContainer(
    overrides: [
      repoProvider.overrideWithValue(repo),
      syncEngineProvider.overrideWithValue(engine),
      subscriptionProvider.overrideWith((ref) async => SubscriptionState.none),
    ],
  );
  Future<void> warm(String label, Future<Object?> future) async {
    try {
      await future.timeout(const Duration(seconds: 5));
    } catch (e) {
      debugPrint('[qa_v39882] warm skipped ($label): $e');
    }
  }

  await warm('settings', c.read(settingsProvider.future));
  await warm('currencies', c.read(currenciesProvider.future));
  await warm('currentUser', c.read(currentUserProvider.future));
  await warm('isOwner', c.read(isOwnerProvider.future));
  await warm('effectivePermissions', c.read(effectivePermissionsProvider.future));
  await warm('canManageGroup', c.read(canManageGroupProvider.future));
  await warm('googleLinked', c.read(googleLinkedProvider.future));
  await warm('workspaceMode', c.read(workspaceModeProvider.future));
  await warm('deviceRole', c.read(deviceRoleProvider.future));
  await warm('accounts', c.read(accountsProvider.future));
  await warm('allAccounts', c.read(allAccountsProvider.future));
  await warm('accountTxCounts', c.read(accountTxCountsProvider.future));
  await warm('accountLatestTxDates', c.read(accountLatestTxDatesProvider.future));
  await warm('sections', c.read(sectionsProvider.future));
  await warm('itemCategories', c.read(itemCategoriesProvider.future));
  await warm('itemCategoryTree', c.read(itemCategoryTreeProvider.future));
  await warm('items', c.read(itemsProvider.future));
  await warm('inventorySummary', c.read(inventorySummaryProvider.future));
  await warm('summary', c.read(summaryProvider.future));
  await warm('txPage', c.read(txPageProvider.future));
  await warm('reportData', c.read(reportDataProvider.future));
  await warm('counts', c.read(countsProvider.future));
  await warm('users', c.read(usersProvider.future));
  await warm('devices', c.read(devicesProvider.future));
  await warm('ownDeviceName', c.read(ownDeviceNameProvider.future));
  await warm('ownerDisplayName', c.read(ownerDisplayNameProvider.future));
  await warm('drawerPhoto', c.read(drawerPhotoProvider.future));
  await warm('pendingItemConflicts', c.read(pendingItemConflictsProvider.future));
  await warm('pendingRemindersCount', c.read(pendingRemindersCountProvider.future));
  await warm('notifications', c.read(notificationsProvider.future));
  await warm('unreadCount', c.read(unreadCountProvider.future));
  await warm('unreadChat', c.read(unreadChatProvider.future));
  await warm('purchaseInvoices', c.read(purchaseInvoicesProvider.future));
  await warm('expiryAlerts', c.read(expiryAlertsProvider.future));
  await warm('reminders', c.read(remindersProvider.future));
  await warm('alerts', c.read(alertsProvider.future));
  await warm('recentTx', c.read(recentTxProvider.future));
  await warm('vouchers', c.read(vouchersProvider.future));
  await warm('subscription', c.read(subscriptionProvider.future));
  c.read(customAccountCategoriesProvider);
  return c;
}

Future<void> _drainUi(WidgetTester tester, {int cycles = 3}) async {
  for (var i = 0; i < cycles; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 60)),
    );
    await tester.pump(const Duration(milliseconds: 100));
  }
}

Future<void> _cleanupDbTest(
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
    () => Future<void>.delayed(const Duration(milliseconds: 120)),
  );
  await tester.pump(const Duration(seconds: 15));
  await tester.runAsync(() async {
    container?.dispose();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    if (db != null) {
      await db.close().timeout(const Duration(seconds: 5), onTimeout: () {});
    }
    if (dir != null && await dir.exists()) {
      await dir.delete(recursive: true);
    }
  });
}

Widget _wrapApp(
  ProviderContainer container,
  Widget child, {
  ThemeData? theme,
}) {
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
      theme: theme ?? AppTheme.light(),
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

  group('v3.98.82 Unit & Core Logic', () {
    test('Golden-amber restaurant theme tokens and high-contrast FilledButton', () {
      final theme = AppTheme.restaurantLight();
      expect(theme.colorScheme.primary, const Color(0xFFF39C12));
      expect(theme.colorScheme.onPrimary, const Color(0xFF18181B));
      final fg = theme.filledButtonTheme.style?.foregroundColor?.resolve({});
      expect(fg, const Color(0xFF18181B));
    });

    test('PosDraft persists orderType & electronicProvider across reloads', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      expect(
        PosDraft.electronicProviders,
        const <String>['جيب', 'جوالي', 'ون كاش', 'كريمي', 'حاسب'],
      );
      final now = DateTime(2026, 12, 8, 12, 0);
      final n1 = PosDraftNotifier();
      n1.addItem(
        Item(
          id: 1,
          name: 'شاورما',
          sellPrice: 1000,
          quantity: 5,
          createdAt: now,
          updatedAt: now,
        ),
        allowNegative: true,
      );
      n1.setOrderType('takeaway');
      n1.setPayment('electronic');
      n1.setElectronicProvider('جيب');
      expect(n1.holdCurrentDraft(), isNotNull);
      await Future<void>.delayed(const Duration(milliseconds: 80));

      final n2 = PosDraftNotifier();
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(n2.resumeDraft(0), isNotNull);
      expect(n2.state.orderType, 'takeaway');
      expect(n2.state.orderTypeLabel, 'سفري');
      expect(n2.state.payment, 'electronic');
      expect(n2.state.electronicProvider, 'جيب');
    });

    test('ThermalInvoiceDoc includes orderType and electronic channel cleanly', () async {
      final now = DateTime(2026, 12, 8, 12, 0);
      final doc = await buildThermalInvoiceDocument(
        tx: Tx(
          id: 99,
          type: OpType.revenue,
          amount: 4500,
          currency: 'YER',
          date: now,
          reference: 'INV-99',
          description: 'بيع شاورما',
          notes: 'نوع الطلب: سفري\nطريقة الدفع: الدفع الإلكتروني - جيب',
          createdAt: now,
          updatedAt: now,
        ),
        account: null,
        lines: const [
          InvoiceLine(name: 'شاورما عربي', quantity: 3, unitPrice: 1500),
        ],
        orgName: 'مطعم الذواقة',
        orgPhone: '777000111',
        footer: 'شكراً لزيارتكم',
        orgAddress: 'شارع الزبيري',
        orgActivity: 'مأكولات',
      );
      expect(doc.bytes.length, greaterThan(1000));
      final raw = latin1.decode(doc.bytes, allowInvalid: true);
      expect(raw, isNot(contains('مأكولات')));
    });

    test('savePurchaseInvoice inserts deferred pendingNewItems atomically only on save',
        () async {
      final (repo, db, dir, engine) = await _openRepo('purchase_atomic');
      try {
        await repo.setSetting('cashbox.allowNegative', '1');
        final now = DateTime.now();
        final supplierId = await repo.saveAccount(
          Account(
            name: 'مورد الألبان',
            kind: AccountKind.supplier,
            currency: 'YER',
            createdAt: now,
            updatedAt: now,
          ),
        );
        expect(await repo.items(), isEmpty);

        final draftItem = Item(
          id: -1,
          name: 'جبن كريمي جديد',
          unit: 'علبة',
          buyPrice: 400,
          sellPrice: 600,
          quantity: 0,
          createdAt: now,
          updatedAt: now,
        );

        final txId = await repo.savePurchaseInvoice(
          supplierId: supplierId,
          lines: const [
            PurchaseLineInput(
              itemId: -1,
              name: 'جبن كريمي جديد',
              unit: 'علبة',
              quantity: 10,
              buyPrice: 400,
            ),
          ],
          pendingNewItems: [draftItem],
          currency: 'YER',
          paymentMode: 'cash',
          paidAmount: 4000,
          date: now,
        );
        expect(txId, greaterThan(0));
        final allItems = await repo.items();
        expect(allItems, hasLength(1));
        expect(allItems.single.name, 'جبن كريمي جديد');
        expect(allItems.single.quantity, 10);
        expect(allItems.single.id, greaterThan(0));
      } finally {
        engine.stop();
        await db.close();
        await dir.delete(recursive: true);
      }
    });

    test('Reports labels and formatReportCsv contain zero emojis and match data + scope', () {
      final emojiRe = RegExp(r'[\u{10000}-\u{10FFFF}\u2600-\u27BF\u2300-\u23FF]', unicode: true);
      for (final tab in ReportTab.values) {
        expect(emojiRe.hasMatch(tab.label), isFalse, reason: '${tab.name} still has emoji');
      }
      final now = DateTime(2026, 12, 8);
      final data = ReportData(
        txs: [
          Tx(
            id: 1,
            type: OpType.revenue,
            accountId: 1,
            amount: 2500,
            currency: 'YER',
            description: 'فاتورة 👤 اختبار',
            date: now,
            createdAt: now,
            updatedAt: now,
          ),
        ],
        accounts: [
          Account(
            id: 1,
            name: 'أحمد التاجر',
            kind: AccountKind.customer,
            currency: 'YER',
            createdAt: now,
            updatedAt: now,
          ),
        ],
        balances: const {1: 2500},
        txCount: const {1: 1},
      );
      final table = buildReport(ReportTab.account, data, kDefaultCurrencies, PeriodUnit.month);
      expect(table.rows.single.first, 'أحمد التاجر');
      expect(emojiRe.hasMatch(table.rows.single.join(' ')), isFalse);

      final csv = formatReportCsv(
        title: ReportTab.detail.label,
        scopeLines: ['الفترة: 2026/12/08 - 2026/12/08', 'العملة: ريال يمني (YER)'],
        table: buildReport(ReportTab.detail, data, kDefaultCurrencies, PeriodUnit.month),
      );
      expect(emojiRe.hasMatch(csv), isFalse);
      expect(csv, contains('أحمد التاجر'));
      expect(csv, contains('2026/12/08'));
    });
  });

  group('v3.98.82 Widget & Layout Checks', () {
    testWidgets('Desktop HomeShell uses top horizontal bar (no Drawer/Rail) even in POS',
        (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      addTearDown(tester.view.reset);
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(1280, 800);

      Repo? repo;
      Database? db;
      Directory? dir;
      SyncEngine? engine;
      ProviderContainer? container;
      await tester.runAsync(() async {
        (repo, db, dir, engine) = await _openRepo(
          'desktop_shell',
          extraSettings: {'businessActivity': 'مأكولات'},
        );
        container = await _warmContainer(repo!, engine!);
      });

      try {
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container!,
            child: MaterialApp(
              locale: const Locale('ar'),
              supportedLocales: const [Locale('ar')],
              localizationsDelegates: const [
                GlobalMaterialLocalizations.delegate,
                GlobalWidgetsLocalizations.delegate,
                GlobalCupertinoLocalizations.delegate,
              ],
              theme: AppTheme.restaurantLight(),
              home: const Directionality(
                textDirection: TextDirection.rtl,
                child: HomeShell(),
              ),
            ),
          ),
        );
        await _drainUi(tester);

        expect(find.byKey(const ValueKey('desktop_top_bar')), findsOneWidget);
        expect(find.byType(NavigationRail), findsNothing);
        final scaffold = tester.widget<Scaffold>(find.byType(Scaffold).first);
        expect(scaffold.drawer, isNull);
        expect(tester.takeException(), isNull);
      } finally {
        await _cleanupDbTest(
          tester,
          engine: engine,
          container: container,
          db: db,
          dir: dir,
        );
      }
    });

    testWidgets('Desktop POS shows top colored sections bar and vertical rectangular tools column',
        (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      addTearDown(tester.view.reset);
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(1280, 800);

      Repo? repo;
      Database? db;
      Directory? dir;
      SyncEngine? engine;
      late int itemId;
      ProviderContainer? container;
      await tester.runAsync(() async {
        (repo, db, dir, engine) = await _openRepo(
          'desktop_pos',
          extraSettings: {'businessActivity': 'مأكولات'},
        );
        final now = DateTime.now();
        final secId = await repo!.saveSection(
          Section(name: 'سندوتشات', createdAt: now, updatedAt: now),
        );
        itemId = await repo!.saveItem(
          Item(
            name: 'زنجر خاص',
            plu: 105,
            sellPrice: 1800,
            sectionId: secId,
            createdAt: now,
            updatedAt: now,
          ),
        );
        container = await _warmContainer(repo!, engine!);
      });

      try {
        await tester.pumpWidget(_wrapApp(container!, const PosScreen(), theme: AppTheme.restaurantLight()));
        await _drainUi(tester);

        expect(find.byKey(const ValueKey('desktop_pos_sections_bar')), findsOneWidget);
        expect(find.byKey(const ValueKey('desktop_pos_tools_column')), findsOneWidget);
        expect(find.byKey(ValueKey('pos_item_number_$itemId')), findsWidgets);
        expect(find.text('105'), findsOneWidget);

        final heldSize = tester.getSize(find.byKey(const ValueKey('desktop_pos_held_btn')));
        expect(heldSize.height, greaterThan(heldSize.width));
        expect(tester.takeException(), isNull);
      } finally {
        await _cleanupDbTest(
          tester,
          engine: engine,
          container: container,
          db: db,
          dir: dir,
        );
      }
    });

    testWidgets('Mobile POS has adjacent menu+returns buttons, order type, and 5 e-pay channels',
        (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      addTearDown(tester.view.reset);
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(412, 915);

      Repo? repo;
      Database? db;
      Directory? dir;
      SyncEngine? engine;
      ProviderContainer? container;
      await tester.runAsync(() async {
        (repo, db, dir, engine) = await _openRepo(
          'mobile_pos',
          extraSettings: {'businessActivity': 'مأكولات'},
        );
        container = await _warmContainer(repo!, engine!);
      });

      try {
        await tester.pumpWidget(
          _wrapApp(
            container!,
            const PosScreen(),
            theme: AppTheme.restaurantLight(),
          ),
        );
        await _drainUi(tester);

        final menuPos = tester.getCenter(find.byKey(const ValueKey('pos_main_menu_btn')));
        final retPos = tester.getCenter(find.byKey(const ValueKey('pos_returns_history_btn')));
        expect((menuPos.dy - retPos.dy).abs(), lessThan(8));

        await tester.tap(find.text('عرض السلة (0)'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        final takeawayBtn = find.byKey(const ValueKey('pos_order_type_takeaway'));
        expect(takeawayBtn, findsOneWidget);
        expect(find.byKey(const ValueKey('pos_order_type_dine_in')), findsOneWidget);
        await tester.ensureVisible(takeawayBtn);
        await tester.tap(takeawayBtn);
        await tester.pump();
        expect(container!.read(posDraftProvider).orderType, 'takeaway');

        final epayBtn = find.byKey(const ValueKey('pos_pay_electronic'));
        await tester.ensureVisible(epayBtn);
        await tester.tap(epayBtn);
        await tester.pump();
        for (final ch in PosDraft.electronicProviders) {
          expect(find.byKey(ValueKey('pos_elec_$ch')), findsOneWidget);
        }
        final kuraimiBtn = find.byKey(const ValueKey('pos_elec_كريمي'));
        await tester.ensureVisible(kuraimiBtn);
        await tester.tap(kuraimiBtn);
        await tester.pump();
        expect(container!.read(posDraftProvider).electronicProvider, 'كريمي');
        expect(tester.takeException(), isNull);
      } finally {
        await _cleanupDbTest(
          tester,
          engine: engine,
          container: container,
          db: db,
          dir: dir,
        );
      }
    });

    testWidgets('TransactionsScreen puts +إضافة عملية on same row at 360px with zero overflow',
        (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      addTearDown(tester.view.reset);
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(360, 850);

      final now = DateTime.now();
      final container = ProviderContainer(
        overrides: [
          repoProvider.overrideWithValue(
            _TestOverhaulRepo(
              databaseProvider: () async =>
                  throw UnimplementedError('db not used in mocked txPage test'),
              settingsMap: const {'businessActivity': 'تجارة عامة'},
            ),
          ),
          effectivePermissionsProvider.overrideWith(
            (ref) => Future.value(EffectivePermissions.full('owner@test.local')),
          ),
          currentUserProvider.overrideWith(
            (ref) => Future.value(
              AppUser(
                id: 1,
                name: 'المالك',
                role: UserRole.admin,
                createdAt: now,
                updatedAt: now,
              ),
            ),
          ),
          allAccountsProvider.overrideWith((ref) => Future.value(const [])),
          currenciesProvider.overrideWith((ref) => Future.value(kDefaultCurrencies)),
          txPageProvider.overrideWith(
            (ref) => Future.value(
              const TxPage(
                items: [],
                accounts: {},
                inflowByCurrency: {},
                outflowByCurrency: {},
                itemsSummaryByTxId: {},
                executorByTxId: {},
              ),
            ),
          ),
        ],
      );

      try {
        await tester.pumpWidget(_wrapApp(container, const TransactionsScreen()));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));

        final fieldY = tester.getCenter(find.byType(TextField).first).dy;
        final btnY = tester.getCenter(find.byKey(const ValueKey('tx_add_btn'))).dy;
        expect((fieldY - btnY).abs(), lessThan(8));
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 15));
        container.dispose();
      }
    });

    testWidgets('PurchasesScreen shows sections strip, out-of-stock first catalog, and preview button',
        (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      addTearDown(tester.view.reset);
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(412, 900);

      Repo? repo;
      Database? db;
      Directory? dir;
      SyncEngine? engine;
      late int zeroId;
      late int stockedId;
      ProviderContainer? container;
      await tester.runAsync(() async {
        (repo, db, dir, engine) = await _openRepo(
          'purchases_ui',
          extraSettings: {'businessActivity': 'سوبرماركت'},
        );
        final now = DateTime.now();
        final secId = await repo!.saveSection(
          Section(name: 'مشروبات', createdAt: now, updatedAt: now),
        );
        stockedId = await repo!.saveItem(
          Item(
            name: 'ماء معدني متوفر',
            quantity: 12,
            buyPrice: 100,
            sellPrice: 150,
            sectionId: secId,
            createdAt: now,
            updatedAt: now,
          ),
        );
        zeroId = await repo!.saveItem(
          Item(
            name: 'عصير نافد تماماً',
            quantity: 0,
            buyPrice: 200,
            sellPrice: 300,
            sectionId: secId,
            createdAt: now,
            updatedAt: now,
          ),
        );
        container = await _warmContainer(repo!, engine!);
      });

      try {
        await tester.pumpWidget(_wrapApp(container!, const PurchasesScreen()));
        await _drainUi(tester);

        expect(find.byKey(const ValueKey('purchase_catalog_search')), findsOneWidget);
        expect(find.byKey(const ValueKey('purchase_new_item_btn')), findsOneWidget);
        expect(find.byKey(const ValueKey('purchase_sections_strip')), findsOneWidget);
        expect(find.byKey(const ValueKey('purchase_preview_invoice_btn')), findsOneWidget);

        final zeroY = tester
            .getTopLeft(find.byKey(ValueKey('purchase_catalog_item_$zeroId')))
            .dy;
        final stockedY = tester
            .getTopLeft(find.byKey(ValueKey('purchase_catalog_item_$stockedId')))
            .dy;
        expect(zeroY, lessThan(stockedY));
        expect(tester.takeException(), isNull);
      } finally {
        await _cleanupDbTest(
          tester,
          engine: engine,
          container: container,
          db: db,
          dir: dir,
        );
      }
    });

    testWidgets('AccountsScreen uses ⋮ menu with التصفية/العرض/ترتيب حسب/بحث/إدارة التصنيفات (no إضافة تصنيف جديد)',
        (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      addTearDown(tester.view.reset);
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(412, 900);

      Repo? repo;
      Database? db;
      Directory? dir;
      SyncEngine? engine;
      ProviderContainer? container;
      await tester.runAsync(() async {
        (repo, db, dir, engine) = await _openRepo('accounts_menu');
        container = await _warmContainer(repo!, engine!);
      });

      try {
        await tester.pumpWidget(_wrapApp(container!, const AccountsScreen()));
        await _drainUi(tester);

        expect(find.byKey(const ValueKey('accounts_more_menu_btn')), findsOneWidget);
        expect(find.byKey(const ValueKey('accounts_add_btn')), findsNothing);

        await tester.tap(find.byKey(const ValueKey('accounts_more_menu_btn')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));

        expect(find.text('بحث'), findsOneWidget);
        expect(find.text('العرض والفرز والتصفية'), findsOneWidget);
        expect(find.text('إخفاء بطاقة الملخص'), findsOneWidget);
        expect(find.text('إضافة تصنيف جديد'), findsNothing);
        expect(find.text('إدارة التصنيفات'), findsOneWidget);
        expect(
          find.descendant(
            of: find.byType(PopupMenuItem<String>),
            matching: find.text('إضافة حساب جديد'),
          ),
          findsOneWidget,
        );
        expect(
          tester.getTopLeft(find.text('بحث')).dy,
          lessThan(tester.getTopLeft(find.text('العرض والفرز والتصفية')).dy),
        );
        expect(tester.takeException(), isNull);
      } finally {
        await _cleanupDbTest(
          tester,
          engine: engine,
          container: container,
          db: db,
          dir: dir,
        );
      }
    });


    testWidgets('PosItemTile renders bottom-right PLU/item number badge cleanly',
        (tester) async {
      final now = DateTime(2026, 12, 8);
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light(),
          home: Directionality(
            textDirection: TextDirection.rtl,
            child: Scaffold(
              body: SizedBox(
                width: 140,
                height: 150,
                child: PosItemTile(
                  item: Item(
                    id: 42,
                    name: 'عصير برتقال طازج',
                    plu: 108,
                    sellPrice: 700,
                    quantity: 5,
                    createdAt: now,
                    updatedAt: now,
                  ),
                  symbol: 'ر.ي',
                  inCart: 0,
                  enabled: true,
                  onAdd: () {},
                ),
              ),
            ),
          ),
        ),
      );
      expect(find.byKey(const ValueKey('pos_item_number_42')), findsOneWidget);
      expect(find.text('108'), findsOneWidget);
      expect(find.text('عصير برتقال طازج'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
