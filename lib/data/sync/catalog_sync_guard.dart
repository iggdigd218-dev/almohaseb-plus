// (2026-09-28) حارس تطابق الكتالوج (حسابات، أصناف، أقسام) عبر كافة الأجهزة.
//
// يضمن التحقق الدوري الصارم من تطابق الحسابات والأصناف والأقسام بين جميع الأجهزة
// المرتبطة بمساحة العمل، وإظهار تحذير صريح وبارز في مؤشر المزامنة عند أي تفاوت.
import '../../core/workspace_mode.dart';
import 'dart:convert';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:sqflite/sqflite.dart';

import '../../core/app_version.dart';
import '../../core/database.dart';
import '../../core/diagnostic_logger.dart';
import '../../core/models.dart';
import '../repository.dart';
import 'apply_remote.dart';
import 'cloud_firebase_transport.dart';
import 'cloud_join.dart';
import 'cloud_write_guard.dart';
import 'hydration_progress.dart';
import 'conflict_resolver.dart';
import 'firebase_auth_service.dart';
import 'snapshot_apply.dart';
import 'unified_snapshot_reader.dart';
import 'sync_activity.dart';
import 'sync_diagnostics.dart';

/// بصمة ملخصة دقيقة للكتالوج (حسابات، أصناف، أقسام، فئات).
class CatalogDigest {
  final int accountsCount;
  final int itemsCount;
  final int sectionsCount;
  final int categoriesCount;
  final String hash;
  final DateTime updatedAt;

  const CatalogDigest({
    required this.accountsCount,
    required this.itemsCount,
    required this.sectionsCount,
    required this.categoriesCount,
    required this.hash,
    required this.updatedAt,
  });

  Map<String, dynamic> toMap() => {
        'accounts': accountsCount,
        'items': itemsCount,
        'sections': sectionsCount,
        'categories': categoriesCount,
        'hash': hash,
        'updated_at': updatedAt.toIso8601String(),
      };

  factory CatalogDigest.fromMap(Map<dynamic, dynamic> m) => CatalogDigest(
        accountsCount: ((m['accounts'] ?? 0) as num).toInt(),
        itemsCount: ((m['items'] ?? 0) as num).toInt(),
        sectionsCount: ((m['sections'] ?? 0) as num).toInt(),
        categoriesCount: ((m['categories'] ?? 0) as num).toInt(),
        hash: '${m['hash'] ?? ''}',
        updatedAt: DateTime.tryParse('${m['updated_at'] ?? ''}') ??
            DateTime.now(),
      );

  bool matches(CatalogDigest other) =>
      accountsCount == other.accountsCount &&
      itemsCount == other.itemsCount &&
      sectionsCount == other.sectionsCount &&
      categoriesCount == other.categoriesCount &&
      hash == other.hash;

  List<String> diff(CatalogDigest other) {
    final d = <String>[];
    if (itemsCount != other.itemsCount) {
      d.add('الأصناف (محلي: $itemsCount | طرف آخر: ${other.itemsCount})');
    }
    if (accountsCount != other.accountsCount) {
      d.add('الحسابات (محلي: $accountsCount | طرف آخر: ${other.accountsCount})');
    }
    if (sectionsCount != other.sectionsCount) {
      d.add('الأقسام (محلي: $sectionsCount | طرف آخر: ${other.sectionsCount})');
    }
    if (categoriesCount != other.categoriesCount) {
      d.add('الفئات (محلي: $categoriesCount | طرف آخر: ${other.categoriesCount})');
    }
    if (d.isEmpty && hash != other.hash) {
      d.add('تفاوت في بيانات الكتالوج');
    }
    return d;
  }
}

class CatalogSyncGuard {
  CatalogSyncGuard._();

  /// حساب البصمة المحلية الحتمية لقاعدة البيانات (باستبعاد المحذوف قطعياً).
  static Future<CatalogDigest> computeLocalDigest(Repo repo) async {
    final db = await repo.database;
    await ApplyRemoteOp.healCorruptedItemCatalog(db);

    // 1. الحسابات النشطة غير المحذوفة
    final accRows = await db.query(
      'accounts',
      columns: ['id', 'name'],
      where: "archived = 0 AND (deleted_at IS NULL OR TRIM(deleted_at) = '')",
      orderBy: 'id ASC',
    );

    // 2. الأصناف النشطة غير المحذوفة
    final rawItemRows = await db.query(
      'items',
      columns: ['id', 'name', 'sku'],
      where:
          "(is_deleted = 0 OR is_deleted IS NULL) AND (deleted_at IS NULL OR TRIM(deleted_at) = '' OR TRIM(deleted_at) = 'null')",
      orderBy: 'id ASC',
    );
    final itemRows = rawItemRows
        .where((r) => !isKnownAutoSplitItemId((r['id'] as num?)?.toInt() ?? 0))
        .toList();

    // 3. الأقسام النشطة
    final secRows = await db.query(
      'sections',
      columns: ['id', 'name'],
      where: "(deleted_at IS NULL OR TRIM(deleted_at) = '')",
      orderBy: 'id ASC',
    );

    // 4. الفئات النشطة
    final catRows = await db.query(
      'item_categories',
      columns: ['id', 'name'],
      where: "(deleted_at IS NULL OR TRIM(deleted_at) = '')",
      orderBy: 'id ASC',
    );

    final sb = StringBuffer();
    for (final r in accRows) {
      sb.write('A:${r['id']}:${r['name']};');
    }
    for (final r in itemRows) {
      sb.write('I:${r['id']}:${r['name']}:${r['sku']};');
    }
    for (final r in secRows) {
      sb.write('S:${r['id']}:${r['name']};');
    }
    for (final r in catRows) {
      sb.write('C:${r['id']}:${r['name']};');
    }

    final bytes = utf8.encode(sb.toString());
    final digest = sha256.convert(bytes).toString();

    return CatalogDigest(
      accountsCount: accRows.length,
      itemsCount: itemRows.length,
      sectionsCount: secRows.length,
      categoriesCount: catRows.length,
      hash: digest,
      updatedAt: DateTime.now(),
    );
  }

  /// (دفعة التدقيق) تذكّر آخر لقطة منشورة: بصمة بياناتها + وقت آخر رفع —
  /// يمنع إعادة رفع snapshot.json الضخم في كل دورة تحقق دون تغيير فعلي.
  static String? _lastSnapshotHash;
  static int _lastSnapshotPublishMs = 0;

  /// أدنى فاصل زمني بين رفعين متتاليين للقطة (خنق إرسال).
  /// فصل اللقطات لتقليص الباندويث مع الحفاظ التام على سلامة المحاسبة:
  /// 1) `/catalog_snapshot.json`: كتالوج خفيف فقط (كل 30 دقيقة عند التغيير) لترميم العناصر المؤقتة.
  /// 2) `/snapshot.json`: لقطة محاسبية كاملة شاملة جداول ERP (كل 6 ساعات عند التغيير فقط)
  ///    وتُستعمل للانضمام الاحتياطي ولإتاحة ضغط `/operations` بأمان دون فقدان أي فاتورة أو قيد.
  static String? _lastCatalogSnapshotHash;
  static int _lastCatalogSnapshotPublishMs = 0;
  static const int _catalogSnapshotPublishGapMs = 30 * 60 * 1000;
  static const int _fullSnapshotPublishGapMs = 6 * 60 * 60 * 1000;
  static final Map<String, int> _lastHealCheckMsByWs = {};
  static const int _healIdleCooldownMs = 10 * 60 * 1000;
  static final Map<String, String> _lastPublishedDigestByWs = {};
  static final Map<String, int> _lastRemoteDigestCheckMsByWs = {};
  static const Duration _remoteDigestCheckCooldown = Duration(minutes: 60);

  /// يفرّغ ذاكرة تخزين بصمات الكتالوج لأغراض الاختبارات فقط.
  @visibleForTesting
  static void clearDigestCacheForTesting() {
    _lastPublishedDigestByWs.clear();
    _lastRemoteDigestCheckMsByWs.clear();
  }

  /// التحقق السحابي الشامل ونشر البصمة ومطابقة الأجهزة الأخرى.
  static Future<void> verifyAndPublish({
    required Repo repo,
    required CloudFirebaseTransport transport,
  }) async {
    try {
      final mode = await repo.workspaceMode();
      if (mode == 'standalone') {
        SyncDiagnostics.instance.setCatalogMismatch(false);
        return;
      }

      var local = await computeLocalDigest(repo);
      final ourId = repo.requireDeviceId;
      final backendUrl = transport.backendUrl;
      final ws = transport.workspaceId;
      final localSig =
          '${local.accountsCount}:${local.itemsCount}:${local.sectionsCount}:${local.categoriesCount}:${local.hash}';
      final nowCheckMs = DateTime.now().millisecondsSinceEpoch;
      final dbForBuild = await repo.database;
      var buildUpgraded = false;
      try {
        final bRows = await dbForBuild.query(
          'sync_meta',
          columns: const ['value'],
          where: "key = 'catalog_guard_last_build'",
          limit: 1,
        );
        final prevBuild = bRows.isNotEmpty
            ? (int.tryParse('${bRows.first['value'] ?? ''}'.trim()) ?? 0)
            : 0;
        if (prevBuild != kAppBuild) {
          buildUpgraded = true;
          _lastPublishedDigestByWs.remove(ws);
          _lastRemoteDigestCheckMsByWs.remove(ws);
          await dbForBuild.insert(
            'sync_meta',
            {'key': 'catalog_guard_last_build', 'value': '$kAppBuild'},
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError(
          'catalog_sync_guard.build_check',
          e,
          stackTrace: st,
        );
      }
      final digestChanged =
          buildUpgraded || localSig != _lastPublishedDigestByWs[ws];
      final lastRemoteCheckMs = _lastRemoteDigestCheckMsByWs[ws] ?? 0;
      final remoteCheckDue = buildUpgraded ||
          digestChanged ||
          lastRemoteCheckMs == 0 ||
          (nowCheckMs - lastRemoteCheckMs) >=
              _remoteDigestCheckCooldown.inMilliseconds;

      if (!digestChanged && !remoteCheckDue) {
        return;
      }

      final root =
          '${backendUrl.replaceAll(RegExp(r'/+$'), '')}/workspaces/${Uri.encodeComponent(ws)}';
      final token = await FirebaseAuthRest.cloudIdToken();

      // 1. نشر البصمة المحلية إلى السحابة (فقط عند أول تشغيل أو تغيّر البصمة فعلياً)
      final putUri = Uri.parse(
              '$root/catalog_digest/${Uri.encodeComponent(ourId)}.json')
          .replace(queryParameters: token != null ? {'auth': token} : null);
      if (digestChanged) {
        try {
          final putRes = await http
              .put(
                putUri,
                body: jsonEncode(local.toMap()),
                headers: {'Content-Type': 'application/json'},
              )
              .timeout(const Duration(seconds: 5));
          if (putRes.statusCode >= 200 && putRes.statusCode < 300) {
            _lastPublishedDigestByWs[ws] = localSig;
          }
        } catch (e, st) {
          DiagnosticLogger.instance.recordError(
            'catalog_sync_guard.put_digest',
            e,
            stackTrace: st,
          );
          debugPrint('CatalogSyncGuard: failed to put digest: $e');
        }
      }

      // 2. قراءة بصمات أجهزة المنشأة الأخرى (تُتخطى قبل 60 دقيقة عند ثبات البصمة المحلية)
      if (!remoteCheckDue) {
        return;
      }
      final getUri = Uri.parse('$root/catalog_digest.json')
          .replace(queryParameters: token != null ? {'auth': token} : null);
      Map<String, dynamic>? allDigests;
      try {
        final res =
            await http.get(getUri).timeout(const Duration(seconds: 5));
        if (res.statusCode == 200) {
          _lastRemoteDigestCheckMsByWs[ws] = nowCheckMs;
          if (res.body.trim().isNotEmpty && res.body.trim() != 'null') {
            final decoded = jsonDecode(res.body);
            if (decoded is Map) {
              allDigests = Map<String, dynamic>.from(decoded);
            }
          }
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError(
          'catalog_sync_guard.get_digests',
          e,
          stackTrace: st,
        );
        debugPrint('CatalogSyncGuard: failed to get digests: $e');
      }

      if (allDigests == null || allDigests.isEmpty) {
        SyncDiagnostics.instance.setCatalogMismatch(false);
        return;
      }

      // (2026-09-28) قاعدة سيادية صارمة:
      // جهاز المدير هو المصدر المعتمد والأصيل لكافة بيانات المنشأة —
      // غياب أي عضو لفترة طويلة أو قصيرة لا يُعد مشكلة ولا يُظهر أي تحذير إطلاقاً.
      final isOwner = await repo.isWorkspaceOwner();
      if (isOwner) {
        SyncDiagnostics.instance.setCatalogMismatch(false);
        // تنظيف عقد /catalog_digest الميتة للأجهزة المطرودة/غير الموجودة في /roster النشط
        var allRosterSupportsGzip = false;
        try {
          final rosterUri = Uri.parse('$root/roster.json')
              .replace(queryParameters: token != null ? {'auth': token} : null);
          final rRes =
              await http.get(rosterUri).timeout(const Duration(seconds: 6));
          if (rRes.statusCode == 200 &&
              rRes.body.trim().isNotEmpty &&
              rRes.body.trim() != 'null') {
            final decodedRoster = jsonDecode(rRes.body);
            if (decodedRoster is Map) {
              final activeDevIds = <String>{ourId};
              var allSupport = true;
              var sawPeer = false;
              for (final entry in decodedRoster.entries) {
                final v = entry.value;
                if (v is! Map) continue;
                final revoked = '${v['revoked_at'] ?? v['expelled_at'] ?? ''}'.trim();
                final status = '${v['status'] ?? 'active'}'.trim().toLowerCase();
                if (revoked.isNotEmpty ||
                    status == 'revoked' ||
                    status == 'expelled' ||
                    status == 'removed') {
                  continue;
                }
                final did = '${entry.key}'.trim();
                if (did.isNotEmpty) activeDevIds.add(did);
                if (did != ourId) {
                  sawPeer = true;
                  final rawVer =
                      '${v['installed_version'] ?? v['app_version'] ?? v['appVersion'] ?? ''}';
                  final plusIdx = rawVer.indexOf('+');
                  final build = plusIdx >= 0
                      ? (int.tryParse(rawVer.substring(plusIdx + 1).trim()) ?? 0)
                      : ((v['appBuild'] as num?)?.toInt() ?? 0);
                  if (build < 418) allSupport = false;
                }
              }
              allRosterSupportsGzip = sawPeer && allSupport;
              // حذف عقد catalog_digest للأجهزة غير النشطة
              for (final deadDevId in allDigests.keys.toList()) {
                final cleanId = deadDevId.trim();
                if (cleanId.isEmpty || activeDevIds.contains(cleanId)) continue;
                try {
                  final delUri = Uri.parse(
                    '$root/catalog_digest/${Uri.encodeComponent(cleanId)}.json',
                  ).replace(
                    queryParameters: token != null ? {'auth': token} : null,
                  );
                  await http.delete(delUri).timeout(const Duration(seconds: 5));
                } catch (e, st) {
                  DiagnosticLogger.instance.recordError(
                    'catalog_sync_guard.prune_digest',
                    e,
                    stackTrace: st,
                  );
                }
              }
            }
          }
        } catch (e, st) {
          DiagnosticLogger.instance.recordError(
            'catalog_sync_guard.roster_digest_check',
            e,
            stackTrace: st,
          );
        }
        // نشر لقطة محدثة للكتالوج والحسابات ليتمكن الأعضاء من معالجة أي حسابات أو أصناف مؤقتة
        try {
          // (تصويب معماري) فحص الفاصل الزمني قبل البناء: بناء اللقطة يقرأ
          // 17 جدولاً ويرمز مصغرات الصور في الذاكرة — لا معنى لأيٍّ منه
          // إن لم يحن موعد الرفع بعد. الفاصل إذن يخنق خط البناء+الرفع
          // معاً، والبصمة (على «بيانات» اللقطة لا غلافها) تمنع الرفع
          // العبثي عند غياب التغيير الفعلي.
          final nowMs = DateTime.now().millisecondsSinceEpoch;
          // 1) لقطة الكتالوج الخفيفة (/catalog_snapshot.json) — كل 30 دقيقة عند تغيير الكتالوج فقط.
          if (nowMs - _lastCatalogSnapshotPublishMs >=
              _catalogSnapshotPublishGapMs) {
            final catSnap = await CloudJoin.buildCatalogSnapshot(repo);
            final catHash =
                sha256.convert(utf8.encode(jsonEncode(catSnap))).toString();
            if (catHash != _lastCatalogSnapshotHash) {
              final catPayload = {
                'schemaVersion': AppDatabase.schemaVersion,
                'kind': 'catalog_only',
                'createdAt': DateTime.now().toIso8601String(),
                'hostDeviceId': ourId,
                'serverWatermarkMs': {'.sv': 'timestamp'},
                'checksum': SnapshotApply.computeSnapshotChecksum(catSnap),
                'counts': SnapshotApply.computeTableCounts(catSnap),
                'data': catSnap,
              };
              final catRes = await http
                  .put(
                    Uri.parse('$root/catalog_snapshot.json').replace(
                        queryParameters:
                            token != null ? {'auth': token} : null),
                    body: jsonEncode(catPayload),
                    headers: {'Content-Type': 'application/json'},
                  )
                  .timeout(const Duration(seconds: 10));
              if (catRes.statusCode >= 200 && catRes.statusCode < 300) {
                _lastCatalogSnapshotHash = catHash;
              }
            }
            _lastCatalogSnapshotPublishMs = nowMs;
          }
          // 2) اللقطة المحاسبية الكاملة (/snapshot.json) — كل 6 ساعات عند التغيير فقط،
          //    وعند نجاح رفعها يُحدَّث snapshotThroughTs بأمان لضغط العمليات القديمة لاحقاً.
          if (nowMs - _lastSnapshotPublishMs >= _fullSnapshotPublishGapMs) {
            final snap = await CloudJoin.buildWorkspaceSnapshot(
              repo,
              includeMediaThumbs: false,
              includeChatHistory: false,
            );
            final snapHash =
                sha256.convert(utf8.encode(jsonEncode(snap))).toString();
            if (snapHash != _lastSnapshotHash) {
              // حارس ذري ضد الكتابة العكسية: قراءة أعداد اللقطة السحابية الحالية قبل أي استبدال.
              final localCounts = CloudDatasetCounts.fromDataMap(snap);
              var allowSnapshotPublish = true;
              try {
                Map<Object?, Object?>? remoteCountsMap;
                for (final countsPath in const [
                  'snapshot_gz/counts.json',
                  'snapshot/counts.json',
                ]) {
                  final remoteCountsRes = await http
                      .get(
                        Uri.parse('$root/$countsPath').replace(
                          queryParameters:
                              token != null ? {'auth': token} : null,
                        ),
                      )
                      .timeout(const Duration(seconds: 8));
                  if (remoteCountsRes.statusCode == 401 ||
                      remoteCountsRes.statusCode == 403) {
                    allowSnapshotPublish = false;
                    break;
                  }
                  if (remoteCountsRes.statusCode == 200) {
                    final rawBody = remoteCountsRes.body.trim();
                    if (rawBody.isNotEmpty && rawBody != 'null') {
                      final decoded = jsonDecode(rawBody);
                      if (decoded is Map) {
                        remoteCountsMap = Map<Object?, Object?>.from(decoded);
                        break;
                      }
                    }
                  }
                }
                if (allowSnapshotPublish && remoteCountsMap != null) {
                  final remoteCounts =
                      CloudDatasetCounts.fromCountsMap(remoteCountsMap);
                  final isHydrated =
                      await HydrationStateStore.isWriteSafeHydrated(
                    repo,
                    workspaceId: ws,
                    localCoreRecords: localCounts.coreRecords,
                    localCurrencies: localCounts.currencies,
                  );
                  final stSnap = await repo.settings();
                  final isOwnerAuth = FirebaseAuthRest.hasAccountSession ||
                      FirebaseAuthRest.hasValidToken ||
                      (stSnap['account.email'] ?? '').trim().isNotEmpty;
                  final isGuestOrLocalOnly =
                      isLocalStandaloneAccountType(stSnap['account.type']);
                  final decision = CloudWriteGuard.evaluateOverwriteGuard(
                    local: localCounts,
                    remote: remoteCounts,
                    isGuestOrStandalone: isGuestOrLocalOnly,
                    isOwnerAuthenticated: isOwnerAuth,
                    isHydratedVerified: isHydrated,
                  );
                  if (!decision.allowed) {
                    allowSnapshotPublish = false;
                    DiagnosticLogger.instance.recordError(
                      'catalog_sync_guard.blocked.${decision.reasonCode}',
                      StateError(decision.message),
                    );
                  }
                }
              } catch (e, st) {
                DiagnosticLogger.instance.recordError(
                  'catalog_sync_guard.guard_check',
                  e,
                  stackTrace: st,
                );
              }
              if (!allowSnapshotPublish) {
                _lastSnapshotPublishMs = nowMs;
                return;
              }
              final createdIso = DateTime.now().toIso8601String();
              var verifiedWatermarkMs = nowMs;
              var publishedOk = false;
              // إذا كانت جميع الأجهزة النشطة في /roster تدعم snapshot_gz (>= v418)،
              // نتخطى رفع /snapshot.json غير المضغوط لتوفير الباندويث وسعة RTDB.
              if (!allRosterSupportsGzip) {
                final snapPayload = {
                  'schemaVersion': AppDatabase.schemaVersion,
                  'kind': 'full_accounting',
                  'createdAt': createdIso,
                  'hostDeviceId': ourId,
                  'compacted_through_ts': nowMs,
                  'serverWatermarkMs': {'.sv': 'timestamp'},
                  'checksum': SnapshotApply.computeSnapshotChecksum(snap),
                  'counts': SnapshotApply.computeTableCounts(snap),
                  'data': snap,
                };
                final fullRes = await http
                    .put(
                      Uri.parse('$root/snapshot.json').replace(queryParameters:
                          token != null ? {'auth': token} : null),
                      body: jsonEncode(snapPayload),
                      headers: {'Content-Type': 'application/json'},
                    )
                    .timeout(const Duration(seconds: 25));
                if (fullRes.statusCode >= 200 && fullRes.statusCode < 300) {
                  publishedOk = true;
                  try {
                    final decoded = jsonDecode(fullRes.body);
                    if (decoded is Map) {
                      final wm =
                          CloudJoin.parseSyncMs(decoded['serverWatermarkMs']);
                      if (wm > 0) verifiedWatermarkMs = wm;
                    }
                  } catch (e, st) {
                    DiagnosticLogger.instance.recordError('catalog_sync_guard.L368', e, stackTrace: st);
                  }
                }
              }
              try {
                final gzPayload = await SnapshotApply.buildGzipEnvelopeAsync(
                  snap,
                  schemaVersion: AppDatabase.schemaVersion,
                  hostDeviceId: ourId,
                  compactedThroughTs: nowMs,
                  createdAt: createdIso,
                  serverWatermarkMs: verifiedWatermarkMs,
                );
                final gzRes = await http
                    .put(
                      Uri.parse('$root/snapshot_gz.json').replace(
                        queryParameters:
                            token != null ? {'auth': token} : null,
                      ),
                      body: jsonEncode(gzPayload),
                      headers: {'Content-Type': 'application/json'},
                    )
                    .timeout(const Duration(seconds: 25));
                if (gzRes.statusCode >= 200 && gzRes.statusCode < 300) {
                  publishedOk = true;
                }
              } catch (e, st) {
                DiagnosticLogger.instance.recordError('catalog_sync_guard.L390', e, stackTrace: st);
              }
              if (publishedOk) {
                _lastSnapshotHash = snapHash;
                try {
                  final db = await repo.database;
                  await db.insert(
                    'sync_meta',
                    {
                      'key': 'snapshotThroughTs:$ws',
                      'value': '$verifiedWatermarkMs',
                    },
                    conflictAlgorithm: ConflictAlgorithm.replace,
                  );
                } catch (e, st) {
                  DiagnosticLogger.instance.recordError('catalog_sync_guard.L401', e, stackTrace: st);
                }
              }
            }
            _lastSnapshotPublishMs = nowMs;
          }
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('catalog_sync_guard.L406', e, stackTrace: st);
        }
        return;
      }

      // ترميم أي حسابات أو أصناف مؤقتة (قيد المزامنة) لدى العضو
      try {
        final healedCount = await healStubEntities(
          repo: repo,
          backendUrl: backendUrl,
          workspaceId: ws,
        );
        if (healedCount > 0) {
          local = await computeLocalDigest(repo);
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('catalog_sync_guard.L420', e, stackTrace: st);
      }

      // أثناء المزامنة النشطة أو وجود عمليات في طابور الإرسال، لا يُرفع تحذير مؤقت
      final diagSnap = SyncDiagnostics.instance.snapshot;
      if (diagSnap.pulling || diagSnap.pushing || diagSnap.pendingCount > 0) {
        SyncDiagnostics.instance.setCatalogMismatch(false);
        return;
      }

      // 3. مقارنة بصمة هذا الجهاز العضو مع بصمة جهاز المدير المعتمدة فقط
      final db = await repo.database;
      final ownerDevRows = await db.query('devices',
          columns: ['id'], where: 'is_owner = 1', limit: 1);
      final managerDeviceId = ownerDevRows.isNotEmpty
          ? '${ownerDevRows.first['id']}'
          : (await repo.settings())['hostDeviceId'] ?? '';

      if (managerDeviceId.isEmpty || !allDigests.containsKey(managerDeviceId)) {
        SyncDiagnostics.instance.setCatalogMismatch(false);
        return;
      }

      final managerRaw = allDigests[managerDeviceId];
      if (managerRaw is! Map) {
        SyncDiagnostics.instance.setCatalogMismatch(false);
        return;
      }

      final managerDigest = CatalogDigest.fromMap(managerRaw);

      if (local.matches(managerDigest)) {
        SyncDiagnostics.instance.setCatalogMismatch(false);
        return;
      }

      bool hasMismatch = true;
      String? mismatchDetail;

      // (Delta-Sync + Snapshot Healing) معالجة ذكية حتى للأجهزة العائدة بعد غياب طويل (> 72 ساعة)
      try {
        final applied = await transport.pull(
          resolver: ConflictResolver(),
          forceFullSync: false,
        );
        final healedAfter = await healStubEntities(
          repo: repo,
          backendUrl: backendUrl,
          workspaceId: ws,
          forceCatalogCheck: true,
        );
        if (applied > 0 || healedAfter > 0) {
          final reconciled = await computeLocalDigest(repo);
          local = reconciled;
          // رفع البصمة المعالجة المحدثة
          await http.put(
            putUri,
            body: jsonEncode(local.toMap()),
            headers: {'Content-Type': 'application/json'},
          ).timeout(const Duration(seconds: 5));
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('catalog_sync_guard.L480', e, stackTrace: st);
      }

      // غياب تحديث بصمة المدير لأكثر من 3 أيام بعد محاولة الإصلاح لا يُظهر تحذيراً مزعجاً
      if (DateTime.now().difference(managerDigest.updatedAt).inHours > 72 &&
          local.matches(managerDigest)) {
        SyncDiagnostics.instance.setCatalogMismatch(false);
        return;
      }

      final diag = SyncDiagnostics.instance.snapshot;
      final isActivelyCatchingUp =
          diag.pushing || diag.pulling || diag.pendingCount > 0;

      if (local.matches(managerDigest)) {
        hasMismatch = false;
      } else if (isActivelyCatchingUp ||
          DateTime.now().difference(managerDigest.updatedAt).inHours > 72) {
        // العضو قيد استكمال رفع أو سحب عملياته المتراكمة — لا نطلق إنذاراً كاذباً
        hasMismatch = false;
      } else {
        final diffs = local.diff(managerDigest);
        mismatchDetail =
            'تفاوت مع المدير (${diffs.join('، ')}) — جارٍ استكمال المزامنة الذاتية...';
      }

      if (hasMismatch) {
        SyncDiagnostics.instance
            .setCatalogMismatch(true, details: mismatchDetail);
      } else {
        SyncDiagnostics.instance.setCatalogMismatch(false);
      }
    } catch (e) {
      debugPrint('CatalogSyncGuard: verifyAndPublish error: $e');
    }
  }



  static int _rowTimestampMs(Map<dynamic, dynamic> row, {int fallbackMs = 0}) {
    for (final raw in [row['updated_at'], row['deleted_at'], row['created_at']]) {
      final dt = safeParseNullableDateTime(raw);
      if (dt != null && dt.millisecondsSinceEpoch > 0) {
        return dt.millisecondsSinceEpoch;
      }
      final parsed = CloudJoin.parseSyncMs(raw);
      if (parsed > 0) return parsed;
    }
    return fallbackMs;
  }

  static bool _isDeletedValue(Object? deletedAt) {
    if (deletedAt == null) return false;
    final s = '$deletedAt'.trim().toLowerCase();
    return s.isNotEmpty && s != 'null';
  }

  /// تطبيق شواهد الحذف من `/deleted_items.json` على جدول `items` محلياً
  /// لكل شاهد ليس له تحديث محلي أحدث (`updated_at > deleted_at`).
  @visibleForTesting
  static Future<int> applyDeletedItemTombstones(
    DatabaseExecutor txn,
    Map<String, dynamic> tombstones, {
    Set<String> pendingKeys = const {},
  }) async {
    var applied = 0;
    final nowIso = DateTime.now().toIso8601String();
    for (final entry in tombstones.entries) {
      final v = entry.value;
      if (v is! Map) continue;
      final itemId = int.tryParse('${v['id'] ?? entry.key}'.trim()) ?? 0;
      if (itemId <= 0 || pendingKeys.contains('item:$itemId')) continue;
      final delRaw = '${v['deleted_at'] ?? ''}'.trim();
      final delMs = math.max(
        safeParseNullableDateTime(delRaw)?.millisecondsSinceEpoch ?? 0,
        CloudJoin.parseSyncMs(v['server_time'] ?? v['server_ts']),
      );
      final ex = await txn.query(
        'items',
        columns: const ['id', 'is_deleted', 'deleted_at', 'updated_at'],
        where: 'id = ?',
        whereArgs: [itemId],
        limit: 1,
      );
      if (ex.isEmpty) continue;
      final isLocalDel =
          ((ex.first['is_deleted'] as num?)?.toInt() ?? 0) == 1 ||
              _isDeletedValue(ex.first['deleted_at']);
      if (isLocalDel) continue;
      final localMs = _rowTimestampMs(ex.first);
      if (delMs > 0 && localMs > 0 && localMs > delMs) {
        continue; // تحديث/استعادة محلية أحدث من شاهد الحذف
      }
      final effectiveDelAt = _isDeletedValue(delRaw) ? delRaw : nowIso;
      applied += await txn.update(
        'items',
        {
          'is_deleted': 1,
          'is_active': 0,
          'deleted_at': effectiveDelAt,
        },
        where: 'id = ?',
        whereArgs: [itemId],
      );
    }
    return applied;
  }

  /// فحص وترميم أي حسابات أو أصناف مؤقتة (قيد المزامنة) أو مفقودة ناتجة عن وصول فواتير قبل أصل الحساب
  /// أو غياب الجهاز لأيام وتعرّض سجل العمليات للضغط الدوري (compacted_through_ts).
  /// يعمل حصرياً على أجهزة الأعضاء وبأولوية اللقطة الأحدث الموثّقة دون طمس التعديلات المحلية الأحدث أو إحياء المحذوفات.
  static Future<int> healStubEntities({
    required Repo repo,
    required String backendUrl,
    required String workspaceId,
    bool forceCatalogCheck = false,
  }) async {
    // حماية سيادية: المالك والوضع الفردي لا يستوردان أو يعدلان كتالوجاتهما من لقطات السحابة.
    final mode = await repo.workspaceMode();
    if (mode != 'member' || await repo.isWorkspaceOwner()) {
      return 0;
    }

    final db = await repo.database;
    final stubAccounts = await db.query(
      'accounts',
      columns: ['id', 'name'],
      where: "name LIKE 'حساب مؤقت%' OR name LIKE '%قيد المزامنة%'",
    );
    final stubItems = await db.query(
      'items',
      columns: ['id', 'name'],
      where: "name LIKE 'صنف مؤقت%'",
    );
    final stubSections = await db.query(
      'sections',
      columns: ['id', 'name'],
      where: "name LIKE 'قسم مؤقت%'",
    );
    final stubCategories = await db.query(
      'item_categories',
      columns: ['id', 'name'],
      where: "name LIKE 'تصنيف مؤقت%'",
    );

    final totalAccounts = Sqflite.firstIntValue(
          await db.rawQuery(
              "SELECT COUNT(*) FROM accounts WHERE (deleted_at IS NULL OR TRIM(deleted_at) = '')"),
        ) ??
        0;

    // فحص ما إذا كان الجهاز عائداً بعد غياب طويل وتم ضغط العمليات الأقدم من مؤشره الفعلي
    int localCursor = 0;
    int barrierMs = 0;
    int lastCheckedCompactedTs = 0;
    try {
      final curRows = await db.query(
        'sync_meta',
        where: 'key = ?',
        whereArgs: ['last_synced_cursor:$workspaceId'],
        limit: 1,
      );
      if (curRows.isNotEmpty) {
        localCursor = CloudJoin.parseSyncMs(curRows.first['value']);
      }
      final barRows = await db.query(
        'sync_meta',
        where: 'key = ?',
        whereArgs: ['atomic_sync_barrier:$workspaceId'],
        limit: 1,
      );
      if (barRows.isNotEmpty) {
        barrierMs = CloudJoin.parseSyncMs(barRows.first['value']);
      }
      final chkRows = await db.query(
        'sync_meta',
        where: 'key = ?',
        whereArgs: ['healedCompactedTs:$workspaceId'],
        limit: 1,
      );
      if (chkRows.isNotEmpty) {
        lastCheckedCompactedTs = CloudJoin.parseSyncMs(chkRows.first['value']);
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('catalog_sync_guard.L632', e, stackTrace: st);
    }

    final effectiveCursor = math.max(localCursor, barrierMs);

    final hasStubs = stubAccounts.isNotEmpty ||
        stubItems.isNotEmpty ||
        stubSections.isNotEmpty ||
        stubCategories.isNotEmpty;
    if (!forceCatalogCheck &&
        !hasStubs &&
        totalAccounts > 1 &&
        lastCheckedCompactedTs > 0) {
      return 0;
    }
    // تبريد لمنع تنزيل اللقطات كل 20 ثانية عند عدم وجود stubs فعلية (مثل عضو جديد أو حساب وحيد).
    final healNowMs = DateTime.now().millisecondsSinceEpoch;
    final lastHealAttempt = _lastHealCheckMsByWs[workspaceId] ?? 0;
    if (!forceCatalogCheck &&
        !hasStubs &&
        healNowMs - lastHealAttempt < _healIdleCooldownMs) {
      return 0;
    }
    _lastHealCheckMsByWs[workspaceId] = healNowMs;
    final root =
        '${backendUrl.replaceAll(RegExp(r'/+$'), '')}/workspaces/${Uri.encodeComponent(workspaceId)}';
    // سحب شواهد الحذف (/deleted_items.json) لتطهير الأصناف المحذوفة التي أُعيد إحياؤها خطأً.
    Map<String, dynamic>? deletedItemsMap;
    try {
      final delRec = await CloudJoin.getJson('$root/deleted_items.json');
      if (delRec != null && delRec.isNotEmpty) {
        deletedItemsMap = delRec;
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError(
        'catalog_sync_guard.get_deleted_items',
        e,
        stackTrace: st,
      );
    }

    // عند ترميم stubs أو رصد اختلاف بصمة، نفضّل `/catalog_snapshot.json` الخفيفة أولاً عبر البوابة الموحدة.
    UnifiedSnapshotCandidate? chosenCand;
    if (hasStubs || forceCatalogCheck) {
      chosenCand = await UnifiedSnapshotReader.fetchFirstValid(
        root,
        const ['catalog_snapshot.json'],
        fetchJson: CloudJoin.getJson,
        verifyIntegrity: false,
        diagnosticTag: 'catalog_sync_guard.catalog',
      );
    }
    if (chosenCand == null) {
      final pair = await UnifiedSnapshotReader.fetchWorkspaceSnapshotPair(
        root,
        fetchJson: CloudJoin.getJson,
        verifyIntegrity: false,
        diagnosticTag: 'catalog_sync_guard.snap',
      );
      chosenCand = UnifiedSnapshotReader.selectFresherPair(pair.join, pair.live);
    }
    chosenCand ??= await UnifiedSnapshotReader.fetchFirstValid(
      root,
      const ['backup.json'],
      fetchJson: CloudJoin.getJson,
      verifyIntegrity: false,
      diagnosticTag: 'catalog_sync_guard.backup',
    );

    if (chosenCand == null || chosenCand.data.isEmpty) return 0;
    try {
      UnifiedSnapshotReader.verifyCandidate(chosenCand);
    } catch (e) {
      debugPrint('CatalogSyncGuard: snapshot integrity failed: $e');
      return 0;
    }
    final Map<String, Object?> safeSnapData = chosenCand.data;
    final remoteCompactedTs = chosenCand.freshnessMs;
    final isCompactedGap = remoteCompactedTs > 0 &&
        (effectiveCursor == 0 || effectiveCursor < remoteCompactedTs) &&
        remoteCompactedTs > lastCheckedCompactedTs;

    if (!forceCatalogCheck &&
        !isCompactedGap &&
        stubAccounts.isEmpty &&
        stubItems.isEmpty &&
        stubSections.isEmpty &&
        stubCategories.isEmpty &&
        totalAccounts > 1) {
      if (remoteCompactedTs > 0 &&
          effectiveCursor >= remoteCompactedTs &&
          remoteCompactedTs > lastCheckedCompactedTs) {
        try {
          await db.insert(
            'sync_meta',
            {
              'key': 'healedCompactedTs:$workspaceId',
              'value': '$remoteCompactedTs',
            },
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('catalog_sync_guard.L758', e, stackTrace: st);
        }
      }
      return 0;
    }

    var healed = 0;
    final nowIso = DateTime.now().toIso8601String();

    await db.transaction((txn) async {
      // جمع الكيانات التي لها عمليات محلية معلقة حتى لا نطمس عملاً لم يُرفع بعد
      final pendingKeys = <String>{};
      try {
        final pendingRows = await txn.rawQuery('''
          SELECT o.entity_type, o.entity_id
          FROM operations o
          INNER JOIN sync_queue q ON q.operation_id = o.id
          WHERE q.status IN ('pending', 'syncing')
        ''');
        for (final r in pendingRows) {
          final et = '${r['entity_type'] ?? ''}'.trim();
          final eid = '${r['entity_id'] ?? ''}'.trim();
          if (et.isNotEmpty && eid.isNotEmpty) {
            pendingKeys.add('$et:$eid');
          }
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('catalog_sync_guard.L783', e, stackTrace: st);
      }

      // جمع عمليات الحذف النشطة (بعد آخر لقطة) لمنع إحياء أي سجل محذوف
      final postSnapDeletes = <String, int>{};
      try {
        List<Map<String, Object?>> delRows;
        try {
          delRows = await txn.query(
            'operations',
            columns: ['entity_type', 'entity_id', 'timestamp', 'server_time'],
            where:
                "COALESCE(is_pre_snapshot, 0) = 0 AND op_type IN ('delete', 'delete_')",
          );
        } on DatabaseException catch (e) {
          if ('$e'.contains('is_pre_snapshot')) {
            delRows = await txn.query(
              'operations',
              columns: ['entity_type', 'entity_id', 'timestamp', 'server_time'],
              where: "op_type IN ('delete', 'delete_')",
            );
          } else {
            rethrow;
          }
        }
        for (final r in delRows) {
          final et = '${r['entity_type'] ?? ''}'.trim();
          final eid = '${r['entity_id'] ?? ''}'.trim();
          if (et.isEmpty || eid.isEmpty) continue;
          final ms = math.max(
            CloudJoin.parseSyncMs(r['server_time']),
            safeParseNullableDateTime(r['timestamp'])?.millisecondsSinceEpoch ??
                0,
          );
          final key = '$et:$eid';
          final prev = postSnapDeletes[key] ?? 0;
          if (ms >= prev) postSnapDeletes[key] = ms;
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('catalog_sync_guard.L820', e, stackTrace: st);
      }

      bool wasDeletedAfter(String entityType, Object? id, int snapEntityMs) {
        final eid = '${id ?? ''}'.trim();
        if (eid.isEmpty) return false;
        final delMs = postSnapDeletes['$entityType:$eid'];
        if (delMs == null) return false;
        return snapEntityMs <= 0 || delMs == 0 || delMs >= snapEntityMs;
      }

      // 0. تطهير الأصناف المحذوفة حسب شواهد الحذف السحابية (/deleted_items.json)
      if (deletedItemsMap != null && deletedItemsMap.isNotEmpty) {
        healed += await applyDeletedItemTombstones(
          txn,
          deletedItemsMap,
          pendingKeys: pendingKeys,
        );
      }

      // 1. ترميم الأقسام
      if (safeSnapData['sections'] is List) {
        final secList = (safeSnapData['sections'] as List).whereType<Map>();
        final tableInfo = await txn.rawQuery('PRAGMA table_info(sections)');
        final validCols = {for (final col in tableInfo) col['name'] as String};
        for (final s in secList) {
          final sMap = <String, Object?>{};
          s.forEach((k, v) {
            if (validCols.contains(k.toString())) {
              sMap[k.toString()] = v as Object?;
            }
          });
          final sid = sMap['id'];
          if (sid == null || pendingKeys.contains('section:$sid')) continue;
          final rowSnapMs =
              _rowTimestampMs(sMap, fallbackMs: remoteCompactedTs);
          final isSnapDeleted = _isDeletedValue(sMap['deleted_at']);
          final ex = await txn.query('sections',
              where: 'id = ?', whereArgs: [sid], limit: 1);
          if (ex.isEmpty) {
            if (isSnapDeleted || wasDeletedAfter('section', sid, rowSnapMs)) {
              continue;
            }
            final ins = await txn.insert('sections', sMap,
                conflictAlgorithm: ConflictAlgorithm.ignore);
            if (ins > 0) healed++;
          } else {
            final curName = '${ex.first['name'] ?? ''}';
            final isStub = curName.contains('قسم مؤقت');
            final isLocalDeleted = _isDeletedValue(ex.first['deleted_at']);
            final localMs = _rowTimestampMs(ex.first);
            final localNewer =
                localMs > 0 && rowSnapMs > 0 && localMs >= rowSnapMs;
            if (!isLocalDeleted &&
                (isStub ||
                    (forceCatalogCheck &&
                        !isSnapDeleted &&
                        !localNewer &&
                        curName != '${sMap['name'] ?? ''}'))) {
              final patchMap = Map<String, Object?>.from(sMap);
              if (!isStub) {
                patchMap.remove('deleted_at');
              }
              await txn.update('sections', patchMap,
                  where: 'id = ?', whereArgs: [sid]);
              healed++;
            }
          }
        }
      }

      // 2. ترميم الفئات
      if (safeSnapData['item_categories'] is List) {
        final catList =
            (safeSnapData['item_categories'] as List).whereType<Map>();
        final tableInfo =
            await txn.rawQuery('PRAGMA table_info(item_categories)');
        final validCols = {for (final col in tableInfo) col['name'] as String};
        for (final c in catList) {
          final cMap = <String, Object?>{};
          c.forEach((k, v) {
            if (validCols.contains(k.toString())) {
              cMap[k.toString()] = v as Object?;
            }
          });
          final cid = cMap['id'];
          if (cid == null || pendingKeys.contains('itemCategory:$cid')) {
            continue;
          }
          final rowSnapMs =
              _rowTimestampMs(cMap, fallbackMs: remoteCompactedTs);
          final isSnapDeleted = _isDeletedValue(cMap['deleted_at']);
          final ex = await txn.query('item_categories',
              where: 'id = ?', whereArgs: [cid], limit: 1);
          if (ex.isEmpty) {
            if (isSnapDeleted ||
                wasDeletedAfter('itemCategory', cid, rowSnapMs)) {
              continue;
            }
            final ins = await txn.insert('item_categories', cMap,
                conflictAlgorithm: ConflictAlgorithm.ignore);
            if (ins > 0) healed++;
          } else {
            final curName = '${ex.first['name'] ?? ''}';
            final isStub = curName.contains('تصنيف مؤقت');
            final isLocalDeleted = _isDeletedValue(ex.first['deleted_at']);
            final localMs = _rowTimestampMs(ex.first);
            final localNewer =
                localMs > 0 && rowSnapMs > 0 && localMs >= rowSnapMs;
            if (!isLocalDeleted &&
                (isStub ||
                    (forceCatalogCheck &&
                        !isSnapDeleted &&
                        !localNewer &&
                        curName != '${cMap['name'] ?? ''}'))) {
              final patchMap = Map<String, Object?>.from(cMap);
              if (!isStub) {
                patchMap.remove('deleted_at');
              }
              await txn.update('item_categories', patchMap,
                  where: 'id = ?', whereArgs: [cid]);
              healed++;
            }
          }
        }
      }

      // 3. ترميم الحسابات والعملاء
      if (safeSnapData['accounts'] is List) {
        final accList = (safeSnapData['accounts'] as List).whereType<Map>();
        final tableInfo = await txn.rawQuery('PRAGMA table_info(accounts)');
        final validCols = {for (final col in tableInfo) col['name'] as String};

        for (final a in accList) {
          final aMap = <String, Object?>{};
          a.forEach((k, v) {
            if (validCols.contains(k.toString())) {
              aMap[k.toString()] = v as Object?;
            }
          });
          final aid = aMap['id'];
          if (aid == null || pendingKeys.contains('account:$aid')) continue;

          final rowSnapMs =
              _rowTimestampMs(aMap, fallbackMs: remoteCompactedTs);
          final isSnapDeleted = _isDeletedValue(aMap['deleted_at']);
          final ex = await txn.query('accounts',
              where: 'id = ?', whereArgs: [aid], limit: 1);
          if (ex.isEmpty) {
            if (isSnapDeleted || wasDeletedAfter('account', aid, rowSnapMs)) {
              continue;
            }
            aMap['updated_at'] = '${aMap['updated_at'] ?? ''}'.trim().isNotEmpty
                ? aMap['updated_at']
                : nowIso;
            final ins = await txn.insert('accounts', aMap,
                conflictAlgorithm: ConflictAlgorithm.ignore);
            if (ins > 0) healed++;
          } else {
            final curName = '${ex.first['name'] ?? ''}';
            final isStub = curName.contains('حساب مؤقت') ||
                curName.contains('قيد المزامنة');
            final isLocalDeleted = _isDeletedValue(ex.first['deleted_at']);
            final localMs = _rowTimestampMs(ex.first);
            final localNewer =
                localMs > 0 && rowSnapMs > 0 && localMs >= rowSnapMs;
            if (!isLocalDeleted &&
                (isStub ||
                    (forceCatalogCheck &&
                        !isSnapDeleted &&
                        !localNewer &&
                        curName != '${aMap['name'] ?? ''}'))) {
              final patchMap = Map<String, Object?>.from(aMap);
              patchMap['updated_at'] =
                  '${patchMap['updated_at'] ?? ''}'.trim().isNotEmpty
                      ? patchMap['updated_at']
                      : nowIso;
              if (!isStub) {
                patchMap.remove('deleted_at');
                patchMap.remove('deleted_by');
              }
              await txn.update('accounts', patchMap,
                  where: 'id = ?', whereArgs: [aid]);
              healed++;
            }
          }
        }
      }

      // 4. ترميم الأصناف (دون مساس بالكمية الحية للأصناف القائمة أو التعديلات الأحدث)
      if (safeSnapData['items'] is List) {
        final itemList = (safeSnapData['items'] as List).whereType<Map>();
        final tableInfo = await txn.rawQuery('PRAGMA table_info(items)');
        final validCols = {for (final col in tableInfo) col['name'] as String};

        for (final itm in itemList) {
          final itmMap = <String, Object?>{};
          itm.forEach((k, v) {
            if (validCols.contains(k.toString())) {
              itmMap[k.toString()] = v as Object?;
            }
          });
          final itmId = (itmMap['id'] as num?)?.toInt() ??
              int.tryParse('${itmMap['id'] ?? ''}') ??
              0;
          if (itmId <= 0 ||
              isKnownAutoSplitItemId(itmId) ||
              pendingKeys.contains('item:$itmId')) {
            continue;
          }

          final isSnapDeleted =
              ((itmMap['is_deleted'] as num?)?.toInt() ?? 0) == 1 ||
                  _isDeletedValue(itmMap['deleted_at']);
          final rowSnapMs =
              _rowTimestampMs(itmMap, fallbackMs: remoteCompactedTs);

          final ex = await txn.query('items',
              where: 'id = ?', whereArgs: [itmId], limit: 1);
          if (ex.isEmpty) {
            if (isSnapDeleted || wasDeletedAfter('item', itmId, rowSnapMs)) {
              continue;
            }
            final ins = await txn.insert('items', itmMap,
                conflictAlgorithm: ConflictAlgorithm.ignore);
            if (ins > 0) healed++;
          } else {
            final curName = '${ex.first['name'] ?? ''}';
            final isStub = curName.contains('صنف مؤقت');
            final isLocalDeleted =
                ((ex.first['is_deleted'] as num?)?.toInt() ?? 0) == 1 ||
                    _isDeletedValue(ex.first['deleted_at']);
            final localMs = _rowTimestampMs(ex.first);
            final localNewer =
                localMs > 0 && rowSnapMs > 0 && localMs >= rowSnapMs;

            if (isSnapDeleted) {
              if (!isLocalDeleted && (isStub || !localNewer)) {
                await txn.update(
                  'items',
                  {
                    'is_deleted': 1,
                    'is_active': 0,
                    'deleted_at': _isDeletedValue(itmMap['deleted_at'])
                        ? '${itmMap['deleted_at']}'
                        : nowIso,
                  },
                  where: 'id = ?',
                  whereArgs: [itmId],
                );
                healed++;
              }
              continue;
            }
            if (!isLocalDeleted &&
                (isStub ||
                    (forceCatalogCheck &&
                        !localNewer &&
                        (curName != '${itmMap['name'] ?? ''}' ||
                            '${ex.first['sku'] ?? ''}' !=
                                '${itmMap['sku'] ?? ''}')))) {
              final patchMap = Map<String, Object?>.from(itmMap);
              if (!isStub) {
                // الحفاظ الصارم على الكمية وحالة الحذف المحلية للصنف القائم
                patchMap.remove('quantity');
                patchMap.remove('is_deleted');
                patchMap.remove('is_active');
                patchMap.remove('deleted_at');
              }
              await txn.update('items', patchMap,
                  where: 'id = ?', whereArgs: [itmId]);
              healed++;
            }
          }
        }
      }

      // 5. إذا كان الجهاز عائداً بعد غياب طويل وتجاوزت اللقطة مؤشره المحلي (isCompactedGap)،
      // نُرمّم الجداول التشغيلية والوحدات الثلاث (الصناديق، المخازن، الموظفون) وفق ترتيب التبعيات (FK)
      // دون المساس بالموجود أو طمس العمليات المعلقة أو إحياء المحذوف.
      if (isCompactedGap) {
        const tableEntityKind = <String, String>{
          'cashboxes': 'cashbox',
          'expense_categories': 'expenseCategory',
          'warehouses': 'warehouse',
          'employees': 'employee',
          'transactions': 'tx',
          'vouchers': 'voucher',
          'stock_moves': 'stockMove',
          'work_shifts': 'workShift',
          'cashbox_moves': 'cashboxMove',
          'warehouse_stocks': 'warehouseStock',
          'warehouse_transfers': 'warehouseTransfer',
          'employee_ledger': 'employeeLedger',
        };
        for (final table in const [
          // الجداول الأب (Parents) أولاً احتراماً لترتيب التبعيات (FK)
          'cashboxes',
          'expense_categories',
          'warehouses',
          'employees',
          // العمليات الأساسية
          'transactions',
          'transaction_items',
          'vouchers',
          'stock_moves',
          'work_shifts',
          // الجداول التابعة للوحدات الثلاث
          'cashbox_moves',
          'warehouse_stocks',
          'warehouse_transfers',
          'warehouse_transfer_items',
          'employee_ledger',
        ]) {
          if (safeSnapData[table] is List) {
            final rows = (safeSnapData[table] as List).whereType<Map>();
            List<Map<String, Object?>> tableInfo;
            try {
              tableInfo = await txn.rawQuery('PRAGMA table_info($table)');
            } catch (e, st) {
              DiagnosticLogger.instance.recordError('catalog_sync_guard.L1157', e, stackTrace: st);
              continue;
            }
            final validCols = {
              for (final col in tableInfo) col['name'] as String
            };
            final et = tableEntityKind[table];
            for (final r in rows) {
              // [R3-C07] معالجة كل صف داخل try/catch مستقل حتى لا يُسقط خطأ صف واحد بقية الجدول.
              try {
                final rMap = <String, Object?>{};
                r.forEach((k, v) {
                  if (validCols.contains(k.toString())) {
                    rMap[k.toString()] = v as Object?;
                  }
                });
                final rid = rMap['id'];
                if (rid == null) continue;
                if (table == 'transaction_items') {
                  final txId = rMap['tx_id'];
                  if (pendingKeys.contains('tx:$txId') ||
                      wasDeletedAfter('tx', txId, remoteCompactedTs)) {
                    continue;
                  }
                } else if (table == 'warehouse_transfer_items') {
                  final trId = rMap['transfer_id'];
                  if (pendingKeys.contains('warehouseTransfer:$trId') ||
                      wasDeletedAfter(
                          'warehouseTransfer', trId, remoteCompactedTs)) {
                    continue;
                  }
                } else if (et != null) {
                  final rowSnapMs =
                      _rowTimestampMs(rMap, fallbackMs: remoteCompactedTs);
                  if (pendingKeys.contains('$et:$rid') ||
                      wasDeletedAfter(et, rid, rowSnapMs)) {
                    continue;
                  }
                }
                final inserted = await txn.insert(
                  table,
                  rMap,
                  conflictAlgorithm: ConflictAlgorithm.ignore,
                );
                if (inserted > 0) healed++;
              } catch (e) {
                debugPrint('CatalogSyncGuard heal row error ($table): $e');
              }
            }
          }
        }
      }

      if (remoteCompactedTs > 0 &&
          (isCompactedGap || effectiveCursor >= remoteCompactedTs)) {
        try {
          await txn.insert(
            'sync_meta',
            {
              'key': 'healedCompactedTs:$workspaceId',
              'value': '$remoteCompactedTs',
            },
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('catalog_sync_guard.L1193', e, stackTrace: st);
        }
      }
    });

    if (isCompactedGap && healed > 0) {
      try {
        await ApplyRemoteOp.reconcileInventoryQuantities(
          db,
          automatic: true,
          maxAutoItems: 0,
        );
      } catch (e) {
        debugPrint('CatalogSyncGuard reconcileInventoryQuantities error: $e');
      }
    }

    if (healed > 0) {
      try {
        SyncActivityBus.instance.ping();
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('catalog_sync_guard.L1212', e, stackTrace: st);
      }
    }

    return healed;
  }

  /// فحص مباشر بين مستودعين محليين (مخصص للاختبارات والمطابقة المباشرة).
  static Future<bool> verifyDirect(Repo repoA, Repo repoB) async {
    final digestA = await computeLocalDigest(repoA);
    final digestB = await computeLocalDigest(repoB);
    final match = digestA.matches(digestB);
    if (!match) {
      final diffs = digestA.diff(digestB);
      final details =
          'تحذير مزامنة: عدم تطابق بين الأجهزة في ${diffs.join('، ')}';
      SyncDiagnostics.instance.setCatalogMismatch(true, details: details);
    } else {
      SyncDiagnostics.instance.setCatalogMismatch(false);
    }
    return match;
  }
}
