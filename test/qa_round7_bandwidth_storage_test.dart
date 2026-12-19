import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/sync/cloud_firebase_transport.dart';
import 'package:nexora_app/data/sync/cloud_join.dart';
import 'package:nexora_app/data/sync/firebase_auth_service.dart';
import 'package:nexora_app/data/sync/operation.dart';
import 'package:nexora_app/data/sync/sync_queue.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _FakeR7Cloud {
  final Map<String, Object?> store = {};
  final List<http.Request> requests = [];
  bool failNextPatch = false;
  bool indexNotDefinedOps = false;

  static http.Response _json(String body, int status) =>
      http.Response.bytes(utf8.encode(body), status,
          headers: {'content-type': 'application/json; charset=utf-8'});

  http.Client client() => MockClient((req) async {
        requests.add(req);
        final key = req.url.path;
        if (req.method == 'POST') {
          return _json(
              '{"idToken":"TOK-R7","refreshToken":"REF-R7","expiresIn":"3600","localId":"UID-R7"}',
              200);
        }
        if (req.method == 'PATCH') {
          if (failNextPatch) {
            failNextPatch = false;
            return _json('{"error":"Simulated batch error"}', 500);
          }
          final decoded = jsonDecode(req.body);
          final resp = <String, Object?>{};
          if (decoded is Map) {
            final base = key.replaceAll('.json', '');
            for (final e in decoded.entries) {
              final childKey = '$base/${Uri.encodeComponent('${e.key}')}.json';
              if (e.value == null) {
                store.remove(childKey);
              } else {
                store[childKey] = e.value;
                if (e.value is Map) {
                  final copy = Map<String, Object?>.from(e.value as Map);
                  if (copy['server_time'] is Map) {
                    copy['server_time'] = DateTime.now().millisecondsSinceEpoch;
                  }
                  if (copy['server_ts'] is Map) {
                    copy['server_ts'] = DateTime.now().millisecondsSinceEpoch;
                  }
                  resp['${e.key}'] = copy;
                }
              }
            }
          }
          return _json(jsonEncode(resp), 200);
        }
        if (req.method == 'PUT') {
          final decoded = jsonDecode(req.body);
          store[key] = decoded;
          if (decoded is Map) {
            final copy = Map<String, Object?>.from(decoded);
            if (copy['server_time'] is Map) {
              copy['server_time'] = DateTime.now().millisecondsSinceEpoch;
            }
            if (copy['server_ts'] is Map) {
              copy['server_ts'] = DateTime.now().millisecondsSinceEpoch;
            }
            return _json(jsonEncode(copy), 200);
          }
          return _json(req.body, 200);
        }
        if (req.method == 'DELETE') {
          store.remove(key);
          return _json('null', 200);
        }
        if (indexNotDefinedOps &&
            key.endsWith('/operations.json') &&
            req.url.queryParameters.containsKey('orderBy')) {
          return _json(
              '{"error":"Index not defined, add \\".indexOn\\" to your rules"}',
              400);
        }
        if (req.url.queryParameters['shallow'] == 'true') {
          if (store.containsKey(key) && store[key] != null) {
            return _json('true', 200);
          }
          final prefix = key.replaceAll('.json', '');
          final hasChild = store.keys.any((k) => k.startsWith('$prefix/'));
          return _json(hasChild ? 'true' : 'null', 200);
        }
        final v = store[key];
        if (v != null) return _json(jsonEncode(v), 200);
        final prefix = key.replaceAll('.json', '');
        final children = <String, Object?>{};
        for (final e in store.entries) {
          if (e.key.startsWith('$prefix/')) {
            final child =
                e.key.substring(prefix.length + 1).replaceAll('.json', '');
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

  const url = 'https://demo-r7.firebaseio.com';
  const ws = 'WS-R7';
  const rootPath = '/workspaces/$ws';

  late Directory tmp;
  late Database db;
  late Repo repo;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FirebaseAuthRest.setMockTokenForTest();
    tmp = await Directory.systemTemp.createTemp('nexora_r7_');
    db = await databaseFactory.openDatabase(
      '${tmp.path}/r7.db',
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
    await repo.setSetting('businessName', 'منشأة الجولة 7');
    await repo.setSetting('account.email', 'owner@r7.test');
    await repo.setSetting('phone', '777000007');
  });

  tearDown(() async {
    FirebaseAuthRest.clearMockForTest();
    if (db.isOpen) await db.close();
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  test('[BW-C2][STG-C2] catalog snapshot is lightweight and full snapshot excludes chat while keeping ERP tables', () async {
    final cat = await CloudJoin.buildCatalogSnapshot(repo, skipCatalogHeal: true);
    expect(cat.containsKey('items'), isTrue);
    expect(cat.containsKey('accounts'), isTrue);
    expect(cat.containsKey('transactions'), isFalse);
    expect(cat.containsKey('messages'), isFalse);
    expect(cat.containsKey('conversations'), isFalse);

    final full = await CloudJoin.buildWorkspaceSnapshot(
      repo,
      includeMediaThumbs: false,
      skipCatalogHeal: true,
    );
    expect(full['messages'], isEmpty);
    expect(full['conversations'], isEmpty);
    expect(full.containsKey('cashboxes'), isTrue);
    expect(full.containsKey('warehouses'), isTrue);
    expect(full.containsKey('employees'), isTrue);
    expect(full.containsKey('employee_ledger'), isTrue);
  });

  test('[BW-C4] compactOperations uses limitToFirst=500, PATCH batch delete, supports server_time, and skips full dump on missing index', () async {
    final c = _FakeR7Cloud();
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final cutoff = nowMs - 30 * 86400000;
    c.store['$rootPath/operations/OP-ST.json'] = {
      'id': 'OP-ST',
      'server_time': cutoff - 1000,
    };
    c.store['$rootPath/operations/OP-STS.json'] = {
      'id': 'OP-STS',
      'server_ts': cutoff - 2000,
    };
    c.store['$rootPath/operations/OP-KEEP.json'] = {
      'id': 'OP-KEEP',
      'server_time': nowMs,
    };

    final removed = await http.runWithClient(
      () => CloudJoin.compactOperations(
        backendUrl: url,
        workspaceId: ws,
        throughTsMs: cutoff,
      ),
      c.client,
    );
    expect(removed, 2);
    expect(c.store.containsKey('$rootPath/operations/OP-ST.json'), isFalse);
    expect(c.store.containsKey('$rootPath/operations/OP-STS.json'), isFalse);
    expect(c.store.containsKey('$rootPath/operations/OP-KEEP.json'), isTrue);
    expect(c.requests.any((r) => r.method == 'PATCH'), isTrue);
    expect(
      c.requests.any((r) => r.url.queryParameters['limitToFirst'] == '500'),
      isTrue,
    );

    // غياب الفهرس لا يسبب تنزيل /operations.json كاملة
    final c2 = _FakeR7Cloud()..indexNotDefinedOps = true;
    c2.store['$rootPath/operations/OP-X.json'] = {
      'id': 'OP-X',
      'server_ts': cutoff - 5000,
    };
    final removedMissingIdx = await http.runWithClient(
      () => CloudJoin.compactOperations(
        backendUrl: url,
        workspaceId: ws,
        throughTsMs: cutoff,
      ),
      c2.client,
    );
    expect(removedMissingIdx, 0);
    expect(
      c2.requests.where((r) =>
          r.method == 'GET' &&
          r.url.path.endsWith('/operations.json') &&
          !r.url.queryParameters.containsKey('orderBy')),
      isEmpty,
    );
  });

  test('[BW-H1][STG-H1] shallow joinSnapshot check, workspace-scoped invite pruning, and deleted_items TTL pruning', () async {
    final c = _FakeR7Cloud();
    final past = DateTime.now().subtract(const Duration(hours: 2));
    c.store['$rootPath/invites/INV-OLD.json'] = {
      'expiresAt': past.toIso8601String(),
    };
    c.store['$rootPath/joinSnapshot.json'] = {'data': {'accounts': []}};
    final purged = await http.runWithClient(
      () => CloudJoin.purgeStaleInviteArtifacts(
        backendUrl: url,
        workspaceId: ws,
      ),
      c.client,
    );
    expect(purged, isTrue);
    expect(
      c.requests.any((r) =>
          r.url.path.endsWith('/joinSnapshot.json') &&
          r.url.queryParameters['shallow'] == 'true'),
      isTrue,
    );

    c.requests.clear();
    c.store['/workspaces/_invite_index/invites/K1.json'] = {
      'ws': ws,
      'expiresAt': past.toIso8601String(),
    };
    c.store['/workspaces/_invite_index/invites/K-OTHER.json'] = {
      'ws': 'OTHER-WS',
      'expiresAt': past.toIso8601String(),
    };
    await http.runWithClient(
      () => CloudJoin.pruneExpiredInviteIndex(
        backendUrl: url,
        workspaceId: ws,
      ),
      c.client,
    );
    expect(
      c.requests.any((r) =>
          r.url.queryParameters['orderBy'] == jsonEncode('ws') &&
          r.url.queryParameters['equalTo'] == jsonEncode(ws)),
      isTrue,
    );
    expect(c.store.containsKey('/workspaces/_invite_index/invites/K1.json'), isFalse);
    expect(
        c.store.containsKey('/workspaces/_invite_index/invites/K-OTHER.json'),
        isTrue);

    final oldMs = DateTime.now()
        .subtract(const Duration(days: 120))
        .millisecondsSinceEpoch;
    final newMs = DateTime.now().millisecondsSinceEpoch;
    c.store['$rootPath/deleted_items/1.json'] = {
      'id': '1',
      'server_time': oldMs,
    };
    c.store['$rootPath/deleted_items/2.json'] = {
      'id': '2',
      'server_time': newMs,
    };
    final delRemoved = await http.runWithClient(
      () => CloudJoin.pruneExpiredDeletedItems(
        backendUrl: url,
        workspaceId: ws,
      ),
      c.client,
    );
    expect(delRemoved, 1);
    expect(c.store.containsKey('$rootPath/deleted_items/1.json'), isFalse);
    expect(c.store.containsKey('$rootPath/deleted_items/2.json'), isTrue);
  });

  test('[BW-M1] SyncQueue keeps pending status and lengthens backoff for non-transient errors', () async {
    final nowIso = DateTime.now().toIso8601String();
    await db.insert('operations', {
      'id': 'OP-Q1',
      'device_id': 'DEV-R7',
      'workspace_id': ws,
      'entity_type': 'account',
      'entity_id': '1',
      'op_type': 'create',
      'version': 1,
      'parent_op_id': '',
      'payload': '{}',
      'device_time': nowIso,
      'timestamp': nowIso,
      'synced': 0,
    });
    final qId = await db.insert('sync_queue', {
      'operation_id': 'OP-Q1',
      'status': SyncStatus.pending.name,
      'target': 'cloud',
      'attempts': 1,
      'last_error': '',
      'next_try_at': '',
      'created_at': nowIso,
      'updated_at': nowIso,
    });
    final q = SyncQueueOps(db);
    await q.markFailed(qId, StateError('cloud-http-400: bad payload'));
    final row =
        (await db.query('sync_queue', where: 'id = ?', whereArgs: [qId])).single;
    expect(row['status'], SyncStatus.pending.name,
        reason: 'لا تُسقط أي عملية مالية بصمت');
    final nextTry = DateTime.parse('${row['next_try_at']}');
    expect(nextTry.difference(DateTime.now()).inMinutes, greaterThanOrEqualTo(28));
  });

  test('[BW-H3] pushBatch uses single PATCH and falls back to per-op PUT on batch error', () async {
    final c = _FakeR7Cloud();
    final nowIso = DateTime.now().toIso8601String();
    final transport = CloudFirebaseTransport(
      repo: repo,
      dbProvider: () async => db,
      backendUrl: url,
      workspaceId: ws,
      idTokenProvider: () async => 'TOK-R7',
    );
    final ops = [
      SyncOperation(
        id: 'OP-B1',
        deviceId: 'DEV-R7',
        workspaceId: ws,
        userId: 1,
        entityType: EntityKind.account,
        entityId: '1',
        opType: OpKind.create,
        version: 1,
        parentOpId: '',
        payload: {'id': 1, 'name': 'صندوق'},
        deviceTime: nowIso,
        timestamp: nowIso,
      ),
      SyncOperation(
        id: 'OP-B2',
        deviceId: 'DEV-R7',
        workspaceId: ws,
        userId: 1,
        entityType: EntityKind.account,
        entityId: '2',
        opType: OpKind.create,
        version: 1,
        parentOpId: '',
        payload: {'id': 2, 'name': 'عميل'},
        deviceTime: nowIso,
        timestamp: nowIso,
      ),
    ];

    final okRes = await http.runWithClient(
      () => transport.pushBatch(ops),
      c.client,
    );
    expect(okRes.every((r) => r.error == null), isTrue);
    expect(c.requests.where((r) => r.method == 'PATCH').length, 1);

    c.requests.clear();
    c.failNextPatch = true;
    final fbRes = await http.runWithClient(
      () => transport.pushBatch(ops),
      c.client,
    );
    expect(fbRes.every((r) => r.error == null), isTrue);
    expect(c.requests.where((r) => r.method == 'PUT').length, 2);
  });
}
