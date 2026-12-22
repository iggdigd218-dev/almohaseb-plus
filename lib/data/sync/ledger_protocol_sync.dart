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
import 'firebase_auth_service.dart';
import 'operation.dart';

/// أوضاع بروتوكول مزامنة الدفتر على مستوى المنشأة.
const String kLedgerProtocolModeLegacy = 'legacy_compatible';
const String kLedgerProtocolModeV2Immutable = 'v2_immutable';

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
    } catch (_) {}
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
    final mode = parseCloudLedgerProtocolPayload(decoded);
    if (mode == null) return null;
    await setLocalWorkspaceLedgerProtocol(db, workspaceId: ws, mode: mode);
    return mode;
  } catch (_) {
    return null;
  }
}

/// يرفع علم البروتوكول الخاص بالمنشأة إلى السحابة
/// `workspaces/<ws>/meta/ledger_protocol`.
Future<({bool pushed, String? error})> pushWorkspaceProtocolToCloud({
  required String backendUrl,
  required String workspaceId,
  required String mode,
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
    'min_device_version': kLedgerProtocolMinSingleOpVersion,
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
