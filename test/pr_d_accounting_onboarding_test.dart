// اختبارات PR-D — v3.99.22+437 (البنود أ، ب، ج، د):
// - إعدادات الفواتير والبيع (الترقيم والبادئة، الضريبة المحايدة، مقاس الورق، التذييل، سقف خصم الكاشير).
// - إعدادات المحاسبة (المخزن/الصندوق الافتراضي، المنازل العشرية وأسلوب التقريب، السنة المالية، تنبيه الديون).
// - خدمة البيانات التجريبية الاختيارية وحماية البيانات الحقيقية من الحذف أو الكتابة فوقها.
// - بطاقة «بدايتك السريعة» وتلميحات الزيارة الأولى وإعادة الجولة التعريفية.
// - ثوابت الأمان: خلو المسارات المنظّفة من `catch (_) {}` ووجود خارطة تفكيك الملفات الضخمة.

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexora_app/core/accounting.dart';
import 'package:nexora_app/core/accounting_settings.dart';
import 'package:nexora_app/core/app_version.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/format.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/data/pos_cart.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/services/onboarding_demo_service.dart';
import 'package:nexora_app/ui/widgets/first_visit_tip.dart';
import 'package:nexora_app/ui/widgets/quick_start_card.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  group('Item A — إعدادات الفواتير والمحاسبة (نقية)', () {
    test('الإصدار محدّث إلى 3.99.22+437', () {
      expect(kAppVersion, '3.99.22');
      expect(kAppBuild, 437);
    });

    test('AccountingSettingsConfig يعيد استخدام voucherFooter و pos.master_pin و warehouse.defaultId', () {
      final cfg = AccountingSettingsConfig.fromMap({
        kSettingVoucherFooter: 'شكراً لتعاملكم معنا',
        kSettingPosMasterPin: 'v2\$hashed',
        kSettingLegacyDefaultWarehouseId: '7',
        kSettingInvoicePrefix: 'inv-',
        kSettingInvoiceStartNumber: '100',
        kSettingInvoiceYearlyReset: '1',
        kSettingTaxEnabled: '1',
        kSettingTaxDefaultRate: '15',
        kSettingTaxRegistrationNo: '300123456',
        kSettingPrintPaperSize: '58mm',
        kSettingPrintAutoAfterSale: '1',
        kSettingPosMaxCashierDiscountPct: '12.5',
        kSettingDefaultCashboxId: '3',
        kSettingAccountingDecimalPlaces: '3',
        kSettingAccountingRoundingMode: 'ceil',
        kSettingFiscalYearStartMonth: '4',
        kSettingOverdueDebtDays: '45',
      });
      expect(cfg.voucherFooter, 'شكراً لتعاملكم معنا');
      expect(cfg.hasPosMasterPin, isTrue);
      expect(cfg.defaultWarehouseId, 7);
      expect(cfg.defaultCashboxId, 3);
      expect(cfg.invoicePrefix, 'INV-');
      expect(cfg.invoiceStartNumber, 100);
      expect(cfg.invoiceYearlyReset, isTrue);
      expect(cfg.taxEnabled, isTrue);
      expect(cfg.taxDefaultRate, 15.0);
      expect(cfg.taxRegistrationNo, '300123456');
      expect(cfg.printPaperSize, '58mm');
      expect(cfg.printAutoAfterSale, isTrue);
      expect(cfg.maxCashierDiscountPct, 12.5);
      expect(cfg.decimalPlaces, 3);
      expect(cfg.roundingMode, 'ceil');
      expect(cfg.fiscalYearStartMonth, 4);
      expect(cfg.overdueDebtDays, 45);
    });

    test('الضريبة محايدة 100% عند التعطيل أو النسبة 0', () {
      expect(
        computeTaxAmount(baseAmount: 1000, enabled: false, ratePct: 15),
        0.0,
      );
      expect(
        computeTaxAmount(baseAmount: 1000, enabled: true, ratePct: 0),
        0.0,
      );
      expect(
        computeTaxAmount(
          baseAmount: 100,
          enabled: true,
          ratePct: 15,
          decimals: 2,
          roundingMode: 'nearest',
        ),
        15.0,
      );

      final draft = PosDraft(
        cart: {
          1: CartEntry(
            item: Item(
              id: 1,
              name: 'صنف',
              sellPrice: 200,
              createdAt: DateTime(2026),
              updatedAt: DateTime(2026),
            ),
            quantity: 2,
            unitPrice: 200,
          ),
        },
        discountText: '10',
        discountIsPercent: true,
        currencyDecimals: 2,
      );
      expect(draft.subtotal, 400.0);
      expect(draft.discountValue, 40.0);
      expect(draft.netTotal, 360.0);
      expect(draft.discountPercentOfSubtotal, closeTo(10.0, 0.001));
      expect(
        draft.netTotalWithTax(taxEnabled: false, taxRatePct: 15),
        draft.netTotal,
      );
      expect(
        draft.netTotalWithTax(taxEnabled: true, taxRatePct: 0),
        draft.netTotal,
      );
      expect(
        draft.netTotalWithTax(taxEnabled: true, taxRatePct: 10),
        396.0,
      );
    });

    test('التقريب المالي يدعم nearest و ceil و floor بأمان', () {
      expect(Fmt.roundMoneyWithMode(10.124, 2, 'nearest'), 10.12);
      expect(Fmt.roundMoneyWithMode(10.121, 2, 'ceil'), 10.13);
      expect(Fmt.roundMoneyWithMode(10.129, 2, 'floor'), 10.12);
      expect(Fmt.roundMoneyWithMode(double.nan, 2, 'ceil'), 0.0);
      expect(Fmt.roundMoneyWithMode(double.infinity, 2, 'floor'), 0.0);
    });

    test('سقف خصم الكاشير يتحقق بدقة دون حجب السقف الافتراضي 100%', () {
      expect(exceedsCashierDiscountCap(discountPct: 50, maxCapPct: 100), isFalse);
      expect(exceedsCashierDiscountCap(discountPct: 10, maxCapPct: 10), isFalse);
      expect(exceedsCashierDiscountCap(discountPct: 10.5, maxCapPct: 10), isTrue);
      expect(exceedsCashierDiscountCap(discountPct: 0, maxCapPct: 0), isFalse);
    });

    test('formatInvoiceNumber يحافظ على الترقيم البسيط ويدعم البادئة والسنة وبادئة الجهاز', () {
      expect(formatInvoiceNumber(seq: 7), '7');
      expect(
        formatInvoiceNumber(seq: 7, invoicePrefix: 'INV-'),
        'INV-00007',
      );
      expect(
        formatInvoiceNumber(
          seq: 7,
          invoicePrefix: 'INV',
          yearlyReset: true,
          year: 2026,
        ),
        'INV-2026-00007',
      );
      expect(
        formatInvoiceNumber(
          seq: 7,
          invoicePrefix: 'INV',
          devicePrefix: 'B',
          inGroup: true,
        ),
        'B-INV-00007',
      );
    });
  });

  group('Item A & B — تكامل قاعدة البيانات والبيانات التجريبية', () {
    late Directory tmp;
    late Database db;
    late Repo repo;

    setUp(() async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      tmp = await Directory.systemTemp.createTemp('nexora_pr_d_');
      db = await databaseFactory.openDatabase(
        '${tmp.path}/pr_d.db',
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
      if (await tmp.exists()) {
        await tmp.delete(recursive: true);
      }
    });

    test('nextTxNumber يطبق البادئة ورقم البداية وإعادة الترقيم السنوي دون deadlock', () async {
      await repo.setSyncedSetting(kSettingInvoicePrefix, 'INV-');
      await repo.setSyncedSetting(kSettingInvoiceStartNumber, '50');
      await repo.setSyncedSetting(kSettingInvoiceYearlyReset, '1');
      final year = DateTime.now().year;
      await repo.setSetting(kSettingInvoiceLastYear, '${year - 1}');

      final first = await repo.nextTxNumber();
      expect(first, 'INV-$year-00050');
      final second = await repo.nextTxNumber();
      expect(second, 'INV-$year-00051');
    });

    test('OnboardingDemoService يبذر فقط في قاعدة فارغة ولا يحذف أي سجل حقيقي', () async {
      expect(await OnboardingDemoService.isDatabaseCleanForDemo(repo), isTrue);
      final seeded = await OnboardingDemoService.seedDemoData(repo);
      expect(seeded, isTrue);
      expect(await OnboardingDemoService.isDemoActive(repo), isTrue);

      final seededItems = await repo.items();
      final seededAccounts = await repo.accounts();
      final seededTxs = await repo.transactions();
      expect(seededItems.length, 2);
      expect(seededAccounts.length, 1);
      expect(seededTxs.length, 1);

      // يرفض البذر الثاني لأن قاعدة البيانات لم تعد فارغة.
      final secondSeed = await OnboardingDemoService.seedDemoData(repo);
      expect(secondSeed, isFalse);

      // المستخدم يضيف عميلاً حقيقياً وصنفاً حقيقياً بعد الاستكشاف.
      final now = DateTime.now();
      final realAccId = await repo.saveAccount(
        Account(
          name: 'عميل حقيقي',
          kind: AccountKind.customer,
          createdAt: now,
          updatedAt: now,
        ),
      );
      final realItemId = await repo.saveItem(
        Item(
          name: 'صنف حقيقي',
          sellPrice: 500,
          quantity: 5,
          createdAt: now,
          updatedAt: now,
        ),
      );

      // مسح البيانات التجريبية بضغطة واحدة.
      final deleted = await OnboardingDemoService.clearDemoData(repo);
      expect(deleted, greaterThanOrEqualTo(3));
      expect(await OnboardingDemoService.isDemoActive(repo), isFalse);

      final afterAccounts = await repo.accounts();
      final afterItems = await repo.items();
      expect(afterAccounts.map((a) => a.id), contains(realAccId));
      expect(afterAccounts.any((a) => a.notes.contains(OnboardingDemoService.kDemoTag)), isFalse);
      expect(afterItems.map((i) => i.id), contains(realItemId));
      expect(afterItems.any((i) => i.notes.contains(OnboardingDemoService.kDemoTag)), isFalse);
    });

    test('defaultWarehouseId يحترم accounting.defaultWarehouseId والمفتاح القديم', () async {
      final now = DateTime.now();
      final whId = await repo.saveWarehouse(
        Warehouse(
          name: 'مخزن فرعي اختباري',
          code: 'SUB1',
          active: true,
          createdAt: now,
          updatedAt: now,
        ),
      );
      await repo.setSyncedSetting(kSettingDefaultWarehouseId, '$whId');
      expect(await repo.defaultWarehouseId(), whId);
    });
  });

  group('Item B — التلميحات وبطاقة البداية السريعة', () {
    setUp(() {
      SharedPreferences.setMockInitialValues(<String, Object>{});
    });

    test('FirstVisitTips يحفظ المشاهدة وتخطي الكل وإعادة الجولة التعريفية', () async {
      expect(await FirstVisitTips.shouldShow('accounts'), isTrue);
      await FirstVisitTips.markSeen('accounts');
      expect(await FirstVisitTips.shouldShow('accounts'), isFalse);
      expect(await FirstVisitTips.shouldShow('inventory'), isTrue);

      await FirstVisitTips.skipAll();
      expect(await FirstVisitTips.shouldShow('inventory'), isFalse);

      await FirstVisitTips.dismissQuickStart();
      expect(await FirstVisitTips.isQuickStartDismissed(), isTrue);

      await FirstVisitTips.resetAll();
      expect(await FirstVisitTips.shouldShow('accounts'), isTrue);
      expect(await FirstVisitTips.shouldShow('inventory'), isTrue);
      expect(await FirstVisitTips.isQuickStartDismissed(), isFalse);
    });

    test('QuickStartProgress يحسب التقدّم ويكتشف الاكتمال', () {
      const p = QuickStartProgress(
        hasAccount: true,
        hasItem: true,
        hasTransaction: true,
        hasBackupOrGroup: false,
        demoActive: false,
        eligibleForNewUser: true,
      );
      expect(p.completedCount, 3);
      expect(p.isComplete, isFalse);

      const done = QuickStartProgress(
        hasAccount: true,
        hasItem: true,
        hasTransaction: true,
        hasBackupOrGroup: true,
        demoActive: false,
        eligibleForNewUser: true,
      );
      expect(done.isComplete, isTrue);
    });

    testWidgets('FirstVisitTip يعرض جملة واحدة وزر فهمت وتخطي الكل ويختفي عند الضغط', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: FirstVisitTip(
              tipId: 'accounts',
              message: 'أضف عملاءك ومورديك لتتابع أرصدتهم بسهولة.',
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('فهمت'), findsOneWidget);
      expect(find.text('تخطي الكل'), findsOneWidget);

      await tester.tap(find.text('فهمت'));
      await tester.pumpAndSettle();
      expect(find.text('فهمت'), findsNothing);
    });

    testWidgets('DebitCreditFirstUseNote يوضح عليه وله ويغلق بأمان', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(body: DebitCreditFirstUseNote()),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('عليه'), findsOneWidget);
      expect(find.textContaining('له'), findsOneWidget);
      await tester.tap(find.byIcon(Icons.close_rounded));
      await tester.pumpAndSettle();
      expect(find.textContaining('مستحق لنا'), findsNothing);
    });
  });

  group('Item C — ثوابت الأمان وخارطة تفكيك الملفات الضخمة', () {
    test('لا توجد كتل صمت catch (_) {} متبقية في المسارات الحرجة المنظّفة', () {
      final emptyCatch = RegExp(r'catch\s*\(\s*_\s*\)\s*\{\s*\}');
      for (final path in const [
        'lib/data/backup_engine.dart',
        'lib/data/repository_erp.dart',
        'lib/data/sync/apply_remote.dart',
        'lib/data/sync/sync_engine.dart',
        'lib/data/repository.dart',
        'lib/data/services/onboarding_demo_service.dart',
        'lib/ui/widgets/first_visit_tip.dart',
        'lib/ui/widgets/quick_start_card.dart',
        'lib/ui/widgets/accounting_settings_sections.dart',
      ]) {
        final content = File(path).readAsStringSync();
        expect(
          emptyCatch.hasMatch(content),
          isFalse,
          reason: 'وُجدت كتلة catch (_) {} صامتة في $path',
        );
      }
    });

    test('docs/architecture_refactoring_roadmap.md يغطي جميع الملفات الضخمة المطلوبة', () {
      final file = File('docs/architecture_refactoring_roadmap.md');
      expect(file.existsSync(), isTrue);
      final text = file.readAsStringSync();
      for (final target in const [
        'repository.dart',
        'inventory_screen.dart',
        'pos_screen.dart',
        'cloud_join.dart',
        'apply_remote.dart',
        'home_shell.dart',
      ]) {
        expect(text, contains(target));
      }
    });
  });
}
