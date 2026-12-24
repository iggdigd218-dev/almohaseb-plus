// مستند فاتورة البيع الحرارية (80مم) — وحدة مستقلة قابلة للاختبار.
//
// كانت تبنيتها داخل `pos_screen._printThermalInvoice` بـ `pw.Document()` **بلا
// أي خط**، فكانت كل فواتير البيع تخرج مربعات «▯»: الخط الافتراضي Helvetica لا
// يحمل حرفاً عربياً واحداً. نُقلت إلى هنا لسببين:
//   1. تطبيق خدمة الخطوط العربية (PdfFonts) واتجاه RTL على كل فاتورة.
//   2. إتاحة بناء المستند للاختبار الآلي (بند «اختبار إنشاء المعاينة»).
library;

import 'package:flutter/foundation.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

import 'accounting.dart';
import 'format.dart';
import 'models.dart';
import 'pdf_fonts.dart';
import 'restaurant_ops.dart';
import '../data/sync/subscription_guard.dart' show kWatermarkText;

/// ملخص إجماليات الفاتورة الحرارية الرئيسية (قابل للاختبار دون تحليل ثنائي PDF).
class ThermalInvoiceTotals {
  const ThermalInvoiceTotals({
    required this.itemsTotal,
    required this.deliveryFee,
    required this.discountDisplay,
    required this.showItemsTotalRow,
    required this.totalDue,
  });

  final double itemsTotal;
  final double deliveryFee;
  final String? discountDisplay;
  final bool showItemsTotalRow;
  final double totalDue;
}

/// حساب إجماليات الفاتورة الحرارية مع احتساب رسوم التوصيل في الخصم الاحتياطي.
ThermalInvoiceTotals computeThermalInvoiceTotals({
  required List<InvoiceLine> lines,
  required double txAmount,
  required double? rawDeliveryFee,
  required String? rawDiscountVal,
  required int currencyDecimals,
  required String currencySymbol,
}) {
  final itemsTotal = lines.fold<double>(0, (s, it) => s + it.total);
  final effectiveDeliveryFee =
      (rawDeliveryFee != null && rawDeliveryFee.isFinite && rawDeliveryFee > 0)
          ? rawDeliveryFee
          : 0.0;
  String? discountVal = rawDiscountVal;
  final expectedBeforeDiscount = itemsTotal + effectiveDeliveryFee;
  if ((discountVal == null || discountVal.isEmpty) &&
      lines.isNotEmpty &&
      expectedBeforeDiscount > txAmount + 0.009) {
    discountVal =
        '${Fmt.money(expectedBeforeDiscount - txAmount, currencyDecimals)} $currencySymbol';
  }
  final hasDiscount = discountVal != null && discountVal.isNotEmpty;
  return ThermalInvoiceTotals(
    itemsTotal: itemsTotal,
    deliveryFee: effectiveDeliveryFee,
    discountDisplay: discountVal,
    showItemsTotalRow: hasDiscount || effectiveDeliveryFee > 0,
    totalDue: txAmount,
  );
}

/// نتيجة بناء الفاتورة: المستند (للفحص) والبايتات (للطباعة/المشاركة).
class ThermalInvoiceDoc {
  const ThermalInvoiceDoc(this.document, this.bytes);

  final pw.Document document;

  /// بايتات PDF جاهزة للطباعة أو الحفظ أو المشاركة.
  final Uint8List bytes;
}

/// مهمة طباعة حرارية واحدة ضمن سلسلة الطباعة المقسمة (تذكرة قسم أو فاتورة الزبون المجمّعة).
class SplitThermalJob {
  const SplitThermalJob({
    required this.jobName,
    required this.sectionTitle,
    required this.isCustomerCopy,
    required this.lines,
    required this.bytes,
  });

  final String jobName;
  final String sectionTitle;
  final bool isCustomerCopy;
  final List<InvoiceLine> lines;
  final Uint8List bytes;
}

/// يرسم إشارة السهم الصاعد المنحني/المتعرج المستوحى من أيقونة التطبيق
/// باللون الأسود الصافي (`PdfColors.black`) بدون خلفية أو إطار، لتوافق
/// الطابعات الحرارية أحادية اللون (Monochrome Thermal Printers).
pw.Widget buildThermalArrowLogo({double size = 44}) {
  return pw.CustomPaint(
    size: PdfPoint(size, size),
    painter: (PdfGraphics canvas, PdfPoint s) {
      final w = s.x;
      final h = s.y;

      canvas
        ..setFillColor(PdfColors.black)
        ..setStrokeColor(PdfColors.black);

      // مسار جذع السهم الصاعد المنحني/المتعرج (أسفل اليسار ← قمة أولى ← انحناءة ← عنق رأس السهم)
      canvas
        ..moveTo(w * 0.14, h * 0.14)
        ..lineTo(w * 0.40, h * 0.56)
        ..lineTo(w * 0.52, h * 0.45)
        ..lineTo(w * 0.70, h * 0.73)
        ..lineTo(w * 0.79, h * 0.65)
        ..lineTo(w * 0.54, h * 0.29)
        ..lineTo(w * 0.43, h * 0.40)
        ..lineTo(w * 0.27, h * 0.14)
        ..closePath()
        ..fillPath();

      // رأس السهم المثلثي المفرغ من الوسط (مطابق لهوية أيقونة التطبيق) باللون الأسود الصافي
      canvas
        ..setLineWidth(w * 0.085)
        ..setLineJoin(PdfLineJoin.miter)
        ..moveTo(w * 0.63, h * 0.75)
        ..lineTo(w * 0.87, h * 0.87)
        ..lineTo(w * 0.86, h * 0.59)
        ..closePath()
        ..strokePath();
    },
  );
}

String _thermalQty(double q) {
  if (q == q.truncateToDouble()) {
    return q.toInt().toString();
  }
  return Fmt.money(q, 2);
}

String _resolveThermalCurrencySymbol(String rawCodeOrSymbol, String? explicitSymbol) {
  if (explicitSymbol != null && explicitSymbol.trim().isNotEmpty) {
    return PdfFonts.sanitize(explicitSymbol.trim());
  }
  final clean = rawCodeOrSymbol.trim();
  if (clean.isEmpty) return 'محلي';
  final upper = clean.toUpperCase();
  for (final c in kDefaultCurrencies) {
    if (c.code.toUpperCase() == upper) {
      return PdfFonts.sanitize(c.symbol);
    }
  }
  for (final c in kPresetCurrencies) {
    if (c.code.toUpperCase() == upper) {
      return PdfFonts.sanitize(c.symbol);
    }
  }
  return PdfFonts.sanitize(clean);
}

int _resolveThermalCurrencyDecimals(
  String rawCodeOrSymbol,
  int? explicitDecimals,
) {
  if (explicitDecimals != null) {
    return explicitDecimals < 0
        ? 0
        : (explicitDecimals > 6 ? 6 : explicitDecimals);
  }
  final upper = rawCodeOrSymbol.trim().toUpperCase();
  if (upper.isEmpty) return 0;
  for (final c in kDefaultCurrencies) {
    if (c.code.toUpperCase() == upper) return c.decimal;
  }
  for (final c in kPresetCurrencies) {
    if (c.code.toUpperCase() == upper) return c.decimal;
  }
  return 0;
}

String _replaceThermalCurrencyCode(
  String text,
  String rawCode,
  String currSymbol,
) {
  var out = text.replaceAll('YER', currSymbol);
  final code = rawCode.trim().toUpperCase();
  if (code.isNotEmpty && code != 'YER' && code != currSymbol) {
    out = out.replaceAll(code, currSymbol);
  }
  return out;
}

pw.Widget _thermalItemNameCell(
  String rawName, {
  required pw.Font boldFont,
}) {
  final parts = splitItemKitchenNote(rawName);
  if (parts.note.isEmpty) {
    return _thermalTableCell(
      parts.name,
      fontSize: 8,
      align: pw.TextAlign.right,
    );
  }
  return pw.Padding(
    padding: const pw.EdgeInsets.symmetric(horizontal: 2.5, vertical: 3),
    child: pw.Column(
      crossAxisAlignment: pw.CrossAxisAlignment.stretch,
      children: [
        pw.Text(
          PdfFonts.sanitize(parts.name),
          textAlign: pw.TextAlign.right,
          style: pw.TextStyle(
            fontSize: 8,
            font: boldFont,
            fontWeight: pw.FontWeight.bold,
          ),
        ),
        pw.SizedBox(height: 1.5),
        pw.Text(
          PdfFonts.sanitize('ملاحظة: ${parts.note}'),
          textAlign: pw.TextAlign.right,
          style: const pw.TextStyle(
            fontSize: 7,
            color: PdfColors.grey800,
          ),
        ),
      ],
    ),
  );
}

pw.Widget _thermalTableCell(
  String text, {
  pw.Font? font,
  double fontSize = 8.0,
  pw.TextAlign align = pw.TextAlign.center,
}) {
  return pw.Padding(
    padding: const pw.EdgeInsets.symmetric(horizontal: 2.5, vertical: 3),
    child: pw.Text(
      PdfFonts.sanitize(text),
      textAlign: align,
      style: pw.TextStyle(
        fontSize: fontSize,
        font: font,
        fontWeight: font != null ? pw.FontWeight.bold : pw.FontWeight.normal,
      ),
    ),
  );
}

/// يبني فاتورة حرارية 80مم بخط عربي مدمج واتجاه من اليمين إلى اليسار.
///
/// * [orgName] اسم المتجر — يظهر على جوانب أعلى الفاتورة الحرارية.
/// * [lines] سطور الأصناف (م، الصنف، الكمية، السعر، الإجمالي).
/// * [stamp] يضيف سطر الختم الصغير أسفل التذييل للحساب المقيد.
Future<ThermalInvoiceDoc> buildThermalInvoiceDocument({
  required Tx tx,
  required Account? account,
  required List<InvoiceLine> lines,
  required String orgName,
  required String orgPhone,
  required String footer,
  String orgAddress = '',
  String orgActivity = '',
  String sellerOrDevice = '',
  String logoPath = '',
  String logoBase64 = '',
  String? currencySymbol,
  int? currencyDecimals,
  bool stamp = false,
  bool isPaidSubscription = false,
  String sectionSlipTitle = '',
  bool isSectionSlip = false,
}) async {
  // (بند 2) تحميل الخط العربي قبل إنشاء المستند — مرة واحدة ومخبّأة.
  final fonts = await PdfFonts.load();

  // تطهير كافة الحقول النصية من محارف التحكم وعلامات الاتجاه غير المرئية
  final cleanOrgName = PdfFonts.sanitize(orgName.trim());
  final cleanOrgAddress = PdfFonts.sanitize(orgAddress.trim());
  final cleanOrgPhone = PdfFonts.sanitize(orgPhone.trim());
  final cleanSectionSlipTitle = PdfFonts.sanitize(sectionSlipTitle.trim());
  final cleanRef = PdfFonts.sanitize(
    tx.reference
        .trim()
        .replaceFirst(RegExp(r'^#+'), '')
        .replaceFirst(RegExp(r'#+$'), '')
        .trim(),
  );
  final currSymbol =
      _resolveThermalCurrencySymbol(tx.currency, currencySymbol);
  final currDecimals =
      _resolveThermalCurrencyDecimals(tx.currency, currencyDecimals);
  final cleanAccountName = PdfFonts.sanitize(tx.resolvedPartyName(account));
  final cleanSeller = PdfFonts.sanitize(sellerOrDevice.trim());
  final rawFooter = PdfFonts.sanitize(footer.trim());
  final cleanFooter = (rawFooter.isEmpty ||
          rawFooter.contains('شكراً لتعاملكم') ||
          rawFooter.contains('شكراً لزيارتكم'))
      ? 'سند آلي لا يحتاج إلى ختم أو توقيع'
      : rawFooter;

  // استخراج تفاصيل البيع الجزئي والخصم وبيانات طلب المطعم إن وُجدت في ملاحظات الفاتورة
  final restaurantMeta = parseRestaurantOrderMeta(tx.notes);
  final int? dailyOrderNo = restaurantMeta.dailyOrderNo;
  final double? deliveryFee = restaurantMeta.deliveryFee;
  final String? deliveryInfo = restaurantMeta.deliveryInfo != null &&
          restaurantMeta.deliveryInfo!.trim().isNotEmpty
      ? PdfFonts.sanitize(restaurantMeta.deliveryInfo!.trim())
      : null;
  String? paidVal;
  String? remainVal;
  String? discountVal;
  String? orderTypeVal = restaurantMeta.orderTypeLabel != null &&
          restaurantMeta.orderTypeLabel!.trim().isNotEmpty
      ? PdfFonts.sanitize(restaurantMeta.orderTypeLabel!.trim())
      : null;
  String? paymentMethodVal;
  for (final l in tx.notes.split('\n')) {
    final t = Fmt.stripInternalTags(l);
    if (t.isEmpty) continue;
    if (t.startsWith('المبلغ المدفوع:')) {
      paidVal = PdfFonts.sanitize(
          t.substring('المبلغ المدفوع:'.length).trim());
    } else if (t.startsWith('المبلغ المتبقي:')) {
      remainVal = PdfFonts.sanitize(
          t.substring('المبلغ المتبقي:'.length).trim());
    } else if (t.startsWith('الخصم:')) {
      discountVal = PdfFonts.sanitize(
          t.substring('الخصم:'.length).trim());
    } else if (t.startsWith('نوع الطلب:')) {
      orderTypeVal = PdfFonts.sanitize(
          t.substring('نوع الطلب:'.length).trim());
    } else if (t.startsWith('طريقة الدفع:')) {
      paymentMethodVal = PdfFonts.sanitize(
          t.substring('طريقة الدفع:'.length).trim());
    }
  }

  final invoiceTotals = computeThermalInvoiceTotals(
    lines: lines,
    txAmount: tx.amount,
    rawDeliveryFee: deliveryFee,
    rawDiscountVal: discountVal,
    currencyDecimals: currDecimals,
    currencySymbol: currSymbol,
  );
  final itemsTotal = invoiceTotals.itemsTotal;
  final effectiveDeliveryFee = invoiceTotals.deliveryFee;
  final resolvedDiscountVal = invoiceTotals.discountDisplay;

  final dateStr =
      '${Fmt.date(tx.date)} ${tx.date.hour.toString().padLeft(2, '0')}:${tx.date.minute.toString().padLeft(2, '0')}';

  final doc = pw.Document(
    // (بند 3) تعيين الخط في ثيم المستند: يورّثه لكل النصوص تلقائياً.
    theme: fonts.theme,
  );

  doc.addPage(
    pw.Page(
      pageTheme: pw.PageTheme(
        pageFormat: const PdfPageFormat(
          80 * PdfPageFormat.mm,
          double.infinity,
          marginAll: 3.5 * PdfPageFormat.mm,
        ),
        // (بند 4) اتجاه RTL على مستوى الصفحة: يضبط ترتيب الأحرف والأرقام
        // واتجاه الأعمدة في كل سطر، وليس فقط محاذاة النص.
        textDirection: pw.TextDirection.rtl,
        theme: fonts.theme,
      ),
      build: (pw.Context context) {
        return PdfFonts.rtl(
          child: pw.Column(
            crossAxisAlignment: pw.CrossAxisAlignment.stretch,
            children: [
              // 1) ترويسة الفاتورة الحرارية: شعار وهوية النظام في المنتصف، وبيانات المنشأة موزعة بتوازن على الجانبين (بدون عرض نوع النشاط التجاري)
              pw.Row(
                crossAxisAlignment: pw.CrossAxisAlignment.start,
                children: [
                  // الجانب الأيمن: اسم المنشأة وعنوانها أسفله مباشرة
                  pw.Expanded(
                    flex: 3,
                    child: pw.Column(
                      crossAxisAlignment: pw.CrossAxisAlignment.start,
                      children: [
                        if (cleanOrgName.isNotEmpty)
                          pw.Text(
                            cleanOrgName,
                            textAlign: pw.TextAlign.right,
                            style: pw.TextStyle(
                              fontSize: 9.5,
                              font: fonts.bold,
                              fontWeight: pw.FontWeight.bold,
                            ),
                          ),
                        if (cleanOrgAddress.isNotEmpty) ...[
                          pw.SizedBox(height: 1.5),
                          pw.Text(
                            cleanOrgAddress,
                            textAlign: pw.TextAlign.right,
                            style: const pw.TextStyle(fontSize: 7.5),
                          ),
                        ],
                      ],
                    ),
                  ),
                  pw.SizedBox(width: 4),
                  // الوسط تماماً: أيقونة السهم الأسود + المحاسب + الرقم بخط أصغر + اليمن/صنعاء
                  pw.Expanded(
                    flex: 4,
                    child: pw.Column(
                      crossAxisAlignment: pw.CrossAxisAlignment.center,
                      children: [
                        pw.Container(
                          width: 34,
                          height: 34,
                          decoration: pw.BoxDecoration(
                            shape: pw.BoxShape.circle,
                            color: PdfColors.white,
                            border: pw.Border.all(
                              color: PdfColors.black,
                              width: 0.8,
                            ),
                          ),
                          child: pw.Center(
                            child: buildThermalArrowLogo(size: 24),
                          ),
                        ),
                        pw.SizedBox(height: 2),
                        pw.Text(
                          'المحاسب',
                          textAlign: pw.TextAlign.center,
                          style: pw.TextStyle(
                            fontSize: 8.5,
                            font: fonts.bold,
                            fontWeight: pw.FontWeight.bold,
                          ),
                        ),
                        if (!isPaidSubscription)
                          pw.Directionality(
                            textDirection: pw.TextDirection.ltr,
                            child: pw.Text(
                              '+967774190040',
                              textAlign: pw.TextAlign.center,
                              style: const pw.TextStyle(fontSize: 7.0),
                            ),
                          ),
                        pw.Text(
                          'اليمن/صنعاء',
                          textAlign: pw.TextAlign.center,
                          style: const pw.TextStyle(fontSize: 7.0),
                        ),
                      ],
                    ),
                  ),
                  pw.SizedBox(width: 4),
                  // الجانب الأيسر: هاتف المنشأة والتاريخ بمحاذاتين متوازنتين إلى اليسار
                  pw.Expanded(
                    flex: 3,
                    child: pw.Column(
                      crossAxisAlignment: pw.CrossAxisAlignment.end,
                      children: [
                        if (cleanOrgPhone.isNotEmpty)
                          pw.Directionality(
                            textDirection: pw.TextDirection.ltr,
                            child: pw.Text(
                              cleanOrgPhone,
                              textAlign: pw.TextAlign.left,
                              style: pw.TextStyle(
                                fontSize: 8,
                                font: fonts.bold,
                              ),
                            ),
                          ),
                        if (cleanOrgPhone.isNotEmpty) pw.SizedBox(height: 1.5),
                        pw.Text(
                          dateStr,
                          textAlign: pw.TextAlign.left,
                          style: const pw.TextStyle(fontSize: 7),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              pw.SizedBox(height: 4),
              pw.Divider(thickness: 0.8),
              if (dailyOrderNo != null && dailyOrderNo > 0) ...[
                pw.Center(
                  child: pw.Container(
                    padding: const pw.EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 3,
                    ),
                    decoration: pw.BoxDecoration(
                      color: PdfColors.grey200,
                      border: pw.Border.all(color: PdfColors.black, width: 0.9),
                      borderRadius:
                          const pw.BorderRadius.all(pw.Radius.circular(4)),
                    ),
                    child: pw.Text(
                      PdfFonts.sanitize('رقم الطلب: #$dailyOrderNo'),
                      textAlign: pw.TextAlign.center,
                      style: pw.TextStyle(
                        fontSize: 11.5,
                        font: fonts.bold,
                        fontWeight: pw.FontWeight.bold,
                      ),
                    ),
                  ),
                ),
                pw.SizedBox(height: 3),
              ],
              // 2) نوع الفاتورة والرقم المرجعي (بدون تكرار (مدفوع نقداً) وبدون #)
              pw.Row(
                mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                children: [
                  pw.Text(
                    PdfFonts.sanitize(
                      paymentMethodVal != null && paymentMethodVal.contains('إلكتروني')
                          ? paymentMethodVal
                          : (tx.type == OpType.revenue
                              ? 'فاتورة نقدية مدفوعة'
                              : 'فاتورة مبيعات'),
                    ),
                    style: pw.TextStyle(
                      fontSize: 9,
                      font: fonts.bold,
                      fontWeight: pw.FontWeight.bold,
                    ),
                  ),
                  if (cleanRef.isNotEmpty)
                    pw.Directionality(
                      textDirection: pw.TextDirection.ltr,
                      child: pw.Text(
                        cleanRef,
                        style: pw.TextStyle(
                          fontSize: 9,
                          font: fonts.bold,
                          fontWeight: pw.FontWeight.bold,
                        ),
                      ),
                    ),
                ],
              ),
              if (cleanAccountName.isNotEmpty || (orderTypeVal != null && orderTypeVal.isNotEmpty))
                pw.Row(
                  mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                  children: [
                    if (cleanAccountName.isNotEmpty)
                      pw.Text(
                        'العميل: $cleanAccountName',
                        style: const pw.TextStyle(fontSize: 8.5),
                      )
                    else
                      pw.SizedBox(),
                    if (orderTypeVal != null && orderTypeVal.isNotEmpty)
                      pw.Container(
                        padding: const pw.EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
                        decoration: pw.BoxDecoration(
                          border: pw.Border.all(color: PdfColors.black, width: 0.6),
                          borderRadius: const pw.BorderRadius.all(pw.Radius.circular(3)),
                        ),
                        child: pw.Text(
                          'الطلب: $orderTypeVal',
                          style: pw.TextStyle(
                            fontSize: 8,
                            font: fonts.bold,
                            fontWeight: pw.FontWeight.bold,
                          ),
                        ),
                      ),
                  ],
                ),
              if (deliveryInfo != null && deliveryInfo.isNotEmpty) ...[
                pw.SizedBox(height: 2),
                pw.Text(
                  PdfFonts.sanitize('بيانات التوصيل: $deliveryInfo'),
                  textAlign: pw.TextAlign.right,
                  style: const pw.TextStyle(fontSize: 8),
                ),
              ],
              if (cleanSectionSlipTitle.isNotEmpty) ...[
                pw.SizedBox(height: 3),
                pw.Container(
                  padding: const pw.EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 3,
                  ),
                  decoration: pw.BoxDecoration(
                    color: PdfColors.grey200,
                    border: pw.Border.all(color: PdfColors.black, width: 0.7),
                    borderRadius:
                        const pw.BorderRadius.all(pw.Radius.circular(3)),
                  ),
                  child: pw.Text(
                    'تذكرة قسم: $cleanSectionSlipTitle',
                    textAlign: pw.TextAlign.center,
                    style: pw.TextStyle(
                      fontSize: 9,
                      font: fonts.bold,
                      fontWeight: pw.FontWeight.bold,
                    ),
                  ),
                ),
              ],
              pw.SizedBox(height: 3),
              // 3) جدول المبيعات الفعلي المقسم بأعمدة (م، الصنف، الكمية، السعر، الإجمالي)
              if (lines.isNotEmpty)
                pw.Table(
                  border: pw.TableBorder.all(
                    color: PdfColors.grey700,
                    width: 0.5,
                  ),
                  columnWidths: const {
                    0: pw.FlexColumnWidth(1.6), // الإجمالي (أقصى اليسار في RTL)
                    1: pw.FlexColumnWidth(1.5), // السعر
                    2: pw.FlexColumnWidth(1.3), // الكمية + الوحدة
                    3: pw.FlexColumnWidth(3.0), // الصنف
                    4: pw.FlexColumnWidth(0.7), // م (أقصى اليمين في RTL)
                  },
                  children: [
                    pw.TableRow(
                      decoration: const pw.BoxDecoration(
                        color: PdfColors.grey200,
                      ),
                      children: [
                        _thermalTableCell('الإجمالي', font: fonts.bold, fontSize: 8),
                        _thermalTableCell('السعر', font: fonts.bold, fontSize: 8),
                        _thermalTableCell('الكمية', font: fonts.bold, fontSize: 8),
                        _thermalTableCell('الصنف', font: fonts.bold, fontSize: 8),
                        _thermalTableCell('م', font: fonts.bold, fontSize: 8),
                      ],
                    ),
                    for (var i = 0; i < lines.length; i++)
                      pw.TableRow(
                        children: [
                          _thermalTableCell(
                            Fmt.money(lines[i].total, currDecimals),
                            font: fonts.bold,
                            fontSize: 8,
                          ),
                          _thermalTableCell(
                            Fmt.money(lines[i].unitPrice, currDecimals),
                            fontSize: 8,
                          ),
                          _thermalTableCell(
                            lines[i].unit.trim().isNotEmpty &&
                                    (lines[i].unit.trim() != 'حبة' ||
                                        lines[i].normalizedUnitFactor > 1.0001)
                                ? '${_thermalQty(lines[i].quantity)} ${lines[i].unit.trim()}'
                                : _thermalQty(lines[i].quantity),
                            fontSize: 7.5,
                          ),
                          _thermalItemNameCell(
                            lines[i].name,
                            boldFont: fonts.bold,
                          ),
                          _thermalTableCell(
                            '${i + 1}',
                            fontSize: 7.5,
                          ),
                        ],
                      ),
                  ],
                ),
              pw.SizedBox(height: 4),
              // 4) قسم الإجماليات والخصم بعملة المنشأة المعتمدة
              if (isSectionSlip) ...[
                pw.Row(
                  mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                  children: [
                    pw.Text(
                      'إجمالي القسم:',
                      style: pw.TextStyle(
                        fontSize: 9.5,
                        font: fonts.bold,
                        fontWeight: pw.FontWeight.bold,
                      ),
                    ),
                    pw.Text(
                      '${Fmt.money(itemsTotal, currDecimals)} $currSymbol',
                      style: pw.TextStyle(
                        font: fonts.bold,
                        fontWeight: pw.FontWeight.bold,
                        fontSize: 10,
                      ),
                    ),
                  ],
                ),
              ] else ...[
                if (invoiceTotals.showItemsTotalRow)
                  pw.Row(
                    mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                    children: [
                      pw.Text(
                        'إجمالي قيمة الأصناف:',
                        style: const pw.TextStyle(fontSize: 8.5),
                      ),
                      pw.Text(
                        '${Fmt.money(itemsTotal, currDecimals)} $currSymbol',
                        style: pw.TextStyle(
                          fontSize: 8.5,
                          font: fonts.bold,
                        ),
                      ),
                    ],
                  ),
                if (resolvedDiscountVal != null &&
                    resolvedDiscountVal.isNotEmpty)
                  pw.Row(
                    mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                    children: [
                      pw.Text(
                        'الخصم:',
                        style: const pw.TextStyle(fontSize: 8.5),
                      ),
                      pw.Text(
                        resolvedDiscountVal.contains(currSymbol)
                            ? resolvedDiscountVal
                            : '$resolvedDiscountVal $currSymbol',
                        style: pw.TextStyle(
                          fontSize: 8.5,
                          font: fonts.bold,
                        ),
                      ),
                    ],
                  ),
                if (effectiveDeliveryFee > 0) ...[
                  pw.Row(
                    mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                    children: [
                      pw.Text(
                        'رسوم التوصيل:',
                        style: const pw.TextStyle(fontSize: 8.5),
                      ),
                      pw.Text(
                        '${Fmt.money(effectiveDeliveryFee, currDecimals)} $currSymbol',
                        style: pw.TextStyle(
                          fontSize: 8.5,
                          font: fonts.bold,
                        ),
                      ),
                    ],
                  ),
                ],
                pw.Row(
                  mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                  children: [
                    pw.Text(
                      'الإجمالي المطلوب:',
                      style: pw.TextStyle(
                        fontSize: 9.5,
                        font: fonts.bold,
                        fontWeight: pw.FontWeight.bold,
                      ),
                    ),
                    pw.Text(
                      '${Fmt.money(tx.amount, currDecimals)} $currSymbol',
                      style: pw.TextStyle(
                        font: fonts.bold,
                        fontWeight: pw.FontWeight.bold,
                        fontSize: 10.5,
                      ),
                    ),
                  ],
                ),
                if (paidVal != null && paidVal.isNotEmpty) ...[
                  pw.SizedBox(height: 2),
                  pw.Row(
                    mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                    children: [
                      pw.Text(
                        PdfFonts.sanitize('المبلغ المدفوع مقدماً:'),
                        style: const pw.TextStyle(fontSize: 8.5),
                      ),
                      pw.Text(
                        _replaceThermalCurrencyCode(paidVal, tx.currency, currSymbol),
                        style: pw.TextStyle(
                          font: fonts.bold,
                          fontSize: 8.5,
                        ),
                      ),
                    ],
                  ),
                ],
                if (remainVal != null && remainVal.isNotEmpty) ...[
                  pw.SizedBox(height: 2),
                  pw.Row(
                    mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                    children: [
                      pw.Text(
                        'المبلغ المتبقي (آجل):',
                        style: const pw.TextStyle(fontSize: 8.5),
                      ),
                      pw.Text(
                        _replaceThermalCurrencyCode(remainVal, tx.currency, currSymbol),
                        style: pw.TextStyle(
                          font: fonts.bold,
                          fontSize: 8.5,
                        ),
                      ),
                    ],
                  ),
                ] else if (tx.type == OpType.revenue) ...[
                  pw.SizedBox(height: 2),
                  pw.Row(
                    mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                    children: [
                      pw.Text(
                        'المتبقي:',
                        style: const pw.TextStyle(fontSize: 8.5),
                      ),
                      pw.Text(
                        '${Fmt.money(0, currDecimals)} $currSymbol',
                        style: pw.TextStyle(
                          font: fonts.bold,
                          fontSize: 8.5,
                        ),
                      ),
                    ],
                  ),
                ],
              ],
              pw.SizedBox(height: 4),
              pw.Divider(thickness: 0.5),
              // 5) التذييل النظيف (بدون رقم هاتف مكرر وبدون عبارة الشكر)
              pw.Row(
                mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                crossAxisAlignment: pw.CrossAxisAlignment.center,
                children: [
                  if (cleanSeller.isNotEmpty) ...[
                    pw.Text(
                      'الموظف: $cleanSeller',
                      textAlign: pw.TextAlign.right,
                      style: pw.TextStyle(
                        fontSize: 8,
                        font: fonts.bold,
                        fontWeight: pw.FontWeight.bold,
                      ),
                    ),
                    pw.SizedBox(width: 8),
                  ],
                  pw.Expanded(
                    child: pw.Text(
                      cleanFooter,
                      style: const pw.TextStyle(fontSize: 7.5),
                      textAlign: cleanSeller.isNotEmpty
                          ? pw.TextAlign.left
                          : pw.TextAlign.center,
                    ),
                  ),
                ],
              ),
              if (stamp) ...[
                pw.SizedBox(height: 3),
                pw.Text(
                  PdfFonts.sanitize(kWatermarkText),
                  style: const pw.TextStyle(
                    fontSize: 6.5,
                    color: PdfColors.grey600,
                  ),
                  textAlign: pw.TextAlign.center,
                ),
              ],
            ],
          ),
        );
      },
    ),
  );

  return ThermalInvoiceDoc(doc, await doc.save());
}

/// بايتات PDF لفاتورة حرارية جاهزة للطباعة/المشاركة.
Future<Uint8List> buildThermalInvoicePdf({
  required Tx tx,
  required Account? account,
  required List<InvoiceLine> lines,
  required String orgName,
  required String orgPhone,
  required String footer,
  String orgAddress = '',
  String orgActivity = '',
  String sellerOrDevice = '',
  String logoPath = '',
  String logoBase64 = '',
  String? currencySymbol,
  int? currencyDecimals,
  bool stamp = false,
  bool isPaidSubscription = false,
  String sectionSlipTitle = '',
  bool isSectionSlip = false,
}) async =>
    (await buildThermalInvoiceDocument(
      tx: tx,
      account: account,
      lines: lines,
      orgName: orgName,
      orgPhone: orgPhone,
      footer: footer,
      orgAddress: orgAddress,
      orgActivity: orgActivity,
      sellerOrDevice: sellerOrDevice,
      logoPath: logoPath,
      logoBase64: logoBase64,
      currencySymbol: currencySymbol,
      currencyDecimals: currencyDecimals,
      stamp: stamp,
      isPaidSubscription: isPaidSubscription,
      sectionSlipTitle: sectionSlipTitle,
      isSectionSlip: isSectionSlip,
    ))
        .bytes;

/// يبني سلسلة مهام الطباعة الحرارية لنشاط المأكولات والمطاعم:
/// عند وجود أصناف من قسمين فأكثر وتفعيل خيار التقسيم، يُنشئ تذكرة مستقلة
/// لكل قسم بالإضافة إلى فاتورة الزبون المجمّعة بترتيب تسلسلي قابل للضبط
/// (`sections_first` أو `customer_first`)، دون أي تعديل على المخزون أو القيد المالي.
Future<List<SplitThermalJob>> buildSplitThermalPrintJobs({
  required Tx tx,
  required Account? account,
  required List<InvoiceLine> lines,
  required Map<int, Item> itemsById,
  required Map<int, ItemCategory> categoriesById,
  required Map<int, Section> sectionsById,
  required bool splitEnabled,
  required String splitOrder,
  required String orgName,
  required String orgPhone,
  required String footer,
  String orgAddress = '',
  String orgActivity = '',
  String sellerOrDevice = '',
  String logoPath = '',
  String logoBase64 = '',
  String? currencySymbol,
  int? currencyDecimals,
  bool stamp = false,
  bool isPaidSubscription = false,
}) async {
  final refSlug = PdfFonts.sanitize(tx.reference.trim());
  final cleanRef = refSlug.isEmpty ? 'receipt' : refSlug;

  final customerBytes = await buildThermalInvoicePdf(
    tx: tx,
    account: account,
    lines: lines,
    orgName: orgName,
    orgPhone: orgPhone,
    orgActivity: orgActivity,
    footer: footer,
    orgAddress: orgAddress,
    sellerOrDevice: sellerOrDevice,
    logoPath: logoPath,
    logoBase64: logoBase64,
    currencySymbol: currencySymbol,
    currencyDecimals: currencyDecimals,
    stamp: stamp,
    isPaidSubscription: isPaidSubscription,
  );
  final customerJob = SplitThermalJob(
    jobName: 'invoice-$cleanRef.pdf',
    sectionTitle: 'فاتورة الزبون',
    isCustomerCopy: true,
    lines: lines,
    bytes: customerBytes,
  );

  if (!splitEnabled || lines.isEmpty) {
    return <SplitThermalJob>[customerJob];
  }

  final grouped = <String, List<InvoiceLine>>{};
  for (final line in lines) {
    final item = line.itemId != null ? itemsById[line.itemId!] : null;
    final cat = item?.categoryId != null ? categoriesById[item!.categoryId!] : null;
    final secId = item?.sectionId ?? cat?.sectionId;
    final sec = (secId != null && secId > 0) ? sectionsById[secId] : null;
    final secName = (sec != null && sec.name.trim().isNotEmpty)
        ? sec.name.trim()
        : 'عام';
    grouped.putIfAbsent(secName, () => <InvoiceLine>[]).add(line);
  }

  if (grouped.length < 2) {
    return <SplitThermalJob>[customerJob];
  }

  final sectionJobs = <SplitThermalJob>[];
  var secIdx = 1;
  for (final entry in grouped.entries) {
    final secBytes = await buildThermalInvoicePdf(
      tx: tx,
      account: account,
      lines: entry.value,
      orgName: orgName,
      orgPhone: orgPhone,
      orgActivity: orgActivity,
      footer: footer,
      orgAddress: orgAddress,
      sellerOrDevice: sellerOrDevice,
      logoPath: logoPath,
      logoBase64: logoBase64,
      currencySymbol: currencySymbol,
      currencyDecimals: currencyDecimals,
      stamp: stamp,
      isPaidSubscription: isPaidSubscription,
      sectionSlipTitle: entry.key,
      isSectionSlip: true,
    );
    sectionJobs.add(
      SplitThermalJob(
        jobName: 'invoice-$cleanRef-sec-$secIdx.pdf',
        sectionTitle: entry.key,
        isCustomerCopy: false,
        lines: entry.value,
        bytes: secBytes,
      ),
    );
    secIdx++;
  }

  if (splitOrder == 'customer_first') {
    return <SplitThermalJob>[customerJob, ...sectionJobs];
  }
  return <SplitThermalJob>[...sectionJobs, customerJob];
}
