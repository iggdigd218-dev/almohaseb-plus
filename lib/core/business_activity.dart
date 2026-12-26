import 'package:flutter/material.dart';

/// الهوية البصرية الرسمية لنشاط «مأكولات» (مطعم / كافيه): برتقالي ذهبي مشرق وتباين عالٍ.
const String kRestaurantLabel = 'مأكولات';
const Color kRestaurantPrimary = Color(0xFFF39C12);
const Color kRestaurantPrimaryAmber = Color(0xFFF59E0B);
const Color kRestaurantPrimaryDark = Color(0xFFB45309);
const Color kRestaurantPrimaryLight = Color(0xFFFBBF24);
const Color kRestaurantPrimaryPeach = Color(0xFFFDBA74);
const Color kRestaurantPrimarySoft = Color(0xFFFFF7ED);
const Color kRestaurantSurfaceWarm = Color(0xFFFFFDF9);
const Color kRestaurantChipWarm = Color(0xFFFDEBD0);
const Color kRestaurantOnPrimary = Color(0xFF18181B);
const Color kRestaurantText = Color(0xFF18181B);
const Color kRestaurantTextSecondary = Color(0xFF57534E);
const Color kRestaurantBorder = Color(0xFFE7DFD3);
const Color kRestaurantBorderSubtle = Color(0xFFFFF7ED);

String _normalizeActivityText(String? raw) => (raw ?? '')
    .trim()
    .toLowerCase()
    .replaceAll('أ', 'ا')
    .replaceAll('إ', 'ا')
    .replaceAll('آ', 'ا')
    .replaceAll('ة', 'ه')
    .replaceAll('ى', 'ي');

/// الكلمات المفتاحية التي تحدّد أنشطة المطاعم والكافيهات والمأكولات والمشروبات.
const List<String> kRestaurantActivityKeywords = <String>[
  'مطعم',
  'مطاعم',
  'كافيه',
  'كافي',
  'مقهى',
  'مقاهي',
  'مأكولات',
  'ماكولات',
  'مشروبات',
  'حلويات',
  'مخبز',
  'مخابز',
  'كافتيريا',
  'شاورما',
  'بروست',
  'بيتزا',
  'برجر',
  'عصائر',
  'restaurant',
  'cafe',
  'coffee',
  'bakery',
  'food',
];

/// الكلمات المفتاحية لنشاط الملابس والأزياء (تُخفى عنه الوحدات المتعددة تماماً).
const List<String> kClothingActivityKeywords = <String>[
  'ملابس',
  'ازياء',
  'أزياء',
  'بوتيك',
  'احذيه',
  'أحذية',
  'اقمشه',
  'أقمشة',
  'عبايات',
  'فساتين',
  'fashion',
  'clothing',
  'apparel',
  'boutique',
  'garment',
  'shoes',
];

/// الكلمات المفتاحية للأنشطة المفعَّل فيها نظام الوحدات المتعددة:
/// سوبرماركت/بقالة، صيدلية/مستلزمات طبية، إلكترونيات وصيانة، نشاط تجاري عام.
const List<String> kMultiUnitActivityKeywords = <String>[
  'سوبرماركت',
  'بقاله',
  'بقالة',
  'تموين',
  'غذائ',
  'صيدلي',
  'طبيه',
  'طبية',
  'دواء',
  'ادويه',
  'الكترونيات',
  'إلكترونيات',
  'صيانه',
  'صيانة',
  'هواتف',
  'نشاط تجاري عام',
  'تجاره عامه',
  'تجارة عامة',
  'مواد بناء',
  'بناء',
  'مقاولات',
  'building',
  'hardware',
  'supermarket',
  'grocery',
  'pharmacy',
  'medical',
  'electronics',
  'general',
];

/// يعيد `true` فقط إذا كان النشاط التجاري المصنّف للمؤسسة ينتمي لقطاع
/// المطاعم والكافيهات والمأكولات والمشروبات.
///
/// جميع الأنشطة التجارية الأخرى تبقى `false` تماماً لتحافظ على الواجهة
/// التجارية والمنطق المخزني الكامل دون أي تغيير.
bool isRestaurantBusinessActivity(String? raw) {
  final normalized = _normalizeActivityText(raw);
  if (normalized.isEmpty) return false;
  for (final kw in kRestaurantActivityKeywords) {
    if (normalized.contains(_normalizeActivityText(kw))) return true;
  }
  return false;
}

/// يعيد `true` إذا كان النشاط التجاري ينتمي للملابس والأزياء.
bool isClothingBusinessActivity(String? raw) {
  final normalized = _normalizeActivityText(raw);
  if (normalized.isEmpty) return false;
  for (final kw in kClothingActivityKeywords) {
    if (normalized.contains(_normalizeActivityText(kw))) return true;
  }
  return false;
}

/// الكلمات المفتاحية التي تحدّد نشاط الصيدليات والمستودعات والمستلزمات الطبية.
const List<String> kPharmacyActivityKeywords = <String>[
  'صيدلي',
  'صيدلاني',
  'دوائي',
  'مستودع دوائي',
  'مستودع ادويه',
  'مستلزمات طبيه',
  'ادويه',
  'أدوية',
  'pharmacy',
  'pharma',
  'drugstore',
  'chemist',
  'medical store',
  'medical supplies',
];

/// يعيد `true` فقط إذا كان النشاط التجاري المصنّف للمؤسسة ينتمي لقطاع الصيدليات.
bool isPharmacyBusinessActivity(String? raw) {
  if (isRestaurantBusinessActivity(raw) || isClothingBusinessActivity(raw)) {
    return false;
  }
  final normalized = _normalizeActivityText(raw);
  if (normalized.isEmpty) return false;
  for (final kw in kPharmacyActivityKeywords) {
    if (normalized.contains(_normalizeActivityText(kw))) return true;
  }
  return false;
}

/// هل يدعم النشاط التجاري نظام الوحدات المتعددة (حبة / باكت / كرتون)؟
///
/// - مفعّل فقط في: سوبرماركت/بقالة، صيدلية/مستلزمات طبية، إلكترونيات وصيانة، نشاط تجاري عام.
/// - مخفي تماماً في: مطعم/كافيه، وملابس وأزياء.
bool supportsMultiUnitBusinessActivity(String? raw) {
  if (isRestaurantBusinessActivity(raw) || isClothingBusinessActivity(raw)) {
    return false;
  }
  final normalized = _normalizeActivityText(raw);
  if (normalized.isEmpty) return false;
  for (final kw in kMultiUnitActivityKeywords) {
    if (normalized.contains(_normalizeActivityText(kw))) return true;
  }
  return false;
}

/// لوحة الألوان الناعمة المتعددة داخل القسم الواحد لشبكة المطاعم والكافيهات.
///
/// كل لون مصمم بوضوح عالٍ أمام النص الداكن على خلفية بيضاء `#FFFFFF`،
/// ومع ذلك يُطبَّق بنظام الشطرنج المتناوب بحيث يكون جميع الجيران الأربعة
/// المباشرين (أعلى/أسفل/يمين/يسار) لأي مربع ملون باللون الأبيض الصافي.
const List<Color> kRestaurantLightTilePalette = <Color>[
  Color(0xFFE0F2FE), // أزرق سماوي ناعم
  Color(0xFFFEF3C7), // كهرماني دافئ
  Color(0xFFDCFCE7), // أخضر نعناعي
  Color(0xFFFCE7F3), // وردي باستيل
  Color(0xFFEDE9FE), // بنفسجي فاتح
  Color(0xFFFFEDD5), // خوخي مشرق
  Color(0xFFCCFBF1), // فيروزي هادئ
];

const List<Color> kRestaurantDarkTilePalette = <Color>[
  Color(0xFF1E3A5F),
  Color(0xFF422C13),
  Color(0xFF173B28),
  Color(0xFF441C31),
  Color(0xFF2D2250),
  Color(0xFF452414),
  Color(0xFF143C38),
];

/// يعيد لون خلية الشطرنج لمربع في شبكة نقطة بيع المطاعم والكافيهات:
/// - إذا كان `(row + col)` زوجياً => أبيض ناصع `#FFFFFF` (أو داكن نظيف ليلاً).
/// - إذا كان `(row + col)` فردياً => لون ناعم من لوحة متعددة الألوان،
///   وبذلك يستحيل أن يتجاور لونان عمودياً أو أفقياً في أي موضع بالشبكة!
Color posRestaurantCheckerboardCellColor({
  required int index,
  required int columns,
  required int seed,
  required bool isDark,
}) {
  final safeCols = columns < 1 ? 1 : columns;
  final row = index ~/ safeCols;
  final col = index % safeCols;
  if ((row + col).isEven) {
    return isDark ? const Color(0xFF111827) : Colors.white;
  }
  final palette = isDark
      ? kRestaurantDarkTilePalette
      : kRestaurantLightTilePalette;
  // توزيع غير رتيب داخل القسم الواحد مع ضمان تنوع الألوان بين الصفوف والأعمدة
  final slot = ((row * 3 + col + (seed.abs() % palette.length)) %
      palette.length);
  return palette[slot];
}
