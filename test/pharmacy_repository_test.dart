import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexora_app/core/business_activity.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/pharmacy_rules.dart';
import 'package:nexora_app/core/rbac.dart';
import 'package:nexora_app/data/pharmacy_db_schema.dart';
import 'package:nexora_app/data/pharmacy_repository.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/sync/apply_remote.dart';
import 'package:nexora_app/data/sync/cloud_join.dart';
import 'package:nexora_app/data/sync/conflict_resolver.dart';
import 'package:nexora_app/data/sync/operation.dart';
import 'package:nexora_app/ui/home_shell.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory tmp;
  late Database db;
  late Repo coreRepo;
  late PharmacyRepository adminWsA;
  late PharmacyRepository adminWsB;

  final adminPerms = EffectivePermissions.full('admin@pharmacy.test');
  final cashierPerms = EffectivePermissions.none('cashier@pharmacy.test');
  const managerItemPerms = EffectivePermissions(
    email: 'items@pharmacy.test',
    role: 'dataentry',
    canDiscount: false,
    canDeleteTx: false,
    canViewReports: false,
    canManageItems: true,
    isActive: true,
    isAdmin: false,
  );
  const inactivePerms = EffectivePermissions(
    email: 'disabled@pharmacy.test',
    role: 'cashier',
    canDiscount: false,
    canDeleteTx: false,
    canViewReports: false,
    canManageItems: false,
    isActive: false,
    isAdmin: false,
  );

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    tmp = await Directory.systemTemp.createTemp('nexora_pharmacy_repo_test_');
    db = await databaseFactory.openDatabase(
      '${tmp.path}/pharmacy_test.db',
      options: OpenDatabaseOptions(
        onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON'),
      ),
    );
    await AppDatabase.createSchema(db);
    coreRepo = Repo(databaseProvider: () async => db);
    await coreRepo.initSyncInfra();

    adminWsA = PharmacyRepository(
      dbProvider: () async => db,
      deviceId: 'dev_a',
      workspaceId: 'WS-A',
      userId: 1,
    );
    adminWsB = PharmacyRepository(
      dbProvider: () async => db,
      deviceId: 'dev_b',
      workspaceId: 'WS-B',
      userId: 2,
    );
  });

  tearDown(() async {
    await db.close();
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  test('ensurePharmacyColumns auto-heals legacy table missing sync columns',
      () async {
    await PharmacyDbSchema.dropPharmacyTables(db);
    await db.execute('''
      CREATE TABLE pharmacy_drugs (
        id TEXT PRIMARY KEY,
        code TEXT NOT NULL,
        trade_name TEXT NOT NULL,
        scientific_name TEXT NOT NULL,
        is_active INTEGER NOT NULL DEFAULT 1
      );
    ''');

    await PharmacyDbSchema.createPharmacyTables(db);
    final cols = (await db.rawQuery('PRAGMA table_info(pharmacy_drugs)'))
        .map((c) => '${c['name']}')
        .toSet();
    expect(cols.contains('workspace_id'), isTrue);
    expect(cols.contains('updated_at'), isTrue);
    expect(cols.contains('deleted_at'), isTrue);
  });

  test('multi-tenant isolation allows duplicate drug codes across workspaces',
      () async {
    await adminWsA.saveDrug(
      const PharmacyDrug(
        id: 'D-A1',
        code: '001-SHARED',
        tradeName: 'أموكسيل A',
        scientificName: 'أموكسيسيلين',
        stripsPerBox: 2,
        unitsPerStrip: 10,
        buyPriceBox: 1500,
        sellPriceBox: 2200,
      ),
      permissions: adminPerms,
    );
    await adminWsB.saveDrug(
      const PharmacyDrug(
        id: 'D-B1',
        code: '001-SHARED',
        tradeName: 'أموكسيل B',
        scientificName: 'أموكسيسيلين',
        stripsPerBox: 2,
        unitsPerStrip: 10,
        buyPriceBox: 1700,
        sellPriceBox: 2500,
      ),
      permissions: adminPerms,
    );

    final drugsA = await adminWsA.getDrugs(isAdmin: true);
    final drugsB = await adminWsB.getDrugs(isAdmin: true);
    expect(drugsA.map((d) => d.id), equals(['D-A1']));
    expect(drugsB.map((d) => d.id), equals(['D-B1']));

    // Seeded starter data also stays isolated per workspace
    await adminWsA.seedInitialDataIfEmpty();
    await adminWsB.seedInitialDataIfEmpty();
    expect((await adminWsA.getDrugs(isAdmin: true)).length, 1);
    expect((await adminWsB.getDrugs(isAdmin: true)).length, 1);
  });

  test('RBAC blocks inactive/unauthorized users and masks costs for non-admins',
      () async {
    await adminWsA.saveDrug(
      const PharmacyDrug(
        id: 'D-COST',
        code: 'C-01',
        tradeName: 'باراسيتامول',
        scientificName: 'باراسيتامول',
        stripsPerBox: 2,
        unitsPerStrip: 10,
        buyPriceBox: 900,
        sellPriceBox: 1400,
      ),
      permissions: adminPerms,
    );
    await adminWsA.saveBatch(
      const PharmacyBatch(
        id: 'B-COST',
        drugId: 'D-COST',
        batchNo: 'LOT-1',
        expiryDate: '2030-06-01',
        baseUnitsQty: 100,
        buyPricePerBox: 900,
        sellPricePerBox: 1400,
      ),
      permissions: adminPerms,
    );

    await expectLater(
      adminWsA.getDrugs(permissions: inactivePerms),
      throwsA(isA<StateError>()),
    );
    await expectLater(
      adminWsA.saveDrug(
        const PharmacyDrug(
          id: 'D-DENY',
          code: 'DENY-1',
          tradeName: 'ممنوع',
          scientificName: 'ممنوع',
        ),
        permissions: cashierPerms,
      ),
      throwsA(isA<StateError>()),
    );

    final adminDrugs = await adminWsA.getDrugs(permissions: adminPerms);
    final cashierDrugs = await adminWsA.getDrugs(permissions: cashierPerms);
    expect(adminDrugs.single.buyPriceBox, 900.0);
    expect(cashierDrugs.single.buyPriceBox, 0.0);

    final adminBatches = await adminWsA.getBatches(permissions: adminPerms);
    final cashierBatches = await adminWsA.getBatches(permissions: cashierPerms);
    expect(adminBatches.single.buyPricePerBox, 900.0);
    expect(cashierBatches.single.buyPricePerBox, 0.0);

    // Non-admin with manage_items updates sell price without wiping cost
    await adminWsA.saveDrug(
      const PharmacyDrug(
        id: 'D-COST',
        code: 'C-01',
        tradeName: 'باراسيتامول محدث',
        scientificName: 'باراسيتامول',
        stripsPerBox: 2,
        unitsPerStrip: 10,
        buyPriceBox: 0,
        sellPriceBox: 1500,
      ),
      permissions: managerItemPerms,
    );
    final refreshed = await adminWsA.getDrugs(permissions: adminPerms);
    expect(refreshed.single.sellPriceBox, 1500.0);
    expect(refreshed.single.buyPriceBox, 900.0);
  });

  test('purchase weighted avg cost, postInvoice extra_fees, double-post & insufficient stock',
      () async {
    await adminWsA.saveDrug(
      const PharmacyDrug(
        id: 'D-1',
        code: 'AMX-1',
        tradeName: 'أموكسيل 500',
        scientificName: 'أموكسيسيلين',
        stripsPerBox: 2,
        unitsPerStrip: 10,
        buyPriceBox: 1200,
        sellPriceBox: 2000,
        sellPriceStrip: 1050,
        sellPriceUnit: 110,
      ),
      permissions: adminPerms,
    );

    // Purchase 10 boxes + 2 bonus @ 1200 = effective cost 1000/box, 240 base units
    await adminWsA.savePurchase(
      docNo: 'PUR-100',
      supplierName: 'مورد الشفاء',
      supplierInvoiceNo: 'SUP-1',
      date: '2026-12-25',
      paymentMethod: 'cash',
      notes: 'توريد مع بونص',
      permissions: adminPerms,
      linesData: const [
        {
          'drugId': 'D-1',
          'batchNo': 'LOT-2030',
          'expiryDate': '2030-06-01',
          'unit': 'box',
          'qty': 10,
          'bonusQty': 2,
          'unitBuyPrice': 1200,
        },
      ],
    );

    // Duplicate purchase doc_no blocked
    await expectLater(
      adminWsA.savePurchase(
        docNo: 'PUR-100',
        supplierName: 'مورد الشفاء',
        supplierInvoiceNo: 'SUP-1',
        date: '2026-12-25',
        paymentMethod: 'cash',
        notes: 'مكرر',
        permissions: adminPerms,
        linesData: const [
          {
            'drugId': 'D-1',
            'batchNo': 'LOT-2030',
            'expiryDate': '2030-06-01',
            'unit': 'box',
            'qty': 1,
            'bonusQty': 0,
            'unitBuyPrice': 1200,
          },
        ],
      ),
      throwsA(isA<StateError>()),
    );

    final batches = await adminWsA.getBatches(permissions: adminPerms);
    expect(batches.single.baseUnitsQty, 240);
    expect(batches.single.buyPricePerBox, 1000.0);
    final batchId = batches.single.id;

    // Post invoice with extra_fees (verifies column name fix!)
    final invoice = PharmacyInvoice(
      id: 'INV-1',
      invoiceNo: 'PH-1001',
      date: '2026-12-25',
      paymentMethod: 'نقد',
      invoiceType: InvoiceType.cash,
      customerName: 'عميل نقدي',
      pharmacistName: 'د. أحمد',
      enteredAt: '2026-12-25T10:00:00.000',
      updatedAt: '2026-12-25T10:00:00.000',
      extraFees: 150.0,
      lines: [
        PharmacyInvoiceLine(
          lineId: 'LINE-1',
          drugId: 'D-1',
          batchId: batchId,
          batchNo: 'LOT-2030',
          expiryDate: '2030-06-01',
          unit: DrugUnitKind.box,
          qty: 2,
          unitPrice: 2000.0,
        ),
      ],
    );

    await adminWsA.postInvoice(invoice, permissions: cashierPerms);

    final invoices = await adminWsA.getInvoices(permissions: cashierPerms);
    expect(invoices.single.extraFees, 150.0);
    expect(invoices.single.lines.single.lineId, 'LINE-1');

    final afterSale = await adminWsA.getBatches(permissions: adminPerms);
    expect(afterSale.single.baseUnitsQty, 200); // 240 - 40

    // Double-post blocked atomically
    await expectLater(
      adminWsA.postInvoice(invoice, permissions: cashierPerms),
      throwsA(isA<StateError>()),
    );

    // Insufficient stock rejected (NO silent clamp to 0!)
    final tooBig = PharmacyInvoice(
      id: 'INV-2',
      invoiceNo: 'PH-1002',
      date: '2026-12-25',
      paymentMethod: 'نقد',
      invoiceType: InvoiceType.cash,
      customerName: 'عميل نقدي',
      pharmacistName: 'د. أحمد',
      enteredAt: '2026-12-25T10:05:00.000',
      updatedAt: '2026-12-25T10:05:00.000',
      lines: [
        PharmacyInvoiceLine(
          lineId: 'LINE-2',
          drugId: 'D-1',
          batchId: batchId,
          batchNo: 'LOT-2030',
          expiryDate: '2030-06-01',
          unit: DrugUnitKind.box,
          qty: 99,
          unitPrice: 2000.0,
        ),
      ],
    );
    await expectLater(
      adminWsA.postInvoice(tooBig, permissions: cashierPerms),
      throwsA(isA<StateError>()),
    );

    // Stock stayed intact at 200
    expect(
      (await adminWsA.getBatches(permissions: adminPerms)).single.baseUnitsQty,
      200,
    );

    // Verify SyncRecorder emitted official EntityKind.pharmacyInvoice with lines
    final invOps = await db.query(
      'operations',
      where: 'entity_type = ? AND entity_id = ?',
      whereArgs: [EntityKind.pharmacyInvoice.name, 'INV-1'],
    );
    expect(invOps.length, 1);
    final decodedPayload =
        jsonDecode('${invOps.single['payload']}') as Map<String, dynamic>;
    expect(decodedPayload['extra_fees'], 150.0);
    expect((decodedPayload['lines'] as List).length, 1);
  });

  test('applyRemoteOperation applies remote pharmacyDrug & pharmacyInvoice with lines',
      () async {
    final resolver = ConflictResolver();
    final ws = coreRepo.requireWorkspaceId;

    final drugOp = SyncOperation(
      id: 'op_ph_drug_1',
      deviceId: 'remote_dev',
      workspaceId: ws,
      userId: 1,
      entityType: EntityKind.pharmacyDrug,
      entityId: 'R-DRUG-1',
      opType: OpKind.create,
      version: 1,
      parentOpId: '',
      payload: const {
        'id': 'R-DRUG-1',
        'code': 'R-001',
        'trade_name': 'أوميبرازول 20',
        'scientific_name': 'أوميبرازول',
        'strips_per_box': 2,
        'units_per_strip': 7,
        'buy_price_box': 1000.0,
        'sell_price_box': 1500.0,
        'is_active': 1,
      },
      deviceTime: '2026-12-25T11:00:00.000',
      timestamp: '2026-12-25T11:00:00.000',
    );
    expect(await coreRepo.applyRemoteOperation(db, drugOp, resolver), isTrue);

    final invOp = SyncOperation(
      id: 'op_ph_inv_1',
      deviceId: 'remote_dev',
      workspaceId: ws,
      userId: 1,
      entityType: EntityKind.pharmacyInvoice,
      entityId: 'R-INV-1',
      opType: OpKind.create,
      version: 1,
      parentOpId: '',
      payload: const {
        'id': 'R-INV-1',
        'invoice_no': 'R-PH-001',
        'date': '2026-12-25',
        'payment_method': 'نقد',
        'invoice_type': 'cash',
        'customer_name': 'مريض عن بعد',
        'entered_at': '2026-12-25T11:05:00.000',
        'updated_at': '2026-12-25T11:05:00.000',
        'extra_fees': 50.0,
        'status': 'posted',
        'lines': [
          {
            'id': 'R-LINE-1',
            'drug_id': 'R-DRUG-1',
            'batch_id': 'R-BATCH-1',
            'batch_no': 'LOT-R1',
            'expiry_date': '2030-09-01',
            'unit': 'box',
            'qty': 1.0,
            'bonus_qty': 0.0,
            'unit_price': 1500.0,
          },
        ],
      },
      deviceTime: '2026-12-25T11:05:00.000',
      timestamp: '2026-12-25T11:05:00.000',
    );
    expect(await coreRepo.applyRemoteOperation(db, invOp, resolver), isTrue);

    final invRows = await db.query(
      PharmacyDbSchema.tableInvoices,
      where: 'id = ?',
      whereArgs: ['R-INV-1'],
    );
    expect(invRows.length, 1);
    expect(invRows.single['extra_fees'], 50.0);

    final lineRows = await db.query(
      PharmacyDbSchema.tableInvoiceLines,
      where: 'invoice_id = ?',
      whereArgs: ['R-INV-1'],
    );
    expect(lineRows.length, 1);
    expect(lineRows.single['id'], 'R-LINE-1');
  });

  test('Pharmacy template is exclusive: hidden from general drawers and empties drawer when pharmacy active', () {
    expect(isPharmacyBusinessActivity('صيدلية الشفاء'), isTrue);
    expect(isPharmacyBusinessActivity('pharmacy'), isTrue);
    expect(isPharmacyBusinessActivity('مستودع أدوية'), isTrue);
    expect(isPharmacyBusinessActivity('مطعم ومقهى'), isFalse);
    expect(isPharmacyBusinessActivity('بقالة'), isFalse);

    final defaultDrawer = DrawerItems.of(isOwner: true);
    expect(defaultDrawer.contains(AppScreen.pharmacy), isFalse);

    final pharmacyDrawer = DrawerItems.of(isOwner: true, isPharmacy: true);
    expect(pharmacyDrawer, isEmpty);
  });

  test('createQuickAccount uses global id and queues EntityKind.account sync op',
      () async {
    final accId = await adminWsA.createQuickAccount(
      name: 'عميل صيدلية سريع',
      kind: 'customer',
      phone: '777000111',
      currency: 'YER',
    );
    expect(accId, greaterThan(0));
    final qRows = await db.query(
      'operations',
      where: 'entity_type = ? AND entity_id = ?',
      whereArgs: ['account', '$accId'],
    );
    expect(qRows.length, 1);
    expect(qRows.single['op_type'], 'create');
    expect(qRows.single['workspace_id'], 'WS-A');
  });

  test('purgeUnusedDemoData records delete_ sync ops for removed demo rows',
      () async {
    await adminWsA.seedInitialDataIfEmpty();
    await db.delete('sync_queue');
    await db.delete('operations');
    final removed = await adminWsA.purgeUnusedDemoData();
    expect(removed, 6);
    final qRows = await db.query(
      'operations',
      where: 'op_type = ?',
      whereArgs: ['delete_'],
    );
    expect(qRows.length, 6);
    final drugDeletes =
        qRows.where((r) => r['entity_type'] == 'pharmacyDrug').length;
    final batchDeletes =
        qRows.where((r) => r['entity_type'] == 'pharmacyBatch').length;
    expect(drugDeletes, 3);
    expect(batchDeletes, 3);
  });

  test('saveHeldInvoice syncs held draft without touching stock and promotes on post',
      () async {
    await adminWsA.saveDrug(
      const PharmacyDrug(
        id: 'D-HELD',
        code: 'H-01',
        tradeName: 'دواء تجريبي',
        scientificName: 'مادة فعالة',
        stripsPerBox: 2,
        unitsPerStrip: 10,
        buyPriceBox: 1000,
        sellPriceBox: 1500,
      ),
      permissions: adminPerms,
    );
    await adminWsA.saveBatch(
      const PharmacyBatch(
        id: 'B-HELD',
        drugId: 'D-HELD',
        batchNo: 'LOT-H1',
        expiryDate: '2030-06-01',
        baseUnitsQty: 40,
        buyPricePerBox: 1000,
        sellPricePerBox: 1500,
      ),
      permissions: adminPerms,
    );

    final draft = PharmacyInvoice(
      id: 'INV-H1',
      invoiceNo: 'INV-00099',
      date: todayIso(),
      branchName: 'المركز الرئيسي',
      warehouseName: 'المخزن الرئيسي',
      cashboxCode: '1',
      cashboxName: 'الصندوق الرئيسي',
      paymentMethod: 'نقد',
      invoiceType: InvoiceType.cash,
      currency: 'YER',
      exchangeRate: 1.0,
      customerName: 'عميل نقدي',
      customerPhone: '',
      doctorName: '',
      prescriptionNo: '',
      insuranceCompany: '',
      insurancePercent: 0,
      referenceNo: '',
      linkedInvoiceNo: '',
      statement: '',
      pharmacistName: 'صيدلي',
      enteredDevice: 'dev_a',
      enteredAt: '2026-12-26T10:00:00',
      updatedAt: '2026-12-26T10:00:00',
      status: 'held',
      lines: const [
        PharmacyInvoiceLine(
          lineId: 'L-H1',
          drugId: 'D-HELD',
          batchId: 'B-HELD',
          batchNo: 'LOT-H1',
          expiryDate: '2030-06-01',
          unit: DrugUnitKind.box,
          qty: 1,
          unitPrice: 1500,
        ),
      ],
    );

    await adminWsA.saveHeldInvoice(draft, permissions: adminPerms);
    final bAfterHold = await adminWsA.getBatches(drugId: 'D-HELD', isAdmin: true);
    expect(bAfterHold.single.baseUnitsQty, 40);
    final movAfterHold = await adminWsA.getMovements();
    expect(movAfterHold, isEmpty);

    await adminWsA.postInvoice(draft, permissions: adminPerms);
    final invs = await adminWsA.getInvoices(permissions: adminPerms);
    expect(invs.single.status, 'posted');
    final bAfterPost = await adminWsA.getBatches(drugId: 'D-HELD', isAdmin: true);
    expect(bAfterPost.single.baseUnitsQty, 20);
  });

  test('CloudJoin snapshots, JSON backupTables and tablePurchases expected cols include all pharmacy data',
      () async {
    final cat =
        await CloudJoin.buildCatalogSnapshot(coreRepo, skipCatalogHeal: true);
    expect(cat.containsKey('pharmacy_drugs'), isTrue);

    final full = await CloudJoin.buildWorkspaceSnapshot(
      coreRepo,
      includeMediaThumbs: false,
      skipCatalogHeal: true,
    );
    for (final t in PharmacyDbSchema.allTables) {
      expect(full.containsKey(t), isTrue, reason: 'snapshot missing $t');
      expect(Repo.backupTables.contains(t), isTrue,
          reason: 'backupTables missing $t');
    }

    final purchaseCols = PharmacyDbSchema
        .tableExpectedColumns[PharmacyDbSchema.tablePurchases]!
        .keys
        .toSet();
    expect(
      purchaseCols.containsAll([
        'workspace_id',
        'doc_no',
        'supplier_invoice_no',
        'supplier_name',
        'warehouse_name',
        'date',
        'payment_method',
        'notes',
        'net_total',
        'entered_by',
        'entered_at',
        'updated_at',
        'deleted_at',
        'lines_json',
      ]),
      isTrue,
    );
  });

  test('anti-cascade-wipe guards protect existing drugs, batches, and posted invoices',
      () async {
    await adminWsA.saveDrug(
      const PharmacyDrug(
        id: 'D-UNIQ',
        code: 'U-100',
        tradeName: 'دواء فريد',
        scientificName: 'مادة',
        stripsPerBox: 2,
        unitsPerStrip: 10,
        buyPriceBox: 1000,
        sellPriceBox: 1500,
      ),
      permissions: adminPerms,
    );
    await adminWsA.saveBatch(
      const PharmacyBatch(
        id: 'B-UNIQ',
        drugId: 'D-UNIQ',
        batchNo: 'LOT-U1',
        expiryDate: '2030-08-01',
        baseUnitsQty: 50,
        buyPricePerBox: 1000,
        sellPricePerBox: 1500,
      ),
      permissions: adminPerms,
    );

    // Duplicate drug code with different id rejected without wiping D-UNIQ or its batch
    await expectLater(
      adminWsA.saveDrug(
        const PharmacyDrug(
          id: 'D-UNIQ-2',
          code: 'U-100',
          tradeName: 'دواء مكرر',
          scientificName: 'مادة',
        ),
        permissions: adminPerms,
      ),
      throwsA(isA<StateError>()),
    );
    expect((await adminWsA.getBatches(drugId: 'D-UNIQ', isAdmin: true)).single.baseUnitsQty, 50);

    // Duplicate batch_no with different id rejected
    await expectLater(
      adminWsA.saveBatch(
        const PharmacyBatch(
          id: 'B-UNIQ-2',
          drugId: 'D-UNIQ',
          batchNo: 'LOT-U1',
          expiryDate: '2031-01-01',
          baseUnitsQty: 10,
        ),
        permissions: adminPerms,
      ),
      throwsA(isA<StateError>()),
    );

    // deleteDrug blocks hard soft-delete while stock > 0, allows deactivateOnly
    await expectLater(
      adminWsA.deleteDrug('D-UNIQ', permissions: adminPerms, deactivateOnly: false),
      throwsA(isA<StateError>()),
    );
    await adminWsA.deleteDrug('D-UNIQ', permissions: adminPerms, deactivateOnly: true);
    expect(await adminWsA.getDrugs(permissions: adminPerms), isEmpty);
  });

  test('atomic quarantine, partial/full disposal, stocktake, supplier return, and real purchases work cleanly',
      () async {
    await adminWsA.saveDrug(
      const PharmacyDrug(
        id: 'D-OPS',
        code: 'OPS-1',
        tradeName: 'أملوديبين 5',
        scientificName: 'أملوديبين',
        stripsPerBox: 2,
        unitsPerStrip: 10,
        buyPriceBox: 1000,
        sellPriceBox: 1600,
      ),
      permissions: adminPerms,
    );

    // Reject expired batch purchase
    await expectLater(
      adminWsA.savePurchase(
        docNo: 'PUR-EXP',
        supplierName: 'مورد',
        supplierInvoiceNo: '',
        date: todayIso(),
        paymentMethod: 'نقد',
        notes: '',
        permissions: adminPerms,
        linesData: const [
          {
            'drugId': 'D-OPS',
            'batchNo': 'EXP-OLD',
            'expiryDate': '2020-01-01',
            'unit': 'box',
            'qty': 1,
            'bonusQty': 0,
            'unitBuyPrice': 1000,
          },
        ],
      ),
      throwsA(isA<StateError>()),
    );

    await adminWsA.savePurchase(
      docNo: 'PUR-OPS-1',
      supplierName: 'مورد الدواء',
      supplierInvoiceNo: 'SUP-77',
      warehouseName: 'المخزن الرئيسي 1',
      date: todayIso(),
      paymentMethod: 'آجل',
      notes: 'توريد تجريبي',
      permissions: adminPerms,
      linesData: const [
        {
          'drugId': 'D-OPS',
          'batchNo': 'LOT-OPS',
          'expiryDate': '2030-12-01',
          'unit': 'box',
          'qty': 5,
          'bonusQty': 0,
          'unitBuyPrice': 1000,
        },
      ],
    );

    final purchases = await adminWsA.getPurchases(permissions: adminPerms);
    expect(purchases.length, 1);
    expect(purchases.single.warehouseName, 'المخزن الرئيسي 1');
    expect(purchases.single.paymentMethod, 'credit');

    final bId = (await adminWsA.getBatches(drugId: 'D-OPS', isAdmin: true)).single.id;
    expect((await adminWsA.getBatches(drugId: 'D-OPS', isAdmin: true)).single.baseUnitsQty, 100);

    // Quarantine does not alter qty
    await adminWsA.setBatchQuarantine(
      batchId: bId,
      quarantined: true,
      permissions: adminPerms,
    );
    var b = (await adminWsA.getBatches(drugId: 'D-OPS', isAdmin: true)).single;
    expect(b.quarantined, isTrue);
    expect(b.baseUnitsQty, 100);

    // Partial disposal (15 units) logs disposal movement
    await adminWsA.disposeBatch(
      batchId: bId,
      disposeBaseUnitsQty: 15,
      reason: 'تلف تغليف',
      permissions: adminPerms,
      keepQuarantined: false,
    );
    b = (await adminWsA.getBatches(drugId: 'D-OPS', isAdmin: true)).single;
    expect(b.baseUnitsQty, 85);

    // Supplier return (25 units) logs supplierReturn
    await adminWsA.recordSupplierReturn(
      batchId: bId,
      returnBaseUnitsQty: 25,
      supplierName: 'مورد الدواء',
      reason: 'تبديل تشغيلة',
      permissions: adminPerms,
    );
    b = (await adminWsA.getBatches(drugId: 'D-OPS', isAdmin: true)).single;
    expect(b.baseUnitsQty, 60);

    // Stocktake adjustment to 55 (-5 units)
    final variance = await adminWsA.recordStocktakeAdjustment(
      batchId: bId,
      countedBaseUnits: 55,
      reason: 'جرد شهري',
      permissions: adminPerms,
    );
    expect(variance['diffBaseUnits'], -5);
    b = (await adminWsA.getBatches(drugId: 'D-OPS', isAdmin: true)).single;
    expect(b.baseUnitsQty, 55);

    final moves = await adminWsA.getMovements(permissions: adminPerms);
    final types = moves.map((m) => m.type).toSet();
    expect(types.contains(MovementType.disposal), isTrue);
    expect(types.contains(MovementType.supplierReturn), isTrue);
    expect(types.contains(MovementType.stocktake), isTrue);
  });

  test('postInvoice and savePurchase post linked entries to core transactions and cashbox_moves',
      () async {
    final nowIso = DateTime.now().toIso8601String();
    final cbId = await db.insert('cashboxes', {
      'workspace_id': 'WS-A',
      'name': 'درج الصيدلية',
      'kind': 'drawer',
      'currency': 'YER',
      'opening_balance': 0,
      'is_main': 1,
      'active': 1,
      'created_at': nowIso,
      'updated_at': nowIso,
    });
    final custId = await adminWsA.createQuickAccount(
      name: 'عميل آجل صيدلية',
      kind: 'customer',
      currency: 'YER',
    );
    final supId = await adminWsA.createQuickAccount(
      name: 'مورد صيدلية رئيسي',
      kind: 'supplier',
      currency: 'YER',
    );

    await adminWsA.saveDrug(
      const PharmacyDrug(
        id: 'D-GL',
        code: 'GL-1',
        tradeName: 'باراسيتامول GL',
        scientificName: 'باراسيتامول',
        stripsPerBox: 2,
        unitsPerStrip: 10,
        buyPriceBox: 1000,
        sellPriceBox: 2000,
      ),
      permissions: adminPerms,
    );

    // Cash purchase -> creates expense tx + out cashbox move
    await adminWsA.savePurchase(
      docNo: 'PUR-GL-1',
      supplierName: 'مورد صيدلية رئيسي',
      supplierInvoiceNo: 'S-1',
      supplierAccountId: supId,
      cashboxId: cbId,
      date: todayIso(),
      paymentMethod: 'نقد',
      notes: 'شراء نقدي',
      permissions: adminPerms,
      linesData: const [
        {
          'drugId': 'D-GL',
          'batchNo': 'LOT-GL',
          'expiryDate': '2030-10-01',
          'unit': 'box',
          'qty': 5,
          'bonusQty': 0,
          'unitBuyPrice': 1000,
        },
      ],
    );

    final bId = (await adminWsA.getBatches(drugId: 'D-GL', isAdmin: true)).single.id;

    // Mixed sale: 1000 cash + 1000 credit to customer
    await adminWsA.postInvoice(
      PharmacyInvoice(
        id: 'INV-GL-MIX',
        invoiceNo: 'PH-GL-1',
        date: todayIso(),
        paymentMethod: 'مختلط',
        invoiceType: InvoiceType.cash,
        customerName: 'عميل آجل صيدلية',
        customerAccountId: custId,
        cashboxId: cbId,
        paymentSplit: const PaymentSplit(cash: 1000, transfer: 0, credit: 1000),
        enteredAt: nowIso,
        updatedAt: nowIso,
        lines: [
          PharmacyInvoiceLine(
            lineId: 'L1',
            drugId: 'D-GL',
            batchId: bId,
            batchNo: 'LOT-GL',
            expiryDate: '2030-10-01',
            unit: DrugUnitKind.box,
            qty: 1,
            unitPrice: 2000,
          ),
        ],
      ),
      permissions: adminPerms,
    );

    final txRows = await db.query('transactions', where: 'workspace_id = ?', whereArgs: ['WS-A']);
    final moveRows = await db.query('cashbox_moves', where: 'workspace_id = ?', whereArgs: ['WS-A']);
    expect(txRows.length, greaterThanOrEqualTo(3)); // purchase + cash leg + credit leg
    expect(moveRows.any((m) => m['direction'] == 'out' && m['amount'] == 5000.0), isTrue);
    expect(moveRows.any((m) => m['direction'] == 'in' && m['amount'] == 1000.0), isTrue);

    final coreRepoWsA = Repo(
      databaseProvider: () async => db,
      deviceId: 'dev_a',
      workspaceId: 'WS-A',
    );
    // Customer balance in WS-A must reflect only the 1000 credit leg (cash leg must NOT alter debt).
    final custAcc = await coreRepoWsA.account(custId);
    expect(custAcc?.balance, 1000.0);
    // Cash refund supplier return must record cash inflow (OpType.revenue) without mutating supplier debt balance.
    await adminWsA.recordSupplierReturn(
      batchId: bId,
      returnBaseUnitsQty: 10,
      supplierName: 'مورد صيدلية رئيسي',
      supplierAccountId: supId,
      reason: 'استرجاع نقدي تشغيلة',
      permissions: adminPerms,
      isCashRefund: true,
      cashboxId: cbId,
      customRefundAmount: 500.0,
    );
    final supAccAfterCashRefund = await coreRepoWsA.account(supId);
    expect(supAccAfterCashRefund?.balance, 0.0);
    final moveRowsAfterRefund = await db.query('cashbox_moves', where: 'workspace_id = ?', whereArgs: ['WS-A']);
    expect(moveRowsAfterRefund.any((m) => m['direction'] == 'in' && m['amount'] == 500.0), isTrue);
    final txOpsAll = await db.query(
      'operations',
      where: 'workspace_id = ? AND entity_type = ?',
      whereArgs: ['WS-A', EntityKind.tx.name],
    );
    expect(txOpsAll.length, greaterThanOrEqualTo(4));
  });

  test('concurrent offline pharmacy batch sales reconcile via movement deltas without lost updates',
      () async {
    final resolver = ConflictResolver();
    const ws = 'WS-A';
    final baseTime = DateTime.now().toUtc().add(const Duration(minutes: 5));
    final ts1 = baseTime.toIso8601String();
    final ts2 = baseTime.add(const Duration(minutes: 5)).toIso8601String();
    final ts3 = baseTime.add(const Duration(minutes: 10)).toIso8601String();

    await adminWsA.saveDrug(
      const PharmacyDrug(
        id: 'D-DELTA',
        code: 'DLT-1',
        tradeName: 'دواء مزامنة تشغيلات',
        stripsPerBox: 1,
        unitsPerStrip: 10,
        buyPriceBox: 1000,
        sellPriceBox: 1500,
      ),
      permissions: adminPerms,
    );
    // Simulate Device A already at 90 after selling 10 from 100.
    await adminWsA.saveBatch(
      const PharmacyBatch(
        id: 'B-DELTA',
        drugId: 'D-DELTA',
        batchNo: 'LOT-DLT',
        expiryDate: '2030-12-31',
        baseUnitsQty: 90,
        buyPricePerBox: 1000,
        sellPricePerBox: 1500,
      ),
      permissions: adminPerms,
    );

    // Device B (offline) sold 5 from initial 100 -> pushed batch qty 95 + movement delta -5.
    final remoteBatchUpdate = SyncOperation(
      id: 'op_ph_b_delta_upd',
      deviceId: 'remote_dev_b',
      workspaceId: ws,
      userId: 1,
      entityType: EntityKind.pharmacyBatch,
      entityId: 'B-DELTA',
      opType: OpKind.update,
      version: 2,
      parentOpId: '',
      payload: {
        'id': 'B-DELTA',
        'drug_id': 'D-DELTA',
        'batch_no': 'LOT-DLT',
        'expiry_date': '2030-12-31',
        'base_units_qty': 95,
        'buy_price_per_box': 1000.0,
        'sell_price_per_box': 1600.0,
        'quarantined': 0,
        '__has_movement_delta': 1,
      },
      deviceTime: ts1,
      timestamp: ts1,
    );
    expect(await coreRepo.applyRemoteOperation(db, remoteBatchUpdate, resolver), isTrue);

    final afterBatchMeta = await adminWsA.getBatches(drugId: 'D-DELTA', isAdmin: true);
    expect(afterBatchMeta.single.baseUnitsQty, 90);
    expect(afterBatchMeta.single.sellPricePerBox, 1600.0);

    final remoteMov = SyncOperation(
      id: 'op_ph_mov_delta_1',
      deviceId: 'remote_dev_b',
      workspaceId: ws,
      userId: 1,
      entityType: EntityKind.pharmacyMovement,
      entityId: 'MOV-DLT-B1',
      opType: OpKind.create,
      version: 1,
      parentOpId: '',
      payload: {
        'id': 'MOV-DLT-B1',
        'date': '2026-12-27',
        'time': '10:00:00',
        'type': 'sale',
        'doc_no': 'PH-B1',
        'drug_id': 'D-DELTA',
        'drug_name': 'دواء مزامنة تشغيلات',
        'batch_id': 'B-DELTA',
        'batch_no': 'LOT-DLT',
        'delta_base_units': -5,
        'balance_after_base_units': 95,
        'note': 'بيع جهاز ب',
        'by_user': 'صيدلي ب',
        '__apply_batch_delta': 1,
      },
      deviceTime: ts2,
      timestamp: ts2,
    );
    expect(await coreRepo.applyRemoteOperation(db, remoteMov, resolver), isTrue);
    final afterMov = await adminWsA.getBatches(drugId: 'D-DELTA', isAdmin: true);
    expect(afterMov.single.baseUnitsQty, 85);

    // Re-applying duplicate movement must NOT double-deduct.
    await coreRepo.applyRemoteOperation(db, remoteMov, resolver);
    final afterDup = await adminWsA.getBatches(drugId: 'D-DELTA', isAdmin: true);
    expect(afterDup.single.baseUnitsQty, 85);

    // Quarantine-only update with stale qty=100 must quarantine without restoring stock.
    final remoteQuarantine = SyncOperation(
      id: 'op_ph_b_quar_1',
      deviceId: 'remote_dev_b',
      workspaceId: ws,
      userId: 1,
      entityType: EntityKind.pharmacyBatch,
      entityId: 'B-DELTA',
      opType: OpKind.update,
      version: 3,
      parentOpId: '',
      payload: {
        'id': 'B-DELTA',
        'drug_id': 'D-DELTA',
        'batch_no': 'LOT-DLT',
        'expiry_date': '2030-12-31',
        'base_units_qty': 100,
        'quarantined': 1,
        '__preserve_base_units_qty': 1,
      },
      deviceTime: ts3,
      timestamp: ts3,
    );
    expect(await coreRepo.applyRemoteOperation(db, remoteQuarantine, resolver), isTrue);
    final afterQuar = await adminWsA.getBatches(drugId: 'D-DELTA', isAdmin: true);
    expect(afterQuar.single.baseUnitsQty, 85);
    expect(afterQuar.single.quarantined, isTrue);
  });
}
