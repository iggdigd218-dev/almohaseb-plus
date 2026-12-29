import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:sqflite/sqflite.dart';

import '../../core/database.dart';
import '../../core/diagnostic_logger.dart';
import '../repository.dart';
import 'apply_remote.dart';
import 'conflict_resolver.dart';
import 'operation.dart';

/// مخزن الحجر الصحي للعمليات المتعارضة أو الناقصة الأب (sync_quarantine).
///
/// بدل إنشاء سجلات وهمية («صنف مؤقت» / «حساب مؤقت») أو مسح/دمج الكيانات
/// تلقائياً، تُعزل العملية في هذا الجدول وتُعاد معالجتها حتمياً فور وصول
/// الأب الحقيقي أو بتدخل المدير السيادي.
class SyncQuarantineStore {
  SyncQuarantineStore._();

  static const String kTable = 'sync_quarantine';
  static const String kReasonMissingParentFk = 'missing_parent_fk';
  static const String kReasonSovereignViolation = 'sovereign_authority_violation';
  static const String kReasonMemberItemCollision =
      'member_item_collision_owner_authority';
  static const String kReasonWorkspaceMismatch = 'workspace_mismatch';
  /// [SYN-H1] الحالة النهائية بعد تجاوز الحد الأقصى لمحاولات إعادة التشغيل.
  static const String kStatusFailedManual = 'failed_manual';
  /// [SYN-H1] الحد الأقصى لمحاولات إعادة التشغيل التلقائي قبل التحويل للمراجعة اليدوية.
  static const int kMaxReplayAttempts = 10;

  static final Expando<bool> _ensuredExecutors =
      Expando<bool>('sync_quarantine_ensured');

  static Future<void> ensureTable(DatabaseExecutor ex) async {
    if (_ensuredExecutors[ex] == true) return;
    await ex.execute('''
      CREATE TABLE IF NOT EXISTS $kTable (
        op_id                TEXT PRIMARY KEY,
        workspace_id         TEXT NOT NULL DEFAULT 'default',
        device_id            TEXT NOT NULL DEFAULT '',
        entity_type          TEXT NOT NULL,
        entity_id            TEXT NOT NULL,
        op_type              TEXT NOT NULL,
        payload              TEXT NOT NULL DEFAULT '{}',
        op_json              TEXT NOT NULL,
        reason               TEXT NOT NULL,
        missing_parent_table TEXT DEFAULT '',
        missing_parent_id    TEXT DEFAULT '',
        details              TEXT DEFAULT '',
        status               TEXT NOT NULL DEFAULT 'pending',
        attempts             INTEGER NOT NULL DEFAULT 0,
        created_at           TEXT NOT NULL,
        updated_at           TEXT NOT NULL,
        resolved_at          TEXT DEFAULT ''
      )
    ''');
    try {
      await ex.execute(
        'CREATE INDEX IF NOT EXISTS idx_quarantine_status '
        'ON $kTable(status, updated_at)',
      );
      await ex.execute(
        'CREATE INDEX IF NOT EXISTS idx_quarantine_ws '
        'ON $kTable(workspace_id, status)',
      );
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('sync_quarantine.L67', e, stackTrace: st);
    }
    _ensuredExecutors[ex] = true;
  }

  /// إدراج عملية في الحجر الصحي بشكل idempotent مع زيادة عداد المحاولات عند التكرار.
  static Future<void> quarantineOp(
    DatabaseExecutor txn, {
    required SyncOperation op,
    required String reason,
    String missingParentTable = '',
    String missingParentId = '',
    String details = '',
  }) async {
    await ensureTable(txn);
    final now = DateTime.now().toIso8601String();
    final existing = await txn.query(
      kTable,
      columns: ['attempts', 'created_at'],
      where: 'op_id = ?',
      whereArgs: [op.id],
      limit: 1,
    );
    final attempts = existing.isNotEmpty
        ? (((existing.first['attempts'] as num?)?.toInt() ?? 0) + 1)
        : 1;
    final createdAt = existing.isNotEmpty &&
            '${existing.first['created_at'] ?? ''}'.trim().isNotEmpty
        ? '${existing.first['created_at']}'
        : now;

    await txn.insert(
      kTable,
      {
        'op_id': op.id,
        'workspace_id': op.workspaceId,
        'device_id': op.deviceId,
        'entity_type': op.entityType.name,
        'entity_id': op.entityId,
        'op_type': op.opType.name,
        'payload': jsonEncode(op.payload),
        'op_json': op.toJson(),
        'reason': reason,
        'missing_parent_table': missingParentTable,
        'missing_parent_id': missingParentId,
        'details': details,
        'status': 'pending',
        'attempts': attempts,
        'created_at': createdAt,
        'updated_at': now,
        'resolved_at': '',
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  static Future<List<Map<String, Object?>>> pendingOps(
    DatabaseExecutor ex, {
    String? workspaceId,
    String? reason,
  }) async {
    await ensureTable(ex);
    final clauses = <String>["status = 'pending'"];
    final args = <Object?>[];
    if (workspaceId != null && workspaceId.trim().isNotEmpty) {
      clauses.add('workspace_id = ?');
      args.add(workspaceId.trim());
    }
    if (reason != null && reason.trim().isNotEmpty) {
      clauses.add('reason = ?');
      args.add(reason.trim());
    }
    return ex.query(
      kTable,
      where: clauses.join(' AND '),
      whereArgs: args,
      orderBy: 'created_at ASC, op_id ASC',
    );
  }

  /// يُرجع كافة سجلات الحجر الصحي النشطة (`pending` و`failed_manual`) لمنشأة محددة.
  static Future<List<Map<String, Object?>>> activeOps(
    DatabaseExecutor ex, {
    String? workspaceId,
    String? reason,
  }) async {
    await ensureTable(ex);
    final clauses = <String>["status IN ('pending', ?)"];
    final args = <Object?>[kStatusFailedManual];
    if (workspaceId != null && workspaceId.trim().isNotEmpty) {
      clauses.add('workspace_id = ?');
      args.add(workspaceId.trim());
    }
    if (reason != null && reason.trim().isNotEmpty) {
      clauses.add('reason = ?');
      args.add(reason.trim());
    }
    return ex.query(
      kTable,
      where: clauses.join(' AND '),
      whereArgs: args,
      orderBy: 'updated_at DESC, created_at DESC, op_id ASC',
    );
  }

  /// يعيد تصفير محاولات السجلات المحوّلة للمراجعة اليدوية (`failed_manual`) لتُعاد تجربتها.
  static Future<int> resetFailedManualToPending(
    DatabaseExecutor ex, {
    required String workspaceId,
  }) async {
    await ensureTable(ex);
    final now = DateTime.now().toIso8601String();
    return ex.update(
      kTable,
      {
        'status': 'pending',
        'attempts': 0,
        'updated_at': now,
      },
      where: 'workspace_id = ? AND status = ?',
      whereArgs: [workspaceId.trim(), kStatusFailedManual],
    );
  }

  /// يصرف/يغلق سجلات الحجر الصحي النشطة يدوياً بعد مراجعة المالك.
  static Future<int> dismissWorkspaceQuarantine(
    DatabaseExecutor ex, {
    required String workspaceId,
  }) async {
    await ensureTable(ex);
    final now = DateTime.now().toIso8601String();
    return ex.update(
      kTable,
      {
        'status': 'dismissed',
        'updated_at': now,
        'resolved_at': now,
      },
      where: "workspace_id = ? AND status IN ('pending', ?)",
      whereArgs: [workspaceId.trim(), kStatusFailedManual],
    );
  }

  static Future<int> countPending(
    DatabaseExecutor ex, {
    String? workspaceId,
    String? reason,
  }) async {
    try {
      await ensureTable(ex);
      final clauses = <String>["status = 'pending'"];
      final args = <Object?>[];
      if (workspaceId != null && workspaceId.trim().isNotEmpty) {
        clauses.add('workspace_id = ?');
        args.add(workspaceId.trim());
      }
      if (reason != null && reason.trim().isNotEmpty) {
        clauses.add('reason = ?');
        args.add(reason.trim());
      }
      final rows = await ex.rawQuery(
        'SELECT COUNT(*) AS c FROM $kTable WHERE ${clauses.join(' AND ')}',
        args,
      );
      return (rows.firstOrNull?['c'] as num?)?.toInt() ?? 0;
    } catch (_) {
      return 0;
    }
  }

  static Future<void> markResolved(
    DatabaseExecutor ex,
    String opId, {
    String status = 'resolved',
  }) async {
    await ensureTable(ex);
    final now = DateTime.now().toIso8601String();
    await ex.update(
      kTable,
      {
        'status': status,
        'updated_at': now,
        'resolved_at': now,
      },
      where: 'op_id = ?',
      whereArgs: [opId],
    );
  }

  static Future<void> clearWorkspace(
    DatabaseExecutor ex,
    String workspaceId,
  ) async {
    try {
      await ensureTable(ex);
      await ex.delete(
        kTable,
        where: 'workspace_id = ?',
        whereArgs: [workspaceId],
      );
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('sync_quarantine.L266', e, stackTrace: st);
    }
  }

  /// إعادة تشغيل العمليات المعزولة بسبب نقص السجل الأب (`missing_parent_fk`)
  /// تلقائياً بمجرد وصول السجل الأب الحقيقي إلى SQLite.
  static final RegExp _safeTableNameRe = RegExp(r'^[a-zA-Z_][a-zA-Z0-9_]*$');

  static Future<void> _recordReplayFailure(
    DatabaseExecutor ex,
    String opId,
    int currentAttempts,
    String error, {
    bool increment = true,
  }) async {
    final now = DateTime.now().toIso8601String();
    final nextAttempts = increment ? currentAttempts + 1 : currentAttempts;
    final exceeded = nextAttempts >= kMaxReplayAttempts;
    final detail = error.trim().length > 400
        ? '${error.trim().substring(0, 400)}...'
        : error.trim();
    try {
      await ex.update(
        kTable,
        {
          'attempts': nextAttempts,
          'details': detail,
          'updated_at': now,
          if (exceeded) 'status': kStatusFailedManual,
        },
        where: 'op_id = ?',
        whereArgs: [opId],
      );
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('sync_quarantine.L298', e, stackTrace: st);
    }
  }

  /// ملخص العمليات المعزولة النشطة بسبب نقص السجل الأب (`missing_parent_fk`).
  static Future<({int count, String sample})> pendingMissingParentSummary(
    DatabaseExecutor ex, {
    String? workspaceId,
  }) async {
    await ensureTable(ex);
    final clauses = <String>["status = 'pending'", 'reason = ?'];
    final args = <Object?>[kReasonMissingParentFk];
    if (workspaceId != null && workspaceId.trim().isNotEmpty) {
      clauses.add('workspace_id = ?');
      args.add(workspaceId.trim());
    }
    final where = clauses.join(' AND ');
    final countRows = await ex.rawQuery(
      'SELECT COUNT(*) AS c FROM $kTable WHERE $where',
      args,
    );
    final count = (countRows.firstOrNull?['c'] as num?)?.toInt() ?? 0;
    if (count == 0) return (count: 0, sample: '');
    final sampleRows = await ex.query(
      kTable,
      columns: const ['missing_parent_table', 'missing_parent_id', 'details'],
      where: where,
      whereArgs: args,
      orderBy: 'created_at ASC, op_id ASC',
      limit: 1,
    );
    final r = sampleRows.firstOrNull;
    if (r == null) return (count: count, sample: '');
    final tbl = '${r['missing_parent_table'] ?? ''}'.trim();
    final mid = '${r['missing_parent_id'] ?? ''}'.trim();
    if (tbl.isNotEmpty && mid.isNotEmpty) {
      return (count: count, sample: '$tbl:$mid');
    }
    return (count: count, sample: '${r['details'] ?? ''}'.trim());
  }

  /// عدد العمليات المعزولة حالياً بسبب غياب مرجع `warehouses`.
  static Future<int> countPendingWarehouseFk(
    DatabaseExecutor ex, {
    String? workspaceId,
  }) async {
    await ensureTable(ex);
    final clauses = <String>[
      "status = 'pending'",
      'reason = ?',
      "missing_parent_table = 'warehouses'",
    ];
    final args = <Object?>[kReasonMissingParentFk];
    if (workspaceId != null && workspaceId.trim().isNotEmpty) {
      clauses.add('workspace_id = ?');
      args.add(workspaceId.trim());
    }
    final rows = await ex.rawQuery(
      'SELECT COUNT(*) AS c FROM $kTable WHERE ${clauses.join(' AND ')}',
      args,
    );
    return (rows.firstOrNull?['c'] as num?)?.toInt() ?? 0;
  }

  static Future<int> autoReplayResolvedQuarantine(
    Repo repo, {
    String? workspaceId,
    int maxPasses = 4,
  }) async {
    final db = await repo.database;
    await ensureTable(db);
    var totalReplayed = 0;
    final resolver = ConflictResolver();
    final hasDeletedAtCache = <String, bool>{};

    for (var pass = 0; pass < maxPasses; pass++) {
      final pending = await pendingOps(
        db,
        workspaceId: workspaceId,
        reason: kReasonMissingParentFk,
      );
      if (pending.isEmpty) break;

      var passReplayed = 0;
      for (final qRow in pending) {
        final opId = '${qRow['op_id'] ?? ''}'.trim();
        final missingTable = '${qRow['missing_parent_table'] ?? ''}'.trim();
        final missingId = '${qRow['missing_parent_id'] ?? ''}'.trim();
        final opJsonRaw = '${qRow['op_json'] ?? ''}'.trim();
        final curAttempts = (qRow['attempts'] as num?)?.toInt() ?? 0;
        if (opId.isEmpty || opJsonRaw.isEmpty) continue;
        if (curAttempts >= kMaxReplayAttempts) {
          await _recordReplayFailure(
            db,
            opId,
            curAttempts,
            'Exceeded max replay attempts ($kMaxReplayAttempts)',
            increment: false,
          );
          continue;
        }

        if (missingTable.isNotEmpty &&
            missingId.isNotEmpty &&
            _safeTableNameRe.hasMatch(missingTable)) {
          try {
            var hasDeletedAt = hasDeletedAtCache[missingTable];
            if (hasDeletedAt == null) {
              final cols = await db.rawQuery('PRAGMA table_info($missingTable)');
              hasDeletedAt = cols.any((c) => c['name'] == 'deleted_at');
              hasDeletedAtCache[missingTable] = hasDeletedAt;
            }
            // [SYN-H1] التأكد أن السجل الأب موجود ونشط (غير محذوف ناعماً)
            final parentExists = await db.query(
              missingTable,
              columns: ['id'],
              where: hasDeletedAt
                  ? "id = ? AND COALESCE(TRIM(deleted_at), '') = ''"
                  : 'id = ?',
              whereArgs: [int.tryParse(missingId) ?? missingId],
              limit: 1,
            );
            if (parentExists.isEmpty) {
              continue;
            }
          } catch (e) {
            debugPrint('SyncQuarantineStore parent check error: $e');
          }
        }

        final SyncOperation op;
        try {
          op = SyncOperation.fromJson(opJsonRaw);
        } catch (e) {
          debugPrint('SyncQuarantineStore decode error for $opId: $e');
          await _recordReplayFailure(db, opId, curAttempts, 'decode_error: $e');
          continue;
        }

        try {
          var alreadyExisted = false;
          final applied = await db.transaction((txn) async {
            final already = await txn.query(
              'operations',
              columns: ['id'],
              where: 'id = ?',
              whereArgs: [op.id],
              limit: 1,
            );
            if (already.isNotEmpty) {
              alreadyExisted = true;
              await markResolved(txn, op.id);
              return false;
            }
            final ok = await repo.applyRemoteOperation(txn, op, resolver);
            if (ok) {
              await markResolved(txn, op.id);
            }
            return ok;
          });
          if (applied) {
            passReplayed++;
            totalReplayed++;
          } else if (!alreadyExisted) {
            // قد يكون applyRemoteOperation قد أعاد العزل وزاد attempts وحدّث details تلقائياً
            final refreshed = await db.query(
              kTable,
              columns: ['attempts', 'details'],
              where: 'op_id = ?',
              whereArgs: [opId],
              limit: 1,
            );
            final latestAttempts =
                (refreshed.firstOrNull?['attempts'] as num?)?.toInt() ??
                    curAttempts;
            final existingDetails =
                '${refreshed.firstOrNull?['details'] ?? ''}'.trim();
            final alreadyBumped = latestAttempts > curAttempts;
            await _recordReplayFailure(
              db,
              opId,
              latestAttempts,
              alreadyBumped && existingDetails.isNotEmpty
                  ? existingDetails
                  : 'replay_returned_false',
              increment: !alreadyBumped,
            );
          }
        } catch (e) {
          debugPrint('SyncQuarantineStore replay error for $opId: $e');
          await _recordReplayFailure(db, opId, curAttempts, 'replay_error: $e');
        }
      }
      if (passReplayed == 0) break;
    }
    return totalReplayed;
  }

  /// جولة تعافٍ كاملة للعمليات المعزولة بسبب `missing_parent_fk`:
  /// 1) للمالك فقط (عند الطلب): ضمان مزامنة المخزن الرئيسي الحتمي.
  /// 2) معالجة العمليات المعزولة على `warehouses` عند وجود مخزن رئيسي وحيد نشط.
  /// 3) إعادة تشغيل السلاسل التابعة (مثل `cashboxMove` المعلّق على `tx`) في نفس الجولة.
  /// عدد العمليات المعزولة حالياً بسبب `missing_parent_fk` على جدول `cashboxes`.
  static Future<int> countPendingCashboxFk(
    DatabaseExecutor db, {
    required String workspaceId,
  }) async {
    await ensureTable(db);
    final rows = await db.rawQuery(
      '''
      SELECT COUNT(*) AS c
      FROM $kTable
      WHERE workspace_id = ?
        AND status = 'pending'
        AND reason = ?
        AND missing_parent_table = 'cashboxes'
      ''',
      [workspaceId, kReasonMissingParentFk],
    );
    return (rows.firstOrNull?['c'] as num?)?.toInt() ?? 0;
  }

  static Future<({
    int healedWarehouses,
    int healedCashboxes,
    int replayedOps,
    int remainingMissingParent,
    String remainingDetails,
  })> healAndReplayMissingParentOps(
    Repo repo, {
    String? workspaceId,
    bool ensureCanonicalWarehouse = true,
  }) async {
    final db = await repo.database;
    await ensureTable(db);
    final ws = (workspaceId ?? repo.requireWorkspaceId).trim();
    final effectiveWs = ws.isEmpty ? 'default' : ws;

    final pendingWhCount = await countPendingWarehouseFk(
      db,
      workspaceId: effectiveWs,
    );
    final pendingCbCount = await countPendingCashboxFk(
      db,
      workspaceId: effectiveWs,
    );
    final isMember = await AppDatabase.isMemberWorkspace(db);
    if (ensureCanonicalWarehouse && pendingWhCount > 0 && !isMember) {
      await repo.ensureCanonicalMainWarehouseSynced();
    }
    if (ensureCanonicalWarehouse && pendingCbCount > 0 && !isMember) {
      await repo.ensureCanonicalMainCashboxSynced();
    }

    var healedWarehouses = 0;
    if (pendingWhCount > 0) {
      final resolver = ConflictResolver();
      healedWarehouses = await db.transaction((txn) async {
        return healDuplicateMainWarehouseQuarantine(
          txn,
          workspaceId: effectiveWs,
          applyOp: (op) => repo.applyRemoteOperation(txn, op, resolver),
        );
      });
    }

    var healedCashboxes = 0;
    if (pendingCbCount > 0) {
      final resolver = ConflictResolver();
      healedCashboxes = await db.transaction((txn) async {
        return healDuplicateMainCashboxQuarantine(
          txn,
          workspaceId: effectiveWs,
          applyOp: (op) => repo.applyRemoteOperation(txn, op, resolver),
        );
      });
    }

    final replayedOps = await autoReplayResolvedQuarantine(
      repo,
      workspaceId: effectiveWs,
    );

    final remaining = await pendingMissingParentSummary(
      db,
      workspaceId: effectiveWs,
    );
    return (
      healedWarehouses: healedWarehouses,
      healedCashboxes: healedCashboxes,
      replayedOps: replayedOps,
      remainingMissingParent: remaining.count,
      remainingDetails: remaining.sample,
    );
  }

  /// [Phase 3] تعافي آمن ومُدقَّق للعمليات القديمة المعزولة بسبب `missing_parent_fk` على جدول `warehouses`.
  /// - لا يُعيد ربط العملية بالمخزن الرئيسي الموحّد إلا إذا كان هناك مخزن رئيسي نشط واحد للمنشأة
  ///   (أو كان المعرّف المفقود ناتجاً عن مخزن رئيسي محلي مكرر قديم غير موجود في `warehouses`).
  /// - يكتب أثر التدقيق الصريح `healed_wh:<old>-><new>` داخل حقل `details` ولا يغيّر الحالة إلى
  ///   `resolved` إلا بعد نجاح التطبيق الفعلي أو ثبوت تطبيق العملية مسبقاً في `operations`.
  static Future<int> healDuplicateMainWarehouseQuarantine(
    DatabaseExecutor txn, {
    required String workspaceId,
    required Future<bool> Function(SyncOperation op) applyOp,
    bool allowSingleActiveMainRemap = true,
  }) async {
    await ensureTable(txn);
    final ws = workspaceId.trim().isEmpty ? 'default' : workspaceId.trim();
    final activeWarehouses = await txn.query(
      'warehouses',
      columns: const ['id', 'code', 'is_default'],
      where: "workspace_id = ? AND COALESCE(TRIM(deleted_at), '') = ''",
      whereArgs: [ws],
      orderBy: 'is_default DESC, id ASC',
    );
    if (activeWarehouses.isEmpty) return 0;

    final deterministicId = AppDatabase.canonicalMainWarehouseIdForWorkspace(ws);
    final canonicalRow = activeWarehouses.firstWhere(
      (r) => (r['id'] as num?)?.toInt() == deterministicId,
      orElse: () => activeWarehouses.firstWhere(
        (r) =>
            ((r['is_default'] as num?)?.toInt() ?? 0) == 1 ||
            '${r['code'] ?? ''}'.trim().toUpperCase() == 'MAIN',
        orElse: () => activeWarehouses.first,
      ),
    );
    final canonicalId = (canonicalRow['id'] as num?)?.toInt();
    if (canonicalId == null || canonicalId <= 0) return 0;

    final legacyWhSet = await AppDatabase.legacyMainWarehouseIds(txn, ws);
    final hasOnlyOneActiveWh = activeWarehouses.length == 1;
    final rows = await txn.query(
      kTable,
      where:
          "workspace_id = ? AND status = 'pending' AND reason = ? AND missing_parent_table = 'warehouses'",
      whereArgs: [ws, kReasonMissingParentFk],
      orderBy: '''
        CASE entity_type
          WHEN 'tx' THEN 1
          WHEN 'stockMove' THEN 2
          WHEN 'warehouseStock' THEN 3
          ELSE 4
        END ASC,
        created_at ASC,
        op_id ASC
      ''',
    );
    var healed = 0;
    for (final r in rows) {
      final opId = '${r['op_id'] ?? ''}'.trim();
      final missingWhId = '${r['missing_parent_id'] ?? ''}'.trim();
      final opJsonRaw = '${r['op_json'] ?? ''}'.trim();
      if (opId.isEmpty || opJsonRaw.isEmpty) continue;

      final already = await txn.query(
        'operations',
        columns: const ['id'],
        where: 'id = ?',
        whereArgs: [opId],
        limit: 1,
      );
      if (already.isNotEmpty) {
        await markResolved(txn, opId);
        healed++;
        continue;
      }

      final SyncOperation originalOp;
      try {
        originalOp = SyncOperation.fromJson(opJsonRaw);
      } catch (e, st) {
        DiagnosticLogger.instance.recordError(
          'sync_quarantine.heal_decode',
          e,
          stackTrace: st,
        );
        continue;
      }
      final existingWhCode =
          '${originalOp.payload['warehouse_code'] ?? originalOp.payload['code'] ?? ''}'
              .trim()
              .toUpperCase();
      final missingIdInt = int.tryParse(missingWhId);
      final isLegacyMainId = missingIdInt != null &&
          missingIdInt > 0 &&
          (missingIdInt <= 1000 || legacyWhSet.contains(missingIdInt));
      final looksExplicitlyMain = existingWhCode == 'MAIN' ||
          existingWhCode == 'WH-01' ||
          missingWhId.isEmpty ||
          missingWhId == '0' ||
          isLegacyMainId;
      if (!hasOnlyOneActiveWh && !looksExplicitlyMain) continue;
      if (hasOnlyOneActiveWh &&
          !allowSingleActiveMainRemap &&
          !looksExplicitlyMain) {
        continue;
      }

      final healedPayload = Map<String, Object?>.from(originalOp.payload)
        ..['warehouse_id'] = canonicalId
        ..['__healed_from_wh_id'] = missingWhId;
      final healedOp = SyncOperation(
        id: originalOp.id,
        deviceId: originalOp.deviceId,
        workspaceId: originalOp.workspaceId,
        userId: originalOp.userId,
        entityType: originalOp.entityType,
        entityId: originalOp.entityId,
        opType: originalOp.opType,
        version: originalOp.version,
        parentOpId: originalOp.parentOpId,
        payload: healedPayload,
        deviceTime: originalOp.deviceTime,
        serverTime: originalOp.serverTime,
        timestamp: originalOp.timestamp,
        isSynced: originalOp.isSynced,
      );

      final ok = await applyOp(healedOp);
      if (ok) {
        final now = DateTime.now().toIso8601String();
        final prevDetails = '${r['details'] ?? ''}'.trim();
        final audit = 'healed_wh:$missingWhId->$canonicalId';
        final nextDetails =
            prevDetails.isEmpty ? audit : '$prevDetails | $audit';
        await txn.update(
          kTable,
          {
            'status': 'resolved',
            'details': nextDetails,
            'updated_at': now,
            'resolved_at': now,
          },
          where: 'op_id = ?',
          whereArgs: [opId],
        );
        healed++;
      }
    }
    return healed;
  }

  /// تعافي آمن ومُدقَّق للعمليات المعزولة بسبب `missing_parent_fk` على جدول `cashboxes`
  /// (مثل حركات الصندوق `cashbox_moves` والفواتير المرجعية `cashbox_id IN (1, 2, 3)`).
  static Future<int> healDuplicateMainCashboxQuarantine(
    DatabaseExecutor txn, {
    required String workspaceId,
    required Future<bool> Function(SyncOperation op) applyOp,
    bool allowSingleActiveMainRemap = true,
  }) async {
    await ensureTable(txn);
    final ws = workspaceId.trim().isEmpty ? 'default' : workspaceId.trim();
    final activeCashboxes = await txn.query(
      'cashboxes',
      columns: const ['id', 'kind', 'is_main'],
      where: "workspace_id = ? AND COALESCE(TRIM(deleted_at), '') = ''",
      whereArgs: [ws],
      orderBy: 'is_main DESC, id ASC',
    );
    if (activeCashboxes.isEmpty) return 0;

    final deterministicId = AppDatabase.canonicalMainCashboxIdForWorkspace(ws);
    final canonicalRow = activeCashboxes.firstWhere(
      (r) => (r['id'] as num?)?.toInt() == deterministicId,
      orElse: () => activeCashboxes.firstWhere(
        (r) =>
            ((r['is_main'] as num?)?.toInt() ?? 0) == 1 ||
            '${r['kind'] ?? ''}'.trim().toLowerCase() == 'main',
        orElse: () => activeCashboxes.first,
      ),
    );
    final canonicalId = (canonicalRow['id'] as num?)?.toInt();
    if (canonicalId == null || canonicalId <= 0) return 0;

    final legacyCbSet = await AppDatabase.legacyMainCashboxIds(txn, ws);
    final hasOnlyOneActiveCb = activeCashboxes.length == 1;
    final rows = await txn.query(
      kTable,
      where:
          "workspace_id = ? AND status = 'pending' AND reason = ? AND missing_parent_table = 'cashboxes'",
      whereArgs: [ws, kReasonMissingParentFk],
      orderBy: '''
        CASE entity_type
          WHEN 'tx' THEN 1
          WHEN 'voucher' THEN 2
          WHEN 'workShift' THEN 3
          WHEN 'cashboxMove' THEN 4
          WHEN 'employeeLedger' THEN 5
          ELSE 6
        END ASC,
        created_at ASC,
        op_id ASC
      ''',
    );
    var healed = 0;
    for (final r in rows) {
      final opId = '${r['op_id'] ?? ''}'.trim();
      final missingCbId = '${r['missing_parent_id'] ?? ''}'.trim();
      final opJsonRaw = '${r['op_json'] ?? ''}'.trim();
      if (opId.isEmpty || opJsonRaw.isEmpty) continue;

      final already = await txn.query(
        'operations',
        columns: const ['id'],
        where: 'id = ?',
        whereArgs: [opId],
        limit: 1,
      );
      if (already.isNotEmpty) {
        await markResolved(txn, opId);
        healed++;
        continue;
      }

      final SyncOperation originalOp;
      try {
        originalOp = SyncOperation.fromJson(opJsonRaw);
      } catch (e, st) {
        DiagnosticLogger.instance.recordError(
          'sync_quarantine.heal_cb_decode',
          e,
          stackTrace: st,
        );
        continue;
      }
      final missingIdInt = int.tryParse(missingCbId);
      final isLegacyMainId = missingIdInt != null &&
          missingIdInt > 0 &&
          (missingIdInt <= 1000 || legacyCbSet.contains(missingIdInt));
      final looksExplicitlyMain = missingCbId.isEmpty ||
          missingCbId == '0' ||
          isLegacyMainId;
      if (!hasOnlyOneActiveCb && !looksExplicitlyMain) continue;
      if (hasOnlyOneActiveCb &&
          !allowSingleActiveMainRemap &&
          !looksExplicitlyMain) {
        continue;
      }

      final healedPayload = Map<String, Object?>.from(originalOp.payload)
        ..['cashbox_id'] = canonicalId
        ..['__healed_from_cb_id'] = missingCbId;
      final healedOp = SyncOperation(
        id: originalOp.id,
        deviceId: originalOp.deviceId,
        workspaceId: originalOp.workspaceId,
        userId: originalOp.userId,
        entityType: originalOp.entityType,
        entityId: originalOp.entityId,
        opType: originalOp.opType,
        version: originalOp.version,
        parentOpId: originalOp.parentOpId,
        payload: healedPayload,
        deviceTime: originalOp.deviceTime,
        serverTime: originalOp.serverTime,
        timestamp: originalOp.timestamp,
        isSynced: originalOp.isSynced,
      );

      final ok = await applyOp(healedOp);
      if (ok) {
        final now = DateTime.now().toIso8601String();
        final prevDetails = '${r['details'] ?? ''}'.trim();
        final audit = 'healed_cb:$missingCbId->$canonicalId';
        final nextDetails =
            prevDetails.isEmpty ? audit : '$prevDetails | $audit';
        await txn.update(
          kTable,
          {
            'status': 'resolved',
            'details': nextDetails,
            'updated_at': now,
            'resolved_at': now,
          },
          where: 'op_id = ?',
          whereArgs: [opId],
        );
        healed++;
      }
    }
    return healed;
  }
}

/// حارس السيادة: يمنع أي جهاز فرعي (عضو) من تعديل المستخدمين أو الصلاحيات أو
/// إعدادات هوية المنشأة السيادية الخاصة بالمالك.
class SovereignAuthorityGuard {
  SovereignAuthorityGuard._();

  static const Set<String> sovereignOrgSettingKeys = {
    'managerName',
    'profile.owner_name',
    'ownerDeviceId',
    'creatorDeviceId',
    'owner_email',
    'admin_pin',
    'auth_pin',
    'workspace_license',
    'subscription_tier',
  };

  /// تحديد ما إذا كانت العملية تمس صلاحيات أو هوية سيادية للمنشأة.
  static bool isSovereignMutation(SyncOperation op) {
    if (op.entityType == EntityKind.user ||
        op.entityType == EntityKind.userPermission) {
      return true;
    }
    if (op.entityType == EntityKind.setting &&
        sovereignOrgSettingKeys.contains(op.entityId)) {
      return true;
    }
    return false;
  }

  /// التحقق مما إذا كان الجهاز المرسل يملك صلاحية السيادة.
  static Future<bool> isSenderAuthorizedOwner(
    DatabaseExecutor txn,
    SyncOperation op, {
    String? ownDeviceId,
  }) async {
    final senderId = op.deviceId.trim();
    if (senderId.isEmpty) return false;

    String ownerMetaId = '';
    String wsMode = '';
    String creatorId = '';
    final coOwnerDevIds = <String>{};
    try {
      final metaRows = await txn.query(
        'sync_meta',
        columns: ['key', 'value'],
        where: "key IN ('ownerDeviceId', 'workspaceMode', 'coOwnerDeviceIds')",
      );
      for (final r in metaRows) {
        final k = '${r['key'] ?? ''}'.trim();
        final v = '${r['value'] ?? ''}'.trim();
        if (k == 'ownerDeviceId') ownerMetaId = v;
        if (k == 'workspaceMode') wsMode = v;
        if (k == 'coOwnerDeviceIds' && v.isNotEmpty) {
          for (final id in v.split(',')) {
            final t = id.trim();
            if (t.isNotEmpty) coOwnerDevIds.add(t);
          }
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('sync_quarantine.L944', e, stackTrace: st);
    }
    try {
      final stRows = await txn.query(
        'settings',
        columns: ['value'],
        where: "key = 'creatorDeviceId'",
        limit: 1,
      );
      if (stRows.isNotEmpty) {
        creatorId = '${stRows.first['value'] ?? ''}'.trim();
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('sync_quarantine.L955', e, stackTrace: st);
    }

    final ownerDevIds = <String>{...coOwnerDevIds};
    bool senderKnownNonOwner = false;
    bool senderKnownOwner = coOwnerDevIds.contains(senderId);
    try {
      final devs = await txn.query(
        'devices',
        columns: ['id', 'is_owner'],
      );
      for (final d in devs) {
        final dId = '${d['id'] ?? ''}'.trim();
        final effectiveOwner = (((d['is_owner'] as num?)?.toInt() ?? 0) == 1) ||
            coOwnerDevIds.contains(dId);
        if (effectiveOwner && dId.isNotEmpty) {
          ownerDevIds.add(dId);
        }
        if (dId == senderId) {
          if (effectiveOwner) {
            senderKnownOwner = true;
          } else {
            senderKnownNonOwner = true;
          }
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('sync_quarantine.devicesLookup', e, stackTrace: st);
    }

    // نعتمد حصرياً على ملكية الجهاز الموثّقة (coOwnerDeviceIds / ownerDeviceId / creatorId)
    // ويُحظر تماماً الاعتماد على devices.user_id أو users.role/email لمنع تزوير user_id من /roster.
    if (senderKnownNonOwner && !senderKnownOwner) {
      if ((ownerMetaId.isNotEmpty && senderId == ownerMetaId) ||
          (creatorId.isNotEmpty && senderId == creatorId)) {
        senderKnownOwner = true;
        senderKnownNonOwner = false;
      }
    }

    if (senderKnownNonOwner) {
      return false;
    }
    if (senderKnownOwner) {
      return true;
    }

    final localId = (ownDeviceId ?? '').trim();
    final localIsHostOrOwner = wsMode == 'host' ||
        (localId.isNotEmpty &&
            (ownerDevIds.contains(localId) || ownerMetaId == localId));

    // إذا كان هذا الجهاز هو المالك أو المضيف، يُحظر أي طرف آخر غير مسجل كمالك أو مالك شريك موثق.
    if (localIsHostOrOwner) {
      return senderId == localId ||
          ownerDevIds.contains(senderId) ||
          (ownerMetaId.isNotEmpty && senderId == ownerMetaId);
    }

    // إذا كانت المنشأة تعرف مالكها مسبقاً (ownerDeviceId / creatorDeviceId / devices.is_owner=1 / coOwnerDeviceIds)
    if (ownerMetaId.isNotEmpty ||
        creatorId.isNotEmpty ||
        ownerDevIds.isNotEmpty) {
      if (ownerDevIds.contains(senderId)) return true;
      if (ownerMetaId.isNotEmpty && senderId == ownerMetaId) return true;
      if (creatorId.isNotEmpty && senderId == creatorId) return true;
      return false;
    }

    // في وضع العضو الصريح دون سجل مالك معروف محلياً: نغلق الباب أمام الكتابات السيادية المجهولة.
    if (wsMode == 'member') {
      return false;
    }

    // في الوضع المستقل الصرف بلا أي أجهزة أخرى مسجلة (مثل اختبارات الوحدات المعزولة)
    return true;
  }

  /// هل تحمل العملية أعلام تجاوز حساسة للمخزون؟ (تُحصر بالمالك فقط).
  static bool hasInventoryBypassFlags(SyncOperation op) {
    final p = op.payload;
    return p['__from_baseline'] == 1 ||
        p['__from_baseline'] == true ||
        p['__from_repair'] == 1 ||
        p['__from_repair'] == true ||
        p['__no_stock_delta'] == 1 ||
        p['__no_stock_delta'] == true;
  }

  /// هل تمسّ العملية كيانات أو تعديلات مخزنية مقيدة بصلاحية `manage_warehouses`؟
  /// (المخازن، التحويلات المخزنية، قيود التسوية `adjust`، أو تعديل `warehouse_stocks` المباشر).
  static bool isWarehousePrivilegeMutation(SyncOperation op) {
    if (op.entityType == EntityKind.warehouse ||
        op.entityType == EntityKind.warehouseTransfer ||
        op.entityType == EntityKind.warehouseStock) {
      // لا نثق بأعلام العميل (`__from_stock_move` / `__from_warehouse_transfer` / `__is_wh_seed`)
      // كإعفاء أعمى — كل عملية `warehouseStock` تخضع للتحقق الفعلي من السجل الأم داخل قاعدة البيانات.
      return true;
    }
    if (op.entityType == EntityKind.stockMove) {
      final kind = '${op.payload['kind'] ?? ''}'.trim().toLowerCase();
      if (kind == 'adjust') return true;
    }
    return false;
  }

  /// يتحقق فعلياً داخل قاعدة البيانات من أن عملية `warehouseStock` مشتقة من حركة أم موثقة
  /// (وليس مجرد علم مزوّر أرسله العميل):
  ///   - `__from_stock_move`: يجب أن يوجد صف غير محذوف في `stock_moves` بنفس `id` و`workspace_id`
  ///     و`item_id` و`warehouse_id`، وألا يكون `kind = 'adjust'` لغير مصرح له.
  ///   - `__from_stock_move_delete`: يجب أن يوجد صف محذوف ناعماً (`deleted_at != ''`) في `stock_moves`
  ///     بنفس `id` و`item_id` و`warehouse_id`.
  ///   - `__from_warehouse_transfer`: يجب أن يوجد صف غير محذوف في `warehouse_transfers` بنفس `id`،
  ///     مع بقاء التحويلات مقيدة بصلاحية `manage_warehouses` (لا إعفاء لغير المخوّل).
  ///   - `__is_wh_seed`: مرفوض تماماً من غير المالك، ولا يُمرّر للمالك إلا عند عدم وجود صف مسبق لنفس الزوج.
  static Future<bool> verifyWarehouseStockDerivationInDb(
    DatabaseExecutor txn,
    SyncOperation op,
  ) async {
    if (op.entityType != EntityKind.warehouseStock) return false;
    final p = op.payload;
    final ws = op.workspaceId.trim().isEmpty ? 'default' : op.workspaceId.trim();
    final itemId = (p['item_id'] as num?)?.toInt();
    final whId = (p['warehouse_id'] as num?)?.toInt();
    if (itemId == null || itemId <= 0 || whId == null || whId <= 0) {
      return false;
    }

    final fromMove = p['__from_stock_move'];
    if (fromMove != null) {
      final moveId = fromMove is num
          ? fromMove.toInt()
          : int.tryParse('$fromMove'.trim());
      if (moveId == null || moveId <= 0) return false;
      final rows = await txn.query(
        'stock_moves',
        columns: const ['id', 'kind', 'item_id', 'warehouse_id', 'deleted_at'],
        where:
            "id = ? AND COALESCE(NULLIF(TRIM(workspace_id), ''), 'default') = ?",
        whereArgs: [moveId, ws],
        limit: 1,
      );
      if (rows.isEmpty) return false;
      final r = rows.first;
      if ('${r['deleted_at'] ?? ''}'.trim().isNotEmpty) return false;
      if ((r['item_id'] as num?)?.toInt() != itemId) return false;
      final moveWhId = (r['warehouse_id'] as num?)?.toInt();
      if (moveWhId != null && moveWhId > 0 && moveWhId != whId) return false;
      final kind = '${r['kind'] ?? ''}'.trim().toLowerCase();
      // قيود التسوية adjust تتطلب صلاحية manage_warehouses صراحةً ولا تُعفى عبر الاشتقاق.
      if (kind == 'adjust') return false;
      return true;
    }

    final fromMoveDel = p['__from_stock_move_delete'];
    if (fromMoveDel != null) {
      final moveId = fromMoveDel is num
          ? fromMoveDel.toInt()
          : int.tryParse('$fromMoveDel'.trim());
      if (moveId == null || moveId <= 0) return false;
      final rows = await txn.query(
        'stock_moves',
        columns: const ['id', 'kind', 'item_id', 'warehouse_id', 'deleted_at'],
        where:
            "id = ? AND COALESCE(NULLIF(TRIM(workspace_id), ''), 'default') = ?",
        whereArgs: [moveId, ws],
        limit: 1,
      );
      if (rows.isEmpty) return false;
      final r = rows.first;
      if ('${r['deleted_at'] ?? ''}'.trim().isEmpty) return false;
      if ((r['item_id'] as num?)?.toInt() != itemId) return false;
      final moveWhId = (r['warehouse_id'] as num?)?.toInt();
      if (moveWhId != null && moveWhId > 0 && moveWhId != whId) return false;
      final kind = '${r['kind'] ?? ''}'.trim().toLowerCase();
      if (kind == 'adjust') return false;
      return true;
    }

    // `__from_warehouse_transfer` و `__is_wh_seed` لا تُعفى إطلاقاً لغير المالك/المخوّل.
    return false;
  }

  /// التحقق من صلاحية المرسل لتنفيذ عمليات المخازن أو أعلام التجاوز السيادية:
  /// - أعلام التجاوز (`__from_baseline` / `__from_repair` / `__no_stock_delta`): المالك فقط.
  /// - عمليات `warehouse` / `warehouse_transfer` / `adjust` / `warehouse_stocks` المباشر:
  ///   المالك، أو مستخدم نشط مرتبط بجهاز المرسل ويملك `manage_warehouses` صراحةً.
  static Future<bool> isSenderAuthorizedForWarehouse(
    DatabaseExecutor txn,
    SyncOperation op, {
    String? ownDeviceId,
  }) async {
    final ownerOk = await isSenderAuthorizedOwner(
      txn,
      op,
      ownDeviceId: ownDeviceId,
    );
    if (ownerOk) return true;

    final senderId = op.deviceId.trim();
    if (senderId.isEmpty) return false;
    try {
      String ownerMetaId = '';
      final coOwnerDevIds = <String>{};
      final metaRows = await txn.query(
        'sync_meta',
        columns: const ['key', 'value'],
        where: "key IN ('ownerDeviceId', 'coOwnerDeviceIds')",
      );
      for (final r in metaRows) {
        final k = '${r['key'] ?? ''}'.trim();
        final v = '${r['value'] ?? ''}'.trim();
        if (k == 'ownerDeviceId') ownerMetaId = v;
        if (k == 'coOwnerDeviceIds' && v.isNotEmpty) {
          for (final id in v.split(',')) {
            final t = id.trim();
            if (t.isNotEmpty) coOwnerDevIds.add(t);
          }
        }
      }

      final devRows = await txn.query(
        'devices',
        columns: const ['user_id', 'is_owner', 'revoked_at', 'expelled_at'],
        where: 'id = ?',
        whereArgs: [senderId],
        limit: 1,
      );

      if (devRows.isEmpty) {
        // في المساحات المقترنة فعلياً (حيث ownerDeviceId معرّف صراحةً) نُغلق الباب أمام أي جهاز مجهول.
        // أما في المساحات المستقلة غير المقترنة / بيئات الاختبار المعزولة دون ownerDeviceId فنسمح بالعملية.
        return ownerMetaId.isEmpty;
      }

      final dev = devRows.first;
      if ('${dev['revoked_at'] ?? ''}'.trim().isNotEmpty ||
          '${dev['expelled_at'] ?? ''}'.trim().isNotEmpty) {
        return false;
      }
      final isOwnerDev = (((dev['is_owner'] as num?)?.toInt() ?? 0) == 1) ||
          coOwnerDevIds.contains(senderId) ||
          (ownerMetaId.isNotEmpty && senderId == ownerMetaId);
      if (isOwnerDev) return true;

      // أعلام التجاوز السيادية محصورة بالمالك فقط ولا تُمنح لأي عضو.
      if (hasInventoryBypassFlags(op)) return false;

      final userId = (dev['user_id'] as num?)?.toInt();
      if (userId == null) return false;
      final uRows = await txn.query(
        'users',
        columns: const ['permissions', 'active', 'deleted_at'],
        where: 'id = ?',
        whereArgs: [userId],
        limit: 1,
      );
      if (uRows.isEmpty) return false;
      final u = uRows.first;
      if (((u['active'] as num?)?.toInt() ?? 1) != 1 ||
          '${u['deleted_at'] ?? ''}'.trim().isNotEmpty) {
        return false;
      }
      final rawPerms = '${u['permissions'] ?? ''}'.trim();
      if (rawPerms.isEmpty) return false;
      if (rawPerms.startsWith('{')) {
        try {
          final decoded = jsonDecode(rawPerms);
          if (decoded is Map) {
            return decoded['manage_warehouses'] == true ||
                decoded['manage_warehouses'] == 1;
          }
        } catch (e, st) {
          DiagnosticLogger.instance.recordError(
            'sync_quarantine.parseWarehousePermissionsJson',
            e,
            stackTrace: st,
          );
          return false;
        }
      }
      final perms = rawPerms
          .split(',')
          .map((e) => e.trim())
          .where((e) => e.isNotEmpty)
          .toSet();
      return perms.contains('manage_warehouses');
    } catch (e, st) {
      DiagnosticLogger.instance.recordError(
        'sync_quarantine.isSenderAuthorizedForWarehouse',
        e,
        stackTrace: st,
      );
      return false;
    }
  }
}
