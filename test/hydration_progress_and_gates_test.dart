import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/sync/cloud_write_guard.dart';
import 'package:nexora_app/data/sync/hydration_progress.dart';
import 'package:nexora_app/ui/workspace_hydration_dialog.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  group('HydrationProgressController', () {
    test('initializes owner vs member headlines and enforces monotonic progress', () {
      final owner = HydrationProgressController(isMemberFlow: false);
      expect(owner.value.headline, 'تم تسجيل الدخول بنجاح');
      expect(owner.value.percent, 8);

      owner.setDownloading(percent: 45, bytesReceived: 204800, bytesTotal: 512000);
      expect(owner.value.percent, 45);

      // Should not regress percent during active flow
      owner.setCheckingCloud();
      expect(owner.value.percent, 45);

      owner.setVerified(countsSummary: '63 حساب · 485 عملية');
      expect(owner.value.phase, HydrationPhase.verified);
      expect(owner.value.percent, 100);
      expect(owner.value.countsSummary, '63 حساب · 485 عملية');
      owner.dispose();

      final member = HydrationProgressController(isMemberFlow: true);
      expect(member.value.headline, 'تم التحقق والانضمام بنجاح');
      member.setFailed(message: 'انقطع الاتصال');
      expect(member.value.phase, HydrationPhase.failed);
      expect(member.value.error, 'انقطع الاتصال');
      member.dispose();
    });

    test('formatCountsSummary formats actual record counts cleanly', () {
      final summary = HydrationProgressController.formatCountsSummary({
        'accounts': [1, 2, 3],
        'transactions': [1, 2, 3, 4],
        'items': [1],
        'currencies': [1, 2, 3],
      });
      expect(summary, contains('3 حساب'));
      expect(summary, contains('4 عملية'));
      expect(summary, contains('1 صنف'));
      expect(summary, contains('3 عملات'));
    });
  });

  group('CloudWriteGuard guest/owner/hydration/pre-restore gates', () {
    const richCloud = CloudDatasetCounts(
      accounts: 63,
      transactions: 485,
      vouchers: 10,
      items: 50,
      currencies: 3,
    );

    test('blocks guest, unauthenticated owner, and unhydrated devices', () {
      expect(
        CloudWriteGuard.evaluateOverwriteGuard(
          local: richCloud,
          remote: richCloud,
          isGuestOrStandalone: true,
        ).reasonCode,
        'guest_mode_write_blocked',
      );
      expect(
        CloudWriteGuard.evaluateOverwriteGuard(
          local: richCloud,
          remote: richCloud,
          isOwnerAuthenticated: false,
        ).reasonCode,
        'owner_auth_required',
      );
      expect(
        CloudWriteGuard.evaluateOverwriteGuard(
          local: richCloud,
          remote: richCloud,
          isHydratedVerified: false,
        ).reasonCode,
        'workspace_not_hydrated',
      );
      expect(
        CloudWriteGuard.evaluateOverwriteGuard(
          local: richCloud,
          remote: richCloud,
          isGuestOrStandalone: false,
          isOwnerAuthenticated: true,
          isHydratedVerified: true,
        ).allowed,
        isTrue,
      );
    });

    test('evaluatePreRestoreGuard blocks empty, missing-currency, incomplete, and older backups', () {
      expect(
        CloudWriteGuard.evaluatePreRestoreGuard(
          backup: const CloudDatasetCounts(),
          cloud: richCloud,
        ).reasonCode,
        'restore_empty_over_cloud',
      );
      expect(
        CloudWriteGuard.evaluatePreRestoreGuard(
          backup: const CloudDatasetCounts(accounts: 63, transactions: 485, currencies: 0),
          cloud: richCloud,
        ).reasonCode,
        'restore_missing_currencies',
      );
      expect(
        CloudWriteGuard.evaluatePreRestoreGuard(
          backup: const CloudDatasetCounts(accounts: 12, transactions: 31, currencies: 3),
          cloud: richCloud,
          confirmedOutdated: false,
          isOwnerAuthenticated: true,
        ).reasonCode,
        'restore_incomplete_over_cloud',
      );
      expect(
        CloudWriteGuard.evaluatePreRestoreGuard(
          backup: richCloud,
          cloud: richCloud,
          backupLastTx: DateTime(2026, 12, 20),
          cloudLastTx: DateTime(2026, 12, 28),
          confirmedOutdated: false,
        ).reasonCode,
        'restore_older_than_cloud',
      );
      expect(
        CloudWriteGuard.evaluatePreRestoreGuard(
          backup: const CloudDatasetCounts(accounts: 12, transactions: 31, currencies: 3),
          cloud: richCloud,
          confirmedOutdated: true,
          isOwnerAuthenticated: true,
        ).allowed,
        isTrue,
      );
    });
  });

  group('HydrationStateStore persistence', () {
    late Directory tmp;
    late Database db;
    late Repo repo;

    setUp(() async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      tmp = await Directory.systemTemp.createTemp('nexora_hydration_state_');
      db = await databaseFactory.openDatabase('${tmp.path}/test.db');
      await AppDatabase.createSchema(db);
      repo = Repo(databaseProvider: () async => db);
      await repo.initSyncInfra();
    });

    tearDown(() async {
      await db.close();
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });

    test('persists hydrating -> verified transitions and blocks unhydrated writes', () async {
      final ws = repo.requireWorkspaceId;
      // Legacy unset workspace with empty local DB is NOT write-safe
      expect(
        await HydrationStateStore.isWriteSafeHydrated(
          repo,
          workspaceId: ws,
          localCoreRecords: 0,
          localCurrencies: 0,
        ),
        isFalse,
      );
      // Legacy unset workspace with populated DB & currencies IS write-safe
      expect(
        await HydrationStateStore.isWriteSafeHydrated(
          repo,
          workspaceId: ws,
          localCoreRecords: 20,
          localCurrencies: 3,
        ),
        isTrue,
      );

      await HydrationStateStore.markHydrating(repo, workspaceId: ws);
      expect(
        await HydrationStateStore.isWriteSafeHydrated(
          repo,
          workspaceId: ws,
          localCoreRecords: 20,
          localCurrencies: 3,
        ),
        isFalse,
      );

      await HydrationStateStore.markVerified(repo, workspaceId: ws);
      expect(
        await HydrationStateStore.isWriteSafeHydrated(
          repo,
          workspaceId: ws,
          localCoreRecords: 20,
          localCurrencies: 3,
        ),
        isTrue,
      );
    });
  });

  group('WorkspaceHydrationDialog widget', () {
    testWidgets('shows login success, live percentage, counts summary, and retry on failure', (tester) async {
      final ctrl = HydrationProgressController(isMemberFlow: false);
      var retried = false;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: WorkspaceHydrationDialog(
              controller: ctrl,
              workspaceLabel: 'مركز المصطفى',
              onRetry: () => retried = true,
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.text('تم تسجيل الدخول بنجاح'), findsOneWidget);
      expect(find.text('مركز المصطفى'), findsOneWidget);
      expect(find.text('8%'), findsOneWidget);

      ctrl.setDownloading(
        percent: 52,
        bytesReceived: 256 * 1024,
        bytesTotal: 512 * 1024,
      );
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('52%'), findsOneWidget);
      expect(find.text('256 KB / 512 KB'), findsOneWidget);

      ctrl.setApplying(percent: 78, countsSummary: '63 حساب · 485 عملية');
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('78%'), findsOneWidget);
      expect(find.text('63 حساب · 485 عملية'), findsOneWidget);

      ctrl.setFailed(message: 'تعذّر الاتصال بالسحابة');
      await tester.pump();
      expect(find.text('تعذّر إكمال تحميل بيانات المنشأة'), findsOneWidget);
      expect(find.text('إعادة المحاولة'), findsOneWidget);
      await tester.tap(find.text('إعادة المحاولة'));
      expect(retried, isTrue);

      ctrl.dispose();
    });
  });
}
