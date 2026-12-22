import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/sync/apply_remote.dart';
import 'package:nexora_app/data/sync/conflict_resolver.dart';
import 'package:nexora_app/data/sync/ledger_protocol_sync.dart';
import 'package:nexora_app/data/sync/operation.dart';
import 'package:nexora_app/data/sync/sync_quarantine.dart';
import 'package:nexora_app/data/sync/sync_queue.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Future<({Directory tmp, Database db, Repo repo})> _openEnv(String prefix) async {
  final tmp = await Directory.systemTemp.createTemp(prefix);
  final db = await databaseFactory.openDatabase(
    '${tmp.path}/test.db',
    options: OpenDatabaseOptions(
      onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON'),
    ),
  );
  await AppDatabase.createSchema(db);
  final repo = Repo(databaseProvider: () async => db);
  await repo.initSyncInfra();
  await repo.setSetting('defaultCurrency', 'YER');
  return (tmp: tmp, db: db, repo: repo);
}

Future<void> _closeEnv(({Directory tmp, Database db, Repo repo}) env) async {
  await env.db.close();
  try {
    await env.tmp.delete(recursive: true);
  } catch (_) {}
}

Future<List<SyncOperation>> _loadAllOps(Database db) async {
  final rows = await db.query('operations', orderBy: 'rowid ASC');
  return [for (final r in rows) SyncOperation.fromMap(r)];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('Phase 3 — Unified Main Warehouse & Quarantine Safety', () {
    test(
      'Canonical main warehouse ID is deterministic and safe across devices',
      () {
        final a = AppDatabase.canonicalMainWarehouseIdForWorkspace('ws_alpha_01');
        final b = AppDatabase.canonicalMainWarehouseIdForWorkspace('ws_alpha_01');
        final c = AppDatabase.canonicalMainWarehouseIdForWorkspace('ws_beta_02');
        expect(a, equals(b));
        expect(a, isNot(equals(c)));
        expect(a, greaterThanOrEqualTo(1000000));
        expect(a, lessThanOrEqualTo(0x001fffffffffffff));
      },
    );

    test(
      'Member does not create local main warehouse; owner broadcasts 1 unified warehouse; member moves apply with 0 quarantine rows',
      () async {
        final owner = await _openEnv('p3_owner_');
        final member = await _openEnv('p3_member_');
        final resolver = ConflictResolver();
        try {
          const wsId = 'ws_phase3_uni';
          await owner.db.insert(
            'sync_meta',
            {'key': 'workspaceMode', 'value': 'host'},
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
          await member.db.insert(
            'sync_meta',
            {'key': 'workspaceMode', 'value': 'member'},
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
          await AppDatabase.ensureWorkspaceRow(owner.db, wsId);
          await AppDatabase.ensureWorkspaceRow(member.db, wsId);
          await owner.db.insert(
            'sync_meta',
            {'key': 'workspaceId', 'value': wsId},
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
          await member.db.insert(
            'sync_meta',
            {'key': 'workspaceId', 'value': wsId},
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
          owner.repo.debugSetWorkspaceId(wsId);
          member.repo.debugSetWorkspaceId(wsId);

          // إزالة أي مخازن أولية لمحاكاة جهاز عضو جديد قبل وصول بيانات المالك.
          await member.db.delete('warehouse_stocks');
          await member.db.delete('warehouses');
          await owner.db.delete('warehouse_stocks');
          await owner.db.delete('warehouses');

          // تشغيل الترحيل على العضو لا يجوز أن ينشئ مخزناً رئيسياً محلياً.
          await AppDatabase.migrateToV35(member.db, workspaceId: wsId);
          final memberWhBefore = await member.db.query('warehouses');
          expect(memberWhBefore, isEmpty);

          // المالك ينشئ مخزنه الرئيسي الموحّد ويسجله في operations.
          final ownerMainId = await owner.repo.ensureCanonicalMainWarehouseSynced();
          expect(
            ownerMainId,
            equals(AppDatabase.canonicalMainWarehouseIdForWorkspace(wsId)),
          );
          final ownerWh = await owner.db.query(
            'warehouses',
            where: "COALESCE(TRIM(deleted_at), '') = ''",
          );
          expect(ownerWh.length, equals(1));

          // المالك ينشئ صنفاً برصيد افتتاحي 50.
          final now = DateTime.now();
          final itemId = await owner.repo.saveItem(
            Item(
              name: 'أرز بسمتي 10 كجم',
              sku: 'RICE-10',
              unit: 'كيس',
              buyPrice: 4000,
              sellPrice: 5000,
              quantity: 50,
              currency: 'YER',
              createdAt: now,
              updatedAt: now,
            ),
          );

          // مزامنة عمليات المالك إلى العضو.
          final ownerOps = await _loadAllOps(owner.db);
          await member.db.transaction((txn) async {
            for (final op in ownerOps) {
              await member.repo.applyRemoteOperation(txn, op, resolver);
            }
          });
          final memberWhAfter = await member.db.query(
            'warehouses',
            where: "COALESCE(TRIM(deleted_at), '') = ''",
          );
          expect(memberWhAfter.length, equals(1));
          expect(memberWhAfter.first['id'], equals(ownerMainId));

          // العضو ينفّذ حركة بيع 7 أكياس وحركة شراء 12 كيساً.
          final ownerOpsCountBeforeMember = ownerOps.length;
          await member.repo.addStockMove(
            StockMove(
              itemId: itemId,
              kind: StockKind.sale,
              quantity: 7,
              unitPrice: 5000,
              date: now,
              createdAt: now,
            ),
          );
          await member.repo.addStockMove(
            StockMove(
              itemId: itemId,
              kind: StockKind.purchase,
              quantity: 12,
              unitPrice: 4200,
              date: now,
              createdAt: now,
            ),
          );

          // إرسال عمليات العضو الجديدة فقط إلى المالك.
          final memberOps = await _loadAllOps(member.db);
          final newMemberOps = memberOps.skip(ownerOpsCountBeforeMember).toList();
          await owner.db.transaction((txn) async {
            for (final op in newMemberOps) {
              await owner.repo.applyRemoteOperation(txn, op, resolver);
            }
          });

          // صفر صفوف محجورة في الحجر الصحي.
          final qRows = await owner.db.query(SyncQuarantineStore.kTable);
          expect(qRows, isEmpty);

          // تطابق تام للأرصدة على الجانبين (50 - 7 + 12 = 55).
          final ownerItem = await owner.db.query('items', where: 'id = ?', whereArgs: [itemId]);
          final memberItem = await member.db.query('items', where: 'id = ?', whereArgs: [itemId]);
          expect((ownerItem.first['quantity'] as num).toDouble(), closeTo(55.0, 0.0001));
          expect((memberItem.first['quantity'] as num).toDouble(), closeTo(55.0, 0.0001));
          final ownerWs = await owner.db.query(
            'warehouse_stocks',
            where: 'item_id = ?',
            whereArgs: [itemId],
          );
          expect((ownerWs.first['quantity'] as num).toDouble(), closeTo(55.0, 0.0001));
        } finally {
          await _closeEnv(owner);
          await _closeEnv(member);
        }
      },
    );

    test(
      'healDuplicateMainWarehouseQuarantine resolves legacy missing_parent_fk with audit trail and no double-counting',
      () async {
        final env = await _openEnv('p3_heal_');
        final resolver = ConflictResolver();
        try {
          final wsId = env.repo.requireWorkspaceId;
          final mainWhId = await env.repo.ensureCanonicalMainWarehouseSynced();
          expect(mainWhId, isNotNull);
          final now = DateTime.now();
          final nowIso = now.toIso8601String();
          final itemId = await env.repo.saveItem(
            Item(
              name: 'زيت طبخ',
              sku: 'OIL-1',
              unit: 'عبوة',
              buyPrice: 1000,
              sellPrice: 1300,
              quantity: 20,
              currency: 'YER',
              createdAt: now,
              updatedAt: now,
            ),
          );

          // محاكاة عملية قديمة من عضو أشار إلى مخزن رئيسي مكرر غير موجود (999888).
          final staleOp = SyncOperation(
            id: 'op-legacy-dup-wh-sale-1',
            deviceId: 'legacy-member',
            workspaceId: wsId,
            userId: null,
            entityType: EntityKind.stockMove,
            entityId: '777001',
            opType: OpKind.create,
            version: 1,
            parentOpId: '',
            payload: {
              'id': 777001,
              'workspace_id': wsId,
              'item_id': itemId,
              'warehouse_id': 999888,
              'warehouse_code': 'MAIN',
              'kind': 'sale',
              'quantity': 4,
              'unit_price': 1300,
              'date': nowIso,
              'created_at': nowIso,
            },
            deviceTime: nowIso,
            timestamp: nowIso,
          );
          await SyncQuarantineStore.quarantineOp(
            env.db,
            op: staleOp,
            reason: SyncQuarantineStore.kReasonMissingParentFk,
            missingParentTable: 'warehouses',
            missingParentId: '999888',
            details: 'legacy quarantined move',
          );

          final healed1 = await env.db.transaction((txn) async {
            return SyncQuarantineStore.healDuplicateMainWarehouseQuarantine(
              txn,
              workspaceId: wsId,
              applyOp: (op) => env.repo.applyRemoteOperation(txn, op, resolver),
            );
          });
          expect(healed1, equals(1));

          // إعادة التشغيل مرة ثانية لا تضاعف الخصم.
          final healed2 = await env.db.transaction((txn) async {
            return SyncQuarantineStore.healDuplicateMainWarehouseQuarantine(
              txn,
              workspaceId: wsId,
              applyOp: (op) => env.repo.applyRemoteOperation(txn, op, resolver),
            );
          });
          expect(healed2, equals(0));

          final qRow = await env.db.query(
            SyncQuarantineStore.kTable,
            where: 'op_id = ?',
            whereArgs: ['op-legacy-dup-wh-sale-1'],
          );
          expect(qRow.first['status'], equals('resolved'));
          expect('${qRow.first['details']}', contains('healed_wh:999888->$mainWhId'));

          final itemRow = await env.db.query('items', where: 'id = ?', whereArgs: [itemId]);
          expect((itemRow.first['quantity'] as num).toDouble(), closeTo(16.0, 0.0001));
        } finally {
          await _closeEnv(env);
        }
      },
    );
  });

  group('Phase 3 — Protocol Gate, Partial Metadata, Exact Cursor & Idempotency', () {
    test(
      'Safety gate falls back to legacy_compatible when any active device is < 3.99.11 or missing version',
      () async {
        final env = await _openEnv('p3_gate_');
        try {
          final wsId = env.repo.requireWorkspaceId;
          await env.db.insert(
            'sync_meta',
            {'key': 'ledger_protocol:$wsId', 'value': kLedgerProtocolModeV2Immutable},
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
          await env.db.insert('devices', {
            'id': 'dev-new-1',
            'workspace_id': wsId,
            'name': 'جهاز محدث',
            'app_version': '3.99.11',
            'is_paired': 1,
            'revoked_at': '',
            'expelled_at': '',
          });
          expect(await env.repo.isSingleStockMoveProtocolActive(env.db), isTrue);

          // وجود جهاز قديم يوقف فوراً وضع العملية الواحدة.
          await env.db.insert('devices', {
            'id': 'dev-old-v2',
            'workspace_id': wsId,
            'name': 'جهاز قديم',
            'app_version': '3.99.10',
            'is_paired': 1,
            'revoked_at': '',
            'expelled_at': '',
          });
          expect(await env.repo.isSingleStockMoveProtocolActive(env.db), isFalse);

          // طرد الجهاز القديم يعيد تفعيل وضع العملية الواحدة.
          await env.db.update(
            'devices',
            {'expelled_at': DateTime.now().toIso8601String()},
            where: "id = 'dev-old-v2'",
          );
          expect(await env.repo.isSingleStockMoveProtocolActive(env.db), isTrue);
        } finally {
          await _closeEnv(env);
        }
      },
    );

    test(
      'Partial item metadata update strips quantity and preserves receiver stock',
      () async {
        final sender = await _openEnv('p3_meta_s_');
        final receiver = await _openEnv('p3_meta_r_');
        final resolver = ConflictResolver();
        try {
          final now = DateTime.now();
          final itemId = await sender.repo.saveItem(
            Item(
              name: 'سكر ناعم',
              sku: 'SUG-1',
              unit: 'كيس',
              buyPrice: 2000,
              sellPrice: 2500,
              quantity: 30,
              currency: 'YER',
              createdAt: now,
              updatedAt: now,
            ),
          );
          final initOps = await _loadAllOps(sender.db);
          await receiver.db.transaction((txn) async {
            for (final op in initOps) {
              await receiver.repo.applyRemoteOperation(txn, op, resolver);
            }
          });
          // المستلم باع 5 أكياس محلياً فأصبح رصيده 25.
          await receiver.repo.addStockMove(
            StockMove(
              itemId: itemId,
              kind: StockKind.sale,
              quantity: 5,
              unitPrice: 2500,
              date: now,
              createdAt: now,
            ),
          );

          // المرسل عدّل الاسم والسعر فقط دون تغيير الكمية.
          final opsBefore = initOps.length;
          await sender.repo.saveItem(
            Item(
              id: itemId,
              name: 'سكر ناعم فاخر',
              sku: 'SUG-1',
              unit: 'كيس',
              buyPrice: 2000,
              sellPrice: 2700,
              quantity: 30,
              currency: 'YER',
              createdAt: now,
              updatedAt: now.add(const Duration(seconds: 1)),
            ),
          );
          final metaOps = (await _loadAllOps(sender.db)).skip(opsBefore).toList();
          expect(metaOps.length, equals(1));
          expect(metaOps.first.payload.containsKey('quantity'), isFalse);

          await receiver.db.transaction((txn) async {
            for (final op in metaOps) {
              await receiver.repo.applyRemoteOperation(txn, op, resolver);
            }
          });
          final recRow = await receiver.db.query('items', where: 'id = ?', whereArgs: [itemId]);
          expect(recRow.first['name'], equals('سكر ناعم فاخر'));
          expect((recRow.first['sell_price'] as num).toDouble(), equals(2700));
          expect((recRow.first['quantity'] as num).toDouble(), closeTo(25.0, 0.0001));
        } finally {
          await _closeEnv(sender);
          await _closeEnv(receiver);
        }
      },
    );

    test(
      'Exact composite cursor + out-of-order + 3x duplicate delivery causes zero loss and zero double-counting',
      () async {
        final entries = <MapEntry<String, dynamic>>[
          const MapEntry('op_a', {'server_time': 1000}),
          const MapEntry('op_b', {'server_time': 1000}),
          const MapEntry('op_c', {'server_time': 1000}),
          const MapEntry('op_d', {'server_time': 1001}),
          const MapEntry('op_e', {'server_time': 999}),
        ];
        final filtered = filterEntriesByExactCursor(
          entries,
          cursorMs: 1000,
          cursorKey: 'op_b',
          entryTimeMs: (v) => ((v as Map)['server_time'] as int),
        );
        expect(filtered.map((e) => e.key).toList(), equals(['op_c', 'op_d']));

        // محاكاة وصول عشوائي ومكرر 3× لحركات مخزون على نفس الصنف.
        final src = await _openEnv('p3_dup_src_');
        final dst = await _openEnv('p3_dup_dst_');
        final resolver = ConflictResolver();
        try {
          final wsId = src.repo.requireWorkspaceId;
          await src.db.insert(
            'sync_meta',
            {'key': 'ledger_protocol:$wsId', 'value': kLedgerProtocolModeV2Immutable},
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
          final now = DateTime.now();
          final itemId = await src.repo.saveItem(
            Item(
              name: 'شاي أخضر',
              sku: 'TEA-1',
              unit: 'علبة',
              buyPrice: 500,
              sellPrice: 800,
              quantity: 100,
              currency: 'YER',
              createdAt: now,
              updatedAt: now,
            ),
          );
          final initOps = await _loadAllOps(src.db);
          await dst.db.transaction((txn) async {
            for (final op in initOps) {
              await dst.repo.applyRemoteOperation(txn, op, resolver);
            }
          });

          final beforeMoves = initOps.length;
          var expected = 100.0;
          for (var i = 0; i < 20; i++) {
            final isPurchase = i % 3 == 0;
            final qty = (i % 5) + 1.0;
            await src.repo.addStockMove(
              StockMove(
                itemId: itemId,
                kind: isPurchase ? StockKind.purchase : StockKind.sale,
                quantity: qty,
                unitPrice: isPurchase ? 550 : 800,
                date: now.add(Duration(milliseconds: i)),
                createdAt: now.add(Duration(milliseconds: i)),
              ),
            );
            expected += isPurchase ? qty : -qty;
          }
          final moveOps = (await _loadAllOps(src.db)).skip(beforeMoves).toList();
          // في وضع العملية الواحدة: 20 حركة = 20 عملية فقط!
          expect(moveOps.length, equals(20));

          // تكرار كل عملية 3× وخلط الترتيب عشوائياً.
          final duplicatedAndShuffled = <SyncOperation>[
            ...moveOps,
            ...moveOps,
            ...moveOps,
          ]..shuffle(Random(42));
          await dst.db.transaction((txn) async {
            for (final op in duplicatedAndShuffled) {
              await dst.repo.applyRemoteOperation(txn, op, resolver);
            }
          });

          final dstItem = await dst.db.query('items', where: 'id = ?', whereArgs: [itemId]);
          expect((dstItem.first['quantity'] as num).toDouble(), closeTo(expected, 0.0001));
          final dstWs = await dst.db.query(
            'warehouse_stocks',
            where: 'item_id = ?',
            whereArgs: [itemId],
          );
          expect((dstWs.first['quantity'] as num).toDouble(), closeTo(expected, 0.0001));
        } finally {
          await _closeEnv(src);
          await _closeEnv(dst);
        }
      },
    );

    test(
      'Benchmark: 100 stock moves — BEFORE (legacy 3-op, batch=4) vs AFTER (single-op, batch=20)',
      () async {
        Future<({SyncProtocolBenchmark bench, double finalQty})> runCase({
          required bool singleOp,
          required int batchSize,
          required String label,
        }) async {
          final env = await _openEnv('p3_bench_');
          final dst = await _openEnv('p3_bench_dst_');
          final resolver = ConflictResolver();
          try {
            final wsId = env.repo.requireWorkspaceId;
            if (singleOp) {
              await env.db.insert(
                'sync_meta',
                {'key': 'ledger_protocol:$wsId', 'value': kLedgerProtocolModeV2Immutable},
                conflictAlgorithm: ConflictAlgorithm.replace,
              );
            }
            final now = DateTime.now();
            final itemId = await env.repo.saveItem(
              Item(
                name: 'صنف قياس الأداء',
                sku: 'BENCH-100',
                unit: 'قطعة',
                buyPrice: 100,
                sellPrice: 150,
                quantity: 500,
                currency: 'YER',
                createdAt: now,
                updatedAt: now,
              ),
            );
            final initOps = await _loadAllOps(env.db);
            await dst.db.transaction((txn) async {
              for (final op in initOps) {
                await dst.repo.applyRemoteOperation(txn, op, resolver);
              }
            });
            final beforeCount = initOps.length;
            final sw = Stopwatch()..start();
            for (var i = 0; i < 100; i++) {
              await env.repo.addStockMove(
                StockMove(
                  itemId: itemId,
                  kind: i.isEven ? StockKind.sale : StockKind.purchase,
                  quantity: 2,
                  unitPrice: i.isEven ? 150 : 105,
                  date: now.add(Duration(milliseconds: i)),
                  createdAt: now.add(Duration(milliseconds: i)),
                ),
              );
            }
            final moveOps = (await _loadAllOps(env.db)).skip(beforeCount).toList();
            final bytes = SyncProtocolBenchmark.serializedBytes(moveOps);
            final httpRequests = (moveOps.length / batchSize).ceil();

            await dst.db.transaction((txn) async {
              for (final op in moveOps) {
                await dst.repo.applyRemoteOperation(txn, op, resolver);
              }
            });
            sw.stop();

            // اختبار batch methods على sync_queue للتأكد من سلامتها.
            final q = SyncQueueOps(env.db);
            final qRows = await env.db.query('sync_queue', columns: const ['id'], limit: 20);
            final qIds = [for (final r in qRows) (r['id'] as num).toInt()];
            await q.markSyncingBatch(qIds);
            await q.markSyncedBatch(qIds);

            final dstItem = await dst.db.query('items', where: 'id = ?', whereArgs: [itemId]);
            final finalQty = (dstItem.first['quantity'] as num).toDouble();
            final bench = SyncProtocolBenchmark(
              label: label,
              opCount: moveOps.length,
              payloadBytes: bytes,
              httpRequests: httpRequests,
              elapsedMs: sw.elapsedMilliseconds,
            );
            return (bench: bench, finalQty: finalQty);
          } finally {
            await _closeEnv(env);
            await _closeEnv(dst);
          }
        }

        final before = await runCase(
          singleOp: false,
          batchSize: 4,
          label: 'BEFORE_LEGACY_3OP_BATCH4',
        );
        final after = await runCase(
          singleOp: true,
          batchSize: 20,
          label: 'AFTER_SINGLE_OP_BATCH20',
        );

        debugPrint('=== PHASE3_BENCHMARK ===');
        debugPrint(jsonEncode(before.bench.toMap()));
        debugPrint(jsonEncode(after.bench.toMap()));
        debugPrint('========================');

        expect(before.finalQty, closeTo(500.0, 0.0001));
        expect(after.finalQty, closeTo(500.0, 0.0001));
        expect(after.bench.opCount, equals(100));
        expect(after.bench.opCount, lessThan(before.bench.opCount));
        expect(after.bench.payloadBytes, lessThan(before.bench.payloadBytes));
        expect(after.bench.httpRequests, equals(5));
        expect(after.bench.httpRequests, lessThan(before.bench.httpRequests));
      },
    );
  });
}
