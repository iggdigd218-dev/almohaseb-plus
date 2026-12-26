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
}
