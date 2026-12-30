import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:nexora_app/core/accounting.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/core/sfx.dart';
import 'package:nexora_app/core/theme.dart';
import 'package:nexora_app/data/daily_harvest_service.dart';
import 'package:nexora_app/data/providers.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/ui/users_screen.dart';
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
    tmp = await Directory.systemTemp.createTemp('nexora_batch5_done_');
    db = await databaseFactory.openDatabase(
      '${tmp.path}/test_batch5.db',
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

  test('AccountKind.general label is shortened to عام', () {
    expect(AccountKind.general.label, 'عام');
  });

  test('DailyHarvestService.evaluate computes real employeeBreakdown', () async {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day, 12, 0);
    final custId = await repo.saveAccount(
      Account(
        name: 'عميل الحصاد',
        kind: AccountKind.customer,
        createdAt: today,
        updatedAt: today,
      ),
    );
    await repo.saveTx(
      Tx(
        accountId: custId,
        accountKind: AccountKind.customer,
        type: OpType.revenue,
        amount: 3000,
        currency: 'YER',
        docKind: 'sale',
        cashierName: 'أحمد',
        description: 'بيع أحمد',
        date: today,
        createdAt: today,
        updatedAt: today,
      ),
    );
    await repo.saveTx(
      Tx(
        accountId: custId,
        accountKind: AccountKind.customer,
        type: OpType.revenue,
        amount: 7500,
        currency: 'YER',
        docKind: 'sale',
        cashierName: 'سالم',
        description: 'بيع سالم',
        date: today,
        createdAt: today,
        updatedAt: today,
      ),
    );

    final summary = await DailyHarvestService.evaluate(
      repo,
      date: today,
      isManagerOverride: true,
    );
    expect(summary.shouldShow, isTrue);
    expect(summary.employeeBreakdown.length, 2);
    expect(summary.employeeBreakdown[0].name, 'سالم');
    expect(summary.employeeBreakdown[0].netSales, closeTo(7500.0, 1e-6));
    expect(summary.employeeBreakdown[0].invoiceCount, 1);
    expect(summary.employeeBreakdown[1].name, 'أحمد');
    expect(summary.employeeBreakdown[1].netSales, closeTo(3000.0, 1e-6));
    expect(summary.employeeBreakdown[1].invoiceCount, 1);
  });

  testWidgets('showEmployeeBreakdownDialog renders real breakdown rows', (tester) async {
    const summary = DailyHarvestSummary(
      dateKey: '2026-12-29',
      isManager: true,
      itemsCount: 5,
      totalSales: 10500,
      previousDaySales: 5000,
      invoiceCount: 3,
      currencySymbol: 'ر.ي',
      currencyDecimals: 0,
      level: DailyHarvestLevel.high,
      title: 'إجمالي مبيعاتك اليومية',
      message: 'أداء ممتاز',
      employeeBreakdown: [
        DailyHarvestEmployeeBreakdown(
          name: 'سالم',
          netSales: 7500,
          invoiceCount: 2,
          returnCount: 1,
        ),
        DailyHarvestEmployeeBreakdown(
          name: 'أحمد',
          netSales: 3000,
          invoiceCount: 1,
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

    expect(
      find.byKey(const ValueKey('harvest_employee_breakdown_dialog')),
      findsOneWidget,
    );
    expect(find.text('سالم'), findsOneWidget);
    expect(find.text('أحمد'), findsOneWidget);
    expect(find.textContaining('2 فاتورة بيع • 1 مرتجع'), findsOneWidget);
  });

  testWidgets('UsersScreen hides سجل الورديات tab for member devices', (tester) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          repoProvider.overrideWithValue(repo),
          workspaceModeProvider.overrideWith((ref) async => 'member'),
          isOwnerProvider.overrideWith((ref) async => false),
          isVisitModeProvider.overrideWith((ref) => false),
          currentUserProvider.overrideWith((ref) async => null),
          activeShiftOperatorProvider.overrideWith((ref) async => null),
          activeShiftProvider.overrideWith((ref) async => null),
          deviceUsersProvider.overrideWith((ref) async => const <AppUser>[]),
          settingsProvider.overrideWith((ref) async => const <String, String>{}),
          ownDeviceNameProvider.overrideWith((ref) async => 'Member Phone'),
          currenciesProvider.overrideWith((ref) async => kDefaultCurrencies),
          shiftsHistoryProvider.overrideWith((ref) async => const <WorkShift>[]),
        ],
        child: MaterialApp(
          locale: const Locale('ar'),
          supportedLocales: const [Locale('ar')],
          localizationsDelegates: GlobalMaterialLocalizations.delegates,
          theme: AppTheme.light(),
          home: const Directionality(
            textDirection: TextDirection.rtl,
            child: UsersScreen(),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 120)));
    await tester.pumpAndSettle();

    expect(find.text('سجل الورديات'), findsNothing);
    expect(find.byType(TabBar), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 2));
  });
}
