import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexora_app/core/accounting.dart';
import 'package:nexora_app/core/cloud_config.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/media_paths.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/core/sfx.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/sync/apply_remote.dart';
import 'package:nexora_app/data/sync/cloud_join.dart';
import 'package:nexora_app/data/sync/conflict_resolver.dart';
import 'package:nexora_app/data/sync/operation.dart';
import 'package:nexora_app/data/sync/sync_queue.dart';
import 'package:nexora_app/ui/tx_share.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  debugDefaultBackendUrlOverride = '';
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  setUpAll(() async {
    Sfx.setMuted(true);
    SharedPreferences.setMockInitialValues({});
  });

  Future<(Database, Repo, Directory)> openTestDb(String tag) async {
    final tmp = await Directory.systemTemp.createTemp('nexora_sync_fix_$tag');
    MediaPaths.docsDirForTesting = tmp.path;
    final db = await databaseFactory.openDatabase(
      '${tmp.path}/test.db',
      options: OpenDatabaseOptions(
        onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON'),
      ),
    );
    await AppDatabase.createSchema(db);
    await AppDatabase.migrateToV34(db);
    final repo = Repo(databaseProvider: () async => db);
    await repo.initSyncInfra();
    await db.update('devices', {'is_owner': 1});
    return (db, repo, tmp);
  }

  Future<void> closeTestDb(Database db, Directory tmp) async {
    try {
      await db.close();
    } catch (_) {}
    try {
      if (await tmp.exists()) {
        await tmp.delete(recursive: true);
      }
    } catch (_) {}
  }

  test('normalizeRosterUserRoleCode rejects generic member/owner fallbacks', () {
    expect(normalizeRosterUserRoleCode('member'), '');
    expect(normalizeRosterUserRoleCode('MEMBER'), '');
    expect(normalizeRosterUserRoleCode('owner'), '');
    expect(normalizeRosterUserRoleCode(''), '');
    expect(normalizeRosterUserRoleCode(null), '');
    expect(normalizeRosterUserRoleCode('accountant'), 'accountant');
    expect(normalizeRosterUserRoleCode('agent'), 'agent');
    expect(normalizeRosterUserRoleCode('cashier'), 'cashier');
    expect(normalizeRosterUserRoleCode('admin'), 'admin');
    expect(normalizeRosterUserRoleCode('viewer'), 'viewer');
    expect(normalizeRosterUserRoleCode('unknown_xyz'), '');
  });

  test('SyncQueueOps.pickPending sorts chronologically regardless of attempts', () async {
    final (db, _, tmp) = await openTestDb('queue_order');
    try {
      final queue = SyncQueueOps(db);
      const tCreate = '2026-12-14T10:00:00.000Z';
      const tDelete = '2026-12-14T10:01:00.000Z';

      await db.insert('operations', {
        'id': 'op-create-1',
        'device_id': 'DEV-A',
        'workspace_id': 'ws-1',
        'user_id': 1,
        'entity_type': 'tx',
        'entity_id': '9001',
        'op_type': 'create',
        'version': 1,
        'parent_op_id': '',
        'payload': '{}',
        'device_time': tCreate,
        'timestamp': tCreate,
        'synced': 0,
        'is_synced': 0,
      });
      await db.insert('operations', {
        'id': 'op-delete-2',
        'device_id': 'DEV-A',
        'workspace_id': 'ws-1',
        'user_id': 1,
        'entity_type': 'tx',
        'entity_id': '9001',
        'op_type': 'delete_',
        'version': 2,
        'parent_op_id': '',
        'payload': '{}',
        'device_time': tDelete,
        'timestamp': tDelete,
        'synced': 0,
        'is_synced': 0,
      });

      final qCreate = await queue.enqueue('op-create-1');
      final qDelete = await queue.enqueue('op-delete-2');
      // Even if create retried multiple times while delete has 0 attempts,
      // create MUST still be picked before delete!
      await db.update(
        'sync_queue',
        {'attempts': 3, 'next_try_at': ''},
        where: 'id = ?',
        whereArgs: [qCreate],
      );
      await db.update(
        'sync_queue',
        {'attempts': 0, 'next_try_at': ''},
        where: 'id = ?',
        whereArgs: [qDelete],
      );

      final picked = await queue.pickPending(limit: 10);
      expect(picked.map((r) => r['operation_id']).toList(), [
        'op-create-1',
        'op-delete-2',
      ]);
    } finally {
      await closeTestDb(db, tmp);
    }
  });

  test('ApplyRemoteOp records delete tombstone and blocks stale create', () async {
    final (db, repo, tmp) = await openTestDb('tombstone');
    try {
      final resolver = ConflictResolver();
      final deleteOp = SyncOperation(
        id: 'op-del-101',
        deviceId: 'DEV-OTHER',
        workspaceId: repo.requireWorkspaceId,
        userId: 1,
        entityType: EntityKind.account,
        entityId: '77777',
        opType: OpKind.delete_,
        version: 2,
        parentOpId: '',
        payload: {
          'id': 77777,
          'name': 'حساب محذوف',
          'deleted_at': '2026-12-14T10:05:00.000Z',
          'created_at': '2026-12-14T10:00:00.000Z',
          'updated_at': '2026-12-14T10:05:00.000Z',
        },
        deviceTime: '2026-12-14T10:05:00.000Z',
        timestamp: '2026-12-14T10:05:00.000Z',
        serverTime: '1797242700000',
      );
      final staleCreateOp = SyncOperation(
        id: 'op-cre-100',
        deviceId: 'DEV-OTHER',
        workspaceId: repo.requireWorkspaceId,
        userId: 1,
        entityType: EntityKind.account,
        entityId: '77777',
        opType: OpKind.create,
        version: 1,
        parentOpId: '',
        payload: {
          'id': 77777,
          'name': 'حساب محذوف',
          'created_at': '2026-12-14T10:00:00.000Z',
          'updated_at': '2026-12-14T10:00:00.000Z',
        },
        deviceTime: '2026-12-14T10:00:00.000Z',
        timestamp: '2026-12-14T10:00:00.000Z',
        serverTime: '1797242400000',
      );

      await db.transaction((txn) async {
        final appliedDel =
            await repo.applyRemoteOperation(txn, deleteOp, resolver);
        expect(appliedDel, isFalse);
      });

      final storedTombstone = await db.query(
        'operations',
        where: 'id = ?',
        whereArgs: ['op-del-101'],
      );
      expect(storedTombstone, hasLength(1));

      await db.transaction((txn) async {
        final appliedStaleCreate =
            await repo.applyRemoteOperation(txn, staleCreateOp, resolver);
        expect(appliedStaleCreate, isFalse);
      });

      final accRows = await db.query(
        'accounts',
        where: 'id = ?',
        whereArgs: [77777],
      );
      expect(accRows, isEmpty);
    } finally {
      await closeTestDb(db, tmp);
    }
  });

  test('Repo.counts filters soft-deleted accounts and emptyTrash purges orphan deleted accounts', () async {
    final (db, repo, tmp) = await openTestDb('counts_purge');
    try {
      final now = DateTime.now();
      final acc1Id = await repo.saveAccount(Account(
        name: 'عميل نشط',
        createdAt: now,
        updatedAt: now,
      ));
      final acc2Id = await repo.saveAccount(Account(
        name: 'عميل محذوف',
        createdAt: now,
        updatedAt: now,
      ));
      expect(acc1Id, greaterThan(0));
      expect(acc2Id, greaterThan(0));

      await repo.deleteAccount(acc2Id);

      // Before trash purge, raw table has 2 accounts, but counts() must show 1 active account.
      final rawBefore = await db.query('accounts');
      expect(rawBefore, hasLength(2));
      final statsBefore = await repo.counts();
      expect(statsBefore['accounts'], 1);

      await repo.emptyTrash();
      final rawAfter = await db.query('accounts');
      expect(rawAfter.map((r) => r['id']).toList(), [acc1Id]);
    } finally {
      await closeTestDb(db, tmp);
    }
  });

  test('setDevicePermissions preserves member PIN and password on role update', () async {
    final (db, repo, tmp) = await openTestDb('preserve_pin');
    try {
      final now = DateTime.now().toIso8601String();
      await db.insert('users', {
        'id': 501,
        'workspace_id': repo.requireWorkspaceId,
        'name': 'سعيد المحاسب',
        'role': 'accountant',
        'pin': 'hashed-pin-1234',
        'password': 'hashed-password-xyz',
        'permissions': 'view_accounts',
        'device_id': 'DEV-MEM-1',
        'is_me': 0,
        'active': 1,
        'deleted_at': '',
        'created_at': now,
        'updated_at': now,
      });
      await db.insert('devices', {
        'id': 'DEV-MEM-1',
        'workspace_id': repo.requireWorkspaceId,
        'name': 'هاتف سعيد',
        'platform': 'android',
        'user_id': 501,
        'is_paired': 1,
        'is_owner': 0,
        'created_at': now,
        'updated_at': now,
      });

      await repo.setDevicePermissions(
        'DEV-MEM-1',
        UserRole.agent,
        const {'view_accounts', 'add_tx', 'edit_tx'},
      );

      final updated = await db.query(
        'users',
        where: 'id = ?',
        whereArgs: [501],
        limit: 1,
      );
      expect(updated, hasLength(1));
      expect(updated.first['role'], 'agent');
      expect(updated.first['pin'], 'hashed-pin-1234');
      expect(updated.first['password'], 'hashed-password-xyz');
    } finally {
      await closeTestDb(db, tmp);
    }
  });

  test('ApplyRemoteOp suppresses notifications for __media_backfill item updates', () async {
    final (db, repo, tmp) = await openTestDb('media_backfill_notif');
    try {
      final resolver = ConflictResolver();
      await repo.setSetting('allow_cloud_media_sync', '1');
      final now = DateTime.now();
      await db.insert('items', {
        'id': 8801,
        'workspace_id': repo.requireWorkspaceId,
        'name': 'خازن راموس قوة 10الف',
        'sell_price': 1500,
        'quantity': 5,
        'image': '',
        'deleted_at': '',
        'is_deleted': 0,
        'is_active': 1,
        'archived': 0,
        'created_at': now.toIso8601String(),
        'updated_at': now.toIso8601String(),
      });
      final itemRows = await db.query('items', where: 'id = 8801');
      final basePayload = Map<String, Object?>.from(itemRows.first)
        ..['__media_backfill'] = 1
        ..['__qty_changed'] = 0
        ..['thumb_b64'] = base64Encode(const <int>[
          0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
        ]);

      final op = SyncOperation(
        id: 'op-media-backfill-8801',
        deviceId: 'DEV-OTHER',
        workspaceId: repo.requireWorkspaceId,
        userId: 1,
        entityType: EntityKind.item,
        entityId: '8801',
        opType: OpKind.update,
        version: 2,
        parentOpId: '',
        payload: basePayload,
        deviceTime: now.add(const Duration(seconds: 2)).toIso8601String(),
        timestamp: now.add(const Duration(seconds: 2)).toIso8601String(),
        serverTime: '${now.millisecondsSinceEpoch + 2000}',
      );

      await db.transaction((txn) async {
        final applied = await repo.applyRemoteOperation(txn, op, resolver);
        expect(applied, isTrue);
      });

      final notifs = await db.query('notifications');
      expect(notifs, isEmpty);
    } finally {
      await closeTestDb(db, tmp);
    }
  });

  test('TxShare distinguishes user-attached proof photos from generated receipts', () async {
    final tmp = await Directory.systemTemp.createTemp('nexora_tx_share_test');
    try {
      MediaPaths.docsDirForTesting = tmp.path;
      final attachedFile = File('${tmp.path}/images/tx-123456.png')
        ..createSync(recursive: true)
        ..writeAsBytesSync(const [1, 2, 3, 4]);
      final receiptFile = File('${tmp.path}/receipts/receipt-999.png')
        ..createSync(recursive: true)
        ..writeAsBytesSync(const [1, 2, 3, 4]);

      expect(TxShare.isGeneratedReceiptPath(receiptFile.path), isTrue);
      expect(TxShare.isGeneratedReceiptPath(attachedFile.path), isFalse);

      final now = DateTime.now();
      final txWithPhoto = Tx(
        id: 1,
        type: OpType.debit,
        amount: 500,
        image: 'images/tx-123456.png',
        date: now,
        createdAt: now,
        updatedAt: now,
      );
      expect(
        TxShare.resolveAttachedProofPhotoPath(txWithPhoto),
        attachedFile.path,
      );

      final txWithGeneratedOnly = Tx(
        id: 2,
        type: OpType.debit,
        amount: 500,
        image: receiptFile.path,
        date: now,
        createdAt: now,
        updatedAt: now,
      );
      expect(
        TxShare.resolveAttachedProofPhotoPath(txWithGeneratedOnly),
        isEmpty,
      );
    } finally {
      if (await tmp.exists()) {
        await tmp.delete(recursive: true);
      }
    }
  });
}
