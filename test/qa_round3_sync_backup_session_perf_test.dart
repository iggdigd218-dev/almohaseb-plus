import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/ids.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/sync/apply_remote.dart';
import 'package:nexora_app/data/sync/firebase_auth_service.dart';
import 'package:nexora_app/data/sync/google_auth_service.dart';
import 'package:nexora_app/data/sync/operation.dart';
import 'package:nexora_app/data/sync/sync_quarantine.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory tmp;
  late Database db;
  late Repo repo;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('nexora_r3_');
    db = await databaseFactory.openDatabase(
      '${tmp.path}/r3.db',
      options: OpenDatabaseOptions(
        onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON'),
      ),
    );
    await AppDatabase.createSchema(db);
    AppDatabase.overrideForTest(db);
    repo = Repo(databaseProvider: () async => db);
    await repo.initSyncInfra();
    await repo.bindWorkspaceId('WS-R3');
  });

  tearDown(() async {
    if (db.isOpen) await db.close();
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  test('[PRF-C1] ensureLatestColumns creates all 6 Round 3 performance indexes idempotently', () async {
    await AppDatabase.ensureLatestColumns(db);
    await AppDatabase.ensureLatestColumns(db);
    final rows = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'index'",
    );
    final names = rows.map((r) => '${r['name'] ?? ''}').toSet();
    expect(names, contains('idx_cashbox_moves_tx'));
    expect(names, contains('idx_cashbox_moves_voucher'));
    expect(names, contains('idx_tx_items_item'));
    expect(names, contains('idx_stock_moves_wh_date'));
    expect(names, contains('idx_stock_moves_acc'));
    expect(names, contains('idx_tx_ws_del_date'));
  });

  test('[SYN-H2] findMissingForeignParent checks ERP FKs and nulls legacy 0 optional FKs', () async {
    final nowIso = DateTime.now().toIso8601String();
    final op = SyncOperation(
      id: 'op-fk-test-1',
      deviceId: 'REMOTE-DEV',
      workspaceId: 'WS-R3',
      userId: 1,
      entityType: EntityKind.tx,
      entityId: '100',
      opType: OpKind.create,
      version: 1,
      parentOpId: '',
      payload: const {},
      deviceTime: nowIso,
      timestamp: nowIso,
    );

    final missCb = await findMissingForeignParent(
      db,
      'transactions',
      <String, Object?>{'cashbox_id': 99999},
      op,
    );
    expect(missCb?.table, 'cashboxes');
    expect(missCb?.id, '99999');

    final missWh = await findMissingForeignParent(
      db,
      'stock_moves',
      <String, Object?>{'warehouse_id': 88888},
      op,
    );
    expect(missWh?.table, 'warehouses');
    expect(missWh?.id, '88888');

    final missVoucher = await findMissingForeignParent(
      db,
      'cashbox_moves',
      <String, Object?>{'voucher_id': 77777},
      op,
    );
    expect(missVoucher?.table, 'vouchers');
    expect(missVoucher?.id, '77777');

    final missExpCat = await findMissingForeignParent(
      db,
      'transactions',
      <String, Object?>{'expense_category_id': 66666},
      op,
    );
    expect(missExpCat?.table, 'expense_categories');
    expect(missExpCat?.id, '66666');

    final legacyRow = <String, Object?>{
      'cashbox_id': 0,
      'warehouse_id': 0,
      'expense_category_id': 0,
    };
    final legacyResult = await findMissingForeignParent(
      db,
      'transactions',
      legacyRow,
      op,
    );
    expect(legacyResult, isNull);
    expect(legacyRow['cashbox_id'], isNull);
    expect(legacyRow['warehouse_id'], isNull);
    expect(legacyRow['expense_category_id'], isNull);
  });

  test('[SYN-H1] autoReplayResolvedQuarantine skips soft-deleted parent and caps corrupted op at kMaxReplayAttempts', () async {
    final now = DateTime.now();
    final nowIso = now.toIso8601String();
    final whId = await repo.saveWarehouse(
      Warehouse(name: 'محذوف', isDefault: true, createdAt: now, updatedAt: now),
    );
    await db.update(
      'warehouses',
      {'deleted_at': nowIso},
      where: 'id = ?',
      whereArgs: [whId],
    );

    final dummyOp = SyncOperation(
      id: 'op-q-softdel-1',
      deviceId: 'REMOTE-DEV',
      workspaceId: 'WS-R3',
      userId: 1,
      entityType: EntityKind.stockMove,
      entityId: '${newGlobalId()}',
      opType: OpKind.create,
      version: 1,
      parentOpId: '',
      payload: {'warehouse_id': whId},
      deviceTime: nowIso,
      timestamp: nowIso,
    );
    await SyncQuarantineStore.quarantineOp(
      db,
      op: dummyOp,
      reason: SyncQuarantineStore.kReasonMissingParentFk,
      missingParentTable: 'warehouses',
      missingParentId: '$whId',
    );
    final replayedDeleted = await SyncQuarantineStore.autoReplayResolvedQuarantine(
      repo,
      workspaceId: 'WS-R3',
    );
    expect(replayedDeleted, 0);

    // Corrupted JSON entry should increment attempts and stop at failed_manual
    await db.insert(SyncQuarantineStore.kTable, {
      'op_id': 'op-corrupt-1',
      'workspace_id': 'WS-R3',
      'device_id': 'REMOTE-DEV',
      'entity_type': 'tx',
      'entity_id': '123',
      'op_type': 'create',
      'payload': '{}',
      'op_json': '{not-valid-json',
      'reason': SyncQuarantineStore.kReasonMissingParentFk,
      'missing_parent_table': '',
      'missing_parent_id': '',
      'details': '',
      'status': 'pending',
      'attempts': SyncQuarantineStore.kMaxReplayAttempts - 1,
      'created_at': nowIso,
      'updated_at': nowIso,
      'resolved_at': '',
    });
    await SyncQuarantineStore.autoReplayResolvedQuarantine(
      repo,
      workspaceId: 'WS-R3',
    );
    final row = (await db.query(
      SyncQuarantineStore.kTable,
      where: 'op_id = ?',
      whereArgs: ['op-corrupt-1'],
    ))
        .single;
    expect(row['attempts'], SyncQuarantineStore.kMaxReplayAttempts);
    expect(row['status'], SyncQuarantineStore.kStatusFailedManual);
    expect('${row['details']}', contains('decode_error'));
  });

  test('[SES-H1] GoogleAuthService.signOut purges SharedPreferences session keys', () async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(FirebaseAuthRest.prefsWorkspaceIdKey, 'WS-R3');
    await prefs.setString(FirebaseAuthRest.prefsOwnerEmailKey, 'owner@example.com');
    await prefs.setString(FirebaseAuthRest.prefsUserRoleKey, 'owner');

    final auth = GoogleAuthService(db);
    await auth.signOut(keepDatabaseOpen: false);

    expect(prefs.getString(FirebaseAuthRest.prefsWorkspaceIdKey), isNull);
    expect(prefs.getString(FirebaseAuthRest.prefsOwnerEmailKey), isNull);
    expect(prefs.getString(FirebaseAuthRest.prefsUserRoleKey), isNull);
  });
}
