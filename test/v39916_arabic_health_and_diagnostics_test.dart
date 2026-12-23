import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexora_app/core/app_version.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/data/providers.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/sync/logout_requests.dart';
import 'package:nexora_app/data/sync/sync_diagnostics.dart';
import 'package:nexora_app/data/sync/sync_quarantine.dart';
import 'package:nexora_app/ui/data_health_screen.dart';
import 'package:nexora_app/ui/dialogs/sync_resolution_dialog.dart';
import 'package:nexora_app/ui/logout_flow.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Future<({Directory tmp, Database db, Repo repo})> _openNode(
  String prefix, {
  String workspaceId = 'ws_v39916',
  String deviceId = 'dev-owner-v39916',
}) async {
  final tmp = await Directory.systemTemp.createTemp(prefix);
  final dbPath = '${tmp.path}/node.db';
  final db = await databaseFactory.openDatabase(
    dbPath,
    options: OpenDatabaseOptions(
      onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON'),
    ),
  );
  await AppDatabase.createSchema(db);
  final repo = Repo(databaseProvider: () async => db);
  await repo.setSetting('sync.deviceId', deviceId);
  await repo.setSetting('sync.workspaceId', workspaceId);
  await AppDatabase.ensureWorkspaceRow(db, workspaceId);
  await db.insert(
    'sync_meta',
    {'key': 'workspaceId', 'value': workspaceId},
    conflictAlgorithm: ConflictAlgorithm.replace,
  );
  await db.insert(
    'sync_meta',
    {'key': 'mode', 'value': 'host'},
    conflictAlgorithm: ConflictAlgorithm.replace,
  );
  await repo.initSyncInfra();
  return (tmp: tmp, db: db, repo: repo);
}

Future<void> _closeNode(({Directory tmp, Database db, Repo repo}) node) async {
  try {
    await node.db.close();
  } catch (_) {}
  try {
    if (await node.tmp.exists()) {
      await node.tmp.delete(recursive: true);
    }
  } catch (_) {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    SyncDiagnostics.instance.reset();
  });

  group('v3.99.16+431 — تعريب فحص صحة البيانات والتشخيص', () {
    testWidgets(
      'DataHealthScreen: نصوص عربية كاملة + اتجاه LTR للإصدار + آخر ظهور + حفظ الإصدار الكامل',
      (tester) async {
        const wsId = 'ws_v39916_health';
        const ownerDevId = 'dev-owner-v39916';
        final node = await tester.runAsync(
          () => _openNode('v39916_health_', workspaceId: wsId, deviceId: ownerDevId),
        );
        expect(node, isNotNull);
        final n = node!;
        final nowIso = DateTime.now().toIso8601String();

        try {
          await tester.runAsync(() async {
            // 1. تحقق أن initSyncInfra يحفظ الإصدار الكامل مع رقم البناء.
            final ownerRows = await n.db.query(
              'devices',
              columns: const ['app_version'],
              where: 'id = ?',
              whereArgs: [ownerDevId],
              limit: 1,
            );
            expect(ownerRows, hasLength(1));
            expect(ownerRows.first['app_version'], equals('$kAppVersion+$kAppBuild'));

            // 2. تجهيز بيانات شاشة فحص صحة البيانات.
            final whId = await n.repo.ensureCanonicalMainWarehouseSynced();
            await n.db.insert('cashboxes', {
              'workspace_id': wsId,
              'name': 'الصندوق الرئيسي',
              'kind': CashboxKind.main.name,
              'currency': 'YER',
              'opening_balance': 250.0,
              'is_main': 1,
              'active': 1,
              'created_at': nowIso,
              'updated_at': nowIso,
            });

            final itemId = await n.db.insert('items', {
              'workspace_id': wsId,
              'name': 'صنف تأسيسي',
              'buy_price': 10.0,
              'sell_price': 15.0,
              'quantity': 5.0,
              'currency': 'YER',
              'created_at': nowIso,
              'updated_at': nowIso,
              'is_deleted': 0,
              'deleted_at': '',
            });
            await n.db.insert('warehouse_stocks', {
              'workspace_id': wsId,
              'warehouse_id': whId,
              'item_id': itemId,
              'quantity': 5.0,
              'updated_at': nowIso,
            });

            // حركة بدون مخزن لتفعيل عدّاد «حركات بلا مخزن: 1».
            await n.db.insert('stock_moves', {
              'workspace_id': wsId,
              'item_id': itemId,
              'kind': StockKind.purchase.code,
              'quantity': 1.0,
              'unit_price': 10.0,
              'warehouse_id': null,
              'date': nowIso,
              'deleted_at': '',
              'created_at': nowIso,
            });

            // سجل حجر صحي للتأكد من تعريب المرجع الناقص والوضع.
            await SyncQuarantineStore.ensureTable(n.db);
            await n.db.insert(SyncQuarantineStore.kTable, {
              'op_id': 'q-ar-1',
              'workspace_id': wsId,
              'device_id': 'dev-member-android',
              'entity_type': 'stock_moves',
              'entity_id': '$itemId',
              'op_type': 'create',
              'payload': jsonEncode({'name': 'صنف تأسيسي', 'quantity': 2}),
              'op_json': '{}',
              'reason': SyncQuarantineStore.kReasonMissingParentFk,
              'missing_parent_table': 'items',
              'missing_parent_id': '$itemId',
              'details': 'بانتظار وصول الصنف',
              'status': SyncQuarantineStore.kStatusFailedManual,
              'attempts': 3,
              'created_at': nowIso,
              'updated_at': nowIso,
            });

            // جهازان نشطان: أندرويد قديم وويندوز حديث.
            await n.db.insert('devices', {
              'id': 'dev-member-android',
              'workspace_id': wsId,
              'name': 'هاتف الموظف',
              'platform': 'android',
              'app_version': '3.99.10+425',
              'last_seen_at': '2026-12-22T15:40:00.000Z',
              'is_paired': 1,
              'is_owner': 0,
              'created_at': nowIso,
              'updated_at': nowIso,
            });
            await n.db.insert('devices', {
              'id': 'dev-member-win',
              'workspace_id': wsId,
              'name': 'حاسوب المحاسبة',
              'platform': 'windows',
              'app_version': '$kAppVersion+$kAppBuild',
              'last_seen_at': '2026-12-22T16:10:00.000Z',
              'is_paired': 1,
              'is_owner': 0,
              'created_at': nowIso,
              'updated_at': nowIso,
            });
          });

          tester.view.physicalSize = const Size(420, 820);
          tester.view.devicePixelRatio = 1.0;
          addTearDown(() {
            tester.view.resetPhysicalSize();
            tester.view.resetDevicePixelRatio();
          });

          final container = ProviderContainer(
            overrides: [
              repoProvider.overrideWithValue(n.repo),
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

          for (var i = 0; i < 60; i++) {
            await tester.runAsync(() async {
              await Future<void>.delayed(const Duration(milliseconds: 40));
            });
            await tester.pump();
            if (find.byType(CircularProgressIndicator).evaluate().isEmpty &&
                find.text('1 من 1').evaluate().isNotEmpty) {
              break;
            }
          }
          await tester.pump(const Duration(milliseconds: 200));

          // جمع جميع النصوص الظاهرة عبر التمرير للأسفل بالكامل.
          final seenTexts = <String>{};
          void collectVisibleTexts() {
            for (final w in tester.widgetList<Text>(find.byType(Text))) {
              final data = w.data;
              if (data != null && data.isNotEmpty) seenTexts.add(data);
            }
          }

          final scrollable = find.byType(Scrollable).first;
          collectVisibleTexts();
          for (var step = 0; step < 8; step++) {
            await tester.drag(scrollable, const Offset(0, -350));
            await tester.pumpAndSettle();
            collectVisibleTexts();
          }

          final allText = seenTexts.join('\n');
          final forbidden = RegExp(
            r'\b(stock_moves|warehouse_stocks|pending|syncing|legacy_compatible|v2_immutable|android|Android|Windows)\b|items\.quantity',
          );
          final badMatch = forbidden.firstMatch(allText);
          expect(
            badMatch,
            isNull,
            reason: 'ظهر مصطلح إنجليزي تقني للمستخدم: ${badMatch?.group(0)}',
          );

          // التحقق من ملخص المطابقة الثلاثية من سطرين.
          expect(
            seenTexts.any(
              (t) =>
                  t.contains('المطابقة: دفتر الحركات = رصيد المخزن = إجمالي الصنف') &&
                  t.contains('الأصناف: 1 · المطابق: 0 · تأسيسي بلا دفتر: 1 · ينقصه افتتاحي: 0 · المختلف: 0 · حركات بلا مخزن: 1'),
            ),
            isTrue,
            reason: 'لم يظهر ملخص المطابقة الثلاثية المختصر من سطرين.',
          );

          // التحقق من تعريب المنصات وظهور «آخر ظهور:» واتجاه LTR للإصدار.
          expect(allText, contains('أندرويد'));
          expect(allText, contains('ويندوز'));
          expect(allText, contains('آخر ظهور:'));

          final verFinder = find.text('3.99.10+425');
          if (verFinder.evaluate().isEmpty) {
            await tester.scrollUntilVisible(verFinder, -150, scrollable: scrollable);
          }
          await tester.pumpAndSettle();
          expect(verFinder, findsOneWidget);
          final dirAncestor = find.ancestor(
            of: verFinder,
            matching: find.byType(Directionality),
          );
          expect(dirAncestor, findsWidgets);
          final nearestDir = tester.widget<Directionality>(dirAncestor.first);
          expect(nearestDir.textDirection, equals(TextDirection.ltr));
        } finally {
          await tester.runAsync(() => _closeNode(n));
        }
      },
    );

    testWidgets(
      'LogoutRequestsSheet: ترجمة TimeoutException للعربية وزر إعادة المحاولة دون إغلاق النافذة',
      (tester) async {
        expect(
          formatLogoutRequestError(const SocketException('Failed host lookup')),
          equals('تعذّر الاتصال بالخادم — تحقق من اتصال الإنترنت ثم أعد المحاولة'),
        );
        expect(
          formatLogoutRequestError(TimeoutException('timed out')),
          equals('تعذّر الاتصال بالخادم — تحقق من اتصال الإنترنت ثم أعد المحاولة'),
        );

        final node = await tester.runAsync(
          () => _openNode('v39916_logout_', workspaceId: 'ws_v39916_logout'),
        );
        expect(node, isNotNull);
        final n = node!;

        try {
          var calls = 0;
          Future<List<LogoutRequestInfo>> fakeLoad() async {
            calls++;
            if (calls == 1) {
              throw TimeoutException('request timed out');
            }
            return [
              LogoutRequestInfo(
                id: 'req-1',
                email: 'member@example.com',
                name: 'أحمد الموظف',
                deviceId: 'dev-m1',
                status: 'pending',
                createdAtMs: DateTime(2026, 12, 22, 16, 0).millisecondsSinceEpoch,
              ),
            ];
          }

          await tester.pumpWidget(
            MaterialApp(
              home: Directionality(
                textDirection: TextDirection.rtl,
                child: Scaffold(
                  body: LogoutRequestsSheet(
                    repo: n.repo,
                    backendUrl: 'https://example.invalid',
                    workspaceId: 'ws_v39916_logout',
                    loadOverride: fakeLoad,
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();

          expect(calls, equals(1));
          expect(
            find.text('تعذّر الاتصال بالخادم — تحقق من اتصال الإنترنت ثم أعد المحاولة'),
            findsOneWidget,
          );
          expect(find.textContaining('TimeoutException'), findsNothing);
          final retryBtn = find.text('إعادة المحاولة');
          expect(retryBtn, findsOneWidget);

          await tester.tap(retryBtn);
          await tester.pumpAndSettle();

          expect(calls, equals(2));
          expect(find.byType(LogoutRequestsSheet), findsOneWidget);
          expect(find.textContaining('أحمد الموظف'), findsOneWidget);
        } finally {
          await tester.runAsync(() => _closeNode(n));
        }
      },
    );

    testWidgets(
      'getUnsyncedOperationsWithDetails + SyncResolutionDialog: عرض الهدف والمحاولات والمحاولة القادمة عند غياب last_error',
      (tester) async {
        const wsId = 'ws_v39916_sync';
        const nextTryIso = '2026-12-23T01:30:00.000Z';
        final node = await tester.runAsync(
          () => _openNode('v39916_sync_', workspaceId: wsId),
        );
        expect(node, isNotNull);
        final n = node!;
        final nowIso = DateTime.now().toIso8601String();

        try {
          await tester.runAsync(() async {
            await n.db.insert('operations', {
              'id': 'op-meta-1',
              'device_id': 'dev-owner-v39916',
              'workspace_id': wsId,
              'entity_type': 'item',
              'entity_id': '42',
              'op_type': 'create',
              'payload': jsonEncode({'name': 'صنف معلّق'}),
              'device_time': nowIso,
              'timestamp': '2000',
            });
            await n.db.insert('sync_queue', {
              'operation_id': 'op-meta-1',
              'target': 'cloud',
              'status': 'pending',
              'attempts': 2,
              'last_error': '',
              'next_try_at': nextTryIso,
              'created_at': nowIso,
              'updated_at': nowIso,
            });

            final ops = await n.repo.getUnsyncedOperationsWithDetails();
            expect(ops, hasLength(1));
            expect(ops.first['target'], equals('cloud'));
            expect(ops.first['next_try_at'], equals(nextTryIso));
          });

          tester.view.physicalSize = const Size(1024, 900);
          tester.view.devicePixelRatio = 1.0;
          addTearDown(() {
            tester.view.resetPhysicalSize();
            tester.view.resetDevicePixelRatio();
          });

          final container = ProviderContainer(
            overrides: [
              repoProvider.overrideWithValue(n.repo),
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
                  child: Scaffold(
                    body: SyncResolutionDialog(),
                  ),
                ),
              ),
            ),
          );

          for (var i = 0; i < 40; i++) {
            await tester.runAsync(() async {
              await Future<void>.delayed(const Duration(milliseconds: 30));
            });
            await tester.pump();
            if (find.textContaining('الهدف: السحابة').evaluate().isNotEmpty) {
              break;
            }
          }
          await tester.pump(const Duration(milliseconds: 150));

          expect(find.textContaining('الهدف: السحابة'), findsOneWidget);
          expect(find.textContaining('عدد المحاولات: 2'), findsOneWidget);
          expect(find.textContaining('المحاولة القادمة:'), findsOneWidget);
        } finally {
          await tester.runAsync(() => _closeNode(n));
        }
      },
    );
  });
}
