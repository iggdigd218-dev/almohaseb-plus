// بروتوكول مزامنة دفتر أستاذ المخزون (المرحلة 3) — متوافق عكسياً 100%.
//
// المبادئ السيادية:
// 1. الافتراضي دائماً `legacy_compatible` (3 عمليات لكل حركة مخزون) لضمان
//    توافق كامل مع إصدارات `almohaseb-v2` القائمة دون تعديل قواعد Firebase.
// 2. لا يُفعّل وضع العملية الواحدة (`stockMove` فقط) إلا على مستوى المنشأة
//    عبر `workspaces/$ws/meta/ledger_protocol = v2_immutable` وبشرط أن تدعم
//    جميع الأجهزة النشطة غير المطرودة الإصدار >= 3.99.11.
// 3. عند تعديل بيانات الصنف (الاسم/السعر/الباركود/الصورة) بدون تغيير الكمية،
//    يُحذف حقل `quantity` من حمولة التحديث لمنع الكتابة الفوقية وتقليص الحجم.
library;

import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:sqflite/sqflite.dart';

import '../../core/app_version.dart';
import '../../core/diagnostic_logger.dart';
import 'firebase_auth_service.dart';
import 'operation.dart';

/// أوضاع بروتوكول مزامنة الدفتر على مستوى المنشأة.
const String kLedgerProtocolModeLegacy = 'legacy_compatible';
const String kLedgerProtocolModeV2Immutable = 'v2_immutable';

/// جيل المزامنة الحالي (Phase 2 — Core Refactor).
/// أي جهاز يحمل جيلاً أقدم من `sync_epoch` المسحوب من السحابة يُمنع من دفع
/// طابوره القديم حتى يأخذ نسخة أمان ويسحب لقطة نظيفة جديدة.
const int kCurrentSyncEpoch = 2;
const String kSyncEpochMetaPrefix = 'sync_epoch:';
const String kSyncEpochFenceMetaPrefix = 'sync_epoch_fence_required:';

/// أقل إصدار يدعم وضع العملية الواحدة (`stockMove` فقط) والهوية الحتمية للمخزن الرئيسي.
const String kLedgerProtocolMinSingleOpVersion = '3.99.11';

/// يتحقق هل يمتلك إصدار الجهاز دعماً كاملاً لبروتوكول المرحلة 3.
bool deviceVersionSupportsSingleStockMove(String? rawVersion) {
  final parsed = AppSemVer.tryParse(rawVersion);
  final minVer = AppSemVer.tryParse(kLedgerProtocolMinSingleOpVersion);
  if (parsed == null || minVer == null) return false;
  return parsed >= minVer;
}

/// يتحقق هل تدعم **كل** الأجهزة النشطة في المنشأة وضع العملية الواحدة.
/// - يُرجع `false` عند وجود أي جهاز نشط على إصدار أقدم أو غير معروف (مثل `almohaseb-v2`).
/// - يُرجع `true` فقط عند خلو جدول الأجهزة بالكامل (بيئة تأسيس/اختبار) بعد تفعيل علم المنشأة صراحةً،
///   بينما أي جهاز نشط بإصدار غير معروف أو أقدم من 3.99.11 يفرض العودة الفورية لـ `legacy_compatible`.
Future<bool> allActiveDevicesSupportSingleStockMove(
  DatabaseExecutor ex,
  String workspaceId,
) async {
  final ws = workspaceId.trim().isEmpty ? 'default' : workspaceId.trim();
  try {
    final rows = await ex.query(
      'devices',
      columns: const ['id', 'app_version', 'is_paired', 'revoked_at', 'expelled_at'],
      where:
          "workspace_id = ? AND COALESCE(is_paired, 1) = 1 "
          "AND COALESCE(TRIM(revoked_at), '') = '' "
          "AND COALESCE(TRIM(expelled_at), '') = ''",
      whereArgs: [ws],
    );
    if (rows.isEmpty) {
      // بيئة محلية/اختبار قبل تسجيل صف الجهاز — يسمح بقرار علم المنشأة فقط
      // إذا لم يوجد أي جهاز نشط مخالف.
      final anyRows = await ex.query(
        'devices',
        columns: const ['id', 'app_version', 'is_paired', 'revoked_at', 'expelled_at'],
        where:
            "COALESCE(is_paired, 1) = 1 "
            "AND COALESCE(TRIM(revoked_at), '') = '' "
            "AND COALESCE(TRIM(expelled_at), '') = ''",
      );
      if (anyRows.isEmpty) return true;
      for (final r in anyRows) {
        if (!deviceVersionSupportsSingleStockMove('${r['app_version'] ?? ''}')) {
          return false;
        }
      }
      return true;
    }
    for (final r in rows) {
      if (!deviceVersionSupportsSingleStockMove('${r['app_version'] ?? ''}')) {
        return false;
      }
    }
    return true;
  } catch (_) {
    return false;
  }
}

/// هل تمثّل هذه العملية حركة مخزون خفيفة بوضع العملية الواحدة؟
bool isSingleStockMoveOp(SyncOperation op) =>
    op.entityType == EntityKind.stockMove &&
    (op.payload['__single_op'] == 1 || op.payload['__single_op'] == true);

/// يبني حمولة تحديث جزئية للصنف: عند عدم تغيّر الكمية، يُحذف `quantity`
/// لمنع الكتابة الفوقية على أرصدة الأجهزة الأخرى وتقليص حجم الحمولة بالبايت.
Map<String, Object?> buildPartialItemMetadataPayload(
  Map<String, Object?> fullItemMap, {
  required bool qtyChanged,
  String thumbB64 = '',
  bool imageCleared = false,
  String creatorName = '',
}) {
  final payload = Map<String, Object?>.from(fullItemMap)
    ..['__qty_changed'] = qtyChanged ? 1 : 0;
  if (!qtyChanged) {
    payload.remove('quantity');
    payload['__partial_metadata'] = 1;
  }
  if (thumbB64.isNotEmpty) {
    payload['thumb_b64'] = thumbB64;
  } else if (imageCleared) {
    payload['thumb_b64'] = '';
    payload['image_cleared'] = 1;
  }
  if (creatorName.isNotEmpty) {
    payload['created_by_name'] = creatorName;
  }
  return payload;
}

/// تصفية حتمية دقيقة بالمؤشر المركب `(server_time, operation_key)`:
/// - تتجاهل أي عملية أقدم من [cursorMs].
/// - تتجاهل أي عملية في نفس المللي ثانية [cursorMs] بمفتاح `<= cursorKey`
///   عند توفّر [cursorKey] غير فارغ (مع احتفاظ الطبقة التالية بحاجز `operations.id`).
/// - تفرض دائماً تمرير العمليات الأحدث من [barrierMs] فقط عند وجود حاجز لقطة.
List<MapEntry<K, V>> filterEntriesByExactCursor<K, V>(
  Iterable<MapEntry<K, V>> entries, {
  required int cursorMs,
  String cursorKey = '',
  int barrierMs = 0,
  required int Function(Object? value) entryTimeMs,
}) {
  final trimmedKey = cursorKey.trim();
  final out = <MapEntry<K, V>>[];
  for (final e in entries) {
    final ms = entryTimeMs(e.value);
    if (barrierMs > 0 && ms > 0 && ms <= barrierMs) continue;
    if (cursorMs > 0) {
      if (ms < cursorMs) continue;
      if (ms == cursorMs &&
          trimmedKey.isNotEmpty &&
          '${e.key}'.compareTo(trimmedKey) <= 0) {
        continue;
      }
    }
    out.add(e);
  }
  return out;
}

/// قياس خفيف لحجم وعدد عمليات المزامنة وزمنها (للمراقبة والاختبارات القياسية).
class SyncProtocolBenchmark {
  final String label;
  final int opCount;
  final int payloadBytes;
  final int httpRequests;
  final int elapsedMs;

  const SyncProtocolBenchmark({
    required this.label,
    required this.opCount,
    required this.payloadBytes,
    required this.httpRequests,
    required this.elapsedMs,
  });

  static int serializedBytes(List<SyncOperation> ops) {
    var total = 0;
    for (final op in ops) {
      total += utf8.encode(op.toJson()).length;
    }
    return total;
  }

  Map<String, Object?> toMap() => {
        'label': label,
        'op_count': opCount,
        'payload_bytes': payloadBytes,
        'http_requests': httpRequests,
        'elapsed_ms': elapsedMs,
      };

  @override
  String toString() =>
      '$label: ops=$opCount, bytes=$payloadBytes, httpRequests=$httpRequests, elapsedMs=$elapsedMs';
}

/// يطبّع قيمة وضع بروتوكول الدفتر إلى إحدى القيمتين المعتمدتين أو يُرجع `null`.
String? normalizeLedgerProtocolMode(Object? raw) {
  final v = '$raw'.trim();
  if (v == kLedgerProtocolModeV2Immutable) return kLedgerProtocolModeV2Immutable;
  if (v == kLedgerProtocolModeLegacy) return kLedgerProtocolModeLegacy;
  return null;
}

/// يحلّل حمولة السحابة القادمة من `workspaces/<ws>/meta/ledger_protocol` سواء كانت
/// نصاً مباشراً (`"v2_immutable"`) أو كائناً (`{"mode": "v2_immutable", ...}`).
String? parseCloudLedgerProtocolPayload(Object? raw) {
  if (raw == null) return null;
  if (raw is String) return normalizeLedgerProtocolMode(raw);
  if (raw is Map) {
    return normalizeLedgerProtocolMode(
      raw['mode'] ?? raw['protocol'] ?? raw['value'],
    );
  }
  return null;
}

/// يقرأ وضع البروتوكول المحلي للمنشأة [workspaceId] بعزل صارم:
/// 1. يقرأ أولاً المفتاح المخصّص للمنشأة `ledger_protocol:<ws>` في `sync_meta` ثم `settings`.
///    إذا وُجدت أي قيمة مسجّلة لهذه المنشأة تُعتمد وحدها ولا يرتد أبداً للمفتاح العام.
/// 2. لا يرتد للمفتاح العام `ledger_protocol` إلا إذا لم يوجد أي مفتاح مخصّص للمنشأة.
Future<String> resolveWorkspaceLedgerProtocolMode(
  DatabaseExecutor ex,
  String workspaceId,
) async {
  final ws = workspaceId.trim().isEmpty ? 'default' : workspaceId.trim();
  final wsKey = 'ledger_protocol:$ws';

  Future<String?> readKey(String table, String key) async {
    try {
      final has = await ex.rawQuery(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ? LIMIT 1",
        [table],
      );
      if (has.isEmpty) return null;
      final rows = await ex.query(
        table,
        columns: const ['value'],
        where: 'key = ?',
        whereArgs: [key],
        limit: 1,
      );
      if (rows.isEmpty) return null;
      return normalizeLedgerProtocolMode(rows.first['value']);
    } catch (_) {
      return null;
    }
  }

  final scopedMeta = await readKey('sync_meta', wsKey);
  if (scopedMeta != null) return scopedMeta;

  final scopedSettings = await readKey('settings', wsKey);
  if (scopedSettings != null) return scopedSettings;

  final globalMeta = await readKey('sync_meta', 'ledger_protocol');
  if (globalMeta != null) return globalMeta;

  final globalSettings = await readKey('settings', 'ledger_protocol');
  if (globalSettings != null) return globalSettings;

  return kLedgerProtocolModeLegacy;
}

/// يحفظ وضع البروتوكول محلياً لمساحة [workspaceId] فقط دون لمس المفتاح العام
/// أو التأثير على أي منشأة أخرى.
Future<void> setLocalWorkspaceLedgerProtocol(
  DatabaseExecutor ex, {
  required String workspaceId,
  required String mode,
}) async {
  final normalized = normalizeLedgerProtocolMode(mode);
  if (normalized == null) {
    throw ArgumentError('Invalid ledger protocol mode: $mode');
  }
  final ws = workspaceId.trim().isEmpty ? 'default' : workspaceId.trim();
  await ex.insert(
    'sync_meta',
    {
      'key': 'ledger_protocol:$ws',
      'value': normalized,
    },
    conflictAlgorithm: ConflictAlgorithm.replace,
  );
}

Future<String?> _resolveLedgerProtocolCloudToken(
  Future<String?> Function()? idTokenProvider,
) async {
  if (idTokenProvider != null) {
    try {
      final tok = await idTokenProvider();
      if (tok != null && tok.trim().isNotEmpty) return tok.trim();
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('ledger_protocol_sync.L290', e, stackTrace: st);
    }
  }
  try {
    return await FirebaseAuthRest.cloudIdToken();
  } catch (_) {
    return null;
  }
}

String _ledgerProtocolMetaUrl(String backendUrl, String workspaceId) {
  final clean = backendUrl.trim().replaceAll(RegExp(r'/+$'), '');
  final ws = workspaceId.trim().isEmpty ? 'default' : workspaceId.trim();
  return '$clean/workspaces/${Uri.encodeComponent(ws)}/meta/ledger_protocol.json';
}

/// يسحب علم البروتوكول الخاص بالمنشأة من المسار السحابي
/// `workspaces/<ws>/meta/ledger_protocol` ويخزّنه محلياً في `ledger_protocol:<ws>`.
Future<String?> syncWorkspaceProtocolFromCloud({
  required DatabaseExecutor db,
  required String backendUrl,
  required String workspaceId,
  Future<String?> Function()? idTokenProvider,
  http.Client? client,
}) async {
  final cleanUrl = backendUrl.trim();
  final baseUri = Uri.tryParse(cleanUrl);
  if (cleanUrl.isEmpty ||
      baseUri == null ||
      !baseUri.hasScheme ||
      !baseUri.isScheme('https')) {
    return null;
  }
  final ws = workspaceId.trim().isEmpty ? 'default' : workspaceId.trim();
  final url = _ledgerProtocolMetaUrl(cleanUrl, ws);
  final uri = Uri.parse(url);
  final tok = await _resolveLedgerProtocolCloudToken(idTokenProvider);
  final targetUri = tok == null ? uri : uri.replace(query: 'auth=${Uri.encodeQueryComponent(tok)}');

  Future<http.Response> doGet(Uri u) {
    if (client != null) {
      return client.get(u).timeout(const Duration(seconds: 8));
    }
    return http.get(u).timeout(const Duration(seconds: 8));
  }

  try {
    var res = await doGet(targetUri);
    if ((res.statusCode == 401 || res.statusCode == 403) && tok != null) {
      final fresh = await FirebaseAuthRest.forceRefreshToken();
      if (fresh != null && fresh != tok) {
        res = await doGet(
          uri.replace(query: 'auth=${Uri.encodeQueryComponent(fresh)}'),
        );
      }
    }
    if (res.statusCode < 200 || res.statusCode >= 300) return null;
    final body = res.body.trim();
    if (body.isEmpty || body == 'null') return null;
    final decoded = jsonDecode(body);
    final compat = ProtocolCompatibilityGuard.inspectCloudProtocolPayload(decoded);
    if (!compat.compatible) {
      await setWorkspaceProtocolUpdateRequired(
        db,
        workspaceId: ws,
        requiredLabel: compat.requiredLabel,
      );
    } else {
      await clearWorkspaceProtocolUpdateRequired(db, workspaceId: ws);
    }
    final remoteEpoch = parseCloudSyncEpochPayload(decoded);
    if (remoteEpoch != null && remoteEpoch > 0) {
      final localEpoch = await getLocalWorkspaceSyncEpoch(db, ws);
      if (remoteEpoch > localEpoch) {
        await setWorkspaceSyncEpochFenceRequired(
          db,
          workspaceId: ws,
          requiredEpoch: remoteEpoch,
        );
      } else {
        await clearWorkspaceSyncEpochFenceRequired(db, workspaceId: ws);
      }
    }
    final mode = parseCloudLedgerProtocolPayload(decoded);
    if (mode == null) return null;
    await setLocalWorkspaceLedgerProtocol(db, workspaceId: ws, mode: mode);
    return mode;
  } catch (e, st) {
    DiagnosticLogger.instance.recordError(
      'ledger_protocol_sync.syncWorkspaceProtocolFromCloud',
      e,
      stackTrace: st,
    );
    return null;
  }
}

/// يرفع علم البروتوكول الخاص بالمنشأة إلى السحابة
/// `workspaces/<ws>/meta/ledger_protocol`.
Future<({bool pushed, String? error})> pushWorkspaceProtocolToCloud({
  required String backendUrl,
  required String workspaceId,
  required String mode,
  int? syncEpoch,
  String deviceId = '',
  Future<String?> Function()? idTokenProvider,
  http.Client? client,
}) async {
  final normalized = normalizeLedgerProtocolMode(mode);
  if (normalized == null) {
    return (pushed: false, error: 'invalid_protocol_mode');
  }
  final cleanUrl = backendUrl.trim();
  final baseUri = Uri.tryParse(cleanUrl);
  if (cleanUrl.isEmpty ||
      baseUri == null ||
      !baseUri.hasScheme ||
      !baseUri.isScheme('https')) {
    return (pushed: false, error: 'no_cloud_backend_url');
  }
  final ws = workspaceId.trim().isEmpty ? 'default' : workspaceId.trim();
  final uri = Uri.parse(_ledgerProtocolMetaUrl(cleanUrl, ws));
  final tok = await _resolveLedgerProtocolCloudToken(idTokenProvider);
  final targetUri = tok == null ? uri : uri.replace(query: 'auth=${Uri.encodeQueryComponent(tok)}');
  final payload = jsonEncode(<String, Object?>{
    'mode': normalized,
    'sync_epoch': syncEpoch ?? kCurrentSyncEpoch,
    'min_device_version': kLedgerProtocolMinSingleOpVersion,
    'min_supported_version': kAppVersion,
    'min_supported_build':
        ProtocolCompatibilityGuard.kCurrentSafeSyncFloorBuild,
    'updated_at': DateTime.now().toUtc().toIso8601String(),
    if (deviceId.trim().isNotEmpty) 'updated_by_device': deviceId.trim(),
  });
  const headers = {'Content-Type': 'application/json'};

  Future<http.Response> doPut(Uri u) {
    if (client != null) {
      return client
          .put(u, body: payload, headers: headers)
          .timeout(const Duration(seconds: 10));
    }
    return http
        .put(u, body: payload, headers: headers)
        .timeout(const Duration(seconds: 10));
  }

  try {
    var res = await doPut(targetUri);
    if ((res.statusCode == 401 || res.statusCode == 403) && tok != null) {
      final fresh = await FirebaseAuthRest.forceRefreshToken();
      if (fresh != null && fresh != tok) {
        res = await doPut(
          uri.replace(query: 'auth=${Uri.encodeQueryComponent(fresh)}'),
        );
      }
    }
    if (res.statusCode >= 200 && res.statusCode < 300) {
      return (pushed: true, error: null);
    }
    return (pushed: false, error: 'cloud-http-${res.statusCode}');
  } catch (e) {
    return (pushed: false, error: '$e');
  }
}


/// نتيجة فحص توافق إصدار التطبيق مع متطلبات البروتوكول السحابي للمنشأة.
class ProtocolCompatibilityStatus {
  const ProtocolCompatibilityStatus({
    required this.compatible,
    this.requiredVersion = '',
    this.requiredBuild = 0,
    this.reason = '',
  });

  final bool compatible;
  final String requiredVersion;
  final int requiredBuild;
  final String reason;

  bool get updateRequired => !compatible;

  String get requiredLabel {
    if (requiredVersion.isNotEmpty && requiredBuild > 0) {
      return '$requiredVersion+$requiredBuild';
    }
    if (requiredVersion.isNotEmpty) return requiredVersion;
    if (requiredBuild > 0) return '+$requiredBuild';
    return '';
  }
}

/// بوابة التوافق الصارمة لإصدار المزامنة السحابية:
/// تمنع أي نسخة أقدم من الكتابة أو التعديل الصامت إذا فرضت المنشأة حدّاً أدنى أعلى.
class ProtocolCompatibilityGuard {
  ProtocolCompatibilityGuard._();

  static const int kCurrentSafeSyncFloorBuild = 453;

  static ProtocolCompatibilityStatus checkRequirements({
    String? requiredVersion,
    int? requiredBuild,
    String? localVersion,
    int? localBuild,
  }) {
    final curBuild = localBuild ?? kAppBuild;
    final curVerStr = (localVersion ?? kAppVersion).trim();
    final curVer = AppSemVer.tryParse('$curVerStr+$curBuild') ??
        AppSemVer.tryParse(curVerStr);
    final reqVerStr = (requiredVersion ?? '').trim();
    final reqBuild = requiredBuild ?? 0;

    if (reqBuild > 0 && curBuild > 0 && curBuild < reqBuild) {
      return ProtocolCompatibilityStatus(
        compatible: false,
        requiredVersion: reqVerStr,
        requiredBuild: reqBuild,
        reason:
            'بناء التطبيق ($curBuild) أقدم من الحد الأدنى المطلوب للمنشأة ($reqBuild).',
      );
    }

    if (reqVerStr.isNotEmpty && curVer != null) {
      final minVer = AppSemVer.tryParse(reqVerStr);
      if (minVer != null && curVer < minVer) {
        return ProtocolCompatibilityStatus(
          compatible: false,
          requiredVersion: reqVerStr,
          requiredBuild: reqBuild,
          reason:
              'إصدار التطبيق ($curVer) أقدم من الحد الأدنى المطلوب ($reqVerStr).',
        );
      }
    }

    return const ProtocolCompatibilityStatus(compatible: true);
  }

  static ProtocolCompatibilityStatus inspectCloudProtocolPayload(
    Object? raw, {
    String? localVersion,
    int? localBuild,
  }) {
    if (raw is! Map) {
      return const ProtocolCompatibilityStatus(compatible: true);
    }
    final reqVerRaw =
        '${raw['min_supported_version'] ?? raw['min_device_version'] ?? ''}'.trim();
    final reqBuildRaw = raw['min_supported_build'] ?? raw['min_device_build'];
    var reqBuild = reqBuildRaw is num
        ? reqBuildRaw.toInt()
        : (int.tryParse('${reqBuildRaw ?? ''}'.trim()) ?? 0);
    if (reqBuild == 0 && reqVerRaw.contains('+')) {
      final plusIdx = reqVerRaw.indexOf('+');
      reqBuild = int.tryParse(reqVerRaw.substring(plusIdx + 1).trim()) ?? 0;
    }
    return checkRequirements(
      requiredVersion: reqVerRaw,
      requiredBuild: reqBuild,
      localVersion: localVersion,
      localBuild: localBuild,
    );
  }
}

Future<void> setWorkspaceProtocolUpdateRequired(
  DatabaseExecutor ex, {
  required String workspaceId,
  required String requiredLabel,
}) async {
  final ws = workspaceId.trim().isEmpty ? 'default' : workspaceId.trim();
  final val = requiredLabel.trim().isEmpty ? '1' : requiredLabel.trim();
  try {
    await ex.insert(
      'sync_meta',
      {'key': 'protocol_update_required:$ws', 'value': val},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  } catch (e, st) {
    DiagnosticLogger.instance.recordError(
      'ledger_protocol_sync.setWorkspaceProtocolUpdateRequired',
      e,
      stackTrace: st,
    );
  }
}

Future<void> clearWorkspaceProtocolUpdateRequired(
  DatabaseExecutor ex, {
  required String workspaceId,
}) async {
  final ws = workspaceId.trim().isEmpty ? 'default' : workspaceId.trim();
  try {
    await ex.delete(
      'sync_meta',
      where: 'key = ?',
      whereArgs: ['protocol_update_required:$ws'],
    );
  } catch (e, st) {
    DiagnosticLogger.instance.recordError(
      'ledger_protocol_sync.clearWorkspaceProtocolUpdateRequired',
      e,
      stackTrace: st,
    );
  }
}

Future<String?> getWorkspaceProtocolUpdateRequired(
  DatabaseExecutor ex,
  String workspaceId,
) async {
  final ws = workspaceId.trim().isEmpty ? 'default' : workspaceId.trim();
  try {
    final rows = await ex.query(
      'sync_meta',
      columns: const ['value'],
      where: 'key = ?',
      whereArgs: ['protocol_update_required:$ws'],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    final val = '${rows.first['value'] ?? ''}'.trim();
    return val.isEmpty ? null : val;
  } catch (e, st) {
    DiagnosticLogger.instance.recordError(
      'ledger_protocol_sync.getWorkspaceProtocolUpdateRequired',
      e,
      stackTrace: st,
    );
    return null;
  }
}

/// يستخرج قيمة `sync_epoch` الرقمية من حمولة `meta/ledger_protocol` السحابية.
int? parseCloudSyncEpochPayload(Object? raw) {
  if (raw is! Map) return null;
  final v = raw['sync_epoch'] ?? raw['syncEpoch'];
  if (v is num) return v.toInt();
  return int.tryParse('${v ?? ''}'.trim());
}

Future<int> getLocalWorkspaceSyncEpoch(
  DatabaseExecutor ex,
  String workspaceId,
) async {
  final ws = workspaceId.trim().isEmpty ? 'default' : workspaceId.trim();
  try {
    final rows = await ex.query(
      'sync_meta',
      columns: const ['value'],
      where: 'key = ?',
      whereArgs: ['$kSyncEpochMetaPrefix$ws'],
      limit: 1,
    );
    if (rows.isNotEmpty) {
      final parsed = int.tryParse('${rows.first['value'] ?? ''}'.trim());
      if (parsed != null && parsed > 0) return parsed;
    }
    final migRows = await ex.query(
      'sync_meta',
      columns: const ['value'],
      where: 'key = ?',
      whereArgs: const ['p2_baseline_migration_v1'],
      limit: 1,
    );
    if (migRows.isNotEmpty &&
        '${migRows.first['value'] ?? ''}'.trim() == '1') {
      return kCurrentSyncEpoch;
    }
  } catch (e, st) {
    DiagnosticLogger.instance.recordError(
      'ledger_protocol_sync.getLocalWorkspaceSyncEpoch',
      e,
      stackTrace: st,
    );
  }
  return 1;
}

Future<void> setLocalWorkspaceSyncEpoch(
  DatabaseExecutor ex, {
  required String workspaceId,
  required int epoch,
}) async {
  final ws = workspaceId.trim().isEmpty ? 'default' : workspaceId.trim();
  try {
    await ex.insert(
      'sync_meta',
      {'key': '$kSyncEpochMetaPrefix$ws', 'value': '$epoch'},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  } catch (e, st) {
    DiagnosticLogger.instance.recordError(
      'ledger_protocol_sync.setLocalWorkspaceSyncEpoch',
      e,
      stackTrace: st,
    );
  }
}

Future<void> setWorkspaceSyncEpochFenceRequired(
  DatabaseExecutor ex, {
  required String workspaceId,
  required int requiredEpoch,
}) async {
  final ws = workspaceId.trim().isEmpty ? 'default' : workspaceId.trim();
  try {
    await ex.insert(
      'sync_meta',
      {'key': '$kSyncEpochFenceMetaPrefix$ws', 'value': '$requiredEpoch'},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  } catch (e, st) {
    DiagnosticLogger.instance.recordError(
      'ledger_protocol_sync.setWorkspaceSyncEpochFenceRequired',
      e,
      stackTrace: st,
    );
  }
}

Future<void> clearWorkspaceSyncEpochFenceRequired(
  DatabaseExecutor ex, {
  required String workspaceId,
}) async {
  final ws = workspaceId.trim().isEmpty ? 'default' : workspaceId.trim();
  try {
    await ex.delete(
      'sync_meta',
      where: 'key = ?',
      whereArgs: ['$kSyncEpochFenceMetaPrefix$ws'],
    );
  } catch (e, st) {
    DiagnosticLogger.instance.recordError(
      'ledger_protocol_sync.clearWorkspaceSyncEpochFenceRequired',
      e,
      stackTrace: st,
    );
  }
}

Future<int?> getWorkspaceSyncEpochFenceRequired(
  DatabaseExecutor ex,
  String workspaceId,
) async {
  final ws = workspaceId.trim().isEmpty ? 'default' : workspaceId.trim();
  try {
    final rows = await ex.query(
      'sync_meta',
      columns: const ['value'],
      where: 'key = ?',
      whereArgs: ['$kSyncEpochFenceMetaPrefix$ws'],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    final parsed = int.tryParse('${rows.first['value'] ?? ''}'.trim());
    return (parsed != null && parsed > 0) ? parsed : null;
  } catch (e, st) {
    DiagnosticLogger.instance.recordError(
      'ledger_protocol_sync.getWorkspaceSyncEpochFenceRequired',
      e,
      stackTrace: st,
    );
    return null;
  }
}

/// حاجز `syncEpoch`: عند ارتفاع الجيل السحابي فوق الجيل المحلي، يُجمَّد رفع
/// الطابور القديم وتُطلق لقطة أمان محلية قبل السماح بسحب لقطة نظيفة جديدة.
Future<({bool fenced, int requiredEpoch, String? message})>
    handleRemoteSyncEpochFence(
  DatabaseExecutor ex, {
  required String workspaceId,
  required int remoteEpoch,
  Future<void> Function()? createLocalSafetySnapshot,
}) async {
  final localEpoch = await getLocalWorkspaceSyncEpoch(ex, workspaceId);
  if (remoteEpoch <= localEpoch) {
    await clearWorkspaceSyncEpochFenceRequired(ex, workspaceId: workspaceId);
    return (fenced: false, requiredEpoch: remoteEpoch, message: null);
  }
  await setWorkspaceSyncEpochFenceRequired(
    ex,
    workspaceId: workspaceId,
    requiredEpoch: remoteEpoch,
  );
  if (createLocalSafetySnapshot != null) {
    await createLocalSafetySnapshot();
  }
  return (
    fenced: true,
    requiredEpoch: remoteEpoch,
    message:
        'تم ترقية بنية المزامنة في المنشأة إلى الجيل ($remoteEpoch) بينما جهازك على الجيل ($localEpoch). تم إيقاف رفع العمليات القديمة لحماية الأرصدة؛ يُرجى حفظ نسخة أمان ثم سحب لقطة حديثة من السحابة.',
  );
}
