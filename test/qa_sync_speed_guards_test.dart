import 'package:flutter_test/flutter_test.dart';
import 'package:nexora_app/data/sync/cloud_firebase_transport.dart';
import 'package:nexora_app/data/sync/sync_engine.dart';
import 'package:nexora_app/data/sync/operation.dart';

SyncOperation _op({
  required String id,
  required EntityKind entityType,
  required String entityId,
  required OpKind opType,
  Map<String, Object?> payload = const {},
}) {
  return SyncOperation(
    id: id,
    workspaceId: 'WS-TEST',
    deviceId: 'DEV-1',
    userId: 1,
    entityType: entityType,
    entityId: entityId,
    opType: opType,
    version: 1,
    parentOpId: '',
    payload: payload,
    timestamp: '2027-01-02T03:00:00Z',
    deviceTime: '2027-01-02T03:00:00Z',
  );
}

void main() {
  group('Sync speed & safety guards', () {
    test('partitionIntoConflictFreeWaves preserves FIFO per entity and runs independent keys in wave 0', () {
      final ops = [
        ('a', 'items:1'),
        ('b', 'items:2'),
        ('c', 'items:1'),
        ('d', 'accounts:9'),
        ('e', 'items:1'),
        ('f', 'items:2'),
      ];
      final waves = partitionIntoConflictFreeWaves(ops, (e) => e.$2);
      expect(waves.length, 3);
      expect(waves[0].map((e) => e.$1).toList(), ['a', 'b', 'd']);
      expect(waves[1].map((e) => e.$1).toList(), ['c', 'f']);
      expect(waves[2].map((e) => e.$1).toList(), ['e']);
    });

    test('shouldAttachThumbOnSync attaches thumb only on create or explicit image_changed', () {
      final createOp = _op(
        id: '1',
        entityType: EntityKind.item,
        entityId: '10',
        opType: OpKind.create,
        payload: {'name': 'صنف', 'image': 'items/p.jpg'},
      );
      expect(
        CloudFirebaseTransport.shouldAttachThumbOnSync(
          createOp,
          Map<String, Object?>.from(createOp.payload),
        ),
        isTrue,
      );

      final routineUpdateOp = _op(
        id: '2',
        entityType: EntityKind.item,
        entityId: '10',
        opType: OpKind.update,
        payload: {'name': 'صنف', 'quantity': 5, 'image': 'items/p.jpg'},
      );
      expect(
        CloudFirebaseTransport.shouldAttachThumbOnSync(
          routineUpdateOp,
          Map<String, Object?>.from(routineUpdateOp.payload),
        ),
        isFalse,
      );

      final imageChangedOp = _op(
        id: '3',
        entityType: EntityKind.item,
        entityId: '10',
        opType: OpKind.update,
        payload: {
          'name': 'صنف',
          'image': 'items/p2.jpg',
          'image_changed': 1,
        },
      );
      expect(
        CloudFirebaseTransport.shouldAttachThumbOnSync(
          imageChangedOp,
          Map<String, Object?>.from(imageChangedOp.payload),
        ),
        isTrue,
      );

      final clearedOp = _op(
        id: '4',
        entityType: EntityKind.item,
        entityId: '10',
        opType: OpKind.update,
        payload: {'image': '', 'image_cleared': 1, 'image_changed': 1},
      );
      expect(
        CloudFirebaseTransport.shouldAttachThumbOnSync(
          clearedOp,
          Map<String, Object?>.from(clearedOp.payload),
        ),
        isFalse,
      );

      final deleteOp = _op(
        id: '5',
        entityType: EntityKind.item,
        entityId: '10',
        opType: OpKind.delete_,
        payload: {'image': 'items/p.jpg'},
      );
      expect(
        CloudFirebaseTransport.shouldAttachThumbOnSync(
          deleteOp,
          Map<String, Object?>.from(deleteOp.payload),
        ),
        isFalse,
      );
    });
  });
}
