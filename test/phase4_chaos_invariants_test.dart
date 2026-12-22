import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/services/cashbox_ledger_service.dart';
import 'package:nexora_app/data/services/inventory_ledger_service.dart';
import 'package:nexora_app/data/services/safe_backup_service.dart';
import 'package:nexora_app/data/services/sync_orchestration_service.dart';
import 'package:nexora_app/data/sync/apply_remote.dart';
import 'package:nexora_app/data/sync/conflict_resolver.dart';
import 'package:nexora_app/data/sync/ledger_protocol_sync.dart';
import 'package:nexora_app/data/sync/operation.dart';
import 'package:nexora_app/data/sync/sync_queue.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Future<({Directory tmp, Database db, Repo repo})> _openNode(
  String prefix, {
  String workspaceId = 'ws_phase4_chaos',
  bool enableSingleOp = true,
  String mode = 'host',
}) async {
  final tmp = await Directory.systemTemp.createTemp(prefix);
  final db = await databaseFactory.openDatabase(
    '${tmp.path}/node.db',
    options: OpenDatabaseOptions(
      onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON'),
    ),
  );
  await AppDatabase.createSchema(db);
  final repo = Repo(databaseProvider: () async => db);
  await repo.initSyncInfra();
  await AppDatabase.ensureWorkspaceRow(db, workspaceId);
  await db.insert(
    'sync_meta',
    {'key': 'workspaceId', 'value': workspaceId},
    conflictAlgorithm: ConflictAlgorithm.replace,
  );
  await db.insert(
    'sync_meta',
    {'key': 'workspaceMode', 'value': mode},
    conflictAlgorithm: ConflictAlgorithm.replace,
  );
  repo.debugSetWorkspaceId(workspaceId);
  await repo.setSetting('defaultCurrency', 'YER');
  if (enableSingleOp) {
    await db.insert(
      'sync_meta',
      {'key': 'ledger_protocol:$workspaceId', 'value': kLedgerProtocolModeV2Immutable},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }
  return (tmp: tmp, db: db, repo: repo);
}

Future<void> _closeNode(({Directory tmp, Database db, Repo repo}) node) async {
  await node.db.close();
  try {
    await node.tmp.delete(recursive: true);
  } catch (_) {}
}

Future<List<SyncOperation>> _loadOps(Database db) async {
  final rows = await db.query('operations', orderBy: 'rowid ASC');
  return [for (final r in rows) SyncOperation.fromMap(r)];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('Phase 4 — Chaos, Random-Order & Accounting Invariants', () {
    test(
      'Concurrent offline sales across 3 devices converge to exact ledger/warehouse/item parity',
      () async {
        const wsId = 'ws_p4_3dev';
        final owner = await _openNode('p4_owner_', workspaceId: wsId, mode: 'host');
        final devA = await _openNode('p4_deva_', workspaceId: wsId, mode: 'member');
        final devB = await _openNode('p4_devb_', workspaceId: wsId, mode: 'member');
        final resolver = ConflictResolver();
        try {
          for (final n in [owner, devA, devB]) {
            await n.db.delete('warehouse_stocks');
            await n.db.delete('warehouses');
          }
          final mainWhId = await owner.repo.ensureCanonicalMainWarehouseSynced();
          expect(mainWhId, isNotNull);

          final now = DateTime.now();
          final itemId = await owner.repo.saveItem(
            Item(
              name: 'دقيق أبيض 50 كجم',
              sku: 'FLOUR-50',
              unit: 'كيس',
              buyPrice: 9000,
              sellPrice: 11000,
              quantity: 200,
              currency: 'YER',
              createdAt: now,
              updatedAt: now,
            ),
          );

          final seedOps = await _loadOps(owner.db);
          for (final d in [devA, devB]) {
            await SyncOrchestrationService(d.repo).applyRemoteBatch(
              d.db,
              seedOps,
              applyOne: (txn, op) => d.repo.applyRemoteOperation(txn, op, resolver),
            );
          }

          final baselineCount = seedOps.length;
          final ledgerOwner = InventoryLedgerService(owner.repo);
          final ledgerA = InventoryLedgerService(devA.repo);
          final ledgerB = InventoryLedgerService(devB.repo);

          // بيع أوفلاين متزامن من الأجهزة الثلاثة مع تحويلات وحدات (كرتون × 12، باكت × 6).
          await ledgerOwner.addMove(StockMove(
            itemId: itemId,
            warehouseId: mainWhId,
            kind: StockKind.sale,
            quantity: InventoryLedgerService.baseQuantityForUnit(2, 12), // -24
            unitPrice: 11000,
            date: now,
            createdAt: now,
          ));
          await ledgerA.addMove(StockMove(
            itemId: itemId,
            warehouseId: mainWhId,
            kind: StockKind.sale,
            quantity: InventoryLedgerService.baseQuantityForUnit(3, 6), // -18
            unitPrice: 11000,
            date: now,
            createdAt: now,
          ));
          await ledgerB.addMove(StockMove(
            itemId: itemId,
            warehouseId: mainWhId,
            kind: StockKind.purchase,
            quantity: 35, // +35
            unitPrice: 9500,
            date: now,
            createdAt: now,
          ));
          await ledgerB.addMove(StockMove(
            itemId: itemId,
            warehouseId: mainWhId,
            kind: StockKind.ret,
            quantity: 7, // +7
            unitPrice: 11000,
            date: now,
            createdAt: now,
          ));
          await ledgerA.addMove(StockMove(
            itemId: itemId,
            warehouseId: mainWhId,
            kind: StockKind.purchaseReturn,
            quantity: 10, // -10
            unitPrice: 9500,
            date: now,
            createdAt: now,
          ));

          // تجميع جميع العمليات من كل الأجهزة.
          final allOps = <SyncOperation>[
            ...(await _loadOps(owner.db)).skip(baselineCount),
            ...(await _loadOps(devA.db)).skip(baselineCount),
            ...(await _loadOps(devB.db)).skip(baselineCount),
          ];
          const expectedQty = 200.0 - 24.0 - 18.0 + 35.0 + 7.0 - 10.0; // 190.0

          // مزامنة كل جهاز مع كل العمليات بترتيب عشوائي وتكرار 2×.
          final rng = Random(2026);
          for (final n in [owner, devA, devB]) {
            final shuffled = <SyncOperation>[...allOps, ...allOps]..shuffle(rng);
            await SyncOrchestrationService(n.repo).applyRemoteBatch(
              n.db,
              shuffled,
              applyOne: (txn, op) => n.repo.applyRemoteOperation(txn, op, resolver),
            );
            final report = await InventoryLedgerService.verifyWorkspaceInvariants(
              n.db,
              workspaceId: wsId,
            );
            expect(report.isValid, isTrue, reason: report.toString());

            final row = await n.db.query('items', where: 'id = ?', whereArgs: [itemId]);
            expect((row.first['quantity'] as num).toDouble(), closeTo(expectedQty, 0.0001));
          }
        } finally {
          await _closeNode(owner);
          await _closeNode(devA);
          await _closeNode(devB);
        }
      },
    );

    test(
      'Property-Based: 20 random arrival permutations + 3x duplicates produce 100% identical state and valid invariants',
      () async {
        const wsId = 'ws_p4_perm20';
        final src = await _openNode('p4_perm_src_', workspaceId: wsId);
        try {
          await src.db.delete('warehouse_stocks');
          await src.db.delete('warehouses');
          final mainWhId = await src.repo.ensureCanonicalMainWarehouseSynced();
          expect(mainWhId, isNotNull);

          final now = DateTime.now();
          final itemId = await src.repo.saveItem(
            Item(
              name: 'حليب مجفف 900 جم',
              sku: 'MILK-900',
              unit: 'علبة',
              buyPrice: 2500,
              sellPrice: 3200,
              quantity: 120,
              currency: 'YER',
              createdAt: now,
              updatedAt: now,
            ),
          );
          final initOps = await _loadOps(src.db);
          final initCount = initOps.length;
          final ledger = InventoryLedgerService(src.repo);

          // توليد خليط واقعي: مبيعات، مشتريات، مرتجع مبيعات، مرتجع مشتريات، جرد بالفرق، ووحدات متعددة.
          final deltaFromCount = InventoryLedgerService.computeDeltaAdjustment(
            currentWarehouseQty: 120,
            countedQty: 125,
          );
          await ledger.recordDeltaAdjust(
            itemId: itemId,
            warehouseId: mainWhId!,
            deltaQty: deltaFromCount, // +5
            unitPrice: 2500,
            date: now,
          );
          await ledger.addMove(StockMove(
            itemId: itemId,
            warehouseId: mainWhId,
            kind: StockKind.sale,
            quantity: InventoryLedgerService.baseQuantityForUnit(2, 6), // -12
            unitPrice: 3200,
            date: now.add(const Duration(milliseconds: 1)),
            createdAt: now.add(const Duration(milliseconds: 1)),
          ));
          await ledger.addMove(StockMove(
            itemId: itemId,
            warehouseId: mainWhId,
            kind: StockKind.purchase,
            quantity: 30, // +30
            unitPrice: 2600,
            date: now.add(const Duration(milliseconds: 2)),
            createdAt: now.add(const Duration(milliseconds: 2)),
          ));
          await ledger.addMove(StockMove(
            itemId: itemId,
            warehouseId: mainWhId,
            kind: StockKind.ret,
            quantity: 4, // +4
            unitPrice: 3200,
            date: now.add(const Duration(milliseconds: 3)),
            createdAt: now.add(const Duration(milliseconds: 3)),
          ));
          await ledger.addMove(StockMove(
            itemId: itemId,
            warehouseId: mainWhId,
            kind: StockKind.purchaseReturn,
            quantity: 8, // -8
            unitPrice: 2600,
            date: now.add(const Duration(milliseconds: 4)),
            createdAt: now.add(const Duration(milliseconds: 4)),
          ));
          await ledger.addMove(StockMove(
            itemId: itemId,
            warehouseId: mainWhId,
            kind: StockKind.sale,
            quantity: 9, // -9
            unitPrice: 3200,
            date: now.add(const Duration(milliseconds: 5)),
            createdAt: now.add(const Duration(milliseconds: 5)),
          ));

          final streamOps = (await _loadOps(src.db)).skip(initCount).toList();
          const expectedQty = 120.0 + 5.0 - 12.0 + 30.0 + 4.0 - 8.0 - 9.0; // 130.0

          // 20 ترتيباً عشوائياً مختلفاً + تكرار كل عملية 3 مرات.
          for (var seed = 1; seed <= 20; seed++) {
            final replica = await _openNode('p4_rep_${seed}_', workspaceId: wsId);
            final resolver = ConflictResolver();
            try {
              final syncSvc = SyncOrchestrationService(replica.repo);
              await syncSvc.applyRemoteBatch(
                replica.db,
                initOps,
                applyOne: (txn, op) => replica.repo.applyRemoteOperation(txn, op, resolver),
              );

              final chaosBatch = <SyncOperation>[
                ...streamOps,
                ...streamOps,
                ...streamOps,
              ]..shuffle(Random(seed * 97));

              await syncSvc.applyRemoteBatch(
                replica.db,
                chaosBatch,
                applyOne: (txn, op) => replica.repo.applyRemoteOperation(txn, op, resolver),
              );

              final row = await replica.db.query('items', where: 'id = ?', whereArgs: [itemId]);
              final qty = (row.first['quantity'] as num).toDouble();
              expect(qty, closeTo(expectedQty, 0.0001), reason: 'seed=$seed');

              final report = await InventoryLedgerService.verifyWorkspaceInvariants(
                replica.db,
                workspaceId: wsId,
              );
              expect(report.isValid, isTrue, reason: 'seed=$seed ${report.toString()}');
            } finally {
              await _closeNode(replica);
            }
          }
        } finally {
          await _closeNode(src);
        }
      },
    );

    test(
      'Mid-upload network interruption recovers stuck syncing rows cleanly with zero lost operations',
      () async {
        final node = await _openNode('p4_netdrop_');
        try {
          final q = SyncQueueOps(node.db);
          final nowIso = DateTime.now().toIso8601String();
          for (final opId in ['op-drop-1', 'op-drop-2', 'op-drop-3']) {
            await node.db.insert('operations', {
              'id': opId,
              'device_id': node.repo.requireDeviceId,
              'workspace_id': node.repo.requireWorkspaceId,
              'entity_type': EntityKind.stockMove.name,
              'entity_id': opId,
              'op_type': OpKind.create.name,
              'version': 1,
              'parent_op_id': '',
              'payload': '{}',
              'device_time': nowIso,
              'timestamp': nowIso,
              'is_synced': 0,
            });
          }
          final q1 = await q.enqueue('op-drop-1');
          final q2 = await q.enqueue('op-drop-2');
          final q3 = await q.enqueue('op-drop-3');

          await q.markSyncingBatch([q1, q2, q3]);
          // countPending يحسب pending و syncing معاً لضمان ظهور العمليات قيد الإرسال للمستخدم.
          expect(await q.countPending(), equals(3));
          final syncingRows = await node.db.query(
            'sync_queue',
            where: 'status = ?',
            whereArgs: [SyncStatus.syncing.name],
          );
          final pendingBefore = await node.db.query(
            'sync_queue',
            where: 'status = ?',
            whereArgs: [SyncStatus.pending.name],
          );
          expect(syncingRows.length, equals(3));
          expect(pendingBefore.length, equals(0));

          // محاكاة انقطاع الشبكة منتصف الرفع واستعادة الطابور.
          final recovered = await SyncOrchestrationService.recoverInterruptedUploads(node.db);
          expect(recovered, equals(3));
          final syncingAfter = await node.db.query(
            'sync_queue',
            where: 'status = ?',
            whereArgs: [SyncStatus.syncing.name],
          );
          final pendingAfter = await node.db.query(
            'sync_queue',
            where: 'status = ?',
            whereArgs: [SyncStatus.pending.name],
          );
          expect(syncingAfter.length, equals(0));
          expect(pendingAfter.length, equals(3));
          expect(await q.countPending(), equals(3));

          // نجاح الإرسال في المحاولة التالية.
          await q.markSyncedBatch([q1, q2, q3]);
          expect(await q.countPending(), equals(0));
          final syncedAfter = await node.db.query(
            'sync_queue',
            where: 'status = ?',
            whereArgs: [SyncStatus.synced.name],
          );
          expect(syncedAfter.length, equals(3));
        } finally {
          await _closeNode(node);
        }
      },
    );

    test(
      'Warehouse transfer & reversal preserve total item quantity and satisfy 3-layer invariants',
      () async {
        const wsId = 'ws_p4_transfer';
        final node = await _openNode('p4_tr_', workspaceId: wsId);
        try {
          await node.db.delete('warehouse_stocks');
          await node.db.delete('warehouses');
          final mainWhId = await node.repo.ensureCanonicalMainWarehouseSynced();
          final now = DateTime.now();
          final branchWhId = await node.repo.saveWarehouse(
            Warehouse(
              name: 'فرع الشمال',
              code: 'BR-N',
              isDefault: false,
              active: true,
              createdAt: now,
              updatedAt: now,
            ),
          );
          final itemId = await node.repo.saveItem(
            Item(
              name: 'صابون سائل',
              sku: 'SOAP-1',
              unit: 'عبوة',
              buyPrice: 400,
              sellPrice: 600,
              quantity: 80,
              currency: 'YER',
              createdAt: now,
              updatedAt: now,
            ),
          );

          final ledger = InventoryLedgerService(node.repo);
          final trId = await ledger.transferBetweenWarehouses(
            fromWarehouseId: mainWhId!,
            toWarehouseId: branchWhId,
            items: [
              WarehouseTransferItem(
                itemId: itemId,
                itemName: 'صابون سائل',
                qty: 2,
                unit: 'كرتون',
                unitFactor: 12, // 24 عبوة
              ),
            ],
            notes: 'تزويد الفرع',
          );

          var report = await InventoryLedgerService.verifyWorkspaceInvariants(
            node.db,
            workspaceId: wsId,
          );
          expect(report.isValid, isTrue, reason: report.toString());

          final mainAfter = await node.db.query(
            'warehouse_stocks',
            where: 'item_id = ? AND warehouse_id = ?',
            whereArgs: [itemId, mainWhId],
          );
          final branchAfter = await node.db.query(
            'warehouse_stocks',
            where: 'item_id = ? AND warehouse_id = ?',
            whereArgs: [itemId, branchWhId],
          );
          expect((mainAfter.first['quantity'] as num).toDouble(), closeTo(56.0, 0.0001));
          expect((branchAfter.first['quantity'] as num).toDouble(), closeTo(24.0, 0.0001));

          // عكس التحويل يعيد الرصيد كاملاً للمخزن الرئيسي ويبقى الإجمالي ثابتاً (80).
          await ledger.reverseTransfer(trId, reason: 'خطأ في الإرسالية');
          report = await InventoryLedgerService.verifyWorkspaceInvariants(
            node.db,
            workspaceId: wsId,
          );
          expect(report.isValid, isTrue, reason: report.toString());

          final mainReverted = await node.db.query(
            'warehouse_stocks',
            where: 'item_id = ? AND warehouse_id = ?',
            whereArgs: [itemId, mainWhId],
          );
          final branchReverted = await node.db.query(
            'warehouse_stocks',
            where: 'item_id = ? AND warehouse_id = ?',
            whereArgs: [itemId, branchWhId],
          );
          expect((mainReverted.first['quantity'] as num).toDouble(), closeTo(80.0, 0.0001));
          expect((branchReverted.first['quantity'] as num).toDouble(), closeTo(0.0, 0.0001));
        } finally {
          await _closeNode(node);
        }
      },
    );

    test(
      'CashboxLedgerService & SafeBackupService maintain currency, balance, VACUUM INTO & Safety Snapshot invariants',
      () async {
        const wsId = 'ws_p4_cb_bkp';
        final node = await _openNode('p4_cbbkp_', workspaceId: wsId);
        final backupDir = await Directory.systemTemp.createTemp('p4_bkp_out_');
        try {
          // 1. خدمة دفتر الصندوق
          final converted = CashboxLedgerService.convertCurrencyAmount(
            amount: 100,
            fromRate: 530,
            toRate: 1,
            decimals: 0,
          );
          expect(converted, equals(53000.0));

          final now = DateTime.now();
          final cb1 = await node.repo.saveCashbox(
            Cashbox(
              name: 'الصندوق الرئيسي',
              kind: CashboxKind.main,
              currency: 'YER',
              openingBalance: 10000,
              isMain: true,
              active: true,
              createdAt: now,
              updatedAt: now,
            ),
          );
          final cb2 = await node.repo.saveCashbox(
            Cashbox(
              name: 'درج المبيعات',
              kind: CashboxKind.drawer,
              currency: 'YER',
              openingBalance: 2000,
              isMain: false,
              active: true,
              createdAt: now,
              updatedAt: now,
            ),
          );
          final cbSvc = CashboxLedgerService(node.repo);
          await cbSvc.addManualMove(
            cashboxId: cb1,
            direction: 'in',
            amount: 5000,
            description: 'تغذية',
          );
          await cbSvc.transferBetweenCashboxes(
            fromCashboxId: cb1,
            toCashboxId: cb2,
            amount: 3000,
            notes: 'تحويل عهدة',
          );

          final cbReport = await CashboxLedgerService.verifyCashboxInvariants(
            node.db,
            workspaceId: wsId,
          );
          expect(cbReport.isValid, isTrue, reason: cbReport.anomalies.join(', '));
          expect(cbReport.balancesByCashbox[cb1], closeTo(12000.0, 0.0001));
          expect(cbReport.balancesByCashbox[cb2], closeTo(5000.0, 0.0001));

          // 2. خدمة النسخ الاحتياطي والاستعادة الآمنة (VACUUM INTO + Safety Snapshot)
          final bkpSvc = SafeBackupService(node.repo);
          final pkg = await bkpSvc.createVerifiedPackage(
            outputDirectory: backupDir,
            customFileName: 'phase4_check.nexora',
            isSafetySnapshot: true,
          );
          expect(await pkg.exists(), isTrue);
          expect(await pkg.length(), greaterThan(0));

          final safety = await bkpSvc.createSafetySnapshot(targetDir: backupDir);
          expect(await safety.exists(), isTrue);
          expect(safety.path, contains(SafeBackupService.safetySnapshotBaseName));
        } finally {
          await _closeNode(node);
          try {
            await backupDir.delete(recursive: true);
          } catch (_) {}
        }
      },
    );
  });
}
