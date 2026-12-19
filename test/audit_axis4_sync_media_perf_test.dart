import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/sync/cloud_join.dart';
import 'package:nexora_app/data/sync/operation.dart';
import 'package:nexora_app/data/sync/sync_engine.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory tmp;
  late Database db;
  late Repo repo;
  late SyncEngine engine;

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    tmp = await Directory.systemTemp.createTemp('nexora_audit_axis4_');
    db = await databaseFactory.openDatabase(
      '${tmp.path}/audit_axis4.db',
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
    await repo.setSetting('sync.deviceId', 'dev-owner-axis4');
    engine = SyncEngine(repo: repo, dbProvider: () async => db);
  });

  tearDown(() async {
    engine.stop();
    await db.close();
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  group('Axis 4 (البنية التحتية للمزامنة والوسائط والأداء ومهلة الدعوة)', () {
    test('[INV-P0] kCloudInviteTimeout مرفوعة إلى 40 ثانية ومهيّأة ضد مهلة الـ20 ثانية', () {
      expect(kCloudInviteTimeout, equals(const Duration(seconds: 40)));
      expect(CloudJoin.resetClient, isA<Function>());
    });

    test('[SYNC-MEDIA] sanitizeOperationPayload يحفظ مرفق الدردشة فقط عند تفعيل allowMediaSync', () {
      final raw = <String, Object?>{
        'text': 'مرفق فاتورة',
        'file_b64': 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAAB',
      };
      final stripped = sanitizeOperationPayload(
        raw,
        entityType: EntityKind.message,
        entityId: 'm1',
        preserveChatAttachment: false,
      );
      expect(stripped.containsKey('file_b64'), isFalse);

      final preserved = sanitizeOperationPayload(
        raw,
        entityType: EntityKind.message,
        entityId: 'm1',
        preserveChatAttachment: true,
      );
      expect(preserved['file_b64'], equals(raw['file_b64']));
    });

    test('[PERF-PRUNE] pruneOperationPayloads يجرّد file_b64 و thumb_b64 من المتزامنة ويحمي المعلّقة', () async {
      final now = DateTime.now().toIso8601String();
      await db.insert('operations', {
        'id': 'op-synced-media',
        'device_id': 'dev-owner-axis4',
        'workspace_id': 'default',
        'entity_type': 'item',
        'entity_id': 'item-1',
        'op_type': 'update',
        'version': 1,
        'payload': jsonEncode({
          'name': 'صنف 1',
          'file_b64': 'AAAA',
          'thumb_b64': 'BBBB',
        }),
        'device_time': now,
        'timestamp': now,
        'synced': 1,
        'is_synced': 1,
      });
      await db.insert('operations', {
        'id': 'op-pending-media',
        'device_id': 'dev-owner-axis4',
        'workspace_id': 'default',
        'entity_type': 'item',
        'entity_id': 'item-2',
        'op_type': 'update',
        'version': 1,
        'payload': jsonEncode({
          'name': 'صنف 2',
          'file_b64': 'CCCC',
          'thumb_b64': 'DDDD',
        }),
        'device_time': now,
        'timestamp': now,
        'synced': 0,
        'is_synced': 0,
      });
      await db.insert('sync_queue', {
        'operation_id': 'op-pending-media',
        'status': 'pending',
        'target': 'cloud',
        'attempts': 0,
        'created_at': now,
        'updated_at': now,
      });

      await engine.pruneOperationPayloadsForTesting();

      final syncedRow = (await db.query(
        'operations',
        where: 'id = ?',
        whereArgs: ['op-synced-media'],
      )).single;
      final syncedPayload =
          jsonDecode(syncedRow['payload'] as String) as Map<String, dynamic>;
      expect(syncedPayload.containsKey('file_b64'), isFalse);
      expect(syncedPayload.containsKey('thumb_b64'), isFalse);
      expect(syncedPayload['file_pruned'], equals(1));
      expect(syncedPayload['thumb_pruned'], equals(1));

      final pendingRow = (await db.query(
        'operations',
        where: 'id = ?',
        whereArgs: ['op-pending-media'],
      )).single;
      final pendingPayload =
          jsonDecode(pendingRow['payload'] as String) as Map<String, dynamic>;
      expect(pendingPayload['file_b64'], equals('CCCC'));
      expect(pendingPayload['thumb_b64'], equals('DDDD'));
    });

    test('[DB-IDX] فهرس idx_ops_entity_ver يُنشأ في المخطط وعبر ensureLatestColumns', () async {
      await db.execute('DROP INDEX IF EXISTS idx_ops_entity_ver');
      await AppDatabase.ensureLatestColumns(db);
      final idxRows = await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type='index' AND name='idx_ops_entity_ver'",
      );
      expect(idxRows, isNotEmpty);

      final walRow = await db.rawQuery('PRAGMA journal_mode');
      expect('${walRow.first.values.first}'.toLowerCase(), equals('wal'));
    });

    test('[SYNC-LOCK] فحص سلامة الكود: قفل _cloudPulling، حفظ مرفقات الدفعة، وتجنب تحميل كل payloads', () {
      final syncEngineSrc = File('lib/data/sync/sync_engine.dart').readAsStringSync();
      final pullStart = syncEngineSrc.indexOf('Future<void> _periodicCloudPull() async {');
      expect(pullStart, greaterThan(-1));
      final pullSlice = syncEngineSrc.substring(pullStart, pullStart + 260);
      expect(
        pullSlice.indexOf('_cloudPulling = true;'),
        lessThan(pullSlice.indexOf('await ')),
      );
      expect(
        syncEngineSrc.contains('o.entity_type, o.op_type, o.timestamp AS op_ts'),
        isTrue,
      );

      final transportSrc =
          File('lib/data/sync/cloud_firebase_transport.dart').readAsStringSync();
      expect(
        'preserveChatAttachment: allowMediaSync'.allMatches(transportSrc).length,
        equals(2),
      );
      expect(
        'preserveChatAttachment: false'.allMatches(transportSrc).length,
        equals(2),
      );

      final subGuardSrc =
          File('lib/data/sync/subscription_guard.dart').readAsStringSync();
      expect(subGuardSrc.contains('if (!prevMediaSync && nextMediaSync)'), isTrue);

      final controlSrc =
          File('lib/data/sync/cloud_control_service.dart').readAsStringSync();
      expect(controlSrc.contains('_isChecking = false;'), isTrue);
      expect(controlSrc.contains("_lastIdentityScanKey = '';"), isTrue);
    });
  });
}
