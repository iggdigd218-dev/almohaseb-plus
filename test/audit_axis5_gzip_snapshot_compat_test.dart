import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/sync/snapshot_apply.dart';
import 'package:nexora_app/data/sync/sync_quarantine.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory tmp;
  late Database db;
  late Repo repo;

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    tmp = await Directory.systemTemp.createTemp('nexora_audit_axis5_');
    db = await databaseFactory.openDatabase(
      '${tmp.path}/audit_axis5.db',
      options: OpenDatabaseOptions(
        onConfigure: (d) async {
          await d.execute('PRAGMA foreign_keys = ON');
          await d.rawQuery('PRAGMA journal_mode = WAL');
          await d.execute('PRAGMA synchronous = NORMAL');
          await d.rawQuery('PRAGMA busy_timeout = 5000');
        },
      ),
    );
    await AppDatabase.createSchema(db);
    repo = Repo(databaseProvider: () async => db);
    await repo.initSyncInfra();
  });

  tearDown(() async {
    await db.close();
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  group('Axis 5 (ضغط GZIP، التوافق المزدوج، Batch Apply، والوسائط)', () {
    test('[GZIP-1] ضغط وفك ضغط gzip_v1 متطابق تماماً مع الحفاظ على checksum و counts', () async {
      final now = DateTime.now().toIso8601String();
      final snap = <String, Object?>{
        'workspaces': [
          {
            'id': 'ws_test',
            'name': 'متجر النخبة',
            'created_at': now,
            'updated_at': now,
          },
        ],
        'accounts': [
          for (var i = 1; i <= 20; i++)
            {
              'id': i,
              'name': 'عميل رقم $i',
              'kind': 'customer',
              'currency': 'YER',
              'created_at': now,
              'updated_at': now,
            },
        ],
        'items': <Map<String, Object?>>[],
        'transactions': <Map<String, Object?>>[],
      };

      final envelope = await SnapshotApply.buildGzipEnvelopeAsync(
        snap,
        schemaVersion: AppDatabase.schemaVersion,
        hostDeviceId: 'owner-1',
        compactedThroughTs: 1734567890000,
      );

      expect(envelope['encoding'], equals(SnapshotApply.kGzipEncoding));
      expect(envelope['data_gz'], isA<String>());
      expect((envelope['gz_bytes'] as int), lessThan(envelope['raw_bytes'] as int));

      final extracted = await SnapshotApply.extractSnapshotDataAsync(envelope);
      expect(extracted, isNotNull);
      SnapshotApply.verifySnapshotIntegrity(
        extracted!,
        expectedChecksum: envelope['checksum'] as String,
        expectedCounts: Map<String, int>.from(envelope['counts'] as Map),
      );
      expect((extracted['accounts'] as List).length, equals(20));
    });

    test('[GZIP-COMPAT] extractSnapshotDataAsync يدعم اللقطات القديمة غير المضغوطة (data / payload.data)', () async {
      final legacyData = <String, Object?>{
        'accounts': [
          {'id': 1, 'name': 'صندوق رئيسي'},
        ],
      };

      final fromData = await SnapshotApply.extractSnapshotDataAsync({
        'schemaVersion': 35,
        'data': legacyData,
      });
      expect(fromData, isNotNull);
      expect((fromData!['accounts'] as List).length, equals(1));

      final fromPayloadData = await SnapshotApply.extractSnapshotDataAsync({
        'payload': {'data': legacyData},
      });
      expect(fromPayloadData, isNotNull);
      expect((fromPayloadData!['accounts'] as List).length, equals(1));

      final fromRoot = await SnapshotApply.extractSnapshotDataAsync(legacyData);
      expect(fromRoot, isNotNull);
      expect((fromRoot!['accounts'] as List).length, equals(1));
    });

    test('[QUARANTINE-CACHE] SyncQuarantineStore.ensureTable آمنة ومتكررة بلا أخطاء', () async {
      await SyncQuarantineStore.ensureTable(db);
      await SyncQuarantineStore.ensureTable(db);
      final tbl = await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type='table' AND name='sync_quarantine'",
      );
      expect(tbl, isNotEmpty);
    });

    test('[AXIS5-INVARIANTS] تحقق ثابت من التوافق المزدوج وJPEG وimageCache وتنظيف thumb_b64', () {
      final subGuardSrc =
          File('lib/data/sync/subscription_guard.dart').readAsStringSync();
      expect(subGuardSrc.contains('_shouldRefreshTokenOnReject'), isTrue);
      expect(subGuardSrc.contains('Future.wait<Map<String, dynamic>?>'), isTrue);

      final catalogSrc =
          File('lib/data/sync/catalog_sync_guard.dart').readAsStringSync();
      expect(catalogSrc.contains('snapshot_gz.json'), isTrue);
      expect(catalogSrc.contains('snapshot.json'), isTrue);

      final cloudJoinSrc =
          File('lib/data/sync/cloud_join.dart').readAsStringSync();
      expect(cloudJoinSrc.contains("'snap_encoding': SnapshotApply.kGzipEncoding"), isTrue);
      expect(cloudJoinSrc.contains('joinSnapshot_gz.json'), isTrue);
      expect(cloudJoinSrc.contains("'snapshotSource': snapshotSource"), isTrue);
      expect(cloudJoinSrc.contains('SnapshotApply.extractSnapshotDataAsync'), isTrue);

      final transportSrc =
          File('lib/data/sync/cloud_firebase_transport.dart').readAsStringSync();
      expect(
        "localSanitizedPayload.remove('thumb_b64')".allMatches(transportSrc).length,
        equals(2),
      );
      expect(
        "localSanitizedPayload['thumb_pruned'] = 1".allMatches(transportSrc).length,
        equals(2),
      );

      final snapApplySrc =
          File('lib/data/sync/snapshot_apply.dart').readAsStringSync();
      expect(snapApplySrc.contains('txn.batch()'), isTrue);
      expect(snapApplySrc.contains('batch.commit(noResult: true)'), isTrue);

      final mediaSrc = File('lib/core/media_paths.dart').readAsStringSync();
      expect(mediaSrc.contains('_encodeThumbnailJpegIsolate'), isTrue);
      expect(mediaSrc.contains('img.encodeJpg'), isTrue);

      final repoSrc = File('lib/data/repository.dart').readAsStringSync();
      expect(
        repoSrc.contains('return purgeExpiredChatMessages(ttl: Duration(days: days));'),
        isTrue,
      );

      final mainSrc = File('lib/main.dart').readAsStringSync();
      expect(mainSrc.contains('imageCache.maximumSize = 150;'), isTrue);
      expect(mainSrc.contains('imageCache.maximumSizeBytes = 64 << 20;'), isTrue);

      final syncEngineSrc =
          File('lib/data/sync/sync_engine.dart').readAsStringSync();
      expect(syncEngineSrc.contains('LIMIT 100'), isTrue);
    });
  });
}
