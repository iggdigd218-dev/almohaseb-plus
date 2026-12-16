import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexora_app/core/accounting.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/data/providers.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/ui/home_shell.dart';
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
    tmp = await Directory.systemTemp.createTemp('nexora_erp_v35_test_');
    db = await databaseFactory.openDatabase(
      '${tmp.path}/test_erp_v35.db',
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

  Future<void> switchToMemberDevice({
    required String memberDeviceId,
    required UserRole role,
    bool grantSalesSummary = false,
  }) async {
    final now = DateTime.now().toIso8601String();
    final perms = Map<String, bool>.from(defaultPerms(role));
    if (grantSalesSummary) {
      perms['view_reports'] = true;
      perms['can_view_sales_summary'] = true;
    }
    final memberUserId = await repo.saveUser(
      AppUser(
        name: 'مشغل ${role.code}',
        email: '${role.code}@erp.test',
        role: role,
        permissions: perms,
        isMe: true,
        createdAt: DateTime.now(),
        updatedAt: DateTime.now(),
      ),
    );
    await repo.setCurrentUser(memberUserId);
    if (grantSalesSummary) {
      await db.update(
        'user_permissions',
        {'can_view_reports': 1},
        where: 'user_id = ?',
        whereArgs: [memberUserId],
      );
    }
    await db.insert(
      'devices',
      {
        'id': memberDeviceId,
        'workspace_id': repo.requireWorkspaceId,
        'name': 'جهاز عضو اختباري',
        'platform': 'android',
        'is_paired': 1,
        'is_owner': 0,
        'user_id': memberUserId,
        'revoked_at': '',
        'expelled_at': '',
        'created_at': now,
        'updated_at': now,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    repo.updateCachedDeviceId(memberDeviceId);
    await db.insert(
      'sync_meta',
      {'key': 'workspaceMode', 'value': 'member'},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await repo.setSetting('workspaceMode', 'member');
  }

  group('Phase 0: عزل إجمالي الوارد والمبيعات حسب الجهاز (Device-Scoped Totals)', () {
    test('العضو يرى جميع العمليات في القائمة بينما تقتصر الإجماليات على عمليات جهازه فقط', () async {
      final now = DateTime.now();
      final accId = await repo.saveAccount(
        Account(
          name: 'عميل مبيعات اختبار',
          kind: AccountKind.customer,
          createdAt: now,
          updatedAt: now,
        ),
      );
      final mgrDevId = repo.requireDeviceId;

      // عملية مسجلة من جهاز المدير
      await repo.saveTx(
        Tx(
          accountId: accId,
          accountKind: AccountKind.customer,
          type: OpType.revenue,
          amount: 5000,
          currency: 'YER',
          description: 'فاتورة مبيعات المدير',
          deviceId: mgrDevId,
          date: now,
          createdAt: now,
          updatedAt: now,
        ),
      );

      // التحويل إلى جهاز عضو (كاشير)
      const memberDevId = 'DEV-MEMBER-CASHIER-1';
      await switchToMemberDevice(
        memberDeviceId: memberDevId,
        role: UserRole.cashier,
        grantSalesSummary: true,
      );

      // عمليات مسجلة من جهاز العضو
      await repo.saveTx(
        Tx(
          accountId: accId,
          accountKind: AccountKind.customer,
          type: OpType.revenue,
          amount: 1200,
          currency: 'YER',
          description: 'فاتورة مبيعات الكاشير',
          deviceId: memberDevId,
          date: now,
          createdAt: now,
          updatedAt: now,
        ),
      );
      await repo.saveTx(
        Tx(
          accountId: accId,
          accountKind: AccountKind.customer,
          type: OpType.expense,
          amount: 300,
          currency: 'YER',
          description: 'مصروف ضيافة الكاشير',
          deviceId: memberDevId,
          date: now,
          createdAt: now,
          updatedAt: now,
        ),
      );

      final container = ProviderContainer(
        overrides: [repoProvider.overrideWithValue(repo)],
      );
      addTearDown(container.dispose);

      final scope = await container.read(totalsScopeContextProvider.future);
      expect(scope.isManagerScope, isFalse);
      expect(scope.deviceId, memberDevId);

      final page = await container.read(txPageProvider.future);
      // القائمة الكاملة تعرض جميع العمليات (3) لكل الأعضاء دون إخفاء
      expect(page.items.length, 3);
      expect(page.isDeviceScopedTotals, isTrue);
      // الإجماليات تعكس فقط ما نفّذه جهاز العضو (1200 وارد و 300 صادر)
      expect(page.inflowByCurrency['YER'], closeTo(1200.0, 0.001));
      expect(page.outflowByCurrency['YER'], closeTo(300.0, 0.001));
      expect(page.salesByCurrency['YER'], closeTo(1200.0, 0.001));

      final sum = await container.read(summaryProvider.future);
      expect(sum.inflow, closeTo(1200.0, 0.001));
      expect(sum.outflow, closeTo(300.0, 0.001));
      expect(sum.totalSales, closeTo(1200.0, 0.001));

      final posSum = await repo.posSalesSummary();
      expect(posSum['allowed'], isTrue);
      expect(posSum['isOwner'], isFalse);
      expect((posSum['netByCurrency'] as Map)['YER'], closeTo(1200.0, 0.001));
    });

    test('المدير في الوضع المستقل/المالك يرى الإجمالي الكامل للمنشأة', () async {
      final now = DateTime.now();
      final accId = await repo.saveAccount(
        Account(
          name: 'عميل جملة',
          kind: AccountKind.customer,
          createdAt: now,
          updatedAt: now,
        ),
      );
      await repo.saveTx(
        Tx(
          accountId: accId,
          accountKind: AccountKind.customer,
          type: OpType.revenue,
          amount: 4000,
          currency: 'YER',
          description: 'فاتورة مبيعات فرع 1',
          deviceId: 'DEV-OTHER-1',
          date: now,
          createdAt: now,
          updatedAt: now,
        ),
      );
      await repo.saveTx(
        Tx(
          accountId: accId,
          accountKind: AccountKind.customer,
          type: OpType.revenue,
          amount: 2500,
          currency: 'YER',
          description: 'فاتورة مبيعات المركز',
          deviceId: repo.requireDeviceId,
          date: now,
          createdAt: now,
          updatedAt: now,
        ),
      );

      final container = ProviderContainer(
        overrides: [repoProvider.overrideWithValue(repo)],
      );
      addTearDown(container.dispose);

      final page = await container.read(txPageProvider.future);
      expect(page.isDeviceScopedTotals, isFalse);
      expect(page.items.length, 2);
      expect(page.inflowByCurrency['YER'], closeTo(6500.0, 0.001));
    });
  });

  group('Phase 1: الصناديق والخزائن والمصروفات التشغيلية', () {
    test('بذر الصندوق الرئيسي وبنود المصروفات وعزل الصندوق الرئيسي عن العضو', () async {
      final mgrBoxes = await repo.cashboxes(respectScope: true);
      expect(mgrBoxes.any((c) => c.isMain), isTrue);
      final mainBox = mgrBoxes.firstWhere((c) => c.isMain);

      final cats = await repo.expenseCategories();
      expect(cats.length, greaterThanOrEqualTo(5));
      expect(cats.any((c) => c.name.contains('رواتب')), isTrue);

      // إضافة صندوق كاشير مخصص للعضو
      final now = DateTime.now();
      const memberDevId = 'DEV-CB-MEMBER';
      final memberBoxId = await repo.saveCashbox(
        Cashbox(
          name: 'درج الكاشير',
          kind: CashboxKind.drawer,
          currency: 'YER',
          deviceId: memberDevId,
          createdAt: now,
          updatedAt: now,
        ),
      );
      expect(memberBoxId, isPositive);

      // التحويل إلى وضع العضو: يجب إخفاء الصندوق الرئيسي وحظر كشفه
      await switchToMemberDevice(
        memberDeviceId: memberDevId,
        role: UserRole.accountant,
      );
      final memberBoxes = await repo.cashboxes(respectScope: true);
      expect(memberBoxes.any((c) => c.isMain), isFalse);
      expect(memberBoxes.any((c) => c.id == memberBoxId), isTrue);
      await expectLater(
        repo.cashboxMoves(mainBox.id!),
        throwsA(isA<StateError>()),
      );
    });

    test('حركات الصندوق التلقائية من العمليات والسندات والتحويل بين الصناديق وتقارير المصروفات', () async {
      final now = DateTime.now();
      final boxes = await repo.cashboxes(respectScope: false);
      final mainBox = boxes.firstWhere((c) => c.isMain);

      final accId = await repo.saveAccount(
        Account(
          name: 'عميل صندوق',
          kind: AccountKind.customer,
          createdAt: now,
          updatedAt: now,
        ),
      );
      final cats = await repo.expenseCategories();
      final salaryCat = cats.firstWhere((c) => c.name.contains('رواتب'));

      // 1) إيراد نقدي يُنشئ حركة إيداع بالصندوق وحذفه يُلغيها
      final revTxId = await repo.saveTx(
        Tx(
          accountId: accId,
          accountKind: AccountKind.customer,
          type: OpType.revenue,
          amount: 10000,
          currency: 'YER',
          cashboxId: mainBox.id,
          description: 'تحصيل نقدي',
          date: now,
          createdAt: now,
          updatedAt: now,
        ),
      );
      var refreshed = (await repo.cashboxes(respectScope: false))
          .firstWhere((c) => c.id == mainBox.id);
      expect(refreshed.currentBalance, closeTo(10000.0, 0.001));

      // 2) مصروف تشغيلي مرتبط ببند مصروف
      await repo.saveTx(
        Tx(
          type: OpType.expense,
          amount: 2500,
          currency: 'YER',
          cashboxId: mainBox.id,
          expenseCategoryId: salaryCat.id,
          category: salaryCat.name,
          description: 'مصروف تشغيلي اختباري',
          date: now,
          createdAt: now,
          updatedAt: now,
        ),
      );
      refreshed = (await repo.cashboxes(respectScope: false))
          .firstWhere((c) => c.id == mainBox.id);
      expect(refreshed.currentBalance, closeTo(7500.0, 0.001));

      final breakdown = await repo.expenseBreakdown();
      expect(
        breakdown.any((b) => b.category?.id == salaryCat.id && b.total >= 2500),
        isTrue,
      );

      // 3) سند صرف معتمد يخصم من الصندوق، وإلغاؤه يعيد الرصيد
      final vId = await repo.saveVoucher(
        Voucher(
          number: 'PV-001',
          kind: VoucherKind.payment,
          accountId: accId,
          amount: 1500,
          currency: 'YER',
          cashboxId: mainBox.id,
          statement: 'سند صرف نقدي',
          status: 'approved',
          date: now,
          createdAt: now,
          updatedAt: now,
        ),
      );
      refreshed = (await repo.cashboxes(respectScope: false))
          .firstWhere((c) => c.id == mainBox.id);
      expect(refreshed.currentBalance, closeTo(6000.0, 0.001));

      final savedV = (await db.query('vouchers', where: 'id = ?', whereArgs: [vId])).first;
      await repo.saveVoucher(Voucher.fromMap(savedV).copyWith(status: 'cancelled'));
      refreshed = (await repo.cashboxes(respectScope: false))
          .firstWhere((c) => c.id == mainBox.id);
      expect(refreshed.currentBalance, closeTo(7500.0, 0.001));

      // 4) حذف عملية الإيراد يلغي أثرها على الصندوق
      await repo.deleteTx(revTxId);
      refreshed = (await repo.cashboxes(respectScope: false))
          .firstWhere((c) => c.id == mainBox.id);
      expect(refreshed.currentBalance, closeTo(-2500.0, 0.001));

      // 5) تحويل مالي بين صندوقين بعملتين مختلفتين
      final usdBoxId = await repo.saveCashbox(
        Cashbox(
          name: 'بنك الدولار',
          kind: CashboxKind.bank,
          currency: 'USD',
          openingBalance: 100,
          createdAt: now,
          updatedAt: now,
        ),
      );
      await repo.transferBetweenCashboxes(
        fromCashboxId: usdBoxId,
        toCashboxId: mainBox.id!,
        amount: 10,
        rate: 530,
        notes: 'مصارفة دولار للخزينة',
      );
      final allAfter = await repo.cashboxes(respectScope: false);
      final usdAfter = allAfter.firstWhere((c) => c.id == usdBoxId);
      final mainAfter = allAfter.firstWhere((c) => c.id == mainBox.id);
      expect(usdAfter.currentBalance, closeTo(90.0, 0.001));
      expect(mainAfter.currentBalance, closeTo(-2500.0 + 5300.0, 0.001));
    });
  });

  group('Phase 2: تعدد المخازن والتحويلات المخزنية', () {
    test('تحويل مخزني بين مخزنين وخصم واسترجاع فواتير المبيعات من مخزن محدد', () async {
      final now = DateTime.now();
      final itemId = await repo.saveItem(
        Item(
          name: 'شاحن أصلي 65W',
          sku: 'CHG-65W',
          unit: 'حبة',
          buyPrice: 3000,
          sellPrice: 4500,
          quantity: 10,
          createdAt: now,
          updatedAt: now,
        ),
      );
      final mainWhId = (await repo.defaultWarehouseId())!;
      final branchWhId = await repo.saveWarehouse(
        Warehouse(
          name: 'مخزن الفرع',
          code: 'WH-02',
          createdAt: now,
          updatedAt: now,
        ),
      );

      // تحويل 4 حبات من المخزن الرئيسي إلى مخزن الفرع
      final trId = await repo.createWarehouseTransfer(
        fromWarehouseId: mainWhId,
        toWarehouseId: branchWhId,
        items: [
          WarehouseTransferItem(
            itemId: itemId,
            itemName: 'شاحن أصلي 65W',
            qty: 4,
          ),
        ],
        notes: 'تغذية الفرع',
      );
      expect(trId, isPositive);

      var bd = await repo.itemWarehouseBreakdown(itemId);
      expect(
        bd.firstWhere((e) => e.warehouse.id == mainWhId).quantity,
        closeTo(6.0, 0.001),
      );
      expect(
        bd.firstWhere((e) => e.warehouse.id == branchWhId).quantity,
        closeTo(4.0, 0.001),
      );
      var itemRows = await db.query('items', where: 'id = ?', whereArgs: [itemId]);
      expect((itemRows.first['quantity'] as num).toDouble(), closeTo(10.0, 0.001));

      // بيع 2 من مخزن الفرع -> ينقص الفرع إلى 2 والإجمالي إلى 8
      final custId = await repo.saveAccount(
        Account(
          name: 'عميل فرع',
          kind: AccountKind.customer,
          createdAt: now,
          updatedAt: now,
        ),
      );
      final saleTxId = await repo.saveTx(
        Tx(
          accountId: custId,
          accountKind: AccountKind.customer,
          type: OpType.revenue,
          amount: 9000,
          currency: 'YER',
          warehouseId: branchWhId,
          description: 'فاتورة مبيعات الفرع',
          date: now,
          createdAt: now,
          updatedAt: now,
        ),
        items: [
          InvoiceLine(
            itemId: itemId,
            name: 'شاحن أصلي 65W',
            quantity: 2,
            unitPrice: 4500,
            costPrice: 3000,
          ),
        ],
      );
      bd = await repo.itemWarehouseBreakdown(itemId);
      expect(
        bd.firstWhere((e) => e.warehouse.id == branchWhId).quantity,
        closeTo(2.0, 0.001),
      );
      itemRows = await db.query('items', where: 'id = ?', whereArgs: [itemId]);
      expect((itemRows.first['quantity'] as num).toDouble(), closeTo(8.0, 0.001));

      // حذف الفاتورة يسترجع الـ 2 إلى مخزن الفرع (4) والإجمالي (10)
      await repo.deleteTx(saleTxId);
      bd = await repo.itemWarehouseBreakdown(itemId);
      expect(
        bd.firstWhere((e) => e.warehouse.id == branchWhId).quantity,
        closeTo(4.0, 0.001),
      );
      itemRows = await db.query('items', where: 'id = ?', whereArgs: [itemId]);
      expect((itemRows.first['quantity'] as num).toDouble(), closeTo(10.0, 0.001));

      // محاولة تحويل أكثر من المتاح ترفضها القاعدة عندما لا يُسمح بالبيع بالسالب
      await repo.setSetting('inv.allowNegative', '0');
      await expectLater(
        repo.createWarehouseTransfer(
          fromWarehouseId: branchWhId,
          toWarehouseId: mainWhId,
          items: [
            WarehouseTransferItem(
              itemId: itemId,
              itemName: 'شاحن أصلي 65W',
              qty: 9,
            ),
          ],
        ),
        throwsA(isA<StateError>()),
      );
    });
  });

  group('Phase 3: الموظفون والرواتب والسلف + تكامل الصلاحيات والقوائم', () {
    test('صرف سلفة ثم صرف راتب شهري مع مكافأة وخصم واستقطاع السلفة مرتبطاً بالصندوق', () async {
      final now = DateTime.now();
      final mainBox = (await repo.cashboxes(respectScope: false))
          .firstWhere((c) => c.isMain);

      // إيداع افتتاحي بالخزينة لتغطية الصرف
      await repo.addManualCashboxMove(
        cashboxId: mainBox.id!,
        direction: 'in',
        amount: 300000,
        description: 'رأس مال تشغيلي',
      );

      final empId = await repo.saveEmployee(
        Employee(
          name: 'محمد صالح المحاسبي',
          phone: '777000111',
          jobTitle: 'أمين مخزن',
          department: 'المستودعات',
          baseSalary: 150000,
          currency: 'YER',
          createdAt: now,
          updatedAt: now,
        ),
      );
      expect(empId, isPositive);

      // سلفة مالية 30,000
      await repo.addEmployeeLedgerEntry(
        employeeId: empId,
        kind: EmployeeLedgerKind.advance,
        amount: 30000,
        currency: 'YER',
        cashboxId: mainBox.id,
        notes: 'سلفة طارئة',
      );
      var emp = (await repo.employees()).firstWhere((e) => e.id == empId);
      expect(emp.outstandingAdvances, closeTo(30000.0, 0.001));

      // صرف راتب شهر 2026-12: أساسي 150,000 + مكافأة 20,000 - خصم 5,000 - سلفة 30,000 = 135,000
      final res = await repo.payEmployeeSalary(
        employeeId: empId,
        periodMonth: '2026-12',
        bonus: 20000,
        deduction: 5000,
        advanceDeduction: 30000,
        cashboxId: mainBox.id,
        notes: 'راتب ديسمبر',
      );
      expect(res.netPaid, closeTo(135000.0, 0.001));

      emp = (await repo.employees()).firstWhere((e) => e.id == empId);
      expect(emp.outstandingAdvances, closeTo(0.0, 0.001));

      final ledger = await repo.employeeLedger(empId);
      // 1 advance + (salary, bonus, deduction, repayment) = 5 entries
      expect(ledger.length, 5);

      // رصيد الصندوق بعد 300,000 - 30,000 (سلفة) - 135,000 (صافي الراتب) = 135,000
      final cbAfter = (await repo.cashboxes(respectScope: false))
          .firstWhere((c) => c.id == mainBox.id);
      expect(cbAfter.currentBalance, closeTo(135000.0, 0.001));
    });

    test('الشاشات الثلاث محجوبة عن الكاشير وقالب المطاعم البسيط ومتاحة للمدير', () {
      final admin = AppUser(
        id: 1,
        name: 'المدير',
        role: UserRole.admin,
        permissions: defaultPerms(UserRole.admin),
        createdAt: DateTime.now(),
        updatedAt: DateTime.now(),
      );
      final cashier = AppUser(
        id: 2,
        name: 'كاشير',
        role: UserRole.cashier,
        permissions: defaultPerms(UserRole.cashier),
        createdAt: DateTime.now(),
        updatedAt: DateTime.now(),
      );

      final adminScreens = DrawerItems.of(
        user: admin,
        isOwner: true,
        workspaceMode: 'standalone',
      );
      expect(adminScreens.contains(AppScreen.cashboxes), isTrue);
      expect(adminScreens.contains(AppScreen.warehouses), isTrue);
      expect(adminScreens.contains(AppScreen.employees), isTrue);

      final cashierScreens = DrawerItems.of(
        user: cashier,
        isOwner: false,
        workspaceMode: 'member',
      );
      expect(cashierScreens.contains(AppScreen.cashboxes), isFalse);
      expect(cashierScreens.contains(AppScreen.warehouses), isFalse);
      expect(cashierScreens.contains(AppScreen.employees), isFalse);

      final restScreens = DrawerItems.of(
        user: admin,
        isOwner: true,
        workspaceMode: 'standalone',
        isRestaurant: true,
        accountingMode: false,
      );
      expect(restScreens.contains(AppScreen.cashboxes), isFalse);
      expect(restScreens.contains(AppScreen.warehouses), isFalse);
      expect(restScreens.contains(AppScreen.employees), isFalse);
    });
  });
}
