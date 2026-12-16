import 'package:flutter/foundation.dart';
import 'package:sqflite/sqflite.dart';

import '../core/accounting.dart';
import '../core/format.dart';
import '../core/ids.dart';
import '../core/models.dart';
import '../core/sfx.dart';
import 'daily_harvest_service.dart';
import 'repository.dart';
import 'sync/operation.dart';
import 'sync/recorder.dart';

/// إحصائيات حية لوردية عمل واحدة.
class ShiftMetrics {
  final double salesTotal;
  final double returnsTotal;
  final double netSales;
  final int invoiceCount;

  const ShiftMetrics({
    this.salesTotal = 0,
    this.returnsTotal = 0,
    this.netSales = 0,
    this.invoiceCount = 0,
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
    } catch (_) {}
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

  static double convertToDefaultCurrency({
    required double amount,
    required String txCurrency,
    required double txRate,
    required String defaultCurrencyCode,
    required Map<String, double> currencyRates,
  }) {
    final txCode = txCurrency.trim().toUpperCase();
    final defCode = defaultCurrencyCode.trim().toUpperCase();
    if (txCode.isEmpty || txCode == defCode) return amount;
    final rawRate = (txRate.isFinite && txRate > 0 && txRate != 1.0)
        ? txRate
        : (currencyRates[txCode] ?? 1.0);
    final effectiveRate = (rawRate.isFinite && rawRate > 0) ? rawRate : 1.0;
    final defRate = currencyRates[defCode] ?? 1.0;
    if (defRate.isFinite && defRate > 0 && defRate != 1.0) {
      return (amount * effectiveRate) / defRate;
    }
    return amount * effectiveRate;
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

  /// ضمان وجود وردية مفتوحة (`open`) للمستخدم الحالي وإرجاعها (تُستأنف المعلّقة إن وُجدت).
  static Future<WorkShift> ensureOpenShift(
    DatabaseExecutor db, {
    required String workspaceId,
    required String deviceId,
    required AppUser user,
    bool resumeParked = true,
  }) async {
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
    final now = DateTime.now();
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
    }

    if (resumeParked && user.id != null) {
      final parked = await getParkedShiftForUser(
        db,
        workspaceId: workspaceId,
        deviceId: deviceId,
        userId: user.id!,
      );
      if (parked != null && parked.id != null) {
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
        return parked.copyWith(
          status: 'open',
          userName: user.name,
          plannedEndAt: user.shiftEndTime,
          notifiedAt: nextNotifiedAt,
          updatedAt: now,
        );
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
    return shift.copyWith(id: effectiveId);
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

  /// حساب إحصائيات المبيعات والمرتجعات بدقة لوردية محددة مع تحويل العملات للعملة الافتراضية.
  static Future<ShiftMetrics> computeShiftMetrics(
    DatabaseExecutor db,
    WorkShift shift, {
    DateTime? until,
    List<CurrencyDef>? currencies,
    String? defaultCurrency,
  }) async {
    final String whereClause;
    final List<Object?> whereArgs;
    if (shift.id != null && shift.userId != null) {
      whereClause =
          "(deleted_at IS NULL OR deleted_at = '') AND status != 'cancelled' AND (shift_id = ? OR (shift_id IS NULL AND created_by_user_id = ?))";
      whereArgs = [shift.id, shift.userId];
    } else if (shift.id != null) {
      whereClause =
          "(deleted_at IS NULL OR deleted_at = '') AND status != 'cancelled' AND (shift_id = ? OR shift_id IS NULL)";
      whereArgs = [shift.id];
    } else {
      whereClause =
          "(deleted_at IS NULL OR deleted_at = '') AND status != 'cancelled'";
      whereArgs = const [];
    }

    final rows = await db.query(
      'transactions',
      where: whereClause,
      whereArgs: whereArgs.isEmpty ? null : whereArgs,
    );
    if (rows.isEmpty) {
      return const ShiftMetrics();
    }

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

    double sales = 0.0;
    double returns = 0.0;
    int invoices = 0;

    for (final r in rows) {
      final tx = Tx.fromMap(r);
      if (isNonSalesDoc(tx)) continue;

      bool belongs = false;
      if (shift.id != null && tx.shiftId != null) {
        belongs = tx.shiftId == shift.id;
      } else if (tx.shiftId == null &&
          shift.userId != null &&
          tx.createdByUserId == shift.userId) {
        final localDt = tx.date.isUtc ? tx.date.toLocal() : tx.date;
        final openLocal =
            shift.openedAt.isUtc ? shift.openedAt.toLocal() : shift.openedAt;
        final endLocal = endBound.isUtc ? endBound.toLocal() : endBound;
        belongs = !localDt.isBefore(openLocal) && !localDt.isAfter(endLocal);
      }
      if (!belongs) continue;

      final isRet = isReturnSaleTx(tx);
      final hasItems = tx.id != null && txIdsWithItems.contains(tx.id!);
      final isSale = isSaleTx(tx, hasItems: hasItems);
      if (!isSale && !isRet) continue;

      final converted = convertToDefaultCurrency(
        amount: tx.amount,
        txCurrency: tx.currency,
        txRate: tx.rate,
        defaultCurrencyCode: defCode,
        currencyRates: curRates,
      );
      if (isSale) {
        sales += converted;
        invoices++;
      } else if (isRet) {
        returns += converted;
      }
    }

    final net = sales - returns;
    return ShiftMetrics(
      salesTotal: sales,
      returnsTotal: returns,
      netSales: net,
      invoiceCount: invoices,
    );
  }

  /// مستندات لا تُحتسب كمبيعات أو مرتجعات مبيعات.
  static bool isNonSalesDoc(Tx tx) {
    if (tx.docKind == 'purchase' ||
        tx.docKind == 'purchase_payment' ||
        tx.docKind == 'sale_payment') {
      return true;
    }
    return tx.description.trim().startsWith('دفعة مقدمة من فاتورة');
  }

  /// هل العملية مرتجع مبيعات؟
  static bool isReturnSaleTx(Tx tx) {
    final desc = tx.description.trim();
    return desc.startsWith('مرتجع ') ||
        tx.category == 'مرتجع مبيعات' ||
        (tx.originalTxId ?? '').trim().isNotEmpty ||
        tx.notes.contains('[ORIG_TX:');
  }

  /// الضابط الموحّد لتمييز قيد المدين باعتباره فاتورة مبيعات آجلة (مشترك مع الحصاد اليومي).
  static bool isCreditInvoiceLike(Tx tx, {bool hasItems = false}) {
    if (tx.docKind == 'sale' || hasItems) return true;
    final desc = tx.description.trim();
    return desc.startsWith('فاتورة') ||
        desc.contains('بيع') ||
        desc.contains('مبيعات') ||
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

  /// تبديل المستخدم الحالي مع إدارة صريحة للوردية (`close` أو `park`).
  static Future<ShiftClosureResult> switchUserWithHandover(
    Repo repo, {
    required AppUser targetUser,
    required bool closePreviousShift,
    String notes = '',
    bool notifyEvenIfEmpty = false,
  }) async {
    final db = await repo.database;
    final wsId = repo.requireWorkspaceId;
    final devId = repo.deviceId ?? '';
    final previousUser = await repo.activeShiftOperatorUser();
    final now = DateTime.now();
    final nowIso = now.toIso8601String();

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
      final metrics = await computeShiftMetrics(
        db,
        prevShift,
        until: now,
        currencies: curs,
        defaultCurrency: defCode,
      );
      final hasActivity = metrics.invoiceCount > 0 ||
          metrics.salesTotal > 0 ||
          metrics.returnsTotal > 0;
      final shouldNotify =
          closePreviousShift && (hasActivity || notifyEvenIfEmpty);
      final newStatus = closePreviousShift ? 'closed' : 'parked';
      final mergedNotes = notes.trim().isNotEmpty
          ? notes.trim()
          : prevShift.notes;
      final patch = <String, Object?>{
        'status': newStatus,
        if (closePreviousShift) 'closed_at': nowIso,
        'sales_total': metrics.salesTotal,
        'returns_total': metrics.returnsTotal,
        'net_sales': metrics.netSales,
        'invoice_count': metrics.invoiceCount,
        'handover_to_user_id': targetUser.id,
        'handover_to_user_name': targetUser.name,
        'notes': mergedNotes,
        if (shouldNotify) 'notified_at': nowIso,
        'updated_at': nowIso,
      };
      await db.update(
        'work_shifts',
        patch,
        where: 'id = ?',
        whereArgs: [prevShift.id],
      );
      savedPrevShift = prevShift.copyWith(
        status: newStatus,
        closedAt: closePreviousShift ? now : null,
        salesTotal: metrics.salesTotal,
        returnsTotal: metrics.returnsTotal,
        netSales: metrics.netSales,
        invoiceCount: metrics.invoiceCount,
        handoverToUserId: targetUser.id,
        handoverToUserName: targetUser.name,
        notes: mergedNotes,
        notifiedAt: shouldNotify ? nowIso : prevShift.notifiedAt,
        updatedAt: now,
      );
      await _recordShiftSync(
        db,
        workspaceId: wsId,
        deviceId: devId,
        shiftRow: savedPrevShift.toMap()..['id'] = prevShift.id,
        opType: OpKind.update,
        userId: previousUser?.id,
      );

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
    final nowIso = now.toIso8601String();
    final metrics = await computeShiftMetrics(
      db,
      open,
      until: now,
      currencies: curs,
      defaultCurrency: defCode,
    );
    final hasActivity = metrics.invoiceCount > 0 ||
        metrics.salesTotal > 0 ||
        metrics.returnsTotal > 0;
    final shouldNotify = hasActivity || notifyEvenIfEmpty;

    final mergedNotes = notes.trim().isNotEmpty ? notes.trim() : open.notes;
    double expectedCash = metrics.netSales;
    if (cashboxId != null) {
      try {
        final cbList = await repo.cashboxes(respectScope: false);
        final matched = cbList.where((c) => c.id == cashboxId).firstOrNull;
        if (matched != null) expectedCash = matched.currentBalance;
      } catch (_) {}
    }
    final effActualCash = actualCash ?? expectedCash;
    final variance = effActualCash - expectedCash;
    final patch = <String, Object?>{
      'status': 'closed',
      'closed_at': nowIso,
      'sales_total': metrics.salesTotal,
      'returns_total': metrics.returnsTotal,
      'net_sales': metrics.netSales,
      'invoice_count': metrics.invoiceCount,
      if (cashboxId != null) 'cashbox_id': cashboxId,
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
      whereArgs: [open.id],
    );
    final closedShift = open.copyWith(
      status: 'closed',
      closedAt: now,
      salesTotal: metrics.salesTotal,
      returnsTotal: metrics.returnsTotal,
      netSales: metrics.netSales,
      invoiceCount: metrics.invoiceCount,
      notes: mergedNotes,
      notifiedAt: shouldNotify ? nowIso : open.notifiedAt,
      updatedAt: now,
    );
    await _recordShiftSync(
      db,
      workspaceId: wsId,
      deviceId: devId,
      shiftRow: closedShift.toMap()..['id'] = open.id,
      opType: OpKind.update,
      userId: me.id,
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
    final nowIso = now.toIso8601String();
    final metrics = await computeShiftMetrics(
      db,
      shift,
      until: now,
      currencies: curs,
      defaultCurrency: defCode,
    );
    final hasActivity = metrics.invoiceCount > 0 ||
        metrics.salesTotal > 0 ||
        metrics.returnsTotal > 0;
    final shouldNotify = notify && (hasActivity || notifyEvenIfEmpty);
    final mergedNotes = notes.trim().isNotEmpty ? notes.trim() : shift.notes;
    double expectedCash = metrics.netSales;
    if (cashboxId != null) {
      try {
        final cbList = await repo.cashboxes(respectScope: false);
        final matched = cbList.where((c) => c.id == cashboxId).firstOrNull;
        if (matched != null) expectedCash = matched.currentBalance;
      } catch (_) {}
    }
    final effActualCash = actualCash ?? expectedCash;
    final variance = effActualCash - expectedCash;
    final patch = <String, Object?>{
      'status': 'closed',
      'closed_at': nowIso,
      'sales_total': metrics.salesTotal,
      'returns_total': metrics.returnsTotal,
      'net_sales': metrics.netSales,
      'invoice_count': metrics.invoiceCount,
      if (cashboxId != null) 'cashbox_id': cashboxId,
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
    final closed = shift.copyWith(
      status: 'closed',
      closedAt: now,
      salesTotal: metrics.salesTotal,
      returnsTotal: metrics.returnsTotal,
      netSales: metrics.netSales,
      invoiceCount: metrics.invoiceCount,
      notes: mergedNotes,
      notifiedAt: shouldNotify ? nowIso : shift.notifiedAt,
      updatedAt: now,
    );
    await _recordShiftSync(
      db,
      workspaceId: shift.workspaceId.isNotEmpty
          ? shift.workspaceId
          : repo.requireWorkspaceId,
      deviceId: shift.deviceId.isNotEmpty
          ? shift.deviceId
          : (repo.deviceId ?? ''),
      shiftRow: closed.toMap()..['id'] = shiftId,
      opType: OpKind.update,
      userId: me?.id ?? shift.userId,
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
      var plannedDt =
          DateTime(openLocal.year, openLocal.month, openLocal.day, h, m);
      if (!plannedDt.isAfter(openLocal)) {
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
