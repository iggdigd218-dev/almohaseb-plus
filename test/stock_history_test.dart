import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/core/sfx.dart';
import 'package:nexora_app/core/theme.dart';
import 'package:nexora_app/data/providers.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/sync/device_id.dart';
import 'package:nexora_app/ui/item_stock_history.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  final now = DateTime(2026, 12, 6, 10, 0);

  Future<({Directory tmp, Database db, Repo repo})> openTestRepo(
    String prefix,
  ) async {
    Sfx.setMuted(true);
    SharedPreferences.setMockInitialValues({});
    final tmp = await Directory.systemTemp.createTemp(prefix);
    final db = await databaseFactory.openDatabase('${tmp.path}/hist.db');
    await AppDatabase.createSchema(db);

    final repo = Repo(databaseProvider: () async => db);
    await repo.setSetting('sync.deviceId', 'DEV-HIST-1');
    await setDeviceName(repo, 'كاشير الصالة');
    await repo.initSyncInfra();

    final nowIso = now.toIso8601String();
    await db.insert(
      'users',
      {
        'id': 1,
        'name': 'المدير العام',
        'role': 'admin',
        'permissions': '',
        'is_me': 1,
        'active': 1,
        'created_at': nowIso,
        'updated_at': nowIso,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await db.update(
      'devices',
      {'user_id': 1, 'is_owner': 1, 'name': 'كاشير الصالة'},
      where: 'id = ?',
      whereArgs: ['DEV-HIST-1'],
    );
    return (tmp: tmp, db: db, repo: repo);
  }

  group('Stock history repository logic', () {
    late Directory tmp;
    late Database db;
    late Repo repo;

    setUp(() async {
      final res = await openTestRepo('nexora_stock_hist_');
      tmp = res.tmp;
      db = res.db;
      repo = res.repo;
    });

    tearDown(() async {
      await db.close();
      await tmp.delete(recursive: true);
    });

    test(
      'addStockMove inside txn does not deadlock, records device_name, and computes exact opening/adjust/running balance',
      () async {
        final itemId = await repo.saveItem(
          Item(
            name: 'سكر أبيض',
            unit: 'كيس',
            buyPrice: 100,
            sellPrice: 120,
            quantity: 10,
            createdAt: now,
            updatedAt: now,
          ),
        );

        // 1) شراء +5 => الرصيد 15
        await repo.addStockMove(StockMove(
          itemId: itemId,
          kind: StockKind.purchase,
          quantity: 5,
          unitPrice: 100,
          date: now.add(const Duration(minutes: 1)),
          createdAt: now.add(const Duration(minutes: 1)),
        ));

        // 2) بيع -3 => الرصيد 12
        await repo.addStockMove(StockMove(
          itemId: itemId,
          kind: StockKind.sale,
          quantity: 3,
          unitPrice: 120,
          date: now.add(const Duration(minutes: 2)),
          createdAt: now.add(const Duration(minutes: 2)),
        ));

        // 3) جرد/تسوية بالخفض إلى 8 (الفارق الفعلي -4 وليس +8)
        await repo.addStockMove(StockMove(
          itemId: itemId,
          kind: StockKind.adjust,
          quantity: 8,
          notes: 'جرد فعلي',
          date: now.add(const Duration(minutes: 3)),
          createdAt: now.add(const Duration(minutes: 3)),
        ));

        // 4) مرتجع +2 => الرصيد 10
        await repo.addStockMove(StockMove(
          itemId: itemId,
          kind: StockKind.ret,
          quantity: 2,
          unitPrice: 120,
          date: now.add(const Duration(minutes: 4)),
          createdAt: now.add(const Duration(minutes: 4)),
        ));

        // 5) حركة محذوفة منطقياً (soft-deleted) يجب استبعادها من السجل والرصيد
        await db.insert('stock_moves', {
          'id': 999999,
          'workspace_id': 'default',
          'item_id': itemId,
          'kind': 'sale',
          'quantity': 50,
          'unit_price': 120,
          'notes': 'محذوفة',
          'date': now.add(const Duration(minutes: 5)).toIso8601String(),
          'deleted_at': now.add(const Duration(minutes: 6)).toIso8601String(),
          'created_at': now.add(const Duration(minutes: 5)).toIso8601String(),
        });

        final opRows = await db.query(
          'operations',
          where: "entity_type = 'stockMove'",
          orderBy: 'id ASC',
        );
        expect(opRows, hasLength(4));
        final firstPayload =
            jsonDecode('${opRows.first['payload']}') as Map<String, dynamic>;
        expect(firstPayload['device_name'], 'كاشير الصالة');

        final history = await repo.stockMoveHistory(itemId);
        expect(history, hasLength(5));

        expect(history[0].isOpening, isTrue);
        expect(history[0].quantity, 10);
        expect(history[0].runningQty, 10);
        expect(history[0].delta, 0);

        expect(history[1].kind, StockKind.purchase);
        expect(history[1].delta, 5);
        expect(history[1].runningQty, 15);
        expect(history[1].deviceName, 'كاشير الصالة');

        expect(history[2].kind, StockKind.sale);
        expect(history[2].delta, -3);
        expect(history[2].runningQty, 12);

        expect(history[3].kind, StockKind.adjust);
        expect(history[3].quantity, 8);
        expect(history[3].delta, -4);
        expect(history[3].runningQty, 8);

        expect(history[4].kind, StockKind.ret);
        expect(history[4].delta, 2);
        expect(history[4].runningQty, 10);
      },
    );

    test(
      'stockMoveHistory recovers opening qty when item create operation is absent',
      () async {
        final itemId = await repo.saveItem(
          Item(
            name: 'شاي أحمر',
            unit: 'علبة',
            quantity: 25,
            createdAt: now,
            updatedAt: now,
          ),
        );
        await db.delete(
          'operations',
          where: "entity_type = 'item' AND entity_id = ?",
          whereArgs: ['$itemId'],
        );

        final historyNoMoves = await repo.stockMoveHistory(itemId);
        expect(historyNoMoves, hasLength(1));
        expect(historyNoMoves.first.isOpening, isTrue);
        expect(historyNoMoves.first.runningQty, 25);

        await repo.addStockMove(StockMove(
          itemId: itemId,
          kind: StockKind.sale,
          quantity: 5,
          date: now.add(const Duration(minutes: 1)),
          createdAt: now.add(const Duration(minutes: 1)),
        ));
        await db.delete(
          'operations',
          where: "entity_type = 'item' AND entity_id = ?",
          whereArgs: ['$itemId'],
        );

        final historyWithMove = await repo.stockMoveHistory(itemId);
        expect(historyWithMove, hasLength(2));
        expect(historyWithMove[0].isOpening, isTrue);
        expect(historyWithMove[0].runningQty, 25);
        expect(historyWithMove[1].runningQty, 20);
      },
    );
  });

  testWidgets(
    'ItemStockHistoryScreen counts only real movements, shows empty state at 0 moves, and renders in dark mode',
    (tester) async {
      late Directory tmp;
      late Database db;
      late Repo repo;
      late int itemId;

      await tester.runAsync(() async {
        final res = await openTestRepo('nexora_stock_hist_ui_');
        tmp = res.tmp;
        db = res.db;
        repo = res.repo;
        itemId = await repo.saveItem(
          Item(
            name: 'أرز بسمتي',
            unit: 'كيلو',
            quantity: 12,
            createdAt: now,
            updatedAt: now,
          ),
        );
      });

      final container = ProviderContainer(
        overrides: [repoProvider.overrideWithValue(repo)],
      );

      try {
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: ItemStockHistoryScreen(
                itemId: itemId,
                itemName: 'أرز بسمتي',
                currentQty: 12,
                unit: 'كيلو',
              ),
            ),
          ),
        );

        await tester.runAsync(
          () => container.read(stockMoveHistoryProvider(itemId).future),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        expect(find.text('الكمية الافتتاحية'), findsNWidgets(2));
        expect(find.text('0'), findsOneWidget);
        expect(find.text('لا توجد حركات مسجلة'), findsOneWidget);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        container.dispose();
        await tester.runAsync(() async {
          await db.close();
          await tmp.delete(recursive: true);
        });
      }
    },
  );
}
