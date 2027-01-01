import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/data/providers.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/services/data_health_service.dart';
import 'package:nexora_app/data/sync/ledger_protocol_sync.dart';
import 'package:nexora_app/data/sync/operation.dart';
import 'package:nexora_app/data/sync/sync_quarantine.dart';
import 'package:nexora_app/data/sync/sync_queue.dart';
import 'package:nexora_app/ui/data_health_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Future<({Directory tmp, String path, Database db, Repo repo})> _openNode(
  String prefix, {
  String workspaceId = 'ws_phase5_health',
  String mode = 'host',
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
  await repo.initSyncInfra();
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

  group('Phase 5 — Data Health Diagnostics (Read-Only)', () {
    test(
      'Strictly read-only: succeeds on readOnly SQLite handle even without sync_quarantine table',
      () async {
        const wsId = 'ws_p5_readonly';
        final node = await _openNode('p5_ro_', workspaceId: wsId);
        try {
          await node.db.delete('warehouse_stocks');
          await node.db.delete('warehouses');
          await node.repo.ensureCanonicalMainWarehouseSynced();
          await node.repo.saveItem(
            Item(
              name: 'سكر 10 كجم',
              buyPrice: 20,
              sellPrice: 28,
              quantity: 50,
              currency: 'YER',
              createdAt: DateTime(2026, 1, 1),
              updatedAt: DateTime(2026, 1, 1),
            ),
          );
          // إسقاط جدول الحجر الصحي للتأكد من أن الفحص لا ينشئ أي جدول (صفر DDL).
          await node.db.execute('DROP TABLE IF EXISTS ${SyncQuarantineStore.kTable}');

          final beforeVer =
              (await node.db.rawQuery('PRAGMA data_version')).first.values.first;
          final roDb = await databaseFactory.openDatabase(
            node.path,
            options: OpenDatabaseOptions(readOnly: true, singleInstance: false),
          );
          try {
            final report = await DataHealthService.inspectDatabase(
              roDb,
              workspaceId: wsId,
            );
            expect(report.isHealthy, isTrue);
            expect(report.inventory.itemsChecked, equals(1));
            expect(report.inventory.matchedPairsCount, equals(1));
            expect(report.inventory.mismatchedPairsCount, equals(0));
            expect(report.inventory.activeWarehousesCount, equals(1));
            expect(report.inventory.defaultWarehousesCount, equals(1));
            expect(report.inventory.hasDuplicateMainWarehouse, isFalse);
            expect(report.sync.quarantineCount, equals(0));
            expect(report.sync.protocolMode, equals(kLedgerProtocolModeLegacy));
          } finally {
            await roDb.close();
          }

          final afterVer =
              (await node.db.rawQuery('PRAGMA data_version')).first.values.first;
          expect(afterVer, equals(beforeVer));

          final qExists = await node.db.rawQuery(
            "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?",
            [SyncQuarantineStore.kTable],
          );
          expect(qExists, isEmpty);
        } finally {
          await _closeNode(node);
        }
      },
    );

    test(
      'Accurately counts matched/mismatched 3-layer stock invariants and detects duplicate main warehouse',
      () async {
        const wsId = 'ws_p5_inv';
        final node = await _openNode('p5_inv_', workspaceId: wsId);
        try {
          await node.db.delete('warehouse_stocks');
          await node.db.delete('warehouses');
          final mainWhId = await node.repo.ensureCanonicalMainWarehouseSynced();
          final now = DateTime(2026, 2, 1);

          final okItemId = await node.repo.saveItem(
            Item(
              name: 'أرز ممتاز',
              buyPrice: 10,
              sellPrice: 15,
              quantity: 40,
              currency: 'YER',
              createdAt: now,
              updatedAt: now,
            ),
          );
          final driftedItemId = await node.repo.saveItem(
            Item(
              name: 'زيت نباتي',
              buyPrice: 12,
              sellPrice: 18,
              quantity: 25,
              currency: 'YER',
              createdAt: now,
              updatedAt: now,
            ),
          );
          expect(okItemId, isPositive);

          // محاكاة انجراف في رصيد warehouse_stocks لصنف واحد فقط.
          await node.db.update(
            'warehouse_stocks',
            {'quantity': 19.0},
            where: 'item_id = ? AND warehouse_id = ?',
            whereArgs: [driftedItemId, mainWhId],
          );

          // إدراج مخزن رئيسي ثانٍ مكرر.
          await node.db.insert('warehouses', {
            'workspace_id': wsId,
            'name': 'المخزن الرئيسي المكرر',
            'is_default': 1,
            'active': 1,
            'created_at': now.toIso8601String(),
            'updated_at': now.toIso8601String(),
          });

          final report = await DataHealthService.inspectRepo(node.repo);
          expect(report.isHealthy, isFalse);
          expect(report.hasCriticalIssues, isTrue);

          expect(report.inventory.itemsChecked, equals(2));
          expect(report.inventory.warehousePairsChecked, equals(2));
          expect(report.inventory.matchedPairsCount, equals(1));
          expect(report.inventory.mismatchedPairsCount, equals(1));
          expect(report.inventory.itemTotalMismatchesCount, equals(1));

          final mismatch = report.inventory.mismatchedPairs.single;
          expect(mismatch.itemId, equals(driftedItemId));
          expect(mismatch.ledgerQty, closeTo(25.0, 0.0001));
          expect(mismatch.warehouseStockQty, closeTo(19.0, 0.0001));
          expect(mismatch.itemTotalQty, closeTo(25.0, 0.0001));
          expect(mismatch.warehouseSumQty, closeTo(19.0, 0.0001));

          expect(report.inventory.activeWarehousesCount, equals(2));
          expect(report.inventory.defaultWarehousesCount, equals(2));
          expect(report.inventory.hasDuplicateMainWarehouse, isTrue);
        } finally {
          await _closeNode(node);
        }
      },
    );

    test(
      'Verifies cashbox ledger balance and detects orphan cashbox moves',
      () async {
        const wsId = 'ws_p5_cash';
        final node = await _openNode('p5_cash_', workspaceId: wsId);
        try {
          final nowIso = DateTime(2026, 2, 10).toIso8601String();
          final boxId = await node.db.insert('cashboxes', {
            'workspace_id': wsId,
            'name': 'الصندوق الرئيسي',
            'kind': CashboxKind.main.name,
            'currency': 'YER',
            'opening_balance': 1000.0,
            'is_main': 1,
            'active': 1,
            'created_at': nowIso,
            'updated_at': nowIso,
          });
          await node.db.insert('cashbox_moves', {
            'workspace_id': wsId,
            'cashbox_id': boxId,
            'direction': 'in',
            'amount': 250.0,
            'currency': 'YER',
            'date': nowIso,
            'created_at': nowIso,
            'updated_at': nowIso,
          });
          await node.db.insert('cashbox_moves', {
            'workspace_id': wsId,
            'cashbox_id': boxId,
            'direction': 'out',
            'amount': 75.0,
            'currency': 'YER',
            'date': nowIso,
            'created_at': nowIso,
            'updated_at': nowIso,
          });

          final cleanReport = await DataHealthService.inspectRepo(node.repo);
          expect(cleanReport.cashboxes.cashboxesChecked, equals(1));
          expect(cleanReport.cashboxes.matchedCount, equals(1));
          expect(cleanReport.cashboxes.orphanMovesCount, equals(0));
          expect(cleanReport.cashboxes.isValid, isTrue);
          expect(
            cleanReport.cashboxes.items.single.ledgerBalance,
            closeTo(1175.0, 0.0001),
          );

          // إدراج حركة يتيمة لرصدها دون تعديل على البيانات أثناء الفحص.
          await node.db.execute('PRAGMA foreign_keys = OFF');
          await node.db.insert('cashbox_moves', {
            'workspace_id': wsId,
            'cashbox_id': 99999,
            'direction': 'in',
            'amount': 50.0,
            'currency': 'YER',
            'date': nowIso,
            'created_at': nowIso,
            'updated_at': nowIso,
          });
          await node.db.execute('PRAGMA foreign_keys = ON');

          final dirtyReport = await DataHealthService.inspectRepo(node.repo);
          expect(dirtyReport.cashboxes.isValid, isFalse);
          expect(dirtyReport.cashboxes.orphanMovesCount, equals(1));
          expect(dirtyReport.hasCriticalIssues, isTrue);
        } finally {
          await _closeNode(node);
        }
      },
    );

    test(
      'Detects pending/syncing/quarantine counts and outdated or unknown devices blocking v2_immutable',
      () async {
        const wsId = 'ws_p5_sync';
        final node = await _openNode('p5_sync_', workspaceId: wsId);
        try {
          final nowIso = DateTime(2026, 3, 1).toIso8601String();
          await node.db.insert(
            'sync_meta',
            {
              'key': 'ledger_protocol:$wsId',
              'value': kLedgerProtocolModeV2Immutable,
            },
            conflictAlgorithm: ConflictAlgorithm.replace,
          );

          // إضافة عمليات في الطابور (معلّقة، قيد الإرسال، ودردشة صامتة مستبعدة).
          final queue = SyncQueueOps(node.db);
          for (final entry in [
            ('op-p1', EntityKind.stockMove.name),
            ('op-s1', EntityKind.stockMove.name),
            ('op-chat', EntityKind.message.name),
          ]) {
            await node.db.insert('operations', {
              'id': entry.$1,
              'device_id': 'dev-owner',
              'workspace_id': wsId,
              'entity_type': entry.$2,
              'entity_id': entry.$1,
              'op_type': OpKind.create.name,
              'version': 1,
              'parent_op_id': '',
              'payload': '{}',
              'device_time': nowIso,
              'timestamp': nowIso,
              'is_synced': 0,
            });
          }
          await queue.enqueue('op-p1');
          final qSync = await queue.enqueue('op-s1');
          await queue.markSyncingBatch([qSync]);
          await queue.enqueue('op-chat');

          // إضافة سجل pending وسجل failed_manual في الحجر الصحي.
          await SyncQuarantineStore.ensureTable(node.db);
          for (final qRow in [
            ('q-op-1', 'pending'),
            ('q-op-2', SyncQuarantineStore.kStatusFailedManual),
          ]) {
            await node.db.insert(SyncQuarantineStore.kTable, {
              'op_id': qRow.$1,
              'workspace_id': wsId,
              'device_id': 'dev-old',
              'entity_type': 'stockMove',
              'entity_id': '1',
              'op_type': 'create',
              'payload': '{}',
              'op_json': '{}',
              'reason': SyncQuarantineStore.kReasonMissingParentFk,
              'status': qRow.$2,
              'created_at': nowIso,
              'updated_at': nowIso,
            });
          }

          // أجهزة: مالك حديث + جهاز قديم (3.99.10) يمنع تفعيل v2_immutable.
          await node.db.insert('devices', {
            'id': 'dev-owner',
            'workspace_id': wsId,
            'name': 'جهاز المدير',
            'platform': 'android',
            'app_version': '3.99.13+428',
            'last_seen_at': nowIso,
            'is_paired': 1,
            'is_owner': 1,
            'created_at': nowIso,
            'updated_at': nowIso,
          });
          await node.db.insert('devices', {
            'id': 'dev-old',
            'workspace_id': wsId,
            'name': 'جهاز عضو قديم',
            'platform': 'android',
            'app_version': '3.99.10+425',
            'last_seen_at': nowIso,
            'is_paired': 1,
            'is_owner': 0,
            'created_at': nowIso,
            'updated_at': nowIso,
          });

          final blocked = await DataHealthService.inspectRepo(node.repo);
          expect(blocked.sync.pendingCount, equals(1));
          expect(blocked.sync.syncingCount, equals(1));
          expect(blocked.sync.totalInFlightCount, equals(2));
          expect(blocked.sync.quarantineCount, equals(1));
          expect(blocked.sync.quarantineFailedManualCount, equals(1));
          expect(blocked.sync.protocolMode, equals(kLedgerProtocolModeV2Immutable));
          expect(blocked.sync.allDevicesReady, isFalse);
          expect(blocked.sync.isSingleOpActive, isFalse);
          expect(blocked.sync.outdatedDevices.map((d) => d.id), equals(['dev-old']));
          expect(blocked.hasCriticalIssues, isTrue);

          // جهاز بإصدار غير معروف (مثل عميل قديم almohaseb-v2) يجب أن يمنع أيضاً.
          await node.db.update(
            'devices',
            {'app_version': ''},
            where: 'id = ?',
            whereArgs: ['dev-old'],
          );
          final unknownVer = await DataHealthService.inspectRepo(node.repo);
          expect(unknownVer.sync.allDevicesReady, isFalse);
          expect(unknownVer.sync.isSingleOpActive, isFalse);
          expect(unknownVer.sync.outdatedDevices.length, equals(1));

          // بعد ترقية الجهاز القديم إلى >= 3.99.11 يصبح البروتوكول مفعّلاً فعلياً.
          await node.db.update(
            'devices',
            {'app_version': '3.99.11+426'},
            where: 'id = ?',
            whereArgs: ['dev-old'],
          );
          final ready = await DataHealthService.inspectRepo(node.repo);
          expect(ready.sync.allDevicesReady, isTrue);
          expect(ready.sync.isSingleOpActive, isTrue);
          expect(ready.sync.outdatedDevices, isEmpty);
        } finally {
          await _closeNode(node);
        }
      },
    );

    testWidgets(
      'DataHealthScreen restricts access for members and renders diagnostics for owner',
      (tester) async {
        const wsId = 'ws_p5_ui';
        final node = (await tester.runAsync(
          () => _openNode('p5_ui_', workspaceId: wsId, mode: 'host'),
        ))!;
        try {
          await tester.runAsync(() async {
            final nowIso = DateTime(2026, 3, 2).toIso8601String();
            await node.db.delete('warehouse_stocks');
            await node.db.delete('warehouses');
            await node.repo.ensureCanonicalMainWarehouseSynced();
            await node.db.insert('warehouses', {
              'workspace_id': wsId,
              'name': 'رئيسي مكرر',
              'is_default': 1,
              'active': 1,
              'created_at': nowIso,
              'updated_at': nowIso,
            });
            await node.db.insert('devices', {
              'id': 'dev-legacy',
              'workspace_id': wsId,
              'name': 'موبايل قديم',
              'platform': 'android',
              'app_version': '3.99.9+420',
              'last_seen_at': nowIso,
              'is_paired': 1,
              'is_owner': 0,
              'created_at': nowIso,
              'updated_at': nowIso,
            });
          });

          tester.view.physicalSize = const Size(1280, 2400);
          tester.view.devicePixelRatio = 1.0;
          addTearDown(() {
            tester.view.resetPhysicalSize();
            tester.view.resetDevicePixelRatio();
          });

          // 1. عضو غير مالك: يُمنع من الاطلاع.
          await tester.pumpWidget(
            ProviderScope(
              overrides: [
                repoProvider.overrideWithValue(node.repo),
                workspaceModeProvider.overrideWith((ref) async => 'member'),
                isOwnerProvider.overrideWith((ref) async => false),
              ],
              child: const MaterialApp(
                home: Directionality(
                  textDirection: TextDirection.rtl,
                  child: DataHealthScreen(),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(find.text('مخصص للمالك أو مدير المنشأة فقط'), findsOneWidget);

          // 2. المالك/المدير: يرى التنبيه الفوري وجاهزية الأجهزة.
          await tester.pumpWidget(
            ProviderScope(
              key: const ValueKey('owner_scope'),
              overrides: [
                repoProvider.overrideWithValue(node.repo),
                workspaceModeProvider.overrideWith((ref) async => 'host'),
                isOwnerProvider.overrideWith((ref) async => true),
              ],
              child: const MaterialApp(
                home: Directionality(
                  textDirection: TextDirection.rtl,
                  child: DataHealthScreen(key: ValueKey('owner_health')),
                ),
              ),
            ),
          );
          // انتظار اكتمال قراءة SQLite الحقيقية (sqflite_ffi) قبل pumpAndSettle لمنع التذبذب الزمني.
          for (var i = 0; i < 40; i++) {
            await tester.runAsync(() async {
              await Future<void>.delayed(const Duration(milliseconds: 100));
            });
            await tester.pump();
            if (find.textContaining('قراءة فقط 100%').evaluate().isNotEmpty) {
              break;
            }
          }
          await tester.pumpAndSettle();

          expect(find.textContaining('قراءة فقط 100%'), findsOneWidget);
          expect(find.textContaining('تنبيه فوري'), findsOneWidget);
          expect(find.textContaining('غير متوافق'), findsWidgets);
          expect(find.textContaining('موبايل قديم'), findsOneWidget);
        } finally {
          await tester.runAsync(() => _closeNode(node));
        }
      },
    );
  });
}
