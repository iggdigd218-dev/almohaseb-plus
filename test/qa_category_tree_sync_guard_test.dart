import 'package:flutter_test/flutter_test.dart';
import 'package:nexora_app/data/sync/apply_remote.dart';
import 'package:nexora_app/data/sync/error_localization_mapper.dart';
import 'package:nexora_app/data/sync/operation.dart';

SyncOperation _catOp(String opId, String id, String name, {int? parentId}) {
  return SyncOperation(
    id: opId,
    deviceId: 'dev-1',
    workspaceId: 'WS-TEST',
    userId: null,
    parentOpId: '',
    opType: OpKind.create,
    entityType: EntityKind.itemCategory,
    entityId: id,
    payload: {
      'id': int.parse(id),
      'name': name,
      if (parentId != null) 'parent_id': parentId,
    },
    version: 1,
    deviceTime: '2027-01-01T11:32:00.000',
    timestamp: '2027-01-01T11:32:00.000',
  );
}

void main() {
  test('CAT-ORDER-01 parent category always precedes nested child regardless of op id', () {
    final child = _catOp('6b6989d0-child', '200', 'طوابع جوال', parentId: 100);
    final parent = _catOp('cc4af255-parent', '100', 'ملطف جو رايحه');
    final grandChild = _catOp('0001-grand', '300', 'فرع ثالث', parentId: 200);

    final sorted = sortOperationsByDependency([grandChild, child, parent]);
    expect(sorted.map((o) => o.entityId).toList(), ['100', '200', '300']);
  });

  test('MAP-QUARANTINE-01 missing_parent_quarantine maps to clear Arabic waiting text', () {
    final msg = ErrorLocalizationMapper.translate(
      'تعليق 3 عمليات بانتظار المرجع: Deferred item:1 awaiting item_categories:2',
    );
    expect(msg, contains('بانتظار وصول فئة أو سجل مرجعي'));
    expect(msg, isNot(contains('حدث خطأ غير متوقع')));
  });
}
