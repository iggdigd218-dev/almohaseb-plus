// خدمة تنسيق المزامنة المستقلة (المرحلة 4).
//
// توحّد واجهات:
// - الرفع بالدفعات وإدارة طابور المزامنة (بما فيها استعادة الصفوف العالقة بعد انقطاع الشبكة).
// - التنزيل بالمؤشر المركب الدقيق `(server_time, operation_key)`.
// - منع التكرار (idempotency) عبر `operations.id`.
// - التعافي الآمن من الحجر الصحي للعمليات المرتبطة بالمخزن الرئيسي الموحّد.
// - حارس التوافق العكسي لبروتوكول الدفتر (`legacy_compatible` / `v2_immutable`).
library;

import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:sqflite/sqflite.dart';

import '../../core/app_version.dart';
import '../../core/cloud_config.dart';
import '../../core/token_cipher.dart';
import '../repository.dart';
import '../sync/ledger_protocol_sync.dart';
import '../sync/operation.dart';
import '../sync/sync_op_enricher.dart';
import '../sync/sync_quarantine.dart';
import '../sync/sync_queue.dart';

/// عنصر قراءة فقط من جدول الحجر الصحي (`sync_quarantine`) لعرض تفاصيله للمالك.
class QuarantineHealthEntry {
  final String opId;
  final String workspaceId;
  final String deviceId;
  final String entityType;
  final String entityId;
  final String opType;
  final String reason;
  final String status;
  final int attempts;
  final String missingParentTable;
  final String missingParentId;
  final String details;
  final String summary;
  final String enrichedSummary;
  final String enrichedDetails;
  final String deviceName;
  final String createdAt;
  final String updatedAt;

  const QuarantineHealthEntry({
    required this.opId,
    required this.workspaceId,
    required this.deviceId,
    required this.entityType,
    required this.entityId,
    required this.opType,
    required this.reason,
    required this.status,
    required this.attempts,
    required this.missingParentTable,
    required this.missingParentId,
    required this.details,
    required this.summary,
    this.enrichedSummary = '',
    this.enrichedDetails = '',
    this.deviceName = '',
    required this.createdAt,
    required this.updatedAt,
  });

  String get displayDate =>
      updatedAt.trim().isNotEmpty ? updatedAt.trim() : createdAt.trim();

  static String extractSummaryFromPayload(
    String payloadRaw, {
    required String entityId,
  }) {
    final trimmed = payloadRaw.trim();
    if (trimmed.isNotEmpty && trimmed != '{}') {
      try {
        final decoded = jsonDecode(trimmed);
        if (decoded is Map) {
          final parts = <String>[];
          for (final key in const [
            'name',
            'item_name',
            'account_name',
            'title',
            'notes',
            'code',
            'sku',
          ]) {
            final v = '${decoded[key] ?? ''}'.trim();
            if (v.isNotEmpty) {
              parts.add(v);
              break;
            }
          }
          final qty = decoded['quantity'];
          final amount = decoded['amount'];
          if (qty != null) {
            parts.add('الكمية: $qty');
          } else if (amount != null) {
            parts.add('المبلغ: $amount');
          }
          if (parts.isNotEmpty) return parts.join(' · ');
        }
      } catch (_) {}
    }
    return entityId.trim().isNotEmpty ? '#$entityId' : 'عملية بدون معرف';
  }
}

/// نتيجة تبديل بروتوكول المزامنة للمنشأة الحالية.
class ProtocolToggleResult {
  final String workspaceId;
  final String protocolMode;
  final bool cloudSynced;
  final String? cloudError;

  const ProtocolToggleResult({
    required this.workspaceId,
    required this.protocolMode,
    required this.cloudSynced,
    this.cloudError,
  });
}

/// حالة جهاز نشط واحد داخل المنشأة لقياس الجاهزية لوضع العملية الواحدة.
class ActiveDeviceReadiness {
  final String id;
  final String name;
  final String platform;
  final String appVersion;
  final String lastSeenAt;
  final bool isOwner;
  final bool supportsSingleOp;
  final DeviceVersionStatus versionStatus;

  const ActiveDeviceReadiness({
    required this.id,
    required this.name,
    required this.platform,
    required this.appVersion,
    required this.lastSeenAt,
    required this.isOwner,
    required this.supportsSingleOp,
    this.versionStatus = DeviceVersionStatus.upToDate,
  });

  bool get isUpToDate => versionStatus == DeviceVersionStatus.upToDate;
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
  final List<QuarantineHealthEntry> quarantineEntries;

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
    this.quarantineEntries = const [],
  });

  int get totalInFlightCount => pendingCount + syncingCount;

  List<ActiveDeviceReadiness> get outdatedDevices =>
      activeDevices.where((d) => !d.supportsSingleOp).toList(growable: false);

  bool get allDevicesUpToDate =>
      activeDevices.every((d) => d.isUpToDate);

  List<ActiveDeviceReadiness> get devicesNeedingUpdate =>
      activeDevices.where((d) => !d.isUpToDate).toList(growable: false);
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
    final quarantineEntries = <QuarantineHealthEntry>[];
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
      final detailRows = await db.query(
        SyncQuarantineStore.kTable,
        columns: const [
          'op_id',
          'workspace_id',
          'device_id',
          'entity_type',
          'entity_id',
          'op_type',
          'payload',
          'reason',
          'missing_parent_table',
          'missing_parent_id',
          'details',
          'status',
          'attempts',
          'created_at',
          'updated_at',
        ],
        where: "workspace_id = ? AND status IN ('pending', ?)",
        whereArgs: [ws, SyncQuarantineStore.kStatusFailedManual],
        orderBy: 'updated_at DESC, created_at DESC, op_id ASC',
        limit: 50,
      );
      final enrichedDetailRows = await SyncOpEnricher.enrichRows(
        db,
        detailRows,
        workspaceId: ws,
      );
      for (final q in enrichedDetailRows) {
        final entityId = '${q['entity_id'] ?? ''}';
        final payloadRaw = '${q['payload'] ?? ''}';
        final enrichedSummary = '${q['__enriched_summary'] ?? ''}'.trim();
        final enrichedDetails = '${q['__enriched_details_text'] ?? ''}'.trim();
        final deviceName = '${q['__enriched_device_name'] ?? ''}'.trim();
        final fallbackSummary = QuarantineHealthEntry.extractSummaryFromPayload(
          payloadRaw,
          entityId: entityId,
        );
        quarantineEntries.add(
          QuarantineHealthEntry(
            opId: '${q['op_id'] ?? ''}',
            workspaceId: '${q['workspace_id'] ?? ws}',
            deviceId: '${q['device_id'] ?? ''}',
            entityType: '${q['entity_type'] ?? ''}',
            entityId: entityId,
            opType: '${q['op_type'] ?? ''}',
            reason: '${q['reason'] ?? ''}',
            status: '${q['status'] ?? 'pending'}',
            attempts: (q['attempts'] as num?)?.toInt() ?? 0,
            missingParentTable: '${q['missing_parent_table'] ?? ''}',
            missingParentId: '${q['missing_parent_id'] ?? ''}',
            details: '${q['details'] ?? ''}',
            summary: enrichedSummary.isNotEmpty
                ? enrichedSummary
                : fallbackSummary,
            enrichedSummary: enrichedSummary,
            enrichedDetails: enrichedDetails,
            deviceName: deviceName,
            createdAt: '${q['created_at'] ?? ''}',
            updatedAt: '${q['updated_at'] ?? ''}',
          ),
        );
      }
    }

    final protocolMode = await resolveWorkspaceLedgerProtocolMode(db, ws);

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
      String? ownerVer;
      for (final r in rows) {
        if (((r['is_owner'] as num?) ?? 0).toInt() == 1) {
          final v = '${r['app_version'] ?? ''}'.trim();
          if (v.isNotEmpty) {
            ownerVer = v;
            break;
          }
        }
      }
      final refVer = resolveReferenceAppVersion(ownerVersion: ownerVer);
      for (final r in rows) {
        final ver = '${r['app_version'] ?? ''}'.trim();
        final status = compareDeviceVersion(
          ver,
          referenceVersion: refVer.toString(),
          minCompatibleVersion: kLedgerProtocolMinSingleOpVersion,
        );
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
            versionStatus: status,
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
      quarantineEntries: quarantineEntries,
    );
  }

  static Future<String?> _googleIdTokenForRepo(Repo repo) async {
    try {
      final db = await repo.database;
      final r = await db.query('google_auth', where: 'id = 1', limit: 1);
      if (r.isEmpty) return null;
      final stored = r.first['id_token'] as String?;
      if (stored == null || stored.isEmpty) return null;
      final tok = await TokenCipher.reveal(stored);
      return tok.isEmpty ? null : tok;
    } catch (_) {
      return null;
    }
  }

  /// يبدّل وضع بروتوكول المزامنة للمنشأة الحالية فقط (متاح للمالك فقط):
  /// - يحظر تفعيل `v2_immutable` تلقائياً إذا كان هناك أي جهاز نشط بإصدار `< 3.99.11` أو غير معروف.
  /// - يحفظ القرار في `ledger_protocol:<ws>` محلياً ويبثّه إلى `workspaces/<ws>/meta/ledger_protocol`.
  /// - يدعم التراجع الفوري إلى `legacy_compatible` بضغطة واحدة.
  static Future<ProtocolToggleResult> updateWorkspaceLedgerProtocol(
    Repo repo, {
    required String mode,
    bool pushToCloud = true,
    String? backendUrlOverride,
    Future<String?> Function()? idTokenProvider,
    http.Client? client,
  }) async {
    if (repo.isVisitMode) {
      throw StateError('وضع الزيارة للمعاينة فقط — لا يمكن تعديل بروتوكول المنشأة.');
    }
    final isOwner = await repo.isWorkspaceOwner();
    if (!isOwner) {
      throw StateError('تبديل بروتوكول المزامنة محصور بحساب المالك/المدير فقط.');
    }
    final normalized = normalizeLedgerProtocolMode(mode);
    if (normalized == null) {
      throw ArgumentError('Invalid ledger protocol mode: $mode');
    }
    final db = await repo.database;
    final ws = repo.requireWorkspaceId;
    if (normalized == kLedgerProtocolModeV2Immutable) {
      final ready = await allActiveDevicesSupportSingleStockMove(db, ws);
      if (!ready) {
        throw StateError(
          'تعذّر التفعيل: يوجد جهاز نشط بإصدار أقدم من $kLedgerProtocolMinSingleOpVersion أو غير معروف الإصدار.',
        );
      }
    }

    await setLocalWorkspaceLedgerProtocol(db, workspaceId: ws, mode: normalized);

    final pendingKey = 'ledger_protocol_pending_push:$ws';
    var cloudSynced = false;
    String? cloudError;
    if (pushToCloud) {
      String cloudUrl = (backendUrlOverride ?? '').trim();
      if (cloudUrl.isEmpty) {
        try {
          final st = await repo.settings();
          cloudUrl = effectiveBackendUrl(st['cloudBackendUrl']);
        } catch (_) {}
      }
      if (cloudUrl.isNotEmpty) {
        final pushRes = await pushWorkspaceProtocolToCloud(
          backendUrl: cloudUrl,
          workspaceId: ws,
          mode: normalized,
          deviceId: repo.deviceId ?? '',
          idTokenProvider: idTokenProvider ?? () => _googleIdTokenForRepo(repo),
          client: client,
        );
        cloudSynced = pushRes.pushed;
        cloudError = pushRes.error;
        if (cloudSynced) {
          await db.delete(
            'sync_meta',
            where: 'key = ?',
            whereArgs: [pendingKey],
          );
        } else {
          await db.insert(
            'sync_meta',
            {'key': pendingKey, 'value': normalized},
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
        }
      }
    }

    return ProtocolToggleResult(
      workspaceId: ws,
      protocolMode: normalized,
      cloudSynced: cloudSynced,
      cloudError: cloudError,
    );
  }

  /// يزامن علم البروتوكول بين المحلي والسحابة للمنشأة الحالية أثناء السحب:
  /// - إن وُجد تعديل معلّق من المالك بانتظار الرفع يرفعه أولاً.
  /// - وإلا يسحب أحدث قيمة من `workspaces/<ws>/meta/ledger_protocol`.
  static Future<String?> syncWorkspaceProtocol(
    Repo repo, {
    required DatabaseExecutor db,
    required String backendUrl,
    required String workspaceId,
    Future<String?> Function()? idTokenProvider,
    http.Client? client,
  }) async {
    final ws = workspaceId.trim().isEmpty ? 'default' : workspaceId.trim();
    final pendingKey = 'ledger_protocol_pending_push:$ws';
    try {
      final pendingRows = await db.query(
        'sync_meta',
        columns: const ['value'],
        where: 'key = ?',
        whereArgs: [pendingKey],
        limit: 1,
      );
      if (pendingRows.isNotEmpty) {
        final pendingMode =
            normalizeLedgerProtocolMode(pendingRows.first['value']);
        if (pendingMode != null && await repo.isWorkspaceOwner()) {
          final pushRes = await pushWorkspaceProtocolToCloud(
            backendUrl: backendUrl,
            workspaceId: ws,
            mode: pendingMode,
            deviceId: repo.deviceId ?? '',
            idTokenProvider: idTokenProvider,
            client: client,
          );
          if (pushRes.pushed) {
            await db.delete(
              'sync_meta',
              where: 'key = ?',
              whereArgs: [pendingKey],
            );
            return pendingMode;
          }
          return pendingMode;
        }
      }
    } catch (_) {}

    return syncWorkspaceProtocolFromCloud(
      db: db,
      backendUrl: backendUrl,
      workspaceId: ws,
      idTokenProvider: idTokenProvider,
      client: client,
    );
  }
}
