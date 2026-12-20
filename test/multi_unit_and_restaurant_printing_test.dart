// اختبارات شاملة لنظام الوحدات المتعددة، باركود الوحدات، نوع الطلب (محلي/سفري)،
// والطباعة الحرارية المقسمة حسب الأقسام للمطاعم والكافيهات.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:nexora_app/core/accounting.dart';
import 'package:nexora_app/core/business_activity.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/core/pdf_fonts.dart';
import 'package:nexora_app/core/sfx.dart';
import 'package:nexora_app/core/thermal_invoice_doc.dart';
import 'package:nexora_app/data/pos_cart.dart';
import 'package:nexora_app/data/purchase_cart.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/sync/apply_remote.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory tmp;
  late Database db;
  late Repo repo;

  setUpAll(() async {
    await initializeDateFormatting('ar');
    Sfx.setMuted(true);
    await (FontLoader('AppNaskh')
          ..addFont(rootBundle.load('assets/fonts/NotoNaskhArabic-Regular.ttf'))
          ..addFont(rootBundle.load('assets/fonts/NotoNaskhArabic-Bold.ttf')))
        .load();
    tmp = await Directory.systemTemp.createTemp('nexora_multi_unit_test_');
    db = await databaseFactory.openDatabase(
      '${tmp.path}/test.db',
      options: OpenDatabaseOptions(
        onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON'),
      ),
    );
    await AppDatabase.createSchema(db);
    await AppDatabase.migrateToV33(db);
    repo = Repo(databaseProvider: () async => db);
    await repo.initSyncInfra();
    await repo.setSetting('businessActivity', 'سوبرماركت / بقالة');
    await repo.setSetting('allowNegativeStock', '0');
  });

  tearDownAll(() async {
    try {
      await db.close();
    } catch (_) {}
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  group('1) قواعد ظهور الوحدات المتعددة حسب النشاط التجاري', () {
    test('تُفعّل فقط في السوبرماركت، الصيدلية، الإلكترونيات، والنشاط العام', () {
      for (final act in const <String>[
        'سوبرماركت / بقالة',
        'بقالة ومواد غذائية',
        'صيدلية / مستلزمات طبية',
        'إلكترونيات وصيانة',
        'هواتف وإلكترونيات',
        'نشاط تجاري عام',
        'مواد بناء',
      ]) {
        expect(
          supportsMultiUnitBusinessActivity(act),
          isTrue,
          reason: 'يجب تفعيل الوحدات المتعددة لنشاط: $act',
        );
      }
    });

    test('تُحجب تماماً عن المطاعم والكافيهات والملابس والأزياء', () {
      for (final act in const <String>[
        'مأكولات (مطعم / كافيه)',
        'مطعم',
        'كافيه',
        'ملابس وأزياء',
        'ملابس وأحذية',
        'أزياء ومجوهرات',
        'Fashion Boutique',
      ]) {
        expect(
          supportsMultiUnitBusinessActivity(act),
          isFalse,
          reason: 'يجب حجب الوحدات المتعددة لنشاط: $act',
        );
      }
    });
  });

  group('2) قاعدة البيانات والترحيل v33 وحماية الباركود', () {
    test('ترحيل v33 يضيف أعمدة units_json و unit_factor دون تكرار أخطاء', () async {
      final legacyDb = await databaseFactory.openDatabase(
        '${tmp.path}/legacy_v32.db',
      );
      await legacyDb.execute('''
        CREATE TABLE items (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          name TEXT NOT NULL
        );
      ''');
      await legacyDb.execute('''
        CREATE TABLE transaction_items (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          tx_id INTEGER NOT NULL,
          name TEXT NOT NULL,
          quantity REAL NOT NULL DEFAULT 1
        );
      ''');
      await AppDatabase.migrateToV33(legacyDb);
      // التحقق من تكرار الاستدعاء (Idempotency)
      await AppDatabase.migrateToV33(legacyDb);

      final itemCols = await legacyDb.rawQuery('PRAGMA table_info(items)');
      final tiCols =
          await legacyDb.rawQuery('PRAGMA table_info(transaction_items)');
      expect(
        itemCols.any((c) => c['name'] == 'units_json'),
        isTrue,
      );
      expect(
        tiCols.any((c) => c['name'] == 'unit_factor'),
        isTrue,
      );
      await legacyDb.close();
    });

    test('منع تكرار الباركود بين الوحدة الصغرى والوحدات الإضافية وبين الأصناف', () async {
      final now = DateTime.now();
      final item1Id = await repo.saveItem(
        Item(
          name: 'حليب مركز',
          sku: '629100001001',
          unit: 'حبة',
          buyPrice: 200,
          sellPrice: 250,
          quantity: 100,
          units: const [
            ItemUnit(
              name: 'كرتون',
              conversionFactor: 12,
              sellPrice: 2800,
              barcode: '629100001012',
            ),
          ],
          createdAt: now,
          updatedAt: now,
        ),
      );
      expect(item1Id, greaterThan(0));

      // تكرار باركود الوحدة مع باركود الصنف الأساسي نفسه
      await expectLater(
        () => repo.saveItem(
          Item(
            name: 'عصير طبيعي',
            sku: '629200002001',
            sellPrice: 300,
            quantity: 20,
            units: const [
              ItemUnit(
                name: 'شد',
                conversionFactor: 6,
                sellPrice: 1700,
                barcode: '629200002001',
              ),
            ],
            createdAt: now,
            updatedAt: now,
          ),
        ),
        throwsStateError,
      );

      // تكرار باركود وحدة في صنف جديد مع باركود وحدة في صنف آخر
      await expectLater(
        () => repo.saveItem(
          Item(
            name: 'مياه معدنية',
            sku: '629300003001',
            sellPrice: 100,
            quantity: 50,
            units: const [
              ItemUnit(
                name: 'كرتون',
                conversionFactor: 24,
                sellPrice: 2200,
                barcode: '629100001012', // مطابق لباركود كرتون الحليب المركز
              ),
            ],
            createdAt: now,
            updatedAt: now,
          ),
        ),
        throwsStateError,
      );

      // توليد باركود تلقائي فريد يتفادى كل باركودات الوحدات والأساسي
      final generated = await repo.generateUniqueItemBarcode();
      expect(generated, isNot('629100001001'));
      expect(generated, isNot('629100001012'));
    });
  });

  group('3) سلامة المخزون ومعامل التحويل التاريخي والسلة والمشتريات والمرتجعات', () {
    test('تعديل معامل التحويل مستقبلاً لا يغيّر السجلات التاريخية ولا الجرد ولا المرتجع السابق', () async {
      await repo.setSetting('cashbox.allowNegative', '1');
      final now = DateTime.now();
      final itemId = await repo.saveItem(
        Item(
          name: 'شاي ليبتون',
          sku: '629400004001',
          unit: 'حبة',
          buyPrice: 100,
          sellPrice: 150,
          quantity: 50, // 50 حبة بالوحدة الصغرى
          units: const [
            ItemUnit(
              name: 'باكت',
              conversionFactor: 12,
              sellPrice: 1650,
              barcode: '629400004012',
            ),
          ],
          createdAt: now,
          updatedAt: now,
        ),
      );

      // 1) بيع باكت واحد (معامل = 12) => المخزون يصبح 38 حبة
      final oldSaleId = await repo.saveTx(
        Tx(
          type: OpType.revenue,
          amount: 1650,
          currency: 'YER',
          date: now,
          description: 'بيع شاي قديم',
          reference: '9001',
          createdAt: now,
          updatedAt: now,
        ),
        items: [
          InvoiceLine(
            itemId: itemId,
            name: 'شاي ليبتون',
            unit: 'باكت',
            unitFactor: 12,
            quantity: 1,
            unitPrice: 1650,
            total: 1650,
          ),
        ],
        deductStock: true,
      );

      var savedItem = await repo.item(itemId);
      expect(savedItem!.quantity, closeTo(38.0, 1e-6));

      // التحقق من ربح الفاتورة (تكلفة الباكت = 100 × 12 = 1200، الربح = 450)
      final summary = await repo.posSalesSummary(
        from: now.subtract(const Duration(minutes: 5)),
        to: now.add(const Duration(minutes: 5)),
      );
      expect((summary['totalCost'] as num).toDouble(), greaterThanOrEqualTo(1200 - 1e-6));

      // 2) التاجر يغيّر معامل الباكت من 12 إلى 24 وسعره إلى 3200
      await repo.saveItem(
        savedItem.copyWith(
          units: const [
            ItemUnit(
              name: 'باكت',
              conversionFactor: 24,
              sellPrice: 3200,
              barcode: '629400004012',
            ),
          ],
        ),
      );

      // السجل التاريخي للفاتورة القديمة بقي محافظاً على unitFactor = 12
      final oldLines = await repo.transactionItems(oldSaleId);
      expect(oldLines.single.unitFactor, closeTo(12.0, 1e-6));

      // 3) بيع باكت جديد بعد التعديل => يخصم 24 حبة فقط على الحركة الجديدة (38 - 24 = 14)
      final newSaleId = await repo.saveTx(
        Tx(
          type: OpType.revenue,
          amount: 3200,
          currency: 'YER',
          date: now.add(const Duration(minutes: 2)),
          description: 'بيع شاي جديد',
          reference: '9002',
          createdAt: now.add(const Duration(minutes: 2)),
          updatedAt: now.add(const Duration(minutes: 2)),
        ),
        items: [
          InvoiceLine(
            itemId: itemId,
            name: 'شاي ليبتون',
            unit: 'باكت',
            unitFactor: 24,
            quantity: 1,
            unitPrice: 3200,
            total: 3200,
          ),
        ],
        deductStock: true,
      );
      expect(newSaleId, greaterThan(0));
      savedItem = await repo.item(itemId);
      expect(savedItem!.quantity, closeTo(14.0, 1e-6));

      // 4) مطابقة الجرد (reconcileInventoryQuantities): لا تفسد الرصيد الدفتري
      await ApplyRemoteOp.reconcileInventoryQuantities(db);
      savedItem = await repo.item(itemId);
      expect(savedItem!.quantity, closeTo(14.0, 1e-6));

      // 5) إرجاع الفاتورة القديمة (1 باكت بمعامله التاريخي 12) => يرجع 12 حبة (14 + 12 = 26)
      final oldTx = await repo.transactionById(oldSaleId);
      await repo.processSalesReturn(
        originalTx: oldTx!,
        returnLines: [oldLines.single],
        refundCash: true,
        reason: 'اختبار إرجاع بوحدة قديمة',
      );
      savedItem = await repo.item(itemId);
      expect(savedItem!.quantity, closeTo(26.0, 1e-6));

      // 6) شراء 2 باكت بالمعامل الجديد (24) بسعر 2400 للباكت => يضيف 48 حبة (26 + 48 = 74)
      // وتكلفة الحبة تصبح 2400 / 24 = 100
      final purchaseId = await repo.savePurchaseInvoice(
        supplierId: null,
        paymentMode: 'cash',
        paidAmount: 4800,
        lines: [
          PurchaseLineInput(
            itemId: itemId,
            name: 'شاي ليبتون',
            unit: 'باكت',
            unitFactor: 24,
            quantity: 2,
            buyPrice: 2400,
            sellPrice: 3300,
          ),
        ],
        date: now.add(const Duration(minutes: 3)),
        currency: 'YER',
        reference: 'P-901',
        updateItemCost: true,
        updateItemSellPrice: true,
      );
      expect(purchaseId, greaterThan(0));
      savedItem = await repo.item(itemId);
      expect(savedItem!.quantity, closeTo(74.0, 1e-6));
      expect(savedItem.buyPrice, closeTo(100.0, 1e-6));
      expect(savedItem.units.single.sellPrice, closeTo(3300.0, 1e-6));

      // 7) حذف فاتورة المشتريات يعكس الـ 48 حبة كاملة (74 - 48 = 26)
      await repo.deleteTx(purchaseId);
      savedItem = await repo.item(itemId);
      expect(savedItem!.quantity, closeTo(26.0, 1e-6));
    });

    test('سلة نقطة البيع تتحقق من الرصيد بالوحدة الصغرى عبر كل السطور وتدعم تبديل الوحدة', () {
      final now = DateTime.now();
      final item = Item(
        id: 501,
        name: 'عصير راني',
        sku: '629500005001',
        unit: 'حبة',
        buyPrice: 120,
        sellPrice: 150,
        quantity: 14, // 14 حبة فقط بالمخزن
        units: const [
          ItemUnit(
            name: 'كرتون',
            conversionFactor: 12,
            sellPrice: 1700,
            barcode: '629500005012',
          ),
        ],
        createdAt: now,
        updatedAt: now,
      );

      final cart = PosDraftNotifier();
      // إضافة كرتون واحد (12 حبة)
      expect(
        cart.addItem(
          item,
          allowNegative: false,
          unitName: 'كرتون',
          unitFactor: 12,
          overrideUnitPrice: 1700,
        ),
        isTrue,
      );
      // إضافة حبتين (المجموع = 14 حبة == المتاح)
      expect(
        cart.addItem(item, allowNegative: false, quantity: 2),
        isTrue,
      );
      expect(cart.state.allEntries.length, 2);
      expect(cart.state.baseQuantityForItem(501), closeTo(14.0, 1e-6));

      // محاولة إضافة حبة إضافية (15 > 14) => ترفض!
      expect(cart.addItem(item, allowNegative: false), isFalse);

      // محاولة تحويل سطر الحبتين إلى كرتون (12 + 24 = 36 > 14) => ترفض!
      expect(
        cart.setEntryUnit(
          1,
          unitName: 'كرتون',
          unitFactor: 12,
          unitPrice: 1700,
          allowNegative: false,
        ),
        isFalse,
      );
    });

    test('مسودة المشتريات تحسب الكمية بالوحدة الصغرى بدقة', () {
      final now = DateTime.now();
      final item = Item(
        id: 601,
        name: 'تونة فاخرة',
        unit: 'حبة',
        buyPrice: 300,
        sellPrice: 350,
        createdAt: now,
        updatedAt: now,
      );
      final pCart = PurchaseDraftNotifier();
      pCart.addOrIncrementItem(
        item,
        unitName: 'كرتون',
        unitFactor: 24,
        buyPrice: 6800,
        sellPrice: 8000,
      );
      expect(pCart.state.lines.single.baseQuantity, closeTo(24.0, 1e-6));
      pCart.updateLine(0, quantity: 3, unitName: 'كرتون', unitFactor: 24);
      expect(pCart.state.lines.single.baseQuantity, closeTo(72.0, 1e-6));
    });
  });

  group('4) نوع الطلب (محلي / سفري) والطباعة الحرارية المقسمة للمطاعم', () {
    test('نوع الطلب يبدأ بـ محلي افتراضياً ويعود تلقائياً لـ محلي بعد الحفظ أو التعليق أو الإفراغ', () {
      final now = DateTime.now();
      final meal = Item(
        id: 701,
        name: 'وجبة شاورما',
        sellPrice: 1500,
        quantity: 0,
        createdAt: now,
        updatedAt: now,
      );
      final cart = PosDraftNotifier();
      expect(cart.state.orderType, 'dine_in');
      expect(cart.state.orderTypeLabel, 'محلي');

      cart.addItem(meal, allowNegative: true);
      cart.setOrderType('takeaway');
      expect(cart.state.orderType, 'takeaway');
      expect(cart.state.orderTypeLabel, 'سفري');

      // تعليق الفاتورة يحفظ سفري داخل المعلقة ويعيد الفاتورة الجديدة إلى محلي
      cart.holdCurrentDraft(label: 'طلب 1');
      expect(cart.state.orderType, 'dine_in');
      expect(cart.state.orderTypeLabel, 'محلي');
      expect(cart.heldDrafts.single.orderType, 'takeaway');

      // استئناف المعلقة يستعيد سفري، ثم الإفراغ يعيدها إلى محلي
      cart.resumeDraft(0);
      expect(cart.state.orderType, 'takeaway');
      cart.clear();
      expect(cart.state.orderType, 'dine_in');
    });

    test('الطباعة الحرارية المقسمة تصدر تذكرة لكل قسم + فاتورة الزبون بالترتيب التسلسلي المضبوط', () async {
      PdfFonts.resetCacheForTest();
      final now = DateTime(2026, 12, 8, 18, 45);
      final secGrill = Section(
        id: 1,
        name: 'المشويات',
        createdAt: now,
        updatedAt: now,
      );
      final secDrinks = Section(
        id: 2,
        name: 'العصائر',
        createdAt: now,
        updatedAt: now,
      );
      final item1 = Item(
        id: 10,
        sectionId: 1,
        name: 'كباب مشوي',
        sellPrice: 3000,
        createdAt: now,
        updatedAt: now,
      );
      final item2 = Item(
        id: 11,
        sectionId: 2,
        name: 'عصير ليمون بالنعناع',
        sellPrice: 600,
        createdAt: now,
        updatedAt: now,
      );

      final tx = Tx(
        id: 88,
        type: OpType.revenue,
        amount: 3600,
        currency: 'YER',
        date: now,
        reference: '5501',
        description: 'فاتورة نقدية',
        notes: 'نوع الطلب: سفري\nطريقة الدفع: مدفوع نقداً',
        createdAt: now,
        updatedAt: now,
      );
      const lines = <InvoiceLine>[
        InvoiceLine(itemId: 10, name: 'كباب مشوي', unit: 'حبة', quantity: 1, unitPrice: 3000),
        InvoiceLine(itemId: 11, name: 'عصير ليمون بالنعناع', unit: 'حبة', quantity: 1, unitPrice: 600),
      ];
      final itemsById = <int, Item>{10: item1, 11: item2};
      final secsById = <int, Section>{1: secGrill, 2: secDrinks};

      // 1) الترتيب الافتراضي: تذاكر الأقسام أولاً ثم فاتورة الزبون المجمّعة
      final jobsSectionsFirst = await buildSplitThermalPrintJobs(
        tx: tx,
        account: null,
        lines: lines,
        itemsById: itemsById,
        categoriesById: const <int, ItemCategory>{},
        sectionsById: secsById,
        splitEnabled: true,
        splitOrder: 'sections_first',
        orgName: 'مطعم الشام',
        orgPhone: '771122334',
        footer: 'أهلاً بكم',
      );
      expect(jobsSectionsFirst.length, 3);
      expect(jobsSectionsFirst[0].isCustomerCopy, isFalse);
      expect(jobsSectionsFirst[0].sectionTitle, 'المشويات');
      expect(jobsSectionsFirst[0].lines.length, 1);
      expect(jobsSectionsFirst[1].isCustomerCopy, isFalse);
      expect(jobsSectionsFirst[1].sectionTitle, 'العصائر');
      expect(jobsSectionsFirst[1].lines.length, 1);
      expect(jobsSectionsFirst[2].isCustomerCopy, isTrue);
      expect(jobsSectionsFirst[2].lines.length, 2);
      for (final j in jobsSectionsFirst) {
        expect(utf8.decode(j.bytes.take(5).toList()), '%PDF-');
      }

      // 2) الترتيب البديل: فاتورة الزبون المجمّعة أولاً ثم تذاكر الأقسام
      final jobsCustomerFirst = await buildSplitThermalPrintJobs(
        tx: tx,
        account: null,
        lines: lines,
        itemsById: itemsById,
        categoriesById: const <int, ItemCategory>{},
        sectionsById: secsById,
        splitEnabled: true,
        splitOrder: 'customer_first',
        orgName: 'مطعم الشام',
        orgPhone: '771122334',
        footer: 'أهلاً بكم',
      );
      expect(jobsCustomerFirst.length, 3);
      expect(jobsCustomerFirst[0].isCustomerCopy, isTrue);
      expect(jobsCustomerFirst[1].sectionTitle, 'المشويات');
      expect(jobsCustomerFirst[2].sectionTitle, 'العصائر');

      // 3) عند تعطيل التقسيم أو وجود قسم واحد: فاتورة الزبون فقط
      final singleJob = await buildSplitThermalPrintJobs(
        tx: tx,
        account: null,
        lines: lines,
        itemsById: itemsById,
        categoriesById: const <int, ItemCategory>{},
        sectionsById: secsById,
        splitEnabled: false,
        splitOrder: 'sections_first',
        orgName: 'مطعم الشام',
        orgPhone: '771122334',
        footer: 'أهلاً بكم',
      );
      expect(singleJob.length, 1);
      expect(singleJob.single.isCustomerCopy, isTrue);
    });
  });
}
