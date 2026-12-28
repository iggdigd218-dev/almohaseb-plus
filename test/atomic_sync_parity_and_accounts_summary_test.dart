import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:nexora_app/core/cloud_config.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/sfx.dart';
import 'package:nexora_app/core/diagnostic_logger.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/core/theme.dart';
import 'package:nexora_app/data/providers.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/services/inventory_health_repair_service.dart';
import 'package:nexora_app/data/sync/apply_remote.dart';
import 'package:nexora_app/data/sync/cloud_control_service.dart';
import 'package:nexora_app/data/sync/cloud_join.dart';
import 'package:nexora_app/data/sync/conflict_resolver.dart';
import 'package:nexora_app/data/sync/operation.dart';
import 'package:nexora_app/data/sync/snapshot_apply.dart';
import 'package:nexora_app/data/sync/subscription_guard.dart';
import 'package:nexora_app/data/sync/sync_engine.dart';
import 'package:nexora_app/ui/accounts_screen.dart';
import 'package:nexora_app/ui/warehouses_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  debugDefaultBackendUrlOverride = '';
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  setUpAll(() async {
    await initializeDateFormatting('ar');
    await initializeDateFormatting('en');
    Sfx.setMuted(true);
    await (FontLoader('AppNaskh')
          ..addFont(rootBundle.load('assets/fonts/NotoNaskhArabic-Regular.ttf'))
          ..addFont(rootBundle.load('assets/fonts/NotoNaskhArabic-Bold.ttf')))
        .load();
  });

  Future<({Directory dir, Database db, Repo repo, SyncEngine engine})> openEnv(
    String prefix, {
    String wsId = 'WS-ATOMIC-01',
    String deviceId = 'DEV-OWNER',
  }) async {
    final dir = await Directory.systemTemp.createTemp('nexora_atomic_$prefix');
    final db = await databaseFactory.openDatabase(
      '${dir.path}/app.db',
      options: OpenDatabaseOptions(
        onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON'),
      ),
    );
    await AppDatabase.createSchema(db);
    await AppDatabase.ensureLatestColumns(db);
    final repo = Repo(databaseProvider: () async => db);
    await repo.setSetting('sync.deviceId', deviceId);
    await repo.setSetting('sync.workspaceId', wsId);
    await db.insert(
      'sync_meta',
      {'key': 'workspaceId', 'value': wsId},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await db.insert(
      'sync_meta',
      {'key': 'workspaceMode', 'value': 'host'},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await db.insert(
      'sync_meta',
      {'key': 'ownerDeviceId', 'value': deviceId},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await repo.initSyncInfra();
    final now = DateTime.now().toIso8601String();
    await db.insert(
      'workspaces',
      {
        'id': wsId,
        'name': 'منشأة التدقيق الذري',
        'owner_email': 'owner@atomic.test',
        'created_at': now,
        'updated_at': now,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await repo.bindWorkspaceId(wsId);
    await db.insert(
      'warehouses',
      {
        'id': 1,
        'workspace_id': wsId,
        'name': 'المخزن الرئيسي',
        'code': 'MAIN',
        'is_default': 1,
        'active': 1,
        'created_at': now,
        'updated_at': now,
        'deleted_at': '',
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    final engine = SyncEngine(repo: repo, dbProvider: () async => db);
    return (dir: dir, db: db, repo: repo, engine: engine);
  }

  Future<void> closeEnv(
    ({Directory dir, Database db, Repo repo, SyncEngine engine}) env,
  ) async {
    env.engine.stop();
    if (env.db.isOpen) {
      await env.db.close().timeout(const Duration(seconds: 5), onTimeout: () {});
    }
    if (env.dir.existsSync()) await env.dir.delete(recursive: true);
  }

  Future<void> disposeWidgetEnv(
    WidgetTester tester, {
    ({Directory dir, Database db, Repo repo, SyncEngine engine})? env,
    ProviderContainer? container,
  }) async {
    CloudControlService.instance.stop();
    env?.engine.stop();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pump(const Duration(seconds: 15));
    await tester.runAsync(() async {
      container?.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 40));
      if (env != null) {
        await closeEnv(env);
      }
    });
  }

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    DiagnosticLogger.instance.clearForTest();
    DiagnosticLogger.instance.debugSink = (_) {};
  });

  tearDown(() {
    DiagnosticLogger.instance.debugSink = null;
  });

  test(
    'buildWorkspaceSnapshot + SnapshotApply يحفظان القوالب والتذكيرات والصلاحيات وتقييم WAC بدقة',
    () async {
      const wsId = 'WS-PARITY-01';
      final src = await openEnv('src_', wsId: wsId, deviceId: 'DEV-SRC');
      final dst = await openEnv('dst_', wsId: wsId, deviceId: 'DEV-DST');
      try {
        final now = DateTime.now().toIso8601String();
        await src.db.insert('accounts', {
          'id': 101,
          'workspace_id': wsId,
          'name': 'عميل التذكير',
          'kind': 'customer',
          'currency': 'YER',
          'created_at': now,
          'updated_at': now,
          'deleted_at': '',
        });
        await src.db.insert('items', {
          'id': 201,
          'workspace_id': wsId,
          'name': 'صنف تقييم خاص',
          'unit': 'حبة',
          'buy_price': 100.0,
          'sell_price': 150.0,
          'quantity': 10.0,
          'currency': 'YER',
          'created_at': now,
          'updated_at': now,
          'deleted_at': '',
        });
        await src.db.insert('templates', {
          'id': 301,
          'name': 'قالب تذكير ودّي',
          'body': 'مرحباً {name}، الرصيد {balance}',
          'created_at': now,
        });
        await src.db.insert('reminders', {
          'id': 401,
          'workspace_id': wsId,
          'account_id': 101,
          'title': 'متابعة تحصيل',
          'note': 'اتصال مساءً',
          'due_at': now,
          'status': 'pending',
          'created_at': now,
          'updated_at': now,
          'deleted_at': '',
        });
        await src.db.insert(
          'user_permissions',
          {
            'user_email': 'cashier@atomic.test',
            'store_id': wsId,
            'role': 'cashier',
            'can_discount': 1,
            'can_delete_tx': 0,
            'can_view_reports': 1,
            'can_manage_items': 0,
            'is_active': 1,
            'updated_at': 1765000000000,
          },
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
        await src.db.insert(
          'item_valuations',
          {
            'workspace_id': wsId,
            'item_id': 201,
            'currency': 'YER',
            'wac_cost': 127.5,
            'valuation_qty': 10.0,
            'total_value': 1275.0,
            'updated_at': now,
          },
          conflictAlgorithm: ConflictAlgorithm.replace,
        );

        final snap = await CloudJoin.buildWorkspaceSnapshot(src.repo);
        expect(snap['templates'], isA<List>());
        expect((snap['templates'] as List).length, 1);
        expect((snap['reminders'] as List).length, 1);
        expect((snap['user_permissions'] as List).length, 1);
        expect((snap['item_valuations'] as List).length, 1);

        // بذور محلية قديمة على الهدف يجب أن تُستبدل بنظافة من اللقطة
        await dst.db.insert('templates', {
          'id': 999,
          'name': 'قالب قديم يجب مسحه',
          'body': 'old',
          'created_at': now,
        });

        await SnapshotApply.applySnapshot(
          () async => dst.db,
          'DEV-DST',
          snap,
          mode: SnapshotApplyMode.memberJoin,
        );

        final dstTemplates = await dst.db.query('templates');
        expect(dstTemplates.map((r) => r['id']), equals([301]));

        final dstReminders = await dst.db.query('reminders');
        expect(dstReminders.length, 1);
        expect(dstReminders.first['title'], 'متابعة تحصيل');
        expect(dstReminders.first['account_id'], 101);

        final dstPerms = await dst.db.query(
          'user_permissions',
          where: 'user_email = ?',
          whereArgs: ['cashier@atomic.test'],
        );
        expect(dstPerms.length, 1);
        expect(dstPerms.first['can_discount'], 1);

        final dstVal = await dst.db.query(
          'item_valuations',
          where: 'item_id = 201',
        );
        expect(dstVal.length, 1);
        expect((dstVal.first['wac_cost'] as num).toDouble(), closeTo(127.5, 0.01));
        expect((dstVal.first['total_value'] as num).toDouble(), closeTo(1275.0, 0.01));
      } finally {
        await closeEnv(src);
        await closeEnv(dst);
      }
    },
  );

  test(
    'baselineCurrentInventoryAsTruth و executeRepair يسجلان عمليات مزامنة وتُطبَّق على القرين بدقة',
    () async {
      const wsId = 'WS-REPAIR-SYNC';
      final owner = await openEnv('own_', wsId: wsId, deviceId: 'DEV-OWNER');
      final peer = await openEnv('peer_', wsId: wsId, deviceId: 'DEV-PEER');
      try {
        await peer.db.insert(
          'sync_meta',
          {'key': 'ownerDeviceId', 'value': 'DEV-OWNER'},
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
        const oldIso = '2026-01-01T10:00:00.000Z';
        const laterIso = '2026-01-02T10:00:00.000Z';

        Future<void> seedBoth(Database d) async {
          await d.insert('items', {
            'id': 501,
            'workspace_id': wsId,
            'name': 'صنف خط أساس',
            'unit': 'حبة',
            'quantity': 6.0,
            'buy_price': 50.0,
            'sell_price': 90.0,
            'currency': 'YER',
            'created_at': oldIso,
            'updated_at': oldIso,
            'deleted_at': '',
          });
          await d.insert('warehouse_stocks', {
            'workspace_id': wsId,
            'warehouse_id': 1,
            'item_id': 501,
            'quantity': 6.0,
            'updated_at': oldIso,
          });
          await d.insert('stock_moves', {
            'id': 7001,
            'workspace_id': wsId,
            'item_id': 501,
            'warehouse_id': 1,
            'kind': 'opening',
            'quantity': 8.0,
            'unit_price': 50.0,
            'unit_cost': 50.0,
            'wac_after': 50.0,
            'qty_after': 8.0,
            'move_uid': 'open_1',
            'notes': 'رصيد قديم مختلف',
            'date': oldIso,
            'created_at': oldIso,
            'deleted_at': '',
          });
          await d.insert('items', {
            'id': 502,
            'workspace_id': wsId,
            'name': 'صنف افتتاح مكرر',
            'unit': 'حبة',
            'quantity': 4.0,
            'buy_price': 20.0,
            'sell_price': 35.0,
            'currency': 'YER',
            'created_at': oldIso,
            'updated_at': oldIso,
            'deleted_at': '',
          });
          await d.insert('warehouse_stocks', {
            'workspace_id': wsId,
            'warehouse_id': 1,
            'item_id': 502,
            'quantity': 4.0,
            'updated_at': oldIso,
          });
          await d.insert('stock_moves', {
            'id': 7002,
            'workspace_id': wsId,
            'item_id': 502,
            'warehouse_id': null,
            'kind': 'opening',
            'quantity': 4.0,
            'move_uid': 'opening_init_${wsId}_502',
            'notes': 'رصيد افتتاحي عند إنشاء الصنف',
            'date': oldIso,
            'created_at': oldIso,
            'deleted_at': '',
          });
          await d.insert('stock_moves', {
            'id': 7003,
            'workspace_id': wsId,
            'item_id': 502,
            'warehouse_id': 1,
            'kind': 'opening',
            'quantity': 4.0,
            'move_uid': 'opening_backfill_${wsId}_502',
            'notes': 'تأسيس قيد رصيد افتتاحي من الرصيد الحالي (بدون تغيير الأرصدة)',
            'date': laterIso,
            'created_at': laterIso,
            'deleted_at': '',
          });
          await d.insert('items', {
            'id': 503,
            'workspace_id': wsId,
            'name': 'صنف بحركة يتيمة بلا مخزن',
            'unit': 'حبة',
            'quantity': 3.0,
            'buy_price': 15.0,
            'sell_price': 25.0,
            'currency': 'YER',
            'created_at': oldIso,
            'updated_at': oldIso,
            'deleted_at': '',
          });
          await d.insert('warehouse_stocks', {
            'workspace_id': wsId,
            'warehouse_id': 1,
            'item_id': 503,
            'quantity': 3.0,
            'updated_at': oldIso,
          });
          await d.insert('stock_moves', {
            'id': 7004,
            'workspace_id': wsId,
            'item_id': 503,
            'warehouse_id': null,
            'kind': 'purchase',
            'quantity': 3.0,
            'unit_price': 15.0,
            'move_uid': 'orphan_purchase_${wsId}_503',
            'notes': 'شراء بلا تحديد مخزن',
            'date': laterIso,
            'created_at': laterIso,
            'deleted_at': '',
          });
        }

        await seedBoth(owner.db);
        await seedBoth(peer.db);

        // تعديل رصيد صنف 501 على القرين مؤقتاً إلى 8 للتحقق من أن خط الأساس يوحده إلى 6
        await peer.db.update('items', {'quantity': 8.0}, where: 'id = 501');
        await peer.db.update(
          'warehouse_stocks',
          {'quantity': 8.0},
          where: 'item_id = 501',
        );

        final baselined = await owner.repo.baselineCurrentInventoryAsTruth(
          createSafetySnapshot: false,
          onBeforeApply: () async {},
        );
        expect(baselined, greaterThanOrEqualTo(1));

        final repairRes = await InventoryHealthRepairService.executeRepair(
          owner.repo,
          ownerConfirmed: true,
          onBeforeApply: () async {},
        );
        expect(repairRes.softDeletedDuplicateOpenings, 1);
        expect(repairRes.assignedWarehouseMoves, greaterThanOrEqualTo(1));

        final opRows = await owner.db.query('operations', orderBy: 'timestamp ASC');
        expect(opRows, isNotEmpty);

        final resolver = ConflictResolver();
        for (final r in opRows) {
          final op = SyncOperation.fromMap(r);
          await peer.db.transaction(
            (txn) => peer.repo.applyRemoteOperation(txn, op, resolver),
          );
        }

        // القرين توحّد رصيده على صنف 501 إلى 6.0، واحتفظ برصيد 4.0 لصنف 502 دون خصم عند حذف المكرر
        final peerItem501 =
            await peer.db.query('items', where: 'id = 501', limit: 1);
        expect((peerItem501.first['quantity'] as num).toDouble(), closeTo(6.0, 0.01));

        final peerItem502 =
            await peer.db.query('items', where: 'id = 502', limit: 1);
        expect((peerItem502.first['quantity'] as num).toDouble(), closeTo(4.0, 0.01));

        final peerDupMove =
            await peer.db.query('stock_moves', where: 'id = 7002', limit: 1);
        expect('${peerDupMove.first['deleted_at'] ?? ''}'.trim(), isNotEmpty);

        final peerOrphanMove =
            await peer.db.query('stock_moves', where: 'id = 7004', limit: 1);
        expect((peerOrphanMove.first['warehouse_id'] as num?)?.toInt(), 1);
      } finally {
        await closeEnv(owner);
        await closeEnv(peer);
      }
    },
  );

  testWidgets(
    'بطاقة إجمالي لك وعليك في شاشة الحسابات تتحدث تلقائياً حسب التصنيف المحدد',
    (tester) async {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(412, 900);
      addTearDown(tester.view.reset);

      ({Directory dir, Database db, Repo repo, SyncEngine engine})? env;
      ProviderContainer? container;
      try {
        await tester.runAsync(() async {
          final opened = await openEnv('ui_', wsId: 'WS-UI-ACC', deviceId: 'DEV-UI');
          env = opened;
          final now = DateTime.now().toIso8601String();
          // عميل عليه 1000
          await opened.db.insert('accounts', {
            'id': 1,
            'workspace_id': 'WS-UI-ACC',
            'name': 'عميل مدين',
            'kind': 'customer',
            'opening_balance': 1000.0,
            'currency': 'YER',
            'category': 'vip',
            'created_at': now,
            'updated_at': now,
            'deleted_at': '',
          });
          // مورد له 400
          await opened.db.insert('accounts', {
            'id': 2,
            'workspace_id': 'WS-UI-ACC',
            'name': 'مورد دائن',
            'kind': 'supplier',
            'opening_balance': -400.0,
            'currency': 'YER',
            'created_at': now,
            'updated_at': now,
            'deleted_at': '',
          });
          await opened.repo.addAccountCategory('vip');

          container = ProviderContainer(
            overrides: [
              repoProvider.overrideWithValue(opened.repo),
              syncEngineProvider.overrideWithValue(opened.engine),
              subscriptionProvider.overrideWith((ref) async => SubscriptionState.none),
            ],
          );
          Future<void> warm(Future<Object?> f) async {
            try {
              await f.timeout(const Duration(seconds: 5));
            } catch (_) {}
          }
          await Future.wait([
            warm(container!.read(currenciesProvider.future)),
            warm(container!.read(accountsProvider.future)),
            warm(container!.read(allAccountsProvider.future)),
            warm(container!.read(accountTxCountsProvider.future)),
            warm(container!.read(accountLatestTxDatesProvider.future)),
            warm(container!.read(summaryProvider.future)),
            warm(container!.read(settingsProvider.future)),
            warm(container!.read(currentUserProvider.future)),
            warm(container!.read(isOwnerProvider.future)),
            warm(container!.read(effectivePermissionsProvider.future)),
            warm(container!.read(canManageGroupProvider.future)),
          ]);
        });

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container!,
            child: MaterialApp(
              locale: const Locale('ar'),
              supportedLocales: const [Locale('ar'), Locale('en')],
              localizationsDelegates: const [
                GlobalMaterialLocalizations.delegate,
                GlobalWidgetsLocalizations.delegate,
                GlobalCupertinoLocalizations.delegate,
              ],
              theme: AppTheme.light(),
              home: const Directionality(
                textDirection: TextDirection.rtl,
                child: Scaffold(body: AccountsScreen()),
              ),
            ),
          ),
        );
        for (var i = 0; i < 4; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump(const Duration(milliseconds: 80));
        }

        final cardFinder = find.byKey(const ValueKey('accounts_category_summary_card'));
        expect(cardFinder, findsOneWidget);
        // الصف العلوي ("إجمالي: الكل" وعدد الحسابات) محذوف بالكامل
        expect(
          find.descendant(of: cardFinder, matching: find.textContaining('إجمالي:')),
          findsNothing,
        );
        expect(
          find.descendant(of: cardFinder, matching: find.text('لك')),
          findsAtLeastNWidgets(2), // عنوان الخانة + وسم الصافي لأن الصافي موجب
        );
        expect(
          find.descendant(of: cardFinder, matching: find.text('عليك')),
          findsOneWidget,
        );
        expect(
          find.descendant(of: cardFinder, matching: find.text('الصافي')),
          findsOneWidget,
        );
        expect(
          find.descendant(of: cardFinder, matching: find.textContaining('1,000')),
          findsOneWidget,
        );
        expect(
          find.descendant(of: cardFinder, matching: find.textContaining('400')),
          findsOneWidget,
        );
        expect(
          find.descendant(of: cardFinder, matching: find.textContaining('600')),
          findsOneWidget,
        );

        // التبديل إلى شريحة "مورد" يحدث البطاقة لإجمالي الموردين فقط (لك 0، عليك 400، الصافي 400 عليك)
        await tester.tap(find.text('مورد').first);
        for (var i = 0; i < 3; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 40)),
          );
          await tester.pump(const Duration(milliseconds: 80));
        }
        expect(
          find.descendant(of: cardFinder, matching: find.text('الصافي')),
          findsOneWidget,
        );
        expect(
          find.descendant(of: cardFinder, matching: find.textContaining('1,000')),
          findsNothing,
        );
        expect(
          find.descendant(of: cardFinder, matching: find.textContaining('400')),
          findsNWidgets(2), // عليك 400 + الصافي 400
        );
        expect(
          find.descendant(of: cardFinder, matching: find.text('عليك')),
          findsNWidgets(2), // عنوان الخانة + وسم الصافي السالب
        );
      } finally {
        await disposeWidgetEnv(tester, env: env, container: container);
      }
    },
  );

  test(
    'حماية وضع المخزن الواحد: البيع فوق انحراف مخزني سالب + consolidateLegacyMainWarehouse + reconcile/baseline',
    () async {
      final env = await openEnv('single_wh_guard_', wsId: 'WS-SWH-01', deviceId: 'DEV-SWH');
      try {
        final now = DateTime.now();
        final nowIso = now.toIso8601String();
        // الإبقاء على مخزن رئيسي واحد فقط في المنشأة وفقدان وسم is_default = 0
        final whId = (await AppDatabase.consolidateLegacyMainWarehouse(
          env.db,
          workspaceId: 'WS-SWH-01',
          allowCreateCanonical: true,
        ))!;
        await env.db.delete(
          'warehouses',
          where: 'workspace_id = ? AND id != ?',
          whereArgs: ['WS-SWH-01', whId],
        );
        await env.db.update(
          'warehouses',
          {'is_default': 0},
          where: 'id = ? AND workspace_id = ?',
          whereArgs: [whId, 'WS-SWH-01'],
        );
        await env.db.insert('items', {
          'id': 801,
          'workspace_id': 'WS-SWH-01',
          'name': 'توصيلات LT 2a',
          'unit': 'حبة',
          'buy_price': 300.0,
          'sell_price': 500.0,
          'quantity': 3.0,
          'currency': 'YER',
          'created_at': nowIso,
          'updated_at': nowIso,
          'deleted_at': '',
          'is_deleted': 0,
        });
        await env.db.insert('items', {
          'id': 802,
          'workspace_id': 'WS-SWH-01',
          'name': 'صنف صفري بلا صف مخزني',
          'unit': 'حبة',
          'buy_price': 100.0,
          'sell_price': 150.0,
          'quantity': 0.0,
          'currency': 'YER',
          'created_at': nowIso,
          'updated_at': nowIso,
          'deleted_at': '',
          'is_deleted': 0,
        });
        await env.db.insert('warehouse_stocks', {
          'id': 9101,
          'workspace_id': 'WS-SWH-01',
          'warehouse_id': whId,
          'item_id': 801,
          'quantity': -6.0,
          'min_quantity': 0.0,
          'updated_at': nowIso,
        });

        // 1) عند البيع (حركة sale بمقدار 1) في وضع المخزن الواحد مع انحراف (-6 مقابل +3)، يجب أن يصبح الرصيد +2 لا -7!
        await env.repo.addStockMove(
          StockMove(
            itemId: 801,
            warehouseId: whId,
            kind: StockKind.sale,
            quantity: 1.0,
            unitPrice: 500.0,
            date: now,
            createdAt: now,
          ),
        );
        final itemAfterSale =
            await env.db.query('items', where: 'id = 801', limit: 1);
        final wsAfterSale = await env.db.query(
          'warehouse_stocks',
          where: 'warehouse_id = ? AND item_id = 801', whereArgs: [whId],
          limit: 1,
        );
        expect((itemAfterSale.first['quantity'] as num).toDouble(), closeTo(2.0, 0.001));
        expect((wsAfterSale.first['quantity'] as num).toDouble(), closeTo(2.0, 0.001));

        // 2) محاكاة انحراف جديد (-8 في warehouse_stocks مقابل 2 في items) وإصلاحه عبر baseline + alignSingleWarehouseMirrorFromItems
        await env.db.update(
          'warehouse_stocks',
          {'quantity': -8.0},
          where: 'warehouse_id = ? AND item_id = 801', whereArgs: [whId],
        );
        final aligned = await env.repo.alignSingleWarehouseMirrorFromItems(emitSync: false);
        expect(aligned, greaterThanOrEqualTo(2)); // 801 repaired (-8->2) + 802 backfilled (0)

        final wsFixed = await env.db.query(
          'warehouse_stocks',
          where: 'warehouse_id = ? AND item_id = 801', whereArgs: [whId],
          limit: 1,
        );
        expect((wsFixed.first['quantity'] as num).toDouble(), closeTo(2.0, 0.001));
        final wsBackfilled = await env.db.query(
          'warehouse_stocks',
          where: 'warehouse_id = ? AND item_id = 802', whereArgs: [whId],
          limit: 1,
        );
        expect(wsBackfilled, isNotEmpty);

        // 3) verify consolidateLegacyMainWarehouse restores is_default = 1
        await env.db.update('warehouses', {'is_default': 0}, where: 'id = ?', whereArgs: [whId]);
        await AppDatabase.consolidateLegacyMainWarehouse(
          env.db,
          workspaceId: 'WS-SWH-01',
          allowCreateCanonical: false,
        );
        final mainWhAfter = await env.db.query('warehouses', where: 'id = ?', whereArgs: [whId], limit: 1);
        expect((mainWhAfter.first['is_default'] as num?)?.toInt(), 1);
      } finally {
        await closeEnv(env);
      }
    },
  );

  testWidgets(
    'شاشة المخازن تعرض الأصناف المتوفرة والإجمالي مع فلاتر السالب والصفري في جرد المخزن',
    (tester) async {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(412, 900);
      addTearDown(tester.view.reset);

      ({Directory dir, Database db, Repo repo, SyncEngine engine})? env;
      ProviderContainer? container;
      try {
        await tester.runAsync(() async {
          final opened = await openEnv('ui_wh_', wsId: 'WS-UI-WH', deviceId: 'DEV-UI-WH');
          env = opened;
          final now = DateTime.now().toIso8601String();
          final whId = (await AppDatabase.consolidateLegacyMainWarehouse(
            opened.db,
            workspaceId: 'WS-UI-WH',
            allowCreateCanonical: true,
          ))!;
          await opened.db.delete(
            'warehouses',
            where: 'workspace_id = ? AND id != ?',
            whereArgs: ['WS-UI-WH', whId],
          );
          await opened.db.insert('items', {
            'id': 901,
            'workspace_id': 'WS-UI-WH',
            'name': 'صنف موجب',
            'unit': 'حبة',
            'buy_price': 100.0,
            'sell_price': 150.0,
            'quantity': 5.0,
            'currency': 'YER',
            'created_at': now,
            'updated_at': now,
            'deleted_at': '',
            'is_deleted': 0,
          });
          await opened.db.insert('items', {
            'id': 902,
            'workspace_id': 'WS-UI-WH',
            'name': 'صنف سالب',
            'unit': 'حبة',
            'buy_price': 100.0,
            'sell_price': 150.0,
            'quantity': -3.0,
            'currency': 'YER',
            'created_at': now,
            'updated_at': now,
            'deleted_at': '',
            'is_deleted': 0,
          });
          await opened.db.insert('items', {
            'id': 903,
            'workspace_id': 'WS-UI-WH',
            'name': 'صنف صفري',
            'unit': 'حبة',
            'buy_price': 100.0,
            'sell_price': 150.0,
            'quantity': 0.0,
            'currency': 'YER',
            'created_at': now,
            'updated_at': now,
            'deleted_at': '',
            'is_deleted': 0,
          });
          await opened.db.insert('warehouse_stocks', {
            'id': 9501,
            'workspace_id': 'WS-UI-WH',
            'warehouse_id': whId,
            'item_id': 901,
            'quantity': 5.0,
            'min_quantity': 0.0,
            'updated_at': now,
          });
          await opened.db.insert('warehouse_stocks', {
            'id': 9502,
            'workspace_id': 'WS-UI-WH',
            'warehouse_id': whId,
            'item_id': 902,
            'quantity': -3.0,
            'min_quantity': 0.0,
            'updated_at': now,
          });

          container = ProviderContainer(
            overrides: [
              repoProvider.overrideWithValue(opened.repo),
              syncEngineProvider.overrideWithValue(opened.engine),
              subscriptionProvider.overrideWith((ref) async => SubscriptionState.none),
            ],
          );
          Future<void> warm(Future<Object?> f) async {
            try {
              await f.timeout(const Duration(seconds: 5));
            } catch (_) {}
          }
          await Future.wait([
            warm(container!.read(warehousesProvider.future)),
            warm(container!.read(defaultWarehouseIdProvider.future)),
            warm(container!.read(itemsProvider.future)),
            warm(container!.read(warehouseStocksProvider(null).future)),
            warm(container!.read(warehouseStocksProvider(whId).future)),
            warm(container!.read(warehouseTransfersProvider.future)),
            warm(container!.read(settingsProvider.future)),
            warm(container!.read(currentUserProvider.future)),
            warm(container!.read(isOwnerProvider.future)),
            warm(container!.read(effectivePermissionsProvider.future)),
          ]);
        });

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container!,
            child: MaterialApp(
              locale: const Locale('ar'),
              supportedLocales: const [Locale('ar'), Locale('en')],
              localizationsDelegates: const [
                GlobalMaterialLocalizations.delegate,
                GlobalWidgetsLocalizations.delegate,
                GlobalCupertinoLocalizations.delegate,
              ],
              theme: AppTheme.light(),
              home: const Directionality(
                textDirection: TextDirection.rtl,
                child: Scaffold(body: WarehousesScreen()),
              ),
            ),
          ),
        );
        for (var i = 0; i < 4; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 40)),
          );
          await tester.pump(const Duration(milliseconds: 80));
        }

        expect(find.textContaining('2 متوفر / 3 صنف'), findsOneWidget);
        await tester.tap(find.text('جرد المخزن').first);
        for (var i = 0; i < 3; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 40)),
          );
          await tester.pump(const Duration(milliseconds: 80));
        }
        expect(find.textContaining('الكل (3)'), findsOneWidget);
        expect(find.textContaining('السالب (1)'), findsOneWidget);
        expect(find.textContaining('الصفري (1)'), findsOneWidget);
      } finally {
        await disposeWidgetEnv(tester, env: env, container: container);
      }
    },
  );
}
