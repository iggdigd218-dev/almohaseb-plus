/// حارس المرحلة 0 + المرحلة 1 لإعادة مطابقة أرصدة المخزون وبروتوكول المنشأة.
///
/// المبادئ الإلزامية:
/// 1. التوافق الكامل مع قاعدة Firebase RTDB المشتركة بين almohaseb-plus وalmohaseb-v2:
///    أي بيانات بروتوكول/حارس إصدار جديدة تُخزَّن على مستوى المنشأة فقط تحت
///    `workspaces/$ws/meta/ledger_protocol` دون أي قاعدة عالمية ترفض الإصدارات القديمة.
/// 2. فصل المعاينة (Dry-Run بلا أي كتابة) عن التطبيق الفعلي (اعتماد المدير فقط + لقطة أمان).
/// 3. قاطع الدائرة (StockCircuitBreaker) يمنع أي عملية تلقائية من تحويل صنف
///    من موجب إلى صفر/سالب أو تعديل عدة أصناف دفعة واحدة بدون موافقة صريحة من المدير.
library;

/// مسار علم بروتوكول الدفتر على مستوى المنشأة فقط في Firebase RTDB المشتركة.
/// يُستخدم اختيارياً لكل منشأة على حدة دون تعديل `firebase/database.rules.json`.
const String kWorkspaceLedgerProtocolPath = 'meta/ledger_protocol';

/// الحد الأقصى الاختياري لإصدار المخطط داخل `workspaces/$ws/meta/ledger_protocol`.
class WorkspaceLedgerProtocol {
  final int minSchemaVersion;
  final String mode;
  final String? updatedAt;

  const WorkspaceLedgerProtocol({
    this.minSchemaVersion = 1,
    this.mode = 'legacy_compatible',
    this.updatedAt,
  });

  /// قراءة آمنة من JSON — ترجع الحالة المتوافقة القديمة عند غياب الحقل.
  static WorkspaceLedgerProtocol fromMap(Map<Object?, Object?>? raw) {
    if (raw == null) return const WorkspaceLedgerProtocol();
    final minVer = (raw['min_schema_version'] as num?)?.toInt() ?? 1;
    final modeRaw = '${raw['mode'] ?? ''}'.trim();
    final updatedRaw = '${raw['updated_at'] ?? ''}'.trim();
    return WorkspaceLedgerProtocol(
      minSchemaVersion: minVer > 0 ? minVer : 1,
      mode: modeRaw.isEmpty ? 'legacy_compatible' : modeRaw,
      updatedAt: updatedRaw.isEmpty ? null : updatedRaw,
    );
  }

  Map<String, Object?> toOptionalMap() => {
        'min_schema_version': minSchemaVersion,
        'mode': mode,
        if (updatedAt != null) 'updated_at': updatedAt,
      };
}

/// صف معاينة فرق رصيد صنف واحد قبل الاعتماد والتطبيق (لا يجري أي تعديل على قاعدة البيانات).
class InventoryReconcilePreviewItem {
  final int itemId;
  final String itemName;
  final String unit;
  final double currentQty;
  final double proposedQty;
  final String reason;

  const InventoryReconcilePreviewItem({
    required this.itemId,
    required this.itemName,
    required this.unit,
    required this.currentQty,
    required this.proposedQty,
    required this.reason,
  });

  /// الفرق = المقترح − الحالي.
  double get delta => proposedQty - currentQty;

  /// هل يحوّل هذا التغيير الصنف من رصيد موجب إلى صفر أو سالب؟
  bool get dropsPositiveToZeroOrNegative =>
      currentQty > 0.0001 && proposedQty <= 0.0001;

  Map<String, Object?> toMap() => {
        'item_id': itemId,
        'name': itemName,
        'unit': unit,
        'current_qty': currentQty,
        'proposed_qty': proposedQty,
        'delta': delta,
        'reason': reason,
        'drops_positive_to_zero_or_negative': dropsPositiveToZeroOrNegative,
      };
}

/// نتيجة تقييم قاطع الدائرة (Circuit Breaker).
class StockCircuitBreakerResult {
  final bool allowed;
  final String? blockReason;
  final int affectedCount;
  final List<int> dangerousItemIds;

  const StockCircuitBreakerResult({
    required this.allowed,
    this.blockReason,
    required this.affectedCount,
    this.dangerousItemIds = const [],
  });
}

/// قاطع الدائرة لحماية أرصدة المخزون من التعديلات التلقائية الجماعية أو الخطرة.
///
/// يمنع أي عملية تلقائية (`managerApproved == false`) من:
/// 1) تحويل أي صنف من موجب (`> 0`) إلى صفر أو سالب (`<= 0`).
/// 2) تعديل أكثر من [maxAutoItems] صنف في دفعة تلقائية واحدة (الافتراضي: 1).
///    وعند تمرير `maxAutoItems = 0` تُحظر أي كتابة تلقائية بالكامل.
class StockCircuitBreaker {
  StockCircuitBreaker._();

  static const int defaultMaxAutoItems = 1;

  static StockCircuitBreakerResult evaluate(
    List<InventoryReconcilePreviewItem> changes, {
    bool managerApproved = false,
    int maxAutoItems = defaultMaxAutoItems,
  }) {
    if (changes.isEmpty) {
      return const StockCircuitBreakerResult(
        allowed: true,
        affectedCount: 0,
      );
    }

    final dangerousIds = changes
        .where((c) => c.dropsPositiveToZeroOrNegative)
        .map((c) => c.itemId)
        .toList(growable: false);

    if (managerApproved) {
      return StockCircuitBreakerResult(
        allowed: true,
        affectedCount: changes.length,
        dangerousItemIds: dangerousIds,
      );
    }

    if (maxAutoItems <= 0) {
      return StockCircuitBreakerResult(
        allowed: false,
        affectedCount: changes.length,
        dangerousItemIds: dangerousIds,
        blockReason:
            'قاطع الدائرة: تم إيقاف التعديل التلقائي الصامت لـ ${changes.length} صنفاً — يتطلب معاينة وموافقة صريحة من المدير.',
      );
    }

    if (dangerousIds.isNotEmpty) {
      return StockCircuitBreakerResult(
        allowed: false,
        affectedCount: changes.length,
        dangerousItemIds: dangerousIds,
        blockReason:
            'قاطع الدائرة: تم منع تعديل تلقائي يحوّل ${dangerousIds.length} صنفاً من موجب إلى صفر أو سالب بدون موافقة المدير.',
      );
    }

    if (changes.length > maxAutoItems) {
      return StockCircuitBreakerResult(
        allowed: false,
        affectedCount: changes.length,
        blockReason:
            'قاطع الدائرة: تم منع تعديل تلقائي جماعي على ${changes.length} صنفاً (الحد التلقائي $maxAutoItems) بدون موافقة المدير.',
      );
    }

    return StockCircuitBreakerResult(
      allowed: true,
      affectedCount: changes.length,
    );
  }
}

/// نتيجة إزالة تكرار صفوف `warehouse_stocks` وتكرار المخزن الرئيسي (`is_default = 1`).
class WarehouseStockDedupResult {
  final List<Map<String, Object?>> rows;
  final int duplicateWhRowCount;
  final int duplicateDefaultWhCount;
  final Set<int> droppedWarehouseIds;

  const WarehouseStockDedupResult({
    required this.rows,
    this.duplicateWhRowCount = 0,
    this.duplicateDefaultWhCount = 0,
    this.droppedWarehouseIds = const <int>{},
  });

  bool get hadDuplicates => duplicateWhRowCount > 0 || duplicateDefaultWhCount > 0;

  /// يزيل:
  /// 1) أي صفوف مكررة لنفس `warehouse_id` (يُبقي الأحدث `updated_at` / الأعلى `id`).
  /// 2) أي صفوف مرآة مكررة لمخازن رئيسية متعددة (`is_default = 1`) تحمل نفس الكمية
  ///    قبل دمج المخزن الرئيسي، منعاً لمضاعفة الرصيد المقترح (4→8، 3→6، إلخ).
  static WarehouseStockDedupResult deduplicate(
    List<Map<String, Object?>> rawRows,
  ) {
    if (rawRows.length <= 1) {
      return WarehouseStockDedupResult(rows: List<Map<String, Object?>>.from(rawRows));
    }

    // 1) إزالة تكرار warehouse_id نفسه.
    final byWhId = <int, Map<String, Object?>>{};
    var dupRows = 0;
    for (final row in rawRows) {
      final whId = (row['warehouse_id'] as num?)?.toInt();
      if (whId == null) continue;
      final existing = byWhId[whId];
      if (existing == null) {
        byWhId[whId] = row;
      } else {
        dupRows++;
        final prevTs = '${existing['updated_at'] ?? ''}'.trim();
        final curTs = '${row['updated_at'] ?? ''}'.trim();
        final prevId = (existing['id'] as num?)?.toInt() ?? 0;
        final curId = (row['id'] as num?)?.toInt() ?? 0;
        if (curTs.compareTo(prevTs) > 0 ||
            (curTs == prevTs && curId > prevId)) {
          byWhId[whId] = row;
        }
      }
    }

    final uniqueByWh = byWhId.values.toList()
      ..sort((a, b) =>
          ((a['warehouse_id'] as num?)?.toInt() ?? 0)
              .compareTo((b['warehouse_id'] as num?)?.toInt() ?? 0));

    // 2) كشف تكرار المخزن الرئيسي (is_default = 1) بصفوف متطابقة الكمية.
    final defaults = uniqueByWh
        .where((r) => ((r['is_default'] as num?)?.toInt() ?? 0) == 1)
        .toList();
    if (defaults.length <= 1) {
      return WarehouseStockDedupResult(
        rows: uniqueByWh,
        duplicateWhRowCount: dupRows,
      );
    }

    final kept = <Map<String, Object?>>[];
    final seenDefaultQtyKeys = <String>{};
    final droppedIds = <int>{};
    var dupDefaults = 0;
    for (final row in uniqueByWh) {
      final isDef = ((row['is_default'] as num?)?.toInt() ?? 0) == 1;
      if (!isDef) {
        kept.add(row);
        continue;
      }
      final q = ((row['quantity'] as num?)?.toDouble() ?? 0.0);
      final qKey = q.toStringAsFixed(4);
      if (!seenDefaultQtyKeys.add(qKey)) {
        dupDefaults++;
        final whId = (row['warehouse_id'] as num?)?.toInt();
        if (whId != null) droppedIds.add(whId);
        continue;
      }
      kept.add(row);
    }

    return WarehouseStockDedupResult(
      rows: kept,
      duplicateWhRowCount: dupRows,
      duplicateDefaultWhCount: dupDefaults,
      droppedWarehouseIds: droppedIds,
    );
  }
}
