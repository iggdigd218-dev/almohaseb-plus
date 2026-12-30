import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/accounting.dart';
import '../core/format.dart';
import '../core/models.dart';
import '../core/sfx.dart';
import '../core/theme.dart';
import 'repository.dart';
import 'shift_service.dart';

/// مستوى الحصاد اليومي لتحديد النبرة التشجيعية المتفائلة.
enum DailyHarvestLevel {
  high,
  good,
  calm,
}

/// إعدادات إشعارات المبيعات اليومية والورديات.
class DailyNotifyConfig {
  final bool dailyEnabled;
  final int hour;
  final int minute;
  final bool shiftEnabled;
  final int shiftDefaultHour;
  final int shiftDefaultMinute;

  const DailyNotifyConfig({
    this.dailyEnabled = true,
    this.hour = 0,
    this.minute = 0,
    this.shiftEnabled = false,
    this.shiftDefaultHour = 23,
    this.shiftDefaultMinute = 0,
  });

  String get formattedDailyTime =>
      '${hour.toString().padLeft(2, '0')}:${minute.toString().padLeft(2, '0')}';

  String get formattedShiftDefaultTime =>
      '${shiftDefaultHour.toString().padLeft(2, '0')}:${shiftDefaultMinute.toString().padLeft(2, '0')}';

  String get arabicDailyTimeLabel =>
      DailyHarvestService.formatArabicClock(hour, minute);

  String get arabicShiftTimeLabel =>
      DailyHarvestService.formatArabicClock(shiftDefaultHour, shiftDefaultMinute);
}

/// الفترات الدورية لملخص الحصاد الخاص بالمدير.
enum HarvestPeriod {
  weekly,
  monthly,
  yearly,
}

/// تفصيل مبيعات موظف واحد ضمن ملخص الحصاد اليومي أو الدوري.
class DailyHarvestEmployeeBreakdown {
  final String name;
  final double netSales;
  final int invoiceCount;
  final int returnCount;
  final List<Tx> transactions;

  const DailyHarvestEmployeeBreakdown({
    required this.name,
    required this.netSales,
    required this.invoiceCount,
    this.returnCount = 0,
    this.transactions = const <Tx>[],
  });
}

/// نتيجة تقييم ملخص الحصاد الدوري (أسبوعي / شهري / سنوي) — خاص بالمدير فقط.
class PeriodicHarvestSummary {
  final HarvestPeriod period;
  final String periodKey;
  final String periodLabel;
  final double totalSales;
  final double previousPeriodSales;
  final int invoiceCount;
  final String currencySymbol;
  final int currencyDecimals;
  final String title;
  final String message;
  final List<DailyHarvestEmployeeBreakdown> employeeBreakdown;

  const PeriodicHarvestSummary({
    required this.period,
    required this.periodKey,
    required this.periodLabel,
    required this.totalSales,
    required this.previousPeriodSales,
    required this.invoiceCount,
    required this.currencySymbol,
    required this.currencyDecimals,
    required this.title,
    required this.message,
    this.employeeBreakdown = const [],
  });

  bool get shouldShow => totalSales > 0 && invoiceCount > 0;

  DailyHarvestSummary asDailyView() => DailyHarvestSummary(
        dateKey: periodLabel,
        isManager: true,
        itemsCount: 0,
        totalSales: totalSales,
        previousDaySales: previousPeriodSales,
        invoiceCount: invoiceCount,
        currencySymbol: currencySymbol,
        currencyDecimals: currencyDecimals,
        level: previousPeriodSales > 0 && totalSales < previousPeriodSales * 0.5
            ? DailyHarvestLevel.calm
            : (totalSales >= previousPeriodSales
                ? DailyHarvestLevel.high
                : DailyHarvestLevel.good),
        title: title,
        message: message,
        employeeBreakdown: employeeBreakdown,
      );
}

/// نتيجة تقييم ملخص المبيعات اليومية (الحصاد اليومي الذكي).
class DailyHarvestSummary {
  final String dateKey;
  final bool isManager;
  final int itemsCount;
  final double totalSales;
  final double previousDaySales;
  final int invoiceCount;
  final String currencySymbol;
  final int currencyDecimals;
  final DailyHarvestLevel level;
  final String title;
  final String message;
  final List<DailyHarvestEmployeeBreakdown> employeeBreakdown;

  const DailyHarvestSummary({
    required this.dateKey,
    required this.isManager,
    required this.itemsCount,
    required this.totalSales,
    required this.previousDaySales,
    required this.invoiceCount,
    required this.currencySymbol,
    required this.currencyDecimals,
    required this.level,
    required this.title,
    required this.message,
    this.employeeBreakdown = const [],
  });

  /// شرط الظهور الصارم: لا يظهر الإشعار إطلاقاً إذا كانت مبيعات اليوم تساوي
  /// صفراً (`totalSales <= 0`) أو لم تُسجَّل فواتير.
  bool get shouldShow => totalSales > 0 && invoiceCount > 0;
}

/// خدمة إشعار ملخص المبيعات اليومية (داخلي + خارجي + جدولة منتصف الليل المحلية).
class DailyHarvestService {
  DailyHarvestService._();

  static const String kLastShownPrefsKey = 'daily_sales_summary.last_shown_date';
  static const String kDailyEnabledKey = 'daily_notify.enabled';
  static const String kDailyTimeKey = 'daily_notify.time';
  static const String kShiftEnabledKey = 'shift_notify.enabled';
  static const String kShiftDefaultEndKey = 'shift_notify.default_end';

  /// الوقت الافتراضي الرسمي لإشعار نهاية اليوم: 12:00 منتصف الليل بالتوقيت المحلي.
  static const String kDefaultDailyTime = '00:00';
  static const String kDefaultShiftEndTime = '23:00';

  static String formatDateKey(DateTime dt) {
    final local = dt.isUtc ? dt.toLocal() : dt;
    return '${local.year.toString().padLeft(4, '0')}-'
        '${local.month.toString().padLeft(2, '0')}-'
        '${local.day.toString().padLeft(2, '0')}';
  }

  /// تحليل نص وقت `HH:mm` بأمان مع التراجع للوقت الافتراضي عند أي صيغة ناقصة.
  static (int, int) parseHourMinute(
    String? raw, {
    int fallbackHour = 0,
    int fallbackMinute = 0,
  }) {
    final s = (raw ?? '').trim();
    if (s.isEmpty) return (fallbackHour, fallbackMinute);
    final parts = s.split(':');
    if (parts.length < 2) return (fallbackHour, fallbackMinute);
    final h = int.tryParse(parts[0].trim());
    final m = int.tryParse(parts[1].trim());
    if (h == null || m == null || h < 0 || h > 23 || m < 0 || m > 59) {
      return (fallbackHour, fallbackMinute);
    }
    return (h, m);
  }

  static String formatArabicClock(int hour, int minute) {
    final period = hour < 12 ? 'صباحاً' : 'مساءً';
    final h12 = hour % 12 == 0 ? 12 : hour % 12;
    final mm = minute.toString().padLeft(2, '0');
    if (hour == 0 && minute == 0) {
      return '12:00 منتصف الليل';
    }
    return '$h12:$mm $period';
  }

  static Future<DailyNotifyConfig> loadConfig(Repo repo) async {
    try {
      final st = await repo.settings();
      final dailyEnabled = (st[kDailyEnabledKey] ?? '1').trim() != '0';
      final (h, m) = parseHourMinute(
        st[kDailyTimeKey] ?? kDefaultDailyTime,
        fallbackHour: 0,
        fallbackMinute: 0,
      );
      final shiftEnabled = (st[kShiftEnabledKey] ?? '0').trim() == '1';
      final (sh, sm) = parseHourMinute(
        st[kShiftDefaultEndKey] ?? kDefaultShiftEndTime,
        fallbackHour: 23,
        fallbackMinute: 0,
      );
      return DailyNotifyConfig(
        dailyEnabled: dailyEnabled,
        hour: h,
        minute: m,
        shiftEnabled: shiftEnabled,
        shiftDefaultHour: sh,
        shiftDefaultMinute: sm,
      );
    } catch (_) {
      return const DailyNotifyConfig();
    }
  }

  static Future<void> saveConfig(
    Repo repo, {
    bool? dailyEnabled,
    String? dailyTime,
    bool? shiftEnabled,
    String? shiftDefaultEnd,
  }) async {
    if (dailyEnabled != null) {
      await repo.setSetting(kDailyEnabledKey, dailyEnabled ? '1' : '0');
    }
    if (dailyTime != null) {
      final (h, m) = parseHourMinute(dailyTime, fallbackHour: 0, fallbackMinute: 0);
      final normalized =
          '${h.toString().padLeft(2, '0')}:${m.toString().padLeft(2, '0')}';
      await repo.setSetting(kDailyTimeKey, normalized);
    }
    if (shiftEnabled != null) {
      await repo.setSetting(kShiftEnabledKey, shiftEnabled ? '1' : '0');
    }
    if (shiftDefaultEnd != null) {
      final (h, m) = parseHourMinute(
        shiftDefaultEnd,
        fallbackHour: 23,
        fallbackMinute: 0,
      );
      final normalized =
          '${h.toString().padLeft(2, '0')}:${m.toString().padLeft(2, '0')}';
      await repo.setSetting(kShiftDefaultEndKey, normalized);
    }
  }

  /// يحسب موعد الإطلاق المحلي القادم لإشعار نهاية اليوم انطلاقاً من [now].
  static DateTime computeNextTrigger(
    DateTime now, {
    required int hour,
    required int minute,
  }) {
    final local = now.isUtc ? now.toLocal() : now;
    final candidate = DateTime(
      local.year,
      local.month,
      local.day,
      hour.clamp(0, 23),
      minute.clamp(0, 59),
    );
    return candidate.isAfter(local)
        ? candidate
        : candidate.add(const Duration(days: 1));
  }

  /// يحدد اليوم التجاري الواجب تلخيصه عند وقت محلي [now] ووقت تنبيه [hour]:[minute].
  ///
  /// - للأوقات الليلية المبكرة (`00:00` .. `03:59` مثل منتصف الليل `00:00`):
  ///   دخول ساعة التنبيه اليوم يعني إغلاق **الأمس (`D - 1`)**، فلا يُطلق مبكراً في 6 مساءً.
  /// - للأوقات النهارية/المسائية (`04:00` .. `23:59`):
  ///   بعد بلوغ `hour:minute` اليوم يُقيّم **اليوم (`D`)**؛ وقبل بلوغها يُعاد `null`
  ///   (أو الأمس كتعويض مرة واحدة فقط إن سمح [allowPreviousDayCatchUp]).
  static DateTime? resolveTargetBusinessDay(
    DateTime now, {
    required int hour,
    required int minute,
    bool force = false,
    bool allowPreviousDayCatchUp = false,
  }) {
    final local = now.isUtc ? now.toLocal() : now;
    final today = DateTime(local.year, local.month, local.day);
    if (force) return today;

    final h = hour.clamp(0, 23);
    final m = minute.clamp(0, 59);
    final todayTrigger = DateTime(local.year, local.month, local.day, h, m);

    if (h < 4) {
      if (!local.isBefore(todayTrigger)) {
        return today.subtract(const Duration(days: 1));
      }
      if (allowPreviousDayCatchUp) {
        return today.subtract(const Duration(days: 2));
      }
      return null;
    }

    if (!local.isBefore(todayTrigger)) {
      return today;
    }
    if (allowPreviousDayCatchUp) {
      return today.subtract(const Duration(days: 1));
    }
    return null;
  }

  /// تنسيق نسبة التغير المئوية مقارنة بالفترة السابقة (مثل `+12.5%` أو `-8%` أو `0%`).
  static String formatChangePercent(double current, double previous) {
    if (previous <= 0 || !previous.isFinite || !current.isFinite) return '';
    final pct = ((current - previous) / previous) * 100.0;
    final rounded = (pct - pct.round()).abs() < 0.05
        ? pct.round().toString()
        : pct.toStringAsFixed(1);
    if (pct > 0) return '+$rounded%';
    if (pct < 0) return '$rounded%';
    return '0%';
  }

  /// بناء النص التشجيعي المتفائل حسب مستوى المبيعات مقارنة باليوم السابق،
  /// مع نسبة التغيّر `%` وتدوير عبارات مختلفة للمدير مقابل العضو.
  static (DailyHarvestLevel, String, String) buildEncouragingCopy({
    required double totalSales,
    required double previousDaySales,
    required int invoiceCount,
    required String formattedAmount,
    required bool isManager,
    int daySeed = 0,
  }) {
    final DailyHarvestLevel level;
    if ((previousDaySales > 0 && totalSales > previousDaySales) ||
        (previousDaySales <= 0 && (totalSales >= 50000 || invoiceCount >= 8))) {
      level = DailyHarvestLevel.high;
    } else if ((previousDaySales > 0 && totalSales >= previousDaySales * 0.5) ||
        (previousDaySales <= 0 && (totalSales >= 10000 || invoiceCount >= 3))) {
      level = DailyHarvestLevel.good;
    } else {
      level = DailyHarvestLevel.calm;
    }

    final pctText = formatChangePercent(totalSales, previousDaySales);
    final deltaPhrase = pctText.isEmpty
        ? ''
        : (totalSales > previousDaySales
            ? ' (بارتفاع $pctText عن أمس)'
            : (totalSales < previousDaySales
                ? ' (بتغيّر $pctText عن أمس)'
                : ' ($pctText مقارنة بأمس)'));
    final variant = daySeed.abs() % 3;

    if (isManager) {
      const title = 'إجمالي مبيعات المنشأة اليومية';
      final managerTemplates = switch (level) {
        DailyHarvestLevel.high => [
            'قيادة موفّقة؛ حققت المنشأة مبيعات بقيمة $formattedAmount عبر $invoiceCount عملية$deltaPhrase. واصلوا هذا الزخم المميز!',
            'يوم حافل بالإنجاز؛ وصل إجمالي مبيعات الفريق إلى $formattedAmount في $invoiceCount فاتورة$deltaPhrase. أداء يدعو للفخر!',
            'نتائج استثنائية اليوم: $formattedAmount عبر $invoiceCount عملية$deltaPhrase. خطوة قوية نحو أهداف النمو القادمة!',
          ],
        DailyHarvestLevel.good => [
            'أداء متوازن ومستقر؛ سجّلت المنشأة $formattedAmount عبر $invoiceCount عملية$deltaPhrase. استمرارية تبشّر بالأفضل!',
            'يوم عمل مثمر لفريقكم بمبيعات $formattedAmount في $invoiceCount فاتورة$deltaPhrase. القادم أجمل بإذن الله!',
            'إدارة ناجحة وحركة طيبة اليوم بقيمة $formattedAmount عبر $invoiceCount عملية$deltaPhrase. بالتوفيق في الجولات القادمة!',
          ],
        DailyHarvestLevel.calm => [
            'حصيلة المنشأة اليوم $formattedAmount عبر $invoiceCount عملية$deltaPhrase. الأيام الهادئة فرصة رائعة لترتيب المخزون والاستعداد للذروة!',
            'يوم هادئ بمبيعات $formattedAmount في $invoiceCount فاتورة$deltaPhrase. كل عميل اليوم هو بذرة لنمو أكبر غداً!',
            'ملخص اليوم: $formattedAmount عبر $invoiceCount عملية$deltaPhrase. ثباتكم اليوم يصنع فارق الغد المشرق!',
          ],
      };
      return (level, title, managerTemplates[variant]);
    }

    const memberTitle = 'حصيلة مبيعاتك اليومية';
    final memberTemplates = switch (level) {
      DailyHarvestLevel.high => [
          'عمل رائع! وصلت مبيعاتك اليوم إلى $formattedAmount عبر $invoiceCount عملية$deltaPhrase. جهدك يصنع الفارق!',
          'تألّق واضح اليوم؛ أنجزت $formattedAmount في $invoiceCount فاتورة$deltaPhrase. استمر بهذا الحماس المميز!',
          'بداية ممتازة لقصة نجاح؛ سجّلت شخصياً $formattedAmount عبر $invoiceCount عملية$deltaPhrase. كل الشكر لعطائك!',
        ],
      DailyHarvestLevel.good => [
          'أداء جميل اليوم؛ حققت مبيعات بقيمة $formattedAmount عبر $invoiceCount عملية$deltaPhrase. يعطيك العافية!',
          'خطوات واثقة؛ وصلت حصيلتك إلى $formattedAmount في $invoiceCount فاتورة$deltaPhrase. إلى الأمام دائماً!',
          'يوم موفّق لك بمبيعات $formattedAmount عبر $invoiceCount عملية$deltaPhrase. شكراً لالتزامك وتعاونك!',
        ],
      DailyHarvestLevel.calm => [
          'حصيلتك اليوم بلغت $formattedAmount عبر $invoiceCount عملية$deltaPhrase. كل فاتورة خدمة متميزة وثقة جديدة!',
          'يوم هادئ بجهدك الطيب: $formattedAmount في $invoiceCount فاتورة$deltaPhrase. غداً يوم جديد وفرص أكبر!',
          'سجّلت اليوم $formattedAmount عبر $invoiceCount عملية$deltaPhrase. ابتسامتك وحرصك هما أساس رضا العملاء!',
        ],
    };
    return (level, memberTitle, memberTemplates[variant]);
  }

  /// تقييم مبيعات يوم محدد مع مراعاة التوقيت المحلي للجهاز وصلاحية المستخدم/الجهاز.
  static Future<DailyHarvestSummary> evaluate(
    Repo repo, {
    DateTime? date,
    bool? isManagerOverride,
  }) async {
    final rawTarget = date ?? DateTime.now();
    final target = rawTarget.isUtc ? rawTarget.toLocal() : rawTarget;
    final dayStart = DateTime(target.year, target.month, target.day);
    final prevDayStart = dayStart.subtract(const Duration(days: 1));
    final dateKey = formatDateKey(dayStart);

    int itemsCount = 0;
    try {
      final allItems = await repo.items();
      itemsCount = allItems.where((it) => !it.archived).length;
    } catch (e) {
      debugPrint('DailyHarvestService.evaluate items error: $e');
    }

    bool isManager = true;
    if (isManagerOverride != null) {
      isManager = isManagerOverride;
    } else {
      try {
        final wsMode = await repo.workspaceMode();
        final isOwner = await repo.isWorkspaceOwner();
        final me = await repo.activeShiftOperatorUser();
        if (wsMode == 'member') {
          isManager = false;
        } else if (me != null &&
            (me.role == UserRole.cashier ||
                me.role == UserRole.dataentry ||
                me.role == UserRole.viewer)) {
          isManager = false;
        } else {
          isManager = isOwner ||
              me == null ||
              me.role == UserRole.admin ||
              me.role == UserRole.agent;
        }
      } catch (e) {
        debugPrint('DailyHarvestService.evaluate role error: $e');
      }
    }

    CurrencyDef defaultCur = kDefaultCurrencies.first;
    final curRates = <String, double>{
      for (final c in kDefaultCurrencies) c.code.trim().toUpperCase(): c.rate,
    };
    try {
      final curs = await repo.currencies();
      final st = await repo.settings();
      final defCode = (st['defaultCurrency'] ?? 'YER').trim();
      if (curs.isNotEmpty) {
        for (final c in curs) {
          final code = c.code.trim().toUpperCase();
          if (code.isNotEmpty && c.rate.isFinite && c.rate > 0) {
            curRates[code] = c.rate;
          }
        }
        defaultCur = curs.firstWhere(
          (c) => c.code == defCode,
          orElse: () => curs.first,
        );
      }
    } catch (e) {
      debugPrint('DailyHarvestService.evaluate currency error: $e');
    }

    List<Tx> allTxs = const [];
    Map<int, String> txOpDeviceMap = const {};
    int? myUserId;
    String myUserName = '';
    String myDeviceId = repo.deviceId ?? '';
    String myDeviceName = '';

    try {
      allTxs = await repo.transactions();
      final me = await repo.activeShiftOperatorUser();
      myUserId = me?.id;
      myUserName = (me?.name ?? '').trim();
      final st = await repo.settings();
      if (myDeviceId.isEmpty) {
        myDeviceId = (st['sync.deviceId'] ?? '').trim();
      }
      myDeviceName = (st['sync.deviceName'] ?? '').trim();

      if (!isManager) {
        final db = await repo.database;
        final wsId = repo.requireWorkspaceId.trim();
        final opRows = await db.query(
          'operations',
          columns: ['entity_id', 'device_id'],
          where: wsId.isNotEmpty
              ? "workspace_id = ? AND entity_type = 'tx' AND op_type = 'create'"
              : "entity_type = 'tx' AND op_type = 'create'",
          whereArgs: wsId.isNotEmpty ? [wsId] : null,
        );
        final map = <int, String>{};
        for (final r in opRows) {
          final tid = int.tryParse('${r['entity_id'] ?? ''}');
          final did = '${r['device_id'] ?? ''}'.trim();
          if (tid != null && did.isNotEmpty) {
            map[tid] = did;
          }
        }
        txOpDeviceMap = map;
      }
    } catch (e) {
      debugPrint('DailyHarvestService.evaluate tx fetch error: $e');
    }

    bool belongsToScope(Tx t) {
      if (isManager) return true;
      // إذا كان للعملية معرّف منشئ وللموظف الحالي معرّف، فالمطابقة الصارمة بالمعرّف فقط
      // تمنع تسرب فواتير كاشير إلى آخر على نفس الجهاز المشترك.
      if (t.createdByUserId != null && myUserId != null) {
        return t.createdByUserId == myUserId;
      }
      final cName = t.cashierName.trim();
      if (t.id != null && txOpDeviceMap.containsKey(t.id)) {
        final sameDevice =
            myDeviceId.isNotEmpty && txOpDeviceMap[t.id] == myDeviceId;
        if (!sameDevice) return false;
        // إذا وُجد كاشير نشط بـ id واسم معروفين وكانت العملية القديمة بلا createdByUserId
        // لكنها منسوبة بالاسم لكاشير آخر على نفس الجهاز، فلا تُحسب لغير صاحبها.
        if (myUserId != null &&
            cName.isNotEmpty &&
            myUserName.isNotEmpty &&
            cName != myUserName &&
            cName != myDeviceName) {
          return false;
        }
        return true;
      }
      if (t.createdByUserId != null) {
        return false;
      }
      if (cName.isNotEmpty) {
        if (myUserName.isNotEmpty && cName == myUserName) return true;
        if (myDeviceName.isNotEmpty && cName == myDeviceName) return true;
        return false;
      }
      // السجلات غير المنسوبة إطلاقاً (بدون منشئ، بدون اسم، وبدون أصل محلي) لا تُكشف للعضو.
      return false;
    }

    bool isSameLocalCalendarDay(DateTime txDt, DateTime localDay) {
      final d = txDt.isUtc ? txDt.toLocal() : txDt;
      return d.year == localDay.year &&
          d.month == localDay.month &&
          d.day == localDay.day;
    }

    final txIdsWithItems = <int>{};
    try {
      final candidateIds = allTxs
          .where((t) =>
              t.id != null &&
              t.type == OpType.debit &&
              t.accountKind != AccountKind.supplier)
          .map((t) => t.id!)
          .toList();
      if (candidateIds.isNotEmpty) {
        final db = await repo.database;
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

    final userNamesById = <int, String>{};
    try {
      final users = await repo.users();
      for (final u in users) {
        if (u.id != null && u.name.trim().isNotEmpty) {
          userNamesById[u.id!] = u.name.trim();
        }
      }
    } catch (e) {
      debugPrint('DailyHarvestService.evaluate users error: $e');
    }

    String operatorLabelFor(Tx t) {
      final cName = t.cashierName.trim();
      if (cName.isNotEmpty) return cName;
      if (t.createdByUserId != null) {
        final found = userNamesById[t.createdByUserId!];
        if (found != null && found.isNotEmpty) return found;
        return 'مستخدم #${t.createdByUserId}';
      }
      if (!isManager && myUserName.isNotEmpty) return myUserName;
      return 'المستخدم الرئيسي';
    }

    double todaySales = 0.0;
    int todayInvoices = 0;
    double prevSales = 0.0;
    final perEmployeeSales = <String, double>{};
    final perEmployeeInvoices = <String, int>{};
    final perEmployeeReturns = <String, int>{};
    final perEmployeeTxs = <String, List<Tx>>{};

    for (final t in allTxs) {
      if (!belongsToScope(t)) continue;
      if (ShiftService.isNonSalesDoc(t)) continue;
      final isRet = ShiftService.isReturnSaleTx(t);
      final hasItems = t.id != null && txIdsWithItems.contains(t.id!);
      final isSale = ShiftService.isSaleTx(t, hasItems: hasItems);
      if (!isSale && !isRet) continue;

      final converted = ShiftService.convertToDefaultCurrency(
        amount: t.amount,
        txCurrency: t.currency,
        txRate: t.rate,
        defaultCurrencyCode: defaultCur.code,
        currencyRates: curRates,
      );

      if (isSameLocalCalendarDay(t.date, dayStart)) {
        final opName = operatorLabelFor(t);
        (perEmployeeTxs[opName] ??= <Tx>[]).add(t);
        if (isSale) {
          todaySales += converted;
          todayInvoices++;
          perEmployeeSales[opName] = (perEmployeeSales[opName] ?? 0.0) + converted;
          perEmployeeInvoices[opName] = (perEmployeeInvoices[opName] ?? 0) + 1;
        } else if (isRet) {
          todaySales -= converted;
          perEmployeeSales[opName] = (perEmployeeSales[opName] ?? 0.0) - converted;
          perEmployeeReturns[opName] = (perEmployeeReturns[opName] ?? 0) + 1;
        }
      } else if (isSameLocalCalendarDay(t.date, prevDayStart)) {
        if (isSale) {
          prevSales += converted;
        } else if (isRet) {
          prevSales -= converted;
        }
      }
    }

    todaySales = todaySales.clamp(0.0, double.infinity);
    prevSales = prevSales.clamp(0.0, double.infinity);

    final employeeKeys = <String>{
      ...perEmployeeSales.keys,
      ...perEmployeeInvoices.keys,
      ...perEmployeeReturns.keys,
    };
    final employeeBreakdown = employeeKeys
        .map(
          (name) {
            final txs = List<Tx>.from(perEmployeeTxs[name] ?? const <Tx>[])
              ..sort((a, b) => b.date.compareTo(a.date));
            return DailyHarvestEmployeeBreakdown(
              name: name,
              netSales: (perEmployeeSales[name] ?? 0.0).clamp(0.0, double.infinity),
              invoiceCount: perEmployeeInvoices[name] ?? 0,
              returnCount: perEmployeeReturns[name] ?? 0,
              transactions: txs,
            );
          },
        )
        .toList()
      ..sort((a, b) {
        final cmpSales = b.netSales.compareTo(a.netSales);
        if (cmpSales != 0) return cmpSales;
        final cmpInv = b.invoiceCount.compareTo(a.invoiceCount);
        if (cmpInv != 0) return cmpInv;
        return a.name.compareTo(b.name);
      });

    if (todaySales <= 0 || todayInvoices <= 0) {
      return DailyHarvestSummary(
        dateKey: dateKey,
        isManager: isManager,
        itemsCount: itemsCount,
        totalSales: 0,
        previousDaySales: prevSales,
        invoiceCount: 0,
        currencySymbol: defaultCur.symbol,
        currencyDecimals: defaultCur.decimal,
        level: DailyHarvestLevel.calm,
        title: '',
        message: '',
      );
    }

    final formattedAmount =
        '${Fmt.money(todaySales, defaultCur.decimal)} ${defaultCur.symbol}';
    final daySeed = dayStart.difference(DateTime(dayStart.year, 1, 1)).inDays;
    final (level, title, message) = buildEncouragingCopy(
      totalSales: todaySales,
      previousDaySales: prevSales,
      invoiceCount: todayInvoices,
      formattedAmount: formattedAmount,
      isManager: isManager,
      daySeed: daySeed,
    );

    return DailyHarvestSummary(
      dateKey: dateKey,
      isManager: isManager,
      itemsCount: itemsCount,
      totalSales: todaySales,
      previousDaySales: prevSales,
      invoiceCount: todayInvoices,
      currencySymbol: defaultCur.symbol,
      currencyDecimals: defaultCur.decimal,
      level: level,
      title: title,
      message: message,
      employeeBreakdown: employeeBreakdown,
    );
  }

  /// يفحص ويُصدر إشعار الحصاد اليومي في الموعد المحدد محلياً (الافتراضي: 12:00 منتصف الليل).
  static Future<DailyHarvestSummary?> checkAndNotify(
    Repo repo, {
    DateTime? date,
    DateTime? nowOverride,
    bool force = false,
    bool? isManagerOverride,
    bool enforceEndOfDay = false,
    bool emitSystemNotify = true,
  }) async {
    final cfg = await loadConfig(repo);
    if (!force && !cfg.dailyEnabled) return null;

    final now = (nowOverride ?? DateTime.now()).isUtc
        ? (nowOverride ?? DateTime.now()).toLocal()
        : (nowOverride ?? DateTime.now());

    DateTime targetDay;
    if (date != null) {
      final d = date.isUtc ? date.toLocal() : date;
      targetDay = DateTime(d.year, d.month, d.day);
    } else if (enforceEndOfDay && !force) {
      final resolved = resolveTargetBusinessDay(
        now,
        hour: cfg.hour,
        minute: cfg.minute,
        force: false,
        allowPreviousDayCatchUp: true,
      );
      if (resolved == null) return null;
      targetDay = resolved;
    } else {
      targetDay = DateTime(now.year, now.month, now.day);
    }

    final summary = await evaluate(
      repo,
      date: targetDay,
      isManagerOverride: isManagerOverride,
    );
    if (!summary.shouldShow) return null;

    final wsId = repo.requireWorkspaceId.trim().isEmpty
        ? 'default'
        : repo.requireWorkspaceId.trim();
    final roleKey = summary.isManager ? 'manager' : 'member';
    final settingKey = 'daily_harvest.shown.${summary.dateKey}.$roleKey';
    final prefsKey = '$kLastShownPrefsKey.$wsId.$roleKey';

    if (!force) {
      try {
        final prefs = await SharedPreferences.getInstance();
        if (prefs.getString(prefsKey) == summary.dateKey) {
          return null;
        }
      } catch (e) {
        debugPrint('DailyHarvestService.checkAndNotify prefs read error: $e');
      }
      try {
        final already = await repo.getSetting(settingKey);
        if (already == '1') return null;
      } catch (e) {
        debugPrint('DailyHarvestService.checkAndNotify getSetting error: $e');
      }
    }

    if (repo.isVisitMode) {
      return force ? summary : null;
    }

    try {
      await repo.notify(
        title: summary.title,
        body: summary.message,
        kind: 'daily_harvest',
        entityType: 'daily_harvest',
        entityId: summary.dateKey,
      );
      await repo.setSetting(settingKey, '1');
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(prefsKey, summary.dateKey);
    } catch (e) {
      debugPrint('DailyHarvestService.checkAndNotify notify error: $e');
    }

    if (emitSystemNotify) {
      try {
        await Sfx.systemNotify(
          title: summary.title,
          body: summary.message,
          entityType: 'daily_harvest',
          entityId: summary.dateKey,
        );
      } catch (e) {
        debugPrint('DailyHarvestService.checkAndNotify systemNotify error: $e');
      }
    }

    return summary;
  }

  /// استهلاك أي إشعارات يومية أطلقها المنبّه الأصلي (AlarmManager) أثناء إغلاق التطبيق
  /// لتسجيلها في سجل التنبيهات الداخلي دون تكرار إشعار النظام.
  static Future<void> reconcileNativeFiredDaily(Repo repo) async {
    try {
      final dateKeys = await Sfx.consumeNativeFiredDailyDates();
      if (dateKeys.isEmpty) return;
      for (final dk in dateKeys) {
        final parsed = DateTime.tryParse(dk);
        if (parsed == null) continue;
        await checkAndNotify(
          repo,
          date: parsed,
          emitSystemNotify: false,
        );
      }
    } catch (_) {}
  }

  /// مزامنة إعدادات إشعار المبيعات اليومية وإشعار نهاية الدوام مع منبّه أندرويد الأصلي.
  static Future<void> syncNativeSchedule(Repo repo) async {
    try {
      final db = await repo.database;
      final dbPath = db.path;
      if (dbPath.isEmpty || dbPath == ':memory:') return;

      final cfg = await loadConfig(repo);
      final wsMode = await repo.workspaceMode();
      final isOwner = await repo.isWorkspaceOwner();
      final me = await repo.activeShiftOperatorUser();
      final st = await repo.settings();

      var isManager = isOwner ||
          me == null ||
          me.role == UserRole.admin ||
          me.role == UserRole.agent;
      if (wsMode == 'member' ||
          (me != null &&
              (me.role == UserRole.cashier ||
                  me.role == UserRole.dataentry ||
                  me.role == UserRole.viewer))) {
        isManager = false;
      }

      var curSymbol = 'ر.ي';
      var curDecimals = 0;
      try {
        final curs = await repo.currencies();
        final defCode = (st['defaultCurrency'] ?? 'YER').trim();
        if (curs.isNotEmpty) {
          final defCur = curs.firstWhere(
            (c) => c.code == defCode,
            orElse: () => curs.first,
          );
          curSymbol = defCur.symbol;
          curDecimals = defCur.decimal;
        }
      } catch (_) {}

      final shiftTimeRaw = (me?.shiftEndTime.trim().isNotEmpty == true)
          ? me!.shiftEndTime.trim()
          : cfg.formattedShiftDefaultTime;
      final (shiftH, shiftM) = parseHourMinute(
        shiftTimeRaw,
        fallbackHour: cfg.shiftDefaultHour,
        fallbackMinute: cfg.shiftDefaultMinute,
      );
      final effectiveShiftEnabled =
          cfg.shiftEnabled && (me?.shiftNotify ?? true);

      await Sfx.syncNotifySchedule(
        dbPath: dbPath,
        workspaceId: repo.requireWorkspaceId,
        dailyEnabled: cfg.dailyEnabled,
        dailyHour: cfg.hour,
        dailyMinute: cfg.minute,
        shiftEnabled: effectiveShiftEnabled,
        shiftHour: effectiveShiftEnabled ? shiftH : -1,
        shiftMinute: shiftM,
        activeUserId: me?.id,
        activeUserName: me?.name ?? '',
        deviceId: (repo.deviceId ?? '').trim().isNotEmpty
            ? repo.deviceId!.trim()
            : (st['sync.deviceId'] ?? '').trim(),
        isManager: isManager,
        currencySymbol: curSymbol,
        currencyDecimals: curDecimals,
      );
    } catch (_) {}
  }

  /// حساب نافذة الفترة الدورية المكتملة الأخيرة (أسبوع: سبت-جمعة / شهر / سنة) للمقارنة.
  static ({
    String periodKey,
    String label,
    DateTime start,
    DateTime end,
    DateTime prevStart,
    DateTime prevEnd,
  }) resolveCompletedPeriodWindow(HarvestPeriod period, DateTime nowInput) {
    final now = nowInput.isUtc ? nowInput.toLocal() : nowInput;
    final today = DateTime(now.year, now.month, now.day);
    switch (period) {
      case HarvestPeriod.weekly:
        // الأسبوع التجاري العربي: السبت إلى الجمعة.
        // daysSinceSaturday: السبت=0، الأحد=1، ...، الجمعة=6.
        final daysSinceSaturday = (today.weekday + 1) % 7;
        final currentWeekStart =
            today.subtract(Duration(days: daysSinceSaturday));
        final start = currentWeekStart.subtract(const Duration(days: 7));
        final end = DateTime(
          currentWeekStart.year,
          currentWeekStart.month,
          currentWeekStart.day,
          23,
          59,
          59,
          999,
        ).subtract(const Duration(days: 1));
        final prevStart = start.subtract(const Duration(days: 7));
        final prevEnd = end.subtract(const Duration(days: 7));
        final key = '${formatDateKey(start)}_${formatDateKey(end)}';
        return (
          periodKey: key,
          label: 'الأسبوع (${formatDateKey(start)} → ${formatDateKey(end)})',
          start: start,
          end: end,
          prevStart: prevStart,
          prevEnd: prevEnd,
        );
      case HarvestPeriod.monthly:
        final prevMonthYear = today.month == 1 ? today.year - 1 : today.year;
        final prevMonth = today.month == 1 ? 12 : today.month - 1;
        final start = DateTime(prevMonthYear, prevMonth, 1);
        final end = DateTime(today.year, today.month, 0, 23, 59, 59, 999);
        final twoMonthsYear =
            prevMonth == 1 ? prevMonthYear - 1 : prevMonthYear;
        final twoMonths = prevMonth == 1 ? 12 : prevMonth - 1;
        final prevStart = DateTime(twoMonthsYear, twoMonths, 1);
        final prevEnd =
            DateTime(prevMonthYear, prevMonth, 0, 23, 59, 59, 999);
        final mm = prevMonth.toString().padLeft(2, '0');
        return (
          periodKey: '$prevMonthYear-$mm',
          label: 'شهر $prevMonthYear-$mm',
          start: start,
          end: end,
          prevStart: prevStart,
          prevEnd: prevEnd,
        );
      case HarvestPeriod.yearly:
        final y = today.year - 1;
        final start = DateTime(y, 1, 1);
        final end = DateTime(y, 12, 31, 23, 59, 59, 999);
        final prevStart = DateTime(y - 1, 1, 1);
        final prevEnd = DateTime(y - 1, 12, 31, 23, 59, 59, 999);
        return (
          periodKey: '$y',
          label: 'عام $y',
          start: start,
          end: end,
          prevStart: prevStart,
          prevEnd: prevEnd,
        );
    }
  }

  /// تقييم ملخص الحصاد الدوري المكتمل (أسبوعي / شهري / سنوي) — محصور بالمدير فقط.
  static Future<PeriodicHarvestSummary?> evaluatePeriodic(
    Repo repo, {
    required HarvestPeriod period,
    DateTime? nowOverride,
    bool? isManagerOverride,
  }) async {
    bool isManager = true;
    if (isManagerOverride != null) {
      isManager = isManagerOverride;
    } else {
      try {
        final wsMode = await repo.workspaceMode();
        final isOwner = await repo.isWorkspaceOwner();
        final me = await repo.activeShiftOperatorUser();
        if (wsMode == 'member') {
          isManager = false;
        } else if (me != null &&
            (me.role == UserRole.cashier ||
                me.role == UserRole.dataentry ||
                me.role == UserRole.viewer)) {
          isManager = false;
        } else {
          isManager = isOwner ||
              me == null ||
              me.role == UserRole.admin ||
              me.role == UserRole.agent;
        }
      } catch (e) {
        debugPrint('DailyHarvestService.evaluatePeriodic role error: $e');
        return null;
      }
    }
    if (!isManager) return null;

    final window =
        resolveCompletedPeriodWindow(period, nowOverride ?? DateTime.now());

    CurrencyDef defaultCur = kDefaultCurrencies.first;
    final curRates = <String, double>{
      for (final c in kDefaultCurrencies) c.code.trim().toUpperCase(): c.rate,
    };
    try {
      final curs = await repo.currencies();
      final st = await repo.settings();
      final defCode = (st['defaultCurrency'] ?? 'YER').trim();
      if (curs.isNotEmpty) {
        for (final c in curs) {
          final code = c.code.trim().toUpperCase();
          if (code.isNotEmpty && c.rate.isFinite && c.rate > 0) {
            curRates[code] = c.rate;
          }
        }
        defaultCur = curs.firstWhere(
          (c) => c.code == defCode,
          orElse: () => curs.first,
        );
      }
    } catch (e) {
      debugPrint('DailyHarvestService.evaluatePeriodic currency error: $e');
    }

    List<Tx> allTxs = const [];
    try {
      allTxs = await repo.transactions();
    } catch (e) {
      debugPrint('DailyHarvestService.evaluatePeriodic tx error: $e');
    }

    final txIdsWithItems = <int>{};
    try {
      final candidateIds = allTxs
          .where((t) =>
              t.id != null &&
              t.type == OpType.debit &&
              t.accountKind != AccountKind.supplier)
          .map((t) => t.id!)
          .toList();
      if (candidateIds.isNotEmpty) {
        final db = await repo.database;
        for (var i = 0; i < candidateIds.length; i += 200) {
          final slice = candidateIds.sublist(
            i,
            i + 200 > candidateIds.length ? candidateIds.length : i + 200,
          );
          final placeholders = List.filled(slice.length, '?').join(',');
          final rows = await db.rawQuery(
            'SELECT DISTINCT tx_id FROM transaction_items WHERE tx_id IN ($placeholders)',
            slice,
          );
          for (final r in rows) {
            final tid = (r['tx_id'] as num?)?.toInt();
            if (tid != null) txIdsWithItems.add(tid);
          }
        }
      }
    } catch (e) {
      debugPrint('DailyHarvestService.evaluatePeriodic items error: $e');
    }

    final userNamesById = <int, String>{};
    try {
      final users = await repo.users();
      for (final u in users) {
        if (u.id != null && u.name.trim().isNotEmpty) {
          userNamesById[u.id!] = u.name.trim();
        }
      }
    } catch (e) {
      debugPrint('DailyHarvestService.evaluatePeriodic users error: $e');
    }

    String operatorLabelFor(Tx t) {
      final cName = t.cashierName.trim();
      if (cName.isNotEmpty) return cName;
      if (t.createdByUserId != null) {
        return userNamesById[t.createdByUserId!] ??
            'مستخدم #${t.createdByUserId}';
      }
      return 'المستخدم الرئيسي';
    }

    double totalSales = 0;
    double prevSales = 0;
    int invoiceCount = 0;
    final perEmpSales = <String, double>{};
    final perEmpInvoices = <String, int>{};
    final perEmpReturns = <String, int>{};
    final perEmpTxs = <String, List<Tx>>{};

    for (final t in allTxs) {
      if (ShiftService.isNonSalesDoc(t)) continue;
      final isRet = ShiftService.isReturnSaleTx(t);
      final hasItems = t.id != null && txIdsWithItems.contains(t.id!);
      final isSale = ShiftService.isSaleTx(t, hasItems: hasItems);
      if (!isSale && !isRet) continue;

      final dt = t.date.isUtc ? t.date.toLocal() : t.date;
      final converted = ShiftService.convertToDefaultCurrency(
        amount: t.amount,
        txCurrency: t.currency,
        txRate: t.rate,
        defaultCurrencyCode: defaultCur.code,
        currencyRates: curRates,
      );

      final inPeriod =
          !dt.isBefore(window.start) && !dt.isAfter(window.end);
      final inPrev =
          !dt.isBefore(window.prevStart) && !dt.isAfter(window.prevEnd);
      if (inPeriod) {
        final opName = operatorLabelFor(t);
        (perEmpTxs[opName] ??= <Tx>[]).add(t);
        if (isSale) {
          totalSales += converted;
          invoiceCount++;
          perEmpSales[opName] = (perEmpSales[opName] ?? 0.0) + converted;
          perEmpInvoices[opName] = (perEmpInvoices[opName] ?? 0) + 1;
        } else {
          totalSales -= converted;
          perEmpSales[opName] = (perEmpSales[opName] ?? 0.0) - converted;
          perEmpReturns[opName] = (perEmpReturns[opName] ?? 0) + 1;
        }
      } else if (inPrev) {
        if (isSale) {
          prevSales += converted;
        } else {
          prevSales -= converted;
        }
      }
    }

    totalSales = totalSales.clamp(0.0, double.infinity);
    prevSales = prevSales.clamp(0.0, double.infinity);
    final empKeys = <String>{
      ...perEmpSales.keys,
      ...perEmpInvoices.keys,
      ...perEmpReturns.keys,
    };
    final breakdown = empKeys
        .map((name) {
          final txs = List<Tx>.from(perEmpTxs[name] ?? const <Tx>[])
            ..sort((a, b) => b.date.compareTo(a.date));
          return DailyHarvestEmployeeBreakdown(
            name: name,
            netSales: (perEmpSales[name] ?? 0.0).clamp(0.0, double.infinity),
            invoiceCount: perEmpInvoices[name] ?? 0,
            returnCount: perEmpReturns[name] ?? 0,
            transactions: txs,
          );
        })
        .toList()
      ..sort((a, b) => b.netSales.compareTo(a.netSales));

    final formatted =
        '${Fmt.money(totalSales, defaultCur.decimal)} ${defaultCur.symbol}';
    final pct = formatChangePercent(totalSales, prevSales);
    final pctClause = pct.isEmpty
        ? ''
        : (totalSales >= prevSales
            ? ' (بنسبة تغيّر $pct مقارنة بالفترة السابقة)'
            : ' (بتغيّر $pct مقارنة بالفترة السابقة)');

    final title = switch (period) {
      HarvestPeriod.weekly => 'ملخص الحصاد الأسبوعي للمدير',
      HarvestPeriod.monthly => 'ملخص الحصاد الشهري للمدير',
      HarvestPeriod.yearly => 'ملخص الحصاد السنوي للمدير',
    };
    final message =
        'إجمالي مبيعات ${window.label} بلغ $formatted عبر $invoiceCount عملية$pctClause. اضغط «التفاصيل» لاستعراض أداء الفريق.';

    return PeriodicHarvestSummary(
      period: period,
      periodKey: window.periodKey,
      periodLabel: window.label,
      totalSales: totalSales,
      previousPeriodSales: prevSales,
      invoiceCount: invoiceCount,
      currencySymbol: defaultCur.symbol,
      currencyDecimals: defaultCur.decimal,
      title: title,
      message: message,
      employeeBreakdown: breakdown,
    );
  }

  /// يفحص ويُصدر إشعارات الحصاد الدورية المستحقة (أسبوعي/شهري/سنوي) للمدير فقط دون تكرار.
  static Future<List<PeriodicHarvestSummary>> checkAndNotifyPeriodicIfDue(
    Repo repo, {
    DateTime? nowOverride,
    bool force = false,
    bool? isManagerOverride,
    bool emitSystemNotify = true,
  }) async {
    final cfg = await loadConfig(repo);
    if (!force && !cfg.dailyEnabled) return const [];
    if (repo.isVisitMode && !force) return const [];

    final now = nowOverride ?? DateTime.now();
    final wsId = repo.requireWorkspaceId.trim().isEmpty
        ? 'default'
        : repo.requireWorkspaceId.trim();
    final results = <PeriodicHarvestSummary>[];

    for (final period in const [
      HarvestPeriod.yearly,
      HarvestPeriod.monthly,
      HarvestPeriod.weekly,
    ]) {
      final summary = await evaluatePeriodic(
        repo,
        period: period,
        nowOverride: now,
        isManagerOverride: isManagerOverride,
      );
      if (summary == null || !summary.shouldShow) continue;

      final periodName = period.name;
      final settingKey = 'periodic_harvest.shown.$periodName.${summary.periodKey}';
      final prefsKey = 'periodic_harvest.last.$wsId.$periodName';

      if (!force) {
        try {
          final prefs = await SharedPreferences.getInstance();
          if (prefs.getString(prefsKey) == summary.periodKey) continue;
        } catch (e) {
          debugPrint('DailyHarvestService.periodic prefs read error: $e');
        }
        try {
          final already = await repo.getSetting(settingKey);
          if (already == '1') continue;
        } catch (e) {
          debugPrint('DailyHarvestService.periodic getSetting error: $e');
        }
      }

      if (!repo.isVisitMode) {
        try {
          await repo.notify(
            title: summary.title,
            body: summary.message,
            kind: 'periodic_harvest',
            entityType: 'periodic_harvest_$periodName',
            entityId: summary.periodKey,
          );
          await repo.setSetting(settingKey, '1');
          final prefs = await SharedPreferences.getInstance();
          await prefs.setString(prefsKey, summary.periodKey);
        } catch (e) {
          debugPrint('DailyHarvestService.periodic notify error: $e');
        }
        if (emitSystemNotify) {
          try {
            await Sfx.systemNotify(
              title: summary.title,
              body: summary.message,
              entityType: 'periodic_harvest_$periodName',
              entityId: summary.periodKey,
            );
          } catch (e) {
            debugPrint('DailyHarvestService.periodic systemNotify error: $e');
          }
        }
      }
      results.add(summary);
    }
    return results;
  }

  /// عرض نافذة منبثقة أنيقة لملخص الحصاد الدوري (أسبوعي/شهري/سنوي) للمدير.
  static Future<void> showPeriodicHarvestDialog(
    BuildContext context,
    PeriodicHarvestSummary summary,
  ) async {
    if (!context.mounted || !summary.shouldShow) return;
    await showHarvestDialog(context, summary.asDailyView());
  }

  /// عرض نافذة منبثقة أنيقة داخل التطبيق لملخص الحصاد اليومي.
  static Future<void> showHarvestDialog(
    BuildContext context,
    DailyHarvestSummary summary,
  ) async {
    if (!context.mounted || !summary.shouldShow) return;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final accent = switch (summary.level) {
      DailyHarvestLevel.high => const Color(0xFF10B981),
      DailyHarvestLevel.good => const Color(0xFF0284C7),
      DailyHarvestLevel.calm => const Color(0xFF8B5CF6),
    };
    final icon = switch (summary.level) {
      DailyHarvestLevel.high => Icons.emoji_events_rounded,
      DailyHarvestLevel.good => Icons.workspace_premium_rounded,
      DailyHarvestLevel.calm => Icons.wb_sunny_rounded,
    };

    Sfx.harvest();
    await showDialog<void>(
      context: context,
      builder: (ctx) => Dialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22)),
        insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 24, 20, 18),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 64,
                  height: 64,
                  decoration: BoxDecoration(
                    color: accent.withValues(alpha: isDark ? 0.22 : 0.12),
                    shape: BoxShape.circle,
                  ),
                  child: Icon(icon, color: accent, size: 34),
                ),
                const SizedBox(height: 14),
                Text(
                  summary.title,
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.w900,
                  ),
                ),
                const SizedBox(height: 6),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                  decoration: BoxDecoration(
                    color: accent.withValues(alpha: isDark ? 0.18 : 0.08),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Text(
                    '${Fmt.money(summary.totalSales, summary.currencyDecimals)} ${summary.currencySymbol} • ${summary.invoiceCount} عملية (${summary.dateKey})',
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w800,
                      color: accent,
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                Text(
                  summary.message,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 13.5,
                    height: 1.6,
                    color: AppColors.text2Of(ctx),
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 18),
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton.icon(
                        style: OutlinedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(vertical: 11),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                        ),
                        onPressed: () {
                          Navigator.of(ctx).pop();
                          showEmployeeBreakdownDialog(context, summary);
                        },
                        icon: const Icon(Icons.analytics_outlined, size: 18),
                        label: const Text(
                          'التفاصيل',
                          style: TextStyle(fontWeight: FontWeight.w800),
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: FilledButton(
                        style: FilledButton.styleFrom(
                          backgroundColor: accent,
                          padding: const EdgeInsets.symmetric(vertical: 11),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                        ),
                        onPressed: () => Navigator.of(ctx).pop(),
                        child: const Text(
                          'إغلاق',
                          style: TextStyle(fontWeight: FontWeight.w800),
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// عرض نافذة تفاصيل مبيعات كل موظف لليوم المحدد من بيانات الحصاد الفعلية.
  static Future<void> showEmployeeBreakdownDialog(
    BuildContext context,
    DailyHarvestSummary summary,
  ) async {
    if (!context.mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        key: const ValueKey('harvest_employee_breakdown_dialog'),
        title: Row(
          children: [
            Icon(Icons.analytics_outlined, color: AppColors.primaryOf(ctx)),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                summary.isManager
                    ? 'تفاصيل مبيعات الموظفين (${summary.dateKey})'
                    : 'تفاصيل مبيعاتك (${summary.dateKey})',
                style: const TextStyle(fontSize: 15.5, fontWeight: FontWeight.w800),
              ),
            ),
          ],
        ),
        content: SizedBox(
          width: 380,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                decoration: BoxDecoration(
                  color: AppColors.surface2Of(ctx),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      'الإجمالي (${summary.invoiceCount} عملية)',
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w700,
                        color: AppColors.text2Of(ctx),
                      ),
                    ),
                    Text(
                      '${Fmt.money(summary.totalSales, summary.currencyDecimals)} ${summary.currencySymbol}',
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w900,
                        color: AppColors.primaryOf(ctx),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 12),
              if (summary.employeeBreakdown.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 16),
                  child: Text(
                    'لا توجد حركات مبيعات مسجلة لتفصيلها في هذا اليوم.',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 13,
                      color: AppColors.text2Of(ctx),
                    ),
                  ),
                )
              else
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 320),
                  child: ListView.separated(
                    shrinkWrap: true,
                    itemCount: summary.employeeBreakdown.length,
                    separatorBuilder: (_, __) => const Divider(height: 1),
                    itemBuilder: (_, i) {
                      final row = summary.employeeBreakdown[i];
                      final returnsLabel = row.returnCount > 0
                          ? ' • ${row.returnCount} مرتجع'
                          : '';
                      return ListTile(
                        dense: true,
                        contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                        leading: CircleAvatar(
                          radius: 16,
                          backgroundColor:
                              AppColors.primaryOf(ctx).withValues(alpha: 0.12),
                          child: Text(
                            '${i + 1}',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w800,
                              color: AppColors.primaryOf(ctx),
                            ),
                          ),
                        ),
                        title: Text(
                          row.name,
                          style: const TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        subtitle: Text(
                          '${row.invoiceCount} فاتورة بيع$returnsLabel',
                          style: TextStyle(
                            fontSize: 11.5,
                            color: AppColors.text2Of(ctx),
                          ),
                        ),
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              '${Fmt.money(row.netSales, summary.currencyDecimals)} ${summary.currencySymbol}',
                              style: const TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                            const SizedBox(width: 4),
                            Icon(
                              Icons.chevron_left_rounded,
                              size: 18,
                              color: AppColors.text2Of(ctx),
                            ),
                          ],
                        ),
                        onTap: () => showEmployeeTransactionsDialog(
                          ctx,
                          row,
                          summary,
                        ),
                      );
                    },
                  ),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('إغلاق'),
          ),
        ],
      ),
    );
  }

  /// عرض نافذة تفصيلية لفواتير ومرتجعات موظف واحد خلال فترة الحصاد.
  static Future<void> showEmployeeTransactionsDialog(
    BuildContext context,
    DailyHarvestEmployeeBreakdown row,
    DailyHarvestSummary summary,
  ) async {
    if (!context.mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        key: const ValueKey('harvest_employee_tx_drilldown_dialog'),
        title: Row(
          children: [
            Icon(Icons.receipt_long_rounded, color: AppColors.primaryOf(ctx)),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                'حركات ${row.name} (${summary.dateKey})',
                style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w800),
              ),
            ),
          ],
        ),
        content: SizedBox(
          width: 400,
          child: row.transactions.isEmpty
              ? Padding(
                  padding: const EdgeInsets.symmetric(vertical: 16),
                  child: Text(
                    'لا توجد فواتير تفصيلية متاحة لهذا الموظف.',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 13,
                      color: AppColors.text2Of(ctx),
                    ),
                  ),
                )
              : ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 340),
                  child: ListView.separated(
                    shrinkWrap: true,
                    itemCount: row.transactions.length,
                    separatorBuilder: (_, __) => const Divider(height: 1),
                    itemBuilder: (_, i) {
                      final tx = row.transactions[i];
                      final isReturn = ShiftService.isReturnSaleTx(tx);
                      final badgeColor = isReturn
                          ? AppColors.dangerOf(ctx)
                          : AppColors.primaryOf(ctx);
                      final refText = tx.reference.trim().isNotEmpty
                          ? tx.reference.trim()
                          : (tx.id != null ? '#${tx.id}' : '—');
                      final desc = tx.description.trim().isNotEmpty
                          ? tx.description.trim()
                          : (tx.notes.trim().isNotEmpty
                              ? tx.notes.trim()
                              : (isReturn ? 'مرتجع مبيعات' : 'فاتورة بيع'));
                      return ListTile(
                        dense: true,
                        contentPadding:
                            const EdgeInsets.symmetric(horizontal: 4),
                        leading: Icon(
                          isReturn
                              ? Icons.keyboard_return_rounded
                              : Icons.point_of_sale_rounded,
                          size: 20,
                          color: badgeColor,
                        ),
                        title: Text(
                          '$desc ($refText)',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        subtitle: Text(
                          '${isReturn ? 'مرتجع' : 'بيع'} • ${Fmt.clock(tx.date)}',
                          style: TextStyle(
                            fontSize: 11.5,
                            color: AppColors.text2Of(ctx),
                          ),
                        ),
                        trailing: Text(
                          '${isReturn ? '-' : ''}${Fmt.money(tx.amount, summary.currencyDecimals)} ${tx.currency}',
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w800,
                            color: badgeColor,
                          ),
                        ),
                      );
                    },
                  ),
                ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('إغلاق'),
          ),
        ],
      ),
    );
  }
}