// مساعد عرض وتجميع سجلات الحجر الصحي (Quarantine Presenter).
//
// الأهداف:
//  - تجميع السجلات المكررة حسب (الجهاز + نوع الكيان + معرف الكيان + السبب).
//  - تعريب تفاصيل الحجر الصحي ومنع تسرب رسائل إنجليزية تقنية خام للمستخدم.
//  - وسم التعديلات السيادية المرفوضة بشارة «مرفوض أمنياً» بدل «معلّقة».
//  - إخفاء المعرفات التقنية الخام (UUIDs / opId) عن الواجهة الافتراضية.
library;

import '../services/sync_orchestration_service.dart' show QuarantineHealthEntry;
import 'sync_quarantine.dart';

/// صف مُجمَّع من سجلات الحجر الصحي جاهز للعرض في الواجهة العربية.
class QuarantineGroupView {
  final String groupKey;
  final String deviceId;
  final String deviceName;
  final String entityType;
  final String entityId;
  final String opType;
  final String reason;
  final String status;
  final int count;
  final int totalAttempts;
  final String latestAt;
  final String summary;
  final String missingParentTable;
  final String missingParentId;
  final String localizedReason;
  final String localizedDetails;
  final String badgeLabel;
  final bool isSecurityRejected;

  const QuarantineGroupView({
    required this.groupKey,
    required this.deviceId,
    this.deviceName = '',
    required this.entityType,
    required this.entityId,
    required this.opType,
    required this.reason,
    required this.status,
    required this.count,
    required this.totalAttempts,
    required this.latestAt,
    required this.summary,
    required this.missingParentTable,
    required this.missingParentId,
    required this.localizedReason,
    required this.localizedDetails,
    required this.badgeLabel,
    required this.isSecurityRejected,
  });
}

class QuarantinePresenter {
  QuarantinePresenter._();

  static final RegExp _uuidRe = RegExp(
    r'\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b',
  );
  static final RegExp _blockedNonOwnerRe = RegExp(
    r'blocked\s+non[- ]owner\s+device(?:\s+[^\s]+)?\s+from\s+mutating\s+([a-zA-Z0-9_]+)',
    caseSensitive: false,
  );
  static final RegExp _longIdTokenRe = RegExp(r'\b(?:dev|op|ws|usr)_[A-Za-z0-9_-]{8,}\b');

  /// هل يمثل سبب الحجر رفضاً أمنياً/سيادياً وليس عملية معلّقة؟
  static bool isSecurityRejectedReason(String reason) {
    switch (reason.trim()) {
      case SyncQuarantineStore.kReasonSovereignViolation:
      case SyncQuarantineStore.kReasonMemberItemCollision:
      case SyncQuarantineStore.kReasonWorkspaceMismatch:
        return true;
      default:
        return false;
    }
  }

  /// النص العربي للشارة الجانبية.
  static String badgeLabelFor({
    required String reason,
    required String status,
  }) {
    if (isSecurityRejectedReason(reason)) {
      return 'مرفوض أمنياً';
    }
    if (status.trim() == SyncQuarantineStore.kStatusFailedManual) {
      return 'مراجعة يدوية';
    }
    return 'قيد الانتظار';
  }

  /// النص العربي المختصر لسبب العزل.
  static String reasonLabel(String reason) {
    switch (reason.trim()) {
      case SyncQuarantineStore.kReasonMissingParentFk:
        return 'بانتظار وصول السجل الأب (مرجع غير مكتمل بعد)';
      case SyncQuarantineStore.kReasonSovereignViolation:
        return 'محجوب أمنياً: تعديل سيادي مرفوض من جهاز غير مخوّل';
      case SyncQuarantineStore.kReasonMemberItemCollision:
        return 'مرفوض أمنياً: تعارض ترقيم/باركود صنف من جهاز فرعي';
      case SyncQuarantineStore.kReasonWorkspaceMismatch:
        return 'مرفوض أمنياً: اختلاف معرف المنشأة عن المنشأة النشطة';
      default:
        final clean = reason.trim();
        return clean.isNotEmpty ? localizeDetails(clean) : 'معزولة للمراجعة';
    }
  }

  /// اسم الكيان بالعربية.
  static String entityLabel(String? kind) {
    switch ((kind ?? '').trim().toLowerCase()) {
      case 'account':
      case 'accounts':
        return 'حساب';
      case 'tx':
      case 'transaction':
      case 'transactions':
        return 'حركة مالية';
      case 'invoice':
      case 'invoices':
        return 'فاتورة';
      case 'invoice_item':
      case 'invoice_items':
        return 'بند فاتورة';
      case 'item':
      case 'items':
        return 'صنف';
      case 'item_unit':
      case 'item_units':
        return 'وحدة صنف';
      case 'warehouse':
      case 'warehouses':
        return 'مخزن';
      case 'warehouse_stock':
      case 'warehouse_stocks':
      case 'warehousestock':
        return 'رصيد مخزن';
      case 'warehouse_transfer':
      case 'warehouse_transfers':
      case 'warehousetransfer':
        return 'تحويل مخزني';
      case 'stock_move':
      case 'stock_moves':
      case 'stockmove':
        return 'حركة مخزون';
      case 'item_category':
      case 'item_categories':
      case 'itemcategory':
        return 'فئة أصناف';
      case 'expense_category':
      case 'expense_categories':
      case 'expensecategory':
        return 'فئة مصروفات';
      case 'cashbox':
      case 'cashboxes':
        return 'صندوق';
      case 'cashbox_tx':
      case 'cashbox_transactions':
      case 'cashbox_move':
      case 'cashbox_moves':
      case 'cashboxmove':
        return 'حركة صندوق';
      case 'voucher':
      case 'vouchers':
        return 'سند';
      case 'reminder':
      case 'reminders':
        return 'تذكير';
      case 'section':
      case 'sections':
        return 'قسم';
      case 'employee':
      case 'employees':
        return 'موظف';
      case 'employee_ledger':
      case 'employeeledger':
        return 'حساب موظف';
      case 'work_shift':
      case 'work_shifts':
      case 'workshift':
        return 'وردية';
      case 'pharmacy_drug':
      case 'pharmacy_drugs':
      case 'pharmacydrug':
        return 'دواء صيدلية';
      case 'pharmacy_batch':
      case 'pharmacy_batches':
      case 'pharmacybatch':
        return 'دفعة صيدلية';
      case 'pharmacy_invoice':
      case 'pharmacy_invoices':
      case 'pharmacyinvoice':
        return 'فاتورة صيدلية';
      case 'pharmacy_invoice_line':
      case 'pharmacy_invoice_lines':
        return 'بند فاتورة صيدلية';
      case 'pharmacy_purchase':
      case 'pharmacy_purchases':
      case 'pharmacypurchase':
        return 'مشتريات صيدلية';
      case 'pharmacy_shift':
      case 'pharmacy_shifts':
      case 'pharmacyshift':
        return 'وردية صيدلية';
      case 'pharmacy_movement':
      case 'pharmacy_movements':
      case 'pharmacymovement':
        return 'حركة صيدلية';
      case 'message':
      case 'messages':
        return 'رسالة';
      case 'conversation':
      case 'conversations':
        return 'محادثة';
      case 'user':
      case 'users':
        return 'بيانات المستخدم';
      case 'user_permission':
      case 'user_permissions':
      case 'userpermission':
        return 'صلاحيات مستخدم';
      case 'device':
      case 'devices':
        return 'جهاز';
      case 'setting':
      case 'settings':
        return 'إعدادات المنشأة';
      case 'category':
      case 'categories':
        return 'تصنيف';
      case 'currency':
      case 'currencies':
        return 'عملة';
      default:
        return 'سجل';
    }
  }

  /// يحوّل تفاصيل الحجر الخام (بما فيها الرسائل الإنجليزية) إلى وصف عربي واضح،
  /// مع دمج تفاصيل العملية المُثراة إن وُجدت.
  static String localizeDetails(
    String rawDetails, {
    String reason = '',
    String entityType = '',
    String enrichedDetails = '',
  }) {
    final opInfo = enrichedDetails.trim();
    final trimmed = rawDetails.trim();
    if (trimmed.isEmpty) return opInfo;
    final lower = trimmed.toLowerCase();

    String techLocalized;
    final blockedMatch = _blockedNonOwnerRe.firstMatch(trimmed);
    if (blockedMatch != null) {
      final target = entityLabel(blockedMatch.group(1) ?? entityType);
      techLocalized = 'تم حجب محاولة تعديل $target من جهاز عضو غير مخوّل.';
    } else if (lower.contains('bulk stock reconciliation') ||
        lower.contains('stock reconciliation')) {
      techLocalized = 'تم حجب عملية تسوية مخزون جماعية من جهاز فرعي غير مخوّل.';
    } else if (lower.contains('non-owner') &&
        (lower.contains('sovereign') || lower.contains('mutat'))) {
      final target = entityLabel(entityType);
      techLocalized = 'تم رفض تعديل سيادي على $target من جهاز فرعي غير مخوّل.';
    } else if (lower.contains('missing parent') || lower.contains('foreign key')) {
      techLocalized = 'بانتظار وصول السجل المرتبط من السحابة لإعادة التطبيق تلقائياً.';
    } else if (lower.contains('workspace mismatch')) {
      techLocalized = 'العملية تابعة لمنشأة مختلفة وتم عزلها لحماية البيانات.';
    } else if (lower.contains('collision') || lower.contains('barcode')) {
      techLocalized = 'تعارض في ترقيم أو باركود الصنف من جهاز فرعي.';
    } else if (lower.contains('permission denied') ||
        lower.contains('401') ||
        lower.contains('403')) {
      techLocalized = 'رفض صلاحية من السحابة أو انتهاء الجلسة أثناء المعالجة.';
    } else {
      // إزالة أي معرفات تقنية طويلة (UUID / op_xxx / dev_xxx) لمنع تشتيت المستخدم.
      var sanitized = trimmed
          .replaceAll(_uuidRe, '')
          .replaceAll(_longIdTokenRe, '')
          .replaceAll(RegExp(r'\s{2,}'), ' ')
          .trim();

      if (sanitized.isEmpty) {
        techLocalized = reasonLabel(reason);
      } else {
        // إذا كان النص ما يزال بالإنجليزية البحتة مع سبب أمني معروف، نعرض الوصف العربي.
        final hasArabic = RegExp(r'[\u0600-\u06FF]').hasMatch(sanitized);
        if (!hasArabic && isSecurityRejectedReason(reason)) {
          techLocalized =
              'تم عزل تعديل على ${entityLabel(entityType)} لأنه يتجاوز صلاحيات الجهاز المرسِل.';
        } else {
          techLocalized = sanitized;
        }
      }
    }

    if (opInfo.isEmpty) return techLocalized;
    if (techLocalized.isEmpty) return opInfo;
    return '$opInfo\nالسبب الفني: $techLocalized';
  }

  static String _shortDeviceTag(String deviceId) {
    final clean = deviceId.trim();
    if (clean.isEmpty) return '';
    if (clean.length <= 6) return clean;
    return clean.substring(clean.length - 6);
  }

  static String _safeDisplaySummary({
    required String rawSummary,
    required String entityType,
    required String entityId,
    required String deviceId,
    String enrichedSummary = '',
    String deviceName = '',
  }) {
    final enriched = enrichedSummary.trim();
    if (enriched.isNotEmpty) return enriched;
    final trimmed = rawSummary.trim();
    final isRawIdOnly = trimmed.isEmpty ||
        trimmed == entityId ||
        trimmed == '#$entityId' ||
        _uuidRe.hasMatch(trimmed) ||
        _longIdTokenRe.hasMatch(trimmed);
    if (!isRawIdOnly) return trimmed;
    final dev = deviceName.trim();
    if (dev.isNotEmpty) {
      return '${entityLabel(entityType)} ($dev)';
    }
    final tag = _shortDeviceTag(deviceId);
    if (tag.isNotEmpty) {
      return '${entityLabel(entityType)} (جهاز •••$tag)';
    }
    return entityLabel(entityType);
  }

  /// يجمّع قائمة `QuarantineHealthEntry` حسب (deviceId, entityType, entityId, reason).
  static List<QuarantineGroupView> groupEntries(
    Iterable<QuarantineHealthEntry> entries,
  ) {
    final grouped = <String, _GroupAcc>{};
    for (final e in entries) {
      final key =
          '${e.deviceId.trim()}|${e.entityType.trim()}|${e.entityId.trim()}|${e.reason.trim()}';
      final acc = grouped[key];
      if (acc == null) {
        grouped[key] = _GroupAcc(
          groupKey: key,
          deviceId: e.deviceId.trim(),
          deviceName: e.deviceName.trim(),
          entityType: e.entityType.trim(),
          entityId: e.entityId.trim(),
          opType: e.opType.trim(),
          reason: e.reason.trim(),
          status: e.status.trim(),
          count: 1,
          totalAttempts: e.attempts,
          latestAt: e.displayDate,
          summary: _safeDisplaySummary(
            rawSummary: e.summary,
            entityType: e.entityType,
            entityId: e.entityId,
            deviceId: e.deviceId,
            enrichedSummary: e.enrichedSummary,
            deviceName: e.deviceName,
          ),
          missingParentTable: e.missingParentTable.trim(),
          missingParentId: e.missingParentId.trim(),
          rawDetails: e.details.trim(),
          enrichedDetails: e.enrichedDetails.trim(),
        );
      } else {
        acc.merge(
          attempts: e.attempts,
          status: e.status.trim(),
          date: e.displayDate,
          rawDetails: e.details.trim(),
          enrichedDetails: e.enrichedDetails.trim(),
          deviceName: e.deviceName.trim(),
        );
      }
    }
    return _finalize(grouped);
  }

  /// يجمّع صفوف SQLite الخام من `SyncQuarantineStore.activeOps(...)`.
  static List<QuarantineGroupView> groupRawRows(
    Iterable<Map<String, Object?>> rows,
  ) {
    final grouped = <String, _GroupAcc>{};
    for (final r in rows) {
      final deviceId = '${r['device_id'] ?? ''}'.trim();
      final deviceName = '${r['__enriched_device_name'] ?? ''}'.trim();
      final entityType = '${r['entity_type'] ?? ''}'.trim();
      final entityId = '${r['entity_id'] ?? ''}'.trim();
      final opType = '${r['op_type'] ?? ''}'.trim();
      final reason = '${r['reason'] ?? ''}'.trim();
      final status = '${r['status'] ?? ''}'.trim();
      final attempts = (r['attempts'] is num)
          ? (r['attempts'] as num).toInt()
          : (int.tryParse('${r['attempts'] ?? 0}') ?? 0);
      final updatedAt = '${r['updated_at'] ?? ''}'.trim();
      final createdAt = '${r['created_at'] ?? ''}'.trim();
      final displayDate = updatedAt.isNotEmpty ? updatedAt : createdAt;
      final details = '${r['details'] ?? ''}'.trim();
      final enrichedSummary = '${r['__enriched_summary'] ?? ''}'.trim();
      final enrichedDetails = '${r['__enriched_details_text'] ?? ''}'.trim();
      final missingTable = '${r['missing_parent_table'] ?? ''}'.trim();
      final missingId = '${r['missing_parent_id'] ?? ''}'.trim();
      final payloadRaw = '${r['payload'] ?? ''}'.trim();
      final summary = QuarantineHealthEntry.extractSummaryFromPayload(
        payloadRaw,
        entityId: entityId,
      );

      final key = '$deviceId|$entityType|$entityId|$reason';
      final acc = grouped[key];
      if (acc == null) {
        grouped[key] = _GroupAcc(
          groupKey: key,
          deviceId: deviceId,
          deviceName: deviceName,
          entityType: entityType,
          entityId: entityId,
          opType: opType,
          reason: reason,
          status: status,
          count: 1,
          totalAttempts: attempts,
          latestAt: displayDate,
          summary: _safeDisplaySummary(
            rawSummary: summary,
            entityType: entityType,
            entityId: entityId,
            deviceId: deviceId,
            enrichedSummary: enrichedSummary,
            deviceName: deviceName,
          ),
          missingParentTable: missingTable,
          missingParentId: missingId,
          rawDetails: details,
          enrichedDetails: enrichedDetails,
        );
      } else {
        acc.merge(
          attempts: attempts,
          status: status,
          date: displayDate,
          rawDetails: details,
          enrichedDetails: enrichedDetails,
          deviceName: deviceName,
        );
      }
    }
    return _finalize(grouped);
  }

  static List<QuarantineGroupView> _finalize(Map<String, _GroupAcc> grouped) {
    final out = grouped.values
        .map(
          (a) => QuarantineGroupView(
            groupKey: a.groupKey,
            deviceId: a.deviceId,
            deviceName: a.deviceName,
            entityType: a.entityType,
            entityId: a.entityId,
            opType: a.opType,
            reason: a.reason,
            status: a.status,
            count: a.count,
            totalAttempts: a.totalAttempts,
            latestAt: a.latestAt,
            summary: a.summary,
            missingParentTable: a.missingParentTable,
            missingParentId: a.missingParentId,
            localizedReason: reasonLabel(a.reason),
            localizedDetails: localizeDetails(
              a.rawDetails,
              reason: a.reason,
              entityType: a.entityType,
              enrichedDetails: a.enrichedDetails,
            ),
            badgeLabel: badgeLabelFor(reason: a.reason, status: a.status),
            isSecurityRejected: isSecurityRejectedReason(a.reason),
          ),
        )
        .toList();
    out.sort((a, b) {
      if (a.isSecurityRejected != b.isSecurityRejected) {
        return a.isSecurityRejected ? -1 : 1;
      }
      final cmpDate = b.latestAt.compareTo(a.latestAt);
      if (cmpDate != 0) return cmpDate;
      return b.count.compareTo(a.count);
    });
    return out;
  }
}

class _GroupAcc {
  final String groupKey;
  final String deviceId;
  String deviceName;
  final String entityType;
  final String entityId;
  final String opType;
  final String reason;
  String status;
  int count;
  int totalAttempts;
  String latestAt;
  final String summary;
  final String missingParentTable;
  final String missingParentId;
  String rawDetails;
  String enrichedDetails;

  _GroupAcc({
    required this.groupKey,
    required this.deviceId,
    this.deviceName = '',
    required this.entityType,
    required this.entityId,
    required this.opType,
    required this.reason,
    required this.status,
    required this.count,
    required this.totalAttempts,
    required this.latestAt,
    required this.summary,
    required this.missingParentTable,
    required this.missingParentId,
    required this.rawDetails,
    this.enrichedDetails = '',
  });

  void merge({
    required int attempts,
    required String status,
    required String date,
    required String rawDetails,
    String enrichedDetails = '',
    String deviceName = '',
  }) {
    count += 1;
    totalAttempts += attempts;
    if (status == SyncQuarantineStore.kStatusFailedManual) {
      this.status = status;
    }
    if (this.deviceName.isEmpty && deviceName.isNotEmpty) {
      this.deviceName = deviceName;
    }
    if (date.compareTo(latestAt) > 0) {
      latestAt = date;
      if (rawDetails.isNotEmpty) {
        this.rawDetails = rawDetails;
      }
      if (enrichedDetails.isNotEmpty) {
        this.enrichedDetails = enrichedDetails;
      }
    } else {
      if (this.rawDetails.isEmpty && rawDetails.isNotEmpty) {
        this.rawDetails = rawDetails;
      }
      if (this.enrichedDetails.isEmpty && enrichedDetails.isNotEmpty) {
        this.enrichedDetails = enrichedDetails;
      }
    }
  }
}
