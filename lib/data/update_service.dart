// نظام التحديث المركزي.
//
// يقرأ بيان إصدار (version.json) يُنشر تلقائيًا مع كل إصدار على GitHub،
// يقارنه بإصدار التطبيق الحالي، ويقرر: لا تحديث / تحديث اختياري / تحديث إجباري.
// التنزيل والتثبيت يتمّان بفتح رابط الإصدار في المتصفح — لا نُنزّل ونُثبّت
// حزمًا تلقائيًا لأن ذلك يتطلب أذونات خطرة على أندرويد ولا يعمل في المتاجر.
import 'dart:async';
import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io' show SocketException;

import 'package:http/http.dart' as http;

import '../core/app_version.dart';
import '../core/platform_info.dart';
import 'update_installer.dart';

/// مفتاح معالج أندرويد الحالي، أو `null` إن لم نعرفه (منصّة أخرى).
///
/// يُستعمل لاختيار حزمة APK المطابقة من بيان الإصدار: الحزمة المُقسّمة
/// حسب المعالج (split-per-abi) أصغر بنحو النصف من الشاملة، فإن تعذّرت
/// معرفة المعالج رجعنا إلى الشاملة (`downloads.android`) بلا ضرر.
String? androidAbiKey() {
  if (!PlatformInfo.isAndroid) return null;
  switch (ffi.Abi.current()) {
    case ffi.Abi.androidArm64:
      return 'arm64';
    case ffi.Abi.androidArm:
      return 'armv7';
    case ffi.Abi.androidX64:
      return 'x64';
    default:
      return null;
  }
}

/// يختار رابط APK الأصغر المناسب للجهاز من خريطة `downloads` في version.json.
///
/// الترتيب: حزمة المعالج المطابق (`androidVariants.<abi>`) ← الشاملة
/// (`android`). روابط غير `https://` تُرفض، وأي نقص يرجّع `null` فيبقى
/// سلوك التحديث كما كان (فتح صفحة الإصدار).
String? pickAndroidApkUrl(Object? downloads, String? abiKey) {
  if (downloads is! Map) return null;
  if (abiKey != null) {
    final variants = downloads['androidVariants'];
    if (variants is Map) {
      final v = variants[abiKey];
      if (v is String && UpdateInstaller.isSafeHttpsUri(Uri.tryParse(v))) {
        return v;
      }
    }
  }
  final v = downloads['android'];
  return (v is String && UpdateInstaller.isSafeHttpsUri(Uri.tryParse(v)))
      ? v
      : null;
}

/// يتحقق من أن النص يمثل بصمة SHA-256 صالحة (64 محرفاً سداسياً عشرياً).
bool isValidSha256(String? value) {
  if (value == null) return false;
  return RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(value.trim());
}

/// يستخرج بصمة SHA-256 المناسبة للمنصّة والمعالج من بيان التحديث.
String? pickSha256(
  Map<String, Object?> map,
  UpdatePlatform platform,
  String? abiKey,
) {
  final variants = map['sha256Variants'];
  if (variants is Map) {
    if (platform == UpdatePlatform.android && abiKey != null) {
      final v = variants[abiKey]?.toString().trim();
      if (isValidSha256(v)) return v!.toLowerCase();
    }
    if (platform == UpdatePlatform.windows) {
      final v = variants['windows']?.toString().trim();
      if (isValidSha256(v)) return v!.toLowerCase();
    }
    if (platform == UpdatePlatform.android) {
      final v = (variants['android'] ?? variants['arm64'])?.toString().trim();
      if (isValidSha256(v)) return v!.toLowerCase();
    }
  }
  final raw = map['sha256'];
  if (raw is String && isValidSha256(raw)) {
    return raw.trim().toLowerCase();
  }
  if (raw is Map) {
    if (platform == UpdatePlatform.android && abiKey != null) {
      final v = raw[abiKey]?.toString().trim();
      if (isValidSha256(v)) return v!.toLowerCase();
    }
    final key = platform == UpdatePlatform.windows ? 'windows' : 'android';
    final v = (raw[key] ?? raw['arm64'] ?? raw['default'])?.toString().trim();
    if (isValidSha256(v)) return v!.toLowerCase();
  }
  return null;
}

/// نتيجة فحص التحديث.
enum UpdateStatus {
  /// التطبيق محدّث.
  upToDate,

  /// يوجد إصدار أحدث (اختياري).
  available,

  /// يوجد إصدار أحدث وإلزامي (الإصدار الحالي أقدم من minSupported).
  required_,

  /// تعذّر الفحص (لا شبكة / خطأ خادم / بيان تالف).
  unknown,
}

/// منصّة التنزيل المطلوبة.
enum UpdatePlatform { android, windows, other }

class UpdateInfo {
  final UpdateStatus status;
  final AppSemVer current;
  final AppSemVer? latest;

  /// أدنى إصدار مدعوم؛ أقل منه = تحديث إجباري.
  final AppSemVer? minSupported;

  /// رابط صفحة الإصدار (يُفتح في المتصفح).
  final String? releaseUrl;

  /// رابط الملف المباشر للمنصّة الحالية إن وُجد.
  final String? downloadUrl;

  /// رابط احتياطي مباشر (مرآة بديلة) للمنصّة الحالية عند تعثر الرابط الأساسي.
  final String? fallbackDownloadUrl;

  /// بصمة التجزئة الرقمية الإلزامية (SHA-256) لملف التحديث.
  final String? sha256;

  /// ملاحظات الإصدار بالعربية.
  final String notes;

  /// تاريخ النشر إن وُجد.
  final DateTime? publishedAt;

  /// سبب الفشل عند status == unknown.
  final String? error;

  const UpdateInfo({
    required this.status,
    required this.current,
    this.latest,
    this.minSupported,
    this.releaseUrl,
    this.downloadUrl,
    this.fallbackDownloadUrl,
    this.sha256,
    this.notes = '',
    this.publishedAt,
    this.error,
  });

  bool get hasUpdate =>
      status == UpdateStatus.available || status == UpdateStatus.required_;

  bool get isMandatory => status == UpdateStatus.required_;

  /// نص مختصر للعرض.
  String get headline => switch (status) {
        UpdateStatus.upToDate => 'التطبيق محدَّث',
        UpdateStatus.available => 'يتوفّر تحديث جديد',
        UpdateStatus.required_ => 'تحديث إلزامي مطلوب',
        UpdateStatus.unknown => 'تعذّر التحقق من التحديثات',
      };
}

/// مزوّد الوقت — لتسهيل الاختبار.
typedef NowFn = DateTime Function();

/// (2026-09-24) يقصّر سجل ملاحظات التحديث إلى أحدث إصدار فقط وبحد أقصى
/// [maxLines] أسطر — ويُسقط ترويسات الإصدارات القديبة (مثل `3.75.0+151`)
/// والأسطر الفارغة، فلا يُدمج أي سجل تاريخي مع سجل الإصدار الأخير.
///
/// دالة نقية (pure) يسهل اختبارها، وتُطبَّق على كل ما يصل من
/// `version.json` فلا يعتمد العرض على محتوى الخادم.
String clampReleaseNotes(String notes, {int maxLines = 3}) {
  final lines = notes
      .split(RegExp(r'\r?\n'))
      .map((l) => l.trim())
      .where((l) => l.isNotEmpty)
      // ترويسة إصدار قديم (3.75.0+151) ليست ميزة — تُسقط.
      .where((l) => !RegExp(r'^\d+\.\d+\.\d+\+\d+$').hasMatch(l))
      .take(maxLines)
      .toList();
  return lines.join('\n');
}

/// أسطر سجل التحديث جاهزة للعرض (بلا رمز النقطة في أولها).
List<String> releaseNoteLines(String notes, {int maxLines = 3}) =>
    clampReleaseNotes(notes, maxLines: maxLines)
        .split('\n')
        .map((l) => l.trim().replaceFirst(RegExp(r'^[•\-*]\s*'), ''))
        .where((l) => l.isNotEmpty)
        .toList();

class UpdateService {
  /// الرابط الافتراضي لبيان الإصدار (يُقرأ من العقدة السيادية المحصنة `/system/plus/version_manifest`
  /// في قاعدة Firebase RTDB والتي تقتصر كتابتها على حساب المشرف فقط).
  /// (2026-10-29) مسار مستقل لتطبيق «المحاسب بلاس»: تطبيق v2 يقرأ `/system/version_manifest`
  /// — الفصل يمنع أن يعرض كل تطبيق تحديثات الآخر ويُركّبها فوق مستخدميه.
  static const String kDefaultManifestUrl =
      'https://nexora-broker-default-rtdb.europe-west1.firebasedatabase.app/system/plus/version_manifest.json';

  /// رابط احتياطي على GitHub Releases للمستودع العام.
  static const String kFallbackManifestUrl =
      'https://github.com/iggdigd218-dev/almohaseb-plus/releases/download/latest/version.json';

  /// (دفعة التحديث) مرآة الثقة الوسيطة على GitHub Pages: نفس محتوى بيان
  /// إصدار `latest` (يُنشر آلياً مع كل بناء) لكن على نطاق لا يحجب github.com
  /// — وهو النطاق الذي تُقرأ منه التنزيلات أصلاً في الشبكات المحجوبة.
  /// الترتيب: العقدة السيادية ← هذه المرآة ← GitHub Releases.
  static const String kMirrorManifestUrl =
      'https://iggdigd218-dev.github.io/almohaseb-plus/version.json';

  /// صفحة الإصدار الرسمية (احتياطي إذا لم يذكر البيان رابطًا).
  static const String kFallbackReleaseUrl =
      'https://github.com/iggdigd218-dev/almohaseb-plus/releases/latest';

  final String manifestUrl;
  final http.Client Function() _clientFactory;
  final AppSemVer current;
  final UpdatePlatform platform;
  final Duration timeout;

  UpdateService({
    String? manifestUrl,
    http.Client Function()? clientFactory,
    AppSemVer? current,
    UpdatePlatform? platform,
    this.timeout = const Duration(seconds: 10),
  })  : manifestUrl = manifestUrl ?? kDefaultManifestUrl,
        _clientFactory = clientFactory ?? (() => http.Client()),
        current = current ?? AppSemVer.current,
        platform = platform ?? detectPlatform();

  static UpdatePlatform detectPlatform() {
    if (PlatformInfo.isAndroid) return UpdatePlatform.android;
    if (PlatformInfo.isWindows) return UpdatePlatform.windows;
    return UpdatePlatform.other;
  }

  /// يفحص وجود تحديث. لا يرمي استثناءً أبدًا — يُعيد status=unknown عند الفشل.
  Future<UpdateInfo> check() async {
    // مصدر مخصص (اختبارات/بناء خاص): لا سلاسل احتياطية.
    if (manifestUrl != kDefaultManifestUrl) {
      return _fetchFromUrl(manifestUrl);
    }
    // (متانة القناة) للرابط الافتراضي حصريًا: نجلب المصادر الثلاثة **بالتوازي**
    // — العقدة السيادية، مرآة GitHub Pages، ثم GitHub Releases — ونُعمل الأحدث
    // إصدارًا منها. فتأخر أحدها أو حجبه لا يجمّد قناة التحديث، وزمن الفحص يبقى
    // مهلة واحدة لا ثلاث (مهم على شبكات المحمول البطيئة).
    final sources = <String>{
      manifestUrl,
      kMirrorManifestUrl,
      if (kFallbackManifestUrl != kDefaultManifestUrl &&
          kFallbackManifestUrl != kMirrorManifestUrl)
        kFallbackManifestUrl,
    }.toList();
    final results = await Future.wait(sources.map(_fetchFromUrl));
    var info = results.first;
    for (final candidate in results.skip(1)) {
      info = _newerOf(info, candidate);
    }
    return info;
  }

  /// الأحدث بين بيانين: يُقدَّم الأعلى إصدارًا، وعند التساوي الأحدث نشرًا.
  /// البيان المجهول (فشل جلب) لا يُقدَّم إلا إذا كان الآخر مجهولًا أيضًا.
  UpdateInfo _newerOf(UpdateInfo a, UpdateInfo b) {
    final aOk = a.status != UpdateStatus.unknown && a.latest != null;
    final bOk = b.status != UpdateStatus.unknown && b.latest != null;
    if (aOk && bOk) {
      final cmp = a.latest!.compareTo(b.latest!);
      if (cmp != 0) return cmp > 0 ? a : b;
      final ap = a.publishedAt ?? DateTime.fromMillisecondsSinceEpoch(0);
      final bp = b.publishedAt ?? DateTime.fromMillisecondsSinceEpoch(0);
      return !bp.isBefore(ap) && bp.isAfter(ap) ? b : a;
    }
    return bOk ? b : a;
  }

  Future<UpdateInfo> _fetchFromUrl(String targetUrl) async {
    final isOfficialSource = manifestUrl == kDefaultManifestUrl;
    final uri = Uri.tryParse(targetUrl);
    final validInitial = isOfficialSource
        ? UpdateInstaller.isTrustedUpdateUrl(targetUrl)
        : UpdateInstaller.isSafeHttpsUri(uri);
    if (!validInitial || uri == null) {
      return UpdateInfo(
        status: UpdateStatus.unknown,
        current: current,
        error: 'رابط بيان التحديث غير صالح (يجب أن يكون https).',
      );
    }
    // كسر كاش CDN الوسيط: GitHub/Fastly قد يخدمان version.json قديماً
    // لدقائق بعد النشر — معامل عشوائي لكل طلب يضمن قراءة أحدث بيان.
    var currentUri = uri.replace(queryParameters: {
      ...uri.queryParameters,
      't': '${DateTime.now().millisecondsSinceEpoch}',
    });
    final client = _clientFactory();
    try {
      http.Response? finalRes;
      for (var hop = 0; hop <= 5; hop++) {
        final req = http.Request('GET', currentUri)
          ..followRedirects = false
          ..headers.addAll({
            'Accept': 'application/json',
            'Cache-Control': 'no-cache',
          });
        final streamed = await client.send(req).timeout(timeout);
        if (streamed.statusCode >= 300 && streamed.statusCode < 400) {
          final loc = streamed.headers['location'];
          try {
            await streamed.stream.drain<void>();
          } catch (_) {}
          if (loc == null || loc.trim().isEmpty) {
            return UpdateInfo(
              status: UpdateStatus.unknown,
              current: current,
              error: 'تحويل رابط بيان التحديث غير صالح.',
            );
          }
          final nextUri = currentUri.resolve(loc.trim());
          final okNext = isOfficialSource
              ? UpdateInstaller.isTrustedUpdateUrl(nextUri.toString())
              : UpdateInstaller.isSafeHttpsUri(nextUri);
          if (!okNext) {
            return UpdateInfo(
              status: UpdateStatus.unknown,
              current: current,
              error: 'تم رفض إعادة توجيه بيان التحديث إلى رابط غير موثوق.',
            );
          }
          currentUri = nextUri;
          continue;
        }
        finalRes = await http.Response.fromStream(streamed);
        break;
      }
      if (finalRes == null) {
        return UpdateInfo(
          status: UpdateStatus.unknown,
          current: current,
          error: 'تجاوز عدد إعادة التوجيهات المسموح بها.',
        );
      }
      final res = finalRes;
      if (res.statusCode < 200 || res.statusCode >= 300) {
        return UpdateInfo(
          status: UpdateStatus.unknown,
          current: current,
          error: 'الخادم أعاد الرمز ${res.statusCode}.',
        );
      }
      // نفكّ البايتات بـ UTF-8 صراحةً: GitHub يقدّم version.json بنوع
      // application/octet-stream بلا charset، فتتراجع res.body إلى Latin-1
      // ويتشوّه النص العربي في الملاحظات (Ø§Ù…). allowMalformed حمايةً من بايتات شاذة.
      return _parse(utf8.decode(res.bodyBytes, allowMalformed: true));
    } on SocketException {
      return UpdateInfo(
        status: UpdateStatus.unknown,
        current: current,
        error: 'تعذّر الاتصال بالإنترنت.',
      );
    } on TimeoutException {
      return UpdateInfo(
        status: UpdateStatus.unknown,
        current: current,
        error: 'انتهت مهلة الاتصال.',
      );
    } on http.ClientException catch (e) {
      final msg = e.message.toLowerCase();
      if (msg.contains('socketexception') ||
          msg.contains('failed host lookup') ||
          msg.contains('connection refused') ||
          msg.contains('network') ||
          msg.contains('connection closed') ||
          msg.contains('connection reset')) {
        return UpdateInfo(
          status: UpdateStatus.unknown,
          current: current,
          error: 'تعذّر الاتصال بالإنترنت.',
        );
      }
      return UpdateInfo(
        status: UpdateStatus.unknown,
        current: current,
        error: 'خطأ في خادم التحديثات (${e.message}).',
      );
    } catch (e) {
      return UpdateInfo(
        status: UpdateStatus.unknown,
        current: current,
        error: 'تعذّر فحص التحديثات: $e',
      );
    } finally {
      client.close();
    }
  }

  UpdateInfo _parse(String body) {
    Object? decoded;
    try {
      decoded = jsonDecode(body);
    } catch (_) {
      return UpdateInfo(
        status: UpdateStatus.unknown,
        current: current,
        error: 'بيان التحديث تالف.',
      );
    }
    if (decoded is! Map) {
      return UpdateInfo(
        status: UpdateStatus.unknown,
        current: current,
        error: 'بيان التحديث بصيغة غير متوقعة.',
      );
    }
    final map = Map<String, Object?>.from(decoded);
    final latest = AppSemVer.tryParse('${map['version'] ?? ''}');
    if (latest == null) {
      return UpdateInfo(
        status: UpdateStatus.unknown,
        current: current,
        error: 'بيان التحديث لا يحتوي رقم إصدار صالح.',
      );
    }
    final sha256 = pickSha256(map, platform, androidAbiKey());
    final minSupported = AppSemVer.tryParse('${map['minSupported'] ?? ''}');
    final abiKey = androidAbiKey();
    final downloads = map['downloads'];
    String? downloadUrl;
    if (downloads is Map) {
      if (platform == UpdatePlatform.android) {
        // حزمة المعالج المطابق (أصغر بنحو النصف) والشاملة بديلاً آمناً.
        final candidate = pickAndroidApkUrl(downloads, abiKey);
        if (candidate != null &&
            UpdateInstaller.isTrustedUpdateUrl(candidate)) {
          downloadUrl = candidate;
        }
      } else if (platform == UpdatePlatform.windows) {
        final v = downloads['windows'];
        if (v is String && UpdateInstaller.isTrustedUpdateUrl(v)) {
          downloadUrl = v.trim();
        }
      }
    }
    String? fallbackDownloadUrl;
    final mirrorMap = map['downloadsMirror'];
    final githubFallbackMap = map['downloadsFallbackGithub'];
    if (mirrorMap is Map) {
      if (platform == UpdatePlatform.android) {
        final candidate = pickAndroidApkUrl(mirrorMap, abiKey);
        if (candidate != null &&
            UpdateInstaller.isTrustedUpdateUrl(candidate)) {
          fallbackDownloadUrl = candidate;
        }
      } else if (platform == UpdatePlatform.windows) {
        final v = mirrorMap['windows'];
        if (v is String && UpdateInstaller.isTrustedUpdateUrl(v)) {
          fallbackDownloadUrl = v.trim();
        }
      }
    }
    if (fallbackDownloadUrl == null && githubFallbackMap is Map) {
      if (platform == UpdatePlatform.android) {
        final candidate = pickAndroidApkUrl(githubFallbackMap, abiKey);
        if (candidate != null &&
            UpdateInstaller.isTrustedUpdateUrl(candidate)) {
          fallbackDownloadUrl = candidate;
        }
      } else if (platform == UpdatePlatform.windows) {
        final v = githubFallbackMap['windows'];
        if (v is String && UpdateInstaller.isTrustedUpdateUrl(v)) {
          fallbackDownloadUrl = v.trim();
        }
      }
    }
    // إعطاء الأولوية للرابط المباشر مع الاحتفاظ بمرآة Fastly (github.io) كمسار سريع بديل.
    final dlHost = downloadUrl != null
        ? (Uri.tryParse(downloadUrl)?.host.toLowerCase() ?? '')
        : '';
    if (downloadUrl != null &&
        (dlHost == 'iggdigd218-dev.github.io' ||
            dlHost == 'nexora-broker.web.app')) {
      final previousMirror = downloadUrl;
      if (platform == UpdatePlatform.windows ||
          downloadUrl.endsWith('NexoraSetup.exe')) {
        downloadUrl =
            'https://github.com/iggdigd218-dev/almohaseb-plus/releases/download/latest/NexoraSetup.exe';
      } else {
        final apkName = downloadUrl.endsWith('nexora-armv7.apk') ||
                abiKey == 'armv7'
            ? 'nexora-armv7.apk'
            : 'Almohaseb-Plus-arm64.apk';
        downloadUrl =
            'https://github.com/iggdigd218-dev/almohaseb-plus/releases/download/latest/$apkName';
      }
      fallbackDownloadUrl = previousMirror;
    }
    if (fallbackDownloadUrl == null &&
        platform == UpdatePlatform.android &&
        downloadUrl != null) {
      final apkName =
          abiKey == 'armv7' ? 'nexora-armv7.apk' : 'Almohaseb-Plus-arm64.apk';
      final host = Uri.tryParse(downloadUrl)?.host.toLowerCase() ?? '';
      if (host == 'iggdigd218-dev.github.io') {
        fallbackDownloadUrl =
            'https://github.com/iggdigd218-dev/almohaseb-plus/releases/download/latest/$apkName';
      } else if (host == 'github.com') {
        final vdir =
            '${latest.major}.${latest.minor}.${latest.patch}-${latest.build}';
        fallbackDownloadUrl =
            'https://iggdigd218-dev.github.io/almohaseb-plus/releases/$vdir/$apkName';
      }
    }
    // احتياطي لويندوز: إذا كان البيان بلا رابط مباشر أو مرآة لويندوز
    if (platform == UpdatePlatform.windows) {
      downloadUrl ??=
          'https://github.com/iggdigd218-dev/almohaseb-plus/releases/download/latest/NexoraSetup.exe';
      if (fallbackDownloadUrl == null ||
          fallbackDownloadUrl == downloadUrl) {
        final vdir =
            '${latest.major}.${latest.minor}.${latest.patch}-${latest.build}';
        fallbackDownloadUrl =
            'https://iggdigd218-dev.github.io/almohaseb-plus/releases/$vdir/NexoraSetup.exe';
      }
    }
    final release = map['releaseUrl'];
    final releaseUrl =
        (release is String && UpdateInstaller.isTrustedUpdateUrl(release))
            ? release.trim()
            : kFallbackReleaseUrl;

    final status = () {
      if (minSupported != null && current < minSupported) {
        return UpdateStatus.required_;
      }
      // مقارنة صريحة لرقم البناء: تطابق major.minor.patch مع بناء أحدث
      // (مثل 3.50.0+86 → 3.50.0+87) = تحديث متاح فوراً. (compareTo يشمل
      // build أصلاً — هذا التصريح توثيق وضمانة ضد أي تعديل مستقبلي.)
      if (latest.major == current.major &&
          latest.minor == current.minor &&
          latest.patch == current.patch &&
          latest.build > current.build) {
        return UpdateStatus.available;
      }
      if (latest > current) return UpdateStatus.available;
      return UpdateStatus.upToDate;
    }();

    return UpdateInfo(
      status: status,
      current: current,
      latest: latest,
      minSupported: minSupported,
      releaseUrl: releaseUrl,
      downloadUrl: downloadUrl,
      fallbackDownloadUrl: fallbackDownloadUrl,
      sha256: sha256,
      // (2026-09-24) سجل التحديث مقتضب: أحدث إصدار فقط، ٣ أسطر كحد أقصى.
      notes: clampReleaseNotes('${map['notes'] ?? ''}'),
      publishedAt: DateTime.tryParse('${map['publishedAt'] ?? ''}'),
    );
  }
}
