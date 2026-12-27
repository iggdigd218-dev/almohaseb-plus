// بوابة موحّدة لقراءة اللقطات السحابية وفك ضغطها والتحقق من تكاملها.
//
// توحّد قراءة:
//   • `joinSnapshot_gz.json` و `joinSnapshot.json`
//   • `snapshot_gz.json` و `snapshot.json`
//   • `catalog_snapshot.json` و `backup.json`
// عبر مسار واحد يمنع تباين الفك أو سقوط دعم GZIP بين تبديل الحساب
// والاسترداد الكامل وحارس الكتالوج.
library;

import '../../core/diagnostic_logger.dart';
import 'cloud_join.dart';
import 'snapshot_apply.dart';

class UnifiedSnapshotCandidate {
  const UnifiedSnapshotCandidate({
    required this.sourceName,
    required this.envelope,
    required this.data,
    required this.recordCount,
    required this.watermarkMs,
    required this.freshnessMs,
    required this.checksum,
    required this.counts,
    required this.isAtomicSnapshot,
  });

  final String sourceName;
  final Map<String, dynamic> envelope;
  final Map<String, Object?> data;
  final int recordCount;
  final int watermarkMs;
  final int freshnessMs;
  final String checksum;
  final Map<String, int>? counts;
  final bool isAtomicSnapshot;

  bool get isWorkspaceScope =>
      sourceName == 'snapshot_gz.json' || sourceName == 'snapshot.json';

  bool get hasValidContent => UnifiedSnapshotReader.hasContent(data);
}

class UnifiedSnapshotReader {
  UnifiedSnapshotReader._();

  static const List<String> kJoinCandidates = <String>[
    'joinSnapshot_gz.json',
    'joinSnapshot.json',
  ];

  static const List<String> kLiveSnapshotCandidates = <String>[
    'snapshot_gz.json',
    'snapshot.json',
  ];

  static const List<String> kSwitchAllCandidates = <String>[
    'joinSnapshot_gz.json',
    'snapshot_gz.json',
    'joinSnapshot.json',
    'snapshot.json',
  ];

  static int countRecords(Map<String, Object?>? payloadOrData) {
    if (payloadOrData == null) return 0;
    final data = payloadOrData['data'] is Map
        ? payloadOrData['data'] as Map
        : payloadOrData;
    var total = 0;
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

  static bool hasContent(Map<String, Object?>? data) =>
      data != null &&
      ((data['accounts'] is List && (data['accounts'] as List).isNotEmpty) ||
          (data['items'] is List && (data['items'] as List).isNotEmpty) ||
          (data['transactions'] is List &&
              (data['transactions'] as List).isNotEmpty) ||
          (data['currencies'] is List &&
              (data['currencies'] as List).isNotEmpty) ||
          (data['workspaces'] is List &&
              (data['workspaces'] as List).isNotEmpty));

  static void verifyCandidate(UnifiedSnapshotCandidate cand) {
    if (cand.checksum.isEmpty &&
        (cand.counts == null || cand.counts!.isEmpty)) {
      return;
    }
    SnapshotApply.verifySnapshotIntegrity(
      cand.data,
      expectedChecksum: cand.checksum,
      expectedCounts: cand.counts,
    );
  }

  static Future<UnifiedSnapshotCandidate?> parseAndVerify(
    Map<dynamic, dynamic>? rawRec, {
    required String sourceName,
    bool verifyIntegrity = true,
    bool throwOnIntegrityError = false,
    bool isAtomicSnapshot = true,
  }) async {
    if (rawRec == null || rawRec.isEmpty) return null;
    final snapMap = Map<String, Object?>.from(rawRec);
    final payloadEnvelope =
        snapMap['payload'] is Map ? snapMap['payload'] as Map : null;

    Map<String, Object?>? dataMap =
        await SnapshotApply.extractSnapshotDataAsync(snapMap);
    if (dataMap == null || dataMap.isEmpty) {
      final direct = payloadEnvelope?['data'] is Map
          ? payloadEnvelope!['data']
          : (snapMap['data'] is Map
              ? snapMap['data']
              : ((snapMap['accounts'] != null ||
                      snapMap['items'] != null ||
                      snapMap['transactions'] != null ||
                      snapMap['settings'] != null)
                  ? snapMap
                  : null));
      if (direct is Map && direct.isNotEmpty) {
        dataMap = Map<String, Object?>.from(direct);
      }
    }
    if (dataMap == null || dataMap.isEmpty) return null;

    final expectedChecksum =
        '${snapMap['checksum'] ?? payloadEnvelope?['checksum'] ?? ''}'.trim();
    final countsRaw = snapMap['counts'] ?? payloadEnvelope?['counts'];
    final expectedCounts = countsRaw is Map
        ? <String, int>{
            for (final e in countsRaw.entries)
              if (e.value is num) '${e.key}': (e.value as num).toInt(),
          }
        : null;

    if (verifyIntegrity &&
        (expectedChecksum.isNotEmpty ||
            (expectedCounts != null && expectedCounts.isNotEmpty))) {
      try {
        SnapshotApply.verifySnapshotIntegrity(
          dataMap,
          expectedChecksum: expectedChecksum,
          expectedCounts: expectedCounts,
        );
      } catch (e, st) {
        DiagnosticLogger.instance.recordError(
          'unified_snapshot_reader.verify.$sourceName',
          e,
          stackTrace: st,
        );
        if (throwOnIntegrityError) rethrow;
        return null;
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

    return UnifiedSnapshotCandidate(
      sourceName: sourceName,
      envelope: Map<String, dynamic>.from(snapMap),
      data: dataMap,
      recordCount: countRecords(dataMap),
      watermarkMs: wm,
      freshnessMs: freshness,
      checksum: expectedChecksum,
      counts: expectedCounts,
      isAtomicSnapshot: isAtomicSnapshot,
    );
  }

  /// يختار اللقطة الأفضل بين بدائل تبديل الحساب مع تفضيل الأحدث والأغنى
  /// ولقطات المساحة الكاملة المضغوطة عند التساوي.
  static UnifiedSnapshotCandidate? selectBestSwitchSnapshot(
    UnifiedSnapshotCandidate? bestSnap,
    UnifiedSnapshotCandidate cand,
  ) {
    if (bestSnap == null) return cand;
    if (cand.recordCount > 0 && bestSnap.recordCount == 0) return cand;
    if (cand.recordCount == 0 && bestSnap.recordCount > 0) return bestSnap;

    final candPreferWorkspace =
        cand.isWorkspaceScope && !bestSnap.isWorkspaceScope;
    final candPreferGzipSameScope =
        cand.sourceName == 'snapshot_gz.json' &&
            bestSnap.sourceName == 'snapshot.json';

    if (cand.freshnessMs > 0 && bestSnap.freshnessMs > 0) {
      if (cand.freshnessMs > bestSnap.freshnessMs ||
          (cand.freshnessMs == bestSnap.freshnessMs &&
              (cand.recordCount > bestSnap.recordCount ||
                  (cand.recordCount == bestSnap.recordCount &&
                      (candPreferWorkspace || candPreferGzipSameScope))))) {
        return cand;
      }
      return bestSnap;
    }

    if (cand.recordCount > bestSnap.recordCount ||
        (cand.recordCount == bestSnap.recordCount &&
            (cand.watermarkMs > bestSnap.watermarkMs ||
                (cand.watermarkMs == bestSnap.watermarkMs &&
                    (candPreferWorkspace || candPreferGzipSameScope))))) {
      return cand;
    }
    return bestSnap;
  }

  /// يختار اللقطة الأحدث بين لقطة الانضمام ولقطة المساحة الحية.
  static UnifiedSnapshotCandidate? selectFresherPair(
    UnifiedSnapshotCandidate? joinCand,
    UnifiedSnapshotCandidate? liveCand,
  ) {
    final joinOk = joinCand != null && joinCand.hasValidContent;
    final liveOk = liveCand != null && liveCand.hasValidContent;
    if (joinOk && liveOk) {
      if (liveCand.freshnessMs > joinCand.freshnessMs) return liveCand;
      if (joinCand.freshnessMs > liveCand.freshnessMs) return joinCand;
      if (liveCand.recordCount >= joinCand.recordCount) return liveCand;
      return joinCand;
    }
    if (liveOk) return liveCand;
    if (joinOk) return joinCand;
    return null;
  }

  /// يجلب أول لقطة صالحة ومفكوكة بنجاح من قائمة المسارات المرشحة.
  static Future<UnifiedSnapshotCandidate?> fetchFirstValid(
    String workspaceRoot,
    List<String> candidateNames, {
    required Future<Map<String, dynamic>?> Function(String url) fetchJson,
    bool verifyIntegrity = true,
    bool throwOnIntegrityError = false,
    String diagnosticTag = 'unified_snapshot_reader',
  }) async {
    final root = workspaceRoot.replaceAll(RegExp(r'/+$'), '');
    for (final name in candidateNames) {
      try {
        final raw = await fetchJson('$root/$name');
        if (raw == null || raw.isEmpty) continue;
        final parsed = await parseAndVerify(
          raw,
          sourceName: name,
          verifyIntegrity: verifyIntegrity,
          throwOnIntegrityError: throwOnIntegrityError,
        );
        if (parsed != null && parsed.data.isNotEmpty) {
          return parsed;
        }
      } catch (e, st) {
        if (throwOnIntegrityError &&
            (e is StateError || e is FormatException)) {
          rethrow;
        }
        DiagnosticLogger.instance.recordError(
          '$diagnosticTag.$name',
          e,
          stackTrace: st,
        );
      }
    }
    return null;
  }

  static Future<
      ({
        UnifiedSnapshotCandidate? join,
        UnifiedSnapshotCandidate? live,
      })> fetchWorkspaceSnapshotPair(
    String workspaceRoot, {
    required Future<Map<String, dynamic>?> Function(String url) fetchJson,
    bool verifyIntegrity = true,
    bool throwOnIntegrityError = false,
    String diagnosticTag = 'unified_snapshot_reader',
  }) async {
    final joinCand = await fetchFirstValid(
      workspaceRoot,
      kJoinCandidates,
      fetchJson: fetchJson,
      verifyIntegrity: verifyIntegrity,
      throwOnIntegrityError: throwOnIntegrityError,
      diagnosticTag: diagnosticTag,
    );
    final liveCand = await fetchFirstValid(
      workspaceRoot,
      kLiveSnapshotCandidates,
      fetchJson: fetchJson,
      verifyIntegrity: verifyIntegrity,
      throwOnIntegrityError: throwOnIntegrityError,
      diagnosticTag: diagnosticTag,
    );
    return (join: joinCand, live: liveCand);
  }
}
