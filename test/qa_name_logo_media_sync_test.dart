import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/media_paths.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/sync/apply_remote.dart';
import 'package:nexora_app/data/sync/cloud_join.dart';
import 'package:nexora_app/data/sync/conflict_resolver.dart';
import 'package:nexora_app/data/sync/firebase_auth_service.dart';
import 'package:nexora_app/data/sync/google_auth_service.dart';
import 'package:nexora_app/data/sync/operation.dart';
import 'package:nexora_app/data/sync/snapshot_apply.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  group('ثبات الاسم المعتمد ومنع ارتداد Munir qaid senan abdullah', () {
    late Directory tmp;
    late Database db;
    late Repo repo;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      tmp = await Directory.systemTemp.createTemp('nexora_name_fix_');
      MediaPaths.docsDirForTesting = tmp.path;
      db = await databaseFactory.openDatabase(
        '${tmp.path}/name.db',
        options: OpenDatabaseOptions(
          onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON'),
        ),
      );
      await AppDatabase.createSchema(db);
      AppDatabase.overrideForTest(db);
      repo = Repo(databaseProvider: () async => db);
      await repo.setSetting('sync.deviceId', 'DEV-OWNER-NAME-1');
      await repo.setSetting('account.email', 'owner@example.com');
      await repo.setSetting('email', 'owner@example.com');
      await repo.initSyncInfra();
    });

    tearDown(() async {
      MediaPaths.docsDirForTesting = null;
      if (db.isOpen) await db.close();
      await tmp.delete(recursive: true);
    });

    test('تعديل الاسم يحفظه في المستخدم والعضوية وسجل النشاط ولا يرتد من Google displayName',
        () async {
      await repo.renameSelfDevice('أحمد التاجر');

      // GoogleAuthService.persistUser و FirebaseAuthRest.saveSession بنفس البريد
      // لا يكتبان فوق الاسم المعتمد باسم Google القديم.
      final gAuth = GoogleAuthService(db);
      await gAuth.persistUser(
        GoogleUser(
          id: 'google-uid-1',
          email: 'owner@example.com',
          displayName: 'Munir qaid senan abdullah',
          signedInAt: DateTime.now(),
        ),
      );
      await FirebaseAuthRest.saveSession(
        repo,
        const FirebaseAccount(
          uid: 'firebase-uid-1',
          email: 'owner@example.com',
          displayName: 'Munir qaid senan abdullah',
        ),
      );

      final st = await repo.settings();
      expect(st['profile.owner_name'], 'أحمد التاجر');
      expect(st['account.name'], 'أحمد التاجر');
      expect(st['sync.deviceName'], 'أحمد التاجر');

      final me = await repo.currentUser();
      expect(me?.name, 'أحمد التاجر');

      final gRows = await db.query('google_auth', where: 'id = 1', limit: 1);
      expect(gRows.first['display_name'], 'أحمد التاجر');

      await repo.logActivity('تحديث رصيد', 'account', '1');
      final acts = await repo.recentActivity(limit: 5);
      expect(acts.first['user_name'], 'أحمد التاجر');
    });

    test('applyRemoteOperation يرفض عملية profile.owner_name أو user قديمة تعيد الاسم السابق',
        () async {
      await repo.renameSelfDevice('أحمد التاجر');

      final olderIso =
          DateTime.now().toUtc().subtract(const Duration(hours: 2)).toIso8601String();
      final olderMs =
          DateTime.now().millisecondsSinceEpoch - const Duration(hours: 2).inMilliseconds;
      final wsId = await repo.activeWorkspaceId();
      final me = await repo.currentUser();

      await db.transaction((txn) async {
        final staleSettingOp = SyncOperation(
          id: 'OP-STALE-OWNER-NAME',
          deviceId: 'DEV-PEER-2',
          workspaceId: wsId,
          userId: me?.id,
          entityType: EntityKind.setting,
          entityId: 'profile.owner_name',
          opType: OpKind.settings,
          version: 1,
          parentOpId: '',
          payload: const {
            'key': 'profile.owner_name',
            'value': 'Munir qaid senan abdullah',
          },
          deviceTime: olderIso,
          timestamp: olderIso,
          serverTime: '$olderMs',
        );
        await repo.applyRemoteOperation(txn, staleSettingOp, ConflictResolver());

        final staleUserOp = SyncOperation(
          id: 'OP-STALE-USER-NAME',
          deviceId: 'DEV-PEER-2',
          workspaceId: wsId,
          userId: me?.id,
          entityType: EntityKind.user,
          entityId: '${me?.id ?? 1}',
          opType: OpKind.update,
          version: 1,
          parentOpId: '',
          payload: {
            'id': me?.id ?? 1,
            'name': 'Munir qaid senan abdullah',
            'role': 'admin',
            'active': 1,
            'updated_at': olderIso,
          },
          deviceTime: olderIso,
          timestamp: olderIso,
          serverTime: '$olderMs',
        );
        await repo.applyRemoteOperation(txn, staleUserOp, ConflictResolver());
      });

      final st = await repo.settings();
      expect(st['profile.owner_name'], 'أحمد التاجر');
      expect(st['account.name'], 'أحمد التاجر');
      final afterUser = await repo.currentUser();
      expect(afterUser?.name, 'أحمد التاجر');
    });
  });

  group('شعار المنشأة ومزامنة صور الأصناف وصلاحيات المنشآت', () {
    late Directory tmp;
    late Database ownerDb;
    late Database memberDb;
    late Repo ownerRepo;
    late Repo memberRepo;

    const samplePngB64 =
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==';

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      tmp = await Directory.systemTemp.createTemp('nexora_media_ent_');
      MediaPaths.docsDirForTesting = tmp.path;

      ownerDb = await databaseFactory.openDatabase('${tmp.path}/owner.db');
      await AppDatabase.createSchema(ownerDb);
      ownerRepo = Repo(databaseProvider: () async => ownerDb);
      await ownerRepo.setSetting('sync.deviceId', 'DEV-HOST-1');
      await ownerRepo.setSetting('sync.workspaceId', 'WS-MEDIA-1');
      await ownerRepo.initSyncInfra();
      await ownerDb.insert(
        'sync_meta',
        {'key': 'workspaceMode', 'value': 'host'},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );

      memberDb = await databaseFactory.openDatabase('${tmp.path}/member.db');
      await AppDatabase.createSchema(memberDb);
      memberRepo = Repo(databaseProvider: () async => memberDb);
      await memberRepo.setSetting('sync.deviceId', 'DEV-MEMBER-1');
      await memberRepo.setSetting('sync.workspaceId', 'WS-MEDIA-1');
      await memberRepo.initSyncInfra();
    });

    tearDown(() async {
      MediaPaths.docsDirForTesting = null;
      if (ownerDb.isOpen) await ownerDb.close();
      if (memberDb.isOpen) await memberDb.close();
      await tmp.delete(recursive: true);
    });

    test('شعار المنشأة يتزامن ويُستعاد ويعاد إنشاء ملفه حتى مع تعطيل مزامنة صور الأصناف',
        () async {
      await ownerRepo.setSetting('allow_cloud_media_sync', '0');
      await ownerRepo.setSyncedSetting('org.icon.b64', samplePngB64);
      final localLogo = await ownerRepo.ensureOrgLogoFileMaterialized();
      expect(localLogo, startsWith('item_thumbs/org_icon_'));
      expect(MediaPaths.exists(localLogo), isTrue);

      // النسخ الاحتياطي عبر exportAll يُضمّن org.icon.b64 ويعيد إنشاء ملف الشعار عند importAll
      final exported = await ownerRepo.exportAll(withImages: false);
      final settingsList = exported['settings'] as List<dynamic>? ??
          ((exported['data'] as Map<String, Object?>)['settings']
              as List<dynamic>);
      expect(
        settingsList.any((r) => (r as Map)['key'] == 'org.icon.b64'),
        isTrue,
      );

      // محاكاة حذف الملف المحلي وإعادة الاستيراد
      await File(MediaPaths.toAbsolute(localLogo)).delete();
      expect(MediaPaths.exists(localLogo), isFalse);
      await ownerRepo.importAll(exported);
      final restoredSettings = await ownerRepo.settings();
      final restoredLogo = restoredSettings['logo'] ?? '';
      expect(restoredLogo, startsWith('item_thumbs/org_icon_'));
      expect(MediaPaths.exists(restoredLogo), isTrue);

      // لقطة السحابة تُضمّن org_icon_b64 وتمنع thumb_b64 للأصناف عند التعطيل
      final rawBytes = List<int>.generate(64, (i) => (i * 7) % 256);
      final rawFile = File('${tmp.path}/item_raw.png')
        ..writeAsBytesSync(rawBytes);
      final relItemImg = await MediaPaths.saveRawItemImage(rawFile.path);
      await ownerRepo.saveItem(
        Item(
          name: 'صنف محلي مقيد',
          sellPrice: 10,
          image: relItemImg,
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
        ),
      );

      final snap = await CloudJoin.buildWorkspaceSnapshot(
        ownerRepo,
        hostDeviceId: 'DEV-HOST-1',
        includeMediaThumbs: true,
      );
      expect(snap['allow_cloud_media_sync'], isFalse);
      final orgSettings = snap['orgSettings'] as Map<String, Object?>;
      expect(orgSettings['org_icon_b64'], samplePngB64);
      final snapItems = snap['items'] as List<dynamic>;
      expect((snapItems.first as Map)['thumb_b64'], isNull);

      await memberRepo.setSetting('allow_cloud_media_sync', '0');
      await SnapshotApply.applySnapshot(
        () async => memberDb,
        'DEV-MEMBER-1',
        snap,
        mode: SnapshotApplyMode.memberJoin,
      );
      final mSettings = await memberRepo.settings();
      expect(mSettings['org.icon.b64'], samplePngB64);
      expect(MediaPaths.exists(mSettings['logo'] ?? ''), isTrue);

      // ومنع تزوير allow_cloud_media_sync عبر عملية إعدادات قادمة
      final nowIso = DateTime.now().toUtc().toIso8601String();
      await memberDb.transaction((txn) async {
        final spoofOp = SyncOperation(
          id: 'OP-SPOOF-MEDIA',
          deviceId: 'DEV-HOST-1',
          workspaceId: 'WS-MEDIA-1',
          userId: 1,
          entityType: EntityKind.setting,
          entityId: 'allow_cloud_media_sync',
          opType: OpKind.settings,
          version: 1,
          parentOpId: '',
          payload: const {'key': 'allow_cloud_media_sync', 'value': '1'},
          deviceTime: nowIso,
          timestamp: nowIso,
        );
        final applied =
            await memberRepo.applyRemoteOperation(txn, spoofOp, ConflictResolver());
        expect(applied, isFalse);
      });
    });

    test('المنشأة المفعّلة تنقل صور الأصناف بدون ضغط وبنفس البايتات عبر الأجهزة',
        () async {
      await ownerRepo.setSetting('allow_cloud_media_sync', '1');
      await memberRepo.setSetting('allow_cloud_media_sync', '1');

      final rawBytes = List<int>.generate(256, (i) => (i * 13 + 5) % 256);
      final srcFile = File('${tmp.path}/exact_photo.png')
        ..writeAsBytesSync(rawBytes);
      final relPath = await MediaPaths.saveRawItemImage(srcFile.path);
      final encodedRaw = await MediaPaths.encodeRawItemImageBase64(relPath);
      expect(base64Decode(encodedRaw), equals(rawBytes));

      final savedId = await ownerRepo.saveItem(
        Item(
          name: 'صنف بصورة أصلية',
          sellPrice: 25,
          image: relPath,
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
        ),
      );
      final opRows = await ownerDb.query(
        'operations',
        where: "entity_type = 'item' AND entity_id = ?",
        whereArgs: ['$savedId'],
        orderBy: 'rowid DESC',
        limit: 1,
      );
      expect(opRows, isNotEmpty);
      final payloadMap =
          jsonDecode('${opRows.first['payload']}') as Map<String, dynamic>;
      expect(payloadMap['thumb_b64'], encodedRaw);

      final itemOp = SyncOperation.fromMap(Map<String, Object?>.from(opRows.first));
      await memberDb.transaction((txn) async {
        final ok =
            await memberRepo.applyRemoteOperation(txn, itemOp, ConflictResolver());
        expect(ok, isTrue);
      });

      final memberItems = await memberDb.query(
        'items',
        where: 'id = ?',
        whereArgs: [savedId],
        limit: 1,
      );
      expect(memberItems, isNotEmpty);
      final memberImg = '${memberItems.first['image'] ?? ''}'.trim();
      expect(MediaPaths.exists(memberImg), isTrue);
      expect(
        File(MediaPaths.toAbsolute(memberImg)).readAsBytesSync(),
        equals(rawBytes),
      );

      // والمنشأة غير المفعّلة ترفض حفظ صورة صنف واردة عبر المزامنة
      await memberRepo.setSetting('allow_cloud_media_sync', '0');
      await memberDb.transaction((txn) async {
        final blockedOp = SyncOperation(
          id: 'OP-ITEM-IMG-BLOCKED',
          deviceId: 'DEV-HOST-1',
          workspaceId: 'WS-MEDIA-1',
          userId: 1,
          entityType: EntityKind.item,
          entityId: '99001',
          opType: OpKind.create,
          version: 1,
          parentOpId: '',
          payload: {
            'id': 99001,
            'name': 'صنف ممنوع وسائطه',
            'sell_price': 12.0,
            'quantity': 1.0,
            'thumb_b64': encodedRaw,
            'created_at': DateTime.now().toUtc().toIso8601String(),
            'updated_at': DateTime.now().toUtc().toIso8601String(),
          },
          deviceTime: DateTime.now().toUtc().toIso8601String(),
          timestamp: DateTime.now().toUtc().toIso8601String(),
        );
        await memberRepo.applyRemoteOperation(txn, blockedOp, ConflictResolver());
      });
      final blockedRow = await memberDb.query(
        'items',
        where: 'id = ?',
        whereArgs: [99001],
        limit: 1,
      );
      expect(blockedRow, isNotEmpty);
      expect('${blockedRow.first['image'] ?? ''}', isEmpty);
    });
  });
}
