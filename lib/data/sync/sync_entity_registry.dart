// سجل كيانات المزامنة المركزي (Sync Entity Registry) — المرحلة 2.
//
// مصدر الحقيقة الموحّد لكل `EntityKind` في `operation.dart`:
//   - اسم جدول SQLite المقابل
//   - المفتاح الأساسي
//   - شموله في لقطة المنشأة الكاملة (`cloud_join.dart` / `snapshot_apply.dart`)
//   - تصنيفه السيادي أو المقيد بصلاحية المخازن
library;

import 'operation.dart';

class SyncEntitySpec {
  final EntityKind kind;
  final String table;
  final String primaryKey;
  final bool inCoreSnapshot;
  final bool ownerOnly;
  final bool warehousePrivileged;

  const SyncEntitySpec({
    required this.kind,
    required this.table,
    this.primaryKey = 'id',
    this.inCoreSnapshot = true,
    this.ownerOnly = false,
    this.warehousePrivileged = false,
  });
}

class SyncEntityRegistry {
  SyncEntityRegistry._();

  static const Map<EntityKind, SyncEntitySpec> specs =
      <EntityKind, SyncEntitySpec>{
    EntityKind.account: SyncEntitySpec(kind: EntityKind.account, table: 'accounts'),
    EntityKind.tx: SyncEntitySpec(kind: EntityKind.tx, table: 'transactions'),
    EntityKind.item: SyncEntitySpec(kind: EntityKind.item, table: 'items'),
    EntityKind.itemCategory: SyncEntitySpec(
      kind: EntityKind.itemCategory,
      table: 'item_categories',
    ),
    EntityKind.stockMove: SyncEntitySpec(
      kind: EntityKind.stockMove,
      table: 'stock_moves',
    ),
    EntityKind.voucher: SyncEntitySpec(kind: EntityKind.voucher, table: 'vouchers'),
    EntityKind.user: SyncEntitySpec(
      kind: EntityKind.user,
      table: 'users',
      ownerOnly: true,
    ),
    EntityKind.currency: SyncEntitySpec(
      kind: EntityKind.currency,
      table: 'currencies',
      primaryKey: 'code',
    ),
    EntityKind.setting: SyncEntitySpec(
      kind: EntityKind.setting,
      table: 'settings',
      primaryKey: 'key',
      inCoreSnapshot: false,
    ),
    EntityKind.category: SyncEntitySpec(
      kind: EntityKind.category,
      table: 'categories',
    ),
    EntityKind.conversation: SyncEntitySpec(
      kind: EntityKind.conversation,
      table: 'conversations',
    ),
    EntityKind.message: SyncEntitySpec(
      kind: EntityKind.message,
      table: 'messages',
    ),
    EntityKind.userPermission: SyncEntitySpec(
      kind: EntityKind.userPermission,
      table: 'user_permissions',
      primaryKey: 'user_email',
      ownerOnly: true,
    ),
    EntityKind.section: SyncEntitySpec(kind: EntityKind.section, table: 'sections'),
    EntityKind.reminder: SyncEntitySpec(
      kind: EntityKind.reminder,
      table: 'reminders',
    ),
    EntityKind.workShift: SyncEntitySpec(
      kind: EntityKind.workShift,
      table: 'work_shifts',
    ),
    EntityKind.cashbox: SyncEntitySpec(
      kind: EntityKind.cashbox,
      table: 'cashboxes',
    ),
    EntityKind.cashboxMove: SyncEntitySpec(
      kind: EntityKind.cashboxMove,
      table: 'cashbox_moves',
    ),
    EntityKind.expenseCategory: SyncEntitySpec(
      kind: EntityKind.expenseCategory,
      table: 'expense_categories',
    ),
    EntityKind.warehouse: SyncEntitySpec(
      kind: EntityKind.warehouse,
      table: 'warehouses',
      warehousePrivileged: true,
    ),
    EntityKind.warehouseStock: SyncEntitySpec(
      kind: EntityKind.warehouseStock,
      table: 'warehouse_stocks',
      warehousePrivileged: true,
    ),
    EntityKind.warehouseTransfer: SyncEntitySpec(
      kind: EntityKind.warehouseTransfer,
      table: 'warehouse_transfers',
      warehousePrivileged: true,
    ),
    EntityKind.employee: SyncEntitySpec(
      kind: EntityKind.employee,
      table: 'employees',
    ),
    EntityKind.employeeLedger: SyncEntitySpec(
      kind: EntityKind.employeeLedger,
      table: 'employee_ledger',
    ),
    // كيانات الصيدلية الموروثة (مُجمّدة — يُحظر إضافة قوالب موازية جديدة بنفس النمط).
    EntityKind.pharmacyDrug: SyncEntitySpec(
      kind: EntityKind.pharmacyDrug,
      table: 'pharmacy_drugs',
    ),
    EntityKind.pharmacyBatch: SyncEntitySpec(
      kind: EntityKind.pharmacyBatch,
      table: 'pharmacy_batches',
    ),
    EntityKind.pharmacyInvoice: SyncEntitySpec(
      kind: EntityKind.pharmacyInvoice,
      table: 'pharmacy_invoices',
    ),
    EntityKind.pharmacyPurchase: SyncEntitySpec(
      kind: EntityKind.pharmacyPurchase,
      table: 'pharmacy_purchases',
    ),
    EntityKind.pharmacyShift: SyncEntitySpec(
      kind: EntityKind.pharmacyShift,
      table: 'pharmacy_shifts',
    ),
    EntityKind.pharmacyMovement: SyncEntitySpec(
      kind: EntityKind.pharmacyMovement,
      table: 'pharmacy_movements',
    ),
  };

  static String tableFor(EntityKind kind) =>
      specs[kind]?.table ?? '__unknown__';

  static String primaryKeyFor(EntityKind kind) =>
      specs[kind]?.primaryKey ?? 'id';

  static Iterable<String> get snapshotTables =>
      specs.values.where((s) => s.inCoreSnapshot).map((s) => s.table);
}
