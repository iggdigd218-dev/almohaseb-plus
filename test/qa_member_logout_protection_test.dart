import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:nexora_app/core/cloud_config.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/sync/cloud_firebase_transport.dart';
import 'package:nexora_app/data/sync/cloud_join.dart';
import 'package:nexora_app/data/sync/device_id.dart';
import 'package:nexora_app/data/sync/device_registry.dart';
import 'package:nexora_app/data/sync/firebase_auth_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _FakeCloud {
  final Map<String, Object?> store = {};
  final List<String> deletedPaths = [];

  static http.Response _json(String body, int status) =>
      http.Response.bytes(utf8.encode(body), status,
          headers: {'content-type': 'application/json; charset=utf-8'});

  http.Client client() => MockClient((req) async {
        if (req.method == 'POST') {
          if (req.url.host.contains('securetoken')) {
            return _json(
                '{"id_token":"TOK-QA","refresh_token":"REF-QA",'
                '"expires_in":"3600","user_id":"UID-QA"}',
                200);
          }
          return _json(
              '{"idToken":"TOK-QA","refreshToken":"REF-QA",'
              '"expiresIn":"3600","localId":"UID-QA"}',
              200);
        }
        final key = req.url.path;
        if (req.method == 'PUT' || req.method == 'PATCH') {
          final decoded = jsonDecode(req.body);
          if (req.method == 'PATCH' &&
              decoded is Map &&
              store[key] is Map) {
            final cur = Map<String, Object?>.from(store[key] as Map);
            for (final e in decoded.entries) {
              cur['${e.key}'] = e.value;
            }
            store[key] = cur;
          } else {
            store[key] = decoded;
          }
          return _json(req.body, 200);
        }
        if (req.method == 'DELETE') {
          deletedPaths.add(key);
          final bare = key.replaceAll('.json', '');
          store.remove(key);
          store.removeWhere((k, _) => k.startsWith('$bare/'));
          return _json('null', 200);
        }
        final v = store[key];
        if (v != null) return _json(jsonEncode(v), 200);
        final prefix = key.replaceAll('.json', '');
        final shallow = req.url.queryParameters['shallow'] == 'true';
        final children = <String, Object?>{};
        for (final e in store.entries) {
          if (e.key.startsWith('$prefix/')) {
            var child = e.key.substring(prefix.length + 1);
            if (shallow) child = child.split('/').first;
            child = child.replaceAll('.json', '');
            children[Uri.decodeComponent(child)] = shallow ? true : e.value;
          }
        }
        if (children.isNotEmpty) return _json(jsonEncode(children), 200);
        return _json('null', 200);
      });

  void put(String path, Object? value) => store[path] = value;
  bool has(String path) => store.containsKey(path);
}

const _url = 'https://qa-member-protect.firebaseio.com';
const _ws = 'WS-QA-PROTECT';
String get _root => '/workspaces/$_ws';

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  late Directory tmp;
  late Database db;
  late Repo repo;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    debugDefaultBackendUrlOverride = '';
    debugHardwareFingerprintOverride = () => 'fp-qa-member-protect';
    tmp = await Directory.systemTemp.createTemp('nexora_mprot_');
    db = await databaseFactory.openDatabase('${tmp.path}/o.db',
        options: OpenDatabaseOptions(
            onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON')));
    await AppDatabase.createSchema(db);
    repo = Repo(databaseProvider: () async => db);
    await repo.initSyncInfra();
    await repo.setSetting('cloudBackendUrl', _url);
    await db.delete('workspaces');
    await db.insert('workspaces', {
      'id': _ws,
      'name': 'منشأة حماية الأعضاء',
      'created_at': DateTime.now().toIso8601String(),
      'updated_at': DateTime.now().toIso8601String(),
    });
    await repo.setSetting('sync.workspaceId', _ws);
    await repo.refreshWorkspaceId();
    FirebaseAuthRest.setMockTokenForTest();
  });

  tearDown(() async {
    debugHardwareFingerprintOverride = null;
    FirebaseAuthRest.clearMockForTest();
    await db.close();
    await tmp.delete(recursive: true);
  });

  Future<void> configureAsMember(String devId, {int joinedAtMs = 0}) async {
    final nowIso = DateTime.now().toIso8601String();
    await db.update(
      'devices',
      {
        'is_owner': 0,
        'is_paired': 1,
        'revoked_at': '',
        'expelled_at': '',
        'user_id': 77,
        'created_at': nowIso,
        'updated_at': nowIso,
      },
      where: 'id = ?',
      whereArgs: [devId],
    );
    await db.insert(
      'users',
      {
        'id': 77,
        'name': 'عضو محمي',
        'role': 'cashier',
        'pin': '',
        'password': '',
        'permissions': 'add_tx',
        'is_me': 1,
        'active': 1,
        'workspace_id': _ws,
        'deleted_at': '',
        'created_at': nowIso,
        'updated_at': nowIso,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await db.insert(
      'sync_meta',
      {'key': 'workspaceMode', 'value': 'member'},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    if (joinedAtMs > 0) {
      await repo.setSetting('sync.joinedAtMs', '$joinedAtMs');
    }
  }

  test('MLOG-01 غياب العضو العابر من الروستر يوقف المزامنة دون طرد أو مسح البيانات',
      () async {
    final c = _FakeCloud();
    final devId = (await repo.settings())['sync.deviceId'] ?? '';
    final oldJoinMs = DateTime.now().millisecondsSinceEpoch - 180000;
    await configureAsMember(devId, joinedAtMs: oldJoinMs);
    await db.insert(
      'sync_meta',
      {
        'key': 'lastRosterPush:$_ws',
        'value': DateTime.now().toIso8601String(),
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    // المدير موجود في الروستر، ولا يوجد سجل للعضو ولا أي شاهدة في /evictions.
    c.put('$_root/roster/DEVICE-OWNER.json', {
      'id': 'DEVICE-OWNER',
      'is_owner': 1,
      'is_paired': 1,
      'revoked_at': '',
      'expelled_at': '',
    });

    await http.runWithClient(
      () => CloudJoin.syncRoster(repo, db, backendUrl: _url, workspaceId: _ws),
      c.client,
    );

    expect(await repo.amIExpelled(), isTrue,
        reason: 'بوابة المزامنة تتوقف احترازياً عند غياب العقدة');
    expect(await repo.amIPermanentlyExpelled(), isFalse,
        reason: 'بلا شاهدة طرد صريحة لا يُوسم العضو بطرد نهائي ولا يُطرد للشاشة الأولى');
    expect(await repo.isWorkspacePermanentlyExpelled(), isFalse);
  });

  test('MLOG-02 جهاز العضو لا يحذف أبداً عقد المالك أو النظراء عند تشابه البصمة',
      () async {
    final c = _FakeCloud();
    final devId = (await repo.settings())['sync.deviceId'] ?? '';
    await configureAsMember(devId,
        joinedAtMs: DateTime.now().millisecondsSinceEpoch);
    final fpHash = await ensureHardwareFingerprintHash(repo);

    c.put('$_root/roster/DEVICE-OWNER.json', {
      'id': 'DEVICE-OWNER',
      'is_owner': 1,
      'role': 'owner',
      'is_paired': 1,
      'fingerprint': fpHash,
      'hw_fingerprint': fpHash,
      'revoked_at': '',
      'expelled_at': '',
    });
    c.put('$_root/roster/$devId.json', {
      'id': devId,
      'is_owner': 0,
      'is_paired': 1,
      'fingerprint': fpHash,
      'hw_fingerprint': fpHash,
      'revoked_at': '',
      'expelled_at': '',
    });
    c.put('$_root/roster/DEVICE-OTHER-MEMBER.json', {
      'id': 'DEVICE-OTHER-MEMBER',
      'is_owner': 0,
      'is_paired': 1,
      'fingerprint': fpHash,
      'hw_fingerprint': fpHash,
      'revoked_at': '',
      'expelled_at': '',
    });

    await http.runWithClient(
      () => CloudJoin.syncRoster(repo, db, backendUrl: _url, workspaceId: _ws),
      c.client,
    );

    expect(c.has('$_root/roster/DEVICE-OWNER.json'), isTrue,
        reason: 'ممنوع حذف عقدة المالك تحت أي ظرف');
    expect(c.has('$_root/roster/DEVICE-OTHER-MEMBER.json'), isTrue,
        reason: 'ممنوع حذف عقد الأعضاء الآخرين من جهاز عضو');
    expect(c.deletedPaths, isEmpty);
  });

  test('MLOG-03 detectAndFinalizeClearedMemberLogout لا يحذف عقد السحابة دون إشارة خروج صريحة',
      () async {
    final c = _FakeCloud();
    final devId = (await repo.settings())['sync.deviceId'] ?? '';
    final fp = await DeviceRegistry.fingerprintKey(repo);

    c.put('/workspaces/_registry/device_index/$fp.json', {
      'workspaceId': _ws,
      'role': 'member',
      'deviceId': devId,
      'app_product': 'almohaseb_plus',
    });
    c.put('$_root/roster/$devId.json', {
      'id': devId,
      'is_owner': 0,
      'is_paired': 1,
      'app_product': 'almohaseb_plus',
    });
    c.put('$_root/devices/$devId.json', {
      'deviceId': devId,
      'app_product': 'almohaseb_plus',
    });

    final cleared = await http.runWithClient(
      () => CloudJoin.detectAndFinalizeClearedMemberLogout(repo,
          backendUrl: _url),
      c.client,
    );

    expect(cleared, isFalse);
    expect(c.has('$_root/roster/$devId.json'), isTrue);
    expect(c.has('$_root/devices/$devId.json'), isTrue);
    expect(c.has('/workspaces/_registry/device_index/$fp.json'), isTrue);
  });

  test('MLOG-04 الفصل الصارم بين الحظر المؤقت (إيقاف مزامنة فقط) والطرد النهائي',
      () async {
    final devId = (await repo.settings())['sync.deviceId'] ?? '';
    await configureAsMember(devId);

    // حظر مؤقت: يوقف المزامنة عبر amIExpelled دون تفعيل بوابة الخروج النهائية
    await db.update(
      'devices',
      {'revoked_at': DateTime.now().toIso8601String(), 'is_paired': 0},
      where: 'id = ?',
      whereArgs: [devId],
    );
    await db.insert(
      'sync_meta',
      {'key': 'workspaceStatus', 'value': 'revoked'},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    expect(await repo.amIExpelled(), isTrue);
    expect(await repo.isWorkspaceExpelledOrRevoked(), isTrue);
    expect(await repo.amIPermanentlyExpelled(), isFalse);
    expect(await repo.isWorkspacePermanentlyExpelled(), isFalse);

    // طرد نهائي: يفعّل بوابتي المزامنة والخروج
    await db.update(
      'devices',
      {'expelled_at': DateTime.now().toIso8601String()},
      where: 'id = ?',
      whereArgs: [devId],
    );
    await db.insert(
      'sync_meta',
      {'key': 'workspaceStatus', 'value': 'expelled'},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    expect(await repo.amIPermanentlyExpelled(), isTrue);
    expect(await repo.isWorkspacePermanentlyExpelled(), isTrue);
  });

  test('MLOG-05 عمليات الطرد التاريخية في /operations لا تطرد عضواً نشطاً حتى لو joinedAtMs == 0',
      () async {
    final c = _FakeCloud();
    final memberId = (await repo.settings())['sync.deviceId'] ?? '';
    await configureAsMember(memberId, joinedAtMs: 0);

    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final pastMs = nowMs - 300000;
    final pastIso = DateTime.fromMillisecondsSinceEpoch(pastMs).toIso8601String();
    final recentMs = nowMs - 10000;
    final recentIso = DateTime.fromMillisecondsSinceEpoch(recentMs).toIso8601String();
    c.put('$_root/roster/$memberId.json', {
      'id': memberId,
      'status': 'active',
      'is_paired': 1,
      'is_owner': 0,
      'revoked_at': '',
      'expelled_at': '',
      'user_id': 77,
      'user_role': 'cashier',
    });
    c.put('$_root/operations/op_legacy_expel.json', {
      'id': 'op_legacy_expel',
      'device_id': 'DEVICE-OWNER',
      'workspace_id': _ws,
      'entity_type': 'setting',
      'entity_id': 'deviceExpelled:$memberId',
      'op_type': 'create',
      'payload': {
        'key': 'deviceExpelled:$memberId',
        'value': pastIso,
      },
      'timestamp': pastIso,
      'device_time': pastIso,
      'server_time': pastMs,
      'hlc': '$pastIso-0001-DEVICE-OWNER',
      'seq': 1,
    });
    c.put('$_root/operations/op_recent_unwitnessed_expel.json', {
      'id': 'op_recent_unwitnessed_expel',
      'device_id': 'DEVICE-OWNER',
      'workspace_id': _ws,
      'entity_type': 'setting',
      'entity_id': 'deviceExpelled:$memberId',
      'op_type': 'create',
      'payload': {
        'key': 'deviceExpelled:$memberId',
        'value': recentIso,
      },
      'timestamp': recentIso,
      'device_time': recentIso,
      'server_time': recentMs,
      'hlc': '$recentIso-0002-DEVICE-OWNER',
      'seq': 2,
    });

    final transport = CloudFirebaseTransport(
      repo: repo,
      dbProvider: () async => db,
      backendUrl: _url,
      workspaceId: _ws,
    );
    await http.runWithClient(() async {
      await transport.pull();
    }, c.client);

    expect(await repo.amIExpelled(), isFalse);
    expect(await repo.amIPermanentlyExpelled(), isFalse);
  });
}
