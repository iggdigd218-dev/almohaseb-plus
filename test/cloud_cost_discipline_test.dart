import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/sync/catalog_sync_guard.dart';
import 'package:nexora_app/data/sync/sync_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('ترشيد استهلاك السحابة والتباعد التدريجي عند الخمول', () {
    test('computeAdaptivePullGap تتدرج بدقة عند سلامة وانقطاع SSE وتُصفَّر عند 0', () {
      // حالة تعثّر/انقطاع SSE: 15s (0–2) ← 30s (3–5) ← 60s (6+)
      expect(
        computeAdaptivePullGap(sseHealthy: false, idleStreak: -1),
        const Duration(seconds: 15),
      );
      for (final s in [0, 1, 2]) {
        expect(
          computeAdaptivePullGap(sseHealthy: false, idleStreak: s),
          const Duration(seconds: 15),
          reason: 'sseHealthy=false, idleStreak=$s',
        );
      }
      for (final s in [3, 4, 5]) {
        expect(
          computeAdaptivePullGap(sseHealthy: false, idleStreak: s),
          const Duration(seconds: 30),
          reason: 'sseHealthy=false, idleStreak=$s',
        );
      }
      for (final s in [6, 10, 50]) {
        expect(
          computeAdaptivePullGap(sseHealthy: false, idleStreak: s),
          const Duration(seconds: 60),
          reason: 'sseHealthy=false, idleStreak=$s',
        );
      }

      // حالة سلامة SSE: 30s (0–1) ← 60s (2–3) ← 120s (4–5) ← 300s (6+)
      expect(
        computeAdaptivePullGap(sseHealthy: true, idleStreak: -1),
        const Duration(seconds: 30),
      );
      for (final s in [0, 1]) {
        expect(
          computeAdaptivePullGap(sseHealthy: true, idleStreak: s),
          const Duration(seconds: 30),
          reason: 'sseHealthy=true, idleStreak=$s',
        );
      }
      for (final s in [2, 3]) {
        expect(
          computeAdaptivePullGap(sseHealthy: true, idleStreak: s),
          const Duration(seconds: 60),
          reason: 'sseHealthy=true, idleStreak=$s',
        );
      }
      for (final s in [4, 5]) {
        expect(
          computeAdaptivePullGap(sseHealthy: true, idleStreak: s),
          const Duration(seconds: 120),
          reason: 'sseHealthy=true, idleStreak=$s',
        );
      }
      for (final s in [6, 12, 100]) {
        expect(
          computeAdaptivePullGap(sseHealthy: true, idleStreak: s),
          const Duration(seconds: 300),
          reason: 'sseHealthy=true, idleStreak=$s',
        );
      }

      // التحقق من العودة الفورية للسحب السريع عند إعادة العداد للصفر
      expect(
        computeAdaptivePullGap(sseHealthy: true, idleStreak: 0),
        const Duration(seconds: 30),
      );
      expect(
        computeAdaptivePullGap(sseHealthy: false, idleStreak: 0),
        const Duration(seconds: 15),
      );
    });

    test('compactCloudOperations لا تحذف شيئاً دون لقطة موثّقة (snapshotThroughTs <= 0)', () async {
      final dir = await Directory.systemTemp.createTemp('nexora_cost_guard_');
      final db = await databaseFactory.openDatabase(
        '${dir.path}/test.db',
        options: OpenDatabaseOptions(
          onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON'),
        ),
      );
      try {
        await AppDatabase.createSchema(db);
        final repo = Repo(databaseProvider: () async => db);
        await repo.initSyncInfra();
        final engine = SyncEngine(repo: repo, dbProvider: () async => db);
        try {
          final removed = await engine.compactCloudOperations(
            backendUrl: 'https://example.invalid',
            workspaceId: 'ws-no-snap',
          );
          expect(removed, 0);
        } finally {
          engine.stop();
        }
      } finally {
        await db.close();
        if (await dir.exists()) {
          await dir.delete(recursive: true);
        }
      }
    });

    test('التحقق من ثوابت الاحتفاظ وrosterMinGap وخلو ملفات النقل من catch (_) {}', () {
      final syncEngineSrc =
          File('lib/data/sync/sync_engine.dart').readAsStringSync();
      expect(
        syncEngineSrc,
        contains('sseHealthy ? const Duration(seconds: 120) : const Duration(seconds: 60)'),
        reason: 'rosterMinGap يجب أن يكون 120s عند سلامة SSE و60s عند انقطاعها',
      );
      expect(
        syncEngineSrc,
        contains('Duration olderThan = const Duration(days: 14)'),
        reason: 'compactCloudOperations يجب أن تعتمد 14 يوماً افتراضياً',
      );
      expect(
        syncEngineSrc,
        contains('if (snapTs <= 0) return 0;'),
        reason: 'يجب الإبقاء الصارم على حارس اللقطة الموثّقة قبل أي ضغط',
      );
      expect(
        syncEngineSrc,
        contains('final limitTs = snapTs < cutoff ? snapTs : cutoff;'),
        reason: 'يجب الإبقاء الصارم على الحد الأدنى بين اللقطة وتاريخ القطع',
      );

      final cloudJoinSrc =
          File('lib/data/sync/cloud_join.dart').readAsStringSync();
      expect(
        cloudJoinSrc,
        contains('Duration ttl = const Duration(days: 45)'),
        reason: 'pruneExpiredDeletedItems يجب أن تعتمد 45 يوماً افتراضياً',
      );

      final emptyCatchPattern = RegExp(r'catch\s*\(_\)\s*\{\s*\}');
      final catalogGuardSrc =
          File('lib/data/sync/catalog_sync_guard.dart').readAsStringSync();
      expect(
        emptyCatchPattern.hasMatch(catalogGuardSrc),
        isFalse,
        reason: 'يجب خلو catalog_sync_guard.dart من أي كتلة catch (_) {}',
      );
      expect(
        catalogGuardSrc,
        contains('clearDigestCacheForTesting'),
      );
      expect(
        catalogGuardSrc,
        contains('const Duration(minutes: 60)'),
      );

      final transportSrc =
          File('lib/data/sync/cloud_firebase_transport.dart').readAsStringSync();
      expect(
        emptyCatchPattern.hasMatch(transportSrc),
        isFalse,
        reason: 'يجب خلو cloud_firebase_transport.dart من أي كتلة catch (_) {}',
      );

      // التحقق من عمل clearDigestCacheForTesting دون أخطاء
      CatalogSyncGuard.clearDigestCacheForTesting();
    });
  });
}
