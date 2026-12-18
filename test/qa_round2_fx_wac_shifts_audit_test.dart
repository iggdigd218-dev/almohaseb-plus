import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexora_app/core/accounting.dart';
import 'package:nexora_app/core/currency_math.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/format.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/data/providers.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/shift_service.dart';
import 'package:nexora_app/ui/reports_screen.dart';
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
    tmp = await Directory.systemTemp.createTemp('nexora_round2_audit_');
    db = await databaseFactory.openDatabase(
      '${tmp.path}/round2_audit.db',
      options: OpenDatabaseOptions(
        onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON'),
      ),
    );
    await AppDatabase.createSchema(db);
    repo = Repo(databaseProvider: () async => db);
    await repo.initSyncInfra();
    await repo.setSetting('defaultCurrency', 'YER');
  });

  tearDown(() async {
    await db.close();
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  test('[FX-C1] & [FX-M2] cashbox transfer USD -> SAR with direct pairRate 3.75 and rounding', () async {
    final now = DateTime.now();
    await repo.saveCurrency(const CurrencyDef('YER', 'الريال اليمني', 'ر.ي', 0, rate: 1));
    await repo.saveCurrency(const CurrencyDef('SAR', 'الريال السعودي', 'ر.س', 2, rate: 140));
    await repo.saveCurrency(const CurrencyDef('USD', 'الدولار الأمريكي', '\$', 2, rate: 530));

    final usdCb = await repo.saveCashbox(
      Cashbox(
        name: 'خزنة دولار',
        kind: CashboxKind.safe,
        currency: 'USD',
        openingBalance: 1000,
        createdAt: now,
        updatedAt: now,
      ),
    );
    final sarCb = await repo.saveCashbox(
      Cashbox(
        name: 'خزنة سعودي',
        kind: CashboxKind.safe,
        currency: 'SAR',
        openingBalance: 0,
        createdAt: now,
        updatedAt: now,
      ),
    );

    expect(
      CurrencyMath.convertWithPairRate(100, pairRate: 3.75, targetDecimals: 2),
      closeTo(375.0, 1e-6),
    );

    await repo.transferBetweenCashboxes(
      fromCashboxId: usdCb,
      toCashboxId: sarCb,
      amount: 100,
      rate: 3.75,
      notes: 'تحويل دولار إلى سعودي',
      date: now,
    );

    final inMoves = await db.query(
      'cashbox_moves',
      where: 'cashbox_id = ? AND direction = ?',
      whereArgs: [sarCb, 'in'],
    );
    expect(inMoves.length, 1);
    expect((inMoves.first['amount'] as num).toDouble(), closeTo(375.0, 1e-6));

    // تقريب المبلغ الناتج حسب منازل عملة الوجهة (2 منازل للريال السعودي)
    await repo.transferBetweenCashboxes(
      fromCashboxId: usdCb,
      toCashboxId: sarCb,
      amount: 10,
      rate: 3.7567,
      notes: 'تحويل بتقريب',
      date: now.add(const Duration(minutes: 1)),
    );
    final latestIn = await db.query(
      'cashbox_moves',
      where: 'cashbox_id = ? AND direction = ?',
      whereArgs: [sarCb, 'in'],
      orderBy: 'id DESC',
      limit: 1,
    );
    expect((latestIn.first['amount'] as num).toDouble(), closeTo(37.57, 1e-6));
  });

  test('[FX-M1] Fmt.money formats 3-decimal currencies without truncating to 2', () {
    expect(Fmt.money(12.345, 3), '12.345');
    expect(Fmt.money(12.5, 3), '12.500');
    expect(Fmt.money(1234.56, 2), '1,234.56');
    expect(Fmt.money(1234.56, 0), '1,235');
  });

  test('[FX-C2] itemProfits keeps single non-default currency USD consistent', () {
    final now = DateTime.now();
    final curs = [
      const CurrencyDef('YER', 'الريال اليمني', 'ر.ي', 0, rate: 1),
      const CurrencyDef('USD', 'الدولار الأمريكي', '\$', 2, rate: 530),
    ];
    final sale = Tx(
      id: 1,
      type: OpType.revenue,
      amount: 100,
      currency: 'USD',
      rate: 530,
      docKind: 'sale',
      description: 'بيع دولار',
      date: now,
      createdAt: now,
      updatedAt: now,
    );
    final table = buildReport(
      ReportTab.itemProfits,
      ReportData(
        txs: [sale],
        accounts: const [],
        balances: const {},
        txCount: const {},
        salesSummary: {
          'allowed': true,
          'costByCurrency': <String, double>{'USD': 60.0},
          'profitByCurrency': <String, double>{'USD': 40.0},
        },
      ),
      curs,
      PeriodUnit.month,
      defaultCurrency: 'YER',
    );
    final costRow = table.rows.firstWhere((r) => r[0].contains('COGS'));
    final profitRow = table.rows.firstWhere((r) => r[0].contains('صافي الربح الفعلي'));
    expect(costRow[1], Fmt.money(60.0));
    expect(costRow[3], '\$');
    expect(profitRow[1], Fmt.money(40.0));
    expect(profitRow[3], '\$');
  });

  test('[WAC-H2] carton (24 pcs) purchase in YER keeps 4-decimal cost_price precision', () async {
    final now = DateTime.now();
    await repo.saveCurrency(const CurrencyDef('YER', 'الريال اليمني', 'ر.ي', 0, rate: 1));
    final supId = await repo.saveAccount(
      Account(
        name: 'مورد جملة',
        kind: AccountKind.supplier,
        currency: 'YER',
        createdAt: now,
        updatedAt: now,
      ),
    );
    final itemId = await repo.saveItem(
      Item(
        name: 'عصير كرتون',
        unit: 'حبة',
        currency: 'YER',
        buyPrice: 0,
        sellPrice: 100,
        quantity: 0,
        createdAt: now,
        updatedAt: now,
      ),
    );

    final purId = await repo.savePurchaseInvoice(
      paymentMode: 'credit',
      supplierId: supId,
      currency: 'YER',
      lines: [
        PurchaseLineInput(
          itemId: itemId,
          name: 'عصير كرتون',
          unit: 'كرتون',
          quantity: 1,
          buyPrice: 1000,
          unitFactor: 24,
        ),
      ],
      date: now,
    );

    final tiRows = await db.query(
      'transaction_items',
      where: 'tx_id = ?',
      whereArgs: [purId],
    );
    expect(tiRows.length, 1);
    final lineCost = (tiRows.first['cost_price'] as num).toDouble();
    expect(lineCost, closeTo(41.6667, 1e-4));

    final smRows = await db.query(
      'stock_moves',
      where: "item_id = ? AND kind = 'purchase'",
      whereArgs: [itemId],
    );
    expect((smRows.first['unit_price'] as num).toDouble(), closeTo(41.6667, 1e-4));
  });

  test('[WAC-C1] deleting erroneous purchase invoice restores items.buy_price from remaining purchases', () async {
    final now = DateTime.now();
    await repo.saveCurrency(const CurrencyDef('YER', 'الريال اليمني', 'ر.ي', 0, rate: 1));
    final supId = await repo.saveAccount(
      Account(
        name: 'مورد رئيسي',
        kind: AccountKind.supplier,
        currency: 'YER',
        createdAt: now,
        updatedAt: now,
      ),
    );
    final itemId = await repo.saveItem(
      Item(
        name: 'سكر',
        unit: 'كيس',
        currency: 'YER',
        buyPrice: 0,
        sellPrice: 1500,
        quantity: 0,
        createdAt: now,
        updatedAt: now,
      ),
    );

    await repo.savePurchaseInvoice(
      paymentMode: 'credit',
      supplierId: supId,
      currency: 'YER',
      lines: [
        PurchaseLineInput(itemId: itemId, name: 'سكر', unit: 'كيس', quantity: 10, buyPrice: 1000),
      ],
      date: now,
    );
    final badPurId = await repo.savePurchaseInvoice(
      paymentMode: 'credit',
      supplierId: supId,
      currency: 'YER',
      lines: [
        PurchaseLineInput(itemId: itemId, name: 'سكر', unit: 'كيس', quantity: 10, buyPrice: 10000),
      ],
      date: now.add(const Duration(minutes: 1)),
    );

    final poisonedItem = (await repo.items()).firstWhere((i) => i.id == itemId);
    expect(poisonedItem.buyPrice, closeTo(5500.0, 0.01));

    await repo.deleteTx(badPurId);

    final healedItem = (await repo.items()).firstWhere((i) => i.id == itemId);
    expect(healedItem.buyPrice, closeTo(1000.0, 0.01));
  });

  test('[WAC-H3.4] sales return inherits original line cost_price instead of current buy_price', () async {
    final now = DateTime.now();
    await repo.saveCurrency(const CurrencyDef('YER', 'الريال اليمني', 'ر.ي', 0, rate: 1));
    final itemId = await repo.saveItem(
      Item(
        name: 'قهوة',
        unit: 'علبة',
        currency: 'YER',
        buyPrice: 500,
        sellPrice: 800,
        quantity: 20,
        createdAt: now,
        updatedAt: now,
      ),
    );

    final saleId = await repo.saveTx(
      Tx(
        type: OpType.revenue,
        amount: 800,
        currency: 'YER',
        docKind: 'sale',
        date: now,
        createdAt: now,
        updatedAt: now,
      ),
      items: [
        InvoiceLine(
          itemId: itemId,
          name: 'قهوة',
          unit: 'علبة',
          quantity: 1,
          unitPrice: 800,
          total: 800,
          costPrice: 500,
          costCurrency: 'YER',
        ),
      ],
      deductStock: true,
    );

    // تحديث تكلفة الصنف الحالية بعد البيع
    await db.update('items', {'buy_price': 900.0}, where: 'id = ?', whereArgs: [itemId]);

    final saleTx = (await repo.transactionById(saleId))!;
    final retId = await repo.processSalesReturn(
      originalTx: saleTx,
      refundCash: true,
      returnLines: [
        InvoiceLine(
          itemId: itemId,
          name: 'قهوة',
          unit: 'علبة',
          quantity: 1,
          unitPrice: 800,
          total: 800,
          // لم يُمرّر costPrice صراحةً → يجب أن يرث 500 من الفاتورة الأصلية وليس 900!
        ),
      ],
    );

    final retLines = await db.query(
      'transaction_items',
      where: 'tx_id = ?',
      whereArgs: [retId],
    );
    expect(retLines.length, 1);
    expect((retLines.first['cost_price'] as num).toDouble(), closeTo(500.0, 1e-6));
  });

  test('[FX-H1] & [WAC-H3.1-3] salesAnalytics converts currencies & subtracts returns; inventorySummary aligns keys', () async {
    final now = DateTime.now();
    await repo.saveCurrency(const CurrencyDef('YER', 'الريال اليمني', 'ر.ي', 0, rate: 1));
    await repo.saveCurrency(const CurrencyDef('USD', 'الدولار الأمريكي', '\$', 2, rate: 530));
    final itemId = await repo.saveItem(
      Item(
        name: 'ملح',
        unit: 'كيس',
        currency: 'YER',
        buyPrice: 100,
        sellPrice: 200,
        quantity: 10,
        createdAt: now,
        updatedAt: now,
      ),
    );

    final saleId = await repo.saveTx(
      Tx(
        type: OpType.revenue,
        amount: 10,
        currency: 'USD',
        rate: 530,
        docKind: 'sale',
        date: now,
        createdAt: now,
        updatedAt: now,
      ),
      items: [
        InvoiceLine(
          itemId: itemId,
          name: 'ملح',
          unit: 'كيس',
          quantity: 1,
          unitPrice: 10,
          total: 10,
          costPrice: 100,
          costCurrency: 'YER',
        ),
      ],
    );
    final saleTx = (await repo.transactionById(saleId))!;
    await repo.processSalesReturn(
      originalTx: saleTx,
      refundCash: true,
      returnLines: [
        InvoiceLine(
          itemId: itemId,
          name: 'ملح',
          unit: 'كيس',
          quantity: 1,
          unitPrice: 10,
          total: 10,
        ),
      ],
    );
    await repo.saveTx(
      Tx(
        type: OpType.revenue,
        amount: 1000,
        currency: 'YER',
        rate: 1,
        docKind: 'sale',
        date: now,
        createdAt: now,
        updatedAt: now,
      ),
      items: [
        InvoiceLine(
          itemId: itemId,
          name: 'ملح',
          unit: 'كيس',
          quantity: 1,
          unitPrice: 1000,
          total: 1000,
          costPrice: 100,
          costCurrency: 'YER',
        ),
      ],
    );

    final analytics = await repo.posSalesSummary(
      from: now.subtract(const Duration(hours: 1)),
      to: now.add(const Duration(hours: 1)),
    );
    final byDevice = (analytics['byDevice'] as List).cast<Map<String, Object?>>();
    expect(byDevice.length, 1);
    // صافي المبيعات = 10 USD - 10 USD + 1000 YER = 1000 YER، وعدد فواتير البيع = 2 (لا يشمل المرتجع)
    expect((byDevice.first['amount'] as num).toDouble(), closeTo(1000.0, 0.5));
    expect((byDevice.first['count'] as num).toInt(), 2);

    final inv = await repo.inventorySummary();
    expect(inv['stockCost'], closeTo(inv['cost']!, 1e-6));
    expect(inv['stockValue'], closeTo(inv['value']!, 1e-6));
    expect(inv['expectedProfit'], closeTo(inv['expected']!, 1e-6));
    expect(inv['realisedProfit'], closeTo(inv['realised']!, 1e-6));
    // الربح المحقق الفعلي = بيع 1000 بتكلفة 100 = 900 (المرتجع الكامل صفّر عملية الـ USD)
    expect(inv['realisedProfit']!, closeTo(900.0, 1.0));
  });

  test('[SHF-C1] [SHF-C2] [SHF-H1] [SHF-H3] shift expectedCash excludes credit/electronic sales and syncs Z-Report fields', () async {
    final now = DateTime.now();
    await repo.saveCurrency(const CurrencyDef('YER', 'الريال اليمني', 'ر.ي', 0, rate: 1));
    final op = await repo.activeShiftOperatorUser();
    expect(op, isNotNull);
    final shift = await ShiftService.ensureOpenShift(
      db,
      workspaceId: repo.requireWorkspaceId,
      deviceId: repo.requireDeviceId,
      user: op!,
    );

    // تحقق من مزامنة إنشاء الوردية [SHF-H1]
    final createOps = await db.query(
      'operations',
      where: "entity_type = 'work_shift' AND entity_id = ? AND op_type = 'create'",
      whereArgs: ['${shift.id}'],
    );
    expect(createOps.isNotEmpty, isTrue);

    final custId = await repo.saveAccount(
      Account(
        name: 'عميل آجل',
        kind: AccountKind.customer,
        currency: 'YER',
        createdAt: now,
        updatedAt: now,
      ),
    );

    // 1. بيع نقدي: 500
    await repo.saveTx(
      Tx(
        type: OpType.revenue,
        amount: 500,
        currency: 'YER',
        docKind: 'sale',
        shiftId: shift.id,
        createdByUserId: op.id,
        date: now,
        createdAt: now,
        updatedAt: now,
      ),
    );
    // 2. بيع إلكتروني: 300 (لا يدخل درج النقدية)
    await repo.saveTx(
      Tx(
        type: OpType.revenue,
        amount: 300,
        currency: 'YER',
        docKind: 'sale',
        notes: '[PAY_CHANNEL:bank]',
        shiftId: shift.id,
        createdByUserId: op.id,
        date: now,
        createdAt: now,
        updatedAt: now,
      ),
    );
    // 3. بيع آجل: 400 (لا يدخل درج النقدية)
    await repo.saveTx(
      Tx(
        type: OpType.debit,
        accountId: custId,
        accountKind: AccountKind.customer,
        amount: 400,
        currency: 'YER',
        docKind: 'sale',
        shiftId: shift.id,
        createdByUserId: op.id,
        date: now,
        createdAt: now,
        updatedAt: now,
      ),
    );
    // 4. مصروف نقدي: 100
    await repo.saveTx(
      Tx(
        type: OpType.expense,
        amount: 100,
        currency: 'YER',
        description: 'إيجار ومصاريف',
        shiftId: shift.id,
        createdByUserId: op.id,
        date: now,
        createdAt: now,
        updatedAt: now,
      ),
    );
    // 5. مرتجع نقدي: 50
    await repo.saveTx(
      Tx(
        type: OpType.expense,
        amount: 50,
        currency: 'YER',
        docKind: 'sale_return',
        description: 'مرتجع فاتورة',
        shiftId: shift.id,
        createdByUserId: op.id,
        date: now,
        createdAt: now,
        updatedAt: now,
      ),
    );

    final metrics = await ShiftService.computeShiftMetrics(
      db,
      shift.copyWith(openingCash: 200),
      defaultCurrency: 'YER',
    );
    expect(metrics.cashSales, closeTo(500.0, 0.01));
    expect(metrics.electronicSales, closeTo(300.0, 0.01));
    expect(metrics.creditSales, closeTo(400.0, 0.01));
    expect(metrics.expensesTotal, closeTo(100.0, 0.01));
    expect(metrics.cashReturns, closeTo(50.0, 0.01));
    // expectedCash = 200 (opening) + 500 (cash) - 100 (expense) - 50 (cashReturn) = 550
    expect(metrics.expectedCash, closeTo(550.0, 0.01));

    final result = await ShiftService.closeCurrentShiftAndNotify(
      repo,
      openingCash: 200,
      actualCash: 530, // عجز = -20
      notifyEvenIfEmpty: false,
    );
    expect(result, isNotNull);
    expect(result!.closedShift.closingCashExpected, closeTo(550.0, 0.01));
    expect(result.closedShift.closingCashActual, closeTo(530.0, 0.01));
    expect(result.closedShift.cashVariance, closeTo(-20.0, 0.01));

    // تحقق من مزامنة الحقول الأربعة داخل جدول operations [SHF-C2]
    final updateOps = await db.query(
      'operations',
      where: "entity_type = 'work_shift' AND entity_id = ? AND op_type = 'update'",
      whereArgs: ['${shift.id}'],
      orderBy: 'id DESC',
      limit: 1,
    );
    expect(updateOps.isNotEmpty, isTrue);
    final payload = jsonDecode('${updateOps.first['payload']}') as Map<String, dynamic>;
    expect((payload['opening_cash'] as num).toDouble(), closeTo(200.0, 0.01));
    expect((payload['closing_cash_expected'] as num).toDouble(), closeTo(550.0, 0.01));
    expect((payload['closing_cash_actual'] as num).toDouble(), closeTo(530.0, 0.01));
    expect((payload['cash_variance'] as num).toDouble(), closeTo(-20.0, 0.01));
  });
}
