import 'package:flutter/foundation.dart';
import 'package:sqflite/sqflite.dart';

import '../core/accounting.dart';
import '../core/currency_math.dart';
import '../core/format.dart';
import '../core/ids.dart';
import '../core/models.dart';
import '../core/sfx.dart';
import 'daily_harvest_service.dart';
import 'repository.dart';
import 'sync/error_localization_mapper.dart';
import 'sync/operation.dart';
import 'sync/recorder.dart';
import 'sync/sync_diagnostics.dart';

/// إحصائيات حية لوردية عمل واحدة وتقرير الإقفال اليومي (Z-Report).
class ShiftMetrics {
  final double salesTotal;
  final double returnsTotal;
  final double netSales;
  final int invoiceCount;
  final double cashSales;
  final double electronicSales;
  final double creditSales;
  final double cashReturns;
  final double creditReturns;
  final double expensesTotal;
  final double receiptsTotal;
  final double paymentsTotal;
  final double transfersIn;
  final double transfersOut;
  final double expectedCash;
  final Map<String, double> byCurrency;

  const ShiftMetrics({
    this.salesTotal = 0,
    this.returnsTotal = 0,
    this.netSales = 0,
    this.invoiceCount = 0,
    this.cashSales = 0,
    this.electronicSales = 0,
    this.creditSales = 0,
    this.cashReturns = 0,
    this.creditReturns = 0,
    this.expensesTotal = 0,
    this.receiptsTotal = 0,
    this.paymentsTotal = 0,
    this.transfersIn = 0,
    this.transfersOut = 0,
    this.expectedCash = 0,
    this.byCurrency = const {},
  });
}

/// نتيجة إغلاق/تسليم وردية مع نص الإشعار الناتج.
class ShiftClosureResult {
  final WorkShift closedShift;
  final WorkShift? nextShift;
  final String notificationTitle;
  final String notificationBody;

  const ShiftClosureResult({
    required this.closedShift,
    this.nextShift,
    required this.notificationTitle,
    required this.notificationBody,
  });
}

/// خدمة إدارة دورات حياة الورديات وتبديل المستخدمين دون خلط الحركات المالية.
class ShiftService {
  ShiftService._();

  static Future<void> _recordShiftSync(
    DatabaseExecutor db, {
    required String workspaceId,
    required String deviceId,
    required Map<String, Object?> shiftRow,
    required OpKind opType,
    int? userId,
  }) async {
    final cleanDev = deviceId.trim();
    final shiftId = shiftRow['id'];
    if (cleanDev.isEmpty || shiftId == null) return;
    try {
      final rec = SyncRecorder(
        db: db,
        deviceId: cleanDev,
        workspaceId: workspaceId.trim().isEmpty ? 'default' : workspaceId.trim(),
        userId: userId,
      );
      await rec.record(
        entityType: EntityKind.workShift,
        entityId: '$shiftId',
        opType: opType,
        payload: Map<String, Object?>.from(shiftRow),
      );
    } catch (e) {
      debugPrint('ShiftService._recordShiftSync error (shift=$shiftId): $e');
      try {
        SyncDiagnostics.instance.recordLocalizedError(
          ErrorLocalizationMapper.map(
            e,
            customTitle: 'تعذّر تسجيل مزامنة الوردية',
          ),
        );
      } catch (_) {}
    }
  }

  static Future<(String defCode, Map<String, double> rates)> _loadCurrencyRates(
    DatabaseExecutor db, {
    List<CurrencyDef>? currencies,
    String? defaultCurrency,
  }) async {
    final rates = <String, double>{
      for (final c in kDefaultCurrencies) c.code.trim().toUpperCase(): c.rate,
    };
    var defCode = (defaultCurrency ?? '').trim();
    if (defCode.isEmpty) {
      try {
        final st = await db.query(
          'settings',
          columns: ['value'],
          where: "key = 'defaultCurrency'",
          limit: 1,
        );
        if (st.isNotEmpty) {
          defCode = '${st.first['value'] ?? ''}'.trim();
        }
      } catch (_) {}
    }
    if (defCode.isEmpty) defCode = 'YER';

    if (currencies != null && currencies.isNotEmpty) {
      for (final c in currencies) {
        final code = c.code.trim().toUpperCase();
        if (code.isNotEmpty && c.rate.isFinite && c.rate > 0) {
          rates[code] = c.rate;
        }
      }
    } else {
      try {
        final curRows = await db.query('currencies', columns: ['code', 'rate']);
        for (final r in curRows) {
          final code = '${r['code'] ?? ''}'.trim().toUpperCase();
          final rate = (r['rate'] as num?)?.toDouble() ?? 1.0;
          if (code.isNotEmpty && rate.isFinite && rate > 0) {
            rates[code] = rate;
          }
        }
      } catch (_) {}
    }
    return (defCode.toUpperCase(), rates);
  }

  /// يحوّل مبلغاً من عملة العملية إلى العملة الافتراضية باستخدام `baseRate` فقط
  /// (وليس `pairRate`).
  static double convertToDefaultCurrency({
    required double amount,
    required String txCurrency,
    double? txRate,
    required String defaultCurrencyCode,
    required Map<String, double> currencyRates,
  }) {
    final fromCode = txCurrency.trim().toUpperCase();
    final defCode = defaultCurrencyCode.trim().toUpperCase();
    if (fromCode.isNotEmpty && defCode.isNotEmpty && fromCode != defCode) {
      final resolvedRate = CurrencyMath.resolveBaseRate(
        fromCode,
        currencyRates,
        txBaseRate: txRate,
      );
      if (resolvedRate == 1.0 && amount != 0) {
        debugPrint(
          '[R3-H05] تحذير سعر صرف غير مضبوط: تحويل $amount من $fromCode إلى '
          '$defCode بسعر افتراضي 1.0.',
        );
      }
    }
    return CurrencyMath.convertWithBaseRate(
      amount,
      fromCurrency: txCurrency,
      toCurrency: defaultCurrencyCode,
      baseRates: currencyRates,
      fromBaseRateOverride: txRate,
    );
  }

  /// استعلام الوردية النشطة (`open`) الحالية للجهاز ومساحة العمل.
  static Future<WorkShift?> getOpenShift(
    DatabaseExecutor db, {
    required String workspaceId,
    required String deviceId,
    int? userId,
  }) async {
    final rows = await db.query(
      'work_shifts',
      where: userId != null
          ? "workspace_id = ? AND device_id = ? AND status = 'open' AND user_id = ?"
          : "workspace_id = ? AND device_id = ? AND status = 'open'",
      whereArgs: userId != null
          ? [workspaceId, deviceId, userId]
          : [workspaceId, deviceId],
      orderBy: 'id DESC',
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return WorkShift.fromMap(rows.first);
  }

  /// استعلام أي وردية معلّقة (`parked`) لمستخدم معين على نفس الجهاز.
  static Future<WorkShift?> getParkedShiftForUser(
    DatabaseExecutor db, {
    required String workspaceId,
    required String deviceId,
    required int userId,
  }) async {
    final rows = await db.query(
      'work_shifts',
      where:
          "workspace_id = ? AND device_id = ? AND status = 'parked' AND user_id = ?",
      whereArgs: [workspaceId, deviceId, userId],
      orderBy: 'id DESC',
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return WorkShift.fromMap(rows.first);
  }

  /// يتحقق مما إذا كان تاريخ فتح الوردية يقع في يوم تقويمي محلي سابق لليوم المرجعي.
  static bool isPreviousLocalCalendarDay(
    DateTime openedAt,
    DateTime referenceNow,
  ) {
    final openLocal = openedAt.isUtc ? openedAt.toLocal() : openedAt;
    final refLocal = referenceNow.isUtc ? referenceNow.toLocal() : referenceNow;
    final openDay = DateTime(openLocal.year, openLocal.month, openLocal.day);
    final refDay = DateTime(refLocal.year, refLocal.month, refLocal.day);
    return openDay.isBefore(refDay);
  }

  /// يغلق تلقائياً أي ورديات مفتوحة أو معلّقة بقيت من يوم تقويمي محلي سابق
  /// لمنع استمرار الوردية عبر عدة أيام متتالية مع حفظ أرقامها ومزامنتها.
  static Future<int> autoCloseCrossDayShifts(
    DatabaseExecutor db, {
    required String workspaceId,
    required String deviceId,
    int? syncUserId,
    DateTime? nowOverride,
  }) async {
    final now = nowOverride ?? DateTime.now();
    final nowIso = now.toIso8601String();
    final rows = await db.query(
      'work_shifts',
      where:
          "workspace_id = ? AND device_id = ? AND status IN ('open', 'parked')",
      whereArgs: [workspaceId, deviceId],
    );
    var closedCount = 0;
    for (final row in rows) {
      final shift = WorkShift.fromMap(row);
      if (shift.id == null) continue;
      if (!isPreviousLocalCalendarDay(shift.openedAt, now)) continue;

      final openLocal =
          shift.openedAt.isUtc ? shift.openedAt.toLocal() : shift.openedAt;
      final endOfShiftDay = DateTime(
        openLocal.year,
        openLocal.month,
        openLocal.day,
        23,
        59,
        59,
        999,
      );
      final effectiveUntil = endOfShiftDay.isBefore(now) ? endOfShiftDay : now;
      final metrics = await computeShiftMetrics(
        db,
        shift,
        until: effectiveUntil,
      );
      const autoNote = 'إغلاق تلقائي بسبب تغيّر اليوم';
      final mergedNotes = shift.notes.trim().isEmpty
          ? autoNote
          : (shift.notes.contains(autoNote)
              ? shift.notes.trim()
              : '${shift.notes.trim()} — $autoNote');
      final closedIso = effectiveUntil.toIso8601String();
      final patch = <String, Object?>{
        'status': 'closed',
        'closed_at': closedIso,
        'sales_total': metrics.salesTotal,
        'returns_total': metrics.returnsTotal,
        'net_sales': metrics.netSales,
        'invoice_count': metrics.invoiceCount,
        'notes': mergedNotes,
        'updated_at': nowIso,
      };
      await db.update(
        'work_shifts',
        patch,
        where: 'id = ?',
        whereArgs: [shift.id],
      );
      await _recordShiftSync(
        db,
        workspaceId: workspaceId,
        deviceId: deviceId,
        shiftRow: {...row, ...patch, 'id': shift.id},
        opType: OpKind.update,
        userId: syncUserId ?? shift.userId,
      );
      closedCount++;
    }
    return closedCount;
  }

  /// ضمان وجود وردية مفتوحة (`open`) للمستخدم الحالي وإرجاعها (تُستأنف المعلّقة من نفس اليوم فقط).
  static Future<WorkShift> ensureOpenShift(
    DatabaseExecutor db, {
    required String workspaceId,
    required String deviceId,
    required AppUser user,
    bool resumeParked = true,
    DateTime? nowOverride,
  }) async {
    final now = nowOverride ?? DateTime.now();
    // حارس اليوم المتقاطع: إغلاق أي ورديات مفتوحة أو معلّقة من أيام سابقة قبل الفتح/الاستئناف.
    await autoCloseCrossDayShifts(
      db,
      workspaceId: workspaceId,
      deviceId: deviceId,
      syncUserId: user.id,
      nowOverride: now,
    );

    final existingOpen = await getOpenShift(
      db,
      workspaceId: workspaceId,
      deviceId: deviceId,
      userId: user.id,
    );
    if (existingOpen != null) {
      return existingOpen;
    }

    // تعليق أي وردية مفتوحة لمستخدم آخر تركها مفتوحة على نفس الجهاز
    final otherOpens = await db.query(
      'work_shifts',
      where: "workspace_id = ? AND device_id = ? AND status = 'open'",
      whereArgs: [workspaceId, deviceId],
    );
    final nowIso = now.toIso8601String();
    for (final row in otherOpens) {
      final other = WorkShift.fromMap(row);
      if (other.id == null) continue;
      if (other.userId == user.id) continue;
      final metrics = await computeShiftMetrics(db, other, until: now);
      final patch = <String, Object?>{
        'status': 'parked',
        'sales_total': metrics.salesTotal,
        'returns_total': metrics.returnsTotal,
        'net_sales': metrics.netSales,
        'invoice_count': metrics.invoiceCount,
        'updated_at': nowIso,
      };
      await db.update(
        'work_shifts',
        patch,
        where: 'id = ?',
        whereArgs: [other.id],
      );
      // [SHF-H1] مزامنة تعليق الوردية السابقة
      await _recordShiftSync(
        db,
        workspaceId: workspaceId,
        deviceId: deviceId,
        shiftRow: {...row, ...patch, 'id': other.id},
        opType: OpKind.update,
        userId: user.id ?? other.userId,
      );
    }

    if (resumeParked && user.id != null) {
      final parked = await getParkedShiftForUser(
        db,
        workspaceId: workspaceId,
        deviceId: deviceId,
        userId: user.id!,
      );
      if (parked != null &&
          parked.id != null &&
          !isPreviousLocalCalendarDay(parked.openedAt, now)) {
        final openLocal =
            parked.openedAt.isUtc ? parked.openedAt.toLocal() : parked.openedAt;
        final nowLocal = now.isUtc ? now.toLocal() : now;
        final isDifferentDay = openLocal.year != nowLocal.year ||
            openLocal.month != nowLocal.month ||
            openLocal.day != nowLocal.day;
        final nextNotifiedAt = isDifferentDay ? '' : parked.notifiedAt;
        final resumePatch = <String, Object?>{
          'status': 'open',
          'user_name': user.name,
          'planned_end_at': user.shiftEndTime,
          'notified_at': nextNotifiedAt,
          'updated_at': nowIso,
        };
        await db.update(
          'work_shifts',
          resumePatch,
          where: 'id = ?',
          whereArgs: [parked.id],
        );
        final resumed = parked.copyWith(
          status: 'open',
          userName: user.name,
          plannedEndAt: user.shiftEndTime,
          notifiedAt: nextNotifiedAt,
          updatedAt: now,
        );
        // [SHF-H1] مزامنة استئناف الوردية المعلّقة
        await _recordShiftSync(
          db,
          workspaceId: workspaceId,
          deviceId: deviceId,
          shiftRow: resumed.toMap()..['id'] = parked.id,
          opType: OpKind.update,
          userId: user.id,
        );
        return resumed;
      }
    }

    final newId = newGlobalId();
    final shift = WorkShift(
      id: newId,
      workspaceId: workspaceId,
      deviceId: deviceId,
      userId: user.id,
      userName: user.name,
      openedAt: now,
      plannedEndAt: user.shiftEndTime,
      status: 'open',
      updatedAt: now,
    );
    final map = shift.toMap()..['id'] = newId;
    final inserted = await db.insert(
      'work_shifts',
      map,
      conflictAlgorithm: ConflictAlgorithm.abort,
    );
    final effectiveId = inserted > 0 ? inserted : newId;
    final created = shift.copyWith(id: effectiveId);
    // [SHF-H1] مزامنة إنشاء الوردية الجديدة
    await _recordShiftSync(
      db,
      workspaceId: workspaceId,
      deviceId: deviceId,
      shiftRow: created.toMap()..['id'] = effectiveId,
      opType: OpKind.create,
      userId: user.id,
    );
    return created;
  }

  /// إرجاع معرف الوردية النشطة لربط المعاملات الجديدة بها ذرياً داخل معاملة DB.
  static Future<int?> ensureOpenShiftIdInTxn(
    DatabaseExecutor txn, {
    required String workspaceId,
    required String deviceId,
    required AppUser? user,
  }) async {
    if (user == null) return null;
    try {
      final shift = await ensureOpenShift(
        txn,
        workspaceId: workspaceId,
        deviceId: deviceId,
        user: user,
      );
      return shift.id;
    } catch (e) {
      debugPrint('ShiftService.ensureOpenShiftIdInTxn warning: $e');
      return null;
    }
  }

  static bool _isElectronicPayChannel(Tx tx) {
    final m = RegExp(r'\[PAY_CHANNEL:([^\]]+)\]').firstMatch(tx.notes);
    if (m == null) return false;
    final ch = (m.group(1) ?? '').trim().toLowerCase();
    return ch.isNotEmpty && ch != 'cash' && ch != 'نقدي' && ch != 'نقد';
  }

  /// حساب إحصائيات المبيعات والمرتجعات وتفصيل Z-Report بدقة لوردية محددة
  /// مع عزل مساحة العمل (`workspace_id`) وتحويل العملات للعملة الافتراضية.
  static Future<ShiftMetrics> computeShiftMetrics(
    DatabaseExecutor db,
    WorkShift shift, {
    DateTime? until,
    List<CurrencyDef>? currencies,
    String? defaultCurrency,
    int? cashboxId,
  }) async {
    final clauses = <String>[
      "(deleted_at IS NULL OR deleted_at = '')",
      "status != 'cancelled'",
    ];
    final whereArgs = <Object?>[];
    final ws = shift.workspaceId.trim();
    if (ws.isNotEmpty) {
      clauses.add('workspace_id = ?');
      whereArgs.add(ws);
    }
    if (shift.id != null && shift.userId != null) {
      clauses.add('(shift_id = ? OR (shift_id IS NULL AND created_by_user_id = ?))');
      whereArgs.addAll([shift.id, shift.userId]);
    } else if (shift.id != null) {
      clauses.add('(shift_id = ? OR shift_id IS NULL)');
      whereArgs.add(shift.id);
    }

    final rows = await db.query(
      'transactions',
      where: clauses.join(' AND '),
      whereArgs: whereArgs.isEmpty ? null : whereArgs,
    );

    final (defCode, curRates) = await _loadCurrencyRates(
      db,
      currencies: currencies,
      defaultCurrency: defaultCurrency,
    );

    final txIdsWithItems = <int>{};
    try {
      final candidateIds = rows
          .map((r) => (r['id'] as num?)?.toInt())
          .whereType<int>()
          .toList();
      if (candidateIds.isNotEmpty) {
        for (var i = 0; i < candidateIds.length; i += 200) {
          final slice = candidateIds.sublist(
            i,
            i + 200 > candidateIds.length ? candidateIds.length : i + 200,
          );
          final placeholders = List.filled(slice.length, '?').join(',');
          final itemTxRows = await db.rawQuery(
            'SELECT DISTINCT tx_id FROM transaction_items WHERE tx_id IN ($placeholders)',
            slice,
          );
          for (final ir in itemTxRows) {
            final tid = (ir['tx_id'] as num?)?.toInt();
            if (tid != null) txIdsWithItems.add(tid);
          }
        }
      }
    } catch (_) {}

    final endBound = until ?? shift.closedAt ?? DateTime.now();
    final openLocal =
        shift.openedAt.isUtc ? shift.openedAt.toLocal() : shift.openedAt;
    final endLocal = endBound.isUtc ? endBound.toLocal() : endBound;

    double sales = 0.0;
    double returns = 0.0;
    int invoices = 0;
    double cashSales = 0.0;
    double electronicSales = 0.0;
    double creditSales = 0.0;
    double cashReturns = 0.0;
    double creditReturns = 0.0;
    double expensesTotal = 0.0;
    double receiptsTotal = 0.0;
    double paymentsTotal = 0.0;
    final byCurrency = <String, double>{};

    for (final r in rows) {
      final tx = Tx.fromMap(r);

      bool belongs = false;
      if (shift.id != null && tx.shiftId != null) {
        belongs = tx.shiftId == shift.id;
      } else if (tx.shiftId == null &&
          shift.userId != null &&
          tx.createdByUserId == shift.userId) {
        final localDt = tx.date.isUtc ? tx.date.toLocal() : tx.date;
        belongs = !localDt.isBefore(openLocal) && !localDt.isAfter(endLocal);
      }
      if (!belongs) continue;

      final converted = convertToDefaultCurrency(
        amount: tx.amount,
        txCurrency: tx.currency,
        txRate: tx.rate,
        defaultCurrencyCode: defCode,
        currencyRates: curRates,
      );
      final isElec = _isElectronicPayChannel(tx);
      final curKey = tx.currency.trim().isEmpty
          ? defCode
          : tx.currency.trim().toUpperCase();

      // تصنيف المقبوضات والمدفوعات والمصروفات لحساب حركة الدرج الفعلية (Z-Report)
      if (tx.docKind == 'purchase' || tx.docKind == 'purchase_payment') {
        if ((tx.type == OpType.expense || tx.type == OpType.outflow) &&
            !isElec) {
          paymentsTotal += converted;
        }
        continue;
      }
      if (tx.docKind == 'sale_payment') {
        if (!isElec) receiptsTotal += converted;
        continue;
      }

      if (isNonSalesDoc(tx)) {
        if (tx.docKind == 'purchase_return' &&
            tx.type == OpType.revenue &&
            !isElec) {
          receiptsTotal += converted;
        } else if (tx.type == OpType.inflow && !isElec) {
          receiptsTotal += converted;
        } else if ((tx.type == OpType.outflow || tx.type == OpType.expense) &&
            !isElec) {
          paymentsTotal += converted;
        }
        continue;
      }

      final isRet = isReturnSaleTx(tx);
      final hasItems = tx.id != null && txIdsWithItems.contains(tx.id!);
      final isSale = isSaleTx(tx, hasItems: hasItems);

      if (isSale) {
        sales += converted;
        invoices++;
        byCurrency[curKey] = (byCurrency[curKey] ?? 0.0) + tx.amount;
        if (tx.type == OpType.revenue) {
          if (isElec) {
            electronicSales += converted;
          } else {
            cashSales += converted;
          }
        } else {
          creditSales += converted;
        }
      } else if (isRet) {
        returns += converted;
        byCurrency[curKey] = (byCurrency[curKey] ?? 0.0) - tx.amount;
        if (tx.type == OpType.expense) {
          if (!isElec) cashReturns += converted;
        } else {
          creditReturns += converted;
        }
      } else if (tx.type == OpType.expense) {
        if (!isElec) expensesTotal += converted;
      } else if (tx.type == OpType.inflow) {
        if (!isElec) receiptsTotal += converted;
      } else if (tx.type == OpType.outflow) {
        if (!isElec) paymentsTotal += converted;
      }
    }

    // قراءة تحويلات الصناديق والحركات اليدوية المرتبطة بهذه الوردية
    double transfersIn = 0.0;
    double transfersOut = 0.0;
    double manualIn = 0.0;
    double manualOut = 0.0;
    double cashboxShiftDelta = 0.0;
    var hasCashboxMoves = false;
    try {
      final mainCashboxIds = <int>{};
      try {
        final cbRows = await db.query(
          'cashboxes',
          columns: ['id', 'is_main'],
          where: "COALESCE(deleted_at, '') = ''",
        );
        for (final r in cbRows) {
          final cid = (r['id'] as num?)?.toInt();
          if (cid != null && ((r['is_main'] as num?)?.toInt() ?? 0) == 1) {
            mainCashboxIds.add(cid);
          }
        }
      } catch (_) {}

      final txRateById = <int, double>{};
      for (final r in rows) {
        final t = Tx.fromMap(r);
        if (t.id != null) txRateById[t.id!] = t.rate;
      }

      final cbClauses = <String>[
        "COALESCE(deleted_at, '') = ''",
      ];
      final cbArgs = <Object?>[];
      if (ws.isNotEmpty) {
        cbClauses.add('workspace_id = ?');
        cbArgs.add(ws);
      }
      if (cashboxId != null) {
        cbClauses.add('cashbox_id = ?');
        cbArgs.add(cashboxId);
      }
      final cbMoves = await db.query(
        'cashbox_moves',
        where: cbClauses.join(' AND '),
        whereArgs: cbArgs.isEmpty ? null : cbArgs,
      );

      final belongedMoves = <Map<String, Object?>>[];
      for (final m in cbMoves) {
        final mvShiftId = (m['shift_id'] as num?)?.toInt();
        final mvUserId = (m['created_by_user_id'] as num?)?.toInt();
        final mvDate = safeParseNullableDateTime(m['date']);
        bool mvBelongs = false;
        if (shift.id != null && mvShiftId != null) {
          mvBelongs = mvShiftId == shift.id;
        } else if (mvShiftId == null && mvDate != null) {
          final localDt = mvDate.isUtc ? mvDate.toLocal() : mvDate;
          final userOk = shift.userId == null ||
              mvUserId == null ||
              mvUserId == shift.userId;
          mvBelongs = userOk &&
              !localDt.isBefore(openLocal) &&
              !localDt.isAfter(endLocal);
        }
        if (mvBelongs) belongedMoves.add(m);
      }

      // عند الحساب الإجمالي بدون cashboxId محدد: إذا كان هناك تحويل بين درج
      // غير رئيسي وخزينة رئيسية (is_main == 1) داخل نفس الوردية، نتجاهل طرف
      // الخزينة الرئيسية حتى لا يلغي (+X - X = 0) أثر التوريد الفعلي من الدرج.
      final hasNonMainTransferLeg = cashboxId == null &&
          belongedMoves.any((m) {
            final rk = '${m['ref_kind'] ?? ''}'.trim().toLowerCase();
            final cid = (m['cashbox_id'] as num?)?.toInt();
            return rk == 'cashbox_transfer' &&
                cid != null &&
                !mainCashboxIds.contains(cid);
          });

      for (final m in belongedMoves) {
        final cid = (m['cashbox_id'] as num?)?.toInt();
        final amt = ((m['amount'] as num?) ?? 0.0).toDouble();
        final dir = '${m['direction'] ?? ''}'.trim().toLowerCase();
        final refKind = '${m['ref_kind'] ?? ''}'.trim().toLowerCase();
        final mvTxId = (m['tx_id'] as num?)?.toInt();
        final cur = '${m['currency'] ?? defCode}'.trim();
        final mvTxRate = mvTxId != null ? (txRateById[mvTxId] ?? 1.0) : 1.0;
        final conv = convertToDefaultCurrency(
          amount: amt,
          txCurrency: cur,
          txRate: mvTxRate,
          defaultCurrencyCode: defCode,
          currencyRates: curRates,
        );
        if (cashboxId != null) {
          hasCashboxMoves = true;
          cashboxShiftDelta += (dir == 'in' ? amt : -amt);
        }
        if (refKind == 'cashbox_transfer') {
          if (hasNonMainTransferLeg &&
              cid != null &&
              mainCashboxIds.contains(cid)) {
            continue;
          }
          if (dir == 'in') {
            transfersIn += conv;
          } else if (dir == 'out') {
            transfersOut += conv;
          }
        } else if (mvTxId == null) {
          if (dir == 'in') {
            manualIn += conv;
          } else if (dir == 'out') {
            manualOut += conv;
          }
        }
      }
    } catch (_) {}

    final net = sales - returns;
    // [SHF-C1] معادلة Z-Report الفعلية للنقدية المتوقعة داخل الوردية
    final expectedCash = (cashboxId != null && hasCashboxMoves)
        ? (shift.openingCash + cashboxShiftDelta)
        : (shift.openingCash +
            (cashSales + receiptsTotal + transfersIn + manualIn) -
            (cashReturns + expensesTotal + paymentsTotal + transfersOut + manualOut));

    return ShiftMetrics(
      salesTotal: sales,
      returnsTotal: returns,
      netSales: net,
      invoiceCount: invoices,
      cashSales: cashSales,
      electronicSales: electronicSales,
      creditSales: creditSales,
      cashReturns: cashReturns,
      creditReturns: creditReturns,
      expensesTotal: expensesTotal,
      receiptsTotal: receiptsTotal,
      paymentsTotal: paymentsTotal,
      transfersIn: transfersIn + manualIn,
      transfersOut: transfersOut + manualOut,
      expectedCash: expectedCash,
      byCurrency: byCurrency,
    );
  }

  /// مستندات لا تُحتسب كمبيعات أو مرتجعات مبيعات.
  static bool isNonSalesDoc(Tx tx) {
    if (tx.docKind == 'purchase' ||
        tx.docKind == 'purchase_payment' ||
        tx.docKind == 'purchase_return' ||
        tx.docKind == 'sale_payment') {
      return true;
    }
    return tx.description.trim().startsWith('دفعة مقدمة من فاتورة');
  }

  /// هل العملية مرتجع مبيعات؟
  static bool isReturnSaleTx(Tx tx) {
    if (tx.docKind == 'sale_return') return true;
    final desc = tx.description.trim();
    return desc.startsWith('مرتجع ') ||
        tx.category == 'مرتجع مبيعات' ||
        (tx.originalTxId ?? '').trim().isNotEmpty ||
        tx.notes.contains('[ORIG_TX:');
  }

  /// الضابط الموحّد لتمييز قيد المدين باعتباره فاتورة مبيعات آجلة (مشترك مع الحصاد اليومي).
  /// [SHF-H3] يقدّم doc_kind الصريح ووجود الأصناف لتجنّب خلط القيود اليدوية التي تذكر «بيع».
  static bool isCreditInvoiceLike(Tx tx, {bool hasItems = false}) {
    if (tx.docKind == 'sale' || hasItems) return true;
    if (tx.docKind.trim().isNotEmpty && tx.docKind.trim() != 'sale') {
      return false;
    }
    final desc = tx.description.trim();
    return desc.startsWith('فاتورة مبيعات') ||
        desc.startsWith('فاتورة بيع') ||
        desc.startsWith('فاتورة') ||
        tx.category == 'مبيعات';
  }

  /// هل العملية فاتورة بيع (نقدية أو آجلة مستوفية لضابط `isCreditInvoiceLike`)؟
  static bool isSaleTx(Tx tx, {bool hasItems = false}) {
    if (isNonSalesDoc(tx) || isReturnSaleTx(tx)) return false;
    if (tx.type == OpType.revenue) return true;
    return tx.type == OpType.debit &&
        tx.accountKind != AccountKind.supplier &&
        isCreditInvoiceLike(tx, hasItems: hasItems);
  }

  /// بناء نص إشعار نهاية الوردية للموظف/المدير.
  static (String title, String body) buildShiftEndCopy({
    required String userName,
    required double netSales,
    required int invoiceCount,
    required String currencySymbol,
    required int currencyDecimals,
    String handoverToName = '',
  }) {
    final amountStr = '${Fmt.money(netSales, currencyDecimals)} $currencySymbol';
    final who = userName.trim().isNotEmpty ? userName.trim() : 'الموظف';
    final title = 'ملخص نهاية وردية $who';
    final handoverNote = handoverToName.trim().isNotEmpty
        ? ' • التسليم إلى: ${handoverToName.trim()}'
        : '';
    final body = invoiceCount > 0
        ? 'أغلق $who ورديته بصافي مبيعات $amountStr عبر $invoiceCount عملية$handoverNote.'
        : 'أغلق $who ورديته دون مبيعات مسجلة$handoverNote.';
    return (title, body);
  }

  /// [SHF-H2] + [SHF-C1] + [SHF-C2] دالة داخلية موحّدة لتسوية الوردية وإغلاقها/تعليقها
  /// ومزامنة كافة حقول المطابقة (cashbox_id, opening_cash, closing_cash_expected,
  /// closing_cash_actual, cash_variance) من الصف الفعلي المحدّث في SQLite.
  static Future<(WorkShift saved, ShiftMetrics metrics, bool shouldNotify)>
      _closeShiftWithReconciliation(
    DatabaseExecutor db, {
    required WorkShift shift,
    required String newStatus,
    required DateTime now,
    required List<CurrencyDef> currencies,
    required String defaultCurrency,
    required String syncWorkspaceId,
    required String syncDeviceId,
    int? syncUserId,
    String notes = '',
    int? handoverToUserId,
    String handoverToUserName = '',
    int? cashboxId,
    double? openingCash,
    double? actualCash,
    bool notify = true,
    bool notifyEvenIfEmpty = false,
  }) async {
    final shiftId = shift.id!;
    final nowIso = now.toIso8601String();
    final effOpening = openingCash ?? shift.openingCash;
    final effectiveShift = openingCash != null
        ? shift.copyWith(openingCash: effOpening)
        : shift;
    final effCashboxId = cashboxId ?? shift.cashboxId;
    final metrics = await computeShiftMetrics(
      db,
      effectiveShift,
      until: now,
      currencies: currencies,
      defaultCurrency: defaultCurrency,
      cashboxId: effCashboxId,
    );
    final hasActivity = metrics.invoiceCount > 0 ||
        metrics.salesTotal > 0 ||
        metrics.returnsTotal > 0 ||
        metrics.expensesTotal > 0 ||
        metrics.receiptsTotal > 0 ||
        metrics.paymentsTotal > 0;
    final shouldNotify =
        notify && newStatus == 'closed' && (hasActivity || notifyEvenIfEmpty);
    final mergedNotes = notes.trim().isNotEmpty ? notes.trim() : shift.notes;
    final expectedCash = metrics.expectedCash;
    final effActualCash = actualCash ?? expectedCash;
    final variance = effActualCash - expectedCash;

    final patch = <String, Object?>{
      'status': newStatus,
      if (newStatus == 'closed') 'closed_at': nowIso,
      'sales_total': metrics.salesTotal,
      'returns_total': metrics.returnsTotal,
      'net_sales': metrics.netSales,
      'invoice_count': metrics.invoiceCount,
      if (handoverToUserId != null) 'handover_to_user_id': handoverToUserId,
      if (handoverToUserName.isNotEmpty)
        'handover_to_user_name': handoverToUserName,
      if (effCashboxId != null) 'cashbox_id': effCashboxId,
      'opening_cash': effOpening,
      'closing_cash_expected': expectedCash,
      'closing_cash_actual': effActualCash,
      'cash_variance': variance,
      'notes': mergedNotes,
      if (shouldNotify) 'notified_at': nowIso,
      'updated_at': nowIso,
    };
    await db.update(
      'work_shifts',
      patch,
      where: 'id = ?',
      whereArgs: [shiftId],
    );
    final updatedRows = await db.query(
      'work_shifts',
      where: 'id = ?',
      whereArgs: [shiftId],
      limit: 1,
    );
    final savedRow = updatedRows.isNotEmpty
        ? Map<String, Object?>.from(updatedRows.first)
        : (shift.toMap()
          ..addAll(patch)
          ..['id'] = shiftId);
    final savedShift = WorkShift.fromMap(savedRow);

    await _recordShiftSync(
      db,
      workspaceId: syncWorkspaceId,
      deviceId: syncDeviceId,
      shiftRow: savedRow,
      opType: OpKind.update,
      userId: syncUserId,
    );
    return (savedShift, metrics, shouldNotify);
  }

  /// تبديل المستخدم الحالي مع إدارة صريحة للوردية (`close` أو `park`) والتسوية النقدية.
  static Future<ShiftClosureResult> switchUserWithHandover(
    Repo repo, {
    required AppUser targetUser,
    required bool closePreviousShift,
    String notes = '',
    bool notifyEvenIfEmpty = false,
    int? cashboxId,
    double? openingCash,
    double? actualCash,
  }) async {
    final db = await repo.database;
    final wsId = repo.requireWorkspaceId;
    final devId = repo.deviceId ?? '';
    final previousUser = await repo.activeShiftOperatorUser();
    final now = DateTime.now();

    List<CurrencyDef> curs = kDefaultCurrencies;
    var defCode = 'YER';
    CurrencyDef defaultCur = kDefaultCurrencies.first;
    try {
      final fetched = await repo.currencies();
      final st = await repo.settings();
      defCode = (st['defaultCurrency'] ?? 'YER').trim();
      if (fetched.isNotEmpty) {
        curs = fetched;
        defaultCur = curs.firstWhere(
          (c) => c.code == defCode,
          orElse: () => curs.first,
        );
      }
    } catch (_) {}

    WorkShift? prevShift;
    if (previousUser != null) {
      prevShift = await getOpenShift(
        db,
        workspaceId: wsId,
        deviceId: devId,
        userId: previousUser.id,
      );
      prevShift ??= await ensureOpenShift(
        db,
        workspaceId: wsId,
        deviceId: devId,
        user: previousUser,
      );
    }

    WorkShift? savedPrevShift;
    String notifyTitle = '';
    String notifyBody = '';

    if (prevShift != null && prevShift.id != null) {
      final newStatus = closePreviousShift ? 'closed' : 'parked';
      final (saved, metrics, shouldNotify) =
          await _closeShiftWithReconciliation(
        db,
        shift: prevShift,
        newStatus: newStatus,
        now: now,
        currencies: curs,
        defaultCurrency: defCode,
        syncWorkspaceId: wsId,
        syncDeviceId: devId,
        syncUserId: previousUser?.id,
        notes: notes,
        handoverToUserId: targetUser.id,
        handoverToUserName: targetUser.name,
        cashboxId: cashboxId,
        openingCash: openingCash,
        actualCash: actualCash,
        notify: closePreviousShift,
        notifyEvenIfEmpty: notifyEvenIfEmpty,
      );
      savedPrevShift = saved;

      if (shouldNotify) {
        final cfg = await DailyHarvestService.loadConfig(repo);
        final (t, b) = buildShiftEndCopy(
          userName: prevShift.userName,
          netSales: metrics.netSales,
          invoiceCount: metrics.invoiceCount,
          currencySymbol: defaultCur.symbol,
          currencyDecimals: defaultCur.decimal,
          handoverToName: targetUser.name,
        );
        notifyTitle = t;
        notifyBody = b;
        if (cfg.shiftEnabled && (previousUser?.shiftNotify ?? true)) {
          try {
            await repo.notify(
              title: t,
              body: b,
              kind: 'shift_end',
              entityType: 'work_shift',
              entityId: '${prevShift.id}',
            );
            await Sfx.systemNotify(
              title: t,
              body: b,
              peaceful: true,
              entityType: 'work_shift',
              entityId: '${prevShift.id}',
            );
          } catch (_) {}
        }
      }
    }

    // الخروج من وضع الزيارة (إن كان مفعّلاً) قبل تثبيت المشغّل الجديد للوردية الرسمية
    repo.exitVisitMode();

    // تبديل المشغل الفعّال على هذا الجهاز فقط دون تجاوز صلاحيات الجهاز في وضع العضو
    await repo.setActiveOperatorUser(targetUser);

    final nextShift = await ensureOpenShift(
      db,
      workspaceId: wsId,
      deviceId: devId,
      user: targetUser,
      resumeParked: !closePreviousShift,
    );

    await repo.logActivity(
      closePreviousShift
          ? 'تسليم وإغلاق وردية ${previousUser?.name ?? ''} ← ${targetUser.name}'
          : 'تعليق وردية ${previousUser?.name ?? ''} والانتقال إلى ${targetUser.name}',
      'work_shift',
      '${nextShift.id ?? ''}',
    );

    return ShiftClosureResult(
      closedShift: savedPrevShift ?? nextShift,
      nextShift: nextShift,
      notificationTitle: notifyTitle,
      notificationBody: notifyBody,
    );
  }

  /// إغلاق الوردية الحالية صراحةً مع إصدار إشعار نهاية الوردية ثم فتح وردية جديدة لنفس المستخدم.
  static Future<ShiftClosureResult?> closeCurrentShiftAndNotify(
    Repo repo, {
    String notes = '',
    bool notifyEvenIfEmpty = false,
    int? cashboxId,
    double? openingCash,
    double? actualCash,
  }) async {
    if (repo.isVisitMode) {
      throw StateError(
        'لا يمكن إغلاق وردية المشغّل أثناء وضع الزيارة (معاينة للقراءة فقط).',
      );
    }
    final db = await repo.database;
    final wsId = repo.requireWorkspaceId;
    final devId = repo.deviceId ?? '';
    final me = await repo.activeShiftOperatorUser();
    if (me == null) return null;

    final open = await getOpenShift(
      db,
      workspaceId: wsId,
      deviceId: devId,
      userId: me.id,
    );
    if (open == null || open.id == null) return null;

    List<CurrencyDef> curs = kDefaultCurrencies;
    var defCode = 'YER';
    CurrencyDef defaultCur = kDefaultCurrencies.first;
    try {
      final fetched = await repo.currencies();
      final st = await repo.settings();
      defCode = (st['defaultCurrency'] ?? 'YER').trim();
      if (fetched.isNotEmpty) {
        curs = fetched;
        defaultCur = curs.firstWhere(
          (c) => c.code == defCode,
          orElse: () => curs.first,
        );
      }
    } catch (_) {}

    final now = DateTime.now();
    final (closedShift, metrics, shouldNotify) =
        await _closeShiftWithReconciliation(
      db,
      shift: open,
      newStatus: 'closed',
      now: now,
      currencies: curs,
      defaultCurrency: defCode,
      syncWorkspaceId: wsId,
      syncDeviceId: devId,
      syncUserId: me.id,
      notes: notes,
      cashboxId: cashboxId,
      openingCash: openingCash,
      actualCash: actualCash,
      notify: true,
      notifyEvenIfEmpty: notifyEvenIfEmpty,
    );

    var title = '';
    var body = '';
    if (shouldNotify) {
      final copy = buildShiftEndCopy(
        userName: me.name,
        netSales: metrics.netSales,
        invoiceCount: metrics.invoiceCount,
        currencySymbol: defaultCur.symbol,
        currencyDecimals: defaultCur.decimal,
      );
      title = copy.$1;
      body = copy.$2;

      final cfg = await DailyHarvestService.loadConfig(repo);
      if (cfg.shiftEnabled && me.shiftNotify) {
        try {
          await repo.notify(
            title: title,
            body: body,
            kind: 'shift_end',
            entityType: 'work_shift',
            entityId: '${open.id}',
          );
          await Sfx.systemNotify(
            title: title,
            body: body,
            peaceful: true,
            entityType: 'work_shift',
            entityId: '${open.id}',
          );
        } catch (_) {}
      }
    }

    final next = await ensureOpenShift(
      db,
      workspaceId: wsId,
      deviceId: devId,
      user: me,
      resumeParked: false,
    );

    await repo.logActivity(
      'إغلاق وردية ${me.name} (صافي: ${Fmt.money(metrics.netSales, defaultCur.decimal)})',
      'work_shift',
      '${open.id}',
    );

    return ShiftClosureResult(
      closedShift: closedShift,
      nextShift: next,
      notificationTitle: title,
      notificationBody: body,
    );
  }

  /// إغلاق وردية محددة بالمعرّف (بما في ذلك الورديات المعلّقة parked) واعتماد أرقامها
  /// مع إصدار إشعار الإغلاق عند وجود حركة مبيعات/مرتجعات (أو عند طلبه صراحة).
  static Future<WorkShift?> closeShiftById(
    Repo repo,
    int shiftId, {
    String notes = '',
    bool notify = true,
    bool notifyEvenIfEmpty = false,
    int? cashboxId,
    double? openingCash,
    double? actualCash,
  }) async {
    if (repo.isVisitMode) {
      throw StateError('لا يمكن إغلاق وردية أثناء وضع الزيارة.');
    }
    final db = await repo.database;
    final rows = await db.query(
      'work_shifts',
      where: 'id = ?',
      whereArgs: [shiftId],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    final shift = WorkShift.fromMap(rows.first);
    if (shift.status == 'closed') return shift;

    final me = await repo.activeShiftOperatorUser();
    final isOwner = await repo.isWorkspaceOwner();
    final canManage = isOwner ||
        me == null ||
        me.role == UserRole.admin ||
        me.role == UserRole.agent ||
        (shift.userId != null && shift.userId == me.id);
    if (!canManage) {
      throw StateError('ليس لديك صلاحية إغلاق وردية مستخدم آخر.');
    }

    List<CurrencyDef> curs = kDefaultCurrencies;
    var defCode = 'YER';
    CurrencyDef defaultCur = kDefaultCurrencies.first;
    try {
      final fetched = await repo.currencies();
      final st = await repo.settings();
      defCode = (st['defaultCurrency'] ?? 'YER').trim();
      if (fetched.isNotEmpty) {
        curs = fetched;
        defaultCur = curs.firstWhere(
          (c) => c.code == defCode,
          orElse: () => curs.first,
        );
      }
    } catch (_) {}

    final now = DateTime.now();
    final (closed, metrics, shouldNotify) = await _closeShiftWithReconciliation(
      db,
      shift: shift,
      newStatus: 'closed',
      now: now,
      currencies: curs,
      defaultCurrency: defCode,
      syncWorkspaceId: shift.workspaceId.isNotEmpty
          ? shift.workspaceId
          : repo.requireWorkspaceId,
      syncDeviceId: shift.deviceId.isNotEmpty
          ? shift.deviceId
          : (repo.deviceId ?? ''),
      syncUserId: me?.id ?? shift.userId,
      notes: notes,
      cashboxId: cashboxId,
      openingCash: openingCash,
      actualCash: actualCash,
      notify: notify,
      notifyEvenIfEmpty: notifyEvenIfEmpty,
    );
    if (shouldNotify) {
      try {
        final cfg = await DailyHarvestService.loadConfig(repo);
        final shiftUser = shift.userId != null
            ? await repo.userById(shift.userId!)
            : null;
        if (cfg.shiftEnabled && (shiftUser?.shiftNotify ?? true)) {
          final (title, body) = buildShiftEndCopy(
            userName: shift.userName,
            netSales: metrics.netSales,
            invoiceCount: metrics.invoiceCount,
            currencySymbol: defaultCur.symbol,
            currencyDecimals: defaultCur.decimal,
            handoverToName: shift.handoverToUserName,
          );
          await repo.notify(
            title: title,
            body: body,
            kind: 'shift_end',
            entityType: 'work_shift',
            entityId: '$shiftId',
          );
          await Sfx.systemNotify(
            title: title,
            body: body,
            peaceful: true,
            entityType: 'work_shift',
            entityId: '$shiftId',
          );
        }
      } catch (_) {}
    }
    await repo.logActivity(
      'إغلاق وردية ${shift.userName}',
      'work_shift',
      '$shiftId',
    );
    return closed;
  }

  /// فحص ميعاد انتهاء الدوام المجدول للمستخدم الحالي وإطلاق إشعار نهاية الدوام مرة واحدة.
  static Future<bool> checkScheduledShiftEnd(Repo repo) async {
    try {
      if (repo.isVisitMode) return false;
      final cfg = await DailyHarvestService.loadConfig(repo);
      if (!cfg.shiftEnabled) return false;
      final me = await repo.activeShiftOperatorUser();
      if (me == null || !me.shiftNotify) return false;

      final timeStr = me.shiftEndTime.trim().isNotEmpty
          ? me.shiftEndTime.trim()
          : cfg.formattedShiftDefaultTime;
      final (h, m) = DailyHarvestService.parseHourMinute(
        timeStr,
        fallbackHour: cfg.shiftDefaultHour,
        fallbackMinute: cfg.shiftDefaultMinute,
      );

      final db = await repo.database;
      final wsId = repo.requireWorkspaceId;
      final devId = repo.deviceId ?? '';
      final open = await ensureOpenShift(
        db,
        workspaceId: wsId,
        deviceId: devId,
        user: me,
      );
      if (open.id == null || open.notifiedAt.trim().isNotEmpty) return false;

      final now = DateTime.now();
      final openLocal =
          open.openedAt.isUtc ? open.openedAt.toLocal() : open.openedAt;
      final openDay = DateTime(openLocal.year, openLocal.month, openLocal.day);
      final todayDay = DateTime(now.year, now.month, now.day);
      final anchorDay = openDay.isBefore(todayDay) ? todayDay : openDay;
      var plannedDt =
          DateTime(anchorDay.year, anchorDay.month, anchorDay.day, h, m);
      if (!plannedDt.isAfter(openLocal) && !openDay.isBefore(todayDay)) {
        plannedDt = plannedDt.add(const Duration(days: 1));
      }
      if (now.isBefore(plannedDt)) return false;

      List<CurrencyDef> curs = kDefaultCurrencies;
      var defCode = 'YER';
      CurrencyDef defaultCur = kDefaultCurrencies.first;
      try {
        final fetched = await repo.currencies();
        final st = await repo.settings();
        defCode = (st['defaultCurrency'] ?? 'YER').trim();
        if (fetched.isNotEmpty) {
          curs = fetched;
          defaultCur = curs.firstWhere(
            (c) => c.code == defCode,
            orElse: () => curs.first,
          );
        }
      } catch (_) {}

      final metrics = await computeShiftMetrics(
        db,
        open,
        until: now,
        currencies: curs,
        defaultCurrency: defCode,
      );
      if (metrics.invoiceCount <= 0 &&
          metrics.salesTotal <= 0 &&
          metrics.returnsTotal <= 0) {
        return false;
      }

      final nowIso = now.toIso8601String();
      await db.update(
        'work_shifts',
        {
          'sales_total': metrics.salesTotal,
          'returns_total': metrics.returnsTotal,
          'net_sales': metrics.netSales,
          'invoice_count': metrics.invoiceCount,
          'notified_at': nowIso,
          'updated_at': nowIso,
        },
        where: 'id = ?',
        whereArgs: [open.id],
      );
      await _recordShiftSync(
        db,
        workspaceId: wsId,
        deviceId: devId,
        shiftRow: open
            .copyWith(
              salesTotal: metrics.salesTotal,
              returnsTotal: metrics.returnsTotal,
              netSales: metrics.netSales,
              invoiceCount: metrics.invoiceCount,
              notifiedAt: nowIso,
              updatedAt: now,
            )
            .toMap()
          ..['id'] = open.id,
        opType: OpKind.update,
        userId: me.id,
      );

      final amountStr =
          '${Fmt.money(metrics.netSales, defaultCur.decimal)} ${defaultCur.symbol}';
      final title = 'موعد انتهاء دوام ${me.name}';
      final body =
          'بلغت مبيعات وردية ${me.name} حتى الآن $amountStr عبر ${metrics.invoiceCount} عملية. يمكنك إغلاق الوردية أو تسليمها لموظف آخر.';

      await repo.notify(
        title: title,
        body: body,
        kind: 'shift_end',
        entityType: 'work_shift',
        entityId: '${open.id}',
      );
      await Sfx.systemNotify(
        title: title,
        body: body,
        peaceful: true,
        entityType: 'work_shift',
        entityId: '${open.id}',
      );
      return true;
    } catch (e) {
      debugPrint('ShiftService.checkScheduledShiftEnd error: $e');
      return false;
    }
  }

  /// سجل الورديات في المنشأة (أو لجهاز/مستخدم محدد).
  static Future<List<WorkShift>> listShifts(
    Repo repo, {
    String? deviceId,
    int? userId,
    int limit = 100,
  }) async {
    final db = await repo.database;
    final wsId = repo.requireWorkspaceId;
    final whereParts = <String>['workspace_id = ?'];
    final args = <Object?>[wsId];
    if (deviceId != null && deviceId.trim().isNotEmpty) {
      whereParts.add('device_id = ?');
      args.add(deviceId.trim());
    }
    if (userId != null) {
      whereParts.add('user_id = ?');
      args.add(userId);
    }
    final rows = await db.query(
      'work_shifts',
      where: whereParts.join(' AND '),
      whereArgs: args,
      orderBy: 'opened_at DESC, id DESC',
      limit: limit,
    );
    return rows.map(WorkShift.fromMap).toList();
  }
}
