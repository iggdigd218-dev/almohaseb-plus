import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/data/providers.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/services/data_health_service.dart';
import 'package:nexora_app/data/services/inventory_ledger_service.dart';
import 'package:nexora_app/data/services/opening_ledger_backfill_service.dart';
import 'package:nexora_app/data/sync/cloud_join.dart';
import 'package:nexora_app/data/sync/firebase_auth_service.dart';
import 'package:nexora_app/data/sync/sync_quarantine.dart';
import 'package:nexora_app/ui/dialogs/sync_resolution_dialog.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Future<({Directory tmp, Database db, Repo repo})> _openNode(
  String prefix, {
  String workspaceId = 'ws_v39915',
  String mode = 'host',
  String deviceId = 'dev-owner',
}) async {
  final tmp = await Directory.systemTemp.createTemp(prefix);
  final db = await databaseFactory.openDatabase(
    '${tmp.path}/node.db',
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
    {'key': 'workspaceMode', 'value': mode},
    conflictAlgorithm: ConflictAlgorithm.replace,
  );
  await db.insert(
    'sync_meta',
    {'key': 'ownerDeviceId', 'value': 'dev-owner'},
    conflictAlgorithm: ConflictAlgorithm.replace,
  );
  await repo.initSyncInfra();
  repo.debugSetWorkspaceId(workspaceId);
  await repo.setSetting('defaultCurrency', 'YER');
  return (tmp: tmp, db: db, repo: repo);
}

Future<void> _closeNode(({Directory tmp, Database db, Repo repo}) node) async {
  await node.db.close();
  try {
    await node.tmp.delete(recursive: true);
  } catch (_) {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('v3.99.15 device version sync, missing historical opening & owner quarantine guard', () {
    test(
      'syncRoster merges installed_version and model/platform from /devices and updates local row even when updated_at does not advance',
      () async {
        const wsId = 'ws_ver_sync';
        FirebaseAuthRest.setMockTokenForTest();
        CloudJoin.resetClient();
        final node = await _openNode('v39915_ver_', workspaceId: wsId);
        try {
          const sameIso = '2026-12-20T10:00:00.000Z';
          await node.db.insert(
            'devices',
            {
              'id': 'dev-member-1',
              'workspace_id': wsId,
              'name': 'هاتف المحاسب',
              'platform': '',
              'app_version': '',
              'is_paired': 1,
              'is_owner': 0,
              'revoked_at': '',
              'expelled_at': '',
              'last_seen_at': sameIso,
              'last_sync_at': sameIso,
              'created_at': sameIso,
              'updated_at': sameIso,
            },
            conflictAlgorithm: ConflictAlgorithm.replace,
          );

          const jsonHeaders = {'content-type': 'application/json; charset=utf-8'};
          final mockClient = MockClient((req) async {
            final path = req.url.path;
            if (path.endsWith('/roster.json')) {
              return http.Response(
                jsonEncode({
                  'dev-member-1': {
                    'id': 'dev-member-1',
                    'device_id': 'dev-member-1',
                    'name': 'هاتف المحاسب',
                    'is_paired': 1,
                    'is_owner': 0,
                    'revoked_at': '',
                    'expelled_at': '',
                    'updated_at': '2026-12-19T10:00:00.000Z',
                  },
                }),
                200,
                headers: jsonHeaders,
              );
            }
            if (path.endsWith('/devices.json')) {
              return http.Response(
                jsonEncode({
                  'dev-member-1': {
                    'device_id': 'dev-member-1',
                    'name': 'هاتف المحاسب',
                    'installed_version': '3.99.15+430',
                    'model': 'android',
                    'is_paired': 1,
                    'revoked_at': '',
                    'expelled_at': '',
                    'updated_at': '2026-12-19T10:00:00.000Z',
                  },
                }),
                200,
                headers: jsonHeaders,
              );
            }
            if (path.endsWith('/members.json')) {
              return http.Response('{}', 200, headers: jsonHeaders);
            }
            return http.Response('null', 200, headers: jsonHeaders);
          });

          final changed = await http.runWithClient(
            () => CloudJoin.syncRoster(
              node.repo,
              node.db,
              backendUrl: 'https://example-default-rtdb.firebaseio.com',
              workspaceId: wsId,
            ),
            () => mockClient,
          );
          expect(changed, isTrue);

          final rows = await node.db.query(
            'devices',
            columns: const ['app_version', 'platform'],
            where: 'id = ?',
            whereArgs: ['dev-member-1'],
            limit: 1,
          );
          expect(rows, hasLength(1));
          expect(rows.first['app_version'], equals('3.99.15+430'));
          expect(rows.first['platform'], equals('android'));

          // Fallback precedence helpers.
          expect(
            CloudJoin.extractDeviceAppVersion({
              'appVersion': '1.0.0',
              'installedVersion': '2.0.0',
              'installed_version': '3.0.0',
            }),
            equals('3.0.0'),
          );
          expect(
            CloudJoin.extractDevicePlatform({'model': 'windows'}),
            equals('windows'),
          );
        } finally {
          CloudJoin.resetClient();
          FirebaseAuthRest.clearMockForTest();
          await _closeNode(node);
        }
      },
    );

    test(
      'classifies (ledger -1 | stock 1 | item 1) as missing historical opening = 2 and backfills opening dated before earliest move',
      () async {
        const wsId = 'ws_hist_opening';
        final node = await _openNode('v39915_open_', workspaceId: wsId);
        try {
          await node.db.delete('warehouse_stocks');
          await node.db.delete('warehouses');
          final mainWhId = await node.repo.ensureCanonicalMainWarehouseSynced();
          final saleTime = DateTime(2026, 3, 15, 12, 0, 0);
          final saleIso = saleTime.toIso8601String();

          final itemId = await node.db.insert('items', {
            'workspace_id': wsId,
            'name': 'صنف تاريخي بدون افتتاحي',
            'buy_price': 10.0,
            'sell_price': 15.0,
            'quantity': 1.0,
            'currency': 'YER',
            'created_at': saleIso,
            'updated_at': saleIso,
            'is_deleted': 0,
            'deleted_at': '',
          });
          await node.db.insert('warehouse_stocks', {
            'workspace_id': wsId,
            'warehouse_id': mainWhId,
            'item_id': itemId,
            'quantity': 1.0,
            'updated_at': saleIso,
          });
          await node.db.insert('stock_moves', {
            'workspace_id': wsId,
            'item_id': itemId,
            'warehouse_id': mainWhId,
            'kind': StockKind.sale.code,
            'quantity': 1.0,
            'unit_price': 15.0,
            'unit_cost': 10.0,
            'date': saleIso,
            'created_at': saleIso,
            'deleted_at': '',
          });

          // Orphan move with missing warehouse_id must be counted separately.
          await node.db.insert('stock_moves', {
            'workspace_id': wsId,
            'item_id': itemId,
            'warehouse_id': null,
            'kind': StockKind.sale.code,
            'quantity': 1.0,
            'unit_price': 15.0,
            'unit_cost': 10.0,
            'date': saleIso,
            'created_at': saleIso,
            'deleted_at': '',
          });

          final before = await InventoryLedgerService.inspectDetailedHealth(
            node.db,
            workspaceId: wsId,
          );
          expect(before.missingWarehouseMovesCount, equals(1));
          expect(before.mismatchedPairsCount, equals(0));
          expect(before.mismatches, isEmpty);
          expect(before.isValid, isTrue);
          expect(before.missingHistoricalOpeningCount, equals(1));
          expect(before.baselineWithoutLedgerCount, equals(0));

          final pair = before.missingHistoricalOpeningPairs.single;
          expect(pair.itemId, equals(itemId));
          expect(pair.ledgerQty, equals(-1.0));
          expect(pair.warehouseStockQty, equals(1.0));
          expect(pair.itemTotalQty, equals(1.0));
          expect(pair.isMissingHistoricalOpening, isTrue);
          expect(pair.missingOpeningDelta, equals(2.0));

          final fullBefore = await DataHealthService.inspectRepo(node.repo);
          expect(fullBefore.hasCriticalIssues, isFalse);

          // Preview & Execute backfill.
          final preview = await OpeningLedgerBackfillService.previewCandidates(
            node.db,
            workspaceId: wsId,
          );
          expect(preview.candidates, hasLength(1));
          final cand = preview.candidates.single;
          expect(cand.isMissingHistoricalOpening, isTrue);
          expect(cand.quantity, equals(2.0));
          expect(cand.openingDate, isNotNull);
          expect(cand.openingDate!.isBefore(saleTime), isTrue);

          final snapDir = await Directory.systemTemp.createTemp('v39915_snap_');
          try {
            final res = await OpeningLedgerBackfillService.executeBackfill(
              node.repo,
              ownerConfirmed: true,
              pushToCloud: false,
              safetySnapshotDir: snapDir,
            );
            expect(res.createdCount, equals(1));
          } finally {
            try {
              await snapDir.delete(recursive: true);
            } catch (_) {}
          }

          final openingMoves = await node.db.query(
            'stock_moves',
            where: "workspace_id = ? AND item_id = ? AND kind = 'opening'",
            whereArgs: [wsId, itemId],
          );
          expect(openingMoves, hasLength(1));
          expect(openingMoves.first['quantity'], equals(2.0));
          expect(
            DateTime.parse('${openingMoves.first['date']}').isBefore(saleTime),
            isTrue,
          );

          final after = await InventoryLedgerService.inspectDetailedHealth(
            node.db,
            workspaceId: wsId,
          );
          expect(after.matchedPairsCount, equals(1));
          expect(after.missingHistoricalOpeningCount, equals(0));
          expect(after.mismatchedPairsCount, equals(0));
          expect(after.isValid, isTrue);
          expect(after.pairs.single.ledgerQty, equals(1.0));
          expect(after.pairs.single.warehouseStockQty, equals(1.0));
          expect(after.pairs.single.itemTotalQty, equals(1.0));
        } finally {
          await _closeNode(node);
        }
      },
    );

    test(
      'blocks backfill when warehouse_stocks.quantity does not match items.quantity',
      () async {
        const wsId = 'ws_block_mismatch';
        final node = await _openNode('v39915_blk_', workspaceId: wsId);
        try {
          await node.db.delete('warehouse_stocks');
          await node.db.delete('warehouses');
          final mainWhId = await node.repo.ensureCanonicalMainWarehouseSynced();
          final nowIso = DateTime(2026, 3, 16).toIso8601String();

          final itemId = await node.db.insert('items', {
            'workspace_id': wsId,
            'name': 'صنف غير متطابق',
            'buy_price': 10.0,
            'sell_price': 15.0,
            'quantity': 5.0,
            'currency': 'YER',
            'created_at': nowIso,
            'updated_at': nowIso,
            'is_deleted': 0,
            'deleted_at': '',
          });
          await node.db.insert('warehouse_stocks', {
            'workspace_id': wsId,
            'warehouse_id': mainWhId,
            'item_id': itemId,
            'quantity': 3.0,
            'updated_at': nowIso,
          });
          await node.db.insert('stock_moves', {
            'workspace_id': wsId,
            'item_id': itemId,
            'warehouse_id': mainWhId,
            'kind': StockKind.sale.code,
            'quantity': 1.0,
            'unit_price': 15.0,
            'unit_cost': 10.0,
            'date': nowIso,
            'created_at': nowIso,
            'deleted_at': '',
          });

          final report = await InventoryLedgerService.inspectDetailedHealth(
            node.db,
            workspaceId: wsId,
          );
          expect(report.missingHistoricalOpeningCount, equals(0));
          expect(report.mismatchedPairsCount, equals(1));
          expect(report.isValid, isFalse);

          final preview = await OpeningLedgerBackfillService.previewCandidates(
            node.db,
            workspaceId: wsId,
          );
          expect(preview.candidates, isEmpty);
          expect(preview.canExecute, isFalse);
        } finally {
          await _closeNode(node);
        }
      },
    );

    testWidgets(
      'SyncResolutionDialog hides quarantine dismiss button from non-owner members and shows it to owners',
      (tester) async {
        const wsId = 'ws_quarantine_rbac';
        final node = (await tester.runAsync(
          () => _openNode('v39915_rbac_', workspaceId: wsId, mode: 'member', deviceId: 'dev-member'),
        ))!;
        try {
          await tester.runAsync(() async {
            await SyncQuarantineStore.ensureTable(node.db);
            final nowIso = DateTime(2026, 3, 20).toIso8601String();
            await node.db.insert(SyncQuarantineStore.kTable, {
              'op_id': 'q-rbac-1',
              'workspace_id': wsId,
              'device_id': 'dev-member',
              'entity_type': 'stockMove',
              'entity_id': '77',
              'op_type': 'create',
              'payload': jsonEncode({'name': 'صنف اختبار', 'quantity': 2}),
              'op_json': '{}',
              'reason': SyncQuarantineStore.kReasonMissingParentFk,
              'missing_parent_table': 'items',
              'missing_parent_id': '77',
              'details': 'بانتظار الصنف الأب',
              'status': SyncQuarantineStore.kStatusFailedManual,
              'attempts': 10,
              'created_at': nowIso,
              'updated_at': nowIso,
            });
          });

          tester.view.physicalSize = const Size(800, 1400);
          tester.view.devicePixelRatio = 1.0;
          addTearDown(() {
            tester.view.resetPhysicalSize();
            tester.view.resetDevicePixelRatio();
          });

          Future<ProviderContainer> makeContainer({
            required bool owner,
            required String mode,
          }) async {
            final container = ProviderContainer(
              overrides: [
                repoProvider.overrideWithValue(node.repo),
                isVisitModeProvider.overrideWithValue(false),
                isOwnerProvider.overrideWith((ref) async => owner),
                workspaceModeProvider.overrideWith((ref) async => mode),
              ],
            );
            await tester.runAsync(() async {
              await container.read(isOwnerProvider.future);
              await container.read(workspaceModeProvider.future);
            });
            return container;
          }

          Future<void> drain() async {
            for (var i = 0; i < 12; i++) {
              await tester.runAsync(
                () => Future<void>.delayed(const Duration(milliseconds: 40)),
              );
              await tester.pump();
            }
          }

          final memberContainer = await makeContainer(owner: false, mode: 'member');
          addTearDown(memberContainer.dispose);
          // Member view: button MUST be hidden.
          await tester.pumpWidget(
            UncontrolledProviderScope(
              container: memberContainer,
              child: const MaterialApp(
                home: Scaffold(body: SyncResolutionDialog()),
              ),
            ),
          );
          await drain();
          final memberExpand = find.text('عرض التفاصيل');
          await tester.ensureVisible(memberExpand);
          await tester.tap(memberExpand);
          await tester.pumpAndSettle();
          expect(find.textContaining('بانتظار الصنف الأب'), findsOneWidget);
          expect(find.text('إغلاق سجلات الحجر الصحي بعد المراجعة'), findsNothing);

          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();

          final ownerContainer = await makeContainer(owner: true, mode: 'host');
          addTearDown(ownerContainer.dispose);
          // Owner view: button MUST be visible.
          await tester.pumpWidget(
            UncontrolledProviderScope(
              key: const ValueKey('owner-dialog'),
              container: ownerContainer,
              child: const MaterialApp(
                home: Scaffold(body: SyncResolutionDialog()),
              ),
            ),
          );
          await drain();
          final ownerExpand = find.text('عرض التفاصيل');
          await tester.ensureVisible(ownerExpand);
          await tester.tap(ownerExpand);
          await tester.pumpAndSettle();
          expect(find.textContaining('بانتظار الصنف الأب'), findsOneWidget);
          final dismissFinder = find.text('إغلاق سجلات الحجر الصحي بعد المراجعة');
          if (dismissFinder.evaluate().isEmpty) {
            await tester.scrollUntilVisible(
              dismissFinder,
              120,
              scrollable: find.byType(Scrollable).first,
            );
            await tester.pump();
          }
          expect(dismissFinder, findsOneWidget);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.runAsync(() => _closeNode(node));
        }
      },
    );
  });
}
