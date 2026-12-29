// إدارة صف المزامنة (sync_queue).
// لا تقوم هذه الطبقة بأي اتصال شبكة فعلي — فقط تدير حالات الصفوف
// وجدولة إعادة المحاولة مع backoff متزايد.
import 'dart:convert';
import 'dart:math';

import 'package:sqflite/sqflite.dart';

import 'operation.dart';

import '../../core/diagnostic_logger.dart';
class QueueItem {
  final int id;
  final String operationId;
  final SyncStatus status;
  final String target;
  final int attempts;
  final String lastError;
  final DateTime? nextTryAt;
  final DateTime createdAt;
  final DateTime updatedAt;

  const QueueItem({
    required this.id,
    required this.operationId,
    required this.status,
    required this.target,
    required this.attempts,
    required this.lastError,
    required this.nextTryAt,
    required this.createdAt,
    required this.updatedAt,
  });
}

class SyncQueueOps {
  final Database db;
  SyncQueueOps(this.db);

  Future<int> enqueue(
    String operationId, {
    String target = SyncTarget.cloud,
  }) async {
    final now = DateTime.now().toIso8601String();
    // idempotent: إن كان الصف موجودًا للعملية والهدف فلا تكرره.
    final existing = await db.query(
      'sync_queue',
      where: 'operation_id = ? AND target = ?',
      whereArgs: [operationId, target],
      limit: 1,
    );
    if (existing.isNotEmpty) return existing.first['id'] as int;
    return db.insert('sync_queue', {
      'operation_id': operationId,
      'status': SyncStatus.pending.name,
      'target': target,
      'attempts': 0,
      'last_error': '',
      'next_try_at': '',
      'created_at': now,
      'updated_at': now,
    });
  }

  Future<void> markSyncing(int id) async {
    await db.update(
      'sync_queue',
      {
        'status': SyncStatus.syncing.name,
        'attempts': (await _incAttempts(id)),
        'updated_at': DateTime.now().toIso8601String(),
      },
      where: 'id = ?',
      whereArgs: [id],
    );
  }

/// [Phase 3] وسم دفعة كاملة من الصفوف كـ `syncing` داخل معاملة قصيرة واحدة
  /// لتقليل تنافس قفل SQLite قبل تحرير القفل تماماً أثناء نداء الشبكة.
  Future<void> markSyncingBatch(List<int> ids) async {
    if (ids.isEmpty) return;
    final now = DateTime.now().toIso8601String();
    final placeholders = List.filled(ids.length, '?').join(',');
    await db.transaction((txn) async {
      await txn.rawUpdate(
        'UPDATE sync_queue '
        'SET status = ?, attempts = COALESCE(attempts, 0) + 1, updated_at = ? '
        'WHERE id IN ($placeholders)',
        [SyncStatus.syncing.name, now, ...ids],
      );
    });
  }

  /// [Phase 3] وسم دفعة كاملة من الصفوف كـ `synced` وتحديث `operations.synced`
  /// داخل معاملة قصيرة واحدة بعد اكتمال نداء الشبكة.
  Future<void> markSyncedBatch(
    List<int> ids, {
    List<String> syncedTxEntityIds = const [],
  }) async {
    if (ids.isEmpty && syncedTxEntityIds.isEmpty) return;
    final now = DateTime.now().toIso8601String();
    await db.transaction((txn) async {
      if (ids.isNotEmpty) {
        final placeholders = List.filled(ids.length, '?').join(',');
        final rows = await txn.query(
          'sync_queue',
          columns: const ['operation_id'],
          where: 'id IN ($placeholders)',
          whereArgs: ids,
        );
        await txn.rawUpdate(
          'UPDATE sync_queue '
          'SET status = ?, last_error = ?, next_try_at = ?, updated_at = ? '
          'WHERE id IN ($placeholders)',
          [SyncStatus.synced.name, '', '', now, ...ids],
        );
        final opIds = <String>[
          for (final r in rows)
            if ('${r['operation_id'] ?? ''}'.isNotEmpty)
              '${r['operation_id']}',
        ];
        if (opIds.isNotEmpty) {
          final opPh = List.filled(opIds.length, '?').join(',');
          try {
            await txn.rawUpdate(
              'UPDATE operations SET synced = 1, is_synced = 1 WHERE id IN ($opPh)',
              opIds,
            );
          } on DatabaseException catch (_) {
            try {
              await txn.rawUpdate(
                'UPDATE operations SET synced = 1 WHERE id IN ($opPh)',
                opIds,
              );
            } catch (e, st) {
              DiagnosticLogger.instance.recordError('sync_queue.L134', e, stackTrace: st);
            }
          }
        }
      }
      if (syncedTxEntityIds.isNotEmpty) {
        final txPh = List.filled(syncedTxEntityIds.length, '?').join(',');
        try {
          await txn.rawUpdate(
            "UPDATE transactions SET sync_state = 'synced' WHERE id IN ($txPh)",
            syncedTxEntityIds,
          );
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('sync_queue.L145', e, stackTrace: st);
        }
      }
    });
  }

  /// [Phase 3] تسجيل فشل دفعة من الصفوف مع backoff وتحديث `transactions.sync_state`
  /// داخل معاملة قصيرة واحدة بعد اكتمال نداء الشبكة.
  Future<void> markFailedBatch(
    List<({int id, Object error})> items, {
    List<String> failedTxEntityIds = const [],
  }) async {
    if (items.isEmpty && failedTxEntityIds.isEmpty) return;
    final now = DateTime.now();
    final nowIso = now.toIso8601String();
    await db.transaction((txn) async {
      if (items.isNotEmpty) {
        final ids = [for (final it in items) it.id];
        final placeholders = List.filled(ids.length, '?').join(',');
        final rows = await txn.query(
          'sync_queue',
          columns: const ['id', 'attempts'],
          where: 'id IN ($placeholders)',
          whereArgs: ids,
        );
        final attemptsById = <int, int>{
          for (final r in rows)
            (r['id'] as num).toInt(): max(1, (r['attempts'] as int?) ?? 0),
        };
        for (final it in items) {
          final attempts = attemptsById[it.id] ?? 1;
          final next = now.add(_backoffFor(attempts, error: it.error));
          final errStr = '${it.error}';
          await txn.update(
            'sync_queue',
            {
              'status': SyncStatus.pending.name,
              'attempts': attempts,
              'last_error':
                  errStr.length > 500 ? '${errStr.substring(0, 500)}…' : errStr,
              'next_try_at': next.toIso8601String(),
              'updated_at': nowIso,
            },
            where: 'id = ?',
            whereArgs: [it.id],
          );
        }
      }
      if (failedTxEntityIds.isNotEmpty) {
        final txPh = List.filled(failedTxEntityIds.length, '?').join(',');
        try {
          await txn.rawUpdate(
            "UPDATE transactions SET sync_state = 'failed' WHERE id IN ($txPh)",
            failedTxEntityIds,
          );
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('sync_queue.L199', e, stackTrace: st);
        }
      }
    });
  }

  Future<int> _incAttempts(int id) async {
    final rows = await db.query(
      'sync_queue',
      columns: ['attempts'],
      where: 'id = ?',
      whereArgs: [id],
    );
    if (rows.isEmpty) return 1;
    return (rows.first['attempts'] as int? ?? 0) + 1;
  }

  Future<void> markSynced(int id) async {
    final now = DateTime.now().toIso8601String();
    final rows = await db.query(
      'sync_queue',
      columns: ['operation_id'],
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    await db.update(
      'sync_queue',
      {
        'status': SyncStatus.synced.name,
        'last_error': '',
        'next_try_at': '',
        'updated_at': now,
      },
      where: 'id = ?',
      whereArgs: [id],
    );
    if (rows.isNotEmpty) {
      final opId = rows.first['operation_id'] as String?;
      if (opId != null && opId.isNotEmpty) {
        try {
          await db.update(
            'operations',
            {'synced': 1, 'is_synced': 1},
            where: 'id = ?',
            whereArgs: [opId],
          );
        } on DatabaseException catch (_) {
          try {
            await db.update(
              'operations',
              {'synced': 1},
              where: 'id = ?',
              whereArgs: [opId],
            );
          } catch (e, st) {
            DiagnosticLogger.instance.recordError('sync_queue.L253', e, stackTrace: st);
          }
        }
      }
    }
  }


  /// تطهير أي عمليات `EntityKind.user` أو `EntityKind.userPermission` معلّقة في طابور العضو
  /// (بقايا إصدارات أقدم) لمنع إعادة إرسالها وظهور بطاقات «مرفوض أمنياً».
  Future<int> purgeMemberSovereignQueueOps({String? workspaceId}) async {
    final rows = await db.rawQuery('''
      SELECT q.id AS qid, o.id AS oid
      FROM sync_queue q
      INNER JOIN operations o ON o.id = q.operation_id
      WHERE q.status IN ('pending', 'syncing')
        AND o.entity_type IN ('user', 'userPermission', 'user_permission')
        ${(workspaceId != null && workspaceId.trim().isNotEmpty) ? 'AND o.workspace_id = ?' : ''}
    ''', (workspaceId != null && workspaceId.trim().isNotEmpty) ? [workspaceId.trim()] : const []);
    if (rows.isEmpty) return 0;
    final qids = [for (final r in rows) (r['qid'] as num).toInt()];
    final oids = [for (final r in rows) '${r['oid']}'];
    final now = DateTime.now().toIso8601String();
    final qPh = List.filled(qids.length, '?').join(',');
    await db.rawUpdate(
      "UPDATE sync_queue SET status = ?, last_error = ?, next_try_at = '', updated_at = ? WHERE id IN ($qPh)",
      [SyncStatus.synced.name, 'blocked_member_sovereign', now, ...qids],
    );
    final oPh = List.filled(oids.length, '?').join(',');
    try {
      await db.rawUpdate(
        'UPDATE operations SET synced = 1, is_synced = 1 WHERE id IN ($oPh)',
        oids,
      );
    } on DatabaseException {
      await db.rawUpdate(
        'UPDATE operations SET synced = 1 WHERE id IN ($oPh)',
        oids,
      );
    }
    return qids.length;
  }

  /// تسجيل فشل مؤقت: لا توجد حالة "فشل نهائي" إطلاقًا — أي عملية تبقى
  /// في الانتظار (pending) وتُعاد جدولتها بمحاولة تالية حتى تنجح.
  /// الحقل last_error يحفظ آخر سبب فقط للعرض، دون إيقاف المحاولات.
  Future<void> markFailed(int id, Object error) async {
    final now = DateTime.now();
    final rows = await db.query(
      'sync_queue',
      columns: ['attempts'],
      where: 'id = ?',
      whereArgs: [id],
    );
    final attempts =
        rows.isEmpty ? 1 : max(1, (rows.first['attempts'] as int?) ?? 0);
    // Backoff متزايد لكنه مقيّد بسقف دقيقتين كحد أقصى، فتستمر المحاولات
    // للأبد (كل دقيقتين) حتى في حالات انقطاع الشبكة الطويلة.
    final next = now.add(_backoffFor(attempts, error: error));
    await db.update(
      'sync_queue',
      {
        'status': SyncStatus.pending.name,
        'attempts': attempts,
        'last_error':
            '$error'.length > 500 ? '${'$error'.substring(0, 500)}…' : '$error',
        'next_try_at': next.toIso8601String(),
        'updated_at': now.toIso8601String(),
      },
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  /// الكيانات «الصامتة»: تتزامن كالمعتاد لكنها لا تُعرض في شاشة المزامنة
  /// ولا تدخل في العدادات/المؤشرات — رسائل الدردشة ومحادثاتها ضجيج بصري
  /// لا يعني المستخدم (المزامنة الفعلية لا تتأثر إطلاقاً).
  static const silentEntities = "('message','conversation')";

  /// هل توجد صفوف لها آخر خطأ (فشلت محاولتها الأخيرة) لكنها ما زالت ستُعاد.
  Future<int> countWithError() async {
    final r = await db.rawQuery(
      "SELECT COUNT(*) AS c FROM sync_queue q "
      "JOIN operations o ON o.id = q.operation_id "
      "WHERE q.status IN (?, ?) AND COALESCE(q.last_error,'') <> '' "
      "AND o.entity_type NOT IN $silentEntities",
      [SyncStatus.pending.name, SyncStatus.syncing.name],
    );
    return (r.first['c'] as int?) ?? 0;
  }

  /// قائمة الصفوف ذات الأخطاء (للعرض في شاشة العمليات المتزامنة).
  Future<List<Map<String, Object?>>> rowsWithError({int limit = 50}) async {
    return db.rawQuery(
      "SELECT q.* FROM sync_queue q "
      "JOIN operations o ON o.id = q.operation_id "
      "WHERE q.status IN (?, ?) AND COALESCE(q.last_error,'') <> '' "
      "AND o.entity_type NOT IN $silentEntities "
      "ORDER BY q.updated_at DESC LIMIT $limit",
      [SyncStatus.pending.name, SyncStatus.syncing.name],
    );
  }

  /// كل الصفوف غير المكتملة (معلّقة/قيد المزامنة/لها خطأ) — للعرض والإعادة.
  Future<List<Map<String, Object?>>> activeRows({int limit = 200}) async {
    return db.rawQuery(
      "SELECT q.* FROM sync_queue q "
      "JOIN operations o ON o.id = q.operation_id "
      "WHERE q.status IN (?, ?, ?) "
      "AND o.entity_type NOT IN $silentEntities "
      "ORDER BY q.updated_at DESC LIMIT $limit",
      [
        SyncStatus.pending.name,
        SyncStatus.syncing.name,
        SyncStatus.failed.name,
      ],
    );
  }

  /// إلغاء (حذف) صفوف من طابور المزامنة بقرار المستخدم.
  /// لا نحذف الصف فعلياً بل نعلّمه cancelled: الحذف الفعلي يجعله يعود عند
  /// أول تشغيل عبر إنقاذ العمليات غير المرسلة (backfill)، بينما الصف
  /// الملغى يبقى شاهداً يمنع إعادة الإدراج ويختفي من كل القوائم.
  Future<int> cancelRows(List<int> ids) async {
    if (ids.isEmpty) return 0;
    final ph = List.filled(ids.length, '?').join(',');
    return db.rawUpdate(
      "UPDATE sync_queue SET status = 'cancelled', updated_at = ? "
      "WHERE id IN ($ph) AND status <> ?",
      [DateTime.now().toIso8601String(), ...ids, SyncStatus.synced.name],
    );
  }

  /// إعادة محاولة يدوية فورية: تصفير وقت الانتظار والأخطاء لتُدفع الآن.
  Future<int> retryNow({int? id}) async {
    final now = DateTime.now().toIso8601String();
    final data = {
      'status': SyncStatus.pending.name,
      'next_try_at': '',
      'last_error': '',
      'updated_at': now,
    };
    if (id != null) {
      return db.update('sync_queue', data,
          where: 'id = ?', whereArgs: [id]);
    }
    return db.update('sync_queue', data,
        where: 'status IN (?, ?)',
        whereArgs: [SyncStatus.pending.name, SyncStatus.failed.name]);
  }

  /// Only scheduled pending rows with `is_synced == 0` are automatic retries; failed is terminal.
  /// (دفعة التدقيق) هل في الطابور عمليات معلّقة غير رسائل الدردشة
  /// ومحادثاتها؟ يميّز به processQueue دفعة الدردشة الخالصة عن الدفعة
  /// المالية — رسائل المجموعة لا تُحجب بصلاحيات العمليات المالية.
  Future<bool> hasPendingNonChatOps({String? target}) async {
    final targetSql = target != null ? ' AND q.target = ?' : '';
    final args = <Object?>[
      SyncStatus.pending.name,
      if (target != null) target,
    ];
    try {
      final rows = await db.rawQuery(
        'SELECT 1 FROM sync_queue q '
        'LEFT JOIN operations o ON o.id = q.operation_id '
        "WHERE q.status = ?$targetSql "
        "AND COALESCE(o.entity_type,'') NOT IN ('message','conversation') "
        'LIMIT 1',
        args,
      );
      return rows.isNotEmpty;
    } catch (_) {
      return true; // فشل الفحص = نعاملها كدفعة مالية (إغلاق)
    }
  }

  Future<List<Map<String, Object?>>> pickPending({
    int limit = 20,
    String? target,
  }) async {
    final now = DateTime.now().toIso8601String();
    final targetSql = target != null ? ' AND q.target = ?' : '';
    final subPrevTargetSql = target != null ? ' AND q_prev.target = ?' : '';
    final subTargetSql = target != null ? ' AND q2.target = ?' : '';
    final sqlArgs = <Object?>[
      SyncStatus.pending.name,
      now,
      if (target != null) target,
      SyncStatus.syncing.name,
      SyncStatus.pending.name,
      now,
      if (target != null) target,
      SyncStatus.pending.name,
      if (target != null) target,
    ];
    try {
      return await db.rawQuery(
        'SELECT q.* FROM sync_queue q '
        'LEFT JOIN operations o ON o.id = q.operation_id '
        "WHERE q.status = ? AND (q.next_try_at = '' OR q.next_try_at <= ?)"
        '$targetSql '
        'AND COALESCE(o.is_synced, o.synced, 0) = 0 '
        // [R3-H03] حجب أي عملية إذا وُجدت عملية أقدم غير مكتملة لنفس (entity_type, entity_id).
        'AND NOT EXISTS (SELECT 1 FROM sync_queue q_prev '
        'JOIN operations o_prev ON o_prev.id = q_prev.operation_id '
        "WHERE (q_prev.status = ? OR (q_prev.status = ? AND q_prev.next_try_at != '' AND q_prev.next_try_at > ?))$subPrevTargetSql "
        'AND q_prev.id != q.id '
        'AND COALESCE(o_prev.is_synced, o_prev.synced, 0) = 0 '
        'AND o_prev.entity_type = o.entity_type AND o_prev.entity_id = o.entity_id '
        'AND (COALESCE(o_prev.timestamp, q_prev.created_at) < COALESCE(o.timestamp, q.created_at) '
        'OR (COALESCE(o_prev.timestamp, q_prev.created_at) = COALESCE(o.timestamp, q.created_at) '
        'AND q_prev.id < q.id))) '
        'ORDER BY CASE WHEN COALESCE(q.attempts, 0) >= 4 '
        'OR EXISTS (SELECT 1 FROM sync_queue q2 '
        'JOIN operations o2 ON o2.id = q2.operation_id '
        'WHERE q2.status = ?$subTargetSql '
        'AND COALESCE(o2.is_synced, o2.synced, 0) = 0 '
        'AND o2.entity_type = o.entity_type AND o2.entity_id = o.entity_id '
        'AND COALESCE(q2.attempts, 0) >= 4 '
        'AND COALESCE(o2.timestamp, q2.created_at) <= COALESCE(o.timestamp, q.created_at)) '
        'THEN 1 ELSE 0 END ASC, '
        'COALESCE(o.timestamp, q.created_at) ASC, q.created_at ASC, q.id ASC '
        'LIMIT $limit',
        sqlArgs,
      );
    } on DatabaseException catch (_) {
      final where = StringBuffer(
        "status = ? AND (next_try_at = '' OR next_try_at <= ?)",
      );
      final args = <Object?>[
        SyncStatus.pending.name,
        now,
      ];
      if (target != null) {
        where.write(' AND target = ?');
        args.add(target);
      }
      return db.query(
        'sync_queue',
        where: where.toString(),
        whereArgs: args,
        orderBy:
            'CASE WHEN COALESCE(attempts, 0) >= 4 THEN 1 ELSE 0 END ASC, created_at ASC, id ASC',
        limit: limit,
      );
    }
  }

  /// A process can terminate after marking a row syncing but before an ack.
  /// [Phase 4] استعادة الصفوف العالقة في حالة `syncing` بعد انقطاع الشبكة أو توقف التطبيق
  /// وإرجاعها بأمان إلى `pending` مع إرجاع عدد الصفوف المستعادة دون إسقاط أي عملية.
  Future<int> recoverInterrupted({Duration? olderThan}) async {
    final now = DateTime.now();
    final nowIso = now.toIso8601String();
    if (olderThan == null) {
      return db.update(
        'sync_queue',
        {
          'status': SyncStatus.pending.name,
          'next_try_at': '',
          'updated_at': nowIso,
        },
        where: 'status = ?',
        whereArgs: [SyncStatus.syncing.name],
      );
    }
    final cutoff = now.subtract(olderThan).toIso8601String();
    return db.rawUpdate(
      "UPDATE sync_queue SET status = ?, next_try_at = '', updated_at = ? "
      "WHERE status = ? AND (COALESCE(TRIM(updated_at), '') = '' OR updated_at <= ?)",
      [SyncStatus.pending.name, nowIso, SyncStatus.syncing.name, cutoff],
    );
  }

  /// إعادة محاولة فورية من المستخدم: تُعيد كل الصفوف غير المكتملة
  /// (بما فيها ذات الأخطار المؤقتة أو صفوف `failed` الموروثة من إصدارات سابقة
  /// قبل توحيد الجدولة عبر `pending` + `next_try_at`) لتُدفع الآن دون انتظار backoff.
  Future<void> retryFailed() async {
    await db.update(
      'sync_queue',
      {
        'status': SyncStatus.pending.name,
        'attempts': 0,
        'next_try_at': '',
        'last_error': '',
        'updated_at': DateTime.now().toIso8601String(),
      },
      where: 'status IN (?, ?, ?)',
      whereArgs: [
        SyncStatus.pending.name,
        SyncStatus.syncing.name,
        SyncStatus.failed.name,
      ],
    );
  }

  /// عودة الاتصال (قرين ظهر من جديد / شبكة عادت): صفّر مواعيد backoff
  /// فقط دون تصفير المحاولات — كل المعلّق يُدفع في الدورة الفورية التالية
  /// بدل انتظار حتى دقيقتين. هذا ما يمنع بقاء عمليات «محتجزة» في الطابور
  /// رغم عودة الشبكة.
  Future<void> resumeBackoff() async {
    await db.update(
      'sync_queue',
      {
        'next_try_at': '',
        'updated_at': DateTime.now().toIso8601String(),
      },
      where: 'status IN (?, ?)',
      whereArgs: [SyncStatus.pending.name, SyncStatus.failed.name],
    );
  }

  Future<int> countPending() async {
    final r = await db.rawQuery(
      "SELECT COUNT(*) AS c FROM sync_queue q "
      "JOIN operations o ON o.id = q.operation_id "
      "WHERE q.status IN (?, ?) "
      "AND o.entity_type NOT IN $silentEntities",
      [SyncStatus.pending.name, SyncStatus.syncing.name],
    );
    return (r.first['c'] as int?) ?? 0;
  }

  Future<int> countFailed() async {
    final r = await db.rawQuery(
      "SELECT COUNT(*) AS c FROM sync_queue q "
      "JOIN operations o ON o.id = q.operation_id "
      "WHERE q.status = ? "
      "AND o.entity_type NOT IN $silentEntities",
      [SyncStatus.failed.name],
    );
    return (r.first['c'] as int?) ?? 0;
  }

  /// Backoff متزايد لكنه يصل إلى سقف دقيقتين ثم يثبت عليه، فلا تتوقف
  /// المحاولات أبدًا (إعادة كل دقيقتين حتى تُستأنف الشبكة وتنجح العملية).
  /// كشف الأخطاء غير المؤقتة (باستثناء 401/408/429 وأخطاء الشبكة/5xx).
  static bool _isLikelyNonTransientError(Object? error) {
    if (error == null) return false;
    final msg = '$error'.toLowerCase();
    if (msg.contains('socketexception') ||
        msg.contains('timeout') ||
        msg.contains('handshakeexception') ||
        msg.contains('cloud-http-408') ||
        msg.contains('cloud-http-429') ||
        msg.contains('cloud-http-5') ||
        msg.contains('cloud-auth-failed') ||
        msg.contains('cloud-http-401') ||
        msg.contains('cloud-http-403') ||
        msg.contains('unauthorized') ||
        msg.contains('forbidden') ||
        msg.contains('permission denied') ||
        msg.contains('401') ||
        msg.contains('403')) {
      return false;
    }
    return msg.contains('cloud-http-400') ||
        msg.contains('cloud-http-413') ||
        msg.contains('cloud-http-422') ||
        msg.contains('formatexception') ||
        msg.contains('invalid payload');
  }

  /// Backoff متصاعد: أخطاء الشبكة المؤقتة تصل إلى سقف 15 دقيقة،
  /// والأخطاء الدائمة تتباعد 30-60 دقيقة لتقليص استنزاف الإنترنت والبطارية دون إسقاط أي قيد مالي.
  static Duration _backoffFor(int attempt, {Object? error}) {
    if (_isLikelyNonTransientError(error)) {
      return attempt <= 2
          ? const Duration(minutes: 30)
          : const Duration(minutes: 60);
    }
    const table = [
      Duration(seconds: 5),
      Duration(seconds: 10),
      Duration(seconds: 20),
      Duration(seconds: 45),
      Duration(minutes: 1),
      Duration(minutes: 2),
      Duration(minutes: 5),
      Duration(minutes: 10),
    ];
    if (attempt - 1 < table.length) return table[attempt - 1];
    return const Duration(minutes: 15);
  }

  /// فحص متقدم لطابع زمن المزامنة الأخير ومقارنته بين الخادم والجهاز المحلي.
  /// يُرجع تفاصيل الفارق الزمني وما إذا كان الجهاز متأخراً عن السحابة.
  Future<Map<String, dynamic>> checkSyncTimestampDifference({
    required String? localLastSyncIso,
    required String? serverTimestampIso,
  }) async {
    final localDt = localLastSyncIso != null && localLastSyncIso.isNotEmpty
        ? DateTime.tryParse(localLastSyncIso)
        : null;
    final serverDt = serverTimestampIso != null && serverTimestampIso.isNotEmpty
        ? DateTime.tryParse(serverTimestampIso)
        : null;

    if (serverDt == null) {
      return {
        'status': 'no_server_timestamp',
        'isBehind': false,
        'differenceSeconds': 0,
        'localLastSync': localDt?.toIso8601String(),
        'serverTimestamp': null,
      };
    }

    if (localDt == null) {
      return {
        'status': 'initial_sync_needed',
        'isBehind': true,
        'differenceSeconds': 999999,
        'localLastSync': null,
        'serverTimestamp': serverDt.toIso8601String(),
      };
    }

    final diffSeconds = serverDt.difference(localDt).inSeconds;
    final isBehind = diffSeconds > 0;

    return {
      'status': isBehind ? 'behind' : 'up_to_date',
      'isBehind': isBehind,
      'differenceSeconds': diffSeconds,
      'localLastSync': localDt.toIso8601String(),
      'serverTimestamp': serverDt.toIso8601String(),
    };
  }

  /// واجهة برمجية للتحقق الصارم من صلاحيات العضو (Role-Based Access) ومساحة العمل
  /// قبل دفع أو سحب أي بيانات عبر المزامنة، مع إيقاف العملية إذا كان غير مصرح له.
  Future<Map<String, dynamic>> verifyMemberAccess({
    required String activeWorkspaceId,
    required String expectedWorkspaceId,
    required String? userRole,
    required List<String>? userPermissions,
    required bool isExpelledOrRevoked,
    bool isPushOperation = false,
    bool isChatOnly = false,
  }) async {
    // 1. التحقق الصارم من تطابق مساحة العمل (Multi-Tenant Isolation)
    if (activeWorkspaceId.isEmpty ||
        activeWorkspaceId == 'default' ||
        activeWorkspaceId != expectedWorkspaceId) {
      return {
        'allowed': false,
        'reason': 'workspace_mismatch',
        'message':
            'مساحة العمل غير مصرح بها أو غير مطابقة ($activeWorkspaceId != $expectedWorkspaceId). تم إيقاف المزامنة فورياً لحماية البيانات.',
      };
    }

    // 2. التحقق من حالة الطرد أو الحظر
    if (isExpelledOrRevoked) {
      return {
        'allowed': false,
        'reason': 'expelled_or_revoked',
        'message':
            'الجهاز مطرود أو مسحوبة صلاحياته من قِبل إدارة المنشأة. تم إيقاف كافة عمليات المزامنة.',
      };
    }

    // 3. التحقق من صلاحيات العضو بناءً على نوع العملية (دفع أو سحب)
    final role = (userRole ?? '').trim().toLowerCase();
    if (role == 'revoked' || role == 'blocked') {
      return {
        'allowed': false,
        'reason': 'role_blocked',
        'message': 'تم حظر دور المستخدم من الوصول للمزامنة.',
      };
    }

    // للمالك (owner) أو المشرف (admin) كامل الصلاحيات
    if (role == 'owner' || role == 'admin' || role == 'manager') {
      return {'allowed': true, 'reason': 'granted'};
    }

    // للموظف العادي في عمليات الدفع: التأكد من امتلاكه لصلاحية نشطة.
    // (دفعة التدقيق) «add_tx» هي مفتاح الصلاحية الفعلي لإضافة العمليات
    // في المخطط، وأدوار agent/dataentry أدوار فعلية في المنشأة — كانت
    // كلها غائبة فيرفض الموظف الشرعي دفع عمله.
    // دفعة الدرددة الخالصة (رسائل المجموعة فقط) لا تُحجب بصلاحيات
    // العمليات المالية إطلاقاً — الدردشة ليست عملية مالية.
    if (isPushOperation && !isChatOnly) {
      final perms = userPermissions ?? const [];
      final canCreateOrEdit = perms.contains('add_tx') ||
          perms.contains('create_tx') ||
          perms.contains('edit_tx') ||
          perms.contains('sales') ||
          perms.contains('pos') ||
          role == 'cashier' ||
          role == 'accountant' ||
          role == 'member' ||
          role == 'agent' ||
          role == 'dataentry';
      // (W-2) الدور الفارغ لم يعد يتجاوز الفحص: جهاز بلا دور معيَّن
      // (عضو لم يعيّنه المدير بعد) يُرفض صراحة — الفشل مغلق دائماً
      // ولا يبقى المسار المفتوح الوحيد في السلسلة.
      if (!canCreateOrEdit) {
        final unassigned = role.isEmpty;
        return {
          'allowed': false,
          'reason': unassigned
              ? 'no_assigned_role'
              : 'insufficient_push_permissions',
          'message': unassigned
              ? 'لا يوجد دور معيَّن لهذا الجهاز بعد — لا يمكن دفع العمليات حتى يعيّنه مدير المنشأة.'
              : 'لا تملك صلاحية دفع العمليات المالية إلى المنشأة الحالية. يُرجى مراجعة مسؤول المنشأة.',
        };
      }
    }

    return {'allowed': true, 'reason': 'granted'};
  }
}

/// يولّد UUID v4 بسيط بدون حزم خارجية.
String uuid() {
  final r = Random.secure();
  final bytes = List<int>.generate(16, (_) => r.nextInt(256));
  bytes[6] = (bytes[6] & 0x0f) | 0x40; // version 4
  bytes[8] = (bytes[8] & 0x3f) | 0x80; // variant 10
  String hex(int b) => b.toRadixString(16).padLeft(2, '0');
  final chars = bytes.map(hex).join();
  return '${chars.substring(0, 8)}-${chars.substring(8, 12)}-${chars.substring(12, 16)}-${chars.substring(16, 20)}-${chars.substring(20)}';
}

/// يولّد سراً عشوائياً لهوية الجهاز (بقايا الحقل auth_secret — يُخزَّن
/// معمّى ولا يُتبادل شبكياً بعد اجتثاث LAN في الدفعة 58).
String generateDeviceSecret() {
  final r = Random.secure();
  final bytes = List<int>.generate(24, (_) => r.nextInt(256));
  // Base64url بدون padding لتبسيط الإرسال.
  final b64 = base64Url.encode(bytes).replaceAll('=', '');
  return b64;
}
