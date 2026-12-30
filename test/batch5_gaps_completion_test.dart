import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:nexora_app/core/accounting.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/core/sfx.dart';
import 'package:nexora_app/core/theme.dart';
import 'package:nexora_app/data/daily_harvest_service.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/shift_service.dart';
import 'package:nexora_app/ui/transactions_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory tmp;
  late Database db;
  late Repo repo;

  setUpAll(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    await initializeDateFormatting('ar');
    Sfx.setMuted(true);
    tmp = await Directory.systemTemp.createTemp('nexora_batch5_gaps_');
    db = await databaseFactory.openDatabase(
      '${tmp.path}/test_batch5_gaps.db',
      options: OpenDatabaseOptions(
        onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON'),
      ),
    );
    await AppDatabase.createSchema(db);
    await AppDatabase.migrateToV34(db);
    repo = Repo(databaseProvider: () async => db);
    await repo.initSyncInfra();
  });

  tearDownAll(() async {
    try {
      await db.close();
    } catch (_) {}
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  group('Batch 5 Gap 2: Cross-day shift auto-close guard', () {
    test('closes stale open and parked shifts from previous calendar days', () async {
      final wsId = repo.requireWorkspaceId;
      const devId = 'dev_crossday_1';
      final day1 = DateTime(2026, 12, 20, 9, 0);
      final day2 = DateTime(2026, 12, 21, 9, 0);

      final uId = await repo.saveUser(
        AppUser(
          name: 'كاشير المناوبة',
          role: UserRole.cashier,
          deviceId: devId,
          createdAt: day1,
          updatedAt: day1,
        ),
      );
      final user = (await repo.userById(uId))!;

      final first = await ShiftService.ensureOpenShift(
        db,
        workspaceId: wsId,
        deviceId: devId,
        user: user,
        nowOverride: day1,
      );
      expect(first.status, 'open');

      final second = await ShiftService.ensureOpenShift(
        db,
        workspaceId: wsId,
        deviceId: devId,
        user: user,
        nowOverride: day2,
      );
      expect(second.id, isNot(first.id));
      expect(second.status, 'open');

      final oldRow = (await db.query(
        'work_shifts',
        where: 'id = ?',
        whereArgs: [first.id],
      ))
          .first;
      expect(oldRow['status'], 'closed');
      expect('${oldRow['notes'] ?? ''}', contains('إغلاق تلقائي'));
      expect(oldRow['closed_at'], isNotNull);
    });
  });

  group('Batch 5 Gap 3: Smart Harvest upgrades', () {
    test('buildEncouragingCopy includes % delta, rotates templates, splits manager vs member', () {
      final m0 = DailyHarvestService.buildEncouragingCopy(
        totalSales: 12000,
        previousDaySales: 10000,
        invoiceCount: 4,
        formattedAmount: '12,000 ر.ي',
        isManager: true,
        daySeed: 0,
      );
      final m1 = DailyHarvestService.buildEncouragingCopy(
        totalSales: 12000,
        previousDaySales: 10000,
        invoiceCount: 4,
        formattedAmount: '12,000 ر.ي',
        isManager: true,
        daySeed: 1,
      );
      final mem0 = DailyHarvestService.buildEncouragingCopy(
        totalSales: 8000,
        previousDaySales: 10000,
        invoiceCount: 3,
        formattedAmount: '8,000 ر.ي',
        isManager: false,
        daySeed: 0,
      );

      expect(m0.$3, contains('+20%'));
      expect(m0.$3, isNot(equals(m1.$3)));
      expect(mem0.$3, contains('-20%'));
      expect(m0.$2, isNot(equals(mem0.$2)));
    });

    test('harvest chime assets exist in both raw and assets/audio and previewable includes harvest', () {
      expect(
        File('android/app/src/main/res/raw/sfx_harvest.wav').existsSync(),
        isTrue,
      );
      expect(File('assets/audio/sfx_harvest.wav').existsSync(), isTrue);
      final ids = Sfx.previewable().map((e) => e.$1).toList();
      expect(ids, contains('harvest'));
    });

    test('evaluatePeriodic is strictly manager-only and dedupes weekly/monthly/yearly', () async {
      final now = DateTime(2026, 12, 26, 10, 0); // Saturday
      final prevWeekSaleDate = DateTime(2026, 12, 22, 12, 0); // Inside Sat 19 -> Fri 25
      final custId = await repo.saveAccount(
        Account(
          name: 'عميل دوري',
          kind: AccountKind.customer,
          createdAt: prevWeekSaleDate,
          updatedAt: prevWeekSaleDate,
        ),
      );
      await repo.saveTx(
        Tx(
          accountId: custId,
          accountKind: AccountKind.customer,
          type: OpType.revenue,
          amount: 15000,
          currency: 'YER',
          docKind: 'sale',
          cashierName: 'خالد',
          reference: 'INV-W1',
          description: 'فاتورة أسبوعية',
          date: prevWeekSaleDate,
          createdAt: prevWeekSaleDate,
          updatedAt: prevWeekSaleDate,
        ),
      );

      // Member MUST receive null / empty
      final memberPeriodic = await DailyHarvestService.evaluatePeriodic(
        repo,
        period: HarvestPeriod.weekly,
        nowOverride: now,
        isManagerOverride: false,
      );
      expect(memberPeriodic, isNull);

      final managerWeekly = await DailyHarvestService.evaluatePeriodic(
        repo,
        period: HarvestPeriod.weekly,
        nowOverride: now,
        isManagerOverride: true,
      );
      expect(managerWeekly, isNotNull);
      expect(managerWeekly!.shouldShow, isTrue);
      expect(managerWeekly.totalSales, closeTo(15000, 1e-6));

      final firstRun = await DailyHarvestService.checkAndNotifyPeriodicIfDue(
        repo,
        nowOverride: now,
        isManagerOverride: true,
        emitSystemNotify: false,
      );
      expect(firstRun.any((e) => e.period == HarvestPeriod.weekly), isTrue);

      final secondRun = await DailyHarvestService.checkAndNotifyPeriodicIfDue(
        repo,
        nowOverride: now,
        isManagerOverride: true,
        emitSystemNotify: false,
      );
      expect(secondRun.any((e) => e.period == HarvestPeriod.weekly), isFalse);
    });

    testWidgets('employee breakdown row tap opens drill-down dialog with transactions', (tester) async {
      final now = DateTime(2026, 12, 29, 14, 30);
      final tx = Tx(
        id: 77,
        type: OpType.revenue,
        amount: 4500,
        currency: 'YER',
        docKind: 'sale',
        reference: 'INV-77',
        description: 'مبيعات نقدية',
        cashierName: 'فهد',
        date: now,
        createdAt: now,
        updatedAt: now,
      );
      final summary = DailyHarvestSummary(
        dateKey: '2026-12-29',
        isManager: true,
        itemsCount: 3,
        totalSales: 4500,
        previousDaySales: 4000,
        invoiceCount: 1,
        currencySymbol: 'ر.ي',
        currencyDecimals: 0,
        level: DailyHarvestLevel.high,
        title: 'إجمالي مبيعات المنشأة اليومية',
        message: 'اختبار',
        employeeBreakdown: [
          DailyHarvestEmployeeBreakdown(
            name: 'فهد',
            netSales: 4500,
            invoiceCount: 1,
            transactions: [tx],
          ),
        ],
      );

      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('ar'),
          supportedLocales: const [Locale('ar')],
          localizationsDelegates: GlobalMaterialLocalizations.delegates,
          theme: AppTheme.light(),
          home: Directionality(
            textDirection: TextDirection.rtl,
            child: Builder(
              builder: (ctx) => Scaffold(
                body: ElevatedButton(
                  onPressed: () =>
                      DailyHarvestService.showEmployeeBreakdownDialog(ctx, summary),
                  child: const Text('فتح'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('فتح'));
      await tester.pumpAndSettle();
      expect(find.text('فهد'), findsOneWidget);

      await tester.tap(find.text('فهد'));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('harvest_employee_tx_drilldown_dialog')),
        findsOneWidget,
      );
      expect(find.textContaining('INV-77'), findsOneWidget);
      expect(find.textContaining('4,500'), findsWidgets);
    });
  });

  group('Batch 5 Gap 4: Transactions day separators & presets', () {
    test('txDaySeparatorLabel returns اليوم, أمس, or formatted older date', () {
      final now = DateTime(2026, 12, 29, 15, 0);
      expect(txDaySeparatorLabel(DateTime(2026, 12, 29, 8, 0), now), 'اليوم');
      expect(txDaySeparatorLabel(DateTime(2026, 12, 28, 22, 0), now), 'أمس');
      final older = txDaySeparatorLabel(DateTime(2026, 12, 25, 10, 0), now);
      expect(older, isNot('اليوم'));
      expect(older, isNot('أمس'));
      expect(older, contains('25'));
    });

    test('rangeForTxPeriodPreset computes exact today/yesterday/weekly/monthly/yearly ranges', () {
      final now = DateTime(2026, 12, 29, 14, 0);

      final today = rangeForTxPeriodPreset(TxPeriodPreset.today, now);
      expect(today.from, DateTime(2026, 12, 29));
      expect(today.to, DateTime(2026, 12, 29, 23, 59, 59));

      final yesterday = rangeForTxPeriodPreset(TxPeriodPreset.yesterday, now);
      expect(yesterday.from, DateTime(2026, 12, 28));
      expect(yesterday.to, DateTime(2026, 12, 28, 23, 59, 59));

      final weekly = rangeForTxPeriodPreset(TxPeriodPreset.weekly, now);
      expect(weekly.from, DateTime(2026, 12, 23));
      expect(weekly.to, DateTime(2026, 12, 29, 23, 59, 59));

      final monthly = rangeForTxPeriodPreset(TxPeriodPreset.monthly, now);
      expect(monthly.from, DateTime(2026, 12, 1));
      expect(monthly.to, DateTime(2026, 12, 31, 23, 59, 59));

      final yearly = rangeForTxPeriodPreset(TxPeriodPreset.yearly, now);
      expect(yearly.from, DateTime(2026, 1, 1));
      expect(yearly.to, DateTime(2026, 12, 31, 23, 59, 59));

      final all = rangeForTxPeriodPreset(TxPeriodPreset.all, now);
      expect(all.from, isNull);
      expect(all.to, isNull);
    });
  });
}
