// اختبارات وحدة PR-A — v3.99.19+434:
// (1) إخراج العضو المطرود/المغادر: أولوية ختم الخادم، حفظ uid و kind=leave،
//     عدم مسح uid عند إعادة استدعاء expelMemberCompletely، وعدم الطرد الكاذب عند 403/الشبكة.
// (2) حظر شحن كود التفعيل/القسائم للمنشآت المفعّلة مدى الحياة قبل وسم الكود كمستخدم.
// (4) منع أجهزة الأعضاء غير المالكين من بث تعديلات سيادية على جدول users،
//     وتجميع/تعريب/إخفاء معرفات سجلات الحجر الصحي مع شارة «مرفوض أمنياً».
// (10) المسجّل التشخيصي الخفيف: تصنيف الأخطاء وتنقيح الأسرار وسقف المخزن الدائري.

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/diagnostic_logger.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/services/sync_orchestration_service.dart';
import 'package:nexora_app/data/sync/cloud_control_service.dart';
import 'package:nexora_app/data/sync/cloud_join.dart';
import 'package:nexora_app/data/sync/device_id.dart';
import 'package:nexora_app/data/sync/firebase_auth_service.dart';
import 'package:nexora_app/data/sync/quarantine_presenter.dart';
import 'package:nexora_app/data/sync/sync_quarantine.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _InMemoryRtdb {
  final Map<String, Object?> store = {};
  final List<String> patchPaths = [];

  static http.Response _json(String body, int status) => http.Response.bytes(
        utf8.encode(body),
        status,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );

  http.Client client() => MockClient((req) async {
        final path = req.url.path;
        if (req.method == 'PUT') {
          store[path] = jsonDecode(req.body);
          return _json(req.body, 200);
        }
        if (req.method == 'PATCH') {
          patchPaths.add(path);
          final body = jsonDecode(req.body);
          final prev = store[path];
          if (prev is Map && body is Map) {
            store[path] = {
              ...Map<String, dynamic>.from(prev),
              ...Map<String, dynamic>.from(body),
            };
          } else {
            store[path] = body;
          }
          return _json(req.body, 200);
        }
        if (req.method == 'DELETE') {
          store.remove(path);
          return _json('null', 200);
        }
        // GET
        if (store.containsKey(path)) {
          return _json(jsonEncode(store[path]), 200);
        }
        return _json('null', 200);
      });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  const backendUrl = 'https://pr-a-test.firebaseio.com';
  const wsId = 'WS-PR-A';
  const wsRoot = '/workspaces/$wsId';

  late Directory tmp;
  late Database db;
  late Repo repo;

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    FirebaseAuthRest.clearMockForTest();
    CloudJoin.resetClient();
    DiagnosticLogger.instance.clearForTest();
    DiagnosticLogger.instance.debugSink = (_) {};

    tmp = await Directory.systemTemp.createTemp('nexora_pr_a_');
    db = await databaseFactory.openDatabase(
      '${tmp.path}/app.db',
      options: OpenDatabaseOptions(
        onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON'),
      ),
    );
    await AppDatabase.createSchema(db);
    repo = Repo(databaseProvider: () async => db);
    await repo.initSyncInfra();
    await db.delete('workspaces');
    final now = DateTime.now().toIso8601String();
    await db.insert('workspaces', {
      'id': wsId,
      'name': 'منشأة اختبار PR-A',
      'created_at': now,
      'updated_at': now,
    });
    await repo.setSetting('sync.workspaceId', wsId);
    await repo.setSetting('cloudBackendUrl', backendUrl);
    await repo.refreshWorkspaceId();
  });

  tearDown(() async {
    DiagnosticLogger.instance.debugSink = null;
    CloudJoin.resetClient();
    FirebaseAuthRest.clearMockForTest();
    await db.close();
    await tmp.delete(recursive: true);
  });

  group('Note #1 — Expulsion & Leave Reliability', () {
    test('extractEvictionTimeMs prefers server_ts over skewed client clock', () {
      const serverMs = 1700000100000;
      const skewedClientMs = 1999999999000;
      expect(
        CloudJoin.extractEvictionTimeMs({
          'server_ts': serverMs,
          'evictedAtMs': skewedClientMs,
          'revokedAtMs': skewedClientMs,
        }),
        equals(serverMs),
      );
      // Falls back to local timestamps only when server_ts/server_time absent.
      expect(
        CloudJoin.extractEvictionTimeMs({
          'evictedAtMs': 1700000005000,
          'revokedAtMs': 1700000002000,
        }),
        equals(1700000005000),
      );
    });

    test('buildApprovedLeavePayload guarantees kind=leave, uid, and server_ts',
        () {
      final payload = CloudJoin.buildApprovedLeavePayload(
        {'deviceId': 'DEV-M1', 'status': 'pending'},
        deviceId: 'DEV-M1',
        fallbackUid: 'UID-MEMBER-1',
        approvedAtIso: '2026-12-23T10:00:00.000Z',
      );
      expect(payload['kind'], equals('leave'));
      expect(payload['status'], equals('approved'));
      expect(payload['uid'], equals('UID-MEMBER-1'));
      expect(payload['server_ts'], equals({'.sv': 'timestamp'}));
    });

    test('mergeEvictionPayload preserves existing uid on repeated call', () {
      final merged = CloudJoin.mergeEvictionPayload(
        deviceId: 'DEV-M1',
        targetUid: '',
        existingEviction: {'uid': 'UID-PRESERVED', 'status': 'expelled'},
        reason: 'removed_by_manager',
        nowMs: 1700000200000,
        nowIso: '2026-12-23T10:01:00.000Z',
      );
      expect(merged['uid'], equals('UID-PRESERVED'));
      expect(merged['reason'], equals('removed_by_manager'));
      expect(merged['server_ts'], equals({'.sv': 'timestamp'}));
    });

    test('expelMemberCompletely keeps uid even when called twice after deletes',
        () async {
      await adoptCanonicalDeviceId(repo, 'DEV-OWNER');
      await db.insert(
        'devices',
        {
          'id': 'DEV-OWNER',
          'workspace_id': wsId,
          'name': 'المالك',
          'is_paired': 1,
          'is_owner': 1,
          'revoked_at': '',
          'expelled_at': '',
          'created_at': DateTime.now().toIso8601String(),
          'updated_at': DateTime.now().toIso8601String(),
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      FirebaseAuthRest.setMockTokenForTest();

      final cloud = _InMemoryRtdb();
      cloud.store['$wsRoot/roster/DEV-M1.json'] = {
        'deviceId': 'DEV-M1',
        'uid': 'UID-M1-KEEP',
        'status': 'active',
      };
      cloud.store['$wsRoot/devices/DEV-M1.json'] = {
        'deviceId': 'DEV-M1',
        'uid': 'UID-M1-KEEP',
      };

      await http.runWithClient(() async {
        await CloudJoin.expelMemberCompletely(
          repo,
          backendUrl: backendUrl,
          workspaceId: wsId,
          deviceId: 'DEV-M1',
          reason: 'removed_by_manager',
        );
        // Second call: roster/devices/joinRequests are already deleted.
        await CloudJoin.expelMemberCompletely(
          repo,
          backendUrl: backendUrl,
          workspaceId: wsId,
          deviceId: 'DEV-M1',
          reason: 'removed_by_manager',
        );
      }, cloud.client);

      final ev = cloud.store['$wsRoot/evictions/DEV-M1.json'] as Map?;
      expect(ev, isNotNull);
      expect(ev!['uid'], equals('UID-M1-KEEP'));
      expect(ev['status'], equals('expelled'));
    });

    test('approveLeaveRequest resolves uid from roster and sets kind=leave',
        () async {
      FirebaseAuthRest.setMockTokenForTest();
      final cloud = _InMemoryRtdb();
      cloud.store['$wsRoot/joinRequests/DEV-M2.json'] = {
        'deviceId': 'DEV-M2',
        'status': 'pending',
      };
      cloud.store['$wsRoot/roster/DEV-M2.json'] = {
        'deviceId': 'DEV-M2',
        'uid': 'UID-M2-ROSTER',
      };

      await http.runWithClient(() async {
        await CloudJoin.approveLeaveRequest(
          backendUrl: backendUrl,
          workspaceId: wsId,
          deviceId: 'DEV-M2',
        );
      }, cloud.client);

      final req = cloud.store['$wsRoot/joinRequests/DEV-M2.json'] as Map?;
      expect(req, isNotNull);
      expect(req!['status'], equals('approved'));
      expect(req['kind'], equals('leave'));
      expect(req['uid'], equals('UID-M2-ROSTER'));
      expect(req['server_ts'], equals({'.sv': 'timestamp'}));
    });

    test('probeEviction classifies 403 and network errors without false expel',
        () async {
      FirebaseAuthRest.setMockTokenForTest();

      final authRes = await http.runWithClient(
        () => CloudJoin.probeEviction(
          backendUrl: backendUrl,
          workspaceId: wsId,
          deviceId: 'DEV-403',
        ),
        () => MockClient((_) async => http.Response('{"error":"Permission denied"}', 403)),
      );
      expect(authRes.kind, equals('none'));
      expect(authRes.authDenied, isTrue);

      final netRes = await http.runWithClient(
        () => CloudJoin.probeEviction(
          backendUrl: backendUrl,
          workspaceId: wsId,
          deviceId: 'DEV-NET',
        ),
        () => MockClient((_) async => throw const SocketException('Network is unreachable')),
      );
      expect(netRes.kind, equals('none'));
      expect(netRes.networkError, isTrue);
      expect(netRes.authDenied, isFalse);
    });
  });

  group('Note #2 — Lifetime Voucher Blocking', () {
    test('isSubscriptionLifetimeMap identifies lifetime plans accurately', () {
      expect(
        CloudControlService.isSubscriptionLifetimeMap({
          'status': 'active',
          'plan_type': 'lifetime',
          'expires_at': 0,
        }),
        isTrue,
      );
      expect(
        CloudControlService.isSubscriptionLifetimeMap({
          'status': 'active',
          'is_lifetime': true,
          'expires_at': 1700000000000,
        }),
        isTrue,
      );
      expect(
        CloudControlService.isSubscriptionLifetimeMap({
          'status': 'active',
          'plan_type': 'individual',
          'expires_at': DateTime(2095, 1, 1).millisecondsSinceEpoch,
        }),
        isTrue,
      );
      expect(
        CloudControlService.isSubscriptionLifetimeMap({
          'status': 'active',
          'plan_type': 'individual',
          'expires_at': DateTime(2027, 6, 1).millisecondsSinceEpoch,
        }),
        isFalse,
      );
      expect(
        CloudControlService.isSubscriptionLifetimeMap({
          'status': 'expired',
          'plan_type': 'lifetime',
        }),
        isFalse,
      );
    });

    test('redeemVoucherKey throws before patching voucher on lifetime ws',
        () async {
      await adoptCanonicalDeviceId(repo, 'DEV-LIFE');
      FirebaseAuthRest.setMockTokenForTest();
      final cloud = _InMemoryRtdb();
      cloud.store['/vouchers/VCH-TEST-1.json'] = {
        'isUsed': false,
        'durationDays': 30,
        'isLifetime': false,
      };
      cloud.store['$wsRoot/subscription.json'] = {
        'status': 'active',
        'plan_type': 'lifetime',
        'expires_at': DateTime(2099, 1, 1).millisecondsSinceEpoch,
      };

      await expectLater(
        http.runWithClient(
          () => CloudControlService.instance.redeemVoucherKey(
            repo,
            backendUrl: backendUrl,
            workspaceId: wsId,
            rawVoucherCode: 'VCH-TEST-1',
          ),
          cloud.client,
        ),
        throwsA(isA<StateError>()),
      );
      expect(cloud.patchPaths, isEmpty);
      expect(
        (cloud.store['/vouchers/VCH-TEST-1.json'] as Map)['isUsed'],
        isFalse,
      );
    });
  });

  group('Note #4 — Non-Owner Users Mutation & Quarantine Presenter', () {
    test('non-owner member does not queue EntityKind.user on email or rename',
        () async {
      final now = DateTime.now().toIso8601String();
      await adoptCanonicalDeviceId(repo, 'DEV-MEMBER-ONLY');
      await db.insert('sync_meta', {'key': 'workspaceMode', 'value': 'member'},
          conflictAlgorithm: ConflictAlgorithm.replace);
      await db.insert('users', {
        'workspace_id': wsId,
        'name': 'موظف مبيعات',
        'role': 'staff',
        'email': '',
        'is_me': 1,
        'active': 1,
        'created_at': now,
        'updated_at': now,
      });
      final uRows = await db.query('users', where: 'is_me = 1', limit: 1);
      final userId = uRows.first['id'] as int;
      await db.insert(
        'devices',
        {
          'id': 'DEV-MEMBER-ONLY',
          'workspace_id': wsId,
          'name': 'هاتف الموظف',
          'is_paired': 1,
          'is_owner': 0,
          'user_id': userId,
          'revoked_at': '',
          'expelled_at': '',
          'created_at': now,
          'updated_at': now,
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      await repo.setSetting(Repo.accountEmailKey, 'member@example.com');

      await repo.ensureSelfUserEmail();
      await repo.renameSelfDevice('هاتف الموظف الجديد');

      final updatedUser =
          (await db.query('users', where: 'id = ?', whereArgs: [userId])).first;
      expect(updatedUser['email'], equals('member@example.com'));
      expect(updatedUser['name'], equals('هاتف الموظف الجديد'));

      final userOps = await db.query(
        'sync_queue',
        where: "entity_type = 'user'",
      );
      expect(userOps, isEmpty);
    });

    test('QuarantinePresenter groups, localizes Arabic, hides UUIDs, badges security',
        () {
      const e1 = QuarantineHealthEntry(
        opId: 'op_12345678-1111-2222-3333-444455556666',
        workspaceId: wsId,
        deviceId: 'dev_aaaaaaaa-bbbb-cccc-dddd-111111222222',
        entityType: 'setting',
        entityId: '12345678-1111-2222-3333-444455556666',
        opType: 'update',
        reason: SyncQuarantineStore.kReasonSovereignViolation,
        status: 'pending',
        attempts: 2,
        missingParentTable: '',
        missingParentId: '',
        details: 'Blocked non-owner device dev_abc123456 from mutating settings',
        summary: '12345678-1111-2222-3333-444455556666',
        createdAt: '2026-12-23T08:00:00Z',
        updatedAt: '2026-12-23T09:00:00Z',
      );
      const e2 = QuarantineHealthEntry(
        opId: 'op_99999999-1111-2222-3333-444455556666',
        workspaceId: wsId,
        deviceId: 'dev_aaaaaaaa-bbbb-cccc-dddd-111111222222',
        entityType: 'setting',
        entityId: '12345678-1111-2222-3333-444455556666',
        opType: 'update',
        reason: SyncQuarantineStore.kReasonSovereignViolation,
        status: 'pending',
        attempts: 3,
        missingParentTable: '',
        missingParentId: '',
        details: 'Blocked non-owner device dev_abc123456 from mutating settings',
        summary: '12345678-1111-2222-3333-444455556666',
        createdAt: '2026-12-23T09:10:00Z',
        updatedAt: '2026-12-23T09:30:00Z',
      );

      final grouped = QuarantinePresenter.groupEntries([e1, e2]);
      expect(grouped, hasLength(1));
      final g = grouped.first;
      expect(g.count, equals(2));
      expect(g.totalAttempts, equals(5));
      expect(g.isSecurityRejected, isTrue);
      expect(g.badgeLabel, equals('مرفوض أمنياً'));
      expect(g.localizedDetails, contains('تم حجب محاولة تعديل'));
      expect(g.localizedDetails.toLowerCase(), isNot(contains('blocked non-owner')));
      expect(g.summary, isNot(contains('12345678-1111')));
    });
  });

  group('Note #10 — DiagnosticLogger Foundation', () {
    test('classifies categories and redacts tokens/secrets safely', () {
      expect(
        DiagnosticLogger.classify(const SocketException('Connection refused')),
        equals(DiagnosticErrorCategory.network),
      );
      expect(
        DiagnosticLogger.classify('HTTP 403 Permission denied', statusCode: 403),
        equals(DiagnosticErrorCategory.auth401_403),
      );
      expect(
        DiagnosticLogger.classify('DatabaseException(no such table: items)'),
        equals(DiagnosticErrorCategory.dbError),
      );
      expect(
        DiagnosticLogger.classify('HTTP 409 unique constraint conflict'),
        equals(DiagnosticErrorCategory.conflict),
      );
      expect(
        DiagnosticLogger.classify('unexpected error'),
        equals(DiagnosticErrorCategory.unknown),
      );

      final redacted = DiagnosticLogger.redactSecrets(
        'GET https://x.firebaseio.com/a.json?auth=SECRET123 Bearer eyJhbGci.xyz AIzaSyAbCdEfGhIjKlMnOpQrStUvWxYz1234 password=myPass',
      );
      expect(redacted, isNot(contains('SECRET123')));
      expect(redacted, isNot(contains('eyJhbGci.xyz')));
      expect(redacted, isNot(contains('AIzaSyAbCdEfGhIjKlMnOpQrStUvWxYz1234')));
      expect(redacted, isNot(contains('myPass')));
      expect(redacted, contains('[REDACTED]'));
    });

    test('caps ring buffer at maxEntries', () {
      for (var i = 0; i < DiagnosticLogger.maxEntries + 25; i++) {
        DiagnosticLogger.instance.recordError('test', 'err #$i');
      }
      final events = DiagnosticLogger.instance.recentEvents(limit: 500);
      expect(events.length, equals(DiagnosticLogger.maxEntries));
      expect(events.first.error, contains('${DiagnosticLogger.maxEntries + 24}'));
    });
  });
}
