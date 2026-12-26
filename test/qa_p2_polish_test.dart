import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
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
import 'package:nexora_app/core/theme.dart';
import 'package:nexora_app/data/daily_harvest_service.dart';
import 'package:nexora_app/data/providers.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/shift_service.dart';
import 'package:nexora_app/data/sync/cloud_control_service.dart';
import 'package:nexora_app/data/sync/sync_engine.dart';
import 'package:nexora_app/ui/item_stock_history.dart';
import 'package:nexora_app/ui/reports_screen.dart';
import 'package:nexora_app/ui/tx_share.dart';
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
  });

  Future<(Database, Repo, SyncEngine, Directory)> openTestRepo(String tag) async {
    final tmp = await Directory.systemTemp.createTemp('nexora_p2_$tag');
    final db = await databaseFactory.openDatabase(
      '${tmp.path}/p2.db',
      options: OpenDatabaseOptions(
        onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON'),
      ),
    );
    await AppDatabase.createSchema(db);
    await AppDatabase.migrateToV34(db);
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

  Future<AppUser> seedOwner(Repo repo, {String name = 'المالك'}) async {
    final seed = (await repo.currentUser())!;
    final id = await repo.saveUser(seed.copyWith(
      name: name,
      role: UserRole.admin,
      deviceId: repo.requireDeviceId,
      isMe: true,
      updatedAt: DateTime.now(),
    ));
    return (await repo.userById(id))!;
  }

  group('P2-1: توحيد الورديات والحصاد اليومي والتقارير', () {
    test('توحيد isCreditInvoiceLike بين ShiftService و DailyHarvestService', () async {
      final (db, repo, engine, tmp) = await openTestRepo('unified_sales');
      try {
        final now = DateTime.now();
        final owner = await seedOwner(repo);
        final shift = await ShiftService.ensureOpenShift(
          db,
          workspaceId: repo.requireWorkspaceId,
          deviceId: repo.requireDeviceId,
          user: owner,
        );

        final itemId = await repo.saveItem(Item(
          name: 'صنف اختبار',
          sellPrice: 1000,
          buyPrice: 700,
          quantity: 10,
          createdAt: now,
          updatedAt: now,
        ));

        final custId = await repo.saveAccount(Account(
          name: 'عميل آجل',
          kind: AccountKind.customer,
          currency: 'YER',
          notifyChannel: 'none',
          createdAt: now,
          updatedAt: now,
        ));

        // 1) قرض شخصي (مدين بدون بنود وبدون دلالة فاتورة) -> يُستبعد من الطرفين
        await repo.saveTx(Tx(
          accountId: custId,
          accountKind: AccountKind.customer,
          type: OpType.debit,
          amount: 9000,
          currency: 'YER',
          description: 'قرض شخصي',
          date: now,
          createdAt: now,
          updatedAt: now,
        ));

        // 2) فاتورة آجلة بوجود transaction_items حتى بدون كلمة فاتورة أو docKind='sale'
        final itemTxId = await repo.saveTx(Tx(
          accountId: custId,
          accountKind: AccountKind.customer,
          type: OpType.debit,
          amount: 2500,
          currency: 'YER',
          description: 'توريد بضاعة للعميل',
          date: now,
          createdAt: now,
          updatedAt: now,
        ));
        await db.insert('transaction_items', {
          'tx_id': itemTxId,
          'item_id': itemId,
          'name': 'صنف اختبار',
          'quantity': 2.5,
          'unit_price': 1000,
          'total': 2500,
          'unit': 'قطعة',
        });

        // 3) فاتورة آجلة بـ docKind='sale'
        await repo.saveTx(Tx(
          accountId: custId,
          accountKind: AccountKind.customer,
          type: OpType.debit,
          docKind: 'sale',
          amount: 1500,
          currency: 'YER',
          description: 'طلب رقم 77',
          date: now,
          createdAt: now,
          updatedAt: now,
        ));

        // 4) فاتورة نقدية
        await repo.saveTx(Tx(
          accountId: custId,
          accountKind: AccountKind.customer,
          type: OpType.revenue,
          amount: 1000,
          currency: 'YER',
          description: 'فاتورة نقدية مدفوعة',
          date: now,
          createdAt: now,
          updatedAt: now,
        ));

        final metrics = await ShiftService.computeShiftMetrics(db, shift);
        final harvest = await DailyHarvestService.evaluate(
          repo,
          date: now,
          isManagerOverride: true,
        );

        expect(metrics.invoiceCount, 3);
        expect(metrics.salesTotal, closeTo(5000.0, 0.01));
        expect(harvest.invoiceCount, metrics.invoiceCount);
        expect(harvest.totalSales, closeTo(metrics.salesTotal, 0.01));
      } finally {
        await disposeTestRepo(db, engine, tmp);
      }
    });

    test('إشعارات إغلاق الوردية: منع الضجيج الصفري وإصدار الإشعار في closeShiftById', () async {
      final (db, repo, engine, tmp) = await openTestRepo('shift_notifs');
      try {
        final now = DateTime.now();
        final owner = await seedOwner(repo, name: 'المدير');
        await ShiftService.ensureOpenShift(
          db,
          workspaceId: repo.requireWorkspaceId,
          deviceId: repo.requireDeviceId,
          user: owner,
        );
        final cashierId = await repo.saveUser(AppUser(
          name: 'كاشير 1',
          role: UserRole.cashier,
          deviceId: repo.requireDeviceId,
          createdAt: now,
          updatedAt: now,
        ));
        final cashier = (await repo.userById(cashierId))!;
        await DailyHarvestService.saveConfig(repo, shiftEnabled: true);

        // 1) إغلاق وردية فارغة يدوياً لا يصدر إشعاراً افتراضياً
        final emptyRes = await ShiftService.closeCurrentShiftAndNotify(repo);
        expect(emptyRes, isNotNull);
        expect(emptyRes!.notificationTitle, isEmpty);
        expect(
          await db.query('notifications', where: "kind = 'shift_end'"),
          isEmpty,
        );

        // 2) تسليم وردية فارغة يدوياً لا يصدر إشعاراً افتراضياً
        final emptyHandover = await ShiftService.switchUserWithHandover(
          repo,
          targetUser: cashier,
          closePreviousShift: true,
        );
        expect(emptyHandover.notificationTitle, isEmpty);
        expect(
          await db.query('notifications', where: "kind = 'shift_end'"),
          isEmpty,
        );

        // 3) عند تسجيل مبيعات في وردية الكاشير ثم تعليقها وإغلاقها بـ closeShiftById يُصدر إشعار
        await repo.saveTx(Tx(
          type: OpType.revenue,
          amount: 4200,
          currency: 'YER',
          description: 'فاتورة نقدية',
          date: now,
          createdAt: now,
          updatedAt: now,
        ));
        await ShiftService.switchUserWithHandover(
          repo,
          targetUser: owner,
          closePreviousShift: false,
        );
        final parkedShifts = await db.query(
          'work_shifts',
          where: "user_id = ? AND status = 'parked'",
          whereArgs: [cashierId],
        );
        expect(parkedShifts.length, 1);
        final parkedId = (parkedShifts.first['id'] as num).toInt();

        final closedById = await ShiftService.closeShiftById(
          repo,
          parkedId,
          notes: 'اعتماد إداري',
        );
        expect(closedById?.status, 'closed');
        expect(closedById?.notifiedAt, isNotEmpty);

        final shiftNotifs = await db.query(
          'notifications',
          where: "kind = 'shift_end' AND entity_id = ?",
          whereArgs: ['$parkedId'],
        );
        expect(shiftNotifs.length, 1);
        expect('${shiftNotifs.first['title']}', contains('كاشير 1'));

        // 4) مع notifyEvenIfEmpty: true يصدر الإشعار حتى لوردية فارغة
        final forcedEmpty = await ShiftService.closeCurrentShiftAndNotify(
          repo,
          notifyEvenIfEmpty: true,
        );
        expect(forcedEmpty?.notificationTitle, isNotEmpty);
      } finally {
        await disposeTestRepo(db, engine, tmp);
      }
    });

    test('توضيح COGS في PL، وترتيب topDebt، وعملات topActive وملخص PDF', () {
      const testCurrencies = <CurrencyDef>[
        CurrencyDef('YER', 'محلي', 'محلي', 0, 1),
        CurrencyDef('USD', 'دولار', '\$', 2, 530),
        CurrencyDef('SAR', 'سعودي', 'ر.س', 2, 140),
      ];
      final now = DateTime.utc(2026, 12, 10, 12, 0);
      final accounts = [
        Account(
          id: 1,
          name: 'مدين دولار',
          kind: AccountKind.customer,
          currency: 'USD',
          createdAt: now,
          updatedAt: now,
        ),
        Account(
          id: 2,
          name: 'مدين محلي',
          kind: AccountKind.customer,
          currency: 'YER',
          createdAt: now,
          updatedAt: now,
        ),
      ];
      final txs = [
        Tx(
          id: 10,
          accountId: 1,
          type: OpType.revenue,
          amount: 100,
          currency: 'USD',
          rate: 530,
          description: 'بيع نقدي',
          date: now,
          createdAt: now,
          updatedAt: now,
        ),
        Tx(
          id: 11,
          accountId: 2,
          type: OpType.expense,
          amount: 10000,
          currency: 'YER',
          rate: 1,
          description: 'مصروف تشغيل',
          date: now,
          createdAt: now,
          updatedAt: now,
        ),
      ];
      final data = ReportData(
        txs: txs,
        accounts: accounts,
        balances: const {1: 100.0, 2: 5000.0}, // 53,000 مقابل 5,000
        txCount: const {1: 4, 2: 2},
      );

      // PL يحافظ على صافي الربح/الخسارة في الفهرس 3 ويوضح عدم خصم COGS
      final pl = buildReport(
        ReportTab.pl,
        data,
        testCurrencies,
        PeriodUnit.month,
        defaultCurrency: 'YER',
      );
      expect(pl.summary[3], ('صافي الربح/الخسارة', Fmt.money(43000)));
      expect(
        pl.summary.any((e) => e.$2.contains('COGS')),
        isTrue,
      );
      expect(
        pl.rows.any((r) => r[0].contains('التشغيلي') && r[0].contains('COGS')),
        isTrue,
      );

      // topDebt يرتّب حسب القيمة المحوّلة: 100$ (53,000) قبل 5,000 محلي
      final topDebt = buildReport(
        ReportTab.topDebt,
        data,
        testCurrencies,
        PeriodUnit.month,
        defaultCurrency: 'YER',
      );
      expect(topDebt.rows.length, 2);
      expect(topDebt.rows[0][1], 'مدين دولار');
      expect(topDebt.rows[1][1], 'مدين محلي');
      expect(topDebt.summary.last.$2, Fmt.money(58000));

      // buildCardDetailTable(owedToUs) يرتب بالعملة المحولة أيضاً
      final cardDebt = buildCardDetailTable(
        ReportSummaryCard.owedToUs,
        data,
        testCurrencies,
        defaultCurrency: 'YER',
      );
      expect(cardDebt.rows[0][0], 'مدين دولار');

      // topActive يضم عمود العملة وملخص PDF لا يجمع العملات المختلطة جمعاً أعمى
      final topActive = buildReport(
        ReportTab.topActive,
        data,
        testCurrencies,
        PeriodUnit.month,
        defaultCurrency: 'YER',
      );
      expect(topActive.headers, const ['#', 'الحساب', 'عدد العمليات', 'الرصيد', 'العملة']);
      expect(topActive.rows[0][4], '\$');
      expect(topActive.rows[1][4], 'محلي');

      final pdfSumConverted = buildPdfReportSummary(
        ReportTab.topActive,
        topActive,
        currencies: testCurrencies,
        defaultCurrency: 'YER',
      );
      expect(pdfSumConverted.last.$2, Fmt.money(58000));

      final pdfSumFallback = buildPdfReportSummary(
        ReportTab.topActive,
        topActive,
      );
      expect(pdfSumFallback.last.$2, 'متعدد العملات');
    });
  });

  group('P2-2: إخفاء جميع الوسوم الداخلية في العرض والمشاركة والطباعة دون تعديل القاعدة', () {
    const all10Tags =
        '[PAY_CHANNEL:cash] [PURCHASE_MODE:credit] [PURCHASE_PAID:100] '
        '[#pur:11] [#ret:12] [#pur_pay:13] [#sale_pay:14] '
        '[ORIG_TX:15] [TRANSFER_TO:16] [TRANSFER_RATE:530]';

    test('Fmt.stripInternalTags و ReceiptData و TxShare و voucherText و التقارير', () async {
      final cleaned = Fmt.stripInternalTags(
        'سداد فاتورة $all10Tags\n[#sale_pay:99]\nملاحظة عميل واضحة',
      );
      expect(cleaned, 'سداد فاتورة\nملاحظة عميل واضحة');
      expect(cleaned.contains('['), isFalse);

      final (db, repo, engine, tmp) = await openTestRepo('strip_tags');
      try {
        final now = DateTime.now();
        final accId = await repo.saveAccount(Account(
          name: 'عميل الوسوم',
          kind: AccountKind.customer,
          currency: 'YER',
          notifyChannel: 'none',
          createdAt: now,
          updatedAt: now,
        ));
        final acc = (await repo.account(accId))!;
        const rawDesc = 'مبيع بضاعة $all10Tags';
        const rawNotes = '[#sale_pay:88]\nملاحظة ظاهرة $all10Tags';
        final txId = await repo.saveTx(Tx(
          accountId: accId,
          accountKind: AccountKind.customer,
          type: OpType.debit,
          docKind: 'sale',
          amount: 3000,
          currency: 'YER',
          description: rawDesc,
          notes: rawNotes,
          date: now,
          createdAt: now,
          updatedAt: now,
        ));
        final savedTx = (await repo.transactions()).firstWhere((t) => t.id == txId);

        // القيم المخزنة في SQLite لم تتغير إطلاقاً
        expect(savedTx.description, rawDesc);
        expect(savedTx.notes, rawNotes);

        final receiptTx = ReceiptData.fromTx(
          tx: savedTx,
          account: acc,
          currency: kDefaultCurrencies.first,
          settings: const {},
        );
        expect(receiptTx.statement, 'مبيع بضاعة');
        expect(receiptTx.notes, 'ملاحظة ظاهرة');

        final voucher = Voucher(
          id: 5,
          number: 'V-005',
          kind: VoucherKind.receipt,
          accountId: accId,
          amount: 1200,
          currency: 'YER',
          statement: 'دفعة عميل $all10Tags',
          notes: rawNotes,
          date: now,
          createdAt: now,
          updatedAt: now,
        );
        final receiptV = ReceiptData.fromVoucher(
          v: voucher,
          account: acc,
          currency: kDefaultCurrencies.first,
          settings: const {},
        );
        expect(receiptV.statement, 'دفعة عميل');
        expect(receiptV.notes, 'ملاحظة ظاهرة');

        final vText = voucherText(
          v: voucher,
          account: acc,
          currency: kDefaultCurrencies.first,
          orgName: 'متجر التجربة',
        );
        expect(vText.contains('['), isFalse);
        expect(vText, contains('مقابل: دفعة عميل'));

        final shareCaption = await TxShare.caption(
          repo: repo,
          tx: savedTx,
          account: acc,
        );
        expect(shareCaption.contains('['), isFalse);
        expect(shareCaption, contains('مبيع بضاعة'));
        expect(shareCaption, contains('ملاحظة ظاهرة'));

        final reportData = ReportData(
          txs: [savedTx],
          accounts: [acc],
          balances: {accId: 3000},
          txCount: {accId: 1},
        );
        final detail = buildReport(
          ReportTab.detail,
          reportData,
          kDefaultCurrencies,
          PeriodUnit.month,
        );
        expect(detail.rows.first[3], 'مبيع بضاعة');

        final cardSales = buildCardDetailTable(
          ReportSummaryCard.sales,
          reportData,
          kDefaultCurrencies,
        );
        expect(cardSales.rows.first[3], 'مبيع بضاعة');
      } finally {
        await disposeTestRepo(db, engine, tmp);
      }
    });

    testWidgets('ItemStockHistoryScreen يخفي الوسوم الداخلية من ملاحظات الحركة', (tester) async {
      final now = DateTime.now();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            stockMoveHistoryProvider(1).overrideWith(
              (ref) async => [
                StockHistoryEntry(
                  kind: StockKind.purchase,
                  quantity: 5,
                  date: now,
                  runningQty: 5,
                  notes: 'توريد مخزني [#pur:42] [PURCHASE_MODE:credit] [PAY_CHANNEL:cash]',
                  deviceName: 'الجهاز الرئيسي',
                ),
              ],
            ),
          ],
          child: MaterialApp(
            locale: const Locale('ar'),
            supportedLocales: const [Locale('ar')],
            localizationsDelegates: const [
              GlobalMaterialLocalizations.delegate,
              GlobalWidgetsLocalizations.delegate,
              GlobalCupertinoLocalizations.delegate,
            ],
            theme: AppTheme.light(),
            home: const ItemStockHistoryScreen(
              itemId: 1,
              itemName: 'صنف اختبار',
              currentQty: 5,
              unit: 'قطعة',
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('توريد مخزني'), findsOneWidget);
      expect(find.textContaining('[#pur:'), findsNothing);
      expect(find.textContaining('[PURCHASE_MODE:'), findsNothing);
      expect(find.textContaining('[PAY_CHANNEL:'), findsNothing);
    });
  });

  group('P2-3: تطابق ملفات الإصدار ونظافة AndroidManifest', () {
    test('version.json و public/version.json يطابقان pubspec.yaml وملف AndroidManifest خالٍ من LAN', () {
      final pubspec = File('pubspec.yaml').readAsStringSync();
      final verMatch = RegExp(r'^version:\s*(\S+)', multiLine: true).firstMatch(pubspec);
      expect(verMatch, isNotNull);
      final pubVer = verMatch!.group(1)!;
      final expectedDir = pubVer.replaceFirst('+', '-');

      for (final path in ['version.json', 'public/version.json']) {
        final jsonMap = jsonDecode(File(path).readAsStringSync()) as Map<String, dynamic>;
        expect(jsonMap['version'], pubVer, reason: '$path version mismatch');
        expect(
          '${jsonMap['download_url']}',
          contains('Almohaseb-Plus-arm64.apk'),
        );
        final mirror = jsonMap['downloadsMirror'] as Map<String, dynamic>;
        expect('${mirror['android']}', contains('/releases/$expectedDir/'));
      }

      final manifest = File('android/app/src/main/AndroidManifest.xml').readAsStringSync();
      expect(manifest.contains('مزامنة LAN'), isFalse);
      expect(
        manifest.contains('<uses-permission android:name="android.permission.INTERNET"/>'),
        isTrue,
      );
      expect(
        manifest.contains('<uses-permission android:name="android.permission.SCHEDULE_EXACT_ALARM"/>'),
        isTrue,
      );
      // تعطيل Impeller على أندرويد يمنع تراكب/تمدد خطوط إطارات البطاقات والنوافذ (drawDRRect)
      expect(
        RegExp(
          r'<meta-data[^>]*android:name="io\.flutter\.embedding\.android\.EnableImpeller"[^>]*android:value="false"',
          multiLine: true,
        ).hasMatch(manifest),
        isTrue,
        reason: 'يجب إبقاء EnableImpeller=false داخل AndroidManifest.xml لمنع تشوّه الإطارات على أندرويد',
      );
    });
  });
}
