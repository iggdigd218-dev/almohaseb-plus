// (دفعة 58) تطبيق لقطة الانضمام — استُخرجت من LanSyncService المحذوف.
// تُستخدم حصرياً في مسار الانضمام السحابي (CloudJoin.join/completeApprovedJoin):
// تمسح بيانات الجهاز المحلية كاملة وتستبدلها بنسخة المجموعة.
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:sqflite/sqflite.dart';

import '../../core/database.dart';
import '../../core/media_paths.dart';
import '../../core/secret_store.dart';
import 'apply_remote.dart';
import 'cloud_write_guard.dart';
import 'subscription_guard.dart';
import 'sync_quarantine.dart';

import '../../core/diagnostic_logger.dart';
enum SnapshotApplyMode { memberJoin, ownerRestore }

/// ضغط حمولة اللقطة بصيغة `gzip_v1` داخل Isolate لتفادي تجميد واجهة المستخدم.
Map<String, Object?> encodeSnapshotGzipPayload(Map<String, Object?> snap) {
  final rawBytes = utf8.encode(jsonEncode(snap));
  final gzBytes = gzip.encode(rawBytes);
  return <String, Object?>{
    'encoding': SnapshotApply.kGzipEncoding,
    'data_gz': base64Encode(gzBytes),
    'raw_bytes': rawBytes.length,
    'gz_bytes': gzBytes.length,
    'checksum': SnapshotApply.computeSnapshotChecksum(snap),
    'counts': SnapshotApply.computeTableCounts(snap),
  };
}

/// فك ضغط حمولة اللقطة من صيغة `gzip_v1` داخل Isolate.
Map<String, Object?> decodeSnapshotGzipPayload(String dataGz) {
  final gzBytes = base64Decode(dataGz.trim());
  final rawBytes = gzip.decode(gzBytes);
  final decoded = jsonDecode(utf8.decode(rawBytes));
  if (decoded is Map) {
    return Map<String, Object?>.from(decoded);
  }
  throw const FormatException('INVALID_GZIP_SNAPSHOT_PAYLOAD');
}

class SnapshotApply {
  static const String kGzipEncoding = 'gzip_v1';

  /// يبني غلاف لقطة مضغوط بـ GZIP متوافق مع المسار الشقيق `snapshot_gz`/`joinSnapshot_gz`.
  static Future<Map<String, Object?>> buildGzipEnvelopeAsync(
    Map<String, Object?> snap, {
    required int schemaVersion,
    required String hostDeviceId,
    required int compactedThroughTs,
    String kind = 'full_accounting',
    String? createdAt,
    Object? serverWatermarkMs,
  }) async {
    final encoded = await compute(encodeSnapshotGzipPayload, snap);
    return <String, Object?>{
      'schemaVersion': schemaVersion,
      'kind': kind,
      'createdAt': createdAt ?? DateTime.now().toIso8601String(),
      'hostDeviceId': hostDeviceId,
      'compacted_through_ts': compactedThroughTs,
      'serverWatermarkMs': serverWatermarkMs ?? {'.sv': 'timestamp'},
      'encoding': encoded['encoding'],
      'data_gz': encoded['data_gz'],
      'raw_bytes': encoded['raw_bytes'],
      'gz_bytes': encoded['gz_bytes'],
      'checksum': encoded['checksum'],
      'counts': encoded['counts'],
    };
  }

  /// يستخرج خريطة الجداول من أي لقطة (مضغوطة `gzip_v1` أو قياسية غير مضغوطة).
  static Future<Map<String, Object?>?> extractSnapshotDataAsync(
    Map<dynamic, dynamic>? rec,
  ) async {
    if (rec == null) return null;
    final encoding = '${rec['encoding'] ?? ''}'.trim();
    final dataGz = rec['data_gz'];
    if (encoding == kGzipEncoding &&
        dataGz is String &&
        dataGz.trim().isNotEmpty) {
      return compute(decodeSnapshotGzipPayload, dataGz);
    }
    if (rec['payload'] is Map) {
      final inner = rec['payload'] as Map;
      if ('${inner['encoding'] ?? ''}'.trim() == kGzipEncoding &&
          inner['data_gz'] is String &&
          (inner['data_gz'] as String).trim().isNotEmpty) {
        return compute(decodeSnapshotGzipPayload, inner['data_gz'] as String);
      }
      if (inner['data'] is Map) {
        return Map<String, Object?>.from(inner['data'] as Map);
      }
    }
    if (rec['data'] is Map) {
      return Map<String, Object?>.from(rec['data'] as Map);
    }
    if (rec['accounts'] != null ||
        rec['items'] != null ||
        rec['transactions'] != null) {
      return Map<String, Object?>.from(rec);
    }
    return null;
  }

  static const List<String> kCoreSnapshotTables = [
    'workspaces',
    'sections',
    'categories',
    'item_categories',
    'users',
    'work_shifts',
    'devices',
    'accounts',
    'items',
    'transactions',
    'transaction_items',
    'vouchers',
    'stock_moves',
    'currencies',
    'conversations',
    'messages',
    'cashboxes',
    'expense_categories',
    'cashbox_moves',
    'warehouses',
    'warehouse_stocks',
    'warehouse_transfers',
    'warehouse_transfer_items',
    'employees',
    'employee_ledger',
    'pharmacy_drugs',
    'pharmacy_batches',
    'pharmacy_invoices',
    'pharmacy_invoice_lines',
    'pharmacy_purchases',
    'pharmacy_shifts',
    'pharmacy_movements',
    'reminders',
    'user_permissions',
    'item_valuations',
    'trash',
    'activity',
    'templates',
  ];

  static Map<String, int> computeTableCounts(Map<String, Object?> snap) {
    final out = <String, int>{};
    for (final t in kCoreSnapshotTables) {
      final v = snap[t];
      if (v is List) {
        out[t] = v.length;
      }
    }
    return out;
  }

  static Object? _canonicalize(Object? v) {
    if (v is Map) {
      final entries = v.entries
          .where((e) {
            final val = e.value;
            if (val == null) return false;
            if (val is Map && val.isEmpty) return false;
            if (val is List && val.isEmpty) return false;
            return true;
          })
          .map((e) => MapEntry('${e.key}', e.value))
          .toList()
        ..sort((a, b) => a.key.compareTo(b.key));
      return {
        for (final e in entries) e.key: _canonicalize(e.value),
      };
    }
    if (v is List) {
      return [for (final item in v) _canonicalize(item)];
    }
    if (v is double && v.isFinite && v == v.roundToDouble()) {
      return CloudWriteGuard.clampCanonicalInt(v);
    }
    return v;
  }

  static String computeSnapshotChecksum(Map<String, Object?> snap) {
    final canonical = _canonicalize(snap);
    return sha256.convert(utf8.encode(jsonEncode(canonical))).toString();
  }

  static void verifySnapshotIntegrity(
    Map<String, Object?> snap, {
    String expectedChecksum = '',
    Map<String, int>? expectedCounts,
  }) {
    if (expectedCounts != null && expectedCounts.isNotEmpty) {
      for (final e in expectedCounts.entries) {
        final actual = (snap[e.key] as List?)?.length ?? 0;
        if (actual != e.value) {
          throw StateError(
            'فشل التحقق من تكامل لقطة المزامنة: عدد صفوف ${e.key} غير مطابق '
            '(المتوقع ${e.value}، الفعلي $actual).',
          );
        }
      }
    }
    final cleanChecksum = expectedChecksum.trim().toLowerCase();
    if (cleanChecksum.isNotEmpty) {
      final actualChecksum = computeSnapshotChecksum(snap).toLowerCase();
      if (actualChecksum != cleanChecksum) {
        throw StateError(
          'فشل التحقق من بصمة تكامل اللقطة السحابية (checksum mismatch).',
        );
      }
    }
  }
  static const Set<String> _deviceColumns = {
    'id',
    'workspace_id',
    'name',
    'platform',
    'app_version',
    'last_seen_at',
    'last_sync_at',
    'pair_token',
    'pair_token_exp',
    'auth_secret',
    'revoked_at',
    'expelled_at',
    'user_id',
    'paired_by',
    'is_paired',
    'is_owner',
    'created_at',
    'updated_at',
  };

  static int _parseSyncMs(Object? v) {
    if (v is int && v > 0) return v;
    if (v is num && v > 0) return v.toInt();
    if (v is String) {
      final s = v.trim();
      if (s.isEmpty) return 0;
      final asInt = int.tryParse(s);
      if (asInt != null && asInt > 0) return asInt;
      final dt = DateTime.tryParse(s);
      if (dt != null) return dt.millisecondsSinceEpoch;
    }
    return 0;
  }

  static int _extractWatermarkMs(Map<String, Object?> snap) {
    for (final raw in [
      snap['serverWatermarkMs'],
      snap['compacted_through_ts'],
      snap['updatedAt'],
    ]) {
      final ms = _parseSyncMs(raw);
      if (ms > 0) return ms;
    }
    return 0;
  }

  /// يُطبّق لقطة البيانات القادمة من المضيف على الجهاز العضو (يمسح القديم ويستبدله مع حفظ سجل العمليات).
  static Future<void> applySnapshot(
    Future<Database> Function() dbProvider,
    String ourDeviceId,
    Map<String, Object?> snap, {
    SnapshotApplyMode mode = SnapshotApplyMode.memberJoin,
    int serverWatermarkMs = 0,
    String expectedChecksum = '',
    Map<String, int>? expectedCounts,
  }) async {
    verifySnapshotIntegrity(
      snap,
      expectedChecksum: expectedChecksum,
      expectedCounts: expectedCounts,
    );
    var db = await dbProvider();
    bool isClosed = false;
    try {
      isClosed = !db.isOpen;
    } catch (_) {
      isClosed = false;
    }
    if (isClosed) {
      final path = db.path;
      if (path.isNotEmpty &&
          path != ':memory:' &&
          !path.contains('in_memory')) {
        try {
          db = await databaseFactory.openDatabase(
            path,
            options: OpenDatabaseOptions(
              version: AppDatabase.schemaVersion,
              onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON'),
            ),
          );
          await AppDatabase.ensureFullSchema(db);
        } catch (_) {
          db = await AppDatabase.instance.database;
        }
      } else {
        db = await AppDatabase.instance.database;
      }
    }
    await db.transaction((txn) async {
      final nowIso = DateTime.now().toIso8601String();
      final snapWsList =
          (snap['workspaces'] as List?)?.whereType<Map>().toList();
      final realWs = snapWsList?.firstWhere(
          (w) =>
              '${w['id'] ?? ''}' != 'default' &&
              '${w['id'] ?? ''}'.trim().isNotEmpty,
          orElse: () => snapWsList.firstOrNull ?? const {});
      final wsId = '${realWs?['id'] ?? ''}'.trim().isNotEmpty
          ? '${realWs?['id']}'.trim()
          : 'default';

      final knownDevices =
          await txn.query('devices', columns: ['id', 'auth_secret']);
      final knownSecrets = {
        for (final d in knownDevices) d['id']: d['auth_secret']
      };
      String? localAllowMediaRaw;
      try {
        final amRows = await txn.query(
          'settings',
          columns: ['value'],
          where: "key = 'allow_cloud_media_sync'",
          limit: 1,
        );
        if (amRows.isNotEmpty) {
          localAllowMediaRaw = '${amRows.first['value'] ?? ''}'.trim();
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('snapshot_apply.L338', e, stackTrace: st);
      }
      final snapAllowRaw = snap['allow_cloud_media_sync'];
      final allowMediaSync = localAllowMediaRaw == '0'
          ? false
          : (localAllowMediaRaw == '1' ||
              SubscriptionGuard.lastState.features.allowCloudMediaSync ||
              snapAllowRaw == true ||
              '${snapAllowRaw ?? ''}'.trim() == '1');
      // 1) مسح جداول الكيانات المحلية (مع حظر مسح جدول operations نهائياً لمنع إعادة تشغيل التاريخ).
      // نُبقي أيضاً devices/workspaces/sync_meta جزئياً.
      // ترتيب المسح يحترم قيود المفاتيح الأجنبية (الأبناء أولاً ثم الآباء).
      const clearTables = [
        'transaction_items',
        'cashbox_moves',
        'warehouse_transfer_items',
        'warehouse_stocks',
        'item_valuations',
        'employee_ledger',
        'pharmacy_movements',
        'pharmacy_shifts',
        'reminders',
        'pharmacy_purchases',
        'pharmacy_invoice_lines',
        'pharmacy_invoices',
        'pharmacy_batches',
        'pharmacy_drugs',
        'stock_moves',
        'messages',
        'conversations',
        'vouchers',
        'work_shifts',
        'transactions',
        'warehouse_transfers',
        'cashboxes',
        'expense_categories',
        'warehouses',
        'employees',
        'items',
        'item_categories',
        'categories',
        'sections',
        'accounts',
        'currencies',
        'users',
        'notifications',
        'templates',
        'trash',
        'activity',
        'sync_queue',
      ];
      // أرشفة أي عمليات محلية معلقة لم تتزامن قبل مسح طابور المزامنة حتى لا تضيع بصمت
      try {
        await SyncQuarantineStore.ensureTable(txn);
        final pendingOps = await txn.rawQuery('''
          SELECT o.* FROM operations o
          INNER JOIN sync_queue q ON q.operation_id = o.id
        ''');
        for (final opRow in pendingOps) {
          final opId = '${opRow['id'] ?? ''}'.trim();
          if (opId.isEmpty) continue;
          await txn.insert(
            SyncQuarantineStore.kTable,
            {
              'op_id': 'prejoin:$opId',
              'workspace_id': '${opRow['workspace_id'] ?? 'default'}',
              'device_id': '${opRow['device_id'] ?? ourDeviceId}',
              'entity_type': '${opRow['entity_type'] ?? ''}',
              'entity_id': '${opRow['entity_id'] ?? ''}',
              'op_type': '${opRow['op_type'] ?? ''}',
              'payload': '${opRow['payload'] ?? '{}'}',
              'op_json': jsonEncode(opRow),
              'reason': 'pre_join_pending_archived',
              'missing_parent_table': '',
              'missing_parent_id': '',
              'details': 'Archived before applying workspace snapshot ($wsId)',
              'status': 'archived_pre_join',
              'attempts': 0,
              'created_at': '${opRow['timestamp'] ?? nowIso}',
              'updated_at': nowIso,
              'resolved_at': nowIso,
            },
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('snapshot_apply.L420', e, stackTrace: st);
      }

      await AppDatabase.runWithStockMoveResetAllowed(txn, () async {
        for (final t in clearTables) {
          await txn.delete(t);
        }
        if (snap.containsKey('user_permissions')) {
          await txn.delete('user_permissions');
        } else {
          await txn.delete(
            'user_permissions',
            where: "COALESCE(TRIM(store_id), '') != '' AND store_id != ?",
            whereArgs: [wsId],
          );
        }
      });
      // وسم أي عمليات سابقة في operations كمُزامَنة ومفصولة ما قبل اللقطة (is_pre_snapshot = 1)
      // بدلاً من مسحها: لحماية عدم تكرار التطبيق السحابي ومنع إعادة الرفع فوق اللقطة النظيفة،
      // وعزلها تماماً عن مرجعية reconcileInventoryQuantities وحسم التعارضات بعد اللقطة.
      await AppDatabase.ensureOperationsPreSnapshotColumn(txn);
      try {
        await txn.update(
          'operations',
          {'synced': 1, 'is_synced': 1, 'is_pre_snapshot': 1},
          where: 'synced = 0 OR is_synced = 0 OR COALESCE(is_pre_snapshot, 0) = 0',
        );
      } catch (_) {
        try {
          await txn.update(
            'operations',
            {'synced': 1, 'is_pre_snapshot': 1},
            where: 'synced = 0 OR COALESCE(is_pre_snapshot, 0) = 0',
          );
        } catch (_) {
          try {
            await txn.update(
              'operations',
              {'synced': 1},
              where: 'synced = 0',
            );
          } catch (e, st) {
            DiagnosticLogger.instance.recordError('snapshot_apply.L460', e, stackTrace: st);
          }
        }
      }
      try {
        await SyncQuarantineStore.ensureTable(txn);
        await txn.delete(
          SyncQuarantineStore.kTable,
          where: "status != 'archived_pre_join'",
        );
      } catch (e) {
        debugPrint('SnapshotApply clear sync_quarantine warning: $e');
      }
      // نحذف سجلات الأجهزة الأخرى ونُبقي سجلنا وسجل المضيف.
      await txn.delete('devices', where: 'id <> ?', whereArgs: [ourDeviceId]);

      // ضمان وجود سجل المنشأة الأب أولاً قبل أي إدراج أو تعديل في الجداول الفرعية
      await AppDatabase.ensureWorkspaceRow(
        txn,
        wsId,
        name: '${realWs?['name'] ?? realWs?['title'] ?? 'متجري'}',
      );

      final knownSectionIds = <Object?>{
        for (final r in await txn.query('sections', columns: ['id'])) r['id'],
      };
      final knownCategoryIds = <Object?>{
        for (final r in await txn.query('item_categories', columns: ['id'])) r['id'],
      };
      final knownItemIds = <Object?>{
        for (final r in await txn.query('items', columns: ['id'])) r['id'],
      };
      final knownAccountIds = <Object?>{
        for (final r in await txn.query('accounts', columns: ['id'])) r['id'],
      };
      final knownCashboxIds = <Object?>{
        for (final r in await txn.query('cashboxes', columns: ['id'])) r['id'],
      };
      int? snapMainCashboxId;
      final canonCbForWs = AppDatabase.canonicalMainCashboxIdForWorkspace(wsId);
      final snapWsIds = <String>{
        if (snap['workspaces'] is List)
          for (final r in (snap['workspaces'] as List))
            if (r is Map && '${r['id'] ?? ''}'.trim().isNotEmpty)
              '${r['id']}'.trim(),
      };
      final canRemapDefaultWs =
          wsId != 'default' && !snapWsIds.contains('default');
      final embeddedTxItems = <Map>[];

      // 2) نسخ الجداول من اللقطة (مع استخدام txn.batch للسرعة العالية).
      const criticalTables = <String>{
        'workspaces',
        'accounts',
        'items',
        'transactions',
        'transaction_items',
        'vouchers',
        'stock_moves',
        'devices',
        'users',
        // جداول ERP التسعة (v35): أي فشل فيها يوقف الاستعادة الذرية لمنع ضياع الأرصدة بصمت.
        'cashboxes',
        'expense_categories',
        'cashbox_moves',
        'warehouses',
        'warehouse_stocks',
        'warehouse_transfers',
        'warehouse_transfer_items',
        'employees',
        'employee_ledger',
      };
      Future<void> insertAll(String table) async {
        final raw = snap[table];
        if (raw is! List) return;
        final tableInfo = await txn.rawQuery('PRAGMA table_info($table)');
        final cols = {for (final c in tableInfo) c['name'] as String};
        if (cols.isEmpty) return;

        final preparedRows = <Map<String, Object?>>[];
        for (final r in raw) {
          if (r is! Map) continue;
          try {
            final map = <String, Object?>{};
            r.forEach((k, v) {
              if (k is String) map[k] = v as Object?;
            });
            // استخراج سطور الفاتورة المضمّنة داخل transactions إن وُجدت
            if (table == 'transactions' && map['items'] is List) {
              final rawItems = map.remove('items');
              if (rawItems is List &&
                  (snap['transaction_items'] == null ||
                      (snap['transaction_items'] as List).isEmpty)) {
                embeddedTxItems.addAll(rawItems.whereType<Map>());
              }
            }
            if (table == 'workspaces') {
              final wId = '${map['id'] ?? ''}'.trim();
              if (wId.isEmpty) continue;
              map['id'] = wId;
              final title = map.remove('title');
              if ('${map['name'] ?? ''}'.trim().isEmpty) {
                map['name'] = '${title ?? 'متجري'}';
              }
              map['owner_google_id'] ??= '';
              map['owner_email'] ??= '';
              map['owner_name'] ??= '';
              if ('${map['created_at'] ?? ''}'.trim().isEmpty) {
                map['created_at'] = nowIso;
              }
              if ('${map['updated_at'] ?? ''}'.trim().isEmpty) {
                map['updated_at'] = nowIso;
              }
            }
            if (table == 'sections') {
              if ('${map['name'] ?? ''}'.trim().isEmpty) map['name'] = 'قسم';
              if ('${map['created_at'] ?? ''}'.trim().isEmpty) map['created_at'] = nowIso;
              if ('${map['updated_at'] ?? ''}'.trim().isEmpty) map['updated_at'] = nowIso;
              map['deleted_at'] ??= '';
              map['sort_order'] ??= 0;
            }
            if (table == 'item_categories') {
              if ('${map['name'] ?? ''}'.trim().isEmpty) map['name'] = 'تصنيف';
              if ('${map['created_at'] ?? ''}'.trim().isEmpty) map['created_at'] = nowIso;
              if ('${map['updated_at'] ?? ''}'.trim().isEmpty) map['updated_at'] = nowIso;
              map['deleted_at'] ??= '';
              if (map['section_id'] != null && !knownSectionIds.contains(map['section_id'])) {
                map['section_id'] = null;
              }
            }
            if (table == 'items') {
              final itemId = (map['id'] as num?)?.toInt() ??
                  int.tryParse('${map['id'] ?? ''}') ??
                  0;
              if (isKnownAutoSplitItemId(itemId)) {
                continue;
              }
              if ('${map['name'] ?? ''}'.trim().isEmpty) map['name'] = 'صنف';
              if ('${map['created_at'] ?? ''}'.trim().isEmpty) map['created_at'] = nowIso;
              if ('${map['updated_at'] ?? ''}'.trim().isEmpty) map['updated_at'] = nowIso;
              map['deleted_at'] ??= '';
              map['archived'] ??= 0;
              map['is_deleted'] ??= 0;
              map['is_active'] ??= 1;
              if (map['category_id'] != null && !knownCategoryIds.contains(map['category_id'])) {
                map['category_id'] = null;
              }
              if (map['section_id'] != null && !knownSectionIds.contains(map['section_id'])) {
                map['section_id'] = null;
              }
              final thumbB64 = map.remove('thumb_b64');
              if (allowMediaSync &&
                  thumbB64 is String &&
                  thumbB64.trim().isNotEmpty) {
                final localImg =
                    await MediaPaths.materializeThumbBase64(thumbB64);
                if (localImg.isNotEmpty) {
                  map['image'] = localImg;
                }
              } else if (!allowMediaSync) {
                map['image'] = '';
              }
            }
            if (table == 'accounts') {
              if ('${map['name'] ?? ''}'.trim().isEmpty) map['name'] = 'حساب';
              if ('${map['created_at'] ?? ''}'.trim().isEmpty) map['created_at'] = nowIso;
              if ('${map['updated_at'] ?? ''}'.trim().isEmpty) map['updated_at'] = nowIso;
            }
            if (table == 'transactions') {
              if ('${map['created_at'] ?? ''}'.trim().isEmpty) map['created_at'] = nowIso;
              if ('${map['updated_at'] ?? ''}'.trim().isEmpty) map['updated_at'] = nowIso;
              if ('${map['date'] ?? ''}'.trim().isEmpty) map['date'] = nowIso;
              map['sync_state'] = 'synced';
            }
            if (table == 'transaction_items') {
              if ('${map['created_at'] ?? ''}'.trim().isEmpty) map['created_at'] = nowIso;
              if ('${map['updated_at'] ?? ''}'.trim().isEmpty) map['updated_at'] = nowIso;
              if (map['item_id'] != null && !knownItemIds.contains(map['item_id'])) {
                map['item_id'] = null;
              }
            }
            if (table == 'stock_moves') {
              if ('${map['created_at'] ?? ''}'.trim().isEmpty) map['created_at'] = nowIso;
              if ('${map['updated_at'] ?? ''}'.trim().isEmpty) map['updated_at'] = nowIso;
              if ('${map['date'] ?? ''}'.trim().isEmpty) map['date'] = nowIso;
              if (map['item_id'] != null && !knownItemIds.contains(map['item_id'])) {
                map['item_id'] = null;
              }
            }
            if (table == 'reminders') {
              if ('${map['created_at'] ?? ''}'.trim().isEmpty) map['created_at'] = nowIso;
              if ('${map['updated_at'] ?? ''}'.trim().isEmpty) map['updated_at'] = nowIso;
              if ('${map['due_at'] ?? ''}'.trim().isEmpty) map['due_at'] = nowIso;
              if (map['account_id'] != null && !knownAccountIds.contains(map['account_id'])) {
                map['account_id'] = null;
              }
            }
            if (table == 'item_valuations') {
              final vItemId = map['item_id'];
              if (vItemId == null || !knownItemIds.contains(vItemId)) {
                continue;
              }
              if ('${map['updated_at'] ?? ''}'.trim().isEmpty) map['updated_at'] = nowIso;
            }
            if (table == 'user_permissions') {
              final em = '${map['user_email'] ?? ''}'.trim().toLowerCase();
              if (em.isEmpty) continue;
              map['user_email'] = em;
              if ('${map['store_id'] ?? ''}'.trim().isEmpty) {
                map['store_id'] = wsId;
              }
            }
            if (table == 'devices') {
              // تصفية الحقول غير الموجودة في جدول devices المحلي (مثل أعمدة LAN أو حقول السحابة)
              map.removeWhere((k, _) => !_deviceColumns.contains(k));
              final devWs = '${map['workspace_id'] ?? ''}'.trim().isNotEmpty
                  ? '${map['workspace_id']}'.trim()
                  : wsId;
              map['workspace_id'] = devWs;
              await AppDatabase.ensureWorkspaceRow(txn, devWs);
              map['name'] = '${map['name'] ?? 'جهاز'}';
              if ('${map['created_at'] ?? ''}'.trim().isEmpty) {
                map['created_at'] = nowIso;
              }
              if ('${map['updated_at'] ?? ''}'.trim().isEmpty) {
                map['updated_at'] = nowIso;
              }
              if (map['user_id'] != null) {
                final rawUid = map['user_id'];
                final uid =
                    rawUid is int ? rawUid : int.tryParse('$rawUid');
                if (uid == null) {
                  map['user_id'] = null;
                } else {
                  final uHit = await txn.query('users',
                      columns: ['id'],
                      where: 'id = ?',
                      whereArgs: [uid],
                      limit: 1);
                  map['user_id'] = uHit.isNotEmpty ? uid : null;
                }
              }
              if (map['id'] == ourDeviceId ||
                  (map['auth_secret'] as String? ?? '').isEmpty) {
                // سرّنا لا يُكتب أبداً من لقطة واردة؛ وعند غياب السر في
                // اللقطة نحتفظ بما تعلمناه سابقاً عبر الاقتران.
                map['auth_secret'] = knownSecrets[map['id']] ?? '';
              } else {
                // (دفعة 57) سر قرين وارد صريحاً في اللقطة — يُعمّى
                // بمفتاحنا المحلي قبل أن يلمس القرص.
                map['auth_secret'] = await SecretStore.protect(
                    (map['auth_secret'] as String?) ?? '');
              }
              if (map['id'] == ourDeviceId) {
                // سجلنا كما يعرفه المضيف — لسنا مالكين، ونمسح أي طرد أو حظر سابق.
                map['is_owner'] = 0;
                map['is_paired'] = 1;
                map['revoked_at'] = '';
                map['expelled_at'] = '';
              } else if ((map['is_owner'] ?? 0) == 1) {
                // تأكد من أن سجل المضيف يظل is_owner=1 (المالك الشرعي).
                map['is_owner'] = 1;
              }
            }
            if (table == 'users') {
              // العضو لا يملك أي مستخدم محلي كـ "أنا"؛ الهوية تأتي من
              // devices.user_id التي يعيّنها المدير لاحقاً.
              map['is_me'] = 0;
            }
            if (cols.contains('workspace_id')) {
              final rawWs = '${map['workspace_id'] ?? ''}'.trim();
              if (rawWs.isEmpty ||
                  (canRemapDefaultWs &&
                      rawWs == 'default' &&
                      table != 'workspaces' &&
                      table != 'devices')) {
                map['workspace_id'] = wsId;
              }
            }
            if (table == 'cashboxes') {
              if ('${map['created_at'] ?? ''}'.trim().isEmpty) map['created_at'] = nowIso;
              if ('${map['updated_at'] ?? ''}'.trim().isEmpty) map['updated_at'] = nowIso;
              map['deleted_at'] ??= '';
            }
            if (table == 'cashbox_moves') {
              if ('${map['created_at'] ?? ''}'.trim().isEmpty) map['created_at'] = nowIso;
              if ('${map['updated_at'] ?? ''}'.trim().isEmpty) map['updated_at'] = nowIso;
              if ('${map['date'] ?? ''}'.trim().isEmpty) map['date'] = nowIso;
              map['deleted_at'] ??= '';
              final rawCbId = map['cashbox_id'];
              final cbIdInt = rawCbId is int ? rawCbId : int.tryParse('$rawCbId');
              if (cbIdInt == null || !knownCashboxIds.contains(cbIdInt)) {
                final fallbackCb = snapMainCashboxId ??
                    (knownCashboxIds.isNotEmpty
                        ? (knownCashboxIds.first as num?)?.toInt()
                        : null);
                if (fallbackCb != null && fallbackCb > 0) {
                  map['cashbox_id'] = fallbackCb;
                }
              }
            }
            if (cols.contains('sync_state')) {
              map['sync_state'] = 'synced';
            }
            if (cols.contains('sync_status')) {
              map['sync_status'] = 'synced';
            }
            if (cols.contains('is_synced')) {
              map['is_synced'] = 1;
            }
            map.removeWhere((k, _) => !cols.contains(k));
            preparedRows.add(map);
            if (table == 'sections' && map['id'] != null) {
              knownSectionIds.add(map['id']);
            }
            if (table == 'item_categories' && map['id'] != null) {
              knownCategoryIds.add(map['id']);
            }
            if (table == 'items' && map['id'] != null) {
              knownItemIds.add(map['id']);
            }
            if (table == 'accounts' && map['id'] != null) {
              knownAccountIds.add(map['id']);
            }
            if (table == 'cashboxes' && map['id'] != null) {
              final cbIdNum = (map['id'] as num?)?.toInt() ??
                  int.tryParse('${map['id']}');
              if (cbIdNum != null) {
                knownCashboxIds.add(cbIdNum);
                if ('${map['deleted_at'] ?? ''}'.trim().isEmpty) {
                  final isMain = ((map['is_main'] as num?)?.toInt() ?? 0) == 1 ||
                      '${map['kind'] ?? ''}'.trim().toLowerCase() == 'main';
                  if (cbIdNum == canonCbForWs ||
                      (snapMainCashboxId == null && isMain) ||
                      snapMainCashboxId == null) {
                    snapMainCashboxId = cbIdNum;
                  }
                }
              }
            }
          } catch (e) {
            debugPrint('SnapshotApply insertAll($table) error: $e');
            if (criticalTables.contains(table)) {
              rethrow;
            }
          }
        }
        if (preparedRows.isEmpty) return;
        try {
          final batch = txn.batch();
          for (final row in preparedRows) {
            batch.insert(
              table,
              row,
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
          }
          await batch.commit(noResult: true);
        } catch (e) {
          if (criticalTables.contains(table)) {
            debugPrint('SnapshotApply batch($table) critical error: $e');
            rethrow;
          }
          // للجداول غير الحرجة فقط: تراجع صفي لعزل أي صف تالف دون إسقاط الجدول كله.
          for (final row in preparedRows) {
            try {
              await txn.insert(
                table,
                row,
                conflictAlgorithm: ConflictAlgorithm.replace,
              );
            } catch (rowErr) {
              debugPrint('SnapshotApply insertAll($table) row error: $rowErr');
            }
          }
        }
      }

      // 2أ) إدراج المنشأة الأب أولاً قبل المستخدمين والأجهزة والأصناف
      await insertAll('workspaces');
      // (3.71.0 — دخول نظيف) العضو يبقى في مساحة المجموعة وحدها: كل صف
      // محلي خارج اللقطة (مساحة شخصية ميتة) يُحذف — كان يظلل مسار
      // المزامنة ويبتلع طلبات المغادرة فلا تصل المدير.
      try {
        final snapWs = snap['workspaces'];
        if (snapWs is List && snapWs.isNotEmpty) {
          final keep = <String>[
            for (final r in snapWs)
              if (r is Map) '${r['id'] ?? ''}'.trim()
          ]..removeWhere((e) => e.isEmpty);
          if (keep.isNotEmpty) {
            await txn.update(
              'devices',
              {'workspace_id': keep.first},
              where:
                  'workspace_id NOT IN (${List.filled(keep.length, '?').join(',')})',
              whereArgs: keep,
            );
            await txn.delete(
              'workspaces',
              where:
                  'id NOT IN (${List.filled(keep.length, '?').join(',')})',
              whereArgs: keep,
            );
          }
        }
      } catch (e) {
        debugPrint('SnapshotApply cleanup extra workspaces error: $e');
      }
      // ترتيب محكم يحترم قيود المفاتيح الأجنبية: الأقسام/الفئات/الصناديق/المصروفات/المخازن/الموظفين أولاً ثم الأصناف والحسابات ثم الفواتير والحركات
      await insertAll('sections');
      await insertAll('categories');
      await insertAll('item_categories');
      await insertAll('users');
      await insertAll('devices');
      await insertAll('user_permissions');
      await insertAll('currencies');
      await insertAll('cashboxes');
      await insertAll('expense_categories');
      await insertAll('warehouses');
      await insertAll('employees');
      await insertAll('accounts');
      await insertAll('items');
      await insertAll('transactions');
      await insertAll('transaction_items');
      // إدراج بنود الفواتير المضمّنة إن وُجدت
      if (embeddedTxItems.isNotEmpty) {
        final tiInfo = await txn.rawQuery('PRAGMA table_info(transaction_items)');
        final tiCols = {for (final c in tiInfo) c['name'] as String};
        for (final rawLine in embeddedTxItems) {
          try {
            final lineMap = <String, Object?>{};
            rawLine.forEach((k, v) {
              if (k is String && tiCols.contains(k)) lineMap[k] = v as Object?;
            });
            if (tiCols.contains('created_at') && '${lineMap['created_at'] ?? ''}'.trim().isEmpty) {
              lineMap['created_at'] = nowIso;
            }
            if (tiCols.contains('updated_at') && '${lineMap['updated_at'] ?? ''}'.trim().isEmpty) {
              lineMap['updated_at'] = nowIso;
            }
            if (lineMap['item_id'] != null && !knownItemIds.contains(lineMap['item_id'])) {
              lineMap['item_id'] = null;
            }
            await txn.insert('transaction_items', lineMap,
                conflictAlgorithm: ConflictAlgorithm.replace);
          } catch (e) {
            debugPrint('SnapshotApply embeddedTxItems error: $e');
            rethrow;
          }
        }
      }
      await insertAll('vouchers');
      await insertAll('work_shifts');
      await insertAll('stock_moves');
      await insertAll('item_valuations');
      await insertAll('reminders');
      if (knownCashboxIds.isEmpty &&
          snap['cashbox_moves'] is List &&
          (snap['cashbox_moves'] as List).isNotEmpty) {
        final ensuredCb = await AppDatabase.consolidateLegacyMainCashbox(
          txn,
          workspaceId: wsId,
          allowCreateCanonical: true,
        );
        if (ensuredCb != null && ensuredCb > 0) {
          knownCashboxIds.add(ensuredCb);
          snapMainCashboxId ??= ensuredCb;
        }
      }
      await insertAll('cashbox_moves');
      await insertAll('warehouse_stocks');
      await insertAll('warehouse_transfers');
      await insertAll('warehouse_transfer_items');
      await insertAll('employee_ledger');
      await insertAll('pharmacy_drugs');
      await insertAll('pharmacy_batches');
      await insertAll('pharmacy_invoices');
      await insertAll('pharmacy_invoice_lines');
      await insertAll('pharmacy_purchases');
      await insertAll('pharmacy_shifts');
      await insertAll('pharmacy_movements');
      await insertAll('conversations');
      await insertAll('messages');
      await insertAll('trash');
      await insertAll('activity');
      await insertAll('templates');
      // ضمان البذر التلقائي لأرصدة المخازن والمصروفات وطبقة WAC إذا كانت اللقطة من إصدار سابق.
      try {
        await AppDatabase.migrateToV35(txn, workspaceId: wsId, allowCreateMainWarehouse: false);
      } catch (e) {
        debugPrint('SnapshotApply migrateToV35 warning: $e');
      }
      try {
        await AppDatabase.consolidateLegacyMainWarehouse(
          txn,
          workspaceId: wsId,
          allowCreateCanonical: false,
        );
      } catch (e) {
        debugPrint('SnapshotApply consolidateLegacyMainWarehouse warning: $e');
      }
      try {
        await AppDatabase.consolidateLegacyMainCashbox(
          txn,
          workspaceId: wsId,
          allowCreateCanonical: false,
        );
      } catch (e) {
        debugPrint('SnapshotApply consolidateLegacyMainCashbox warning: $e');
      }
      try {
        await AppDatabase.migrateToV36(txn, workspaceId: wsId);
      } catch (e) {
        debugPrint('SnapshotApply migrateToV36 warning: $e');
      }

      // 2ب) إعدادات المؤسسة: تُمسح إعدادات العمل القديمة على الجهاز المنضم
      // (اسم المؤسسة/العنوان/التذييل/الشعار القديم...) وتُستبدل بإعدادات
      // المجموعة القادمة في اللقطة — فلا يبقى اسم مؤسسته القديمة على السندات.
      const orgKeys = [
        'businessName',
        'businessNameEn',
        'address',
        'phone',
        'whatsapp',
        'managerName',
        'voucherFooter',
        'defaultVoucherNotes',
        'logo',
        'businessActivity',
        'org.icon.b64',
        'user_name',
        'profile_name',
        'profile_phone',
        'defaultCurrency',
      ];
      for (final k in orgKeys) {
        await txn.delete('settings', where: 'key = ?', whereArgs: [k]);
      }
      await txn.delete(
        'settings',
        where: "key LIKE 'item_conflict:%' OR key LIKE 'item_id_remap:%'",
      );
      Future<void> applyOrgSetting(String rawKey, Object? v) async {
        final k = rawKey == 'org_icon_b64' ? 'org.icon.b64' : rawKey;
        var val = '${v ?? ''}'.trim();
        if (k == 'logo' || !orgKeys.contains(k) || val.isEmpty) return;
        if (k == 'org.icon.b64') {
          val = await MediaPaths.compactOrgLogoBase64String(val);
        }
        await txn.insert(
          'settings',
          {'key': k, 'value': val},
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
      if (allowMediaSync) {
        await txn.insert(
          'settings',
          {'key': 'allow_cloud_media_sync', 'value': '1'},
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
      final orgSettings = snap['orgSettings'];
      if (orgSettings is Map) {
        for (final e in orgSettings.entries) {
          await applyOrgSetting('${e.key}', e.value);
        }
      }
      final settingsList = snap['settings'];
      if (settingsList is List) {
        for (final s in settingsList) {
          if (s is Map) {
            await applyOrgSetting('${s['key'] ?? ''}', s['value']);
          }
        }
      } else if (settingsList is Map) {
        for (final e in settingsList.entries) {
          await applyOrgSetting('${e.key}', e.value);
        }
      }
      final meta = snap['meta'] is Map ? (snap['meta'] as Map) : null;
      if (meta != null) {
        await applyOrgSetting('businessName',
            meta['storeName'] ?? meta['store_name'] ?? meta['businessName']);
        await applyOrgSetting('businessActivity', meta['businessActivity']);
        await applyOrgSetting('address', meta['address']);
        await applyOrgSetting('phone', meta['phone']);
        await applyOrgSetting('whatsapp', meta['phone'] ?? meta['whatsapp']);
        await applyOrgSetting('defaultCurrency', meta['defaultCurrency']);
        await applyOrgSetting('managerName',
            meta['owner_name'] ?? meta['clientName']);
        await applyOrgSetting(
            'org.icon.b64', meta['org_icon_b64'] ?? meta['org.icon.b64']);
      }
      // إعادة إنشاء ملف شعار المنشأة محلياً من org.icon.b64 وتحديث مرجع logo تلقائياً دائماً.
      try {
        final iconRows = await txn.query(
          'settings',
          columns: ['value'],
          where: "key = 'org.icon.b64'",
          limit: 1,
        );
        final iconVal =
            iconRows.isNotEmpty ? '${iconRows.first['value'] ?? ''}'.trim() : '';
        if (iconVal.isNotEmpty) {
          final logoPath = await MediaPaths.materializeOrgLogoBase64(iconVal);
          if (logoPath.isNotEmpty) {
            await txn.insert(
              'settings',
              {'key': 'logo', 'value': logoPath},
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
          }
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('snapshot_apply.L1075', e, stackTrace: st);
      }
      // 2ج) تحديث تاريخ أول استخدام للمستخدم/الجهاز المنضم لمنع ظهور أي إشعارات قديمة سابقة
      await txn.insert(
        'settings',
        {'key': 'first_use_at', 'value': DateTime.now().toIso8601String()},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );

      // 3) التحقق من دور هذا الجهاز (قاعدة المدير السيادية بدون تصعيد عبر البريد):
      final dev = await txn.query('devices',
          where: 'id = ?', whereArgs: [ourDeviceId], limit: 1);
      final hostId = '${snap['hostDeviceId'] ?? ''}'.trim();
      final isHost = ourDeviceId.isNotEmpty && hostId.isNotEmpty && ourDeviceId == hostId;
      final isHostOrOwner = isHost || mode == SnapshotApplyMode.ownerRestore;

      // تطهير مفاتيح المالك والبريد قبل تثبيت دور العضو لمنع أي تداخل أو تصعيد غير مشروع.
      if (!isHostOrOwner) {
        const memberPurgeKeys = [
          'account.email',
          'profile_email',
          'email',
          'user.email',
          'account.uid',
          'account.name',
          'account.idToken',
          'account.refreshToken',
          'creatorDeviceId',
        ];
        for (final k in memberPurgeKeys) {
          await txn.delete('settings', where: 'key = ?', whereArgs: [k]);
        }
        await txn.delete(
          'sync_meta',
          where:
              "key IN ('ownerDeviceId', 'selfRevoked', 'demotedToAgentBy', 'workspaceStatus')",
        );
      }

      if (isHostOrOwner) {
        // حماية سيادية: جهاز المدير يبقى مالكاً (is_owner = 1) ووضعه host دوماً
        await txn.update(
          'devices',
          {
            'is_owner': 1,
            'is_paired': 1,
            'revoked_at': '',
            'expelled_at': '',
            'updated_at': nowIso,
          },
          where: 'id = ?',
          whereArgs: [ourDeviceId],
        );
        // [R3-H04] تثبيت هوية المالك (users.is_me = 1) ذرياً داخل نفس المعاملة.
        if (mode == SnapshotApplyMode.ownerRestore) {
          final existingMe = await txn.query(
            'users',
            columns: const ['id'],
            where: "is_me = 1 AND COALESCE(deleted_at, '') = ''",
            limit: 1,
          );
          if (existingMe.isEmpty) {
            final adminRows = await txn.query(
              'users',
              columns: const ['id'],
              where: "role = 'admin' AND COALESCE(deleted_at, '') = ''",
              orderBy: 'id ASC',
              limit: 1,
            );
            if (adminRows.isNotEmpty) {
              await txn.update('users', {'is_me': 0});
              await txn.update(
                'users',
                {'is_me': 1, 'updated_at': nowIso},
                where: 'id = ?',
                whereArgs: [adminRows.first['id']],
              );
            }
          }
        }
        await txn.insert(
            'sync_meta',
            {
              'key': 'workspaceMode',
              'value': 'host',
            },
            conflictAlgorithm: ConflictAlgorithm.replace);
        await txn.insert(
            'sync_meta',
            {
              'key': 'ownerDeviceId',
              'value': ourDeviceId,
            },
            conflictAlgorithm: ConflictAlgorithm.replace);
      } else {
        // جهاز العضو الجديد المنضم — ضمان وجود سجل المنشأة الأب أولاً قبل إدراج/تحديث الجهاز
        await AppDatabase.ensureWorkspaceRow(txn, wsId);
        if (dev.isEmpty) {
          await txn.insert(
            'devices',
            {
              'id': ourDeviceId,
              'workspace_id': wsId,
              'name': 'جهاز عضو',
              'is_owner': 0,
              'is_paired': 1,
              'revoked_at': '',
              'expelled_at': '',
              'created_at': nowIso,
              'updated_at': nowIso,
            },
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
        } else {
          await txn.update(
            'devices',
            {
              'workspace_id': wsId,
              'is_owner': 0,
              'is_paired': 1,
              'revoked_at': '',
              'expelled_at': '',
              'updated_at': nowIso,
            },
            where: 'id = ?',
            whereArgs: [ourDeviceId],
          );
        }
        // ضبط وضع المساحة على "عضو"
        await txn.insert(
            'sync_meta',
            {
              'key': 'workspaceMode',
              'value': 'member',
            },
            conflictAlgorithm: ConflictAlgorithm.replace);

        // منشئ هذه المساحة هو المدير (hostId) وليس جهاز العضو
        if (hostId.isNotEmpty) {
          await txn.insert(
            'settings',
            {'key': 'creatorDeviceId', 'value': hostId},
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
        }
      }

      // 4) تثبيت مؤشرات المزامنة وحاجز المزامنة الذري والترقيم السريع (last_plu) ذرياً داخل نفس المعاملة
      var existingBarrierMs = 0;
      try {
        final bRows = await txn.query(
          'sync_meta',
          columns: ['value'],
          where: 'key = ?',
          whereArgs: ['atomic_sync_barrier:$wsId'],
          limit: 1,
        );
        if (bRows.isNotEmpty) {
          existingBarrierMs = _parseSyncMs(bRows.first['value']);
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('snapshot_apply.L1234', e, stackTrace: st);
      }

      await txn.delete('sync_meta',
          where: "key LIKE 'last_synced_cursor%' OR key LIKE 'lastCloudTs:%' "
              "OR key LIKE 'lastRosterPush:%' OR key LIKE 'lastLanTs:%' "
              "OR key LIKE 'last_plu:%'");
      final maxPluRows =
          await txn.rawQuery('SELECT COALESCE(MAX(plu), 0) AS m FROM items');
      final maxPlu = ((maxPluRows.firstOrNull?['m']) as num?)?.toInt() ?? 0;
      await txn.insert(
        'sync_meta',
        {'key': 'last_plu:$wsId', 'value': '$maxPlu'},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      final incomingWatermarkMs = serverWatermarkMs > 0
          ? serverWatermarkMs
          : _extractWatermarkMs(snap);
      final effectiveBarrierMs =
          math.max(existingBarrierMs, incomingWatermarkMs);
      if (effectiveBarrierMs > 0) {
        await txn.insert(
          'sync_meta',
          {'key': 'last_synced_cursor:$wsId', 'value': '$effectiveBarrierMs'},
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
        await txn.insert(
          'sync_meta',
          {'key': 'lastCloudTs:$wsId', 'value': '$effectiveBarrierMs'},
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
        await txn.insert(
          'sync_meta',
          {'key': 'snapshotThroughTs:$wsId', 'value': '$effectiveBarrierMs'},
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
        await txn.insert(
          'sync_meta',
          {'key': 'atomic_sync_barrier:$wsId', 'value': '$effectiveBarrierMs'},
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
    });
  }

}
