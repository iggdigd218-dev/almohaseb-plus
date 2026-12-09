import 'package:flutter/foundation.dart';
import 'package:sqflite/sqflite.dart';

import '../core/accounting.dart';
import '../core/format.dart';
import '../core/models.dart';
import '../core/sfx.dart';
import 'daily_harvest_service.dart';
import 'repository.dart';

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

    // إغلاق أو تعليق أي وردية مفتوحة لمستخدم آخر تركها مفتوحة على نفس الجهاز خطأً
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
      if (other.userId == user.id) return other;
      final metrics = await computeShiftMetrics(db, other, until: now);
      await db.update(
        'work_shifts',
        {
          'status': 'parked',
          'sales_total': metrics.salesTotal,
          'returns_total': metrics.returnsTotal,
          'net_sales': metrics.netSales,
          'invoice_count': metrics.invoiceCount,
          'updated_at': nowIso,
        },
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
        await db.update(
          'work_shifts',
          {
            'status': 'open',
            'user_name': user.name,
            'planned_end_at': user.shiftEndTime,
            'updated_at': nowIso,
          },
          where: 'id = ?',
          whereArgs: [parked.id],
        );
        return parked.copyWith(
          status: 'open',
          userName: user.name,
          plannedEndAt: user.shiftEndTime,
          updatedAt: now,
        );
      }
    }

    final newId = DateTime.now().microsecondsSinceEpoch % 2000000000 + 1;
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
    final map = shift.toMap();
    final inserted = await db.insert(
      'work_shifts',
      map,
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    return shift.copyWith(id: inserted > 0 ? inserted : newId);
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

  /// حساب إحصائيات المبيعات والمرتجعات بدقة لوردية محددة دون خلط الموظفين.
  static Future<ShiftMetrics> computeShiftMetrics(
    DatabaseExecutor db,
    WorkShift shift, {
    DateTime? until,
  }) async {
    final rows = await db.query(
      'transactions',
      where:
          "(deleted_at IS NULL OR deleted_at = '') AND status != 'cancelled'",
    );
    final endBound = until ?? shift.closedAt ?? DateTime.now();

    double sales = 0.0;
    double returns = 0.0;
    int invoices = 0;

    for (final r in rows) {
      final tx = Tx.fromMap(r);
      if (tx.docKind == 'purchase' || tx.docKind == 'purchase_payment') {
        continue;
      }
      final desc = tx.description.trim();
      if (desc.startsWith('دفعة مقدمة من فاتورة')) continue;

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

      final isRet = desc.startsWith('مرتجع ') ||
          tx.category == 'مرتجع مبيعات' ||
          tx.notes.contains('[ORIG_TX:');
      final isSale = !isRet &&
          (tx.type == OpType.revenue ||
              (tx.type == OpType.debit &&
                  tx.accountKind != AccountKind.supplier));
      if (isSale) {
        sales += tx.amount;
        invoices++;
      } else if (isRet) {
        returns += tx.amount;
      }
    }

    final net = (sales - returns).clamp(0.0, double.infinity);
    return ShiftMetrics(
      salesTotal: sales,
      returnsTotal: returns,
      netSales: net,
      invoiceCount: invoices,
    );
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
  }) async {
    final db = await repo.database;
    final wsId = repo.requireWorkspaceId;
    final devId = repo.deviceId ?? '';
    final previousUser = await repo.activeShiftOperatorUser();
    final now = DateTime.now();
    final nowIso = now.toIso8601String();

    CurrencyDef defaultCur = kDefaultCurrencies.first;
    try {
      final curs = await repo.currencies();
      final st = await repo.settings();
      final defCode = (st['defaultCurrency'] ?? 'YER').trim();
      if (curs.isNotEmpty) {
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
      final metrics = await computeShiftMetrics(db, prevShift, until: now);
      final newStatus = closePreviousShift ? 'closed' : 'parked';
      final mergedNotes = notes.trim().isNotEmpty
          ? notes.trim()
          : prevShift.notes;
      await db.update(
        'work_shifts',
        {
          'status': newStatus,
          if (closePreviousShift) 'closed_at': nowIso,
          'sales_total': metrics.salesTotal,
          'returns_total': metrics.returnsTotal,
          'net_sales': metrics.netSales,
          'invoice_count': metrics.invoiceCount,
          'handover_to_user_id': targetUser.id,
          'handover_to_user_name': targetUser.name,
          'notes': mergedNotes,
          if (closePreviousShift) 'notified_at': nowIso,
          'updated_at': nowIso,
        },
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
        notifiedAt: closePreviousShift ? nowIso : prevShift.notifiedAt,
        updatedAt: now,
      );

      if (closePreviousShift) {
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
      resumeParked: true,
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
  }) async {
    if (repo.isVisitMode) {
      throw StateError(
        'لا يمكن إغلاق وردية المشغّل أثناء وضع الزيارة (معاينة للقراءة فقط).',
      );
    }
    final db = await repo.database;
    final wsId = repo.requireWorkspaceId;
    final devId = repo.deviceId ?? '';
    final me = await repo.currentUser();
    if (me == null) return null;

    final open = await getOpenShift(
      db,
      workspaceId: wsId,
      deviceId: devId,
      userId: me.id,
    );
    if (open == null || open.id == null) return null;

    final now = DateTime.now();
    final nowIso = now.toIso8601String();
    final metrics = await computeShiftMetrics(db, open, until: now);

    CurrencyDef defaultCur = kDefaultCurrencies.first;
    try {
      final curs = await repo.currencies();
      final st = await repo.settings();
      final defCode = (st['defaultCurrency'] ?? 'YER').trim();
      if (curs.isNotEmpty) {
        defaultCur = curs.firstWhere(
          (c) => c.code == defCode,
          orElse: () => curs.first,
        );
      }
    } catch (_) {}

    await db.update(
      'work_shifts',
      {
        'status': 'closed',
        'closed_at': nowIso,
        'sales_total': metrics.salesTotal,
        'returns_total': metrics.returnsTotal,
        'net_sales': metrics.netSales,
        'invoice_count': metrics.invoiceCount,
        'notes': notes.trim().isNotEmpty ? notes.trim() : open.notes,
        'notified_at': nowIso,
        'updated_at': nowIso,
      },
      where: 'id = ?',
      whereArgs: [open.id],
    );

    final (title, body) = buildShiftEndCopy(
      userName: me.name,
      netSales: metrics.netSales,
      invoiceCount: metrics.invoiceCount,
      currencySymbol: defaultCur.symbol,
      currencyDecimals: defaultCur.decimal,
    );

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
      closedShift: open.copyWith(
        status: 'closed',
        closedAt: now,
        salesTotal: metrics.salesTotal,
        returnsTotal: metrics.returnsTotal,
        netSales: metrics.netSales,
        invoiceCount: metrics.invoiceCount,
        notifiedAt: nowIso,
        updatedAt: now,
      ),
      nextShift: next,
      notificationTitle: title,
      notificationBody: body,
    );
  }

  /// فحص ميعاد انتهاء الدوام المجدول للمستخدم الحالي وإطلاق إشعار نهاية الدوام مرة واحدة.
  static Future<bool> checkScheduledShiftEnd(Repo repo) async {
    try {
      if (repo.isVisitMode) return false;
      final cfg = await DailyHarvestService.loadConfig(repo);
      if (!cfg.shiftEnabled) return false;
      final me = await repo.currentUser();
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

      final metrics = await computeShiftMetrics(db, open, until: now);
      if (metrics.invoiceCount <= 0 && metrics.netSales <= 0) {
        return false;
      }

      CurrencyDef defaultCur = kDefaultCurrencies.first;
      try {
        final curs = await repo.currencies();
        final st = await repo.settings();
        final defCode = (st['defaultCurrency'] ?? 'YER').trim();
        if (curs.isNotEmpty) {
          defaultCur = curs.firstWhere(
            (c) => c.code == defCode,
            orElse: () => curs.first,
          );
        }
      } catch (_) {}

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
