// مستودع بيانات نشاط الصيدليات والمستودعات الطبية
// معاملات sqflite ذرية، معزولة لكل منشأة (workspace_id)، ومربوطة بـ SyncRecorder
// مع إنفاذ RBAC وحجب التكاليف عن غير المديرين ومنع البيع بالسالب والترحيل المزدوج

import 'dart:convert';
import 'package:sqflite/sqflite.dart';

import '../core/database.dart';
import '../core/diagnostic_logger.dart';
import '../core/ids.dart';
import '../core/pharmacy_rules.dart';
import '../core/rbac.dart';
import 'pharmacy_db_schema.dart';
import 'sync/operation.dart';
import 'sync/recorder.dart';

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

  String get _effectiveWorkspaceId {
    final clean = workspaceId.trim();
    return clean.isEmpty ? defaultWorkspaceIdConst : clean;
  }

  Future<Database> get _db async {
    if (_dbProvider != null) return await _dbProvider();
    return await AppDatabase.instance.database;
  }

  /// ضمان تهيئة وترقية جداول الصيدلية (Idempotent)
  Future<void> ensureTables() async {
    final db = await _db;
    await PharmacyDbSchema.createPharmacyTables(db);
  }

  void _requireActive(EffectivePermissions permissions) {
    if (!permissions.isActive) {
      throw StateError('تم تعطيل هذا الحساب ولا يمكنه الوصول إلى بيانات الصيدلية.');
    }
  }

  void _requireCatalogManager(EffectivePermissions permissions, String actionAr) {
    _requireActive(permissions);
    if (!permissions.isAdmin && !permissions.canManageItems) {
      throw StateError('عفواً، لا تملك صلاحية $actionAr.');
    }
  }

  static String _timeOf(String iso) =>
      iso.length >= 19 ? iso.substring(11, 19) : '00:00:00';

  static double _asDouble(Object? raw, {double fallback = 0.0}) {
    if (raw is num) {
      final v = raw.toDouble();
      return v.isFinite ? v : fallback;
    }
    final parsed = double.tryParse('${raw ?? ''}'.trim());
    return (parsed != null && parsed.isFinite) ? parsed : fallback;
  }

  static PharmacyDrug _maskDrugCost(PharmacyDrug d) => PharmacyDrug(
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
        buyPriceBox: 0.0,
        sellPriceBox: d.sellPriceBox,
        sellPriceStrip: d.sellPriceStrip,
        sellPriceUnit: d.sellPriceUnit,
        dosageHint: d.dosageHint,
        isActive: d.isActive,
      );

  /// تسجيل عملية مزامنة عبر SyncRecorder الرسمي داخل نفس المعاملة الذرية
  Future<void> _recordSync(
    Transaction txn, {
    required EntityKind entityType,
    required String entityId,
    required OpKind opType,
    required Map<String, Object?> payload,
  }) async {
    final recorder = await SyncRecorder.forTransaction(
      txn,
      deviceId: deviceId,
      workspaceId: _effectiveWorkspaceId,
      userId: userId,
    );
    await recorder.record(
      entityType: entityType,
      entityId: entityId,
      opType: opType,
      payload: payload,
    );
  }

  Future<List<PharmacyDrug>> _queryDrugs(
    DatabaseExecutor db, {
    bool includeInactive = false,
    bool isAdmin = false,
  }) async {
    final ws = _effectiveWorkspaceId;
    final where = includeInactive
        ? "workspace_id = ? AND COALESCE(deleted_at, '') = ''"
        : "workspace_id = ? AND COALESCE(deleted_at, '') = '' AND is_active = 1";
    final rows = await db.query(
      PharmacyDbSchema.tableDrugs,
      where: where,
      whereArgs: [ws],
      orderBy: 'trade_name ASC',
    );
    return rows.map((r) {
      final d = PharmacyDrug.fromMap(r);
      return isAdmin ? d : _maskDrugCost(d);
    }).toList();
  }

  Future<List<PharmacyBatch>> _queryBatches(
    DatabaseExecutor db, {
    String? drugId,
    bool isAdmin = false,
  }) async {
    final ws = _effectiveWorkspaceId;
    final hasDrug = drugId != null && drugId.trim().isNotEmpty;
    final where = hasDrug
        ? "workspace_id = ? AND COALESCE(deleted_at, '') = '' AND drug_id = ?"
        : "workspace_id = ? AND COALESCE(deleted_at, '') = ''";
    final whereArgs = hasDrug ? [ws, drugId] : [ws];
    final rows = await db.query(
      PharmacyDbSchema.tableBatches,
      where: where,
      whereArgs: whereArgs,
      orderBy: 'expiry_date ASC',
    );
    return rows.map((r) {
      final b = PharmacyBatch.fromMap(r);
      return isAdmin ? b : b.copyWith(buyPricePerBox: 0.0);
    }).toList();
  }

  Future<List<PharmacyInvoice>> _queryInvoices(
    DatabaseExecutor db, {
    String? dateFilter,
  }) async {
    final ws = _effectiveWorkspaceId;
    final hasDate = dateFilter != null && dateFilter.trim().isNotEmpty;
    final where = hasDate
        ? "workspace_id = ? AND COALESCE(deleted_at, '') = '' AND date = ?"
        : "workspace_id = ? AND COALESCE(deleted_at, '') = ''";
    final whereArgs = hasDate ? [ws, dateFilter] : [ws];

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
        where: "workspace_id = ? AND COALESCE(deleted_at, '') = '' AND invoice_id = ?",
        whereArgs: [ws, invId],
      );
      final lines = lineRows.map((lr) => PharmacyInvoiceLine.fromMap(lr)).toList();
      PaymentSplit? split;
      final splitJson = (r['payment_split_json'] ?? '').toString().trim();
      if (splitJson.isNotEmpty) {
        try {
          final decoded = jsonDecode(splitJson);
          if (decoded is Map) {
            split = PaymentSplit.fromMap(Map<String, dynamic>.from(decoded));
          }
        } catch (e, st) {
          DiagnosticLogger.instance.recordError(
            'pharmacy.repo.parseSplit.$invId',
            e,
            stackTrace: st,
          );
        }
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
        exchangeRate: _asDouble(r['exchange_rate'], fallback: 1.0),
        customerName: (r['customer_name'] ?? 'عميل نقدي').toString(),
        customerPhone: (r['customer_phone'] ?? '').toString(),
        doctorName: (r['doctor_name'] ?? '').toString(),
        prescriptionNo: (r['prescription_no'] ?? '').toString(),
        insuranceCompany: (r['insurance_company'] ?? '').toString(),
        insurancePercent: _asDouble(r['insurance_percent']),
        referenceNo: (r['reference_no'] ?? '').toString(),
        linkedInvoiceNo: (r['linked_invoice_no'] ?? '').toString(),
        statement: (r['statement'] ?? '').toString(),
        pharmacistName: (r['pharmacist_name'] ?? '').toString(),
        enteredDevice: (r['entered_device'] ?? '').toString(),
        enteredAt: (r['entered_at'] ?? '').toString(),
        updatedAt: (r['updated_at'] ?? '').toString(),
        printCount: (r['print_count'] as num?)?.toInt() ?? 0,
        discountPercent: _asDouble(r['discount_percent']),
        extraFees: _asDouble(r['extra_fees']),
        paymentSplit: split,
        status: (r['status'] ?? 'posted').toString(),
        lines: lines,
      ));
    }
    return invoices;
  }

  // ---------------------------------------------------------------------------
  // الأدوية (Pharmacy Drugs)
  // ---------------------------------------------------------------------------

  Future<List<PharmacyDrug>> getDrugs({
    bool includeInactive = false,
    bool isAdmin = false,
    EffectivePermissions? permissions,
  }) async {
    if (permissions != null) _requireActive(permissions);
    final allowCost = permissions != null ? permissions.isAdmin : isAdmin;
    await ensureTables();
    final db = await _db;
    return _queryDrugs(db, includeInactive: includeInactive, isAdmin: allowCost);
  }

  Future<void> saveDrug(
    PharmacyDrug drug, {
    required EffectivePermissions permissions,
  }) async {
    _requireCatalogManager(permissions, 'إدارة أو تعديل بيانات الأدوية');
    if (drug.code.trim().isEmpty) {
      throw StateError('رمز الصنف الدوائي مطلوب.');
    }
    if (drug.tradeName.trim().isEmpty) {
      throw StateError('الاسم التجاري للدواء مطلوب.');
    }
    if (drug.stripsPerBox <= 0 || drug.unitsPerStrip <= 0) {
      throw StateError('معامل التعبئة (الأشرطة/الحبات) يجب أن يكون أكبر من صفر.');
    }
    if (drug.sellPriceBox < 0 ||
        drug.sellPriceStrip < 0 ||
        drug.sellPriceUnit < 0 ||
        drug.buyPriceBox < 0) {
      throw StateError('الأسعار لا يمكن أن تكون سالبة.');
    }

    await ensureTables();
    final db = await _db;
    final ws = _effectiveWorkspaceId;
    final nowIso = DateTime.now().toIso8601String();
    final id = drug.id.trim().isEmpty ? newGlobalId().toString() : drug.id.trim();

    await db.transaction((txn) async {
      final existing = await txn.query(
        PharmacyDbSchema.tableDrugs,
        where: 'id = ? AND workspace_id = ?',
        whereArgs: [id, ws],
        limit: 1,
      );
      final preservedBuy = permissions.isAdmin
          ? drug.buyPriceBox
          : (existing.isNotEmpty ? _asDouble(existing.first['buy_price_box']) : 0.0);

      final normalized = PharmacyDrug(
        id: id,
        code: drug.code.trim(),
        tradeName: drug.tradeName.trim(),
        scientificName: drug.scientificName.trim(),
        strength: drug.strength.trim(),
        dosageForm: drug.dosageForm.trim(),
        manufacturer: drug.manufacturer.trim(),
        category: drug.category.trim(),
        barcodeBox: drug.barcodeBox.trim(),
        barcodeStrip: drug.barcodeStrip.trim(),
        stripsPerBox: drug.stripsPerBox,
        unitsPerStrip: drug.unitsPerStrip,
        shelfLocation: drug.shelfLocation.trim(),
        coldChain: drug.coldChain,
        controlLevel: drug.controlLevel,
        minStockBoxes: drug.minStockBoxes,
        preferredSupplier: drug.preferredSupplier.trim(),
        buyPriceBox: preservedBuy,
        sellPriceBox: drug.sellPriceBox,
        sellPriceStrip: drug.sellPriceStrip,
        sellPriceUnit: drug.sellPriceUnit,
        dosageHint: drug.dosageHint.trim(),
        isActive: drug.isActive,
      );

      final row = <String, Object?>{
        ...normalized.toMap(),
        'workspace_id': ws,
        'updated_at': nowIso,
        'deleted_at': '',
      };

      await txn.insert(
        PharmacyDbSchema.tableDrugs,
        row,
        conflictAlgorithm: ConflictAlgorithm.replace,
      );

      await _recordSync(
        txn,
        entityType: EntityKind.pharmacyDrug,
        entityId: id,
        opType: existing.isEmpty ? OpKind.create : OpKind.update,
        payload: row,
      );
    });
  }

  // ---------------------------------------------------------------------------
  // التشغيلات (Pharmacy Batches)
  // ---------------------------------------------------------------------------

  Future<List<PharmacyBatch>> getBatches({
    String? drugId,
    bool isAdmin = false,
    EffectivePermissions? permissions,
  }) async {
    if (permissions != null) _requireActive(permissions);
    final allowCost = permissions != null ? permissions.isAdmin : isAdmin;
    await ensureTables();
    final db = await _db;
    return _queryBatches(db, drugId: drugId, isAdmin: allowCost);
  }

  Future<void> saveBatch(
    PharmacyBatch batch, {
    required EffectivePermissions permissions,
  }) async {
    _requireCatalogManager(permissions, 'إضافة أو تعديل التشغيلات');
    if (batch.drugId.trim().isEmpty || batch.batchNo.trim().isEmpty) {
      throw StateError('معرّف الدواء ورقم التشغيلة مطلوبان.');
    }
    if (batch.expiryDate.trim().isEmpty) {
      throw StateError('تاريخ انتهاء الصلاحية مطلوب للتشغيلة.');
    }
    if (batch.baseUnitsQty < 0) {
      throw StateError('كمية التشغيلة لا يمكن أن تكون سالبة.');
    }

    await ensureTables();
    final db = await _db;
    final ws = _effectiveWorkspaceId;
    final nowIso = DateTime.now().toIso8601String();
    final id = batch.id.trim().isEmpty ? newGlobalId().toString() : batch.id.trim();

    await db.transaction((txn) async {
      final existing = await txn.query(
        PharmacyDbSchema.tableBatches,
        where: 'id = ? AND workspace_id = ?',
        whereArgs: [id, ws],
        limit: 1,
      );
      final preservedCost = permissions.isAdmin
          ? batch.buyPricePerBox
          : (existing.isNotEmpty
              ? _asDouble(existing.first['buy_price_per_box'])
              : 0.0);

      final normalized = batch.copyWith(
        id: id,
        drugId: batch.drugId.trim(),
        batchNo: batch.batchNo.trim(),
        expiryDate: batch.expiryDate.trim(),
        buyPricePerBox: preservedCost,
      );

      final row = <String, Object?>{
        ...normalized.toMap(),
        'workspace_id': ws,
        'updated_at': nowIso,
        'deleted_at': '',
      };

      await txn.insert(
        PharmacyDbSchema.tableBatches,
        row,
        conflictAlgorithm: ConflictAlgorithm.replace,
      );

      await _recordSync(
        txn,
        entityType: EntityKind.pharmacyBatch,
        entityId: id,
        opType: existing.isEmpty ? OpKind.create : OpKind.update,
        payload: row,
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
    _requireActive(permissions);
    if (invoice.invoiceNo.trim().isEmpty) {
      throw StateError('رقم الفاتورة مطلوب.');
    }

    await ensureTables();
    final db = await _db;
    final ws = _effectiveWorkspaceId;
    final invoiceNo = invoice.invoiceNo.trim();
    final invoiceId =
        invoice.id.trim().isEmpty ? newGlobalId().toString() : invoice.id.trim();
    final nowIso = DateTime.now().toIso8601String();
    final device = (enteredDevice ?? deviceId).trim();

    await db.transaction((txn) async {
      // 1. فحص الترحيل المزدوج داخل المعاملة الذرية لمنع سباق التزامن
      final existing = await txn.query(
        PharmacyDbSchema.tableInvoices,
        columns: ['id', 'status'],
        where: "workspace_id = ? AND invoice_no = ? AND COALESCE(deleted_at, '') = ''",
        whereArgs: [ws, invoiceNo],
        limit: 1,
      );
      if (existing.isNotEmpty && existing.first['status'] == 'posted') {
        throw StateError(
          'الفاتورة رقم ($invoiceNo) مرحّلة مسبقاً ولا يمكن إعادة ترحيلها.',
        );
      }

      // 2. قراءة الأدوية والتشغيلات والفواتير داخل نفس المعاملة
      final drugs = await _queryDrugs(txn, isAdmin: true);
      final batches = await _queryBatches(txn, isAdmin: true);
      final allInvoices = await _queryInvoices(txn);

      // 3. التحقق من القواعد المحاسبية والصيدلانية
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
        invoiceId: invoiceId,
        lines: invoice.lines,
        drugs: drugs,
        batches: batches,
        refDateIso: invoice.date,
        allInvoices: allInvoices,
      );

      if (!val.ok) {
        throw StateError(val.errors.join(' | '));
      }

      // 4. حفظ رأس الفاتورة (extra_fees مطابق لاسم العمود الفعلي)
      final invoiceMap = <String, Object?>{
        'id': invoiceId,
        'workspace_id': ws,
        'invoice_no': invoiceNo,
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
        'deleted_at': '',
        'print_count': invoice.printCount,
        'discount_percent': invoice.discountPercent,
        'extra_fees': invoice.extraFees,
        'payment_split_json': invoice.paymentSplit != null
            ? jsonEncode(invoice.paymentSplit!.toMap())
            : '',
        'status': 'posted',
      };

      await txn.insert(
        PharmacyDbSchema.tableInvoices,
        invoiceMap,
        conflictAlgorithm: ConflictAlgorithm.replace,
      );

      // 5. حفظ البنود وتحديث أرصدة التشغيلات ذرياً دون قصّ صامت للسالب
      await txn.delete(
        PharmacyDbSchema.tableInvoiceLines,
        where: 'workspace_id = ? AND invoice_id = ?',
        whereArgs: [ws, invoiceId],
      );

      final isReturn = invoice.invoiceType == InvoiceType.return_;
      final sign = isReturn ? 1 : -1;
      final movType = isReturn ? MovementType.saleReturn : MovementType.sale;
      final drugById = {for (final d in drugs) d.id: d};
      final linesPayload = <Map<String, Object?>>[];

      for (final line in invoice.lines) {
        final drug = drugById[line.drugId];
        if (drug == null) {
          throw StateError('الدواء (${line.drugId}) غير موجود في دليل الصيدلية.');
        }

        final lineId = line.lineId.trim().isEmpty
            ? newGlobalId().toString()
            : line.lineId.trim();
        final lineMap = <String, Object?>{
          ...line.toMap(invoiceId),
          'id': lineId,
          'workspace_id': ws,
          'updated_at': nowIso,
          'deleted_at': '',
        };
        await txn.insert(PharmacyDbSchema.tableInvoiceLines, lineMap);
        linesPayload.add(lineMap);

        final baseUnitsDelta = toBaseUnits(drug, line.qty + line.bonusQty, line.unit);
        final batchRows = await txn.query(
          PharmacyDbSchema.tableBatches,
          where: "id = ? AND workspace_id = ? AND COALESCE(deleted_at, '') = ''",
          whereArgs: [line.batchId, ws],
          limit: 1,
        );
        if (batchRows.isEmpty) {
          throw StateError(
            'التشغيلة (${line.batchNo}) للدواء (${drug.tradeName}) غير موجودة.',
          );
        }

        final currentBatch = batchRows.first;
        final currentQty = (currentBatch['base_units_qty'] as num).toInt();
        final newQty = currentQty + (sign * baseUnitsDelta);
        if (!isReturn && newQty < 0) {
          throw StateError(
            'الرصيد غير كافٍ للتشغيلة (${line.batchNo}) من ${drug.tradeName} '
            '(المتاح: $currentQty وحدة أساسية، المطلوب: $baseUnitsDelta).',
          );
        }

        await txn.update(
          PharmacyDbSchema.tableBatches,
          {
            'base_units_qty': newQty,
            'updated_at': nowIso,
          },
          where: 'id = ? AND workspace_id = ?',
          whereArgs: [line.batchId, ws],
        );

        final movId = newGlobalId().toString();
        final movRow = <String, Object?>{
          'id': movId,
          'workspace_id': ws,
          'date': invoice.date,
          'time': _timeOf(nowIso),
          'type': movType.key,
          'doc_no': invoiceNo,
          'drug_id': drug.id,
          'drug_name': drug.tradeName,
          'batch_id': line.batchId,
          'batch_no': line.batchNo,
          'delta_base_units': sign * baseUnitsDelta,
          'balance_after_base_units': newQty,
          'note': line.note.isNotEmpty
              ? line.note
              : (isReturn ? 'مرتجع بيع' : 'صرف مبيعات'),
          'by_user': invoice.pharmacistName,
          'updated_at': nowIso,
          'deleted_at': '',
        };
        await txn.insert(PharmacyDbSchema.tableMovements, movRow);

        await _recordSync(
          txn,
          entityType: EntityKind.pharmacyBatch,
          entityId: line.batchId,
          opType: OpKind.update,
          payload: {
            ...currentBatch,
            'base_units_qty': newQty,
            'updated_at': nowIso,
          },
        );

        await _recordSync(
          txn,
          entityType: EntityKind.pharmacyMovement,
          entityId: movId,
          opType: OpKind.create,
          payload: movRow,
        );
      }

      // 6. تسجيل الفاتورة مع بنودها كاملة في طابور المزامنة
      await _recordSync(
        txn,
        entityType: EntityKind.pharmacyInvoice,
        entityId: invoiceId,
        opType: existing.isEmpty ? OpKind.create : OpKind.update,
        payload: {
          ...invoiceMap,
          'lines': linesPayload,
        },
      );
    });
  }

  /// حفظ أو تحديث فاتورة معلّقة (status = 'held') ومزامنتها دون التأثير على المخزون أو الوردية.
  Future<void> saveHeldInvoice(
    PharmacyInvoice invoice, {
    required EffectivePermissions permissions,
    String? enteredDevice,
  }) async {
    _requireActive(permissions);
    final invoiceNo = invoice.invoiceNo.trim();
    if (invoiceNo.isEmpty) {
      throw StateError('رقم الفاتورة مطلوب.');
    }
    if (invoice.lines.isEmpty) {
      throw StateError('لا توجد أصناف لتعليقها.');
    }

    await ensureTables();
    final db = await _db;
    final ws = _effectiveWorkspaceId;
    final invoiceId =
        invoice.id.trim().isEmpty ? newGlobalId().toString() : invoice.id.trim();
    final nowIso = DateTime.now().toIso8601String();
    final device = (enteredDevice ?? deviceId).trim();

    await db.transaction((txn) async {
      final existing = await txn.query(
        PharmacyDbSchema.tableInvoices,
        columns: ['id', 'status'],
        where: "workspace_id = ? AND (id = ? OR invoice_no = ?) AND COALESCE(deleted_at, '') = ''",
        whereArgs: [ws, invoiceId, invoiceNo],
        limit: 1,
      );
      if (existing.isNotEmpty && existing.first['status'] == 'posted') {
        throw StateError('لا يمكن تعليق فاتورة مرحّلة مسبقاً ($invoiceNo).');
      }

      final invoiceMap = <String, Object?>{
        'id': invoiceId,
        'workspace_id': ws,
        'invoice_no': invoiceNo,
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
        'deleted_at': '',
        'print_count': invoice.printCount,
        'discount_percent': invoice.discountPercent,
        'extra_fees': invoice.extraFees,
        'payment_split_json': invoice.paymentSplit != null
            ? jsonEncode(invoice.paymentSplit!.toMap())
            : '',
        'status': 'held',
      };

      await txn.insert(
        PharmacyDbSchema.tableInvoices,
        invoiceMap,
        conflictAlgorithm: ConflictAlgorithm.replace,
      );

      await txn.delete(
        PharmacyDbSchema.tableInvoiceLines,
        where: 'workspace_id = ? AND invoice_id = ?',
        whereArgs: [ws, invoiceId],
      );

      final linesPayload = <Map<String, Object?>>[];
      for (final line in invoice.lines) {
        final lineId = line.lineId.trim().isEmpty
            ? newGlobalId().toString()
            : line.lineId.trim();
        final lineMap = <String, Object?>{
          ...line.toMap(invoiceId),
          'id': lineId,
          'workspace_id': ws,
          'updated_at': nowIso,
          'deleted_at': '',
        };
        await txn.insert(PharmacyDbSchema.tableInvoiceLines, lineMap);
        linesPayload.add(lineMap);
      }

      await _recordSync(
        txn,
        entityType: EntityKind.pharmacyInvoice,
        entityId: invoiceId,
        opType: existing.isEmpty ? OpKind.create : OpKind.update,
        payload: {
          ...invoiceMap,
          'lines': linesPayload,
        },
      );
    });
  }

  /// حذف فاتورة معلّقة (حذف ناعم + مزامنة). يمنع حذف الفواتير المرحّلة.
  Future<void> deleteHeldInvoice(
    String invoiceId, {
    required EffectivePermissions permissions,
  }) async {
    _requireActive(permissions);
    final cleanId = invoiceId.trim();
    if (cleanId.isEmpty) return;
    await ensureTables();
    final db = await _db;
    final ws = _effectiveWorkspaceId;
    final nowIso = DateTime.now().toIso8601String();

    await db.transaction((txn) async {
      final rows = await txn.query(
        PharmacyDbSchema.tableInvoices,
        columns: ['id', 'status'],
        where: "workspace_id = ? AND id = ? AND COALESCE(deleted_at, '') = ''",
        whereArgs: [ws, cleanId],
        limit: 1,
      );
      if (rows.isEmpty) return;
      if (rows.first['status'] == 'posted') {
        throw StateError('لا يمكن حذف فاتورة مرحّلة من قائمة الفواتير المعلّقة.');
      }

      await txn.update(
        PharmacyDbSchema.tableInvoiceLines,
        {'deleted_at': nowIso, 'updated_at': nowIso},
        where: "workspace_id = ? AND invoice_id = ? AND COALESCE(deleted_at, '') = ''",
        whereArgs: [ws, cleanId],
      );
      await txn.update(
        PharmacyDbSchema.tableInvoices,
        {'deleted_at': nowIso, 'updated_at': nowIso},
        where: 'workspace_id = ? AND id = ?',
        whereArgs: [ws, cleanId],
      );

      await _recordSync(
        txn,
        entityType: EntityKind.pharmacyInvoice,
        entityId: cleanId,
        opType: OpKind.delete_,
        payload: {
          'id': cleanId,
          'workspace_id': ws,
          'deleted_at': nowIso,
          'updated_at': nowIso,
        },
      );
    });
  }

  Future<List<PharmacyInvoice>> getInvoices({
    String? dateFilter,
    EffectivePermissions? permissions,
  }) async {
    if (permissions != null) _requireActive(permissions);
    await ensureTables();
    final db = await _db;
    return _queryInvoices(db, dateFilter: dateFilter);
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
    _requireCatalogManager(permissions, 'تسجيل فواتير الشراء للمنشأة');
    final cleanDocNo = docNo.trim();
    final cleanSupplier = supplierName.trim();
    if (cleanDocNo.isEmpty) {
      throw StateError('رقم مستند الشراء مطلوب.');
    }
    if (cleanSupplier.isEmpty) {
      throw StateError('اسم المورد مطلوب.');
    }
    if (linesData.isEmpty) {
      throw StateError('يجب إضافة بند دوائي واحد على الأقل لفاتورة الشراء.');
    }

    double netTotal = 0.0;
    for (final l in linesData) {
      final qty = _asDouble(l['qty']);
      final bonusQty = _asDouble(l['bonusQty'] ?? l['bonus_qty']);
      final price = _asDouble(l['unitBuyPrice'] ?? l['unit_buy_price']);
      final batchNo = '${l['batchNo'] ?? l['batch_no'] ?? ''}'.trim();
      final expiryDate = '${l['expiryDate'] ?? l['expiry_date'] ?? ''}'.trim();
      if (qty <= 0) {
        throw StateError('الكمية المشتراة يجب أن تكون أكبر من صفر.');
      }
      if (bonusQty < 0) {
        throw StateError('كمية البونص لا يمكن أن تكون سالبة.');
      }
      if (price < 0) {
        throw StateError('سعر الشراء لا يمكن أن يكون سالباً.');
      }
      if (batchNo.isEmpty || expiryDate.isEmpty) {
        throw StateError('رقم التشغيلة وتاريخ الصلاحية مطلوبان لكل بند شراء.');
      }
      netTotal += qty * price;
    }

    await ensureTables();
    final db = await _db;
    final ws = _effectiveWorkspaceId;
    final purchaseId = newGlobalId().toString();
    final nowIso = DateTime.now().toIso8601String();
    final user = enteredBy ?? permissions.email;

    await db.transaction((txn) async {
      final dup = await txn.query(
        PharmacyDbSchema.tablePurchases,
        columns: ['id'],
        where: "workspace_id = ? AND doc_no = ? AND COALESCE(deleted_at, '') = ''",
        whereArgs: [ws, cleanDocNo],
        limit: 1,
      );
      if (dup.isNotEmpty) {
        throw StateError('فاتورة الشراء رقم ($cleanDocNo) مسجلة مسبقاً.');
      }

      final purchaseRow = <String, Object?>{
        'id': purchaseId,
        'workspace_id': ws,
        'doc_no': cleanDocNo,
        'supplier_invoice_no': supplierInvoiceNo.trim(),
        'supplier_name': cleanSupplier,
        'warehouse_name': 'المستودع الرئيسي',
        'date': date,
        'payment_method': paymentMethod,
        'notes': notes,
        'net_total': roundMoney(netTotal),
        'entered_by': user,
        'entered_at': nowIso,
        'updated_at': nowIso,
        'deleted_at': '',
        'lines_json': jsonEncode(linesData),
      };

      await txn.insert(
        PharmacyDbSchema.tablePurchases,
        purchaseRow,
        conflictAlgorithm: ConflictAlgorithm.replace,
      );

      final drugs = await _queryDrugs(txn, includeInactive: true, isAdmin: true);
      final drugById = {for (final d in drugs) d.id: d};

      for (final l in linesData) {
        final drugId = '${l['drugId'] ?? l['drug_id'] ?? ''}'.trim();
        final drug = drugById[drugId];
        if (drug == null) {
          throw StateError('الدواء ($drugId) غير موجود في دليل الصيدلية.');
        }

        final batchNo = '${l['batchNo'] ?? l['batch_no'] ?? ''}'.trim();
        final expiryDate = '${l['expiryDate'] ?? l['expiry_date'] ?? ''}'.trim();
        final unit = DrugUnitKind.fromName('${l['unit'] ?? 'box'}');
        final qty = _asDouble(l['qty']);
        final bonusQty = _asDouble(l['bonusQty'] ?? l['bonus_qty']);
        final unitBuyPrice = _asDouble(l['unitBuyPrice'] ?? l['unit_buy_price']);
        final sellPriceBox = _asDouble(l['sellPriceBox'] ?? l['sell_price_box']);

        final baseUnitsIn = toBaseUnits(drug, qty + bonusQty, unit);
        final effectiveCostPerUnit =
            effectiveUnitCostWithBonus(qty, bonusQty, unitBuyPrice);
        final effectiveCostBox = effectiveCostPerUnit *
            baseUnitsPerBox(drug) /
            packFactorForUnit(drug, unit);

        final existingBatchRows = await txn.query(
          PharmacyDbSchema.tableBatches,
          where: "workspace_id = ? AND drug_id = ? AND batch_no = ? AND COALESCE(deleted_at, '') = ''",
          whereArgs: [ws, drugId, batchNo],
          limit: 1,
        );

        String batchId;
        int finalBaseQty;
        Map<String, Object?> syncedBatchRow;
        final isNewBatch = existingBatchRows.isEmpty;

        if (!isNewBatch) {
          final old = existingBatchRows.first;
          batchId = (old['id'] ?? '').toString();
          final oldQty = (old['base_units_qty'] as num).toInt();
          final oldCostBox = _asDouble(old['buy_price_per_box']);
          final blendedCostBox = computeWeightedAverageCost(
            oldQty,
            oldCostBox,
            baseUnitsIn,
            effectiveCostBox,
          );
          finalBaseQty = oldQty + baseUnitsIn;
          final newSellBox =
              sellPriceBox > 0 ? sellPriceBox : _asDouble(old['sell_price_per_box']);

          syncedBatchRow = {
            ...old,
            'base_units_qty': finalBaseQty,
            'buy_price_per_box': blendedCostBox,
            'sell_price_per_box': newSellBox,
            'expiry_date': expiryDate,
            'supplier_name': cleanSupplier,
            'updated_at': nowIso,
          };

          await txn.update(
            PharmacyDbSchema.tableBatches,
            {
              'base_units_qty': finalBaseQty,
              'buy_price_per_box': blendedCostBox,
              'sell_price_per_box': newSellBox,
              'expiry_date': expiryDate,
              'supplier_name': cleanSupplier,
              'updated_at': nowIso,
            },
            where: 'id = ? AND workspace_id = ?',
            whereArgs: [batchId, ws],
          );
        } else {
          batchId = newGlobalId().toString();
          finalBaseQty = baseUnitsIn;
          syncedBatchRow = {
            'id': batchId,
            'workspace_id': ws,
            'drug_id': drugId,
            'batch_no': batchNo,
            'mfg_date': '${l['mfgDate'] ?? l['mfg_date'] ?? ''}'.trim(),
            'expiry_date': expiryDate,
            'base_units_qty': finalBaseQty,
            'buy_price_per_box': roundMoney(effectiveCostBox),
            'sell_price_per_box':
                sellPriceBox > 0 ? sellPriceBox : drug.sellPriceBox,
            'supplier_name': cleanSupplier,
            'received_at': date,
            'quarantined': 0,
            'updated_at': nowIso,
            'deleted_at': '',
          };
          await txn.insert(PharmacyDbSchema.tableBatches, syncedBatchRow);
        }

        final movId = newGlobalId().toString();
        final movRow = <String, Object?>{
          'id': movId,
          'workspace_id': ws,
          'date': date,
          'time': _timeOf(nowIso),
          'type': MovementType.purchase.key,
          'doc_no': cleanDocNo,
          'drug_id': drug.id,
          'drug_name': drug.tradeName,
          'batch_id': batchId,
          'batch_no': batchNo,
          'delta_base_units': baseUnitsIn,
          'balance_after_base_units': finalBaseQty,
          'note': 'فاتورة شراء من $cleanSupplier (بونص: $bonusQty)',
          'by_user': user,
          'updated_at': nowIso,
          'deleted_at': '',
        };
        await txn.insert(PharmacyDbSchema.tableMovements, movRow);

        await _recordSync(
          txn,
          entityType: EntityKind.pharmacyBatch,
          entityId: batchId,
          opType: isNewBatch ? OpKind.create : OpKind.update,
          payload: syncedBatchRow,
        );

        await _recordSync(
          txn,
          entityType: EntityKind.pharmacyMovement,
          entityId: movId,
          opType: OpKind.create,
          payload: movRow,
        );
      }

      await _recordSync(
        txn,
        entityType: EntityKind.pharmacyPurchase,
        entityId: purchaseId,
        opType: OpKind.create,
        payload: purchaseRow,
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
    _requireActive(permissions);
    final cleanDocNo = shift.docNo.trim();
    if (cleanDocNo.isEmpty) {
      throw StateError('رقم مستند الوردية مطلوب.');
    }

    await ensureTables();
    final db = await _db;
    final ws = _effectiveWorkspaceId;
    final nowIso = DateTime.now().toIso8601String();
    final id = shift.id.trim().isEmpty ? newGlobalId().toString() : shift.id.trim();

    await db.transaction((txn) async {
      final dup = await txn.query(
        PharmacyDbSchema.tableShifts,
        columns: ['id'],
        where: "workspace_id = ? AND doc_no = ? AND COALESCE(deleted_at, '') = ''",
        whereArgs: [ws, cleanDocNo],
        limit: 1,
      );
      if (dup.isNotEmpty) {
        throw StateError('الوردية رقم ($cleanDocNo) مغلقة مسبقاً.');
      }

      final shiftRow = <String, Object?>{
        'id': id,
        'workspace_id': ws,
        'doc_no': cleanDocNo,
        'date': shift.date,
        'closed_at': shift.closedAt,
        'pharmacist_name': shift.pharmacistName,
        'device_id': shift.deviceId.trim().isEmpty ? deviceId : shift.deviceId,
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
        'updated_at': nowIso,
        'deleted_at': '',
      };

      await txn.insert(
        PharmacyDbSchema.tableShifts,
        shiftRow,
        conflictAlgorithm: ConflictAlgorithm.replace,
      );

      await _recordSync(
        txn,
        entityType: EntityKind.pharmacyShift,
        entityId: id,
        opType: OpKind.create,
        payload: shiftRow,
      );
    });
  }

  Future<List<ShiftCloseRecord>> getShifts({
    EffectivePermissions? permissions,
  }) async {
    if (permissions != null) _requireActive(permissions);
    await ensureTables();
    final db = await _db;
    final rows = await db.query(
      PharmacyDbSchema.tableShifts,
      where: "workspace_id = ? AND COALESCE(deleted_at, '') = ''",
      whereArgs: [_effectiveWorkspaceId],
      orderBy: 'closed_at DESC',
    );
    return rows
        .map((r) => ShiftCloseRecord(
              id: (r['id'] ?? '').toString(),
              docNo: (r['doc_no'] ?? '').toString(),
              date: (r['date'] ?? '').toString(),
              closedAt: (r['closed_at'] ?? '').toString(),
              pharmacistName: (r['pharmacist_name'] ?? '').toString(),
              deviceId: (r['device_id'] ?? '').toString(),
              invoiceCount: (r['invoice_count'] as num?)?.toInt() ?? 0,
              cashSales: _asDouble(r['cash_sales']),
              transferSales: _asDouble(r['transfer_sales']),
              creditSales: _asDouble(r['credit_sales']),
              insuranceShare: _asDouble(r['insurance_share']),
              returnsTotal: _asDouble(r['returns_total']),
              expectedCash: _asDouble(r['expected_cash']),
              countedCash: _asDouble(r['counted_cash']),
              variance: _asDouble(r['variance']),
              notes: (r['notes'] ?? '').toString(),
            ))
        .toList();
  }

  // ---------------------------------------------------------------------------
  // حركات المخزون وسجل الوصفات
  // ---------------------------------------------------------------------------

  Future<List<DrugMovementRecord>> getMovements({
    String? drugId,
    EffectivePermissions? permissions,
  }) async {
    if (permissions != null) _requireActive(permissions);
    await ensureTables();
    final db = await _db;
    final ws = _effectiveWorkspaceId;
    final hasDrug = drugId != null && drugId.trim().isNotEmpty;
    final where = hasDrug
        ? "workspace_id = ? AND COALESCE(deleted_at, '') = '' AND drug_id = ?"
        : "workspace_id = ? AND COALESCE(deleted_at, '') = ''";
    final whereArgs = hasDrug ? [ws, drugId] : [ws];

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
              balanceAfterBaseUnits:
                  (r['balance_after_base_units'] as num?)?.toInt() ?? 0,
              note: (r['note'] ?? '').toString(),
              byUser: (r['by_user'] ?? '').toString(),
            ))
        .toList();
  }

  /// حذف البيانات التجريبية الافتراضية السابقة (PH-DRUG-001/002/003)
  /// بشرط عدم ارتباطها بأي فواتير أو حركات مخزون فعلية للمستخدم.
  Future<int> purgeUnusedDemoData() async {
    await ensureTables();
    final db = await _db;
    final ws = _effectiveWorkspaceId;
    final idPrefix = ws == defaultWorkspaceIdConst ? '' : '${ws}_';
    final demoDrugIds = [
      '${idPrefix}PH-DRUG-001',
      '${idPrefix}PH-DRUG-002',
      '${idPrefix}PH-DRUG-003',
    ];
    final demoBatchIds = [
      '${idPrefix}PH-BATCH-001',
      '${idPrefix}PH-BATCH-002',
      '${idPrefix}PH-BATCH-003',
    ];
    final nowIso = DateTime.now().toIso8601String();
    var removed = 0;

    await db.transaction((txn) async {
      final hasInvoices = (Sqflite.firstIntValue(
                await txn.rawQuery(
                  "SELECT COUNT(*) FROM ${PharmacyDbSchema.tableInvoices} WHERE workspace_id = ? AND COALESCE(deleted_at, '') = ''",
                  [ws],
                ),
              ) ??
              0) >
          0;
      if (hasInvoices) return;

      final hasMovements = (Sqflite.firstIntValue(
                await txn.rawQuery(
                  "SELECT COUNT(*) FROM ${PharmacyDbSchema.tableMovements} WHERE workspace_id = ? AND COALESCE(deleted_at, '') = ''",
                  [ws],
                ),
              ) ??
              0) >
          0;
      if (hasMovements) return;

      final batchPh = List.filled(demoBatchIds.length, '?').join(',');
      final activeBatches = await txn.query(
        PharmacyDbSchema.tableBatches,
        columns: ['id'],
        where: "workspace_id = ? AND id IN ($batchPh) AND COALESCE(deleted_at, '') = ''",
        whereArgs: [ws, ...demoBatchIds],
      );
      if (activeBatches.isNotEmpty) {
        removed += await txn.update(
          PharmacyDbSchema.tableBatches,
          {'deleted_at': nowIso, 'updated_at': nowIso},
          where: "workspace_id = ? AND id IN ($batchPh) AND COALESCE(deleted_at, '') = ''",
          whereArgs: [ws, ...demoBatchIds],
        );
        for (final row in activeBatches) {
          final id = (row['id'] ?? '').toString();
          await _recordSync(
            txn,
            entityType: EntityKind.pharmacyBatch,
            entityId: id,
            opType: OpKind.delete_,
            payload: {
              'id': id,
              'workspace_id': ws,
              'deleted_at': nowIso,
              'updated_at': nowIso,
            },
          );
        }
      }
      final drugPh = List.filled(demoDrugIds.length, '?').join(',');
      final activeDrugs = await txn.query(
        PharmacyDbSchema.tableDrugs,
        columns: ['id'],
        where: "workspace_id = ? AND id IN ($drugPh) AND COALESCE(deleted_at, '') = ''",
        whereArgs: [ws, ...demoDrugIds],
      );
      if (activeDrugs.isNotEmpty) {
        removed += await txn.update(
          PharmacyDbSchema.tableDrugs,
          {'deleted_at': nowIso, 'updated_at': nowIso},
          where: "workspace_id = ? AND id IN ($drugPh) AND COALESCE(deleted_at, '') = ''",
          whereArgs: [ws, ...demoDrugIds],
        );
        for (final row in activeDrugs) {
          final id = (row['id'] ?? '').toString();
          await _recordSync(
            txn,
            entityType: EntityKind.pharmacyDrug,
            entityId: id,
            opType: OpKind.delete_,
            payload: {
              'id': id,
              'workspace_id': ws,
              'deleted_at': nowIso,
              'updated_at': nowIso,
            },
          );
        }
      }
    });
    return removed;
  }

  Future<bool> _tableExists(DatabaseExecutor db, String table) async {
    final rows = await db.rawQuery(
      "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ? LIMIT 1",
      [table],
    );
    return rows.isNotEmpty;
  }

  /// قراءة المخازن الحقيقية النشطة للمنشأة الحالية من جدول warehouses.
  Future<List<({int id, String name, bool isDefault})>> getRealWarehouses() async {
    final db = await _db;
    if (!await _tableExists(db, 'warehouses')) return const [];
    final ws = _effectiveWorkspaceId;
    final rows = await db.query(
      'warehouses',
      columns: const ['id', 'name', 'is_default'],
      where:
          "workspace_id = ? AND COALESCE(TRIM(deleted_at), '') = '' AND COALESCE(active, 1) = 1",
      whereArgs: [ws],
      orderBy: 'is_default DESC, id ASC',
    );
    return rows
        .map((r) => (
              id: (r['id'] as num?)?.toInt() ?? 0,
              name: '${r['name'] ?? ''}'.trim(),
              isDefault: ((r['is_default'] as num?)?.toInt() ?? 0) == 1,
            ))
        .where((w) => w.name.isNotEmpty)
        .toList();
  }

  /// قراءة الصناديق الحقيقية النشطة للمنشأة الحالية من جدول cashboxes.
  Future<List<({int id, String name, String currency, bool isMain})>> getRealCashboxes() async {
    final db = await _db;
    if (!await _tableExists(db, 'cashboxes')) return const [];
    final ws = _effectiveWorkspaceId;
    final rows = await db.query(
      'cashboxes',
      columns: const ['id', 'name', 'currency', 'is_main'],
      where:
          "workspace_id = ? AND COALESCE(TRIM(deleted_at), '') = '' AND COALESCE(active, 1) = 1",
      whereArgs: [ws],
      orderBy: 'is_main DESC, id ASC',
    );
    return rows
        .map((r) => (
              id: (r['id'] as num?)?.toInt() ?? 0,
              name: '${r['name'] ?? ''}'.trim(),
              currency: '${r['currency'] ?? 'YER'}'.trim().isEmpty
                  ? 'YER'
                  : '${r['currency'] ?? 'YER'}'.trim(),
              isMain: ((r['is_main'] as num?)?.toInt() ?? 0) == 1,
            ))
        .where((c) => c.name.isNotEmpty)
        .toList();
  }

  /// قراءة الحسابات الحقيقية (عملاء / موردون / موزعون) من جدول accounts.
  Future<List<({int id, String name, String kind, String phone, String currency})>>
      getRealAccounts({String? kind}) async {
    final db = await _db;
    if (!await _tableExists(db, 'accounts')) return const [];
    final ws = _effectiveWorkspaceId;
    final whereParts = <String>[
      "workspace_id = ?",
      "COALESCE(TRIM(deleted_at), '') = ''",
      "COALESCE(archived, 0) = 0",
    ];
    final args = <Object?>[ws];
    if (kind != null && kind.trim().isNotEmpty) {
      whereParts.add('kind = ?');
      args.add(kind.trim());
    }
    final rows = await db.query(
      'accounts',
      columns: const ['id', 'name', 'kind', 'phone', 'currency'],
      where: whereParts.join(' AND '),
      whereArgs: args,
      orderBy: 'name ASC, id ASC',
    );
    return rows
        .map((r) => (
              id: (r['id'] as num?)?.toInt() ?? 0,
              name: '${r['name'] ?? ''}'.trim(),
              kind: '${r['kind'] ?? 'customer'}'.trim(),
              phone: '${r['phone'] ?? ''}'.trim(),
              currency: '${r['currency'] ?? 'YER'}'.trim().isEmpty
                  ? 'YER'
                  : '${r['currency'] ?? 'YER'}'.trim(),
            ))
        .where((a) => a.name.isNotEmpty)
        .toList();
  }

  /// إضافة عميل أو مورد/موزّع مباشرة إلى جدول accounts الحقيقي للمنشأة.
  Future<int> createQuickAccount({
    required String name,
    required String kind,
    String phone = '',
    double openingBalance = 0,
    String currency = 'YER',
    String notes = '',
  }) async {
    final cleanName = name.trim();
    if (cleanName.isEmpty) {
      throw ArgumentError('يرجى إدخال الاسم.');
    }
    final db = await _db;
    if (!await _tableExists(db, 'accounts')) {
      throw StateError('جدول الحسابات غير مهيأ حالياً.');
    }
    final ws = _effectiveWorkspaceId;
    final nowIso = DateTime.now().toIso8601String();
    final safeKind = kind.trim() == 'supplier' ? 'supplier' : 'customer';
    return db.transaction<int>((txn) async {
      final newId = newGlobalId();
      final row = <String, Object?>{
        'id': newId,
        'workspace_id': ws,
        'name': cleanName,
        'kind': safeKind,
        'opening_balance': openingBalance,
        'currency': currency.trim().isEmpty ? 'YER' : currency.trim(),
        'phone': phone.trim(),
        'whatsapp': phone.trim(),
        'notes': notes.trim(),
        'archived': 0,
        'deleted_at': '',
        'created_at': nowIso,
        'updated_at': nowIso,
      };
      await txn.insert('accounts', row);
      await _recordSync(
        txn,
        entityType: EntityKind.account,
        entityId: '$newId',
        opType: OpKind.create,
        payload: row,
      );
      return newId;
    });
  }

  /// بذر بيانات تجريبية افتراضية داخل المنشأة الحالية إذا كانت جداولها فارغة
  Future<void> seedInitialDataIfEmpty() async {
    await ensureTables();
    final db = await _db;
    final ws = _effectiveWorkspaceId;
    final nowIso = DateTime.now().toIso8601String();
    final idPrefix = ws == defaultWorkspaceIdConst ? '' : '${ws}_';

    await db.transaction((txn) async {
      final count = Sqflite.firstIntValue(
            await txn.rawQuery(
              "SELECT COUNT(*) FROM ${PharmacyDbSchema.tableDrugs} WHERE workspace_id = ? AND COALESCE(deleted_at, '') = ''",
              [ws],
            ),
          ) ??
          0;
      if (count > 0) return;

      final initialDrugs = <PharmacyDrug>[
        PharmacyDrug(
          id: '${idPrefix}PH-DRUG-001',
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
        PharmacyDrug(
          id: '${idPrefix}PH-DRUG-002',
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
        PharmacyDrug(
          id: '${idPrefix}PH-DRUG-003',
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
        PharmacyBatch(
          id: '${idPrefix}PH-BATCH-001',
          drugId: '${idPrefix}PH-DRUG-001',
          batchNo: 'AMX-2027',
          mfgDate: '2025-06-01',
          expiryDate: '2027-06-01',
          baseUnitsQty: 240,
          buyPricePerBox: 1800.0,
          sellPricePerBox: 2400.0,
          supplierName: 'مؤسسة الشفاء للأدوية',
          receivedAt: '2025-08-01',
        ),
        PharmacyBatch(
          id: '${idPrefix}PH-BATCH-002',
          drugId: '${idPrefix}PH-DRUG-002',
          batchNo: 'PAN-2028',
          mfgDate: '2025-01-01',
          expiryDate: '2028-01-01',
          baseUnitsQty: 480,
          buyPricePerBox: 1200.0,
          sellPricePerBox: 1600.0,
          supplierName: 'شركة اليمامة الطبية',
          receivedAt: '2025-02-15',
        ),
        PharmacyBatch(
          id: '${idPrefix}PH-BATCH-003',
          drugId: '${idPrefix}PH-DRUG-003',
          batchNo: 'LYR-2027',
          mfgDate: '2025-05-01',
          expiryDate: '2027-11-01',
          baseUnitsQty: 224,
          buyPricePerBox: 7800.0,
          sellPricePerBox: 9400.0,
          supplierName: 'الشركة العالمية للأدوية',
          receivedAt: '2025-06-10',
        ),
      ];

      for (final d in initialDrugs) {
        final exists = await txn.query(
          PharmacyDbSchema.tableDrugs,
          columns: ['id'],
          where: 'id = ?',
          whereArgs: [d.id],
          limit: 1,
        );
        if (exists.isNotEmpty) continue;
        final row = <String, Object?>{
          ...d.toMap(),
          'workspace_id': ws,
          'updated_at': nowIso,
          'deleted_at': '',
        };
        await txn.insert(
          PharmacyDbSchema.tableDrugs,
          row,
          conflictAlgorithm: ConflictAlgorithm.ignore,
        );
        await _recordSync(
          txn,
          entityType: EntityKind.pharmacyDrug,
          entityId: d.id,
          opType: OpKind.create,
          payload: row,
        );
      }
      for (final b in initialBatches) {
        final exists = await txn.query(
          PharmacyDbSchema.tableBatches,
          columns: ['id'],
          where: 'id = ?',
          whereArgs: [b.id],
          limit: 1,
        );
        if (exists.isNotEmpty) continue;
        final row = <String, Object?>{
          ...b.toMap(),
          'workspace_id': ws,
          'updated_at': nowIso,
          'deleted_at': '',
        };
        await txn.insert(
          PharmacyDbSchema.tableBatches,
          row,
          conflictAlgorithm: ConflictAlgorithm.ignore,
        );
        await _recordSync(
          txn,
          entityType: EntityKind.pharmacyBatch,
          entityId: b.id,
          opType: OpKind.create,
          payload: row,
        );
      }
    });
  }
}
