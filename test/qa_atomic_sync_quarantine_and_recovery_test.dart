import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:nexora_app/core/accounting.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/data/backup_engine.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/sync/apply_remote.dart';
import 'package:nexora_app/data/sync/catalog_recovery_service.dart';
import 'package:nexora_app/data/sync/catalog_sync_guard.dart';
import 'package:nexora_app/data/sync/cloud_firebase_transport.dart';
import 'package:nexora_app/data/sync/cloud_join.dart';
import 'package:nexora_app/data/sync/conflict_resolver.dart';
import 'package:nexora_app/data/sync/device_id.dart';
import 'package:nexora_app/data/sync/operation.dart';
import 'package:nexora_app/data/sync/snapshot_apply.dart';
import 'package:nexora_app/data/sync/sync_quarantine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _AtomicMockCloud {
  final Map<String, Object?> store = {};
  final List<String> putOrder = [];
  int mockServerTimeMs = 1765000123000;

  static http.Response _jsonResp(Object? data, [int status = 200]) =>
      http.Response.bytes(
        utf8.encode(data == null ? 'null' : jsonEncode(data)),
        status,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );

  Object? _resolveServerTimestamp(Object? v) {
    if (v is Map) {
      if (v['.sv'] == 'timestamp') {
        return mockServerTimeMs;
      }
      return {
        for (final e in v.entries) '${e.key}': _resolveServerTimestamp(e.value),
      };
    }
    if (v is List) {
      return [for (final item in v) _resolveServerTimestamp(item)];
    }
    return v;
  }

  http.Client client() => MockClient((req) async {
        if (req.method == 'POST') {
          if (req.url.host.contains('securetoken')) {
            return _jsonResp({
              'id_token': 'TOK-ATOMIC',
              'refresh_token': 'REF-ATOMIC',
              'expires_in': '3600',
              'user_id': 'UID-ATOMIC',
            });
          }
          return _jsonResp({
            'idToken': 'TOK-ATOMIC',
            'refreshToken': 'REF-ATOMIC',
            'expiresIn': '3600',
            'localId': 'UID-ATOMIC',
          });
        }
        final path = req.url.path;
        if (req.method == 'PUT') {
          putOrder.add(path);
          final resolved = _resolveServerTimestamp(jsonDecode(req.body));
          store[path] = resolved;
          return _jsonResp(resolved);
        }
        if (req.method == 'PATCH') {
          final existing = store[path] is Map
              ? Map<String, Object?>.from(store[path] as Map)
              : <String, Object?>{};
          final patch = _resolveServerTimestamp(jsonDecode(req.body));
          if (patch is Map) {
            existing.addAll(Map<String, Object?>.from(patch));
          }
          store[path] = existing;
          return _jsonResp(existing);
        }
        if (req.method == 'DELETE') {
          store.remove(path);
          return _jsonResp(null);
        }
        if (path.endsWith('/subscription.json')) {
          final direct = store[path];
          if (direct is Map && (direct['max_devices'] is num) && (direct['max_devices'] as num) > 1) {
            return _jsonResp(direct);
          }
          final fallback = <String, Object?>{
            'status': 'active',
            'plan_type': 'enterprise',
            'max_devices': 10,
            'is_active': true,
            'created_at': 1765000000000,
            'expires_at': 1999999999000,
            'features': {'all': true},
          };
          if (direct is Map) {
            for (final e in direct.entries) {
              fallback['${e.key}'] = e.value;
            }
            fallback['max_devices'] = 10;
            fallback['plan_type'] = 'enterprise';
          }
          store[path] = fallback;
          return _jsonResp(fallback);
        }
        final direct = store[path];
        if (direct != null) return _jsonResp(direct);
        final prefix = path.replaceAll('.json', '');
        final children = <String, Object?>{};
        for (final e in store.entries) {
          if (e.key.startsWith('$prefix/')) {
            final child = e.key
                .substring(prefix.length + 1)
                .replaceAll('.json', '');
            children[Uri.decodeComponent(child)] = e.value;
          }
        }
        if (children.isNotEmpty) return _jsonResp(children);
        return _jsonResp(null);
      });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  const url = 'https://atomic-qa.firebaseio.com';
  late Directory tmp;
  late Database dbA;
  late Database dbB;
  late Repo repoA;
  late Repo repoB;
  final now = DateTime(2026, 11, 1);

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('nexora_atomic_qa_');
    Future<Database> open(String name) => databaseFactory.openDatabase(
          '${tmp.path}/$name.db',
          options: OpenDatabaseOptions(
            onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON'),
          ),
        );
    dbA = await open('owner');
    dbB = await open('member');
    await AppDatabase.createSchema(dbA);
    await AppDatabase.createSchema(dbB);
    repoA = Repo(databaseProvider: () async => dbA);
    repoB = Repo(databaseProvider: () async => dbB);
    await repoA.initSyncInfra();
    await repoB.initSyncInfra();
    await repoA.setSetting('cloudBackendUrl', url);
    await repoA.setSetting('cloudCode', 'ATM99');
  });

  tearDown(() async {
    if (dbA.isOpen) await dbA.close();
    if (dbB.isOpen) await dbB.close();
    if (await tmp.exists()) {
      await tmp.delete(recursive: true);
    }
  });

  test(
      'ATOMIC-01: اللقطة الذرية تُرفع وتُفحص بالبصمة قبل إشارة الموافقة، وتمنع التراجع الزمني وترقية العضو بالبريد',
      () async {
    final cloud = _AtomicMockCloud();
    await repoA.saveAccount(Account(
      name: 'عميل سيادي',
      kind: AccountKind.customer,
      notifyChannel: 'none',
      createdAt: now,
      updatedAt: now,
    ));
    await repoA.saveItem(Item(
      name: 'صنف سيادي 1',
      sellPrice: 1200,
      quantity: 30,
      plu: 42,
      createdAt: now,
      updatedAt: now,
    ));
    await repoA.setSetting('businessName', 'مؤسسة السيادة');

    // بريد محلي سابق في جهاز العضو لا يجوز أن يرقّيه مالكاً بعد الانضمام
    await repoB.setSetting('account.email', 'member.personal@test.com');

    final invite = await http.runWithClient(
      () => CloudJoin.createInvite(repoA),
      cloud.client,
    );
    final devB = await ensureDeviceId(repoB);

    await http.runWithClient(
      () => CloudJoin.approveJoinRequest(
        repoA,
        backendUrl: invite.backendUrl,
        deviceId: devB,
        deviceName: 'ايمن ل ...',
        roleCode: 'cashier',
        workspaceId: invite.workspaceId,
      ),
      cloud.client,
    );

    final snapKey = '/workspaces/${invite.workspaceId}/joinSnapshot.json';
    final approvedReqKey =
        '/workspaces/${invite.workspaceId}/joinRequests/$devB.json';
    final snapIdx = cloud.putOrder.indexOf(snapKey);
    final reqIdx = cloud.putOrder.indexOf(approvedReqKey);
    expect(snapIdx, greaterThanOrEqualTo(0));
    expect(reqIdx, greaterThan(snapIdx),
        reason: 'يجب رفع اللقطة الذرية بالكامل قبل كتابة إشارة approved');

    final snapRec = cloud.store[snapKey] as Map<String, Object?>;
    expect(snapRec['schemaVersion'], AppDatabase.schemaVersion);
    expect(snapRec['serverWatermarkMs'], cloud.mockServerTimeMs);
    expect('${snapRec['checksum'] ?? ''}', isNotEmpty);
    expect(snapRec['counts'], isA<Map>());

    // تجربة عبث بالبصمة يفشل مع CloudJoinException قبل مسح بيانات العضو
    final originalChecksum = snapRec['checksum'];
    snapRec['checksum'] = '0000tampered';
    await expectLater(
      http.runWithClient(
        () => CloudJoin.join(
          repoB,
          backendUrl: invite.backendUrl,
          token: invite.token,
          workspaceId: invite.workspaceId,
          cloudCode: invite.cloudCode,
        ),
        cloud.client,
      ),
      throwsA(isA<CloudJoinException>()),
    );
    snapRec['checksum'] = originalChecksum;

    // الآن انضمام سليم بالبصمة الصحيحة
    await http.runWithClient(
      () => CloudJoin.join(
        repoB,
        backendUrl: invite.backendUrl,
        token: invite.token,
        workspaceId: invite.workspaceId,
        cloudCode: invite.cloudCode,
      ),
      cloud.client,
    );

    expect(await repoB.workspaceMode(), 'member');
    expect(await repoB.isWorkspaceOwner(), isFalse,
        reason: 'العضو لا يترقى لمالك بسبب البريد المحلي');

    final cursorRows = await dbB.query(
      'sync_meta',
      where: 'key = ?',
      whereArgs: ['last_synced_cursor:${invite.workspaceId}'],
    );
    expect(cursorRows.single['value'], '${cloud.mockServerTimeMs}',
        reason: 'المؤشر يُضبط على serverWatermarkMs بدقة بدون إرجاع 60 ثانية');
    final pluRows = await dbB.query(
      'sync_meta',
      where: 'key = ?',
      whereArgs: ['last_plu:${invite.workspaceId}'],
    );
    expect(pluRows.single['value'], '42');
  });

  test(
      'SOVEREIGN-01: حارس السيادة يعزل تعديلات العضو على المستخدمين والصلاحيات وهوية المنشأة',
      () async {
    final ownerId = repoA.requireDeviceId;
    final ws = repoA.requireWorkspaceId;
    await repoA.setSetting('managerName', 'المدير الأصلي للمنشأة');

    final memberOpUser = SyncOperation(
      id: 'op-member-user-hijack',
      deviceId: 'DEV-MEMBER-ROGUE',
      workspaceId: ws,
      userId: 2,
      entityType: EntityKind.user,
      entityId: '1',
      opType: OpKind.update,
      version: 1,
      parentOpId: '',
      payload: {'id': 1, 'name': 'عضو منتحل', 'role': 'admin'},
      deviceTime: DateTime.now().toIso8601String(),
      timestamp: DateTime.now().toIso8601String(),
    );
    final memberOpSetting = SyncOperation(
      id: 'op-member-brand-hijack',
      deviceId: 'DEV-MEMBER-ROGUE',
      workspaceId: ws,
      userId: 2,
      entityType: EntityKind.setting,
      entityId: 'managerName',
      opType: OpKind.settings,
      version: 1,
      parentOpId: '',
      payload: {'key': 'managerName', 'value': 'اسم مدير مخترق'},
      deviceTime: DateTime.now().toIso8601String(),
      timestamp: DateTime.now().toIso8601String(),
    );

    final ok1 = await dbA.transaction((txn) =>
        repoA.applyRemoteOperation(txn, memberOpUser, ConflictResolver()));
    final ok2 = await dbA.transaction((txn) =>
        repoA.applyRemoteOperation(txn, memberOpSetting, ConflictResolver()));

    expect(ok1, isFalse);
    expect(ok2, isFalse);
    expect((await repoA.settings())['managerName'], 'المدير الأصلي للمنشأة');

    final pendingQ = await SyncQuarantineStore.pendingOps(
      dbA,
      workspaceId: ws,
      reason: SyncQuarantineStore.kReasonSovereignViolation,
    );
    expect(pendingQ, hasLength(2));

    // عملية من المالك الحقيقي تُقبل
    final ownerSettingOp = SyncOperation(
      id: 'op-owner-brand-valid',
      deviceId: ownerId,
      workspaceId: ws,
      userId: 1,
      entityType: EntityKind.setting,
      entityId: 'managerName',
      opType: OpKind.settings,
      version: 2,
      parentOpId: '',
      payload: {'key': 'managerName', 'value': 'المدير العام المعتمد'},
      deviceTime: DateTime.now().toIso8601String(),
      timestamp: DateTime.now().toIso8601String(),
    );
    final okOwner = await dbA.transaction((txn) =>
        repoA.applyRemoteOperation(txn, ownerSettingOp, ConflictResolver()));
    expect(okOwner, isTrue);
    expect((await repoA.settings())['managerName'], 'المدير العام المعتمد');
  });

  test(
      'ISOLATION-01: تطابق المعرف لدى العضو يطبق In-Place Upsert بدون ترقيم وهمي، وناقل السحابة يرفض ops مساحتها default',
      () async {
    await repoB.bindWorkspaceId('WS-ISOLATED-1');
    await dbB.insert(
      'sync_meta',
      {'key': 'workspaceMode', 'value': 'member'},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await dbB.insert(
      'devices',
      {
        'id': repoB.requireDeviceId,
        'workspace_id': 'WS-ISOLATED-1',
        'name': 'عضو 1',
        'is_paired': 1,
        'is_owner': 0,
        'revoked_at': '',
        'expelled_at': '',
        'created_at': now.toIso8601String(),
        'updated_at': now.toIso8601String(),
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    // صنف محلي بمعرف 10 لدى العضو بطابع أقدم
    final olderIso = now.subtract(const Duration(minutes: 5)).toIso8601String();
    final newerIso = now.toIso8601String();
    await dbB.insert('items', {
      'id': 10,
      'workspace_id': 'WS-ISOLATED-1',
      'name': 'صنف عضو محلي',
      'plu': 10,
      'sku': '900010',
      'created_at': olderIso,
      'updated_at': olderIso,
    });
    await dbB.insert('operations', {
      'id': 'local-item-10-old',
      'device_id': repoB.requireDeviceId,
      'workspace_id': 'WS-ISOLATED-1',
      'entity_type': 'item',
      'entity_id': '10',
      'op_type': 'create',
      'payload': '{"id":10,"name":"صنف عضو محلي"}',
      'version': 1,
      'parent_op_id': '',
      'device_time': olderIso,
      'timestamp': olderIso,
      'synced': 0,
      'is_synced': 0,
    });

    final cloudItem10 = SyncOperation(
      id: 'remote-owner-item-10',
      deviceId: 'DEV-OWNER',
      workspaceId: 'WS-ISOLATED-1',
      userId: 1,
      entityType: EntityKind.item,
      entityId: '10',
      opType: OpKind.create,
      version: 1,
      parentOpId: '',
      payload: {
        'id': 10,
        'workspace_id': 'WS-ISOLATED-1',
        'name': 'صنف المالك رقم 10',
        'plu': 10,
        'sku': '900010',
        'updated_at': newerIso,
      },
      deviceTime: newerIso,
      timestamp: newerIso,
    );

    final applied = await dbB.transaction((txn) =>
        repoB.applyRemoteOperation(txn, cloudItem10, ConflictResolver()));
    expect(applied, isTrue);
    final allItems = await dbB.query('items');
    expect(allItems, hasLength(1),
        reason: 'تطابق المعرف يعني نفس الصنف 100% — تحديث في مكانه بدون فصل أو ترقيم وهمي');
    expect(allItems.single['id'], 10);
    expect(allItems.single['name'], 'صنف المالك رقم 10');

    // التحقق من رفض ناقل السحابة لأي عملية قادمة بمساحة default عندما المساحة الحقيقية معيّنة
    final cloud = _AtomicMockCloud();
    cloud.store['/workspaces/WS-ISOLATED-1/operations/OP-LEAK-DEFAULT.json'] = {
      'id': 'OP-LEAK-DEFAULT',
      'device_id': 'DEV-FOREIGN',
      'workspace_id': 'default',
      'entity_type': 'account',
      'entity_id': '505',
      'op_type': 'create',
      'version': 1,
      'parent_op_id': '',
      'payload': {'id': 505, 'name': 'تسريب مساحات'},
      'device_time': now.toIso8601String(),
      'timestamp': now.toIso8601String(),
      'server_time': 1765000200000,
    };
    final transport = CloudFirebaseTransport(
      repo: repoB,
      dbProvider: () async => dbB,
      backendUrl: url,
      workspaceId: 'WS-ISOLATED-1',
    );
    final pulledCount = await http.runWithClient(
      () => transport.pull(resolver: ConflictResolver()),
      cloud.client,
    );
    expect(pulledCount, 0);
    expect(
        await dbB.query('accounts', where: 'id = ?', whereArgs: [505]), isEmpty);
  });

  test(
      'RECOVERY-01: تعطيل أداة الاسترجاع الجماعي undoAutoMerges يمنع إحياء الأصناف المحذوفة ناعماً أو الإخلال بالأرصدة',
      () async {
    final ws = repoA.requireWorkspaceId;
    final nowIso = now.toIso8601String();

    await dbA.insert('items', {
      'id': 1,
      'workspace_id': ws,
      'name': 'شاي كبوس',
      'sell_price': 500,
      'quantity': 10.0,
      'is_deleted': 0,
      'is_active': 1,
      'deleted_at': '',
      'created_at': nowIso,
      'updated_at': nowIso,
    });
    await dbA.insert('items', {
      'id': 2,
      'workspace_id': ws,
      'name': 'سكر ناعم',
      'sell_price': 300,
      'quantity': 15.0,
      'is_deleted': 1,
      'is_active': 0,
      'deleted_at': nowIso,
      'created_at': nowIso,
      'updated_at': nowIso,
    });
    await dbA.insert('accounts', {
      'id': 50,
      'workspace_id': ws,
      'name': 'عميل بعد الانضمام',
      'kind': 'customer',
      'created_at': nowIso,
      'updated_at': nowIso,
    });
    await dbA.insert('transactions', {
      'id': 700,
      'workspace_id': ws,
      'account_id': 50,
      'type': 'sale',
      'amount': 500,
      'currency': 'YER',
      'date': nowIso,
      'created_at': nowIso,
      'updated_at': nowIso,
    });

    final preview = await CatalogRecoveryService.previewRecovery(repoA);
    expect(preview.hasRecoverableIssues, isFalse);

    await expectLater(
      () => CatalogRecoveryService.undoAutoMerges(repoA),
      throwsA(isA<UnsupportedError>()),
    );

    // الصنف النشط #1 والصنف المحذوف ناعماً #2 والفاتورة #700 بقيت دون أي تعديل أعمى
    final item1 = (await dbA.query('items', where: 'id = 1')).single;
    expect((item1['quantity'] as num).toDouble(), 10.0);

    final item2 = (await dbA.query('items', where: 'id = 2')).single;
    expect(item2['is_deleted'], 1);
    expect('${item2['deleted_at'] ?? ''}', isNotEmpty);

    expect(await dbA.query('transactions', where: 'id = 700'), hasLength(1));
  });

  test(
      'RECOVERY-02: الاسترجاع الجراحي لكتالوج الأصناف من نسخة .nexora يعيد المفقود ويحفظ الفواتير والكميات الحية',
      () async {
    final secId = await repoA.saveSection(Section(
      name: 'مشروبات',
      createdAt: now,
      updatedAt: now,
    ));
    final catId = await repoA.saveItemCategory(ItemCategory(
      name: 'غازيات',
      sectionId: secId,
      createdAt: now,
      updatedAt: now,
    ));
    final keepItemId = await repoA.saveItem(Item(
      name: 'بيبسي',
      categoryId: catId,
      sectionId: secId,
      sellPrice: 250,
      quantity: 20,
      createdAt: now,
      updatedAt: now,
    ));
    final lostItemId = await repoA.saveItem(Item(
      name: 'ميرندا',
      categoryId: catId,
      sectionId: secId,
      sellPrice: 250,
      quantity: 12,
      createdAt: now,
      updatedAt: now,
    ));

    // أخذ نسخة .nexora سليمة قبل الضرر
    final backupFile = File('${tmp.path}/before_join.nexora');
    await BackupEngine.createNexoraPackage(repoA, targetFile: backupFile);

    // محاكاة ضرر بعد انضمام عضو: حذف ميرندا نهائياً، تعديل رصيد بيبسي بفاتورة لاحقة (بيع 5)
    await AppDatabase.runWithStockMoveResetAllowed(dbA, () async {
      await dbA.delete('items', where: 'id = ?', whereArgs: [lostItemId]);
    });
    await dbA.update(
      'items',
      {'quantity': 15.0},
      where: 'id = ?',
      whereArgs: [keepItemId],
    );
    await dbA.insert('accounts', {
      'id': 91,
      'workspace_id': repoA.requireWorkspaceId,
      'name': 'زبون الفاتورة اللاحقة',
      'kind': 'customer',
      'created_at': now.toIso8601String(),
      'updated_at': now.toIso8601String(),
    });
    await dbA.insert('transactions', {
      'id': 910,
      'workspace_id': repoA.requireWorkspaceId,
      'account_id': 91,
      'type': 'sale',
      'amount': 1250,
      'currency': 'YER',
      'date': now.toIso8601String(),
      'created_at': now.toIso8601String(),
      'updated_at': now.toIso8601String(),
    });

    final result = await CatalogRecoveryService.restoreCatalogFromBackup(
      repoA,
      backupFile,
    );
    expect(result.restoredItems, 2);
    expect(result.restoredCategories, 1);
    expect(result.restoredSections, 1);

    // الصنف المفقود عاد
    final lostAfter =
        await dbA.query('items', where: 'id = ?', whereArgs: [lostItemId]);
    expect(lostAfter, hasLength(1));
    expect(lostAfter.single['name'], 'ميرندا');
    expect((lostAfter.single['quantity'] as num).toDouble(), 12.0);

    // الصنف القائم احتفظ برصيده الحي بعد الفاتورة اللاحقة (15 وليس 20)
    final keepAfter =
        await dbA.query('items', where: 'id = ?', whereArgs: [keepItemId]);
    expect((keepAfter.single['quantity'] as num).toDouble(), 15.0);

    // الفاتورة اللاحقة لم تُمس
    expect(await dbA.query('transactions', where: 'id = 910'), hasLength(1));
  });

  test(
      'BARRIER-01: SnapshotApply يحفظ جدول operations ويثبت atomic_sync_barrier لمنع إعادة تشغيل التاريخ وتضاعف المخزون ورأس المال حتى مع resetCursor: true',
      () async {
    const ws = 'WS-PY4WHH9S';
    const barrierMs = 1765000500000;
    await repoB.bindWorkspaceId(ws);

    // عملية مسجلة مسبقاً في جدول operations — يُحظر مسحها أثناء تطبيق اللقطة
    await dbB.insert('operations', {
      'id': 'pre-snap-op-1',
      'device_id': repoB.requireDeviceId,
      'workspace_id': ws,
      'entity_type': 'account',
      'entity_id': '10',
      'op_type': 'create',
      'payload': '{"id":10,"name":"عميل سابق"}',
      'version': 1,
      'parent_op_id': '',
      'device_time': now.toIso8601String(),
      'timestamp': now.toIso8601String(),
      'synced': 0,
      'is_synced': 0,
    });

    final snap = <String, Object?>{
      'workspaces': [
        {'id': ws, 'name': 'مركز عثمان الوصابي'}
      ],
      'items': [
        {
          'id': 7,
          'workspace_id': ws,
          'name': 'صنف نظيف بعد اللقطة',
          'buy_price': 1000.0,
          'sell_price': 1500.0,
          'quantity': 10.0,
          'created_at': now.toIso8601String(),
          'updated_at': now.toIso8601String(),
        }
      ],
      'accounts': [
        {
          'id': 1,
          'workspace_id': ws,
          'name': 'الصندوق الرئيسي',
          'kind': 'cash',
          'created_at': now.toIso8601String(),
          'updated_at': now.toIso8601String(),
        }
      ],
    };

    await SnapshotApply.applySnapshot(
      () async => dbB,
      repoB.requireDeviceId,
      snap,
      serverWatermarkMs: barrierMs,
    );

    // 1) التحقق من بقاء سجل operations مع وسمه كمُزامن وعدم حذفه
    final keptOps =
        await dbB.query('operations', where: 'id = ?', whereArgs: ['pre-snap-op-1']);
    expect(keptOps, hasLength(1));
    expect(keptOps.single['synced'], 1);

    // 2) التحقق من حفظ حاجز المزامنة الذري الصارم
    final barrierRow = (await dbB.query(
      'sync_meta',
      where: 'key = ?',
      whereArgs: ['atomic_sync_barrier:$ws'],
    ))
        .single;
    expect(barrierRow['value'], '$barrierMs');

    // 3) التحقق من أن السحب (حتى مع resetCursor: true و forceFullSync: true)
    // لا يسحب ولا يعيد تطبيق العمليات التاريخية الواقعة <= barrierMs، بينما يطبّق الأحدث فقط!
    final cloud = _AtomicMockCloud();
    cloud.store['/workspaces/$ws/operations/OP-HISTORICAL-OLD.json'] = {
      'id': 'OP-HISTORICAL-OLD',
      'device_id': 'DEV-HOST',
      'workspace_id': ws,
      'entity_type': 'stockMove',
      'entity_id': '801',
      'op_type': 'create',
      'version': 1,
      'parent_op_id': '',
      'payload': {
        'id': 801,
        'item_id': 7,
        'kind': 'purchase',
        'quantity': 20.0,
        'unit_price': 1000.0,
        'date': now.toIso8601String(),
      },
      'device_time': now.toIso8601String(),
      'timestamp': now.toIso8601String(),
      'server_time': barrierMs - 10000,
    };
    cloud.store['/workspaces/$ws/operations/OP-POST-BARRIER-NEW.json'] = {
      'id': 'OP-POST-BARRIER-NEW',
      'device_id': 'DEV-HOST',
      'workspace_id': ws,
      'entity_type': 'stockMove',
      'entity_id': '802',
      'op_type': 'create',
      'version': 1,
      'parent_op_id': '',
      'payload': {
        'id': 802,
        'item_id': 7,
        'kind': 'purchase',
        'quantity': 5.0,
        'unit_price': 1000.0,
        'date': now.toIso8601String(),
      },
      'device_time': now.toIso8601String(),
      'timestamp': now.toIso8601String(),
      'server_time': barrierMs + 5000,
    };

    final transport = CloudFirebaseTransport(
      repo: repoB,
      dbProvider: () async => dbB,
      backendUrl: url,
      workspaceId: ws,
    );
    final pulledCount = await http.runWithClient(
      () => transport.pull(
        resolver: ConflictResolver(),
        forceFullSync: true,
        resetCursor: true,
      ),
      cloud.client,
    );

    expect(pulledCount, 1);
    expect(await dbB.query('stock_moves', where: 'id = 801'), isEmpty);
    expect(await dbB.query('stock_moves', where: 'id = 802'), hasLength(1));

    // الكمية النهائية = 10 (اللقطة النظيفة) + 5 (الحركة الشرعية اللاحقة فقط) = 15 (وليس 35!)
    final item7 = (await dbB.query('items', where: 'id = 7')).single;
    expect((item7['quantity'] as num).toDouble(), 15.0);
  });

  test(
      'BARRIER-02: عزل operations السابقة للقطة (is_pre_snapshot) يمنع تلوث reconcileInventoryQuantities وحجب التحديثات مع بقاء عدم التكرار',
      () async {
    const ws = 'WS-PRE-SNAP-ISO';
    await repoB.bindWorkspaceId(ws);
    final oldTs = now.subtract(const Duration(days: 2)).toIso8601String();

    // عمليات سابقة للانضمام/الانفصال (إحداها متزامنة والأخرى معلقة) لصنف يحمل نفس المعرّف 7
    // بكمية قديمة (99) وإصدار مرتفع (5) — لا يجوز أن تطغى على لقطة المنشأة بعد الانضمام.
    await dbB.insert('operations', {
      'id': 'pre-snap-item-7-create',
      'device_id': repoB.requireDeviceId,
      'workspace_id': ws,
      'entity_type': 'item',
      'entity_id': '7',
      'op_type': 'create',
      'payload': '{"id":7,"name":"صنف قديم قبل الانفصال","quantity":99.0}',
      'version': 1,
      'parent_op_id': '',
      'device_time': oldTs,
      'timestamp': oldTs,
      'synced': 1,
      'is_synced': 1,
    });
    await dbB.insert('operations', {
      'id': 'pre-snap-item-7-upd',
      'device_id': repoB.requireDeviceId,
      'workspace_id': ws,
      'entity_type': 'item',
      'entity_id': '7',
      'op_type': 'update',
      'payload': '{"id":7,"name":"صنف قديم معدل","quantity":88.0}',
      'version': 5,
      'parent_op_id': '',
      'device_time': oldTs,
      'timestamp': oldTs,
      'synced': 0,
      'is_synced': 0,
    });

    final snap = <String, Object?>{
      'workspaces': [
        {'id': ws, 'name': 'متجر البداية النظيفة'}
      ],
      'items': [
        {
          'id': 7,
          'workspace_id': ws,
          'name': 'سماعة الملك',
          'buy_price': 1000.0,
          'sell_price': 1500.0,
          'quantity': 10.0,
          'created_at': now.toIso8601String(),
          'updated_at': now.toIso8601String(),
        }
      ],
      'stock_moves': [
        {
          'id': 501,
          'workspace_id': ws,
          'item_id': 7,
          'kind': 'sale',
          'quantity': 2.0,
          'unit_price': 1500.0,
          'date': now.toIso8601String(),
          'created_at': now.toIso8601String(),
        }
      ],
    };

    await SnapshotApply.applySnapshot(
      () async => dbB,
      repoB.requireDeviceId,
      snap,
      serverWatermarkMs: 1765000500000,
    );

    // 1) كلا السجلين بقي محفوظاً وموسوماً كـ synced=1 و is_pre_snapshot=1 (بما فيها السجل السابق synced=1)
    final preOps = await dbB.query('operations', orderBy: 'version ASC');
    expect(preOps, hasLength(2));
    for (final r in preOps) {
      expect(r['synced'], 1);
      expect(r['is_synced'], 1);
      expect(r['is_pre_snapshot'], 1);
    }

    // 2) مصالحة المخزون تتجاهل عمليات ما قبل اللقطة ولا تعيد الكمية من 10 إلى 99 أو 88 أو 97
    final fixed = await ApplyRemoteOp.reconcileInventoryQuantities(dbB);
    expect(fixed, 0);
    final itemAfterReconcile =
        (await dbB.query('items', where: 'id = 7')).single;
    expect((itemAfterReconcile['quantity'] as num).toDouble(), 10.0);

    // 3) عملية مكررة بنفس معرف ما قبل اللقطة لا تزال مرفوضة بفضل Idempotency
    final replayOldOk = await dbB.transaction((txn) => repoB.applyRemoteOperation(
          txn,
          SyncOperation(
            id: 'pre-snap-item-7-create',
            deviceId: 'DEV-HOST',
            workspaceId: ws,
            userId: 1,
            entityType: EntityKind.item,
            entityId: '7',
            opType: OpKind.create,
            version: 1,
            parentOpId: '',
            payload: {'id': 7, 'name': 'إعادة مرفوضة', 'quantity': 99.0},
            deviceTime: oldTs,
            timestamp: oldTs,
          ),
          ConflictResolver(),
        ));
    expect(replayOldOk, isFalse);

    // 4) تحديث شرعي لاحق بعد اللقطة بإصدار أقل (version: 1) لا يُحجب بإصدار ما قبل اللقطة (version: 5)
    final postSnapTs = now.add(const Duration(minutes: 5)).toIso8601String();
    final postSnapOk = await dbB.transaction((txn) => repoB.applyRemoteOperation(
          txn,
          SyncOperation(
            id: 'post-snap-item-7-upd',
            deviceId: 'DEV-HOST',
            workspaceId: ws,
            userId: 1,
            entityType: EntityKind.item,
            entityId: '7',
            opType: OpKind.update,
            version: 1,
            parentOpId: '',
            payload: {
              'id': 7,
              'workspace_id': ws,
              'name': 'سماعة الملك — محدثة',
              'quantity': 12.0,
              'updated_at': postSnapTs,
            },
            deviceTime: postSnapTs,
            timestamp: postSnapTs,
          ),
          ConflictResolver(),
        ));
    expect(postSnapOk, isTrue);
    final itemAfterUpdate = (await dbB.query('items', where: 'id = 7')).single;
    expect(itemAfterUpdate['name'], 'سماعة الملك — محدثة');
    expect((itemAfterUpdate['quantity'] as num).toDouble(), 12.0);
  });

  test(
      'GUARD-01: CatalogSyncGuard.healStubEntities لا يعدّل كتالوج أو كميات جهاز المالك أو المستقل نهائياً',
      () async {
    const ws = 'WS-GUARD-OWNER';
    await repoA.bindWorkspaceId(ws);
    await dbA.insert(
      'sync_meta',
      {'key': 'workspaceMode', 'value': 'host'},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await dbA.update(
      'devices',
      {'is_owner': 1},
      where: 'id = ?',
      whereArgs: [repoA.requireDeviceId],
    );
    await dbA.insert('items', {
      'id': 10,
      'workspace_id': ws,
      'name': 'صنف المدير الأصلي',
      'buy_price': 100.0,
      'sell_price': 150.0,
      'quantity': 25.0,
      'created_at': now.toIso8601String(),
      'updated_at': now.toIso8601String(),
    });

    final staleData = <String, Object?>{
      'workspaces': [
        {'id': ws, 'name': 'منشأة المالك'}
      ],
      'items': [
        {
          'id': 10,
          'workspace_id': ws,
          'name': 'صنف قديم ملوث',
          'buy_price': 100.0,
          'sell_price': 150.0,
          'quantity': 999.0,
          'created_at': now.subtract(const Duration(days: 5)).toIso8601String(),
          'updated_at': now.add(const Duration(days: 5)).toIso8601String(),
        },
        {
          'id': 99,
          'workspace_id': ws,
          'name': 'صنف محذوف لدى المالك',
          'buy_price': 10.0,
          'sell_price': 20.0,
          'quantity': 5.0,
          'created_at': now.toIso8601String(),
          'updated_at': now.toIso8601String(),
        },
      ],
    };

    final cloud = _AtomicMockCloud();
    cloud.store['/workspaces/$ws/snapshot.json'] = {
      'serverWatermarkMs': 1765000900000,
      'checksum': SnapshotApply.computeSnapshotChecksum(staleData),
      'counts': SnapshotApply.computeTableCounts(staleData),
      'data': staleData,
    };

    final healed = await http.runWithClient(
      () => CatalogSyncGuard.healStubEntities(
        repo: repoA,
        backendUrl: url,
        workspaceId: ws,
        forceCatalogCheck: true,
      ),
      cloud.client,
    );

    expect(healed, 0);
    final item10 = (await dbA.query('items', where: 'id = 10')).single;
    expect(item10['name'], 'صنف المدير الأصلي');
    expect((item10['quantity'] as num).toDouble(), 25.0);
    expect(await dbA.query('items', where: 'id = 99'), isEmpty);
  });

  test(
      'GUARD-02: healStubEntities يختار اللقطة الأحدث، يرفض البصمة المزوّرة، ويحمي التعديلات المعلقة والأحدث والكمية الحية والمحذوفات',
      () async {
    const ws = 'WS-GUARD-MEM';
    await repoB.bindWorkspaceId(ws);
    await dbB.insert(
      'sync_meta',
      {'key': 'workspaceMode', 'value': 'member'},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await dbB.update(
      'devices',
      {'is_owner': 0},
      where: 'id = ?',
      whereArgs: [repoB.requireDeviceId],
    );
    const barrierMs = 1765000100000;
    await dbB.insert(
      'sync_meta',
      {'key': 'atomic_sync_barrier:$ws', 'value': '$barrierMs'},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );

    final olderIso = now.subtract(const Duration(hours: 2)).toIso8601String();
    final snapIso = now.toIso8601String();
    final newerIso = now.add(const Duration(hours: 2)).toIso8601String();

    await dbB.insert('accounts', {
      'id': 1,
      'workspace_id': ws,
      'name': 'الصندوق الرئيسي',
      'kind': 'cash',
      'created_at': snapIso,
      'updated_at': snapIso,
    });
    await dbB.insert('accounts', {
      'id': 2,
      'workspace_id': ws,
      'name': 'عميل آجل',
      'kind': 'customer',
      'created_at': snapIso,
      'updated_at': snapIso,
    });
    // صنف 11: اسم قديم متأخر زمنياً وكمية حية = 3 -> يُرمّم اسمه مع الحفاظ على quantity = 3
    await dbB.insert('items', {
      'id': 11,
      'workspace_id': ws,
      'name': 'اسم قديم',
      'sku': 'OLD-11',
      'buy_price': 100.0,
      'sell_price': 150.0,
      'quantity': 3.0,
      'created_at': olderIso,
      'updated_at': olderIso,
    });
    // صنف 12: تعديل محلي أحدث من اللقطة -> لا يُطمس
    await dbB.insert('items', {
      'id': 12,
      'workspace_id': ws,
      'name': 'صنف معدل محلياً',
      'sku': 'NEW-12',
      'buy_price': 100.0,
      'sell_price': 150.0,
      'quantity': 8.0,
      'created_at': snapIso,
      'updated_at': newerIso,
    });
    // صنف 13: له عملية محلية معلقة في sync_queue -> لا يُمس
    await dbB.insert('items', {
      'id': 13,
      'workspace_id': ws,
      'name': 'تعديل محلي معلق',
      'sku': 'PEND-13',
      'buy_price': 100.0,
      'sell_price': 150.0,
      'quantity': 6.0,
      'created_at': olderIso,
      'updated_at': olderIso,
    });
    await dbB.insert('operations', {
      'id': 'pending-item-13',
      'device_id': repoB.requireDeviceId,
      'workspace_id': ws,
      'entity_type': 'item',
      'entity_id': '13',
      'op_type': 'update',
      'payload': '{"id":13,"name":"تعديل محلي معلق"}',
      'version': 1,
      'parent_op_id': '',
      'device_time': snapIso,
      'timestamp': snapIso,
      'synced': 0,
      'is_synced': 0,
    });
    await dbB.insert('sync_queue', {
      'operation_id': 'pending-item-13',
      'status': 'pending',
      'created_at': snapIso,
      'updated_at': snapIso,
    });
    // عملية فاتورة معلقة غير مرتبطة بالأصناف: يجب ألا تعيق ترميم الصنف 11
    await dbB.insert('operations', {
      'id': 'pending-tx-900',
      'device_id': repoB.requireDeviceId,
      'workspace_id': ws,
      'entity_type': 'tx',
      'entity_id': '900',
      'op_type': 'create',
      'payload': '{"id":900}',
      'version': 1,
      'parent_op_id': '',
      'device_time': snapIso,
      'timestamp': snapIso,
      'synced': 0,
      'is_synced': 0,
    });
    await dbB.insert('sync_queue', {
      'operation_id': 'pending-tx-900',
      'status': 'pending',
      'created_at': snapIso,
      'updated_at': snapIso,
    });
    // حذف صنف 14 وحركة مخزون 850 بعد اللقطة -> يُحظر إحياؤهما
    await dbB.insert('operations', {
      'id': 'del-item-14',
      'device_id': repoB.requireDeviceId,
      'workspace_id': ws,
      'entity_type': 'item',
      'entity_id': '14',
      'op_type': 'delete',
      'payload': '{"id":14}',
      'version': 1,
      'parent_op_id': '',
      'device_time': newerIso,
      'timestamp': newerIso,
      'server_time': 1765000400000,
      'synced': 1,
      'is_synced': 1,
      'is_pre_snapshot': 0,
    });
    await dbB.insert('operations', {
      'id': 'del-sm-850',
      'device_id': repoB.requireDeviceId,
      'workspace_id': ws,
      'entity_type': 'stockMove',
      'entity_id': '850',
      'op_type': 'delete',
      'payload': '{"id":850}',
      'version': 1,
      'parent_op_id': '',
      'device_time': newerIso,
      'timestamp': newerIso,
      'server_time': 1765000400000,
      'synced': 1,
      'is_synced': 1,
      'is_pre_snapshot': 0,
    });

    final staleJoinData = <String, Object?>{
      'items': [
        {
          'id': 11,
          'workspace_id': ws,
          'name': 'من لقطة انضمام أقدم',
          'sku': 'JOIN-OLD',
          'buy_price': 100.0,
          'sell_price': 150.0,
          'quantity': 90.0,
          'created_at': olderIso,
          'updated_at': snapIso,
        },
      ],
    };
    final freshSnapData = <String, Object?>{
      'items': [
        {
          'id': 11,
          'workspace_id': ws,
          'name': 'سماعة الملك المحدثة',
          'sku': 'KING-11',
          'buy_price': 100.0,
          'sell_price': 150.0,
          'quantity': 50.0,
          'created_at': olderIso,
          'updated_at': snapIso,
        },
        {
          'id': 12,
          'workspace_id': ws,
          'name': 'اسم قديم من السحابة',
          'sku': 'OLD-12',
          'buy_price': 100.0,
          'sell_price': 150.0,
          'quantity': 70.0,
          'created_at': olderIso,
          'updated_at': snapIso,
        },
        {
          'id': 13,
          'workspace_id': ws,
          'name': 'تجاوز معلق مرفوض',
          'sku': 'BAD-13',
          'buy_price': 100.0,
          'sell_price': 150.0,
          'quantity': 77.0,
          'created_at': olderIso,
          'updated_at': snapIso,
        },
        {
          'id': 14,
          'workspace_id': ws,
          'name': 'صنف محذوف لا يعود',
          'sku': 'DEL-14',
          'buy_price': 10.0,
          'sell_price': 20.0,
          'quantity': 5.0,
          'created_at': olderIso,
          'updated_at': snapIso,
        },
        {
          'id': 15,
          'workspace_id': ws,
          'name': 'صنف مفقود شرعي',
          'sku': 'ADD-15',
          'buy_price': 200.0,
          'sell_price': 250.0,
          'quantity': 4.0,
          'created_at': snapIso,
          'updated_at': snapIso,
        },
      ],
      'stock_moves': [
        {
          'id': 850,
          'workspace_id': ws,
          'item_id': 11,
          'kind': 'sale',
          'quantity': 2.0,
          'unit_price': 150.0,
          'date': snapIso,
          'created_at': snapIso,
        },
      ],
    };

    final cloud = _AtomicMockCloud();
    cloud.store['/workspaces/$ws/joinSnapshot.json'] = {
      'serverWatermarkMs': 1765000200000,
      'checksum': SnapshotApply.computeSnapshotChecksum(staleJoinData),
      'counts': SnapshotApply.computeTableCounts(staleJoinData),
      'data': staleJoinData,
    };
    // 1) بصمة مزورة -> يرفض الترميم كلياً ولا يلمس القاعدة المحلية
    cloud.store['/workspaces/$ws/snapshot.json'] = {
      'serverWatermarkMs': 1765000300000,
      'checksum': 'deadbeef0000',
      'counts': SnapshotApply.computeTableCounts(freshSnapData),
      'data': freshSnapData,
    };
    final tamperedHealed = await http.runWithClient(
      () => CatalogSyncGuard.healStubEntities(
        repo: repoB,
        backendUrl: url,
        workspaceId: ws,
        forceCatalogCheck: true,
      ),
      cloud.client,
    );
    expect(tamperedHealed, 0);
    expect(await dbB.query('items', where: 'id = 15'), isEmpty);

    // 2) بصمة سليمة -> يختار snapshot.json الأحدث، يرمم 11 ويدرج 15، ويحمي 12 و13 و14 و850
    cloud.store['/workspaces/$ws/snapshot.json'] = {
      'serverWatermarkMs': 1765000300000,
      'checksum': SnapshotApply.computeSnapshotChecksum(freshSnapData),
      'counts': SnapshotApply.computeTableCounts(freshSnapData),
      'data': freshSnapData,
    };
    final healed = await http.runWithClient(
      () => CatalogSyncGuard.healStubEntities(
        repo: repoB,
        backendUrl: url,
        workspaceId: ws,
        forceCatalogCheck: true,
      ),
      cloud.client,
    );

    expect(healed, greaterThanOrEqualTo(2));
    final i11 = (await dbB.query('items', where: 'id = 11')).single;
    expect(i11['name'], 'سماعة الملك المحدثة');
    expect((i11['quantity'] as num).toDouble(), 3.0);

    final i12 = (await dbB.query('items', where: 'id = 12')).single;
    expect(i12['name'], 'صنف معدل محلياً');
    expect((i12['quantity'] as num).toDouble(), 8.0);

    final i13 = (await dbB.query('items', where: 'id = 13')).single;
    expect(i13['name'], 'تعديل محلي معلق');
    expect((i13['quantity'] as num).toDouble(), 6.0);

    expect(await dbB.query('items', where: 'id = 14'), isEmpty);
    expect(await dbB.query('items', where: 'id = 15'), hasLength(1));
    expect(await dbB.query('stock_moves', where: 'id = 850'), isEmpty);

    final healedTsRow = (await dbB.query(
      'sync_meta',
      where: 'key = ?',
      whereArgs: ['healedCompactedTs:$ws'],
    ))
        .single;
    expect(healedTsRow['value'], '1765000300000');
  });

  test(
      'GUARD-03: wipeLocalAndImportCloudSnapshot يختار اللقطة الأحدث بين snapshot.json و joinSnapshot.json ويثبّت healedCompactedTs',
      () async {
    const ws = 'WS-WIPE-FRESH';
    await repoB.bindWorkspaceId(ws);
    await repoB.setSetting('cloudBackendUrl', url);
    await dbB.insert(
      'sync_meta',
      {'key': 'workspaceMode', 'value': 'member'},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await dbB.update(
      'devices',
      {'is_owner': 0},
      where: 'id = ?',
      whereArgs: [repoB.requireDeviceId],
    );

    final oldJoin = <String, Object?>{
      'workspaces': [
        {'id': ws, 'name': 'منشأة محدثة'}
      ],
      'items': [
        {
          'id': 21,
          'workspace_id': ws,
          'name': 'صنف قديم',
          'buy_price': 100.0,
          'sell_price': 150.0,
          'quantity': 5.0,
          'created_at': now.toIso8601String(),
          'updated_at': now.toIso8601String(),
        },
      ],
    };
    final freshLive = <String, Object?>{
      'workspaces': [
        {'id': ws, 'name': 'منشأة محدثة'}
      ],
      'items': [
        {
          'id': 21,
          'workspace_id': ws,
          'name': 'صنف اللقطة الأحدث',
          'buy_price': 100.0,
          'sell_price': 150.0,
          'quantity': 18.0,
          'created_at': now.toIso8601String(),
          'updated_at': now.toIso8601String(),
        },
      ],
    };

    final cloud = _AtomicMockCloud();
    cloud.store['/workspaces/$ws/joinSnapshot.json'] = {
      'serverWatermarkMs': 1765000200000,
      'checksum': SnapshotApply.computeSnapshotChecksum(oldJoin),
      'counts': SnapshotApply.computeTableCounts(oldJoin),
      'data': oldJoin,
    };
    cloud.store['/workspaces/$ws/snapshot.json'] = {
      'serverWatermarkMs': 1765000500000,
      'checksum': SnapshotApply.computeSnapshotChecksum(freshLive),
      'counts': SnapshotApply.computeTableCounts(freshLive),
      'data': freshLive,
    };

    final ok = await http.runWithClient(
      () => repoB.wipeLocalAndImportCloudSnapshot(),
      cloud.client,
    );

    expect(ok, isTrue);
    final i21 = (await dbB.query('items', where: 'id = 21')).single;
    expect(i21['name'], 'صنف اللقطة الأحدث');
    expect((i21['quantity'] as num).toDouble(), 18.0);

    final barrierRow = (await dbB.query(
      'sync_meta',
      where: 'key = ?',
      whereArgs: ['atomic_sync_barrier:$ws'],
    ))
        .single;
    expect(barrierRow['value'], '1765000500000');

    final healedRow = (await dbB.query(
      'sync_meta',
      where: 'key = ?',
      whereArgs: ['healedCompactedTs:$ws'],
    ))
        .single;
    expect(healedRow['value'], '1765000500000');
  });

  test(
      'RECON-01: منع التصفير أو الخصم المزدوج (-3) عند تقليم السجل أو وجود جرد ما قبل اللقطة أو تعديل غير كمي',
      () async {
    // 1) سيناريو تقليم عمليات الإنشاء القديمة (barrierMs == 0):
    // وجود حركة بيع قديمة + عملية مرافقة (__from_stock_move) + تعديل اسم غير كمي (__qty_changed = 0)
    const wsOwner = 'WS-RECON-PRUNED';
    await repoA.bindWorkspaceId(wsOwner);
    final oldIso = now.subtract(const Duration(days: 20)).toIso8601String();
    final recentIso = now.toIso8601String();

    await dbA.insert('items', {
      'id': 301,
      'workspace_id': wsOwner,
      'name': 'سماعة الملك',
      'buy_price': 1000.0,
      'sell_price': 1500.0,
      'quantity': 1.0,
      'created_at': oldIso,
      'updated_at': recentIso,
    });
    for (var m = 1; m <= 4; m++) {
      await dbA.insert('stock_moves', {
        'id': 900 + m,
        'workspace_id': wsOwner,
        'item_id': 301,
        'kind': 'sale',
        'quantity': 1.0,
        'unit_price': 1500.0,
        'date': oldIso,
        'created_at': oldIso,
      });
    }
    // عملية مرافقة لحركة البيع الرابعة (q = 1, delta = -1 -> q - d = 2)
    // يجب ألا يُفترض أنها الرصيد الافتتاحي 2 ثم يُخصم منها 4 حركات لتصبح -2/-3!
    await dbA.insert('operations', {
      'id': 'op-companion-301',
      'device_id': repoA.requireDeviceId,
      'workspace_id': wsOwner,
      'entity_type': 'item',
      'entity_id': '301',
      'op_type': 'update',
      'payload':
          '{"id":301,"quantity":1.0,"__from_stock_move":904,"__stock_move_delta":-1.0}',
      'version': 4,
      'parent_op_id': '',
      'device_time': recentIso,
      'timestamp': recentIso,
      'synced': 1,
      'is_synced': 1,
    });
    // تعديل وصفي بدون تغيير الكمية يحمل كمية قديمة 10
    await dbA.insert('operations', {
      'id': 'op-meta-301',
      'device_id': repoA.requireDeviceId,
      'workspace_id': wsOwner,
      'entity_type': 'item',
      'entity_id': '301',
      'op_type': 'update',
      'payload': '{"id":301,"name":"سماعة الملك PRO","quantity":10.0,"__qty_changed":0}',
      'version': 5,
      'parent_op_id': '',
      'device_time': recentIso,
      'timestamp': recentIso,
      'synced': 1,
      'is_synced': 1,
    });

    final fixedA = await ApplyRemoteOp.reconcileInventoryQuantities(dbA);
    expect(fixedA, 0);
    final item301 = (await dbA.query('items', where: 'id = 301')).single;
    expect((item301['quantity'] as num).toDouble(), 1.0);

    // 2) سيناريو جهاز عضو منضم بلقطة ذرية تحتوي حركات وجرداً تاريخياً قبل الحاجز
    const wsMem = 'WS-RECON-BARRIER';
    const barrierMs = 1765000500000;
    final preSnapIso =
        DateTime.fromMillisecondsSinceEpoch(barrierMs - 60000).toIso8601String();
    final snap = <String, Object?>{
      'workspaces': [
        {'id': wsMem, 'name': 'متجر الحاجز'}
      ],
      'items': [
        {
          'id': 302,
          'workspace_id': wsMem,
          'name': 'سماعة الملك',
          'buy_price': 1000.0,
          'sell_price': 1500.0,
          'quantity': 1.0,
          'created_at': preSnapIso,
          'updated_at': preSnapIso,
        },
      ],
      'stock_moves': [
        {
          'id': 910,
          'workspace_id': wsMem,
          'item_id': 302,
          'kind': 'adjust',
          'quantity': 10.0,
          'unit_price': 0.0,
          'date': preSnapIso,
          'created_at': preSnapIso,
        },
        {
          'id': 911,
          'workspace_id': wsMem,
          'item_id': 302,
          'kind': 'sale',
          'quantity': 13.0,
          'unit_price': 1500.0,
          'date': preSnapIso,
          'created_at': preSnapIso,
        },
      ],
    };

    await repoB.bindWorkspaceId(wsMem);
    await SnapshotApply.applySnapshot(
      () async => dbB,
      repoB.requireDeviceId,
      snap,
      serverWatermarkMs: barrierMs,
    );

    final fixedB = await ApplyRemoteOp.reconcileInventoryQuantities(dbB);
    expect(fixedB, 0);
    final item302 = (await dbB.query('items', where: 'id = 302')).single;
    expect((item302['quantity'] as num).toDouble(), 1.0);
  });

  test(
      'RECON-02: السحب التلقائي pull() لا يعيد حساب الكميات صامتاً، مع بقاء الصيانة اليدوية تعمل بدقة',
      () async {
    const ws = 'WS-PULL-SAFE';
    await repoA.bindWorkspaceId(ws);
    final itemId = await repoA.saveItem(Item(
      name: 'صنف محمي عند السحب',
      buyPrice: 100,
      sellPrice: 150,
      quantity: 5.0,
      createdAt: now,
      updatedAt: now,
    ));

    // إدراج فاتورة قديمة بلا حركة مخزون؛ في السابق كان pull() يشغّل reconcileInventoryQuantities
    // ويعدّل الكمية تلقائياً لمجرد سحب أي عملية أخرى!
    final txIso = now.toIso8601String();
    await dbA.insert('transactions', {
      'id': 995501,
      'workspace_id': ws,
      'type': 'revenue',
      'amount': 300.0,
      'currency': 'YER',
      'status': 'done',
      'sync_state': 'synced',
      'reference': 'LEG-PULL-1',
      'date': txIso,
      'created_at': txIso,
      'updated_at': txIso,
    });
    await dbA.insert('transaction_items', {
      'tx_id': 995501,
      'workspace_id': ws,
      'item_id': itemId,
      'name': 'صنف محمي عند السحب',
      'unit': 'حبة',
      'quantity': 2.0,
      'unit_price': 150.0,
      'total': 300.0,
    });

    final cloud = _AtomicMockCloud();
    cloud.store['/workspaces/$ws/operations/OP-UNRELATED-ACC.json'] = {
      'id': 'OP-UNRELATED-ACC',
      'device_id': 'DEV-PEER',
      'workspace_id': ws,
      'entity_type': 'account',
      'entity_id': '701',
      'op_type': 'create',
      'version': 1,
      'parent_op_id': '',
      'payload': {
        'id': 701,
        'workspace_id': ws,
        'name': 'عميل سحابي عادي',
        'kind': 'customer',
        'created_at': txIso,
        'updated_at': txIso,
      },
      'device_time': txIso,
      'timestamp': txIso,
      'server_time': 1765000800000,
    };

    final transport = CloudFirebaseTransport(
      repo: repoA,
      dbProvider: () async => dbA,
      backendUrl: url,
      workspaceId: ws,
    );
    final pulled = await http.runWithClient(
      () => transport.pull(resolver: ConflictResolver(), forceFullSync: true),
      cloud.client,
    );
    expect(pulled, 1);

    // أثناء السحب العادي يجب ألا تتغير كمية الصنف تلقائياً
    final itemAfterPull =
        (await dbA.query('items', where: 'id = ?', whereArgs: [itemId])).single;
    expect((itemAfterPull['quantity'] as num).toDouble(), 5.0);

    // أما الصيانة اليدوية الصريحة فتظل تعمل بدقة وتصلح الرصيد إلى 3.0
    final fixedManual = await repoA.reconcileInventory(
      pushToCloud: false,
      managerApproved: true,
    );
    expect(fixedManual, 1);
    final itemAfterManual =
        (await dbA.query('items', where: 'id = ?', whereArgs: [itemId])).single;
    expect((itemAfterManual['quantity'] as num).toDouble(), 3.0);
  });
}
