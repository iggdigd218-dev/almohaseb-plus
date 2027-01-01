import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/core/rbac.dart';
import 'package:nexora_app/core/sfx.dart';
import 'package:nexora_app/core/theme.dart';
import 'package:nexora_app/core/workspace_mode.dart';
import 'package:nexora_app/data/backup_engine.dart';
import 'package:nexora_app/data/pharmacy_db_schema.dart';
import 'package:nexora_app/data/pharmacy_repository.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/sync/google_auth_service.dart';
import 'package:nexora_app/data/sync/subscription_guard.dart';
import 'package:nexora_app/ui/home_shell.dart';
import 'package:nexora_app/ui/pharmacy_workspace_screen.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _FakeLocalPathProvider extends PathProviderPlatform
    with MockPlatformInterfaceMixin {
  final String root;
  _FakeLocalPathProvider(this.root);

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

  setUpAll(() async {
    await initializeDateFormatting('ar');
    Sfx.setMuted(true);
    SharedPreferences.setMockInitialValues({});
  });

  group('توحيد نوع الحساب المحلي والمزايا المحلية والقوائم', () {
    test('isLocalStandaloneAccountType يقبل individual و local فقط', () {
      expect(isLocalStandaloneAccountType('individual'), isTrue);
      expect(isLocalStandaloneAccountType('local'), isTrue);
      expect(isLocalStandaloneAccountType(' LOCAL '), isTrue);
      expect(isLocalStandaloneAccountType('enterprise'), isFalse);
      expect(isLocalStandaloneAccountType(''), isFalse);
      expect(isLocalStandaloneAccountType(null), isFalse);
    });

    test('isPureLocalStandaloneState يوحد منطق العزل المحلي لكل الشاشات والقوالب', () {
      expect(
        isPureLocalStandaloneState(
          workspaceMode: 'standalone',
          settings: const <String, String>{},
          googleLinked: false,
        ),
        isTrue,
      );
      expect(
        isPureLocalStandaloneState(
          workspaceMode: 'standalone',
          settings: const {'account.type': 'local'},
          googleLinked: true,
        ),
        isTrue,
      );
      expect(
        isPureLocalStandaloneState(
          workspaceMode: 'host',
          settings: const {'account.type': 'enterprise'},
          googleLinked: true,
        ),
        isFalse,
      );
      expect(
        isPureLocalStandaloneState(
          workspaceMode: 'standalone',
          settings: const {'account.type': 'enterprise'},
          googleLinked: true,
        ),
        isFalse,
      );
    });

    test('PlanFeatures.localStandalone يفتح المزايا المحلية ويبقي السحابة مغلقة', () {
      const f = PlanFeatures.localStandalone;
      expect(f.canUseCategories, isTrue);
      expect(f.canSendNotifications, isTrue);
      expect(f.canAdvancedSearch, isTrue);
      expect(f.advancedInvoicing, isTrue);
      expect(f.canCloudBackup, isTrue);
      expect(f.canRestoreData, isTrue);
      expect(f.cloudSync, isFalse);
      expect(f.multiDeviceSync, isFalse);
      expect(f.multiUser, isFalse);
    });

    test('DrawerItems.of يخفي الدردشة والمجموعة والمزامنة وسجل النشاط في الوضع المحلي', () {
      final admin = AppUser(
        id: 1,
        name: 'المدير',
        role: UserRole.admin,
        permissions: defaultPerms(UserRole.admin),
        createdAt: DateTime(2026),
        updatedAt: DateTime(2026),
      );
      final standaloneScreens = DrawerItems.of(
        user: admin,
        isOwner: true,
        workspaceMode: 'standalone',
      );
      expect(standaloneScreens.contains(AppScreen.chat), isFalse);
      expect(standaloneScreens.contains(AppScreen.group), isFalse);
      expect(standaloneScreens.contains(AppScreen.syncOps), isFalse);
      expect(standaloneScreens.contains(AppScreen.activity), isFalse);
      expect(standaloneScreens.contains(AppScreen.employees), isTrue);

      final hostScreens = DrawerItems.of(
        user: admin,
        isOwner: true,
        workspaceMode: 'host',
      );
      expect(hostScreens.contains(AppScreen.activity), isTrue);
      expect(hostScreens.contains(AppScreen.group), isTrue);
    });
  });

  group('تشفير حزم .nexora (NXENC1)', () {
    test('round-trip والتوافق مع الملفات غير المشفّرة ورفض كلمة المرور الخاطئة', () {
      final plain = utf8.encode('nexora-backup-payload-test-1234567890');
      final encrypted = BackupEngine.encryptPackageBytes(plain, 'Pass#2026');
      expect(BackupEngine.isEncryptedPackageBytes(encrypted), isTrue);
      expect(BackupEngine.isEncryptedPackageBytes(plain), isFalse);

      final decrypted = BackupEngine.decryptPackageBytes(encrypted, 'Pass#2026');
      expect(decrypted, equals(plain));

      expect(
        () => BackupEngine.decryptPackageBytes(encrypted, null),
        throwsA(isA<BackupPasswordRequiredException>()),
      );
      expect(
        () => BackupEngine.decryptPackageBytes(encrypted, 'wrong'),
        throwsA(isA<BackupWrongPasswordException>()),
      );

      // ملفات قديمة غير مشفّرة تمر كما هي
      expect(BackupEngine.decryptPackageBytes(plain, null), equals(plain));
    });
  });

  group('ضغط القاعدة المحلية، التشفير التلقائي، وعزل Google عن Drive', () {
    late Directory tmpDir;
    late Database db;
    late Repo repo;
    late PathProviderPlatform origPathProvider;

    setUp(() async {
      origPathProvider = PathProviderPlatform.instance;
      tmpDir = await Directory.systemTemp.createTemp('nexora_local_hard_');
      PathProviderPlatform.instance = _FakeLocalPathProvider(tmpDir.path);
      db = await databaseFactory.openDatabase('${tmpDir.path}/test.db');
      await AppDatabase.createSchema(db);
      repo = Repo(databaseProvider: () async => db);
      await repo.initSyncInfra();
    });

    tearDown(() async {
      PathProviderPlatform.instance = origPathProvider;
      if (db.isOpen) await db.close();
      if (await tmpDir.exists()) {
        await tmpDir.delete(recursive: true);
      }
    });

    test('compactLocalDatabase يحذف الإصدارات القديمة المكررة في الوضع المحلي', () async {
      await repo.setSetting('account.type', 'individual');
      await repo.setSetting('account.email', '');
      await db.insert('operations', {
        'id': 'op-1',
        'device_id': 'dev-1',
        'workspace_id': 'default',
        'entity_type': 'account',
        'entity_id': 'acc-1',
        'op_type': 'create',
        'version': 1,
        'payload': '{}',
        'device_time': '2026-01-01T00:00:00Z',
        'timestamp': '2026-01-01T00:00:00Z',
        'synced': 0,
      });
      await db.insert('operations', {
        'id': 'op-2',
        'device_id': 'dev-1',
        'workspace_id': 'default',
        'entity_type': 'account',
        'entity_id': 'acc-1',
        'op_type': 'update',
        'version': 2,
        'payload': '{}',
        'device_time': '2026-01-02T00:00:00Z',
        'timestamp': '2026-01-02T00:00:00Z',
        'synced': 0,
      });

      final res = await BackupEngine.compactLocalDatabase(repo);
      expect(res.integrityOk, isTrue);
      expect(res.prunedOperations, 1);

      final remaining = await db.query('operations');
      expect(remaining.length, 1);
      expect(remaining.first['id'], 'op-2');
    });

    test('maybeRunWeeklyLocalCompaction ينفذ الضغط مرة أسبوعياً ويتخطى التكرار المبكر', () async {
      await repo.setSetting('account.type', 'individual');
      await repo.setSetting('account.email', '');
      await db.insert('operations', {
        'id': 'op-w1',
        'device_id': 'dev-1',
        'workspace_id': 'default',
        'entity_type': 'item',
        'entity_id': 'it-1',
        'op_type': 'create',
        'version': 1,
        'payload': '{}',
        'device_time': '2026-01-01T00:00:00Z',
        'timestamp': '2026-01-01T00:00:00Z',
        'synced': 0,
      });
      await db.insert('operations', {
        'id': 'op-w2',
        'device_id': 'dev-1',
        'workspace_id': 'default',
        'entity_type': 'item',
        'entity_id': 'it-1',
        'op_type': 'update',
        'version': 2,
        'payload': '{}',
        'device_time': '2026-01-02T00:00:00Z',
        'timestamp': '2026-01-02T00:00:00Z',
        'synced': 0,
      });

      final first = await BackupEngine.maybeRunWeeklyLocalCompaction(repo);
      expect(first, isNotNull);
      expect(first!.integrityOk, isTrue);
      expect(first.prunedOperations, 1);
      expect(
        ((await repo.getSetting(BackupEngine.kLastCompactMsKey)) ?? '').isNotEmpty,
        isTrue,
      );

      final second = await BackupEngine.maybeRunWeeklyLocalCompaction(repo);
      expect(second, isNull);
    });

    test('maybeRunLocalAutoBackup يشفر النسخة التلقائية عند ضبط كلمة المرور', () async {
      await repo.setSetting('account.type', 'individual');
      await repo.setSetting('account.email', '');
      await BackupEngine.setLocalAutoBackupPassword(repo, 'Auto#2026');
      expect(await BackupEngine.hasLocalAutoBackupPassword(repo), isTrue);

      final file = await BackupEngine.maybeRunLocalAutoBackup(repo);
      expect(file, isNotNull);
      final bytes = await file!.readAsBytes();
      expect(BackupEngine.isEncryptedPackageBytes(bytes), isTrue);
      final plainBytes = BackupEngine.decryptPackageBytes(bytes, 'Auto#2026');
      expect(plainBytes, isNotEmpty);

      // إزالة كلمة المرور يعيد النسخ التلقائي بلا تشفير
      await BackupEngine.setLocalAutoBackupPassword(repo, null);
      expect(await BackupEngine.hasLocalAutoBackupPassword(repo), isFalse);
      await repo.setSetting('lastLocalBackupAtMs', '0');
      final plainFile = await BackupEngine.maybeRunLocalAutoBackup(repo);
      expect(plainFile, isNotNull);
      expect(
        BackupEngine.isEncryptedPackageBytes(await plainFile!.readAsBytes()),
        isFalse,
      );
    });

    test('signInSilently لا يحفظ أي جلسة عند خلو جدول google_auth (عزل Drive)', () async {
      final auth = GoogleAuthService(db);
      final u = await auth.signInSilently();
      expect(u, isNull);
      final rows = await db.query('google_auth');
      expect(rows, isEmpty);
    });
  });

  group('قالب الصيدليات في الوضع المحلي وتبسيط نموذج المستلزمات', () {
    testWidgets('يخفي حقل الفرع والمستخدم ويبدّل تبويب الورديات ويدعم نوع المستلزم غير الدوائي',
        (tester) async {
      late Directory tmp;
      late Database db;
      late Repo repo;
      late PharmacyRepository phRepo;
      await tester.runAsync(() async {
        tmp = await Directory.systemTemp.createTemp('nexora_ph_local_ui_');
        db = await databaseFactory.openDatabase(
          '${tmp.path}/ph.db',
          options: OpenDatabaseOptions(
            onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON'),
          ),
        );
        await AppDatabase.createSchema(db);
        await PharmacyDbSchema.createPharmacyTables(db);
        repo = Repo(databaseProvider: () async => db);
        await repo.initSyncInfra();
        phRepo = PharmacyRepository(
          dbProvider: () async => db,
          deviceId: repo.requireDeviceId,
          workspaceId: repo.requireWorkspaceId,
        );
      });

      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1400, 900);
      try {
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.light(),
            locale: const Locale('ar'),
            supportedLocales: const [Locale('ar')],
            localizationsDelegates: GlobalMaterialLocalizations.delegates,
            home: PharmacyWorkspaceScreen(
              repository: phRepo,
              permissions: EffectivePermissions.owner('local@test'),
              currentPharmacist: 'المستخدم الرئيسي',
              workspaceTitle: 'صيدلية الأمل',
              deviceId: repo.requireDeviceId,
              isLocalStandalone: true,
              onOpenSettings: () {},
            ),
          ),
        );
        for (var i = 0; i < 8; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
          await tester.pump(const Duration(milliseconds: 60));
        }

        // في قالب الصيدلية: لا يظهر المستخدم أو الفرع، وتبويب الورديات أُزيل واستُبدل بتبويب الحركات والربحية
        expect(find.text('المستخدم: المستخدم الرئيسي'), findsNothing);
        expect(find.text('الحركات والربحية'), findsOneWidget);
        expect(find.text('إقفال اليومية'), findsNothing);
        expect(find.text('الورديات'), findsNothing);
        expect(find.text('الفرع'), findsNothing);

        // التبديل إلى تبويب المخزون وفتح نافذة إضافة صنف جديد
        await tester.tap(find.text('المخزون'));
        for (var i = 0; i < 5; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 50));
        }
        await tester.tap(find.text('إضافة صنف جديد'));
        for (var i = 0; i < 6; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 60));
        }

        expect(find.text('المادة الفعالة (اختياري)'), findsOneWidget);
        expect(find.text('باركود الشريط'), findsOneWidget);
        expect(find.text('تفاصيل إضافية (اختياري)'), findsOneWidget);

        // تغيير الشكل الدوائي إلى شراب يخفي حقول الشريط تلقائياً
        await tester.tap(find.text('أقراص'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.text('شراب').last);
        for (var i = 0; i < 4; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 60));
        }
        expect(find.text('باركود الشريط'), findsNothing);

        await tester.tap(find.text('مستلزم / غير دوائي'));
        for (var i = 0; i < 6; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 60));
        }

        expect(find.text('المادة الفعالة (اختياري)'), findsNothing);
        expect(find.text('باركود الشريط'), findsNothing);
        expect(find.text('اسم الصنف *'), findsOneWidget);
      } finally {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump(const Duration(seconds: 2));
        await tester.runAsync(() async {
          await db.close();
          if (await tmp.exists()) await tmp.delete(recursive: true);
        });
      }
    });
  });
}
