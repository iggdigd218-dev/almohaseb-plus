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

/// حالة جهاز نشط واحد داخل المنشأة لقياس الجاهزية لوضع العملية الواحدة.
class ActiveDeviceReadiness {
  final String id;
  final String name;
  final String platform;
  final String appVersion;
  final String lastSeenAt;
  final bool isOwner;
  final bool supportsSingleOp;

  const ActiveDeviceReadiness({
    required this.id,
    required this.name,
    required this.platform,
    required this.appVersion,
    required this.lastSeenAt,
    required this.isOwner,
    required this.supportsSingleOp,
  });
}

/// لقطة قراءة فقط 100% لصحة طابور المزامنة والحجر الصحي وبروتوكول المنشأة.
class SyncHealthSnapshot {
  final String workspaceId;
  final String protocolMode;
  final bool isSingleOpActive;
  final bool allDevicesReady;
  final int pendingCount;
  final int syncingCount;
  final int quarantineCount;
  final int quarantineFailedManualCount;
  final List<ActiveDeviceReadiness> activeDevices;

  const SyncHealthSnapshot({
    required this.workspaceId,
    required this.protocolMode,
    required this.isSingleOpActive,
    required this.allDevicesReady,
    required this.pendingCount,
    required this.syncingCount,
    required this.quarantineCount,
    required this.quarantineFailedManualCount,
    required this.activeDevices,
  });

  int get totalInFlightCount => pendingCount + syncingCount;

  List<ActiveDeviceReadiness> get outdatedDevices =>
      activeDevices.where((d) => !d.supportsSingleOp).toList(growable: false);
}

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

  static Future<bool> _hasTable(DatabaseExecutor db, String table) async {
    final rows = await db.rawQuery(
      "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ? LIMIT 1",
      [table],
    );
    return rows.isNotEmpty;
  }

  /// فحص قراءة فقط 100% لحالة المزامنة، الحجر الصحي، وضع البروتوكول، وجاهزية الأجهزة.
  /// يتحقق من وجود كل جدول عبر `sqlite_master` أولاً ولا ينفذ أي كتابة أو DDL مطلقاً.
  static Future<SyncHealthSnapshot> inspectReadOnlyHealth(
    DatabaseExecutor db, {
    required String workspaceId,
  }) async {
    final ws = workspaceId.trim().isEmpty ? 'default' : workspaceId.trim();

    var pendingCount = 0;
    var syncingCount = 0;
    if (await _hasTable(db, 'sync_queue') &&
        await _hasTable(db, 'operations')) {
      final rows = await db.rawQuery(
        '''
        SELECT q.status, COUNT(*) AS c
        FROM sync_queue q
        JOIN operations o ON o.id = q.operation_id
        WHERE q.status IN (?, ?)
          AND o.entity_type NOT IN ('message', 'conversation')
        GROUP BY q.status
        ''',
        [SyncStatus.pending.name, SyncStatus.syncing.name],
      );
      for (final r in rows) {
        final st = '${r['status'] ?? ''}';
        final c = (r['c'] as num?)?.toInt() ?? 0;
        if (st == SyncStatus.pending.name) pendingCount = c;
        if (st == SyncStatus.syncing.name) syncingCount = c;
      }
    }

    var quarantineCount = 0;
    var quarantineFailedManualCount = 0;
    if (await _hasTable(db, SyncQuarantineStore.kTable)) {
      final rows = await db.rawQuery(
        '''
        SELECT status, COUNT(*) AS c
        FROM ${SyncQuarantineStore.kTable}
        WHERE workspace_id = ?
          AND status IN ('pending', ?)
        GROUP BY status
        ''',
        [ws, SyncQuarantineStore.kStatusFailedManual],
      );
      for (final r in rows) {
        final st = '${r['status'] ?? ''}';
        final c = (r['c'] as num?)?.toInt() ?? 0;
        if (st == 'pending') quarantineCount = c;
        if (st == SyncQuarantineStore.kStatusFailedManual) {
          quarantineFailedManualCount = c;
        }
      }
    }

    var protocolMode = kLedgerProtocolModeLegacy;
    if (await _hasTable(db, 'sync_meta')) {
      final rows = await db.query(
        'sync_meta',
        columns: const ['value'],
        where: 'key IN (?, ?)',
        whereArgs: ['ledger_protocol:$ws', 'ledger_protocol'],
        limit: 2,
      );
      for (final r in rows) {
        final val = '${r['value'] ?? ''}'.trim();
        if (val == kLedgerProtocolModeV2Immutable) {
          protocolMode = kLedgerProtocolModeV2Immutable;
          break;
        }
      }
    }
    if (protocolMode != kLedgerProtocolModeV2Immutable &&
        await _hasTable(db, 'settings')) {
      final rows = await db.query(
        'settings',
        columns: const ['value'],
        where: 'key IN (?, ?)',
        whereArgs: ['ledger_protocol:$ws', 'ledger_protocol'],
        limit: 2,
      );
      for (final r in rows) {
        final val = '${r['value'] ?? ''}'.trim();
        if (val == kLedgerProtocolModeV2Immutable) {
          protocolMode = kLedgerProtocolModeV2Immutable;
          break;
        }
      }
    }

    final devices = <ActiveDeviceReadiness>[];
    if (await _hasTable(db, 'devices')) {
      var rows = await db.query(
        'devices',
        columns: const [
          'id',
          'name',
          'platform',
          'app_version',
          'last_seen_at',
          'is_owner',
          'is_paired',
          'revoked_at',
          'expelled_at',
        ],
        where:
            "workspace_id = ? AND COALESCE(is_paired, 1) = 1 "
            "AND COALESCE(TRIM(revoked_at), '') = '' "
            "AND COALESCE(TRIM(expelled_at), '') = ''",
        whereArgs: [ws],
        orderBy: 'is_owner DESC, last_seen_at DESC, id ASC',
      );
      if (rows.isEmpty) {
        rows = await db.query(
          'devices',
          columns: const [
            'id',
            'name',
            'platform',
            'app_version',
            'last_seen_at',
            'is_owner',
            'is_paired',
            'revoked_at',
            'expelled_at',
          ],
          where:
              "COALESCE(is_paired, 1) = 1 "
              "AND COALESCE(TRIM(revoked_at), '') = '' "
              "AND COALESCE(TRIM(expelled_at), '') = ''",
          orderBy: 'is_owner DESC, last_seen_at DESC, id ASC',
        );
      }
      for (final r in rows) {
        final ver = '${r['app_version'] ?? ''}'.trim();
        devices.add(
          ActiveDeviceReadiness(
            id: '${r['id'] ?? ''}',
            name: '${r['name'] ?? ''}'.trim().isEmpty
                ? '${r['id'] ?? 'جهاز'}'
                : '${r['name'] ?? ''}'.trim(),
            platform: '${r['platform'] ?? ''}'.trim(),
            appVersion: ver,
            lastSeenAt: '${r['last_seen_at'] ?? ''}'.trim(),
            isOwner: ((r['is_owner'] as num?) ?? 0).toInt() == 1,
            supportsSingleOp: deviceVersionSupportsSingleStockMove(ver),
          ),
        );
      }
    }

    final allReady = devices.every((d) => d.supportsSingleOp);
    final singleOpActive =
        protocolMode == kLedgerProtocolModeV2Immutable && allReady;

    return SyncHealthSnapshot(
      workspaceId: ws,
      protocolMode: protocolMode,
      isSingleOpActive: singleOpActive,
      allDevicesReady: allReady,
      pendingCount: pendingCount,
      syncingCount: syncingCount,
      quarantineCount: quarantineCount,
      quarantineFailedManualCount: quarantineFailedManualCount,
      activeDevices: devices,
    );
  }
}
