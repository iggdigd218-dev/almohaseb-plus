// مستودع بيانات نشاط الصيدليات والمستودعات الطبية
// معاملات sqflite ذرية، معزولة لكل منشأة (workspace_id)، ومربوطة بـ SyncRecorder
// مع إنفاذ RBAC وحجب التكاليف عن غير المديرين ومنع البيع بالسالب والترحيل المزدوج

import 'dart:convert';
import 'package:sqflite/sqflite.dart';

import '../core/accounting.dart';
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

  static int? _asNullableInt(Object? raw) {
    if (raw == null) return null;
    if (raw is int) return raw > 0 ? raw : null;
    if (raw is num) {
      final v = raw.toInt();
      return v > 0 ? v : null;
    }
    final parsed = int.tryParse('$raw'.trim());
    return (parsed != null && parsed > 0) ? parsed : null;
  }

  Future<Set<String>> _tableColumns(DatabaseExecutor db, String table) async {
    if (!await _tableExists(db, table)) return const {};
    final info = await db.rawQuery('PRAGMA table_info($table)');
    return info.map((c) => '${c['name'] ?? ''}').where((n) => n.isNotEmpty).toSet();
  }

  Future<int?> _resolveActiveAccountId(
    DatabaseExecutor txn, {
    int? explicitId,
    String? nameHint,
    String? preferredKind,
  }) async {
    if (!await _tableExists(txn, 'accounts')) return null;
    final ws = _effectiveWorkspaceId;
    if (explicitId != null && explicitId > 0) {
      final rows = await txn.query(
        'accounts',
        columns: const ['id'],
        where: "id = ? AND workspace_id = ? AND COALESCE(TRIM(deleted_at), '') = ''",
        whereArgs: [explicitId, ws],
        limit: 1,
      );
      if (rows.isNotEmpty) return explicitId;
    }
    final cleanName = (nameHint ?? '').trim();
    if (cleanName.isNotEmpty && cleanName != 'عميل نقدي') {
      final whereParts = <String>[
        'workspace_id = ?',
        "COALESCE(TRIM(deleted_at), '') = ''",
        'LOWER(TRIM(name)) = LOWER(TRIM(?))',
      ];
      final args = <Object?>[ws, cleanName];
      if (preferredKind != null && preferredKind.trim().isNotEmpty) {
        whereParts.add('kind = ?');
        args.add(preferredKind.trim());
      }
      final rows = await txn.query(
        'accounts',
        columns: const ['id'],
        where: whereParts.join(' AND '),
        whereArgs: args,
        limit: 1,
      );
      if (rows.isNotEmpty) {
        return (rows.first['id'] as num?)?.toInt();
      }
    }
    return null;
  }

  Future<({int id, String currency})?> _resolveActiveCashbox(
    DatabaseExecutor txn, {
    int? explicitId,
    String? nameHint,
    String currency = 'YER',
  }) async {
    if (!await _tableExists(txn, 'cashboxes')) return null;
    final ws = _effectiveWorkspaceId;
    if (explicitId != null && explicitId > 0) {
      final rows = await txn.query(
        'cashboxes',
        columns: const ['id', 'currency'],
        where:
            "id = ? AND workspace_id = ? AND COALESCE(TRIM(deleted_at), '') = '' AND COALESCE(active, 1) = 1",
        whereArgs: [explicitId, ws],
        limit: 1,
      );
      if (rows.isNotEmpty) {
        final cur = '${rows.first['currency'] ?? currency}'.trim();
        return (id: explicitId, currency: cur.isEmpty ? currency : cur);
      }
    }
    final cleanName = (nameHint ?? '').trim();
    if (cleanName.isNotEmpty) {
      final rows = await txn.query(
        'cashboxes',
        columns: const ['id', 'currency'],
        where:
            "workspace_id = ? AND LOWER(TRIM(name)) = LOWER(TRIM(?)) AND COALESCE(TRIM(deleted_at), '') = '' AND COALESCE(active, 1) = 1",
        whereArgs: [ws, cleanName],
        limit: 1,
      );
      if (rows.isNotEmpty) {
        final id = (rows.first['id'] as num?)?.toInt() ?? 0;
        final cur = '${rows.first['currency'] ?? currency}'.trim();
        if (id > 0) return (id: id, currency: cur.isEmpty ? currency : cur);
      }
    }
    final cleanCur = currency.trim().toUpperCase();
    final byCur = await txn.query(
      'cashboxes',
      columns: const ['id', 'currency'],
      where:
          "workspace_id = ? AND UPPER(TRIM(currency)) = ? AND COALESCE(TRIM(deleted_at), '') = '' AND COALESCE(active, 1) = 1",
      whereArgs: [ws, cleanCur],
      orderBy: 'is_main DESC, id ASC',
      limit: 1,
    );
    if (byCur.isNotEmpty) {
      final id = (byCur.first['id'] as num?)?.toInt() ?? 0;
      final cur = '${byCur.first['currency'] ?? currency}'.trim();
      if (id > 0) return (id: id, currency: cur.isEmpty ? currency : cur);
    }
    final fallback = await txn.query(
      'cashboxes',
      columns: const ['id', 'currency'],
      where:
          "workspace_id = ? AND COALESCE(TRIM(deleted_at), '') = '' AND COALESCE(active, 1) = 1",
      whereArgs: [ws],
      orderBy: 'is_main DESC, id ASC',
      limit: 1,
    );
    if (fallback.isNotEmpty) {
      final id = (fallback.first['id'] as num?)?.toInt() ?? 0;
      final cur = '${fallback.first['currency'] ?? currency}'.trim();
      if (id > 0) return (id: id, currency: cur.isEmpty ? currency : cur);
    }
    return null;
  }

  Future<double> _convertCurrencyInTxn(
    DatabaseExecutor txn, {
    required double amount,
    required String fromCurrency,
    required String toCurrency,
    double fromRateOverride = 1.0,
  }) async {
    final from = fromCurrency.trim().toUpperCase();
    final to = toCurrency.trim().toUpperCase();
    if (from == to || from.isEmpty || to.isEmpty) return amount;
    if (!await _tableExists(txn, 'currencies')) return amount;
    final rows = await txn.query(
      'currencies',
      columns: const ['code', 'rate'],
      where: 'workspace_id = ?',
      whereArgs: [_effectiveWorkspaceId],
    );
    final rates = <String, double>{};
    for (final r in rows) {
      final code = '${r['code'] ?? ''}'.trim().toUpperCase();
      final rate = _asDouble(r['rate'], fallback: 1.0);
      if (code.isNotEmpty && rate > 0) rates[code] = rate;
    }
    final fromRate = fromRateOverride > 0 ? fromRateOverride : (rates[from] ?? 1.0);
    final toRate = rates[to] ?? 1.0;
    if (toRate <= 0) return amount;
    return (amount * fromRate) / toRate;
  }

  /// ترحيل قيد مالي مرتبط اختيارياً بالدفتر الأساسي وحركة الصندوق داخل نفس المعاملة الذرية.
  /// لا يُحدث أي أثر جانبي إذا لم تكن جداول النظام الأساسي موجودة في قواعد الاختبار المعزولة.
  Future<int?> _postCoreLedgerEntry(
    Transaction txn, {
    required OpType opType,
    required double amount,
    required String currency,
    required double exchangeRate,
    required String dateIso,
    required String nowIso,
    required String docNo,
    required String description,
    String notes = '',
    String category = 'صيدلية',
    String docKind = '',
    String refKind = 'tx',
    String actorName = '',
    int? accountId,
    String accountKind = 'customer',
    int? explicitCashboxId,
    String? cashboxNameHint,
    int? warehouseId,
    bool createCashboxMove = true,
  }) async {
    final cleanAmount = roundMoney(amount);
    if (!cleanAmount.isFinite || cleanAmount <= 0) return null;

    final txCols = await _tableColumns(txn, 'transactions');
    if (txCols.isEmpty) return null;

    final ws = _effectiveWorkspaceId;
    final safeRate = (exchangeRate.isFinite && exchangeRate > 0) ? exchangeRate : 1.0;
    final safeCur = currency.trim().isEmpty ? 'YER' : currency.trim().toUpperCase();
    final safeDate = dateIso.trim().isEmpty ? nowIso : dateIso.trim();

    final grp = opGroup(opType);
    final needsCashMove = createCashboxMove && (grp == 'inflow' || grp == 'outflow');
    ({int id, String currency})? cb;
    if (needsCashMove) {
      cb = await _resolveActiveCashbox(
        txn,
        explicitId: explicitCashboxId,
        nameHint: cashboxNameHint,
        currency: safeCur,
      );
    }

    final validAccId = (accountId != null && accountId > 0)
        ? await _resolveActiveAccountId(txn, explicitId: accountId)
        : null;

    // إذا كانت العملية آجلة ولا يوجد حساب فعلي مسجل في الدليل الأساسي نكتفي بسجل الصيدلية لتجنب خطأ مفتاح خارجي
    if (!needsCashMove && validAccId == null && (opType == OpType.debit || opType == OpType.credit)) {
      return null;
    }

    final txId = newGlobalId();
    final candidateTx = <String, Object?>{
      'id': txId,
      'workspace_id': ws,
      'account_id': validAccId,
      'account_kind': accountKind,
      'type': opType.code,
      'amount': cleanAmount,
      'currency': safeCur,
      'sign': '',
      'rate': safeRate,
      'description': description,
      'reference': docNo,
      'notes': notes,
      'category': category,
      'status': 'done',
      'sync_state': 'pending',
      'created_by_user_id': userId,
      'cashier_name': actorName,
      'doc_kind': docKind,
      'device_id': deviceId,
      'cashbox_id': cb?.id,
      'warehouse_id': warehouseId,
      'date': safeDate,
      'deleted_at': '',
      'created_at': nowIso,
      'updated_at': nowIso,
    };

    final txRow = <String, Object?>{
      for (final e in candidateTx.entries)
        if (txCols.contains(e.key)) e.key: e.value,
    };
    await txn.insert('transactions', txRow);

    await _recordSync(
      txn,
      entityType: EntityKind.tx,
      entityId: '$txId',
      opType: OpKind.create,
      payload: <String, Object?>{
        ...txRow,
        'id': txId,
        'items': const <Map<String, Object?>>[],
      },
    );

    if (needsCashMove && cb != null) {
      final cbCols = await _tableColumns(txn, 'cashbox_moves');
      if (cbCols.isNotEmpty) {
        final rawMoveAmt = await _convertCurrencyInTxn(
          txn,
          amount: cleanAmount,
          fromCurrency: safeCur,
          toCurrency: cb.currency,
          fromRateOverride: safeRate,
        );
        final moveAmount = roundMoney(rawMoveAmt);
        if (moveAmount.isFinite && moveAmount > 0) {
          final moveId = newGlobalId();
          final candidateMove = <String, Object?>{
            'id': moveId,
            'workspace_id': ws,
            'cashbox_id': cb.id,
            'direction': grp == 'inflow' ? 'in' : 'out',
            'amount': moveAmount,
            'currency': cb.currency,
            'tx_id': txId,
            'ref_kind': refKind,
            'description': description,
            'device_id': deviceId,
            'created_by_user_id': userId,
            'date': safeDate,
            'deleted_at': '',
            'created_at': nowIso,
            'updated_at': nowIso,
          };
          final moveRow = <String, Object?>{
            for (final e in candidateMove.entries)
              if (cbCols.contains(e.key)) e.key: e.value,
          };
          await txn.insert('cashbox_moves', moveRow);
          await _recordSync(
            txn,
            entityType: EntityKind.cashboxMove,
            entityId: '$moveId',
            opType: OpKind.create,
            payload: <String, Object?>{...moveRow, 'id': moveId},
          );
        }
      }
    }

    return txId;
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
        customerAccountId: _asNullableInt(r['customer_account_id']),
        cashboxId: _asNullableInt(r['cashbox_id']),
        warehouseId: _asNullableInt(r['warehouse_id']),
        coreTxId: _asNullableInt(r['core_tx_id']),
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
      final cleanCode = drug.code.trim();
      final existing = await txn.query(
        PharmacyDbSchema.tableDrugs,
        where: 'id = ? AND workspace_id = ?',
        whereArgs: [id, ws],
        limit: 1,
      );
      final codeConflict = await txn.query(
        PharmacyDbSchema.tableDrugs,
        columns: const ['id', 'deleted_at'],
        where: 'workspace_id = ? AND code = ? AND id != ?',
        whereArgs: [ws, cleanCode, id],
        limit: 1,
      );
      if (codeConflict.isNotEmpty) {
        final isDeleted = '${codeConflict.first['deleted_at'] ?? ''}'.trim().isNotEmpty;
        throw StateError(
          isDeleted
              ? 'الرمز الدوائي ($cleanCode) مستخدم سابقاً لصنف محذوف. يرجى اختيار رمز مختلف للحفاظ على سلامة السجل التاريخي.'
              : 'الرمز الدوائي ($cleanCode) مسجل بالفعل لصنف آخر. يرجى اختيار رمز فريد أو تعديل الصنف الحالي.',
        );
      }

      final preservedBuy = permissions.isAdmin
          ? drug.buyPriceBox
          : (existing.isNotEmpty ? _asDouble(existing.first['buy_price_box']) : 0.0);

      final normalized = PharmacyDrug(
        id: id,
        code: cleanCode,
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

      if (existing.isEmpty) {
        await txn.insert(PharmacyDbSchema.tableDrugs, row);
      } else {
        final patch = Map<String, Object?>.from(row)..remove('id')..remove('workspace_id');
        await txn.update(
          PharmacyDbSchema.tableDrugs,
          patch,
          where: 'id = ? AND workspace_id = ?',
          whereArgs: [id, ws],
        );
      }

      await _recordSync(
        txn,
        entityType: EntityKind.pharmacyDrug,
        entityId: id,
        opType: existing.isEmpty ? OpKind.create : OpKind.update,
        payload: row,
      );
    });
  }

  /// حذف ناعم لصنف دوائي مع التحقق من عدم وجود رصيد مخزني فعلي ما لم يُعطّل فقط.
  Future<void> deleteDrug(
    String drugId, {
    required EffectivePermissions permissions,
    bool deactivateOnly = false,
  }) async {
    _requireCatalogManager(permissions, 'حذف أو تعطيل الأصناف الدوائية');
    final cleanId = drugId.trim();
    if (cleanId.isEmpty) return;

    await ensureTables();
    final db = await _db;
    final ws = _effectiveWorkspaceId;
    final nowIso = DateTime.now().toIso8601String();

    await db.transaction((txn) async {
      final existing = await txn.query(
        PharmacyDbSchema.tableDrugs,
        where: "id = ? AND workspace_id = ? AND COALESCE(deleted_at, '') = ''",
        whereArgs: [cleanId, ws],
        limit: 1,
      );
      if (existing.isEmpty) return;

      if (!deactivateOnly) {
        final stockRows = await txn.rawQuery(
          "SELECT COALESCE(SUM(base_units_qty), 0) AS qty FROM ${PharmacyDbSchema.tableBatches} "
          "WHERE workspace_id = ? AND drug_id = ? AND COALESCE(deleted_at, '') = ''",
          [ws, cleanId],
        );
        final totalQty = (stockRows.firstOrNull?['qty'] as num?)?.toInt() ?? 0;
        if (totalQty > 0) {
          throw StateError(
            'لا يمكن حذف الصنف لأنه يحتوي على رصيد مخزني قائم ($totalQty وحدة أساسية). يمكنك تعطيله بدلاً من الحذف.',
          );
        }
      }

      final patch = deactivateOnly
          ? <String, Object?>{'is_active': 0, 'updated_at': nowIso}
          : <String, Object?>{'is_active': 0, 'deleted_at': nowIso, 'updated_at': nowIso};
      await txn.update(
        PharmacyDbSchema.tableDrugs,
        patch,
        where: 'id = ? AND workspace_id = ?',
        whereArgs: [cleanId, ws],
      );

      await _recordSync(
        txn,
        entityType: EntityKind.pharmacyDrug,
        entityId: cleanId,
        opType: deactivateOnly ? OpKind.update : OpKind.delete_,
        payload: <String, Object?>{...existing.first, ...patch},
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
      final cleanDrugId = batch.drugId.trim();
      final cleanBatchNo = batch.batchNo.trim();
      final existing = await txn.query(
        PharmacyDbSchema.tableBatches,
        where: 'id = ? AND workspace_id = ?',
        whereArgs: [id, ws],
        limit: 1,
      );
      final batchConflict = await txn.query(
        PharmacyDbSchema.tableBatches,
        columns: const ['id', 'deleted_at'],
        where: 'workspace_id = ? AND drug_id = ? AND batch_no = ? AND id != ?',
        whereArgs: [ws, cleanDrugId, cleanBatchNo, id],
        limit: 1,
      );
      if (batchConflict.isNotEmpty) {
        final isDeleted = '${batchConflict.first['deleted_at'] ?? ''}'.trim().isNotEmpty;
        throw StateError(
          isDeleted
              ? 'رقم التشغيلة ($cleanBatchNo) مستخدم سابقاً لتشغيلة محذوفة لهذا الدواء. يرجى استخدام رقم مختلف.'
              : 'رقم التشغيلة ($cleanBatchNo) موجود مسبقاً لهذا الدواء. يرجى تعديل التشغيلة الحالية أو استلام مشتريات عليها.',
        );
      }

      final preservedCost = permissions.isAdmin
          ? batch.buyPricePerBox
          : (existing.isNotEmpty
              ? _asDouble(existing.first['buy_price_per_box'])
              : 0.0);

      final normalized = batch.copyWith(
        id: id,
        drugId: cleanDrugId,
        batchNo: cleanBatchNo,
        expiryDate: batch.expiryDate.trim(),
        buyPricePerBox: preservedCost,
      );

      final row = <String, Object?>{
        ...normalized.toMap(),
        'workspace_id': ws,
        'updated_at': nowIso,
        'deleted_at': '',
      };

      if (existing.isEmpty) {
        await txn.insert(PharmacyDbSchema.tableBatches, row);
      } else {
        final patch = Map<String, Object?>.from(row)..remove('id')..remove('workspace_id');
        await txn.update(
          PharmacyDbSchema.tableBatches,
          patch,
          where: 'id = ? AND workspace_id = ?',
          whereArgs: [id, ws],
        );
      }

      final existingQty = existing.isNotEmpty
          ? ((existing.first['base_units_qty'] as num?)?.toInt() ??
              int.tryParse('${existing.first['base_units_qty'] ?? ''}'.trim()) ??
              -1)
          : -1;
      await _recordSync(
        txn,
        entityType: EntityKind.pharmacyBatch,
        entityId: id,
        opType: existing.isEmpty ? OpKind.create : OpKind.update,
        payload: {
          ...row,
          if (existing.isNotEmpty && normalized.baseUnitsQty == existingQty)
            '__preserve_base_units_qty': 1,
        },
      );
    });
  }

  /// تحديث حالة الحجر للتشغيلة ذرياً دون المساس بالرصيد المتزامن من نقاط البيع.
  Future<void> setBatchQuarantine({
    required String batchId,
    required bool quarantined,
    required EffectivePermissions permissions,
  }) async {
    _requireCatalogManager(permissions, 'حجر أو فك حجر التشغيلات');
    final cleanId = batchId.trim();
    if (cleanId.isEmpty) return;

    await ensureTables();
    final db = await _db;
    final ws = _effectiveWorkspaceId;
    final nowIso = DateTime.now().toIso8601String();

    await db.transaction((txn) async {
      final rows = await txn.query(
        PharmacyDbSchema.tableBatches,
        where: "id = ? AND workspace_id = ? AND COALESCE(deleted_at, '') = ''",
        whereArgs: [cleanId, ws],
        limit: 1,
      );
      if (rows.isEmpty) {
        throw StateError('التشغيلة المطلوبة غير موجودة.');
      }
      final patch = <String, Object?>{
        'quarantined': quarantined ? 1 : 0,
        'updated_at': nowIso,
      };
      await txn.update(
        PharmacyDbSchema.tableBatches,
        patch,
        where: 'id = ? AND workspace_id = ?',
        whereArgs: [cleanId, ws],
      );
      await _recordSync(
        txn,
        entityType: EntityKind.pharmacyBatch,
        entityId: cleanId,
        opType: OpKind.update,
        payload: <String, Object?>{
          ...rows.first,
          ...patch,
          '__preserve_base_units_qty': 1,
        },
      );
    });
  }

  /// إتلاف كامل أو جزئي لتشغيلة مع سبب إلزامي وتسجيل حركة مخزون (disposal) ذرية قابلة للتدقيق.
  Future<void> disposeBatch({
    required String batchId,
    int? disposeBaseUnitsQty,
    required String reason,
    required EffectivePermissions permissions,
    String? byUser,
    bool keepQuarantined = true,
  }) async {
    _requireCatalogManager(permissions, 'إتلاف التشغيلات والأدوية التالفة');
    final cleanId = batchId.trim();
    final cleanReason = reason.trim();
    if (cleanId.isEmpty) throw StateError('معرّف التشغيلة مطلوب.');
    if (cleanReason.isEmpty) throw StateError('سبب الإتلاف إلزامي لتوثيق الرقابة المخزنية.');

    await ensureTables();
    final db = await _db;
    final ws = _effectiveWorkspaceId;
    final nowIso = DateTime.now().toIso8601String();
    final dateIso = todayIso();
    final actor = (byUser ?? permissions.email).trim();

    await db.transaction((txn) async {
      final bRows = await txn.query(
        PharmacyDbSchema.tableBatches,
        where: "id = ? AND workspace_id = ? AND COALESCE(deleted_at, '') = ''",
        whereArgs: [cleanId, ws],
        limit: 1,
      );
      if (bRows.isEmpty) throw StateError('التشغيلة المطلوبة غير موجودة.');
      final b = bRows.first;
      final currentQty = (b['base_units_qty'] as num?)?.toInt() ?? 0;
      if (currentQty <= 0) {
        throw StateError('رصيد هذه التشغيلة صفر بالفعل.');
      }
      final deductQty = disposeBaseUnitsQty ?? currentQty;
      if (deductQty <= 0 || deductQty > currentQty) {
        throw StateError('كمية الإتلاف يجب أن تكون بين 1 و $currentQty وحدة أساسية.');
      }

      final drugId = '${b['drug_id'] ?? ''}'.trim();
      final dRows = await txn.query(
        PharmacyDbSchema.tableDrugs,
        columns: const ['trade_name'],
        where: 'id = ? AND workspace_id = ?',
        whereArgs: [drugId, ws],
        limit: 1,
      );
      final drugName = dRows.isNotEmpty ? '${dRows.first['trade_name'] ?? drugId}' : drugId;
      final batchNo = '${b['batch_no'] ?? ''}'.trim();
      final newQty = currentQty - deductQty;
      final newQuarantined = (newQty == 0 || keepQuarantined)
          ? 1
          : ((b['quarantined'] as num?)?.toInt() ?? 0);

      final patch = <String, Object?>{
        'base_units_qty': newQty,
        'quarantined': newQuarantined,
        'updated_at': nowIso,
      };
      await txn.update(
        PharmacyDbSchema.tableBatches,
        patch,
        where: 'id = ? AND workspace_id = ?',
        whereArgs: [cleanId, ws],
      );

      final docNo = 'DSP-${nowIso.replaceAll(RegExp(r'[^0-9]'), '').substring(0, 14)}';
      final movId = newGlobalId().toString();
      final movRow = <String, Object?>{
        'id': movId,
        'workspace_id': ws,
        'date': dateIso,
        'time': _timeOf(nowIso),
        'type': MovementType.disposal.key,
        'doc_no': docNo,
        'drug_id': drugId,
        'drug_name': drugName,
        'batch_id': cleanId,
        'batch_no': batchNo,
        'delta_base_units': -deductQty,
        'balance_after_base_units': newQty,
        'note': 'إتلاف مخزون: $cleanReason',
        'by_user': actor,
        'updated_at': nowIso,
        'deleted_at': '',
      };
      await txn.insert(PharmacyDbSchema.tableMovements, movRow);

      await _recordSync(
        txn,
        entityType: EntityKind.pharmacyBatch,
        entityId: cleanId,
        opType: OpKind.update,
        payload: <String, Object?>{
          ...b,
          ...patch,
          '__has_movement_delta': 1,
        },
      );
      await _recordSync(
        txn,
        entityType: EntityKind.pharmacyMovement,
        entityId: movId,
        opType: OpKind.create,
        payload: <String, Object?>{
          ...movRow,
          '__apply_batch_delta': 1,
        },
      );
    });
  }

  /// مرتجع لمورد (Supplier Return) مع خصم ذري من التشغيلة وتوثيق حركة ومزامنة وقيد مالي عند الارتباط.
  Future<void> recordSupplierReturn({
    required String batchId,
    required int returnBaseUnitsQty,
    required String supplierName,
    required String reason,
    required EffectivePermissions permissions,
    String? docNo,
    String? byUser,
    int? supplierAccountId,
    int? cashboxId,
    bool isCashRefund = false,
    String currency = 'YER',
    double exchangeRate = 1.0,
    double? customRefundAmount,
  }) async {
    _requireCatalogManager(permissions, 'تسجيل مرتجع مورد');
    final cleanId = batchId.trim();
    final cleanSupplier = supplierName.trim();
    final cleanReason = reason.trim();
    if (cleanId.isEmpty) throw StateError('معرّف التشغيلة مطلوب.');
    if (cleanSupplier.isEmpty) throw StateError('اسم المورد مطلوب.');
    if (returnBaseUnitsQty <= 0) throw StateError('الكمية المرتجعة للمورد يجب أن تكون أكبر من صفر.');
    if (cleanReason.isEmpty) throw StateError('سبب الإرجاع للمورد مطلوب.');

    await ensureTables();
    final db = await _db;
    final ws = _effectiveWorkspaceId;
    final nowIso = DateTime.now().toIso8601String();
    final dateIso = todayIso();
    final actor = (byUser ?? permissions.email).trim();
    final cleanDocNo = (docNo ?? '').trim().isNotEmpty
        ? docNo!.trim()
        : 'SRT-${nowIso.replaceAll(RegExp(r'[^0-9]'), '').substring(0, 14)}';

    await db.transaction((txn) async {
      final bRows = await txn.query(
        PharmacyDbSchema.tableBatches,
        where: "id = ? AND workspace_id = ? AND COALESCE(deleted_at, '') = ''",
        whereArgs: [cleanId, ws],
        limit: 1,
      );
      if (bRows.isEmpty) throw StateError('التشغيلة المطلوبة غير موجودة.');
      final b = bRows.first;
      final currentQty = (b['base_units_qty'] as num?)?.toInt() ?? 0;
      if (returnBaseUnitsQty > currentQty) {
        throw StateError('الكمية المرتجعة ($returnBaseUnitsQty) تتجاوز رصيد التشغيلة ($currentQty).');
      }

      final drugId = '${b['drug_id'] ?? ''}'.trim();
      final drugs = await _queryDrugs(txn, includeInactive: true, isAdmin: true);
      final drug = drugs.where((d) => d.id == drugId).firstOrNull;
      final drugName = drug?.tradeName ?? drugId;
      final perBox = drug != null ? baseUnitsPerBox(drug) : 1;
      final batchNo = '${b['batch_no'] ?? ''}'.trim();
      final boxCost = _asDouble(b['buy_price_per_box'], fallback: drug?.buyPriceBox ?? 0.0);
      final refundAmount = roundMoney(
        customRefundAmount ?? ((returnBaseUnitsQty / perBox) * boxCost),
      );
      final newQty = currentQty - returnBaseUnitsQty;

      final patch = <String, Object?>{
        'base_units_qty': newQty,
        'updated_at': nowIso,
      };
      await txn.update(
        PharmacyDbSchema.tableBatches,
        patch,
        where: 'id = ? AND workspace_id = ?',
        whereArgs: [cleanId, ws],
      );

      final movId = newGlobalId().toString();
      final movRow = <String, Object?>{
        'id': movId,
        'workspace_id': ws,
        'date': dateIso,
        'time': _timeOf(nowIso),
        'type': MovementType.supplierReturn.key,
        'doc_no': cleanDocNo,
        'drug_id': drugId,
        'drug_name': drugName,
        'batch_id': cleanId,
        'batch_no': batchNo,
        'delta_base_units': -returnBaseUnitsQty,
        'balance_after_base_units': newQty,
        'note': 'مرتجع مورد ($cleanSupplier): $cleanReason',
        'by_user': actor,
        'updated_at': nowIso,
        'deleted_at': '',
      };
      await txn.insert(PharmacyDbSchema.tableMovements, movRow);

      await _recordSync(
        txn,
        entityType: EntityKind.pharmacyBatch,
        entityId: cleanId,
        opType: OpKind.update,
        payload: <String, Object?>{
          ...b,
          ...patch,
          '__has_movement_delta': 1,
        },
      );
      await _recordSync(
        txn,
        entityType: EntityKind.pharmacyMovement,
        entityId: movId,
        opType: OpKind.create,
        payload: <String, Object?>{
          ...movRow,
          '__apply_batch_delta': 1,
        },
      );

      if (refundAmount > 0) {
        final resolvedSuppId = await _resolveActiveAccountId(
          txn,
          explicitId: supplierAccountId,
          nameHint: cleanSupplier,
          preferredKind: 'supplier',
        );
        await _postCoreLedgerEntry(
          txn,
          opType: isCashRefund ? OpType.revenue : OpType.debit,
          amount: refundAmount,
          currency: currency,
          exchangeRate: exchangeRate,
          dateIso: dateIso,
          nowIso: nowIso,
          docNo: cleanDocNo,
          description: 'مرتجع مورد صيدلية ($cleanSupplier) — $drugName ($batchNo)',
          notes: 'سبب الإرجاع: $cleanReason',
          category: 'مشتريات',
          docKind: 'purchase_return',
          refKind: 'purchase_return',
          actorName: actor,
          accountId: resolvedSuppId,
          accountKind: 'supplier',
          explicitCashboxId: isCashRefund ? cashboxId : null,
          createCashboxMove: isCashRefund,
        );
      }
    });
  }

  /// تسوية جرد فعلية لتشغيلة (Stocktake) باستخدام computeStocktakeVariance وتوثيق الحركة.
  Future<Map<String, dynamic>> recordStocktakeAdjustment({
    required String batchId,
    required int countedBaseUnits,
    required String reason,
    required EffectivePermissions permissions,
    String? docNo,
    String? byUser,
  }) async {
    _requireCatalogManager(permissions, 'تسوية الجرد المخزني');
    final cleanId = batchId.trim();
    final cleanReason = reason.trim();
    if (cleanId.isEmpty) throw StateError('معرّف التشغيلة مطلوب.');
    if (countedBaseUnits < 0) throw StateError('الكمية الفعلية لا يمكن أن تكون سالبة.');
    if (cleanReason.isEmpty) throw StateError('سبب تسوية الجرد إلزامي.');

    await ensureTables();
    final db = await _db;
    final ws = _effectiveWorkspaceId;
    final nowIso = DateTime.now().toIso8601String();
    final dateIso = todayIso();
    final actor = (byUser ?? permissions.email).trim();
    final cleanDocNo = (docNo ?? '').trim().isNotEmpty
        ? docNo!.trim()
        : 'STK-${nowIso.replaceAll(RegExp(r'[^0-9]'), '').substring(0, 14)}';

    return db.transaction<Map<String, dynamic>>((txn) async {
      final bRows = await txn.query(
        PharmacyDbSchema.tableBatches,
        where: "id = ? AND workspace_id = ? AND COALESCE(deleted_at, '') = ''",
        whereArgs: [cleanId, ws],
        limit: 1,
      );
      if (bRows.isEmpty) throw StateError('التشغيلة المطلوبة غير موجودة.');
      final b = bRows.first;
      final bookQty = (b['base_units_qty'] as num?)?.toInt() ?? 0;
      final drugId = '${b['drug_id'] ?? ''}'.trim();
      final drugs = await _queryDrugs(txn, includeInactive: true, isAdmin: true);
      final drug = drugs.where((d) => d.id == drugId).firstOrNull;
      final drugName = drug?.tradeName ?? drugId;
      final perBox = drug != null ? baseUnitsPerBox(drug) : 1;
      final boxCost = _asDouble(b['buy_price_per_box'], fallback: drug?.buyPriceBox ?? 0.0);
      final variance = computeStocktakeVariance(bookQty, countedBaseUnits, boxCost, perBox);
      final diff = (variance['diffBaseUnits'] as num).toInt();

      if (diff == 0) {
        return variance;
      }

      final patch = <String, Object?>{
        'base_units_qty': countedBaseUnits,
        'updated_at': nowIso,
      };
      await txn.update(
        PharmacyDbSchema.tableBatches,
        patch,
        where: 'id = ? AND workspace_id = ?',
        whereArgs: [cleanId, ws],
      );

      final movId = newGlobalId().toString();
      final movRow = <String, Object?>{
        'id': movId,
        'workspace_id': ws,
        'date': dateIso,
        'time': _timeOf(nowIso),
        'type': MovementType.stocktake.key,
        'doc_no': cleanDocNo,
        'drug_id': drugId,
        'drug_name': drugName,
        'batch_id': cleanId,
        'batch_no': '${b['batch_no'] ?? ''}'.trim(),
        'delta_base_units': diff,
        'balance_after_base_units': countedBaseUnits,
        'note': 'تسوية جرد (دفتري: $bookQty، فعلي: $countedBaseUnits): $cleanReason',
        'by_user': actor,
        'updated_at': nowIso,
        'deleted_at': '',
      };
      await txn.insert(PharmacyDbSchema.tableMovements, movRow);

      await _recordSync(
        txn,
        entityType: EntityKind.pharmacyBatch,
        entityId: cleanId,
        opType: OpKind.update,
        payload: <String, Object?>{
          ...b,
          ...patch,
          '__has_movement_delta': 1,
        },
      );
      await _recordSync(
        txn,
        entityType: EntityKind.pharmacyMovement,
        entityId: movId,
        opType: OpKind.create,
        payload: <String, Object?>{
          ...movRow,
          '__apply_batch_delta': 1,
        },
      );

      return variance;
    });
  }

  // ---------------------------------------------------------------------------
  // فواتير نقطة البيع والمرتجعات (Pharmacy Invoices & Lines)
  // ---------------------------------------------------------------------------

  Future<void> postInvoice(
    PharmacyInvoice invoice, {
    required EffectivePermissions permissions,
    String? enteredDevice,
    bool requireLinkedReturnInvoice = false,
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
      // 1. فحص الترحيل المزدوج والتعارض عبر المعرّف ورقم الفاتورة معاً لمنع المسح التتابعي
      final existingById = await txn.query(
        PharmacyDbSchema.tableInvoices,
        columns: const ['id', 'invoice_no', 'status', 'deleted_at'],
        where: 'workspace_id = ? AND id = ?',
        whereArgs: [ws, invoiceId],
        limit: 1,
      );
      if (existingById.isNotEmpty && existingById.first['status'] == 'posted') {
        throw StateError(
          'الفاتورة رقم (${existingById.first['invoice_no']}) مرحّلة مسبقاً ولا يمكن إعادة ترحيلها أو استبدالها.',
        );
      }

      final existingByNo = await txn.query(
        PharmacyDbSchema.tableInvoices,
        columns: const ['id', 'status', 'deleted_at'],
        where: 'workspace_id = ? AND invoice_no = ?',
        whereArgs: [ws, invoiceNo],
        limit: 1,
      );
      if (existingByNo.isNotEmpty) {
        final conflictId = '${existingByNo.first['id'] ?? ''}';
        if (existingByNo.first['status'] == 'posted') {
          throw StateError(
            'الفاتورة رقم ($invoiceNo) مرحّلة مسبقاً ولا يمكن إعادة ترحيلها.',
          );
        }
        if (conflictId != invoiceId) {
          throw StateError(
            'رقم الفاتورة ($invoiceNo) مستخدم مسبقاً لفاتورة أخرى. يرجى استخدام رقم فاتورة جديد.',
          );
        }
      }
      final existing = existingById.isNotEmpty ? existingById : existingByNo;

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
        exchangeRate: invoice.exchangeRate,
        paymentSplit: invoice.paymentSplit,
        linkedInvoiceNo: invoice.linkedInvoiceNo,
        invoiceId: invoiceId,
        lines: invoice.lines,
        drugs: drugs,
        batches: batches,
        refDateIso: invoice.date,
        allInvoices: allInvoices,
        requireLinkedReturnInvoice: requireLinkedReturnInvoice,
      );

      if (!val.ok) {
        throw StateError(val.errors.join(' | '));
      }

      // 4. ربط اختياري بحساب العميل/الصندوق/الدفتر الأساسي (إن وُجدت جداول النظام الأساسي)
      final totals = calculateInvoiceTotals(
        invoice.lines,
        invoice.discountPercent,
        invoice.extraFees,
        invoice.invoiceType,
        invoice.insurancePercent,
      );
      final isReturn = invoice.invoiceType == InvoiceType.return_;
      final resolvedCustId = await _resolveActiveAccountId(
        txn,
        explicitId: invoice.customerAccountId,
        nameHint: invoice.customerName,
        preferredKind: 'customer',
      );
      final resolvedCb = await _resolveActiveCashbox(
        txn,
        explicitId: invoice.cashboxId,
        nameHint: invoice.cashboxName,
        currency: invoice.currency,
      );

      int? coreTxId;
      final split = invoice.paymentSplit;
      if (invoice.paymentMethod == 'مختلط' && split != null) {
        if (split.cash > 0) {
          final cashTxId = await _postCoreLedgerEntry(
            txn,
            opType: isReturn ? OpType.expense : OpType.revenue,
            amount: split.cash,
            currency: invoice.currency,
            exchangeRate: invoice.exchangeRate,
            dateIso: invoice.date,
            nowIso: nowIso,
            docNo: invoiceNo,
            description: isReturn
                ? 'استرداد نقدي لمرتجع صيدلية #$invoiceNo'
                : 'مبيعات صيدلية (جزء نقدي) #$invoiceNo',
            notes: '[PHARMACY_INV:$invoiceId] [PAY_CHANNEL:cash]',
            category: isReturn ? 'مرتجعات' : 'مبيعات صيدلية',
            docKind: isReturn ? 'sale_return' : '',
            refKind: isReturn ? 'sale_return' : 'sale',
            actorName: invoice.pharmacistName,
            accountId: resolvedCustId,
            accountKind: 'customer',
            explicitCashboxId: resolvedCb?.id,
            cashboxNameHint: invoice.cashboxName,
            warehouseId: invoice.warehouseId,
            createCashboxMove: true,
          );
          coreTxId ??= cashTxId;
        }
        if (split.transfer > 0) {
          final transferTxId = await _postCoreLedgerEntry(
            txn,
            opType: isReturn ? OpType.expense : OpType.revenue,
            amount: split.transfer,
            currency: invoice.currency,
            exchangeRate: invoice.exchangeRate,
            dateIso: invoice.date,
            nowIso: nowIso,
            docNo: invoiceNo,
            description: isReturn
                ? 'استرداد تحويل لمرتجع صيدلية #$invoiceNo'
                : 'مبيعات صيدلية (جزء تحويل) #$invoiceNo',
            notes: '[PHARMACY_INV:$invoiceId] [PAY_CHANNEL:transfer]',
            category: isReturn ? 'مرتجعات' : 'مبيعات صيدلية',
            docKind: isReturn ? 'sale_return' : '',
            refKind: isReturn ? 'sale_return' : 'sale',
            actorName: invoice.pharmacistName,
            accountId: resolvedCustId,
            accountKind: 'customer',
            explicitCashboxId: resolvedCb?.id,
            cashboxNameHint: invoice.cashboxName,
            warehouseId: invoice.warehouseId,
            createCashboxMove: true,
          );
          coreTxId ??= transferTxId;
        }
        if (split.credit > 0) {
          final creditTxId = await _postCoreLedgerEntry(
            txn,
            opType: isReturn ? OpType.credit : OpType.debit,
            amount: split.credit,
            currency: invoice.currency,
            exchangeRate: invoice.exchangeRate,
            dateIso: invoice.date,
            nowIso: nowIso,
            docNo: invoiceNo,
            description: isReturn
                ? 'خصم آجل لمرتجع صيدلية #$invoiceNo'
                : 'مبيعات صيدلية (جزء آجل) #$invoiceNo',
            notes: '[PHARMACY_INV:$invoiceId]',
            category: isReturn ? 'مرتجعات' : 'مبيعات صيدلية',
            docKind: isReturn ? 'sale_return' : '',
            refKind: isReturn ? 'sale_return' : 'sale',
            actorName: invoice.pharmacistName,
            accountId: resolvedCustId,
            accountKind: 'customer',
            warehouseId: invoice.warehouseId,
            createCashboxMove: false,
          );
          coreTxId ??= creditTxId;
        }
      } else {
        final payable = totals.patientPayable;
        if (payable > 0) {
          final isCredit = invoice.invoiceType == InvoiceType.credit ||
              invoice.paymentMethod.contains('آجل');
          final isTransfer = invoice.paymentMethod.contains('تحويل') ||
              invoice.paymentMethod.contains('بطاق');
          coreTxId = await _postCoreLedgerEntry(
            txn,
            opType: isCredit
                ? (isReturn ? OpType.credit : OpType.debit)
                : (isReturn ? OpType.expense : OpType.revenue),
            amount: payable,
            currency: invoice.currency,
            exchangeRate: invoice.exchangeRate,
            dateIso: invoice.date,
            nowIso: nowIso,
            docNo: invoiceNo,
            description: isReturn
                ? 'مرتجع مبيعات صيدلية #$invoiceNo (${invoice.customerName})'
                : 'مبيعات صيدلية #$invoiceNo (${invoice.customerName})',
            notes:
                '[PHARMACY_INV:$invoiceId]${isTransfer ? ' [PAY_CHANNEL:transfer]' : ''}'
                '${invoice.insuranceCompany.isNotEmpty ? ' [INS:${invoice.insuranceCompany}]' : ''}',
            category: isReturn ? 'مرتجعات' : 'مبيعات صيدلية',
            docKind: isReturn ? 'sale_return' : '',
            refKind: isReturn ? 'sale_return' : 'sale',
            actorName: invoice.pharmacistName,
            accountId: resolvedCustId,
            accountKind: 'customer',
            explicitCashboxId: isCredit ? null : resolvedCb?.id,
            cashboxNameHint: isCredit ? null : invoice.cashboxName,
            warehouseId: invoice.warehouseId,
            createCashboxMove: !isCredit,
          );
        }
      }

      // 5. حفظ رأس الفاتورة (بدون ConflictAlgorithm.replace لحماية البنود والسجل التاريخي)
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
        'customer_account_id': resolvedCustId ?? invoice.customerAccountId,
        'cashbox_id': resolvedCb?.id ?? invoice.cashboxId,
        'warehouse_id': invoice.warehouseId,
        'core_tx_id': coreTxId,
      };

      if (existingById.isEmpty) {
        await txn.insert(PharmacyDbSchema.tableInvoices, invoiceMap);
      } else {
        final patch = Map<String, Object?>.from(invoiceMap)
          ..remove('id')
          ..remove('workspace_id');
        await txn.update(
          PharmacyDbSchema.tableInvoices,
          patch,
          where: 'id = ? AND workspace_id = ?',
          whereArgs: [invoiceId, ws],
        );
      }

      // 6. حفظ البنود وتحديث أرصدة التشغيلات ذرياً دون قصّ صامت للسالب
      await txn.delete(
        PharmacyDbSchema.tableInvoiceLines,
        where: 'workspace_id = ? AND invoice_id = ?',
        whereArgs: [ws, invoiceId],
      );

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
            '__has_movement_delta': 1,
          },
        );

        await _recordSync(
          txn,
          entityType: EntityKind.pharmacyMovement,
          entityId: movId,
          opType: OpKind.create,
          payload: {
            ...movRow,
            '__apply_batch_delta': 1,
          },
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
      final existingById = await txn.query(
        PharmacyDbSchema.tableInvoices,
        columns: const ['id', 'invoice_no', 'status'],
        where: 'workspace_id = ? AND id = ?',
        whereArgs: [ws, invoiceId],
        limit: 1,
      );
      if (existingById.isNotEmpty && existingById.first['status'] == 'posted') {
        throw StateError('لا يمكن تعليق فاتورة مرحّلة مسبقاً (${existingById.first['invoice_no']}).');
      }

      final existingByNo = await txn.query(
        PharmacyDbSchema.tableInvoices,
        columns: const ['id', 'status'],
        where: 'workspace_id = ? AND invoice_no = ?',
        whereArgs: [ws, invoiceNo],
        limit: 1,
      );
      if (existingByNo.isNotEmpty) {
        final conflictId = '${existingByNo.first['id'] ?? ''}';
        if (existingByNo.first['status'] == 'posted') {
          throw StateError('لا يمكن تعليق فاتورة مرحّلة مسبقاً ($invoiceNo).');
        }
        if (conflictId != invoiceId) {
          throw StateError('رقم الفاتورة ($invoiceNo) مستخدم لفاتورة أخرى.');
        }
      }
      final existing = existingById.isNotEmpty ? existingById : existingByNo;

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
        'customer_account_id': invoice.customerAccountId,
        'cashbox_id': invoice.cashboxId,
        'warehouse_id': invoice.warehouseId,
      };

      if (existingById.isEmpty) {
        await txn.insert(PharmacyDbSchema.tableInvoices, invoiceMap);
      } else {
        final patch = Map<String, Object?>.from(invoiceMap)
          ..remove('id')
          ..remove('workspace_id');
        await txn.update(
          PharmacyDbSchema.tableInvoices,
          patch,
          where: 'id = ? AND workspace_id = ?',
          whereArgs: [invoiceId, ws],
        );
      }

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

  Future<void> incrementInvoicePrintCount(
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
        where: "workspace_id = ? AND id = ? AND COALESCE(deleted_at, '') = ''",
        whereArgs: [ws, cleanId],
        limit: 1,
      );
      if (rows.isEmpty) return;
      final nextCount = ((rows.first['print_count'] as num?)?.toInt() ?? 0) + 1;
      await txn.update(
        PharmacyDbSchema.tableInvoices,
        {'print_count': nextCount, 'updated_at': nowIso},
        where: 'workspace_id = ? AND id = ?',
        whereArgs: [ws, cleanId],
      );
      final lineRows = await txn.query(
        PharmacyDbSchema.tableInvoiceLines,
        where: "workspace_id = ? AND invoice_id = ? AND COALESCE(deleted_at, '') = ''",
        whereArgs: [ws, cleanId],
      );
      await _recordSync(
        txn,
        entityType: EntityKind.pharmacyInvoice,
        entityId: cleanId,
        opType: OpKind.update,
        payload: <String, Object?>{
          ...rows.first,
          'print_count': nextCount,
          'updated_at': nowIso,
          'lines': lineRows,
        },
      );
    });
  }

  // ---------------------------------------------------------------------------
  // فواتير الشراء والبونص ومتوسط التكلفة المرجح
  // ---------------------------------------------------------------------------

  Future<List<PharmacyPurchaseRecord>> getPurchases({
    EffectivePermissions? permissions,
  }) async {
    if (permissions != null) _requireActive(permissions);
    await ensureTables();
    final db = await _db;
    final rows = await db.query(
      PharmacyDbSchema.tablePurchases,
      where: "workspace_id = ? AND COALESCE(deleted_at, '') = ''",
      whereArgs: [_effectiveWorkspaceId],
      orderBy: 'date DESC, entered_at DESC',
    );
    return rows
        .map((r) => PharmacyPurchaseRecord(
              id: (r['id'] ?? '').toString(),
              docNo: (r['doc_no'] ?? '').toString(),
              supplierInvoiceNo: (r['supplier_invoice_no'] ?? '').toString(),
              supplierName: (r['supplier_name'] ?? '').toString(),
              warehouseName: (r['warehouse_name'] ?? '').toString(),
              date: (r['date'] ?? '').toString(),
              paymentMethod: (r['payment_method'] ?? 'cash').toString(),
              notes: (r['notes'] ?? '').toString(),
              netTotal: _asDouble(r['net_total']),
              enteredBy: (r['entered_by'] ?? '').toString(),
              enteredAt: (r['entered_at'] ?? '').toString(),
              linesJson: (r['lines_json'] ?? '[]').toString(),
              supplierAccountId: _asNullableInt(r['supplier_account_id']),
              cashboxId: _asNullableInt(r['cashbox_id']),
              warehouseId: _asNullableInt(r['warehouse_id']),
              coreTxId: _asNullableInt(r['core_tx_id']),
            ))
        .toList();
  }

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
    String warehouseName = 'المستودع الرئيسي',
    int? warehouseId,
    int? supplierAccountId,
    int? cashboxId,
    String currency = 'YER',
    double exchangeRate = 1.0,
    bool allowExpiredReceive = false,
  }) async {
    _requireCatalogManager(permissions, 'تسجيل فواتير الشراء للمنشأة');
    final cleanDocNo = docNo.trim();
    final cleanSupplier = supplierName.trim();
    final cleanWarehouse = warehouseName.trim().isEmpty
        ? 'المستودع الرئيسي'
        : warehouseName.trim();
    final normalizedPayment = normalizePurchasePaymentMethod(paymentMethod);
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
      if (!allowExpiredReceive &&
          classifyExpiry(expiryDate, date) == ExpiryStatus.expired) {
        throw StateError(
          'لا يمكن استلام تشغيلة منتهية الصلاحية ($batchNo - $expiryDate) في فاتورة شراء.',
        );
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
        columns: const ['id'],
        where: 'workspace_id = ? AND doc_no = ?',
        whereArgs: [ws, cleanDocNo],
        limit: 1,
      );
      if (dup.isNotEmpty) {
        throw StateError('فاتورة الشراء رقم ($cleanDocNo) مسجلة مسبقاً.');
      }

      final roundedNet = roundMoney(netTotal);
      final resolvedSuppId = await _resolveActiveAccountId(
        txn,
        explicitId: supplierAccountId,
        nameHint: cleanSupplier,
        preferredKind: 'supplier',
      );
      final isCredit = normalizedPayment == 'credit';
      final isTransfer = normalizedPayment == 'transfer';
      final resolvedCb = isCredit
          ? null
          : await _resolveActiveCashbox(
              txn,
              explicitId: cashboxId,
              currency: currency,
            );

      int? coreTxId;
      if (roundedNet > 0) {
        coreTxId = await _postCoreLedgerEntry(
          txn,
          opType: isCredit ? OpType.credit : OpType.expense,
          amount: roundedNet,
          currency: currency,
          exchangeRate: exchangeRate,
          dateIso: date,
          nowIso: nowIso,
          docNo: cleanDocNo,
          description: 'فاتورة مشتريات صيدلية #$cleanDocNo ($cleanSupplier)',
          notes:
              '[PHARMACY_PUR:$purchaseId]${isTransfer ? ' [PAY_CHANNEL:transfer]' : ''}'
              '${supplierInvoiceNo.trim().isNotEmpty ? ' | فاتورة مورد: ${supplierInvoiceNo.trim()}' : ''}',
          category: 'مشتريات',
          docKind: 'purchase',
          refKind: 'purchase',
          actorName: user,
          accountId: resolvedSuppId,
          accountKind: 'supplier',
          explicitCashboxId: resolvedCb?.id,
          warehouseId: warehouseId,
          createCashboxMove: !isCredit,
        );
      }

      final purchaseRow = <String, Object?>{
        'id': purchaseId,
        'workspace_id': ws,
        'doc_no': cleanDocNo,
        'supplier_invoice_no': supplierInvoiceNo.trim(),
        'supplier_name': cleanSupplier,
        'warehouse_name': cleanWarehouse,
        'date': date,
        'payment_method': normalizedPayment,
        'notes': notes,
        'net_total': roundedNet,
        'entered_by': user,
        'entered_at': nowIso,
        'updated_at': nowIso,
        'deleted_at': '',
        'lines_json': jsonEncode(linesData),
        'supplier_account_id': resolvedSuppId ?? supplierAccountId,
        'cashbox_id': resolvedCb?.id ?? cashboxId,
        'warehouse_id': warehouseId,
        'core_tx_id': coreTxId,
      };

      await txn.insert(PharmacyDbSchema.tablePurchases, purchaseRow);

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
        // تجنب التقريب المبكر قبل تحويل تكلفة الوحدة إلى تكلفة العلبة
        final effectiveCostPerUnitUnrounded =
            effectiveUnitCostWithBonusUnrounded(qty, bonusQty, unitBuyPrice);
        final effectiveCostBox = effectiveCostPerUnitUnrounded *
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
          payload: {
            ...syncedBatchRow,
            if (!isNewBatch) '__has_movement_delta': 1,
          },
        );

        await _recordSync(
          txn,
          entityType: EntityKind.pharmacyMovement,
          entityId: movId,
          opType: OpKind.create,
          payload: {
            ...movRow,
            if (!isNewBatch) '__apply_batch_delta': 1,
          },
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
        columns: const ['id'],
        where: 'workspace_id = ? AND doc_no = ?',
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

      await txn.insert(PharmacyDbSchema.tableShifts, shiftRow);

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
