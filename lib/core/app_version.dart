/// رقم إصدار التطبيق وبنائه — يُحدَّث في كل إصدار يُرفع.
///
/// قاعدة صارمة: كل إصدار يُرفع يُزاد فيه رقم البناء (Build Number)
/// بمقدار 1، ويُحدَّث الإصدار الدلالي عند التغييرات الكبرى.
library;

/// إصدار التطبيق المعروض (يطابق pubspec.yaml).
const String kAppVersion = '3.99.46';

/// رقم البناء (ما بعد + في pubspec.yaml).
const int kAppBuild = 463;

/// النص المعروض للمستخدم.
String get appVersionLabel => 'الإصدار $kAppVersion';

/// الإصدار الكامل شاملاً رقم البناء (للمزامنة والتشخيص).
String get appFullVersion => '$kAppVersion+$kAppBuild';

/// إصدار دلالي قابل للمقارنة (major.minor.patch) مع رقم بناء اختياري.
class AppSemVer implements Comparable<AppSemVer> {
  final int major;
  final int minor;
  final int patch;
  final int build;

  const AppSemVer(this.major, this.minor, this.patch, [this.build = 0]);

  static const AppSemVer zero = AppSemVer(0, 0, 0);

  /// يقبل الصيغ: `3.12.3` و `3.12.3+20` و `v3.12.3` و `flutter-v3.7.12`.
  /// يُعيد null إذا لم يعثر على رقم إصدار صالح.
  static AppSemVer? tryParse(String? raw) {
    if (raw == null) return null;
    final m = RegExp(r'(\d+)\.(\d+)(?:\.(\d+))?(?:\+(\d+))?').firstMatch(raw);
    if (m == null) return null;
    return AppSemVer(
      int.parse(m.group(1)!),
      int.parse(m.group(2)!),
      int.tryParse(m.group(3) ?? '0') ?? 0,
      int.tryParse(m.group(4) ?? '0') ?? 0,
    );
  }

  /// إصدار التطبيق الحالي — **مشتق** من `kAppVersion` و`kAppBuild` لا مكتوب
  /// يدوياً. (دفعة التحديث) كان الرقم الدلالي مثبَّتاً هنا (`3.98.23`) بينما
  /// رقم البناء مشتق، فتخلّف `current` عن `kAppVersion` عند أول رفع إصدار
  /// وظهر زر «تحديث الآن» يعرض النسخة المثبتة نفسها كتحديث جديد.
  static final AppSemVer current =
      tryParse('$kAppVersion+$kAppBuild') ?? zero;

  @override
  int compareTo(AppSemVer o) {
    if (major != o.major) return major.compareTo(o.major);
    if (minor != o.minor) return minor.compareTo(o.minor);
    if (patch != o.patch) return patch.compareTo(o.patch);
    return build.compareTo(o.build);
  }

  bool operator >(AppSemVer o) => compareTo(o) > 0;
  bool operator <(AppSemVer o) => compareTo(o) < 0;
  bool operator >=(AppSemVer o) => compareTo(o) >= 0;
  bool operator <=(AppSemVer o) => compareTo(o) <= 0;

  @override
  bool operator ==(Object other) =>
      other is AppSemVer &&
      other.major == major &&
      other.minor == minor &&
      other.patch == patch &&
      other.build == build;

  @override
  int get hashCode => Object.hash(major, minor, patch, build);

  @override
  String toString() =>
      build > 0 ? '$major.$minor.$patch+$build' : '$major.$minor.$patch';
}


/// حالة توافق وحداثة إصدار الجهاز مقابل الإصدار المرجعي (المالك أو أحدث إصدار).
enum DeviceVersionStatus {
  /// مطابق أو أحدث من الإصدار المرجعي.
  upToDate,
  /// متوافق مع البروتوكول لكنه أقدم من الإصدار المرجعي.
  needsUpdate,
  /// غير معروف أو أقدم من الحد الأدنى المتوافق.
  incompatible,
}

/// مقارنة رقمية صارمة لإصدار جهاز (SemVer + Build) دون مقارنة نصية.
DeviceVersionStatus compareDeviceVersion(
  String rawDeviceVersion, {
  String? referenceVersion,
  String? minCompatibleVersion,
}) {
  final dev = AppSemVer.tryParse(rawDeviceVersion.trim());
  if (dev == null) return DeviceVersionStatus.incompatible;
  final minVer = AppSemVer.tryParse(minCompatibleVersion ?? '') ??
      const AppSemVer(3, 99, 11);
  if (dev < minVer) return DeviceVersionStatus.incompatible;
  final refVer = AppSemVer.tryParse(referenceVersion ?? '') ?? AppSemVer.current;
  if (dev < refVer) return DeviceVersionStatus.needsUpdate;
  return DeviceVersionStatus.upToDate;
}

/// يختار أعلى إصدار مرجعي بين الإصدار الحالي وإصدار جهاز المالك (إن وُجد).
AppSemVer resolveReferenceAppVersion({String? ownerVersion}) {
  final current = AppSemVer.current;
  final owner = AppSemVer.tryParse((ownerVersion ?? '').trim());
  if (owner == null) return current;
  return owner > current ? owner : current;
}
