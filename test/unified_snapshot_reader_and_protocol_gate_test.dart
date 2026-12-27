import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:nexora_app/core/cloud_config.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/sync/cloud_firebase_transport.dart';
import 'package:nexora_app/data/sync/ledger_protocol_sync.dart';
import 'package:nexora_app/data/sync/operation.dart';
import 'package:nexora_app/data/sync/snapshot_apply.dart';
import 'package:nexora_app/data/sync/unified_snapshot_reader.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory tmp;
  late Database db;
  late Repo repo;

  setUp(() async {
    debugDefaultBackendUrlOverride = 'https://qa-unified.example.com';
    tmp = await Directory.systemTemp.createTemp('nexora_unified_');
    db = await databaseFactory.openDatabase(
      '${tmp.path}/unified.db',
      options: OpenDatabaseOptions(
        onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON'),
      ),
    );
    await AppDatabase.createSchema(db);
    repo = Repo(databaseProvider: () async => db);
    await repo.initSyncInfra();
    await repo.bindWorkspaceId('WS-UNIFIED-01');
  });

  tearDown(() async {
    debugDefaultBackendUrlOverride = null;
    await db.close();
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  test('UnifiedSnapshotReader يفك snapshot_gz ويرفض التلاعب بالبصمة', () async {
    final nowIso = DateTime.now().toIso8601String();
    final snapData = <String, Object?>{
      'accounts': [
        {
          'id': 10,
          'workspace_id': 'WS-UNIFIED-01',
          'name': 'عميل موحد',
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
    final gz = await SnapshotApply.buildGzipEnvelopeAsync(
      snapData,
      schemaVersion: AppDatabase.schemaVersion,
      hostDeviceId: 'DEV-HOST',
      compactedThroughTs: 1765001000000,
      createdAt: nowIso,
      serverWatermarkMs: 1765001000000,
    );

    final parsed = await UnifiedSnapshotReader.parseAndVerify(
      gz,
      sourceName: 'snapshot_gz.json',
    );
    expect(parsed, isNotNull);
    expect(parsed!.watermarkMs, 1765001000000);
    expect(parsed.recordCount, 1);

    final tampered = Map<String, Object?>.from(gz)..['checksum'] = 'bad-hash';
    final rejected = await UnifiedSnapshotReader.parseAndVerify(
      tampered,
      sourceName: 'snapshot_gz.json',
    );
    expect(rejected, isNull);
  });

  test('ProtocolCompatibilityGuard يحجب pull و push عند فرض حد أدنى أحدث في السحابة',
      () async {
    const ws = 'WS-UNIFIED-01';
    final check = ProtocolCompatibilityGuard.inspectCloudProtocolPayload({
      'mode': kLedgerProtocolModeV2Immutable,
      'min_device_version': '9.99.0+99999',
    });
    expect(check.compatible, isFalse);
    expect(check.updateRequired, isTrue);

    final client = MockClient((req) async {
      if (req.url.path.endsWith('/workspaces/$ws/meta/ledger_protocol.json')) {
        return http.Response.bytes(
          utf8.encode(jsonEncode({
            'mode': kLedgerProtocolModeV2Immutable,
            'min_device_version': '9.99.0+99999',
          })),
          200,
        );
      }
      if (req.url.path.endsWith('/operations.json')) {
        fail('لا يجوز سحب أو دفع عمليات عندما يتطلب البروتوكول تحديثاً إلزامياً');
      }
      return http.Response.bytes(utf8.encode('null'), 200);
    });

    await http.runWithClient(() async {
      final transport = CloudFirebaseTransport(
        repo: repo,
        dbProvider: () async => db,
        backendUrl: 'https://qa-unified.example.com',
        workspaceId: ws,
      );
      final pulled = await transport.pull();
      expect(pulled, 0);
      expect(
        await getWorkspaceProtocolUpdateRequired(db, ws),
        isNotNull,
      );
      final op = SyncOperation(
        id: 'OP-GATE-1',
        deviceId: repo.requireDeviceId,
        workspaceId: ws,
        userId: 1,
        entityType: EntityKind.account,
        entityId: '1',
        opType: OpKind.create,
        version: 1,
        parentOpId: '',
        payload: {'id': 1, 'name': 'test'},
        deviceTime: DateTime.now().toIso8601String(),
        timestamp: DateTime.now().toIso8601String(),
      );
      expect(
        () => transport.push(op),
        throwsA(isA<StateError>()),
      );
    }, () => client);
  });
}
