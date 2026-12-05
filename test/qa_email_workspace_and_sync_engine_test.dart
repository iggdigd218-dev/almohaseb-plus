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
import 'package:nexora_app/data/sync/conflict_resolver.dart';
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
  late Database db;
  late Repo repo;
  const url = 'https://qa-email-sync.europe-west1.firebasedatabase.app';
  const managerAccount = FirebaseAccount(
    uid: 'UID-MGR-999',
    email: 'Manager.Store@Example.com',
    displayName: 'المدير العام',
  );

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    debugForceLegacyWorkspaceId = false;
    debugDefaultBackendUrlOverride = url;
    tmp = await Directory.systemTemp.createTemp('qa_email_sync_');
    db = await databaseFactory.openDatabase(
      '${tmp.path}/test.db',
      options: OpenDatabaseOptions(
        onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON'),
      ),
    );
    await AppDatabase.createSchema(db);
    repo = Repo(databaseProvider: () async => db);
    await repo.initSyncInfra();
    await repo.bindWorkspaceId('WS-EMAILTST');
  });

  tearDown(() async {
    debugDefaultBackendUrlOverride = null;
    await db.close();
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  MockClient makeMockCloud(Map<String, Object?> store) => MockClient((req) async {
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
        final val = store[p];
        if (val == null) {
          return http.Response.bytes(utf8.encode('null'), 200);
        }
        return http.Response.bytes(
          utf8.encode(jsonEncode(val)),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      });

  test('EMAIL-01 مساحة العمل ترتبط بالبريد الإلكتروني وتفهرس بـ emails_index', () async {
    final store = <String, Object?>{};
    final client = makeMockCloud(store);

    final outcome = await http.runWithClient(
      () => AccountWorkspace.linkAccountOnly(repo,
          backendUrl: url, account: managerAccount),
      () => client,
    );

    expect(outcome, AccountLinkOutcome.migrated);
    final ws = repo.requireWorkspaceId;
    final emailKey = AccountWorkspace.emailToKey(managerAccount.email);

    // التحقق من إنشاء الفهرس السحابي للبريد
    final emailIndex = store['/workspaces/_registry/emails_index/$emailKey.json'] as Map?;
    expect(emailIndex, isNotNull);
    expect(emailIndex!['workspaceId'], ws);
    expect(emailIndex['email'], managerAccount.email.trim().toLowerCase());

    // التحقق من كتابة بيانات المساحة meta
    final meta = store['/workspaces/$ws/meta.json'] as Map?;
    expect(meta, isNotNull);
    expect(meta!['owner_email'], managerAccount.email.trim().toLowerCase());

    // التحقق من جدول workspaces المحلي
    final rows = await db.query('workspaces', where: 'id = ?', whereArgs: [ws]);
    expect(rows.isNotEmpty, isTrue);
    expect(rows.first['owner_email'], managerAccount.email.trim().toLowerCase());
  });

  test('EMAIL-02 نفس البريد يسترجع المساحة السابقة وبياناتها بالكامل عند إعادة التثبيت', () async {
    const existingWs = 'WS-SAVED-WORKSPACE-101';
    final emailKey = AccountWorkspace.emailToKey(managerAccount.email);

    final store = <String, Object?>{
      '/workspaces/_registry/emails_index/$emailKey.json': {
        'workspaceId': existingWs,
        'email': managerAccount.email.trim().toLowerCase(),
      },
      '/workspaces/$existingWs/backup.json': {
        'payload': {
          'app': 'nexora',
          'format': 'nexora-backup',
          'db_version': 1,
          'created_at': DateTime.now().toIso8601String(),
          'group_fingerprint': '',
          'workspace_mode': 'host',
          'data': {
            'accounts': [
              {
                'id': 555,
                'workspace_id': existingWs,
                'name': 'عميل مسترجع من السحابة',
                'kind': 'customer',
                'phone': '777123456',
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
    final client = makeMockCloud(store);

    // محاكاة جهاز جديد تم تثبيت التطبيق عليه خام (يملك مساحة محلية عشوائية مختلفة)
    final freshWs = repo.requireWorkspaceId;
    expect(freshWs, isNot(existingWs));

    final outcome = await http.runWithClient(
      () => AccountWorkspace.linkAccountOnly(repo,
          backendUrl: url, account: managerAccount),
      () => client,
    );

    expect(outcome, AccountLinkOutcome.switched);
    expect(repo.requireWorkspaceId, existingWs,
        reason: 'يجب أن يعتمد التطبيق مساحة البريد السابقة دون إنشاء مساحة جديدة');

    // التحقق من استرجاع البيانات بدون نقصان
    final accounts = await repo.accounts();
    expect(accounts.any((a) => a.id == 555 && a.name == 'عميل مسترجع من السحابة'), isTrue);

    // التحقق من صفة المدير
    expect(await repo.isWorkspaceOwner(), isTrue);
    expect(await repo.workspaceMode(), 'host');
  });

  test('EMAIL-03 منع وجود أكثر من مدير — المدير واحد فقط والأعضاء is_owner=0', () async {
    await repo.setSetting('account.email', managerAccount.email);
    await repo.restoreManagerOwnership();

    // إدراج أجهزة أعضاء وهمية
    final now = DateTime.now().toIso8601String();
    await db.insert('devices', {
      'id': 'DEV-MEMBER-1',
      'workspace_id': repo.requireWorkspaceId,
      'name': 'جهاز الكاشير 1',
      'is_owner': 1, // محاولة غير شرعية لصفة المدير
      'is_paired': 1,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('devices', {
      'id': 'DEV-MEMBER-2',
      'workspace_id': repo.requireWorkspaceId,
      'name': 'جهاز الكاشير 2',
      'is_owner': 0,
      'is_paired': 1,
      'created_at': now,
      'updated_at': now,
    });

    // استدعاء حارس التثبيت السيادي
    await repo.checkAndAutoPromoteManager();

    final owners = await db.query('devices', where: 'is_owner = 1');
    expect(owners.length, 1, reason: 'يمنع منعاً باتاً وجود أكثر من مدير في المجموعة');
    expect(owners.first['id'], repo.requireDeviceId);

    final memberDev = await db.query('devices', where: "id = 'DEV-MEMBER-1'");
    expect(memberDev.first['is_owner'], 0, reason: 'أجهزة الأعضاء لا تكون مدراء أبداً');
  });

  test('EMAIL-04 تطهير المساحات المحلية التي لا ترتبط ببريد إلكتروني', () async {
    final activeWs = repo.requireWorkspaceId;
    final now = DateTime.now().toIso8601String();

    // إدراج مساحات يتيمة بدون بريد
    await db.insert('workspaces', {
      'id': 'WS-ORPHAN-1',
      'name': 'مساحة مجهولة 1',
      'owner_google_id': '',
      'owner_email': '',
      'owner_name': '',
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('workspaces', {
      'id': 'WS-ORPHAN-2',
      'name': 'مساحة مجهولة 2',
      'owner_google_id': '',
      'owner_email': '   ',
      'owner_name': '',
      'created_at': now,
      'updated_at': now,
    });

    await repo.setSetting('account.email', 'manager@test.com');
    await db.update('workspaces', {'owner_email': 'manager@test.com'},
        where: 'id = ?', whereArgs: [activeWs]);

    await repo.purgeNonEmailWorkspaces();

    final remaining = await db.query('workspaces');
    expect(remaining.length, 1);
    expect(remaining.first['id'], activeWs);
    expect(remaining.first['owner_email'], 'manager@test.com');
  });

  test('EMAIL-05 رفض العمليات القادمة من مساحات أخرى لحماية العزل السيادي', () async {
    final activeWs = repo.requireWorkspaceId;
    final resolver = ConflictResolver();

    // عملية تنتمي لنفس المساحة
    final opSame = SyncOperation(
      id: 'OP-SAME-1',
      deviceId: 'PEER-DEV-1',
      workspaceId: activeWs,
      userId: 1,
      parentOpId: '',
      entityType: EntityKind.account,
      entityId: '777',
      opType: OpKind.create,
      version: 1,
      payload: {
        'id': 777,
        'workspace_id': activeWs,
        'name': 'عميل داخل المساحة',
        'kind': 'customer',
      },
      deviceTime: DateTime.now().toIso8601String(),
      timestamp: DateTime.now().toIso8601String(),
    );

    // عملية تنتمي لمساحة غريبة أخرى
    final opAlien = SyncOperation(
      id: 'OP-ALIEN-1',
      deviceId: 'PEER-DEV-2',
      workspaceId: 'WS-DIFFERENT-ORGANIZATION',
      userId: 1,
      parentOpId: '',
      entityType: EntityKind.account,
      entityId: '888',
      opType: OpKind.create,
      version: 1,
      payload: {
        'id': 888,
        'workspace_id': 'WS-DIFFERENT-ORGANIZATION',
        'name': 'عميل مساحة غريبة',
        'kind': 'customer',
      },
      deviceTime: DateTime.now().toIso8601String(),
      timestamp: DateTime.now().toIso8601String(),
    );

    final okSame = await repo.applyRemoteOperation(db, opSame, resolver);
    final okAlien = await repo.applyRemoteOperation(db, opAlien, resolver);

    expect(okSame, isTrue);
    expect(okAlien, isFalse, reason: 'ممنوع المزامنة خارج مساحة العمل الواحدة للمنشأة');
  });

  test('EMAIL-06 تعافي المزامنة بعد انقطاع طويل وترتيب التبعيات بدون أخطاء', () async {
    final ws = repo.requireWorkspaceId;
    final resolver = ConflictResolver();
    final now = DateTime.now().toIso8601String();

    // ترتيب العمليات السحابية: فاتورة قبل الصنف والحساب (محاكاة وصول غير مرتب)
    final opTx = SyncOperation(
      id: 'OP-TX-1',
      deviceId: 'PEER-OFFLINE',
      workspaceId: ws,
      userId: 1,
      parentOpId: '',
      entityType: EntityKind.tx,
      entityId: '999',
      opType: OpKind.create,
      version: 1,
      payload: {
        'id': 999,
        'workspace_id': ws,
        'account_id': 990,
        'type': 'sale',
        'amount': 1500.0,
        'date': now,
        'status': 'done',
        'sync_state': 'synced',
        'items': [
          {
            'item_id': 880,
            'name': 'صنف فاصوليا',
            'quantity': 2,
            'unit_price': 750.0,
          }
        ],
      },
      deviceTime: now,
      timestamp: now,
    );

    // عزل الفاتورة في الحجر الصحي لغياب الحساب والصنف دون إنشاء سجلات مؤقتة وهمية
    final applied = await repo.applyRemoteOperation(db, opTx, resolver);
    expect(applied, isFalse, reason: 'يجب عزل العملية عند غياب الآباء بدلاً من إنشاء سجلات مؤقتة');

    expect(await db.query('accounts', where: 'id = ?', whereArgs: [990]), isEmpty);
    expect(await db.query('items', where: 'id = ?', whereArgs: [880]), isEmpty);
    expect(await SyncQuarantineStore.countPending(db, workspaceId: ws), 1);

    // وصول الحساب 990 والصنف 880 الحقيقيين لاحقاً ثم إعادة تشغيل الحجر الصحي
    await repo.applyRemoteOperation(
      db,
      SyncOperation(
        id: 'OP-ACC-990',
        deviceId: 'PEER-OFFLINE',
        workspaceId: ws,
        userId: 1,
        parentOpId: '',
        entityType: EntityKind.account,
        entityId: '990',
        opType: OpKind.create,
        version: 1,
        payload: {'id': 990, 'workspace_id': ws, 'name': 'عميل حقيقي 990', 'kind': 'customer'},
        deviceTime: now,
        timestamp: now,
      ),
      resolver,
    );
    await repo.applyRemoteOperation(
      db,
      SyncOperation(
        id: 'OP-ITEM-880',
        deviceId: 'PEER-OFFLINE',
        workspaceId: ws,
        userId: 1,
        parentOpId: '',
        entityType: EntityKind.item,
        entityId: '880',
        opType: OpKind.create,
        version: 1,
        payload: {'id': 880, 'workspace_id': ws, 'name': 'صنف فاصوليا', 'sell_price': 750.0},
        deviceTime: now,
        timestamp: now,
      ),
      resolver,
    );

    final replayed = await SyncQuarantineStore.autoReplayResolvedQuarantine(repo, workspaceId: ws);
    expect(replayed, 1);

    final acc = await db.query('accounts', where: 'id = ?', whereArgs: [990]);
    expect(acc.first['name'], 'عميل حقيقي 990');

    final tx = await db.query('transactions', where: 'id = ?', whereArgs: [999]);
    expect(tx.isNotEmpty, isTrue);
    expect(tx.first['amount'], 1500.0);
  });

  test('EMAIL-07 معالج فحص وتوجيه الحسابات (Workspace Resolver) يفحص الفهارس السريعة بالتوازي ويميز حالات عدم الوجود والمهلة', () async {
    final bossKey = AccountWorkspace.emailToKey('boss@company.com');
    final empKey = AccountWorkspace.emailToKey('employee@company.com');
    final cloudDb = <String, dynamic>{
      '/workspaces/_registry/emails_index/$bossKey.json': {
        'workspaceId': 'WS-OWNER-100',
        'email': 'boss@company.com',
        'storeName': 'شركة القمة',
      },
      '/workspaces/WS-OWNER-100/meta.json': {
        'id': 'WS-OWNER-100',
        'owner_email': 'boss@company.com',
        'storeName': 'شركة القمة',
      },
      '/workspaces/_registry/user_workspaces/$empKey.json': {
        'WS-ROSTER-200': {
          'workspaceId': 'WS-ROSTER-200',
          'role': 'member',
          'role_code': 'accountant',
          'storeName': 'فرع الروستر',
        },
      },
      '/workspaces/WS-ROSTER-200/meta.json': {
        'id': 'WS-ROSTER-200',
        'owner_email': 'other@company.com',
        'storeName': 'فرع الروستر',
      },
    };

    final mockClient = MockClient((req) async {
      final path = req.url.path;
      // التأكد من عدم استدعاء تنزيل الشجرة الكاملة /workspaces.json أبداً
      expect(path, isNot('/workspaces.json'));
      if (req.method == 'GET' && cloudDb.containsKey(path)) {
        return http.Response.bytes(
          utf8.encode(jsonEncode(cloudDb[path])),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }
      return http.Response('null', 200);
    });

    await http.runWithClient(() async {
      final ownerRes = await AccountWorkspace.resolveWorkspaceInCloud(
        backendUrl: url,
        email: 'BOSS@company.com',
      );
      expect(ownerRes.found, isTrue);
      expect(ownerRes.status, CloudWorkspaceResolutionStatus.found);
      expect(ownerRes.workspaceId, 'WS-OWNER-100');
      expect(ownerRes.role, 'owner');

      final memberRes = await AccountWorkspace.resolveWorkspaceInCloud(
        backendUrl: url,
        email: 'Employee@company.com',
      );
      expect(memberRes.found, isTrue);
      expect(memberRes.status, CloudWorkspaceResolutionStatus.found);
      expect(memberRes.workspaceId, 'WS-ROSTER-200');
      expect(memberRes.role, 'member');
      expect(memberRes.memberRoleCode, 'accountant');

      final newUserRes = await AccountWorkspace.resolveWorkspaceInCloud(
        backendUrl: url,
        email: 'brandnew@company.com',
      );
      expect(newUserRes.found, isFalse);
      expect(newUserRes.isNotFound, isTrue);
      expect(newUserRes.status, CloudWorkspaceResolutionStatus.notFound);
    }, () => mockClient);

    // اختبار حالة خطأ الشبكة (networkError)
    final errorClient = MockClient((_) async => throw const SocketException('offline'));
    await http.runWithClient(() async {
      final errRes = await AccountWorkspace.resolveWorkspaceInCloud(
        backendUrl: url,
        email: 'boss@company.com',
      );
      expect(errRes.found, isFalse);
      expect(errRes.isNetworkOrTimeoutError, isTrue);
      expect(errRes.status, CloudWorkspaceResolutionStatus.networkError);
    }, () => errorClient);
  });

  test('EMAIL-08 تصفير الجلسة الكامل (Complete Session Purge) يمسح SharedPreferences ويغلق SQLite', () async {
    await FirebaseAuthRest.saveWorkspaceSessionPrefs(
      workspaceId: 'WS-ACTIVE-777',
      userRole: 'owner',
      businessName: 'متجر الأمانة',
      ownerEmail: 'owner@amana.com',
      ownerUid: 'UID-777',
      displayName: 'المالك',
    );
    final prefsBefore = await SharedPreferences.getInstance();
    expect(prefsBefore.getString(FirebaseAuthRest.prefsWorkspaceIdKey), 'WS-ACTIVE-777');
    expect(prefsBefore.getString(FirebaseAuthRest.prefsOwnerEmailKey), 'owner@amana.com');

    await FirebaseAuth.instance.signOut(repo);
    await DatabaseHelper.instance.close();

    final prefsAfter = await SharedPreferences.getInstance();
    expect(prefsAfter.getString(FirebaseAuthRest.prefsWorkspaceIdKey), isNull);
    expect(prefsAfter.getString(FirebaseAuthRest.prefsUserRoleKey), isNull);
    expect(prefsAfter.getString(FirebaseAuthRest.prefsBusinessNameKey), isNull);
    expect(prefsAfter.getString(FirebaseAuthRest.prefsOwnerEmailKey), isNull);
  });

  test('EMAIL-09 إنشاء منشأة جديدة يسجلها بتجربة سحابية 30 يوماً (جهاز واحد) ويعزل بياناتها', () async {
    final cloudDb = <String, String>{};
    final mockClient = MockClient((req) async {
      final path = req.url.path;
      if (req.method == 'PUT' || req.method == 'PATCH') {
        cloudDb[path] = utf8.decode(req.bodyBytes);
        return http.Response(
          cloudDb[path]!,
          200,
          headers: {'date': 'Mon, 11 Oct 2026 12:00:00 GMT'},
        );
      }
      if (req.method == 'GET') {
        final v = cloudDb[path];
        return http.Response.bytes(
          utf8.encode(v ?? 'null'),
          200,
          headers: {
            'content-type': 'application/json; charset=utf-8',
            'date': 'Mon, 11 Oct 2026 12:00:00 GMT',
          },
        );
      }
      return http.Response('null', 200);
    });

    await http.runWithClient(() async {
      // إضافة بيانات سابقة على الهاتف قبل إنشاء المنشأة الجديدة
      await db.insert('accounts', {
        'id': 501,
        'workspace_id': repo.requireWorkspaceId,
        'name': 'عميل سابق قديم',
        'kind': 'customer',
        'phone': '',
        'notify_channel': 'none',
        'archived': 0,
        'deleted_at': '',
        'created_at': DateTime.now().toIso8601String(),
        'updated_at': DateTime.now().toIso8601String(),
      });
      final oldWs = repo.requireWorkspaceId;

      final newWsId = await AccountWorkspace.createAndRegisterNewWorkspace(
        repo,
        backendUrl: url,
        storeName: 'مؤسسة فجر المستقبل',
        phone: '+967771234567',
        businessActivity: 'تجارة عامة',
        defaultCurrency: 'SAR',
        emailOverride: 'founder@future.com',
        uidOverride: 'UID-FOUNDER-1',
        displayNameOverride: 'مؤسس المنشأة',
      );

      expect(newWsId, isNot(equals(oldWs)));
      expect(repo.requireWorkspaceId, equals(newWsId));

      final st = await repo.settings();
      expect(st['businessName'], 'مؤسسة فجر المستقبل');
      expect(st['businessActivity'], 'تجارة عامة');
      expect(st['defaultCurrency'], 'SAR');
      expect(st['subscription.status'], 'trial');

      // التأكد من نظافة المنشأة الجديدة وعدم تسرب بيانات المنشأة السابقة إليها
      final accountsInNew = await repo.accounts(includeArchived: true, includeDeleted: true);
      expect(accountsInNew, isEmpty);

      // التأكد من تسجيل التجربة السحابية التلقائية (30 يوماً — جهاز واحد) في السحابة
      final subJson = cloudDb['/workspaces/$newWsId/subscription.json'];
      expect(subJson, isNotNull);
      final subMap = jsonDecode(subJson!) as Map<String, dynamic>;
      expect(subMap['status'], 'trial');
      expect(subMap['is_active'], isTrue);
      expect(subMap['plan_type'], 'individual');
      expect(subMap['max_devices'], 1);
      final features = subMap['features'] as Map<String, dynamic>;
      expect(features['can_use_categories'], isTrue);
      expect(features['multi_device_sync'], isFalse);

      // التأكد من إدراج المنشأة في قائمة منشآت المستخدم
      final list = await AccountWorkspace.listUserWorkspaces(repo, backendUrl: url);
      expect(list.any((w) => w.workspaceId == newWsId && w.storeName == 'مؤسسة فجر المستقبل'), isTrue);
    }, () => mockClient);
  });

  test('EMAIL-10 تسجيل بريد جديد عبر linkAccountOnly ثم حفظ نافذة إعداد المنشأة ينجح دون خطأ تكرار البريد', () async {
    final cloudDb = <String, String>{};
    final mockClient = MockClient((req) async {
      final path = req.url.path;
      if (req.method == 'PUT' || req.method == 'PATCH') {
        cloudDb[path] = utf8.decode(req.bodyBytes);
        return http.Response(
          cloudDb[path]!,
          200,
          headers: {'date': 'Mon, 11 Oct 2026 12:00:00 GMT'},
        );
      }
      if (req.method == 'GET') {
        final v = cloudDb[path];
        return http.Response.bytes(
          utf8.encode(v ?? 'null'),
          200,
          headers: {
            'content-type': 'application/json; charset=utf-8',
            'date': 'Mon, 11 Oct 2026 12:00:00 GMT',
          },
        );
      }
      return http.Response('null', 200);
    });

    await http.runWithClient(() async {
      const newAccount = FirebaseAccount(
        uid: 'UID-NEW-USER-88',
        email: 'newuser88@example.com',
        displayName: 'مستخدم جديد',
        idToken: 'TOKEN-NEW-88',
      );
      FirebaseAuthRest.primeAccountInMemory(newAccount);

      // 1) محاكاة تسجيل الدخول الأولي في شاشة البداية (يعزل المساحة ويوجه لـ CreateWorkspaceScreen)
      final outcome = await AccountWorkspace.linkAccountOnly(
        repo,
        backendUrl: url,
        account: newAccount,
        forceIsolateNewUser: true,
      );
      expect(outcome, AccountLinkOutcome.isolatedNewWorkspace);

      // 2) محاكاة الضغط على حفظ في نافذة إعداد بيانات المنشأة الجديدة
      final createdWs = await AccountWorkspace.createAndRegisterNewWorkspace(
        repo,
        backendUrl: url,
        storeName: 'متجر الرواد الحديث',
        phone: '+967770011223',
        businessActivity: 'مواد غذائية وتموينات',
        defaultCurrency: 'YER',
        emailOverride: newAccount.email,
        uidOverride: newAccount.uid,
        displayNameOverride: newAccount.displayName,
        isAdditionalWorkspace: false,
      );

      expect(createdWs, isNotEmpty);
      expect(repo.requireWorkspaceId, equals(createdWs));
      final st = await repo.settings();
      expect(st['businessName'], 'متجر الرواد الحديث');
      expect(st['account.email'], 'newuser88@example.com');
    }, () => mockClient);
  });

  test('EMAIL-11 البريد المسجل سابقاً يسترجع بيانات المنشأة من اللقطة وعمليات السحابة حتى لو كانت backup.json فارغة', () async {
    const existingWs = 'WS-RETURNING-500';
    const returningAcc = FirebaseAccount(
      uid: 'UID-RETURN-500',
      email: 'returning@store.com',
      displayName: 'مالك العودة',
      idToken: 'VALID-TOKEN-500',
    );
    final emailKey = AccountWorkspace.emailToKey(returningAcc.email);
    final nowIso = DateTime.now().toIso8601String();

    final store = <String, Object?>{
      '/workspaces/_registry/emails_index/$emailKey.json': {
        'workspaceId': existingWs,
        'email': returningAcc.email,
        'storeName': 'منشأة العودة التجارية',
      },
      '/workspaces/$existingWs/meta.json': {
        'id': existingWs,
        'owner_email': returningAcc.email,
        'storeName': 'منشأة العودة التجارية',
        'businessActivity': 'إلكترونيات وهواتف',
        'defaultCurrency': 'SAR',
        'phone': '+967771112223',
      },
      // backup.json أولية فارغة (أُنشئت لحظة التأسيس قبل إضافة الحسابات)
      '/workspaces/$existingWs/backup.json': {
        'payload': {
          'app': 'nexora',
          'format': 'nexora-backup',
          'db_version': 1,
          'created_at': nowIso,
          'data': {
            'accounts': <Map<String, Object?>>[],
          },
        },
      },
      // joinSnapshot.json تحتوي على الحسابات المضافة لاحقاً
      '/workspaces/$existingWs/joinSnapshot.json': {
        'data': {
          'accounts': [
            {
              'id': 901,
              'workspace_id': existingWs,
              'name': 'عميل من اللقطة السحابية',
              'kind': 'customer',
              'phone': '777999888',
              'notify_channel': 'none',
              'archived': 0,
              'deleted_at': '',
              'created_at': nowIso,
              'updated_at': nowIso,
            }
          ],
        },
      },
    };

    final client = MockClient((req) async {
      // التأكد من إرسال التوكن الموثق في طلبات السحابة
      expect(req.url.queryParameters['auth'], equals('VALID-TOKEN-500'));
      final p = req.url.path;
      if (req.method == 'PUT' || req.method == 'PATCH') {
        store[p] = jsonDecode(req.body);
        return http.Response.bytes(utf8.encode(req.body), 200);
      }
      final val = store[p];
      return http.Response.bytes(
        utf8.encode(jsonEncode(val)),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    });

    await http.runWithClient(() async {
      FirebaseAuthRest.primeAccountInMemory(returningAcc);
      final outcome = await AccountWorkspace.linkAccountOnly(
        repo,
        backendUrl: url,
        account: returningAcc,
        forceIsolateNewUser: true,
      );

      expect(outcome, AccountLinkOutcome.switched);
      expect(repo.requireWorkspaceId, existingWs);

      final st = await repo.settings();
      expect(st['businessName'], 'منشأة العودة التجارية');
      expect(st['businessActivity'], 'إلكترونيات وهواتف');
      expect(st['defaultCurrency'], 'SAR');

      final accounts = await repo.accounts();
      expect(
        accounts.any((a) => a.id == 901 && a.name == 'عميل من اللقطة السحابية'),
        isTrue,
      );
    }, () => client);
  });

  // ══ (إصلاح المنشآت الوهمية — Ghost Workspaces) ══

  test('GHOST-01 تسجيل الدخول العادي ببريد مختلف لا يولّد منشأة وهمية جديدة', () async {
    final store = <String, Object?>{};
    final client = makeMockCloud(store);

    // جهاز يملك منشأة قائمة بمالك بريد آخر (لا منشأة للبريد الوارد في السحابة).
    await repo.setSetting('account.email', 'old.owner@example.com');
    await repo.setSetting('businessName', 'متجر المالك الأصلي');
    final wsBefore = repo.requireWorkspaceId;
    expect(wsBefore, 'WS-EMAILTST');

    final outcome = await http.runWithClient(
      () => AccountWorkspace.linkAccountOnly(repo,
          backendUrl: url, account: managerAccount),
      () => client,
    );

    // بلا طلب عزل صريح: لا توليد WS-* ولا إنشاء قاعدة جديدة — يبقى على
    // مساحته الحالية ويربط الجلسة بها (migrated).
    expect(outcome, AccountLinkOutcome.migrated);
    expect(repo.requireWorkspaceId, wsBefore,
        reason: 'لا يجوز توليد مساحة عمل جديدة من خلف المستخدم');
  });

  test('GHOST-02 طلب العزل الصريح forceIsolateNewUser هو وحده من ينشئ مساحة جديدة',
      () async {
    final store = <String, Object?>{};
    final client = makeMockCloud(store);
    await repo.setSetting('account.email', 'old.owner@example.com');

    final outcome = await http.runWithClient(
      () => AccountWorkspace.linkAccountOnly(repo,
          backendUrl: url,
          account: managerAccount,
          forceIsolateNewUser: true),
      () => client,
    );

    expect(outcome, AccountLinkOutcome.isolatedNewWorkspace);
    expect(repo.requireWorkspaceId.startsWith('WS-'), isTrue);
    expect(repo.requireWorkspaceId, isNot('WS-EMAILTST'));
  });

  test('GHOST-03 معيار مسودة المنشأة الوهمية: بلا اسم حقيقي وبلا حسابات وحركات',
      () {
    // مسودة فارغة تماماً → شبح.
    expect(
      AccountWorkspace.isGhostWorkspaceSnapshot(
          storeName: '', accountsCount: 0, transactionsCount: 0),
      isTrue,
    );
    // الاسم الافتراضي لا يعدها منشأة حقيقية.
    expect(
      AccountWorkspace.isGhostWorkspaceSnapshot(
          storeName: 'متجري', accountsCount: 0, transactionsCount: 0),
      isTrue,
    );
    expect(
      AccountWorkspace.isGhostWorkspaceSnapshot(
          storeName: 'منشأتي', accountsCount: 0, transactionsCount: 0),
      isTrue,
    );
    // اسم تجاري حقيقي → ليست شبحاً حتى لو كانت فارغة مؤقتاً.
    expect(
      AccountWorkspace.isGhostWorkspaceSnapshot(
          storeName: 'متجر الأمانة', accountsCount: 0, transactionsCount: 0),
      isFalse,
    );
    // وجود بيانات مالية (حسابات أو حركات) يمنع اعتبارها شبحاً إطلاقاً.
    expect(
      AccountWorkspace.isGhostWorkspaceSnapshot(
          storeName: '', accountsCount: 5, transactionsCount: 0),
      isFalse,
    );
    expect(
      AccountWorkspace.isGhostWorkspaceSnapshot(
          storeName: 'منشأتي', accountsCount: 0, transactionsCount: 3),
      isFalse,
    );
  });

  test('GHOST-04 حذف منشأة لا يمس مؤشر البريد الرئيسي emails_index في السحابة',
      () async {
    final email = managerAccount.email.trim().toLowerCase();
    final emailKey = AccountWorkspace.emailToKey(email);
    const ws = 'WS-GHOST04';
    final store = <String, Object?>{
      '/workspaces/$ws.json': {'workspaceId': ws},
      '/workspaces/_registry/emails_index/$emailKey.json': {
        'workspaceId': ws,
        'email': email,
      },
      '/workspaces/_registry/user_workspaces/$emailKey/$ws.json': {
        'workspaceId': ws,
      },
    };
    final client = makeMockCloud(store);

    await http.runWithClient(
      () => AccountWorkspace.deleteWorkspaceRegistration(
        repo,
        backendUrl: url,
        workspaceId: ws,
        ownerEmail: email,
        deleteLocalDbFile: false,
      ),
      () => client,
    );

    // الفهرس الرئيسي للبريد يبقى سليماً — هو ما يهتدي به الدخول اللاحق.
    expect(store['/workspaces/_registry/emails_index/$emailKey.json'], isNotNull,
        reason: 'يُمنع مسح مؤشر البريد الرئيسي عند حذف منشأة');
    // إدخال المنشأة نفسها يُحذف من قائمة منشآت البريد ومن العقدة الجذرية.
    expect(store['/workspaces/_registry/user_workspaces/$emailKey/$ws.json'],
        isNull);
    expect(store['/workspaces/$ws.json'], isNull);
  });
}
