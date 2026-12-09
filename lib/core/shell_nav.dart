import 'package:flutter/foundation.dart';

/// قناة تنقّل خفيفة بين شاشات القشرة (2026-09-24).
///
/// تسمح لشاشة داخلية — نقطة البيع مثلاً — بطلب الانتقال إلى شاشة أخرى
/// دون استيراد `home_shell.dart` (الذي يستوردها بدوره ⇒ دورة استيراد).
///
/// الاستخدام من أي شاشة:
/// ```dart
/// ShellNav.go(ShellNav.home); // العودة إلى الرئيسية
/// ```
class ShellNav {
  const ShellNav._();

  /// الهدف المطلوب — تُنشئ القشرة تغييره إلى الشاشة المناسبة.
  static final ValueNotifier<String> request = ValueNotifier<String>('');

  /// الشاشة الرئيسية (لوحة المعلومات).
  static const String home = 'home';

  /// المخزون.
  static const String inventory = 'inventory';

  /// شاشة المستخدمين والورديات.
  static const String users = 'users';

  /// التبديل السريع لوضع المحاسبة (في نشاط مأكولات).
  static const String toggleAccounting = 'toggle_accounting';

  /// شاشات القائمة الجانبية اليسرى (⋮).
  static const String group = 'group';
  static const String backup = 'backup';
  static const String trash = 'trash';
  static const String activity = 'activity';
  static const String settings = 'settings';

  static void go(String target) {
    if (target.isEmpty) return;
    // إعادة إطلاق نفس الهدف: إفراغ القيمة أولاً حتى يُلتقط التغيير.
    request.value = '';
    request.value = target;
  }
}
