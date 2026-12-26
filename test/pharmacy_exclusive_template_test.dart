import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:nexora_app/core/cloud_config.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/core/sfx.dart';
import 'package:nexora_app/core/theme.dart';
import 'package:nexora_app/data/pharmacy_db_schema.dart';
import 'package:nexora_app/data/providers.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/sync/cloud_control_service.dart';
import 'package:nexora_app/data/sync/subscription_guard.dart';
import 'package:nexora_app/data/sync/sync_engine.dart';
import 'package:nexora_app/ui/home_shell.dart';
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

  Widget wrapShell(ProviderContainer container) {
    return UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        theme: AppTheme.light(),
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
}
