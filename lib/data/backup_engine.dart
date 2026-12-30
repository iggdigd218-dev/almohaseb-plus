import '../core/workspace_mode.dart';
import 'package:crypto/crypto.dart';
import 'dart:math';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';

import '../core/app_version.dart';
import '../core/database.dart';
import '../core/format.dart';
import 'repository.dart';
import 'sync/subscription_guard.dart';
import 'sync/sync_engine.dart';
import '../core/diagnostic_logger.dart';
import '../core/token_cipher.dart';

/// استثناء مخصص لعمليات النسخ الاحتياطي والاستعادة.
class BackupRestoreException extends BackupImportException {
  const BackupRestoreException(super.message);
}

/// يُرمى عند فتح حزمة `.nexora` مشفّرة دون إدخال كلمة المرور.
class BackupPasswordRequiredException extends BackupRestoreException {
  const BackupPasswordRequiredException([
    super.message =
        'هذه النسخة الاحتياطية مشفّرة. أدخل كلمة المرور لفك تشفيرها والمتابعة.',
  ]);
}

/// يُرمى عند إدخال كلمة مرور غير صحيحة أو تلف ملف حزمة `.nexora` مشفّرة.
class BackupWrongPasswordException extends BackupRestoreException {
  const BackupWrongPasswordException([
    super.message =
        'كلمة المرور غير صحيحة أو أن ملف النسخة الاحتياطية المشفّر قد تعرّض للتلف.',
  ]);
}

/// نتيجة فحص وضغط قاعدة البيانات المحلية.
class LocalCompactionResult {
  final int prunedOperations;
  final bool integrityOk;
  final int sizeBeforeBytes;
  final int sizeAfterBytes;

  const LocalCompactionResult({
    required this.prunedOperations,
    required this.integrityOk,
    required this.sizeBeforeBytes,
    required this.sizeAfterBytes,
  });
}

/// يُرمى عند محاولة استعادة نسخة ذات مخطط قاعدة بيانات أحدث من إصدار التطبيق الحالي.
class BackupSchemaTooNewException extends BackupRestoreException {
  final int backupSchemaVersion;
  final int currentSchemaVersion;

  const BackupSchemaTooNewException({
    required this.backupSchemaVersion,
    required this.currentSchemaVersion,
  }) : super(
          'لا يمكن استعادة هذه النسخة لأنها من إصدار أحدث من التطبيق '
          '(مخطط النسخة v$backupSchemaVersion مقابل الإصدار الحالي v$currentSchemaVersion). '
          'يرجى تحديث التطبيق أولاً ثم إعادة المحاولة.',
        );
}

/// يُرمى عند محاولة استعادة نسخة تنتمي لمنشأة أخرى غير المنشأة الحالية.
class BackupWorkspaceMismatchException extends BackupRestoreException {
  final String backupWorkspaceId;
  final String currentWorkspaceId;

  const BackupWorkspaceMismatchException({
    required this.backupWorkspaceId,
    required this.currentWorkspaceId,
  }) : super(
          'هوية المنشأة في النسخة الاحتياطية ($backupWorkspaceId) '
          'لا تطابق هوية المنشأة الحالية ($currentWorkspaceId).',
        );
}

/// يُرمى عند محاولة استعادة نسخة أقدم من البيانات الحالية دون تأكيد صريح من المدير.
class BackupOutdatedConflictException extends BackupRestoreException {
  final DateTime backupTime;
  final DateTime currentLastTxTime;
  final String warningMessage;

  BackupOutdatedConflictException({
    required this.backupTime,
    required this.currentLastTxTime,
  })  : warningMessage = buildCriticalWarningMessage(
          backupTime: backupTime,
          currentLastTxTime: currentLastTxTime,
        ),
        super(
          buildCriticalWarningMessage(
            backupTime: backupTime,
            currentLastTxTime: currentLastTxTime,
          ),
        );

  static String _safeFormatDateTime(DateTime dt) {
    final local = dt.toLocal();
    try {
      return Fmt.dateTime(local);
    } catch (_) {
      String two(int n) => n.toString().padLeft(2, '0');
      return '${local.year}-${two(local.month)}-${two(local.day)} '
          '${two(local.hour)}:${two(local.minute)}';
    }
  }

  static String buildCriticalWarningMessage({
    required DateTime backupTime,
    required DateTime currentLastTxTime,
  }) {
    final x = _safeFormatDateTime(backupTime);
    final y = _safeFormatDateTime(currentLastTxTime);
    return 'تحذير مالي حرج: النسخة التي تحاول استعادتها أقدم من بياناتك الحالية. '
        'تاريخ النسخة: [$x] مقابل تاريخ أحدث حركة حالية: [$y]. '
        'الاستمرار سيؤدي لفقدان العمليات المسجلة بعد تاريخ النسخة.';
  }
}

/// نموذج ملف الوصف `manifest.json` داخل حزمة `.nexora`.
class BackupManifest {
  final String app;
  final String version;
  final String workspaceId;
  final String createdAt;
  final int schemaVersion;
  final String lastTransactionTime;

  const BackupManifest({
    required this.app,
    required this.version,
    required this.workspaceId,
    required this.createdAt,
    required this.schemaVersion,
    required this.lastTransactionTime,
  });

  DateTime? get createdAtDate => DateTime.tryParse(createdAt);

  DateTime? get lastTransactionDate =>
      lastTransactionTime.trim().isEmpty
          ? null
          : DateTime.tryParse(lastTransactionTime);

  /// التاريخ المرجعي للمقارنة مع أحدث حركة محلية.
  DateTime? get effectiveComparisonDate =>
      lastTransactionDate ?? createdAtDate;

  Map<String, Object?> toJson() => {
        'app': app,
        'version': version,
        'workspace_id': workspaceId,
        'created_at': createdAt,
        'schema_version': schemaVersion,
        'last_transaction_time': lastTransactionTime,
      };

  factory BackupManifest.fromJson(Map<String, dynamic> json) {
    final appVal = '${json['app'] ?? ''}'.trim();
    final lowerApp = appVal.toLowerCase();
    if (lowerApp != 'nexora' && lowerApp != 'almohaseb') {
      throw const BackupRestoreException(
        'ملف الحزمة غير صالح أو لا ينتمي لتطبيق المحاسب (Almohaseb).',
      );
    }
    return BackupManifest(
      app: appVal,
      version: '${json['version'] ?? kAppVersion}'.trim(),
      workspaceId: '${json['workspace_id'] ?? json['workspaceId'] ?? ''}'.trim(),
      createdAt: '${json['created_at'] ?? ''}'.trim(),
      schemaVersion: (json['schema_version'] as num?)?.toInt() ??
          (json['db_version'] as num?)?.toInt() ??
          AppDatabase.schemaVersion,
      lastTransactionTime:
          '${json['last_transaction_time'] ?? ''}'.trim(),
    );
  }
}

/// نتيجة فحص وفك ضغط حزمة `.nexora` مؤقتاً قبل الاستعادة.
class BackupInspectionResult {
  final BackupManifest manifest;
  final File? extractedDbFile;
  final Map<String, Object?>? legacyJsonPayload;
  final Directory? tempDir;
  final DateTime? localLastTransactionTime;
  final DateTime? backupComparisonTime;
  final bool isOutdated;
  final bool requiresSchemaUpgrade;
  final String? schemaUpgradeWarning;

  const BackupInspectionResult({
    required this.manifest,
    this.extractedDbFile,
    this.legacyJsonPayload,
    this.tempDir,
    this.localLastTransactionTime,
    this.backupComparisonTime,
    required this.isOutdated,
    this.requiresSchemaUpgrade = false,
    this.schemaUpgradeWarning,
  });

  bool get isOlderThanLocal => isOutdated;

  /// رسالة التحذير المالي الحرج إذا كانت النسخة أقدم من البيانات الحالية.
  String get criticalWarningMessage {
    final bTime =
        backupComparisonTime ?? manifest.effectiveComparisonDate ?? DateTime.now();
    final cTime = localLastTransactionTime ?? DateTime.now();
    return BackupOutdatedConflictException.buildCriticalWarningMessage(
      backupTime: bTime,
      currentLastTxTime: cTime,
    );
  }

  /// تنظيف الملفات المؤقتة بعد انتهاء الفحص أو الإلغاء.
  Future<void> dispose() async {
    final dir = tempDir;
    if (dir != null && await dir.exists()) {
      try {
        await dir.delete(recursive: true);
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('backup.L198', e, stackTrace: st);
      }
    }
  }

  Future<void> cleanup() => dispose();
}

/// نتيجة عملية الاستعادة المكتملة.
class BackupRestoreResult {
  final BackupManifest manifest;
  final File safetySnapshotFile;
  final int restoredRecordsCount;

  const BackupRestoreResult({
    required this.manifest,
    required this.safetySnapshotFile,
    required this.restoredRecordsCount,
  });

  int get restoredRecords => restoredRecordsCount;
}

/// مدخل لنسخة احتياطية محلية محفوظة داخل مجلد المنشأة.
class LocalBackupEntry {
  final File file;
  final String name;
  final String kind; // manual | auto | safety | legacy
  final DateTime modifiedTime;
  final int sizeBytes;
  final String workspaceId;
  final bool isInPublicFolder;

  const LocalBackupEntry({
    required this.file,
    required this.name,
    required this.kind,
    required this.modifiedTime,
    required this.sizeBytes,
    this.workspaceId = '',
    this.isInPublicFolder = false,
  });

  String get displayTypeLabel => switch (kind) {
        'safety' => 'لقطة أمان',
        'auto' => 'نسخة تلقائية',
        'manual' => 'نسخة يدوية',
        _ => 'نسخة محفوظة',
      };

  String get displayDateTime {
    final local = modifiedTime.toLocal();
    try {
      return Fmt.dateTime(local);
    } catch (_) {
      String two(int n) => n.toString().padLeft(2, '0');
      return '${local.year}-${two(local.month)}-${two(local.day)} '
          '${two(local.hour)}:${two(local.minute)}';
    }
  }

  String get sizeLabel {
    if (sizeBytes <= 0) return '';
    if (sizeBytes < 1024) return '$sizeBytes B';
    if (sizeBytes < 1024 * 1024) {
      return '${(sizeBytes / 1024).toStringAsFixed(1)} KB';
    }
    return '${(sizeBytes / (1024 * 1024)).toStringAsFixed(2)} MB';
  }
}

/// محرك النسخ الاحتياطي والاستعادة المتكامل (.nexora).
class BackupEngine {
  BackupEngine._();

  /// اسم ملف لقطة الأمان التلقائية قبل الاستعادة.
  static const String kSafetySnapshotBaseName = 'Safety_Snapshot_Before_Restore';
  static const String safetySnapshotPrefix = kSafetySnapshotBaseName;

  /// رسالة التنبيه القياسية عند تعطيل الاستعادة أثناء المزامنة السحابية النشطة.
  static const String kActiveSyncRestoreBlockedMessage =
      'الاستعادة معطلة حالياً لوجود مزامنة سحابية نشطة لمنع تضارب البيانات. '
      'الاستعادة مخصصة لحالات العمل غير المتصل (Offline) أو انتهاء الاشتراك.';
  static const String syncActiveRestoreDisabledMessage =
      kActiveSyncRestoreBlockedMessage;

  /// ترويسة ملفات SQLite 3 القياسية (16 بايت: "SQLite format 3\x00").
  static const List<int> _sqliteMagicHeader = <int>[
    0x53, 0x51, 0x4c, 0x69, 0x74, 0x65, 0x20, 0x66,
    0x6f, 0x72, 0x6d, 0x61, 0x74, 0x20, 0x33, 0x00,
  ];

  static bool _hasValidSqliteHeader(List<int> bytes) {
    if (bytes.length < _sqliteMagicHeader.length) return false;
    for (var i = 0; i < _sqliteMagicHeader.length; i++) {
      if (bytes[i] != _sqliteMagicHeader[i]) return false;
    }
    return true;
  }

  static void _validateSchemaVersion(int schemaVersion) {
    if (schemaVersion > AppDatabase.schemaVersion) {
      throw BackupSchemaTooNewException(
        backupSchemaVersion: schemaVersion,
        currentSchemaVersion: AppDatabase.schemaVersion,
      );
    }
  }

  static String? _schemaUpgradeNotice(int schemaVersion) {
    if (schemaVersion > 0 && schemaVersion < AppDatabase.schemaVersion) {
      return 'تنبيه توافق: هذه النسخة الاحتياطية من إصدار أقدم '
          '(v$schemaVersion)، وسيتم ترقية مخطط قاعدة البيانات تلقائياً '
          'إلى الإصدار الحالي (v${AppDatabase.schemaVersion}) بأمان دون فقدان البيانات.';
    }
    return null;
  }

  static Future<int> _readSqliteUserVersion(Database db) async {
    try {
      final rows = await db.rawQuery('PRAGMA user_version');
      if (rows.isNotEmpty) {
        return (rows.first.values.first as num?)?.toInt() ?? 0;
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('backup.L321', e, stackTrace: st);
    }
    return 0;
  }

  /// تجاوز اختباري لحالة المزامنة النشطة.
  static bool? debugForceCloudSyncActive;

  /// تجاوز اختباري لمجلد النسخ الاحتياطية المحلي.
  static Directory? debugBackupsDirectoryOverride;

  /// 1. فحص صلاحية الوصول للنسخ الاحتياطي والاستعادة:
  /// متاح حصراً لحساب مدير المنشأة (Owner / Admin) والحساب الفردي،
  /// ومحجوب بالكامل عن الكاشير والموظفين.
  static Future<bool> canAccessBackupAndRestore(Repo repo) =>
      repo.canAccessBackupAndRestore();

  /// 2. فحص ما إذا كانت المزامنة السحابية المباشرة نشطة حالياً:
  /// أثناء تشغيل المزامنة السحابية المباشرة يُسمح فقط بإنشاء نسخة جديدة،
  /// ويُحظر استيراد/استعادة أي نسخة لمنع تضارب البيانات.
  static Future<bool> isLiveCloudSyncActive(
    Repo repo, {
    SyncEngine? engine,
    SyncEngine? syncEngine,
    SubscriptionState? sub,
  }) async {
    final effectiveEngine = engine ?? syncEngine;
    if (debugForceCloudSyncActive != null) {
      return debugForceCloudSyncActive!;
    }
    if (effectiveEngine != null) {
      if (!effectiveEngine.isCloudSyncActive) return false;
    }
    final effectiveSub = sub ?? SubscriptionGuard.lastState;
    if (effectiveSub.expired || effectiveSub.isFrozen || !effectiveSub.isActive) {
      return false;
    }
    if (effectiveEngine != null) {
      return effectiveEngine.isCloudSyncActive;
    }
    try {
      final st = await repo.settings();
      if (isLocalStandaloneAccountType(st['account.type'])) {
        return false;
      }
      final settingMode = (st['workspace.mode'] ?? '').trim();
      final mode = settingMode.isNotEmpty ? settingMode : await repo.workspaceMode();
      if (mode == 'standalone') {
        return false;
      }
      // عدم الاعتماد على الرابط الافتراضي الساكن؛ يتطلب وجود رابط مهيأ فعلياً في الإعدادات
      final configuredUrl = (st['cloudBackendUrl'] ?? '').trim();
      final cloudEnabled = (st['cloudEnabled'] ?? '').trim().toLowerCase();
      final cloudGroupId = (st['cloudGroupId'] ?? '').trim();
      final explicitlyEnabled =
          cloudEnabled == 'true' || cloudEnabled == '1' || cloudGroupId.isNotEmpty;
      if (configuredUrl.isEmpty && !explicitlyEnabled) {
        return false;
      }
      return true;
    } catch (e) {
      debugPrint('BackupEngine isLiveCloudSyncActive warning: $e');
      return false;
    }
  }

  /// صياغة اسم ملف النسخة الاحتياطية بالتاريخ والوقت الدقيق:
  /// مثل: `MyAccounts_Auto_V2_11-Oct-2026 07:38:25.nexora`
  static String formatBackupFileName({
    bool auto = false,
    DateTime? timestamp,
    bool forFileSystem = false,
  }) {
    final dt = (timestamp ?? DateTime.now()).toLocal();
    const months = <String>[
      'Jan',
      'Feb',
      'Mar',
      'Apr',
      'May',
      'Jun',
      'Jul',
      'Aug',
      'Sep',
      'Oct',
      'Nov',
      'Dec',
    ];
    String two(int n) => n.toString().padLeft(2, '0');
    final day = two(dt.day);
    final mon = months[(dt.month - 1).clamp(0, 11)];
    final year = dt.year;
    final sep = forFileSystem ? '-' : ':';
    final timePart = '${two(dt.hour)}$sep${two(dt.minute)}$sep${two(dt.second)}';
    final kind = auto ? 'Auto' : 'Backup';
    return 'Almohaseb_${kind}_V2_$day-$mon-$year $timePart.nexora';
  }

  static String _safeWsFolder(String workspaceId) {
    final cleaned = workspaceId.trim().replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');
    return cleaned.isEmpty ? 'default' : cleaned;
  }

  static List<String> _candidatePublicBackupRoots() {
    if (Platform.environment.containsKey('FLUTTER_TEST')) {
      return const [];
    }
    if (Platform.isAndroid) {
      return const [
        '/storage/emulated/0/Download/AlmohasebPlus_Backups',
        '/storage/emulated/0/Documents/AlmohasebPlus_Backups',
      ];
    }
    final home = (Platform.environment['USERPROFILE'] ??
            Platform.environment['HOME'] ??
            '')
        .trim();
    if (home.isEmpty) return const [];
    return [
      p.join(home, 'Documents', 'AlmohasebPlus_Backups'),
    ];
  }

  /// يحاول فتح مجلد عام ظاهر للمستخدم للنسخ الاحتياطية مع احترام قيود
  /// Scoped Storage في أندرويد الحديث، ويعيد `null` تلقائياً عند التقييد.
  static Future<Directory?> preferredPublicBackupsDirectory({
    String? workspaceId,
    String? kind,
  }) async {
    for (final root in _candidatePublicBackupRoots()) {
      var targetPath = root;
      final cleanWs = workspaceId?.trim() ?? '';
      if (cleanWs.isNotEmpty) {
        targetPath = p.join(targetPath, _safeWsFolder(cleanWs));
      }
      final cleanKind = kind?.trim() ?? '';
      if (cleanKind.isNotEmpty) {
        targetPath = p.join(targetPath, cleanKind);
      }
      try {
        final dir = Directory(targetPath);
        await dir.create(recursive: true);
        final probe = File(
          p.join(
            dir.path,
            '.probe_${DateTime.now().microsecondsSinceEpoch}.tmp',
          ),
        );
        await probe.writeAsString('ok', flush: true);
        await probe.delete();
        return dir;
      } catch (e, st) {
        // التقييد من نظام التشغيل (Scoped Storage) -> نجرّب المسار التالي أو التراجع الداخلي
        DiagnosticLogger.instance.recordError('backup.c1', e, stackTrace: st);
      }
    }
    return null;
  }

  /// وصف مختصر لمجلد حفظ النسخ الفعلي (عام أو داخلي احتياطي).
  static Future<String> describeActiveBackupLocation(Repo repo) async {
    final wsId = await repo.activeWorkspaceId();
    final publicDir = await preferredPublicBackupsDirectory(
      workspaceId: wsId,
      kind: 'manual',
    );
    if (publicDir != null) {
      return publicDir.path;
    }
    final internalDir = await backupsDirectory(
      workspaceId: wsId,
      kind: 'manual',
    );
    return '${internalDir.path} (مجلد التطبيق المحمي)';
  }

  /// مجلد حفظ النسخ ولقطات الأمان المحلية (يدعم عزل المنشآت والنوع manual/auto).
  static Future<Directory> backupsDirectory({
    String? workspaceId,
    String? kind,
    bool preferPublic = false,
  }) async {
    if (debugBackupsDirectoryOverride != null) {
      await debugBackupsDirectoryOverride!.create(recursive: true);
      return debugBackupsDirectoryOverride!;
    }
    if (preferPublic) {
      final publicDir = await preferredPublicBackupsDirectory(
        workspaceId: workspaceId,
        kind: kind,
      );
      if (publicDir != null) return publicDir;
    }
    Directory base;
    try {
      base = await getApplicationDocumentsDirectory();
    } catch (_) {
      base = Directory.systemTemp;
    }
    var targetPath = p.join(base.path, 'backups');
    final cleanWs = workspaceId?.trim() ?? '';
    if (cleanWs.isNotEmpty) {
      targetPath = p.join(targetPath, _safeWsFolder(cleanWs));
    }
    final cleanKind = kind?.trim() ?? '';
    if (cleanKind.isNotEmpty) {
      targetPath = p.join(targetPath, cleanKind);
    }
    final dir = Directory(targetPath);
    await dir.create(recursive: true);
    return dir;
  }

  /// تدوير النسخ داخل مجلد محدد والاحتفاظ بعدد أقصى من النسخ الأحدث.
  static Future<void> pruneBackupFiles(
    Directory dir, {
    required int keepCount,
    bool Function(String name)? matcher,
  }) async {
    if (keepCount < 1 || !await dir.exists()) return;
    try {
      final files = <File>[];
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is! File) continue;
        final name = p.basename(entity.path);
        final lower = name.toLowerCase();
        if (!lower.endsWith('.nexora') && !lower.endsWith('.db')) continue;
        if (matcher != null && !matcher(name)) continue;
        files.add(entity);
      }
      if (files.length <= keepCount) return;
      final timed = <MapEntry<File, DateTime>>[];
      for (final f in files) {
        try {
          timed.add(MapEntry(f, await f.lastModified()));
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('backup.L554', e, stackTrace: st);
        }
      }
      timed.sort((a, b) => b.value.compareTo(a.value));
      for (final old in timed.skip(keepCount)) {
        try {
          await old.key.delete();
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('backup.L560', e, stackTrace: st);
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('backup.L562', e, stackTrace: st);
    }
  }

  /// إنشاء نسخة احتياطية محلية معزولة حسب المنشأة مع تدوير تلقائي:
  /// يدوي: حد أقصى 10 نسخ — تلقائي: حد أقصى 5 نسخ.
  static Future<File> saveScopedLocalBackup(
    Repo repo, {
    bool isAuto = false,
    String? password,
  }) async {
    final wsId = await repo.activeWorkspaceId();
    final kind = isAuto ? 'auto' : 'manual';
    final dir = await backupsDirectory(
      workspaceId: wsId,
      kind: kind,
      preferPublic: true,
    );
    final file = await createNexoraPackage(
      repo,
      outputDirectory: dir,
      isAuto: isAuto,
      password: password,
    );
    await pruneBackupFiles(
      dir,
      keepCount: isAuto ? 5 : 10,
      matcher: (n) => n.toLowerCase().endsWith('.nexora'),
    );
    try {
      await repo.setSetting(
        'lastLocalBackupAtMs',
        '${DateTime.now().millisecondsSinceEpoch}',
      );
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('backup.L593', e, stackTrace: st);
    }
    return file;
  }

  /// استعراض النسخ الاحتياطية المحلية الخاصة بالمنشأة النشطة مرتبة من الأحدث للأقدم.
  static Future<List<LocalBackupEntry>> listLocalBackups(Repo repo) async {
    final wsId = await repo.activeWorkspaceId();
    final out = <LocalBackupEntry>[];
    final seenPaths = <String>{};

    Future<void> scanDir(
      Directory dir,
      String kind, {
      bool legacyOnly = false,
      bool isPublic = false,
    }) async {
      if (!await dir.exists()) return;
      try {
        await for (final entity in dir.list(followLinks: false)) {
          if (entity is! File) continue;
          final rawPath = entity.path;
          String canonicalKey;
          try {
            canonicalKey = p.canonicalize(rawPath);
          } catch (_) {
            canonicalKey = rawPath;
          }
          if (!seenPaths.add(canonicalKey)) continue;
          final name = p.basename(rawPath);
          final lower = name.toLowerCase();
          if (!lower.endsWith('.nexora') && !lower.endsWith('.db')) continue;
          if (legacyOnly &&
              !name.startsWith('Almohaseb_') &&
              !name.startsWith('MyAccounts_') &&
              !name.startsWith(kSafetySnapshotBaseName)) {
            continue;
          }
          try {
            final stat = await entity.stat();
            final effectiveKind = name.startsWith(kSafetySnapshotBaseName)
                ? 'safety'
                : (kind == 'legacy' && name.contains('_Auto_') ? 'auto' : kind);
            out.add(LocalBackupEntry(
              file: entity,
              name: name,
              kind: effectiveKind,
              modifiedTime: stat.modified,
              sizeBytes: stat.size,
              workspaceId: wsId,
              isInPublicFolder: isPublic,
            ));
          } catch (e, st) {
            DiagnosticLogger.instance.recordError('backup.L644', e, stackTrace: st);
          }
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('backup.L646', e, stackTrace: st);
      }
    }

    if (debugBackupsDirectoryOverride != null) {
      await scanDir(debugBackupsDirectoryOverride!, 'manual');
    } else {
      final manualDir = await backupsDirectory(workspaceId: wsId, kind: 'manual');
      final autoDir = await backupsDirectory(workspaceId: wsId, kind: 'auto');
      final wsRootDir = await backupsDirectory(workspaceId: wsId);
      final legacyDir = await backupsDirectory();
      await scanDir(manualDir, 'manual');
      await scanDir(autoDir, 'auto');
      await scanDir(wsRootDir, 'safety');
      await scanDir(legacyDir, 'legacy', legacyOnly: true);

      // فحص المجلدات العامة أيضاً لظهور النسخ المنقولة أو المحفوظة خارجياً
      final wsFolder = _safeWsFolder(wsId);
      for (final root in _candidatePublicBackupRoots()) {
        await scanDir(Directory(p.join(root, wsFolder, 'manual')), 'manual',
            isPublic: true);
        await scanDir(Directory(p.join(root, wsFolder, 'auto')), 'auto',
            isPublic: true);
        await scanDir(Directory(p.join(root, wsFolder)), 'safety',
            isPublic: true);
        await scanDir(Directory(root), 'legacy',
            legacyOnly: true, isPublic: true);
      }
    }

    out.sort((a, b) => b.modifiedTime.compareTo(a.modifiedTime));
    return out;
  }

  /// 3. إنشاء حزمة محمية مضغوطة (.nexora) بصيغة Gzip:
  /// تتكون من:
  /// - `database.db`: مستخرجة عبر `VACUUM INTO` لدمج ملفات WAL المؤقتة بدون أي تلف.
  /// - `manifest.json`: يحتوي هوية المنشأة، الإصدار، إصدار المخطط، وتاريخ أحدث حركة.
  static Future<File> createNexoraPackage(
    Repo repo, {
    File? targetFile,
    Directory? outputDirectory,
    String? customFileName,
    bool isAuto = false,
    bool auto = false,
    bool isSafetySnapshot = false,
    String? password,
  }) async {
    final effectiveAuto = isAuto || auto;
    if (!isSafetySnapshot && !effectiveAuto) {
      if (!await canAccessBackupAndRestore(repo)) {
        throw const BackupRestoreException(
          'عمليات النسخ الاحتياطي متاحة حصراً لمدير المنشأة أو الحساب الفردي.',
        );
      }
    }

    final db = await repo.database;
    final workspaceId = await repo.activeWorkspaceId();
    final lastTx = await repo.latestTransactionTime();
    final nowUtc = DateTime.now().toUtc();

    final tempWorkDir =
        await Directory.systemTemp.createTemp('nexora_pkg_build_');
    try {
      final vacuumDbPath = p.join(tempWorkDir.path, 'database.db');
      final vacuumDbFile = File(vacuumDbPath);
      if (await vacuumDbFile.exists()) {
        await vacuumDbFile.delete();
      }

      // 1) استخراج نسخة نظيفة ومدمجة بالكامل عبر استعلام VACUUM INTO
      var vacuumSucceeded = false;
      try {
        final escapedPath = vacuumDbPath.replaceAll("'", "''");
        await db.execute("VACUUM INTO '$escapedPath'");
        vacuumSucceeded =
            await vacuumDbFile.exists() && await vacuumDbFile.length() > 0;
      } catch (_) {
        vacuumSucceeded = false;
      }

      if (!vacuumSucceeded) {
        // [BKP-M1] احتياط آمن إذا فشل VACUUM INTO مع التحقق الصارم من اكتمال wal_checkpoint
        final List<Map<String, Object?>> cpRows;
        try {
          cpRows = await db.rawQuery('PRAGMA wal_checkpoint(FULL)');
        } catch (e) {
          throw BackupRestoreException(
            'تعذّر تفريغ ملف WAL المؤقت قبل النسخ الاحتياطي: $e',
          );
        }
        if (cpRows.isNotEmpty) {
          final busy = (cpRows.first['busy'] as num?)?.toInt() ??
              (cpRows.first.values.first as num?)?.toInt() ??
              0;
          if (busy != 0) {
            throw const BackupRestoreException(
              'تعذّر تفريغ ملف WAL المؤقت لأن قاعدة البيانات مشغولة بقارئ نشط. أعد المحاولة بعد ثوانٍ.',
            );
          }
        }
        final srcPath = db.path;
        if (srcPath.isNotEmpty &&
            srcPath != ':memory:' &&
            !srcPath.contains('in_memory') &&
            await File(srcPath).exists()) {
          await File(srcPath).copy(vacuumDbPath);
        } else {
          throw const BackupRestoreException(
            'تعذّر استخراج ملف قاعدة البيانات عبر VACUUM INTO.',
          );
        }
      }

      // تجريد النسخة الاحتياطية من صور الأصناف لتكون خفيفة وسريعة النقل السحابي والمحلي
      // وتنظيف الحسابات المحذوفة ناعماً التي لا ترتبط بأي عمليات أو سندات نشطة لمنع عودتها عند الاستعادة
      try {
        final vacDb = await databaseFactory.openDatabase(vacuumDbPath);
        try {
          await vacDb.execute("UPDATE items SET image = '' WHERE COALESCE(image, '') != ''");
          final delAccRows = await vacDb.query(
            'accounts',
            columns: ['id'],
            where: "COALESCE(TRIM(deleted_at), '') <> '' AND LOWER(TRIM(deleted_at)) <> 'null'",
          );
          // [R3-C03] عدم الحذف الصلب لأي حساب محذوف منطقياً له مراجع قائمة أو سجلات
          // سلة المهملات أو حركات مخزون أو دفتر موظفين (حماية سلامة الاسترجاع والتدقيق).
          final existingTables = (await vacDb.rawQuery(
            "SELECT name FROM sqlite_master WHERE type = 'table'",
          ))
              .map((r) => '${r['name'] ?? ''}')
              .toSet();
          for (final ar in delAccRows) {
            final accId = (ar['id'] as num?)?.toInt();
            if (accId == null || accId <= 0) continue;
            final anyTx = Sqflite.firstIntValue(await vacDb.rawQuery(
                  'SELECT COUNT(*) FROM transactions WHERE account_id = ? OR from_id = ? OR to_id = ?',
                  [accId, accId, accId],
                )) ??
                0;
            final anyVouchers = Sqflite.firstIntValue(await vacDb.rawQuery(
                  'SELECT COUNT(*) FROM vouchers WHERE account_id = ?',
                  [accId],
                )) ??
                0;
            final anyStockMoves = Sqflite.firstIntValue(await vacDb.rawQuery(
                  'SELECT COUNT(*) FROM stock_moves WHERE account_id = ?',
                  [accId],
                )) ??
                0;
            final anyReminders = existingTables.contains('reminders')
                ? (Sqflite.firstIntValue(await vacDb.rawQuery(
                      'SELECT COUNT(*) FROM reminders WHERE account_id = ?',
                      [accId],
                    )) ??
                    0)
                : 0;
            final anyTrash = existingTables.contains('trash')
                ? (Sqflite.firstIntValue(await vacDb.rawQuery(
                      "SELECT COUNT(*) FROM trash WHERE entity = 'accounts' AND entity_id = ?",
                      ['$accId'],
                    )) ??
                    0)
                : 0;
            final anyEmpLedger = existingTables.contains('employee_ledger')
                ? (Sqflite.firstIntValue(await vacDb.rawQuery(
                      'SELECT COUNT(*) FROM employee_ledger WHERE account_id = ?',
                      [accId],
                    )) ??
                    0)
                : 0;
            if (anyTx > 0 ||
                anyVouchers > 0 ||
                anyStockMoves > 0 ||
                anyReminders > 0 ||
                anyTrash > 0 ||
                anyEmpLedger > 0) {
              continue;
            }
            await vacDb.delete('accounts', where: 'id = ?', whereArgs: [accId]);
          }
          final itemOps = await vacDb.query(
            'operations',
            columns: ['id', 'payload'],
            where: "entity_type = 'item' AND payload LIKE '%thumb_b64%'",
          );
          for (final opRow in itemOps) {
            final opId = opRow['id'] as String?;
            final rawPayload = opRow['payload'] as String?;
            if (opId == null || rawPayload == null || rawPayload.isEmpty) continue;
            try {
              final pMap = jsonDecode(rawPayload);
              if (pMap is Map && pMap.containsKey('thumb_b64')) {
                pMap.remove('thumb_b64');
                pMap['image'] = '';
                await vacDb.update(
                  'operations',
                  {'payload': jsonEncode(pMap)},
                  where: 'id = ?',
                  whereArgs: [opId],
                );
              }
            } catch (e) {
              debugPrint('BackupEngine createNexoraPackage thumb cleanup error: $e');
            }
          }
          await vacDb.execute('VACUUM');
        } finally {
          await vacDb.close();
        }
      } catch (e) {
        debugPrint('BackupEngine createNexoraPackage sanitize warning: $e');
      }

      final dbBytes = await vacuumDbFile.readAsBytes();

      // 2) بناء ملف manifest.json بالمواصفات المعمارية المطلوبة
      final manifest = BackupManifest(
        app: 'Nexora',
        version: kAppVersion,
        workspaceId: workspaceId,
        createdAt: nowUtc.toIso8601String(),
        schemaVersion: AppDatabase.schemaVersion,
        lastTransactionTime: lastTx?.toUtc().toIso8601String() ?? '',
      );
      final manifestJsonStr =
          const JsonEncoder.withIndent('  ').convert(manifest.toJson());
      final manifestBytes = utf8.encode(manifestJsonStr);

      // 3) حزم الملفين في أرشيف مضغوط بصيغة Gzip
      final archive = Archive()
        ..addFile(
          ArchiveFile('manifest.json', manifestBytes.length, manifestBytes),
        )
        ..addFile(
          ArchiveFile('database.db', dbBytes.length, dbBytes),
        );

      final tarBytes = TarEncoder().encode(archive);
      final gzBytes = const GZipEncoder().encode(tarBytes);

      final File outFile;
      if (targetFile != null) {
        outFile = targetFile;
      } else {
        Directory outDir;
        if (outputDirectory != null) {
          outDir = outputDirectory;
        } else {
          try {
            outDir = await getTemporaryDirectory();
          } catch (_) {
            outDir = Directory.systemTemp;
          }
        }
        final fileName = customFileName ??
            formatBackupFileName(auto: effectiveAuto, forFileSystem: true);
        outFile = File(p.join(outDir.path, fileName));
      }

      final trimmedPassword = (password ?? '').trim();
      final bytesToWrite = trimmedPassword.isNotEmpty
          ? encryptPackageBytes(gzBytes, trimmedPassword)
          : gzBytes;
      await outFile.parent.create(recursive: true);
      await outFile.writeAsBytes(bytesToWrite, flush: true);
      return outFile;
    } finally {
      try {
        if (await tempWorkDir.exists()) {
          await tempWorkDir.delete(recursive: true);
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('backup.L913', e, stackTrace: st);
      }
    }
  }

  /// يفحص ما إذا كانت المنشأة المحلية فارغة/جديدة تماماً (للسماح باستعادة نسخة المالك على هاتف جديد).
  static Future<bool> _isLocalWorkspaceFreshOrEmpty(
    Repo repo,
    DateTime? localLastTx,
  ) async {
    if (localLastTx != null) return false;
    try {
      final db = await repo.database;
      final accCount = await db.rawQuery(
        "SELECT COUNT(*) AS c FROM accounts WHERE COALESCE(deleted_at, '') = ''",
      );
      if (((accCount.first['c'] as num?)?.toInt() ?? 0) > 0) return false;
      final itemCount = await db.rawQuery(
        "SELECT COUNT(*) AS c FROM items WHERE COALESCE(deleted_at, '') = '' AND COALESCE(is_deleted, 0) = 0",
      );
      if (((itemCount.first['c'] as num?)?.toInt() ?? 0) > 0) return false;
      final voucherCount = await db.rawQuery(
        "SELECT COUNT(*) AS c FROM vouchers WHERE COALESCE(deleted_at, '') = ''",
      );
      if (((voucherCount.first['c'] as num?)?.toInt() ?? 0) > 0) return false;
      final moveCount = await db.rawQuery(
        "SELECT COUNT(*) AS c FROM stock_moves WHERE COALESCE(deleted_at, '') = ''",
      );
      if (((moveCount.first['c'] as num?)?.toInt() ?? 0) > 0) return false;
      final cbMoveCount = await db.rawQuery(
        "SELECT COUNT(*) AS c FROM cashbox_moves WHERE COALESCE(deleted_at, '') = ''",
      );
      if (((cbMoveCount.first['c'] as num?)?.toInt() ?? 0) > 0) return false;
      final cbCount = await db.rawQuery(
        "SELECT COUNT(*) AS c FROM cashboxes WHERE COALESCE(deleted_at, '') = ''",
      );
      if (((cbCount.first['c'] as num?)?.toInt() ?? 0) > 1) return false;
      final whCount = await db.rawQuery(
        "SELECT COUNT(*) AS c FROM warehouses WHERE COALESCE(deleted_at, '') = ''",
      );
      if (((whCount.first['c'] as num?)?.toInt() ?? 0) > 1) return false;
      final userCount = await db.rawQuery(
        "SELECT COUNT(*) AS c FROM users WHERE COALESCE(deleted_at, '') = ''",
      );
      if (((userCount.first['c'] as num?)?.toInt() ?? 0) > 1) return false;
      final groupRows = await db.query(
        'settings',
        columns: const <String>['value'],
        where: "key = 'sync.groupId'",
        limit: 1,
      );
      if (groupRows.isNotEmpty &&
          '${groupRows.first['value'] ?? ''}'.trim().isNotEmpty) {
        return false;
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  /// إنشاء لقطة الأمان التلقائية الصامتة قبل الاستعادة باسم:
  /// `Safety_Snapshot_Before_Restore.nexora` مع تنفيذ `PRAGMA wal_checkpoint(TRUNCATE)`
  /// والاحتفاظ بآخر لقطتي أمان لمنع الكتابة الفورية فوق اللقطة السليمة عند تكرار المحاولة.
  static Future<File> createSafetySnapshotBeforeRestore(
    Repo repo, {
    Directory? targetDir,
  }) async {
    try {
      final db = await repo.database;
      await db.rawQuery('PRAGMA wal_checkpoint(TRUNCATE)');
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('backup.L983', e, stackTrace: st);
    }

    final wsId = await repo.activeWorkspaceId();
    final dir = targetDir ?? await backupsDirectory(workspaceId: wsId);
    await dir.create(recursive: true);
    final snapshotFile =
        File(p.join(dir.path, '$kSafetySnapshotBaseName.nexora'));

    if (await snapshotFile.exists()) {
      try {
        final ts = DateTime.now().toUtc().millisecondsSinceEpoch;
        final rotatedFile = File(
          p.join(dir.path, '${kSafetySnapshotBaseName}_$ts.nexora'),
        );
        await snapshotFile.copy(rotatedFile.path);

        // الاحتفاظ بآخر لقطتي أمان مؤرختين بجانب اللقطة الأساسية الحالية
        final historical = <File>[];
        await for (final entity in dir.list(followLinks: false)) {
          if (entity is! File) continue;
          final name = p.basename(entity.path);
          if (name.startsWith('${kSafetySnapshotBaseName}_') &&
              name.endsWith('.nexora')) {
            historical.add(entity);
          }
        }
        if (historical.length > 2) {
          historical.sort((a, b) => p.basename(b.path).compareTo(p.basename(a.path)));
          for (final old in historical.skip(2)) {
            try {
              await old.delete();
            } catch (e, st) {
              DiagnosticLogger.instance.recordError('backup.L1014', e, stackTrace: st);
            }
          }
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('backup.L1017', e, stackTrace: st);
      }
    }

    return createNexoraPackage(
      repo,
      targetFile: snapshotFile,
      isSafetySnapshot: true,
    );
  }

  /// 4. فك ضغط الأرشيف مؤقتاً وقراءة `manifest.json` والتحقق من هوية المنشأة
  /// ومقارنة تاريخ أحدث حركة في النسخة مع تاريخ أحدث حركة في القاعدة المحلية.
  static Future<BackupInspectionResult> inspectBackupBytes(
    Repo repo,
    List<int> rawBytes, {
    SyncEngine? engine,
    SubscriptionState? sub,
    bool enforceSyncGuard = true,
    bool allowCrossWorkspace = false,
    String? password,
  }) async {
    if (!await canAccessBackupAndRestore(repo)) {
      throw const BackupRestoreException(
        'عمليات الاستيراد والاستعادة متاحة حصراً لمدير المنشأة أو الحساب الفردي.',
      );
    }
    if (enforceSyncGuard &&
        await isLiveCloudSyncActive(repo, engine: engine, sub: sub)) {
      throw const BackupRestoreException(kActiveSyncRestoreBlockedMessage);
    }
    if (rawBytes.isEmpty) {
      throw const BackupRestoreException('ملف النسخة الاحتياطية فارغ.');
    }

    final currentWorkspaceId = await repo.activeWorkspaceId();
    final localLastTx = await repo.latestTransactionTime();
    final isFreshLocal =
        allowCrossWorkspace || await _isLocalWorkspaceFreshOrEmpty(repo, localLastTx);

    // إن كانت الحزمة مشفّرة بصيغة NXENC1، نفك تشفيرها أولاً بكلمة المرور
    final effectiveBytes = isEncryptedPackageBytes(rawBytes)
        ? decryptPackageBytes(rawBytes, password)
        : rawBytes;

    // التحقق مما إذا كان الملف بصيغة Gzip (.nexora المحمية) أو JSON قديم
    final isGzip = effectiveBytes.length >= 2 &&
        effectiveBytes[0] == 0x1f &&
        effectiveBytes[1] == 0x8b;

    if (isGzip) {
      final tempExtractDir =
          await Directory.systemTemp.createTemp('nexora_pkg_inspect_');
      try {
        final decompressed = const GZipDecoder().decodeBytes(effectiveBytes);
        final archive = TarDecoder().decodeBytes(decompressed);

        ArchiveFile? manifestEntry;
        ArchiveFile? dbEntry;
        for (final entry in archive.files) {
          if (!entry.isFile) continue;
          final base = p.basename(entry.name);
          if (base == 'manifest.json') {
            manifestEntry = entry;
          } else if (base == 'database.db') {
            dbEntry = entry;
          }
        }

        if (manifestEntry == null) {
          throw const BackupRestoreException(
            'حزمة .nexora تالفة: ملف manifest.json مفقود داخل الأرشيف.',
          );
        }
        if (dbEntry == null) {
          throw const BackupRestoreException(
            'حزمة .nexora تالفة: ملف database.db مفقود داخل الأرشيف.',
          );
        }

        final manifestText =
            utf8.decode(manifestEntry.content as List<int>).trim();
        final decodedManifest = jsonDecode(manifestText);
        if (decodedManifest is! Map) {
          throw const BackupRestoreException('بنية manifest.json غير صالحة.');
        }
        final decodedManifestMap = Map<String, dynamic>.from(decodedManifest);
        final hasExplicitManifestSchema =
            decodedManifestMap['schema_version'] != null ||
                decodedManifestMap['db_version'] != null;
        final manifest = BackupManifest.fromJson(decodedManifestMap);
        _validateSchemaVersion(manifest.schemaVersion);

        // التحقق من هوية المنشأة (workspace_id) مع السماح بالاستعادة على هاتف جديد فارغ أو عند تفعيل allowCrossWorkspace
        if (!isFreshLocal &&
            manifest.workspaceId.isNotEmpty &&
            currentWorkspaceId.isNotEmpty &&
            currentWorkspaceId != 'default' &&
            manifest.workspaceId != currentWorkspaceId) {
          throw BackupWorkspaceMismatchException(
            backupWorkspaceId: manifest.workspaceId,
            currentWorkspaceId: currentWorkspaceId,
          );
        }

        final extractedDbFile = File(p.join(tempExtractDir.path, 'database.db'));
        final dbContent = dbEntry.content as List<int>;
        if (!_hasValidSqliteHeader(dbContent)) {
          throw const BackupRestoreException(
            'ملف قاعدة البيانات داخل الحزمة تالف أو ليس بصيغة SQLite 3 صالحة.',
          );
        }
        await extractedDbFile.writeAsBytes(dbContent, flush: true);

        // فحص سلامة قاعدة البيانات المستخرجة وقراءة أحدث حركة فعلية بداخلها
        DateTime? embeddedDbLatestTx;
        int dbUserVersion = 0;
        Database? inspectDb;
        try {
          inspectDb = await databaseFactory.openDatabase(
            extractedDbFile.path,
            options: OpenDatabaseOptions(readOnly: true),
          );
          final checkRows = await inspectDb.rawQuery('PRAGMA quick_check');
          if (checkRows.isNotEmpty) {
            final status = '${checkRows.first.values.first ?? ''}'.trim().toLowerCase();
            if (status.isNotEmpty && status != 'ok') {
              throw BackupRestoreException(
                'ملف قاعدة البيانات داخل الحزمة تالف (فشل فحص السلامة: $status).',
              );
            }
          }
          dbUserVersion = await _readSqliteUserVersion(inspectDb);
          _validateSchemaVersion(dbUserVersion);
          embeddedDbLatestTx = await Repo.latestTransactionTimeFromDb(inspectDb);
        } catch (e) {
          if (e is BackupRestoreException) rethrow;
          throw BackupRestoreException(
            'ملف قاعدة البيانات داخل الحزمة غير صالح للقراءة: $e',
          );
        } finally {
          if (inspectDb != null && inspectDb.isOpen) {
            try {
              await inspectDb.close();
            } catch (e, st) {
              DiagnosticLogger.instance.recordError('backup.L1153', e, stackTrace: st);
            }
          }
        }

        final effectiveSchemaVersion = hasExplicitManifestSchema
            ? (dbUserVersion > 0 && dbUserVersion < manifest.schemaVersion
                ? dbUserVersion
                : manifest.schemaVersion)
            : (dbUserVersion > 0 ? dbUserVersion : manifest.schemaVersion);
        final effectiveManifest = effectiveSchemaVersion == manifest.schemaVersion
            ? manifest
            : BackupManifest(
                app: manifest.app,
                version: manifest.version,
                workspaceId: manifest.workspaceId,
                createdAt: manifest.createdAt,
                schemaVersion: effectiveSchemaVersion,
                lastTransactionTime: manifest.lastTransactionTime,
              );
        final schemaNotice = _schemaUpgradeNotice(effectiveSchemaVersion);

        final effectiveTxDate =
            embeddedDbLatestTx != null &&
                    effectiveManifest.lastTransactionDate != null
                ? (embeddedDbLatestTx.isAfter(effectiveManifest.lastTransactionDate!)
                    ? embeddedDbLatestTx
                    : effectiveManifest.lastTransactionDate)
                : (embeddedDbLatestTx ?? effectiveManifest.lastTransactionDate);
        final backupCompareTime =
            effectiveTxDate ?? effectiveManifest.createdAtDate;
        final isOutdated = _isBackupOlder(
          backupTime: backupCompareTime,
          localLastTxTime: localLastTx,
          backupHasTx: effectiveTxDate != null,
        );

        return BackupInspectionResult(
          manifest: effectiveManifest,
          extractedDbFile: extractedDbFile,
          tempDir: tempExtractDir,
          localLastTransactionTime: localLastTx,
          backupComparisonTime: backupCompareTime,
          isOutdated: isOutdated,
          requiresSchemaUpgrade: schemaNotice != null,
          schemaUpgradeWarning: schemaNotice,
        );
      } catch (e) {
        try {
          if (await tempExtractDir.exists()) {
            await tempExtractDir.delete(recursive: true);
          }
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('backup.L1204', e, stackTrace: st);
        }
        if (e is BackupRestoreException) rethrow;
        throw BackupRestoreException('تعذّر قراءة حزمة النسخة الاحتياطية: $e');
      }
    }

    if (_hasValidSqliteHeader(rawBytes)) {
      final tempExtractDir =
          await Directory.systemTemp.createTemp('nexora_db_inspect_');
      try {
        final extractedDbFile = File(p.join(tempExtractDir.path, 'database.db'));
        await extractedDbFile.writeAsBytes(rawBytes, flush: true);

        DateTime? embeddedDbLatestTx;
        int dbUserVersion = 0;
        String detectedWsId = currentWorkspaceId;
        Database? inspectDb;
        try {
          inspectDb = await databaseFactory.openDatabase(
            extractedDbFile.path,
            options: OpenDatabaseOptions(readOnly: true),
          );
          final checkRows = await inspectDb.rawQuery('PRAGMA quick_check');
          if (checkRows.isNotEmpty) {
            final status =
                '${checkRows.first.values.first ?? ''}'.trim().toLowerCase();
            if (status.isNotEmpty && status != 'ok') {
              throw BackupRestoreException(
                'ملف قاعدة البيانات تالف (فشل فحص السلامة: $status).',
              );
            }
          }
          dbUserVersion = await _readSqliteUserVersion(inspectDb);
          _validateSchemaVersion(dbUserVersion);
          try {
            final wsRows = await inspectDb.query(
              'settings',
              columns: ['value'],
              where: 'key = ?',
              whereArgs: ['sync.groupId'],
              limit: 1,
            );
            if (wsRows.isNotEmpty) {
              final v = '${wsRows.first['value'] ?? ''}'.trim();
              if (v.isNotEmpty) detectedWsId = v;
            }
          } catch (e, st) {
            DiagnosticLogger.instance.recordError('backup.L1250', e, stackTrace: st);
          }
          embeddedDbLatestTx = await Repo.latestTransactionTimeFromDb(inspectDb);
        } catch (e) {
          if (e is BackupRestoreException) rethrow;
          throw BackupRestoreException(
            'ملف قاعدة البيانات غير صالح للقراءة: $e',
          );
        } finally {
          if (inspectDb != null && inspectDb.isOpen) {
            try {
              await inspectDb.close();
            } catch (e, st) {
              DiagnosticLogger.instance.recordError('backup.L1261', e, stackTrace: st);
            }
          }
        }

        if (!isFreshLocal &&
            detectedWsId.isNotEmpty &&
            currentWorkspaceId.isNotEmpty &&
            currentWorkspaceId != 'default' &&
            detectedWsId != currentWorkspaceId) {
          throw BackupWorkspaceMismatchException(
            backupWorkspaceId: detectedWsId,
            currentWorkspaceId: currentWorkspaceId,
          );
        }

        final effectiveSchema =
            dbUserVersion > 0 ? dbUserVersion : AppDatabase.schemaVersion;
        final schemaNotice = _schemaUpgradeNotice(effectiveSchema);
        final nowIso = DateTime.now().toUtc().toIso8601String();
        final manifest = BackupManifest(
          app: 'Nexora',
          version: kAppVersion,
          workspaceId: detectedWsId,
          createdAt: embeddedDbLatestTx?.toUtc().toIso8601String() ?? nowIso,
          schemaVersion: effectiveSchema,
          lastTransactionTime:
              embeddedDbLatestTx?.toUtc().toIso8601String() ?? '',
        );
        final backupCompareTime =
            embeddedDbLatestTx ?? manifest.createdAtDate;
        final isOutdated = _isBackupOlder(
          backupTime: backupCompareTime,
          localLastTxTime: localLastTx,
          backupHasTx: embeddedDbLatestTx != null,
        );

        return BackupInspectionResult(
          manifest: manifest,
          extractedDbFile: extractedDbFile,
          tempDir: tempExtractDir,
          localLastTransactionTime: localLastTx,
          backupComparisonTime: backupCompareTime,
          isOutdated: isOutdated,
          requiresSchemaUpgrade: schemaNotice != null,
          schemaUpgradeWarning: schemaNotice,
        );
      } catch (e) {
        try {
          if (await tempExtractDir.exists()) {
            await tempExtractDir.delete(recursive: true);
          }
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('backup.L1312', e, stackTrace: st);
        }
        if (e is BackupRestoreException) rethrow;
        throw BackupRestoreException('تعذّر قراءة ملف قاعدة البيانات: $e');
      }
    }

    // التوافق الخلفي مع ملفات JSON القديمة إن وجدت
    try {
      var text = utf8.decode(rawBytes);
      if (text.startsWith('\uFEFF')) text = text.substring(1);
      final decoded = jsonDecode(text);
      if (decoded is! Map) {
        throw const BackupRestoreException('ملف النسخة الاحتياطية غير صالح.');
      }
      final map = Map<String, Object?>.from(decoded);
      final wsId =
          '${map['workspace_id'] ?? map['workspaceId'] ?? currentWorkspaceId}'
              .trim();
      if (!isFreshLocal &&
          wsId.isNotEmpty &&
          currentWorkspaceId.isNotEmpty &&
          currentWorkspaceId != 'default' &&
          map.containsKey('workspace_id') &&
          wsId != currentWorkspaceId) {
        throw BackupWorkspaceMismatchException(
          backupWorkspaceId: wsId,
          currentWorkspaceId: currentWorkspaceId,
        );
      }

      DateTime? backupLatestTx;
      final dataMap = map['data'];
      if (dataMap is Map && dataMap['transactions'] is List) {
        for (final row in (dataMap['transactions'] as List)) {
          if (row is Map) {
            if ('${row['deleted_at'] ?? ''}'.trim().isNotEmpty) continue;
            for (final k in ['updated_at', 'created_at', 'date']) {
              final dt = DateTime.tryParse('${row[k] ?? ''}'.trim());
              if (dt != null &&
                  (backupLatestTx == null || dt.isAfter(backupLatestTx))) {
                backupLatestTx = dt;
              }
            }
          }
        }
      }

      final createdAtStr =
          '${map['created_at'] ?? DateTime.now().toUtc().toIso8601String()}'
              .trim();
      final manifest = BackupManifest(
        app: 'Nexora',
        version: '${map['version'] ?? kAppVersion}',
        workspaceId: wsId,
        createdAt: createdAtStr,
        schemaVersion:
            (map['schema_version'] as num?)?.toInt() ??
            (map['db_version'] as num?)?.toInt() ??
            AppDatabase.schemaVersion,
        lastTransactionTime: backupLatestTx?.toUtc().toIso8601String() ??
            '${map['last_transaction_time'] ?? ''}',
      );
      _validateSchemaVersion(manifest.schemaVersion);
      final schemaNotice = _schemaUpgradeNotice(manifest.schemaVersion);

      final compareTime = manifest.effectiveComparisonDate;
      final isOutdated = _isBackupOlder(
        backupTime: compareTime,
        localLastTxTime: localLastTx,
        backupHasTx: manifest.lastTransactionDate != null,
      );

      return BackupInspectionResult(
        manifest: manifest,
        legacyJsonPayload: map,
        localLastTransactionTime: localLastTx,
        backupComparisonTime: compareTime,
        isOutdated: isOutdated,
        requiresSchemaUpgrade: schemaNotice != null,
        schemaUpgradeWarning: schemaNotice,
      );
    } catch (e) {
      if (e is BackupRestoreException) rethrow;
      throw BackupRestoreException('ملف النسخة الاحتياطية غير صالح: $e');
    }
  }

  /// فحص ملف نسخة احتياطية من القرص مباشرة.
  static Future<BackupInspectionResult> inspectBackupFile(
    Repo repo,
    File file, {
    SyncEngine? engine,
    SubscriptionState? sub,
    bool enforceSyncGuard = true,
    bool allowCrossWorkspace = false,
    String? password,
  }) async {
    if (!await file.exists()) {
      throw const BackupRestoreException('ملف النسخة الاحتياطية غير موجود.');
    }
    final bytes = await file.readAsBytes();
    return inspectBackupBytes(
      repo,
      bytes,
      engine: engine,
      sub: sub,
      enforceSyncGuard: enforceSyncGuard,
      allowCrossWorkspace: allowCrossWorkspace,
      password: password,
    );
  }

  /// فحص ملف الحزمة `.nexora` (صيغة مساعدة متوافقة مع واجهة الاستعادة والاختبارات).
  static Future<BackupInspectionResult> inspectPackage(
    File file,
    Repo repo, {
    SyncEngine? syncEngine,
    SubscriptionState? sub,
    bool enforceSyncGuard = true,
    bool allowCrossWorkspace = false,
    String? password,
  }) =>
      inspectBackupFile(
        repo,
        file,
        engine: syncEngine,
        sub: sub,
        enforceSyncGuard: enforceSyncGuard,
        allowCrossWorkspace: allowCrossWorkspace,
        password: password,
      );

  static bool _isBackupOlder({
    required DateTime? backupTime,
    required DateTime? localLastTxTime,
    required bool backupHasTx,
  }) {
    if (localLastTxTime == null) return false;
    if (!backupHasTx && backupTime == null) return true;
    if (backupTime == null) return false;
    return backupTime.toUtc().isBefore(localLastTxTime.toUtc());
  }

  /// تنفيذ الاستعادة من نتيجة الفحص مع دعم كتابة التأكيد الصريح ومجلد لقطة الأمان.
  static Future<BackupRestoreResult> restoreFromInspection({
    required BackupInspectionResult inspection,
    required Repo repo,
    SyncEngine? syncEngine,
    SubscriptionState? sub,
    String? explicitConfirmationText,
    Directory? safetySnapshotDirectory,
    bool allowCrossWorkspace = false,
    bool enforceSyncGuard = true,
  }) {
    final trimmed = explicitConfirmationText?.trim() ?? '';
    final isConfirmed = trimmed == 'استعادة' ||
        trimmed == 'موافق' ||
        trimmed.toUpperCase() == 'RESTORE' ||
        trimmed.toUpperCase() == 'CONFIRM';
    return executeRestore(
      repo,
      inspection,
      engine: syncEngine,
      sub: sub,
      confirmedOutdated: isConfirmed,
      safetySnapshotDirectory: safetySnapshotDirectory,
      allowCrossWorkspace: allowCrossWorkspace,
      enforceSyncGuard: enforceSyncGuard,
    );
  }

  /// 5. تنفيذ الاستعادة الكاملة بأمان:
  /// - التحقق من الصلاحيات وعدم وجود مزامنة نشطة.
  /// - التحقق من تأكيد المدير إذا كانت النسخة أقدم من البيانات الحالية.
  /// - أخذ لقطة الأمان الصامتة `Safety_Snapshot_Before_Restore` قبل الاستبدال.
  /// - استبدال ملف قاعدة البيانات، إعادة فتح الاتصال، وتحديث حالة المستودع.
  static Future<BackupRestoreResult> executeRestore(
    Repo repo,
    BackupInspectionResult inspection, {
    SyncEngine? engine,
    SubscriptionState? sub,
    bool confirmedOutdated = false,
    Directory? safetySnapshotDirectory,
    bool allowCrossWorkspace = false,
    bool enforceSyncGuard = true,
  }) async {
    if (!await canAccessBackupAndRestore(repo)) {
      throw const BackupRestoreException(
        'عمليات الاستيراد والاستعادة متاحة حصراً لمدير المنشأة أو الحساب الفردي.',
      );
    }
    if (enforceSyncGuard &&
        await isLiveCloudSyncActive(repo, engine: engine, sub: sub)) {
      throw const BackupRestoreException(kActiveSyncRestoreBlockedMessage);
    }

    _validateSchemaVersion(inspection.manifest.schemaVersion);
    final extractedDb = inspection.extractedDbFile;
    if (extractedDb != null && await extractedDb.exists()) {
      Database? probeDb;
      try {
        probeDb = await databaseFactory.openDatabase(
          extractedDb.path,
          options: OpenDatabaseOptions(readOnly: true),
        );
        final dbVer = await _readSqliteUserVersion(probeDb);
        _validateSchemaVersion(dbVer);
      } catch (e) {
        if (e is BackupRestoreException) rethrow;
      } finally {
        if (probeDb != null && probeDb.isOpen) {
          try {
            await probeDb.close();
          } catch (e, st) {
            DiagnosticLogger.instance.recordError('backup.L1521', e, stackTrace: st);
          }
        }
      }
    }

    final liveLocalLastTx =
        await repo.latestTransactionTime() ?? inspection.localLastTransactionTime;
    final isFreshLocal =
        allowCrossWorkspace || await _isLocalWorkspaceFreshOrEmpty(repo, liveLocalLastTx);

    if (!isFreshLocal) {
      final currentWorkspaceId = await repo.activeWorkspaceId();
      final backupWsId = inspection.manifest.workspaceId.trim();
      if (backupWsId.isNotEmpty &&
          currentWorkspaceId.isNotEmpty &&
          currentWorkspaceId != 'default' &&
          backupWsId != currentWorkspaceId) {
        throw BackupWorkspaceMismatchException(
          backupWorkspaceId: backupWsId,
          currentWorkspaceId: currentWorkspaceId,
        );
      }
    }
    final backupCompareTime =
        inspection.backupComparisonTime ?? inspection.manifest.effectiveComparisonDate;
    final isCurrentlyOutdated = inspection.isOutdated ||
        _isBackupOlder(
          backupTime: backupCompareTime,
          localLastTxTime: liveLocalLastTx,
          backupHasTx: inspection.manifest.lastTransactionDate != null ||
              inspection.backupComparisonTime != null,
        );

    if (isCurrentlyOutdated && !confirmedOutdated) {
      throw BackupOutdatedConflictException(
        backupTime: backupCompareTime ?? DateTime.now(),
        currentLastTxTime: liveLocalLastTx ?? DateTime.now(),
      );
    }

    // 1) لقطة الأمان التلقائية الصامتة قبل الاستبدال مباشرة
    final File safetySnapshot = await createSafetySnapshotBeforeRestore(
      repo,
      targetDir: safetySnapshotDirectory,
    );

    final wasEngineStarted = engine?.hasStarted ?? false;
    try {
      engine?.stop();
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('backup.L1570', e, stackTrace: st);
    }

    var beganFileReplace = false;
    var rollbackFailed = false;
    var restoreSucceeded = false;
    try {
      int restoredCount = 0;
      if (inspection.extractedDbFile != null) {
        final dbFile = inspection.extractedDbFile!;
        beganFileReplace = true;
        final reopenedDb = await repo.replaceDatabaseFile(
          dbFile,
          workspaceId: inspection.manifest.workspaceId,
        );
        // حساب إجمالي السجلات المستعادة لعرضها للمستخدم
        for (final table in [
          'accounts',
          'transactions',
          'vouchers',
          'items',
          'item_categories',
          'sections',
        ]) {
          try {
            final r =
                await reopenedDb.rawQuery('SELECT COUNT(*) AS c FROM $table');
            restoredCount += (r.first['c'] as num?)?.toInt() ?? 0;
          } catch (e, st) {
            DiagnosticLogger.instance.recordError('backup.L1597', e, stackTrace: st);
          }
        }
      } else if (inspection.legacyJsonPayload != null) {
        restoredCount = await repo.importAll(
          inspection.legacyJsonPayload!,
          allowCrossFingerprint: allowCrossWorkspace,
        );
      } else {
        throw const BackupRestoreException('لا توجد بيانات قابلة للاستعادة.');
      }

      try {
        await repo.ensureOrgLogoFileMaterialized();
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('backup.L1610', e, stackTrace: st);
      }

      restoreSucceeded = true;
      return BackupRestoreResult(
        manifest: inspection.manifest,
        safetySnapshotFile: safetySnapshot,
        restoredRecordsCount: restoredCount,
      );
    } catch (e) {
      // [BKP-H1] محاولة تراجع تلقائي آمن إلى لقطة الأمان فقط إذا فشل الاستبدال بعد تجاوز الفحص
      if (beganFileReplace &&
          e is! BackupImportException &&
          await safetySnapshot.exists()) {
        BackupInspectionResult? rollbackInspection;
        try {
          rollbackInspection = await inspectBackupFile(
            repo,
            safetySnapshot,
            enforceSyncGuard: false,
            allowCrossWorkspace: true,
          );
          final safeDbFile = rollbackInspection.extractedDbFile;
          if (safeDbFile != null && await safeDbFile.exists()) {
            await repo.replaceDatabaseFile(
              safeDbFile,
              workspaceId: rollbackInspection.manifest.workspaceId,
            );
          }
        } catch (_) {
          rollbackFailed = true;
          // نُبقي الخطأ الأصلي هو الظاهر للمستخدم مع توفر ملف safetySnapshot
        } finally {
          await rollbackInspection?.dispose();
        }
      }
      rethrow;
    } finally {
      // [LED-H2] إعادة تشغيل محرك المزامنة فقط إذا فشل الاستبدال وتراجع بأمان أو في الوضع الفردي،
      // حتى لا يُعاد تشغيل المزامنة عميانياً على قاعدة مستبدلة مرتبطة بمجموعة سحابية.
      if (wasEngineStarted && engine != null && !rollbackFailed) {
        var shouldRestart = !restoreSucceeded;
        if (!shouldRestart) {
          try {
            shouldRestart = (await repo.workspaceMode()) == 'standalone';
          } catch (_) {
            shouldRestart = false;
          }
        }
        if (shouldRestart) {
          try {
            await engine.start();
          } catch (e, st) {
            DiagnosticLogger.instance.recordError('backup.L1661', e, stackTrace: st);
          }
        }
      }
      await inspection.dispose();
    }
  }

  // ══════════════════════════════════════════════════════════════════════════
  // تشفير حزم .nexora (Encrypt-then-MAC: SHA-256 KDF + CTR + HMAC-SHA256)
  // ══════════════════════════════════════════════════════════════════════════
  static const List<int> _encMagic = <int>[0x4E, 0x58, 0x45, 0x4E, 0x43, 0x31]; // NXENC1
  static const int _encSaltLen = 16;
  static const int _encNonceLen = 16;
  static const int _encTagLen = 32;
  static const int _encKdfRounds = 10000;
  static const String kLocalAutoPassEncKey = 'backup.local_auto_pass_enc';
  static const String kLastCompactMsKey = 'backup.last_compact_ms';
  static const int _localAutoIntervalMs = 24 * 60 * 60 * 1000;
  static const int _localReminderIntervalMs = 3 * 24 * 60 * 60 * 1000;
  static const int _localCompactIntervalMs = 7 * 24 * 60 * 60 * 1000;

  /// حفظ أو مسح كلمة مرور تشفير النسخ المحلي التلقائي (تُخزَّن معمّاة عبر TokenCipher).
  static Future<void> setLocalAutoBackupPassword(
    Repo repo,
    String? password,
  ) async {
    final trimmed = (password ?? '').trim();
    if (trimmed.isEmpty) {
      await repo.setSetting(kLocalAutoPassEncKey, '');
      return;
    }
    final sealed = await TokenCipher.protect(trimmed);
    await repo.setSetting(kLocalAutoPassEncKey, sealed);
  }

  /// هل تم تفعيل كلمة مرور لتشفير النسخ المحلي التلقائي؟
  static Future<bool> hasLocalAutoBackupPassword(Repo repo) async {
    final raw = ((await repo.getSetting(kLocalAutoPassEncKey)) ?? '').trim();
    return raw.isNotEmpty;
  }

  /// هل يبدأ الملف بترويسة التشفير المعتمدة `NXENC1`؟
  static bool isEncryptedPackageBytes(List<int> rawBytes) {
    if (rawBytes.length < _encMagic.length) return false;
    for (var i = 0; i < _encMagic.length; i++) {
      if (rawBytes[i] != _encMagic[i]) return false;
    }
    return true;
  }

  static List<int> _deriveMasterKey(String password, List<int> salt) {
    final pwdBytes = utf8.encode(password);
    var acc = sha256.convert(<int>[...salt, ...pwdBytes]).bytes;
    final roundBuf = Uint8List(4);
    for (var i = 0; i < _encKdfRounds; i++) {
      roundBuf[0] = i & 0xFF;
      roundBuf[1] = (i >> 8) & 0xFF;
      roundBuf[2] = (i >> 16) & 0xFF;
      roundBuf[3] = (i >> 24) & 0xFF;
      acc = sha256.convert(<int>[...acc, ...salt, ...pwdBytes, ...roundBuf]).bytes;
    }
    return acc;
  }

  static List<int> _xorCtrStream(
    List<int> data,
    List<int> encKey,
    List<int> nonce,
  ) {
    final out = Uint8List(data.length);
    final counter = Uint8List(4);
    var offset = 0;
    var blockIndex = 0;
    while (offset < data.length) {
      counter[0] = blockIndex & 0xFF;
      counter[1] = (blockIndex >> 8) & 0xFF;
      counter[2] = (blockIndex >> 16) & 0xFF;
      counter[3] = (blockIndex >> 24) & 0xFF;
      final stream = sha256.convert(<int>[...encKey, ...nonce, ...counter]).bytes;
      for (var i = 0; i < stream.length && offset < data.length; i++) {
        out[offset] = data[offset] ^ stream[i];
        offset++;
      }
      blockIndex++;
    }
    return out;
  }

  static bool _constantTimeEquals(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a[i] ^ b[i];
    }
    return diff == 0;
  }

  /// تشفير بايتات حزمة `.nexora` المضغوطة بكلمة مرور باستخدام Encrypt-then-MAC.
  static List<int> encryptPackageBytes(List<int> plainBytes, String password) {
    final trimmed = password.trim();
    if (trimmed.isEmpty) {
      throw const BackupRestoreException('يرجى إدخال كلمة مرور صالحة للتشفير.');
    }
    final rng = Random.secure();
    final salt = List<int>.generate(_encSaltLen, (_) => rng.nextInt(256));
    final nonce = List<int>.generate(_encNonceLen, (_) => rng.nextInt(256));
    final masterKey = _deriveMasterKey(trimmed, salt);
    final encKey = Hmac(sha256, masterKey)
        .convert(utf8.encode('nexora-backup-enc-v1'))
        .bytes;
    final macKey = Hmac(sha256, masterKey)
        .convert(utf8.encode('nexora-backup-mac-v1'))
        .bytes;
    final cipher = _xorCtrStream(plainBytes, encKey, nonce);
    final headerAndCipher = <int>[..._encMagic, ...salt, ...nonce, ...cipher];
    final tag = Hmac(sha256, macKey).convert(headerAndCipher).bytes;
    return <int>[...headerAndCipher, ...tag];
  }

  /// فك تشفير بايتات حزمة `.nexora` المشفّرة مع التحقق الثابت زمنياً من HMAC.
  static List<int> decryptPackageBytes(List<int> rawBytes, String? password) {
    if (!isEncryptedPackageBytes(rawBytes)) return rawBytes;
    final trimmed = (password ?? '').trim();
    if (trimmed.isEmpty) {
      throw const BackupPasswordRequiredException();
    }
    final minLen = _encMagic.length + _encSaltLen + _encNonceLen + _encTagLen;
    if (rawBytes.length < minLen) {
      throw const BackupWrongPasswordException(
        'ملف النسخة الاحتياطية المشفّر تالف أو غير مكتمل.',
      );
    }
    final saltStart = _encMagic.length;
    final nonceStart = saltStart + _encSaltLen;
    final cipherStart = nonceStart + _encNonceLen;
    final tagStart = rawBytes.length - _encTagLen;

    final salt = rawBytes.sublist(saltStart, nonceStart);
    final nonce = rawBytes.sublist(nonceStart, cipherStart);
    final cipher = rawBytes.sublist(cipherStart, tagStart);
    final tag = rawBytes.sublist(tagStart);
    final headerAndCipher = rawBytes.sublist(0, tagStart);

    final masterKey = _deriveMasterKey(trimmed, salt);
    final encKey = Hmac(sha256, masterKey)
        .convert(utf8.encode('nexora-backup-enc-v1'))
        .bytes;
    final macKey = Hmac(sha256, masterKey)
        .convert(utf8.encode('nexora-backup-mac-v1'))
        .bytes;
    final expectedTag = Hmac(sha256, macKey).convert(headerAndCipher).bytes;
    if (!_constantTimeEquals(tag, expectedTag)) {
      throw const BackupWrongPasswordException();
    }
    return _xorCtrStream(cipher, encKey, nonce);
  }

  // ══════════════════════════════════════════════════════════════════════════
  // النسخ المحلي التلقائي اليومي، التذكير المستقل، وضغط قاعدة البيانات
  // ══════════════════════════════════════════════════════════════════════════
  static Future<bool> _isPureLocalStandalone(Repo repo) async {
    try {
      final st = await repo.settings();
      final mode = await repo.workspaceMode();
      final acctType = st['account.type'];
      final email = (st['account.email'] ?? st['email'] ?? '').trim();
      return mode == 'standalone' &&
          (isLocalStandaloneAccountType(acctType) || email.isEmpty);
    } catch (e, st) {
      DiagnosticLogger.instance.recordError(
        'backup.isPureLocalStandalone',
        e,
        stackTrace: st,
      );
      return false;
    }
  }

  /// إنشاء نسخة محلية تلقائية يومية في الوضع المحلي المستقل (الاحتفاظ بآخر 5 نسخ).
  static Future<File?> maybeRunLocalAutoBackup(Repo repo) async {
    try {
      if (!await _isPureLocalStandalone(repo)) return null;
      final enabled =
          ((await repo.getSetting('backup.local_auto_enabled')) ?? '1').trim();
      if (enabled == '0') return null;

      final lastRaw =
          ((await repo.getSetting('lastLocalBackupAtMs')) ?? '').trim();
      final lastMs = int.tryParse(lastRaw) ?? 0;
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      if (lastMs > 0 && nowMs - lastMs < _localAutoIntervalMs) return null;

      String? autoPassword;
      final encPass =
          ((await repo.getSetting(kLocalAutoPassEncKey)) ?? '').trim();
      if (encPass.isNotEmpty) {
        final plain = (await TokenCipher.reveal(encPass)).trim();
        if (plain.isNotEmpty) {
          autoPassword = plain;
        }
      }
      return await saveScopedLocalBackup(
        repo,
        isAuto: true,
        password: autoPassword,
      );
    } catch (e, st) {
      DiagnosticLogger.instance.recordError(
        'backup.maybeRunLocalAutoBackup',
        e,
        stackTrace: st,
      );
      return null;
    }
  }

  /// ضغط وتنظيف أسبوعي تلقائي لقاعدة البيانات في الوضع المحلي المستقل.
  static Future<LocalCompactionResult?> maybeRunWeeklyLocalCompaction(
    Repo repo,
  ) async {
    try {
      if (!await _isPureLocalStandalone(repo)) return null;
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final lastRaw = ((await repo.getSetting(kLastCompactMsKey)) ?? '').trim();
      final lastMs = int.tryParse(lastRaw) ?? 0;
      if (lastMs > 0 && nowMs - lastMs < _localCompactIntervalMs) return null;
      final result = await compactLocalDatabase(repo);
      await repo.setSetting(kLastCompactMsKey, '$nowMs');
      return result;
    } catch (e, st) {
      DiagnosticLogger.instance.recordError(
        'backup.maybeRunWeeklyLocalCompaction',
        e,
        stackTrace: st,
      );
      return null;
    }
  }

  /// تذكير مستقل بالنسخ الاحتياطي المحلي (يعمل حتى دون أي اتصال سحابي).
  static Future<String?> checkLocalBackupFreshnessReminder(Repo repo) async {
    try {
      if (!await _isPureLocalStandalone(repo)) return null;
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final lastRaw =
          ((await repo.getSetting('lastLocalBackupAtMs')) ?? '').trim();
      final lastMs = int.tryParse(lastRaw) ?? 0;
      if (lastMs <= 0) {
        final local = await listLocalBackups(repo);
        if (local.isEmpty) {
          return 'لم تُنشئ نسخة احتياطية محلية بعد — يُنصح بحفظ نسخة لحماية بياناتك.';
        }
        return null;
      }
      if (nowMs - lastMs >= _localReminderIntervalMs) {
        final days = ((nowMs - lastMs) / (24 * 60 * 60 * 1000)).floor();
        return 'مرّ $days يوماً منذ آخر نسخة احتياطية محلية — يُنصح بإنشاء نسخة جديدة الآن.';
      }
      return null;
    } catch (e, st) {
      DiagnosticLogger.instance.recordError(
        'backup.checkLocalBackupFreshnessReminder',
        e,
        stackTrace: st,
      );
      return null;
    }
  }

  /// تنظيف وضغط قاعدة البيانات المحلية: حذف الإصدارات القديمة المتراكمة في جدول
  /// `operations` مع الإبقاء على أحدث صف لكل سجل وأي عملية ما زالت في الطابور،
  /// ثم فحص السلامة (`PRAGMA integrity_check`) وضغط الملف (`VACUUM`).
  static Future<LocalCompactionResult> compactLocalDatabase(Repo repo) async {
    final db = await repo.database;
    int sizeBefore = 0;
    int sizeAfter = 0;
    File? dbFile;
    try {
      if (db.path.isNotEmpty && db.path != ':memory:') {
        dbFile = File(db.path);
        if (await dbFile.exists()) {
          sizeBefore = await dbFile.length();
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError(
        'backup.compact_size_before',
        e,
        stackTrace: st,
      );
    }

    var pruned = 0;
    try {
      final isLocal = await _isPureLocalStandalone(repo);
      if (isLocal) {
        pruned = await db.rawDelete('''
          DELETE FROM operations
          WHERE rowid NOT IN (
            SELECT MAX(rowid)
            FROM operations
            GROUP BY workspace_id, entity_type, entity_id
          )
          AND id NOT IN (
            SELECT operation_id
            FROM sync_queue
            WHERE status != 'done'
          )
        ''');
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError(
        'backup.compact_prune_ops',
        e,
        stackTrace: st,
      );
    }

    var integrityOk = false;
    try {
      final rows = await db.rawQuery('PRAGMA integrity_check');
      integrityOk = rows.isNotEmpty &&
          '${rows.first.values.first ?? ''}'.trim().toLowerCase() == 'ok';
    } catch (e, st) {
      DiagnosticLogger.instance.recordError(
        'backup.compact_integrity',
        e,
        stackTrace: st,
      );
    }

    try {
      await db.execute('VACUUM');
    } catch (e, st) {
      DiagnosticLogger.instance.recordError(
        'backup.compact_vacuum',
        e,
        stackTrace: st,
      );
    }

    try {
      if (dbFile != null && await dbFile.exists()) {
        sizeAfter = await dbFile.length();
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError(
        'backup.compact_size_after',
        e,
        stackTrace: st,
      );
    }

    return LocalCompactionResult(
      prunedOperations: pruned,
      integrityOk: integrityOk,
      sizeBeforeBytes: sizeBefore,
      sizeAfterBytes: sizeAfter,
    );
  }
}
