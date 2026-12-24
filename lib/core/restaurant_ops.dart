// منطق عمليات المطاعم والكافيهات النقي (Batch 3):
// 1) أنواع الطلب (محلي / سفري / توصيل) وبيانات التوصيل الاختيارية.
// 2) عداد رقم الطلب اليومي (#1 كل صباح جديد) بدون لمس عداد الفواتير الرسمي.
// 3) الملاحظات السريعة للأصناف داخل المطبخ والباريستا.
// 4) ملخص إقفال اليومية السريع للمطعم (Restaurant Shift Close) متوافق عكسياً مع tx.notes.
library;

import 'accounting.dart';
import 'format.dart';
import 'models.dart';

/// مفاتيح إعدادات عداد رقم الطلب اليومي المحلي داخل جدول settings.
const String kSettingRestaurantDailyOrderDate = 'restaurant.dailyOrder.date';
const String kSettingRestaurantDailyOrderSeq = 'restaurant.dailyOrder.seq';

/// الخيارات السريعة الجاهزة لملاحظات المطبخ على مستوى السطر.
const List<String> kQuickKitchenNotesAr = <String>[
  'بدون بصل',
  'حار',
  'بدون حار',
  'زيادة جبن',
  'مقرمش',
  'بدون ملح',
  'سريع',
];

/// تحويل رمز نوع الطلب (`dine_in` / `takeaway` / `delivery`) إلى التسمية العربية المعتمدة.
String restaurantOrderTypeLabelAr(String code) {
  switch (code.trim().toLowerCase()) {
    case 'takeaway':
      return 'سفري';
    case 'delivery':
      return 'توصيل';
    case 'dine_in':
    default:
      return 'محلي';
  }
}

/// تنسيق مفتاح التاريخ اليومي الثابت `YYYY-MM-DD`.
String formatDailyOrderKey(DateTime now) {
  final y = now.year.toString().padLeft(4, '0');
  final m = now.month.toString().padLeft(2, '0');
  final d = now.day.toString().padLeft(2, '0');
  return '$y-$m-$d';
}

/// حساب رقم الطلب اليومي التالي بنقاء كامل (يعود تلقائياً إلى 1 كل يوم جديد).
({int number, String dateKey}) nextDailyOrderNumber({
  required int currentCount,
  required String lastDate,
  required DateTime now,
}) {
  final todayKey = formatDailyOrderKey(now);
  if (lastDate.trim() != todayKey || currentCount < 0) {
    return (number: 1, dateKey: todayKey);
  }
  return (number: currentCount + 1, dateKey: todayKey);
}

/// البيانات الوصفية لطلب المطعم المستخرجة بأمان من `tx.notes`.
class RestaurantOrderMeta {
  final int? dailyOrderNo;
  final String? orderTypeLabel;
  final double? deliveryFee;
  final String? deliveryInfo;

  const RestaurantOrderMeta({
    this.dailyOrderNo,
    this.orderTypeLabel,
    this.deliveryFee,
    this.deliveryInfo,
  });

  bool get hasAny =>
      dailyOrderNo != null ||
      (orderTypeLabel != null && orderTypeLabel!.isNotEmpty) ||
      deliveryFee != null ||
      (deliveryInfo != null && deliveryInfo!.isNotEmpty);
}

String _normalizeDigitsOnly(String input) {
  const arabicIndic = '٠١٢٣٤٥٦٧٨٩';
  const easternIndic = '۰۱۲۳۴۵۶۷۸۹';
  final buf = StringBuffer();
  for (var i = 0; i < input.length; i++) {
    final ch = input[i];
    final ai = arabicIndic.indexOf(ch);
    if (ai >= 0) {
      buf.write(ai);
      continue;
    }
    final ei = easternIndic.indexOf(ch);
    if (ei >= 0) {
      buf.write(ei);
      continue;
    }
    buf.write(ch);
  }
  return buf.toString();
}

final RegExp _firstNumericTokenRx = RegExp(r'[0-9]+(?:\.[0-9]+)?');
final RegExp _digitsTokenRx = RegExp(r'\d+' );

/// استخراج بيانات طلب المطعم من `tx.notes` مع احترام الوسوم الداخلية `[...]`.
RestaurantOrderMeta parseRestaurantOrderMeta(String notes) {
  if (notes.trim().isEmpty) return const RestaurantOrderMeta();
  int? dailyOrderNo;
  String? orderTypeLabel;
  double? deliveryFee;
  String? deliveryInfo;

  for (final rawLine in notes.split('\n')) {
    final line = Fmt.stripInternalTags(rawLine).trim();
    if (line.isEmpty) continue;
    if (line.startsWith('رقم الطلب اليومي:') || line.startsWith('رقم الطلب:')) {
      final idx = line.indexOf(':');
      final val = idx >= 0 ? line.substring(idx + 1).trim() : '';
      final m = _digitsTokenRx.firstMatch(_normalizeDigitsOnly(val));
      if (m != null) {
        final parsed = int.tryParse(m.group(0)!);
        if (parsed != null && parsed > 0) dailyOrderNo = parsed;
      }
    } else if (line.startsWith('نوع الطلب:')) {
      final val = line.substring('نوع الطلب:'.length).trim();
      if (val.isNotEmpty) orderTypeLabel = val;
    } else if (line.startsWith('رسوم التوصيل:')) {
      final val = line.substring('رسوم التوصيل:'.length).trim();
      final normVal = _normalizeDigitsOnly(val).replaceAll(",", "").replaceAll("٬", "");
      final m = _firstNumericTokenRx.firstMatch(normVal);
      if (m != null) {
        final parsed = double.tryParse(m.group(0)!);
        if (parsed != null && parsed >= 0) deliveryFee = parsed;
      }
    } else if (line.startsWith('بيانات التوصيل:')) {
      final val = line.substring('بيانات التوصيل:'.length).trim();
      if (val.isNotEmpty) deliveryInfo = val;
    }
  }

  return RestaurantOrderMeta(
    dailyOrderNo: dailyOrderNo,
    orderTypeLabel: orderTypeLabel,
    deliveryFee: deliveryFee,
    deliveryInfo: deliveryInfo,
  );
}

bool _isRestaurantMetaLine(String rawLine) {
  final stripped = Fmt.stripInternalTags(rawLine).trim();
  if (stripped.isEmpty) return false;
  return stripped.startsWith('رقم الطلب اليومي:') ||
      stripped.startsWith('رقم الطلب:') ||
      stripped.startsWith('نوع الطلب:') ||
      stripped.startsWith('رسوم التوصيل:') ||
      stripped.startsWith('بيانات التوصيل:');
}

String _formatCleanFee(double fee) {
  if (fee == fee.roundToDouble()) return fee.toInt().toString();
  return fee.toStringAsFixed(2);
}

/// إرفاق بيانات طلب المطعم إلى `tx.notes` دون مساس أو حذف لأي وسم داخلي
/// مثل `[ORIG_TX:...]` أو `[NO_STOCK_DEDUCT]` أو `[PAY_CHANNEL:...]`.
String appendRestaurantOrderMeta(
  String existingNotes, {
  int? dailyOrderNo,
  String? orderTypeCode,
  String? orderTypeLabel,
  double? deliveryFee,
  String? deliveryInfo,
}) {
  final preserved = <String>[];
  for (final raw in existingNotes.split('\n')) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) continue;
    // نُبقي السطور التي تحوي وسوماً داخلية حتى لو صادف وجود بادئة قبلها.
    if (_isRestaurantMetaLine(trimmed) && !trimmed.contains('[')) {
      continue;
    }
    preserved.add(trimmed);
  }

  final metaLines = <String>[];
  if (dailyOrderNo != null && dailyOrderNo > 0) {
    metaLines.add('رقم الطلب اليومي: #$dailyOrderNo');
  }
  final resolvedLabel = (orderTypeLabel ?? '').trim().isNotEmpty
      ? orderTypeLabel!.trim()
      : ((orderTypeCode ?? '').trim().isNotEmpty
          ? restaurantOrderTypeLabelAr(orderTypeCode!.trim())
          : '');
  if (resolvedLabel.isNotEmpty) {
    metaLines.add('نوع الطلب: $resolvedLabel');
  }
  if (deliveryFee != null && deliveryFee.isFinite && deliveryFee > 0) {
    metaLines.add('رسوم التوصيل: ${_formatCleanFee(deliveryFee)}');
  }
  final cleanDeliveryInfo = (deliveryInfo ?? '')
      .replaceAll('\r', ' ')
      .replaceAll('\n', ' - ')
      .trim();
  if (cleanDeliveryInfo.isNotEmpty) {
    metaLines.add('بيانات التوصيل: $cleanDeliveryInfo');
  }

  return <String>[...metaLines, ...preserved].join('\n');
}

/// تنسيق اسم الصنف مع ملاحظة المطبخ على سطر منفصل داخل `InvoiceLine.name`.
String formatItemKitchenNote(String baseName, String note) {
  final cleanName = baseName.trim();
  final cleanNote =
      note.replaceAll('\r', ' ').replaceAll('\n', ' ').trim();
  if (cleanNote.isEmpty) return cleanName;
  if (cleanName.isEmpty) return 'ملاحظة: $cleanNote';
  return '$cleanName\nملاحظة: $cleanNote';
}

/// فصل اسم الصنف الأساسي عن ملاحظة المطبخ المخزّنة داخله.
({String name, String note}) splitItemKitchenNote(String fullName) {
  final normalized = fullName.replaceAll('\r\n', '\n').trim();
  const marker = '\nملاحظة:';
  final idx = normalized.indexOf(marker);
  if (idx >= 0) {
    final name = normalized.substring(0, idx).trim();
    final note = normalized.substring(idx + marker.length).trim();
    return (name: name, note: note);
  }
  if (normalized.startsWith('ملاحظة:')) {
    return (name: '', note: normalized.substring('ملاحظة:'.length).trim());
  }
  return (name: normalized, note: '');
}

/// التحقق الموحد من أن العملية تمثل طلب بيع فعلي للمطعم (تستبعد المشتريات والدفعات والمرتجعات).
bool isRestaurantSaleOrderTx(Tx t) {
  if (t.status == 'void' || t.status == 'cancelled') return false;
  if (t.docKind == 'purchase' ||
      t.docKind == 'purchase_payment' ||
      t.docKind == 'purchase_return' ||
      t.docKind == 'sale_payment') {
    return false;
  }
  final desc = t.description.trim();
  if (desc.startsWith('دفعة مقدمة من فاتورة') ||
      desc.startsWith('مرتجع ') ||
      t.category == 'مرتجع مبيعات' ||
      (t.originalTxId ?? '').trim().isNotEmpty ||
      t.notes.contains('[ORIG_TX:')) {
    return false;
  }
  return t.type == OpType.revenue ||
      (t.type == OpType.debit && t.accountKind != AccountKind.supplier);
}

/// التحقق من أن العملية تمثل مرتجع مبيعات للمطعم.
bool isRestaurantSalesReturnTx(Tx t) {
  if (t.status == 'void' || t.status == 'cancelled') return false;
  if (t.docKind == 'purchase_return' || t.docKind == 'purchase') return false;
  final desc = t.description.trim();
  if (t.category == 'مرتجع مبيعات') return true;
  if (desc.startsWith('مرتجع ') && !desc.contains('مشتريات')) return true;
  if ((t.originalTxId ?? '').trim().isNotEmpty &&
      (t.type == OpType.expense || t.type == OpType.credit)) {
    return true;
  }
  if (t.notes.contains('[ORIG_TX:') &&
      (t.type == OpType.expense || t.type == OpType.credit)) {
    return true;
  }
  return false;
}

double? _extractPaidAmountFromNotes(String notes) {
  for (final raw in notes.split('\n')) {
    final line = Fmt.stripInternalTags(raw).trim();
    if (line.startsWith('المبلغ المدفوع:')) {
      final val = line.substring('المبلغ المدفوع:'.length).trim();
      final normVal = _normalizeDigitsOnly(val).replaceAll(",", "").replaceAll("٬", "");
      final m = _firstNumericTokenRx.firstMatch(normVal);
      if (m != null) return double.tryParse(m.group(0)!);
    }
  }
  return null;
}

/// ملخص إقفال اليومية السريع للمطعم (Restaurant Shift Close).
class RestaurantShiftSummary {
  final DateTime day;
  final int totalOrders;
  final int dineInOrders;
  final double dineInTotal;
  final int takeawayOrders;
  final double takeawayTotal;
  final int deliveryOrders;
  final double deliveryTotal;
  final double deliveryFeesTotal;
  final int cashOrders;
  final double cashTotal;
  final int electronicOrders;
  final double electronicTotal;
  final int creditOrders;
  final double creditTotal;
  final int returnsCount;
  final double returnsTotal;
  final double cashReturnsTotal;
  final double grossSales;
  final double netSales;
  final double averageOrder;
  final double netCashbox;

  const RestaurantShiftSummary({
    required this.day,
    required this.totalOrders,
    required this.dineInOrders,
    required this.dineInTotal,
    required this.takeawayOrders,
    required this.takeawayTotal,
    required this.deliveryOrders,
    required this.deliveryTotal,
    required this.deliveryFeesTotal,
    required this.cashOrders,
    required this.cashTotal,
    required this.electronicOrders,
    required this.electronicTotal,
    required this.creditOrders,
    required this.creditTotal,
    required this.returnsCount,
    required this.returnsTotal,
    required this.cashReturnsTotal,
    required this.grossSales,
    required this.netSales,
    required this.averageOrder,
    required this.netCashbox,
  });
}

/// حساب ملخص إقفال يومية المطعم ليوم محدد (محلي / سفري / توصيل، نقدي / إلكتروني / آجل، المرتجعات).
RestaurantShiftSummary computeRestaurantShiftSummary(
  List<Tx> txs, {
  required DateTime day,
  String? currencyCode,
}) {
  final curFilter = (currencyCode ?? '').trim().toUpperCase();
  bool sameDay(DateTime dt) =>
      dt.year == day.year && dt.month == day.month && dt.day == day.day;

  var totalOrders = 0;
  var dineInOrders = 0;
  var dineInTotal = 0.0;
  var takeawayOrders = 0;
  var takeawayTotal = 0.0;
  var deliveryOrders = 0;
  var deliveryTotal = 0.0;
  var deliveryFeesTotal = 0.0;

  var cashOrders = 0;
  var cashTotal = 0.0;
  var electronicOrders = 0;
  var electronicTotal = 0.0;
  var creditOrders = 0;
  var creditTotal = 0.0;

  var returnsCount = 0;
  var returnsTotal = 0.0;
  var cashReturnsTotal = 0.0;
  var grossSales = 0.0;

  for (final t in txs) {
    if (!sameDay(t.date)) continue;
    if (curFilter.isNotEmpty && t.currency.trim().toUpperCase() != curFilter) {
      continue;
    }

    if (isRestaurantSalesReturnTx(t)) {
      returnsCount++;
      returnsTotal += t.amount;
      if (t.type == OpType.expense || t.type == OpType.outflow) {
        cashReturnsTotal += t.amount;
      }
      continue;
    }

    if (!isRestaurantSaleOrderTx(t)) continue;

    totalOrders++;
    grossSales += t.amount;

    final meta = parseRestaurantOrderMeta(t.notes);
    final label = (meta.orderTypeLabel ?? '').trim();
    if (label == 'سفري') {
      takeawayOrders++;
      takeawayTotal += t.amount;
    } else if (label == 'توصيل') {
      deliveryOrders++;
      deliveryTotal += t.amount;
      deliveryFeesTotal += meta.deliveryFee ?? 0.0;
    } else {
      dineInOrders++;
      dineInTotal += t.amount;
    }

    if (t.type == OpType.revenue) {
      final isElectronic = t.notes.contains('[PAY_CHANNEL:') ||
          t.notes.contains('الدفع الإلكتروني') ||
          t.description.contains('إلكترونية');
      if (isElectronic) {
        electronicOrders++;
        electronicTotal += t.amount;
      } else {
        cashOrders++;
        cashTotal += t.amount;
      }
    } else if (t.type == OpType.debit) {
      creditOrders++;
      if (t.notes.contains('طريقة الدفع: جزئي')) {
        final paidUpfront = (_extractPaidAmountFromNotes(t.notes) ?? 0.0)
            .clamp(0.0, t.amount);
        cashTotal += paidUpfront;
        creditTotal += (t.amount - paidUpfront).clamp(0.0, double.infinity);
      } else {
        creditTotal += t.amount;
      }
    }
  }

  final netSales = (grossSales - returnsTotal).clamp(0.0, double.infinity);
  final averageOrder = totalOrders > 0 ? grossSales / totalOrders : 0.0;
  final netCashbox = cashTotal - cashReturnsTotal;

  return RestaurantShiftSummary(
    day: DateTime(day.year, day.month, day.day),
    totalOrders: totalOrders,
    dineInOrders: dineInOrders,
    dineInTotal: dineInTotal,
    takeawayOrders: takeawayOrders,
    takeawayTotal: takeawayTotal,
    deliveryOrders: deliveryOrders,
    deliveryTotal: deliveryTotal,
    deliveryFeesTotal: deliveryFeesTotal,
    cashOrders: cashOrders,
    cashTotal: cashTotal,
    electronicOrders: electronicOrders,
    electronicTotal: electronicTotal,
    creditOrders: creditOrders,
    creditTotal: creditTotal,
    returnsCount: returnsCount,
    returnsTotal: returnsTotal,
    cashReturnsTotal: cashReturnsTotal,
    grossSales: grossSales,
    netSales: netSales,
    averageOrder: averageOrder,
    netCashbox: netCashbox,
  );
}
