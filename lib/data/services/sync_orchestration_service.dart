// خدمة تنسيق المزامنة المستقلة (المرحلة 4).
//
// توحّد واجهات:
// - الرفع بالدفعات وإدارة طابور المزامنة (بما فيها استعادة الصفوف العالقة بعد انقطاع الشبكة).
// - التنزيل بالمؤشر المركب الدقيق `(server_time, operation_key)`.
// - منع التكرار (idempotency) عبر `operations.id`.
// - التعافي الآمن من الحجر الصحي للعمليات المرتبطة بالمخزن الرئيسي الموحّد.
// - حارس التوافق العكسي لبروتوكول الدفتر (`legacy_compatible` / `v2_immutable`).
library;

import 'package:sqflite/sqflite.dart';

import '../repository.dart';
import '../sync/ledger_protocol_sync.dart';
import '../sync/operation.dart';
import '../sync/sync_quarantine.dart';
import '../sync/sync_queue.dart';

/// خدمة موحّدة لمسارات المزامنة الآمنة (الرفع، التنزيل، منع التكرار، والحجر الصحي).
class SyncOrchestrationService {
  final Repo repo;

  const SyncOrchestrationService(this.repo);

  /// هل وضع العملية الواحدة لحركات المخزون نشط لهذه المنشأة؟
  Future<bool> isSingleOpProtocolActive(DatabaseExecutor ex) =>
      repo.isSingleStockMoveProtocolActive(ex);

  /// تصفية عمليات السحب بالمؤشر المركب الدقيق `(server_time, operation_key)`.
  List<MapEntry<K, V>> filterPullEntries<K, V>(
    Iterable<MapEntry<K, V>> entries, {
    required int cursorMs,
    String cursorKey = '',
    int barrierMs = 0,
    required int Function(Object? value) entryTimeMs,
  }) =>
      filterEntriesByExactCursor(
        entries,
        cursorMs: cursorMs,
        cursorKey: cursorKey,
        barrierMs: barrierMs,
        entryTimeMs: entryTimeMs,
      );

  /// التحقق مما إذا كانت العملية قد طُبّقت مسبقاً لمنع أي تكرار مزدوج.
  static Future<bool> isOperationApplied(
    DatabaseExecutor db,
    String operationId,
  ) async {
    final rows = await db.query(
      'operations',
      columns: const ['id'],
      where: 'id = ?',
      whereArgs: [operationId],
      limit: 1,
    );
    return rows.isNotEmpty;
  }

  /// استعادة أي صفوف بقيت عالقة في حالة `syncing` بعد انقطاع شبكة منتصف الرفع.
  static Future<int> recoverInterruptedUploads(
    Database db, {
    Duration? olderThan,
  }) =>
      SyncQueueOps(db).recoverInterrupted(olderThan: olderThan);

  /// تطبيق دفعة من العمليات الواردة بشكل ذري عبر معامل قاعدة بيانات واحد.
  Future<int> applyRemoteBatch(
    Database db,
    List<SyncOperation> ops, {
    required Future<bool> Function(Transaction txn, SyncOperation op) applyOne,
  }) async {
    var applied = 0;
    await db.transaction((txn) async {
      for (final op in ops) {
        if (await isOperationApplied(txn, op.id)) continue;
        if (await applyOne(txn, op)) applied++;
      }
    });
    return applied;
  }

  /// تعافي آمن ومُدقَّق للعمليات المعزولة على جدول `warehouses`.
  Future<int> healQuarantinedMainWarehouseOps(
    DatabaseExecutor txn, {
    required String workspaceId,
    required Future<bool> Function(SyncOperation op) applyOp,
  }) =>
      SyncQuarantineStore.healDuplicateMainWarehouseQuarantine(
        txn,
        workspaceId: workspaceId,
        applyOp: applyOp,
      );
}
