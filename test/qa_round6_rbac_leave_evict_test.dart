import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/sync/apply_remote.dart';
import 'package:nexora_app/data/sync/cloud_join.dart';
import 'package:nexora_app/data/sync/conflict_resolver.dart';
import 'package:nexora_app/data/sync/firebase_auth_service.dart';
import 'package:nexora_app/data/sync/operation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _FakeR6Cloud {
  final Map<String, Object?> store = {};
  final Set<String> forbidPaths = {};

  static http.Response _json(String body, int status) =>
      http.Response.bytes(utf8.encode(body), status,
          headers: {'content-type': 'application/json; charset=utf-8'});

  http.Client client() => MockClient((req) async {
        if (req.method == 'POST') {
          return _json(
              '{"idToken":"TOK-R6","refreshToken":"REF-R6","expiresIn":"3600","localId":"UID-R6"}',
              200);
        }
        final key = req.url.path;
        if (forbidPaths.any((p) => key.contains(p))) {
          return _json('{"error":"Permission denied"}', 403);
        }
        if (req.method == 'PUT') {
          store[key] = jsonDecode(req.body);
          return _json(req.body, 200);
        }
        if (req.method == 'DELETE') {
          final bare = key.replaceAll('.json', '');
          store.remove(key);
          store.removeWhere((k, _) => k.startsWith('$bare/'));
          return _json('null', 200);
        }
        final v = store[key];
        if (v != null) return _json(jsonEncode(v), 200);
        final prefix = key.replaceAll('.json', '');
        final children = <String, Object?>{};
        for (final e in store.entries) {
          if (e.key.startsWith('$prefix/')) {
            final child = e.key.substring(prefix.length + 1).replaceAll('.json', '');
            if (!child.contains('/')) {
              children[Uri.decodeComponent(child)] = e.value;
            }
          }
        }
        if (children.isNotEmpty) return _json(jsonEncode(children), 200);
        return _json('null', 200);
      });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  const url = 'https://demo-r6.firebaseio.com';
  const ws = 'WS-R6';
  const rootPath = '/workspaces/$ws';

  late Directory tmp;
  late Database db;
  late Repo repo;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FirebaseAuthRest.setMockTokenForTest();
    tmp = await Directory.systemTemp.createTemp('nexora_r6_');
    db = await databaseFactory.openDatabase(
      '${tmp.path}/r6.db',
      options: OpenDatabaseOptions(
        onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON'),
      ),
    );
    await AppDatabase.createSchema(db);
    await AppDatabase.ensureFullSchema(db);
    AppDatabase.overrideForTest(db);
    repo = Repo(databaseProvider: () async => db);
    await repo.initSyncInfra();
    await repo.bindWorkspaceId(ws);
    await repo.setSetting('businessName', 'منشأة الجولة 6');
    await repo.setSetting('account.email', 'owner@r6.test');
    await repo.setSetting('phone', '777000000');
  });

  tearDown(() async {
    FirebaseAuthRest.clearMockForTest();
    if (db.isOpen) await db.close();
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  test('[RBAC-C1][GHOST-C2] manager role does not revert on member heartbeat and reinstated_at is preserved', () async {
    final c = _FakeR6Cloud();
    final now = DateTime.now();
    final pastIso = now.subtract(const Duration(minutes: 10)).toIso8601String();
    final futureHeartbeatIso = now.add(const Duration(hours: 1)).toIso8601String();
    final reinstatedIso = now.subtract(const Duration(minutes: 5)).toIso8601String();

    final memberUid = await repo.saveUser(
      AppUser(
        name: 'سعيد العضو',
        email: 'member@r6.test',
        role: UserRole.cashier,
        permissions: defaultPerms(UserRole.cashier),
        deviceId: 'DEV-MEM-1',
        createdAt: now,
        updatedAt: now,
      ),
    );
    await db.insert('devices', {
      'id': 'DEV-MEM-1',
      'workspace_id': ws,
      'name': 'جهاز سعيد',
      'user_id': memberUid,
      'is_owner': 0,
      'is_paired': 1,
      'revoked_at': '',
      'expelled_at': '',
      'created_at': pastIso,
      'updated_at': pastIso,
    });
    // السحابة تحمل دوراً قديماً (accountant) لكن طابع نبضة متقدم +1 ساعة و reinstated_at يجب الحفاظ عليه
    c.store['$rootPath/roster/DEV-MEM-1.json'] = {
      'id': 'DEV-MEM-1',
      'workspace_id': ws,
      'name': 'جهاز سعيد',
      'user_id': memberUid,
      'user_role': 'accountant',
      'user_permissions': 'add_tx,edit_tx,view_reports',
      'is_paired': 1,
      'reinstated_at': reinstatedIso,
      'updated_at': futureHeartbeatIso,
    };

    await http.runWithClient(
      () => CloudJoin.syncRoster(repo, db, backendUrl: url, workspaceId: ws),
      c.client,
    );

    final uAfter = (await db.query('users', where: 'id = ?', whereArgs: [memberUid])).single;
    expect(uAfter['role'], 'cashier', reason: 'نبضة العضو لا يجوز أن تعيد الدور القديم');

    final pushed = c.store['$rootPath/roster/DEV-MEM-1.json'] as Map<String, dynamic>;
    expect(pushed['user_role'], 'cashier');
    expect(pushed['reinstated_at'], reinstatedIso, reason: 'يجب الحفاظ على reinstated_at عبر دورات PUT');
    expect((pushed['role_updated_at_ms'] as num?) ?? 0, greaterThan(0));
  });

  test('[LEAVE-P0] approved leave keeps joinRequests and evictions readable even if /members removed (403 on evictions)', () async {
    final c = _FakeR6Cloud();
    const devId = 'DEV-LEAVE-1';
    c.store['$rootPath/joinRequests/$devId.json'] = {
      'deviceId': devId,
      'uid': 'UID-MEMBER-1',
      'kind': 'leave',
      'status': 'approved',
      'requestedAt': DateTime.now().toIso8601String(),
    };
    c.store['$rootPath/roster/$devId.json'] = {
      'id': devId,
      'uid': 'UID-MEMBER-1',
      'is_paired': 1,
    };

    await http.runWithClient(
      () => CloudJoin.expelMemberCompletely(
        repo,
        backendUrl: url,
        workspaceId: ws,
        deviceId: devId,
        reason: 'leave_approved',
        keepLeaveApprovalSignal: true,
      ),
      c.client,
    );

    final ev = c.store['$rootPath/evictions/$devId.json'] as Map<String, dynamic>?;
    expect(ev, isNotNull);
    expect(ev!['status'], 'expelled');
    expect(ev['ack_by_member'], false);
    expect(ev['reason'], 'leave_approved');
    expect(ev['uid'], 'UID-MEMBER-1');
    expect(c.store['$rootPath/joinRequests/$devId.json'], isNotNull,
        reason: 'طلب المغادرة المعتمد يجب أن يبقى مقروءاً للعضو حتى يؤكد استهلاكه');

    // حتى لو أعاد Firebase 403 على evictions و roster بعد إزالة members/$uid
    c.forbidPaths.addAll(['/evictions/', '/roster/']);
    final kind = await http.runWithClient(
      () => CloudJoin.evictionKind(
        backendUrl: url,
        workspaceId: ws,
        deviceId: devId,
      ),
      c.client,
    );
    expect(kind, 'expelled');
  });

  test('[RBAC-C3] applyRemoteOperation does not grant accountant can_delete_tx and ignores stale user_permissions ops', () async {
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final olderIso = DateTime.fromMillisecondsSinceEpoch(nowMs - 60000).toIso8601String();
    final freshIso = DateTime.fromMillisecondsSinceEpoch(nowMs).toIso8601String();
    final resolver = ConflictResolver();
    await db.insert(
      'devices',
      {
        'id': 'DEV-OWNER',
        'workspace_id': ws,
        'name': 'جهاز المالك',
        'user_id': 1,
        'is_owner': 1,
        'is_paired': 1,
        'revoked_at': '',
        'expelled_at': '',
        'created_at': olderIso,
        'updated_at': olderIso,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );

    await repo.applyRemoteOperation(
      db,
      SyncOperation(
        id: 'op-acc-1',
        deviceId: 'DEV-OWNER',
        workspaceId: ws,
        userId: 1,
        parentOpId: '',
        entityType: EntityKind.user,
        entityId: '701',
        opType: OpKind.create,
        version: 1,
        deviceTime: freshIso,
        timestamp: freshIso,
        serverTime: '$nowMs',
        payload: {
          'id': 701,
          'workspace_id': ws,
          'name': 'محاسب',
          'email': 'acc701@r6.test',
          'role': 'accountant',
          'permissions': 'add_tx,edit_tx,view_reports',
          'updated_at': freshIso,
        },
      ),
      resolver,
    );

    final permRow = (await db.query(
      'user_permissions',
      where: 'user_email = ?',
      whereArgs: ['acc701@r6.test'],
    ))
        .single;
    expect(permRow['can_delete_tx'], 0,
        reason: 'المحاسب لا يُمنح can_delete_tx تلقائياً بلا صلاحية صريحة');

    // محاولة تطبيق عملية أقدم لتغيير الدور إلى cashier لا يجب أن تمحو user_permissions الأحدث
    await repo.applyRemoteOperation(
      db,
      SyncOperation(
        id: 'op-acc-stale',
        deviceId: 'DEV-OWNER',
        workspaceId: ws,
        userId: 1,
        parentOpId: '',
        entityType: EntityKind.user,
        entityId: '701',
        opType: OpKind.update,
        version: 2,
        deviceTime: olderIso,
        timestamp: olderIso,
        serverTime: '${nowMs - 60000}',
        payload: {
          'id': 701,
          'workspace_id': ws,
          'name': 'محاسب',
          'email': 'acc701@r6.test',
          'role': 'cashier',
          'permissions': 'add_tx',
          'updated_at': olderIso,
        },
      ),
      resolver,
    );
    final permAfterStale = (await db.query(
      'user_permissions',
      where: 'user_email = ?',
      whereArgs: ['acc701@r6.test'],
    ))
        .single;
    expect(permAfterStale['role'], 'accountant');
  });

  test('[GHOST-C1] reconcileRosterWithLocal keeps member visible when missing from partial cloud response without eviction witness', () async {
    final c = _FakeR6Cloud();
    final me = (await repo.settings())['sync.deviceId'] ?? '';
    c.store['$rootPath/roster/$me.json'] = {
      'id': me,
      'is_owner': 1,
      'is_paired': 1,
    };
    await db.insert('devices', {
      'id': 'DEV-TEMP-MISSING',
      'workspace_id': ws,
      'name': 'عضو غائب مؤقتاً',
      'is_owner': 0,
      'is_paired': 1,
      'revoked_at': '',
      'expelled_at': '',
      'created_at': DateTime.now().toIso8601String(),
      'updated_at': DateTime.now().toIso8601String(),
    });

    final fixed = await http.runWithClient(
      () => CloudJoin.reconcileRosterWithLocal(repo, backendUrl: url, workspaceId: ws),
      c.client,
    );
    expect(fixed, 0);
    final dev = (await db.query('devices', where: 'id = ?', whereArgs: ['DEV-TEMP-MISSING'])).single;
    expect(dev['is_paired'], 1);
    expect('${dev['expelled_at']}', isEmpty);
  });
}
