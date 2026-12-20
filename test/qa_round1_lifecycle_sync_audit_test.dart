import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexora_app/core/accounting.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/ids.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/sync/apply_remote.dart';
import 'package:nexora_app/data/sync/conflict_resolver.dart';
import 'package:nexora_app/data/sync/operation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory tmp;
  late Database db;
  late Repo repo;

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    tmp = await Directory.systemTemp.createTemp('nexora_round1_audit_');
    db = await databaseFactory.openDatabase(
      '${tmp.path}/round1_audit.db',
      options: OpenDatabaseOptions(
        onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON'),
      ),
    );
    await AppDatabase.createSchema(db);
    repo = Repo(databaseProvider: () async => db);
    await repo.initSyncInfra();
  });

  tearDown(() async {
    await db.close();
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  Future<double> whQty(int warehouseId, int itemId) async {
    final rows = await db.query(
      'warehouse_stocks',
      columns: const ['quantity'],
      where: 'warehouse_id = ? AND item_id = ?',
      whereArgs: [warehouseId, itemId],
      limit: 1,
    );
    return rows.isEmpty ? 0.0 : ((rows.first['quantity'] as num?) ?? 0.0).toDouble();
  }

  test('[C1] cash sales return deducts cashbox and restores stock to original warehouse', () async {
    final now = DateTime.now();
    final whMain = await repo.saveWarehouse(
      Warehouse(name: 'الرئيسي', isDefault: true, createdAt: now, updatedAt: now),
    );
    final whBranch = await repo.saveWarehouse(
      Warehouse(name: 'الفرعي', isDefault: false, createdAt: now, updatedAt: now),
    );
    final cbId = await repo.saveCashbox(
      Cashbox(
        name: 'درج الفرع',
        kind: CashboxKind.drawer,
        currency: 'YER',
        openingBalance: 1000,
        createdAt: now,
        updatedAt: now,
      ),
    );
    final itemId = await repo.saveItem(
      Item(
        name: 'شاي',
        unit: 'علبة',
        buyPrice: 100,
        sellPrice: 200,
        quantity: 0,
        createdAt: now,
        updatedAt: now,
      ),
    );
    await repo.savePurchaseInvoice(
      paymentMode: 'credit',
      supplierId: await repo.saveAccount(
        Account(name: 'مورد الشاي', kind: AccountKind.supplier, currency: 'YER', createdAt: now, updatedAt: now),
      ),
      lines: [PurchaseLineInput(itemId: itemId, name: 'شاي', unit: 'علبة', quantity: 10, buyPrice: 100)],
      date: now,
      warehouseId: whBranch,
    );

    final saleId = await repo.saveTx(
      Tx(
        type: OpType.revenue,
        amount: 600,
        currency: 'YER',
        warehouseId: whBranch,
        cashboxId: cbId,
        date: now,
        createdAt: now,
        updatedAt: now,
      ),
      items: [InvoiceLine(itemId: itemId, name: 'شاي', unit: 'علبة', quantity: 3, unitPrice: 200, total: 600)],
      deductStock: true,
    );
    expect(await whQty(whBranch, itemId), closeTo(7, 0.001));
    expect(await whQty(whMain, itemId), closeTo(0, 0.001));

    final saleTx = (await repo.transactionById(saleId))!;
    final retId = await repo.processSalesReturn(
      originalTx: saleTx,
      refundCash: true,
      returnLines: [InvoiceLine(itemId: itemId, name: 'شاي', unit: 'علبة', quantity: 2, unitPrice: 200, total: 400)],
      reason: 'تالف',
    );

    final retRow = (await db.query('transactions', where: 'id = ?', whereArgs: [retId])).first;
    expect(retRow['doc_kind'], 'sale_return');
    expect(retRow['warehouse_id'], whBranch);
    expect(retRow['cashbox_id'], cbId);
    expect(await whQty(whBranch, itemId), closeTo(9, 0.001));
    expect(await whQty(whMain, itemId), closeTo(0, 0.001));

    final cb = (await repo.cashboxes(respectScope: false)).firstWhere((c) => c.id == cbId);
    expect(cb.currentBalance, closeTo(1200, 0.001)); // 1000 + 600 - 400
  });

  test('[C2] restoreFromTrash preserves secondary warehouse for sale, purchase, and sales return', () async {
    final now = DateTime.now();
    final whMain = await repo.saveWarehouse(
      Warehouse(name: 'الرئيسي', isDefault: true, createdAt: now, updatedAt: now),
    );
    final whBranch = await repo.saveWarehouse(
      Warehouse(name: 'الفرعي', isDefault: false, createdAt: now, updatedAt: now),
    );
    await repo.setDefaultWarehouseId(whMain);

    final supplierId = await repo.saveAccount(
      Account(name: 'مورد', kind: AccountKind.supplier, currency: 'YER', createdAt: now, updatedAt: now),
    );
    final itemId = await repo.saveItem(
      Item(name: 'سكر', unit: 'كيس', buyPrice: 50, sellPrice: 80, quantity: 0, createdAt: now, updatedAt: now),
    );

    final purId = await repo.savePurchaseInvoice(
      supplierId: supplierId,
      paymentMode: 'credit',
      lines: [PurchaseLineInput(itemId: itemId, name: 'سكر', unit: 'كيس', quantity: 10, buyPrice: 50)],
      date: now,
      warehouseId: whBranch,
    );
    expect(await whQty(whBranch, itemId), closeTo(10, 0.001));

    // Delete & restore purchase
    await repo.deleteTx(purId);
    expect(await whQty(whBranch, itemId), closeTo(0, 0.001));
    var trash = await repo.trash();
    await repo.restoreFromTrash(trash.first['id'] as int);
    expect(await whQty(whBranch, itemId), closeTo(10, 0.001));
    expect(await whQty(whMain, itemId), closeTo(0, 0.001));

    // Sale from whBranch, delete & restore
    final saleId = await repo.saveTx(
      Tx(
        type: OpType.revenue,
        amount: 240,
        currency: 'YER',
        warehouseId: whBranch,
        date: now,
        createdAt: now,
        updatedAt: now,
      ),
      items: [InvoiceLine(itemId: itemId, name: 'سكر', unit: 'كيس', quantity: 3, unitPrice: 80, total: 240)],
      deductStock: true,
    );
    expect(await whQty(whBranch, itemId), closeTo(7, 0.001));
    await repo.deleteTx(saleId);
    expect(await whQty(whBranch, itemId), closeTo(10, 0.001));
    trash = await repo.trash();
    await repo.restoreFromTrash(trash.first['id'] as int);
    expect(await whQty(whBranch, itemId), closeTo(7, 0.001));
    expect(await whQty(whMain, itemId), closeTo(0, 0.001));

    // Sales return from whBranch, delete & restore
    final saleTx = (await repo.transactionById(saleId))!;
    final retId = await repo.processSalesReturn(
      originalTx: saleTx,
      refundCash: true,
      returnLines: [InvoiceLine(itemId: itemId, name: 'سكر', unit: 'كيس', quantity: 2, unitPrice: 80, total: 160)],
    );
    expect(await whQty(whBranch, itemId), closeTo(9, 0.001));
    await repo.deleteTx(retId);
    expect(await whQty(whBranch, itemId), closeTo(7, 0.001));
    trash = await repo.trash();
    await repo.restoreFromTrash(trash.first['id'] as int);
    expect(await whQty(whBranch, itemId), closeTo(9, 0.001));
    expect(await whQty(whMain, itemId), closeTo(0, 0.001));
  });

  test('[C3] editing sale warehouse returns old lines to previous warehouse and deducts from new warehouse', () async {
    await repo.setSetting('cashbox.allowNegative', '1');
    final now = DateTime.now();
    final whA = await repo.saveWarehouse(
      Warehouse(name: 'مخزن أ', isDefault: true, createdAt: now, updatedAt: now),
    );
    final whB = await repo.saveWarehouse(
      Warehouse(name: 'مخزن ب', isDefault: false, createdAt: now, updatedAt: now),
    );
    final supplierId = await repo.saveAccount(
      Account(name: 'مورد', kind: AccountKind.supplier, currency: 'YER', createdAt: now, updatedAt: now),
    );
    final itemId = await repo.saveItem(
      Item(name: 'دقيق', unit: 'كيس', buyPrice: 40, sellPrice: 60, quantity: 0, createdAt: now, updatedAt: now),
    );
    await repo.savePurchaseInvoice(
      supplierId: supplierId,
      paymentMode: 'credit',
      lines: [PurchaseLineInput(itemId: itemId, name: 'دقيق', unit: 'كيس', quantity: 10, buyPrice: 40)],
      date: now,
      warehouseId: whA,
    );
    await repo.savePurchaseInvoice(
      supplierId: supplierId,
      paymentMode: 'credit',
      lines: [PurchaseLineInput(itemId: itemId, name: 'دقيق', unit: 'كيس', quantity: 10, buyPrice: 40)],
      date: now,
      warehouseId: whB,
    );

    final saleId = await repo.saveTx(
      Tx(
        type: OpType.revenue,
        amount: 180,
        currency: 'YER',
        warehouseId: whA,
        date: now,
        createdAt: now,
        updatedAt: now,
      ),
      items: [InvoiceLine(itemId: itemId, name: 'دقيق', unit: 'كيس', quantity: 3, unitPrice: 60, total: 180)],
      deductStock: true,
    );
    expect(await whQty(whA, itemId), closeTo(7, 0.001));
    expect(await whQty(whB, itemId), closeTo(10, 0.001));

    // Switch invoice warehouse from whA -> whB
    final existing = (await repo.transactionById(saleId))!;
    await repo.saveTx(
      existing.copyWith(warehouseId: whB, amount: 240),
      items: [InvoiceLine(itemId: itemId, name: 'دقيق', unit: 'كيس', quantity: 4, unitPrice: 60, total: 240)],
      deductStock: true,
    );
    expect(await whQty(whA, itemId), closeTo(10, 0.001));
    expect(await whQty(whB, itemId), closeTo(6, 0.001));

    // Switch sale -> non-sale (expense): old lines returned to whB, no new sale deduction
    final updated = (await repo.transactionById(saleId))!;
    await repo.saveTx(
      updated.copyWith(type: OpType.expense),
      items: const <InvoiceLine>[],
      deductStock: true,
    );
    expect(await whQty(whB, itemId), closeTo(10, 0.001));
  });

  test('[C4] sale saved with deductStock=false does not fabricate stock on delete', () async {
    await repo.setSetting('cashbox.allowNegative', '1');
    final now = DateTime.now();
    final wh = await repo.saveWarehouse(
      Warehouse(name: 'الرئيسي', isDefault: true, createdAt: now, updatedAt: now),
    );
    final itemId = await repo.saveItem(
      Item(name: 'قهوة', unit: 'علبة', buyPrice: 10, sellPrice: 20, quantity: 0, createdAt: now, updatedAt: now),
    );
    await repo.savePurchaseInvoice(
      paymentMode: 'cash',
      lines: [PurchaseLineInput(itemId: itemId, name: 'قهوة', unit: 'علبة', quantity: 5, buyPrice: 10)],
      date: now,
      warehouseId: wh,
    );
    final saleId = await repo.saveTx(
      Tx(type: OpType.revenue, amount: 60, currency: 'YER', warehouseId: wh, date: now, createdAt: now, updatedAt: now),
      items: [InvoiceLine(itemId: itemId, name: 'قهوة', unit: 'علبة', quantity: 3, unitPrice: 20, total: 60)],
      deductStock: false,
    );
    expect(await whQty(wh, itemId), closeTo(5, 0.001));
    await repo.deleteTx(saleId);
    expect(await whQty(wh, itemId), closeTo(5, 0.001));
  });

  test('[C5] remote stockMove delete and restore sync warehouse_stocks and items.quantity', () async {
    final now = DateTime.now();
    final nowIso = now.toIso8601String();
    final wh = await repo.saveWarehouse(
      Warehouse(name: 'الرئيسي', isDefault: true, createdAt: now, updatedAt: now),
    );
    final itemId = await repo.saveItem(
      Item(name: 'ملح', unit: 'كيس', buyPrice: 5, sellPrice: 10, quantity: 0, createdAt: now, updatedAt: now),
    );
    await db.insert(
      'warehouse_stocks',
      {
        'id': newGlobalId(),
        'workspace_id': repo.requireWorkspaceId,
        'warehouse_id': wh,
        'item_id': itemId,
        'quantity': 10.0,
        'min_quantity': 0.0,
        'updated_at': nowIso,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await db.update('items', {'quantity': 10.0}, where: 'id = ?', whereArgs: [itemId]);
    final moveId = newGlobalId();
    await db.insert('stock_moves', {
      'id': moveId,
      'workspace_id': repo.requireWorkspaceId,
      'item_id': itemId,
      'warehouse_id': wh,
      'quantity': 4.0,
      'kind': 'purchase',
      'unit_price': 5.0,
      'notes': 'test move',
      'date': nowIso,
      'created_at': nowIso,
      'deleted_at': '',
    });

    final delOp = SyncOperation(
      id: 'op-del-sm-1',
      deviceId: 'REMOTE-DEV',
      workspaceId: repo.requireWorkspaceId,
      userId: 1,
      entityType: EntityKind.stockMove,
      entityId: '$moveId',
      opType: OpKind.delete_,
      version: 2,
      parentOpId: '',
      payload: {'id': moveId, 'item_id': itemId, 'warehouse_id': wh, 'quantity': 4.0, 'kind': 'purchase'},
      deviceTime: nowIso,
      timestamp: nowIso,
    );
    await db.transaction((txn) => repo.applyRemoteOperation(txn, delOp, ConflictResolver()));
    expect(await whQty(wh, itemId), closeTo(6, 0.001));
    expect((await repo.item(itemId))!.quantity, closeTo(6, 0.001));

    final restoreOp = SyncOperation(
      id: 'op-res-sm-1',
      deviceId: 'REMOTE-DEV',
      workspaceId: repo.requireWorkspaceId,
      userId: 1,
      entityType: EntityKind.stockMove,
      entityId: '$moveId',
      opType: OpKind.restore,
      version: 3,
      parentOpId: 'op-del-sm-1',
      payload: {
        'id': moveId,
        'item_id': itemId,
        'warehouse_id': wh,
        'quantity': 4.0,
        'kind': 'purchase',
        'deleted_at': '',
      },
      deviceTime: now.add(const Duration(seconds: 2)).toIso8601String(),
      timestamp: now.add(const Duration(seconds: 2)).toIso8601String(),
    );
    await db.transaction((txn) => repo.applyRemoteOperation(txn, restoreOp, ConflictResolver()));
    expect(await whQty(wh, itemId), closeTo(10, 0.001));
    expect((await repo.item(itemId))!.quantity, closeTo(10, 0.001));
  });

  test('[C6] voucher lifecycle: transfer switch cleans cashbox, pending cancels tx, delete is soft, audit lock enforced', () async {
    final now = DateTime.now();
    final cbId = await repo.saveCashbox(
      Cashbox(name: 'الرئيسي', kind: CashboxKind.main, isMain: true, currency: 'YER', openingBalance: 0, createdAt: now, updatedAt: now),
    );
    final accA = await repo.saveAccount(
      Account(name: 'حساب أ', kind: AccountKind.customer, currency: 'YER', createdAt: now, updatedAt: now),
    );
    final accB = await repo.saveAccount(
      Account(name: 'حساب ب', kind: AccountKind.customer, currency: 'YER', createdAt: now, updatedAt: now),
    );

    final vId = await repo.saveVoucher(
      Voucher(
        number: 'RV-100',
        kind: VoucherKind.receipt,
        accountId: accA,
        cashboxId: cbId,
        amount: 500,
        currency: 'YER',
        status: 'approved',
        date: now,
        createdAt: now,
        updatedAt: now,
      ),
    );
    var cb = (await repo.cashboxes(respectScope: false)).firstWhere((c) => c.id == cbId);
    expect(cb.currentBalance, closeTo(500, 0.001));

    // Switch receipt -> transfer: stale cashbox_moves must be deleted
    final savedV = (await repo.voucher(vId))!;
    await repo.saveVoucher(
      savedV.copyWith(kind: VoucherKind.transfer, notes: '[TRANSFER_TO:$accB]'),
    );
    cb = (await repo.cashboxes(respectScope: false)).firstWhere((c) => c.id == cbId);
    expect(cb.currentBalance, closeTo(0, 0.001));

    // Revert approved -> pending: linked tx must be soft-deleted
    final afterTransfer = (await repo.voucher(vId))!;
    await repo.saveVoucher(afterTransfer.copyWith(status: 'pending'));
    final linkedTxRow = (await db.query('transactions', where: 'id = ?', whereArgs: [afterTransfer.txId])).first;
    expect('${linkedTxRow['deleted_at'] ?? ''}'.isNotEmpty, isTrue);

    // Re-approve, then deleteVoucher must soft-delete (row stays with deleted_at)
    await repo.saveVoucher(afterTransfer.copyWith(status: 'approved'));
    await repo.deleteVoucher(vId);
    final vRow = (await db.query('vouchers', where: 'id = ?', whereArgs: [vId])).first;
    expect('${vRow['deleted_at'] ?? ''}'.isNotEmpty, isTrue);

    // Audit lock enforced on old voucher for non-admin
    final oldDate = now.subtract(const Duration(days: 90));
    final oldVId = await repo.saveVoucher(
      Voucher(
        number: 'RV-OLD',
        kind: VoucherKind.receipt,
        accountId: accA,
        cashboxId: cbId,
        amount: 100,
        currency: 'YER',
        status: 'approved',
        date: oldDate,
        createdAt: oldDate,
        updatedAt: oldDate,
      ),
    );
    final oldV = (await repo.voucher(oldVId))!;
    await repo.setSetting('auditLockDays', '30');
    await db.update('devices', {'is_owner': 0});
    await db.update('users', {'is_me': 0});
    await db.insert('users', {
      'name': 'محاسب مقيد',
      'role': 'agent',
      'is_me': 1,
      'active': 1,
      'permissions': 'add_tx,edit_tx,delete_tx,approve_vouchers',
      'created_at': now.toIso8601String(),
      'updated_at': now.toIso8601String(),
    });
    await expectLater(repo.deleteVoucher(oldVId), throwsStateError);
    await expectLater(repo.saveVoucher(oldV.copyWith(amount: 999)), throwsStateError);
  });

  test('[H2] & [H3] electronic pay channel routes to bank cashbox and switching cash->credit clears cashbox_id', () async {
    final now = DateTime.now();
    final drawerId = await repo.saveCashbox(
      Cashbox(name: 'درج الكاش', kind: CashboxKind.drawer, currency: 'YER', isMain: true, openingBalance: 0, createdAt: now, updatedAt: now),
    );
    final bankId = await repo.saveCashbox(
      Cashbox(name: 'بنك الكريمي', kind: CashboxKind.bank, currency: 'YER', openingBalance: 0, createdAt: now, updatedAt: now),
    );
    await repo.setPaymentChannelCashboxId('كريمي', bankId);

    final custId = await repo.saveAccount(
      Account(name: 'عميل', kind: AccountKind.customer, currency: 'YER', createdAt: now, updatedAt: now),
    );

    final txId = await repo.saveTx(
      Tx(
        accountId: custId,
        type: OpType.revenue,
        amount: 300,
        currency: 'YER',
        notes: '[PAY_CHANNEL:كريمي]',
        date: now,
        createdAt: now,
        updatedAt: now,
      ),
    );
    var drawer = (await repo.cashboxes(respectScope: false)).firstWhere((c) => c.id == drawerId);
    var bank = (await repo.cashboxes(respectScope: false)).firstWhere((c) => c.id == bankId);
    expect(drawer.currentBalance, closeTo(0, 0.001));
    expect(bank.currentBalance, closeTo(300, 0.001));

    // Switch revenue -> debit (credit): cashbox_id must become NULL
    final savedTx = (await repo.transactionById(txId))!;
    await repo.saveTx(savedTx.copyWith(type: OpType.debit));
    final rowAfter = (await db.query('transactions', where: 'id = ?', whereArgs: [txId])).first;
    expect(rowAfter['cashbox_id'], isNull);
    bank = (await repo.cashboxes(respectScope: false)).firstWhere((c) => c.id == bankId);
    expect(bank.currentBalance, closeTo(0, 0.001));
  });

  test('[H4] unallocated legacy stock seeds canonical main warehouse instead of device preference', () async {
    await repo.setSetting('cashbox.allowNegative', '1');
    final now = DateTime.now();
    final whMain = await repo.saveWarehouse(
      Warehouse(name: 'الرئيسي', isDefault: true, createdAt: now, updatedAt: now),
    );
    final whBranch = await repo.saveWarehouse(
      Warehouse(name: 'الفرعي', isDefault: false, createdAt: now, updatedAt: now),
    );
    await repo.setDefaultWarehouseId(whBranch);

    final itemId = await repo.saveItem(
      Item(name: 'قديم', unit: 'حبة', buyPrice: 10, sellPrice: 15, quantity: 20, createdAt: now, updatedAt: now),
    );
    await repo.savePurchaseInvoice(
      paymentMode: 'cash',
      lines: [PurchaseLineInput(itemId: itemId, name: 'قديم', unit: 'حبة', quantity: 5, buyPrice: 10)],
      date: now,
      warehouseId: whBranch,
    );
    expect(await whQty(whMain, itemId), closeTo(20, 0.001));
    expect(await whQty(whBranch, itemId), closeTo(5, 0.001));
  });

  test('[M5] deleteStockMove blocks direct deletion of StockKind.adjust', () async {
    final now = DateTime.now();
    final wh = await repo.saveWarehouse(
      Warehouse(name: 'الرئيسي', isDefault: true, createdAt: now, updatedAt: now),
    );
    final itemId = await repo.saveItem(
      Item(name: 'مادة', unit: 'حبة', buyPrice: 10, sellPrice: 20, quantity: 5, createdAt: now, updatedAt: now),
    );
    final moveId = newGlobalId();
    await db.insert('stock_moves', {
      'id': moveId,
      'workspace_id': repo.requireWorkspaceId,
      'item_id': itemId,
      'warehouse_id': wh,
      'quantity': 8.0,
      'kind': 'adjust',
      'unit_price': 10.0,
      'notes': 'جرد',
      'date': now.toIso8601String(),
      'created_at': now.toIso8601String(),
      'deleted_at': '',
    });
    await expectLater(repo.deleteStockMove(moveId), throwsStateError);
  });
}
