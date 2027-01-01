import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/core/sfx.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/services/cashbox_ledger_service.dart';
import 'package:nexora_app/data/services/inventory_ledger_service.dart';
import 'package:nexora_app/data/services/sync_orchestration_service.dart';
import 'package:nexora_app/data/sync/apply_remote.dart';
import 'package:nexora_app/data/sync/conflict_resolver.dart';
import 'package:nexora_app/data/sync/operation.dart';
import 'package:nexora_app/data/sync/quarantine_presenter.dart';
import 'package:nexora_app/data/sync/sync_quarantine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  setUpAll(() {
    Sfx.setMuted(true);
  });

  Future<({Directory dir, Database db, Repo repo})> openNode(
    String prefix, {
    String wsId = 'WS-ROOT-01',
    String deviceId = 'DEV-OWNER',
    String workspaceMode = 'host',
  }) async {
    final dir = await Directory.systemTemp.createTemp('nexora_root_$prefix');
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
      {'key': 'workspaceMode', 'value': workspaceMode},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await db.insert(
      'sync_meta',
      {
        'key': 'ownerDeviceId',
        'value': workspaceMode == 'host' ? deviceId : 'DEV-OWNER',
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await repo.initSyncInfra();
    final now = DateTime.now().toIso8601String();
    await db.insert(
      'workspaces',
      {
        'id': wsId,
        'name': 'منشأة التدقيق الجذري',
        'owner_email': 'owner@root.test',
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
    await db.insert(
      'devices',
      {
        'id': deviceId,
        'workspace_id': wsId,
        'name': workspaceMode == 'host' ? 'جهاز المدير الرئيسي' : 'جهاز الفرع الأول',
        'platform': 'android',
        'app_version': '3.99.55+472',
        'is_owner': workspaceMode == 'host' ? 1 : 0,
        'is_paired': 1,
        'last_seen_at': now,
        'created_at': now,
        'updated_at': now,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    return (dir: dir, db: db, repo: repo);
  }

  Future<void> closeNode(({Directory dir, Database db, Repo repo}) env) async {
    if (env.db.isOpen) {
      await env.db.close().timeout(const Duration(seconds: 5), onTimeout: () {});
    }
    if (env.dir.existsSync()) {
      await env.dir.delete(recursive: true);
    }
  }

  group('Root Sync, Cashbox Auto-Reconcile, Sold-Out Ledger & Disclosure', () {
    test(
      'Cashbox autoReconcileWorkspace backfills unlinked tx and deduplicates by (workspace_id, tx_id)',
      () async {
        final owner = await openNode('cb_owner');
        final peer = await openNode(
          'cb_peer',
          deviceId: 'DEV-MEMBER',
          workspaceMode: 'member',
        );
        try {
          final now = DateTime.now().toIso8601String();
          for (final db in [owner.db, peer.db]) {
            await db.insert('cashboxes', {
              'id': 1,
              'workspace_id': 'WS-ROOT-01',
              'name': 'الصندوق الرئيسي',
              'kind': 'drawer',
              'currency': 'YER',
              'opening_balance': 0,
              'is_main': 1,
              'active': 1,
              'created_at': now,
              'updated_at': now,
              'deleted_at': '',
            });
            await db.insert('transactions', {
              'id': 501,
              'workspace_id': 'WS-ROOT-01',
              'type': 'revenue',
              'amount': 2500.0,
              'currency': 'YER',
              'description': 'مبيعات نقدية يومية',
              'date': now,
              'created_at': now,
              'updated_at': now,
              'status': 'done',
              'deleted_at': '',
            });
          }

          // على جهاز العضو قد يكون قد تولّد حركة صندوق محلية بمعرف مختلف لنفس tx_id = 501
          await peer.db.insert('cashbox_moves', {
            'id': 9001,
            'workspace_id': 'WS-ROOT-01',
            'cashbox_id': 1,
            'direction': 'in',
            'amount': 2500.0,
            'currency': 'YER',
            'tx_id': 501,
            'description': 'استعادة تلقائية',
            'date': now,
            'created_at': now,
            'updated_at': now,
            'deleted_at': '',
          });

          // عند المدير: المطابقة التلقائية تولّد حركة الصندوق وتجهز عملية المزامنة
          final res = await CashboxLedgerService.autoReconcileWorkspace(
            owner.repo,
          );
          expect(res.createdMovesCount, equals(1));

          final ownerOps = await owner.db.query(
            'operations',
            where: "entity_type = 'cashboxMove'",
          );
          expect(ownerOps, isNotEmpty);

          // تطبيق نفس عملية المزامنة على جهاز العضو لا يضاعف الحركة لأن (workspace_id, tx_id=501) موجود مسبقاً
          final rawOp = ownerOps.first;
          final remoteOp = SyncOperation(
            id: '${rawOp['id']}',
            deviceId: '${rawOp['device_id']}',
            workspaceId: '${rawOp['workspace_id']}',
            userId: null,
            entityType: EntityKind.cashboxMove,
            entityId: '${rawOp['entity_id']}',
            opType: OpKind.create,
            version: 1,
            parentOpId: '',
            payload: Map<String, Object?>.from(
              jsonDecode('${rawOp['payload']}') as Map,
            ),
            deviceTime: now,
            timestamp: now,
          );
          await peer.db.transaction((txn) async {
            await peer.repo.applyRemoteOperation(
              txn,
              remoteOp,
              ConflictResolver(),
            );
          });

          final peerMoves = await peer.db.query(
            'cashbox_moves',
            where: "tx_id = 501 AND COALESCE(TRIM(deleted_at), '') = ''",
          );
          expect(peerMoves, hasLength(1));
        } finally {
          await closeNode(owner);
          await closeNode(peer);
        }
      },
    );

    test(
      'baselineCurrentInventoryAsTruth fixes sold-out (-1 / 0 / 0) item to 0 / 0 / 0',
      () async {
        final env = await openNode('baseline_zero');
        try {
          final now = DateTime.now().toIso8601String();
          await env.db.insert('items', {
            'id': 77,
            'workspace_id': 'WS-ROOT-01',
            'name': 'صنف نافد صفر',
            'sku': 'ZERO-77',
            'unit': 'حبة',
            'quantity': 0.0,
            'buy_price': 100.0,
            'sell_price': 150.0,
            'currency': 'YER',
            'created_at': now,
            'updated_at': now,
            'is_deleted': 0,
            'deleted_at': '',
          });
          await env.db.insert('warehouse_stocks', {
            'id': 7701,
            'workspace_id': 'WS-ROOT-01',
            'warehouse_id': 1,
            'item_id': 77,
            'quantity': 0.0,
            'updated_at': now,
          });
          // حركة بيع سالبة (-1) بدون رصيد افتتاحي تجعل الدفتر = -1 بينما المخزن = 0 والصنف = 0
          await env.db.insert('stock_moves', {
            'id': 77001,
            'workspace_id': 'WS-ROOT-01',
            'item_id': 77,
            'warehouse_id': 1,
            'kind': 'sale',
            'quantity': -1.0,
            'unit_price': 150.0,
            'date': now,
            'created_at': now,
            'deleted_at': '',
          });

          final beforeHealth = await InventoryLedgerService.inspectDetailedHealth(
            env.db,
            workspaceId: 'WS-ROOT-01',
          );
          expect(beforeHealth.isValid, isFalse);
          expect(beforeHealth.ledgerVsBalancedMismatchPairs, isNotEmpty);

          final fixedCount = await env.repo.baselineCurrentInventoryAsTruth(
            createSafetySnapshot: false,
          );
          expect(fixedCount, equals(1));

          final afterHealth = await InventoryLedgerService.inspectDetailedHealth(
            env.db,
            workspaceId: 'WS-ROOT-01',
          );
          expect(afterHealth.isValid, isTrue);
          expect(afterHealth.ledgerVsBalancedMismatchPairs, isEmpty);
          expect(afterHealth.criticalWarehouseVsItemPairs, isEmpty);

          final itemAfter = (await env.db.query(
            'items',
            where: 'id = 77',
          ))
              .first;
          expect((itemAfter['quantity'] as num).toDouble(), equals(0.0));
        } finally {
          await closeNode(env);
        }
      },
    );

    test(
      'deleteItem and restoreFromTrash cascade stock_moves and warehouse_stocks without orphans',
      () async {
        final env = await openNode('item_delete_restore');
        try {
          final now = DateTime.now();
          final itemId = await env.repo.saveItem(
            Item(
              name: 'أوغمنتين 1جم',
              sku: 'AUG-1G',
              unit: 'باكت',
              quantity: 5.0,
              buyPrice: 400.0,
              sellPrice: 550.0,
              createdAt: now,
              updatedAt: now,
            ),
          );

          final activeMovesBefore = await env.db.query(
            'stock_moves',
            where: "item_id = ? AND COALESCE(TRIM(deleted_at), '') = ''",
            whereArgs: [itemId],
          );
          expect(activeMovesBefore, isNotEmpty);

          await env.repo.deleteItem(itemId);

          final activeMovesAfterDelete = await env.db.query(
            'stock_moves',
            where: "item_id = ? AND COALESCE(TRIM(deleted_at), '') = ''",
            whereArgs: [itemId],
          );
          final whStocksAfterDelete = await env.db.query(
            'warehouse_stocks',
            where: 'item_id = ?',
            whereArgs: [itemId],
          );
          expect(activeMovesAfterDelete, isEmpty);
          expect(whStocksAfterDelete, isEmpty);

          final healthAfterDelete =
              await InventoryLedgerService.inspectDetailedHealth(
            env.db,
            workspaceId: 'WS-ROOT-01',
          );
          expect(healthAfterDelete.totalOrphanMovesCount, equals(0));

          final trashRows = await env.db.query(
            'trash',
            where: "store = 'items'",
            orderBy: 'id DESC',
            limit: 1,
          );
          expect(trashRows, isNotEmpty);
          await env.repo.restoreFromTrash((trashRows.first['id'] as num).toInt());

          final activeMovesAfterRestore = await env.db.query(
            'stock_moves',
            where: "item_id = ? AND COALESCE(TRIM(deleted_at), '') = ''",
            whereArgs: [itemId],
          );
          final whStocksAfterRestore = await env.db.query(
            'warehouse_stocks',
            where: 'item_id = ?',
            whereArgs: [itemId],
          );
          expect(activeMovesAfterRestore, isNotEmpty);
          expect(whStocksAfterRestore, isNotEmpty);
        } finally {
          await closeNode(env);
        }
      },
    );

    test(
      'SyncOpEnricher + inspectReadOnlyHealth disclose full Arabic item/warehouse/device details',
      () async {
        final env = await openNode('disclosure');
        try {
          final now = DateTime.now();
          await env.repo.setSetting(
            'cloudBackendUrl',
            'https://example-root-test.firebaseio.com',
          );
          final itemId = await env.repo.saveItem(
            Item(
              name: 'بنادول إكسترا',
              sku: 'PAN-EXT',
              unit: 'شريط',
              quantity: 12.0,
              buyPrice: 200.0,
              sellPrice: 300.0,
              createdAt: now,
              updatedAt: now,
            ),
          );
          await env.repo.addStockMove(
            StockMove(
              itemId: itemId,
              kind: StockKind.purchase,
              quantity: 5.0,
              unitPrice: 200.0,
              warehouseId: 1,
              date: now.add(const Duration(minutes: 1)),
              createdAt: now.add(const Duration(minutes: 1)),
            ),
          );

          final unsynced = await env.repo.getUnsyncedOperationsWithDetails();
          expect(unsynced, isNotEmpty);
          final stockMoveOp = unsynced.firstWhere(
            (r) => r['entity_type'] == 'stockMove',
          );
          expect(
            '${stockMoveOp['__enriched_summary'] ?? ''}',
            contains('بنادول إكسترا'),
          );
          expect(
            '${stockMoveOp['__enriched_details_text'] ?? ''}',
            contains('المخزن الرئيسي'),
          );
          expect(
            '${stockMoveOp['__enriched_details_text'] ?? ''}',
            contains('شراء / توريد فاتورة'),
          );

          // عزل عملية بحمولة رقمية مجردة (مثل stockMove برقم صنف ومخزن فقط) والتحقق من الإفصاح العربي في الحجر
          await env.db.transaction((txn) async {
            await SyncQuarantineStore.quarantineOp(
              txn,
              op: SyncOperation(
                id: 'op_q_disclosure_1',
                deviceId: 'DEV-OWNER',
                workspaceId: 'WS-ROOT-01',
                userId: null,
                entityType: EntityKind.stockMove,
                entityId: '99123',
                opType: OpKind.create,
                version: 1,
                parentOpId: '',
                payload: {
                  'id': 99123,
                  'workspace_id': 'WS-ROOT-01',
                  'item_id': itemId,
                  'warehouse_id': 1,
                  'kind': 'sale',
                  'quantity': -2,
                  'unit_price': 300,
                },
                deviceTime: now.toIso8601String(),
                timestamp: now.toIso8601String(),
              ),
              reason: SyncQuarantineStore.kReasonMissingParentFk,
              missingParentTable: 'warehouses',
              missingParentId: '1',
              details: 'Missing parent row in warehouses',
            );
          });

          final snap = await SyncOrchestrationService.inspectReadOnlyHealth(
            env.db,
            workspaceId: 'WS-ROOT-01',
          );
          expect(snap.quarantineEntries, isNotEmpty);
          final qEntry = snap.quarantineEntries.first;
          expect(qEntry.summary, contains('بنادول إكسترا'));
          expect(qEntry.summary, contains('بيع / صرف فاتورة'));
          expect(qEntry.deviceName, equals('جهاز المدير الرئيسي'));
          expect(qEntry.enrichedDetails, contains('المخزن الرئيسي'));

          final grouped = QuarantinePresenter.groupEntries(snap.quarantineEntries);
          expect(grouped, hasLength(1));
          expect(grouped.first.summary, contains('بنادول إكسترا'));
          expect(grouped.first.deviceName, equals('جهاز المدير الرئيسي'));
          expect(grouped.first.localizedDetails, contains('المخزن الرئيسي'));
        } finally {
          await closeNode(env);
        }
      },
    );
  });
}
