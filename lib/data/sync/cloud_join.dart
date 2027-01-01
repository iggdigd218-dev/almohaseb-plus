// الانضمام إلى المجموعة عبر السحابة (بدون شبكة محلية) + سجل الأجهزة السحابي.
//
// الفكرة:
//  - المدير ينشئ «دعوة سحابية»: يرفع لقطة كاملة من بيانات المجموعة إلى
//    {base}/workspaces/{ws}/joinSnapshot ورمز دعوة مؤقت (24 ساعة، يُستخدم مرة
//    واحدة) إلى {base}/workspaces/{ws}/invites/{TOKEN}.
//  - الجهاز الجديد يُدخل الرابط + رمز الدعوة (أو يمسح QR): تُحذف جميع بياناته
//    المحلية بالكامل داخل معاملة واحدة وتُستبدل بنسخة المجموعة، ثم يصبح عضواً
//    ويتزامن تلقائياً عبر نفس رابط السحابة الذي يستخدمه المدير.
//  - سجل الأجهزة السحابي (roster): كل جهاز يرفع سجله (بلا أسرار) إلى
//    {base}/workspaces/{ws}/roster/{deviceId}؛ المدير يرفع سجلات كل الأجهزة
//    (هو المرجع في التعيين/الحظر/الطرد). عند كل سحب سحابي تُدمج السجلات
//    بالأحدث (updated_at) فيرى المدير جهاز العضو البعيد ويعيّن له مستخدماً
//    وصلاحيات، ويصل التعيين/الطرد للعضو خلال دورة سحب واحدة.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:sqflite/sqflite.dart';

import '../../core/database.dart';
import '../../core/diagnostic_logger.dart';
import '../../core/device_names.dart';
import '../../core/factory_reset.dart';
import '../../core/ids.dart';
import '../../core/media_paths.dart';
import 'account_workspace.dart';
import 'hydration_progress.dart';
import '../../core/models.dart';
import '../repository.dart';
import 'operation.dart';
import 'device_id.dart';
import 'google_auth_service.dart';
import 'device_registry.dart';
import 'apply_remote.dart';
import 'firebase_auth_service.dart';
import 'snapshot_apply.dart';
import 'subscription_guard.dart';
import 'sync_diagnostics.dart';
import '../../core/cloud_config.dart';
import '../../core/rbac.dart';

const _tokenChars = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';

/// تطبيع وترتيب سلسلة الصلاحيات (CSV) لتجاهل اختلافات الترتيب والفراغات والتكرار.
String normalizePermCsv(Object? raw) {
  final str = '${raw ?? ''}'.trim();
  if (str.isEmpty) return '';
  final items = str
      .split(',')
      .map((e) => e.trim())
      .where((e) => e.isNotEmpty)
      .toSet()
      .toList()
    ..sort();
  return items.join(',');
}

/// حسم ما إذا كان يجب على الجهاز (عضو أو مالك) اعتماد الدور/الصلاحيات القادمة من
/// `/roster/$devId` بدلاً من نسخته المحلية — يعتمد حصرياً على `role_updated_at_ms`
/// وليس على نبضة الجهاز (`updated_at`).
bool shouldAdoptRemoteRosterRole({
  required bool hasValidRemoteRole,
  required int remoteRoleUpdMs,
  required int localUserUpdMs,
}) {
  if (!hasValidRemoteRole) return false;
  if (remoteRoleUpdMs > 0) {
    return localUserUpdMs == 0 || remoteRoleUpdMs > localUserUpdMs;
  }
  return false;
}

/// تحديد حقول الدور المرفوعة في `/roster/$devId` دون السقوط إلى `DateTime.now()`
/// لمنع حلقة التنازع (Role Ping-Pong) بين أجهزة المالك.
Map<String, Object?> resolveRosterPushRoleFields({
  required bool remoteHasFresherUserRole,
  required Map<dynamic, dynamic>? remoteEntry,
  required Object? localRole,
  required Object? localPermissions,
  required int localUserUpdMs,
  required bool canManage,
  Object? localUserId,
}) {
  final out = <String, Object?>{};
  if (remoteHasFresherUserRole && remoteEntry != null) {
    if (remoteEntry['user_id'] != null) {
      out['user_id'] = remoteEntry['user_id'];
    } else if (localUserId != null) {
      out['user_id'] = localUserId;
    }
    if ('${remoteEntry['user_role'] ?? ''}'.trim().isNotEmpty) {
      out['user_role'] = remoteEntry['user_role'];
    }
    if (remoteEntry['user_permissions'] != null) {
      out['user_permissions'] = normalizePermCsv(remoteEntry['user_permissions']);
    }
    if (remoteEntry['role_updated_at_ms'] != null) {
      out['role_updated_at_ms'] = remoteEntry['role_updated_at_ms'];
    }
    return out;
  }
  if (localUserId != null) {
    out['user_id'] = localUserId;
  }
  if (localRole != null) {
    out['user_role'] = localRole;
  }
  if (localPermissions != null) {
    out['user_permissions'] = normalizePermCsv(localPermissions);
  }
  if (canManage && localUserUpdMs > 0) {
    out['role_updated_at_ms'] = localUserUpdMs;
  } else if (remoteEntry != null && remoteEntry['role_updated_at_ms'] != null) {
    out['role_updated_at_ms'] = remoteEntry['role_updated_at_ms'];
  }
  return out;
}

/// مهلة بقاء طلب الانضمام بعد أن يُسوّى أمره (قبولاً أو رفضاً).
/// تُحذف العقدة بعد هذه المدة إن لم يحذفها العضو بنفسه بعد إكمال الربط.
/// لا تُستخدم كـ «وقت انتظار» — العضو يرى «تم الارتباط» فور الموافقة.
/// (إصلاح 2026-09-18) كانت دقيقتين فقط — إن وافق المدير والعضو كان
/// offline لحظياً (شبكة ضعيفة) ضاع القرار. الآن 10 دقائق آمنة.
const Duration _approvedRequestTtl = Duration(minutes: 10);

/// (أ-2) فهرس الدعوات: المسار الأساسي `{base}/workspaces/_invite_index/invites/{key}`
/// والمسار التراثي على الجذر `{base}/invite_index/{key}`.
///
/// مثل `device_index` تحت `_registry`، الجذر `/invite_index` قد يُحجب في قواعد
/// RTDB المنشورة (HTTP 401 Permission denied)، بينما `workspaces/$ws/invites`
/// مفتوح قراءةً وكتابةً للموثّقين (`auth != null`) بدون أي نشر قواعد إضافي.
/// مفتاحان في أب واحد: `pin_` للرمز الرقمي و`tok_` لتوكن الدعوة.
String _inviteIndexPath(String base, String key) =>
    '${base.replaceAll(RegExp(r'/+$'), '')}/invite_index/'
    '${Uri.encodeComponent(key)}.json';

String _workspaceInviteIndexPath(String base, String key) =>
    '${base.replaceAll(RegExp(r'/+$'), '')}/workspaces/_invite_index/invites/'
    '${Uri.encodeComponent(key)}.json';

String _invitePinKey(String pin) => 'pin_${pin.trim().toUpperCase()}';

String _inviteTokenKey(String token) => 'tok_${token.trim().toUpperCase()}';

/// (توافق مؤقت) المسح القديم إن تعذّر الفهرس — تم إيقافه نهائياً للاكتفاء
/// بفهرس الدعوات السريع وتجنب مسح كامل عقدة `/workspaces`.
const bool legacyInviteScanFallback = false;

String _newToken([int len = 8]) {
  final rnd = Random.secure();
  return List.generate(len, (_) => _tokenChars[rnd.nextInt(_tokenChars.length)])
      .join();
}

/// رمز PIN رقمي من 6 خانات — لأجهزة سطح المكتب بلا كاميرا.
String newPairPin() {
  final rnd = Random.secure();
  return List.generate(6, (_) => '${rnd.nextInt(10)}').join();
}

/// تطبيع رمز دور المستخدم (`UserRole`) القادم من سجل الروستر السحابي:
/// يمنع تفسير دور عضوية المجموعة (`member` / `owner`) كدور مستخدم افتراضي (`cashier`).
String normalizeRosterUserRoleCode(Object? raw) {
  final clean = '${raw ?? ''}'.trim().toLowerCase();
  if (clean.isEmpty || clean == 'member' || clean == 'owner') {
    return '';
  }
  for (final role in UserRole.values) {
    if (role.code == clean) return role.code;
  }
  return '';
}

/// بيانات دعوة انضمام سحابية جاهزة للعرض/المشاركة.
class CloudInviteInfo {
  final String backendUrl;
  final String workspaceId;
  final String token;
  final String cloudCode;
  final DateTime expiresAt;

  /// PIN بشري من 6 أرقام يظهر تحت QR — لأجهزة سطح المكتب بلا كاميرا.
  final String pin;
  const CloudInviteInfo({
    required this.backendUrl,
    required this.workspaceId,
    required this.token,
    required this.cloudCode,
    required this.expiresAt,
    this.pin = '',
  });

  /// اختصار لمساحة العمل للتوافق مع استدعاءات inv.ws
  String get ws => workspaceId;

  /// محتوى QR: nexora://cloudjoin?url=...&ws=...&tok=...&code=...
  String get qrContent => Uri(
        scheme: 'nexora',
        host: 'cloudjoin',
        queryParameters: {
          'url': backendUrl,
          'ws': workspaceId,
          'tok': token,
          if (cloudCode.isNotEmpty) 'code': cloudCode,
        },
      ).toString();

  static Map<String, String>? parseQr(String raw) {
    try {
      final uri = Uri.parse(raw);
      if (uri.scheme != 'nexora' || uri.host != 'cloudjoin') return null;
      return {
        'url': uri.queryParameters['url'] ?? '',
        'ws': uri.queryParameters['ws'] ?? 'default',
        'tok': uri.queryParameters['tok'] ?? '',
        'code': uri.queryParameters['code'] ?? '',
      };
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L145', e, stackTrace: st);
      return null;
    }
  }
}

/// (دفعة 57) مراقب SSE لطلبات الانضمام — يستبدل استطلاع الـ 5 ثوانٍ:
/// قناة بث حيّة على /workspaces/$ws/joinRequests.json تُنبّه المدير
/// لحظياً (صفر كمون) عند وصول طلب اقتران جديد. أول حدث put يحمل
/// اللقطة الحالية فيلتقط الطلبات المعلقة سلفاً أيضاً. إعادة اتصال
/// بتراجع أسّي 4→180 ثانية عند انقطاع الشبكة.
///
/// (تكملة) [nodePath] يعمّم القناة: العضو المنتظر يراقب عقدته
/// 'joinRequests/&lt;deviceId&gt;' فيلتقط قرار المدير (approve/reject)
/// لحظة كتابته بدل انتظار دورة الاستطلاع.
class JoinRequestWatcher {
  final String backendUrl;
  final String workspaceId;
  final String nodePath;
  final void Function() onRequestsChanged;

  JoinRequestWatcher({
    required this.backendUrl,
    this.workspaceId = 'default',
    String nodePath = 'joinRequests',
    String? reqKey,
    required this.onRequestsChanged,
  }) : nodePath = (reqKey != null && reqKey.trim().isNotEmpty)
            ? 'joinRequests/${Uri.encodeComponent(reqKey.trim())}'
            : (nodePath.trim().isEmpty ? 'joinRequests' : nodePath.trim());

  bool _running = false;
  HttpClient? _client;
  int _retrySeconds = 4;

  bool get isRunning => _running;

  void start() {
    if (_running) return;
    _running = true;
    unawaited(_loop());
  }

  void stop() {
    _running = false;
    try {
      _client?.close(force: true);
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L192', e, stackTrace: st);
    }
    _client = null;
  }

  Future<void> _loop() async {
    final root =
        '${backendUrl.replaceAll(RegExp(r'/+$'), '')}/workspaces/${Uri.encodeComponent(workspaceId)}';
    while (_running) {
      try {
        // (إصلاح 2026-09-18) SSE بلا توكن كان يفشل بصمت عند تشديد القواعد
        // أو عند انتهاء جلسة مجهولة — نرفق auth idToken مع كل اتصال، مع
        // تجديد قسري عند auth_revoked/401.
        String? token = FirebaseAuthRest.cachedIdToken;
        if (token == null || token.isEmpty) {
          token = await FirebaseAuthRest.cloudIdToken();
        }
        final sseUrl = token == null || token.isEmpty
            ? '$root/$nodePath.json'
            : '$root/$nodePath.json?auth=${Uri.encodeComponent(token)}';
        final client = HttpClient()
          ..connectionTimeout = const Duration(seconds: 15);
        _client = client;
        final req = await client.getUrl(Uri.parse(sseUrl));
        req.headers.set('Accept', 'text/event-stream');
        req.headers.set('Cache-Control', 'no-cache');
        final resp = await req.close().timeout(const Duration(seconds: 20));
        if (resp.statusCode == 401 || resp.statusCode == 403) {
          // توكن منتهٍ — جدّد ثم انتظر مهلة التراجع قبل المحاولة التالية منعاً للدوران اللانهائي
          await FirebaseAuthRest.forceRefreshToken();
          throw StateError('join-sse-http-${resp.statusCode}');
        }
        if (resp.statusCode < 200 || resp.statusCode >= 300) {
          throw StateError('join-sse-http-${resp.statusCode}');
        }
        _retrySeconds = 4;
        String? eventName;
        await for (final line in resp
            .transform(utf8.decoder)
            .transform(const LineSplitter())) {
          if (!_running) break;
          if (line.startsWith('event:')) {
            eventName = line.substring(6).trim();
          } else if (line.startsWith('data:')) {
            if (eventName == 'put' || eventName == 'patch') {
              final raw = line.substring(5).trim();
              try {
                final m = jsonDecode(raw);
                if (m is Map && m['data'] != null) {
                  onRequestsChanged();
                }
              } catch (e, st) {
                DiagnosticLogger.instance.recordError('cloud_join.L242', e, stackTrace: st);
              }
            } else if (eventName == 'auth_revoked') {
              // أعد الاتصال بتوكن جديد فوراً
              await FirebaseAuthRest.forceRefreshToken();
              break;
            }
          }
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('cloud_join.L250', e, stackTrace: st);
        // شبكة — تراجع ثم إعادة محاولة.
      } finally {
        try {
          _client?.close(force: true);
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('cloud_join.L255', e, stackTrace: st);
        }
        _client = null;
      }
      if (!_running) break;
      await Future<void>.delayed(Duration(seconds: _retrySeconds));
      _retrySeconds = (_retrySeconds * 2).clamp(4, 180);
    }
  }
}

/// (دفعة 65 — كسر حلقة التعليق) المهلة القصوى لأي عملية سحابية مركّبة
/// (رفع لقطة، إنشاء دعوة، موافقة). بلا هذا الثابت كان رفع اللقطة يرث
/// المهلة الافتراضية (60 ثانية) ويتضاعف مع مسار إعادة محاولة 401 إلى
/// ~120 ثانية — داخل حوار غير قابل للإلغاء فيبدو التطبيق معلّقاً تماماً.
const Duration kCloudOpTimeout = Duration(seconds: 15);

/// (دفعة 65 — تصحيح انحدار) مهلة رفع **لقطة المجموعة الكاملة** إلى
/// السحابة. كانت `kCloudOpTimeout * 2` (30 ثانية) وهي تكفي قاعدة فارغة
/// في مختبر سريع، لكنها تسقط أي مؤسسة حقيقية على اتصال هاتفي: رفع
/// لقطة بعشرات الآلاف من الصفوف يتجاوزها، فيفشل `createInvite` قبل
/// كتابة الدعوة، فلا يجد العضو المساحة أبداً ويبدو «الربط معطلاً».
/// اللقطة أثقل عملية في المسار — نمنحها وقتاً واقعياً.
const Duration kCloudSnapshotUploadTimeout = Duration(minutes: 3);

/// المهلة الكلية لإنشاء دعوة انضمام من الواجهة بعد فصل رفع اللقطة عن توليد الرمز.
const Duration kCloudInviteTimeout = Duration(seconds: 40);

/// نتيجة فحص إشارة الطرد/المغادرة مع التمييز الصريح بين رفض الصلاحية (401/403)
/// وأعطال الشبكة العابرة.
class EvictionProbeResult {
  final String kind;
  final bool authDenied;
  final bool networkError;
  const EvictionProbeResult({
    required this.kind,
    this.authDenied = false,
    this.networkError = false,
  });
}

class CloudJoinException implements Exception {
  final String message;
  final int? statusCode;
  const CloudJoinException(this.message, {this.statusCode});
  @override
  String toString() => message;
}

class CloudJoin {
  /// يدمج خرائط السحابة (`/roster` + `/devices` + `/members`) مع نقل أحدث
  /// الطوابع الزمنية (`last_seen_at`, `last_seen`, `lastSeenAt`, `last_sync_at`,
  /// `last_synced_time`) ومنع إدراج جهاز مكرر غير متصل لنفس `hw_fingerprint`.
  @visibleForTesting
  static Map<String, dynamic>? mergeCloudRosterMaps({
    Map<String, dynamic>? rosterMap,
    Map<String, dynamic>? devicesMap,
    Map<String, dynamic>? membersMap,
  }) {
    if ((rosterMap == null || rosterMap.isEmpty) &&
        (devicesMap == null || devicesMap.isEmpty)) {
      return rosterMap;
    }
    final merged = <String, dynamic>{
      if (rosterMap != null) ...rosterMap,
    };
    final memberByDev = <String, Map<String, dynamic>>{};
    if (membersMap != null) {
      for (final me in membersMap.entries) {
        final mv = me.value;
        if (mv is! Map) continue;
        final mDev = '${mv['deviceId'] ?? mv['device_id'] ?? ''}'.trim();
        if (mDev.isNotEmpty) {
          memberByDev[mDev] = Map<String, dynamic>.from(mv);
        }
      }
    }

    int recordActivityMs(Map<String, dynamic> m) => [
          parseSyncMs(m['last_seen_at']),
          parseSyncMs(m['last_seen']),
          parseSyncMs(m['lastSeenAt']),
          parseSyncMs(m['last_sync_at']),
          parseSyncMs(m['last_synced_time']),
          parseSyncMs(m['updated_at']),
        ].reduce((a, b) => a > b ? a : b);

    void mergeNewerTimestamp(
      Map<String, dynamic> target,
      Map<String, dynamic> source,
      String field,
    ) {
      final srcVal = source[field];
      final srcMs = parseSyncMs(srcVal);
      if (srcMs <= 0) return;
      final curMs = parseSyncMs(target[field]);
      if (srcMs > curMs) {
        target[field] = srcVal;
      }
    }

    if (devicesMap != null) {
      for (final de in devicesMap.entries) {
        final dv = de.value;
        if (dv is! Map) continue;
        final devId =
            '${dv['device_id'] ?? dv['deviceId'] ?? dv['id'] ?? Uri.decodeComponent(de.key)}'
                .trim();
        if (devId.isEmpty) continue;
        final dMap = Map<String, dynamic>.from(dv);
        final mInfo = memberByDev[devId];
        final dFpRaw =
            '${dMap['hw_fingerprint'] ?? dMap['fingerprint'] ?? dMap['device_fingerprint'] ?? ''}'
                .trim();
        final existingRaw = merged[devId] ?? merged[de.key];
        if (existingRaw is Map) {
          final ex = Map<String, dynamic>.from(existingRaw);
          final exExpelled =
              '${ex['revoked_at'] ?? ''}'.trim().isNotEmpty ||
                  '${ex['expelled_at'] ?? ''}'.trim().isNotEmpty ||
                  _isUnpairedValue(ex['is_paired']) ||
                  '${ex['status'] ?? ''}' == 'expelled';
          final dVer = extractDeviceAppVersion(dMap);
          final exVer = extractDeviceAppVersion(ex);
          if (dVer.isNotEmpty) {
            ex['app_version'] = dVer;
          } else if (exVer.isNotEmpty) {
            ex['app_version'] = exVer;
          }
          final dPlat = extractDevicePlatform(dMap);
          final exPlat = extractDevicePlatform(ex);
          if (dPlat.isNotEmpty) {
            ex['platform'] = dPlat;
          } else if (exPlat.isNotEmpty) {
            ex['platform'] = exPlat;
          }
          if (dFpRaw.isNotEmpty &&
              '${ex['hw_fingerprint'] ?? ex['fingerprint'] ?? ''}'
                  .trim()
                  .isEmpty) {
            ex['hw_fingerprint'] = dFpRaw;
          }
          for (final field in const [
            'last_seen_at',
            'last_seen',
            'lastSeenAt',
            'last_sync_at',
            'last_synced_time',
            'updated_at',
          ]) {
            mergeNewerTimestamp(ex, dMap, field);
          }
          final dBestSeen = [
            parseSyncMs(dMap['last_seen_at']),
            parseSyncMs(dMap['last_seen']),
            parseSyncMs(dMap['lastSeenAt']),
          ].reduce((a, b) => a > b ? a : b);
          final exBestSeen = [
            parseSyncMs(ex['last_seen_at']),
            parseSyncMs(ex['last_seen']),
            parseSyncMs(ex['lastSeenAt']),
          ].reduce((a, b) => a > b ? a : b);
          if (dBestSeen > exBestSeen && dBestSeen > 0) {
            ex['last_seen_at'] = dMap['last_seen_at'] ??
                dMap['lastSeenAt'] ??
                DateTime.fromMillisecondsSinceEpoch(dBestSeen)
                    .toIso8601String();
          }
          final dBestSync = [
            parseSyncMs(dMap['last_sync_at']),
            parseSyncMs(dMap['last_synced_time']),
          ].reduce((a, b) => a > b ? a : b);
          final exBestSync = [
            parseSyncMs(ex['last_sync_at']),
            parseSyncMs(ex['last_synced_time']),
          ].reduce((a, b) => a > b ? a : b);
          if (dBestSync > exBestSync && dBestSync > 0) {
            ex['last_sync_at'] = dMap['last_sync_at'] ??
                dMap['last_synced_time'] ??
                DateTime.fromMillisecondsSinceEpoch(dBestSync)
                    .toIso8601String();
          }
          if (!exExpelled && mInfo != null) {
            final mRole = normalizeRosterUserRoleCode(mInfo['role']);
            if (normalizeRosterUserRoleCode(ex['user_role']).isEmpty &&
                mRole.isNotEmpty) {
              ex['user_role'] = mRole;
            }
          }
          merged[devId] = ex;
          continue;
        }
        final remExp = '${dMap['revoked_at'] ?? ''}'.trim().isNotEmpty ||
            '${dMap['expelled_at'] ?? ''}'.trim().isNotEmpty ||
            _isUnpairedValue(dMap['is_paired']) ||
            '${dMap['status'] ?? ''}' == 'expelled';
        if (remExp) continue;
        // منع إدراج جهاز مكرر غير متصل إذا وُجد سجل نشط أحدث بنفس hw_fingerprint.
        if (dFpRaw.isNotEmpty) {
          final dFpLower = dFpRaw.toLowerCase();
          final dLatestMs = recordActivityMs(dMap);
          final hasNewerActivePeer = merged.entries.any((entry) {
            final mv = entry.value;
            if (mv is! Map) return false;
            final m = Map<String, dynamic>.from(mv);
            final mId = '${m['id'] ?? m['device_id'] ?? entry.key}'.trim();
            if (mId == devId) return false;
            final mFp =
                '${m['hw_fingerprint'] ?? m['fingerprint'] ?? m['device_fingerprint'] ?? ''}'
                    .trim()
                    .toLowerCase();
            if (mFp != dFpLower) return false;
            final mInactive =
                '${m['revoked_at'] ?? ''}'.trim().isNotEmpty ||
                    '${m['expelled_at'] ?? ''}'.trim().isNotEmpty ||
                    _isUnpairedValue(m['is_paired']) ||
                    '${m['status'] ?? ''}' == 'expelled';
            if (mInactive) return false;
            return recordActivityMs(m) >= dLatestMs;
          });
          if (hasNewerActivePeer) continue;
        }
        final resolvedName =
            '${dMap['name'] ?? dMap['deviceName'] ?? dMap['device_name'] ?? mInfo?['name'] ?? 'جهاز عضو'}'
                .trim();
        final rawMemberRole =
            '${dMap['role'] ?? mInfo?['role'] ?? ''}'.trim().toLowerCase();
        final isDevOwner = dMap['is_owner'] == 1 ||
            dMap['is_owner'] == true ||
            '${dMap['is_owner'] ?? 0}' == '1' ||
            rawMemberRole == 'owner';
        final normRoleStr = [
          normalizeRosterUserRoleCode(dMap['user_role']),
          normalizeRosterUserRoleCode(mInfo?['role']),
          normalizeRosterUserRoleCode(dMap['role']),
        ].firstWhere(
          (s) => s.isNotEmpty,
          orElse: () => isDevOwner ? 'admin' : '',
        );
        final devAppVer = extractDeviceAppVersion(dMap);
        final devPlatform = extractDevicePlatform(dMap);
        merged[devId] = <String, Object?>{
          'id': devId,
          'device_id': devId,
          'name': resolvedName.isEmpty ? 'جهاز عضو' : resolvedName,
          if (devAppVer.isNotEmpty) 'app_version': devAppVer,
          if (devPlatform.isNotEmpty) 'platform': devPlatform,
          if (dFpRaw.isNotEmpty) 'hw_fingerprint': dFpRaw,
          'is_paired': 1,
          'is_owner': isDevOwner ? 1 : 0,
          if (isDevOwner) 'role': 'owner',
          if (normRoleStr.isNotEmpty) 'user_role': normRoleStr,
          if ('${dMap['email'] ?? ''}'.trim().isNotEmpty)
            'email': dMap['email'],
          if ('${dMap['owner_email'] ?? ''}'.trim().isNotEmpty)
            'owner_email': dMap['owner_email'],
          if ('${dMap['owner_uid'] ?? ''}'.trim().isNotEmpty)
            'owner_uid': dMap['owner_uid'],
          if ('${dMap['phone'] ?? ''}'.trim().isNotEmpty)
            'phone': dMap['phone'],
          if (dMap['user_id'] != null) 'user_id': dMap['user_id'],
          if ('${dMap['user_permissions'] ?? ''}'.trim().isNotEmpty)
            'user_permissions': dMap['user_permissions'],
          'revoked_at': '',
          'expelled_at': '',
          if (dMap['last_seen'] != null) 'last_seen': dMap['last_seen'],
          if (dMap['last_seen_at'] != null || dMap['lastSeenAt'] != null)
            'last_seen_at': dMap['last_seen_at'] ?? dMap['lastSeenAt'],
          if (dMap['last_synced_time'] != null)
            'last_synced_time': dMap['last_synced_time'],
          if (dMap['last_sync_at'] != null)
            'last_sync_at': dMap['last_sync_at'],
          'created_at': dMap['created_at'] ??
              dMap['linked_at'] ??
              dMap['linkedAt'] ??
              DateTime.now().toIso8601String(),
          'updated_at': dMap['updated_at'] ??
              dMap['last_seen_at'] ??
              dMap['lastSeenAt'] ??
              dMap['linked_at'] ??
              DateTime.now().toIso8601String(),
        };
      }
    }
    return merged;
  }

  static http.Client? _httpClient;
  static Zone? _httpClientZone;

  /// عميل HTTP مشترك لتجميع اتصالات TLS/TCP وتجنب إعادة المصافحة في كل طلب،
  /// مع ربطه بـ Zone الحالية كي لا تتسرّب عملاء الاختبار الوهمية عبر runWithClient.
  static http.Client get _client {
    final zone = Zone.current;
    if (_httpClient == null || !identical(zone, _httpClientZone)) {
      _httpClientZone = zone;
      _httpClient = http.Client();
    }
    return _httpClient!;
  }

  /// إغلاق وإعادة تهيئة العميل المشترك عند تسجيل الخروج أو تغيّر الشبكة.
  static void resetClient() {
    try {
      _httpClient?.close();
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L559', e, stackTrace: st);
    }
    _httpClient = null;
    _httpClientZone = null;
  }

  /// (المرحلة 2) تثبيت عضوية **مالك المساحة** في `/members/{uid}`.
  ///
  /// أول عضو في المنشأة ودوره `owner` — هذه العقدة هي ما تقرأه قواعد
  /// الأمان (`auth.uid`) للسماح بالكتابة في مساحة العمل. تُكتب مرة واحدة
  /// ثم لا تُلمس: `existing != null` يوقف إعادة الكتابة.
  static Future<void> ensureOwnerMembership(
    Repo repo, {
    required String backendUrl,
    String? workspaceId,
    bool allowUpgradeFromMember = false,
  }) async {
    // يضمن وجود هوية (مجهولة) قبل قراءة uid — إن كانت التهيئة الصامتة لم
    // تنجح عند الإقلاع لغياب الشبكة، تُحاول هنا عند أول اتصال سحابي.
    await FirebaseAuthRest.cloudIdToken();
    final uid = FirebaseAuthRest.currentUid;
    if (uid.isEmpty || backendUrl.trim().isEmpty) return;
    // (3.71.0 — نظام صارم) المساحة السحابية تُنشأ وتُطالب بالتسجيل بالبريد
    // الإلكتروني (حساب Google) فقط: هوية مجهولة بلا بريد لا تكتب عضوية
    // مالك في السحابة — لا مساحات أشباح بعد اليوم.
    final stGate = await repo.settings();
    final ownerEmail = (stGate[FirebaseAuthRest.emailKey] ?? '').trim().toLowerCase();
    if (ownerEmail.isEmpty) return;
    if (!(await SubscriptionGuard.isWorkspaceCloudReady(repo))) return;
    final ws = workspaceId ?? repo.requireWorkspaceId;
    final path =
        '${_root(backendUrl, ws)}/members/${Uri.encodeComponent(uid)}.json';
    try {
      final existing = await _getJson(path);
      if (existing != null) {
        final existingRole = '${existing['role'] ?? ''}'.trim().toLowerCase();
        if (existingRole == 'owner' || !allowUpgradeFromMember) {
          return; // المالك الأول يثبت للأبد؛ لا يُعدَّل عضو إلا عند ترقية صريحة موثّقة.
        }
      }
      await _putJson(path, {
        'role': 'owner',
        'uid': uid,
        'deviceId': repo.requireDeviceId,
        'email': ownerEmail,
        'joined_at': (existing != null && existing['joined_at'] != null)
            ? existing['joined_at']
            : {'.sv': 'timestamp'},
        if (existing != null) 'upgraded_from': '${existing['role'] ?? 'member'}',
      }, timeout: const Duration(seconds: 20));
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L599', e, stackTrace: st);
      if (e is CloudJoinException ||
          RegExp(r'40[13]|permission|unauthorized|forbidden', caseSensitive: false)
              .hasMatch(e.toString())) {
        SyncDiagnostics.instance.recordPushError(
          e,
          context: 'cloud_join.ensureOwnerMembership',
        );
      }
    }
  }

  /// (401) ترحيل هوية المالك بعد ربط حساب Google: يتغيّر `auth.uid` من الهوية
  /// المجهولة للجهاز إلى الـ UID الحقيقي الناتج عن الاستبدال، فتُكتب عقدة
  /// العضوية الجديدة `workspaces/{ws}/members/{googleUid}` بدور `owner`
  /// وبيانات الجهاز، ويُمحى السجل القديم المفتاح بالهوية المجهولة — وإلا بقي
  /// المالك ممسوك الصلاحية عن مساحته فتُرفض كتاباته (دعوة، invite_index) بـ 401.
  static Future<void> migrateOwnerMembership(
    Repo repo, {
    required String backendUrl,
    required String previousUid,
    String? workspaceId,
  }) async {
    if (backendUrl.trim().isEmpty) return;
    // كتابة الهوية الجديدة أولاً: إن فشلت لا نفقد العضوية القديمة.
    await ensureOwnerMembership(
        repo, backendUrl: backendUrl, workspaceId: workspaceId);
    final uid = FirebaseAuthRest.currentUid;
    if (uid.isEmpty || previousUid.isEmpty || uid == previousUid) return;
    final ws = workspaceId ?? repo.requireWorkspaceId;
    try {
      await _delete('${_root(backendUrl, ws)}/members/'
          '${Uri.encodeComponent(previousUid)}.json');
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L623', e, stackTrace: st);
    }
  }

  /// (دفعة 53) خطاف الطرد الذاتي: يضبطه SyncEngine عند الإقلاع ليتولى
  /// المعالجة المركزية (إيقاف SSE/الدفع + تنظيف الجلسة + بث للواجهة)
  /// بدل الاكتفاء بإعادة الضبط الصامتة.

  /// 🔒 (التجربة) يرمي CloudJoinException إذا انتهت الفترة التجريبية —
  /// حارس ربط الأجهزة الجديدة (دعوة/موافقة).
  static Future<void> _ensureSubscriptionAllows(Repo repo) async {
    try {
      final st = await repo.settings();
      final url = effectiveBackendUrl(st['cloudBackendUrl']);
      if (url.isEmpty) return;
      // (إصلاح 2026-09-23) بوابة الترخيص على مساحة العمل المرتبطة فعلاً.
      final ws = await SubscriptionGuard.workspaceIdFor(repo);
      final blocked = await SubscriptionGuard.isBlocked(repo,
          backendUrl: url, workspaceId: ws);
      if (blocked) {
        throw const CloudJoinException(
            '⏳ انتهت الفترة التجريبية — ربط الأجهزة الجديدة متوقف. '
            'فعّل اشتراكك لاستئناف كل المزايا السحابية.');
      }
    } on CloudJoinException {
      rethrow;
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L648', e, stackTrace: st);
      // تعذر الفحص (شبكة) — لا نمنع؛ بوابة المزامنة الدورية تحسم لاحقاً.
    }
  }

  /// (باقة المؤسسات) عدد الأجهزة المتصلة حالياً بالمجموعة: مقترنة وغير
  /// مطرودة/ملغاة — يُعرض في عدّاد المقاعد ويُفحص قبل أي ربط جديد.
  static Future<int> connectedDevicesCount(Repo repo) async {
    final db = await repo.database;
    final rows = await db.rawQuery(
        "SELECT COUNT(*) c FROM devices WHERE is_paired = 1 "
        "AND COALESCE(revoked_at,'') = '' AND COALESCE(expelled_at,'') = ''");
    return (rows.first['c'] as int?) ?? 0;
  }

  /// (باقة المؤسسات) بوابة المقاعد: ربط جهاز جديد يتجاوز max_devices
  /// يُرفض برسالة المدير الواضحة. الجهاز المنضم مجدداً (سجله قائم) لا
  /// يستهلك مقعداً جديداً.
  /// ══ (إصلاح جذري — إغلاق ثغرة fail-open وسباق الموافقات) ══
  /// كان أي فشل شبكة أثناء قراءة subscription/roster يعيد سماحاً فورياً،
  /// فيتجاوز الحد. وأيضاً موافقتان متزامنتان على جهازين مختلفين كانتا
  /// تقرآن نفس العدد وتقبلان معاً متجاوزتين الحد.
  /// التحقق من توفر مقعد فعّال للجهاز (مالك أو عضو) قبل الانضمام أو تسجيل جهاز جديد للمالك.
  static Future<void> ensureSeatAvailableForDevice(
    Repo repo, {
    required String backendUrl,
    required String workspaceId,
    String? joiningDeviceId,
    String? joiningFingerprint,
  }) =>
      _ensureSeatAvailable(
        repo,
        backendUrl: backendUrl,
        workspaceId: workspaceId,
        joiningDeviceId: joiningDeviceId ?? '__new__',
        joiningFingerprint: joiningFingerprint,
      );

  static Future<void> _ensureSeatAvailable(
    Repo repo, {
    required String backendUrl,
    required String workspaceId,
    required String joiningDeviceId,
    String? joiningFingerprint,
  }) async {
    int? maxDevices;
    Map<String, dynamic>? rosterCloud;
    Map<String, dynamic>? invitesCloud;
    bool subscriptionRead = false;
    final rootUrl = _root(backendUrl, workspaceId);
    final checkLiveInvites = joiningDeviceId == '__new__';
    try {
      final subFuture = _getJson('$rootUrl/subscription.json');
      final rosterFuture = _getJson('$rootUrl/roster.json')
          .then<Map<String, dynamic>?>((v) => v, onError: (_) => null);
      final invitesFuture = checkLiveInvites
          ? _getJson('$rootUrl/invites.json')
              .then<Map<String, dynamic>?>((v) => v, onError: (_) => null)
          : Future<Map<String, dynamic>?>.value(null);
      final results = await Future.wait<Map<String, dynamic>?>([
        subFuture,
        rosterFuture,
        invitesFuture,
      ]);
      final rec = results[0];
      if (rec == null) return; // لا عقدة اشتراك بعد — يحفظ توافق الاختبارات السابقة.
      subscriptionRead = true;
      final v = rec['max_devices'] ?? rec['max_seats'];
      maxDevices = v is num ? v.toInt() : int.tryParse('${v ?? ''}') ?? 0;
      if (maxDevices <= 0) {
        final planType = '${rec['plan_type'] ?? ''}'.trim().toLowerCase();
        maxDevices =
            planType == 'enterprise' ? kDefaultEnterpriseSeats : 1;
      }
      // (احتساب ذري) roster السحابي هو المصدر المشترك اللحظي بين كل
      // الأجهزة — يشمل أجهزة المالك والأعضاء كافة ضمن حد الباقة الموحّد.
      if (results[1] != null) {
        rosterCloud = Map<String, dynamic>.from(results[1]!);
      }
      invitesCloud = results[2];
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L728', e, stackTrace: st);
      if (!subscriptionRead) return;
    }
    if (maxDevices == null) return;

    bool activeRow(Map d) =>
        '${d['revoked_at'] ?? ''}'.isEmpty &&
        '${d['expelled_at'] ?? ''}'.isEmpty &&
        '${d['status'] ?? ''}' != 'expelled' &&
        !_isUnpairedValue(d['is_paired']);

    final cleanJoinId = joiningDeviceId.trim();
    final cleanFp = (joiningFingerprint ?? '').trim().toLowerCase();

    // إعادة انضمام نفس الجهاز المادي (بنفس المعرّف أو نفس البصمة العتادية) تجدّد مقعده ولا تستهلك مقعداً جديداً.
    if (rosterCloud != null) {
      if (cleanJoinId.isNotEmpty && cleanJoinId != '__new__') {
        final mine = rosterCloud[cleanJoinId];
        if (mine is Map && activeRow(mine)) return;
      }
      if (cleanFp.isNotEmpty) {
        for (final entry in rosterCloud.values) {
          if (entry is! Map || !activeRow(entry)) continue;
          final rFp =
              '${entry['fingerprint'] ?? entry['hw_fingerprint'] ?? ''}'
                  .trim()
                  .toLowerCase();
          if (rFp.isNotEmpty && rFp == cleanFp) return;
        }
      }
    }
    if (cleanJoinId.isNotEmpty && cleanJoinId != '__new__') {
      final db = await repo.database;
      final existing = await db.query('devices',
          where: "id = ? AND is_paired = 1 AND COALESCE(revoked_at,'') = '' "
              "AND COALESCE(expelled_at,'') = ''",
          whereArgs: [cleanJoinId],
          limit: 1);
      if (existing.isNotEmpty) return;
    }

    int current;
    if (rosterCloud != null) {
      current = rosterCloud.values.whereType<Map>().where(activeRow).length;
    } else {
      current = await connectedDevicesCount(repo);
    }
    if (checkLiveInvites && invitesCloud != null) {
      var liveInvites = 0;
      final now = DateTime.now();
      for (final v in invitesCloud.values) {
        if (v is! Map) continue;
        final exp = DateTime.tryParse('${v['expiresAt'] ?? ''}');
        if (exp != null && now.isBefore(exp)) liveInvites++;
      }
      current += liveInvites;
    }
    if (current >= maxDevices) {
      throw CloudJoinException(
          '🪑 تم استنفاد عدد الأجهزة المسموح بها لهذه الباقة '
          '($current/$maxDevices). يرجى ترقية الاشتراك لإضافة أجهزة جديدة.');
    }
  }

  /// هل سجل هذا الجهاز في مساحة العمل المعطاة ما زال عضواً **فعّالاً**؟
  ///
  /// `/roster/{deviceId}` هو المصدر المشترك: غياب العقدة أو وجود
  /// `revoked_at`/`expelled_at` يعني انتهاء العضوية (طرد أو حلّ مجموعة)
  /// ولو ظلّ الجهاز محلياً موسوماً `member`.
  /// تعذّر القراءة (شبكة) ⇒ نعدّه غير فعّال: الأوفر ألا نحبس المستخدم
  /// خلف رفض كاذب بدل أن نتركه ينضم.
  static Future<bool> _isActiveCloudMember(
    Repo repo, {
    required String backendUrl,
    required String workspaceId,
  }) async {
    final devId = (await repo.settings())['sync.deviceId'] ?? '';
    if (devId.isEmpty) return false;
    try {
      final rec = await _getJson('${_root(backendUrl, workspaceId)}/roster/'
          '${Uri.encodeComponent(devId)}.json');
      if (rec == null || rec.isEmpty) return false;
      return '${rec['revoked_at'] ?? ''}'.trim().isEmpty &&
          '${rec['expelled_at'] ?? ''}'.trim().isEmpty;
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L812', e, stackTrace: st);
      return false;
    }
  }

  static String _root(String base, String ws) =>
      '${base.replaceAll(RegExp(r'/+$'), '')}/workspaces/${Uri.encodeComponent(ws)}';

  // ============ (الاسترداد السيادي) سجل منشئ المساحة الدائم ============

  /// يسجل creator_device_id لمساحة العمل مرة واحدة فقط — إن كانت العقدة
  /// موجودة لا تُلمس أبداً (غير قابلة للتغيير)، مهما تنقّلت الملكية.
  static Future<void> registerCreatorIfAbsent(
    Repo repo, {
    required String backendUrl,
    required String workspaceId,
    required String deviceId,
    bool forceOverwrite = false,
  }) async {
    final path = '${_root(backendUrl, workspaceId)}/creator.json';
    if (!forceOverwrite) {
      final existing = await _getJson(path);
      if (existing != null &&
          '${existing['creator_device_id'] ?? ''}'.isNotEmpty) {
        return; // مسجل مسبقاً — لا يتغير أبداً.
      }
    }
    await _putJson(path, {
      'creator_device_id': deviceId,
      'registered_at': DateTime.now().toIso8601String(),
      'immutable': true,
    }, timeout: const Duration(seconds: 20));
    // نسخة محلية للعرض السريع دون شبكة.
    try {
      await repo.setSetting('creatorDeviceId', deviceId);
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L847', e, stackTrace: st);
    }
    try {
      await reserveDevicePrefixInCloud(repo,
          backendUrl: backendUrl, workspaceId: workspaceId, deviceId: deviceId);
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L851', e, stackTrace: st);
    }
  }

  /// (PR-3+) حجز بادئة فريدة للجهاز في السحابة لمنع تصادم أرقام السندات والفواتير:
  /// العقدة: /workspaces/{ws}/device_prefixes/{prefix} = deviceId
  /// إذا كانت البادئة محجوزة لجهاز آخر يتم اختيار البادئة التالية تلقائياً (A, B, C... Z, A1, B1...).
  static Future<String> reserveDevicePrefixInCloud(
    Repo repo, {
    required String backendUrl,
    required String workspaceId,
    required String deviceId,
  }) async {
    final cleanBase = backendUrl.trim().replaceAll(RegExp(r'/+$'), '');
    final ws = workspaceId.trim();
    final devId = deviceId.trim();
    if (cleanBase.isEmpty || ws.isEmpty || devId.isEmpty) {
      return await repo.resolveDevicePrefix();
    }

    try {
      // 1. تحديد البادئة المفضلة الحالية من الإعدادات أو من معرّف الجهاز
      final currentPref = (await repo.getSetting('devicePrefix') ?? '').trim();
      final preferred = currentPref.isNotEmpty
          ? currentPref
          : await repo.resolveDevicePrefix();

      // 2. قراءة بادئات الأجهزة المحجوزة مسبقاً في المنشأة
      final prefixesUrl = '$cleanBase/workspaces/$ws/device_prefixes.json';
      final currentReservations = await _getJson(prefixesUrl) ?? {};

      // 3. هل يملك هذا الجهاز بادئة محجوزة باسمه مسبقاً؟
      for (final entry in currentReservations.entries) {
        if ('${entry.value}'.trim() == devId) {
          final existingPrefix = entry.key.trim().toUpperCase();
          if (existingPrefix.isNotEmpty) {
            await repo.setSetting('devicePrefix', existingPrefix);
            return existingPrefix;
          }
        }
      }

      // 4. توليد قائمة بالبادئات المرشحة (Preferred, A..Z, A1..Z9)
      final candidates = <String>[];
      if (preferred.isNotEmpty && !candidates.contains(preferred.toUpperCase())) {
        candidates.add(preferred.toUpperCase());
      }
      for (int i = 0; i < 26; i++) {
        final letter = String.fromCharCode(65 + i);
        if (!candidates.contains(letter)) candidates.add(letter);
      }
      for (int n = 1; n <= 9; n++) {
        for (int i = 0; i < 26; i++) {
          final code = '${String.fromCharCode(65 + i)}$n';
          if (!candidates.contains(code)) candidates.add(code);
        }
      }

      // 5. العثور على أول بادئة شاغرة وحجزها ذرياً
      String chosenPrefix = preferred;
      for (final cand in candidates) {
        final holder = currentReservations[cand];
        if (holder == null || '$holder'.trim().isEmpty || '$holder'.trim() == devId) {
          chosenPrefix = cand;
          break;
        }
      }

      final singlePrefixUrl = '$cleanBase/workspaces/$ws/device_prefixes/${Uri.encodeComponent(chosenPrefix)}.json';
      await _putJson(singlePrefixUrl, devId, timeout: const Duration(seconds: 15));
      await repo.setSetting('devicePrefix', chosenPrefix);
      return chosenPrefix;
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L922', e, stackTrace: st);
      // شبكة غير متصلة أو خطأ سحابي: الاعتماد على الاشتقاق المحلي الآمن
      return await repo.resolveDevicePrefix();
    }
  }

  /// عند انتقال الإدارة بالبريد لجهاز جديد: يتم خفض أي جهاز مدير سابق في السجل السحابي
  /// (roster) إلى دور «وكيل» (agent) مع نزع is_owner عنه ليبقى المدير الفعال واحداً فقط.
  /// يستثنى من التخفيض أي جهاز يتبع نفس حساب المالك الحالي (نفس الـ uid أو البريد).
  static Future<void> demotePreviousOwnersInCloud(
    Repo repo, {
    required String backendUrl,
    required String workspaceId,
    required String currentOwnerDeviceId,
  }) async {
    try {
      final root = _root(backendUrl, workspaceId);
      final st = await repo.settings();
      final myEmail = (st['account.email'] ??
              st['email'] ??
              st['account.lastOwnerEmail'] ??
              '')
          .trim()
          .toLowerCase();
      final myUid =
          (st['account.uid'] ?? st['account.lastOwnerUid'] ?? '').trim();

      final results = await Future.wait<Map<String, dynamic>?>([
        _getJson('$root/roster.json'),
        _getJson('$root/devices.json').catchError((_) => null),
        _getJson('$root/meta.json').catchError((_) => null),
      ]);
      final roster = results[0];
      if (roster == null || roster.isEmpty) return;
      final cloudDevices = results[1] ?? const <String, dynamic>{};
      final meta = results[2] ?? const <String, dynamic>{};
      final metaOwnerEmail =
          '${meta['owner_email'] ?? meta['email'] ?? ''}'.trim().toLowerCase();
      final metaOwnerUid =
          '${meta['owner_uid'] ?? meta['owner_google_id'] ?? ''}'.trim();

      // إذا كان المستخدم الحالي هو نفسه مالك المنشأة المسجل في meta السحابي،
      // فإن أجهزته الأخرى المسجلة كمالك تتبع نفس الحساب ولا يجوز تخفيضها.
      final isSameAsWorkspaceMetaOwner = (myUid.isNotEmpty &&
              metaOwnerUid.isNotEmpty &&
              myUid == metaOwnerUid) ||
          (myEmail.isNotEmpty &&
              metaOwnerEmail.isNotEmpty &&
              myEmail == metaOwnerEmail);
      if (isSameAsWorkspaceMetaOwner) {
        return;
      }

      final now = DateTime.now().toIso8601String();
      for (final e in roster.entries) {
        final devId = Uri.decodeComponent(e.key);
        if (devId.isEmpty || devId == currentOwnerDeviceId) continue;
        final val = e.value;
        if (val is! Map) continue;
        final devMeta = cloudDevices[devId];
        final devEmail = '${val['owner_email'] ?? val['email'] ?? (devMeta is Map ? devMeta['email'] : '') ?? ''}'
            .trim()
            .toLowerCase();
        final devUid = '${val['owner_uid'] ?? val['uid'] ?? (devMeta is Map ? devMeta['owner_uid'] : '') ?? ''}'
            .trim();
        final sameOwnerAccount = (myUid.isNotEmpty &&
                devUid.isNotEmpty &&
                myUid == devUid) ||
            (myEmail.isNotEmpty &&
                devEmail.isNotEmpty &&
                myEmail == devEmail);
        if (sameOwnerAccount) continue;

        final wasOwner = val['is_owner'] == 1 ||
            val['is_owner'] == true ||
            '${val['is_owner'] ?? 0}' == '1' ||
            '${val['user_role'] ?? ''}' == 'admin';
        if (wasOwner) {
          final updated = Map<String, Object?>.from(val);
          updated['is_owner'] = 0;
          updated['user_role'] = 'agent';
          updated['role'] = 'agent';
          updated['is_paired'] = 1;
          updated['revoked_at'] = '';
          updated['expelled_at'] = '';
          updated['updated_at'] = now;
          try {
            await _putJson(
              '$root/roster/${Uri.encodeComponent(devId)}.json',
              updated,
              timeout: const Duration(seconds: 15),
            );
          } catch (e, st) {
            DiagnosticLogger.instance.recordError('cloud_join.L1014', e, stackTrace: st);
          }
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L1017', e, stackTrace: st);
    }
  }

  /// يجلب معرف جهاز منشئ المساحة من السحابة (أو '' إن لم يسجل بعد).
  static Future<String> fetchCreatorDeviceId({
    required String backendUrl,
    required String workspaceId,
  }) async {
    final rec =
        await _getJson('${_root(backendUrl, workspaceId)}/creator.json');
    return '${rec?['creator_device_id'] ?? ''}';
  }

  /// (أ-2) محو فهرسي الدعوة (PIN + توكن) بعد استهلاكها أو انتهائها —
  /// ينظّف المسار الأساسي تحت `workspaces/_invite_index/invites` والجذر التراثي.
  /// يطبّع رمز الدعوة أو PIN (يحوّل الأرقام العربية/الفارسية إلى لاتينية،
  /// ويزيل المسافات والشرطات العارضة وعلامات الاتجاه الخفية).
  static String normalizeInviteCode(String raw) {
    if (raw.isEmpty) return '';
    final buf = StringBuffer();
    for (final rune in raw.runes) {
      if (rune >= 0x0660 && rune <= 0x0669) {
        buf.writeCharCode(0x30 + (rune - 0x0660));
      } else if (rune >= 0x06F0 && rune <= 0x06F9) {
        buf.writeCharCode(0x30 + (rune - 0x06F0));
      } else if (rune == 0x200E ||
          rune == 0x200F ||
          rune == 0x200B ||
          rune == 0x200C ||
          rune == 0x200D ||
          rune == 0xFEFF) {
        // محارف اتجاه خفية — تُهمل
      } else {
        buf.writeCharCode(rune);
      }
    }
    var cleaned = buf.toString().trim().toUpperCase();
    final stripped = cleaned.replaceAll(RegExp(r'[\s\-_]+'), '');
    if (stripped.isNotEmpty) {
      cleaned = stripped;
    }
    return cleaned;
  }

  /// يحلّل تاريخ انتهاء الدعوة مع مراعاة فروق المناطق الزمنية بين جهاز المدير وجهاز العضو.
  static DateTime? _parseInviteExpiry(Map<String, dynamic> rec) {
    final rawExp = '${rec['expiresAt'] ?? ''}'.trim();
    if (rawExp.isEmpty) return null;
    final parsed = DateTime.tryParse(rawExp);
    if (parsed == null) return null;
    if (rawExp.endsWith('Z') ||
        rawExp.endsWith('z') ||
        RegExp(r'[+\-]\d{2}:?\d{2}$').hasMatch(rawExp)) {
      return parsed.toLocal();
    }
    final tzMin = rec['tzOffsetMin'];
    if (tzMin is num) {
      final localOffsetMin = DateTime.now().timeZoneOffset.inMinutes;
      final diffMin = localOffsetMin - tzMin.toInt();
      if (diffMin != 0) {
        return parsed.add(Duration(minutes: diffMin));
      }
    }
    return parsed;
  }

  /// يتحقق مما إذا كانت الدعوة لا تزال سارية المفعول، مع تسامح دقيقتين فقط لفروق
  /// ضبط الساعة بعد معالجة فارق التوقيت في `_parseInviteExpiry`.
  static bool _isInviteLive(Map<String, dynamic> rec) {
    final exp = _parseInviteExpiry(rec);
    if (exp == null) return false;
    final now = DateTime.now();
    if (now.isBefore(exp)) return true;
    final rawCreated = '${rec['createdAt'] ?? ''}'.trim();
    if (rawCreated.isNotEmpty && rec['tzOffsetMin'] == null) {
      final created = DateTime.tryParse(rawCreated);
      if (created != null &&
          exp.difference(created) >= const Duration(minutes: 10)) {
        final createdDiffMin = now.difference(created).inMinutes;
        if (createdDiffMin.abs() >= 45 && createdDiffMin.abs() <= 720) {
          final roundedHours = (createdDiffMin / 60).round();
          final shiftedCreated = created.add(Duration(hours: roundedHours));
          if (now.difference(shiftedCreated).inMinutes.abs() <= 20) {
            final adjustedExp = exp.add(Duration(hours: roundedHours));
            if (now.isBefore(adjustedExp)) {
              return true;
            }
          }
        }
      }
    }
    return false;
  }

  static bool _isInviteExpired(Map<String, dynamic> rec) =>
      !_isInviteLive(rec);

  static Future<void> _purgeInviteIndex(String base,
      {String pin = '', String token = ''}) async {
    final cleanPin = normalizeInviteCode(pin);
    final cleanTok = normalizeInviteCode(token);
    for (final key in [
      if (cleanPin.isNotEmpty) _invitePinKey(cleanPin),
      if (cleanTok.isNotEmpty) _inviteTokenKey(cleanTok),
    ]) {
      await _delete(_workspaceInviteIndexPath(base, key));
      await _delete(_inviteIndexPath(base, key), refreshOnReject: false);
    }
  }

  static Future<Map<String, dynamic>?> _readInviteIndex(
    String base,
    String key,
  ) async {
    CloudJoinException? primaryErr;
    final primaryFuture = _getJson(_workspaceInviteIndexPath(base, key))
        .then<Map<String, dynamic>?>(
          (v) => v,
          onError: (Object e) {
            if (e is CloudJoinException) primaryErr = e;
            return null;
          },
        );
    final legacyFuture = _getJson(
      _inviteIndexPath(base, key),
      refreshOnReject: false,
    ).then<Map<String, dynamic>?>((v) => v, onError: (_) => null);
    final results = await Future.wait<Map<String, dynamic>?>([
      primaryFuture,
      legacyFuture,
    ]);
    if (results[0] != null) return results[0];
    if (results[1] != null) return results[1];
    if (primaryErr != null) throw primaryErr!;
    return null;
  }

  static Future<void> _writeInviteIndex(
    String base,
    String key,
    Object body, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    CloudJoinException? primaryErr;
    var primaryOk = false;
    try {
      await _putJson(
        _workspaceInviteIndexPath(base, key),
        body,
        timeout: timeout,
      );
      primaryOk = true;
    } on CloudJoinException catch (e) {
      primaryErr = e;
    }
    if (primaryOk) {
      // الفهرس التراثي يُحدَّث في الخلفية لعدم تأخير توليد رمز الدعوة.
      unawaited(
        _putJson(
          _inviteIndexPath(base, key),
          body,
          timeout: timeout,
          refreshOnReject: false,
        ).catchError((_) {}),
      );
      return;
    }
    try {
      await _putJson(
        _inviteIndexPath(base, key),
        body,
        timeout: timeout,
        refreshOnReject: false,
      );
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L1191', e, stackTrace: st);
      if (primaryErr != null) {
        throw primaryErr;
      }
    }
  }

  /// يضمن وجود توكن صالح قبل أي طلب — يحل مشكلة 401 بعد تشديد Rules.
  /// كان الكود القديم يستخدم cachedIdToken فقط، فإن كان null يرسل بدون
  /// ?auth فيفشل بـ 401 لأن القواعد الآن auth != null.
  static Future<String?> _ensureToken([String? overrideToken]) async {
    if (overrideToken != null && overrideToken.isNotEmpty) return overrideToken;
    var t = FirebaseAuthRest.cachedIdToken;
    if (t != null && t.isNotEmpty) return t;
    // محاولة إنشاء/تجديد هوية مجهولة تلقائياً
    try {
      t = await FirebaseAuthRest.cloudIdToken();
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L1208', e, stackTrace: st);
    }
    return t;
  }

  /// (3.98.56) اسم العقدة السحابية الأخير من الرابط — لتسمية سبب الرفض
  /// بدقة («عند "invite_index"») بلا كشف الرابط الكامل أو أي سر.
  static String _nodeName(String url) {
    try {
      final clean = Uri.parse(url).path.replaceAll(RegExp(r'/+$'), '');
      final parts = clean
          .split('/')
          .where((p) => p.isNotEmpty && !p.endsWith('.json'))
          .toList();
      return parts.isEmpty ? '' : parts.last;
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L1222', e, stackTrace: st);
      return '';
    }
  }

  /// (3.98.56) توكن إلزامي لعمليات الكتابة الحسّاسة (دعوة/فهرس/عضوية).
  ///
  /// كان غياب التوكن يمرّ صامتاً إلى الطلب، فيرد RTDB بـ 401/403 ويُترجم
  /// الخطأ إلى «ليس لديك الصلاحية… راجع مدير النظام» — على جهاز المالك نفسه.
  /// الآن نفشل قبل الشبكة برسالة تشخيصية صحيحة تُخبره أن الهوية السحابية
  /// غير فعّالة (لا أن صلاحياته ناقصة).
  static Future<String> _requireToken({String action = 'العملية'}) async {
    var t = await _ensureToken();
    if (t == null || t.isEmpty) {
      // محاولة أخيرة: تجديد قسري يعيد ضبط تبريد مزوّد الهوية ويعيد إنشاء
      // الهوية المجهولة/الحساب إن انتهت. بلا هذه المحاولة كان انتهاء
      // التوكن يعني طلباً بلا `?auth` ⇒ 401 ⇒ «راجع مدير النظام» زوراً.
      try {
        t = await FirebaseAuthRest.forceRefreshToken();
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('cloud_join.L1241', e, stackTrace: st);
      }
    }
    if (t == null || t.isEmpty) {
      throw CloudJoinException(
          'تعذّر $action: لا توجد هوية سحابية فعّالة على هذا الجهاز. '
          'اتصل بالإنترنت وسجّل الدخول بحساب Google من الإعدادات ← '
          'حساب المؤسسة، ثم أعد المحاولة.');
    }
    return t;
  }

  /// (3.98.59) رسالة موحّدة لرفض السحابة، تُفرّق بين انتهاء التوكن (401)
  /// ورفض قواعد RTDB (403 أو 401 مع "Permission denied").
  static String _cloudRejectedMessage(
    int code, {
    String? node,
    String? responseBody,
  }) {
    final where = (node == null || node.isEmpty) ? '' : ' عند "$node"';
    final bodyLower = (responseBody ?? '').toLowerCase();
    final isRuleDenial =
        code == 403 || (code == 401 && bodyLower.contains('permission denied'));
    if (isRuleDenial) {
      return 'رفضت السحابة الوصول$where (HTTP $code). هذا ليس نقصاً في '
          'صلاحيتك كمالك ولا يعني بالضرورة انتهاء تسجيل الدخول — الأرجح أن '
          'قواعد Firebase Realtime Database تمنع العملية على هذا المسار '
          'أو لم تُنشر بعد، أو أن هوية الجهاز لم تُربط بالمنشأة.';
    }
    return 'انتهت صلاحية هوية هذا الجهاز على السحابة$where (HTTP 401). '
        'سجّل الدخول بحساب Google من الإعدادات ← حساب المؤسسة ثم أعد المحاولة.';
  }

  /// (401) توقيع أي طلب إلى RTDB بـ `?auth=` — القواعد تشترط `auth != null`.
  static Uri _authedUrl(String url, [String? overrideToken]) {
    final token = overrideToken;
    final uri = Uri.parse(url);
    if (token == null || token.isEmpty) return uri;
    final q = Map<String, String>.from(uri.queryParameters)..['auth'] = token;
    return uri.replace(queryParameters: q);
  }

  static Future<Map<String, dynamic>?> getJson(String url) => _getJson(url);

  static Future<void> deleteNode(String url) => _delete(url);

  static Future<void> patchJson(String url, Map<String, dynamic> body,
          {Duration timeout = const Duration(seconds: 20)}) =>
      _patchJson(url, body, timeout: timeout);

  static Future<void> publishRoster(Repo repo) async {
    final st = await repo.settings();
    final url = effectiveBackendUrl(st['cloudBackendUrl']);
    final ws = repo.requireWorkspaceId;
    if (url.isEmpty || ws.isEmpty || ws == 'default') return;
    final db = await repo.database;
    await syncRoster(repo, db, backendUrl: url, workspaceId: ws);
  }

  static Future<void> refreshJoinSnapshot(Repo repo) async {
    final st = await repo.settings();
    final url = effectiveBackendUrl(st['cloudBackendUrl']);
    final ws = repo.requireWorkspaceId;
    if (url.isEmpty || ws.isEmpty || ws == 'default') return;
    final ourId = await ensureDeviceId(repo);
    final snap = await buildWorkspaceSnapshot(repo, hostDeviceId: ourId);
    final snapTs = DateTime.now().millisecondsSinceEpoch;
    final checksum = SnapshotApply.computeSnapshotChecksum(snap);
    final counts = SnapshotApply.computeTableCounts(snap);
    final root = _root(url, ws);
    await _putJson(
      '$root/joinSnapshot.json',
      {
        'schemaVersion': AppDatabase.schemaVersion,
        'createdAt': DateTime.now().toIso8601String(),
        'hostDeviceId': ourId,
        'compacted_through_ts': snapTs,
        'serverWatermarkMs': {'.sv': 'timestamp'},
        'checksum': checksum,
        'counts': counts,
        'data': snap,
      },
      timeout: const Duration(seconds: 25),
    );
    final db = await repo.database;
    if (db.isOpen) {
      await db.insert(
        'sync_meta',
        {
          'key': 'snapshotThroughTs:$ws',
          'value': '$snapTs',
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }
  }

  /// يطهّر مفاتيح الـ Map من الأحرف المحظورة في Firebase RTDB (`.` `$` `#` `[` `]` `/`)
  /// مع الحفاظ على ختم الخادم الذري `{'.sv': 'timestamp'}` كما هو، لمنع رفض HTTP 400
  /// (`Invalid data; couldn't parse key`).
  static Object? _sanitizeRtdbValue(Object? value) {
    if (value is Map) {
      if (value.length == 1 && value.containsKey('.sv')) {
        return value;
      }
      final out = <String, Object?>{};
      for (final entry in value.entries) {
        final rawKey = '${entry.key}';
        if (rawKey.isEmpty) continue;
        final safeKey = rawKey == '.sv'
            ? rawKey
            : rawKey.replaceAll(RegExp(r'[.$#\[\]/]'), '_');
        if (safeKey.isEmpty) continue;
        out[safeKey] = _sanitizeRtdbValue(entry.value);
      }
      return out;
    }
    if (value is List) {
      return [for (final item in value) _sanitizeRtdbValue(item)];
    }
    return value;
  }

  /// هل يمثل الرد رفض صلاحية من قواعد RTDB (`Permission denied`) مع وجود توكن صالح،
  /// وليس انتهاء صلاحية التوكن؟ في هذه الحالة لا نصفّر التوكن الحي في الذاكرة.
  static bool _shouldRefreshTokenOnReject(int statusCode, String responseBody) {
    if (statusCode != 401 && statusCode != 403) return false;
    final lower = responseBody.toLowerCase();
    final isRuleDenial = statusCode == 403 ||
        (lower.contains('permission denied') &&
            !lower.contains('expired') &&
            !lower.contains('invalid') &&
            !lower.contains('revoked'));
    if (isRuleDenial && FirebaseAuthRest.cachedIdToken != null) {
      return false;
    }
    return true;
  }

  static Future<Map<String, dynamic>?> _getJson(
    String url, {
    bool refreshOnReject = true,
  }) async {
    var token = await _ensureToken();
    var uri = _authedUrl(url, token);
    var res = await _client.get(uri).timeout(const Duration(seconds: 30));
    if (refreshOnReject &&
        _shouldRefreshTokenOnReject(res.statusCode, res.body)) {
      final fresh = await FirebaseAuthRest.forceRefreshToken();
      if (fresh != null && fresh.isNotEmpty) {
        token = fresh;
        res = await _client
            .get(_authedUrl(url, fresh))
            .timeout(const Duration(seconds: 30));
      }
    }
    if (res.statusCode == 401 || res.statusCode == 403) {
      throw CloudJoinException(
        _cloudRejectedMessage(
          res.statusCode,
          node: _nodeName(url),
          responseBody: res.body,
        ),
        statusCode: res.statusCode,
      );
    }
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw CloudJoinException(
        'تعذّر الاتصال بالسحابة (HTTP ${res.statusCode})',
        statusCode: res.statusCode,
      );
    }
    final t = res.body.trim();
    if (t.isEmpty || t == 'null') return null;
    final d = jsonDecode(t);
    return d is Map ? Map<String, dynamic>.from(d) : null;
  }

  static Future<void> _putJson(
    String url,
    Object body, {
    Duration timeout = const Duration(seconds: 60),
    bool refreshOnReject = true,
    String? overrideToken,
  }) async {
    final safeBody = _sanitizeRtdbValue(body) ?? body;
    final encodedBody = jsonEncode(safeBody);
    var token = await _ensureToken(overrideToken);
    var uri = _authedUrl(url, token);
    var res = await _client
        .put(uri,
            headers: {'Content-Type': 'application/json'},
            body: encodedBody)
        .timeout(timeout);
    if (refreshOnReject &&
        _shouldRefreshTokenOnReject(res.statusCode, res.body)) {
      final fresh = await FirebaseAuthRest.forceRefreshToken();
      if (fresh != null && fresh.isNotEmpty) {
        res = await _client
            .put(_authedUrl(url, fresh),
                headers: {'Content-Type': 'application/json'},
                body: encodedBody)
            .timeout(timeout);
      }
    }
    if (res.statusCode == 401 || res.statusCode == 403) {
      throw CloudJoinException(_cloudRejectedMessage(
        res.statusCode,
        node: _nodeName(url),
        responseBody: res.body,
      ));
    }
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw CloudJoinException('فشل الرفع إلى السحابة (HTTP ${res.statusCode})');
    }
  }

  /// (PR-6) ترقيع موثّق لعقدة سحابية — يحدّث المفاتيح المعطاة فقط دون مسح
  /// بقية حقول العقدة (REST PATCH)، مع تجديد التوكن عند 401/403. فشل
  /// الترقيع لا يرمي: الاستدعاءات كلها best-effort ومغلَّفة بـ try/catch.
  static Future<void> _patchJson(String url, Map<String, dynamic> body,
      {Duration timeout = const Duration(seconds: 20)}) async {
    try {
      final safeBody = _sanitizeRtdbValue(body) ?? body;
      final encodedBody = jsonEncode(safeBody);
      var token = await _ensureToken();
      var res = await _client
          .patch(_authedUrl(url, token),
              headers: {'Content-Type': 'application/json'},
              body: encodedBody)
          .timeout(timeout);
      if (_shouldRefreshTokenOnReject(res.statusCode, res.body)) {
        final fresh = await FirebaseAuthRest.forceRefreshToken();
        if (fresh != null && fresh.isNotEmpty) {
          res = await _client
              .patch(_authedUrl(url, fresh),
                  headers: {'Content-Type': 'application/json'},
                  body: encodedBody)
              .timeout(timeout);
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L1481', e, stackTrace: st);
    }
  }

  /// فحص خفيف لوجود عقدة عبر `?shallow=true` دون تنزيل محتواها الكامل.
  static Future<bool> _existsShallow(String url) async {
    try {
      final sep = url.contains('?') ? '&' : '?';
      final shallowUrl = url.contains('shallow=') ? url : '$url${sep}shallow=true';
      var token = await _ensureToken();
      var res = await _client
          .get(_authedUrl(shallowUrl, token))
          .timeout(const Duration(seconds: 15));
      if (_shouldRefreshTokenOnReject(res.statusCode, res.body)) {
        final fresh = await FirebaseAuthRest.forceRefreshToken();
        if (fresh != null && fresh.isNotEmpty) {
          res = await _client
              .get(_authedUrl(shallowUrl, fresh))
              .timeout(const Duration(seconds: 15));
        }
      }
      if (res.statusCode < 200 || res.statusCode >= 300) return false;
      final t = res.body.trim();
      return t.isNotEmpty && t != 'null' && t != 'false';
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L1504', e, stackTrace: st);
      return false;
    }
  }

  /// تنفيذ REST PATCH متعدد المسارات مع التحقق من نجاح HTTP 2xx (يُستخدم للحذف الدفعي بـ null).
  static Future<bool> _patchJsonChecked(
    String url,
    Map<String, dynamic> body, {
    Duration timeout = const Duration(seconds: 25),
    bool refreshOnReject = true,
  }) async {
    if (body.isEmpty) return true;
    try {
      final safeBody = _sanitizeRtdbValue(body) ?? body;
      final encodedBody = jsonEncode(safeBody);
      var token = await _ensureToken();
      var res = await _client
          .patch(
            _authedUrl(url, token),
            headers: {'Content-Type': 'application/json'},
            body: encodedBody,
          )
          .timeout(timeout);
      if (refreshOnReject &&
          _shouldRefreshTokenOnReject(res.statusCode, res.body)) {
        final fresh = await FirebaseAuthRest.forceRefreshToken();
        if (fresh != null && fresh.isNotEmpty) {
          res = await _client
              .patch(
                _authedUrl(url, fresh),
                headers: {'Content-Type': 'application/json'},
                body: encodedBody,
              )
              .timeout(timeout);
        }
      }
      return res.statusCode >= 200 && res.statusCode < 300;
    } catch (e) {
      debugPrint('CloudJoin._patchJsonChecked warning ($url): $e');
      return false;
    }
  }

  /// استخلاص وقت الخادم بالملي ثانية مع دعم server_time و server_ts معاً.
  static int _extractOpServerMs(Map v) {
    final st = parseSyncMs(v['server_time']);
    if (st > 0) return st;
    return parseSyncMs(v['server_ts']);
  }

  /// (PR-6) الدفع الذري لاسم جهاز إلى فهرس الأجهزة السحابي (`/devices/{id}`)
  /// — البديل عن حمل الاسم في النبض الدوري: يُستدعى عند إعادة التسمية فقط
  /// (ذاتية من العضو أو من المدير). `includeSubscription` يحدّث اسم عقدة
  /// اشتراك المدير (`subscription.json`) كذلك.
  static Future<void> pushDeviceNameIndex({
    required String backendUrl,
    required String workspaceId,
    required String deviceId,
    required String name,
    bool includeSubscription = false,
  }) async {
    final n = name.trim();
    if (n.isEmpty) return;
    final root = _root(backendUrl, workspaceId);
    final enc = Uri.encodeComponent(deviceId);
    final nowUtc = DateTime.now().toUtc().toIso8601String();
    try {
      await _patchJson('$root/devices/$enc.json', {
        'name': n,
        'device_name': n,
        'deviceName': n,
        'updated_at': nowUtc,
      });
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L1578', e, stackTrace: st);
    }
    if (includeSubscription) {
      try {
        await _patchJson('$root/subscription.json', {
          'name': n,
          'device_name': n,
          'deviceName': n,
          'updated_at': nowUtc,
        });
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('cloud_join.L1587', e, stackTrace: st);
      }
    }
  }

  static Future<void> _delete(
    String url, {
    bool refreshOnReject = true,
  }) async {
    try {
      var token = await _ensureToken();
      var uri = _authedUrl(url, token);
      var res = await _client.delete(uri).timeout(const Duration(seconds: 20));
      if (refreshOnReject &&
          _shouldRefreshTokenOnReject(res.statusCode, res.body)) {
        final fresh = await FirebaseAuthRest.forceRefreshToken();
        if (fresh != null) {
          await _client
              .delete(_authedUrl(url, fresh))
              .timeout(const Duration(seconds: 20));
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L1608', e, stackTrace: st);
    }
  }

  /// حذف حتمي: يفشل بصوت عالٍ إن لم يتأكد الحذف من الخادم
  static Future<void> _deleteStrict(String url) async {
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        var token = await _ensureToken();
        final res = await _client
            .delete(_authedUrl(url, token))
            .timeout(const Duration(seconds: 20));
        if (res.statusCode >= 200 && res.statusCode < 300) return;
        if (res.statusCode == 401 || res.statusCode == 403) {
          final fresh = await FirebaseAuthRest.forceRefreshToken();
          if (fresh != null) {
            final r2 = await _client
                .delete(_authedUrl(url, fresh))
                .timeout(const Duration(seconds: 20));
            if (r2.statusCode >= 200 && r2.statusCode < 300) return;
          }
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('cloud_join.L1629', e, stackTrace: st);
      }
    }
    throw const CloudJoinException(
        'تعذّر إبطال رمز الدعوة على السحابة — أُلغي الانضمام حفاظاً على الأمان. '
        'تحقق من الاتصال وأعد المحاولة بدعوة جديدة.');
  }

  static void _validateHttps(String url) {
    final u = Uri.tryParse(url.trim());
    if (u == null || !u.hasScheme || !u.isScheme('https')) {
      throw const CloudJoinException(
          'رابط قاعدة البيانات يجب أن يبدأ بـ https://');
    }
  }

  /// يستخرج إصدار التطبيق من حمولة الجهاز السحابية بترتيب البدائل القياسي.
  static String extractDeviceAppVersion(Map<Object?, Object?> raw) {
    for (final key in const [
      'app_version',
      'installed_version',
      'installedVersion',
      'appVersion',
    ]) {
      final v = '${raw[key] ?? ''}'.trim();
      if (v.isNotEmpty) return v;
    }
    return '';
  }

  /// يستخرج منصة الجهاز من حمولة السحابة مع قراءة `model` كبديل إن غابت `platform`.
  static String extractDevicePlatform(Map<Object?, Object?> raw) {
    for (final key in const ['platform', 'model']) {
      final v = '${raw[key] ?? ''}'.trim();
      if (v.isNotEmpty) return v;
    }
    return '';
  }

  static const Set<String> _dbDeviceColumns = {
    'id',
    'workspace_id',
    'name',
    'platform',
    'app_version',
    'last_seen_at',
    'last_sync_at',
    'pair_token',
    'pair_token_exp',
    'auth_secret',
    'revoked_at',
    'expelled_at',
    'user_id',
    'paired_by',
    'is_paired',
    'is_owner',
    'created_at',
    'updated_at',
  };

  /// سجل جهاز بصيغة آمنة للرفع (بلا أسرار ولا رموز اقتران).
  static Map<String, Object?> _safeDeviceRow(Map<String, Object?> d) {
    final m = Map<String, Object?>.from(d);
    m['auth_secret'] = '';
    m['pair_token'] = '';
    m['pair_token_exp'] = '';
    // (دفعة 58) أعمدة LAN أُسقطت من المخطط — صفوف roster من إصدارات
    // أقدم قد تحملها فتفشل الإدراج/التحديث.
    m.remove('ip_address');
    m.remove('port');
    return m;
  }

  /// يستخرج الطابع الزمني بالملي ثانية من أي حقل سحابي أو محلي (int أو num أو نص رقمي أو ISO-8601).
  static int parseSyncMs(Object? v) {
    if (v is int && v > 0) return v;
    if (v is num && v > 0) return v.toInt();
    if (v is String) {
      final s = v.trim();
      if (s.isEmpty) return 0;
      final asInt = int.tryParse(s);
      if (asInt != null && asInt > 0) return asInt;
      final dt = DateTime.tryParse(s);
      if (dt != null) return dt.millisecondsSinceEpoch;
    }
    return 0;
  }

  /// استخراج طابع خط الأساس السحابي (`serverWatermarkMs` ← `compacted_through_ts` ← `updatedAt`).
  /// يقرأ القيمة الرقمية من RTDB ويتجاهل كائن `{'.sv': 'timestamp'}` غير المحوّل في الاختبارات المحلية.
  static int extractSnapshotWatermarkMs(Map<dynamic, dynamic>? snapRec) {
    if (snapRec == null) return 0;
    for (final raw in [
      snapRec['serverWatermarkMs'],
      snapRec['compacted_through_ts'],
      snapRec['updatedAt'],
    ]) {
      final ms = parseSyncMs(raw);
      if (ms > 0) return ms;
    }
    return 0;
  }

  /// يستخرج أحدث طابع زمني بالملي ثانية من سجل طرد أو حظر سحابي (بغض النظر عن اسم المفتاح).
  /// يستخرج طابع زمن الطرد/الحظر بالاعتماد أولاً على ختم الخادم (`server_ts` /
  /// `server_time`) لمنع تلاعب ساعة الجهاز أو انحرافها؛ ولا يرجع إلى الطوابع
  /// المحلية إلا عند غياب ختم خادم صالح.
  static int extractEvictionTimeMs(Map<dynamic, dynamic> map) {
    final serverCandidates = <Object?>[
      map['server_ts'],
      map['server_time'],
    ];
    var serverBest = 0;
    for (final raw in serverCandidates) {
      final ms = parseSyncMs(raw);
      if (ms > serverBest) serverBest = ms;
    }
    if (serverBest > 0) return serverBest;

    final localCandidates = <Object?>[
      map['evictedAtMs'],
      map['revokedAtMs'],
      map['timestamp'],
      map['ejected_at'],
      map['evictedAt'],
      map['ejectedAt'],
      map['expelled_at'],
      map['revoked_at'],
      map['updated_at'],
    ];
    var localBest = 0;
    for (final raw in localCandidates) {
      final ms = parseSyncMs(raw);
      if (ms > localBest) localBest = ms;
    }
    return localBest;
  }

  /// يبني حمولة اعتماد طلب المغادرة مع ضمان الحفاظ على `uid` و`kind: 'leave'`
  /// وختم الخادم الذري.
  @visibleForTesting
  static Map<String, dynamic> buildApprovedLeavePayload(
    Map<dynamic, dynamic>? existingReq, {
    required String deviceId,
    String fallbackUid = '',
    required String approvedAtIso,
  }) {
    final out = <String, dynamic>{
      if (existingReq != null)
        for (final e in existingReq.entries) '${e.key}': e.value,
    };
    final existingUid = '${out['uid'] ?? ''}'.trim();
    final fbUid = fallbackUid.trim();
    if (existingUid.isEmpty && fbUid.isNotEmpty && !fbUid.startsWith('email:')) {
      out['uid'] = fbUid;
    }
    out['deviceId'] = '${out['deviceId'] ?? deviceId}'.trim().isEmpty
        ? deviceId
        : '${out['deviceId'] ?? deviceId}'.trim();
    out['kind'] = 'leave';
    out['status'] = 'approved';
    out['approvedAt'] = approvedAtIso;
    out['server_ts'] = {'.sv': 'timestamp'};
    return out;
  }

  /// يدمج حمولة شاهد الطرد مع الحفاظ دائماً على أي `uid` غير فارغ سابقاً حتى
  /// لا يُمسح عند إعادة البث أو الحذف اللاحق لسجل العضو.
  @visibleForTesting
  static Map<String, dynamic> mergeEvictionPayload({
    required String deviceId,
    String targetUid = '',
    Map<dynamic, dynamic>? existingEviction,
    required String reason,
    required int nowMs,
    required String nowIso,
  }) {
    final existingUid = '${existingEviction?['uid'] ?? ''}'.trim();
    final candidateUid = targetUid.trim();
    final effectiveUid = (candidateUid.isNotEmpty && !candidateUid.startsWith('email:'))
        ? candidateUid
        : (existingUid.isNotEmpty && !existingUid.startsWith('email:')
            ? existingUid
            : '');
    final cleanReason = reason.trim();
    return <String, dynamic>{
      'deviceId': deviceId,
      if (effectiveUid.isNotEmpty) 'uid': effectiveUid,
      'status': 'expelled',
      'ack_by_member': false,
      'evictedAt': nowIso,
      'evictedAtMs': nowMs,
      'expelled_at': nowIso,
      'revoked_at': nowIso,
      'server_ts': {'.sv': 'timestamp'},
      'reason': cleanReason.isEmpty ? 'expelled_by_manager' : cleanReason,
    };
  }

  /// يفحص بأمان هل قيمة `is_paired` تمثل فك الاقتران (0 أو false) دون خطأ تحويل أنواع.
  static bool _isUnpairedValue(Object? v) {
    if (v == null) return false;
    if (v is bool) return !v;
    if (v is num) return v.toInt() == 0;
    final s = '$v'.trim().toLowerCase();
    return s == '0' || s == 'false';
  }

  /// تنقية وتجهيز صف جهاز وارد من السحابة قبل إدراجه/تحديثه في جدول `devices` المحلي:
  /// 1) يقتصر على الأعمدة الفعلية لجدول `devices` فقط (يستبعد حقول السحابة كـ fingerprint وemail وlast_seen).
  /// 2) يضمن وجود سجل المنشأة الأب في جدول `workspaces` أولاً لمنع خطأ قيد المفتاح الأجنبي (Code 787).
  /// 3) يتحقق من وجود `user_id` محلياً في جدول `users` أو يضبطه على null إذا لم يصل بعد.
  static Future<Map<String, Object?>> _sanitizeDeviceRowForDb(
    DatabaseExecutor db,
    Map<String, Object?> raw, {
    required String fallbackWorkspaceId,
  }) async {
    final m = <String, Object?>{};
    raw.forEach((k, v) {
      if (_dbDeviceColumns.contains(k)) {
        m[k] = v;
      }
    });
    final extractedVer = extractDeviceAppVersion(raw);
    if (extractedVer.isNotEmpty) {
      m['app_version'] = extractedVer;
    }
    final extractedPlat = extractDevicePlatform(raw);
    if (extractedPlat.isNotEmpty) {
      m['platform'] = extractedPlat;
    }
    final syncMs = [
      parseSyncMs(raw['last_synced_time']),
      parseSyncMs(raw['last_sync_at']),
    ].reduce((a, b) => a > b ? a : b);
    if (syncMs > 0) {
      m['last_sync_at'] =
          DateTime.fromMillisecondsSinceEpoch(syncMs).toIso8601String();
    }
    final seenMs = [
      parseSyncMs(raw['last_seen_at']),
      parseSyncMs(raw['last_seen']),
      parseSyncMs(raw['lastSeenAt']),
      syncMs,
    ].reduce((a, b) => a > b ? a : b);
    if (seenMs > 0) {
      m['last_seen_at'] =
          DateTime.fromMillisecondsSinceEpoch(seenMs).toIso8601String();
    }
    m['auth_secret'] = '';
    m['pair_token'] = '';
    m['pair_token_exp'] = '';
    final ws = '${m['workspace_id'] ?? ''}'.trim();
    final effectiveWs = ws.isNotEmpty && ws != 'default'
        ? ws
        : (fallbackWorkspaceId.trim().isNotEmpty
            ? fallbackWorkspaceId.trim()
            : 'default');
    m['workspace_id'] = effectiveWs;
    await AppDatabase.ensureWorkspaceRow(db, effectiveWs);

    if (m.containsKey('user_id') && m['user_id'] != null) {
      final rawUid = m['user_id'];
      final uid = rawUid is int ? rawUid : int.tryParse('$rawUid');
      if (uid == null) {
        m['user_id'] = null;
      } else {
        try {
          final uHit = await db.query('users',
              columns: ['id'], where: 'id = ?', whereArgs: [uid], limit: 1);
          m['user_id'] = uHit.isNotEmpty ? uid : null;
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('cloud_join.L1899', e, stackTrace: st);
          m['user_id'] = null;
        }
      }
    }
    if (m.containsKey('paired_by') && m['paired_by'] != null) {
      final rawPaired = m['paired_by'];
      final pUid = rawPaired is int ? rawPaired : int.tryParse('$rawPaired');
      m['paired_by'] = pUid;
    }
    return m;
  }

  /// بناء لقطة عمل متكاملة للمنشأة (حسابات، أصناف، أقسام، فئات، فواتير، مستخدمين).
  /// بناء لقطة كتالوج خفيفة (بدون فواتير أو سندات أو حركات مخزون أو محادثات).
  /// تُستخدم في `/catalog_snapshot.json` لترميم الحسابات والأصناف المؤقتة بأقل استهلاك للإنترنت.
  static Future<Map<String, Object?>> buildCatalogSnapshot(
    Repo repo, {
    bool skipCatalogHeal = false,
  }) async {
    final db = await repo.database;
    if (!skipCatalogHeal) {
      try {
        await ApplyRemoteOp.healCorruptedItemCatalog(db);
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('cloud_join.L1923', e, stackTrace: st);
      }
    }
    final allowMediaSync = SubscriptionGuard.isLocalMediaSyncAllowed(
      await repo.getSetting('allow_cloud_media_sync'),
    );
    const catalogTables = [
      'sections',
      'accounts',
      'currencies',
      'categories',
      'item_categories',
      'items',
      'pharmacy_drugs',
    ];
    final snapshot = <String, Object?>{};
    for (final t in catalogTables) {
      List<Map<String, Object?>> rows;
      try {
        rows = await db.query(t);
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('cloud_join.L1941', e, stackTrace: st);
        snapshot[t] = const <Map<String, Object?>>[];
        continue;
      }
      final outList = <Map<String, Object?>>[];
      for (final source in rows) {
        final row = Map<String, Object?>.from(source);
        if (t == 'items') {
          final itemId = (row['id'] as num?)?.toInt() ?? 0;
          if (isKnownAutoSplitItemId(itemId)) continue;
          if (!allowMediaSync) {
            row['image'] = '';
          }
        }
        outList.add(row);
      }
      snapshot[t] = outList;
    }
    return snapshot;
  }

  static Future<Map<String, Object?>> buildWorkspaceSnapshot(
    Repo repo, {
    String? hostDeviceId,
    bool includeMediaThumbs = true,
    bool skipCatalogHeal = false,
    bool includeChatHistory = false,
  }) async {
    final db = await repo.database;
    if (!skipCatalogHeal) {
      try {
        await ApplyRemoteOp.healCorruptedItemCatalog(db);
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('cloud_join.L1973', e, stackTrace: st);
      }
    }
    final ourId = await ensureDeviceId(repo);
    final ownerDevs = await db.query('devices',
        columns: ['id'], where: 'is_owner = 1', limit: 1);
    final hostDevId = hostDeviceId ??
        (ownerDevs.isNotEmpty ? '${ownerDevs.first['id'] ?? ourId}' : ourId);
    final snapshot = <String, Object?>{};
    const tables = [
      'sections',
      'accounts',
      'transactions',
      'transaction_items',
      'vouchers',
      'currencies',
      'categories',
      'item_categories',
      'items',
      'stock_moves',
      'conversations',
      'messages',
      'users',
      'work_shifts',
      'trash',
      'activity',
      'workspaces',
      'devices',
      // جداول ERP v35 (مطابقة لـ SnapshotApply.criticalTables لمنع فقدان أي أرصدة عند الاستعادة أو الضغط).
      'cashboxes',
      'expense_categories',
      'cashbox_moves',
      'warehouses',
      'warehouse_stocks',
      'warehouse_transfers',
      'warehouse_transfer_items',
      'employees',
      'employee_ledger',
      // جداول نشاط الصيدلية (مطابقة لـ SnapshotApply.kCoreSnapshotTables لضمان عدم فقدان أي بيانات عند الانضمام أو الاستعادة).
      'pharmacy_drugs',
      'pharmacy_batches',
      'pharmacy_invoices',
      'pharmacy_invoice_lines',
      'pharmacy_purchases',
      'pharmacy_shifts',
      'pharmacy_movements',
      // (3.99.34 — تدقيق ذري) شمول التذكيرات والقوالب والصلاحيات وتقييم المخزون (WAC) في اللقطة.
      'reminders',
      'templates',
      'user_permissions',
      'item_valuations',
    ];
    final allowMediaSync = SubscriptionGuard.isLocalMediaSyncAllowed(
      await repo.getSetting('allow_cloud_media_sync'),
    );
    for (final t in tables) {
      // استبعاد المحادثات المؤقتة (24 ساعة) وسجل النشاط وسلة المحذوفات من اللقطة الافتراضية لتقليص الحجم.
      if (!includeChatHistory && (t == 'conversations' || t == 'messages')) {
        snapshot[t] = const <Map<String, Object?>>[];
        continue;
      }
      if (!includeMediaThumbs && (t == 'trash' || t == 'activity')) {
        snapshot[t] = const <Map<String, Object?>>[];
        continue;
      }
      List<Map<String, Object?>> rows;
      try {
        if (t == 'user_permissions') {
          final activeWs = await repo.activeWorkspaceId();
          rows = await db.query(
            t,
            where: "COALESCE(TRIM(store_id), '') = '' OR store_id = ?",
            whereArgs: [activeWs],
          );
        } else {
          rows = await db.query(t);
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('cloud_join.L2027', e, stackTrace: st);
        snapshot[t] = const <Map<String, Object?>>[];
        continue;
      }
      final filteredRows = t == 'devices'
          ? rows.where((r) =>
              '${r['revoked_at'] ?? ''}'.trim().isEmpty &&
              '${r['expelled_at'] ?? ''}'.trim().isEmpty)
          : rows;
      final outList = <Map<String, Object?>>[];
      for (final source in filteredRows) {
        final row = Map<String, Object?>.from(source);
        if (t == 'users') {
          row['pin'] = '';
          row['password'] = '';
        }
        if (t == 'devices') {
          row['auth_secret'] = '';
          row['pair_token'] = '';
          row['pair_token_exp'] = '';
          row['revoked_at'] = '';
          row['expelled_at'] = '';
        }
        if (t == 'items') {
          final itemId = (row['id'] as num?)?.toInt() ?? 0;
          if (isKnownAutoSplitItemId(itemId)) {
            continue;
          }
          if (allowMediaSync && includeMediaThumbs) {
            final imgPath = (row['image'] as String?)?.trim() ?? '';
            if (imgPath.isNotEmpty) {
              final b64 = await MediaPaths.encodeRawItemImageBase64(imgPath);
              if (b64.isNotEmpty) {
                row['thumb_b64'] = b64;
              }
            }
          } else {
            row['image'] = '';
          }
        }
        outList.add(row);
      }
      snapshot[t] = outList;
    }
    snapshot['workspaceMode'] = 'member';
    snapshot['hostDeviceId'] = hostDevId;
    snapshot['allow_cloud_media_sync'] = allowMediaSync;
    try {
      // شعار المنشأة (`org.icon.b64`) يُضمَّن دائماً في اللقطات بشكل مضغوط وآمن حتى عند إغلاق
      // مزامنة صور الأصناف، ويُحفظ بمفتاح آمن لـ Firebase RTDB (`org_icon_b64` بدون نقطة `.`).
      const orgKeys =
          "('businessName','businessNameEn','businessActivity','org.icon.b64','logo','address','phone','whatsapp','managerName','voucherFooter','defaultVoucherNotes')";
      final orgRows = await db.query('settings', where: 'key IN $orgKeys');
      final orgMap = <String, Object?>{};
      var localLogoPath = '';
      for (final r in orgRows) {
        final k = '${r['key']}';
        final v = '${r['value'] ?? ''}'.trim();
        if (k == 'logo') {
          localLogoPath = v;
          continue;
        }
        if (k == 'org.icon.b64') {
          if (v.isNotEmpty) {
            orgMap['org_icon_b64'] =
                await MediaPaths.compactOrgLogoBase64String(v);
          }
        } else {
          orgMap[k] = r['value'];
        }
      }
      if ('${orgMap['org_icon_b64'] ?? ''}'.trim().isEmpty &&
          localLogoPath.isNotEmpty) {
        try {
          final f = File(MediaPaths.toAbsolute(localLogoPath));
          if (f.existsSync()) {
            final bytes = await f.readAsBytes();
            final compact = await MediaPaths.encodeCompactOrgLogoBase64(bytes);
            if (compact.isNotEmpty) {
              orgMap['org_icon_b64'] = compact;
            }
          }
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('cloud_join.L2109', e, stackTrace: st);
        }
      }
      snapshot['orgSettings'] = orgMap;
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L2112', e, stackTrace: st);
    }
    return snapshot;
  }

  // ==================== إنشاء الدعوة (المدير) ====================

  /// ينشئ رمز دعوة صالح 15 دقيقة ويكتب الفهارس السريعة فوراً (< 1.5 ثانية)
  /// دون رفع اللقطة أو إعادة رفع الروستر في مسار التوليد.
  static Future<CloudInviteInfo> createInvite(Repo repo) async {
    // إنشاء الدعوات محصور بجهاز مالك المنشأة فقط — الوكيل محظور من إدارة الأجهزة والدعوات.
    final owner = await repo.isWorkspaceOwner();
    if (!owner) {
      throw const CloudJoinException(
          'إنشاء دعوة سحابية متاح لجهاز مالك المنشأة فقط.');
    }
    // 🔒 (التجربة) انتهاء الفترة يمنع ربط أجهزة جديدة.
    await _ensureSubscriptionAllows(repo);

    final mode = await repo.workspaceMode();
    if (owner && mode == 'member') {
      final db0 = await repo.database;
      await db0.insert(
          'sync_meta', {'key': 'workspaceMode', 'value': 'host'},
          conflictAlgorithm: ConflictAlgorithm.replace);
    }
    final st = await repo.settings();
    final url = effectiveBackendUrl(st['cloudBackendUrl']);
    if (url.isEmpty) {
      throw const CloudJoinException(
          'اضبط رابط قاعدة البيانات السحابية أولاً من الإعدادات ← المزامنة السحابية.');
    }
    _validateHttps(url);
    final ws = await repo.activeWorkspaceId();
    final ourId = await ensureDeviceId(repo);

    // هوية إلزامية قبل أي كتابة — تم الاستغناء عن _probeWorkspaceAccess الزائد
    // الذي كان يضيف تأخيراً 10–20 ثانية قبل أول طلب فعلي.
    await _requireToken(action: 'إنشاء دعوة الانضمام');

    // تهيئة سجل المالك وترقية الاشتراك في الخلفية كي لا تحجب توليد الرمز أو
    // تستهلك مهلة الانتظار عند رفض 401/403 على مسارات غير حرجة.
    unawaited(
      SubscriptionGuard.promoteToEnterprise(repo,
              backendUrl: url, workspaceId: ws)
          .catchError((_) {}),
    );
    unawaited(
      registerCreatorIfAbsent(repo,
              backendUrl: url, workspaceId: ws, deviceId: ourId)
          .catchError((_) {}),
    );
    unawaited(
      ensureOwnerMembership(repo, backendUrl: url, workspaceId: ws)
          .catchError((_) {}),
    );

    // التحقق من توفر المقعد هو الفحص الإلزامي الوحيد قبل توليد الرمز (ويعمل بالتوازي داخلياً).
    try {
      await _ensureSeatAvailable(
        repo,
        backendUrl: url,
        workspaceId: ws,
        joiningDeviceId: '__new__',
      );
    } on CloudJoinException {
      rethrow;
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L2178', e, stackTrace: st);
    }

    final now = DateTime.now();
    final root = _root(url, ws);

    // ══ (منع تصادم PIN 6 أرقام بالتوازي عبر Future.wait) ══
    String token = _newToken();
    String pin = newPairPin();
    for (var attempt = 0; attempt < 5; attempt++) {
      try {
        final checks = await Future.wait<Map<String, Object?>?>([
          _readInviteIndex(url, _inviteTokenKey(token)),
          _readInviteIndex(url, _invitePinKey(pin)),
        ]);
        final existTok = checks[0];
        final existPin = checks[1];
        var collision = false;
        if (existTok != null) {
          token = _newToken();
          collision = true;
        }
        if (existPin != null) {
          final exp = DateTime.tryParse('${existPin['expiresAt'] ?? ''}');
          if (exp != null && DateTime.now().isBefore(exp)) {
            pin = newPairPin();
            collision = true;
          }
        }
        if (!collision) break;
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('cloud_join.L2207', e, stackTrace: st);
        break;
      }
    }

    // TTL دقيق: 15 دقيقة لمسار الموافقة التفاعلي.
    final expires = now.add(const Duration(minutes: 15));
    final tzOffsetMin = now.timeZoneOffset.inMinutes;
    final invitePayload = {
      'createdAt': now.toIso8601String(),
      'expiresAt': expires.toIso8601String(),
      'createdAtUtc': now.toUtc().toIso8601String(),
      'expiresAtUtc': expires.toUtc().toIso8601String(),
      'expiresAtMs': expires.toUtc().millisecondsSinceEpoch,
      'tzOffsetMin': tzOffsetMin,
      'ws': ws,
      'pin': pin,
    };
    final indexPayload = {
      'ws': ws,
      'token': token,
      'pin': pin,
      'createdAt': now.toIso8601String(),
      'expiresAt': expires.toIso8601String(),
      'createdAtUtc': now.toUtc().toIso8601String(),
      'expiresAtUtc': expires.toUtc().toIso8601String(),
      'expiresAtMs': expires.toUtc().millisecondsSinceEpoch,
      'tzOffsetMin': tzOffsetMin,
    };

    // كتابة عقدة الدعوة ومفتاحي الفهرس (PIN + توكن) بالتوازي مع التحقق من عدم تصادم حجز PIN متزامن
    await Future.wait<void>([
      _putJson('$root/invites/$token.json', invitePayload,
          timeout: const Duration(seconds: 15)),
      _writeInviteIndex(url, _invitePinKey(pin), indexPayload,
          timeout: const Duration(seconds: 15)),
      _writeInviteIndex(url, _inviteTokenKey(token), indexPayload,
          timeout: const Duration(seconds: 15)),
    ]);

    try {
      final verifyPinRec = await _readInviteIndex(url, _invitePinKey(pin));
      if (verifyPinRec != null &&
          normalizeInviteCode('${verifyPinRec['token'] ?? ''}') !=
              normalizeInviteCode(token)) {
        pin = newPairPin();
        final updatedInvitePayload = {...invitePayload, 'pin': pin};
        final updatedIndexPayload = {...indexPayload, 'pin': pin};
        await Future.wait<void>([
          _putJson('$root/invites/$token.json', updatedInvitePayload,
              timeout: const Duration(seconds: 15)),
          _writeInviteIndex(url, _invitePinKey(pin), updatedIndexPayload,
              timeout: const Duration(seconds: 15)),
          _writeInviteIndex(url, _inviteTokenKey(token), updatedIndexPayload,
              timeout: const Duration(seconds: 15)),
        ]);
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L2264', e, stackTrace: st);
    }

    return CloudInviteInfo(
      backendUrl: url,
      workspaceId: ws,
      token: token,
      cloudCode: (st['cloudCode'] ?? '').trim(),
      expiresAt: expires,
      pin: pin,
    );
  }

  // ==================== الانضمام (الجهاز الجديد) ====================

  /// ينضم إلى المجموعة عبر السحابة:
  /// يتحقق من الدعوة ← يجلب اللقطة ← يحذف كل البيانات المحلية ويستبدلها
  /// بنسخة المجموعة (معاملة واحدة) ← يضبط إعدادات السحابة بنفس رابط المدير
  /// ← يسجل جهازه في سجل الأجهزة السحابي.
  static Future<void> join(
    Repo repo, {
    required String backendUrl,
    required String token,
    String workspaceId = 'default',
    String cloudCode = '',
    bool preApproved = false,
    HydrationProgressCallback? onProgress,
  }) async {
    void emitProgress(
      HydrationPhase phase,
      int percent,
      String detail, {
      String countsSummary = '',
    }) {
      onProgress?.call(HydrationProgressState(
        phase: phase,
        percent: percent,
        isMemberFlow: true,
        headline: phase == HydrationPhase.verified
            ? 'اكتمل انضمامك وجلب البيانات'
            : 'تم التحقق والانضمام بنجاح',
        detail: detail,
        countsSummary: countsSummary,
      ));
    }
    final url = backendUrl.trim();
    _validateHttps(url);
    final tok = normalizeInviteCode(token);
    if (tok.isEmpty && !preApproved) {
      throw const CloudJoinException('أدخل رمز الدعوة.');
    }
    final mode = await repo.workspaceMode();
    if (mode == 'member') {
      final stillActive = await _isActiveCloudMember(
        repo,
        backendUrl: url,
        workspaceId: workspaceId,
      );
      if (stillActive) {
        throw const CloudJoinException(
            'هذا الجهاز عضو فعّال في مجموعة قائمة بالفعل — لا يمكن '
            'الانضمام لمجموعة أخرى.');
      }
    }

    final root = _root(url, workspaceId);
    final invite = tok.isNotEmpty ? await _getJson('$root/invites/$tok.json') : null;
    Map<String, Object?>? approvedReqRec;
    bool isApprovedInCloud = preApproved;
    try {
      final ourIdCheck = await ensureDeviceId(repo);
      final reqRec = await _getJson(requestPath(url, workspaceId, ourIdCheck));
      if (reqRec != null && '${reqRec['status'] ?? ''}' == 'approved') {
        approvedReqRec = reqRec;
        isApprovedInCloud = true;
      } else if (!isApprovedInCloud) {
        final rosRec = await _getJson(
            '$root/roster/${Uri.encodeComponent(ourIdCheck)}.json');
        if (rosRec != null &&
            (rosRec['is_paired'] as int? ?? 0) == 1 &&
            '${rosRec['revoked_at'] ?? ''}'.isEmpty &&
            '${rosRec['expelled_at'] ?? ''}'.isEmpty) {
          isApprovedInCloud = true;
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L2330', e, stackTrace: st);
    }

    if (!isApprovedInCloud) {
      if (invite == null) {
        throw const CloudJoinException(
            'رمز الدعوة غير صحيح أو انتهت صلاحيته أو استُخدم من قبل.');
      }
      if (_isInviteExpired(invite)) {
        try {
          await _delete('$root/invites/$tok.json');
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('cloud_join.L2340', e, stackTrace: st);
        }
        throw const CloudJoinException(
            'انتهت صلاحية رمز الدعوة — اطلب من المدير إنشاء دعوة جديدة.');
      }
    }

    Map<String, Object?>? snap;
    var snapshotWatermarkMs = 0;
    var snapChecksum = '';
    Map<String, int>? snapCounts;
    final hintedSource = '${approvedReqRec?['snapshotSource'] ?? ''}'.trim();
    final candidateNodes = <String>[
      if (hintedSource == 'joinSnapshot_gz' ||
          hintedSource == 'snapshot_gz' ||
          hintedSource == 'joinSnapshot' ||
          hintedSource == 'snapshot')
        hintedSource,
      'joinSnapshot_gz',
      'joinSnapshot',
      'snapshot_gz',
      'snapshot',
    ];
    final orderedNodes = <String>[];
    for (final node in candidateNodes) {
      if (!orderedNodes.contains(node)) orderedNodes.add(node);
    }

    emitProgress(
      HydrationPhase.checkingCloud,
      18,
      'جاري البحث عن أحدث لقطة سحابية للمنشأة...',
    );
    Map<String, Object?>? snapRec;
    for (var i = 0; i < orderedNodes.length; i++) {
      final node = orderedNodes[i];
      emitProgress(
        HydrationPhase.downloadingSnapshot,
        (26 + (i * 6)).clamp(26, 52),
        'جاري تنزيل بيانات المنشأة من السحابة...',
      );
      try {
        final candidate = await _getJson('$root/$node.json');
        final extracted = await SnapshotApply.extractSnapshotDataAsync(candidate);
        if (extracted != null) {
          snapRec = candidate;
          snap = extracted;
          break;
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('cloud_join.L2377', e, stackTrace: st);
      }
    }

    // انتظار ذكي لضمان اكتمال اللقطة الذرية قبل تطبيق أي سطر
    if (snap == null && isApprovedInCloud) {
      final retryNodes = <String>[
        if (hintedSource.isNotEmpty) hintedSource,
        'joinSnapshot_gz',
        'joinSnapshot',
      ];
      for (var retry = 0; retry < 8 && snap == null; retry++) {
        await Future<void>.delayed(const Duration(milliseconds: 350));
        for (final node in retryNodes.toSet()) {
          try {
            final candidate = await _getJson('$root/$node.json');
            final extracted =
                await SnapshotApply.extractSnapshotDataAsync(candidate);
            if (extracted != null) {
              snapRec = candidate;
              snap = extracted;
              break;
            }
          } catch (e, st) {
            DiagnosticLogger.instance.recordError('cloud_join.L2399', e, stackTrace: st);
          }
        }
      }
      // تراجع تلقائي سلس إلى snapshot_gz.json ثم snapshot.json
      if (snap == null) {
        for (final node in const ['snapshot_gz', 'snapshot']) {
          try {
            final candidate = await _getJson('$root/$node.json');
            final extracted =
                await SnapshotApply.extractSnapshotDataAsync(candidate);
            if (extracted != null) {
              snapRec = candidate;
              snap = extracted;
              break;
            }
          } catch (e, st) {
            DiagnosticLogger.instance.recordError('cloud_join.L2414', e, stackTrace: st);
          }
        }
      }
    }

    if (snap != null && snapRec != null) {
      snapshotWatermarkMs = extractSnapshotWatermarkMs(snapRec);
      snapChecksum = '${snapRec['checksum'] ?? ''}'.trim();
      if (snapRec['counts'] is Map) {
        snapCounts = {
          for (final e in (snapRec['counts'] as Map).entries)
            if (e.value is num) '${e.key}': (e.value as num).toInt(),
        };
      }
    }

    if (isApprovedInCloud) {
      if (snap == null) {
        throw const CloudJoinException(
          'تعذر جلب اللقطة الذرية النهائية (joinSnapshot) من المدير. أعد المحاولة بعد قليل.',
        );
      }
      emitProgress(
        HydrationPhase.verifyingIntegrity,
        62,
        'جاري التحقق من سلامة البصمة المحاسبية وعدد السجلات...',
      );
      try {
        SnapshotApply.verifySnapshotIntegrity(
          snap,
          expectedChecksum: snapChecksum,
          expectedCounts: snapCounts,
        );
      } on StateError catch (e) {
        throw CloudJoinException(e.message);
      }
    } else {
      // في المسار المباشر القديم فقط (بدون طلب موافقة مسبق): استخدام backup.json أو هيكل أولي إن غابت اللقطة
      if (snap == null ||
          (((snap['accounts'] as List?)?.isEmpty ?? true) &&
              ((snap['items'] as List?)?.isEmpty ?? true))) {
        try {
          final backupRec = await _getJson('$root/backup.json');
          Map<String, Object?>? bkpData;
          if (backupRec?['payload'] is Map &&
              (backupRec!['payload'] as Map)['data'] is Map) {
            bkpData = Map<String, Object?>.from(
                (backupRec['payload'] as Map)['data'] as Map);
          } else if (backupRec?['data'] is Map) {
            bkpData = Map<String, Object?>.from(backupRec!['data'] as Map);
          }
          if (bkpData != null &&
              (bkpData['accounts'] != null || bkpData['items'] != null)) {
            if (snap == null) {
              snap = bkpData;
            } else {
              for (final e in bkpData.entries) {
                final existing = snap[e.key];
                if (existing == null ||
                    (existing is List && existing.isEmpty) ||
                    (existing is Map && existing.isEmpty)) {
                  snap[e.key] = e.value;
                }
              }
            }
          }
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('cloud_join.L2475', e, stackTrace: st);
        }
      }

      if (snap == null) {
        final snapNow = DateTime.now().toIso8601String();
        snap = <String, Object?>{
          'workspaces': [
            {
              'id': workspaceId,
              'name': 'مساحة العمل',
              'owner_google_id': '',
              'owner_email': '',
              'owner_name': '',
              'created_at': snapNow,
              'updated_at': snapNow,
            }
          ],
          'settings': [
            {'key': 'sync.workspaceId', 'value': workspaceId}
          ],
        };
      }
    }

    // جلب معلومات المنشأة من meta.json كحزام أمان لضمان عدم ضياع هوية المتجر
    try {
      final metaRec = await _getJson('$root/meta.json');
      if (metaRec is Map) {
        snap['meta'] = metaRec;
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L2505', e, stackTrace: st);
    }
    // ضمان احتواء اللقطة دائماً على سجل المنشأة المستهدفة (workspaceId)
    {
      final snapNow = DateTime.now().toIso8601String();
      final wsList = <Map<String, Object?>>[
        if (snap['workspaces'] is List)
          for (final w in (snap['workspaces'] as List))
            if (w is Map) Map<String, Object?>.from(w),
      ];
      if (!wsList.any((w) => '${w['id'] ?? ''}'.trim() == workspaceId.trim())) {
        wsList.insert(0, {
          'id': workspaceId.trim().isEmpty ? 'default' : workspaceId.trim(),
          'name': 'مساحة العمل',
          'owner_google_id': '',
          'owner_email': '',
          'owner_name': '',
          'created_at': snapNow,
          'updated_at': snapNow,
        });
      }
      snap['workspaces'] = wsList;
    }

    // إبطال الدعوة بعد التأكد من وجود اللقطة — استخدام لمرة واحدة.
    if (tok.isNotEmpty) {
      await _deleteStrict('$root/invites/$tok.json');
      if (invite != null) {
        await _purgeInviteIndex(url, pin: '${invite['pin'] ?? ''}', token: tok);
      }
    }

    // ══════════ (دفعة 65) الانضمام الآمن — أربع خطوات قبل أي دمج ══════════
    // 1) نسخة احتياطية صامتة — أفضل جهد (فشلها لا يُلغي الانضمام).
    try {
      final data = await repo.exportAll(withImages: false);
      await FactoryReset.silentBackup(data,
          fileName: FactoryReset.kBackupBeforeJoining);
    } catch (e) {
      debugPrint('CloudJoin: silent backup: $e');
    }

    // 2) التحويل الذري (Download-then-Swap) يتم داخل SnapshotApply.applySnapshot
    //    بعد فتح قاعدة بيانات المنشأة المعزولة دون مسح الجداول مسبقاً.

    // 3) هوية مجهولة مقترنة بمساحة المالك: تسجيل خروج أي حساب Google
    //    شخصي أولاً، مع الحفاظ على الهوية المجهولة المعتمدة (auth.uid)
    //    التي سجّلها المدير للتو في /members/{uid} أثناء الموافقة.
    try {
      await GoogleAuthService(await repo.database)
          .signOut(keepDatabaseOpen: true);
    } catch (e) {
      debugPrint('CloudJoin: google signOut: $e');
    }
    final hadApprovedAnon =
        FirebaseAuthRest.hasValidToken &&
        FirebaseAuthRest.currentUid.trim().isNotEmpty;
    await FirebaseAuthRest.clearSession(
      repo,
      keepDatabaseOpen: true,
      preserveAnonymous: hadApprovedAnon,
    );
    if (!hadApprovedAnon) {
      await FirebaseAuthRest.ensureScopedAnonymous(repo, workspaceId);
    }
    await FirebaseAuthRest.initSilentAuth(repo);

    // 4) نوع الحساب يصير «مؤسسة» فوراً بعد انضمام ناجح.
    await repo.setSetting('account.type', 'enterprise');

    // حفظ معرّف الجهاز واسمه المختار قبل تبديل ملف قاعدة البيانات إلى مساحة المنشأة
    final preSwitchId = await ensureDeviceId(repo);
    final preSwitchName = (await deviceName(repo)).trim();

    // ══ فتح وتثبيت قاعدة بيانات المنشأة المعزولة nexora_${workspaceId}.db ══
    if (!repo.hasCustomDatabaseProvider) {
      await AppDatabase.instance.openForWorkspace(workspaceId);
    }

    var db = await repo.database;
    if (!db.isOpen) {
      db = await repo.database;
    }
    // ضمان وجود سجل المنشأة الأب أولاً قبل أي استعلام أو إدراج في devices
    await AppDatabase.ensureWorkspaceRow(db, workspaceId);
    if (preSwitchId.isNotEmpty) {
      await repo.setSetting('sync.deviceId', preSwitchId);
      repo.updateCachedDeviceId(preSwitchId);
    }
    if (preSwitchName.isNotEmpty) {
      await repo.setSetting('sync.deviceName', preSwitchName);
    }
    var ourId = await ensureDeviceId(repo);
    final initialOurId = ourId;
    final myFp = await ensureHardwareFingerprintHash(repo);

    // ══ منع تكرار الأجهزة لنفس الهاتف في المنشأة ══
    // التحقق أولاً هل البريد الإلكتروني أو بصمة هذا الجهاز مسجلة مسبقاً في مساحة العمل (/roster أو /devices)؟
    // إذا كانت مسجلة، نعتمد نفس المعرّف القديم ونحدّث فقط last_seen ونوع الجهاز بدلاً من إنشاء جهاز جديد.
    String? matchedExistingId;
    Map<String, dynamic>? existingCloudRecord;
    final stJoin = await repo.settings();
    final myEmail =
        (stJoin['account.email'] ?? stJoin['email'] ?? '').trim().toLowerCase();
    try {
      final remoteRoster = await _getJson('$root/roster.json');
      if (remoteRoster != null) {
        for (final entry in remoteRoster.entries) {
          final v = entry.value;
          if (v is! Map) continue;
          final r = Map<String, dynamic>.from(v);
          final candidateId = '${r['id'] ?? r['deviceId'] ?? entry.key}'.trim();
          final isCandidateOwner = ((r['is_owner'] as num?)?.toInt() ?? 0) == 1 ||
              '${r['user_role'] ?? ''}' == 'admin' ||
              '${r['role'] ?? ''}' == 'owner';
          if (isCandidateOwner && candidateId != ourId) continue;
          final candidateFp =
              '${r['fingerprint'] ?? r['hw_fingerprint'] ?? r['device_fingerprint'] ?? ''}'
                  .trim();
          if (candidateId == ourId ||
              (myFp.isNotEmpty &&
                  candidateFp.isNotEmpty &&
                  candidateFp.toLowerCase() == myFp.toLowerCase())) {
            matchedExistingId = candidateId;
            existingCloudRecord = r;
            break;
          }
        }
      }
      if (matchedExistingId == null) {
        final remoteDevices = await _getJson('$root/devices.json');
        if (remoteDevices != null) {
          for (final entry in remoteDevices.entries) {
            final v = entry.value;
            if (v is! Map) continue;
            final r = Map<String, dynamic>.from(v);
            final candidateId =
                '${r['id'] ?? r['deviceId'] ?? entry.key}'.trim();
            final isCandidateOwner = ((r['is_owner'] as num?)?.toInt() ?? 0) == 1 ||
                '${r['user_role'] ?? ''}' == 'admin' ||
                '${r['role'] ?? ''}' == 'owner';
            if (isCandidateOwner && candidateId != ourId) continue;
            final candidateFp =
                '${r['fingerprint'] ?? r['hw_fingerprint'] ?? r['device_fingerprint'] ?? ''}'
                    .trim();
            if (candidateId == ourId ||
                (myFp.isNotEmpty &&
                    candidateFp.isNotEmpty &&
                    candidateFp.toLowerCase() == myFp.toLowerCase())) {
              matchedExistingId = candidateId;
              existingCloudRecord = r;
              break;
            }
          }
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L2660', e, stackTrace: st);
    }

    if (matchedExistingId != null &&
        matchedExistingId.isNotEmpty &&
        matchedExistingId != ourId) {
      ourId = await adoptCanonicalDeviceId(
        repo,
        matchedExistingId,
        fingerprint: myFp,
      );
    }

    // نلتقط سجل جهازنا قبل الاستبدال: إعادة إدراج workspaces بنمط REPLACE
    // قد تحذف سجلنا عبر قيد ON DELETE CASCADE، فنعيد إنشاءه بعد اللقطة.
    if (!db.isOpen) {
      db = await repo.database;
    }
    final ourRowBefore = await db.query('devices',
        where: 'id = ?', whereArgs: [ourId], limit: 1);
    // تطهير أي بريد محلي سابق أو creatorDeviceId ذاتي قبل تطبيق لقطة الانضمام كعضو
    try {
      await db.delete('settings',
          where: "key IN ('account.email', 'email', 'profile_email')");
      await db.delete('settings',
          where: "key = 'creatorDeviceId' AND value = ?",
          whereArgs: [ourId]);
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L2686', e, stackTrace: st);
    }
    await HydrationStateStore.markHydrating(repo, workspaceId: workspaceId);
    final summaryText = HydrationProgressController.formatCountsSummary(snap);
    emitProgress(
      HydrationPhase.applyingLocalDb,
      76,
      'جاري حفظ بيانات المنشأة في قاعدة البيانات المحلية المعزولة...',
      countsSummary: summaryText,
    );
    // استبدال قاعدة بيانات العضو باللقطة الذرية النهائية وتثبيت مؤشر الاستئناف مباشرة
    await SnapshotApply.applySnapshot(
      () => repo.database,
      ourId,
      snap,
      mode: SnapshotApplyMode.memberJoin,
      serverWatermarkMs: snapshotWatermarkMs,
    );
    emitProgress(
      HydrationPhase.syncingDelta,
      90,
      'جاري تثبيت هوية الجهاز وربط المزامنة...',
      countsSummary: summaryText,
    );
    db = await repo.database;

    // ضمان وجود سجل جهازنا كعضو بعد الاستبدال (يظهر لدى المدير عبر roster).
    final ourRowAfter = await db.query('devices',
        where: 'id = ?', whereArgs: [ourId], limit: 1);
    final ws2 = workspaceId.isNotEmpty && workspaceId != 'default'
        ? workspaceId
        : await repo.activeWorkspaceId();
    final nowIso = DateTime.now().toIso8601String();
    // تأكيد وجود سجل المنشأة الأب محلياً قبل إدراج المستخدم أو الجهاز
    await AppDatabase.ensureWorkspaceRow(db, ws2);
    await AppDatabase.ensureWorkspaceRow(db, workspaceId);
    final before = ourRowBefore.isNotEmpty
        ? Map<String, Object?>.from(ourRowBefore.first)
        : <String, Object?>{};
    final myDevName = (before['name'] as String?)?.trim();
    final existingCloudName =
        '${existingCloudRecord?['name'] ?? existingCloudRecord?['deviceName'] ?? ''}'
            .trim();
    final effectiveMemberName = (myDevName != null && myDevName.isNotEmpty)
        ? myDevName
        : (preSwitchName.isNotEmpty
            ? preSwitchName
            : (existingCloudName.isNotEmpty ? existingCloudName : 'كاشير'));

    // فحص إن كان المدير عيّن مستخدماً ودوراً مسبقاً في السجل السحابي
    int? assignedUid;
    UserRole assignedRole = UserRole.cashier;
    Map<String, dynamic>? oldRec;
    try {
      oldRec = existingCloudRecord ??
          await _getJson('$root/roster/${Uri.encodeComponent(ourId)}.json');
      if (oldRec != null && oldRec.isNotEmpty) {
        if (oldRec['user_id'] is int) assignedUid = oldRec['user_id'] as int;
        final roleCode = '${oldRec['user_role'] ?? ''}';
        if (roleCode.isNotEmpty) {
          assignedRole = UserRole.values.firstWhere(
              (r) => r.code == roleCode,
              orElse: () => UserRole.cashier);
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L2736', e, stackTrace: st);
    }

    final cloudPerms = '${oldRec?['user_permissions'] ?? ''}'.trim();
    final memberPermStr = cloudPerms.isNotEmpty
        ? cloudPerms
        : defaultPerms(assignedRole)
            .entries
            .where((e) => e.value)
            .map((e) => e.key)
            .join(',');

    int? validUid;
    if (assignedUid != null) {
      final userHit = await db.query('users',
          where: 'id = ?', whereArgs: [assignedUid], limit: 1);
      if (userHit.isNotEmpty) {
        validUid = assignedUid;
      }
    }

    final memberUid = validUid ?? await db.insert('users', {
      if (assignedUid != null) 'id': assignedUid,
      'name': effectiveMemberName,
      'role': assignedRole.code,
      'pin': '',
      'password': '',
      'permissions': memberPermStr,
      'is_me': 1,
      'active': 1,
      'workspace_id': ws2,
      'deleted_at': '',
      'created_at': nowIso,
      'updated_at': nowIso,
    }, conflictAlgorithm: ConflictAlgorithm.replace);

    await db.update('users', {
      'is_me': 1,
      'active': 1,
      'deleted_at': '',
      'role': assignedRole.code,
      'permissions': memberPermStr,
      'updated_at': nowIso,
    }, where: 'id = ?', whereArgs: [memberUid]);

    try {
      await repo.upsertUserPermission(
        email: myEmail.isNotEmpty ? myEmail : 'user_$memberUid@local',
        role: assignedRole.code,
        userId: memberUid,
        canDiscount: memberPermStr.contains('discount') || roleGrantsAdvanced(assignedRole),
        canDeleteTx: memberPermStr.contains('delete_tx'),
        canViewReports: memberPermStr.contains('view_reports'),
        canManageItems: memberPermStr.contains('manage_items') || memberPermStr.contains('items'),
        sync: false,
      );
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L2791', e, stackTrace: st);
    }

    if (ourRowAfter.isEmpty) {
      await db.insert(
          'devices',
          {
            'id': ourId,
            'workspace_id': ws2,
            'user_id': memberUid,
            'name': effectiveMemberName,
            'platform': before['platform'] ?? '',
            'auth_secret': before['auth_secret'] ?? '',
            'is_paired': 1,
            'is_owner': 0,
            'revoked_at': '',
            'expelled_at': '',
            'last_seen_at': nowIso,
            'created_at': '${before['created_at'] ?? nowIso}',
            'updated_at': nowIso,
          },
          conflictAlgorithm: ConflictAlgorithm.replace);
    } else {
      await db.update(
        'devices',
        {
          'workspace_id': ws2,
          'is_owner': 0,
          'is_paired': 1,
          'revoked_at': '',
          'expelled_at': '',
          'user_id': memberUid,
          'last_seen_at': nowIso,
          'updated_at': nowIso,
        },
        where: 'id = ?',
        whereArgs: [ourId],
      );
    }

    // إعدادات السحابة بنفس رابط المدير حتى تعمل المزامنة الفورية مباشرة.
    await repo.setSetting('cloudBackendUrl', url);
    await repo.setSetting('cloudAutoSync', '1');
    // ══ تثبيت ربط العضو بمساحة المنشأة الواحدة حصراً ومحو أي مساحات أخرى ══
    await repo.bindWorkspaceId(workspaceId);
    db = await repo.database;
    await repo.setSetting('sync.workspaceId', workspaceId);
    await repo.setSetting('sync.groupId', workspaceId);
    await AppDatabase.ensureWorkspaceRow(db, workspaceId);
    await db.update('devices', {'workspace_id': workspaceId},
        where: 'workspace_id != ?', whereArgs: [workspaceId]);
    await db.update('users', {'workspace_id': workspaceId},
        where: 'workspace_id != ?', whereArgs: [workspaceId]);
    await db.delete('workspaces', where: 'id != ?', whereArgs: [workspaceId]);
    await repo.setSetting('account.type', 'enterprise');
    await repo.setSetting('onboardingCompleted', '1');
    await repo.setSetting('has_completed_onboarding', '1');
    await FirebaseAuthRest.persistActiveSession(
      repo,
      workspaceId: workspaceId,
    );
    await db.delete('settings', where: "key IN ('account.email', 'email')");
    await db.insert(
        'sync_meta',
        {
          'key': 'workspaceMode',
          'value': 'member',
        },
        conflictAlgorithm: ConflictAlgorithm.replace);
    await HydrationStateStore.markVerified(repo, workspaceId: workspaceId);
    emitProgress(
      HydrationPhase.verified,
      100,
      'تم تحميل والتحقق من جميع بيانات المنشأة بنجاح.',
      countsSummary: HydrationProgressController.formatCountsSummary(snap),
    );
    // (الاسترداد السيادي) كاش سجل المنشئ الدائم محلياً: تتحقق منه
    // apply_remote عند وصول عملية creator_recovery، كما يمنع ترقية العضو بالخطأ إلى مدير.
    try {
      var creator = await fetchCreatorDeviceId(
          backendUrl: url, workspaceId: workspaceId);
      if (creator.isEmpty) {
        final ownerRows = await db.query(
          'devices',
          columns: ['id'],
          where: 'is_owner = 1 AND id != ?',
          whereArgs: [ourId],
          limit: 1,
        );
        if (ownerRows.isNotEmpty) {
          creator = '${ownerRows.first['id'] ?? ''}'.trim();
        }
      }
      if (creator.isNotEmpty) {
        await repo.setSetting('creatorDeviceId', creator);
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L2879', e, stackTrace: st);
    }
    if (cloudCode.trim().isNotEmpty) {
      await repo.setSetting('cloudCode', cloudCode.trim().toUpperCase());
    }
    // ضبط مؤشرات المزامنة وحاجز المزامنة الذري عند خط الأساس الدقيق (serverWatermarkMs) بلا تراجع
    // لتجنب إعادة تشغيل التاريخ القديم وتعارضاته بعد الانضمام الذري.
    var existingBarrierMs = 0;
    try {
      final bRows = await db.query(
        'sync_meta',
        columns: ['value'],
        where: 'key = ?',
        whereArgs: ['atomic_sync_barrier:$workspaceId'],
        limit: 1,
      );
      if (bRows.isNotEmpty) {
        existingBarrierMs = parseSyncMs(bRows.first['value']);
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L2897', e, stackTrace: st);
    }
    await db.delete('sync_meta',
        where: "key LIKE 'last_synced_cursor%' OR key LIKE 'lastCloudTs:%' "
            "OR key LIKE 'lastRosterPush:%' OR key LIKE 'lastLanTs:%'");
    final effectiveBarrierMs = snapshotWatermarkMs > existingBarrierMs
        ? snapshotWatermarkMs
        : existingBarrierMs;
    if (effectiveBarrierMs > 0) {
      await db.insert(
        'sync_meta',
        {'key': 'last_synced_cursor:$workspaceId', 'value': '$effectiveBarrierMs'},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      await db.insert(
        'sync_meta',
        {'key': 'lastCloudTs:$workspaceId', 'value': '$effectiveBarrierMs'},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      await db.insert(
        'sync_meta',
        {'key': 'snapshotThroughTs:$workspaceId', 'value': '$effectiveBarrierMs'},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      await db.insert(
        'sync_meta',
        {'key': 'atomic_sync_barrier:$workspaceId', 'value': '$effectiveBarrierMs'},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }

    // مضاد الأشباح: deviceId حتمي من بصمة العتاد — إعادة التثبيت تعيد
    // إنتاج نفس المعرف. إن وُجد سجلنا القديم في roster السحابي (بدوره
    // وصلاحياته) نحييه: نستعيد user_id والاسم ونمسح أي طرد قديم بدل
    // إنشاء جهاز مكرر جديد.
    Map<String, dynamic>? latestRosterRec = oldRec;
    try {
      final fetchedRoster = await _getJson(
          '$root/roster/${Uri.encodeComponent(ourId)}.json');
      if (fetchedRoster != null && fetchedRoster.isNotEmpty) {
        latestRosterRec = fetchedRoster;
        final nowIso = DateTime.now().toIso8601String();
        final rawOldUid = fetchedRoster['user_id'];
        final parsedOldUid =
            rawOldUid is int ? rawOldUid : int.tryParse('${rawOldUid ?? ''}');
        int? safeOldUid;
        if (parsedOldUid != null) {
          final uHit = await db.query('users',
              columns: ['id'],
              where: 'id = ?',
              whereArgs: [parsedOldUid],
              limit: 1);
          if (uHit.isNotEmpty) {
            safeOldUid = parsedOldUid;
          }
        }
        await db.update(
          'devices',
          {
            if (safeOldUid != null) 'user_id': safeOldUid,
            'name': (fetchedRoster['name'] as String?)?.trim().isNotEmpty == true
                ? fetchedRoster['name']
                : null,
            'revoked_at': '',
            'expelled_at': '',
            'is_paired': 1,
            'last_seen_at': nowIso,
            'updated_at': nowIso,
          }..removeWhere((k, v) => v == null),
          where: 'id = ?',
          whereArgs: [ourId],
        );
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L2969', e, stackTrace: st);
    }

    // سجّل جهازنا في السجل السحابي حتى يراه المدير ويعيّن له الصلاحيات،
    // وتأكد من مسح أي شاهدة طرد قديمة أو علم عزل محلي عند الانضمام المعتمد.
    try {
      await db.delete(
        'sync_meta',
        where:
            "key IN ('selfRevoked', 'demotedToAgentBy', 'workspaceStatus')",
      );
      await db.delete(
        'settings',
        where: "key IN (?, ?, ?, ?)",
        whereArgs: [
          'deviceExpelled:$ourId',
          'deviceRevoked:$ourId',
          'deviceExpelled:$initialOurId',
          'deviceRevoked:$initialOurId',
        ],
      );
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L2989', e, stackTrace: st);
    }
    // (PR-5) فك حظر الطرد عند الانضمام المعتمد: تُمسح كل شواهد الطرد والحظر
    // السحابية — evictions و revoked_devices و ejected_devices — لكل من المعرّف
    // الحالي وأي معرّف أولي قبل التوحيد لمنع بقاء أي أثر طرد قديم.
    final idsToClean = <String>{
      if (ourId.isNotEmpty) ourId,
      if (initialOurId.isNotEmpty) initialOurId,
      if (preSwitchId.isNotEmpty) preSwitchId,
    };
    for (final idToClean in idsToClean) {
      final encId = Uri.encodeComponent(idToClean);
      for (final node in const [
        'evictions',
        'revoked_devices',
        'ejected_devices',
      ]) {
        try {
          await _delete('$root/$node/$encId.json');
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('cloud_join.L3007', e, stackTrace: st);
        }
      }
    }
    // (PR-5) طابع «آخر انضمام ناجح» محصّن ضد فروق التوقيت بين هاتف المدير وهاتف العضو:
    // نأخذ الحد الأقصى بين ساعة العضو وطابع لقطة المدير وطابع اعتماد الروستر لدى المدير.
    final localJoinNowMs = DateTime.now().millisecondsSinceEpoch;
    final rosterApprovedMs = [
      parseSyncMs(latestRosterRec?['joined_at_ms']),
      parseSyncMs(latestRosterRec?['approved_at_ms']),
      parseSyncMs(latestRosterRec?['updated_at']),
    ].reduce((a, b) => a > b ? a : b);
    final effectiveJoinedAtMs = [
      localJoinNowMs,
      snapshotWatermarkMs,
      rosterApprovedMs,
    ].reduce((a, b) => a > b ? a : b);
    try {
      await repo.setSetting('sync.joinedAtMs', '$effectiveJoinedAtMs');
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L3025', e, stackTrace: st);
    }
    final encOurId = Uri.encodeComponent(ourId);
    final activeMemberUid = FirebaseAuthRest.currentUid.trim().isNotEmpty
        ? FirebaseAuthRest.currentUid.trim()
        : '${latestRosterRec?['uid'] ?? ''}'.trim();
    // (PR-5) تحديث عقدة الجهاز السحابية بحالة نظيفة فور إتمام الربط
    // (قراءة ثم دمج حتى لا تُمحى بقية حقول العقدة).
    try {
      final devNode = await _getJson('$root/devices/$encOurId.json');
      final devBase = devNode == null
          ? <String, Object?>{}
          : Map<String, Object?>.from(devNode);
      await _putJson('$root/devices/$encOurId.json', {
        ...devBase,
        'id': ourId,
        'deviceId': ourId,
        if (activeMemberUid.isNotEmpty) 'uid': activeMemberUid,
        'status': 'active',
        'revoked': false,
        'revoked_at': '',
        'expelled_at': '',
        'is_paired': true,
        'joined_at_ms': effectiveJoinedAtMs,
        'last_seen': localJoinNowMs,
      });
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L3050', e, stackTrace: st);
    }
    final own = await db.query('devices',
        where: 'id = ?', whereArgs: [ourId], limit: 1);
    if (own.isNotEmpty) {
      try {
        final nowMs = effectiveJoinedAtMs;
        final nowIso = DateTime.fromMillisecondsSinceEpoch(nowMs).toIso8601String();
        await db.update(
          'devices',
          {
            'last_sync_at': nowIso,
            'last_seen_at': nowIso,
            'updated_at': nowIso,
            'revoked_at': '',
            'expelled_at': '',
            'is_paired': 1,
          },
          where: 'id = ?',
          whereArgs: [ourId],
        );
        await _putJson(
            '$root/roster/${Uri.encodeComponent(ourId)}.json',
            {
              ..._safeDeviceRow(own.first),
              if (activeMemberUid.isNotEmpty) 'uid': activeMemberUid,
              'status': 'active',
              'revoked': false,
              'fingerprint': myFp,
              'hw_fingerprint': myFp,
              'joined_at_ms': nowMs,
              'last_seen': nowMs,
              'lastSeenAt': nowMs,
              'last_synced_time': nowMs,
              'last_sync_at': nowIso,
              'last_seen_at': nowIso,
              'updated_at': nowIso,
              'is_paired': 1,
              'is_owner': 0,
              'revoked_at': '',
              'expelled_at': '',
              'user_id': memberUid,
              'user_role': assignedRole.code,
              'user_permissions': memberPermStr,
            },
            timeout: const Duration(seconds: 20));
        if (activeMemberUid.isNotEmpty &&
            !activeMemberUid.startsWith('email:')) {
          try {
            final existingMem = await _getJson(
                '$root/members/${Uri.encodeComponent(activeMemberUid)}.json');
            if (existingMem == null) {
              await _putJson(
                '$root/members/${Uri.encodeComponent(activeMemberUid)}.json',
                {
                  'role': assignedRole.code,
                  'uid': activeMemberUid,
                  'deviceId': ourId,
                  'joined_at': {'.sv': 'timestamp'},
                },
                timeout: const Duration(seconds: 15),
                refreshOnReject: false,
              );
            }
          } catch (e, st) {
            DiagnosticLogger.instance.recordError('cloud_join.L3113', e, stackTrace: st);
          }
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('cloud_join.L3115', e, stackTrace: st);
      }
    }

    // 🔒 تحديث فهرس الأجهزة السحابي فوراً: تسجيل هذا الجهاز كعضو في المساحة الجديدة
    // حتى لا يعيده استرداد العتاد الصامت (WorkspaceRecovery) لمساحته الفردية القديمة.
    try {
      await DeviceRegistry.upsertBinding(repo,
          backendUrl: url, force: true);
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L3123', e, stackTrace: st);
    }

    // (PR-3+) حجز بادئة الجهاز في السحابة لمنع تصادم أرقام السندات والفواتير
    try {
      await reserveDevicePrefixInCloud(repo,
          backendUrl: url, workspaceId: workspaceId, deviceId: ourId);
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L3129', e, stackTrace: st);
    }

    // الدعوة تُستخدم مرة واحدة (حُذفت مبكراً؛ هذا حذف احتياطي idempotent).
    try {
      await _delete('$root/invites/$tok.json');
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L3134', e, stackTrace: st);
    }
    // تأكيد أن اتصال قاعدة البيانات نشط ومفتوح بعد اكتمال استيراد نسخة المجموعة.
    try {
      final finalDb = await repo.database;
      if (!finalDb.isOpen && !repo.hasCustomDatabaseProvider) {
        await AppDatabase.instance.openForWorkspace(workspaceId);
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L3141', e, stackTrace: st);
    }
  }

  // ==================== سجل الأجهزة السحابي (roster) ====================

  /// دمج + رفع سجل الأجهزة. تُستدعى مع كل سحب سحابي:
  ///  - الدمج: أي سجل سحابي أحدث من المحلي (updated_at) يُطبَّق محلياً
  ///    (بلا مساس بأسرار المصادقة المحلية ولا بملكية جهازنا).
  ///  - الرفع: المدير يرفع سجلات كل الأجهزة التي تغيّرت، والعضو يرفع سجله فقط.
  static final Map<String, Future<bool>> _syncRosterInFlight = {};
  static final Set<String> _syncRosterRerun = {};

  static Future<bool> syncRoster(
    Repo repo,
    Database db, {
    required String backendUrl,
    required String workspaceId,
  }) async {
    final key = '${backendUrl.trim()}|${workspaceId.trim()}';
    final existing = _syncRosterInFlight[key];
    if (existing != null) {
      _syncRosterRerun.add(key);
      return existing;
    }
    Future<bool> run() async {
      var changed = false;
      do {
        _syncRosterRerun.remove(key);
        final c = await _syncRosterImpl(
          repo,
          db,
          backendUrl: backendUrl,
          workspaceId: workspaceId,
        );
        if (c) changed = true;
      } while (_syncRosterRerun.contains(key));
      return changed;
    }
    final fut = run();
    _syncRosterInFlight[key] = fut;
    try {
      return await fut;
    } finally {
      if (identical(_syncRosterInFlight[key], fut)) {
        _syncRosterInFlight.remove(key);
      }
      _syncRosterRerun.remove(key);
    }
  }

  /// يعلّق (`status = 'parked'`) أي ورديات مفتوحة تعود لأجهزة مطرودة/موقوفة/مفصولة
  /// أو يتيمة بلا جهاز، وكذلك يبقي أحدث وردية مفتوحة فقط لكل جهاز ويعلّق التكرارات الأقدم.
  @visibleForTesting
  static Future<int> parkOrphanedWorkShiftsForWorkspace(
    Database db, {
    required String workspaceId,
    String ownerDeviceId = '',
  }) async {
    try {
      final openShifts = await db.query(
        'work_shifts',
        where: "workspace_id = ? AND status = 'open'",
        whereArgs: [workspaceId],
        orderBy: 'opened_at DESC, id DESC',
      );
      if (openShifts.isEmpty) return 0;

      final devRows = await db.query(
        'devices',
        columns: ['id', 'is_paired', 'revoked_at', 'expelled_at'],
        where: 'workspace_id = ?',
        whereArgs: [workspaceId],
      );
      final activeDevIds = <String>{};
      final inactiveDevIds = <String>{};
      for (final d in devRows) {
        final did = '${d['id'] ?? ''}'.trim();
        if (did.isEmpty) continue;
        final isPaired = ((d['is_paired'] as num?)?.toInt() ?? 0) == 1;
        final revoked = '${d['revoked_at'] ?? ''}'.trim().isNotEmpty;
        final expelled = '${d['expelled_at'] ?? ''}'.trim().isNotEmpty;
        if (isPaired && !revoked && !expelled) {
          activeDevIds.add(did);
        } else {
          inactiveDevIds.add(did);
        }
      }

      final nowIso = DateTime.now().toIso8601String();
      final seenOpenByDev = <String>{};
      var parked = 0;

      for (final row in openShifts) {
        final sid = (row['id'] as num?)?.toInt();
        if (sid == null) continue;
        final devId = '${row['device_id'] ?? ''}'.trim();
        if (ownerDeviceId.isNotEmpty && devId == ownerDeviceId) {
          // لا نعلّق وردية المالك نفسه إلا إذا كان هناك تكرار أقدم لنفس جهازه.
          if (!seenOpenByDev.add(devId)) {
            final curNotes = '${row['notes'] ?? ''}'.trim();
            final note = curNotes.isEmpty
                ? 'تعليق تلقائي: وردية مكررة أقدم'
                : '$curNotes | تعليق تلقائي: وردية مكررة أقدم';
            await db.update(
              'work_shifts',
              {'status': 'parked', 'notes': note, 'updated_at': nowIso},
              where: 'id = ?',
              whereArgs: [sid],
            );
            parked++;
          }
          continue;
        }

        String? reason;
        if (devId.isEmpty) {
          reason = 'تعليق تلقائي: وردية يتيمة بلا جهاز';
        } else if (inactiveDevIds.contains(devId)) {
          reason = 'تعليق تلقائي: جهاز غير نشط أو مطرود';
        } else if (devRows.isNotEmpty && !activeDevIds.contains(devId)) {
          reason = 'تعليق تلقائي: جهاز مستبدل أو خارج السجل';
        } else if (!seenOpenByDev.add(devId)) {
          reason = 'تعليق تلقائي: وردية مكررة أقدم';
        }

        if (reason != null) {
          final curNotes = '${row['notes'] ?? ''}'.trim();
          final nextNotes = curNotes.isEmpty ? reason : '$curNotes | $reason';
          await db.update(
            'work_shifts',
            {'status': 'parked', 'notes': nextNotes, 'updated_at': nowIso},
            where: 'id = ?',
            whereArgs: [sid],
          );
          parked++;
        }
      }
      return parked;
    } catch (e, st) {
      DiagnosticLogger.instance.recordError(
        'cloud_join.parkOrphanedWorkShiftsForWorkspace',
        e,
        stackTrace: st,
      );
      return 0;
    }
  }

  static Future<bool> _trimExcessUsersOnDevice(
    Database db,
    String peerDevId,
    int keepUid,
    String upd,
  ) async {
    final peersOnDev = await db.query(
      'users',
      columns: const ['id', 'is_me', 'role', 'updated_at'],
      where:
          "device_id = ? AND id != ? AND active = 1 AND COALESCE(TRIM(deleted_at), '') = ''",
      whereArgs: [peerDevId, keepUid],
      orderBy:
          "CASE WHEN COALESCE(is_me, 0) = 1 THEN 0 WHEN role = 'admin' THEN 1 ELSE 2 END, updated_at DESC, id DESC",
    );
    if (peersOnDev.length <= 1) return false;
    var trimmed = false;
    for (final extra in peersOnDev.skip(1)) {
      final extraIsMe = ((extra['is_me'] as num?)?.toInt() ?? 0) == 1;
      final extraRole = '${extra['role'] ?? ''}'.trim();
      if (extraIsMe || extraRole == 'admin') continue;
      final extraId = extra['id'];
      if (extraId == null) continue;
      final count = await db.update(
        'users',
        {
          'active': 0,
          'deleted_at': upd,
          'updated_at': upd,
        },
        where: 'id = ? AND COALESCE(is_me, 0) = 0',
        whereArgs: [extraId],
      );
      if (count > 0) trimmed = true;
    }
    return trimmed;
  }

  static Future<bool> _syncRosterImpl(
    Repo repo,
    Database db, {
    required String backendUrl,
    required String workspaceId,
  }) async {
    final root = _root(backendUrl, workspaceId);
    final stSync = await repo.settings();
    final ourId = stSync['sync.deviceId'] ?? '';
    if (ourId.isEmpty) return false;
    final joinedAtMs =
        int.tryParse((stSync['sync.joinedAtMs'] ?? '').trim()) ?? 0;
    final isOwner = await repo.isWorkspaceOwner();
    final canManage = isOwner;
    var changed = false;
    final coOwnerIds = <String>{};

    Future<bool> isAssignablePeerUserId(int candidateUid, String peerDevId) async {
      try {
        final uRows = await db.query(
          'users',
          columns: ['is_me', 'role'],
          where: 'id = ?',
          whereArgs: [candidateUid],
          limit: 1,
        );
        if (uRows.isEmpty) return false;
        final isMeRow = ((uRows.first['is_me'] as num?)?.toInt() ?? 0) == 1;
        final uRole = '${uRows.first['role'] ?? ''}'.trim().toLowerCase();
        if (isMeRow || uRole == 'admin' || uRole == 'owner') return false;
        final shared = await db.query(
          'devices',
          columns: ['id'],
          where: 'user_id = ? AND id <> ?',
          whereArgs: [candidateUid, peerDevId],
          limit: 1,
        );
        return shared.isEmpty;
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('cloud_join.isAssignablePeerUserId', e, stackTrace: st);
        return false;
      }
    }

    Future<void> syncUserFromRoster(
      Map<String, Object?> r, {
      required bool isSelf,
      required String localWs,
      required String fallbackUpd,
      String rosterDeviceId = '',
    }) async {
      final rawUid = r['user_id'];
      final uid = rawUid is int ? rawUid : int.tryParse('${rawUid ?? ''}');
      final roleCode = normalizeRosterUserRoleCode(r['user_role']);
      if (uid == null || roleCode.isEmpty) return;
      if (isOwner && isSelf) return;
      final peerDevId = rosterDeviceId.trim().isNotEmpty
          ? rosterDeviceId.trim()
          : '${r['device_id'] ?? r['id'] ?? ''}'.trim();
      final role = UserRole.values.firstWhere(
        (x) => x.code == roleCode,
        orElse: () => UserRole.cashier,
      );
      if (!isOwner && role == UserRole.admin) return;
      final rawPerms = '${r['user_permissions'] ?? ''}'.trim();
      final permStr = rawPerms.isNotEmpty
          ? normalizePermCsv(rawPerms)
          : normalizePermCsv(defaultPerms(role)
              .entries
              .where((e) => e.value)
              .map((e) => e.key)
              .join(','));
      final remRoleUpdMs = parseSyncMs(r['role_updated_at_ms']);
      var roleAcceptedForUser = true;
      final devName = '${r['name'] ?? 'عضو'}'.trim();
      final upd = fallbackUpd.isNotEmpty
          ? fallbackUpd
          : DateTime.now().toIso8601String();
      try {
        final existing = await db.query('users',
            where: 'id = ?', whereArgs: [uid], limit: 1);
        if (existing.isEmpty) {
          if (isSelf && !isOwner) {
            await db.update('users', {'is_me': 0});
          }
          await db.insert(
            'users',
            {
              'id': uid,
              'name': devName.isEmpty ? 'مستخدم جديد' : devName,
              'role': role.code,
              'pin': '',
              'password': '',
              'permissions': permStr,
              'device_id': peerDevId,
              'is_me': (isSelf && !isOwner) ? 1 : 0,
              'active': 1,
              'workspace_id': localWs,
              'deleted_at': '',
              'created_at': upd,
              'updated_at': upd,
            },
            conflictAlgorithm: ConflictAlgorithm.ignore,
          );
          if (peerDevId.isNotEmpty) {
            await _trimExcessUsersOnDevice(db, peerDevId, uid, upd);
          }
          changed = true;
        } else if (!isOwner) {
          // المدير هو مصدر الحقيقة لتعيين الأدوار والصلاحيات، فلا نسمح لـ roster السحابي
          // بالكتابة العكسية فوق جدول users لدى المدير وإلغاء تعديلاته قبل رفعها.
          final curRole = '${existing.first['role'] ?? ''}';
          final curUpd = '${existing.first['updated_at'] ?? ''}';
          final curDevId = '${existing.first['device_id'] ?? ''}'.trim();
          final curUpdMs = parseSyncMs(curUpd);
          final updMs = parseSyncMs(upd);
          final curName = '${existing.first['name'] ?? ''}'.trim();
          final shouldSyncName = isCustomDeviceName(devName) &&
              (isPlaceholderDeviceName(curName) ||
                  (updMs > 0 && curUpdMs > 0
                      ? updMs >= curUpdMs
                      : upd.compareTo(curUpd) >= 0));
          final needsDeviceBind = peerDevId.isNotEmpty && curDevId.isEmpty;
          final curPermsNorm = normalizePermCsv(existing.first['permissions']);
          final isIncomingRoleFresher = curUpdMs == 0 ||
              shouldAdoptRemoteRosterRole(
                hasValidRemoteRole: roleCode.isNotEmpty,
                remoteRoleUpdMs: remRoleUpdMs,
                localUserUpdMs: curUpdMs,
              );
          roleAcceptedForUser = isIncomingRoleFresher;
          final roleOrPermsChanged = isIncomingRoleFresher &&
              (curRole != role.code || curPermsNorm != permStr);
          if (roleOrPermsChanged || shouldSyncName || needsDeviceBind) {
            final nextUpdatedAt = roleOrPermsChanged && remRoleUpdMs > 0
                ? DateTime.fromMillisecondsSinceEpoch(remRoleUpdMs)
                    .toIso8601String()
                : (curUpd.isNotEmpty ? curUpd : upd);
            final patch = <String, Object?>{
              if (isIncomingRoleFresher) 'role': role.code,
              if (isIncomingRoleFresher) 'permissions': permStr,
              if (shouldSyncName) 'name': devName,
              if (needsDeviceBind) 'device_id': peerDevId,
              'active': 1,
              'deleted_at': '',
              'updated_at': nextUpdatedAt,
            };
            if (isSelf) {
              await db.update('users', {'is_me': 0});
              patch['is_me'] = 1;
            }
            await db.update('users', patch,
                where: 'id = ?', whereArgs: [uid]);
            changed = true;
          }
          if (peerDevId.isNotEmpty) {
            if (await _trimExcessUsersOnDevice(db, peerDevId, uid, upd)) {
              changed = true;
            }
          }
        } else if (isOwner && !isSelf) {
          // تقارب أجهزة المالك المتعددة (مثل البلس وv2): يعتمد التحديث الأحدث زمنياً دون كسر صلاحيات المالك.
          final curRole = '${existing.first['role'] ?? ''}';
          final curPerms = '${existing.first['permissions'] ?? ''}';
          final curUpd = '${existing.first['updated_at'] ?? ''}';
          final curDevId = '${existing.first['device_id'] ?? ''}'.trim();
          final curUpdMs = parseSyncMs(curUpd);
          final updMs = parseSyncMs(upd);
          final curName = '${existing.first['name'] ?? ''}'.trim();
          final shouldSyncName = isCustomDeviceName(devName) &&
              devName != curName &&
              (isPlaceholderDeviceName(curName) ||
                  (updMs > 0 && curUpdMs > 0
                      ? updMs >= curUpdMs
                      : upd.compareTo(curUpd) >= 0));
          final needsDeviceBind = peerDevId.isNotEmpty && curDevId.isEmpty;
          final isStrictlyNewerRole = shouldAdoptRemoteRosterRole(
                hasValidRemoteRole: roleCode.isNotEmpty,
                remoteRoleUpdMs: remRoleUpdMs,
                localUserUpdMs: curUpdMs,
              ) &&
              (curRole != role.code || normalizePermCsv(curPerms) != permStr);
          if (shouldSyncName || needsDeviceBind || isStrictlyNewerRole) {
            await db.update(
              'users',
              {
                if (isStrictlyNewerRole) 'role': role.code,
                if (isStrictlyNewerRole) 'permissions': permStr,
                if (shouldSyncName) 'name': devName,
                if (needsDeviceBind) 'device_id': peerDevId,
                if (isStrictlyNewerRole || curUpd.isEmpty)
                  'updated_at': isStrictlyNewerRole
                      ? DateTime.fromMillisecondsSinceEpoch(remRoleUpdMs)
                          .toIso8601String()
                      : upd,
              },
              where: 'id = ? AND COALESCE(is_me, 0) = 0',
              whereArgs: [uid],
            );
            if (isStrictlyNewerRole) {
              final uEm = '${existing.first['email'] ?? ''}'.trim().toLowerCase();
              final effEm = uEm.isNotEmpty ? uEm : 'user_$uid@local';
              final eff = deriveFromRolePerms(effEm, role.code, permStr);
              await repo.upsertUserPermission(
                email: effEm,
                role: eff.role,
                userId: uid,
                canDiscount: eff.canDiscount || permStr.contains('edit_tx'),
                canDeleteTx: eff.canDeleteTx,
                canViewReports: eff.canViewReports,
                canManageItems: eff.canManageItems || permStr.contains('edit_tx'),
                sync: false,
              );
            }
            changed = true;
          }
          if (peerDevId.isNotEmpty) {
            if (await _trimExcessUsersOnDevice(db, peerDevId, uid, upd)) {
              changed = true;
            }
          }
        }
        if (isSelf && !isOwner) {
          await db.update('devices', {
            'user_id': uid,
            'is_paired': 1,
            'updated_at': upd,
          }, where: 'id = ?', whereArgs: [ourId]);

          if (roleAcceptedForUser) {
            final email = '${existing.isNotEmpty ? existing.first['email'] ?? '' : ''}'.trim().toLowerCase();
            final effectiveEm = email.isNotEmpty ? email : 'user_$uid@local';
            try {
              await db.delete(
                'user_permissions',
                where: 'user_id = ? AND user_email != ?',
                whereArgs: [uid, effectiveEm],
              );
            } catch (e, st) {
              DiagnosticLogger.instance.recordError('cloud_join.L3375', e, stackTrace: st);
            }
            await repo.upsertUserPermission(
              email: effectiveEm,
              role: role.code,
              userId: uid,
              canDiscount: permStr.contains('discount') || permStr.contains('edit_tx') || roleGrantsAdvanced(role),
              canDeleteTx: permStr.contains('delete_tx'),
              canViewReports: permStr.contains('view_reports'),
              canManageItems: permStr.contains('manage_items') || permStr.contains('items') || permStr.contains('edit_tx') || roleGrantsAdvanced(role),
              sync: false,
            );
          }
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('cloud_join.L3387', e, stackTrace: st);
      }
    }

    Future<Map<String, dynamic>?> fetchMergedCloudRoster() async {
      final results = await Future.wait<Map<String, dynamic>?>([
        _getJson('$root/roster.json').catchError((_) => null),
        _getJson('$root/devices.json').catchError((_) => null),
        _getJson('$root/members.json').catchError((_) => null),
      ]);
      return mergeCloudRosterMaps(
        rosterMap: results[0],
        devicesMap: results[1],
        membersMap: results[2],
      );
    }

    // 1) الدمج من السحابة (/roster + /devices + /members لضمان ظهور كافة الأجهزة المعتمدة حتى بعد مسح البيانات).
    Map<String, dynamic>? remote;
    try {
      remote = await fetchMergedCloudRoster();
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L3407', e, stackTrace: st);
      remote = null;
    }
    if (remote != null && remote.isNotEmpty) {
      final localWs = workspaceId.isNotEmpty && workspaceId != 'default'
          ? workspaceId
          : await repo.activeWorkspaceId();
      await AppDatabase.ensureWorkspaceRow(db, localWs);
      final wsOwnerRows = await db.query(
        'workspaces',
        columns: ['owner_email', 'owner_google_id'],
        where: 'id = ?',
        whereArgs: [localWs],
        limit: 1,
      );
      final trustedOwnerEmail = ((wsOwnerRows.isNotEmpty
                  ? wsOwnerRows.first['owner_email']
                  : null) ??
              stSync['account.email'] ??
              stSync['email'] ??
              stSync['account.lastOwnerEmail'] ??
              '')
          .toString()
          .trim()
          .toLowerCase();
      final trustedOwnerUid = ((wsOwnerRows.isNotEmpty
                  ? wsOwnerRows.first['owner_google_id']
                  : null) ??
              stSync['account.uid'] ??
              stSync['account.lastOwnerUid'] ??
              '')
          .toString()
          .trim();
      final localRows = await db.query('devices', where: 'workspace_id = ?', whereArgs: [localWs]);
      final localById = {
        for (final r in localRows) '${r['id']}': Map<String, Object?>.from(r)
      };
      var sawNewPeer = false;
      for (final entry in remote.entries) {
        final v = entry.value;
        if (v is! Map) continue;
        final r = Map<String, Object?>.from(v);
        final id = '${r['id'] ?? entry.key}';
        if (id.isEmpty) continue;
        final remoteUpd = '${r['updated_at'] ?? ''}';
        final remoteSyncMs = [
          parseSyncMs(r['last_synced_time']),
          parseSyncMs(r['last_sync_at']),
        ].reduce((a, b) => a > b ? a : b);
        final remoteSeenMs = [
          parseSyncMs(r['last_seen_at']),
          parseSyncMs(r['last_seen']),
          parseSyncMs(r['lastSeenAt']),
          remoteSyncMs,
        ].reduce((a, b) => a > b ? a : b);
        final local = localById[id];
        if (id == ourId) {
          // سجلنا: المدير هو المرجع في التعيين/التسمية/الحظر/الطرد فقط.
          // المالك لا يُغيَّر اسمه أو دوره محلياً بروستير قادم من السحابة.
          if (local == null) continue;
          final localUpd = '${local['updated_at'] ?? ''}';
          var remoteRevokedOrExpelled =
              '${r['revoked_at'] ?? ''}'.trim().isNotEmpty ||
                  '${r['expelled_at'] ?? ''}'.trim().isNotEmpty ||
                  _isUnpairedValue(r['is_paired']) ||
                  '${r['status'] ?? ''}' == 'expelled';
          final pullEffJoinedMs = joinedAtMs > 0
              ? joinedAtMs
              : parseSyncMs(local['created_at']);
          if (!isOwner && remoteRevokedOrExpelled && pullEffJoinedMs > 0) {
            final remEvictMs = extractEvictionTimeMs(r);
            final cutoff = joinedAtMs > 0
                ? pullEffJoinedMs + 5000
                : pullEffJoinedMs - 60000;
            if ((joinedAtMs > 0 && remEvictMs == 0) ||
                (remEvictMs > 0 && remEvictMs <= cutoff)) {
              // وسم طرد أقدم من انضمامنا المعتمد — لا نطرد أنفسنا
              remoteRevokedOrExpelled = false;
              continue;
            }
          }
          if (!isOwner && !remoteRevokedOrExpelled) {
            await syncUserFromRoster(
              r,
              isSelf: true,
              localWs: localWs,
              fallbackUpd: remoteUpd,
              rosterDeviceId: id,
            );
          }
          final remoteUpdMs = parseSyncMs(remoteUpd);
          final localUpdMs = parseSyncMs(localUpd);
          var selfRenameAtMs = 0;
          try {
            final rrRows = await db.query(
              'sync_meta',
              columns: ['value'],
              where: 'key = ?',
              whereArgs: ['selfRenameAtMs:$ourId'],
              limit: 1,
            );
            if (rrRows.isNotEmpty) {
              selfRenameAtMs =
                  int.tryParse('${rrRows.first['value'] ?? ''}'.trim()) ?? 0;
            }
          } catch (e, st) {
            DiagnosticLogger.instance.recordError('cloud_join.L3512', e, stackTrace: st);
          }
          final effLocalMs =
              localUpdMs > selfRenameAtMs ? localUpdMs : selfRenameAtMs;
          if (!(!isOwner && remoteRevokedOrExpelled) &&
              remoteUpdMs <= effLocalMs) {
            continue;
          }
          final nowIso = DateTime.now().toUtc().toIso8601String();
          final patch = <String, Object?>{
            'revoked_at': '${r['revoked_at'] ?? ''}'.trim().isNotEmpty
                ? '${r['revoked_at']}'
                : (remoteRevokedOrExpelled ? nowIso : ''),
            'expelled_at': '${r['expelled_at'] ?? ''}'.trim().isNotEmpty
                ? '${r['expelled_at']}'
                : ('${r['status'] ?? ''}' == 'expelled' ? nowIso : ''),
            'is_paired': remoteRevokedOrExpelled
                ? 0
                : (r['is_paired'] ?? local['is_paired']),
            'updated_at': remoteUpd.isEmpty ? nowIso : remoteUpd,
          };
          if (!isOwner && !remoteRevokedOrExpelled) {
            // (الملاحظة 2) منع الكتابة الفوقية لاسم الجهاز المحلي بالبيانات السحابية الدورية القديمة
            final localName = '${local['name'] ?? ''}'.trim();
            final remoteName = '${r['name'] ?? ''}'.trim();
            final hasCustomLocalName = isCustomDeviceName(localName);
            final isValidRemoteName = isCustomDeviceName(remoteName);
            final recentlySelfRenamed = selfRenameAtMs > 0 &&
                DateTime.now().millisecondsSinceEpoch - selfRenameAtMs < 60000;
            if (isValidRemoteName &&
                !recentlySelfRenamed &&
                (remoteUpdMs > effLocalMs || !hasCustomLocalName)) {
              patch['name'] = remoteName;
              await repo.setSetting('sync.deviceName', remoteName);
            } else if (hasCustomLocalName) {
              patch['name'] = localName;
            } else {
              patch['name'] = isValidRemoteName ? remoteName : localName;
            }
            final rawUid = r['user_id'];
            final uid = rawUid is int ? rawUid : int.tryParse('${rawUid ?? ''}');
            if (uid != null) {
              final uHit = await db.query('users',
                  columns: ['id'], where: 'id = ?', whereArgs: [uid], limit: 1);
              if (uHit.isNotEmpty) {
                patch['user_id'] = uid;
              }
            }
          }
          final wasLocallyExpelledOrRevoked =
              '${local['revoked_at'] ?? ''}'.trim().isNotEmpty ||
                  '${local['expelled_at'] ?? ''}'.trim().isNotEmpty ||
                  ((local['is_paired'] as num?)?.toInt() ?? 1) == 0;
          var hadSelfRevokedFlag = false;
          if (!isOwner && !remoteRevokedOrExpelled) {
            try {
              final srRows = await db.query(
                'sync_meta',
                columns: ['value'],
                where: 'key = ?',
                whereArgs: ['selfRevoked'],
                limit: 1,
              );
              hadSelfRevokedFlag =
                  srRows.isNotEmpty && '${srRows.first['value'] ?? ''}' == '1';
            } catch (e, st) {
              DiagnosticLogger.instance.recordError('cloud_join.L3576', e, stackTrace: st);
            }
          }
          final reinstatedAtStr = '${r['reinstated_at'] ?? ''}'.trim();
          final reinstatedMs = parseSyncMs(reinstatedAtStr);
          final localReinstatedMs =
              parseSyncMs((await repo.settings())['sync.lastReinstatedAt']);
          final needsCleanSlateReentry = !isOwner &&
              !remoteRevokedOrExpelled &&
              (wasLocallyExpelledOrRevoked ||
                  hadSelfRevokedFlag ||
                  (reinstatedMs > 0 && reinstatedMs > localReinstatedMs));

          try {
            await db.update(
              'devices',
              patch,
              where: 'id = ?',
              whereArgs: [id],
            );
            if (!isOwner && remoteRevokedOrExpelled) {
              await db.insert(
                'sync_meta',
                {'key': 'selfRevoked', 'value': '1'},
                conflictAlgorithm: ConflictAlgorithm.replace,
              );
            } else if (!isOwner && !remoteRevokedOrExpelled) {
              await db.delete(
                'sync_meta',
                where: 'key = ?',
                whereArgs: ['selfRevoked'],
              );
            }
            changed = true;
          } catch (e, st) {
            DiagnosticLogger.instance.recordError('cloud_join.L3609', e, stackTrace: st);
          }
          if (needsCleanSlateReentry) {
            try {
              await repo.wipeLocalAndImportCloudSnapshot();
              if (reinstatedAtStr.isNotEmpty) {
                await repo.setSetting('sync.lastReinstatedAt', reinstatedAtStr);
              }
            } catch (e, st) {
              DiagnosticLogger.instance.recordError('cloud_join.L3616', e, stackTrace: st);
            }
          }
          continue;
        }
        final remoteExpelled = '${r['expelled_at'] ?? ''}'.trim().isNotEmpty ||
            '${r['revoked_at'] ?? ''}'.trim().isNotEmpty ||
            _isUnpairedValue(r['is_paired']) ||
            '${r['status'] ?? ''}' == 'expelled';
        // رصد أجهزة المالك الشريكة المعتمدة (نفس owner_uid أو owner_email الخاص بالمالك)
        final remoteClaimsOwner = r['is_owner'] == 1 ||
            r['is_owner'] == true ||
            '${r['is_owner'] ?? 0}' == '1' ||
            '${r['role'] ?? ''}' == 'owner';
        if (!remoteExpelled && remoteClaimsOwner) {
          final remOwnerEmail =
              '${r['owner_email'] ?? r['email'] ?? ''}'.trim().toLowerCase();
          final remOwnerUid = '${r['owner_uid'] ?? r['uid'] ?? ''}'.trim();
          final uidMatch = trustedOwnerUid.isNotEmpty &&
              !trustedOwnerUid.startsWith('email:') &&
              remOwnerUid.isNotEmpty &&
              remOwnerUid == trustedOwnerUid;
          final emailMatch = trustedOwnerEmail.isNotEmpty &&
              trustedOwnerEmail.contains('@') &&
              remOwnerEmail.isNotEmpty &&
              remOwnerEmail == trustedOwnerEmail;
          if (uidMatch || emailMatch) {
            coOwnerIds.add(id);
          }
        }
        // حماية حاسمة ضد عودة العضو المطرود محلياً (Ghost Re-entry Guard):
        // إذا كان المدير قد طرد هذا الجهاز وسجّل `deviceExpelled:$id` في الإعدادات المحلية،
        // لا نسمح لنسخة سحابية قديمة في `/roster` بإعادة إدراجه في جدول `devices` المحلي
        // إلا إذا انضم مجدداً بموافقة أحدث صريحة (`approved_at_ms` / `reinstated_at` > وقت الطرد).
        final localExpelledIso =
            (stSync['deviceExpelled:$id'] ?? stSync['deviceRevoked:$id'] ?? '')
                .trim();
        final localExpelledMs = parseSyncMs(localExpelledIso);
        final remoteApprovedMs = [
          parseSyncMs(r['approved_at_ms']),
          parseSyncMs(r['reinstated_at']),
          parseSyncMs(r['joined_at_ms']),
        ].reduce((a, b) => a > b ? a : b);
        if (localExpelledMs > 0 &&
            (remoteApprovedMs == 0 ||
                remoteApprovedMs <= localExpelledMs + 2000)) {
          if (canManage) {
            final encExpelled = Uri.encodeComponent(id);
            unawaited(_delete('$root/roster/$encExpelled.json'));
            unawaited(_delete('$root/devices/$encExpelled.json'));
          }
          continue;
        }
        if (local == null && remoteExpelled) {
          // لا نعيد إدراج جهاز مطرود/محظور في جدول devices المحلي ولا ننشئ له مستخدم ظل
          continue;
        }
        if (local == null &&
            r['is_paired'] == null &&
            '${r['name'] ?? ''}'.trim().isEmpty) {
          // تجاهل أي عقدة جزئية يتيمة لا تمثل سجل جهاز مكتمل
          continue;
        }
        if (!remoteExpelled) {
          await syncUserFromRoster(
            r,
            isSelf: false,
            localWs: localWs,
            fallbackUpd: remoteUpd,
            rosterDeviceId: id,
          );
        }
        if (local == null) {
          final row = await _sanitizeDeviceRowForDb(
            db,
            r,
            fallbackWorkspaceId: localWs,
          );
          row['id'] = id;
          row['workspace_id'] = localWs;
          // نحافظ محلياً على صف is_owner = 1 لجهازنا المالك فقط (قاعدة EMAIL-03) بينما يُحفظ coOwnerDeviceIds في sync_meta
          if (isOwner) {
            row['is_owner'] = 0;
            final rawInsUid = row['user_id'];
            final insUid = rawInsUid is int
                ? rawInsUid
                : int.tryParse('${rawInsUid ?? ''}');
            if (insUid != null &&
                !(await isAssignablePeerUserId(insUid, id))) {
              row.remove('user_id');
            }
          }
          row['is_paired'] = remoteExpelled ? 0 : 1;
          row['revoked_at'] = '${r['revoked_at'] ?? ''}';
          row['expelled_at'] = '${r['expelled_at'] ?? ''}';
          row['name'] = '${row['name'] ?? r['name'] ?? 'مستخدم جديد'}';
          row['created_at'] =
              '${r['created_at'] ?? DateTime.now().toIso8601String()}';
          row['updated_at'] = remoteUpd.isEmpty
              ? DateTime.now().toIso8601String()
              : remoteUpd;
          try {
            await db.insert('devices', row,
                conflictAlgorithm: ConflictAlgorithm.ignore);
            changed = true;
            sawNewPeer = true;
          } catch (e, st) {
            DiagnosticLogger.instance.recordError('cloud_join.L3711', e, stackTrace: st);
          }
        } else {
          final localUpd = '${local['updated_at'] ?? ''}';
          final localSyncMs = parseSyncMs(local['last_sync_at']);
          final localSeenMs = parseSyncMs(local['last_seen_at']);
          final localActive = (local['is_paired'] as int? ?? 0) == 1 &&
              '${local['revoked_at'] ?? ''}'.isEmpty &&
              '${local['expelled_at'] ?? ''}'.isEmpty;
          final isolatedBySelf =
              '${r['isolation_reason'] ?? ''}' == 'joined_another_workspace';
          // حماية المدير: إذا كان العضو نشطاً ومعتمداً لدى المدير محلياً، لا نسمح
          // لنسخة سحابية قديمة/يتيمة بطرده على جهاز المدير إلا إذا عزل العضو نفسه.
          if (isOwner && localActive && remoteExpelled && !isolatedBySelf) {
            continue;
          }
          final remoteAppVer = extractDeviceAppVersion(r);
          final localAppVer = '${local['app_version'] ?? ''}'.trim();
          final remotePlat = extractDevicePlatform(r);
          final localPlat = '${local['platform'] ?? ''}'.trim();
          final appVerChanged =
              remoteAppVer.isNotEmpty && remoteAppVer != localAppVer;
          final platformChanged =
              remotePlat.isNotEmpty && remotePlat != localPlat;
          if (remoteUpd.compareTo(localUpd) <= 0) {
            // حتى لو لم يتغير updated_at، نلتقط تقدم مؤشر المزامنة (last_synced_time)
            // وآخر ظهور للعضو وإصدار التطبيق والمنصة محلياً دون أي طلبات إضافية.
            if (remoteSyncMs > localSyncMs ||
                remoteSeenMs > localSeenMs ||
                appVerChanged ||
                platformChanged) {
              final cursorPatch = <String, Object?>{};
              if (remoteSyncMs > localSyncMs) {
                cursorPatch['last_sync_at'] =
                    DateTime.fromMillisecondsSinceEpoch(remoteSyncMs)
                        .toIso8601String();
              }
              if (remoteSeenMs > localSeenMs) {
                cursorPatch['last_seen_at'] =
                    DateTime.fromMillisecondsSinceEpoch(remoteSeenMs)
                        .toIso8601String();
              }
              if (appVerChanged) {
                cursorPatch['app_version'] = remoteAppVer;
              }
              if (platformChanged) {
                cursorPatch['platform'] = remotePlat;
              }
              if (cursorPatch.isNotEmpty) {
                try {
                  await db.update('devices', cursorPatch,
                      where: 'id = ?', whereArgs: [id]);
                  changed = true;
                } catch (e, st) {
                  DiagnosticLogger.instance.recordError('cloud_join.L3763', e, stackTrace: st);
                }
              }
            }
            continue;
          }
          final row = await _sanitizeDeviceRowForDb(
            db,
            r,
            fallbackWorkspaceId: localWs,
          );
          final bestSyncMs =
              remoteSyncMs > localSyncMs ? remoteSyncMs : localSyncMs;
          if (bestSyncMs > 0) {
            row['last_sync_at'] =
                DateTime.fromMillisecondsSinceEpoch(bestSyncMs)
                    .toIso8601String();
          }
          final bestSeenMs =
              remoteSeenMs > localSeenMs ? remoteSeenMs : localSeenMs;
          if (bestSeenMs > 0) {
            row['last_seen_at'] =
                DateTime.fromMillisecondsSinceEpoch(bestSeenMs)
                    .toIso8601String();
          }
          row.remove('id');
          row.remove('created_at');
          // لا نلمس سرّ المصادقة المحلي (قد يكون تعلّمه عبر اقتران سابق).
          row.remove('auth_secret');
          if (remoteAppVer.isNotEmpty) {
            row['app_version'] = remoteAppVer;
          } else if (localAppVer.isNotEmpty) {
            row.remove('app_version');
          }
          if (remotePlat.isNotEmpty) {
            row['platform'] = remotePlat;
          } else if (localPlat.isNotEmpty) {
            row.remove('platform');
          }
          row['workspace_id'] = localWs;
          if (isOwner) {
            row['is_owner'] = 0;
            if (row.containsKey('user_id') && row['user_id'] != null) {
              final rawPeerUid = row['user_id'];
              final peerUid = rawPeerUid is int
                  ? rawPeerUid
                  : int.tryParse('${rawPeerUid ?? ''}');
              if (peerUid == null ||
                  !(await isAssignablePeerUserId(peerUid, id))) {
                row.remove('user_id');
              }
            }
          }
          row['revoked_at'] = '${r['revoked_at'] ?? ''}';
          row['expelled_at'] = '${r['expelled_at'] ?? ''}';
          try {
            await db.update('devices', row, where: 'id = ?', whereArgs: [id]);
            changed = true;
            // طرد كامل: انتقال القرين إلى مطرود يطهّر محادثته الفردية
            // من قوائم الدردشة لدى كل الأجهزة التي تصلها المصالحة.
            final wasExpelled =
                '${local['expelled_at'] ?? ''}'.isNotEmpty ||
                    '${local['revoked_at'] ?? ''}'.isNotEmpty;
            final nowExpelled = '${row['expelled_at'] ?? ''}'.isNotEmpty ||
                '${row['revoked_at'] ?? ''}'.isNotEmpty;
            if (nowExpelled && !wasExpelled) {
              try {
                await repo.purgePeerChat(id);
              } catch (e, st) {
                DiagnosticLogger.instance.recordError('cloud_join.L3818', e, stackTrace: st);
              }
            }
          } catch (e, st) {
            DiagnosticLogger.instance.recordError('cloud_join.L3820', e, stackTrace: st);
          }
        }
      }
      // حفظ قائمة أجهزة المالك الشريكة المعتمدة ليقبلها SovereignAuthorityGuard
      try {
        final sortedCo = coOwnerIds.toList()..sort();
        await db.insert(
          'sync_meta',
          {'key': 'coOwnerDeviceIds', 'value': sortedCo.join(',')},
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('cloud_join.L3831', e, stackTrace: st);
      }
      // مدير مستقل انضم إليه أول عضو عن بُعد → المساحة أصبحت مُدارة.
      if (isOwner && sawNewPeer) {
        final mode = await repo.workspaceMode();
        if (mode == 'standalone') {
          await db.insert(
              'sync_meta', {'key': 'workspaceMode', 'value': 'host'},
              conflictAlgorithm: ConflictAlgorithm.replace);
        }
      }
      if (isOwner) {
        final parked = await parkOrphanedWorkShiftsForWorkspace(
          db,
          workspaceId: localWs,
          ownerDeviceId: ourId,
        );
        if (parked > 0) {
          changed = true;
        }
      }
    }

    // 2) الرفع إلى السحابة (الأجهزة النشطة فقط حتى لا نعيد رفع أجهزة مطرودة إلى roster).
    // يُمنع إنشاء عقدة في السحابة قبل استكمال حقول التسجيل الإلزامية للمنشأة.
    if (isOwner && !(await SubscriptionGuard.isWorkspaceCloudReady(repo))) {
      return changed;
    }
    try {
      final stRoster = await repo.settings();
      final selfEmail =
          (stRoster['account.email'] ?? stRoster['email'] ?? '')
              .trim()
              .toLowerCase();
      final selfPhone =
          (stRoster['phone'] ?? stRoster['whatsapp'] ?? '').trim();
      final metaKey = 'lastRosterPush:$workspaceId';
      final metaRows = await db.query('sync_meta',
          where: 'key = ?', whereArgs: [metaKey], limit: 1);
      final lastPush =
          metaRows.isEmpty ? '' : '${metaRows.first['value'] ?? ''}';
      // (دفعة 56) ضمّ دور وصلاحيات المستخدم المرتبط لكل جهاز — حتى تعرض بقية
      // الأجهزة شارة الدور الصحيحة فور تغييرها من المدير أو الوكيل.
      final rows = canManage
          ? await db.rawQuery(
              "SELECT d.*, u.role AS user_role, u.permissions AS user_permissions, u.updated_at AS user_updated_at "
              "FROM devices d LEFT JOIN users u ON u.id = d.user_id "
              "WHERE COALESCE(d.revoked_at,'') = '' AND COALESCE(d.expelled_at,'') = '' AND d.is_paired = 1")
          : await db.rawQuery(
              "SELECT d.*, u.role AS user_role, u.permissions AS user_permissions, u.updated_at AS user_updated_at FROM devices d "
              "LEFT JOIN users u ON u.id = d.user_id "
              "WHERE d.id = ? AND COALESCE(d.revoked_at,'') = '' AND COALESCE(d.expelled_at,'') = '' AND d.is_paired = 1",
              [ourId]);
      final myFp = await ensureHardwareFingerprintHash(repo);
      var maxUpd = lastPush;
      for (final d in rows) {
        final devIdStr = '${d['id'] ?? ''}';
        final isTargetOwner = ((d['is_owner'] as int?) ?? 0) == 1;
        // أي جهاز غير المالك لا يكتب فوق عقدة مالك؛ وأي جهاز مالك لا يكتب فوق عقدة جهاز مالك شريك آخر.
        if (!isOwner && isTargetOwner && devIdStr != ourId) continue;
        if (devIdStr != ourId && coOwnerIds.contains(devIdStr)) continue;
        final upd = '${d['updated_at'] ?? ''}';
        final remoteEntry = remote?[devIdStr];
        if (!canManage && devIdStr == ourId) {
          final effJoinedAtMs =
              joinedAtMs > 0 ? joinedAtMs : parseSyncMs(d['created_at']);
          // صمام أمان للعضو (Heartbeat Guard): التحقق المباشر من roster و devices وشاهدة الطرد.
          // إذا غاب العضو مؤقتاً دون شاهدة طرد في /evictions: تُوقَف المزامنة مؤقتاً (revoked_at)
          // دون وسمه بطرد نهائي (expelled_at / selfRevoked) حتى لا يُحذف أو يُطرَد.
          if (remote != null && remote.isNotEmpty && remoteEntry == null) {
            final hasOwnerInRemote = remote.values.any((v) =>
                v is Map &&
                (v['is_owner'] == 1 ||
                    v['is_owner'] == true ||
                    '${v['is_owner'] ?? 0}' == '1'));
            if (hasOwnerInRemote && lastPush.isNotEmpty) {
              Map<String, dynamic>? directRoster;
              Map<String, dynamic>? directDevice;
              try {
                final checks = await Future.wait<Map<String, dynamic>?>([
                  _getJson('$root/roster/${Uri.encodeComponent(devIdStr)}.json')
                      .catchError((_) => null),
                  _getJson('$root/devices/${Uri.encodeComponent(devIdStr)}.json')
                      .catchError((_) => null),
                ]);
                directRoster = checks[0];
                directDevice = checks[1];
              } catch (e, st) {
                DiagnosticLogger.instance.recordError('cloud_join.L3907', e, stackTrace: st);
              }
              if (directRoster == null && directDevice == null) {
                final nowMs = DateTime.now().millisecondsSinceEpoch;
                final withinJoinGrace = effJoinedAtMs > 0 &&
                    (nowMs - effJoinedAtMs) < 60000;
                if (!withinJoinGrace) {
                  Map<String, dynamic>? evDirect;
                  try {
                    evDirect = await _getJson(
                        '$root/evictions/${Uri.encodeComponent(devIdStr)}.json');
                  } catch (e, st) {
                    DiagnosticLogger.instance.recordError('cloud_join.L3917', e, stackTrace: st);
                  }
                  Map<String, dynamic>? jrDirect;
                  try {
                    jrDirect = await _getJson(
                        requestPath(backendUrl, workspaceId, devIdStr));
                  } catch (e, st) {
                    DiagnosticLogger.instance.recordError('cloud_join.L3922', e, stackTrace: st);
                  }
                  final leaveApproved = jrDirect != null &&
                      '${jrDirect['status'] ?? ''}' == 'approved' &&
                      '${jrDirect['kind'] ?? ''}' == 'leave';
                  final evDirectMs =
                      evDirect == null ? 0 : extractEvictionTimeMs(evDirect);
                  final hasFreshEviction = leaveApproved ||
                      (evDirect != null &&
                          (effJoinedAtMs == 0 ||
                              evDirectMs == 0 ||
                              evDirectMs > effJoinedAtMs + 5000));
                  if (hasFreshEviction) {
                    final nowIso = DateTime.now().toIso8601String();
                    try {
                      await db.update(
                        'devices',
                        {
                          'is_paired': 0,
                          'revoked_at': nowIso,
                          'expelled_at': nowIso,
                          'updated_at': nowIso,
                        },
                        where: 'id = ?',
                        whereArgs: [devIdStr],
                      );
                      await db.insert(
                        'sync_meta',
                        {'key': 'selfRevoked', 'value': '1'},
                        conflictAlgorithm: ConflictAlgorithm.replace,
                      );
                      changed = true;
                    } catch (e, st) {
                      DiagnosticLogger.instance.recordError('cloud_join.L3953', e, stackTrace: st);
                    }
                    continue;
                  }
                  // غياب السجل مؤقتاً دون شاهدة طرد أو موافقة مغادرة:
                  // نوقف المزامنة احترازياً (revoked_at فقط) دون وسم طرد نهائي أو selfRevoked،
                  // فتبقى البيانات المحلية كاملة وتُستأنف المزامنة فور عودة السجل (MLOG-01 + EVICT-C1).
                  final pauseIso = DateTime.now().toIso8601String();
                  try {
                    await db.update(
                      'devices',
                      {
                        'is_paired': 0,
                        'revoked_at': pauseIso,
                        'updated_at': pauseIso,
                      },
                      where: 'id = ?',
                      whereArgs: [devIdStr],
                    );
                    changed = true;
                  } catch (e, st) {
                    DiagnosticLogger.instance.recordError('cloud_join.L3972', e, stackTrace: st);
                  }
                  continue;
                }
              }
            }
          }
          if (remoteEntry is Map &&
              ('${remoteEntry['revoked_at'] ?? ''}'.trim().isNotEmpty ||
                  '${remoteEntry['expelled_at'] ?? ''}'.trim().isNotEmpty ||
                  _isUnpairedValue(remoteEntry['is_paired']) ||
                  '${remoteEntry['status'] ?? ''}' == 'expelled')) {
            final remEvictMs = extractEvictionTimeMs(remoteEntry);
            final cutoff = joinedAtMs > 0
                ? effJoinedAtMs + 5000
                : effJoinedAtMs - 60000;
            if (effJoinedAtMs == 0 ||
                (remEvictMs > 0 && remEvictMs > cutoff)) {
              continue;
            }
          }
          final evCheck = await _getJson(
              '$root/evictions/${Uri.encodeComponent(devIdStr)}.json');
          if (evCheck != null) {
            final evMs = extractEvictionTimeMs(evCheck);
            final isStaleEv = effJoinedAtMs > 0 &&
                ((joinedAtMs > 0 && evMs == 0) ||
                    (evMs > 0 &&
                        evMs <=
                            (joinedAtMs > 0
                                ? effJoinedAtMs + 5000
                                : effJoinedAtMs - 60000)));
            if (isStaleEv) {
              try {
                final encDev = Uri.encodeComponent(devIdStr);
                await _delete('$root/evictions/$encDev.json');
                await _delete('$root/revoked_devices/$encDev.json');
                await _delete('$root/ejected_devices/$encDev.json');
              } catch (e, st) {
                DiagnosticLogger.instance.recordError('cloud_join.L4009', e, stackTrace: st);
              }
            } else {
              final nowIso = DateTime.now().toIso8601String();
              try {
                await db.update(
                  'devices',
                  {
                    'is_paired': 0,
                    'revoked_at': nowIso,
                    'expelled_at': nowIso,
                    'updated_at': nowIso,
                  },
                  where: 'id = ?',
                  whereArgs: [devIdStr],
                );
                await db.insert(
                  'sync_meta',
                  {'key': 'selfRevoked', 'value': '1'},
                  conflictAlgorithm: ConflictAlgorithm.replace,
                );
                changed = true;
              } catch (e, st) {
                DiagnosticLogger.instance.recordError('cloud_join.L4030', e, stackTrace: st);
              }
              continue;
            }
          }
        }
        final localDeviceSyncMs = parseSyncMs(d['last_sync_at']);
        final remoteDeviceSyncMs = remoteEntry is Map
            ? [
                parseSyncMs(remoteEntry['last_synced_time']),
                parseSyncMs(remoteEntry['last_sync_at']),
              ].reduce((a, b) => a > b ? a : b)
            : 0;
        final syncCursorAdvanced =
            devIdStr == ourId && localDeviceSyncMs > remoteDeviceSyncMs;
        final staleCloudOwnerFlag = devIdStr == ourId &&
            isTargetOwner &&
            remoteEntry is Map &&
            ('${remoteEntry['is_owner'] ?? 0}' != '1' ||
                '${remoteEntry['role'] ?? ''}' != 'owner');
        final staleCloudName = remoteEntry is Map &&
            '${remoteEntry['name'] ?? ''}'.trim() != '${d['name'] ?? ''}'.trim() &&
            (devIdStr == ourId || isOwner || canManage);
        final updMs = parseSyncMs(upd);
        final lastPushMs = parseSyncMs(lastPush);
        final localUserUpdMs = parseSyncMs(d['user_updated_at'] ?? d['updated_at']);
        // فصل طابع تعديل الدور (role_updated_at_ms) عن طابع نبضة الجهاز (updated_at):
        // المدير هو مصدر الحقيقة الوحيد لأدوار الأعضاء؛ لا يجوز لنبضة عضو أن تُعيد دوره القديم.
        final remoteRoleUpdMs = remoteEntry is Map
            ? parseSyncMs(remoteEntry['role_updated_at_ms'])
            : 0;
        final remoteHasFresherUserRole = remoteEntry is Map &&
            shouldAdoptRemoteRosterRole(
              hasValidRemoteRole:
                  normalizeRosterUserRoleCode(remoteEntry['user_role'])
                      .isNotEmpty,
              remoteRoleUpdMs: remoteRoleUpdMs,
              localUserUpdMs: localUserUpdMs,
            );
        final roleOrPermsMismatch = remoteEntry is Map &&
            !remoteHasFresherUserRole &&
            (normalizeRosterUserRoleCode(remoteEntry['user_role']) !=
                    normalizeRosterUserRoleCode(d['user_role']) ||
                normalizePermCsv(remoteEntry['user_permissions']) !=
                    normalizePermCsv(d['user_permissions']));
        final userIdMismatch = remoteEntry is Map &&
            !remoteHasFresherUserRole &&
            '${remoteEntry['user_id'] ?? ''}' != '${d['user_id'] ?? ''}';
        final missingOrRevokedInCloud = remote == null ||
            remoteEntry is! Map ||
            '${remoteEntry['revoked_at'] ?? ''}'.isNotEmpty ||
            '${remoteEntry['expelled_at'] ?? ''}'.isNotEmpty ||
            _isUnpairedValue(remoteEntry['is_paired']) ||
            roleOrPermsMismatch ||
            userIdMismatch ||
            staleCloudOwnerFlag ||
            staleCloudName ||
            syncCursorAdvanced;
        if (!missingOrRevokedInCloud && updMs <= lastPushMs) continue;
        final map = _safeDeviceRow(Map<String, Object?>.from(d));
        final bestDeviceSyncMs = localDeviceSyncMs > remoteDeviceSyncMs
            ? localDeviceSyncMs
            : remoteDeviceSyncMs;
        if (bestDeviceSyncMs > 0) {
          map['last_synced_time'] = bestDeviceSyncMs;
          map['last_sync_at'] =
              DateTime.fromMillisecondsSinceEpoch(bestDeviceSyncMs)
                  .toIso8601String();
        }
        if (!isOwner) {
          map['is_owner'] = 0;
        }
        // إرفاق هوية ودور وصلاحيات المستخدم المعيّن للجهاز من جدول users ما لم يحمل الروستر دوراً أحدث
        final assignedUid = d['user_id'];
        if (assignedUid != null) {
          try {
            final uRows = await db.query(
              'users',
              where: 'id = ?',
              whereArgs: [assignedUid],
              limit: 1,
            );
            if (uRows.isNotEmpty) {
              final u = uRows.first;
              final roleFields = resolveRosterPushRoleFields(
                remoteHasFresherUserRole: remoteHasFresherUserRole,
                remoteEntry: remoteEntry is Map ? remoteEntry : null,
                localRole: u['role'],
                localPermissions: u['permissions'],
                localUserUpdMs: localUserUpdMs,
                canManage: canManage,
                localUserId: assignedUid,
              );
              map.addAll(roleFields);
              if (remoteHasFresherUserRole) {
                final adoptedMap = Map<String, Object?>.from(remoteEntry);
                await syncUserFromRoster(
                  adoptedMap,
                  isSelf: devIdStr == ourId,
                  localWs: workspaceId,
                  fallbackUpd: '${adoptedMap['updated_at'] ?? upd}',
                  rosterDeviceId: devIdStr,
                );
                if (canManage && devIdStr != ourId) {
                  final rawRemUid = adoptedMap['user_id'];
                  final remUid = rawRemUid is int
                      ? rawRemUid
                      : int.tryParse('${rawRemUid ?? ''}');
                  if (remUid != null &&
                      '$remUid' != '$assignedUid' &&
                      await isAssignablePeerUserId(remUid, devIdStr)) {
                    await db.update(
                      'devices',
                      {
                        'user_id': remUid,
                        'updated_at': DateTime.now().toIso8601String(),
                      },
                      where: 'id = ?',
                      whereArgs: [devIdStr],
                    );
                    changed = true;
                  }
                }
              }
              final uName = '${u['name'] ?? ''}'.trim();
              if (uName.isNotEmpty) {
                map['name'] = uName;
              }
            } else if (remoteHasFresherUserRole) {
              final adoptedMap = Map<String, Object?>.from(remoteEntry);
              for (final k in const [
                'user_id',
                'user_role',
                'user_permissions',
                'role_updated_at_ms',
              ]) {
                if (adoptedMap[k] != null) map[k] = adoptedMap[k];
              }
              if (canManage && devIdStr != ourId) {
                await syncUserFromRoster(
                  adoptedMap,
                  isSelf: false,
                  localWs: workspaceId,
                  fallbackUpd: '${adoptedMap['updated_at'] ?? upd}',
                  rosterDeviceId: devIdStr,
                );
                final rawRemUid = adoptedMap['user_id'];
                final remUid = rawRemUid is int
                    ? rawRemUid
                    : int.tryParse('${rawRemUid ?? ''}');
                if (remUid != null &&
                    '$remUid' != '$assignedUid' &&
                    await isAssignablePeerUserId(remUid, devIdStr)) {
                  await db.update(
                    'devices',
                    {
                      'user_id': remUid,
                      'updated_at': DateTime.now().toIso8601String(),
                    },
                    where: 'id = ?',
                    whereArgs: [devIdStr],
                  );
                  changed = true;
                }
              }
            }
          } catch (e, st) {
            DiagnosticLogger.instance.recordError('cloud_join.L4126', e, stackTrace: st);
          }
        } else if (remoteHasFresherUserRole) {
          final adoptedMap = Map<String, Object?>.from(remoteEntry);
          for (final k in const [
            'user_id',
            'user_role',
            'user_permissions',
            'role_updated_at_ms',
          ]) {
            if (adoptedMap[k] != null) map[k] = adoptedMap[k];
          }
          if (canManage && devIdStr != ourId) {
            await syncUserFromRoster(
              adoptedMap,
              isSelf: false,
              localWs: workspaceId,
              fallbackUpd: '${adoptedMap['updated_at'] ?? upd}',
              rosterDeviceId: devIdStr,
            );
            final rawRemUid = adoptedMap['user_id'];
            final remUid = rawRemUid is int
                ? rawRemUid
                : int.tryParse('${rawRemUid ?? ''}');
            if (remUid != null &&
                await isAssignablePeerUserId(remUid, devIdStr)) {
              await db.update(
                'devices',
                {
                  'user_id': remUid,
                  'updated_at': DateTime.now().toIso8601String(),
                },
                where: 'id = ?',
                whereArgs: [devIdStr],
              );
              changed = true;
            }
          }
        }
        if (remoteEntry is Map) {
          // الحفاظ على بصمة وهوية ومعلومات الاعتماد السحابية للعضو حتى لا تمحوها دورة syncRoster التالية
          for (final k in const [
            'uid',
            'status',
            'revoked',
            'joined_at_ms',
            'approved_at_ms',
            'reinstated_at',
            'role_updated_at_ms',
            'fingerprint',
            'hw_fingerprint',
          ]) {
            if (map[k] == null && remoteEntry[k] != null) {
              map[k] = remoteEntry[k];
            }
          }
        }
        if (!canManage && remoteEntry is Map) {
          // الحفاظ الصارم على الدور والصلاحيات والمستخدم المعيّن من قبل المدير في السحابة
          // يمنع نبضات الجهاز العضو الدورية من الكتابة فوق الدور أو الصلاحيات التي عيّنها المدير
          if (remoteEntry['user_id'] != null) {
            map['user_id'] = remoteEntry['user_id'];
          }
          if ('${remoteEntry['user_role'] ?? ''}'.trim().isNotEmpty) {
            map['user_role'] = remoteEntry['user_role'];
          }
          if ('${remoteEntry['user_permissions'] ?? ''}'.trim().isNotEmpty) {
            map['user_permissions'] = remoteEntry['user_permissions'];
          }
          if (remoteEntry['role_updated_at_ms'] != null) {
            map['role_updated_at_ms'] = remoteEntry['role_updated_at_ms'];
          }
          if (remoteEntry['is_paired'] != null) map['is_paired'] = remoteEntry['is_paired'];
        }
        if (devIdStr == ourId) {
          final selfUid =
              (stRoster['account.uid'] ?? stRoster['account.lastOwnerUid'] ?? '')
                  .trim();
          if (isTargetOwner) {
            map['is_owner'] = 1;
            map['role'] = 'owner';
            map['user_role'] = 'admin';
          }
          if (selfEmail.isNotEmpty) {
            map['email'] = selfEmail;
            if (isTargetOwner) map['owner_email'] = selfEmail;
          }
          if (selfUid.isNotEmpty &&
              !selfUid.startsWith('email:') &&
              isTargetOwner) {
            map['owner_uid'] = selfUid;
          }
          if (selfPhone.isNotEmpty) map['phone'] = selfPhone;
          if (myFp.isNotEmpty) {
            map['fingerprint'] = myFp;
            map['hw_fingerprint'] = myFp;
          }
          final nowMs = DateTime.now().millisecondsSinceEpoch;
          map['last_seen'] = nowMs;
          map['lastSeenAt'] = nowMs;
          // تنظيف السجلات المكررة لنفس العتاد المادي (يُسمح للمالك فقط، ولا يُحذف مالك أو حساب مختلف)
          if (isOwner && remote != null && myFp.isNotEmpty) {
            final myUserUid =
                (stRoster['account.uid'] ?? stRoster['account.lastOwnerUid'] ?? '')
                    .trim();
            for (final remEntry in remote.entries) {
              final remVal = remEntry.value;
              if (remVal is! Map) continue;
              final remId = '${remVal['id'] ?? remEntry.key}'.trim();
              final remClaimsOwner = remVal['is_owner'] == 1 ||
                  remVal['is_owner'] == true ||
                  '${remVal['is_owner'] ?? 0}' == '1' ||
                  '${remVal['role'] ?? ''}' == 'owner';
              if (remClaimsOwner) continue;
              final remUid = '${remVal['uid'] ?? ''}'.trim();
              final strictSameUid = myUserUid.isNotEmpty &&
                  !myUserUid.startsWith('email:') &&
                  remUid.isNotEmpty &&
                  !remUid.startsWith('email:') &&
                  remUid == myUserUid;
              if (!strictSameUid) {
                continue;
              }
              final remEmail =
                  '${remVal['email'] ?? remVal['user_email'] ?? ''}'
                      .trim()
                      .toLowerCase();
              if (selfEmail.isNotEmpty &&
                  remEmail.isNotEmpty &&
                  remEmail != selfEmail) {
                continue;
              }
              final remProduct =
                  '${remVal['app_product'] ?? ''}'.trim().toLowerCase();
              if (remProduct != 'almohaseb_plus') continue;
              final remFp =
                  '${remVal['fingerprint'] ?? remVal['hw_fingerprint'] ?? ''}'
                      .trim();
              final sameFp =
                  remFp.isNotEmpty && remFp.toLowerCase() == myFp.toLowerCase();
              if (remId.isNotEmpty && remId != ourId && sameFp) {
                try {
                  await _delete(
                      '$root/roster/${Uri.encodeComponent(remId)}.json');
                  await _delete(
                      '$root/devices/${Uri.encodeComponent(remId)}.json');
                } catch (e, st) {
                  DiagnosticLogger.instance.recordError('cloud_join.L4235', e, stackTrace: st);
                }
              }
            }
          }
        }
        map['workspace_id'] = workspaceId;
        map['revoked_at'] = '';
        map['expelled_at'] = '';
        map['is_paired'] = 1;
        map['app_product'] = 'almohaseb_plus';
        await _putJson(
            '$root/roster/${Uri.encodeComponent(devIdStr)}.json',
            map,
            timeout: const Duration(seconds: 20));
        if (parseSyncMs(upd) > parseSyncMs(maxUpd)) maxUpd = upd;
      }
      if (parseSyncMs(maxUpd) > parseSyncMs(lastPush)) {
        await db.insert('sync_meta', {'key': metaKey, 'value': maxUpd},
            conflictAlgorithm: ConflictAlgorithm.replace);
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L4255', e, stackTrace: st);
      SyncDiagnostics.instance.recordPushError(
        e,
        context: 'cloud_join.syncRoster',
      );
    }

    return changed;
  }

  // ══════════ خط أنابيب الانضمام بموافقة المدير (دفعة 51) ══════════
  //
  // التدفق: الجهاز الجديد يتحقق من الدعوة (QR أو PIN من 6 أرقام) ثم يدفع
  // طلباً إلى /workspaces/$ws/joinRequests/$deviceId ويدخل حالة
  // «بانتظار موافقة المدير» — حارس صارم: لا سحب لللقطة ولا أي بيانات
  // قبل الموافقة. المدير يرى الطلب، يعيّن دوراً، ويوافق/يرفض. عند
  // الموافقة فقط يُنفَّذ الترطيب النظيف (join الكامل).

  static String requestPath(String base, String ws, String deviceId) =>
      '${_root(base, ws)}/joinRequests/${Uri.encodeComponent(deviceId)}.json';

  /// (الجهاز الجديد — خطوة 3) التحقق من الدعوة/PIN ودفع طلب الانضمام.
  /// لا يمس أي بيانات محلية ولا يسحب اللقطة — يسجّل الطلب فقط.
  /// يتحقق من التوكن الكامل أو رمز PIN المرافق للدعوة (invite.pin).
  /// (المعمارية الصامتة) اكتشاف مساحة العمل من رمز الدعوة وحده:
  /// المستخدم يُدخل PIN من 6 أرقام (أو توكن الدعوة) فقط — لا يعرف معرف
  /// WS-XXXXXXXX الخاص بمدير المجموعة. نمسح مفاتيح /workspaces (shallow)
  /// ونبحث عن دعوة حية مطابقة؛ نعيد معرف المساحة أو null.
  static Future<String?> findWorkspaceByInvite({
    required String backendUrl,
    required String tokenOrPin,
  }) async {
    final url = backendUrl.trim().replaceAll(RegExp(r'/+$'), '');
    final input = normalizeInviteCode(tokenOrPin);
    if (input.isEmpty) return null;
    final isPin = RegExp(r'^\d{6}$').hasMatch(input);
    // (أ-2) الفهرس أولاً: **قراءة واحدة** لعقدة واحدة بدل مسح كل المساحات
    // وقراءة invites كل واحدة (حتى 500 قراءة). هذا هو المسار الطبيعي الآن.
    try {
      final Map<String, dynamic>? rec = await _readInviteIndex(
          url, isPin ? _invitePinKey(input) : _inviteTokenKey(input));
      if (rec != null) {
        final ws = '${rec['ws'] ?? ''}'.trim();
        if (ws.isNotEmpty && _isInviteLive(rec)) {
          return ws;
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L4297', e, stackTrace: st);
    }
    // لم توجد في الفهرس (مدير على إصدار ≤ 3.62 أنشأ دعوة بلا فهرس) —
    // المسح القديم يبقى شبكة أمان مؤقتة إلى حين انتشار 3.63.
    if (!legacyInviteScanFallback) return null;
    final keys = await _getJson('$url/workspaces.json?shallow=true');
    if (keys == null) return null;
    // الأحدث إنشاءً لا يمكن تمييزه من shallow — نمسح بالترتيب مع سقف
    // حماية (500 مساحة) يبقي الفحص سريعاً على القاعدة المشتركة.
    var scanned = 0;
    for (final ws in keys.keys) {
      if (ws.isEmpty || ws.startsWith('_')) continue;
      if (++scanned > 500) break;
      try {
        if (isPin) {
          final all = await _getJson(
              '${_root(url, ws)}/invites.json');
          if (all == null) continue;
          for (final e in all.entries) {
            final v = e.value;
            if (v is Map &&
                normalizeInviteCode('${v['pin'] ?? ''}') == input) {
              if (_isInviteLive(Map<String, dynamic>.from(v))) return ws;
            }
          }
        } else {
          final inv = await _getJson(
              '${_root(url, ws)}/invites/${Uri.encodeComponent(input)}.json');
          if (inv != null && _isInviteLive(inv)) {
            return ws;
          }
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('cloud_join.L4328', e, stackTrace: st);
        // مساحة معطوبة/محظورة قراءةً — تُتجاوز.
      }
    }
    return null;
  }

  /// مسح احتياطي ذكي للمنشآت السحابية عند غياب سجل الفهرس (مثلاً إذا أنشأ المدير
  /// الدعوة من إصدار سابق لم يكتب في _invite_index). يرمم الفهرس تلقائياً عند العثور عليها.
  static Future<({
    String workspaceId,
    String token,
    Map<String, dynamic> invite,
  })?> _scanWorkspacesForInvite({
    required String url,
    required String input,
    required bool isPin,
    String skipWorkspace = '',
  }) async {
    final keys = await _getJson('$url/workspaces.json?shallow=true');
    if (keys == null || keys.isEmpty) return null;
    var scanned = 0;
    for (final ws in keys.keys) {
      if (ws.isEmpty || ws.startsWith('_') || ws == skipWorkspace) continue;
      if (++scanned > 150) break;
      try {
        final wsRoot = _root(url, ws);
        if (isPin) {
          final all = await _getJson('$wsRoot/invites.json');
          if (all == null) continue;
          for (final e in all.entries) {
            final v = e.value;
            if (v is Map &&
                normalizeInviteCode('${v['pin'] ?? ''}') == input) {
              final invMap = Map<String, dynamic>.from(v);
              final tok = e.key.trim().toUpperCase();
              // ترميم الفهرس تلقائياً لتسريع أي محاولة لاحقة
              final healPayload = {
                'ws': ws,
                'token': tok,
                'pin': input,
                'createdAt': '${invMap['createdAt'] ?? ''}',
                'expiresAt': '${invMap['expiresAt'] ?? ''}',
                if (invMap['tzOffsetMin'] != null)
                  'tzOffsetMin': invMap['tzOffsetMin'],
              };
              unawaited(_writeInviteIndex(url, _invitePinKey(input), healPayload)
                  .catchError((_) {}));
              unawaited(_writeInviteIndex(url, _inviteTokenKey(tok), healPayload)
                  .catchError((_) {}));
              return (workspaceId: ws, token: tok, invite: invMap);
            }
          }
        } else {
          final inv = await _getJson(
              '$wsRoot/invites/${Uri.encodeComponent(input)}.json');
          if (inv != null) {
            final pin = normalizeInviteCode('${inv['pin'] ?? ''}');
            final healPayload = {
              'ws': ws,
              'token': input,
              'pin': pin,
              'createdAt': '${inv['createdAt'] ?? ''}',
              'expiresAt': '${inv['expiresAt'] ?? ''}',
              if (inv['tzOffsetMin'] != null) 'tzOffsetMin': inv['tzOffsetMin'],
            };
            if (pin.isNotEmpty) {
              unawaited(_writeInviteIndex(url, _invitePinKey(pin), healPayload)
                  .catchError((_) {}));
            }
            unawaited(_writeInviteIndex(url, _inviteTokenKey(input), healPayload)
                .catchError((_) {}));
            return (workspaceId: ws, token: input, invite: inv);
          }
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('cloud_join.L4403', e, stackTrace: st);
      }
    }
    return null;
  }

  /// يتحقق من صحة رمز الاقتران (PIN أو توكن) ويحسم معرف مساحة العمل والتوكن
  /// **قبل** أي مسح للبيانات المحلية أو الجلسة، مع كشف الأسباب التشخيصية الحقيقية
  /// (انقطاع الشبكة، رفض قواعد السحابة، انتهاء الصلاحية) بدل رسائل الخطأ المبهمة.
  static Future<({
    String workspaceId,
    String token,
    Map<String, dynamic> invite,
  })> verifyAndResolveInvite({
    required String backendUrl,
    required String tokenOrPin,
    String workspaceId = 'default',
  }) async {
    final url = backendUrl.trim().replaceAll(RegExp(r'/+$'), '');
    _validateHttps(url);
    final input = normalizeInviteCode(tokenOrPin);
    if (input.isEmpty) {
      throw const CloudJoinException('أدخل رمز الاقتران.');
    }

    var targetWs = workspaceId.trim();
    if (targetWs.isEmpty) targetWs = 'default';
    final isPin = RegExp(r'^\d{6}$').hasMatch(input);
    String? matchedToken;
    Map<String, dynamic>? invite;
    Object? lastLookupError;

    // 1) فحص الفهرس السريع O(1) تحت workspaces/_invite_index/invites ثم /invite_index
    try {
      final rec = await _readInviteIndex(
        url,
        isPin ? _invitePinKey(input) : _inviteTokenKey(input),
      );
      if (rec != null) {
        final invWs = '${rec['ws'] ?? ''}'.trim();
        final tok = isPin
            ? normalizeInviteCode('${rec['token'] ?? ''}')
            : normalizeInviteCode('${rec['token'] ?? input}');
        if (invWs.isNotEmpty) {
          targetWs = invWs;
        }
        if (targetWs.isNotEmpty && tok.isNotEmpty) {
          final root = _root(url, targetWs);
          final inv = await _getJson('$root/invites/$tok.json');
          if (inv != null) {
            matchedToken = tok;
            invite = inv;
          } else {
            // الدعوة الأصلية محذوفة أو ملغاة وبقي الفهرس يتيماً — نحذفه ولا نقبله.
            unawaited(
              _purgeInviteIndex(
                url,
                pin: isPin ? input : '${rec['pin'] ?? ''}',
                token: tok,
              ).catchError((_) {}),
            );
          }
        }
      }
    } catch (e) {
      lastLookupError = e;
    }

    // 2) فحص قائمة الدعوات تحت مساحة العمل المحددة حالياً
    if (invite == null || matchedToken == null) {
      final root = _root(url, targetWs);
      try {
        if (isPin) {
          final all = await _getJson('$root/invites.json');
          if (all != null) {
            for (final e in all.entries) {
              final v = e.value;
              if (v is Map &&
                  normalizeInviteCode('${v['pin'] ?? ''}') == input) {
                matchedToken = e.key;
                invite = Map<String, dynamic>.from(v);
                break;
              }
            }
          }
        } else {
          final inv = await _getJson('$root/invites/$input.json');
          if (inv != null) {
            matchedToken = input;
            invite = inv;
          }
        }
      } catch (e) {
        lastLookupError ??= e;
      }
    }

    // 3) شبكة أمان لمساحة default إذا كانت مختلفة عن targetWs
    if ((invite == null || matchedToken == null) && targetWs != 'default') {
      try {
        final defRoot = _root(url, 'default');
        if (isPin) {
          final all = await _getJson('$defRoot/invites.json');
          if (all != null) {
            for (final e in all.entries) {
              final v = e.value;
              if (v is Map &&
                  normalizeInviteCode('${v['pin'] ?? ''}') == input) {
                matchedToken = e.key;
                invite = Map<String, dynamic>.from(v);
                targetWs = 'default';
                break;
              }
            }
          }
        } else {
          final defInv = await _getJson('$defRoot/invites/$input.json');
          if (defInv != null) {
            matchedToken = input;
            invite = defInv;
            targetWs = 'default';
          }
        }
      } catch (e) {
        lastLookupError ??= e;
      }
    }

    // 4) مسح احتياطي للمساحات السحابية إذا لم يُعثر على الدعوة في الفهرس
    //    (يعالج حالة مدير على إصدار أقدم لم يكتب الفهرس في _invite_index).
    if (invite == null || matchedToken == null) {
      try {
        final scanned = await _scanWorkspacesForInvite(
          url: url,
          input: input,
          isPin: isPin,
          skipWorkspace: targetWs,
        );
        if (scanned != null) {
          targetWs = scanned.workspaceId;
          matchedToken = scanned.token;
          invite = scanned.invite;
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('cloud_join.L4545', e, stackTrace: st);
      }
    }

    if (invite == null || matchedToken == null) {
      if (lastLookupError is CloudJoinException) {
        throw lastLookupError;
      }
      if (lastLookupError != null) {
        final errStr = '$lastLookupError'.toLowerCase();
        if (errStr.contains('socketexception') ||
            errStr.contains('timeoutexception') ||
            errStr.contains('failed host lookup') ||
            errStr.contains('handshakeexception') ||
            errStr.contains('clientexception') ||
            errStr.contains('connection')) {
          throw const CloudJoinException(
            'تعذّر الاتصال بالسحابة للتحقق من رمز الاقتران — تأكد من اتصال هذا الجهاز بالإنترنت ثم أعد المحاولة.',
          );
        }
      }
      throw const CloudJoinException(
        'رمز الاقتران غير صحيح أو انتهت صلاحيته.',
      );
    }

    final root = _root(url, targetWs);
    if (_isInviteExpired(invite)) {
      try {
        await _delete('$root/invites/$matchedToken.json');
        await _purgeInviteIndex(
          url,
          pin: '${invite['pin'] ?? ''}',
          token: matchedToken,
        );
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('cloud_join.L4579', e, stackTrace: st);
      }
      throw const CloudJoinException(
        'انتهت صلاحية رمز الاقتران — اطلب من المدير رمزاً جديداً.',
      );
    }

    return (
      workspaceId: targetWs,
      token: matchedToken,
      invite: invite,
    );
  }

  static Future<void> requestJoin(
    Repo repo, {
    required String backendUrl,
    required String tokenOrPin,
    required String deviceName,
    String workspaceId = 'default',
  }) async {
    final url = backendUrl.trim();
    _validateHttps(url);
    final input = normalizeInviteCode(tokenOrPin);
    if (input.isEmpty) throw const CloudJoinException('أدخل رمز الاقتران.');
    if (deviceName.trim().isEmpty) {
      throw const CloudJoinException('أدخل اسم الجهاز أولاً.');
    }

    // ══ (توجيه حتمي لمساحة عمل المدير) ══
    var targetWs = workspaceId.trim();
    if (targetWs.isEmpty || targetWs == 'default') {
      final discoveredWs = await findWorkspaceByInvite(
        backendUrl: url,
        tokenOrPin: input,
      );
      if (discoveredWs != null && discoveredWs.isNotEmpty) {
        targetWs = discoveredWs;
      }
    }

    final mode = await repo.workspaceMode();
    if (mode == 'member') {
      // ══ (2026-09-22) لا تحبس العضو المطرود خلف وضع محلي منتهٍ ══
      final curWs = repo.requireWorkspaceId;
      final stillActive = await _isActiveCloudMember(
        repo,
        backendUrl: url,
        workspaceId: curWs,
      );
      final sameWs = targetWs.isNotEmpty && targetWs == curWs;
      if (stillActive && !sameWs) {
        throw const CloudJoinException(
            'هذا الجهاز عضو فعّال في مجموعة قائمة بالفعل — لا يمكن '
            'الانضمام لمجموعة أخرى.');
      }
      if (!stillActive) {
        try {
          final db = await repo.database;
          await db.insert(
            'sync_meta',
            {'key': 'workspaceMode', 'value': 'standalone'},
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('cloud_join.L4642', e, stackTrace: st);
        }
      }
    }

    final resolved = await verifyAndResolveInvite(
      backendUrl: url,
      tokenOrPin: input,
      workspaceId: targetWs,
    );
    targetWs = resolved.workspaceId;
    final matchedToken = resolved.token;
    final root = _root(url, targetWs);
    // (إصلاح 2026-09-18) لا نمحي فهرس الدعوة عند الطلب — فقط عند
    // الانضمام الناجح (join). محو الفهرس عند الطلب كان يمنع إعادة
    // المحاولة بنفس الرمز إذا فشل دفع الطلب شبكياً، ويجبر المسار البطيء
    // (مسح كل المساحات). الآن الفهرس يبقى حتى completeApprovedJoin
    // يحذفه مع الدعوة، فيستطيع العضو إعادة المحاولة بنفس PIN بسهولة.
    // حفظ اسم الجهاز محلياً + دفع الطلب.
    await setDeviceName(repo, deviceName.trim());
    var ourId = await ensureDeviceId(repo);
    final fpHash = await ensureHardwareFingerprintHash(repo);

    // التحقق أولاً هل بصمة هذا الجهاز مسجلة مسبقاً في مساحة العمل؟
    // إذا كانت مسجلة، نعتمد نفس المعرّف القديم لمنع تكرار الجهاز أو زيادة العداد.
    if (fpHash.isNotEmpty) {
      try {
        final remRoster = await _getJson('$root/roster.json');
        if (remRoster != null) {
          for (final entry in remRoster.entries) {
            final v = entry.value;
            if (v is! Map) continue;
            final candId = '${v['id'] ?? v['deviceId'] ?? entry.key}'.trim();
            final candFp =
                '${v['fingerprint'] ?? v['hw_fingerprint'] ?? ''}'.trim();
            if (candId.isNotEmpty &&
                candFp.isNotEmpty &&
                candFp.toLowerCase() == fpHash.toLowerCase()) {
              ourId = await adoptCanonicalDeviceId(
                repo,
                candId,
                fingerprint: fpHash,
              );
              break;
            }
          }
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('cloud_join.L4688', e, stackTrace: st);
      }
    }

    // ══ (F9-2: منع العضو المطرود من مسح شاهدة الطرد السحابية بنفسه) ══
    // لا يُمسح سجل `/evictions/{ourId}` من طرف العميل قبل موافقة المدير؛
    // يتولى جهاز المدير مسحه ذرياً عند اعتماد طلب الانضمام (approveJoinRequest).
    try {
      final db = await repo.database;
      await db.update(
        'devices',
        {'revoked_at': '', 'expelled_at': ''},
        where: 'id = ?',
        whereArgs: [ourId],
      );
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L4702', e, stackTrace: st);
    }

    // ══ (عزل الجهاز تلقائياً من المؤسسة السابقة عند إعادة التثبيت والانضمام لمؤسسة أخرى) ══
    try {
      final fpKey = await DeviceRegistry.fingerprintKey(repo);
      final prevReg = await DeviceRegistry.lookup(
        backendUrl: url,
        fingerprint: fpKey,
      );
      if (prevReg != null &&
          prevReg.role == 'member' &&
          prevReg.workspaceId.isNotEmpty &&
          prevReg.workspaceId != targetWs) {
        final oldWs = prevReg.workspaceId;
        final oldDevId =
            prevReg.deviceId.isNotEmpty ? prevReg.deviceId : ourId;
        final oldRoot = _root(url, oldWs);
        final encOld = Uri.encodeComponent(oldDevId);
        final nowIso = DateTime.now().toIso8601String();
        await _putJson('$oldRoot/evictions/$encOld.json', {
          'deviceId': oldDevId,
          'reason': 'isolated_joined_another_workspace',
          'evictedAt': nowIso,
        });
        final oldRoster = await _getJson('$oldRoot/roster/$encOld.json');
        if (oldRoster != null) {
          await _putJson('$oldRoot/roster/$encOld.json', {
            ...oldRoster,
            'is_paired': 0,
            'revoked_at': nowIso,
            'expelled_at': nowIso,
            'isolation_reason': 'joined_another_workspace',
          });
        }
        await _delete(requestPath(url, oldWs, oldDevId));
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L4738', e, stackTrace: st);
    }
    // (المرحلة 2) هوية الجهاز المنضم (auth.uid) تُسجَّل داخل الطلب ليضيفها
    // المدير إلى /members بالدور الذي يختاره لحظة الموافقة.
    var joinToken = '';
    try {
      joinToken = (await FirebaseAuthRest.cloudIdToken())?.trim() ?? '';
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L4744', e, stackTrace: st);
    }
    var joinerUid = FirebaseAuthRest.currentUid.trim();
    if (joinToken.isEmpty || joinerUid.isEmpty) {
      try {
        final refreshed =
            (await FirebaseAuthRest.forceRefreshToken())?.trim() ?? '';
        if (refreshed.isNotEmpty) {
          joinToken = refreshed;
        } else if (joinToken.isEmpty) {
          joinToken = (await FirebaseAuthRest.cloudIdToken())?.trim() ?? '';
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('cloud_join.L4755', e, stackTrace: st);
      }
      joinerUid = FirebaseAuthRest.currentUid.trim();
    }
    if (joinToken.isEmpty || joinerUid.isEmpty) {
      throw const CloudJoinException(
        'تعذّر التحقق من هوية الجهاز السحابية (فشل إصدار التوكن أو معرّف الهوية). '
        'تحقق من اتصال الإنترنت ثم أعد المحاولة.',
      );
    }

    var reqKey = ourId;
    final reqPayload = <String, Object?>{
      'deviceId': ourId,
      'deviceName': deviceName.trim(),
      'kind': 'join',
      'fingerprint': fpHash,
      'hw_fingerprint': fpHash,
      'platform': Platform.operatingSystem,
      'token': matchedToken,
      'uid': joinerUid,
      'snap_encoding': SnapshotApply.kGzipEncoding,
      'status': 'pending',
      'requestedAt': DateTime.now().toIso8601String(),
    };
    try {
      await _putJson(
        requestPath(url, targetWs, reqKey),
        reqPayload,
        timeout: const Duration(seconds: 20),
        overrideToken: joinToken,
      );
    } on CloudJoinException catch (e) {
      final msgLower = e.message.toLowerCase();
      final isAuthOrRuleDenial = e.message.contains('HTTP 401') ||
          e.message.contains('HTTP 403') ||
          msgLower.contains('permission denied');
      if (!isAuthOrRuleDenial) rethrow;
      // عند إعادة التثبيت قد يوجد طلب سابق في joinRequests/\$ourId بهوية uid
      // مختلفة فتمنع قواعد RTDB الكتابة فوقه (401 Permission denied). نُعيد
      // الإرسال بمفتاح فريد جديد مع الحفاظ على 'deviceId': ourId الأصلي كي
      // لا يزداد عداد الأجهزة في المنشأة.
      final ts = DateTime.now().millisecondsSinceEpoch;
      reqKey = '${ourId}_r$ts';
      final retryUid = FirebaseAuthRest.currentUid.trim();
      final effectiveUid = retryUid.isNotEmpty ? retryUid : joinerUid;
      final retryToken = (FirebaseAuthRest.cachedIdToken ?? joinToken).trim();
      await _putJson(
        requestPath(url, targetWs, reqKey),
        <String, Object?>{
          ...reqPayload,
          'reqKey': reqKey,
          'uid': effectiveUid,
        },
        timeout: const Duration(seconds: 20),
        overrideToken: retryToken.isNotEmpty ? retryToken : joinToken,
      );
    }
    // حفظ سياق الانتظار محلياً (شاملاً مفتاح الطلب الفعلي) لاستئناف الاستطلاع.
    await repo.setSetting('pendingJoin.url', url);
    await repo.setSetting('pendingJoin.ws', targetWs);
    await repo.setSetting('pendingJoin.token', matchedToken);
    await repo.setSetting('pendingJoin.reqKey', reqKey);
  }

  /// فحص هل تم اعتماد الجهاز وتثبيته في سجل الأجهزة السحابي (roster)
  /// يُستخدم كحراسة سيادية تمنع فشل العضو إذا اختفت عقدة /joinRequests
  /// بعد موافقة المدير عليها.
  static Future<bool> isDeviceApprovedInRoster({
    required String backendUrl,
    required String workspaceId,
    required String deviceId,
  }) async {
    try {
      final rec = await _getJson('${_root(backendUrl, workspaceId)}/roster/'
          '${Uri.encodeComponent(deviceId)}.json');
      if (rec == null) return false;
      final isPaired = rec['is_paired'] == 1 ||
          rec['is_paired'] == true ||
          '${rec['is_paired']}' == '1';
      final revoked = '${rec['revoked_at'] ?? ''}'.isNotEmpty;
      final expelled = '${rec['expelled_at'] ?? ''}'.isNotEmpty;
      return isPaired && !revoked && !expelled;
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L4837', e, stackTrace: st);
      return false;
    }
  }

  /// يرجع مفتاح الطلب الفعلي المحفوظ في `pendingJoin.reqKey` (أو `deviceId`
  /// كبديل افتراضي) لمتابعة طلبات إعادة الانضمام ذات المفتاح الفريد.
  static Future<String> resolvePendingRequestKey(
    Repo repo, {
    required String deviceId,
  }) async {
    try {
      final saved = ((await repo.settings())['pendingJoin.reqKey'] ?? '').trim();
      if (saved.isNotEmpty &&
          (saved == deviceId || saved.startsWith('${deviceId}_r'))) {
        return saved;
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L4854', e, stackTrace: st);
    }
    return deviceId;
  }

  /// (الجهاز الجديد — استطلاع الحالة) يعيد: pending | approved | rejected |
  /// missing. عند approved تُعاد أيضاً بيانات الدور المعيّن.
  static Future<Map<String, String>> pollJoinStatus(
    Repo repo, {
    required String backendUrl,
    required String deviceId,
    String workspaceId = 'default',
    String? reqKey,
  }) async {
    var targetKey = (reqKey ?? '').trim();
    if (targetKey.isEmpty) {
      final ownId = (repo.deviceId ?? '').trim();
      if (ownId.isEmpty || ownId == deviceId.trim()) {
        targetKey = await resolvePendingRequestKey(repo, deviceId: deviceId);
      }
    }
    if (targetKey.isEmpty) targetKey = deviceId;
    final rec =
        await _getJson(requestPath(backendUrl, workspaceId, targetKey));
    if (rec == null) {
      // ══ (حراسة صلبة 2026-09-29) ══
      // إذا اختفت عقدة الطلب من /joinRequests (بسبب تقليم أو فجوة سباق)،
      // نتحقق مباشرة من سجل الأجهزة السحابي (roster).
      // إذا وجدنا أن المدير قد أضاف الجهاز بالفعل واعتمد اقترانه، نعتبر
      // الطلب معتمداً فوراً ونسترجع التوكن المحفوظ لتبدأ المزامنة بسلاسة.
      try {
        final recRoster = await _getJson(
            '${_root(backendUrl, workspaceId)}/roster/${Uri.encodeComponent(deviceId)}.json');
        if (recRoster != null) {
          final isPaired = recRoster['is_paired'] == 1 ||
              recRoster['is_paired'] == true ||
              '${recRoster['is_paired']}' == '1';
          final revoked = '${recRoster['revoked_at'] ?? ''}'.isNotEmpty;
          final expelled = '${recRoster['expelled_at'] ?? ''}'.isNotEmpty;
          if (isPaired && !revoked && !expelled) {
            final savedToken =
                (await repo.settings())['pendingJoin.token'] ?? '';
            return {
              'status': 'approved',
              'role': '${recRoster['user_role'] ?? 'cashier'}',
              'token': savedToken,
            };
          }
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('cloud_join.L4902', e, stackTrace: st);
      }
      return {'status': 'missing'};
    }
    return {
      'status': '${rec['status'] ?? 'pending'}',
      'role': '${rec['role'] ?? ''}',
      'token': '${rec['token'] ?? ''}',
    };
  }

  /// (الجهاز الجديد — خطوة 4ب) بعد الموافقة: الترطيب النظيف الكامل —
  /// مسح ذري + لقطة + مؤشرات. ثم حذف الطلب من السحابة (نظافة).
  static Future<void> completeApprovedJoin(
    Repo repo, {
    required String backendUrl,
    required String token,
    String workspaceId = 'default',
    String cloudCode = '',
    HydrationProgressCallback? onProgress,
  }) async {
    try {
      final savedReqKey = ((await repo.settings())['pendingJoin.reqKey'] ?? '').trim();
      await join(
        repo,
        backendUrl: backendUrl,
        token: token,
        workspaceId: workspaceId,
        cloudCode: cloudCode,
        preApproved: true,
        onProgress: onProgress,
      );
      final ourId = await ensureDeviceId(repo);
      await FirebaseAuthRest.persistActiveSession(
        repo,
        workspaceId: workspaceId,
      );
      try {
        final wsTrim = workspaceId.trim();
        if (wsTrim.isNotEmpty && ourId.trim().isNotEmpty) {
          final dbScope = await repo.database;
          await dbScope.insert(
            'sync_meta',
            {'key': 'cloud.anon.scope', 'value': '$wsTrim|$ourId'},
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('cloud_join.L4944', e, stackTrace: st);
      }
      final delReqKey = savedReqKey.isNotEmpty ? savedReqKey : ourId;
      try {
        await _delete(requestPath(backendUrl, workspaceId, delReqKey));
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('cloud_join.L4948', e, stackTrace: st);
      }
      // (استرداد بصمة العتاد) تسجيل بصمة العضو مربوطة بمساحة المجموعة —
      // حذف التطبيق ثم إعادة تثبيته تعيده عضواً لنفس المجموعة تلقائياً.
      try {
        await DeviceRegistry.bindAsMember(repo,
            backendUrl: backendUrl, workspaceId: workspaceId);
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('cloud_join.L4954', e, stackTrace: st);
      }
      // تنظيف سياق الانتظار.
      final db = await repo.database;
      await db.delete('settings', where: "key LIKE 'pendingJoin.%'");
    } finally {
      try {
        final db = await repo.database;
        if (!db.isOpen && !repo.hasCustomDatabaseProvider) {
          await AppDatabase.instance.openForWorkspace(workspaceId);
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('cloud_join.L4964', e, stackTrace: st);
      }
    }
  }

  /// تجهيز آمن للعضو قبل إرسال طلب الانضمام (بدون مسح الجداول المحاسبية المحلية قبل موافقة المدير):
  /// 1) حفظ نسخة احتياطية صامتة للبيانات والعمليات المعلقة (`kBackupBeforeJoining`).
  /// 2) تهيئة جلسة مصادقة مجهولة معزولة للمنشأة المستهدفة ليُقبل كتابة `/joinRequests`.
  static Future<void> prepareJoiningMemberForRequest(
    Repo repo, {
    required String backendUrl,
    required String targetWorkspaceId,
  }) async {
    try {
      final data = await repo.exportAll(withImages: false, localOnly: true);
      await FactoryReset.silentBackup(
        data,
        fileName: FactoryReset.kBackupBeforeJoining,
      );
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L4982', e, stackTrace: st);
    }
    try {
      final db = await repo.database;
      await GoogleAuthService(db).signOut(keepDatabaseOpen: true);
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L4986', e, stackTrace: st);
    }
    try {
      await FirebaseAuthRest.clearSession(repo, keepDatabaseOpen: true);
      if (targetWorkspaceId.trim().isNotEmpty) {
        await FirebaseAuthRest.ensureScopedAnonymous(
          repo,
          targetWorkspaceId.trim(),
        );
      }
      await FirebaseAuthRest.initSilentAuth(repo, forceReload: true);
      await FirebaseAuthRest.cloudIdToken();
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L4997', e, stackTrace: st);
    }
  }

  /// تطهير شامل للبيانات المحلية والسحابية السابقة للعضو وعزله عن أي مؤسسة سابقة.
  static Future<void> purgeAndIsolateJoiningMember(
    Repo repo, {
    required String backendUrl,
    required String targetWorkspaceId,
    bool preserveAnonymousSession = false,
  }) async {
    final url = backendUrl.trim();
    try {
      var db = await repo.database;
      // 1) تسجيل خروج ومسح أي حساب Google شخصي مرتبط بالجهاز مع الإبقاء على اتصال القاعدة مفتوحاً
      try {
        await GoogleAuthService(db).signOut(keepDatabaseOpen: true);
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('cloud_join.L5013', e, stackTrace: st);
      }
      final oldUid = await FirebaseAuthRest.savedUid(repo);
      var root = url;
      while (root.endsWith('/')) {
        root = root.substring(0, root.length - 1);
      }
      if (root.isNotEmpty && oldUid.isNotEmpty && !preserveAnonymousSession) {
        try {
          await _delete(
              '$root/workspaces/_registry/accounts_index/${Uri.encodeComponent(oldUid)}.json');
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('cloud_join.L5023', e, stackTrace: st);
        }
      }
      final st = await repo.settings();
      final oldEmail = (st['account.email'] ?? st['email'] ?? '').trim();
      if (root.isNotEmpty && oldEmail.isNotEmpty) {
        try {
          final emailKey = AccountWorkspace.emailToKey(oldEmail);
          await _delete('$root/workspaces/_registry/emails_index/$emailKey.json');
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('cloud_join.L5031', e, stackTrace: st);
        }
      }
      await FirebaseAuthRest.clearSession(
        repo,
        keepDatabaseOpen: true,
        preserveAnonymous: preserveAnonymousSession,
      );
      if (!preserveAnonymousSession && targetWorkspaceId.trim().isNotEmpty) {
        await FirebaseAuthRest.ensureScopedAnonymous(
          repo,
          targetWorkspaceId.trim(),
        );
      }
      await FirebaseAuthRest.initSilentAuth(
        repo,
        forceReload: !preserveAnonymousSession,
      );
      try {
        await FirebaseAuthRest.cloudIdToken();
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('cloud_join.L5050', e, stackTrace: st);
      }
      db = await repo.database;
      await db.delete('settings',
          where: "key IN ('account.email','email','user.email')");

      // 2) إذا كان لهذا الجهاز مساحة سابقة خاصة به (كمدير فردي قبل الانضمام)، نحذفها من السحابة
      final oldLocalWs = repo.requireWorkspaceId;
      final ourId = await ensureDeviceId(repo);
      if (root.isNotEmpty &&
          oldLocalWs.isNotEmpty &&
          oldLocalWs != 'default' &&
          oldLocalWs != targetWorkspaceId) {
        final onlyOurs =
            await _workspaceHasOnlyOurDevice(url, oldLocalWs, ourId);
        if (onlyOurs) {
          try {
            await _delete(
                '$root/workspaces/${Uri.encodeComponent(oldLocalWs)}.json');
          } catch (e, st) {
            DiagnosticLogger.instance.recordError('cloud_join.L5068', e, stackTrace: st);
          }
        } else {
          // إذا كان عضواً في مؤسسة سابقة، نعزله منها رسمياً
          try {
            final oldRoot = _root(url, oldLocalWs);
            final encOld = Uri.encodeComponent(ourId);
            final nowIso = DateTime.now().toIso8601String();
            await _putJson('$oldRoot/evictions/$encOld.json', {
              'deviceId': ourId,
              'reason': 'isolated_joined_another_workspace',
              'evictedAt': nowIso,
            });
            final oldRoster = await _getJson('$oldRoot/roster/$encOld.json');
            if (oldRoster != null) {
              await _putJson('$oldRoot/roster/$encOld.json', {
                ...oldRoster,
                'is_paired': 0,
                'revoked_at': nowIso,
                'expelled_at': nowIso,
                'isolation_reason': 'joined_another_workspace',
              });
            }
          } catch (e, st) {
            DiagnosticLogger.instance.recordError('cloud_join.L5090', e, stackTrace: st);
          }
        }
      }

      // 3) تفريغ جميع الجداول المحاسبية المحلية مع حفظ العمليات في الأرشيف
      db = await repo.database;
      await FactoryReset.wipeAccountingTables(db, preserveOperations: true);
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L5097', e, stackTrace: st);
    }
  }

  /// (دفعة 58 — متطلب 11) «طلب مغادرة»: العضو يكتب طلباً في نفس عقدة
  /// /joinRequests بوسم kind=leave — يصل للمدير لحظياً عبر نفس قناة SSE
  /// ليقرّه (طرد نظيف + بث شاهدة) أو يرفضه.
  /// (إصلاح تسليم الإدارة) رفع فوري لعلم الملكية الجديد إلى roster:
  /// عقدة المالك الجديد تُرفع بـ is_owner=1 ودور admin، وعقدة المدير
  /// السابق بـ is_owner=0 — حتى تلتقط المصالحة الدورية على كل الأجهزة
  /// الملكية الجديدة حتى لو سبقت وصولَ العمليات.
  static Future<void> pushOwnershipToRoster(
    Repo repo, {
    required String backendUrl,
    required String workspaceId,
    required String newOwnerDeviceId,
    required String previousOwnerDeviceId,
  }) async {
    final url = backendUrl.trim();
    _validateHttps(url);
    final root = _root(url, workspaceId);
    final db = await repo.database;
    for (final id in [newOwnerDeviceId, previousOwnerDeviceId]) {
      final rows = await db.rawQuery(
          'SELECT d.*, u.role AS user_role FROM devices d '
          'LEFT JOIN users u ON u.id = d.user_id WHERE d.id = ?',
          [id]);
      if (rows.isEmpty) continue;
      await _putJson(
          '$root/roster/${Uri.encodeComponent(id)}.json',
          _safeDeviceRow(Map<String, Object?>.from(rows.first)),
          timeout: const Duration(seconds: 20));
    }
  }

  static Future<void> requestLeave(
    Repo repo, {
    required String backendUrl,
    String workspaceId = 'default',
  }) async {
    final url = backendUrl.trim();
    _validateHttps(url);
    final ourId = await ensureDeviceId(repo);
    final db = await repo.database;
    final own = await db.query('devices',
        where: 'id = ?', whereArgs: [ourId], limit: 1);
    final name = own.isNotEmpty ? '${own.first['name'] ?? ''}'.trim() : '';
    final uid = FirebaseAuthRest.currentUid.trim();
    await _putJson(requestPath(url, workspaceId, ourId), {
      'deviceId': ourId,
      if (uid.isNotEmpty && !uid.startsWith('email:')) 'uid': uid,
      'deviceName': name.isEmpty ? 'جهاز عضو' : name,
      'kind': 'leave',
      'platform': Platform.operatingSystem,
      'status': 'pending',
      'requestedAt': DateTime.now().toIso8601String(),
    }, timeout: const Duration(seconds: 20));
  }

  /// (المدير) حذف طلب انضمام/مغادرة من السحابة (رفض أو تنظيف).
  static Future<void> deleteJoinRequest({
    required String backendUrl,
    String workspaceId = 'default',
    required String deviceId,
    String? reqKey,
  }) {
    final targetKey =
        (reqKey != null && reqKey.trim().isNotEmpty) ? reqKey.trim() : deviceId;
    return _delete(requestPath(backendUrl, workspaceId, targetKey));
  }

  /// (المدير) اعتماد طلب مغادرة عضو: يوسم الطلب بـ approved مع حفظ `uid`
  /// و`kind: 'leave'` وختم الخادم الذري ليلتقطه العضو فوراً حتى بعد حذفه من `/members`.
  static Future<void> approveLeaveRequest({
    required String backendUrl,
    required String workspaceId,
    required String deviceId,
    String? targetUid,
  }) async {
    final path = requestPath(backendUrl, workspaceId, deviceId);
    final root = _root(backendUrl, workspaceId);
    final enc = Uri.encodeComponent(deviceId);
    final req = await _getJson(path);
    var resolvedUid = (targetUid ?? '').trim();
    if (resolvedUid.isEmpty) {
      resolvedUid = '${req?['uid'] ?? ''}'.trim();
    }
    if (resolvedUid.isEmpty || resolvedUid.startsWith('email:')) {
      resolvedUid = '';
      for (final nodeUrl in <String>[
        '$root/roster/$enc.json',
        '$root/devices/$enc.json',
        '$root/evictions/$enc.json',
      ]) {
        try {
          final rec = await _getJson(nodeUrl);
          final ru = '${rec?['uid'] ?? ''}'.trim();
          if (ru.isNotEmpty && !ru.startsWith('email:')) {
            resolvedUid = ru;
            break;
          }
        } catch (e) {
          DiagnosticLogger.instance.recordError(
            'cloud_join.approveLeaveRequest.uid_probe',
            e,
            statusCode: e is CloudJoinException ? e.statusCode : null,
          );
        }
      }
    }
    final payload = buildApprovedLeavePayload(
      req,
      deviceId: deviceId,
      fallbackUid: resolvedUid,
      approvedAtIso: DateTime.now().toIso8601String(),
    );
    await _putJson(path, payload, timeout: const Duration(seconds: 15));
  }

  /// (العضو) فحص هل تمت الموافقة على المغادرة أو طرد الجهاز من السجل السحابي
  static Future<bool> checkLeaveOrEvicted({
    required String backendUrl,
    required String workspaceId,
    required String deviceId,
    int? joinedAtMs,
  }) async =>
      await evictionKind(
        backendUrl: backendUrl,
        workspaceId: workspaceId,
        deviceId: deviceId,
        joinedAtMs: joinedAtMs,
      ) !=
      'none';

  /// (دفعة التدقيق) تصنيف حالة الفصل عن المجموعة بدل الإجابة الثنائية —
  /// مصدر الحقيقة الوحيد الذي تشتق منه checkLeaveOrEvicted:
  ///  'none'     لا فصل.
  ///  'revoked'  حظر مؤقت (revoked_at فقط أو فك اقتران) — يوقف المزامنة
  ///             ويُبقي البيانات المحلية حتى «إعادة السماح».
  ///  'expelled' طرد نهائي (expelled_at / status=expelled / شاهد إخلاء
  ///             سحابي / مغادرة معتمدة) — يستوجب تصفير البيانات.
  static Future<String> evictionKind({
    required String backendUrl,
    required String workspaceId,
    required String deviceId,
    int? joinedAtMs,
  }) async =>
      (await probeEviction(
        backendUrl: backendUrl,
        workspaceId: workspaceId,
        deviceId: deviceId,
        joinedAtMs: joinedAtMs,
      ))
          .kind;

  /// فحص تفصيلي لشواهد الطرد/المغادرة مع تصنيف أخطاء 401/403 مقابل أعطال الشبكة
  /// العابرة (لا يُنفَّذ أي طرد كاذب عند انقطاع الإنترنت).
  static Future<EvictionProbeResult> probeEviction({
    required String backendUrl,
    required String workspaceId,
    required String deviceId,
    int? joinedAtMs,
  }) async {
    final root = _root(backendUrl, workspaceId);
    final enc = Uri.encodeComponent(deviceId);
    final joinedMs = joinedAtMs ?? 0;
    var authDenied = false;
    var networkError = false;

    void classifyProbeError(String scope, Object e) {
      final sc = e is CloudJoinException ? e.statusCode : null;
      DiagnosticLogger.instance.recordError(scope, e, statusCode: sc);
      if (DiagnosticLogger.isAuth401Or403(e, statusCode: sc)) {
        authDenied = true;
      } else if (DiagnosticLogger.isTransientNetworkError(e)) {
        networkError = true;
      }
    }

    // 1) فحص طلب المغادرة أولاً (يبقى مقروءاً للعضو بفضل uid حتى بعد حذف /members/$uid)
    try {
      final req = await _getJson(requestPath(backendUrl, workspaceId, deviceId));
      if (req != null &&
          '${req['status'] ?? ''}' == 'approved' &&
          '${req['kind'] ?? ''}' == 'leave') {
        return const EvictionProbeResult(kind: 'expelled');
      }
    } catch (e) {
      classifyProbeError('cloud_join.eviction.joinRequests', e);
    }

    // 2) فحص شاهدة الطرد الصريحة (evictions) بمعزل عن بقية الفحوصات
    try {
      final eviction = await _getJson('$root/evictions/$enc.json');
      if (eviction != null) {
        final evictMs = extractEvictionTimeMs(eviction);
        if (joinedMs > 0 && (evictMs == 0 || evictMs <= joinedMs + 5000)) {
          // شاهد قديم سابق لانضمام معتمد — يُمسح ولا يَطرد.
          try {
            await _delete('$root/evictions/$enc.json');
            await _delete('$root/revoked_devices/$enc.json');
            await _delete('$root/ejected_devices/$enc.json');
          } catch (e) {
            DiagnosticLogger.instance.recordError(
              'cloud_join.eviction.stale_cleanup',
              e,
              statusCode: e is CloudJoinException ? e.statusCode : null,
            );
          }
        } else {
          return const EvictionProbeResult(kind: 'expelled');
        }
      }
    } catch (e) {
      classifyProbeError('cloud_join.eviction.evictions', e);
    }

    // 3) فحص عقدة السجل (roster) بمعزل عن بقية الفحوصات
    try {
      final roster = await _getJson('$root/roster/$enc.json');
      if (roster != null) {
        final expelledStr = '${roster['expelled_at'] ?? ''}'.trim();
        final revokedStr = '${roster['revoked_at'] ?? ''}'.trim();
        final expelled = expelledStr.isNotEmpty ||
            '${roster['status'] ?? ''}' == 'expelled';
        final revoked = revokedStr.isNotEmpty;
        final unpaired = _isUnpairedValue(roster['is_paired']);
        if (expelled || revoked || unpaired) {
          final rosterEvictMs = extractEvictionTimeMs(roster);
          if (joinedMs > 0 &&
              (rosterEvictMs == 0 || rosterEvictMs <= joinedMs + 5000)) {
            try {
              await _putJson('$root/roster/$enc.json', {
                ...roster,
                'status': 'active',
                'revoked': false,
                'revoked_at': '',
                'expelled_at': '',
                'is_paired': 1,
                'last_seen': DateTime.now().millisecondsSinceEpoch,
              });
            } catch (e) {
              DiagnosticLogger.instance.recordError(
                'cloud_join.eviction.roster_heal',
                e,
                statusCode: e is CloudJoinException ? e.statusCode : null,
              );
            }
          } else if (expelled) {
            return const EvictionProbeResult(kind: 'expelled');
          } else {
            return const EvictionProbeResult(kind: 'revoked');
          }
        }
      }
    } catch (e) {
      classifyProbeError('cloud_join.eviction.roster', e);
    }

    // غياب السجل أو تأخره لا يعني أبداً الطرد — لا طرد بالظن أو بالغياب المؤقت
    return EvictionProbeResult(
      kind: 'none',
      authDenied: authDenied,
      networkError: networkError,
    );
  }

  /// (العضو) تأكيد وجود الجهاز في سجل الأجهزة السحابي (roster)
  /// إذا كان السجل خالياً من العقدة لأي سبب، يُعاد رفعها لضمان ظهوره لدى المدير في إدارة المجموعة
  static Future<void> ensureMemberRosterPresence({
    required String backendUrl,
    required String workspaceId,
    required String deviceId,
    required Map<String, Object?> deviceRow,
  }) async {
    try {
      // صمام أمان حاسم: لا يُعاد رفع العضو إلى السجل إذا كان موسوماً بالطرد أو الإلغاء أو فك الاقتران
      if ('${deviceRow['expelled_at'] ?? ''}'.isNotEmpty ||
          '${deviceRow['revoked_at'] ?? ''}'.isNotEmpty ||
          (deviceRow['is_paired'] as int? ?? 1) == 0) {
        return;
      }
      final root = _root(backendUrl, workspaceId);
      final enc = Uri.encodeComponent(deviceId);
      // إذا كانت هناك شاهدة طرد صريحة في /evictions، لا يُعاد رفعه نهائياً
      final eviction = await _getJson('$root/evictions/$enc.json');
      if (eviction != null) {
        return;
      }
      final existing = await _getJson('$root/roster/$enc.json');
      if (existing != null) {
        // إذا كان السجل السحابي يوسم الجهاز بالطرد أو الحظر، لا نكتب فوقه أبداً
        if ('${existing['expelled_at'] ?? ''}'.trim().isNotEmpty ||
            '${existing['revoked_at'] ?? ''}'.trim().isNotEmpty ||
            (existing['is_paired'] as int? ?? 1) == 0 ||
            '${existing['status'] ?? ''}' == 'expelled') {
          return;
        }
        return;
      }
      final curUid = FirebaseAuthRest.currentUid.trim();
      await _putJson(
        '$root/roster/$enc.json',
        {
          ..._safeDeviceRow(deviceRow),
          if (curUid.isNotEmpty) 'uid': curUid,
        },
        timeout: const Duration(seconds: 15),
      );
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L5405', e, stackTrace: st);
    }
  }

  /// (المدير) جلب طلبات الانضمام والمغادرة المعلّقة.
  static Future<List<Map<String, Object?>>> fetchJoinRequests(
    Repo repo, {
    required String backendUrl,
    String workspaceId = 'default',
  }) async {
    final all =
        await _getJson('${_root(backendUrl, workspaceId)}/joinRequests.json');
    if (all == null) return const [];

    final byDevice = <String, Map<String, Object?>>{};
    for (final e in all.entries) {
      final v = e.value;
      if (v is! Map) continue;
      final m = Map<String, Object?>.from(v);
      final status = '${m['status'] ?? 'pending'}';
      if (status != 'pending') continue;
      final devId = '${m['deviceId'] ?? e.key}'.trim();
      if (devId.isEmpty) continue;
      m['deviceId'] = devId;
      m['reqKey'] = e.key;
      final prev = byDevice[devId];
      if (prev == null) {
        byDevice[devId] = m;
      } else {
        final prevAt = '${prev['requestedAt'] ?? ''}';
        final curAt = '${m['requestedAt'] ?? ''}';
        final cmp = curAt.compareTo(prevAt);
        if (cmp > 0 || (cmp == 0 && e.key != devId)) {
          byDevice[devId] = m;
        }
      }
    }
    final out = byDevice.values.toList();
    out.sort((a, b) =>
        '${a['requestedAt']}'.compareTo('${b['requestedAt']}'));
    return out;
  }

  /// (المدير — خطوة 4أ) الموافقة: تعيين الدور + تسجيل الجهاز في roster
  /// + تحديث الطلب إلى approved ليستلمه الجهاز المنتظر فوراً.
  /// (إصلاح 2026-09-18 — طلبات الانضمام لا تزال تظهر بعد الموافقة)
  /// كان الترتيب: إنشاء مستخدم + جهاز محلي → رفع roster → كتابة approved.
  /// إن فشلت كتابة approved (شبكة) يبقى الطلب pending في السحابة، فيظهر
  /// مرة أخرى عند المدير رغم أن الجهاز انضاف محلياً — «طلبات لا تزال تظهر».
  /// الإصلاح الجذري: كتابة approved **أولاً** فوراً (يُخفي الطلب من قائمة
  /// pending ويُنبه العضو لحظياً)، ثم إكمال بقية العمل في الخلفية. حتى لو
  /// فشل roster لاحقاً، الطلب يبقى approved ولن يظهر مرة أخرى كـ pending.
  static Future<({String reqKey, Map<String, Object?>? req})>
      _resolveJoinRequestTarget({
    required String backendUrl,
    required String workspaceId,
    required String deviceId,
    String? reqKey,
  }) async {
    final explicitKey = (reqKey ?? '').trim();
    if (explicitKey.isNotEmpty) {
      final rec = await _getJson(
        requestPath(backendUrl, workspaceId, explicitKey),
      );
      return (reqKey: explicitKey, req: rec);
    }

    final directRec = await _getJson(
      requestPath(backendUrl, workspaceId, deviceId),
    );
    try {
      final all = await _getJson(
        '${_root(backendUrl, workspaceId)}/joinRequests.json',
      );
      if (all != null) {
        String? bestKey;
        Map<String, Object?>? bestRec;
        for (final e in all.entries) {
          final v = e.value;
          if (v is! Map) continue;
          final m = Map<String, Object?>.from(v);
          if ('${m['status'] ?? 'pending'}' != 'pending') continue;
          final d = '${m['deviceId'] ?? e.key}'.trim();
          if (d != deviceId) continue;
          if (bestRec == null) {
            bestKey = e.key;
            bestRec = m;
          } else {
            final prevAt = '${bestRec['requestedAt'] ?? ''}';
            final curAt = '${m['requestedAt'] ?? ''}';
            final cmp = curAt.compareTo(prevAt);
            if (cmp > 0 || (cmp == 0 && e.key != deviceId)) {
              bestKey = e.key;
              bestRec = m;
            }
          }
        }
        if (bestKey != null && bestRec != null) {
          return (reqKey: bestKey, req: bestRec);
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L5505', e, stackTrace: st);
    }
    return (reqKey: deviceId, req: directRec);
  }

  static Future<void> approveJoinRequest(
    Repo repo, {
    required String backendUrl,
    required String deviceId,
    required String deviceName,
    required String roleCode,
    String workspaceId = 'default',
    String? reqKey,
  }) async {
    if (!await repo.isWorkspaceOwner()) {
      throw const CloudJoinException(
          'الموافقة على طلبات الانضمام متاحة لمالك المنشأة فقط.');
    }
    final ourOwnDeviceId = await ensureDeviceId(repo);
    if (deviceId == ourOwnDeviceId) {
      throw const CloudJoinException('لا يمكن لجهاز المدير قبول نفسه كعضو في مجموعته.');
    }
    await _ensureSubscriptionAllows(repo);
    // 1) التحقق من المقاعد وقراءة الطلب الأصلي بمفتاحه الفعلي بالتوازي
    final preChecks = await Future.wait<Object?>([
      _ensureSeatAvailable(repo,
          backendUrl: backendUrl,
          workspaceId: workspaceId,
          joiningDeviceId: deviceId),
      _resolveJoinRequestTarget(
        backendUrl: backendUrl,
        workspaceId: workspaceId,
        deviceId: deviceId,
        reqKey: reqKey,
      ),
    ]);
    final target = preChecks[1] as ({String reqKey, Map<String, Object?>? req});
    final effectiveReqKey = target.reqKey;
    final existingReq = target.req;

    // 2) إعداد المستخدم والجهاز محلياً
    final db = await repo.database;
    final now = DateTime.now().toIso8601String();
    final initialRole = UserRole.values.firstWhere((r) => r.code == roleCode,
        orElse: () => UserRole.cashier);
    // منع تعيين رتبة مدير لجهاز منضم عبر الموافقة — الرتبة الافتراضية كاشير
    final role =
        initialRole == UserRole.admin ? UserRole.cashier : initialRole;
    final perms = defaultPerms(role);
    final permStr =
        perms.entries.where((e) => e.value).map((e) => e.key).join(',');

    int uid;
    String effectiveName = deviceName.trim();
    bool reuse = false;
    final existing = await db.query('users',
        columns: ['id'],
        where: "name = ? AND is_me = 0 AND COALESCE(deleted_at,'') = ''",
        whereArgs: [effectiveName],
        limit: 1);
    if (existing.isNotEmpty) {
      final candId = existing.first['id'] as int;
      final linked = await db.query('devices',
          columns: ['id'],
          where:
              "user_id = ? AND id <> ? AND COALESCE(revoked_at,'') = '' AND COALESCE(expelled_at,'') = '' AND is_paired = 1",
          whereArgs: [candId, deviceId],
          limit: 1);
      if (linked.isEmpty) {
        reuse = true;
        uid = candId;
        await db.update(
            'users',
            {
              'role': role.code,
              'permissions': permStr,
              'device_id': deviceId,
              'active': 1,
              'updated_at': now,
            },
            where: 'id = ?',
            whereArgs: [uid]);
      } else {
        var suffix = 2;
        var baseName = effectiveName;
        while (true) {
          final tryName = '$baseName $suffix';
          final dup = await db.query('users',
              columns: ['id'],
              where: "name = ? AND COALESCE(deleted_at,'') = ''",
              whereArgs: [tryName],
              limit: 1);
          if (dup.isEmpty) {
            effectiveName = tryName;
            break;
          }
          suffix++;
          if (suffix > 99) break;
        }
      }
    }
    if (!reuse) {
      final newUid = newGlobalId();
      await db.insert('users', {
        'id': newUid,
        'name': effectiveName,
        'role': role.code,
        'pin': '',
        'password': '',
        'permissions': permStr,
        'device_id': deviceId,
        'is_me': 0,
        'active': 1,
        'workspace_id': repo.requireWorkspaceId,
        'deleted_at': '',
        'created_at': now,
        'updated_at': now,
      });
      uid = newUid;
    } else {
      uid = existing.first['id'] as int;
    }

    try {
      if (await repo.isWorkspaceOwner()) {
        final userRow = await db.query('users',
            where: 'id = ?', whereArgs: [uid], limit: 1);
        if (userRow.isNotEmpty) {
          final payload = Map<String, Object?>.from(userRow.first);
          final wsVal = repo.requireWorkspaceId.trim();
          if (wsVal.isNotEmpty && wsVal != 'default') {
            payload['workspace_id'] = wsVal;
          }
          await repo.queueOperation(
            entityType: EntityKind.user,
            entityId: '$uid',
            opType: reuse ? OpKind.update : OpKind.create,
            payload: payload,
          );
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L5638', e, stackTrace: st);
    }

    // ضمان وجود سجل المنشأة الأب أولاً قبل إدراج سجل الجهاز العضو في جدول devices
    final targetWsId = repo.requireWorkspaceId.trim().isNotEmpty
        ? repo.requireWorkspaceId.trim()
        : (workspaceId.trim().isNotEmpty ? workspaceId.trim() : 'default');
    await AppDatabase.ensureWorkspaceRow(db, targetWsId);
    final deviceRow = <String, Object?>{
      'id': deviceId,
      'workspace_id': targetWsId,
      'name': deviceName,
      'is_paired': 1,
      'is_owner': 0,
      'user_id': uid,
      'revoked_at': '',
      'expelled_at': '',
      'last_seen_at': now,
      'created_at': now,
      'updated_at': now,
    };
    await db.insert('devices', deviceRow,
        conflictAlgorithm: ConflictAlgorithm.replace);

    // تطهير أي عمليات أو إعدادات طرد/حظر قديمة لهذا الجهاز على جهاز المدير
    // حتى لا تدخل في اللقطة أو تعود عبر /operations فتطرد العضو بعد قبوله!
    try {
      await db.delete(
        'settings',
        where: 'key IN (?, ?)',
        whereArgs: ['deviceExpelled:$deviceId', 'deviceRevoked:$deviceId'],
      );
      await db.delete(
        'sync_queue',
        where:
            "operation_id IN (SELECT id FROM operations WHERE entity_id IN (?, ?) OR (entity_type = 'user' AND op_type = 'delete' AND payload LIKE ?))",
        whereArgs: [
          'deviceExpelled:$deviceId',
          'deviceRevoked:$deviceId',
          '%$deviceId%',
        ],
      );
      await db.delete(
        'operations',
        where:
            "entity_id IN (?, ?) OR (entity_type = 'user' AND op_type = 'delete' AND payload LIKE ?)",
        whereArgs: [
          'deviceExpelled:$deviceId',
          'deviceRevoked:$deviceId',
          '%$deviceId%',
        ],
      );
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L5689', e, stackTrace: st);
    }

    // 3) إرسال إشارة approved + تحديث الروستر والمقاعد + حذف شواهد الطرد
    // في دفعة متوازية ذرية واحدة عبر Future.wait (< 1 ثانية) لمنع الطرد الذاتي الخاطئ
    final root = _root(backendUrl, workspaceId);
    final encApproved = Uri.encodeComponent(deviceId);
    final memberUid = '${existingReq?['uid'] ?? ''}'.trim();
    final memberFp =
        '${existingReq?['fingerprint'] ?? existingReq?['hw_fingerprint'] ?? ''}'
            .trim();
    final approvalNowMs = DateTime.now().millisecondsSinceEpoch;

    final reqSupportsGzip =
        '${existingReq?['snap_encoding'] ?? ''}'.trim() ==
            SnapshotApply.kGzipEncoding;
    var snapshotSource = reqSupportsGzip ? 'joinSnapshot_gz' : 'joinSnapshot';
    var snapshotWatermarkMs = 0;

    Future<void> writeApprovedSignal() async {
      try {
        await _putJson(requestPath(backendUrl, workspaceId, effectiveReqKey), {
          ...?existingReq,
          'deviceId': deviceId,
          'kind': 'join',
          'status': 'approved',
          'role': roleCode,
          'snapshotSource': snapshotSource,
          if (snapshotWatermarkMs > 0)
            'snapshotWatermarkMs': snapshotWatermarkMs,
          'approvedAtMs': approvalNowMs,
          'approvedAt': {'.sv': 'timestamp'},
          'deleteAfterMs': approvalNowMs + _approvedRequestTtl.inMilliseconds,
          'expiresAt':
              DateTime.now().add(_approvedRequestTtl).toIso8601String(),
        }, timeout: const Duration(seconds: 15));
        if (effectiveReqKey != deviceId) {
          // تنظيف الطلب القديم العالق على المفتاح المباشر إن وُجد بعد اعتماد الطلب الفريد.
          try {
            await _delete(
              requestPath(backendUrl, workspaceId, deviceId),
              refreshOnReject: false,
            );
          } catch (e, st) {
            DiagnosticLogger.instance.recordError('cloud_join.L5731', e, stackTrace: st);
          }
        }
      } catch (e) {
        throw CloudJoinException(
            '❌ فشل الموافقة: تعذر تحديث حالة الطلب في السحابة.\n'
            'السبب: $e\n'
            'الحل: تحقق من الإنترنت وأعد المحاولة.');
      }
    }

    Future<void> uploadJoinSnapshotOnly() async {
      try {
        // إعادة استخدام لقطة حديثة (< ساعتين) فقط عند تطابق مخطط القاعدة وعدم وجود
        // عمليات معلقة محلياً غير مدفوعة (لضمان عدم ضياع صف المستخدم أو أي فاتورة).
        final dbSnap = await repo.database;
        var hasPendingOps = true;
        try {
          final pendingRows = await dbSnap.rawQuery(
            "SELECT COUNT(*) c FROM sync_queue WHERE status IN ('pending','syncing')",
          );
          hasPendingOps = ((pendingRows.first['c'] as int?) ?? 0) > 0;
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('cloud_join.L5752', e, stackTrace: st);
        }

        if (!hasPendingOps) {
          final reuseNode = reqSupportsGzip ? 'snapshot_gz' : 'snapshot';
          try {
            final existingSnap = await _getJson('$root/$reuseNode.json');
            if (existingSnap != null) {
              final sVer = (existingSnap['schemaVersion'] as num?)?.toInt() ??
                  int.tryParse('${existingSnap['schemaVersion'] ?? ''}') ??
                  0;
              final wm = extractSnapshotWatermarkMs(existingSnap);
              final ageMs = approvalNowMs - wm;
              final hasValidData = reqSupportsGzip
                  ? ('${existingSnap['encoding'] ?? ''}' ==
                          SnapshotApply.kGzipEncoding &&
                      existingSnap['data_gz'] is String &&
                      (existingSnap['data_gz'] as String).isNotEmpty)
                  : (existingSnap['data'] is Map);
              if (hasValidData &&
                  sVer == AppDatabase.schemaVersion &&
                  wm > 0 &&
                  ageMs >= 0 &&
                  ageMs <= const Duration(hours: 2).inMilliseconds) {
                if (!reqSupportsGzip) {
                  // حذف أي joinSnapshot.json قديمة حتى لا يسحبها العضو القديم قبل snapshot.json.
                  await _delete(
                    '$root/joinSnapshot.json',
                    refreshOnReject: false,
                  );
                }
                snapshotSource = reuseNode;
                snapshotWatermarkMs = wm;
                return;
              }
            }
          } catch (e, st) {
            DiagnosticLogger.instance.recordError('cloud_join.L5787', e, stackTrace: st);
          }
        }

        // بناء لقطة انضمام سريعة وخفيفة بدون تضمين صور الأصناف (تتزامن لاحقاً عبر العمليات)
        final snap = await buildWorkspaceSnapshot(
          repo,
          hostDeviceId: ourOwnDeviceId,
          includeMediaThumbs: false,
          skipCatalogHeal: true,
        );
        final snapTs = DateTime.now().millisecondsSinceEpoch;
        if (reqSupportsGzip) {
          final gzPayload = await SnapshotApply.buildGzipEnvelopeAsync(
            snap,
            schemaVersion: AppDatabase.schemaVersion,
            hostDeviceId: ourOwnDeviceId,
            compactedThroughTs: snapTs,
            kind: 'join_snapshot',
            createdAt: now,
          );
          await _putJson(
            '$root/joinSnapshot_gz.json',
            gzPayload,
            timeout: const Duration(seconds: 30),
          );
          snapshotSource = 'joinSnapshot_gz';
        } else {
          final checksum = SnapshotApply.computeSnapshotChecksum(snap);
          final counts = SnapshotApply.computeTableCounts(snap);
          final snapPayload = {
            'schemaVersion': AppDatabase.schemaVersion,
            'createdAt': now,
            'hostDeviceId': ourOwnDeviceId,
            'compacted_through_ts': snapTs,
            'serverWatermarkMs': {'.sv': 'timestamp'},
            'checksum': checksum,
            'counts': counts,
            'data': snap,
          };
          await _putJson(
            '$root/joinSnapshot.json',
            snapPayload,
            timeout: const Duration(seconds: 30),
          );
          snapshotSource = 'joinSnapshot';
        }
        snapshotWatermarkMs = snapTs;
        if (dbSnap.isOpen) {
          await dbSnap.insert(
            'sync_meta',
            {
              'key': 'snapshotThroughTs:$targetWsId',
              'value': '$snapTs',
            },
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
        }
      } catch (e) {
        throw CloudJoinException(
          '❌ فشل رفع اللقطة الذرية للمنشأة قبل اعتماد العضو.\n'
          'السبب: $e\n'
          'الحل: تأكد من استقرار الإنترنت وأعد المحاولة.',
        );
      }
    }

    Future<void> writeRosterStrict() async {
      try {
        await _putJson(
          '$root/roster/$encApproved.json',
          {
            ..._safeDeviceRow(deviceRow),
            if (memberUid.isNotEmpty) 'uid': memberUid,
            if (memberFp.isNotEmpty) 'fingerprint': memberFp,
            if (memberFp.isNotEmpty) 'hw_fingerprint': memberFp,
            'status': 'active',
            'revoked': false,
            'joined_at_ms': approvalNowMs,
            'approved_at_ms': approvalNowMs,
            'is_paired': 1,
            'is_owner': 0,
            'revoked_at': '',
            'expelled_at': '',
            'user_id': uid,
            'user_role': role.code,
            'user_permissions': permStr,
            'app_product': 'almohaseb_plus',
          },
          timeout: const Duration(seconds: 20),
        );
      } catch (e) {
        throw CloudJoinException(
          '❌ فشل تسجيل العضو في سجل المنشأة السحابي (roster).\n'
          'السبب: $e\n'
          'الحل: تأكد من استقرار الإنترنت وأعد المحاولة.',
        );
      }
    }

    Future<void> clearEvictionsBestEffort() async {
      for (final node in const [
        'evictions',
        'revoked_devices',
        'ejected_devices',
      ]) {
        try {
          await _delete(
            '$root/$node/$encApproved.json',
            refreshOnReject: false,
          );
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('cloud_join.L5897', e, stackTrace: st);
        }
      }
    }

    // الترتيب المترابط الموثوق:
    // 1) إزالة أي شواهد طرد سابقة للجهاز المستهدف أولاً.
    // 2) تسجيل العضو في roster و members ورفع اللقطة المحدثة.
    // 3) بعد اكتمال الخطوات أعلاه بنجاح، نكتب إشارة approved حتى يجد العضو صلاحياته ولقطته جاهزة فوراً.
    await clearEvictionsBestEffort();
    await Future.wait<void>([
      uploadJoinSnapshotOnly(),
      writeRosterStrict(),
      if (memberUid.isNotEmpty)
        () async {
          final mUrl = '$root/members/${Uri.encodeComponent(memberUid)}.json';
          final mBody = {
            'role': role.code,
            'uid': memberUid,
            'deviceId': deviceId,
            'joined_at': {'.sv': 'timestamp'},
          };
          try {
            await _putJson(
              mUrl,
              mBody,
              timeout: const Duration(seconds: 15),
              refreshOnReject: false,
            );
          } catch (e, st) {
            DiagnosticLogger.instance.recordError('cloud_join.L5925', e, stackTrace: st);
            try {
              await _putJson(
                mUrl,
                mBody,
                timeout: const Duration(seconds: 15),
                refreshOnReject: true,
              );
            } catch (e, st) {
              DiagnosticLogger.instance.recordError('cloud_join.L5933', e, stackTrace: st);
            }
          }
        }(),
    ]);

    await writeApprovedSignal();

    // 3) في الخلفية بعد إتمام الموافقة فوراً: إعادة جدولة ضخ صور الأصناف (بدون ضغط) والشعار
    //    بطابع زمني أحدث من serverWatermarkMs ليحصل العضو الجديد على كافة صور المنتجات والشعار.
    unawaited(Future<void>(() async {
      try {
        await Future<void>.delayed(const Duration(seconds: 2));
        await repo.backfillCloudMediaIfNeeded(forceItems: true);
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('cloud_join.L5946', e, stackTrace: st);
      }
    }));
  }

  /// ══ (2026-09-22 — توجيه العمليات بين الأجهزة) ══
  /// أين يسكن هذا الجهاز في السحابة؟ يمسح سجلات (roster) كل المساحات
  /// ويعيد المساحة التي تضم معرّف جهازنا، مرجَّحة بالأحدث نشاطاً
  /// (last_sync_at ثم last_seen_at/updated_at).
  ///
  /// هذه هي الحقيقة المشتركة بين الأجهزة: إن اختلف عنها الربط المحلي
  /// كتب الجهاز عملياته في مسار لا يقرأه أحد — «الأسهم خضراء ولا شيء
  /// ينتقل» — وهو بالضبط العطل المُبلَّغ عنه. تُستدعى قبل بناء النقل
  /// السحابي في كل دورة، وعند ربط الحساب.
  /// نتيجة المسح: [workspaceId] المساحة التي يحمل سجلها هذا الجهاز
  /// (أو فارغاً)، و[scanned] هل نجح المسح أصلاً — فتعذّر الوصول
  /// للسحابة **ليس** معناه «لا عضوية»، والخلط بينهما يجعلنا نسترجع
  /// مساحة من الفهرس ثم نُهيّئها فنمحو بيانات مجموعة غيرنا.
  static Future<({String workspaceId, bool scanned})> scanWorkspaceOfDevice(
    String backendUrl,
    String deviceId, {
    int maxScan = 40,
  }) async {
    if (deviceId.isEmpty) return (workspaceId: '', scanned: false);
    final base = backendUrl.replaceAll(RegExp(r'/+$'), '');
    // مفاتيح المساحات فقط (shallow) — قراءة الشجرة كاملة تحمل كل
    // العمليات فتثقل الشبكة بلا داع.
    Map<String, dynamic>? wsMap;
    var scanned = false;
    try {
      // (F-1b) مسح موثّق بنمط cloud_join نفسه (_getJson): القواعد تشترط
      // auth != null — الطلب العاري يُرفض 401 فيُحسب «فشل مسح» كاذباً
      // يعطّل الانضمام رغم أن السحابة تعمل.
      // (حدّ القواعد) جذر workspaces للقراءة أدمن فقط؛ الجهاز العادي
      // يُرفض حتى موثّقاً — استرداده الفعلي عبر device_index (F-1a)
      // وفحص roster المباشر، وهنا يكفي ألّا نُبلّغ فشل مسح كاذباً.
      wsMap = await _getJson('$base/workspaces.json?shallow=true');
      // وصلنا السحابة فعلاً (حتى لو أجابت بلا مساحات) ⇒ المسح ناجح.
      scanned = true;
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L5984', e, stackTrace: st);
    }
    final ids = <String>[];
    wsMap?.forEach((k, _) {
      if (k.isEmpty || k == '_registry' || k.startsWith('_')) return;
      if (ids.length < maxScan) ids.add(k);
    });
    if (ids.isEmpty) return (workspaceId: '', scanned: scanned);
    String best = '';
    int bestTs = -1;
    for (final ws in ids) {
      Map? row;
      try {
        final r = await _getJson(
            '${_root(backendUrl, ws)}/roster/'
            '${Uri.encodeComponent(deviceId)}.json');
        if (r is Map) row = r;
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('cloud_join.L6000', e, stackTrace: st);
      }
      if (row == null) continue;
      if ('${row['revoked_at'] ?? ''}'.trim().isNotEmpty ||
          '${row['expelled_at'] ?? ''}'.trim().isNotEmpty ||
          (row['is_paired'] as int? ?? 1) == 0) {
        continue;
      }
      int ms(Object? v) =>
          DateTime.tryParse('${v ?? ''}')?.millisecondsSinceEpoch ?? 0;
      final ts = [
        ms(row['last_sync_at']),
        ms(row['last_seen_at']),
        ms(row['updated_at']),
      ].reduce((a, b) => a > b ? a : b);
      if (ts > bestTs) {
        bestTs = ts;
        best = ws;
      }
    }
    return (workspaceId: best, scanned: true);
  }

  /// (2026-09-22) مسح سجلات المساحات للبحث عن سجل هذا الجهاز —
  /// تُعيد فارغاً إن لم يوجد له سجل في أي مساحة.
  static Future<String> findWorkspaceOfDevice(
    String backendUrl,
    String deviceId, {
    int maxScan = 40,
  }) async =>
      (await scanWorkspaceOfDevice(backendUrl, deviceId, maxScan: maxScan))
          .workspaceId;

  /// هل هذه المساحة لجهازنا وحده؟ (لا سجل لعضو آخر فيها) — حارس يمنع
  /// تهيئة مساحة ما زال فيها أعضاء: لا تُمحى بيانات غيرنا ولو بدا
  /// الجهاز «جديداً» (تثبيت جديد أو بعد مسح بياناته).
  static Future<bool> _workspaceHasOnlyOurDevice(
    String backendUrl,
    String workspaceId,
    String deviceId,
  ) async {
    try {
      final raw = await _getJson(
          '${_root(backendUrl, workspaceId)}/roster.json?shallow=true');
      if (raw == null) return false; // غير متأكدين: لا نمحو
      final roster = Map<dynamic, dynamic>.from(raw);
      if (roster.isEmpty) return true;
      for (final k in roster.keys) {
        if ('$k' != deviceId) return false;
      }
      return true;
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L6050', e, stackTrace: st);
      return false; // إن تعذّر التحقق لا نُقدم على محو شيء
    }
  }

  /// ══ (2026-09-22 — مساحة واحدة لكل جهاز) ══
  /// البصمة (فهرس device_index) تعرّف الجهاز ولو اختلف بريد جوجل:
  /// نعيد استخدام مساحته السابقة نفسها بدل إنشاء مساحة جديدة لكل
  /// تسجيل — فلا يتفرّق أعضاء المجموعة في مساحات متوازية.
  static Future<String> workspaceOfDeviceIndex(
    Repo repo,
    String backendUrl,
  ) async {
    try {
      final fp = await DeviceRegistry.fingerprintKey(repo);
      if (fp.isEmpty) return '';
      final base = backendUrl.replaceAll(RegExp(r'/+$'), '');
      final rawRec = await _getJson(
          '$base/workspaces/_registry/device_index/'
          '${Uri.encodeComponent(fp)}.json');
      final rec = rawRec == null
          ? const <String, Object?>{}
          : Map<String, Object?>.from(rawRec);
      if (rec.isEmpty) return '';
      final ws = (rec['workspaceId'] ?? '').toString().trim();
      if (ws.isEmpty || ws == 'default') return '';
      // المساحة ما زالت قائمة؟
      final alive = await _getJson('${_root(backendUrl, ws)}/subscription') ??
          await _getJson('${_root(backendUrl, ws)}.json?shallow=true');
      if (alive == null) return '';
      return ws;
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L6081', e, stackTrace: st);
      return '';
    }
  }

  /// تهيئة مساحة الجهاز للعمل «كأنها أول مرة»: تُفرغ العمليات
  /// والدعوات والطلبات والدردشة واللقطات والنسخ، وتُبقي رخصة
  /// الاشتراك وسجل جهازنا فقط — فلا يبدأ الجهاز على بيانات قديمة.
  /// يُستدعى فقط عند بداية جديدة (لا بيانات أعمال محلية).
  static Future<void> resetWorkspaceContents(
    String backendUrl,
    String workspaceId, {
    String keepDeviceId = '',
  }) async {
    final root = _root(backendUrl, workspaceId);
    for (final node in const [
      'operations',
      'invites',
      'joinRequests',
      'joinSnapshot',
      'chat',
      'backup',
      'notifications',
      'evictions',
    ]) {
      try {
        await _delete('$root/$node.json');
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('cloud_join.L6108', e, stackTrace: st);
      }
    }
    // السجل: نبقي صف جهازنا ونحذف بقية الأجهزة (أعضاء قدامى).
    try {
      final rawRoster = await _getJson('$root/roster.json?shallow=true');
      final roster = rawRoster == null
          ? const <String, Object?>{}
          : Map<String, Object?>.from(rawRoster);
      if (roster.isNotEmpty) {
        for (final k in roster.keys) {
          final id = k;
          if (id.isEmpty || id == keepDeviceId) continue;
          try {
            await _delete(
                '$root/roster/${Uri.encodeComponent(id)}.json');
          } catch (e, st) {
            DiagnosticLogger.instance.recordError('cloud_join.L6123', e, stackTrace: st);
          }
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L6126', e, stackTrace: st);
    }
  }

  /// هل هذا الجهاز بلا بيانات أعمال؟ (تثبيت جديد أو بعد تهيئة) — تُتخذ
  /// على ضوئه قرار تنظيف مساحته السحابية عند استرجاعها.
  static Future<bool> _hasNoBusinessData(Repo repo) async {
    try {
      final db = await repo.database;
      for (final t in const ['transactions', 'accounts']) {
        final c = await db.rawQuery('SELECT COUNT(*) c FROM $t');
        final n = (c.first['c'] as int?) ?? 0;
        if (n > 0) return false;
      }
      return true;
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L6140', e, stackTrace: st);
      return false;
    }
  }

  /// (2026-09-22) مواءمة ربط المساحة مع السحابة: إن كان سجلنا في مساحة
  /// أخرى غير المحلية نثبّت المحلي عليها — فتعود العمليات تُكتب وتُقرأ
  /// من المسار الذي تقرأه بقية الأجهزة. تعيد المعرف المُثبَّت (أو فارغاً).
  static Future<String> reconcileWorkspaceBinding(
    Repo repo, {
    required String backendUrl,
  }) async {
    try {
      final devId = await ensureDeviceId(repo);
      final current = (await repo.settings())['sync.workspaceId'] ?? '';
      final mode = await repo.workspaceMode();

      // ══ العضو المنضم مقيد حصرياً بمساحة المنشأة المعتمدة ولا يتنقل إطلاقاً ══
      if (mode == 'member' && current.trim().isNotEmpty && current.trim() != 'default') {
        return current.trim();
      }

      // ══ (تحسين الأداء الحاسم 2026-09-29 + حماية تعدد المنشآت 2026-10-12) ══
      // إذا كان الجهاز مقترناً بمساحة محددة بالفعل (خصوصاً المدير المالك أو العضو المسجل):
      // نتحقق مباشرة من سجل تلك المساحة أو ملكيتها حتى لا يطغى فهرس device_index المشترك
      // بين عدة منشآت لنفس المالك على المنشأة المختارة حالياً ويفقدها اشتراكها المدفوع!
      if (current.trim().isNotEmpty) {
        final curWs = current.trim();
        final st = await repo.settings();
        final acctEmail =
            (st['account.email'] ?? st['email'] ?? '').toString().trim();
        // إذا كان المستخدم مالكاً مسجلاً ببريد إلكتروني ولديه منشأة محددة صراحة،
        // لا نسمح لـ device_index بتغيير معرف المنشأة النشطة قسراً إلى منشأة أخرى.
        if (mode == 'host' && acctEmail.isNotEmpty && curWs != 'default') {
          return curWs;
        }
        try {
          final curRoster = await _getJson(
              '${_root(backendUrl, curWs)}/roster/${Uri.encodeComponent(devId)}.json');
          if (curRoster != null &&
              ('${curRoster['id'] ?? ''}' == devId || curRoster.isNotEmpty) &&
              '${curRoster['revoked_at'] ?? ''}'.trim().isEmpty &&
              '${curRoster['expelled_at'] ?? ''}'.trim().isEmpty) {
            return curWs;
          }
          if (await repo.isWorkspaceOwner()) {
            final creator = await _getJson(
                '${_root(backendUrl, curWs)}/creator.json');
            if (creator != null &&
                '${creator['creator_device_id'] ?? ''}' == devId) {
              return curWs;
            }
            final sub = await _getJson(
                '${_root(backendUrl, curWs)}/subscription.json');
            if (sub != null && sub.isNotEmpty) {
              return curWs;
            }
          }
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('cloud_join.L6198', e, stackTrace: st);
        }
      }

      // إذا لم يكن في مساحته الحالية، ابحث في فهرس الأجهزة device_index أولاً O(1)
      final fromIndex = await workspaceOfDeviceIndex(repo, backendUrl);
      if (fromIndex.isNotEmpty) {
        if (current.trim() != fromIndex) {
          await repo.bindWorkspaceId(fromIndex);
        }
        return fromIndex;
      }

      final scan = await scanWorkspaceOfDevice(backendUrl, devId, maxScan: 10)
          .timeout(const Duration(seconds: 4),
              onTimeout: () => (workspaceId: '', scanned: false));
      // تعذّر الوصول للسحابة: لا نُغيّر الربط ولا ننظّف شيئاً —
      // المسح الفاشل ليس «بلا عضوية».
      if (!scan.scanned) return '';
      var cloud = scan.workspaceId;
      var freshStart = false;
      if (cloud.isEmpty) {
        cloud = await workspaceOfDeviceIndex(repo, backendUrl);
        if (cloud.isEmpty) return '';
        freshStart = await _hasNoBusinessData(repo) &&
            await _workspaceHasOnlyOurDevice(backendUrl, cloud, devId);
      }
      if (freshStart) {
        await resetWorkspaceContents(backendUrl, cloud, keepDeviceId: devId);
      }
      if (current.trim() == cloud) return cloud;
      await repo.bindWorkspaceId(cloud);
      return cloud;
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L6230', e, stackTrace: st);
      return '';
    }
  }

  /// ══ (2026-09-22 — قانون الطرد الكامل) ══
  /// طرد العضو = محوه من المجموعة **ومن السحابة** بلا أي أثر:
  ///   1) عضويته في السجل (/roster/{deviceId}).
  ///   2) أي طلب انضمام معلّق له (بمفتاحه أو بمطابقة deviceId).
  ///   3) عضوية المستخدم (/members/{uid}) المرتبطة بجهازه.
  ///   4) سجله في فهرس الأجهزة (device_index) حتى لا يُستعاد ببصمته.
  ///   5) عقدة محادثته الخاصة إن وُجدت.
  /// إعادة ربطه لاحقاً تُنشئ له نفس المعرّف (جهاز واحد لا جهازان) —
  /// لا ازدواج في السجل ولا في المقاعد.
  static Future<void> expelMemberCompletely(
    Repo repo, {
    required String backendUrl,
    required String deviceId,
    String workspaceId = 'default',
    String reason = 'expelled_by_manager',
    bool keepLeaveApprovalSignal = false,
    String? targetUid,
  }) async {
    final ourId = (repo.deviceId ?? '').trim();
    final isSelfLeave = ourId.isNotEmpty && deviceId.trim() == ourId;
    if (!isSelfLeave && !await repo.isWorkspaceOwner()) {
      throw const CloudJoinException(
          'إزالة أو طرد الأجهزة متاحة لمالك المنشأة فقط.');
    }
    final base = backendUrl.replaceAll(RegExp(r'/+$'), '');
    final root = _root(backendUrl, workspaceId);
    final enc = Uri.encodeComponent(deviceId);
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final nowIso = DateTime.fromMillisecondsSinceEpoch(nowMs).toIso8601String();
    final preserveLeaveSignal =
        keepLeaveApprovalSignal || reason.trim() == 'leave_approved';
    final directIndexKeys = <String>{
      deviceId.replaceAll(RegExp(r'[.#$\[\]/]'), '_'),
    };
    String resolvedUid = (targetUid ?? '').trim();
    if (resolvedUid.startsWith('email:')) resolvedUid = '';
    Map<String, dynamic>? existingEviction;
    for (final nodeUrl in <String>[
      '$root/evictions/$enc.json',
      '$root/roster/$enc.json',
      '$root/devices/$enc.json',
      requestPath(backendUrl, workspaceId, deviceId),
    ]) {
      try {
        final rec = await _getJson(nodeUrl);
        if (rec != null) {
          if (nodeUrl.endsWith('/evictions/$enc.json')) {
            existingEviction = rec;
          }
          final ru = '${rec['uid'] ?? ''}'.trim();
          if (resolvedUid.isEmpty && ru.isNotEmpty && !ru.startsWith('email:')) {
            resolvedUid = ru;
          }
          for (final k in const [
            'fingerprint',
            'hw_fingerprint',
            'device_fingerprint',
            'fp',
          ]) {
            final v = '${rec[k] ?? ''}'.trim();
            if (v.isNotEmpty) directIndexKeys.add(v);
          }
        }
      } catch (e) {
        DiagnosticLogger.instance.recordError(
          'cloud_join.expel.probe',
          e,
          statusCode: e is CloudJoinException ? e.statusCode : null,
        );
      }
    }
    // 0) بث شاهدة الطرد الصريحة في /evictions مع الحفاظ الدائم على uid ليتمكن العضو من قراءتها حتى بعد إزالته من /members
    final evictionPayload = mergeEvictionPayload(
      deviceId: deviceId,
      targetUid: resolvedUid,
      existingEviction: existingEviction,
      reason: reason,
      nowMs: nowMs,
      nowIso: nowIso,
    );
    try {
      await _putJson(
        '$root/evictions/$enc.json',
        evictionPayload,
        timeout: const Duration(seconds: 15),
      );
    } catch (e) {
      DiagnosticLogger.instance.recordError(
        'cloud_join.expel.write_eviction',
        e,
        statusCode: e is CloudJoinException ? e.statusCode : null,
      );
    }
    // 1) حذف عقدة السجل (roster) نهائياً (مع بقاء الشاهدة في /evictions لمنع إعادة الرفع)
    try {
      await _delete('$root/roster/$enc.json');
    } catch (e) {
      DiagnosticLogger.instance.recordError(
        'cloud_join.expel.delete_roster',
        e,
        statusCode: e is CloudJoinException ? e.statusCode : null,
      );
    }
    // 2) طلبات الانضمام: نحفظ طلب المغادرة المعتمد حتى يقرأه العضو ويؤكد استهلاكه (ACK).
    if (!preserveLeaveSignal) {
      try {
        await _delete(requestPath(backendUrl, workspaceId, deviceId));
      } catch (e) {
        DiagnosticLogger.instance.recordError(
          'cloud_join.expel.delete_request',
          e,
          statusCode: e is CloudJoinException ? e.statusCode : null,
        );
      }
      await _deleteMatching(root, 'joinRequests', deviceId);
    }
    // 3) عضوية المستخدم المرتبطة بهذا الجهاز.
    await _deleteMatching(root, 'members', deviceId);
    // 4) فهرس الأجهزة (بصمة العتاد) — حذف مباشر بالبصمة/المعرّف + مسح احتياطي للمشرفين.
    for (final idxKey in directIndexKeys) {
      if (idxKey.isEmpty) continue;
      try {
        await _delete('$base/workspaces/_registry/device_index/'
            '${Uri.encodeComponent(idxKey)}.json');
      } catch (e) {
        DiagnosticLogger.instance.recordError(
          'cloud_join.expel.delete_device_index',
          e,
          statusCode: e is CloudJoinException ? e.statusCode : null,
        );
      }
    }
    try {
      final devIdxUrl = '$base/workspaces/_registry/device_index.json';
      Map<String, dynamic>? idx;
      try {
        final q = Uri.encodeQueryComponent('"$deviceId"');
        idx = await _getJson(
            '$devIdxUrl?orderBy=%22device_id%22&equalTo=$q');
      } catch (e) {
        DiagnosticLogger.instance.recordError(
          'cloud_join.expel.query_device_index',
          e,
          statusCode: e is CloudJoinException ? e.statusCode : null,
        );
        idx = await _getJson(devIdxUrl);
      }
      if (idx != null) {
        for (final e in idx.entries) {
          final v = e.value;
          if (v is! Map) continue;
          if ('${v['device_id'] ?? ''}' == deviceId) {
            try {
              await _delete('$base/workspaces/_registry/device_index/'
                  '${Uri.encodeComponent(e.key)}.json');
            } catch (delErr) {
              DiagnosticLogger.instance.recordError(
                'cloud_join.expel.delete_device_index_entry',
                delErr,
                statusCode: delErr is CloudJoinException ? delErr.statusCode : null,
              );
            }
          }
        }
      }
    } catch (e) {
      DiagnosticLogger.instance.recordError(
        'cloud_join.expel.scan_device_index',
        e,
        statusCode: e is CloudJoinException ? e.statusCode : null,
      );
    }
    // 5) محادثته الخاصة.
    try {
      await _delete('$root/chat/$enc.json');
    } catch (e) {
      DiagnosticLogger.instance.recordError(
        'cloud_join.expel.delete_chat',
        e,
        statusCode: e is CloudJoinException ? e.statusCode : null,
      );
    }
    // 6) نبض وسجل الجهاز تحت devices.
    try {
      await _delete('$root/devices/$enc.json');
    } catch (e) {
      DiagnosticLogger.instance.recordError(
        'cloud_join.expel.delete_device',
        e,
        statusCode: e is CloudJoinException ? e.statusCode : null,
      );
    }
  }

  /// يحذف كل العقد المطابقة تحت `node` التي يشير حقل `deviceId` فيها
  /// (أو المعرّف نفسه) إلى `deviceId`.
  static Future<void> _deleteMatching(
    String root,
    String node,
    String deviceId,
  ) async {
    try {
      final map = await _getJson('$root/$node.json');
      if (map == null) return;
      for (final e in map.entries) {
        final v = e.value;
        String ref = '';
        if (v is Map) ref = '${v['deviceId'] ?? ''}';
        if (ref.isEmpty && Uri.decodeComponent(e.key) == deviceId) {
          ref = deviceId;
        }
        if (ref == deviceId && deviceId.isNotEmpty) {
          try {
            await _delete(
                '$root/$node/${Uri.encodeComponent(e.key)}.json');
          } catch (e, st) {
            DiagnosticLogger.instance.recordError('cloud_join.L6450', e, stackTrace: st);
          }
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L6453', e, stackTrace: st);
    }
  }

  /// ══ (2026-09-22 — مواءمة السجل مع الجدول المحلي) ══
  /// السجل السحابي هو الحقيقة؛ الجدول المحلي قد يحتوي أشباحاً (صفوف
  /// مقترنة بلا عضوية سحابية) فتظهر في قائمة الأجهزة وتُربك عدّ المقاعد.
  /// القاعدة: من له عضوية فعّالة في roster ⇒ مقترن نظيف؛ من لا عضوية له
  /// (وهو ليس المالك ولا جهازنا) ⇒ يُوسم مفصولاً ليظهر في «الأجهزة
  /// المطرودة» بدل أن يُحسب جهازاً مرتبطاً. لا تُلمس صفوف المالك أبداً،
  /// ولا يُنفَّذ شيء إن تعذّرت قراءة roster.
  static Future<int> reconcileRosterWithLocal(
    Repo repo, {
    required String backendUrl,
    String workspaceId = 'default',
  }) async {
    final root = _root(backendUrl, workspaceId);
    Map<String, dynamic>? roster;
    try {
      final fetched = await Future.wait<Map<String, dynamic>?>([
        _getJson('$root/roster.json'),
        _getJson('$root/devices.json').catchError((_) => null),
      ]);
      final rMap = fetched[0];
      final dMap = fetched[1];
      if ((rMap == null || rMap.isEmpty) && (dMap == null || dMap.isEmpty)) {
        return 0;
      }
      roster = <String, dynamic>{if (rMap != null) ...rMap};
      if (dMap != null) {
        for (final de in dMap.entries) {
          final dv = de.value;
          if (dv is! Map) continue;
          final devId =
              '${dv['device_id'] ?? dv['deviceId'] ?? dv['id'] ?? Uri.decodeComponent(de.key)}'
                  .trim();
          if (devId.isEmpty || roster.containsKey(devId) || roster.containsKey(de.key)) {
            continue;
          }
          final dCopy = Map<String, dynamic>.from(dv);
          if ('${dCopy['revoked_at'] ?? ''}'.isNotEmpty ||
              '${dCopy['expelled_at'] ?? ''}'.isNotEmpty ||
              _isUnpairedValue(dCopy['is_paired']) ||
              '${dCopy['status'] ?? ''}' == 'expelled') {
            continue;
          }
          final dCopyVer = extractDeviceAppVersion(dCopy);
          final dCopyPlat = extractDevicePlatform(dCopy);
          roster[devId] = <String, Object?>{
            'id': devId,
            'device_id': devId,
            'name': '${dCopy['name'] ?? dCopy['deviceName'] ?? dCopy['device_name'] ?? 'جهاز عضو'}',
            if (dCopyVer.isNotEmpty) 'app_version': dCopyVer,
            if (dCopyPlat.isNotEmpty) 'platform': dCopyPlat,
            'is_paired': 1,
            'is_owner': dCopy['is_owner'] ?? 0,
            'revoked_at': '',
            'expelled_at': '',
            if (dCopy['last_synced_time'] != null)
              'last_synced_time': dCopy['last_synced_time'],
            if (dCopy['last_sync_at'] != null)
              'last_sync_at': dCopy['last_sync_at'],
            if (dCopy['last_seen_at'] != null || dCopy['lastSeenAt'] != null)
              'last_seen_at': dCopy['last_seen_at'] ?? dCopy['lastSeenAt'],
            'created_at': dCopy['created_at'] ?? dCopy['linked_at'] ?? DateTime.now().toIso8601String(),
            'updated_at': dCopy['updated_at'] ?? dCopy['last_seen_at'] ?? DateTime.now().toIso8601String(),
          };
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L6521', e, stackTrace: st);
      return 0;
    }
    if (roster.isEmpty) return 0;
    bool active(Map d) =>
        '${d['revoked_at'] ?? ''}'.isEmpty &&
        '${d['expelled_at'] ?? ''}'.isEmpty;
    final db = await repo.database;
    final stLocal = await repo.settings();
    final ourId = stLocal['sync.deviceId'] ?? '';
    final ourEmail = (stLocal['account.email'] ??
            stLocal['email'] ??
            stLocal['account.lastOwnerEmail'] ??
            '')
        .trim()
        .toLowerCase();
    final ourUid =
        (stLocal['account.uid'] ?? stLocal['account.lastOwnerUid'] ?? '').trim();
    final wsRows = await db.query(
      'workspaces',
      columns: ['owner_email', 'owner_google_id'],
      where: 'id = ?',
      whereArgs: [workspaceId],
      limit: 1,
    );
    final wsOwnerEmail = wsRows.isNotEmpty
        ? '${wsRows.first['owner_email'] ?? ''}'.trim().toLowerCase()
        : '';
    final wsOwnerUid = wsRows.isNotEmpty
        ? '${wsRows.first['owner_google_id'] ?? ''}'.trim()
        : '';
    final wsMode = await repo.workspaceMode();
    final isAuthenticatedSameOwner = wsMode != 'member' &&
        ((ourEmail.isNotEmpty &&
                ourEmail.contains('@') &&
                (wsOwnerEmail.isEmpty || ourEmail == wsOwnerEmail)) ||
            (ourUid.isNotEmpty &&
                wsOwnerUid.isNotEmpty &&
                ourUid == wsOwnerUid));
    final isOwnerDevice = await repo.isWorkspaceOwner();
    final rows = await db.query('devices');
    final now = DateTime.now().toIso8601String();
    var fixed = 0;

    final coIdsSet = <String>{};
    // تحديث قائمة أجهزة المالك الشريكة المعتمدة أثناء المصالحة
    try {
      final trustedEmail =
          wsOwnerEmail.isNotEmpty ? wsOwnerEmail : ourEmail;
      final trustedUid = wsOwnerUid.isNotEmpty ? wsOwnerUid : ourUid;
      final coIds = <String>[];
      for (final e in roster.entries) {
        final rId = Uri.decodeComponent(e.key);
        if (rId.isEmpty || rId == ourId) continue;
        final d = e.value;
        if (d is! Map || !active(d)) continue;
        final claimsOwner = d['is_owner'] == 1 ||
            d['is_owner'] == true ||
            '${d['is_owner'] ?? 0}' == '1' ||
            '${d['role'] ?? ''}' == 'owner';
        if (!claimsOwner) continue;
        final remEmail =
            '${d['owner_email'] ?? d['email'] ?? ''}'.trim().toLowerCase();
        final remUid = '${d['owner_uid'] ?? d['uid'] ?? ''}'.trim();
        final match = (trustedUid.isNotEmpty &&
                !trustedUid.startsWith('email:') &&
                remUid.isNotEmpty &&
                remUid == trustedUid) ||
            (trustedEmail.isNotEmpty &&
                trustedEmail.contains('@') &&
                remEmail.isNotEmpty &&
                remEmail == trustedEmail);
        if (match) coIds.add(rId);
      }
      coIds.sort();
      coIdsSet.addAll(coIds);
      await db.insert(
        'sync_meta',
        {'key': 'coOwnerDeviceIds', 'value': coIds.join(',')},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L6602', e, stackTrace: st);
    }

    // ══ (تمكين تعدد أجهزة المالك + منع التخفيض التلقائي إلى وكيل) ══
    // يُحظر تخفيض أي جهاز أو تحويله تلقائياً إلى دور «وكيل» (agent)؛
    // وإذا كان الجهاز متطابقاً مع حساب المالك الموثق تتطهر أي آثار تخفيض قديمة، مع إبقاء أجهزة المالك الشريكة ظاهرة.
    if (isAuthenticatedSameOwner && ourId.isNotEmpty) {
      try {
        await db.delete('sync_meta', where: "key = 'demotedToAgentBy'");
        if (!isOwnerDevice) {
          await db.insert(
            'sync_meta',
            {'key': 'workspaceMode', 'value': 'host'},
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
          await db.insert(
            'sync_meta',
            {'key': 'ownerDeviceId', 'value': ourId},
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
          await db.update(
            'devices',
            {'is_owner': 1, 'is_paired': 1, 'revoked_at': '', 'expelled_at': '', 'updated_at': now},
            where: 'id = ?',
            whereArgs: [ourId],
          );
          for (final r in rows) {
            final rid = '${r['id'] ?? ''}'.trim();
            if (rid.isEmpty || rid == ourId || coIdsSet.contains(rid)) continue;
            if ((r['is_owner'] as int? ?? 0) == 1) {
              await db.update(
                'devices',
                {'is_owner': 0, 'updated_at': now},
                where: 'id = ?',
                whereArgs: [rid],
              );
            }
          }
          fixed++;
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('cloud_join.L6641', e, stackTrace: st);
      }
    }

    // ══ (2026-09-29 — قانون شاشة إدارة المجموعة: لا أشباح في السحابة) ══
    // إذا كان هذا جهاز المدير: أي عضو معتمد بالسحابة يظهر فوراً في إدارة المجموعة
    // وإذا لم يكن موجوداً محلياً يُدرج في جدول devices فوراً لمنع حذفه بالخطأ.
    await AppDatabase.ensureWorkspaceRow(db, workspaceId);
    final localIds = rows.map((r) => '${r['id']}').toSet();
    for (final e in roster.entries) {
      final rId = Uri.decodeComponent(e.key);
      if (rId == ourId || rId.isEmpty) continue;
      final cloudDev = e.value;
      if (cloudDev is! Map || !active(cloudDev)) continue;
      if (!localIds.contains(rId)) {
        try {
          final row = await _sanitizeDeviceRowForDb(
            db,
            Map<String, Object?>.from(cloudDev),
            fallbackWorkspaceId: workspaceId,
          );
          row['id'] = rId;
          row['workspace_id'] = workspaceId;
          row['name'] = '${row['name'] ?? cloudDev['name'] ?? 'جهاز عضو'}';
          row['created_at'] = '${cloudDev['created_at'] ?? now}';
          row['updated_at'] = '${cloudDev['updated_at'] ?? now}';
          row['is_paired'] = 1;
          row['is_owner'] = coIdsSet.contains(rId) ? 1 : 0;
          row['revoked_at'] = '';
          row['expelled_at'] = '';
          await db.insert('devices', row,
              conflictAlgorithm: ConflictAlgorithm.replace);
          localIds.add(rId);
          fixed++;
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('cloud_join.L6674', e, stackTrace: st);
        }
      }
    }

    Map<String, dynamic>? evictionsMap;
    try {
      evictionsMap = await _getJson('$root/evictions.json');
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L6681', e, stackTrace: st);
    }
    for (final r in rows) {
      final id = '${r['id']}';
      if (id.isEmpty) continue;
      final isOwner = (r['is_owner'] as int? ?? 0) == 1 || coIdsSet.contains(id);
      if (isOwner || id == ourId) continue; // لا نفصل المدير أو أجهزته الشريكة ولا أنفسنا
      final entry = roster[id];
      if (entry is Map && active(entry)) {
        final remoteSyncMs = [
          parseSyncMs(entry['last_synced_time']),
          parseSyncMs(entry['last_sync_at']),
        ].reduce((a, b) => a > b ? a : b);
        final localSyncMs = parseSyncMs(r['last_sync_at']);
        final patch = <String, Object?>{};
        if ((r['is_paired'] as int? ?? 0) != 1 ||
            '${r['revoked_at'] ?? ''}'.isNotEmpty ||
            '${r['expelled_at'] ?? ''}'.isNotEmpty) {
          patch['is_paired'] = 1;
          patch['revoked_at'] = '';
          patch['expelled_at'] = '';
          patch['updated_at'] = now;
        }
        if (remoteSyncMs > localSyncMs) {
          patch['last_sync_at'] =
              DateTime.fromMillisecondsSinceEpoch(remoteSyncMs)
                  .toIso8601String();
        }
        if (patch.isNotEmpty) {
          await db.update(
            'devices',
            patch,
            where: 'id = ?',
            whereArgs: [id],
          );
          fixed++;
        }
        continue;
      }
      final explicitRemoteRevoke = entry is Map && !active(entry);
      final hasEvictionWitness = evictionsMap != null &&
          evictionsMap[id] is Map &&
          evictionsMap[id] != null;
      // لا نخفي أو نطرد أي عضو محلياً لمجرد غيابه المؤقت عن استجابة شبكة واحدة؛
      // لا يُفصل الجهاز إلا بوسم صريح في /roster أو شاهدة فعلية في /evictions.
      if (!explicitRemoteRevoke && !hasEvictionWitness) {
        continue;
      }
      if ('${r['expelled_at'] ?? ''}'.isEmpty ||
          (r['is_paired'] as int? ?? 0) == 1) {
        final isExp = explicitRemoteRevoke
            ? ('${entry['expelled_at'] ?? ''}'.isNotEmpty ||
                '${entry['status'] ?? ''}' == 'expelled')
            : hasEvictionWitness;
        await db.update(
          'devices',
          {
            'is_paired': 0,
            'revoked_at': now,
            if (isExp) 'expelled_at': now,
            'updated_at': now,
          },
          where: 'id = ?',
          whereArgs: [id],
        );
        fixed++;
      }
    }
    return fixed;
  }

  /// ══ (2026-09-22 — قانون فك الارتباط الشامل) ══
  /// حذف كل الأعضاء رسمياً من المجموعة ومن السحابة (منطقة الخطر):
  /// كل عضو يُمحى من roster وmembers وdevice_index، وتُحذف الدعوات
  /// وطلبات الانضمام. جهاز المدير (صاحب الاستدعاء) لا يُمسّ.
  /// يعيد عدد الأعضاء الذين مُحوا.
  static Future<int> purgeAllMembers(
    Repo repo, {
    required String backendUrl,
    String workspaceId = 'default',
  }) async {
    final base = backendUrl.replaceAll(RegExp(r'/+$'), '');
    final root = _root(backendUrl, workspaceId);
    var ourId = '';
    try {
      ourId = (await repo.settings())['sync.deviceId'] ?? '';
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L6766', e, stackTrace: st);
    }
    final victims = <String>{};
    try {
      final roster = await _getJson('$root/roster.json');
      if (roster != null) {
        for (final e in roster.entries) {
          final id = Uri.decodeComponent(e.key);
          if (id.isNotEmpty && id != ourId) victims.add(id);
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L6776', e, stackTrace: st);
    }
    for (final id in victims) {
      await expelMemberCompletely(repo,
          backendUrl: backendUrl, deviceId: id, workspaceId: workspaceId);
    }
    // نظافة العقد المشتركة: الدعوات وطلبات الانضمام كلها.
    for (final node in const ['invites', 'joinRequests', 'evictions']) {
      try {
        await _delete('$root/$node.json');
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('cloud_join.L6785', e, stackTrace: st);
      }
    }
    // أي فهرس جهاز ما زال يشير لهذه المساحة (عدا بصمة المدير نفسه).
    try {
      final devIdxUrl = '$base/workspaces/_registry/device_index.json';
      Map<String, dynamic>? idx;
      try {
        final q = Uri.encodeQueryComponent('"$workspaceId"');
        idx = await _getJson(
            '$devIdxUrl?orderBy=%22workspaceId%22&equalTo=$q');
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('cloud_join.L6795', e, stackTrace: st);
        idx = await _getJson(devIdxUrl);
      }
      if (idx != null) {
        for (final e in idx.entries) {
          final v = e.value;
          if (v is! Map) continue;
          if ('${v['workspaceId'] ?? ''}' == workspaceId &&
              '${v['device_id'] ?? ''}' != ourId) {
            try {
              await _delete('$base/workspaces/_registry/device_index/'
                  '${Uri.encodeComponent(e.key)}.json');
            } catch (e, st) {
              DiagnosticLogger.instance.recordError('cloud_join.L6807', e, stackTrace: st);
            }
          }
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L6811', e, stackTrace: st);
    }
    return victims.length;
  }

  /// (المدير — دفعة 66) إزالة جهاز من المجموعة: حذف عضويته من السجل
  /// السحابي وأي طلب انضمام معلّق له — **بلا أي أثر على جهازه**.
  ///
  /// حلّت محلّ `purgePeerFromCloud` (دفعة 54) التي كانت تكتب «شاهدة
  /// طرد» في /evictions تجبر الجهاز المستهدف على مسح بياناته وإعادة
  /// ضبط نفسه تلقائياً. القرار: لا طرد قسري — إزالة الجهاز تعني توقف
  /// مزامنته مع المجموعة فحسب، وبياناته تبقى بين يديه (ما قبل 3.55).
  static Future<void> removePeerFromCloud(
    Repo repo, {
    required String backendUrl,
    required String deviceId,
    String workspaceId = 'default',
  }) async {
    final root = _root(backendUrl, workspaceId);
    // 1) إزالة عقدة الجهاز من السجل.
    try {
      await _delete('$root/roster/${Uri.encodeComponent(deviceId)}.json');
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L6832', e, stackTrace: st);
    }
    // 2) حذف أي طلب انضمام قديم له (نظافة).
    try {
      await _delete(requestPath(backendUrl, workspaceId, deviceId));
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L6836', e, stackTrace: st);
    }
  }

  /// (المدير — دفعة 55) حل المجموعة نهائياً وإلغاء كل الارتباطات:
  ///  1) كتابة شاهدة طرد لكل جهاز عضو (غير المالك) في /evictions —
  ///     تصلهم لحظياً عبر قنواتهم المخصصة فيبطلون جلساتهم ويعودون مستقلين.
  ///  2) مهلة سماح قصيرة ليلتقط الأعضاء المتصلون الشواهد عبر SSE.
  ///  3) حذف عقدة المجموعة بأكملها من السحابة.
  /// يعيد عدد الأجهزة التي بُثّت لها شواهد.
  static Future<int> dissolveGroup(
    Repo repo, {
    required String backendUrl,
    String workspaceId = 'default',
  }) async {
    if (!await repo.isWorkspaceOwner()) {
      throw const CloudJoinException('حل المجموعة متاح لجهاز المدير فقط.');
    }
    final root = _root(backendUrl, workspaceId);
    final db = await repo.database;
    final ourId = (await repo.settings())['sync.deviceId'] ?? '';

    // 1) اجمع كل معرفات الأجهزة: المحلية + السحابية (roster) — اتحاداً،
    //    حتى لا يفلت جهاز موجود سحابياً فقط.
    final ids = <String>{};
    // لا تُكتب شواهد لأجهزة المالك إطلاقاً (جهاز المدير نفسه).
    for (final r in await db.query('devices',
        columns: ['id'], where: 'COALESCE(is_owner, 0) <> 1')) {
      ids.add('${r['id']}');
    }
    try {
      final remote = await _getJson('$root/roster.json');
      if (remote != null) ids.addAll(remote.keys);
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L6868', e, stackTrace: st);
    }
    ids.remove(ourId);
    ids.removeWhere((e) => e.isEmpty);

    // 2) (دفعة 66) لا شواهد طرد عند الحلّ: تُحذف عضوية كل جهاز، وبيانات
    //    كل جهاز تبقى له — الحلّ يُفرغ المجموعة السحابية لا أجهزة
    //    أعضائها (سلوك ما قبل 3.55).
    var removed = 0;
    for (final id in ids) {
      try {
        await _delete('$root/roster/${Uri.encodeComponent(id)}.json');
        removed++;
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('cloud_join.L6880', e, stackTrace: st);
      }
    }

    // 3) تفكيك عقدة المجموعة السحابية بالكامل — كل الأقسام عدا
    //    الاشتراك المدفوع (كل قسم على حدة — أفضل جهد).
    for (final node in const [
      'roster',
      'operations',
      'invites',
      'joinRequests',
      'joinSnapshot',
      'members',
      'chat',
      'notifications',
    ]) {
      try {
        await _delete('$root/$node.json');
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('cloud_join.L6897', e, stackTrace: st);
      }
    }
    return removed;
  }

  /// تدمير مساحة سحابية مع الاحتفاظ بالاشتراك إن وُجد.
  static Future<void> destroyWorkspaceKeepSubscription(
      String base, String ws) async {
    if (ws.isEmpty || ws == '_registry' || ws.startsWith('_')) return;
    final root = _root(base, ws);
    for (final node in const [
      'roster',
      'operations',
      'invites',
      'joinRequests',
      'joinSnapshot',
      'members',
      'evictions',
      'chat',
      'notifications',
      'devices',
      'backup',
      'creator',
    ]) {
      try {
        await _delete('$root/$node.json');
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('cloud_join.L6923', e, stackTrace: st);
      }
    }
  }

  /// حذف المساحة الشخصية للعضو عند الانضمام أو التهيئة.
  static Future<void> deleteIndividualWorkspace(
    Repo repo, {
    required String backendUrl,
    String workspaceId = 'default',
  }) async {
    final root = _root(backendUrl, workspaceId);
    for (final node in const [
      'roster',
      'operations',
      'invites',
      'joinRequests',
      'joinSnapshot',
      'members',
      'evictions',
      'chat',
      'notifications',
      'devices',
      'backup',
      'creator',
    ]) {
      try {
        await _delete('$root/$node.json');
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('cloud_join.L6950', e, stackTrace: st);
      }
    }
  }

  /// حذف قيد الفهرس السحابي accounts_index للحساب الحالي.
  static Future<void> forgetIndex(
      Repo repo, {required String backendUrl}) async {
    try {
      final uid = FirebaseAuthRest.currentUid;
      if (uid.isEmpty) return;
      final base = backendUrl.replaceAll(RegExp(r'/+$'), '');
      for (final p in [
        '$base/workspaces/_registry/accounts_index/'
            '${Uri.encodeComponent(uid)}.json',
        '$base/accounts_index/${Uri.encodeComponent(uid)}.json',
      ]) {
        try {
          await _delete(p);
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('cloud_join.L6968', e, stackTrace: st);
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L6970', e, stackTrace: st);
    }
  }

  /// مسح الجهاز من السحابة تماماً (للتنظيف وإعادة الضبط).
  static Future<void> purgeDeviceEverywhere(
      Repo repo, {required String backendUrl}) async {
    final base = backendUrl.replaceAll(RegExp(r'/+$'), '');
    final ws = repo.requireWorkspaceId;
    final root = _root(backendUrl, ws);
    String mode = 'standalone';
    try {
      mode = await repo.workspaceMode();
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L6982', e, stackTrace: st);
    }
    if (mode == 'member') {
      final st = await repo.settings();
      final ourId = (st['sync.deviceId'] ?? '').toString();
      if (ourId.isNotEmpty) {
        for (final p in [
          '$root/roster/${Uri.encodeComponent(ourId)}.json',
          '$root/joinRequests/${Uri.encodeComponent(ourId)}.json',
        ]) {
          try {
            await _delete(p);
          } catch (e, st) {
            DiagnosticLogger.instance.recordError('cloud_join.L6993', e, stackTrace: st);
          }
        }
      }
      try {
        final uid = FirebaseAuthRest.currentUid;
        if (uid.isNotEmpty) {
          await _delete('$root/members/${Uri.encodeComponent(uid)}.json');
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('cloud_join.L7001', e, stackTrace: st);
      }
      if (ourId.isNotEmpty) {
        try {
          final ops = await _getJson('$root/operations.json');
          if (ops != null) {
            for (final e in ops.entries) {
              final v = e.value;
              final dev = v is Map ? '${v['device_id'] ?? ''}' : '';
              if (dev == ourId) {
                try {
                  await _delete(
                      '$root/operations/${Uri.encodeComponent(e.key)}.json');
                } catch (e, st) {
                  DiagnosticLogger.instance.recordError('cloud_join.L7013', e, stackTrace: st);
                }
              }
            }
          }
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('cloud_join.L7017', e, stackTrace: st);
        }
      }
    } else {
      for (final node in const [
        'roster',
        'operations',
        'invites',
        'joinRequests',
        'joinSnapshot',
        'members',
        'evictions',
        'chat',
        'notifications',
        'devices',
        'backup',
        'creator',
      ]) {
        try {
          await _delete('$root/$node.json');
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('cloud_join.L7036', e, stackTrace: st);
        }
      }
    }
    try {
      final uid = FirebaseAuthRest.currentUid;
      if (uid.isNotEmpty) {
        final rws =
            await AccountWorkspace.lookup(backendUrl: backendUrl, uid: uid);
        if (rws.isNotEmpty && rws != ws) {
          await destroyWorkspaceKeepSubscription(base, rws);
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L7048', e, stackTrace: st);
    }
    try {
      final fp = await DeviceRegistry.fingerprintKey(repo);
      if (fp.isNotEmpty) {
        final di =
            await _getJson('$base/device_index/${Uri.encodeComponent(fp)}.json');
        final iws = di == null ? '' : '${di['workspaceId'] ?? ''}';
        if (iws.isNotEmpty && iws != ws) {
          await destroyWorkspaceKeepSubscription(base, iws);
        }
        await _delete('$base/device_index/${Uri.encodeComponent(fp)}.json');
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L7060', e, stackTrace: st);
    }
    await forgetIndex(repo, backendUrl: backendUrl);
  }

  /// (المدير — دفعة 57) زوال اللقطة: يحذف الدعوات المنتهية من /invites،
  /// وإن لم تبق أي دعوة حيّة يحذف joinSnapshot.json نهائياً — لقطة
  /// الأعمال الكاملة لا تبقى معلقة بمسار قابل للتخمين بعد انتهاء
  /// نافذة الانضمام (15 دقيقة). يعيد true إن حُذفت اللقطة.
  /// (إصلاح 2026-09-18) كان يحذف اللقطة بمجرد انتهاء الدعوات حتى لو
  /// كان هناك طلبات انضمام معلقة (pending) أو موافق عليها للتو (approved
  /// خلال 10 دقائق) — فيفشل الترطيب عند العضو بـ «لا توجد نسخة بيانات».
  /// الآن يتحقق أيضاً من وجود طلبات معلقة/موافق عليها قبل الحذف.
  static Future<bool> purgeStaleInviteArtifacts({
    required String backendUrl,
    String workspaceId = 'default',
  }) async {
    final root = _root(backendUrl, workspaceId);
    Map<String, dynamic>? invites;
    try {
      invites = await _getJson('$root/invites.json');
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L7080', e, stackTrace: st);
      return false; // شبكة — لا نحذف اللقطة على عمى.
    }
    final now = DateTime.now();
    var liveInvite = false;
    if (invites != null) {
      for (final e in invites.entries) {
        final v = e.value;
        if (v is! Map) continue;
        final exp = DateTime.tryParse('${v['expiresAt'] ?? ''}');
        if (exp != null && now.isBefore(exp)) {
          liveInvite = true; // دعوة سارية — اللقطة ما تزال مطلوبة.
          continue;
        }
        // دعوة منتهية → تُحذف (وفهرساها).
        try {
          await _delete('$root/invites/${Uri.encodeComponent(e.key)}.json');
          await _purgeInviteIndex(backendUrl,
              pin: '${v['pin'] ?? ''}', token: e.key);
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('cloud_join.L7099', e, stackTrace: st);
        }
      }
    }
    if (liveInvite) return false;
    // (إصلاح) لا تحذف اللقطة إن كانت هناك طلبات انضمام معلقة أو موافق
    // عليها حديثاً — العضو قد يكون في مرحلة الترطيب الآن.
    try {
      final reqs = await _getJson('$root/joinRequests.json');
      if (reqs != null && reqs.isNotEmpty) {
        for (final v in reqs.values) {
          if (v is! Map) continue;
          final status = '${v['status'] ?? 'pending'}';
          if (status == 'pending') return false; // طلب معلق — اللقطة مطلوبة
          if (status == 'approved') {
            // موافق عليه خلال آخر 10 دقائق — قد يكون العضو ينزل اللقطة الآن
            final exp = DateTime.tryParse('${v['expiresAt'] ?? ''}');
            if (exp != null && now.isBefore(exp)) return false;
            final approvedAt = v['approvedAt'];
            if (approvedAt is Map && approvedAt['.sv'] == 'timestamp') {
              return false; // ختم خادم حديث — لا نحذف
            }
          }
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L7123', e, stackTrace: st);
      // تعذر قراءة الطلبات — لا نحذف احتياطاً
      return false;
    }
    // لا دعوات حية ولا طلبات معلقة: حذف joinSnapshot و joinSnapshot_gz إن وجدا.
    var removedAny = false;
    for (final node in const ['joinSnapshot.json', 'joinSnapshot_gz.json']) {
      try {
        final exists = await _existsShallow('$root/$node');
        if (exists) {
          await _delete('$root/$node');
          removedAny = true;
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('cloud_join.purge_$node', e, stackTrace: st);
      }
    }
    return removedAny;
  }

  /// (المدير — دفعة 57) ضغط سجل العمليات السحابي: يحذف كل عملية
  /// server_ts ≤ [throughTsMs] — تُستدعى فقط من SyncEngine بعد التحقق
  /// من أن الحد مغطى بلقطة موثّقة. تحذف على دفعات (استعلام مرشّح
  /// بالفهرس، وتراجع «جلب كامل» عند غياب .indexOn). تعيد عدد المحذوف.
  /// (دفعة 58 — متطلب 4) تطهير سحابي لرسائل الدردشة الأقدم من 24 ساعة:
  /// يحذف من /operations كل عملية entity=message تجاوز server_ts عمرها
  /// المقرر — حمولات المرفقات (base64) تختفي من السحابة نهائياً.
  /// يستدعيها المدير في دورة الصيانة. يعيد عدد العقد المحذوفة.
  static Future<int> _deleteOperationsByCutoff({
    required String root,
    required int cutoffMs,
    bool chatMessagesOnly = false,
    int pageSize = 500,
    int maxBatches = 20,
  }) async {
    var removed = 0;
    final token = await _ensureToken();
    for (final indexField in const ['server_ts', 'server_time']) {
      for (var batch = 0; batch < maxBatches; batch++) {
        Map<String, dynamic>? page;
        try {
          Future<http.Response> fetchWithToken(String? tok) {
            final uri = Uri.parse('$root/operations.json').replace(
              queryParameters: {
                'orderBy': jsonEncode(indexField),
                'endAt': '$cutoffMs',
                'limitToFirst': '$pageSize',
                if (tok != null && tok.isNotEmpty) 'auth': tok,
              },
            );
            return _client.get(uri).timeout(const Duration(seconds: 30));
          }

          var res = await fetchWithToken(token);
          if (_shouldRefreshTokenOnReject(res.statusCode, res.body)) {
            final fresh = await FirebaseAuthRest.forceRefreshToken();
            if (fresh != null && fresh.isNotEmpty) {
              res = await fetchWithToken(fresh);
            }
          }
          if (res.statusCode == 400 && res.body.contains('Index not defined')) {
            debugPrint(
                'CloudJoin._deleteOperationsByCutoff: missing .indexOn for $indexField (skipping full dump)');
            break;
          }
          if (res.statusCode < 200 || res.statusCode >= 300) break;
          final body = res.body.trim();
          if (body.isEmpty || body == 'null') break;
          final decoded = jsonDecode(body);
          page = decoded is Map ? Map<String, dynamic>.from(decoded) : null;
        } catch (e) {
          debugPrint('CloudJoin._deleteOperationsByCutoff fetch warning: $e');
          break;
        }
        if (page == null || page.isEmpty) break;
        final deletePatch = <String, dynamic>{};
        for (final e in page.entries) {
          final v = e.value;
          if (v is! Map) continue;
          if (chatMessagesOnly && '${v['entity_type'] ?? ''}' != 'message') {
            continue;
          }
          final ts = _extractOpServerMs(v);
          if (ts <= 0 || ts > cutoffMs) continue;
          deletePatch[e.key] = null;
        }
        if (deletePatch.isEmpty) break;
        final ok = await _patchJsonChecked(
          '$root/operations.json',
          deletePatch,
        );
        if (!ok) break;
        removed += deletePatch.length;
        if (page.length < pageSize) break;
      }
    }
    return removed;
  }

  static Future<int> purgeOldChatOperations({
    required String backendUrl,
    String workspaceId = 'default',
    Duration ttl = const Duration(hours: 24),
  }) async {
    final root = _root(backendUrl, workspaceId);
    final cutoffMs = DateTime.now().subtract(ttl).millisecondsSinceEpoch;
    return _deleteOperationsByCutoff(
      root: root,
      cutoffMs: cutoffMs,
      chatMessagesOnly: true,
    );
  }

  static Future<int> compactOperations({
    required String backendUrl,
    String workspaceId = 'default',
    required int throughTsMs,
  }) async {
    if (throughTsMs <= 0) return 0;
    final root = _root(backendUrl, workspaceId);
    return _deleteOperationsByCutoff(
      root: root,
      cutoffMs: throughTsMs,
      chatMessagesOnly: false,
    );
  }

  /// تقليم شواهد حذف الأصناف `/deleted_items` المنتهية (TTL الافتراضي 45 يوماً)
  /// عبر استعلام مفهرس بـ `limitToFirst=500` وحذف دفعي بـ PATCH.
  static Future<int> pruneExpiredDeletedItems({
    required String backendUrl,
    String workspaceId = 'default',
    Duration ttl = const Duration(days: 45),
    int pageSize = 500,
  }) async {
    final root = _root(backendUrl, workspaceId);
    final cutoffMs = DateTime.now().subtract(ttl).millisecondsSinceEpoch;
    var removed = 0;
    final token = await _ensureToken();
    try {
      Future<http.Response> fetchWithToken(String? tok) {
        final uri = Uri.parse('$root/deleted_items.json').replace(
          queryParameters: {
            'orderBy': jsonEncode('server_time'),
            'endAt': '$cutoffMs',
            'limitToFirst': '$pageSize',
            if (tok != null && tok.isNotEmpty) 'auth': tok,
          },
        );
        return _client.get(uri).timeout(const Duration(seconds: 20));
      }

      var res = await fetchWithToken(token);
      if (_shouldRefreshTokenOnReject(res.statusCode, res.body)) {
        final fresh = await FirebaseAuthRest.forceRefreshToken();
        if (fresh != null && fresh.isNotEmpty) {
          res = await fetchWithToken(fresh);
        }
      }
      if (res.statusCode == 400 && res.body.contains('Index not defined')) {
        debugPrint(
            'CloudJoin.pruneExpiredDeletedItems: missing .indexOn for deleted_items/server_time');
        return 0;
      }
      if (res.statusCode < 200 || res.statusCode >= 300) return 0;
      final body = res.body.trim();
      if (body.isEmpty || body == 'null') return 0;
      final decoded = jsonDecode(body);
      if (decoded is! Map) return 0;
      final deletePatch = <String, dynamic>{};
      for (final e in decoded.entries) {
        final v = e.value;
        if (v is! Map) continue;
        final ts = _extractOpServerMs(v);
        if (ts <= 0 || ts > cutoffMs) continue;
        deletePatch['${e.key}'] = null;
      }
      if (deletePatch.isEmpty) return 0;
      final ok = await _patchJsonChecked('$root/deleted_items.json', deletePatch);
      if (ok) removed = deletePatch.length;
    } catch (e) {
      debugPrint('CloudJoin.pruneExpiredDeletedItems warning: $e');
    }
    return removed;
  }

  /// (أ-2) تقليم فهرس الدعوات المنتهية — ينظّف المسار الأساسي
  /// `workspaces/_invite_index/invites` والجذر التراثي `/invite_index`.
  /// عند تمرير `workspaceId` يُقصر الاستعلام على دعوات هذه المنشأة فقط (`orderBy="ws"`).
  static Future<int> pruneExpiredInviteIndex({
    required String backendUrl,
    String? workspaceId,
  }) async {
    final base = backendUrl.trim().replaceAll(RegExp(r'/+$'), '');
    final now = DateTime.now();
    final wsFilter = workspaceId?.trim() ?? '';
    var pruned = 0;

    Future<void> pruneMap(
      String listUrl, {
      bool refreshOnReject = true,
    }) async {
      Map<String, dynamic>? all;
      try {
        final token = await _ensureToken();
        final params = <String, String>{
          if (wsFilter.isNotEmpty) ...{
            'orderBy': jsonEncode('ws'),
            'equalTo': jsonEncode(wsFilter),
          } else ...{
            'orderBy': jsonEncode('expiresAt'),
            'endAt': jsonEncode(now.toUtc().toIso8601String()),
            'limitToFirst': '100',
          },
        };
        final baseUri = Uri.parse(listUrl).replace(queryParameters: params);
        var res = await http
            .get(_authedUrl(baseUri.toString(), token))
            .timeout(const Duration(seconds: 20));
        if (refreshOnReject &&
            _shouldRefreshTokenOnReject(res.statusCode, res.body)) {
          final fresh = await FirebaseAuthRest.forceRefreshToken();
          if (fresh != null && fresh.isNotEmpty) {
            res = await http
                .get(_authedUrl(baseUri.toString(), fresh))
                .timeout(const Duration(seconds: 20));
          }
        }
        if (res.statusCode == 400 && res.body.contains('Index not defined')) {
          debugPrint(
              'CloudJoin.pruneExpiredInviteIndex: missing index on $listUrl');
          return;
        }
        if (res.statusCode < 200 || res.statusCode >= 300) return;
        final body = res.body.trim();
        if (body.isEmpty || body == 'null') return;
        final decoded = jsonDecode(body);
        all = decoded is Map ? Map<String, dynamic>.from(decoded) : null;
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('cloud_join.L7356', e, stackTrace: st);
        return;
      }
      if (all == null || all.isEmpty) return;
      final deletePatch = <String, dynamic>{};
      for (final e in all.entries) {
        final v = e.value;
        if (v is! Map) continue;
        if (wsFilter.isNotEmpty && '${v['ws'] ?? ''}'.trim() != wsFilter) {
          continue;
        }
        final exp = DateTime.tryParse('${v['expiresAt'] ?? ''}');
        if (exp != null && now.isBefore(exp)) continue;
        deletePatch[e.key] = null;
      }
      if (deletePatch.isEmpty) return;
      final ok = await _patchJsonChecked(
        listUrl,
        deletePatch,
        refreshOnReject: refreshOnReject,
      );
      if (ok) pruned += deletePatch.length;
    }

    await pruneMap('$base/workspaces/_invite_index/invites.json');
    await pruneMap('$base/invite_index.json', refreshOnReject: false);
    return pruned;
  }

  /// تقليم طلبات الانضمام التي سُوّي أمرها وانقضت مهلتها (قبولاً أو رفضاً) بحذف دفعي PATCH.
  static Future<int> pruneStaleJoinRequests({
    required String backendUrl,
    String workspaceId = 'default',
  }) async {
    final root = _root(backendUrl, workspaceId);
    Map<String, dynamic>? all;
    try {
      all = await _getJson('$root/joinRequests.json?orderBy=%22requestedAt%22&limitToFirst=100');
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L7394', e, stackTrace: st);
      return 0;
    }
    if (all == null || all.isEmpty) return 0;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final deletePatch = <String, dynamic>{};
    for (final e in all.entries) {
      final v = e.value;
      if (v is! Map) continue;
      final status = '${v['status'] ?? 'pending'}';
      // طلب لا يزال قيد الانتظار؟ لا يُلمس — قرار المدير بانتظاره.
      if (status == 'pending') continue;
      var dueMs = (v['deleteAfterMs'] as num?)?.toInt() ?? 0;
      if (dueMs == 0) {
        final exp = DateTime.tryParse('${v['expiresAt'] ?? ''}');
        if (exp == null) continue; // لا مهلة معروفة — لا نخاطر بالحذف.
        dueMs = exp.millisecondsSinceEpoch;
      }
      if (nowMs < dueMs) continue;
      deletePatch[e.key] = null;
    }
    if (deletePatch.isEmpty) return 0;
    final ok = await _patchJsonChecked('$root/joinRequests.json', deletePatch);
    return ok ? deletePatch.length : 0;
  }

  /// (المدير — دفعة 56) «حذف نهائي من السجل»: محو كل أثر سحابي لجهاز
  /// مطرود — roster + شاهدة الطرد + طلب الانضمام. يُستدعى بعد أن يكون
  /// الجهاز قد استهلك شاهدته (أو لم يعد يهمنا وصولها): البطاقة تختفي
  /// من كل الأجهزة ولا يبقى ركام في /evictions.
  static Future<void> purgeDeviceRecordFromCloud({
    required String backendUrl,
    required String deviceId,
    String workspaceId = 'default',
  }) async {
    final root = _root(backendUrl, workspaceId);
    final enc = Uri.encodeComponent(deviceId);
    for (final url in [
      '$root/roster/$enc.json',
      '$root/devices/$enc.json',
      '$root/evictions/$enc.json',
      '$root/joinRequests/$enc.json',
    ]) {
      try {
        await _delete(url);
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('cloud_join.L7439', e, stackTrace: st);
      }
    }
  }

  /// (المدير) الرفض: تحديث الحالة rejected — الجهاز المنتظر يتلقاها
  /// ويعرضها للمستخدم دون أي مساس ببياناته.
  static Future<void> rejectJoinRequest(
    Repo repo, {
    required String backendUrl,
    required String deviceId,
    String workspaceId = 'default',
    String? reqKey,
  }) async {
    if (!await repo.isWorkspaceOwner()) {
      throw const CloudJoinException(
          'رفض طلبات الانضمام متاح لمالك المنشأة فقط.');
    }
    final target = await _resolveJoinRequestTarget(
      backendUrl: backendUrl,
      workspaceId: workspaceId,
      deviceId: deviceId,
      reqKey: reqKey,
    );
    await _putJson(requestPath(backendUrl, workspaceId, target.reqKey), {
      ...?target.req,
      'deviceId': deviceId,
      'status': 'rejected',
      'rejectedAt': DateTime.now().toIso8601String(),
    }, timeout: const Duration(seconds: 20));
  }

  /// الاكتشاف التلقائي لخروج العضو عند فتح شاشة الدخول بعد حذف البيانات أو
  /// تسجيل الخروج وهو متصل بالإنترنت، وحسم خروجه وتحديث الروستر في السحابة.
  ///
  /// حماية صارمة لعملية الترحيل من «المحاسب v2» إلى «المحاسب بلاس»:
  ///  - لا تُطبَّق إطلاقاً على المالك (`isOwner` أو `is_owner == 1`).
  ///  - لا تُطبَّق على أجهزة مسجّلة في v2 فقط (بدون وسم `app_product: almohaseb_plus`)
  ///    إلا إذا كان هناك طلب خروج/مغادرة أو شاهد طرد صريح بالفعل.
  static Future<bool> detectAndFinalizeClearedMemberLogout(
    Repo repo, {
    required String backendUrl,
  }) async {
    final url = backendUrl.trim();
    if (url.isEmpty) return false;
    try {
      final fp = await DeviceRegistry.fingerprintKey(repo);
      final rec = await DeviceRegistry.lookup(
        backendUrl: url,
        fingerprint: fp,
      );
      if (rec == null) return false;
      // حماية المالك: المالك لا يُحسب خروجه التلقائي كعضو مطلقاً.
      if (rec.isOwner) return false;

      final wsId = rec.workspaceId.trim();
      if (wsId.isEmpty || wsId == 'default') return false;

      final localDevId = await ensureDeviceId(repo);
      final targetDevId =
          rec.deviceId.trim().isNotEmpty ? rec.deviceId.trim() : localDevId;
      if (targetDevId.isEmpty) return false;

      await FirebaseAuthRest.ensureScopedAnonymous(repo, wsId);
      await FirebaseAuthRest.cloudIdToken();

      final root = _root(url, wsId);
      final base = url.replaceAll(RegExp(r'/+$'), '');
      final enc = Uri.encodeComponent(targetDevId);

      final checks = await Future.wait<Map<String, dynamic>?>([
        _getJson('$root/roster/$enc.json').catchError((_) => null),
        _getJson('$root/joinRequests/$enc.json').catchError((_) => null),
        _getJson('$root/evictions/$enc.json').catchError((_) => null),
        _getJson('$root/logout_requests.json?orderBy=%22deviceId%22&equalTo=${Uri.encodeQueryComponent('"$targetDevId"')}').catchError((_) => _getJson('$root/logout_requests.json').catchError((_) => null)),
      ]);

      final rosterEntry = checks[0];
      final joinReq = checks[1];
      final eviction = checks[2];
      final logoutReqs = checks[3];

      final remoteClaimsOwner = rosterEntry != null &&
          (rosterEntry['is_owner'] == 1 ||
              rosterEntry['is_owner'] == true ||
              '${rosterEntry['is_owner'] ?? 0}' == '1' ||
              '${rosterEntry['role'] ?? ''}' == 'owner');
      if (remoteClaimsOwner) return false;

      final matchingLogoutIds = <String>[];
      if (logoutReqs != null) {
        for (final e in logoutReqs.entries) {
          final v = e.value;
          if (v is! Map) continue;
          final d = '${v['deviceId'] ?? v['device_id'] ?? ''}'.trim();
          if (d.toLowerCase() == targetDevId.toLowerCase() ||
              d.toLowerCase() == localDevId.toLowerCase()) {
            matchingLogoutIds.add(e.key);
          }
        }
      }

      final hasLeaveReq =
          joinReq != null && '${joinReq['kind'] ?? ''}' == 'leave';
      final hasEviction = eviction != null;
      final hasExplicitLeaveSignal =
          matchingLogoutIds.isNotEmpty || hasLeaveReq || hasEviction;

      // يُمنع حذف عقد العضو في السحابة دون إشارة خروج أو طرد صريحة
      // لحماية الأعضاء الحاليين عند إعادة التثبيت أو فتح شاشة الترحيب عابراً.
      if (!hasExplicitLeaveSignal) {
        return false;
      }

      // حسم طلبات الخروج المعلقة وتنظيف عقد العضو في السحابة وتحديث الروستر.
      for (final reqId in matchingLogoutIds) {
        try {
          await _putJson(
            '$root/logout_requests/${Uri.encodeComponent(reqId)}/status.json',
            'approved',
          );
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('cloud_join.L7559', e, stackTrace: st);
        }
      }
      for (final delUrl in [
        '$root/roster/$enc.json',
        '$root/devices/$enc.json',
        '$root/evictions/$enc.json',
        '$root/joinRequests/$enc.json',
        '$base/workspaces/_registry/device_index/${Uri.encodeComponent(fp)}.json',
      ]) {
        try {
          await _delete(delUrl);
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('cloud_join.L7570', e, stackTrace: st);
        }
      }
      await _deleteMatching(root, 'members', targetDevId);
      if (localDevId.isNotEmpty && localDevId != targetDevId) {
        final encLocal = Uri.encodeComponent(localDevId);
        for (final delUrl in [
          '$root/roster/$encLocal.json',
          '$root/devices/$encLocal.json',
          '$root/evictions/$encLocal.json',
          '$root/joinRequests/$encLocal.json',
        ]) {
          try {
            await _delete(delUrl);
          } catch (e, st) {
            DiagnosticLogger.instance.recordError('cloud_join.L7583', e, stackTrace: st);
          }
        }
        await _deleteMatching(root, 'members', localDevId);
      }
      return true;
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_join.L7588', e, stackTrace: st);
      return false;
    }
  }
}
