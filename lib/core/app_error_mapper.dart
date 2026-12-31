import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';

import '../data/sync/error_localization_mapper.dart';
import 'l10n.dart';

/// المترجم الموحّد للأخطاء (Global Arabic Error Mapper):
/// يحوّل كافة الاستثناءات التقنية وأكواد HTTP و Firebase و SQLite والشبكة
/// إلى رسائل عربية واضحة وقابلة للتنفيذ للمستخدم النهائي، مع حجب أي
/// StackTrace أو أكواد برمجية خام (404 / 500 / Exceptions).
class AppErrorMapper {
  AppErrorMapper._();

  static const String notFoundMessage =
      'تعذر العثور على البيانات المطلوبة، قد تكون حُذفت أو نُقلت.';
  static const String permissionDeniedMessage =
      'ليس لديك الصلاحية لتنفيذ هذا الإجراء، يرجى مراجعة مدير النظام.';

  /// رفض الخادم السحابي للكتابة (401/403) — ليس نقص صلاحية داخلية للمستخدم،
  /// بل انقطاع الهوية السحابية أو قواعد RTDB غير منشورة. الرسالة كانت تُترجم
  /// إلى «راجع مدير النظام» على جهاز المالك نفسه، فيُبحث عن صلاحية لا وجود لها.
  static const String cloudAuthRejectedMessage =
      'تعذّر إتمام العملية على السحابة: رفض الخادم الطلب (HTTP 401/403). '
      'هذا ليس نقصاً في صلاحياتك — بل الهوية السحابية لهذا الجهاز غير فعّالة. '
      'تحقّق من: (١) تسجيل الدخول بحساب Google من الإعدادات ← حساب المؤسسة، '
      '(٢) اتصال الإنترنت، ثم أعد المحاولة.';
  static const String serverErrorMessage =
      'حدث خطأ غير متوقع في الخادم، يرجى المحاولة بعد قليل.';
  static const String networkErrorMessage =
      'فشل الاتصال بالشبكة، يرجى التحقق من اتصالك بالإنترنت والمحاولة مجدداً.';
  static const String dbConstraintMessage =
      'تعذر إتمام العملية بسبب تعارض في البيانات المسجلة.';
  static const String genericErrorMessage =
      'تعذر إتمام العملية حالياً، يرجى المحاولة مرة أخرى.';

  /// هل الرسالة صيغت مسبقاً بواسطة طبقة السحابة (`CloudJoin`) كتشخيص واضح
  /// باللغة العربية وخالية من الآثار البرمجية الخام؟ تُعرض كما هي دون بتر أو
  /// استبدال برسالة عامة.
  static bool _isPreformattedCloudDiagnostic(String raw, String lower) {
    if (lower.contains('stacktrace') ||
        lower.contains('#0 ') ||
        lower.contains('http://') ||
        lower.contains('https://')) {
      return false;
    }
    return raw.contains('رفضت السحابة') ||
        raw.contains('انتهت صلاحية هوية هذا الجهاز على السحابة') ||
        raw.contains('لا توجد هوية سحابية فعّالة') ||
        raw.startsWith('❌ فشل ');
  }

  /// هل الخطأ يمثل رفض مصادقة/صلاحية فعلياً من طبقة السحابة (401/403/Token)؟
  /// لا نصنّف أخطاء HTTP 400/404/500 أو فشل الرفع العام كخطأ هوية سحابية 401/403.
  static bool _isCloudAuthFailure(String raw, String lower, String upper) {
    if (lower.contains('cloud-auth-failed') ||
        lower.contains('فشل المصادقة مع السحابة') ||
        lower.contains('رفضت السحابة') ||
        lower.contains('انتهت صلاحية هوية') ||
        lower.contains('لا توجد هوية سحابية') ||
        lower.contains('database.rules.json') ||
        lower.contains('ليس نقصاً في صلاحيتك') ||
        lower.contains('هوية الجهاز السحابية') ||
        upper.contains('INVALID_ID_TOKEN') ||
        upper.contains('ID_TOKEN_EXPIRED') ||
        upper.contains('TOKEN_EXPIRED') ||
        upper.contains('AUTH_REVOKED')) {
      return true;
    }
    final has401Or403 = RegExp(r'\b(401|403)\b').hasMatch(raw);
    if (!has401Or403) return false;
    return lower.contains('cloud-http-') ||
        lower.contains('subscription-http-') ||
        lower.contains('subscription-put-http-') ||
        lower.contains('فشل الرفع إلى السحابة') ||
        lower.contains('تعذّر الاتصال بالسحابة') ||
        lower.contains('firebase realtime database') ||
        lower.contains('مساحة العمل السحابية') ||
        lower.contains('join-sse-http-') ||
        lower.contains('rtdb');
  }

  /// رسالة السحابة، مع ذكر كود الحالة إن وُجد ليُميّز 401 (هوية منتهية) عن
  /// 403 (قواعد RTDB ترفض الكتابة) — بلا كشف أي تفاصيل تقنية أخرى.
  static String _cloudAuthFailureMessage(String raw, {bool isEn = false}) {
    final m = RegExp(r'\b(401|403)\b').firstMatch(raw);
    if (m == null) {
      return isEn
          ? 'Cloud operation failed: server rejected the request (HTTP 401/403). '
              'Sign in with Google from Settings -> Workspace Account, check internet connection, and retry.'
          : cloudAuthRejectedMessage;
    }
    final code = m.group(1)!;
    if (code == '403') {
      return isEn
          ? 'Cloud rejected write access (HTTP 403) even though you are the workspace owner — '
              'Firebase Realtime Database rules may not be deployed yet, or this device cloud identity changed.'
          : 'رفضت السحابة الكتابة (HTTP 403) رغم أنك مالك المنشأة — '
              'السبب غالباً أن قواعد Firebase Realtime Database لم تُنشر بعد على '
              'المشروع، أو أن الهوية السحابية لهذا الجهاز تغيّرت. '
              'تأكد من نشر ملف firebase/database.rules.json، ثم أعد المحاولة.';
    }
    return isEn
        ? 'This device cloud session expired (HTTP 401). Sign in with Google from Settings -> Workspace Account and retry.'
        : 'انتهت صلاحية هوية هذا الجهاز على السحابة (HTTP 401). '
            'سجّل الدخول بحساب Google من الإعدادات ← حساب المؤسسة ثم أعد المحاولة.';
  }

  /// تحويل أي خطأ أو استثناء إلى رسالة واضحة وخالية من الأكواد الخام.
  static String toUserFriendlyMessage(
    dynamic error, [
    String? fallback,
    bool isEn = false,
  ]) {
    String pick(String ar, String en) => isEn ? en : ar;
    final defaultGeneric = pick(
      genericErrorMessage,
      'Could not complete the operation right now. Please try again.',
    );
    if (error == null) {
      return fallback ?? defaultGeneric;
    }

    final raw = error.toString().trim();
    if (raw.isEmpty) {
      return fallback ?? defaultGeneric;
    }

    final lower = raw.toLowerCase();

    // 0. Clock Skew / Handshake
    if (lower.contains('certificate is not yet valid') ||
        lower.contains('certificate has expired') ||
        lower.contains('cert_date_invalid') ||
        lower.contains('handshake.cc')) {
      return pick(
        'تاريخ أو وقت الهاتف غير مضبوط بدقة: يرجى تفعيل «ضبط الوقت والتاريخ تلقائياً» من إعدادات الهاتف لتخطي خطأ التشفير والاتصال بأمان.',
        'Device date or time is inaccurate. Enable "Set time and date automatically" in device settings to connect securely.',
      );
    }

    if (error is SocketException ||
        error is TimeoutException ||
        error is HandshakeException ||
        error is TlsException) {
      return pick(
        networkErrorMessage,
        'Network connection failed. Check your internet connection and try again.',
      );
    }

    final upper = raw.toUpperCase();

    // 1. Network / Timeout
    if (lower.contains('socketexception') ||
        lower.contains('timeoutexception') ||
        lower.contains('failed host lookup') ||
        lower.contains('network is unreachable') ||
        lower.contains('connection refused') ||
        lower.contains('connection reset') ||
        lower.contains('connection closed') ||
        lower.contains('clientexception') ||
        lower.contains('handshakeexception') ||
        lower.contains('xmlhttprequest error') ||
        upper.contains('NETWORK_ERROR') ||
        lower.contains('network error') ||
        lower.contains('no address associated with hostname')) {
      return pick(
        networkErrorMessage,
        'Network connection failed. Check your internet connection and try again.',
      );
    }

    // 2. Firebase Auth Errors
    if (upper.contains('USER-NOT-FOUND') ||
        upper.contains('USER_NOT_FOUND') ||
        upper.contains('EMAIL_NOT_FOUND')) {
      return pick(
        'لا يوجد حساب مسجل بهذا البريد الإلكتروني.',
        'No account is registered with this email address.',
      );
    }
    if (upper.contains('WRONG-PASSWORD') ||
        upper.contains('WRONG_PASSWORD') ||
        upper.contains('INVALID_PASSWORD')) {
      return pick(
        'كلمة المرور غير صحيحة، يرجى التأكد وإعادة المحاولة.',
        'Incorrect password. Please check and try again.',
      );
    }
    if (upper.contains('INVALID-CREDENTIAL') ||
        upper.contains('INVALID_LOGIN_CREDENTIALS') ||
        upper.contains('INVALID_CREDENTIALS_OR_NOT_FOUND')) {
      return pick(
        'بيانات تسجيل الدخول غير صحيحة، يرجى التحقق من البريد الإلكتروني وكلمة المرور.',
        'Invalid sign-in credentials. Check your email and password.',
      );
    }
    if (upper.contains('TOO-MANY-REQUESTS') ||
        upper.contains('TOO_MANY_ATTEMPTS_TRY_LATER')) {
      return pick(
        'تم حظر المحاولات مؤقتاً لكثرة الطلبات، يرجى الانتظار قليلاً ثم المحاولة.',
        'Too many attempts. Please wait a moment and try again.',
      );
    }
    if (upper.contains('EMAIL-ALREADY-IN-USE') ||
        upper.contains('EMAIL_EXISTS')) {
      return pick(
        'هذا البريد الإلكتروني مسجل مسبقاً، يمكنك تسجيل الدخول به مباشرة.',
        'This email is already registered. You can sign in directly.',
      );
    }
    if (upper.contains('INVALID-EMAIL') || upper.contains('INVALID_EMAIL')) {
      return pick(
        'صيغة البريد الإلكتروني غير صحيحة.',
        'Invalid email format.',
      );
    }
    if (upper.contains('WEAK-PASSWORD') || upper.contains('WEAK_PASSWORD')) {
      return pick(
        'كلمة المرور ضعيفة، يرجى اختيار كلمة مرور مكونة من 6 أحرف على الأقل.',
        'Weak password. Please choose at least 6 characters.',
      );
    }
    if (upper.contains('USER-DISABLED') || upper.contains('USER_DISABLED')) {
      return pick(
        'تم إيقاف هذا الحساب من قِبل الإدارة، يرجى التواصل مع الدعم الفني.',
        'This account has been disabled by administration. Please contact support.',
      );
    }

    // 2.5 Google Drive Errors
    if (lower.contains('googledriveexception') ||
        lower.contains('drive') ||
        raw.contains('Google Drive') ||
        raw.contains('النسخة') ||
        raw.contains('النسخ') ||
        lower.contains('backup') ||
        lower.contains('insufficientpermissions')) {
      if (lower.contains('لم يتم منح') ||
          upper.contains('PERMISSION_DENIED') ||
          upper.contains('FORBIDDEN') ||
          lower.contains('unauthorized') ||
          lower.contains('scope') ||
          lower.contains('insufficient') ||
          RegExp(r'\b(401|403)\b').hasMatch(raw)) {
        return pick(
          'لم يتم منح إذن الوصول إلى مساحة Google Drive: يرجى الموافقة على منح إذن Drive عند ظهوره، أو استخدام خيار «رفع / حفظ في تطبيق Google Drive» في الأسفل.',
          'Google Drive access permission was not granted. Please approve the Drive prompt or use "Upload / Save in Google Drive App" below.',
        );
      }
    }

    // 3. Permissions & Cloud Auth
    if (_isPreformattedCloudDiagnostic(raw, lower)) {
      return raw
          .replaceFirst(
            RegExp(
              r'^(Exception|StateError|FormatException|ArgumentError|UnsupportedError|Error)\s*:\s*',
              caseSensitive: false,
            ),
            '',
          )
          .trim();
    }
    if (_isCloudAuthFailure(raw, lower, upper)) {
      return _cloudAuthFailureMessage(raw, isEn: isEn);
    }
    if (upper.contains('PERMISSION_DENIED') ||
        upper.contains('PERMISSION-DENIED') ||
        lower.contains('permission denied') ||
        lower.contains('unauthorized') ||
        lower.contains('forbidden') ||
        RegExp(r'\b(401|403)\b').hasMatch(raw)) {
      return pick(
        permissionDeniedMessage,
        'You do not have permission to perform this action. Please contact the administrator.',
      );
    }

    // 4. Not Found (404)
    if (upper.contains('NOT_FOUND') ||
        upper.contains('NOT-FOUND') ||
        lower.contains('not found') ||
        RegExp(r'\b404\b').hasMatch(raw)) {
      return pick(
        notFoundMessage,
        'Requested data was not found. It may have been deleted or moved.',
      );
    }

    // 5. Server Errors (5xx)
    if (upper.contains('INTERNAL_SERVER_ERROR') ||
        upper.contains('SERVER_ERROR') ||
        lower.contains('internal server error') ||
        lower.contains('bad gateway') ||
        lower.contains('service unavailable') ||
        lower.contains('gateway timeout') ||
        RegExp(r'\b(500|502|503|504)\b').hasMatch(raw)) {
      return pick(
        serverErrorMessage,
        'Unexpected server error occurred. Please try again shortly.',
      );
    }

    // 6. Database Errors
    final missingCol = RegExp(r'no column named ([A-Za-z0-9_]+)')
        .firstMatch(raw)
        ?.group(1);
    if (lower.contains('no such column') ||
        lower.contains('no column named') ||
        lower.contains('no such table') ||
        lower.contains('has no column named')) {
      return missingCol != null
          ? pick(
              'تعذّر إتمام العملية لأن بنية قاعدة البيانات أقدم من التطبيق '
              '(الحقل الناقص: $missingCol). حدّث التطبيق أو أعد تشغيله '
              'لتحديث قاعدة البيانات تلقائياً، ثم أعد المحاولة.',
              'Operation failed because the database schema is older than the app '
              '(missing column: $missingCol). Update or restart the app to migrate automatically.',
            )
          : pick(
              'تعذّر إتمام العملية لأن بنية قاعدة البيانات تحتاج تحديثاً. '
              'أعد تشغيل التطبيق لتحديث قاعدة البيانات تلقائياً ثم أعد المحاولة.',
              'Operation failed because the database schema needs an update. Restart the app and retry.',
            );
    }
    if (lower.contains('database is locked') ||
        lower.contains('database is busy')) {
      return pick(
        'قاعدة البيانات مشغولة بعملية أخرى الآن. انتظر ثانيتين وأعد المحاولة.',
        'Database is busy with another operation. Wait a couple of seconds and try again.',
      );
    }
    if (lower.contains('unique constraint')) {
      if (lower.contains('items.sku')) {
        return pick(
          'الباركود مستخدم مسبقاً لصنف آخر. استخدم باركوداً مختلفاً.',
          'This barcode is already used by another item. Please use a different barcode.',
        );
      }
      if (lower.contains('item_categories')) {
        return pick(
          'توجد فئة بهذا الاسم مسبقاً في نفس المستوى. اختر اسماً آخر.',
          'A category with this name already exists at this level. Choose another name.',
        );
      }
      return pick(
        'هذه القيمة مسجّلة مسبقاً ولا يمكن تكرارها. عدّل القيمة ثم أعد المحاولة.',
        'This value is already registered and cannot be duplicated. Modify it and try again.',
      );
    }
    if (lower.contains('foreign key constraint')) {
      return pick(
        'تعذّر الحفظ لأن أحد العناصر المرتبطة (القسم أو الفئة أو الحساب) '
        'لم يعد موجوداً. أعد اختياره ثم احفظ.',
        'Could not save because a linked item (category, section, or account) no longer exists. Reselect it and save.',
      );
    }
    if (lower.contains('not null constraint') ||
        lower.contains('check constraint')) {
      return pick(
        'حقل إلزامي تُرك فارغاً أو قيمته غير صالحة. أكمل الحقول الإجبارية ثم احفظ.',
        'A required field was left empty or has an invalid value. Fill in required fields and save.',
      );
    }
    if (lower.contains('constraint failed')) {
      return pick(
        'تعذّر الحفظ بسبب قاعدة تحقق في البيانات (قيمة غير مسموحة). '
        'راجع القيم المدخلة ثم أعد المحاولة.',
        'Save failed due to a data validation rule. Review the entered values and try again.',
      );
    }
    if (lower.contains('disk') && lower.contains('full')) {
      return pick(
        'مساحة التخزين على الجهاز ممتلئة. فرّغ مساحة ثم أعد المحاولة.',
        'Device storage is full. Free up some space and try again.',
      );
    }
    if (lower.contains('sqliteexception') ||
        lower.contains('databaseexception')) {
      return pick(
        'تعذّر تنفيذ العملية على قاعدة البيانات. أعد المحاولة، وإن تكرّر '
        'أعد تشغيل التطبيق وأبلغ الدعم الفني مع وقت حدوث المشكلة.',
        'Database operation failed. Retry, and if it persists restart the app and contact support.',
      );
    }

    // 7. Sync Error Mapper
    final mappedBySync = ErrorLocalizationMapper.map(error).arabicExplanation;
    if (mappedBySync !=
        'حدث خطأ غير متوقع أثناء معالجة البيانات، يرجى تكرار المحاولة أو إبلاغ الدعم الفني.') {
      return isEn
          ? const AppLocalizations(Locale('en')).text(mappedBySync)
          : mappedBySync;
    }

    // 8. Strip technical prefixes and stack traces
    var cleaned = raw
        .replaceFirst(
          RegExp(
            r'^(Exception|StateError|FormatException|ArgumentError|UnsupportedError|Error)\s*:\s*',
            caseSensitive: false,
          ),
          '',
        )
        .split('\n')
        .first
        .trim();

    final hasArabic = RegExp(r'[\u0600-\u06FF]').hasMatch(cleaned);
    final hasRawTech = RegExp(
      r'(Exception|StackTrace|#0\s|http://|https://|statusCode|status\s*code|errno\s*=|\b404\b|\b500\b|\b502\b|\b403\b|\b401\b)',
      caseSensitive: false,
    ).hasMatch(cleaned);

    if (!hasRawTech && cleaned.isNotEmpty) {
      return isEn && hasArabic
          ? const AppLocalizations(Locale('en')).text(cleaned)
          : cleaned;
    }

    if (hasArabic && hasRawTech) {
      final colonIdx = cleaned.indexOf(':');
      if (colonIdx > 0) {
        final prefix = cleaned.substring(0, colonIdx).trim();
        final tail = cleaned.substring(colonIdx + 1).trim();
        final tailMapped = toUserFriendlyMessage(tail, '', isEn);
        if (tailMapped.isNotEmpty && tailMapped != defaultGeneric) {
          return tailMapped;
        }
        if (RegExp(r'[\u0600-\u06FF]').hasMatch(prefix) &&
            !RegExp(r'[A-Za-z]{4,}').hasMatch(prefix)) {
          return isEn
              ? '${const AppLocalizations(Locale('en')).text(prefix)} — Please try again.'
              : '$prefix — يرجى المحاولة مرة أخرى.';
        }
      }
    }

    return fallback ?? defaultGeneric;
  }
}
