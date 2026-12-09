import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:nexora_app/core/accounting.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/core/sfx.dart';
import 'package:nexora_app/data/daily_harvest_service.dart';
import 'package:nexora_app/data/shift_service.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/ui/home_shell.dart';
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
    tmp = await Directory.systemTemp.createTemp('nexora_axis4_test_');
    db = await databaseFactory.openDatabase(
      '${tmp.path}/test_axis4.db',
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

  group('Axis 4: Daily Harvest & Shift Scheduling', () {
    test('computeNextTrigger and resolveTargetBusinessDay handle midnight 00:00 safely', () {
      final now = DateTime(2026, 6, 15, 14, 30);
      final next = DailyHarvestService.computeNextTrigger(now, hour: 0, minute: 0);
      expect(next.hour, 0);
      expect(next.minute, 0);
      expect(next.day, 16);

      final targetNight = DailyHarvestService.resolveTargetBusinessDay(
        DateTime(2026, 6, 16, 0, 15),
        hour: 0,
        minute: 0,
      );
      expect(targetNight, DateTime(2026, 6, 15));

      final targetDay = DailyHarvestService.resolveTargetBusinessDay(
        DateTime(2026, 6, 16, 1, 0),
        hour: 0,
        minute: 0,
      );
      expect(targetDay, DateTime(2026, 6, 15));
    });

    test('DailyHarvestConfig load and save roundtrip', () async {
      await DailyHarvestService.saveConfig(
        repo,
        dailyEnabled: true,
        dailyTime: '00:00',
        shiftEnabled: true,
        shiftDefaultEnd: '23:00',
      );
      final cfg = await DailyHarvestService.loadConfig(repo);
      expect(cfg.dailyEnabled, isTrue);
      expect(cfg.hour, 0);
      expect(cfg.minute, 0);
      expect(cfg.shiftEnabled, isTrue);
      expect(cfg.shiftDefaultHour, 23);
      expect(cfg.shiftDefaultMinute, 0);
      expect(cfg.formattedDailyTime, '00:00');
    });
  });

  group('Axis 4: Multi-User & Shift Lifecycle', () {
    test('ensureOpenShift and shift metrics computation work correctly', () async {
      final wsId = repo.requireWorkspaceId;
      const devId = 'dev_test_1';
      final u = AppUser(
        name: 'كاشير اختبار',
        role: UserRole.cashier,
        deviceId: devId,
        createdAt: DateTime.now(),
        updatedAt: DateTime.now(),
      );
      final uId = await repo.saveUser(u);
      final savedUser = await repo.userById(uId);

      final shift = await ShiftService.ensureOpenShift(
        db,
        workspaceId: wsId,
        deviceId: devId,
        user: savedUser!,
      );
      expect(shift.id, isNotNull);
      expect(shift.status, 'open');
      expect(shift.userId, savedUser.id);

      final metrics = await ShiftService.computeShiftMetrics(db, shift);
      expect(metrics.invoiceCount, 0);
      expect(metrics.netSales, 0.0);
    });
  });

  group('Axis 4: DrawerItems & System Menu Relocation', () {
    test('DrawerItems systemMenuScreens and drawerBodyScreens split correctly', () {
      final allowed = <AppScreen>[
        AppScreen.dashboard,
        AppScreen.pos,
        AppScreen.accounts,
        AppScreen.group,
        AppScreen.backup,
        AppScreen.trash,
        AppScreen.activity,
        AppScreen.settings,
      ];

      final systemScreens = DrawerItems.systemMenuScreens(
        allowed: allowed,
        allowGroup: true,
      );
      expect(systemScreens, containsAll([
        AppScreen.group,
        AppScreen.backup,
        AppScreen.trash,
        AppScreen.activity,
        AppScreen.settings,
      ]));

      final bodyScreens = DrawerItems.drawerBodyScreens(allowed);
      expect(bodyScreens, contains(AppScreen.pos));
      expect(bodyScreens, contains(AppScreen.accounts));
      expect(bodyScreens, isNot(contains(AppScreen.settings)));
      expect(bodyScreens, isNot(contains(AppScreen.backup)));
    });
  });
}
