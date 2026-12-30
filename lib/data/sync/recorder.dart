// مسجّل العمليات: يُستدعى داخل معاملة الحفظ لإدخال Operation
// وإدراجها في sync_queue atomically مع حفظ الكيان المحلي.
import '../../core/workspace_mode.dart';
import 'dart:convert';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:sqflite/sqflite.dart';

import 'operation.dart';
import 'sync_queue.dart';
import 'workspace_service.dart';
import '../../core/cloud_config.dart';
import '../../core/database.dart';

import '../../core/diagnostic_logger.dart';
typedef SyncNotifyFn = void Function();

/// الحد الأقصى لحمولة عملية واحدة بعد الترميز JSON.
/// ناقل LAN يرفض الطلبات فوق 8MB (kMaxLanPayloadBytes) — نفرض الحد هنا
/// عند التسجيل حتى لا تدخل الطابور عملية لا يمكن تسليمها أبداً
/// (كانت تعلق pending للأبد وتسد الطابور خلفها).
const int kMaxOperationPayloadBytes = 8 * 1024 * 1024 - 64 * 1024;

class SyncRecorder {
  /// Callback static يُستدعى بعد تسجيل عملية جديدة — لتحفيز push فوري.
  static SyncNotifyFn? onOperationRecorded;

  final DatabaseExecutor db;
  final String deviceId;
  final int? userId;
  String workspaceId;

  SyncRecorder({
    required this.db,
    required this.deviceId,
    required this.workspaceId,
    this.userId,
  });

  static Future<SyncRecorder> forTransaction(
    Transaction txn, {
    required String deviceId,
    int? userId,
    String workspaceId = defaultWorkspaceId,
  }) async {
    return SyncRecorder(
      db: txn,
      deviceId: deviceId,
      userId: userId,
      workspaceId: workspaceId,
    );
  }

  /// تعافٍ ذاتي فوري (Auto-Heal): ينشئ جداول المزامنة الأساسية في حال
  /// واجَه الحفظ قاعدة ناقصة الجداول، دون إفشال عملية المستخدم.
  ///
  /// (تنظيف المخطط) لا نُكرّر جمل `CREATE TABLE` هنا: المصدر الوحيد هو
  /// `AppDatabase.ensureSyncTablesForExecutor` — تُرقّي الأعمدة القديمة
  /// (`is_synced`) أيضًا، فأي تعديل مستقبلي في المخطط يقع في مكان واحد.
  Future<void> _autoHealMissingSyncTables() async {
    await AppDatabase.ensureSyncTablesForExecutor(db);
  }

  static bool _isMissingTableError(Object e) =>
      '$e'.toLowerCase().contains('no such table');

  /// آخر version معروف للكيان (للبدء من 1 إن لم يوجد).
  Future<int> nextVersion(EntityKind entity, String entityId) async {
    try {
      final r = await db.rawQuery(
        'SELECT MAX(version) AS v FROM operations WHERE entity_type = ? AND entity_id = ?',
        [entity.name, entityId],
      );
      final cur = (r.first['v'] as int?) ?? 0;
      return cur + 1;
    } on DatabaseException catch (e) {
      if (_isMissingTableError(e)) {
        await _autoHealMissingSyncTables();
        final r = await db.rawQuery(
          'SELECT MAX(version) AS v FROM operations WHERE entity_type = ? AND entity_id = ?',
          [entity.name, entityId],
        );
        final cur = (r.isNotEmpty ? r.first['v'] as int? : null) ?? 0;
        return cur + 1;
      }
      rethrow;
    }
  }

  // [R3-M02] عزل الطابع الزمني الرتيب لكل منشأة وعدم رفعه بطابع تاريخي صريح.
  static final Map<String, int> _lastRecordedMsByWs = <String, int>{};

  /// يسجّل عملية في جدول operations + صفوف في sync_queue.
  /// يُستدعى داخل Transaction.
  Future<String> record({
    required EntityKind entityType,
    required String entityId,
    required OpKind opType,
    required Map<String, Object?> payload,
    String parentOpId = '',
    int? version,
    List<String> extraTargets = const [], // مثلاً device:<id>
    DateTime? explicitTime,
  }) async {
    final id = uuid();
    final wsKey = workspaceId.trim().isEmpty ? '_default' : workspaceId.trim();
    var nowMs = (explicitTime ?? DateTime.now()).millisecondsSinceEpoch;
    if (explicitTime == null) {
      final lastMs = _lastRecordedMsByWs[wsKey] ?? 0;
      if (nowMs <= lastMs) {
        nowMs = lastMs + 1;
      }
      _lastRecordedMsByWs[wsKey] = nowMs;
    }
    final now = DateTime.fromMillisecondsSinceEpoch(nowMs);
    final v = version ?? await nextVersion(entityType, entityId);
    // فحص صارم للحجم الخام قبل الإدراج: حمولة تتجاوز حد ناقل HTTP (8MB) لن
    // تُسلَّم أبداً — نرفضها هنا فتفشل معاملة الحفظ كلها (ACID) بدل
    // عملية عالقة pending للأبد تسد الطابور.
    final rawPayloadStr = jsonEncode(payload);
    if (rawPayloadStr.length > kMaxOperationPayloadBytes) {
      throw StateError(
        'حجم البيانات المرفقة يتجاوز الحد المسموح للمزامنة '
        '(${(kMaxOperationPayloadBytes / (1024 * 1024)).toStringAsFixed(1)} MB) '
        '— قلّل حجم المرفق وأعد المحاولة.',
      );
    }
    // حارس سيادي مركزي: يمنع أجهزة الأعضاء منعاً باتاً من تسجيل/بث عمليات users أو userPermission للسحابة.
    final isSovereignUserOp = entityType == EntityKind.user ||
        entityType == EntityKind.userPermission;
    if (isSovereignUserOp && await AppDatabase.isMemberWorkspace(db)) {
      debugPrint(
        'SyncRecorder: blocked member sovereign op ${entityType.name}:$entityId',
      );
      return id;
    }

    // حقن workspace_id الفعلي لمنع تسرب 'default'، وتطبيع معرفات المخزن/الصندوق الرئيسي التراثية الصادرة.
    final patchedPayload = Map<String, Object?>.from(payload);
    final effectiveWs = workspaceId.trim();
    if (effectiveWs.isNotEmpty && effectiveWs != defaultWorkspaceId) {
      final rawWs = '${patchedPayload['workspace_id'] ?? ''}'.trim();
      if (rawWs.isEmpty || rawWs == defaultWorkspaceId) {
        patchedPayload['workspace_id'] = effectiveWs;
      }
      if (entityType == EntityKind.userPermission) {
        final rawStore = '${patchedPayload['store_id'] ?? ''}'.trim();
        if (rawStore.isEmpty || rawStore == defaultWorkspaceId) {
          patchedPayload['store_id'] = effectiveWs;
        }
      }
    }
    final canonWs = effectiveWs.isEmpty ? defaultWorkspaceId : effectiveWs;
    if (entityType == EntityKind.tx ||
        entityType == EntityKind.stockMove ||
        entityType == EntityKind.warehouseStock ||
        entityType == EntityKind.warehouseTransfer ||
        entityType == EntityKind.voucher ||
        entityType == EntityKind.cashboxMove ||
        entityType == EntityKind.workShift ||
        entityType == EntityKind.employeeLedger) {
      final legWh = await AppDatabase.legacyMainWarehouseIds(db, canonWs);
      if (legWh.isNotEmpty) {
        final canonWh =
            AppDatabase.canonicalMainWarehouseIdForWorkspace(canonWs);
        for (final k in const [
          'warehouse_id',
          'from_warehouse_id',
          'to_warehouse_id',
        ]) {
          final v = patchedPayload[k];
          final vi = v is num ? v.toInt() : int.tryParse('${v ?? ''}');
          if (vi != null && legWh.contains(vi)) {
            patchedPayload[k] = canonWh;
          }
        }
      }
      final legCb = await AppDatabase.legacyMainCashboxIds(db, canonWs);
      if (legCb.isNotEmpty) {
        final canonCb =
            AppDatabase.canonicalMainCashboxIdForWorkspace(canonWs);
        final v = patchedPayload['cashbox_id'];
        final vi = v is num ? v.toInt() : int.tryParse('${v ?? ''}');
        if (vi != null && legCb.contains(vi)) {
          patchedPayload['cashbox_id'] = canonCb;
        }
      }
    }

    final sanitizedPayload = sanitizeOperationPayload(
      patchedPayload,
      entityType: entityType,
      entityId: entityId,
      preserveChatAttachment: entityType == EntityKind.message,
    );
    final op = SyncOperation(
      id: id,
      deviceId: deviceId,
      workspaceId: workspaceId,
      userId: userId,
      entityType: entityType,
      entityId: entityId,
      opType: opType,
      version: v,
      parentOpId: parentOpId,
      payload: sanitizedPayload,
      deviceTime: now.toIso8601String(),
      timestamp: now.toIso8601String(),
      isSynced: 0,
    );
    final opMap = op.toMap();
    final payloadStr = opMap['payload'] as String? ?? '';
    if (payloadStr.length > kMaxOperationPayloadBytes) {
      throw StateError(
        'حجم البيانات المرفقة يتجاوز الحد المسموح للمزامنة '
        '(${(kMaxOperationPayloadBytes / (1024 * 1024)).toStringAsFixed(1)} MB) '
        '— قلّل حجم المرفق وأعد المحاولة.',
      );
    }
    try {
      await db.insert('operations', opMap);
    } on DatabaseException catch (e) {
      if (_isMissingTableError(e)) {
        await _autoHealMissingSyncTables();
        await db.insert('operations', opMap);
      } else if ('$e'.contains('is_synced')) {
        await db.insert('operations', op.toMap(includeIsSynced: false));
      } else {
        rethrow;
      }
    }

    final qnow = now.toIso8601String();
    // لا نضيف هدف Cloud إلا إذا كان خادم سحابي مهيأ فعلاً — إضافته دائماً
    // كانت تترك صفوفاً «بانتظار الإرسال» للأبد (لا ناقل يلتقطها) فتظهر
    // للمستخدم كمزامنات عالقة وتزاحم الطابور.
    List<Map<String, Object?>> st;
    try {
      st = await db.query('settings',
          columns: ['key', 'value'],
          where: 'key IN (?, ?, ?)',
          whereArgs: ['cloudBackendUrl', 'cloudAutoSync', 'account.type']);
    } on DatabaseException catch (e) {
      if (_isMissingTableError(e)) {
        await _autoHealMissingSyncTables();
        st = await db.query('settings',
            columns: ['key', 'value'],
            where: 'key IN (?, ?, ?)',
            whereArgs: ['cloudBackendUrl', 'cloudAutoSync', 'account.type']);
      } else {
        rethrow;
      }
    }
    final map = {for (final r in st) r['key'] as String: r['value'] as String?};
    final cloudOn =
        effectiveBackendUrl(map['cloudBackendUrl']).isNotEmpty &&
            kCloudAutoSyncAlways; // مثبتة دائماً (المعمارية الصامتة).
    // (دفعة 58) «السحابة حصرياً»: Firebase RTDB هو الناقل الوحيد —
    // اجتُثت طبقة LAN نهائياً، لا هدف lan في الطابور بعد اليوم.
    // (3.70) الحساب الفردي: محلي بالكامل — لا تُستدعى sync_queue إطلاقاً
    // (لا أهداف، لا شبكة). العمليات تبقى في سجل operations المحلي فقط.
    final individual = isLocalStandaloneAccountType(map['account.type']);
    final targets = individual
        ? <String>{}
        : <String>{
            if (cloudOn) SyncTarget.cloud,
            ...extraTargets,
          };
    for (final t in targets) {
      final qRow = {
        'operation_id': id,
        'status': SyncStatus.pending.name,
        'target': t,
        'attempts': 0,
        'last_error': '',
        'next_try_at': '',
        'created_at': qnow,
        'updated_at': qnow,
      };
      try {
        await db.insert('sync_queue', qRow,
            conflictAlgorithm: ConflictAlgorithm.ignore);
      } on DatabaseException catch (e) {
        if (_isMissingTableError(e)) {
          await _autoHealMissingSyncTables();
          await db.insert('sync_queue', qRow,
              conflictAlgorithm: ConflictAlgorithm.ignore);
        } else {
          rethrow;
        }
      }
    }
    // إشعار بمحاولة push فورية بعد الانتهاء من المعاملة (جدولة خارج الـ txn).
    try {
      onOperationRecorded?.call();
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('recorder.L293', e, stackTrace: st);
    }
    return id;
  }
}
