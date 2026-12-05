import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:nexora_app/core/cloud_config.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/sync/account_workspace.dart';
import 'package:nexora_app/data/sync/apply_remote.dart';
import 'package:nexora_app/data/sync/auto_backup.dart';
import 'package:nexora_app/data/sync/cloud_join.dart';
import 'package:nexora_app/data/sync/conflict_resolver.dart';
import 'package:nexora_app/data/sync/device_id.dart';
import 'package:nexora_app/data/sync/firebase_auth_service.dart';
import 'package:nexora_app/data/sync/operation.dart';
import 'package:nexora_app/data/sync/sync_quarantine.dart';
import 'package:nexora_app/data/sync/workspace_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory tmp;
  late Database dbA;
  late Database dbB;
  late Repo repoA;
  late Repo repoB;

  const url = 'https://qa-multi-owner.europe-west1.firebasedatabase.app';
  const wsId = 'WS-MULTI-01';
  const ownerEmail = 'boss.owner@example.com';
  const ownerUid = 'UID-BOSS-100';

  MockClient makeMockCloud(Map<String, Object?> store) => MockClient((req) async {
        final p = req.url.path;
        if (req.method == 'POST') {
          return http.Response.bytes(
            utf8.encode('{"idToken":"TOK-BOSS","refreshToken":"REF-BOSS","expiresIn":"3600","localId":"$ownerUid"}'),
            200,
          );
        }
        if (req.method == 'PUT') {
          store[p] = jsonDecode(utf8.decode(req.bodyBytes));
          return http.Response.bytes(req.bodyBytes, 200);
        }
        if (req.method == 'PATCH') {
          final incoming = jsonDecode(utf8.decode(req.bodyBytes));
          final current = store[p];
          if (incoming is Map && current is Map) {
            current.addAll(incoming);
          } else {
            store[p] = incoming;
          }
          return http.Response.bytes(utf8.encode(jsonEncode(store[p])), 200);
        }
        if (req.method == 'DELETE') {
          store.remove(p);
          return http.Response.bytes(utf8.encode('null'), 200);
        }
        final direct = store[p];
        if (direct != null) {
          return http.Response.bytes(
            utf8.encode(jsonEncode(direct)),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }
        final prefix = p.replaceAll('.json', '');
        final children = <String, Object?>{};
        for (final e in store.entries) {
          if (e.key.startsWith('$prefix/')) {
            final child = e.key
                .substring(prefix.length + 1)
                .replaceAll('.json', '');
            children[Uri.decodeComponent(child)] = e.value;
          }
        }
        if (children.isNotEmpty) {
          return http.Response.bytes(
            utf8.encode(jsonEncode(children)),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }
        return http.Response.bytes(utf8.encode('null'), 200);
      });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    debugForceLegacyWorkspaceId = false;
    debugDefaultBackendUrlOverride = url;
    FirebaseAuthRest.primeAccountInMemory(const FirebaseAccount(
      uid: ownerUid,
      email: ownerEmail,
      displayName: 'المدير العام',
      idToken: 'TOK-BOSS',
    ));

    tmp = await Directory.systemTemp.createTemp('nexora_multi_owner_');
    Future<Database> open(String name) => databaseFactory.openDatabase(
          '${tmp.path}/$name.db',
          options: OpenDatabaseOptions(
            onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON'),
          ),
        );
    dbA = await open('devA');
    dbB = await open('devB');
    await AppDatabase.createSchema(dbA);
    await AppDatabase.createSchema(dbB);

    repoA = Repo(databaseProvider: () async => dbA);
    repoB = Repo(databaseProvider: () async => dbB);
    await repoA.initSyncInfra();
    await repoB.initSyncInfra();

    await repoA.bindWorkspaceId(wsId);
    await repoB.bindWorkspaceId(wsId);
    for (final r in [repoA, repoB]) {
      await r.setSetting('cloudBackendUrl', url);
      await r.setSetting('account.email', ownerEmail);
      await r.setSetting('account.uid', ownerUid);
    }
    await dbA.update('workspaces', {'owner_email': ownerEmail, 'owner_google_id': ownerUid},
        where: 'id = ?', whereArgs: [wsId]);
    await dbB.update('workspaces', {'owner_email': ownerEmail, 'owner_google_id': ownerUid},
        where: 'id = ?', whereArgs: [wsId]);
  });

  tearDown(() async {
    debugDefaultBackendUrlOverride = null;
    await dbA.close();
    await dbB.close();
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  test('MULTI-OWN-01 جهازا مالك بعتاد مختلف يحتفظان بمعرّفين وبادئتين وتطابق roster وسلطة مزامنة متبادلة', () async {
    final store = <String, Object?>{};
    final client = makeMockCloud(store);

    await adoptCanonicalDeviceId(repoA, 'DEV-OWN-1', fingerprint: 'fp-hw-1');
    await dbA.update('devices', {'is_owner': 1}, where: 'id = ?', whereArgs: ['DEV-OWN-1']);

    await adoptCanonicalDeviceId(repoB, 'DEV-OWN-2', fingerprint: 'fp-hw-2');
    await dbB.update('devices', {'is_owner': 1}, where: 'id = ?', whereArgs: ['DEV-OWN-2']);

    await http.runWithClient(() async {
      final assignedA = await AccountWorkspace.syncMemberDeviceInWorkspace(
        repoA,
        backendUrl: url,
        workspaceId: wsId,
        email: ownerEmail,
        phone: '+967771000001',
        displayName: 'هاتف المدير',
        isOwner: true,
      );
      final assignedB = await AccountWorkspace.syncMemberDeviceInWorkspace(
        repoB,
        backendUrl: url,
        workspaceId: wsId,
        email: ownerEmail,
        phone: '+967771000001',
        displayName: 'كمبيوتر المدير',
        isOwner: true,
      );

      expect(assignedA, 'DEV-OWN-1');
      expect(assignedB, 'DEV-OWN-2', reason: 'لا يُدمج جهاز بعتاد مختلف في معرّف الجهاز الأول');
      expect(store['/workspaces/$wsId/roster/DEV-OWN-1.json'], isNotNull);
      expect(store['/workspaces/$wsId/roster/DEV-OWN-2.json'], isNotNull);

      final prefA = await repoA.resolveDevicePrefix();
      final prefB = await repoB.resolveDevicePrefix();
      expect(prefA, isNot(equals(prefB)), reason: 'لكل جهاز مالك بادئة ترقيم مستقلة تمنع تصادم الفواتير');

      // مزامنة الروستر على الجهاز A ترصد الجهاز B كمالك شريك دون طمس سجله أو رفع is_owner محلياً عن 1 للجهاز المحلي فقط.
      await CloudJoin.syncRoster(repoA, dbA, backendUrl: url, workspaceId: wsId);
      final metaRows = await dbA.query('sync_meta',
          where: "key = 'coOwnerDeviceIds'", limit: 1);
      expect(metaRows, isNotEmpty);
      expect('${metaRows.first['value']}', contains('DEV-OWN-2'));

      // التحقق من عدم طمس سجل المالك الثاني في السحابة بعد syncRoster على الجهاز الأول
      final r2After = store['/workspaces/$wsId/roster/DEV-OWN-2.json'] as Map?;
      expect(r2After, isNotNull);
      expect(r2After!['is_owner'], 1);

      // التحقق من احتفاظ جدول devices بصف واحد فقط is_owner=1 محلياً (EMAIL-03)
      final localOwners = await dbA.query('devices', where: 'is_owner = 1');
      expect(localOwners.length, 1);

      // SovereignAuthorityGuard يقبل العمليات السيادية من الجهاز الشريك الموثق ويرفض جهاز عضو غير مالك.
      await dbA.insert('devices', {
        'id': 'DEV-MEM-9',
        'workspace_id': wsId,
        'name': 'كاشير',
        'platform': 'android',
        'is_paired': 1,
        'is_owner': 0,
        'revoked_at': '',
        'expelled_at': '',
        'created_at': DateTime.now().toIso8601String(),
        'updated_at': DateTime.now().toIso8601String(),
      });
      final nowIso = DateTime.now().toIso8601String();
      final fromCoOwner = SyncOperation(
        id: 'OP-CO-OWN-1',
        deviceId: 'DEV-OWN-2',
        workspaceId: wsId,
        userId: 1,
        entityType: EntityKind.setting,
        entityId: 'businessName',
        opType: OpKind.settings,
        version: 2,
        parentOpId: '',
        payload: {'key': 'businessName', 'value': 'متجر النخبة'},
        deviceTime: nowIso,
        timestamp: nowIso,
      );
      final fromMember = SyncOperation(
        id: 'OP-MEM-1',
        deviceId: 'DEV-MEM-9',
        workspaceId: wsId,
        userId: 2,
        entityType: EntityKind.setting,
        entityId: 'businessName',
        opType: OpKind.settings,
        version: 3,
        parentOpId: '',
        payload: {'key': 'businessName', 'value': 'تعديل غير مخول'},
        deviceTime: nowIso,
        timestamp: nowIso,
      );

      final coAllowed = await dbA.transaction((txn) =>
          SovereignAuthorityGuard.isSenderAuthorizedOwner(txn, fromCoOwner,
              ownDeviceId: 'DEV-OWN-1'));
      final memAllowed = await dbA.transaction((txn) =>
          SovereignAuthorityGuard.isSenderAuthorizedOwner(txn, fromMember,
              ownDeviceId: 'DEV-OWN-1'));

      expect(coAllowed, isTrue);
      expect(memAllowed, isFalse);
    }, () => client);
  });

  test('MULTI-OWN-02 السماح بتحديث ملف المدير من جهازه الشريك ورفض خفض الرتبة أو الكتابة من عضو', () async {
    final nowIso = DateTime.now().toIso8601String();
    await adoptCanonicalDeviceId(repoA, 'DEV-OWN-1', fingerprint: 'fp-hw-1');
    await dbA.update('devices', {'is_owner': 1}, where: 'id = ?', whereArgs: ['DEV-OWN-1']);
    await dbA.insert('sync_meta', {'key': 'coOwnerDeviceIds', 'value': 'DEV-OWN-2'},
        conflictAlgorithm: ConflictAlgorithm.replace);
    await dbA.insert(
      'users',
      {
        'id': 1,
        'name': 'المدير الأصلي',
        'role': 'admin',
        'pin': '',
        'password': '',
        'permissions': 'manage_users,add_tx,edit_tx,delete_tx,view_reports',
        'is_me': 1,
        'active': 1,
        'workspace_id': wsId,
        'deleted_at': '',
        'created_at': nowIso,
        'updated_at': '2026-01-01T00:00:00.000Z',
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );

    final resolver = ConflictResolver();

    // 1) تحديث آمن لاسم المدير من جهازه الشريك DEV-OWN-2 (role=admin, active=1)
    const safeUpdate = SyncOperation(
      id: 'OP-SAFE-PROF',
      deviceId: 'DEV-OWN-2',
      workspaceId: wsId,
      userId: 1,
      entityType: EntityKind.user,
      entityId: '1',
      opType: OpKind.update,
      version: 2,
      parentOpId: '',
      payload: {
        'id': 1,
        'name': 'المدير المحدث',
        'role': 'admin',
        'active': 1,
        'deleted_at': '',
        'updated_at': '2026-02-01T00:00:00.000Z',
      },
      deviceTime: '2026-02-01T00:00:00.000Z',
      timestamp: '2026-02-01T00:00:00.000Z',
    );
    final appliedSafe = await dbA.transaction(
        (txn) => repoA.applyRemoteOperation(txn, safeUpdate, resolver));
    expect(appliedSafe, isTrue);
    final userAfterSafe = (await dbA.query('users', where: 'id = 1')).first;
    expect(userAfterSafe['name'], 'المدير المحدث');
    expect(userAfterSafe['role'], 'admin');

    // 2) رفض محاولة خفض رتبة المدير حتى لو جاءت من أي جهاز
    const demoteOp = SyncOperation(
      id: 'OP-DEMOTE-ADMIN',
      deviceId: 'DEV-OWN-2',
      workspaceId: wsId,
      userId: 1,
      entityType: EntityKind.user,
      entityId: '1',
      opType: OpKind.update,
      version: 3,
      parentOpId: '',
      payload: {
        'id': 1,
        'name': 'مخترق',
        'role': 'cashier',
        'active': 1,
        'deleted_at': '',
      },
      deviceTime: '2026-03-01T00:00:00.000Z',
      timestamp: '2026-03-01T00:00:00.000Z',
    );
    final appliedDemote = await dbA.transaction(
        (txn) => repoA.applyRemoteOperation(txn, demoteOp, resolver));
    expect(appliedDemote, isFalse);
  });

  test('SEATS-01 احتساب حد الباقة الموحّد يشمل أجهزة المالك والأعضاء مع السماح بنفس العتاد المادي', () async {
    final store = <String, Object?>{
      '/workspaces/$wsId/subscription.json': {
        'plan_type': 'basic',
        'max_devices': 2,
        'status': 'active',
        'is_active': true,
      },
      '/workspaces/$wsId/roster/DEV-OWN-1.json': {
        'id': 'DEV-OWN-1',
        'is_owner': 1,
        'is_paired': 1,
        'fingerprint': 'fp-owner-1',
        'revoked_at': '',
        'expelled_at': '',
      },
      '/workspaces/$wsId/roster/DEV-OWN-2.json': {
        'id': 'DEV-OWN-2',
        'is_owner': 1,
        'is_paired': 1,
        'fingerprint': 'fp-owner-2',
        'revoked_at': '',
        'expelled_at': '',
      },
    };
    final client = makeMockCloud(store);

    await http.runWithClient(() async {
      // نفس البصمة العتادية لجهاز المالك الثاني -> تجدد المقعد بنجاح
      await CloudJoin.ensureSeatAvailableForDevice(
        repoB,
        backendUrl: url,
        workspaceId: wsId,
        joiningDeviceId: 'DEV-REINSTALL',
        joiningFingerprint: 'fp-owner-2',
      );

      // جهاز ثالث جديد (سواء مالك أو عضو) يتجاوز الحد 2/2 -> مرفوض
      await expectLater(
        CloudJoin.ensureSeatAvailableForDevice(
          repoB,
          backendUrl: url,
          workspaceId: wsId,
          joiningDeviceId: 'DEV-3',
          joiningFingerprint: 'fp-3',
        ),
        throwsA(isA<CloudJoinException>()),
      );

      // max_devices = 0 في اشتراك غير enterprise يفرض سقف مقعد واحد (لا مفتوح غير محدود)
      store['/workspaces/$wsId/subscription.json'] = {
        'plan_type': 'basic',
        'max_devices': 0,
        'status': 'active',
        'is_active': true,
      };
      await expectLater(
        CloudJoin.ensureSeatAvailableForDevice(
          repoB,
          backendUrl: url,
          workspaceId: wsId,
          joiningDeviceId: 'DEV-NEW-OWNER',
          joiningFingerprint: 'fp-new',
        ),
        throwsA(isA<CloudJoinException>()),
      );
    }, () => client);
  });

  test('BACKUP-GUARD-01 جهاز مالك فارغ محلياً يمتنع عن طمس نسخة backup.json السحابية الغنية', () async {
    final store = <String, Object?>{
      '/workspaces/$wsId/backup.json': {
        'app': 'sijil',
        'payload': {
          'data': {
            'accounts': [
              {'id': 1, 'name': 'حساب غني محفوظ'},
            ],
          },
        },
      },
    };
    final client = makeMockCloud(store);

    final ok = await http.runWithClient(
      () => AutoBackupService.silentWorkspaceBackup(repoB),
      () => client,
    );
    expect(ok, isFalse);
    final backup = store['/workspaces/$wsId/backup.json'] as Map;
    final accounts = ((backup['payload'] as Map)['data'] as Map)['accounts'] as List;
    expect(accounts.length, 1);
    expect((accounts.first as Map)['name'], 'حساب غني محفوظ');
  });
}
