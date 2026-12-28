// ترحيل الأساس الآمن لمرة واحدة (المرحلة 2) — VACUUM INTO + قيد move_uid + templateId.
//
// المبادئ الصارمة:
//   1. يُنفَّذ لمرة واحدة فقط (مُحروس بمفتاح `p2_baseline_migration_v1` في `sync_meta`).
//   2. ينشئ لقطة أمان كاملة عبر `VACUUM INTO` (`Safety_Snapshot_Before_Restore_...db`)
//      قبل أي تعديل بنيوي على قاعدة البيانات الحقيقية.
//   3. لا يدمج ولا يحذف مخازن `active = 0` تلقائياً، ولا يلمس `items.quantity`
//      أو `warehouse_stocks.quantity`.
//   4. يرحّل `businessActivity` القديم تلقائياً إلى `templateId` صريح + أعلام القدرات.
//   5. يفرض فهرس التفرد `uq_stock_moves_ws_move_uid` بعد توحيد أي تكرار قديم غير فارغ بأمان.
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

import '../../core/activity_templates.dart';
import '../../core/database.dart';
import '../../core/diagnostic_logger.dart';

class Phase2MigrationResult {
  final bool ran;
  final bool alreadyMigrated;
  final String? snapshotPath;
  final int dedupedMoveUids;
  final bool uniqueIndexCreated;
  final String? migratedTemplateId;

  const Phase2MigrationResult({
    required this.ran,
    required this.alreadyMigrated,
    this.snapshotPath,
    this.dedupedMoveUids = 0,
    this.uniqueIndexCreated = false,
    this.migratedTemplateId,
  });
}

class Phase2BaselineMigrationService {
  Phase2BaselineMigrationService._();

  static const String kMigrationDoneMetaKey = 'p2_baseline_migration_v1';
  static const String kSnapshotPathMetaKey = 'p2_baseline_snapshot_path';
  static const String kMigratedAtMetaKey = 'p2_baseline_migrated_at';
  static const String kUniqueMoveUidIndexName = 'uq_stock_moves_ws_move_uid';
  static const String kSafetySnapshotPrefix = 'Safety_Snapshot_Before_Restore';

  static Future<bool> _hasTable(DatabaseExecutor ex, String table) async {
    final rows = await ex.rawQuery(
      "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ? LIMIT 1",
      [table],
    );
    return rows.isNotEmpty;
  }

  /// ينشئ لقطة أمان كاملة عبر `VACUUM INTO` لقاعدة بيانات ملفّية حقيقية.
  static Future<File?> createVacuumSafetySnapshot(
    Database db, {
    Directory? snapshotDir,
  }) async {
    final rawPath = db.path.trim();
    final isInMemory = rawPath.isEmpty ||
        rawPath == ':memory:' ||
        rawPath.toLowerCase().contains('inmemory');
    if (isInMemory) return null;

    try {
      await db.rawQuery('PRAGMA wal_checkpoint(TRUNCATE)');
    } catch (e, st) {
      DiagnosticLogger.instance.recordError(
        'p2_migration.wal_checkpoint',
        e,
        stackTrace: st,
      );
    }

    final dir = snapshotDir ?? Directory(p.join(p.dirname(rawPath), 'backups'));
    await dir.create(recursive: true);
    final ts = DateTime.now().toUtc().millisecondsSinceEpoch;
    final target = File(
      p.join(dir.path, '${kSafetySnapshotPrefix}_p2_$ts.db'),
    );
    if (await target.exists()) {
      await target.delete();
    }
    final escaped = target.path.replaceAll("'", "''");
    await db.execute("VACUUM INTO '$escaped'");
    return target;
  }

  /// تشغيل ترحيل المرحلة 2 لمرة واحدة بشكل ذري وآمن.
  static Future<Phase2MigrationResult> runOnce(
    Database db, {
    Directory? snapshotDir,
    bool forceRunForTest = false,
  }) async {
    if (!await _hasTable(db, 'sync_meta')) {
      return const Phase2MigrationResult(
        ran: false,
        alreadyMigrated: false,
      );
    }

    if (!forceRunForTest) {
      final flagRows = await db.query(
        'sync_meta',
        columns: const ['value'],
        where: 'key = ?',
        whereArgs: [kMigrationDoneMetaKey],
        limit: 1,
      );
      if (flagRows.isNotEmpty &&
          '${flagRows.first['value'] ?? ''}'.trim() == '1') {
        return const Phase2MigrationResult(
          ran: false,
          alreadyMigrated: true,
        );
      }
    }

    // 1) لقطة أمان مسبقة عبر VACUUM INTO قبل أي تعديل
    final snapshotFile = await createVacuumSafetySnapshot(
      db,
      snapshotDir: snapshotDir,
    );

    var dedupedMoveUids = 0;
    var uniqueIndexCreated = false;
    String? migratedTemplateId;
    final nowIso = DateTime.now().toUtc().toIso8601String();

    await db.transaction((txn) async {
      // 2) معالجة أي تكرار قديم غير فارغ في (workspace_id, move_uid) دون حذف صفوف
      if (await _hasTable(txn, 'stock_moves')) {
        final dupGroups = await txn.rawQuery('''
          SELECT workspace_id, move_uid, COUNT(*) AS cnt
          FROM stock_moves
          WHERE move_uid IS NOT NULL AND TRIM(move_uid) != ''
          GROUP BY workspace_id, move_uid
          HAVING COUNT(*) > 1
        ''');
        if (dupGroups.isNotEmpty) {
          await AppDatabase.runWithStockMoveResetAllowed(txn, () async {
            for (final g in dupGroups) {
              final ws = '${g['workspace_id'] ?? 'default'}';
              final uid = '${g['move_uid'] ?? ''}';
              final rows = await txn.query(
                'stock_moves',
                columns: const ['id'],
                where: 'workspace_id = ? AND move_uid = ?',
                whereArgs: [ws, uid],
                orderBy: 'id ASC',
              );
              // أبقِ الصف الأول بالمعرّف الأصلي وأعد تسمية التكرارات التاريخية فقط
              for (var i = 1; i < rows.length; i++) {
                final id = (rows[i]['id'] as num).toInt();
                await txn.update(
                  'stock_moves',
                  {'move_uid': '${uid}__legacy_dup_$id'},
                  where: 'id = ?',
                  whereArgs: [id],
                );
                dedupedMoveUids++;
              }
            }
          });
        }

        // 3) إنشاء فهرس التفرد الجزئي الآمن لـ (workspace_id, move_uid)
        await txn.execute('''
          CREATE UNIQUE INDEX IF NOT EXISTS $kUniqueMoveUidIndexName
          ON stock_moves(workspace_id, move_uid)
          WHERE move_uid IS NOT NULL AND TRIM(move_uid) != ''
        ''');
        uniqueIndexCreated = true;
      }

      // 4) ترحيل businessActivity القديم تلقائياً إلى templateId صريح + أعلام القدرات
      if (await _hasTable(txn, 'settings')) {
        final stRows = await txn.query(
          'settings',
          columns: const ['key', 'value'],
          where:
              "key IN ('businessActivity', '$kTemplateIdSettingKey', '$kAllowNegativeStockSettingKey', '$kSuppressNegativeAlertSettingKey', '$kWarehouseLockPolicySettingKey')",
        );
        final stMap = <String, String>{
          for (final r in stRows)
            '${r['key'] ?? ''}': '${r['value'] ?? ''}'.trim(),
        };
        final hadExplicitTemplate =
            (stMap[kTemplateIdSettingKey] ?? '').isNotEmpty;
        final resolvedId = ActivityTemplateRegistry.resolveTemplateId(
          templateId: stMap[kTemplateIdSettingKey],
          legacyBusinessActivity: stMap['businessActivity'],
        );
        final manifest = ActivityTemplateRegistry.manifestFor(resolvedId);
        if (!hadExplicitTemplate) {
          migratedTemplateId = resolvedId.name;
        }
        final capEntries = manifest.toCapabilitySettings();
        for (final entry in capEntries.entries) {
          // لا تطمس أي اختيار صريح سبق ضبطه، لكن املأ templateId و suppressNegativeAlert
          // وبقية أعلام القدرات المفقودة حتى تعمل apply_remote.dart للمطاعم القائمة.
          final existingVal = stMap[entry.key] ?? '';
          if (existingVal.isNotEmpty) {
            continue;
          }
          await txn.insert(
            'settings',
            {'key': entry.key, 'value': entry.value},
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
        }
      }

      // 5) وسم اكتمال الترحيل
      await txn.insert(
        'sync_meta',
        {'key': kMigrationDoneMetaKey, 'value': '1'},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      await txn.insert(
        'sync_meta',
        {'key': kMigratedAtMetaKey, 'value': nowIso},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      if (snapshotFile != null) {
        await txn.insert(
          'sync_meta',
          {'key': kSnapshotPathMetaKey, 'value': snapshotFile.path},
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
    });

    return Phase2MigrationResult(
      ran: true,
      alreadyMigrated: false,
      snapshotPath: snapshotFile?.path,
      dedupedMoveUids: dedupedMoveUids,
      uniqueIndexCreated: uniqueIndexCreated,
      migratedTemplateId: migratedTemplateId,
    );
  }
}
