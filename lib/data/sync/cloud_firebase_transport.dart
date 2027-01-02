// طبقة Firebase Realtime Database (REST) للمزامنة السحابية التزايدية (Production-hardened).
//
// التطويرات عن النسخة السابقة:
//  - سحب تزايدي (incremental pull) باستخدام sync_meta.lastCloudOpId بدل آخر 500 عملية فقط.
//  - إرسال auth=<idToken> مع كل طلب: حساب Google إن وُجد، وإلا هوية
//    الجهاز المجهولة (المرحلة 2) — فلا طلب بلا مصادقة بعد اليوم.
//  - تحقق HTTPS فقط (رفض http).
//  - validation لـ URL.
//  - استخدام startAfter لـ pagination عند تجاوز الدفعات.
//  - لا نعتمد على ترتيب السيرفر فقط؛ نحتفظ cursor محلي.
//  - استماع فوري SSE: قناة مفتوحة تُخطرنا لحظة وصول أي عملية جديدة
//    (المزامنة تصبح شبه فورية بدل انتظار السحب الدوري).
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:http/http.dart' as http;
import 'package:sqflite/sqflite.dart';

import '../../core/app_version.dart';
import '../../core/database.dart';
import '../../core/desktop_net.dart';
import '../../core/diagnostic_logger.dart';
import '../../core/item_conflict.dart';
import '../../core/media_paths.dart';
import '../../core/models.dart';
import '../../core/rbac.dart';
import '../repository.dart';
import '../services/sync_orchestration_service.dart';
import 'apply_remote.dart';
import 'cloud_join.dart';
import 'conflict_resolver.dart';
import 'ledger_protocol_sync.dart';
import 'device_id.dart';
import 'firebase_auth_service.dart';
import 'chat_hooks.dart';
import 'operation.dart';
import 'subscription_guard.dart';
import 'sync_diagnostics.dart';
import 'sync_engine.dart';
import 'sync_quarantine.dart';

class CloudFirebaseTransport implements SyncTransport {
  final Repo repo;
  final String backendUrl;
  final String workspaceId;
  final Future<Database> Function() _dbProvider;
  final Future<String?> Function() _idTokenProvider;
  static const int kPullPageSize = 500;

  /// يحدد ما إذا كان يجب إرفاق الصورة المصغرة `thumb_b64` تلقائياً من القرص
  /// عند رفع عملية صنف للسحابة:
  /// يُسمح فقط عند إضافة صنف جديد (`create`) أو عند وجود وسم صريح
  /// لتغيير الصورة (`image_changed == 1/true`) لمنع إعادة رفع مئات الكيلوبايتات
  /// مع كل تعديل كمية/سعر/حركة مخزنية.
  static bool shouldAttachThumbOnSync(
    SyncOperation op,
    Map<String, Object?> cloudPayload,
  ) {
    if (op.entityType != EntityKind.item || op.opType == OpKind.delete_) {
      return false;
    }
    if (cloudPayload['image_cleared'] == 1) return false;
    if ('${cloudPayload['thumb_b64'] ?? ''}'.trim().isNotEmpty) return false;
    final imgChanged =
        op.payload['image_changed'] == 1 || op.payload['image_changed'] == true;
    return op.opType == OpKind.create || imgChanged;
  }

  /// مهلة كاش فحص البروتوكول وترميم الكتالوج أثناء السحب المتكرر.
  static const Duration kPullMaintenanceCacheTtl = Duration(minutes: 5);

  http.Client? _httpClient;
  http.Client get _client => _httpClient ??= http.Client();
  DateTime _lastProtocolCheckAt = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastCatalogHealAt = DateTime.fromMillisecondsSinceEpoch(0);
  bool _lastProtocolBlocked = false;
  String? _lastUploadedOrgIconHash;

  void _resetHttpClient() {
    final c = _httpClient;
    _httpClient = null;
    try {
      c?.close();
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_firebase_transport.http_client_close', e, stackTrace: st);
    }
  }

  String _orgIconSig(String b64) =>
      '${b64.length}:${b64.hashCode}:${b64.length > 32 ? b64.substring(0, 16) + b64.substring(b64.length - 16) : b64}';

  CloudFirebaseTransport({
    required this.repo,
    required Future<Database> Function() dbProvider,
    required this.backendUrl,
    required this.workspaceId,
    Future<String?> Function()? idTokenProvider,
  })  : _dbProvider = dbProvider,
        _idTokenProvider = idTokenProvider ?? (() async => null);

  factory CloudFirebaseTransport.validated({
    required Repo repo,
    required Future<Database> Function() dbProvider,
    required String backendUrl,
    required String workspaceId,
    Future<String?> Function()? idTokenProvider,
  }) {
    final trimmed = backendUrl.trim();
    if (trimmed.isEmpty) throw ArgumentError('backendUrl فارغ');
    final u = Uri.tryParse(trimmed);
    if (u == null || !u.hasScheme || !u.isScheme('https')) {
      throw ArgumentError('رابط Firebase يجب أن يبدأ بـ https://');
    }
    if (!u.host.contains('firebaseio.com') &&
        !u.host.contains('firebasedatabase.app')) {
      // نقبل أيضًا روابط مخصصة ولكن مع تحذير ضمني — نسمح لمرونة التطوير.
    }
    return CloudFirebaseTransport(
      repo: repo,
      dbProvider: dbProvider,
      backendUrl: trimmed,
      workspaceId: workspaceId,
      idTokenProvider: idTokenProvider,
    );
  }

  Future<Database> get _db => _dbProvider();

  @override
  String get targetId => SyncTarget.cloud;

  String get _root =>
      '${backendUrl.replaceAll(RegExp(r'/+$'), '')}/workspaces/${Uri.encodeComponent(workspaceId)}';

  String _opPath(String opId) =>
      '$_root/operations/${Uri.encodeComponent(opId)}.json';
  /// مسار الاستماع SSE — بالصيغة القياسية المعتمدة للنطاق الإقليمي:
  ///   `$baseUrl/workspaces/$workspaceId/operations.json`
  /// baseUrl يصل مُطبَّعاً بلا شرطة نهائية (effectiveBackendUrl) —
  /// شرطة مكررة قبل /workspaces كانت تُنتج 404 (sse-http-404) على نطاق
  /// firebasedatabase.app الإقليمي، و_root يزيل أي بقايا احتياطاً.
  String get _opsPath => '$_root/operations.json';

  Map<String, String> get _authHeaders {
    return {'Content-Type': 'application/json'};
  }

  // (دفعة 57) تتبع انتهاء صلاحية JWT استباقياً: نفك حقل exp من التوكن
  // ونرفض إرفاق توكن منتهٍ (أو على وشك الانتهاء خلال 60 ثانية) بدل
  // إهدار طلب كامل ينتظر 401/403 ثم يُعاد. نتيجة الفك مُخبأة لكل توكن.
  String? _expCachedToken;
  int _expCachedMs = 0;

  static int jwtExpiryMs(String token) {
    try {
      final parts = token.split('.');
      if (parts.length != 3) return 0;
      var payload = parts[1].replaceAll('-', '+').replaceAll('_', '/');
      while (payload.length % 4 != 0) {
        payload += '=';
      }
      final m = jsonDecode(utf8.decode(base64Decode(payload)));
      if (m is! Map) return 0;
      final exp = (m['exp'] as num?)?.toInt() ?? 0;
      return exp * 1000;
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_transport.L124', e, stackTrace: st);
      return 0;
    }
  }

  Future<String?> _idToken() async {
    final tok = await _idTokenProvider();
    if (tok != null && tok.isNotEmpty) {
      if (!identical(tok, _expCachedToken) && tok != _expCachedToken) {
        _expCachedToken = tok;
        _expCachedMs = jwtExpiryMs(tok);
      }
      final expired = _expCachedMs > 0 &&
          DateTime.now().millisecondsSinceEpoch > _expCachedMs - 60000;
      if (!expired) return tok;
      // توكن Google منتهٍ/يوشك → نُكمل للهوية المجهولة أدناه.
    }
    // (المرحلة 2) لا حساب Google (أو توكنه منتهٍ) → توكن هوية الجهاز
    // المجهولة: يضمن أن كل طلب يحمل auth.uid، فتعمل قواعد الأمان.
    return FirebaseAuthRest.cloudIdToken();
  }

  /// رمز وقت الخادم في Firebase RTDB REST API (ServerValue.TIMESTAMP).
  static const Map<String, String> kServerValueTimestamp = {'.sv': 'timestamp'};

  /// يقرأ المؤشر الزمني المحلي الدائم `last_synced_cursor` (بالملي ثانية من `server_time`).
  /// يدعم التوافق الخلفي مع المفتاح القديم `lastCloudTs:$workspaceId` وصيغ ISO.
  Future<int> getLastSyncedCursor() async {
    final db = await _db;
    final rows = await db.query(
      'sync_meta',
      where: 'key IN (?, ?)',
      whereArgs: [
        'last_synced_cursor:$workspaceId',
        'lastCloudTs:$workspaceId',
      ],
    );
    int best = 0;
    for (final r in rows) {
      final raw = '${r['value'] ?? ''}'.trim();
      final parsed = int.tryParse(raw) ??
          (DateTime.tryParse(raw)?.millisecondsSinceEpoch ?? 0);
      if (parsed > best) best = parsed;
    }
    if (best > 0) return best;
    try {
      final stRows = await db.query(
        'settings',
        columns: ['value'],
        where: 'key = ?',
        whereArgs: ['last_synced_cursor'],
        limit: 1,
      );
      if (stRows.isNotEmpty) {
        final raw = '${stRows.first['value'] ?? ''}'.trim();
        final parsed = int.tryParse(raw) ??
            (DateTime.tryParse(raw)?.millisecondsSinceEpoch ?? 0);
        if (parsed > best) best = parsed;
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_firebase_transport.L183', e, stackTrace: st);
    }
    return best;
  }

  /// يقرأ مفتاح آخر عملية متزامنة ضمن المؤشر المركب `last_synced_cursor_key`.
  Future<String> getLastSyncedCursorKey() async {
    final db = await _db;
    try {
      final rows = await db.query(
        'sync_meta',
        columns: ['value'],
        where: 'key = ?',
        whereArgs: ['last_synced_cursor_key:$workspaceId'],
        limit: 1,
      );
      if (rows.isNotEmpty) {
        return '${rows.first['value'] ?? ''}'.trim();
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_firebase_transport.L201', e, stackTrace: st);
    }
    return '';
  }

  /// يقرأ حاجز المزامنة الذري الصارم `atomic_sync_barrier:$workspaceId` (بالملي ثانية).
  /// يمنع أي جهاز مثبَّت بلقطة نظيفة من سحب أو إعادة تطبيق العمليات التاريخية الأقدم منه
  /// حتى عند استدعاء `resetCursor: true` أو `forceFullSync: true`.
  Future<int> getAtomicSyncBarrier() async {
    final db = await _db;
    final maxPlausibleMs = DateTime.now().millisecondsSinceEpoch + 86400000;
    var best = 0;
    try {
      final scopedRows = await db.query(
        'sync_meta',
        columns: ['value'],
        where: 'key = ?',
        whereArgs: ['atomic_sync_barrier:$workspaceId'],
        limit: 1,
      );
      final rows = scopedRows.isNotEmpty
          ? scopedRows
          : await db.query(
              'sync_meta',
              columns: ['value'],
              where: 'key = ?',
              whereArgs: ['atomic_sync_barrier'],
              limit: 1,
            );
      for (final r in rows) {
        final raw = '${r['value'] ?? ''}'.trim();
        final parsed = int.tryParse(raw) ??
            (DateTime.tryParse(raw)?.millisecondsSinceEpoch ?? 0);
        if (parsed > 0 && parsed <= maxPlausibleMs && parsed > best) {
          best = parsed;
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_firebase_transport.L227', e, stackTrace: st);
    }
    return best;
  }

  /// يحفظ المؤشر الزمني المركب المحلي الدائم `(last_synced_cursor, last_synced_cursor_key)` فوراً.
  Future<void> saveLastSyncedCursor(
    int cursorMs, {
    String? cursorKey,
    DatabaseExecutor? executor,
  }) async {
    final barrierMs = await getAtomicSyncBarrier();
    final effectiveCursorMs = math.max(cursorMs, barrierMs);
    if (effectiveCursorMs <= 0) return;
    final target = executor ?? await _db;
    await target.insert(
      'sync_meta',
      {
        'key': 'last_synced_cursor:$workspaceId',
        'value': '$effectiveCursorMs',
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await target.insert(
      'sync_meta',
      {
        'key': 'lastCloudTs:$workspaceId',
        'value': '$effectiveCursorMs',
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    if (cursorKey != null && cursorKey.trim().isNotEmpty) {
      await target.insert(
        'sync_meta',
        {
          'key': 'last_synced_cursor_key:$workspaceId',
          'value': cursorKey.trim(),
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }
    try {
      await target.insert(
        'settings',
        {
          'key': 'last_synced_cursor',
          'value': '$effectiveCursorMs',
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_firebase_transport.L276', e, stackTrace: st);
    }
  }

  /// يبني معاملات استعلام الاستئناف بالمؤشر المركب `(server_time, operation_key)`:
  /// يستخدم `startAt: '$lastSyncedCursor'` (شامل لنفس الملي ثانية `>=`) لمنع ضياع
  /// العمليات المتزامنة التي تشترك في نفس `server_time`، مع الاعتماد على
  /// التصفية المحلية وفحص `idempotentQ` عبر `operations.id` لمنع التكرار.
  static Map<String, String> buildCursorQueryParams({
    required int lastSyncedCursor,
    String indexField = 'server_ts',
    int limit = kPullPageSize,
    bool forRealtimeStream = false,
  }) {
    final startAtCursor = lastSyncedCursor > 0 ? lastSyncedCursor : 0;
    return <String, String>{
      'orderBy': jsonEncode(indexField),
      'startAt': '$startAtCursor',
      if (forRealtimeStream)
        'limitToLast': '5'
      else
        'limitToFirst': '$limit',
    };
  }

  @override
  Future<void> push(SyncOperation op) async {
    final db = await _db;
    final reqUpdate = await getWorkspaceProtocolUpdateRequired(db, workspaceId);
    if (reqUpdate != null) {
      throw StateError('PROTOCOL_UPDATE_REQUIRED:$reqUpdate');
    }
    final reqEpoch = await getWorkspaceSyncEpochFenceRequired(db, workspaceId);
    if (reqEpoch != null) {
      throw StateError(
        'SYNC_EPOCH_FENCE_REQUIRED:$reqEpoch:تم ترقية بنية المزامنة في المنشأة إلى الجيل ($reqEpoch). تم إيقاف رفع العمليات القديمة لحماية الأرصدة؛ يُرجى حفظ نسخة أمان ثم سحب لقطة حديثة من السحابة.',
      );
    }
    // 1. حصر عمليات الرفع على السجلات التي تحمل الوسم `is_synced == 0` في SQLite.
    try {
      final existingRows = await db.query(
        'operations',
        columns: ['is_synced', 'synced'],
        where: 'id = ?',
        whereArgs: [op.id],
        limit: 1,
      );
      if (existingRows.isNotEmpty) {
        final isSynced = (existingRows.first['is_synced'] as int?) ?? 0;
        final synced = (existingRows.first['synced'] as int?) ?? 0;
        if (isSynced == 1 || synced == 1) {
          return; // مرفوعة ومؤكدة مسبقاً — يُمنع إعادة إرسالها في أي دورة لاحقة.
        }
      }
      final barrierMs = await getAtomicSyncBarrier();
      if (barrierMs > 0 && op.serverTimeMs > 0 && op.serverTimeMs <= barrierMs) {
        try {
          await db.update(
            'operations',
            {'synced': 1, 'is_synced': 1},
            where: 'id = ?',
            whereArgs: [op.id],
          );
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('cloud_firebase_transport.L328', e, stackTrace: st);
        }
        return; // عملية تاريخية سابقة لحاجز اللقطة الذرية — يُحظر إعادة دفعها للسحابة.
      }
    } on DatabaseException catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_firebase_transport.L331', e, stackTrace: st);
    }

    final uri = Uri.parse(_opPath(op.id));
    // 2. التحقق من صلاحية مزامنة صور الأصناف والوسائط على السحابة (مغلقة افتراضياً false إلا بتفعيل الأدمن).
    // شعار المنشأة (`org.icon.b64`) مستثنى دائماً ويستمر في المزامنة والاستعادة حتى مع تعطيل صور الأصناف.
    final allowMediaSync = SubscriptionGuard.isLocalMediaSyncAllowed(
      await repo.getSetting('allow_cloud_media_sync'),
    );
    final rawCloudPayload = Map<String, Object?>.from(op.payload);
    final wsForPush = workspaceId.trim();
    if (wsForPush.isNotEmpty && wsForPush != 'default') {
      final pWs = '${rawCloudPayload['workspace_id'] ?? ''}'.trim();
      if (pWs.isEmpty || pWs == 'default') {
        rawCloudPayload['workspace_id'] = wsForPush;
      }
    }
    final legWhPush = await AppDatabase.legacyMainWarehouseIds(db, wsForPush);
    if (legWhPush.isNotEmpty) {
      final canonWh = AppDatabase.canonicalMainWarehouseIdForWorkspace(wsForPush);
      for (final k in const ['warehouse_id', 'from_warehouse_id', 'to_warehouse_id']) {
        final v = rawCloudPayload[k];
        final vi = v is num ? v.toInt() : int.tryParse('${v ?? ''}');
        if (vi != null && legWhPush.contains(vi)) rawCloudPayload[k] = canonWh;
      }
    }
    final legCbPush = await AppDatabase.legacyMainCashboxIds(db, wsForPush);
    if (legCbPush.isNotEmpty) {
      final canonCb = AppDatabase.canonicalMainCashboxIdForWorkspace(wsForPush);
      final v = rawCloudPayload['cashbox_id'];
      final vi = v is num ? v.toInt() : int.tryParse('${v ?? ''}');
      if (vi != null && legCbPush.contains(vi)) rawCloudPayload['cashbox_id'] = canonCb;
    }
    final cloudPayload = Map<String, Object?>.from(
      sanitizeOperationPayload(
        rawCloudPayload,
        entityType: op.entityType,
        entityId: op.entityId,
        preserveChatAttachment: allowMediaSync,
      ),
    );
    String? uploadedOrgIconSig;
    if (op.entityType == EntityKind.setting &&
        (op.entityId == 'org.icon.b64' || op.entityId == 'org_icon_b64')) {
      final rawLogo = '${op.payload['value'] ?? ''}'.trim();
      if (rawLogo.isNotEmpty) {
        final compactLogo = await MediaPaths.compactOrgLogoBase64String(rawLogo);
        if (compactLogo.isNotEmpty) {
          final sig = _orgIconSig(compactLogo);
          if (_lastUploadedOrgIconHash == sig) {
            await db.update(
              'operations',
              {'synced': 1, 'is_synced': 1},
              where: 'id = ?',
              whereArgs: [op.id],
            );
            return;
          }
          cloudPayload['value'] = compactLogo;
          uploadedOrgIconSig = sig;
        }
      }
    }
    if (!allowMediaSync) {
      final tb = cloudPayload['thumb_b64'];
      if (tb is String && tb.trim().isNotEmpty) {
        cloudPayload.remove('thumb_b64');
      }
    } else if (shouldAttachThumbOnSync(op, cloudPayload)) {
      final imgPath = '${op.payload['image'] ?? ''}'.trim();
      if (imgPath.isNotEmpty) {
        try {
          final b64 = await MediaPaths.encodeRawItemImageBase64(imgPath);
          if (b64.isNotEmpty) {
            cloudPayload['thumb_b64'] = b64;
          }
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('cloud_firebase_transport.L373', e, stackTrace: st);
        }
      }
    }
    final localSanitizedPayload = Map<String, Object?>.from(
      sanitizeOperationPayload(
        op.payload,
        entityType: op.entityType,
        entityId: op.entityId,
        preserveChatAttachment: false,
      ),
    );
    if (localSanitizedPayload.containsKey('thumb_b64')) {
      localSanitizedPayload.remove('thumb_b64');
      localSanitizedPayload['thumb_pruned'] = 1;
    }
    final rawMap = Map<String, Object?>.from(jsonDecode(op.toJson()) as Map)
      ..['payload'] = jsonEncode(cloudPayload)
      ..['server_time'] = kServerValueTimestamp
      ..['server_ts'] = kServerValueTimestamp
      ..['is_synced'] = 1
      ..['synced'] = 1;
    final body = jsonEncode(rawMap);
    final token = await _idToken();
    final auth =
        token == null ? null : 'auth=${Uri.encodeQueryComponent(token)}';
    final targetUri = auth == null ? uri : uri.replace(query: auth);
    final putTimeout = Duration(seconds: body.length > 200000 ? 45 : 15);
    var res = await _client
        .put(targetUri, body: body, headers: _authHeaders)
        .timeout(putTimeout);
    if ((res.statusCode == 401 || res.statusCode == 403) && token != null) {
      // (المرحلة 2) إعادة المحاولة **بلا مصادقة** أُلغيت نهائياً: القواعد
      // تشترط `auth != null`، والطلب العاري كان يخفي غياب الهوية فقط
      // (ثغرة أ-1). الآن: نجدّد توكن الجهاز ونعيد المحاولة مرة واحدة.
      final fresh = await FirebaseAuthRest.forceRefreshToken();
      if (fresh != null && fresh != token) {
        res = await _client
            .put(
              uri.replace(query: 'auth=${Uri.encodeComponent(fresh)}'),
              body: body,
              headers: _authHeaders,
            )
            .timeout(putTimeout);
      }
    }
    if (res.statusCode == 401 || res.statusCode == 403) {
      throw StateError('cloud-auth-failed: ${res.statusCode}');
    }
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw StateError('cloud-http-${res.statusCode}');
    }
    if (uploadedOrgIconSig != null) {
      _lastUploadedOrgIconHash = uploadedOrgIconSig;
    }

    // استخلاص وقت الخادم الفعلي المعاد من Firebase بعد حل ServerValue.TIMESTAMP
    String resolvedServerTime = '${DateTime.now().millisecondsSinceEpoch}';
    try {
      final respDecoded = jsonDecode(res.body);
      if (respDecoded is Map) {
        final st = respDecoded['server_time'] ?? respDecoded['server_ts'];
        if (st is int && st > 0) {
          resolvedServerTime = '$st';
        } else if (st is num && st > 0) {
          resolvedServerTime = '${st.toInt()}';
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_firebase_transport.L437', e, stackTrace: st);
    }

    // 3. بمجرد استلام رد التأكيد بالنجاح، يتم تحديث السجل محلياً إلى `is_synced = 1`
    // ومنع إعادة إرساله في أي دورة مزامنة لاحقة.
    try {
      await db.update(
        'operations',
        {
          'server_time': resolvedServerTime,
          'synced': 1,
          'is_synced': 1,
          'payload': jsonEncode(localSanitizedPayload),
        },
        where: 'id = ?',
        whereArgs: [op.id],
      );
    } on DatabaseException catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_transport.L469', e, stackTrace: st);
      await db.update(
        'operations',
        {
          'server_time': resolvedServerTime,
          'synced': 1,
          'payload': jsonEncode(localSanitizedPayload),
        },
        where: 'id = ?',
        whereArgs: [op.id],
      );
    }
    final resolvedSyncMs = int.tryParse(resolvedServerTime) ??
        DateTime.now().millisecondsSinceEpoch;
    final resolvedSyncIso =
        DateTime.fromMillisecondsSinceEpoch(resolvedSyncMs).toIso8601String();
    await db.update(
      'devices',
      {
        'last_sync_at': resolvedSyncIso,
        'last_seen_at': resolvedSyncIso,
        'app_version': appFullVersion,
      },
      where: 'id = ?',
      whereArgs: [op.deviceId],
    );

    // تسجيل شواهد القبور في السحابة عند حذف صنف لضمان عدم إحيائه على الأجهزة المنضمة
    if (op.entityType == EntityKind.item && op.opType == OpKind.delete_) {
      try {
        final tombUri = Uri.parse(
            '$_root/deleted_items/${Uri.encodeComponent(op.entityId)}.json');
        final targetTombUri =
            auth == null ? tombUri : tombUri.replace(query: auth);
        final tombBody = jsonEncode({
          'id': op.entityId,
          'is_deleted': 1,
          'deleted_at': op.deviceTime.isNotEmpty
              ? op.deviceTime
              : DateTime.now().toIso8601String(),
          'server_time': kServerValueTimestamp,
          'server_ts': kServerValueTimestamp,
        });
        await http
            .put(targetTombUri, body: tombBody, headers: _authHeaders)
            .timeout(const Duration(seconds: 5));
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('cloud_firebase_transport.L498', e, stackTrace: st);
      }
    }
  }

  /// دفع دفعي متعدد المسارات (multi-path PATCH) حتى 20 عملية في الطلب الواحد لتقليص ترويسات HTTP والكمون.
  /// يحافظ على التوافق الخلفي للحقول (`server_time`, `server_ts`, `is_synced`, `synced`, `payload`).
  /// عند أي خطأ غير متوقع على مستوى الدفعة، يتراجع تلقائياً إلى `push()` الفردية كي لا تعطل عملية واحدة بقية الدفعة.
  Future<List<({SyncOperation op, Object? error})>> pushBatch(
    List<SyncOperation> ops, {
    int maxChunkSize = 20,
  }) async {
    final results = <({SyncOperation op, Object? error})>[];
    if (ops.isEmpty) return results;
    if (ops.length == 1) {
      try {
        await push(ops.first);
        results.add((op: ops.first, error: null));
      } catch (e) {
        results.add((op: ops.first, error: e));
      }
      return results;
    }

    final db = await _db;
    final reqUpdate = await getWorkspaceProtocolUpdateRequired(db, workspaceId);
    if (reqUpdate != null) {
      final err = StateError('PROTOCOL_UPDATE_REQUIRED:$reqUpdate');
      for (final op in ops) {
        results.add((op: op, error: err));
      }
      return results;
    }
    final reqEpoch = await getWorkspaceSyncEpochFenceRequired(db, workspaceId);
    if (reqEpoch != null) {
      final err = StateError(
        'SYNC_EPOCH_FENCE_REQUIRED:$reqEpoch:تم ترقية بنية المزامنة في المنشأة إلى الجيل ($reqEpoch). تم إيقاف رفع العمليات القديمة لحماية الأرصدة؛ يُرجى حفظ نسخة أمان ثم سحب لقطة حديثة من السحابة.',
      );
      for (final op in ops) {
        results.add((op: op, error: err));
      }
      return results;
    }
    final barrierMs = await getAtomicSyncBarrier();
    final allowMediaSync = SubscriptionGuard.isLocalMediaSyncAllowed(
      await repo.getSetting('allow_cloud_media_sync'),
    );
    final token = await _idToken();
    final auth =
        token == null ? null : 'auth=${Uri.encodeQueryComponent(token)}';

    for (var start = 0; start < ops.length; start += maxChunkSize) {
      final chunk = ops.sublist(
        start,
        math.min(start + maxChunkSize, ops.length),
      );
      final existingById = <String, Map<String, Object?>>{};
      try {
        final chunkIds = [for (final op in chunk) op.id];
        if (chunkIds.isNotEmpty) {
          final ph = List.filled(chunkIds.length, '?').join(',');
          final existingRows = await db.query(
            'operations',
            columns: ['id', 'is_synced', 'synced'],
            where: 'id IN ($ph)',
            whereArgs: chunkIds,
          );
          for (final row in existingRows) {
            existingById['${row['id']}'] = row;
          }
        }
      } on DatabaseException catch (e, st) {
        DiagnosticLogger.instance.recordError('cloud_firebase_transport.batch_sync_check', e, stackTrace: st);
      }
      final prepared = <({
        SyncOperation op,
        Map<String, Object?> rawMap,
        Map<String, Object?> localSanitizedPayload,
        String? uploadedOrgIconSig,
      })>[];

      for (final op in chunk) {
        try {
          final existingRow = existingById[op.id];
          if (existingRow != null) {
            final isSynced = (existingRow['is_synced'] as int?) ?? 0;
            final synced = (existingRow['synced'] as int?) ?? 0;
            if (isSynced == 1 || synced == 1) {
              results.add((op: op, error: null));
              continue;
            }
          }
          if (barrierMs > 0 &&
              op.serverTimeMs > 0 &&
              op.serverTimeMs <= barrierMs) {
            try {
              await db.update(
                'operations',
                {'synced': 1, 'is_synced': 1},
                where: 'id = ?',
                whereArgs: [op.id],
              );
            } catch (e, st) {
              DiagnosticLogger.instance.recordError('cloud_firebase_transport.L568', e, stackTrace: st);
            }
            results.add((op: op, error: null));
            continue;
          }
        } on DatabaseException catch (e, st) {
          DiagnosticLogger.instance.recordError('cloud_firebase_transport.L572', e, stackTrace: st);
        }

        final rawCloudPayload = Map<String, Object?>.from(op.payload);
        final wsForBatch = workspaceId.trim();
        if (wsForBatch.isNotEmpty && wsForBatch != 'default') {
          final pWs = '${rawCloudPayload['workspace_id'] ?? ''}'.trim();
          if (pWs.isEmpty || pWs == 'default') {
            rawCloudPayload['workspace_id'] = wsForBatch;
          }
        }
        final legWhBatch = await AppDatabase.legacyMainWarehouseIds(db, wsForBatch);
        if (legWhBatch.isNotEmpty) {
          final canonWh = AppDatabase.canonicalMainWarehouseIdForWorkspace(wsForBatch);
          for (final k in const ['warehouse_id', 'from_warehouse_id', 'to_warehouse_id']) {
            final v = rawCloudPayload[k];
            final vi = v is num ? v.toInt() : int.tryParse('${v ?? ''}');
            if (vi != null && legWhBatch.contains(vi)) rawCloudPayload[k] = canonWh;
          }
        }
        final legCbBatch = await AppDatabase.legacyMainCashboxIds(db, wsForBatch);
        if (legCbBatch.isNotEmpty) {
          final canonCb = AppDatabase.canonicalMainCashboxIdForWorkspace(wsForBatch);
          final v = rawCloudPayload['cashbox_id'];
          final vi = v is num ? v.toInt() : int.tryParse('${v ?? ''}');
          if (vi != null && legCbBatch.contains(vi)) {
            rawCloudPayload['cashbox_id'] = canonCb;
          }
        }
        final cloudPayload = Map<String, Object?>.from(
          sanitizeOperationPayload(
            rawCloudPayload,
            entityType: op.entityType,
            entityId: op.entityId,
            preserveChatAttachment: allowMediaSync,
          ),
        );
        String? uploadedOrgIconSig;
        if (op.entityType == EntityKind.setting &&
            (op.entityId == 'org.icon.b64' || op.entityId == 'org_icon_b64')) {
          final rawLogo = '${op.payload['value'] ?? ''}'.trim();
          if (rawLogo.isNotEmpty) {
            final compactLogo =
                await MediaPaths.compactOrgLogoBase64String(rawLogo);
            if (compactLogo.isNotEmpty) {
              final sig = _orgIconSig(compactLogo);
              if (_lastUploadedOrgIconHash == sig) {
                try {
                  await db.update(
                    'operations',
                    {'synced': 1, 'is_synced': 1},
                    where: 'id = ?',
                    whereArgs: [op.id],
                  );
                } catch (e, st) {
                  DiagnosticLogger.instance.recordError('cloud_firebase_transport.org_icon_dedupe', e, stackTrace: st);
                }
                results.add((op: op, error: null));
                continue;
              }
              cloudPayload['value'] = compactLogo;
              uploadedOrgIconSig = sig;
            }
          }
        }
        if (!allowMediaSync) {
          final tb = cloudPayload['thumb_b64'];
          if (tb is String && tb.trim().isNotEmpty) {
            cloudPayload.remove('thumb_b64');
          }
        } else if (shouldAttachThumbOnSync(op, cloudPayload)) {
          final imgPath = '${op.payload['image'] ?? ''}'.trim();
          if (imgPath.isNotEmpty) {
            try {
              final b64 = await MediaPaths.encodeRawItemImageBase64(imgPath);
              if (b64.isNotEmpty) {
                cloudPayload['thumb_b64'] = b64;
              }
            } catch (e, st) {
              DiagnosticLogger.instance.recordError('cloud_firebase_transport.L609', e, stackTrace: st);
            }
          }
        }
        final localSanitizedPayload = Map<String, Object?>.from(
          sanitizeOperationPayload(
            op.payload,
            entityType: op.entityType,
            entityId: op.entityId,
            preserveChatAttachment: false,
          ),
        );
        if (localSanitizedPayload.containsKey('thumb_b64')) {
          localSanitizedPayload.remove('thumb_b64');
          localSanitizedPayload['thumb_pruned'] = 1;
        }
        final rawMap = Map<String, Object?>.from(jsonDecode(op.toJson()) as Map)
          ..['payload'] = jsonEncode(cloudPayload)
          ..['server_time'] = kServerValueTimestamp
          ..['server_ts'] = kServerValueTimestamp
          ..['is_synced'] = 1
          ..['synced'] = 1;
        prepared.add((
          op: op,
          rawMap: rawMap,
          localSanitizedPayload: localSanitizedPayload,
          uploadedOrgIconSig: uploadedOrgIconSig,
        ));
      }

      if (prepared.isEmpty) continue;
      final patchBodyMap = <String, Object?>{
        for (final p in prepared) p.op.id: p.rawMap,
      };
      final body = jsonEncode(patchBodyMap);
      final uri = Uri.parse('$_root/operations.json');
      final targetUri = auth == null ? uri : uri.replace(query: auth);
      final patchTimeout = Duration(seconds: body.length > 200000 ? 45 : 20);
      var batchOk = false;
      String? respBody;
      try {
        var res = await _client
            .patch(targetUri, body: body, headers: _authHeaders)
            .timeout(patchTimeout);
        if ((res.statusCode == 401 || res.statusCode == 403) && token != null) {
          final fresh = await FirebaseAuthRest.forceRefreshToken();
          if (fresh != null && fresh != token) {
            res = await _client
                .patch(
                  uri.replace(query: 'auth=${Uri.encodeComponent(fresh)}'),
                  body: body,
                  headers: _authHeaders,
                )
                .timeout(patchTimeout);
          }
        }
        if (res.statusCode >= 200 && res.statusCode < 300) {
          batchOk = true;
          respBody = res.body;
          for (final p in prepared) {
            if (p.uploadedOrgIconSig != null) {
              _lastUploadedOrgIconHash = p.uploadedOrgIconSig;
            }
          }
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('cloud_transport.L691', e, stackTrace: st);
        batchOk = false;
      }

      if (!batchOk) {
        // تراجع آمن: عملية معيبة واحدة لا يجوز أن توقف بقية العمليات المحاسبية السليمة.
        for (final p in prepared) {
          try {
            await push(p.op);
            results.add((op: p.op, error: null));
          } catch (e) {
            results.add((op: p.op, error: e));
          }
        }
        continue;
      }

      Map<String, dynamic>? decodedResp;
      try {
        final d = jsonDecode(respBody ?? '{}');
        if (d is Map) decodedResp = Map<String, dynamic>.from(d);
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('cloud_firebase_transport.L688', e, stackTrace: st);
      }

      final nowMsFallback = DateTime.now().millisecondsSinceEpoch;
      final tombPatch = <String, Object?>{};
      for (final p in prepared) {
        String resolvedServerTime = '$nowMsFallback';
        final child = decodedResp?[p.op.id];
        if (child is Map) {
          final st = child['server_time'] ?? child['server_ts'];
          if (st is int && st > 0) {
            resolvedServerTime = '$st';
          } else if (st is num && st > 0) {
            resolvedServerTime = '${st.toInt()}';
          }
        }
        try {
          await db.update(
            'operations',
            {
              'server_time': resolvedServerTime,
              'synced': 1,
              'is_synced': 1,
              'payload': jsonEncode(p.localSanitizedPayload),
            },
            where: 'id = ?',
            whereArgs: [p.op.id],
          );
        } on DatabaseException catch (e, st) {
          DiagnosticLogger.instance.recordError('cloud_transport.L741', e, stackTrace: st);
          await db.update(
            'operations',
            {
              'server_time': resolvedServerTime,
              'synced': 1,
              'payload': jsonEncode(p.localSanitizedPayload),
            },
            where: 'id = ?',
            whereArgs: [p.op.id],
          );
        }
        final resolvedSyncMs =
            int.tryParse(resolvedServerTime) ?? nowMsFallback;
        final resolvedSyncIso =
            DateTime.fromMillisecondsSinceEpoch(resolvedSyncMs)
                .toIso8601String();
        await db.update(
          'devices',
          {
            'last_sync_at': resolvedSyncIso,
            'last_seen_at': resolvedSyncIso,
            'app_version': appFullVersion,
          },
          where: 'id = ?',
          whereArgs: [p.op.deviceId],
        );
        if (p.op.entityType == EntityKind.item &&
            p.op.opType == OpKind.delete_) {
          tombPatch[p.op.entityId] = {
            'id': p.op.entityId,
            'is_deleted': 1,
            'deleted_at': p.op.deviceTime.isNotEmpty
                ? p.op.deviceTime
                : DateTime.now().toIso8601String(),
            'server_time': kServerValueTimestamp,
            'server_ts': kServerValueTimestamp,
          };
        }
        results.add((op: p.op, error: null));
      }

      if (tombPatch.isNotEmpty) {
        try {
          final tombUri = Uri.parse('$_root/deleted_items.json');
          final targetTombUri =
              auth == null ? tombUri : tombUri.replace(query: auth);
          await http
              .patch(
                targetTombUri,
                body: jsonEncode(tombPatch),
                headers: _authHeaders,
              )
              .timeout(const Duration(seconds: 6));
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('cloud_firebase_transport.L768', e, stackTrace: st);
        }
      }
    }
    return results;
  }

  // ==================== المصافحة النشطة للسجل (دفعة 53) ====================
  // الجهاز يتحقق بنفسه من عضويته في /roster/$deviceId — الطرد يُكتشف حتى
  // لو حُذفت عقدته نهائياً (وليس فقط عند وسمها revoked/expelled).

  /// يُستدعى عند اكتشاف أن هذا الجهاز طُرد/حُذف من سجل المجموعة.
  Future<int> pull({
    ConflictResolver? resolver,
    bool forceFullSync = false,
    bool resetCursor = false,
  }) async {
    final db = await _db;
    // ضمان وجود سجل المنشأة الرئيسية (workspaces) أولاً في قاعدة البيانات المحلية
    // قبل تطبيق أي عمليات مزامنة أو تحديث سجلات الأجهزة والأعضاء والأصناف.
    await AppDatabase.ensureWorkspaceRow(db, workspaceId);
    final nowMaintenance = DateTime.now();
    final needProtocolCheck = forceFullSync ||
        resetCursor ||
        _lastProtocolBlocked ||
        nowMaintenance.difference(_lastProtocolCheckAt) >=
            kPullMaintenanceCacheTtl;
    if (needProtocolCheck) {
      try {
        await SyncOrchestrationService.syncWorkspaceProtocol(
          repo,
          db: db,
          backendUrl: backendUrl,
          workspaceId: workspaceId,
          idTokenProvider: _idTokenProvider,
        );
        _lastProtocolCheckAt = nowMaintenance;
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('cloud_firebase_transport.L796', e, stackTrace: st);
      }
    }
    final reqUpdateAfterProto =
        await getWorkspaceProtocolUpdateRequired(db, workspaceId);
    if (reqUpdateAfterProto != null) {
      _lastProtocolBlocked = true;
      SyncDiagnostics.instance.pullFinished(
        ok: false,
        applied: 0,
        error: 'يلزم تحديث التطبيق إلى ($reqUpdateAfterProto) قبل استكمال المزامنة حفاظاً على سلامة الأرصدة.',
        context: 'cloud_firebase_transport.protocol_gate',
      );
      return 0;
    }
    final reqEpochAfterProto =
        await getWorkspaceSyncEpochFenceRequired(db, workspaceId);
    if (reqEpochAfterProto != null) {
      _lastProtocolBlocked = true;
      SyncDiagnostics.instance.pullFinished(
        ok: false,
        applied: 0,
        error:
            'تم ترقية بنية المزامنة في المنشأة إلى الجيل ($reqEpochAfterProto). يُرجى حفظ نسخة أمان محلية ثم سحب لقطة حديثة نظيفة من السحابة.',
        context: 'cloud_firebase_transport.sync_epoch_fence',
      );
      return 0;
    }
    _lastProtocolBlocked = false;
    final needCatalogHeal = forceFullSync ||
        resetCursor ||
        nowMaintenance.difference(_lastCatalogHealAt) >=
            kPullMaintenanceCacheTtl;
    if (needCatalogHeal) {
      try {
        await ApplyRemoteOp.healCorruptedItemCatalog(db);
        _lastCatalogHealAt = nowMaintenance;
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('cloud_firebase_transport.L799', e, stackTrace: st);
      }
    }
    // استهلاك السحب بالمؤشر الزمني مع احترام حاجز المزامنة الذري الصارم:
    // إذا وُجد `atomic_sync_barrier:$workspaceId` فلا يُسمح لأي استدعاء
    // (حتى مع resetCursor: true أو forceFullSync: true) بالعودة لما قبل اللقطة.
    final int barrierMs = await getAtomicSyncBarrier();
    final int rawCursorMs = resetCursor ? 0 : await getLastSyncedCursor();
    final int lastCursorMs = math.max(rawCursorMs, barrierMs);
    final String lastCursorKey =
        (resetCursor || lastCursorMs > rawCursorMs)
            ? ''
            : await getLastSyncedCursorKey();
    final r = resolver ?? ConflictResolver();
    int applied = 0;
    int maxTsMs = lastCursorMs;
    String maxTsKey = lastCursorKey;
    int droppedOtherWs = 0;
    String droppedSample = '';
    final ourId = await ensureDeviceId(repo);
    final chatOps = <SyncOperation>[];
    final roleOps = <SyncOperation>[];
    final ownershipOps = <SyncOperation>[];
    _lastPullHadPermissionOrRoleChange = false;
    _lastPullSovereignQuarantined = 0;
    _lastPullQuarantineDetails = '';
    _lastPullMissingParentQuarantined = 0;
    _lastPullMissingParentDetails = '';
    _lastPullAppliedWarehouseOp = false;

    bool hasMore = true;
    int currentCursorMs = lastCursorMs;
    String currentCursorKey = lastCursorKey;
    int currentPageLimit = kPullPageSize;
    String indexField = 'server_time';
    try {
      while (hasMore) {
      // حصر الاستعلام بالاستئناف فقط: .orderByChild('server_time').startAfter(last_synced_cursor)
      final params = buildCursorQueryParams(
        lastSyncedCursor: currentCursorMs,
        indexField: indexField,
        limit: currentPageLimit,
      );
      final tok = await _idToken();
      if (tok != null) params['auth'] = tok;
      final uri = Uri.parse(_opsPath).replace(queryParameters: params);
      var res = await _client.get(uri).timeout(const Duration(seconds: 15));
      if ((res.statusCode == 401 || res.statusCode == 403) && tok != null) {
        final fresh = await FirebaseAuthRest.forceRefreshToken();
        if (fresh != null && fresh != tok) {
          params['auth'] = fresh;
          final retried =
              Uri.parse(_opsPath).replace(queryParameters: params);
          res = await _client.get(retried).timeout(const Duration(seconds: 15));
        }
      }
      // توافق خلفي إذا كانت القواعد السحابية مفهرسة على server_ts بدلاً من server_time:
      if (res.statusCode == 400 && indexField == 'server_time') {
        indexField = 'server_ts';
        final fallbackParams = buildCursorQueryParams(
          lastSyncedCursor: currentCursorMs,
          indexField: indexField,
          limit: currentPageLimit,
        );
        if (tok != null) fallbackParams['auth'] = tok;
        final fallbackUri =
            Uri.parse(_opsPath).replace(queryParameters: fallbackParams);
        res = await _client.get(fallbackUri).timeout(const Duration(seconds: 15));
      }
      if (res.statusCode == 400 && indexField == 'server_ts') {
        indexField = 'timestamp';
        final fallbackParams = buildCursorQueryParams(
          lastSyncedCursor: currentCursorMs,
          indexField: indexField,
          limit: currentPageLimit,
        );
        if (tok != null) fallbackParams['auth'] = tok;
        final fallbackUri =
            Uri.parse(_opsPath).replace(queryParameters: fallbackParams);
        res = await _client.get(fallbackUri).timeout(const Duration(seconds: 15));
      }
      if (res.statusCode == 401 || res.statusCode == 403) {
        throw StateError('cloud-auth-failed');
      }
      if (res.statusCode < 200 || res.statusCode >= 300) {
        throw StateError('cloud-http-${res.statusCode}');
      }
      if (res.body.trim().isEmpty || res.body.trim() == 'null') {
        hasMore = false;
        break;
      }
      final decoded = jsonDecode(res.body);
      if (decoded is! Map || decoded.isEmpty) {
        hasMore = false;
        break;
      }
      var entries = decoded.entries.toList();
      // وقت العملية للمؤشر/الترشيح: يعتمد حصرياً على وقت الخادم المرجعي `server_time`
      // (مع توافق خلفي لـ `server_ts` و `timestamp` للسجلات القديمة).
      int entryMs(Object? v) {
        if (v is! Map) return 0;
        final st = v['server_time'] ?? v['server_ts'];
        if (st is int && st > 0) return st;
        if (st is num && st > 0) return st.toInt();
        if (st is String && st.isNotEmpty) {
          final parsed = int.tryParse(st) ??
              (DateTime.tryParse(st)?.millisecondsSinceEpoch ?? 0);
          if (parsed > 0) return parsed;
        }
        return DateTime.tryParse('${v['timestamp'] ?? ''}')
                ?.millisecondsSinceEpoch ??
            0;
      }

      // تصفية محلية بالمؤشر المركب (server_time >= currentCursorMs):
      // نسمح بمرور العمليات التي تحمل نفس الطابع الزمني `currentCursorMs` ليفحصها
      // حاجز عدم التكرار `idempotentQ` عبر `operations.id`، فلا تسقط أي حركة متزامنة
      // تشترك في نفس الملي ثانية على الخادم.
      final int fetchedCount = entries.length;
      entries = filterEntriesByExactCursor(
        entries,
        cursorMs: currentCursorMs,
        cursorKey: currentCursorKey,
        barrierMs: barrierMs,
        entryTimeMs: entryMs,
      );
      if (entries.isEmpty) {
        if (fetchedCount >= currentPageLimit) {
          var rawPageMaxTs = 0;
          for (final e in decoded.entries) {
            final ms = entryMs(e.value);
            if (ms > rawPageMaxTs) rawPageMaxTs = ms;
          }
          if (rawPageMaxTs > currentCursorMs) {
            currentCursorMs = rawPageMaxTs;
            currentCursorKey = '';
            currentPageLimit = kPullPageSize;
            hasMore = true;
            continue;
          } else if (rawPageMaxTs == currentCursorMs &&
              currentPageLimit < 10000) {
            currentPageLimit = math.min(currentPageLimit * 2, 10000);
            hasMore = true;
            continue;
          } else if (rawPageMaxTs >= currentCursorMs) {
            currentCursorMs = rawPageMaxTs + 1;
            currentCursorKey = '';
            currentPageLimit = kPullPageSize;
            hasMore = true;
            continue;
          }
        }
        hasMore = false;
        break;
      }

      // فرز محلي حسب وقت الخادم (server_time) ثم opId لضمان الترتيب
      entries.sort((a, b) {
        final va = a.value;
        final vb = b.value;
        if (va is! Map || vb is! Map) return 0;
        final c = entryMs(va).compareTo(entryMs(vb));
        return c != 0 ? c : (a.key as String).compareTo(b.key as String);
      });
      // فرز حسب التبعية قبل التطبيق (أقسام ← حسابات ← فئات أب ← فئات فرعية ← أصناف ← فواتير)
      final catParentByIdInPull =
          buildCategoryParentMapFromMaps(entries.map((e) => e.value));
      entries.sort((a, b) {
        final c = dependencyRankOfMap(a.value)
            .compareTo(dependencyRankOfMap(b.value));
        if (c != 0) return c;
        final va = a.value;
        final vb = b.value;
        if (va is Map &&
            vb is Map &&
            '${va['entity_type'] ?? ''}' == 'itemCategory' &&
            '${vb['entity_type'] ?? ''}' == 'itemCategory' &&
            '${va['op_type'] ?? ''}' != 'delete_' &&
            '${vb['op_type'] ?? ''}' != 'delete_') {
          final depthA = computeCategoryDepthInBatch(
              '${va['entity_id'] ?? ''}'.trim(), catParentByIdInPull);
          final depthB = computeCategoryDepthInBatch(
              '${vb['entity_id'] ?? ''}'.trim(), catParentByIdInPull);
          if (depthA != depthB) return depthA.compareTo(depthB);
        }
        final t = entryMs(a.value).compareTo(entryMs(b.value));
        return t != 0 ? t : (a.key as String).compareTo(b.key as String);
      });

      final stPull = await repo.settings();
      final joinedAtMs =
          int.tryParse((stPull['sync.joinedAtMs'] ?? '').trim()) ?? 0;
      var deviceCreatedAtMs = 0;
      if (joinedAtMs == 0) {
        try {
          final devRow = await db.query(
            'devices',
            columns: ['created_at'],
            where: 'id = ?',
            whereArgs: [ourId],
            limit: 1,
          );
          if (devRow.isNotEmpty) {
            final cIso = '${devRow.first['created_at'] ?? ''}'.trim();
            deviceCreatedAtMs = DateTime.tryParse(cIso)?.millisecondsSinceEpoch ?? 0;
          }
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('cloud_firebase_transport.L982', e, stackTrace: st);
        }
      }

      int opTimeMs(SyncOperation op, [Map<dynamic, dynamic>? rawMap]) {
        final candidates = <Object?>[
          if (rawMap != null) rawMap['server_time'],
          if (rawMap != null) rawMap['server_ts'],
          op.payload['server_time'],
          op.payload['server_ts'],
          op.payload['value'],
          op.payload['deleted_at'],
          op.payload['revoked_at'],
          op.payload['expelled_at'],
          op.timestamp,
          op.deviceTime,
        ];
        var best = 0;
        for (final c in candidates) {
          if (c == null) continue;
          if (c is int && c > best) {
            best = c;
          } else if (c is num && c.toInt() > best) {
            best = c.toInt();
          } else if (c is String) {
            final s = c.trim();
            if (s.isEmpty) continue;
            final asInt = int.tryParse(s);
            if (asInt != null && asInt > 1000000000000 && asInt > best) {
              best = asInt;
            } else {
              final dt = DateTime.tryParse(s);
              if (dt != null && dt.millisecondsSinceEpoch > best) {
                best = dt.millisecondsSinceEpoch;
              }
            }
          }
        }
        return best;
      }

      final pendingSelfRevokeOps = <SyncOperation>[];

      // (تصويب معماري — دفعة التدقيق) التحقق الشبكي لعمليات email_takeover
      // يتم هنا خارج معاملة SQLite: نتائج accounts:lookup تُحضَّر سلفاً
      // وتُمرَّر للمعاملة جاهزة، فتُفحص داخلها بصورة متزامنة وفورية —
      // لا يُحتجز قفل قاعدة البيانات بانتظار الشبكة (كان يصل إلى 12ث).
      final preverifiedTakeoverIdentities =
          await _preverifyTakeoverIdentities(entries);

      bool isFk787Error(Object err) {
        final lower = '$err'.toLowerCase();
        return lower.contains('foreign key constraint failed') ||
            lower.contains('foreign key violation') ||
            lower.contains('code 787');
      }

      Future<void> runEntryChunk(List<MapEntry<dynamic, dynamic>> chunk) async {
        var chunkApplied = 0;
        var chunkDroppedOtherWs = 0;
        var chunkDroppedSample = '';
        var chunkAppliedWhOp = false;
        var chunkHadPermOrRole = false;
        var chunkSovQuarantined = 0;
        var chunkSovDetails = '';
        var chunkMissingParentQuarantined = 0;
        var chunkMissingParentDetails = '';
        final chunkChatOps = <SyncOperation>[];
        final chunkRoleOps = <SyncOperation>[];
        final chunkOwnershipOps = <SyncOperation>[];
        final chunkSelfRevokeOps = <SyncOperation>[];

        ItemConflictHooks.beginTransactionScope();
        ChatHooks.beginRemoteNoticeScope();
        try {
          await db.transaction((txn) async {
            for (final entry in chunk) {
              final v = entry.value;
              if (v is! Map) continue;
              final op = SyncOperation.fromMap(Map<String, Object?>.from(v));
              final opWs = op.workspaceId.trim();
              final transportWs = workspaceId.trim();
              if (transportWs != 'default' && opWs != transportWs) {
                chunkDroppedOtherWs++;
                if (chunkDroppedSample.isEmpty) {
                  chunkDroppedSample = op.workspaceId;
                }
                continue;
              }
              if (barrierMs > 0) {
                final opEffMs = op.serverTimeMs > 0
                    ? op.serverTimeMs
                    : opTimeMs(op, v);
                if (opEffMs > 0 && opEffMs <= barrierMs) {
                  continue;
                }
              }
              // idempotent: نفس opId موجود مسبقًا -> تجاهل.
              final idempotentQ = await txn.query(
                'operations',
                where: 'id = ?',
                whereArgs: [op.id],
                limit: 1,
              );
              if (idempotentQ.isNotEmpty) {
                continue;
              }
              String prevOwnerBeforeOp = '';
              if (op.entityType == EntityKind.setting &&
                  op.entityId == 'ownershipTransfer') {
                final curOwnQ = await txn.query(
                  'devices',
                  columns: ['id'],
                  where: 'is_owner = 1',
                  limit: 1,
                );
                if (curOwnQ.isNotEmpty) {
                  prevOwnerBeforeOp = '${curOwnQ.first['id'] ?? ''}';
                }
              }
              final ok = await repo.applyRemoteOperation(
                txn,
                op,
                r,
                preverifiedTakeoverIdentities: preverifiedTakeoverIdentities,
                onQuarantined: (reason, details) {
                  if (reason == SyncQuarantineStore.kReasonSovereignViolation) {
                    chunkSovQuarantined++;
                    if (chunkSovDetails.isEmpty) {
                      chunkSovDetails = details;
                    }
                  } else if (reason ==
                      SyncQuarantineStore.kReasonMissingParentFk) {
                    chunkMissingParentQuarantined++;
                    if (chunkMissingParentDetails.isEmpty) {
                      chunkMissingParentDetails = details;
                    }
                  }
                },
              );
              if (ok) {
                chunkApplied++;
                if (op.entityType == EntityKind.warehouse) {
                  chunkAppliedWhOp = true;
                }
              }
              if (ok &&
                  op.entityType == EntityKind.message &&
                  op.deviceId != ourId) {
                chunkChatOps.add(op);
              }
              if (ok &&
                  (op.entityType == EntityKind.user ||
                      op.entityType == EntityKind.userPermission ||
                      op.entityType == EntityKind.setting)) {
                chunkHadPermOrRole = true;
              }
              if (ok &&
                  op.entityType == EntityKind.user &&
                  op.deviceId != ourId) {
                chunkRoleOps.add(op);
              }
              if (op.entityType == EntityKind.setting &&
                  (op.entityId == 'deviceExpelled:$ourId' ||
                      op.entityId == 'deviceRevoked:$ourId') &&
                  op.deviceId != ourId) {
                final opMs = opTimeMs(op, v);
                // حماية حاسمة لإعادة الانضمام والأجهزة القديمة (joinedAtMs==0):
                // نتجاهل العمليات الأقدم من الانضمام المعتمد أو الأقدم من إنشاء صف الجهاز.
                final isBeforeJoin = joinedAtMs > 0
                    ? (opMs == 0 || opMs <= joinedAtMs + 10000)
                    : (deviceCreatedAtMs > 0 &&
                        opMs > 0 &&
                        opMs < deviceCreatedAtMs - 60000);
                if (!isBeforeJoin) {
                  chunkSelfRevokeOps.add(op);
                }
              }
              if (ok &&
                  op.entityType == EntityKind.setting &&
                  op.entityId == 'ownershipTransfer' &&
                  op.deviceId != ourId) {
                final curOwnAfterQ = await txn.query(
                  'devices',
                  columns: ['id'],
                  where: 'is_owner = 1',
                  limit: 1,
                );
                final ownerAfterOp = curOwnAfterQ.isNotEmpty
                    ? '${curOwnAfterQ.first['id'] ?? ''}'
                    : '';
                if (ownerAfterOp.isNotEmpty &&
                    ownerAfterOp != prevOwnerBeforeOp) {
                  chunkOwnershipOps.add(op);
                }
              }
            }
          });
          ItemConflictHooks.commitTransactionScope();
          ChatHooks.commitRemoteNoticeScope();

          applied += chunkApplied;
          droppedOtherWs += chunkDroppedOtherWs;
          if (droppedSample.isEmpty && chunkDroppedSample.isNotEmpty) {
            droppedSample = chunkDroppedSample;
          }
          if (chunkAppliedWhOp) _lastPullAppliedWarehouseOp = true;
          if (chunkHadPermOrRole) _lastPullHadPermissionOrRoleChange = true;
          _lastPullSovereignQuarantined += chunkSovQuarantined;
          if (_lastPullQuarantineDetails.isEmpty &&
              chunkSovDetails.isNotEmpty) {
            _lastPullQuarantineDetails = chunkSovDetails;
          }
          _lastPullMissingParentQuarantined += chunkMissingParentQuarantined;
          if (_lastPullMissingParentDetails.isEmpty &&
              chunkMissingParentDetails.isNotEmpty) {
            _lastPullMissingParentDetails = chunkMissingParentDetails;
          }
          chatOps.addAll(chunkChatOps);
          roleOps.addAll(chunkRoleOps);
          ownershipOps.addAll(chunkOwnershipOps);
          pendingSelfRevokeOps.addAll(chunkSelfRevokeOps);
        } catch (e, st) {
          ItemConflictHooks.discardTransactionScope();
          ChatHooks.discardRemoteNoticeScope();
          if (chunk.length > 1 && e is DatabaseException) {
            DiagnosticLogger.instance.recordError(
              'cloud_transport.chunk_fallback',
              e,
              stackTrace: st,
            );
            for (final singleEntry in chunk) {
              await runEntryChunk([singleEntry]);
            }
            return;
          }
          if (chunk.length == 1 && e is DatabaseException && isFk787Error(e)) {
            final rawVal = chunk.first.value;
            if (rawVal is Map) {
              try {
                final poisonedOp =
                    SyncOperation.fromMap(Map<String, Object?>.from(rawVal));
                final qDetails =
                    'Quarantined ${poisonedOp.entityType.name}:${poisonedOp.entityId} after SQLite FK constraint (787): $e';
                String fkParentTable = '';
                String fkParentId = '';
                final pMap = poisonedOp.payload;
                for (final pair in const <(String, String)>[
                  ('parent_id', 'item_categories'),
                  ('category_id', 'item_categories'),
                  ('item_id', 'items'),
                  ('warehouse_id', 'warehouses'),
                  ('cashbox_id', 'cashboxes'),
                  ('account_id', 'accounts'),
                  ('tx_id', 'transactions'),
                ]) {
                  final rawId = pMap[pair.$1];
                  if (rawId != null &&
                      '$rawId'.trim().isNotEmpty &&
                      '$rawId'.trim() != '0') {
                    fkParentTable = pair.$2;
                    fkParentId = '$rawId'.trim();
                    break;
                  }
                }
                await db.transaction((qTxn) async {
                  await SyncQuarantineStore.quarantineOp(
                    qTxn,
                    op: poisonedOp,
                    reason: SyncQuarantineStore.kReasonMissingParentFk,
                    missingParentTable: fkParentTable,
                    missingParentId: fkParentId,
                    details: qDetails,
                  );
                });
                _lastPullMissingParentQuarantined++;
                if (_lastPullMissingParentDetails.isEmpty) {
                  _lastPullMissingParentDetails = qDetails;
                }
                DiagnosticLogger.instance.recordError(
                  'cloud_transport.pull_fk_quarantine',
                  e,
                  stackTrace: st,
                );
                return;
              } catch (qErr, qSt) {
                DiagnosticLogger.instance.recordError(
                  'cloud_transport.pull_fk_quarantine_fail',
                  qErr,
                  stackTrace: qSt,
                );
              }
            }
          }
          DiagnosticLogger.instance.recordError('cloud_transport.L1176', e, stackTrace: st);
          rethrow;
        }
      }

      {
        const microBatchSize = 40;
        for (var i = 0; i < entries.length; i += microBatchSize) {
          final end = (i + microBatchSize < entries.length)
              ? i + microBatchSize
              : entries.length;
          final chunk = entries.sublist(i, end);
          await runEntryChunk(chunk);
          if (end < entries.length) {
            await Future<void>.delayed(Duration.zero);
          }
        }
      }

      if (pendingSelfRevokeOps.isNotEmpty) {
        for (final op in pendingSelfRevokeOps) {
          // التحقق المزدوج: إذا كان الجهاز معتمداً ونشطاً حالياً في الروستر السحابي
          // ولا توجد عليه شاهدة طرد أحدث من انضمامه (حتى لو joinedAtMs == 0)،
          // لا يطرد نفسه بسبب عملية قديمة عالقة في /operations.
          if (backendUrl.trim().isNotEmpty) {
            final stillActiveInRoster = await CloudJoin.isDeviceApprovedInRoster(
              backendUrl: backendUrl,
              workspaceId: workspaceId,
              deviceId: ourId,
            );
            final evictedInCloud = await CloudJoin.checkLeaveOrEvicted(
              backendUrl: backendUrl,
              workspaceId: workspaceId,
              deviceId: ourId,
              joinedAtMs: joinedAtMs > 0 ? joinedAtMs : null,
            );
            if (stillActiveInRoster && !evictedInCloud) {
              continue;
            }
          }
          final nowIso = DateTime.now().toIso8601String();
          await db.update(
            'devices',
            {
              'revoked_at': nowIso,
              'expelled_at':
                  op.entityId.startsWith('deviceExpelled:') ? nowIso : '',
              'is_paired': 0,
              'updated_at': nowIso,
            },
            where: 'id = ?',
            whereArgs: [ourId],
          );
          await db.insert(
            'sync_meta',
            {'key': 'selfRevoked', 'value': '1'},
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
        }
      }

      for (final op in chatOps) {
        try {
          final senderRows = await db.query('devices',
              where: 'id = ?', whereArgs: [op.deviceId], limit: 1);
          var senderName = senderRows.isNotEmpty
              ? ((senderRows.first['name'] as String?) ?? '')
              : '';
          if (senderName.trim().isEmpty) senderName = kDefaultMemberName;
          var body = '${op.payload['body'] ?? ''}';
          if (body.isEmpty) {
            body = switch ('${op.payload['kind'] ?? 'text'}') {
              'image' => '📷 صورة',
              'video' => '🎬 فيديو',
              'audio' => '🎙️ رسالة صوتية',
              'file' => '📎 ملف',
              _ => '',
            };
          }
          if (body.isNotEmpty) {
            ChatHooks.onChatMessage?.call(senderName, body);
          }
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('cloud_firebase_transport.L1216', e, stackTrace: st);
        }
      }
      chatOps.clear();

      for (final op in roleOps) {
        try {
          final own = await db.query('devices',
              columns: ['user_id'],
              where: 'id = ?',
              whereArgs: [ourId],
              limit: 1);
          final myUid = own.isNotEmpty ? own.first['user_id'] : null;
          final targetDevId =
              '${op.payload['expelled_device_id'] ?? op.payload['revoked_device_id'] ?? ''}'
                  .trim();
          final payloadDevId = '${op.payload['device_id'] ?? ''}'.trim();
          final isOurUserForRevoke =
              (myUid != null && op.entityId == '$myUid') || targetDevId == ourId;
          final isOurUserForRole =
              (myUid != null && op.entityId == '$myUid') ||
                  (myUid == null &&
                      payloadDevId.isNotEmpty &&
                      payloadDevId == ourId);
          if (!isOurUserForRevoke && !isOurUserForRole) continue;

          final isRevokedOrDeleted = op.opType == OpKind.delete_ ||
              op.payload['active'] == 0 ||
              '${op.payload['deleted_at'] ?? ''}'.trim().isNotEmpty ||
              targetDevId == ourId;
          if (isOurUserForRevoke && isRevokedOrDeleted) {
            final opMs = opTimeMs(op);
            final isBeforeJoin = joinedAtMs > 0
                ? (opMs == 0 || opMs <= joinedAtMs + 10000)
                : (deviceCreatedAtMs > 0 &&
                    opMs > 0 &&
                    opMs < deviceCreatedAtMs - 60000);
            if (isBeforeJoin) {
              // عملية حذف مستخدم/طرد تاريخية سابقة للانضمام — نتجاهلها ونحمي المستخدم المحلي
              if (myUid != null) {
                await db.update(
                  'users',
                  {'active': 1, 'deleted_at': '', 'is_me': 1},
                  where: 'id = ?',
                  whereArgs: [myUid],
                );
              }
              continue;
            }
            if (backendUrl.trim().isNotEmpty) {
              final stillActiveInRoster =
                  await CloudJoin.isDeviceApprovedInRoster(
                backendUrl: backendUrl,
                workspaceId: workspaceId,
                deviceId: ourId,
              );
              final evictedInCloud = await CloudJoin.checkLeaveOrEvicted(
                backendUrl: backendUrl,
                workspaceId: workspaceId,
                deviceId: ourId,
                joinedAtMs: joinedAtMs > 0 ? joinedAtMs : null,
              );
              if (stillActiveInRoster && !evictedInCloud) {
                if (myUid != null) {
                  await db.update(
                    'users',
                    {'active': 1, 'deleted_at': '', 'is_me': 1},
                    where: 'id = ?',
                    whereArgs: [myUid],
                  );
                }
                continue;
              }
            }
            final nowIso = DateTime.now().toIso8601String();
            await db.update(
              'devices',
              {
                'revoked_at': nowIso,
                'expelled_at':
                    '${op.payload['expelled_device_id'] ?? ''}'.isNotEmpty
                        ? nowIso
                        : '',
                'is_paired': 0,
                'updated_at': nowIso,
              },
              where: 'id = ?',
              whereArgs: [ourId],
            );
            await db.insert(
              'sync_meta',
              {'key': 'selfRevoked', 'value': '1'},
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
            continue;
          }

          final roleCode = '${op.payload['role'] ?? ''}'.trim();
          final opUid = int.tryParse(op.entityId);
          if (opUid != null && roleCode.isNotEmpty && roleCode != 'member') {
            final devRows = await db.query(
              'devices',
              columns: ['user_id'],
              where: 'id = ?',
              whereArgs: [ourId],
              limit: 1,
            );
            final assignedUid = devRows.isNotEmpty
                ? (devRows.first['user_id'] as num?)?.toInt()
                : null;
            if ((assignedUid == null && isOurUserForRole) ||
                assignedUid == opUid) {
              final roleObj = UserRole.values.firstWhere(
                (x) => x.code == roleCode,
                orElse: () => UserRole.cashier,
              );
              final rawPerms = '${op.payload['permissions'] ?? ''}'.trim();
              final permStr = rawPerms.isNotEmpty
                  ? rawPerms
                  : defaultPerms(roleObj)
                      .entries
                      .where((e) => e.value)
                      .map((e) => e.key)
                      .join(',');
              final updStr = '${op.payload['updated_at'] ?? op.timestamp}'.trim();
              final updMs = op.serverTimeMs > 0
                  ? op.serverTimeMs
                  : (DateTime.tryParse(updStr)?.millisecondsSinceEpoch ??
                      DateTime.now().millisecondsSinceEpoch);
              await db.update('users', {'is_me': 0});
              await db.update('users', {
                'is_me': 1,
                'role': roleCode,
                'permissions': permStr,
                if (updStr.isNotEmpty) 'updated_at': updStr,
                'active': 1,
              }, where: 'id = ?', whereArgs: [opUid]);
              final uRows = await db.query(
                'users',
                columns: const ['email'],
                where: 'id = ?',
                whereArgs: [opUid],
                limit: 1,
              );
              final uEmail = uRows.isNotEmpty
                  ? '${uRows.first['email'] ?? ''}'.trim().toLowerCase()
                  : '';
              final effEmail = uEmail.isNotEmpty ? uEmail : 'user_$opUid@local';
              final eff = deriveFromRolePerms(effEmail, roleCode, permStr);
              await db.delete(
                'user_permissions',
                where: 'user_id = ? AND user_email != ?',
                whereArgs: [opUid, effEmail],
              );
              await db.insert(
                'user_permissions',
                {
                  'user_email': effEmail,
                  'store_id': op.workspaceId,
                  'role': eff.role,
                  'user_id': opUid,
                  'can_discount': (eff.canDiscount || permStr.contains('edit_tx')) ? 1 : 0,
                  'can_delete_tx': eff.canDeleteTx ? 1 : 0,
                  'can_view_reports': eff.canViewReports ? 1 : 0,
                  'can_manage_items': (eff.canManageItems || permStr.contains('items') || permStr.contains('edit_tx')) ? 1 : 0,
                  'is_active': 1,
                  'updated_at': updMs,
                },
                conflictAlgorithm: ConflictAlgorithm.replace,
              );
              if (assignedUid == null) {
                await db.update(
                  'devices',
                  {'user_id': opUid},
                  where: 'id = ? AND user_id IS NULL',
                  whereArgs: [ourId],
                );
              }
            }
          }
          // الإخطار يتم حصراً عبر SyncEngine._checkMemberPermissions لتوحيد الإشعار ومنع التكرار.
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('cloud_firebase_transport.L1396', e, stackTrace: st);
        }
      }
      roleOps.clear();

      for (final op in ownershipOps) {
        try {
          final decoded = jsonDecode('${op.payload['value'] ?? '{}'}');
          if (decoded is! Map) continue;
          final newOwnerDev = '${decoded['owner_device_id'] ?? ''}';
          if (newOwnerDev == ourId) {
            if (decoded['handback'] == true) {
              ChatHooks.onMemberNotice?.call(
                '👑 عادت إليك الإدارة',
                'لقد تم استلام صلاحية المدير وعادت إليك — أنت الآن مالك '
                    'المنشأة بكل الصلاحيات، وظهرت لديك إدارة الأجهزة فوراً.',
              );
            } else {
              ChatHooks.onMemberNotice?.call(
                '👑 أنت الآن مدير المنشأة',
                'سلّمك المدير السابق الإدارة — أصبحت مالك المنشأة بكل '
                    'الصلاحيات، وظهرت لديك إدارة الأجهزة فوراً.',
              );
            }
          } else {
            final rows = await db.query('devices',
                columns: ['name'],
                where: 'id = ?',
                whereArgs: [newOwnerDev],
                limit: 1);
            final name = rows.isNotEmpty
                ? '${rows.first['name'] ?? 'جهاز آخر'}'
                : 'جهاز آخر';
            ChatHooks.onMemberNotice?.call(
              'تغيّر مدير المنشأة',
              'انتقلت إدارة الأجهزة إلى «$name».',
            );
          }
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('cloud_firebase_transport.L1433', e, stackTrace: st);
        }
      }
      ownershipOps.clear();

      int pageMaxTs = 0;
      String pageMaxKey = '';
      for (final entry in entries) {
        final ms = entryMs(entry.value);
        final keyStr = '${entry.key}';
        if (ms > pageMaxTs ||
            (ms == pageMaxTs && keyStr.compareTo(pageMaxKey) > 0)) {
          pageMaxTs = ms;
          pageMaxKey = keyStr;
        }
      }
      if (pageMaxTs > maxTsMs ||
          (pageMaxTs == maxTsMs &&
              pageMaxKey.isNotEmpty &&
              pageMaxKey.compareTo(maxTsKey) > 0)) {
        maxTsMs = pageMaxTs;
        maxTsKey = pageMaxKey;
        await saveLastSyncedCursor(maxTsMs, cursorKey: maxTsKey);
      }

      if (fetchedCount >= currentPageLimit && pageMaxTs >= currentCursorMs) {
        if (pageMaxTs > currentCursorMs) {
          currentCursorMs = pageMaxTs;
          currentCursorKey = pageMaxKey;
          currentPageLimit = kPullPageSize;
        } else if (currentPageLimit < 10000) {
          // أكثر من حجم الصفحة بنفس المللي ثانية: نوسّع نافذة الجلب بدلاً من تخطي المللي ثانية
          currentCursorKey = pageMaxKey.compareTo(currentCursorKey) > 0
              ? pageMaxKey
              : currentCursorKey;
          currentPageLimit = math.min(currentPageLimit * 2, 10000);
        } else {
          currentCursorMs = pageMaxTs + 1;
          currentCursorKey = '';
          currentPageLimit = kPullPageSize;
        }
        hasMore = true;
      } else {
        hasMore = false;
      }

      if (droppedOtherWs > 0) {
        try {
          await repo.setSetting('sync.droppedOtherWs', '$droppedOtherWs');
          await repo.setSetting('sync.droppedOtherWsSample', droppedSample);
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('cloud_firebase_transport.L1482', e, stackTrace: st);
        }
      }
      }
    } finally {
      ApplyRemoteOp.clearSnapshotAppliedMoveIds(workspaceId);
    }

    if (maxTsMs > lastCursorMs ||
        (maxTsMs == lastCursorMs && maxTsKey != lastCursorKey)) {
      await saveLastSyncedCursor(maxTsMs, cursorKey: maxTsKey);
    }

    if (maxTsMs > lastCursorMs || applied > 0) {
      final effectiveSyncMs = maxTsMs > 0
          ? maxTsMs
          : DateTime.now().millisecondsSinceEpoch;
      final syncIso =
          DateTime.fromMillisecondsSinceEpoch(effectiveSyncMs).toIso8601String();
      try {
        await db.update(
          'devices',
          {
            'last_sync_at': syncIso,
            'last_seen_at': syncIso,
            'app_version': appFullVersion,
          },
          where: 'id = ?',
          whereArgs: [ourId],
        );
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('cloud_firebase_transport.L1510', e, stackTrace: st);
      }
      // تحديث خفيف (PATCH) لعقدة الجهاز في الروستر السحابي لتسجيل آخر مؤشر مزامنة
      // دون استهلاك باندويث أو طلبات قراءة إضافية.
      try {
        final devRows = await db.query(
          'devices',
          columns: ['is_paired', 'is_owner', 'revoked_at', 'expelled_at'],
          where: 'id = ?',
          whereArgs: [ourId],
          limit: 1,
        );
        final canPatchRoster = devRows.isNotEmpty &&
            (((devRows.first['is_paired'] as int?) ?? 0) == 1 ||
                ((devRows.first['is_owner'] as int?) ?? 0) == 1) &&
            '${devRows.first['revoked_at'] ?? ''}'.trim().isEmpty &&
            '${devRows.first['expelled_at'] ?? ''}'.trim().isEmpty;
        if (canPatchRoster && ourId.trim().isNotEmpty) {
          final tok = await _idToken();
          final rosterUri = Uri.parse(
            '$_root/roster/${Uri.encodeComponent(ourId)}.json',
          );
          final targetRosterUri = tok == null
              ? rosterUri
              : rosterUri.replace(
                  query: 'auth=${Uri.encodeQueryComponent(tok)}',
                );
          await http
              .patch(
                targetRosterUri,
                headers: _authHeaders,
                body: jsonEncode({
                  'last_synced_time': effectiveSyncMs,
                  'last_sync_at': syncIso,
                  'last_seen_at': syncIso,
                  'last_seen': kServerValueTimestamp,
                  'lastSeenAt': kServerValueTimestamp,
                  'app_version': appFullVersion,
                  'installed_version': appFullVersion,
                }),
              )
              .timeout(const Duration(seconds: 5));
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('cloud_firebase_transport.L1550', e, stackTrace: st);
      }
    }

    var replayedFromQuarantine = 0;
    try {
      final healResult =
          await SyncQuarantineStore.healAndReplayMissingParentOps(
        repo,
        workspaceId: workspaceId,
        ensureCanonicalWarehouse: _lastPullAppliedWarehouseOp ||
            _lastPullMissingParentQuarantined > 0 ||
            forceFullSync ||
            resetCursor ||
            lastCursorMs == 0,
      );
      replayedFromQuarantine = healResult.healedWarehouses +
          healResult.healedCashboxes +
          healResult.replayedOps;
      applied += replayedFromQuarantine;
      if (replayedFromQuarantine > 0) {
        // إعادة فحص تكميلية سريعة بعد فك حجر مخزن/صندوق/عملية لالتقاط السلاسل التابعة.
        final secondPass = await SyncQuarantineStore.autoReplayResolvedQuarantine(
          repo,
          workspaceId: workspaceId,
        );
        if (secondPass > 0) {
          replayedFromQuarantine += secondPass;
          applied += secondPass;
        }
      }
      // نُطابق عداد الحجر المتبقي مع الواقع الفعلي في الجدول:
      // إذا عولجت كل العمليات ذاتياً في نفس الجولة يصبح 0، وإلا يُعرض بوضوح في التشخيص.
      _lastPullMissingParentQuarantined = healResult.remainingMissingParent;
      if (healResult.remainingMissingParent > 0 &&
          healResult.remainingDetails.isNotEmpty) {
        _lastPullMissingParentDetails = healResult.remainingDetails;
      } else if (healResult.remainingMissingParent == 0) {
        _lastPullMissingParentDetails = '';
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_firebase_transport.L1560', e, stackTrace: st);
    }

    if (applied > 0 ||
        replayedFromQuarantine > 0 ||
        forceFullSync ||
        resetCursor ||
        lastCursorMs == 0) {
      try {
        await ApplyRemoteOp.healCorruptedItemCatalog(db);
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('cloud_firebase_transport.L1569', e, stackTrace: st);
      }
    }

    await repo.setSetting('lastCloudSync', DateTime.now().toLocal().toString());
    return applied;
  }

  // ==================== الاستماع الفوري (SSE) ====================

  HttpClient? _sseClient;
  bool _listening = false;
  bool _sseConnected = false;
  bool _lastPullHadPermissionOrRoleChange = false;
  int _lastPullSovereignQuarantined = 0;
  String _lastPullQuarantineDetails = '';
  int _lastPullMissingParentQuarantined = 0;
  String _lastPullMissingParentDetails = '';
  bool _lastPullAppliedWarehouseOp = false;
  int _sseRetrySeconds = 2;

  /// يشير إن كانت آخر دورة pull() قد طبّقت عمليات مستخدم/صلاحيات/إعدادات أو دوراً.
  bool get lastPullHadPermissionOrRoleChange =>
      _lastPullHadPermissionOrRoleChange;

  /// عدد العمليات السيادية التي حُجرت في آخر دورة pull() لمنع المزامنة الخضراء الكاذبة.
  int get lastPullSovereignQuarantined => _lastPullSovereignQuarantined;

  /// تفاصيل أول عملية سيادية محجورة في آخر دورة pull().
  String get lastPullQuarantineDetails => _lastPullQuarantineDetails;

  /// عدد العمليات المتبقية المعزولة بسبب غياب سجل أب (`missing_parent_fk`).
  int get lastPullMissingParentQuarantined => _lastPullMissingParentQuarantined;

  /// تفاصيل أول مرجع ناقص معلّق في الحجر الصحي.
  String get lastPullMissingParentDetails => _lastPullMissingParentDetails;

  /// يشير إن كانت آخر دورة pull() قد طبّقت عملية مخزن (`EntityKind.warehouse`).
  bool get lastPullAppliedWarehouseOp => _lastPullAppliedWarehouseOp;

  /// يُستدعى عند وصول إشعار بتغيير في السحابة — يشغّل pull فوراً.
  void Function()? onCloudChanged;

  bool get isListening => _listening;
  bool get isSseHealthy => _listening && _sseConnected;

  /// يفتح قناة SSE على مسار العمليات مع حصر الاستعلام بالمؤشر الزمني `last_synced_cursor`
  /// `.orderByChild('server_time').startAfter(last_synced_cursor)`.
  Future<void> startListening() async {
    if (_listening) return;
    _listening = true;
    _sseRetrySeconds = 2;
    try {
      DesktopNet.trustedHost = Uri.parse(backendUrl).host;
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_firebase_transport.L1602', e, stackTrace: st);
    }
    unawaited(_sseLoop());
  }

  Future<void> stopListening() async {
    _listening = false;
    try {
      _sseClient?.close(force: true);
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_firebase_transport.L1610', e, stackTrace: st);
    }
    _sseClient = null;
    _resetHttpClient();
  }

  /// (تصويب معماري — دفعة التدقيق) تحضير هويات email_takeover الموثقة
  /// قبل فتح معاملات السحب: لكل عملية ownershipTransfer بحمولة
  /// email_takeover وتوكن ثلاثي الأجزاء، تُستعلم هوية التوكن من Firebase
  /// خارج القفل، وتُخزَّن النتيجة (أو null للتوكن التالف/الفارغ) بمفتاح
  /// معرف العملية لاستهلاكها داخل المعاملة دون أي شبكة.
  Future<Map<String, Map<String, String>?>> _preverifyTakeoverIdentities(
      List<MapEntry<dynamic, dynamic>> entries) async {
    final result = <String, Map<String, String>?>{};
    try {
      for (final entry in entries) {
        final v = entry.value;
        if (v is! Map) continue;
        final op = SyncOperation.fromMap(Map<String, Object?>.from(v));
        if (op.entityType != EntityKind.setting ||
            op.entityId != 'ownershipTransfer') {
          continue;
        }
        try {
          final decoded = jsonDecode('${op.payload['value'] ?? '{}'}');
          if (decoded is! Map || decoded['email_takeover'] != true) continue;
          final claim =
              '${decoded['verified_claim'] ?? decoded['auth_token'] ?? ''}'
                  .trim();
          if (claim.isEmpty || claim.split('.').length != 3) {
            result[op.id] = null;
            continue;
          }
          result[op.id] = await lookupFirebaseIdentity(claim);
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('cloud_transport.L1696', e, stackTrace: st);
          result[op.id] = null;
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_firebase_transport.L1646', e, stackTrace: st);
    }
    return result;
  }

  Future<void> _sseLoop() async {
    var needsReconnectPull = false;
    while (_listening) {
      try {
        final host = Uri.parse(backendUrl).host;
        final pre = await DesktopNet.preflight(host);
        if (pre != null) throw SocketException('preflight: $pre');
        final client = HttpClient()
          ..connectionTimeout = const Duration(seconds: 15);
        _sseClient = client;
        final tok = await _idToken();
        final lastCursor = await getLastSyncedCursor();
        // حصر الاستماع اللحظي (SSE) بالاستئناف بعد المؤشر الزمني:
        var sseIndex = 'server_time';
        var params = buildCursorQueryParams(
          lastSyncedCursor: lastCursor,
          indexField: sseIndex,
          forRealtimeStream: true,
        );
        if (tok != null) params['auth'] = tok;
        var uri = Uri.parse(_opsPath).replace(queryParameters: params);
        var req = await client.getUrl(uri);
        req.headers.set('Accept', 'text/event-stream');
        req.headers.set('Cache-Control', 'no-cache');
        var resp = await req.close().timeout(const Duration(seconds: 20));
        if (resp.statusCode == 400 && sseIndex == 'server_time') {
          sseIndex = 'server_ts';
          params = buildCursorQueryParams(
            lastSyncedCursor: lastCursor,
            indexField: sseIndex,
            forRealtimeStream: true,
          );
          if (tok != null) params['auth'] = tok;
          uri = Uri.parse(_opsPath).replace(queryParameters: params);
          req = await client.getUrl(uri);
          req.headers.set('Accept', 'text/event-stream');
          req.headers.set('Cache-Control', 'no-cache');
          resp = await req.close().timeout(const Duration(seconds: 20));
        }
        if (resp.statusCode == 401 || resp.statusCode == 403) {
          await FirebaseAuthRest.forceRefreshToken();
          needsReconnectPull = true;
          throw StateError('sse-http-${resp.statusCode}');
        }
        if (resp.statusCode < 200 || resp.statusCode >= 300) {
          needsReconnectPull = true;
          throw StateError('sse-http-${resp.statusCode}');
        }
        _sseConnected = true;
        _sseRetrySeconds = 2; // الاتصال نجح — صفّر التراجع.
        DesktopNet.clearError(); // الشبكة سليمة — امسح أي خطأ معروض.
        if (needsReconnectPull) {
          needsReconnectPull = false;
          try {
            onCloudChanged?.call();
          } catch (e, st) {
            DiagnosticLogger.instance.recordError('cloud_firebase_transport.L1705', e, stackTrace: st);
          }
        }
        String? eventName;
        var skippedInitial = false;
        await for (final line in resp
            .transform(utf8.decoder)
            .transform(const LineSplitter())) {
          if (!_listening) break;
          if (line.startsWith('event:')) {
            eventName = line.substring(6).trim();
          } else if (line.startsWith('data:')) {
            if (eventName == 'put' || eventName == 'patch') {
              // أول حدث put عند فتح القناة: إن كانت حمولته فارغة (data
              // = null) فهو إشعار اللقطة الافتتاحية الفارغة فنتجاهله
              // (السحب الدوري/الافتتاحي يغطيه). أما إن حمل بيانات فعلية
              // فهو تغيير حقيقي وصل بعد مؤشر الاستئناف — إسقاطه كان يفقد
              // أول تحديث حي (وأسوأه: في مساحة هادئة لا يصل بعده شيء).
              if (!skippedInitial && eventName == 'put') {
                skippedInitial = true;
                if (_ssePutHasPayload(line.substring(5).trim())) {
                  try {
                    onCloudChanged?.call();
                  } catch (e, st) {
                    DiagnosticLogger.instance.recordError('cloud_firebase_transport.L1727', e, stackTrace: st);
                  }
                }
              } else {
                try {
                  onCloudChanged?.call();
                } catch (e, st) {
                  DiagnosticLogger.instance.recordError('cloud_firebase_transport.L1732', e, stackTrace: st);
                }
              }
            } else if (eventName == 'auth_revoked') {
              needsReconnectPull = true;
              await FirebaseAuthRest.forceRefreshToken();
              break; // أعد الاتصال بتوكن جديد.
            }
          }
        }
      } catch (e) {
        needsReconnectPull = true;
        // انقطاع شبكة/خادم — سنعيد المحاولة بعد المهلة، مع تسجيل
        // الخطأ الدقيق (SocketException/HandshakeException/مهلة...)
        // ليُعرض في واجهة المزامنة بدل الفشل الصامت.
        DesktopNet.recordError(e);
      } finally {
        _sseConnected = false;
        try {
          _sseClient?.close(force: true);
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('cloud_firebase_transport.L1751', e, stackTrace: st);
        }
        _sseClient = null;
      }
      if (!_listening) break;
      await Future<void>.delayed(Duration(seconds: _sseRetrySeconds));
      // تراجع سريع بين 2 إلى 15 ثانية كحد أقصى لسرعة التعافي وإعادة الاتصال.
      _sseRetrySeconds = (_sseRetrySeconds * 2).clamp(2, 15);
    }
  }

  /// (دفعة التدقيق) هل يحمل حدث put الوارد حمولة بيانات فعلية؟
  /// أحداث Firebase SSE تأتي بصيغة {"path": "...", "data": {...}} —
  /// فقرة data تساوي null عند اللقطة الافتتاحية الفارغة فقط.
  static bool _ssePutHasPayload(String dataLine) {
    if (dataLine.isEmpty) return false;
    try {
      final decoded = jsonDecode(dataLine);
      if (decoded is Map) {
        return decoded['data'] != null;
      }
      return decoded != null;
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_transport.L1836', e, stackTrace: st);
      // حمولة غير قابلة للتفكيك — نتحفظ بها كتغيير محتمل.
      return true;
    }
  }
}
