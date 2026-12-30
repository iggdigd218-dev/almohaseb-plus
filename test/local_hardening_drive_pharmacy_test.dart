import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/workspace_mode.dart';
import 'package:nexora_app/data/backup_engine.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/sync/google_auth_service.dart';
import 'package:nexora_app/data/sync/subscription_guard.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  group('توحيد نوع الحساب المحلي والمزايا المحلية', () {
    test('isLocalStandaloneAccountType يقبل individual و local فقط', () {
      expect(isLocalStandaloneAccountType('individual'), isTrue);
      expect(isLocalStandaloneAccountType('local'), isTrue);
      expect(isLocalStandaloneAccountType(' LOCAL '), isTrue);
      expect(isLocalStandaloneAccountType('enterprise'), isFalse);
      expect(isLocalStandaloneAccountType(''), isFalse);
      expect(isLocalStandaloneAccountType(null), isFalse);
    });

    test('PlanFeatures.localStandalone يفتح المزايا المحلية ويبقي السحابة مغلقة', () {
      const f = PlanFeatures.localStandalone;
      expect(f.canUseCategories, isTrue);
      expect(f.canSendNotifications, isTrue);
      expect(f.canAdvancedSearch, isTrue);
      expect(f.advancedInvoicing, isTrue);
      expect(f.canCloudBackup, isTrue);
      expect(f.canRestoreData, isTrue);
      expect(f.cloudSync, isFalse);
      expect(f.multiDeviceSync, isFalse);
      expect(f.multiUser, isFalse);
    });
  });

  group('تشفير حزم .nexora (NXENC1)', () {
    test('round-trip والتوافق مع الملفات غير المشفّرة ورفض كلمة المرور الخاطئة', () {
      final plain = utf8.encode('nexora-backup-payload-test-1234567890');
      final encrypted = BackupEngine.encryptPackageBytes(plain, 'Pass#2026');

      expect(BackupEngine.isEncryptedPackageBytes(encrypted), isTrue);
      expect(BackupEngine.isEncryptedPackageBytes(plain), isFalse);

      final decrypted = BackupEngine.decryptPackageBytes(encrypted, 'Pass#2026');
      expect(decrypted, equals(plain));

      expect(
        () => BackupEngine.decryptPackageBytes(encrypted, null),
        throwsA(isA<BackupPasswordRequiredException>()),
      );
      expect(
        () => BackupEngine.decryptPackageBytes(encrypted, 'wrong'),
        throwsA(isA<BackupWrongPasswordException>()),
      );

      // ملفات قديمة غير مشفّرة تمر كما هي
      expect(BackupEngine.decryptPackageBytes(plain, null), equals(plain));
    });
  });

  group('ضغط القاعدة المحلية وعزل جلسة Google عن Drive', () {
    late Directory tmpDir;
    late Database db;
    late Repo repo;

    setUp(() async {
      tmpDir = await Directory.systemTemp.createTemp('nexora_local_hard_');
      db = await databaseFactory.openDatabase('${tmpDir.path}/test.db');
      await AppDatabase.createSchema(db);
      repo = Repo(databaseProvider: () async => db);
      await repo.initSyncInfra();
    });

    tearDown(() async {
      if (db.isOpen) await db.close();
      if (await tmpDir.exists()) {
        await tmpDir.delete(recursive: true);
      }
    });

    test('compactLocalDatabase يحذف الإصدارات القديمة المكررة في الوضع المحلي', () async {
      await repo.setSetting('account.type', 'individual');
      await repo.setSetting('account.email', '');
      await db.insert('operations', {
        'id': 'op-1',
        'device_id': 'dev-1',
        'workspace_id': 'default',
        'entity_type': 'account',
        'entity_id': 'acc-1',
        'op_type': 'create',
        'version': 1,
        'payload': '{}',
        'device_time': '2026-01-01T00:00:00Z',
        'timestamp': '2026-01-01T00:00:00Z',
        'synced': 0,
      });
      await db.insert('operations', {
        'id': 'op-2',
        'device_id': 'dev-1',
        'workspace_id': 'default',
        'entity_type': 'account',
        'entity_id': 'acc-1',
        'op_type': 'update',
        'version': 2,
        'payload': '{}',
        'device_time': '2026-01-02T00:00:00Z',
        'timestamp': '2026-01-02T00:00:00Z',
        'synced': 0,
      });
      final res = await BackupEngine.compactLocalDatabase(repo);
      expect(res.integrityOk, isTrue);
      expect(res.prunedOperations, 1);
      final remaining = await db.query('operations');
      expect(remaining.length, 1);
      expect(remaining.first['id'], 'op-2');
    });

    test('signInSilently لا يحفظ أي جلسة عند خلو جدول google_auth (عزل Drive)', () async {
      final auth = GoogleAuthService(db);
      final u = await auth.signInSilently();
      expect(u, isNull);
      final rows = await db.query('google_auth');
      expect(rows, isEmpty);
    });
  });
}
