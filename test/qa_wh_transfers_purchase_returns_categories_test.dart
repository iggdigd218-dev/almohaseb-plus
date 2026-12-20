import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexora_app/core/accounting.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/sync/apply_remote.dart';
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
    tmp = await Directory.systemTemp.createTemp('nexora_qa_audit_');
    db = await databaseFactory.openDatabase(
      '${tmp.path}/qa_audit.db',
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

  group('Phase 1 — Warehouse transfers & reversal', () {
    test('blocks transfer from empty warehouse even with allowNegativeStock=1 & restaurant activity', () async {
      final now = DateTime.now();
      await repo.setSetting('allowNegativeStock', '1');
      await repo.setSetting('businessActivity', 'restaurant');

      final wh1 = await repo.saveWarehouse(
        Warehouse(name: 'الرئيسي', isDefault: true, createdAt: now, updatedAt: now),
      );
      final wh2 = await repo.saveWarehouse(
        Warehouse(name: 'الفرعي', isDefault: false, createdAt: now, updatedAt: now),
      );
      final itemId = await repo.saveItem(
        Item(name: 'أرز بسمتي', unit: 'كيس', buyPrice: 100, sellPrice: 130, quantity: 0, createdAt: now, updatedAt: now),
      );

      expect(
        () => repo.createWarehouseTransfer(
          fromWarehouseId: wh1,
          toWarehouseId: wh2,
          items: [WarehouseTransferItem(itemId: itemId, itemName: 'أرز بسمتي', qty: 5, unit: 'كيس')],
        ),
        throwsA(isA<StateError>()),
      );
    });

    test('blocks same-warehouse transfer and duplicate item lines; preserves total on valid transfer', () async {
      await repo.setSetting('cashbox.allowNegative', '1');
      final now = DateTime.now();
      final wh1 = await repo.saveWarehouse(
        Warehouse(name: 'الرئيسي', isDefault: true, createdAt: now, updatedAt: now),
      );
      final wh2 = await repo.saveWarehouse(
        Warehouse(name: 'الفرعي', isDefault: false, createdAt: now, updatedAt: now),
      );
      final itemId = await repo.saveItem(
        Item(name: 'زيت طعام', unit: 'كرتون', buyPrice: 200, sellPrice: 250, quantity: 10, createdAt: now, updatedAt: now),
      );

      // Seed via purchase into wh1
      await repo.savePurchaseInvoice(
        paymentMode: 'cash',
        lines: [PurchaseLineInput(itemId: itemId, name: 'زيت طعام', unit: 'كرتون', quantity: 5, buyPrice: 200)],
        date: now,
        warehouseId: wh1,
      );

      // Same warehouse forbidden
      expect(
        () => repo.createWarehouseTransfer(
          fromWarehouseId: wh1,
          toWarehouseId: wh1,
          items: [WarehouseTransferItem(itemId: itemId, itemName: 'زيت طعام', qty: 1, unit: 'كرتون')],
        ),
        throwsA(isA<StateError>()),
      );

      // Duplicate item lines forbidden
      expect(
        () => repo.createWarehouseTransfer(
          fromWarehouseId: wh1,
          toWarehouseId: wh2,
          items: [
            WarehouseTransferItem(itemId: itemId, itemName: 'زيت طعام', qty: 1, unit: 'كرتون'),
            WarehouseTransferItem(itemId: itemId, itemName: 'زيت طعام', qty: 2, unit: 'كرتون'),
          ],
        ),
        throwsA(isA<StateError>()),
      );

      final beforeTotal = ((await db.query('items', where: 'id = ?', whereArgs: [itemId])).first['quantity'] as num).toDouble();
      final trId = await repo.createWarehouseTransfer(
        fromWarehouseId: wh1,
        toWarehouseId: wh2,
        items: [WarehouseTransferItem(itemId: itemId, itemName: 'زيت طعام', qty: 4, unit: 'كرتون')],
      );
      expect(trId, greaterThan(0));

      final s1 = (await repo.warehouseStocks(warehouseId: wh1)).firstWhere((s) => s.itemId == itemId).quantity;
      final s2 = (await repo.warehouseStocks(warehouseId: wh2)).firstWhere((s) => s.itemId == itemId).quantity;
      final afterTotal = ((await db.query('items', where: 'id = ?', whereArgs: [itemId])).first['quantity'] as num).toDouble();
      expect(s1, closeTo(beforeTotal - 4, 0.001));
      expect(s2, closeTo(4, 0.001));
      expect(afterTotal, closeTo(beforeTotal, 0.001));
    });

    test('reverseWarehouseTransfer creates reversal doc, restores stock, and blocks double reversal', () async {
      await repo.setSetting('cashbox.allowNegative', '1');
      final now = DateTime.now();
      final wh1 = await repo.saveWarehouse(
        Warehouse(name: 'الرئيسي', isDefault: true, createdAt: now, updatedAt: now),
      );
      final wh2 = await repo.saveWarehouse(
        Warehouse(name: 'الفرعي', isDefault: false, createdAt: now, updatedAt: now),
      );
      final itemId = await repo.saveItem(
        Item(name: 'سكر ناعم', unit: 'كيس', buyPrice: 80, sellPrice: 100, quantity: 0, createdAt: now, updatedAt: now),
      );
      await repo.savePurchaseInvoice(
        paymentMode: 'cash',
        lines: [PurchaseLineInput(itemId: itemId, name: 'سكر ناعم', unit: 'كيس', quantity: 10, buyPrice: 80)],
        date: now,
        warehouseId: wh1,
      );

      final trId = await repo.createWarehouseTransfer(
        fromWarehouseId: wh1,
        toWarehouseId: wh2,
        items: [WarehouseTransferItem(itemId: itemId, itemName: 'سكر ناعم', qty: 6, unit: 'كيس')],
      );

      final revId = await repo.reverseWarehouseTransfer(trId, reason: 'خطأ إدخال');
      expect(revId, greaterThan(0));

      final origRow = (await db.query('warehouse_transfers', where: 'id = ?', whereArgs: [trId])).first;
      expect(origRow['status'], 'reversed');

      final s1 = (await repo.warehouseStocks(warehouseId: wh1)).firstWhere((s) => s.itemId == itemId).quantity;
      final s2 = (await repo.warehouseStocks(warehouseId: wh2)).firstWhere((s) => s.itemId == itemId).quantity;
      expect(s1, closeTo(10, 0.001));
      expect(s2, closeTo(0, 0.001));

      // Double reversal must fail
      expect(
        () => repo.reverseWarehouseTransfer(trId),
        throwsA(isA<StateError>()),
      );
    });

    test('unallocated item stock seeds to enterprise primary warehouse (is_default=1), not device preferred warehouse', () async {
      await repo.setSetting('cashbox.allowNegative', '1');
      final now = DateTime.now();
      final primaryWh = await repo.saveWarehouse(
        Warehouse(name: 'المخزن الرئيسي', isDefault: true, createdAt: now, updatedAt: now),
      );
      final localPrefWh = await repo.saveWarehouse(
        Warehouse(name: 'فرع الجهاز', isDefault: false, createdAt: now, updatedAt: now),
      );
      await repo.setDefaultWarehouseId(localPrefWh);

      final itemId = await repo.saveItem(
        Item(name: 'شاي فاخر', unit: 'علبة', buyPrice: 50, sellPrice: 70, quantity: 20, createdAt: now, updatedAt: now),
      );

      // Buying into localPrefWh triggers initial unallocated seeding of 20 into primaryWh
      await repo.savePurchaseInvoice(
        paymentMode: 'cash',
        lines: [PurchaseLineInput(itemId: itemId, name: 'شاي فاخر', unit: 'علبة', quantity: 5, buyPrice: 50)],
        date: now,
        warehouseId: localPrefWh,
      );

      final mainQty = (await repo.warehouseStocks(warehouseId: primaryWh)).firstWhere((s) => s.itemId == itemId).quantity;
      final prefQty = (await repo.warehouseStocks(warehouseId: localPrefWh)).firstWhere((s) => s.itemId == itemId).quantity;
      expect(mainQty, closeTo(20, 0.001));
      expect(prefQty, closeTo(5, 0.001));
    });
  });

  group('Phase 2 — Purchase returns & stock history tracking', () {
    test('linked purchase return enforces ceiling, updates supplier debit note & stock, excludes from sales reconciliation', () async {
      final now = DateTime.now();
      final whId = await repo.saveWarehouse(
        Warehouse(name: 'مخزن الجملة', isDefault: true, createdAt: now, updatedAt: now),
      );
      final supId = await repo.saveAccount(
        Account(name: 'مورد النخبة', kind: AccountKind.supplier, currency: 'YER', createdAt: now, updatedAt: now),
      );
      final itemId = await repo.saveItem(
        Item(name: 'حليب مجفف', unit: 'علبة', buyPrice: 100, sellPrice: 120, quantity: 0, createdAt: now, updatedAt: now),
      );

      final purTxId = await repo.savePurchaseInvoice(
        supplierId: supId,
        paymentMode: 'credit',
        lines: [PurchaseLineInput(itemId: itemId, name: 'حليب مجفف', unit: 'علبة', quantity: 10, buyPrice: 100)],
        date: now,
        warehouseId: whId,
      );
      final purTx = Tx.fromMap((await db.query('transactions', where: 'id = ?', whereArgs: [purTxId])).first);

      // Exceeding original purchased qty must throw
      expect(
        () => repo.createPurchaseReturn(
          originalPurchaseTx: purTx,
          supplierId: supId,
          warehouseId: whId,
          refundCash: false,
          items: [InvoiceLine(itemId: itemId, name: 'حليب مجفف', unit: 'علبة', quantity: 11, unitPrice: 100, total: 1100)],
        ),
        throwsA(isA<StateError>()),
      );

      // Valid credit return (Debit Note) for 4 units
      final retId = await repo.createPurchaseReturn(
        originalPurchaseTx: purTx,
        supplierId: supId,
        warehouseId: whId,
        refundCash: false,
        reason: 'اتفاق سوق',
        items: [InvoiceLine(itemId: itemId, name: 'حليب مجفف', unit: 'علبة', quantity: 4, unitPrice: 100, total: 400)],
      );
      expect(retId, greaterThan(0));

      final itemQty = ((await db.query('items', where: 'id = ?', whereArgs: [itemId])).first['quantity'] as num).toDouble();
      expect(itemQty, closeTo(6, 0.001));

      // Second return > remaining (6) must throw
      expect(
        () => repo.createPurchaseReturn(
          originalPurchaseTx: purTx,
          supplierId: supId,
          warehouseId: whId,
          refundCash: false,
          items: [InvoiceLine(itemId: itemId, name: 'حليب مجفف', unit: 'علبة', quantity: 7, unitPrice: 100, total: 700)],
        ),
        throwsA(isA<StateError>()),
      );

      // Supplier net balance: -1000 (credit purchase) + 400 (debit note return) = -600
      final supAcc = (await repo.accounts()).firstWhere((a) => a.id == supId);
      final supBal = (await repo.allBalances([supAcc]))[supId] ?? 0.0;
      expect(supBal, closeTo(-600, 0.001));

      // Stock history includes supplier, warehouse, docNumber & purchaseReturn
      final hist = await repo.stockMoveHistory(itemId);
      final purEntry = hist.firstWhere((e) => e.kind == StockKind.purchase);
      final retEntry = hist.firstWhere((e) => e.kind == StockKind.purchaseReturn);
      expect(purEntry.accountName, 'مورد النخبة');
      expect(purEntry.warehouseName, 'مخزن الجملة');
      expect(purEntry.docNumber, isNotEmpty);
      expect(purEntry.unitPrice, closeTo(100, 0.001));
      expect(retEntry.delta, closeTo(-4, 0.001));

      // Reconcile inventory must keep quantity = 6 (never double-count purchase_return as sale)
      await ApplyRemoteOp.reconcileInventoryQuantities(db);
      final qtyAfterReconcile = ((await db.query('items', where: 'id = ?', whereArgs: [itemId])).first['quantity'] as num).toDouble();
      expect(qtyAfterReconcile, closeTo(6, 0.001));
    });

    test('cash refund free purchase return deposits into cashbox with zero net debt impact on supplier', () async {
      final now = DateTime.now();
      final whId = await repo.saveWarehouse(
        Warehouse(name: 'الرئيسي', isDefault: true, createdAt: now, updatedAt: now),
      );
      final cbId = await repo.saveCashbox(
        Cashbox(name: 'الصندوق الرئيسي', currency: 'YER', isMain: true, openingBalance: 0, createdAt: now, updatedAt: now),
      );
      final supId = await repo.saveAccount(
        Account(name: 'مورد السلام', kind: AccountKind.supplier, currency: 'YER', createdAt: now, updatedAt: now),
      );
      final itemId = await repo.saveItem(
        Item(name: 'صابون سائل', unit: 'حبة', buyPrice: 50, sellPrice: 75, quantity: 0, createdAt: now, updatedAt: now),
      );
      await repo.savePurchaseInvoice(
        supplierId: supId,
        paymentMode: 'credit',
        lines: [PurchaseLineInput(itemId: itemId, name: 'صابون سائل', unit: 'حبة', quantity: 10, buyPrice: 50)],
        date: now,
        warehouseId: whId,
      );

      final supAcc = (await repo.accounts()).firstWhere((a) => a.id == supId);
      final beforeSupBal = (await repo.allBalances([supAcc]))[supId] ?? 0.0;
      await repo.createPurchaseReturn(
        supplierId: supId,
        warehouseId: whId,
        cashboxId: cbId,
        refundCash: true,
        reason: 'منتهي الصلاحية',
        items: [InvoiceLine(itemId: itemId, name: 'صابون سائل', unit: 'حبة', quantity: 2, unitPrice: 50, total: 100)],
      );

      final afterSupBal = (await repo.allBalances([supAcc]))[supId] ?? 0.0;
      expect(afterSupBal, closeTo(beforeSupBal, 0.001));

      final moves = await repo.cashboxMoves(cbId);
      expect(moves.any((m) => m.direction == 'in' && (m.amount - 100).abs() < 0.001), isTrue);
    });

    test('purchase return blocks negative warehouse stock even when allowNegativeStock=1', () async {
      final now = DateTime.now();
      await repo.setSetting('allowNegativeStock', '1');
      final whId = await repo.saveWarehouse(
        Warehouse(name: 'الرئيسي', isDefault: true, createdAt: now, updatedAt: now),
      );
      final supId = await repo.saveAccount(
        Account(name: 'مورد اختبار', kind: AccountKind.supplier, currency: 'YER', createdAt: now, updatedAt: now),
      );
      final itemId = await repo.saveItem(
        Item(name: 'صنف نفد', unit: 'حبة', buyPrice: 20, sellPrice: 30, quantity: 0, createdAt: now, updatedAt: now),
      );

      expect(
        () => repo.createPurchaseReturn(
          supplierId: supId,
          warehouseId: whId,
          refundCash: false,
          items: [InvoiceLine(itemId: itemId, name: 'صنف نفد', unit: 'حبة', quantity: 3, unitPrice: 20, total: 60)],
        ),
        throwsA(isA<StateError>()),
      );
    });
  });

  group('Phase 3 — Account category management', () {
    test('add (dedup), rename, and delete account categories safely with sync records', () async {
      final now = DateTime.now();
      expect(await repo.addAccountCategory('كبار العملاء'), isTrue);
      // Case/whitespace-insensitive duplicate rejected
      expect(await repo.addAccountCategory('  كبار العملاء  '), isFalse);
      expect(await repo.addAccountCategory('موزعو الجملة'), isTrue);

      final a1 = await repo.saveAccount(
        Account(name: 'شركة أ', kind: AccountKind.customer, category: 'كبار العملاء', createdAt: now, updatedAt: now),
      );
      final a2 = await repo.saveAccount(
        Account(name: 'شركة ب', kind: AccountKind.customer, category: 'كبار العملاء', createdAt: now, updatedAt: now),
      );

      // Rename category updates both setting and linked accounts
      final renamedCount = await repo.renameAccountCategory('كبار العملاء', 'VIP');
      expect(renamedCount, 2);
      final rawAfterRename = (await repo.settings())['account.customCategories'] ?? '[]';
      expect((jsonDecode(rawAfterRename) as List), contains('VIP'));
      expect((jsonDecode(rawAfterRename) as List), isNot(contains('كبار العملاء')));
      expect((await db.query('accounts', where: 'id = ?', whereArgs: [a1])).first['category'], 'VIP');
      expect((await db.query('accounts', where: 'id = ?', whereArgs: [a2])).first['category'], 'VIP');

      // Delete category moving accounts to another category without deleting any account
      final movedCount = await repo.deleteAccountCategory('VIP', moveToCategory: 'موزعو الجملة');
      expect(movedCount, 2);
      expect((await db.query('accounts', where: 'id = ?', whereArgs: [a1])).first['category'], 'موزعو الجملة');
      expect((await db.query('accounts', where: 'id = ?', whereArgs: [a2])).first['category'], 'موزعو الجملة');

      // Delete category unlinking accounts
      final unlinkedCount = await repo.deleteAccountCategory('موزعو الجملة');
      expect(unlinkedCount, 2);
      expect((await db.query('accounts', where: 'id = ?', whereArgs: [a1])).first['category'], '');
      expect((await db.query('accounts', where: 'id = ?', whereArgs: [a2])).first['category'], '');
    });
  });
}
