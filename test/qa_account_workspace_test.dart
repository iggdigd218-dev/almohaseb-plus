// QA — معمارية حساب Google وعزل المساحات بمعرف المستخدم (UID).
//
// العقود:
//  - (3.61) أول دخول: الجلسة تُحفظ والفهرس السحابي يُسجَّل — بلا أي تغيير
//    على معرّف المساحة المحلي (لا WS-{uid} بعد اليوم).
//  - (3.61) حساب معروف بنسخة سحابية: لا استرداد تلقائي — القرار صريح فقط.
//  - جهاز عضو: لا يُمَس (memberUntouched).
//  - (استعادة 3.55) ensureWorkspace: معرّف عشوائي WS-XXXXXXXX دائماً —
//    مساحة العمل لا تُشتق من الحساب، وتسجيل الدخول لا يغيّرها أبداً.
//  - الترخيص يتبع الحساب: فهرس التجربة يُقرأ ببصمة uid لا بصمة العتاد.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:nexora_app/core/cloud_config.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/sync/account_workspace.dart';
import 'package:nexora_app/data/sync/firebase_auth_service.dart';
import 'package:nexora_app/data/sync/snapshot_apply.dart';
import 'package:nexora_app/data/sync/subscription_guard.dart';
import 'package:nexora_app/data/sync/workspace_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  late Directory tmp;
  late Database db;
  late Repo repo;
  const url = 'https://qa-account.europe-west1.firebasedatabase.app';
  const account = FirebaseAccount(
      uid: 'Uabc123XYZ', email: 'boss@example.com', displayName: 'المدير');

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    debugForceLegacyWorkspaceId = false;
    debugDefaultBackendUrlOverride = url;
    tmp = await Directory.systemTemp.createTemp('nexora_account_');
    db = await databaseFactory.openDatabase('${tmp.path}/acct.db',
        options: OpenDatabaseOptions(
            onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON')));
    await AppDatabase.createSchema(db);
    repo = Repo(databaseProvider: () async => db);
    await repo.initSyncInfra();
    await repo.bindWorkspaceId('WS-ACCTTEST');
  });

  tearDown(() async {
    debugDefaultBackendUrlOverride = null;
    await db.close();
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  MockClient fakeCloud(Map<String, Object?> store) => MockClient((req) async {
        final p = req.url.path;
        if (req.method == 'PUT') {
          store[p] = jsonDecode(req.body);
          return http.Response.bytes(utf8.encode(req.body), 200);
        }
        if (req.method == 'PATCH') {
          // (تدقيق 2026-11-04) PATCH يدمج الحقول في العقدة القائمة — كما يفعل
          // Firebase RTDB فعلياً — لا يستبدلها.
          final incoming = jsonDecode(req.body);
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
        return http.Response.bytes(utf8.encode(jsonEncode(store[p])), 200,
            headers: {'content-type': 'application/json; charset=utf-8'});
      });

  test('ACCT-01 (3.61) أول دخول: جلسة + فهرس — والمساحة لا تتغير',
      () async {
    final store = <String, Object?>{};
    final before = repo.requireWorkspaceId;
    final outcome = await http.runWithClient(
        () => AccountWorkspace.linkAccountOnly(repo,
            backendUrl: url, account: account),
        () => fakeCloud(store));
    expect(outcome, AccountLinkOutcome.migrated);
    // (استعادة 3.55) معرّف المساحة لم يتغيّر — لا WS-{uid} بعد اليوم.
    expect(repo.requireWorkspaceId, before);
    expect(repo.requireWorkspaceId, isNot('WS-${account.uid}'));
    // الفهرس سُجِّل بمساحة الجهاز الحالية لا بمساحة مشتقة من الحساب.
    final idx = store[
        '/workspaces/_registry/accounts_index/${account.uid}.json'] as Map?;
    expect(idx, isNotNull);
    expect(idx!['workspaceId'], before);
    // الجلسة حُفظت محلياً (Offline-First).
    expect(await FirebaseAuthRest.savedUid(repo), account.uid);
    expect(await FirebaseAuthRest.savedEmail(repo), account.email);
  });

  Future<void> seedLocalAccount(String name) async {
    await db.insert('accounts', {
      'id': DateTime.now().microsecondsSinceEpoch % 1000000,
      'workspace_id': repo.requireWorkspaceId,
      'name': name,
      'kind': 'customer',
      'phone': '',
      'notify_channel': 'none',
      'archived': 0,
      'deleted_at': '',
      'created_at': DateTime.now().toIso8601String(),
      'updated_at': DateTime.now().toIso8601String(),
    });
  }

  const orgWs = 'WS-${'Uabc123XYZ'}';

  Map<String, Object?> cloudBackupFor(String ws, String customerName) => {
        '/workspaces/$ws/backup.json': {
          'payload': {
            'app': 'nexora',
            'format': 'nexora-backup',
            'db_version': 1,
            'created_at': DateTime.now().toIso8601String(),
            'group_fingerprint': '',
            'workspace_mode': 'standalone',
            'data': {
              'accounts': [
                {
                  'id': 9,
                  'workspace_id': ws,
                  'name': customerName,
                  'kind': 'customer',
                  'phone': '',
                  'notify_channel': 'none',
                  'archived': 0,
                  'deleted_at': '',
                  'created_at': DateTime.now().toIso8601String(),
                  'updated_at': DateTime.now().toIso8601String(),
                }
              ],
            },
          },
        },
      };

  test('ACCT-02 (دفعة 65) حساب مرتبط بمساحة أخرى: تبديل آمن بلا دمج',
      () async {
    final before = repo.requireWorkspaceId;
    // بيانات محلية تخص المساحة (أ) — يجب أن تزول بالتفريغ فلا تتداخل مع (ب).
    await seedLocalAccount('عميل المساحة القديمة');
    final store = <String, Object?>{
      '/workspaces/_registry/accounts_index/${account.uid}.json': {
        'workspaceId': orgWs,
        'email': account.email,
      },
      ...cloudBackupFor(orgWs, 'عميل مؤسسة الحساب'),
    };
    final outcome = await http.runWithClient(
        () => AccountWorkspace.linkAccountOnly(repo,
            backendUrl: url, account: account),
        () => fakeCloud(store));
    expect(outcome, AccountLinkOutcome.switched);
    expect(repo.requireWorkspaceId, orgWs,
        reason: 'التبديل ينقل المساحة المحلية إلى مساحة الحساب (ب)');
    expect(repo.requireWorkspaceId, isNot(before));
    final accounts = await repo.accounts();
    expect(accounts.any((a) => a.name == 'عميل مؤسسة الحساب'), isTrue,
        reason: 'بيانات المساحة الجديدة تُنزَّل فور التبديل');
    expect(accounts.any((a) => a.name == 'عميل المساحة القديمة'), isFalse,
        reason: 'التفريغ يمنع تداخل حسابات (أ) مع (ب) — الدمج محظور');
    expect((await repo.settings())['account.type'], 'enterprise',
        reason: 'التبديل يرقّي نوع الحساب إلى مؤسسة');
  });

  test('ACCT-02b (دفعة 65) مساحة أخرى بلا نسخة سحابية: لا تفريغ ولا تغيير',
      () async {
    final before = repo.requireWorkspaceId;
    await seedLocalAccount('عميل المساحة القديمة');
    final store = <String, Object?>{
      '/workspaces/_registry/accounts_index/${account.uid}.json': {
        'workspaceId': orgWs,
        'email': account.email,
      },
      // عمداً: لا /workspaces/$orgWs/backup.json
    };
    final outcome = await http.runWithClient(
        () => AccountWorkspace.linkAccountOnly(repo,
            backendUrl: url, account: account),
        () => fakeCloud(store));
    expect(outcome, AccountLinkOutcome.switchUnavailable);
    expect(repo.requireWorkspaceId, before,
        reason: 'لا تفريغ قبل ضمان وجود ما يُنزَّل — لا جهاز فارغ أبداً');
    final accounts = await repo.accounts();
    expect(accounts.any((a) => a.name == 'عميل المساحة القديمة'), isTrue,
        reason: 'البيانات المحلية سليمة لم تُمسّ');
  });

  test('ACCT-02c (دفعة 65) فشل بعد التفريغ: استرجاع تلقائي بلا فقدان بيانات',
      () async {
    final before = repo.requireWorkspaceId;
    await seedLocalAccount('عميل المساحة القديمة');
    final store = <String, Object?>{
      '/workspaces/_registry/accounts_index/${account.uid}.json': {
        'workspaceId': orgWs,
        'email': account.email,
      },
      // النسخة موجودة (فيُسمح بالتفريغ) لكن بجدول غير معروف: تنجح
      // pull لأن data خريطة غير فارغة، ويفشل importAll بعد التفريغ.
      '/workspaces/$orgWs/backup.json': {
        'payload': {
          'app': 'nexora',
          'format': 'nexora-backup',
          'db_version': 1,
          'created_at': DateTime.now().toIso8601String(),
          'group_fingerprint': '',
          'workspace_mode': 'standalone',
          'data': {
            'unknown_table': [
              {'id': 1}
            ],
          },
        },
      },
    };
    final outcome = await http.runWithClient(
        () => AccountWorkspace.linkAccountOnly(repo,
            backendUrl: url, account: account),
        () => fakeCloud(store));
    expect(outcome, AccountLinkOutcome.switchRestored,
        reason: 'الفشل بعد التفريغ يُسترجع تلقائياً بدل ترك الجهاز فارغاً');
    final accounts = await repo.accounts();
    expect(accounts.any((a) => a.name == 'عميل المساحة القديمة'), isTrue,
        reason: 'بيانات المساحة الأصلية تعود كما كانت — لا فقدان صامت');
    expect(repo.requireWorkspaceId, before,
        reason: 'يُعكس ترحيل المساحة فلا تبقى البيانات المسترجعة يتيمة');
  });

  test('ACCT-03 جهاز عضو مجموعة لا يُمَس', () async {
    await db.insert(
        'sync_meta', {'key': 'workspaceMode', 'value': 'member'},
        conflictAlgorithm: ConflictAlgorithm.replace);
    final before = repo.requireWorkspaceId;
    final store = <String, Object?>{};
    final outcome = await http.runWithClient(
        () => AccountWorkspace.linkAccountOnly(repo,
            backendUrl: url, account: account),
        () => fakeCloud(store));
    expect(outcome, AccountLinkOutcome.memberUntouched);
    expect(repo.requireWorkspaceId, before);
    expect(store, isEmpty, reason: 'لا كتابات سحابية لجهاز العضو');
  });

  test('ACCT-04 أول إقلاع خام يعيد default ولا يستدعي السحابة نهائياً، وتوليد WS- يتم عند الإنشاء فقط', () async {
    debugDefaultBackendUrlOverride = null;
    final tmp2 = await Directory.systemTemp.createTemp('nexora_account2_');
    final db2 = await databaseFactory.openDatabase('${tmp2.path}/w.db',
        options: OpenDatabaseOptions(
            onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON')));
    await AppDatabase.createSchema(db2);
    final repo2 = Repo(databaseProvider: () async => db2);
    await repo2.initSyncInfra();
    final ws = await ensureWorkspace(db2, repo: repo2);
    expect(ws, 'default',
        reason: 'أول إقلاع خام يعيد default دون توليد WS-* وهمي');
    expect(await SubscriptionGuard.isWorkspaceCloudReady(repo2), isFalse,
        reason: 'أول إقلاع خام غير جاهز سحابياً ولا يطلق أي نبض سحابي');
    final generated = generateWorkspaceId();
    expect(generated, startsWith('WS-'));
    expect(generated.length, 11);
    await db2.close();
    await tmp2.delete(recursive: true);
  });

  MockClient fakeCloudWithChildren(Map<String, Object?> store) =>
      MockClient((req) async {
        final p = req.url.path;
        if (req.method == 'PUT') {
          store[p] = jsonDecode(req.body);
          return http.Response.bytes(utf8.encode(req.body), 200);
        }
        if (req.method == 'PATCH') {
          final incoming = jsonDecode(req.body);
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
        final startAt = int.tryParse(req.url.queryParameters['startAt'] ?? '');
        final children = <String, Object?>{};
        for (final e in store.entries) {
          if (e.key.startsWith('$prefix/')) {
            final childKey = Uri.decodeComponent(
              e.key.substring(prefix.length + 1).replaceAll('.json', ''),
            );
            final val = e.value;
            if (startAt != null && val is Map) {
              final st = (val['server_time'] as num?)?.toInt() ?? 0;
              if (st < startAt) continue;
            }
            children[childKey] = val;
          }
        }
        return http.Response.bytes(
          utf8.encode(jsonEncode(children.isNotEmpty ? children : null)),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      });

  test(
      'ACCT-05 فصل pulledWatermarkMs حسب المصدر الفعلي ورفض اللقطة المزورة عند التبديل',
      () async {
    const targetWs = 'WS-SRC-WATERMARK';
    final emailKey = AccountWorkspace.emailToKey(account.email);
    final nowIso = DateTime.now().toIso8601String();
    final oldIso =
        DateTime.now().subtract(const Duration(days: 2)).toIso8601String();

    final joinData = <String, Object?>{
      'accounts': [
        {
          'id': 11,
          'workspace_id': targetWs,
          'name': 'عميل لقطة الانضمام الأقدم',
          'kind': 'customer',
          'phone': '',
          'notify_channel': 'none',
          'archived': 0,
          'deleted_at': '',
          'created_at': oldIso,
          'updated_at': oldIso,
        },
      ],
    };
    final liveSnapData = <String, Object?>{
      'accounts': [
        {
          'id': 11,
          'workspace_id': targetWs,
          'name': 'عميل اللقطة الحية الأحدث',
          'kind': 'customer',
          'phone': '',
          'notify_channel': 'none',
          'archived': 0,
          'deleted_at': '',
          'created_at': oldIso,
          'updated_at': nowIso,
        },
      ],
    };

    // 1) عند وجود snapshot.json مزورة البصمة و joinSnapshot.json سليمة:
    //    تُرفض المزورة كلياً (بياناتها وخطها الزمني) وتُعتمد joinSnapshot.json بعلامتها الزمنية.
    final store1 = <String, Object?>{
      '/workspaces/_registry/emails_index/$emailKey.json': {
        'workspaceId': targetWs,
        'email': account.email,
      },
      '/workspaces/$targetWs/meta.json': {
        'id': targetWs,
        'owner_email': account.email,
        'storeName': 'متجر المصادر',
      },
      '/workspaces/$targetWs/joinSnapshot.json': {
        'serverWatermarkMs': 1765000100000,
        'checksum': SnapshotApply.computeSnapshotChecksum(joinData),
        'counts': SnapshotApply.computeTableCounts(joinData),
        'data': joinData,
      },
      '/workspaces/$targetWs/snapshot.json': {
        'serverWatermarkMs': 1765000900000,
        'checksum': 'tampered-checksum',
        'counts': SnapshotApply.computeTableCounts(liveSnapData),
        'data': liveSnapData,
      },
    };

    final outcome1 = await http.runWithClient(
      () => AccountWorkspace.linkAccountOnly(
        repo,
        backendUrl: url,
        account: account,
      ),
      () => fakeCloudWithChildren(store1),
    );
    expect(outcome1, AccountLinkOutcome.switched);
    expect(repo.requireWorkspaceId, targetWs);
    expect(
      (await repo.accounts()).any((a) => a.name == 'عميل لقطة الانضمام الأقدم'),
      isTrue,
    );
    final bar1 = (await db.query(
      'sync_meta',
      where: 'key = ?',
      whereArgs: ['atomic_sync_barrier:$targetWs'],
    ))
        .single;
    expect(bar1['value'], '1765000100000',
        reason: 'ممنوع وراثة الخط الزمني من اللقطة المرفوضة');
    final healed1 = (await db.query(
      'sync_meta',
      where: 'key = ?',
      whereArgs: ['healedCompactedTs:$targetWs'],
    ))
        .single;
    expect(healed1['value'], '1765000100000');

    // 2) عند وجود backup.json أغنى بياناتاً من joinSnapshot.json الأقدم:
    //    تُختار backup.json ويُصفَّر pulledWatermarkMs (لا تسرب من joinSnapshot.json)
    //    فتُسحب العملية اللاحقة لـ backup حتى لو كان طابعها قبل طابع joinSnapshot.
    const targetWs2 = 'WS-BACKUP-NOWM';
    await repo.bindWorkspaceId('WS-FRESH-LOCAL');
    final store2 = <String, Object?>{
      '/workspaces/_registry/emails_index/$emailKey.json': {
        'workspaceId': targetWs2,
        'email': account.email,
      },
      '/workspaces/$targetWs2/meta.json': {
        'id': targetWs2,
        'owner_email': account.email,
        'storeName': 'متجر النسخة الاحتياطية',
      },
      '/workspaces/$targetWs2/joinSnapshot.json': {
        'serverWatermarkMs': 1765000500000,
        'checksum': SnapshotApply.computeSnapshotChecksum(joinData),
        'counts': SnapshotApply.computeTableCounts(joinData),
        'data': joinData,
      },
      '/workspaces/$targetWs2/backup.json': {
        'payload': {
          'app': 'nexora',
          'format': 'nexora-backup',
          'db_version': 1,
          'created_at': oldIso,
          'workspace_mode': 'host',
          'data': {
            'accounts': [
              {
                'id': 21,
                'workspace_id': targetWs2,
                'name': 'عميل النسخة 1',
                'kind': 'customer',
                'phone': '',
                'notify_channel': 'none',
                'archived': 0,
                'deleted_at': '',
                'created_at': oldIso,
                'updated_at': oldIso,
              },
              {
                'id': 22,
                'workspace_id': targetWs2,
                'name': 'عميل النسخة 2',
                'kind': 'customer',
                'phone': '',
                'notify_channel': 'none',
                'archived': 0,
                'deleted_at': '',
                'created_at': oldIso,
                'updated_at': oldIso,
              },
            ],
          },
        },
      },
      '/workspaces/$targetWs2/operations/OP-AFTER-BKP.json': {
        'id': 'OP-AFTER-BKP',
        'device_id': 'PEER-DEV-9',
        'workspace_id': targetWs2,
        'entity_type': 'account',
        'entity_id': '23',
        'op_type': 'create',
        'version': 1,
        'parent_op_id': '',
        'payload': {
          'id': 23,
          'workspace_id': targetWs2,
          'name': 'عميل من العمليات بعد النسخة',
          'kind': 'customer',
          'created_at': nowIso,
          'updated_at': nowIso,
        },
        'device_time': nowIso,
        'timestamp': nowIso,
        'server_time': 1765000400000,
      },
    };

    final outcome2 = await http.runWithClient(
      () => AccountWorkspace.linkAccountOnly(
        repo,
        backendUrl: url,
        account: account,
      ),
      () => fakeCloudWithChildren(store2),
    );
    expect(outcome2, AccountLinkOutcome.switched);
    final accNames2 = (await repo.accounts()).map((a) => a.name).toSet();
    expect(accNames2, contains('عميل النسخة 1'));
    expect(accNames2, contains('عميل النسخة 2'));
    expect(accNames2, contains('عميل من العمليات بعد النسخة'),
        reason: 'تصفير pulledWatermarkMs مع backup.json يمنع فجوة العمليات');
    expect(
      await db.query(
        'sync_meta',
        where: 'key = ?',
        whereArgs: ['atomic_sync_barrier:$targetWs2'],
      ),
      isEmpty,
      reason: 'backup.json لا تزرع حاجز مزامنة من لقطة أخرى',
    );
  });

  test(
      'ACCT-06 عودة عضو سابق: عزل القاعدة السابقة للعضو ومنع فشل الاستيراد أو وراثة حاجز متضخم',
      () async {
    const memberWs = 'WS-RETURNING-MEM';
    const memberAcc = FirebaseAccount(
      uid: 'UID-MEM-77',
      email: 'cashier.return@example.com',
      displayName: 'كاشير عائد',
      idToken: 'TOK-MEM-77',
    );
    final memberEmailKey = AccountWorkspace.emailToKey(memberAcc.email);
    final nowIso = DateTime.now().toIso8601String();

    // تهيئة بقايا قاعدة محلية سابقة للعضو على المساحة المستهدفة:
    // - workspaceMode = member و selfRevoked = 1
    // - حاجز مزامنة متضخم جداً (9999999999999) + سجل operations لاحق للقطة
    // - صف جهاز is_owner = 0 ومستخدم كاشير محظور من importAll
    await repo.bindWorkspaceId(memberWs);
    await db.insert(
      'sync_meta',
      {'key': 'workspaceMode', 'value': 'standalone'},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await db.insert(
      'sync_meta',
      {'key': 'selfRevoked', 'value': '1'},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await db.insert(
      'sync_meta',
      {'key': 'atomic_sync_barrier:$memberWs', 'value': '9999999999999'},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await db.insert(
      'sync_meta',
      {'key': 'snapshotThroughTs:$memberWs', 'value': '9999999999999'},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await db.insert(
      'sync_meta',
      {'key': 'last_synced_cursor:$memberWs', 'value': '9999999999999'},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await db.insert(
      'sync_meta',
      {'key': 'healedCompactedTs:$memberWs', 'value': '9999999999999'},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await db.update(
      'devices',
      {'is_owner': 0, 'revoked_at': nowIso},
      where: 'id = ?',
      whereArgs: [repo.requireDeviceId],
    );
    await db.insert('users', {
      'id': 41,
      'workspace_id': memberWs,
      'name': 'كاشير قديم',
      'role': 'cashier',
      'permissions': '',
      'email': memberAcc.email,
      'is_me': 1,
      'active': 1,
      'created_at': nowIso,
      'updated_at': nowIso,
    });
    await db.insert('operations', {
      'id': 'OP-POST-SNAP-MEM',
      'device_id': 'DEV-OWNER-1',
      'workspace_id': memberWs,
      'entity_type': 'account',
      'entity_id': '302',
      'op_type': 'create',
      'payload': '{"id":302,"name":"عميل بعد اللقطة"}',
      'version': 1,
      'parent_op_id': '',
      'device_time': nowIso,
      'timestamp': nowIso,
      'server_time': 1765000600000,
      'synced': 1,
      'is_synced': 1,
    });

    final snapData = <String, Object?>{
      'accounts': [
        {
          'id': 301,
          'workspace_id': memberWs,
          'name': 'عميل اللقطة السحابية',
          'kind': 'customer',
          'phone': '',
          'notify_channel': 'none',
          'archived': 0,
          'deleted_at': '',
          'created_at': nowIso,
          'updated_at': nowIso,
        },
      ],
    };

    final store = <String, Object?>{
      '/workspaces/_registry/user_workspaces/$memberEmailKey.json': {
        memberWs: {
          'workspaceId': memberWs,
          'role': 'member',
          'role_code': 'cashier',
          'storeName': 'متجر العضو العائد',
        },
      },
      '/workspaces/$memberWs/meta.json': {
        'id': memberWs,
        'owner_email': 'true.owner@example.com',
        'storeName': 'متجر العضو العائد',
      },
      '/workspaces/$memberWs/snapshot.json': {
        'serverWatermarkMs': 1765000300000,
        'checksum': SnapshotApply.computeSnapshotChecksum(snapData),
        'counts': SnapshotApply.computeTableCounts(snapData),
        'data': snapData,
      },
      '/workspaces/$memberWs/operations/OP-POST-SNAP-MEM.json': {
        'id': 'OP-POST-SNAP-MEM',
        'device_id': 'DEV-OWNER-1',
        'workspace_id': memberWs,
        'entity_type': 'account',
        'entity_id': '302',
        'op_type': 'create',
        'version': 1,
        'parent_op_id': '',
        'payload': {
          'id': 302,
          'workspace_id': memberWs,
          'name': 'عميل بعد اللقطة',
          'kind': 'customer',
          'created_at': nowIso,
          'updated_at': nowIso,
        },
        'device_time': nowIso,
        'timestamp': nowIso,
        'server_time': 1765000600000,
      },
    };

    FirebaseAuthRest.primeAccountInMemory(memberAcc);
    final outcome = await http.runWithClient(
      () => AccountWorkspace.linkAccountOnly(
        repo,
        backendUrl: url,
        account: memberAcc,
        forceIsolateNewUser: true,
      ),
      () => fakeCloudWithChildren(store),
    );

    expect(outcome, AccountLinkOutcome.switched,
        reason: 'عودة العضو يجب ألا تفشل داخل importAll بسبب بقايا جلسة العضوية');
    expect(await repo.workspaceMode(), 'member');

    final accNames = (await repo.accounts()).map((a) => a.name).toSet();
    expect(accNames, contains('عميل اللقطة السحابية'));
    expect(accNames, contains('عميل بعد اللقطة'),
        reason: 'الحاجز المتضخم وسجل operations القديم للعضو لا يجوز أن يسببا فجوة سحب');

    final barRow = (await db.query(
      'sync_meta',
      where: 'key = ?',
      whereArgs: ['atomic_sync_barrier:$memberWs'],
    ))
        .single;
    expect(barRow['value'], '1765000300000',
        reason: 'يجب ضبط الحاجز من اللقطة السحابية وحدها لا من القاعدة السابقة للعضو');

    expect(
      await db.query(
        'sync_meta',
        where: 'key = ?',
        whereArgs: ['selfRevoked'],
      ),
      isEmpty,
    );
    // عدم ترقية العضو لمالك أو الكتابة فوق meta.json في السحابة
    final metaAfter = store['/workspaces/$memberWs/meta.json'] as Map;
    expect(metaAfter['owner_email'], 'true.owner@example.com');
  });

  test(
      'ACCT-08 قراءة snapshot_gz.json المضغوطة في تبديل المساحة مع غياب snapshot.json',
      () async {
    const gzWs = 'WS-GZIP-SWITCH';
    const ownerAcc = FirebaseAccount(
      uid: 'UID-GZIP-1',
      email: 'gzip.owner@example.com',
      displayName: 'مالك المضغوط',
      idToken: 'TOK-GZIP-1',
    );
    final emailKey = AccountWorkspace.emailToKey(ownerAcc.email);
    final nowIso = DateTime.now().toIso8601String();
    await repo.bindWorkspaceId('WS-LOCAL-BEFORE-GZ');

    final gzData = <String, Object?>{
      'accounts': [
        {
          'id': 51,
          'workspace_id': gzWs,
          'name': 'عميل اللقطة المضغوطة',
          'kind': 'customer',
          'phone': '',
          'notify_channel': 'none',
          'archived': 0,
          'deleted_at': '',
          'created_at': nowIso,
          'updated_at': nowIso,
        },
        {
          'id': 52,
          'workspace_id': gzWs,
          'name': 'مورد اللقطة المضغوطة',
          'kind': 'supplier',
          'phone': '',
          'notify_channel': 'none',
          'archived': 0,
          'deleted_at': '',
          'created_at': nowIso,
          'updated_at': nowIso,
        },
      ],
    };
    final gzEnvelope = await SnapshotApply.buildGzipEnvelopeAsync(
      gzData,
      schemaVersion: AppDatabase.schemaVersion,
      hostDeviceId: 'DEV-HOST-GZ',
      compactedThroughTs: 1765000800000,
      createdAt: nowIso,
      serverWatermarkMs: 1765000800000,
    );

    final store = <String, Object?>{
      '/workspaces/_registry/emails_index/$emailKey.json': {
        'workspaceId': gzWs,
        'email': ownerAcc.email,
      },
      '/workspaces/$gzWs/meta.json': {
        'id': gzWs,
        'owner_email': ownerAcc.email,
        'storeName': 'متجر السحابة المضغوطة',
      },
      // عمداً: snapshot_gz.json فقط موجودة (بدون snapshot.json) مع backup.json أقدم
      '/workspaces/$gzWs/snapshot_gz.json': gzEnvelope,
      '/workspaces/$gzWs/backup.json': {
        'payload': {
          'app': 'nexora',
          'format': 'nexora-backup',
          'db_version': 1,
          'created_at': nowIso,
          'data': {
            'accounts': [
              {
                'id': 99,
                'workspace_id': gzWs,
                'name': 'عميل النسخة الأقدم',
                'kind': 'customer',
                'phone': '',
                'notify_channel': 'none',
                'archived': 0,
                'deleted_at': '',
                'created_at': nowIso,
                'updated_at': nowIso,
              },
            ],
          },
        },
      },
    };

    final outcome = await http.runWithClient(
      () => AccountWorkspace.linkAccountOnly(
        repo,
        backendUrl: url,
        account: ownerAcc,
      ),
      () => fakeCloudWithChildren(store),
    );
    expect(outcome, AccountLinkOutcome.switched);
    expect(repo.requireWorkspaceId, gzWs);
    final accNames = (await repo.accounts()).map((a) => a.name).toSet();
    expect(accNames, contains('عميل اللقطة المضغوطة'));
    expect(accNames, contains('مورد اللقطة المضغوطة'));
    expect(accNames, isNot(contains('عميل النسخة الأقدم')));
    final barRow = (await db.query(
      'sync_meta',
      where: 'key = ?',
      whereArgs: ['atomic_sync_barrier:$gzWs'],
    ))
        .single;
    expect(barRow['value'], '1765000800000',
        reason: 'اعتماد snapshot_gz.json يحفظ الحاجز الذري للمزامنة');
  });

  test('ACCT-06 رفض 401 على الدفاتر مع 200 على meta لا ينشئ قشرة فارغة',
      () async {
    final before = repo.requireWorkspaceId;
    await seedLocalAccount('عميل محلي محمي');
    const deniedWs = 'WS-DENIED401';
    final deniedClient = MockClient((req) async {
      final p = req.url.path;
      if (p == '/workspaces/_registry/accounts_index/${account.uid}.json') {
        return http.Response(
          jsonEncode({'workspaceId': deniedWs, 'email': account.email}),
          200,
        );
      }
      if (p == '/workspaces/$deniedWs/meta.json') {
        return http.Response(
          jsonEncode({
            'storeName': 'منشأة محمية',
            'owner_email': 'other.owner@example.com',
          }),
          200,
        );
      }
      if (p.startsWith('/workspaces/$deniedWs/')) {
        return http.Response(
          jsonEncode({'error': 'Permission denied'}),
          401,
        );
      }
      return http.Response('null', 200);
    });

    final outcome = await http.runWithClient(
      () => AccountWorkspace.linkAccountOnly(
        repo,
        backendUrl: url,
        account: account,
      ),
      () => deniedClient,
    );

    expect(outcome, AccountLinkOutcome.switchUnavailable);
    expect(AccountWorkspace.lastSwitchAuthDenied, isTrue);
    expect(repo.requireWorkspaceId, before);
    final accNames = (await repo.accounts()).map((a) => a.name).toList();
    expect(accNames, contains('عميل محلي محمي'));
  });

  test('ACCT-07 فشل تسجيل members يمنع استهلاك كود الاسترجاع', () async {
    const resetWs = 'WS-RESET401';
    const resetCode = '123456';
    final futureExp = DateTime.now().millisecondsSinceEpoch + 3600000;
    var codeConsumed = false;
    var metaUpdated = false;
    FirebaseAuthRest.clearMockForTest();
    FirebaseAuthRest.setMockTokenForTest(token: 'TOK-ANON', uid: 'UID-ANON-1');
    addTearDown(FirebaseAuthRest.clearMockForTest);

    final client = MockClient((req) async {
      final p = req.url.path;
      if (p == '/workspaces/_registry/password_reset_codes/$resetCode.json' &&
          req.method == 'GET') {
        return http.Response(
          jsonEncode({
            'workspace_id': resetWs,
            'owner_email': 'owner@example.com',
            'used': false,
            'expires_at': futureExp,
          }),
          200,
        );
      }
      if (p == '/workspaces/$resetWs/password_reset_code.json' &&
          req.method == 'GET') {
        return http.Response(
          jsonEncode({
            'code': resetCode,
            'workspace_id': resetWs,
            'used': false,
            'attempts': 0,
            'expires_at': futureExp,
          }),
          200,
        );
      }
      if (p == '/workspaces/$resetWs/meta.json' && req.method == 'GET') {
        return http.Response(
          jsonEncode({'storeName': 'متجر اختبار', 'owner_email': 'owner@example.com'}),
          200,
        );
      }
      if (p == '/workspaces/$resetWs/members/UID-ANON-1.json' &&
          req.method == 'PUT') {
        return http.Response(jsonEncode({'error': 'Permission denied'}), 401);
      }
      if (p == '/workspaces/$resetWs/meta.json' && req.method == 'PATCH') {
        metaUpdated = true;
        return http.Response('{}', 200);
      }
      if (p == '/workspaces/$resetWs/password_reset_code.json' &&
          req.method == 'PATCH') {
        codeConsumed = true;
        return http.Response('{}', 200);
      }
      return http.Response('null', 200);
    });

    final res = await http.runWithClient(
      () => AccountWorkspace.verifyAndConsumeResetCode(
        backendUrl: url,
        identifier: 'owner@example.com',
        code: resetCode,
        newPassword: 'NewStrongPassword123',
        repo: repo,
      ),
      () => client,
    );

    expect(res.success, isFalse);
    expect(metaUpdated, isFalse);
    expect(codeConsumed, isFalse);
  });
}
