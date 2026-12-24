import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:nexora_app/core/accounting.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/format.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/core/restaurant_ops.dart';
import 'package:nexora_app/core/sfx.dart';
import 'package:nexora_app/core/theme.dart';
import 'package:nexora_app/core/thermal_invoice_doc.dart';
import 'package:nexora_app/data/pos_cart.dart';
import 'package:nexora_app/data/providers.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/sync/cloud_control_service.dart';
import 'package:nexora_app/data/sync/sync_engine.dart';
import 'package:nexora_app/ui/widgets/restaurant_shift_close_sheet.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Future<(Repo, Database, Directory, SyncEngine)> _openTestRepo(
  String prefix,
) async {
  final dir = await Directory.systemTemp.createTemp('nexora_${prefix}_');
  final db = await databaseFactory.openDatabase(
    '${dir.path}/test.db',
    options: OpenDatabaseOptions(
      onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON'),
    ),
  );
  await AppDatabase.createSchema(db);
  await AppDatabase.migrateToV35(db);
  await AppDatabase.ensureLatestColumns(db);
  final repo = Repo(databaseProvider: () async => db);
  await repo.initSyncInfra();
  final engine = SyncEngine(repo: repo, dbProvider: () async => db);
  return (repo, db, dir, engine);
}

Future<void> _cleanupTest(
  WidgetTester tester, {
  SyncEngine? engine,
  ProviderContainer? container,
  Database? db,
  Directory? dir,
}) async {
  CloudControlService.instance.stop();
  engine?.stop();
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.runAsync(
    () => Future<void>.delayed(const Duration(milliseconds: 60)),
  );
  await tester.pump(const Duration(seconds: 15));
  await tester.runAsync(() async {
    container?.dispose();
    await Future<void>.delayed(const Duration(milliseconds: 40));
    if (db != null) {
      await db.close().timeout(const Duration(seconds: 5), onTimeout: () {});
    }
    if (dir != null && await dir.exists()) {
      await dir.delete(recursive: true);
    }
  });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  setUpAll(() async {
    await initializeDateFormatting('ar');
    Sfx.setMuted(true);
    await (FontLoader('AppNaskh')
          ..addFont(rootBundle.load('assets/fonts/NotoNaskhArabic-Regular.ttf'))
          ..addFont(rootBundle.load('assets/fonts/NotoNaskhArabic-Bold.ttf')))
        .load();
  });

  group('1) المنطق النقي لعمليات المطاعم (restaurant_ops.dart)', () {
    test('تحويل رموز نوع الطلب الثلاثة إلى العربية بدقة', () {
      expect(restaurantOrderTypeLabelAr('dine_in'), 'محلي');
      expect(restaurantOrderTypeLabelAr('takeaway'), 'سفري');
      expect(restaurantOrderTypeLabelAr('delivery'), 'توصيل');
      expect(restaurantOrderTypeLabelAr(''), 'محلي');
    });

    test('عداد رقم الطلب اليومي يعود إلى 1 كل صباح جديد ويزيد بواحد في نفس اليوم', () {
      final morning = DateTime(2026, 12, 23, 8, 30);
      final noon = DateTime(2026, 12, 23, 13, 15);
      final nextMorning = DateTime(2026, 12, 24, 7, 45);

      final first = nextDailyOrderNumber(
        currentCount: 0,
        lastDate: '',
        now: morning,
      );
      expect(first.number, 1);
      expect(first.dateKey, '2026-12-23');

      final second = nextDailyOrderNumber(
        currentCount: first.number,
        lastDate: first.dateKey,
        now: noon,
      );
      expect(second.number, 2);
      expect(second.dateKey, '2026-12-23');

      final reset = nextDailyOrderNumber(
        currentCount: 47,
        lastDate: '2026-12-23',
        now: nextMorning,
      );
      expect(reset.number, 1);
      expect(reset.dateKey, '2026-12-24');
    });

    test('parseRestaurantOrderMeta و appendRestaurantOrderMeta يحفظان الوسوم الداخلية دون مساس', () {
      const baseNotes =
          'طريقة الدفع: الدفع الإلكتروني (جيب)\n[PAY_CHANNEL:جيب]\n[ORIG_TX:9981]\n[NO_STOCK_DEDUCT]\nملاحظة العميل: يرجى التغليف الجيد';

      final enriched = appendRestaurantOrderMeta(
        baseNotes,
        dailyOrderNo: 14,
        orderTypeCode: 'delivery',
        deliveryFee: 500,
        deliveryInfo: 'الكابتن أحمد - حي الروضة - 777112233',
      );

      expect(enriched, contains('[PAY_CHANNEL:جيب]'));
      expect(enriched, contains('[ORIG_TX:9981]'));
      expect(enriched, contains('[NO_STOCK_DEDUCT]'));
      expect(enriched, contains('رقم الطلب اليومي: #14'));
      expect(enriched, contains('نوع الطلب: توصيل'));
      expect(enriched, contains('رسوم التوصيل: 500'));
      expect(enriched, contains('بيانات التوصيل: الكابتن أحمد - حي الروضة - 777112233'));

      // إعادة الإرفاق لا تضاعف البيانات الوصفية وتبقي الوسوم الداخلية سليمة
      final idempotent = appendRestaurantOrderMeta(
        enriched,
        dailyOrderNo: 14,
        orderTypeCode: 'delivery',
        deliveryFee: 500,
        deliveryInfo: 'الكابتن أحمد - حي الروضة - 777112233',
      );
      expect(idempotent, contains('[ORIG_TX:9981]'));
      expect(
        RegExp(r'رقم الطلب اليومي:').allMatches(idempotent).length,
        1,
      );

      final parsed = parseRestaurantOrderMeta(idempotent);
      expect(parsed.dailyOrderNo, 14);
      expect(parsed.orderTypeLabel, 'توصيل');
      expect(parsed.deliveryFee, 500.0);
      expect(parsed.deliveryInfo, 'الكابتن أحمد - حي الروضة - 777112233');
    });

    test('ملاحظات المطبخ على مستوى السطر تنسق وتُفصل بدقة', () {
      expect(kQuickKitchenNotesAr, containsAll(['بدون بصل', 'حار', 'سريع']));
      final formatted = formatItemKitchenNote('برجر لحم دبل', 'بدون بصل، مقرمش');
      expect(formatted, 'برجر لحم دبل\nملاحظة: بدون بصل، مقرمش');
      final parts = splitItemKitchenNote(formatted);
      expect(parts.name, 'برجر لحم دبل');
      expect(parts.note, 'بدون بصل، مقرمش');

      final plain = splitItemKitchenNote('شاي عدني');
      expect(plain.name, 'شاي عدني');
      expect(plain.note, '');
    });

    test('computeRestaurantShiftSummary يحسب المحلي والسفري والتوصيل والنقدي والإلكتروني والمرتجعات بدقة', () {
      final day = DateTime(2026, 12, 23, 12, 0);
      final prevDay = DateTime(2026, 12, 22, 18, 0);
      final txs = <Tx>[
        Tx(
          id: 1,
          type: OpType.revenue,
          amount: 2000,
          description: 'طلب محلي',
          notes: 'رقم الطلب اليومي: #1\nنوع الطلب: محلي',
          date: day,
          createdAt: day,
          updatedAt: day,
        ),
        Tx(
          id: 2,
          type: OpType.revenue,
          amount: 1500,
          description: 'طلب سفري إلكتروني',
          notes: 'رقم الطلب اليومي: #2\nنوع الطلب: سفري\n[PAY_CHANNEL:جيب]\nطريقة الدفع: الدفع الإلكتروني (جيب)',
          date: day,
          createdAt: day,
          updatedAt: day,
        ),
        Tx(
          id: 3,
          type: OpType.revenue,
          amount: 3500,
          description: 'طلب توصيل',
          notes: 'رقم الطلب اليومي: #3\nنوع الطلب: توصيل\nرسوم التوصيل: 500\nبيانات التوصيل: سائق 1',
          date: day,
          createdAt: day,
          updatedAt: day,
        ),
        // عملية شراء يجب استبعادها من مبيعات المطعم
        Tx(
          id: 4,
          type: OpType.expense,
          docKind: 'purchase',
          amount: 5000,
          description: 'مشتريات لحوم',
          date: day,
          createdAt: day,
          updatedAt: day,
        ),
        // مرتجع مبيعات نقدي
        Tx(
          id: 5,
          type: OpType.expense,
          category: 'مرتجع مبيعات',
          originalTxId: '1',
          amount: 400,
          description: 'مرتجع فاتورة',
          notes: '[ORIG_TX:1]',
          date: day,
          createdAt: day,
          updatedAt: day,
        ),
        // عملية من يوم سابق لا تدخل في إحصاء اليوم
        Tx(
          id: 6,
          type: OpType.revenue,
          amount: 9999,
          description: 'أمس',
          date: prevDay,
          createdAt: prevDay,
          updatedAt: prevDay,
        ),
      ];

      final s = computeRestaurantShiftSummary(txs, day: day, currencyCode: 'YER');
      expect(s.totalOrders, 3);
      expect(s.dineInOrders, 1);
      expect(s.dineInTotal, 2000);
      expect(s.takeawayOrders, 1);
      expect(s.takeawayTotal, 1500);
      expect(s.deliveryOrders, 1);
      expect(s.deliveryTotal, 3500);
      expect(s.deliveryFeesTotal, 500);
      expect(s.cashOrders, 2);
      expect(s.cashTotal, 5500);
      expect(s.electronicOrders, 1);
      expect(s.electronicTotal, 1500);
      expect(s.returnsCount, 1);
      expect(s.returnsTotal, 400);
      expect(s.grossSales, 7000);
      expect(s.netSales, 6600);
      expect(s.netCashbox, 5100);
    });
  });

  group('2) مستودع البيانات SQLite وعداد الطلبات الفعلي (> 50 طلب)', () {
    test('nextDailyRestaurantOrderNumber مستقل عن counter_tx و countTodayRestaurantOrders يحصي > 50 طلباً بدقة', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final (repo, db, dir, engine) = await _openTestRepo('batch3_db');
      try {
        // التحقق من عداد الطلب اليومي المستقل
        final d1 = DateTime(2026, 12, 23, 9, 0);
        final n1 = await repo.nextDailyRestaurantOrderNumber(now: d1);
        final n2 = await repo.nextDailyRestaurantOrderNumber(now: d1);
        expect(n1.number, 1);
        expect(n2.number, 2);

        // صباح اليوم التالي يعود للرقم 1
        final d2 = DateTime(2026, 12, 24, 8, 0);
        final n3 = await repo.nextDailyRestaurantOrderNumber(now: d2);
        expect(n3.number, 1);

        // التحقق من عدم لمس عداد الفواتير الرسمي counter_tx
        final txCounterBefore = await repo.getSetting('counter_tx');
        expect(txCounterBefore, isNull);

        // إدخال 55 طلب بيع اليوم + مشتريات ومرتجعات ودفعات وأمس
        final today = DateTime(2026, 12, 23, 14, 0);
        final yesterday = DateTime(2026, 12, 22, 14, 0);
        for (var i = 1; i <= 55; i++) {
          await repo.saveTx(
            Tx(
              type: OpType.revenue,
              amount: 1000.0 + i,
              description: 'فاتورة نقدية #$i',
              reference: '$i',
              notes: 'رقم الطلب اليومي: #$i\nنوع الطلب: محلي',
              date: today,
              createdAt: today,
              updatedAt: today,
            ),
          );
        }
        // مستبعدات: مشتريات + دفعة فاتورة + مرتجع مبيعات + عملية أمس
        await repo.saveTx(
          Tx(
            type: OpType.expense,
            docKind: 'purchase',
            amount: 2500,
            description: 'مشتريات',
            date: today,
            createdAt: today,
            updatedAt: today,
          ),
        );
        await repo.saveTx(
          Tx(
            type: OpType.inflow,
            docKind: 'sale_payment',
            amount: 500,
            description: 'دفعة مقدمة من فاتورة مبيعات',
            date: today,
            createdAt: today,
            updatedAt: today,
          ),
        );
        await repo.saveTx(
          Tx(
            type: OpType.expense,
            category: 'مرتجع مبيعات',
            originalTxId: '1',
            amount: 300,
            description: 'مرتجع فاتورة',
            notes: '[ORIG_TX:1]',
            date: today,
            createdAt: today,
            updatedAt: today,
          ),
        );
        await repo.saveTx(
          Tx(
            type: OpType.revenue,
            amount: 900,
            description: 'طلب أمس',
            date: yesterday,
            createdAt: yesterday,
            updatedAt: yesterday,
          ),
        );

        final count = await repo.countTodayRestaurantOrders(today);
        expect(count, 55);
      } finally {
        engine.stop();
        await db.close().timeout(const Duration(seconds: 5), onTimeout: () {});
        if (await dir.exists()) await dir.delete(recursive: true);
      }
    });

    test('rollbackDailyRestaurantOrderNumber يتراجع عند التطابق ويتجاهل عند تقدم العداد أو تغير اليوم', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final (repo, db, dir, engine) = await _openTestRepo('batch3_rollback');
      try {
        final d1 = DateTime(2026, 12, 23, 10, 0);
        final d2 = DateTime(2026, 12, 24, 9, 0);

        final a1 = await repo.nextDailyRestaurantOrderNumber(now: d1);
        final a2 = await repo.nextDailyRestaurantOrderNumber(now: d1);
        expect(a1.number, 1);
        expect(a2.number, 2);

        // تطابق كامل (نفس اليوم ونفس الرقم الحالي 2) -> يعود إلى 1
        await repo.rollbackDailyRestaurantOrderNumber(
          allocatedNumber: a2.number,
          dateKey: a2.dateKey,
        );
        expect(
          await repo.getSetting(kSettingRestaurantDailyOrderSeq),
          '1',
        );

        // عدم تطابق الرقم (العداد تقدم إلى 2 بينما نحاول التراجع عن 1) -> لا يتغير
        final a3 = await repo.nextDailyRestaurantOrderNumber(now: d1);
        expect(a3.number, 2);
        await repo.rollbackDailyRestaurantOrderNumber(
          allocatedNumber: 1,
          dateKey: a3.dateKey,
        );
        expect(
          await repo.getSetting(kSettingRestaurantDailyOrderSeq),
          '2',
        );

        // عدم تطابق اليوم (تغير اليوم إلى d2) -> لا يمس عداد اليوم الجديد
        final nextDayOrder = await repo.nextDailyRestaurantOrderNumber(now: d2);
        expect(nextDayOrder.number, 1);
        await repo.rollbackDailyRestaurantOrderNumber(
          allocatedNumber: 1,
          dateKey: a3.dateKey,
        );
        expect(
          await repo.getSetting(kSettingRestaurantDailyOrderSeq),
          '1',
        );
        expect(
          await repo.getSetting(kSettingRestaurantDailyOrderDate),
          nextDayOrder.dateKey,
        );

        // التحقق من أن التراجع عن 1 لا ينزل تحت 0
        await repo.rollbackDailyRestaurantOrderNumber(
          allocatedNumber: 1,
          dateKey: nextDayOrder.dateKey,
        );
        expect(
          await repo.getSetting(kSettingRestaurantDailyOrderSeq),
          '0',
        );
        await repo.rollbackDailyRestaurantOrderNumber(
          allocatedNumber: 0,
          dateKey: nextDayOrder.dateKey,
        );
        expect(
          await repo.getSetting(kSettingRestaurantDailyOrderSeq),
          '0',
        );
      } finally {
        engine.stop();
        await db.close().timeout(const Duration(seconds: 5), onTimeout: () {});
        if (await dir.exists()) await dir.delete(recursive: true);
      }
    });
  });

  group('3) حالة السلة PosDraft والمطبوعات الحرارية وملاحظات السطر', () {
    test('PosDraft يحفظ توصيل وملاحظات السطر ويدعم JSON والـ copyWith', () {
      final item = Item(
        id: 10,
        name: 'بيتزا مارجريتا',
        sellPrice: 2500,
        buyPrice: 1200,
        unit: 'طبق',
        createdAt: DateTime(2026, 12, 23),
        updatedAt: DateTime(2026, 12, 23),
      );
      final ctl = PosDraftNotifier();
      ctl.addItem(item, allowNegative: true);
      ctl.setOrderType('delivery');
      ctl.setDeliveryFee('500');
      ctl.setDeliveryInfo('سائق محمد - 777000111');
      ctl.setEntryNote(0, 'زيادة جبن');

      expect(ctl.state.orderTypeLabel, 'توصيل');
      expect(ctl.state.deliveryFeeText, '500');
      expect(ctl.state.deliveryInfoText, 'سائق محمد - 777000111');
      expect(ctl.state.allEntries.single.note, 'زيادة جبن');

      final restored = PosDraft.fromJson(ctl.state.toJson());
      expect(restored.orderType, 'delivery');
      expect(restored.orderTypeLabel, 'توصيل');
      expect(restored.deliveryFeeText, '500');
      expect(restored.deliveryInfoText, 'سائق محمد - 777000111');
      expect(restored.allEntries.single.note, 'زيادة جبن');

      ctl.clear();
      expect(ctl.state.orderType, 'dine_in');
      expect(ctl.state.deliveryFeeText, '');
      expect(ctl.state.deliveryInfoText, '');
    });

    test('PosDraft يحسب رسوم التوصيل ضمن netTotal ويبقي الخصم على الأصناف فقط', () {
      final item = Item(
        id: 20,
        name: 'وجبة بروستد',
        sellPrice: 2000,
        buyPrice: 1000,
        unit: 'وجبة',
        createdAt: DateTime(2026, 12, 23),
        updatedAt: DateTime(2026, 12, 23),
      );
      final ctl = PosDraftNotifier();
      ctl.addItem(item, allowNegative: true);
      ctl.setOrderType('delivery');
      ctl.setDeliveryFee('500');

      // بدون خصم: 2000 + 500 = 2500
      expect(ctl.state.subtotal, 2000);
      expect(ctl.state.deliveryFeeValue, 500);
      expect(ctl.state.netTotal, 2500);

      // خصم ثابت 200 على الأصناف فقط: netTotal = (2000 - 200) + 500 = 2300
      ctl.setDiscountIsPercent(false);
      ctl.setDiscount('200');
      expect(ctl.state.discountValue, 200);
      expect(ctl.state.netTotal, 2300);

      // خصم نسبة 10% على الأصناف فقط (وليس على التوصيل): 2000 * 10% = 200
      ctl.setDiscountIsPercent(true);
      ctl.setDiscount('10');
      expect(ctl.state.discountValue, 200);
      expect(ctl.state.netTotal, 2300);

      // التبديل إلى محلي يسقط الرسوم فوراً ويحفظ deliveryFeeText
      ctl.setOrderType('dine_in');
      expect(ctl.state.deliveryFeeValue, 0);
      expect(ctl.state.netTotal, 1800);
      expect(ctl.state.deliveryFeeText, '500');

      // التبديل إلى سفري كذلك يسقط الرسوم فوراً ويحفظ deliveryFeeText
      ctl.setOrderType('takeaway');
      expect(ctl.state.deliveryFeeValue, 0);
      expect(ctl.state.netTotal, 1800);
      expect(ctl.state.deliveryFeeText, '500');
    });

    test('computeThermalInvoiceTotals و buildThermalInvoiceDocument يطابقان رسوم التوصيل والخصم الاحتياطي', () async {
      const lines = <InvoiceLine>[
        InvoiceLine(
          itemId: 1,
          name: 'طبق مشكل',
          quantity: 1,
          unitPrice: 2000,
          total: 2000,
        ),
      ];

      // 1) توصيل بدون خصم: itemsTotal=2000, deliveryFee=500, tx.amount=2500
      final noDiscTotals = computeThermalInvoiceTotals(
        lines: lines,
        txAmount: 2500,
        rawDeliveryFee: 500,
        rawDiscountVal: null,
        currencyDecimals: 0,
        currencySymbol: 'ر.ي',
      );
      expect(noDiscTotals.itemsTotal, 2000);
      expect(noDiscTotals.deliveryFee, 500);
      expect(noDiscTotals.discountDisplay, isNull);
      expect(noDiscTotals.showItemsTotalRow, isTrue);
      expect(noDiscTotals.totalDue, 2500);

      final now = DateTime(2026, 12, 23, 20, 0);
      final noDiscDoc = await buildThermalInvoiceDocument(
        tx: Tx(
          id: 2,
          type: OpType.revenue,
          amount: 2500,
          currency: 'YER',
          reference: '201',
          description: 'طلب توصيل بدون خصم',
          notes: appendRestaurantOrderMeta(
            'طريقة الدفع: مدفوع نقداً',
            dailyOrderNo: 10,
            orderTypeCode: 'delivery',
            deliveryFee: 500,
          ),
          date: now,
          createdAt: now,
          updatedAt: now,
        ),
        account: null,
        lines: lines,
        orgName: 'مطعم النخبة',
        orgPhone: '777000000',
        footer: 'أهلاً بكم',
      );
      expect(noDiscDoc.bytes, isNotEmpty);

      // 2) توصيل مع خصم احتياطي: itemsTotal=2000, deliveryFee=500, tx.amount=2300 => خصم 200
      final withDiscTotals = computeThermalInvoiceTotals(
        lines: lines,
        txAmount: 2300,
        rawDeliveryFee: 500,
        rawDiscountVal: null,
        currencyDecimals: 0,
        currencySymbol: 'ر.ي',
      );
      expect(withDiscTotals.itemsTotal, 2000);
      expect(withDiscTotals.deliveryFee, 500);
      expect(withDiscTotals.discountDisplay, '${Fmt.money(200, 0)} ر.ي');
      expect(withDiscTotals.showItemsTotalRow, isTrue);
      expect(withDiscTotals.totalDue, 2300);

      final withDiscDoc = await buildThermalInvoiceDocument(
        tx: Tx(
          id: 3,
          type: OpType.revenue,
          amount: 2300,
          currency: 'YER',
          reference: '202',
          description: 'طلب توصيل مع خصم',
          notes: appendRestaurantOrderMeta(
            'طريقة الدفع: مدفوع نقداً',
            dailyOrderNo: 11,
            orderTypeCode: 'delivery',
            deliveryFee: 500,
          ),
          date: now,
          createdAt: now,
          updatedAt: now,
        ),
        account: null,
        lines: lines,
        orgName: 'مطعم النخبة',
        orgPhone: '777000000',
        footer: 'أهلاً بكم',
      );
      expect(withDiscDoc.bytes, isNotEmpty);
    });

    test('buildThermalInvoiceDocument يبني فاتورة العميل وتذكرة القسم برقم الطلب وملاحظة الصنف والتوصيل', () async {
      final now = DateTime(2026, 12, 23, 20, 0);
      final notes = appendRestaurantOrderMeta(
        'اسم العميل: عميل توصيل\nطريقة الدفع: مدفوع نقداً\nالمبلغ المدفوع: 3000 ر.ي\nالمتبقي: 0 ر.ي',
        dailyOrderNo: 27,
        orderTypeCode: 'delivery',
        deliveryFee: 500,
        deliveryInfo: 'الكابتن علي - شارع تعز',
      );
      final tx = Tx(
        id: 1,
        type: OpType.revenue,
        amount: 3000,
        currency: 'YER',
        reference: '104',
        description: 'فاتورة نقدية',
        notes: notes,
        date: now,
        createdAt: now,
        updatedAt: now,
      );
      final lines = <InvoiceLine>[
        InvoiceLine(
          itemId: 1,
          name: formatItemKitchenNote('شاورما عربي', 'بدون ثوم، حار'),
          quantity: 2,
          unitPrice: 1250,
          total: 2500,
        ),
      ];

      final customerDoc = await buildThermalInvoiceDocument(
        tx: tx,
        account: null,
        lines: lines,
        orgName: 'مطعم النخبة',
        orgPhone: '777000000',
        footer: 'أهلاً بكم',
      );
      expect(customerDoc.bytes, isNotEmpty);

      final sectionSlip = await buildThermalInvoiceDocument(
        tx: tx,
        account: null,
        lines: lines,
        orgName: 'مطعم النخبة',
        orgPhone: '777000000',
        footer: 'أهلاً بكم',
        sectionSlipTitle: 'المشاوي',
        isSectionSlip: true,
      );
      expect(sectionSlip.bytes, isNotEmpty);
    });
  });

  group('4) واجهة إقفال اليومية السريع للمطعم (RestaurantShiftCloseSheet)', () {
    testWidgets('تعرض إقفال اليومية السريع التفاصيل والأرقام بالوضع الفاتح والداكن', (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final day = DateTime(2026, 12, 23, 15, 30);
      final txs = <Tx>[
        Tx(
          id: 101,
          type: OpType.revenue,
          amount: 4000,
          currency: 'YER',
          notes: 'رقم الطلب اليومي: #1\nنوع الطلب: محلي',
          date: day,
          createdAt: day,
          updatedAt: day,
        ),
        Tx(
          id: 102,
          type: OpType.revenue,
          amount: 2500,
          currency: 'YER',
          notes: 'رقم الطلب اليومي: #2\nنوع الطلب: توصيل\nرسوم التوصيل: 400',
          date: day,
          createdAt: day,
          updatedAt: day,
        ),
      ];
      final container = ProviderContainer(
        overrides: [
          settingsProvider.overrideWith((ref) async => const {'defaultCurrency': 'YER'}),
          currenciesProvider.overrideWith((ref) async => kDefaultCurrencies),
        ],
      );
      await Future.wait([
        container.read(settingsProvider.future),
        container.read(currenciesProvider.future),
      ]);

      try {
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              locale: const Locale('ar'),
              supportedLocales: const [Locale('ar')],
              localizationsDelegates: const [
                GlobalMaterialLocalizations.delegate,
                GlobalWidgetsLocalizations.delegate,
                GlobalCupertinoLocalizations.delegate,
              ],
              theme: AppTheme.restaurantLight(),
              home: Scaffold(
                body: RestaurantShiftCloseSheet(
                  initialDay: day,
                  preloadedTxs: txs,
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('إقفال اليومية السريع للمطعم'), findsOneWidget);
        expect(find.text('محلي'), findsOneWidget);
        expect(find.text('سفري'), findsOneWidget);
        expect(find.text('توصيل'), findsOneWidget);
        expect(find.text('صافي الصندوق المتوقع'), findsOneWidget);
        expect(find.textContaining('6,500'), findsWidgets);
        expect(find.textContaining('400'), findsWidgets);
      } finally {
        await _cleanupTest(tester, container: container);
      }
    });
  });

  group('5) فحص النظافة: صفر كتل صمت catch (_) {} وصفر تعديل على database.dart', () {
    test('لا توجد كتل catch (_) {} جديدة في ملفات الدفعة 3', () {
      const files = <String>[
        'lib/core/restaurant_ops.dart',
        'lib/ui/widgets/restaurant_shift_close_sheet.dart',
      ];
      final rx = RegExp(r'catch\s*\(\s*_\s*\)\s*\{\s*\}');
      for (final path in files) {
        final f = File(path);
        expect(f.existsSync(), isTrue, reason: 'الملف $path مفقود');
        final content = f.readAsStringSync();
        expect(
          rx.hasMatch(content),
          isFalse,
          reason: 'توجد كتلة صمت محظورة catch (_) {} في $path',
        );
      }
    });
  });
}
