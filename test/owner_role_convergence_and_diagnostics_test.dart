import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:nexora_app/core/cloud_config.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/sync/apply_remote.dart';
import 'package:nexora_app/data/sync/cloud_join.dart';
import 'package:nexora_app/data/sync/conflict_resolver.dart';
import 'package:nexora_app/data/sync/device_id.dart';
import 'package:nexora_app/data/sync/firebase_auth_service.dart';
import 'package:nexora_app/data/sync/operation.dart';
import 'package:nexora_app/data/sync/sync_diagnostics.dart';
import 'package:nexora_app/data/sync/sync_engine.dart';
import 'package:nexora_app/data/sync/sync_quarantine.dart';
import 'package:nexora_app/data/sync/workspace_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory tmp;
  late Database dbOwnerA;
  late Database dbOwnerB;
  late Database dbPcMember;
  late Repo repoOwnerA;
  late Repo repoOwnerB;
  late Repo repoPcMember;

  const url = 'https://qa-role-conv.europe-west1.firebasedatabase.app';
  const wsId = 'WS-ROLE-CONV-01';
  const ownerEmail = 'owner.boss@example.com';
  const ownerUid = 'UID-OWNER-900';

  MockClient makeMockCloud(
    Map<String, Object?> store, {
    List<String>? putLog,
    int? rejectPutStatus,
  }) =>
      MockClient((req) async {
        final p = req.url.path;
        if (req.method == 'POST') {
          return http.Response.bytes(
            utf8.encode(
              '{"idToken":"TOK-OWNER","refreshToken":"REF-OWNER","expiresIn":"3600","localId":"$ownerUid"}',
            ),
            200,
          );
        }
        if (req.method == 'PUT') {
          putLog?.add(p);
          if (rejectPutStatus != null && p.contains('/roster/')) {
            return http.Response('{"error":"Permission denied"}', rejectPutStatus);
          }
          store[p] = jsonDecode(utf8.decode(req.bodyBytes));
          return http.Response.bytes(req.bodyBytes, 200);
        }
        if (req.method == 'PATCH') {
          if (rejectPutStatus != null && p.contains('/roster/')) {
            return http.Response('{"error":"Permission denied"}', rejectPutStatus);
          }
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
    SyncDiagnostics.instance.reset();
    FirebaseAuthRest.primeAccountInMemory(const FirebaseAccount(
      uid: ownerUid,
      email: ownerEmail,
      displayName: 'المالك الرئيسي',
      idToken: 'TOK-OWNER',
    ));

    tmp = await Directory.systemTemp.createTemp('nexora_role_conv_');
    Future<Database> open(String name) => databaseFactory.openDatabase(
          '${tmp.path}/$name.db',
          options: OpenDatabaseOptions(
            onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON'),
          ),
        );
    dbOwnerA = await open('ownerA');
    dbOwnerB = await open('ownerB');
    dbPcMember = await open('pcMember');
    await AppDatabase.createSchema(dbOwnerA);
    await AppDatabase.createSchema(dbOwnerB);
    await AppDatabase.createSchema(dbPcMember);

    repoOwnerA = Repo(databaseProvider: () async => dbOwnerA);
    repoOwnerB = Repo(databaseProvider: () async => dbOwnerB);
    repoPcMember = Repo(databaseProvider: () async => dbPcMember);
    await repoOwnerA.initSyncInfra();
    await repoOwnerB.initSyncInfra();
    await repoPcMember.initSyncInfra();

    for (final entry in <(Repo, Database)>[
      (repoOwnerA, dbOwnerA),
      (repoOwnerB, dbOwnerB),
      (repoPcMember, dbPcMember),
    ]) {
      final r = entry.$1;
      final d = entry.$2;
      await r.bindWorkspaceId(wsId);
      await r.setSetting('cloudBackendUrl', url);
      await r.setSetting('account.type', 'enterprise');
      await r.setSetting('businessName', 'شركة الاختبار');
      await r.setSetting('phone', '0500000000');
      await d.update(
        'workspaces',
        {'owner_email': ownerEmail, 'owner_google_id': ownerUid},
        where: 'id = ?',
        whereArgs: [wsId],
      );
    }
    for (final r in [repoOwnerA, repoOwnerB]) {
      await r.setSetting('account.email', ownerEmail);
      await r.setSetting('email', ownerEmail);
      await r.setSetting('account.uid', ownerUid);
      await dbOwnerA.insert(
        'sync_meta',
        {'key': 'workspaceMode', 'value': 'host'},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }
    await dbOwnerB.insert(
      'sync_meta',
      {'key': 'workspaceMode', 'value': 'host'},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await dbPcMember.insert(
      'sync_meta',
      {'key': 'workspaceMode', 'value': 'member'},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  });

  tearDown(() async {
    debugDefaultBackendUrlOverride = null;
    SyncDiagnostics.instance.reset();
    await dbOwnerA.close();
    await dbOwnerB.close();
    await dbPcMember.close();
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  test('(أ) ترقية عضو سابق إلى مالك: تحديث /members/{uid} وحفظ coOwnerDeviceIds وقبول عملياته في SovereignAuthorityGuard', () async {
    final store = <String, Object?>{
      '/workspaces/$wsId/members/$ownerUid.json': {
        'role': 'member',
        'uid': ownerUid,
        'deviceId': 'DEV-FORMER-MEM',
        'joined_at': 1765000000000,
      },
    };
    final client = makeMockCloud(store);

    await adoptCanonicalDeviceId(repoOwnerA, 'DEV-OWN-A', fingerprint: 'fp-a');
    await adoptCanonicalDeviceId(repoOwnerB, 'DEV-FORMER-MEM', fingerprint: 'fp-b');
    await dbOwnerA.update('devices', {'is_owner': 1}, where: 'id = ?', whereArgs: ['DEV-OWN-A']);
    // محاكاة جهاز كان مسجلاً كعضو سابقاً ويملك سجل المالك الرئيسي محلياً.
    await dbOwnerB.insert(
      'devices',
      {
        'id': 'DEV-OWN-A',
        'workspace_id': wsId,
        'name': 'المالك الأول',
        'is_owner': 1,
        'is_paired': 1,
        'created_at': '2026-01-01T00:00:00.000Z',
        'updated_at': '2026-01-01T00:00:00.000Z',
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );

    await http.runWithClient(() async {
      await CloudJoin.ensureOwnerMembership(
        repoOwnerB,
        backendUrl: url,
        workspaceId: wsId,
        allowUpgradeFromMember: true,
      );
    }, () => client);

    final memberNode = store['/workspaces/$wsId/members/$ownerUid.json'] as Map?;
    expect(memberNode?['role'], 'owner');
    expect(memberNode?['upgraded_from'], 'member');

    // استعادة الملكية على الجهاز الثاني تحفظ المالك الأول في coOwnerDeviceIds فلا تُحجر عملياته السيادية.
    await repoOwnerB.restoreManagerOwnership(syncToCloud: false);
    final coMeta = await dbOwnerB.query(
      'sync_meta',
      columns: ['value'],
      where: "key = 'coOwnerDeviceIds'",
      limit: 1,
    );
    expect(coMeta.isNotEmpty, isTrue);
    expect('${coMeta.first['value']}', contains('DEV-OWN-A'));

    // إدراج جهاز عضو عادي غير مالك للتحقق من استمرار الحظر الصارم.
    await dbOwnerB.insert(
      'devices',
      {
        'id': 'DEV-PLAIN-MEM',
        'workspace_id': wsId,
        'name': 'كاشير',
        'is_owner': 0,
        'is_paired': 1,
        'created_at': '2026-01-01T00:00:00.000Z',
        'updated_at': '2026-01-01T00:00:00.000Z',
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );

    final nowIso = DateTime.now().toIso8601String();
    final opFromCoOwner = SyncOperation(
      id: 'OP-CO-1',
      deviceId: 'DEV-OWN-A',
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
    final opFromMember = SyncOperation(
      id: 'OP-MEM-1',
      deviceId: 'DEV-PLAIN-MEM',
      workspaceId: wsId,
      userId: 2,
      entityType: EntityKind.setting,
      entityId: 'businessName',
      opType: OpKind.settings,
      version: 3,
      parentOpId: '',
      payload: {'key': 'businessName', 'value': 'اختراق'},
      deviceTime: nowIso,
      timestamp: nowIso,
    );

    final coAllowed = await dbOwnerB.transaction((txn) =>
        SovereignAuthorityGuard.isSenderAuthorizedOwner(txn, opFromCoOwner,
            ownDeviceId: 'DEV-FORMER-MEM'));
    final memAllowed = await dbOwnerB.transaction((txn) =>
        SovereignAuthorityGuard.isSenderAuthorizedOwner(txn, opFromMember,
            ownDeviceId: 'DEV-FORMER-MEM'));
    expect(coAllowed, isTrue);
    expect(memAllowed, isFalse);

    // اختبار أمني صارم: جهاز بـ is_owner = 0 غير مدرج في coOwnerDeviceIds يُرفض
    // وتُحجر عمليته السيادية حتى لو حمل user_id الخاص بالمدير/المالك (admin + owner_email).
    await dbOwnerA.delete('sync_meta', where: "key = 'coOwnerDeviceIds'");
    await dbOwnerA.insert(
      'users',
      {
        'id': 77,
        'name': 'المالك الرئيسي',
        'email': ownerEmail,
        'role': 'admin',
        'permissions': '',
        'is_me': 1,
        'active': 1,
        'workspace_id': wsId,
        'created_at': nowIso,
        'updated_at': nowIso,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await dbOwnerA.insert(
      'devices',
      {
        'id': 'DEV-SPOOFED-MEM',
        'workspace_id': wsId,
        'name': 'عضو يحاول تزوير user_id',
        'user_id': 77,
        'is_owner': 0,
        'is_paired': 1,
        'created_at': nowIso,
        'updated_at': nowIso,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    final spoofedSovereignOp = SyncOperation(
      id: 'OP-SPOOF-77',
      deviceId: 'DEV-SPOOFED-MEM',
      workspaceId: wsId,
      userId: 77,
      entityType: EntityKind.setting,
      entityId: 'managerName',
      opType: OpKind.settings,
      version: 4,
      parentOpId: '',
      payload: {'key': 'managerName', 'value': 'مالك مزوّر'},
      deviceTime: nowIso,
      timestamp: nowIso,
    );
    final spoofAllowed = await dbOwnerA.transaction((txn) =>
        SovereignAuthorityGuard.isSenderAuthorizedOwner(
          txn,
          spoofedSovereignOp,
          ownDeviceId: 'DEV-OWN-A',
        ));
    expect(spoofAllowed, isFalse);

    var spoofQuarantined = 0;
    await dbOwnerA.transaction((txn) async {
      final applied = await repoOwnerA.applyRemoteOperation(
        txn,
        spoofedSovereignOp,
        ConflictResolver(),
        onQuarantined: (reason, details) {
          if (reason == SyncQuarantineStore.kReasonSovereignViolation) {
            spoofQuarantined++;
          }
        },
      );
      expect(applied, isFalse);
    });
    expect(spoofQuarantined, 1);
  });

  test('(ب) تقارب جهازي مالك بدون Role Ping-Pong + عدم قلب دور العضو بسبب نبضة updated_at', () async {
    expect(normalizePermCsv('view_reports, discount,edit_tx, discount'), 'discount,edit_tx,view_reports');
    expect(
      shouldAdoptRemoteRosterRole(
        hasValidRemoteRole: true,
        remoteRoleUpdMs: 2000,
        localUserUpdMs: 1000,
      ),
      isTrue,
    );
    expect(
      shouldAdoptRemoteRosterRole(
        hasValidRemoteRole: true,
        remoteRoleUpdMs: 0,
        localUserUpdMs: 1000,
      ),
      isFalse,
    );
    final noNowFallback = resolveRosterPushRoleFields(
      remoteHasFresherUserRole: false,
      remoteEntry: const {'role_updated_at_ms': 12345},
      localRole: 'agent',
      localPermissions: 'view_reports,discount',
      localUserUpdMs: 0,
      canManage: true,
      localUserId: 10,
    );
    expect(noNowFallback['role_updated_at_ms'], 12345);
    expect(noNowFallback['user_permissions'], 'discount,view_reports');

    final olderMs = DateTime(2026, 5, 1, 10, 0).millisecondsSinceEpoch;
    final newerMs = DateTime(2026, 5, 1, 12, 0).millisecondsSinceEpoch;
    final heartbeatLaterIso = DateTime(2026, 5, 1, 14, 0).toIso8601String();
    final olderIso = DateTime.fromMillisecondsSinceEpoch(olderMs).toIso8601String();
    final newerIso = DateTime.fromMillisecondsSinceEpoch(newerMs).toIso8601String();

    await adoptCanonicalDeviceId(repoOwnerA, 'DEV-OWN-A', fingerprint: 'fp-a');
    await adoptCanonicalDeviceId(repoOwnerB, 'DEV-OWN-B', fingerprint: 'fp-b');
    await adoptCanonicalDeviceId(repoPcMember, 'DEV-PC-MEM', fingerprint: 'fp-pc');
    await dbOwnerA.update('devices', {'is_owner': 1}, where: 'id = ?', whereArgs: ['DEV-OWN-A']);
    await dbOwnerB.update('devices', {'is_owner': 1}, where: 'id = ?', whereArgs: ['DEV-OWN-B']);
    await dbPcMember.update('devices', {'is_owner': 0}, where: 'id = ?', whereArgs: ['DEV-PC-MEM']);

    // المالك A يحتفظ بدور قديم (cashier) للكمبيوتر بينما السحابة تحمل الترقية الأحدث (agent) من المالك B.
    await dbOwnerA.insert('users', {
      'id': 501,
      'name': 'كمبيوتر المحل',
      'role': 'cashier',
      'permissions': 'pos',
      'device_id': 'DEV-PC-MEM',
      'is_me': 0,
      'active': 1,
      'workspace_id': wsId,
      'created_at': olderIso,
      'updated_at': olderIso,
    });
    await dbOwnerA.insert('devices', {
      'id': 'DEV-PC-MEM',
      'workspace_id': wsId,
      'name': 'كمبيوتر المحل',
      'user_id': 501,
      'is_owner': 0,
      'is_paired': 1,
      'created_at': olderIso,
      'updated_at': olderIso,
    });

    // الكمبيوتر العضو يملك دور وكيل (agent) بطابع newerMs.
    await dbPcMember.insert('users', {
      'id': 501,
      'name': 'كمبيوتر المحل',
      'role': 'agent',
      'permissions': 'discount,edit_tx,view_reports',
      'device_id': 'DEV-PC-MEM',
      'is_me': 1,
      'active': 1,
      'workspace_id': wsId,
      'created_at': olderIso,
      'updated_at': newerIso,
    });
    await dbPcMember.update('devices', {'user_id': 501}, where: 'id = ?', whereArgs: ['DEV-PC-MEM']);

    final store = <String, Object?>{
      '/workspaces/$wsId/roster/DEV-PC-MEM.json': {
        'id': 'DEV-PC-MEM',
        'device_id': 'DEV-PC-MEM',
        'name': 'كمبيوتر المحل',
        'user_id': 501,
        'user_role': 'agent',
        'user_permissions': 'view_reports,discount,edit_tx',
        'role_updated_at_ms': newerMs,
        'is_owner': 0,
        'is_paired': 1,
        'updated_at': heartbeatLaterIso,
      },
    };
    final putLog = <String>[];
    final client = makeMockCloud(store, putLog: putLog);

    await http.runWithClient(() async {
      await CloudJoin.syncRoster(
        repoOwnerA,
        dbOwnerA,
        backendUrl: url,
        workspaceId: wsId,
      );
    }, () => client);

    final pcInA = await dbOwnerA.query('users', where: 'id = ?', whereArgs: [501], limit: 1);
    expect(pcInA.first['role'], 'agent');
    final cloudPc = store['/workspaces/$wsId/roster/DEV-PC-MEM.json'] as Map;
    expect(cloudPc['user_role'], 'agent');
    expect(cloudPc['role_updated_at_ms'], newerMs);

    // دورة ثانية للمالك A: يجب ألا يُعيد PUT فوق DEV-PC-MEM لأن الدور والطوابع متقاربة.
    putLog.clear();
    await http.runWithClient(() async {
      await CloudJoin.syncRoster(
        repoOwnerA,
        dbOwnerA,
        backendUrl: url,
        workspaceId: wsId,
      );
    }, () => client);
    expect(putLog.where((p) => p.contains('DEV-PC-MEM')), isEmpty);

    // نبضة متأخرة (updated_at أحدث) مع role_updated_at_ms أقدم لا تقلب دور العضو إلى cashier!
    store['/workspaces/$wsId/roster/DEV-PC-MEM.json'] = {
      'id': 'DEV-PC-MEM',
      'device_id': 'DEV-PC-MEM',
      'name': 'كمبيوتر المحل',
      'user_id': 501,
      'user_role': 'cashier',
      'user_permissions': 'pos',
      'role_updated_at_ms': olderMs,
      'is_owner': 0,
      'is_paired': 1,
      'updated_at': DateTime(2026, 5, 2, 0, 0).toIso8601String(),
    };
    await http.runWithClient(() async {
      await CloudJoin.syncRoster(
        repoPcMember,
        dbPcMember,
        backendUrl: url,
        workspaceId: wsId,
      );
    }, () => client);
    final pcUserAfterHeartbeat =
        await dbPcMember.query('users', where: 'id = ?', whereArgs: [501], limit: 1);
    expect(pcUserAfterHeartbeat.first['role'], 'agent');
  });

  test('(ج) SyncDiagnostics يعكس رفض 403 وحجر العمليات السيادية + بصمة الصلاحيات تتجاهل id/الترتيب', () async {
    await adoptCanonicalDeviceId(repoOwnerA, 'DEV-OWN-A', fingerprint: 'fp-a');
    await dbOwnerA.update('devices', {'is_owner': 1}, where: 'id = ?', whereArgs: ['DEV-OWN-A']);

    // 1) رفض HTTP 403 في syncRoster يظهر فوراً في SyncDiagnostics ولا يُبتلع بصمت.
    final rejectClient = makeMockCloud(<String, Object?>{}, rejectPutStatus: 403);
    await http.runWithClient(() async {
      await CloudJoin.syncRoster(
        repoOwnerA,
        dbOwnerA,
        backendUrl: url,
        workspaceId: wsId,
      );
    }, () => rejectClient);
    expect(SyncDiagnostics.instance.snapshot.uploadFaulted, isTrue);
    expect(SyncDiagnostics.instance.snapshot.stable, isFalse);
    expect(SyncDiagnostics.instance.snapshot.lastPushFault, SyncFaultSource.cloud);

    // 2) حجر عملية سيادية عبر onQuarantined يوسم الاستقبال بالخلل لا أخضر كاذب.
    SyncDiagnostics.instance.reset();
    await dbOwnerA.insert('devices', {
      'id': 'DEV-UNAUTH-1',
      'workspace_id': wsId,
      'name': 'عضو',
      'is_owner': 0,
      'is_paired': 1,
      'created_at': DateTime.now().toIso8601String(),
      'updated_at': DateTime.now().toIso8601String(),
    });
    final badOp = SyncOperation(
      id: 'OP-BAD-SOV-1',
      deviceId: 'DEV-UNAUTH-1',
      workspaceId: wsId,
      userId: 9,
      entityType: EntityKind.setting,
      entityId: 'managerName',
      opType: OpKind.settings,
      version: 5,
      parentOpId: '',
      payload: {'key': 'managerName', 'value': 'تعديل مرفوض'},
      deviceTime: DateTime.now().toIso8601String(),
      timestamp: DateTime.now().toIso8601String(),
    );
    var quarantinedCount = 0;
    var quarantinedDetail = '';
    await dbOwnerA.transaction((txn) async {
      final ok = await repoOwnerA.applyRemoteOperation(
        txn,
        badOp,
        ConflictResolver(),
        onQuarantined: (reason, details) {
          if (reason == SyncQuarantineStore.kReasonSovereignViolation) {
            quarantinedCount++;
            quarantinedDetail = details;
          }
        },
      );
      expect(ok, isFalse);
    });
    expect(quarantinedCount, 1);
    expect(quarantinedDetail, contains('DEV-UNAUTH-1'));
    SyncDiagnostics.instance.pullFinished(
      ok: false,
      applied: 0,
      error: 'تم حجر $quarantinedCount عملية سيادية: $quarantinedDetail',
      context: '_periodicCloudPull → sovereign_quarantine',
    );
    expect(SyncDiagnostics.instance.snapshot.downloadFaulted, isTrue);
    expect(SyncDiagnostics.instance.snapshot.stable, isFalse);

    // 3) بصمة الصلاحيات المطبّعة تتجاهل اختلاف ترتيب المفاتيح والمفاتيح المعطّلة.
    final sig1 = SyncEngine.normalizeEffectivePermissionsSig(
      roleCode: 'agent',
      permissions: {'view_reports': true, 'discount': true, 'delete_tx': false},
      active: true,
    );
    final sig2 = SyncEngine.normalizeEffectivePermissionsSig(
      roleCode: 'AGENT',
      permissions: {'discount': true, 'view_reports': true},
      active: true,
    );
    expect(sig1, sig2);
  });

  test('(د) setDevicePermissions يعيد استخدام user_id المرتبط بالجهاز دون انشطار newGlobalId', () async {
    await adoptCanonicalDeviceId(repoOwnerA, 'DEV-OWN-A', fingerprint: 'fp-a');
    await dbOwnerA.update('devices', {'is_owner': 1}, where: 'id = ?', whereArgs: ['DEV-OWN-A']);
    final nowIso = DateTime.now().toIso8601String();
    await dbOwnerA.insert('users', {
      'id': 8801,
      'name': 'كمبيوتر الكاشير',
      'role': 'cashier',
      'permissions': 'pos',
      'device_id': 'DEV-PC-SPLIT',
      'is_me': 0,
      'active': 1,
      'workspace_id': wsId,
      'created_at': nowIso,
      'updated_at': nowIso,
    });
    await dbOwnerA.insert('devices', {
      'id': 'DEV-PC-SPLIT',
      'workspace_id': wsId,
      'name': 'كمبيوتر الكاشير',
      'user_id': null,
      'is_owner': 0,
      'is_paired': 1,
      'created_at': nowIso,
      'updated_at': nowIso,
    });

    await repoOwnerA.setDevicePermissions(
      'DEV-PC-SPLIT',
      UserRole.agent,
      {'view_reports', 'discount'},
    );
    final devAfter = await dbOwnerA.query(
      'devices',
      columns: ['user_id'],
      where: 'id = ?',
      whereArgs: ['DEV-PC-SPLIT'],
      limit: 1,
    );
    expect(devAfter.first['user_id'], 8801);
    final userAfter = await dbOwnerA.query(
      'users',
      where: 'id = ?',
      whereArgs: [8801],
      limit: 1,
    );
    expect(userAfter.first['role'], 'agent');
    expect(userAfter.first['permissions'], 'discount,view_reports');
  });

  test('(هـ) منع ربط جهاز قرين بمستخدم مدير/is_me من /roster وتقارب devices.user_id مع الدور الأحدث', () async {
    final olderMs = DateTime(2026, 6, 1, 8, 0).millisecondsSinceEpoch;
    final newerMs = DateTime(2026, 6, 1, 12, 0).millisecondsSinceEpoch;
    final olderIso = DateTime.fromMillisecondsSinceEpoch(olderMs).toIso8601String();
    final newerIso = DateTime.fromMillisecondsSinceEpoch(newerMs).toIso8601String();

    await adoptCanonicalDeviceId(repoOwnerA, 'DEV-OWN-A', fingerprint: 'fp-a');
    await dbOwnerA.update('devices', {'is_owner': 1}, where: 'id = ?', whereArgs: ['DEV-OWN-A']);
    await dbOwnerA.insert('users', {
      'id': 1,
      'name': 'المدير الرئيسي',
      'email': ownerEmail,
      'role': 'admin',
      'permissions': '',
      'is_me': 1,
      'active': 1,
      'workspace_id': wsId,
      'created_at': olderIso,
      'updated_at': olderIso,
    }, conflictAlgorithm: ConflictAlgorithm.replace);

    // جهاز قرين محلي مرتبط بمستخدم قديم 510، وسجل /roster يحمل مستخدماً أحدث 520 (وكيل)
    // بالإضافة إلى جهاز خبيث يحاول انتحال user_id = 1 الخاص بالمدير.
    await dbOwnerA.insert('users', {
      'id': 510,
      'name': 'كاشير قديم',
      'role': 'cashier',
      'permissions': 'pos',
      'device_id': 'DEV-PC-CONV',
      'is_me': 0,
      'active': 1,
      'workspace_id': wsId,
      'created_at': olderIso,
      'updated_at': olderIso,
    });
    await dbOwnerA.insert('users', {
      'id': 520,
      'name': 'كمبيوتر وكيل',
      'role': 'agent',
      'permissions': 'discount,view_reports',
      'device_id': 'DEV-PC-CONV',
      'is_me': 0,
      'active': 1,
      'workspace_id': wsId,
      'created_at': newerIso,
      'updated_at': newerIso,
    });
    await dbOwnerA.insert('devices', {
      'id': 'DEV-PC-CONV',
      'workspace_id': wsId,
      'name': 'كمبيوتر المحل',
      'user_id': 510,
      'is_owner': 0,
      'is_paired': 1,
      'created_at': olderIso,
      'updated_at': olderIso,
    });
    await dbOwnerA.insert('devices', {
      'id': 'DEV-BAD-PEER',
      'workspace_id': wsId,
      'name': 'عضو خبيث',
      'user_id': null,
      'is_owner': 0,
      'is_paired': 1,
      'created_at': olderIso,
      'updated_at': olderIso,
    });

    final store = <String, Object?>{
      '/workspaces/$wsId/roster/DEV-PC-CONV.json': {
        'id': 'DEV-PC-CONV',
        'device_id': 'DEV-PC-CONV',
        'name': 'كمبيوتر وكيل',
        'user_id': 520,
        'user_role': 'agent',
        'user_permissions': 'discount,view_reports',
        'role_updated_at_ms': newerMs,
        'is_owner': 0,
        'is_paired': 1,
        'updated_at': newerIso,
      },
      '/workspaces/$wsId/roster/DEV-BAD-PEER.json': {
        'id': 'DEV-BAD-PEER',
        'device_id': 'DEV-BAD-PEER',
        'name': 'عضو خبيث',
        'user_id': 1,
        'user_role': 'cashier',
        'user_permissions': 'pos',
        'role_updated_at_ms': newerMs,
        'is_owner': 0,
        'is_paired': 1,
        'updated_at': newerIso,
      },
    };
    final putLog = <String>[];
    final client = makeMockCloud(store, putLog: putLog);

    await http.runWithClient(() async {
      await CloudJoin.syncRoster(
        repoOwnerA,
        dbOwnerA,
        backendUrl: url,
        workspaceId: wsId,
      );
    }, () => client);

    final convDev = await dbOwnerA.query('devices', columns: ['user_id'], where: 'id = ?', whereArgs: ['DEV-PC-CONV'], limit: 1);
    expect(convDev.first['user_id'], 520);

    final badDev = await dbOwnerA.query('devices', columns: ['user_id'], where: 'id = ?', whereArgs: ['DEV-BAD-PEER'], limit: 1);
    expect(badDev.first['user_id'], isNull);

    // دورة ثانية: يجب ألا يُعاد PUT على DEV-PC-CONV بعد تقارب user_id والدور.
    putLog.clear();
    await http.runWithClient(() async {
      await CloudJoin.syncRoster(
        repoOwnerA,
        dbOwnerA,
        backendUrl: url,
        workspaceId: wsId,
      );
    }, () => client);
    expect(putLog.where((p) => p.contains('DEV-PC-CONV')), isEmpty);
  });
}
