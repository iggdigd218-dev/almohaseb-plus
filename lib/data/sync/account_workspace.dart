// (ربط الحساب — بدون لمس هوية المؤسسة) فهرس سحابي اختياري للحساب.
//
// المبدأ بعد 3.61 (استعادة سلوك 3.55):
//   - هوية المؤسسة = معرّف مساحة محلي عشوائي (WS-XXXXXXXX) لكل تثبيت.
//     لا علاقة له بحساب Google إطلاقاً — الربط يعمل بلا إنترنت.
//   - حساب Google يُستخدم للترخيص والنسخ على Drive فقط، ويُسجَّل ربطه
//     بالمساحة الحالية في فهرس اختياري لأجل استرداد يدوي مستقبلي.
//   - انضمام الموظفين يبقى عبر QR/PIN — لا يحتاجون حساب Google.
import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform, File, Directory;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';

import '../../core/app_version.dart';
import '../../core/database.dart';
import '../../core/db_init.dart';
import '../../core/device_names.dart';
import '../../core/diagnostic_logger.dart';
import '../../core/factory_reset.dart';
import '../../core/security.dart';
import 'auto_backup.dart';
import '../repository.dart';
import 'cloud_firebase_transport.dart';
import 'cloud_join.dart';
import 'recovery_packet.dart';
import 'recovery_wizard_logic.dart';
import 'snapshot_apply.dart';
import 'workspace_recovery.dart';
import 'device_id.dart';
import 'device_registry.dart';
import 'firebase_auth_service.dart';
import 'subscription_guard.dart';
import 'sync_diagnostics.dart';
import 'workspace_service.dart';

/// نتيجة إرسال طلب استعادة كلمة المرور إلى السحابة — تُعرض للمستخدم بصدق.
class RecoveryRequestOutcome {
  const RecoveryRequestOutcome({
    this.ticketId = '',
    this.ticketSaved = false,
    this.chatNotified = false,
    this.errors = const <String>[],
  });

  final String ticketId;
  final bool ticketSaved;
  final bool chatNotified;
  final List<String> errors;

  bool get deliveredRemotely => ticketSaved || chatNotified;
  bool get fullyDelivered => ticketSaved && chatNotified;
}

/// نتيجة البحث عن منشأة عبر رقم الهاتف لاستعادة الحساب أو كلمة المرور عبر الواتساب.
class PhoneWorkspaceRecoveryResult {
  final String workspaceId;
  final String storeName;
  final String ownerEmail;
  final String phone;
  final String passwordHash;
  final bool isLocal;

  const PhoneWorkspaceRecoveryResult({
    required this.workspaceId,
    required this.storeName,
    required this.ownerEmail,
    required this.phone,
    this.passwordHash = '',
    this.isLocal = false,
  });
}

/// معلومات منشأة مرتبطة بحساب المستخدم (سواء كمالك أو عضو مصرح).
class WorkspaceInfo {
  final String workspaceId;
  final String storeName;
  final String businessActivity;
  final String defaultCurrency;
  final String phone;
  final String ownerEmail;
  final String role; // 'owner' | 'member'
  final bool isCurrent;
  final String passwordHash;

  const WorkspaceInfo({
    required this.workspaceId,
    required this.storeName,
    this.businessActivity = '',
    this.defaultCurrency = 'YER',
    this.phone = '',
    this.ownerEmail = '',
    this.role = 'owner',
    this.isCurrent = false,
    this.passwordHash = '',
  });

  Map<String, Object?> toJson() => {
        'workspaceId': workspaceId,
        'storeName': storeName,
        'businessActivity': businessActivity,
        'defaultCurrency': defaultCurrency,
        'phone': phone,
        'ownerEmail': ownerEmail,
        'role': role,
        if (passwordHash.isNotEmpty) 'passwordHash': passwordHash,
      };

  factory WorkspaceInfo.fromJson(
    Map<String, dynamic> m, {
    String fallbackId = '',
    bool isCurrent = false,
  }) {
    final wsId =
        '${m['workspaceId'] ?? m['id'] ?? m['workspace_id'] ?? fallbackId}'
            .trim();
    final name =
        '${m['storeName'] ?? m['store_name'] ?? m['businessName'] ?? m['name'] ?? ''}'
            .trim();
    return WorkspaceInfo(
      workspaceId: wsId,
      storeName: name.isEmpty ? 'منشأة ($wsId)' : name,
      businessActivity: '${m['businessActivity'] ?? ''}'.trim(),
      defaultCurrency: '${m['defaultCurrency'] ?? 'YER'}'.trim().isEmpty
          ? 'YER'
          : '${m['defaultCurrency'] ?? 'YER'}'.trim(),
      phone: '${m['phone'] ?? m['whatsapp'] ?? ''}'.trim(),
      ownerEmail: '${m['ownerEmail'] ?? m['owner_email'] ?? m['email'] ?? ''}'
          .trim()
          .toLowerCase(),
      role: '${m['role'] ?? 'owner'}'.trim().isEmpty
          ? 'owner'
          : '${m['role'] ?? 'owner'}'.trim(),
      isCurrent: isCurrent,
      passwordHash:
          '${m['passwordHash'] ?? m['password_hash'] ?? ''}'.trim(),
    );
  }
}

/// حالة نتيجة فحص معالج توجيه الحسابات في السحابة.
enum CloudWorkspaceResolutionStatus {
  /// تم العثور على منشأة سابقة مرتبطة بالحساب.
  found,

  /// تأكد عدم وجود أي منشأة مسجلة بعد اكتمال الفحص السحابي بنجاح.
  notFound,

  /// تعذر الاتصال بالخادم أو حدث خطأ شبكة.
  networkError,

  /// انتهت مهلة الاتصال بالخادم.
  timeout,
}

/// نتيجة فحص معالج توجيه الحسابات (Workspace Resolver / Auth Gate) في السحابة.
class CloudWorkspaceResolution {
  final String workspaceId;
  final String role; // 'owner' | 'member' | ''
  final String memberRoleCode;
  final Map<String, dynamic>? meta;
  final CloudWorkspaceResolutionStatus status;

  const CloudWorkspaceResolution({
    required this.workspaceId,
    this.role = 'owner',
    this.memberRoleCode = 'admin',
    this.meta,
    CloudWorkspaceResolutionStatus? status,
  }) : status = status ??
            (workspaceId != '' && workspaceId != 'default'
                ? CloudWorkspaceResolutionStatus.found
                : CloudWorkspaceResolutionStatus.notFound);

  const CloudWorkspaceResolution.notFound()
      : workspaceId = '',
        role = 'owner',
        memberRoleCode = 'admin',
        meta = null,
        status = CloudWorkspaceResolutionStatus.notFound;

  const CloudWorkspaceResolution.timeout()
      : workspaceId = '',
        role = 'owner',
        memberRoleCode = 'admin',
        meta = null,
        status = CloudWorkspaceResolutionStatus.timeout;

  const CloudWorkspaceResolution.networkError()
      : workspaceId = '',
        role = 'owner',
        memberRoleCode = 'admin',
        meta = null,
        status = CloudWorkspaceResolutionStatus.networkError;

  bool get found =>
      status == CloudWorkspaceResolutionStatus.found &&
      workspaceId.isNotEmpty &&
      workspaceId != 'default';

  bool get isNotFound =>
      status == CloudWorkspaceResolutionStatus.notFound && !found;

  bool get isNetworkOrTimeoutError =>
      status == CloudWorkspaceResolutionStatus.networkError ||
      status == CloudWorkspaceResolutionStatus.timeout;
}

/// نتيجة تبنّي/استرداد مساحة الحساب بعد تسجيل الدخول.
enum AccountLinkOutcome {
  /// (محفوظة للتوافق) استُعيدت مساحة سابقة كاملة بالبيانات.
  /// لا يُنتِجها أي مسار تلقائي بعد 3.61 — الاسترداد صار بقرار صريح.
  recovered,

  /// اكتمل ربط الحساب: جلسة محفوظة + فهرس مسجّل — **بلا أي تغيير
  /// على معرّف المساحة المحلي** (سلوك 3.55 المستعاد).
  migrated,

  /// جهاز عضو في مجموعة — لا تغيير على مساحته (يتبع مديره).
  memberUntouched,

  /// (دفعة 65) الحساب مرتبط بمساحة **أخرى**: حُظر الدمج، وأُخذت نسخة
  /// احتياطية، وفُرّغت الجداول، ونُزّلت بيانات المساحة الجديدة.
  switched,

  /// حساب بريد جديد غير عضو في المنشأة السابقة وليس له مساحة سحابية سابقة:
  /// تم عزل وتصفير بيانات المنشأة السابقة وفتح قاعدة بيانات ومساحة عمل جديدة له.
  isolatedNewWorkspace,

  /// (دفعة 65) الحساب مرتبط بمساحة أخرى لكن **لا نسخة سحابية** لتلك
  /// المساحة — لم يُفرَّغ شيء، وتعذّر إتمام التبديل.
  switchUnavailable,

  /// (دفعة 65) تعذّر إتمام التبديل **بعد** تفريغ الجداول: استُرجعت
  /// بيانات المساحة الأصلية من النسخة المحتفظ بها — **بلا فقدان بيانات**.
  switchRestored,

  /// (دفعة 65) تعذّر التبديل بعد التفريغ **وتعذّر الاسترجاع التلقائي**:
  /// البيانات الأصلية ما زالت في ملف `pre_switch_backup.nexora` داخل
  /// مجلد النسخ — يجب إبلاغ المستخدم بمكانها صراحةً.
  switchDataLost,

  /// تعذر الإكمال (شبكة/إعدادات).
  failed,
}

class AccountWorkspace {
  AccountWorkspace._();

  /// يُضبط إلى `true` عندما يرفض الخادم (401/403) سحب بيانات المنشأة أثناء التبديل أو الاستعادة.
  static bool lastSwitchAuthDenied = false;

  static String _firstNonEmpty(Iterable<Object?> values) {
    for (final v in values) {
      final s = '${v ?? ''}'.trim();
      if (s.isNotEmpty) return s;
    }
    return '';
  }

  static String _indexPath(String base, String uid) =>
      '${base.replaceAll(RegExp(r'/+$'), '')}/workspaces/_registry/'
      'accounts_index/${Uri.encodeComponent(uid)}.json';

  static String emailToKey(String email) {
    final clean = email.trim().toLowerCase();
    return sha256.convert(utf8.encode(clean)).toString();
  }

  static String _emailIndexPath(String base, String email) =>
      '${base.replaceAll(RegExp(r'/+$'), '')}/workspaces/_registry/'
      'emails_index/${emailToKey(email)}.json';

  /// تطبيع رقم الهاتف مع الرمز الدولي إلى مفتاح موحّد (أرقام فقط بعد إزالة البادئة 00/+).
  static String normalizePhone(String phone) {
    var digits = phone.trim().replaceAll(RegExp(r'[^\d+]'), '');
    if (digits.startsWith('+')) digits = digits.substring(1);
    if (digits.startsWith('00')) digits = digits.substring(2);
    return digits;
  }

  static String phoneToKey(String phone) {
    final norm = normalizePhone(phone);
    if (norm.isEmpty) return '';
    return sha256.convert(utf8.encode('phone:$norm')).toString();
  }

  static String _phoneIndexPath(String base, String phone) =>
      '${base.replaceAll(RegExp(r'/+$'), '')}/workspaces/_registry/'
      'phones_index/${phoneToKey(phone)}.json';

  /// جلب توكن المصادقة الفعّال لإرفاقه بطلبات Firebase RTDB (`?auth=`).
  static Future<String?> _ensureToken() async {
    var t = FirebaseAuthRest.cachedIdToken;
    if (t != null && t.isNotEmpty) return t;
    try {
      t = await FirebaseAuthRest.cloudIdToken();
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('account_workspace.L302', e, stackTrace: st);
    }
    return (t != null && t.isNotEmpty) ? t : null;
  }

  static Uri _withAuth(String url, String? token) {
    final uri = Uri.parse(url);
    if (token == null || token.isEmpty) return uri;
    final q = Map<String, String>.from(uri.queryParameters)..['auth'] = token;
    return uri.replace(queryParameters: q);
  }

  static Future<http.Response> _authedGet(
    String url, {
    Duration timeout = const Duration(seconds: 12),
  }) async {
    final token = await _ensureToken();
    var res = await http.get(_withAuth(url, token)).timeout(timeout);
    if (token != null && (res.statusCode == 401 || res.statusCode == 403)) {
      final fresh = await FirebaseAuthRest.forceRefreshToken();
      if (fresh != null && fresh.isNotEmpty) {
        res = await http.get(_withAuth(url, fresh)).timeout(timeout);
      }
    }
    return res;
  }

  static Future<http.Response> _authedPut(
    String url, {
    required String body,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final token = await _ensureToken();
    const headers = {'Content-Type': 'application/json'};
    var res = await http
        .put(_withAuth(url, token), headers: headers, body: body)
        .timeout(timeout);
    if (token != null && (res.statusCode == 401 || res.statusCode == 403)) {
      final fresh = await FirebaseAuthRest.forceRefreshToken();
      if (fresh != null && fresh.isNotEmpty) {
        res = await http
            .put(_withAuth(url, fresh), headers: headers, body: body)
            .timeout(timeout);
      }
    }
    return res;
  }

  static Future<http.Response> _authedPatch(
    String url, {
    required String body,
    Duration timeout = const Duration(seconds: 12),
  }) async {
    final token = await _ensureToken();
    const headers = {'Content-Type': 'application/json'};
    var res = await http
        .patch(_withAuth(url, token), headers: headers, body: body)
        .timeout(timeout);
    if (token != null && (res.statusCode == 401 || res.statusCode == 403)) {
      final fresh = await FirebaseAuthRest.forceRefreshToken();
      if (fresh != null && fresh.isNotEmpty) {
        res = await http
            .patch(_withAuth(url, fresh), headers: headers, body: body)
            .timeout(timeout);
      }
    }
    return res;
  }

  static Future<http.Response> _authedDelete(
    String url, {
    Duration timeout = const Duration(seconds: 10),
  }) async {
    final token = await _ensureToken();
    var res = await http.delete(_withAuth(url, token)).timeout(timeout);
    if (token != null && (res.statusCode == 401 || res.statusCode == 403)) {
      final fresh = await FirebaseAuthRest.forceRefreshToken();
      if (fresh != null && fresh.isNotEmpty) {
        res = await http.delete(_withAuth(url, fresh)).timeout(timeout);
      }
    }
    return res;
  }

  /// قراءة مساحة العمل المرتبطة برقم الهاتف (مع الرمز الدولي وكافة الصيغ المحتملة) من الفهرس المحلي والسحابي.
  static Future<String> lookupByPhone({
    required String backendUrl,
    required String phone,
    String excludeWorkspaceId = '',
    String countryDialCode = '+967',
  }) async {
    final norm = normalizePhone(phone);
    if (norm.length < 7) return '';
    final cleanExclude = excludeWorkspaceId.trim();
    final candidates = phoneRecoveryCandidates(
      phone,
      countryDialCode: countryDialCode,
    );

    // 1) فحص المنشآت المحفوظة محلياً على الجهاز بكافة صيغ الرقم المحتملة
    try {
      final localList = await findLocalWorkspacesOnDevice();
      for (final ws in localList) {
        final wId = ws.workspaceId.trim();
        if (wId.isEmpty || wId == 'default' || wId == cleanExclude) continue;
        final wPhone = normalizePhone(ws.phone);
        if (wPhone.isEmpty) continue;
        final matched = candidates.any(
          (c) =>
              wPhone == c ||
              (c.length >= 8 && wPhone.endsWith(c)) ||
              (wPhone.length >= 8 && c.endsWith(wPhone)),
        );
        if (matched) {
          return wId;
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('account_workspace.L418', e, stackTrace: st);
    }

    if (backendUrl.trim().isEmpty) return '';

    // 2) فحص فهرس الهواتف السحابي السريع (/workspaces/_registry/phones_index) لجميع صيغ الرقم
    for (final cand in candidates) {
      try {
        final res = await _authedGet(
          _phoneIndexPath(backendUrl, cand),
          timeout: const Duration(seconds: 10),
        );
        if (res.statusCode >= 200 && res.statusCode < 300) {
          final body = utf8.decode(res.bodyBytes).trim();
          if (body.isNotEmpty && body != 'null') {
            final m = jsonDecode(body);
            if (m is Map) {
              final ws = '${m['workspaceId'] ?? m['workspace_id'] ?? ''}'.trim();
              if (ws.isNotEmpty && ws != 'default' && ws != cleanExclude) {
                return ws;
              }
            }
          }
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L441', e, stackTrace: st);
      }
    }

    return '';
  }

  /// ربط رقم الهاتف بمساحة العمل مع منع تكرار الرقم لمساحة أخرى.
  static Future<bool> bindPhoneWorkspace({
    required String backendUrl,
    required String phone,
    required String workspaceId,
    String email = '',
    String passwordHash = '',
    String countryDialCode = '+967',
  }) async {
    final norm = normalizePhone(phone);
    if (norm.length < 7 || workspaceId.isEmpty || workspaceId == 'default') {
      return false;
    }
    try {
      final existingWs = await lookupByPhone(
        backendUrl: backendUrl,
        phone: norm,
        excludeWorkspaceId: workspaceId,
        countryDialCode: countryDialCode,
      );
      if (existingWs.isNotEmpty && existingWs != workspaceId) {
        // رقم الهاتف مسجّل مسبقاً لمساحة أخرى — يمنع التكرار منعاً باتاً.
        return false;
      }
      final bodyPayload = jsonEncode({
        'workspaceId': workspaceId,
        'phone': norm,
        if (email.trim().isNotEmpty) 'email': email.trim().toLowerCase(),
        if (passwordHash.trim().isNotEmpty)
          'password_hash': passwordHash.trim(),
        'updated_at': {'.sv': 'timestamp'},
      });
      await _authedPatch(
        _phoneIndexPath(backendUrl, norm),
        body: bodyPayload,
      );
      // حفظ الصيغة المحلية بدون رمز الدولة/بالصفر أيضاً إن لم تكن مرتبطة بمساحة أخرى لسهولة الدخول
      final dialDigits = normalizePhone(countryDialCode);
      if (dialDigits.isNotEmpty && norm.startsWith(dialDigits)) {
        final localShort = norm.substring(dialDigits.length);
        if (localShort.length >= 7) {
          try {
            await _authedPatch(
              _phoneIndexPath(backendUrl, '0$localShort'),
              body: bodyPayload,
              timeout: const Duration(seconds: 7),
            );
          } catch (e, st) {
            DiagnosticLogger.instance.recordError('account_workspace.L494', e, stackTrace: st);
          }
        }
      }
      return true;
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('account_workspace.L498', e, stackTrace: st);
      return false;
    }
  }

  /// توليد قائمة صيغ رقم الهاتف المحتملة (مع رمز الدولة وبدونه والبدء بصفر) للبحث المرن في الفهرس.
  static List<String> phoneRecoveryCandidates(
    String rawPhone, {
    String countryDialCode = '+967',
  }) {
    var raw = rawPhone.trim();
    if (raw.endsWith('@almohaseb.local')) {
      raw = raw.replaceAll(RegExp(r'[^0-9]'), '');
    }
    final normInput = normalizePhone(raw);
    if (normInput.length < 7) return const [];
    final dialDigits = normalizePhone(countryDialCode);
    final set = <String>{normInput};
    var localDigits = normInput;
    if (dialDigits.isNotEmpty && localDigits.startsWith(dialDigits)) {
      localDigits = localDigits.substring(dialDigits.length);
    }
    if (localDigits.startsWith('0')) {
      localDigits = localDigits.substring(1);
    }
    if (localDigits.length >= 7) {
      if (dialDigits.isNotEmpty) {
        set.add('$dialDigits$localDigits');
      }
      set.add(localDigits);
      set.add('0$localDigits');
      // دعم رموز الدول العربية الشائعة في حال لم يغير المستخدم الرمز الافتراضي
      for (final code in const ['967', '966', '971', '968', '965', '20']) {
        set.add('$code$localDigits');
      }
    }
    return set.toList();
  }

  static List<String> _phoneRecoveryCandidates(
    String rawPhone, {
    String countryDialCode = '+967',
  }) =>
      phoneRecoveryCandidates(rawPhone, countryDialCode: countryDialCode);

  /// البحث عن المنشأة المرتبطة برقم الهاتف (محلياً وسحابياً) لاستعادة الحساب وكلمة المرور عبر الواتساب.
  static Future<PhoneWorkspaceRecoveryResult?> lookupWorkspaceByPhoneForRecovery({
    required String backendUrl,
    required String phone,
    String countryDialCode = '+967',
  }) async {
    final candidates = _phoneRecoveryCandidates(
      phone,
      countryDialCode: countryDialCode,
    );
    if (candidates.isEmpty) return null;

    // 1) فحص المنشآت المحفوظة محلياً على هذا الجهاز
    try {
      final localList = await findLocalWorkspacesOnDevice();
      for (final ws in localList) {
        final wId = ws.workspaceId.trim();
        if (wId.isEmpty || wId == 'default') continue;
        final wPhone = normalizePhone(ws.phone);
        if (wPhone.length < 7) continue;
        final matched = candidates.any(
          (c) =>
              wPhone == c ||
              (c.length >= 8 && wPhone.endsWith(c)) ||
              (wPhone.length >= 8 && c.endsWith(wPhone)),
        );
        if (matched) {
          return PhoneWorkspaceRecoveryResult(
            workspaceId: wId,
            storeName: ws.storeName.isNotEmpty ? ws.storeName : 'منشأتي ($wId)',
            ownerEmail: ws.ownerEmail,
            phone: ws.phone.isNotEmpty ? ws.phone : candidates.first,
            isLocal: true,
          );
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('account_workspace.L579', e, stackTrace: st);
    }

    final root = _trimSlashes(backendUrl);
    if (root.isEmpty) return null;

    // 2) فحص فهرس الهواتف السحابي (/workspaces/_registry/phones_index) لجميع الصيغ المحتملة
    for (final cand in candidates) {
      try {
        final res = await _authedGet(
          _phoneIndexPath(root, cand),
          timeout: const Duration(seconds: 8),
        );
        if (res.statusCode >= 200 && res.statusCode < 300) {
          final body = utf8.decode(res.bodyBytes).trim();
          if (body.isNotEmpty && body != 'null') {
            final m = jsonDecode(body);
            if (m is Map) {
              final wsId =
                  '${m['workspaceId'] ?? m['workspace_id'] ?? ''}'.trim();
              if (wsId.isNotEmpty && wsId != 'default') {
                var email =
                    '${m['email'] ?? m['owner_email'] ?? m['ownerEmail'] ?? ''}'
                        .trim()
                        .toLowerCase();
                var storeName =
                    '${m['storeName'] ?? m['store_name'] ?? m['businessName'] ?? ''}'
                        .trim();
                var storedPhone = '${m['phone'] ?? cand}'.trim();

                // جلب تفاصيل المنشأة من عقدة meta.json لاستكمال الاسم والبريد الإلكتروني
                try {
                  final metaRes = await _authedGet(
                    '$root/workspaces/${Uri.encodeComponent(wsId)}/meta.json',
                    timeout: const Duration(seconds: 7),
                  );
                  if (metaRes.statusCode >= 200 && metaRes.statusCode < 300) {
                    final metaBody = utf8.decode(metaRes.bodyBytes).trim();
                    if (metaBody.isNotEmpty && metaBody != 'null') {
                      final metaMap = jsonDecode(metaBody);
                      if (metaMap is Map) {
                        if (storeName.isEmpty) {
                          storeName =
                              '${metaMap['storeName'] ?? metaMap['store_name'] ?? metaMap['businessName'] ?? metaMap['name'] ?? ''}'
                                  .trim();
                        }
                        if (email.isEmpty) {
                          email =
                              '${metaMap['owner_email'] ?? metaMap['ownerEmail'] ?? metaMap['email'] ?? ''}'
                                  .trim()
                                  .toLowerCase();
                        }
                        final mp =
                            '${metaMap['phone'] ?? metaMap['whatsapp'] ?? ''}'
                                .trim();
                        if (mp.isNotEmpty) storedPhone = mp;
                      }
                    }
                  }
                } catch (e, st) {
                  DiagnosticLogger.instance.recordError('account_workspace.L637', e, stackTrace: st);
                }

                return PhoneWorkspaceRecoveryResult(
                  workspaceId: wsId,
                  storeName:
                      storeName.isNotEmpty ? storeName : 'منشأة ($wsId)',
                  ownerEmail: email,
                  phone: storedPhone.isNotEmpty ? storedPhone : cand,
                  isLocal: false,
                );
              }
            }
          }
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L651', e, stackTrace: st);
      }
    }

    // 3) فحص مساحات العمل في user_workspaces بالبريد الداخلي المشتق من الهاتف
    for (final cand in candidates) {
      final internalEmail = internalEmailForPhone(cand);
      try {
        final uwRes = await _authedGet(
          '$root/workspaces/_registry/user_workspaces/${emailToKey(internalEmail)}.json',
          timeout: const Duration(seconds: 7),
        );
        if (uwRes.statusCode >= 200 && uwRes.statusCode < 300) {
          final body = utf8.decode(uwRes.bodyBytes).trim();
          if (body.isNotEmpty && body != 'null') {
            final uwMap = jsonDecode(body);
            if (uwMap is Map && uwMap.isNotEmpty) {
              for (final e in uwMap.values) {
                if (e is Map) {
                  final wsId = '${e['workspaceId'] ?? e['workspace_id'] ?? e['id'] ?? ''}'.trim();
                  if (wsId.isNotEmpty && wsId != 'default') {
                    final storeName = '${e['storeName'] ?? e['store_name'] ?? e['businessName'] ?? ''}'.trim();
                    final email = '${e['ownerEmail'] ?? e['owner_email'] ?? e['email'] ?? internalEmail}'.trim().toLowerCase();
                    final storedPhone = '${e['phone'] ?? cand}'.trim();
                    return PhoneWorkspaceRecoveryResult(
                      workspaceId: wsId,
                      storeName: storeName.isNotEmpty ? storeName : 'منشأة ($wsId)',
                      ownerEmail: email,
                      phone: storedPhone.isNotEmpty ? storedPhone : cand,
                      isLocal: false,
                    );
                  }
                }
              }
            }
          }
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L687', e, stackTrace: st);
      }
    }

    return null;
  }

  /// (R-01/R-02) الحزمة تُبنى وتُوقَّع الآن عبر `RecoveryPacket` — مصدر حقيقة
  /// واحد يتشاركه تطبيق الإدارة، بتوقيع HMAC-SHA256. لا توقيع بلا سرّ، ولا
  /// مفاتيح مظروف مختلفة بين المرسل والمستقبل.
  static String buildEncryptedAiRecoveryPacket({
    required String deviceId,
    required String hardwareFingerprint,
    required String phone,
    String email = '',
    String workspaceId = '',
    String storeName = '',
  }) {
    final normPhone = normalizePhone(phone);
    final packet = RecoveryPacket.build(
      phone: normPhone,
      phoneKey: phoneToKey(normPhone),
      deviceId: deviceId,
      deviceFingerprint: hardwareFingerprint,
      email: email,
      workspaceId: workspaceId,
      storeName: storeName,
    );
    lastRecoveryPacket = packet;
    return packet.encode();
  }

  /// آخر حزمة بُنيت على هذا الجهاز (للاختبارات والتشخيص فقط).
  static RecoveryPacket? lastRecoveryPacket;

  /// (R-06) نتيجة إرسال طلب الاستعادة — تُعرض للمستخدم كما هي بدل ادعاء نجاح.
  static Future<RecoveryRequestOutcome> submitPasswordResetSupportRequest({
    required String backendUrl,
    required String workspaceId,
    required String deviceId,
    required String phone,
    String email = '',
    String storeName = '',
    required String aiPacketCode,
  }) async {
    final root = _trimSlashes(backendUrl);
    if (root.isEmpty) {
      return const RecoveryRequestOutcome(
        errors: ['لا يوجد رابط سحابي مُهيّأ على هذا الجهاز — أرسل الحزمة عبر الواتساب.'],
      );
    }
    final errors = <String>[];
    var ticketSaved = false;
    var chatNotified = false;

    final cleanWs =
        workspaceId.trim().isNotEmpty && workspaceId.trim() != 'default'
            ? workspaceId.trim()
            : 'RECOVERY_${phoneToKey(phone).padRight(12, '0').substring(0, 12)}';
    await _ensureToken();
    final senderUid = FirebaseAuthRest.currentUid.trim();
    if (senderUid.isEmpty || senderUid.startsWith('email:')) {
      return const RecoveryRequestOutcome(
        errors: [
          'تعذّر التحقق من هوية الجلسة السحابية — تأكد من الاتصال بالإنترنت ثم أعد المحاولة.',
        ],
      );
    }

    final now = DateTime.now().millisecondsSinceEpoch;
    final ticketId = 'PRQ-$now';
    final encWs = Uri.encodeComponent(cleanWs);
    final trimmedStore = storeName.trim();

    // 1) تذكرة رسمية (سجل دائم لكل طلب، بمفتاح فريد لكل محاولة).
    try {
      final res = await _authedPatch(
        '$root/workspaces/_registry/password_reset_requests/$encWs/$ticketId.json',
        body: jsonEncode({
          'ticket_id': ticketId,
          'workspaceId': cleanWs,
          'sender_uid': senderUid,
          'deviceId': deviceId.trim(),
          'phone_index_key': phoneToKey(phone),
          if (email.trim().isNotEmpty) 'email': email.trim().toLowerCase(),
          if (trimmedStore.isNotEmpty) 'storeName': trimmedStore,
          'ai_packet': aiPacketCode,
          'status': 'pending_admin_approval',
          'created_at': now,
          'updated_at': {'.sv': 'timestamp'},
        }),
      );
      ticketSaved = res.statusCode >= 200 && res.statusCode < 300;
      if (!ticketSaved) {
        errors.add('تذكرة الطلب لم تُسجَّل (HTTP ${res.statusCode}).');
      }
    } catch (e) {
      errors.add('تذكرة الطلب لم تُسجَّل (${_briefError(e)}).');
    }

    // 2) إشعار صندوق الدعم ليظهر الطلب للمشرف.
    try {
      final res = await _authedPut(
        '$root/support_chats/$encWs/messages/$ticketId.json',
        body: jsonEncode({
          'id': ticketId,
          'sender': 'client',
          'sender_uid': senderUid,
          'type': 'ai_password_recovery_rpc',
          'text': aiPacketCode,
          'timestamp': now,
        }),
      );
      chatNotified = res.statusCode >= 200 && res.statusCode < 300;
      if (chatNotified) {
        try {
          await _authedPatch(
            '$root/support_chats/$encWs/meta.json',
            body: jsonEncode({
              'workspaceId': cleanWs,
              if (trimmedStore.isNotEmpty)
                'storeName': trimmedStore
              else if (cleanWs.startsWith('RECOVERY_'))
                'storeName': cleanWs,
              'unread_by_admin': true,
              'unreadByAdmin': true,
              'last_message': '[NEXORA_AI_CORE_RPC :: 0x7F_AUTH_RESET]',
              'last_recovery_at': now,
              'last_recovery_uid': senderUid,
              'updated_at': now,
            }),
          );
        } catch (e) {
          errors.add('تعذّر تحديث عنوان صندوق الدعم (${_briefError(e)}).');
        }
      } else {
        errors.add('رسالة الدعم لم تُسجَّل (HTTP ${res.statusCode}).');
      }
    } catch (e) {
      errors.add('رسالة الدعم لم تُسجَّل (${_briefError(e)}).');
    }

    return RecoveryRequestOutcome(
      ticketId: ticketId,
      ticketSaved: ticketSaved,
      chatNotified: chatNotified,
      errors: List<String>.unmodifiable(errors),
    );
  }

  /// (R-05) تحقّق **قراءة فقط** من بصمة كلمة المرور المعتمدة إداريًا.
  ///
  /// لا يكتب هذا المسار أي شيء على السحابة إطلاقًا: يفحص `emails_index`، كافة منشآت
  /// `user_workspaces` (بما فيها المنشآت الإضافية)، وفهرس الهاتف، ثم يتحقق من `meta.json`.
  static Future<PhoneWorkspaceRecoveryResult?> verifyWorkspacePasswordInCloud({
    required String backendUrl,
    required String emailOrPhone,
    required String password,
    String countryDialCode = '+967',
  }) async {
    final root = _trimSlashes(backendUrl);
    final cleanInput = emailOrPhone.trim();
    final cleanPass = password.trim();
    if (root.isEmpty || cleanInput.isEmpty || cleanPass.length < 4) {
      return null;
    }

    String ownerEmail = '';
    final candidatesByWs = <String, ({String storeName, String ownerEmail, String phone, String hash})>{};

    void addCandidate({
      required String wsId,
      String storeName = '',
      String email = '',
      String phone = '',
      String hash = '',
    }) {
      final w = wsId.trim();
      if (w.isEmpty || w == 'default') return;
      final prev = candidatesByWs[w];
      candidatesByWs[w] = (
        storeName: storeName.trim().isNotEmpty ? storeName.trim() : (prev?.storeName ?? ''),
        ownerEmail: email.trim().isNotEmpty ? email.trim().toLowerCase() : (prev?.ownerEmail ?? ownerEmail),
        phone: phone.trim().isNotEmpty ? phone.trim() : (prev?.phone ?? ''),
        hash: hash.trim().isNotEmpty ? hash.trim() : (prev?.hash ?? ''),
      );
    }

    if (cleanInput.contains('@')) {
      ownerEmail = cleanInput.toLowerCase();
      try {
        final res = await _authedGet(
          _emailIndexPath(root, ownerEmail),
          timeout: const Duration(seconds: 7),
        );
        if (res.statusCode >= 200 && res.statusCode < 300) {
          final body = utf8.decode(res.bodyBytes).trim();
          if (body.isNotEmpty && body != 'null') {
            final m = jsonDecode(body);
            if (m is Map) {
              addCandidate(
                wsId: '${m['workspaceId'] ?? m['workspace_id'] ?? ''}',
                storeName: '${m['storeName'] ?? m['store_name'] ?? ''}',
                email: ownerEmail,
                phone: '${m['phone'] ?? ''}',
                hash: '${m['password_hash'] ?? m['passwordHash'] ?? ''}',
              );
            }
          }
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L896', e, stackTrace: st);
      }

      // مسار رديف 1: التحقق من كافة منشآت المستخدم في user_workspaces (الأساسية والإضافية)
      try {
        final uwRes = await _authedGet(
          '$root/workspaces/_registry/user_workspaces/${emailToKey(ownerEmail)}.json',
          timeout: const Duration(seconds: 7),
        );
        if (uwRes.statusCode >= 200 && uwRes.statusCode < 300) {
          final body = utf8.decode(uwRes.bodyBytes).trim();
          if (body.isNotEmpty && body != 'null') {
            final uwMap = jsonDecode(body);
            if (uwMap is Map && uwMap.isNotEmpty) {
              for (final entry in uwMap.entries) {
                final e = entry.value;
                if (e is Map) {
                  addCandidate(
                    wsId: '${e['workspaceId'] ?? e['workspace_id'] ?? e['id'] ?? entry.key}',
                    storeName: '${e['storeName'] ?? e['store_name'] ?? e['businessName'] ?? ''}',
                    email: '${e['ownerEmail'] ?? e['owner_email'] ?? e['email'] ?? ownerEmail}',
                    phone: '${e['phone'] ?? ''}',
                    hash: '${e['password_hash'] ?? e['passwordHash'] ?? ''}',
                  );
                }
              }
            }
          }
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L924', e, stackTrace: st);
      }

      // مسار رديف 2: إذا كان بريد هاتف داخلي، البحث برقم الهاتف بكافة صيغه
      if (isInternalPhoneEmail(ownerEmail)) {
        final digits = ownerEmail.replaceAll(RegExp(r'[^0-9]'), '');
        if (digits.length >= 7) {
          final phoneLookup = await lookupWorkspaceByPhoneForRecovery(
            backendUrl: root,
            phone: digits,
            countryDialCode: countryDialCode,
          );
          if (phoneLookup != null) {
            addCandidate(
              wsId: phoneLookup.workspaceId,
              storeName: phoneLookup.storeName,
              email: phoneLookup.ownerEmail,
              phone: phoneLookup.phone,
            );
          }
        }
      }
    } else {
      final phoneLookup = await lookupWorkspaceByPhoneForRecovery(
        backendUrl: root,
        phone: cleanInput,
        countryDialCode: countryDialCode,
      );
      if (phoneLookup != null) {
        ownerEmail = phoneLookup.ownerEmail;
        addCandidate(
          wsId: phoneLookup.workspaceId,
          storeName: phoneLookup.storeName,
          email: phoneLookup.ownerEmail,
          phone: phoneLookup.phone,
        );
        if (ownerEmail.contains('@')) {
          try {
            final uwRes = await _authedGet(
              '$root/workspaces/_registry/user_workspaces/${emailToKey(ownerEmail)}.json',
              timeout: const Duration(seconds: 7),
            );
            if (uwRes.statusCode >= 200 && uwRes.statusCode < 300) {
              final body = utf8.decode(uwRes.bodyBytes).trim();
              if (body.isNotEmpty && body != 'null') {
                final uwMap = jsonDecode(body);
                if (uwMap is Map) {
                  for (final entry in uwMap.entries) {
                    final e = entry.value;
                    if (e is Map) {
                      addCandidate(
                        wsId: '${e['workspaceId'] ?? e['workspace_id'] ?? e['id'] ?? entry.key}',
                        storeName: '${e['storeName'] ?? e['store_name'] ?? e['businessName'] ?? ''}',
                        email: '${e['ownerEmail'] ?? e['owner_email'] ?? e['email'] ?? ownerEmail}',
                        phone: '${e['phone'] ?? ''}',
                        hash: '${e['password_hash'] ?? e['passwordHash'] ?? ''}',
                      );
                    }
                  }
                }
              }
            }
          } catch (e, st) {
            DiagnosticLogger.instance.recordError('account_workspace.L985', e, stackTrace: st);
          }
        }
      }
    }

    if (candidatesByWs.isEmpty) return null;

    for (final entry in candidatesByWs.entries) {
      final wsId = entry.key;
      var cStore = entry.value.storeName;
      var cEmail = entry.value.ownerEmail;
      var cPhone = entry.value.phone;
      var storedHash = entry.value.hash;

      try {
        final metaRes = await _authedGet(
          '$root/workspaces/${Uri.encodeComponent(wsId)}/meta.json',
          timeout: const Duration(seconds: 7),
        );
        if (metaRes.statusCode >= 200 && metaRes.statusCode < 300) {
          final metaBody = utf8.decode(metaRes.bodyBytes).trim();
          if (metaBody.isNotEmpty && metaBody != 'null') {
            final metaMap = jsonDecode(metaBody);
            if (metaMap is Map) {
              final mh = '${metaMap['password_hash'] ?? metaMap['passwordHash'] ?? ''}'.trim();
              if (mh.isNotEmpty) storedHash = mh;
              if (cStore.isEmpty) {
                cStore =
                    '${metaMap['storeName'] ?? metaMap['store_name'] ?? metaMap['businessName'] ?? metaMap['name'] ?? ''}'
                        .trim();
              }
              if (cEmail.isEmpty) {
                cEmail = '${metaMap['owner_email'] ?? metaMap['ownerEmail'] ?? metaMap['email'] ?? ''}'
                    .trim()
                    .toLowerCase();
              }
              if (cPhone.isEmpty) {
                cPhone = '${metaMap['phone'] ?? metaMap['whatsapp'] ?? ''}'.trim();
              }
            }
          }
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L1027', e, stackTrace: st);
      }

      if (storedHash.isNotEmpty && Security.verify(cleanPass, storedHash)) {
        return PhoneWorkspaceRecoveryResult(
          workspaceId: wsId,
          storeName: cStore.isNotEmpty ? cStore : 'منشأة ($wsId)',
          ownerEmail: cEmail,
          phone: cPhone,
          passwordHash: storedHash,
          isLocal: false,
        );
      }
    }

    return null;
  }

  // ────────────────────── هوية الهاتف (بديل البريد) ──────────────────────

  /// بريد داخلي معياري لحساب أُنشئ برقم الهاتف فقط.
  static String internalEmailForPhone(String phone) {
    final digits = normalizePhone(phone).replaceAll(RegExp(r'[^0-9]'), '');
    return 'u_$digits@almohaseb.local';
  }

  /// قائمة بريدات المصادقة المحتملة لرقم هاتف (الصيغة الخام + صيغة رمز الدولة + صيغة الصفر المحلي)
  /// مع الحفاظ على سلوك [internalEmailForPhone] الثابت.
  static List<String> phoneLoginEmailCandidates(
    String rawInput, {
    String countryDialCode = '+967',
  }) {
    final clean = rawInput.trim();
    if (clean.isEmpty) return const [];
    final out = <String>{};
    if (looksLikeEmail(clean)) {
      out.add(clean.toLowerCase());
      if (isInternalPhoneEmail(clean)) {
        final digits = clean.replaceAll(RegExp(r'[^0-9]'), '');
        if (digits.length >= 7) {
          for (final cand in phoneRecoveryCandidates(
            digits,
            countryDialCode: countryDialCode,
          )) {
            out.add(internalEmailForPhone(cand));
          }
        }
      }
      return out.toList();
    }
    out.add(internalEmailForPhone(clean));
    for (final cand in phoneRecoveryCandidates(
      clean,
      countryDialCode: countryDialCode,
    )) {
      out.add(internalEmailForPhone(cand));
    }
    return out.toList();
  }

  /// هل البريد داخلي (مُولَّد من رقم هاتف)؟
  static bool isInternalPhoneEmail(String email) =>
      email.trim().toLowerCase().endsWith('@almohaseb.local');

  /// هل المعرّف المدخل بريد إلكتروني (وإلا فهو رقم هاتف)؟
  static bool looksLikeEmail(String input) => input.contains('@');

  /// تحويل ما يكتبه المستخدم في خانة المعرّف إلى بريد صالح لمصادقة Firebase.
  static String authEmailForIdentifier(String input) {
    final clean = input.trim();
    if (looksLikeEmail(clean)) return clean.toLowerCase();
    return internalEmailForPhone(clean);
  }

  /// تحديث بصمة كلمة المرور في الذاكرة المحلية للمنشأة (SharedPreferences وقاعدة بيانات SQLite)
  /// بتوحيد مفتاحَي `password_hash` و`account.passwordHash` لضمان التطابق والدخول دون إنترنت.
  static Future<void> updateLocalWorkspacePasswordCache({
    required String workspaceId,
    required String newHash,
    Repo? repo,
  }) async {
    final cleanWs = workspaceId.trim();
    final cleanHash = newHash.trim();
    if (cleanWs.isEmpty || cleanWs == 'default' || cleanHash.isEmpty) return;

    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('workspace_pw_hash.$cleanWs', cleanHash);
      final rawList = (prefs.getString('saved_workspaces_list') ?? '').trim();
      if (rawList.isNotEmpty) {
        final decoded = jsonDecode(rawList);
        if (decoded is List) {
          var changed = false;
          final updated = <Map<String, Object?>>[];
          for (final item in decoded) {
            if (item is Map) {
              final m = Map<String, Object?>.from(item);
              final wId = '${m['workspaceId'] ?? m['id'] ?? ''}'.trim();
              if (wId == cleanWs) {
                m['passwordHash'] = cleanHash;
                changed = true;
              }
              updated.add(m);
            }
          }
          if (changed) {
            await prefs.setString('saved_workspaces_list', jsonEncode(updated));
          }
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('account_workspace.L1136', e, stackTrace: st);
    }

    if (repo != null && repo.requireWorkspaceId.trim() == cleanWs) {
      try {
        await repo.setSetting('password_hash', cleanHash);
        await repo.setSetting('account.passwordHash', cleanHash);
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L1142', e, stackTrace: st);
      }
      return;
    }

    // في مسارات الاستعادة قبل تسجيل الدخول قد يكون repo مفتوحاً على مسودة أو default:
    // نحدّث مباشرة ملف SQLite المعزول للمنشأة المستهدفة على القرص إن وُجد.
    if (!Platform.environment.containsKey('FLUTTER_TEST')) {
      Database? targetDb;
      try {
        final dirPath = await databaseDirectory();
        final dbPath = p.join(dirPath, AppDatabase.dbFileNameFor(cleanWs));
        if (File(dbPath).existsSync() &&
            AppDatabase.activeWorkspaceId.trim() != cleanWs) {
          targetDb = await openDatabase(dbPath);
          await targetDb.insert(
            'settings',
            {'key': 'password_hash', 'value': cleanHash},
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
          await targetDb.insert(
            'settings',
            {'key': 'account.passwordHash', 'value': cleanHash},
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L1167', e, stackTrace: st);
      } finally {
        try {
          await targetDb?.close();
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('account_workspace.L1171', e, stackTrace: st);
        }
      }
    }
  }

  // ────────────────────── استرجاع كلمة المرور بكود الإدارة ──────────────────────
  static int _asInt(dynamic v, [int fallback = 0]) {
    if (v is int) return v;
    if (v is num) return v.toInt();
    if (v is String) return int.tryParse(v.trim()) ?? fallback;
    return fallback;
  }

  static int _asMs(dynamic v) {
    if (v is int) return v;
    if (v is num) return v.toInt();
    if (v is String) {
      final t = v.trim();
      final parsed = int.tryParse(t);
      if (parsed != null) return parsed;
      final dt = DateTime.tryParse(t);
      if (dt != null) return dt.millisecondsSinceEpoch;
    }
    return 0;
  }

  /// التحقق من كود الاسترجاع واعتماد كلمة المرور الجديدة رسمياً
  /// (المحور الأول: آلية كود استرجاع كلمة المرور واعتمادها رسمياً)
  static Future<PasswordResetOutcome> verifyAndConsumeResetCode({
    required String backendUrl,
    required String identifier,
    required String code,
    required String newPassword,
    Repo? repo,
  }) async {
    final root = _trimSlashes(backendUrl);
    final cleanCode = code.trim().replaceAll(RegExp(r'\s+'), '');
    final cleanPass = newPassword.trim();
    final cleanId = identifier.trim();

    if (root.isEmpty) {
      return const PasswordResetOutcome(
        success: false,
        error: 'لا يوجد اتصال بالخادم السحابي. تحقق من الشبكة وأعد المحاولة.',
      );
    }
    if (cleanCode.length < 6 || !RegExp(r'^\d{6,12}$').hasMatch(cleanCode)) {
      return const PasswordResetOutcome(
        success: false,
        error: 'كود الاسترجاع يجب أن يتكون من 6 أرقام صحيحة على الأقل.',
      );
    }
    if (cleanPass.length < 6) {
      return const PasswordResetOutcome(
        success: false,
        error: 'كلمة المرور الجديدة يجب ألا تقل عن 6 أحرف.',
      );
    }

    // ضمان وجود توكن هوية صالح قبل التواصل مع السحابة
    try {
      await FirebaseAuthRest.cloudIdToken();
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('account_workspace.L1233', e, stackTrace: st);
    }

    final now = DateTime.now().millisecondsSinceEpoch;
    String targetWs = '';
    String ownerEmail = '';
    String phone = '';
    String storeName = '';

    // 1. محاولة استكشاف المنشأة مباشرة عبر كود الاسترجاع من الفهرس السحابي
    try {
      final codeRes = await _authedGet(
        '$root/workspaces/_registry/password_reset_codes/$cleanCode.json',
        timeout: const Duration(seconds: 8),
      );
      if (codeRes.statusCode >= 200 && codeRes.statusCode < 300) {
        final b = utf8.decode(codeRes.bodyBytes).trim();
        if (b.isNotEmpty && b != 'null') {
          final m = jsonDecode(b);
          if (m is Map) {
            targetWs = '${m['workspace_id'] ?? m['workspaceId'] ?? ''}'.trim();
            ownerEmail = '${m['owner_email'] ?? m['email'] ?? ''}'.trim().toLowerCase();
            phone = '${m['phone'] ?? ''}'.trim();
            storeName = '${m['store_name'] ?? m['storeName'] ?? ''}'.trim();
            if (m['used'] == true) {
              return const PasswordResetOutcome(
                success: false,
                error: 'تم استخدام كود الاسترجاع هذا مسبقاً. اطلب كوداً جديداً من الإدارة.',
              );
            }
            final exp = _asMs(m['expires_at']);
            if (exp > 0 && now > exp) {
              return const PasswordResetOutcome(
                success: false,
                error: 'انتهت صلاحية كود الاسترجاع (المدة 60 دقيقة). اطلب كوداً جديداً من الإدارة.',
              );
            }
          }
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('account_workspace.L1272', e, stackTrace: st);
    }

    // 2. إن لم يُحدّد الهدف من الكود، نحدده من المعرف المدخل
    if (targetWs.isEmpty && cleanId.isNotEmpty) {
      final snap = await resolveRecoveryTarget(
        backendUrl: root,
        identifier: cleanId,
      );
      if (snap.exists) {
        targetWs = snap.workspaceId;
        if (ownerEmail.isEmpty) ownerEmail = snap.ownerEmail;
        if (phone.isEmpty) phone = snap.phone;
        if (storeName.isEmpty) storeName = snap.storeName;
      } else if (cleanId.startsWith('WS-') || cleanId.startsWith('ws_')) {
        targetWs = cleanId;
      }
    }

    if (targetWs.isEmpty || targetWs == 'default') {
      return const PasswordResetOutcome(
        success: false,
        error: 'كود الاسترجاع غير صالح أو غير مرتبط بمنشأة. تأكد من الكود أو أدخل البريد/الهاتف المسجل.',
      );
    }

    // 3. قراءة والتحقق الصارم من عقدة الكود داخل مساحة المنشأة
    final encWs = Uri.encodeComponent(targetWs);
    Map? codeData;
    try {
      final wsCodeRes = await _authedGet(
        '$root/workspaces/$encWs/password_reset_code.json',
        timeout: const Duration(seconds: 8),
      );
      if (wsCodeRes.statusCode >= 200 && wsCodeRes.statusCode < 300) {
        final b = utf8.decode(wsCodeRes.bodyBytes).trim();
        if (b.isNotEmpty && b != 'null') {
          final m = jsonDecode(b);
          if (m is Map) codeData = m;
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('account_workspace.L1312', e, stackTrace: st);
    }

    if (codeData == null) {
      return const PasswordResetOutcome(
        success: false,
        error: 'لا يوجد كود استرجاع نشط مسجل لهذه المنشأة. تواصل مع الإدارة لتوليد كود جديد.',
      );
    }

    if (codeData['used'] == true) {
      return const PasswordResetOutcome(
        success: false,
        error: 'تم استخدام هذا الكود لتعيين كلمة مرور مسبقاً. الكود صالح للاستخدام لمرة واحدة فقط.',
      );
    }

    final exp = _asMs(codeData['expires_at']);
    if (exp > 0 && now > exp) {
      return const PasswordResetOutcome(
        success: false,
        error: 'انتهت صلاحية كود الاسترجاع (المدة المحددة 60 دقيقة). اطلب كوداً جديداً من الإدارة.',
      );
    }

    final attempts = _asInt(codeData['attempts'], 0);
    if (attempts >= 5) {
      return const PasswordResetOutcome(
        success: false,
        error: 'تم قفل الكود لتجاوز الحد الأقصى للمحاولات الخاطئة (5 محاولات). اطلب كوداً جديداً من الإدارة.',
      );
    }

    final storedCode = '${codeData['code'] ?? ''}'.trim();
    if (storedCode != cleanCode) {
      final newAttempts = attempts + 1;
      try {
        await _authedPatch(
          '$root/workspaces/$encWs/password_reset_code.json',
          body: jsonEncode({'attempts': newAttempts}),
        );
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L1352', e, stackTrace: st);
      }
      final remaining = 5 - newAttempts;
      return PasswordResetOutcome(
        success: false,
        error: remaining > 0
            ? 'كود الاسترجاع غير مطابق. تبقى لديك $remaining محاولات.'
            : 'كود الاسترجاع غير مطابق. تم قفل الكود لحماية الحساب.',
      );
    }

    // 4. الكود صحيح: جلب البصمة السابقة والبيانات الأساسية قبل التحديث
    String oldHash = '';
    try {
      final metaRes = await _authedGet(
        '$root/workspaces/$encWs/meta.json',
        timeout: const Duration(seconds: 7),
      );
      if (metaRes.statusCode >= 200 && metaRes.statusCode < 300) {
        final metaBody = utf8.decode(metaRes.bodyBytes).trim();
        if (metaBody.isNotEmpty && metaBody != 'null') {
          final metaMap = jsonDecode(metaBody);
          if (metaMap is Map) {
            oldHash = '${metaMap['password_hash'] ?? ''}'.trim();
            if (ownerEmail.isEmpty) {
              ownerEmail =
                  '${metaMap['owner_email'] ?? metaMap['ownerEmail'] ?? metaMap['email'] ?? ''}'
                      .trim()
                      .toLowerCase();
            }
            if (phone.isEmpty) {
              phone = '${metaMap['phone'] ?? metaMap['whatsapp'] ?? ''}'.trim();
            }
            if (storeName.isEmpty) {
              storeName =
                  '${metaMap['storeName'] ?? metaMap['store_name'] ?? metaMap['businessName'] ?? metaMap['name'] ?? ''}'
                      .trim();
            }
          }
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('account_workspace.L1392', e, stackTrace: st);
    }

    final pwHash = Security.hash(cleanPass);
    try {
      // تسجيل عضوية المالك للهوية الحالية (الحقيقية المطابقة للتوكن) أثناء صلاحية الكود قبل استهلاكه
      var activeTok = FirebaseAuthRest.cachedIdToken;
      if (activeTok == null || activeTok.isEmpty) {
        try {
          activeTok = await FirebaseAuthRest.cloudIdToken();
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('account_workspace.L1401', e, stackTrace: st);
        }
      }
      final rawActiveUid = FirebaseAuthRest.currentUid.trim();
      final activeUid =
          (rawActiveUid.isNotEmpty && !rawActiveUid.startsWith('email:'))
              ? rawActiveUid
              : '';
      if (activeUid.isNotEmpty) {
        try {
          await _authedPut(
            '$root/workspaces/$encWs/members/${Uri.encodeComponent(activeUid)}.json',
            body: jsonEncode({
              'role': 'owner',
              'role_code': 'admin',
              'uid': activeUid,
              if (ownerEmail.isNotEmpty) 'email': ownerEmail,
              'joined_via': 'support_reset_code',
              'joined_at': now,
            }),
          );
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('account_workspace.L1421', e, stackTrace: st);
        }
      }

      final patchMetaRes = await _authedPatch(
        '$root/workspaces/$encWs/meta.json',
        body: jsonEncode({
          'password_hash': pwHash,
          'password_updated_at': now,
          'password_updated_by': 'support_reset_code',
          if (oldHash.isNotEmpty)
            'password_history/${now ~/ 1000}': {
              'hash': oldHash,
              'replaced_at': now,
            },
          'updated_at': {'.sv': 'timestamp'},
        }),
      );
      if (patchMetaRes.statusCode < 200 || patchMetaRes.statusCode >= 300) {
        return const PasswordResetOutcome(
          success: false,
          error: 'تعذّر حفظ كلمة المرور في السحابة. تحقق من الاتصال وأعد المحاولة.',
        );
      }

      // تحديث فهارس البريد والهاتف وقائمة منشآت المستخدم أثناء صلاحية الكود وقبل استهلاكه
      if (ownerEmail.isNotEmpty && ownerEmail.contains('@')) {
        try {
          await _authedPatch(
            _emailIndexPath(root, ownerEmail),
            body: jsonEncode({
              'password_hash': pwHash,
              'workspaceId': targetWs,
              'updated_at': now,
            }),
          );
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('account_workspace.L1456', e, stackTrace: st);
        }
        try {
          await _authedPatch(
            '$root/workspaces/_registry/user_workspaces/${emailToKey(ownerEmail)}/$encWs.json',
            body: jsonEncode({
              'workspaceId': targetWs,
              'password_hash': pwHash,
              'updated_at': now,
            }),
          );
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('account_workspace.L1466', e, stackTrace: st);
        }
      }
      final cleanPhone = normalizePhone(phone);
      if (cleanPhone.replaceAll(RegExp(r'[^0-9]'), '').length >= 7) {
        try {
          await _authedPatch(
            _phoneIndexPath(root, cleanPhone),
            body: jsonEncode({
              'password_hash': pwHash,
              'workspaceId': targetWs,
              'updated_at': now,
            }),
          );
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('account_workspace.L1479', e, stackTrace: st);
        }
      }

      // تعليم الكود كمستهلك فوراً لمنع أي إعادة استخدام
      await _authedPatch(
        '$root/workspaces/$encWs/password_reset_code.json',
        body: jsonEncode({
          'used': true,
          'used_at': now,
          'consumed_at': now,
        }),
      );
      try {
        await _authedPatch(
          '$root/workspaces/_registry/password_reset_codes/$cleanCode.json',
          body: jsonEncode({
            'used': true,
            'used_at': now,
          }),
        );
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L1499', e, stackTrace: st);
      }

      // تحديث الذاكرة المحلية وقاعدة SQLite للمنشأة على هذا الجهاز (password_hash + account.passwordHash)
      await updateLocalWorkspacePasswordCache(
        workspaceId: targetWs,
        newHash: pwHash,
        repo: repo,
      );

      // توثيق في سجل العمليات الإدارية
      try {
        await _authedPut(
          '$root/workspaces/$encWs/admin_log/$now.json',
          body: jsonEncode({
            'action': 'client_applied_reset_code',
            'code': cleanCode,
            'applied_at': now,
          }),
        );
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L1518', e, stackTrace: st);
      }

      return PasswordResetOutcome(
        success: true,
        workspaceId: targetWs,
        ownerEmail: ownerEmail,
        phone: phone,
        storeName: storeName,
      );
    } catch (e) {
      return PasswordResetOutcome(
        success: false,
        error: 'تعذّر إتمام عملية الاسترجاع: $e',
      );
    }
  }

  // ────────────────────── معالج الاستعادة متعدد الصفحات ──────────────────────

  /// (الخطوة 1) هل توجد منشأة لهذا المعرّف؟ وماذا نعرف عنها؟
  /// لا يكشف أي بصمة كلمات مرور — فقط بيانات تعريفية عامة.
  static Future<RecoveryTargetSnapshot> resolveRecoveryTarget({
    required String backendUrl,
    required String identifier,
    String countryDialCode = '+967',
  }) async {
    final root = _trimSlashes(backendUrl);
    final clean = identifier.trim();
    if (root.isEmpty || clean.isEmpty) return RecoveryTargetSnapshot.missing;

    String wsId = '';
    String ownerEmail = '';
    String storeName = '';
    String phone = '';

    if (looksLikeEmail(clean)) {
      ownerEmail = clean.toLowerCase();
      try {
        final res = await _authedGet(
          _emailIndexPath(root, ownerEmail),
          timeout: const Duration(seconds: 7),
        );
        if (res.statusCode >= 200 && res.statusCode < 300) {
          final body = utf8.decode(res.bodyBytes).trim();
          if (body.isNotEmpty && body != 'null') {
            final m = jsonDecode(body);
            if (m is Map) {
              wsId = '${m['workspaceId'] ?? m['workspace_id'] ?? ''}'.trim();
              storeName = '${m['storeName'] ?? m['store_name'] ?? ''}'.trim();
              phone = '${m['phone'] ?? ''}'.trim();
            }
          }
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L1571', e, stackTrace: st);
      }

      // مسار رديف 1: التحقق من مساحات العمل في user_workspaces
      if (wsId.isEmpty || wsId == 'default') {
        try {
          final uwRes = await _authedGet(
            '$root/workspaces/_registry/user_workspaces/${emailToKey(ownerEmail)}.json',
            timeout: const Duration(seconds: 7),
          );
          if (uwRes.statusCode >= 200 && uwRes.statusCode < 300) {
            final body = utf8.decode(uwRes.bodyBytes).trim();
            if (body.isNotEmpty && body != 'null') {
              final uwMap = jsonDecode(body);
              if (uwMap is Map && uwMap.isNotEmpty) {
                for (final e in uwMap.values) {
                  if (e is Map) {
                    final cWs = '${e['workspaceId'] ?? e['workspace_id'] ?? e['id'] ?? ''}'.trim();
                    if (cWs.isNotEmpty && cWs != 'default') {
                      wsId = cWs;
                      storeName = '${e['storeName'] ?? e['store_name'] ?? e['businessName'] ?? ''}'.trim();
                      phone = '${e['phone'] ?? ''}'.trim();
                      break;
                    }
                  }
                }
              }
            }
          }
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('account_workspace.L1599', e, stackTrace: st);
        }
      }

      // مسار رديف 2: إذا كان بريد هاتف داخلي، البحث برقم الهاتف
      if ((wsId.isEmpty || wsId == 'default') && isInternalPhoneEmail(ownerEmail)) {
        final digits = ownerEmail.replaceAll(RegExp(r'[^0-9]'), '');
        if (digits.length >= 7) {
          final found = await lookupWorkspaceByPhoneForRecovery(
            backendUrl: root,
            phone: digits,
            countryDialCode: countryDialCode,
          );
          if (found != null) {
            wsId = found.workspaceId;
            storeName = found.storeName;
            phone = found.phone;
            ownerEmail = found.ownerEmail;
          }
        }
      }
    } else {
      final found = await lookupWorkspaceByPhoneForRecovery(
        backendUrl: root,
        phone: clean,
        countryDialCode: countryDialCode,
      );
      if (found != null) {
        wsId = found.workspaceId;
        storeName = found.storeName;
        phone = found.phone;
        ownerEmail = found.ownerEmail;
      }
    }

    if (wsId.isEmpty || wsId == 'default') return RecoveryTargetSnapshot.missing;

    var activity = '';
    try {
      final metaRes = await _authedGet(
        '$root/workspaces/${Uri.encodeComponent(wsId)}/meta.json',
        timeout: const Duration(seconds: 7),
      );
      if (metaRes.statusCode >= 200 && metaRes.statusCode < 300) {
        final metaBody = utf8.decode(metaRes.bodyBytes).trim();
        if (metaBody.isNotEmpty && metaBody != 'null') {
          final m = jsonDecode(metaBody);
          if (m is Map) {
            if (storeName.isEmpty) {
              storeName = '${m['storeName'] ?? m['store_name'] ?? m['businessName'] ?? m['name'] ?? ''}'.trim();
            }
            activity = '${m['businessActivity'] ?? m['activity'] ?? ''}'.trim();
            if (phone.isEmpty) {
              phone = '${m['phone'] ?? m['whatsapp'] ?? ''}'.trim();
            }
            if (ownerEmail.isEmpty) {
              ownerEmail = '${m['owner_email'] ?? m['ownerEmail'] ?? ''}'.trim().toLowerCase();
            }
          }
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('account_workspace.L1659', e, stackTrace: st);
    }

    return RecoveryTargetSnapshot(
      workspaceId: wsId,
      storeName: storeName,
      activity: activity,
      phone: phone,
      ownerEmail: ownerEmail,
    );
  }

  /// (الخطوة 2) هل الكلمة «المتذكَّرة» تطابق بصمة حالية أو سابقة؟
  /// يرجع 1.0 للتطابق التام، 0.75 للتطابق مع سجل سابق، 0 لعدم التطابق.
  static Future<double> passwordRecallScore({
    required String backendUrl,
    required String workspaceId,
    required String candidate,
  }) async {
    final root = _trimSlashes(backendUrl);
    final pass = candidate.trim();
    if (root.isEmpty || workspaceId.trim().isEmpty || pass.isEmpty) return 0;
    try {
      final res = await _authedGet(
        '$root/workspaces/${Uri.encodeComponent(workspaceId)}/meta.json',
        timeout: const Duration(seconds: 7),
      );
      if (res.statusCode < 200 || res.statusCode >= 300) return 0;
      final body = utf8.decode(res.bodyBytes).trim();
      if (body.isEmpty || body == 'null') return 0;
      final meta = jsonDecode(body);
      if (meta is! Map) return 0;

      final current = '${meta['password_hash'] ?? ''}'.trim();
      if (current.isNotEmpty && Security.verify(pass, current)) return 1.0;

      final history = meta['password_history'];
      if (history is Map) {
        for (final v in history.values) {
          final h = '${(v is Map ? (v['hash'] ?? '') : v)}'.trim();
          if (h.isNotEmpty && Security.verify(pass, h)) return 0.75;
        }
      } else if (history is List) {
        for (final v in history) {
          final h = '${(v is Map ? (v['hash'] ?? '') : v)}'.trim();
          if (h.isNotEmpty && Security.verify(pass, h)) return 0.75;
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('account_workspace.L1706', e, stackTrace: st);
    }
    return 0;
  }

  /// آخر سبب فشل لعملية `applyRecoveredPassword` (`AUTH_REQUIRED` | `NETWORK` | `INVALID_INPUT` | `HTTP_*`).
  static String lastApplyErrorCode = '';

  /// (الخطوة 4) حفظ كلمة المرور الجديدة **بعد** اجتياز المعالج أو التعديل من الإعدادات.
  ///
  /// يكتب: بصمة جديدة + سجل البصمة السابقة + الفهارس (`emails_index`, `phones_index`, `user_workspaces`) +
  /// سجل أمني في المنشأة + تحديث التخزين المحلي والقرص عبر `updateLocalWorkspacePasswordCache`.
  static Future<bool> applyRecoveredPassword({
    required String backendUrl,
    required String workspaceId,
    required String newPassword,
    double confidenceScore = 0,
    String deviceId = '',
    String phone = '',
    String email = '',
    Repo? repo,
  }) async {
    lastApplyErrorCode = '';
    final root = _trimSlashes(backendUrl);
    final cleanWs = workspaceId.trim();
    final cleanPass = newPassword.trim();
    if (root.isEmpty || cleanWs.isEmpty || cleanWs == 'default') {
      lastApplyErrorCode = 'INVALID_INPUT';
      return false;
    }
    if (cleanPass.length < 6) {
      lastApplyErrorCode = 'WEAK_PASSWORD';
      return false;
    }

    final now = DateTime.now().millisecondsSinceEpoch;
    final pwHash = Security.hash(cleanPass);
    var saved = false;

    // 1) بصمة جديدة + نقل البصمة القديمة إلى السجل (يتيح «الكلمة المتذكَّرة»).
    try {
      String oldHash = '';
      try {
        final metaRes = await _authedGet(
          '$root/workspaces/${Uri.encodeComponent(cleanWs)}/meta.json',
          timeout: const Duration(seconds: 7),
        );
        if (metaRes.statusCode >= 200 && metaRes.statusCode < 300) {
          final m = jsonDecode(utf8.decode(metaRes.bodyBytes).trim());
          if (m is Map) oldHash = '${m['password_hash'] ?? ''}'.trim();
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L1756', e, stackTrace: st);
      }

      final res = await _authedPatch(
        '$root/workspaces/${Uri.encodeComponent(cleanWs)}/meta.json',
        body: jsonEncode({
          'password_hash': pwHash,
          'password_updated_at': now,
          'password_updated_by': 'recovery_wizard',
          if (oldHash.isNotEmpty)
            'password_history/${now ~/ 1000}': {
              'hash': oldHash,
              'replaced_at': now,
            },
          'updated_at': {'.sv': 'timestamp'},
        }),
      );
      if (res.statusCode == 401 || res.statusCode == 403) {
        lastApplyErrorCode = 'AUTH_REQUIRED';
      } else if (res.statusCode < 200 || res.statusCode >= 300) {
        lastApplyErrorCode = 'HTTP_${res.statusCode}';
      }
      saved = res.statusCode >= 200 && res.statusCode < 300;
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('account_workspace.L1778', e, stackTrace: st);
      lastApplyErrorCode = 'NETWORK';
    }

    if (!saved) {
      if (lastApplyErrorCode.isEmpty) lastApplyErrorCode = 'NETWORK';
      return false;
    }

    // 2) الفهارس (بريد/هاتف/قائمة منشآت المستخدم) لتظل الوجهة متطابقة على كل الأجهزة.
    final cleanEmail = email.trim().toLowerCase();
    final cleanPhone = normalizePhone(phone);
    final encWs = Uri.encodeComponent(cleanWs);
    if (cleanEmail.isNotEmpty && cleanEmail.contains('@')) {
      try {
        await _authedPatch(
          _emailIndexPath(root, cleanEmail),
          body: jsonEncode({
            'workspaceId': cleanWs,
            'email': cleanEmail,
            'password_hash': pwHash,
            'updated_at': {'.sv': 'timestamp'},
          }),
        );
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L1802', e, stackTrace: st);
      }
      try {
        await _authedPatch(
          '$root/workspaces/_registry/user_workspaces/${emailToKey(cleanEmail)}/$encWs.json',
          body: jsonEncode({
            'workspaceId': cleanWs,
            'ownerEmail': cleanEmail,
            'password_hash': pwHash,
            'updated_at': {'.sv': 'timestamp'},
          }),
        );
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L1813', e, stackTrace: st);
      }
    }
    if (cleanPhone.replaceAll(RegExp(r'[^0-9]'), '').length >= 7) {
      try {
        await _authedPatch(
          _phoneIndexPath(root, cleanPhone),
          body: jsonEncode({
            'workspaceId': cleanWs,
            'phone': cleanPhone,
            if (cleanEmail.isNotEmpty) 'email': cleanEmail,
            'password_hash': pwHash,
            'updated_at': {'.sv': 'timestamp'},
          }),
        );
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L1827', e, stackTrace: st);
      }
    }

    // 3) تحديث الذاكرة المحلية للمنشأة (SharedPreferences + SQLite) وسجل الأمان السحابي
    await updateLocalWorkspacePasswordCache(
      workspaceId: cleanWs,
      newHash: pwHash,
      repo: repo,
    );

    try {
      await _authedPut(
        '$root/workspaces/$encWs/security_log/$now.json',
        body: jsonEncode({
          'action': 'password_recovered_by_wizard',
          'confidence_score': confidenceScore,
          'device_id': deviceId.trim(),
          'at': now,
        }),
      );
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('account_workspace.L1847', e, stackTrace: st);
    }

    return true;
  }

  static String _briefError(Object e) {
    final s = '$e'.replaceAll('\n', ' ').trim();
    return s.length <= 90 ? s : '${s.substring(0, 90)}…';
  }

  static String _trimSlashes(String url) {
    var out = url.trim();
    while (out.endsWith('/')) {
      out = out.substring(0, out.length - 1);
    }
    return out;
  }

  /// فحص متوازٍ وسريع (O(1)) في Firebase Realtime Database لتحديد مساحة العمل المرتبطة بالحساب
  /// بسقف زمني كلي لا يتعدى 8 ثوانٍ (دون أي تنزيل شامل لشجرة `/workspaces.json`):
  ///   1) فهرس البريد (`/workspaces/_registry/emails_index/{emailKey}`)
  ///   2) فهرس منشآت المستخدم (`/workspaces/_registry/user_workspaces/{emailKey}`)
  ///   3) فهرس الحساب المباشر (`/workspaces/_registry/accounts_index/{uid}`)
  ///   4) فهرس التجربة والاشتراك المرتبط بـ UID (`/trials/{uidFp}`)
  static Future<CloudWorkspaceResolution> resolveWorkspaceInCloud({
    required String backendUrl,
    required String email,
    String uid = '',
    String deviceId = '',
    String deviceFingerprint = '',
    String phone = '',
  }) async {
    final clean = email.trim().toLowerCase();
    final cleanUid = uid.trim();
    final cleanDev = deviceId.trim();
    final cleanFp = deviceFingerprint.trim();
    final cleanPhone = phone.replaceAll(RegExp(r'[^\d]'), '');

    if (clean.isEmpty &&
        cleanUid.isEmpty &&
        cleanDev.isEmpty &&
        cleanFp.isEmpty &&
        cleanPhone.isEmpty) {
      return const CloudWorkspaceResolution.notFound();
    }
    final root = _trimSlashes(backendUrl);
    if (root.isEmpty) {
      return const CloudWorkspaceResolution.notFound();
    }

    var anyHttpOk = false;
    var anyTimeout = false;
    var anyNetworkError = false;

    Future<CloudWorkspaceResolution?> checkEmailsIndex() async {
      if (clean.isEmpty) return null;
      try {
        final res = await _authedGet(
          _emailIndexPath(backendUrl, clean),
          timeout: const Duration(seconds: 7),
        );
        if (res.statusCode >= 200 && res.statusCode < 300) {
          anyHttpOk = true;
          final body = utf8.decode(res.bodyBytes).trim();
          if (body.isNotEmpty && body != 'null') {
            final m = jsonDecode(body);
            if (m is Map) {
              final ws = '${m['workspaceId'] ?? m['workspace_id'] ?? ''}'.trim();
              if (ws.isNotEmpty && ws != 'default') {
                final role = '${m['role'] ?? 'owner'}'.trim();
                final roleCode =
                    '${m['role_code'] ?? m['roleCode'] ?? (role == 'member' ? 'cashier' : 'admin')}'
                        .trim();
                return CloudWorkspaceResolution(
                  workspaceId: ws,
                  role: role.isEmpty ? 'owner' : role,
                  memberRoleCode: roleCode.isEmpty ? 'admin' : roleCode,
                  meta: Map<String, dynamic>.from(m),
                  status: CloudWorkspaceResolutionStatus.found,
                );
              }
            }
          }
        } else {
          anyNetworkError = true;
        }
      } on TimeoutException {
        anyTimeout = true;
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L1935', e, stackTrace: st);
        anyNetworkError = true;
      }
      return null;
    }

    Future<CloudWorkspaceResolution?> checkUserWorkspaces() async {
      if (clean.isEmpty) return null;
      try {
        final uwRes = await _authedGet(
          '$root/workspaces/_registry/user_workspaces/${emailToKey(clean)}.json',
          timeout: const Duration(seconds: 7),
        );
        if (uwRes.statusCode >= 200 && uwRes.statusCode < 300) {
          anyHttpOk = true;
          final uwBody = utf8.decode(uwRes.bodyBytes).trim();
          if (uwBody.isNotEmpty && uwBody != 'null') {
            final uwMap = jsonDecode(uwBody);
            if (uwMap is Map) {
              for (final entry in uwMap.entries) {
                final v = entry.value;
                final ws = v is Map
                    ? '${v['workspaceId'] ?? v['workspace_id'] ?? entry.key}'
                        .trim()
                    : '${entry.key}'.trim();
                if (ws.isNotEmpty && ws != 'default') {
                  final role =
                      v is Map ? '${v['role'] ?? 'owner'}'.trim() : 'owner';
                  final roleCode = v is Map
                      ? '${v['role_code'] ?? v['roleCode'] ?? (role == 'member' ? 'cashier' : 'admin')}'
                          .trim()
                      : 'admin';
                  return CloudWorkspaceResolution(
                    workspaceId: ws,
                    role: role.isEmpty ? 'owner' : role,
                    memberRoleCode: roleCode.isEmpty ? 'admin' : roleCode,
                    meta: v is Map ? Map<String, dynamic>.from(v) : null,
                    status: CloudWorkspaceResolutionStatus.found,
                  );
                }
              }
            }
          }
        } else {
          anyNetworkError = true;
        }
      } on TimeoutException {
        anyTimeout = true;
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L1983', e, stackTrace: st);
        anyNetworkError = true;
      }
      return null;
    }

    Future<CloudWorkspaceResolution?> checkAccountsIndexByUid() async {
      if (cleanUid.isEmpty) return null;
      try {
        final res = await _authedGet(
          _indexPath(backendUrl, cleanUid),
          timeout: const Duration(seconds: 7),
        );
        if (res.statusCode >= 200 && res.statusCode < 300) {
          anyHttpOk = true;
          final body = utf8.decode(res.bodyBytes).trim();
          if (body.isNotEmpty && body != 'null') {
            final m = jsonDecode(body);
            if (m is Map) {
              final ws = '${m['workspaceId'] ?? m['workspace_id'] ?? ''}'.trim();
              if (ws.isNotEmpty && ws != 'default') {
                final role = '${m['role'] ?? 'owner'}'.trim();
                return CloudWorkspaceResolution(
                  workspaceId: ws,
                  role: role.isEmpty ? 'owner' : role,
                  meta: Map<String, dynamic>.from(m),
                  status: CloudWorkspaceResolutionStatus.found,
                );
              }
            }
          }
        } else {
          anyNetworkError = true;
        }
      } on TimeoutException {
        anyTimeout = true;
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L2019', e, stackTrace: st);
        anyNetworkError = true;
      }
      return null;
    }

    Future<CloudWorkspaceResolution?> checkTrialsByUid() async {
      if (cleanUid.isEmpty) return null;
      try {
        final uidFp = SubscriptionGuard.fingerprintHash('uid:$cleanUid');
        final trRes = await _authedGet(
          '$root/trials/$uidFp.json',
          timeout: const Duration(seconds: 7),
        );
        if (trRes.statusCode >= 200 && trRes.statusCode < 300) {
          anyHttpOk = true;
          final trBody = utf8.decode(trRes.bodyBytes).trim();
          if (trBody.isNotEmpty && trBody != 'null') {
            final trMap = jsonDecode(trBody);
            if (trMap is Map) {
              final ws =
                  '${trMap['workspace_id'] ?? trMap['workspaceId'] ?? ''}'
                      .trim();
              final trEmail =
                  '${trMap['owner_email'] ?? trMap['email'] ?? ''}'
                      .trim()
                      .toLowerCase();
              if (ws.isNotEmpty &&
                  ws != 'default' &&
                  (trEmail.isEmpty || clean.isEmpty || trEmail == clean)) {
                return CloudWorkspaceResolution(
                  workspaceId: ws,
                  role: 'owner',
                  meta: Map<String, dynamic>.from(trMap),
                  status: CloudWorkspaceResolutionStatus.found,
                );
              }
            }
          }
        } else {
          anyNetworkError = true;
        }
      } on TimeoutException {
        anyTimeout = true;
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L2063', e, stackTrace: st);
        anyNetworkError = true;
      }
      return null;
    }

    Future<CloudWorkspaceResolution?> checkDeviceIndexById() async {
      if (cleanDev.isEmpty) return null;
      try {
        final res = await _authedGet(
          '$root/workspaces/_registry/device_index/$cleanDev.json',
          timeout: const Duration(seconds: 7),
        );
        if (res.statusCode >= 200 && res.statusCode < 300) {
          anyHttpOk = true;
          final body = utf8.decode(res.bodyBytes).trim();
          if (body.isNotEmpty && body != 'null') {
            final m = jsonDecode(body);
            if (m is Map) {
              final ws =
                  '${m['workspaceId'] ?? m['workspace_id'] ?? ''}'.trim();
              if (ws.isNotEmpty && ws != 'default') {
                final role = '${m['role'] ?? 'owner'}'.trim();
                final roleCode =
                    '${m['role_code'] ?? m['roleCode'] ?? (role == 'member' ? 'cashier' : 'admin')}'
                        .trim();
                return CloudWorkspaceResolution(
                  workspaceId: ws,
                  role: role.isEmpty ? 'owner' : role,
                  memberRoleCode: roleCode.isEmpty ? 'admin' : roleCode,
                  meta: Map<String, dynamic>.from(m),
                  status: CloudWorkspaceResolutionStatus.found,
                );
              }
            }
          }
        } else {
          anyNetworkError = true;
        }
      } on TimeoutException {
        anyTimeout = true;
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L2104', e, stackTrace: st);
        anyNetworkError = true;
      }
      return null;
    }

    Future<CloudWorkspaceResolution?> checkDeviceIndexByFingerprint() async {
      if (cleanFp.isEmpty) return null;
      try {
        final res = await _authedGet(
          '$root/workspaces/_registry/device_index/$cleanFp.json',
          timeout: const Duration(seconds: 7),
        );
        if (res.statusCode >= 200 && res.statusCode < 300) {
          anyHttpOk = true;
          final body = utf8.decode(res.bodyBytes).trim();
          if (body.isNotEmpty && body != 'null') {
            final m = jsonDecode(body);
            if (m is Map) {
              final ws =
                  '${m['workspaceId'] ?? m['workspace_id'] ?? ''}'.trim();
              if (ws.isNotEmpty && ws != 'default') {
                final role = '${m['role'] ?? 'owner'}'.trim();
                final roleCode =
                    '${m['role_code'] ?? m['roleCode'] ?? (role == 'member' ? 'cashier' : 'admin')}'
                        .trim();
                return CloudWorkspaceResolution(
                  workspaceId: ws,
                  role: role.isEmpty ? 'owner' : role,
                  memberRoleCode: roleCode.isEmpty ? 'admin' : roleCode,
                  meta: Map<String, dynamic>.from(m),
                  status: CloudWorkspaceResolutionStatus.found,
                );
              }
            }
          }
        } else {
          anyNetworkError = true;
        }
      } on TimeoutException {
        anyTimeout = true;
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L2145', e, stackTrace: st);
        anyNetworkError = true;
      }
      return null;
    }

    Future<CloudWorkspaceResolution?> checkTrialsByFingerprint() async {
      if (cleanFp.isEmpty) return null;
      try {
        final res = await _authedGet(
          '$root/trials/$cleanFp.json',
          timeout: const Duration(seconds: 7),
        );
        if (res.statusCode >= 200 && res.statusCode < 300) {
          anyHttpOk = true;
          final body = utf8.decode(res.bodyBytes).trim();
          if (body.isNotEmpty && body != 'null') {
            final m = jsonDecode(body);
            if (m is Map) {
              final ws =
                  '${m['workspace_id'] ?? m['workspaceId'] ?? ''}'.trim();
              if (ws.isNotEmpty && ws != 'default') {
                return CloudWorkspaceResolution(
                  workspaceId: ws,
                  role: 'owner',
                  meta: Map<String, dynamic>.from(m),
                  status: CloudWorkspaceResolutionStatus.found,
                );
              }
            }
          }
        } else {
          anyNetworkError = true;
        }
      } on TimeoutException {
        anyTimeout = true;
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L2181', e, stackTrace: st);
        anyNetworkError = true;
      }
      return null;
    }

    Future<CloudWorkspaceResolution?> checkPhonesIndex() async {
      if (cleanPhone.length < 7) return null;
      // فحص فهرس الهواتف عبر كافة صيغ الرقم (+967 / 0 / الخام) لمنع ازدواج المنشآت.
      for (final cand in phoneRecoveryCandidates(cleanPhone)) {
        try {
          final res = await _authedGet(
            _phoneIndexPath(root, cand),
            timeout: const Duration(seconds: 7),
          );
          if (res.statusCode >= 200 && res.statusCode < 300) {
            anyHttpOk = true;
            final body = utf8.decode(res.bodyBytes).trim();
            if (body.isNotEmpty && body != 'null') {
              final m = jsonDecode(body);
              if (m is Map) {
                final ws =
                    '${m['workspaceId'] ?? m['workspace_id'] ?? ''}'.trim();
                if (ws.isNotEmpty && ws != 'default') {
                  return CloudWorkspaceResolution(
                    workspaceId: ws,
                    role: 'owner',
                    meta: Map<String, dynamic>.from(m),
                    status: CloudWorkspaceResolutionStatus.found,
                  );
                }
              }
            }
          }
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('account_workspace.L2215', e, stackTrace: st);
        }
      }
      return null;
    }

    try {
      final results = await Future.wait<CloudWorkspaceResolution?>([
        checkEmailsIndex(),
        checkUserWorkspaces(),
        checkAccountsIndexByUid(),
        checkTrialsByUid(),
        checkDeviceIndexById(),
        checkDeviceIndexByFingerprint(),
        checkTrialsByFingerprint(),
        checkPhonesIndex(),
      ]).timeout(const Duration(seconds: 10));

      final foundList = results.whereType<CloudWorkspaceResolution>().where((r) => r.found).toList();

      if (foundList.isNotEmpty) {
        // نرجّح دائماً المنشآت النشطة/المدفوعة (active / enterprise) على المنشآت التجريبية
        final activeMatch = foundList.firstWhere(
          (r) {
            final st = '${r.meta?['status'] ?? r.meta?['subscriptionStatus'] ?? ''}'.trim().toLowerCase();
            final plan = '${r.meta?['plan_type'] ?? r.meta?['planType'] ?? ''}'.trim().toLowerCase();
            return st == 'active' || plan == 'enterprise';
          },
          orElse: () => foundList.first,
        );
        return activeMatch;
      }
    } on TimeoutException {
      return const CloudWorkspaceResolution.timeout();
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('account_workspace.L2248', e, stackTrace: st);
      return const CloudWorkspaceResolution.networkError();
    }

    if (anyHttpOk) {
      return const CloudWorkspaceResolution.notFound();
    }
    if (anyTimeout) {
      return const CloudWorkspaceResolution.timeout();
    }
    if (anyNetworkError) {
      return const CloudWorkspaceResolution.networkError();
    }
    return const CloudWorkspaceResolution.notFound();
  }

  /// قراءة مساحة العمل المرتبطة بالبريد الإلكتروني من الفهرس السحابي — '' إن لم تُسجَّل بعد.
  static Future<String> lookupByEmail({
    required String backendUrl,
    required String email,
  }) async {
    final res = await resolveWorkspaceInCloud(
      backendUrl: backendUrl,
      email: email,
    );
    return res.found ? res.workspaceId : '';
  }

  /// تسجيل ربط مساحة العمل بالبريد الإلكتروني في الفهرس السحابي وبيانات المساحة (meta)
  /// وقائمة منشآت المستخدم (`user_workspaces`).
  static Future<void> bindEmailWorkspace({
    required String backendUrl,
    required String email,
    required String workspaceId,
    String uid = '',
    Map<String, Object?>? extraMeta,
    bool force = false,
  }) async {
    final clean = email.trim().toLowerCase();
    final cleanUid = uid.trim();
    final validUid =
        cleanUid.isNotEmpty && !cleanUid.startsWith('email:') ? cleanUid : '';
    if (clean.isEmpty || workspaceId.isEmpty || workspaceId == 'default') return;
    try {
      String targetWs = workspaceId;
      if (!force) {
        // منع إضافة مساحة ثانية لنفس البريد الإلكتروني تلقائياً إذا كانت له مساحة سابقة مسجلة.
        final existing =
            await lookupByEmail(backendUrl: backendUrl, email: clean);
        if (existing.isNotEmpty && existing != 'default') {
          targetWs = existing;
        }
      }

      // (تدقيق 2026-11-04) PATCH بدل PUT: دمج الحقول دون مسح ما كتبته تدفقات
      // أخرى (الاشتراك/الحالة/الملكية) في نفس العقدة.
      await _authedPatch(
        _emailIndexPath(backendUrl, clean),
        body: jsonEncode({
          'workspaceId': targetWs,
          'email': clean,
          if (validUid.isNotEmpty) 'owner_uid': validUid,
          if (extraMeta != null) ...extraMeta,
          'updated_at': {'.sv': 'timestamp'},
        }),
      );

      final root = backendUrl.replaceAll(RegExp(r'/+$'), '');
      // meta.json بالـPATCH حصراً — PUT كان يمحو حقول الاشتراك والحالة كاملة.
      await _authedPatch(
        '$root/workspaces/${Uri.encodeComponent(targetWs)}/meta.json',
        body: jsonEncode({
          'id': targetWs,
          'owner_email': clean,
          if (validUid.isNotEmpty) 'owner_uid': validUid,
          if (extraMeta != null) ...extraMeta,
          'updated_at': {'.sv': 'timestamp'},
        }),
      );

      // تسجيل المنشأة أيضاً في سجل منشآت المستخدم لتمكينه من التبديل بين منشآته بسهولة
      try {
        await _authedPatch(
          '$root/workspaces/_registry/user_workspaces/${emailToKey(clean)}/${Uri.encodeComponent(targetWs)}.json',
          body: jsonEncode({
            'workspaceId': targetWs,
            'ownerEmail': clean,
            if (validUid.isNotEmpty) 'owner_uid': validUid,
            'role': 'owner',
            if (extraMeta != null) ...extraMeta,
            'updated_at': {'.sv': 'timestamp'},
          }),
          timeout: const Duration(seconds: 10),
        );
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L2342', e, stackTrace: st);
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('account_workspace.L2343', e, stackTrace: st);
    }
  }

  /// قراءة مساحة الحساب من الفهرس — '' إن لم تُسجَّل بعد.
  static Future<String> lookup({
    required String backendUrl,
    required String uid,
  }) async {
    try {
      final res = await _authedGet(
        _indexPath(backendUrl, uid),
        timeout: const Duration(seconds: 12),
      );
      if (res.statusCode < 200 || res.statusCode >= 300) return '';
      final body = utf8.decode(res.bodyBytes).trim();
      if (body.isEmpty || body == 'null') return '';
      final m = jsonDecode(body);
      if (m is! Map) return '';
      final ws = '${m['workspaceId'] ?? m['workspace_id'] ?? ''}'.trim();
      return ws == 'default' ? '' : ws;
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('account_workspace.L2363', e, stackTrace: st);
      return '';
    }
  }

  /// تسجيل ربط الحساب بمساحته (لا يُستبدل ربط قائم بمساحة أخرى إلا عند التوجيه الصريح force).
  static Future<void> bind({
    required String backendUrl,
    required String uid,
    required String workspaceId,
    String email = '',
    String phone = '',
    Map<String, Object?>? extraMeta,
    bool force = false,
  }) async {
    if (workspaceId.isEmpty || workspaceId == 'default') return;
    try {
      if (!force && uid.isNotEmpty) {
        final existing = await lookup(backendUrl: backendUrl, uid: uid);
        if (existing.isNotEmpty && existing != workspaceId) return;
      }
      if (uid.isNotEmpty) {
        try {
          // (تدقيق 2026-11-04) PATCH: الحفاظ على الحقول المرافقة (الهاتف/الوسوم).
          await _authedPatch(
            _indexPath(backendUrl, uid),
            body: jsonEncode({
              'workspaceId': workspaceId,
              'email': email.trim().toLowerCase(),
              if (phone.trim().isNotEmpty) 'phone': normalizePhone(phone),
              if (extraMeta != null) ...extraMeta,
              'updated_at': {'.sv': 'timestamp'},
            }),
          );
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('account_workspace.L2397', e, stackTrace: st);
        }
      }
      if (email.trim().isNotEmpty) {
        await bindEmailWorkspace(
          backendUrl: backendUrl,
          email: email,
          workspaceId: workspaceId,
          uid: uid,
          extraMeta: extraMeta,
          force: force,
        );
      }
      if (phone.trim().isNotEmpty) {
        final pwHash = '${extraMeta?['password_hash'] ?? ''}'.trim();
        await bindPhoneWorkspace(
          backendUrl: backendUrl,
          phone: phone,
          workspaceId: workspaceId,
          email: email,
          passwordHash: pwHash,
        );
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('account_workspace.L2419', e, stackTrace: st);
    }
  }

  /// حساب عدد السجلات المحاسبية الفعّالة داخل حمولة نسخة/لقطة للمفاضلة بين النسخ.
  static int _countPayloadRecords(Map<String, Object?>? payload) {
    if (payload == null) return 0;
    final data = payload['data'] is Map ? payload['data'] as Map : payload;
    int total = 0;
    for (final k in const [
      'accounts',
      'transactions',
      'vouchers',
      'items',
      'operations',
    ]) {
      final list = data[k];
      if (list is List) total += list.length;
    }
    return total;
  }

  /// ربط الحساب مع فحص وتوجيه الحسابات (Workspace Resolver / Auth Gate):
  ///   • يفحص عقدة مساحات العمل في Firebase Realtime Database (`owner_email == currentUser.email` أو عضو في `roster`).
  ///   • السيناريو الأول (المستخدم لديه منشأة سابقة): يجلب `workspaceId` ويعينه كمعرف نشط ويفتح `nexora_${workspaceId}.db`.
  ///   • السيناريو الثاني (المستخدم جديد تماماً ولا يملك أي منشأة): عند تفعيل `forceIsolateNewUser` أو اختلاف المالك،
  ///     يمنع فتح أو ربط أي بيانات سابقة على الهاتف ويعزله لإنشاء منشأة جديدة.
  static Future<AccountLinkOutcome> linkAccountOnly(
    Repo repo, {
    required String backendUrl,
    required FirebaseAccount account,
    bool forceIsolateNewUser = false,
  }) async {
    if (account.uid.isEmpty && account.email.trim().isEmpty) {
      return AccountLinkOutcome.failed;
    }
    try {
      // جهاز عضو في مجموعة لا يُمَسّ ولا يُسمح له بتسجيل حساب Google أثناء ارتباطه بالمنشأة.
      if (await repo.workspaceMode() == 'member') {
        return AccountLinkOutcome.memberUntouched;
      }

      // تفعيل توكن الحساب أو التوكن الصامت فوراً لضمان نجاح كافة استعلامات البحث والاسترداد في السحابة
      FirebaseAuthRest.primeAccountInMemory(account);
      if (FirebaseAuthRest.cachedIdToken == null ||
          FirebaseAuthRest.cachedIdToken!.isEmpty) {
        try {
          await FirebaseAuthRest.initSilentAuth(repo)
              .timeout(const Duration(seconds: 6));
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('account_workspace.L2467', e, stackTrace: st);
        }
      }

      // فحص الهوية السابقة للمنشأة المحلية قبل أي تعديل لمنع تداخل بيانات الحسابات
      final stBefore = await repo.settings();
      String wsOwnerEmail = '';
      String wsOwnerUid = '';
      try {
        final db0 = await repo.database;
        final wsRows = await db0.query(
          'workspaces',
          where: 'id = ?',
          whereArgs: [repo.requireWorkspaceId],
          limit: 1,
        );
        if (wsRows.isNotEmpty) {
          wsOwnerEmail = '${wsRows.first['owner_email'] ?? ''}'.trim();
          wsOwnerUid = '${wsRows.first['owner_google_id'] ?? ''}'.trim();
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L2486', e, stackTrace: st);
      }

      final prevEmail = (stBefore['account.email'] ??
              stBefore['email'] ??
              stBefore[FirebaseAuthRest.lastOwnerEmailKey] ??
              wsOwnerEmail)
          .trim()
          .toLowerCase();
      final prevUid = (stBefore['account.uid'] ??
              stBefore[FirebaseAuthRest.lastOwnerUidKey] ??
              wsOwnerUid)
          .trim();
      final incomingEmail = account.email.trim().toLowerCase();
      final incomingUid = account.uid.trim();
      final isDifferentAccount = (prevEmail.isNotEmpty &&
              incomingEmail.isNotEmpty &&
              prevEmail != incomingEmail) ||
          (prevUid.isNotEmpty &&
              incomingUid.isNotEmpty &&
              prevUid != incomingUid &&
              (prevEmail.isEmpty || prevEmail != incomingEmail));

      // ══ (معالج فحص وتوجيه الحسابات — Workspace Resolver / Auth Gate) ══
      if (backendUrl.isNotEmpty) {
        final localWs = repo.requireWorkspaceId;
        String remoteWs = '';
        CloudWorkspaceResolution? resolution;
        try {
          resolution = await resolveWorkspaceInCloud(
            backendUrl: backendUrl,
            email: account.email,
            uid: account.uid,
          ).timeout(
            const Duration(seconds: 8),
            onTimeout: () => const CloudWorkspaceResolution.timeout(),
          );
          if (resolution.found) {
            remoteWs = resolution.workspaceId;
          }
          // إذا لم يُعثر على المنشأة في السحابة (أو كان الاتصال ضعيفاً)، نفحص قواعد البيانات المحفوظة محلياً على الجهاز لنفس البريد
          if (remoteWs.isEmpty &&
              !repo.hasCustomDatabaseProvider &&
              incomingEmail.isNotEmpty) {
            final localMatches = await findLocalWorkspacesOnDevice(
              filterEmail: incomingEmail,
            );
            if (localMatches.isNotEmpty) {
              remoteWs = localMatches.first.workspaceId;
              resolution = CloudWorkspaceResolution(
                workspaceId: remoteWs,
                role: localMatches.first.role,
                meta: localMatches.first.toJson(),
              );
            }
          }
          // لا يُفحص رقم الهاتف المحلي إلا إذا لم يكن الجهاز مملوكاً لبريد سابق مختلف ولم يكن مستخدماً جديداً معزولاً
          if (remoteWs.isEmpty &&
              !forceIsolateNewUser &&
              !isDifferentAccount &&
              prevEmail.isEmpty &&
              prevUid.isEmpty) {
            final savedPhone = (stBefore['phone'] ??
                    stBefore['whatsapp'] ??
                    stBefore['user.phone'] ??
                    '')
                .trim();
            if (savedPhone.isNotEmpty) {
              remoteWs = await lookupByPhone(
                      backendUrl: backendUrl, phone: savedPhone)
                  .timeout(const Duration(seconds: 6), onTimeout: () => '');
            }
          }
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('account_workspace.L2558', e, stackTrace: st);
        }

        final localAccounts =
            await repo.accounts(includeArchived: true, includeDeleted: true);

        if (remoteWs.isNotEmpty &&
            remoteWs != 'default' &&
            (remoteWs != localWs ||
                isDifferentAccount ||
                forceIsolateNewUser ||
                localAccounts.isEmpty)) {
          final outcome = await _switchWorkspace(
            repo,
            backendUrl: backendUrl,
            account: account,
            fromWorkspaceId: localWs,
            toWorkspaceId: remoteWs,
            resolutionMeta: resolution?.meta,
            resolvedRole: resolution?.role ?? 'owner',
            memberRoleCode: resolution?.memberRoleCode ?? 'admin',
          ).timeout(const Duration(seconds: 35),
              onTimeout: () => AccountLinkOutcome.failed);
          if (outcome == AccountLinkOutcome.switched) {
            await FirebaseAuthRest.saveSession(repo, account);
            if (account.email.trim().isNotEmpty) {
              await repo.setSetting('account.email', account.email.trim());
              await repo.setSetting('email', account.email.trim());
            }
            final resolvedRole = resolution?.role ?? 'owner';
            if (resolvedRole == 'member') {
              await repo.ensureSelfPermissionRow(
                  roleCode: resolution?.memberRoleCode ?? 'cashier');
            } else {
              await repo.checkAndAutoPromoteManager();
              await repo.ensureSelfPermissionRow(roleCode: 'admin');
              await repo.restoreManagerOwnership();
            }
            await repo.setSetting('has_completed_onboarding', '1');
            await repo.setSetting('onboardingCompleted', '1');
            final stAfter = await repo.settings();
            await saveWorkspaceToLocalRegistry(
              WorkspaceInfo(
                workspaceId: remoteWs,
                storeName: (stAfter['businessName'] ?? 'منشأتي').trim(),
                businessActivity: (stAfter['businessActivity'] ?? '').trim(),
                defaultCurrency: (stAfter['defaultCurrency'] ?? 'YER').trim(),
                phone: (stAfter['phone'] ?? stAfter['whatsapp'] ?? '').trim(),
                ownerEmail: account.email.trim().toLowerCase(),
                role: resolvedRole,
                isCurrent: true,
              ),
            );
            await FirebaseAuthRest.saveWorkspaceSessionPrefs(
              workspaceId: remoteWs,
              userRole: resolvedRole == 'member'
                  ? (resolution?.memberRoleCode ?? 'member')
                  : 'owner',
              businessName: (stAfter['businessName'] ?? '').trim(),
              ownerEmail: account.email.trim().toLowerCase(),
              ownerUid: account.uid,
              displayName: account.displayName,
            );
            if (resolvedRole != 'member') {
              await _afterLink(repo, backendUrl, account, remoteWs)
                  .timeout(const Duration(seconds: 8), onTimeout: () {})
                  .catchError((_) {});
            }
          }
          // ⚠️ حاسم: طالما وُجدت مساحة سابقة (remoteWs) لهذا البريد/الحساب،
          // يُمنع منعاً باتاً المتابعة لربط المساحة المحلية الفارغة (localWs)
          // أو الكتابة فوق الفهرس السحابي بمساحة ثانية!
          return outcome;
        }
      }

      // السيناريو الثاني (المستخدم جديد تماماً ولا يملك أي منشأة على السحابة):
      // ══ (إصلاح المنشآت الوهمية — Ghost Workspaces) ══
      // هذا المسار مقصور حصرياً على الطلب الصريح forceIsolateNewUser == true.
      // لا يُولَّد معرف مساحة جديد ولا تُنشأ قاعدة بيانات افتراضية
      // (nexora_WS-XXXX.db) من خلف المستخدم أثناء تسجيل الدخول العادي،
      // حتى لو اختلف البريد الوارد عن بريد الجهاز السابق: في تلك الحالة
      // يبقى التوجيه للمنشأة المعتمدة أعلاه (سحابياً أو محلياً) هو الحكم.
      if (forceIsolateNewUser) {
        try {
          final oldData =
              await repo.exportAll(withImages: false, localOnly: true);
          await FactoryReset.silentBackup(oldData,
              fileName: FactoryReset.kBackupBeforeSwitch);
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('account_workspace.L2646', e, stackTrace: st);
        }
        final newWsId = generateWorkspaceId();
        await repo.isolateForWorkspaceSwitch(
          targetWorkspaceId: newWsId,
          resetOnboarding: false,
        );
        await repo.setSetting('onboardingCompleted', '1');
        await repo.setSetting('has_completed_onboarding', '1');
        await FirebaseAuthRest.resetAnonymousSession(repo);
        await FirebaseAuthRest.ensureScopedAnonymous(repo, newWsId);
        await FirebaseAuthRest.initSilentAuth(repo);
        await FirebaseAuthRest.saveSession(repo, account);
        if (account.email.trim().isNotEmpty) {
          await repo.setSetting('account.email', account.email.trim());
          await repo.setSetting('email', account.email.trim());
        }
        if (account.displayName.trim().isNotEmpty) {
          await repo.setSetting('account.name', account.displayName.trim());
        }
        await repo.setSetting('account.type', 'enterprise');
        await repo.checkAndAutoPromoteManager();
        await repo.ensureSelfPermissionRow(roleCode: 'admin');
        await repo.restoreManagerOwnership(syncToCloud: false);
        if (backendUrl.isNotEmpty) {
          await _afterLink(repo, backendUrl, account, newWsId)
              .timeout(const Duration(seconds: 6), onTimeout: () {})
              .catchError((_) {});
        }
        return AccountLinkOutcome.isolatedNewWorkspace;
      }

      // (Offline-First) الجلسة تُحفظ أولاً — نجاح الربط لا يعتمد على الشبكة.
      await AppDatabase.instance.openForWorkspace(repo.requireWorkspaceId);
      await FirebaseAuthRest.saveSession(repo, account);
      if (account.email.trim().isNotEmpty) {
        await repo.setSetting('account.email', account.email.trim());
      }
      await repo.checkAndAutoPromoteManager();
      await repo.ensureSelfPermissionRow(roleCode: 'admin');
      await repo.restoreManagerOwnership();

      if (backendUrl.isNotEmpty) {
        await _afterLink(repo, backendUrl, account, repo.requireWorkspaceId)
            .timeout(const Duration(seconds: 6), onTimeout: () {})
            .catchError((_) {});
      }
      return AccountLinkOutcome.migrated;
    } on CloudJoinException {
      rethrow;
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('account_workspace.L2695', e, stackTrace: st);
      return AccountLinkOutcome.failed;
    }
  }

  /// (دفعة 65) تنفيذ التبديل الآمن إلى مساحة أخرى واسترجاع كافة بياناتها: **الدمج ممنوع**.
  static Future<AccountLinkOutcome> _switchWorkspace(
    Repo repo, {
    required String backendUrl,
    required FirebaseAccount account,
    required String fromWorkspaceId,
    required String toWorkspaceId,
    Map<String, dynamic>? resolutionMeta,
    bool knownExistingInCloud = false,
    String resolvedRole = 'owner',
    String memberRoleCode = 'admin',
  }) async {
    lastSwitchAuthDenied = false;
    var anyAuthDenied = false;
    FirebaseAuthRest.primeAccountInMemory(account);
    final root = backendUrl.replaceAll(RegExp(r'/+$'), '');
    final wsUrl = '$root/workspaces/${Uri.encodeComponent(toWorkspaceId)}';

    if (resolvedRole != 'member' &&
        backendUrl.isNotEmpty &&
        toWorkspaceId != fromWorkspaceId) {
      final joinDevId = (await ensureDeviceId(repo)).trim();
      final joinFp = (await ensureHardwareFingerprintHash(repo)).trim();
      await CloudJoin.ensureSeatAvailableForDevice(
        repo,
        backendUrl: backendUrl,
        workspaceId: toWorkspaceId,
        joiningDeviceId: joinDevId,
        joiningFingerprint: joinFp,
      );
    }

    // 1) سحب نسخة المساحة السابقة (backup.json) وكذلك فحص اللقطات (joinSnapshot.json / snapshot.json)
    //    مع ضبط مصدر كل نسخة والتحقق من تكامل اللقطات وفصل pulledWatermarkMs بدقة لكل مصدر:
    //    - عند اختيار backup.json يظل pulledWatermarkMs = 0 دائماً (بلا تسرب من لقطة مرفوضة).
    //    - عند اختيار snapshot.json أو joinSnapshot.json يُؤخذ pulledWatermarkMs من اللقطة المختارة وحدها.
    _PulledWorkspaceCandidate? backupCandidate;
    try {
      final backupPulled = await AutoBackupService.pullWorkspaceBackup(repo,
          backendUrl: backendUrl, workspaceId: toWorkspaceId);
      if (backupPulled != null) {
        final bCount = _countPayloadRecords(backupPulled);
        final bFreshness = CloudJoin.parseSyncMs(
          backupPulled['created_at'] ?? backupPulled['updatedAt'],
        );
        backupCandidate = _PulledWorkspaceCandidate(
          sourceName: 'backup.json',
          payload: backupPulled,
          recordCount: bCount,
          watermarkMs: 0,
          freshnessMs: bFreshness,
          isAtomicSnapshot: false,
        );
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('account_workspace.L2754', e, stackTrace: st);
      backupCandidate = null;
    }

    bool isWorkspaceSnapshotName(String sourceName) =>
        sourceName == 'snapshot_gz.json' || sourceName == 'snapshot.json';

    _PulledWorkspaceCandidate? bestSnap;
    for (final snapName in const [
      'joinSnapshot_gz.json',
      'snapshot_gz.json',
      'joinSnapshot.json',
      'snapshot.json',
    ]) {
      try {
        final snapRes = await _authedGet(
          '$wsUrl/$snapName',
          timeout: const Duration(seconds: 20),
        );
        if (snapRes.statusCode == 401 || snapRes.statusCode == 403) {
          anyAuthDenied = true;
        }
        if (snapRes.statusCode == 200 &&
            snapRes.body.trim().isNotEmpty &&
            snapRes.body.trim() != 'null') {
          final snapDecoded = jsonDecode(utf8.decode(snapRes.bodyBytes));
          if (snapDecoded is Map) {
            final snapMap = Map<String, Object?>.from(snapDecoded);
            final payloadEnvelope = snapMap['payload'] is Map
                ? snapMap['payload'] as Map
                : null;
            final extractedData =
                await SnapshotApply.extractSnapshotDataAsync(snapMap);
            final rawDataMap = extractedData ??
                ((snapMap['accounts'] != null ||
                        snapMap['items'] != null ||
                        snapMap['transactions'] != null ||
                        snapMap['settings'] != null)
                    ? snapMap
                    : null);
            if (rawDataMap != null && rawDataMap.isNotEmpty) {
              final dataMap = Map<String, Object?>.from(rawDataMap);
              final expectedChecksum =
                  '${snapMap['checksum'] ?? payloadEnvelope?['checksum'] ?? ''}'
                      .trim();
              final countsRaw =
                  snapMap['counts'] ?? payloadEnvelope?['counts'];
              final expectedCounts = countsRaw is Map
                  ? <String, int>{
                      for (final e in countsRaw.entries)
                        if (e.value is num)
                          '${e.key}': (e.value as num).toInt(),
                    }
                  : null;
              if (expectedChecksum.isNotEmpty ||
                  (expectedCounts != null && expectedCounts.isNotEmpty)) {
                try {
                  SnapshotApply.verifySnapshotIntegrity(
                    dataMap,
                    expectedChecksum: expectedChecksum,
                    expectedCounts: expectedCounts,
                  );
                } catch (e, st) {
                  DiagnosticLogger.instance.recordError('account_workspace.L2808', e, stackTrace: st);
                  // رفض أي لقطة تالفة أو متلاعب ببصمتها وعدم اعتماد بياناتها أو خطها الزمني.
                  continue;
                }
              }

              var wm = CloudJoin.extractSnapshotWatermarkMs(snapMap);
              if (wm == 0 && payloadEnvelope != null) {
                wm = CloudJoin.extractSnapshotWatermarkMs(payloadEnvelope);
              }
              final freshness = wm > 0
                  ? wm
                  : CloudJoin.parseSyncMs(
                      snapMap['createdAt'] ??
                          snapMap['created_at'] ??
                          payloadEnvelope?['created_at'],
                    );
              final candidatePayload = <String, Object?>{
                'format': 'nexora-backup',
                'data': dataMap,
              };
              final cand = _PulledWorkspaceCandidate(
                sourceName: snapName,
                payload: candidatePayload,
                recordCount: _countPayloadRecords(candidatePayload),
                watermarkMs: wm,
                freshnessMs: freshness,
                isAtomicSnapshot: true,
              );

              final candPreferWorkspace =
                  isWorkspaceSnapshotName(cand.sourceName) &&
                      !isWorkspaceSnapshotName(bestSnap?.sourceName ?? '');
              final candPreferGzipSameScope =
                  cand.sourceName == 'snapshot_gz.json' &&
                      bestSnap?.sourceName == 'snapshot.json';

              if (bestSnap == null) {
                bestSnap = cand;
              } else if (cand.recordCount > 0 && bestSnap.recordCount == 0) {
                bestSnap = cand;
              } else if (cand.recordCount == 0 && bestSnap.recordCount > 0) {
                // الاحتفاظ باللقطة غير الفارغة
              } else if (cand.freshnessMs > 0 && bestSnap.freshnessMs > 0) {
                if (cand.freshnessMs > bestSnap.freshnessMs ||
                    (cand.freshnessMs == bestSnap.freshnessMs &&
                        (cand.recordCount > bestSnap.recordCount ||
                            (cand.recordCount == bestSnap.recordCount &&
                                (candPreferWorkspace ||
                                    candPreferGzipSameScope))))) {
                  bestSnap = cand;
                }
              } else if (cand.recordCount > bestSnap.recordCount ||
                  (cand.recordCount == bestSnap.recordCount &&
                      (cand.watermarkMs > bestSnap.watermarkMs ||
                          (cand.watermarkMs == bestSnap.watermarkMs &&
                              (candPreferWorkspace ||
                                  candPreferGzipSameScope))))) {
                bestSnap = cand;
              }
            }
          }
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L2864', e, stackTrace: st);
      }
    }

    _PulledWorkspaceCandidate? chosenCandidate;
    if (backupCandidate == null) {
      chosenCandidate = bestSnap;
    } else if (bestSnap == null) {
      chosenCandidate = backupCandidate;
    } else if (backupCandidate.recordCount == 0 && bestSnap.recordCount > 0) {
      chosenCandidate = bestSnap;
    } else if (bestSnap.recordCount == 0 && backupCandidate.recordCount > 0) {
      chosenCandidate = backupCandidate;
    } else if (bestSnap.recordCount > backupCandidate.recordCount) {
      chosenCandidate = bestSnap;
    } else if (bestSnap.recordCount == backupCandidate.recordCount) {
      chosenCandidate =
          bestSnap.watermarkMs > 0 ? bestSnap : backupCandidate;
    } else {
      // backup.json تحتوي سجلات أكثر: تُختار مع إبقاء pulledWatermarkMs = 0 دائماً
      // منعاً لتسرب حاجز اللقطة الأقدم أو المقارنة بساعة جهاز محلي غير متزامنة.
      chosenCandidate = backupCandidate;
    }

    Map<String, Object?>? pulled = chosenCandidate?.payload;
    var pulledWatermarkMs =
        (chosenCandidate != null && chosenCandidate.isAtomicSnapshot)
            ? chosenCandidate.watermarkMs
            : 0;
    if (chosenCandidate != null &&
        chosenCandidate.isAtomicSnapshot &&
        backupCandidate != null &&
        backupCandidate.payload['data'] is Map &&
        pulled != null &&
        pulled['data'] is Map) {
      // دمج إعدادات backup.json داخل اللقطة المختارة إن افتقدت الإعدادات، مع إبقاء pulledWatermarkMs من اللقطة نفسها.
      final bData = backupCandidate.payload['data'] as Map;
      final sData = Map<String, Object?>.from(pulled['data'] as Map);
      if (sData['settings'] == null && bData['settings'] != null) {
        sData['settings'] = bData['settings'];
      }
      pulled = {
        'format': 'nexora-backup',
        'data': sData,
      };
    }

    // قراءة meta.json و subscription.json للمساحة السابقة (لاسترجاع اسم المنشأة والعنوان والهاتف والعملة).
    Map<String, dynamic>? remoteMeta;
    try {
      final metaRes = await _authedGet(
        '$wsUrl/meta.json',
        timeout: const Duration(seconds: 10),
      );
      if (metaRes.statusCode == 401 || metaRes.statusCode == 403) {
        anyAuthDenied = true;
      }
      if (metaRes.statusCode == 200 &&
          metaRes.body.trim().isNotEmpty &&
          metaRes.body.trim() != 'null') {
        final d = jsonDecode(utf8.decode(metaRes.bodyBytes));
        if (d is Map) remoteMeta = Map<String, dynamic>.from(d);
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('account_workspace.L2926', e, stackTrace: st);
    }

    if (remoteMeta == null) {
      try {
        final subRes = await _authedGet(
          '$wsUrl/subscription.json',
          timeout: const Duration(seconds: 8),
        );
        if (subRes.statusCode == 200 &&
            subRes.body.trim().isNotEmpty &&
            subRes.body.trim() != 'null') {
          final d = jsonDecode(utf8.decode(subRes.bodyBytes));
          if (d is Map) remoteMeta = Map<String, dynamic>.from(d);
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L2940', e, stackTrace: st);
      }
    }
    if (remoteMeta == null && resolutionMeta != null) {
      final hasStoreMeta = (resolutionMeta['storeName'] ??
                  resolutionMeta['store_name'] ??
                  resolutionMeta['businessName'] ??
                  '')
              .toString()
              .trim()
              .isNotEmpty;
      if (hasStoreMeta) {
        remoteMeta = Map<String, dynamic>.from(resolutionMeta);
      }
    }

    bool hasRemoteOperations = false;
    if (pulled == null && remoteMeta == null) {
      try {
        final opsRes = await _authedGet(
          '$wsUrl/operations.json?orderBy=%22%24key%22&limitToLast=1',
          timeout: const Duration(seconds: 8),
        );
        if (opsRes.statusCode == 401 || opsRes.statusCode == 403) {
          anyAuthDenied = true;
        }
        if (opsRes.statusCode == 200) {
          final opsBody = utf8.decode(opsRes.bodyBytes).trim();
          if (opsBody.isNotEmpty && opsBody != 'null' && opsBody != '{}') {
            hasRemoteOperations = true;
          }
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L2971', e, stackTrace: st);
      }
    }

    // إذا لم توجد backup.json أو snapshot.json بعد، ولكن توجد meta.json أو subscription.json
    // أو كانت المنشأة مسجلة في السحابة وعملياتها في /operations، نبني حمولة استعادة أولية
    // ليتم التحول فوراً إلى المساحة الأصلية ويسحب CloudFirebaseTransport.pull كافة العمليات من /operations.
    // حمايةً للبيانات المحلية: لا يُسمح لـ knownExistingInCloud بإنشاء قشرة فارغة إلا عند
    // التبديل إلى قاعدة معزولة فارغة مسبقاً (fromWorkspaceId == toWorkspaceId).
    final allowKnownShell =
        knownExistingInCloud && fromWorkspaceId == toWorkspaceId;
    if (pulled == null &&
        (remoteMeta != null || hasRemoteOperations || allowKnownShell)) {
      final settingsRows = <Map<String, Object?>>[];
      void addSetting(String k, Object? v) {
        final s = '${v ?? ''}'.trim();
        if (s.isNotEmpty) settingsRows.add({'key': k, 'value': s});
      }

      if (remoteMeta != null) {
        addSetting(
            'businessName',
            remoteMeta['storeName'] ??
                remoteMeta['store_name'] ??
                remoteMeta['businessName']);
        addSetting('businessActivity', remoteMeta['businessActivity']);
        addSetting('address', remoteMeta['address']);
        addSetting('phone', remoteMeta['phone'] ?? remoteMeta['whatsapp']);
        addSetting('whatsapp', remoteMeta['phone'] ?? remoteMeta['whatsapp']);
        addSetting('defaultCurrency', remoteMeta['defaultCurrency'] ?? 'YER');
        addSetting(
            'account.email', remoteMeta['owner_email'] ?? account.email.trim());
        addSetting(
            'account.name',
            remoteMeta['owner_name'] ??
                remoteMeta['clientName'] ??
                remoteMeta['client_name'] ??
                account.displayName);
      } else {
        addSetting('account.email', account.email.trim());
        addSetting('account.name', account.displayName);
      }
      if (settingsRows.isNotEmpty || allowKnownShell) {
        pulled = {
          'format': 'nexora-backup',
          'data': {
            'settings': settingsRows,
          },
        };
      }
    }

    // فحص ما إذا كانت قاعدة البيانات المحلية للمنشأة المستهدفة موجودة مسبقاً على الجهاز وتحتوي على بياناتها
    bool hasExistingLocalTargetDb = false;
    int existingLocalRecordsCount = 0;
    if (!repo.hasCustomDatabaseProvider &&
        toWorkspaceId.isNotEmpty &&
        toWorkspaceId != 'default') {
      try {
        final diskList =
            await AppDatabase.instance.scanWorkspaceDatabasesOnDisk();
        for (final item in diskList) {
          if ((item['workspaceId'] ?? '').trim() == toWorkspaceId) {
            final stName = (item['storeName'] ?? '').trim();
            final accCount = int.tryParse(item['accountsCount'] ?? '0') ?? 0;
            if (accCount > 0 ||
                (stName.isNotEmpty &&
                    stName != 'متجري' &&
                    stName != 'منشأتي')) {
              hasExistingLocalTargetDb = true;
              existingLocalRecordsCount = accCount;
            }
            break;
          }
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L3045', e, stackTrace: st);
      }
    }

    if (pulled == null && !hasExistingLocalTargetDb) {
      lastSwitchAuthDenied = anyAuthDenied;
      return AccountLinkOutcome.switchUnavailable;
    }

    // 2) نسخة احتياطية صامتة — نُبقي البيانات في الذاكرة أيضاً:
    Map<String, Object?>? backupData;
    try {
      final data = await repo.exportAll(withImages: false, localOnly: true);
      backupData = data;
      await FactoryReset.silentBackup(data,
          fileName: FactoryReset.kBackupBeforeSwitch);
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('account_workspace.L3060', e, stackTrace: st);
    }

    var swapped = false;
    try {
      // 3) فتح قاعدة البيانات الخاصة بالمساحة المستهدفة.
      if (!repo.hasCustomDatabaseProvider) {
        await AppDatabase.instance.openForWorkspace(toWorkspaceId);
      }
      final db = await repo.database;
      var priorTargetMode = '';
      var priorSelfRevoked = false;
      try {
        final metaRows = await db.query(
          'sync_meta',
          columns: ['key', 'value'],
          where: "key IN ('workspaceMode', 'selfRevoked')",
        );
        for (final r in metaRows) {
          final k = '${r['key'] ?? ''}'.trim();
          final v = '${r['value'] ?? ''}'.trim().toLowerCase();
          if (k == 'workspaceMode') priorTargetMode = v;
          if (k == 'selfRevoked' && v == '1') priorSelfRevoked = true;
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L3083', e, stackTrace: st);
      }
      final isPriorMemberOrRevokedDb =
          priorTargetMode == 'member' || priorSelfRevoked;
      final effectiveHasExistingLocal =
          hasExistingLocalTargetDb && !isPriorMemberOrRevokedDb;

      final pulledRecordsCount = _countPayloadRecords(pulled);
      final shouldImportPulled = pulled != null &&
          (repo.hasCustomDatabaseProvider ||
              !effectiveHasExistingLocal ||
              pulledRecordsCount >= existingLocalRecordsCount);

      if (shouldImportPulled) {
        final preserveOps =
            pulledWatermarkMs > 0 && !isPriorMemberOrRevokedDb;
        await FactoryReset.wipeAccountingTables(
          db,
          preserveOperations: preserveOps,
        );
        if (preserveOps && pulledWatermarkMs > 0) {
          try {
            await db.delete(
              'operations',
              where: 'workspace_id = ? AND server_time > ?',
              whereArgs: [toWorkspaceId, pulledWatermarkMs],
            );
          } catch (e, st) {
            DiagnosticLogger.instance.recordError('account_workspace.L3109', e, stackTrace: st);
          }
        }
        // فصل تام عن أي قاعدة محلية سابقة للعضو: مسح الحواجز والمؤشرات وقيود العضو القديمة
        // قبل الاستيراد لمنع BackupImportException أو وراثة حاجز مزامنة قديم متضخم.
        try {
          await db.delete(
            'sync_meta',
            where: 'key IN (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
            whereArgs: [
              'atomic_sync_barrier:$toWorkspaceId',
              'atomic_sync_barrier',
              'snapshotThroughTs:$toWorkspaceId',
              'snapshotThroughTs',
              'last_synced_cursor:$toWorkspaceId',
              'last_synced_cursor_key:$toWorkspaceId',
              'last_synced_cursor',
              'lastCloudTs:$toWorkspaceId',
              'healedCompactedTs:$toWorkspaceId',
              'selfRevoked',
              'demotedToAgentBy',
            ],
          );
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('account_workspace.L3131', e, stackTrace: st);
        }
        try {
          await db.delete(
            'sync_quarantine',
            where: 'workspace_id = ?',
            whereArgs: [toWorkspaceId],
          );
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('account_workspace.L3138', e, stackTrace: st);
        }
        try {
          await db.insert(
            'sync_meta',
            {'key': 'workspaceMode', 'value': 'standalone'},
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
          await db.delete('user_permissions');
          await db.delete('users');
          // تأمين صف الجهاز المحلي مؤقتاً أثناء الاستيراد لمنع رفض importAll بسبب بقايا is_owner=0 أو الطرد في جلسة سابقة.
          final ourDevId = repo.requireDeviceId;
          if (ourDevId.isNotEmpty) {
            await db.update(
              'devices',
              {
                'is_owner': 1,
                'is_paired': 1,
                'revoked_at': '',
                'expelled_at': '',
              },
              where: 'id = ?',
              whereArgs: [ourDevId],
            );
          }
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('account_workspace.L3162', e, stackTrace: st);
        }
      }

      // 4) ترحيل المساحة ثم استيراد بياناتها (مع السماح باختلاف بصمة الجهاز بعد إعادة التثبيت).
      if (fromWorkspaceId != toWorkspaceId) {
        await WorkspaceRecovery.swapWorkspaceId(db,
            from: fromWorkspaceId, to: toWorkspaceId);
        swapped = true;
        await repo.setSetting('sync.workspaceId', toWorkspaceId);
        repo.debugSetWorkspaceId(toWorkspaceId);
      }
      if (shouldImportPulled) {
        await repo.importAll(pulled, allowCrossFingerprint: true);
      }

      // استرجاع إعدادات المنشأة من meta.json / subscription.json إن وُجدت ولم تكن في النسخة
      if (remoteMeta != null) {
        final curSt = await repo.settings();
        Future<void> restoreIfMissing(
            String settingKey, List<String> metaKeys) async {
          final currentVal = (curSt[settingKey] ?? '').trim();
          if (currentVal.isNotEmpty &&
              currentVal != 'متجري' &&
              currentVal != 'منشأتي') {
            return;
          }
          for (final mk in metaKeys) {
            final mv = '${remoteMeta![mk] ?? ''}'.trim();
            if (mv.isNotEmpty) {
              await repo.setSetting(settingKey, mv);
              break;
            }
          }
        }

        await restoreIfMissing(
            'businessName', ['storeName', 'store_name', 'businessName']);
        await restoreIfMissing('businessActivity', ['businessActivity']);
        await restoreIfMissing('address', ['address']);
        await restoreIfMissing('phone', ['phone', 'whatsapp']);
        await restoreIfMissing('whatsapp', ['whatsapp', 'phone']);
        await restoreIfMissing('defaultCurrency', ['defaultCurrency']);
        await restoreIfMissing(
            'profile.owner_name', ['owner_name', 'clientName', 'client_name']);
        await restoreIfMissing(
            'account.name', ['owner_name', 'clientName', 'client_name']);
        await restoreIfMissing(
            'org.icon.b64', ['org_icon_b64', 'orgIconB64']);
        final remotePwHash = _firstNonEmpty([
          remoteMeta['password_hash'],
          remoteMeta['passwordHash'],
        ]);
        if (remotePwHash.isNotEmpty) {
          await repo.setSetting('password_hash', remotePwHash);
          await repo.setSetting('account.passwordHash', remotePwHash);
        }
      }
      await repo.ensureOrgLogoFileMaterialized();

      // قراءة الوضع السابق قبل تبديله لمنع وراثة حاجز المزامنة عند ترقية عضو إلى مالك.
      var prevWsModeBeforeSwitch = '';
      try {
        final mRows = await db.query(
          'sync_meta',
          columns: ['value'],
          where: 'key = ?',
          whereArgs: ['workspaceMode'],
          limit: 1,
        );
        if (mRows.isNotEmpty) {
          prevWsModeBeforeSwitch = '${mRows.first['value'] ?? ''}'.trim();
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.prevWsMode', e, stackTrace: st);
      }
      final targetWsModePreCheck = resolvedRole == 'member' ? 'member' : 'host';
      final isMemberUpgradingToOwner =
          prevWsModeBeforeSwitch == 'member' && targetWsModePreCheck == 'host';
      final nowWallMs = DateTime.now().millisecondsSinceEpoch;
      // تثبيت حاجز المزامنة الذري حصرياً من المصدر السحابي المستورد (دون وراثة من قاعدة سابقة للعضو)؛
      // وعند ترقية عضو سابق إلى مالك أو عند تضخم الحاجز لمستقبل غير واقعي يُصفَّر لمنع حجب عمليات جديدة.
      final int effectiveBarrierMs;
      if (shouldImportPulled) {
        effectiveBarrierMs =
            pulledWatermarkMs > nowWallMs + 86400000 ? 0 : pulledWatermarkMs;
      } else if (isMemberUpgradingToOwner) {
        effectiveBarrierMs = 0;
        try {
          await db.delete(
            'sync_meta',
            where: 'key IN (?, ?, ?, ?)',
            whereArgs: [
              'atomic_sync_barrier:$toWorkspaceId',
              'atomic_sync_barrier',
              'snapshotThroughTs:$toWorkspaceId',
              'snapshotThroughTs',
            ],
          );
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('account_workspace.clearMemberBarrier', e, stackTrace: st);
        }
      } else {
        var existingBarrierMs = 0;
        try {
          final bRows = await db.query(
            'sync_meta',
            columns: ['value'],
            where: 'key = ?',
            whereArgs: ['atomic_sync_barrier:$toWorkspaceId'],
            limit: 1,
          );
          if (bRows.isNotEmpty) {
            existingBarrierMs = CloudJoin.parseSyncMs(bRows.first['value']);
          }
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('account_workspace.L3239', e, stackTrace: st);
        }
        effectiveBarrierMs =
            existingBarrierMs > nowWallMs + 86400000 ? 0 : existingBarrierMs;
      }

      if (effectiveBarrierMs > 0) {
        try {
          await db.insert(
            'sync_meta',
            {
              'key': 'atomic_sync_barrier:$toWorkspaceId',
              'value': '$effectiveBarrierMs',
            },
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
          await db.insert(
            'sync_meta',
            {
              'key': 'snapshotThroughTs:$toWorkspaceId',
              'value': '$effectiveBarrierMs',
            },
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
          await db.insert(
            'sync_meta',
            {
              'key': 'last_synced_cursor:$toWorkspaceId',
              'value': '$effectiveBarrierMs',
            },
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
          await db.insert(
            'sync_meta',
            {
              'key': 'lastCloudTs:$toWorkspaceId',
              'value': '$effectiveBarrierMs',
            },
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
          if (shouldImportPulled) {
            await db.insert(
              'sync_meta',
              {
                'key': 'healedCompactedTs:$toWorkspaceId',
                'value': '$effectiveBarrierMs',
              },
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
          }
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('account_workspace.L3287', e, stackTrace: st);
        }
      } else if (shouldImportPulled) {
        // مساحة سحابية بدون لقطة ذات خط أساس (مثل backup.json): تصفير الحواجز والمؤشرات لسحب العمليات من البداية
        try {
          await db.delete(
            'sync_meta',
            where: 'key IN (?, ?, ?, ?, ?, ?, ?, ?, ?)',
            whereArgs: [
              'atomic_sync_barrier:$toWorkspaceId',
              'atomic_sync_barrier',
              'snapshotThroughTs:$toWorkspaceId',
              'snapshotThroughTs',
              'last_synced_cursor:$toWorkspaceId',
              'last_synced_cursor_key:$toWorkspaceId',
              'last_synced_cursor',
              'lastCloudTs:$toWorkspaceId',
              'healedCompactedTs:$toWorkspaceId',
            ],
          );
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('account_workspace.L3306', e, stackTrace: st);
        }
      }

      // تثبيت وضع العضوية/الملكية قبل السحب حتى تعمل قواعد الحماية والمسؤوليات بدقة أثناء Pull/Roster.
      final targetWsMode = resolvedRole == 'member' ? 'member' : 'host';
      try {
        await db.insert(
          'sync_meta',
          {'key': 'workspaceMode', 'value': targetWsMode},
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
        final ourDevId = repo.requireDeviceId;
        if (resolvedRole == 'member' && ourDevId.isNotEmpty) {
          await db.update(
            'devices',
            {'is_owner': 0},
            where: 'id = ?',
            whereArgs: [ourDevId],
          );
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L3326', e, stackTrace: st);
      }
      // 5) تهيئة وتوثيق الهوية السحابية وتثبيت /members/{uid} بدور owner أولاً
      // قبل أي استدعاء لـ pull() أو syncRoster() أو restoreManagerOwnership()
      // لمنع رفض 401/403 عند ترقية جهاز كان مسجلاً كعضو سابقاً.
      await FirebaseAuthRest.resetAnonymousSession(repo);
      await FirebaseAuthRest.ensureScopedAnonymous(repo, toWorkspaceId);
      await FirebaseAuthRest.initSilentAuth(repo);
      FirebaseAuthRest.primeAccountInMemory(account);
      await FirebaseAuthRest.saveSession(repo, account);
      if (account.email.trim().isNotEmpty) {
        final cleanAcctEmail = account.email.trim().toLowerCase();
        await repo.setSetting('account.email', cleanAcctEmail);
        await repo.setSetting('email', cleanAcctEmail);
      }
      if (account.displayName.trim().isNotEmpty) {
        final curName = ((await repo.settings())['account.name'] ?? '').trim();
        if (curName.isEmpty) {
          await repo.setSetting('account.name', account.displayName.trim());
        }
      }
      await repo.setSetting('account.type', 'enterprise');
      await repo.setSetting('onboardingCompleted', '1');
      await repo.setSetting('has_completed_onboarding', '1');
      await repo.setSetting('cloudWorkspaceProvisioned', '1');
      try {
        await db.insert(
          'sync_meta',
          {'key': 'workspaceMode', 'value': targetWsMode},
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L3365', e, stackTrace: st);
      }
      if (resolvedRole == 'member') {
        await repo.ensureSelfPermissionRow(
          roleCode: memberRoleCode.isEmpty ? 'cashier' : memberRoleCode,
        );
      } else {
        await CloudJoin.ensureOwnerMembership(
          repo,
          backendUrl: backendUrl,
          workspaceId: toWorkspaceId,
          allowUpgradeFromMember: true,
        );
        await repo.checkAndAutoPromoteManager();
        await repo.ensureSelfPermissionRow(roleCode: 'admin');
        await repo.restoreManagerOwnership(syncToCloud: false);
      }

      // مزامنة قائمة الأجهزة والأعضاء أولاً لملء coOwnerDeviceIds قبل سحب العمليات السيادية.
      try {
        await CloudJoin.syncRoster(
          repo,
          db,
          backendUrl: backendUrl,
          workspaceId: toWorkspaceId,
        ).timeout(const Duration(seconds: 8));
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L3356', e, stackTrace: st);
        SyncDiagnostics.instance.recordPushError(
          e,
          context: 'account_workspace.syncRoster',
        );
      }

      // سحب العمليات اللاحقة لخط الأساس (أو الكل إذا استُوردت نسخة بلا حاجز)
      try {
        final switchTransport = CloudFirebaseTransport(
          repo: repo,
          dbProvider: () => repo.database,
          backendUrl: backendUrl,
          workspaceId: toWorkspaceId,
          idTokenProvider: () => FirebaseAuthRest.cloudIdToken(),
        );
        final pulledCount = await switchTransport
            .pull(
              forceFullSync: shouldImportPulled && effectiveBarrierMs == 0,
              resetCursor: shouldImportPulled && effectiveBarrierMs == 0,
            )
            .timeout(const Duration(seconds: 25));
        if (switchTransport.lastPullSovereignQuarantined > 0) {
          SyncDiagnostics.instance.pullFinished(
            ok: false,
            applied: pulledCount,
            error: switchTransport.lastPullQuarantineDetails.isNotEmpty
                ? 'تم حجر ${switchTransport.lastPullSovereignQuarantined} عملية سيادية: ${switchTransport.lastPullQuarantineDetails}'
                : 'تم حجر ${switchTransport.lastPullSovereignQuarantined} عملية سيادية',
            context: 'account_workspace.pull → sovereign_quarantine',
          );
        } else if (switchTransport.lastPullMissingParentQuarantined > 0) {
          SyncDiagnostics.instance.pullFinished(
            ok: false,
            applied: pulledCount,
            error: switchTransport.lastPullMissingParentDetails.isNotEmpty
                ? 'تعليق ${switchTransport.lastPullMissingParentQuarantined} عمليات بانتظار المرجع: ${switchTransport.lastPullMissingParentDetails}'
                : 'تعليق ${switchTransport.lastPullMissingParentQuarantined} عمليات بانتظار وصول السجل الأب',
            context: 'account_workspace.pull → missing_parent_quarantine',
          );
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L3346', e, stackTrace: st);
        SyncDiagnostics.instance.pullFinished(
          ok: false,
          error: e,
          context: 'account_workspace.pull',
        );
      }

      if (resolvedRole != 'member') {
        await repo.restoreManagerOwnership();
      }
      // تنظيف أي مساحات محلية يتيمة حتى تبقى مساحة واحدة فقط في الجهاز
      try {
        await repo.purgeNonEmailWorkspaces();
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L3397', e, stackTrace: st);
      }
      return AccountLinkOutcome.switched;
    } catch (e) {
      debugPrint('AccountWorkspace: فشل التبديل بعد التفريغ: $e');
      return await _undoFailedSwitch(
        repo,
        backupData: backupData,
        fromWorkspaceId: fromWorkspaceId,
        toWorkspaceId: toWorkspaceId,
        swapped: swapped,
      );
    }
  }

  /// (دفعة 65) تراجع عن تبديل فاشل **بعد** التفريغ: يعكس ترحيل المساحة
  /// (إن حصل) ثم يستعيد بيانات المساحة الأصلية من النسخة المحتفظ بها.
  static Future<AccountLinkOutcome> _undoFailedSwitch(
    Repo repo, {
    required Map<String, Object?>? backupData,
    required String fromWorkspaceId,
    required String toWorkspaceId,
    required bool swapped,
  }) async {
    if (swapped) {
      try {
        final db = await repo.database;
        await WorkspaceRecovery.swapWorkspaceId(db,
            from: toWorkspaceId, to: fromWorkspaceId);
        await repo.setSetting('sync.workspaceId', fromWorkspaceId);
        repo.debugSetWorkspaceId(fromWorkspaceId);
      } catch (e) {
        debugPrint('AccountWorkspace: تعذّر عكس ترحيل المساحة: $e');
      }
    }
    if (backupData == null) return AccountLinkOutcome.switchDataLost;
    // (تدقيق 2026-11-04) إعادة فتح ملف قاعدة بيانات المنشأة الأصلية قبل
    // الاستعادة: مسار التبديل فتح ملف المنشأة الجديدة وبقي فعّالاً، فكانت
    // استعادة النسخة تكتب بيانات المنشأة القديمة داخل ملف المنشأة الجديدة.
    try {
      if (!repo.hasCustomDatabaseProvider) {
        await AppDatabase.instance.openForWorkspace(fromWorkspaceId);
      }
      await repo.setSetting('sync.workspaceId', fromWorkspaceId);
      repo.debugSetWorkspaceId(fromWorkspaceId);
    } catch (e) {
      debugPrint('AccountWorkspace: تعذّر إعادة فتح قاعدة المنشأة الأصلية: $e');
    }
    try {
      await repo.importAll(backupData, allowCrossFingerprint: true);
      final origMode = '${backupData['workspace_mode'] ?? ''}'.trim();
      if (origMode.isNotEmpty) {
        try {
          final db = await repo.database;
          await db.insert(
            'sync_meta',
            {'key': 'workspaceMode', 'value': origMode},
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('account_workspace.L3455', e, stackTrace: st);
        }
      }
      return AccountLinkOutcome.switchRestored;
    } catch (e) {
      debugPrint('AccountWorkspace: تعذّر استرجاع النسخة: $e');
      return AccountLinkOutcome.switchDataLost;
    }
  }

  /// هل استوفى التسجيل كافة الحقول الإلزامية للمنشأة أو الحساب الفردي؟
  /// (الاسم التجاري، رقم الهاتف، البريد الإلكتروني، النشاط، العملة).
  /// في حال عدم الاكتمال، تُحفظ مسودة محلية فقط دون إرسال أي طلب لفايربيس.
  static Future<bool> isMandatoryRegistrationComplete(
    Repo repo, {
    String? emailOverride,
  }) async {
    if (debugForceLegacyWorkspaceId) return true;
    try {
      final mode = await repo.workspaceMode();
      if (mode == 'member') return true;
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('account_workspace.L3475', e, stackTrace: st);
    }
    try {
      final st = await repo.settings();
      if ((st['onboardingCompleted'] ?? '') != '0') {
        if (Platform.environment.containsKey('FLUTTER_TEST')) {
          return true;
        }
        final db = await repo.database;
        final dbPath = db.path;
        if (dbPath.isEmpty ||
            dbPath == ':memory:' ||
            dbPath.contains('in_memory')) {
          return true;
        }
      }
      final storeName = (st['businessName'] ?? '').trim();
      final phone = (st['phone'] ?? st['whatsapp'] ?? '')
          .replaceAll(RegExp(r'[^0-9]'), '');
      final email =
          (emailOverride ?? st['account.email'] ?? st['email'] ?? '').trim();
      final activity = (st['businessActivity'] ?? '').trim();
      final currency =
          (st['defaultCurrency'] ?? st['currency'] ?? '').trim();

      return storeName.isNotEmpty &&
          storeName != 'متجري' &&
          storeName != 'منشأتي' &&
          phone.length >= 6 &&
          email.isNotEmpty &&
          email.contains('@') &&
          activity.isNotEmpty &&
          currency.isNotEmpty;
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('account_workspace.L3507', e, stackTrace: st);
      return false;
    }
  }

  /// ربط هوية الجهاز داخل المنشأة بالبريد الإلكتروني للعضو المسجل (Email) مع رقم الجوال:
  /// عند تسجيل الدخول أو إعادة فتح التطبيق، يفحص قائمة أجهزة المنشأة (`roster` و `devices`):
  /// إذا كان هناك جهاز مسجل بنفس البريد الإلكتروني للمستخدم، يُعاد استخدام نفس الـ `deviceId`
  /// المسجل مسبقاً ولا يُنشأ جهاز جديد في الروستر، بل يتم فقط تحديث حقل `last_seen`.
  static Future<String> syncMemberDeviceInWorkspace(
    Repo repo, {
    required String backendUrl,
    required String workspaceId,
    required String email,
    required String phone,
    required String displayName,
    bool isOwner = true,
  }) async {
    var devId = await ensureDeviceId(repo);
    final fpHash = await ensureHardwareFingerprintHash(repo);
    final cleanEmail = email.trim().toLowerCase();
    final cleanPhone = normalizePhone(phone);
    final root = backendUrl.replaceAll(RegExp(r'/+$'), '');
    final encWs = Uri.encodeComponent(workspaceId);

    var cleanUid = (await FirebaseAuthRest.savedUid(repo)).trim();
    if (cleanUid.isEmpty || cleanUid.startsWith('email:')) {
      cleanUid = FirebaseAuthRest.currentUid.trim();
    }
    final validUid =
        cleanUid.isNotEmpty && !cleanUid.startsWith('email:') ? cleanUid : '';

    String? matchedDeviceId;
    Map<String, dynamic>? matchedRosterEntry;
    final duplicateIds = <String>{};

    Future<void> scanCloudNode(String nodeName) async {
      try {
        final res = await _authedGet(
          '$root/workspaces/$encWs/$nodeName.json',
          timeout: const Duration(seconds: 10),
        );
        if (res.statusCode < 200 || res.statusCode >= 300) return;
        final body = utf8.decode(res.bodyBytes).trim();
        if (body.isEmpty || body == 'null') return;
        final map = jsonDecode(body);
        if (map is! Map) return;
        for (final entry in map.entries) {
          final v = entry.value;
          if (v is! Map) continue;
          final candId =
              '${v['device_id'] ?? v['deviceId'] ?? v['id'] ?? entry.key}'
                  .trim();
          if (candId.isEmpty) continue;
          final candEmail =
              '${v['email'] ?? v['user_email'] ?? v['owner_email'] ?? ''}'
                  .trim()
                  .toLowerCase();
          final candPhone =
              normalizePhone('${v['phone'] ?? v['phone_number'] ?? ''}');
          final candFp =
              '${v['fingerprint'] ?? v['hw_fingerprint'] ?? v['device_fingerprint'] ?? ''}'
                  .trim()
                  .toLowerCase();

          final candProduct =
              '${v['app_product'] ?? ''}'.trim().toLowerCase();
          final sameAppProduct = candProduct == 'almohaseb_plus';
          final sameEmail = cleanEmail.isNotEmpty &&
              candEmail.isNotEmpty &&
              candEmail == cleanEmail;
          final sameEmailAndPhone = sameAppProduct &&
              sameEmail &&
              (cleanPhone.isEmpty ||
                  candPhone.isEmpty ||
                  candPhone == cleanPhone);
          final sameFp = sameAppProduct &&
              fpHash.isNotEmpty &&
              candFp.isNotEmpty &&
              candFp == fpHash.toLowerCase();
          final sameId = candId.toUpperCase() == devId.toUpperCase();
          final bothHaveFp = fpHash.isNotEmpty && candFp.isNotEmpty;
          final differentHardware = bothHaveFp && !sameFp;

          // لا تُدمج أجهزة عتاد مادية مختلفة ولا تطبيقات مستقلة (مثل v2 والبلس): لكل تطبيق وجهاز معرّفه وبادئته ومقعده المستقل.
          final matchesThisPhysicalDevice = sameId ||
              sameFp ||
              (!differentHardware && sameEmailAndPhone);

          if (matchesThisPhysicalDevice) {
            if (matchedDeviceId == null) {
              matchedDeviceId = candId;
              if (nodeName == 'roster' || matchedRosterEntry == null) {
                matchedRosterEntry = Map<String, dynamic>.from(v);
              }
            } else if (candId.toUpperCase() != matchedDeviceId!.toUpperCase() &&
                sameFp &&
                sameAppProduct) {
              duplicateIds.add(candId);
            }
          }
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L3609', e, stackTrace: st);
      }
    }

    await scanCloudNode('roster');
    await scanCloudNode('devices');

    if (matchedDeviceId != null && matchedDeviceId!.isNotEmpty) {
      if (matchedDeviceId != devId) {
        if (fpHash.isEmpty ||
            '${matchedRosterEntry?['fingerprint'] ?? matchedRosterEntry?['hw_fingerprint'] ?? ''}'
                .trim()
                .isNotEmpty) {
          duplicateIds.add(devId);
        }
        devId = await adoptCanonicalDeviceId(
          repo,
          matchedDeviceId!,
          fingerprint: fpHash,
        );
      }

      // تنظيف أي سجلات أجهزة مكررة سابقة لنفس العتاد المادي فقط
      for (final dupId in duplicateIds) {
        if (dupId.toUpperCase() != devId.toUpperCase()) {
          try {
            final encDup = Uri.encodeComponent(dupId);
            await _authedDelete(
              '$root/workspaces/$encWs/roster/$encDup.json',
              timeout: const Duration(seconds: 8),
            );
            await _authedDelete(
              '$root/workspaces/$encWs/devices/$encDup.json',
              timeout: const Duration(seconds: 8),
            );
          } catch (e, st) {
            DiagnosticLogger.instance.recordError('account_workspace.L3643', e, stackTrace: st);
          }
        }
      }

      // تحديث بيانات نفس الـ deviceId المسجل مسبقاً دون إنشاء جهاز جديد أو مسّ الأجهزة الأخرى لنفس المالك
      final encDev = Uri.encodeComponent(devId);
      final nameToUse = displayName.trim().isNotEmpty
          ? displayName.trim()
          : '${matchedRosterEntry?['name'] ?? matchedRosterEntry?['device_name'] ?? devId}';
      final nowUtc = DateTime.now().toUtc().toIso8601String();
      try {
        final rosterPatchRes = await _authedPatch(
          '$root/workspaces/$encWs/roster/$encDev.json',
          body: jsonEncode({
            'id': devId,
            'device_id': devId,
            'deviceId': devId,
            'name': nameToUse,
            if (cleanEmail.isNotEmpty) 'email': cleanEmail,
            if (isOwner && cleanEmail.isNotEmpty) 'owner_email': cleanEmail,
            if (isOwner && validUid.isNotEmpty) 'owner_uid': validUid,
            if (phone.trim().isNotEmpty) 'phone': phone.trim(),
            if (fpHash.isNotEmpty) 'fingerprint': fpHash,
            if (fpHash.isNotEmpty) 'hw_fingerprint': fpHash,
            if (isOwner) 'is_owner': 1,
            if (isOwner) 'role': 'owner',
            if (isOwner) 'user_role': 'admin',
            'is_paired': 1,
            'app_product': 'almohaseb_plus',
            'app_version': '$kAppVersion+$kAppBuild',
            'installed_version': '$kAppVersion+$kAppBuild',
            'platform': Platform.operatingSystem,
            'updated_at': nowUtc,
            'last_seen': {'.sv': 'timestamp'},
            'last_seen_at': {'.sv': 'timestamp'},
          }),
          timeout: const Duration(seconds: 10),
        );
        final devPatchRes = await _authedPatch(
          '$root/workspaces/$encWs/devices/$encDev.json',
          body: jsonEncode({
            'deviceId': devId,
            'device_id': devId,
            'name': nameToUse,
            'deviceName': nameToUse,
            'device_name': nameToUse,
            if (cleanEmail.isNotEmpty) 'email': cleanEmail,
            if (isOwner && cleanEmail.isNotEmpty) 'owner_email': cleanEmail,
            if (isOwner && validUid.isNotEmpty) 'owner_uid': validUid,
            if (phone.trim().isNotEmpty) 'phone': phone.trim(),
            if (fpHash.isNotEmpty) 'fingerprint': fpHash,
            if (fpHash.isNotEmpty) 'hw_fingerprint': fpHash,
            if (isOwner) 'is_owner': 1,
            'app_product': 'almohaseb_plus',
            'app_version': '$kAppVersion+$kAppBuild',
            'installed_version': '$kAppVersion+$kAppBuild',
            'platform': Platform.operatingSystem,
            'updated_at': nowUtc,
            'last_seen': {'.sv': 'timestamp'},
            'lastSeenAt': {'.sv': 'timestamp'},
            'last_seen_at': {'.sv': 'timestamp'},
          }),
          timeout: const Duration(seconds: 10),
        );
        http.Response? memberPatchRes;
        if (validUid.isNotEmpty) {
          memberPatchRes = await _authedPatch(
            '$root/workspaces/$encWs/members/${Uri.encodeComponent(validUid)}.json',
            body: jsonEncode({
              'name': nameToUse,
              'device_id': devId,
              'updated_at': nowUtc,
            }),
            timeout: const Duration(seconds: 8),
          );
        }
        for (final entry in <(String, http.Response?)>[
          ('roster', rosterPatchRes),
          ('devices', devPatchRes),
          ('members', memberPatchRes),
        ]) {
          final r = entry.$2;
          if (r != null && (r.statusCode == 401 || r.statusCode == 403 || r.statusCode >= 400)) {
            final err = Exception('cloud-http-${r.statusCode}: ${entry.$1} rejected');
            DiagnosticLogger.instance.recordError('account_workspace.syncMemberDevice.patch.${entry.$1}', err);
            SyncDiagnostics.instance.recordPushError(
              err,
              context: 'account_workspace.syncMemberDevice.patch:${entry.$1}',
            );
          }
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L3718', e, stackTrace: st);
        SyncDiagnostics.instance.recordPushError(
          e,
          context: 'account_workspace.syncMemberDevice.patch',
        );
      }
      if (isOwner) {
        try {
          await CloudJoin.reserveDevicePrefixInCloud(
            repo,
            backendUrl: backendUrl,
            workspaceId: workspaceId,
            deviceId: devId,
          );
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('account_workspace.L3727', e, stackTrace: st);
        }
      }
      return devId;
    }

    // تسجيل الجهاز لأول مرة مع ربطه بالبريد الإلكتروني ورقم الجوال وبادئة ترقيم مستقلة
    final encDev = Uri.encodeComponent(devId);
    final nameToUse =
        displayName.trim().isNotEmpty ? displayName.trim() : devId;
    final nowUtcNew = DateTime.now().toUtc().toIso8601String();
    try {
      final rosterPutRes = await _authedPut(
        '$root/workspaces/$encWs/roster/$encDev.json',
        body: jsonEncode({
          'id': devId,
          'device_id': devId,
          'deviceId': devId,
          'name': nameToUse,
          if (cleanEmail.isNotEmpty) 'email': cleanEmail,
          if (isOwner && cleanEmail.isNotEmpty) 'owner_email': cleanEmail,
          if (isOwner && validUid.isNotEmpty) 'owner_uid': validUid,
          if (phone.trim().isNotEmpty) 'phone': phone.trim(),
          if (fpHash.isNotEmpty) 'fingerprint': fpHash,
          if (fpHash.isNotEmpty) 'hw_fingerprint': fpHash,
          'role': isOwner ? 'owner' : 'member',
          if (isOwner) 'user_role': 'admin',
          'is_owner': isOwner ? 1 : 0,
          'is_paired': 1,
          'revoked_at': '',
          'expelled_at': '',
          'app_product': 'almohaseb_plus',
          'updated_at': nowUtcNew,
          'joined_at': {'.sv': 'timestamp'},
          'last_seen': {'.sv': 'timestamp'},
          'last_seen_at': {'.sv': 'timestamp'},
        }),
        timeout: const Duration(seconds: 10),
      );
      final devPutRes = await _authedPut(
        '$root/workspaces/$encWs/devices/$encDev.json',
        body: jsonEncode({
          'deviceId': devId,
          'device_id': devId,
          'name': nameToUse,
          'deviceName': nameToUse,
          'device_name': nameToUse,
          if (cleanEmail.isNotEmpty) 'email': cleanEmail,
          if (isOwner && cleanEmail.isNotEmpty) 'owner_email': cleanEmail,
          if (isOwner && validUid.isNotEmpty) 'owner_uid': validUid,
          if (phone.trim().isNotEmpty) 'phone': phone.trim(),
          if (fpHash.isNotEmpty) 'fingerprint': fpHash,
          if (fpHash.isNotEmpty) 'hw_fingerprint': fpHash,
          'is_owner': isOwner ? 1 : 0,
          'app_product': 'almohaseb_plus',
          'updated_at': nowUtcNew,
          'linkedAt': {'.sv': 'timestamp'},
          'linked_at': {'.sv': 'timestamp'},
          'last_seen': {'.sv': 'timestamp'},
          'lastSeenAt': {'.sv': 'timestamp'},
          'last_seen_at': {'.sv': 'timestamp'},
        }),
        timeout: const Duration(seconds: 10),
      );
      http.Response? memberPutPatchRes;
      if (validUid.isNotEmpty) {
        memberPutPatchRes = await _authedPatch(
          '$root/workspaces/$encWs/members/${Uri.encodeComponent(validUid)}.json',
          body: jsonEncode({
            'name': nameToUse,
            'device_id': devId,
            'updated_at': nowUtcNew,
          }),
          timeout: const Duration(seconds: 8),
        );
      }
      for (final entry in <(String, http.Response?)>[
        ('roster', rosterPutRes),
        ('devices', devPutRes),
        ('members', memberPutPatchRes),
      ]) {
        final r = entry.$2;
        if (r != null && (r.statusCode == 401 || r.statusCode == 403 || r.statusCode >= 400)) {
          final err = Exception('cloud-http-${r.statusCode}: ${entry.$1} rejected');
          DiagnosticLogger.instance.recordError('account_workspace.syncMemberDevice.put.${entry.$1}', err);
          SyncDiagnostics.instance.recordPushError(
            err,
            context: 'account_workspace.syncMemberDevice.put:${entry.$1}',
          );
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('account_workspace.L3801', e, stackTrace: st);
      SyncDiagnostics.instance.recordPushError(
        e,
        context: 'account_workspace.syncMemberDevice.put',
      );
    }
    if (isOwner) {
      try {
        await CloudJoin.reserveDevicePrefixInCloud(
          repo,
          backendUrl: backendUrl,
          workspaceId: workspaceId,
          deviceId: devId,
        );
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L3810', e, stackTrace: st);
      }
    }
    return devId;
  }

  /// تثبيت الربط بعد أي مسار ناجح: جلسة + فهرس الحساب + فهرس البريد + فهرس الهاتف +
  /// فهرس البصمة + ربط الـ workspace بحساب Google في الجدول المحلي.
  /// يُحظر إنشاء أي عقدة `/workspaces/{workspaceId}` في السحابة إلا بعد استكمال
  /// كافة حقول التسجيل الإلزامية (الاسم التجاري، الهاتف، البريد، النشاط، العملة).
  static Future<void> _afterLink(Repo repo, String backendUrl,
      FirebaseAccount account, String workspaceId) async {
    if (await repo.workspaceMode() == 'member') return;
    final previousUid = FirebaseAuthRest.anonymousUid;
    await FirebaseAuthRest.saveSession(repo, account);
    final st = await repo.settings();
    final phone = (st['phone'] ?? st['whatsapp'] ?? '').trim();
    final storeName = (st['businessName'] ?? '').trim();
    final address = (st['address'] ?? '').trim();
    final activity = (st['businessActivity'] ?? '').trim();
    final currency = (st['defaultCurrency'] ?? '').trim();
    final rawCustomName = [
      st['profile.owner_name'],
      st['account.name'],
      st['sync.deviceName'],
    ].map((e) => (e ?? '').trim()).firstWhere(
          (e) => isCustomDeviceName(e),
          orElse: () => '',
        );
    final ownerName = rawCustomName.isNotEmpty
        ? rawCustomName
        : account.displayName.trim();

    try {
      final db = await repo.database;
      await db.update(
        'workspaces',
        {
          'owner_google_id': account.uid,
          'owner_email': account.email.trim().toLowerCase(),
          'owner_name': ownerName,
          if (storeName.isNotEmpty) 'name': storeName,
          'updated_at': DateTime.now().toIso8601String(),
        },
        where: 'id = ?',
        whereArgs: [workspaceId],
      );
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('account_workspace.L3856', e, stackTrace: st);
    }

    // منع إنشاء أي عقدة مساحة عمل في السحابة إلا بعد استكمال كافة الحقول الإلزامية
    final mandatoryComplete = await isMandatoryRegistrationComplete(
      repo,
      emailOverride: account.email,
    );
    if (!mandatoryComplete) {
      await ensureDeviceId(repo);
      return;
    }

    final extraMeta = <String, Object?>{
      if (storeName.isNotEmpty) 'storeName': storeName,
      if (ownerName.isNotEmpty) 'owner_name': ownerName,
      if (phone.isNotEmpty) 'phone': phone,
      if (address.isNotEmpty) 'address': address,
      if (activity.isNotEmpty) 'businessActivity': activity,
      if (currency.isNotEmpty) 'defaultCurrency': currency,
    };

    await bind(
      backendUrl: backendUrl,
      uid: account.uid,
      workspaceId: workspaceId,
      email: account.email,
      phone: phone,
      extraMeta: extraMeta,
      force: true,
    );
    try {
      await syncMemberDeviceInWorkspace(
        repo,
        backendUrl: backendUrl,
        workspaceId: workspaceId,
        email: account.email,
        phone: phone,
        displayName: ownerName,
        isOwner: true,
      );
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('account_workspace.L3896', e, stackTrace: st);
    }
    try {
      await CloudJoin.migrateOwnerMembership(repo,
          backendUrl: backendUrl,
          workspaceId: workspaceId,
          previousUid: previousUid);
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('account_workspace.L3902', e, stackTrace: st);
    }
    try {
      await DeviceRegistry.upsertBinding(repo,
          backendUrl: backendUrl, force: true);
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('account_workspace.L3906', e, stackTrace: st);
    }
    await repo.setSetting('cloudWorkspaceProvisioned', '1');
    await ensureDeviceId(repo);
  }

  /// مزامنة بيانات المنشأة والملف الشخصي (الاسم، الهاتف، العنوان، النشاط، البريد)
  /// مع عقدة meta.json والفهارس السحابية (emails_index / phones_index) + نسخة احتياطية فورية.
  static Future<void> syncWorkspaceMetaToCloud(
    Repo repo, {
    required String backendUrl,
  }) async {
    if (backendUrl.isEmpty) return;
    try {
      if (await repo.workspaceMode() == 'member') return;
      final wsId = repo.requireWorkspaceId;
      if (wsId.isEmpty || wsId == 'default') return;

      // منع إنشاء أو تحديث عقدة السحابة إلا بعد استكمال كافة الحقول الإلزامية
      if (!(await isMandatoryRegistrationComplete(repo))) {
        return;
      }

      final st = await repo.settings();
      final email = (st['account.email'] ?? st['email'] ?? '').trim();
      final phone = (st['phone'] ?? st['whatsapp'] ?? '').trim();
      final storeName = (st['businessName'] ?? '').trim();
      final address = (st['address'] ?? '').trim();
      final activity = (st['businessActivity'] ?? '').trim();
      final currency = (st['defaultCurrency'] ?? '').trim();
      final ownerName = [
        st['profile.owner_name'],
        st['account.name'],
        st['sync.deviceName'],
      ].map((e) => (e ?? '').trim()).firstWhere(
            (e) => e.isNotEmpty,
            orElse: () => '',
          );
      final uid = await FirebaseAuthRest.savedUid(repo);

      final extraMeta = <String, Object?>{
        if (storeName.isNotEmpty) 'storeName': storeName,
        if (ownerName.isNotEmpty) 'owner_name': ownerName,
        if (phone.isNotEmpty) 'phone': phone,
        if (address.isNotEmpty) 'address': address,
        if (activity.isNotEmpty) 'businessActivity': activity,
        if (currency.isNotEmpty) 'defaultCurrency': currency,
      };

      await bind(
        backendUrl: backendUrl,
        uid: uid,
        workspaceId: wsId,
        email: email,
        phone: phone,
        extraMeta: extraMeta,
        force: true,
      );
      await syncMemberDeviceInWorkspace(
        repo,
        backendUrl: backendUrl,
        workspaceId: wsId,
        email: email,
        phone: phone,
        displayName: ownerName,
        isOwner: true,
      );
      await repo.setSetting('cloudWorkspaceProvisioned', '1');
      await AutoBackupService.silentWorkspaceBackup(repo, force: true);
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('account_workspace.L3974', e, stackTrace: st);
    }
  }

  /// حفظ معلومات المنشأة في السجل المحلي (`SharedPreferences`) ليتمكن المستخدم من التبديل بينها دون تداخل.
  /// ملاحظة: منشآت الأعضاء المنضمين (`role == 'member'`) لا تُحفظ أبداً في سجل الدخول السريع.
  static Future<void> saveWorkspaceToLocalRegistry(WorkspaceInfo info) async {
    if (info.workspaceId.isEmpty ||
        info.workspaceId == 'default' ||
        info.role.trim().toLowerCase() == 'member') {
      return;
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw =
          prefs.getString(FirebaseAuthRest.prefsWorkspacesListKey) ?? '[]';
      final list = <Map<String, dynamic>>[];
      String preservedPwHash = info.passwordHash.trim();
      try {
        final decoded = jsonDecode(raw);
        if (decoded is List) {
          for (final item in decoded) {
            if (item is Map) {
              final map = Map<String, dynamic>.from(item);
              final itemWs = '${map['workspaceId'] ?? ''}'.trim();
              if (itemWs == info.workspaceId && preservedPwHash.isEmpty) {
                preservedPwHash =
                    '${map['passwordHash'] ?? map['password_hash'] ?? ''}'
                        .trim();
              }
              if (itemWs != info.workspaceId &&
                  '${map['role'] ?? ''}'.trim().toLowerCase() != 'member') {
                list.add(map);
              }
            }
          }
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L4010', e, stackTrace: st);
      }
      final entryMap = info.toJson().map((k, v) => MapEntry(k, v));
      if (preservedPwHash.isNotEmpty) {
        entryMap['passwordHash'] = preservedPwHash;
      }
      list.insert(0, entryMap);
      await prefs.setString(
        FirebaseAuthRest.prefsWorkspacesListKey,
        jsonEncode(list),
      );
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('account_workspace.L4020', e, stackTrace: st);
    }
  }

  /// إزالة منشأة من سجل الدخول السريع المحلي (`SharedPreferences`) مع خيار حذف ملف قاعدة بياناتها من القرص.
  static Future<void> removeWorkspaceFromLocalRegistry(
    String workspaceId, {
    bool deleteDbFile = false,
  }) async {
    final cleanWs = workspaceId.trim();
    if (cleanWs.isEmpty || cleanWs == 'default') return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw =
          prefs.getString(FirebaseAuthRest.prefsWorkspacesListKey) ?? '[]';
      final list = <Map<String, dynamic>>[];
      try {
        final decoded = jsonDecode(raw);
        if (decoded is List) {
          for (final item in decoded) {
            if (item is Map) {
              final map = Map<String, dynamic>.from(item);
              if ('${map['workspaceId'] ?? ''}'.trim() != cleanWs) {
                list.add(map);
              }
            }
          }
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L4047', e, stackTrace: st);
      }
      await prefs.setString(
        FirebaseAuthRest.prefsWorkspacesListKey,
        jsonEncode(list),
      );
      final activeWs =
          (prefs.getString(FirebaseAuthRest.prefsWorkspaceIdKey) ?? '').trim();
      if (activeWs == cleanWs) {
        await prefs.remove(FirebaseAuthRest.prefsWorkspaceIdKey);
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('account_workspace.L4057', e, stackTrace: st);
    }
    if (deleteDbFile) {
      try {
        await AppDatabase.instance.deleteWorkspaceDatabaseFile(cleanWs);
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L4061', e, stackTrace: st);
      }
    }
  }

  /// ══ (إصلاح المنشآت الوهمية — Self-Healing Cleanup) ══
  /// يحذف من القرص ملفات قواعد البيانات «الشبح» المولدة تلقائياً باسم
  /// `nexora_WS-*.db` حين تكون مسودات فارغة: بلا اسم تجاري حقيقي، وبلا
  /// حسابات أو حركات مالية. هذه المسودات كانت تظهر للعميل كمنشآت وهمية
  /// وكأنها فقدان لبياناته عند تسجيل الدخول بحساب Google.
  ///
  /// حدود الأمان الصارمة:
  ///  • لا يُمس ملف القاعدة الافتراضية ولا أي ملف لا يحمل بادئة `WS-`.
  ///  • لا يُمس ملف المساحة النشطة حالياً (المعطاة أو المقروءة من
  ///    AppDatabase.activeWorkspaceId).
  ///  • ملف المسودة التالف الذي يتعذر فتحه أصلاً يُحذف هو الآخر.
  static Future<void> purgeGhostWorkspaceDatabasesOnDisk({
    String currentWorkspaceId = '',
  }) async {
    // بيئة الاختبار تستخدم مزود قواعد وهمي — لا نلمس قرصاً حقيقياً.
    if (Platform.environment.containsKey('FLUTTER_TEST')) return;
    try {
      final active = currentWorkspaceId.trim().isNotEmpty
          ? currentWorkspaceId.trim()
          : AppDatabase.activeWorkspaceId.trim();
      final dir = Directory(await databaseDirectory());
      if (!dir.existsSync()) return;

      final files = dir
          .listSync()
          .whereType<File>()
          .where((f) {
            final base = p.basename(f.path);
            return base.startsWith('nexora_WS-') && base.endsWith('.db');
          })
          .toList();

      for (final file in files) {
        final base = p.basename(file.path);
        final rawWs = base
            .substring('nexora_'.length, base.length - '.db'.length)
            .trim();
        // لا نمس المساحة النشطة أبداً مهما كانت.
        if (rawWs.isEmpty || rawWs == active) continue;

        Database? ghost;
        try {
          ghost = await openDatabase(file.path, readOnly: true);
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('account_workspace.L4108', e, stackTrace: st);
          // ملف تالف أو ليس قاعدة SQLite صالحة — مسودة شبح تُمسح.
          await _safeDeleteDbFile(file.path);
          continue;
        }
        try {
          // (أ) الاسم التجاري الحقيقي.
          var storeName = '';
          try {
            final stRows = await ghost.query(
              'settings',
              where: "key = 'businessName'",
              limit: 1,
            );
            if (stRows.isNotEmpty) {
              storeName = '${stRows.first['value'] ?? ''}'.trim();
            }
          } catch (e, st) {
            DiagnosticLogger.instance.recordError('account_workspace.L4125', e, stackTrace: st);
          }

          // (ب) الحسابات والعمليات المالية.
          var accountsCount = 0;
          var transactionsCount = 0;
          for (final table in const ['accounts', 'transactions']) {
            try {
              final c = await ghost.rawQuery(
                  "SELECT COUNT(*) AS c FROM $table WHERE COALESCE(deleted_at,'') = ''");
              final n = int.tryParse('${c.first['c'] ?? 0}') ?? 0;
              if (table == 'accounts') {
                accountsCount = n;
              } else {
                transactionsCount = n;
              }
            } catch (e, st) {
              DiagnosticLogger.instance.recordError('account_workspace.L4140', e, stackTrace: st);
            }
          }

          final isGhost = isGhostWorkspaceSnapshot(
            storeName: storeName,
            accountsCount: accountsCount,
            transactionsCount: transactionsCount,
          );
          if (!isGhost) continue;

          // إغلاق المقبض قبل الحذف كي لا يبقى الملف مقفلاً على المنصة.
          try {
            await ghost.close();
          } catch (e, st) {
            DiagnosticLogger.instance.recordError('account_workspace.L4153', e, stackTrace: st);
          }
          ghost = null;
          await _safeDeleteDbFile(file.path);
        } finally {
          try {
            await ghost?.close();
          } catch (e, st) {
            DiagnosticLogger.instance.recordError('account_workspace.L4159', e, stackTrace: st);
          }
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('account_workspace.L4162', e, stackTrace: st);
      // التنظيف الذاتي لا يُفشل أي مسار استدعٍ أبداً.
    }
  }

  /// (Self-Healing) معيار «مسودة المنشأة الوهمية»: قاعدة ببادئة WS- بلا
  /// اسم تجاري حقيقي (فارغ أو الافتراضي «متجري»/«منشأتي») وبلا أي حسابات
  /// أو حركات مالية — هذه ليست منشأة عميل وإنما مسودة توليد تلقائي.
  @visibleForTesting
  static bool isGhostWorkspaceSnapshot({
    required String storeName,
    required int accountsCount,
    required int transactionsCount,
  }) {
    final sn = storeName.trim();
    final hasRealName =
        sn.isNotEmpty && sn != 'متجري' && sn != 'منشأتي';
    return !hasRealName && accountsCount == 0 && transactionsCount == 0;
  }

  /// حذف ملف قاعدة بيانات مع ملفاته المرافقة (-wal/-shm/-journal) بأمان.
  static Future<void> _safeDeleteDbFile(String dbPath) async {
    for (final suffix in const ['', '-wal', '-shm', '-journal']) {
      try {
        final f = File('$dbPath$suffix');
        if (f.existsSync()) await f.delete();
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L4188', e, stackTrace: st);
      }
    }
  }

  /// فحص واسترجاع المنشآت المحفوظة محلياً على هذا الجهاز (من ملفات SQLite ومن SharedPreferences).
  static Future<List<WorkspaceInfo>> findLocalWorkspacesOnDevice({
    String? filterEmail,
    String currentWorkspaceId = '',
  }) async {
    final cleanFilter = (filterEmail ?? '').trim().toLowerCase();
    final filterPhoneCandidates = phoneRecoveryCandidates(cleanFilter);
    final filterEmailCandidates = phoneLoginEmailCandidates(cleanFilter);
    bool matchesFilter(String ownerEmail, String phone) {
      if (cleanFilter.isEmpty) return true;
      final cleanOwnerEmail = ownerEmail.trim().toLowerCase();
      if (cleanOwnerEmail == cleanFilter) return true;
      if (cleanOwnerEmail.isNotEmpty &&
          filterEmailCandidates.contains(cleanOwnerEmail)) {
        return true;
      }
      if (filterPhoneCandidates.isNotEmpty) {
        final wsCandidates = phoneRecoveryCandidates(phone);
        if (wsCandidates.any((w) => filterPhoneCandidates.contains(w))) {
          return true;
        }
        final normWsPhone = normalizePhone(phone);
        if (normWsPhone.isNotEmpty &&
            filterPhoneCandidates.any((c) =>
                c == normWsPhone ||
                (c.length >= 8 && normWsPhone.endsWith(c)) ||
                (normWsPhone.length >= 8 && c.endsWith(normWsPhone)))) {
          return true;
        }
      }
      return false;
    }

    final mapByWs = <String, WorkspaceInfo>{};

    // (Self-Healing) تنظيف مسودات المنشآت الوهمية الفارغة من القرص أولاً:
    // أي ملف nexora_WS-*.db بلا اسم تجاري حقيقي وبلا حسابات أو حركات
    // يُحذف فوراً، فلا يظهر في أي قائمة ولا يعود مرشحاً للدخول أبداً.
    await purgeGhostWorkspaceDatabasesOnDisk(
      currentWorkspaceId: currentWorkspaceId,
    );

    // 1) فحص ملفات قواعد البيانات المعزولة على القرص (nexora_*.db)
    if (!Platform.environment.containsKey('FLUTTER_TEST')) {
      try {
        final diskWorkspaces =
            await AppDatabase.instance.scanWorkspaceDatabasesOnDisk();
        for (final item in diskWorkspaces) {
          final wsId = (item['workspaceId'] ?? '').trim();
          if (wsId.isEmpty || wsId == 'default') continue;
          final storeName = (item['storeName'] ?? '').trim();
          final accountsCount =
              int.tryParse(item['accountsCount'] ?? '0') ?? 0;
          final isConfigured = (storeName.isNotEmpty &&
                  storeName != 'متجري' &&
                  storeName != 'منشأتي') ||
              accountsCount > 0;
          if (!isConfigured) continue;
          final ownerEmail =
              (item['ownerEmail'] ?? '').trim().toLowerCase();
          final defCurr = (item['defaultCurrency'] ?? 'YER').trim();
          final wsPhone = (item['phone'] ?? '').trim();
          final info = WorkspaceInfo(
            workspaceId: wsId,
            storeName: storeName.isEmpty ? 'منشأة ($wsId)' : storeName,
            businessActivity: (item['businessActivity'] ?? '').trim(),
            defaultCurrency: defCurr.isEmpty ? 'YER' : defCurr,
            phone: wsPhone,
            ownerEmail: ownerEmail,
            role: 'owner',
            isCurrent: wsId == currentWorkspaceId,
            passwordHash: (item['passwordHash'] ?? '').trim(),
          );
          if (matchesFilter(ownerEmail, wsPhone)) {
            mapByWs[wsId] = info;
          }
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L4269', e, stackTrace: st);
      }
    }

    // 2) فحص السجل المحلي في SharedPreferences (مع استبعاد أي منشأة محفوظة بدور عضو)
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw =
          prefs.getString(FirebaseAuthRest.prefsWorkspacesListKey) ?? '[]';
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        for (final item in decoded) {
          if (item is Map) {
            final info = WorkspaceInfo.fromJson(
              Map<String, dynamic>.from(item),
              isCurrent:
                  '${item['workspaceId'] ?? ''}'.trim() == currentWorkspaceId,
            );
            if (info.workspaceId.isEmpty ||
                info.workspaceId == 'default' ||
                info.role.trim().toLowerCase() == 'member') {
              continue;
            }
            final sn = info.storeName.trim();
            final isDraftEntry = sn.isEmpty ||
                sn == 'متجري' ||
                sn == 'منشأتي' ||
                (info.workspaceId.startsWith('WS-') &&
                    (sn.startsWith('منشأة (') || sn.startsWith('منشأة(')));
            if (isDraftEntry) continue;
            if (!Platform.environment.containsKey('FLUTTER_TEST')) {
              try {
                final dbFile = File(p.join(await databaseDirectory(),
                    'nexora_${info.workspaceId}.db'));
                if (!dbFile.existsSync()) continue;
              } catch (e, st) {
                DiagnosticLogger.instance.recordError('account_workspace.L4303', e, stackTrace: st);
              }
            }
            if (matchesFilter(info.ownerEmail, info.phone)) {
              final existing = mapByWs[info.workspaceId];
              if (existing == null) {
                mapByWs[info.workspaceId] = info;
              } else if (existing.passwordHash.isEmpty &&
                  info.passwordHash.isNotEmpty) {
                mapByWs[info.workspaceId] = WorkspaceInfo(
                  workspaceId: existing.workspaceId,
                  storeName: existing.storeName,
                  businessActivity: existing.businessActivity,
                  defaultCurrency: existing.defaultCurrency,
                  phone: existing.phone,
                  ownerEmail: existing.ownerEmail,
                  role: existing.role,
                  isCurrent: existing.isCurrent,
                  passwordHash: info.passwordHash,
                );
              }
            }
          }
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('account_workspace.L4327', e, stackTrace: st);
    }

    return mapByWs.values.toList();
  }

  /// التحقق الصارم من كلمة مرور منشأة محفوظة محلياً على الجهاز.
  /// يعيد `true` إذا تطابقت كلمة المرور، و`false` إذا وُجدت بصمة كلمة مرور محلية ولم تتطابق،
  /// و`null` إذا لم تكن هناك بصمة كلمة مرور مخزنة محلياً لهذه المنشأة.
  static Future<bool?> verifyLocalWorkspacePassword(
    String workspaceId,
    String password,
  ) async {
    final cleanWs = workspaceId.trim();
    final cleanPw = password.trim();
    if (cleanWs.isEmpty || cleanPw.isEmpty) return false;

    String storedHash = '';
    try {
      final prefs = await SharedPreferences.getInstance();
      storedHash = (prefs.getString('workspace_pw_hash.$cleanWs') ?? '').trim();
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('account_workspace.L4347', e, stackTrace: st);
    }

    if (storedHash.isEmpty) {
      try {
        final locals = await findLocalWorkspacesOnDevice();
        for (final w in locals) {
          if (w.workspaceId == cleanWs && w.passwordHash.trim().isNotEmpty) {
            storedHash = w.passwordHash.trim();
            break;
          }
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L4358', e, stackTrace: st);
      }
    }

    if (storedHash.isEmpty) return null;
    return Security.verify(cleanPw, storedHash);
  }

  /// جلب كافة المنشآت المرتبطة بالمستخدم أو المحفوظة على هذا الجهاز (محلياً وسحابياً).
  static Future<List<WorkspaceInfo>> listUserWorkspaces(
    Repo repo, {
    required String backendUrl,
    bool includeAllDeviceWorkspaces = true,
  }) async {
    final currentMode = await repo.workspaceMode();
    if (currentMode == 'member') {
      return const [];
    }
    final currentWs = repo.requireWorkspaceId;
    final st = await repo.settings();
    final email = (st['account.email'] ?? st['email'] ?? '')
        .trim()
        .toLowerCase();
    final mapByWs = <String, WorkspaceInfo>{};

    // 1) المنشأة النشطة حالياً (تُضاف فقط إن اكتمل إعداد اسمها التجاري الفعلي وليست مسودة عزل أولية)
    if (currentWs.isNotEmpty && currentWs != 'default') {
      final rawStoreName = (st['businessName'] ?? '').trim();
      final isConfigured = rawStoreName.isNotEmpty &&
          rawStoreName != 'متجري' &&
          rawStoreName != 'منشأتي';
      if (isConfigured) {
        final curInfo = WorkspaceInfo(
          workspaceId: currentWs,
          storeName: rawStoreName,
          businessActivity: (st['businessActivity'] ?? '').trim(),
          defaultCurrency: (st['defaultCurrency'] ?? 'YER').trim(),
          phone: (st['phone'] ?? st['whatsapp'] ?? '').trim(),
          ownerEmail: email,
          role: 'owner',
          isCurrent: true,
        );
        mapByWs[currentWs] = curInfo;
        await saveWorkspaceToLocalRegistry(curInfo);
      }
    }

    // 2) المنشآت المحفوظة محلياً على القرص وفي SharedPreferences
    final localList = await findLocalWorkspacesOnDevice(
      filterEmail: includeAllDeviceWorkspaces ? null : email,
      currentWorkspaceId: currentWs,
    );
    for (final info in localList) {
      mapByWs.putIfAbsent(info.workspaceId, () => info);
      await saveWorkspaceToLocalRegistry(info);
    }

    // 3) المنشآت المسجلة في السحابة لنفس البريد (user_workspaces + /workspaces)
    if (backendUrl.isNotEmpty && email.isNotEmpty) {
      final root = _trimSlashes(backendUrl);
      try {
        final uwRes = await _authedGet(
          '$root/workspaces/_registry/user_workspaces/${emailToKey(email)}.json',
          timeout: const Duration(seconds: 8),
        );
        if (uwRes.statusCode >= 200 && uwRes.statusCode < 300) {
          final uwBody = utf8.decode(uwRes.bodyBytes).trim();
          if (uwBody.isNotEmpty && uwBody != 'null') {
            final uwMap = jsonDecode(uwBody);
            if (uwMap is Map) {
              for (final entry in uwMap.entries) {
                final v = entry.value;
                if (v is Map) {
                  final wsId = '${v['workspaceId'] ?? entry.key}'.trim();
                  if (wsId.isEmpty || wsId == 'default') continue;
                  final info = WorkspaceInfo.fromJson(
                    Map<String, dynamic>.from(v),
                    fallbackId: wsId,
                    isCurrent: wsId == currentWs,
                  );
                  mapByWs[wsId] = info;
                }
              }
            }
          }
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L4443', e, stackTrace: st);
      }
    }

    final result = mapByWs.values.toList();
    result.sort((a, b) {
      if (a.isCurrent != b.isCurrent) return a.isCurrent ? -1 : 1;
      return a.storeName.compareTo(b.storeName);
    });
    return result;
  }

  /// إنشاء منشأة جديدة كلياً وتوليد `workspaceId` فريد وملف SQLite مستقل ونظيف (`nexora_${workspaceId}.db`)
  /// وتسجيلها في فايربيس باسم البريد الحالي بحالة اشتراك غير مفعل (`unactivated`) حتى يتم الترخيص.
  static Future<String> createAndRegisterNewWorkspace(
    Repo repo, {
    required String backendUrl,
    required String storeName,
    required String phone,
    required String businessActivity,
    required String defaultCurrency,
    String address = '',
    String emailOverride = '',
    String uidOverride = '',
    String displayNameOverride = '',
    String password = '',
    bool isAdditionalWorkspace = false,
  }) async {
    final stBefore = await repo.settings();
    final email = (emailOverride.trim().isNotEmpty
            ? emailOverride
            : (stBefore['account.email'] ?? stBefore['email'] ?? ''))
        .trim()
        .toLowerCase();
    final uid = (uidOverride.trim().isNotEmpty
            ? uidOverride
            : (stBefore['account.uid'] ?? ''))
        .trim();
    final displayName = (displayNameOverride.trim().isNotEmpty
            ? displayNameOverride
            : (stBefore['account.name'] ?? stBefore['sync.deviceName'] ?? ''))
        .trim();

    final prevWsId = repo.requireWorkspaceId.trim();
    final prevStoreName = (stBefore['businessName'] ?? '').trim();
    final prevEmail =
        (stBefore['account.email'] ?? stBefore['email'] ?? '').trim().toLowerCase();
    final isDraftPrev = prevStoreName.isEmpty ||
        prevStoreName == 'متجري' ||
        prevStoreName == 'منشأتي';

    // 0) ممنوع إنشاء مساحة عمل بدون بريد إلكتروني موثق
    if (email.isEmpty || !email.contains('@')) {
      throw StateError(
        'لا يُسمح بإنشاء مساحة عمل سحابية بدون تسجيل الدخول بحساب Google أو بريد إلكتروني موثق.',
      );
    }

    // 0.1) منع إنشاء منشأة ببريد إلكتروني مسجل سابقاً (منشأة واحدة فقط لكل بريد إلكتروني)
    final localEmailMatches = await findLocalWorkspacesOnDevice(
      filterEmail: email,
    );
    final nonDraftLocalEmailMatches = localEmailMatches.where((w) {
      if (isDraftPrev && w.workspaceId == prevWsId) return false;
      return w.workspaceId.isNotEmpty && w.workspaceId != 'default';
    }).toList();
    if (!isAdditionalWorkspace && nonDraftLocalEmailMatches.isNotEmpty) {
      throw StateError(
        'البريد الإلكتروني ($email) مستخدم مسبقاً — '
        'يُمنع إنشاء أكثر من منشأة بنفس البريد الإلكتروني.',
      );
    }

    if (backendUrl.isNotEmpty && !isAdditionalWorkspace) {
      final cloudRes = await resolveWorkspaceInCloud(
        backendUrl: backendUrl,
        email: email,
        uid: uid,
      );
      if (cloudRes.found &&
          cloudRes.workspaceId.isNotEmpty &&
          cloudRes.workspaceId != 'default' &&
          !(isDraftPrev && cloudRes.workspaceId == prevWsId)) {
        throw StateError(
          'البريد الإلكتروني ($email) مستخدم مسبقاً في السحابة — '
          'يُمنع إنشاء منشأة جديدة ببريد مسجل سابقاً. يمكنك تسجيل الدخول لفتح منشأتك.',
        );
      }
    }

    // 0.2) منع تكرار رقم الهاتف في منشأتين مختلفتين
    final normPhone = normalizePhone(phone);
    // المنشأة الإضافية قد تشارك المالك نفسه هاتفه وبريده — لا تُفحص التكرار.
    if (normPhone.length >= 7 && !isAdditionalWorkspace) {
      final existingPhoneWs = await lookupByPhone(
        backendUrl: backendUrl,
        phone: normPhone,
        excludeWorkspaceId: isDraftPrev ? prevWsId : '',
      );
      if (existingPhoneWs.isNotEmpty) {
        throw StateError(
          'رقم الهاتف المدخل مستخدم مسبقاً — يُمنع تكرار رقم الهاتف في أكثر من منشأة.',
        );
      }
    }

    // حفظ المنشأة السابقة في السجل المحلي قبل مغادرتها إن كانت مكتملة الإعداد
    if (prevWsId.isNotEmpty && prevWsId != 'default' && !isDraftPrev) {
      await saveWorkspaceToLocalRegistry(
        WorkspaceInfo(
          workspaceId: prevWsId,
          storeName: prevStoreName,
          businessActivity: (stBefore['businessActivity'] ?? '').trim(),
          defaultCurrency: (stBefore['defaultCurrency'] ?? 'YER').trim(),
          phone: (stBefore['phone'] ?? stBefore['whatsapp'] ?? '').trim(),
          ownerEmail: prevEmail,
          role: 'owner',
          isCurrent: false,
        ),
      );
    }

    // حفظ نسخة احتياطية صامتة للمنشأة السابقة (فقط إن كانت منشأة مكتملة وليست مسودة عزل فارغة)
    try {
      if (prevWsId.isNotEmpty && prevWsId != 'default' && !isDraftPrev) {
        if (backendUrl.isNotEmpty) {
          await AutoBackupService.silentWorkspaceBackup(repo, force: true);
        }
        final oldData =
            await repo.exportAll(withImages: false, localOnly: true);
        await FactoryReset.silentBackup(oldData,
            fileName: FactoryReset.kBackupBeforeSwitch);
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('account_workspace.L4575', e, stackTrace: st);
    }

    // 1) توليد workspaceId فريد جديد وإغلاق اتصال SQLite السابق وفتح ملف SQLite جديد ونظيف كلياً
    SubscriptionGuard.debugReset();
    final newWsId = generateWorkspaceId();
    if (!repo.hasCustomDatabaseProvider) {
      await DatabaseHelper.instance.close();
      if (prevWsId.isNotEmpty && prevWsId != 'default' && !isDraftPrev) {
        // ضمان نسخ nexora.db إلى nexora_${prevWsId}.db إن كانت المنشأة الأولى على القاعدة الافتراضية
        try {
          await AppDatabase.instance.openForWorkspace(prevWsId);
          await DatabaseHelper.instance.close();
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('account_workspace.L4587', e, stackTrace: st);
        }
      }
      await AppDatabase.instance.openForWorkspace(newWsId);
    }
    await repo.isolateForWorkspaceSwitch(
      targetWorkspaceId: newWsId,
      resetOnboarding: false,
    );

    if (isDraftPrev && prevWsId.isNotEmpty && prevWsId != newWsId) {
      try {
        final db = await repo.database;
        await db.delete('workspaces', where: 'id = ?', whereArgs: [prevWsId]);
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L4600', e, stackTrace: st);
      }
    }

    // 2) تثبيت كافة الحقول الإجبارية للمنشأة الجديدة بنسبة 100%
    final cleanStore = storeName.trim();
    final cleanPhone = phone.trim();
    final cleanActivity = businessActivity.trim();
    final cleanCurrency =
        defaultCurrency.trim().isEmpty ? 'YER' : defaultCurrency.trim();
    final cleanAddress = address.trim();

    await repo.setSetting('businessName', cleanStore);
    await repo.setSetting('phone', cleanPhone);
    await repo.setSetting('whatsapp', cleanPhone);
    await repo.setSetting('businessActivity', cleanActivity);
    await repo.setSetting('defaultCurrency', cleanCurrency);
    if (cleanAddress.isNotEmpty) {
      await repo.setSetting('address', cleanAddress);
    }
    await repo.setSetting('account.type', 'enterprise');
    await repo.setSetting('has_completed_onboarding', '1');
    await repo.setSetting('onboardingCompleted', '1');
    await repo.setSetting('subscription.status', 'trial');

    // تحديث اسم المنشأة وبريد المالك في جدول workspaces المحلي
    try {
      final db = await repo.database;
      await db.update(
        'workspaces',
        {
          'name': cleanStore,
          if (uid.isNotEmpty) 'owner_google_id': uid,
          if (email.isNotEmpty) 'owner_email': email,
          if (displayName.isNotEmpty) 'owner_name': displayName,
          'updated_at': DateTime.now().toIso8601String(),
        },
        where: 'id = ?',
        whereArgs: [newWsId],
      );
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('account_workspace.L4639', e, stackTrace: st);
    }

    // 3) تثبيت جلسة الحساب والصلاحيات في قاعدة البيانات الجديدة و SharedPreferences
    final activeAccBeforeSwitch = FirebaseAuthRest.activeAccount;
    await FirebaseAuthRest.resetAnonymousSession(repo);
    await FirebaseAuthRest.ensureScopedAnonymous(repo, newWsId);
    await FirebaseAuthRest.initSilentAuth(repo);
    if (uid.isNotEmpty || email.isNotEmpty) {
      final hasMatchingActiveToken = activeAccBeforeSwitch != null &&
          activeAccBeforeSwitch.idToken.isNotEmpty &&
          (activeAccBeforeSwitch.email.trim().toLowerCase() == email ||
              activeAccBeforeSwitch.uid.trim() == uid ||
              activeAccBeforeSwitch.email.isEmpty);
      final sessionAccount = hasMatchingActiveToken
          ? FirebaseAccount(
              uid: uid.isNotEmpty ? uid : activeAccBeforeSwitch.uid,
              email: email.isNotEmpty ? email : activeAccBeforeSwitch.email,
              displayName: displayName.isNotEmpty
                  ? displayName
                  : activeAccBeforeSwitch.displayName,
              idToken: activeAccBeforeSwitch.idToken,
              refreshToken: activeAccBeforeSwitch.refreshToken,
              expiresInSeconds: activeAccBeforeSwitch.expiresInSeconds,
            )
          : FirebaseAccount(
              uid: (uid.isNotEmpty && !uid.startsWith('email:')) ? uid : '',
              email: email,
              displayName: displayName,
            );
      FirebaseAuthRest.primeAccountInMemory(sessionAccount);
      await FirebaseAuthRest.saveSession(repo, sessionAccount);
      await FirebaseAuthRest.persistActiveSession(repo);
    }
    if (email.isNotEmpty) {
      await repo.setSetting('account.email', email);
      await repo.setSetting('email', email);
    }
    if (displayName.isNotEmpty) {
      await repo.setSetting('account.name', displayName);
    }
    await repo.checkAndAutoPromoteManager();
    await repo.ensureSelfPermissionRow(roleCode: 'admin');
    await repo.restoreManagerOwnership(syncToCloud: false);

    final cleanPassword = password.trim();
    final pwHash =
        cleanPassword.length >= 4 ? Security.hash(cleanPassword) : '';
    if (pwHash.isNotEmpty) {
      await repo.setSetting('account.passwordHash', pwHash);
      await repo.setSetting('password_hash', pwHash);
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString('workspace_pw_hash.$newWsId', pwHash);
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L4692', e, stackTrace: st);
      }
    }

    final wsInfo = WorkspaceInfo(
      workspaceId: newWsId,
      storeName: cleanStore,
      businessActivity: cleanActivity,
      defaultCurrency: cleanCurrency,
      phone: cleanPhone,
      ownerEmail: email,
      role: 'owner',
      isCurrent: true,
      passwordHash: pwHash,
    );
    await saveWorkspaceToLocalRegistry(wsInfo);
    await FirebaseAuthRest.saveWorkspaceSessionPrefs(
      workspaceId: newWsId,
      userRole: 'owner',
      businessName: cleanStore,
      ownerEmail: email,
      ownerUid: uid,
      displayName: displayName,
    );

    // 4) تسجيل المنشأة في فايربيس باسم هذا البريد وتفعيل الفترة التجريبية التلقائية (30 يوماً لجهاز واحد)
    if (backendUrl.isNotEmpty) {
      final extraMeta = <String, Object?>{
        'storeName': cleanStore,
        if (displayName.isNotEmpty) 'owner_name': displayName,
        'phone': cleanPhone,
        if (cleanAddress.isNotEmpty) 'address': cleanAddress,
        'businessActivity': cleanActivity,
        'defaultCurrency': cleanCurrency,
        'subscriptionStatus': 'trial',
        if (pwHash.isNotEmpty) 'password_hash': pwHash,
      };
      if (isAdditionalWorkspace) {
        // (تدقيق بند 12) منشأة إضافية معزولة: تُسجَّل في user_workspaces و meta.json الخاص بها
        // دون طمس المنشأة الأساسية في emails_index أو فهرس uid — فتبقى
        // المنشأة الأساسية وجهة الدخول الافتراضية للبريد نفسه.
        try {
          final regRoot = backendUrl.replaceAll(RegExp(r'/+$'), '');
          final cleanUid = uid.trim();
          final validUid =
              cleanUid.isNotEmpty && !cleanUid.startsWith('email:')
                  ? cleanUid
                  : '';
          await _authedPatch(
            '$regRoot/workspaces/_registry/user_workspaces/${emailToKey(email)}/${Uri.encodeComponent(newWsId)}.json',
            body: jsonEncode({
              'workspaceId': newWsId,
              'ownerEmail': email,
              if (validUid.isNotEmpty) 'owner_uid': validUid,
              'role': 'owner',
              'isAdditional': true,
              ...extraMeta,
              'updated_at': {'.sv': 'timestamp'},
            }),
            timeout: const Duration(seconds: 10),
          );
          await _authedPatch(
            '$regRoot/workspaces/${Uri.encodeComponent(newWsId)}/meta.json',
            body: jsonEncode({
              'id': newWsId,
              'owner_email': email.trim().toLowerCase(),
              if (validUid.isNotEmpty) 'owner_uid': validUid,
              ...extraMeta,
              'updated_at': {'.sv': 'timestamp'},
            }),
            timeout: const Duration(seconds: 10),
          );
          // فهرسة رقم الهاتف للمنشأة الإضافية لضمان إمكانية الدخول والاستعادة به
          if (cleanPhone.isNotEmpty) {
            await bindPhoneWorkspace(
              backendUrl: backendUrl,
              phone: cleanPhone,
              workspaceId: newWsId,
              email: email,
              passwordHash: pwHash,
            );
          }
          // فهرسة بريد الهاتف الداخلي في emails_index (أو بريد فارغ المؤشر) لضمان الوصول من أي جهاز
          if (email.isNotEmpty) {
            final shouldBindEmail = isInternalPhoneEmail(email) ||
                (await lookupByEmail(backendUrl: backendUrl, email: email))
                    .isEmpty;
            if (shouldBindEmail) {
              await bindEmailWorkspace(
                backendUrl: backendUrl,
                email: email,
                workspaceId: newWsId,
                uid: validUid,
                extraMeta: {
                  'storeName': cleanStore,
                  'phone': cleanPhone,
                  if (pwHash.isNotEmpty) 'password_hash': pwHash,
                },
                force: isInternalPhoneEmail(email),
              );
            }
          }
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('account_workspace.L4793', e, stackTrace: st);
        }
      } else {
        try {
          await bind(
            backendUrl: backendUrl,
            uid: uid,
            workspaceId: newWsId,
            email: email,
            phone: cleanPhone,
            extraMeta: extraMeta,
            force: true,
          );
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('account_workspace.L4805', e, stackTrace: st);
        }
      }
      try {
        await syncMemberDeviceInWorkspace(
          repo,
          backendUrl: backendUrl,
          workspaceId: newWsId,
          email: email,
          phone: cleanPhone,
          displayName: displayName.isNotEmpty ? displayName : cleanStore,
          isOwner: true,
        );
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L4817', e, stackTrace: st);
      }
      try {
        await DeviceRegistry.upsertBinding(repo,
            backendUrl: backendUrl, force: true);
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L4821', e, stackTrace: st);
      }
      await repo.setSetting('cloudWorkspaceProvisioned', '1');
      try {
        await SubscriptionGuard.ensureTrialStarted(
          repo,
          backendUrl: backendUrl,
          workspaceId: newWsId,
        );
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L4829', e, stackTrace: st);
      }
      try {
        await AutoBackupService.silentWorkspaceBackup(repo, force: true);
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L4832', e, stackTrace: st);
      }
    }

    return newWsId;
  }

  /// التبديل الآمن بين منشآت المستخدم دون تداخل حسابات أو عمليات المنشأتين مع بعضهما.
  static Future<bool> switchToExistingWorkspace(
    Repo repo, {
    required String backendUrl,
    required String targetWorkspaceId,
    FirebaseAccount? overrideAccount,
    Map<String, dynamic>? resolutionMeta,
    bool knownExistingInCloud = false,
  }) async {
    final target = targetWorkspaceId.trim();
    if (target.isEmpty || target == 'default') return false;
    final currentWs = repo.requireWorkspaceId;
    if (overrideAccount != null) {
      FirebaseAuthRest.primeAccountInMemory(overrideAccount);
    }
    if (target == currentWs) return true;

    if (backendUrl.isNotEmpty) {
      final joinDevId = (await ensureDeviceId(repo)).trim();
      final joinFp = (await ensureHardwareFingerprintHash(repo)).trim();
      await CloudJoin.ensureSeatAvailableForDevice(
        repo,
        backendUrl: backendUrl,
        workspaceId: target,
        joiningDeviceId: joinDevId,
        joiningFingerprint: joinFp,
      );
    }

    final stBefore = await repo.settings();
    final prevStoreName = (stBefore['businessName'] ?? '').trim();
    final prevEmail = (stBefore['account.email'] ?? stBefore['email'] ?? '')
        .trim()
        .toLowerCase();
    final prevMode = await repo.workspaceMode();
    final wasOwner = await repo.isWorkspaceOwner();
    final isPrevConfigured = prevMode != 'member' &&
        wasOwner &&
        prevStoreName.isNotEmpty &&
        prevStoreName != 'متجري' &&
        prevStoreName != 'منشأتي';

    // 1) حفظ المنشأة الحالية في السجل المحلي وأخذ نسخة احتياطية صامتة قبل مغادرتها (للمالك فقط)
    if (currentWs.isNotEmpty && currentWs != 'default' && isPrevConfigured) {
      var prevPwHash = _firstNonEmpty([
        stBefore['password_hash'],
        stBefore['account.passwordHash'],
      ]);
      if (prevPwHash.isEmpty) {
        try {
          final prefs = await SharedPreferences.getInstance();
          prevPwHash =
              (prefs.getString('workspace_pw_hash.$currentWs') ?? '').trim();
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('account_workspace.L4891', e, stackTrace: st);
        }
      }
      await saveWorkspaceToLocalRegistry(
        WorkspaceInfo(
          workspaceId: currentWs,
          storeName: prevStoreName,
          businessActivity: (stBefore['businessActivity'] ?? '').trim(),
          defaultCurrency: (stBefore['defaultCurrency'] ?? 'YER').trim(),
          phone: (stBefore['phone'] ?? stBefore['whatsapp'] ?? '').trim(),
          ownerEmail: prevEmail,
          role: 'owner',
          isCurrent: false,
          passwordHash: prevPwHash,
        ),
      );
    }
    try {
      if (isPrevConfigured) {
        if (backendUrl.isNotEmpty) {
          await AutoBackupService.silentWorkspaceBackup(repo, force: true);
        }
        final currentData =
            await repo.exportAll(withImages: false, localOnly: true);
        await FactoryReset.silentBackup(currentData,
            fileName: FactoryReset.kBackupBeforeSwitch);
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('account_workspace.L4917', e, stackTrace: st);
    }

    // 2) إغلاق اتصال SQLite الحالي وفتح ملف قاعدة البيانات المعزول للمنشأة المستهدفة (nexora_${target}.db)
    SubscriptionGuard.debugReset();
    await DatabaseHelper.instance.close();
    if (prevMode == 'member' &&
        currentWs.isNotEmpty &&
        currentWs != 'default' &&
        currentWs != target) {
      await removeWorkspaceFromLocalRegistry(currentWs, deleteDbFile: true);
    } else if (currentWs.isNotEmpty &&
        currentWs != 'default' &&
        isPrevConfigured) {
      try {
        await AppDatabase.instance.openForWorkspace(currentWs);
        await DatabaseHelper.instance.close();
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L4933', e, stackTrace: st);
      }
    }
    await AppDatabase.instance.openForWorkspace(target);
    repo.debugSetWorkspaceId(target);

    // صمام أمان حاسم: إذا تبيّن أن المنشأة المستهدفة هي قاعدة بيانات عضو منضم، يُحظر فتحها كمنشأة مالك!
    final targetMode = await repo.workspaceMode();
    if (targetMode == 'member') {
      await removeWorkspaceFromLocalRegistry(target, deleteDbFile: true);
      await repo.isolateForWorkspaceSwitch(resetOnboarding: true);
      return false;
    }

    await repo.setSetting('sync.workspaceId', target);

    // قراءة الهوية الخاصة بالمنشأة المستهدفة نفسها (وليس المنشأة السابقة!) لمنع خلط البريد بين المنشآت
    final stTarget = await repo.settings();
    String targetEmail =
        (stTarget['account.email'] ?? stTarget['email'] ?? '')
            .trim()
            .toLowerCase();
    String targetUid = (stTarget['account.uid'] ?? '').trim();
    String targetDisplayName = [
      stTarget['profile.owner_name'],
      stTarget['account.name'],
      stTarget['sync.deviceName'],
    ].map((e) => (e ?? '').trim()).firstWhere(
          (e) => e.isNotEmpty,
          orElse: () => '',
        );

    try {
      final dbTarget = await repo.database;
      final wsRows = await dbTarget.query(
        'workspaces',
        where: 'id = ?',
        whereArgs: [target],
        limit: 1,
      );
      if (wsRows.isNotEmpty) {
        if (targetEmail.isEmpty) {
          targetEmail =
              '${wsRows.first['owner_email'] ?? ''}'.trim().toLowerCase();
        }
        if (targetUid.isEmpty) {
          targetUid = '${wsRows.first['owner_google_id'] ?? ''}'.trim();
        }
        if (targetDisplayName.isEmpty) {
          targetDisplayName = '${wsRows.first['owner_name'] ?? ''}'.trim();
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('account_workspace.L4984', e, stackTrace: st);
    }

    if (targetEmail.isEmpty) {
      try {
        final localSaved =
            await findLocalWorkspacesOnDevice(currentWorkspaceId: target);
        for (final w in localSaved) {
          if (w.workspaceId == target && w.ownerEmail.isNotEmpty) {
            targetEmail = w.ownerEmail.trim().toLowerCase();
            break;
          }
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L4996', e, stackTrace: st);
      }
    }

    if (overrideAccount != null && overrideAccount.email.trim().isNotEmpty) {
      if (targetEmail.isEmpty) {
        targetEmail = overrideAccount.email.trim().toLowerCase();
      }
      if (overrideAccount.uid.trim().isNotEmpty &&
          (targetUid.isEmpty || targetUid.startsWith('email:'))) {
        targetUid = overrideAccount.uid.trim();
      }
      if (targetDisplayName.isEmpty &&
          overrideAccount.displayName.trim().isNotEmpty) {
        targetDisplayName = overrideAccount.displayName.trim();
      }
    }

    // لا نرث بريد أو UID المالك السابق عند التبديل لمنشأة أخرى منعاً للتداخل
    if (targetEmail.isEmpty) {
      targetEmail = (resolutionMeta?['owner_email'] ??
              resolutionMeta?['ownerEmail'] ??
              resolutionMeta?['email'] ??
              '')
          .toString()
          .trim()
          .toLowerCase();
    }
    if (targetUid.startsWith('email:')) targetUid = '';
    if (targetUid.isEmpty && targetEmail.isNotEmpty) {
      final resUid = (resolutionMeta?['owner_uid'] ??
              resolutionMeta?['ownerUid'] ??
              '')
          .toString()
          .trim();
      if (resUid.isNotEmpty && !resUid.startsWith('email:')) {
        targetUid = resUid;
      }
    }
    if (targetDisplayName.isEmpty) {
      targetDisplayName = (resolutionMeta?['owner_name'] ??
              resolutionMeta?['ownerName'] ??
              resolutionMeta?['displayName'] ??
              '')
          .toString()
          .trim();
    }

    final account = (overrideAccount != null &&
            overrideAccount.idToken.isNotEmpty &&
            (targetEmail.isEmpty ||
                overrideAccount.email.trim().toLowerCase() == targetEmail))
        ? overrideAccount
        : FirebaseAccount(
            uid: targetUid,
            email: targetEmail,
            displayName: targetDisplayName,
          );
    FirebaseAuthRest.primeAccountInMemory(account);

    // 3) إذا كانت قاعدة البيانات المعزولة للمنشأة المستهدفة فارغة محلياً، نجلب بياناتها من السحابة
    final localAccounts =
        await repo.accounts(includeArchived: true, includeDeleted: true);
    final hasLocalSetup =
        (stTarget['businessName'] ?? '').trim().isNotEmpty &&
            (stTarget['businessName'] ?? '').trim() != 'متجري' &&
            (stTarget['businessName'] ?? '').trim() != 'منشأتي';

    if (localAccounts.isEmpty && !hasLocalSetup && backendUrl.isNotEmpty) {
      final switchRes = await _switchWorkspace(
        repo,
        backendUrl: backendUrl,
        account: account,
        fromWorkspaceId: target,
        toWorkspaceId: target,
        resolutionMeta: resolutionMeta,
        knownExistingInCloud: knownExistingInCloud,
      );
      if (switchRes == AccountLinkOutcome.failed ||
          switchRes == AccountLinkOutcome.switchUnavailable) {
        return false;
      }
    } else if (backendUrl.isNotEmpty) {
      try {
        await CloudFirebaseTransport(
          repo: repo,
          dbProvider: () => repo.database,
          backendUrl: backendUrl,
          workspaceId: target,
          idTokenProvider: () => FirebaseAuthRest.cloudIdToken(),
        ).pull(forceFullSync: true).timeout(const Duration(seconds: 20));
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L5086', e, stackTrace: st);
      }
    }

    await repo.ensureOrgLogoFileMaterialized();
    final stAfter = await repo.settings();
    final finalEmail = (stAfter['account.email'] ??
            stAfter['email'] ??
            targetEmail)
        .trim()
        .toLowerCase();
    final finalUid = (account.idToken.isNotEmpty &&
            account.uid.isNotEmpty &&
            !account.uid.startsWith('email:'))
        ? account.uid
        : _firstNonEmpty([
            (stAfter['account.uid'] ?? '').startsWith('email:')
                ? ''
                : stAfter['account.uid'],
            targetUid.startsWith('email:') ? '' : targetUid,
          ]);
    final finalDisplayName = [
      stAfter['profile.owner_name'],
      stAfter['account.name'],
      stAfter['sync.deviceName'],
      targetDisplayName,
    ].map((e) => (e ?? '').trim()).firstWhere(
          (e) => e.isNotEmpty,
          orElse: () => '',
        );
    final finalAccount = (account.idToken.isNotEmpty &&
            (finalEmail.isEmpty ||
                account.email.trim().toLowerCase() == finalEmail))
        ? FirebaseAccount(
            uid: finalUid.isNotEmpty ? finalUid : account.uid,
            email: finalEmail.isNotEmpty ? finalEmail : account.email,
            displayName: finalDisplayName.isNotEmpty
                ? finalDisplayName
                : account.displayName,
            idToken: account.idToken,
            refreshToken: account.refreshToken,
            expiresInSeconds: account.expiresInSeconds,
          )
        : FirebaseAccount(
            uid: finalUid,
            email: finalEmail,
            displayName: finalDisplayName,
          );

    if (finalAccount.uid.isNotEmpty || finalAccount.email.isNotEmpty) {
      await FirebaseAuthRest.saveSession(repo, finalAccount);
    }
    await FirebaseAuthRest.syncSessionOnWorkspaceSwitch(
      repo,
      expectedEmail: finalEmail,
      workspaceId: target,
    );
    if (finalEmail.isNotEmpty) {
      await repo.setSetting('account.email', finalEmail);
      await repo.setSetting('email', finalEmail);
    }
    var targetPwHash = _firstNonEmpty([
      stAfter['password_hash'],
      stAfter['account.passwordHash'],
      resolutionMeta?['password_hash'],
      resolutionMeta?['passwordHash'],
    ]);
    if (targetPwHash.isEmpty) {
      try {
        final prefs = await SharedPreferences.getInstance();
        targetPwHash =
            (prefs.getString('workspace_pw_hash.$target') ?? '').trim();
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L5157', e, stackTrace: st);
      }
    }
    if (targetPwHash.isNotEmpty) {
      await repo.setSetting('password_hash', targetPwHash);
      await repo.setSetting('account.passwordHash', targetPwHash);
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString('workspace_pw_hash.$target', targetPwHash);
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L5165', e, stackTrace: st);
      }
    }
    await repo.setSetting('has_completed_onboarding', '1');
    await repo.setSetting('onboardingCompleted', '1');
    await repo.setSetting('cloudWorkspaceProvisioned', '1');
    await repo.checkAndAutoPromoteManager();
    await repo.ensureSelfPermissionRow(roleCode: 'admin');

    final storeName = (stAfter['businessName'] ?? 'منشأة ($target)').trim();
    await FirebaseAuthRest.saveWorkspaceSessionPrefs(
      workspaceId: target,
      userRole: 'owner',
      businessName: storeName,
      ownerEmail: finalEmail,
      ownerUid: finalUid,
      displayName: finalDisplayName,
    );
    await saveWorkspaceToLocalRegistry(
      WorkspaceInfo(
        workspaceId: target,
        storeName: storeName,
        businessActivity: (stAfter['businessActivity'] ?? '').trim(),
        defaultCurrency: (stAfter['defaultCurrency'] ?? 'YER').trim(),
        phone: (stAfter['phone'] ?? stAfter['whatsapp'] ?? '').trim(),
        ownerEmail: finalEmail,
        role: 'owner',
        isCurrent: true,
        passwordHash: targetPwHash,
      ),
    );

    // 4) تحديث ربط الجهاز بالمنشأة النشطة حالياً وجلب حالة اشتراكها الفعلية وتسجيله في السجل وبادئة الترقيم فوراً
    if (backendUrl.isNotEmpty) {
      try {
        await CloudJoin.ensureOwnerMembership(
          repo,
          backendUrl: backendUrl,
          workspaceId: target,
        );
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L5204', e, stackTrace: st);
      }
      try {
        await syncMemberDeviceInWorkspace(
          repo,
          backendUrl: backendUrl,
          workspaceId: target,
          email: finalEmail,
          phone: (stAfter['phone'] ?? stAfter['whatsapp'] ?? '').trim(),
          displayName: finalDisplayName.isNotEmpty ? finalDisplayName : storeName,
          isOwner: true,
        );
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L5215', e, stackTrace: st);
      }
      try {
        final dbTarget = await repo.database;
        await CloudJoin.syncRoster(
          repo,
          dbTarget,
          backendUrl: backendUrl,
          workspaceId: target,
        );
        await CloudJoin.reconcileRosterWithLocal(
          repo,
          backendUrl: backendUrl,
          workspaceId: target,
        );
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L5229', e, stackTrace: st);
      }
      try {
        await DeviceRegistry.upsertBinding(repo,
            backendUrl: backendUrl, force: true);
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L5233', e, stackTrace: st);
      }
      try {
        final devId = await ensureDeviceId(repo);
        final devKey = devId.replaceAll(RegExp(r'[.#$\[\]/]'), '_');
        final root = _trimSlashes(backendUrl);
        await _authedPatch(
          '$root/workspaces/_registry/device_index/${Uri.encodeComponent(devKey)}.json',
          body: jsonEncode({
            'workspace_id': target,
            'workspaceId': target,
            'device_id': devId,
            'store_name': storeName,
            if (finalEmail.isNotEmpty) 'owner_email': finalEmail,
            'updated_at': DateTime.now().millisecondsSinceEpoch,
          }),
          timeout: const Duration(seconds: 8),
        );
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L5250', e, stackTrace: st);
      }
      try {
        await SubscriptionGuard.check(
          repo,
          backendUrl: backendUrl,
          workspaceId: target,
          force: true,
        );
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L5258', e, stackTrace: st);
      }
    }
    return true;
  }

  /// حذف منشأة فعلياً وبشكل صريح وقاطع من السحابة ومن الجهاز (قاعدة البيانات المحلية والسجل المحلي).
  static Future<void> deleteWorkspaceRegistration(
    Repo repo, {
    required String backendUrl,
    required String workspaceId,
    String ownerEmail = '',
    String phone = '',
    bool deleteLocalDbFile = true,
  }) async {
    final cleanWs = workspaceId.trim();
    if (cleanWs.isEmpty || cleanWs == 'default') return;

    final st = await repo.settings();
    final email = (ownerEmail.trim().isNotEmpty
            ? ownerEmail
            : (st['account.email'] ?? st['email'] ?? ''))
        .trim()
        .toLowerCase();
    var resolvedPhone = phone.trim();
    if (resolvedPhone.isEmpty) {
      try {
        final localList = await findLocalWorkspacesOnDevice();
        for (final w in localList) {
          if (w.workspaceId.trim() == cleanWs && w.phone.trim().isNotEmpty) {
            resolvedPhone = w.phone.trim();
            break;
          }
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('account_workspace.L5291', e, stackTrace: st);
      }
    }

    // 1) حذف شامل وصريح من السحابة (العقدة الجذرية للمنشأة + التراخيص + الفهارس)
    if (backendUrl.trim().isNotEmpty) {
      final root = _trimSlashes(backendUrl);
      final encWs = Uri.encodeComponent(cleanWs);
      final paths = <String>[
        '$root/workspaces/$encWs.json',
        '$root/workspaces/_registry/subscriptions_index/$encWs.json',
        '$root/workspaces/_registry/license_hub/licenses/$encWs.json',
        '$root/support_chats/$encWs.json',
      ];
      if (email.isNotEmpty) {
        final emailKey = emailToKey(email);
        paths.add(
            '$root/workspaces/_registry/user_workspaces/$emailKey/$encWs.json');
        // (حماية الفهرس السحابي) يُمنع منعاً باتاً مسح مؤشر البريد الرئيسي
        // (emails_index) عند حذف منشأة: هذا المؤشر هو ما يهتدي به تسجيل
        // الدخول اللاحق إلى منشأة البريد المعتمدة في السحابة، ومسحه كان
        // يفتح الباب لتوليد منشآت وهمية بديلة عند الدخول التالي بحساب
        // Google. يُحذف فقط إدخال هذه المنشأة من قائمة منشآت البريد أعلاه.
      }
      final normPhone = normalizePhone(resolvedPhone);
      if (normPhone.length >= 7) {
        final phoneKey = phoneToKey(normPhone);
        if (phoneKey.isNotEmpty) {
          paths.add('$root/workspaces/_registry/phones_index/$phoneKey.json');
        }
      }
      for (final p in paths) {
        try {
          await _authedDelete(p, timeout: const Duration(seconds: 10));
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('account_workspace.L5324', e, stackTrace: st);
        }
      }
    }

    // 2) إزالة من جدول workspaces في قاعدة البيانات المفتوحة حالياً (إن لم تكن هي نفس القاعدة المراد حذفها)
    try {
      final db = await repo.database;
      await db.delete('workspaces', where: 'id = ?', whereArgs: [cleanWs]);
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('account_workspace.L5332', e, stackTrace: st);
    }

    // 3) إزالة من السجل المحلي (SharedPreferences) وحذف ملف nexora_${wsId}.db من الجهاز
    await removeWorkspaceFromLocalRegistry(
      cleanWs,
      deleteDbFile: deleteLocalDbFile,
    );
  }
}

class _PulledWorkspaceCandidate {
  const _PulledWorkspaceCandidate({
    required this.sourceName,
    required this.payload,
    required this.recordCount,
    required this.watermarkMs,
    required this.freshnessMs,
    required this.isAtomicSnapshot,
  });

  final String sourceName;
  final Map<String, Object?> payload;
  final int recordCount;
  final int watermarkMs;
  final int freshnessMs;
  final bool isAtomicSnapshot;
}

class PasswordResetOutcome {
  const PasswordResetOutcome({
    required this.success,
    this.error,
    this.workspaceId = '',
    this.ownerEmail = '',
    this.phone = '',
    this.storeName = '',
  });

  final bool success;
  final String? error;
  final String workspaceId;
  final String ownerEmail;
  final String phone;
  final String storeName;
}
