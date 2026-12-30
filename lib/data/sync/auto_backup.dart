// (3.70) خدمة النسخ الاحتياطي التلقائي — المسار الوحيد للنسخ خارج طابور المزامنة.
//
// تستوعب ثلاثي «النسخ الصامت» من cloud_sync.dart القديم (المجتث) وتوسّعه:
//  • نسخة السحابة الخاصة (RTDB workspaces/{ws}/backup.json): للمؤسسة،
//    مقيدة بالتجربة/الاشتراك الساري — تُحجب تلقائياً بعد الانتهاء.
//  • (جديد) جدولة يختارها المستخدم: [كل ساعتين / يومياً في وقت محدد].
//  • (جديد) لقطة SQLite محلية آمنة: backup_{store_id}_{timestamp}.db.
//  • (جديد) وجهة Google Drive مجانية ودائمة للجميع (فردي ومؤسسة) —
//    لا تُحجب أبداً بانتهاء التجربة.
//
// الحساب الفردي: لقطة محلية + Drive فقط — بلا شبكة سحابية خاصة وبلا طابور.
import '../../core/workspace_mode.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import '../../core/app_version.dart';
import '../../core/cloud_config.dart';
import '../backup_engine.dart';
import '../google_drive_service.dart';
import '../repository.dart';
import 'cloud_write_guard.dart';
import 'hydration_progress.dart';
import 'firebase_auth_service.dart';
import 'subscription_guard.dart';

import '../../core/diagnostic_logger.dart';
class AutoBackupService {
  AutoBackupService._();

  /// أقصى فترة بين نسختين سحابيتين صامتتين (المعمارية الصامتة الأصلية).
  static const silentBackupInterval = Duration(hours: 24);

  // ---- مفاتيح جدولة النسخ التلقائي (الإعدادات) ----
  static const kModeKey = 'backup.auto.mode'; // off | every2h | daily
  static const kTimeKey = 'backup.auto.time'; // HH:mm — لوضع «يومياً»
  static const kDriveKey = 'backup.auto.drive'; // 1|0 — وجهة Drive
  static const kLastScheduledKey = 'backup.auto.lastAt';
  static const kLastLocalNexoraKey = 'backup.auto.lastLocalNexoraAt';
  static const localAutoBackupInterval = Duration(hours: 24);

  // ==================== الثلاثي الصامت (منقول حرفياً) ====================

  static int _parseBuildNumber(String raw) {
    final plusIdx = raw.indexOf('+');
    if (plusIdx < 0 || plusIdx + 1 >= raw.length) return 0;
    return int.tryParse(raw.substring(plusIdx + 1).trim()) ?? 0;
  }

  static int _countNegativeActiveItems(Object? rawItems) {
    if (rawItems is! List) return 0;
    var neg = 0;
    for (final row in rawItems) {
      if (row is! Map) continue;
      final isDel = row['is_deleted'];
      final delAt = '${row['deleted_at'] ?? ''}'.trim();
      if ((isDel is num && isDel.toInt() != 0) ||
          (delAt.isNotEmpty && delAt != 'null')) {
        continue;
      }
      final q = row['quantity'] ?? row['qty'];
      if (q is num && q.toDouble() < -1e-6) neg++;
    }
    return neg;
  }

  static Future<bool> silentBackupDue(Repo repo) async {
    final st = await repo.settings();
    final last = DateTime.tryParse(st['lastSilentBackupAt'] ?? '');
    if (last == null) return true;
    return DateTime.now().difference(last) >= silentBackupInterval;
  }

  /// يرفع نسخة كاملة صامتة لمسار مساحة العمل — أفضل جهد: أي فشل يُبتلع
  /// (شبكة غائبة/اشتراك منتهٍ) وتُعاد المحاولة في الدورة القادمة.
  /// 🔒 مقيدة بالتجربة/الاشتراك: الانتهاء يحجب السحابة الخاصة تلقائياً.
  static Future<bool> silentWorkspaceBackup(Repo repo,
      {bool force = false}) async {
    try {
      final st = await repo.settings();
      final url = effectiveBackendUrl(st['cloudBackendUrl']);
      if (url.isEmpty) return false;
      // ══ (2026-09-22) النسخ الاحتياطي عبر حساب جوجل فقط ══
      // بلا بريد حساب جوجل مربوط لا تُكتب أي نسخة سحابية، وجهاز العضو
      // لا ينسخ إطلاقاً — نسخة المجموعة يكتبها جهاز المدير وحده.
      final mode = await repo.workspaceMode();
      if (mode == 'member') return false;
      if ((st['account.email'] ?? '').trim().isEmpty) return false;
      if (!(await SubscriptionGuard.isWorkspaceCloudReady(repo))) {
        return false;
      }
      final ws = await repo.activeWorkspaceId();
      if (!force) {
        final blocked = await SubscriptionGuard.isBlocked(repo,
            backendUrl: url, workspaceId: ws);
        if (blocked) return false;
      }
      final payload = await repo.exportAll(withImages: false, localOnly: true);
      final dataMap = payload['data'] is Map ? payload['data'] as Map : payload;
      final localCounts = CloudDatasetCounts.fromDataMap(
        Map<Object?, Object?>.from(dataMap),
      );
      final root = url.replaceAll(RegExp(r'/+$'), '');
      final backupUrl = '$root/workspaces/${Uri.encodeComponent(ws)}/backup.json';
      if (!force || localCounts.coreRecords == 0) {
        Map<String, dynamic>? remoteRec;
        var remoteAuthDenied = false;
        lastPullStatusCode = 0;
        try {
          remoteRec = await _requestJson(backupUrl);
        } catch (_) {
          if (lastPullStatusCode == 401 || lastPullStatusCode == 403) {
            remoteAuthDenied = true;
          }
        }
        final remotePayload = remoteRec?['payload'];
        final rData = remotePayload is Map
            ? (remotePayload['data'] is Map
                ? remotePayload['data'] as Map
                : remotePayload)
            : null;
        final remoteCounts = CloudDatasetCounts.fromDataMap(
          rData != null ? Map<Object?, Object?>.from(rData) : null,
        );
        final remoteBuild = _parseBuildNumber(
          '${remoteRec?['appVersion'] ?? ''}',
        );
        final hasLinkedEmail = (st['account.email'] ?? '').trim().isNotEmpty;
        final isOwnerAuth =
            FirebaseAuthRest.hasAccountSession || hasLinkedEmail;
        final isGuestOrLocalOnly =
            isLocalStandaloneAccountType(st['account.type']) ||
                !isOwnerAuth;
        final isHydrated = await HydrationStateStore.isWriteSafeHydrated(
          repo,
          workspaceId: ws,
          localCoreRecords: localCounts.coreRecords,
          localCurrencies: localCounts.currencies,
        );
        final decision = CloudWriteGuard.evaluateOverwriteGuard(
          local: localCounts,
          remote: remoteCounts,
          localBuild: kAppBuild,
          remoteBuild: remoteBuild,
          force: force,
          remoteAuthDenied: remoteAuthDenied,
          isGuestOrStandalone: isGuestOrLocalOnly,
          isOwnerAuthenticated: isOwnerAuth,
          isHydratedVerified: isHydrated,
        );
        if (!decision.allowed) {
          return false;
        }
        if (!force && rData != null && remoteCounts.coreRecords > 0) {
          final localNeg = _countNegativeActiveItems(dataMap['items']);
          final remoteItemsList = rData['items'] is List
              ? rData['items'] as List
              : const [];
          final remoteNeg = _countNegativeActiveItems(remoteItemsList);
          if (localNeg >= 10 &&
              remoteItemsList.length >= 10 &&
              localNeg > math.max(9, remoteNeg * 3)) {
            return false; // حجر النسخ الصامت عند تضخم السوالب في المخزون
          }
        }
      }
      final now = DateTime.now();
      final rec = {
        'app': 'sijil',
        'appVersion': '$kAppVersion+$kAppBuild',
        'workspaceId': ws,
        'updatedAt': now.toIso8601String(),
        'updatedAtLocal': now.toLocal().toString(),
        'sizeKb':
            '${(jsonEncode(payload).length / 1024).toStringAsFixed(1)} KB',
        'payload': payload,
      };
      await _requestJson(
        backupUrl,
        method: 'PUT',
        body: rec,
      );
      await repo.setSetting('lastSilentBackupAt', now.toIso8601String());
      await repo.setSetting('lastCloudSync', now.toLocal().toString());
      return true;
    } catch (_) {
      return false;
    }
  }

  /// آخر رمز HTTP عاد من pullWorkspaceBackup (لتمييز 401/403 عن غياب النسخة الفعلي).
  static int lastPullStatusCode = 0;

  /// سحب النسخة الصامتة لمساحة محددة — يُستخدم في الاسترداد الذاتي عند
  /// الإقلاع والاسترداد اليدوي وتبديل الحساب. null إن لم توجد نسخة.
  static Future<Map<String, Object?>?> pullWorkspaceBackup(
    Repo repo, {
    required String backendUrl,
    required String workspaceId,
  }) async {
    lastPullStatusCode = 0;
    final root = backendUrl.replaceAll(RegExp(r'/+$'), '');
    Map<String, dynamic>? rec;
    try {
      rec = await _requestJson(
          '$root/workspaces/${Uri.encodeComponent(workspaceId)}/backup.json');
    } catch (_) {
      return null;
    }
    final payload = rec?['payload'];
    if (payload is! Map) return null;
    final map = Map<String, Object?>.from(payload);
    final data = map['data'];
    if (data is! Map || data.isEmpty) return null;
    return map;
  }

  static Uri _withAuth(String target, String? token) {
    final u = Uri.parse(target);
    if (token == null || token.isEmpty) return u;
    return u.replace(queryParameters: {...u.queryParameters, 'auth': token});
  }

  static Future<Map<String, dynamic>?> _requestJson(
    String target, {
    String method = 'GET',
    Object? body,
  }) async {
    var uri = _withAuth(target, FirebaseAuthRest.cachedIdToken);
    final headers = {'Content-Type': 'application/json'};
    var res = method == 'PUT'
        ? await http
            .put(uri, headers: headers, body: jsonEncode(body))
            .timeout(const Duration(seconds: 60))
        : await http.get(uri, headers: headers).timeout(
            const Duration(seconds: 30));
    if (res.statusCode == 401 || res.statusCode == 403) {
      final fresh = await FirebaseAuthRest.cloudIdToken();
      if (fresh != null && fresh.isNotEmpty) {
        uri = _withAuth(target, fresh);
        res = method == 'PUT'
            ? await http
                .put(uri, headers: headers, body: jsonEncode(body))
                .timeout(const Duration(seconds: 60))
            : await http.get(uri, headers: headers).timeout(
                const Duration(seconds: 30));
      }
    }
    lastPullStatusCode = res.statusCode;
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw StateError('Cloud HTTP ${res.statusCode}');
    }
    final text = utf8.decode(res.bodyBytes).trim();
    if (text.isEmpty || text == 'null') return null;
    return jsonDecode(text) as Map<String, dynamic>;
  }

  // ==================== الجدولة الجديدة (3.70) ====================

  /// هل حان موعد النسخ المجدول؟ off ⇒ أبداً. every2h ⇒ كل ساعتين من آخر
  /// تشغيل. daily ⇒ بعد مرور وقت اليوم المحدد (HH:mm) دون تشغيل لاحق له.
  static Future<bool> scheduledDue(Repo repo) async {
    final st = await repo.settings();
    final mode = st[kModeKey] ?? 'off';
    if (mode != 'every2h' && mode != 'daily') return false;
    final last = DateTime.tryParse(st[kLastScheduledKey] ?? '');
    final now = DateTime.now();
    if (mode == 'every2h') {
      return last == null || now.difference(last) >= const Duration(hours: 2);
    }
    final parts = (st[kTimeKey] ?? '02:00').split(':');
    final hh = int.tryParse(parts.isNotEmpty ? parts[0].trim() : '') ?? 2;
    final mm = int.tryParse(parts.length > 1 ? parts[1].trim() : '') ?? 0;
    final today = DateTime(now.year, now.month, now.day, hh, mm);
    final dueAt = now.isBefore(today)
        ? today.subtract(const Duration(days: 1))
        : today;
    return last == null || last.isBefore(dueAt);
  }

  /// اسم لقطة القاعدة حسب العقد: backup_{store_id}_{timestamp}.db
  static String snapshotName(String storeId, DateTime ts) {
    String two(int v) => v.toString().padLeft(2, '0');
    final stamp = '${ts.year}${two(ts.month)}${two(ts.day)}'
        '-${two(ts.hour)}${two(ts.minute)}${two(ts.second)}';
    final safe = storeId.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');
    return 'backup_${safe}_$stamp.db';
  }

  /// لقطة SQLite آمنة: استخراج عبر VACUUM INTO (أو تفريغ WAL ونسخ الملف) إلى مجلد
  /// النسخ. يعيد المسار عند النجاح، وnull للقواعد في الذاكرة (اختبارات)
  /// أو عند أي فشل — لا يرمي استثناءات أبداً.
  static Future<String?> takeLocalSnapshot(Repo repo) async {
    try {
      final db = await repo.database;
      final path = db.path;
      if (path.isEmpty || path == ':memory:' || path.contains('in_memory')) {
        return null;
      }
      final src = File(path);
      if (!await src.exists()) return null;
      final dir = await BackupEngine.backupsDirectory(
        workspaceId: repo.requireWorkspaceId,
        kind: 'auto',
      );
      final dest =
          '${dir.path}${Platform.pathSeparator}${snapshotName(repo.requireWorkspaceId, DateTime.now())}';
      var vacuumed = false;
      try {
        final escaped = dest.replaceAll("'", "''");
        await db.execute("VACUUM INTO '$escaped'");
        vacuumed = await File(dest).exists();
      } catch (_) {
        vacuumed = false;
      }
      if (!vacuumed) {
        try {
          await db.rawQuery('PRAGMA wal_checkpoint(FULL)');
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('auto_backup.L320', e, stackTrace: st);
        }
        await src.copy(dest);
      }
      // تدوير فوري بعد كل لقطة: نُبقي أحدث 5 نسخ تلقائية لكل منشأة.
      await _pruneLocalBackups(dir);
      return dest;
    } catch (_) {
      return null;
    }
  }

  /// تدوير النسخ المحلية التلقائية: يُبقي أحدث 5 ملفات لكل نمط داخل مجلد المنشأة.
  static Future<void> _pruneLocalBackups(Directory dir) async {
    try {
      const keepPerPattern = 5;
      const patterns = ['backup_', 'Almohaseb_Auto_', 'MyAccounts_Auto_'];
      final entities = await dir.list().toList();
      for (final pattern in patterns) {
        final files = <File>[];
        for (final e in entities) {
          if (e is! File) continue;
          final name = e.uri.pathSegments.last.toLowerCase();
          if (name.startsWith(pattern.toLowerCase()) &&
              (name.endsWith('.db') || name.endsWith('.nexora'))) {
            files.add(e);
          }
        }
        if (files.length <= keepPerPattern) continue;
        final withTimes = <MapEntry<File, DateTime>>[];
        for (final f in files) {
          try {
            withTimes.add(MapEntry(f, await f.lastModified()));
          } catch (e, st) {
            DiagnosticLogger.instance.recordError('auto_backup.L352', e, stackTrace: st);
          }
        }
        withTimes.sort((a, b) => b.value.compareTo(a.value));
        for (final entry in withTimes.skip(keepPerPattern)) {
          try {
            await entry.key.delete();
          } catch (e, st) {
            DiagnosticLogger.instance.recordError('auto_backup.L358', e, stackTrace: st);
          }
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('auto_backup.L361', e, stackTrace: st);
    }
  }

  /// (دفعة التدقيق) تنظيف حزم Auto المؤقتة القديمة بعد رفعها إلى Drive —
  /// يُبقي أحدث 10 أيضاً؛ الحزمة التي رفعت للتو هي الأحدث فلا تُمس.
  static Future<void> _pruneTempAutoPackages() async {
    try {
      Directory tmp;
      try {
        tmp = await getTemporaryDirectory();
      } catch (_) {
        tmp = Directory.systemTemp;
      }
      const keep = 10;
      final files = <File>[];
      await for (final e in tmp.list()) {
        if (e is! File) continue;
        final name = e.uri.pathSegments.last.toLowerCase();
        if (name.startsWith('myaccounts_auto_') && name.endsWith('.nexora')) {
          files.add(e);
        }
      }
      if (files.length <= keep) return;
      final withTimes = <MapEntry<File, DateTime>>[];
      for (final f in files) {
        try {
          withTimes.add(MapEntry(f, await f.lastModified()));
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('auto_backup.L388', e, stackTrace: st);
        }
      }
      withTimes.sort((a, b) => b.value.compareTo(a.value));
      for (final entry in withTimes.skip(keep)) {
        try {
          await entry.key.delete();
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('auto_backup.L394', e, stackTrace: st);
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('auto_backup.L396', e, stackTrace: st);
    }
  }

  /// دورة نسخ مجدولة كاملة: لقطة/حزمة محلية معزولة (بحد أقصى 5) + حزمة (.nexora) إلى Drive.
  static Future<void> runScheduled(Repo repo) async {
    if (!await repo.canAccessBackupAndRestore()) return;
    final st = await repo.settings();
    // [R3-M03] احترام إيقاف النسخ الاحتياطي التلقائي عند المدخل، وتجنب تكرار VACUUM INTO مرتين.
    if ((st[kModeKey] ?? 'off') == 'off') return;
    final wsId = await repo.activeWorkspaceId();
    final storeName = (st['businessName'] ?? '').trim();
    File? autoPkg;
    try {
      autoPkg = await BackupEngine.saveScopedLocalBackup(repo, isAuto: true);
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('auto_backup.L410', e, stackTrace: st);
    }
    final file = autoPkg ?? await takeLocalSnapshot(repo);
    if ((file != null || autoPkg != null) && (st[kDriveKey] ?? '1') == '1') {
      try {
        final svc = GoogleDriveService.instance;
        if (await svc.restoreSession() != null) {
          final pkg = autoPkg ??
              await BackupEngine.createNexoraPackage(
                repo,
                isAuto: true,
              );
          await svc.uploadLatest(
            pkg,
            auto: true,
            workspaceId: wsId,
            storeName: storeName,
          );
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('auto_backup.L428', e, stackTrace: st);
      }
      await _pruneTempAutoPackages();
    }
    final nowIso = DateTime.now().toIso8601String();
    await repo.setSetting(kLastScheduledKey, nowIso);
    await repo.setSetting(kLastLocalNexoraKey, nowIso);
  }

  /// فحص دوري خفيف عند تشغيل التطبيق أو العودة من الخلفية:
  /// يأخذ نسخة تلقائية محلية `.nexora` للمنشأة النشطة كل 24 ساعة (بحد أقصى 5 نسخ).
  static Future<void> scheduleLocalAutoBackupIfDue(Repo repo) async {
    try {
      if (!await repo.canAccessBackupAndRestore()) return;
      final st = await repo.settings();
      if ((st[kModeKey] ?? '') == 'off') return;
      final last = DateTime.tryParse(st[kLastLocalNexoraKey] ?? '');
      if (last != null &&
          DateTime.now().difference(last) < localAutoBackupInterval) {
        return;
      }
      final wsId = await repo.activeWorkspaceId();
      final storeName = (st['businessName'] ?? '').trim();
      final pkg = await BackupEngine.saveScopedLocalBackup(repo, isAuto: true);
      await repo.setSetting(
        kLastLocalNexoraKey,
        DateTime.now().toIso8601String(),
      );
      if ((st[kDriveKey] ?? '1') == '1') {
        try {
          final svc = GoogleDriveService.instance;
          if (await svc.restoreSession() != null) {
            await svc.uploadLatest(
              pkg,
              auto: true,
              workspaceId: wsId,
              storeName: storeName,
            );
          }
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('auto_backup.L466', e, stackTrace: st);
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('auto_backup.L468', e, stackTrace: st);
    }
  }

  /// المدخل الموحّد للمحرك: يشغّل الجدول المحلي/Drive إن حان،
  /// مع إيقاف رفع اللقطة الكاملة الصامتة إلى Firebase RTDB (No Full Dumps).
  static Future<void> maybeRun(Repo repo) async {
    try {
      if (await scheduledDue(repo)) {
        await runScheduled(repo);
        return;
      }
      await scheduleLocalAutoBackupIfDue(repo);
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('auto_backup.L480', e, stackTrace: st);
    }
  }
}
