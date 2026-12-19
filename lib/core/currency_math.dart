import 'accounting.dart';
import 'format.dart';

/// محرك موحّد لتحويل العملات يفرّق صراحةً بين:
/// - `baseRate`: قيمة وحدة واحدة من العملة مقابل العملة الأساسية للمنشأة.
/// - `pairRate`: معامل التحويل المباشر من العملة المصدر إلى العملة الوجهة
///   (مثال: 1 USD = 3.75 SAR ⇒ pairRate = 3.75).
class CurrencyMath {
  CurrencyMath._();

  static double safeRate(double? rate, {double fallback = 1.0}) {
    if (rate != null && rate.isFinite && rate > 0) return rate;
    return (fallback.isFinite && fallback > 0) ? fallback : 1.0;
  }

  static double resolveBaseRate(
    String code,
    Map<String, double> baseRates, {
    double? txBaseRate,
  }) {
    final norm = code.trim().toUpperCase();
    if (txBaseRate != null &&
        txBaseRate.isFinite &&
        txBaseRate > 0 &&
        txBaseRate != 1.0) {
      return txBaseRate;
    }
    return safeRate(baseRates[norm]);
  }

  /// تحويل مباشر بمعامل الزوج (`pairRate`): مثال 100 USD × 3.75 = 375 SAR.
  static double convertWithPairRate(
    double amount, {
    required double pairRate,
    int? targetDecimals,
  }) {
    if (!amount.isFinite) return 0.0;
    final r = safeRate(pairRate);
    final raw = amount * r;
    if (targetDecimals != null) {
      return Fmt.roundMoney(raw, targetDecimals);
    }
    return raw;
  }

  /// تحويل عبر أسعار الأساس (`baseRate`) للعملتين المصدر والوجهة.
  static double convertWithBaseRate(
    double amount, {
    required String fromCurrency,
    required String toCurrency,
    required Map<String, double> baseRates,
    double? fromBaseRateOverride,
    double? toBaseRateOverride,
    int? targetDecimals,
  }) {
    if (!amount.isFinite) return 0.0;
    final fromCode = fromCurrency.trim().toUpperCase();
    final toCode = toCurrency.trim().toUpperCase();
    if (fromCode.isEmpty || toCode.isEmpty || fromCode == toCode) {
      return targetDecimals != null
          ? Fmt.roundMoney(amount, targetDecimals)
          : amount;
    }
    final rFrom = resolveBaseRate(
      fromCode,
      baseRates,
      txBaseRate: fromBaseRateOverride,
    );
    final rTo = resolveBaseRate(
      toCode,
      baseRates,
      txBaseRate: toBaseRateOverride,
    );
    final raw = (amount * rFrom) / rTo;
    if (targetDecimals != null) {
      return Fmt.roundMoney(raw, targetDecimals);
    }
    return raw;
  }

  /// استرجاع عدد المنازل العشرية لعملة معيّنة من القائمة المحمّلة أو الافتراضية.
  static int decimalsOfCurrency(
    String code, {
    List<CurrencyDef>? currencies,
    int fallback = 2,
  }) {
    final norm = code.trim().toUpperCase();
    if (currencies != null) {
      for (final c in currencies) {
        if (c.code.trim().toUpperCase() == norm) return c.decimal;
      }
    }
    for (final c in kPresetCurrencies) {
      if (c.code.trim().toUpperCase() == norm) return c.decimal;
    }
    for (final c in kDefaultCurrencies) {
      if (c.code.trim().toUpperCase() == norm) return c.decimal;
    }
    return fallback;
  }
}
