import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexora_app/core/accounting.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/services/cashbox_ledger_service.dart';
import 'package:nexora_app/data/sync/snapshot_apply.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Future<({Directory tmp, Database db, Repo repo})> _openNode(
  String prefix, {
  String workspaceId = 'ws_cb_rec',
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
  await AppDatabase.migrateToV35(db, workspaceId: workspaceId);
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

  group('Cashbox ledger recovery & legacy consolidation (v3.99.42)', () {
    test('consolidateLegacyMainCashbox preserves opening_balance and recovers blank-ws moves idempotently', () async {
      final node = await _openNode('cb_consolidate_');
      try {
        final ws = node.repo.requireWorkspaceId;
        final now = DateTime.now().toIso8601String();
        final canonId = AppDatabase.canonicalMainCashboxIdForWorkspace(ws);

        await node.db.delete(
          'cashboxes',
          where: 'workspace_id = ?',
          whereArgs: [ws],
        );

        await node.db.insert('cashboxes', {
          'id': 1,
          'workspace_id': ws,
          'name': 'الصندوق الرئيسي',
          'kind': 'main',
          'currency': 'YER',
          'opening_balance': 125000.0,
          'is_main': 1,
          'active': 1,
          'deleted_at': '',
          'created_at': now,
          'updated_at': now,
        });
        await node.db.insert('cashbox_moves', {
          'id': 101,
          'workspace_id': '',
          'cashbox_id': 1,
          'direction': 'in',
          'amount': 35000.0,
          'currency': 'YER',
          'ref_kind': 'manual',
          'description': 'تغذية قديمة بلا مساحة',
          'date': now,
          'deleted_at': '',
          'created_at': now,
          'updated_at': now,
        });

        await AppDatabase.consolidateLegacyMainCashbox(
          node.db,
          workspaceId: ws,
          allowCreateCanonical: true,
        );
        // تكرار التوحيد لا يضاعف opening_balance أبداً.
        await AppDatabase.consolidateLegacyMainCashbox(
          node.db,
          workspaceId: ws,
          allowCreateCanonical: true,
        );

        final canonRows = await node.db.query(
          'cashboxes',
          where: "id = ? AND COALESCE(deleted_at, '') = ''",
          whereArgs: [canonId],
        );
        expect(canonRows, hasLength(1));
        expect((canonRows.first['opening_balance'] as num).toDouble(), closeTo(125000.0, 0.001));

        final bal = await CashboxLedgerService.computeCashboxBalance(
          node.db,
          workspaceId: ws,
          cashboxId: canonId,
        );
        expect(bal, closeTo(160000.0, 0.001));
      } finally {
        await _closeNode(node);
      }
    });

    test('SnapshotApply normalizes default/blank workspace_id and remaps orphan legacy cashbox_id', () async {
      final node = await _openNode('cb_snap_', workspaceId: 'ws_shop_99');
      try {
        final ws = node.repo.requireWorkspaceId;
        final ourId = node.repo.requireDeviceId;
        final now = DateTime.now().toIso8601String();
        final canonId = AppDatabase.canonicalMainCashboxIdForWorkspace(ws);

        final snap = <String, Object?>{
          'hostDeviceId': ourId,
          'workspaceId': ws,
          'workspaces': [
            {'id': ws, 'name': 'متجر الوفاء'}
          ],
          'devices': [
            {'id': ourId, 'workspace_id': ws, 'name': 'جهاز المالك', 'is_owner': 1, 'is_paired': 1}
          ],
          'cashboxes': [
            {
              'id': canonId,
              'workspace_id': 'default',
              'name': 'الصندوق الرئيسي',
              'kind': 'main',
              'currency': 'YER',
              'opening_balance': 50000.0,
              'is_main': 1,
              'active': 1,
              'deleted_at': '',
              'created_at': now,
              'updated_at': now,
            }
          ],
          'cashbox_moves': [
            {
              'id': 90001,
              'workspace_id': 'default',
              'cashbox_id': 1,
              'direction': 'in',
              'amount': 20000.0,
              'currency': 'YER',
              'ref_kind': 'manual',
              'description': 'تغذية من نسخة قديمة',
              'date': now,
              'deleted_at': '',
              'created_at': now,
              'updated_at': now,
            },
            {
              'id': 90002,
              'workspace_id': '',
              'cashbox_id': canonId,
              'direction': 'out',
              'amount': 5000.0,
              'currency': 'YER',
              'ref_kind': 'tx',
              'description': 'صرف سابق',
              'date': now,
              'deleted_at': '',
              'created_at': now,
              'updated_at': now,
            },
          ],
          'accounts': <Object?>[],
          'items': <Object?>[],
          'users': <Object?>[],
        };

        await SnapshotApply.applySnapshot(
          () async => node.db,
          ourId,
          snap,
          mode: SnapshotApplyMode.ownerRestore,
        );

        final boxes = await node.repo.cashboxes(respectScope: false);
        expect(boxes, hasLength(1));
        expect(boxes.first.id, canonId);
        expect(boxes.first.currentBalance, closeTo(65000.0, 0.001));
      } finally {
        await _closeNode(node);
      }
    });

    test('inspectDetailedHealth + previewRecovery + executeRecovery recover historical sales & filter non-cash txs idempotently', () async {
      final node = await _openNode('cb_rec_exec_');
      try {
        final ws = node.repo.requireWorkspaceId;
        final now = DateTime.now().toIso8601String();
        final boxes = await node.repo.cashboxes(respectScope: false);
        final mainCb = boxes.firstWhere((c) => c.isMain);

        // حركة جديدة واحدة بعد التحديث (لا يجب أن تُخفي الـ 3 عمليات التاريخية غير المربوطة!)
        await node.repo.saveTx(
          Tx(
            type: OpType.inflow,
            amount: 10000,
            currency: 'YER',
            cashboxId: mainCb.id,
            description: 'قبض حديث بعد الصفر',
            date: DateTime.now(),
            createdAt: DateTime.now(),
            updatedAt: DateTime.now(),
          ),
        );

        // عمليات تاريخية نقدية بلا cashbox_moves + عمليات آجلة/ملغاة/محذوفة يجب استبعادها
        await node.db.insert('transactions', {
          'id': 5001,
          'workspace_id': ws,
          'type': 'revenue',
          'amount': 80000.0,
          'currency': 'YER',
          'rate': 1.0,
          'description': 'مبيعات نقدية تاريخية 1',
          'doc_kind': 'sale_invoice',
          'status': 'done',
          'date': now,
          'deleted_at': '',
          'created_at': now,
          'updated_at': now,
        });
        await node.db.insert('transactions', {
          'id': 5002,
          'workspace_id': ws,
          'type': 'outflow',
          'amount': 15000.0,
          'currency': 'YER',
          'rate': 1.0,
          'description': 'صرف نقدي تاريخي 2',
          'status': 'done',
          'date': now,
          'deleted_at': '',
          'created_at': now,
          'updated_at': now,
        });
        await node.db.insert('transactions', {
          'id': 5003,
          'workspace_id': ws,
          'type': 'debit',
          'amount': 999999.0,
          'currency': 'YER',
          'rate': 1.0,
          'description': 'ذمة آجلة لا تمس الصندوق',
          'status': 'done',
          'date': now,
          'deleted_at': '',
          'created_at': now,
          'updated_at': now,
        });
        await node.db.insert('transactions', {
          'id': 5004,
          'workspace_id': ws,
          'type': 'inflow',
          'amount': 77777.0,
          'currency': 'YER',
          'rate': 1.0,
          'description': 'عملية ملغاة',
          'status': 'cancelled',
          'date': now,
          'deleted_at': '',
          'created_at': now,
          'updated_at': now,
        });
        await node.db.insert('transactions', {
          'id': 5005,
          'workspace_id': ws,
          'type': 'inflow',
          'amount': 55555.0,
          'currency': 'YER',
          'rate': 1.0,
          'description': 'عملية محذوفة',
          'status': 'done',
          'date': now,
          'deleted_at': now,
          'created_at': now,
          'updated_at': now,
        });

        final beforeHealth = await CashboxLedgerService.inspectDetailedHealth(
          node.db,
          workspaceId: ws,
        );
        expect(beforeHealth.isValid, isFalse);
        expect(beforeHealth.unlinkedCashflowTxCount, 2);

        final preview = await CashboxLedgerService.previewRecovery(
          node.db,
          workspaceId: ws,
        );
        expect(preview.hasWork, isTrue);
        expect(preview.unlinkedTxCount, 2);
        expect(preview.deltasByCurrency, hasLength(1));
        expect(preview.deltasByCurrency.first.inflowTotal, closeTo(80000.0, 0.001));
        expect(preview.deltasByCurrency.first.outflowTotal, closeTo(15000.0, 0.001));
        expect(preview.deltasByCurrency.first.netDelta, closeTo(65000.0, 0.001));

        final res = await CashboxLedgerService.executeRecovery(
          node.repo,
          ownerConfirmed: true,
          onBeforeApply: () async {},
        );
        expect(res.createdMovesCount, 2);

        final balAfter = await CashboxLedgerService.computeCashboxBalance(
          node.db,
          workspaceId: ws,
          cashboxId: mainCb.id!,
        );
        // 10000 (قبض حديث) + 80000 (مبيعات مستعادة) - 15000 (صرف مستعاد) = 75000
        expect(balAfter, closeTo(75000.0, 0.001));

        final afterHealth = await CashboxLedgerService.inspectDetailedHealth(
          node.db,
          workspaceId: ws,
        );
        expect(afterHealth.isValid, isTrue, reason: afterHealth.anomalies.join(', '));

        // idempotency: إعادة التنفيذ لا تنشئ أي حركات مكررة
        final res2 = await CashboxLedgerService.executeRecovery(
          node.repo,
          ownerConfirmed: true,
          onBeforeApply: () async {},
        );
        expect(res2.createdMovesCount, 0);
        expect(res2.repairedOrphanMoves, 0);
      } finally {
        await _closeNode(node);
      }
    });
  });
}
