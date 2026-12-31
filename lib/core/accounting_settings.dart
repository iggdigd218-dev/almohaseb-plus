/// مفاتيح ومساعدات إعدادات الفواتير والمحاسبة المشتركة (PR-D).
///
/// جميع المفاتيح الجديدة تُحفظ وتُزامن عبر `repo.setSyncedSetting(key, value)`
/// دون أي تغيير على مخطط SQLite لضمان التوافق العكسي الكامل مع الأجهزة الأقدم.
library;

import 'dart:math' as math;

// ─── مفاتيح الفواتير والبيع (جديدة) ──────────────────────────────────────
const String kSettingInvoicePrefix = 'invoice.prefix';
const String kSettingInvoiceStartNumber = 'invoice.startNumber';
const String kSettingInvoiceYearlyReset = 'invoice.yearlyReset';
const String kSettingInvoiceLastYear = 'invoice.lastYear';

const String kSettingTaxEnabled = 'tax.enabled';
const String kSettingTaxDefaultRate = 'tax.defaultRate';
const String kSettingTaxRegistrationNo = 'tax.registrationNo';

const String kSettingPrintPaperSize = 'print.paperSize';
const String kSettingPrintAutoAfterSale = 'print.autoAfterSale';

const String kSettingPosMaxCashierDiscountPct = 'pos.maxCashierDiscountPct';

// ─── مفاتيح المحاسبة العامة (جديدة) ──────────────────────────────────────
const String kSettingDefaultWarehouseId = 'accounting.defaultWarehouseId';
const String kSettingDefaultCashboxId = 'accounting.defaultCashboxId';
const String kSettingAccountingDecimalPlaces = 'accounting.decimalPlaces';
const String kSettingAccountingRoundingMode = 'accounting.roundingMode';
const String kSettingFiscalYearStartMonth = 'accounting.fiscalYearStartMonth';
const String kSettingOverdueDebtDays = 'accounting.overdueDebtDays';

// ─── مفاتيح قائمة يُعاد استخدامها دون تكرار ─────────────────────────────
const String kSettingVoucherFooter = 'voucherFooter';
const String kSettingPosMasterPin = 'pos.master_pin';
const String kSettingDefaultCurrency = 'defaultCurrency';
const String kSettingLegacyDefaultWarehouseId = 'warehouse.defaultId';

/// مقاسات ورق الطباعة المدعومة.
const List<String> kPrintPaperSizes = <String>['80mm', '58mm', 'A4'];

/// أنماط التقريب المالي المدعومة.
const List<String> kRoundingModes = <String>['nearest', 'ceil', 'floor'];

/// أسماء الشهور لبداية السنة المالية (1..12).
const Map<int, String> kFiscalMonthNamesAr = <int, String>{
  1: 'يناير',
  2: 'فبراير',
  3: 'مارس',
  4: 'أبريل',
  5: 'مايو',
  6: 'يونيو',
  7: 'يوليو',
  8: 'أغسطس',
  9: 'سبتمبر',
  10: 'أكتوبر',
  11: 'نوفمبر',
  12: 'ديسمبر',
};

const Map<int, String> kFiscalMonthNamesEn = <int, String>{
  1: 'January',
  2: 'February',
  3: 'March',
  4: 'April',
  5: 'May',
  6: 'June',
  7: 'July',
  8: 'August',
  9: 'September',
  10: 'October',
  11: 'November',
  12: 'December',
};

String fiscalMonthName(int month, {bool isEn = false}) => isEn
    ? (kFiscalMonthNamesEn[month] ?? 'January')
    : (kFiscalMonthNamesAr[month] ?? 'يناير');

/// تسمية موجزة لنمط التقريب.
String roundingModeLabelAr(String mode, {bool isEn = false}) {
  switch (normalizeRoundingMode(mode)) {
    case 'ceil':
      return isEn ? 'Round Up (Ceil)' : 'تقريب للأعلى';
    case 'floor':
      return isEn ? 'Round Down (Floor)' : 'تقريب للأسفل';
    default:
      return isEn ? 'Nearest Value' : 'لأقرب قيمة';
  }
}

/// تسمية مقاس ورق الطباعة.
String paperSizeLabelAr(String size, {bool isEn = false}) {
  switch (normalizePaperSize(size)) {
    case '58mm':
      return isEn ? 'Thermal 58mm' : 'حراري 58mm';
    case 'A4':
      return isEn ? 'A4 Paper' : 'ورق A4';
    default:
      return isEn ? 'Thermal 80mm' : 'حراري 80mm';
  }
}

String normalizePaperSize(String? raw) {
  final v = (raw ?? '').trim();
  if (v == '58mm') return '58mm';
  if (v.toUpperCase() == 'A4') return 'A4';
  return '80mm';
}

String normalizeRoundingMode(String? raw) {
  final v = (raw ?? '').trim().toLowerCase();
  if (v == 'ceil' || v == 'floor') return v;
  return 'nearest';
}

String sanitizeInvoicePrefix(String? raw) {
  final cleaned = (raw ?? '')
      .trim()
      .toUpperCase()
      .replaceAll(RegExp(r'[^A-Z0-9\-_]'), '');
  if (cleaned.length > 12) return cleaned.substring(0, 12);
  return cleaned;
}

int parseInvoiceStartNumber(String? raw) {
  final n = int.tryParse((raw ?? '').trim());
  if (n == null || n < 1) return 1;
  return n;
}

double parseTaxRatePct(String? raw) {
  final n = double.tryParse((raw ?? '').trim().replaceAll(',', '.'));
  if (n == null || !n.isFinite) return 0.0;
  return n.clamp(0.0, 100.0);
}

double parseMaxCashierDiscountPct(String? raw) {
  final text = (raw ?? '').trim().replaceAll(',', '.');
  if (text.isEmpty) return 100.0;
  final n = double.tryParse(text);
  if (n == null || !n.isFinite) return 100.0;
  return n.clamp(0.0, 100.0);
}

int parseDecimalPlaces(String? raw, {int fallback = 2}) {
  final n = int.tryParse((raw ?? '').trim());
  if (n == null) return fallback.clamp(0, 3);
  return n.clamp(0, 3);
}

int parseFiscalYearStartMonth(String? raw) {
  final n = int.tryParse((raw ?? '').trim());
  if (n == null || n < 1 || n > 12) return 1;
  return n;
}

int parseOverdueDebtDays(String? raw) {
  final n = int.tryParse((raw ?? '').trim());
  if (n == null || n < 0) return 30;
  return n;
}

int? parseOptionalPositiveId(String? raw) {
  final n = int.tryParse((raw ?? '').trim());
  if (n == null || n <= 0) return null;
  return n;
}

/// تقريب مبلغ مالي وفق عدد المنازل وأسلوب التقريب (`nearest | ceil | floor`).
///
/// يحمي من القيم غير المنتهية (NaN/Infinity) ومن ضجيج الفاصلة العائمة مثل `0.1 + 0.2`.
double roundMoneyWithMode(
  double value,
  int decimals, {
  String mode = 'nearest',
}) {
  if (!value.isFinite) return 0.0;
  final d = decimals.clamp(0, 6);
  final factor = math.pow(10, d).toDouble();
  final scaled = value * factor;
  // تسامح طفيف ضد ضجيج التمثيل الثنائي قبل ceil/floor.
  const eps = 1e-9;
  final normalized = normalizeRoundingMode(mode);
  final double roundedScaled;
  switch (normalized) {
    case 'ceil':
      roundedScaled = scaled >= 0
          ? (scaled - eps).ceilToDouble()
          : (scaled + eps).ceilToDouble();
      break;
    case 'floor':
      roundedScaled = scaled >= 0
          ? (scaled + eps).floorToDouble()
          : (scaled - eps).floorToDouble();
      break;
    default:
      return double.parse(value.toStringAsFixed(d));
  }
  final out = roundedScaled / factor;
  return out == 0 ? 0.0 : double.parse(out.toStringAsFixed(d));
}

/// احتساب قيمة الضريبة بشكل محايد تماماً (0.0) عند تعطيل الضريبة أو كون النسبة صفراً.
double computeTaxAmount({
  required double baseAmount,
  required bool enabled,
  required double ratePct,
  int decimals = 2,
  String roundingMode = 'nearest',
}) {
  if (!enabled || !baseAmount.isFinite || baseAmount <= 0) return 0.0;
  final clampedRate = ratePct.isFinite ? ratePct.clamp(0.0, 100.0) : 0.0;
  if (clampedRate <= 0) return 0.0;
  return roundMoneyWithMode(
    baseAmount * clampedRate / 100.0,
    decimals,
    mode: roundingMode,
  );
}

/// هل يتجاوز خصم الكاشير السقف المسموح به بدون رمز مشرف؟
bool exceedsCashierDiscountCap({
  required double discountPct,
  required double maxCapPct,
}) {
  if (!discountPct.isFinite || discountPct <= 0) return false;
  final cap = maxCapPct.isFinite ? maxCapPct.clamp(0.0, 100.0) : 100.0;
  if (cap >= 100.0) return false;
  return discountPct > cap + 0.0001;
}

/// تنسيق رقم الفاتورة الجديدة دون التأثير على أي أرقام تاريخية محفوظة مسبقاً.
///
/// يراعي بادئة الجهاز في المجموعات حتى لا تتصادم فواتير جهازين أنشئتا بالتوازي.
String formatInvoiceNumber({
  required int seq,
  String invoicePrefix = '',
  String devicePrefix = '',
  bool yearlyReset = false,
  int? year,
  bool inGroup = false,
}) {
  final safeSeq = seq < 1 ? 1 : seq;
  final cleanInv = sanitizeInvoicePrefix(invoicePrefix);
  final cleanDev = devicePrefix.trim().toUpperCase().replaceAll(RegExp(r'[^A-Z0-9]'), '');

  // لا توجد بادئة فاتورة ولا تصفير سنوي ولا مجموعة → نحافظ على السلوك السابق حرفياً.
  if (cleanInv.isEmpty && !yearlyReset && !inGroup && cleanDev.isEmpty) {
    return '$safeSeq';
  }

  final padded = '$safeSeq'.padLeft(5, '0');
  final yearPart = (yearlyReset && year != null) ? '$year-' : '';

  if (inGroup || cleanDev.isNotEmpty) {
    final dev = cleanDev.isEmpty ? 'A' : cleanDev;
    if (cleanInv.isEmpty) {
      return '$dev-$yearPart$padded';
    }
    final invSep = (cleanInv.endsWith('-') || cleanInv.endsWith('_'))
        ? cleanInv
        : '$cleanInv-';
    return '$dev-$invSep$yearPart$padded';
  }

  if (cleanInv.isEmpty) {
    return '$yearPart$padded';
  }
  final invSep = (cleanInv.endsWith('-') || cleanInv.endsWith('_'))
      ? cleanInv
      : '$cleanInv-';
  return '$invSep$yearPart$padded';
}

/// نموذج قراءة موحّد لجميع إعدادات الفواتير والمحاسبة من خريطة `settings`.
class AccountingSettingsConfig {
  final String invoicePrefix;
  final int invoiceStartNumber;
  final bool invoiceYearlyReset;
  final bool taxEnabled;
  final double taxDefaultRate;
  final String taxRegistrationNo;
  final String printPaperSize;
  final bool printAutoAfterSale;
  final double maxCashierDiscountPct;
  final int? defaultWarehouseId;
  final int? defaultCashboxId;
  final int decimalPlaces;
  final String roundingMode;
  final int fiscalYearStartMonth;
  final int overdueDebtDays;
  final String voucherFooter;
  final bool hasPosMasterPin;

  const AccountingSettingsConfig({
    this.invoicePrefix = '',
    this.invoiceStartNumber = 1,
    this.invoiceYearlyReset = false,
    this.taxEnabled = false,
    this.taxDefaultRate = 0.0,
    this.taxRegistrationNo = '',
    this.printPaperSize = '80mm',
    this.printAutoAfterSale = false,
    this.maxCashierDiscountPct = 100.0,
    this.defaultWarehouseId,
    this.defaultCashboxId,
    this.decimalPlaces = 2,
    this.roundingMode = 'nearest',
    this.fiscalYearStartMonth = 1,
    this.overdueDebtDays = 30,
    this.voucherFooter = '',
    this.hasPosMasterPin = false,
  });

  factory AccountingSettingsConfig.fromMap(Map<String, String> st) {
    final whNew = parseOptionalPositiveId(st[kSettingDefaultWarehouseId]);
    final whOld = parseOptionalPositiveId(st[kSettingLegacyDefaultWarehouseId]);
    return AccountingSettingsConfig(
      invoicePrefix: sanitizeInvoicePrefix(st[kSettingInvoicePrefix]),
      invoiceStartNumber: parseInvoiceStartNumber(st[kSettingInvoiceStartNumber]),
      invoiceYearlyReset: st[kSettingInvoiceYearlyReset] == '1',
      taxEnabled: st[kSettingTaxEnabled] == '1',
      taxDefaultRate: parseTaxRatePct(st[kSettingTaxDefaultRate]),
      taxRegistrationNo: (st[kSettingTaxRegistrationNo] ?? '').trim(),
      printPaperSize: normalizePaperSize(st[kSettingPrintPaperSize]),
      printAutoAfterSale: st[kSettingPrintAutoAfterSale] == '1',
      maxCashierDiscountPct:
          parseMaxCashierDiscountPct(st[kSettingPosMaxCashierDiscountPct]),
      defaultWarehouseId: whNew ?? whOld,
      defaultCashboxId: parseOptionalPositiveId(st[kSettingDefaultCashboxId]),
      decimalPlaces: parseDecimalPlaces(st[kSettingAccountingDecimalPlaces]),
      roundingMode: normalizeRoundingMode(st[kSettingAccountingRoundingMode]),
      fiscalYearStartMonth:
          parseFiscalYearStartMonth(st[kSettingFiscalYearStartMonth]),
      overdueDebtDays: parseOverdueDebtDays(st[kSettingOverdueDebtDays]),
      voucherFooter: (st[kSettingVoucherFooter] ?? '').trim(),
      hasPosMasterPin: (st[kSettingPosMasterPin] ?? '').trim().isNotEmpty,
    );
  }
}
