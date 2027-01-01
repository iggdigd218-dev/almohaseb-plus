// مستودع بيانات نشاط الصيدليات والمستودعات الطبية
// ينفذ معاملات sqflite الذرية ومربوط بجدولي operations و sync_queue باستخدام newGlobalId()
// مع حجب التكاليف وفق EffectivePermissions.isAdmin ومنع الترحيل المزدوج

import 'dart:convert';
import 'package:sqflite/sqflite.dart';

import '../core/database.dart';
import '../core/ids.dart';
import '../core/pharmacy_rules.dart';
import '../core/rbac.dart';
import 'pharmacy_db_schema.dart';

class PharmacyRepository {
  final Future<Database> Function()? _dbProvider;
  final String deviceId;
  final String workspaceId;
  final int? userId;

  PharmacyRepository({
    Future<Database> Function()? dbProvider,
    this.deviceId = 'local_device',
    this.workspaceId = defaultWorkspaceIdConst,
    this.userId,
  }) : _dbProvider = dbProvider;

  Future<Database> get _db async {
    if (_dbProvider != null) return await _dbProvider();
    return await AppDatabase.instance.database;
  }

  /// ضمان تهيئة جداول الصيدلية
  Future<void> ensureTables() async {
    final db = await _db;
    await PharmacyDbSchema.createPharmacyTables(db);
  }

  /// تسجيل عملية مزامنة في operations و sync_queue داخل Transaction
  Future<void> _recordOperation(
    DatabaseExecutor txn, {
    required String entityType,
    required String entityId,
    required String opType,
    required Map<String, dynamic> payload,
  }) async {
    final opId = newGlobalId().toString();
    final nowIso = DateTime.now().toIso8601String();

    final opRow = {
      'id': opId,
      'device_id': deviceId,
      'workspace_id': workspaceId,
      'user_id': userId,
      'entity_type': entityType,
      'entity_id': entityId,
      'op_type': opType,
      'version': 1,
      'parent_op_id': '',
      'payload': jsonEncode(payload),
      'device_time': nowIso,
      'server_time': '',
      'timestamp': nowIso,
      'synced': 0,
      'is_synced': 0,
      'is_pre_snapshot': 0,
    };

    try {
      await txn.insert('operations', opRow);
      await txn.insert(
        'sync_queue',
        {
          'operation_id': opId,
          'status': 'pending',
          'target': 'cloud',
          'attempts': 0,
          'last_error': '',
          'next_try_at': '',
          'created_at': nowIso,
          'updated_at': nowIso,
        },
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );
    } catch (_) {
      // إذا كانت جداول المزامنة غير مهيأة بعد أو في بيئة محلية مستقلة، تستمر المعاملة بأمان
    }
  }

  // ---------------------------------------------------------------------------
  // الأدوية (Pharmacy Drugs)
  // ---------------------------------------------------------------------------

  Future<List<PharmacyDrug>> getDrugs({
    bool includeInactive = false,
    bool isAdmin = false,
  }) async {
    await ensureTables();
    final db = await _db;
    final where = includeInactive ? null : 'is_active = 1';
    final rows = await db.query(PharmacyDbSchema.tableDrugs, where: where, orderBy: 'trade_name ASC');

    return rows.map((r) {
      final d = PharmacyDrug.fromMap(r);
      if (!isAdmin) {
        // حجب سعر الشراء عن غير المديرين
        return PharmacyDrug(
          id: d.id,
          code: d.code,
          tradeName: d.tradeName,
          scientificName: d.scientificName,
          strength: d.strength,
          dosageForm: d.dosageForm,
          manufacturer: d.manufacturer,
          category: d.category,
          barcodeBox: d.barcodeBox,
          barcodeStrip: d.barcodeStrip,
          stripsPerBox: d.stripsPerBox,
          unitsPerStrip: d.unitsPerStrip,
          shelfLocation: d.shelfLocation,
          coldChain: d.coldChain,
          controlLevel: d.controlLevel,
          minStockBoxes: d.minStockBoxes,
          preferredSupplier: d.preferredSupplier,
          buyPriceBox: 0.0, // محجوب
          sellPriceBox: d.sellPriceBox,
          sellPriceStrip: d.sellPriceStrip,
          sellPriceUnit: d.sellPriceUnit,
          dosageHint: d.dosageHint,
          isActive: d.isActive,
        );
      }
      return d;
    }).toList();
  }

  Future<void> saveDrug(
    PharmacyDrug drug, {
    required EffectivePermissions permissions,
  }) async {
    if (!permissions.isAdmin && !permissions.canManageItems) {
      throw StateError('عفواً، لا تملك صلاحية إدارة أو تعديل بيانات الأدوية.');
    }
    await ensureTables();
    final db = await _db;

    final id = drug.id.trim().isEmpty ? newGlobalId().toString() : drug.id;
    final d = PharmacyDrug(
      id: id,
      code: drug.code,
      tradeName: drug.tradeName,
      scientificName: drug.scientificName,
      strength: drug.strength,
      dosageForm: drug.dosageForm,
      manufacturer: drug.manufacturer,
      category: drug.category,
      barcodeBox: drug.barcodeBox,
      barcodeStrip: drug.barcodeStrip,
      stripsPerBox: drug.stripsPerBox,
      unitsPerStrip: drug.unitsPerStrip,
      shelfLocation: drug.shelfLocation,
      coldChain: drug.coldChain,
      controlLevel: drug.controlLevel,
      minStockBoxes: drug.minStockBoxes,
      preferredSupplier: drug.preferredSupplier,
      buyPriceBox: permissions.isAdmin ? drug.buyPriceBox : 0.0,
      sellPriceBox: drug.sellPriceBox,
      sellPriceStrip: drug.sellPriceStrip,
      sellPriceUnit: drug.sellPriceUnit,
      dosageHint: drug.dosageHint,
      isActive: drug.isActive,
    );

    await db.transaction((txn) async {
      await txn.insert(
        PharmacyDbSchema.tableDrugs,
        d.toMap(),
        conflictAlgorithm: ConflictAlgorithm.replace,
      );

      await _recordOperation(
        txn,
        entityType: 'pharmacy_drug',
        entityId: id,
        opType: 'save',
        payload: d.toMap(),
      );
    });
  }

  // ---------------------------------------------------------------------------
  // التشغيلات (Pharmacy Batches)
  // ---------------------------------------------------------------------------

  Future<List<PharmacyBatch>> getBatches({
    String? drugId,
    bool isAdmin = false,
  }) async {
    await ensureTables();
    final db = await _db;
    final where = drugId != null ? 'drug_id = ?' : null;
    final whereArgs = drugId != null ? [drugId] : null;

    final rows = await db.query(
      PharmacyDbSchema.tableBatches,
      where: where,
      whereArgs: whereArgs,
      orderBy: 'expiry_date ASC',
    );

    return rows.map((r) {
      final b = PharmacyBatch.fromMap(r);
      if (!isAdmin) {
        return b.copyWith(buyPricePerBox: 0.0);
      }
      return b;
    }).toList();
  }

  Future<void> saveBatch(
    PharmacyBatch batch, {
    required EffectivePermissions permissions,
  }) async {
    if (!permissions.isAdmin && !permissions.canManageItems) {
      throw StateError('عفواً، لا تملك صلاحية إضافة أو تعديل التشغيلات.');
    }
    await ensureTables();
    final db = await _db;
    final id = batch.id.trim().isEmpty ? newGlobalId().toString() : batch.id;
    final b = batch.copyWith(id: id);

    await db.transaction((txn) async {
      await txn.insert(
        PharmacyDbSchema.tableBatches,
        b.toMap(),
        conflictAlgorithm: ConflictAlgorithm.replace,
      );

      await _recordOperation(
        txn,
        entityType: 'pharmacy_batch',
        entityId: id,
        opType: 'save',
        payload: b.toMap(),
      );
    });
  }

  // ---------------------------------------------------------------------------
  // فواتير نقطة البيع والمرتجعات (Pharmacy Invoices & Lines)
  // ---------------------------------------------------------------------------

  Future<void> postInvoice(
    PharmacyInvoice invoice, {
    required EffectivePermissions permissions,
    String? enteredDevice,
  }) async {
    await ensureTables();
    final db = await _db;

    // 1. التحقق من منع الترحيل المزدوج
    final existing = await db.query(
      PharmacyDbSchema.tableInvoices,
      columns: ['id', 'status'],
      where: 'invoice_no = ?',
      whereArgs: [invoice.invoiceNo],
    );
    if (existing.isNotEmpty && existing.first['status'] == 'posted') {
      throw StateError('الفاتورة رقم (${invoice.invoiceNo}) مرحّلة مسبقاً ولا يمكن إعادة ترحيلها.');
    }

    final drugs = await getDrugs(isAdmin: true);
    final batches = await getBatches(isAdmin: true);
    final allInvoices = await getInvoices();

    // 2. التحقق من القواعد المحاسبية والصيدلانية
    final val = validatePharmacyInvoice(
      invoiceType: invoice.invoiceType,
      paymentMethod: invoice.paymentMethod,
      customerName: invoice.customerName,
      doctorName: invoice.doctorName,
      prescriptionNo: invoice.prescriptionNo,
      insuranceCompany: invoice.insuranceCompany,
      insurancePercent: invoice.insurancePercent,
      discountPercent: invoice.discountPercent,
      extraFees: invoice.extraFees,
      paymentSplit: invoice.paymentSplit,
      linkedInvoiceNo: invoice.linkedInvoiceNo,
      invoiceId: invoice.id,
      lines: invoice.lines,
      drugs: drugs,
      batches: batches,
      refDateIso: invoice.date,
      allInvoices: allInvoices,
    );

    if (!val.ok) {
      throw StateError(val.errors.join(' | '));
    }

    final invoiceId = invoice.id.trim().isEmpty ? newGlobalId().toString() : invoice.id;
    final nowIso = DateTime.now().toIso8601String();
    final device = enteredDevice ?? deviceId;

    await db.transaction((txn) async {
      // أ) حفظ الفاتورة
      final invoiceMap = {
        'id': invoiceId,
        'invoice_no': invoice.invoiceNo,
        'date': invoice.date,
        'branch_name': invoice.branchName,
        'warehouse_name': invoice.warehouseName,
        'cashbox_code': invoice.cashboxCode,
        'cashbox_name': invoice.cashboxName,
        'payment_method': invoice.paymentMethod,
        'invoice_type': invoice.invoiceType.key,
        'currency': invoice.currency,
        'exchange_rate': invoice.exchangeRate,
        'customer_name': invoice.customerName,
        'customer_phone': invoice.customerPhone,
        'doctor_name': invoice.doctorName,
        'prescription_no': invoice.prescriptionNo,
        'insurance_company': invoice.insuranceCompany,
        'insurance_percent': invoice.insurancePercent,
        'reference_no': invoice.referenceNo,
        'linked_invoice_no': invoice.linkedInvoiceNo,
        'statement': invoice.statement,
        'pharmacist_name': invoice.pharmacistName,
        'entered_device': device,
        'entered_at': invoice.enteredAt.isNotEmpty ? invoice.enteredAt : nowIso,
        'updated_at': nowIso,
        'print_count': invoice.printCount,
        'discount_percent': invoice.discountPercent,
        'extraFees': invoice.extraFees,
        'payment_split_json': invoice.paymentSplit != null ? jsonEncode(invoice.paymentSplit!.toMap()) : '',
        'status': 'posted',
      };

      await txn.insert(
        PharmacyDbSchema.tableInvoices,
        invoiceMap,
        conflictAlgorithm: ConflictAlgorithm.replace,
      );

      // ب) حفظ البنود وتحديث أرصدة التشغيلات وتسجيل الحركات
      await txn.delete(
        PharmacyDbSchema.tableInvoiceLines,
        where: 'invoice_id = ?',
        whereArgs: [invoiceId],
      );

      final isReturn = invoice.invoiceType == InvoiceType.return_;
      final sign = isReturn ? 1 : -1;
      final movType = isReturn ? MovementType.saleReturn : MovementType.sale;

      for (final line in invoice.lines) {
        final lineId = line.lineId.trim().isEmpty ? newGlobalId().toString() : line.lineId;
        await txn.insert(
          PharmacyDbSchema.tableInvoiceLines,
          line.toMap(invoiceId),
        );

        final drug = drugs.firstWhere((d) => d.id == line.drugId);
        final baseUnitsDelta = toBaseUnits(drug, line.qty + line.bonusQty, line.unit);

        // جلب الرصيد الحالي للتشغيلة
        final batchRows = await txn.query(
          PharmacyDbSchema.tableBatches,
          where: 'id = ?',
          whereArgs: [line.batchId],
        );
        final currentQty = batchRows.isNotEmpty ? (batchRows.first['base_units_qty'] as num).toInt() : 0;
        final newQty = (currentQty + (sign * baseUnitsDelta)).clamp(0, 999999999);

        await txn.update(
          PharmacyDbSchema.tableBatches,
          {'base_units_qty': newQty},
          where: 'id = ?',
          whereArgs: [line.batchId],
        );

        // تسجيل حركة الدواء
        await txn.insert(
          PharmacyDbSchema.tableMovements,
          {
            'id': newGlobalId().toString(),
            'date': invoice.date,
            'time': nowIso.substring(11, 19),
            'type': movType.key,
            'doc_no': invoice.invoiceNo,
            'drug_id': drug.id,
            'drug_name': drug.tradeName,
            'batch_id': line.batchId,
            'batch_no': line.batchNo,
            'delta_base_units': sign * baseUnitsDelta,
            'balance_after_base_units': newQty,
            'note': line.note.isNotEmpty ? line.note : (isReturn ? 'مرتجع بيع' : 'صرف مبيعات'),
            'by_user': invoice.pharmacistName,
          },
        );
      }

      // تسجيل العملية في طابور المزامنة
      await _recordOperation(
        txn,
        entityType: 'pharmacy_invoice',
        entityId: invoiceId,
        opType: 'post',
        payload: invoiceMap,
      );
    });
  }

  Future<List<PharmacyInvoice>> getInvoices({String? dateFilter}) async {
    await ensureTables();
    final db = await _db;
    final where = dateFilter != null ? 'date = ?' : null;
    final whereArgs = dateFilter != null ? [dateFilter] : null;

    final rows = await db.query(
      PharmacyDbSchema.tableInvoices,
      where: where,
      whereArgs: whereArgs,
      orderBy: 'entered_at DESC',
    );

    final invoices = <PharmacyInvoice>[];
    for (final r in rows) {
      final invId = (r['id'] ?? '').toString();
      final lineRows = await db.query(
        PharmacyDbSchema.tableInvoiceLines,
        where: 'invoice_id = ?',
        whereArgs: [invId],
      );

      final lines = lineRows.map((lr) => PharmacyInvoiceLine.fromMap(lr)).toList();
      PaymentSplit? split;
      final splitJson = (r['payment_split_json'] ?? '').toString();
      if (splitJson.isNotEmpty) {
        try {
          split = PaymentSplit.fromMap(jsonDecode(splitJson));
        } catch (_) {}
      }

      invoices.add(PharmacyInvoice(
        id: invId,
        invoiceNo: (r['invoice_no'] ?? '').toString(),
        date: (r['date'] ?? '').toString(),
        branchName: (r['branch_name'] ?? '').toString(),
        warehouseName: (r['warehouse_name'] ?? '').toString(),
        cashboxCode: (r['cashbox_code'] ?? '').toString(),
        cashboxName: (r['cashbox_name'] ?? '').toString(),
        paymentMethod: (r['payment_method'] ?? 'نقد').toString(),
        invoiceType: InvoiceType.fromName((r['invoice_type'] ?? 'cash').toString()),
        currency: (r['currency'] ?? 'YER').toString(),
        exchangeRate: (r['exchange_rate'] as num?)?.toDouble() ?? 1.0,
        customerName: (r['customer_name'] ?? 'عميل نقدي').toString(),
        customerPhone: (r['customer_phone'] ?? '').toString(),
        doctorName: (r['doctor_name'] ?? '').toString(),
        prescriptionNo: (r['prescription_no'] ?? '').toString(),
        insuranceCompany: (r['insurance_company'] ?? '').toString(),
        insurancePercent: (r['insurance_percent'] as num?)?.toDouble() ?? 0.0,
        referenceNo: (r['reference_no'] ?? '').toString(),
        linkedInvoiceNo: (r['linked_invoice_no'] ?? '').toString(),
        statement: (r['statement'] ?? '').toString(),
        pharmacistName: (r['pharmacist_name'] ?? '').toString(),
        enteredDevice: (r['entered_device'] ?? '').toString(),
        enteredAt: (r['entered_at'] ?? '').toString(),
        updatedAt: (r['updated_at'] ?? '').toString(),
        printCount: (r['print_count'] as num?)?.toInt() ?? 0,
        discountPercent: (r['discount_percent'] as num?)?.toDouble() ?? 0.0,
        extraFees: (r['extra_fees'] as num?)?.toDouble() ?? 0.0,
        paymentSplit: split,
        status: (r['status'] ?? 'posted').toString(),
        lines: lines,
      ));
    }
    return invoices;
  }

  // ---------------------------------------------------------------------------
  // فواتير الشراء والبونص ومتوسط التكلفة المرجح
  // ---------------------------------------------------------------------------

  Future<void> savePurchase({
    required String docNo,
    required String supplierName,
    required String supplierInvoiceNo,
    required String date,
    required String paymentMethod,
    required String notes,
    required List<Map<String, dynamic>> linesData,
    required EffectivePermissions permissions,
    String? enteredBy,
  }) async {
    if (!permissions.isAdmin && !permissions.canManageItems) {
      throw StateError('عفواً، لا تملك صلاحية تسجيل فواتير الشراء للمنشأة.');
    }
    await ensureTables();
    final db = await _db;
    final purchaseId = newGlobalId().toString();
    final nowIso = DateTime.now().toIso8601String();
    final user = enteredBy ?? permissions.email;

    double netTotal = 0.0;
    for (final l in linesData) {
      final qty = (l['qty'] as num?)?.toDouble() ?? 0.0;
      final price = (l['unitBuyPrice'] ?? l['unit_buy_price'] as num?)?.toDouble() ?? 0.0;
      netTotal += qty * price;
    }

    await db.transaction((txn) async {
      await txn.insert(
        PharmacyDbSchema.tablePurchases,
        {
          'id': purchaseId,
          'doc_no': docNo,
          'supplier_invoice_no': supplierInvoiceNo,
          'supplier_name': supplierName,
          'warehouse_name': 'المستودع الرئيسي',
          'date': date,
          'payment_method': paymentMethod,
          'notes': notes,
          'net_total': roundMoney(netTotal),
          'entered_by': user,
          'entered_at': nowIso,
          'lines_json': jsonEncode(linesData),
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );

      final drugs = await getDrugs(isAdmin: true);

      for (final l in linesData) {
        final drugId = (l['drugId'] ?? l['drug_id']).toString();
        final batchNo = (l['batchNo'] ?? l['batch_no']).toString();
        final expiryDate = (l['expiryDate'] ?? l['expiry_date']).toString();
        final unit = DrugUnitKind.fromName((l['unit'] ?? 'box').toString());
        final qty = (l['qty'] as num).toDouble();
        final bonusQty = (l['bonusQty'] ?? l['bonus_qty'] as num?)?.toDouble() ?? 0.0;
        final unitBuyPrice = (l['unitBuyPrice'] ?? l['unit_buy_price'] as num).toDouble();
        final sellPriceBox = (l['sellPriceBox'] ?? l['sell_price_box'] as num?)?.toDouble() ?? 0.0;

        final drug = drugs.firstWhere((d) => d.id == drugId);
        final baseUnitsIn = toBaseUnits(drug, qty + bonusQty, unit);
        final effectiveCostPerUnit = effectiveUnitCostWithBonus(qty, bonusQty, unitBuyPrice);
        final effectiveCostBox = (effectiveCostPerUnit * baseUnitsPerBox(drug) / packFactorForUnit(drug, unit));

        // فحص وجود تشغيلة سابقة بنفس الرقم لتطبيق متوسط التكلفة المرجح
        final existingBatchRows = await txn.query(
          PharmacyDbSchema.tableBatches,
          where: 'drug_id = ? AND batch_no = ?',
          whereArgs: [drugId, batchNo],
        );

        String batchId;
        int finalBaseQty;
        if (existingBatchRows.isNotEmpty) {
          final old = existingBatchRows.first;
          batchId = (old['id'] ?? '').toString();
          final oldQty = (old['base_units_qty'] as num).toInt();
          final oldCostBox = (old['buy_price_per_box'] as num).toDouble();
          final blendedCostBox = computeWeightedAverageCost(oldQty, oldCostBox, baseUnitsIn, effectiveCostBox);
          finalBaseQty = oldQty + baseUnitsIn;

          await txn.update(
            PharmacyDbSchema.tableBatches,
            {
              'base_units_qty': finalBaseQty,
              'buy_price_per_box': blendedCostBox,
              'sell_price_per_box': sellPriceBox > 0 ? sellPriceBox : old['sell_price_per_box'],
              'expiry_date': expiryDate,
              'supplier_name': supplierName,
            },
            where: 'id = ?',
            whereArgs: [batchId],
          );
        } else {
          batchId = newGlobalId().toString();
          finalBaseQty = baseUnitsIn;

          await txn.insert(
            PharmacyDbSchema.tableBatches,
            {
              'id': batchId,
              'drug_id': drugId,
              'batch_no': batchNo,
              'mfg_date': (l['mfgDate'] ?? l['mfg_date'] ?? '').toString(),
              'expiry_date': expiryDate,
              'base_units_qty': finalBaseQty,
              'buy_price_per_box': roundMoney(effectiveCostBox),
              'sell_price_per_box': sellPriceBox > 0 ? sellPriceBox : drug.sellPriceBox,
              'supplier_name': supplierName,
              'received_at': date,
              'quarantined': 0,
            },
          );
        }

        // تسجيل حركة توريد
        await txn.insert(
          PharmacyDbSchema.tableMovements,
          {
            'id': newGlobalId().toString(),
            'date': date,
            'time': nowIso.substring(11, 19),
            'type': MovementType.purchase.key,
            'doc_no': docNo,
            'drug_id': drug.id,
            'drug_name': drug.tradeName,
            'batch_id': batchId,
            'batch_no': batchNo,
            'delta_base_units': baseUnitsIn,
            'balance_after_base_units': finalBaseQty,
            'note': 'فاتورة شراء من $supplierName (بونص: $bonusQty)',
            'by_user': user,
          },
        );
      }

      await _recordOperation(
        txn,
        entityType: 'pharmacy_purchase',
        entityId: purchaseId,
        opType: 'create',
        payload: {
          'doc_no': docNo,
          'supplier_name': supplierName,
          'net_total': netTotal,
          'date': date,
        },
      );
    });
  }

  // ---------------------------------------------------------------------------
  // إغلاق الوردية والمطابقة النقدية
  // ---------------------------------------------------------------------------

  Future<void> saveShiftClose(
    ShiftCloseRecord shift, {
    required EffectivePermissions permissions,
  }) async {
    await ensureTables();
    final db = await _db;
    final id = shift.id.trim().isEmpty ? newGlobalId().toString() : shift.id;

    await db.transaction((txn) async {
      await txn.insert(
        PharmacyDbSchema.tableShifts,
        {
          'id': id,
          'doc_no': shift.docNo,
          'date': shift.date,
          'closed_at': shift.closedAt,
          'pharmacist_name': shift.pharmacistName,
          'device_id': shift.deviceId,
          'invoice_count': shift.invoiceCount,
          'cash_sales': shift.cashSales,
          'transfer_sales': shift.transferSales,
          'credit_sales': shift.creditSales,
          'insurance_share': shift.insuranceShare,
          'returns_total': shift.returnsTotal,
          'expected_cash': shift.expectedCash,
          'counted_cash': shift.countedCash,
          'variance': shift.variance,
          'notes': shift.notes,
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );

      await _recordOperation(
        txn,
        entityType: 'pharmacy_shift',
        entityId: id,
        opType: 'close',
        payload: {
          'doc_no': shift.docNo,
          'expected_cash': shift.expectedCash,
          'counted_cash': shift.countedCash,
          'variance': shift.variance,
        },
      );
    });
  }

  Future<List<ShiftCloseRecord>> getShifts() async {
    await ensureTables();
    final db = await _db;
    final rows = await db.query(PharmacyDbSchema.tableShifts, orderBy: 'closed_at DESC');
    return rows
        .map((r) => ShiftCloseRecord(
              id: (r['id'] ?? '').toString(),
              docNo: (r['doc_no'] ?? '').toString(),
              date: (r['date'] ?? '').toString(),
              closedAt: (r['closed_at'] ?? '').toString(),
              pharmacistName: (r['pharmacist_name'] ?? '').toString(),
              deviceId: (r['device_id'] ?? '').toString(),
              invoiceCount: (r['invoice_count'] as num?)?.toInt() ?? 0,
              cashSales: (r['cash_sales'] as num?)?.toDouble() ?? 0.0,
              transferSales: (r['transfer_sales'] as num?)?.toDouble() ?? 0.0,
              creditSales: (r['credit_sales'] as num?)?.toDouble() ?? 0.0,
              insuranceShare: (r['insurance_share'] as num?)?.toDouble() ?? 0.0,
              returnsTotal: (r['returns_total'] as num?)?.toDouble() ?? 0.0,
              expectedCash: (r['expected_cash'] as num?)?.toDouble() ?? 0.0,
              countedCash: (r['counted_cash'] as num?)?.toDouble() ?? 0.0,
              variance: (r['variance'] as num?)?.toDouble() ?? 0.0,
              notes: (r['notes'] ?? '').toString(),
            ))
        .toList();
  }

  // ---------------------------------------------------------------------------
  // حركات المخزون وسجل الوصفات
  // ---------------------------------------------------------------------------

  Future<List<DrugMovementRecord>> getMovements({String? drugId}) async {
    await ensureTables();
    final db = await _db;
    final where = drugId != null ? 'drug_id = ?' : null;
    final whereArgs = drugId != null ? [drugId] : null;

    final rows = await db.query(
      PharmacyDbSchema.tableMovements,
      where: where,
      whereArgs: whereArgs,
      orderBy: 'date DESC, time DESC',
    );

    return rows
        .map((r) => DrugMovementRecord(
              id: (r['id'] ?? '').toString(),
              date: (r['date'] ?? '').toString(),
              time: (r['time'] ?? '').toString(),
              type: MovementType.fromName((r['type'] ?? 'sale').toString()),
              docNo: (r['doc_no'] ?? '').toString(),
              drugId: (r['drug_id'] ?? '').toString(),
              drugName: (r['drug_name'] ?? '').toString(),
              batchId: (r['batch_id'] ?? '').toString(),
              batchNo: (r['batch_no'] ?? '').toString(),
              deltaBaseUnits: (r['delta_base_units'] as num?)?.toInt() ?? 0,
              balanceAfterBaseUnits: (r['balance_after_base_units'] as num?)?.toInt() ?? 0,
              note: (r['note'] ?? '').toString(),
              byUser: (r['by_user'] ?? '').toString(),
            ))
        .toList();
  }

  /// بذر بيانات تجريبية افتراضية إذا كانت الجداول فارغة لأول تشغيل
  Future<void> seedInitialDataIfEmpty() async {
    await ensureTables();
    final db = await _db;
    final count = Sqflite.firstIntValue(await db.rawQuery('SELECT COUNT(*) FROM ${PharmacyDbSchema.tableDrugs}')) ?? 0;
    if (count > 0) return;

    final initialDrugs = <PharmacyDrug>[
      const PharmacyDrug(
        id: 'PH-DRUG-001',
        code: '001-1010',
        tradeName: 'أموكسيل 500',
        scientificName: 'أموكسيسيلين',
        strength: '500 مجم',
        dosageForm: 'كبسولات',
        manufacturer: 'جي إس كيه (GSK)',
        category: 'مضادات حيوية',
        barcodeBox: '6281001001012',
        barcodeStrip: '6281001001013',
        stripsPerBox: 2,
        unitsPerStrip: 10,
        shelfLocation: 'A-04',
        coldChain: false,
        controlLevel: DrugControlLevel.rx,
        minStockBoxes: 10,
        preferredSupplier: 'مؤسسة الشفاء للأدوية',
        buyPriceBox: 1800.0,
        sellPriceBox: 2400.0,
        sellPriceStrip: 1250.0,
        sellPriceUnit: 130.0,
        dosageHint: 'كبسولة كل 8 ساعات بعد الأكل لمدة 7 أيام',
      ),
      const PharmacyDrug(
        id: 'PH-DRUG-002',
        code: '001-1022',
        tradeName: 'بنادول إكسترا',
        scientificName: 'باراسيتامول + كافيين',
        strength: '500 / 65 مجم',
        dosageForm: 'أقراص',
        manufacturer: 'هاليون (Haleon)',
        category: 'مسكنات وخافضات حرارة',
        barcodeBox: '6281001002019',
        barcodeStrip: '6281001002026',
        stripsPerBox: 2,
        unitsPerStrip: 12,
        shelfLocation: 'B-01',
        coldChain: false,
        controlLevel: DrugControlLevel.otc,
        minStockBoxes: 15,
        preferredSupplier: 'شركة اليمامة الطبية',
        buyPriceBox: 1200.0,
        sellPriceBox: 1600.0,
        sellPriceStrip: 850.0,
        sellPriceUnit: 75.0,
        dosageHint: 'قرص إلى قرصين كل 6 ساعات عند اللزوم (بحد أقصى 8 أقراص يومياً)',
      ),
      const PharmacyDrug(
        id: 'PH-DRUG-003',
        code: '001-1091',
        tradeName: 'ليريكا 75',
        scientificName: 'بريجابالين',
        strength: '75 مجم',
        dosageForm: 'كبسولات',
        manufacturer: 'فايزر (Pfizer)',
        category: 'أدوية الجهاز العصبي والمراقبة',
        barcodeBox: '6281001003016',
        barcodeStrip: '6281001003023',
        stripsPerBox: 4,
        unitsPerStrip: 14,
        shelfLocation: 'خزنة-02',
        coldChain: false,
        controlLevel: DrugControlLevel.controlled,
        minStockBoxes: 5,
        preferredSupplier: 'الشركة العالمية للأدوية',
        buyPriceBox: 7800.0,
        sellPriceBox: 9400.0,
        sellPriceStrip: 2400.0,
        sellPriceUnit: 190.0,
        dosageHint: 'دواء مراقب — كبسولة مساءً بأمر الطبيب فقط',
      ),
    ];

    final initialBatches = <PharmacyBatch>[
      const PharmacyBatch(
        id: 'PH-BATCH-001',
        drugId: 'PH-DRUG-001',
        batchNo: 'AMX-2027',
        mfgDate: '2025-06-01',
        expiryDate: '2027-06-01',
        baseUnitsQty: 240, // 12 boxes
        buyPricePerBox: 1800.0,
        sellPricePerBox: 2400.0,
        supplierName: 'مؤسسة الشفاء للأدوية',
        receivedAt: '2025-08-01',
      ),
      const PharmacyBatch(
        id: 'PH-BATCH-002',
        drugId: 'PH-DRUG-002',
        batchNo: 'PAN-2028',
        mfgDate: '2025-01-01',
        expiryDate: '2028-01-01',
        baseUnitsQty: 480, // 20 boxes
        buyPricePerBox: 1200.0,
        sellPricePerBox: 1600.0,
        supplierName: 'شركة اليمامة الطبية',
        receivedAt: '2025-02-15',
      ),
      const PharmacyBatch(
        id: 'PH-BATCH-003',
        drugId: 'PH-DRUG-003',
        batchNo: 'LYR-2027',
        mfgDate: '2025-05-01',
        expiryDate: '2027-11-01',
        baseUnitsQty: 224, // 4 boxes
        buyPricePerBox: 7800.0,
        sellPricePerBox: 9400.0,
        supplierName: 'الشركة العالمية للأدوية',
        receivedAt: '2025-06-10',
      ),
    ];

    await db.transaction((txn) async {
      for (final d in initialDrugs) {
        await txn.insert(PharmacyDbSchema.tableDrugs, d.toMap());
      }
      for (final b in initialBatches) {
        await txn.insert(PharmacyDbSchema.tableBatches, b.toMap());
      }
    });
  }
}
