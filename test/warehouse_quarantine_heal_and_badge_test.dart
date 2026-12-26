import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexora_app/core/accounting.dart' show OpType;
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/data/providers.dart' show TxDeliveryBadge;
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/sync/apply_remote.dart';
import 'package:nexora_app/data/sync/conflict_resolver.dart';
import 'package:nexora_app/data/sync/operation.dart';
import 'package:nexora_app/data/sync/sync_diagnostics.dart';
import 'package:nexora_app/data/sync/sync_quarantine.dart';
import 'package:nexora_app/ui/transactions_screen.dart'
    show computeCompactTxSyncBadgeState;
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
  } catch (e) {
    // Cleanup best-effort only.
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('Warehouse Quarantine Self-Healing & Diagnostics', () {
    test(
      '4 linked member ops on warehouses:2 surface quarantine in SyncDiagnostics, then heal & replay idempotently in one round',
      () async {
        final env = await _openEnv('wh_heal_chain_');
        try {
          final wsId = env.repo.requireWorkspaceId;
          final mainWhId = await env.repo.ensureCanonicalMainWarehouseSynced();
          expect(mainWhId, isNotNull);
          expect(mainWhId, isNot(equals(2)));

          final now = DateTime.now();
          final nowIso = now.toIso8601String();
          final itemId = await env.repo.saveItem(
            Item(
              name: 'كروت ابو 100',
              sku: 'CARD-100',
              unit: 'كرت',
              buyPrice: 90,
              sellPrice: 100,
              quantity: 27,
              currency: 'YER',
              createdAt: now,
              updatedAt: now,
            ),
          );
          final cbRows = await env.db.query(
            'cashboxes',
            where: 'workspace_id = ?',
            whereArgs: [wsId],
            orderBy: 'is_main DESC, id ASC',
            limit: 1,
          );
          final int cashboxId;
          if (cbRows.isNotEmpty) {
            cashboxId = (cbRows.first['id'] as num).toInt();
          } else {
            cashboxId = await env.db.insert('cashboxes', {
              'workspace_id': wsId,
              'name': 'الصندوق الرئيسي',
              'kind': 'drawer',
              'currency': 'YER',
              'opening_balance': 0.0,
              'is_main': 1,
              'active': 1,
              'deleted_at': '',
              'created_at': nowIso,
              'updated_at': nowIso,
            });
          }

          const txId = 1885568444500124160;
          const stockMoveId = 1885568444516901376;
          const whStockId = 1885568444525289984;
          const cbMoveId = 1885568444508512768;

          final ops = <SyncOperation>[
            SyncOperation(
              id: 'op-tx-orphan-wh2',
              deviceId: 'member-ayman',
              workspaceId: wsId,
              userId: null,
              entityType: EntityKind.tx,
              entityId: '$txId',
              opType: OpKind.create,
              version: 1,
              parentOpId: '',
              payload: {
                'id': txId,
                'workspace_id': wsId,
                'type': 'revenue',
                'amount': 100.0,
                'currency': 'YER',
                'rate': 1.0,
                'reference': '#S_07050',
                'description': 'عميل نقدي',
                'status': 'done',
                'sync_state': 'synced',
                'cashbox_id': cashboxId,
                'warehouse_id': 2,
                'date': nowIso,
                'created_at': nowIso,
                'updated_at': nowIso,
              },
              deviceTime: nowIso,
              timestamp: nowIso,
            ),
            SyncOperation(
              id: 'op-sm-orphan-wh2',
              deviceId: 'member-ayman',
              workspaceId: wsId,
              userId: null,
              entityType: EntityKind.stockMove,
              entityId: '$stockMoveId',
              opType: OpKind.create,
              version: 1,
              parentOpId: '',
              payload: {
                'id': stockMoveId,
                'workspace_id': wsId,
                'item_id': itemId,
                'warehouse_id': 2,
                'kind': 'sale',
                'quantity': 1.0,
                'unit_price': 100.0,
                'notes': 'كروت ابو 100',
                'date': nowIso,
                'created_at': nowIso,
              },
              deviceTime: nowIso,
              timestamp: nowIso,
            ),
            SyncOperation(
              id: 'op-ws-orphan-wh2',
              deviceId: 'member-ayman',
              workspaceId: wsId,
              userId: null,
              entityType: EntityKind.warehouseStock,
              entityId: '$whStockId',
              opType: OpKind.create,
              version: 1,
              parentOpId: '',
              payload: {
                'id': whStockId,
                'workspace_id': wsId,
                'warehouse_id': 2,
                'item_id': itemId,
                'quantity': 26.0,
                'min_quantity': 0.0,
                '__from_stock_move': stockMoveId,
                'updated_at': nowIso,
              },
              deviceTime: nowIso,
              timestamp: nowIso,
            ),
            SyncOperation(
              id: 'op-cb-depends-tx',
              deviceId: 'member-ayman',
              workspaceId: wsId,
              userId: null,
              entityType: EntityKind.cashboxMove,
              entityId: '$cbMoveId',
              opType: OpKind.create,
              version: 1,
              parentOpId: '',
              payload: {
                'id': cbMoveId,
                'workspace_id': wsId,
                'cashbox_id': cashboxId,
                'direction': 'in',
                'amount': 100.0,
                'currency': 'YER',
                'tx_id': txId,
                'ref_kind': 'sale',
                'description': 'فاتورة كروت ابو 100',
                'date': nowIso,
                'created_at': nowIso,
                'updated_at': nowIso,
              },
              deviceTime: nowIso,
              timestamp: nowIso,
            ),
          ];

          final quarantinedReasons = <String>[];
          final quarantinedDetails = <String>[];
          // تحاكي هذه الخطوة وجود 4 عمليات عالقة مسبقاً في sync_quarantine من إصدار أقدم
          // قبل التطبيع الاستباقي في apply_remote (v3.99.26+441).
          for (final op in ops) {
            final isCbMove = op.entityType == EntityKind.cashboxMove;
            final parentTbl = isCbMove ? 'transactions' : 'warehouses';
            final parentId = isCbMove ? '$txId' : '2';
            const reason = SyncQuarantineStore.kReasonMissingParentFk;
            final details = 'missing parent $parentTbl:$parentId';
            await SyncQuarantineStore.quarantineOp(
              env.db,
              op: op,
              reason: reason,
              missingParentTable: parentTbl,
              missingParentId: parentId,
              details: details,
            );
            quarantinedReasons.add(reason);
            quarantinedDetails.add(details);
          }

          // لا صمت: كافة حالات missing_parent_fk مسجلة ومعروضة.
          expect(quarantinedReasons.length, equals(4));
          expect(
            quarantinedReasons,
            everyElement(SyncQuarantineStore.kReasonMissingParentFk),
          );
          expect(
            quarantinedDetails.first,
            contains('warehouses:2'),
          );

          final pendingBefore =
              await SyncQuarantineStore.pendingMissingParentSummary(
            env.db,
            workspaceId: wsId,
          );
          expect(pendingBefore.count, equals(4));
          expect(pendingBefore.sample, equals('warehouses:2'));

          // محاكاة تسجيل نتيجة السحب في SyncDiagnostics (ليست ok: true صامتة).
          SyncDiagnostics.instance.pullFinished(
            ok: false,
            applied: 0,
            error:
                'تعليق ${pendingBefore.count} عمليات بانتظار المرجع: ${pendingBefore.sample}',
            context: 'test → missing_parent_quarantine',
          );
          expect(SyncDiagnostics.instance.snapshot.lastPullOk, isFalse);
          expect(SyncDiagnostics.instance.snapshot.downloadFaulted, isTrue);
          expect(
            SyncDiagnostics.instance.snapshot.lastPullError,
            contains('warehouses:2'),
          );

          // تشغيل جولة التعافي الذاتي وإعادة التشغيل المتسلسل في نفس الجولة.
          final heal1 = await SyncQuarantineStore.healAndReplayMissingParentOps(
            env.repo,
            workspaceId: wsId,
          );
          expect(heal1.healedWarehouses, equals(3));
          expect(heal1.replayedOps, equals(1));
          expect(heal1.remainingMissingParent, equals(0));

          // التحقق من إدراج السجلات الأربع بالربط الحتمي الصحيح.
          final txRows = await env.db.query(
            'transactions',
            where: 'id = ?',
            whereArgs: [txId],
          );
          expect(txRows.length, equals(1));
          expect(txRows.first['warehouse_id'], equals(mainWhId));

          final smRows = await env.db.query(
            'stock_moves',
            where: 'id = ?',
            whereArgs: [stockMoveId],
          );
          expect(smRows.length, equals(1));
          expect(smRows.first['warehouse_id'], equals(mainWhId));

          final cbMoveRows = await env.db.query(
            'cashbox_moves',
            where: 'id = ?',
            whereArgs: [cbMoveId],
          );
          expect(cbMoveRows.length, equals(1));
          expect(cbMoveRows.first['tx_id'], equals(txId));
          expect((cbMoveRows.first['amount'] as num).toDouble(), equals(100.0));

          // الرصيد خُصم مرة واحدة فقط: 27 - 1 = 26.
          final itemRows = await env.db.query(
            'items',
            columns: const ['quantity'],
            where: 'id = ?',
            whereArgs: [itemId],
          );
          expect((itemRows.first['quantity'] as num).toDouble(), equals(26.0));

          // جميع سجلات الحجر أصبحت resolved مع أثر التدقيق الصريح healed_wh:2-><canonical>.
          final qRows = await env.db.query(
            SyncQuarantineStore.kTable,
            where: 'workspace_id = ?',
            whereArgs: [wsId],
          );
          expect(qRows.length, equals(4));
          for (final q in qRows) {
            expect(q['status'], equals('resolved'));
            if (q['missing_parent_table'] == 'warehouses') {
              expect('${q['details']}', contains('healed_wh:2->$mainWhId'));
            }
          }

          // إعادة التشغيل لا تضاعف الخصم أو الحركات (idempotent).
          final heal2 = await SyncQuarantineStore.healAndReplayMissingParentOps(
            env.repo,
            workspaceId: wsId,
          );
          expect(heal2.healedWarehouses, equals(0));
          expect(heal2.replayedOps, equals(0));
          expect(heal2.remainingMissingParent, equals(0));

          final itemAfter = await env.db.query(
            'items',
            columns: const ['quantity'],
            where: 'id = ?',
            whereArgs: [itemId],
          );
          expect((itemAfter.first['quantity'] as num).toDouble(), equals(26.0));
          final cbAfter = await env.db.query(
            'cashbox_moves',
            where: 'tx_id = ?',
            whereArgs: [txId],
          );
          expect(cbAfter.length, equals(1));
        } finally {
          await _closeEnv(env);
        }
      },
    );

    test(
      'healDuplicateMainWarehouseQuarantine does NOT blindly remap unknown warehouse when multiple active warehouses exist',
      () async {
        final env = await _openEnv('wh_multi_guard_');
        final resolver = ConflictResolver();
        try {
          final wsId = env.repo.requireWorkspaceId;
          final mainWhId = await env.repo.ensureCanonicalMainWarehouseSynced();
          expect(mainWhId, isNotNull);
          final now = DateTime.now();
          final nowIso = now.toIso8601String();
          await env.repo.saveWarehouse(
            Warehouse(
              name: 'مخزن الفرع الثاني',
              code: 'BR-02',
              isDefault: false,
              active: true,
              createdAt: now,
              updatedAt: now,
            ),
          );
          final itemId = await env.repo.saveItem(
            Item(
              name: 'سكر',
              sku: 'SUG-1',
              unit: 'كيس',
              buyPrice: 500,
              sellPrice: 600,
              quantity: 10,
              currency: 'YER',
              createdAt: now,
              updatedAt: now,
            ),
          );

          final ambiguousOp = SyncOperation(
            id: 'op-ambiguous-wh-2',
            deviceId: 'member-2',
            workspaceId: wsId,
            userId: null,
            entityType: EntityKind.stockMove,
            entityId: '99887766',
            opType: OpKind.create,
            version: 1,
            parentOpId: '',
            payload: {
              'id': 99887766,
              'workspace_id': wsId,
              'item_id': itemId,
              'warehouse_id': 1899999999999000,
              'kind': 'sale',
              'quantity': 1.0,
              'unit_price': 600.0,
              'date': nowIso,
              'created_at': nowIso,
            },
            deviceTime: nowIso,
            timestamp: nowIso,
          );
          await SyncQuarantineStore.quarantineOp(
            env.db,
            op: ambiguousOp,
            reason: SyncQuarantineStore.kReasonMissingParentFk,
            missingParentTable: 'warehouses',
            missingParentId: '1899999999999000',
            details: 'ambiguous multi-warehouse move',
          );

          final healed = await env.db.transaction((txn) {
            return SyncQuarantineStore.healDuplicateMainWarehouseQuarantine(
              txn,
              workspaceId: wsId,
              applyOp: (op) => env.repo.applyRemoteOperation(txn, op, resolver),
            );
          });
          expect(healed, equals(0));
        } finally {
          await _closeEnv(env);
        }
      },
    );

    test(
      'Member write normalizes stale orphan warehouse_id=2 to canonical main warehouse and aligns orphan default setting',
      () async {
        final env = await _openEnv('member_wh_norm_');
        try {
          final mainWhId = await env.repo.ensureCanonicalMainWarehouseSynced();
          expect(mainWhId, isNotNull);

          // تحويل المنشأة إلى وضع عضو مع إعداد مخزن افتراضي يتيم (2).
          await env.repo.setSetting('workspace.mode', 'member');
          await env.repo.setSetting('accounting.defaultWarehouseId', '2');
          await env.repo.setSetting('warehouse.defaultId', '2');

          final aligned = await env.db.transaction(
            (txn) => env.repo.alignDefaultWarehouseSettingIfOrphanInTxn(txn),
          );
          expect(aligned, isTrue);
          expect(
            await env.repo.getSetting('accounting.defaultWarehouseId'),
            equals('$mainWhId'),
          );
          expect(
            await env.repo.getSetting('warehouse.defaultId'),
            equals('$mainWhId'),
          );

          // حتى لو مرّرت شاشة مخزنة مؤقتاً warehouseId: 2 مباشرةً، لا يُرسل 2 يتيم.
          final now = DateTime.now();
          final txId = await env.repo.saveTx(
            Tx(
              type: OpType.revenue,
              amount: 100,
              currency: 'YER',
              description: 'فاتورة عضو',
              warehouseId: 2,
              date: now,
              createdAt: now,
              updatedAt: now,
            ),
          );
          final saved = await env.db.query(
            'transactions',
            columns: const ['warehouse_id'],
            where: 'id = ?',
            whereArgs: [txId],
          );
          expect(saved.first['warehouse_id'], equals(mainWhId));
        } finally {
          await _closeEnv(env);
        }
      },
    );
  });

  group('Honest Compact Sync Badge (No Misleading 1/1 ✓)', () {
    test('Member synced without peer tracker never shows 1/1 ✓', () {
      final badge1 = computeCompactTxSyncBadgeState(
        mode: 'member',
        isOwner: false,
        txSyncState: 'synced',
        txStatus: 'done',
        rosterDeviceCount: 1,
      );
      expect(badge1.isComplete, isFalse);
      expect(badge1.isUploadedOnly, isTrue);
      expect(badge1.text, equals('مرفوع للسحابة'));
      expect(badge1.text, isNot(contains('1/1')));
      expect(badge1.text, isNot(contains('✓')));

      final badge2 = computeCompactTxSyncBadgeState(
        mode: 'member',
        isOwner: false,
        txSyncState: 'synced',
        txStatus: 'done',
        rosterDeviceCount: 3,
      );
      expect(badge2.isComplete, isFalse);
      expect(badge2.isUploadedOnly, isTrue);
      expect(badge2.text, equals('مرفوع للسحابة'));
    });

    test('Member pending and failed show honest upload state', () {
      final pending = computeCompactTxSyncBadgeState(
        mode: 'member',
        isOwner: false,
        txSyncState: 'pending',
        txStatus: 'done',
        rosterDeviceCount: 2,
      );
      expect(pending.isComplete, isFalse);
      expect(pending.isUploadedOnly, isFalse);
      expect(pending.text, equals('بانتظار الرفع'));

      final failed = computeCompactTxSyncBadgeState(
        mode: 'member',
        isOwner: false,
        txSyncState: 'failed',
        txStatus: 'done',
        rosterDeviceCount: 2,
      );
      expect(failed.isComplete, isFalse);
      expect(failed.isFailed, isTrue);
      expect(failed.text, equals('فشل الرفع'));
    });

    test('Owner with tracker shows real peer counts; without tracker stays honest', () {
      final partial = computeCompactTxSyncBadgeState(
        mode: 'host',
        isOwner: true,
        txSyncState: 'synced',
        txStatus: 'done',
        rosterDeviceCount: 2,
        trackerBadge: const TxDeliveryBadge(1, 2),
      );
      expect(partial.hasTracker, isTrue);
      expect(partial.isComplete, isFalse);
      expect(partial.text, equals('1/2'));

      final full = computeCompactTxSyncBadgeState(
        mode: 'host',
        isOwner: true,
        txSyncState: 'synced',
        txStatus: 'done',
        rosterDeviceCount: 2,
        trackerBadge: const TxDeliveryBadge(2, 2),
      );
      expect(full.hasTracker, isTrue);
      expect(full.isComplete, isTrue);
      expect(full.text, equals('✓ 2/2'));

      final ownerNoTracker = computeCompactTxSyncBadgeState(
        mode: 'host',
        isOwner: true,
        txSyncState: 'synced',
        txStatus: 'done',
        rosterDeviceCount: 1,
      );
      expect(ownerNoTracker.isComplete, isFalse);
      expect(ownerNoTracker.text, equals('مرفوع للسحابة'));
      expect(ownerNoTracker.text, isNot(contains('1/1')));
    });

    test('Standalone workspace shows local complete badge', () {
      final standalone = computeCompactTxSyncBadgeState(
        mode: 'standalone',
        isOwner: true,
        txSyncState: 'pending',
        txStatus: 'done',
        rosterDeviceCount: 1,
      );
      expect(standalone.isComplete, isTrue);
      expect(standalone.text, equals('محلي'));
    });
  });
}
