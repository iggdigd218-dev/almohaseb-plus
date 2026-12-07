import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/core/sfx.dart';
import 'package:nexora_app/core/theme.dart';
import 'package:nexora_app/data/providers.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/sync/apply_remote.dart';
import 'package:nexora_app/data/sync/conflict_resolver.dart';
import 'package:nexora_app/data/sync/device_id.dart';
import 'package:nexora_app/data/sync/operation.dart';
import 'package:nexora_app/data/sync/sync_engine.dart';
import 'package:nexora_app/data/sync/sync_queue.dart';
import 'package:nexora_app/ui/item_stock_history.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _TrackingCloudTransport implements SyncTransport {
  @override
  String get targetId => SyncTarget.cloud;

  int inFlight = 0;
  int maxObservedInFlight = 0;
  final List<String> pushedOpIds = [];

  @override
  Future<void> push(SyncOperation op) async {
    inFlight++;
    if (inFlight > maxObservedInFlight) {
      maxObservedInFlight = inFlight;
    }
    pushedOpIds.add(op.id);
    await Future<void>.delayed(const Duration(milliseconds: 25));
    inFlight--;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  final now = DateTime(2026, 12, 6, 10, 0);

  Future<({Directory tmp, Database db, Repo repo})> openTestRepo(
    String prefix,
  ) async {
    Sfx.setMuted(true);
    SharedPreferences.setMockInitialValues({});
    final tmp = await Directory.systemTemp.createTemp(prefix);
    final db = await databaseFactory.openDatabase('${tmp.path}/hist.db');
    await AppDatabase.createSchema(db);

    final repo = Repo(databaseProvider: () async => db);
    await repo.setSetting('sync.deviceId', 'DEV-HIST-1');
    await setDeviceName(repo, 'كاشير الصالة');
    await repo.initSyncInfra();

    final nowIso = now.toIso8601String();
    await db.insert(
      'users',
      {
        'id': 1,
        'name': 'المدير العام',
        'role': 'admin',
        'permissions': '',
        'is_me': 1,
        'active': 1,
        'created_at': nowIso,
        'updated_at': nowIso,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await db.update(
      'devices',
      {'user_id': 1, 'is_owner': 1, 'name': 'كاشير الصالة'},
      where: 'id = ?',
      whereArgs: ['DEV-HIST-1'],
    );
    return (tmp: tmp, db: db, repo: repo);
  }

  group('Stock history repository logic', () {
    late Directory tmp;
    late Database db;
    late Repo repo;

    setUp(() async {
      final res = await openTestRepo('nexora_stock_hist_');
      tmp = res.tmp;
      db = res.db;
      repo = res.repo;
    });

    tearDown(() async {
      ApplyRemoteOp.clearSnapshotAppliedMoveIds();
      await db.close();
      await tmp.delete(recursive: true);
    });

    test(
      'addStockMove inside txn does not deadlock, records device_name, and computes exact opening/adjust/running balance',
      () async {
        final itemId = await repo.saveItem(
          Item(
            name: 'سكر أبيض',
            unit: 'كيس',
            buyPrice: 100,
            sellPrice: 120,
            quantity: 10,
            createdAt: now,
            updatedAt: now,
          ),
        );

        // 1) شراء +5 => الرصيد 15
        await repo.addStockMove(StockMove(
          itemId: itemId,
          kind: StockKind.purchase,
          quantity: 5,
          unitPrice: 100,
          date: now.add(const Duration(minutes: 1)),
          createdAt: now.add(const Duration(minutes: 1)),
        ));

        // 2) بيع -3 => الرصيد 12
        await repo.addStockMove(StockMove(
          itemId: itemId,
          kind: StockKind.sale,
          quantity: 3,
          unitPrice: 120,
          date: now.add(const Duration(minutes: 2)),
          createdAt: now.add(const Duration(minutes: 2)),
        ));

        // 3) جرد/تسوية بالخفض إلى 8 (الفارق الفعلي -4 وليس +8)
        await repo.addStockMove(StockMove(
          itemId: itemId,
          kind: StockKind.adjust,
          quantity: 8,
          notes: 'جرد فعلي',
          date: now.add(const Duration(minutes: 3)),
          createdAt: now.add(const Duration(minutes: 3)),
        ));

        // 4) مرتجع +2 => الرصيد 10
        await repo.addStockMove(StockMove(
          itemId: itemId,
          kind: StockKind.ret,
          quantity: 2,
          unitPrice: 120,
          date: now.add(const Duration(minutes: 4)),
          createdAt: now.add(const Duration(minutes: 4)),
        ));

        // 5) حركة محذوفة منطقياً (soft-deleted) يجب استبعادها من السجل والرصيد
        await db.insert('stock_moves', {
          'id': 999999,
          'workspace_id': 'default',
          'item_id': itemId,
          'kind': 'sale',
          'quantity': 50,
          'unit_price': 120,
          'notes': 'محذوفة',
          'date': now.add(const Duration(minutes: 5)).toIso8601String(),
          'deleted_at': now.add(const Duration(minutes: 6)).toIso8601String(),
          'created_at': now.add(const Duration(minutes: 5)).toIso8601String(),
        });

        final opRows = await db.query(
          'operations',
          where: "entity_type = 'stockMove'",
          orderBy: 'id ASC',
        );
        expect(opRows, hasLength(4));
        final firstPayload =
            jsonDecode('${opRows.first['payload']}') as Map<String, dynamic>;
        expect(firstPayload['device_name'], 'كاشير الصالة');

        final history = await repo.stockMoveHistory(itemId);
        expect(history, hasLength(5));

        expect(history[0].isOpening, isTrue);
        expect(history[0].quantity, 10);
        expect(history[0].runningQty, 10);
        expect(history[0].delta, 0);

        expect(history[1].kind, StockKind.purchase);
        expect(history[1].delta, 5);
        expect(history[1].runningQty, 15);
        expect(history[1].deviceName, 'كاشير الصالة');

        expect(history[2].kind, StockKind.sale);
        expect(history[2].delta, -3);
        expect(history[2].runningQty, 12);

        expect(history[3].kind, StockKind.adjust);
        expect(history[3].quantity, 8);
        expect(history[3].delta, -4);
        expect(history[3].runningQty, 8);

        expect(history[4].kind, StockKind.ret);
        expect(history[4].delta, 2);
        expect(history[4].runningQty, 10);
      },
    );

    test(
      'stockMoveHistory recovers opening qty when item create operation is absent',
      () async {
        final itemId = await repo.saveItem(
          Item(
            name: 'شاي أحمر',
            unit: 'علبة',
            quantity: 25,
            createdAt: now,
            updatedAt: now,
          ),
        );
        await db.delete(
          'operations',
          where: "entity_type = 'item' AND entity_id = ?",
          whereArgs: ['$itemId'],
        );

        final historyNoMoves = await repo.stockMoveHistory(itemId);
        expect(historyNoMoves, hasLength(1));
        expect(historyNoMoves.first.isOpening, isTrue);
        expect(historyNoMoves.first.runningQty, 25);

        await repo.addStockMove(StockMove(
          itemId: itemId,
          kind: StockKind.sale,
          quantity: 5,
          date: now.add(const Duration(minutes: 1)),
          createdAt: now.add(const Duration(minutes: 1)),
        ));
        await db.delete(
          'operations',
          where: "entity_type = 'item' AND entity_id = ?",
          whereArgs: ['$itemId'],
        );

        final historyWithMove = await repo.stockMoveHistory(itemId);
        expect(historyWithMove, hasLength(2));
        expect(historyWithMove[0].isOpening, isTrue);
        expect(historyWithMove[0].runningQty, 25);
        expect(historyWithMove[1].runningQty, 20);
      },
    );

    test(
      'stock_moves composite indexes exist on createSchema and ensureLatestColumns',
      () async {
        final rows = await db.rawQuery(
          "SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = 'stock_moves'",
        );
        final names = rows.map((r) => '${r['name'] ?? ''}').toSet();
        expect(names, contains('idx_stock_item'));
        expect(names, contains('idx_stock_moves_item_date'));
        expect(names, contains('idx_stock_moves_item_del'));

        await db.execute('DROP INDEX IF EXISTS idx_stock_moves_item_date');
        await db.execute('DROP INDEX IF EXISTS idx_stock_moves_item_del');
        await AppDatabase.ensureLatestColumns(db);

        final healed = await db.rawQuery(
          "SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = 'stock_moves'",
        );
        final healedNames = healed.map((r) => '${r['name'] ?? ''}').toSet();
        expect(healedNames, contains('idx_stock_moves_item_date'));
        expect(healedNames, contains('idx_stock_moves_item_del'));
      },
    );

    test(
      'stockMoves and inventorySummary exclude soft-deleted moves and map returnIn',
      () async {
        expect(StockKind.fromCode('returnIn'), StockKind.ret);
        final itemId = await repo.saveItem(
          Item(
            name: 'زيت ذرة',
            unit: 'عبوة',
            buyPrice: 40,
            sellPrice: 60,
            quantity: 10,
            createdAt: now,
            updatedAt: now,
          ),
        );
        await repo.addStockMove(StockMove(
          itemId: itemId,
          kind: StockKind.sale,
          quantity: 2,
          unitPrice: 60,
          date: now,
          createdAt: now,
        ));
        await db.insert('stock_moves', {
          'item_id': itemId,
          'kind': 'sale',
          'quantity': 5,
          'unit_price': 60,
          'notes': 'محذوفة',
          'date': now.toIso8601String(),
          'deleted_at': now.toIso8601String(),
          'created_at': now.toIso8601String(),
        });

        final activeMoves = await repo.stockMoves(itemId: itemId);
        expect(activeMoves, hasLength(1));
        expect(activeMoves.first.quantity, 2);

        final allMoves =
            await repo.stockMoves(itemId: itemId, includeDeleted: true);
        expect(allMoves, hasLength(2));

        final summary = await repo.inventorySummary();
        expect(summary['sales'], 120);
        expect(summary['realised'], 40);
      },
    );

    test(
      'applyRemoteOperation prevents double-reversal on duplicate stockMove delete_, skips delta on deleted insert, and restores delta symmetrically',
      () async {
        final itemId = await repo.saveItem(
          Item(
            name: 'بن يمني',
            unit: 'كيس',
            buyPrice: 200,
            sellPrice: 250,
            quantity: 10,
            createdAt: now,
            updatedAt: now,
          ),
        );
        final resolver = ConflictResolver();
        const moveId = 778899;

        // 1) إدراج حركة بيع عن بُعد (-3 => الرصيد 7)
        await db.transaction((txn) async {
          final ok = await repo.applyRemoteOperation(
            txn,
            SyncOperation(
              id: 'op-sm-create-1',
              deviceId: 'PEER-1',
              workspaceId: 'default',
              userId: 1,
              entityType: EntityKind.stockMove,
              entityId: '$moveId',
              opType: OpKind.create,
              version: 1,
              parentOpId: '',
              payload: {
                'id': moveId,
                'item_id': itemId,
                'kind': 'sale',
                'quantity': 3,
                'unit_price': 250,
                'date': now.toIso8601String(),
                'created_at': now.toIso8601String(),
              },
              deviceTime: now.toIso8601String(),
              timestamp: now.toIso8601String(),
            ),
            resolver,
          );
          expect(ok, isTrue);
        });
        expect((await repo.items()).firstWhere((i) => i.id == itemId).quantity, 7);

        // 2) حذف الحركة الأولى يعكس الأثر (+3 => الرصيد 10) ويسجّل deleted_at
        final delTime1 = now.add(const Duration(minutes: 1)).toIso8601String();
        await db.transaction((txn) async {
          final ok = await repo.applyRemoteOperation(
            txn,
            SyncOperation(
              id: 'op-sm-del-1',
              deviceId: 'PEER-1',
              workspaceId: 'default',
              userId: 1,
              entityType: EntityKind.stockMove,
              entityId: '$moveId',
              opType: OpKind.delete_,
              version: 2,
              parentOpId: '',
              payload: {'id': moveId},
              deviceTime: delTime1,
              timestamp: delTime1,
            ),
            resolver,
          );
          expect(ok, isTrue);
        });
        expect((await repo.items()).firstWhere((i) => i.id == itemId).quantity, 10);

        // 3) حذف ثانٍ متزامن للحركة المحذوفة مسبقاً (op.id مختلف) لا يعكس الرصيد مرة أخرى
        final delTime2 = now.add(const Duration(minutes: 2)).toIso8601String();
        await db.transaction((txn) async {
          final ok = await repo.applyRemoteOperation(
            txn,
            SyncOperation(
              id: 'op-sm-del-2',
              deviceId: 'PEER-2',
              workspaceId: 'default',
              userId: 1,
              entityType: EntityKind.stockMove,
              entityId: '$moveId',
              opType: OpKind.delete_,
              version: 3,
              parentOpId: '',
              payload: {'id': moveId},
              deviceTime: delTime2,
              timestamp: delTime2,
            ),
            resolver,
          );
          expect(ok, isTrue);
        });
        expect((await repo.items()).firstWhere((i) => i.id == itemId).quantity, 10);

        // 4) استعادة الحركة المحذوفة منطقياً يعيد تطبيق أثرها مرة واحدة (-3 => الرصيد 7)
        final resTime = now.add(const Duration(minutes: 3)).toIso8601String();
        await db.transaction((txn) async {
          final ok = await repo.applyRemoteOperation(
            txn,
            SyncOperation(
              id: 'op-sm-restore-1',
              deviceId: 'PEER-1',
              workspaceId: 'default',
              userId: 1,
              entityType: EntityKind.stockMove,
              entityId: '$moveId',
              opType: OpKind.restore,
              version: 4,
              parentOpId: '',
              payload: {'id': moveId},
              deviceTime: resTime,
              timestamp: resTime,
            ),
            resolver,
          );
          expect(ok, isTrue);
        });
        expect((await repo.items()).firstWhere((i) => i.id == itemId).quantity, 7);

        // 5) إدراج حركة محذوفة مسبقاً (deleted_at غير فارغ) لا يغيّر الرصيد
        const deadMoveId = 778900;
        final deadTime = now.add(const Duration(minutes: 4)).toIso8601String();
        await db.transaction((txn) async {
          final ok = await repo.applyRemoteOperation(
            txn,
            SyncOperation(
              id: 'op-sm-dead-upd-1',
              deviceId: 'PEER-2',
              workspaceId: 'default',
              userId: 1,
              entityType: EntityKind.stockMove,
              entityId: '$deadMoveId',
              opType: OpKind.update,
              version: 2,
              parentOpId: '',
              payload: {
                'id': deadMoveId,
                'item_id': itemId,
                'kind': 'sale',
                'quantity': 4,
                'deleted_at': deadTime,
                'date': deadTime,
                'created_at': deadTime,
              },
              deviceTime: deadTime,
              timestamp: deadTime,
            ),
            resolver,
          );
          expect(ok, isTrue);
        });
        expect((await repo.items()).firstWhere((i) => i.id == itemId).quantity, 7);

        // 6) تعديل كمية حركة بيع قائمة من 3 إلى 5 يخصم الفارق الصافي (-2 => الرصيد 5)
        final updTime1 = now.add(const Duration(minutes: 5)).toIso8601String();
        await db.transaction((txn) async {
          final ok = await repo.applyRemoteOperation(
            txn,
            SyncOperation(
              id: 'op-sm-upd-qty-1',
              deviceId: 'PEER-1',
              workspaceId: 'default',
              userId: 1,
              entityType: EntityKind.stockMove,
              entityId: '$moveId',
              opType: OpKind.update,
              version: 5,
              parentOpId: '',
              payload: {
                'id': moveId,
                'item_id': itemId,
                'kind': 'sale',
                'quantity': 5,
              },
              deviceTime: updTime1,
              timestamp: updTime1,
            ),
            resolver,
          );
          expect(ok, isTrue);
        });
        expect((await repo.items()).firstWhere((i) => i.id == itemId).quantity, 5);

        // 7) تعديل بيانات وصفية فقط على نفس الحركة دون تغيير الكمية لا يمس الرصيد
        final updTime2 = now.add(const Duration(minutes: 6)).toIso8601String();
        await db.transaction((txn) async {
          final ok = await repo.applyRemoteOperation(
            txn,
            SyncOperation(
              id: 'op-sm-upd-meta-1',
              deviceId: 'PEER-1',
              workspaceId: 'default',
              userId: 1,
              entityType: EntityKind.stockMove,
              entityId: '$moveId',
              opType: OpKind.update,
              version: 6,
              parentOpId: '',
              payload: {
                'id': moveId,
                'notes': 'ملاحظة محدثة',
              },
              deviceTime: updTime2,
              timestamp: updTime2,
            ),
            resolver,
          );
          expect(ok, isTrue);
        });
        expect((await repo.items()).firstWhere((i) => i.id == itemId).quantity, 5);
      },
    );

    test(
      'returnIn legacy remote stockMove applies positive delta on create and reverses on delete_',
      () async {
        final itemId = await repo.saveItem(
          Item(
            name: 'شاي عدني',
            unit: 'علبة',
            buyPrice: 50,
            sellPrice: 80,
            quantity: 10,
            createdAt: now,
            updatedAt: now,
          ),
        );
        final resolver = ConflictResolver();
        const moveId = 889011;
        final ts = now.toIso8601String();

        await db.transaction((txn) async {
          final ok = await repo.applyRemoteOperation(
            txn,
            SyncOperation(
              id: 'op-sm-retin-create',
              deviceId: 'PEER-1',
              workspaceId: 'default',
              userId: 1,
              entityType: EntityKind.stockMove,
              entityId: '$moveId',
              opType: OpKind.create,
              version: 1,
              parentOpId: '',
              payload: {
                'id': moveId,
                'item_id': itemId,
                'kind': 'returnIn',
                'quantity': 4,
                'unit_price': 80,
                'date': ts,
                'created_at': ts,
              },
              deviceTime: ts,
              timestamp: ts,
            ),
            resolver,
          );
          expect(ok, isTrue);
        });
        expect((await repo.items()).firstWhere((i) => i.id == itemId).quantity, 14);

        final delTs = now.add(const Duration(minutes: 2)).toIso8601String();
        await db.transaction((txn) async {
          final ok = await repo.applyRemoteOperation(
            txn,
            SyncOperation(
              id: 'op-sm-retin-del',
              deviceId: 'PEER-1',
              workspaceId: 'default',
              userId: 1,
              entityType: EntityKind.stockMove,
              entityId: '$moveId',
              opType: OpKind.delete_,
              version: 2,
              parentOpId: '',
              payload: {'id': moveId},
              deviceTime: delTs,
              timestamp: delTs,
            ),
            resolver,
          );
          expect(ok, isTrue);
        });
        expect((await repo.items()).firstWhere((i) => i.id == itemId).quantity, 10);
      },
    );

    test(
      'stub-item __from_stock_move prevents double delta within pull and clearSnapshotAppliedMoveIds isolates batches',
      () async {
        final nowIso = now.toIso8601String();
        const stubItemId = 990100;
        const move1Id = 990101;
        const move2Id = 990102;
        await db.insert('items', {
          'id': stubItemId,
          'name': 'صنف',
          'unit': 'قطعة',
          'buy_price': 0.0,
          'sell_price': 0.0,
          'quantity': 0.0,
          'created_at': nowIso,
          'updated_at': nowIso,
        });
        final resolver = ConflictResolver();

        // 1) تطبيق لقطة الصنف اليتيم من رفقة حركة المخزون (quantity = 12)
        await db.transaction((txn) async {
          final ok = await repo.applyRemoteOperation(
            txn,
            SyncOperation(
              id: 'op-stub-item-1',
              deviceId: 'PEER-1',
              workspaceId: 'ws-alpha',
              userId: 1,
              entityType: EntityKind.item,
              entityId: '$stubItemId',
              opType: OpKind.update,
              version: 1,
              parentOpId: '',
              payload: {
                'id': stubItemId,
                'name': 'صنف يتيم',
                'quantity': 12.0,
                '__from_stock_move': move1Id,
                'updated_at': nowIso,
              },
              deviceTime: nowIso,
              timestamp: nowIso,
            ),
            resolver,
          );
          expect(ok, isTrue);
        });

        // 2) وصول حركة المخزون المرافقة في نفس الدفعة لا يضاعف الكمية (تبقى 12)
        await db.transaction((txn) async {
          final ok = await repo.applyRemoteOperation(
            txn,
            SyncOperation(
              id: 'op-stub-move-1',
              deviceId: 'PEER-1',
              workspaceId: 'ws-alpha',
              userId: 1,
              entityType: EntityKind.stockMove,
              entityId: '$move1Id',
              opType: OpKind.create,
              version: 1,
              parentOpId: '',
              payload: {
                'id': move1Id,
                'item_id': stubItemId,
                'kind': 'purchase',
                'quantity': 12.0,
                'date': nowIso,
                'created_at': nowIso,
              },
              deviceTime: nowIso,
              timestamp: nowIso,
            ),
            resolver,
          );
          expect(ok, isTrue);
        });
        expect((await repo.items()).firstWhere((i) => i.id == stubItemId).quantity, 12.0);

        // 3) بعد تفريغ حالة الدفعة، أي حركة جديدة لاحقة تُطبَّق بشكل طبيعي (+3 => 15)
        ApplyRemoteOp.clearSnapshotAppliedMoveIds('ws-alpha');
        final nextIso = now.add(const Duration(minutes: 1)).toIso8601String();
        await db.transaction((txn) async {
          final ok = await repo.applyRemoteOperation(
            txn,
            SyncOperation(
              id: 'op-stub-move-2',
              deviceId: 'PEER-1',
              workspaceId: 'ws-alpha',
              userId: 1,
              entityType: EntityKind.stockMove,
              entityId: '$move2Id',
              opType: OpKind.create,
              version: 1,
              parentOpId: '',
              payload: {
                'id': move2Id,
                'item_id': stubItemId,
                'kind': 'purchase',
                'quantity': 3.0,
                'date': nextIso,
                'created_at': nextIso,
              },
              deviceTime: nextIso,
              timestamp: nextIso,
            ),
            resolver,
          );
          expect(ok, isTrue);
        });
        expect((await repo.items()).firstWhere((i) => i.id == stubItemId).quantity, 15.0);
      },
    );

    test(
      'SyncQueueOps.recoverInterrupted resets syncing rows to pending and processQueue serializes same-entity pushes',
      () async {
        await AppDatabase.ensureWorkspaceRow(db, 'ws-sync-test');
        await repo.setSetting('sync.workspaceId', 'ws-sync-test');
        await repo.setSetting('account.type', 'enterprise');
        final queue = SyncQueueOps(db);
        final ts = now.toIso8601String();

        Future<void> insertOp(String opId, String entityId) async {
          await db.insert('operations', {
            'id': opId,
            'device_id': 'DEV-HIST-1',
            'workspace_id': 'ws-sync-test',
            'user_id': 1,
            'entity_type': EntityKind.account.name,
            'entity_id': entityId,
            'op_type': OpKind.update.name,
            'version': 1,
            'parent_op_id': '',
            'payload': jsonEncode({'id': int.parse(entityId), 'name': 'عميل'}),
            'device_time': ts,
            'server_time': '',
            'timestamp': ts,
            'synced': 0,
            'is_synced': 0,
          });
        }

        // 1) recoverInterrupted يعيد الصف العالق في حالة syncing إلى pending
        await insertOp('op-rec-1', '501');
        final qRecId = await queue.enqueue('op-rec-1');
        await queue.markSyncing(qRecId);
        await db.update(
          'sync_queue',
          {'next_try_at': now.add(const Duration(minutes: 5)).toIso8601String()},
          where: 'id = ?',
          whereArgs: [qRecId],
        );
        await queue.recoverInterrupted();
        final recoveredRows = await db.query(
          'sync_queue',
          where: 'id = ?',
          whereArgs: [qRecId],
        );
        expect(recoveredRows.first['status'], SyncStatus.pending.name);
        expect(recoveredRows.first['next_try_at'], '');

        // 2) عمليتان لنفس الكيان تُدفعان بالتسلسل (maxObservedInFlight == 1)
        await insertOp('op-same-2', '501');
        await queue.enqueue('op-same-2');
        final serialTransport = _TrackingCloudTransport();
        final engineSerial = SyncEngine(repo: repo, dbProvider: () async => db)
          ..registerTransport(serialTransport);
        await engineSerial.processQueue();
        expect(serialTransport.pushedOpIds, containsAll(['op-rec-1', 'op-same-2']));
        expect(serialTransport.maxObservedInFlight, 1);

        // 3) عمليتان لكيانين مختلفين تُدفعان بالتوازي (maxObservedInFlight == 2)
        await insertOp('op-par-a', '601');
        await insertOp('op-par-b', '602');
        await queue.enqueue('op-par-a');
        await queue.enqueue('op-par-b');
        final parallelTransport = _TrackingCloudTransport();
        final engineParallel = SyncEngine(repo: repo, dbProvider: () async => db)
          ..registerTransport(parallelTransport);
        await engineParallel.processQueue();
        expect(parallelTransport.pushedOpIds, containsAll(['op-par-a', 'op-par-b']));
        expect(parallelTransport.maxObservedInFlight, 2);
      },
    );
  });

  testWidgets(
    'ItemStockHistoryScreen counts only real movements, shows empty state at 0 moves, and renders in dark mode',
    (tester) async {
      late Directory tmp;
      late Database db;
      late Repo repo;
      late int itemId;
      late ProviderContainer container;

      await tester.runAsync(() async {
        final res = await openTestRepo('nexora_stock_hist_ui_');
        tmp = res.tmp;
        db = res.db;
        repo = res.repo;
        itemId = await repo.saveItem(
          Item(
            name: 'أرز بسمتي',
            unit: 'كيلو',
            quantity: 12,
            createdAt: now,
            updatedAt: now,
          ),
        );
        container = ProviderContainer(
          overrides: [repoProvider.overrideWithValue(repo)],
        );
        await container.read(stockMoveHistoryProvider(itemId).future);
      });

      try {
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: ItemStockHistoryScreen(
                itemId: itemId,
                itemName: 'أرز بسمتي',
                currentQty: 12,
                unit: 'كيلو',
              ),
            ),
          ),
        );
        await tester.pump();

        expect(find.text('الكمية الافتتاحية'), findsNWidgets(2));
        expect(find.text('0'), findsOneWidget);
        expect(find.text('لا توجد حركات مسجلة'), findsOneWidget);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 15));
        container.dispose();
        await tester.runAsync(() async {
          await db.close();
          await tmp.delete(recursive: true);
        });
      }
    },
  );

  test('StockKind.signForCode يوحّد إشارة حركات المخزون بدقة', () {
    expect(StockKind.signForCode('purchase'), 1);
    expect(StockKind.signForCode('return'), 1);
    expect(StockKind.signForCode('returnIn'), 1);
    expect(StockKind.signForCode('sale'), -1);
    expect(StockKind.signForCode('unknown_legacy'), -1);
  });
}
