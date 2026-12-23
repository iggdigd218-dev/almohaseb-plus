// اختبار وحدة v3.99.17+432:
// 1. التحقق الصريح من التوكن و joinerUid مع إعادة محاولة التحديث لمرة واحدة ورفض
//    الإرسال برسالة عربية واضحة إذا تعذّرت المصادقة.
// 2. إعادة المحاولة بمفتاح فريد `${ourId}_r${ts}` عند رفض joinRequests/$ourId
//    بـ HTTP 401/403 (Permission denied)، مع الحفاظ على 'deviceId': ourId ومنع زيادة
//    عداد الأجهزة، ومتابعة reqKey في المراقب وجلب الطلبات والموافقة والاستطلاع والتنظيف.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/sync/cloud_join.dart';
import 'package:nexora_app/data/sync/device_id.dart';
import 'package:nexora_app/data/sync/firebase_auth_service.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _RejoinFakeCloud {
  final Map<String, Object?> store = {};
  final List<String> putPaths = [];
  final List<String> deletePaths = [];
  final List<String> getPaths = [];
  bool failAuthRefresh = false;

  static http.Response _utf8Json(String body, int status) =>
      http.Response.bytes(utf8.encode(body), status, headers: {
        'content-type': 'application/json; charset=utf-8',
      });

  http.Client client() => MockClient((req) async {
        final path = req.url.path;
        if (req.method == 'POST') {
          if (failAuthRefresh) {
            return _utf8Json('{"error":{"message":"AUTH_UNAVAILABLE"}}', 500);
          }
          if (req.url.host.contains('securetoken')) {
            return _utf8Json(
              '{"id_token":"TOK-NEW","refresh_token":"REF-NEW","expires_in":"3600","user_id":"UID-NEW"}',
              200,
            );
          }
          return _utf8Json(
            '{"idToken":"TOK-NEW","refreshToken":"REF-NEW","expiresIn":"3600","localId":"UID-NEW"}',
            200,
          );
        }

        if (req.method == 'PUT') {
          putPaths.add(path);
          final body = jsonDecode(req.body);
          // محاكاة قاعدة RTDB على joinRequests/$reqId:
          // إذا كانت العقدة موجودة مسبقاً بهوية uid مختلفة عن auth الحالي،
          // نرفض الكتابة بـ 401 Permission denied تماماً كما يحدث عند إعادة التثبيت.
          if (path.contains('/joinRequests/') && body is Map) {
            final existing = store[path];
            if (existing is Map) {
              final oldUid = '${existing['uid'] ?? ''}'.trim();
              final callerUid = FirebaseAuthRest.currentUid.trim();
              if (oldUid.isNotEmpty &&
                  callerUid.isNotEmpty &&
                  oldUid != callerUid &&
                  callerUid != 'UID-OWNER') {
                return _utf8Json('{"error":"Permission denied"}', 401);
              }
            }
          }
          store[path] = body;
          return _utf8Json(req.body, 200);
        }

        if (req.method == 'DELETE') {
          deletePaths.add(path);
          store.remove(path);
          return _utf8Json('null', 200);
        }

        getPaths.add(path);
        final v = store[path];
        if (v != null) return _utf8Json(jsonEncode(v), 200);

        final prefix = path.replaceAll('.json', '');
        final children = <String, Object?>{};
        for (final e in store.entries) {
          if (e.key.startsWith('$prefix/')) {
            final child =
                e.key.substring(prefix.length + 1).replaceAll('.json', '');
            children[Uri.decodeComponent(child)] = e.value;
          }
        }
        if (children.isNotEmpty) {
          return _utf8Json(jsonEncode(children), 200);
        }
        return _utf8Json('null', 200);
      });
}

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory tmp;
  late Database dbOwner;
  late Database dbJoiner;
  late Repo repoOwner;
  late Repo repoJoiner;
  const backendUrl = 'https://qa-rejoin-401.firebaseio.com';

  setUp(() async {
    FirebaseAuthRest.clearMockForTest();
    CloudJoin.resetClient();
    tmp = await Directory.systemTemp.createTemp('nexora_v39917_');
    Future<Database> open(String name) =>
        databaseFactory.openDatabase('${tmp.path}/$name.db',
            options: OpenDatabaseOptions(
                onConfigure: (db) => db.execute('PRAGMA foreign_keys = ON')));
    dbOwner = await open('owner');
    dbJoiner = await open('joiner');
    await AppDatabase.createSchema(dbOwner);
    await AppDatabase.createSchema(dbJoiner);
    repoOwner = Repo(databaseProvider: () async => dbOwner);
    repoJoiner = Repo(databaseProvider: () async => dbJoiner);
    await repoOwner.initSyncInfra();
    await repoJoiner.initSyncInfra();
    await adoptCanonicalDeviceId(repoOwner, 'DEV-OWNER-401');
    await adoptCanonicalDeviceId(repoJoiner, 'DEV-JOINER-401');
    await repoOwner.setSetting('cloudBackendUrl', backendUrl);
    await repoOwner.setSetting('cloudCode', 'QA401');
  });

  tearDown(() async {
    CloudJoin.resetClient();
    FirebaseAuthRest.clearMockForTest();
    await dbOwner.close();
    await dbJoiner.close();
    await tmp.delete(recursive: true);
  });

  test(
      '1) فشل المصادقة (توكن أو uid فارغ بعد إعادة التحديث) يرمي CloudJoinException عربي ولا يرسل PUT',
      () async {
    final cloud = _RejoinFakeCloud();
    FirebaseAuthRest.setMockTokenForTest(token: 'TOK-OWNER', uid: 'UID-OWNER');
    final inv = await http.runWithClient(
      () => CloudJoin.createInvite(repoOwner),
      cloud.client,
    );

    // جهاز بلا uid صالح + تعذر تحديث التوكن عبر الخادم.
    cloud.failAuthRefresh = true;
    FirebaseAuthRest.setMockTokenForTest(token: 'TOK-NO-UID', uid: '');
    cloud.putPaths.clear();

    await expectLater(
      http.runWithClient(
        () => CloudJoin.requestJoin(
          repoJoiner,
          backendUrl: backendUrl,
          tokenOrPin: inv.pin,
          deviceName: 'جهاز بلا هوية',
        ),
        cloud.client,
      ),
      throwsA(
        isA<CloudJoinException>().having(
          (e) => e.message,
          'message',
          allOf(contains('تعذّر التحقق من هوية الجهاز السحابية'), contains('التوكن')),
        ),
      ),
    );
    expect(
      cloud.putPaths.where((p) => p.contains('/joinRequests/')),
      isEmpty,
      reason: 'يُحظر إرسال طلب انضمام إلى joinRequests بلا توكن و uid صالحين',
    );
  });

  test(
      '2) عند رفض joinRequests/\$ourId بـ 401 بعد إعادة التثبيت: يُعاد الإرسال بمفتاح فريد مع حفظ deviceId الأصلي وتتبع كامل دورة الموافقة',
      () async {
    final cloud = _RejoinFakeCloud();
    FirebaseAuthRest.setMockTokenForTest(token: 'TOK-OWNER', uid: 'UID-OWNER');
    final inv = await http.runWithClient(
      () => CloudJoin.createInvite(repoOwner),
      cloud.client,
    );
    final ws = inv.workspaceId;

    // معرّف الجهاز الموحّد للعضو + طلب عالق قديم بهوية UID-OLD في السحابة.
    final joinerId = await ensureDeviceId(repoJoiner);
    expect(joinerId, 'DEV-JOINER-401');
    final oldReqPath =
        '/workspaces/$ws/joinRequests/${Uri.encodeComponent(joinerId)}.json';
    cloud.store[oldReqPath] = {
      'deviceId': joinerId,
      'uid': 'UID-OLD',
      'status': 'pending',
      'requestedAt': '2026-01-01T00:00:00.000Z',
    };

    // الجهاز أُعيد تثبيته فحصل على هوية سحابية جديدة UID-NEW.
    FirebaseAuthRest.setMockTokenForTest(token: 'TOK-NEW', uid: 'UID-NEW');
    cloud.putPaths.clear();

    await http.runWithClient(
      () => CloudJoin.requestJoin(
        repoJoiner,
        backendUrl: backendUrl,
        tokenOrPin: inv.pin,
        deviceName: 'كاشير مُعاد التثبيت',
      ),
      cloud.client,
    );

    // تحقق من المحاولة الأولى على ourId ثم إعادة المحاولة على ${ourId}_r<ts>.
    final reqPuts =
        cloud.putPaths.where((p) => p.contains('/joinRequests/')).toList();
    expect(reqPuts.length, 2);
    expect(reqPuts.first, oldReqPath);
    expect(reqPuts.last, contains('/joinRequests/${Uri.encodeComponent(joinerId)}_r'));

    // المفتاح المحفوظ محلياً وداخل الحمولة.
    final savedReqKey = await CloudJoin.resolvePendingRequestKey(
      repoJoiner,
      deviceId: joinerId,
    );
    expect(savedReqKey, startsWith('${joinerId}_r'));
    expect((await repoJoiner.settings())['pendingJoin.reqKey'], savedReqKey);

    final retryPath =
        '/workspaces/$ws/joinRequests/${Uri.encodeComponent(savedReqKey)}.json';
    final storedRetry = Map<String, Object?>.from(cloud.store[retryPath] as Map);
    expect(storedRetry['deviceId'], joinerId,
        reason: 'يجب الإبقاء على deviceId الأصلي لمنع زيادة عداد الأجهزة');
    expect(storedRetry['uid'], 'UID-NEW');
    expect(storedRetry['reqKey'], savedReqKey);
    expect(storedRetry['status'], 'pending');

    // JoinRequestWatcher يراقب العقدة الفعلية عند تمرير reqKey.
    final watcher = JoinRequestWatcher(
      backendUrl: backendUrl,
      workspaceId: ws,
      reqKey: savedReqKey,
      onRequestsChanged: () {},
    );
    expect(
      watcher.nodePath,
      'joinRequests/${Uri.encodeComponent(savedReqKey)}',
    );

    // المدير يجلب الطلبات فيظهر الطلب الجديد (مع التصفية ضد الطلب القديم العالق لنفس deviceId).
    FirebaseAuthRest.setMockTokenForTest(token: 'TOK-OWNER', uid: 'UID-OWNER');
    final fetched = await http.runWithClient(
      () => CloudJoin.fetchJoinRequests(
        repoOwner,
        backendUrl: backendUrl,
        workspaceId: ws,
      ),
      cloud.client,
    );
    expect(fetched.length, 1);
    expect(fetched.first['deviceId'], joinerId);
    expect(fetched.first['reqKey'], savedReqKey);

    // المدير يعتمد الطلب باستخدام reqKey الفعلي.
    await http.runWithClient(
      () => CloudJoin.approveJoinRequest(
        repoOwner,
        backendUrl: backendUrl,
        deviceId: joinerId,
        deviceName: 'كاشير مُعاد التثبيت',
        roleCode: 'cashier',
        workspaceId: ws,
        reqKey: savedReqKey,
      ),
      cloud.client,
    );

    // التحقق أن الموافقة كُتبت على العقدة الفريدة، و roster حافظ على joinerId فقط، ونُظف المفتاح المباشر القديم.
    final approvedRec =
        Map<String, Object?>.from(cloud.store[retryPath] as Map);
    expect(approvedRec['status'], 'approved');
    expect(approvedRec['deviceId'], joinerId);
    expect(approvedRec['role'], 'cashier');
    expect(cloud.store.containsKey(oldReqPath), isFalse);

    final rosterEntries = cloud.store.keys
        .where((k) => k.startsWith('/workspaces/$ws/roster/'))
        .toList();
    expect(rosterEntries,
        ['/workspaces/$ws/roster/${Uri.encodeComponent(joinerId)}.json']);

    final localDevices =
        await dbOwner.query('devices', where: 'id = ?', whereArgs: [joinerId]);
    expect(localDevices.length, 1);
    final allJoinerDevices = await dbOwner
        .query('devices', where: 'id LIKE ?', whereArgs: ['$joinerId%']);
    expect(allJoinerDevices.length, 1,
        reason: 'ممنوع تسجيل صف إضافي في devices بمفتاح _r');

    // الجهاز المنتظر يستطلع الحالة (حتى بدون تمرير reqKey) فيلتقط approved من pendingJoin.reqKey.
    FirebaseAuthRest.setMockTokenForTest(token: 'TOK-NEW', uid: 'UID-NEW');
    cloud.getPaths.clear();
    final polled = await http.runWithClient(
      () => CloudJoin.pollJoinStatus(
        repoJoiner,
        backendUrl: backendUrl,
        deviceId: joinerId,
        workspaceId: ws,
      ),
      cloud.client,
    );
    expect(cloud.getPaths, contains(retryPath));
    expect(polled['status'], 'approved');
    expect(polled['role'], 'cashier');

    // إتمام الانضمام يحذف العقدة الفعلية ${ourId}_r<ts> وينظف pendingJoin.*.
    cloud.deletePaths.clear();
    await http.runWithClient(
      () => CloudJoin.completeApprovedJoin(
        repoJoiner,
        backendUrl: backendUrl,
        token: polled['token']!,
        workspaceId: ws,
      ),
      cloud.client,
    );
    expect(cloud.deletePaths, contains(retryPath));
    expect(cloud.store.containsKey(retryPath), isFalse);
    final settingsAfter = await repoJoiner.settings();
    expect(settingsAfter.containsKey('pendingJoin.reqKey'), isFalse);
    expect(settingsAfter.containsKey('pendingJoin.token'), isFalse);
  });

  test(
      '3) approveJoinRequest يكتشف المفتاح الفريد تلقائياً عند غياب reqKey ولا يسجل جهازاً مكرراً',
      () async {
    final cloud = _RejoinFakeCloud();
    FirebaseAuthRest.setMockTokenForTest(token: 'TOK-OWNER', uid: 'UID-OWNER');
    final inv = await http.runWithClient(
      () => CloudJoin.createInvite(repoOwner),
      cloud.client,
    );
    final ws = inv.workspaceId;

    final joinerId = await ensureDeviceId(repoJoiner);
    final oldReqPath =
        '/workspaces/$ws/joinRequests/${Uri.encodeComponent(joinerId)}.json';
    cloud.store[oldReqPath] = {
      'deviceId': joinerId,
      'uid': 'UID-OLD',
      'status': 'pending',
      'requestedAt': '2026-01-01T00:00:00.000Z',
    };

    FirebaseAuthRest.setMockTokenForTest(token: 'TOK-NEW', uid: 'UID-NEW');
    await http.runWithClient(
      () => CloudJoin.requestJoin(
        repoJoiner,
        backendUrl: backendUrl,
        tokenOrPin: inv.pin,
        deviceName: 'كاشير احتياطي',
      ),
      cloud.client,
    );

    final savedReqKey = await CloudJoin.resolvePendingRequestKey(
      repoJoiner,
      deviceId: joinerId,
    );
    final retryPath =
        '/workspaces/$ws/joinRequests/${Uri.encodeComponent(savedReqKey)}.json';

    // استدعاء approveJoinRequest بدون تمرير reqKey: يجب أن يلتقط العقدة الأحدث.
    FirebaseAuthRest.setMockTokenForTest(token: 'TOK-OWNER', uid: 'UID-OWNER');
    await http.runWithClient(
      () => CloudJoin.approveJoinRequest(
        repoOwner,
        backendUrl: backendUrl,
        deviceId: joinerId,
        deviceName: 'كاشير احتياطي',
        roleCode: 'accountant',
        workspaceId: ws,
      ),
      cloud.client,
    );

    final approvedRec =
        Map<String, Object?>.from(cloud.store[retryPath] as Map);
    expect(approvedRec['status'], 'approved');
    expect(approvedRec['role'], 'accountant');
    expect(cloud.store.containsKey(oldReqPath), isFalse);
  });
}
