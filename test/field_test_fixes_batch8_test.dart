// اختبارات الانحدار للدفعة 8 (إصلاحات ميدانية حرجة):
// 1) الإغلاق المزدوج لحوار الدعوة لا يسحب المسار الجذري (لا شاشة سوداء).
// 2) الصفحات الفرعية للإعدادات تفاعلية وتُحدِّث SwitchListTile فوراً دون خروج.
// 3) الأجهزة غير المالكة لا تبث أي عملية EntityKind.user عند تغيير اسم الجهاز أو حفظ مستخدم.
// 4) اعتماد المخزون الحالي كخط أساس يحافظ على items.quantity حرفياً ويُصفّر الفروقات.
// 5) شاشة صحة البيانات لا تحتوي على زر «التراجع الفوري إلى الوضع المتوافق القديم».

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/diagnostic_logger.dart';
import 'package:nexora_app/core/l10n.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/data/providers.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/sync/cloud_join.dart';
import 'package:nexora_app/data/sync/ledger_protocol_sync.dart';
import 'package:nexora_app/data/sync/operation.dart';
import 'package:nexora_app/ui/cloud_sync_section.dart';
import 'package:nexora_app/ui/data_health_screen.dart';
import 'package:nexora_app/ui/settings_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory tmp;
  late Database db;
  late Repo repo;
  const wsId = 'WS-BATCH8';

  Future<void> openFreshDb() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    DiagnosticLogger.instance.clearForTest();
    DiagnosticLogger.instance.debugSink = (_) {};
    tmp = await Directory.systemTemp.createTemp('nexora_batch8_');
    db = await databaseFactory.openDatabase(
      '${tmp.path}/app.db',
      options: OpenDatabaseOptions(
        onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON'),
      ),
    );
    await AppDatabase.createSchema(db);
    repo = Repo(databaseProvider: () async => db);
    await repo.initSyncInfra();
    await db.delete('workspaces');
    final now = DateTime.now().toIso8601String();
    await db.insert('workspaces', {
      'id': wsId,
      'name': 'منشأة اختبار الدفعة 8',
      'created_at': now,
      'updated_at': now,
    });
    await repo.setSetting('sync.workspaceId', wsId);
    await repo.setSetting('workspaceMode', 'standalone');
    await repo.setSetting('businessActivity', 'تجارة عامة');
    await repo.setSetting('warnLowStock', '0');
  }

  Future<void> closeFreshDb() async {
    if (db.isOpen) await db.close();
    if (tmp.existsSync()) await tmp.delete(recursive: true);
  }

  testWidgets(
    'Fix 1: الإغلاق المزدوج لحوار الدعوة لا يسحب المسار الجذري (Home)',
    (tester) async {
      await tester.runAsync(openFreshDb);
      try {
        final container = ProviderContainer(
          overrides: [
            repoProvider.overrideWithValue(repo),
          ],
        );
        addTearDown(container.dispose);

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              home: Scaffold(
                body: Builder(
                  builder: (ctx) => Center(
                    child: ElevatedButton(
                      onPressed: () {
                        showDialog<void>(
                          context: ctx,
                          builder: (_) => buildCloudInviteDialogForTest(
                            CloudInviteInfo(
                              backendUrl: 'https://example.invalid',
                              workspaceId: wsId,
                              token: 'tok-test',
                              cloudCode: 'CODE123',
                              pin: '123456',
                              expiresAt: DateTime.now().add(
                                const Duration(minutes: 15),
                              ),
                            ),
                          ),
                        );
                      },
                      child: const Text('HOME_ROOT_SAFE'),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('HOME_ROOT_SAFE'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(find.text('إضافة جهاز جديد'), findsOneWidget);

        // محاكاة إغلاق مزدوج متزامن (مثل استطلاع الحوار + HomeShell معاً)
        dismissActiveCloudInviteDialog();
        dismissActiveCloudInviteDialog();
        await tester.pumpAndSettle();

        expect(find.text('إضافة جهاز جديد'), findsNothing);
        expect(find.text('HOME_ROOT_SAFE'), findsOneWidget);
      } finally {
        await tester.runAsync(closeFreshDb);
      }
    },
  );

  testWidgets(
    'Fix 2: تفعيل SwitchListTile داخل قسم فرعي بالإعدادات ينعكس فوراً دون خروج',
    (tester) async {
      await tester.runAsync(openFreshDb);
      try {
        final container = ProviderContainer(
          overrides: [
            repoProvider.overrideWithValue(repo),
            workspaceModeProvider.overrideWith((ref) async => 'standalone'),
            isOwnerProvider.overrideWith((ref) async => true),
            isVisitModeProvider.overrideWithValue(false),
            currentUserProvider.overrideWith((ref) async => null),
            ownDeviceNameProvider.overrideWith((ref) async => 'جهاز الاختبار'),
          ],
        );
        addTearDown(container.dispose);

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: const MaterialApp(
              locale: Locale('ar'),
              supportedLocales: [Locale('ar'), Locale('en')],
              localizationsDelegates: [
                AppLocalizations.delegate,
                GlobalMaterialLocalizations.delegate,
                GlobalWidgetsLocalizations.delegate,
                GlobalCupertinoLocalizations.delegate,
              ],
              home: Directionality(
                textDirection: TextDirection.rtl,
                child: Scaffold(body: SettingsScreen()),
              ),
            ),
          ),
        );

        for (var i = 0; i < 20; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 40)),
          );
          await tester.pump(const Duration(milliseconds: 60));
          if (find.text('الفواتير والبيع').evaluate().isNotEmpty) break;
        }

        expect(find.text('الفواتير والبيع'), findsOneWidget);
        await tester.tap(find.text('الفواتير والبيع'));
        for (var i = 0; i < 20; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 40)),
          );
          await tester.pump(const Duration(milliseconds: 60));
          if (find.text('تنبيه انخفاض المخزون').evaluate().isNotEmpty) break;
        }

        final tileFinder = find.widgetWithText(
          SwitchListTile,
          'تنبيه انخفاض المخزون',
        );
        if (tileFinder.evaluate().isEmpty) {
          await tester.scrollUntilVisible(
            tileFinder,
            200,
            scrollable: find.byType(Scrollable).last,
          );
          await tester.pumpAndSettle();
        }
        await tester.ensureVisible(tileFinder);
        await tester.pumpAndSettle();

        expect(tester.widget<SwitchListTile>(tileFinder).value, isFalse);

        await tester.tap(tileFinder);
        for (var i = 0; i < 20; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 40)),
          );
          await tester.pump(const Duration(milliseconds: 60));
          if (tester.widget<SwitchListTile>(tileFinder).value) break;
        }

        expect(
          tester.widget<SwitchListTile>(tileFinder).value,
          isTrue,
          reason: 'يجب أن يتحول الزر فوراً إلى true دون خروج من الصفحة الفرعية',
        );
        // تصريف مؤقتات مهلة المزوّدات (إن وُجدت) قبل إنهاء الاختبار.
        await tester.pump(const Duration(seconds: 12));
      } finally {
        await tester.runAsync(closeFreshDb);
      }
    },
  );

  test(
    'Fix 3: الجهاز غير المالك لا يبث أي عملية EntityKind.user عند تغيير الاسم أو حفظ مستخدم',
    () async {
      await openFreshDb();
      try {
        final now = DateTime.now().toIso8601String();
        final myDevId = repo.requireDeviceId;
        await db.insert('users', {
          'id': 501,
          'name': 'عضو تجريبي',
          'email': 'member@test.local',
          'role': UserRole.cashier.code,
          'permissions': '',
          'active': 1,
          'is_me': 1,
          'created_at': now,
          'updated_at': now,
        });
        await db.update(
          'devices',
          {'is_owner': 0, 'user_id': 501},
          where: 'id = ?',
          whereArgs: [myDevId],
        );
        await db.insert(
          'sync_meta',
          {'key': 'workspaceMode', 'value': 'member'},
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
        await repo.setSetting('workspaceMode', 'member');
        expect(await repo.isWorkspaceOwner(), isFalse);

        await db.delete('operations');
        await repo.renameSelfDevice('هاتف محمد');

        final devRow = await db.query(
          'devices',
          where: 'id = ?',
          whereArgs: [myDevId],
          limit: 1,
        );
        expect(devRow.single['name'], equals('هاتف محمد'));

        final userOpsAfterRename = await db.query(
          'operations',
          where: "entity_type = ?",
          whereArgs: [EntityKind.user.name],
        );
        expect(
          userOpsAfterRename,
          isEmpty,
          reason: 'الجهاز غير المالك يجب ألا يبث EntityKind.user عند إعادة التسمية',
        );

        await expectLater(
          repo.saveUser(
            AppUser(
              id: 501,
              name: 'عضو محدّث محلياً',
              email: 'member@test.local',
              role: UserRole.cashier,
              active: true,
              createdAt: DateTime.now(),
              updatedAt: DateTime.now(),
            ),
          ),
          throwsA(isA<StateError>()),
        );
        final userOpsAfterSave = await db.query(
          'operations',
          where: "entity_type = ?",
          whereArgs: [EntityKind.user.name],
        );
        expect(
          userOpsAfterSave,
          isEmpty,
          reason: 'الجهاز غير المالك يجب ألا يبث EntityKind.user عبر saveUser',
        );
      } finally {
        await closeFreshDb();
      }
    },
  );

  test(
    'Fix 4: baselineCurrentInventoryAsTruth يحفظ items.quantity حرفياً ويُصفّر الفروقات',
    () async {
      await openFreshDb();
      try {
        final oldIso =
            DateTime.now().subtract(const Duration(days: 5)).toIso8601String();
        final itemId = await db.insert('items', {
          'workspace_id': wsId,
          'name': 'صنف فعلي مطابق',
          'unit': 'حبة',
          'quantity': 6.0,
          'buy_price': 100.0,
          'sell_price': 150.0,
          'currency': 'YER',
          'created_at': oldIso,
          'updated_at': oldIso,
        });
        await db.insert('stock_moves', {
          'workspace_id': wsId,
          'item_id': itemId,
          'kind': 'opening',
          'quantity': 8.0,
          'unit_price': 100.0,
          'unit_cost': 100.0,
          'wac_after': 100.0,
          'qty_after': 8.0,
          'move_uid': 'legacy-opening-8',
          'notes': 'رصيد قديم خاطئ',
          'date': oldIso,
          'created_at': oldIso,
        });

        final before = await repo.previewInventoryReconciliation();
        expect(before, hasLength(1));
        expect(before.single.currentQty, equals(6.0));
        expect(before.single.proposedQty, equals(8.0));

        var snapshotCalled = false;
        final fixedCount = await repo.baselineCurrentInventoryAsTruth(
          createSafetySnapshot: true,
          onBeforeApply: () async {
            snapshotCalled = true;
          },
        );

        expect(snapshotCalled, isTrue);
        expect(fixedCount, equals(1));

        final itemAfter = await db.query(
          'items',
          columns: const ['quantity'],
          where: 'id = ?',
          whereArgs: [itemId],
          limit: 1,
        );
        expect(
          (itemAfter.single['quantity'] as num).toDouble(),
          equals(6.0),
          reason: 'يجب ألا تتغيّر items.quantity مطلقاً عند اعتماد خط الأساس',
        );

        final after = await repo.previewInventoryReconciliation();
        expect(
          after,
          isEmpty,
          reason: 'يجب أن تصبح معاينة الفروقات صفر صنف بعد اعتماد خط الأساس',
        );
      } finally {
        await closeFreshDb();
      }
    },
  );

  testWidgets(
    'Fix 5: شاشة صحة البيانات لا تعرض زر التراجع الفوري إلى الوضع المتوافق القديم',
    (tester) async {
      await tester.runAsync(openFreshDb);
      try {
        await tester.runAsync(() async {
          final nowIso = DateTime.now().toIso8601String();
          await db.insert(
            'devices',
            {
              'id': repo.requireDeviceId,
              'workspace_id': wsId,
              'name': 'جهاز المالك',
              'platform': 'android',
              'app_version': '3.99.22+437',
              'last_seen_at': nowIso,
              'is_paired': 1,
              'is_owner': 1,
              'created_at': nowIso,
              'updated_at': nowIso,
            },
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
          await setLocalWorkspaceLedgerProtocol(
            db,
            workspaceId: wsId,
            mode: kLedgerProtocolModeV2Immutable,
          );
          await setLocalWorkspaceLedgerProtocol(
            db,
            workspaceId: repo.requireWorkspaceId,
            mode: kLedgerProtocolModeV2Immutable,
          );
        });

        final container = ProviderContainer(
          overrides: [
            repoProvider.overrideWithValue(repo),
            workspaceModeProvider.overrideWith((ref) async => 'host'),
            isOwnerProvider.overrideWith((ref) async => true),
            isVisitModeProvider.overrideWithValue(false),
          ],
        );
        addTearDown(container.dispose);

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: const MaterialApp(
              home: Directionality(
                textDirection: TextDirection.rtl,
                child: DataHealthScreen(),
              ),
            ),
          ),
        );

        for (var i = 0; i < 80; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 40)),
          );
          await tester.pump();
          final hasSpinner =
              find.byType(CircularProgressIndicator).evaluate().isNotEmpty;
          if (!hasSpinner &&
              find.byType(Scrollable).evaluate().isNotEmpty) {
            break;
          }
        }
        await tester.pump(const Duration(milliseconds: 250));
        await tester.pump(const Duration(milliseconds: 250));

        final badgeFinder = find.text('البروتوكول الموحّد المعتمد');
        if (badgeFinder.evaluate().isEmpty &&
            find.byType(Scrollable).evaluate().isNotEmpty) {
          await tester.scrollUntilVisible(
            badgeFinder,
            200,
            scrollable: find.byType(Scrollable).first,
          );
          await tester.pumpAndSettle();
        }

        expect(
          find.text('التراجع الفوري إلى الوضع المتوافق القديم'),
          findsNothing,
        );
        expect(badgeFinder, findsWidgets);
      } finally {
        await tester.runAsync(closeFreshDb);
      }
    },
  );
}
