// اختبارات وحدة v3.99.18+433:
// (أ) بقاء _anonUid ثابتاً وعدم إنشاء هوية مجهولة جديدة عند فشل _refreshAnonymous الشبكي المؤقت.
// (ب) حفظ cloud.anon.scope مع persistActiveSession ومنع مسح الجلسة عند ensureScopedAnonymous.
// (ج) نقل last_seen_at / last_sync_at في fetchMergedCloudRoster ومنع تكرار جهاز غير متصل لنفس hw_fingerprint.
// (د) ترجمة cloud-auth-failed: 401/403 و permission denied بوضوح في ErrorLocalizationMapper.
// (هـ) استعلام LogoutRequests.listPending بالفهرس المفهرس ?orderBy="status"&equalTo="pending".
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/sync/cloud_firebase_transport.dart';
import 'package:nexora_app/data/sync/cloud_join.dart';
import 'package:nexora_app/data/sync/device_id.dart';
import 'package:nexora_app/data/sync/error_localization_mapper.dart';
import 'package:nexora_app/data/sync/firebase_auth_service.dart';
import 'package:nexora_app/data/sync/logout_requests.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory tmp;
  late Database db;
  late Repo repo;

  setUp(() async {
    FirebaseAuthRest.clearMockForTest();
    CloudJoin.resetClient();
    tmp = await Directory.systemTemp.createTemp('nexora_v39918_');
    db = await databaseFactory.openDatabase(
      '${tmp.path}/app.db',
      options: OpenDatabaseOptions(
        onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON'),
      ),
    );
    await AppDatabase.createSchema(db);
    repo = Repo(databaseProvider: () async => db);
    await repo.initSyncInfra();
    await adoptCanonicalDeviceId(repo, 'DEV-MEMBER-433');
  });

  tearDown(() async {
    CloudJoin.resetClient();
    FirebaseAuthRest.clearMockForTest();
    await db.close();
    await tmp.delete(recursive: true);
  });

  test('(أ) فشل _refreshAnonymous المؤقت (500/شبكة) لا يمسح _anonUid ولا يستدعي signUp', () async {
    var signUpCalls = 0;
    var refreshCalls = 0;
    final client = MockClient((req) async {
      if (req.url.host.contains('securetoken')) {
        refreshCalls++;
        return http.Response('{"error":"internal"}', 500);
      }
      if (req.url.path.contains('accounts:signUp')) {
        signUpCalls++;
        return http.Response(
          jsonEncode({
            'idToken': 'TOK-UNWANTED',
            'refreshToken': 'REF-UNWANTED',
            'expiresIn': '3600',
            'localId': 'UID-NEW-BAD',
          }),
          200,
        );
      }
      return http.Response('null', 200);
    });

    FirebaseAuthRest.setMockTokenForTest(
      token: 'TOK-APPROVED',
      uid: 'UID-APPROVED-1',
      refreshToken: 'REF-APPROVED-1',
      expiryMs: 0,
    );

    final refreshed = await http.runWithClient(
      () => FirebaseAuthRest.forceRefreshToken(),
      () => client,
    );

    expect(refreshed, isNull);
    expect(refreshCalls, 1);
    expect(signUpCalls, 0,
        reason: 'ممنوع استدعاء _createAnonymous عند فشل refresh مؤقت');
    expect(FirebaseAuthRest.debugAnonUid, 'UID-APPROVED-1');
    expect(FirebaseAuthRest.debugAnonRefreshToken, 'REF-APPROVED-1');
  });

  test('(أ-2) رفض نهائي صريح (400 INVALID_REFRESH_TOKEN) يسمح بإنشاء هوية جديدة', () async {
    var signUpCalls = 0;
    final client = MockClient((req) async {
      if (req.url.host.contains('securetoken')) {
        return http.Response(
          '{"error":{"message":"INVALID_REFRESH_TOKEN"}}',
          400,
        );
      }
      if (req.url.path.contains('accounts:signUp')) {
        signUpCalls++;
        return http.Response(
          jsonEncode({
            'idToken': 'TOK-RECOVERED',
            'refreshToken': 'REF-RECOVERED',
            'expiresIn': '3600',
            'localId': 'UID-RECOVERED',
          }),
          200,
        );
      }
      return http.Response('null', 200);
    });

    FirebaseAuthRest.setMockTokenForTest(
      token: 'TOK-OLD',
      uid: 'UID-OLD',
      refreshToken: 'REF-REVOKED',
      expiryMs: 0,
    );

    final refreshed = await http.runWithClient(
      () => FirebaseAuthRest.forceRefreshToken(),
      () => client,
    );

    expect(refreshed, 'TOK-RECOVERED');
    expect(signUpCalls, 1);
    expect(FirebaseAuthRest.debugAnonUid, 'UID-RECOVERED');
  });

  test('(ب) persistActiveSession يحفظ cloud.anon.scope و ensureScopedAnonymous لا يمسح الجلسة', () async {
    const ws = 'WS-TEAM-433';
    FirebaseAuthRest.setMockTokenForTest(
      token: 'TOK-MEMBER',
      uid: 'UID-MEMBER-433',
      refreshToken: 'REF-MEMBER-433',
    );

    await FirebaseAuthRest.persistActiveSession(repo, workspaceId: ws);
    final st = await repo.settings();
    expect(st['cloud.anon.scope'], '$ws|DEV-MEMBER-433');

    await FirebaseAuthRest.ensureScopedAnonymous(repo, ws);
    expect(FirebaseAuthRest.debugAnonUid, 'UID-MEMBER-433');
    expect(FirebaseAuthRest.cachedIdToken, 'TOK-MEMBER');
  });

  test('(ج) mergeCloudRosterMaps ينقل أحدث last_seen_at/last_sync_at ويمنع تكرار جهاز غير متصل بنفس البصمة', () {
    const oldTs = '2026-12-20T08:00:00.000Z';
    const newSeenTs = '2026-12-23T07:55:00.000Z';
    const newSyncTs = '2026-12-23T07:54:00.000Z';

    final merged = CloudJoin.mergeCloudRosterMaps(
      rosterMap: {
        'DEV-ACTIVE': {
          'id': 'DEV-ACTIVE',
          'device_id': 'DEV-ACTIVE',
          'name': 'كاشير 1',
          'hw_fingerprint': 'FP-SAME-HW',
          'is_paired': 1,
          'last_seen_at': oldTs,
          'last_sync_at': oldTs,
          'updated_at': oldTs,
        },
      },
      devicesMap: {
        'DEV-ACTIVE': {
          'device_id': 'DEV-ACTIVE',
          'last_seen_at': newSeenTs,
          'last_sync_at': newSyncTs,
          'last_synced_time': newSyncTs,
          'updated_at': newSeenTs,
        },
        'DEV-STALE-DUP': {
          'device_id': 'DEV-STALE-DUP',
          'name': 'نسخة قديمة',
          'hw_fingerprint': 'fp-same-hw',
          'is_paired': 1,
          'last_seen_at': '2026-12-19T00:00:00.000Z',
          'updated_at': '2026-12-19T00:00:00.000Z',
        },
      },
      membersMap: const {},
    );

    expect(merged, isNotNull);
    expect(merged!.containsKey('DEV-ACTIVE'), isTrue);
    expect(merged.containsKey('DEV-STALE-DUP'), isFalse,
        reason: 'يجب منع إدراج جهاز مكرر قديم بنفس hw_fingerprint');
    final active = Map<String, dynamic>.from(merged['DEV-ACTIVE'] as Map);
    expect(active['last_seen_at'], newSeenTs);
    expect(active['last_sync_at'], newSyncTs);
    expect(active['last_synced_time'], newSyncTs);
  });

  test('(د) ErrorLocalizationMapper يترجم cloud-auth-failed: 401/403 و permission denied بدقة', () {
    final m401 = ErrorLocalizationMapper.translate('StateError: cloud-auth-failed: 401');
    expect(m401, contains('401'));
    expect(m401, contains('صلاحية جلسة الجهاز'));
    expect(m401, isNot(contains('حدث خطأ غير متوقع')));

    final m403 = ErrorLocalizationMapper.translate('cloud-http-403 permission denied');
    expect(m403, contains('403'));
    expect(m403, contains('صلاحية جلسة الجهاز'));

    final mUnauth = ErrorLocalizationMapper.translate('Unauthorized');
    expect(mUnauth, contains('401'));

    final mForbidden = ErrorLocalizationMapper.translate('Forbidden');
    expect(mForbidden, contains('403'));

    final mNet = ErrorLocalizationMapper.translate('SocketException: Failed host lookup');
    expect(mNet, contains('فشل الاتصال بخادم المزامنة'));
  });

  test('(هـ) LogoutRequests.listPending يستخدم الفهرس orderBy="status"&equalTo="pending"', () async {
    Uri? captured;
    final client = MockClient((req) async {
      captured = req.url;
      return http.Response.bytes(
        utf8.encode(jsonEncode({
          'lo_1': {
            'id': 'lo_1',
            'email': 'emp@test.com',
            'name': 'موظف',
            'deviceId': 'DEV-1',
            'status': 'pending',
            'createdAt': 1000,
          },
        })),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    });

    FirebaseAuthRest.setMockTokenForTest(token: 'TOK-QA', uid: 'UID-QA');
    final items = await http.runWithClient(
      () => LogoutRequests.listPending(
        backendUrl: 'https://qa-logout.firebaseio.com',
        workspaceId: 'WS-433',
        repo: repo,
      ),
      () => client,
    );

    expect(items, hasLength(1));
    expect(captured?.queryParameters['orderBy'], '"status"');
    expect(captured?.queryParameters['equalTo'], '"pending"');
  });

  test('(و) buildCursorQueryParams للبث اللحظي يستخدم نافذة limitToLast=5 لمنع إسقاط التنبيهات المتتابعة', () {
    final p = CloudFirebaseTransport.buildCursorQueryParams(
      lastSyncedCursor: 123456,
      indexField: 'server_time',
      forRealtimeStream: true,
    );
    expect(p['limitToLast'], '5');
    expect(p['orderBy'], '"server_time"');
    expect(p['startAt'], '123456');
  });
}
