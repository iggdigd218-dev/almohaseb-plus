// اختبارات وحدة وواجهة PR-B — v3.99.20+435:
// - منع مضاعفة الكميات المقترحة (4→8, 3→6, 6→12, 8→16) بسبب تكرار قيود الافتتاحي أو المخزن الرئيسي.
// - مطابقة انتقائية عبر selectedItemIds + عدم تعديل غير المحدد + استدعاء onBeforeApply قبل الكتابة.
// - حوار المراجعة الانتقائية InventoryReconcileDialog (غير محدد افتراضياً، بحث، أزرار سريعة، شارة الخطر).
// - التأكد من عدم اعتبار expires_at = 0 لخطة فردية نشطة اشتراك مدى الحياة.

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/diagnostic_logger.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/sync/apply_remote.dart';
import 'package:nexora_app/data/sync/cloud_control_service.dart';
import 'package:nexora_app/data/sync/inventory_reconcile_guard.dart';
import 'package:nexora_app/data/sync/stock_ledger_engine.dart';
import 'package:nexora_app/ui/dialogs/inventory_reconcile_dialog.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  const wsId = 'WS-PR-B';
  late Directory tmp;
  late Database db;
  late Repo repo;

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    DiagnosticLogger.instance.clearForTest();
    DiagnosticLogger.instance.debugSink = (_) {};
    tmp = await Directory.systemTemp.createTemp('nexora_pr_b_');
    db = await databaseFactory.openDatabase(
      '${tmp.path}/app.db',
      options: OpenDatabaseOptions(
        onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON'),
      ),
    );
    await AppDatabase.createSchema(db);
    repo = Repo(databaseProvider: () async => db);
    await repo.initSyncInfra();
    await db.delete('workspaces');
    final now = DateTime.now().toIso8601String();
    await db.insert('workspaces', {
      'id': wsId,
      'name': 'منشأة اختبار PR-B',
      'created_at': now,
      'updated_at': now,
    });
    await repo.setSetting('sync.workspaceId', wsId);
    await repo.setSetting('account.type', 'individual');
    await repo.refreshWorkspaceId();
  });

  tearDown(() async {
    DiagnosticLogger.instance.debugSink = null;
    await db.close();
    await tmp.delete(recursive: true);
  });

  group('StockLedgerFoldResult.deduplicateOpeningMoves', () {
    test('يزيل تكرار قيود الافتتاحي (النظام/backfill/move_uid/warehouse_id=null) ويمنع 4→8', () {
      const baseMs = 1700000000000;
      final res = StockLedgerFoldResult.foldPair([
        const StockLedgerMoveRecord(
          id: 1,
          itemId: 10,
          warehouseId: 1,
          kind: StockKind.opening,
          quantity: 4,
          moveUid: 'opening_init_10',
          notes: 'رصيد افتتاحي عند إنشاء الصنف',
          dateMs: baseMs,
          createdAtMs: baseMs,
        ),
        const StockLedgerMoveRecord(
          id: 2,
          itemId: 10,
          warehouseId: 1,
          kind: StockKind.opening,
          quantity: 4,
          moveUid: 'opening_backfill_10',
          notes: 'استكمال قيد رصيد افتتاحي',
          dateMs: baseMs + 1000,
          createdAtMs: baseMs + 1000,
        ),
        const StockLedgerMoveRecord(
          id: 3,
          itemId: 10,
          warehouseId: 1,
          kind: StockKind.opening,
          quantity: 4,
          moveUid: 'opening_init_10',
          notes: 'رصيد افتتاحي مكرر بنفس move_uid',
          dateMs: baseMs + 2000,
          createdAtMs: baseMs + 2000,
        ),
        const StockLedgerMoveRecord(
          id: 4,
          itemId: 10,
          warehouseId: null,
          kind: StockKind.opening,
          quantity: 4,
          notes: 'رصيد افتتاحي عند إنشاء الصنف',
          dateMs: baseMs - 500,
          createdAtMs: baseMs - 500,
        ),
      ]);

      expect(res.balanceQty, closeTo(4.0, 0.0001));
      expect(res.openingQty, closeTo(4.0, 0.0001));
      expect(res.duplicateOpeningsSkipped, 3);
    });

    test('يبقي قيود الافتتاحي الحقيقية لمخازن فرعية مستقلة', () {
      const baseMs = 1700000000000;
      final res = StockLedgerFoldResult.foldPair([
        const StockLedgerMoveRecord(
          id: 1,
          itemId: 11,
          warehouseId: 1,
          kind: StockKind.opening,
          quantity: 4,
          moveUid: 'op_wh1',
          notes: 'رصيد افتتاحي عند إنشاء الصنف',
          dateMs: baseMs,
        ),
        const StockLedgerMoveRecord(
          id: 2,
          itemId: 11,
          warehouseId: 2,
          kind: StockKind.opening,
          quantity: 6,
          moveUid: 'op_wh2',
          notes: 'رصيد افتتاحي عند إنشاء الصنف',
          dateMs: baseMs,
        ),
      ]);

      expect(res.balanceQty, closeTo(10.0, 0.0001));
      expect(res.duplicateOpeningsSkipped, 0);
    });
  });

  group('WarehouseStockDedupResult.deduplicate', () {
    test('يزيل تكرار warehouse_id ويحتفظ بالأحدث، ويزيل تكرار المخزن الرئيسي المتطابق', () {
      final result = WarehouseStockDedupResult.deduplicate([
        {
          'id': 1,
          'warehouse_id': 1,
          'quantity': 3.0,
          'updated_at': '2026-01-01T10:00:00Z',
          'is_default': 1,
        },
        {
          'id': 2,
          'warehouse_id': 1,
          'quantity': 4.0,
          'updated_at': '2026-01-02T10:00:00Z',
          'is_default': 1,
        },
        {
          'id': 3,
          'warehouse_id': 2,
          'quantity': 4.0,
          'updated_at': '2026-01-02T11:00:00Z',
          'is_default': 1,
        },
      ]);

      expect(result.hadDuplicates, isTrue);
      expect(result.duplicateWhRowCount, 1);
      expect(result.duplicateDefaultWhCount, 1);
      expect(result.droppedWarehouseIds, contains(2));
      expect(result.rows.length, 1);
      expect((result.rows.first['quantity'] as num).toDouble(), closeTo(4.0, 0.0001));
    });
  });

  group('SQLite previewInventoryReconciliation & selective reconcileInventory', () {
    test('لا يضاعف الكميات المقترحة (4→8, 3→6, 6→12, 8→16) مع تكرار الافتتاحي والمخزن الرئيسي', () async {
      final now = DateTime.now().toIso8601String();
      final wh1 = await db.insert('warehouses', {
        'workspace_id': wsId,
        'name': 'المخزن الرئيسي',
        'is_default': 1,
        'created_at': now,
        'updated_at': now,
      });
      final wh2 = await db.insert('warehouses', {
        'workspace_id': wsId,
        'name': 'المخزن الرئيسي (مكرر)',
        'is_default': 1,
        'created_at': now,
        'updated_at': now,
      });

      final cases = <(String, double)>[
        ('صنف أ', 4.0),
        ('صنف ب', 3.0),
        ('صنف ج', 6.0),
        ('صنف د', 8.0),
      ];

      for (final (name, qty) in cases) {
        final itemId = await db.insert('items', {
          'workspace_id': wsId,
          'name': name,
          'unit': 'حبة',
          'quantity': qty,
          'created_at': now,
          'updated_at': now,
        });
        await db.insert('warehouse_stocks', {
          'workspace_id': wsId,
          'warehouse_id': wh1,
          'item_id': itemId,
          'quantity': qty,
          'updated_at': now,
        });
        await db.insert('warehouse_stocks', {
          'workspace_id': wsId,
          'warehouse_id': wh2,
          'item_id': itemId,
          'quantity': qty,
          'updated_at': now,
        });
        // قيدا افتتاحي مكرران بمعرّفات مختلفة عبر مخزنين رئيسيين مكررين
        await db.insert('stock_moves', {
          'workspace_id': wsId,
          'item_id': itemId,
          'warehouse_id': wh1,
          'kind': 'opening',
          'quantity': qty,
          'move_uid': 'op_a_$itemId',
          'notes': 'رصيد افتتاحي عند إنشاء الصنف',
          'date': now,
          'created_at': now,
        });
        await db.insert('stock_moves', {
          'workspace_id': wsId,
          'item_id': itemId,
          'warehouse_id': wh2,
          'kind': 'opening',
          'quantity': qty,
          'move_uid': 'op_b_$itemId',
          'notes': 'رصيد افتتاحي عند إنشاء الصنف',
          'date': now,
          'created_at': now,
        });
      }

      final preview = await ApplyRemoteOp.previewInventoryReconciliation(db);
      expect(preview, isEmpty);
    });

    test('reconcileInventory يطبّق ويسجّل المحدد فقط ويستدعي onBeforeApply قبل الكتابة', () async {
      final now = DateTime.now().toIso8601String();
      final wh1 = await db.insert('warehouses', {
        'workspace_id': wsId,
        'name': 'الرئيسي',
        'is_default': 1,
        'created_at': now,
        'updated_at': now,
      });

      final itemA = await db.insert('items', {
        'workspace_id': wsId,
        'name': 'أرز',
        'unit': 'كيس',
        'quantity': 10.0,
        'created_at': now,
        'updated_at': now,
      });
      await db.insert('stock_moves', {
        'workspace_id': wsId,
        'item_id': itemA,
        'warehouse_id': wh1,
        'kind': 'opening',
        'quantity': 4.0,
        'move_uid': 'op_itemA',
        'notes': 'رصيد افتتاحي عند إنشاء الصنف',
        'date': now,
        'created_at': now,
      });

      final itemB = await db.insert('items', {
        'workspace_id': wsId,
        'name': 'سكر',
        'unit': 'كيس',
        'quantity': 12.0,
        'created_at': now,
        'updated_at': now,
      });
      await db.insert('stock_moves', {
        'workspace_id': wsId,
        'item_id': itemB,
        'warehouse_id': wh1,
        'kind': 'opening',
        'quantity': 5.0,
        'move_uid': 'op_itemB',
        'notes': 'رصيد افتتاحي عند إنشاء الصنف',
        'date': now,
        'created_at': now,
      });

      // مجموعة فارغة → صفر تعديل وصفر استدعاء لـ onBeforeApply
      var snapshotCalled = false;
      final noneFixed = await repo.reconcileInventory(
        pushToCloud: true,
        managerApproved: true,
        selectedItemIds: const <int>{},
        onBeforeApply: () async {
          snapshotCalled = true;
        },
      );
      expect(noneFixed, 0);
      expect(snapshotCalled, isFalse);

      // تطبيق انتقائي على itemA فقط مع التحقق من أخذ لقطة الأمان قبل الكتابة
      double? qtyADuringSnapshot;
      final fixed = await repo.reconcileInventory(
        pushToCloud: true,
        managerApproved: true,
        selectedItemIds: {itemA},
        onBeforeApply: () async {
          snapshotCalled = true;
          final rows = await db.query('items', where: 'id = ?', whereArgs: [itemA]);
          qtyADuringSnapshot = (rows.first['quantity'] as num).toDouble();
        },
      );

      expect(snapshotCalled, isTrue);
      expect(qtyADuringSnapshot, closeTo(10.0, 0.0001));
      expect(fixed, 1);

      final rowA = (await db.query('items', where: 'id = ?', whereArgs: [itemA])).first;
      final rowB = (await db.query('items', where: 'id = ?', whereArgs: [itemB])).first;
      expect((rowA['quantity'] as num).toDouble(), closeTo(4.0, 0.0001));
      expect((rowB['quantity'] as num).toDouble(), closeTo(12.0, 0.0001));

      final itemOps = await db.query(
        'operations',
        where: "entity_type = 'item'",
      );
      expect(itemOps.length, 1);
      expect(itemOps.first['entity_id'], '$itemA');
    });
  });

  group('InventoryReconcileDialog & PR #153 polish', () {
    testWidgets('يبدأ غير محدد افتراضياً، يدعم البحث والأزرار السريعة واستثناء الخطرة وإرجاع المحدد',
        (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      Set<int>? dialogResult = const <int>{-1};
      const items = [
        InventoryReconcilePreviewItem(
          itemId: 1,
          itemName: 'حليب طازج',
          unit: 'علبة',
          currentQty: 5,
          proposedQty: 8,
          reason: 'الرصيد الافتتاحي + صافي حركات المخزون',
        ),
        InventoryReconcilePreviewItem(
          itemId: 2,
          itemName: 'زيت زيتون',
          unit: 'عبوة',
          currentQty: 4,
          proposedQty: 0,
          reason: 'طيّ حركات المخزون مع فواتير بيع/مرتجع غير مسجّلة كحركات',
        ),
        InventoryReconcilePreviewItem(
          itemId: 3,
          itemName: 'شاي أحمر',
          unit: 'علبة',
          currentQty: 7,
          proposedQty: 9,
          reason: 'مجموع أرصدة المخازن النشطة',
        ),
      ];

      await tester.pumpWidget(
        MaterialApp(
          home: Directionality(
            textDirection: TextDirection.rtl,
            child: Scaffold(
              body: Builder(
                builder: (ctx) => ElevatedButton(
                  onPressed: () async {
                    dialogResult = await InventoryReconcileDialog.show(
                      ctx,
                      preview: items,
                      isOwner: true,
                    );
                  },
                  child: const Text('فتح المعاينة'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('فتح المعاينة'));
      await tester.pumpAndSettle();

      // جميع الأصناف غير محددة افتراضياً وزر الاعتماد معطّل عند 0
      expect(find.text('اعتماد المحدد (0)'), findsOneWidget);
      final initialBtn = tester.widget<FilledButton>(
        find.widgetWithText(FilledButton, 'اعتماد المحدد (0)'),
      );
      expect(initialBtn.onPressed, isNull);
      expect(find.text('ينخفض لصفر/سالب'), findsOneWidget);

      // زر تحديد الكل
      await tester.tap(find.text('تحديد الكل'));
      await tester.pumpAndSettle();
      expect(find.text('اعتماد المحدد (3)'), findsOneWidget);

      // زر استثناء الخطرة يزيل الصنف الذي ينخفض لصفر
      await tester.tap(find.text('استثناء الخطرة'));
      await tester.pumpAndSettle();
      expect(find.text('اعتماد المحدد (2)'), findsOneWidget);

      // إلغاء التحديد يعود إلى 0
      await tester.tap(find.text('إلغاء التحديد'));
      await tester.pumpAndSettle();
      expect(find.text('اعتماد المحدد (0)'), findsOneWidget);

      // البحث + تحديد الظاهر فقط
      await tester.enterText(find.byType(TextField), 'حليب');
      await tester.pumpAndSettle();
      expect(find.text('حليب طازج (علبة)'), findsOneWidget);
      expect(find.text('شاي أحمر (علبة)'), findsNothing);

      await tester.tap(find.text('تحديد الكل'));
      await tester.pumpAndSettle();
      expect(find.text('اعتماد المحدد (1)'), findsOneWidget);

      // الاعتماد يعيد فقط {1}
      await tester.tap(find.text('اعتماد المحدد (1)'));
      await tester.pumpAndSettle();
      expect(dialogResult, equals({1}));
    });

    test('expires_at = 0 لخطة فردية نشطة لا يُعامل كاشتراك مدى الحياة', () {
      expect(
        CloudControlService.isSubscriptionLifetimeMap({
          'status': 'active',
          'plan_type': 'individual',
          'expires_at': 0,
        }),
        isFalse,
      );
      expect(
        CloudControlService.isSubscriptionLifetimeMap({
          'status': 'active',
          'plan_type': 'lifetime',
          'expires_at': 0,
        }),
        isTrue,
      );
    });
  });
}
