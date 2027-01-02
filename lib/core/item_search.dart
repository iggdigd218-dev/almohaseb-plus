// (3.98.39 / الملاحظة 4) منطق بحث الأصناف الموحّد — مصدر حقيقة واحد
// لشاشة المخزون وشاشة نقطة البيع (POS) وكل دوال تصفية الأصناف.
//
// القاعدة المطلوبة من العميل: الملاحظات (notes) تُضمّ إلى حقول البحث، لكن
// بنظام **أولوية درجتين**:
//   1) تطابق الاسم / الباركود (sku) / PLU / رقم الصنف (#id) / الفئة.
//   2) تطابق الملاحظات فقط — تأتي بعد كل نتائج الدرجة الأولى مهما كان
//      ترتيب الفرز المختار.
// ودعم كلمات مفتاحية متعددة (كل كلمة يجب أن تتحقق)، مع تطبيع عربي
// (أ/إ/آ ← ا، ى ← ي، ة ← ه، أرقام عربية ← لاتينية).
library;

import 'format.dart';

/// درجات مطابقة البحث.
abstract final class ItemSearchTier {
  /// لا مطابقة.
  static const int none = 0;

  /// مطابقة في الملاحظات فقط (الدرجة الثانية).
  static const int notes = 1;

  /// مطابقة في الاسم/الباكورد/PLU/رقم الصنف/الفئة (الدرجة الأولى).
  static const int primary = 2;
}

/// كلمات البحث بعد التطبيع (مع إزالة علامة # من بداية الكلمة).
List<String> itemSearchTokens(String query) {
  final normalized = Fmt.normArabic(query).toLowerCase();
  if (normalized.trim().isEmpty) return const [];
  return normalized
      .split(RegExp(r'\s+'))
      .map((t) => t.startsWith('#') ? t.substring(1) : t)
      .where((t) => t.isNotEmpty)
      .toList();
}

/// يحسب درجة مطابقة [query] لهذا الصنف.
///
/// استعلام فارغ ⇒ [ItemSearchTier.primary] (أي «لا تصفية»).
int itemSearchTier({
  required String query,
  required String name,
  String sku = '',
  List<String> extraBarcodes = const [],
  String category = '',
  String notes = '',
  Object? plu,
  Object? id,
}) {
  final tokens = itemSearchTokens(query);
  if (tokens.isEmpty) return ItemSearchTier.primary;

  final primaryHaystacks = <String>[
    Fmt.normArabic(name).toLowerCase(),
    Fmt.normArabic(category).toLowerCase(),
    Fmt.normArabic(sku).toLowerCase(),
    for (final b in extraBarcodes) Fmt.normArabic(b).toLowerCase(),
    if (plu != null) Fmt.normArabic('$plu').toLowerCase(),
    if (id != null) Fmt.normArabic('$id').toLowerCase(),
  ].where((s) => s.isNotEmpty).toList();

  bool inPrimary(String t) => primaryHaystacks.any((h) => h.contains(t));

  final notesHaystack = Fmt.normArabic(notes).toLowerCase();

  if (tokens.every(inPrimary)) return ItemSearchTier.primary;
  if (tokens.every((t) => inPrimary(t) || notesHaystack.contains(t))) {
    return ItemSearchTier.notes;
  }
  return ItemSearchTier.none;
}


/// تصنيف تطابق اسم الصنف المقترح مع اسم صنف نشط مسجّل مسبقاً.
enum ItemNameMatchKind {
  /// لا يوجد تطابق أو تشابه كافٍ.
  none,

  /// تطابق حرفي أو معادل بعد التطبيع (تجاهل المسافات/الهمزات/التاء/الياء/علامات الترقيم).
  exact,

  /// تشابه قوي (بداية الاسم أو احتواء الكلمات أو فرق حرف/حرفين).
  similar,
}

/// مفتاح مدمج لمقارنة أسماء الأصناف وتجاهل المسافات والفواصل والهمزات والتشكيل.
/// مثال: «ساعة  إيراد - نسائي» و«ساعه ايراد نسائي» ينتجان نفس المفتاح.
String compactItemNameKey(String raw) {
  final norm = Fmt.normArabic(raw).toLowerCase();
  return norm.replaceAll(RegExp(r'[^a-z0-9ء-ي]'), '');
}

int _levenshteinBounded(String a, String b, int maxDist) {
  if ((a.length - b.length).abs() > maxDist) return maxDist + 1;
  if (a.isEmpty) return b.length;
  if (b.isEmpty) return a.length;
  var prev = List<int>.generate(b.length + 1, (i) => i);
  var cur = List<int>.filled(b.length + 1, 0);
  for (var i = 1; i <= a.length; i++) {
    cur[0] = i;
    var rowMin = cur[0];
    final ca = a.codeUnitAt(i - 1);
    for (var j = 1; j <= b.length; j++) {
      final cost = ca == b.codeUnitAt(j - 1) ? 0 : 1;
      var val = prev[j] + 1;
      final ins = cur[j - 1] + 1;
      if (ins < val) val = ins;
      final sub = prev[j - 1] + cost;
      if (sub < val) val = sub;
      cur[j] = val;
      if (val < rowMin) rowMin = val;
    }
    if (rowMin > maxDist) return maxDist + 1;
    final tmp = prev;
    prev = cur;
    cur = tmp;
  }
  return prev[b.length];
}

/// يقيس درجة تشابه اسم الصنف المُدخل [candidate] مع صنف نشط [existingName].
/// يُعيد [ItemNameMatchKind.exact] للمطابقات المعادلة، و[ItemNameMatchKind.similar]
/// عند البداية المشتركة أو تطابق الكلمات أو خطأ إملائي طفيف (حرف أو حرفان).
ItemNameMatchKind classifyItemNameMatch(
  String candidate,
  String existingName,
) {
  final candKey = compactItemNameKey(candidate);
  final existKey = compactItemNameKey(existingName);
  if (candKey.length < 2 || existKey.isEmpty) return ItemNameMatchKind.none;
  if (candKey == existKey) return ItemNameMatchKind.exact;

  if (existKey.startsWith(candKey) || existKey.contains(candKey)) {
    return ItemNameMatchKind.similar;
  }
  if (candKey.length >= 4 && candKey.contains(existKey) && existKey.length >= 3) {
    return ItemNameMatchKind.similar;
  }

  final candTokens = itemSearchTokens(candidate);
  final existNorm = Fmt.normArabic(existingName).toLowerCase();
  if (candTokens.isNotEmpty && candTokens.every(existNorm.contains)) {
    return ItemNameMatchKind.similar;
  }

  final maxDist = candKey.length >= 7 ? 2 : (candKey.length >= 4 ? 1 : 0);
  if (maxDist > 0 && _levenshteinBounded(candKey, existKey, maxDist) <= maxDist) {
    return ItemNameMatchKind.similar;
  }
  return ItemNameMatchKind.none;
}

/// نتيجة ترتيب اقتراحات الأسماء المشابهة للأصناف النشطة.
class RankedItemNameMatch<T> {
  final T item;
  final ItemNameMatchKind kind;
  final int score;

  const RankedItemNameMatch({
    required this.item,
    required this.kind,
    required this.score,
  });
}

/// يُرجع أفضل [limit] أصناف نشطة مشابهة للاسم المُدخل [query] بترتيب الأولوية:
/// 1) تطابق تام أو معادل بعد التطبيع
/// 2) بداية الاسم مطابقة
/// 3) احتواء الكلمات / الاسم
/// 4) فرق إملائي طفيف (حرف أو حرفان)
List<RankedItemNameMatch<T>> rankSimilarItemNames<T>({
  required String query,
  required Iterable<T> candidates,
  required String Function(T item) nameOf,
  bool Function(T item)? shouldInclude,
  int limit = 6,
}) {
  final candKey = compactItemNameKey(query);
  if (candKey.length < 2) return const [];

  final ranked = <RankedItemNameMatch<T>>[];
  for (final item in candidates) {
    if (shouldInclude != null && !shouldInclude(item)) continue;
    final name = nameOf(item);
    final kind = classifyItemNameMatch(query, name);
    if (kind == ItemNameMatchKind.none) continue;

    final existKey = compactItemNameKey(name);
    final int score;
    if (kind == ItemNameMatchKind.exact) {
      score = 0;
    } else if (existKey.startsWith(candKey)) {
      score = 1;
    } else if (existKey.contains(candKey)) {
      score = 2;
    } else {
      score = 3;
    }
    ranked.add(RankedItemNameMatch<T>(item: item, kind: kind, score: score));
  }

  ranked.sort((a, b) {
    final s = a.score.compareTo(b.score);
    if (s != 0) return s;
    final la = nameOf(a.item).length;
    final lb = nameOf(b.item).length;
    if (la != lb) return la.compareTo(lb);
    return nameOf(a.item).compareTo(nameOf(b.item));
  });
  if (ranked.length > limit) return ranked.sublist(0, limit);
  return ranked;
}
