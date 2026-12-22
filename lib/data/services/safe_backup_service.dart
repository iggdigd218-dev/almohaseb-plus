// خدمة النسخ الاحتياطي والاستعادة الآمنة المستقلة (المرحلة 4).
//
// تضمن التزام كافة العمليات بالقواعد السيادية للنظام:
// - استخدام `VACUUM INTO` لدمج ملفات الـ WAL المؤقتة قبل أي تصدير بصيغة `.nexora`.
// - حظر الاستعادة أثناء المزامنة السحابية المباشرة.
// - أخذ لقطة الأمان الصامتة `Safety_Snapshot_Before_Restore` قبل أي استبدال.
library;

import 'dart:io';

import '../backup_engine.dart';
import '../repository.dart';
import '../sync/subscription_guard.dart';
import '../sync/sync_engine.dart';

/// واجهة نظيفة وموحدة لعمليات النسخ الاحتياطي والاستعادة الآمنة، تفوّض التنفيذ لـ [BackupEngine].
class SafeBackupService {
  final Repo repo;

  const SafeBackupService(this.repo);

  static const String safetySnapshotBaseName =
      BackupEngine.kSafetySnapshotBaseName;

  /// التحقق مما إذا كانت المزامنة السحابية المباشرة تمنع تنفيذ الاستعادة حالياً.
  Future<bool> isRestoreBlockedByLiveSync({
    SyncEngine? engine,
    SubscriptionState? sub,
  }) =>
      BackupEngine.isLiveCloudSyncActive(repo, engine: engine, sub: sub);

  /// إنشاء حزمة `.nexora` نظيفة مدمجة عبر `VACUUM INTO`.
  Future<File> createVerifiedPackage({
    File? targetFile,
    Directory? outputDirectory,
    String? customFileName,
    bool isAuto = false,
    bool isSafetySnapshot = false,
  }) =>
      BackupEngine.createNexoraPackage(
        repo,
        targetFile: targetFile,
        outputDirectory: outputDirectory,
        customFileName: customFileName,
        isAuto: isAuto,
        isSafetySnapshot: isSafetySnapshot,
      );

  /// إنشاء لقطة الأمان الصامتة `Safety_Snapshot_Before_Restore.nexora`.
  Future<File> createSafetySnapshot({Directory? targetDir}) =>
      BackupEngine.createSafetySnapshotBeforeRestore(
        repo,
        targetDir: targetDir,
      );

  /// فحص ملف نسخة احتياطية قبل الاستعادة.
  Future<BackupInspectionResult> inspectFile(File file) =>
      BackupEngine.inspectBackupFile(repo, file);

  /// تنفيذ استعادة آمنة تحترم حارس المزامنة الحية ولقطة الأمان الصامتة.
  Future<BackupRestoreResult> executeSafeRestore(
    BackupInspectionResult inspection, {
    SyncEngine? engine,
    SubscriptionState? sub,
    bool confirmedOutdated = false,
    Directory? safetySnapshotDirectory,
    bool allowCrossWorkspace = false,
    bool enforceSyncGuard = true,
  }) =>
      BackupEngine.executeRestore(
        repo,
        inspection,
        engine: engine,
        sub: sub,
        confirmedOutdated: confirmedOutdated,
        safetySnapshotDirectory: safetySnapshotDirectory,
        allowCrossWorkspace: allowCrossWorkspace,
        enforceSyncGuard: enforceSyncGuard,
      );
}
