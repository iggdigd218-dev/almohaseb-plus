import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:nexora_app/core/cloud_config.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/core/rbac.dart';
import 'package:nexora_app/data/pharmacy_repository.dart';
import 'package:nexora_app/core/sfx.dart';
import 'package:nexora_app/core/theme.dart';
import 'package:nexora_app/data/pharmacy_db_schema.dart';
import 'package:nexora_app/data/providers.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/sync/cloud_control_service.dart';
import 'package:nexora_app/data/sync/subscription_guard.dart';
import 'package:nexora_app/data/sync/sync_engine.dart';
import 'package:nexora_app/ui/home_shell.dart';
import 'package:nexora_app/ui/pharmacy_theme.dart';
import 'package:nexora_app/ui/pharmacy_workspace_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  debugDefaultBackendUrlOverride = '';
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  setUpAll(() async {
    await initializeDateFormatting('ar');
    Sfx.setMuted(true);
    SharedPreferences.setMockInitialValues({});
  });

  Future<(Database, Repo, SyncEngine, Directory)> openTestRepo(String tag) async {
    final tmp = await Directory.systemTemp.createTemp('nexora_ph_tpl_$tag');
    final db = await databaseFactory.openDatabase(
      '${tmp.path}/pharmacy_tpl.db',
      options: OpenDatabaseOptions(
        onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON'),
      ),
    );
    await AppDatabase.createSchema(db);
    await PharmacyDbSchema.createPharmacyTables(db);
    final repo = Repo(databaseProvider: () async => db);
    await repo.initSyncInfra();
    await db.update('devices', {'is_owner': 1});
    final seed = (await repo.currentUser())!;
    await repo.saveUser(seed.copyWith(
      name: 'د. سالم',
      role: UserRole.admin,
      deviceId: repo.requireDeviceId,
      isMe: true,
      updatedAt: DateTime.now(),
    ));
    final engine = SyncEngine(repo: repo, dbProvider: () async => db);
    return (db, repo, engine, tmp);
  }

  Future<ProviderContainer> warmContainer(Repo repo, SyncEngine engine) async {
    final c = ProviderContainer(
      overrides: [
        repoProvider.overrideWithValue(repo),
        syncEngineProvider.overrideWithValue(engine),
        subscriptionProvider.overrideWith(
          (ref) async => const SubscriptionState(
            status: 'active',
            createdAtMs: 0,
            expiresAtMs: 2000000000000,
            isActive: true,
            deviceFingerprint: '',
            serverNowMs: 0,
          ),
        ),
      ],
    );
    Future<void> warm(Future<Object?> future) async {
      try {
        await future.timeout(const Duration(seconds: 5));
      } catch (_) {}
    }

    await warm(c.read(settingsProvider.future));
    await warm(c.read(currenciesProvider.future));
    await warm(c.read(currentUserProvider.future));
    await warm(c.read(activeShiftOperatorProvider.future));
    await warm(c.read(isOwnerProvider.future));
    await warm(c.read(effectivePermissionsProvider.future));
    await warm(c.read(canManageGroupProvider.future));
    await warm(c.read(googleLinkedProvider.future));
    await warm(c.read(workspaceModeProvider.future));
    await warm(c.read(deviceRoleProvider.future));
    await warm(c.read(deviceUsersProvider.future));
    await warm(c.read(accountsProvider.future));
    await warm(c.read(allAccountsProvider.future));
    await warm(c.read(summaryProvider.future));
    await warm(c.read(countsProvider.future));
    await warm(c.read(notificationsProvider.future));
    await warm(c.read(unreadCountProvider.future));
    await warm(c.read(unreadChatProvider.future));
    await warm(c.read(pendingItemConflictsProvider.future));
    await warm(c.read(pendingRemindersCountProvider.future));
    await warm(c.read(subscriptionProvider.future));
    return c;
  }

  Future<void> settle(WidgetTester tester, {int cycles = 14}) async {
    for (var i = 0; i < cycles; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 40)),
      );
      await tester.pump(const Duration(milliseconds: 80));
    }
  }

  Future<void> teardownWidget(
    WidgetTester tester, {
    required ProviderContainer? container,
    required Database db,
    required SyncEngine engine,
    required Directory tmp,
  }) async {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
    CloudControlService.instance.stop();
    engine.stop();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 120)),
    );
    await tester.pump(const Duration(seconds: 15));
    await tester.runAsync(() async {
      container?.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await db.close().timeout(const Duration(seconds: 5), onTimeout: () {});
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });
  }

  Widget wrapShell(ProviderContainer container, {ThemeData? theme}) {
    return UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        theme: theme ?? AppTheme.light(),
        locale: const Locale('ar'),
        supportedLocales: const [Locale('ar')],
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        home: const HomeShell(),
      ),
    );
  }

  testWidgets(
      'يُفرض قالب الصيدلية الحصري تلقائياً عند التشغيل بدون زر جانبي أو رجوع للوضع العام',
      (tester) async {
    late Database db;
    late Repo repo;
    late SyncEngine engine;
    late Directory tmp;
    ProviderContainer? container;

    await tester.runAsync(() async {
      (db, repo, engine, tmp) = await openTestRepo('startup_exclusive');
      await repo.setSetting('businessActivity', 'صيدلية / مستلزمات طبية');
      await repo.setSetting('businessName', 'صيدلية النور الطبية');
      container = await warmContainer(repo, engine);
    });

    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1400, 900);
    try {
      await tester.pumpWidget(wrapShell(container!));
      await settle(tester);

      // قالب الصيدلية الحصري يظهر تلقائياً كواجهة وحيدة
      expect(find.byType(PharmacyWorkspaceScreen), findsOneWidget);
      expect(find.text('صيدلية النور الطبية'), findsOneWidget);

      // لا توجد قائمة جانبية عامة ولا زر تبديل أو رجوع للوضع العام
      expect(find.byType(Drawer), findsNothing);
      expect(find.byIcon(Icons.menu), findsNothing);
      expect(find.byIcon(Icons.arrow_back), findsNothing);
      expect(find.text('لوحة التحكم'), findsNothing);
      expect(find.text('منظومة الصيدلية'), findsNothing);
    } finally {
      await teardownWidget(
        tester,
        container: container,
        db: db,
        engine: engine,
        tmp: tmp,
      );
    }
  });

  testWidgets(
      'عند تغيير أو تحديث نشاط المنشأة إلى صيدلية يتحول التطبيق تلقائياً لقالب الصيدلية الحصري',
      (tester) async {
    late Database db;
    late Repo repo;
    late SyncEngine engine;
    late Directory tmp;
    ProviderContainer? container;

    await tester.runAsync(() async {
      (db, repo, engine, tmp) = await openTestRepo('auto_switch');
      await repo.setSetting('businessActivity', 'تجارة عامة');
      await repo.setSetting('businessName', 'متجر النجاح');
      container = await warmContainer(repo, engine);
    });

    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(800, 1400);
    try {
      await tester.pumpWidget(wrapShell(container!));
      await settle(tester);

      // في النشاط العام: الواجهة العامة ظاهرة ولا يوجد زر جانبي لقالب الصيدلية
      expect(find.byType(PharmacyWorkspaceScreen), findsNothing);
      expect(find.byIcon(Icons.menu), findsOneWidget);
      expect(find.text('منظومة الصيدلية'), findsNothing);

      // تحديث النشاط إلى صيدلية (كما يحدث بعد تحديث التطبيق أو مزامنة النشاط)
      await tester.runAsync(() async {
        await repo.setSetting('businessActivity', 'صيدلية');
        await repo.setSetting('businessName', 'صيدلية الشفاء');
        container!.invalidate(settingsProvider);
        await container!.read(settingsProvider.future);
      });
      await settle(tester);

      // يتحول فوراً وبدون تدخل المستخدم إلى قالب الصيدلية الحصري
      expect(find.byType(PharmacyWorkspaceScreen), findsOneWidget);
      expect(find.text('صيدلية الشفاء'), findsOneWidget);
      expect(find.byIcon(Icons.menu), findsNothing);
      expect(find.byType(Drawer), findsNothing);
      expect(find.text('لوحة التحكم'), findsNothing);
    } finally {
      await teardownWidget(
        tester,
        container: container,
        db: db,
        engine: engine,
        tmp: tmp,
      );
    }
  });

  testWidgets(
      'في الوضع الداكن: القوائم المنسدلة والبحث وقائمة النقاط الثلاث بيضاء مدمجة وبنص داكن، وزر المخزون «إضافة صنف جديد»',
      (tester) async {
    late Database db;
    late Repo repo;
    late SyncEngine engine;
    late Directory tmp;

    await tester.runAsync(() async {
      (db, repo, engine, tmp) = await openTestRepo('dark_popups');
    });

    final phRepo = PharmacyRepository(
      dbProvider: () async => db,
      deviceId: repo.requireDeviceId,
      workspaceId: repo.requireWorkspaceId,
    );

    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1400, 900);
    try {
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          locale: const Locale('ar'),
          supportedLocales: const [Locale('ar')],
          localizationsDelegates: GlobalMaterialLocalizations.delegates,
          home: PharmacyWorkspaceScreen(
            repository: phRepo,
            permissions: EffectivePermissions.owner('owner@pharmacy.test'),
            currentPharmacist: 'د. سالم',
            workspaceTitle: 'صيدلية الشفاء',
            deviceId: repo.requireDeviceId,
            onOpenCustomers: () {},
            onOpenSuppliers: () {},
            onOpenSettings: () {},
          ),
        ),
      );
      await settle(tester, cycles: 10);

      // السمة الداخلية لقالب الصيدلية فاتحة دائماً رغم الوضع الداكن للتطبيق
      final wsContext = tester.element(
        find.descendant(
          of: find.byType(PharmacyWorkspaceScreen),
          matching: find.byType(Scaffold),
        ).first,
      );
      expect(Theme.of(wsContext).brightness, Brightness.light);
      expect(Theme.of(wsContext).canvasColor, Colors.white);
      expect(Theme.of(wsContext).popupMenuTheme.color, Colors.white);

      // شريط البحث عن الباركود لا يرث خلفية داكنة وخطه داكن واضح
      final searchField = tester.widget<TextField>(
        find.byWidgetPredicate(
          (w) =>
              w is TextField &&
              (w.decoration?.hintText?.contains('امسح الباركود') ?? false),
        ),
      );
      expect(searchField.decoration?.filled, isFalse);
      expect(searchField.style?.color, PharmacyTheme.textDark);

      // زر مسح الباركود في نقطة البيع بحجم لمس مريح للجوال (>= 40x30)
      final posScan = find.byKey(const ValueKey('pharmacy_pos_scan_barcode'));
      expect(posScan, findsOneWidget);
      final posScanSize = tester.getSize(posScan);
      expect(posScanSize.width, greaterThanOrEqualTo(40));
      expect(posScanSize.height, greaterThanOrEqualTo(30));

      // فتح قائمة «طريقة الدفع» والتحقق أنها مدمجة وبيضاء وأسفل مربع الاختيار
      final paymentBtn = find.byType(PharmacyDropdown<String>).last;
      final paymentRect = tester.getRect(paymentBtn);
      final paymentWidget = tester.widget<PopupMenuButton<String>>(
        find.descendant(
          of: paymentBtn,
          matching: find.byType(PopupMenuButton<String>),
        ),
      );
      expect(paymentWidget.color, Colors.white);
      expect(paymentWidget.position, PopupMenuPosition.under);
      await tester.tap(paymentBtn);
      await tester.pumpAndSettle();
      final mixedOption = find.text('دفع مختلط (نقد + تحويل + آجل)');
      expect(mixedOption, findsOneWidget);
      final optionRect = tester.getRect(mixedOption);
      expect(optionRect.top, greaterThanOrEqualTo(paymentRect.bottom - 2));
      expect(optionRect.width, lessThanOrEqualTo(paymentRect.width + 60));
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();

      // فتح قائمة «العملة» والتحقق أنها مدمجة وأسفل مربع الاختيار
      final currencyBtn = find.byType(PharmacyDropdown<String>).at(1);
      final currencyRect = tester.getRect(currencyBtn);
      await tester.tap(currencyBtn);
      await tester.pumpAndSettle();
      final sarOption = find.text('SAR - ريال سعودي');
      expect(sarOption, findsOneWidget);
      final sarRect = tester.getRect(sarOption);
      expect(sarRect.top, greaterThanOrEqualTo(currencyRect.bottom - 2));
      expect(sarRect.width, lessThanOrEqualTo(currencyRect.width + 60));
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();

      // فتح قائمة النقاط الثلاث والتحقق أنها مدمجة وبيضاء وأسفل الزر
      final adminMenuBtn = find.byKey(const ValueKey('pharmacy_admin_menu'));
      final adminRect = tester.getRect(adminMenuBtn);
      final adminMenu = tester.widget<PopupMenuButton<String>>(adminMenuBtn);
      expect(adminMenu.color, Colors.white);
      expect(adminMenu.position, PopupMenuPosition.under);
      expect(adminMenu.constraints?.maxWidth, lessThanOrEqualTo(208));
      await tester.tap(adminMenuBtn);
      await tester.pumpAndSettle();
      final customersItem = find.text('العملاء والديون');
      expect(customersItem, findsOneWidget);
      expect(tester.getRect(customersItem).top, greaterThanOrEqualTo(adminRect.bottom - 2));
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();

      // الانتقال إلى المخزون والتشغيلات والتحقق من تغيير النص إلى «إضافة صنف جديد»
      await tester.tap(find.text('المخزون والتشغيلات'));
      await settle(tester, cycles: 6);
      expect(find.text('إضافة صنف جديد'), findsOneWidget);
      expect(find.text('تعريف دواء جديد'), findsNothing);
      expect(find.byKey(const ValueKey('pharmacy_inv_scan_barcode')), findsOneWidget);

      // فتح نافذة «إضافة صنف جديد» والتحقق من خلفيتها البيضاء وعنوانها المحدث
      await tester.tap(find.text('إضافة صنف جديد'));
      await tester.pumpAndSettle();
      final dlg = tester.widget<AlertDialog>(find.byType(AlertDialog).first);
      expect(dlg.backgroundColor, Colors.white);
      expect(find.text('إضافة صنف جديد'), findsNWidgets(2));
      expect(find.text('حفظ الصنف'), findsOneWidget);
    } finally {
      await teardownWidget(
        tester,
        container: null,
        db: db,
        engine: engine,
        tmp: tmp,
      );
    }
  });

  testWidgets(
      'غلاف نوافذ الصيدلية الفرعية (PharmacyUtilityShell) يعرض سمة فاتحة ورأساً كحلياً متناسقاً حتى في الوضع الداكن',
      (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark(),
        locale: const Locale('ar'),
        supportedLocales: const [Locale('ar')],
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        home: const PharmacyUtilityShell(
          title: 'الإعدادات',
          icon: Icons.settings_outlined,
          child: Card(child: ListTile(title: Text('إعدادات الصيدلية'))),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final innerCtx = tester.element(find.text('إعدادات الصيدلية'));
    expect(Theme.of(innerCtx).brightness, Brightness.light);
    expect(Theme.of(innerCtx).scaffoldBackgroundColor, PharmacyTheme.bgCanvas);
    expect(Theme.of(innerCtx).cardTheme.color, Colors.white);
    expect(find.byKey(const ValueKey('pharmacy_utility_back')), findsOneWidget);
    expect(find.text('الإعدادات'), findsOneWidget);
    expect(find.byIcon(Icons.settings_outlined), findsOneWidget);
  });
}
