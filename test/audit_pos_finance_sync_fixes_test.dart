import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexora_app/core/accounting.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/data/daily_harvest_service.dart';
import 'package:nexora_app/data/pos_cart.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/shift_service.dart';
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
    tmp = await Directory.systemTemp.createTemp('nexora_audit_pos_fin_');
    db = await databaseFactory.openDatabase(
      '${tmp.path}/audit_pos_fin.db',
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

  group('Axis 1 (POS & المخزون)', () {
    test(
      '[POS-C1] المزامنة البعيدة لـ stockMove تخصم وتعيد رصيد المخزن الفعلي دون مسح توزيع المخازن الأخرى',
      () async {
        final now = DateTime.now();
        final mainWhId = (await repo.defaultWarehouseId())!;
        final branchWhId = await repo.saveWarehouse(
          Warehouse(name: 'مخزن الفرع', createdAt: now, updatedAt: now),
        );
        final itemId = await repo.saveItem(
          Item(
            name: 'صنف متعدد المخازن',
            quantity: 0,
            buyPrice: 100,
            sellPrice: 150,
            createdAt: now,
            updatedAt: now,
          ),
        );

        await repo.addStockMove(
          StockMove(
            itemId: itemId,
            kind: StockKind.purchase,
            quantity: 10,
            unitPrice: 100,
            warehouseId: mainWhId,
            date: now,
            createdAt: now,
          ),
        );
        await repo.addStockMove(
          StockMove(
            itemId: itemId,
            kind: StockKind.purchase,
            quantity: 6,
            unitPrice: 100,
            warehouseId: branchWhId,
            date: now,
            createdAt: now,
          ),
        );

        var stocks = await repo.warehouseStocks(itemId: itemId);
        expect(
          stocks.firstWhere((s) => s.warehouseId == mainWhId).quantity,
          closeTo(10.0, 1e-6),
        );
        expect(
          stocks.firstWhere((s) => s.warehouseId == branchWhId).quantity,
          closeTo(6.0, 1e-6),
        );

        final resolver = ConflictResolver();
        final remoteMoveId = 995501;
        final t1 = now.add(const Duration(seconds: 10)).toIso8601String();
        await db.transaction((txn) async {
          await repo.applyRemoteOperation(
            txn,
            SyncOperation(
              id: 'op-remote-sm-branch-sale',
              deviceId: 'peer_pos_1',
              workspaceId: repo.requireWorkspaceId,
              userId: null,
              entityType: EntityKind.stockMove,
              entityId: '$remoteMoveId',
              opType: OpKind.create,
              version: 1,
              parentOpId: '',
              payload: {
                'id': remoteMoveId,
                'workspace_id': repo.requireWorkspaceId,
                'item_id': itemId,
                'kind': StockKind.sale.code,
                'quantity': 4.0,
                'unit_price': 150.0,
                'warehouse_id': branchWhId,
                'date': t1,
                'created_at': t1,
                'updated_at': t1,
                'deleted_at': '',
              },
              deviceTime: t1,
              timestamp: t1,
            ),
            resolver,
          );
        });

        stocks = await repo.warehouseStocks(itemId: itemId);
        expect(
          stocks.firstWhere((s) => s.warehouseId == mainWhId).quantity,
          closeTo(10.0, 1e-6),
        );
        expect(
          stocks.firstWhere((s) => s.warehouseId == branchWhId).quantity,
          closeTo(2.0, 1e-6),
        );
        final itemRow = (await db.query(
          'items',
          where: 'id = ?',
          whereArgs: [itemId],
          limit: 1,
        ))
            .first;
        expect((itemRow['quantity'] as num).toDouble(), closeTo(12.0, 1e-6));

        final t2 = now.add(const Duration(seconds: 20)).toIso8601String();
        await db.transaction((txn) async {
          await repo.applyRemoteOperation(
            txn,
            SyncOperation(
              id: 'op-remote-sm-branch-del',
              deviceId: 'peer_pos_1',
              workspaceId: repo.requireWorkspaceId,
              userId: null,
              entityType: EntityKind.stockMove,
              entityId: '$remoteMoveId',
              opType: OpKind.delete_,
              version: 2,
              parentOpId: '',
              payload: {'id': remoteMoveId},
              deviceTime: t2,
              timestamp: t2,
            ),
            resolver,
          );
        });

        stocks = await repo.warehouseStocks(itemId: itemId);
        expect(
          stocks.firstWhere((s) => s.warehouseId == branchWhId).quantity,
          closeTo(6.0, 1e-6),
        );
        expect(
          stocks.firstWhere((s) => s.warehouseId == mainWhId).quantity,
          closeTo(10.0, 1e-6),
        );
      },
    );

    test(
      '[POS-C2] & [POS-C3] & [POS-H2] & [POS-H3] PosDraftNotifier يدعم رصيد المخزن، تقريب العملة، مزامنة المعلقات وتصفير المنشأة',
      () async {
        final now = DateTime.now();
        final item1 = Item(
          id: 101,
          name: 'شاي',
          unit: 'حبة',
          sellPrice: 123.456,
          buyPrice: 90,
          quantity: 50,
          units: const [
            ItemUnit(name: 'كرتون', conversionFactor: 10, sellPrice: 1200),
          ],
          createdAt: now,
          updatedAt: now,
        );
        final item2 = Item(
          id: 102,
          name: 'قهوة قديمة',
          unit: 'حبة',
          sellPrice: 500,
          buyPrice: 300,
          quantity: 5,
          createdAt: now,
          updatedAt: now,
        );

        final notifier = PosDraftNotifier();

        // [POS-C2]: تمرير availableQuantity لمخزن فيه 2 فقط مع إجمالي 50 يمنع الإضافة فوق 2
        expect(
          notifier.addItem(
            item1,
            allowNegative: false,
            quantity: 2,
            availableQuantity: 2,
          ),
          isTrue,
        );
        expect(
          notifier.addItem(
            item1,
            allowNegative: false,
            quantity: 1,
            availableQuantity: 2,
          ),
          isFalse,
        );

        // [POS-C3]: التقريب بمنازل العملة (0 للريال اليمني vs 3 للدينار الكويتي)
        notifier.setCurrencyDecimals(0);
        notifier.setDiscount('12.7');
        expect(notifier.state.subtotal, closeTo(247.0, 1e-6));
        expect(notifier.state.discountValue, closeTo(13.0, 1e-6));
        expect(notifier.state.netTotal, closeTo(234.0, 1e-6));

        notifier.setCurrencyDecimals(3);
        notifier.setDiscount('0.1234');
        expect(notifier.state.subtotal, closeTo(246.912, 1e-6));
        expect(notifier.state.discountValue, closeTo(0.123, 1e-6));

        // [POS-H3]: عند تعليق فاتورة ثم استئنافها بعد تعديل السعر أو أرشفة صنف
        expect(
          notifier.addItem(item2, allowNegative: true, quantity: 1),
          isTrue,
        );
        notifier.holdCurrentDraft(label: 'عميل تجربة');
        expect(notifier.state.isEmpty, isTrue);
        expect(notifier.heldDrafts.length, 1);

        notifier.resumeDraft(0);
        final diff = notifier.syncItemsMetadata([
          item1.copyWith(sellPrice: 200.0),
          item2.copyWith(archived: true),
        ]);
        expect(diff.removedNames, contains('قهوة قديمة'));
        expect(diff.priceChangedNames, contains('شاي'));
        expect(notifier.state.cart[101]?.unitPrice, closeTo(200.0, 1e-6));
        expect(notifier.state.cart.containsKey(102), isFalse);

        // [POS-H2]: resetForWorkspaceChange يصفر السلة والمعلقات
        notifier.holdCurrentDraft(label: 'معلقة');
        await notifier.resetForWorkspaceChange();
        expect(notifier.state.isEmpty, isTrue);
        expect(notifier.heldDrafts, isEmpty);
      },
    );
  });

  group('Axis 2 (المالية والصناديق والعملات والورديات)', () {
    test(
      '[FIN-C2] تحويل مبلغ سند بعملة أجنبية إلى صندوق بعملة أخرى يستخدم نسبة أسعار الأساس (baseRate) وليس الضرب المباشر',
      () async {
        final now = DateTime.now();
        await repo.saveCurrency(
          const CurrencyDef('YER', 'الريال اليمني', 'ر.ي', 0, 1),
          rate: 1,
        );
        await repo.saveCurrency(
          const CurrencyDef('SAR', 'الريال السعودي', 'ر.س', 2, 140),
          rate: 140,
        );
        await repo.saveCurrency(
          const CurrencyDef('USD', 'الدولار الأمريكي', '\$', 2, 530),
          rate: 530,
        );

        final sarCb = await repo.saveCashbox(
          Cashbox(
            name: 'صندوق سعودي',
            kind: CashboxKind.drawer,
            currency: 'SAR',
            openingBalance: 0,
            createdAt: now,
            updatedAt: now,
          ),
        );
        final custId = await repo.saveAccount(
          Account(
            name: 'عميل دولاري',
            kind: AccountKind.customer,
            createdAt: now,
            updatedAt: now,
          ),
        );

        // سند قبض معتمد بمبلغ 100 USD في صندوق SAR -> 100 * 530 / 140 = 378.57 SAR
        final voucherId = await repo.saveVoucher(
          Voucher(
            number: 'RV-FX-01',
            kind: VoucherKind.receipt,
            accountId: custId,
            amount: 100,
            currency: 'USD',
            statement: 'قبض دولار لصندوق سعودي',
            status: 'approved',
            cashboxId: sarCb,
            date: now,
            createdAt: now,
            updatedAt: now,
          ),
        );
        expect(voucherId, greaterThan(0));

        final mvRows = await db.query(
          'cashbox_moves',
          where: 'cashbox_id = ? AND ref_kind = ?',
          whereArgs: [sarCb, 'tx'],
        );
        expect(mvRows.length, 1);
        expect((mvRows.first['amount'] as num).toDouble(), closeTo(378.57, 0.02));

        final txRows = await db.query(
          'transactions',
          where: 'id = ?',
          whereArgs: [mvRows.first['tx_id']],
          limit: 1,
        );
        expect((txRows.first['rate'] as num).toDouble(), closeTo(530.0, 1e-6));
      },
    );

    test(
      '[FIN-M1] transferBetweenCashboxes يدعم سعر الصرف المباشر 1:1 مع forceDirectRate = true',
      () async {
        final now = DateTime.now();
        await repo.saveCurrency(
          const CurrencyDef('YER', 'الريال اليمني', 'ر.ي', 0, 1),
          rate: 1,
        );
        await repo.saveCurrency(
          const CurrencyDef('USD', 'الدولار الأمريكي', '\$', 2, 530),
          rate: 530,
        );

        final yerCb = await repo.saveCashbox(
          Cashbox(
            name: 'صندوق يمني',
            kind: CashboxKind.main,
            currency: 'YER',
            openingBalance: 1000,
            createdAt: now,
            updatedAt: now,
          ),
        );
        final usdCb = await repo.saveCashbox(
          Cashbox(
            name: 'صندوق دولار',
            kind: CashboxKind.main,
            currency: 'USD',
            openingBalance: 0,
            createdAt: now,
            updatedAt: now,
          ),
        );

        await repo.transferBetweenCashboxes(
          fromCashboxId: yerCb,
          toCashboxId: usdCb,
          amount: 250,
          rate: 1.0,
          forceDirectRate: true,
          notes: 'تحويل تعادل يدوي',
          date: now,
        );

        final inMoves = await db.query(
          'cashbox_moves',
          where: 'cashbox_id = ? AND direction = ?',
          whereArgs: [usdCb, 'in'],
        );
        expect(inMoves.length, 1);
        expect((inMoves.first['amount'] as num).toDouble(), closeTo(250.0, 1e-6));
      },
    );

    test(
      '[FIN-C1] & [FIN-H3] Z-Report يحسب ترحيل الدرج للخزينة والحركات اليدوية، و checkScheduledShiftEnd يثبّت موعد اليوم',
      () async {
        final now = DateTime.now();
        final wsId = repo.requireWorkspaceId;
        await repo.saveCurrency(
          const CurrencyDef('YER', 'الريال اليمني', 'ر.ي', 0, 1),
          rate: 1,
        );
        final mainVault = (await repo.cashboxes(respectScope: false))
            .firstWhere((c) => c.isMain);
        final drawerId = await repo.saveCashbox(
          Cashbox(
            name: 'درج الكاشير 1',
            kind: CashboxKind.drawer,
            currency: 'YER',
            openingBalance: 0,
            createdAt: now,
            updatedAt: now,
          ),
        );

        final cashierId = await repo.saveUser(
          AppUser(
            name: 'أمين صندوق 1',
            role: UserRole.cashier,
            permissions: const {'add_tx': true, 'edit_tx': true},
            shiftNotify: true,
            shiftEndTime: '23:59',
            createdAt: now,
            updatedAt: now,
          ),
        );
        final cashier = (await repo.userById(cashierId))!;
        await repo.setCurrentUser(cashierId);

        final shift = await ShiftService.ensureOpenShift(
          db,
          workspaceId: wsId,
          deviceId: repo.deviceId ?? '',
          user: cashier,
          cashboxId: drawerId,
          openingCash: 1000,
        );

        // حركة تغذية يدوية للدرج (+500) ثم توريد من الدرج للخزينة الرئيسية (-400)
        await repo.addManualCashboxMove(
          cashboxId: drawerId,
          direction: 'in',
          amount: 500,
          description: 'تغذية درج',
          date: now,
        );
        await repo.transferBetweenCashboxes(
          fromCashboxId: drawerId,
          toCashboxId: mainVault.id!,
          amount: 400,
          notes: 'توريد للخزينة الرئيسية',
          date: now.add(const Duration(seconds: 1)),
        );

        // حتى مع cashboxId == null على مستوى الوردية، توريد الدرج->الخزينة الرئيسية يُخصم من المتوقع للوردية
        final metricsAllBoxes = await ShiftService.computeShiftMetrics(
          db,
          shift,
          until: now.add(const Duration(minutes: 1)),
        );
        expect(metricsAllBoxes.transfersIn, closeTo(500.0, 1e-6));
        expect(metricsAllBoxes.transfersOut, closeTo(400.0, 1e-6));
        expect(metricsAllBoxes.expectedCash, closeTo(1100.0, 1e-6));

        // [FIN-H3] وردية فُتحت أمس والوقت اليوم قبل 23:59 -> لا تطلق إنذاراً مبكراً
        final yesterdayOpen = now.subtract(const Duration(days: 1));
        await db.update(
          'work_shifts',
          {'opened_at': yesterdayOpen.toIso8601String()},
          where: 'id = ?',
          whereArgs: [shift.id],
        );
        await DailyHarvestService.saveConfig(
          repo,
          dailyEnabled: false,
          dailyTime: '00:00',
          shiftEnabled: true,
          shiftDefaultEnd: '23:59',
        );
        final shouldNotifyBeforeEnd =
            await ShiftService.checkScheduledShiftEnd(repo);
        if (now.hour < 23 || (now.hour == 23 && now.minute < 59)) {
          expect(shouldNotifyBeforeEnd, isFalse);
        }
      },
    );

    test(
      '[FIN-C3] منع إعادة فتح وردية مغلقة عن بُعد وتوليد تنبيه عجز صندوق عند مزامنة حركة سحب سالبة',
      () async {
        final now = DateTime.now();
        final wsId = repo.requireWorkspaceId;
        await db.insert('work_shifts', {
          'id': 880901,
          'workspace_id': wsId,
          'device_id': 'peer_cashier',
          'user_id': null,
          'user_name': 'كاشير 1',
          'opened_at': now.subtract(const Duration(hours: 4)).toIso8601String(),
          'closed_at': now.toIso8601String(),
          'planned_end_at': '',
          'status': 'closed',
          'sales_total': 1000,
          'returns_total': 0,
          'net_sales': 1000,
          'invoice_count': 3,
          'handover_to_user_id': null,
          'handover_to_user_name': '',
          'cashbox_id': null,
          'opening_cash': 0,
          'closing_cash_expected': 1000,
          'closing_cash_actual': 1000,
          'cash_variance': 0,
          'notes': '',
          'notified_at': '',
          'updated_at': now.toIso8601String(),
          'deleted_at': '',
        });

        final resolver = ConflictResolver();
        final laterIso = now.add(const Duration(minutes: 1)).toIso8601String();
        await db.transaction((txn) async {
          await repo.applyRemoteOperation(
            txn,
            SyncOperation(
              id: 'op-reopen-shift-attempt',
              deviceId: 'peer_cashier',
              workspaceId: wsId,
              userId: null,
              entityType: EntityKind.workShift,
              entityId: '880901',
              opType: OpKind.update,
              version: 2,
              parentOpId: '',
              payload: {
                'id': 880901,
                'workspace_id': wsId,
                'device_id': 'peer_cashier',
                'user_name': 'كاشير 1',
                'status': 'open',
                'opened_at':
                    now.subtract(const Duration(hours: 4)).toIso8601String(),
                'updated_at': laterIso,
                'deleted_at': '',
              },
              deviceTime: laterIso,
              timestamp: laterIso,
            ),
            resolver,
          );
        });

        final shiftRow = (await db.query(
          'work_shifts',
          where: 'id = ?',
          whereArgs: [880901],
          limit: 1,
        ))
            .first;
        expect(shiftRow['status'], 'closed');

        // إشعار عجز الصندوق عن بعد عند تعطيل السالب في الصناديق
        await repo.setSetting('allowNegativeCashbox', '0');
        final cbId = await repo.saveCashbox(
          Cashbox(
            name: 'درج مراقب',
            kind: CashboxKind.drawer,
            currency: 'YER',
            openingBalance: 100,
            createdAt: now,
            updatedAt: now,
          ),
        );
        await db.transaction((txn) async {
          await repo.applyRemoteOperation(
            txn,
            SyncOperation(
              id: 'op-remote-cb-deficit',
              deviceId: 'peer_cashier',
              workspaceId: wsId,
              userId: null,
              entityType: EntityKind.cashboxMove,
              entityId: '991102',
              opType: OpKind.create,
              version: 1,
              parentOpId: '',
              payload: {
                'id': 991102,
                'workspace_id': wsId,
                'cashbox_id': cbId,
                'direction': 'out',
                'amount': 250.0,
                'currency': 'YER',
                'ref_kind': 'manual',
                'description': 'سحب متزامن أوفلاين',
                'date': laterIso,
                'created_at': laterIso,
                'updated_at': laterIso,
                'deleted_at': '',
              },
              deviceTime: laterIso,
              timestamp: laterIso,
            ),
            resolver,
          );
        });

        final alerts = await db.query(
          'notifications',
          where: "kind = 'cashbox_conflict'",
        );
        expect(alerts, isNotEmpty);
      },
    );

    test(
      '[FIN-H1] switchDefaultCurrency تطبّع أسعار الصرف وتجعل العملة الافتراضية أول القائمة',
      () async {
        await repo.saveCurrency(
          const CurrencyDef('YER', 'الريال اليمني', 'ر.ي', 0, 1),
          rate: 1,
        );
        await repo.saveCurrency(
          const CurrencyDef('SAR', 'الريال السعودي', 'ر.س', 2, 140),
          rate: 140,
        );
        await repo.saveCurrency(
          const CurrencyDef('USD', 'الدولار الأمريكي', '\$', 2, 560),
          rate: 560,
        );

        await repo.switchDefaultCurrency('SAR');
        final curs = await repo.currencies();
        expect(curs.first.code, 'SAR');
        expect(curs.first.rate, closeTo(1.0, 1e-6));

        final usd = curs.firstWhere((c) => c.code == 'USD');
        expect(usd.rate, closeTo(4.0, 1e-6));

        final yer = curs.firstWhere((c) => c.code == 'YER');
        expect(yer.rate, closeTo(1.0 / 140.0, 1e-6));
      },
    );

    test(
      '[FIN-H2] الحصاد اليومي يعمل للأنشطة الخدمية بلا أصناف مخزنية بمجرد وجود مبيعات',
      () async {
        final now = DateTime.now();
        final custId = await repo.saveAccount(
          Account(
            name: 'عميل خدمة',
            kind: AccountKind.customer,
            createdAt: now,
            updatedAt: now,
          ),
        );
        await repo.saveTx(
          Tx(
            accountId: custId,
            accountKind: AccountKind.customer,
            type: OpType.revenue,
            amount: 2500,
            currency: 'YER',
            docKind: 'sale',
            description: 'فاتورة خدمة صيانة',
            date: now,
            createdAt: now,
            updatedAt: now,
          ),
        );

        final evalResult = await DailyHarvestService.evaluate(repo);
        expect(evalResult.itemsCount, 0);
        expect(evalResult.invoiceCount, 1);
        expect(evalResult.totalSales, closeTo(2500.0, 1e-6));
        expect(evalResult.shouldShow, isTrue);
      },
    );
  });
}
