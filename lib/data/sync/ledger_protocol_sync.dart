// بروتوكول مزامنة دفتر أستاذ المخزون (المرحلة 3) — متوافق عكسياً 100%.
//
// المبادئ السيادية:
// 1. الافتراضي دائماً `legacy_compatible` (3 عمليات لكل حركة مخزون) لضمان
//    توافق كامل مع إصدارات `almohaseb-v2` القائمة دون تعديل قواعد Firebase.
// 2. لا يُفعّل وضع العملية الواحدة (`stockMove` فقط) إلا على مستوى المنشأة
//    عبر `workspaces/$ws/meta/ledger_protocol = v2_immutable` وبشرط أن تدعم
//    جميع الأجهزة النشطة غير المطرودة الإصدار >= 3.99.11.
// 3. عند تعديل بيانات الصنف (الاسم/السعر/الباركود/الصورة) بدون تغيير الكمية،
//    يُحذف حقل `quantity` من حمولة التحديث لمنع الكتابة الفوقية وتقليص الحجم.
library;

import 'dart:convert';

import 'package:sqflite/sqflite.dart';

import '../../core/app_version.dart';
import 'operation.dart';

/// أوضاع بروتوكول مزامنة الدفتر على مستوى المنشأة.
const String kLedgerProtocolModeLegacy = 'legacy_compatible';
const String kLedgerProtocolModeV2Immutable = 'v2_immutable';

/// أقل إصدار يدعم وضع العملية الواحدة (`stockMove` فقط) والهوية الحتمية للمخزن الرئيسي.
const String kLedgerProtocolMinSingleOpVersion = '3.99.11';

/// يتحقق هل يمتلك إصدار الجهاز دعماً كاملاً لبروتوكول المرحلة 3.
bool deviceVersionSupportsSingleStockMove(String? rawVersion) {
  final parsed = AppSemVer.tryParse(rawVersion);
  final minVer = AppSemVer.tryParse(kLedgerProtocolMinSingleOpVersion);
  if (parsed == null || minVer == null) return false;
  return parsed >= minVer;
}

/// يتحقق هل تدعم **كل** الأجهزة النشطة في المنشأة وضع العملية الواحدة.
/// - يُرجع `false` عند وجود أي جهاز نشط على إصدار أقدم أو غير معروف (مثل `almohaseb-v2`).
/// - يُرجع `true` فقط عند خلو جدول الأجهزة بالكامل (بيئة تأسيس/اختبار) بعد تفعيل علم المنشأة صراحةً،
///   بينما أي جهاز نشط بإصدار غير معروف أو أقدم من 3.99.11 يفرض العودة الفورية لـ `legacy_compatible`.
Future<bool> allActiveDevicesSupportSingleStockMove(
  DatabaseExecutor ex,
  String workspaceId,
) async {
  final ws = workspaceId.trim().isEmpty ? 'default' : workspaceId.trim();
  try {
    final rows = await ex.query(
      'devices',
      columns: const ['id', 'app_version', 'is_paired', 'revoked_at', 'expelled_at'],
      where:
          "workspace_id = ? AND COALESCE(is_paired, 1) = 1 "
          "AND COALESCE(TRIM(revoked_at), '') = '' "
          "AND COALESCE(TRIM(expelled_at), '') = ''",
      whereArgs: [ws],
    );
    if (rows.isEmpty) {
      // بيئة محلية/اختبار قبل تسجيل صف الجهاز — يسمح بقرار علم المنشأة فقط
      // إذا لم يوجد أي جهاز نشط مخالف.
      final anyRows = await ex.query(
        'devices',
        columns: const ['id', 'app_version', 'is_paired', 'revoked_at', 'expelled_at'],
        where:
            "COALESCE(is_paired, 1) = 1 "
            "AND COALESCE(TRIM(revoked_at), '') = '' "
            "AND COALESCE(TRIM(expelled_at), '') = ''",
      );
      if (anyRows.isEmpty) return true;
      for (final r in anyRows) {
        if (!deviceVersionSupportsSingleStockMove('${r['app_version'] ?? ''}')) {
          return false;
        }
      }
      return true;
    }
    for (final r in rows) {
      if (!deviceVersionSupportsSingleStockMove('${r['app_version'] ?? ''}')) {
        return false;
      }
    }
    return true;
  } catch (_) {
    return false;
  }
}

/// هل تمثّل هذه العملية حركة مخزون خفيفة بوضع العملية الواحدة؟
bool isSingleStockMoveOp(SyncOperation op) =>
    op.entityType == EntityKind.stockMove &&
    (op.payload['__single_op'] == 1 || op.payload['__single_op'] == true);

/// يبني حمولة تحديث جزئية للصنف: عند عدم تغيّر الكمية، يُحذف `quantity`
/// لمنع الكتابة الفوقية على أرصدة الأجهزة الأخرى وتقليص حجم الحمولة بالبايت.
Map<String, Object?> buildPartialItemMetadataPayload(
  Map<String, Object?> fullItemMap, {
  required bool qtyChanged,
  String thumbB64 = '',
  bool imageCleared = false,
  String creatorName = '',
}) {
  final payload = Map<String, Object?>.from(fullItemMap)
    ..['__qty_changed'] = qtyChanged ? 1 : 0;
  if (!qtyChanged) {
    payload.remove('quantity');
    payload['__partial_metadata'] = 1;
  }
  if (thumbB64.isNotEmpty) {
    payload['thumb_b64'] = thumbB64;
  } else if (imageCleared) {
    payload['thumb_b64'] = '';
    payload['image_cleared'] = 1;
  }
  if (creatorName.isNotEmpty) {
    payload['created_by_name'] = creatorName;
  }
  return payload;
}

/// تصفية حتمية دقيقة بالمؤشر المركب `(server_time, operation_key)`:
/// - تتجاهل أي عملية أقدم من [cursorMs].
/// - تتجاهل أي عملية في نفس المللي ثانية [cursorMs] بمفتاح `<= cursorKey`
///   عند توفّر [cursorKey] غير فارغ (مع احتفاظ الطبقة التالية بحاجز `operations.id`).
/// - تفرض دائماً تمرير العمليات الأحدث من [barrierMs] فقط عند وجود حاجز لقطة.
List<MapEntry<String, dynamic>> filterEntriesByExactCursor(
  Iterable<MapEntry<String, dynamic>> entries, {
  required int cursorMs,
  String cursorKey = '',
  int barrierMs = 0,
  required int Function(Object? value) entryTimeMs,
}) {
  final trimmedKey = cursorKey.trim();
  final out = <MapEntry<String, dynamic>>[];
  for (final e in entries) {
    final ms = entryTimeMs(e.value);
    if (barrierMs > 0 && ms > 0 && ms <= barrierMs) continue;
    if (cursorMs > 0) {
      if (ms < cursorMs) continue;
      if (ms == cursorMs &&
          trimmedKey.isNotEmpty &&
          e.key.compareTo(trimmedKey) <= 0) {
        continue;
      }
    }
    out.add(e);
  }
  return out;
}

/// قياس خفيف لحجم وعدد عمليات المزامنة وزمنها (للمراقبة والاختبارات القياسية).
class SyncProtocolBenchmark {
  final String label;
  final int opCount;
  final int payloadBytes;
  final int httpRequests;
  final int elapsedMs;

  const SyncProtocolBenchmark({
    required this.label,
    required this.opCount,
    required this.payloadBytes,
    required this.httpRequests,
    required this.elapsedMs,
  });

  static int serializedBytes(List<SyncOperation> ops) {
    var total = 0;
    for (final op in ops) {
      total += utf8.encode(op.toJson()).length;
    }
    return total;
  }

  Map<String, Object?> toMap() => {
        'label': label,
        'op_count': opCount,
        'payload_bytes': payloadBytes,
        'http_requests': httpRequests,
        'elapsed_ms': elapsedMs,
      };

  @override
  String toString() =>
      '$label: ops=$opCount, bytes=$payloadBytes, httpRequests=$httpRequests, elapsedMs=$elapsedMs';
}
