import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../core/desktop.dart';
import '../core/diagnostic_logger.dart';
import '../core/format.dart';
import '../core/models.dart';
import '../core/theme.dart';
import '../data/backup_engine.dart';
import '../data/google_drive_service.dart';
import '../data/providers.dart';
import '../data/repository.dart'
    show ParentAccountNotFoundException;
import '../data/pos_cart.dart';
import '../data/sync/subscription_guard.dart';
import '../data/sync/sync_engine.dart';
import 'desktop_widgets.dart';
import 'trial_ui.dart' show ensureFeatureUnlocked;
import 'widgets.dart';
import '../core/l10n.dart';

/// النسخ الاحتياطي والاستعادة وسلة المهملات — محرك النسخ المحمي (.nexora).
class BackupScreen extends ConsumerStatefulWidget {
  /// عند true تُعرض بدون Scaffold خاص بها (لتُضمَّن داخل تبويب).
  final bool embedded;
  const BackupScreen({super.key, this.embedded = false});

  @override
  ConsumerState<BackupScreen> createState() => _BackupScreenState();
}

class _BackupScreenState extends ConsumerState<BackupScreen> {
  bool _busy = false;
  bool _cloudLoading = true;
  bool _liveSyncActive = false;
  String? _cloudError;
  GoogleAccountInfo? _googleAccount;
  GoogleDriveBackupInfo? _cloudBackup;
  List<LocalBackupEntry> _localBackups = const [];
  String _workspaceId = '';
  String _storeName = '';
  String _backupLocationLabel = '';
  bool _localAutoEnabled = true;
  bool _localAutoEncrypted = false;

  /// بريد حساب Google المخصص للنسخ الاحتياطي على Drive فقط (معزول عن بريد المنشأة).
  String? _accountEmail;

  final GoogleDriveService _drive = GoogleDriveService.instance;

  SyncEngine? _tryReadSyncEngine() {
    try {
      return ref.read(syncEngineProvider);
    } catch (_) {
      return null;
    }
  }

  SyncEngine? _tryWatchSyncEngine() {
    try {
      return ref.watch(syncEngineProvider);
    } catch (_) {
      return null;
    }
  }

  @override
  void initState() {
    super.initState();
    _loadCloudState();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _refreshLiveSyncState();
  }

  Future<void> _refreshLiveSyncState() async {
    try {
      final repo = ref.read(repoProvider);
      final engine = _tryReadSyncEngine();
      final liveSync = await BackupEngine.isLiveCloudSyncActive(
        repo,
        syncEngine: engine,
      );
      if (mounted && _liveSyncActive != liveSync) {
        setState(() => _liveSyncActive = liveSync);
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('backup_screen.refresh_sync', e, stackTrace: st);
    }
  }

  Future<void> _loadCloudState() async {
    GoogleAccountInfo? account;
    GoogleDriveBackupInfo? backup;
    String? cloudError;
    bool liveSync = false;
    String? accountEmail;
    String wsId = '';
    String storeName = '';
    String backupLocationLabel = '';
    List<LocalBackupEntry> localBackups = const [];
    try {
      final repo = ref.read(repoProvider);
      wsId = await repo.activeWorkspaceId();
      final engine = _tryReadSyncEngine();
      liveSync = await BackupEngine.isLiveCloudSyncActive(
        repo,
        syncEngine: engine,
      );
      if (mounted && _liveSyncActive != liveSync) {
        setState(() => _liveSyncActive = liveSync);
      }
      final stAll = await repo.settings();
      storeName = (stAll['businessName'] ?? '').trim();
      final autoPref = (stAll['backup.local_auto_enabled'] ?? '1').trim();
      final autoEncPass =
          (stAll[BackupEngine.kLocalAutoPassEncKey] ?? '').trim();
      if (mounted) {
        _localAutoEnabled = autoPref != '0';
        _localAutoEncrypted = autoEncPass.isNotEmpty;
      }
      localBackups = await BackupEngine.listLocalBackups(repo);
      backupLocationLabel =
          await BackupEngine.describeActiveBackupLocation(repo);

      // عزل تام: لا يقرأ أو يكتب قسم Google Drive أي قيمة في account.email أو email.
      final driveEmail = (stAll['drive.backup_email'] ?? '').trim();
      if (driveEmail.isNotEmpty && driveEmail.contains('@')) {
        accountEmail = driveEmail;
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('backup_screen.load_local_state', e, stackTrace: st);
    }
    try {
      account = await _drive.restoreSession();
      if (account != null) {
        if (account.email.trim().isNotEmpty) {
          accountEmail = account.email.trim();
          try {
            final repo = ref.read(repoProvider);
            await repo.setSetting('drive.backup_email', accountEmail);
          } catch (e, st) {
            DiagnosticLogger.instance.recordError('backup_screen.save_drive_email', e, stackTrace: st);
          }
        }
        try {
          backup = await _drive.latestBackup(workspaceId: wsId);
        } catch (e) {
          cloudError = '$e';
        }
      }
    } catch (e) {
      cloudError = '$e';
    }
    if (!mounted) return;
    setState(() {
      _googleAccount = account;
      _cloudBackup = backup;
      _cloudError = cloudError;
      _accountEmail = accountEmail;
      _liveSyncActive = liveSync;
      _workspaceId = wsId;
      _storeName = storeName;
      _backupLocationLabel = backupLocationLabel;
      _localBackups = localBackups;
      _cloudLoading = false;
    });
  }

  /// إنشاء حزمة احتياطية مضغوطة محمية (.nexora) محفوظة في مجلد المنشأة (الاحتفاظ بـ 10 يدوية / 5 تلقائية).
  Future<File> _createBackupFile({bool auto = false, String? password}) async {
    final repo = ref.read(repoProvider);
    final file = await BackupEngine.saveScopedLocalBackup(
      repo,
      isAuto: auto,
      password: password,
    );
    try {
      final list = await BackupEngine.listLocalBackups(repo);
      if (mounted) {
        setState(() => _localBackups = list);
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('backup_screen.refresh_local_list', e, stackTrace: st);
    }
    return file;
  }

  Future<void> _configureAutoBackupPassword(bool enable) async {
    final repo = ref.read(repoProvider);
    if (!enable) {
      await BackupEngine.setLocalAutoBackupPassword(repo, null);
      if (mounted) {
        setState(() => _localAutoEncrypted = false);
        showSnack(context, 'تم إيقاف التشفير التلقائي للنسخ اليومية');
      }
      return;
    }
    final ctrl = TextEditingController();
    final confirmCtrl = TextEditingController();
    var obscure = true;
    String? err;
    final saved = await showDialog<String>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) => AlertDialog(
          title: Text(ctx.tr('كلمة مرور النسخ التلقائي')),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'ستُشفَّر كل نسخة احتياطية يومية تلقائية بهذه الكلمة لحماية بياناتك حتى لو نُسخت الملفات.',
                style: TextStyle(fontSize: 12.5, height: 1.5),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: ctrl,
                obscureText: obscure,
                decoration: InputDecoration(
                  labelText: ctx.tr('كلمة المرور'),
                  prefixIcon: const Icon(Icons.lock_outline_rounded),
                  suffixIcon: IconButton(
                    icon: Icon(
                      obscure
                          ? Icons.visibility_outlined
                          : Icons.visibility_off_outlined,
                    ),
                    onPressed: () => setS(() => obscure = !obscure),
                  ),
                ),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: confirmCtrl,
                obscureText: obscure,
                decoration: InputDecoration(
                  labelText: ctx.tr('تأكيد كلمة المرور'),
                  errorText: err,
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: Text(ctx.tr('إلغاء')),
            ),
            FilledButton(
              onPressed: () {
                final p1 = ctrl.text.trim();
                final p2 = confirmCtrl.text.trim();
                if (p1.length < 4) {
                  setS(() => err = 'أدخل كلمة مرور من 4 أحرف على الأقل');
                  return;
                }
                if (p1 != p2) {
                  setS(() => err = 'كلمتا المرور غير متطابقتين');
                  return;
                }
                Navigator.of(ctx).pop(p1);
              },
              child: Text(ctx.tr('حفظ التشفير')),
            ),
          ],
        ),
      ),
    );
    ctrl.dispose();
    confirmCtrl.dispose();
    if (saved == null || saved.isEmpty) return;
    await BackupEngine.setLocalAutoBackupPassword(repo, saved);
    if (mounted) {
      setState(() => _localAutoEncrypted = true);
      showSnack(context, 'تم تفعيل التشفير للنسخ اليومية التلقائية ✅');
    }
  }

  Future<({bool cancelled, String? password})> _promptOptionalBackupPassword() async {
    final ctrl = TextEditingController();
    var obscure = true;
    final res = await showDialog<({bool cancelled, String? password})>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) => AlertDialog(
          title: Text(ctx.tr('تشفير النسخة الاحتياطية (اختياري)')),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'يمكنك حماية النسخة بكلمة مرور حتى لا يفتحها أحد سواك. اترك الحقل فارغاً لإنشاء نسخة عادية.',
                style: TextStyle(fontSize: 12.5, height: 1.5),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: ctrl,
                obscureText: obscure,
                decoration: InputDecoration(
                  labelText: ctx.tr('كلمة مرور النسخة (اختياري)'),
                  prefixIcon: const Icon(Icons.lock_outline_rounded),
                  suffixIcon: IconButton(
                    icon: Icon(
                      obscure
                          ? Icons.visibility_outlined
                          : Icons.visibility_off_outlined,
                    ),
                    onPressed: () => setS(() => obscure = !obscure),
                  ),
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop((cancelled: true, password: null)),
              child: Text(ctx.tr('إلغاء')),
            ),
            TextButton(
              onPressed: () => Navigator.of(ctx).pop((cancelled: false, password: null)),
              child: Text(ctx.tr('بدون تشفير')),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop((
                cancelled: false,
                password: ctrl.text.trim().isEmpty ? null : ctrl.text.trim(),
              )),
              child: Text(ctx.tr('إنشاء')),
            ),
          ],
        ),
      ),
    );
    ctrl.dispose();
    return res ?? (cancelled: true, password: null);
  }

  Future<String?> _promptDecryptPassword({String? errorMessage}) async {
    final ctrl = TextEditingController();
    var obscure = true;
    final res = await showDialog<String>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) => AlertDialog(
          title: Text(ctx.tr('فك تشفير النسخة الاحتياطية')),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                errorMessage ??
                    'هذه النسخة الاحتياطية محمية بكلمة مرور. أدخل كلمة المرور للمتابعة.',
                style: TextStyle(
                  fontSize: 12.5,
                  height: 1.5,
                  color: errorMessage != null ? AppColors.dangerOf(ctx) : null,
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: ctrl,
                obscureText: obscure,
                autofocus: true,
                decoration: InputDecoration(
                  labelText: ctx.tr('كلمة المرور'),
                  prefixIcon: const Icon(Icons.key_rounded),
                  suffixIcon: IconButton(
                    icon: Icon(
                      obscure
                          ? Icons.visibility_outlined
                          : Icons.visibility_off_outlined,
                    ),
                    onPressed: () => setS(() => obscure = !obscure),
                  ),
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(null),
              child: Text(ctx.tr('إلغاء')),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(ctrl.text.trim()),
              child: Text(ctx.tr('فتح النسخة')),
            ),
          ],
        ),
      ),
    );
    ctrl.dispose();
    return res;
  }

  Future<void> _compactDatabase() async {
    setState(() => _busy = true);
    try {
      final repo = ref.read(repoProvider);
      final res = await BackupEngine.compactLocalDatabase(repo);
      if (!mounted) return;
      final savedKb = ((res.sizeBeforeBytes - res.sizeAfterBytes) / 1024).round();
      final status = res.integrityOk ? 'سليمة ✅' : 'تحتاج مراجعة ⚠️';
      showSnack(
        context,
        'فحص القاعدة: $status • تم تنظيف ${res.prunedOperations} سجل مكرر'
        '${savedKb > 0 ? ' • توفير $savedKb ك.ب' : ''}',
      );
    } catch (e) {
      if (mounted) {
        showSnack(context, 'تعذّر فحص وضغط القاعدة: $e', error: true);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _disconnectDriveBackupAccount() async {
    setState(() => _busy = true);
    try {
      final repo = ref.read(repoProvider);
      await repo.setSetting('drive.backup_email', '');
      try {
        await _drive.signOut();
      } catch (e) {
        debugPrint('Drive signOut warning: $e');
      }
      if (!mounted) return;
      setState(() {
        _googleAccount = null;
        _accountEmail = null;
        _cloudBackup = null;
        _cloudError = null;
      });
      showSnack(
        context,
        'تم فصل حساب Google Drive للنسخ الاحتياطي دون التأثير على حساب التطبيق.',
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _backup() async {
    final choice = await _promptOptionalBackupPassword();
    if (choice.cancelled || !mounted) return;
    setState(() => _busy = true);
    try {
      final file = await _createBackupFile(password: choice.password);
      await Share.shareXFiles([
        XFile(file.path),
      ], subject: 'نسخة احتياطية — إدارة البيانات');
      if (mounted) {
        showSnack(
          context,
          choice.password != null
              ? 'تم إنشاء النسخة الاحتياطية المشفّرة (.nexora) 🔒'
              : 'تم إنشاء النسخة الاحتياطية المحمية (.nexora) ✅',
        );
        await ref.read(repoProvider).notify(
              title: 'تم إنشاء نسخة احتياطية',
              body: 'اكتمل تصدير بياناتك بصيغة .nexora بنجاح',
              kind: 'success',
            );
      }
    } catch (e) {
      if (mounted) showSnack(context, 'تعذّر إنشاء النسخة: $e', error: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// بعد استعادة المدير: تُجدول كل البيانات المستعادة كعمليات مزامنة
  /// فتصل رأساً إلى بقية أجهزة المجموعة (لا شيء يحدث خارج المجموعة).
  Future<void> _resyncGroupAfterRestore() async {
    try {
      final queued = await ref.read(repoProvider).resyncAllToGroup();
      if (queued > 0) {
        ref.read(syncEngineProvider).notifyNewOperation();
        if (mounted) {
          showSnack(
            context,
            'جارٍ مزامنة النسخة المستعادة إلى أجهزة المجموعة ($queued سجلًا) 🔄',
          );
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('backup_screen.open_public_dir', e, stackTrace: st);
    }
  }

  Future<File> _materializePickedFile(PlatformFile picked) async {
    final path = picked.path;
    if (path != null && path.isNotEmpty) {
      final f = File(path);
      if (await f.exists()) return f;
    }
    Directory dir;
    try {
      dir = await getTemporaryDirectory();
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('backup_screen.temp_dir_picked', e, stackTrace: st);
      dir = Directory.systemTemp;
    }
    final safeName = (picked.name.isNotEmpty ? picked.name : 'picked.nexora')
        .replaceAll(RegExp(r'[^\w\-. ]'), '_');
    final tempFile = File(
      p.join(
        dir.path,
        'nexora_picked_${DateTime.now().millisecondsSinceEpoch}_$safeName',
      ),
    );
    final bytes = picked.bytes;
    if (bytes != null) {
      await tempFile.writeAsBytes(bytes, flush: true);
      return tempFile;
    }
    final stream = picked.readStream;
    if (stream != null) {
      final all = <int>[];
      await for (final chunk in stream) {
        all.addAll(chunk);
      }
      await tempFile.writeAsBytes(all, flush: true);
      return tempFile;
    }
    throw const FormatException('لم يعُد مزوّد الملفات محتوى قابلًا للقراءة.');
  }

  /// فحص الملف واستعادته مع التحقق من التواريخ وأخذ لقطة الأمان التلقائية.
  Future<void> _inspectAndExecuteRestore(File archiveFile) async {
    final repo = ref.read(repoProvider);
    final syncEngine = _tryReadSyncEngine();

    // حظر الاستيراد أثناء المزامنة السحابية النشطة
    final isSyncing = (syncEngine?.isCloudSyncActive ?? false) ||
        await BackupEngine.isLiveCloudSyncActive(repo, syncEngine: syncEngine);
    if (isSyncing) {
      if (mounted) {
        showSnack(
          context,
          BackupEngine.syncActiveRestoreDisabledMessage,
          error: true,
        );
      }
      return;
    }

    final wsMode = await repo.workspaceMode();
    final stAll = await repo.settings();
    final bool isStandaloneLocal = wsMode == 'standalone' &&
        (stAll['cloudWorkspaceProvisioned'] ?? '') != '1' &&
        (stAll['account.email'] ?? '').trim().isEmpty;

    // 1. فك ضغط الأرشيف مؤقتاً (مع طلب كلمة المرور إن كانت النسخة مشفّرة)
    BackupInspectionResult? inspectionResult;
    String? decryptPassword;
    String? decryptErr;
    while (inspectionResult == null) {
      try {
        inspectionResult = await BackupEngine.inspectPackage(
          archiveFile,
          repo,
          allowCrossWorkspace: isStandaloneLocal,
          password: decryptPassword,
        );
      } on BackupPasswordRequiredException {
        if (!mounted) return;
        decryptPassword = await _promptDecryptPassword(errorMessage: decryptErr);
        if (decryptPassword == null || decryptPassword.isEmpty) return;
        decryptErr = null;
      } on BackupWrongPasswordException catch (e) {
        if (!mounted) return;
        decryptErr = e.message;
        decryptPassword = await _promptDecryptPassword(errorMessage: decryptErr);
        if (decryptPassword == null || decryptPassword.isEmpty) return;
      }
    }
    final inspection = inspectionResult;
    try {
      String? explicitConfirmation;
      if (inspection.isOlderThanLocal) {
        if (!mounted) return;
        explicitConfirmation = await showOlderBackupConflictDialog(
          context,
          inspection: inspection,
        );
        if (explicitConfirmation == null) {
          return;
        }
      } else {
        if (!mounted) return;
        final m = inspection.manifest;
        final backupDateStr = m.lastTransactionDate != null
            ? Fmt.dateTime(m.lastTransactionDate!.toLocal())
            : (m.createdAtDate != null
                ? Fmt.dateTime(m.createdAtDate!.toLocal())
                : m.createdAt);
        final wsInfo = m.workspaceId.isNotEmpty ? '\n• المنشأة: ${m.workspaceId}' : '';
        final schemaNote = (inspection.schemaUpgradeWarning ?? '').trim();
        final schemaSection = schemaNote.isNotEmpty ? '\n\n⚠️ $schemaNote' : '';
        final ok = await confirmDialog(
          context,
          title: '⚠️ تأكيد استعادة النسخة الاحتياطية',
          message:
              'سيتم أخذ لقطة أمان تلقائية لبياناتك الحالية باسم '
              '(${BackupEngine.safetySnapshotPrefix}) ثم استبدال قاعدة البيانات بالكامل.\n\n'
              'تفاصيل التوافق:$wsInfo\n'
              '• تاريخ النسخة: $backupDateStr\n'
              '• إصدار المخطط: v${m.schemaVersion}'
              '$schemaSection\n\n'
              'هل تريد المتابعة؟',
          confirmText: 'استعادة الآن',
          danger: true,
        );
        if (!ok) return;
      }

      // 2. تنفيذ الاستعادة (يتضمن Pre-Restore Safety Snapshot + استبدال آمن + إعادة فتح القاعدة)
      final result = await BackupEngine.restoreFromInspection(
        inspection: inspection,
        repo: repo,
        syncEngine: syncEngine,
        explicitConfirmationText: explicitConfirmation,
        allowCrossWorkspace: isStandaloneLocal,
      );

      await _resyncGroupAfterRestore();
      // (دفعة التدقيق) لا يُبطل مزود المستودع كلياً بعد الاستعادة —
      // إعادة إنشاء repoProvider تفتح نسخة موازية وتفقد الحالة المرجعية
      // لكل ما يمسكها. بدلها: تصفير سلة البيع المسحوبة من بيانات ما قبل
      // الاستعادة، وتصفير كاش الاشتراك ليعاد فحصه على البيانات الجديدة،
      // ثم تحديث عام للمزودات.
      unawaited(ref.read(posDraftProvider.notifier).resetForWorkspaceChange());
      SubscriptionGuard.debugReset();
      bump(ref);

      if (mounted) {
        showSnack(
          context,
          'تمت الاستعادة بنجاح ✅ (${result.restoredRecords} سجلًا) — حُفظت لقطة أمان احترازية.',
        );
      }
    } finally {
      await inspection.cleanup();
    }
  }

  Future<File?> _pickExternalBackupFile() async {
    final res = await FilePicker.platform.pickFiles(
      type: FileType.any,
      withData: true,
    );
    if (res == null) return null;
    return _materializePickedFile(res.files.single);
  }

  Future<void> _openLocalRestoreSheet({bool browseOnly = false}) async {
    final repo = ref.read(repoProvider);
    final syncEngine = _tryReadSyncEngine();
    final isSyncing = (syncEngine?.isCloudSyncActive ?? false) ||
        await BackupEngine.isLiveCloudSyncActive(repo, syncEngine: syncEngine);
    final refreshed = await BackupEngine.listLocalBackups(repo);
    final locationLabel = _backupLocationLabel.isNotEmpty
        ? _backupLocationLabel
        : await BackupEngine.describeActiveBackupLocation(repo);
    if (mounted) {
      setState(() {
        _localBackups = refreshed;
        _backupLocationLabel = locationLabel;
      });
    }
    if (!mounted) return;

    final restoreAllowed = !browseOnly && !isSyncing;
    final selectedFile = await showModalBottomSheet<File?>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => _LocalBackupsSheet(
        entries: refreshed,
        locationLabel: locationLabel,
        restoreAllowed: restoreAllowed,
        onPickExternalFile: _pickExternalBackupFile,
      ),
    );
    if (selectedFile == null || !mounted) return;

    if (!restoreAllowed) {
      showSnack(
        context,
        BackupEngine.syncActiveRestoreDisabledMessage,
        error: true,
      );
      return;
    }

    setState(() => _busy = true);
    try {
      await _inspectAndExecuteRestore(selectedFile);
      final latest = await BackupEngine.listLocalBackups(repo);
      if (mounted) setState(() => _localBackups = latest);
    } catch (e) {
      if (mounted) showSnack(context, 'تعذّرت الاستعادة: $e', error: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<GoogleAccountInfo?> _ensureGoogleAccount({
    bool forcePicker = false,
  }) async {
    var account =
        forcePicker ? null : (_googleAccount ?? await _drive.restoreSession());
    if (account == null) {
      try {
        account = await _drive.signIn(forceAccountPicker: forcePicker);
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('backup_screen.drive_sign_in', e, stackTrace: st);
      }
    }
    if (account != null) {
      try {
        final repo = ref.read(repoProvider);
        if (account.email.trim().isNotEmpty) {
          await repo.setSetting('drive.backup_email', account.email.trim());
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('backup_screen.persist_drive_email', e, stackTrace: st);
      }
      GoogleDriveBackupInfo? backup;
      String? cloudError;
      try {
        backup = await _drive.latestBackup(workspaceId: _workspaceId);
      } catch (e) {
        cloudError = '$e';
      }
      if (mounted) {
        setState(() {
          _googleAccount = account;
          if (account!.email.trim().isNotEmpty) {
            _accountEmail = account.email.trim();
          }
          _cloudBackup = backup;
          _cloudError = cloudError;
        });
      }
    }
    return account;
  }

  /// اختيار أو تبديل حساب Google Drive مباشرة من نافذة النسخ الاحتياطي
  /// (يعمل في الاستخدام المحلي المستقل والاستخدام السحابي دون التأثير على نوع الحساب المحلي).
  Future<void> _selectDriveGoogleAccount() async {
    setState(() => _busy = true);
    try {
      final account = await _ensureGoogleAccount(forcePicker: true);
      if (account == null) {
        if (mounted) {
          showSnack(
            context,
            'لم يتم اختيار حساب Google للنسخ الاحتياطي',
            error: true,
          );
        }
        return;
      }
      if (mounted) {
        showSnack(
          context,
          'تم ربط حساب Google Drive للنسخ الاحتياطي (${account.email}) ✅',
        );
      }
    } catch (e) {
      if (mounted) showSnack(context, '$e', error: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _uploadToGoogle() async {
    setState(() => _busy = true);
    try {
      final account = await _ensureGoogleAccount();
      if (account == null) {
        if (mounted) {
          showSnack(
            context,
            'يرجى اختيار حساب Google للنسخ الاحتياطي أولاً',
            error: true,
          );
        }
        return;
      }
      final repo = ref.read(repoProvider);
      final wsId = _workspaceId.isNotEmpty
          ? _workspaceId
          : await repo.activeWorkspaceId();
      final storeName = _storeName.isNotEmpty
          ? _storeName
          : ((await repo.settings())['businessName'] ?? '').trim();
      final file = await _createBackupFile(auto: false);
      final backup = await _drive.uploadBackupFile(
        file,
        fileName: p.basename(file.path),
        workspaceId: wsId,
        storeName: storeName,
      );
      if (mounted) {
        setState(() {
          _cloudBackup = backup;
          _cloudError = null;
        });
        showSnack(context, 'تم رفع نسخة Google Drive (${backup.name}) ✅');
      }
    } catch (e) {
      if (mounted) showSnack(context, '$e', error: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// فتح نافذة استعراض نسخ Google Drive المدمجة (Drive Backup Picker).
  /// يسمح بالاستعراض والمشاركة في جميع الحالات، بينما يتطلب تنفيذ الاستعادة إيقاف المزامنة النشطة.
  Future<void> _openDriveBackupPicker() async {
    final repo = ref.read(repoProvider);
    final syncEngine = _tryReadSyncEngine();
    final isSyncing = (syncEngine?.isCloudSyncActive ?? false) ||
        await BackupEngine.isLiveCloudSyncActive(repo, syncEngine: syncEngine);

    final account = await _ensureGoogleAccount();
    if (account == null && _drive.debugListBackupsOverride == null) {
      if (mounted) {
        showSnack(
          context,
          'يرجى اختيار حساب Google للنسخ الاحتياطي أولاً',
          error: true,
        );
      }
      return;
    }

    if (!mounted) return;
    final wsId = _workspaceId.isNotEmpty
        ? _workspaceId
        : await repo.activeWorkspaceId();
    if (!mounted) return;
    final selectedFile = await showDriveBackupPickerDialog(
      context,
      driveService: _drive,
      workspaceId: wsId,
      restoreAllowed: !isSyncing,
    );
    if (selectedFile == null || !mounted) return;

    if (isSyncing) {
      showSnack(
        context,
        BackupEngine.syncActiveRestoreDisabledMessage,
        error: true,
      );
      return;
    }

    // الاستعادة متاحة مباشرة دون تحويل المستخدم لشاشة تسجيل الدخول.

    setState(() => _busy = true);
    try {
      await _inspectAndExecuteRestore(selectedFile);
      final refreshed = await BackupEngine.listLocalBackups(repo);
      if (mounted) setState(() => _localBackups = refreshed);
    } catch (e) {
      if (mounted) {
        showSnack(context, 'تعذّرت الاستعادة من Google Drive: $e', error: true);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _shareToDriveDirectly() async {
    setState(() => _busy = true);
    try {
      final file = await _createBackupFile();
      await Share.shareXFiles([
        XFile(file.path),
      ], subject: 'نسخة احتياطية سحابية — Google Drive');
      if (mounted) {
        showSnack(
          context,
          'تم تجهيز النسخة لمشاركتها وحفظها في Google Drive ☁️',
        );
      }
    } catch (e) {
      if (mounted) showSnack(context, 'تعذّر تصدير النسخة: $e', error: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final wsMode = ref.watch(workspaceModeProvider).valueOrNull ?? 'standalone';
    final wsOwner = ref.watch(isOwnerProvider).valueOrNull ?? true;
    final currentUser = ref.watch(currentUserProvider).valueOrNull;
    final deviceRole = ref.watch(deviceRoleProvider).valueOrNull?.role;
    final activeRole = currentUser?.role ?? deviceRole;

    final isEmployeeRole = activeRole == UserRole.cashier ||
        activeRole == UserRole.dataentry ||
        activeRole == UserRole.viewer ||
        activeRole == UserRole.accountant;

    final canAccessBackup = wsMode != 'member' &&
        !isEmployeeRole &&
        (wsMode == 'standalone' ||
            wsOwner ||
            activeRole == null ||
            activeRole == UserRole.admin ||
            activeRole == UserRole.agent);

    if (!canAccessBackup) {
      const restrictedBody = Center(
        child: Padding(
          padding: EdgeInsets.all(24),
          child: EmptyState(
            icon: Icons.shield_outlined,
            title: 'النسخ والاستيراد مقيد',
            message:
                'عمليات النسخ الاحتياطي والاستعادة متاحة حصراً لحساب مدير المنشأة (Owner / Admin) والحساب الفردي، ومحجوبة عن واجهات الكاشير والموظفين.',
          ),
        ),
      );
      if (widget.embedded) return restrictedBody;
      return Scaffold(
        appBar: AppBar(title: Text(context.tr('النسخ الاحتياطي وإدارة البيانات'))),
        body: restrictedBody,
      );
    }

    final counts = ref.watch(countsProvider).valueOrNull ?? {};
    final trash = ref.watch(trashProvider);
    final syncEngine = _tryWatchSyncEngine();
    final isSyncActive = (syncEngine?.isCloudSyncActive ?? false) || _liveSyncActive;
    final restoreDisabledBySync = isSyncActive;

    final isDesktop = isDesktopLayout(context);
    final list = ListView(
      padding: EdgeInsets.fromLTRB(
        isDesktop ? 4 : 14,
        isDesktop ? 4 : 14,
        isDesktop ? 4 : 14,
        isDesktop ? 36 : 96,
      ),
      children: [
        if (isDesktop)
          DesktopPageHeader(
            icon: Icons.backup_outlined,
            title: 'النسخ الاحتياطي وإدارة البيانات',
            subtitle: 'إنشاء واستعادة حزم .nexora المحمية والنسخ السحابي عبر Google Drive',
            actions: [
              FilledButton.icon(
                onPressed: _busy ? null : _backup,
                icon: const Icon(Icons.backup_outlined, size: 18),
                label: Text(context.tr('إنشاء نسخة')),
              ),
            ],
          ),
        const SectionTitle('حالة البيانات'),
        StatCardGrid(
          children: [
            StatCard(
              title: 'الحسابات',
              value: '${counts['accounts'] ?? 0}',
              icon: Icons.people_alt_outlined,
              color: AppColors.primaryOf(context),
            ),
            StatCard(
              title: 'العمليات',
              value: '${counts['transactions'] ?? 0}',
              icon: Icons.receipt_long_outlined,
              color: AppColors.infoOf(context),
            ),
            StatCard(
              title: 'السندات',
              value: '${counts['vouchers'] ?? 0}',
              icon: Icons.receipt_outlined,
              color: AppColors.violetOf(context),
            ),
            StatCard(
              title: 'سلة المهملات',
              value: '${counts['trash'] ?? 0}',
              icon: Icons.delete_outline,
              color: AppColors.accentOf(context),
            ),
          ],
        ),
        const SizedBox(height: 20),
        const SectionTitle('النسخ الاحتياطي (.nexora)'),
        Card(
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: FilledButton.icon(
                        onPressed: _busy ? null : _backup,
                        icon: const Icon(Icons.backup_outlined),
                        label: Text(context.tr('إنشاء نسخة')),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: OutlinedButton(
                        onPressed: (_busy || restoreDisabledBySync)
                            ? null
                            : () => _openLocalRestoreSheet(),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            const Icon(Icons.restore_outlined, size: 18),
                            const SizedBox(width: 8),
                            Text(context.tr('استعادة')),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
                if (restoreDisabledBySync) ...[
                  const SizedBox(height: 10),
                  Builder(builder: (context) {
                    final isDark = Theme.of(context).brightness == Brightness.dark;
                    return Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: AppColors.accentSoftOf(context),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                          color: AppColors.accentOf(context).withValues(alpha: 0.5),
                        ),
                      ),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Icon(
                            Icons.sync_lock_rounded,
                            color: isDark
                                ? AppColors.dAccent
                                : const Color(0xFFB45309),
                            size: 18,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              BackupEngine.syncActiveRestoreDisabledMessage,
                              style: TextStyle(
                                fontSize: 11.5,
                                height: 1.5,
                                fontWeight: FontWeight.w600,
                                color: isDark
                                    ? AppColors.dText
                                    : const Color(0xFF92400E),
                              ),
                            ),
                          ),
                        ],
                      ),
                    );
                  }),
                ],
                if (_busy) ...[
                  const SizedBox(height: 12),
                  const LinearProgressIndicator(),
                ],
                const SizedBox(height: 12),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  decoration: BoxDecoration(
                    color: Theme.of(context)
                        .colorScheme
                        .surfaceContainerHighest
                        .withValues(alpha: 0.4),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: AppColors.borderOf(context)),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        Icons.folder_copy_outlined,
                        size: 18,
                        color: AppColors.primaryOf(context),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'النسخ المحلية المحفوظة: ${_localBackups.length}',
                              style: const TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            if (_backupLocationLabel.isNotEmpty)
                              Text(
                                _backupLocationLabel,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 10.5,
                                  color: AppColors.text3Of(context),
                                ),
                              ),
                          ],
                        ),
                      ),
                      TextButton.icon(
                        onPressed: _busy
                            ? null
                            : () => _openLocalRestoreSheet(
                                  browseOnly: restoreDisabledBySync,
                                ),
                        icon: const Icon(Icons.folder_open_rounded, size: 17),
                        label: Text(context.tr('استعراض')),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 10),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  value: _localAutoEnabled,
                  title: Text(
                    context.tr('نسخ محلي تلقائي يومي'),
                    style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                  ),
                  subtitle: Text(
                    context.tr('يحتفظ تلقائياً بآخر 5 نسخ على جهازك في الوضع المحلي'),
                    style: const TextStyle(fontSize: 11.5),
                  ),
                  onChanged: _busy
                      ? null
                      : (v) async {
                          setState(() => _localAutoEnabled = v);
                          await ref.read(repoProvider).setSetting(
                                'backup.local_auto_enabled',
                                v ? '1' : '0',
                              );
                        },
                ),
                if (_localAutoEnabled)
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    value: _localAutoEncrypted,
                    title: Text(
                      context.tr('تشفير النسخ التلقائية بكلمة مرور'),
                      style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                    ),
                    subtitle: Text(
                      _localAutoEncrypted
                          ? context.tr('مفعّل — تُحمى النسخ اليومية تلقائياً بكلمة مرورك')
                          : context.tr('اختياري — يحمي النسخ التلقائية على وحدة التخزين'),
                      style: const TextStyle(fontSize: 11.5),
                    ),
                    onChanged: _busy ? null : _configureAutoBackupPassword,
                  ),
                Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: TextButton.icon(
                    onPressed: _busy ? null : _compactDatabase,
                    icon: const Icon(Icons.cleaning_services_outlined, size: 17),
                    label: Text(context.tr('فحص وضغط قاعدة البيانات')),
                  ),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 20),
        const SectionTitle('النسخ السحابي عبر Google Drive'),
        Card(
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (_cloudLoading)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const SizedBox(
                      width: 24,
                      height: 24,
                      child: Icon(Icons.cloud_sync_outlined, size: 22),
                    ),
                    title: Text(context.tr('جارٍ التحقق من حساب Google…')),
                  )
                else if (_accountEmail == null) ...[
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.add_to_drive_rounded),
                    title: Text(context.tr('اختيار حساب Google للنسخ الاحتياطي على Drive')),
                    subtitle: const Text(
                      'اختر حساب Google خاصاً بالنسخ الاحتياطي على Drive (منفصل تماماً عن بريد المنشأة أو العمل المحلي).',
                    ),
                  ),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton.icon(
                      onPressed: _busy ? null : _selectDriveGoogleAccount,
                      icon: const Icon(Icons.account_circle_outlined),
                      label: Text(context.tr('اختيار حساب Google للنسخ الاحتياطي')),
                    ),
                  ),
                ] else ...[
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: CircleAvatar(
                      child: Text(
                        (_accountEmail!.isEmpty ? 'G' : _accountEmail![0])
                            .toUpperCase(),
                      ),
                    ),
                    title: Text(
                      context.tr('حساب Google Drive للنسخ الاحتياطي'),
                      style: const TextStyle(fontWeight: FontWeight.w700),
                    ),
                    subtitle: Text(
                      '${_accountEmail!}\nمخصص للنسخ الاحتياطي فقط — لا يسجّل دخولك للتطبيق.',
                      style: const TextStyle(fontSize: 12),
                    ),
                    trailing: Wrap(
                      spacing: 2,
                      children: [
                        IconButton(
                          tooltip: context.tr('تغيير الحساب'),
                          onPressed: _busy ? null : _selectDriveGoogleAccount,
                          icon: const Icon(Icons.swap_horiz_rounded, size: 19),
                        ),
                        IconButton(
                          tooltip: context.tr('فصل حساب Drive'),
                          onPressed: _busy ? null : _disconnectDriveBackupAccount,
                          icon: const Icon(Icons.link_off_rounded, size: 19),
                        ),
                      ],
                    ),
                  ),
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    leading: Icon(
                      Icons.cloud_done_outlined,
                      color: AppColors.primaryOf(context),
                    ),
                    title: Text(
                      _cloudBackup == null
                          ? 'لا توجد نسخة على Google Drive'
                          : 'آخر نسخة: ${_cloudBackup!.name}',
                      style: const TextStyle(fontSize: 12.5),
                    ),
                    subtitle: _cloudBackup?.sizeLabel.isNotEmpty == true
                        ? Text(_cloudBackup!.sizeLabel)
                        : Text(
                            _googleAccount == null
                                ? 'سيُطلب منح صلاحية Drive عند أول رفع.'
                                : 'ستُنشأ النسخة عند أول رفع.',
                          ),
                  ),
                  Row(
                    children: [
                      Expanded(
                        child: FilledButton.icon(
                          onPressed: _busy
                              ? null
                              : () async {
                                  if (await ensureFeatureUnlocked(
                                    context,
                                    ref,
                                    featureKey: 'cloud_backup',
                                    featureName:
                                        'النسخ السحابي عبر Google Drive',
                                    description:
                                        'نسخة احتياطية خاصة داخل Google Drive تُحدَّث بضغطة واحدة.',
                                  )) {
                                    await _uploadToGoogle();
                                  }
                                },
                          icon: const Icon(Icons.cloud_upload_outlined),
                          label: Text(context.tr('رفع / تحديث')),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: _busy ? null : _openDriveBackupPicker,
                          icon: const Icon(Icons.cloud_download_outlined),
                          label: Text(
                            restoreDisabledBySync
                                ? 'استعراض النسخ'
                                : 'استعراض واستعادة',
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
                if (_cloudError != null) ...[
                  const SizedBox(height: 6),
                  Text(
                    _cloudError!,
                    style: TextStyle(
                      color: AppColors.dangerOf(context),
                      fontSize: 11.5,
                    ),
                  ),
                ],
                const SizedBox(height: 12),
                SizedBox(
                  width: double.infinity,
                  child: OutlinedButton.icon(
                    onPressed: _busy ? null : _shareToDriveDirectly,
                    icon: const Icon(Icons.drive_folder_upload_outlined),
                    label: Text(context.tr('رفع / حفظ في تطبيق Google Drive 📤')),
                  ),
                ),
                if (_busy) ...[
                  const SizedBox(height: 10),
                  const LinearProgressIndicator(),
                ],
              ],
            ),
          ),
        ),
        const SizedBox(height: 20),
        SectionTitle(
          'سلة المهملات',
          actionLabel: 'تفريغ',
          onAction: () async {
            final ok = await confirmDialog(
              context,
              title: 'تفريغ سلة المهملات',
              message: 'سيُحذف كل ما بداخلها نهائيًا.',
              danger: true,
            );
            if (ok) {
              await ref.read(repoProvider).emptyTrash();
              bump(ref);
            }
          },
        ),
        trash.when(
          loading: () => const SizedBox.shrink(),
          error: (e, _) => Text('$e'),
          data: (items) {
            if (items.isEmpty) {
              return const EmptyState(
                icon: Icons.delete_outline,
                title: 'السلة فارغة',
                message: 'كل ما تحذفه يُحفظ هنا مؤقتًا ويمكن استرجاعه.',
              );
            }
            return Column(
              children: items.map((t) {
                final created = DateTime.tryParse(
                  (t['created_at'] ?? '') as String? ?? '',
                );
                return Card(
                  margin: const EdgeInsets.only(bottom: 8),
                  child: ListTile(
                    leading: Icon(
                      Icons.restore_from_trash_outlined,
                      color: AppColors.accentOf(context),
                    ),
                    title: Text(
                      '${t['label'] ?? t['store']}',
                      style: const TextStyle(
                        fontWeight: FontWeight.w700,
                        fontSize: 14,
                      ),
                    ),
                    subtitle: Text(
                      created == null ? '' : Fmt.dateTime(created),
                      style: const TextStyle(fontSize: 11.5),
                    ),
                    trailing: TextButton(
                      onPressed: () async {
                        // (دفعة التدقيق) الاسترجاع من السلة قد يفشل إذا
                        // كان الحساب الأب للعملية محذوفاً نهائياً — رسالة
                        // واضحة بدل استثناء غير معالج.
                        try {
                          await ref
                              .read(repoProvider)
                              .restoreFromTrash(t['id'] as int);
                          bump(ref);
                          if (context.mounted) {
                            showSnack(context, 'تم الاسترجاع ✅');
                          }
                        } on ParentAccountNotFoundException {
                          // الحساب الأب محذوف نهائياً: العملية تبقى في السلة
                          // ولا تُفقد — رسالة صريحة بلا أي استثناء ظاهر.
                          bump(ref);
                          if (context.mounted) {
                            showSnack(
                              context,
                              'تعذر استرجاع العملية لأن الحساب التابع لها محذوف نهائياً',
                              error: true,
                            );
                          }
                        } on StateError catch (e) {
                          // رفض صلاحية (`_ensureCan`) أو سجل تالف داخل المعاملة:
                          // نص الرسالة عربي صريح ويُمرَّر عبر المترجم الموحّد.
                          bump(ref);
                          if (context.mounted) {
                            showSnack(context, 'تعذر الاسترجاع: ${e.message}',
                                error: true);
                          }
                        } catch (e) {
                          // أي استثناء آخر (قيود SQLite، فك حمولة، انقطاع…):
                          // لا انهيار ولا قائمة معلّقة — تحديث ثم رسالة مفهومة.
                          bump(ref);
                          if (context.mounted) {
                            showSnack(context, 'تعذر الاسترجاع: $e',
                                error: true);
                          }
                        }
                      },
                      child: Text(context.tr('استرجاع')),
                    ),
                  ),
                );
              }).toList(),
            );
          },
        ),
      ],
    );
    if (!isDesktop) return list;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 1040),
        child: list,
      ),
    );
  }
}

/// نافذة النسخ المحلية المحفوظة + زر استيراد ملف خارجي (+).
class _LocalBackupsSheet extends StatefulWidget {
  final List<LocalBackupEntry> entries;
  final String locationLabel;
  final bool restoreAllowed;
  final Future<File?> Function() onPickExternalFile;

  const _LocalBackupsSheet({
    required this.entries,
    required this.locationLabel,
    required this.restoreAllowed,
    required this.onPickExternalFile,
  });

  @override
  State<_LocalBackupsSheet> createState() => _LocalBackupsSheetState();
}

class _LocalBackupsSheetState extends State<_LocalBackupsSheet> {
  bool _picking = false;

  Future<void> _pickExternal() async {
    if (_picking) return;
    setState(() => _picking = true);
    try {
      final f = await widget.onPickExternalFile();
      if (!mounted) return;
      if (f != null) {
        Navigator.of(context).pop(f);
      } else {
        setState(() => _picking = false);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _picking = false);
      showSnack(context, 'تعذّر قراءة الملف المختار: $e', error: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final maxH = MediaQuery.of(context).size.height * 0.78;
    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxH),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Icon(Icons.folder_copy_rounded,
                      color: AppColors.primaryOf(context)),
                  const SizedBox(width: 8),
                  const Expanded(
                    child: Text(
                      'استعادة من النسخ المحلية',
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                  if (widget.restoreAllowed)
                    IconButton(
                      tooltip: context.tr('استيراد ملف خارجي (+)'),
                      onPressed: _picking ? null : _pickExternal,
                      icon: _picking
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.add_circle_outline_rounded,
                              size: 24),
                    ),
                ],
              ),
              if (widget.locationLabel.isNotEmpty) ...[
                const SizedBox(height: 2),
                Text(
                  'مجلد الحفظ: ${widget.locationLabel}',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11,
                    color: AppColors.text3Of(context),
                  ),
                ),
              ],
              if (!widget.restoreAllowed) ...[
                const SizedBox(height: 8),
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: AppColors.accentSoftOf(context),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: AppColors.accentOf(context).withValues(alpha: 0.5),
                    ),
                  ),
                  child: Text(
                    'المزامنة السحابية نشطة حالياً — يمكنك مشاركة النسخ المحفوظة، بينما تتطلب الاستعادة إيقاف المزامنة أو العمل دون اتصال.',
                    style: TextStyle(
                      fontSize: 11.5,
                      height: 1.45,
                      fontWeight: FontWeight.w600,
                      color: Theme.of(context).brightness == Brightness.dark
                          ? AppColors.dText
                          : const Color(0xFF92400E),
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 10),
              if (widget.entries.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const EmptyState(
                        icon: Icons.archive_outlined,
                        title: 'لا توجد نسخ محلية محفوظة',
                        message:
                            'يمكنك إنشاء نسخة احتياطية جديدة أو الضغط على (+) لاستيراد ملف (.nexora / .db) من الجهاز.',
                      ),
                      if (widget.restoreAllowed) ...[
                        const SizedBox(height: 12),
                        FilledButton.icon(
                          onPressed: _picking ? null : _pickExternal,
                          icon: const Icon(Icons.add_rounded),
                          label: Text(context.tr('اختيار ملف من الجهاز')),
                        ),
                      ],
                    ],
                  ),
                )
              else
                Flexible(
                  child: ListView.separated(
                    shrinkWrap: true,
                    itemCount: widget.entries.length,
                    separatorBuilder: (_, __) => const SizedBox(height: 8),
                    itemBuilder: (ctx, i) {
                      final entry = widget.entries[i];
                      final isSafety = entry.kind == 'safety';
                      final isAuto = entry.kind == 'auto';
                      return Card(
                        margin: EdgeInsets.zero,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                          side: BorderSide(color: AppColors.borderOf(context)),
                        ),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 10,
                          ),
                          child: Row(
                            children: [
                              Container(
                                width: 38,
                                height: 38,
                                decoration: BoxDecoration(
                                  color: (isSafety
                                          ? const Color(0xFFD97706)
                                          : AppColors.primaryOf(context))
                                      .withValues(alpha: 0.12),
                                  borderRadius: BorderRadius.circular(10),
                                ),
                                child: Icon(
                                  isSafety
                                      ? Icons.health_and_safety_outlined
                                      : (isAuto
                                          ? Icons.schedule_rounded
                                          : Icons.archive_outlined),
                                  size: 20,
                                  color: isSafety
                                      ? const Color(0xFFD97706)
                                      : AppColors.primaryOf(context),
                                ),
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Row(
                                      children: [
                                        Flexible(
                                          child: Text(
                                            entry.displayTypeLabel,
                                            style: const TextStyle(
                                              fontSize: 13,
                                              fontWeight: FontWeight.w800,
                                            ),
                                          ),
                                        ),
                                        if (entry.isInPublicFolder) ...[
                                          const SizedBox(width: 6),
                                          Container(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 6,
                                              vertical: 2,
                                            ),
                                            decoration: BoxDecoration(
                                              color: const Color(0xFF16A34A)
                                                  .withValues(alpha: 0.12),
                                              borderRadius:
                                                  BorderRadius.circular(6),
                                            ),
                                            child: const Text(
                                              'مجلد عام',
                                              style: TextStyle(
                                                fontSize: 9.5,
                                                fontWeight: FontWeight.w700,
                                                color: Color(0xFF15803D),
                                              ),
                                            ),
                                          ),
                                        ],
                                      ],
                                    ),
                                    const SizedBox(height: 2),
                                    Text(
                                      '${entry.displayDateTime}${entry.sizeLabel.isNotEmpty ? ' • ${entry.sizeLabel}' : ''}',
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        color: AppColors.text2Of(context),
                                      ),
                                    ),
                                    Text(
                                      entry.name,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 10.5,
                                        color: AppColors.text3Of(context),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              IconButton(
                                tooltip: ctx.tr('مشاركة'),
                                onPressed: () => Share.shareXFiles([
                                  XFile(entry.file.path),
                                ], subject: entry.name),
                                icon:
                                    const Icon(Icons.share_outlined, size: 19),
                              ),
                              IconButton(
                                tooltip: widget.restoreAllowed
                                    ? 'استعادة هذه النسخة'
                                    : 'الاستعادة مقيدة أثناء المزامنة',
                                onPressed: widget.restoreAllowed
                                    ? () =>
                                        Navigator.of(context).pop(entry.file)
                                    : null,
                                icon: Icon(
                                  Icons.restore_rounded,
                                  size: 20,
                                  color: widget.restoreAllowed
                                      ? AppColors.primaryOf(context)
                                      : AppColors.text3Of(context),
                                ),
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// نافذة استعراض نسخ Google Drive المدمجة (Drive Backup Picker).
/// تعرض قائمة النسخ المطابقة لبادئة التطبيق مع شريط بحث علوي للفلترة اللحظية،
/// وحجم كل ملف، وأيقونة مشاركة سريعة، وإمكانية الضغط على أي نسخة لتنزيلها واستعادتها.
Future<File?> showDriveBackupPickerDialog(
  BuildContext context, {
  GoogleDriveService? driveService,
  String? workspaceId,
  bool restoreAllowed = true,
}) {
  return showDialog<File?>(
    context: context,
    builder: (_) => DriveBackupPickerDialog(
      driveService: driveService ?? GoogleDriveService.instance,
      workspaceId: workspaceId,
      restoreAllowed: restoreAllowed,
    ),
  );
}

class DriveBackupPickerDialog extends StatefulWidget {
  final GoogleDriveService driveService;
  final String? workspaceId;
  final bool restoreAllowed;
  const DriveBackupPickerDialog({
    super.key,
    required this.driveService,
    this.workspaceId,
    this.restoreAllowed = true,
  });

  @override
  State<DriveBackupPickerDialog> createState() =>
      _DriveBackupPickerDialogState();
}

class _DriveBackupPickerDialogState extends State<DriveBackupPickerDialog> {
  final TextEditingController _searchCtrl = TextEditingController();
  List<GoogleDriveBackupInfo> _allBackups = const [];
  bool _loading = true;
  String? _downloadingId;
  String? _sharingId;
  String? _error;
  String _query = '';

  @override
  void initState() {
    super.initState();
    _loadBackups();
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadBackups() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final list = await widget.driveService.listBackups(
        workspaceId: widget.workspaceId,
      );
      if (!mounted) return;
      setState(() {
        _allBackups = list;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '$e';
        _loading = false;
      });
    }
  }

  List<GoogleDriveBackupInfo> get _filteredBackups {
    final q = _query.trim().toLowerCase();
    if (q.isEmpty) return _allBackups;
    return _allBackups.where((b) {
      final nameMatch = b.name.toLowerCase().contains(q);
      final dateStr =
          b.modifiedTime != null ? Fmt.dateTime(b.modifiedTime!) : '';
      return nameMatch || dateStr.toLowerCase().contains(q);
    }).toList();
  }

  Future<void> _selectAndDownload(GoogleDriveBackupInfo item) async {
    if (!widget.restoreAllowed) {
      setState(() {
        _error = BackupEngine.syncActiveRestoreDisabledMessage;
      });
      return;
    }
    if (_downloadingId != null || _sharingId != null) return;
    setState(() {
      _downloadingId = item.id.isNotEmpty ? item.id : item.name;
      _error = null;
    });
    try {
      Directory dir;
      if (Platform.environment.containsKey('FLUTTER_TEST') ||
          widget.driveService.debugDownloadBackupByIdOverride != null) {
        dir = Directory.systemTemp;
      } else {
        try {
          dir = await getTemporaryDirectory();
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('backup_screen.temp_dir_share', e, stackTrace: st);
          dir = Directory.systemTemp;
        }
      }
      final safeName = item.name.replaceAll(RegExp(r'[^\w\-. ]'), '_');
      final target = File(
        p.join(
          dir.path,
          'drive_${DateTime.now().millisecondsSinceEpoch}_$safeName',
        ),
      );
      if (item.id.isNotEmpty) {
        await widget.driveService.downloadBackupById(item.id, target);
      } else {
        await widget.driveService.downloadLatestTo(target);
      }
      if (!mounted) return;
      Navigator.of(context).pop(target);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _downloadingId = null;
        _error = 'تعذّر تنزيل النسخة: $e';
      });
    }
  }

  Future<void> _shareBackup(GoogleDriveBackupInfo item) async {
    if (_downloadingId != null || _sharingId != null) return;
    setState(() {
      _sharingId = item.id.isNotEmpty ? item.id : item.name;
      _error = null;
    });
    try {
      Directory dir;
      try {
        dir = await getTemporaryDirectory();
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('backup_screen.temp_dir_export', e, stackTrace: st);
        dir = Directory.systemTemp;
      }
      final safeName = item.name.replaceAll(RegExp(r'[^\w\-. ]'), '_');
      final target = File(p.join(dir.path, safeName));
      if (item.id.isNotEmpty) {
        await widget.driveService.downloadBackupById(item.id, target);
      } else {
        await widget.driveService.downloadLatestTo(target);
      }
      await Share.shareXFiles(
        [XFile(target.path)],
        subject: 'نسخة احتياطية — ${item.name}',
      );
    } catch (e) {
      if (mounted) {
        setState(() => _error = 'تعذّرت مشاركة النسخة: $e');
      }
    } finally {
      if (mounted) {
        setState(() => _sharingId = null);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final filtered = _filteredBackups;
    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 520, maxHeight: 620),
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(
                    Icons.cloud_download_rounded,
                    color: AppColors.primaryOf(context),
                  ),
                  const SizedBox(width: 8),
                  const Expanded(
                    child: Text(
                      'نسخ Google Drive الاحتياطية',
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: context.tr('تحديث القائمة'),
                    onPressed: _loading ? null : _loadBackups,
                    icon: const Icon(Icons.refresh_rounded, size: 20),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              // شريط بحث علوي للفلترة اللحظية بين النسخ
              TextField(
                controller: _searchCtrl,
                onChanged: (v) => setState(() => _query = v),
                decoration: InputDecoration(
                  hintText: context.tr('ابحث في النسخ بالاسم أو التاريخ…'),
                  prefixIcon: const Icon(Icons.search_rounded, size: 20),
                  suffixIcon: _query.isNotEmpty
                      ? IconButton(
                          icon: const Icon(Icons.clear_rounded, size: 18),
                          onPressed: () {
                            _searchCtrl.clear();
                            setState(() => _query = '');
                          },
                        )
                      : null,
                  isDense: true,
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 10,
                  ),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
              ),
              if (!widget.restoreAllowed) ...[
                const SizedBox(height: 8),
                Container(
                  padding: const EdgeInsets.all(9),
                  decoration: BoxDecoration(
                    color: AppColors.accentSoftOf(context),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: AppColors.accentOf(context).withValues(alpha: 0.45),
                    ),
                  ),
                  child: Text(
                    'المزامنة السحابية نشطة — يمكنك استعراض النسخ ومشاركتها الآن، أما الاستعادة فتتطلب إيقاف المزامنة أو العمل أوفلاين.',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: Theme.of(context).brightness == Brightness.dark
                          ? AppColors.dText
                          : const Color(0xFF92400E),
                    ),
                  ),
                ),
              ],
              if (_error != null) ...[
                const SizedBox(height: 8),
                Text(
                  _error!,
                  style: TextStyle(
                    color: AppColors.dangerOf(context),
                    fontSize: 12,
                  ),
                ),
              ],
              const SizedBox(height: 10),
              Expanded(
                child: _loading
                    ? const Center(child: CircularProgressIndicator())
                    : filtered.isEmpty
                        ? EmptyState(
                            icon: Icons.cloud_off_outlined,
                            title: _query.isEmpty
                                ? 'لا توجد نسخ محفوظة'
                                : 'لا توجد نتائج مطابقة',
                            message: _query.isEmpty
                                ? 'لم يُعثر على نسخ احتياطية مطابقة لبادئة التطبيق على Google Drive.'
                                : 'جرّب البحث بكلمة أو تاريخ آخر.',
                          )
                        : ListView.separated(
                            itemCount: filtered.length,
                            separatorBuilder: (_, __) =>
                                const SizedBox(height: 8),
                            itemBuilder: (ctx, i) {
                              final item = filtered[i];
                              final keyId =
                                  item.id.isNotEmpty ? item.id : item.name;
                              final isDownloading = _downloadingId == keyId;
                              final isSharing = _sharingId == keyId;
                              return Card(
                                margin: EdgeInsets.zero,
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(12),
                                  side: BorderSide(
                                    color: AppColors.borderOf(context),
                                  ),
                                ),
                                child: InkWell(
                                  borderRadius: BorderRadius.circular(12),
                                  onTap: widget.restoreAllowed
                                      ? () => _selectAndDownload(item)
                                      : null,
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 12,
                                      vertical: 10,
                                    ),
                                    child: Row(
                                      children: [
                                        Container(
                                          width: 40,
                                          height: 40,
                                          decoration: BoxDecoration(
                                            color: AppColors.primaryOf(context)
                                                .withValues(alpha: 0.12),
                                            borderRadius:
                                                BorderRadius.circular(10),
                                          ),
                                          child: isDownloading
                                              ? const Padding(
                                                  padding: EdgeInsets.all(10),
                                                  child:
                                                      CircularProgressIndicator(
                                                    strokeWidth: 2,
                                                  ),
                                                )
                                              : Icon(
                                                  Icons.folder_zip_outlined,
                                                  color: AppColors.primaryOf(
                                                    context,
                                                  ),
                                                ),
                                        ),
                                        const SizedBox(width: 10),
                                        Expanded(
                                          child: Column(
                                            crossAxisAlignment:
                                                CrossAxisAlignment.start,
                                            children: [
                                              Text(
                                                item.name,
                                                style: const TextStyle(
                                                  fontWeight: FontWeight.w700,
                                                  fontSize: 13,
                                                ),
                                              ),
                                              const SizedBox(height: 4),
                                              Wrap(
                                                spacing: 10,
                                                runSpacing: 2,
                                                children: [
                                                  if (item.modifiedTime != null)
                                                    Text(
                                                      Fmt.dateTime(
                                                        item.modifiedTime!,
                                                      ),
                                                      style: TextStyle(
                                                        fontSize: 11.5,
                                                        color:
                                                            AppColors.text3Of(
                                                          context,
                                                        ),
                                                      ),
                                                    ),
                                                  if (item.sizeLabel.isNotEmpty)
                                                    Text(
                                                      item.sizeLabel,
                                                      style: TextStyle(
                                                        fontSize: 11.5,
                                                        fontWeight:
                                                            FontWeight.w700,
                                                        color:
                                                            AppColors.primaryOf(
                                                          context,
                                                        ),
                                                      ),
                                                    ),
                                                ],
                                              ),
                                            ],
                                          ),
                                        ),
                                        IconButton(
                                          tooltip: ctx.tr('مشاركة الملف'),
                                          onPressed: isSharing
                                              ? null
                                              : () => _shareBackup(item),
                                          icon: isSharing
                                              ? const SizedBox(
                                                  width: 18,
                                                  height: 18,
                                                  child:
                                                      CircularProgressIndicator(
                                                    strokeWidth: 2,
                                                  ),
                                                )
                                              : const Icon(
                                                  Icons.share_outlined,
                                                  size: 20,
                                                ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              );
                            },
                          ),
              ),
              const SizedBox(height: 12),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: () => Navigator.of(context).pop(null),
                    child: Text(context.tr('إلغاء')),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// نافذة التحذير المالي الحرج عند محاولة استعادة نسخة أقدم من البيانات المحلية الحالية.
/// تطلب كتابة تأكيد صريح من المدير للمتابعة.
Future<String?> showOlderBackupConflictDialog(
  BuildContext context, {
  required BackupInspectionResult inspection,
}) {
  return showDialog<String?>(
    context: context,
    barrierDismissible: false,
    builder: (_) => OlderBackupConflictDialog(inspection: inspection),
  );
}

class OlderBackupConflictDialog extends StatefulWidget {
  final BackupInspectionResult inspection;
  const OlderBackupConflictDialog({
    super.key,
    required this.inspection,
  });

  @override
  State<OlderBackupConflictDialog> createState() =>
      _OlderBackupConflictDialogState();
}

class _OlderBackupConflictDialogState extends State<OlderBackupConflictDialog> {
  final TextEditingController _confirmCtrl = TextEditingController();
  String _typed = '';

  bool get _isConfirmed {
    final t = _typed.trim();
    return t == 'استعادة' || t == 'موافق' || t.toUpperCase() == 'RESTORE';
  }

  @override
  void dispose() {
    _confirmCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final warningText = widget.inspection.criticalWarningMessage;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final dangerColor = AppColors.dangerOf(context);
    final dangerBoxBg =
        isDark ? const Color(0xFF2D1619) : const Color(0xFFFEE2E2);
    final dangerTextColor =
        isDark ? const Color(0xFFFECACA) : const Color(0xFF7F1D1D);
    return AlertDialog(
      backgroundColor: isDark ? AppColors.dSurface : const Color(0xFFFEF2F2),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: dangerColor, width: 1.8),
      ),
      icon: Icon(
        Icons.warning_amber_rounded,
        color: dangerColor,
        size: 44,
      ),
      title: Text(
        context.tr('تحذير مالي حرج'),
        style: TextStyle(
          color: isDark ? const Color(0xFFFCA5A5) : const Color(0xFF991B1B),
          fontWeight: FontWeight.w900,
          fontSize: 18,
        ),
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: dangerBoxBg,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: dangerColor.withValues(alpha: 0.65)),
              ),
              child: Text(
                warningText,
                style: TextStyle(
                  color: dangerTextColor,
                  fontWeight: FontWeight.w700,
                  fontSize: 13,
                  height: 1.6,
                ),
              ),
            ),
            if ((widget.inspection.schemaUpgradeWarning ?? '').trim().isNotEmpty) ...[
              const SizedBox(height: 10),
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: AppColors.accentOf(context).withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: AppColors.accentOf(context).withValues(alpha: 0.45),
                  ),
                ),
                child: Text(
                  widget.inspection.schemaUpgradeWarning!.trim(),
                  style: TextStyle(
                    color: AppColors.textOf(context),
                    fontWeight: FontWeight.w600,
                    fontSize: 12.5,
                    height: 1.5,
                  ),
                ),
              ),
            ],
            const SizedBox(height: 14),
            Text(
              'لتأكيد المتابعة على مسؤوليتك، اكتب كلمة «استعادة» في الحقل أدناه '
              '(سيتم حفظ لقطة أمان تلقائية لبياناتك الحالية قبل الاستبدال):',
              style: TextStyle(
                color: dangerTextColor,
                fontSize: 12.5,
                height: 1.5,
              ),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _confirmCtrl,
              onChanged: (v) => setState(() => _typed = v),
              decoration: InputDecoration(
                hintText: context.tr('اكتب: استعادة'),
                filled: true,
                fillColor: AppColors.surface2Of(context),
                isDense: true,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(null),
          child: Text(context.tr('إلغاء')),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: const Color(0xFFDC2626),
          ),
          onPressed: _isConfirmed
              ? () => Navigator.of(context).pop(_typed.trim())
              : null,
          child: Text(context.tr('تأكيد الاستعادة')),
        ),
      ],
    );
  }
}

/// سجل النشاط — نقل شاشة `activity.js`.
class ActivityScreen extends ConsumerWidget {
  const ActivityScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final acts = ref.watch(activityProvider);

    return acts.when(
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (e, _) => EmptyState(
        icon: Icons.error_outline,
        title: 'تعذّر تحميل السجل',
        message: '$e',
      ),
      data: (items) {
        if (isDesktopLayout(context)) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              DesktopPageHeader(
                icon: Icons.history_rounded,
                title: 'سجل النشاط والتدقيق',
                subtitle: 'سجل التغييرات والإضافات والتعديلات المنفّذة في النظام',
                countLabel: '${items.length} عملية',
                actions: [
                  if (items.isNotEmpty)
                    OutlinedButton.icon(
                      onPressed: () async {
                        final ok = await confirmDialog(
                          context,
                          title: 'مسح سجل النشاط',
                          message: 'سيُمسح السجل بالكامل.',
                          danger: true,
                        );
                        if (ok) {
                          await ref.read(repoProvider).clearActivity();
                          bump(ref);
                        }
                      },
                      icon: Icon(
                        Icons.delete_sweep_outlined,
                        size: 18,
                        color: AppColors.dangerOf(context),
                      ),
                      label: Text(
                        context.tr('مسح السجل'),
                        style: TextStyle(color: AppColors.dangerOf(context)),
                      ),
                    ),
                ],
              ),
              Expanded(
                child: ListView(
                  padding: const EdgeInsets.only(bottom: 24),
                  children: [
                    DesktopDataTable(
                      emptyState: const Padding(
                        padding: EdgeInsets.symmetric(vertical: 48),
                        child: EmptyState(
                          icon: Icons.history,
                          title: 'لا نشاط بعد',
                          message: 'كل إضافة أو تعديل أو حذف سيظهر هنا.',
                        ),
                      ),
                      columns: const [
                        DesktopTableColumn(
                          label: 'النشاط / الإجراء',
                          minWidth: 260,
                          flex: 4,
                        ),
                        DesktopTableColumn(
                          label: 'المستخدم',
                          minWidth: 140,
                          flex: 2,
                        ),
                        DesktopTableColumn(
                          label: 'الوقت',
                          minWidth: 130,
                          flex: 2,
                        ),
                        DesktopTableColumn(
                          label: 'التفاصيل',
                          minWidth: 70,
                          flex: 1,
                          alignment: AlignmentDirectional.centerEnd,
                        ),
                      ],
                      rows: [
                        for (final a in items)
                          DesktopTableRowData(
                            onTap: () => showActivityDetails(context, ref, a),
                            cells: [
                              Row(
                                children: [
                                  Container(
                                    width: 8,
                                    height: 8,
                                    decoration: BoxDecoration(
                                      color: AppColors.primaryOf(context),
                                      shape: BoxShape.circle,
                                    ),
                                  ),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: Text(
                                      '${a['text']}',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        fontSize: 13,
                                        fontWeight: FontWeight.w700,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                              Text(
                                '${a['user_name'] ?? ''}'.isEmpty
                                    ? '—'
                                    : '${a['user_name']}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12.5,
                                  color: AppColors.text2Of(context),
                                ),
                              ),
                              Text(
                                Fmt.relative(
                                  DateTime.tryParse(
                                        (a['created_at'] ?? '') as String,
                                      ) ??
                                      DateTime.now(),
                                  isEn: context.l10n.isEn,
                                ),
                                style: TextStyle(
                                  fontSize: 12,
                                  color: AppColors.text3Of(context),
                                ),
                              ),
                              Icon(
                                Icons.chevron_left,
                                size: 18,
                                color: AppColors.text3Of(context),
                              ),
                            ],
                          ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          );
        }

        if (items.isEmpty) {
          return const EmptyState(
            icon: Icons.history,
            title: 'لا نشاط بعد',
            message: 'كل إضافة أو تعديل أو حذف سيظهر هنا.',
          );
        }

        return ListView(
          padding: const EdgeInsets.fromLTRB(14, 12, 14, 96),
          children: [
            SectionTitle(
              'آخر التغييرات',
              actionLabel: 'مسح السجل',
              onAction: () async {
                final ok = await confirmDialog(
                  context,
                  title: 'مسح سجل النشاط',
                  message: 'سيُمسح السجل بالكامل.',
                  danger: true,
                );
                if (ok) {
                  await ref.read(repoProvider).clearActivity();
                  bump(ref);
                }
              },
            ),
            for (final a in items)
              Card(
                margin: const EdgeInsets.only(bottom: 8),
                child: InkWell(
                  borderRadius: BorderRadius.circular(12),
                  onTap: () => showActivityDetails(context, ref, a),
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Row(
                      children: [
                        Container(
                          width: 8,
                          height: 8,
                          decoration: BoxDecoration(
                            color: AppColors.primaryOf(context),
                            shape: BoxShape.circle,
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            '${a['text']}',
                            style: const TextStyle(
                              fontSize: 13.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        Column(
                          crossAxisAlignment: CrossAxisAlignment.end,
                          children: [
                            Text(
                              '${a['user_name'] ?? ''}',
                              style: TextStyle(
                                fontSize: 11,
                                color: AppColors.text3Of(context),
                              ),
                            ),
                            Text(
                              Fmt.relative(
                                DateTime.tryParse(
                                      (a['created_at'] ?? '') as String,
                                    ) ??
                                    DateTime.now(),
                                isEn: context.l10n.isEn,
                              ),
                              style: TextStyle(
                                fontSize: 10.5,
                                color: AppColors.text3Of(context),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(width: 6),
                        Icon(
                          Icons.chevron_left,
                          size: 18,
                          color: AppColors.text3Of(context),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}

/// نافذة تفاصيل نشاط واحد: النص الكامل، النوع، المنفّذ، الوقت الدقيق،
/// وبيانات السجل المرتبط إن كان ما يزال موجوداً.
Future<void> showActivityDetails(
  BuildContext context,
  WidgetRef ref,
  Map<String, Object?> a,
) async {
  final refType = '${a['ref_type'] ?? ''}';
  final refId = '${a['ref_id'] ?? ''}';
  final created = DateTime.tryParse('${a['created_at'] ?? ''}');

  final table = switch (refType) {
    'account' => 'accounts',
    'tx' => 'transactions',
    'voucher' => 'vouchers',
    'item' => 'items',
    'item_category' => 'item_categories',
    'user' => 'users',
    'stock' => 'stock_moves',
    _ => null,
  };
  final typeLabel = switch (refType) {
    'account' => 'حساب',
    'tx' => 'عملية حسابية',
    'voucher' => 'سند',
    'item' => 'صنف',
    'item_category' => 'فئة أصناف',
    'user' => 'مستخدم',
    'stock' => 'حركة مخزون',
    'trash' => 'سلة المهملات',
    _ => refType.isEmpty ? '—' : refType,
  };

  Map<String, Object?>? linked;
  if (table != null && refId.isNotEmpty) {
    try {
      final db = await ref.read(repoProvider).database;
      final rows = await db.query(
        table,
        where: 'id = ?',
        whereArgs: [refId],
        limit: 1,
      );
      if (rows.isNotEmpty) linked = rows.first;
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('backup_screen.google_auth_probe', e, stackTrace: st);
    }
  }

  final details = <(String, String)>[];
  void add(String label, Object? v) {
    final s = '$v'.trim();
    if (s.isNotEmpty && s != 'null') details.add((label, s));
  }

  if (linked != null) {
    add('الاسم', linked['name']);
    add('الرقم', linked['number']);
    add('البيان', linked['note'] ?? linked['description']);
    add('المبلغ', linked['amount']);
    add('العملة', linked['currency']);
    add('الكمية', linked['quantity']);
    add(
      'الحالة',
      switch ('${linked['status']}') {
        'approved' => 'معتمد',
        'draft' => 'مسودة',
        'cancelled' => 'ملغى',
        _ => '',
      },
    );
    final deleted = '${linked['deleted_at'] ?? ''}';
    if (deleted.isNotEmpty) details.add(('⚠️', 'هذا السجل محذوف حالياً'));
  }

  if (!context.mounted) return;
  await showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      icon: Icon(Icons.history, color: AppColors.primaryOf(ctx)),
      title: Text(ctx.tr('تفاصيل النشاط'), style: const TextStyle(fontSize: 17)),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: AppColors.surface2Of(ctx),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Text(
                '${a['text']}',
                style:
                    const TextStyle(fontWeight: FontWeight.w700, height: 1.6),
              ),
            ),
            const SizedBox(height: 12),
            _DetailRow(label: 'النوع', value: typeLabel),
            if (refId.isNotEmpty) _DetailRow(label: 'المعرّف', value: refId),
            _DetailRow(label: 'المنفّذ', value: '${a['user_name'] ?? '—'}'),
            if (created != null)
              _DetailRow(label: 'الوقت', value: Fmt.dateTime(created)),
            if (details.isNotEmpty) ...[
              const Divider(height: 20),
              Text(
                'بيانات السجل المرتبط',
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w700,
                  color: AppColors.text2Of(ctx),
                ),
              ),
              const SizedBox(height: 6),
              for (final d in details) _DetailRow(label: d.$1, value: d.$2),
            ] else if (table != null) ...[
              const SizedBox(height: 8),
              Text(
                'السجل المرتبط لم يعد موجوداً (حُذف أو استُبدل).',
                style: TextStyle(fontSize: 12, color: AppColors.text3Of(ctx)),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx),
          child: Text(ctx.tr('إغلاق')),
        ),
      ],
    ),
  );
}

/// سطر تفاصيل (تسمية: قيمة) داخل نافذة تفاصيل النشاط.
class _DetailRow extends StatelessWidget {
  final String label;
  final String value;
  const _DetailRow({required this.label, required this.value});

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 3),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: 70,
              child: Text(
                label,
                style: TextStyle(
                  fontSize: 12.5,
                  color: AppColors.text3Of(context),
                ),
              ),
            ),
            Expanded(
              child: Text(
                value,
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
      );
}
