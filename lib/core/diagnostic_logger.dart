// مسجّل تشخيصي خفيف داخلي لتصنيف الأعطال الحرجة وإخفاء الأسرار.
//
// الأهداف:
//  - منع ابتلاع الأخطاء الصامت في المسارات الحرجة (`catch (_) {}`).
//  - تصنيف الأخطاء إلى فئات واضحة: network / auth_401_403 / db_error / conflict / unknown.
//  - تنقيح أي توكنات أو مفاتيح سرية قبل حفظ السجل في الذاكرة المؤقتة أو طباعته.
//  - إبقاء سجل ذاكرة دائري محدود الحجم بدون إزعاج واجهة المستخدم.
library;

import 'package:flutter/foundation.dart' show debugPrint, kDebugMode, visibleForTesting;

/// تصنيف الخطأ التشخيصي للمسارات الحرجة والمزامنة.
enum DiagnosticErrorCategory {
  network('network'),
  auth401_403('auth_401_403'),
  dbError('db_error'),
  conflict('conflict'),
  unknown('unknown');

  final String code;
  const DiagnosticErrorCategory(this.code);
}

/// سجل تشخيصي واحد خالٍ من الأسرار.
class DiagnosticEvent {
  final String timestampIso;
  final String scope;
  final DiagnosticErrorCategory category;
  final String message;
  final String error;

  const DiagnosticEvent({
    required this.timestampIso,
    required this.scope,
    required this.category,
    required this.message,
    required this.error,
  });

  Map<String, String> toMap() => {
        'ts': timestampIso,
        'scope': scope,
        'category': category.code,
        'message': message,
        'error': error,
      };

  @override
  String toString() =>
      '[${category.code}] $scope: ${message.isNotEmpty ? '$message | ' : ''}$error';
}

/// مسجّل تشخيصي خفيف يعمل داخل الذاكرة بسقف ثابت.
class DiagnosticLogger {
  DiagnosticLogger._();
  static final DiagnosticLogger instance = DiagnosticLogger._();

  static const int maxEntries = 120;
  final List<DiagnosticEvent> _buffer = <DiagnosticEvent>[];

  @visibleForTesting
  void Function(DiagnosticEvent event)? debugSink;

  static final RegExp _authQueryRe = RegExp(
    r'([?&](?:auth|access_token|id_token|refresh_token|api_?key|key|token)=)([^&\s]+)',
    caseSensitive: false,
  );
  static final RegExp _bearerRe = RegExp(
    r'(Bearer\s+)[A-Za-z0-9\-._~+/=]+',
    caseSensitive: false,
  );
  static final RegExp _ghpRe = RegExp(r'\bgh[pousr]_[A-Za-z0-9_]{12,}\b');
  static final RegExp _googleKeyRe = RegExp(r'\bAIza[0-9A-Za-z\-_]{20,}\b');
  static final RegExp _kvSecretRe = RegExp(
    r'(\b(?:password|secret|token|id_?token|access_?token|refresh_?token|client_?secret|api_?key)\s*[:=]\s*)[^\s,;"}]+',
    caseSensitive: false,
  );

  /// يطهّر النص من التوكنات والمفاتيح والروابط الموقعة قبل تسجيله.
  static String redactSecrets(String raw) {
    if (raw.isEmpty) return raw;
    var out = raw;
    out = out.replaceAllMapped(_authQueryRe, (m) => '${m[1]}[REDACTED]');
    out = out.replaceAllMapped(_bearerRe, (m) => '${m[1]}[REDACTED]');
    out = out.replaceAll(_ghpRe, '[REDACTED_TOKEN]');
    out = out.replaceAll(_googleKeyRe, '[REDACTED_KEY]');
    out = out.replaceAllMapped(_kvSecretRe, (m) => '${m[1]}[REDACTED]');
    return out;
  }

  /// هل يمثل الخطأ رفض مصادقة أو صلاحيات HTTP 401/403؟
  static bool isAuth401Or403(Object? error, {int? statusCode}) {
    if (statusCode == 401 || statusCode == 403) return true;
    if (error == null) return false;
    final lower = '$error'.toLowerCase();
    if (lower.contains('http 401') ||
        lower.contains('http 403') ||
        lower.contains('status 401') ||
        lower.contains('status 403') ||
        lower.contains('statuscode: 401') ||
        lower.contains('statuscode: 403') ||
        lower.contains('permission denied') ||
        lower.contains('unauthorized') ||
        lower.contains('forbidden') ||
        lower.contains('auth_401') ||
        lower.contains('auth_403') ||
        lower.contains('انتهت صلاحية الجلسة') ||
        lower.contains('تم رفض الوصول') ||
        lower.contains('غير مصرح')) {
      return true;
    }
    return RegExp(r'(?:^|\D)(401|403)(?:\D|$)').hasMatch(lower) &&
        (lower.contains('http') ||
            lower.contains('auth') ||
            lower.contains('token') ||
            lower.contains('permission') ||
            lower.contains('صلاحية') ||
            lower.contains('مصادقة'));
  }

  /// هل يمثل الخطأ تعذراً عابراً في الشبكة أو انقطاع اتصال؟
  static bool isTransientNetworkError(Object? error) {
    if (error == null) return false;
    final lower = '$error'.toLowerCase();
    return lower.contains('socketexception') ||
        lower.contains('timeoutexception') ||
        lower.contains('handshakeexception') ||
        lower.contains('clientexception') ||
        lower.contains('failed host lookup') ||
        lower.contains('network is unreachable') ||
        lower.contains('connection refused') ||
        lower.contains('connection reset') ||
        lower.contains('connection closed') ||
        lower.contains('connection timed out') ||
        lower.contains('software caused connection abort') ||
        lower.contains('broken pipe') ||
        lower.contains('no route to host') ||
        lower.contains('http 502') ||
        lower.contains('http 503') ||
        lower.contains('http 504') ||
        lower.contains('http 429') ||
        lower.contains('xmlhttprequest') ||
        lower.contains('timed out');
  }

  /// يصنّف أي استثناء إلى إحدى الفئات الخمس القياسية.
  static DiagnosticErrorCategory classify(Object? error, {int? statusCode}) {
    if (isAuth401Or403(error, statusCode: statusCode)) {
      return DiagnosticErrorCategory.auth401_403;
    }
    if (error == null) return DiagnosticErrorCategory.unknown;
    final lower = '$error'.toLowerCase();
    if (lower.contains('sqliteexception') ||
        lower.contains('databaseexception') ||
        lower.contains('database closed') ||
        lower.contains('database_closed') ||
        lower.contains('no such table') ||
        lower.contains('no such column') ||
        lower.contains('foreign key constraint') ||
        lower.contains('database is locked') ||
        lower.contains('sqlite_')) {
      return DiagnosticErrorCategory.dbError;
    }
    if (lower.contains('conflict') ||
        lower.contains('unique constraint') ||
        lower.contains('http 409') ||
        lower.contains('precondition failed') ||
        lower.contains('http 412') ||
        lower.contains('already exists') ||
        lower.contains('تعارض') ||
        lower.contains('collision') ||
        lower.contains('sovereign')) {
      return DiagnosticErrorCategory.conflict;
    }
    if (isTransientNetworkError(error)) {
      return DiagnosticErrorCategory.network;
    }
    return DiagnosticErrorCategory.unknown;
  }

  /// يسجّل خطأ في المخزن الدائري الداخلي مع تنقيح الأسرار وتصنيف تلقائي.
  DiagnosticEvent recordError(
    String scope,
    Object error, {
    String? message,
    int? statusCode,
    StackTrace? stackTrace,
  }) {
    final category = classify(error, statusCode: statusCode);
    final safeMsg = redactSecrets((message ?? '').trim());
    final safeErr = redactSecrets('$error'.trim());
    final event = DiagnosticEvent(
      timestampIso: DateTime.now().toUtc().toIso8601String(),
      scope: scope.trim().isEmpty ? 'app' : scope.trim(),
      category: category,
      message: safeMsg,
      error: safeErr.length > 400 ? '${safeErr.substring(0, 400)}…' : safeErr,
    );
    _buffer.add(event);
    if (_buffer.length > maxEntries) {
      _buffer.removeAt(0);
    }
    final sink = debugSink;
    if (sink != null) {
      sink(event);
    } else if (kDebugMode) {
      debugPrint('DiagnosticLogger $event');
    }
    return event;
  }

  /// نسخة قراءة فقط من آخر الأحداث التشخيصية المسجلة (من الأحدث للأقدم).
  List<DiagnosticEvent> recentEvents({
    DiagnosticErrorCategory? category,
    int limit = 50,
  }) {
    final filtered = category == null
        ? _buffer
        : _buffer.where((e) => e.category == category);
    final list = filtered.toList(growable: false).reversed.toList(growable: false);
    if (list.length <= limit) return list;
    return list.sublist(0, limit);
  }

  /// يمسح السجل الداخلي (مخصص للاختبارات فقط).
  @visibleForTesting
  void clearForTest() {
    _buffer.clear();
  }
}
