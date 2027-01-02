import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';

import '../../core/accounting.dart';
import '../../core/auth_config.dart';
import '../../core/activity_templates.dart';
import '../../core/database.dart';
import '../../core/device_names.dart';
import '../../core/diagnostic_logger.dart';
import '../../core/format.dart';
import '../../core/ids.dart';
import '../../core/item_conflict.dart';
import '../../core/media_paths.dart';
import '../../core/models.dart';
import '../../core/rbac.dart';
import '../repository.dart';
import 'chat_hooks.dart';
import 'conflict_resolver.dart';
import 'error_localization_mapper.dart';
import 'inventory_reconcile_guard.dart';
import 'operation.dart';
import 'stock_ledger_engine.dart';
import 'stock_write_gateway.dart';
import 'sync_entity_registry.dart';
import 'subscription_guard.dart';
import 'sync_activity.dart';
import 'sync_diagnostics.dart';
import 'sync_quarantine.dart';


/// ══════════════════════════════════════════════════════════════════════════
/// سلامة تطبيق العمليات الواردة — الحجر الصحي للمفاتيح الأجنبية (NO STUBS)
/// ══════════════════════════════════════════════════════════════════════════
/// العمليات تصل من السحابة مرتّبة حسب التبعية:
///   1) فرز الدفعة الواردة حسب التبعية (أقسام ← فئات ← أصناف ← فواتير ← حركات).
///   2) عند فقدان أي أب حقيقي (`account_id` / `item_id` / `category_id`...)،
///      تُعزل العملية بأمان في `sync_quarantine` بدل إنشاء سجلات وهمية
///      («صنف مؤقت» / «حساب مؤقت»)، وتُعاد معالجتها تلقائياً فور وصول الأب.

/// الجدول الأب لكل عمود مفتاح أجنبي معروف في المخطط.
const Map<String, String> kForeignParentTable = {
  'account_id': 'accounts',
  'from_id': 'accounts',
  'to_id': 'accounts',
  'item_id': 'items',
  'tx_id': 'transactions',
  'category_id': 'item_categories',
  'section_id': 'sections',
  'conversation_id': 'conversations',
  'from_warehouse_id': 'warehouses',
  'to_warehouse_id': 'warehouses',
  'employee_id': 'employees',
  'transfer_id': 'warehouse_transfers',
  'drug_id': 'pharmacy_drugs',
};

/// رتبة التبعية: الأصغر يُطبَّق أولاً (أقسام ← فئات ← أصناف ← فواتير).
int dependencyRank(SyncOperation op) {
  final base = switch (op.entityType) {
    EntityKind.section => 0,
    EntityKind.account ||
    EntityKind.category ||
    EntityKind.cashbox ||
    EntityKind.expenseCategory ||
    EntityKind.warehouse ||
    EntityKind.employee =>
      1,
    EntityKind.itemCategory => 2,
    EntityKind.item => 3,
    EntityKind.pharmacyDrug => 3,
    EntityKind.tx ||
    EntityKind.pharmacyBatch ||
    EntityKind.pharmacyInvoice ||
    EntityKind.pharmacyPurchase =>
      4,
    EntityKind.voucher ||
    EntityKind.stockMove ||
    EntityKind.reminder ||
    EntityKind.workShift ||
    EntityKind.cashboxMove ||
    EntityKind.warehouseStock ||
    EntityKind.warehouseTransfer ||
    EntityKind.employeeLedger ||
    EntityKind.pharmacyShift ||
    EntityKind.pharmacyMovement =>
      5,
    EntityKind.user || EntityKind.userPermission ||
    EntityKind.currency ||
    EntityKind.setting =>
      6,
    _ => 7,
  };
  // الحذف أخيراً دائماً: حذفُ أب قبل وصول أبنائه يمحوهم (ON DELETE CASCADE).
  return op.opType == OpKind.delete_ ? base + 100 : base;
}

/// نفس الرتبة لكن من خريطة العملية الخام (قبل تحويلها إلى SyncOperation)
/// — يُستخدم في الناقل حيث تُفرز المدخلات قبل فتح المعاملة.
int dependencyRankOfMap(Object? v) {
  if (v is! Map) return 99;
  final base = switch ('${v['entity_type'] ?? ''}') {
    'section' => 0,
    'account' ||
    'category' ||
    'cashbox' ||
    'expenseCategory' ||
    'warehouse' ||
    'employee' =>
      1,
    'itemCategory' => 2,
    'item' || 'pharmacyDrug' => 3,
    'tx' ||
    'pharmacyBatch' ||
    'pharmacyInvoice' ||
    'pharmacyPurchase' =>
      4,
    'voucher' ||
    'stockMove' ||
    'reminder' ||
    'workShift' ||
    'cashboxMove' ||
    'warehouseStock' ||
    'warehouseTransfer' ||
    'employeeLedger' ||
    'pharmacyShift' ||
    'pharmacyMovement' =>
      5,
    'user' || 'userPermission' || 'currency' || 'setting' => 6,
    _ => 7,
  };
  return '${v['op_type'] ?? ''}' == 'delete_' ? base + 100 : base;
}

/// جداول مساعدة مضمونة صراحةً ضمن معالجة العمليات البعيدة (بالتكامل مع `kSyncEntitySpecs`).
const Set<String> kExplicitRemoteSyncedTables = <String>{
  'categories',
  'reminders',
};

/// عمق الفئة داخل الدفعة الحالية لضمان تطبيق الفئة الأب قبل الفرعية
/// حتى لو وصلتا بنفس الملي ثانية على الخادم (مع حماية ضد الحلقات الدائرية).
int computeCategoryDepthInBatch(
  String entityId,
  Map<String, String?> parentById,
) {
  var depth = 0;
  var cur = parentById[entityId];
  final seen = <String>{entityId};
  while (cur != null && cur.isNotEmpty && seen.add(cur)) {
    depth++;
    if (!parentById.containsKey(cur)) break;
    cur = parentById[cur];
  }
  return depth;
}

/// بناء خريطة الأب (`id -> parent_id`) لعمليات الفئات داخل دفعة خام من الخرائط.
Map<String, String?> buildCategoryParentMapFromMaps(Iterable<Object?> values) {
  final out = <String, String?>{};
  for (final v in values) {
    if (v is! Map || '${v['entity_type'] ?? ''}' != 'itemCategory') continue;
    final eid = '${v['entity_id'] ?? ''}'.trim();
    if (eid.isEmpty) continue;
    Object? rawPayload = v['payload'];
    Map<dynamic, dynamic>? payloadMap;
    if (rawPayload is Map) {
      payloadMap = rawPayload;
    } else if (rawPayload is String && rawPayload.trim().startsWith('{')) {
      try {
        final decoded = jsonDecode(rawPayload);
        if (decoded is Map) payloadMap = decoded;
      } catch (e, st) {
        DiagnosticLogger.instance
            .recordError('sync.apply.cat_parent_map', e, stackTrace: st);
      }
    }
    final pidRaw = payloadMap?['parent_id'];
    final pid = pidRaw == null ? '' : '$pidRaw'.trim();
    out[eid] = (pid.isEmpty || pid == '0' || pid == 'null') ? null : pid;
  }
  return out;
}

/// فرز ثابت (stable) حسب التبعية، مع ترتيب طوبولوجي للفئات (الأب قبل الفرعية)
/// والحفاظ على ترتيب الأصل داخل الرتبة الواحدة.
List<SyncOperation> sortOperationsByDependency(Iterable<SyncOperation> ops) {
  final list = ops.toList();
  final catParentById = <String, String?>{};
  for (final o in list) {
    if (o.entityType == EntityKind.itemCategory && o.opType != OpKind.delete_) {
      final eid = o.entityId.trim();
      final pidRaw = o.payload['parent_id'];
      final pid = pidRaw == null ? '' : '$pidRaw'.trim();
      if (eid.isNotEmpty) {
        catParentById[eid] =
            (pid.isEmpty || pid == '0' || pid == 'null') ? null : pid;
      }
    }
  }
  final indexed = list.asMap().entries.toList();
  indexed.sort((a, b) {
    final c = dependencyRank(a.value).compareTo(dependencyRank(b.value));
    if (c != 0) return c;
    if (a.value.entityType == EntityKind.itemCategory &&
        b.value.entityType == EntityKind.itemCategory &&
        a.value.opType != OpKind.delete_ &&
        b.value.opType != OpKind.delete_) {
      final depthA = computeCategoryDepthInBatch(a.value.entityId.trim(), catParentById);
      final depthB = computeCategoryDepthInBatch(b.value.entityId.trim(), catParentById);
      if (depthA != depthB) return depthA.compareTo(depthB);
    }
    return a.key.compareTo(b.key);
  });
  return indexed.map((e) => e.value).toList();
}

/// (2026-09-24) يُفرغ `section_id` إن كان يشير إلى قسم غير موجود محلياً.
Future<void> nullDanglingSection(
  DatabaseExecutor txn,
  String table,
  Map<String, Object?> row,
) async {
  if (table != 'item_categories' && table != 'items') return;
  final sid = row['section_id'];
  if (sid == null) return;
  try {
    final found = await txn.query('sections',
        columns: ['id'], where: 'id = ?', whereArgs: [sid], limit: 1);
    if (found.isEmpty) row['section_id'] = null;
  } catch (_) {
    row['section_id'] = null;
  }
}

/// فحص وجود كافة السجلات الأب المطلوبة لهذا الصف قبل إدراجه أو تحديثه.
/// يُستثنى `section_id` الاختياري (تُفرّغ قيمته عبر `nullDanglingSection`).
/// عند غياب أي أب حقيقي، يعيد بياناته ليتم عزل العملية في `sync_quarantine`.
Future<({String table, String id})?> findMissingForeignParent(
  DatabaseExecutor txn,
  String table,
  Map<String, Object?> row,
  SyncOperation op, {
  List<Map<String, Object?>>? txLines,
  bool checkRequiredOnInsert = false,
}) async {
  for (final entry in row.entries) {
    if (entry.key == 'section_id') continue;
    // [SYN-H2] استكمال خريطة الآباء لحقول ERP الاختيارية والمرجعية
    final parent = switch ((table, entry.key)) {
      ('item_categories', 'parent_id') => 'item_categories',
      ('pharmacy_batches', 'drug_id') => 'pharmacy_drugs',
      ('pharmacy_invoice_lines', 'invoice_id') => 'pharmacy_invoices',
      ('cashbox_moves', 'cashbox_id') ||
      ('transactions', 'cashbox_id') ||
      ('vouchers', 'cashbox_id') ||
      ('employee_ledger', 'cashbox_id') ||
      ('work_shifts', 'cashbox_id') =>
        'cashboxes',
      ('warehouse_stocks', 'warehouse_id') ||
      ('transactions', 'warehouse_id') ||
      ('stock_moves', 'warehouse_id') =>
        'warehouses',
      ('cashbox_moves', 'voucher_id') => 'vouchers',
      ('transactions', 'expense_category_id') ||
      ('cashbox_moves', 'expense_category_id') =>
        'expense_categories',
      _ => kForeignParentTable[entry.key],
    };
    final id = entry.value;
    final isSelfTreeFk =
        table == 'item_categories' && entry.key == 'parent_id';
    if (parent == null || (parent == table && !isSelfTreeFk) || id == null) {
      continue;
    }
    final isNullableOptionalFk = entry.key == 'account_id' ||
        entry.key == 'from_id' ||
        entry.key == 'to_id' ||
        entry.key == 'category_id' ||
        entry.key == 'parent_id' ||
        entry.key == 'voucher_id' ||
        entry.key == 'expense_category_id' ||
        (entry.key == 'tx_id' && table != 'transaction_items') ||
        (entry.key == 'cashbox_id' && table != 'cashbox_moves') ||
        (entry.key == 'warehouse_id' && table != 'warehouse_stocks');
    final rawTrimmed = id is String ? id.trim() : null;
    final isEmptyStr = rawTrimmed != null && rawTrimmed.isEmpty;
    final isZeroNumOrStr = (id is num && id == 0) || rawTrimmed == '0';
    if (isEmptyStr || isZeroNumOrStr) {
      if (isNullableOptionalFk) {
        row[entry.key] = null;
        continue;
      }
      return (
        table: parent,
        id: isEmptyStr ? '<empty>' : '$id',
      );
    }
    if (isSelfTreeFk && '$id'.trim() == op.entityId.trim()) {
      row[entry.key] = null;
      continue;
    }
    try {
      final found = await txn.query(
        parent,
        columns: ['id'],
        where: 'id = ?',
        whereArgs: [id],
        limit: 1,
      );
      if (found.isEmpty) {
        // التطبيع المباشر للمعرّفات التراثية (<= 1000 أو مسجّلة كمرحّلة) نحو المخزن/الصندوق الرئيسي الحتمي
        // بدلاً من حجر العملية مؤقتاً وانتظار جولة تعافٍ متأخرة.
        final numericId = id is num ? id.toInt() : int.tryParse('$id'.trim());
        final ws = op.workspaceId.trim().isEmpty
            ? defaultWorkspaceIdConst
            : op.workspaceId.trim();
        if (parent == 'warehouses' && numericId != null && numericId > 0) {
          final legacySet = await AppDatabase.legacyMainWarehouseIds(txn, ws);
          if (numericId <= 1000 || legacySet.contains(numericId)) {
            final canonId = AppDatabase.canonicalMainWarehouseIdForWorkspace(ws);
            final canonHit = await txn.query(
              'warehouses',
              columns: const ['id'],
              where:
                  "id = ? AND workspace_id = ? AND COALESCE(deleted_at, '') = ''",
              whereArgs: [canonId, ws],
              limit: 1,
            );
            int? targetWhId = canonHit.isNotEmpty ? canonId : null;
            if (targetWhId == null) {
              final mainHit = await txn.query(
                'warehouses',
                columns: const ['id'],
                where:
                    "workspace_id = ? AND COALESCE(deleted_at, '') = '' AND (is_default = 1 OR UPPER(TRIM(COALESCE(code, ''))) = 'MAIN')",
                whereArgs: [ws],
                orderBy: 'is_default DESC, id ASC',
                limit: 1,
              );
              if (mainHit.isNotEmpty) {
                targetWhId = (mainHit.first['id'] as num?)?.toInt();
              }
            }
            if (targetWhId != null && targetWhId > 0) {
              row[entry.key] = targetWhId;
              continue;
            }
          }
        } else if (parent == 'cashboxes' && numericId != null && numericId > 0) {
          final legacySet = await AppDatabase.legacyMainCashboxIds(txn, ws);
          if (numericId <= 1000 || legacySet.contains(numericId)) {
            final canonId = AppDatabase.canonicalMainCashboxIdForWorkspace(ws);
            final canonHit = await txn.query(
              'cashboxes',
              columns: const ['id'],
              where:
                  "id = ? AND workspace_id = ? AND COALESCE(deleted_at, '') = ''",
              whereArgs: [canonId, ws],
              limit: 1,
            );
            int? targetCbId = canonHit.isNotEmpty ? canonId : null;
            if (targetCbId == null) {
              final mainHit = await txn.query(
                'cashboxes',
                columns: const ['id'],
                where:
                    "workspace_id = ? AND COALESCE(deleted_at, '') = '' AND (is_main = 1 OR LOWER(TRIM(COALESCE(kind, ''))) = 'main')",
                whereArgs: [ws],
                orderBy: 'is_main DESC, id ASC',
                limit: 1,
              );
              if (mainHit.isNotEmpty) {
                targetCbId = (mainHit.first['id'] as num?)?.toInt();
              }
            }
            if (targetCbId != null && targetCbId > 0) {
              row[entry.key] = targetCbId;
              continue;
            }
          }
        }
        return (table: parent, id: '$id');
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('sync.apply.L203', e, stackTrace: st);
    }
  }

  if (checkRequiredOnInsert) {
    final requiredFks = switch (table) {
      'stock_moves' || 'item_valuations' => const [('item_id', 'items')],
      'cashbox_moves' => const [('cashbox_id', 'cashboxes')],
      'warehouse_stocks' => const [
          ('warehouse_id', 'warehouses'),
          ('item_id', 'items'),
        ],
      'warehouse_transfers' => const [
          ('from_warehouse_id', 'warehouses'),
          ('to_warehouse_id', 'warehouses'),
        ],
      'employee_ledger' => const [('employee_id', 'employees')],
      'messages' => const [('conversation_id', 'conversations')],
      'pharmacy_batches' => const [('drug_id', 'pharmacy_drugs')],
      'pharmacy_invoice_lines' => const [('invoice_id', 'pharmacy_invoices')],
      _ => const <(String, String)>[],
    };
    for (final (col, parentTbl) in requiredFks) {
      final val = row[col];
      final str = val is String ? val.trim() : '${val ?? ''}'.trim();
      if (val == null || str.isEmpty || (val is num && val == 0) || str == '0') {
        return (
          table: parentTbl,
          id: str.isEmpty ? '<missing:$col>' : str,
        );
      }
    }
  }

  if ((table == 'transactions' || table == 'warehouse_transfers') &&
      txLines != null &&
      txLines.isNotEmpty) {
    final isTransferLines = table == 'warehouse_transfers';
    for (final line in txLines) {
      final rawItemId = line['item_id'];
      final rawStr = rawItemId is String ? rawItemId.trim() : null;
      final isEmptyOrZero = rawItemId == null ||
          (rawStr != null && rawStr.isEmpty) ||
          (rawItemId is num && rawItemId == 0) ||
          rawStr == '0';
      if (isEmptyOrZero) {
        if (isTransferLines) {
          return (
            table: 'items',
            id: (rawStr != null && rawStr.isNotEmpty) ? rawStr : '<empty>',
          );
        }
        line['item_id'] = null;
        continue;
      }
      final checkId = rawItemId;
      try {
        final found = await txn.query(
          'items',
          columns: ['id'],
          where: 'id = ?',
          whereArgs: [checkId],
          limit: 1,
        );
        if (found.isEmpty) {
          return (table: 'items', id: '$checkId');
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('sync.apply.L225', e, stackTrace: st);
      }
    }
  }
  return null;
}

/// تحرير قيد الفرادة على أسماء الفئات بدون أي حذف أعمى (No DELETE):
/// 1. إذا كان السجل المحلي القديم محذوفاً، يُحرر الاسم بإضافة لاحقة `(محذوف ...)`.
/// 2. إذا كان السجل المحلي القديم نشطاً، يُعاد ربط الأصناف والفئات الفرعية بالمعرف الوارد
///    وتُضاف لاحقة تمييز غير متلفة للاسم القديم بدل حذفه من قاعدة البيانات.
Future<void> _healCategoryNameConflict(
  DatabaseExecutor txn,
  String catName,
  Object newEntityId, {
  Object? parentId,
}) async {
  final cleanName = catName.trim();
  if (cleanName.isEmpty) return;

  // الفرادة في الشجرة ضمن نطاق الأب نفسه فقط (COALESCE(parent_id, 0)).
  // يمنع ذلك دمج فئتين فرعيتين تحت أبوين مختلفين أو تحويل فئة إلى أبٍ لنفسها.
  final normalizedParentId =
      (parentId == null || '$parentId'.trim().isEmpty || '$parentId'.trim() == '0')
          ? 0
          : (int.tryParse('$parentId'.trim()) ?? parentId);

  final dups = await txn.query(
    'item_categories',
    columns: ['id', 'deleted_at', 'name'],
    where:
        'name = ? COLLATE NOCASE AND id != ? AND COALESCE(parent_id, 0) = ?',
    whereArgs: [cleanName, newEntityId, normalizedParentId],
  );
  if (dups.isEmpty) return;

  for (final d in dups) {
    final dupId = d['id'];
    if (dupId == null) continue;
    final deletedAt = d['deleted_at']?.toString() ?? '';

    if (deletedAt.isNotEmpty) {
      final suffix = DateTime.now().millisecondsSinceEpoch;
      await txn.update(
        'item_categories',
        {'name': '$cleanName (محذوف $suffix)'},
        where: 'id = ?',
        whereArgs: [dupId],
      );
      continue;
    }

    try {
      await txn.update(
        'items',
        {'category_id': newEntityId},
        where: 'category_id = ?',
        whereArgs: [dupId],
      );
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('sync.apply.L274', e, stackTrace: st);
    }

    try {
      await txn.update(
        'item_categories',
        {'parent_id': newEntityId},
        where: 'parent_id = ? AND id != ?',
        whereArgs: [dupId, newEntityId],
      );
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('sync.apply.L283', e, stackTrace: st);
    }

    // تحرير قيد UNIQUE بدون حذف فعلي للسجل القديم
    await txn.update(
      'item_categories',
      {'name': '$cleanName (مؤرشف $dupId)'},
      where: 'id = ?',
      whereArgs: [dupId],
    );
  }
}

/// تحرير قيد الفرادة على أسماء الأقسام بدون حذف السجل القديم:
Future<void> _healSectionNameConflict(
  DatabaseExecutor txn,
  String sectionName,
  Object newEntityId,
) async {
  final cleanName = sectionName.trim();
  if (cleanName.isEmpty) return;

  final dups = await txn.query(
    'sections',
    columns: ['id', 'deleted_at', 'name'],
    where: 'name = ? COLLATE NOCASE AND id != ?',
    whereArgs: [cleanName, newEntityId],
  );
  if (dups.isEmpty) return;

  for (final d in dups) {
    final dupId = d['id'];
    if (dupId == null) continue;
    final deletedAt = d['deleted_at']?.toString() ?? '';

    if (deletedAt.isNotEmpty) {
      final suffix = DateTime.now().millisecondsSinceEpoch;
      await txn.update(
        'sections',
        {'name': '$cleanName (محذوف $suffix)'},
        where: 'id = ?',
        whereArgs: [dupId],
      );
      continue;
    }

    try {
      await txn.update(
        'item_categories',
        {'section_id': newEntityId},
        where: 'section_id = ?',
        whereArgs: [dupId],
      );
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('sync.apply.L335', e, stackTrace: st);
    }

    try {
      await txn.update(
        'items',
        {'section_id': newEntityId},
        where: 'section_id = ?',
        whereArgs: [dupId],
      );
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('sync.apply.L344', e, stackTrace: st);
    }

    await txn.update(
      'sections',
      {'name': '$cleanName (مؤرشف $dupId)'},
      where: 'id = ?',
      whereArgs: [dupId],
    );
  }
}

/// حظر دمج الحسابات المتشابهة في الاسم: كل حساب يظل كياناً مستقلاً
/// بفصل الاسم تلقائياً بلاحقة دون لمس العمليات أو السندات أو حذف أي حساب.
Future<void> _healAccountConflict(
  DatabaseExecutor txn,
  String accountName,
  Object newEntityId,
) async {
  final cleanName = accountName.trim();
  if (cleanName.isEmpty) return;

  final dups = await txn.query(
    'accounts',
    columns: ['id', 'deleted_at', 'name'],
    where: 'name = ? COLLATE NOCASE AND id != ?',
    whereArgs: [cleanName, newEntityId],
  );
  if (dups.isEmpty) return;

  for (final d in dups) {
    final dupId = d['id'];
    if (dupId == null) continue;
    final deletedAt = d['deleted_at']?.toString() ?? '';

    if (deletedAt.isNotEmpty) {
      final suffix = DateTime.now().millisecondsSinceEpoch;
      await txn.update(
        'accounts',
        {'name': '$cleanName (محذوف $suffix)'},
        where: 'id = ?',
        whereArgs: [dupId],
      );
      continue;
    }

    await txn.update(
      'accounts',
      {'name': '$cleanName (مستقل $dupId)'},
      where: 'id = ?',
      whereArgs: [dupId],
    );
  }
}

/// استخراج اسم الجهاز/المستخدم المدخل للصنف بدقة لعرضه في إشعار التعارض.
Future<String> _resolveItemCreatorName(
  DatabaseExecutor txn, {
  SyncOperation? op,
  Map<String, Object?>? itemRow,
  bool isLocal = false,
}) async {
  try {
    if (op != null && !isLocal) {
      for (final k in const ['created_by_name', 'device_name', 'user_name']) {
        final name = '${op.payload[k] ?? ''}'.trim();
        if (isPlaceholderDeviceName(name)) continue;
        return name;
      }
      if (op.deviceId.trim().isNotEmpty) {
        final devRows = await txn.query(
          'devices',
          columns: ['name'],
          where: 'id = ?',
          whereArgs: [op.deviceId.trim()],
          limit: 1,
        );
        for (final r in devRows) {
          final name = '${r['name'] ?? ''}'.trim();
          if (isPlaceholderDeviceName(name)) continue;
          return name;
        }
      }
      if (op.userId != null) {
        final uRows = await txn.query(
          'users',
          columns: ['name'],
          where: 'id = ?',
          whereArgs: [op.userId],
          limit: 1,
        );
        for (final r in uRows) {
          final name = '${r['name'] ?? ''}'.trim();
          if (isPlaceholderDeviceName(name)) continue;
          return name;
        }
      }
      if (op.deviceId.trim().isNotEmpty) return op.deviceId.trim();
      return 'جهاز عضو';
    }

    if (isLocal) {
      // 1) الإعدادات أولاً بالترتيب: profile.owner_name ثم account.name ثم sync.deviceName
      final stRows = await txn.query(
        'settings',
        columns: ['key', 'value'],
        where:
            "key IN ('profile.owner_name', 'account.name', 'sync.deviceName')",
      );
      final stMap = <String, String>{
        for (final r in stRows)
          '${r['key'] ?? ''}'.trim(): '${r['value'] ?? ''}'.trim(),
      };
      for (final k in const [
        'profile.owner_name',
        'account.name',
        'sync.deviceName',
      ]) {
        final name = (stMap[k] ?? '').trim();
        if (isPlaceholderDeviceName(name)) continue;
        return name;
      }

      // 2) حمولة العملية التأسيسية للصنف ثم اسم الجهاز في devices
      final itemId = itemRow?['id'];
      if (itemId != null) {
        final ops = await txn.query(
          'operations',
          columns: ['payload', 'device_id', 'user_id'],
          where: "entity_type = 'item' AND entity_id = ?",
          whereArgs: ['$itemId'],
          orderBy: 'version ASC, timestamp ASC',
          limit: 1,
        );
        if (ops.isNotEmpty) {
          final rawPayload = '${ops.first['payload'] ?? ''}';
          if (rawPayload.isNotEmpty) {
            try {
              final decoded = jsonDecode(rawPayload);
              if (decoded is Map) {
                for (final k in const [
                  'created_by_name',
                  'device_name',
                  'user_name',
                ]) {
                  final name = '${decoded[k] ?? ''}'.trim();
                  if (isPlaceholderDeviceName(name)) continue;
                  return name;
                }
              }
            } catch (e) {
              debugPrint('_resolveItemCreatorName payload decode error: $e');
            }
          }
          final devId = '${ops.first['device_id'] ?? ''}'.trim();
          if (devId.isNotEmpty) {
            final devRows = await txn.query(
              'devices',
              columns: ['name'],
              where: 'id = ?',
              whereArgs: [devId],
              limit: 1,
            );
            for (final r in devRows) {
              final name = '${r['name'] ?? ''}'.trim();
              if (isPlaceholderDeviceName(name)) continue;
              return name;
            }
          }
        }
      }

      // 3) جدول الأجهزة المحلية المقترنة
      final localDevs = await txn.query(
        'devices',
        columns: ['name'],
        where: "is_paired = 1 AND COALESCE(revoked_at,'') = ''",
        orderBy: 'is_owner DESC, updated_at DESC',
      );
      for (final r in localDevs) {
        final name = '${r['name'] ?? ''}'.trim();
        if (isPlaceholderDeviceName(name)) continue;
        return name;
      }

      // 4) جدول المستخدمين (is_me = 1) مع تخطي الأسماء الافتراضية مثل «المدير»
      final meRows = await txn.query(
        'users',
        columns: ['name'],
        where: "is_me = 1 AND COALESCE(deleted_at,'') = ''",
        limit: 1,
      );
      for (final r in meRows) {
        final name = '${r['name'] ?? ''}'.trim();
        if (isPlaceholderDeviceName(name)) continue;
        return name;
      }

      return 'هذا الجهاز';
    }
  } catch (e) {
    debugPrint('_resolveItemCreatorName error: $e');
  }
  return isLocal ? 'هذا الجهاز' : 'جهاز عضو';
}

/// حفظ سجل تعارض الأصناف، إنشاء إشعار الجرس وتنبيه البانر الفوري، ومزامنته للجهازين.
Future<void> _recordAndNotifyItemConflict(
  Repo repo,
  DatabaseExecutor txn,
  OfflineItemConflict conflict, {
  required String workspaceId,
  bool syncSetting = true,
}) async {
  final ws = workspaceId.trim().isEmpty ? 'default' : workspaceId.trim();
  final prev = await repo.itemConflictByKey(conflict.key, executor: txn);
  final unchanged = prev != null && prev.toJson() == conflict.toJson();

  await txn.insert(
    'settings',
    {'key': conflict.key, 'value': conflict.toJson()},
    conflictAlgorithm: ConflictAlgorithm.replace,
  );
  final existingNotif = await txn.query(
    'notifications',
    columns: ['id'],
    where: "entity_type = 'item_conflict' AND entity_id = ?",
    whereArgs: [conflict.key],
    limit: 1,
  );
  if (conflict.isPending) {
    final nowIso = DateTime.now().toIso8601String();
    if (existingNotif.isEmpty) {
      await txn.insert('notifications', {
        'workspace_id': ws,
        'title': conflict.notificationTitle,
        'body': conflict.notificationBody,
        'kind': 'warning',
        'seen': 0,
        'entity_type': 'item_conflict',
        'entity_id': conflict.key,
        'created_at': nowIso,
      });
      ItemConflictHooks.notifyConflict(conflict);
    } else if (!unchanged) {
      await txn.update(
        'notifications',
        {
          'title': conflict.notificationTitle,
          'body': conflict.notificationBody,
          'kind': 'warning',
          'seen': 0,
          'created_at': nowIso,
        },
        where: 'id = ?',
        whereArgs: [existingNotif.first['id']],
      );
      ItemConflictHooks.notifyConflict(conflict);
    }
  } else if (conflict.isResolved) {
    await txn.update(
      'notifications',
      {'seen': 1},
      where: "entity_type = 'item_conflict' AND entity_id = ?",
      whereArgs: [conflict.key],
    );
    ItemConflictHooks.notifyConflict(conflict);
  }

  if (syncSetting) {
    if (unchanged) return;
    try {
      await repo.queueOperation(
        entityType: EntityKind.setting,
        entityId: conflict.key,
        opType: OpKind.settings,
        payload: {'key': conflict.key, 'value': conflict.toJson()},
        executor: txn,
      );
    } catch (e) {
      debugPrint('_recordAndNotifyItemConflict queueOperation error: $e');
    }
  }
}

/// فحص وتسجيل تعارض الباركود (SKU) أو رقم الترقيم (PLU) بين صنفين مختلفين دون إتلاف الباركود.
Future<void> _detectAndNotifyBarcodeOrPluConflict(
  Repo repo,
  DatabaseExecutor txn, {
  required SyncOperation op,
  required int itemId,
  required String itemName,
  required String sku,
  int? originalCollidingId,
  Map<String, Object?>? idConflictOtherRow,
  required String now,
}) async {
  final cleanSku = sku.trim();
  final cleanName = itemName.trim();
  if (cleanName.isEmpty) return;

  Map<String, Object?>? skuDupRow;
  if (cleanSku.isNotEmpty) {
    final dups = await txn.query(
      'items',
      where:
          "LOWER(TRIM(sku)) = LOWER(TRIM(?)) AND id != ? AND COALESCE(is_deleted, 0) = 0 AND COALESCE(deleted_at, '') = ''",
      whereArgs: [cleanSku, itemId],
    );
    for (final d in dups) {
      final dName = '${d['name'] ?? ''}'.trim();
      if (dName.isEmpty ||
          dName == 'صنف' ||
          dName.startsWith('صنف مؤقت') ||
          dName.toLowerCase() == cleanName.toLowerCase()) {
        continue;
      }
      skuDupRow = d;
      break;
    }
  }

  final otherRow = skuDupRow ?? idConflictOtherRow;
  if (otherRow == null) return;
  final otherId = (otherRow['id'] as num?)?.toInt() ??
      int.tryParse('${otherRow['id'] ?? ''}') ??
      0;
  if (otherId <= 0 || otherId == itemId) return;

  final otherName = '${otherRow['name'] ?? ''}'.trim();
  final hasIdConflict = originalCollidingId != null;
  final hasSkuConflict = skuDupRow != null;
  if (!hasIdConflict && !hasSkuConflict) return;

  final conflictType = (hasIdConflict && hasSkuConflict)
      ? 'id_and_sku'
      : (hasIdConflict ? 'id' : 'sku');

  final firstId = otherId < itemId ? otherId : itemId;
  final secondId = otherId < itemId ? itemId : otherId;
  final conflictKey = 'item_conflict:${firstId}_$secondId';

  final existing = await repo.itemConflictByKey(conflictKey, executor: txn);
  if (existing != null && existing.isResolved) return;

  final localCreator = await _resolveItemCreatorName(
    txn,
    itemRow: otherRow,
    isLocal: true,
  );
  final incomingCreator = await _resolveItemCreatorName(txn, op: op);

  final item1IsOther = firstId == otherId;
  final conflict = OfflineItemConflict(
    key: conflictKey,
    conflictType: conflictType,
    originalCollidingId:
        originalCollidingId ?? existing?.originalCollidingId,
    sharedSku: hasSkuConflict ? cleanSku : '',
    item1Id: firstId,
    item1Name: item1IsOther ? otherName : cleanName,
    item1Creator: item1IsOther ? localCreator : incomingCreator,
    item2Id: secondId,
    item2Name: item1IsOther ? cleanName : otherName,
    item2Creator: item1IsOther ? incomingCreator : localCreator,
    status: 'pending',
    createdAt: (existing != null && existing.createdAt.isNotEmpty)
        ? existing.createdAt
        : now,
  );

  await _recordAndNotifyItemConflict(
    repo,
    txn,
    conflict,
    workspaceId: op.workspaceId,
    syncSetting: true,
  );
}

// تم إلغاء الدمج والحذف التلقائي للأصناف المتشابهة بالاسم نهائياً؛
// أي تداخل أو تعارض يُترك مستقلاً أو يُعالج يدوياً عبر المدير السيادي فقط.

/// (PR-3+) شفاء الأصناف العالقة بدون قسم تلقائياً:
/// عند وصول قسم جديد أو فئة مرتبطة بقسم، يتم ربط أي أصناف ذات `section_id IS NULL`
/// بالقسم المحدد في فئتها التابعة فوراً عبر استعلام محصّن بـ EXISTS.
Future<int> _autoHealOrphanItems(
  DatabaseExecutor db, {
  int? sectionId,
  int? categoryId,
}) async {
  try {
    String sql = '''
      UPDATE items 
      SET section_id = (
          SELECT ic.section_id 
          FROM item_categories ic 
          WHERE ic.id = items.category_id
      ),
      updated_at = ?
      WHERE (items.section_id IS NULL OR items.section_id = 0)
        AND items.category_id IS NOT NULL
        AND EXISTS (
          SELECT 1 FROM item_categories ic 
          WHERE ic.id = items.category_id 
            AND ic.section_id IS NOT NULL 
            AND ic.section_id > 0
            AND (ic.deleted_at IS NULL OR ic.deleted_at = '')
        )
    ''';
    final nowIso = DateTime.now().toIso8601String();
    final params = <Object?>[nowIso];
    if (categoryId != null) {
      sql += ' AND items.category_id = ?';
      params.add(categoryId);
    } else if (sectionId != null) {
      sql += ' AND items.category_id IN (SELECT id FROM item_categories WHERE section_id = ?)';
      params.add(sectionId);
    }
    return await db.rawUpdate(sql, params);
  } catch (_) {
    return 0;
  }
}


/// فحص ما إذا كان معرّف الصنف من المعرّفات المولّدة تلقائياً ضمن الحادثة التاريخية المحددة فقط.
/// لا يُفحص البايت المنخفض `(id & 0xFF)` بشكل عام لأن مولّد `newGlobalId()` يستخدم آخر 8 بتات
/// كعدّاد تسلسلي طبيعي (`_seq`) عند إنشاء أكثر من سجل في نفس الملي ثانية.
bool isKnownAutoSplitItemId(int id) {
  if (id <= 0) return false;
  if (id >= 1881541471252432897 && id <= 1881541471252432898) return true;
  if (id >= 1881793993336740609 && id <= 1881793993336740666) return true;
  if (id >= 1881848145177768449 && id <= 1881848145177768635) return true;
  return false;
}

extension ApplyRemoteOp on Repo {
  /// حركات المخزون التي طُبّقت كميتها الابتدائية عبر لقطة صنف يتيم (بلا سجل محلي سابق)
  /// لمنع خصمها مرتين في نفس الدفعة، مع ضمان تطبيق كافة الحركات التراكمية (Delta) للأصناف الموجودة.
  static const int _maxSnapshotAppliedMoveIds = 2000;
  static final Set<String> _snapshotAppliedMoveIds = <String>{};

  static void _recordSnapshotAppliedMoveId(String key) {
    if (_snapshotAppliedMoveIds.length >= _maxSnapshotAppliedMoveIds &&
        _snapshotAppliedMoveIds.isNotEmpty) {
      _snapshotAppliedMoveIds.remove(_snapshotAppliedMoveIds.first);
    }
    _snapshotAppliedMoveIds.add(key);
  }

  /// تفريغ سجل حركات اللقطة المطبّقة المؤقت (نهاية دورة السحب أو عند تبديل المنشأة).
  static void clearSnapshotAppliedMoveIds([String? workspaceId]) {
    final ws = workspaceId?.trim() ?? '';
    if (ws.isEmpty) {
      _snapshotAppliedMoveIds.clear();
    } else {
      final prefix = '$ws:';
      _snapshotAppliedMoveIds.removeWhere((k) => k.startsWith(prefix));
    }
  }

  /// Returns false for replay/ignored/conflicting operations. The caller owns
  /// the transaction, so entity data and the operation receipt commit together.
  Future<bool> applyRemoteOperation(
    DatabaseExecutor txn,
    SyncOperation op,
    ConflictResolver resolver, {
    Map<String, Map<String, String>?>? preverifiedTakeoverIdentities,
    void Function(String reason, String details)? onQuarantined,
  }) async {
    final table = _tableFor(op.entityType);
    final primaryKey = switch (op.entityType) {
      EntityKind.setting => 'key',
      EntityKind.currency => 'code',
      EntityKind.userPermission => 'user_email',
      _ => 'id',
    };
    if (op.opType == OpKind.settings && op.entityType != EntityKind.setting) {
      throw const FormatException('Invalid settings operation');
    }
    if (op.entityType == EntityKind.setting) {
      const localOnlySettings = <String>{
        'sync.deviceId',
        'sync.deviceName',
        'sync.hwFingerprint',
        'sync.workspaceId',
        'cloudBackendUrl',
        'cloudAutoSync',
        'cloudCode',
        'theme',
        'fontScale',
        'fontFamily',
        'account.type',
        'account.email',
        'account.uid',
        'account.name',
        'account.idToken',
        'account.refreshToken',
        'email',
        'profile_email',
        'user.email',
        'creatorDeviceId',
        'ownerDeviceId',
        'workspaceMode',
        'onboarding.done',
        'first_use_at',
        'allow_cloud_media_sync',
      };
      if (localOnlySettings.contains(op.entityId)) {
        return false;
      }
    }
    // ممنوع المزامنة خارج مساحة العمل الواحدة للمنشأة (بدون أي إعادة ربط تلقائية)
    final currentWs = requireWorkspaceId;
    if (op.workspaceId.isNotEmpty &&
        op.workspaceId != 'default' &&
        currentWs.isNotEmpty &&
        currentWs != 'default' &&
        op.workspaceId != currentWs) {
      return false;
    }

    // (2026-09-22) كيان من إصدار أحدث: نتجاهله صراحةً بدل كتابته في جدول
    // خاطئ (كان يسقط على transactions فيُتلف البيانات).
    if (op.entityType == EntityKind.unknown) return false;
    if (op.entityType == EntityKind.item) {
      final parsedItemId = int.tryParse(op.entityId) ?? 0;
      if (isKnownAutoSplitItemId(parsedItemId)) {
        return false;
      }
    }
    if (op.entityType == EntityKind.setting &&
        op.entityId.startsWith('item_conflict:')) {
      final rawVal = '${op.payload['value'] ?? ''}'.trim();
      final conflict =
          rawVal.isEmpty ? null : OfflineItemConflict.tryParseJson(rawVal);
      if (rawVal.isEmpty ||
          conflict == null ||
          isKnownAutoSplitItemId(conflict.item1Id) ||
          isKnownAutoSplitItemId(conflict.item2Id)) {
        await txn.delete(
          'settings',
          where: 'key = ?',
          whereArgs: [op.entityId],
        );
        await txn.delete(
          'notifications',
          where: "entity_type = 'item_conflict' AND entity_id = ?",
          whereArgs: [op.entityId],
        );
        await _insertStoredOperation(txn, op);
        return true;
      }
    }
    final seen = await txn.query('operations',
        columns: ['id'], where: 'id = ?', whereArgs: [op.id], limit: 1);
    if (seen.isNotEmpty) return false;

    String ownDevId = '';
    try {
      ownDevId = requireDeviceId;
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('sync.apply.L904', e, stackTrace: st);
    }

    var senderAuthorizedOwner = false;
    final isBulkReconcileOp =
        table == 'items' && op.payload['__reconciled'] == true;
    if (SovereignAuthorityGuard.isSovereignMutation(op) || isBulkReconcileOp) {
      senderAuthorizedOwner =
          await SovereignAuthorityGuard.isSenderAuthorizedOwner(
        txn,
        op,
        ownDeviceId: ownDevId,
      );
      if (!senderAuthorizedOwner) {
        final qDetails = isBulkReconcileOp
            ? 'Blocked non-owner device ${op.deviceId} from broadcasting bulk stock reconciliation on item:${op.entityId}'
            : 'Blocked non-owner device ${op.deviceId} from mutating ${op.entityType.name}:${op.entityId}';
        await SyncQuarantineStore.quarantineOp(
          txn,
          op: op,
          reason: SyncQuarantineStore.kReasonSovereignViolation,
          details: qDetails,
        );
        onQuarantined?.call(
          SyncQuarantineStore.kReasonSovereignViolation,
          qDetails,
        );
        return false;
      }
    }

    // حماية المخازن وأعلام التجاوز: رفض وحجر أي عملية غير مصرح بها من جهاز عضو
    // وتنبيه المالك دون المساس بالأرصدة.
    final isInvBypassOp = SovereignAuthorityGuard.hasInventoryBypassFlags(op);
    final isWhPrivOp =
        SovereignAuthorityGuard.isWarehousePrivilegeMutation(op);
    if (isInvBypassOp || isWhPrivOp) {
      var whAllowed =
          await SovereignAuthorityGuard.isSenderAuthorizedForWarehouse(
        txn,
        op,
        ownDeviceId: ownDevId,
      );
      if (!whAllowed &&
          !isInvBypassOp &&
          op.entityType == EntityKind.warehouseStock) {
        whAllowed =
            await SovereignAuthorityGuard.verifyWarehouseStockDerivationInDb(
          txn,
          op,
        );
      }
      if (!whAllowed) {
        final qDetails = isInvBypassOp
            ? 'Blocked non-owner device ${op.deviceId} from using inventory bypass flags on ${op.entityType.name}:${op.entityId}'
            : 'Blocked unauthorized device ${op.deviceId} without manage_warehouses from mutating ${op.entityType.name}:${op.entityId}';
        await SyncQuarantineStore.quarantineOp(
          txn,
          op: op,
          reason: SyncQuarantineStore.kReasonSovereignViolation,
          details: qDetails,
        );
        try {
          await txn.insert('notifications', {
            'workspace_id': op.workspaceId,
            'title': 'تم رفض عملية مخزنية غير مصرح بها',
            'body': isInvBypassOp
                ? 'تم حجر عملية من الجهاز (${op.deviceId}) حاولت استخدام صلاحية المالك في تعديل/صيانة المخزون.'
                : 'تم حجر عملية مخزنية (${op.entityType.name}) من الجهاز (${op.deviceId}) لعدم امتلاكه صلاحية إدارة المخازن.',
            'kind': 'warning',
            'seen': 0,
            'entity_type': 'security_warehouse',
            'entity_id': op.id,
            'created_at': DateTime.now().toIso8601String(),
          });
        } catch (e, st) {
          DiagnosticLogger.instance.recordError(
            'apply_remote.security_warehouse_alert',
            e,
            stackTrace: st,
          );
        }
        onQuarantined?.call(
          SyncQuarantineStore.kReasonSovereignViolation,
          qDetails,
        );
        return false;
      }
    }

    // (2026-09-28) حماية سيادية: لا يمكن لأي عملية سحابية قادمة من جهاز عضو
    // أن تعدل حساب المالك الرئيسي أو تخفض رتبته أو تحذفه. يُسمح فقط بتحديث
    // ملف المالك غير المُلغي/غير الخافض للرتبة إذا كان المرسل جهاز مالك شريك موثّق.
    // ⚠️ هام جداً: الاستعلام يتم حصرياً عبر `txn` لمنع Deadlock.
    if (table == 'users') {
      try {
        var isOwner = false;
        if (ownDevId.isNotEmpty) {
          final devRows = await txn.query(
            'devices',
            columns: ['is_owner'],
            where: 'id = ?',
            whereArgs: [ownDevId],
            limit: 1,
          );
          if (devRows.isNotEmpty) {
            isOwner = ((devRows.first['is_owner'] ?? 0) as int) == 1;
          }
        }
        if (isOwner) {
          final myUsers = await txn.query(
            'users',
            columns: ['id'],
            where: "is_me = 1 AND COALESCE(deleted_at,'') = ''",
            limit: 1,
          );
          if (myUsers.isNotEmpty &&
              '${myUsers.first['id']}' == op.entityId.toString()) {
            final payloadRole = '${op.payload['role'] ?? 'admin'}'.trim();
            final payloadActive =
                (op.payload['active'] as num?)?.toInt() ?? 1;
            final payloadDeleted =
                '${op.payload['deleted_at'] ?? ''}'.trim();
            final safeCoOwnerProfileUpdate = senderAuthorizedOwner &&
                op.deviceId.trim().isNotEmpty &&
                op.deviceId.trim() != ownDevId &&
                op.opType != OpKind.delete_ &&
                payloadRole == 'admin' &&
                payloadActive == 1 &&
                payloadDeleted.isEmpty;
            if (!safeCoOwnerProfileUpdate) {
              return false; // نرفض أي كتابة غير مخولة أو خافضة/حاذفة فوق مستخدم المالك السيادي
            }
          }
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('sync.apply.L974', e, stackTrace: st);
      }
    }

    final List<Map<String, Object?>> existing;
    if (table == 'warehouse_stocks') {
      final whId = op.payload['warehouse_id'];
      final itId = op.payload['item_id'];
      if (whId != null && itId != null) {
        existing = await txn.query(
          table,
          where: 'warehouse_id = ? AND item_id = ?',
          whereArgs: [whId, itId],
          limit: 1,
        );
      } else {
        existing = await txn.query(table,
            where: '$primaryKey = ?', whereArgs: [op.entityId], limit: 1);
      }
    } else if (table == 'cashbox_moves' && op.opType != OpKind.delete_) {
      final byPk = await txn.query(table,
          where: '$primaryKey = ?', whereArgs: [op.entityId], limit: 1);
      final rawTxId = op.payload['tx_id'];
      final txIdVal = rawTxId is int ? rawTxId : int.tryParse('$rawTxId');
      if (byPk.isEmpty && txIdVal != null && txIdVal > 0) {
        final wsNorm = op.workspaceId.trim().isEmpty
            ? defaultWorkspaceIdConst
            : op.workspaceId.trim();
        existing = await txn.query(
          table,
          where:
              "COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ? AND tx_id = ? AND COALESCE(TRIM(deleted_at), '') = ''",
          whereArgs: [wsNorm, wsNorm, txIdVal],
          orderBy: 'id ASC',
          limit: 1,
        );
      } else {
        existing = byPk;
      }
    } else {
      existing = await txn.query(table,
          where: '$primaryKey = ?', whereArgs: [op.entityId], limit: 1);
    }
    List<Map<String, Object?>> latest;
    try {
      latest = await txn.query('operations',
          where:
              'entity_type = ? AND entity_id = ? AND COALESCE(is_pre_snapshot, 0) = 0',
          whereArgs: [op.entityType.name, op.entityId],
          orderBy: 'version DESC, timestamp DESC',
          limit: 25);
    } on DatabaseException catch (e) {
      if ('$e'.contains('is_pre_snapshot')) {
        latest = await txn.query('operations',
            where: 'entity_type = ? AND entity_id = ?',
            whereArgs: [op.entityType.name, op.entityId],
            orderBy: 'version DESC, timestamp DESC',
            limit: 25);
      } else {
        rethrow;
      }
    }
    final localLatest = _selectLatestOperation(latest);

    // ══ القاعدة الصارمة (In-Place Upsert): تطابق معرّف الصنف (ID) يعني نفس الصنف 100% ══
    // يُمنع الفصل التلقائي أو توليد أرقام أصناف جديدة كلياً؛ يُحسم التحديث في مكانه
    // لصاحب الطابع الزمني/الإصدار الأحدث فقط.
    final shouldApply = resolver.decide(
      incoming: op,
      exists: existing.isNotEmpty,
      localVersion: localLatest?.version ?? 0,
      localLatest: localLatest,
    );
    if (!shouldApply) {
      if (existing.isEmpty &&
          op.opType == OpKind.delete_ &&
          (localLatest == null ||
              op.timestamp.compareTo(localLatest.timestamp) >= 0)) {
        await _insertStoredOperation(txn, op);
      }
      return false;
    }

    if (table == 'items' &&
        existing.isNotEmpty &&
        op.opType != OpKind.delete_) {
      final existingRow = existing.first;
      final existingName = '${existingRow['name'] ?? ''}'.trim();
      final isStubRow = existingName.isEmpty ||
          existingName == 'صنف' ||
          existingName.startsWith('صنف مؤقت');
      // (__reconciled أُزيل عمداً من الاستثناء حتى لا تتجاوز رسالة مصالحة
      // قديمة متأخرة فحص حداثة الوقت وتطمس رصيداً أحدث).
      final isControlOp = op.payload['__from_stock_move'] != null ||
          op.payload['__from_stock_move_delete'] != null ||
          op.payload['__conflict_resolved'] == true;
      if (!isStubRow && !isControlOp) {
        final payloadItemMs =
            safeParseNullableDateTime(op.payload['updated_at'])
                    ?.millisecondsSinceEpoch ??
                safeParseNullableDateTime(op.payload['created_at'])
                    ?.millisecondsSinceEpoch ??
                0;
        final incomingEffMs = op.serverTimeMs > 0
            ? op.serverTimeMs
            : (payloadItemMs > 0
                ? payloadItemMs
                : (safeParseNullableDateTime(op.timestamp)
                        ?.millisecondsSinceEpoch ??
                    safeParseNullableDateTime(op.deviceTime)
                        ?.millisecondsSinceEpoch ??
                    0));
        final existingRowMs =
            safeParseNullableDateTime(existingRow['updated_at'])
                    ?.millisecondsSinceEpoch ??
                safeParseNullableDateTime(existingRow['created_at'])
                    ?.millisecondsSinceEpoch ??
                0;
        // منع أي عملية إنشاء قديمة أو عملية تحمل updated_at أقدم من تحديث الصنف المحلي
        // من إرجاع اسم الصنف أو باركوده أو سعره إلى ما قبل التعديل.
        if (existingRowMs > 0 &&
            ((payloadItemMs > 0 && payloadItemMs < existingRowMs) ||
                (localLatest == null &&
                    incomingEffMs > 0 &&
                    incomingEffMs < existingRowMs))) {
          if (op.payload['__media_backfill'] == 1 ||
              op.payload['__media_backfill'] == true) {
            final tb = op.payload['thumb_b64'];
            if (tb is String && tb.trim().isNotEmpty) {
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
                DiagnosticLogger.instance.recordError('sync.apply.L1092', e, stackTrace: st);
              }
              final allowMediaSync =
                  SubscriptionGuard.isLocalMediaSyncAllowed(localAllowMediaRaw);
              if (allowMediaSync) {
                final localImg = await MediaPaths.materializeThumbBase64(tb);
                if (localImg.isNotEmpty) {
                  await txn.update(
                    'items',
                    {'image': localImg},
                    where: 'id = ?',
                    whereArgs: [existingRow['id']],
                  );
                  await _insertStoredOperation(txn, op);
                  return true;
                }
              }
            }
          }
          return false;
        }
      }
    }
    if (table == 'users' &&
        existing.isNotEmpty &&
        op.opType != OpKind.delete_) {
      final payloadUserMs =
          safeParseNullableDateTime(op.payload['updated_at'])
                  ?.millisecondsSinceEpoch ??
              0;
      final incomingEffMs = op.serverTimeMs > 0
          ? op.serverTimeMs
          : (payloadUserMs > 0
              ? payloadUserMs
              : (safeParseNullableDateTime(op.timestamp)
                      ?.millisecondsSinceEpoch ??
                  safeParseNullableDateTime(op.deviceTime)
                      ?.millisecondsSinceEpoch ??
                  0));
      final existingUserMs =
          safeParseNullableDateTime(existing.first['updated_at'])
                  ?.millisecondsSinceEpoch ??
              0;
      if (existingUserMs > 0 &&
          ((payloadUserMs > 0 && payloadUserMs < existingUserMs) ||
              (localLatest == null &&
                  incomingEffMs > 0 &&
                  incomingEffMs < existingUserMs))) {
        return false;
      }
    }

    // سطور الفاتورة تُنقل داخل حمولة العملية المالية (ليست كيانًا مستقلًا).
    final rawLines = op.entityType == EntityKind.pharmacyInvoice
        ? (op.payload['lines'] ?? op.payload['items'])
        : op.payload['items'];
    final lines = rawLines is List
        ? rawLines.whereType<Map>().map(Map<String, Object?>.from).toList()
        : null;

    final tableInfo = await txn.rawQuery('PRAGMA table_info($table)');
    final columns = tableInfo.map((c) => c['name'] as String).toSet();
    final now = DateTime.now().toIso8601String();
    final row = <String, Object?>{
      for (final entry in op.payload.entries)
        if (entry.key != 'items' &&
            !(op.entityType == EntityKind.pharmacyInvoice &&
                entry.key == 'lines') &&
            columns.contains(entry.key) &&
            entry.key != primaryKey &&
            !(table == 'users' && entry.key == 'is_me'))
          entry.key: entry.value,
      if (columns.contains('workspace_id')) 'workspace_id': op.workspaceId,
      if (columns.contains('updated_at'))
        'updated_at': (table == 'items'
                ? safeParseNullableDateTime(op.payload['updated_at'])
                    ?.toIso8601String()
                : null) ??
            now,
      if (columns.contains('sync_state')) 'sync_state': 'synced',
      if (columns.contains('sync_status')) 'sync_status': 'synced',
      if (columns.contains('is_synced')) 'is_synced': 1,
    };
    // رسالة دردشة تشير لمحادثة غير موجودة محلياً: أنشئ المحادثة أولاً
    // (قيد المفتاح الأجنبي conversation_id) — عنوانها يأتي في الحمولة.
    if (op.entityType == EntityKind.message) {
      final rawConvId = op.payload['conversation_id'];
      final convId = rawConvId is num
          ? rawConvId.toInt()
          : int.tryParse('${rawConvId ?? ''}'.trim());
      if (convId != null && convId > 0) {
        row['conversation_id'] = convId;
        final conv = await txn.query('conversations',
            where: 'id = ?', whereArgs: [convId], limit: 1);
        if (conv.isEmpty) {
          await txn.insert('conversations', {
            'id': convId,
            'workspace_id': op.workspaceId,
            'title': (op.payload['conv_title'] as String?) ?? 'محادثة',
            'created_at': now,
            'updated_at': now,
          });
        }
      } else {
        row.remove('conversation_id');
      }
      // مرفق دردشة وارد (صورة/فيديو/ملف/صوت): الملف مضمّن base64 في
      // الحمولة — نعيد بناءه محلياً ونوجّه payload لمساره الجديد.
      final b64 = op.payload['file_b64'];
      if (b64 is String && b64.isNotEmpty) {
        try {
          final bytes = base64Decode(b64);
          final dir = await getApplicationDocumentsDirectory();
          final folder = Directory('${dir.path}/chat_media');
          await folder.create(recursive: true);
          final rawName = (op.payload['file_name'] as String?) ?? 'file';
          final safeName = rawName.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
          final local = File('${folder.path}/${op.entityId}_$safeName');
          await local.writeAsBytes(bytes, flush: true);
          // مسار نسبي (chat_media/...) لا مطلق — المطلق يتغيّر بين
          // الأجهزة وتحديثات النظام؛ التحويل يحدث وقت العرض.
          await MediaPaths.ensureDocsDir();
          row['payload'] = jsonEncode({
            'name': rawName,
            'size': bytes.length,
            'path': MediaPaths.toRelative(local.path),
          });
        } catch (e, st) {
          // فشل حفظ المرفق لا يمنع وصول الرسالة نفسها.
          DiagnosticLogger.instance.recordError('sync.apply.c1', e, stackTrace: st);
        }
      }
    } else if (op.entityType == EntityKind.item &&
        columns.contains('image')) {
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
        DiagnosticLogger.instance.recordError('sync.apply.L1224', e, stackTrace: st);
      }
      final allowMediaSync =
          SubscriptionGuard.isLocalMediaSyncAllowed(localAllowMediaRaw);
      final thumbB64 = op.payload['thumb_b64'];
      if (allowMediaSync && thumbB64 is String && thumbB64.trim().isNotEmpty) {
        final localImg = await MediaPaths.materializeThumbBase64(thumbB64);
        if (localImg.isNotEmpty) {
          row['image'] = localImg;
        }
      } else if (op.payload['image_cleared'] == 1 ||
          (allowMediaSync &&
              op.payload.containsKey('thumb_b64') &&
              '${op.payload['thumb_b64'] ?? ''}'.trim().isEmpty)) {
        row['image'] = '';
      } else {
        // إذا لم تحمل العملية مصغّرة مسموحاً بها أو كانت مزامنة صور الأصناف معطّلة:
        // نحافظ على الصورة المحلية الموجودة مسبقاً، ونمنع تخزين مسار ملف يخص جهازاً آخر ولا يوجد محلياً.
        final rawImg = '${row['image'] ?? ''}'.trim();
        final rawExistsLocally = rawImg.isNotEmpty &&
            File(MediaPaths.toAbsolute(rawImg)).existsSync();
        if (!rawExistsLocally) {
          final prevImg = existing.isNotEmpty
              ? '${existing.first['image'] ?? ''}'.trim()
              : '';
          final prevExistsLocally = prevImg.isNotEmpty &&
              File(MediaPaths.toAbsolute(prevImg)).existsSync();
          row['image'] = prevExistsLocally ? prevImg : '';
        }
      }
    }

    switch (op.opType) {
      case OpKind.create:
      case OpKind.update:
      case OpKind.settings:
        // إفراغ section_id الاختياري إذا غاب قسمه، ثم فحص الآباء الحقيقيين وعزل الناقص في sync_quarantine
        final isWhDerivedMove = op.entityType == EntityKind.warehouseStock &&
            (op.payload['__from_stock_move'] != null ||
                op.payload['__from_stock_move_delete'] != null);
        await nullDanglingSection(txn, table, row);
        final missingParent = await findMissingForeignParent(
          txn,
          table,
          row,
          op,
          txLines: (table == 'transactions' || table == 'warehouse_transfers')
              ? lines
              : null,
          checkRequiredOnInsert: existing.isEmpty && !isWhDerivedMove,
        );
        if (missingParent != null) {
          final qDetails =
              'Deferred ${op.entityType.name}:${op.entityId} awaiting ${missingParent.table}:${missingParent.id}';
          await SyncQuarantineStore.quarantineOp(
            txn,
            op: op,
            reason: SyncQuarantineStore.kReasonMissingParentFk,
            missingParentTable: missingParent.table,
            missingParentId: missingParent.id,
            details: qDetails,
          );
          onQuarantined?.call(
            SyncQuarantineStore.kReasonMissingParentFk,
            qDetails,
          );
          return false;
        }

        var skipDefaultUpsert = false;
        if (op.entityType == EntityKind.warehouseStock) {
          final hasFromStockMove = op.payload['__from_stock_move'] != null ||
              op.payload['__from_stock_move_delete'] != null;
          final isWhSeed = op.payload['__is_wh_seed'] == 1 ||
              op.payload['__is_wh_seed'] == true;
          final rawWhDelta = op.payload['__wh_stock_delta'];
          if (hasFromStockMove) {
            // [POS-C1] حركات المخزون (stockMove) هي مصدر الدلتا الحقيقي؛
            // لا نسمح للقطة warehouseStock المصاحبة بطمس مبيعات جهاز آخر أوفلاين.
            skipDefaultUpsert = true;
          } else if (isWhSeed && existing.isNotEmpty) {
            // [POS-C1] الترحيل الافتتاحي للمخزن الرئيسي لا يكتب فوق صف موجود بالفعل.
            skipDefaultUpsert = true;
          } else if (rawWhDelta is num && rawWhDelta != 0) {
            final whId = (op.payload['warehouse_id'] as num?)?.toInt();
            final itId = (op.payload['item_id'] as num?)?.toInt();
            if (whId != null && whId > 0 && itId != null && itId > 0) {
              await _applyWarehouseDeltaInTxn(
                txn,
                workspaceId: op.workspaceId,
                warehouseId: whId,
                rawItemId: itId,
                delta: rawWhDelta.toDouble(),
                setExact: false,
                now: now,
                fallbackItemUpdate: false,
              );
              skipDefaultUpsert = true;
            }
          }
        }

        if (!skipDefaultUpsert && existing.isNotEmpty) {
          if (row.isNotEmpty) {
            final opMs = op.serverTimeMs > 0
                ? op.serverTimeMs
                : (safeParseNullableDateTime(op.timestamp)
                        ?.millisecondsSinceEpoch ??
                    (safeParseNullableDateTime(op.deviceTime)
                            ?.millisecondsSinceEpoch ??
                        0));

            if (table == 'items') {
              final isResyncOrRestore = op.payload['__from_resync'] == 1 ||
                  op.payload['__from_backup_restore'] == 1 ||
                  op.payload['__reconciled'] == true;
              if (isResyncOrRestore && existing.isNotEmpty) {
                final localUpdMs = safeParseNullableDateTime(
                      existing.first['updated_at'],
                    )?.millisecondsSinceEpoch ??
                    0;
                if (localUpdMs > opMs) {
                  if (op.payload['__reconciled'] != true) {
                    row.remove('buy_price');
                    row.remove('sell_price');
                  }
                  row.remove('quantity');
                }
              }
              final existingName =
                  '${existing.first['name'] ?? ''}'.trim();
              final isStubRow = existingName == 'صنف';
              if (op.opType == OpKind.create && row.containsKey('quantity')) {
                if (isStubRow) {
                  // الصف المحلي مؤقت (Stub) أُنشئ عند وصول حركات مخزون سابقة:
                  // نجمع رصيد الحركات المتراكم في الـ Stub مع الكمية التأسيسية للصنف.
                  final stubDelta =
                      (existing.first['quantity'] as num?)?.toDouble() ?? 0.0;
                  final createQty =
                      (row['quantity'] as num?)?.toDouble() ?? 0.0;
                  row['quantity'] = createQty + stubDelta;
                } else {
                  // الصنف موجود مسبقاً (مثلاً من نسخة احتياطية/لقطة ثم أُعيد سحب سجل العمليات):
                  // إذا كانت هناك حركات مخزون مسجلة محلياً لهذا الصنف، لا نسمح لعملية
                  // التأسيس القديمة (create) بتصفير أثر المبيعات وإعادة الكمية للقيمة الابتدائية.
                  final hasMoves = await txn.query(
                    'stock_moves',
                    columns: ['id'],
                    where:
                        "item_id = ? AND (deleted_at IS NULL OR deleted_at = '')",
                    whereArgs: [op.entityId],
                    limit: 1,
                  );
                  if (hasMoves.isNotEmpty) {
                    row.remove('quantity');
                  }
                }
              } else if (op.opType == OpKind.update &&
                  row.containsKey('quantity')) {
                final moveRefId = op.payload['__from_stock_move'];
                final isFromStockMove = moveRefId != null ||
                    op.payload['__from_stock_move_delete'] != null;
                final isQtyUnchangedMetaEdit = op.payload['__qty_changed'] == 0;
                final isLegacyStockCompanion =
                    !op.payload.containsKey('name') &&
                        op.payload.containsKey('quantity');
                if (isQtyUnchangedMetaEdit && !isStubRow) {
                  row.remove('quantity');
                } else if (isFromStockMove) {
                  if (!isStubRow) {
                    // منع الكتابة الفوقية للكمية (No Snapshot Overwrite on Stock):
                    // لا نسمح للقطة الصنف القادمة من جهاز كان يعمل أوفلاين (مثل quantity = 0)
                    // أن تمسح كمية الصنف المحلية، بل نترك التعديل لحركة المخزون التراكمية (Delta).
                    row.remove('quantity');
                  } else if (moveRefId != null) {
                    _recordSnapshotAppliedMoveId(
                        '${op.workspaceId}:$moveRefId');
                  }
                } else if (isLegacyStockCompanion && !isStubRow) {
                  row.remove('quantity');
                }
              }

              final isIncomingDeleted = op.opType == OpKind.delete_ ||
                  ((op.payload['is_deleted'] as num?)?.toInt() ?? 0) == 1 ||
                  (op.payload['deleted_at'] != null &&
                      '${op.payload['deleted_at']}'.trim().isNotEmpty &&
                      '${op.payload['deleted_at']}'.trim().toLowerCase() !=
                          'null');
              final isLocallyDeleted = existing.isNotEmpty &&
                  (((existing.first['is_deleted'] as num?)?.toInt() ?? 0) ==
                          1 ||
                      (existing.first['deleted_at'] != null &&
                          '${existing.first['deleted_at']}'.trim().isNotEmpty &&
                          '${existing.first['deleted_at']}'.trim() != 'null'));
              final isExplicitRestore = op.payload['restore_op_id'] != null &&
                  '${op.payload['restore_op_id']}'.trim().isNotEmpty;
              final localDelMs = safeParseNullableDateTime(
                    existing.first['deleted_at'],
                  )?.millisecondsSinceEpoch ??
                  0;
              final isOpNewerThanDel = opMs > localDelMs;

              if (isIncomingDeleted) {
                row['is_deleted'] = 1;
                row['is_active'] = 0;
                final incDelAt = '${op.payload['deleted_at'] ?? ''}'.trim();
                row['deleted_at'] =
                    (incDelAt.isNotEmpty && incDelAt.toLowerCase() != 'null')
                        ? incDelAt
                        : (existing.first['deleted_at']
                                    ?.toString()
                                    .trim()
                                    .isNotEmpty ==
                                true
                            ? existing.first['deleted_at']
                            : now);
              } else if (isLocallyDeleted &&
                  !isExplicitRestore &&
                  !isOpNewerThanDel) {
                // الحذف المحلي أحدث من العملية الواردة — نبقي الصنف محذوفاً (اعتماد الأحدث)
                row['is_deleted'] = 1;
                row['is_active'] = 0;
                row['deleted_at'] = existing.first['deleted_at'];
              } else if (op.opType != OpKind.delete_) {
                // العملية الواردة أحدث من الحذف أو الصنف ليس محذوفاً — اعتماد الأحدث
                row['is_deleted'] = 0;
                row['is_active'] = 1;
                row['deleted_at'] = '';
              }
            }
            if ((table == 'sections' || table == 'item_categories' || table == 'accounts') &&
                op.opType != OpKind.delete_) {
              final localDel = existing.first['deleted_at']?.toString() ?? '';
              final localDelMs =
                  safeParseNullableDateTime(localDel)?.millisecondsSinceEpoch ??
                      0;
              if (localDel.isNotEmpty && localDelMs > opMs) {
                // الحذف المحلي أحدث — نحتفظ بالحذف
                row['deleted_at'] = localDel;
              } else {
                row['deleted_at'] = '';
              }
            }
            if (table == 'item_categories' && row.containsKey('name')) {
              final catName = row['name']?.toString().trim() ?? '';
              if (catName.isNotEmpty) {
                await _healCategoryNameConflict(
                  txn,
                  catName,
                  op.entityId,
                  parentId: row['parent_id'] ?? existing.first['parent_id'],
                );
              }
            } else if (table == 'sections' && row.containsKey('name')) {
              final secName = row['name']?.toString().trim() ?? '';
              if (secName.isNotEmpty) {
                await _healSectionNameConflict(txn, secName, op.entityId);
              }
            } else if (table == 'accounts' && row.containsKey('name')) {
              final accName = row['name']?.toString().trim() ?? '';
              if (accName.isNotEmpty) {
                await _healAccountConflict(txn, accName, op.entityId);
              }
            }
            if (op.entityType == EntityKind.workShift) {
              // [FIN-C3] حماية حالة الوردية المغلقة محلياً من الارتداد إلى مفتوحة/معلّقة عبر عملية متأخرة
              final localStatus = '${existing.first['status'] ?? ''}'.trim();
              final incomingStatus = '${row['status'] ?? ''}'.trim();
              if (localStatus == 'closed' &&
                  (incomingStatus == 'open' || incomingStatus == 'parked')) {
                row.remove('status');
                row.remove('closed_at');
                row.remove('closing_cash_expected');
                row.remove('closing_cash_actual');
                row.remove('cash_variance');
                row.remove('notified_at');
              }
            }
            if (table == 'stock_moves') {
              // (3.99.34 — صيانة بدون مساس بالأرصدة) عند ربط حركة يتيمة بالمخزن الرئيسي
              // من أداة صحة البيانات (بدون تغيير كمية أو نوع)، نطبّق تحديث التعريف فقط.
              final isNoStockDeltaRepair = op.payload['__no_stock_delta'] == 1 ||
                  op.payload['__no_stock_delta'] == true;
              if (op.opType == OpKind.update && isNoStockDeltaRepair) {
                final patch = <String, Object?>{};
                if (row.containsKey('warehouse_id')) {
                  patch['warehouse_id'] = row['warehouse_id'];
                }
                if (row.containsKey('notes')) {
                  patch['notes'] = row['notes'];
                }
                if (columns.contains('updated_at')) {
                  patch['updated_at'] = '${row['updated_at'] ?? now}';
                }
                if (patch.isNotEmpty) {
                  await AppDatabase.runWithStockMoveResetAllowed(txn, () async {
                    await txn.update(
                      'stock_moves',
                      patch,
                      where: 'id = ?',
                      whereArgs: [op.entityId],
                    );
                  });
                }
              } else if (op.opType == OpKind.update) {
                try {
                  final alreadyAppliedUpd = await txn.query(
                    'stock_moves',
                    columns: const ['id'],
                    where: 'notes LIKE ?',
                    whereArgs: ['%[remote_upd:${op.id}]%'],
                    limit: 1,
                  );
                  if (alreadyAppliedUpd.isEmpty) {
                    final oldMove = existing.first;
                    final origMoveId = (oldMove['id'] as num?)?.toInt();
                    final oldDeleted =
                        '${oldMove['deleted_at'] ?? ''}'.trim().isNotEmpty;
                    final newDeleted =
                        '${row.containsKey('deleted_at') ? (row['deleted_at'] ?? '') : (oldMove['deleted_at'] ?? '')}'
                            .trim()
                            .isNotEmpty;
                    final oldItemId = oldMove['item_id'];
                    final newItemId =
                        row.containsKey('item_id') ? row['item_id'] : oldItemId;
                    final oldKind = '${oldMove['kind'] ?? 'sale'}'.trim();
                    final newKind =
                        '${row.containsKey('kind') ? (row['kind'] ?? 'sale') : oldKind}'
                            .trim();
                    final oldQty =
                        (oldMove['quantity'] as num?)?.toDouble() ?? 0.0;

                    double signedEffect(String k, double q) =>
                        k == 'reversal' ? q : StockKind.signForCode(k) * q;

                    var priorUpdDelta = 0.0;
                    var isCancelledByReversal = false;
                    if (origMoveId != null) {
                      final activeRev = await StockLedgerStore
                          .findActiveReversalFor(txn, origMoveId);
                      isCancelledByReversal = activeRev != null;
                      final deltaRows = await txn.query(
                        'stock_moves',
                        columns: const ['quantity'],
                        where: 'notes LIKE ?',
                        whereArgs: ['%[remote_upd_for:$origMoveId]%'],
                      );
                      for (final dr in deltaRows) {
                        priorUpdDelta = StockLedgerMath.roundQty(
                          priorUpdDelta +
                              ((dr['quantity'] as num?)?.toDouble() ?? 0.0),
                        );
                      }
                    }

                    final effectiveOldSigned = StockLedgerMath.roundQty(
                      signedEffect(oldKind, oldQty) + priorUpdDelta,
                    );
                    final newQty = row.containsKey('quantity')
                        ? ((row['quantity'] as num?)?.toDouble() ?? 0.0)
                        : (oldKind == 'reversal'
                            ? effectiveOldSigned
                            : effectiveOldSigned.abs());

                    final oldWhId = (oldMove['warehouse_id'] as num?)?.toInt();
                    final newWhId = ((row.containsKey('warehouse_id')
                            ? row['warehouse_id']
                            : oldWhId) as num?)
                        ?.toInt();
                    final wsMove =
                        '${oldMove['workspace_id'] ?? (op.workspaceId.trim().isEmpty ? 'default' : op.workspaceId.trim())}';

                    if (newKind == 'adjust') {
                      if (!newDeleted &&
                          newItemId != null &&
                          (oldKind != newKind ||
                              (oldQty - newQty).abs() >
                                  StockLedgerMath.kQtyEpsilon ||
                              oldDeleted)) {
                        final adjQty = StockLedgerMath.roundQty(newQty);
                        await txn.insert('stock_moves', {
                          'id': newGlobalId(),
                          'workspace_id': wsMove,
                          'item_id': newItemId,
                          if (newWhId != null && newWhId > 0)
                            'warehouse_id': newWhId,
                          'quantity': adjQty,
                          'kind': StockKind.adjust.code,
                          'unit_price':
                              row['unit_price'] ?? oldMove['unit_price'] ?? 0.0,
                          'unit_cost':
                              row['unit_cost'] ?? oldMove['unit_cost'] ?? 0.0,
                          'account_id':
                              row['account_id'] ?? oldMove['account_id'],
                          'notes': 'تعديل جرد عن بعد [remote_upd:${op.id}]',
                          'date': '${row['date'] ?? oldMove['date'] ?? now}',
                          'created_at': now,
                        });
                        var updatedWh = false;
                        if (newWhId != null && newWhId > 0) {
                          updatedWh = await _applyWarehouseDeltaInTxn(
                            txn,
                            workspaceId: op.workspaceId,
                            warehouseId: newWhId,
                            rawItemId: newItemId,
                            delta: adjQty,
                            setExact: true,
                            now: now,
                            fallbackItemUpdate: false,
                          );
                        }
                        if (!updatedWh) {
                          await StockWriteGateway.writeItemQuantityInTxn(
                            txn,
                            itemId: newItemId,
                            quantity: adjQty,
                            updatedAt: now,
                          );
                        }
                        await _updateRemoteStockMoveWacInTxn(
                          txn,
                          workspaceId: wsMove,
                          itemId: newItemId,
                          kindStr: StockKind.adjust.code,
                          qty: adjQty,
                          unitPrice: ((oldMove['unit_price'] as num?) ?? 0.0)
                              .toDouble(),
                          unitCost: ((oldMove['unit_cost'] as num?) ?? 0.0)
                              .toDouble(),
                          now: now,
                        );
                      }
                    } else if (oldKind != 'adjust') {
                      final curOldEff = (oldDeleted || isCancelledByReversal)
                          ? 0.0
                          : StockLedgerMath.roundQty(
                              signedEffect(oldKind, oldQty) + priorUpdDelta,
                            );
                      final newEff = newDeleted
                          ? 0.0
                          : StockLedgerMath.roundQty(
                              signedEffect(newKind, newQty),
                            );
                      if ('$oldItemId' == '$newItemId' && oldWhId == newWhId) {
                        final diff = StockLedgerMath.roundQty(newEff - curOldEff);
                        if (diff.abs() > StockLedgerMath.kQtyEpsilon &&
                            newItemId != null) {
                          final isFullCancel =
                              newDeleted && origMoveId != null && !isCancelledByReversal;
                          await txn.insert('stock_moves', {
                            'id': newGlobalId(),
                            'workspace_id': wsMove,
                            'item_id': newItemId,
                            if (newWhId != null && newWhId > 0)
                              'warehouse_id': newWhId,
                            'quantity': diff,
                            'kind': StockKind.reversal.code,
                            'unit_price':
                                row['unit_price'] ?? oldMove['unit_price'] ?? 0.0,
                            'unit_cost':
                                row['unit_cost'] ?? oldMove['unit_cost'] ?? 0.0,
                            'account_id':
                                row['account_id'] ?? oldMove['account_id'],
                            if (isFullCancel) 'reverses_move_id': origMoveId,
                            'notes': isFullCancel
                                ? 'عكس حركة مخزنية عن بعد [remote_upd:${op.id}]'
                                : 'تعديل قيد مخزني عن بعد [remote_upd:${op.id}]'
                                    '${origMoveId != null ? ' [remote_upd_for:$origMoveId]' : ''}',
                            'date': '${row['date'] ?? oldMove['date'] ?? now}',
                            'created_at': now,
                          });
                          var updatedWh = false;
                          if (newWhId != null && newWhId > 0) {
                            updatedWh = await _applyWarehouseDeltaInTxn(
                              txn,
                              workspaceId: op.workspaceId,
                              warehouseId: newWhId,
                              rawItemId: newItemId,
                              delta: diff,
                              setExact: false,
                              now: now,
                              fallbackItemUpdate: false,
                            );
                          }
                          if (!updatedWh) {
                            final itRows = await txn.query(
                              'items',
                              columns: ['quantity', 'name'],
                              where: 'id = ?',
                              whereArgs: [newItemId],
                              limit: 1,
                            );
                            if (itRows.isNotEmpty) {
                              final curQty =
                                  (itRows.first['quantity'] as num?)?.toDouble() ??
                                      0.0;
                              final updatedQty =
                                  StockLedgerMath.roundQty(curQty + diff);
                              await StockWriteGateway.writeItemQuantityInTxn(
                                txn,
                                itemId: newItemId,
                                quantity: updatedQty,
                                updatedAt: now,
                              );
                              await _notifyOfflineNegativeStockIfNeeded(
                                txn,
                                op: op,
                                itemId: newItemId,
                                itemName: '${itRows.first['name'] ?? ''}',
                                newTotalQty: updatedQty,
                                now: now,
                              );
                            }
                          }
                          if (newKind == 'purchase' ||
                              newKind == 'purchase_return' ||
                              newKind == 'opening' ||
                              oldKind == 'purchase' ||
                              oldKind == 'purchase_return' ||
                              oldKind == 'opening') {
                            await _recomputeRemoteItemWacInTxn(
                              txn,
                              workspaceId: wsMove,
                              itemId: newItemId,
                              now: now,
                            );
                          } else {
                            await _updateRemoteStockMoveWacInTxn(
                              txn,
                              workspaceId: wsMove,
                              itemId: newItemId,
                              kindStr: diff >= 0 ? StockKind.ret.code : StockKind.sale.code,
                              qty: diff.abs(),
                              unitPrice: 0.0,
                              unitCost: 0.0,
                              now: now,
                            );
                          }
                        }
                      } else {
                        if (curOldEff.abs() > StockLedgerMath.kQtyEpsilon &&
                            oldItemId != null) {
                          final revDelta = StockLedgerMath.roundQty(-curOldEff);
                          await txn.insert('stock_moves', {
                            'id': newGlobalId(),
                            'workspace_id': wsMove,
                            'item_id': oldItemId,
                            if (oldWhId != null && oldWhId > 0)
                              'warehouse_id': oldWhId,
                            'quantity': revDelta,
                            'kind': StockKind.reversal.code,
                            'unit_price': oldMove['unit_price'] ?? 0.0,
                            'unit_cost': oldMove['unit_cost'] ?? 0.0,
                            'account_id': oldMove['account_id'],
                            if (origMoveId != null && !isCancelledByReversal)
                              'reverses_move_id': origMoveId,
                            'notes':
                                'نقل قيد مخزني عن بعد (عكس من السابق) [remote_upd:${op.id}]',
                            'date': '${oldMove['date'] ?? now}',
                            'created_at': now,
                          });
                          var revWh = false;
                          if (oldWhId != null && oldWhId > 0) {
                            revWh = await _applyWarehouseDeltaInTxn(
                              txn,
                              workspaceId: op.workspaceId,
                              warehouseId: oldWhId,
                              rawItemId: oldItemId,
                              delta: revDelta,
                              setExact: false,
                              now: now,
                              fallbackItemUpdate: false,
                            );
                          }
                          if (!revWh) {
                            final oldItRows = await txn.query(
                              'items',
                              columns: ['quantity'],
                              where: 'id = ?',
                              whereArgs: [oldItemId],
                              limit: 1,
                            );
                            if (oldItRows.isNotEmpty) {
                              final curOld =
                                  (oldItRows.first['quantity'] as num?)
                                          ?.toDouble() ??
                                      0.0;
                              await StockWriteGateway.writeItemQuantityInTxn(
                                txn,
                                itemId: oldItemId,
                                quantity: StockLedgerMath.roundQty(
                                  curOld + revDelta,
                                ),
                                updatedAt: now,
                              );
                            }
                          }
                        }
                        if (newEff.abs() > StockLedgerMath.kQtyEpsilon &&
                            newItemId != null) {
                          final roundedNewEff = StockLedgerMath.roundQty(newEff);
                          final roundedNewQty = StockLedgerMath.roundQty(newQty);
                          await txn.insert('stock_moves', {
                            'id': newGlobalId(),
                            'workspace_id': wsMove,
                            'item_id': newItemId,
                            if (newWhId != null && newWhId > 0)
                              'warehouse_id': newWhId,
                            'quantity': roundedNewQty,
                            'kind': newKind,
                            'unit_price':
                                row['unit_price'] ?? oldMove['unit_price'] ?? 0.0,
                            'unit_cost':
                                row['unit_cost'] ?? oldMove['unit_cost'] ?? 0.0,
                            'account_id':
                                row['account_id'] ?? oldMove['account_id'],
                            'notes':
                                'نقل قيد مخزني عن بعد (تطبيق الجديد) [remote_upd:${op.id}]',
                            'date': '${row['date'] ?? oldMove['date'] ?? now}',
                            'created_at': now,
                          });
                          var appWh = false;
                          if (newWhId != null && newWhId > 0) {
                            appWh = await _applyWarehouseDeltaInTxn(
                              txn,
                              workspaceId: op.workspaceId,
                              warehouseId: newWhId,
                              rawItemId: newItemId,
                              delta: roundedNewEff,
                              setExact: false,
                              now: now,
                              fallbackItemUpdate: false,
                            );
                          }
                          if (!appWh) {
                            final newItRows = await txn.query(
                              'items',
                              columns: ['quantity', 'name'],
                              where: 'id = ?',
                              whereArgs: [newItemId],
                              limit: 1,
                            );
                            if (newItRows.isNotEmpty) {
                              final curNew =
                                  (newItRows.first['quantity'] as num?)
                                          ?.toDouble() ??
                                      0.0;
                              final updatedQty = StockLedgerMath.roundQty(
                                  curNew + roundedNewEff);
                              await StockWriteGateway.writeItemQuantityInTxn(
                                txn,
                                itemId: newItemId,
                                quantity: updatedQty,
                                updatedAt: now,
                              );
                              await _notifyOfflineNegativeStockIfNeeded(
                                txn,
                                op: op,
                                itemId: newItemId,
                                itemName: '${newItRows.first['name'] ?? ''}',
                                newTotalQty: updatedQty,
                                now: now,
                              );
                            }
                          }
                        }
                      }
                    }
                  }
                } catch (e, st) {
                  debugPrint(
                      'applyRemote stockMove update delta error (${op.id}): $e\n$st');
                  SyncDiagnostics.instance.recordLocalizedError(
                    ErrorLocalizationMapper.map(e),
                  );
                  rethrow;
                }
              }
            } else {
              try {
                final targetPk =
                    ((table == 'warehouse_stocks' || table == 'cashbox_moves') &&
                            existing.isNotEmpty)
                        ? existing.first[primaryKey]
                        : op.entityId;
                final updateRow = (op.entityType == EntityKind.pharmacyBatch &&
                        (op.payload['__has_movement_delta'] == 1 ||
                            op.payload['__preserve_base_units_qty'] == 1))
                    ? (Map<String, Object?>.from(row)..remove('base_units_qty'))
                    : ((table == 'cashbox_moves' ||
                                table == 'warehouse_stocks') &&
                            row.containsKey(primaryKey)
                        ? (Map<String, Object?>.from(row)..remove(primaryKey))
                        : row);
                await txn.update(table, updateRow,
                    where: '$primaryKey = ?',
                    whereArgs: [targetPk]);
              } catch (e) {
                final sql =
                    'UPDATE $table SET ${row.keys.map((k) => '$k = ?').join(', ')} WHERE $primaryKey = ?';
                final sqlArgs = [...row.values, op.entityId];
                SyncDiagnostics.instance.recordLocalizedError(
                  ErrorLocalizationMapper.map(e,
                      sqlQuery: sql, sqlArgs: sqlArgs),
                );
                rethrow;
              }
            }
            if (table == 'items' &&
                op.payload['__conflict_resolved'] != true &&
                ((row['is_deleted'] as num?)?.toInt() ?? 0) == 0) {
              final itemId = int.tryParse(op.entityId) ?? 0;
              final itemName =
                  '${row['name'] ?? existing.first['name'] ?? ''}'.trim();
              final itemSku =
                  '${row['sku'] ?? existing.first['sku'] ?? ''}'.trim();
              if (itemId > 0 && itemSku.isNotEmpty) {
                await _detectAndNotifyBarcodeOrPluConflict(
                  this,
                  txn,
                  op: op,
                  itemId: itemId,
                  itemName: itemName,
                  sku: itemSku,
                  now: now,
                );
              }
            }
          }
        } else if (!skipDefaultUpsert) {
          // إدراج كيان غير موجود محليًا: حمولة "تعديل" جزئية (مثل تعديل كمية
          // صنف فقط) لا تكفي لإنشاء صف صالح — كانت تكسر قيد NOT NULL فيعود
          // للجهاز المرسل خطأ 'internal' وتعلق قائمة المزامنة كلها في إعادة
          // محاولة أبدية. نُكمل الأعمدة الإلزامية الناقصة بقيم افتراضية آمنة
          // (النصوص فارغة، الأرقام صفر، التواريخ الآن) بدل الانفجار.
          final insertRow = {...row, primaryKey: op.entityId};
          if (table == 'users') {
            insertRow['is_me'] = 0;
          }
          await nullDanglingSection(txn, table, insertRow);
          if (table == 'items') {
            final isIncomingDeleted = op.opType == OpKind.delete_ ||
                ((insertRow['is_deleted'] as num?)?.toInt() ?? 0) == 1 ||
                (insertRow['deleted_at'] != null &&
                    '${insertRow['deleted_at']}'.trim().isNotEmpty &&
                    '${insertRow['deleted_at']}'.trim().toLowerCase() != 'null');
            if (isIncomingDeleted) {
              insertRow['is_deleted'] = 1;
              insertRow['is_active'] = 0;
              insertRow['deleted_at'] = insertRow['deleted_at'] ?? now;
            } else {
              insertRow['is_deleted'] = 0;
              insertRow['is_active'] = 1;
              insertRow['archived'] = 0;
              insertRow['deleted_at'] = '';
            }
          }
          if (table == 'sections' || table == 'item_categories') {
            if (op.opType != OpKind.delete_) {
              insertRow['deleted_at'] = '';
            }
          }
          if (table == 'item_categories' && insertRow.containsKey('name')) {
            final catName = insertRow['name']?.toString().trim() ?? '';
            if (catName.isNotEmpty) {
              await _healCategoryNameConflict(
                txn,
                catName,
                op.entityId,
                parentId: insertRow['parent_id'],
              );
            }
          } else if (table == 'sections' && insertRow.containsKey('name')) {
            final secName = insertRow['name']?.toString().trim() ?? '';
            if (secName.isNotEmpty) {
              await _healSectionNameConflict(txn, secName, op.entityId);
            }
          } else if (table == 'accounts' && insertRow.containsKey('name')) {
            final accName = insertRow['name']?.toString().trim() ?? '';
            if (accName.isNotEmpty) {
              await _healAccountConflict(txn, accName, op.entityId);
            }
          }
          for (final col in tableInfo) {
            final name = col['name'] as String;
            final type = ((col['type'] as String?) ?? '').toUpperCase();
            if ((name == 'created_at' || name == 'updated_at') &&
                !type.contains('INT')) {
              final parsed = safeParseNullableDateTime(insertRow[name]);
              insertRow[name] = (parsed ??
                      safeParseNullableDateTime(op.timestamp) ??
                      safeParseNullableDateTime(now))
                  ?.toIso8601String() ??
                  now;
              continue;
            }
            if (insertRow.containsKey(name)) continue;
            final notNull = (col['notnull'] as int? ?? 0) == 1;
            final hasDefault = col['dflt_value'] != null;
            final isPk = (col['pk'] as int? ?? 0) > 0;
            if (!notNull || hasDefault || isPk) continue;
            insertRow[name] = switch (name) {
              'created_at' || 'updated_at' || 'date' => now,
              _ => type.contains('INT') ||
                      type.contains('REAL') ||
                      type.contains('NUM')
                  ? 0
                  : '',
            };
          }
          var usedUpdate = false;
          Object? targetInsertPk;
          if (table == 'warehouse_stocks') {
            final whId = insertRow['warehouse_id'];
            final itId = insertRow['item_id'];
            if (whId != null && itId != null) {
              final existingWh = await txn.query(
                table,
                columns: [primaryKey],
                where: 'warehouse_id = ? AND item_id = ?',
                whereArgs: [whId, itId],
                limit: 1,
              );
              if (existingWh.isNotEmpty) {
                usedUpdate = true;
                targetInsertPk = existingWh.first[primaryKey];
              }
            }
            if (!usedUpdate && insertRow[primaryKey] != null) {
              final pkConflict = await txn.query(
                table,
                columns: [primaryKey],
                where: '$primaryKey = ?',
                whereArgs: [insertRow[primaryKey]],
                limit: 1,
              );
              if (pkConflict.isNotEmpty) {
                insertRow[primaryKey] = newGlobalId();
              }
            }
          } else if (table == 'cashbox_moves') {
            final rawTxId = insertRow['tx_id'];
            final txIdVal = rawTxId is int ? rawTxId : int.tryParse('$rawTxId');
            if (txIdVal != null && txIdVal > 0) {
              final wsNorm = op.workspaceId.trim().isEmpty
                  ? defaultWorkspaceIdConst
                  : op.workspaceId.trim();
              final existingCb = await txn.query(
                table,
                columns: [primaryKey],
                where:
                    "COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ? AND tx_id = ? AND COALESCE(TRIM(deleted_at), '') = ''",
                whereArgs: [wsNorm, wsNorm, txIdVal],
                orderBy: 'id ASC',
                limit: 1,
              );
              if (existingCb.isNotEmpty) {
                usedUpdate = true;
                targetInsertPk = existingCb.first[primaryKey];
              }
            }
            if (!usedUpdate && insertRow[primaryKey] != null) {
              final existingPk = await txn.query(
                table,
                columns: [primaryKey],
                where: '$primaryKey = ?',
                whereArgs: [insertRow[primaryKey]],
                limit: 1,
              );
              if (existingPk.isNotEmpty) {
                usedUpdate = true;
                targetInsertPk = existingPk.first[primaryKey];
              }
            }
          } else if (insertRow[primaryKey] != null) {
            final existingPk = await txn.query(
              table,
              columns: [primaryKey],
              where: '$primaryKey = ?',
              whereArgs: [insertRow[primaryKey]],
              limit: 1,
            );
            if (existingPk.isNotEmpty) {
              usedUpdate = true;
              targetInsertPk = existingPk.first[primaryKey];
            }
          }
          try {
            if (usedUpdate && targetInsertPk != null) {
              if (table != 'stock_moves') {
                final updateMap = Map<String, Object?>.from(insertRow)
                  ..remove(primaryKey);
                await txn.update(
                  table,
                  updateMap,
                  where: '$primaryKey = ?',
                  whereArgs: [targetInsertPk],
                );
              }
            } else {
              await txn.insert(table, insertRow);
            }
          } catch (e) {
            final sql = usedUpdate && targetInsertPk != null
                ? 'UPDATE $table SET ${insertRow.keys.where((k) => k != primaryKey).map((k) => '$k = ?').join(', ')} WHERE $primaryKey = ?'
                : 'INSERT INTO $table (${insertRow.keys.join(', ')}) VALUES (${insertRow.keys.map((_) => '?').join(', ')})';
            final sqlArgs = usedUpdate && targetInsertPk != null
                ? [
                    ...insertRow.entries
                        .where((entry) => entry.key != primaryKey)
                        .map((entry) => entry.value),
                    targetInsertPk,
                  ]
                : insertRow.values.toList();
            SyncDiagnostics.instance.recordLocalizedError(
              ErrorLocalizationMapper.map(e,
                  sqlQuery: sql, sqlArgs: sqlArgs),
            );
            rethrow;
          }
          if (table == 'items' &&
              op.payload['__conflict_resolved'] != true &&
              ((insertRow['is_deleted'] as num?)?.toInt() ?? 0) == 0) {
            final itemId = int.tryParse(op.entityId) ?? 0;
            final itemName = '${insertRow['name'] ?? ''}'.trim();
            final itemSku = '${insertRow['sku'] ?? ''}'.trim();
            if (itemId > 0 && itemSku.isNotEmpty) {
              await _detectAndNotifyBarcodeOrPluConflict(
                this,
                txn,
                op: op,
                itemId: itemId,
                itemName: itemName,
                sku: itemSku,
                now: now,
              );
            }
          }
          // تطبيق فرق الكمية (Delta) عند إدراج حركة مخزون جديدة واردة من جهاز آخر
          if (op.entityType == EntityKind.stockMove && !usedUpdate) {
            try {
              final isInsertedDeleted =
                  '${insertRow['deleted_at'] ?? ''}'.trim().isNotEmpty ||
                      ((insertRow['is_deleted'] as num?)?.toInt() ?? 0) == 1 ||
                      ((op.payload['is_deleted'] as num?)?.toInt() ?? 0) == 1;
              final itemId = insertRow['item_id'];
              final moveId = insertRow['id'] ?? op.entityId;
              final moveQty = StockLedgerMath.roundQty(
                  (insertRow['quantity'] as num?)?.toDouble() ?? 0.0);
              final kindStr = '${insertRow['kind'] ?? 'sale'}'.trim();
              if (!isInsertedDeleted &&
                  itemId != null &&
                  (moveQty != 0 || kindStr == 'adjust')) {
                // تُطبَّق حركة المخزون دائماً كفرق تراكمي (Delta) على الرصيد المحلي الحالي،
                // ولا تُتخطى إلا إذا كان الصنف غير موجود محلياً وأُنشئ لتوّه بلقطة شملت هذه الحركة.
                final alreadyAppliedByItemOp = _snapshotAppliedMoveIds
                    .remove('${op.workspaceId}:$moveId');

                final openingAlreadyApplied = kindStr == 'opening' &&
                    (op.payload['__opening_already_applied'] == 1 ||
                        op.payload['__opening_already_applied'] == true);
                if (!alreadyAppliedByItemOp && !openingAlreadyApplied) {
                  int? whId = (insertRow['warehouse_id'] as num?)?.toInt();
                  // [Phase 3] إذا وصلت حركة مخزون من عضو بلا مخزن محلي (`warehouse_id == null`)،
                  // نربطها تلقائياً بالمخزن الرئيسي الموحّد عند المالك كي يتطابق `warehouse_stocks` و`items`.
                  if (whId == null || whId <= 0) {
                    try {
                      final wsResolve = op.workspaceId.trim().isEmpty
                          ? 'default'
                          : op.workspaceId.trim();
                      final mainWh = await txn.query(
                        'warehouses',
                        columns: const ['id'],
                        where:
                            "workspace_id = ? AND COALESCE(TRIM(deleted_at), '') = ''",
                        whereArgs: [wsResolve],
                        orderBy: 'is_default DESC, id ASC',
                        limit: 1,
                      );
                      if (mainWh.isNotEmpty) {
                        whId = (mainWh.first['id'] as num?)?.toInt();
                      }
                    } catch (e, st) {
                      DiagnosticLogger.instance.recordError('sync.apply.L2120', e, stackTrace: st);
                    }
                  }
                  final delta = StockLedgerMath.roundQty(
                    kindStr == 'adjust'
                        ? moveQty
                        : (kindStr == 'reversal'
                            ? moveQty
                            : StockKind.signForCode(kindStr) * moveQty),
                  );
                  var appliedWh = false;
                  if (whId != null && whId > 0) {
                    appliedWh = await _applyWarehouseDeltaInTxn(
                      txn,
                      workspaceId: op.workspaceId,
                      warehouseId: whId,
                      rawItemId: itemId,
                      delta: delta,
                      setExact: kindStr == 'adjust',
                      now: now,
                      op: op,
                      fallbackItemUpdate: false,
                    );
                  }
                  if (!appliedWh) {
                    final itRows = await txn.query(
                      'items',
                      columns: ['quantity', 'name'],
                      where: 'id = ?',
                      whereArgs: [itemId],
                      limit: 1,
                    );
                    if (itRows.isNotEmpty) {
                      final curQty =
                          (itRows.first['quantity'] as num?)?.toDouble() ?? 0.0;
                      final double newQty;
                      if (kindStr == 'adjust') {
                        newQty = moveQty;
                      } else {
                        newQty = StockLedgerMath.roundQty(curQty + delta);
                      }
                      await StockWriteGateway.writeItemQuantityInTxn(
                        txn,
                        itemId: itemId,
                        quantity: newQty,
                        updatedAt: now,
                      );
                      if (kindStr != 'adjust') {
                        await _notifyOfflineNegativeStockIfNeeded(
                          txn,
                          op: op,
                          itemId: itemId,
                          itemName: '${itRows.first['name'] ?? ''}',
                          newTotalQty: newQty,
                          now: now,
                        );
                      }
                    }
                  }
                  final wsMove = op.workspaceId.trim().isEmpty
                      ? 'default'
                      : op.workspaceId.trim();
                  if (kindStr == 'reversal' &&
                      insertRow['reverses_move_id'] != null) {
                    await _recomputeRemoteItemWacInTxn(
                      txn,
                      workspaceId: wsMove,
                      itemId: itemId,
                      now: now,
                    );
                  } else {
                    await _updateRemoteStockMoveWacInTxn(
                      txn,
                      workspaceId: wsMove,
                      itemId: itemId,
                      kindStr: kindStr,
                      qty: moveQty.abs(),
                      unitPrice: ((insertRow['unit_price'] as num?) ?? 0.0)
                          .toDouble(),
                      unitCost: ((insertRow['unit_cost'] as num?) ?? 0.0)
                          .toDouble(),
                      moveId: (moveId is int)
                          ? moveId
                          : int.tryParse('$moveId'),
                      now: now,
                    );
                  }
                }
              }
            } catch (e, st) {
              debugPrint(
                  'applyRemote stockMove insert delta error (${op.id}): $e\n$st');
              SyncDiagnostics.instance.recordLocalizedError(
                ErrorLocalizationMapper.map(e),
              );
              rethrow;
            }
          }
        }
        if (op.entityType == EntityKind.user) {
          try {
            final uid = int.tryParse(op.entityId);
            final roleStr = '${row['role'] ?? existing.firstOrNull?['role'] ?? 'cashier'}'.trim();
            final permStr = '${row['permissions'] ?? existing.firstOrNull?['permissions'] ?? ''}'.trim();
            final rawEm = '${row['email'] ?? existing.firstOrNull?['email'] ?? ''}'.trim().toLowerCase();
            if (uid != null && roleStr.isNotEmpty) {
              final effectiveEm = rawEm.isNotEmpty ? rawEm : 'user_$uid@local';
              final incomingMs = op.serverTimeMs > 0
                  ? op.serverTimeMs
                  : (safeParseNullableDateTime(
                              row['updated_at'] ?? op.timestamp)
                          ?.millisecondsSinceEpoch ??
                      0);
              final curPermRows = await txn.query(
                'user_permissions',
                columns: const ['updated_at'],
                where: 'user_email = ? OR user_id = ?',
                whereArgs: [effectiveEm, uid],
                limit: 1,
              );
              final curPermMs = curPermRows.isEmpty
                  ? 0
                  : ((curPermRows.first['updated_at'] as num?)?.toInt() ?? 0);
              if (curPermMs == 0 || incomingMs == 0 || incomingMs >= curPermMs) {
                final eff = deriveFromRolePerms(effectiveEm, roleStr, permStr);
                await txn.delete(
                  'user_permissions',
                  where: 'user_id = ? AND user_email != ?',
                  whereArgs: [uid, effectiveEm],
                );
                final permRow = <String, Object?>{
                  'user_email': effectiveEm,
                  'store_id': op.workspaceId,
                  'role': eff.role,
                  'user_id': uid,
                  'can_discount': (eff.canDiscount || permStr.contains('edit_tx')) ? 1 : 0,
                  'can_delete_tx': eff.canDeleteTx ? 1 : 0,
                  'can_view_reports': eff.canViewReports ? 1 : 0,
                  'can_manage_items': (eff.canManageItems || permStr.contains('items') || permStr.contains('edit_tx')) ? 1 : 0,
                  'is_active': 1,
                  'updated_at': incomingMs > 0
                      ? incomingMs
                      : DateTime.now().millisecondsSinceEpoch,
                };
                final existingPerm = await txn.query(
                  'user_permissions',
                  columns: const ['user_email'],
                  where: 'user_email = ?',
                  whereArgs: [effectiveEm],
                  limit: 1,
                );
                if (existingPerm.isNotEmpty) {
                  final permUpdate = Map<String, Object?>.from(permRow)
                    ..remove('user_email');
                  await txn.update(
                    'user_permissions',
                    permUpdate,
                    where: 'user_email = ?',
                    whereArgs: [effectiveEm],
                  );
                } else {
                  await txn.insert('user_permissions', permRow);
                }
              }
              // فرض سقف مستخدمين نشطين اثنين فقط لكل device_id دون حذف المستخدم الأساسي أو المستخدم الثاني الصالح
              final uDevId = '${row['device_id'] ?? existing.firstOrNull?['device_id'] ?? ''}'.trim();
              final uActive = ((row['active'] ?? existing.firstOrNull?['active'] ?? 1) as num?)?.toInt() ?? 1;
              final uDelAt = '${row['deleted_at'] ?? existing.firstOrNull?['deleted_at'] ?? ''}'.trim();
              if (uDevId.isNotEmpty && uActive == 1 && uDelAt.isEmpty) {
                final peersOnDev = await txn.query(
                  'users',
                  columns: const ['id', 'is_me', 'role', 'updated_at'],
                  where:
                      "device_id = ? AND id != ? AND active = 1 AND COALESCE(TRIM(deleted_at), '') = ''",
                  whereArgs: [uDevId, uid],
                  orderBy:
                      "CASE WHEN COALESCE(is_me, 0) = 1 THEN 0 WHEN role = 'admin' THEN 1 ELSE 2 END, updated_at DESC, id DESC",
                );
                // نُبقي المستخدم الوارد + مستخدماً نشطاً واحداً فقط (الأساسي/الأحدث) ونوقف ما زاد عن 2.
                if (peersOnDev.length > 1) {
                  final nowDelIso = DateTime.now().toIso8601String();
                  for (final extra in peersOnDev.skip(1)) {
                    final extraIsMe = ((extra['is_me'] as num?)?.toInt() ?? 0) == 1;
                    final extraRole = '${extra['role'] ?? ''}'.trim();
                    if (extraIsMe || extraRole == 'admin') continue;
                    final extraId = extra['id'];
                    if (extraId == null) continue;
                    await txn.update(
                      'users',
                      {
                        'active': 0,
                        'deleted_at': nowDelIso,
                        'updated_at': nowDelIso,
                      },
                      where: 'id = ? AND COALESCE(is_me, 0) = 0',
                      whereArgs: [extraId],
                    );
                  }
                }
              }
            }
          } catch (e, st) {
            DiagnosticLogger.instance.recordError('sync.apply.L2284', e, stackTrace: st);
          }
        }
        if (op.entityType == EntityKind.workShift) {
          try {
            final shiftStatus =
                '${row['status'] ?? existing.firstOrNull?['status'] ?? ''}'
                    .trim();
            final ws =
                '${row['workspace_id'] ?? existing.firstOrNull?['workspace_id'] ?? op.workspaceId}'
                    .trim();
            final dev =
                '${row['device_id'] ?? existing.firstOrNull?['device_id'] ?? ''}'
                    .trim();
            if (shiftStatus == 'open' && ws.isNotEmpty && dev.isNotEmpty) {
              final incomingMs = safeParseNullableDateTime(
                    row['updated_at'] ?? op.timestamp,
                  )?.millisecondsSinceEpoch ??
                  0;
              final openOthers = await txn.query(
                'work_shifts',
                columns: ['id', 'updated_at'],
                where:
                    "workspace_id = ? AND device_id = ? AND status = 'open' AND CAST(id AS TEXT) != ?",
                whereArgs: [ws, dev, op.entityId],
              );
              for (final o in openOthers) {
                final oid = o['id'];
                if (oid == null) continue;
                final oMs = safeParseNullableDateTime(o['updated_at'])
                        ?.millisecondsSinceEpoch ??
                    0;
                if (incomingMs == 0 || oMs <= incomingMs) {
                  await txn.update(
                    'work_shifts',
                    {
                      'status': 'parked',
                      'updated_at': DateTime.now().toIso8601String(),
                    },
                    where: 'id = ?',
                    whereArgs: [oid],
                  );
                }
              }
            }
          } catch (e, st) {
            DiagnosticLogger.instance.recordError('sync.apply.L2328', e, stackTrace: st);
          }
        }
        if (op.entityType == EntityKind.tx && lines != null) {
          await _replaceInvoiceLines(txn, op, lines);
        }
        if (op.entityType == EntityKind.pharmacyInvoice && lines != null) {
          await _replacePharmacyInvoiceLines(txn, op, lines);
        }
        if (op.entityType == EntityKind.pharmacyMovement &&
            !skipDefaultUpsert &&
            existing.isEmpty &&
            op.payload['__apply_batch_delta'] == 1 &&
            op.payload['__no_stock_delta'] != 1 &&
            op.payload['__from_resync'] != 1 &&
            op.payload['__from_backup_restore'] != 1) {
          final movBatchId = '${row['batch_id'] ?? ''}'.trim();
          final rawDelta = row['delta_base_units'];
          final delta = rawDelta is num
              ? rawDelta.toInt()
              : (int.tryParse('${rawDelta ?? ''}'.trim()) ?? 0);
          final wsNorm = op.workspaceId.trim().isEmpty
              ? defaultWorkspaceIdConst
              : op.workspaceId.trim();
          if (movBatchId.isNotEmpty && delta != 0) {
            await txn.rawUpdate(
              "UPDATE pharmacy_batches SET base_units_qty = MAX(0, base_units_qty + ?), updated_at = ? WHERE id = ? AND COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ?",
              [delta, now, movBatchId, wsNorm, wsNorm],
            );
          }
        }
        if (op.entityType == EntityKind.warehouseTransfer && lines != null) {
          await _replaceWarehouseTransferLines(txn, op, lines);
          if (op.opType == OpKind.create &&
              existing.isEmpty &&
              lines.isNotEmpty &&
              op.payload['__stock_synced'] != 1 &&
              op.payload['__stock_synced'] != true &&
              op.payload['__from_resync'] != 1 &&
              op.payload['__from_backup_restore'] != 1) {
            await _applyStandaloneTransferStockFallback(
              txn,
              op,
              lines,
              now: now,
            );
          }
        }
        if (op.entityType == EntityKind.warehouseStock && !skipDefaultUpsert) {
          final itemId = row['item_id'] ?? existing.firstOrNull?['item_id'];
          await _recalculateItemQtyFromWarehouses(txn, itemId, now: now);
        }
        if (op.entityType == EntityKind.cashboxMove) {
          final cbId = row['cashbox_id'] ?? existing.firstOrNull?['cashbox_id'];
          await _notifyOfflineCashboxDeficitIfNeeded(
            txn,
            op: op,
            cashboxId: cbId,
            now: now,
          );
        }
        if (op.entityType == EntityKind.section) {
          final secId = int.tryParse(op.entityId);
          await _autoHealOrphanItems(txn, sectionId: secId);
        } else if (op.entityType == EntityKind.itemCategory) {
          final catId = int.tryParse(op.entityId);
          await _autoHealOrphanItems(txn, categoryId: catId);
        } else if (op.entityType == EntityKind.warehouse) {
          final whWs = op.workspaceId.trim().isEmpty
              ? defaultWorkspaceIdConst
              : op.workspaceId.trim();
          final whCode = '${row['code'] ?? ''}'.trim().toUpperCase();
          final whIsDef = ((row['is_default'] as num?)?.toInt() ?? 0) == 1;
          final whIdInt = int.tryParse(op.entityId) ?? 0;
          if (whIdInt == AppDatabase.canonicalMainWarehouseIdForWorkspace(whWs) ||
              whCode == 'MAIN' ||
              whIsDef) {
            try {
              await AppDatabase.consolidateLegacyMainWarehouse(
                txn,
                workspaceId: whWs,
                allowCreateCanonical: false,
              );
            } catch (e, st) {
              DiagnosticLogger.instance.recordError('sync.apply.consolidate_wh', e, stackTrace: st);
            }
          }
          await alignDefaultWarehouseSettingIfOrphanInTxn(txn);
        } else if (op.entityType == EntityKind.cashbox) {
          final cbWs = op.workspaceId.trim().isEmpty
              ? defaultWorkspaceIdConst
              : op.workspaceId.trim();
          final cbKind = '${row['kind'] ?? ''}'.trim().toLowerCase();
          final cbIsMain = ((row['is_main'] as num?)?.toInt() ?? 0) == 1;
          final cbIdInt = int.tryParse(op.entityId) ?? 0;
          if (cbIdInt == AppDatabase.canonicalMainCashboxIdForWorkspace(cbWs) ||
              cbKind == 'main' ||
              cbIsMain) {
            try {
              await AppDatabase.consolidateLegacyMainCashbox(
                txn,
                workspaceId: cbWs,
                allowCreateCanonical: false,
              );
            } catch (e, st) {
              DiagnosticLogger.instance.recordError('sync.apply.consolidate_cb', e, stackTrace: st);
            }
          }
        }
        break;
      case OpKind.delete_:
        final delTime = (op.deviceTime.isNotEmpty) ? op.deviceTime : (op.timestamp.isNotEmpty ? op.timestamp : now);
        if (op.entityType == EntityKind.stockMove) {
          final isNoStockDeltaDelete = op.payload['__no_stock_delta'] == 1 ||
              op.payload['__no_stock_delta'] == true;
          if (isNoStockDeltaDelete && existing.isNotEmpty) {
            await AppDatabase.runWithStockMoveResetAllowed(txn, () async {
              await txn.update(
                'stock_moves',
                {
                  'deleted_at': delTime,
                  if (columns.contains('updated_at')) 'updated_at': now,
                },
                where: 'id = ?',
                whereArgs: [op.entityId],
              );
            });
            await _mirrorTrash(txn, op, existing);
            break;
          }
          if (existing.isNotEmpty) {
            try {
              final oldMove = existing.first;
              final origId = (oldMove['id'] as num?)?.toInt();
              final alreadyDeleted =
                  '${oldMove['deleted_at'] ?? ''}'.trim().isNotEmpty;
              final itemId = oldMove['item_id'];
              final whId = (oldMove['warehouse_id'] as num?)?.toInt();
              final moveQty = (oldMove['quantity'] as num?)?.toDouble() ?? 0.0;
              final kindStr = '${oldMove['kind'] ?? 'sale'}'.trim();
              final activeRev = origId != null
                  ? await StockLedgerStore.findActiveReversalFor(txn, origId)
                  : null;
              if (!alreadyDeleted &&
                  activeRev == null &&
                  origId != null &&
                  itemId != null &&
                  moveQty != 0 &&
                  kindStr != 'adjust') {
                final wsMove =
                    '${oldMove['workspace_id'] ?? (op.workspaceId.trim().isEmpty ? 'default' : op.workspaceId.trim())}';
                var priorUpdDelta = 0.0;
                final deltaRows = await txn.query(
                  'stock_moves',
                  columns: const ['quantity'],
                  where: 'notes LIKE ?',
                  whereArgs: ['%[remote_upd_for:$origId]%'],
                );
                for (final dr in deltaRows) {
                  priorUpdDelta = StockLedgerMath.roundQty(
                    priorUpdDelta +
                        ((dr['quantity'] as num?)?.toDouble() ?? 0.0),
                  );
                }
                final curActiveEff = StockLedgerMath.roundQty(
                  (kindStr == 'reversal'
                          ? moveQty
                          : StockKind.signForCode(kindStr) * moveQty) +
                      priorUpdDelta,
                );
                final delta = StockLedgerMath.roundQty(-curActiveEff);
                if (delta.abs() > StockLedgerMath.kQtyEpsilon) {
                  final revId = newGlobalId();
                  await txn.insert('stock_moves', {
                    'id': revId,
                    'workspace_id': wsMove,
                    'item_id': itemId,
                    if (whId != null && whId > 0) 'warehouse_id': whId,
                    'quantity': delta,
                    'kind': StockKind.reversal.code,
                    'unit_price': oldMove['unit_price'] ?? 0.0,
                    'unit_cost': oldMove['unit_cost'] ?? 0.0,
                    'account_id': oldMove['account_id'],
                    'reverses_move_id': origId,
                    'notes':
                        'عكس حركة محذوفة عن بعد (#$origId) [remote_del:${op.id}]',
                    'date': delTime,
                    'created_at': now,
                  });
                  var adjustedWh = false;
                  if (whId != null && whId > 0) {
                    adjustedWh = await _applyWarehouseDeltaInTxn(
                      txn,
                      workspaceId: op.workspaceId,
                      warehouseId: whId,
                      rawItemId: itemId,
                      delta: delta,
                      setExact: false,
                      now: now,
                      fallbackItemUpdate: false,
                    );
                  }
                  if (!adjustedWh) {
                    final itRows = await txn.query(
                      'items',
                      columns: ['quantity'],
                      where: 'id = ?',
                      whereArgs: [itemId],
                      limit: 1,
                    );
                    if (itRows.isNotEmpty) {
                      final curQty =
                          (itRows.first['quantity'] as num?)?.toDouble() ?? 0.0;
                      await StockWriteGateway.writeItemQuantityInTxn(
                        txn,
                        itemId: itemId,
                        quantity: StockLedgerMath.roundQty(curQty + delta),
                        updatedAt: now,
                      );
                    }
                  }
                  if (kindStr == 'purchase' ||
                      kindStr == 'purchase_return' ||
                      kindStr == 'opening') {
                    await _recomputeRemoteItemWacInTxn(
                      txn,
                      workspaceId: wsMove,
                      itemId: itemId,
                      now: now,
                    );
                  } else {
                    await _updateRemoteStockMoveWacInTxn(
                      txn,
                      workspaceId: wsMove,
                      itemId: itemId,
                      kindStr: delta >= 0 ? StockKind.ret.code : StockKind.sale.code,
                      qty: delta.abs(),
                      unitPrice: 0.0,
                      unitCost: 0.0,
                      now: now,
                    );
                  }
                }
              }
            } catch (e, st) {
              debugPrint(
                  'applyRemote stockMove delete delta error (${op.id}): $e\n$st');
              SyncDiagnostics.instance.recordLocalizedError(
                ErrorLocalizationMapper.map(e),
              );
              rethrow;
            }
          }
          await _mirrorTrash(txn, op, existing);
          break;
        }
        if (op.entityType == EntityKind.user) {
          try {
            final joinedRows = await txn.query(
              'settings',
              where: "key = 'sync.joinedAtMs'",
              limit: 1,
            );
            final joinedMs = joinedRows.isNotEmpty
                ? (int.tryParse('${joinedRows.first['value'] ?? ''}'.trim()) ?? 0)
                : 0;
            if (joinedMs > 0) {
              final isSelfUser = existing.isNotEmpty &&
                  ((existing.first['is_me'] as num?)?.toInt() ?? 0) == 1;
              String ourDevId = '';
              try {
                ourDevId = requireDeviceId;
              } catch (e, st) {
                DiagnosticLogger.instance.recordError('sync.apply.L2519', e, stackTrace: st);
              }
              final targetDevId =
                  '${op.payload['expelled_device_id'] ?? op.payload['revoked_device_id'] ?? ''}'
                      .trim();
              if (isSelfUser ||
                  (ourDevId.isNotEmpty && targetDevId == ourDevId)) {
                final opDt = safeParseNullableDateTime(delTime) ??
                    safeParseNullableDateTime(op.timestamp) ??
                    safeParseNullableDateTime(op.deviceTime);
                final opMs = opDt?.millisecondsSinceEpoch ?? 0;
                if (opMs == 0 || opMs <= joinedMs + 10000) {
                  await _insertStoredOperation(txn, op);
                  return true;
                }
              }
            }
          } catch (e, st) {
            DiagnosticLogger.instance.recordError('sync.apply.L2535', e, stackTrace: st);
          }
        }
        final canMutateByPk = table != 'warehouse_stocks' ||
            existing.isNotEmpty ||
            (op.payload['warehouse_id'] == null &&
                op.payload['item_id'] == null);
        final targetDelPk = (table == 'warehouse_stocks' && existing.isNotEmpty)
            ? existing.first[primaryKey]
            : op.entityId;
        if (canMutateByPk && columns.contains('deleted_at')) {
          final delMap = <String, Object?>{
            'deleted_at': delTime,
            if (columns.contains('is_deleted')) 'is_deleted': 1,
            if (columns.contains('is_active')) 'is_active': 0,
            if (columns.contains('deleted_by') &&
                (op.entityType == EntityKind.message ||
                    op.entityType == EntityKind.conversation))
              'deleted_by': op.payload['deleted_by']?.toString() ?? op.deviceId,
            if (columns.contains('sync_state')) 'sync_state': 'synced',
            if (columns.contains('updated_at')) 'updated_at': now,
          };
          await txn.update(
              table,
              delMap,
              where: '$primaryKey = ?',
              whereArgs: [targetDelPk]);
          // (دفعة 57) حذف محادثة وارد يسوّم رسائلها أيضاً — تناظر كامل
          // مع سلوك deleteConversation المحلي.
          if (op.entityType == EntityKind.conversation) {
            try {
              await txn.update(
                  'messages',
                  {
                    'deleted_at': op.deviceTime,
                    'deleted_by':
                        op.payload['deleted_by']?.toString() ?? op.deviceId,
                    'sync_state': 'synced',
                  },
                  where:
                      "conversation_id = ? AND COALESCE(deleted_at,'') = ''",
                  whereArgs: [op.entityId]);
            } catch (e, st) {
              DiagnosticLogger.instance.recordError('sync.apply.L2576', e, stackTrace: st);
            }
          }
        } else if (canMutateByPk) {
          await txn.delete(table,
              where: '$primaryKey = ?', whereArgs: [targetDelPk]);
        }
        if (op.entityType == EntityKind.tx) {
          try {
            // [M7] تقييد التحديث بـ workspace_id عند توفره للانضباط الهندسي وعزل المنشآت
            final hasWs = op.workspaceId.trim().isNotEmpty;
            await txn.update(
              'cashbox_moves',
              {'deleted_at': delTime, 'updated_at': now},
              where: hasWs
                  ? "workspace_id = ? AND tx_id = ? AND COALESCE(deleted_at,'') = ''"
                  : "tx_id = ? AND COALESCE(deleted_at,'') = ''",
              whereArgs: hasWs
                  ? [op.workspaceId, int.tryParse(op.entityId) ?? op.entityId]
                  : [int.tryParse(op.entityId) ?? op.entityId],
            );
          } catch (e, st) {
            DiagnosticLogger.instance.recordError('sync.apply.L2596', e, stackTrace: st);
          }
        } else if (op.entityType == EntityKind.voucher) {
          try {
            final hasWs = op.workspaceId.trim().isNotEmpty;
            await txn.update(
              'cashbox_moves',
              {'deleted_at': delTime, 'updated_at': now},
              where: hasWs
                  ? "workspace_id = ? AND voucher_id = ? AND COALESCE(deleted_at,'') = ''"
                  : "voucher_id = ? AND COALESCE(deleted_at,'') = ''",
              whereArgs: hasWs
                  ? [op.workspaceId, int.tryParse(op.entityId) ?? op.entityId]
                  : [int.tryParse(op.entityId) ?? op.entityId],
            );
          } catch (e, st) {
            DiagnosticLogger.instance.recordError('sync.apply.L2610', e, stackTrace: st);
          }
        } else if (op.entityType == EntityKind.item) {
          try {
            final hasWs = op.workspaceId.trim().isNotEmpty;
            final itemIdArg = int.tryParse(op.entityId) ?? op.entityId;
            await AppDatabase.runWithStockMoveResetAllowed(txn, () async {
              await txn.update(
                'stock_moves',
                {'deleted_at': delTime},
                where: hasWs
                    ? "COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ? AND item_id = ? AND COALESCE(TRIM(deleted_at), '') = ''"
                    : "item_id = ? AND COALESCE(TRIM(deleted_at), '') = ''",
                whereArgs: hasWs
                    ? [op.workspaceId.trim(), op.workspaceId.trim(), itemIdArg]
                    : [itemIdArg],
              );
            });
            await txn.delete(
              'warehouse_stocks',
              where: hasWs
                  ? "COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ? AND item_id = ?"
                  : 'item_id = ?',
              whereArgs: hasWs
                  ? [op.workspaceId.trim(), op.workspaceId.trim(), itemIdArg]
                  : [itemIdArg],
            );
          } catch (e, st) {
            DiagnosticLogger.instance.recordError('sync.apply.item_delete_cascade', e, stackTrace: st);
          }
        }
        // مزامنة سلة المهملات: الحذف الوارد من جهاز آخر يظهر في سلتنا
        // أيضاً حتى يمكن استرجاعه من أي جهاز في المجموعة.
        await _mirrorTrash(txn, op, existing);
        break;
      case OpKind.restore:
        final preRestoreItemRow =
            (op.entityType == EntityKind.item && existing.isNotEmpty)
                ? Map<String, Object?>.from(existing.first)
                : null;
        var restoredStockMoveApplied = false;
        Map<String, Object?>? restoredStockMoveRow;
        final hasDomainPayload = op.payload.keys.any(
          (k) => k != 'items' && k != primaryKey && columns.contains(k),
        );
        if (existing.isEmpty && hasDomainPayload) {
          await nullDanglingSection(txn, table, row);
          final missingParent = await findMissingForeignParent(
            txn,
            table,
            row,
            op,
            txLines: (table == 'transactions' || table == 'warehouse_transfers')
                ? lines
                : null,
            checkRequiredOnInsert: true,
          );
          if (missingParent != null) {
            final qDetails =
                'Deferred restore ${op.entityType.name}:${op.entityId} awaiting ${missingParent.table}:${missingParent.id}';
            await SyncQuarantineStore.quarantineOp(
              txn,
              op: op,
              reason: SyncQuarantineStore.kReasonMissingParentFk,
              missingParentTable: missingParent.table,
              missingParentId: missingParent.id,
              details: qDetails,
            );
            onQuarantined?.call(
              SyncQuarantineStore.kReasonMissingParentFk,
              qDetails,
            );
            return false;
          }
          final insertRow = <String, Object?>{
            ...row,
            primaryKey: op.entityId,
            if (columns.contains('deleted_at')) 'deleted_at': '',
            if (columns.contains('deleted_by')) 'deleted_by': null,
            if (columns.contains('restore_op_id')) 'restore_op_id': op.id,
            if (columns.contains('is_deleted')) 'is_deleted': 0,
            if (columns.contains('is_active')) 'is_active': 1,
            if (columns.contains('archived')) 'archived': 0,
            if (columns.contains('updated_at')) 'updated_at': now,
            if (columns.contains('sync_state')) 'sync_state': 'synced',
          };
          if (table == 'warehouse_stocks' && insertRow[primaryKey] != null) {
            final pkConflict = await txn.query(
              table,
              columns: [primaryKey],
              where: '$primaryKey = ?',
              whereArgs: [insertRow[primaryKey]],
              limit: 1,
            );
            if (pkConflict.isNotEmpty) {
              insertRow[primaryKey] = newGlobalId();
            }
          }
          for (final col in tableInfo) {
            final name = col['name'] as String;
            if (insertRow.containsKey(name)) continue;
            final notNull = (col['notnull'] as int? ?? 0) == 1;
            final hasDefault = col['dflt_value'] != null;
            final isPk = (col['pk'] as int? ?? 0) > 0;
            if (!notNull || hasDefault || isPk) continue;
            final type = ((col['type'] as String?) ?? '').toUpperCase();
            insertRow[name] = switch (name) {
              'created_at' || 'updated_at' || 'date' => now,
              _ => type.contains('INT') ||
                      type.contains('REAL') ||
                      type.contains('NUM')
                  ? 0
                  : '',
            };
          }
          final restorePk = insertRow[primaryKey];
          List<Map<String, Object?>> existingRestore = const [];
          if (restorePk != null) {
            existingRestore = await txn.query(
              table,
              columns: [primaryKey],
              where: '$primaryKey = ?',
              whereArgs: [restorePk],
              limit: 1,
            );
          }
          if (existingRestore.isEmpty && table == 'warehouse_stocks') {
            final whId = insertRow['warehouse_id'];
            final itId = insertRow['item_id'];
            final wsId = insertRow['workspace_id'] ?? op.workspaceId;
            if (whId != null && itId != null) {
              existingRestore = await txn.query(
                table,
                columns: [primaryKey],
                where: 'workspace_id = ? AND warehouse_id = ? AND item_id = ?',
                whereArgs: [wsId, whId, itId],
                limit: 1,
              );
            }
          }
          if (existingRestore.isNotEmpty) {
            if (table != 'stock_moves') {
              final targetPk = existingRestore.first[primaryKey];
              final updateMap = Map<String, Object?>.from(insertRow)
                ..remove(primaryKey);
              await txn.update(
                table,
                updateMap,
                where: '$primaryKey = ?',
                whereArgs: [targetPk],
              );
            }
          } else {
            await txn.insert(table, insertRow);
          }
          if (op.entityType == EntityKind.stockMove && existingRestore.isEmpty) {
            restoredStockMoveApplied = true;
            restoredStockMoveRow = insertRow;
          }
        } else if (op.entityType == EntityKind.stockMove && existing.isNotEmpty) {
          try {
            final oldMove = existing.first;
            final origId =
                (oldMove['id'] as num?)?.toInt() ?? int.tryParse(op.entityId);
            final itemId = oldMove['item_id'];
            final whId = (oldMove['warehouse_id'] as num?)?.toInt();
            final wsMove =
                '${oldMove['workspace_id'] ?? (op.workspaceId.trim().isEmpty ? 'default' : op.workspaceId.trim())}';
            final activeRev = origId != null
                ? await StockLedgerStore.findActiveReversalFor(txn, origId)
                : null;
            if (activeRev != null && itemId != null) {
              final revQty =
                  (activeRev['quantity'] as num?)?.toDouble() ?? 0.0;
              final counterDelta = StockLedgerMath.roundQty(-revQty);
              final alreadyRestored = await txn.query(
                'stock_moves',
                columns: const ['id'],
                where: 'notes LIKE ?',
                whereArgs: ['%[remote_restore:${op.id}]%'],
                limit: 1,
              );
              if (alreadyRestored.isEmpty &&
                  counterDelta.abs() > StockLedgerMath.kQtyEpsilon) {
                await txn.insert('stock_moves', {
                  'id': newGlobalId(),
                  'workspace_id': wsMove,
                  'item_id': itemId,
                  if (whId != null && whId > 0) 'warehouse_id': whId,
                  'quantity': counterDelta,
                  'kind': StockKind.reversal.code,
                  'unit_price': oldMove['unit_price'] ?? 0.0,
                  'unit_cost': oldMove['unit_cost'] ?? 0.0,
                  'account_id': oldMove['account_id'],
                  'reverses_move_id': activeRev['id'],
                  'notes':
                      'استعادة قيد مخزني عن بعد (#$origId) [remote_restore:${op.id}]',
                  'date': op.deviceTime.isNotEmpty ? op.deviceTime : now,
                  'created_at': now,
                });
                var adjustedWh = false;
                if (whId != null && whId > 0) {
                  adjustedWh = await _applyWarehouseDeltaInTxn(
                    txn,
                    workspaceId: op.workspaceId,
                    warehouseId: whId,
                    rawItemId: itemId,
                    delta: counterDelta,
                    setExact: false,
                    now: now,
                    op: op,
                    fallbackItemUpdate: false,
                  );
                }
                if (!adjustedWh) {
                  final itRows = await txn.query(
                    'items',
                    columns: ['quantity'],
                    where: 'id = ?',
                    whereArgs: [itemId],
                    limit: 1,
                  );
                  if (itRows.isNotEmpty) {
                    final curQty =
                        (itRows.first['quantity'] as num?)?.toDouble() ?? 0.0;
                    await StockWriteGateway.writeItemQuantityInTxn(
                      txn,
                      itemId: itemId,
                      quantity: StockLedgerMath.roundQty(
                        curQty + counterDelta,
                      ),
                      updatedAt: now,
                    );
                  }
                }
                await _recomputeRemoteItemWacInTxn(
                  txn,
                  workspaceId: wsMove,
                  itemId: itemId,
                  now: now,
                );
              }
            } else if ('${oldMove['deleted_at'] ?? ''}'.trim().isNotEmpty &&
                itemId != null) {
              final alreadyRestored = await txn.query(
                'stock_moves',
                columns: const ['id'],
                where: 'notes LIKE ?',
                whereArgs: ['%[remote_restore:${op.id}]%'],
                limit: 1,
              );
              final moveQty =
                  (oldMove['quantity'] as num?)?.toDouble() ?? 0.0;
              final kindStr = '${oldMove['kind'] ?? 'sale'}'.trim();
              if (alreadyRestored.isEmpty &&
                  moveQty != 0 &&
                  kindStr != 'adjust') {
                final restoreMoveId = newGlobalId();
                final delta = StockLedgerMath.roundQty(
                  kindStr == 'reversal'
                      ? moveQty
                      : StockKind.signForCode(kindStr) * moveQty,
                );
                await txn.insert('stock_moves', {
                  'id': restoreMoveId,
                  'workspace_id': wsMove,
                  'item_id': itemId,
                  if (whId != null && whId > 0) 'warehouse_id': whId,
                  'quantity': StockLedgerMath.roundQty(moveQty),
                  'kind': kindStr,
                  'unit_price': oldMove['unit_price'] ?? 0.0,
                  'unit_cost': oldMove['unit_cost'] ?? 0.0,
                  'account_id': oldMove['account_id'],
                  'notes':
                      '${oldMove['notes'] ?? ''} [remote_restore:${op.id}]'
                          .trim(),
                  'date': '${oldMove['date'] ?? now}',
                  'created_at': now,
                });
                var adjustedWh = false;
                if (whId != null && whId > 0) {
                  adjustedWh = await _applyWarehouseDeltaInTxn(
                    txn,
                    workspaceId: op.workspaceId,
                    warehouseId: whId,
                    rawItemId: itemId,
                    delta: delta,
                    setExact: false,
                    now: now,
                    op: op,
                    fallbackItemUpdate: false,
                  );
                }
                if (!adjustedWh) {
                  final itRows = await txn.query(
                    'items',
                    columns: ['quantity'],
                    where: 'id = ?',
                    whereArgs: [itemId],
                    limit: 1,
                  );
                  if (itRows.isNotEmpty) {
                    final curQty =
                        (itRows.first['quantity'] as num?)?.toDouble() ?? 0.0;
                    await StockWriteGateway.writeItemQuantityInTxn(
                      txn,
                      itemId: itemId,
                      quantity: StockLedgerMath.roundQty(curQty + delta),
                      updatedAt: now,
                    );
                  }
                }
                await _recomputeRemoteItemWacInTxn(
                  txn,
                  workspaceId: wsMove,
                  itemId: itemId,
                  now: now,
                );
              }
            }
          } catch (e, st) {
            debugPrint(
                'applyRemote stockMove restore delta error (${op.id}): $e\n$st');
            SyncDiagnostics.instance.recordLocalizedError(
              ErrorLocalizationMapper.map(e),
            );
            rethrow;
          }
        } else if (columns.contains('deleted_at')) {
          if (existing.isEmpty) {
            final qDetails =
                'Deferred restore ${op.entityType.name}:${op.entityId} awaiting $table:${op.entityId}';
            await SyncQuarantineStore.quarantineOp(
              txn,
              op: op,
              reason: SyncQuarantineStore.kReasonMissingParentFk,
              missingParentTable: table,
              missingParentId: op.entityId,
              details: qDetails,
            );
            onQuarantined?.call(
              SyncQuarantineStore.kReasonMissingParentFk,
              qDetails,
            );
            return false;
          }
          await nullDanglingSection(txn, table, row);
          final missingRestoreParent = await findMissingForeignParent(
            txn,
            table,
            row,
            op,
            txLines: (table == 'transactions' || table == 'warehouse_transfers')
                ? lines
                : null,
          );
          if (missingRestoreParent != null) {
            final qDetails =
                'Deferred restore ${op.entityType.name}:${op.entityId} awaiting ${missingRestoreParent.table}:${missingRestoreParent.id}';
            await SyncQuarantineStore.quarantineOp(
              txn,
              op: op,
              reason: SyncQuarantineStore.kReasonMissingParentFk,
              missingParentTable: missingRestoreParent.table,
              missingParentId: missingRestoreParent.id,
              details: qDetails,
            );
            onQuarantined?.call(
              SyncQuarantineStore.kReasonMissingParentFk,
              qDetails,
            );
            return false;
          }
          final wasSoftDeleted = existing.isNotEmpty &&
              '${existing.first['deleted_at'] ?? ''}'.trim().isNotEmpty;
          // (دفعة التدقيق) تصفير deleted_at وحده لا يكفي: الجداول ذات
          // العمودين (مثل items) تظل تعتبر السجل محذوفاً/معطلاً — يجب
          // رفع is_deleted وإعادة is_active معاً ليظهر الصنف المسترجع
          // فعلاً في الشاشات والاستعلامات.
          final targetRestorePk =
              (table == 'warehouse_stocks' && existing.isNotEmpty)
                  ? existing.first[primaryKey]
                  : op.entityId;
          await txn.update(
              table,
              {
                'deleted_at': '',
                if (columns.contains('deleted_by')) 'deleted_by': null,
                if (columns.contains('restore_op_id')) 'restore_op_id': op.id,
                if (columns.contains('is_deleted')) 'is_deleted': 0,
                if (columns.contains('is_active')) 'is_active': 1,
                if (columns.contains('archived')) 'archived': 0,
                if (columns.contains('updated_at')) 'updated_at': now,
                if (columns.contains('sync_state')) 'sync_state': 'synced',
              },
              where: '$primaryKey = ?',
              whereArgs: [targetRestorePk]);
          if (op.entityType == EntityKind.stockMove && wasSoftDeleted) {
            restoredStockMoveApplied = true;
            restoredStockMoveRow = existing.first;
          }
        }
        if (restoredStockMoveApplied && restoredStockMoveRow != null) {
          try {
            final itemId = restoredStockMoveRow['item_id'];
            final whId = (restoredStockMoveRow['warehouse_id'] as num?)?.toInt();
            final moveId = restoredStockMoveRow['id'] ?? op.entityId;
            final moveQty = StockLedgerMath.roundQty(
                (restoredStockMoveRow['quantity'] as num?)?.toDouble() ?? 0.0);
            final kindStr =
                '${restoredStockMoveRow['kind'] ?? 'sale'}'.trim();
            if (itemId != null && moveQty != 0 && kindStr != 'adjust') {
              final alreadyAppliedByItemOp = _snapshotAppliedMoveIds
                  .remove('${op.workspaceId}:$moveId');
              if (!alreadyAppliedByItemOp) {
                final delta = StockLedgerMath.roundQty(
                  kindStr == 'reversal'
                      ? moveQty
                      : StockKind.signForCode(kindStr) * moveQty,
                );
                var adjustedWh = false;
                if (whId != null && whId > 0) {
                  adjustedWh = await _applyWarehouseDeltaInTxn(
                    txn,
                    workspaceId: op.workspaceId,
                    warehouseId: whId,
                    rawItemId: itemId,
                    delta: delta,
                    setExact: false,
                    now: now,
                    op: op,
                    fallbackItemUpdate: false,
                  );
                }
                if (!adjustedWh) {
                  final itRows = await txn.query(
                    'items',
                    columns: ['quantity'],
                    where: 'id = ?',
                    whereArgs: [itemId],
                    limit: 1,
                  );
                  if (itRows.isNotEmpty) {
                    final curQty =
                        (itRows.first['quantity'] as num?)?.toDouble() ?? 0.0;
                    await StockWriteGateway.writeItemQuantityInTxn(
                      txn,
                      itemId: itemId,
                      quantity: StockLedgerMath.roundQty(curQty + delta),
                      updatedAt: now,
                    );
                  }
                }
                final wsMove = op.workspaceId.trim().isEmpty
                    ? 'default'
                    : op.workspaceId.trim();
                await _recomputeRemoteItemWacInTxn(
                  txn,
                  workspaceId: wsMove,
                  itemId: itemId,
                  now: now,
                );
              }
            }
          } catch (e, st) {
            debugPrint(
                'applyRemote stockMove restore delta error (${op.id}): $e\n$st');
            SyncDiagnostics.instance.recordLocalizedError(
              ErrorLocalizationMapper.map(e),
            );
            rethrow;
          }
        }
        if (op.entityType == EntityKind.tx) {
          if (lines != null) {
            await _replaceInvoiceLines(txn, op, lines);
          }
          await _restoreCashboxMovesForRemoteTx(txn, op, now: now);
        } else if (op.entityType == EntityKind.item) {
          await _restoreItemStockCascadeInTxn(
            txn,
            op,
            preRestoreRow: preRestoreItemRow,
            now: now,
          );
        } else if (op.entityType == EntityKind.cashboxMove) {
          final cbId = row['cashbox_id'] ?? existing.firstOrNull?['cashbox_id'];
          await _notifyOfflineCashboxDeficitIfNeeded(
            txn,
            op: op,
            cashboxId: cbId,
            now: now,
          );
        }
        if (op.entityType == EntityKind.pharmacyInvoice && lines != null) {
          await _replacePharmacyInvoiceLines(txn, op, lines);
        }
        if (op.entityType == EntityKind.warehouseTransfer && lines != null) {
          await _replaceWarehouseTransferLines(txn, op, lines);
        }
        if (op.entityType == EntityKind.warehouseStock) {
          final itemId = row['item_id'] ?? existing.firstOrNull?['item_id'];
          await _recalculateItemQtyFromWarehouses(txn, itemId, now: now);
        }
        if (op.entityType == EntityKind.section) {
          final secId = int.tryParse(op.entityId);
          await _autoHealOrphanItems(txn, sectionId: secId);
        } else if (op.entityType == EntityKind.itemCategory) {
          final catId = int.tryParse(op.entityId);
          await _autoHealOrphanItems(txn, categoryId: catId);
        } else if (op.entityType == EntityKind.warehouse) {
          final whWs = op.workspaceId.trim().isEmpty
              ? defaultWorkspaceIdConst
              : op.workspaceId.trim();
          final whCode = '${row['code'] ?? ''}'.trim().toUpperCase();
          final whIsDef = ((row['is_default'] as num?)?.toInt() ?? 0) == 1;
          final whIdInt = int.tryParse(op.entityId) ?? 0;
          if (whIdInt == AppDatabase.canonicalMainWarehouseIdForWorkspace(whWs) ||
              whCode == 'MAIN' ||
              whIsDef) {
            try {
              await AppDatabase.consolidateLegacyMainWarehouse(
                txn,
                workspaceId: whWs,
                allowCreateCanonical: false,
              );
            } catch (e, st) {
              DiagnosticLogger.instance.recordError('sync.apply.consolidate_wh', e, stackTrace: st);
            }
          }
          await alignDefaultWarehouseSettingIfOrphanInTxn(txn);
        } else if (op.entityType == EntityKind.cashbox) {
          final cbWs = op.workspaceId.trim().isEmpty
              ? defaultWorkspaceIdConst
              : op.workspaceId.trim();
          final cbKind = '${row['kind'] ?? ''}'.trim().toLowerCase();
          final cbIsMain = ((row['is_main'] as num?)?.toInt() ?? 0) == 1;
          final cbIdInt = int.tryParse(op.entityId) ?? 0;
          if (cbIdInt == AppDatabase.canonicalMainCashboxIdForWorkspace(cbWs) ||
              cbKind == 'main' ||
              cbIsMain) {
            try {
              await AppDatabase.consolidateLegacyMainCashbox(
                txn,
                workspaceId: cbWs,
                allowCreateCanonical: false,
              );
            } catch (e, st) {
              DiagnosticLogger.instance.recordError('sync.apply.consolidate_cb', e, stackTrace: st);
            }
          }
        }
        // الاسترجاع على جهاز آخر يزيل السجل المقابل من سلتنا المحلية.
        await _removeTrashMirror(txn, op);
        break;
    }
    // (إصلاح تسليم الإدارة) العملية السيادية ownershipTransfer: تقلب علم
    // الملكية محلياً فور وصولها — الجهاز المستلم يصبح مالكاً (is_owner=1
    // + workspaceMode=host) دون إعادة تشغيل أو مسح بيانات، والبقية تنزع
    // الملكية عن المدير السابق.
    if (op.entityType == EntityKind.setting &&
        op.entityId == 'ownershipTransfer') {
      await _applyOwnershipTransfer(txn, op,
          preverifiedTakeoverIdentities: preverifiedTakeoverIdentities);
    } else if (op.entityType == EntityKind.setting &&
        (op.entityId.startsWith('deviceExpelled:') ||
            op.entityId.startsWith('deviceRevoked:'))) {
      try {
        String ourDevId = '';
        try {
          ourDevId = requireDeviceId;
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('sync.apply.L3055', e, stackTrace: st);
        }
        if (ourDevId.isNotEmpty &&
            (op.entityId == 'deviceExpelled:$ourDevId' ||
                op.entityId == 'deviceRevoked:$ourDevId')) {
          final joinedRows = await txn.query(
            'settings',
            where: "key = 'sync.joinedAtMs'",
            limit: 1,
          );
          final joinedMs = joinedRows.isNotEmpty
              ? (int.tryParse('${joinedRows.first['value'] ?? ''}'.trim()) ?? 0)
              : 0;
          final valStr = '${op.payload['value'] ?? ''}'.trim();
          final opDt = safeParseNullableDateTime(valStr) ??
              safeParseNullableDateTime(op.timestamp) ??
              safeParseNullableDateTime(op.deviceTime);
          final opMs = opDt?.millisecondsSinceEpoch ?? 0;
          if (joinedMs > 0 && (opMs == 0 || opMs <= joinedMs + 10000)) {
            await txn.delete(
              'settings',
              where: 'key = ?',
              whereArgs: [op.entityId],
            );
          }
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('sync.apply.L3080', e, stackTrace: st);
      }
    } else if (op.entityType == EntityKind.setting &&
        op.entityId == 'profile.owner_name') {
      try {
        final syncedName = '${op.payload['value'] ?? ''}'.trim();
        if (syncedName.isNotEmpty) {
          final modeRows = await txn.query(
            'sync_meta',
            where: "key = 'workspaceMode'",
            limit: 1,
          );
          final modeVal = modeRows.isNotEmpty
              ? '${modeRows.first['value'] ?? ''}'.trim()
              : '';
          if (modeVal != 'member') {
            String ourId = '';
            try {
              ourId = requireDeviceId;
            } catch (e, st) {
              DiagnosticLogger.instance.recordError('sync.apply.L3098', e, stackTrace: st);
            }
            var isNewerThanLocal = true;
            var localName = '';
            if (ourId.isNotEmpty) {
              var recentRenameMs = 0;
              try {
                final rrRows = await txn.query(
                  'sync_meta',
                  columns: ['value'],
                  where: 'key = ?',
                  whereArgs: ['selfRenameAtMs:$ourId'],
                  limit: 1,
                );
                if (rrRows.isNotEmpty) {
                  recentRenameMs =
                      int.tryParse('${rrRows.first['value'] ?? ''}'.trim()) ??
                          0;
                }
              } catch (e, st) {
                DiagnosticLogger.instance.recordError('sync.apply.L3116', e, stackTrace: st);
              }
              final devRows = await txn.query(
                'devices',
                columns: ['name', 'updated_at', 'is_owner'],
                where: 'id = ?',
                whereArgs: [ourId],
                limit: 1,
              );
              if (devRows.isNotEmpty) {
                final isDevOwner =
                    ((devRows.first['is_owner'] as num?)?.toInt() ?? 0) == 1;
                if (!isDevOwner) {
                  isNewerThanLocal = false;
                } else {
                  final localUpd =
                      '${devRows.first['updated_at'] ?? ''}'.trim();
                  localName = '${devRows.first['name'] ?? ''}'.trim();
                  final localUpdMs =
                      safeParseNullableDateTime(localUpd)?.millisecondsSinceEpoch ??
                          0;
                  final effectiveLocalMs =
                      localUpdMs > recentRenameMs ? localUpdMs : recentRenameMs;
                  final opMs = op.serverTimeMs > 0
                      ? op.serverTimeMs
                      : (safeParseNullableDateTime(op.timestamp)
                              ?.millisecondsSinceEpoch ??
                          safeParseNullableDateTime(op.deviceTime)
                              ?.millisecondsSinceEpoch ??
                          0);
                  final isFromOtherDev =
                      op.deviceId.trim().isNotEmpty && op.deviceId.trim() != ourId;
                  if (isCustomDeviceName(localName) &&
                      ((effectiveLocalMs > 0 && opMs > 0 && effectiveLocalMs > opMs) ||
                          (recentRenameMs > 0 &&
                              DateTime.now().millisecondsSinceEpoch -
                                      recentRenameMs <
                                  60000 &&
                              isFromOtherDev))) {
                    isNewerThanLocal = false;
                  }
                }
              }
            }
            if (isNewerThanLocal) {
              await txn.insert(
                'settings',
                {'key': 'sync.deviceName', 'value': syncedName},
                conflictAlgorithm: ConflictAlgorithm.replace,
              );
              await txn.insert(
                'settings',
                {'key': 'account.name', 'value': syncedName},
                conflictAlgorithm: ConflictAlgorithm.replace,
              );
              await txn.update(
                'workspaces',
                {'owner_name': syncedName, 'updated_at': now},
                where: 'id = ?',
                whereArgs: [op.workspaceId],
              );
              if (ourId.isNotEmpty) {
                await txn.update(
                  'devices',
                  {'name': syncedName, 'updated_at': now},
                  where: 'id = ?',
                  whereArgs: [ourId],
                );
              }
              await txn.update(
                'users',
                {'name': syncedName, 'updated_at': now},
                where: 'is_me = 1',
              );
            } else if (isCustomDeviceName(localName)) {
              // استعادة القيمة المحلية الأحدث داخل settings حتى لا يرتد الاسم بسبب row['value'].
              await txn.insert(
                'settings',
                {'key': 'profile.owner_name', 'value': localName},
                conflictAlgorithm: ConflictAlgorithm.replace,
              );
            }
          }
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('sync.apply.L3199', e, stackTrace: st);
      }
    } else if (op.entityType == EntityKind.setting &&
        (op.entityId == 'org.icon.b64' || op.entityId == 'org_icon_b64')) {
      try {
        final rawIcon = '${op.payload['value'] ?? ''}'.trim();
        if (rawIcon.isNotEmpty) {
          if (op.entityId == 'org_icon_b64') {
            await txn.insert(
              'settings',
              {'key': 'org.icon.b64', 'value': rawIcon},
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
          }
          final logoPath = await MediaPaths.materializeOrgLogoBase64(rawIcon);
          if (logoPath.isNotEmpty) {
            await txn.insert(
              'settings',
              {'key': 'logo', 'value': logoPath},
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
          }
        } else {
          await txn.insert(
            'settings',
            {'key': 'org.icon.b64', 'value': ''},
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
          await txn.insert(
            'settings',
            {'key': 'logo', 'value': ''},
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('sync.apply.L3232', e, stackTrace: st);
      }
    } else if (op.entityType == EntityKind.setting &&
        op.entityId.startsWith('item_conflict:')) {
      try {
        final rawVal = '${op.payload['value'] ?? ''}'.trim();
        final conflict = OfflineItemConflict.tryParseJson(rawVal);
        if (conflict != null) {
          if (conflict.isPending) {
            await _recordAndNotifyItemConflict(
              this,
              txn,
              conflict,
              workspaceId: op.workspaceId,
              syncSetting: false,
            );
          } else {
            await txn.update(
              'notifications',
              {
                'seen': 1,
                'title': '✅ تم حل تعارض الصنف (${conflict.item1Name})',
              },
              where: "entity_type = 'item_conflict' AND entity_id = ?",
              whereArgs: [conflict.key],
            );
            ItemConflictHooks.notifyConflict(conflict);
          }
        }
      } catch (e, st) {
        debugPrint('applyRemoteOperation item_conflict error: $e\n$st');
      }
    } else if (op.entityType == EntityKind.setting &&
        op.entityId.startsWith('credit_reactivate_req:')) {
      try {
        final rawVal = '${op.payload['value'] ?? ''}'.trim();
        if (rawVal.isNotEmpty) {
          final parsed = jsonDecode(rawVal);
          if (parsed is Map) {
            final accId = '${parsed['accountId'] ?? ''}';
            final accName = '${parsed['accountName'] ?? 'عميل'}';
            final requester = '${parsed['requester'] ?? 'عضو'}';
            final note = '${parsed['note'] ?? ''}'.trim();
            final title = '🔔 طلب إعادة تفعيل البيع الآجل: $accName';
            final body = note.isEmpty
                ? 'أرسل ($requester) طلباً لإعادة تفعيل البيع الآجل للحساب «$accName».'
                : 'أرسل ($requester) طلباً لإعادة تفعيل البيع الآجل للحساب «$accName»: $note';
            await txn.insert('notifications', {
              'workspace_id': op.workspaceId,
              'title': title,
              'body': body,
              'kind': 'warning',
              'seen': 0,
              'entity_type': 'account',
              'entity_id': accId,
              'created_at': DateTime.now().toIso8601String(),
            });
            ChatHooks.emitRemoteNotice(RemoteNotifyEvent(
              title: title,
              body: body,
              kind: 'warning',
              entityType: 'account',
              entityId: accId,
              pushExternal: true,
            ));
          }
        }
      } catch (e, st) {
        debugPrint('applyRemoteOperation credit_reactivate_req error: $e\n$st');
      }
    }
    await _maybeRecordRemoteNotifications(
      txn,
      op: op,
      row: row,
      existing: existing,
      ownDevId: ownDevId,
    );
    await _insertStoredOperation(txn, op);
    if (op.entityType == EntityKind.message) {
      SyncActivityBus.instance.ping();
    }
    return true;
  }

  static bool _isReceiptImageOnlyTxUpdate(
    SyncOperation op,
    Map<String, Object?> row,
    List<Map<String, Object?>> existing,
  ) {
    if (op.entityType != EntityKind.tx || op.opType != OpKind.update) {
      return false;
    }
    if (op.payload['__receipt_image_only'] == true) {
      return true;
    }
    if (existing.isEmpty) return false;
    if (op.payload['items'] != null) return false;
    final hasImageTouch = row.containsKey('image') ||
        row.containsKey('attachment_hash');
    if (!hasImageTouch) return false;
    final prev = existing.first;
    const protectedCols = <String>[
      'amount',
      'currency',
      'type',
      'account_id',
      'from_id',
      'to_id',
      'rate',
      'sign',
      'description',
      'reference',
      'notes',
      'category',
      'status',
      'doc_kind',
      'date',
      'deleted_at',
      'original_tx_id',
      'shift_id',
      'device_id',
      'cashbox_id',
      'warehouse_id',
      'expense_category_id',
      'created_by_user_id',
      'cashier_name',
      'is_deleted',
      'restore_op_id',
    ];
    for (final col in protectedCols) {
      if (!row.containsKey(col)) continue;
      final a = row[col];
      final b = prev[col];
      if (a == null && b == null) continue;
      if (a is num && b is num) {
        if ((a.toDouble() - b.toDouble()).abs() > 1e-6) return false;
        continue;
      }
      if ('${a ?? ''}'.trim() != '${b ?? ''}'.trim()) {
        return false;
      }
    }
    return true;
  }

  static bool _isItemMediaOnlyUpdate(
    SyncOperation op,
    Map<String, Object?> row,
    List<Map<String, Object?>> existing,
  ) {
    if (op.entityType != EntityKind.item || op.opType != OpKind.update) {
      return false;
    }
    if (op.payload['__media_backfill'] == 1 ||
        op.payload['__media_backfill'] == true) {
      return true;
    }
    if (existing.isEmpty) return false;
    final hasMediaTouch = row.containsKey('image') ||
        (op.payload['thumb_b64'] is String &&
            (op.payload['thumb_b64'] as String).trim().isNotEmpty) ||
        op.payload['image_cleared'] == 1;
    if (!hasMediaTouch) return false;
    final prev = existing.first;
    const protectedCols = <String>[
      'name',
      'sku',
      'plu',
      'barcode',
      'unit',
      'currency',
      'category',
      'notes',
      'buy_price',
      'sell_price',
      'wholesale_price',
      'quantity',
      'min_quantity',
      'category_id',
      'section_id',
      'expiry_date',
      'units_json',
      'exclude_from_shortages',
      'archived',
      'is_active',
      'is_deleted',
      'deleted_at',
    ];
    for (final col in protectedCols) {
      if (!row.containsKey(col)) continue;
      final a = row[col];
      final b = prev[col];
      if (a == null && b == null) continue;
      if (a is num && b is num) {
        if ((a.toDouble() - b.toDouble()).abs() > 1e-6) return false;
        continue;
      }
      if ('${a ?? ''}'.trim() != '${b ?? ''}'.trim()) {
        return false;
      }
    }
    return true;
  }

  /// إشعارات تفاضلية حسب الدور ومسؤولية الجهاز:
  /// - تقمع العمليات التاريخية أثناء الانضمام أو التأسيس لمنع طوفان الإشعارات.
  /// - المدير يرى كافة عمليات الأجهزة (ودفع خارجي للعمليات المهمة أو كلها حسب إعداد «notify.ownerAllPeerOps»).
  /// - الأعضاء يُخطَرون فقط بما يخص عملهم مباشرة (مثل إيقاف/تفعيل البيع الآجل لعميل أو سندات قيد الاعتماد).
  Future<void> _maybeRecordRemoteNotifications(
    DatabaseExecutor txn, {
    required SyncOperation op,
    required Map<String, Object?> row,
    required List<Map<String, Object?>> existing,
    required String ownDevId,
  }) async {
    try {
      final senderDev = op.deviceId.trim();
      if (senderDev.isEmpty || (ownDevId.isNotEmpty && senderDev == ownDevId)) {
        return;
      }
      if (op.entityType != EntityKind.account &&
          op.entityType != EntityKind.tx &&
          op.entityType != EntityKind.voucher &&
          op.entityType != EntityKind.item) {
        return;
      }

      final opMs = op.serverTimeMs > 0
          ? op.serverTimeMs
          : (safeParseNullableDateTime(op.timestamp)?.millisecondsSinceEpoch ??
              safeParseNullableDateTime(op.deviceTime)?.millisecondsSinceEpoch ??
              0);
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      if (opMs > 0 && (nowMs - opMs) > const Duration(hours: 12).inMilliseconds) {
        return;
      }

      var stMap = const <String, String>{};
      try {
        final stRows = await txn.query(
          'settings',
          columns: ['key', 'value'],
          where: "key IN ('sync.joinedAtMs', 'sync.lastRestoreAtMs', 'notify.ownerAllPeerOps')",
        );
        stMap = <String, String>{
          for (final r in stRows) '${r['key'] ?? ''}': '${r['value'] ?? ''}',
        };
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('sync.apply.L3479', e, stackTrace: st);
      }
      final joinedMs = int.tryParse((stMap['sync.joinedAtMs'] ?? '').trim()) ?? 0;
      final restoreMs = int.tryParse((stMap['sync.lastRestoreAtMs'] ?? '').trim()) ?? 0;
      final cutoffMs = joinedMs > restoreMs ? joinedMs : restoreMs;
      if (cutoffMs > 0 && opMs > 0 && opMs < cutoffMs - 5000) {
        return;
      }

      var isLocalOwner = false;
      if (ownDevId.isNotEmpty) {
        final devRows = await txn.query(
          'devices',
          columns: ['is_owner'],
          where: 'id = ?',
          whereArgs: [ownDevId],
          limit: 1,
        );
        if (devRows.isNotEmpty) {
          isLocalOwner = ((devRows.first['is_owner'] as num?)?.toInt() ?? 0) == 1;
        }
      }

      // 1) تغيير حالة البيع الآجل لعميل: حدث حرج يهم جميع الأجهزة.
      if (op.entityType == EntityKind.account &&
          op.opType == OpKind.update &&
          existing.isNotEmpty &&
          row.containsKey('is_suspended')) {
        final wasSusp =
            ((existing.first['is_suspended'] as num?)?.toInt() ?? 0) == 1;
        final nowSusp = ((row['is_suspended'] as num?)?.toInt() ?? 0) == 1;
        if (wasSusp != nowSusp) {
          final accName =
              '${row['name'] ?? existing.first['name'] ?? 'عميل'}'.trim();
          final reason = '${row['suspended_reason'] ?? ''}'.trim();
          final title = nowSusp
              ? '⛔ تم تقييد البيع الآجل: $accName'
              : '✅ تم إعادة تفعيل الآجل: $accName';
          final body = nowSusp
              ? (reason.isNotEmpty
                  ? 'السبب: $reason'
                  : 'تم إيقاف البيع الآجل مؤقتاً لهذا الحساب؛ البيع النقدي وسداد الأرصدة متاحان.')
              : 'أصبح البيع الآجل متاحاً مرة أخرى للحساب «$accName».';
          await txn.insert('notifications', {
            'workspace_id': op.workspaceId,
            'title': title,
            'body': body,
            'kind': nowSusp ? 'warning' : 'success',
            'seen': 0,
            'entity_type': 'account',
            'entity_id': op.entityId,
            'created_at': DateTime.now().toIso8601String(),
          });
          ChatHooks.emitRemoteNotice(RemoteNotifyEvent(
            title: title,
            body: body,
            kind: nowSusp ? 'warning' : 'success',
            entityType: 'account',
            entityId: op.entityId,
            pushExternal: true,
          ));
          return;
        }
      }

      final actor = await _resolveItemCreatorName(txn, op: op);

      if (isLocalOwner &&
          (op.entityType == EntityKind.tx ||
              op.entityType == EntityKind.voucher)) {
        try {
          final stLockRows = await txn.query(
            'settings',
            columns: const <String>['key', 'value'],
            where: "key IN ('auditLockDays', 'sync.lastServerTimeMs')",
          );
          var lockDays = 0;
          var srvMs = 0;
          for (final r in stLockRows) {
            final k = '${r['key'] ?? ''}';
            final v = '${r['value'] ?? ''}'.trim();
            if (k == 'auditLockDays') lockDays = int.tryParse(v) ?? 0;
            if (k == 'sync.lastServerTimeMs') srvMs = int.tryParse(v) ?? 0;
          }
          if (lockDays > 0) {
            final docDate = safeParseNullableDateTime(
              row['date'] ?? (existing.isNotEmpty ? existing.first['date'] : null),
            );
            if (docDate != null) {
              var effNow = DateTime.now();
              if (srvMs > 0) {
                final srvDt = DateTime.fromMillisecondsSinceEpoch(srvMs);
                if (srvDt.isAfter(effNow)) effNow = srvDt;
              }
              if (effNow.difference(docDate).inDays >= lockDays) {
                final entityRef = '${op.entityType.name}:${op.entityId}';
                final dupNotice = await txn.query(
                  'notifications',
                  columns: const <String>['id'],
                  where: "entity_type = 'audit_lock_conflict' AND entity_id = ?",
                  whereArgs: [entityRef],
                  limit: 1,
                );
                if (dupNotice.isEmpty) {
                  final dateLabel =
                      '${docDate.year.toString().padLeft(4, '0')}-${docDate.month.toString().padLeft(2, '0')}-${docDate.day.toString().padLeft(2, '0')}';
                  const title = '⚠️ عملية عن بُعد ضمن فترة القفل المحاسبي';
                  final body =
                      'أرسل ($actor) تعديلاً بتاريخ $dateLabel يقع ضمن فترة القفل ($lockDays يوماً). تمت المزامنة حفاظاً على التطابق وتحتاج مراجعتك.';
                  await txn.insert('notifications', {
                    'workspace_id': op.workspaceId,
                    'title': title,
                    'body': body,
                    'kind': 'warning',
                    'seen': 0,
                    'entity_type': 'audit_lock_conflict',
                    'entity_id': entityRef,
                    'created_at': DateTime.now().toIso8601String(),
                  });
                  ChatHooks.emitRemoteNotice(RemoteNotifyEvent(
                    title: title,
                    body: body,
                    kind: 'warning',
                    entityType: 'audit_lock_conflict',
                    entityId: entityRef,
                    pushExternal: true,
                  ));
                }
              }
            }
          }
        } catch (e) {
          debugPrint('audit_lock_conflict notice error: $e');
        }
      }

      if (!isLocalOwner) {
        // الأعضاء/المحاسب: يُخطَرون فقط بالسندات المعلقة لمن يملك صلاحية الاعتماد/المحاسبة.
        if (op.entityType == EntityKind.voucher &&
            op.opType == OpKind.create &&
            '${row['status'] ?? ''}' == 'draft') {
          final meRows = await txn.query(
            'users',
            columns: ['role', 'permissions'],
            where: "is_me = 1 AND COALESCE(deleted_at,'') = ''",
            limit: 1,
          );
          if (meRows.isNotEmpty) {
            final role = '${meRows.first['role'] ?? ''}'.trim().toLowerCase();
            final perms = '${meRows.first['permissions'] ?? ''}';
            if (role == 'admin' ||
                role == 'agent' ||
                role == 'accountant' ||
                perms.contains('approve_vouchers')) {
              final amt = (row['amount'] as num?)?.toDouble() ?? 0.0;
              final cur = '${row['currency'] ?? ''}'.trim();
              final title = '📄 سند جديد بانتظار المراجعة ($actor)';
              final body = 'المبلغ: ${Fmt.money(amt, 0)} $cur';
              await txn.insert('notifications', {
                'workspace_id': op.workspaceId,
                'title': title,
                'body': body,
                'kind': 'info',
                'seen': 0,
                'entity_type': 'voucher',
                'entity_id': op.entityId,
                'created_at': DateTime.now().toIso8601String(),
              });
              ChatHooks.emitRemoteNotice(RemoteNotifyEvent(
                title: title,
                body: body,
                kind: 'info',
                entityType: 'voucher',
                entityId: op.entityId,
                pushExternal: true,
              ));
            }
          }
        }
        return;
      }

      // استثناء تحديث/توليد صورة الإيصال وتحديث صور الأصناف الخلفي من الإشعارات الكاذبة.
      if (_isReceiptImageOnlyTxUpdate(op, row, existing) ||
          _isItemMediaOnlyUpdate(op, row, existing)) {
        return;
      }

      // 2) جهاز المدير: تغطية كاملة لكل عمليات الأقران في المنشأة.
      final ownerAllPush = (stMap['notify.ownerAllPeerOps'] ?? '1') == '1';
      final isSensitiveMutation = op.opType == OpKind.delete_ ||
          op.opType == OpKind.restore ||
          op.opType == OpKind.update;

      String title = '';
      String body = '';
      String kind = 'info';
      bool pushExternal = ownerAllPush || isSensitiveMutation;
      final entityType = switch (op.entityType) {
        EntityKind.tx => 'tx',
        EntityKind.voucher => 'voucher',
        EntityKind.item => 'item',
        EntityKind.account => 'account',
        _ => '',
      };

      switch (op.entityType) {
        case EntityKind.tx:
          final amt = double.tryParse(
                  '${row['amount'] ?? existing.firstOrNull?['amount'] ?? 0}') ??
              0.0;
          final cur =
              '${row['currency'] ?? existing.firstOrNull?['currency'] ?? ''}'
                  .trim();
          final desc =
              '${row['description'] ?? existing.firstOrNull?['description'] ?? ''}'
                  .trim();
          final discount =
              double.tryParse('${row['discount'] ?? 0}') ?? 0.0;
          if (discount > 0) pushExternal = true;
          final opType = OpType.fromCode(
              '${row['type'] ?? existing.firstOrNull?['type'] ?? 'inflow'}');
          final verb = switch (op.opType) {
            OpKind.delete_ => '🗑️ حذف عملية',
            OpKind.restore => '♻️ استعادة عملية',
            OpKind.update => '✏️ تعديل عملية',
            _ => '💰 ${opType.label}',
          };
          kind = op.opType == OpKind.delete_ || discount > 0 ? 'warning' : 'info';
          title = '$verb · $actor';
          body = '${Fmt.money(amt, 0)} $cur'
              '${discount > 0 ? ' (خصم ${Fmt.money(discount, 0)})' : ''}'
              '${desc.isNotEmpty ? ' · $desc' : ''}';
        case EntityKind.voucher:
          final amt = double.tryParse(
                  '${row['amount'] ?? existing.firstOrNull?['amount'] ?? 0}') ??
              0.0;
          final cur =
              '${row['currency'] ?? existing.firstOrNull?['currency'] ?? ''}'
                  .trim();
          final note =
              '${row['note'] ?? existing.firstOrNull?['note'] ?? ''}'.trim();
          final verb = switch (op.opType) {
            OpKind.delete_ => '🗑️ حذف سند',
            OpKind.restore => '♻️ استعادة سند',
            OpKind.update => '✏️ تعديل سند',
            _ => '📄 سند جديد',
          };
          kind = op.opType == OpKind.delete_ ? 'warning' : 'info';
          title = '$verb · $actor';
          body = '${Fmt.money(amt, 0)} $cur${note.isNotEmpty ? ' · $note' : ''}';
        case EntityKind.item:
          final itemName =
              '${row['name'] ?? existing.firstOrNull?['name'] ?? 'صنف'}'.trim();
          if (itemName == 'صنف' || itemName.startsWith('صنف مؤقت')) return;
          // (دمج إشعار عملية البيع) حركة البيع تُنتج عمليتَي مزامنة: عملية البيع
          // (tx → إشعار «إيراد») وعملية تعديل الصنف (item → إشعار «تعديل صنف»)
          // لنفس العملية. نطمس الإشعار المنفصل للصنف عندما يكون التعديل ناتجاً
          // عن حركة بيع (`__from_stock_move` ونوعها «sale»)، ليبقى إشعار واحد
          // واضح (الإيراد) للعملية، وتبقى التفاصيل الكاملة في سجل النشاط.
          // التعديلات/المرتجعات المستقلة تظل مُخطرة كسابق عهدها.
          final moveId = op.payload['__from_stock_move'];
          if (moveId != null && moveId != '') {
            final moveIdNum = int.tryParse('$moveId');
            if (moveIdNum != null) {
              final moveRows = await txn.query(
                'stock_moves',
                columns: ['kind'],
                where: 'id = ?',
                whereArgs: [moveIdNum],
                limit: 1,
              );
              if (moveRows.isNotEmpty &&
                  '${moveRows.first['kind'] ?? ''}'.trim() == 'sale') {
                return;
              }
            }
          }
          final verb = switch (op.opType) {
            OpKind.delete_ => '🗑️ حذف صنف',
            OpKind.restore => '♻️ استعادة صنف',
            OpKind.update => '📦 تعديل صنف',
            _ => '📦 صنف جديد',
          };
          kind = op.opType == OpKind.delete_ ? 'warning' : 'info';
          title = '$verb · $actor';
          body = itemName;
        case EntityKind.account:
          final accName =
              '${row['name'] ?? existing.firstOrNull?['name'] ?? 'حساب'}'.trim();
          final verb = switch (op.opType) {
            OpKind.delete_ => '🗑️ حذف حساب',
            OpKind.restore => '♻️ استعادة حساب',
            OpKind.update => '👤 تعديل حساب',
            _ => '👤 حساب جديد',
          };
          kind = op.opType == OpKind.delete_ ? 'warning' : 'info';
          title = '$verb · $actor';
          body = accName;
        default:
          return;
      }

      if (title.isEmpty) return;
      await txn.insert('notifications', {
        'workspace_id': op.workspaceId,
        'title': title,
        'body': body,
        'kind': kind,
        'seen': 0,
        'entity_type': entityType,
        'entity_id': op.entityId,
        'created_at': DateTime.now().toIso8601String(),
      });
      ChatHooks.emitRemoteNotice(RemoteNotifyEvent(
        title: title,
        body: body,
        kind: kind,
        entityType: entityType,
        entityId: op.entityId,
        pushExternal: pushExternal,
      ));
    } catch (e) {
      debugPrint('_maybeRecordRemoteNotifications error: $e');
    }
  }

  Future<void> _insertStoredOperation(
    DatabaseExecutor txn,
    SyncOperation op,
  ) async {
    try {
      await txn.insert(
        'operations',
        _storedOpMap(op, includeIsSynced: true),
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );
    } on DatabaseException catch (e) {
      if ('$e'.contains('is_synced')) {
        await txn.insert(
          'operations',
          _storedOpMap(op, includeIsSynced: false),
          conflictAlgorithm: ConflictAlgorithm.ignore,
        );
      } else {
        rethrow;
      }
    }
  }

  /// تطبيق نقل الملكية الوارد: تحقق سيادي (المرسل هو المالك المعروف
  /// محلياً) ثم قلب الأعلام ذرياً داخل نفس المعاملة.
  Future<void> _applyOwnershipTransfer(DatabaseExecutor txn, SyncOperation op,
      {Map<String, Map<String, String>?>? preverifiedTakeoverIdentities}) async {
    try {
      final decoded = jsonDecode('${op.payload['value'] ?? '{}'}');
      if (decoded is! Map) return;
      final newOwnerDev = '${decoded['owner_device_id'] ?? ''}';
      final newOwnerUid = decoded['owner_user_id'];
      final isReclaim = decoded['reclaim'] == true;
      final isCreatorRecovery = decoded['creator_recovery'] == true;
      final isEmailTakeover = decoded['email_takeover'] == true;
      if (newOwnerDev.isEmpty) return;
      // تحقق سيادي: مصدر العملية يجب أن يكون المالك المعروف محلياً —
      // جهاز عضو لا يستطيع تزوير نقل ملكية لنفسه.
      final curOwner = await txn.query('devices',
          columns: ['id'], where: 'is_owner = 1', limit: 1);
      if (curOwner.isNotEmpty && '${curOwner.first['id']}' != op.deviceId) {
        // (صمام أمان) استثناء الاسترجاع: المدير السابق المسجل محلياً من
        // آخر تسليم يحق له استعادة الملكية خلال نافذة الاسترجاع — نتحقق
        // أن المصدر هو فعلاً المالك السابق المعروف لدينا، لا أي عضو.
        bool allowed = false;
        if (isEmailTakeover) {
          allowed = await _verifyEmailTakeoverAuthorization(
            txn,
            op: op,
            decoded: decoded,
            newOwnerDev: newOwnerDev,
            preverifiedTakeoverIdentities: preverifiedTakeoverIdentities,
          );
          if (!allowed) {
            await _logRejectedEmailTakeover(
              txn,
              op: op,
              newOwnerDev: newOwnerDev,
            );
            return;
          }
        }
        if (!allowed && isReclaim) {
          final prev = await txn.query('sync_meta',
              where: 'key = ?', whereArgs: ['prevOwnerDeviceId'], limit: 1);
          allowed =
              prev.isNotEmpty && '${prev.first['value']}' == op.deviceId;
        }
        // (الاسترداد السيادي للمنشئ) creator_recovery: يُقبل حصراً إن
        // طابق مصدر العملية سجل المنشئ الدائم — من الكاش المحلي الموثوق
        // (creatorDeviceId يُروى من عقدة creator.json السحابية الثابتة).
        if (!allowed && isCreatorRecovery) {
          final c = await txn.query('settings',
              where: 'key = ?', whereArgs: ['creatorDeviceId'], limit: 1);
          allowed = c.isNotEmpty && '${c.first['value']}' == op.deviceId;
        }
        if (!allowed) return;
      }
      final now = DateTime.now().toIso8601String();
      String ourId = '';
      try {
        ourId = requireDeviceId;
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('sync.apply.L3887', e, stackTrace: st);
      }

      // فحص ما إذا كان هذا الجهاز يتبع لنفس حساب المالك المرسل لعملية email_takeover
      var isSameOwnerAccountLocal = false;
      if (isEmailTakeover && ourId.isNotEmpty && ourId != newOwnerDev) {
        final incomingEmail =
            '${decoded['owner_email'] ?? ''}'.trim().toLowerCase();
        final incomingUid = '${decoded['owner_uid'] ?? ''}'.trim();
        final localSettings = await txn.query(
          'settings',
          where:
              "key IN ('account.email', 'email', 'account.uid', 'account.lastOwnerUid', 'account.lastOwnerEmail')",
        );
        String localEmail = '';
        String localUid = '';
        for (final r in localSettings) {
          final k = '${r['key'] ?? ''}';
          final v = '${r['value'] ?? ''}'.trim();
          if ((k == 'account.email' ||
                  k == 'email' ||
                  k == 'account.lastOwnerEmail') &&
              localEmail.isEmpty &&
              v.isNotEmpty) {
            localEmail = v.toLowerCase();
          } else if ((k == 'account.uid' || k == 'account.lastOwnerUid') &&
              localUid.isEmpty &&
              v.isNotEmpty) {
            localUid = v;
          }
        }
        final wsRows = await txn.query(
          'workspaces',
          columns: ['owner_email', 'owner_google_id'],
          where: 'id = ?',
          whereArgs: [op.workspaceId],
          limit: 1,
        );
        final wsOwnerEmail = wsRows.isNotEmpty
            ? '${wsRows.first['owner_email'] ?? ''}'.trim().toLowerCase()
            : '';
        final wsOwnerUid = wsRows.isNotEmpty
            ? '${wsRows.first['owner_google_id'] ?? ''}'.trim()
            : '';
        final modeRows = await txn.query(
          'sync_meta',
          where: "key = 'workspaceMode'",
          limit: 1,
        );
        final localMode = modeRows.isNotEmpty
            ? '${modeRows.first['value'] ?? ''}'.trim()
            : '';
        final uidMatch = incomingUid.isNotEmpty &&
            ((localUid.isNotEmpty && incomingUid == localUid) ||
                (wsOwnerUid.isNotEmpty && incomingUid == wsOwnerUid));
        final emailMatch = incomingEmail.isNotEmpty &&
            ((localEmail.isNotEmpty && incomingEmail == localEmail) ||
                (wsOwnerEmail.isNotEmpty && incomingEmail == wsOwnerEmail));
        if (localMode != 'member' || (wsOwnerEmail.isNotEmpty && emailMatch) || uidMatch) {
          isSameOwnerAccountLocal = uidMatch || emailMatch;
        }
      }

      if (isSameOwnerAccountLocal) {
        // جهاز تابع لنفس حساب المالك: يُمنع تخفيضه إلى وكيل أو عضو ويحتفظ بوضع host ورتبة المالك
        await txn.insert(
            'sync_meta', {'key': 'workspaceMode', 'value': 'host'},
            conflictAlgorithm: ConflictAlgorithm.replace);
        await txn.delete('sync_meta',
            where: 'key = ?', whereArgs: ['demotedToAgentBy']);
        await txn.update(
          'devices',
          {
            'is_owner': 1,
            'is_paired': 1,
            'revoked_at': '',
            'expelled_at': '',
            'updated_at': now,
          },
          where: 'id = ?',
          whereArgs: [ourId],
        );
        return;
      }

      // ذاكرة المالك السابق: تُمكّن قبول عملية «استرجاع» شرعية لاحقاً،
      // ويُتحقق منها أعلاه — لا تُقبل إلا من هذا الجهاز تحديداً.
      final prevOwnerId = curOwner.isNotEmpty
          ? '${curOwner.first['id']}'
          : '${decoded['previous_owner_device_id'] ?? ''}';
      if (prevOwnerId.isNotEmpty && !isReclaim) {
        await txn.insert(
            'sync_meta', {'key': 'prevOwnerDeviceId', 'value': prevOwnerId},
            conflictAlgorithm: ConflictAlgorithm.replace);
      } else if (isReclaim) {
        // استرجاع مكتمل: تُمحى الذاكرة — تُستخدم مرة واحدة فقط.
        await txn.delete('sync_meta',
            where: 'key = ?', whereArgs: ['prevOwnerDeviceId']);
      }
      // (إصلاح أندرويد 7) العلم الاحتياطي للملكية على كل الأجهزة —
      // تقرأه isWorkspaceOwner عند غياب صف الجهاز مؤقتاً.
      await txn.insert(
          'sync_meta', {'key': 'ownerDeviceId', 'value': newOwnerDev},
          conflictAlgorithm: ConflictAlgorithm.replace);
      // 1) نزع الملكية عن الجميع ثم تتويج الجهاز الجديد.
      await txn.update('devices', {'is_owner': 0, 'updated_at': now});
      await txn.update(
          'devices',
          {
            'is_owner': 1,
            if (newOwnerUid != null) 'user_id': newOwnerUid,
            'revoked_at': '',
            'expelled_at': '',
            'is_paired': 1,
            'updated_at': now,
          },
          where: 'id = ?',
          whereArgs: [newOwnerDev]);
      // 2) ضمان أن مستخدم المالك الجديد مدير كامل الصلاحيات (حزام أمان
      //    إن سبقت هذه العملية عملياتِ users في الوصول).
      if (newOwnerUid != null) {
        final permStr = defaultPerms(UserRole.admin)
            .entries
            .where((e) => e.value)
            .map((e) => e.key)
            .join(',');
        await txn.update(
            'users',
            {
              'role': 'admin',
              'permissions': permStr,
              'active': 1,
              'deleted_at': '',
              'updated_at': now,
            },
            where: 'id = ?',
            whereArgs: [newOwnerUid]);
      }
      // 3) إن كنا نحن المستلم: الوضع يصبح host فوراً — تظهر «إدارة
      //    المجموعة» وشاشات الأجهزة دون خروج أو إعادة تشغيل.
      if (ourId.isNotEmpty && ourId == newOwnerDev) {
        await txn.insert(
            'sync_meta', {'key': 'workspaceMode', 'value': 'host'},
            conflictAlgorithm: ConflictAlgorithm.replace);
        await txn.delete('sync_meta',
            where: 'key = ?', whereArgs: ['demotedToAgentBy']);
      } else if (ourId.isNotEmpty &&
          (ourId == prevOwnerId || isEmailTakeover)) {
        final wasOwner = curOwner.any((r) => '${r['id']}' == ourId);
        if (wasOwner || ourId == prevOwnerId) {
          await txn.insert(
              'sync_meta', {'key': 'workspaceMode', 'value': 'member'},
              conflictAlgorithm: ConflictAlgorithm.replace);
          await txn.insert(
              'sync_meta', {'key': 'demotedToAgentBy', 'value': newOwnerDev},
              conflictAlgorithm: ConflictAlgorithm.replace);
          await txn.insert(
              'settings', {'key': 'creatorDeviceId', 'value': newOwnerDev},
              conflictAlgorithm: ConflictAlgorithm.replace);
          final agentPermStr = defaultPerms(UserRole.agent)
              .entries
              .where((e) => e.value)
              .map((e) => e.key)
              .join(',');
          await txn.update(
            'users',
            {
              'role': 'agent',
              'permissions': agentPermStr,
              'active': 1,
              'deleted_at': '',
              'updated_at': now,
            },
            where: 'is_me = 1',
          );
        }
      }
    } catch (e, st) {
      // حمولة تالفة لا تسقط بقية السحبة.
      DiagnosticLogger.instance.recordError('sync.apply.c2', e, stackTrace: st);
    }
  }

  /// التحقق التشفيري والسلطوي لعملية `email_takeover`:
  /// لا نكتفي أبداً بمجرد تطابق `op.deviceId == newOwnerDev`، بل نشترط:
  /// 1) تطابق هوية المالك المسجّلة في المنشأة (`owner_email` / `owner_google_id`).
  /// 2) توكن مصادقة صادر فعلاً من Firebase لهوية المالك، يُتحقق منه عبر
  ///    `accounts:lookup` — تحقق تشفيري حقيقي عند المصدر لا يستطيع أي
  ///    عضو تزويره. (دفعة التدقيق: مسار HMAC السابق كان مفتاحه مشتقاً
  ///    بالكامل من معطيات عامة يعرفها كل عضو، ومسار التوكن السابق لم
  ///    يتحقق من التوقيع أصلاً — كلاهما كان قابلاً للتزوير وقُطعا.)
  Future<bool> _verifyEmailTakeoverAuthorization(
    DatabaseExecutor txn, {
    required SyncOperation op,
    required Map<dynamic, dynamic> decoded,
    required String newOwnerDev,
    Map<String, Map<String, String>?>? preverifiedTakeoverIdentities,
  }) async {
    if (op.deviceId != newOwnerDev || newOwnerDev.isEmpty) return false;
    try {
      final wsId = op.workspaceId.trim().isNotEmpty
          ? op.workspaceId.trim()
          : requireWorkspaceId;
      String expectedEmail = '';
      String expectedUid = '';
      final wsRows = await txn.query(
        'workspaces',
        columns: ['owner_email', 'owner_google_id'],
        where: 'id = ?',
        whereArgs: [wsId],
        limit: 1,
      );
      if (wsRows.isNotEmpty) {
        expectedEmail =
            '${wsRows.first['owner_email'] ?? ''}'.trim().toLowerCase();
        expectedUid = '${wsRows.first['owner_google_id'] ?? ''}'.trim();
      }
      if (expectedEmail.isEmpty) {
        final stRows = await txn.query(
          'settings',
          columns: ['key', 'value'],
          where: "key IN ('account.lastOwnerEmail', 'account.email', 'owner_email')",
        );
        for (final r in stRows) {
          final v = '${r['value'] ?? ''}'.trim().toLowerCase();
          if (v.isNotEmpty && v.contains('@')) {
            expectedEmail = v;
            break;
          }
        }
      }
      if (expectedUid.isEmpty) {
        final uidRows = await txn.query(
          'settings',
          columns: ['value'],
          where: "key IN ('account.lastOwnerUid', 'account.uid')",
          limit: 1,
        );
        if (uidRows.isNotEmpty) {
          expectedUid = '${uidRows.first['value'] ?? ''}'.trim();
        }
      }

      if (expectedEmail.isEmpty && expectedUid.isEmpty) {
        return false;
      }

      final claimedEmail =
          '${decoded['owner_email'] ?? ''}'.trim().toLowerCase();
      final claimedUid = '${decoded['owner_uid'] ?? ''}'.trim();
      final verifiedClaim =
          '${decoded['verified_claim'] ?? decoded['auth_token'] ?? ''}'.trim();

      if (expectedEmail.isNotEmpty &&
          claimedEmail.isNotEmpty &&
          claimedEmail != expectedEmail) {
        return false;
      }
      if (expectedUid.isNotEmpty &&
          claimedUid.isNotEmpty &&
          claimedUid != expectedUid) {
        return false;
      }

      // (دفعة التدقيق) المسار الوحيد المقبول: توكن مصادقة صادر فعلاً من
      // Firebase (`verified_claim` / `auth_token`) يُتحقق منه لدى Firebase
      // عبر accounts:lookup — لا يستطيع أي عضو إصدار توكن يحمل هوية
      // المالك، وأي فشل في التحقق (توكن منتهٍ/مزوّر/شبكة معطلة) يُرفض
      // إغلاقاً كاملاً للباب.
      //
      // (تصويب معماري) هذا الاستدعاء يجري داخل db.transaction: طلب الشبكة
      // هنا كان يحتجز قفل قاعدة البيانات طوال مهلة lookup (حتى 12ث).
      // pull الحديث يمرر النتائج الموثقة محضّرة سلفاً من خارج المعاملة
      // فتُستهلك فوراً وبصورة متزامنة؛ غياب المفتاح = رفض دون أي شبكة.
      if (verifiedClaim.isNotEmpty && verifiedClaim.split('.').length == 3) {
        final Map<String, String>? identity;
        if (preverifiedTakeoverIdentities != null) {
          identity = preverifiedTakeoverIdentities[op.id];
        } else {
          // مسار الاستدعاء المباشر (بلا تحضير مسبق): يبقى التحقق الشبكي
          // كما هو — لا يُفتح باب قبول صامت لمجرد غياب التحضير.
          identity = await lookupFirebaseIdentity(verifiedClaim);
        }
        if (identity != null) {
          final tokenEmail = (identity['email'] ?? '').trim().toLowerCase();
          final tokenUid = (identity['uid'] ?? '').trim();
          final emailMatches = expectedEmail.isNotEmpty &&
              tokenEmail.isNotEmpty &&
              tokenEmail == expectedEmail;
          final uidMatches = expectedUid.isNotEmpty &&
              tokenUid.isNotEmpty &&
              tokenUid == expectedUid;
          if (emailMatches || uidMatches) {
            return true;
          }
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('sync.apply.L4182', e, stackTrace: st);
    }
    return false;
  }

  // (تصويب معماري) lookupFirebaseIdentity نُقلت إلى دالة عليا عامة أسفل
  // الملف ليستدعيها الناقل خارج معاملة SQLite قبل فتحها.


  /// تسجيل حدث أمني مهيكل في سجل التدقيق عند رفض محاولة `email_takeover` غير موثقة.
  Future<void> _logRejectedEmailTakeover(
    DatabaseExecutor txn, {
    required SyncOperation op,
    required String newOwnerDev,
  }) async {
    final nowIso = DateTime.now().toIso8601String();
    final wsId = op.workspaceId.trim().isNotEmpty
        ? op.workspaceId.trim()
        : requireWorkspaceId;
    final auditPayload = jsonEncode({
      'event': 'rejected_unverified_email_takeover',
      'op_id': op.id,
      'sender_device_id': op.deviceId,
      'claimed_owner_device_id': newOwnerDev,
      'workspace_id': wsId,
      'timestamp': nowIso,
    });
    try {
      await txn.insert('activity', {
        'workspace_id': wsId,
        'text': auditPayload,
        'ref_type': 'security_audit',
        'ref_id': op.id,
        'user_name': op.deviceId,
        'created_at': nowIso,
      });
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('sync.apply.L4217', e, stackTrace: st);
    }
  }

  /// صف العملية كما يُخزَّن محلياً: بعد فك مرفق الدردشة وحفظه على القرص
  /// نحذف حمولة base64 الضخمة من جدول operations (تبقى على السحابة/المرسل
  /// للأجهزة الأخرى) — تمنع تضخم القاعدة وتسريب الذاكرة عند قراءة العمليات.
  Map<String, Object?> _storedOpMap(
    SyncOperation op, {
    bool includeIsSynced = true,
  }) {
    final sanitizedPayload = sanitizeOperationPayload(
      op.payload,
      entityType: op.entityType,
      entityId: op.entityId,
    );
    final m = op.toMap(includeIsSynced: includeIsSynced)
      ..['synced'] = 1
      ..['payload'] = jsonEncode(sanitizedPayload);
    if (includeIsSynced) {
      m['is_synced'] = 1;
    }
    return m;
  }

  /// حذف وارد من جهاز آخر → صف مطابق في سلة المهملات المحلية حتى تعرض
  /// كل الأجهزة نفس السلة ويمكن الاسترجاع من أيٍّ منها.
  Future<void> _mirrorTrash(
    DatabaseExecutor txn,
    SyncOperation op,
    List<Map<String, Object?>> existing,
  ) async {
    final store = switch (op.entityType) {
      EntityKind.account => 'accounts',
      EntityKind.tx => 'transactions',
      EntityKind.item => 'items',
      EntityKind.voucher => 'vouchers',
      _ => null, // بقية الكيانات لا تمر عبر السلة.
    };
    if (store == null) return;
    try {
      // منع التكرار: لا ندرج إن كان لدينا صف سلة لنفس الكيان.
      final marker = '"__sync_entity":"${op.entityType.name}:${op.entityId}"';
      final dup = await txn.query('trash',
          where: 'payload LIKE ?', whereArgs: ['%$marker%'], limit: 1);
      if (dup.isNotEmpty) return;
      final snapshot = existing.isNotEmpty
          ? Map<String, Object?>.from(existing.first)
          : Map<String, Object?>.from(op.payload)
        ..remove('items');
      snapshot['__sync_entity'] = '${op.entityType.name}:${op.entityId}';
      final label = switch (op.entityType) {
        EntityKind.account => 'حساب: ${snapshot['name'] ?? op.entityId}',
        EntityKind.tx =>
          'عملية بمبلغ ${snapshot['amount'] ?? '?'} ${snapshot['currency'] ?? ''}',
        EntityKind.item => 'صنف: ${snapshot['name'] ?? op.entityId}',
        EntityKind.voucher => 'سند: ${snapshot['ref'] ?? op.entityId}',
        _ => op.entityId,
      };
      await txn.insert('trash', {
        'store': store,
        'payload': jsonEncode(store == 'transactions'
            ? {'transaction': snapshot, 'items': const []}
            : snapshot),
        'label': '$label (حُذف من جهاز آخر)',
        'created_at': DateTime.now().toIso8601String(),
      });
    } catch (e, st) {
      // السلة انعكاس مساعد — فشلها لا يفشل تطبيق العملية.
      DiagnosticLogger.instance.recordError('sync.apply.c3', e, stackTrace: st);
    }
  }

  /// استرجاع وارد → إزالة صف السلة المقابل محلياً.
  Future<void> _removeTrashMirror(DatabaseExecutor txn, SyncOperation op) async {
    try {
      final marker = '"__sync_entity":"${op.entityType.name}:${op.entityId}"';
      await txn.delete('trash', where: 'payload LIKE ?', whereArgs: ['%$marker%']);
      // السجلات المحلية القديمة (بلا وسم): طابق بالمعرف داخل الحمولة.
      final idMarker = '"id":${op.entityId}';
      final store = switch (op.entityType) {
        EntityKind.account => 'accounts',
        EntityKind.tx => 'transactions',
        EntityKind.item => 'items',
        EntityKind.voucher => 'vouchers',
        _ => null,
      };
      if (store != null) {
        await txn.delete('trash',
            where: 'store = ? AND payload LIKE ?',
            whereArgs: [store, '%$idMarker%']);
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('sync.apply.L4307', e, stackTrace: st);
    }
  }

  Future<void> _replaceInvoiceLines(
    DatabaseExecutor txn,
    SyncOperation op,
    List<Map<String, Object?>> lines,
  ) async {
    final cols = (await txn.rawQuery('PRAGMA table_info(transaction_items)'))
        .map((c) => c['name'] as String)
        .toSet();
    final txId = int.tryParse(op.entityId) ?? op.entityId;
    await txn
        .delete('transaction_items', where: 'tx_id = ?', whereArgs: [txId]);
    for (final line in lines) {
      final row = <String, Object?>{
        for (final e in line.entries)
          if (cols.contains(e.key)) e.key: e.value,
        'tx_id': txId,
        if (cols.contains('workspace_id')) 'workspace_id': op.workspaceId,
      };
      if (row.containsKey('item_id')) {
        final rawItemId = row['item_id'];
        final rawStr = rawItemId is String ? rawItemId.trim() : null;
        if (rawItemId == null ||
            (rawStr != null && rawStr.isEmpty) ||
            (rawItemId is num && rawItemId == 0) ||
            rawStr == '0') {
          row['item_id'] = null;
        }
      }
      if (cols.contains('name') && (row['name'] == null || '${row['name']}'.trim().isEmpty)) {
        row['name'] = 'صنف';
      }
      if (cols.contains('quantity') && (row['quantity'] == null || (row['quantity'] as num) <= 0)) {
        row['quantity'] = 1.0;
      }
      if (cols.contains('unit_price') && row['unit_price'] == null) {
        row['unit_price'] = 0.0;
      }
      if (cols.contains('total') && row['total'] == null) {
        final q = (row['quantity'] as num?)?.toDouble() ?? 1.0;
        final p = (row['unit_price'] as num?)?.toDouble() ?? 0.0;
        row['total'] = q * p;
      }
      if (row['id'] != null) {
        final exLine = await txn.query(
          'transaction_items',
          columns: const ['id'],
          where: 'id = ?',
          whereArgs: [row['id']],
          limit: 1,
        );
        if (exLine.isNotEmpty) {
          final upd = Map<String, Object?>.from(row)..remove('id');
          await txn.update('transaction_items', upd,
              where: 'id = ?', whereArgs: [row['id']]);
          continue;
        }
      }
      await txn.insert('transaction_items', row);
    }
  }

  Future<void> _replacePharmacyInvoiceLines(
    DatabaseExecutor txn,
    SyncOperation op,
    List<Map<String, Object?>> lines,
  ) async {
    final cols = (await txn.rawQuery('PRAGMA table_info(pharmacy_invoice_lines)'))
        .map((c) => c['name'] as String)
        .toSet();
    if (cols.isEmpty) return;
    final invId = op.entityId;
    final ws = op.workspaceId.trim().isEmpty
        ? defaultWorkspaceIdConst
        : op.workspaceId.trim();
    final nowIso = DateTime.now().toIso8601String();
    await txn.delete(
      'pharmacy_invoice_lines',
      where: 'workspace_id = ? AND invoice_id = ?',
      whereArgs: [ws, invId],
    );
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];
      final row = <String, Object?>{
        for (final e in line.entries)
          if (cols.contains(e.key)) e.key: e.value,
        'invoice_id': invId,
        if (cols.contains('workspace_id')) 'workspace_id': ws,
        if (cols.contains('updated_at')) 'updated_at': nowIso,
        if (cols.contains('deleted_at')) 'deleted_at': '',
      };
      final rawId = '${row['id'] ?? line['lineId'] ?? ''}'.trim();
      row['id'] = rawId.isNotEmpty ? rawId : '${invId}_line_$i';
      await txn.insert(
        'pharmacy_invoice_lines',
        row,
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }
  }

  Future<void> _replaceWarehouseTransferLines(
    DatabaseExecutor txn,
    SyncOperation op,
    List<Map<String, Object?>> lines,
  ) async {
    final cols =
        (await txn.rawQuery('PRAGMA table_info(warehouse_transfer_items)'))
            .map((c) => c['name'] as String)
            .toSet();
    final trId = int.tryParse(op.entityId) ?? op.entityId;
    await txn.delete('warehouse_transfer_items',
        where: 'transfer_id = ?', whereArgs: [trId]);
    for (final line in lines) {
      final row = <String, Object?>{
        for (final e in line.entries)
          if (cols.contains(e.key)) e.key: e.value,
        'transfer_id': trId,
        if (cols.contains('workspace_id')) 'workspace_id': op.workspaceId,
      };
      if (row['item_id'] is String) {
        final parsedItem = int.tryParse((row['item_id'] as String).trim());
        if (parsedItem != null && parsedItem > 0) {
          row['item_id'] = parsedItem;
        }
      }
      if (cols.contains('item_name') &&
          (row['item_name'] == null || '${row['item_name']}'.trim().isEmpty)) {
        row['item_name'] = 'صنف';
      }
      if (cols.contains('qty')) {
        final rawQty = row['qty'];
        final parsedQty = rawQty is num
            ? rawQty.toDouble()
            : double.tryParse('${rawQty ?? ''}') ?? 0.0;
        row['qty'] = (!parsedQty.isFinite || parsedQty <= 0) ? 1.0 : parsedQty;
      }
      if (cols.contains('unit_factor')) {
        final rawFactor = row['unit_factor'];
        final parsedFactor = rawFactor is num
            ? rawFactor.toDouble()
            : double.tryParse('${rawFactor ?? ''}') ?? 1.0;
        row['unit_factor'] =
            (!parsedFactor.isFinite || parsedFactor <= 0) ? 1.0 : parsedFactor;
      }
      if (row['id'] != null) {
        final exLine = await txn.query(
          'warehouse_transfer_items',
          columns: const ['id'],
          where: 'id = ?',
          whereArgs: [row['id']],
          limit: 1,
        );
        if (exLine.isNotEmpty) {
          final upd = Map<String, Object?>.from(row)..remove('id');
          await txn.update('warehouse_transfer_items', upd,
              where: 'id = ?', whereArgs: [row['id']]);
          continue;
        }
      }
      await txn.insert('warehouse_transfer_items', row);
    }
  }

  Future<void> _applyStandaloneTransferStockFallback(
    DatabaseExecutor txn,
    SyncOperation op,
    List<Map<String, Object?>> lines, {
    required String now,
  }) async {
    final fromWhId = op.payload['from_warehouse_id'] is num
        ? (op.payload['from_warehouse_id'] as num).toInt()
        : int.tryParse('${op.payload['from_warehouse_id'] ?? ''}') ?? 0;
    final toWhId = op.payload['to_warehouse_id'] is num
        ? (op.payload['to_warehouse_id'] as num).toInt()
        : int.tryParse('${op.payload['to_warehouse_id'] ?? ''}') ?? 0;
    if (fromWhId <= 0 || toWhId <= 0 || fromWhId == toWhId) return;

    final syncedItemIds = <int>{};
    final opMs = safeParseNullableDateTime(op.timestamp)?.millisecondsSinceEpoch ??
        safeParseNullableDateTime(op.deviceTime)?.millisecondsSinceEpoch ??
        0;
    if (op.deviceId.trim().isNotEmpty) {
      try {
        final stockOps = await txn.query(
          'operations',
          columns: ['timestamp', 'payload'],
          where:
              "entity_type = 'warehouseStock' AND device_id = ? AND workspace_id = ?",
          whereArgs: [op.deviceId, op.workspaceId],
          orderBy: 'timestamp DESC',
          limit: 50,
        );
        for (final so in stockOps) {
          final soMs =
              safeParseNullableDateTime(so['timestamp'])?.millisecondsSinceEpoch ??
                  0;
          if (opMs > 0 && soMs > 0 && (soMs - opMs).abs() > 15000) continue;
          final rawPayload = '${so['payload'] ?? ''}'.trim();
          if (rawPayload.isEmpty) continue;
          try {
            final decoded = jsonDecode(rawPayload);
            if (decoded is Map) {
              final pWh = decoded['warehouse_id'] is num
                  ? (decoded['warehouse_id'] as num).toInt()
                  : int.tryParse('${decoded['warehouse_id'] ?? ''}') ?? 0;
              final pItem = decoded['item_id'] is num
                  ? (decoded['item_id'] as num).toInt()
                  : int.tryParse('${decoded['item_id'] ?? ''}') ?? 0;
              if ((pWh == fromWhId || pWh == toWhId) && pItem > 0) {
                syncedItemIds.add(pItem);
              }
            }
          } catch (e, st) {
            DiagnosticLogger.instance.recordError('sync.apply.L4467', e, stackTrace: st);
          }
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('sync.apply.L4469', e, stackTrace: st);
      }
    }

    for (final line in lines) {
      final itemId = line['item_id'] is num
          ? (line['item_id'] as num).toInt()
          : int.tryParse('${line['item_id'] ?? ''}') ?? 0;
      if (itemId <= 0 || syncedItemIds.contains(itemId)) continue;
      final rawQty = line['qty'] is num
          ? (line['qty'] as num).toDouble()
          : double.tryParse('${line['qty'] ?? ''}') ?? 0.0;
      final qty = (!rawQty.isFinite || rawQty <= 0) ? 1.0 : rawQty;
      final rawFactor = line['unit_factor'] is num
          ? (line['unit_factor'] as num).toDouble()
          : double.tryParse('${line['unit_factor'] ?? ''}') ?? 1.0;
      final factor = (!rawFactor.isFinite || rawFactor <= 0) ? 1.0 : rawFactor;
      final baseQty = qty * factor;

      final itemExists = await txn.query(
        'items',
        columns: ['id'],
        where: 'id = ?',
        whereArgs: [itemId],
        limit: 1,
      );
      if (itemExists.isEmpty) continue;

      Future<void> adjustWh(int whId, double delta) async {
        final curRows = await txn.query(
          'warehouse_stocks',
          where: 'workspace_id = ? AND warehouse_id = ? AND item_id = ?',
          whereArgs: [op.workspaceId, whId, itemId],
          limit: 1,
        );
        if (curRows.isEmpty) {
          await txn.insert(
            'warehouse_stocks',
            {
              'id': newGlobalId(),
              'workspace_id': op.workspaceId,
              'warehouse_id': whId,
              'item_id': itemId,
              'quantity': delta,
              'min_quantity': 0.0,
              'updated_at': now,
            },
          );
        } else {
          final curQty =
              (curRows.first['quantity'] as num?)?.toDouble() ?? 0.0;
          await StockWriteGateway.writeWarehouseStockQuantityInTxn(
            txn,
            rowId: curRows.first['id']!,
            quantity: curQty + delta,
            updatedAt: now,
          );
        }
      }

      await adjustWh(fromWhId, -baseQty);
      await adjustWh(toWhId, baseQty);
      await _recalculateItemQtyFromWarehouses(txn, itemId, now: now);
    }
  }

  Future<void> _restoreCashboxMovesForRemoteTx(
    DatabaseExecutor txn,
    SyncOperation op, {
    required String now,
  }) async {
    try {
      final txId = int.tryParse(op.entityId) ?? op.entityId;
      final activeExisting = await txn.query(
        'cashbox_moves',
        columns: const <String>['id'],
        where: "tx_id = ? AND COALESCE(deleted_at,'') = ''",
        whereArgs: [txId],
        limit: 1,
      );
      if (activeExisting.isNotEmpty) return;

      final deletedMoves = await txn.query(
        'cashbox_moves',
        where: "tx_id = ? AND COALESCE(deleted_at,'') != ''",
        whereArgs: [txId],
      );
      if (deletedMoves.isEmpty) return;

      final restoreMs = op.serverTimeMs > 0
          ? op.serverTimeMs
          : (safeParseNullableDateTime(op.timestamp)?.millisecondsSinceEpoch ??
              safeParseNullableDateTime(op.deviceTime)
                  ?.millisecondsSinceEpoch ??
              0);

      for (final m in deletedMoves) {
        final mid = m['id'];
        if (mid == null) continue;
        // تجنب إحياء حركة صدرت بحقها عملية حذف مستقلة أحدث من استعادة الفاتورة
        if (restoreMs > 0) {
          final hasWs = op.workspaceId.trim().isNotEmpty;
          final latestMoveOps = await txn.query(
            'operations',
            columns: const <String>['op_type', 'server_time', 'timestamp'],
            where: hasWs
                ? "workspace_id = ? AND entity_type = 'cashboxMove' AND entity_id = ?"
                : "entity_type = 'cashboxMove' AND entity_id = ?",
            whereArgs: hasWs ? [op.workspaceId.trim(), '$mid'] : ['$mid'],
            orderBy:
                "CASE WHEN TRIM(COALESCE(server_time,'')) != '' THEN 0 ELSE 1 END, CAST(COALESCE(NULLIF(server_time,''), '0') AS INTEGER) DESC, server_time DESC, timestamp DESC",
            limit: 1,
          );
          if (latestMoveOps.isNotEmpty) {
            final latestOpType =
                '${latestMoveOps.first['op_type'] ?? ''}'.trim();
            if (latestOpType == 'delete_' || latestOpType == 'delete') {
              final srvRaw =
                  '${latestMoveOps.first['server_time'] ?? ''}'.trim();
              final delMs = int.tryParse(srvRaw) ??
                  safeParseNullableDateTime(srvRaw)?.millisecondsSinceEpoch ??
                  safeParseNullableDateTime(latestMoveOps.first['timestamp'])
                      ?.millisecondsSinceEpoch ??
                  0;
              if (delMs > restoreMs + 5000) continue;
            }
          }
        }
        await txn.update(
          'cashbox_moves',
          {
            'deleted_at': '',
            'deleted_by': null,
            'restore_op_id': op.id,
            'updated_at': now,
          },
          where: 'id = ?',
          whereArgs: [mid],
        );
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('sync.apply.L4608', e, stackTrace: st);
    }
  }

  /// [POS-C1] تطبيق فرق الكمية (Delta) أو التعديل على مخزن محدد وإعادة حساب إجمالي الصنف من كل المخازن.
  Future<bool> _applyWarehouseDeltaInTxn(
    DatabaseExecutor txn, {
    required String workspaceId,
    required int warehouseId,
    required Object rawItemId,
    required double delta,
    required bool setExact,
    required String now,
    SyncOperation? op,
    bool fallbackItemUpdate = false,
  }) async {
    final itemId =
        rawItemId is int ? rawItemId : (int.tryParse('$rawItemId') ?? 0);
    if (warehouseId <= 0 || itemId <= 0) return false;
    final ws = workspaceId.trim().isEmpty ? 'default' : workspaceId.trim();

    // التحقق من وجود المخزن النشط
    final targetWhRows = await txn.query(
      'warehouses',
      columns: const <String>['id', 'name'],
      where: "id = ? AND COALESCE(TRIM(deleted_at), '') = ''",
      whereArgs: [warehouseId],
      limit: 1,
    );
    if (targetWhRows.isEmpty) return false;

    final anyRows = await txn.rawQuery(
      '''
      SELECT ws.id
      FROM warehouse_stocks ws
      INNER JOIN warehouses w ON w.id = ws.warehouse_id
      WHERE ws.workspace_id = ?
        AND w.workspace_id = ?
        AND ws.item_id = ?
        AND COALESCE(TRIM(w.deleted_at), '') = ''
      LIMIT 1
      ''',
      [ws, ws, itemId],
    );
    final itemRows = await txn.query(
      'items',
      columns: const <String>['quantity', 'min_quantity', 'name'],
      where: 'id = ?',
      whereArgs: [itemId],
      limit: 1,
    );
    final itemName =
        itemRows.isNotEmpty ? '${itemRows.first['name'] ?? ''}'.trim() : '';

    if (anyRows.isEmpty && itemRows.isNotEmpty && !setExact) {
      final curTotal = ((itemRows.first['quantity'] as num?) ?? 0).toDouble();
      final curMin = ((itemRows.first['min_quantity'] as num?) ?? 0).toDouble();
      final mainWhRows = await txn.query(
        'warehouses',
        columns: const <String>['id'],
        where: "workspace_id = ? AND COALESCE(TRIM(deleted_at), '') = ''",
        whereArgs: [ws],
        orderBy: 'is_default DESC, id ASC',
        limit: 1,
      );
      final mainWhId = mainWhRows.isNotEmpty
          ? (mainWhRows.first['id'] as num?)?.toInt()
          : warehouseId;
      if (mainWhId != null && mainWhId > 0) {
        await txn.insert(
          'warehouse_stocks',
          {
            'id': newGlobalId(),
            'workspace_id': ws,
            'warehouse_id': mainWhId,
            'item_id': itemId,
            'quantity': curTotal,
            'min_quantity': curMin,
            'updated_at': now,
          },
          conflictAlgorithm: ConflictAlgorithm.ignore,
        );
      }
    }

    final wsRows = await txn.query(
      'warehouse_stocks',
      columns: const <String>['id', 'quantity'],
      where: 'workspace_id = ? AND warehouse_id = ? AND item_id = ?',
      whereArgs: [ws, warehouseId, itemId],
      limit: 1,
    );
    final curWhQty = wsRows.isNotEmpty
        ? StockLedgerMath.roundQty(
            (wsRows.first['quantity'] as num?)?.toDouble() ?? 0.0)
        : 0.0;
    final nextWhQty =
        StockLedgerMath.roundQty(setExact ? delta : (curWhQty + delta));
    if (wsRows.isNotEmpty) {
      await StockWriteGateway.writeWarehouseStockQuantityInTxn(
        txn,
        rowId: wsRows.first['id']!,
        quantity: nextWhQty,
        updatedAt: now,
      );
    } else {
      await txn.insert(
        'warehouse_stocks',
        {
          'id': newGlobalId(),
          'workspace_id': ws,
          'warehouse_id': warehouseId,
          'item_id': itemId,
          'quantity': nextWhQty,
          'min_quantity': 0.0,
          'updated_at': now,
        },
      );
    }

    await _recalculateItemQtyFromWarehouses(txn, itemId, now: now);

    if (op != null && !setExact && delta < 0) {
      final sumRows = await txn.rawQuery(
        '''
        SELECT COALESCE(SUM(ws.quantity), 0) AS total_qty
        FROM warehouse_stocks ws
        INNER JOIN warehouses w ON w.id = ws.warehouse_id
        WHERE ws.item_id = ? AND COALESCE(TRIM(w.deleted_at), '') = ''
        ''',
        [itemId],
      );
      final totalQty =
          (sumRows.firstOrNull?['total_qty'] as num?)?.toDouble() ?? nextWhQty;
      await _notifyOfflineNegativeStockIfNeeded(
        txn,
        op: op,
        itemId: itemId,
        itemName: itemName,
        newTotalQty: totalQty,
        newWhQty: nextWhQty,
        warehouseName: '${targetWhRows.first['name'] ?? ''}'.trim(),
        now: now,
      );
    }
    return true;
  }

  /// [POS-H1] تنبيه تعارض المخزون أوفلاين عند خصم حركة واردة تجعل الرصيد سالباً مع تعطيل البيع بالسالب.
  Future<void> _notifyOfflineNegativeStockIfNeeded(
    DatabaseExecutor txn, {
    required SyncOperation op,
    required Object itemId,
    required String itemName,
    required double newTotalQty,
    double? newWhQty,
    String warehouseName = '',
    required String now,
  }) async {
    try {
      if (op.payload['__from_resync'] == 1 ||
          op.payload['__from_backup_restore'] == 1) {
        return;
      }
      final negWh = newWhQty != null && newWhQty < -0.0001;
      final negTot = newTotalQty < -0.0001;
      if (!negWh && !negTot) return;

      final stRows = await txn.query(
        'settings',
        columns: const <String>['key', 'value'],
        where:
            "key IN ('allowNegativeStock', 'suppressNegativeAlert', 'templateId')",
      );
      final map = {
        for (final r in stRows)
          '${r['key'] ?? ''}': '${r['value'] ?? ''}'.trim(),
      };
      if (ActivityTemplateRegistry.suppressNegativeAlertFromSettingsMap(map)) {
        return;
      }
      final label = itemName.trim().isNotEmpty ? itemName.trim() : '#$itemId';
      final whSuffix = warehouseName.isNotEmpty ? ' (مخزن: $warehouseName)' : '';
      final qtyStr = negWh
          ? Fmt.qty(newWhQty)
          : Fmt.qty(newTotalQty);
      final ws =
          op.workspaceId.trim().isEmpty ? 'default' : op.workspaceId.trim();
      await txn.insert('notifications', {
        'workspace_id': ws,
        'title': 'تضارب مخزون أوفلاين — عجز في الصنف «$label»',
        'body':
            'تم تطبيق حركة مخزون واردة من جهاز آخر أوفلاين وأصبح الرصيد ($qtyStr)$whSuffix رغم إيقاف البيع بالسالب. يُرجى مراجعة الجرد.',
        'kind': 'warning',
        'seen': 0,
        'entity_type': 'item_stock_conflict',
        'entity_id': '$itemId',
        'created_at': now,
      });
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('sync.apply.L4800', e, stackTrace: st);
    }
  }

  /// [FIN-C3] تنبيه تعارض السيولة أوفلاين عند سحب نقدي من جهاز آخر يجعل رصيد الصندوق سالباً.
  Future<void> _notifyOfflineCashboxDeficitIfNeeded(
    DatabaseExecutor txn, {
    required SyncOperation op,
    required Object? cashboxId,
    required String now,
  }) async {
    try {
      if (cashboxId == null ||
          op.payload['__from_resync'] == 1 ||
          op.payload['__from_backup_restore'] == 1) {
        return;
      }
      final cbId =
          cashboxId is int ? cashboxId : (int.tryParse('$cashboxId') ?? 0);
      if (cbId <= 0) return;

      final allowNegRows = await txn.query(
        'settings',
        columns: const <String>['value'],
        where: "key = 'cashbox.allowNegative'",
        limit: 1,
      );
      if (allowNegRows.isNotEmpty &&
          '${allowNegRows.first['value'] ?? ''}'.trim() == '1') {
        return;
      }
      final ws =
          op.workspaceId.trim().isEmpty ? 'default' : op.workspaceId.trim();
      final cbRows = await txn.query(
        'cashboxes',
        columns: const <String>['name', 'currency', 'opening_balance'],
        where: "id = ? AND COALESCE(deleted_at,'') = ''",
        whereArgs: [cbId],
        limit: 1,
      );
      if (cbRows.isEmpty) return;
      final cbName = '${cbRows.first['name'] ?? '#$cbId'}'.trim();
      final cbCur = '${cbRows.first['currency'] ?? 'YER'}'.trim();
      final openBal =
          ((cbRows.first['opening_balance'] as num?) ?? 0.0).toDouble();
      final agg = await txn.rawQuery(
        '''
        SELECT COALESCE(SUM(CASE WHEN direction = 'in' THEN amount ELSE -amount END), 0) AS net_delta
        FROM cashbox_moves
        WHERE cashbox_id = ?
          AND COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ?
          AND COALESCE(deleted_at, '') = ''
        ''',
        [cbId, ws, ws],
      );
      final netDelta =
          ((agg.firstOrNull?['net_delta'] as num?) ?? 0.0).toDouble();
      final bal = openBal + netDelta;
      if (bal >= -0.0001) return;

      await txn.insert('notifications', {
        'workspace_id': ws,
        'title': 'تضارب سيولة أوفلاين — عجز في صندوق «$cbName»',
        'body':
            'أصبح رصيد الصندوق سالباً (${Fmt.money(bal, 2)} $cbCur) بعد مزامنة حركة مالية أوفلاين من جهاز آخر رغم حظر السحب بالسالب.',
        'kind': 'warning',
        'seen': 0,
        'entity_type': 'cashbox_conflict',
        'entity_id': '$cbId',
        'created_at': now,
      });
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('sync.apply.L4868', e, stackTrace: st);
    }
  }

  Future<void> _recalculateItemQtyFromWarehouses(
    DatabaseExecutor txn,
    Object? rawItemId, {
    required String now,
  }) async {
    final itemId = rawItemId is int
        ? rawItemId
        : int.tryParse('${rawItemId ?? ''}') ?? 0;
    if (itemId <= 0) return;
    try {
      final itemWsRows = await txn.query(
        'items',
        columns: const ['workspace_id'],
        where: 'id = ?',
        whereArgs: [itemId],
        limit: 1,
      );
      final rawWs = itemWsRows.isNotEmpty
          ? '${itemWsRows.first['workspace_id'] ?? ''}'.trim()
          : '';
      final rows = rawWs.isNotEmpty
          ? await txn.rawQuery(
              '''
              SELECT ws.id, ws.warehouse_id, ws.quantity, ws.updated_at,
                     COALESCE(w.is_default, 0) AS is_default
              FROM warehouse_stocks ws
              INNER JOIN warehouses w ON w.id = ws.warehouse_id
              WHERE ws.item_id = ?
                AND ws.workspace_id = ?
                AND w.workspace_id = ?
                AND COALESCE(TRIM(w.deleted_at), '') = ''
              ''',
              [itemId, rawWs, rawWs],
            )
          : await txn.rawQuery(
              '''
              SELECT ws.id, ws.warehouse_id, ws.quantity, ws.updated_at,
                     COALESCE(w.is_default, 0) AS is_default
              FROM warehouse_stocks ws
              INNER JOIN warehouses w ON w.id = ws.warehouse_id
              WHERE ws.item_id = ?
                AND ws.workspace_id = w.workspace_id
                AND COALESCE(TRIM(w.deleted_at), '') = ''
              ''',
              [itemId],
            );
      if (rows.isEmpty) return;
      final dedup = WarehouseStockDedupResult.deduplicate(rows);
      if (dedup.rows.isEmpty) return;
      var sum = 0.0;
      for (final r in dedup.rows) {
        sum = StockLedgerMath.roundQty(
          sum + ((r['quantity'] as num?)?.toDouble() ?? 0.0),
        );
      }
      final totalQty = StockLedgerMath.roundQty(sum);
      await StockWriteGateway.writeItemQuantityInTxn(
        txn,
        itemId: itemId,
        quantity: totalQty,
        updatedAt: now,
      );
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('sync.apply.L4902', e, stackTrace: st);
    }
  }

  Future<void> _updateRemoteStockMoveWacInTxn(
    DatabaseExecutor txn, {
    required String workspaceId,
    required Object itemId,
    required String kindStr,
    required double qty,
    required double unitPrice,
    required double unitCost,
    int? moveId,
    required String now,
  }) async {
    final itemIdInt =
        itemId is int ? itemId : int.tryParse('$itemId') ?? 0;
    if (itemIdInt <= 0) return;
    try {
      final ws = workspaceId.trim().isEmpty ? 'default' : workspaceId.trim();
      final itemRows = await txn.query(
        'items',
        columns: const ['currency', 'buy_price', 'quantity'],
        where: 'id = ?',
        whereArgs: [itemIdInt],
        limit: 1,
      );
      if (itemRows.isEmpty) return;
      final itemCur = '${itemRows.first['currency'] ?? 'YER'}'.trim().toUpperCase();
      final itemBuy = ((itemRows.first['buy_price'] as num?) ?? 0.0).toDouble();
      final itemQty = ((itemRows.first['quantity'] as num?) ?? 0.0).toDouble();
      var dec = 2;
      try {
        final cRows = await txn.query(
          'currencies',
          columns: const ['decimal'],
          where: 'UPPER(code) = ?',
          whereArgs: [itemCur],
          limit: 1,
        );
        final d = (cRows.firstOrNull?['decimal'] as num?)?.toInt();
        if (d != null && d >= 0 && d <= 6) dec = d;
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('sync.apply.L4943', e, stackTrace: st);
      }

      final cur = await StockLedgerStore.loadItemValuation(
        txn,
        workspaceId: ws,
        itemId: itemIdInt,
        fallbackBuyPrice: itemBuy,
        fallbackQty: itemQty,
        currencyDecimals: dec,
      );
      final k = StockKind.fromCode(kindStr);
      final effCost = unitCost > 0
          ? unitCost
          : (unitPrice > 0 ? unitPrice : itemBuy);
      final WacState next;
      switch (k) {
        case StockKind.opening:
          next = cur.applyOpening(
            qty: qty,
            unitCost: effCost,
            currencyDecimals: dec,
          );
          break;
        case StockKind.purchase:
          if ((unitCost > 0 ? unitCost : unitPrice) > 0) {
            next = cur.applyPurchase(
              qty: qty,
              unitCost: unitCost > 0 ? unitCost : unitPrice,
              currencyDecimals: dec,
            );
          } else {
            next = cur.applySaleReturn(qty: qty);
          }
          break;
        case StockKind.purchaseReturn:
          next = cur.applyPurchaseReturn(
            qty: qty,
            unitCost: effCost,
            currencyDecimals: dec,
          );
          break;
        case StockKind.sale:
          next = cur.applySale(qty: qty);
          break;
        case StockKind.ret:
          next = cur.applySaleReturn(qty: qty);
          break;
        case StockKind.adjust:
          next = cur.applyAdjust(newTotalQty: itemQty);
          break;
        case StockKind.reversal:
          await _recomputeRemoteItemWacInTxn(
            txn,
            workspaceId: ws,
            itemId: itemIdInt,
            now: now,
          );
          return;
      }
      await StockLedgerStore.saveItemValuation(
        txn,
        workspaceId: ws,
        itemId: itemIdInt,
        currency: itemCur,
        state: next,
        lastMoveId: moveId,
        nowIso: now,
      );
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('sync.apply.L5011', e, stackTrace: st);
    }
  }

  Future<void> _recomputeRemoteItemWacInTxn(
    DatabaseExecutor txn, {
    required String workspaceId,
    required Object itemId,
    required String now,
  }) async {
    final itemIdInt =
        itemId is int ? itemId : int.tryParse('$itemId') ?? 0;
    if (itemIdInt <= 0) return;
    try {
      final ws = workspaceId.trim().isEmpty ? 'default' : workspaceId.trim();
      final itemRows = await txn.query(
        'items',
        columns: const ['currency', 'buy_price'],
        where: 'id = ?',
        whereArgs: [itemIdInt],
        limit: 1,
      );
      if (itemRows.isEmpty) return;
      final itemCur = '${itemRows.first['currency'] ?? 'YER'}'.trim().toUpperCase();
      final fallbackBuy = ((itemRows.first['buy_price'] as num?) ?? 0.0).toDouble();
      var dec = 2;
      try {
        final cRows = await txn.query(
          'currencies',
          columns: const ['decimal'],
          where: 'UPPER(code) = ?',
          whereArgs: [itemCur],
          limit: 1,
        );
        final d = (cRows.firstOrNull?['decimal'] as num?)?.toInt();
        if (d != null && d >= 0 && d <= 6) dec = d;
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('sync.apply.L5046', e, stackTrace: st);
      }

      final moveRows = await txn.query(
        'stock_moves',
        columns: const [
          'id',
          'item_id',
          'warehouse_id',
          'kind',
          'quantity',
          'unit_price',
          'unit_cost',
          'reverses_move_id',
          'notes',
          'date',
          'created_at',
          'deleted_at',
        ],
        where: 'item_id = ?',
        whereArgs: [itemIdInt],
        orderBy: 'date ASC, created_at ASC, id ASC',
      );
      final records = moveRows.map(StockLedgerMoveRecord.fromMap).toList();
      final recomputed = WacState.recomputeFromMoves(
        records,
        fallbackWac: fallbackBuy,
        currencyDecimals: dec,
      );
      await StockLedgerStore.saveItemValuation(
        txn,
        workspaceId: ws,
        itemId: itemIdInt,
        currency: itemCur,
        state: recomputed,
        nowIso: now,
      );
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('sync.apply.L5082', e, stackTrace: st);
    }
  }

  String _tableFor(EntityKind kind) => SyncEntityRegistry.tableFor(kind);

  /// (PR-2) مصالحة ومطابقة كميات المخزون بعد الجلب الكامل أو الاستعادة بعد
  /// إعادة التثبيت: يعيد احتساب رصيد كل صنف من سجله التاريخي الكامل —
  /// الكمية الافتتاحية عند الإنشاء، وحركات المخزون (شراء/تسوية/إرجاع)،
  /// وصافي المبيعات ناقص المرتجعات من سطور الفواتير غير المحذوفة وغير
  /// الملغاة — لضمان ألا يبقى صنف عالقاً على كميته الابتدائية القديمة
  /// لأن مبيعاتٍ سابقة لم تحدّث حقل الكمية في السحابة.
  ///
  /// المنطق (مقاوم للازدواج):
  /// - مع حركات مخزون: الرصيد = طيّ الحركات من الافتتاحية (التسوية قيمة
  ///   مطلقة)، مطروحاً منه ما نقص من سطور فواتير لم تغطّها حركات
  ///   (بيانات قديمة) ومضافاً إليه ما زاد من مرتجعات كذلك.
  /// - بلا حركات إطلاقاً: صيغة المالك الحرفية — الافتتاحية − المبيعات
  ///   + المرتجعات. وهي آمنة دوماً لأن أي تعديل كمي شرعي (بيع/شراء/
  ///   تسوية/تعديل يدوي) يترك حركة، فغياب الحركات يعني أن الكمية لم
  ///   تتغير يداً منذ الإنشاء.
  /// - [onChanged] يُستدعى لكل صنف يُصحَّح (للرفع السحابي من الزر اليدوي).
  /// اختيار أحدث عملية محلية فعلياً بالاعتماد على وقت الخادم (server_time)
  /// والتسلسل المنطقي (version) بدل الاعتماد الأعمى على ساعة الجوال أو الترتيب النصي.
  static SyncOperation? _selectLatestOperation(
    List<Map<String, Object?>> rows,
  ) {
    if (rows.isEmpty) return null;
    var best = SyncOperation.fromMap(rows.first);
    for (var i = 1; i < rows.length; i++) {
      final cand = SyncOperation.fromMap(rows[i]);
      final cSrv = cand.serverTimeMs;
      final bSrv = best.serverTimeMs;
      bool candWins;
      if (cSrv > 0 && bSrv > 0) {
        if (cSrv != bSrv) {
          candWins = cSrv > bSrv;
        } else if (cand.version != best.version) {
          candWins = cand.version > best.version;
        } else {
          candWins = cand.deviceId.compareTo(best.deviceId) <= 0;
        }
      } else if (cand.deviceId.isNotEmpty &&
          cand.deviceId == best.deviceId &&
          cand.version != best.version) {
        candWins = cand.version > best.version;
      } else {
        final cMs = cSrv > 0
            ? cSrv
            : (DateTime.tryParse(cand.timestamp)?.millisecondsSinceEpoch ??
                DateTime.tryParse(cand.deviceTime)?.millisecondsSinceEpoch ??
                0);
        final bMs = bSrv > 0
            ? bSrv
            : (DateTime.tryParse(best.timestamp)?.millisecondsSinceEpoch ??
                DateTime.tryParse(best.deviceTime)?.millisecondsSinceEpoch ??
                0);
        if (cMs != bMs) {
          candWins = cMs > bMs;
        } else {
          candWins = cand.version > best.version;
        }
      }
      if (candWins) best = cand;
    }
    return best;
  }

  /// (المرحلة 1 — معاينة فقط بلا أي كتابة) إرجاع جدول الفروقات المقترحة لأرصدة
  /// المخزون (`الاسم | الحالي | المقترح | الفرق | السبب`) دون أي تعديل على SQLite.
  static Future<List<InventoryReconcilePreviewItem>>
      previewInventoryReconciliation(DatabaseExecutor db) {
    return _computeInventoryReconciliation(db, applyWrites: false);
  }

  /// إعادة مطابقة أرصدة المخزون من السجل التاريخي:
  /// - عند [automatic] = true و[managerApproved] = false، يُفعَّل قاطع الدائرة
  ///   (StockCircuitBreaker) تلقائياً ويُمنع أي تعديل جماعي أو تحويل من موجب إلى
  ///   صفر/سالب بدون موافقة صريحة من المدير.
  /// - [onChanged] يُستدعى لكل صنف يُصحَّح (للرفع السحابي من الزر اليدوي للمالك).
  static Future<int> reconcileInventoryQuantities(
    DatabaseExecutor db, {
    void Function(int itemId, double prevQty, double newQty)? onChanged,
    bool automatic = false,
    bool managerApproved = false,
    int maxAutoItems = StockCircuitBreaker.defaultMaxAutoItems,
    Set<int>? allowedItemIds,
  }) async {
    if (allowedItemIds != null && allowedItemIds.isEmpty) {
      return 0;
    }
    if (automatic && !managerApproved) {
      final preview = await _computeInventoryReconciliation(
        db,
        applyWrites: false,
        allowedItemIds: allowedItemIds,
      );
      if (preview.isEmpty) return 0;
      final verdict = StockCircuitBreaker.evaluate(
        preview,
        managerApproved: false,
        maxAutoItems: maxAutoItems,
      );
      if (!verdict.allowed) {
        debugPrint(verdict.blockReason ??
            'StockCircuitBreaker blocked automatic inventory reconciliation');
        return 0;
      }
    }
    final changes = await _computeInventoryReconciliation(
      db,
      applyWrites: true,
      onChanged: onChanged,
      allowedItemIds: allowedItemIds,
    );
    return changes.length;
  }

  static Future<List<Map<String, Object?>>> _queryItemStockMovesForReconcile(
    DatabaseExecutor db, {
    required int itemId,
    required String workspaceId,
  }) async {
    try {
      return await db.query(
        'stock_moves',
        columns: const [
          'id',
          'item_id',
          'warehouse_id',
          'kind',
          'quantity',
          'unit_price',
          'unit_cost',
          'reverses_move_id',
          'move_uid',
          'notes',
          'date',
          'created_at',
          'deleted_at',
        ],
        where:
            "item_id = ? AND (workspace_id = ? OR workspace_id IS NULL OR workspace_id = '') AND (deleted_at IS NULL OR deleted_at = '')",
        whereArgs: [itemId, workspaceId],
        orderBy: 'date ASC, created_at ASC, id ASC',
      );
    } on DatabaseException catch (e) {
      final s = '$e';
      if (s.contains('move_uid') || s.contains('workspace_id')) {
        return db.query(
          'stock_moves',
          columns: const [
            'id',
            'item_id',
            'warehouse_id',
            'kind',
            'quantity',
            'unit_price',
            'unit_cost',
            'reverses_move_id',
            'notes',
            'date',
            'created_at',
            'deleted_at',
          ],
          where: "item_id = ? AND (deleted_at IS NULL OR deleted_at = '')",
          whereArgs: [itemId],
          orderBy: 'date ASC, created_at ASC, id ASC',
        );
      }
      rethrow;
    }
  }

  static Future<List<InventoryReconcilePreviewItem>>
      _computeInventoryReconciliation(
    DatabaseExecutor db, {
    required bool applyWrites,
    void Function(int itemId, double prevQty, double newQty)? onChanged,
    Set<int>? allowedItemIds,
  }) async {
    final results = <InventoryReconcilePreviewItem>[];
    if (allowedItemIds != null && allowedItemIds.isEmpty) {
      return results;
    }
    try {
      int parseSyncMs(Object? v) {
        if (v is int && v > 0) return v;
        if (v is num && v > 0) return v.toInt();
        if (v is String) {
          final s = v.trim();
          if (s.isEmpty) return 0;
          final asInt = int.tryParse(s);
          if (asInt != null && asInt > 0) return asInt;
          final dt = safeParseNullableDateTime(s);
          if (dt != null && dt.millisecondsSinceEpoch > 0) {
            return dt.millisecondsSinceEpoch;
          }
        }
        return 0;
      }

      final barrierByWs = <String, int>{};
      try {
        final metaRows = await db.query(
          'sync_meta',
          columns: ['key', 'value'],
          where:
              "key LIKE 'atomic_sync_barrier:%' OR key LIKE 'snapshotThroughTs:%'",
        );
        for (final mr in metaRows) {
          final k = '${mr['key'] ?? ''}'.trim();
          final colon = k.indexOf(':');
          if (colon <= 0 || colon >= k.length - 1) continue;
          final wsKey = k.substring(colon + 1).trim();
          final ms = parseSyncMs(mr['value']);
          if (wsKey.isNotEmpty && ms > (barrierByWs[wsKey] ?? 0)) {
            barrierByWs[wsKey] = ms;
          }
        }
      } catch (e) {
        DiagnosticLogger.instance.recordError('apply_remote.reconcile.barrier_meta', e);
      }

      final itemRows = await db.query(
        'items',
        columns: ['id', 'name', 'unit', 'workspace_id', 'quantity', 'updated_at'],
        where:
            "(is_deleted = 0 OR is_deleted IS NULL) AND (deleted_at IS NULL OR deleted_at = '')",
      );
      if (itemRows.isEmpty) return results;

      final now = DateTime.now().toIso8601String();
      for (final itemRow in itemRows) {
        final itemId = itemRow['id'] as int?;
        if (itemId == null) continue;
        if (allowedItemIds != null && !allowedItemIds.contains(itemId)) {
          continue;
        }
        final itemName = '${itemRow['name'] ?? 'صنف #$itemId'}'.trim();
        final itemUnit = '${itemRow['unit'] ?? ''}'.trim();
        final currentQty = (itemRow['quantity'] as num?)?.toDouble() ?? 0.0;
        final itemWs = '${itemRow['workspace_id'] ?? 'default'}'.trim();
        final barrierMs = barrierByWs[itemWs] ??
            barrierByWs['default'] ??
            (barrierByWs.length == 1 ? barrierByWs.values.first : 0);

        // 1. سجل عمليات الصنف: الكمية الافتتاحية الصريحة عند الإنشاء وآخر كمية صريحة معدّلة
        // (باستثناء عمليات ما قبل اللقطة is_pre_snapshot = 1، وبلا استنتاج وهمي من __stock_move_delta).
        double? initialCreateQty;
        double? latestExplicitQty;
        try {
          List<Map<String, Object?>> itemOps;
          try {
            itemOps = await db.query(
              'operations',
              columns: ['op_type', 'payload', 'version'],
              where:
                  "entity_type = 'item' AND entity_id = ? AND COALESCE(is_pre_snapshot, 0) = 0",
              whereArgs: ['$itemId'],
              orderBy: 'version ASC, timestamp ASC',
            );
          } on DatabaseException catch (e) {
            if ('$e'.contains('is_pre_snapshot')) {
              itemOps = await db.query(
                'operations',
                columns: ['op_type', 'payload', 'version'],
                where: "entity_type = 'item' AND entity_id = ?",
                whereArgs: ['$itemId'],
                orderBy: 'version ASC, timestamp ASC',
              );
            } else {
              rethrow;
            }
          }
          for (final opRow in itemOps) {
            final opType = '${opRow['op_type'] ?? ''}';
            final rawPayload = '${opRow['payload'] ?? ''}';
            if (rawPayload.isEmpty) continue;
            final decoded = jsonDecode(rawPayload);
            if (decoded is Map && decoded['quantity'] != null) {
              final q = (decoded['quantity'] as num?)?.toDouble();
              if (q != null) {
                final isCompanionMoveOp =
                    decoded['__from_stock_move'] != null ||
                        decoded['__from_stock_move_delete'] != null;
                if (opType == 'create' && initialCreateQty == null) {
                  initialCreateQty = q;
                }
                final isExplicitQtyEdit = opType == 'create' ||
                    decoded['__qty_changed'] == 1 ||
                    decoded['__qty_changed'] == true ||
                    decoded['__reconciled'] == true;
                if (!isCompanionMoveOp && isExplicitQtyEdit) {
                  latestExplicitQty = q;
                }
              }
            }
          }
        } catch (e) {
          DiagnosticLogger.instance.recordError('apply_remote.reconcile.item_ops', e);
        }

        // [R3-C07] إذا كان الصنف موزعاً على صفوف warehouse_stocks نشطة،
        // نطوي دفتر الأستاذ لكل زوج (item_id, warehouse_id) عبر StockLedgerFoldResult.foldPair
        // مع دعم قيود opening و reversal ودقة التقريب الصارمة.
        final effectiveItemWs = itemWs.isEmpty ? 'default' : itemWs;
        var handledMultiWh = false;
        var duplicateWhSkippedNote = false;
        var droppedDefaultWhIds = const <int>{};
        var whStockRows = const <Map<String, Object?>>[];
        try {
          final rawWhStockRows = await db.rawQuery('''
            SELECT ws.id, ws.warehouse_id, ws.quantity, ws.updated_at,
                   COALESCE(w.is_default, 0) AS is_default
            FROM warehouse_stocks ws
            INNER JOIN warehouses w ON w.id = ws.warehouse_id
            WHERE ws.item_id = ?
              AND ws.workspace_id = ?
              AND w.workspace_id = ?
              AND COALESCE(TRIM(w.deleted_at), '') = ''
          ''', [itemId, effectiveItemWs, effectiveItemWs]);
          final whDedup = WarehouseStockDedupResult.deduplicate(rawWhStockRows);
          duplicateWhSkippedNote = whDedup.hadDuplicates;
          droppedDefaultWhIds = whDedup.droppedWarehouseIds;
          whStockRows = whDedup.rows;
          if (whStockRows.length > 1) {
            final whMovesRaw = await _queryItemStockMovesForReconcile(
              db,
              itemId: itemId,
              workspaceId: effectiveItemWs,
            );
            final allWhRecords =
                whMovesRaw.map(StockLedgerMoveRecord.fromMap).toList();
            var whSum = 0.0;
            var whAdjusted = false;
            var skippedOpeningsInWh = 0;
            for (final wr in whStockRows) {
              final whRowId = wr['id'];
              final whId = (wr['warehouse_id'] as num?)?.toInt();
              final curWhQty = StockLedgerMath.roundQty(
                  (wr['quantity'] as num?)?.toDouble() ?? 0.0);
              var nextWhQty = curWhQty;
              if (whId != null) {
                final pairMoves = allWhRecords
                    .where((m) => m.warehouseId == whId)
                    .toList();
                final fold = StockLedgerFoldResult.foldPair(
                  pairMoves,
                  ignoreAtOrBeforeMs:
                      (barrierMs > 0 && initialCreateQty == null)
                          ? barrierMs
                          : 0,
                );
                skippedOpeningsInWh += fold.duplicateOpeningsSkipped;
                if (fold.hasAdjust &&
                    (curWhQty - fold.balanceQty).abs() > 0.0001) {
                  nextWhQty = StockLedgerMath.roundQty(fold.balanceQty);
                  whAdjusted = true;
                  if (applyWrites && whRowId != null) {
                    await StockWriteGateway.writeWarehouseStockQuantityInTxn(
                      db,
                      rowId: whRowId,
                      quantity: nextWhQty,
                      updatedAt: now,
                    );
                  }
                }
              }
              whSum = StockLedgerMath.roundQty(whSum + nextWhQty);
            }
            if ((currentQty - whSum).abs() > 0.0001) {
              if (applyWrites) {
                await StockWriteGateway.writeItemQuantityInTxn(
                  db,
                  itemId: itemId,
                  quantity: whSum,
                  updatedAt: now,
                );
                final curWac = await StockLedgerStore.loadItemValuation(
                  db,
                  workspaceId: effectiveItemWs,
                  itemId: itemId,
                  fallbackBuyPrice: 0.0,
                  fallbackQty: whSum,
                );
                await StockLedgerStore.saveItemValuation(
                  db,
                  workspaceId: effectiveItemWs,
                  itemId: itemId,
                  currency: 'YER',
                  state: curWac.applyAdjust(newTotalQty: whSum),
                  nowIso: now,
                );
                onChanged?.call(itemId, currentQty, whSum);
              }
              final baseReason = whAdjusted
                  ? 'مطابقة دفتر الأستاذ مع مجموع المخازن النشطة'
                  : 'مجموع أرصدة المخازن النشطة (${whStockRows.length} مخازن)';
              final suffix = (duplicateWhSkippedNote || skippedOpeningsInWh > 0)
                  ? ' (بعد تجاهل تكرار مخزن أو قيد افتتاحي)'
                  : '';
              results.add(InventoryReconcilePreviewItem(
                itemId: itemId,
                itemName: itemName.isEmpty ? 'صنف #$itemId' : itemName,
                unit: itemUnit,
                currentQty: StockLedgerMath.roundQty(currentQty),
                proposedQty: whSum,
                reason: '$baseReason$suffix',
              ));
            }
            handledMultiWh = true;
          }
        } catch (e) {
          DiagnosticLogger.instance.recordError('apply_remote.reconcile.multi_wh', e);
        }
        if (handledMultiWh) continue;

        // 2. طيّ دفتر أستاذ المخزون الموحد عبر StockLedgerFoldResult (opening + reversal + adjust + منع تكرار الافتتاحي)
        final rawMoves = await _queryItemStockMovesForReconcile(
          db,
          itemId: itemId,
          workspaceId: effectiveItemWs,
        );
        final moves = droppedDefaultWhIds.isEmpty
            ? rawMoves
            : rawMoves
                .where((m) {
                  final whId = (m['warehouse_id'] as num?)?.toInt();
                  return whId == null || !droppedDefaultWhIds.contains(whId);
                })
                .toList(growable: false);
        final moveRecords = moves.map(StockLedgerMoveRecord.fromMap).toList();
        final fold = StockLedgerFoldResult.foldPair(
          moveRecords,
          legacyInitialQty: initialCreateQty,
          ignoreAtOrBeforeMs:
              (barrierMs > 0 && initialCreateQty == null) ? barrierMs : 0,
        );
        final hasAdjust = fold.hasAdjust;
        final lastAdjustMs = fold.lastAdjustMs;
        final running = fold.balanceQty;
        final moveSalesSum = fold.moveSalesSum;
        final moveReturnsSum = fold.moveReturnsSum;

        // 3. صافي المبيعات والمرتجعات من سطور الفواتير (غير المحذوفة وغير الملغاة)
        double txSold = 0.0;
        double txReturned = 0.0;
        try {
          final txLines = await db.rawQuery('''
            SELECT ti.id AS ti_id,
                   ti.quantity AS qty,
                   COALESCE(ti.unit_factor, 1) AS unit_factor,
                   t.type AS tx_type,
                   COALESCE(t.doc_kind, '') AS doc_kind,
                   COALESCE(t.account_kind, '') AS acc_kind,
                   COALESCE(t.original_tx_id, '') AS orig_id,
                   COALESCE(t.notes, '') AS notes,
                   COALESCE(t.created_at, '') AS tx_created_at,
                   COALESCE(t.date, '') AS tx_date
            FROM transaction_items ti
            JOIN transactions t ON t.id = ti.tx_id
            WHERE ti.item_id = ?
              AND (t.workspace_id = ? OR t.workspace_id IS NULL OR t.workspace_id = '')
              AND (t.deleted_at IS NULL OR t.deleted_at = '')
              AND COALESCE(t.status, 'done') != 'cancelled'
          ''', [itemId, effectiveItemWs]);
          final seenTxItemIds = <int>{};
          for (final tl in txLines) {
            final tiId = (tl['ti_id'] as num?)?.toInt();
            if (tiId != null && !seenTxItemIds.add(tiId)) {
              continue;
            }
            final docKind = '${tl['doc_kind'] ?? ''}'.trim();
            final accKind = '${tl['acc_kind'] ?? ''}'.trim();
            if (docKind == 'purchase' ||
                docKind == 'purchase_return' ||
                accKind == 'supplier') {
              continue;
            }
            final rawQty = (tl['qty'] as num?)?.toDouble() ?? 0.0;
            final rawFactor = (tl['unit_factor'] as num?)?.toDouble() ?? 1.0;
            final factor = (rawFactor.isFinite && rawFactor > 0) ? rawFactor : 1.0;
            final q = StockLedgerMath.roundQty(rawQty * factor);
            if (q <= 0) continue;
            if (hasAdjust && lastAdjustMs > 0) {
              final txDt = safeParseNullableDateTime(tl['tx_created_at']) ??
                  safeParseNullableDateTime(tl['tx_date']);
              if (txDt != null && txDt.millisecondsSinceEpoch <= lastAdjustMs) {
                continue;
              }
            }
            final origId = '${tl['orig_id'] ?? ''}'.trim();
            final notes = '${tl['notes'] ?? ''}';
            final txType = '${tl['tx_type'] ?? ''}'.trim();
            final isReturn = origId.isNotEmpty ||
                txType == 'sales_return' ||
                notes.contains('[ORIG_TX:') ||
                notes.contains('مرتجع من الفاتورة');
            if (isReturn) {
              txReturned = StockLedgerMath.roundQty(txReturned + q);
            } else if (txType == 'revenue' ||
                txType == 'debit' ||
                txType == 'inflow') {
              txSold = StockLedgerMath.roundQty(txSold + q);
            }
          }
        } catch (e) {
          DiagnosticLogger.instance.recordError('apply_remote.reconcile.tx_lines', e);
        }

        final missingSold =
            (txSold - moveSalesSum) > 0 ? StockLedgerMath.roundQty(txSold - moveSalesSum) : 0.0;
        final missingReturned =
            (txReturned - moveReturnsSum) > 0 ? StockLedgerMath.roundQty(txReturned - moveReturnsSum) : 0.0;

        double? reconciledQty;
        var reason = '';
        if (moves.isNotEmpty) {
          if (fold.hasExplicitOpening || initialCreateQty != null || hasAdjust) {
            final target = StockLedgerMath.roundQty(
              running - missingSold + missingReturned,
            );
            if ((currentQty - target).abs() > 0.0001) {
              reconciledQty = target;
              final baseReason = (missingSold > 0.0001 || missingReturned > 0.0001)
                  ? 'طيّ حركات المخزون مع فواتير بيع/مرتجع غير مسجّلة كحركات'
                  : (hasAdjust
                      ? 'طيّ حركات المخزون من آخر جرد مطلق'
                      : 'الرصيد الافتتاحي + صافي حركات المخزون');
              final suffix = (fold.duplicateOpeningsSkipped > 0 || duplicateWhSkippedNote)
                  ? ' (تم تجاهل تكرار رصيد افتتاحي/مخزن رئيسي)'
                  : '';
              reason = '$baseReason$suffix';
            }
          }
        } else if (initialCreateQty != null &&
            (txSold + txReturned) > 0.0001) {
          final target = StockLedgerMath.roundQty(
            initialCreateQty - txSold + txReturned,
          );
          if ((currentQty - target).abs() > 0.0001) {
            reconciledQty = target;
            reason = 'الافتتاحية − المبيعات + المرتجعات';
          }
        } else if (barrierMs == 0 &&
            initialCreateQty == null &&
            latestExplicitQty != null &&
            (txSold + txReturned) <= 0.0001 &&
            (currentQty - latestExplicitQty).abs() > 0.0001) {
          reconciledQty = StockLedgerMath.roundQty(latestExplicitQty);
          reason = 'آخر كمية صريحة في سجل العمليات';
        }

        if (applyWrites && !handledMultiWh) {
          final targetWhQty = StockLedgerMath.roundQty(reconciledQty ?? currentQty);
          if (whStockRows.length == 1) {
            final singleWsRow = whStockRows.first;
            final curSingleWhQty = StockLedgerMath.roundQty(
              (singleWsRow['quantity'] as num?)?.toDouble() ?? 0.0,
            );
            if ((curSingleWhQty - targetWhQty).abs() > 0.0001 &&
                singleWsRow['id'] != null) {
              await StockWriteGateway.writeWarehouseStockQuantityInTxn(
                db,
                rowId: singleWsRow['id']!,
                quantity: targetWhQty,
                updatedAt: now,
              );
            }
          } else if (whStockRows.isEmpty && reconciledQty != null) {
            final singleWhRows = await db.query(
              'warehouses',
              columns: const ['id'],
              where: "workspace_id = ? AND COALESCE(TRIM(deleted_at), '') = ''",
              whereArgs: [effectiveItemWs],
            );
            if (singleWhRows.length == 1) {
              await db.insert('warehouse_stocks', {
                'id': newGlobalId(),
                'workspace_id': effectiveItemWs,
                'warehouse_id': (singleWhRows.first['id'] as num).toInt(),
                'item_id': itemId,
                'quantity': targetWhQty,
                'min_quantity': 0.0,
                'updated_at': now,
              });
            }
          }
        }
        if (reconciledQty != null &&
            (currentQty - reconciledQty).abs() > 0.0001) {
          if (applyWrites) {
            await StockWriteGateway.writeItemQuantityInTxn(
              db,
              itemId: itemId,
              quantity: reconciledQty,
              updatedAt: now,
            );
            final curWac = await StockLedgerStore.loadItemValuation(
              db,
              workspaceId: effectiveItemWs,
              itemId: itemId,
              fallbackBuyPrice: 0.0,
              fallbackQty: reconciledQty,
            );
            await StockLedgerStore.saveItemValuation(
              db,
              workspaceId: effectiveItemWs,
              itemId: itemId,
              currency: 'YER',
              state: curWac.applyAdjust(newTotalQty: reconciledQty),
              nowIso: now,
            );
            onChanged?.call(itemId, currentQty, reconciledQty);
          }
          results.add(InventoryReconcilePreviewItem(
            itemId: itemId,
            itemName: itemName.isEmpty ? 'صنف #$itemId' : itemName,
            unit: itemUnit,
            currentQty: StockLedgerMath.roundQty(currentQty),
            proposedQty: reconciledQty,
            reason: reason,
          ));
        }
      }
    } catch (e) {
      DiagnosticLogger.instance.recordError('apply_remote.reconcile.compute', e);
    }
    return results;
  }

  /// (PR-3+) تشغيل الشفاء الذاتي للأصناف العالقة بدون قسم برمجياً أو في الاختبارات
  Future<int> autoHealOrphanItems({int? sectionId, int? categoryId}) async {
    final db = await database;
    return _autoHealOrphanItems(db, sectionId: sectionId, categoryId: categoryId);
  }

  /// شفاء ذاتي شامل وحتمي لقاعدة البيانات المحلية من آثار انقسام الأصناف وتعارضاتها الوهمية:
  /// 1) إعادة ربط كافة حركات المخزون (`stock_moves`) وسطور الفواتير (`transaction_items`)
  ///    من المعرفات المنقسمة (`id % 256 != 0`) إلى معرفات الأصناف الأصلية (`id % 256 == 0`).
  /// 2) حذف حركات التسوية الوهمية الناتجة عن الدمج التلقائي السابق.
  /// 3) إزالة كافة الأصناف المنقسمة تلقائياً (`244` صنفاً) من `items` و`operations` و`sync_queue`.
  /// 4) إصلاح بيانات الأصناف الأصلية التي تضررت أثناء التصادم وإعادة المحذوفات السابقة إلى سلة المهملات.
  /// 5) تطهير كافة سجلات وإشعارات `item_conflict:*` و`item_id_remap:*` وإعادة احتساب الكميات بدقة.
  static Future<int> healCorruptedItemCatalog(DatabaseExecutor db) async {
    try {
      if (db is Database) {
        return await db.transaction(
          (txn) => AppDatabase.runWithStockMoveResetAllowed(
            txn,
            () => _healCorruptedItemCatalogImpl(txn),
          ),
        );
      }
      return await AppDatabase.runWithStockMoveResetAllowed(
        db,
        () => _healCorruptedItemCatalogImpl(db),
      );
    } catch (e) {
      debugPrint('healCorruptedItemCatalog error: $e');
      return 0;
    }
  }

  static Future<int> _healCorruptedItemCatalogImpl(DatabaseExecutor db) async {
    var fixed = 0;
    const explicitSplitToOrig = <int, int>{
      1881848145177768498: 1881329839308291072,
      1881848145177768572: 1880690538498209024,
      1881848145177768575: 1880770260243085824,
      1881848145177768577: 1880774142496027136,
      1881848145177768578: 1880941528633812992,
      1881848145177768579: 1880969333761939968,
      1881848145177768580: 1881075804436520448,
      1881848145177768581: 1881076302198693376,
      1881848145177768582: 1881076376988376576,
      1881848145177768583: 1881076490790329856,
      1881848145177768585: 1881076680312053248,
      1881848145177768589: 1881076913964146176,
      1881848145177768590: 1881076949177425408,
      1881848145177768591: 1881077002968325632,
      1881848145177768594: 1881077375151988224,
      1881848145177768595: 1881077422732172800,
      1881848145177768601: 1881077989402566144,
      1881848145177768602: 1881078029716119040,
      1881848145177768603: 1881078117965323776,
      1881848145177768604: 1881078159189040640,
      1881848145177768605: 1881078209686363648,
      1881848145177768606: 1881078253941513728,
      1881848145177768609: 1881078464285859328,
      1881848145177768611: 1881078591840935424,
      1881848145177768612: 1881078679795490304,
      1881848145177768617: 1881079442327752192,
      1881848145177768619: 1881079591311527424,
      1881848145177768621: 1880918273696684800,
      1881848145177768622: 1881278325508392448,
      1881848145177768623: 1881280727024466688,
      1881848145177768625: 1881329839308291072,
      1881848145177768628: 1881479782759624704,
      1881848145177768630: 1881515210412496384,
      1881848145177768631: 1881517352477103616,
      1881848145177768632: 1881515537087960576,
    };

    const historicalOriginalIds = <int>{
      1881515537087960576,
      1881515877677719296,
      1881523606480877056,
      1881538924963874816,
      1881471873199400960,
      1881073883280662016,
      1880941528633812992,
    };

    final allItems = await db.query(
      'items',
      columns: ['id', 'created_at', 'plu'],
    );
    final origByCreatedAt = <String, int>{};
    final existingOrigIds = <int>{};
    final splitIds = <int>{};
    var hasHistoricalIncidentItems = false;
    for (final r in allItems) {
      final id = (r['id'] as num?)?.toInt() ?? 0;
      if (id <= 0) continue;
      if (historicalOriginalIds.contains(id)) {
        hasHistoricalIncidentItems = true;
      }
      final createdAt = '${r['created_at'] ?? ''}'.trim();
      if (isKnownAutoSplitItemId(id)) {
        splitIds.add(id);
        hasHistoricalIncidentItems = true;
      } else {
        existingOrigIds.add(id);
        if (createdAt.isNotEmpty) {
          origByCreatedAt[createdAt] = id;
        }
      }
    }

    if (!hasHistoricalIncidentItems && splitIds.isEmpty) {
      final conflictRows = await db.query(
        'settings',
        where: "key LIKE 'item_conflict:%' OR key LIKE 'item_id_remap:%'",
      );
      for (final cs in conflictRows) {
        final k = '${cs['key'] ?? ''}';
        final v = '${cs['value'] ?? ''}'.trim();
        if (k.startsWith('item_id_remap:')) {
          final fromId = int.tryParse(k.substring('item_id_remap:'.length)) ?? 0;
          final toId = int.tryParse(v) ?? 0;
          if (isKnownAutoSplitItemId(fromId) || isKnownAutoSplitItemId(toId)) {
            await db.delete('settings', where: 'key = ?', whereArgs: [k]);
            fixed++;
          }
          continue;
        }
        final parsed =
            v.isEmpty ? null : OfflineItemConflict.tryParseJson(v);
        if (v.isEmpty ||
            parsed == null ||
            isKnownAutoSplitItemId(parsed.item1Id) ||
            isKnownAutoSplitItemId(parsed.item2Id)) {
          await db.delete('settings', where: 'key = ?', whereArgs: [k]);
          await db.delete(
            'notifications',
            where: "entity_type = 'item_conflict' AND entity_id = ?",
            whereArgs: [k],
          );
          fixed++;
        }
      }
      return fixed;
    }

    final splitToOrig = <int, int>{};
    for (final entry in explicitSplitToOrig.entries) {
      if (existingOrigIds.contains(entry.value)) {
        splitToOrig[entry.key] = entry.value;
      }
    }
    for (final r in allItems) {
      final id = (r['id'] as num?)?.toInt() ?? 0;
      if (!splitIds.contains(id) || splitToOrig.containsKey(id)) continue;
      final createdAt = '${r['created_at'] ?? ''}'.trim();
      final matchedOrig = origByCreatedAt[createdAt];
      if (matchedOrig != null &&
          matchedOrig != id &&
          existingOrigIds.contains(matchedOrig)) {
        splitToOrig[id] = matchedOrig;
      }
    }

    // 1) إعادة ربط حركات المخزون وسطور الفواتير من الأصناف المنقسمة إلى الأصلية
    for (final entry in splitToOrig.entries) {
      final splitId = entry.key;
      final origId = entry.value;
      fixed += await db.update(
        'stock_moves',
        {'item_id': origId},
        where: 'item_id = ?',
        whereArgs: [splitId],
      );
      fixed += await db.update(
        'transaction_items',
        {'item_id': origId},
        where: 'item_id = ?',
        whereArgs: [splitId],
      );
    }

    // 2) حذف حركات التسوية الوهمية الناتجة عن الدمج التلقائي السابق
    final synthMoves = await db.query(
      'stock_moves',
      columns: ['id'],
      where: "notes LIKE '%تسوية تلقائية لدمج رصيد صنف مكرر%'",
    );
    for (final sm in synthMoves) {
      final smId = sm['id'];
      if (smId == null) continue;
      await db.delete('stock_moves', where: 'id = ?', whereArgs: [smId]);
      await db.delete(
        'operations',
        where: "entity_type = 'stockMove' AND entity_id = ?",
        whereArgs: ['$smId'],
      );
      fixed++;
    }

    // 3) حذف الأصناف المنقسمة التاريخية من items و operations و sync_queue
    // فقط بعد اليقين التام من عدم بقاء أي حركات مخزون أو سطور فواتير مرتبطة بها
    if (splitIds.isNotEmpty) {
      for (final splitId in splitIds) {
        final remMoves = Sqflite.firstIntValue(await db.rawQuery(
              'SELECT COUNT(*) FROM stock_moves WHERE item_id = ?',
              [splitId],
            )) ??
            0;
        final remTxItems = Sqflite.firstIntValue(await db.rawQuery(
              'SELECT COUNT(*) FROM transaction_items WHERE item_id = ?',
              [splitId],
            )) ??
            0;
        if (remMoves > 0 || remTxItems > 0) {
          // الصنف المنقسم لا يزال مرتبطاً بحركات لم يُعثر لها على صنف أصلي مقابل؛
          // نمتنع عن حذفه حفاظاً على سلامة الحركات المرجعية.
          continue;
        }
        await db.delete('items', where: 'id = ?', whereArgs: [splitId]);
        final opRows = await db.query(
          'operations',
          columns: ['id'],
          where: "entity_type = 'item' AND entity_id = ?",
          whereArgs: ['$splitId'],
        );
        for (final opRow in opRows) {
          final opId = '${opRow['id'] ?? ''}';
          if (opId.isNotEmpty) {
            await db.delete(
              'sync_queue',
              where: 'operation_id = ?',
              whereArgs: [opId],
            );
          }
        }
        await db.delete(
          'operations',
          where: "entity_type = 'item' AND entity_id = ?",
          whereArgs: ['$splitId'],
        );
        fixed++;
      }
    }

    // 4) إصلاح لمرة واحدة للأصناف الأصلية المتضررة من التصادم + الأصناف المحذوفة التي أُعيد إحياؤها بالخطأ
    final healMeta = await db.query(
      'sync_meta',
      columns: ['value'],
      where: "key = 'catalog_split_healed_v2'",
      limit: 1,
    );
    final alreadyHealedV2 =
        healMeta.isNotEmpty && '${healMeta.first['value']}' == '1';

    if (!alreadyHealedV2) {
      const nowIso = '2026-11-15T06:09:50.000Z';
      final repairedOriginals = <int, Map<String, Object?>>{
        1881515537087960576: {
          'name': 'بلو اجمل',
          'sku': '',
          'plu': 263,
          'updated_at': nowIso,
        },
        1881515877677719296: {
          'name': 'شاشة LT-m15i',
          'sku': '',
          'plu': 336,
          'updated_at': nowIso,
        },
        1881523606480877056: {
          'name': 'جوال UMIDIG',
          'sku': '',
          'plu': 289,
          'updated_at': nowIso,
        },
        1881538924963874816: {
          'name': 'عطرهلرويس',
          'sku': '',
          'plu': 310,
          'updated_at': nowIso,
        },
        1881471873199400960: {
          'sku': '11087',
          'updated_at': nowIso,
        },
        1881073883280662016: {
          'sku': '562',
          'updated_at': nowIso,
        },
        1880941528633812992: {
          'plu': 335,
          'updated_at': nowIso,
        },
      };
      for (final entry in repairedOriginals.entries) {
        // منع إحياء الأصناف المحذوفة أو الكتابة فوق أي تعديل أحدث من تاريخ الترميم.
        final newerDel = await db.query(
          'operations',
          columns: const ['id'],
          where:
              "entity_type = 'item' AND entity_id = ? AND op_type IN ('delete', 'delete_') AND COALESCE(NULLIF(TRIM(timestamp), ''), device_time) > ?",
          whereArgs: ['${entry.key}', nowIso],
          limit: 1,
        );
        if (newerDel.isNotEmpty) continue;
        fixed += await db.update(
          'items',
          entry.value,
          where:
              "id = ? AND COALESCE(is_deleted, 0) = 0 AND (deleted_at IS NULL OR TRIM(deleted_at) = '') AND (updated_at IS NULL OR TRIM(updated_at) = '' OR updated_at <= ?)",
          whereArgs: [entry.key, nowIso],
        );
      }

      const resurrectedTrashItemIds = <int>[
        1880690408348955904,
        1880690457513538816,
        1880690490109572352,
        1880690597967148288,
        1880690666786239744,
        1880767116183625984,
        1880768680810805760,
        1880770260243085824,
        1880773166893576704,
        1880773558571315712,
        1880773707760611840,
        1880774331038380544,
        1881073761371119104,
        1881077857571397120,
        1881079920969141760,
        1881080115649859072,
        1881080194454539776,
        1881080368304246272,
        1881080996039511552,
        1881081652785729024,
        1881082044338687488,
        1881266772963228672,
        1881334362074799104,
        1881471719200286720,
        1881515030582760960,
        1881656122812913152,
        1881656340091212288,
      ];
      for (final delId in resurrectedTrashItemIds) {
        fixed += await db.update(
          'items',
          {
            'is_deleted': 1,
            'is_active': 0,
            'deleted_at': nowIso,
            'updated_at': nowIso,
          },
          where: 'id = ?',
          whereArgs: [delId],
        );
      }

      await db.delete(
        'settings',
        where: "key LIKE 'item_conflict:%' OR key LIKE 'item_id_remap:%'",
      );
      await db.delete(
        'notifications',
        where: "entity_type = 'item_conflict'",
      );
      final conflictOpRows = await db.query(
        'operations',
        columns: ['id'],
        where:
            "entity_type = 'setting' AND (entity_id LIKE 'item_conflict:%' OR entity_id LIKE 'item_id_remap:%')",
      );
      for (final r in conflictOpRows) {
        final opId = '${r['id'] ?? ''}';
        if (opId.isNotEmpty) {
          await db.delete(
            'sync_queue',
            where: 'operation_id = ?',
            whereArgs: [opId],
          );
        }
      }
      await db.delete(
        'operations',
        where:
            "entity_type = 'setting' AND (entity_id LIKE 'item_conflict:%' OR entity_id LIKE 'item_id_remap:%')",
      );
      await db.insert(
        'sync_meta',
        {'key': 'catalog_split_healed_v2', 'value': '1'},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    } else {
      // تمريرة تعافي آمنة v3: تعيد إغلاق أي صنف محذوف أُعيد إحياؤه سابقاً بالخطأ
      // دون لمس أي تعديلات اسم/باركود لاحقة لتاريخ الإصلاح المرجعي.
      final healV3 = await db.query(
        'sync_meta',
        columns: const ['value'],
        where: "key = 'catalog_split_healed_v3'",
        limit: 1,
      );
      if (healV3.isEmpty || '${healV3.first['value']}' != '1') {
        const refIso = '2026-11-15T06:09:50.000Z';
        final delOps = await db.query(
          'operations',
          columns: const ['entity_id', 'timestamp', 'device_time'],
          where: "entity_type = 'item' AND op_type IN ('delete', 'delete_')",
        );
        final latestDelByItem = <String, String>{};
        for (final dop in delOps) {
          final eid = '${dop['entity_id'] ?? ''}'.trim();
          final ts = '${dop['timestamp'] ?? dop['device_time'] ?? ''}'.trim();
          if (eid.isEmpty || ts.isEmpty) continue;
          final prev = latestDelByItem[eid] ?? '';
          if (prev.isEmpty || ts.compareTo(prev) > 0) {
            latestDelByItem[eid] = ts;
          }
        }
        for (final entry in latestDelByItem.entries) {
          final itemId = int.tryParse(entry.key);
          if (itemId == null) continue;
          final delTs = entry.value;
          final rows = await db.query(
            'items',
            columns: const ['is_deleted', 'deleted_at', 'updated_at'],
            where: 'id = ?',
            whereArgs: [itemId],
            limit: 1,
          );
          if (rows.isEmpty) continue;
          final isDel = ((rows.first['is_deleted'] as num?)?.toInt() ?? 0) == 1 ||
              '${rows.first['deleted_at'] ?? ''}'.trim().isNotEmpty;
          final updAt = '${rows.first['updated_at'] ?? ''}'.trim();
          if (!isDel && (updAt.isEmpty || updAt == refIso || delTs.compareTo(updAt) > 0)) {
            fixed += await db.update(
              'items',
              {
                'is_deleted': 1,
                'is_active': 0,
                'deleted_at': delTs,
              },
              where: 'id = ?',
              whereArgs: [itemId],
            );
          }
        }
        await db.insert(
          'sync_meta',
          {'key': 'catalog_split_healed_v3', 'value': '1'},
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
      final conflictSettings = await db.query(
        'settings',
        where: "key LIKE 'item_conflict:%' OR key LIKE 'item_id_remap:%'",
      );
      for (final cs in conflictSettings) {
        final k = '${cs['key'] ?? ''}';
        final v = '${cs['value'] ?? ''}'.trim();
        if (k.startsWith('item_id_remap:')) {
          final fromId = int.tryParse(k.substring('item_id_remap:'.length)) ?? 0;
          final toId = int.tryParse(v) ?? 0;
          if (isKnownAutoSplitItemId(fromId) || isKnownAutoSplitItemId(toId)) {
            await db.delete('settings', where: 'key = ?', whereArgs: [k]);
          }
          continue;
        }
        if (v.isEmpty) {
          await db.delete('settings', where: 'key = ?', whereArgs: [k]);
          continue;
        }
        final parsed = OfflineItemConflict.tryParseJson(v);
        if (parsed == null ||
            isKnownAutoSplitItemId(parsed.item1Id) ||
            isKnownAutoSplitItemId(parsed.item2Id)) {
          await db.delete('settings', where: 'key = ?', whereArgs: [k]);
          await db.delete(
            'notifications',
            where: "entity_type = 'item_conflict' AND entity_id = ?",
            whereArgs: [k],
          );
        }
      }
    }

    // 5) إصلاح أي قيم PLU تالفة (معرّفات Snowflake ضخمة وُضعت في عمود plu بالخطأ)
    final badPluRows = await db.query(
      'items',
      columns: ['id'],
      where: 'plu IS NOT NULL AND plu > 1000000000',
    );
    if (badPluRows.isNotEmpty) {
      final maxValidRows = await db.rawQuery(
        'SELECT COALESCE(MAX(plu), 0) AS mx FROM items WHERE plu IS NOT NULL AND plu <= 1000000000',
      );
      var nextPluVal =
          ((maxValidRows.firstOrNull?['mx'] as num?)?.toInt() ?? 0) + 1;
      for (final r in badPluRows) {
        await db.update(
          'items',
          {'plu': nextPluVal},
          where: 'id = ?',
          whereArgs: [r['id']],
        );
        nextPluVal++;
        fixed++;
      }
    }

    // 6) إيقاف أي تعديل تلقائي صامت لأرصدة المخزون بدون موافقة المدير (قاطع الدائرة)
    if (fixed > 0 || !alreadyHealedV2) {
      await reconcileInventoryQuantities(
        db,
        automatic: true,
        maxAutoItems: 0,
      );
    }
    return fixed;
  }

  Future<void> _restoreItemStockCascadeInTxn(
    DatabaseExecutor txn,
    SyncOperation op, {
    required Map<String, Object?>? preRestoreRow,
    required String now,
  }) async {
    try {
      final itemId = int.tryParse(op.entityId);
      if (itemId == null || itemId <= 0) return;
      final hasWs = op.workspaceId.trim().isNotEmpty;
      final ws = hasWs ? op.workspaceId.trim() : defaultWorkspaceIdConst;

      final rawMoveIds = op.payload['__trash_stock_move_ids'];
      final moveIds = <int>[
        if (rawMoveIds is List)
          for (final v in rawMoveIds)
            if (v is int || int.tryParse('$v') != null)
              (v is int ? v : int.parse('$v')),
      ];
      final prevDeletedAt = '${preRestoreRow?['deleted_at'] ?? ''}'.trim();

      await AppDatabase.runWithStockMoveResetAllowed(txn, () async {
        if (moveIds.isNotEmpty) {
          final ph = List.filled(moveIds.length, '?').join(',');
          await txn.update(
            'stock_moves',
            {'deleted_at': ''},
            where: hasWs
                ? "COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ? AND item_id = ? AND id IN ($ph) AND COALESCE(TRIM(deleted_at), '') != ''"
                : "item_id = ? AND id IN ($ph) AND COALESCE(TRIM(deleted_at), '') != ''",
            whereArgs: hasWs
                ? [ws, ws, itemId, ...moveIds]
                : [itemId, ...moveIds],
          );
        } else if (prevDeletedAt.isNotEmpty) {
          await txn.update(
            'stock_moves',
            {'deleted_at': ''},
            where: hasWs
                ? "COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ? AND item_id = ? AND deleted_at = ?"
                : 'item_id = ? AND deleted_at = ?',
            whereArgs: hasWs
                ? [ws, ws, itemId, prevDeletedAt]
                : [itemId, prevDeletedAt],
          );
        }
      });

      final existingWs = await txn.query(
        'warehouse_stocks',
        columns: const ['id'],
        where: 'workspace_id = ? AND item_id = ?',
        whereArgs: [ws, itemId],
        limit: 1,
      );
      if (existingWs.isEmpty) {
        final rawWhList = op.payload['__trash_warehouse_stocks'];
        var insertedFromTrash = false;
        if (rawWhList is List) {
          for (final entry in rawWhList) {
            if (entry is! Map) continue;
            final m = Map<String, Object?>.from(entry);
            final whId = (m['warehouse_id'] is num)
                ? (m['warehouse_id'] as num).toInt()
                : int.tryParse('${m['warehouse_id'] ?? ''}');
            if (whId == null || whId <= 0) continue;
            final whAlive = await txn.query(
              'warehouses',
              columns: const ['id'],
              where: "id = ? AND COALESCE(TRIM(deleted_at), '') = ''",
              whereArgs: [whId],
              limit: 1,
            );
            if (whAlive.isEmpty) continue;
            final qty = (m['quantity'] is num)
                ? (m['quantity'] as num).toDouble()
                : (double.tryParse('${m['quantity'] ?? 0}') ?? 0.0);
            final minQty = (m['min_quantity'] is num)
                ? (m['min_quantity'] as num).toDouble()
                : (double.tryParse('${m['min_quantity'] ?? 0}') ?? 0.0);
            final candidateId = (m['id'] is num)
                ? (m['id'] as num).toInt()
                : int.tryParse('${m['id'] ?? ''}');
            var useId = candidateId ?? newGlobalId();
            final pkClash = await txn.query(
              'warehouse_stocks',
              columns: const ['id'],
              where: 'id = ?',
              whereArgs: [useId],
              limit: 1,
            );
            if (pkClash.isNotEmpty) {
              useId = newGlobalId();
            }
            await txn.insert('warehouse_stocks', {
              'id': useId,
              'workspace_id': ws,
              'warehouse_id': whId,
              'item_id': itemId,
              'quantity': StockLedgerMath.roundQty(qty),
              'min_quantity': StockLedgerMath.roundQty(minQty),
              'updated_at': now,
            });
            insertedFromTrash = true;
          }
        }
        if (!insertedFromTrash) {
          final itemRows = await txn.query(
            'items',
            columns: const ['quantity', 'min_quantity'],
            where: 'id = ?',
            whereArgs: [itemId],
            limit: 1,
          );
          if (itemRows.isNotEmpty) {
            final itemQty = StockLedgerMath.roundQty(
              (itemRows.first['quantity'] as num?)?.toDouble() ?? 0.0,
            );
            final minQty = StockLedgerMath.roundQty(
              (itemRows.first['min_quantity'] as num?)?.toDouble() ?? 0.0,
            );
            final canonWhId = AppDatabase.canonicalMainWarehouseIdForWorkspace(ws);
            final whRows = await txn.query(
              'warehouses',
              columns: const ['id'],
              where: "workspace_id = ? AND COALESCE(TRIM(deleted_at), '') = ''",
              whereArgs: [ws],
              orderBy: 'is_default DESC, id ASC',
            );
            int? targetWhId;
            for (final w in whRows) {
              if ((w['id'] as num?)?.toInt() == canonWhId) {
                targetWhId = canonWhId;
                break;
              }
            }
            targetWhId ??= whRows.isNotEmpty
                ? (whRows.first['id'] as num?)?.toInt()
                : null;
            if (targetWhId != null) {
              await txn.insert('warehouse_stocks', {
                'id': newGlobalId(),
                'workspace_id': ws,
                'warehouse_id': targetWhId,
                'item_id': itemId,
                'quantity': itemQty,
                'min_quantity': minQty,
                'updated_at': now,
              });
            }
          }
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('sync.apply.item_restore_cascade', e, stackTrace: st);
    }
  }
}

/// التحقق الفعلي من توكن Firebase عبر Identity Toolkit (accounts:lookup):
/// لا يُقبل التوكن إلا إن كان صادراً حقيقةً من Firebase وغير منتهٍ، وتُعاد
/// هويته (البريد + uid) للمقارنة مع المالك المسجّل محلياً. أي فشل
/// (شبكة/توكن تالف أو منتهٍ) يعيد null — إغلاق كامل للباب.
///
/// (تصويب معماري) دالة عليا عامة كي يستدعيها الناقل قبل فتح
/// db.transaction ويمرر النتائج جاهزة — فلا يُحتجز قفل قاعدة البيانات
/// بانتظار الشبكة إطلاقاً.
Future<Map<String, String>?> lookupFirebaseIdentity(String idToken) async {
  HttpClient? client;
  try {
    client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
    final uri = Uri.parse(
        'https://identitytoolkit.googleapis.com/v1/accounts:lookup?key=$effectiveFirebaseApiKey');
    final req = await client.postUrl(uri);
    req.headers.contentType = ContentType.json;
    req.write(jsonEncode({'idToken': idToken}));
    final res = await req.close().timeout(const Duration(seconds: 12));
    if (res.statusCode != 200) return null;
    final body = await res.transform(utf8.decoder).join();
    final data = jsonDecode(body);
    if (data is! Map) return null;
    final users = data['users'];
    if (users is! List || users.isEmpty) return null;
    final u = users.first;
    if (u is! Map) return null;
    return {
      'email': '${u['email'] ?? ''}'.trim().toLowerCase(),
      'uid': '${u['localId'] ?? ''}'.trim(),
    };
  } catch (_) {
    return null;
  } finally {
    client?.close();
  }
}
