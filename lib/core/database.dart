import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';

import 'db_init.dart';
import 'device_names.dart';
import 'models.dart';
import '../data/pharmacy_db_schema.dart';
import '../data/sync/apply_remote.dart';

/// معرف Workspace الافتراضي (ثابت محلي لتجنب circular imports).
const defaultWorkspaceIdConst = 'default';

/// اسم بديل متوافق لإغلاق اتصال قاعدة البيانات النشطة (`DatabaseHelper.instance.close()`).
typedef DatabaseHelper = AppDatabase;

/// قاعدة البيانات المحلية — تقابل مخازن IndexedDB في نسخة الويب،
/// لكن بجداول SQL حقيقية مع فهارس ومفاتيح أجنبية.
class AppDatabase {
  AppDatabase._();
  static final AppDatabase instance = AppDatabase._();

  static Database? _db;
  static Future<Database>? _opening;
  static String _activeWorkspaceId = defaultWorkspaceIdConst;
  static bool _isTestOverride = false;
  static const int _version = 36;

  /// مفتاح التخزين الدائم للمنشأة النشطة في SharedPreferences
  static const String kPrefActiveWorkspaceId = 'nexora_active_workspace_id';

  /// معرّف حتمي موحّد للمخزن الرئيسي لكل منشأة (FNV-1a 52-bit آمن لـ JSON/JS/SQLite).
  /// يضمن عدم اختلاف معرف المخزن الرئيسي بين أجهزة المالك والأعضاء مهما كان ترتيب الإنشاء.
  static int canonicalMainWarehouseIdForWorkspace(String workspaceId) {
    final ws = workspaceId.trim().isEmpty
        ? defaultWorkspaceIdConst
        : workspaceId.trim();
    var h1 = 0x811c9dc5;
    var h2 = 0x050c5d1f;
    for (final unit in ws.codeUnits) {
      h1 = ((h1 ^ unit) * 0x01000193) & 0x7fffffff;
      h2 = ((h2 ^ (unit + 31)) * 0x01000193) & 0x001fffff;
    }
    // حصر النتيجة ضمن 52 بت موجبة >= 1,000,000 لتفادي أي تصادم مع AUTOINCREMENT أو JS safe int.
    final masked = ((h2 << 31) | h1) & 0x000fffffffffffff;
    return masked < 1000000 ? masked + 1000000 : masked;
  }

  /// معرّف حتمي موحّد للصندوق الرئيسي لكل منشأة (FNV-1a 52-bit آمن لـ JSON/JS/SQLite).
  /// معزول عن مدى المخازن الرئيسي وSnowflake لتفادي أي تصادم بين أجهزة المالك والأعضاء.
  static int canonicalMainCashboxIdForWorkspace(String workspaceId) {
    final ws = workspaceId.trim().isEmpty
        ? defaultWorkspaceIdConst
        : workspaceId.trim();
    final key = 'cashbox:$ws';
    var h1 = 0x517cc1b7;
    var h2 = 0x27d4eb2f;
    for (final unit in key.codeUnits) {
      h1 = ((h1 ^ unit) * 0x01000193) & 0x7fffffff;
      h2 = ((h2 ^ (unit + 47)) * 0x01000193) & 0x001fffff;
    }
    final masked = ((h2 << 31) | h1) & 0x000fffffffffffff;
    final base = masked < 1000000 ? masked + 1000000 : masked;
    // ضمان عدم التطابق العرضي مع معرف المخزن الرئيسي لنفس المنشأة.
    return base == canonicalMainWarehouseIdForWorkspace(ws) ? base + 1 : base;
  }

  /// قراءة معرّفات المخازن الرئيسية التراثية المرحّلة للمنشأة من `sync_meta`.
  static Future<Set<int>> legacyMainWarehouseIds(
    DatabaseExecutor db,
    String workspaceId,
  ) async {
    final ws = workspaceId.trim().isEmpty
        ? defaultWorkspaceIdConst
        : workspaceId.trim();
    final out = <int>{};
    try {
      final rows = await db.query(
        'sync_meta',
        columns: const ['value'],
        where: 'key = ?',
        whereArgs: ['legacy_main_wh_ids:$ws'],
        limit: 1,
      );
      if (rows.isNotEmpty) {
        for (final part in '${rows.first['value'] ?? ''}'.split(',')) {
          final parsed = int.tryParse(part.trim());
          if (parsed != null && parsed > 0) out.add(parsed);
        }
      }
    } catch (e) {
      debugPrint('legacyMainWarehouseIds warning: $e');
    }
    return out;
  }

  /// قراءة معرّفات الصناديق الرئيسية التراثية المرحّلة للمنشأة من `sync_meta`.
  static Future<Set<int>> legacyMainCashboxIds(
    DatabaseExecutor db,
    String workspaceId,
  ) async {
    final ws = workspaceId.trim().isEmpty
        ? defaultWorkspaceIdConst
        : workspaceId.trim();
    final out = <int>{};
    try {
      final rows = await db.query(
        'sync_meta',
        columns: const ['value'],
        where: 'key = ?',
        whereArgs: ['legacy_main_cb_ids:$ws'],
        limit: 1,
      );
      if (rows.isNotEmpty) {
        for (final part in '${rows.first['value'] ?? ''}'.split(',')) {
          final parsed = int.tryParse(part.trim());
          if (parsed != null && parsed > 0) out.add(parsed);
        }
      }
    } catch (e) {
      debugPrint('legacyMainCashboxIds warning: $e');
    }
    return out;
  }

  static Future<void> _recordLegacyIds(
    DatabaseExecutor db,
    String metaKey,
    Iterable<int> newIds,
  ) async {
    if (newIds.isEmpty) return;
    final merged = <int>{...newIds};
    try {
      final prev = await db.query(
        'sync_meta',
        columns: const ['value'],
        where: 'key = ?',
        whereArgs: [metaKey],
        limit: 1,
      );
      if (prev.isNotEmpty) {
        for (final part in '${prev.first['value'] ?? ''}'.split(',')) {
          final pId = int.tryParse(part.trim());
          if (pId != null && pId > 0) merged.add(pId);
        }
      }
      final sorted = merged.toList()..sort();
      await db.insert(
        'sync_meta',
        {'key': metaKey, 'value': sorted.join(',')},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    } catch (e) {
      debugPrint('_recordLegacyIds($metaKey) warning: $e');
    }
  }

  /// دالة ترحيل حتمية موحّدة (idempotent) للمخزن الرئيسي على أجهزة المالك والأعضاء:
  /// 1. تضمن وجود الصف الحتمي `canonicalMainWarehouseIdForWorkspace(ws)` (`code = 'MAIN'`, `is_default = 1`).
  /// 2. تنقل كافة مراجع `warehouse_id` من أي مخزن رئيسي تراثي (`code = 'MAIN'` / `is_default = 1` / `id <= 1000` غير الفرعي)
  ///    عبر `transactions`, `transaction_items`, `stock_moves`, `warehouse_transfers`, و`settings`.
  /// 3. تدمج صفوف `warehouse_stocks` دون تكرار أو فقدان رصيد (مع تفضيل الأحدث زمناً أو الأقرب لرصيد الصنف).
  /// 4. تعطل/تحذف صف المخزن القديم ناعماً وتسجل معرّفه في `sync_meta` لتطبيع أي إرسال صادر مستقبلاً.
  static Future<int?> consolidateLegacyMainWarehouse(
    DatabaseExecutor db, {
    required String workspaceId,
    bool allowCreateCanonical = true,
  }) async {
    final ws = workspaceId.trim().isEmpty
        ? defaultWorkspaceIdConst
        : workspaceId.trim();
    final canonicalId = canonicalMainWarehouseIdForWorkspace(ws);
    final nowIso = DateTime.now().toIso8601String();
    final isMember = await isMemberWorkspace(db);

    final allWhRows = await db.query(
      'warehouses',
      where: "workspace_id = ?",
      whereArgs: [ws],
    );
    final hasCanonical = allWhRows.any(
      (r) =>
          (r['id'] as num?)?.toInt() == canonicalId &&
          '${r['deleted_at'] ?? ''}'.trim().isEmpty,
    );
    final legacyWhIds = <int>{};
    for (final r in allWhRows) {
      final id = (r['id'] as num?)?.toInt() ?? 0;
      if (id <= 0 || id == canonicalId) continue;
      final code = '${r['code'] ?? ''}'.trim().toUpperCase();
      final name = '${r['name'] ?? ''}'.trim();
      final isDefault = ((r['is_default'] as num?)?.toInt() ?? 0) == 1;
      final isLegacyMain = code == 'MAIN' ||
          code == 'WH-01' ||
          isDefault ||
          (id <= 1000 &&
              (name == 'المخزن الرئيسي' ||
                  name.contains('رئيسي') ||
                  code.isEmpty));
      if (isLegacyMain) legacyWhIds.add(id);
    }

    // حتى لو لم يبقَ صف قديم في warehouses، نعالج أي معرّف تراثي مسجّل سابقاً في sync_meta
    final previouslyMigrated = await legacyMainWarehouseIds(db, ws);
    final targetIds = <int>{...legacyWhIds, ...previouslyMigrated}
      ..remove(canonicalId);

    // إذا كان هناك صف تراثي غير متطابق أو صف حتمي موجود بالفعل: نضمن وجود الصف الحتمي.
    if (!hasCanonical &&
        (legacyWhIds.isNotEmpty || (allowCreateCanonical && !isMember))) {
      await db.insert(
        'warehouses',
        {
          'id': canonicalId,
          'workspace_id': ws,
          'name': 'المخزن الرئيسي',
          'code': 'MAIN',
          'is_default': 1,
          'active': 1,
          'deleted_at': '',
          'created_at': nowIso,
          'updated_at': nowIso,
        },
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );
      // إن كان موجوداً لكنه محذوف ناعماً، نعيد تفعيله ليكون المرجع الموحّد.
      await db.update(
        'warehouses',
        {
          'code': 'MAIN',
          'is_default': 1,
          'active': 1,
          'deleted_at': '',
          'updated_at': nowIso,
        },
        where: 'id = ? AND workspace_id = ?',
        whereArgs: [canonicalId, ws],
      );
    } else if (hasCanonical) {
      await db.update(
        'warehouses',
        {'code': 'MAIN', 'is_default': 1, 'active': 1},
        where:
            "id = ? AND workspace_id = ? AND (is_default != 1 OR active != 1 OR UPPER(TRIM(COALESCE(code, ''))) != 'MAIN')",
        whereArgs: [canonicalId, ws],
      );
    }

    // تحقق من وجود الصف الحتمي فعلياً قبل نقل المراجع.
    final canonCheck = await db.query(
      'warehouses',
      columns: const ['id'],
      where: "id = ? AND workspace_id = ? AND COALESCE(deleted_at, '') = ''",
      whereArgs: [canonicalId, ws],
      limit: 1,
    );
    if (canonCheck.isEmpty) {
      return legacyWhIds.isNotEmpty ? legacyWhIds.first : null;
    }

    // إضافة أي معرف مخزن <= 1000 متبقٍ في جداول التوابع إن لم يكن هناك صف فرعي نشط بهذا المعرف.
    final activeRealIds = <int>{
      for (final r in allWhRows)
        if ('${r['deleted_at'] ?? ''}'.trim().isEmpty &&
            !legacyWhIds.contains((r['id'] as num?)?.toInt() ?? 0))
          (r['id'] as num?)?.toInt() ?? 0,
    }..remove(0);
    final existingWhIds = <int>{
      for (final r in allWhRows)
        if ((r['id'] as num?)?.toInt() != null) (r['id'] as num).toInt(),
    };
    final deletedWhIds = <int>{
      for (final r in allWhRows)
        if ('${r['deleted_at'] ?? ''}'.trim().isNotEmpty &&
            (r['id'] as num?)?.toInt() != null)
          (r['id'] as num).toInt(),
    };
    for (final tbl in const ['transactions', 'transaction_items', 'stock_moves', 'warehouse_stocks']) {
      try {
        final orphans = await db.rawQuery(
          'SELECT DISTINCT warehouse_id FROM $tbl WHERE workspace_id = ? AND warehouse_id IS NOT NULL AND warehouse_id > 0',
          [ws],
        );
        for (final r in orphans) {
          final wid = (r['warehouse_id'] as num?)?.toInt() ?? 0;
          if (wid <= 0 || wid == canonicalId || activeRealIds.contains(wid)) continue;
          if (wid <= 1000 || deletedWhIds.contains(wid) || !existingWhIds.contains(wid)) {
            targetIds.add(wid);
          }
        }
      } catch (e) {
        debugPrint('consolidateLegacyMainWarehouse scan($tbl) warning: $e');
      }
    }

    for (final oldWhId in targetIds) {
      // ب) نقل المراجع في الجداول المالية والمخزنية
      for (final tbl in const ['transactions', 'transaction_items']) {
        try {
          await db.update(
            tbl,
            {'warehouse_id': canonicalId},
            where: 'warehouse_id = ? AND workspace_id = ?',
            whereArgs: [oldWhId, ws],
          );
        } catch (e) {
          debugPrint('consolidateLegacyMainWarehouse update($tbl) warning: $e');
        }
      }
      try {
        await runWithStockMoveResetAllowed(db, () async {
          await db.update(
            'stock_moves',
            {'warehouse_id': canonicalId},
            where: 'warehouse_id = ? AND workspace_id = ?',
            whereArgs: [oldWhId, ws],
          );
        });
      } catch (e) {
        debugPrint('consolidateLegacyMainWarehouse update(stock_moves) warning: $e');
      }
      try {
        await db.update(
          'warehouse_transfers',
          {'from_warehouse_id': canonicalId},
          where: 'from_warehouse_id = ? AND workspace_id = ?',
          whereArgs: [oldWhId, ws],
        );
        await db.update(
          'warehouse_transfers',
          {'to_warehouse_id': canonicalId},
          where: 'to_warehouse_id = ? AND workspace_id = ?',
          whereArgs: [oldWhId, ws],
        );
      } catch (e) {
        debugPrint('consolidateLegacyMainWarehouse update(warehouse_transfers) warning: $e');
      }

      // ج) دمج صفوف warehouse_stocks بأمان دون فقدان أو تكرار
      try {
        final oldStocks = await db.query(
          'warehouse_stocks',
          where: 'workspace_id = ? AND warehouse_id = ?',
          whereArgs: [ws, oldWhId],
        );
        for (final os in oldStocks) {
          final oldRowId = os['id'];
          final itemId = os['item_id'];
          if (itemId == null) continue;
          final existingCanon = await db.query(
            'warehouse_stocks',
            where: 'workspace_id = ? AND warehouse_id = ? AND item_id = ?',
            whereArgs: [ws, canonicalId, itemId],
            limit: 1,
          );
          if (existingCanon.isEmpty) {
            await db.update(
              'warehouse_stocks',
              {'warehouse_id': canonicalId, 'updated_at': nowIso},
              where: 'id = ?',
              whereArgs: [oldRowId],
            );
          } else {
            final canonRow = existingCanon.first;
            final oldUpd = '${os['updated_at'] ?? ''}'.trim();
            final canonUpd = '${canonRow['updated_at'] ?? ''}'.trim();
            final oldQty = (os['quantity'] as num?)?.toDouble() ?? 0.0;
            final canonQty = (canonRow['quantity'] as num?)?.toDouble() ?? 0.0;
            bool preferOld = false;
            if (oldUpd.isNotEmpty && canonUpd.isNotEmpty) {
              preferOld = oldUpd.compareTo(canonUpd) > 0;
            } else if (oldUpd.isNotEmpty && canonUpd.isEmpty) {
              preferOld = true;
            } else if (oldQty != 0 && canonQty == 0) {
              preferOld = true;
            }
            if (preferOld) {
              // عند التساوي نتحقق منitems.quantity لحماية الرصيد الحقيقي من التصفير
              double chosenQty = oldQty;
              if (oldQty == 0 && canonQty != 0) {
                try {
                  final iRows = await db.query(
                    'items',
                    columns: const ['quantity'],
                    where: 'id = ?',
                    whereArgs: [itemId],
                    limit: 1,
                  );
                  if (iRows.isNotEmpty) {
                    final iq = (iRows.first['quantity'] as num?)?.toDouble() ?? 0.0;
                    if (iq != 0) chosenQty = canonQty;
                  }
                } catch (e) {
                  debugPrint('consolidateLegacyMainWarehouse item qty check: $e');
                }
              }
              await db.update(
                'warehouse_stocks',
                {
                  'quantity': chosenQty,
                  'min_quantity': os['min_quantity'] ?? canonRow['min_quantity'] ?? 0,
                  'updated_at': oldUpd.isNotEmpty ? oldUpd : nowIso,
                },
                where: 'id = ?',
                whereArgs: [canonRow['id']],
              );
            }
            await db.delete(
              'warehouse_stocks',
              where: 'id = ?',
              whereArgs: [oldRowId],
            );
          }
        }
      } catch (e) {
        debugPrint('consolidateLegacyMainWarehouse merge(warehouse_stocks) warning: $e');
      }

      // ب.2) تحديث إعدادات المخزن الافتراضي
      for (final sk in const [
        'accounting.defaultWarehouseId',
        'warehouse.defaultId',
        'default_warehouse_id',
      ]) {
        try {
          await db.update(
            'settings',
            {'value': '$canonicalId'},
            where: 'key = ? AND TRIM(value) = ?',
            whereArgs: [sk, '$oldWhId'],
          );
        } catch (e) {
          debugPrint('consolidateLegacyMainWarehouse settings($sk) warning: $e');
        }
      }

      // د) تعطيل/حذف المخزن القديم ناعماً حتى لا يُختار مستقبلاً
      if (legacyWhIds.contains(oldWhId)) {
        await db.update(
          'warehouses',
          {
            'active': 0,
            'is_default': 0,
            'deleted_at': nowIso,
            'updated_at': nowIso,
          },
          where: 'id = ? AND workspace_id = ?',
          whereArgs: [oldWhId, ws],
        );
      }
    }

    if (targetIds.isNotEmpty) {
      await _recordLegacyIds(db, 'legacy_main_wh_ids:$ws', targetIds);
    }

    // هـ) التأكد من وجود مخزن افتراضي رئيسي واحد على الأقل عند عدم تعيين أي مخزن افتراضي نشط
    var effectiveSingleWhId = canonicalId;
    try {
      final postWhs = await db.query(
        'warehouses',
        columns: const ['id', 'is_default', 'active'],
        where: "workspace_id = ? AND COALESCE(deleted_at, '') = ''",
        whereArgs: [ws],
        orderBy: 'is_default DESC, id ASC',
      );
      if (postWhs.isNotEmpty) {
        final hasActiveDefault = postWhs.any(
          (w) =>
              ((w['is_default'] as num?)?.toInt() ?? 0) == 1 &&
              ((w['active'] as num?)?.toInt() ?? 1) == 1,
        );
        if (!hasActiveDefault) {
          final targetDefId = postWhs.any(
                  (w) => (w['id'] as num?)?.toInt() == canonicalId)
              ? canonicalId
              : (postWhs.first['id'] as num).toInt();
          await db.update(
            'warehouses',
            {'is_default': 1, 'active': 1, 'updated_at': nowIso},
            where: 'id = ? AND workspace_id = ?',
            whereArgs: [targetDefId, ws],
          );
        }
        if (postWhs.length == 1) {
          effectiveSingleWhId = (postWhs.first['id'] as num).toInt();
        }
      }
    } catch (e) {
      debugPrint('consolidateLegacyMainWarehouse default repair warning: $e');
    }

    // و) ضمان وجود صف warehouse_stocks لكل صنف نشط على المخزن الحتمي
    try {
      await db.rawInsert(
        '''
        INSERT OR IGNORE INTO warehouse_stocks (workspace_id, warehouse_id, item_id, quantity, min_quantity, updated_at)
        SELECT COALESCE(NULLIF(TRIM(workspace_id), ''), ?), ?, id, quantity, min_quantity, ?
        FROM items
        WHERE COALESCE(deleted_at, '') = ''
          AND COALESCE(is_deleted, 0) = 0
          AND COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ?
          AND id NOT IN (
            SELECT DISTINCT item_id FROM warehouse_stocks
            WHERE workspace_id = ? AND warehouse_id = ?
          )
        ''',
        [ws, effectiveSingleWhId, nowIso, ws, ws, ws, effectiveSingleWhId],
      );

      // ز) في وضع المخزن الواحد، مطابقة أي انحراف قديم في warehouse_stocks مع items.quantity
      // لحماية نقطة البيع من تحوّل الرصيد الموجب إلى سالب عند أول عملية بيع.
      final activeWhCountRows = await db.query(
        'warehouses',
        columns: const ['id'],
        where: "workspace_id = ? AND COALESCE(deleted_at, '') = ''",
        whereArgs: [ws],
      );
      if (activeWhCountRows.length == 1) {
        final singleWhId = (activeWhCountRows.first['id'] as num).toInt();
        final driftedRows = await db.rawQuery(
          '''
          SELECT ws.id AS ws_id, i.quantity AS item_qty
          FROM warehouse_stocks ws
          INNER JOIN items i ON i.id = ws.item_id
          WHERE ws.workspace_id = ?
            AND ws.warehouse_id = ?
            AND COALESCE(i.deleted_at, '') = ''
            AND COALESCE(i.is_deleted, 0) = 0
            AND COALESCE(NULLIF(TRIM(i.workspace_id), ''), ?) = ?
            AND ABS(COALESCE(ws.quantity, 0) - COALESCE(i.quantity, 0)) > 0.0001
          ''',
          [ws, singleWhId, ws, ws],
        );
        for (final dr in driftedRows) {
          await db.update(
            'warehouse_stocks',
            {
              'quantity': ((dr['item_qty'] as num?) ?? 0.0).toDouble(),
              'updated_at': nowIso,
            },
            where: 'id = ?',
            whereArgs: [dr['ws_id']],
          );
        }
      }
    } catch (e) {
      debugPrint('consolidateLegacyMainWarehouse backfill warning: $e');
    }

    return canonicalId;
  }

  /// دالة ترحيل حتمية موحّدة (idempotent) للصندوق الرئيسي على أجهزة المالك والأعضاء:
  /// تعالج أي صندوق رئيسي قديم (`id IN (1,2,3)` / `is_main = 1` / `kind = 'main'`) بمعرف غير حتمي
  /// عبر `transactions`, `vouchers`, `cashbox_moves`, `work_shifts`, `employee_ledger`, و`settings`.
  static Future<int?> consolidateLegacyMainCashbox(
    DatabaseExecutor db, {
    required String workspaceId,
    bool allowCreateCanonical = true,
  }) async {
    final ws = workspaceId.trim().isEmpty
        ? defaultWorkspaceIdConst
        : workspaceId.trim();
    final canonicalId = canonicalMainCashboxIdForWorkspace(ws);
    final nowIso = DateTime.now().toIso8601String();
    final isMember = await isMemberWorkspace(db);

    try {
      await db.update(
        'cashboxes',
        {'workspace_id': ws},
        where: "COALESCE(TRIM(workspace_id), '') = ''",
      );
    } catch (e) {
      debugPrint('consolidateLegacyMainCashbox normalize blank ws warning: $e');
    }
    final allCbRows = await db.query(
      'cashboxes',
      where: 'workspace_id = ?',
      whereArgs: [ws],
    );
    final hasCanonical = allCbRows.any(
      (r) =>
          (r['id'] as num?)?.toInt() == canonicalId &&
          '${r['deleted_at'] ?? ''}'.trim().isEmpty,
    );
    String defCur = 'YER';
    try {
      final stRows = await db.query(
        'settings',
        columns: const ['value'],
        where: "key = 'defaultCurrency'",
        limit: 1,
      );
      if (stRows.isNotEmpty) {
        final v = '${stRows.first['value'] ?? ''}'.trim();
        if (v.isNotEmpty) defCur = v;
      }
    } catch (e) {
      debugPrint('consolidateLegacyMainCashbox currency lookup warning: $e');
    }

    final legacyCbIds = <int>{};
    final activeLegacyCbIds = <int>{};
    var legacyOpeningToTransfer = 0.0;
    for (final r in allCbRows) {
      final id = (r['id'] as num?)?.toInt() ?? 0;
      if (id <= 0 || id == canonicalId) continue;
      final isMain = ((r['is_main'] as num?)?.toInt() ?? 0) == 1;
      final kind = '${r['kind'] ?? ''}'.trim().toLowerCase();
      final name = '${r['name'] ?? ''}'.trim();
      final isLegacyMain = isMain ||
          kind == 'main' ||
          (id <= 1000 &&
              (name == 'الصندوق الرئيسي' || name.contains('رئيسي')));
      if (isLegacyMain) {
        legacyCbIds.add(id);
        final c = '${r['currency'] ?? ''}'.trim();
        if (c.isNotEmpty) defCur = c;
        if ('${r['deleted_at'] ?? ''}'.trim().isEmpty) {
          activeLegacyCbIds.add(id);
          final ob = ((r['opening_balance'] as num?) ?? 0.0).toDouble();
          if (ob.isFinite && ob != 0.0) {
            legacyOpeningToTransfer += ob;
          }
        }
      }
    }

    final previouslyMigrated = await legacyMainCashboxIds(db, ws);
    final targetIds = <int>{...legacyCbIds, ...previouslyMigrated}
      ..remove(canonicalId);

    final existingCanonRows = await db.query(
      'cashboxes',
      columns: const ['id', 'opening_balance', 'deleted_at'],
      where: 'id = ? AND workspace_id = ?',
      whereArgs: [canonicalId, ws],
      limit: 1,
    );

    if (existingCanonRows.isEmpty &&
        (legacyCbIds.isNotEmpty || (allowCreateCanonical && !isMember))) {
      await db.insert(
        'cashboxes',
        {
          'id': canonicalId,
          'workspace_id': ws,
          'name': 'الصندوق الرئيسي',
          'kind': 'main',
          'currency': defCur,
          'opening_balance': legacyOpeningToTransfer,
          'is_main': 1,
          'active': 1,
          'deleted_at': '',
          'created_at': nowIso,
          'updated_at': nowIso,
        },
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );
    } else if (existingCanonRows.isNotEmpty &&
        (hasCanonical ||
            legacyCbIds.isNotEmpty ||
            (allowCreateCanonical && !isMember))) {
      final curCanonOpen =
          ((existingCanonRows.first['opening_balance'] as num?) ?? 0.0)
              .toDouble();
      final nextCanonOpen = (curCanonOpen.isFinite ? curCanonOpen : 0.0) +
          legacyOpeningToTransfer;
      final canonUpdate = <String, Object?>{
        'kind': 'main',
        'is_main': 1,
        'active': 1,
        'deleted_at': '',
        if (legacyOpeningToTransfer != 0.0) ...{
          'opening_balance': nextCanonOpen,
          'updated_at': nowIso,
        },
      };
      await db.update(
        'cashboxes',
        canonUpdate,
        where: 'id = ? AND workspace_id = ?',
        whereArgs: [canonicalId, ws],
      );
    }

    final canonCheck = await db.query(
      'cashboxes',
      columns: const ['id'],
      where: "id = ? AND workspace_id = ? AND COALESCE(deleted_at, '') = ''",
      whereArgs: [canonicalId, ws],
      limit: 1,
    );
    if (canonCheck.isEmpty) {
      return legacyCbIds.isNotEmpty ? legacyCbIds.first : null;
    }

    final activeRealIds = <int>{
      for (final r in allCbRows)
        if ('${r['deleted_at'] ?? ''}'.trim().isEmpty &&
            !legacyCbIds.contains((r['id'] as num?)?.toInt() ?? 0))
          (r['id'] as num?)?.toInt() ?? 0,
    }..remove(0);

    for (final tbl in const [
      'transactions',
      'vouchers',
      'cashbox_moves',
      'work_shifts',
      'employee_ledger',
    ]) {
      try {
        final orphans = await db.rawQuery(
          "SELECT DISTINCT cashbox_id FROM $tbl WHERE COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ? AND cashbox_id IS NOT NULL AND cashbox_id > 0 AND cashbox_id <= 1000",
          [ws, ws],
        );
        for (final r in orphans) {
          final cid = (r['cashbox_id'] as num?)?.toInt() ?? 0;
          if (cid > 0 && cid != canonicalId && !activeRealIds.contains(cid)) {
            targetIds.add(cid);
          }
        }
      } catch (e) {
        debugPrint('consolidateLegacyMainCashbox scan($tbl) warning: $e');
      }
    }

    for (final oldCbId in targetIds) {
      for (final tbl in const [
        'transactions',
        'vouchers',
        'cashbox_moves',
        'work_shifts',
        'employee_ledger',
      ]) {
        try {
          await db.update(
            tbl,
            {'cashbox_id': canonicalId, 'workspace_id': ws},
            where: "cashbox_id = ? AND COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ?",
            whereArgs: [oldCbId, ws, ws],
          );
        } catch (e) {
          debugPrint('consolidateLegacyMainCashbox update($tbl) warning: $e');
        }
      }
      for (final sk in const [
        'accounting.defaultCashboxId',
        'default_cashbox_id',
      ]) {
        try {
          await db.update(
            'settings',
            {'value': '$canonicalId'},
            where: 'key = ? AND TRIM(value) = ?',
            whereArgs: [sk, '$oldCbId'],
          );
        } catch (e) {
          debugPrint('consolidateLegacyMainCashbox settings($sk) warning: $e');
        }
      }
      if (activeLegacyCbIds.contains(oldCbId)) {
        await db.update(
          'cashboxes',
          {
            'active': 0,
            'is_main': 0,
            'deleted_at': nowIso,
            'updated_at': nowIso,
          },
          where: "id = ? AND workspace_id = ? AND COALESCE(deleted_at, '') = ''",
          whereArgs: [oldCbId, ws],
        );
      }
    }
    try {
      await db.update(
        'cashbox_moves',
        {'workspace_id': ws},
        where: "cashbox_id = ? AND COALESCE(TRIM(workspace_id), '') = ''",
        whereArgs: [canonicalId],
      );
    } catch (e) {
      debugPrint('consolidateLegacyMainCashbox normalize blank move ws warning: $e');
    }

    if (targetIds.isNotEmpty) {
      await _recordLegacyIds(db, 'legacy_main_cb_ids:$ws', targetIds);
    }

    return canonicalId;
  }

  /// يتحقق داخل قاعدة البيانات هل يعمل الجهاز حالياً كعضو (`workspaceMode == 'member'`).
  /// يُستخدم لمنع أجهزة الأعضاء من إنشاء أي مخزن رئيسي محلي عشوائي.
  static Future<bool> isMemberWorkspace(DatabaseExecutor db) async {
    try {
      final rows = await db.query(
        'sync_meta',
        columns: const ['value'],
        where: "key = 'workspaceMode'",
        limit: 1,
      );
      if (rows.isNotEmpty) {
        final mode = '${rows.first['value'] ?? ''}'.trim().toLowerCase();
        return mode == 'member';
      }
    } catch (e) {
      debugPrint('isMemberWorkspace lookup warning: $e');
    }
    return false;
  }

  /// مفتاح داخلي مؤقت في `sync_meta` يُسمح عبره حصرياً بمسح أو استعادة أو ترميم جدول `stock_moves`.
  static const String kAllowStockMoveResetMetaKey =
      '__allow_stock_move_system_reset';

  /// تنفيذ عملية مسح/استعادة نظامية مسموح لها مؤقتاً بتجاوز قيد عدم التعديل على `stock_moves`.
  static Future<T> runWithStockMoveResetAllowed<T>(
    DatabaseExecutor db,
    Future<T> Function() action,
  ) async {
    String? prevValue;
    var hadSyncMeta = true;
    try {
      final rows = await db.query(
        'sync_meta',
        columns: const ['value'],
        where: 'key = ?',
        whereArgs: const [kAllowStockMoveResetMetaKey],
        limit: 1,
      );
      if (rows.isNotEmpty) {
        prevValue = '${rows.first['value'] ?? ''}';
      }
      await db.insert(
        'sync_meta',
        {'key': kAllowStockMoveResetMetaKey, 'value': '1'},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    } catch (_) {
      hadSyncMeta = false;
    }
    try {
      return await action();
    } finally {
      if (hadSyncMeta) {
        try {
          if (prevValue != null) {
            await db.insert(
              'sync_meta',
              {'key': kAllowStockMoveResetMetaKey, 'value': prevValue},
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
          } else {
            await db.delete(
              'sync_meta',
              where: 'key = ?',
              whereArgs: const [kAllowStockMoveResetMetaKey],
            );
          }
        } catch (_) {}
      }
    }
  }

  static int get schemaVersion => _version;
  static bool get hasOpenDatabase => _db != null && _db!.isOpen;

  /// ضمان وجود سجل المنشأة الأب في جدول `workspaces` محلياً قبل إدراج أي سجلات
  /// فرعية مرتبطة به (مثل `devices` أو الأعضاء أو الأصناف) لمنع خطأ
  /// `FOREIGN KEY constraint failed (code 787)`.
  static Future<void> ensureWorkspaceRow(
    DatabaseExecutor db,
    String? workspaceId, {
    String name = 'متجري',
  }) async {
    final ws = (workspaceId ?? '').trim();
    final targetId = ws.isEmpty ? defaultWorkspaceIdConst : ws;
    final now = DateTime.now().toIso8601String();
    try {
      await db.insert(
        'workspaces',
        {
          'id': targetId,
          'name': name.trim().isEmpty ? 'متجري' : name.trim(),
          'owner_google_id': '',
          'owner_email': '',
          'owner_name': '',
          'created_at': now,
          'updated_at': now,
        },
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );
    } catch (_) {}
  }

  /// معرف مساحة العمل النشطة المرتبطة بملف قاعدة البيانات الحالية.
  static String get activeWorkspaceId => _activeWorkspaceId;

  /// استعادة معرف مساحة العمل النشطة من التخزين الدائم قبل فتح الاتصال.
  static Future<String> restoreActiveWorkspace() async {
    if (_isTestOverride) return _activeWorkspaceId;
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = (prefs.getString(kPrefActiveWorkspaceId) ?? '').trim();
      if (saved.isNotEmpty && saved != defaultWorkspaceIdConst) {
        _activeWorkspaceId = saved;
        return saved;
      }
    } catch (_) {}
    return _activeWorkspaceId;
  }

  /// اسم ملف قاعدة البيانات المحلية المرتبط بمعرف مساحة العمل:
  /// `nexora_${workspaceId}.db` للمنشآت المرتبطة، أو `nexora.db` للوضع المستقل.
  static String dbFileNameFor(String? workspaceId) {
    final trimmed = (workspaceId ?? '').trim();
    if (trimmed.isEmpty || trimmed == defaultWorkspaceIdConst) {
      return 'nexora.db';
    }
    final safe = trimmed.replaceAll(RegExp(r'[^a-zA-Z0-9_\-]'), '_');
    return 'nexora_$safe.db';
  }

  /// حقن قاعدة في الذاكرة للاختبارات.
  static void overrideForTest(Database db) {
    _db = db;
    _opening = null;
    _isTestOverride = true;
  }

  Future<Database> get database {
    if (_db != null) {
      if (_db!.isOpen) return Future.value(_db!);
      if (!_isTestOverride) {
        _db = null;
        _opening = null;
      } else {
        return Future.value(_db!);
      }
    }
    if (_opening != null) return _opening!;
    if (_activeWorkspaceId == defaultWorkspaceIdConst && !_isTestOverride) {
      _opening = () async {
        try {
          final prefs = await SharedPreferences.getInstance();
          final saved = (prefs.getString(kPrefActiveWorkspaceId) ?? '').trim();
          if (saved.isNotEmpty && saved != defaultWorkspaceIdConst) {
            _activeWorkspaceId = saved;
          }
        } catch (_) {}
        try {
          final db = await _openDb(_activeWorkspaceId);
          _db = db;
          return db;
        } catch (e, st) {
          _opening = null;
          Error.throwWithStackTrace(e, st);
        }
      }();
      return _opening!;
    }
    return _opening ??= _openDb(_activeWorkspaceId).then((db) {
      _db = db;
      return db;
    }, onError: (Object e, StackTrace st) {
      _opening = null;
      Error.throwWithStackTrace(e, st);
    });
  }

  /// التبديل إلى قاعدة بيانات مساحة عمل محددة (`nexora_${workspaceId}.db`).
  /// يغلق الاتصال الحالي (إن لم يكن حقناً اختبارياً في الذاكرة) ويفتح القاعدة الخاصة بالمنشأة.
  Future<Database?> openForWorkspace(String? workspaceId) async {
    final targetWs = (workspaceId == null || workspaceId.trim().isEmpty)
        ? defaultWorkspaceIdConst
        : workspaceId.trim();
    if (_isTestOverride && _db != null) {
      _activeWorkspaceId = targetWs;
      if (targetWs != defaultWorkspaceIdConst && _db!.isOpen) {
        await ensureWorkspaceRow(_db!, targetWs);
      }
      return _db!;
    }
    // حفظ المنشأة في SharedPreferences لضمان استمرارية فتحها عند إغلاق التطبيق وإعادة تشغيله
    try {
      final prefs = await SharedPreferences.getInstance();
      if (targetWs == defaultWorkspaceIdConst) {
        await prefs.remove(kPrefActiveWorkspaceId);
      } else {
        await prefs.setString(kPrefActiveWorkspaceId, targetWs);
      }
    } catch (_) {}

    if (_db != null && _activeWorkspaceId == targetWs && _db!.isOpen) {
      return _db!;
    }
    final hadOpenDb = _db != null || _opening != null;
    await close();
    await _preserveDefaultDbWorkspaceIfNeeded();
    _activeWorkspaceId = targetWs;
    if (!hadOpenDb) {
      return null;
    }
    return database;
  }

  /// إذا كانت القاعدة الافتراضية (`nexora.db`) تحتوي على منشأة مُعدّة (`sync.workspaceId != default`)
  /// ولم يُنشأ لها ملف معزول `nexora_${legacyWs}.db` بعد، ننسخها فوراً لملفها الخاص حتى لا تضيع عند التبديل.
  Future<void> _preserveDefaultDbWorkspaceIfNeeded() async {
    if (_isTestOverride) return;
    try {
      final dir = await databaseDirectory();
      final legacyPath = p.join(dir, 'nexora.db');
      if (!File(legacyPath).existsSync()) return;
      final tmpDb = await openDatabase(legacyPath);
      String legacyWs = '';
      try {
        final rows = await tmpDb.query(
          'settings',
          columns: ['value'],
          where: 'key = ?',
          whereArgs: ['sync.workspaceId'],
          limit: 1,
        );
        if (rows.isNotEmpty) {
          legacyWs = '${rows.first['value'] ?? ''}'.trim();
        }
        if (legacyWs.isNotEmpty && legacyWs != defaultWorkspaceIdConst) {
          final wsFileName = dbFileNameFor(legacyWs);
          final wsTargetPath = p.join(dir, wsFileName);
          if (!File(wsTargetPath).existsSync()) {
            final escapedTarget = wsTargetPath.replaceAll("'", "''");
            try {
              await tmpDb.execute("VACUUM INTO '$escapedTarget'");
            } catch (_) {
              // fallback آمن: دمج WAL بالكامل قبل النسخ الذري للملف الرئيسي فقط
              try {
                await tmpDb.rawQuery('PRAGMA wal_checkpoint(TRUNCATE)');
              } catch (_) {}
              await tmpDb.close();
              final tempCopyPath = '$wsTargetPath.tmp';
              await File(legacyPath).copy(tempCopyPath);
              await File(tempCopyPath).rename(wsTargetPath);
              return;
            }
          }
        }
      } catch (_) {
      } finally {
        if (tmpDb.isOpen) {
          await tmpDb.close();
        }
      }
    } catch (_) {}
  }

  /// فحص كافة ملفات قواعد البيانات المعزولة (`nexora_*.db`) الموجودة على الجهاز
  /// واستخراج بيانات المنشآت المحفوظة محلياً (الاسم التجاري، البريد، العملة، عدد الحسابات).
  Future<List<Map<String, String>>> scanWorkspaceDatabasesOnDisk() async {
    if (_isTestOverride) return const [];
    final results = <Map<String, String>>[];
    try {
      await _preserveDefaultDbWorkspaceIfNeeded();
      final dirPath = await databaseDirectory();
      final dir = Directory(dirPath);
      if (!dir.existsSync()) return const [];

      final files = dir
          .listSync()
          .whereType<File>()
          .where((f) {
            final base = p.basename(f.path);
            return base.startsWith('nexora_') && base.endsWith('.db');
          })
          .toList();

      for (final file in files) {
        final base = p.basename(file.path);
        final rawWs = base.substring('nexora_'.length, base.length - '.db'.length).trim();
        if (rawWs.isEmpty || rawWs == defaultWorkspaceIdConst) continue;

        Database? inspectDb;
        bool shouldClose = false;
        try {
          if (_db != null &&
              _db!.isOpen &&
              (_activeWorkspaceId == rawWs || p.equals(_db!.path, file.path))) {
            inspectDb = _db;
            shouldClose = false;
          } else {
            inspectDb = await openDatabase(file.path, readOnly: true);
            shouldClose = true;
          }

          final stRows = await inspectDb!.query('settings');
          final st = <String, String>{};
          for (final r in stRows) {
            final k = '${r['key'] ?? ''}'.trim();
            final v = '${r['value'] ?? ''}'.trim();
            if (k.isNotEmpty) st[k] = v;
          }

          // منع ظهور المنشآت التي انضم إليها الجهاز كـ «عضو» أو طُرد منها في قائمة الدخول السريع
          bool isMemberOrRevoked = false;
          try {
            final metaRows = await inspectDb.query(
              'sync_meta',
              where: "key IN ('workspaceMode', 'selfRevoked')",
            );
            for (final mr in metaRows) {
              final mk = '${mr['key'] ?? ''}'.trim();
              final mv = '${mr['value'] ?? ''}'.trim().toLowerCase();
              if (mk == 'workspaceMode' && mv == 'member') {
                isMemberOrRevoked = true;
              }
              if (mk == 'selfRevoked' && mv == '1') {
                isMemberOrRevoked = true;
              }
            }
          } catch (_) {}
          if (isMemberOrRevoked) {
            continue;
          }

          String wsId = (st['sync.workspaceId'] ?? rawWs).trim();
          if (wsId.isEmpty || wsId == defaultWorkspaceIdConst) wsId = rawWs;

          String storeName = (st['businessName'] ?? '').trim();
          String ownerEmail = (st['account.email'] ??
                  st['email'] ??
                  st['account.lastOwnerEmail'] ??
                  '')
              .trim()
              .toLowerCase();
          String ownerUid =
              (st['account.uid'] ?? st['account.lastOwnerUid'] ?? '').trim();
          String ownerName =
              (st['account.name'] ?? st['sync.deviceName'] ?? '').trim();

          try {
            final wsRows = await inspectDb.query('workspaces', limit: 5);
            for (final wr in wsRows) {
              final wName = '${wr['name'] ?? ''}'.trim();
              final wEmail = '${wr['owner_email'] ?? ''}'.trim().toLowerCase();
              final wUid = '${wr['owner_google_id'] ?? ''}'.trim();
              final wOwnerName = '${wr['owner_name'] ?? ''}'.trim();
              if (storeName.isEmpty &&
                  wName.isNotEmpty &&
                  wName != 'متجري' &&
                  wName != 'منشأتي') {
                storeName = wName;
              }
              if (ownerEmail.isEmpty && wEmail.isNotEmpty) {
                ownerEmail = wEmail;
              }
              if (ownerUid.isEmpty && wUid.isNotEmpty) {
                ownerUid = wUid;
              }
              if (ownerName.isEmpty && wOwnerName.isNotEmpty) {
                ownerName = wOwnerName;
              }
            }
          } catch (_) {}

          int accountsCount = 0;
          try {
            final cRows = await inspectDb.rawQuery(
                "SELECT COUNT(*) AS c FROM accounts WHERE COALESCE(deleted_at,'') = ''");
            if (cRows.isNotEmpty) {
              accountsCount =
                  int.tryParse('${cRows.first['c'] ?? 0}') ?? 0;
            }
          } catch (_) {}

          final hasRealStoreName = storeName.isNotEmpty &&
              storeName != 'متجري' &&
              storeName != 'منشأتي' &&
              !storeName.startsWith('منشأة (');
          final isConfigured = hasRealStoreName || accountsCount > 0;

          if (isConfigured) {
            results.add({
              'workspaceId': wsId,
              'storeName': storeName.isEmpty ? 'منشأة ($wsId)' : storeName,
              'ownerEmail': ownerEmail,
              'ownerUid': ownerUid,
              'ownerName': ownerName,
              'businessActivity': (st['businessActivity'] ?? '').trim(),
              'defaultCurrency': (st['defaultCurrency'] ?? 'YER').trim().isEmpty
                  ? 'YER'
                  : (st['defaultCurrency'] ?? 'YER').trim(),
              'phone': (st['phone'] ?? st['whatsapp'] ?? '').trim(),
              'passwordHash': (st['password_hash'] ?? '').trim().isNotEmpty
                  ? (st['password_hash'] ?? '').trim()
                  : (st['account.passwordHash'] ?? '').trim(),
              'accountsCount': '$accountsCount',
              'hasCompletedOnboarding':
                  (st['has_completed_onboarding'] ?? st['onboardingCompleted'] ?? '0')
                      .trim(),
            });
          }
        } catch (_) {
        } finally {
          if (shouldClose && inspectDb != null) {
            try {
              await inspectDb.close();
            } catch (_) {}
          }
        }
      }
    } catch (_) {}
    return results;
  }

  /// حذف ملف قاعدة بيانات منشأة معينة من القرص (يُستخدم عند طرد العضو أو خروجه من منشأة لا يملكها).
  Future<void> deleteWorkspaceDatabaseFile(String workspaceId) async {
    final clean = workspaceId.trim();
    if (clean.isEmpty || clean == defaultWorkspaceIdConst) return;
    if (_isTestOverride || Platform.environment.containsKey('FLUTTER_TEST')) {
      return;
    }
    try {
      if (_db != null && _activeWorkspaceId == clean) {
        try {
          if (_db!.isOpen) await _db!.close();
        } catch (_) {}
        _db = null;
        _opening = null;
      }
      final dirPath = await databaseDirectory();
      final dbPath = p.join(dirPath, dbFileNameFor(clean));
      for (final suffix in const ['', '-wal', '-shm']) {
        final f = File('$dbPath$suffix');
        if (await f.exists()) {
          await f.delete();
        }
      }
    } catch (_) {}
  }

  /// إغلاق اتصال قاعدة البيانات المحلية وتصفير معرف مساحة العمل المخزن محلياً
  /// عند تسجيل الخروج أو تبديل حساب البريد الإلكتروني.
  Future<void> closeAndResetWorkspace() async {
    if (_isTestOverride && _db != null) {
      _activeWorkspaceId = defaultWorkspaceIdConst;
      return;
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(kPrefActiveWorkspaceId);
    } catch (_) {}
    try {
      await close();
    } catch (_) {}
    _activeWorkspaceId = defaultWorkspaceIdConst;
  }

  Future<Database> _openDb([String? workspaceId]) async {
    final dir = await databaseDirectory();
    final effectiveWs = (workspaceId ?? _activeWorkspaceId).trim();
    final fileName = dbFileNameFor(effectiveWs);
    final targetPath = p.join(dir, fileName);

    // إذا كنا نفتح ملف منشأة معزول (`nexora_${ws}.db`) لأول مرة، وكانت المنشأة
    // قد أُنشئت أصلاً في القاعدة الافتراضية (`nexora.db`) قبل التبديل، ننسخ القاعدة
    // الافتراضية إليها حتى لا تضيع بيانات المنشأة الأولى أو حالة اشتراكها المدفوع.
    if (effectiveWs.isNotEmpty &&
        effectiveWs != defaultWorkspaceIdConst &&
        !File(targetPath).existsSync()) {
      await _preserveDefaultDbWorkspaceIfNeeded();
    }

    var schemaJustMigrated = false;
    return openDatabase(
      targetPath,
      version: _version,
      onConfigure: (db) async {
        await db.execute('PRAGMA foreign_keys = ON');
        try {
          await db.rawQuery('PRAGMA journal_mode = WAL');
        } catch (_) {}
        try {
          await db.execute('PRAGMA synchronous = NORMAL');
        } catch (_) {}
        try {
          await db.rawQuery('PRAGMA busy_timeout = 5000');
        } catch (_) {}
      },
      onCreate: (db, v) async {
        schemaJustMigrated = true;
        await createSchema(db);
      },
      onUpgrade: (db, from, to) async {
        schemaJustMigrated = true;
        await _migrate(db, from, to);
      },
      onOpen: (db) async {
        // تحقق فعلياً من وجود جدولي operations و sync_queue في sqlite_master
        // قبل الوثوق بمفتاح schema_ensured_v (لأن sqflite على أندرويد يتجاهل
        // الجمل المتعددة في db.execute إن لم تقسم منفصلة).
        var coreSyncTablesExist = false;
        try {
          final tblRows = await db.rawQuery(
            "SELECT name FROM sqlite_master WHERE type='table' AND name IN ('operations', 'sync_queue')",
          );
          final foundNames =
              tblRows.map((r) => '${r['name'] ?? ''}'.trim()).toSet();
          coreSyncTablesExist =
              foundNames.contains('operations') &&
              foundNames.contains('sync_queue');
        } catch (_) {
          coreSyncTablesExist = false;
        }

        if (!coreSyncTablesExist) {
          await _ensureCoreSyncTables(db);
          await ensureFullSchema(db);
        } else if (!schemaJustMigrated) {
          var alreadyEnsured = false;
          try {
            final rows = await db.query(
              'sync_meta',
              columns: ['value'],
              where: 'key = ?',
              whereArgs: ['schema_ensured_v'],
              limit: 1,
            );
            alreadyEnsured =
                rows.isNotEmpty && '${rows.first['value']}' == '$_version';
          } catch (_) {
            alreadyEnsured = false;
          }
          if (!alreadyEnsured) {
            await _ensureCoreSyncTables(db);
            await ensureFullSchema(db);
          }
        }
        if (effectiveWs.isNotEmpty && effectiveWs != defaultWorkspaceIdConst) {
          await ensureWorkspaceRow(db, effectiveWs);
        }
        // (3.98.39 / D1-D2) ترميم الأعمدة الحرجة في **كل** فتح — خارج بوابة
        // alreadyEnsured — فلا يتكرر عطل «العمود الناقص» على الأجهزة المُرقّاة.
        await ensureLatestColumns(db);
        await repairOwnerAdminStatus(db);
      },
    );
  }

  Future<void> close() async {
    final db = _db;
    _db = null;
    _opening = null;
    _isTestOverride = false;
    if (db != null && db.isOpen) {
      try {
        await db.close();
      } catch (_) {}
    }
  }

  /// استبدال ملف قاعدة البيانات المحلية بأمان بملف مستخرج من حزمة (.nexora)
  /// بعد إغلاق الاتصال وتنظيف ملفات WAL/SHM ثم إعادة فتح الاتصال وترميم المخطط.
  Future<Database> replaceDatabaseFile(
    File sourceDbFile, {
    String? workspaceId,
  }) async {
    if (!await sourceDbFile.exists()) {
      throw StateError('ملف قاعدة البيانات المستخرج غير موجود.');
    }
    Database? probeDb;
    try {
      probeDb = await databaseFactory.openDatabase(
        sourceDbFile.path,
        options: OpenDatabaseOptions(readOnly: true),
      );
      final vRows = await probeDb.rawQuery('PRAGMA user_version');
      final srcVersion = vRows.isNotEmpty
          ? ((vRows.first.values.first as num?)?.toInt() ?? 0)
          : 0;
      if (srcVersion > _version) {
        throw StateError(
          'نسخة قاعدة البيانات ($srcVersion) أحدث من إصدار التطبيق الحالي ($_version). '
          'يرجى تحديث التطبيق أولاً قبل الاستعادة.',
        );
      }
    } finally {
      if (probeDb != null && probeDb.isOpen) {
        try {
          await probeDb.close();
        } catch (_) {}
      }
    }
    final requestedWs = (workspaceId ?? '').trim();
    final targetWs =
        requestedWs.isNotEmpty ? requestedWs : _activeWorkspaceId;
    final prevWs = _activeWorkspaceId;
    String? currentPath;
    if (_db != null) {
      currentPath = _db!.path;
    }
    await close();
    if (requestedWs.isNotEmpty) {
      try {
        final prefs = await SharedPreferences.getInstance();
        if (targetWs == defaultWorkspaceIdConst) {
          await prefs.remove(kPrefActiveWorkspaceId);
        } else {
          await prefs.setString(kPrefActiveWorkspaceId, targetWs);
        }
      } catch (_) {}
    }
    _activeWorkspaceId = targetWs;
    try {
      final dir = await databaseDirectory();
      final expectedWsPath = p.join(dir, dbFileNameFor(targetWs));
      final canReuseCurrent = currentPath != null &&
          currentPath.isNotEmpty &&
          currentPath != ':memory:' &&
          !currentPath.contains('in_memory') &&
          (requestedWs.isEmpty || targetWs == prevWs) &&
          p.equals(currentPath, expectedWsPath);
      final targetPath = canReuseCurrent ? currentPath : expectedWsPath;

      // حذف ملفات الـ WAL و الـ SHM المؤقتة لمنع أي تعارض أو تلف بعد الاستبدال.
      for (final suffix in ['-wal', '-shm', '-journal']) {
        final walFile = File('$targetPath$suffix');
        if (await walFile.exists()) {
          try {
            await walFile.delete();
          } catch (_) {}
        }
      }

      final targetFile = File(targetPath);
      await targetFile.parent.create(recursive: true);
      await sourceDbFile.copy(targetPath);
      final reopened = await database;
      // [LED-H2] تنظيف طابور المزامنة المعلق ومؤشرات السحب السحابي الموروثة من النسخة المستعادة
      try {
        await reopened.delete('sync_queue',
            where: 'status IN (?, ?)', whereArgs: ['pending', 'syncing']);
        await reopened.delete('sync_meta',
            where:
                "key LIKE 'last_synced_cursor%' OR key LIKE 'lastCloudTs:%' OR key LIKE 'lastRosterPush:%'");
      } catch (_) {}
      return reopened;
    } catch (_) {
      try {
        await database;
      } catch (_) {}
      rethrow;
    }
  }

  /// إنشاء كل الجداول — مستقل ليُستخدم في الاختبارات أيضًا.
  static Future<void> createSchema(Database db) async {
    // ---------- البنية الجديدة للمزامنة ----------
    try {
      await execSchemaScript(db, createSyncSchemaSql);
    } catch (_) {}
    try {
      await _ensureCoreSyncTables(db);
    } catch (_) {}

    // ---------- الحسابات ----------
    await db.execute('''
      CREATE TABLE IF NOT EXISTS accounts (
        id              INTEGER PRIMARY KEY AUTOINCREMENT,
        workspace_id    TEXT NOT NULL DEFAULT 'default',
        name            TEXT NOT NULL,
        kind            TEXT NOT NULL DEFAULT 'customer',
        opening_balance REAL NOT NULL DEFAULT 0,
        currency        TEXT NOT NULL DEFAULT 'YER',
        phone           TEXT DEFAULT '',
        whatsapp        TEXT DEFAULT '',
        address         TEXT DEFAULT '',
        notes           TEXT DEFAULT '',
        category        TEXT DEFAULT '',
        credit_limit    REAL,
        tags            TEXT DEFAULT '',
        archived        INTEGER NOT NULL DEFAULT 0,
        image           TEXT DEFAULT '',
        notify_channel  TEXT NOT NULL DEFAULT 'whatsapp',
        is_suspended    INTEGER NOT NULL DEFAULT 0,
        suspended_at    TEXT DEFAULT '',
        suspended_reason TEXT DEFAULT '',
        suspended_by    INTEGER,
        deleted_at      TEXT DEFAULT '',
        deleted_by      INTEGER,
        restore_op_id   TEXT DEFAULT '',
        created_at      TEXT NOT NULL,
        updated_at      TEXT NOT NULL
      )''');
    await db
        .execute('CREATE INDEX IF NOT EXISTS idx_acc_kind ON accounts(kind)');
    await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_acc_arch ON accounts(archived)');
    await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_acc_del  ON accounts(deleted_at)');

    // ---------- العمليات ----------
    await db.execute('''
      CREATE TABLE IF NOT EXISTS transactions (
        id           INTEGER PRIMARY KEY AUTOINCREMENT,
        workspace_id TEXT NOT NULL DEFAULT 'default',
        account_id   INTEGER,
        account_kind TEXT DEFAULT 'customer',
        type         TEXT NOT NULL,
        amount       REAL NOT NULL CHECK (amount > 0),
        currency     TEXT NOT NULL DEFAULT 'YER',
        sign         TEXT DEFAULT '',
        from_id      INTEGER,
        to_id        INTEGER,
        rate         REAL NOT NULL DEFAULT 1,
        description  TEXT DEFAULT '',
        reference    TEXT DEFAULT '',
        notes        TEXT DEFAULT '',
        category     TEXT DEFAULT '',
        attachment   TEXT DEFAULT '',
        attachment_hash TEXT DEFAULT '',
        image        TEXT DEFAULT '',
        status       TEXT NOT NULL DEFAULT 'done',
        sync_state   TEXT NOT NULL DEFAULT 'synced',
        created_by_user_id INTEGER,
        cashier_name TEXT DEFAULT '',
        original_tx_id TEXT,
        shift_id     INTEGER,
        doc_kind     TEXT DEFAULT '',
        date         TEXT NOT NULL,
        deleted_at   TEXT DEFAULT '',
        deleted_by   INTEGER,
        restore_op_id TEXT DEFAULT '',
        created_at   TEXT NOT NULL,
        updated_at   TEXT NOT NULL,
        FOREIGN KEY (account_id) REFERENCES accounts (id) ON DELETE CASCADE,
        FOREIGN KEY (from_id)    REFERENCES accounts (id) ON DELETE CASCADE,
        FOREIGN KEY (to_id)      REFERENCES accounts (id) ON DELETE CASCADE
      )''');
    await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_tx_acc ON transactions(account_id)');
    await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_tx_date ON transactions(date)');
    await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_tx_from ON transactions(from_id)');
    await db
        .execute('CREATE INDEX IF NOT EXISTS idx_tx_to ON transactions(to_id)');
    await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_tx_del ON transactions(deleted_at)');
    // قواعد قديمة أنشأت الجدول قبل v20 بدون عمود التجزئة — أضفه (idempotent).
    await _addColumn(db, 'transactions', 'attachment_hash', "TEXT DEFAULT ''");
    await _addColumn(db, 'transactions', 'original_tx_id', 'TEXT');
    await _addColumn(db, 'transactions', 'shift_id', 'INTEGER');
    await _addColumn(db, 'transactions', 'doc_kind', "TEXT DEFAULT ''");
    await _tryCreateIndex(
      db,
      'idx_tx_original_tx_id',
      'CREATE INDEX IF NOT EXISTS idx_tx_original_tx_id ON transactions(original_tx_id)',
    );
    await _tryCreateIndex(
      db,
      'idx_tx_shift_id',
      'CREATE INDEX IF NOT EXISTS idx_tx_shift_id ON transactions(shift_id)',
    );
    await _tryCreateIndex(
      db,
      'idx_tx_doc_kind',
      'CREATE INDEX IF NOT EXISTS idx_tx_doc_kind ON transactions(doc_kind)',
    );

    // ---------- السندات ----------
    await db.execute('''
      CREATE TABLE IF NOT EXISTS vouchers (
        id          INTEGER PRIMARY KEY AUTOINCREMENT,
        workspace_id TEXT NOT NULL DEFAULT 'default',
        number      TEXT NOT NULL,
        kind        TEXT NOT NULL,
        account_id  INTEGER,
        tx_id       INTEGER,
        amount      REAL NOT NULL DEFAULT 0,
        currency    TEXT NOT NULL DEFAULT 'YER',
        statement   TEXT DEFAULT '',
        notes       TEXT DEFAULT '',
        status      TEXT NOT NULL DEFAULT 'draft',
        created_by_user_id INTEGER,
        cashier_name TEXT DEFAULT '',
        shift_id    INTEGER,
        date        TEXT NOT NULL,
        deleted_at  TEXT DEFAULT '',
        deleted_by   INTEGER,
        restore_op_id TEXT DEFAULT '',
        created_at  TEXT NOT NULL,
        updated_at  TEXT NOT NULL,
        FOREIGN KEY (account_id) REFERENCES accounts (id) ON DELETE SET NULL
      )''');
    await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_v_acc ON vouchers(account_id)');
    await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_v_del ON vouchers(deleted_at)');

    // ---------- العملات ----------
    await db.execute('''
      CREATE TABLE IF NOT EXISTS currencies (
        code    TEXT NOT NULL,
        workspace_id TEXT NOT NULL DEFAULT 'default',
        name    TEXT NOT NULL,
        symbol  TEXT NOT NULL,
        decimal INTEGER NOT NULL DEFAULT 0,
        rate    REAL NOT NULL DEFAULT 1,
        deleted_at TEXT DEFAULT '',
        PRIMARY KEY (code, workspace_id)
      )''');
    await db.execute('CREATE UNIQUE INDEX IF NOT EXISTS idx_curr_pk_v21 '
        'ON currencies(code, workspace_id)');

    // ---------- التصنيفات ----------
    await db.execute('''
      CREATE TABLE IF NOT EXISTS categories (
        id         INTEGER PRIMARY KEY AUTOINCREMENT,
        workspace_id TEXT NOT NULL DEFAULT 'default',
        name       TEXT NOT NULL,
        scope      TEXT NOT NULL DEFAULT 'account',
        created_at TEXT NOT NULL
      )''');

    // ---------- فئات المخزون ----------
    // ---------- الأقسام (المستوى الأول: قسم ← فئة ← صنف) ----------
    await db.execute(createSectionsSql);
    await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_sections_ws ON sections(workspace_id)');

    await db.execute(createItemCategoriesSql);
    // (3.98.39 / D4) الفرادة مرتبطة بالأب لا بالاسم عالمياً: الفئة الفرعية
    // «أخرى» يمكن أن توجد تحت أكثر من فئة رئيسية دون تعارض.
    await db.execute('DROP INDEX IF EXISTS idx_item_categories_name');
    await db.execute(
      'CREATE UNIQUE INDEX IF NOT EXISTS idx_item_categories_parent_name '
      'ON item_categories(COALESCE(parent_id, 0), name COLLATE NOCASE)',
    );

    // ---------- المستخدمون والصلاحيات ----------
    await db.execute('''
      CREATE TABLE IF NOT EXISTS users (
        id          INTEGER PRIMARY KEY AUTOINCREMENT,
        workspace_id TEXT NOT NULL DEFAULT 'default',
        name        TEXT NOT NULL,
        email       TEXT DEFAULT '',
        role        TEXT NOT NULL DEFAULT 'viewer',
        pin         TEXT DEFAULT '',
        password    TEXT DEFAULT '',
        permissions TEXT DEFAULT '',
        is_me       INTEGER NOT NULL DEFAULT 0,
        active      INTEGER NOT NULL DEFAULT 1,
        can_apply_discount INTEGER NOT NULL DEFAULT 1,
        device_id   TEXT DEFAULT '',
        shift_end_time TEXT DEFAULT '',
        shift_notify INTEGER NOT NULL DEFAULT 1,
        deleted_at  TEXT DEFAULT '',
        deleted_by   INTEGER,
        restore_op_id TEXT DEFAULT '',
        created_at  TEXT NOT NULL,
        updated_at  TEXT NOT NULL
      )''');

    await db.execute('DROP TABLE IF EXISTS local_staff');

    // ---------- الورديات وجلسات العمل (v34) ----------
    await db.execute(createWorkShiftsSql);
    await _tryCreateIndex(
      db,
      'idx_work_shifts_ws_dev',
      'CREATE INDEX IF NOT EXISTS idx_work_shifts_ws_dev ON work_shifts(workspace_id, device_id, status)',
    );
    await _tryCreateIndex(
      db,
      'idx_work_shifts_user_open',
      'CREATE INDEX IF NOT EXISTS idx_work_shifts_user_open ON work_shifts(user_id, opened_at)',
    );

    // ---------- الدردشة ----------
    await db.execute('''
      CREATE TABLE IF NOT EXISTS conversations (
        id         INTEGER PRIMARY KEY AUTOINCREMENT,
        workspace_id TEXT NOT NULL DEFAULT 'default',
        title      TEXT NOT NULL,
        deleted_at TEXT DEFAULT '',
        deleted_by TEXT DEFAULT '',
        sync_state TEXT DEFAULT 'synced',
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL
      )''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS messages (
        id              INTEGER PRIMARY KEY AUTOINCREMENT,
        conversation_id INTEGER NOT NULL,
        workspace_id    TEXT NOT NULL DEFAULT 'default',
        sender          TEXT NOT NULL DEFAULT '',
        body            TEXT DEFAULT '',
        kind            TEXT NOT NULL DEFAULT 'text',
        payload         TEXT DEFAULT '',
        deleted_at      TEXT DEFAULT '',
        deleted_by      TEXT DEFAULT '',
        sync_state      TEXT DEFAULT 'synced',
        created_at      TEXT NOT NULL,
        FOREIGN KEY (conversation_id) REFERENCES conversations (id) ON DELETE CASCADE
      )''');
    await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_msg_conv ON messages(conversation_id)');

    // ---------- سجل النشاط ----------
    await db.execute('''
      CREATE TABLE IF NOT EXISTS activity (
        id         INTEGER PRIMARY KEY AUTOINCREMENT,
        workspace_id TEXT NOT NULL DEFAULT 'default',
        text       TEXT NOT NULL,
        ref_type   TEXT DEFAULT '',
        ref_id     TEXT DEFAULT '',
        user_name  TEXT DEFAULT '',
        created_at TEXT NOT NULL
      )''');
    await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_act_date ON activity(created_at)');

    // ---------- سلة المحذوفات القديمة (يبقى للتوافق مع الإصدارات السابقة) ----------
    await db.execute('''
      CREATE TABLE IF NOT EXISTS trash (
        id         INTEGER PRIMARY KEY AUTOINCREMENT,
        store      TEXT NOT NULL,
        payload    TEXT NOT NULL,
        label      TEXT DEFAULT '',
        created_at TEXT NOT NULL
      )''');

    // ---------- التنبيهات ----------
    await db.execute('''
      CREATE TABLE IF NOT EXISTS notifications (
        id          INTEGER PRIMARY KEY AUTOINCREMENT,
        workspace_id TEXT NOT NULL DEFAULT 'default',
        title       TEXT NOT NULL,
        body        TEXT DEFAULT '',
        kind        TEXT DEFAULT 'info',
        seen        INTEGER NOT NULL DEFAULT 0,
        entity_type TEXT DEFAULT '',
        entity_id   TEXT DEFAULT '',
        created_at  TEXT NOT NULL
      )''');
    // قواعد قديمة أنشأت الجدول بدون عمودَي الربط — أضفهما (idempotent).
    await _addColumn(db, 'notifications', 'entity_type', "TEXT DEFAULT ''");
    await _addColumn(db, 'notifications', 'entity_id', "TEXT DEFAULT ''");
    await _addColumn(
        db, 'notifications', 'workspace_id', "TEXT NOT NULL DEFAULT 'default'");

    // ---------- قوالب الرسائل ----------
    await db.execute('''
      CREATE TABLE IF NOT EXISTS templates (
        id         INTEGER PRIMARY KEY AUTOINCREMENT,
        name       TEXT NOT NULL,
        body       TEXT NOT NULL,
        created_at TEXT NOT NULL
      )''');

    // ---------- الأصناف والمخزون ----------
    await db.execute(createItemsSql);
    await db.execute(createStockSql);
    await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_stock_item ON stock_moves(item_id)');
    await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_stock_moves_item_date ON stock_moves(item_id, date, created_at, id)');
    await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_stock_moves_item_del ON stock_moves(item_id, deleted_at, date)');
    await db.execute(createTransactionItemsSql);
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_tx_items_tx ON transaction_items(tx_id)',
    );

    // ---------- التنبيهات والتذكيرات اليدوية ----------
    await db.execute(createRemindersSql);
    await _tryCreateIndex(
      db,
      'idx_rem_ws_due',
      'CREATE INDEX IF NOT EXISTS idx_rem_ws_due ON reminders(workspace_id, due_at)',
    );
    await _tryCreateIndex(
      db,
      'idx_rem_acc',
      'CREATE INDEX IF NOT EXISTS idx_rem_acc ON reminders(account_id)',
    );

    // ---------- الإعدادات ----------
    await db.execute('''
      CREATE TABLE IF NOT EXISTS settings (
        key   TEXT PRIMARY KEY,
        value TEXT NOT NULL
      )''');

    // ====== (3.70) الصلاحيات المحلية RBAC + بريد المستخدم ======
    // تُنشأ هنا أيضاً (وليس فقط في _ensureCoreSyncTables) لأن مسار
    // createSchema المباشر هو ما تستخدمه الاختبارات والقواعد الجديدة.
    await _tryCreateTable(db, 'user_permissions', '''
        CREATE TABLE IF NOT EXISTS user_permissions (
          user_email TEXT PRIMARY KEY,
          store_id TEXT,
          role TEXT,
          user_id INTEGER,
          can_discount INTEGER DEFAULT 0,
          can_delete_tx INTEGER DEFAULT 0,
          can_view_reports INTEGER DEFAULT 0,
          can_manage_items INTEGER DEFAULT 0,
          is_active INTEGER DEFAULT 1,
          updated_at INTEGER
        )''');
    await _tryCreateIndex(
      db,
      'idx_user_perms_store',
      'CREATE INDEX IF NOT EXISTS idx_user_perms_store ON user_permissions(store_id)',
    );
    await _addColumn(db, 'users', 'email', "TEXT DEFAULT ''");

    await migrateToV35(db);
    await migrateToV36(db);
    await PharmacyDbSchema.createPharmacyTables(db);
    await _seed(db);
  }

  /// شبكة أمان تُستدعى عند كل فتح قاعدة بيانات: تضمن وجود جداول المزامنة
  /// الأساسية + Workspace افتراضي + كل جداول الأعمال + بذرة دنيا.
  /// كل خطواتها idempotent (IF NOT EXISTS / ConflictAlgorithm.ignore)
  /// فآمنة للتكرار في كل إقلاع، وأي خطأ غير متوقع يُبتلع حتى لا يُسقط
  /// التطبيق عند الفتح (لا يُفترض أن يحدث، لكنه خط دفاع أخير).
  static Future<void> ensureFullSchema(Database db) async {
    try {
      await _ensureCoreSyncTables(db);
    } catch (e) {
      debugPrint('DB migration warning (_ensureCoreSyncTables): $e');
    }
    try {
      // ينشئ جداول الأعمال الناقصة (idempotent) ويتجاوز تعارض الجداول.
      await createSchema(db);
    } catch (e) {
      // حتى لو فشل السكربت متعدد الجُمل، لا تنهار الباقي.
      debugPrint('DB migration warning (createSchema): $e');
    }
    try {
      // (دفعة 57) قواعد قديمة فُتحت بلا onUpgrade (نفس الرقم) لكن ناقصة
      // أعمدة v21 — الهجرة idempotent فتصلح أي نقص عند كل فتح.
      await migrateToV21(db);
    } catch (e) {
      debugPrint('DB migration warning (migrateToV21): $e');
    }
    try {
      // (دفعة 58) اجتثاث بقايا LAN عند كل فتح — idempotent بالكامل.
      await migrateToV22(db);
    } catch (e) {
      debugPrint('DB migration warning (migrateToV22): $e');
    }
    try {
      // (2026-09-22) عمود الأب لشجرة الفئات — idempotent: قواعد قديمة
      // أُنشئ جدولها قبل إضافة parent_id تُرقّى عند كل فتح.
      await migrateToV23(db);
    } catch (e) {
      debugPrint('DB migration warning (migrateToV23): $e');
    }
    try {
      // (2026-09-22) عمود القسم — مُرقّى هنا أيضاً احتياطاً بعد إصلاح
      // سلسلة onUpgrade أعلاه (قاعدة فُتحت بلا هجرة تبقى عاملة).
      await migrateToV24(db);
    } catch (e) {
      debugPrint('DB migration warning (migrateToV24): $e');
    }
    try {
      // (2026-09-24) ترميم ذاتي صريح: إن تعذّرت الهجرتان لأي سبب (قاعدة
      // مستوردة، هجرة فاشلة سابقاً، PRAGMA غير متاح) نضيف العمودين بـ ALTER
      // مباشر داخل try/catch — لا انهيار عند الفتح، ولا استثناء في الواجهة.
      await ensureItemCategoryColumns(db);
    } catch (e) {
      debugPrint('DB migration warning (ensureItemCategoryColumns): $e');
    }
    try {
      // (2026-09-24) أعمدة هوية الأقسام — نفس المنطق: ترميم مباشر إن
      // تعذّرت الهجرة لأي سبب.
      await ensureSectionColumns(db);
    } catch (e) {
      debugPrint('DB migration warning (ensureSectionColumns): $e');
    }
    try {
      // (2026-09-24) عمود الترقيم السريع (PLU): ترميم ذاتي عند كل فتح —
      // قاعدة مستوردة أو هجرة فاشلة تبقى عاملة، ويُرقّم ما بلا رقم فقط.
      await migrateToV26(db);
    } catch (e) {
      debugPrint('DB migration warning (migrateToV26): $e');
    }
    try {
      // (R3) ترحيل الأرصدة القديمة: ترقية فواتير البيع الآجل أو الجزئي المسجلة
      // تاريخياً بنوع revenue ولديها account_id إلى نوع debit.
      await migrateToV27(db);
    } catch (e) {
      debugPrint('DB migration warning (migrateToV27): $e');
    }
    try {
      // (M3 - v29) عمود original_tx_id المفهرس لربط مرتجعات المبيعات بالفاتورة الأصلية.
      await migrateToV29(db);
    } catch (e) {
      debugPrint('DB migration warning (migrateToV29): $e');
    }
    try {
      // (3.98.39 / D1-D2) عمود exclude_from_shortages + فهرس الأصناف
      // + فهرس الفئات المركّب — idempotent تماماً.
      await migrateToV30(db);
    } catch (e) {
      debugPrint('DB migration warning (migrateToV30): $e');
    }
    try {
      // (3.98.63 / v31) تعليق الآجل + الصلاحية + المشتريات + تكلفة الفواتير + التذكيرات.
      await migrateToV31(db);
    } catch (e) {
      debugPrint('DB migration warning (migrateToV31): $e');
    }
    try {
      // (v32) فهارس مركّبة لجدول stock_moves لتسريع سجل حركات الصنف.
      await migrateToV32(db);
    } catch (e) {
      debugPrint('DB migration warning (migrateToV32): $e');
    }
    try {
      // (v33) الوحدات المتعددة ومعامل التحويل: units_json + unit_factor.
      await migrateToV33(db);
    } catch (e) {
      debugPrint('DB migration warning (migrateToV33): $e');
    }
    try {
      // (v34) تعدد المستخدمين لكل جهاز + الورديات + إشعارات الدوام.
      await migrateToV34(db);
    } catch (e) {
      debugPrint('DB migration warning (migrateToV34): $e');
    }
    try {
      // (v35) عزل إجمالي الجهاز + الصناديق + المصروفات + تعدد المخازن + الموظفين.
      await migrateToV35(db);
    } catch (e) {
      debugPrint('DB migration warning (migrateToV35): $e');
    }
    try {
      // (v36 / المرحلة 2) دفتر أستاذ المخزون غير القابل للتعديل + طبقة WAC المنفصلة.
      await migrateToV36(db);
    } catch (e) {
      debugPrint('DB migration warning (migrateToV36): $e');
    }
    try {
      // (2026-09-26) أعمدة حالة الحذف والنشاط للأصناف (is_deleted, is_active)
      await _addColumn(db, 'items', 'is_deleted', 'INTEGER NOT NULL DEFAULT 0');
      await _addColumn(db, 'items', 'is_active', 'INTEGER NOT NULL DEFAULT 1');
      await _addColumn(
        db,
        'items',
        'exclude_from_shortages',
        'INTEGER NOT NULL DEFAULT 0',
      );
      // عمود is_synced للمزامنة التراكمية الذكية (Delta-Sync)
      await _addColumn(db, 'operations', 'is_synced', 'INTEGER NOT NULL DEFAULT 0');
      await _addColumn(
        db,
        'operations',
        'is_pre_snapshot',
        'INTEGER NOT NULL DEFAULT 0',
      );
      try {
        await db.execute(
          'UPDATE operations SET is_synced = synced WHERE is_synced = 0 AND synced = 1',
        );
      } catch (e) {
        debugPrint('DB migration warning (operations.is_synced backfill): $e');
      }
      await _tryCreateIndex(
        db,
        'idx_ops_is_synced',
        'CREATE INDEX IF NOT EXISTS idx_ops_is_synced ON operations(is_synced, timestamp)',
      );
      // أعمدة الورديات وربط العمليات بالكاشير وصلاحية الخصم
      await _addColumn(db, 'transactions', 'created_by_user_id', 'INTEGER');
      await _addColumn(db, 'transactions', 'cashier_name', "TEXT DEFAULT ''");
      await _addColumn(db, 'vouchers', 'created_by_user_id', 'INTEGER');
      await _addColumn(db, 'vouchers', 'cashier_name', "TEXT DEFAULT ''");
      await _addColumn(db, 'users', 'can_apply_discount', 'INTEGER NOT NULL DEFAULT 1');
      await _addColumn(db, 'user_permissions', 'user_id', 'INTEGER');
      await _tryCreateIndex(
        db,
        'idx_user_perms_ws_user',
        'CREATE INDEX IF NOT EXISTS idx_user_perms_ws_user ON user_permissions(store_id, user_id)',
      );
      await db.execute('DROP TABLE IF EXISTS local_staff');
      // (2026-09-26) فك تعليق أي فئات تشير لأقسام محذوفة أو غير موجودة لتعود تحت «عام»
      await db.execute('''
        UPDATE item_categories
        SET section_id = NULL
        WHERE section_id IS NOT NULL
          AND section_id NOT IN (
            SELECT id FROM sections
            WHERE deleted_at IS NULL OR deleted_at = ''
          )
      ''');
    } catch (e) {
      debugPrint('DB migration warning (ensureFullSchema tail): $e');
    }
  }

  /// ══ (2026-09-28) ترميم سيادي لرتبة واسم مدير النظام للمالك ══
  /// المشكلة: عند تخصيص صلاحيات لجهاز عضو كان يتم خفض رتبة مستخدم المدير إلى 'viewer'
  /// وتغيير اسمه بنفس اسم جهاز العضو!
  /// الحل: فحص فوري عند كل فتح — إذا كان هذا الجهاز مالك المنشأة:
  /// 1) فك أي ربط خاطئ لأجهزة الأعضاء بحساب المدير وفصلها في حسابات مستقلة.
  /// 2) ضمان وجود رتبة admin مع كافة الصلاحيات و is_me = 1 للمالك.
  /// 3) ترميم اسم المالك الحقيقي فوراً ومنع تلوّثه باسم أي جهاز عضو.
  static Future<void> repairOwnerAdminStatus(Database db) async {
    try {
      final metaRows = await db.query(
        'sync_meta',
        where: "key IN ('workspaceMode', 'selfRevoked', 'workspaceStatus')",
      );
      final metaMap = <String, String>{
        for (final r in metaRows)
          '${r['key'] ?? ''}': '${r['value'] ?? ''}'.trim(),
      };
      if (metaMap['workspaceMode'] == 'member' ||
          metaMap['selfRevoked'] == '1' ||
          metaMap['workspaceStatus'] == 'expelled' ||
          metaMap['workspaceStatus'] == 'revoked') {
        return; // أجهزة الأعضاء أو الأجهزة المطرودة/الملغاة لا تُرقّى تلقائياً إلى مدير النظام أبداً
      }

      const adminPerms =
          'manage_users,edit_tx,delete_tx,view_reports,manage_backup,approve_vouchers,manage_catalog';

      // 1. تحديد مستخدم المالك (is_me = 1 أو أول مستخدم)
      final myUser = await db.query('users',
          where: "is_me = 1 AND COALESCE(deleted_at,'') = ''", limit: 1);
      final myUserId = myUser.isNotEmpty
          ? (myUser.first['id'] as int)
          : 1;

      // 2. فك أي ارتباط خاطئ بين أجهزة الأعضاء وحساب المالك
      final memberDevs = await db.query('devices', where: "is_owner = 0");
      for (final mDev in memberDevs) {
        final devUid = mDev['user_id'] as int?;
        if (devUid != null && devUid == myUserId) {
          final newMemberUid = DateTime.now().microsecondsSinceEpoch % 1000000000;
          final mName = (mDev['name'] as String?)?.trim().isNotEmpty == true
              ? (mDev['name'] as String).trim()
              : 'عضو';
          await db.insert('users', {
            'id': newMemberUid,
            'name': mName,
            'role': 'cashier',
            'permissions': 'add_tx,view_reports',
            'is_me': 0,
            'active': 1,
            'created_at': DateTime.now().toIso8601String(),
            'updated_at': DateTime.now().toIso8601String(),
          }, conflictAlgorithm: ConflictAlgorithm.replace);
          await db.update('devices', {'user_id': newMemberUid},
              where: 'id = ?', whereArgs: [mDev['id']]);
        }
      }

      // 3. التحقق إن كان هناك أي مدير نظام حالياً وضمان رتبة المالك
      final admins = await db.query('users',
          where: "role = 'admin' AND COALESCE(deleted_at,'') = ''", limit: 1);

      if (admins.isEmpty) {
        if (myUser.isNotEmpty) {
          await db.update('users', {
            'role': 'admin',
            'permissions': adminPerms,
            'active': 1,
          }, where: 'id = ?', whereArgs: [myUserId]);
        } else {
          final firstUser = await db.query('users',
              where: "COALESCE(deleted_at,'') = ''",
              orderBy: 'id ASC',
              limit: 1);
          if (firstUser.isNotEmpty) {
            await db.update('users', {
              'role': 'admin',
              'is_me': 1,
              'permissions': adminPerms,
              'active': 1,
            }, where: 'id = ?', whereArgs: [firstUser.first['id']]);
          }
        }
      }

      // 4. ترميم اسم المالك إذا كان قد تلوّث باسم العضو
      final memberNames = memberDevs
          .map((d) => (d['name'] as String?)?.trim() ?? '')
          .where((n) => n.isNotEmpty)
          .toSet();

      final ownerDev = await db.query('devices', where: "is_owner = 1", limit: 1);
      final ownerDevName = ownerDev.isNotEmpty ? (ownerDev.first['name'] as String?)?.trim() : null;
      final settingDevName = await db.query('settings', where: "key = 'sync.deviceName'", limit: 1);
      // (3.98.39 / الملاحظة 1) الاسم المخصّص الذي كتبه المالك (profile.owner_name)
      // هو المصدر الأول — يسبق اسم الجهاز حتى لا يعود «المدير 🫡» بعد أي ترميم.
      final profileNameRow = await db.query('settings',
          where: "key = 'profile.owner_name'", limit: 1);
      final profileOwnerName =
          profileNameRow.isNotEmpty ? (profileNameRow.first['value'] as String?)?.trim() : null;
      final savedDevName = settingDevName.isNotEmpty ? (settingDevName.first['value'] as String?)?.trim() : null;
      final businessNameRow = await db.query('settings', where: "key = 'businessName'", limit: 1);
      final bizName = businessNameRow.isNotEmpty ? (businessNameRow.first['value'] as String?)?.trim() : null;

      String? pickOwnerName() {
        // (1) الاسم الذي كتبه المالك بنفسه حاكم مطلقاً — حتى لو تكرر مع اسم
        // جهاز عضو؛ لأنه تعبير صريح عن هويته لا تلوّث.
        final explicit = (profileOwnerName ?? '').trim();
        if (explicit.isNotEmpty && !isPlaceholderDeviceName(explicit)) {
          return explicit;
        }
        // (2) بقية المصادر: تُرفض إن كانت اسم مكان شاغر أو اسم جهاز عضو.
        for (final c in [savedDevName, ownerDevName, bizName]) {
          final v = (c ?? '').trim();
          if (v.isEmpty) continue;
          if (isPlaceholderDeviceName(v)) continue; // يشمل «المدير 🫡» المزخرف
          if (memberNames.contains(v)) continue;
          return v;
        }
        return null;
      }

      final preferredOwnerName = pickOwnerName() ?? 'المدير';

      if (myUser.isNotEmpty) {
        final curName = (myUser.first['name'] as String?)?.trim() ?? '';
        // يُستبدل الاسم إن كان اسم عضو (تلوّث) أو فارغاً أو اسم مكان شاغر
        // (مثل «المدير 🫡») بينما لدينا اسم مخصّص حقيقي.
        if (memberNames.contains(curName) ||
            curName.isEmpty ||
            (isPlaceholderDeviceName(curName) &&
                preferredOwnerName != 'المدير')) {
          await db.update('users', {
            'name': preferredOwnerName,
            'updated_at': DateTime.now().toIso8601String(),
          }, where: 'id = ?', whereArgs: [myUserId]);
        }
      }
    } catch (_) {}
  }

  /// (2026-09-24) ترميم ذاتي لأعمدة شجرة الفئات في `item_categories`.
  ///
  /// المشكلة التي يعالجها: قاعدة بيانات مُرقّاة أُنشئ جدولها قبل إضافة
  /// `parent_id`/`section_id` لا تمرّ بـ [createSchema] (الجدول موجود)،
  /// فتبقى بلا العمودين، وأي كتابة للفئة تفشل بـ
  /// `DatabaseException(table item_categories has no column named …)`.
  ///
  /// idempotent بالكامل: يتحقق بـ `PRAGMA table_info` قبل ALTER، وكل أمر
  /// داخل try/catch فلا يضرّ وجود العمود مسبقاً ولا غياب الجدول.
  static Future<void> ensureItemCategoryColumns(Database db) async {
    await _alterAddColumn(db, 'item_categories', 'parent_id', 'INTEGER');
    await _alterAddColumn(db, 'item_categories', 'section_id', 'INTEGER');
    // (2026-09-24) الحذف الناعم: القواعد القديمة تملكها من _migrate4to5،
    // والجديدة من التعريف؛ والترميم يضمن وجودها في الحالتين.
    await _alterAddColumn(db, 'item_categories', 'deleted_at', "TEXT DEFAULT ''");
    await _alterAddColumn(db, 'item_categories', 'deleted_by', 'INTEGER');
    await _alterAddColumn(
        db, 'item_categories', 'restore_op_id', "TEXT DEFAULT ''");
    // (2026-09-24) الهوية البصرية للفئة: أيقونة + لون باستيل + صورة.
    await _alterAddColumn(
        db, 'item_categories', 'icon_key', "TEXT DEFAULT ''");
    await _alterAddColumn(
        db, 'item_categories', 'color_hex', "TEXT DEFAULT ''");
    await _alterAddColumn(
        db, 'item_categories', 'image_path', "TEXT DEFAULT ''");
    // ── الفهارس الحيوية ──
    // عزل المساحات: كل استعلام فئات مقيد بـ workspace_id.
    try {
      await db.execute('CREATE INDEX IF NOT EXISTS idx_item_cat_ws '
          'ON item_categories(workspace_id)');
    } catch (_) {}
    try {
      await db.execute('CREATE INDEX IF NOT EXISTS idx_item_cat_parent '
          'ON item_categories(parent_id)');
    } catch (_) {}
    // تسريع الفرز والبحث في الأصناف (شاشة المخزون ترتّب بالكمية والسعر).
    try {
      await db.execute(
          'CREATE INDEX IF NOT EXISTS idx_items_qty ON items(quantity)');
    } catch (_) {}
    try {
      await db.execute(
          'CREATE INDEX IF NOT EXISTS idx_items_price ON items(sell_price)');
    } catch (_) {}
    try {
      await db.execute(
          'CREATE INDEX IF NOT EXISTS idx_cat_section ON item_categories(section_id)');
    } catch (_) {}

    // (2026-09-26) فك تعارضات قيد الفرادة مع الفئات المحذوفة:
    // إذا كان هناك فئة محذوفة سابقة بنفس اسم فئة أخرى، نضيف لاحقة لاسم المحذوفة
    // لتحرير قيد الفرادة `idx_item_categories_name` تلقائياً دون كسر التاريخ.
    try {
      await db.execute('''
        UPDATE item_categories
        SET name = name || ' (محذوف ' || id || ')'
        WHERE (deleted_at IS NOT NULL AND deleted_at != '')
          AND name IN (
            SELECT name FROM item_categories
            GROUP BY name COLLATE NOCASE
            HAVING COUNT(*) > 1
          )
      ''');
    } catch (_) {}
  }

  /// (2026-09-24) ترميم ذاتي لأعمدة هوية الأقسام في `sections`
  /// (`icon_key`, `color_hex`, `image_path`) — نفس فلسفة
  /// [ensureItemCategoryColumns]: idempotent ولا يُسقط فتح التطبيق.
  static Future<void> ensureSectionColumns(Database db) async {
    await _alterAddColumn(db, 'sections', 'icon_key', "TEXT DEFAULT ''");
    await _alterAddColumn(db, 'sections', 'color_hex', "TEXT DEFAULT ''");
    await _alterAddColumn(db, 'sections', 'image_path', "TEXT DEFAULT ''");
  }

  /// (2026-09-24) الهوية البصرية للأقسام والفئات: أيقونة من الكتالوج،
  /// لون باستيل للكرت، وصورة اختيارية. idempotent — آمن على كل القواعد.
  static Future<void> migrateToV25(Database db) async {
    await ensureSectionColumns(db);
    await _alterAddColumn(
        db, 'item_categories', 'icon_key', "TEXT DEFAULT ''");
    await _alterAddColumn(
        db, 'item_categories', 'color_hex', "TEXT DEFAULT ''");
    await _alterAddColumn(
        db, 'item_categories', 'image_path', "TEXT DEFAULT ''");
  }

  /// `ALTER TABLE … ADD COLUMN` آمن: يتجاهل «duplicate column name» وأي
  /// خطأ بنيوي آخر فلا يُسقط فتح التطبيق (خط دفاع أخير بعد الهجرات).
  static Future<void> _alterAddColumn(
    Database db,
    String table,
    String column,
    String type,
  ) async {
    try {
      final cols = await db.rawQuery('PRAGMA table_info($table)');
      if (cols.any((c) => c['name'] == column)) return;
    } catch (_) {}
    try {
      await db.execute('ALTER TABLE $table ADD COLUMN $column $type');
    } catch (_) {
      // العمود موجود أصلاً أو الجدول لم يُنشأ بعد — ليس خطأً قاتلاً.
    }
  }

  /// جداول المزامنة الجديدة (v5).
  static const createSyncSchemaSql = '''
      CREATE TABLE IF NOT EXISTS workspaces (
        id              TEXT PRIMARY KEY,
        name            TEXT NOT NULL DEFAULT '',
        owner_google_id TEXT DEFAULT '',
        owner_email     TEXT DEFAULT '',
        owner_name      TEXT DEFAULT '',
        created_at      TEXT NOT NULL,
        updated_at      TEXT NOT NULL
      );

      CREATE TABLE IF NOT EXISTS devices (
        id             TEXT PRIMARY KEY,
        workspace_id   TEXT NOT NULL DEFAULT 'default',
        name           TEXT NOT NULL DEFAULT '',
        platform       TEXT DEFAULT '',
        app_version    TEXT DEFAULT '',
        last_seen_at   TEXT DEFAULT '',
        last_sync_at   TEXT DEFAULT '',
        pair_token     TEXT DEFAULT '',
        pair_token_exp TEXT DEFAULT '',
        auth_secret    TEXT DEFAULT '',
        revoked_at     TEXT DEFAULT '',
        expelled_at    TEXT DEFAULT '',
        user_id        INTEGER,
        paired_by      INTEGER,
        is_paired      INTEGER NOT NULL DEFAULT 1,
        is_owner       INTEGER NOT NULL DEFAULT 0,
        created_at     TEXT NOT NULL DEFAULT '',
        updated_at     TEXT NOT NULL DEFAULT ''
      );

      CREATE TABLE IF NOT EXISTS operations (
        id           TEXT PRIMARY KEY,
        device_id    TEXT NOT NULL,
        workspace_id TEXT NOT NULL,
        user_id      INTEGER,
        entity_type  TEXT NOT NULL,
        entity_id    TEXT NOT NULL,
        op_type      TEXT NOT NULL,
        version      INTEGER NOT NULL DEFAULT 1,
        parent_op_id TEXT DEFAULT '',
        payload      TEXT NOT NULL,
        device_time  TEXT NOT NULL,
        server_time  TEXT DEFAULT '',
        timestamp    TEXT NOT NULL,
        synced       INTEGER NOT NULL DEFAULT 0,
        is_synced    INTEGER NOT NULL DEFAULT 0,
        is_pre_snapshot INTEGER NOT NULL DEFAULT 0
      );
      CREATE INDEX IF NOT EXISTS idx_ops_entity    ON operations(entity_type, entity_id);
      CREATE INDEX IF NOT EXISTS idx_ops_entity_ver ON operations(entity_type, entity_id, version);
      CREATE INDEX IF NOT EXISTS idx_ops_time      ON operations(timestamp);
      CREATE INDEX IF NOT EXISTS idx_ops_sync      ON operations(synced, timestamp);
      CREATE INDEX IF NOT EXISTS idx_ops_is_synced ON operations(is_synced, timestamp);

      CREATE TABLE IF NOT EXISTS sync_queue (
        id           INTEGER PRIMARY KEY AUTOINCREMENT,
        operation_id TEXT NOT NULL,
        status       TEXT NOT NULL DEFAULT 'pending',
        target       TEXT NOT NULL DEFAULT 'cloud',
        attempts     INTEGER NOT NULL DEFAULT 0,
        last_error   TEXT DEFAULT '',
        next_try_at  TEXT DEFAULT '',
        created_at   TEXT NOT NULL,
        updated_at   TEXT NOT NULL,
        UNIQUE(operation_id, target),
        FOREIGN KEY (operation_id) REFERENCES operations(id) ON DELETE CASCADE
      );
      CREATE INDEX IF NOT EXISTS idx_queue_status ON sync_queue(status, next_try_at);

      CREATE TABLE IF NOT EXISTS sync_meta (
        key   TEXT PRIMARY KEY,
        value TEXT NOT NULL
      );

      CREATE TABLE IF NOT EXISTS sync_quarantine (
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
      );
      CREATE INDEX IF NOT EXISTS idx_quarantine_status ON sync_quarantine(status, updated_at);
      CREATE INDEX IF NOT EXISTS idx_quarantine_ws ON sync_quarantine(workspace_id, status);

      CREATE TABLE IF NOT EXISTS google_auth (
        id           INTEGER PRIMARY KEY CHECK (id = 1),
        google_id    TEXT DEFAULT '',
        email        TEXT DEFAULT '',
        display_name TEXT DEFAULT '',
        photo_url    TEXT DEFAULT '',
        id_token     TEXT DEFAULT '',
        signed_in_at TEXT DEFAULT '',
        updated_at   TEXT DEFAULT ''
      );
  ''';

  /// (2026-09-22) أقسام المتجر (المستوى الأول في الهرمية):
  /// إلكترونيات · ملابس · مواد غذائية · خدمات … والفئات تتبع الأقسام.
  static const createSectionsSql = '''
      CREATE TABLE IF NOT EXISTS sections (
        id          INTEGER PRIMARY KEY AUTOINCREMENT,
        workspace_id TEXT NOT NULL DEFAULT 'default',
        name        TEXT NOT NULL,
        icon        TEXT DEFAULT '',
        -- (2026-09-24) هوية القسم البصرية: أيقونة من كتالوج نكسورا،
        -- لون باستيل للكرت، وصورة اختيارية.
        icon_key    TEXT DEFAULT '',
        color_hex   TEXT DEFAULT '',
        image_path  TEXT DEFAULT '',
        sort_order  INTEGER NOT NULL DEFAULT 0,
        deleted_at  TEXT DEFAULT '',
        created_at  TEXT NOT NULL DEFAULT '',
        updated_at  TEXT NOT NULL DEFAULT ''
      )''';

  static const createItemCategoriesSql = '''
      CREATE TABLE IF NOT EXISTS item_categories (
        id         INTEGER PRIMARY KEY AUTOINCREMENT,
        workspace_id TEXT NOT NULL DEFAULT 'default',
        name       TEXT NOT NULL,
        -- (2026-09-24) SET NULL لا CASCADE: حذف فئة أب يمحو أبناءها محلياً
        -- دون أن تُولَّد عمليات حذف متزامنة لها ⇒ بقية الأجهزة تبقى متسقة.
        parent_id  INTEGER NULL REFERENCES item_categories(id) ON DELETE SET NULL,
        section_id INTEGER NULL REFERENCES sections(id) ON DELETE SET NULL,
        -- (2026-09-24) هوية الفئة البصرية (مثل الأقسام).
        icon_key    TEXT DEFAULT '',
        color_hex   TEXT DEFAULT '',
        image_path  TEXT DEFAULT '',
        -- (2026-09-24) أعمدة الحذف الناعم موحّدة مع بقية جداول الكيانات؛
        -- كانت تُضاف للقواعد القديمة فقط (_migrate4to5) فتختلف بنية التثبيت
        -- الجديد عن المُرقّى. صارت جزءاً من التعريف والترميم معاً.
        deleted_at TEXT DEFAULT '',
        deleted_by INTEGER,
        restore_op_id TEXT DEFAULT '',
        created_at TEXT NOT NULL DEFAULT '',
        updated_at TEXT NOT NULL DEFAULT ''
      )''';

  static const createItemsSql = '''
      CREATE TABLE IF NOT EXISTS items (
        id            INTEGER PRIMARY KEY AUTOINCREMENT,
        workspace_id  TEXT NOT NULL DEFAULT 'default',
        name          TEXT NOT NULL,
        category_id   INTEGER,
        section_id    INTEGER NULL REFERENCES sections(id) ON DELETE SET NULL,
        plu           INTEGER,
        sku           TEXT DEFAULT '',
        unit          TEXT DEFAULT 'حبة',
        buy_price     REAL NOT NULL DEFAULT 0,
        sell_price    REAL NOT NULL DEFAULT 0,
        quantity      REAL NOT NULL DEFAULT 0,
        min_quantity  REAL NOT NULL DEFAULT 0,
        currency      TEXT NOT NULL DEFAULT 'YER',
        category      TEXT DEFAULT '',
        notes         TEXT DEFAULT '',
        image         TEXT DEFAULT '',
        archived      INTEGER NOT NULL DEFAULT 0,
        is_deleted    INTEGER NOT NULL DEFAULT 0,
        is_active     INTEGER NOT NULL DEFAULT 1,
        exclude_from_shortages INTEGER NOT NULL DEFAULT 0,
        expiry_date   TEXT DEFAULT '',
        units_json    TEXT NOT NULL DEFAULT '[]',
        deleted_at    TEXT DEFAULT '',
        deleted_by    INTEGER,
        restore_op_id TEXT DEFAULT '',
        created_at    TEXT NOT NULL,
        updated_at    TEXT NOT NULL,
        FOREIGN KEY (category_id) REFERENCES item_categories (id) ON DELETE SET NULL
      )''';

  static const createStockSql = '''
      CREATE TABLE IF NOT EXISTS stock_moves (
        id               INTEGER PRIMARY KEY AUTOINCREMENT,
        workspace_id     TEXT NOT NULL DEFAULT 'default',
        item_id          INTEGER NOT NULL,
        kind             TEXT NOT NULL,
        quantity         REAL NOT NULL DEFAULT 0,
        unit_price       REAL NOT NULL DEFAULT 0,
        account_id       INTEGER,
        warehouse_id     INTEGER,
        reverses_move_id INTEGER,
        unit_cost        REAL NOT NULL DEFAULT 0,
        wac_after        REAL NOT NULL DEFAULT 0,
        qty_after        REAL,
        move_uid         TEXT DEFAULT '',
        notes            TEXT DEFAULT '',
        date             TEXT NOT NULL,
        deleted_at       TEXT DEFAULT '',
        deleted_by       INTEGER,
        restore_op_id    TEXT DEFAULT '',
        created_at       TEXT NOT NULL,
        FOREIGN KEY (item_id) REFERENCES items (id) ON DELETE CASCADE
      )''';

  static const createItemValuationsSql = '''
      CREATE TABLE IF NOT EXISTS item_valuations (
        id            INTEGER PRIMARY KEY AUTOINCREMENT,
        workspace_id  TEXT NOT NULL DEFAULT 'default',
        item_id       INTEGER NOT NULL,
        currency      TEXT NOT NULL DEFAULT 'YER',
        wac_cost      REAL NOT NULL DEFAULT 0,
        valuation_qty REAL NOT NULL DEFAULT 0,
        total_value   REAL NOT NULL DEFAULT 0,
        last_move_id  INTEGER,
        updated_at    TEXT NOT NULL,
        UNIQUE(workspace_id, item_id),
        FOREIGN KEY (item_id) REFERENCES items (id) ON DELETE CASCADE
      )''';

  static const createTransactionItemsSql = '''
      CREATE TABLE IF NOT EXISTS transaction_items (
        id            INTEGER PRIMARY KEY AUTOINCREMENT,
        tx_id         INTEGER NOT NULL,
        workspace_id  TEXT NOT NULL DEFAULT 'default',
        item_id       INTEGER,
        name          TEXT NOT NULL,
        unit          TEXT NOT NULL DEFAULT 'حبة',
        quantity      REAL NOT NULL CHECK (quantity > 0),
        unit_price    REAL NOT NULL CHECK (unit_price >= 0),
        total         REAL NOT NULL CHECK (total >= 0),
        cost_price    REAL NOT NULL DEFAULT 0,
        cost_currency TEXT DEFAULT '',
        unit_factor   REAL NOT NULL DEFAULT 1,
        FOREIGN KEY (tx_id) REFERENCES transactions (id) ON DELETE CASCADE,
        FOREIGN KEY (item_id) REFERENCES items (id) ON DELETE SET NULL
      )''';

  static const createRemindersSql = '''
      CREATE TABLE IF NOT EXISTS reminders (
        id                 INTEGER PRIMARY KEY AUTOINCREMENT,
        workspace_id       TEXT NOT NULL DEFAULT 'default',
        account_id         INTEGER,
        title              TEXT NOT NULL,
        note               TEXT DEFAULT '',
        due_at             TEXT NOT NULL,
        repeat_rule        TEXT DEFAULT '',
        status             TEXT NOT NULL DEFAULT 'pending',
        notify_locally     INTEGER NOT NULL DEFAULT 1,
        notified_at        TEXT DEFAULT '',
        created_by_user_id INTEGER,
        deleted_at         TEXT DEFAULT '',
        deleted_by         INTEGER,
        restore_op_id      TEXT DEFAULT '',
        created_at         TEXT NOT NULL,
        updated_at         TEXT NOT NULL,
        FOREIGN KEY (account_id) REFERENCES accounts (id) ON DELETE SET NULL
      )''';

  static const createWorkShiftsSql = '''
      CREATE TABLE IF NOT EXISTS work_shifts (
        id                    INTEGER PRIMARY KEY AUTOINCREMENT,
        workspace_id          TEXT NOT NULL DEFAULT 'default',
        device_id             TEXT NOT NULL DEFAULT '',
        user_id               INTEGER,
        user_name             TEXT NOT NULL DEFAULT '',
        opened_at             TEXT NOT NULL,
        closed_at             TEXT DEFAULT '',
        planned_end_at        TEXT DEFAULT '',
        status                TEXT NOT NULL DEFAULT 'open',
        sales_total           REAL NOT NULL DEFAULT 0,
        returns_total         REAL NOT NULL DEFAULT 0,
        net_sales             REAL NOT NULL DEFAULT 0,
        invoice_count         INTEGER NOT NULL DEFAULT 0,
        handover_to_user_id   INTEGER,
        handover_to_user_name TEXT DEFAULT '',
        notes                 TEXT DEFAULT '',
        notified_at           TEXT DEFAULT '',
        updated_at            TEXT NOT NULL
      )''';

  static const createCashboxesSql = '''
      CREATE TABLE IF NOT EXISTS cashboxes (
        id              INTEGER PRIMARY KEY AUTOINCREMENT,
        workspace_id    TEXT NOT NULL DEFAULT 'default',
        name            TEXT NOT NULL,
        kind            TEXT NOT NULL DEFAULT 'drawer',
        currency        TEXT NOT NULL DEFAULT 'YER',
        opening_balance REAL NOT NULL DEFAULT 0,
        owner_user_id   INTEGER,
        device_id       TEXT DEFAULT '',
        is_main         INTEGER NOT NULL DEFAULT 0,
        active          INTEGER NOT NULL DEFAULT 1,
        notes           TEXT DEFAULT '',
        deleted_at      TEXT DEFAULT '',
        deleted_by      INTEGER,
        restore_op_id   TEXT DEFAULT '',
        created_at      TEXT NOT NULL,
        updated_at      TEXT NOT NULL
      )''';

  static const createCashboxMovesSql = '''
      CREATE TABLE IF NOT EXISTS cashbox_moves (
        id                 INTEGER PRIMARY KEY AUTOINCREMENT,
        workspace_id       TEXT NOT NULL DEFAULT 'default',
        cashbox_id         INTEGER NOT NULL,
        direction          TEXT NOT NULL,
        amount             REAL NOT NULL CHECK (amount > 0),
        currency           TEXT NOT NULL DEFAULT 'YER',
        tx_id              INTEGER,
        voucher_id         INTEGER,
        shift_id           INTEGER,
        ref_kind           TEXT DEFAULT '',
        description        TEXT DEFAULT '',
        device_id          TEXT DEFAULT '',
        created_by_user_id INTEGER,
        date               TEXT NOT NULL,
        deleted_at         TEXT DEFAULT '',
        deleted_by         INTEGER,
        restore_op_id      TEXT DEFAULT '',
        created_at         TEXT NOT NULL,
        updated_at         TEXT NOT NULL,
        FOREIGN KEY (cashbox_id) REFERENCES cashboxes (id) ON DELETE CASCADE
      )''';

  static const createExpenseCategoriesSql = '''
      CREATE TABLE IF NOT EXISTS expense_categories (
        id             INTEGER PRIMARY KEY AUTOINCREMENT,
        workspace_id   TEXT NOT NULL DEFAULT 'default',
        name           TEXT NOT NULL,
        icon           TEXT DEFAULT 'receipt_long',
        monthly_budget REAL NOT NULL DEFAULT 0,
        active         INTEGER NOT NULL DEFAULT 1,
        deleted_at     TEXT DEFAULT '',
        deleted_by     INTEGER,
        restore_op_id  TEXT DEFAULT '',
        created_at     TEXT NOT NULL,
        updated_at     TEXT NOT NULL
      )''';

  static const createWarehousesSql = '''
      CREATE TABLE IF NOT EXISTS warehouses (
        id            INTEGER PRIMARY KEY AUTOINCREMENT,
        workspace_id  TEXT NOT NULL DEFAULT 'default',
        name          TEXT NOT NULL,
        code          TEXT DEFAULT '',
        location      TEXT DEFAULT '',
        manager_name  TEXT DEFAULT '',
        is_default    INTEGER NOT NULL DEFAULT 0,
        active        INTEGER NOT NULL DEFAULT 1,
        notes         TEXT DEFAULT '',
        deleted_at    TEXT DEFAULT '',
        deleted_by    INTEGER,
        restore_op_id TEXT DEFAULT '',
        created_at    TEXT NOT NULL,
        updated_at    TEXT NOT NULL
      )''';

  static const createWarehouseStocksSql = '''
      CREATE TABLE IF NOT EXISTS warehouse_stocks (
        id           INTEGER PRIMARY KEY AUTOINCREMENT,
        workspace_id TEXT NOT NULL DEFAULT 'default',
        warehouse_id INTEGER NOT NULL,
        item_id      INTEGER NOT NULL,
        quantity     REAL NOT NULL DEFAULT 0,
        min_quantity REAL NOT NULL DEFAULT 0,
        updated_at   TEXT NOT NULL,
        UNIQUE(warehouse_id, item_id),
        FOREIGN KEY (warehouse_id) REFERENCES warehouses (id) ON DELETE CASCADE,
        FOREIGN KEY (item_id) REFERENCES items (id) ON DELETE CASCADE
      )''';

  static const createWarehouseTransfersSql = '''
      CREATE TABLE IF NOT EXISTS warehouse_transfers (
        id                 INTEGER PRIMARY KEY AUTOINCREMENT,
        workspace_id       TEXT NOT NULL DEFAULT 'default',
        number             TEXT NOT NULL,
        from_warehouse_id  INTEGER NOT NULL,
        to_warehouse_id    INTEGER NOT NULL,
        status             TEXT NOT NULL DEFAULT 'completed',
        notes              TEXT DEFAULT '',
        created_by_user_id INTEGER,
        device_id          TEXT DEFAULT '',
        date               TEXT NOT NULL,
        deleted_at         TEXT DEFAULT '',
        deleted_by         INTEGER,
        restore_op_id      TEXT DEFAULT '',
        created_at         TEXT NOT NULL,
        updated_at         TEXT NOT NULL,
        FOREIGN KEY (from_warehouse_id) REFERENCES warehouses (id) ON DELETE CASCADE,
        FOREIGN KEY (to_warehouse_id) REFERENCES warehouses (id) ON DELETE CASCADE
      )''';

  static const createWarehouseTransferItemsSql = '''
      CREATE TABLE IF NOT EXISTS warehouse_transfer_items (
        id          INTEGER PRIMARY KEY AUTOINCREMENT,
        transfer_id INTEGER NOT NULL,
        item_id     INTEGER NOT NULL,
        item_name   TEXT NOT NULL DEFAULT '',
        qty         REAL NOT NULL CHECK (qty > 0),
        unit        TEXT DEFAULT 'حبة',
        unit_factor REAL NOT NULL DEFAULT 1,
        FOREIGN KEY (transfer_id) REFERENCES warehouse_transfers (id) ON DELETE CASCADE,
        FOREIGN KEY (item_id) REFERENCES items (id) ON DELETE CASCADE
      )''';

  static const createEmployeesSql = '''
      CREATE TABLE IF NOT EXISTS employees (
        id            INTEGER PRIMARY KEY AUTOINCREMENT,
        workspace_id  TEXT NOT NULL DEFAULT 'default',
        name          TEXT NOT NULL,
        phone         TEXT DEFAULT '',
        job_title     TEXT DEFAULT '',
        department    TEXT DEFAULT '',
        base_salary   REAL NOT NULL DEFAULT 0,
        currency      TEXT NOT NULL DEFAULT 'YER',
        hire_date     TEXT DEFAULT '',
        user_id       INTEGER,
        account_id    INTEGER,
        active        INTEGER NOT NULL DEFAULT 1,
        notes         TEXT DEFAULT '',
        deleted_at    TEXT DEFAULT '',
        deleted_by    INTEGER,
        restore_op_id TEXT DEFAULT '',
        created_at    TEXT NOT NULL,
        updated_at    TEXT NOT NULL
      )''';

  static const createEmployeeLedgerSql = '''
      CREATE TABLE IF NOT EXISTS employee_ledger (
        id                 INTEGER PRIMARY KEY AUTOINCREMENT,
        workspace_id       TEXT NOT NULL DEFAULT 'default',
        employee_id        INTEGER NOT NULL,
        kind               TEXT NOT NULL,
        amount             REAL NOT NULL CHECK (amount > 0),
        currency           TEXT NOT NULL DEFAULT 'YER',
        period_month       TEXT DEFAULT '',
        cashbox_id         INTEGER,
        tx_id              INTEGER,
        notes              TEXT DEFAULT '',
        created_by_user_id INTEGER,
        device_id          TEXT DEFAULT '',
        date               TEXT NOT NULL,
        deleted_at         TEXT DEFAULT '',
        deleted_by         INTEGER,
        restore_op_id      TEXT DEFAULT '',
        created_at         TEXT NOT NULL,
        updated_at         TEXT NOT NULL,
        FOREIGN KEY (employee_id) REFERENCES employees (id) ON DELETE CASCADE
      )''';

  /// ترقية المخطط مع الحفاظ على كل البيانات القائمة.
  /// ينشئ جداول المزامنة المفقودة بأمان (للدفاع ضد قواعد قديمة ناقصة).
  static Future<void> _ensureCoreSyncTables(Database db) async {
    await _tryCreateTable(
      db,
      'sync_meta',
      'CREATE TABLE IF NOT EXISTS sync_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)',
    );
    await _tryCreateTable(db, 'workspaces', '''
        CREATE TABLE IF NOT EXISTS workspaces (
          id TEXT PRIMARY KEY, name TEXT NOT NULL DEFAULT '',
          owner_google_id TEXT DEFAULT '', owner_email TEXT DEFAULT '',
          owner_name TEXT DEFAULT '', created_at TEXT NOT NULL, updated_at TEXT NOT NULL
        )''');
    await _tryCreateTable(db, 'devices', '''
        CREATE TABLE IF NOT EXISTS devices (
          id TEXT PRIMARY KEY, workspace_id TEXT NOT NULL DEFAULT 'default',
          name TEXT NOT NULL DEFAULT '', platform TEXT DEFAULT '',
          app_version TEXT DEFAULT '', last_seen_at TEXT DEFAULT '',
          last_sync_at TEXT DEFAULT '', pair_token TEXT DEFAULT '',
          pair_token_exp TEXT DEFAULT '', auth_secret TEXT DEFAULT '',
          revoked_at TEXT DEFAULT '', expelled_at TEXT DEFAULT '',
          user_id INTEGER, paired_by INTEGER,
          is_paired INTEGER NOT NULL DEFAULT 1, is_owner INTEGER NOT NULL DEFAULT 0,
          created_at TEXT NOT NULL DEFAULT '', updated_at TEXT NOT NULL DEFAULT ''
        )''');
    await _tryCreateTable(db, 'operations', '''
        CREATE TABLE IF NOT EXISTS operations (
          id TEXT PRIMARY KEY, device_id TEXT NOT NULL, workspace_id TEXT NOT NULL,
          user_id INTEGER, entity_type TEXT NOT NULL, entity_id TEXT NOT NULL,
          op_type TEXT NOT NULL, version INTEGER NOT NULL DEFAULT 1,
          parent_op_id TEXT DEFAULT '', payload TEXT NOT NULL,
          device_time TEXT NOT NULL, server_time TEXT DEFAULT '',
          timestamp TEXT NOT NULL, synced INTEGER NOT NULL DEFAULT 0,
          is_synced INTEGER NOT NULL DEFAULT 0,
          is_pre_snapshot INTEGER NOT NULL DEFAULT 0
        )''');
    await _addColumn(db, 'operations', 'is_synced', 'INTEGER NOT NULL DEFAULT 0');
    await _addColumn(
      db,
      'operations',
      'is_pre_snapshot',
      'INTEGER NOT NULL DEFAULT 0',
    );
    await _tryCreateIndex(
      db,
      'idx_ops_entity_ver',
      'CREATE INDEX IF NOT EXISTS idx_ops_entity_ver ON operations(entity_type, entity_id, version)',
    );
    await _tryCreateTable(db, 'sync_queue', '''
        CREATE TABLE IF NOT EXISTS sync_queue (
          id INTEGER PRIMARY KEY AUTOINCREMENT, operation_id TEXT NOT NULL,
          status TEXT NOT NULL DEFAULT 'pending', target TEXT NOT NULL DEFAULT 'cloud',
          attempts INTEGER NOT NULL DEFAULT 0, last_error TEXT DEFAULT '',
          next_try_at TEXT DEFAULT '', created_at TEXT NOT NULL, updated_at TEXT NOT NULL,
          UNIQUE(operation_id, target)
        )''');
    await _tryCreateTable(db, 'sync_quarantine', '''
        CREATE TABLE IF NOT EXISTS sync_quarantine (
          op_id TEXT PRIMARY KEY,
          workspace_id TEXT NOT NULL DEFAULT 'default',
          device_id TEXT NOT NULL DEFAULT '',
          entity_type TEXT NOT NULL,
          entity_id TEXT NOT NULL,
          op_type TEXT NOT NULL,
          payload TEXT NOT NULL DEFAULT '{}',
          op_json TEXT NOT NULL,
          reason TEXT NOT NULL,
          missing_parent_table TEXT DEFAULT '',
          missing_parent_id TEXT DEFAULT '',
          details TEXT DEFAULT '',
          status TEXT NOT NULL DEFAULT 'pending',
          attempts INTEGER NOT NULL DEFAULT 0,
          created_at TEXT NOT NULL,
          updated_at TEXT NOT NULL,
          resolved_at TEXT DEFAULT ''
        )''');
    await _tryCreateIndex(
      db,
      'idx_quarantine_status',
      'CREATE INDEX IF NOT EXISTS idx_quarantine_status ON sync_quarantine(status, updated_at)',
    );
    await _tryCreateIndex(
      db,
      'idx_quarantine_ws',
      'CREATE INDEX IF NOT EXISTS idx_quarantine_ws ON sync_quarantine(workspace_id, status)',
    );
    await _tryCreateTable(db, 'google_auth', '''
        CREATE TABLE IF NOT EXISTS google_auth (
          id INTEGER PRIMARY KEY CHECK (id = 1), google_id TEXT DEFAULT '',
          email TEXT DEFAULT '', display_name TEXT DEFAULT '', photo_url TEXT DEFAULT '',
          id_token TEXT DEFAULT '', signed_in_at TEXT DEFAULT '', updated_at TEXT DEFAULT ''
        )''');
    // ====== (3.70) الصلاحيات المحلية RBAC — المرجع user_email لا الجهاز ======
    await _tryCreateTable(db, 'user_permissions', '''
        CREATE TABLE IF NOT EXISTS user_permissions (
          user_email TEXT PRIMARY KEY,
          store_id TEXT,
          role TEXT,
          user_id INTEGER,
          can_discount INTEGER DEFAULT 0,
          can_delete_tx INTEGER DEFAULT 0,
          can_view_reports INTEGER DEFAULT 0,
          can_manage_items INTEGER DEFAULT 0,
          is_active INTEGER DEFAULT 1,
          updated_at INTEGER
        )''');
    await _tryCreateIndex(
      db,
      'idx_user_perms_store',
      'CREATE INDEX IF NOT EXISTS idx_user_perms_store ON user_permissions(store_id)',
    );
    // بريد المستخدم لصفوف users — مفتاح الربط مع user_permissions.
    await _addColumn(db, 'users', 'email', "TEXT DEFAULT ''");
    // تأكد من وجود Workspace افتراضي.
    final wsExists = await db.rawQuery(
      'SELECT id FROM workspaces WHERE id = ?',
      [defaultWorkspaceIdConst],
    );
    if (wsExists.isEmpty) {
      final now = DateTime.now().toIso8601String();
      await db.insert('workspaces', {
        'id': defaultWorkspaceIdConst,
        'name': 'متجري',
        'owner_google_id': '',
        'owner_email': '',
        'owner_name': '',
        'created_at': now,
        'updated_at': now,
      });
    }
    // تأكد من وجود صف schemaVersion.
    final sv = await db.rawQuery('SELECT value FROM sync_meta WHERE key = ?', [
      'schemaVersion',
    ]);
    if (sv.isEmpty) {
      await db.insert('sync_meta', {
        'key': 'schemaVersion',
        'value': '$_version',
      });
    }
    // إصلاح هجرة قديمة: تحويل أي مستخدم role='manager' إلى 'admin' (كان يسبب viewer بدون صلاحيات)
    try {
      await db.execute("UPDATE users SET role='admin' WHERE role='manager'");
      await db.execute(
        "UPDATE users SET permissions='add_tx,edit_tx,delete_tx,view_reports,export,manage_backup,manage_users,approve_vouchers' WHERE role='admin' AND (permissions IS NULL OR TRIM(permissions)='')",
      );
    } catch (_) {}
  }

  static Future<void> _tryCreateTable(
    Database db,
    String name,
    String sql,
  ) async {
    final rows = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type='table' AND name = ?",
      [name],
    );
    if (rows.isEmpty) await db.execute(sql);
  }

  /// ينفّذ نصًا قد يحتوي عدة جُمل CREATE (سكربت مخطط) بشكل متين:
  /// - يقسّمه دائماً عبر `_splitStatements` على الفواصل المنقوطة وينفّذ كل جملة
  ///   `CREATE` على حدة (لأن محرك sqflite على أندرويد ينفذ الجملة الأولى فقط
  ///   ويتجاهل بقية السكربت بصمت إذا مُرّر دفعة واحدة).
  /// - إذا فشلت جملة لأن الجدول/الفهرس موجود مسبقًا يتجاوزها بأمان.
  static Future<void> execSchemaScript(Database db, String script) async {
    final statements = _splitStatements(script);
    for (final stmt in statements) {
      final trimmed = stmt.trim();
      if (trimmed.isEmpty) continue;
      try {
        await db.execute(trimmed);
      } catch (e) {
        if (_isAlreadyExistsError('$e')) continue;
        // أخطاء أخرى (مثل نقص عمود في جدول قديم) لا تُبتلع هنا في الإنشاء.
        rethrow;
      }
    }
  }

  static bool _isAlreadyExistsError(String msg) {
    final m = msg.toLowerCase();
    return m.contains('already exists') ||
        m.contains('duplicate column') ||
        m.contains('error code 1)');
  }

  /// يقسّم سكربت SQL إلى جُمل على الفواصل المنقوطة خارج الأقواس/النصوص.
  static List<String> _splitStatements(String script) {
    final out = <String>[];
    final buf = StringBuffer();
    bool inStr = false;
    String? strCh;
    for (var i = 0; i < script.length; i++) {
      final ch = script[i];
      if (inStr) {
        buf.write(ch);
        if (ch == strCh) {
          // تجاوز الفاصلة المزدوجة (هروب).
          if (i + 1 < script.length && script[i + 1] == strCh) {
            buf.write(script[i + 1]);
            i++;
          } else {
            inStr = false;
          }
        }
        continue;
      }
      if (ch == "'" || ch == '"') {
        inStr = true;
        strCh = ch;
        buf.write(ch);
        continue;
      }
      if (ch == ';') {
        final s = buf.toString().trim();
        if (s.isNotEmpty) out.add(s);
        buf.clear();
        continue;
      }
      buf.write(ch);
    }
    final s = buf.toString().trim();
    if (s.isNotEmpty) out.add(s);
    return out;
  }

  /// ترقية مخطط قاعدة بيانات مستعادة من إصدار أقدم إلى أحدث مخطط بأمان.
  static Future<void> upgradeSchemaForRestore(
    Database db,
    int from,
    int to,
  ) =>
      _migrate(db, from, to);

  static Future<void> _migrate(Database db, int from, int to) async {
    // هذا يُصلح الحالات التي كانت فيها قواعد البيانات القديمة مفقودة لبعض الجداول
    // (مثل sync_meta) بسبب نسخ سابقة من التطبيق.
    await _ensureCoreSyncTables(db);

    if (from < 2) {
      await db.execute(createItemsSql);
      await db.execute(createStockSql);
      await db.execute(
          'CREATE INDEX IF NOT EXISTS idx_stock_item ON stock_moves(item_id)');
      await _addColumn(db, 'transactions', 'image', "TEXT DEFAULT ''");
      await _addColumn(db, 'users', 'password', "TEXT DEFAULT ''");
    }
    if (from < 3) {
      await db.execute(createTransactionItemsSql);
      await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_tx_items_tx ON transaction_items(tx_id)',
      );
    }
    if (from < 4) {
      await db.execute(createItemCategoriesSql);
      await db.execute('DROP INDEX IF EXISTS idx_item_categories_name');
      await db.execute(
        'CREATE UNIQUE INDEX IF NOT EXISTS idx_item_categories_parent_name '
        'ON item_categories(COALESCE(parent_id, 0), name COLLATE NOCASE)',
      );
      await _addColumn(db, 'items', 'category_id', 'INTEGER');
      final now = DateTime.now().toIso8601String();
      await db.execute('''
        INSERT OR IGNORE INTO item_categories (name, created_at, updated_at)
        SELECT DISTINCT TRIM(category), '$now', '$now'
        FROM items
        WHERE TRIM(COALESCE(category, '')) <> ''
      ''');
      await db.execute('''
        UPDATE items
        SET category_id = (
          SELECT c.id
          FROM item_categories c
          WHERE c.name = TRIM(items.category) COLLATE NOCASE
        )
        WHERE TRIM(COALESCE(category, '')) <> ''
      ''');
    }
    // ====== Migration v4 -> v5: بنية Local-First Sync ======
    if (from < 5) {
      await _migrate4to5(db);
    }
    // ====== v6: إضافة auth_secret للأجهزة (للتحقق من هوية الجهاز المرسل في LAN) ======
    if (from < 6) {
      await _addColumn(db, 'devices', 'auth_secret', "TEXT DEFAULT ''");
    }
    // ====== v7: إضافة أعمدة لمنع الأجهزة الملغاة + معرفات مرجعية ======
    if (from < 7) {
      await _addColumn(db, 'devices', 'revoked_at', "TEXT DEFAULT ''");
    }
    // ====== v8: فهارس إضافية لتحسين أداء sync_queue + operations ======
    if (from < 8) {
      await _tryCreateIndex(
        db,
        'idx_queue_target_status',
        'CREATE INDEX IF NOT EXISTS idx_queue_target_status ON sync_queue(target, status, next_try_at)',
      );
      await _tryCreateIndex(
        db,
        'idx_ops_ws_time',
        'CREATE INDEX IF NOT EXISTS idx_ops_ws_time ON operations(workspace_id, timestamp)',
      );
    }
    // ====== v9: حقل last_synced_op في sync_meta للمزامنة التزايدية ======
    if (from < 9) {
      // لا شيء — sync_meta موجود بالفعل، ونستخدمه كـ key-value عادي.
      await _ensureCoreSyncTables(db);
      await db.insert(
          'sync_meta',
          {
            'key': 'schemaVersion',
            'value': '9',
          },
          conflictAlgorithm: ConflictAlgorithm.replace);
    }
    // ====== v10: حماية دفاعية للتأكد من وجود sync_meta وجداول المزامنة (إصلاح عاجل). ======
    if (from < 10) {
      await _ensureCoreSyncTables(db);
      // تأكد من وجود أعمدة v6/v7 في devices إن كانت ناقصة.
      await _addColumn(db, 'devices', 'auth_secret', "TEXT DEFAULT ''");
      await _addColumn(db, 'devices', 'revoked_at', "TEXT DEFAULT ''");
      // تأكد من وجود فهارس v8.
      await _tryCreateIndex(
        db,
        'idx_queue_target_status',
        'CREATE INDEX IF NOT EXISTS idx_queue_target_status ON sync_queue(target, status, next_try_at)',
      );
      await _tryCreateIndex(
        db,
        'idx_ops_ws_time',
        'CREATE INDEX IF NOT EXISTS idx_ops_ws_time ON operations(workspace_id, timestamp)',
      );
      await db.insert(
          'sync_meta',
          {
            'key': 'schemaVersion',
            'value': '10',
          },
          conflictAlgorithm: ConflictAlgorithm.replace);
    }
    // ====== v11: عمود قناة الإشعار لكل حساب (واتساب/رسالة نصية/بدون). ======
    if (from < 11) {
      await _addColumn(
        db,
        'accounts',
        'notify_channel',
        "TEXT NOT NULL DEFAULT 'whatsapp'",
      );
      await db.insert(
          'sync_meta',
          {
            'key': 'schemaVersion',
            'value': '11',
          },
          conflictAlgorithm: ConflictAlgorithm.replace);
    }
    // ====== v12: إدارة الأجهزة: ربط كل جهاز بمستخدم + من قام بمنح الصلاحية. ======
    if (from < 12) {
      await _addColumn(db, 'devices', 'user_id', 'INTEGER');
      await _addColumn(db, 'devices', 'paired_by', 'INTEGER');
      // الجهاز الحالي (هذا الهاتف) يُربط بالمستخدم 'أنا' (المدير افتراضياً).
      try {
        final me = await db.query(
          'users',
          where: "is_me = 1 AND COALESCE(deleted_at,'') = ''",
          limit: 1,
        );
        if (me.isNotEmpty) {
          final myUid = me.first['id'];
          await db.update(
              'devices',
              {
                'user_id': myUid,
                'paired_by': myUid,
                'is_paired': 1,
              },
              where: "auth_secret <> '' AND revoked_at = ''");
        }
      } catch (_) {}
      await db.insert(
          'sync_meta',
          {
            'key': 'schemaVersion',
            'value': '12',
          },
          conflictAlgorithm: ConflictAlgorithm.replace);
    }
    // ====== v13: وضع المساحة (مستقل/مرتبط) + is_owner للجهاز المالك ======
    if (from < 13) {
      await _addColumn(db, 'devices', 'is_owner', "INTEGER NOT NULL DEFAULT 0");
      // في الوضع المستقل (قبل أي اقتران)، الجهاز المحلي هو المالك.
      final localDev = await db.query(
        'devices',
        where: "auth_secret <> '' AND COALESCE(revoked_at,'') = ''",
        orderBy: 'created_at ASC',
        limit: 1,
      );
      if (localDev.isNotEmpty) {
        final ownerDeviceId = localDev.first['id'];
        final anyPeer = await db.query(
          'devices',
          where: "id <> ? AND is_paired = 1 AND COALESCE(revoked_at,'') = ''",
          whereArgs: [ownerDeviceId],
          limit: 1,
        );
        // إذا لا يوجد جهاز آخر فهذا الجهاز هو المالك (وضع مستقل).
        if (anyPeer.isEmpty) {
          await db.update(
            'devices',
            {'is_owner': 1},
            where: 'id = ?',
            whereArgs: [ownerDeviceId],
          );
          await db.insert(
              'sync_meta',
              {
                'key': 'workspaceMode',
                'value': 'standalone',
              },
              conflictAlgorithm: ConflictAlgorithm.replace);
        }
      }
      await db.insert(
          'sync_meta',
          {
            'key': 'schemaVersion',
            'value': '13',
          },
          conflictAlgorithm: ConflictAlgorithm.replace);
    }
    // ====== v14: الطرد التلقائي + عدم قدرة العضو على الخروج بنفسه ======
    if (from < 14) {
      await _addColumn(db, 'devices', 'expelled_at', "TEXT DEFAULT ''");
      await db.insert(
          'sync_meta',
          {
            'key': 'schemaVersion',
            'value': '14',
          },
          conflictAlgorithm: ConflictAlgorithm.replace);
    }
    // ====== v15: حالة مزامنة مستقلة لكل عملية (بجانب status الأصلية). ======
    if (from < 15) {
      await _addColumn(
        db,
        'transactions',
        'sync_state',
        "TEXT NOT NULL DEFAULT 'local'",
      );
      await db.insert(
          'sync_meta',
          {
            'key': 'schemaVersion',
            'value': '15',
          },
          conflictAlgorithm: ConflictAlgorithm.replace);
    }
    // ====== v16: إصلاح بذرة المستخدم — تحويل manager→admin وإعطاء كل الصلاحيات ======
    if (from < 16) {
      try {
        await db.execute("UPDATE users SET role='admin' WHERE role='manager'");
        await db.execute(
          "UPDATE users SET permissions='add_tx,edit_tx,delete_tx,view_reports,export,manage_backup,manage_users,approve_vouchers' WHERE role='admin' AND (permissions IS NULL OR TRIM(permissions)='')",
        );
      } catch (_) {}
    }
    // ====== v18: ربط الإشعار بالكيان (فتح العملية من الإشعار) ======
    if (from < 18) {
      await _addColumn(db, 'notifications', 'entity_type', "TEXT DEFAULT ''");
      await _addColumn(db, 'notifications', 'entity_id', "TEXT DEFAULT ''");
    }
    // ====== v19: توحيد workspaceMode — 'managed' القديمة تصبح 'host' ======
    if (from < 19) {
      try {
        await db.update('sync_meta', {'value': 'host'},
            where: "key = 'workspaceMode' AND value = 'managed'");
        await db.update('settings', {'value': 'host'},
            where: "key = 'workspaceMode' AND value = 'managed'");
      } catch (_) {}
    }
    // ====== v20: تجزئة SHA-256 لمرفقات العمليات المالية (جلب عبر LAN) ======
    if (from < 20) {
      await _addColumn(
          db, 'transactions', 'attachment_hash', "TEXT DEFAULT ''");
    }
    // ====== v21 (دفعة 57): عزل المساحات + حذف ناعم للدردشة ======
    if (from < 21) {
      await migrateToV21(db);
    }
    // ====== v22 (دفعة 58): اجتثاث LAN — إسقاط op_deliveries وأعمدة الشبكة ======
    if (from < 22) {
      await migrateToV22(db);
    }
    // ====== v23 (2026-09-22): شجرة الفئات — عمود parent_id ======
    if (from < 23) {
      await migrateToV23(db);
    }
    // ====== v24 (2026-09-22): أقسام المتجر — عمود section_id ======
    // كان migrateToV24 معرّفاً ولا يستدعيه أحد: قاعدة مُرقّاة لا تمرّ بـ
    // onCreate (الجدول موجود أصلاً) فتبقى بلا section_id، وأول إضافة فئة
    // تفشل بـ «table item_categories has no column named section_id».
    if (from < 24) {
      await migrateToV24(db);
    }
    // ====== v25 (2026-09-24): الهوية البصرية — icon_key/color_hex/image_path ======
    if (from < 25) {
      await migrateToV25(db);
    }
    // ====== v26 (2026-09-24): نظام الترقيم السريع PLU ======
    if (from < 26) {
      await migrateToV26(db);
    }
    // ====== v27 (R3): ترحيل فواتير الآجل والمديونيات التاريخية من revenue إلى debit ======
    if (from < 27) {
      await migrateToV27(db);
    }
    // ====== v28: تحرير جدول devices من قيود المفاتيح الأجنبية الصلبة لدعم المزامنة التزايدية ======
    if (from < 28) {
      await migrateToV22(db);
    }
    // ====== v29: عمود original_tx_id المفهرس على جدول transactions ======
    if (from < 29) {
      await migrateToV29(db);
    }
    // ====== v30: عمود استبعاد النواقص + فهرس الفئات المركّب (D1/D2/D4) ======
    if (from < 30) {
      await migrateToV30(db);
    }
    // ====== v31: تعليق الآجل، صلاحية المنتجات، فواتير المشتريات، تكلفة الفاتورة، التذكيرات ======
    if (from < 31) {
      await migrateToV31(db);
    }
    // ====== v32: فهارس مركّبة لحركات المخزون ======
    if (from < 32) {
      await migrateToV32(db);
    }
    // ====== v33: نظام الوحدات المتعددة ومعامل التحويل ======
    if (from < 33) {
      await migrateToV33(db);
    }
    // ====== v34: تعدد المستخدمين لكل جهاز + الورديات + إشعارات الدوام ======
    if (from < 34) {
      await migrateToV34(db);
    }
    // ====== v35: عزل إجمالي الجهاز + الصناديق + المصروفات + المخازن + الموظفون ======
    if (from < 35) {
      await migrateToV35(db);
    }
    // ====== v36: دفتر أستاذ المخزون غير القابل للتعديل + طبقة WAC المنفصلة ======
    if (from < 36) {
      await migrateToV36(db);
    }
    // ====== v17: ضمان المخطط الكامل عند كل فتح (إصلاح قواعد ويندوز الناقصة) ======
    // أي جدول ناقص من بناء سابق يُنشأ، والبذرة idempotent. هذا يغلق نهائيًا
    // خطأ "table workspaces already exists" و"تعذّر تحميل الفئات/الإعدادات".
    await ensureFullSchema(db);
    await db.insert(
        'sync_meta',
        {
          'key': 'schemaVersion',
          // (دفعة 57) كان مثبتاً '17' يدوياً — يتبع _version تلقائياً الآن.
          'value': '$_version',
        },
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  /// Migration v4 → v5: إضافة جداول المزامنة + أعمدة workspace/deleted للجداول القديمة.
  /// Migration v20 → v21 (دفعة 57 — التحصين الشامل):
  ///  1) notifications.workspace_id — عزل الإشعارات بين المساحات (كانت
  ///     تتسرب نظرياً عند تبديل المجموعة على نفس الجهاز).
  ///  2) currencies: مفتاح مركّب (code, workspace_id) بدل code وحده —
  ///     تعديل سعر صرف في مجموعة لا يلوّث الأخرى.
  ///  3) messages/conversations: أعمدة deleted_at/deleted_by/sync_state —
  ///     حذف الدردشة يصبح ناعماً قابلاً للمزامنة المتماثلة بين الأجهزة.
  /// عامة (public) لأن ensureFullSchema تستدعيها أيضاً للقواعد الجديدة.
  static Future<void> migrateToV21(Database db) async {
    // 1) عزل الإشعارات.
    await _addColumn(
        db, 'notifications', 'workspace_id', "TEXT NOT NULL DEFAULT 'default'");
    await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_notif_ws ON notifications(workspace_id)');

    // 2) currencies بمفتاح مركّب: SQLite لا يدعم تعديل PK — إعادة بناء.
    //    idempotent: إن كان الجدول الجديد مبنياً (فهرس التحقق موجود) نتخطى.
    //    يتم تعطيل PRAGMA foreign_keys خارج الـ transaction قبل DROP/RENAME ثم إعادته.
    final already = await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type='index' AND name='idx_curr_pk_v21'");
    if (already.isEmpty) {
      await db.execute('PRAGMA foreign_keys = OFF');
      try {
        await db.transaction((txn) async {
          await txn.execute('''
            CREATE TABLE IF NOT EXISTS currencies_v21 (
              code    TEXT NOT NULL,
              workspace_id TEXT NOT NULL DEFAULT 'default',
              name    TEXT NOT NULL,
              symbol  TEXT NOT NULL,
              decimal INTEGER NOT NULL DEFAULT 0,
              rate    REAL NOT NULL DEFAULT 1,
              deleted_at TEXT DEFAULT '',
              PRIMARY KEY (code, workspace_id)
            )''');
          await txn.execute('''
            INSERT OR IGNORE INTO currencies_v21
              (code, workspace_id, name, symbol, decimal, rate, deleted_at)
            SELECT code, COALESCE(workspace_id,'default'), name, symbol,
                   decimal, rate, COALESCE(deleted_at,'')
            FROM currencies''');
          await txn.execute('DROP TABLE currencies');
          await txn.execute('ALTER TABLE currencies_v21 RENAME TO currencies');
          await txn.execute('CREATE UNIQUE INDEX IF NOT EXISTS idx_curr_pk_v21 '
              'ON currencies(code, workspace_id)');
        });
      } finally {
        await db.execute('PRAGMA foreign_keys = ON');
      }
    }

    // 3) حذف ناعم للدردشة.
    await _addColumn(db, 'messages', 'deleted_at', "TEXT DEFAULT ''");
    await _addColumn(db, 'messages', 'deleted_by', "TEXT DEFAULT ''");
    await _addColumn(db, 'messages', 'sync_state', "TEXT DEFAULT 'synced'");
    await _addColumn(db, 'conversations', 'deleted_at', "TEXT DEFAULT ''");
    await _addColumn(db, 'conversations', 'deleted_by', "TEXT DEFAULT ''");
    await _addColumn(
        db, 'conversations', 'sync_state', "TEXT DEFAULT 'synced'");
  }

  /// Migration v21 → v22 (دفعة 58 — اجتثاث LAN نهائياً):
  ///  1) إسقاط جدول op_deliveries (تتبع تسليم LAN لكل جهاز) — معيار
  ///     التسليم اليوم سحابي: operations.synced=1 يعني وصلت الجميع.
  ///  2) إعادة بناء devices بلا عمودَي ip_address/port (لا اتصال مباشر
  ///     بين الأجهزة بعد اليوم — Firebase RTDB هو الناقل الوحيد).
  ///  3) تطهير مفاتيح إعدادات LAN التاريخية.
  /// idempotent بالكامل — تُستدعى أيضاً من ensureFullSchema عند كل فتح.
  static Future<void> migrateToV22(Database db) async {
    await db.execute('DROP TABLE IF EXISTS op_deliveries');
    // إعادة بناء devices إن كانت أعمدة LAN ما تزال موجودة أو بقيت قيود المفاتيح
    // الأجنبية القديمة التي تعيق المزامنة التزايدية (FOREIGN KEY 787).
    final cols = await db.rawQuery('PRAGMA table_info(devices)');
    final names = cols.map((c) => '${c['name']}').toSet();
    final fks = await db.rawQuery('PRAGMA foreign_key_list(devices)');
    if (names.contains('ip_address') ||
        names.contains('port') ||
        fks.isNotEmpty) {
      await db.execute('PRAGMA foreign_keys = OFF');
      try {
        await db.transaction((txn) async {
          await txn.execute('''
            CREATE TABLE IF NOT EXISTS devices_v22 (
              id             TEXT PRIMARY KEY,
              workspace_id   TEXT NOT NULL DEFAULT 'default',
              name           TEXT NOT NULL DEFAULT '',
              platform       TEXT DEFAULT '',
              app_version    TEXT DEFAULT '',
              last_seen_at   TEXT DEFAULT '',
              last_sync_at   TEXT DEFAULT '',
              pair_token     TEXT DEFAULT '',
              pair_token_exp TEXT DEFAULT '',
              auth_secret    TEXT DEFAULT '',
              revoked_at     TEXT DEFAULT '',
              expelled_at    TEXT DEFAULT '',
              user_id        INTEGER,
              paired_by      INTEGER,
              is_paired      INTEGER NOT NULL DEFAULT 1,
              is_owner       INTEGER NOT NULL DEFAULT 0,
              created_at     TEXT NOT NULL DEFAULT '',
              updated_at     TEXT NOT NULL DEFAULT ''
            )''');
          await txn.execute('''
            INSERT OR IGNORE INTO devices_v22
              (id, workspace_id, name, platform, app_version, last_seen_at,
               last_sync_at, pair_token, pair_token_exp, auth_secret,
               revoked_at, expelled_at, user_id, paired_by, is_paired,
               is_owner, created_at, updated_at)
            SELECT id, workspace_id, name, COALESCE(platform,''),
                   COALESCE(app_version,''), COALESCE(last_seen_at,''),
                   COALESCE(last_sync_at,''), COALESCE(pair_token,''),
                   COALESCE(pair_token_exp,''), COALESCE(auth_secret,''),
                   COALESCE(revoked_at,''), COALESCE(expelled_at,''),
                   user_id, paired_by, COALESCE(is_paired,1),
                   COALESCE(is_owner,0), COALESCE(created_at,''), COALESCE(updated_at,'')
            FROM devices''');
          await txn.execute('DROP TABLE devices');
          await txn.execute('ALTER TABLE devices_v22 RENAME TO devices');
        });
      } finally {
        await db.execute('PRAGMA foreign_keys = ON');
      }
    }
    // مفاتيح LAN التاريخية في settings — لم يعد يقرؤها أحد.
    try {
      await db.delete('settings',
          where: "key IN ('lanSyncEnabled', 'lastLanSync')");
    } catch (_) {}
  }

  /// (2026-09-22) هرمية القسم → الفئة → الصنف:
  ///   • جدول sections (أقسام المتجر).
  ///   • section_id في item_categories و items (اختياري — الفئة بلا قسم
  ///     تُصنَّف تلقائياً تحت «عام»).
  /// idempotent وآمن على القواعد القديمة: كل الفئات والأصناف القائمة تبقى
  /// بلا قسم محدد حتى يختار المستخدم، ويُنشأ قسم «عام» عند الحاجة.
  static Future<void> migrateToV24(Database db) async {
    await db.execute(createSectionsSql);
    try {
      await db.execute(
          'CREATE INDEX IF NOT EXISTS idx_sections_ws '
          'ON sections(workspace_id)');
    } catch (_) {}
    await _addColumn(db, 'item_categories', 'section_id', 'INTEGER');
    await _addColumn(db, 'items', 'section_id', 'INTEGER');
    try {
      await db.execute(
          'CREATE INDEX IF NOT EXISTS idx_cat_section '
          'ON item_categories(section_id)');
    } catch (_) {}
    try {
      await db.execute(
          'CREATE INDEX IF NOT EXISTS idx_items_section '
          'ON items(section_id)');
    } catch (_) {}
  }

  /// (2026-09-22) شجرة الفئات: إضافة عمود parent_id إلى item_categories
  /// وفهرسه. idempotent — آمن على القواعد الجديدة والقديمة معاً، ولا يغيّر
  /// أي بيانات: كل الفئات القائمة تبقى جذوراً (parent_id = NULL).
  /// Migration v25 → v26 (2026-09-24): **نظام الترقيم السريع (PLU)**.
  ///
  /// يمنح كل صنف رقماً تسلسلياً فريداً يبدأ من 1 بترتيب هرمي
  /// (قسم ← فئة ← صنف)، ثم **يثبت للأبد**: لا يُعاد ترتيبه عند أي فرز،
  /// ولا يُعاد استخدام رقم صنف محذوف. الأرقام موجودة للبحث السريع
  /// (`7` + Enter يضيف حبة، `7*3` يضيف ثلاثاً) وليست للعرض على البطاقة.
  static Future<void> migrateToV26(Database db) async {
    await _addColumn(db, 'items', 'plu', 'INTEGER');
    try {
      await db.execute('CREATE INDEX IF NOT EXISTS idx_items_plu ON items(plu)');
    } catch (_) {}

    // الأصناف التي بلا رقم فقط (التعبئة idempotent وتعمل على أي قاعدة).
    final rows = await db.rawQuery('''
      SELECT i.id AS id, COALESCE(i.workspace_id, 'default') AS ws_id
      FROM items i
      LEFT JOIN item_categories c ON c.id = i.category_id
      LEFT JOIN sections s ON s.id = COALESCE(i.section_id, c.section_id)
      WHERE i.plu IS NULL
      ORDER BY (s.name IS NULL), s.name,
               (c.name IS NULL), c.name,
               i.name, i.id
    ''');
    if (rows.isNotEmpty) {
      final nextByWs = <String, int>{};
      final batch = db.batch();
      for (final r in rows) {
        final wsId = ('${r['ws_id'] ?? defaultWorkspaceIdConst}').trim();
        final effectiveWs = wsId.isEmpty ? defaultWorkspaceIdConst : wsId;
        final next = nextByWs[effectiveWs] ??
            await nextPlu(db, workspaceId: effectiveWs);
        batch.update('items', {'plu': next},
            where: 'id = ?', whereArgs: [r['id']]);
        nextByWs[effectiveWs] = next + 1;
      }
      await batch.commit(noResult: true);
      for (final entry in nextByWs.entries) {
        try {
          await db.insert(
            'sync_meta',
            {'key': 'last_plu:${entry.key}', 'value': '${entry.value - 1}'},
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
        } catch (_) {}
      }
    }

    // معالجة الباركودات القديمة القصيرة (< 5 خانات) تلقائياً في الخلفية
    await upgradeLegacyShortBarcodes(db);
  }

  /// معالجة الباركودات القديمة القصيرة (أقل من 5 خانات) تلقائياً في الخلفية
  /// عبر تكرار الأرقام أو إكمالها لتصل إلى 5 خانات فأكثر دون تدخل المستخدم،
  /// لمنع التداخل مع الأرقام التسلسلية للأصناف (1 .. 9999).
  static String expandShortBarcode(String rawSku, {Set<String>? usedSkus}) {
    final clean = rawSku.trim();
    if (clean.isEmpty || clean.length >= 5) return clean;
    final buf = StringBuffer(clean);
    var idx = 0;
    while (buf.length < 5) {
      buf.write(clean[idx % clean.length]);
      idx++;
    }
    var candidate = buf.toString();
    final asInt = int.tryParse(candidate);
    if (asInt != null && asInt < 10000) {
      candidate = '${10000 + asInt}';
    }
    if (usedSkus != null) {
      var suffix = 1;
      final base = candidate;
      while (usedSkus.contains(candidate)) {
        candidate = '$base$suffix';
        suffix++;
      }
      usedSkus.add(candidate);
    }
    return candidate;
  }

  /// ترقية كافة الباركودات القصيرة القديمة (< 5 خانات) في جدول الأصناف تلقائياً بالخلفية.
  static Future<int> upgradeLegacyShortBarcodes(Database db) async {
    try {
      final shortRows = await db.rawQuery(
        "SELECT id, sku FROM items WHERE sku IS NOT NULL AND TRIM(sku) != '' AND LENGTH(TRIM(sku)) < 5",
      );
      if (shortRows.isEmpty) return 0;

      final allSkuRows = await db.rawQuery(
        "SELECT sku FROM items WHERE sku IS NOT NULL AND TRIM(sku) != ''",
      );
      final usedSkus = <String>{
        for (final r in allSkuRows) '${r['sku'] ?? ''}'.trim(),
      };

      final batch = db.batch();
      var upgraded = 0;
      for (final r in shortRows) {
        final id = r['id'];
        final oldSku = '${r['sku'] ?? ''}'.trim();
        if (id == null || oldSku.isEmpty || oldSku.length >= 5) continue;
        final newSku = expandShortBarcode(oldSku, usedSkus: usedSkus);
        if (newSku != oldSku) {
          batch.update(
            'items',
            {'sku': newSku},
            where: 'id = ?',
            whereArgs: [id],
          );
          upgraded++;
        }
      }
      if (upgraded > 0) {
        await batch.commit(noResult: true);
      }
      return upgraded;
    } catch (_) {
      return 0;
    }
  }

  /// أول رقم PLU متاح (MAX الحالي + 1) مقيداً بـ workspace_id الفعّال — لا يُعاد استخدام رقم محذوف أبداً.
  static Future<int> nextPlu(DatabaseExecutor db, {String? workspaceId}) async {
    try {
      final rawWs = (workspaceId ?? _activeWorkspaceId).trim();
      final effectiveWs = rawWs.isEmpty ? defaultWorkspaceIdConst : rawWs;
      final rows = await db.rawQuery(
        "SELECT COALESCE(MAX(plu), 0) AS m FROM items "
        "WHERE COALESCE(workspace_id, 'default') IN (?, ?)",
        [effectiveWs, defaultWorkspaceIdConst],
      );
      var maxPlu = ((rows.first['m'] ?? 0) as num).toInt();
      try {
        final metaRows = await db.query(
          'sync_meta',
          columns: ['value'],
          where: 'key IN (?, ?)',
          whereArgs: ['last_plu:$effectiveWs', 'last_plu:default'],
        );
        for (final mr in metaRows) {
          final v = int.tryParse('${mr['value'] ?? ''}') ?? 0;
          if (v > maxPlu) maxPlu = v;
        }
      } catch (_) {}
      return maxPlu + 1;
    } catch (_) {
      return 1;
    }
  }

  /// Migration v26 → v27 (R3 — معالجة فجوة ترحيل الأرصدة القديمة):
  /// فحص كافة السجلات في جدول `transactions` التي تحمل `type = 'revenue'`
  /// ولديها `account_id IS NOT NULL` وكانت مسجلة كبيع آجل
  /// (`payment_method == 'credit'` أو المتبقي منها دين)، وترقية نوعها
  /// تلقائياً إلى `type = 'debit'` لضمان عدم تلاشي ديونها القديمة من أرصدة
  /// العملاء بعد ضبط `opEffect`.
  static Future<void> migrateToV27(Database db) async {
    await migrateLegacyCreditRevenueToDebit(db);
  }

  /// Migration v28 → v29 (M3): إضافة عمود `original_tx_id` مفهرس في `transactions`
  /// وتعبئته تلقائياً من السجلات القديمة التي تحتوي على `[ORIG_TX:<id>]` في `notes`.
  static Future<void> migrateToV29(Database db) async {
    await _addColumn(db, 'transactions', 'original_tx_id', 'TEXT');
    await _tryCreateIndex(
      db,
      'idx_tx_original_tx_id',
      'CREATE INDEX IF NOT EXISTS idx_tx_original_tx_id ON transactions(original_tx_id)',
    );
    try {
      final rows = await db.query(
        'transactions',
        columns: ['id', 'notes'],
        where:
            "(original_tx_id IS NULL OR original_tx_id = '') AND notes LIKE '%[ORIG_TX:%'",
      );
      final rx = RegExp(r'\[ORIG_TX:([^\]]+)\]');
      for (final r in rows) {
        final id = r['id'];
        final notes = '${r['notes'] ?? ''}';
        final m = rx.firstMatch(notes);
        final origId = m?.group(1)?.trim() ?? '';
        if (id != null && origId.isNotEmpty) {
          await db.update(
            'transactions',
            {'original_tx_id': origId},
            where: 'id = ?',
            whereArgs: [id],
          );
        }
      }
    } catch (_) {}
  }

  /// (3.98.39 — D1/D2/D4) Migration v29 → v30:
  ///  • إضافة عمود `items.exclude_from_shortages` (كان يُكتب في INSERT/UPDATE
  ///    بلا هجرة، فيفشل الحفظ على كل جهاز مُرقّى برسالة «تعارض بيانات»).
  ///  • فهرس `idx_items_shortage` لتسريع قائمة النواقص.
  ///  • استبدال فهرس فرادة اسم الفئة العالمي بفهرس مركّب (الأب + الاسم)
  ///    حتى تعمل الفئات الفرعية المتشابهة الأسماء تحت أبوين مختلفين.
  /// idempotent بالكامل: آمنة عند كل فتح وعند الهجرة.
  static Future<void> migrateToV30(Database db) async {
    await _addColumn(
      db,
      'items',
      'exclude_from_shortages',
      'INTEGER NOT NULL DEFAULT 0',
    );
    await _tryCreateIndex(
      db,
      'idx_items_shortage',
      'CREATE INDEX IF NOT EXISTS idx_items_shortage '
          'ON items(exclude_from_shortages)',
    );
    await _tryCreateIndex(
      db,
      'idx_item_categories_parent_name',
      'CREATE UNIQUE INDEX IF NOT EXISTS idx_item_categories_parent_name '
          'ON item_categories(COALESCE(parent_id, 0), name COLLATE NOCASE)',
    );
    // الفهرس العالمي القديم يمنع تكرار اسم الفئة تحت أبوين مختلفين.
    try {
      await db.execute('DROP INDEX IF EXISTS idx_item_categories_name');
    } catch (_) {}
    try {
      await db.insert(
        'sync_meta',
        {'key': 'schema_ensured_v', 'value': '30'},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    } catch (_) {}
  }

  /// (3.98.63 — v31) Migration v30 → v31:
  ///  • أعمدة تعليق البيع الآجل على الحسابات (`is_suspended`, `suspended_at`, `suspended_reason`, `suspended_by`).
  ///  • حقل تاريخ الصلاحية الاختياري للأصناف (`items.expiry_date`) وفهرسه.
  ///  • حفظ تكلفة الوحدة وقت البيع (`transaction_items.cost_price`, `cost_currency`) لأرباح نقطة البيع.
  ///  • تصنيف نوع المستند (`transactions.doc_kind`) لفصل فواتير المشتريات عن المبيعات.
  ///  • جدول التذكيرات والتنبيهات اليدوية (`reminders`).
  /// idempotent بالكامل: آمنة عند كل فتح وبعد استعادة أي نسخة احتياطية قديمة.
  static Future<void> migrateToV31(Database db) async {
    await _addColumn(
      db,
      'accounts',
      'is_suspended',
      'INTEGER NOT NULL DEFAULT 0',
    );
    await _addColumn(db, 'accounts', 'suspended_at', "TEXT DEFAULT ''");
    await _addColumn(db, 'accounts', 'suspended_reason', "TEXT DEFAULT ''");
    await _addColumn(db, 'accounts', 'suspended_by', 'INTEGER');

    await _addColumn(db, 'items', 'expiry_date', "TEXT DEFAULT ''");
    await _tryCreateIndex(
      db,
      'idx_items_expiry',
      'CREATE INDEX IF NOT EXISTS idx_items_expiry ON items(expiry_date)',
    );

    await _addColumn(
      db,
      'transaction_items',
      'cost_price',
      'REAL NOT NULL DEFAULT 0',
    );
    await _addColumn(
      db,
      'transaction_items',
      'cost_currency',
      "TEXT DEFAULT ''",
    );

    await _addColumn(db, 'transactions', 'doc_kind', "TEXT DEFAULT ''");
    await _tryCreateIndex(
      db,
      'idx_tx_doc_kind',
      'CREATE INDEX IF NOT EXISTS idx_tx_doc_kind ON transactions(doc_kind)',
    );

    await db.execute(createRemindersSql);
    await _tryCreateIndex(
      db,
      'idx_rem_ws_due',
      'CREATE INDEX IF NOT EXISTS idx_rem_ws_due ON reminders(workspace_id, due_at)',
    );
    await _tryCreateIndex(
      db,
      'idx_rem_acc',
      'CREATE INDEX IF NOT EXISTS idx_rem_acc ON reminders(account_id)',
    );

    try {
      await db.insert(
        'sync_meta',
        {'key': 'schema_ensured_v', 'value': '31'},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    } catch (_) {}
  }

  /// (v32) فهارس مركّبة لجدول `stock_moves`: تسريع استعلام سجل حركات الصنف
  /// (`WHERE item_id = ? AND deleted_at = '' ORDER BY date, created_at, id`).
  static Future<void> migrateToV32(Database db) async {
    await _tryCreateIndex(
      db,
      'idx_stock_moves_item_date',
      'CREATE INDEX IF NOT EXISTS idx_stock_moves_item_date ON stock_moves(item_id, date, created_at, id)',
    );
    await _tryCreateIndex(
      db,
      'idx_stock_moves_item_del',
      'CREATE INDEX IF NOT EXISTS idx_stock_moves_item_del ON stock_moves(item_id, deleted_at, date)',
    );
    try {
      await db.insert(
        'sync_meta',
        {'key': 'schema_ensured_v', 'value': '32'},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    } catch (_) {}
  }

  /// (v33) نظام الوحدات المتعددة ومعامل التحويل:
  /// - `items.units_json`: مصفوفة JSON لوحدات التعبئة الإضافية ومعامل التحويل والباركود.
  /// - `transaction_items.unit_factor`: معامل التحويل اللحظي وقت الحركة (تاريخي محصّن).
  static Future<void> migrateToV33(Database db) async {
    await _addColumn(db, 'items', 'units_json', "TEXT NOT NULL DEFAULT '[]'");
    await _addColumn(
      db,
      'transaction_items',
      'unit_factor',
      'REAL NOT NULL DEFAULT 1',
    );
    try {
      await db.insert(
        'sync_meta',
        {'key': 'schema_ensured_v', 'value': '33'},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    } catch (_) {}
  }

  /// (v34) تعدد المستخدمين لكل جهاز وإدارة الورديات وإشعارات نهاية الدوام.
  static Future<void> migrateToV34(Database db) async {
    await _addColumn(db, 'users', 'device_id', "TEXT DEFAULT ''");
    await _addColumn(db, 'users', 'shift_end_time', "TEXT DEFAULT ''");
    await _addColumn(db, 'users', 'shift_notify', 'INTEGER NOT NULL DEFAULT 1');
    await _addColumn(db, 'transactions', 'shift_id', 'INTEGER');
    await _addColumn(db, 'vouchers', 'shift_id', 'INTEGER');
    await db.execute(createWorkShiftsSql);
    await _tryCreateIndex(
      db,
      'idx_tx_shift_id',
      'CREATE INDEX IF NOT EXISTS idx_tx_shift_id ON transactions(shift_id)',
    );
    await _tryCreateIndex(
      db,
      'idx_work_shifts_ws_dev',
      'CREATE INDEX IF NOT EXISTS idx_work_shifts_ws_dev ON work_shifts(workspace_id, device_id, status)',
    );
    await _tryCreateIndex(
      db,
      'idx_work_shifts_user_open',
      'CREATE INDEX IF NOT EXISTS idx_work_shifts_user_open ON work_shifts(user_id, opened_at)',
    );
    try {
      await insert(
        db,
        'sync_meta',
        {'key': 'schema_ensured_v', 'value': '34'},
      );
    } catch (_) {}
  }

  static Future<void> insert(
    Database db,
    String table,
    Map<String, Object?> values,
  ) =>
      db.insert(table, values, conflictAlgorithm: ConflictAlgorithm.replace);

  /// (v35) المنظومة المحاسبية المتكاملة + عزل إجمالي الوارد والمبيعات للجهاز:
  ///  - transactions.device_id, cashbox_id, warehouse_id, expense_category_id
  ///  - vouchers.cashbox_id, stock_moves.warehouse_id, transaction_items.warehouse_id
  ///  - work_shifts cash custody columns
  ///  - cashboxes, cashbox_moves, expense_categories
  ///  - warehouses, warehouse_stocks, warehouse_transfers, warehouse_transfer_items
  ///  - employees, employee_ledger
  /// idempotent بالكامل.
  static Future<void> migrateToV35(
    DatabaseExecutor db, {
    String? workspaceId,
    bool allowCreateMainWarehouse = true,
  }) async {
    await _addColumn(db, 'transactions', 'device_id', "TEXT DEFAULT ''");
    await _addColumn(db, 'transactions', 'cashbox_id', 'INTEGER');
    await _addColumn(db, 'transactions', 'warehouse_id', 'INTEGER');
    await _addColumn(db, 'transactions', 'expense_category_id', 'INTEGER');
    await _addColumn(db, 'vouchers', 'cashbox_id', 'INTEGER');
    await _addColumn(db, 'stock_moves', 'warehouse_id', 'INTEGER');
    await _addColumn(db, 'transaction_items', 'warehouse_id', 'INTEGER');
    await _addColumn(db, 'work_shifts', 'cashbox_id', 'INTEGER');
    await _addColumn(db, 'work_shifts', 'opening_cash', 'REAL NOT NULL DEFAULT 0');
    await _addColumn(
        db, 'work_shifts', 'closing_cash_expected', 'REAL NOT NULL DEFAULT 0');
    await _addColumn(
        db, 'work_shifts', 'closing_cash_actual', 'REAL NOT NULL DEFAULT 0');
    await _addColumn(db, 'work_shifts', 'cash_variance', 'REAL NOT NULL DEFAULT 0');

    await db.execute(createCashboxesSql);
    await db.execute(createCashboxMovesSql);
    await db.execute(createExpenseCategoriesSql);
    await db.execute(createWarehousesSql);
    await db.execute(createWarehouseStocksSql);
    await db.execute(createWarehouseTransfersSql);
    await db.execute(createWarehouseTransferItemsSql);
    await db.execute(createEmployeesSql);
    await db.execute(createEmployeeLedgerSql);

    await _tryCreateIndex(
      db,
      'idx_tx_device_id',
      'CREATE INDEX IF NOT EXISTS idx_tx_device_id ON transactions(device_id)',
    );
    await _tryCreateIndex(
      db,
      'idx_tx_cashbox_id',
      'CREATE INDEX IF NOT EXISTS idx_tx_cashbox_id ON transactions(cashbox_id)',
    );
    await _tryCreateIndex(
      db,
      'idx_tx_warehouse_id',
      'CREATE INDEX IF NOT EXISTS idx_tx_warehouse_id ON transactions(warehouse_id)',
    );
    await _tryCreateIndex(
      db,
      'idx_cashbox_moves_cb',
      'CREATE INDEX IF NOT EXISTS idx_cashbox_moves_cb ON cashbox_moves(cashbox_id, date)',
    );
    await _tryCreateIndex(
      db,
      'idx_wh_stocks_item',
      'CREATE INDEX IF NOT EXISTS idx_wh_stocks_item ON warehouse_stocks(item_id, warehouse_id)',
    );
    await _tryCreateIndex(
      db,
      'idx_emp_ledger_emp',
      'CREATE INDEX IF NOT EXISTS idx_emp_ledger_emp ON employee_ledger(employee_id, date)',
    );
    await _tryCreateIndex(
      db,
      'idx_ops_type_op_entity',
      'CREATE INDEX IF NOT EXISTS idx_ops_type_op_entity ON operations(entity_type, op_type, entity_id)',
    );
    // [PRF-C1] فهارس الأداء الحرجة لمنع Full Table Scan عند 10,000+ عملية وصنف
    await _tryCreateIndex(
      db,
      'idx_cashbox_moves_tx',
      'CREATE INDEX IF NOT EXISTS idx_cashbox_moves_tx ON cashbox_moves(tx_id)',
    );
    await _tryCreateIndex(
      db,
      'idx_cashbox_moves_voucher',
      'CREATE INDEX IF NOT EXISTS idx_cashbox_moves_voucher ON cashbox_moves(voucher_id)',
    );
    await _tryCreateIndex(
      db,
      'idx_tx_items_item',
      'CREATE INDEX IF NOT EXISTS idx_tx_items_item ON transaction_items(item_id)',
    );
    await _tryCreateIndex(
      db,
      'idx_stock_moves_wh_date',
      'CREATE INDEX IF NOT EXISTS idx_stock_moves_wh_date ON stock_moves(warehouse_id, date)',
    );
    await _tryCreateIndex(
      db,
      'idx_stock_moves_acc',
      'CREATE INDEX IF NOT EXISTS idx_stock_moves_acc ON stock_moves(account_id)',
    );
    await _tryCreateIndex(
      db,
      'idx_tx_ws_del_date',
      'CREATE INDEX IF NOT EXISTS idx_tx_ws_del_date ON transactions(workspace_id, deleted_at, date)',
    );

    // Seed idempotent defaults (Main Cashbox, Expense Categories, Main Warehouse + Stock Backfill)
    final now = DateTime.now().toIso8601String();
    final explicitWs = (workspaceId ?? '').trim();
    final ws = explicitWs.isNotEmpty
        ? explicitWs
        : (_activeWorkspaceId.trim().isEmpty
            ? defaultWorkspaceIdConst
            : _activeWorkspaceId.trim());

    try {
      final isMember = await isMemberWorkspace(db);
      final cbRows = await db.query(
        'cashboxes',
        columns: ['id'],
        where: "workspace_id = ? AND COALESCE(deleted_at, '') = ''",
        whereArgs: [ws],
        limit: 1,
      );
      if (cbRows.isEmpty) {
        // يُمنع على أجهزة الأعضاء إنشاء صندوق رئيسي محلي بـ AUTOINCREMENT عشوائي (1/2/3).
        if (allowCreateMainWarehouse && !isMember) {
          var defCur = 'YER';
          try {
            final stRows = await db.query(
              'settings',
              columns: ['value'],
              where: "key = 'defaultCurrency'",
              limit: 1,
            );
            if (stRows.isNotEmpty) {
              final v = '${stRows.first['value'] ?? ''}'.trim();
              if (v.isNotEmpty) defCur = v;
            }
          } catch (e) {
            debugPrint('migrateToV35 defaultCurrency warning: $e');
          }
          final canonicalCbId = canonicalMainCashboxIdForWorkspace(ws);
          await db.insert(
            'cashboxes',
            {
              'id': canonicalCbId,
              'workspace_id': ws,
              'name': 'الصندوق الرئيسي',
              'kind': 'main',
              'currency': defCur,
              'opening_balance': 0.0,
              'is_main': 1,
              'active': 1,
              'deleted_at': '',
              'created_at': now,
              'updated_at': now,
            },
            conflictAlgorithm: ConflictAlgorithm.ignore,
          );
        }
      }
      await consolidateLegacyMainCashbox(
        db,
        workspaceId: ws,
        allowCreateCanonical: allowCreateMainWarehouse && !isMember,
      );
    } catch (e) {
      debugPrint('DB migration warning (cashboxes canonicalize): $e');
    }

    try {
      final expRows = await db.query(
        'expense_categories',
        columns: ['id'],
        where: "workspace_id = ? AND COALESCE(deleted_at, '') = ''",
        whereArgs: [ws],
        limit: 1,
      );
      if (expRows.isEmpty) {
        const defaults = [
          ('إيجار', 'home_work'),
          ('كهرباء ومياه', 'bolt'),
          ('رواتب وأجور', 'badge'),
          ('نقل وشحن', 'local_shipping'),
          ('صيانة ومستلزمات', 'build'),
          ('اتصالات وإنترنت', 'wifi'),
          ('مصروفات متنوعة', 'receipt_long'),
        ];
        for (final d in defaults) {
          await db.insert('expense_categories', {
            'workspace_id': ws,
            'name': d.$1,
            'icon': d.$2,
            'monthly_budget': 0.0,
            'active': 1,
            'created_at': now,
            'updated_at': now,
          });
        }
      }
    } catch (_) {}

    try {
      int? defWhId;
      final whRows = await db.query(
        'warehouses',
        columns: ['id', 'is_default'],
        where: "workspace_id = ? AND COALESCE(deleted_at, '') = ''",
        whereArgs: [ws],
        orderBy: 'is_default DESC, id ASC',
        limit: 1,
      );
      if (whRows.isEmpty) {
        // [Phase 3] ممنوع على أجهزة الأعضاء إنشاء مخزن رئيسي محلي عشوائي.
        final isMember = await isMemberWorkspace(db);
        if (allowCreateMainWarehouse && !isMember) {
          final canonicalId = canonicalMainWarehouseIdForWorkspace(ws);
          await db.insert(
            'warehouses',
            {
              'id': canonicalId,
              'workspace_id': ws,
              'name': 'المخزن الرئيسي',
              'code': 'MAIN',
              'is_default': 1,
              'active': 1,
              'deleted_at': '',
              'created_at': now,
              'updated_at': now,
            },
            conflictAlgorithm: ConflictAlgorithm.ignore,
          );
          final checkRows = await db.query(
            'warehouses',
            columns: const ['id'],
            where: "workspace_id = ? AND COALESCE(deleted_at, '') = ''",
            whereArgs: [ws],
            orderBy: 'is_default DESC, id ASC',
            limit: 1,
          );
          defWhId = checkRows.isNotEmpty
              ? (checkRows.first['id'] as num?)?.toInt()
              : canonicalId;
        }
      } else {
        defWhId = (whRows.first['id'] as num?)?.toInt();
      }
      final consolidatedWhId = await consolidateLegacyMainWarehouse(
        db,
        workspaceId: ws,
        allowCreateCanonical: allowCreateMainWarehouse,
      );
      if (consolidatedWhId != null) defWhId = consolidatedWhId;
      if (defWhId != null) {
        // ترحيل أرصدة الأصناف الحالية في هذه المنشأة إلى المخزن الرئيسي إن لم تكن مُسجّلة بعد في warehouse_stocks.
        await db.rawInsert(
          '''
          INSERT OR IGNORE INTO warehouse_stocks (workspace_id, warehouse_id, item_id, quantity, min_quantity, updated_at)
          SELECT COALESCE(NULLIF(TRIM(workspace_id), ''), ?), ?, id, quantity, min_quantity, ?
          FROM items
          WHERE COALESCE(deleted_at, '') = ''
            AND COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ?
            AND id NOT IN (
              SELECT DISTINCT item_id FROM warehouse_stocks
              WHERE COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ?
            )
          ''',
          [ws, defWhId, now, ws, ws, ws, ws],
        );
      }
    } catch (_) {}

    try {
      await db.insert(
        'sync_meta',
        {'key': 'schema_ensured_v', 'value': '35'},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    } catch (e) {
      debugPrint('DB migration warning (schema_ensured_v=35): $e');
    }
  }

  /// (v36 — المرحلة 2) دفتر أستاذ المخزون الموحد غير القابل للتعديل + طبقة WAC المنفصلة:
  ///  - أعمدة `stock_moves` الاختيارية المتوافقة عكسياً:
  ///    `reverses_move_id`, `unit_cost`, `wac_after`, `qty_after`, `move_uid`
  ///  - جدول `item_valuations` لعزل متوسط التكلفة المرجح (WAC) عن الكمية الفعلية
  ///  - قيود triggers على مستوى SQLite تمنع `UPDATE`/`DELETE` على `stock_moves`
  ///    باستثناء عمليات النظام المحمية عبر [runWithStockMoveResetAllowed]
  /// idempotent بالكامل.
  static Future<void> migrateToV36(
    DatabaseExecutor db, {
    String? workspaceId,
  }) async {
    await _addColumn(db, 'stock_moves', 'warehouse_id', 'INTEGER');
    await _addColumn(db, 'stock_moves', 'reverses_move_id', 'INTEGER');
    await _addColumn(db, 'stock_moves', 'unit_cost', 'REAL NOT NULL DEFAULT 0');
    await _addColumn(db, 'stock_moves', 'wac_after', 'REAL NOT NULL DEFAULT 0');
    await _addColumn(db, 'stock_moves', 'qty_after', 'REAL');
    await _addColumn(db, 'stock_moves', 'move_uid', "TEXT DEFAULT ''");

    await db.execute(createItemValuationsSql);
    await _tryCreateIndex(
      db,
      'idx_item_valuations_ws_item',
      'CREATE INDEX IF NOT EXISTS idx_item_valuations_ws_item ON item_valuations(workspace_id, item_id)',
    );
    await _tryCreateIndex(
      db,
      'idx_stock_moves_item_wh_date',
      'CREATE INDEX IF NOT EXISTS idx_stock_moves_item_wh_date ON stock_moves(item_id, warehouse_id, date, created_at, id)',
    );
    await _tryCreateIndex(
      db,
      'idx_stock_moves_reverses',
      'CREATE INDEX IF NOT EXISTS idx_stock_moves_reverses ON stock_moves(reverses_move_id)',
    );
    await _tryCreateIndex(
      db,
      'idx_stock_moves_uid',
      'CREATE INDEX IF NOT EXISTS idx_stock_moves_uid ON stock_moves(move_uid)',
    );
    await _tryCreateIndex(
      db,
      'uq_stock_moves_ws_move_uid',
      "CREATE UNIQUE INDEX IF NOT EXISTS uq_stock_moves_ws_move_uid ON stock_moves(workspace_id, move_uid) WHERE move_uid IS NOT NULL AND TRIM(move_uid) != ''",
    );

    final now = DateTime.now().toIso8601String();
    final explicitWs = (workspaceId ?? '').trim();
    final ws = explicitWs.isNotEmpty
        ? explicitWs
        : (_activeWorkspaceId.trim().isEmpty
            ? defaultWorkspaceIdConst
            : _activeWorkspaceId.trim());

    try {
      await db.rawInsert(
        '''
        INSERT OR IGNORE INTO item_valuations
          (workspace_id, item_id, currency, wac_cost, valuation_qty, total_value, updated_at)
        SELECT
          COALESCE(NULLIF(TRIM(workspace_id), ''), ?),
          id,
          COALESCE(NULLIF(TRIM(UPPER(currency)), ''), 'YER'),
          CASE WHEN buy_price > 0 THEN ROUND(buy_price, 6) ELSE 0.0 END,
          CASE WHEN quantity > 0 THEN ROUND(quantity, 6) ELSE 0.0 END,
          CASE WHEN quantity > 0 AND buy_price > 0 THEN ROUND(quantity * buy_price, 6) ELSE 0.0 END,
          ?
        FROM items
        WHERE COALESCE(deleted_at, '') = ''
          AND COALESCE(is_deleted, 0) = 0
        ''',
        [ws, now],
      );
    } catch (_) {}

    try {
      await db.execute('''
        CREATE TRIGGER IF NOT EXISTS trg_stock_moves_no_update
        BEFORE UPDATE ON stock_moves
        WHEN COALESCE((SELECT value FROM sync_meta WHERE key = '$kAllowStockMoveResetMetaKey' LIMIT 1), '0') != '1'
        BEGIN
          SELECT RAISE(ABORT, 'STOCK_MOVES_IMMUTABLE_UPDATE_FORBIDDEN');
        END
      ''');
    } catch (e) {
      debugPrint('DB migration warning (trg_stock_moves_no_update): $e');
    }
    try {
      await db.execute('''
        CREATE TRIGGER IF NOT EXISTS trg_stock_moves_no_delete
        BEFORE DELETE ON stock_moves
        WHEN COALESCE((SELECT value FROM sync_meta WHERE key = '$kAllowStockMoveResetMetaKey' LIMIT 1), '0') != '1'
        BEGIN
          SELECT RAISE(ABORT, 'STOCK_MOVES_IMMUTABLE_DELETE_FORBIDDEN');
        END
      ''');
    } catch (e) {
      debugPrint('DB migration warning (trg_stock_moves_no_delete): $e');
    }

    try {
      await db.insert(
        'sync_meta',
        {'key': 'schema_ensured_v', 'value': '36'},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    } catch (e) {
      debugPrint('DB migration warning (schema_ensured_v=36): $e');
    }
  }

  /// (3.98.39) شبكة أمان دائمة تُستدعى عند **كل فتح** خارج بوابة
  /// `schema_ensured_v`: تضيف أي عمود حرج أُضيف للمخطط بعد إصدار قاعدة
  /// المستخدم، فلا يبقى جهاز مُرقّى عاجزاً عن الحفظ أو عن استقبال المزامنة.
  static Future<void> ensureLatestColumns(Database db) async {
    try {
      await migrateToV30(db);
    } catch (e) {
      debugPrint('DB migration warning (ensureLatestColumns/v30): $e');
    }
    try {
      await migrateToV31(db);
    } catch (e) {
      debugPrint('DB migration warning (ensureLatestColumns/v31): $e');
    }
    try {
      await migrateToV32(db);
    } catch (e) {
      debugPrint('DB migration warning (ensureLatestColumns/v32): $e');
    }
    try {
      await migrateToV33(db);
    } catch (e) {
      debugPrint('DB migration warning (ensureLatestColumns/v33): $e');
    }
    try {
      await migrateToV34(db);
    } catch (e) {
      debugPrint('DB migration warning (ensureLatestColumns/v34): $e');
    }
    try {
      await migrateToV35(db);
    } catch (e) {
      debugPrint('DB migration warning (ensureLatestColumns/v35): $e');
    }
    try {
      await migrateToV36(db);
    } catch (e) {
      debugPrint('DB migration warning (ensureLatestColumns/v36): $e');
    }
    try {
      await PharmacyDbSchema.createPharmacyTables(db);
    } catch (e) {
      debugPrint('DB migration warning (ensureLatestColumns/pharmacy): $e');
    }
    await _addColumn(
      db,
      'operations',
      'is_pre_snapshot',
      'INTEGER NOT NULL DEFAULT 0',
    );
    await _tryCreateIndex(
      db,
      'idx_ops_entity_ver',
      'CREATE INDEX IF NOT EXISTS idx_ops_entity_ver ON operations(entity_type, entity_id, version)',
    );
    await _healCatalogDates(db);
    try {
      await ApplyRemoteOp.healCorruptedItemCatalog(db);
    } catch (e) {
      debugPrint('DB migration warning (healCorruptedItemCatalog): $e');
    }
  }

  /// ترميم أي قيم `created_at` أو `updated_at` فارغة أو غير صالحة في جدولي
  /// `item_categories` و `items` لمنع خطأ `FormatException: Invalid date format`.
  static Future<void> _healCatalogDates(Database db) async {
    final nowDt = DateTime.now();
    final nowIso = nowDt.toIso8601String();
    for (final table in const ['item_categories', 'items']) {
      try {
        final badRows = await db.query(
          table,
          columns: ['id', 'created_at', 'updated_at'],
          where: "created_at IS NULL OR TRIM(CAST(created_at AS TEXT)) = '' "
              'OR datetime(created_at) IS NULL '
              "OR updated_at IS NULL OR TRIM(CAST(updated_at AS TEXT)) = '' "
              'OR datetime(updated_at) IS NULL',
        );
        if (badRows.isNotEmpty) {
          final batch = db.batch();
          for (final r in badRows) {
            final id = r['id'];
            if (id == null) continue;
            final parsedCreated = safeParseNullableDateTime(r['created_at']);
            final parsedUpdated = safeParseNullableDateTime(r['updated_at']);
            final fixedCreated =
                (parsedCreated ?? parsedUpdated ?? nowDt).toIso8601String();
            final fixedUpdated =
                (parsedUpdated ?? parsedCreated ?? nowDt).toIso8601String();
            batch.update(
              table,
              {
                'created_at': fixedCreated,
                'updated_at': fixedUpdated,
              },
              where: 'id = ?',
              whereArgs: [id],
            );
          }
          await batch.commit(noResult: true);
        }
      } catch (_) {
        try {
          await db.rawUpdate(
            'UPDATE $table SET '
            'created_at = CASE '
            "WHEN created_at IS NULL OR TRIM(CAST(created_at AS TEXT)) = '' OR datetime(created_at) IS NULL "
            'THEN ? ELSE created_at END, '
            'updated_at = CASE '
            "WHEN updated_at IS NULL OR TRIM(CAST(updated_at AS TEXT)) = '' OR datetime(updated_at) IS NULL "
            'THEN ? ELSE updated_at END '
            "WHERE created_at IS NULL OR TRIM(CAST(created_at AS TEXT)) = '' OR datetime(created_at) IS NULL "
            "OR updated_at IS NULL OR TRIM(CAST(updated_at AS TEXT)) = '' OR datetime(updated_at) IS NULL",
            [nowIso, nowIso],
          );
        } catch (_) {}
      }
    }
  }

  static Future<int> migrateLegacyCreditRevenueToDebit(Database db) async {
    var updatedCount = 0;
    try {
      final cols = await db.rawQuery('PRAGMA table_info(transactions)');
      final colNames = cols.map((c) => '${c['name']}').toSet();

      if (colNames.contains('payment_method')) {
        updatedCount += await db.rawUpdate('''
          UPDATE transactions
          SET type = 'debit'
          WHERE type = 'revenue'
            AND account_id IS NOT NULL
            AND LOWER(TRIM(COALESCE(payment_method, ''))) IN ('credit', 'partial', 'split', 'آجل', 'جزئي')
        ''');
      }

      if (colNames.contains('remaining_amount')) {
        updatedCount += await db.rawUpdate('''
          UPDATE transactions
          SET type = 'debit'
          WHERE type = 'revenue'
            AND account_id IS NOT NULL
            AND COALESCE(remaining_amount, 0) > 0
        ''');
      }

      final rows = await db.query(
        'transactions',
        where: "type = 'revenue' AND account_id IS NOT NULL",
      );
      for (final row in rows) {
        final id = row['id'];
        if (id == null) continue;
        final desc = '${row['description'] ?? ''}';
        final notes = '${row['notes'] ?? ''}';
        final category = '${row['category'] ?? ''}';
        final pm = '${row['payment_method'] ?? ''}'.trim().toLowerCase();
        final combined = '$desc\n$notes\n$category';

        var isCreditOrHasDebt = false;
        if (pm == 'credit' ||
            pm == 'partial' ||
            pm == 'split' ||
            pm.contains('آجل') ||
            pm.contains('جزئي')) {
          isCreditOrHasDebt = true;
        } else if (combined.contains('طريقة الدفع: آجل') ||
            combined.contains('طريقة الدفع: جزئي') ||
            combined.contains('مبيعات آجلة') ||
            combined.contains('مبيعات جزئية') ||
            combined.contains('بيع آجل') ||
            combined.contains('على الحساب') ||
            RegExp(
              r'payment_method\s*[:=]\s*["\x27]?(credit|partial|split)',
              caseSensitive: false,
            ).hasMatch(combined)) {
          isCreditOrHasDebt = true;
        } else {
          final remMatches = RegExp(
            r'(?:المبلغ المتبقي(?:\s*\(آجل\))?|المتبقي)\s*:\s*([^\n\r]+)',
          ).allMatches(combined);
          for (final m in remMatches) {
            final rawVal = _normalizeDigits(m.group(1) ?? '')
                .replaceAll(',', '')
                .replaceAll('٬', '');
            final numMatch = RegExp(r'[-+]?\d+(?:\.\d+)?').firstMatch(rawVal);
            if (numMatch != null) {
              final val = double.tryParse(numMatch.group(0)!) ?? 0.0;
              if (val > 0.0001) {
                isCreditOrHasDebt = true;
                break;
              }
            }
          }
        }

        if (isCreditOrHasDebt) {
          updatedCount += await db.update(
            'transactions',
            {'type': 'debit'},
            where: 'id = ?',
            whereArgs: [id],
          );
        }
      }
    } catch (_) {}
    return updatedCount;
  }

  static String _normalizeDigits(String input) {
    const arabicIndic = ['٠', '١', '٢', '٣', '٤', '٥', '٦', '٧', '٨', '٩'];
    var out = input;
    for (var i = 0; i < arabicIndic.length; i++) {
      out = out.replaceAll(arabicIndic[i], '$i');
    }
    return out;
  }


  static Future<void> migrateToV23(Database db) async {
    await _addColumn(db, 'item_categories', 'parent_id', 'INTEGER');
    try {
      await db.execute('CREATE INDEX IF NOT EXISTS idx_item_cat_parent '
          'ON item_categories(parent_id)');
    } catch (_) {}
  }

  static Future<void> _migrate4to5(Database db) async {
    // 1) إنشاء الجداول الجديدة (workspaces, devices, operations, sync_queue, sync_meta, google_auth).
    await execSchemaScript(db, createSyncSchemaSql);

    // 2) Workspace افتراضي.
    final now = DateTime.now().toIso8601String();
    await db.insert(
      'workspaces',
      {
        'id': 'default',
        'name': 'متجري',
        'owner_google_id': '',
        'owner_email': '',
        'owner_name': '',
        'created_at': now,
        'updated_at': now,
      },
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );

    // 3) إضافة أعمدة workspace_id / deleted_at للجداول الموجودة (إن لم تكن موجودة).
    const entityTables = [
      'accounts',
      'transactions',
      'vouchers',
      'currencies',
      'categories',
      'item_categories',
      'items',
      'stock_moves',
      'transaction_items',
      'users',
      'conversations',
      'messages',
      'activity',
    ];
    for (final t in entityTables) {
      await _addColumn(
        db,
        t,
        'workspace_id',
        "TEXT NOT NULL DEFAULT 'default'",
      );
      if (t != 'activity' &&
          t != 'conversations' &&
          t != 'messages' &&
          t != 'categories' &&
          t != 'transaction_items') {
        await _addColumn(db, t, 'deleted_at', "TEXT DEFAULT ''");
        await _addColumn(db, t, 'deleted_by', "INTEGER");
        await _addColumn(db, t, 'restore_op_id', "TEXT DEFAULT ''");
      }
    }
    // transaction_items & conversations/messages/activity لا تحتاج soft-delete مستقل (تتبع والديها).

    // 4) فهارس إضافية للأعمدة الجديدة.
    for (final t in [
      'accounts',
      'transactions',
      'vouchers',
      'items',
      'stock_moves',
      'users',
      'currencies',
    ]) {
      await _tryCreateIndex(
        db,
        'idx_${t}_ws',
        'CREATE INDEX IF NOT EXISTS idx_${t}_ws ON $t(workspace_id)',
      );
      await _tryCreateIndex(
        db,
        'idx_${t}_del',
        'CREATE INDEX IF NOT EXISTS idx_${t}_del ON $t(deleted_at)',
      );
    }

    // 5) إدراج sync_meta مبدئي.
    await db.insert(
        'sync_meta',
        {
          'key': 'schemaVersion',
          'value': '5',
        },
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  static Future<void> _tryCreateIndex(
    DatabaseExecutor db,
    String name,
    String sql,
  ) async {
    // IF NOT EXISTS يجعل العملية آمنة.
    final safe = sql.contains('IF NOT EXISTS')
        ? sql
        : sql.replaceFirst('CREATE INDEX', 'CREATE INDEX IF NOT EXISTS');
    await db.execute(safe);
  }

  /// إضافة عمود إن لم يكن موجودًا — آمنة للتكرار.
  static Future<void> _addColumn(
    DatabaseExecutor db,
    String table,
    String column,
    String type,
  ) async {
    final cols = await db.rawQuery('PRAGMA table_info($table)');
    if (cols.any((c) => c['name'] == column)) return;
    await db.execute('ALTER TABLE $table ADD COLUMN $column $type');
  }

  /// البيانات الأولية: العملات الثلاث ومستخدم المدير.
  /// idempotent بالكامل — يمكن استدعاؤها عند كل فتح بأمان (تتجاهل الموجود).
  static Future<void> _seed(Database db) async {
    final now = DateTime.now().toIso8601String();
    for (final c in const [
      ['YER', 'محلي', 'محلي', 0],
      ['USD', 'الدولار الأمريكي', r'$', 2],
      ['SAR', 'الريال السعودي', 'ر.س', 2],
    ]) {
      await db.insert(
        'currencies',
        {
          'code': c[0],
          'name': c[1],
          'symbol': c[2],
          'decimal': c[3],
          'rate': 1.0,
        },
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );
    }
    // المدير الافتراضي: أنشئه فقط إن لم يوجد أي مستخدم إطلاقًا
    // (حتى لا نُكرّر المستخدم في قواعد قائمة أو نكتب فوق مستخدم حقيقي).
    final users = await db.rawQuery('SELECT COUNT(*) AS c FROM users');
    final count = (users.isNotEmpty ? users.first['c'] as int? : null) ?? 0;
    if (count == 0) {
      // إصلاح حرج: role كان 'manager' غير موجود في UserRole enum → viewer ويمنع الحفظ.
      // الآن نستخدم 'admin' مع كل الصلاحيات.
      await db.insert('users', {
        'name': 'المدير',
        'role': 'admin',
        'permissions':
            'add_tx,edit_tx,delete_tx,view_reports,export,manage_backup,manage_users,approve_vouchers',
        'is_me': 1,
        'active': 1,
        'created_at': now,
        'updated_at': now,
      });
    } else {
      // قاعدة قائمة: تأكد أن هناك مستخدمًا "أنا" (is_me=1)؛ الأول admin إن وُجد.
      final me = await db.rawQuery(
        "SELECT id FROM users WHERE is_me = 1 AND COALESCE(deleted_at,'') = '' LIMIT 1",
      );
      if (me.isEmpty) {
        final admin = await db.rawQuery(
          "SELECT id FROM users WHERE role = 'admin' AND COALESCE(deleted_at,'') = '' ORDER BY id LIMIT 1",
        );
        if (admin.isNotEmpty) {
          await db.update('users', {'is_me': 1},
              where: 'id = ?', whereArgs: [admin.first['id']]);
        }
      }
    }
    try {
      await db.insert(
        'sync_meta',
        {'key': 'schema_ensured_v', 'value': '$_version'},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    } catch (_) {}
  }

  /// فحص مباشر في `sqlite_master` لتأكيد وجود جدولي `operations` و `sync_queue` فعلياً
  static Future<bool> hasCoreSyncTables(Database db) async {
    try {
      final rows = await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type = 'table' "
        "AND name IN ('operations', 'sync_queue')",
      );
      final names = {for (final r in rows) '${r['name']}'};
      return names.contains('operations') && names.contains('sync_queue');
    } catch (_) {
      return false;
    }
  }

  /// (تعافي ذاتي) ينشئ جداول المزامنة الأساسية على أي منفّذ — `Database` أو
  /// `Transaction`. يستدعيه `SyncRecorder` داخل المعاملة نفسها عند ظهور
  /// «no such table»، فيُكمل الحفظ بدل إفشاله أمام المستخدم.
  static Future<void> ensureSyncTablesForExecutor(DatabaseExecutor ex) async {
    const ddlOps = '''CREATE TABLE IF NOT EXISTS operations (
        id TEXT PRIMARY KEY, device_id TEXT NOT NULL, workspace_id TEXT NOT NULL,
        user_id INTEGER, entity_type TEXT NOT NULL, entity_id TEXT NOT NULL,
        op_type TEXT NOT NULL, version INTEGER NOT NULL DEFAULT 1,
        parent_op_id TEXT DEFAULT '', payload TEXT NOT NULL,
        device_time TEXT NOT NULL, server_time TEXT DEFAULT '',
        timestamp TEXT NOT NULL, synced INTEGER NOT NULL DEFAULT 0,
        is_synced INTEGER NOT NULL DEFAULT 0,
        is_pre_snapshot INTEGER NOT NULL DEFAULT 0
      )''';
    const ddlSyncQ = '''CREATE TABLE IF NOT EXISTS sync_queue (
        id INTEGER PRIMARY KEY AUTOINCREMENT, operation_id TEXT NOT NULL,
        status TEXT NOT NULL DEFAULT 'pending', target TEXT NOT NULL DEFAULT 'cloud',
        attempts INTEGER NOT NULL DEFAULT 0, last_error TEXT DEFAULT '',
        next_try_at TEXT DEFAULT '', created_at TEXT NOT NULL, updated_at TEXT NOT NULL,
        UNIQUE(operation_id, target)
      )''';
    const ddlQuarantine = '''CREATE TABLE IF NOT EXISTS sync_quarantine (
        op_id TEXT PRIMARY KEY,
        workspace_id TEXT NOT NULL DEFAULT 'default',
        device_id TEXT NOT NULL DEFAULT '',
        entity_type TEXT NOT NULL,
        entity_id TEXT NOT NULL,
        op_type TEXT NOT NULL,
        payload TEXT NOT NULL DEFAULT '{}',
        op_json TEXT NOT NULL,
        reason TEXT NOT NULL,
        missing_parent_table TEXT DEFAULT '',
        missing_parent_id TEXT DEFAULT '',
        details TEXT DEFAULT '',
        status TEXT NOT NULL DEFAULT 'pending',
        attempts INTEGER NOT NULL DEFAULT 0,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL,
        resolved_at TEXT DEFAULT ''
      )''';
    await ex.execute(ddlOps);
    final cols = await ex.rawQuery('PRAGMA table_info(operations)');
    if (!cols.any((c) => c['name'] == 'is_synced')) {
      await ex.execute(
        'ALTER TABLE operations ADD COLUMN is_synced INTEGER NOT NULL DEFAULT 0',
      );
    }
    if (!cols.any((c) => c['name'] == 'is_pre_snapshot')) {
      await ex.execute(
        'ALTER TABLE operations ADD COLUMN is_pre_snapshot INTEGER NOT NULL DEFAULT 0',
      );
    }
    await ex.execute(ddlSyncQ);
    try {
      await ex.execute(ddlQuarantine);
    } catch (_) {}
  }

  /// تعافٍ ذاتي لعمود `is_pre_snapshot` على أي منفّذ (`Database` أو `Transaction`)
  /// لعزل سجلات `operations` السابقة لتطبيق اللقطة الذرية دون حذفها.
  static Future<void> ensureOperationsPreSnapshotColumn(
    DatabaseExecutor ex,
  ) async {
    try {
      final cols = await ex.rawQuery('PRAGMA table_info(operations)');
      if (cols.isNotEmpty && !cols.any((c) => c['name'] == 'is_pre_snapshot')) {
        await ex.execute(
          'ALTER TABLE operations ADD COLUMN is_pre_snapshot INTEGER NOT NULL DEFAULT 0',
        );
      }
    } catch (_) {}
  }
}
