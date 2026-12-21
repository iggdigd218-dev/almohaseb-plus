// اختبارات المرحلة 2: دفتر أستاذ المخزون الموحّد غير القابل للتعديل (Append-Only) + طبقة WAC المنفصلة
// 1. معامل managerApproved في Repo.reconcileInventory افتراضه false ويحظر التعديل بلا اعتماد.
// 2. قيد opening الصريح عند الإنشاء + طيّ دفتر الأستاذ لكل (item_id, warehouse_id) دون ازدواجية.
// 3. حظر UPDATE / DELETE المباشر على stock_moves عبر مشغّلات SQLite (Triggers) والسماح فقط بـ runWithStockMoveResetAllowed.
// 4. deleteStockMove و deleteTx تُدرجان قيد reversal مرتبطاً بـ reverses_move_id وتمنعان العكس المزدوج.
// 5. فصل طبقة WAC (item_valuations) عن الرصيد الفعلي: البيع السالب أو التحويل المخزني لا يلوّث متوسط التكلفة، وحذف شراء يعيد WAC السابق بدقة.
// 6. دقة التقريب الصارمة (6 منازل للكميات و>=4 منازل للتكلفة).
// 7. التوافق العكسي الكامل مع عمليات almohaseb-v2 البعيدة (delete_ / restore / update) بدون كسر مشغّلات المنع.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/sync/apply_remote.dart';
import 'package:nexora_app/data/sync/conflict_resolver.dart';
import 'package:nexora_app/data/sync/operation.dart';
import 'package:nexora_app/data/sync/stock_ledger_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory tmp;
  late Database db;
  late Repo repo;
  final now = DateTime(2026, 12, 21, 14, 0, 0);

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('phase2_ledger_');
    db = await databaseFactory.openDatabase(
      '${tmp.path}/test.db',
      options: OpenDatabaseOptions(
        onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON'),
      ),
    );
    await AppDatabase.createSchema(db);

    repo = Repo(databaseProvider: () async => db);
    await repo.setSetting('sync.deviceId', 'DEV-OWNER');
    await repo.setSetting('cashbox.allowNegative', '1');
    await repo.initSyncInfra();

    final nowIso = now.toIso8601String();
    await db.insert(
      'users',
      {
        'id': 1,
        'name': 'المدير العام',
        'role': 'admin',
        'permissions': '',
        'active': 1,
        'is_me': 1,
        'created_at': nowIso,
        'updated_at': nowIso,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await db.insert(
      'devices',
      {
        'id': 'DEV-OWNER',
        'workspace_id': 'default',
        'name': 'جهاز المدير',
        'is_paired': 1,
        'is_owner': 1,
        'created_at': nowIso,
        'updated_at': nowIso,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await db.insert(
      'sync_meta',
      {'key': 'ownerDeviceId', 'value': 'DEV-OWNER'},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await db.insert(
      'sync_meta',
      {'key': 'workspaceMode', 'value': 'host'},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  });

  tearDown(() async {
    await db.close();
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  Future<double> qtyOf(int itemId) async {
    final r = await db.query(
      'items',
      columns: ['quantity'],
      where: 'id = ?',
      whereArgs: [itemId],
      limit: 1,
    );
    return (r.first['quantity'] as num).toDouble();
  }

  Future<double> buyPriceOf(int itemId) async {
    final r = await db.query(
      'items',
      columns: ['buy_price'],
      where: 'id = ?',
      whereArgs: [itemId],
      limit: 1,
    );
    return (r.first['buy_price'] as num).toDouble();
  }

  test('١ — reconcileInventory يعتمد managerApproved = false افتراضياً ولا يعدّل دون موافقة صريحة',
      () async {
    final itemId = await repo.saveItem(Item(
      name: 'زيت محرك',
      buyPrice: 100,
      sellPrice: 150,
      quantity: 40,
      createdAt: now,
      updatedAt: now,
    ));

    // إدراج فاتورة بيع قديمة غير مغطاة بحركة لصناعة فرق = 30
    final nowIso = now.toIso8601String();
    const txId = 55001;
    await db.insert('transactions', {
      'id': txId,
      'workspace_id': 'default',
      'type': 'revenue',
      'amount': 1500,
      'currency': 'YER',
      'date': nowIso,
      'created_at': nowIso,
      'updated_at': nowIso,
      'deleted_at': '',
      'status': 'done',
    });
    await db.insert('transaction_items', {
      'id': 55002,
      'workspace_id': 'default',
      'tx_id': txId,
      'item_id': itemId,
      'name': 'زيت محرك',
      'quantity': 10,
      'unit_price': 150,
      'total': 1500,
      'unit_factor': 1,
    });

    // استدعاء بدون تمرير managerApproved يجب أن يمتنع عن أي تعديل
    final blocked = await repo.reconcileInventory(pushToCloud: false);
    expect(blocked, 0);
    expect(await qtyOf(itemId), 40.0);

    // عند التمرير الصريح managerApproved: true يتم الإصلاح بدقة
    final applied = await repo.reconcileInventory(
      pushToCloud: false,
      managerApproved: true,
    );
    expect(applied, 1);
    expect(await qtyOf(itemId), 30.0);
  });

  test('٢ — قيد opening الصريح عند الإنشاء + عدم الازدواجية + بروتوكول المزامنة الانتقائي لكل منشأة',
      () async {
    final itemLegacyId = await repo.saveItem(Item(
      name: 'فلتر هواء',
      buyPrice: 25,
      sellPrice: 40,
      quantity: 12,
      createdAt: now,
      updatedAt: now,
    ));

    // التحقق من إدراج قيد opening في stock_moves
    final moves = await db.query(
      'stock_moves',
      where: "item_id = ? AND kind = 'opening'",
      whereArgs: [itemLegacyId],
    );
    expect(moves, hasLength(1));
    expect((moves.first['quantity'] as num).toDouble(), 12.0);
    expect((moves.first['unit_cost'] as num).toDouble(), 25.0);
    expect((moves.first['wac_after'] as num).toDouble(), 25.0);
    expect((moves.first['qty_after'] as num).toDouble(), 12.0);

    // في الوضع التوافقي الافتراضي، لا تُبث عملية stockMove مستقلة لقيد opening
    final legacyOpeningOps = await db.query(
      'operations',
      where: "entity_type = 'stockMove' AND payload LIKE '%opening%'",
    );
    expect(legacyOpeningOps, isEmpty);

    // بيع 3 حبات
    await repo.addStockMove(StockMove(
      itemId: itemLegacyId,
      quantity: 3,
      kind: StockKind.sale,
      unitPrice: 40,
      date: now,
      createdAt: now.add(const Duration(minutes: 1)),
    ));

    // معاينة المطابقة لا يجب أن تضاعف الافتتاحية (12 - 3 = 9 مطابق للرصيد الفعلي)
    final preview = await repo.previewInventoryReconciliation();
    expect(preview, isEmpty);

    // التاريخ الكامل يُرجع فتح رصيد = 12 ثم بيع 3 => 9
    final history = await repo.stockMoveHistory(itemLegacyId);
    expect(history, hasLength(2));
    expect(history.first.isOpening, isTrue);
    expect(history.first.runningQty, 12.0);
    expect(history.last.kind, StockKind.sale);
    expect(history.last.runningQty, 9.0);

    // وعند تفعيل علم البروتوكول v2_immutable لهذه المنشأة تُسجّل عملية opening للسحابة
    await db.insert(
      'sync_meta',
      {'key': 'ledger_protocol:default', 'value': 'v2_immutable'},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    final itemV2Id = await repo.saveItem(Item(
      name: 'بطارية',
      buyPrice: 300,
      sellPrice: 350,
      quantity: 8,
      createdAt: now,
      updatedAt: now,
    ));
    final v2OpeningOps = await db.query(
      'operations',
      where:
          "entity_type = 'stockMove' AND payload LIKE '%\"kind\":\"opening\"%' AND payload LIKE ?",
      whereArgs: ['%$itemV2Id%'],
    );
    expect(v2OpeningOps, hasLength(1));
  });

  test('٣ — مشغّلات SQLite تمنع UPDATE و DELETE المباشر على stock_moves وتسمح فقط بـ runWithStockMoveResetAllowed',
      () async {
    final itemId = await repo.saveItem(Item(
      name: 'مفتاح ربط',
      buyPrice: 50,
      sellPrice: 70,
      quantity: 5,
      createdAt: now,
      updatedAt: now,
    ));

    final moveRows = await db.query(
      'stock_moves',
      where: 'item_id = ?',
      whereArgs: [itemId],
    );
    final moveId = moveRows.first['id'] as int;

    await expectLater(
      db.update(
        'stock_moves',
        {'quantity': 999},
        where: 'id = ?',
        whereArgs: [moveId],
      ),
      throwsA(
        isA<DatabaseException>().having(
          (e) => '$e',
          'message',
          contains('STOCK_MOVES_IMMUTABLE_UPDATE_FORBIDDEN'),
        ),
      ),
    );

    await expectLater(
      db.delete(
        'stock_moves',
        where: 'id = ?',
        whereArgs: [moveId],
      ),
      throwsA(
        isA<DatabaseException>().having(
          (e) => '$e',
          'message',
          contains('STOCK_MOVES_IMMUTABLE_DELETE_FORBIDDEN'),
        ),
      ),
    );

    // الغلاف المصرح به لإعادة الضبط/الاستعادة يسمح بالحذف داخل النطاق فقط ثم يعيد القفل فوراً
    await AppDatabase.runWithStockMoveResetAllowed(db, () async {
      await db.delete('stock_moves', where: 'id = ?', whereArgs: [moveId]);
    });
    final afterReset = await db.query(
      'stock_moves',
      where: 'id = ?',
      whereArgs: [moveId],
    );
    expect(afterReset, isEmpty);
  });

  test('٤ — deleteStockMove و deleteTx تُدرجان قيد reversal مرتبطاً بـ reverses_move_id وتمنعان العكس المزدوج وتستعيدان WAC',
      () async {
    final itemId = await repo.saveItem(Item(
      name: 'شاشة عرض',
      buyPrice: 100,
      sellPrice: 150,
      quantity: 10,
      createdAt: now,
      updatedAt: now,
    ));

    // فاتورة شراء ثانية: 10 حبات بسعر 200 => WAC يصبح 150
    final purId = await repo.savePurchaseInvoice(
      currency: 'YER',
      paymentMode: 'cash',
      date: now.add(const Duration(minutes: 5)),
      lines: [
        PurchaseLineInput(
          itemId: itemId,
          name: 'شاشة عرض',
          quantity: 10,
          buyPrice: 200,
        ),
      ],
    );
    expect(await qtyOf(itemId), 20.0);
    expect(await buyPriceOf(itemId), 150.0);

    // حذف فاتورة الشراء يدرج قيد reversal ولا يحذف صف الشراء الأصلي ويعيد WAC إلى 100
    await repo.deleteTx(purId);
    expect(await qtyOf(itemId), 10.0);
    expect(await buyPriceOf(itemId), 100.0);

    final purMove = (await db.query(
      'stock_moves',
      where: "item_id = ? AND kind = 'purchase'",
      whereArgs: [itemId],
    ))
        .single;
    final purMoveId = purMove['id'] as int;
    expect('${purMove['deleted_at'] ?? ''}'.trim(), isEmpty);

    final revMoves = await db.query(
      'stock_moves',
      where: "kind = 'reversal' AND reverses_move_id = ?",
      whereArgs: [purMoveId],
    );
    expect(revMoves, hasLength(1));
    expect((revMoves.first['quantity'] as num).toDouble(), -10.0);

    // محاولة حذف الحركة نفسها مباشرةً مرة ثانية تكون خاملة (idempotent) بلا عكس مزدوج
    await repo.deleteStockMove(purMoveId);
    expect(await qtyOf(itemId), 10.0);
    final revMovesAfter = await db.query(
      'stock_moves',
      where: "kind = 'reversal' AND reverses_move_id = ?",
      whereArgs: [purMoveId],
    );
    expect(revMovesAfter, hasLength(1));

    final val = await StockLedgerStore.loadItemValuation(
      db,
      workspaceId: 'default',
      itemId: itemId,
      fallbackBuyPrice: 0,
      fallbackQty: 0,
    );
    expect(val.wacCost, 100.0);
    expect(val.valuationQty, 10.0);
  });

  test('٥ — فصل طبقة WAC عن الرصيد الفعلي: البيع السالب أوفلاين والتحويل المخزني لا يلوثان متوسط التكلفة',
      () async {
    final itemId = await repo.saveItem(Item(
      name: 'كابل طاقة',
      buyPrice: 100,
      sellPrice: 130,
      quantity: 0,
      createdAt: now,
      updatedAt: now,
    ));

    // بيع 5 بالسالب (أوفلاين): الرصيد يصبح -5، لكن طبقة التقييم تبقى عند 0 مع بقاء wac_cost = 100
    await repo.setSetting('allowNegativeStock', '1');
    await repo.addStockMove(
      StockMove(
        itemId: itemId,
        quantity: 5,
        kind: StockKind.sale,
        unitPrice: 130,
        date: now,
        createdAt: now.add(const Duration(minutes: 1)),
      ),
    );
    expect(await qtyOf(itemId), -5.0);

    final valAfterNeg = await StockLedgerStore.loadItemValuation(
      db,
      workspaceId: 'default',
      itemId: itemId,
      fallbackBuyPrice: 0,
      fallbackQty: 0,
    );
    expect(valAfterNeg.valuationQty, 0.0);
    expect(valAfterNeg.wacCost, 100.0);

    // شراء 10 بسعر 200: الرصيد يصبح 5، ومتوسط التكلفة يصبح 200 بدقة دون تلوث بالمخزون السالب (-5)
    await repo.savePurchaseInvoice(
      currency: 'YER',
      paymentMode: 'cash',
      date: now.add(const Duration(minutes: 2)),
      lines: [
        PurchaseLineInput(
          itemId: itemId,
          name: 'كابل طاقة',
          quantity: 10,
          buyPrice: 200,
        ),
      ],
    );
    expect(await qtyOf(itemId), 5.0);
    expect(await buyPriceOf(itemId), 200.0);

    final valAfterPurchase = await StockLedgerStore.loadItemValuation(
      db,
      workspaceId: 'default',
      itemId: itemId,
      fallbackBuyPrice: 0,
      fallbackQty: 0,
    );
    expect(valAfterPurchase.wacCost, 200.0);
    expect(valAfterPurchase.valuationQty, 10.0);

    // إضافة مخزن ثانٍ وتحويل كمية بين مخزنين لا يغيّر WAC نهائياً
    final whMain = (await db.query('warehouses', limit: 1)).first['id'] as int;
    await db.insert('warehouses', {
      'id': 2002,
      'workspace_id': 'default',
      'name': 'فرع الشمال',
      'is_default': 0,
      'created_at': now.toIso8601String(),
      'updated_at': now.toIso8601String(),
    });
    await repo.createWarehouseTransfer(
      fromWarehouseId: whMain,
      toWarehouseId: 2002,
      items: [WarehouseTransferItem(itemId: itemId, qty: 2, itemName: 'كابل طاقة')],
      date: now.add(const Duration(minutes: 3)),
    );
    expect(await buyPriceOf(itemId), 200.0);
    final valAfterTransfer = await StockLedgerStore.loadItemValuation(
      db,
      workspaceId: 'default',
      itemId: itemId,
      fallbackBuyPrice: 0,
      fallbackQty: 0,
    );
    expect(valAfterTransfer.wacCost, 200.0);
  });

  test('٦ — دقة التقريب الصارمة للكميات (6 منازل) والتكاليف (4+ منازل)', () async {
    expect(StockLedgerMath.roundQty(0.1 + 0.2), 0.3);
    expect(StockLedgerMath.roundQty(-1e-9), 0.0);
    expect(StockLedgerMath.roundCost(12.34567, currencyDecimals: 2), 12.3457);

    final itemId = await repo.saveItem(Item(
      name: 'أسلاك نحاس',
      buyPrice: 12.3456,
      sellPrice: 20,
      quantity: 0.1,
      createdAt: now,
      updatedAt: now,
    ));
    await repo.addStockMove(StockMove(
      itemId: itemId,
      quantity: 0.2,
      kind: StockKind.purchase,
      unitPrice: 12.3456,
      date: now,
      createdAt: now.add(const Duration(seconds: 5)),
    ));
    expect(await qtyOf(itemId), 0.3);
    final wac = await StockLedgerStore.loadItemValuation(
      db,
      workspaceId: 'default',
      itemId: itemId,
      fallbackBuyPrice: 0,
      fallbackQty: 0,
      currencyDecimals: 2,
    );
    expect(wac.wacCost, 12.3456);
    expect(wac.valuationQty, 0.3);
  });

  test('٧ — التوافق العكسي مع عمليات almohaseb-v2 البعيدة (update / delete_ / restore) بلا خرق مشغّلات SQLite',
      () async {
    final itemId = await repo.saveItem(Item(
      name: 'رز بسمتي',
      buyPrice: 80,
      sellPrice: 100,
      quantity: 10,
      createdAt: now,
      updatedAt: now,
    ));
    final resolver = ConflictResolver();
    const moveId = 991122;
    final t1 = now.toIso8601String();
    final t2 = now.add(const Duration(minutes: 1)).toIso8601String();
    final t3 = now.add(const Duration(minutes: 2)).toIso8601String();
    final t4 = now.add(const Duration(minutes: 3)).toIso8601String();

    await db.transaction((txn) async {
      await repo.applyRemoteOperation(
        txn,
        SyncOperation(
          id: 'v2-create',
          deviceId: 'LEGACY-V2',
          workspaceId: 'default',
          userId: 1,
          entityType: EntityKind.stockMove,
          entityId: '$moveId',
          opType: OpKind.create,
          version: 1,
          parentOpId: '',
          payload: {
            'id': moveId,
            'item_id': itemId,
            'kind': 'sale',
            'quantity': 4,
            'unit_price': 100,
            'date': t1,
            'created_at': t1,
          },
          deviceTime: t1,
          timestamp: t1,
        ),
        resolver,
      );
    });
    expect(await qtyOf(itemId), 6.0);

    // تعديل عن بُعد من 4 إلى 6 => يخصم 2 عبر قيد غير قابل للتعديل
    await db.transaction((txn) async {
      await repo.applyRemoteOperation(
        txn,
        SyncOperation(
          id: 'v2-upd',
          deviceId: 'LEGACY-V2',
          workspaceId: 'default',
          userId: 1,
          entityType: EntityKind.stockMove,
          entityId: '$moveId',
          opType: OpKind.update,
          version: 2,
          parentOpId: '',
          payload: {
            'id': moveId,
            'item_id': itemId,
            'kind': 'sale',
            'quantity': 6,
          },
          deviceTime: t2,
          timestamp: t2,
        ),
        resolver,
      );
    });
    expect(await qtyOf(itemId), 4.0);

    // حذف من v2 يعكس كامل الـ 6 => الرصيد يعود 10
    await db.transaction((txn) async {
      await repo.applyRemoteOperation(
        txn,
        SyncOperation(
          id: 'v2-del',
          deviceId: 'LEGACY-V2',
          workspaceId: 'default',
          userId: 1,
          entityType: EntityKind.stockMove,
          entityId: '$moveId',
          opType: OpKind.delete_,
          version: 3,
          parentOpId: '',
          payload: {'id': moveId},
          deviceTime: t3,
          timestamp: t3,
        ),
        resolver,
      );
    });
    expect(await qtyOf(itemId), 10.0);

    // استعادة من v2 تُدرج عكساً مضاداً => الرصيد يعود 4
    await db.transaction((txn) async {
      await repo.applyRemoteOperation(
        txn,
        SyncOperation(
          id: 'v2-res',
          deviceId: 'LEGACY-V2',
          workspaceId: 'default',
          userId: 1,
          entityType: EntityKind.stockMove,
          entityId: '$moveId',
          opType: OpKind.restore,
          version: 4,
          parentOpId: '',
          payload: {'id': moveId},
          deviceTime: t4,
          timestamp: t4,
        ),
        resolver,
      );
    });
    expect(await qtyOf(itemId), 4.0);

    // الطيّ الموحد يطابق الرصيد الفعلي بالتمام والكمال
    expect(await repo.previewInventoryReconciliation(), isEmpty);
  });
}
