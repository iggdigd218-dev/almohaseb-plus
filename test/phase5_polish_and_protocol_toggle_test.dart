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
import 'package:nexora_app/data/services/opening_ledger_backfill_service.dart';
import 'package:nexora_app/data/services/sync_orchestration_service.dart';
import 'package:nexora_app/data/sync/apply_remote.dart';
import 'package:nexora_app/data/sync/conflict_resolver.dart';
import 'package:nexora_app/data/sync/ledger_protocol_sync.dart';
import 'package:nexora_app/data/sync/operation.dart';
import 'package:nexora_app/data/sync/sync_quarantine.dart';
import 'package:nexora_app/ui/data_health_screen.dart';
import 'package:nexora_app/ui/dialogs/sync_resolution_dialog.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Future<({Directory tmp, String path, Database db, Repo repo})> _openNode(
  String prefix, {
  String workspaceId = 'ws_p5_polish',
  String mode = 'host',
  String deviceId = 'dev-owner',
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
  return (tmp: tmp, path: dbPath, db: db, repo: repo);
}

Future<void> _closeNode(
  ({Directory tmp, String path, Database db, Repo repo}) node,
) async {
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

  group('Phase 5 Polish & Per-Workspace Protocol Toggle', () {
    test(
      'Separates baseline stock without ledger moves from real mismatches',
      () async {
        const wsId = 'ws_baseline_sep';
        final node = await _openNode('p5_base_', workspaceId: wsId);
        try {
          await node.db.delete('warehouse_stocks');
          await node.db.delete('warehouses');
          final mainWhId = await node.repo.ensureCanonicalMainWarehouseSynced();
          final nowIso = DateTime(2026, 3, 10).toIso8601String();

          // 1. صنف برصيد تأسيسي بلا أي حركات في stock_moves أو التحويلات.
          final baselineItemId = await node.db.insert('items', {
            'workspace_id': wsId,
            'name': 'صنف تأسيسي بدون حركات',
            'buy_price': 10.0,
            'sell_price': 15.0,
            'quantity': 12.0,
            'currency': 'YER',
            'created_at': nowIso,
            'updated_at': nowIso,
            'is_deleted': 0,
            'deleted_at': '',
          });
          await node.db.insert('warehouse_stocks', {
            'workspace_id': wsId,
            'warehouse_id': mainWhId,
            'item_id': baselineItemId,
            'quantity': 12.0,
            'updated_at': nowIso,
          });

          // 2. صنف مطابق بدفتر حركات كامل.
          await node.repo.saveItem(
            Item(
              name: 'صنف مطابق بدفتر',
              buyPrice: 20,
              sellPrice: 30,
              quantity: 8,
              currency: 'YER',
              createdAt: DateTime(2026, 3, 10),
              updatedAt: DateTime(2026, 3, 10),
            ),
          );

          final cleanReport = await DataHealthService.inspectRepo(node.repo);
          expect(cleanReport.inventory.matchedPairsCount, equals(1));
          expect(cleanReport.inventory.baselineWithoutLedgerCount, equals(1));
          expect(cleanReport.inventory.mismatchedPairsCount, equals(0));
          expect(cleanReport.inventory.mismatches, isEmpty);
          expect(cleanReport.inventory.isValid, isTrue);
          expect(cleanReport.hasCriticalIssues, isFalse);
          expect(cleanReport.isHealthy, isTrue);
          expect(
            cleanReport.inventory.baselineWithoutLedgerPairs.single.itemId,
            equals(baselineItemId),
          );

          // 3. عند إضافة صنف بانحراف حقيقي (يملك حركة opening ولكن مخزونه منجرف):
          final driftedItemId = await node.repo.saveItem(
            Item(
              name: 'صنف منجرف فعلياً',
              buyPrice: 5,
              sellPrice: 8,
              quantity: 20,
              currency: 'YER',
              createdAt: DateTime(2026, 3, 10),
              updatedAt: DateTime(2026, 3, 10),
            ),
          );
          await node.db.update(
            'warehouse_stocks',
            {'quantity': 14.0},
            where: 'item_id = ? AND warehouse_id = ?',
            whereArgs: [driftedItemId, mainWhId],
          );

          final mixedReport = await DataHealthService.inspectRepo(node.repo);
          expect(mixedReport.inventory.baselineWithoutLedgerCount, equals(1));
          expect(mixedReport.inventory.mismatchedPairsCount, equals(1));
          expect(
            mixedReport.inventory.mismatchedPairs.single.itemId,
            equals(driftedItemId),
          );
          expect(mixedReport.hasCriticalIssues, isTrue);
        } finally {
          await _closeNode(node);
        }
      },
    );

    test(
      'Backfills missing StockKind.opening without modifying quantities and syncs safely with __opening_already_applied',
      () async {
        const wsId = 'ws_backfill';
        final ownerNode = await _openNode('p5_bf_own_', workspaceId: wsId);
        final peerNode = await _openNode(
          'p5_bf_peer_',
          workspaceId: wsId,
          mode: 'member',
          deviceId: 'dev-member',
        );
        final snapDir = await Directory.systemTemp.createTemp('p5_bf_snap_');
        try {
          for (final n in [ownerNode, peerNode]) {
            await n.db.delete('warehouse_stocks');
            await n.db.delete('warehouses');
          }
          final ownerWhId =
              (await ownerNode.repo.ensureCanonicalMainWarehouseSynced())!;
          final peerWhId = ownerWhId;
          final nowIso = DateTime(2026, 3, 12).toIso8601String();
          await peerNode.db.insert(
            'warehouses',
            {
              'id': peerWhId,
              'workspace_id': wsId,
              'name': 'المخزن الرئيسي',
              'is_default': 1,
              'active': 1,
              'created_at': nowIso,
              'updated_at': nowIso,
            },
            conflictAlgorithm: ConflictAlgorithm.replace,
          );

          for (final entry in [(ownerNode, ownerWhId), (peerNode, peerWhId)]) {
            final n = entry.$1;
            final wh = entry.$2;
            await n.db.insert(
              'devices',
              {
                'id': 'dev-owner',
                'workspace_id': wsId,
                'name': 'المدير',
                'platform': 'android',
                'app_version': '3.99.14+429',
                'last_seen_at': nowIso,
                'is_paired': 1,
                'is_owner': 1,
                'created_at': nowIso,
                'updated_at': nowIso,
              },
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
            await n.db.insert(
              'devices',
              {
                'id': 'dev-member',
                'workspace_id': wsId,
                'name': 'عضو',
                'platform': 'android',
                'app_version': '3.99.14+429',
                'last_seen_at': nowIso,
                'is_paired': 1,
                'is_owner': 0,
                'created_at': nowIso,
                'updated_at': nowIso,
              },
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
            await n.db.insert('items', {
              'id': 501,
              'workspace_id': wsId,
              'name': 'شاي فاخر',
              'buy_price': 15.0,
              'sell_price': 22.0,
              'quantity': 15.0,
              'currency': 'YER',
              'created_at': nowIso,
              'updated_at': nowIso,
              'is_deleted': 0,
              'deleted_at': '',
            });
            await n.db.insert('warehouse_stocks', {
              'workspace_id': wsId,
              'warehouse_id': wh,
              'item_id': 501,
              'quantity': 15.0,
              'updated_at': nowIso,
            });
          }

          // غير المالك محظور.
          await expectLater(
            OpeningLedgerBackfillService.executeBackfill(
              peerNode.repo,
              ownerConfirmed: true,
              safetySnapshotDir: snapDir,
            ),
            throwsStateError,
          );

          // المخزن الرئيسي المكرر يمنع التأسيس.
          final dupWhId = await ownerNode.db.insert('warehouses', {
            'workspace_id': wsId,
            'name': 'رئيسي مكرر',
            'is_default': 1,
            'active': 1,
            'created_at': nowIso,
            'updated_at': nowIso,
          });
          await expectLater(
            OpeningLedgerBackfillService.executeBackfill(
              ownerNode.repo,
              ownerConfirmed: true,
              safetySnapshotDir: snapDir,
            ),
            throwsStateError,
          );
          await ownerNode.db
              .delete('warehouses', where: 'id = ?', whereArgs: [dupWhId]);

          // تنفيذ التأسيس الصحيح للمالك مع لقطة الأمان.
          final res = await OpeningLedgerBackfillService.executeBackfill(
            ownerNode.repo,
            ownerConfirmed: true,
            safetySnapshotDir: snapDir,
          );
          expect(res.createdCount, equals(1));
          expect(res.syncedToPeers, isTrue);
          expect(res.safetySnapshotFile, isNotNull);
          expect(res.safetySnapshotFile!.existsSync(), isTrue);

          // ثبات الرصيد الفعلي 100% دون زيادة أو نقصان.
          final ownerItem = await ownerNode.db
              .query('items', where: 'id = 501', limit: 1);
          final ownerStock = await ownerNode.db.query(
            'warehouse_stocks',
            where: 'item_id = 501 AND warehouse_id = ?',
            whereArgs: [ownerWhId],
            limit: 1,
          );
          expect(
            (ownerItem.first['quantity'] as num).toDouble(),
            closeTo(15.0, 0.0001),
          );
          expect(
            (ownerStock.first['quantity'] as num).toDouble(),
            closeTo(15.0, 0.0001),
          );

          final healthAfter = await DataHealthService.inspectRepo(ownerNode.repo);
          expect(healthAfter.inventory.baselineWithoutLedgerCount, equals(0));
          expect(healthAfter.inventory.matchedPairsCount, equals(1));
          expect(healthAfter.isHealthy, isTrue);

          // التحقق من وسم __opening_already_applied عند تطبيق العملية لدى العضو.
          final opRows = await ownerNode.db.query(
            'operations',
            where: 'entity_type = ?',
            whereArgs: [EntityKind.stockMove.name],
            orderBy: 'rowid DESC',
            limit: 1,
          );
          expect(opRows, isNotEmpty);
          final opPayload =
              jsonDecode('${opRows.first['payload']}') as Map<String, Object?>;
          expect(opPayload['__opening_already_applied'], equals(1));

          final op = SyncOperation(
            id: '${opRows.first['id']}',
            deviceId: '${opRows.first['device_id']}',
            workspaceId: wsId,
            userId: opRows.first['user_id'] as int?,
            entityType: EntityKind.stockMove,
            entityId: '${opRows.first['entity_id']}',
            opType: OpKind.create,
            version: 1,
            parentOpId: '${opRows.first['parent_op_id'] ?? ''}',
            payload: opPayload,
            deviceTime:
                '${opRows.first['device_time'] ?? opRows.first['timestamp']}',
            timestamp: '${opRows.first['timestamp']}',
          );
          final resolver = ConflictResolver();
          await peerNode.db.transaction((txn) async {
            final applied = await peerNode.repo
                .applyRemoteOperation(txn, op, resolver);
            expect(applied, isTrue);
          });

          final peerItem =
              await peerNode.db.query('items', where: 'id = 501', limit: 1);
          final peerStock = await peerNode.db.query(
            'warehouse_stocks',
            where: 'item_id = 501 AND warehouse_id = ?',
            whereArgs: [peerWhId],
            limit: 1,
          );
          expect(
            (peerItem.first['quantity'] as num).toDouble(),
            closeTo(15.0, 0.0001),
          );
          expect(
            (peerStock.first['quantity'] as num).toDouble(),
            closeTo(15.0, 0.0001),
          );
          final peerHealth = await DataHealthService.inspectRepo(peerNode.repo);
          expect(peerHealth.inventory.baselineWithoutLedgerCount, equals(0));
          expect(peerHealth.inventory.matchedPairsCount, equals(1));
        } finally {
          await _closeNode(ownerNode);
          await _closeNode(peerNode);
          try {
            await snapDir.delete(recursive: true);
          } catch (_) {}
        }
      },
    );

    test(
      'Isolates v2_immutable per workspace, ignores global fallback when workspace key exists, syncs RTDB meta, and blocks outdated devices',
      () async {
        const wsA = 'ws_proto_a';
        const wsB = 'ws_proto_b';
        final node = await _openNode('p5_proto_', workspaceId: wsA);
        try {
          await AppDatabase.ensureWorkspaceRow(node.db, wsB);
          final nowIso = DateTime(2026, 3, 15).toIso8601String();

          // وجود قيمة عامة قديمة لا يجوز أن تتسرب إلى منشأة لها قيمة مخصّصة.
          await node.db.insert(
            'sync_meta',
            {'key': 'ledger_protocol', 'value': kLedgerProtocolModeV2Immutable},
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
          await setLocalWorkspaceLedgerProtocol(
            node.db,
            workspaceId: wsA,
            mode: kLedgerProtocolModeV2Immutable,
          );
          await setLocalWorkspaceLedgerProtocol(
            node.db,
            workspaceId: wsB,
            mode: kLedgerProtocolModeLegacy,
          );

          expect(
            await resolveWorkspaceLedgerProtocolMode(node.db, wsA),
            equals(kLedgerProtocolModeV2Immutable),
          );
          expect(
            await resolveWorkspaceLedgerProtocolMode(node.db, wsB),
            equals(kLedgerProtocolModeLegacy),
          );
          expect(
            await node.repo.isSingleStockMoveProtocolActive(node.db),
            isTrue,
          );

          // التحويل إلى wsB: يجب أن يبقى legacy_compatible تماماً.
          node.repo.debugSetWorkspaceId(wsB);
          expect(
            await node.repo.isSingleStockMoveProtocolActive(node.db),
            isFalse,
          );
          final snapB = await DataHealthService.inspectRepo(node.repo);
          expect(snapB.sync.protocolMode, equals(kLedgerProtocolModeLegacy));
          expect(snapB.sync.isSingleOpActive, isFalse);

          // العودة إلى wsA واختبار حظر التفعيل مع جهاز < 3.99.11.
          node.repo.debugSetWorkspaceId(wsA);
          await setLocalWorkspaceLedgerProtocol(
            node.db,
            workspaceId: wsA,
            mode: kLedgerProtocolModeLegacy,
          );
          await node.db.insert('devices', {
            'id': 'dev-old',
            'workspace_id': wsA,
            'name': 'جهاز قديم',
            'platform': 'android',
            'app_version': '3.99.10+425',
            'last_seen_at': nowIso,
            'is_paired': 1,
            'is_owner': 0,
            'created_at': nowIso,
            'updated_at': nowIso,
          });
          await expectLater(
            SyncOrchestrationService.updateWorkspaceLedgerProtocol(
              node.repo,
              mode: kLedgerProtocolModeV2Immutable,
              pushToCloud: false,
            ),
            throwsStateError,
          );

          // ترقية الجهاز إلى 3.99.14+429 وتفعيل البروتوكول مع مزامنة السحابة.
          await node.db.update(
            'devices',
            {'app_version': '3.99.14+429'},
            where: 'id = ?',
            whereArgs: ['dev-old'],
          );
          final cloudStore = <String, Object?>{};
          final client = MockClient((req) async {
            if (req.method == 'PUT' &&
                req.url.path.endsWith('/workspaces/$wsA/meta/ledger_protocol.json')) {
              cloudStore[wsA] = jsonDecode(req.body);
              return http.Response(req.body, 200);
            }
            if (req.method == 'GET' &&
                req.url.path.endsWith('/workspaces/$wsA/meta/ledger_protocol.json')) {
              return http.Response(jsonEncode(cloudStore[wsA]), 200);
            }
            return http.Response('null', 200);
          });

          final toggleRes =
              await SyncOrchestrationService.updateWorkspaceLedgerProtocol(
            node.repo,
            mode: kLedgerProtocolModeV2Immutable,
            backendUrlOverride: 'https://example-default-rtdb.firebaseio.com',
            idTokenProvider: () async => 'tok-owner',
            client: client,
          );
          expect(toggleRes.cloudSynced, isTrue);
          expect(toggleRes.protocolMode, equals(kLedgerProtocolModeV2Immutable));
          expect(
            (cloudStore[wsA] as Map)['mode'],
            equals(kLedgerProtocolModeV2Immutable),
          );

          // سحب الإعداد من السحابة إلى جهاز آخر يطبّقه على wsA فقط دون wsB.
          await setLocalWorkspaceLedgerProtocol(
            node.db,
            workspaceId: wsA,
            mode: kLedgerProtocolModeLegacy,
          );
          final pulled = await syncWorkspaceProtocolFromCloud(
            db: node.db,
            backendUrl: 'https://example-default-rtdb.firebaseio.com',
            workspaceId: wsA,
            idTokenProvider: () async => 'tok-member',
            client: client,
          );
          expect(pulled, equals(kLedgerProtocolModeV2Immutable));
          expect(
            await resolveWorkspaceLedgerProtocolMode(node.db, wsA),
            equals(kLedgerProtocolModeV2Immutable),
          );
          expect(
            await resolveWorkspaceLedgerProtocolMode(node.db, wsB),
            equals(kLedgerProtocolModeLegacy),
          );
        } finally {
          await _closeNode(node);
        }
      },
    );

    testWidgets(
      'DataHealthScreen preserves scroll across background invalidations, formats cashboxes cleanly, shows quarantine details, and handles v2_immutable toggle + immediate rollback',
      (tester) async {
        const wsId = 'ws_ui_polish';
        final node = (await tester.runAsync(
          () => _openNode('p5_ui_pol_', workspaceId: wsId, mode: 'host'),
        ))!;
        try {
          await tester.runAsync(() async {
            final nowIso = DateTime(2026, 3, 20).toIso8601String();
            await node.db.delete('warehouse_stocks');
            await node.db.delete('warehouses');
            final whId = await node.repo.ensureCanonicalMainWarehouseSynced();

            // صندوق مطابق (1 من 1).
            await node.db.insert('cashboxes', {
              'workspace_id': wsId,
              'name': 'الصندوق الرئيسي',
              'kind': CashboxKind.main.name,
              'currency': 'YER',
              'opening_balance': 500.0,
              'is_main': 1,
              'active': 1,
              'created_at': nowIso,
              'updated_at': nowIso,
            });

            // 12 صنفاً تأسيسياً لإطالة القائمة وإثبات ثبات التمرير.
            for (var i = 1; i <= 12; i++) {
              final itemId = await node.db.insert('items', {
                'workspace_id': wsId,
                'name': 'صنف اختبار #$i',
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
                'warehouse_id': whId,
                'item_id': itemId,
                'quantity': 5.0,
                'updated_at': nowIso,
              });
            }

            // سجل حجر صحي لعرض تفاصيله وزر المراجعة المباشر.
            await SyncQuarantineStore.ensureTable(node.db);
            await node.db.insert(SyncQuarantineStore.kTable, {
              'op_id': 'q-ui-1',
              'workspace_id': wsId,
              'device_id': 'dev-member',
              'entity_type': 'stockMove',
              'entity_id': '99',
              'op_type': 'create',
              'payload': jsonEncode({'name': 'صنف محجوز', 'quantity': 3}),
              'op_json': '{}',
              'reason': SyncQuarantineStore.kReasonMissingParentFk,
              'missing_parent_table': 'items',
              'missing_parent_id': '99',
              'details': 'بانتظار مزامنة الصنف الأب',
              'status': SyncQuarantineStore.kStatusFailedManual,
              'attempts': 10,
              'created_at': nowIso,
              'updated_at': nowIso,
            });

            // جهاز قديم أولاً للتحقق من تعطيل زر التفعيل تلقائياً.
            await node.db.insert(
              'devices',
              {
                'id': 'dev-owner',
                'workspace_id': wsId,
                'name': 'جهاز المدير',
                'platform': 'android',
                'app_version': '3.99.14+429',
                'last_seen_at': nowIso,
                'is_paired': 1,
                'is_owner': 1,
                'created_at': nowIso,
                'updated_at': nowIso,
              },
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
            await node.db.insert('devices', {
              'id': 'dev-old-ui',
              'workspace_id': wsId,
              'name': 'عضو قديم',
              'platform': 'android',
              'app_version': '3.99.9+420',
              'last_seen_at': nowIso,
              'is_paired': 1,
              'is_owner': 0,
              'created_at': nowIso,
              'updated_at': nowIso,
            });
          });

          tester.view.physicalSize = const Size(420, 720);
          tester.view.devicePixelRatio = 1.0;
          addTearDown(() {
            tester.view.resetPhysicalSize();
            tester.view.resetDevicePixelRatio();
          });

          final container = ProviderContainer(
            overrides: [
              repoProvider.overrideWithValue(node.repo),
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
          Future<void> drainAsync({Finder? untilFound}) async {
            for (var i = 0; i < 60; i++) {
              await tester.runAsync(() async {
                await Future<void>.delayed(const Duration(milliseconds: 40));
              });
              await tester.pump();
              final hasSpinner =
                  find.byType(CircularProgressIndicator).evaluate().isNotEmpty;
              if (!hasSpinner &&
                  (untilFound == null || untilFound.evaluate().isNotEmpty)) {
                break;
              }
            }
            await tester.pump(const Duration(milliseconds: 200));
            await tester.pump(const Duration(milliseconds: 200));
          }

          await drainAsync(untilFound: find.text('1 من 1'));

          // الصناديق تعرض «1 من 1» وتفاصيل الرصيد التأسيسي بدون دفتر ظاهرة.
          expect(find.text('1 من 1'), findsOneWidget);
          expect(
            find.textContaining('رصيد تأسيسي بلا دفتر حركات'),
            findsWidgets,
          );

          // التمرير للأسفل ثم إبطال المزوّدات بالخلفية: يجب ألا يرجع التمرير للأعلى.
          final scrollable = find.byType(Scrollable).first;
          await tester.drag(scrollable, const Offset(0, -450));
          await tester.pumpAndSettle();
          final pos = tester.state<ScrollableState>(scrollable).position.pixels;
          expect(pos, greaterThan(150));

          container.invalidate(isOwnerProvider);
          container.invalidate(workspaceModeProvider);
          await tester.pump();
          await drainAsync();
          expect(
            tester.state<ScrollableState>(scrollable).position.pixels,
            closeTo(pos, 1.0),
          );

          // قسم الحجر الصحي المجمّع مطوي افتراضياً مع زر المراجعة المباشر، وعند فتحه تظهر التفاصيل.
          final reviewBtn = find.text('مراجعة ومعالجة الحجر الصحي والمزامنة');
          await tester.scrollUntilVisible(reviewBtn, 200, scrollable: scrollable);
          await tester.pumpAndSettle();
          expect(find.textContaining('سجلات الحجر الصحي'), findsOneWidget);
          final expandBtn = find.text('عرض التفاصيل');
          expect(expandBtn, findsOneWidget);
          await tester.ensureVisible(expandBtn);
          await tester.pumpAndSettle();
          await tester.tap(expandBtn);
          await tester.pumpAndSettle();
          final detailFinder = find.textContaining('بانتظار مزامنة الصنف الأب');
          if (detailFinder.evaluate().isEmpty) {
            await tester.scrollUntilVisible(detailFinder, 150, scrollable: scrollable);
            await tester.pumpAndSettle();
          }
          expect(detailFinder, findsOneWidget);
          expect(reviewBtn, findsOneWidget);

          final enableBtn = find.text('تفعيل الوضع الموحّد السريع لهذه المنشأة');
          if (enableBtn.evaluate().isEmpty) {
            await tester.scrollUntilVisible(enableBtn, 150, scrollable: scrollable);
          }
          await tester.ensureVisible(enableBtn);
          await tester.pumpAndSettle();
          final enableWidget = tester.widget<FilledButton>(
            find.ancestor(
              of: enableBtn,
              matching: find.byWidgetPredicate((w) => w is FilledButton),
            ),
          );
          expect(enableWidget.onPressed, isNull);

          // تحديث الجهاز القديم إلى 3.99.14 وإعادة فحص الشاشة.
          await tester.runAsync(() async {
            await node.db.update(
              'devices',
              {'app_version': '3.99.14+429'},
              where: 'id = ?',
              whereArgs: ['dev-old-ui'],
            );
          });
          await tester.tap(find.byTooltip('تحديث الفحص'));
          await drainAsync();

          if (enableBtn.evaluate().isEmpty) {
            await tester.scrollUntilVisible(enableBtn, 150, scrollable: scrollable);
          }
          await tester.ensureVisible(enableBtn);
          await tester.pumpAndSettle();
          await tester.tap(enableBtn);
          await tester.pumpAndSettle();

          // حوار التحذير الإلزامي بالنص المحدد.
          expect(
            find.textContaining(
              'تأكد من تحديث جميع أجهزة المنشأة وعدم وجود جهاز على الإصدار الأقدم قبل التفعيل. '
              'يمكنك التراجع إلى الوضع المتوافق القديم في أي وقت.',
            ),
            findsOneWidget,
          );
          final rollbackBtn = find.text('التراجع الفوري إلى الوضع المتوافق القديم');
          await tester.tap(find.text('اعتماد وتفعيل الوضع الموحّد السريع'));
          await drainAsync(untilFound: rollbackBtn);
          expect(
            await tester.runAsync(
              () => resolveWorkspaceLedgerProtocolMode(node.db, wsId),
            ),
            equals(kLedgerProtocolModeV2Immutable),
          );

          // التراجع الفوري بضغطة واحدة إلى legacy_compatible.
          if (rollbackBtn.evaluate().isEmpty) {
            await tester.scrollUntilVisible(rollbackBtn, 150, scrollable: scrollable);
          }
          await tester.ensureVisible(rollbackBtn);
          await tester.pumpAndSettle();
          await tester.tap(rollbackBtn);
          await drainAsync(untilFound: enableBtn);
          expect(
            await tester.runAsync(
              () => resolveWorkspaceLedgerProtocolMode(node.db, wsId),
            ),
            equals(kLedgerProtocolModeLegacy),
          );

          // التحقق من فتح نافذة مراجعة الحجر الصحي عبر الزر المباشر.
          if (reviewBtn.evaluate().isEmpty) {
            await tester.scrollUntilVisible(reviewBtn, -150, scrollable: scrollable);
          }
          await tester.ensureVisible(reviewBtn);
          await tester.pumpAndSettle();
          await tester.tap(reviewBtn);
          await drainAsync(untilFound: find.byType(SyncResolutionDialog));
          expect(find.byType(SyncResolutionDialog), findsOneWidget);
        } finally {
          await tester.runAsync(() => _closeNode(node));
        }
      },
    );
  });
}
