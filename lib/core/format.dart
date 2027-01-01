import 'package:flutter/services.dart';
import 'package:intl/intl.dart';

import 'accounting.dart';
import 'accounting_settings.dart' as acct_cfg;

/// تنسيق الأرقام والتواريخ.
class Fmt {
  static final _int = NumberFormat('#,##0', 'en_US');
  static final _two = NumberFormat('#,##0.00', 'en_US');
  static final Map<int, NumberFormat> _decFormats = {
    0: _int,
    1: NumberFormat('#,##0.0', 'en_US'),
    2: _two,
    3: NumberFormat('#,##0.000', 'en_US'),
    4: NumberFormat('#,##0.0000', 'en_US'),
    5: NumberFormat('#,##0.00000', 'en_US'),
    6: NumberFormat('#,##0.000000', 'en_US'),
  };
  static final _date = DateFormat('yyyy/MM/dd', 'en_US');
  static final _dateTime = DateFormat('yyyy/MM/dd  hh:mm a', 'en_US');
  static final _clock = DateFormat('hh:mm a', 'en_US');
  static final _month = DateFormat('MMMM yyyy', 'ar');
  static final _monthEn = DateFormat('MMMM yyyy', 'en_US');
  static final _day = DateFormat('EEEE d MMMM', 'ar');
  static final _dayEn = DateFormat('EEEE, d MMMM', 'en_US');

  /// مبلغ بعدد المنازل العشرية المناسب للعملة (0..6).
  static String money(double v, [int decimals = 0]) {
    final d = decimals < 0 ? 0 : (decimals > 6 ? 6 : decimals);
    final fmt = _decFormats[d] ?? NumberFormat('#,##0.${'0' * d}', 'en_US');
    return fmt.format(v.isFinite ? v : 0);
  }

  static String moneyFor(double v, CurrencyDef c) => money(v, c.decimal);

  /// تنسيق الكميات (بدون كسور إن كانت عدداً صحيحاً، أو بمنزلتين عشريتين).
  static String qty(double v) =>
      v == v.roundToDouble() ? money(v, 0) : money(v, 2);

  static String num(double v, [int decimals = 0]) => money(v, decimals);

  // ══════ (سلامة الحساب المالي) تقريب ومقارنة بتسامح ══════

  /// تسامح المقارنة بين مبلغين: يمنع قبولاً أو رفضاً خاطئاً ناتجاً عن
  /// أخطاء الفاصلة العائمة (0.1 + 0.2 = 0.30000000000000004).
  static const double moneyEpsilon = 0.0001;

  /// تقريب مبلغ إلى منازل عملته — يُطبَّق على كل ناتج حسابي **مجموع**
  /// (أرصدة تراكمية، مجاميع تقارير) قبل عرضه أو مقارنته، فيمنع أرصدة
  /// مثل 9.99999999999998 بدل 10.00.
  /// القيم غير المنتهية (NaN/Infinity) تُردّ إلى صفر بدل أن تتفشى في
  /// كل الحسابات اللاحقة.
  static double roundMoney(double v, [int decimals = 2]) {
    if (!v.isFinite) return 0;
    final d = decimals < 0
        ? 0
        : (decimals > 6 ? 6 : decimals);
    return double.parse(v.toStringAsFixed(d));
  }

  /// تقريب مبلغ مالي وفق أسلوب التقريب المحدد (`nearest | ceil | floor`).
  static double roundMoneyWithMode(
    double v, [
    int decimals = 2,
    String roundingMode = 'nearest',
  ]) =>
      acct_cfg.roundMoneyWithMode(v, decimals, mode: roundingMode);

  /// هل المبلغان متساويان حسابيّاً (بتسامح)؟
  static bool sameMoney(double a, double b) => (a - b).abs() <= moneyEpsilon;

  /// هل المبلغ صفري حسابيّاً (بتسامح)؟
  static bool isZeroMoney(double v) => v.abs() <= moneyEpsilon;

  /// هل `a` أكبر من `b` بفارق يُعتدّ به (بتسامح)؟
  static bool moneyGt(double a, double b) => (a - b) > moneyEpsilon;

  /// هل `a` أصغر من `b` بفارق يُعتدّ به (بتسامح)؟
  static bool moneyLt(double a, double b) => (b - a) > moneyEpsilon;

  /// استخراج بادئة الجهاز من حرف إنجليزي كبير واحد (A-Z) بدلاً من سلسلة طويلة.
  static String singleLetterDevicePrefix(
    String rawDeviceId, {
    String? configuredPrefix,
  }) {
    final cfg = (configuredPrefix ?? '').trim().toUpperCase();
    if (cfg.isNotEmpty) {
      final m = RegExp(r'[A-Z]').firstMatch(cfg);
      if (m != null) return m.group(0)!;
    }
    var clean = rawDeviceId.trim().toUpperCase();
    if (clean.startsWith('DEVICE-')) {
      clean = clean.substring('DEVICE-'.length).trim();
    } else if (clean.startsWith('DEV-')) {
      clean = clean.substring('DEV-'.length).trim();
    }
    final letterMatch = RegExp(r'[A-Z]').firstMatch(clean);
    if (letterMatch != null) {
      return letterMatch.group(0)!;
    }
    if (clean.isNotEmpty) {
      var hash = 0;
      for (final unit in clean.codeUnits) {
        hash = (hash * 31 + unit) & 0x7fffffff;
      }
      return String.fromCharCode(65 + (hash % 26));
    }
    return 'A';
  }

  /// مبلغ مع رمز العملة.
  static String withSymbol(double v, CurrencyDef c) =>
      '${money(v, c.decimal)} ${c.symbol}';

  static String date(DateTime d) => _date.format(d.toLocal());
  static String dateTime(DateTime d) => _dateTime.format(d.toLocal());

  /// (دفعة 58 — متطلب 10) وقت التنفيذ فقط HH:MM — يظهر بجانب التاريخ
  /// في بطاقات العمليات.
  static String clock(DateTime d) => _clock.format(d.toLocal());
  static String month(DateTime d, {bool isEn = false}) =>
      (isEn ? _monthEn : _month).format(d);
  static String day(DateTime d, {bool isEn = false}) =>
      (isEn ? _dayEn : _day).format(d);

  /// تحويل الأرقام العربية إلى إنجليزية ثم التحليل.
  ///
  /// يعيد null للمدخل غير الصالح بدل أن يرمي، فالحقول تعتمد عليه.
  static double? parseAmount(String s) {
    if (s.trim().isEmpty) return null;
    const ar = '٠١٢٣٤٥٦٧٨٩';
    const fa = '۰۱۲۳۴۵۶۷۸۹';
    final b = StringBuffer();
    bool seenDot = false;
    for (final ch in s.trim().split('')) {
      final ai = ar.indexOf(ch);
      final fi = fa.indexOf(ch);
      if (ai >= 0) {
        b.write(ai);
      } else if (fi >= 0) {
        b.write(fi);
      } else if (ch == '٫') {
        // الفاصلة العربية (فاصل عشري) → نقطة.
        if (seenDot) return null;
        b.write('.');
        seenDot = true;
      } else if (ch == ',' || ch == '٬') {
        // فاصل الآلاف الأوروبي: يُحذف.
        continue;
      } else if (ch == '.') {
        if (seenDot) return null;
        b.write('.');
        seenDot = true;
      } else {
        b.write(ch);
      }
    }
    final v = double.tryParse(b.toString());
    if (v == null || v.isNaN || v.isInfinite) return null;
    return v;
  }

  /// أرقام الهاتف: تُترك الأرقام فقط مع علامة + البادئة.

  /// وقت نسبي بالعربية — يعالج أيضاً التواريخ المستقبلية الناتجة عن انحراف ساعة الجهاز.
  static String relative(DateTime d, {bool isEn = false}) {
    final diff = DateTime.now().difference(d);
    final s = diff.inSeconds;
    if (isEn) {
      if (s < 0) {
        final futureSec = -s;
        if (futureSec < 60) return 'Just now';
        if (futureSec < 3600) return 'in ${(-diff.inMinutes)}m';
        if (futureSec < 86400) return 'in ${(-diff.inHours)}h';
        return date(d);
      }
      if (s < 60) return 'Just now';
      if (s < 3600) return '${diff.inMinutes}m ago';
      if (s < 86400) return '${diff.inHours}h ago';
      if (s < 2592000) return '${diff.inDays}d ago';
      return date(d);
    }
    if (s < 0) {
      final futureSec = -s;
      if (futureSec < 60) return 'الآن';
      if (futureSec < 3600) return 'بعد ${(-diff.inMinutes)} دقيقة';
      if (futureSec < 86400) return 'بعد ${(-diff.inHours)} ساعة';
      return date(d);
    }
    if (s < 60) return 'الآن';
    if (s < 3600) return 'قبل ${diff.inMinutes} دقيقة';
    if (s < 86400) return 'قبل ${diff.inHours} ساعة';
    if (s < 2592000) return 'قبل ${diff.inDays} يوم';
    return date(d);
  }

  static String phoneDigits(String s) {
    final d = s.replaceAll(RegExp(r'[^\d+]'), '');
    return d.startsWith('+') ? '+${d.substring(1).replaceAll('+', '')}' : d;
  }

  // ==================== البحث العربي الذكي ====================

  static final _diacritics = RegExp('[\u064B-\u0652\u0670\u0640]');

  /// تطبيع عربي للبحث: إزالة التشكيل والتطويل، توحيد الهمزات
  /// (أ/إ/آ/ٱ → ا)، (ة → ه)، (ى/ئ → ي)، (ؤ → و)، وأرقام عربية → إنجليزية.
  static String normArabic(String s) {
    var t = s.toLowerCase().replaceAll(_diacritics, '');
    const map = {
      'أ': 'ا', 'إ': 'ا', 'آ': 'ا', 'ٱ': 'ا',
      'ة': 'ه',
      'ى': 'ي', 'ئ': 'ي',
      'ؤ': 'و',
    };
    map.forEach((k, v) => t = t.replaceAll(k, v));
    const ar = '٠١٢٣٤٥٦٧٨٩';
    const fa = '۰۱۲۳۴۵۶۷۸۹';
    for (var i = 0; i < 10; i++) {
      t = t.replaceAll(ar[i], '$i').replaceAll(fa[i], '$i');
    }
    return t.trim();
  }

  /// هل الاستعلام رقمي بحت؟ (بعد تحويل الأرقام العربية) — يوجه البحث
  /// نحو SKU / الهاتف / المبالغ بدل الأسماء.
  static bool isNumericQuery(String s) {
    final n = normArabic(s).replaceAll(RegExp(r'[\s,+\-.]'), '');
    return n.isNotEmpty && RegExp(r'^\d+$').hasMatch(n);
  }

  /// مطابقة ذكية: تطبيع عربي للطرفين وبحث متعدد الكلمات (Multi-token smart search).
  /// يتم التحقق من أن كل كلمة في البحث موجودة داخل النص المستهدف (ليس شرطاً التلاصق).
  static bool smartContains(String haystack, String query) {
    final q = normArabic(query);
    if (q.isEmpty) return true;
    final h = normArabic(haystack);
    final tokens = q.split(RegExp(r'\s+')).where((t) => t.isNotEmpty);
    if (tokens.isEmpty) return true;
    return tokens.every((token) => h.contains(token));
  }

  /// رقم دولي لواتساب: يمني (9 أرقام تبدأ بـ 7) بلا صفر بادئ ← 967…
  static String waNumber(String s) {
    const ar = '٠١٢٣٤٥٦٧٨٩';
    var clean = s;
    for (var i = 0; i < ar.length; i++) {
      clean = clean.replaceAll(ar[i], '$i');
    }
    var d = clean.replaceAll(RegExp(r'\D'), '');
    if (d.startsWith('00')) d = d.substring(2);
    if (d.startsWith('967')) return d;
    if (d.startsWith('0')) d = d.replaceFirst(RegExp(r'^0+'), '');
    if (d.length == 9 && d.startsWith('7')) return '967$d';
    return d;
  }

  /// تعبير موحد للوسوم النظامية الداخلية التي يجب إخفاؤها عند العرض والمشاركة والطباعة فقط.
  static final RegExp internalTagsRx = RegExp(
    r'\[(?:#(?:sale_pay|pur_pay|pur|ret)|PURCHASE_PAID|PURCHASE_MODE|ORIG_TX|PAY_CHANNEL|TRANSFER_TO|TRANSFER_RATE):[^\]]*\]',
  );

  /// يزيل كافة الوسوم الداخلية للعرض والطباعة والمشاركة دون تعديل السجل المخزّن.
  static String stripInternalTags(String raw) {
    if (raw.isEmpty) return '';
    final cleanedLines = <String>[];
    for (final line in raw.split('\n')) {
      final cleaned = line
          .replaceAll(internalTagsRx, ' ')
          .replaceAll(RegExp(r'[ \t]{2,}'), ' ')
          .trim();
      if (cleaned.isNotEmpty) {
        cleanedLines.add(cleaned);
      }
    }
    return cleanedLines.join('\n').trim();
  }
}

/// فواصل آلاف حيّة أثناء الكتابة في حقول المبالغ: 1000000 → 1,000,000
/// يحافظ على موضع المؤشر ويقبل الأرقام العربية (تُحوَّل للإنجليزية فوراً).
class ThousandsFormatter extends TextInputFormatter {
  const ThousandsFormatter();

  static final _grouper = NumberFormat('#,##0', 'en');

  /// إزالة الفواصل قبل التحليل — قيمة الحقل النقية.
  static String strip(String s) => s.replaceAll(',', '');

  @override
  TextEditingValue formatEditUpdate(
      TextEditingValue oldValue, TextEditingValue newValue) {
    var text = newValue.text;
    // أرقام عربية/فارسية → إنجليزية.
    const ar = '٠١٢٣٤٥٦٧٨٩';
    const fa = '۰۱۲۳۴۵۶۷۸۹';
    for (var i = 0; i < 10; i++) {
      text = text.replaceAll(ar[i], '$i').replaceAll(fa[i], '$i');
    }
    text = text.replaceAll('٫', '.').replaceAll('٬', '');
    // تجاهل أي محارف غير رقمية عدا النقطة العشرية الأولى.
    final raw = strip(text);
    if (raw.isEmpty) return newValue.copyWith(text: '');
    if (!RegExp(r'^\d*\.?\d*$').hasMatch(raw)) return oldValue;
    final dot = raw.indexOf('.');
    final intPart = dot < 0 ? raw : raw.substring(0, dot);
    final decPart = dot < 0 ? '' : raw.substring(dot);
    String groupedInt = '';
    if (intPart.isNotEmpty) {
      final parsedInt = int.tryParse(intPart);
      if (parsedInt != null) {
        groupedInt = _grouper.format(parsedInt);
      } else {
        final bigInt = BigInt.tryParse(intPart);
        if (bigInt == null) return oldValue;
        groupedInt = bigInt.toString().replaceAllMapped(
              RegExp(r'\B(?=(\d{3})+(?!\d))'),
              (_) => ',',
            );
      }
    }
    final out = '$groupedInt$decPart';
    return TextEditingValue(
      text: out,
      selection: TextSelection.collapsed(offset: out.length),
    );
  }
}
