import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:printing/printing.dart';
import 'package:share_plus/share_plus.dart';

import '../core/accounting.dart';
import '../core/format.dart';
import '../core/models.dart';
import '../core/pdf_fonts.dart';
import 'backup_engine.dart';
import 'repository.dart';

/// صيغ تصدير وحفظ ومشاركة كتالوج الأصناف.
enum CatalogExportFormat {
  json,
  csv,
  pdf,
}

class PortableSection {
  final int? sourceId;
  final String name;
  final String icon;
  final String iconKey;
  final String colorHex;
  final int sortOrder;

  const PortableSection({
    this.sourceId,
    required this.name,
    this.icon = '',
    this.iconKey = '',
    this.colorHex = '',
    this.sortOrder = 0,
  });

  Map<String, Object?> toJson() => <String, Object?>{
        if (sourceId != null) 'id': sourceId,
        'name': name,
        if (icon.isNotEmpty) 'icon': icon,
        if (iconKey.isNotEmpty) 'iconKey': iconKey,
        if (colorHex.isNotEmpty) 'colorHex': colorHex,
        if (sortOrder != 0) 'sortOrder': sortOrder,
      };

  factory PortableSection.fromJson(Map<String, dynamic> map) => PortableSection(
        sourceId: (map['id'] as num?)?.toInt(),
        name: '${map['name'] ?? ''}'.trim(),
        icon: '${map['icon'] ?? ''}'.trim(),
        iconKey: '${map['iconKey'] ?? map['icon_key'] ?? ''}'.trim(),
        colorHex: '${map['colorHex'] ?? map['color_hex'] ?? ''}'.trim(),
        sortOrder: (map['sortOrder'] as num?)?.toInt() ?? 0,
      );
}

class PortableCategory {
  final int? sourceId;
  final int? parentSourceId;
  final int? sectionSourceId;
  final String name;
  final String sectionName;
  final String parentPath;
  final String iconKey;
  final String colorHex;

  const PortableCategory({
    this.sourceId,
    this.parentSourceId,
    this.sectionSourceId,
    required this.name,
    this.sectionName = '',
    this.parentPath = '',
    this.iconKey = '',
    this.colorHex = '',
  });

  Map<String, Object?> toJson() => <String, Object?>{
        if (sourceId != null) 'id': sourceId,
        if (parentSourceId != null) 'parentId': parentSourceId,
        if (sectionSourceId != null) 'sectionId': sectionSourceId,
        'name': name,
        if (sectionName.isNotEmpty) 'sectionName': sectionName,
        if (parentPath.isNotEmpty) 'parentPath': parentPath,
        if (iconKey.isNotEmpty) 'iconKey': iconKey,
        if (colorHex.isNotEmpty) 'colorHex': colorHex,
      };

  factory PortableCategory.fromJson(Map<String, dynamic> map) =>
      PortableCategory(
        sourceId: (map['id'] as num?)?.toInt(),
        parentSourceId:
            (map['parentId'] as num?)?.toInt() ??
            (map['parent_id'] as num?)?.toInt(),
        sectionSourceId:
            (map['sectionId'] as num?)?.toInt() ??
            (map['section_id'] as num?)?.toInt(),
        name: '${map['name'] ?? ''}'.trim(),
        sectionName: '${map['sectionName'] ?? ''}'.trim(),
        parentPath: '${map['parentPath'] ?? ''}'.trim(),
        iconKey: '${map['iconKey'] ?? map['icon_key'] ?? ''}'.trim(),
        colorHex: '${map['colorHex'] ?? map['color_hex'] ?? ''}'.trim(),
      );
}

class PortableItem {
  final String name;
  final String sku;
  final String unit;
  final double buyPrice;
  final double sellPrice;
  final double quantity;
  final double minQuantity;
  final String currency;
  final int? sectionSourceId;
  final int? categorySourceId;
  final String sectionName;
  final String categoryPath;
  final String notes;
  final String expiryDate;
  final bool excludeFromShortages;

  const PortableItem({
    required this.name,
    this.sku = '',
    this.unit = 'حبة',
    this.buyPrice = 0,
    this.sellPrice = 0,
    this.quantity = 0,
    this.minQuantity = 0,
    this.currency = 'YER',
    this.sectionSourceId,
    this.categorySourceId,
    this.sectionName = '',
    this.categoryPath = '',
    this.notes = '',
    this.expiryDate = '',
    this.excludeFromShortages = false,
  });

  Map<String, Object?> toJson({bool includeBuyPrice = true}) => <String, Object?>{
        'name': name,
        'sku': sku,
        'unit': unit,
        if (includeBuyPrice) 'buyPrice': buyPrice,
        'sellPrice': sellPrice,
        'quantity': quantity,
        'minQuantity': minQuantity,
        'currency': currency,
        if (sectionSourceId != null) 'sectionId': sectionSourceId,
        if (categorySourceId != null) 'categoryId': categorySourceId,
        if (sectionName.isNotEmpty) 'sectionName': sectionName,
        if (categoryPath.isNotEmpty) 'categoryPath': categoryPath,
        if (notes.isNotEmpty) 'notes': notes,
        if (expiryDate.isNotEmpty) 'expiryDate': expiryDate,
        if (excludeFromShortages) 'excludeFromShortages': true,
      };

  static double _parseNum(Object? v) {
    if (v is num) return v.toFiniteOrZero();
    final s = '${v ?? ''}'
        .replaceAll(',', '')
        .replaceAll('،', '')
        .trim();
    if (s.isEmpty) return 0;
    return double.tryParse(s) ?? 0;
  }

  factory PortableItem.fromJson(Map<String, dynamic> map) => PortableItem(
        name: '${map['name'] ?? ''}'.trim(),
        sku: '${map['sku'] ?? map['barcode'] ?? ''}'.trim(),
        unit: ('${map['unit'] ?? 'حبة'}'.trim().isEmpty)
            ? 'حبة'
            : '${map['unit']}'.trim(),
        buyPrice: _parseNum(map['buyPrice'] ?? map['buy_price']),
        sellPrice: _parseNum(map['sellPrice'] ?? map['sell_price']),
        quantity: _parseNum(map['quantity']),
        minQuantity: _parseNum(map['minQuantity'] ?? map['min_quantity']),
        currency: ('${map['currency'] ?? 'YER'}'.trim().isEmpty)
            ? 'YER'
            : '${map['currency']}'.trim(),
        sectionSourceId:
            (map['sectionId'] as num?)?.toInt() ??
            (map['section_id'] as num?)?.toInt(),
        categorySourceId:
            (map['categoryId'] as num?)?.toInt() ??
            (map['category_id'] as num?)?.toInt(),
        sectionName:
            '${map['sectionName'] ?? map['section'] ?? ''}'.trim(),
        categoryPath:
            '${map['categoryPath'] ?? map['category'] ?? ''}'.trim(),
        notes: '${map['notes'] ?? ''}'.trim(),
        expiryDate: '${map['expiryDate'] ?? map['expiry_date'] ?? ''}'.trim(),
        excludeFromShortages: map['excludeFromShortages'] == true ||
            map['exclude_from_shortages'] == 1 ||
            map['exclude_from_shortages'] == true,
      );
}

extension on num {
  double toFiniteOrZero() {
    final d = toDouble();
    return d.isFinite ? d : 0;
  }
}

class PortableCatalog {
  final String workspaceName;
  final DateTime? exportedAt;
  final bool includesBuyPrice;
  final List<PortableSection> sections;
  final List<PortableCategory> categories;
  final List<PortableItem> items;

  const PortableCatalog({
    this.workspaceName = '',
    this.exportedAt,
    this.includesBuyPrice = true,
    this.sections = const [],
    this.categories = const [],
    this.items = const [],
  });
}

class CatalogImportResult {
  final int addedItems;
  final int updatedItems;
  final int skippedDuplicates;
  final int createdSections;
  final int createdCategories;
  final List<String> errors;

  const CatalogImportResult({
    this.addedItems = 0,
    this.updatedItems = 0,
    this.skippedDuplicates = 0,
    this.createdSections = 0,
    this.createdCategories = 0,
    this.errors = const [],
  });
}

/// بناء خريطة أسماء الأقسام والمسارات الكاملة للفئات (`أب › ابن`).
({
  Map<int, String> sectionNames,
  Map<int, String> categoryPaths,
  Map<int, String> categoryParentPaths,
}) buildCatalogHierarchyLabels({
  required List<Section> sections,
  required List<ItemCategory> categories,
}) {
  final sectionNames = <int, String>{
    for (final s in sections)
      if (!s.deleted && s.id != null) s.id!: s.name.trim(),
  };

  final byId = <int, ItemCategory>{
    for (final c in categories)
      if (c.id != null) c.id!: c,
  };

  String fullPathFor(int id) {
    final names = <String>[];
    final visited = <int>{};
    int? cursor = id;
    while (cursor != null && visited.add(cursor)) {
      final node = byId[cursor];
      if (node == null) break;
      final clean = node.name.trim();
      if (clean.isNotEmpty) names.add(clean);
      cursor = node.parentId;
    }
    return names.reversed.join(' › ');
  }

  final categoryPaths = <int, String>{};
  final categoryParentPaths = <int, String>{};
  for (final c in categories) {
    final cid = c.id;
    if (cid == null) continue;
    categoryPaths[cid] = fullPathFor(cid);
    if (c.parentId != null) {
      categoryParentPaths[cid] = fullPathFor(c.parentId!);
    }
  }

  return (
    sectionNames: sectionNames,
    categoryPaths: categoryPaths,
    categoryParentPaths: categoryParentPaths,
  );
}

/// بناء ملف كتالوج JSON متوافق مع التصدير والاستيراد والمشاركة.
String buildPortableCatalogJson({
  required List<Section> sections,
  required List<ItemCategory> categories,
  required List<Item> items,
  bool includeBuyPrice = true,
  String workspaceName = '',
  DateTime? exportedAt,
  bool includeArchived = false,
}) {
  final labels = buildCatalogHierarchyLabels(
    sections: sections,
    categories: categories,
  );

  final activeSections = sections
      .where((s) => !s.deleted && s.name.trim().isNotEmpty)
      .map(
        (s) => PortableSection(
          sourceId: s.id,
          name: s.name.trim(),
          icon: s.icon.trim(),
          iconKey: s.iconKey.trim(),
          colorHex: s.colorHex.trim(),
          sortOrder: s.sortOrder,
        ).toJson(),
      )
      .toList();

  final activeCategories = categories
      .where((c) => c.name.trim().isNotEmpty)
      .map(
        (c) => PortableCategory(
          sourceId: c.id,
          parentSourceId: c.parentId,
          sectionSourceId: c.sectionId,
          name: c.name.trim(),
          sectionName:
              c.sectionId != null ? (labels.sectionNames[c.sectionId] ?? '') : '',
          parentPath:
              c.id != null ? (labels.categoryParentPaths[c.id!] ?? '') : '',
          iconKey: c.iconKey.trim(),
          colorHex: c.colorHex.trim(),
        ).toJson(),
      )
      .toList();

  final activeItems = items
      .where(
        (it) =>
            !it.isDeleted &&
            (includeArchived || !it.archived) &&
            it.name.trim().isNotEmpty,
      )
      .map((it) {
        final secName =
            it.sectionId != null ? (labels.sectionNames[it.sectionId] ?? '') : '';
        final catPath = it.categoryId != null
            ? (labels.categoryPaths[it.categoryId!] ?? it.category.trim())
            : it.category.trim();
        return PortableItem(
          name: it.name.trim(),
          sku: it.sku.trim(),
          unit: it.unit.trim().isEmpty ? 'حبة' : it.unit.trim(),
          buyPrice: includeBuyPrice ? it.buyPrice : 0,
          sellPrice: it.sellPrice,
          quantity: it.quantity,
          minQuantity: it.minQuantity,
          currency: it.currency.trim().isEmpty ? 'YER' : it.currency.trim(),
          sectionSourceId: it.sectionId,
          categorySourceId: it.categoryId,
          sectionName: secName,
          categoryPath: catPath,
          notes: it.notes.trim(),
          expiryDate: it.expiryDate.trim(),
          excludeFromShortages: it.excludeFromShortages,
        ).toJson(includeBuyPrice: includeBuyPrice);
      })
      .toList();

  final payload = <String, Object?>{
    'format': 'almohaseb_catalog',
    'version': 1,
    'exportedAt': (exportedAt ?? DateTime.now()).toIso8601String(),
    'workspaceName': workspaceName.trim(),
    'includesBuyPrice': includeBuyPrice,
    'sections': activeSections,
    'categories': activeCategories,
    'items': activeItems,
  };

  return const JsonEncoder.withIndent('  ').convert(payload);
}

/// تحليل وقراءة كتالوج بصيغة JSON.
PortableCatalog parsePortableCatalogJson(String raw) {
  final Object? decoded;
  try {
    decoded = jsonDecode(raw.replaceFirst(RegExp(r'^\uFEFF'), '').trim());
  } catch (_) {
    throw const FormatException('تعذّر قراءة ملف الكتالوج: صيغة JSON غير صالحة.');
  }
  if (decoded is! Map) {
    throw const FormatException('صيغة ملف الكتالوج غير صالحة.');
  }
  final root = Map<String, dynamic>.from(decoded);
  final format = '${root['format'] ?? ''}'.trim();
  if (format.isNotEmpty && format != 'almohaseb_catalog') {
    throw const FormatException('هذا الملف لا يطابق صيغة كتالوج المحاسب بلاس.');
  }
  final rawItems = root['items'];
  if (rawItems is! List) {
    throw const FormatException('ملف الكتالوج لا يحتوي على قائمة أصناف صالحة.');
  }

  final rawSections = root['sections'];
  final sections = <PortableSection>[
    if (rawSections is List)
      for (final e in rawSections)
        if (e is Map)
          PortableSection.fromJson(Map<String, dynamic>.from(e)),
  ].where((s) => s.name.isNotEmpty).toList();

  final rawCategories = root['categories'];
  final categories = <PortableCategory>[
    if (rawCategories is List)
      for (final e in rawCategories)
        if (e is Map)
          PortableCategory.fromJson(Map<String, dynamic>.from(e)),
  ].where((c) => c.name.isNotEmpty).toList();

  final items = <PortableItem>[
    for (final e in rawItems)
      if (e is Map)
        PortableItem.fromJson(Map<String, dynamic>.from(e)),
  ].where((it) => it.name.isNotEmpty).toList();

  final includesBuyPrice = root['includesBuyPrice'] != false;
  final exportedAtRaw = '${root['exportedAt'] ?? ''}'.trim();

  return PortableCatalog(
    workspaceName: '${root['workspaceName'] ?? ''}'.trim(),
    exportedAt:
        exportedAtRaw.isEmpty ? null : DateTime.tryParse(exportedAtRaw),
    includesBuyPrice: includesBuyPrice,
    sections: sections,
    categories: categories,
    items: items,
  );
}

String _csvEscape(String value) {
  if (value.contains('"') ||
      value.contains(',') ||
      value.contains('\n') ||
      value.contains('\r')) {
    return '"${value.replaceAll('"', '""')}"';
  }
  return value;
}

String _fmtCsvNumber(double v) {
  if (!v.isFinite) return '0';
  if (v == v.roundToDouble()) return v.round().toString();
  return v.toStringAsFixed(2).replaceFirst(RegExp(r'\.?0+$'), '');
}

/// بناء جدول CSV متوافق مع Excel (يبدأ بـ UTF-8 BOM + قواعد RFC-4180).
String buildPortableCatalogCsv({
  required List<Item> items,
  required Map<int, String> sectionNames,
  required Map<int, String> categoryPaths,
  bool includeBuyPrice = true,
  bool includeArchived = false,
}) {
  final buf = StringBuffer('\uFEFF');
  final headers = <String>[
    'الاسم',
    'الباركود',
    'القسم',
    'الفئة',
    'الوحدة',
    if (includeBuyPrice) 'سعر الشراء',
    'سعر البيع',
    'الكمية',
    'حد التنبيه',
    'العملة',
    'الصلاحية',
    'ملاحظات',
  ];
  buf.writeln(headers.map(_csvEscape).join(','));

  for (final it in items) {
    if (it.isDeleted || (!includeArchived && it.archived)) continue;
    if (it.name.trim().isEmpty) continue;
    final secName =
        it.sectionId != null ? (sectionNames[it.sectionId] ?? '') : '';
    final catPath = it.categoryId != null
        ? (categoryPaths[it.categoryId!] ?? it.category.trim())
        : it.category.trim();
    final row = <String>[
      it.name.trim(),
      it.sku.trim(),
      secName,
      catPath,
      it.unit.trim().isEmpty ? 'حبة' : it.unit.trim(),
      if (includeBuyPrice) _fmtCsvNumber(it.buyPrice),
      _fmtCsvNumber(it.sellPrice),
      _fmtCsvNumber(it.quantity),
      _fmtCsvNumber(it.minQuantity),
      it.currency.trim().isEmpty ? 'YER' : it.currency.trim(),
      it.expiryDate.trim(),
      it.notes.trim(),
    ];
    buf.writeln(row.map(_csvEscape).join(','));
  }

  return buf.toString();
}

List<List<String>> _parseCsvRows(String input) {
  final text = input.replaceFirst(RegExp(r'^\uFEFF'), '');
  final rows = <List<String>>[];
  var row = <String>[];
  final cell = StringBuffer();
  var inQuotes = false;

  for (var i = 0; i < text.length; i++) {
    final ch = text[i];
    if (inQuotes) {
      if (ch == '"') {
        if (i + 1 < text.length && text[i + 1] == '"') {
          cell.write('"');
          i++;
        } else {
          inQuotes = false;
        }
      } else {
        cell.write(ch);
      }
      continue;
    }

    if (ch == '"') {
      inQuotes = true;
    } else if (ch == ',') {
      row.add(cell.toString());
      cell.clear();
    } else if (ch == '\r') {
      if (i + 1 < text.length && text[i + 1] == '\n') i++;
      row.add(cell.toString());
      cell.clear();
      if (row.any((c) => c.trim().isNotEmpty)) {
        rows.add(row);
      }
      row = <String>[];
    } else if (ch == '\n') {
      row.add(cell.toString());
      cell.clear();
      if (row.any((c) => c.trim().isNotEmpty)) {
        rows.add(row);
      }
      row = <String>[];
    } else {
      cell.write(ch);
    }
  }

  if (cell.isNotEmpty || row.isNotEmpty) {
    row.add(cell.toString());
    if (row.any((c) => c.trim().isNotEmpty)) {
      rows.add(row);
    }
  }
  return rows;
}

String _normalizeCsvHeader(String raw) => raw
    .trim()
    .toLowerCase()
    .replaceAll(RegExp(r'[\s_\-]+'), '');

/// قراءة كتالوج الأصناف من ملف CSV.
PortableCatalog parsePortableCatalogCsv(String raw) {
  final rows = _parseCsvRows(raw);
  if (rows.length < 2) {
    throw const FormatException(
      'ملف CSV فارغ أو لا يحتوي على صفوف أصناف بعد العناوين.',
    );
  }

  final headers = rows.first.map(_normalizeCsvHeader).toList();
  int colOf(List<String> aliases) {
    for (var i = 0; i < headers.length; i++) {
      if (aliases.contains(headers[i])) return i;
    }
    return -1;
  }

  final nameIdx = colOf(const ['الاسم', 'اسمالصنف', 'الصنف', 'name', 'itemname']);
  if (nameIdx < 0) {
    throw const FormatException(
      'ملف CSV لا يحتوي على عمود «الاسم» المطلوب لتعريف الأصناف.',
    );
  }

  final skuIdx = colOf(const ['الباركود', 'الكود', 'sku', 'barcode', 'code']);
  final secIdx = colOf(const ['القسم', 'section', 'sectionname']);
  final catIdx = colOf(const ['الفئة', 'التصنيف', 'category', 'categorypath']);
  final unitIdx = colOf(const ['الوحدة', 'unit']);
  final buyIdx = colOf(const [
    'سعرالشراء',
    'التكلفة',
    'buyprice',
    'costprice',
    'cost',
  ]);
  final sellIdx = colOf(const [
    'سعرالبيع',
    'السعر',
    'sellprice',
    'saleprice',
    'price',
  ]);
  final qtyIdx = colOf(const ['الكمية', 'الرصيد', 'quantity', 'qty']);
  final minIdx = colOf(const [
    'حدالتنبيه',
    'الحدالأدنى',
    'الحدالادنى',
    'minquantity',
    'minqty',
  ]);
  final curIdx = colOf(const ['العملة', 'currency']);
  final expIdx = colOf(const ['الصلاحية', 'تاريخالصلاحية', 'expirydate', 'expiry']);
  final notesIdx = colOf(const ['ملاحظات', 'notes', 'note']);

  String cellAt(List<String> row, int idx) =>
      (idx >= 0 && idx < row.length) ? row[idx].trim() : '';

  final items = <PortableItem>[];
  final sectionNamesSeen = <String>{};
  final sections = <PortableSection>[];
  final categoriesSeen = <String>{};
  final categories = <PortableCategory>[];

  for (var r = 1; r < rows.length; r++) {
    final row = rows[r];
    final name = cellAt(row, nameIdx);
    if (name.isEmpty) continue;

    final secName = cellAt(row, secIdx);
    final catPath = cellAt(row, catIdx);
    if (secName.isNotEmpty && sectionNamesSeen.add(secName.toLowerCase())) {
      sections.add(PortableSection(name: secName));
    }

    if (catPath.isNotEmpty) {
      final parts = catPath
          .split(RegExp(r'\s*[›>/]\s*'))
          .map((e) => e.trim())
          .where((e) => e.isNotEmpty)
          .toList();
      final prefix = <String>[];
      for (final part in parts) {
        final parentPath = prefix.join(' › ');
        final key = '${secName.toLowerCase()}|${parentPath.toLowerCase()}|${part.toLowerCase()}';
        if (categoriesSeen.add(key)) {
          categories.add(
            PortableCategory(
              name: part,
              sectionName: secName,
              parentPath: parentPath,
            ),
          );
        }
        prefix.add(part);
      }
    }

    items.add(
      PortableItem(
        name: name,
        sku: cellAt(row, skuIdx),
        sectionName: secName,
        categoryPath: catPath,
        unit: cellAt(row, unitIdx).isEmpty ? 'حبة' : cellAt(row, unitIdx),
        buyPrice: PortableItem._parseNum(cellAt(row, buyIdx)),
        sellPrice: PortableItem._parseNum(cellAt(row, sellIdx)),
        quantity: PortableItem._parseNum(cellAt(row, qtyIdx)),
        minQuantity: PortableItem._parseNum(cellAt(row, minIdx)),
        currency: cellAt(row, curIdx).isEmpty ? 'YER' : cellAt(row, curIdx),
        expiryDate: cellAt(row, expIdx),
        notes: cellAt(row, notesIdx),
      ),
    );
  }

  return PortableCatalog(
    includesBuyPrice: buyIdx >= 0,
    sections: sections,
    categories: categories,
    items: items,
  );
}

/// خدمة التصدير والحفظ والمشاركة والاستيراد للكتالوج (محمية بالصلاحيات).
class CatalogPortabilityService {
  CatalogPortabilityService._();

  static Future<Uint8List> exportCatalogPdfBytes({
    required String orgName,
    required List<Item> items,
    required List<Section> sections,
    required List<ItemCategory> categories,
    bool includeBuyPrice = true,
    String printedBy = '',
  }) async {
    final labels = buildCatalogHierarchyLabels(
      sections: sections,
      categories: categories,
    );
    final activeItems = items
        .where((it) => !it.isDeleted && !it.archived && it.name.trim().isNotEmpty)
        .toList();
    final theme = await PdfFonts.theme();
    final doc = pw.Document(theme: theme);

    pw.MemoryImage? sysLogo;
    try {
      final bd = await rootBundle.load('assets/images/logo.png');
      sysLogo = pw.MemoryImage(bd.buffer.asUint8List());
    } catch (_) {}

    final cleanOrg = PdfFonts.sanitize(orgName).trim();
    final cleanPrintedBy = PdfFonts.sanitize(printedBy).trim();
    final dateStr = Fmt.dateTime(DateTime.now());

    doc.addPage(
      pw.MultiPage(
        pageFormat: PdfPageFormat.a4,
        margin: const pw.EdgeInsets.all(24),
        textDirection: pw.TextDirection.rtl,
        header: (_) => PdfFonts.rtl(
          child: pw.Container(
            margin: const pw.EdgeInsets.only(bottom: 12),
            padding: const pw.EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            decoration: const pw.BoxDecoration(
              color: PdfColor.fromInt(0xFF0F3E78),
              borderRadius: pw.BorderRadius.all(pw.Radius.circular(8)),
            ),
            child: pw.Row(
              mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
              children: [
                pw.Expanded(
                  child: pw.Column(
                    crossAxisAlignment: pw.CrossAxisAlignment.start,
                    children: [
                      pw.Text(
                        cleanOrg.isEmpty ? 'كتالوج الأصناف والمنتجات' : cleanOrg,
                        style: pw.TextStyle(
                          color: PdfColors.white,
                          fontSize: 14,
                          fontWeight: pw.FontWeight.bold,
                        ),
                      ),
                      pw.SizedBox(height: 2),
                      pw.Text(
                        'كتالوج الأصناف (${activeItems.length} صنف)',
                        style: const pw.TextStyle(
                          color: PdfColors.amber200,
                          fontSize: 10,
                        ),
                      ),
                    ],
                  ),
                ),
                if (sysLogo != null)
                  pw.Container(
                    width: 32,
                    height: 32,
                    margin: const pw.EdgeInsets.symmetric(horizontal: 8),
                    padding: const pw.EdgeInsets.all(3),
                    decoration: const pw.BoxDecoration(
                      color: PdfColors.white,
                      borderRadius: pw.BorderRadius.all(pw.Radius.circular(6)),
                    ),
                    child: pw.Image(sysLogo, fit: pw.BoxFit.contain),
                  ),
                pw.Column(
                  crossAxisAlignment: pw.CrossAxisAlignment.end,
                  children: [
                    pw.Text(
                      'التاريخ: $dateStr',
                      style: const pw.TextStyle(
                        color: PdfColors.white,
                        fontSize: 8.5,
                      ),
                    ),
                    if (cleanPrintedBy.isNotEmpty)
                      pw.Text(
                        'بواسطة: $cleanPrintedBy',
                        style: const pw.TextStyle(
                          color: PdfColors.grey200,
                          fontSize: 8.5,
                        ),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ),
        build: (_) => [
          PdfFonts.rtl(
            child: pw.Table(
              border: pw.TableBorder.all(
                color: const PdfColor.fromInt(0xFFCBD5E1),
                width: 0.6,
              ),
              columnWidths: includeBuyPrice
                  ? const {
                      0: pw.FlexColumnWidth(1.0), // الكمية
                      1: pw.FlexColumnWidth(1.1), // البيع
                      2: pw.FlexColumnWidth(1.1), // الشراء
                      3: pw.FlexColumnWidth(0.9), // الوحدة
                      4: pw.FlexColumnWidth(1.8), // الفئة
                      5: pw.FlexColumnWidth(2.6), // الصنف
                      6: pw.FixedColumnWidth(28), // م
                    }
                  : const {
                      0: pw.FlexColumnWidth(1.0), // الكمية
                      1: pw.FlexColumnWidth(1.2), // البيع
                      2: pw.FlexColumnWidth(0.9), // الوحدة
                      3: pw.FlexColumnWidth(2.0), // الفئة
                      4: pw.FlexColumnWidth(2.9), // الصنف
                      5: pw.FixedColumnWidth(28), // م
                    },
              children: [
                pw.TableRow(
                  decoration: const pw.BoxDecoration(
                    color: PdfColor.fromInt(0xFFF1F5F9),
                  ),
                  children: [
                    _pdfCell('الكمية', bold: true),
                    _pdfCell('سعر البيع', bold: true),
                    if (includeBuyPrice) _pdfCell('سعر الشراء', bold: true),
                    _pdfCell('الوحدة', bold: true),
                    _pdfCell('الفئة', bold: true),
                    _pdfCell('اسم الصنف', bold: true, alignRight: true),
                    _pdfCell('م', bold: true),
                  ],
                ),
                for (var i = 0; i < activeItems.length; i++)
                  pw.TableRow(
                    decoration: pw.BoxDecoration(
                      color: i.isEven
                          ? PdfColors.white
                          : const PdfColor.fromInt(0xFFF8FAFC),
                    ),
                    children: [
                      _pdfCell(Fmt.qty(activeItems[i].quantity)),
                      _pdfCell(
                        '${Fmt.money(activeItems[i].sellPrice, _currencyDecimals(activeItems[i].currency))} ${activeItems[i].currency}',
                        bold: true,
                      ),
                      if (includeBuyPrice)
                        _pdfCell(
                          '${Fmt.money(activeItems[i].buyPrice, _currencyDecimals(activeItems[i].currency))} ${activeItems[i].currency}',
                        ),
                      _pdfCell(PdfFonts.sanitize(activeItems[i].unit)),
                      _pdfCell(
                        PdfFonts.sanitize(
                          activeItems[i].categoryId != null
                              ? (labels.categoryPaths[activeItems[i].categoryId!] ??
                                  activeItems[i].category)
                              : activeItems[i].category,
                        ),
                      ),
                      _pdfCell(
                        PdfFonts.sanitize(activeItems[i].name),
                        bold: true,
                        alignRight: true,
                      ),
                      _pdfCell('${i + 1}'),
                    ],
                  ),
              ],
            ),
          ),
        ],
      ),
    );

    return doc.save();
  }

  static int _currencyDecimals(String code) {
    for (final c in kDefaultCurrencies) {
      if (c.code == code) return c.decimal;
    }
    return 2;
  }

  static pw.Widget _pdfCell(
    String text, {
    bool bold = false,
    bool alignRight = false,
  }) =>
      pw.Padding(
        padding: const pw.EdgeInsets.symmetric(horizontal: 5, vertical: 5),
        child: pw.Text(
          text,
          textAlign: alignRight ? pw.TextAlign.right : pw.TextAlign.center,
          textDirection: pw.TextDirection.rtl,
          style: pw.TextStyle(
            fontSize: 9,
            fontWeight: bold ? pw.FontWeight.bold : pw.FontWeight.normal,
            color: const PdfColor.fromInt(0xFF0F172A),
          ),
        ),
      );

  static String _fileNameFor(CatalogExportFormat format) {
    final stamp = DateTime.now().millisecondsSinceEpoch;
    switch (format) {
      case CatalogExportFormat.json:
        return 'almohaseb_catalog_$stamp.json';
      case CatalogExportFormat.csv:
        return 'almohaseb_catalog_$stamp.csv';
      case CatalogExportFormat.pdf:
        return 'almohaseb_catalog_$stamp.pdf';
    }
  }

  static String _mimeTypeFor(CatalogExportFormat format) {
    switch (format) {
      case CatalogExportFormat.json:
        return 'application/json';
      case CatalogExportFormat.csv:
        return 'text/csv';
      case CatalogExportFormat.pdf:
        return 'application/pdf';
    }
  }

  static Future<Uint8List> _buildPayloadBytes(
    Repo repo, {
    required CatalogExportFormat format,
    required bool includeBuyPrice,
    required String orgName,
    required String printedBy,
  }) async {
    final sections = await repo.sections();
    final categories = await repo.itemCategories();
    final items = await repo.items();
    final labels = buildCatalogHierarchyLabels(
      sections: sections,
      categories: categories,
    );

    switch (format) {
      case CatalogExportFormat.json:
        final jsonStr = buildPortableCatalogJson(
          sections: sections,
          categories: categories,
          items: items,
          includeBuyPrice: includeBuyPrice,
          workspaceName: orgName,
        );
        return Uint8List.fromList(utf8.encode(jsonStr));
      case CatalogExportFormat.csv:
        final csvStr = buildPortableCatalogCsv(
          items: items,
          sectionNames: labels.sectionNames,
          categoryPaths: labels.categoryPaths,
          includeBuyPrice: includeBuyPrice,
        );
        return Uint8List.fromList(utf8.encode(csvStr));
      case CatalogExportFormat.pdf:
        return exportCatalogPdfBytes(
          orgName: orgName,
          items: items,
          sections: sections,
          categories: categories,
          includeBuyPrice: includeBuyPrice,
          printedBy: printedBy,
        );
    }
  }

  /// حفظ الكتالوج في مجلد الجهاز العام أو مجلد المستندات الداخلي.
  static Future<File> saveCatalogToDevice(
    Repo repo, {
    required CatalogExportFormat format,
    required bool includeBuyPrice,
    String orgName = '',
    String printedBy = '',
  }) async {
    final bytes = await _buildPayloadBytes(
      repo,
      format: format,
      includeBuyPrice: includeBuyPrice,
      orgName: orgName,
      printedBy: printedBy,
    );
    final wsId = await repo.activeWorkspaceId();
    final dir = await BackupEngine.preferredPublicBackupsDirectory(
          workspaceId: wsId,
          kind: 'catalog',
        ) ??
        await getApplicationDocumentsDirectory();
    final file = File('${dir.path}/${_fileNameFor(format)}');
    await file.writeAsBytes(bytes, flush: true);
    return file;
  }

  /// مشاركة الكتالوج عبر ورقة المشاركة (ملف JSON / CSV / PDF).
  static Future<void> shareCatalogFile(
    Repo repo, {
    required CatalogExportFormat format,
    required bool includeBuyPrice,
    String orgName = '',
    String printedBy = '',
  }) async {
    final bytes = await _buildPayloadBytes(
      repo,
      format: format,
      includeBuyPrice: includeBuyPrice,
      orgName: orgName,
      printedBy: printedBy,
    );
    final filename = _fileNameFor(format);
    if (format == CatalogExportFormat.pdf) {
      await Printing.sharePdf(bytes: bytes, filename: filename);
      return;
    }
    final tmpDir = await getTemporaryDirectory();
    final file = File('${tmpDir.path}/$filename');
    await file.writeAsBytes(bytes, flush: true);
    await Share.shareXFiles(
      [XFile(file.path, mimeType: _mimeTypeFor(format))],
      subject: orgName.trim().isEmpty
          ? 'كتالوج الأصناف'
          : 'كتالوج الأصناف — ${orgName.trim()}',
    );
  }

  /// استيراد كتالوج الأصناف والأقسام والفئات إلى قاعدة البيانات المحلية وطابور المزامنة.
  static Future<CatalogImportResult> importCatalog(
    Repo repo,
    PortableCatalog catalog, {
    bool updateExistingBySku = false,
  }) async {
    final mode = await repo.workspaceMode();
    final isOwner = await repo.isWorkspaceOwner();
    if (mode != 'standalone' && !isOwner) {
      throw StateError(
        'استيراد كتالوج الأصناف متاح حصراً لمدير المنشأة (المالك).',
      );
    }

    var createdSections = 0;
    var createdCategories = 0;
    var addedItems = 0;
    var updatedItems = 0;
    var skippedDuplicates = 0;
    final errors = <String>[];

    final existingSections = await repo.sections();
    final sectionIdByName = <String, int>{
      for (final s in existingSections)
        if (!s.deleted && s.id != null) s.name.trim().toLowerCase(): s.id!,
    };
    final sourceSectionToLocal = <int, int>{};

    Future<int?> ensureSection(String rawName, {PortableSection? template}) async {
      final name = rawName.trim();
      if (name.isEmpty) return null;
      final key = name.toLowerCase();
      final existing = sectionIdByName[key];
      if (existing != null) return existing;
      final now = DateTime.now();
      final id = await repo.saveSection(
        Section(
          name: name,
          icon: template?.icon ?? '',
          iconKey: template?.iconKey ?? '',
          colorHex: template?.colorHex ?? '',
          sortOrder: template?.sortOrder ?? 0,
          createdAt: now,
          updatedAt: now,
        ),
      );
      sectionIdByName[key] = id;
      createdSections++;
      return id;
    }

    for (final s in catalog.sections) {
      try {
        final localId = await ensureSection(s.name, template: s);
        if (localId != null && s.sourceId != null) {
          sourceSectionToLocal[s.sourceId!] = localId;
        }
      } catch (e) {
        errors.add('قسم «${s.name}»: $e');
      }
    }

    final existingCats = await repo.itemCategories();
    final categoryIdByScopeName = <String, int>{};
    String scopeKey(int? parentId, String name) =>
        '${parentId ?? 0}|${name.trim().toLowerCase()}';
    for (final c in existingCats) {
      if (c.id != null) {
        categoryIdByScopeName[scopeKey(c.parentId, c.name)] = c.id!;
      }
    }
    final sourceCatToLocal = <int, int>{};

    Future<int> ensureCategory({
      required String name,
      int? parentId,
      int? sectionId,
      String iconKey = '',
      String colorHex = '',
    }) async {
      final clean = name.trim();
      final key = scopeKey(parentId, clean);
      final existing = categoryIdByScopeName[key];
      if (existing != null) return existing;
      final now = DateTime.now();
      final id = await repo.saveItemCategory(
        ItemCategory(
          name: clean,
          parentId: parentId,
          sectionId: sectionId,
          iconKey: iconKey,
          colorHex: colorHex,
          createdAt: now,
          updatedAt: now,
        ),
      );
      categoryIdByScopeName[key] = id;
      createdCategories++;
      return id;
    }

    // بناء الفئات بترتيب الآباء ثم الأبناء لضمان ربط الأشجار متعددة المستويات.
    final pendingCats = List<PortableCategory>.from(catalog.categories);
    for (var pass = 0; pass < 16 && pendingCats.isNotEmpty; pass++) {
      var progressed = false;
      final remaining = <PortableCategory>[];
      for (final c in pendingCats) {
        int? resolvedParentId;
        if (c.parentSourceId != null) {
          resolvedParentId = sourceCatToLocal[c.parentSourceId!];
          if (resolvedParentId == null) {
            remaining.add(c);
            continue;
          }
        } else if (c.parentPath.isNotEmpty) {
          final parentParts = c.parentPath
              .split(RegExp(r'\s*[›>/]\s*'))
              .map((e) => e.trim())
              .where((e) => e.isNotEmpty)
              .toList();
          final secId = c.sectionName.isNotEmpty
              ? await ensureSection(c.sectionName)
              : null;
          int? cursorParent;
          for (final part in parentParts) {
            cursorParent = await ensureCategory(
              name: part,
              parentId: cursorParent,
              sectionId: cursorParent == null ? secId : null,
            );
          }
          resolvedParentId = cursorParent;
        }

        final resolvedSecId = c.sectionSourceId != null
            ? sourceSectionToLocal[c.sectionSourceId!]
            : (c.sectionName.isNotEmpty
                ? await ensureSection(c.sectionName)
                : null);

        try {
          final localId = await ensureCategory(
            name: c.name,
            parentId: resolvedParentId,
            sectionId: resolvedParentId == null ? resolvedSecId : null,
            iconKey: c.iconKey,
            colorHex: c.colorHex,
          );
          if (c.sourceId != null) {
            sourceCatToLocal[c.sourceId!] = localId;
          }
          progressed = true;
        } catch (e) {
          errors.add('فئة «${c.name}»: $e');
          progressed = true;
        }
      }
      pendingCats
        ..clear()
        ..addAll(remaining);
      if (!progressed) break;
    }

    // أي فئات بقيت بسبب أب غير موجود في الملف تُنشأ كفئات رئيسية.
    for (final c in pendingCats) {
      try {
        final resolvedSecId = c.sectionSourceId != null
            ? sourceSectionToLocal[c.sectionSourceId!]
            : (c.sectionName.isNotEmpty
                ? await ensureSection(c.sectionName)
                : null);
        final localId = await ensureCategory(
          name: c.name,
          sectionId: resolvedSecId,
          iconKey: c.iconKey,
          colorHex: c.colorHex,
        );
        if (c.sourceId != null) {
          sourceCatToLocal[c.sourceId!] = localId;
        }
      } catch (e) {
        errors.add('فئة «${c.name}»: $e');
      }
    }

    final existingItems = await repo.items(includeArchived: true);
    final bySku = <String, Item>{};
    final byName = <String, Item>{};
    for (final it in existingItems) {
      if (it.isDeleted) continue;
      final sku = it.sku.trim().toLowerCase();
      if (sku.isNotEmpty) bySku[sku] = it;
      byName[it.name.trim().toLowerCase()] = it;
    }

    for (final rawItem in catalog.items) {
      final cleanName = rawItem.name.trim();
      if (cleanName.isEmpty) continue;

      try {
        int? resolvedSectionId = rawItem.sectionSourceId != null
            ? sourceSectionToLocal[rawItem.sectionSourceId!]
            : null;
        if (resolvedSectionId == null && rawItem.sectionName.isNotEmpty) {
          resolvedSectionId = await ensureSection(rawItem.sectionName);
        }

        int? resolvedCategoryId = rawItem.categorySourceId != null
            ? sourceCatToLocal[rawItem.categorySourceId!]
            : null;
        String resolvedCategoryLabel = 'عام';
        if (resolvedCategoryId == null && rawItem.categoryPath.isNotEmpty) {
          final parts = rawItem.categoryPath
              .split(RegExp(r'\s*[›>/]\s*'))
              .map((e) => e.trim())
              .where((e) => e.isNotEmpty)
              .toList();
          int? cursorParent;
          for (final part in parts) {
            cursorParent = await ensureCategory(
              name: part,
              parentId: cursorParent,
              sectionId: cursorParent == null ? resolvedSectionId : null,
            );
            resolvedCategoryLabel = part;
          }
          resolvedCategoryId = cursorParent;
        } else if (rawItem.categoryPath.isNotEmpty) {
          final last = rawItem.categoryPath
              .split(RegExp(r'\s*[›>/]\s*'))
              .map((e) => e.trim())
              .where((e) => e.isNotEmpty)
              .lastOrNull;
          if (last != null) resolvedCategoryLabel = last;
        }

        final skuKey = rawItem.sku.trim().toLowerCase();
        final nameKey = cleanName.toLowerCase();
        final existingMatch =
            (skuKey.isNotEmpty ? bySku[skuKey] : null) ?? byName[nameKey];

        if (existingMatch != null) {
          if (!updateExistingBySku) {
            skippedDuplicates++;
            continue;
          }
          final updated = existingMatch.copyWith(
            name: cleanName,
            unit: rawItem.unit,
            buyPrice: catalog.includesBuyPrice
                ? rawItem.buyPrice
                : existingMatch.buyPrice,
            sellPrice: rawItem.sellPrice,
            minQuantity: rawItem.minQuantity,
            currency: rawItem.currency,
            sectionId: resolvedSectionId ?? existingMatch.sectionId,
            categoryId: resolvedCategoryId ?? existingMatch.categoryId,
            category: resolvedCategoryId != null
                ? resolvedCategoryLabel
                : existingMatch.category,
            notes: rawItem.notes.isNotEmpty ? rawItem.notes : existingMatch.notes,
            expiryDate: rawItem.expiryDate.isNotEmpty
                ? rawItem.expiryDate
                : existingMatch.expiryDate,
          );
          await repo.saveItem(updated);
          updatedItems++;
          continue;
        }

        final now = DateTime.now();
        final created = Item(
          name: cleanName,
          sku: rawItem.sku.trim(),
          unit: rawItem.unit.trim().isEmpty ? 'حبة' : rawItem.unit.trim(),
          buyPrice: catalog.includesBuyPrice ? rawItem.buyPrice : 0,
          sellPrice: rawItem.sellPrice,
          quantity: rawItem.quantity,
          minQuantity: rawItem.minQuantity,
          currency: rawItem.currency.trim().isEmpty ? 'YER' : rawItem.currency.trim(),
          sectionId: resolvedSectionId,
          categoryId: resolvedCategoryId,
          category: resolvedCategoryLabel,
          notes: rawItem.notes,
          expiryDate: rawItem.expiryDate,
          excludeFromShortages: rawItem.excludeFromShortages,
          createdAt: now,
          updatedAt: now,
        );
        final newId = await repo.saveItem(created);
        final saved = created.copyWith(id: newId);
        if (skuKey.isNotEmpty) bySku[skuKey] = saved;
        byName[nameKey] = saved;
        addedItems++;
      } catch (e) {
        errors.add('صنف «$cleanName»: ${'$e'.replaceFirst('Bad state: ', '')}');
      }
    }

    return CatalogImportResult(
      addedItems: addedItems,
      updatedItems: updatedItems,
      skippedDuplicates: skippedDuplicates,
      createdSections: createdSections,
      createdCategories: createdCategories,
      errors: errors,
    );
  }
}
