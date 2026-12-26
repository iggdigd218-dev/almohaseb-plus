// خدمة فحص صحة البيانات (المرحلة 5 — قراءة فقط 100%).
//
// تنسّق القراءة عبر خدمات المرحلة 4 المستقلة:
// - InventoryLedgerService (المطابقة الثلاثية للمخزون + المخازن النشطة).
// - CashboxLedgerService (مطابقة أرصدة الصناديق والحركات اليتيمة).
// - SyncOrchestrationService (المعلّق، الحجر الصحي، وضع البروتوكول، وجاهزية الأجهزة).
//
// ضمانة صارمة: صفر كتابة، صفر DDL، وصفر معاملات قفل على SQLite.
library;

import 'package:sqflite/sqflite.dart';

import '../repository.dart';
import 'cashbox_ledger_service.dart';
import 'inventory_ledger_service.dart';
import 'sync_orchestration_service.dart';

/// التقرير الموحّد لصحة بيانات المنشأة (قراءة فقط).
class DataHealthReport {
  final String workspaceId;
  final DateTime checkedAt;
  final InventoryDetailedHealthReport inventory;
  final CashboxDetailedHealthReport cashboxes;
  final SyncHealthSnapshot sync;

  const DataHealthReport({
    required this.workspaceId,
    required this.checkedAt,
    required this.inventory,
    required this.cashboxes,
    required this.sync,
  });

  /// هل يوجد تعارض يمنع التشغيل السليم أو يتطلب تدخل المدير فوراً؟
  bool get hasCriticalIssues =>
      inventory.hasDuplicateMainWarehouse ||
      !inventory.isValid ||
      !cashboxes.isValid ||
      sync.quarantineCount > 0 ||
      sync.quarantineFailedManualCount > 0 ||
      (sync.protocolMode == 'v2_immutable' && !sync.allDevicesReady);

  /// إجمالي عدد الملاحظات التي تستوجب الانتباه.
  int get totalIssuesCount =>
      inventory.mismatches.length +
      (inventory.hasDuplicateMainWarehouse ? 1 : 0) +
      cashboxes.anomalies.length +
      sync.quarantineCount +
      sync.quarantineFailedManualCount;

  /// هل توجد مشاكل فعلية في الأرصدة أو المخازن أو جاهزية البروتوكول (بعيداً عن تنبيهات الحماية المعزولة)؟
  bool get hasDataIntegrityIssues =>
      inventory.hasDuplicateMainWarehouse ||
      !inventory.isValid ||
      !cashboxes.isValid ||
      (sync.protocolMode == 'v2_immutable' && !sync.allDevicesReady);

  /// هل كل مؤشرات الصحة سليمة 100%؟
  bool get isHealthy => totalIssuesCount == 0 && !hasCriticalIssues;
}

/// منسّق فحص صحة البيانات — قراءة فقط 100% بدون حجز قفل كتابة SQLite.
class DataHealthService {
  const DataHealthService._();

  /// يشغّل الفحص الكامل انطلاقاً من [Repo] (يستخدم اتصال القاعدة الحالي فقط).
  static Future<DataHealthReport> inspectRepo(
    Repo repo, {
    double epsilon = 1e-4,
  }) async {
    final db = await repo.database;
    return inspectDatabase(
      db,
      workspaceId: repo.requireWorkspaceId,
      epsilon: epsilon,
    );
  }

  /// يشغّل الفحص الكامل مباشرة على [DatabaseExecutor] (مناسب للاختبارات والقراءة المعزولة).
  static Future<DataHealthReport> inspectDatabase(
    DatabaseExecutor db, {
    required String workspaceId,
    double epsilon = 1e-4,
  }) async {
    final ws = workspaceId.trim().isEmpty ? 'default' : workspaceId.trim();
    final inventory = await InventoryLedgerService.inspectDetailedHealth(
      db,
      workspaceId: ws,
      epsilon: epsilon,
    );
    final cashboxes = await CashboxLedgerService.inspectDetailedHealth(
      db,
      workspaceId: ws,
    );
    final sync = await SyncOrchestrationService.inspectReadOnlyHealth(
      db,
      workspaceId: ws,
    );
    return DataHealthReport(
      workspaceId: ws,
      checkedAt: DateTime.now(),
      inventory: inventory,
      cashboxes: cashboxes,
      sync: sync,
    );
  }
}
