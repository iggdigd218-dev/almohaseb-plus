import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:nexora_app/core/accounting.dart';
import 'package:nexora_app/core/cloud_config.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/format.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/core/receipt_image.dart';
import 'package:nexora_app/core/sfx.dart';
import 'package:nexora_app/data/daily_harvest_service.dart';
import 'package:nexora_app/data/providers.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/shift_service.dart';
import 'package:nexora_app/data/sync/cloud_control_service.dart';
import 'package:nexora_app/data/sync/sync_engine.dart';
import 'package:nexora_app/ui/reports_screen.dart';
import 'package:nexora_app/ui/voucher_doc.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  debugDefaultBackendUrlOverride = '';
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  setUpAll(() async {
    await initializeDateFormatting('ar');
    Sfx.setMuted(true);
    SharedPreferences.setMockInitialValues({});
    await (FontLoader('AppNaskh')
          ..addFont(rootBundle.load('assets/fonts/NotoNaskhArabic-Regular.ttf'))
          ..addFont(rootBundle.load('assets/fonts/NotoNaskhArabic-Bold.ttf')))
        .load();
  });

  Future<(Database, Repo, SyncEngine, Directory)> openTestRepo(String tag) async {
    final tmp = await Directory.systemTemp.createTemp('nexora_b2_$tag');
    final db = await databaseFactory.openDatabase(
      '${tmp.path}/test.db',
      options: OpenDatabaseOptions(
        onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON'),
      ),
    );
    await AppDatabase.createSchema(db);
    await AppDatabase.ensureLatestColumns(db);
    final repo = Repo(databaseProvider: () async => db);
    await repo.initSyncInfra();
    await db.update('devices', {'is_owner': 1});
    final engine = SyncEngine(repo: repo, dbProvider: () async => db);
    return (db, repo, engine, tmp);
  }

  Future<void> disposeTestRepo(
    Database db,
    SyncEngine engine,
    Directory tmp,
  ) async {
    CloudControlService.instance.stop();
    engine.stop();
    try {
      await db.close().timeout(const Duration(seconds: 5), onTimeout: () {});
    } catch (_) {}
    try {
      if (await tmp.exists()) await tmp.delete(recursive: true);
    } catch (_) {}
  }

  group('حزمة 2 — المشتريات، السندات، الحصاد اليومي، والتقارير', () {
    test('المشتريات: ربط الدفعة الجزئية بالوردية، حماية عملة المورد، وتحديث التكلفة بمتوسط مرجح وعبر العملات', () async {
      final (db, repo, engine, tmp) = await openTestRepo('purchases_b2');
      try {
        await repo.setSetting('cashbox.allowNegative', '1');
        final now = DateTime(2026, 12, 12, 10, 0);
        await repo.saveCurrency(
          const CurrencyDef('USD', 'الدولار الأمريكي', '\$', 2, 500),
          rate: 500,
        );
        await repo.saveCurrency(
          const CurrencyDef('YER', 'محلي', 'ر.ي', 0, 1),
          rate: 1,
        );

        final supYerId = await repo.saveAccount(Account(
          name: 'مورد محلي',
          kind: AccountKind.supplier,
          currency: 'YER',
          notifyChannel: 'none',
          createdAt: now,
          updatedAt: now,
        ));
        final supUsdId = await repo.saveAccount(Account(
          name: 'مورد استيراد',
          kind: AccountKind.supplier,
          currency: 'USD',
          notifyChannel: 'none',
          createdAt: now,
          updatedAt: now,
        ));

        // 1) رفض حفظ فاتورة بعملة لا تطابق عملة المورد
        await expectLater(
          repo.savePurchaseInvoice(
            supplierId: supYerId,
            paymentMode: 'cash',
            paidAmount: 1000,
            lines: [
              PurchaseLineInput(
                itemId: await repo.saveItem(Item(
                  name: 'سكر',
                  currency: 'YER',
                  buyPrice: 100,
                  sellPrice: 150,
                  quantity: 10,
                  units: const [
                    ItemUnit(name: 'كيس', conversionFactor: 10, sellPrice: 1450),
                  ],
                  createdAt: now,
                  updatedAt: now,
                )),
                name: 'سكر',
                quantity: 5,
                buyPrice: 200,
              ),
            ],
            date: now,
            currency: 'USD',
          ),
          throwsStateError,
        );

        final sugar = (await repo.items()).single;
        // 2) شراء بنفس العملة (10 موجودة بتكلفة 100 + 10 جديدة بتكلفة 200 => متوسط مرجح 150)
        //    مع دفع جزئي للتحقق من ربط purchase_payment بنفس shiftId
        final purId = await repo.savePurchaseInvoice(
          supplierId: supYerId,
          paymentMode: 'partial',
          paidAmount: 800,
          lines: [
            PurchaseLineInput(
              itemId: sugar.id!,
              name: sugar.name,
              quantity: 10,
              buyPrice: 200,
            ),
          ],
          date: now,
          currency: 'YER',
          reference: 'P-100',
          updateItemCost: true,
        );
        final purTx = (await repo.transactionById(purId))!;
        final payRows = await db.query(
          'transactions',
          where: "doc_kind = 'purchase_payment' AND notes LIKE ?",
          whereArgs: ['%[#pur_pay:$purId]%'],
        );
        expect(payRows, hasLength(1));
        expect(payRows.first['shift_id'], isNotNull);
        expect(payRows.first['shift_id'], equals(purTx.shiftId));

        final afterSameCur = (await repo.item(sugar.id!))!;
        expect(afterSameCur.quantity, closeTo(20.0, 1e-6));
        expect(afterSameCur.buyPrice, closeTo(150.0, 1e-6));
        expect(afterSameCur.currency, 'YER');
        // ذمة المورد: 2000 (آجل/دائن) - 800 (دفعة مقدمة) = -1200
        expect(await repo.balanceOf((await repo.account(supYerId))!), closeTo(-1200.0, 1e-6));

        // 3) شراء 20 وحدة إضافية من مورد دولار بسعر 1$ (= 500 YER):
        //    المخزون السابق 20 @ 150 YER + 20 @ 500 YER => متوسط مرجح = 325 YER
        //    مع بقاء عملة الصنف YER والوحدات كما هي
        await repo.savePurchaseInvoice(
          supplierId: supUsdId,
          paymentMode: 'credit',
          lines: [
            PurchaseLineInput(
              itemId: sugar.id!,
              name: sugar.name,
              quantity: 20,
              buyPrice: 1.0,
            ),
          ],
          date: now.add(const Duration(minutes: 5)),
          currency: 'USD',
          reference: 'P-101',
          updateItemCost: true,
        );
        final afterCrossCur = (await repo.item(sugar.id!))!;
        expect(afterCrossCur.quantity, closeTo(40.0, 1e-6));
        expect(afterCrossCur.currency, 'YER');
        expect(afterCrossCur.buyPrice, closeTo(325.0, 1e-6));
        expect(afterCrossCur.units.single.sellPrice, closeTo(1450.0, 1e-6));
      } finally {
        await disposeTestRepo(db, engine, tmp);
      }
    });

    test('السندات: توافق العملة، حد الائتمان في سند المدين، واعتماد سند التحويل وتنظيف الوسوم', () async {
      final (db, repo, engine, tmp) = await openTestRepo('vouchers_b2');
      try {
        final now = DateTime(2026, 12, 12, 11, 0);
        await repo.saveCurrency(
          const CurrencyDef('USD', 'الدولار الأمريكي', '\$', 2, 500),
          rate: 500,
        );
        await repo.saveCurrency(
          const CurrencyDef('YER', 'محلي', 'ر.ي', 0, 1),
          rate: 1,
        );

        final custId = await repo.saveAccount(Account(
          name: 'عميل بحد ائتمان',
          kind: AccountKind.customer,
          currency: 'YER',
          creditLimit: 1000,
          notifyChannel: 'none',
          createdAt: now,
          updatedAt: now,
        ));
        final usdBoxId = await repo.saveAccount(Account(
          name: 'صندوق دولار',
          kind: AccountKind.general,
          currency: 'USD',
          openingBalance: 100,
          notifyChannel: 'none',
          createdAt: now,
          updatedAt: now,
        ));
        final yerBoxId = await repo.saveAccount(Account(
          name: 'صندوق يمني',
          kind: AccountKind.general,
          currency: 'YER',
          openingBalance: 10000,
          notifyChannel: 'none',
          createdAt: now,
          updatedAt: now,
        ));

        // 1) رفض حفظ سند بعملة لا تطابق عملة الحساب
        await expectLater(
          repo.saveVoucher(Voucher(
            number: 'ق0001',
            kind: VoucherKind.receipt,
            accountId: custId,
            amount: 500,
            currency: 'USD',
            date: now,
            createdAt: now,
            updatedAt: now,
          )),
          throwsStateError,
        );

        // 2) فرض حد الائتمان على سند مدين معتمد يتجاوز الحد (1500 > 1000)
        final overDebitId = await repo.saveVoucher(Voucher(
          number: 'م0001',
          kind: VoucherKind.debit,
          accountId: custId,
          amount: 1500,
          currency: 'YER',
          status: 'draft',
          date: now,
          createdAt: now,
          updatedAt: now,
        ));
        final overDebitV = (await repo.voucher(overDebitId))!;
        await expectLater(
          repo.saveVoucher(overDebitV.copyWith(status: 'approved')),
          throwsStateError,
        );

        // اعتماد سند مدين ضمن الحد (800 <= 1000) ينجح ثم منع سند ثانٍ (800 + 300 > 1000)
        final okDebitId = await repo.saveVoucher(Voucher(
          number: 'م0002',
          kind: VoucherKind.debit,
          accountId: custId,
          amount: 800,
          currency: 'YER',
          status: 'approved',
          date: now,
          createdAt: now,
          updatedAt: now,
        ));
        expect((await repo.voucher(okDebitId))!.txId, isNotNull);
        await expectLater(
          repo.saveVoucher(Voucher(
            number: 'م0003',
            kind: VoucherKind.debit,
            accountId: custId,
            amount: 300,
            currency: 'YER',
            status: 'approved',
            date: now,
            createdAt: now,
            updatedAt: now,
          )),
          throwsStateError,
        );

        // 3) سند التحويل عبر الوسوم يُعتمد ويُنشئ OpType.transfer بين حسابين بعملتين مختلفتين
        final trId = await repo.saveVoucher(Voucher(
          number: 'ح0001',
          kind: VoucherKind.transfer,
          accountId: usdBoxId,
          amount: 10,
          currency: 'USD',
          statement: 'تمويل الصندوق المحلي',
          notes: 'ملاحظة تحويل\n[TRANSFER_TO:$yerBoxId] [TRANSFER_RATE:500]',
          status: 'draft',
          date: now,
          createdAt: now,
          updatedAt: now,
        ));
        final draftTr = (await repo.voucher(trId))!;
        await repo.saveVoucher(draftTr.copyWith(status: 'approved'));
        final approvedTr = (await repo.voucher(trId))!;
        expect(approvedTr.txId, isNotNull);
        final linkedTx = (await repo.transactionById(approvedTr.txId!))!;
        expect(linkedTx.type, OpType.transfer);
        expect(linkedTx.fromId, usdBoxId);
        expect(linkedTx.toId, yerBoxId);
        expect(linkedTx.rate, closeTo(500.0, 1e-6));
        expect(linkedTx.notes, isNot(contains('[TRANSFER_TO:')));

        // أرصدة الصندوقين: USD 100 - 10 = 90، YER 10000 + (10 * 500) = 15000
        expect(await repo.balanceOf((await repo.account(usdBoxId))!), closeTo(90.0, 1e-6));
        expect(await repo.balanceOf((await repo.account(yerBoxId))!), closeTo(15000.0, 1e-6));

        // التأكد من تنظيف وسوم التحويل في النص وصورة السند
        final shareTxt = voucherText(
          v: approvedTr,
          account: await repo.account(usdBoxId),
          currency: const CurrencyDef('USD', 'الدولار', '\$', 2),
          orgName: 'شركة اختبار',
        );
        expect(shareTxt, isNot(contains('[TRANSFER_TO:')));
        expect(shareTxt, isNot(contains('[TRANSFER_RATE:')));
        expect(shareTxt, contains('سند تحويل رقم ح0001'));
        expect(shareTxt, contains('تمويل الصندوق المحلي'));

        final receiptData = ReceiptData.fromVoucher(
          v: approvedTr,
          account: await repo.account(usdBoxId),
          currency: const CurrencyDef('USD', 'الدولار', '\$', 2),
          settings: const {'org.name': 'شركة اختبار'},
        );
        expect(receiptData.notes, isNot(contains('[TRANSFER_TO:')));
        expect(receiptData.notes, contains('ملاحظة تحويل'));
      } finally {
        await disposeTestRepo(db, engine, tmp);
      }
    });

    test('الحصاد اليومي: عزل الكاشيرين على الجهاز المشترك وحظر القيود غير المنسوبة لغير المدير', () async {
      final (db, repo, engine, tmp) = await openTestRepo('harvest_scope_b2');
      try {
        final now = DateTime.now();
        final todayMid = DateTime(now.year, now.month, now.day, 12, 0);

        // نقل المستخدم البذري الافتراضي لجهاز آخر كي يتسع الجهاز المشترك لكاشيرين (الحد الأقصى 2 لكل جهاز)
        await db.update('users', {'device_id': 'owner-other-dev'});

        await repo.saveItem(Item(
          name: 'صنف تجريبي للحصاد',
          sellPrice: 1000,
          quantity: 100,
          createdAt: now,
          updatedAt: now,
        ));

        final uidA = await repo.saveUser(AppUser(
          name: 'كاشير أ',
          pin: '1111',
          role: UserRole.cashier,
          deviceId: repo.requireDeviceId,
          active: true,
          createdAt: now,
          updatedAt: now,
        ));
        final uidB = await repo.saveUser(AppUser(
          name: 'كاشير ب',
          pin: '2222',
          role: UserRole.cashier,
          deviceId: repo.requireDeviceId,
          active: true,
          createdAt: now,
          updatedAt: now,
        ));

        await db.insert('settings', {'key': 'dailyHarvest.hour', 'value': '0'},
            conflictAlgorithm: ConflictAlgorithm.replace);
        await db.insert('settings', {'key': 'dailyHarvest.minute', 'value': '0'},
            conflictAlgorithm: ConflictAlgorithm.replace);

        // تسجيل دخول كاشير أ وحفظ فاتورته على نفس الجهاز
        await repo.setCurrentUser(uidA);
        final txA = await repo.saveTx(Tx(
          type: OpType.revenue,
          amount: 4000,
          currency: 'YER',
          description: 'فاتورة نقدية مدفوعة #A',
          createdByUserId: uidA,
          cashierName: 'كاشير أ',
          date: todayMid,
          createdAt: todayMid,
          updatedAt: todayMid,
        ));

        // تسجيل فاتورة لكاشير ب على نفس الجهاز
        await repo.setCurrentUser(uidB);
        await repo.saveTx(Tx(
          type: OpType.revenue,
          amount: 6000,
          currency: 'YER',
          description: 'فاتورة نقدية مدفوعة #B',
          createdByUserId: uidB,
          cashierName: 'كاشير ب',
          date: todayMid,
          createdAt: todayMid,
          updatedAt: todayMid,
        ));

        // قيد مجهول الهوية بلا user_id وبلا اسم كاشير (مثلاً مزامنة أو قيد قديم غير منسوب)
        final unattributedId = await db.insert('transactions', {
          'workspace_id': 'default',
          'type': 'revenue',
          'amount': 9000,
          'currency': 'YER',
          'description': 'فاتورة نقدية مدفوعة مجهولة',
          'date': todayMid.toIso8601String(),
          'status': 'done',
          'sync_state': 'synced',
          'created_at': todayMid.toIso8601String(),
          'updated_at': todayMid.toIso8601String(),
        });
        expect(unattributedId, greaterThan(0));

        // محاكاة سجل update/delete من جهاز آخر على فاتورة كاشير أ: يجب ألا يُلغى جهاز الإنشاء الأصلي
        await db.insert('operations', {
          'id': 'op-upd-txA',
          'workspace_id': 'default',
          'device_id': 'other-device-xyz',
          'entity_type': 'tx',
          'entity_id': '$txA',
          'op_type': 'update',
          'payload': '{}',
          'device_time': todayMid.add(const Duration(minutes: 1)).toIso8601String(),
          'timestamp': todayMid.add(const Duration(minutes: 1)).toIso8601String(),
        });

        // عند تشغيل التقييم كـ كاشير أ: يرى 4000 فقط (لا 6000 الخاصة بكاشير ب ولا 9000 المجهولة)
        await repo.setCurrentUser(uidA);
        final resA = await DailyHarvestService.evaluate(
          repo,
          date: todayMid.add(const Duration(hours: 1)),
          isManagerOverride: false,
        );
        expect(resA.shouldShow, isTrue);
        expect(resA.totalSales, closeTo(4000.0, 1e-6));
        expect(resA.invoiceCount, 1);

        // عند تشغيل التقييم كمدير: يرى الكل (4000 + 6000 + 9000 = 19000)
        final resMgr = await DailyHarvestService.evaluate(
          repo,
          date: todayMid.add(const Duration(hours: 1)),
          isManagerOverride: true,
        );
        expect(resMgr.totalSales, closeTo(19000.0, 1e-6));
        expect(resMgr.invoiceCount, 3);
      } finally {
        await disposeTestRepo(db, engine, tmp);
      }
    });

    test('التقارير وتحليلات نقطة البيع: استبعاد دفعات السداد، originalTxId، الأرباح عبر العملات، وصافي سالب موقّع، وتطبيع defaultCurrency', () async {
      final (db, repo, engine, tmp) = await openTestRepo('reports_analytics_b2');
      try {
        await repo.setSetting('cashbox.allowNegative', '1');
        final now = DateTime(2026, 12, 12, 13, 0);
        await repo.saveCurrency(
          const CurrencyDef('USD', 'الدولار الأمريكي', '\$', 2, 530),
          rate: 530,
        );
        await repo.saveCurrency(
          const CurrencyDef('SAR', 'الريال السعودي', 'ر.س', 2, 140),
          rate: 140,
        );
        await repo.saveCurrency(
          const CurrencyDef('YER', 'محلي', 'ر.ي', 0, 1),
          rate: 1,
        );
        await repo.setSetting('defaultCurrency', 'SAR');

        final custId = await repo.saveAccount(Account(
          name: 'عميل تحليلات',
          kind: AccountKind.customer,
          currency: 'SAR',
          notifyChannel: 'none',
          createdAt: now,
          updatedAt: now,
        ));
        // صنف تكلفته 2 USD (= 2 * 530 / 140 = 7.5714 SAR)، يُباع بـ 10 SAR => ربح الوحدة ≈ 2.4286 SAR
        final itemId = await repo.saveItem(Item(
          name: 'صنف مستورد',
          currency: 'USD',
          buyPrice: 2.0,
          sellPrice: 10.0,
          quantity: 20,
          createdAt: now,
          updatedAt: now,
        ));

        // 1) بيع جزئي بـ 20 SAR (وحدتان) + دفعة مقدمة 5 SAR (sale_payment يجب ألا تتكرر كمبيعات)
        final saleId = await repo.saveTx(
          Tx(
            accountId: custId,
            accountKind: AccountKind.customer,
            type: OpType.debit,
            amount: 20,
            currency: 'SAR',
            rate: 140,
            date: now,
            description: 'فاتورة مبيعات جزئية',
            createdAt: now,
            updatedAt: now,
          ),
          items: [
            InvoiceLine(
              itemId: itemId,
              name: 'صنف مستورد',
              quantity: 2,
              unitPrice: 10,
              total: 20,
              costPrice: 2.0,
              costCurrency: 'USD',
            ),
          ],
          deductStock: true,
          companionTx: Tx(
            accountId: custId,
            accountKind: AccountKind.customer,
            type: OpType.inflow,
            amount: 5,
            currency: 'SAR',
            rate: 140,
            date: now,
            description: 'دفعة مقدمة على الحساب',
            createdAt: now,
            updatedAt: now,
          ),
        );

        // 2) مرتجع مبيعات أكبر في يوم لاحق معرَّف عبر originalTxId فقط (وصف لا يبدأ بـ "مرتجع ")
        await repo.saveTx(
          Tx(
            accountId: custId,
            accountKind: AccountKind.customer,
            type: OpType.outflow,
            amount: 30,
            currency: 'SAR',
            rate: 140,
            originalTxId: '$saleId',
            date: now.add(const Duration(days: 1)),
            description: 'إشعار خصم بضاعة معادة',
            createdAt: now.add(const Duration(days: 1)),
            updatedAt: now.add(const Duration(days: 1)),
          ),
          items: [
            InvoiceLine(
              itemId: itemId,
              name: 'صنف مستورد',
              quantity: 3,
              unitPrice: 10,
              total: 30,
              costPrice: 2.0,
              costCurrency: 'USD',
            ),
          ],
        );

        final posSum = await repo.posSalesSummary(
          from: now.subtract(const Duration(hours: 1)),
          to: now.add(const Duration(days: 2)),
        );
        expect(posSum['invoiceCount'], 1);
        expect(posSum['returnCount'], 1);
        final gross = (posSum['grossByCurrency'] as Map<String, double>)['SAR']!;
        final returns = (posSum['returnsByCurrency'] as Map<String, double>)['SAR']!;
        final net = (posSum['netByCurrency'] as Map<String, double>)['SAR']!;
        final profit = (posSum['profitByCurrency'] as Map<String, double>)['SAR']!;
        expect(gross, closeTo(20.0, 1e-6));
        expect(returns, closeTo(30.0, 1e-6));
        // الصافي يبقى موقّعاً (-10.0) ولا يُثبّت عند الصفر
        expect(net, closeTo(-10.0, 1e-6));
        // تكلفة الوحدة بالريال السعودي = 2 * 530 / 140 = 7.571428..
        // صافي الربح لبيع 2 (-3 مرتجع => صافي -1 وحدة): (20 - 15.142857) - (30 - 22.714285) = -2.42857
        expect(profit, closeTo(-(10.0 - (2.0 * 530.0 / 140.0)), 0.01));

        // التحقق من تطبيع buildReport للعملة الافتراضية (SAR) عند تمرير defaultCurrency
        final usdCustId = await repo.saveAccount(Account(
          name: 'عميل دولار',
          kind: AccountKind.customer,
          currency: 'USD',
          notifyChannel: 'none',
          createdAt: now,
          updatedAt: now,
        ));
        await repo.saveTx(Tx(
          accountId: usdCustId,
          accountKind: AccountKind.customer,
          type: OpType.revenue,
          amount: 140,
          currency: 'YER',
          rate: 1,
          date: now,
          description: 'بيع نقدي يمني',
          createdAt: now,
          updatedAt: now,
        ));

        final allAccounts = await repo.accounts(includeArchived: true);
        final allTxs = await repo.transactions();
        final bals = await repo.allBalances(allAccounts);
        final reportData = ReportData(
          txs: allTxs,
          accounts: allAccounts,
          balances: bals,
          txCount: {for (final a in allAccounts) a.id!: 1},
        );
        final sarReport = buildReport(
          ReportTab.summary,
          reportData,
          await repo.currencies(),
          PeriodUnit.month,
          defaultCurrency: 'SAR',
        );
        // المبيعات: 20 SAR - 30 SAR (مرتجع originalTxId) + (140 YER / 140 = 1 SAR) => 0 (clamped)
        // لكن بدون المرتجع الأعلى أو مع التحقق من P&L: الإيراد = 140 YER = 1.0 SAR فقط
        final plSar = buildReport(
          ReportTab.pl,
          reportData,
          await repo.currencies(),
          PeriodUnit.month,
          defaultCurrency: 'SAR',
        );
        expect(plSar.summary[1], ('الإيرادات', Fmt.money(1.0)));
        expect(sarReport.summary[0], ('إجمالي المبيعات', Fmt.money(0.0)));

        // التحقق من summaryProvider (توحيد totalSales/inflow/outflow على defaultCurrency واستبعاد sale_payment)
        final container = ProviderContainer(
          overrides: [repoProvider.overrideWithValue(repo)],
        );
        addTearDown(container.dispose);
        final dashSummary = await container.read(summaryProvider.future);
        // الوارد: 5 SAR (sale_payment) + 140 YER (= 1 SAR) => 6 SAR
        expect(dashSummary.inflow, closeTo(6.0, 0.01));
        // الصادر: 30 SAR (outflow return) => 30 SAR
        expect(dashSummary.outflow, closeTo(30.0, 0.01));
        // ShiftService.computeShiftMetrics تستبعد sale_payment وتكتشف مرتجع originalTxId
        final activeOp = await repo.activeShiftOperatorUser();
        expect(activeOp, isNotNull);
        final openShift = await ShiftService.ensureOpenShift(
          db,
          workspaceId: repo.requireWorkspaceId,
          deviceId: repo.requireDeviceId,
          user: activeOp!,
        );
        final metrics = await ShiftService.computeShiftMetrics(
          db,
          openShift,
          defaultCurrency: 'SAR',
        );
        expect(metrics.invoiceCount, 2); // فاتورة 20 SAR + فاتورة نقدية 140 YER
        expect(metrics.salesTotal, closeTo(21.0, 0.01));
        expect(metrics.returnsTotal, closeTo(30.0, 0.01));
      } finally {
        await disposeTestRepo(db, engine, tmp);
      }
    });
  });
}
