import 'format.dart';
import 'models.dart';

/// نتيجة حساب بنود وصافي قيمة مرتجع المبيعات بعد توزيع خصم الفاتورة نسبياً.
class SalesReturnComputation {
  final double discountRatio;
  final double originalGrossTotal;
  final double remainingNetAmount;
  final double returnAmount;
  final List<InvoiceLine> adjustedLines;

  const SalesReturnComputation({
    required this.discountRatio,
    required this.originalGrossTotal,
    required this.remainingNetAmount,
    required this.returnAmount,
    required this.adjustedLines,
  });

  bool get hasInvoiceDiscount => discountRatio < 1.0 - 1e-6;
}

/// حسابات توزيع خصم الفاتورة على بنود المرتجع وضبط السقف الصافي القابل للاسترداد.
class SalesReturnMath {
  /// نسبة الصافي الفعلي للفاتورة بعد الخصم إلى إجمالي البنود الخام قبل الخصم.
  /// إذا لم يكن هناك خصم على الفاتورة تعود `1.0`.
  static double invoiceNetRatio({
    required double invoiceNetAmount,
    required List<InvoiceLine> originalLines,
  }) {
    if (originalLines.isEmpty || invoiceNetAmount <= 0) return 1.0;
    final grossTotal =
        originalLines.fold<double>(0.0, (s, l) => s + l.total);
    if (grossTotal <= 1e-6) return 1.0;
    if (grossTotal > invoiceNetAmount + 1e-6) {
      return (invoiceNetAmount / grossTotal).clamp(0.0, 1.0);
    }
    return 1.0;
  }

  /// إيجاد السطر الأصلي المطابق لبند المرتجع (بالمعرّف والوحدة ثم بالمعرّف ثم بالاسم).
  static InvoiceLine? matchOriginalLine(
    InvoiceLine target,
    List<InvoiceLine> originalLines,
  ) {
    if (target.itemId != null) {
      for (final o in originalLines) {
        if (o.itemId == target.itemId &&
            (o.normalizedUnitFactor - target.normalizedUnitFactor).abs() <=
                1e-6) {
          return o;
        }
      }
      for (final o in originalLines) {
        if (o.itemId == target.itemId) return o;
      }
    }
    final nameKey = target.name.trim().toLowerCase();
    if (nameKey.isNotEmpty) {
      for (final o in originalLines) {
        if (o.name.trim().toLowerCase() == nameKey) return o;
      }
    }
    return null;
  }

  /// يحسب صافي سعر الوحدة في الفاتورة الأصلية بعد توزيع خصم الفاتورة نسبياً.
  static double netUnitPriceForLine({
    required InvoiceLine originalLine,
    required double discountRatio,
    double? targetUnitFactor,
  }) {
    final rawUnit = originalLine.quantity > 0
        ? originalLine.total / originalLine.quantity
        : originalLine.unitPrice;
    final baseUnit = rawUnit / originalLine.normalizedUnitFactor;
    final factor =
        (targetUnitFactor != null && targetUnitFactor > 0)
            ? targetUnitFactor
            : originalLine.normalizedUnitFactor;
    return baseUnit * factor * discountRatio;
  }

  /// يحسب البنود المعدّلة بصافي ما بعد الخصم والمبلغ الصافي النهائي للمرتجع،
  /// مع معالجة فروقات التقريب عند إرجاع كافة المتبقي من الفاتورة.
  static SalesReturnComputation resolve({
    required double invoiceNetAmount,
    required double prevReturnedAmount,
    required List<InvoiceLine> originalLines,
    required List<InvoiceLine> requestedLines,
    required int decimals,
    required bool isReturningAllRemaining,
  }) {
    final grossTotal =
        originalLines.fold<double>(0.0, (s, l) => s + l.total);
    final ratio = invoiceNetRatio(
      invoiceNetAmount: invoiceNetAmount,
      originalLines: originalLines,
    );
    final hasDiscount = ratio < 1.0 - 1e-6;
    final remainingNet = Fmt.roundMoney(
      (invoiceNetAmount - prevReturnedAmount).clamp(0.0, double.infinity),
      decimals,
    );

    final adjusted = <InvoiceLine>[];
    var rawAdjustedSum = 0.0;
    var anyExceededOriginalUnit = false;

    for (final line in requestedLines) {
      final matched = matchOriginalLine(line, originalLines);
      var effectiveUnit = line.unitPrice;

      if (matched != null) {
        final origUnit = netUnitPriceForLine(
          originalLine: matched,
          discountRatio: 1.0,
          targetUnitFactor: line.normalizedUnitFactor,
        );
        final netUnit = origUnit * ratio;

        if (effectiveUnit <= 0) {
          effectiveUnit = netUnit;
        } else if (hasDiscount &&
            effectiveUnit > netUnit + 1e-4 &&
            effectiveUnit <= origUnit + 1e-4) {
          // المرسل مرّر السعر الخام قبل الخصم؛ نطبّق نسبة صافي الفاتورة تلقائياً
          effectiveUnit = netUnit;
        } else if (effectiveUnit > origUnit + 1e-4) {
          anyExceededOriginalUnit = true;
        }
      }

      final lineTotal = effectiveUnit * line.quantity;
      rawAdjustedSum += lineTotal;
      adjusted.add(
        InvoiceLine(
          itemId: line.itemId,
          name: line.name,
          unit: line.unit,
          quantity: line.quantity,
          unitPrice: effectiveUnit,
          total: Fmt.roundMoney(lineTotal, decimals),
          costPrice: line.costPrice,
          costCurrency: line.costCurrency,
          unitFactor: line.normalizedUnitFactor,
        ),
      );
    }

    var returnAmount = Fmt.roundMoney(rawAdjustedSum, decimals);
    final roundingUnit = decimals <= 0 ? 1.0 : (1.0 / _pow10(decimals));
    final roundingSlack =
        requestedLines.length * roundingUnit + 1e-4;

    if (isReturningAllRemaining &&
        !anyExceededOriginalUnit &&
        remainingNet > 0 &&
        (returnAmount - remainingNet).abs() <= roundingSlack) {
      returnAmount = remainingNet;
    }

    return SalesReturnComputation(
      discountRatio: ratio,
      originalGrossTotal: grossTotal,
      remainingNetAmount: remainingNet,
      returnAmount: returnAmount,
      adjustedLines: adjusted,
    );
  }

  static double _pow10(int n) {
    var r = 1.0;
    for (var i = 0; i < n; i++) {
      r *= 10.0;
    }
    return r;
  }
}
