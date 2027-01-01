import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:nexora_app/core/accounting.dart';
import 'package:nexora_app/core/cloud_config.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/item_conflict.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/core/security.dart';
import 'package:nexora_app/core/sfx.dart';
import 'package:nexora_app/core/theme.dart';
import 'package:nexora_app/data/daily_harvest_service.dart';
import 'package:nexora_app/data/device_license.dart';
import 'package:nexora_app/data/providers.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/shift_service.dart';
import 'package:nexora_app/data/sync/cloud_control_service.dart';
import 'package:nexora_app/data/sync/operation.dart';
import 'package:nexora_app/data/sync/subscription_guard.dart';
import 'package:nexora_app/data/sync/sync_engine.dart';
import 'package:nexora_app/ui/home_shell.dart';
import 'package:nexora_app/ui/item_conflict_dialog.dart';
import 'package:nexora_app/ui/users_screen.dart';
import 'package:nexora_app/ui/tx_share.dart';
import 'package:nexora_app/ui/voucher_doc.dart';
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
    final tmp = await Directory.systemTemp.createTemp('nexora_axes_$tag');
    final db = await databaseFactory.openDatabase(
      '${tmp.path}/axes.db',
      options: OpenDatabaseOptions(
        onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON'),
      ),
    );
    await AppDatabase.createSchema(db);
    await AppDatabase.migrateToV34(db);
    final repo = Repo(databaseProvider: () async => db);
    await repo.initSyncInfra();
    await db.update('devices', {'is_owner': 1});
    final engine = SyncEngine(repo: repo, dbProvider: () async => db);
    return (db, repo, engine, tmp);
  }

  /// initSyncInfra ينشئ البذرة الافتراضية «المدير» (مستخدم #1 على الجهاز)؛
  /// نحدّثه هنا للحفاظ على سقف مستخدمَين للجهاز الواحد.
  Future<int> seedOwner(
    Repo repo, {
    required String name,
    String email = '',
  }) async {
    final seed = (await repo.currentUser())!;
    return repo.saveUser(seed.copyWith(
      name: name,
      email: email,
      role: UserRole.admin,
      deviceId: repo.requireDeviceId,
      isMe: true,
      updatedAt: DateTime.now(),
    ));
  }

  Future<void> disposeTestRepo(
    Database db,
    SyncEngine engine,
    Directory tmp,
  ) async {
    CloudControlService.instance.stop();
    engine.stop();
    try {
      await db.close().timeout(const Duration(seconds: 5), onTimeout: () {});
    } catch (_) {}
    try {
      if (await tmp.exists()) await tmp.delete(recursive: true);
    } catch (_) {}
  }

  Future<ProviderContainer> warmTestContainer(
    Repo repo,
    SyncEngine engine, {
    SubscriptionState? sub,
  }) async {
    final c = ProviderContainer(
      overrides: [
        repoProvider.overrideWithValue(repo),
        syncEngineProvider.overrideWithValue(engine),
        subscriptionProvider.overrideWith((ref) async =>
            sub ??
            const SubscriptionState(
              status: 'active',
              createdAtMs: 0,
              expiresAtMs: 2000000000000,
              isActive: true,
              deviceFingerprint: '',
              serverNowMs: 0,
            )),
      ],
    );
    Future<void> warm(String label, Future<Object?> future) async {
      try {
        await future.timeout(const Duration(seconds: 5));
      } catch (e) {
        debugPrint('[axis_test] warm skipped ($label): $e');
      }
    }

    await warm('settings', c.read(settingsProvider.future));
    await warm('currencies', c.read(currenciesProvider.future));
    await warm('currentUser', c.read(currentUserProvider.future));
    await warm('activeOp', c.read(activeShiftOperatorProvider.future));
    await warm('isOwner', c.read(isOwnerProvider.future));
    await warm('effectivePermissions', c.read(effectivePermissionsProvider.future));
    await warm('canManageGroup', c.read(canManageGroupProvider.future));
    await warm('googleLinked', c.read(googleLinkedProvider.future));
    await warm('workspaceMode', c.read(workspaceModeProvider.future));
    await warm('deviceRole', c.read(deviceRoleProvider.future));
    await warm('deviceUsers', c.read(deviceUsersProvider.future));
    await warm('activeShift', c.read(activeShiftProvider.future));
    await warm('shiftsHistory', c.read(shiftsHistoryProvider.future));
    await warm('users', c.read(usersProvider.future));
    await warm('devices', c.read(devicesProvider.future));
    await warm('ownDeviceName', c.read(ownDeviceNameProvider.future));
    await warm('ownerDisplayName', c.read(ownerDisplayNameProvider.future));
    await warm('drawerPhoto', c.read(drawerPhotoProvider.future));
    await warm('accounts', c.read(accountsProvider.future));
    await warm('allAccounts', c.read(allAccountsProvider.future));
    await warm('summary', c.read(summaryProvider.future));
    await warm('counts', c.read(countsProvider.future));
    await warm('notifications', c.read(notificationsProvider.future));
    await warm('unreadCount', c.read(unreadCountProvider.future));
    await warm('unreadChat', c.read(unreadChatProvider.future));
    await warm('pendingItemConflicts', c.read(pendingItemConflictsProvider.future));
    await warm('pendingRemindersCount', c.read(pendingRemindersCountProvider.future));
    await warm('subscription', c.read(subscriptionProvider.future));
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

  Future<void> waitDrawer(WidgetTester tester, {bool open = true}) async {
    for (var i = 0; i < 40; i++) {
      final visible = find.byType(Drawer).evaluate().isNotEmpty;
      if (visible == open) return;
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump(const Duration(milliseconds: 120));
    }
  }

  Future<void> waitForFinder(
    WidgetTester tester,
    Finder finder, {
    bool present = true,
  }) async {
    for (var i = 0; i < 40; i++) {
      final has = finder.evaluate().isNotEmpty;
      if (has == present) return;
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump(const Duration(milliseconds: 80));
    }
  }

  group('المحور 1: منطق الورديات، التوقيت الثانوي، ووضع الزيارة الآمن', () {
    test('تنبيه نهاية الدوام حسب الوقت معطل افتراضياً (إعداد ثانوي اختياري)', () async {
      final (db, repo, engine, tmp) = await openTestRepo('default_shift_opt_in');
      try {
        const defaultCfg = DailyNotifyConfig();
        expect(defaultCfg.shiftEnabled, isFalse);

        final loaded = await DailyHarvestService.loadConfig(repo);
        expect(loaded.shiftEnabled, isFalse);
        expect(loaded.dailyEnabled, isTrue);

        await DailyHarvestService.saveConfig(repo, shiftEnabled: true);
        final afterSave = await DailyHarvestService.loadConfig(repo);
        expect(afterSave.shiftEnabled, isTrue);
      } finally {
        await disposeTestRepo(db, engine, tmp);
      }
    });

    test('وضع الزيارة يحفظ وردية المشغّل الفعلي ويمنع أي كتابة أو تعديل', () async {
      final (db, repo, engine, tmp) = await openTestRepo('visit_mode_guard');
      try {
        final devId = repo.requireDeviceId;
        final ownerId = await seedOwner(repo, name: 'المدير الرئيسي');
        final cashierId = await repo.saveUser(AppUser(
          name: 'كاشير المساء',
          role: UserRole.cashier,
          deviceId: devId,
          pin: '1234',
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
        ));

        final owner = (await repo.userById(ownerId))!;
        final cashier = (await repo.userById(cashierId))!;

        final ownerShift = await ShiftService.ensureOpenShift(
          db,
          workspaceId: repo.requireWorkspaceId,
          deviceId: devId,
          user: owner,
        );
        expect(ownerShift.status, 'open');

        // دخول في وضع الزيارة بصلاحية الكاشير
        repo.enterVisitMode(cashier);
        expect(repo.isVisitMode, isTrue);
        expect((await repo.currentUser())?.id, cashierId);
        expect((await repo.activeShiftOperatorUser())?.id, ownerId);

        // وردية المشغّل الأصلي تبقى مفتوحة دون تعليق أو إغلاق
        final openAfterVisit = await ShiftService.getOpenShift(
          db,
          workspaceId: repo.requireWorkspaceId,
          deviceId: devId,
        );
        expect(openAfterVisit?.id, ownerShift.id);
        expect(openAfterVisit?.userId, ownerId);
        expect(openAfterVisit?.status, 'open');

        // تنبيه الجدولة لا يعمل أثناء وضع الزيارة
        expect(await ShiftService.checkScheduledShiftEnd(repo), isFalse);

        // حظر جميع التعديلات أثناء وضع الزيارة
        await expectLater(
          repo.saveAccount(Account(
            name: 'حساب مرفوض',
            kind: AccountKind.customer,
            currency: 'YER',
            createdAt: DateTime.now(),
            updatedAt: DateTime.now(),
          )),
          throwsA(isA<StateError>()),
        );
        await expectLater(
          repo.saveTx(Tx(
            type: OpType.revenue,
            amount: 500,
            currency: 'YER',
            date: DateTime.now(),
            createdAt: DateTime.now(),
            updatedAt: DateTime.now(),
          )),
          throwsA(isA<StateError>()),
        );
        await expectLater(
          repo.saveItem(Item(
            name: 'صنف مرفوض',
            sellPrice: 100,
            createdAt: DateTime.now(),
            updatedAt: DateTime.now(),
          )),
          throwsA(isA<StateError>()),
        );
        await expectLater(
          repo.saveUser(cashier.copyWith(name: 'اسم مرفوض')),
          throwsA(isA<StateError>()),
        );
        await expectLater(
          repo.setCurrentUser(cashierId),
          throwsA(isA<StateError>()),
        );
        await expectLater(
          repo.setActiveOperatorUser(cashier),
          throwsA(isA<StateError>()),
        );
        await expectLater(
          repo.setSyncedSetting('businessName', 'اسم مرفوض'),
          throwsA(isA<StateError>()),
        );
        await expectLater(
          ShiftService.closeCurrentShiftAndNotify(repo),
          throwsA(isA<StateError>()),
        );

        // إنهاء وضع الزيارة يعيد المشغّل الأصلي فوراً
        repo.exitVisitMode();
        expect(repo.isVisitMode, isFalse);
        expect((await repo.currentUser())?.id, ownerId);

        // الانتقال الرسمي من الزيارة يغلق الوردية السابقة ويفتح وردية جديدة
        repo.enterVisitMode(cashier);
        final res = await ShiftService.switchUserWithHandover(
          repo,
          targetUser: cashier,
          closePreviousShift: true,
          notes: 'تسليم المساء',
        );
        expect(repo.isVisitMode, isFalse);
        expect(res.closedShift.status, 'closed');
        expect(res.closedShift.userId, ownerId);
        expect(res.nextShift?.status, 'open');
        expect(res.nextShift?.userId, cashierId);
        expect((await repo.activeShiftOperatorUser())?.id, cashierId);
      } finally {
        await disposeTestRepo(db, engine, tmp);
      }
    });
  });

  group('المحور 2: سقف المستخدمين، تحصين المالك، ومقعد الجهاز الواحد', () {
    test('سقف مستخدمَين للجهاز الواحد مع حفظ مقعد جهاز واحد وتحصين المالك', () async {
      final (db, repo, engine, tmp) = await openTestRepo('user_cap_hardening');
      try {
        final devId = repo.requireDeviceId;
        final ownerId = await seedOwner(repo, name: 'المالك');
        final cashierId = await repo.saveUser(AppUser(
          name: 'موظف 2',
          role: UserRole.cashier,
          deviceId: devId,
          pin: '1122',
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
        ));

        // مقعد جهاز واحد لم يتغير عند إضافة المستخدم الثاني
        final devRows = await db.query('devices');
        expect(devRows.length, 1);
        final lic = await DeviceLicense.check(repo);
        expect(lic.connectedDevices, 1);

        // محاولة إضافة مستخدم ثالث على نفس الجهاز تُرفض
        await expectLater(
          repo.saveUser(AppUser(
            name: 'موظف 3',
            role: UserRole.cashier,
            deviceId: devId,
            createdAt: DateTime.now(),
            updatedAt: DateTime.now(),
          )),
          throwsA(isA<StateError>()),
        );

        // تعديل بيانات المستخدم الثاني نفسها (الاسم/PIN) ينجح حتى عند الوصول للسقف
        final cashier = (await repo.userById(cashierId))!;
        await repo.saveUser(cashier.copyWith(name: 'موظف 2 المحدّث', pin: '5566'));
        expect((await repo.userById(cashierId))?.name, 'موظف 2 المحدّث');

        // تحصين المالك: لا يمكن خفض دوره أو إيقافه
        final owner = (await repo.userById(ownerId))!;
        await expectLater(
          repo.saveUser(owner.copyWith(role: UserRole.cashier)),
          throwsA(isA<StateError>()),
        );
        await expectLater(
          repo.saveUser(owner.copyWith(active: false)),
          throwsA(isA<StateError>()),
        );

        // عند تسجيل دخول الموظف الثاني: يستطيع تعديل بياناته الشخصية فقط ولا يستطيع ترقية دوره
        await repo.setCurrentUser(cashierId);
        final updatedCashier = (await repo.userById(cashierId))!;
        await repo.saveUser(updatedCashier.copyWith(pin: '9988'));
        final savedCashier = (await repo.userById(cashierId))!;
        expect(savedCashier.pin, isNot('9988'));
        expect(Security.verifySecret('9988', savedCashier.pin), isTrue);
        expect(Security.verifySecret('0000', savedCashier.pin), isFalse);

        await expectLater(
          repo.saveUser(updatedCashier.copyWith(role: UserRole.admin)),
          throwsA(isA<StateError>()),
        );
      } finally {
        await disposeTestRepo(db, engine, tmp);
      }
    });

    testWidgets('واجهة UsersScreen تعرض الحساب الشخصي فقط وتزيل الحقول الملغاة', (tester) async {
      late Database db;
      late Repo repo;
      late SyncEngine engine;
      late Directory tmp;
      late int ownerId;
      ProviderContainer? container;

      await tester.runAsync(() async {
        final opened = await openTestRepo('users_ui_self_only');
        db = opened.$1;
        repo = opened.$2;
        engine = opened.$3;
        tmp = opened.$4;
        ownerId = await seedOwner(
          repo,
          name: 'حسابي المالك',
          email: 'owner@keep.test',
        );
        await repo.saveUser(AppUser(
          name: 'الكاشير المخفي في القائمة',
          role: UserRole.cashier,
          deviceId: repo.requireDeviceId,
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
        ));
        container = await warmTestContainer(repo, engine);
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
                child: UsersScreen(),
              ),
            ),
          ),
        );
        await settle(tester);

        // يعرض الحساب الشخصي فقط دون المستخدم الآخر ودون زر دخول أو زر إضافة ثالث
        expect(find.byKey(ValueKey('user_self_card_$ownerId')), findsOneWidget);
        expect(find.text('الكاشير المخفي في القائمة'), findsNothing);
        expect(find.text('دخول'), findsNothing);
        expect(find.byKey(const ValueKey('users_add_btn')), findsNothing);
        expect(find.textContaining('2 من 2'), findsOneWidget);

        // فتح محرر الحساب الشخصي والتأكد من تنظيف الحقول وحماية حساب المالك
        await tester.tap(find.byKey(ValueKey('user_self_edit_btn_$ownerId')));
        await waitForFinder(
          tester,
          find.byKey(const ValueKey('user_editor_save_btn')),
        );
        await settle(tester, cycles: 6);

        expect(find.text('رمز PIN (اختياري)'), findsOneWidget);
        expect(find.text('موعد انتهاء الدوام (إعداد ثانوي اختياري)'), findsOneWidget);
        expect(find.text('البريد الإلكتروني (اختياري)'), findsNothing);
        expect(find.text('كلمة مرور (اختياري)'), findsNothing);
        expect(find.text('الصلاحيات التفصيلية'), findsNothing);

        final activeSwitch = tester.widget<SwitchListTile>(
          find.byKey(const ValueKey('user_editor_active_switch')),
        );
        expect(activeSwitch.onChanged, isNull);

        // حفظ التعديل يؤكد بقاء البريد الأصلي غير ممسوح
        await tester.tap(find.byKey(const ValueKey('user_editor_save_btn')));
        await waitForFinder(
          tester,
          find.byKey(const ValueKey('user_editor_save_btn')),
          present: false,
        );
        await settle(tester);
        final reloaded = await tester.runAsync(() => repo.userById(ownerId));
        expect(reloaded?.email, 'owner@keep.test');
      } finally {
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
    });
  });

  group('المحور 1 (واجهة): القائمة الجانبية ووضع الزيارة في HomeShell', () {
    testWidgets('الضغط على اسم المستخدم بالدرج يفتح نافذة التبديل ووضع الزيارة مع الشريط الواضح', (tester) async {
      late Database db;
      late Repo repo;
      late SyncEngine engine;
      late Directory tmp;
      late int ownerId;
      late int cashierId;
      ProviderContainer? container;

      await tester.runAsync(() async {
        final opened = await openTestRepo('drawer_visit_ui');
        db = opened.$1;
        repo = opened.$2;
        engine = opened.$3;
        tmp = opened.$4;
        await repo.setSetting('phone', '770000000');
        await repo.setSetting('email', 'owner@drawer.test');
        await repo.setSetting('businessActivity', 'general');
        ownerId = await seedOwner(repo, name: 'مدير المتجر', email: 'owner@drawer.test');
        cashierId = await repo.saveUser(AppUser(
          name: 'بائع المساء',
          role: UserRole.cashier,
          deviceId: repo.requireDeviceId,
          pin: '2468',
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
        ));
        container = await warmTestContainer(repo, engine);
      });

      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(800, 1600);
      try {
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container!,
            child: MaterialApp(
              theme: AppTheme.light(),
              locale: const Locale('ar'),
              supportedLocales: const [Locale('ar')],
              localizationsDelegates: GlobalMaterialLocalizations.delegates,
              home: const HomeShell(),
            ),
          ),
        );
        await settle(tester);

        // فتح القائمة الجانبية
        await tester.tap(find.byIcon(Icons.menu).first);
        await waitDrawer(tester, open: true);
        await settle(tester);

        // الضغط على منطقة اسم المستخدم يفتح نافذة التبديل والزيارة
        await tester.tap(find.byKey(const ValueKey('drawer_user_switch_tap')));
        await settle(tester);

        expect(find.byKey(const ValueKey('users_switch_popup_dialog')), findsOneWidget);
        expect(find.text('بائع المساء'), findsWidgets);
        expect(
          find.byKey(ValueKey('switch_close_shift_$cashierId')),
          findsOneWidget,
        );
        expect(
          find.byKey(ValueKey('enter_visit_mode_$cashierId')),
          findsOneWidget,
        );

        // اختيار وضع الزيارة + إدخال PIN الصحيح
        await tester.tap(find.byKey(ValueKey('enter_visit_mode_$cashierId')));
        await settle(tester);

        await tester.enterText(find.byType(TextField).last, '2468');
        await tester.tap(find.text('تأكيد'));
        await waitForFinder(
          tester,
          find.byKey(const ValueKey('users_switch_popup_dialog')),
          present: false,
        );
        await settle(tester);

        expect(repo.isVisitMode, isTrue);
        final activeOp = await tester.runAsync(() => repo.activeShiftOperatorUser());
        expect(activeOp?.id, ownerId);

        // إغلاق الدرج لرؤية شريط وضع الزيارة الدائم أعلى الشاشة
        Navigator.of(tester.element(find.byType(Drawer))).pop();
        await waitDrawer(tester, open: false);
        await settle(tester);

        expect(find.byKey(const ValueKey('visit_mode_banner')), findsOneWidget);
        expect(find.byKey(const ValueKey('exit_visit_mode_btn')), findsOneWidget);

        // إنهاء وضع الزيارة من الشريط يعيد الوضع الطبيعي فوراً
        await tester.tap(find.byKey(const ValueKey('exit_visit_mode_btn')));
        await waitForFinder(
          tester,
          find.byKey(const ValueKey('visit_mode_banner')),
          present: false,
        );
        await settle(tester);

        expect(repo.isVisitMode, isFalse);
        expect(find.byKey(const ValueKey('visit_mode_banner')), findsNothing);
      } finally {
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
    });
  });

  group('المحور 3: تحصين PIN، عزل العضو، حسابات الورديات، والنسخ الاحتياطي', () {
    test('حماية is_me والربط الدائم وسقف صلاحيات العضو وتصفير المشغل عند الانضمام', () async {
      final (db, repo, engine, tmp) = await openTestRepo('member_ceiling_isolation');
      try {
        final devId = repo.requireDeviceId;
        final ownerId = await seedOwner(repo, name: 'المدير');
        final cashierId = await repo.saveUser(AppUser(
          name: 'كاشير الصالة',
          role: UserRole.cashier,
          deviceId: devId,
          pin: '7788',
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
        ));

        // التبديل إلى الكاشير يحدّث المشغّل النشط ولا يغيّر is_me على المالك في القاعدة
        await repo.setCurrentUser(cashierId);
        expect((await repo.currentUser())?.id, cashierId);
        expect((await repo.userById(ownerId))?.isMe, isTrue);
        expect((await repo.userById(cashierId))?.isMe, isFalse);

        // العودة للمدير لإنشاء الوكيل وتحديث صلاحيات الكاشير قبل تعيين الجهاز كعضو
        await repo.setCurrentUser(ownerId);
        final agentId = await repo.saveUser(AppUser(
          name: 'وكيل الفرع',
          role: UserRole.agent,
          deviceId: 'other-device',
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
        ));
        await repo.saveUser(
          (await repo.userById(cashierId))!.copyWith(
            role: UserRole.cashier,
            permissions: const {'add_tx': true, 'manage_backup': true},
          ),
        );
        await db.update(
          'devices',
          {'is_owner': 0, 'user_id': agentId},
          where: 'id = ?',
          whereArgs: [devId],
        );
        await repo.setCurrentUser(cashierId);
        final resolvedMember = await repo.currentUser();
        expect(resolvedMember?.role, UserRole.cashier);
        final effPerms = await repo.effectivePermissions();
        expect(effPerms.isAdmin, isFalse);
        expect(effPerms.canManageItems, isFalse);
        expect(effPerms.canDeleteTx, isFalse);

        // Security.verifySecret fail-closed on empty secret
        expect(Security.verifySecret('', ''), isFalse);
        expect(Security.verifySecret('1234', ''), isFalse);
        expect(Security.verifySecret('1234', '1234'), isTrue);

        // wipeLocalDataForJoin يمسح work_shifts ومشغّل الوردية المحلي
        await repo.wipeLocalDataForJoin();
        final shiftsAfterWipe = await db.query('work_shifts');
        expect(shiftsAfterWipe, isEmpty);
        expect(await repo.activeOperatorUserId(), isNull);
      } finally {
        await disposeTestRepo(db, engine, tmp);
      }
    });

    test('احتساب المرتجع متعدد العملات وصافي السالب والنسخ الاحتياطي والمزامنة للورديات', () async {
      final (db, repo, engine, tmp) = await openTestRepo('shifts_accounting_sync');
      try {
        final devId = repo.requireDeviceId;
        final ownerId = await seedOwner(repo, name: 'المدير المالي');
        final cashierId = await repo.saveUser(AppUser(
          name: 'بائع الصالة',
          role: UserRole.cashier,
          deviceId: devId,
          pin: '3344',
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
        ));
        await repo.setSetting('defaultCurrency', 'YER');
        await db.insert(
          'currencies',
          {'code': 'USD', 'name': 'دولار', 'symbol': r'$', 'rate': 530.0, 'decimal': 2},
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
        final itemId = await repo.saveItem(Item(
          name: 'صنف اختبار',
          sellPrice: 10.0,
          quantity: 20.0,
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
        ));
        final custId = await repo.saveAccount(Account(
          name: 'عميل عادي',
          kind: AccountKind.customer,
          currency: 'USD',
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
        ));

        // فاتورة سابقة من وردية المالك بقيمة 15 USD لإرجاعها لاحقاً داخل وردية البائع
        final ownerBefore = (await repo.userById(ownerId))!;
        await repo.setActiveOperatorUser(ownerBefore);
        await ShiftService.ensureOpenShift(
          db,
          workspaceId: repo.requireWorkspaceId,
          deviceId: devId,
          user: ownerBefore,
        );
        final priorSaleTxId = await repo.saveTx(
          Tx(
            accountId: custId,
            accountKind: AccountKind.customer,
            type: OpType.revenue,
            amount: 15.0,
            currency: 'USD',
            rate: 530.0,
            date: DateTime.now(),
            description: 'فاتورة سابقة #0',
            reference: 'INV-0',
            createdAt: DateTime.now(),
            updatedAt: DateTime.now(),
          ),
          items: [
            InvoiceLine(
              itemId: itemId,
              name: 'صنف اختبار',
              quantity: 1,
              unitPrice: 15.0,
              total: 15.0,
            ),
          ],
          deductStock: true,
        );

        final cashier = (await repo.userById(cashierId))!;
        await repo.setActiveOperatorUser(cashier);
        final shift = await ShiftService.ensureOpenShift(
          db,
          workspaceId: repo.requireWorkspaceId,
          deviceId: devId,
          user: cashier,
        );

        // بيع 10 USD بسعر صرف 530 = 5300 YER
        await repo.saveTx(
          Tx(
            accountId: custId,
            accountKind: AccountKind.customer,
            type: OpType.revenue,
            amount: 10.0,
            currency: 'USD',
            rate: 530.0,
            date: DateTime.now(),
            description: 'فاتورة نقدية مدفوعة #1',
            reference: 'INV-1',
            createdAt: DateTime.now(),
            updatedAt: DateTime.now(),
          ),
          items: [
            InvoiceLine(
              itemId: itemId,
              name: 'صنف اختبار',
              quantity: 1,
              unitPrice: 10.0,
              total: 10.0,
            ),
          ],
          deductStock: true,
        );

        // دين يدوي بدون أصناف لا يُحتسب ضمن مبيعات الوردية
        await repo.saveTx(Tx(
          accountId: custId,
          accountKind: AccountKind.customer,
          type: OpType.debit,
          amount: 10.0,
          currency: 'USD',
          date: DateTime.now(),
          description: 'سلفة شخصية',
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
        ));

        final priorSaleTx = (await repo.transactions())
            .firstWhere((t) => t.id == priorSaleTxId);

        // مرتجع بقيمة 15 USD لفاتورة سابقة (> مبيعات الوردية لإثبات السماح بصافي سالب)
        final retTxId = await repo.processSalesReturn(
          originalTx: priorSaleTx,
          returnLines: [
            InvoiceLine(
              itemId: itemId,
              name: 'صنف اختبار',
              quantity: 1,
              unitPrice: 15.0,
              total: 15.0,
            ),
          ],
          refundCash: true,
        );
        final retRow = (await db.query('transactions', where: 'id = ?', whereArgs: [retTxId])).first;
        expect(retRow['shift_id'], shift.id);
        expect(retRow['created_by_user_id'], cashierId);

        final metrics = await ShiftService.computeShiftMetrics(db, shift);
        expect(metrics.invoiceCount, 1);
        expect(metrics.salesTotal, closeTo(5300.0, 0.01));
        expect(metrics.returnsTotal, closeTo(7950.0, 0.01));
        expect(metrics.netSales, closeTo(-2650.0, 0.01));

        // تبديل للمالك يعلّق وردية البائع، ثم إغلاق الوردية المعلّقة بالمعرف
        final owner = (await repo.userById(ownerId))!;
        await repo.setActiveOperatorUser(owner);
        await ShiftService.ensureOpenShift(
          db,
          workspaceId: repo.requireWorkspaceId,
          deviceId: devId,
          user: owner,
        );
        final parked = (await db.query('work_shifts', where: 'id = ?', whereArgs: [shift.id])).first;
        expect(parked['status'], 'parked');

        await ShiftService.closeShiftById(repo, shift.id!, notes: 'إغلاق يدوي');
        final closed = (await db.query('work_shifts', where: 'id = ?', whereArgs: [shift.id])).first;
        expect(closed['status'], 'closed');
        expect((closed['net_sales'] as num).toDouble(), closeTo(-2650.0, 0.01));

        // التحقق من تسجيل عمليات المزامنة للوردية بكيان EntityKind.workShift
        final shiftOps = await db.query(
          'operations',
          where: 'entity_type = ?',
          whereArgs: [EntityKind.workShift.name],
        );
        expect(shiftOps, isNotEmpty);

        // النسخ الاحتياطي والاستعادة يشملان جدول work_shifts
        final backup = await repo.exportAll(localOnly: true);
        final data = backup['data']! as Map<String, Object?>;
        expect((data['work_shifts']! as List), isNotEmpty);

        await db.delete('work_shifts');
        await repo.importAll(backup);
        final restoredShifts = await db.query('work_shifts');
        expect(restoredShifts.any((r) => r['id'] == shift.id), isTrue);
      } finally {
        await disposeTestRepo(db, engine, tmp);
      }
    });
  });

  group('إصلاحات العزل والإشعارات والنسخ وإلغاء الرموز التعبيرية والتخصيص المدفوع', () {
    test('نص الإشعار ومشاركة السند لا يحتوي على أي رموز تعبيرية ويشمل الإجمالي والرصيد', () async {
      final (db, repo, engine, tmp) = await openTestRepo('caption_clean');
      try {
        final custId = await repo.saveAccount(Account(
          name: 'عميل الفاتورة النظيفة',
          kind: AccountKind.customer,
          currency: 'YER',
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
        ));
        final txId = await repo.saveTx(Tx(
          accountId: custId,
          accountKind: AccountKind.customer,
          type: OpType.debit,
          amount: 15000.0,
          currency: 'YER',
          date: DateTime.now(),
          description: 'فاتورة مبيعات آجل',
          reference: 'INV-777',
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
        ));
        final tx = (await repo.transactionById(txId))!;
        final account = await repo.account(custId);
        final caption = await TxShare.caption(
          repo: repo,
          tx: tx,
          account: account,
        );

        // خلو النص من الإيموجي تماماً
        expect(caption.contains('🧾'), isFalse);
        expect(caption.contains('🏪'), isFalse);
        expect(caption.contains('📝'), isFalse);
        expect(caption.contains('👨‍💼'), isFalse);
        expect(caption.contains('📅'), isFalse);
        // خلو النص من عبارة السند الآلي (تترك فقط في الصورة وPDF)
        expect(caption.contains('سند آلي لا يحتاج إلى ختم أو توقيع'), isFalse);
        // احتواء النص على قيمة الفاتورة والرصيد الحالي بصيغة المخاطب
        expect(caption.contains('قيمة الفاتورة:'), isTrue);
        expect(caption.contains('الرصيد الحالي لحسابكم:'), isTrue);

        // فحص نص السند voucherText
        final vText = voucherText(
          v: Voucher(
            number: '12345',
            kind: VoucherKind.receipt,
            amount: 5000.0,
            currency: 'YER',
            accountId: custId,
            date: DateTime.now(),
            statement: 'دفعة حساب',
            createdAt: DateTime.now(),
            updatedAt: DateTime.now(),
          ),
          account: account,
          currency: const CurrencyDef('YER', 'ريال يمني', 'ر.ي', 0),
          orgName: 'منشأة تجريبية',
        );
        expect(vText.contains('📄'), isFalse);
        expect(vText.contains('المبلغ:'), isTrue);
        expect(vText.contains('سند قبض رقم 12345'), isTrue);
      } finally {
        await disposeTestRepo(db, engine, tmp);
      }
    });

    test('resyncAllToGroup يستبعد السجلات المحذوفة ولا يعيد إحياءها', () async {
      final (db, repo, engine, tmp) = await openTestRepo('resync_deleted_guard');
      try {
        await db.update('devices', {'is_owner': 1});
        await db.insert(
          'sync_meta',
          {'key': 'workspaceMode', 'value': 'host'},
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
        await repo.setSetting('sync.workspaceMode', 'owner');
        await repo.setSetting('sync.workspaceId', 'WS-TEST-RESYNC');

        // صنف نشط وآخر محذوف
        final activeItemId = await repo.saveItem(Item(
          name: 'صنف نشط',
          sellPrice: 100.0,
          quantity: 10.0,
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
        ));
        final deletedItemId = await repo.saveItem(Item(
          name: 'صنف محذوف',
          sellPrice: 50.0,
          quantity: 5.0,
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
        ));
        await repo.deleteItem(deletedItemId);

        // عميل نشط وآخر محذوف
        final activeAccId = await repo.saveAccount(Account(
          name: 'عميل نشط',
          kind: AccountKind.customer,
          currency: 'YER',
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
        ));
        final deletedAccId = await repo.saveAccount(Account(
          name: 'عميل محذوف',
          kind: AccountKind.customer,
          currency: 'YER',
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
        ));
        await repo.deleteAccount(deletedAccId);

        // تفعيل عنوان سحابي مسجل ليُدرج SyncRecorder العمليات في sync_queue
        await repo.setSetting('cloudBackendUrl', 'https://qa-resync.example.com');
        // تفريغ طابور العمليات لفحص ما يضعه resyncAllToGroup فقط
        await db.delete('sync_queue');

        final count = await repo.resyncAllToGroup();
        expect(count, greaterThan(0));

        final queuedOps = await db.rawQuery('''
          SELECT o.entity_type, o.entity_id
          FROM sync_queue q
          INNER JOIN operations o ON o.id = q.operation_id
        ''');
        final itemOps = queuedOps.where((q) => q['entity_type'] == EntityKind.item.name).toList();
        final accOps = queuedOps.where((q) => q['entity_type'] == EntityKind.account.name).toList();

        // الصنف والعميل النشطان فقط هما في الطابور
        expect(itemOps.any((q) => q['entity_id'] == activeItemId.toString()), isTrue);
        expect(itemOps.any((q) => q['entity_id'] == deletedItemId.toString()), isFalse);

        expect(accOps.any((q) => q['entity_id'] == activeAccId.toString()), isTrue);
        expect(accOps.any((q) => q['entity_id'] == deletedAccId.toString()), isFalse);
      } finally {
        await disposeTestRepo(db, engine, tmp);
      }
    });

    testWidgets('حظر تبديل المستخدمين وإدارة الورديات بالدرج في الوضع المحلي والنسخة التجريبية', (tester) async {
      late Database db;
      late Repo repo;
      late SyncEngine engine;
      late Directory tmp;
      ProviderContainer? container;
      await tester.runAsync(() async {
        final (testDb, testRepo, testEngine, testTmp) =
            await openTestRepo('drawer_local_gating');
        db = testDb;
        repo = testRepo;
        engine = testEngine;
        tmp = testTmp;
        await seedOwner(repo, name: 'مالك المنشأة', email: 'owner@local.test');
        await repo.setSetting('profile.owner_name', 'مالك المنشأة');
        // تهيئة المشترك كوضع محلي غير مشترك
        container = await warmTestContainer(
          repo,
          engine,
          sub: SubscriptionState.none,
        );
      });
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(800, 1600);
      try {
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container!,
            child: MaterialApp(
              theme: AppTheme.light(),
              locale: const Locale('ar'),
              supportedLocales: const [Locale('ar')],
              localizationsDelegates: GlobalMaterialLocalizations.delegates,
              home: const HomeShell(),
            ),
          ),
        );
        await settle(tester);
        // فتح القائمة الجانبية
        await tester.tap(find.byIcon(Icons.menu).first);
        await waitDrawer(tester, open: true);
        await settle(tester);

        // زر إدارة المستخدمين والورديات مخفي تماماً في الوضع المحلي
        expect(find.byKey(const ValueKey('drawer_users_tile')), findsNothing);

        // زر التبديل واسم المستخدم غير قابلين للضغط في الوضع المحلي
        expect(find.byKey(const ValueKey('drawer_user_switch_tap')), findsNothing);
        expect(find.byIcon(Icons.swap_horiz_rounded), findsNothing);
        expect(find.byKey(const ValueKey('users_switch_popup_dialog')), findsNothing);
      } finally {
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
    });
  });

  group('المحور 4: عزل مستخدمي الأجهزة، منع التجاوز الصامت، تحصين وضع الزيارة، ونسب الفاعل', () {
    test('عزل مستخدمي الأجهزة الأخرى والحسابات غير المربوطة في usersForDevice وsetCurrentUser/setActiveOperatorUser', () async {
      final (db, repo, engine, tmp) = await openTestRepo('device_user_isolation');
      try {
        final devId = repo.requireDeviceId;
        final ownerId = await seedOwner(repo, name: 'المدير الأساسي');
        final ownCashierId = await repo.saveUser(AppUser(
          name: 'كاشير نفس الجهاز',
          role: UserRole.cashier,
          deviceId: devId,
          pin: '1111',
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
        ));

        // مستخدم مربوط بجهاز آخر (مثل جهاز الكمبيوتر)
        const peerDevId = 'PC-MAIN-01';
        final peerAdminId = await db.insert('users', {
          'name': 'مدير الكمبيوتر',
          'role': 'admin',
          'pin': '',
          'password': '',
          'permissions': 'add_tx,edit_tx,delete_tx,view_reports',
          'device_id': peerDevId,
          'is_me': 0,
          'active': 1,
          'workspace_id': repo.requireWorkspaceId,
          'deleted_at': '',
          'created_at': DateTime.now().toIso8601String(),
          'updated_at': DateTime.now().toIso8601String(),
        });
        await db.insert('devices', {
          'id': peerDevId,
          'workspace_id': repo.requireWorkspaceId,
          'name': 'جهاز الكمبيوتر',
          'platform': 'windows',
          'user_id': peerAdminId,
          'is_paired': 1,
          'is_owner': 1,
          'revoked_at': '',
          'created_at': DateTime.now().toIso8601String(),
          'updated_at': DateTime.now().toIso8601String(),
        });

        // مستخدم قديم بـ device_id فارغ ومربوط بجهاز آخر أو غير مربوط بالجهاز الحالي
        final unboundPeerId = await db.insert('users', {
          'name': 'موظف جهاز آخر غير مربوط',
          'role': 'cashier',
          'pin': '',
          'password': '',
          'permissions': 'add_tx',
          'device_id': '',
          'is_me': 0,
          'active': 1,
          'workspace_id': repo.requireWorkspaceId,
          'deleted_at': '',
          'created_at': DateTime.now().toIso8601String(),
          'updated_at': DateTime.now().toIso8601String(),
        });

        final devUsers = await repo.usersForDevice();
        final devUserIds = devUsers.map((u) => u.id).toSet();
        expect(devUserIds.contains(ownerId), isTrue);
        expect(devUserIds.contains(ownCashierId), isTrue);
        expect(devUserIds.contains(peerAdminId), isFalse);
        expect(devUserIds.contains(unboundPeerId), isFalse);

        final peerAdmin = (await repo.userById(peerAdminId))!;
        final unboundPeer = (await repo.userById(unboundPeerId))!;

        await expectLater(repo.setCurrentUser(peerAdminId), throwsA(isA<StateError>()));
        await expectLater(repo.setActiveOperatorUser(peerAdmin), throwsA(isA<StateError>()));
        await expectLater(repo.setCurrentUser(unboundPeerId), throwsA(isA<StateError>()));
        await expectLater(repo.setActiveOperatorUser(unboundPeer), throwsA(isA<StateError>()));
      } finally {
        await disposeTestRepo(db, engine, tmp);
      }
    });

    test('حساب قديم بـ device_id فارغ غير مربوط لا يمنع إضافة المستخدم الثاني للجهاز', () async {
      final (db, repo, engine, tmp) = await openTestRepo('device_cap_unbound_legacy');
      try {
        final devId = repo.requireDeviceId;
        await seedOwner(repo, name: 'المدير الأساسي');
        await db.insert('users', {
          'name': 'حساب قديم غير مربوط',
          'role': 'cashier',
          'pin': '',
          'password': '',
          'permissions': 'add_tx',
          'device_id': '',
          'is_me': 0,
          'active': 1,
          'workspace_id': repo.requireWorkspaceId,
          'deleted_at': '',
          'created_at': DateTime.now().toIso8601String(),
          'updated_at': DateTime.now().toIso8601String(),
        });

        final secondId = await repo.saveUser(AppUser(
          name: 'كاشير الجهاز الثاني',
          role: UserRole.cashier,
          deviceId: devId,
          pin: '3344',
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
        ));
        expect(secondId, greaterThan(0));
        expect((await repo.usersForDevice()).length, 2);
      } finally {
        await disposeTestRepo(db, engine, tmp);
      }
    });

    test('المدير الأساسي بـ device_id فارغ أو قديم يبقى ظاهراً ويُحسب ضمن سقف المستخدمين (أساسي + 1 فقط)', () async {
      final (db, repo, engine, tmp) = await openTestRepo('owner_primary_cap_guard');
      try {
        final devId = repo.requireDeviceId;
        final ownerId = await seedOwner(repo, name: 'المدير الأساسي');
        // محاكاة حالة قاعدة بيانات قديمة أو مستعادة: device_id فارغ و is_me = 0
        await db.update(
          'users',
          {'device_id': '', 'is_me': 0},
          where: 'id = ?',
          whereArgs: [ownerId],
        );

        final beforeAdd = await repo.usersForDevice();
        expect(beforeAdd.any((u) => u.id == ownerId), isTrue);
        expect(beforeAdd.length, 1);

        final secondId = await repo.saveUser(AppUser(
          name: 'مستخدم إضافي وحيد',
          role: UserRole.cashier,
          deviceId: devId,
          pin: '5566',
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
        ));
        expect(secondId, greaterThan(0));

        final afterOneAdd = await repo.usersForDevice();
        expect(afterOneAdd.any((u) => u.id == ownerId), isTrue);
        expect(afterOneAdd.any((u) => u.id == secondId), isTrue);
        expect(afterOneAdd.length, 2);

        await expectLater(
          repo.saveUser(AppUser(
            name: 'مستخدم ثالث ممنوع',
            role: UserRole.cashier,
            deviceId: devId,
            pin: '7788',
            createdAt: DateTime.now(),
            updatedAt: DateTime.now(),
          )),
          throwsA(isA<StateError>()),
        );
      } finally {
        await disposeTestRepo(db, engine, tmp);
      }
    });

    test('حماية الإعدادات الحساسة والعمليات المدمرة أثناء وضع الزيارة مع السماح بتفضيلات العرض المحلية', () async {
      final (db, repo, engine, tmp) = await openTestRepo('visit_mode_settings_destructive');
      try {
        final devId = repo.requireDeviceId;
        await seedOwner(repo, name: 'المدير');
        final cashierId = await repo.saveUser(AppUser(
          name: 'كاشير المعاينة',
          role: UserRole.cashier,
          deviceId: devId,
          pin: '2222',
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
        ));
        final cashier = (await repo.userById(cashierId))!;

        repo.enterVisitMode(cashier);
        expect(repo.isVisitMode, isTrue);

        // الإعدادات الحساسة والتجارية محظورة أثناء وضع الزيارة
        await expectLater(repo.setSetting('password_hash', 'hacked'), throwsA(isA<StateError>()));
        await expectLater(repo.setSetting('account.passwordHash', 'hacked'), throwsA(isA<StateError>()));
        await expectLater(repo.setSetting('defaultCurrency', 'USD'), throwsA(isA<StateError>()));
        await expectLater(repo.setSetting('biometric', '1'), throwsA(isA<StateError>()));
        await expectLater(repo.setSetting('autoLock', '1'), throwsA(isA<StateError>()));

        // العمليات المدمرة أو المزامنة السيادية محظورة أثناء وضع الزيارة
        await expectLater(repo.wipeGroupData(), throwsA(isA<StateError>()));
        await expectLater(repo.cancelConflictingOperations(), throwsA(isA<StateError>()));
        await expectLater(repo.clearActivity(), throwsA(isA<StateError>()));
        await expectLater(repo.markChatSeen(), throwsA(isA<StateError>()));
        await expectLater(repo.markAllNotificationsSeen(), throwsA(isA<StateError>()));
        await expectLater(repo.resyncAllToGroup(), throwsA(isA<StateError>()));
        await expectLater(repo.restoreManagerOwnership(), throwsA(isA<StateError>()));
        await expectLater(repo.wipeLocalAndImportCloudSnapshot(), throwsA(isA<StateError>()));

        // تفضيلات الواجهة المحلية البحتة تبقى مسموحة
        await repo.setSetting('theme', 'dark');
        expect(await repo.getSetting('theme'), 'dark');
        await repo.setSetting('bigText', '1');
        expect(await repo.getSetting('bigText'), '1');
      } finally {
        repo.exitVisitMode();
        await disposeTestRepo(db, engine, tmp);
      }
    });

    test('نسب الفاعل الصحيح (operations.user_id, deleted_by, activity, created_by_name) بعد التبديل وإعادة التشغيل', () async {
      final (db, repo, engine, tmp) = await openTestRepo('actor_attribution_restart');
      try {
        final devId = repo.requireDeviceId;
        await seedOwner(repo, name: 'المدير الرئيسي');
        final opUserId = await repo.saveUser(AppUser(
          name: 'سالم الوكيل',
          role: UserRole.agent,
          deviceId: devId,
          pin: '4321',
          permissions: const {
            'add_tx': true,
            'edit_tx': true,
            'delete_tx': true,
            'manage_items': true,
            'view_reports': true,
          },
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
        ));

        await repo.setCurrentUser(opUserId);
        expect((await repo.activeShiftOperatorUser())?.id, opUserId);

        // محاكاة إعادة تشغيل التطبيق بإنشاء Repo جديد على نفس القاعدة دون إعادة استدعاء setCurrentUser
        final restartedRepo = Repo(databaseProvider: () async => db);
        await restartedRepo.initSyncInfra();
        expect((await restartedRepo.activeShiftOperatorUser())?.id, opUserId);

        final accId = await restartedRepo.saveAccount(Account(
          name: 'عميل سالم',
          kind: AccountKind.customer,
          currency: 'YER',
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
        ));
        final itemId = await restartedRepo.saveItem(Item(
          name: 'صنف سالم',
          sellPrice: 250.0,
          quantity: 10.0,
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
        ));
        final txId = await restartedRepo.saveTx(Tx(
          accountId: accId,
          accountKind: AccountKind.customer,
          type: OpType.credit,
          amount: 500.0,
          currency: 'YER',
          description: 'عملية منسوبة بعد التبديل وإعادة التشغيل',
          date: DateTime.now(),
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
        ));
        await restartedRepo.deleteAccount(accId);

        final accRow = (await db.query('accounts', where: 'id = ?', whereArgs: [accId])).first;
        expect(accRow['deleted_by'], opUserId);

        final txRow = (await db.query('transactions', where: 'id = ?', whereArgs: [txId])).first;
        expect(txRow['created_by_user_id'], opUserId);
        final txOps = await db.query(
          'operations',
          where: 'entity_type = ? AND entity_id = ?',
          whereArgs: ['tx', '$txId'],
        );
        expect(txOps, isNotEmpty);
        expect(txOps.first['user_id'], opUserId);

        final itemOps = await db.query(
          'operations',
          where: 'entity_type = ? AND entity_id = ?',
          whereArgs: ['item', '$itemId'],
        );
        expect(itemOps, isNotEmpty);
        final itemPayload = jsonDecode(itemOps.first['payload'] as String) as Map<String, dynamic>;
        expect(itemPayload['created_by_name'], 'سالم الوكيل');

        final opRows = await db.query(
          'operations',
          where: 'entity_id = ?',
          whereArgs: ['$accId'],
        );
        expect(opRows, isNotEmpty);
        for (final r in opRows) {
          expect(r['user_id'], opUserId);
        }

        final actRows = await db.query(
          'activity',
          where: 'ref_id = ?',
          whereArgs: ['$accId'],
          orderBy: 'id ASC',
        );
        expect(actRows.length, greaterThanOrEqualTo(2));
        for (final act in actRows) {
          expect(act['user_name'], 'سالم الوكيل');
        }
      } finally {
        await disposeTestRepo(db, engine, tmp);
      }
    });

    testWidgets('منع التبديل أو الزيارة الصامتة بدون PIN وتعطيل تسليم الوردية أثناء وضع الزيارة', (tester) async {
      late Database db;
      late Repo repo;
      late SyncEngine engine;
      late Directory tmp;
      late int cashierNoPinId;
      late int cashierWithPinId;
      ProviderContainer? container;

      await tester.runAsync(() async {
        final opened = await openTestRepo('fail_closed_switch_ui');
        db = opened.$1;
        repo = opened.$2;
        engine = opened.$3;
        tmp = opened.$4;
        await repo.setSetting('phone', '770000001');
        await repo.setSetting('email', 'owner@failclosed.test');
        await repo.setSetting('businessActivity', 'general');
        final ownerSeed = (await repo.currentUser())!;
        await repo.saveUser(ownerSeed.copyWith(
          name: 'المدير المؤمّن',
          email: 'owner@failclosed.test',
          role: UserRole.admin,
          pin: '1357',
          deviceId: repo.requireDeviceId,
          isMe: true,
          updatedAt: DateTime.now(),
        ));
        cashierNoPinId = await repo.saveUser(AppUser(
          name: 'بائع بلا رمز',
          role: UserRole.cashier,
          deviceId: repo.requireDeviceId,
          pin: '',
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
        ));
        // تقليص سقف التعديل أو استبدال الاختبار بفحص حساب غير مؤمّن ثم حساب مؤمّن
        container = await warmTestContainer(repo, engine);
      });

      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(800, 1600);
      try {
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container!,
            child: MaterialApp(
              theme: AppTheme.light(),
              locale: const Locale('ar'),
              supportedLocales: const [Locale('ar')],
              localizationsDelegates: GlobalMaterialLocalizations.delegates,
              home: const HomeShell(),
            ),
          ),
        );
        await settle(tester);

        await tester.tap(find.byIcon(Icons.menu).first);
        await waitDrawer(tester, open: true);
        await settle(tester);

        await tester.tap(find.byKey(const ValueKey('drawer_user_switch_tap')));
        await settle(tester);

        // محاولة الدخول في وضع الزيارة أو التبديل لحساب غير مؤمّن يجب أن تُرفض
        final visitNoPin = find.byKey(ValueKey('enter_visit_mode_$cashierNoPinId'));
        await tester.ensureVisible(visitNoPin);
        await settle(tester);
        await tester.tap(visitNoPin);
        await settle(tester);
        expect(repo.isVisitMode, isFalse);
        if (find.text('حسناً، فهمت').evaluate().isNotEmpty) {
          await tester.tap(find.text('حسناً، فهمت'));
          await settle(tester);
        }

        final switchNoPin = find.byKey(ValueKey('switch_close_shift_$cashierNoPinId'));
        await tester.ensureVisible(switchNoPin);
        await settle(tester);
        await tester.tap(switchNoPin);
        await settle(tester);
        expect(repo.isVisitMode, isFalse);
        if (find.text('حسناً، فهمت').evaluate().isNotEmpty) {
          await tester.tap(find.text('حسناً، فهمت'));
          await settle(tester);
        }

        // تعيين PIN للبائع ثم الدخول في وضع الزيارة والتحقق من تعطيل زر تسليم الوردية داخل وضع الزيارة
        await tester.runAsync(() async {
          final c = (await repo.userById(cashierNoPinId))!;
          cashierWithPinId = await repo.saveUser(c.copyWith(pin: '2468'));
          container!.invalidate(deviceUsersProvider);
          await container!.read(deviceUsersProvider.future);
        });
        await settle(tester);

        final visitWithPin = find.byKey(ValueKey('enter_visit_mode_$cashierWithPinId'));
        await tester.ensureVisible(visitWithPin);
        await settle(tester);
        await tester.tap(visitWithPin);
        await settle(tester);
        await tester.enterText(find.byType(TextField).last, '2468');
        await tester.tap(find.text('تأكيد'));
        await waitForFinder(
          tester,
          find.byKey(const ValueKey('users_switch_popup_dialog')),
          present: false,
        );
        await settle(tester);
        expect(repo.isVisitMode, isTrue);

        // إعادة فتح نافذة التبديل أثناء وضع الزيارة: زر تسليم وإغلاق الوردية معطّل
        await tester.tap(find.byKey(const ValueKey('drawer_user_switch_tap')));
        await settle(tester);
        final closeBtn = tester.widget<FilledButton>(
          find.byKey(ValueKey('switch_close_shift_$cashierWithPinId')),
        );
        expect(closeBtn.onPressed, isNull);
      } finally {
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
    });

    testWidgets('يمكن للمدير المؤمّن بـ PIN إغلاق وردية مفتوحة لموظف بلا PIN دون قفل', (tester) async {
      late Database db;
      late Repo repo;
      late SyncEngine engine;
      late Directory tmp;
      late int ownerId;
      late int cashierNoPinId;
      ProviderContainer? container;

      await tester.runAsync(() async {
        final opened = await openTestRepo('manager_closes_unpinned_shift_ui');
        db = opened.$1;
        repo = opened.$2;
        engine = opened.$3;
        tmp = opened.$4;
        await repo.setSetting('phone', '770000002');
        await repo.setSetting('email', 'owner@handover.test');
        await repo.setSetting('businessActivity', 'general');
        final ownerSeed = (await repo.currentUser())!;
        ownerId = await repo.saveUser(ownerSeed.copyWith(
          name: 'المدير العام',
          email: 'owner@handover.test',
          role: UserRole.admin,
          pin: '1357',
          deviceId: repo.requireDeviceId,
          isMe: true,
          updatedAt: DateTime.now(),
        ));
        cashierNoPinId = await repo.saveUser(AppUser(
          name: 'موظف بلا PIN',
          role: UserRole.cashier,
          deviceId: repo.requireDeviceId,
          pin: '',
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
        ));
        await repo.setCurrentUser(cashierNoPinId);
        final cashier = (await repo.userById(cashierNoPinId))!;
        await ShiftService.ensureOpenShift(
          db,
          workspaceId: repo.requireWorkspaceId,
          deviceId: repo.requireDeviceId,
          user: cashier,
        );
        container = await warmTestContainer(repo, engine);
      });

      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(800, 1600);
      try {
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container!,
            child: MaterialApp(
              theme: AppTheme.light(),
              locale: const Locale('ar'),
              supportedLocales: const [Locale('ar')],
              localizationsDelegates: GlobalMaterialLocalizations.delegates,
              home: const HomeShell(),
            ),
          ),
        );
        await settle(tester);

        await tester.tap(find.byIcon(Icons.menu).first);
        await waitDrawer(tester, open: true);
        await settle(tester);

        await tester.tap(find.byKey(const ValueKey('drawer_user_switch_tap')));
        await settle(tester);

        await tester.tap(find.byKey(ValueKey('switch_close_shift_$ownerId')));
        await waitForFinder(tester, find.byType(TextField));
        await tester.enterText(find.byType(TextField).last, '1357');
        await tester.tap(find.text('تأكيد'));
        await settle(tester);

        // يظهر مربع حوار تأكيد إغلاق الوردية والانتقال مباشرة دون قفل أو مطالبة برمز الموظف الغائب
        await waitForFinder(tester, find.text('إغلاق والانتقال الآن'));
        expect(find.text('إغلاق والانتقال الآن'), findsOneWidget);
        await tester.tap(find.text('إغلاق والانتقال الآن'));
        await waitForFinder(
          tester,
          find.byKey(const ValueKey('users_switch_popup_dialog')),
          present: false,
        );
        await settle(tester);

        await tester.runAsync(() async {
          expect((await repo.activeShiftOperatorUser())?.id, ownerId);
          final cashierOpen = await ShiftService.getOpenShift(
            db,
            workspaceId: repo.requireWorkspaceId,
            deviceId: repo.requireDeviceId,
            userId: cashierNoPinId,
          );
          expect(cashierOpen, isNull);
        });
      } finally {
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
    });
  });

  group('المحور 5: معالجة ملاحظات التدقيق الأمني المتقدمة', () {
    test('ensureSelfUserEmail و initSyncInfra لا يلوّثان بريد المشغّل المحلي الثاني عند إعادة التشغيل', () async {
      final (db, repo, engine, tmp) = await openTestRepo('self_email_no_cashier_leak');
      try {
        final devId = repo.requireDeviceId;
        final ownerId = await seedOwner(repo, name: 'مالك المنشأة', email: '');
        await repo.saveUser(
          (await repo.userById(ownerId))!.copyWith(pin: '1111'),
        );
        await repo.setSetting(Repo.accountEmailKey, 'owner@clean-seat.test');

        final cashierId = await repo.saveUser(AppUser(
          name: 'كاشير الفترة الثانية',
          role: UserRole.cashier,
          deviceId: devId,
          pin: '2222',
          email: '',
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
        ));

        await repo.setCurrentUser(cashierId);
        expect((await repo.activeShiftOperatorUser())?.id, cashierId);

        // محاكاة إعادة تشغيل التطبيق بينما المشغّل النشط هو الكاشير الثاني
        final restartedRepo = Repo(databaseProvider: () async => db);
        await restartedRepo.initSyncInfra();
        await restartedRepo.ensureSelfUserEmail();

        expect((await restartedRepo.activeShiftOperatorUser())?.id, cashierId);
        expect((await restartedRepo.userById(cashierId))?.email, '');
        expect(
          (await restartedRepo.userById(ownerId))?.email,
          'owner@clean-seat.test',
        );

        final leakedOps = await db.query(
          'operations',
          where: "entity_type = 'user' AND entity_id = ? AND payload LIKE ?",
          whereArgs: ['$cashierId', '%owner@clean-seat.test%'],
        );
        expect(leakedOps, isEmpty);
      } finally {
        await disposeTestRepo(db, engine, tmp);
      }
    });

    test('رفض دوال حل تعارض الأصناف ومنع إشعار الحصاد المكرر أثناء وضع الزيارة', () async {
      final (db, repo, engine, tmp) = await openTestRepo('visit_mode_conflict_harvest_guard');
      try {
        final devId = repo.requireDeviceId;
        final ownerId = await seedOwner(repo, name: 'المدير');
        final ownerUser = (await repo.userById(ownerId))!;

        final cashierId = await repo.saveUser(AppUser(
          name: 'كاشير المناوبة',
          role: UserRole.cashier,
          deviceId: devId,
          pin: '3333',
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
        ));

        final nowIso = DateTime.now().toIso8601String();
        final wsId = repo.requireWorkspaceId;
        final item1Id = await db.insert('items', {
          'workspace_id': wsId,
          'name': 'صنف متعارض 1',
          'sku': 'DUP-9901',
          'sell_price': 100.0,
          'buy_price': 60.0,
          'quantity': 5.0,
          'created_at': nowIso,
          'updated_at': nowIso,
        });
        final item2Id = await db.insert('items', {
          'workspace_id': wsId,
          'name': 'صنف متعارض 2',
          'sku': 'DUP-9901',
          'sell_price': 120.0,
          'buy_price': 70.0,
          'quantity': 4.0,
          'created_at': nowIso,
          'updated_at': nowIso,
        });

        final conflictKey = 'item_conflict:${item1Id}_$item2Id';
        final conflict = OfflineItemConflict(
          key: conflictKey,
          conflictType: 'sku',
          sharedSku: 'DUP-9901',
          item1Id: item1Id,
          item1Name: 'صنف متعارض 1',
          item1Creator: 'جهاز المدير',
          item2Id: item2Id,
          item2Name: 'صنف متعارض 2',
          item2Creator: 'جهاز الكاشير',
          createdAt: nowIso,
        );
        await repo.setSetting(conflictKey, conflict.toJson());

        // تسجيل فاتورة بيع حتى يكون ملخص الحصاد اليومي مؤهلاً للظهور
        await repo.saveTx(Tx(
          type: OpType.revenue,
          amount: 250.0,
          currency: 'YER',
          description: 'مبيعات اختبار وضع الزيارة',
          date: DateTime.now(),
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
        ));

        // التبديل للكاشير ثم الدخول بوضع الزيارة على حساب المدير (لاختبار أن وضع الزيارة يمنع الحل حتى بصلاحية admin)
        await repo.setCurrentUser(cashierId);
        repo.enterVisitMode(ownerUser);
        expect(repo.isVisitMode, isTrue);

        await expectLater(
          () => repo.resolveItemConflictChangeBarcode(
            conflictKey: conflictKey,
            targetItemId: item2Id,
            newBarcode: 'NEW-9901',
          ),
          throwsStateError,
        );
        await expectLater(
          () => repo.resolveItemConflictMergeItems(
            conflictKey: conflictKey,
            keepItemId: item1Id,
          ),
          throwsStateError,
        );
        await expectLater(
          () => repo.resolveItemConflictKeepSeparate(
            conflictKey: conflictKey,
          ),
          throwsStateError,
        );

        expect((await repo.pendingItemConflicts()).length, 1);
        final item2Row = (await db.query('items', where: 'id = ?', whereArgs: [item2Id])).first;
        expect(item2Row['sku'], 'DUP-9901');

        final harvestBefore = await db.query(
          'notifications',
          where: "entity_type = 'daily_harvest'",
        );
        final harvestResult = await DailyHarvestService.checkAndNotify(
          repo,
          force: false,
        );
        expect(harvestResult, isNull);
        final harvestAfter = await db.query(
          'notifications',
          where: "entity_type = 'daily_harvest'",
        );
        expect(harvestAfter.length, harvestBefore.length);

        // الخروج من وضع الزيارة ثم عودة المدير يسمح بحل التعارض بشكل طبيعي
        repo.exitVisitMode();
        await repo.setCurrentUser(ownerId);
        await repo.resolveItemConflictKeepSeparate(conflictKey: conflictKey);
        expect(await repo.pendingItemConflicts(), isEmpty);
      } finally {
        await disposeTestRepo(db, engine, tmp);
      }
    });

    testWidgets('تعطيل أزرار نافذة تعارض الأصناف وظهور تنبيه وضع الزيارة داخل الواجهة', (tester) async {
      late Database db;
      late Repo repo;
      late SyncEngine engine;
      late Directory tmp;
      late String conflictKey;
      ProviderContainer? container;

      await tester.runAsync(() async {
        final opened = await openTestRepo('visit_mode_conflict_dialog_ui');
        db = opened.$1;
        repo = opened.$2;
        engine = opened.$3;
        tmp = opened.$4;
        final ownerId = await seedOwner(repo, name: 'المدير');
        final ownerUser = (await repo.userById(ownerId))!;

        final nowIso = DateTime.now().toIso8601String();
        final wsId = repo.requireWorkspaceId;
        final item1Id = await db.insert('items', {
          'workspace_id': wsId,
          'name': 'صنف واجهة 1',
          'sku': 'UI-DUP-1',
          'sell_price': 50.0,
          'buy_price': 25.0,
          'quantity': 3.0,
          'created_at': nowIso,
          'updated_at': nowIso,
        });
        final item2Id = await db.insert('items', {
          'workspace_id': wsId,
          'name': 'صنف واجهة 2',
          'sku': 'UI-DUP-1',
          'sell_price': 60.0,
          'buy_price': 30.0,
          'quantity': 2.0,
          'created_at': nowIso,
          'updated_at': nowIso,
        });
        conflictKey = 'item_conflict:${item1Id}_$item2Id';
        await repo.setSetting(
          conflictKey,
          OfflineItemConflict(
            key: conflictKey,
            conflictType: 'sku',
            sharedSku: 'UI-DUP-1',
            item1Id: item1Id,
            item1Name: 'صنف واجهة 1',
            item1Creator: 'جهاز 1',
            item2Id: item2Id,
            item2Name: 'صنف واجهة 2',
            item2Creator: 'جهاز 2',
            createdAt: nowIso,
          ).toJson(),
        );
        repo.enterVisitMode(ownerUser);
        container = await warmTestContainer(repo, engine);
      });

      try {
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container!,
            child: MaterialApp(
              theme: AppTheme.light(),
              locale: const Locale('ar'),
              supportedLocales: const [Locale('ar')],
              localizationsDelegates: GlobalMaterialLocalizations.delegates,
              home: Consumer(
                builder: (ctx, ref, _) => Scaffold(
                  body: Center(
                    child: FilledButton(
                      key: const ValueKey('open_conflict_dlg_btn'),
                      onPressed: () => showItemConflictResolutionDialog(
                        ctx,
                        ref,
                        conflictKey: conflictKey,
                      ),
                      child: const Text('فتح'),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await settle(tester);

        await tester.tap(find.byKey(const ValueKey('open_conflict_dlg_btn')));
        await settle(tester);

        expect(
          find.byKey(const ValueKey('item_conflict_visit_mode_banner')),
          findsOneWidget,
        );
        final changeBtn = tester.widget<FilledButton>(
          find.byKey(const ValueKey('conflict_action_change_barcode')),
        );
        final mergeBtn = tester.widget<FilledButton>(
          find.byKey(const ValueKey('conflict_action_merge_items')),
        );
        final separateBtn = tester.widget<OutlinedButton>(
          find.byKey(const ValueKey('conflict_action_keep_separate')),
        );
        final barcodeField = tester.widget<TextField>(
          find.byKey(const ValueKey('conflict_new_barcode_field')),
        );
        expect(changeBtn.onPressed, isNull);
        expect(mergeBtn.onPressed, isNull);
        expect(separateBtn.onPressed, isNull);
        expect(barcodeField.enabled, isFalse);
      } finally {
        CloudControlService.instance.stop();
        engine.stop();
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 120)),
        );
        await tester.pump(const Duration(seconds: 5));
        await tester.runAsync(() async {
          container?.dispose();
          await Future<void>.delayed(const Duration(milliseconds: 50));
          await db.close().timeout(const Duration(seconds: 5), onTimeout: () {});
          if (await tmp.exists()) await tmp.delete(recursive: true);
        });
      }
    });

    testWidgets('تسليم وردية مفتوحة لمشغّل بلا PIN على جهاز عضو إلى مشغّل موثّق دون تعذّر', (tester) async {
      late Database db;
      late Repo repo;
      late SyncEngine engine;
      late Directory tmp;
      late int cashierNoPinId;
      late int cashierWithPinId;
      ProviderContainer? container;

      await tester.runAsync(() async {
        final opened = await openTestRepo('member_unpinned_shift_handover_ui');
        db = opened.$1;
        repo = opened.$2;
        engine = opened.$3;
        tmp = opened.$4;

        await repo.setSetting('phone', '770000003');
        await repo.setSetting('email', 'owner@memberhandover.test');
        await repo.setSetting('businessActivity', 'general');
        final devId = repo.requireDeviceId;
        final seed = (await repo.currentUser())!;

        // إبعاد صف المدير إلى جهاز المالك وتكوين جهاز العضو بمشغّلَين فقط
        await db.update(
          'users',
          {'device_id': 'owner-host-device', 'pin': '9999'},
          where: 'id = ?',
          whereArgs: [seed.id],
        );

        cashierNoPinId = await repo.saveUser(AppUser(
          name: 'موظف عضو بلا رمز',
          role: UserRole.cashier,
          deviceId: devId,
          pin: '',
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
        ));
        cashierWithPinId = await repo.saveUser(AppUser(
          name: 'موظف عضو موثّق',
          role: UserRole.cashier,
          deviceId: devId,
          pin: '2468',
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
        ));

        await db.update('users', {'is_me': 0}, where: 'id = ?', whereArgs: [seed.id]);
        await db.update('users', {'is_me': 1}, where: 'id = ?', whereArgs: [cashierNoPinId]);
        await db.update(
          'devices',
          {'is_owner': 0, 'user_id': cashierNoPinId},
          where: 'id = ?',
          whereArgs: [devId],
        );
        await db.insert(
          'sync_meta',
          {'key': 'workspaceMode', 'value': 'member'},
          conflictAlgorithm: ConflictAlgorithm.replace,
        );

        await repo.setCurrentUser(cashierNoPinId);
        final cashierNoPin = (await repo.userById(cashierNoPinId))!;
        await ShiftService.ensureOpenShift(
          db,
          workspaceId: repo.requireWorkspaceId,
          deviceId: devId,
          user: cashierNoPin,
        );

        expect(await repo.isWorkspaceOwner(), isFalse);
        expect(await repo.hasAdminFallbackPassword(), isFalse);
        expect(
          (await repo.usersForDevice()).any((u) => u.role == UserRole.admin),
          isFalse,
        );

        container = await warmTestContainer(repo, engine);
      });

      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(800, 1600);
      try {
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container!,
            child: MaterialApp(
              theme: AppTheme.light(),
              locale: const Locale('ar'),
              supportedLocales: const [Locale('ar')],
              localizationsDelegates: GlobalMaterialLocalizations.delegates,
              home: const HomeShell(),
            ),
          ),
        );
        await settle(tester);

        await tester.tap(find.byIcon(Icons.menu).first);
        await waitDrawer(tester, open: true);
        await settle(tester);

        await tester.tap(find.byKey(const ValueKey('drawer_user_switch_tap')));
        await settle(tester);

        final switchBtn = find.byKey(ValueKey('switch_close_shift_$cashierWithPinId'));
        await tester.ensureVisible(switchBtn);
        await settle(tester);
        await tester.tap(switchBtn);
        await settle(tester);
        await tester.enterText(find.byType(TextField).last, '2468');
        await tester.tap(find.text('تأكيد'));
        await settle(tester);

        // يتجاوز قفل جهاز العضو ويصل مباشرة لحوار تسليم وإغلاق الوردية
        await waitForFinder(tester, find.text('إغلاق والانتقال الآن'));
        expect(find.text('إغلاق والانتقال الآن'), findsOneWidget);
        await tester.tap(find.text('إغلاق والانتقال الآن'));
        await waitForFinder(
          tester,
          find.byKey(const ValueKey('users_switch_popup_dialog')),
          present: false,
        );
        await settle(tester);

        await tester.runAsync(() async {
          expect((await repo.activeShiftOperatorUser())?.id, cashierWithPinId);
          final prevOpen = await ShiftService.getOpenShift(
            db,
            workspaceId: repo.requireWorkspaceId,
            deviceId: repo.requireDeviceId,
            userId: cashierNoPinId,
          );
          expect(prevOpen, isNull);
        });
      } finally {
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
    });
  });
}
