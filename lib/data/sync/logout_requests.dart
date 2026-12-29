// (3.70 — المرحلة 5) طلبات خروج الموظفين المؤمَّنة.
//
// الموظف/العضو لا يخرج فوراً: الضغط على «تسجيل الخروج» يحوَّل إلى طلب
// موافقة يُرسل إلى المدير أو الوكيل عبر السحابة (عقدة logout_requests ضمن
// مساحة العمل)، ويبقى جهاز الموظف يعمل حتى الاعتماد. المدير/الوكيل نفسه
// لا يخرج إلا بعد تحقق أمان الجهاز (بصمة/قفل شاشة) وتعيين وكيل.
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../repository.dart';
import 'firebase_auth_service.dart';

import '../../core/diagnostic_logger.dart';
class LogoutRequestInfo {
  final String id;
  final String email;
  final String name;
  final String deviceId;
  final String status; // pending | approved | rejected
  final int createdAtMs;

  const LogoutRequestInfo({
    required this.id,
    required this.email,
    required this.name,
    this.deviceId = '',
    required this.status,
    required this.createdAtMs,
  });

  factory LogoutRequestInfo.fromMap(String id, Map<String, dynamic> m) =>
      LogoutRequestInfo(
        id: '${m['id'] ?? id}',
        email: '${m['email'] ?? ''}',
        name: '${m['name'] ?? ''}',
        deviceId: '${m['deviceId'] ?? m['device_id'] ?? ''}',
        status: '${m['status'] ?? 'pending'}',
        createdAtMs: int.tryParse('${m['createdAt'] ?? ''}') ?? 0,
      );

  bool get isPending => status == 'pending';
  bool get isApproved => status == 'approved';
  bool get isRejected => status == 'rejected';
}

class LogoutRequests {
  LogoutRequests._();

  static String _root(String base, String ws) =>
      '${base.replaceAll(RegExp(r'/+$'), '')}/workspaces/${Uri.encodeComponent(ws)}';

  static Future<String?> _ensureToken({
    Repo? repo,
    String workspaceId = '',
  }) async {
    var t = FirebaseAuthRest.cachedIdToken;
    if (t != null && t.isNotEmpty) return t;
    if (repo != null && workspaceId.trim().isNotEmpty) {
      try {
        await FirebaseAuthRest.ensureScopedAnonymous(repo, workspaceId.trim());
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('logout_requests.L61', e, stackTrace: st);
      }
    }
    try {
      t = await FirebaseAuthRest.cloudIdToken();
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('logout_requests.L65', e, stackTrace: st);
    }
    return t;
  }

  static Uri _authedUrl(String url, String? token) {
    final uri = Uri.parse(url);
    if (token == null || token.isEmpty) return uri;
    final q = Map<String, String>.from(uri.queryParameters)..['auth'] = token;
    return uri.replace(queryParameters: q);
  }

  static Future<http.Response> _retryOnAuthError(
    Future<http.Response> Function(String? token) send, {
    Repo? repo,
    String workspaceId = '',
  }) async {
    var token = await _ensureToken(repo: repo, workspaceId: workspaceId);
    var res = await send(token);
    if (res.statusCode == 401 || res.statusCode == 403) {
      final fresh = await FirebaseAuthRest.forceRefreshToken();
      if (fresh != null && fresh.isNotEmpty && fresh != token) {
        token = fresh;
        res = await send(token);
      }
      if ((res.statusCode == 401 || res.statusCode == 403) &&
          repo != null &&
          workspaceId.trim().isNotEmpty) {
        try {
          await FirebaseAuthRest.ensureScopedAnonymous(
              repo, workspaceId.trim());
          final scopedToken = await FirebaseAuthRest.cloudIdToken();
          if (scopedToken != null && scopedToken.isNotEmpty) {
            res = await send(scopedToken);
          }
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('logout_requests.L99', e, stackTrace: st);
        }
      }
    }
    return res;
  }

  static Future<Map<String, dynamic>?> _getJson(
    String url, {
    Repo? repo,
    String workspaceId = '',
  }) async {
    final res = await _retryOnAuthError(
      (token) =>
          http.get(_authedUrl(url, token)).timeout(const Duration(seconds: 20)),
      repo: repo,
      workspaceId: workspaceId,
    );
    if (res.statusCode == 401 || res.statusCode == 403) {
      throw StateError(
          'انتهت صلاحية جلسة السحابة — أعد تسجيل الدخول أو أعد المحاولة (HTTP ${res.statusCode})');
    }
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw StateError('HTTP ${res.statusCode}');
    }
    final t = res.body.trim();
    if (t.isEmpty || t == 'null') return null;
    final d = jsonDecode(t);
    return d is Map ? Map<String, dynamic>.from(d) : null;
  }

  static Future<void> _putJson(
    String url,
    Object body, {
    Repo? repo,
    String workspaceId = '',
  }) async {
    final encoded = jsonEncode(body);
    final res = await _retryOnAuthError(
      (token) => http
          .put(_authedUrl(url, token),
              headers: {'Content-Type': 'application/json'}, body: encoded)
          .timeout(const Duration(seconds: 30)),
      repo: repo,
      workspaceId: workspaceId,
    );
    if (res.statusCode == 401 || res.statusCode == 403) {
      throw StateError(
          'تعذّر التحقق من صلاحية الجلسة (HTTP ${res.statusCode}) — أعد فتح النافذة وحاول مجدداً');
    }
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw StateError('HTTP ${res.statusCode}');
    }
  }

  static Future<void> _delete(
    String url, {
    Repo? repo,
    String workspaceId = '',
  }) async {
    try {
      await _retryOnAuthError(
        (token) => http
            .delete(_authedUrl(url, token))
            .timeout(const Duration(seconds: 15)),
        repo: repo,
        workspaceId: workspaceId,
      );
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('logout_requests.L166', e, stackTrace: st);
    }
  }

  /// (الموظف) إنشاء طلب خروج — يمنع تكرار الطلبات لنفس الجهاز/البريد ويعيد معرف الطلب.
  static Future<String> create(
    Repo repo, {
    required String backendUrl,
    required String workspaceId,
    required String email,
    String name = '',
  }) async {
    final em = email.trim().toLowerCase();
    if (em.isEmpty) throw StateError('لا يوجد بريد للمستخدم الحالي.');
    final devId = (repo.deviceId ?? '').trim();
    final baseListUrl =
        '${_root(backendUrl, workspaceId)}/logout_requests.json';

    String id = 'lo_${DateTime.now().millisecondsSinceEpoch}_'
        '${em.hashCode.toUnsigned(32).toRadixString(36)}';
    try {
      final existing = await _getJson(
        baseListUrl,
        repo: repo,
        workspaceId: workspaceId,
      );
      if (existing != null && existing.isNotEmpty) {
        final matched = <LogoutRequestInfo>[];
        for (final e in existing.entries) {
          final v = e.value;
          if (v is! Map) continue;
          final info = LogoutRequestInfo.fromMap(
              e.key, Map<String, dynamic>.from(v));
          if (!info.isPending) continue;
          final sameDev = devId.isNotEmpty && info.deviceId.trim() == devId;
          final sameEmail = info.email.trim().toLowerCase() == em;
          if (sameDev || sameEmail) {
            matched.add(info);
          }
        }
        if (matched.isNotEmpty) {
          matched.sort((a, b) => b.createdAtMs.compareTo(a.createdAtMs));
          id = matched.first.id;
          for (final dup in matched.skip(1)) {
            await _delete(
              '${_root(backendUrl, workspaceId)}/logout_requests/${Uri.encodeComponent(dup.id)}.json',
              repo: repo,
              workspaceId: workspaceId,
            );
          }
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('logout_requests.L217', e, stackTrace: st);
    }

    final authUid = FirebaseAuthRest.currentUid.trim();
    await _putJson(
      '${_root(backendUrl, workspaceId)}/logout_requests/${Uri.encodeComponent(id)}.json',
      {
        'id': id,
        if (authUid.isNotEmpty && !authUid.startsWith('email:')) 'uid': authUid,
        'email': em,
        'name': name,
        'deviceId': devId,
        'status': 'pending',
        'app_product': 'almohaseb_plus',
        'createdAt': {'.sv': 'timestamp'},
      },
      repo: repo,
      workspaceId: workspaceId,
    );
    await repo.setSetting('logout.requestId', id);
    return id;
  }

  /// (المدير/الوكيل) قائمة الطلبات المعلقة في المساحة (مع إزالة التكرار لنفس الجهاز).
  static Future<List<LogoutRequestInfo>> listPending({
    required String backendUrl,
    required String workspaceId,
    Repo? repo,
  }) async {
    final baseUrl = '${_root(backendUrl, workspaceId)}/logout_requests.json';
    final indexedUrl = Uri.parse(baseUrl).replace(
      queryParameters: const {
        'orderBy': '"status"',
        'equalTo': '"pending"',
      },
    ).toString();
    Map<String, dynamic>? node;
    try {
      node = await _getJson(
        indexedUrl,
        repo: repo,
        workspaceId: workspaceId,
      );
    } on StateError catch (e) {
      if (!e.message.contains('HTTP 400')) rethrow;
      node = await _getJson(
        baseUrl,
        repo: repo,
        workspaceId: workspaceId,
      );
    }
    if (node == null) return const [];
    final allPending = <LogoutRequestInfo>[];
    for (final e in node.entries) {
      final v = e.value;
      if (v is! Map) continue;
      final info =
          LogoutRequestInfo.fromMap(e.key, Map<String, dynamic>.from(v));
      if (info.isPending) allPending.add(info);
    }
    allPending.sort((a, b) => b.createdAtMs.compareTo(a.createdAtMs));
    final byIdentity = <String, LogoutRequestInfo>{};
    for (final info in allPending) {
      final key = info.deviceId.trim().isNotEmpty
          ? 'dev:${info.deviceId.trim().toLowerCase()}'
          : 'em:${info.email.trim().toLowerCase()}';
      byIdentity.putIfAbsent(key, () => info);
    }
    final out = byIdentity.values.toList()
      ..sort((a, b) => a.createdAtMs.compareTo(b.createdAtMs));
    return out;
  }

  /// (المدير/الوكيل) اعتماد أو رفض طلب (مع تنظيف أي طلبات مكررة معلقة لنفس الجهاز).
  static Future<void> resolve({
    required String backendUrl,
    required String workspaceId,
    required String id,
    required bool approve,
    Repo? repo,
    String deviceId = '',
    String email = '',
  }) async {
    final status = approve ? 'approved' : 'rejected';
    await _putJson(
      '${_root(backendUrl, workspaceId)}/logout_requests/${Uri.encodeComponent(id)}/status.json',
      status,
      repo: repo,
      workspaceId: workspaceId,
    );

    final targetDev = deviceId.trim().toLowerCase();
    final targetEmail = email.trim().toLowerCase();
    if (targetDev.isNotEmpty || targetEmail.isNotEmpty) {
      try {
        final node = await _getJson(
          '${_root(backendUrl, workspaceId)}/logout_requests.json',
          repo: repo,
          workspaceId: workspaceId,
        );
        if (node != null) {
          for (final e in node.entries) {
            if (e.key == id) continue;
            final v = e.value;
            if (v is! Map) continue;
            final info =
                LogoutRequestInfo.fromMap(e.key, Map<String, dynamic>.from(v));
            if (!info.isPending) continue;
            final sameDev = targetDev.isNotEmpty &&
                info.deviceId.trim().toLowerCase() == targetDev;
            final sameEmail = targetEmail.isNotEmpty &&
                info.email.trim().toLowerCase() == targetEmail;
            if (sameDev || sameEmail) {
              await _putJson(
                '${_root(backendUrl, workspaceId)}/logout_requests/${Uri.encodeComponent(e.key)}/status.json',
                status,
                repo: repo,
                workspaceId: workspaceId,
              );
            }
          }
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('logout_requests.L338', e, stackTrace: st);
      }
    }
  }

  /// (الموظف) حالة طلبه الحالي — تُستطلع حتى الاعتماد أو الرفض.
  static Future<String> statusOf({
    required String backendUrl,
    required String workspaceId,
    required String id,
    Repo? repo,
  }) async {
    final node = await _getJson(
      '${_root(backendUrl, workspaceId)}/logout_requests/${Uri.encodeComponent(id)}.json',
      repo: repo,
      workspaceId: workspaceId,
    );
    return '${node?['status'] ?? ''}';
  }
}
