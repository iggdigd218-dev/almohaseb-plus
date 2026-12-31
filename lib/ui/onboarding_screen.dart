import '../core/diagnostic_logger.dart';
import '../core/activity_templates.dart';
// شاشة الترحيب وتسجيل الدخول وإنشاء الحساب (Onboarding & Auth Gate):
//
// تصميم منظّم ومرتّب يفصل بوضوح بين:
//   0) المنشآت المحفوظة على هذا الجهاز (دخول وتبديل فوري بضغطة واحدة).
//   1) تسجيل الدخول لحساب مسجل مسبقاً (التعرف على الحساب واسترجاع منشأته من السحابة أو الجهاز).
//   2) إنشاء حساب ومنشأة جديدة (تأسيس منشأة بقاعدة بيانات SQLite معزولة nexora_${wsId}.db).
//   3) الانضمام لمنشأة قائمة كعضو / موظف (عبر رمز دعوة 6 أرقام أو باركود QR).
//   4) استخدام محلي مستقل (بدون بريد إلكتروني أو سحابة).
import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:sqflite/sqflite.dart' show ConflictAlgorithm;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

import '../core/accounting.dart';
import '../core/app_error_mapper.dart';
import '../core/app_version.dart';
import '../core/cloud_config.dart';
import '../core/device_names.dart';
import '../core/l10n.dart';
import '../core/security.dart';
import '../core/sfx.dart';
import '../core/theme.dart';
import '../data/google_drive_service.dart';
import '../data/providers.dart';
import '../data/repository.dart';
import '../data/sync/account_workspace.dart';
import '../data/sync/cloud_control_service.dart';
import '../data/sync/cloud_join.dart';
import '../data/sync/device_id.dart';
import '../data/sync/firebase_auth_service.dart';
import '../data/sync/hydration_progress.dart';
import 'workspace_hydration_dialog.dart';
import '../data/sync/google_auth_service.dart';
import '../data/sync/subscription_guard.dart';
import 'account_section.dart' show provisionCloudAfterSignIn;
import 'create_workspace_screen.dart';
import 'recovery_wizard_screen.dart';
import 'group_management_screen.dart';
import 'home_shell.dart';
import 'join_approval_flow.dart';
import 'lock_gate.dart';
import 'qr_pair_scanner.dart';
import 'update_section.dart' show showUpdateDialog, updateServiceProvider;
import '../data/services/onboarding_demo_service.dart';
import 'widgets.dart';

/// مفتاح علم «أُكمل الإعداد الأول» في جدول الإعدادات.
const kOnboardingDoneKey = 'has_completed_onboarding';

/// هل يجب عرض شاشة الإعداد الأول؟
/// تُعرض فقط إذا: لم يكتمل الإعداد من قبل، والوضع مستقل،
/// وقاعدة البيانات فارغة (لا حسابات إطلاقاً — مستخدم جديد كلياً).
/// أي حالة أخرى (ترقية تطبيق قائم، عضو مجموعة...) تُعلَّم مكتملة تلقائياً
/// حتى لا يُعاد الفحص في كل تشغيل.
Future<bool> shouldShowOnboarding(Repo repo) async {
  final st = await repo.settings();
  if (st[kOnboardingDoneKey] == '1') return false;
  final mode = await repo.workspaceMode();
  if (mode != 'standalone') {
    await repo.setSetting(kOnboardingDoneKey, '1');
    return false;
  }
  final accounts =
      await repo.accounts(includeArchived: true, includeDeleted: true);
  if (accounts.isNotEmpty) {
    await repo.setSetting(kOnboardingDoneKey, '1');
    return false;
  }
  return true;
}

/// يحفظ نتيجة الإعداد المصغّر ويعلّم الإعداد الأول مكتملاً.
/// لا يغيّر workspaceMode — الوضع المستقل هو الافتراضي أصلاً،
/// ومسار «متعدد الأجهزة» يمر عبر معالج المجموعة الذي يضبط الوضع بنفسه.
Future<void> completeOnboarding(
  Repo repo, {
  required String storeName,
  required String currencyCode,
  String phone = '',
  String activity = '',
  String email = '',
}) async {
  final name = storeName.trim().isEmpty ? 'متجري' : storeName.trim();
  await repo.setSetting('businessName', name);
  await repo.setSetting('defaultCurrency', currencyCode);
  if (phone.trim().isNotEmpty) {
    await repo.setSetting('phone', phone.trim());
    await repo.setSetting('whatsapp', phone.trim());
  }
  if (activity.trim().isNotEmpty) {
    await repo.setSetting('businessActivity', activity.trim());
  }
  if (email.trim().isNotEmpty) {
    await repo.setSetting('account.email', email.trim());
    await repo.setSetting('email', email.trim());
  }
  await repo.setSetting(kOnboardingDoneKey, '1');
}

/// يصنّف أخطاء تسجيل الدخول واسترجاع مساحة العمل إلى إحدى الرسائل الصريحة المعتمدة:
/// - «لا يوجد اتصال بالإنترنت، يرجى التحقق من الشبكة»
/// - «خطأ في البريد الإلكتروني / رقم الهاتف أو كلمة المرور»
/// - «لم يتم العثور على حسابك أو أي منشأة مرتبطة بهذا الحساب»
String classifyOnboardingAuthError(
  dynamic error, {
  bool isWorkspaceNotFound = false,
  bool isEn = false,
}) {
  if (isWorkspaceNotFound) {
    return isEn
        ? AppLocalizations.byBool(true).errAccountOrWorkspaceNotFound
        : AppLocalizations.errAccountOrWorkspaceNotFoundAr;
  }
  final raw = (error ?? '').toString().trim();
  final lower = raw.toLowerCase();
  final upper = raw.toUpperCase();

  if (lower.contains('socketexception') ||
      lower.contains('timeoutexception') ||
      lower.contains('failed host lookup') ||
      lower.contains('network is unreachable') ||
      lower.contains('connection refused') ||
      lower.contains('connection reset') ||
      lower.contains('connection closed') ||
      lower.contains('clientexception') ||
      lower.contains('handshakeexception') ||
      lower.contains('tlsexception') ||
      lower.contains('xmlhttprequest error') ||
      upper.contains('NETWORK_ERROR') ||
      lower.contains('no address associated with hostname') ||
      raw.contains('لا يوجد اتصال بالإنترنت') ||
      raw.contains('فشل الاتصال بالشبكة')) {
    return isEn ? AppLocalizations.byBool(true).errNoInternet : AppLocalizations.errNoInternetAr;
  }

  if (upper == 'USER_NOT_FOUND' ||
      upper == 'EMAIL_NOT_FOUND' ||
      upper.contains('USER_NOT_FOUND') ||
      upper.contains('EMAIL_NOT_FOUND') ||
      upper.contains('WORKSPACE_NOT_FOUND') ||
      raw.contains('لم يتم العثور على حسابك')) {
    return isEn ? AppLocalizations.byBool(true).errAccountOrWorkspaceNotFound : AppLocalizations.errAccountOrWorkspaceNotFoundAr;
  }

  if (upper.contains('INVALID_PASSWORD') ||
      upper.contains('WRONG_PASSWORD') ||
      upper.contains('WRONG-PASSWORD') ||
      upper.contains('INVALID_LOGIN_CREDENTIALS') ||
      upper.contains('INVALID-CREDENTIAL') ||
      upper.contains('INVALID_CREDENTIALS_OR_NOT_FOUND') ||
      upper.contains('INVALID_EMAIL') ||
      upper.contains('INVALID-EMAIL') ||
      raw.contains('كلمة المرور غير صحيحة') ||
      raw.contains('بيانات تسجيل الدخول غير صحيحة')) {
    return isEn ? AppLocalizations.byBool(true).errInvalidCredentials : AppLocalizations.errInvalidCredentialsAr;
  }

  if (upper.contains('TOO_MANY_ATTEMPTS') ||
      upper.contains('TOO-MANY-REQUESTS') ||
      lower.contains('too many attempts')) {
    return isEn
        ? 'Too many sign-in attempts. Wait a moment and retry or recover your account.'
        : 'تم تجاوز عدد محاولات تسجيل الدخول مؤقتاً. انتظر قليلاً ثم أعد المحاولة أو استعد حسابك.';
  }

  final mapped = AppErrorMapper.toUserFriendlyMessage(error, null, isEn);
  if (mapped == AppErrorMapper.networkErrorMessage) {
    return isEn ? AppLocalizations.byBool(true).errNoInternet : AppLocalizations.errNoInternetAr;
  }
  return mapped;
}

class OnboardingScreen extends ConsumerStatefulWidget {
  final String? initialNotice;
  const OnboardingScreen({super.key, this.initialNotice});

  @override
  ConsumerState<OnboardingScreen> createState() => _OnboardingScreenState();
}

class _OnboardingScreenState extends ConsumerState<OnboardingScreen> {
  final _emailCtrl = TextEditingController();
  final _passwordCtrl = TextEditingController();
  bool _obscurePassword = true;
  String? _authError;

  String? _choice;
  String _name = '';
  final String _phone = '';
  String _activity = '';
  String _currency = 'YER';
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _cleanupGhostDatabases();
    if (!Platform.environment.containsKey('FLUTTER_TEST')) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          unawaited(_checkOnboardingAppUpdate());
          unawaited(_checkClearedMemberAutoLogout());
        }
      });
    }
    if (widget.initialNotice != null && widget.initialNotice!.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        showDialog(
          context: context,
          builder: (dctx) => AlertDialog(
            title: Row(
              children: [
                const Icon(Icons.warning_amber_rounded,
                    color: Colors.amber, size: 24),
                const SizedBox(width: 8),
                Text(dctx.tr('تنبيه إنهاء الارتباط', 'Access Terminated Notice'),
                    style:
                        const TextStyle(fontSize: 15, fontWeight: FontWeight.bold)),
              ],
            ),
            content: Text(dctx.l10n.text(widget.initialNotice!)),
            actions: [
              FilledButton(
                // (PR-5) تطهير بقايا الطرد المحلية عند الإقرار بالتنبيه:
                // يبدأ العضو محاولته التالية من حالة نظيفة تماماً.
                onPressed: () async {
                  final nav = Navigator.of(dctx);
                  await _purgeLocalEjectionRemnants();
                  nav.pop();
                },
                child: Text(dctx.tr('حسناً فهمت', 'OK, Got It')),
              ),
            ],
          ),
        );
      });
    }
  }

  Future<void> _checkClearedMemberAutoLogout() async {
    try {
      final repo = ref.read(repoProvider);
      final accs =
          await repo.accounts(includeArchived: true, includeDeleted: true);
      if (accs.isNotEmpty) return;
      final localWs = await AccountWorkspace.findLocalWorkspacesOnDevice();
      if (localWs.isNotEmpty) return;
      final st = await repo.settings();
      final url = effectiveBackendUrl(st['cloudBackendUrl']);
      if (url.isEmpty) return;
      final cleared = await CloudJoin.detectAndFinalizeClearedMemberLogout(
        repo,
        backendUrl: url,
      ).timeout(const Duration(seconds: 6), onTimeout: () => false);
      if (cleared && mounted) {
        showSnack(
          context,
          'تم تحديث حالة خروج جهازك السابق من المنشأة على الخادم.',
        );
      }
    } catch (_) {}
  }

  Future<void> _checkOnboardingAppUpdate() async {
    try {
      final info = await ref.read(updateServiceProvider).check();
      if (!mounted || !info.hasUpdate) return;
      await showUpdateDialog(context, ref, info);
    } catch (_) {}
  }

  @override
  void dispose() {
    _emailCtrl.dispose();
    _passwordCtrl.dispose();
    super.dispose();
  }

  /// (PR-5) تطهير بقايا الطرد المحلية عند إقرار العضو بتنبيه إنهاء الارتباط
  /// أو قبل أي محاولة انضمام جديدة: أعلام العزل في sync_meta، ووسوم جهازنا
  /// في جدول الأجهزة، وسياق الانضمام المعلق، والمفاتيح العالقة في الذاكرة
  /// (بما فيها ما قد تخلفه إصدارات سابقة على الأجهزة).
  Future<void> _purgeLocalEjectionRemnants() async {
    try {
      final repo = ref.read(repoProvider);
      final db = await repo.database;
      await db.delete('sync_meta',
          where:
              "key IN ('selfRevoked', 'demotedToAgentBy', 'workspaceStatus')");
      await db.delete('settings', where: "key LIKE 'pendingJoin.%'");
      try {
        final ourId = await ensureDeviceId(repo);
        await db.update(
          'devices',
          {
            'revoked_at': '',
            'expelled_at': '',
            'is_paired': 1,
            'updated_at': DateTime.now().toIso8601String(),
          },
          where: 'id = ?',
          whereArgs: [ourId],
        );
      } catch (_) {}
    } catch (_) {}
    try {
      final prefs = await SharedPreferences.getInstance();
      for (final k in const [
        'ejected_flag',
        'is_ejected',
        'ejected',
        'ejection_dialog_pending',
        'last_ejection_reason',
        'auth_token',
      ]) {
        await prefs.remove(k);
      }
    } catch (_) {}
  }

  Future<void> _cleanupGhostDatabases() async {
    try {
      await AccountWorkspace.purgeGhostWorkspaceDatabasesOnDisk(
        currentWorkspaceId: ref.read(repoProvider).requireWorkspaceId,
      );
    } catch (_) {}
  }

  void _invalidateAllSessionProviders() {
    ref.invalidate(googleLinkedProvider);
    ref.invalidate(currentUserProvider);
    ref.invalidate(deviceRoleProvider);
    ref.invalidate(effectivePermissionsProvider);
    ref.invalidate(canManageGroupProvider);
    ref.invalidate(settingsProvider);
    ref.invalidate(isOwnerProvider);
    ref.invalidate(workspaceModeProvider);
    ref.invalidate(subscriptionProvider);
    bump(ref);
  }

  /// الانتقال إلى الشاشة الرئيسية (وإلى معالج المجموعة عند الاختيار الشبكي).
  Future<void> _finishAndNavigate() async {
    if (!mounted) return;
    final nav = Navigator.of(context);
    final goNetwork = _choice == 'network';
    nav.pushReplacement(
      MaterialPageRoute(builder: (_) => const LockGate(child: HomeShell())),
    );
    if (goNetwork) {
      nav.push(
        MaterialPageRoute(builder: (_) => const GroupManagementScreen()),
      );
    }
  }

  /// فتح منشأة محفوظة مسبقاً على هذا الجهاز بعد التحقق من كلمة المرور.
  Future<void> _openSavedDeviceWorkspace(
    WorkspaceInfo ws, {
    bool fromInternalFlow = false,
    String? verifiedPassword,
  }) async {
    if (_busy && !fromInternalFlow) return;
    Sfx.click();
    setState(() => _busy = true);
    try {
      final repo = ref.read(repoProvider);
      final st = await repo.settings();
      final url = effectiveBackendUrl(st['cloudBackendUrl']);

      try {
        ref.read(syncEngineProvider).stop();
      } catch (e) {
        debugPrint('stop syncEngine before switch warning: $e');
      }

      final ok = await AccountWorkspace.switchToExistingWorkspace(
        repo,
        backendUrl: url,
        targetWorkspaceId: ws.workspaceId,
      );

      if (!ok) {
        if (mounted) {
          showSnack(context, context.tr('تعذّر فتح المنشأة المحددة', 'Failed to open selected workspace'), error: true);
        }
        return;
      }

      final cleanPw = (verifiedPassword ?? '').trim();
      if (cleanPw.isNotEmpty) {
        final h = Security.hash(cleanPw);
        await repo.setSetting('password_hash', h);
        await repo.setSetting('account.passwordHash', h);
        await AccountWorkspace.updateLocalWorkspacePasswordCache(
          workspaceId: ws.workspaceId,
          newHash: h,
          repo: repo,
        );
      }

      try {
        final engine = ref.read(syncEngineProvider);
        await engine.start();
        unawaited(engine.forceSyncNow());
      } catch (e) {
        debugPrint('restart syncEngine after switch warning: $e');
      }

      _invalidateAllSessionProviders();
      Sfx.success();
      if (!mounted) return;
      Navigator.of(context, rootNavigator: true).pushAndRemoveUntil(
        MaterialPageRoute(builder: (_) => const LockGate(child: HomeShell())),
        (route) => false,
      );
    } catch (e) {
      if (!mounted) return;
      showSnack(context, context.l10n.isEn ? 'Error opening workspace: $e' : 'خطأ أثناء فتح المنشأة: $e', error: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// المتابعة بدون حساب سحابي — عمل محلي كامل ومستقل تماماً (ممنوع إنشاء مساحة عمل أو الارتباط بالسحابة).
  Future<void> _startLocal({bool withDemoData = false}) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final repo = ref.read(repoProvider);
      try {
        ref.read(syncEngineProvider).stop();
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('onboarding.stop_sync', e, stackTrace: st);
      }
      try {
        CloudControlService.instance.stop();
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('onboarding.stop_cloud', e, stackTrace: st);
      }
      try {
        final db = await repo.database;
        await GoogleAuthService(db).signOut();
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('onboarding.signout_auth', e, stackTrace: st);
      }
      try {
        await GoogleDriveService.instance.signOut();
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('onboarding.signout_drive', e, stackTrace: st);
      }
      try {
        await FirebaseAuthRest.clearSession(repo, keepDatabaseOpen: true);
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('onboarding.clear_session', e, stackTrace: st);
      }
      await completeOnboarding(
        repo,
        storeName: _name,
        currencyCode: _currency,
        phone: _phone,
        activity: _activity,
      );
      // تفعيل قالب النشاط التجاري والهوية مباشرة في إعدادات المنشأة محلياً
      final resolvedTId = ActivityTemplateRegistry.resolveTemplateId(legacyBusinessActivity: _activity);
      final manifest = ActivityTemplateRegistry.manifestFor(resolvedTId);
      for (final entry in manifest.toCapabilitySettings().entries) {
        await repo.setSetting(entry.key, entry.value);
      }
      await repo.setSetting('account.type', 'individual');
      await repo.setSetting('account.email', '');
      await repo.setSetting('email', '');
      await repo.setSetting('drive.backup_email', '');
      await repo.setSetting('cloudWorkspaceProvisioned', '0');
      await repo.setSetting('sync.workspaceId', 'default');
      repo.debugSetWorkspaceId('default');
      try {
        final db = await repo.database;
        final now = DateTime.now().toIso8601String();
        await db.delete('google_auth');
        await db.delete('workspaces', where: "id != 'default'");
        await db.insert(
          'workspaces',
          {
            'id': 'default',
            'name': _name.trim().isNotEmpty ? _name.trim() : 'متجري',
            'owner_google_id': '',
            'owner_email': '',
            'owner_name': '',
            'created_at': now,
            'updated_at': now,
          },
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
        await db.insert(
          'sync_meta',
          {'key': 'workspaceMode', 'value': 'standalone'},
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('onboarding.reset_local_ws', e, stackTrace: st);
      }
      await repo.restoreManagerOwnership(syncToCloud: false);
      await repo.checkAndAutoPromoteManager();
      await repo.ensureSelfPermissionRow(roleCode: 'admin');
      if (withDemoData) {
        await OnboardingDemoService.seedDemoData(repo);
      }
      _invalidateAllSessionProviders();
      await _finishAndNavigate();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// فحص واسترجاع المنشأة لحساب مصادق عليه أو تحويله تلقائياً لشاشة إنشاء حساب جديد
  /// مع تعبئة البريد الإلكتروني مسبقاً في حال عدم وجود منشأة سابقة.
  Future<void> _resolveWorkspaceOrRedirectToRegister({
    required FirebaseAccount account,
    required bool isLoginFlow,
    bool redirectToRegisterIfNotFound = false,
    String? verifiedPassword,
  }) async {
    final repo = ref.read(repoProvider);
    FirebaseAuthRest.primeAccountInMemory(account);
    final cleanAuthEmail = account.email.trim().toLowerCase();
    final st = await repo.settings();
    final url = effectiveBackendUrl(st['cloudBackendUrl']);

    final devId = await ensureDeviceId(repo);
    final rawFp =
        await SubscriptionGuard.hardwareFingerprintRaw() ?? 'fallback:$devId';
    final hwFp = SubscriptionGuard.fingerprintHash(rawFp);

    final localMatches = await AccountWorkspace.findLocalWorkspacesOnDevice(
      filterEmail: account.email,
    );
    CloudWorkspaceResolution cloudRes =
        const CloudWorkspaceResolution.notFound();
    if (url.isNotEmpty) {
      try {
        cloudRes = await AccountWorkspace.resolveWorkspaceInCloud(
          backendUrl: url,
          email: account.email,
          uid: account.uid,
          deviceId: devId,
          deviceFingerprint: hwFp,
        );
      } catch (e) {
        debugPrint('resolveWorkspaceInCloud error: $e');
        cloudRes = const CloudWorkspaceResolution.networkError();
      }
    }

    final hasExistingWorkspace = cloudRes.found || localMatches.isNotEmpty;

    // في حال فشل الاتصال وعدم وجود نسخة محلية مطابقة:
    // إيقاف التحميل فوراً وإظهار رسالة انقطاع الشبكة الصريحة.
    if (!hasExistingWorkspace && cloudRes.isNetworkOrTimeoutError) {
      if (!mounted) return;
      setState(() {
        _authError = AppLocalizations.of(context).errNoInternet;
        _busy = false;
      });
      Sfx.error();
      return;
    }

    // ══ (إصلاح المنشآت الوهمية) المنشأة المحلية المعتمدة أولى من كل شيء ══
    WorkspaceInfo? trustedLocal;
    for (final w in localMatches) {
      final sn = w.storeName.trim();
      final hasRealName = sn.isNotEmpty &&
          sn != 'متجري' &&
          sn != 'منشأتي' &&
          !sn.startsWith('منشأة (') &&
          !sn.startsWith('منشأة(');
      if (hasRealName) {
        trustedLocal = w;
        break;
      }
    }

    final existingWsId = trustedLocal?.workspaceId ??
        (cloudRes.found
            ? cloudRes.workspaceId
            : (localMatches.isNotEmpty
                ? localMatches.first.workspaceId
                : ''));
    final existingStoreName = (cloudRes.meta?['storeName'] ??
            cloudRes.meta?['store_name'] ??
            cloudRes.meta?['businessName'] ??
            (localMatches.isNotEmpty ? localMatches.first.storeName : ''))
        .toString()
        .trim();

    if (!isLoginFlow && hasExistingWorkspace && existingWsId.isNotEmpty) {
      if (!mounted) return;
      final decision = await showDialog<String>(
        context: context,
        builder: (dctx) => AlertDialog(
          title: Text(
            dctx.tr('البريد الإلكتروني مسجل مسبقاً', 'Email Already Registered'),
            style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800),
          ),
          content: Text(
            dctx.l10n.isEn
                ? 'The email (${account.email}) is already linked to a registered workspace${existingStoreName.isNotEmpty ? ' named «$existingStoreName»' : ''}.\n\nOnly one workspace per email is allowed. Would you like to open your existing workspace?'
                : 'البريد الإلكتروني (${account.email}) مرتبط بمنشأة مسجلة مسبقاً${existingStoreName.isNotEmpty ? ' باسم «$existingStoreName»' : ''}.\n\nلا يُسمح بإنشاء أكثر من منشأة بنفس البريد الإلكتروني. هل ترغب بفتح منشأتك الحالية؟',
            style: const TextStyle(fontSize: 13.5, height: 1.6),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dctx).pop('cancel'),
              child: Text(dctx.tr('إلغاء', 'Cancel')),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dctx).pop('restore'),
              child: Text(dctx.tr('فتح منشأتي السابقة', 'Open My Previous Workspace')),
            ),
          ],
        ),
      );

      if (decision == 'cancel' || decision == null || !mounted) return;
    }

    if (hasExistingWorkspace && existingWsId.isNotEmpty) {
      bool restored = false;
      final hydrationCtrl = HydrationProgressController(isMemberFlow: false);
      var hydrationDialogOpen = false;
      Future<void>? hydrationDialogFuture;
      var hydrationDisposed = false;
      void disposeHydrationSafely() {
        if (hydrationDisposed) return;
        hydrationDisposed = true;
        final f = hydrationDialogFuture;
        if (f != null) {
          unawaited(f.whenComplete(hydrationCtrl.dispose));
        } else {
          disposeHydrationSafely();
        }
      }
      void closeHydrationDialog() {
        if (hydrationDialogOpen && mounted) {
          hydrationDialogOpen = false;
          Navigator.of(context, rootNavigator: true).pop();
        }
      }
      if (mounted) {
        hydrationCtrl.setAuthenticated(
          detail: 'تم تسجيل الدخول بنجاح — جاري تجهيز بيانات المنشأة...',
        );
        hydrationDialogOpen = true;
        hydrationDialogFuture = WorkspaceHydrationDialog.show<void>(
          context,
          controller: hydrationCtrl,
          workspaceLabel: existingStoreName.isNotEmpty
              ? existingStoreName
              : existingWsId,
          onClose: closeHydrationDialog,
        );
        unawaited(hydrationDialogFuture);
      }

      try {
        // إيقاف محرك المزامنة دائماً قبل تبديل ملف SQLite (سواء كان محلياً أو على جهاز جديد).
        try {
          ref.read(syncEngineProvider).stop();
        } catch (_) {}

        hydrationCtrl.setCheckingCloud(
          detail: 'جاري التحقق من ملكية المنشأة وجاهزية قاعدة البيانات...',
        );
        await HydrationStateStore.markHydrating(
          repo,
          workspaceId: existingWsId,
        );

        if (trustedLocal != null) {
          hydrationCtrl.setApplying(
            percent: 42,
            detail: 'جاري فتح نسخة المنشأة المعزولة على هذا الجهاز...',
          );
          try {
            restored = await AccountWorkspace.switchToExistingWorkspace(
              repo,
              backendUrl: url,
              targetWorkspaceId: trustedLocal.workspaceId,
              overrideAccount: account,
              resolutionMeta: cloudRes.meta,
              knownExistingInCloud: cloudRes.found,
            );
          } on CloudJoinException catch (e) {
            closeHydrationDialog();
            disposeHydrationSafely();
            if (!mounted) return;
            setState(() {
              _authError = e.message;
              _busy = false;
            });
            Sfx.error();
            return;
          } catch (e) {
            debugPrint('switchToExistingWorkspace trustedLocal warning: $e');
            restored = false;
          }
        }

        if (!restored && url.isNotEmpty) {
          hydrationCtrl.setDownloading(
            percent: 48,
            detail: 'جاري تنزيل بيانات المنشأة وربط حساب المالك من السحابة...',
          );
          try {
            final outcome = await AccountWorkspace.linkAccountOnly(
              repo,
              backendUrl: url,
              account: account,
              forceIsolateNewUser: false,
            );
            restored = outcome == AccountLinkOutcome.switched ||
                outcome == AccountLinkOutcome.migrated ||
                outcome == AccountLinkOutcome.recovered;
          } on CloudJoinException catch (e) {
            closeHydrationDialog();
            disposeHydrationSafely();
            if (!mounted) return;
            setState(() {
              _authError = e.message;
              _busy = false;
            });
            Sfx.error();
            return;
          } catch (e) {
            debugPrint('linkAccountOnly warning: $e');
          }
        }

        if (!restored) {
          hydrationCtrl.setDownloading(
            percent: 62,
            detail: 'جاري استيراد لقطة بيانات المنشأة من السحابة...',
          );
          try {
            restored = await AccountWorkspace.switchToExistingWorkspace(
              repo,
              backendUrl: url,
              targetWorkspaceId: existingWsId,
              overrideAccount: account,
              resolutionMeta: cloudRes.meta,
              knownExistingInCloud: cloudRes.found,
            );
          } on CloudJoinException catch (e) {
            closeHydrationDialog();
            disposeHydrationSafely();
            if (!mounted) return;
            setState(() {
              _authError = e.message;
              _busy = false;
            });
            Sfx.error();
            return;
          }
        }

      if (restored) {
        await repo.setSetting('account.type', 'enterprise');
        await repo.setSetting(kOnboardingDoneKey, '1');
        await repo.setSetting('onboardingCompleted', '1');
        await FirebaseAuthRest.saveSession(repo, account);
        if (cleanAuthEmail.isNotEmpty) {
          await repo.setSetting('account.email', cleanAuthEmail);
          await repo.setSetting('email', cleanAuthEmail);
          try {
            final targetDb = await repo.database;
            await GoogleAuthService(targetDb).persistAccount(
              googleId: account.uid,
              email: account.email,
              displayName: account.displayName,
              idToken: account.idToken,
            );
          } catch (_) {}
        }

        // مزامنة كلمة المرور المصادق بها محلياً وسحابياً (مثلاً بعد استعادة عبر رابط البريد الإلكتروني)
        final cleanVerifiedPw = (verifiedPassword ?? '').trim();
        if (cleanVerifiedPw.isNotEmpty) {
          final newHash = Security.hash(cleanVerifiedPw);
          await repo.setSetting('password_hash', newHash);
          await repo.setSetting('account.passwordHash', newHash);
          final activeWs = repo.requireWorkspaceId.trim();
          if (activeWs.isNotEmpty && activeWs != 'default') {
            await AccountWorkspace.updateLocalWorkspacePasswordCache(
              workspaceId: activeWs,
              newHash: newHash,
              repo: repo,
            );
            if (url.isNotEmpty) {
              try {
                final cloudScore = await AccountWorkspace.passwordRecallScore(
                  backendUrl: url,
                  workspaceId: activeWs,
                  candidate: cleanVerifiedPw,
                ).timeout(const Duration(seconds: 5), onTimeout: () => 1.0);
                if (cloudScore < 1.0) {
                  final curSt = await repo.settings();
                  await AccountWorkspace.applyRecoveredPassword(
                    backendUrl: url,
                    workspaceId: activeWs,
                    newPassword: cleanVerifiedPw,
                    phone: (curSt['phone'] ?? curSt['whatsapp'] ?? '').trim(),
                    email: cleanAuthEmail,
                    repo: repo,
                  );
                }
              } catch (_) {}
            }
          }
        }

        hydrationCtrl.setVerifying(
          detail: 'جاري التحقق من سلامة البيانات ومطابقة أحدث العمليات...',
        );
        // إعادة تشغيل محرك المزامنة على قاعدة البيانات الرسمية للمنشأة وجلب آخر التعديلات قبل فتح الشاشة الرئيسية
        try {
          hydrationCtrl.setSyncingDelta(
            percent: 88,
            detail: 'جاري استيراد ومطابقة أحدث العمليات من السحابة...',
          );
          final engine = ref.read(syncEngineProvider);
          engine.stop();
          await engine.start();
          await engine
              .forceSyncNow()
              .timeout(const Duration(seconds: 12), onTimeout: () {});
        } catch (_) {}

        final finalWs = repo.requireWorkspaceId.trim().isNotEmpty
            ? repo.requireWorkspaceId.trim()
            : existingWsId;
        await HydrationStateStore.markVerified(repo, workspaceId: finalWs);

        if (url.isNotEmpty) {
          await repo.setSetting('cloudWorkspaceProvisioned', '1');
          if (mounted) {
            unawaited(
              provisionCloudAfterSignIn(
                repo,
                ref,
                url,
                isExistingWorkspaceRestore: true,
              ),
            );
          }
        }

        hydrationCtrl.setVerified(
          detail: 'تم تحميل بيانات المنشأة بنجاح، جاري الدخول...',
        );
        await Future<void>.delayed(const Duration(milliseconds: 350));
        closeHydrationDialog();
        disposeHydrationSafely();

        _invalidateAllSessionProviders();
        Sfx.success();
        if (!mounted) return;
        Navigator.of(context, rootNavigator: true).pushAndRemoveUntil(
          MaterialPageRoute(
              builder: (_) => const LockGate(child: HomeShell())),
          (route) => false,
        );
        return;
      }

      closeHydrationDialog();
      disposeHydrationSafely();
      if (!mounted) return;
      setState(() {
        if (cloudRes.isNetworkOrTimeoutError) {
          _authError = AppLocalizations.of(context).errNoInternet;
        } else if (AccountWorkspace.lastSwitchAuthDenied) {
          final hasRealEmail = cleanAuthEmail.contains('@') &&
              !AccountWorkspace.isInternalPhoneEmail(cleanAuthEmail);
          _authError = context.l10n.isEn
              ? (hasRealEmail
                  ? 'This device is not yet authorized in the cloud (401). Tap «Sign in with Google» using ($cleanAuthEmail), or use «Forgot password?» to activate this device and restore all data.'
                  : 'This device is not yet authorized in the cloud (401). Use «Forgot password? → Admin Recovery Code» to activate this device and restore all data.')
              : (hasRealEmail
                  ? 'صلاحية هذا الجهاز غير موثّقة في السحابة بعد (401). اضغط «تسجيل الدخول عبر حساب Google» بنفس البريد ($cleanAuthEmail)، أو استخدم «نسيت كلمة المرور؟» (كود الاسترجاع من الإدارة أو رابط البريد) لتفعيل هذا الجهاز واستعادة كافة البيانات.'
                  : 'صلاحية هذا الجهاز غير موثّقة في السحابة بعد (401). استخدم «نسيت كلمة المرور؟ ← كود الاسترجاع من الإدارة» لتفعيل هذا الجهاز واستعادة كافة البيانات.');
        } else {
          _authError = AppLocalizations.of(context).errAccountOrWorkspaceNotFound;
        }
        _busy = false;
      });
      Sfx.error();
      return;
      } catch (e) {
        closeHydrationDialog();
        disposeHydrationSafely();
        if (!mounted) return;
        setState(() {
          _authError = AppErrorMapper.toUserFriendlyMessage(e);
          _busy = false;
        });
        Sfx.error();
        return;
      }
    }

    // إذا كان تدفق تسجيل دخول عادي بالبريد/كلمة المرور ولم يُعثر على أي منشأة سابقة:
    if (isLoginFlow && !redirectToRegisterIfNotFound) {
      if (!mounted) return;
      setState(() {
        _authError = AppLocalizations.of(context).errAccountOrWorkspaceNotFound;
        _busy = false;
      });
      Sfx.error();
      return;
    }

    // في حال تدفق إنشاء حساب جديد أو تسجيل دخول عبر Google وتأكد عدم وجود منشأة مسجلة (notFound):
    // يتم التوجيه فوراً إلى شاشة إكمال تسجيل بيانات المنشأة مع تعبئة البريد الإلكتروني مسبقاً.
    await FirebaseAuthRest.saveSession(repo, account);
    if (cleanAuthEmail.isNotEmpty) {
      await repo.setSetting('account.email', cleanAuthEmail);
      await repo.setSetting('email', cleanAuthEmail);
    }
    if (!mounted) return;
    Navigator.of(context, rootNavigator: true).push(
      MaterialPageRoute(
        builder: (_) => CreateWorkspaceScreen(
          ownerEmail: account.email,
          ownerUid: account.uid,
          ownerDisplayName: account.displayName,
        ),
      ),
    );
  }

  void _openCreateWorkspace() {
    final raw = _emailCtrl.text.trim().toLowerCase();
    final email = raw.contains('@') ? raw : '';
    final password = _passwordCtrl.text.trim();
    Navigator.of(context, rootNavigator: true).push(
      MaterialPageRoute(
        builder: (_) => CreateWorkspaceScreen(
          ownerEmail: email,
          initialPassword: password,
        ),
      ),
    );
  }

  /// فتح صفحة استعادة كلمة السر الموثقة (عبر رمز من الإدارة/مساعد الذكاء الاصطناعي أو رابط البريد الرسمي).
  Future<void> _openForgotPasswordScreen() async {
    if (_busy) return;
    Sfx.click();
    final raw = _emailCtrl.text.trim();
    final initialEmail = raw.contains('@') ? raw : '';
    final initialPhone = !raw.contains('@') ? raw : '';

    await Navigator.of(context, rootNavigator: true).push(
      MaterialPageRoute<bool>(
        builder: (_) => RecoveryWizardScreen(
          initialIdentifier:
              initialEmail.isNotEmpty ? initialEmail : initialPhone,
          countryDialCode: '+967',
        ),
      ),
    );
  }

  /// (R-05) فتح المنشأة بعد تحقّق قراءة-فقط من البصمة السحابية المعتمدة.
  /// لا يُنشأ حساب ولا تُكتب بيانات مالية؛ يحدّث البصمة المحلية لتسريع الدخول اللاحق.
  Future<void> _openVerifiedCloudWorkspace(
    PhoneWorkspaceRecoveryResult rec, {
    String? verifiedPassword,
  }) async {
    await FirebaseAuthRest.cloudIdToken();
    final resolvedHash = rec.passwordHash.trim().isNotEmpty
        ? rec.passwordHash.trim()
        : (verifiedPassword != null && verifiedPassword.trim().isNotEmpty
            ? Security.hash(verifiedPassword.trim())
            : '');
    if (resolvedHash.isNotEmpty) {
      await AccountWorkspace.updateLocalWorkspacePasswordCache(
        workspaceId: rec.workspaceId,
        newHash: resolvedHash,
      );
    }
    final effectiveEmail = rec.ownerEmail.trim().isNotEmpty
        ? rec.ownerEmail.trim().toLowerCase()
        : 'phone.${rec.workspaceId.toLowerCase()}@almohaseb.local';
    final liveAccount = FirebaseAuthRest.activeTokenAccount(
      email: effectiveEmail,
      displayName: rec.storeName,
    );
    final realUid = FirebaseAuthRest.currentUid.trim();
    final account = liveAccount ??
        FirebaseAccount(
          uid: (realUid.isNotEmpty && !realUid.startsWith('email:'))
              ? realUid
              : '',
          email: effectiveEmail,
          displayName: rec.storeName,
        );
    await _resolveWorkspaceOrRedirectToRegister(
      account: account,
      isLoginFlow: true,
      verifiedPassword: verifiedPassword,
    );
  }

  /// تسجيل الدخول عبر البريد الإلكتروني وكلمة المرور حصراً عبر Firebase Auth الرسمي أو المنشأة المحلية الموثقة.
  Future<void> _handleEmailLogin() async {
    if (_busy) return;
    final rawInput = _emailCtrl.text.trim();
    final email = rawInput.toLowerCase();
    final password = _passwordCtrl.text.trim();
    final isEmailInput = email.contains('@');
    final digits = rawInput.replaceAll(RegExp(r'[^\d]'), '');

    if (!isEmailInput && digits.length < 7) {
      setState(() => _authError = context.tr(
          'أدخل البريد الإلكتروني أو رقم الهاتف المسجل، وكلمة المرور — أو سجل الدخول عبر (حساب Google)',
          'Enter your registered email or phone and password — or sign in with Google'));
      Sfx.error();
      return;
    }
    if (isEmailInput && !email.contains('.')) {
      setState(() => _authError = context.tr('يرجى إدخال بريد إلكتروني صحيح', 'Please enter a valid email address'));
      Sfx.error();
      return;
    }
    if (password.length < 4) {
      setState(() => _authError = context.tr('يرجى إدخال كلمة المرور (4 أحرف على الأقل)', 'Please enter password (at least 4 characters)'));
      Sfx.error();
      return;
    }

    Sfx.click();
    setState(() {
      _busy = true;
      _authError = null;
    });

    try {
      final repo = ref.read(repoProvider);
      final st0 = await repo.settings();
      final backendUrl = effectiveBackendUrl(st0['cloudBackendUrl']);

      // 1) فحص جميع المنشآت المحفوظة محلياً لنفس البريد الإلكتروني أو رقم الهاتف مع التحقق من كلمة المرور.
      WorkspaceInfo? localCandidate;
      var anyLocalPasswordMismatch = false;
      try {
        final localMatches =
            await AccountWorkspace.findLocalWorkspacesOnDevice(
          filterEmail: rawInput,
        );
        for (final cand in localMatches) {
          localCandidate ??= cand;
          final localPwValid =
              await AccountWorkspace.verifyLocalWorkspacePassword(
            cand.workspaceId,
            password,
          );
          if (localPwValid == true) {
            await _openSavedDeviceWorkspace(
              cand,
              fromInternalFlow: true,
              verifiedPassword: password,
            );
            return;
          }
          if (localPwValid == false) {
            anyLocalPasswordMismatch = true;
          }
        }
        if (anyLocalPasswordMismatch && backendUrl.isEmpty) {
          if (!mounted) return;
          setState(
            () => _authError = AppLocalizations.of(context).errInvalidCredentials,
          );
          Sfx.error();
          return;
        }
      } catch (e) {
        debugPrint('findLocalWorkspacesOnDevice warning: $e');
      }

      // 2) المصادقة الرسمية عبر Firebase Auth أولاً (يدعم البريد الإلكتروني أو كافة صيغ الهاتف المرتبط).
      final authCandidates = <String>{};
      if (isEmailInput) {
        authCandidates.add(email);
      } else {
        if (backendUrl.isNotEmpty) {
          try {
            final found =
                await AccountWorkspace.lookupWorkspaceByPhoneForRecovery(
              backendUrl: backendUrl,
              phone: rawInput,
              countryDialCode: '+967',
            );
            if (found != null && found.ownerEmail.contains('@')) {
              authCandidates.add(found.ownerEmail.toLowerCase());
            }
          } catch (e) {
            debugPrint('lookupWorkspaceByPhoneForRecovery warning: $e');
          }
        }
        if (localCandidate != null && localCandidate.ownerEmail.contains('@')) {
          authCandidates.add(localCandidate.ownerEmail.toLowerCase());
        }
        authCandidates.addAll(
          AccountWorkspace.phoneLoginEmailCandidates(
            rawInput,
            countryDialCode: '+967',
          ),
        );
      }

      final primaryAuthEmail = authCandidates.isNotEmpty
          ? authCandidates.first
          : AccountWorkspace.authEmailForIdentifier(rawInput);

      String? authFailureCode;
      for (final candEmail in authCandidates) {
        try {
          final account = await FirebaseAuthRest.signInWithEmailPassword(
            email: candEmail,
            password: password,
          );
          if (localCandidate != null) {
            await AccountWorkspace.updateLocalWorkspacePasswordCache(
              workspaceId: localCandidate.workspaceId,
              newHash: Security.hash(password),
            );
          }
          await _resolveWorkspaceOrRedirectToRegister(
            account: account,
            isLoginFlow: true,
            verifiedPassword: password,
          );
          return;
        } on StateError catch (se) {
          final msg = se.message.toUpperCase();
          final isNotFound =
              msg.contains('USER_NOT_FOUND') || msg.contains('EMAIL_NOT_FOUND');
          final isCredentialsErr =
              msg.contains('INVALID_CREDENTIALS_OR_NOT_FOUND') ||
                  msg.contains('INVALID_PASSWORD') ||
                  msg.contains('WRONG_PASSWORD') ||
                  msg.contains('INVALID_LOGIN_CREDENTIALS');
          final isTooMany = msg.contains('TOO_MANY_ATTEMPTS') ||
              msg.contains('TOO-MANY-REQUESTS');
          if (!isNotFound && !isCredentialsErr && !isTooMany) {
            if (!mounted) return;
            setState(() => _authError = classifyOnboardingAuthError(se, isEn: context.l10n.isEn));
            Sfx.error();
            return;
          }
          if (isTooMany) {
            authFailureCode = 'TOO_MANY_ATTEMPTS_TRY_LATER';
            break;
          } else if (isCredentialsErr) {
            authFailureCode = 'INVALID_PASSWORD';
          } else {
            authFailureCode ??= 'USER_NOT_FOUND';
          }
        } catch (e) {
          if (!mounted) return;
          setState(() => _authError = classifyOnboardingAuthError(e, isEn: context.l10n.isEn));
          Sfx.error();
          return;
        }
      }

      // 3) (R-05) مسار رديف للمالك بعد تعيين كلمة مرور عبر كود الاسترجاع أو تغييرها من الإعدادات أو تقييد المحاولات
      if (backendUrl.isNotEmpty) {
        try {
          final verified =
              await AccountWorkspace.verifyWorkspacePasswordInCloud(
            backendUrl: backendUrl,
            emailOrPhone: rawInput,
            password: password,
            countryDialCode: '+967',
          );
          if (verified != null) {
            await _openVerifiedCloudWorkspace(
              verified,
              verifiedPassword: password,
            );
            return;
          }
        } catch (e) {
          final classified = classifyOnboardingAuthError(e);
          if (classified == AppLocalizations.errNoInternetAr) {
            if (!mounted) return;
            setState(
              () => _authError = AppLocalizations.of(context).errNoInternet,
            );
            Sfx.error();
            return;
          }
        }
      }

      // 4) تحديد سبب الفشل النهائي بدقة: حظر مؤقت / عدم وجود حساب أو منشأة / خطأ بيانات الاعتماد
      if (authFailureCode == 'TOO_MANY_ATTEMPTS_TRY_LATER') {
        if (mounted) {
          setState(() {
            _authError =
                classifyOnboardingAuthError('TOO_MANY_ATTEMPTS_TRY_LATER', isEn: context.l10n.isEn);
          });
        }
        Sfx.error();
        return;
      }

      bool accountHasNoWorkspace = authFailureCode == 'USER_NOT_FOUND';
      if (backendUrl.isNotEmpty) {
        try {
          final checkCloud = await AccountWorkspace.resolveWorkspaceInCloud(
            backendUrl: backendUrl,
            email: isEmailInput ? email : primaryAuthEmail,
            phone: isEmailInput ? '' : rawInput,
            uid: '',
          );
          if (checkCloud.isNetworkOrTimeoutError) {
            if (!mounted) return;
            setState(
              () => _authError = AppLocalizations.of(context).errNoInternet,
            );
            Sfx.error();
            return;
          }
          if (checkCloud.found) {
            accountHasNoWorkspace = false;
          }
        } catch (e) {
          debugPrint('resolveWorkspaceInCloud post-check warning: $e');
        }
      }

      if (mounted) {
        final l10n = AppLocalizations.of(context);
        setState(() {
          _authError = accountHasNoWorkspace
              ? l10n.errAccountOrWorkspaceNotFound
              : l10n.errInvalidCredentials;
        });
      }
      Sfx.error();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// المسار الموحّد لتسجيل الدخول أو إنشاء حساب عبر Google.
  Future<void> _handleGoogleAuthFlow({required bool isLoginFlow}) async {
    if (_busy) return;
    Sfx.click();
    setState(() {
      _busy = true;
      _authError = null;
    });

    final repo = ref.read(repoProvider);
    final db = await repo.database;
    if (!mounted) {
      setState(() => _busy = false);
      return;
    }
    final auth = GoogleAuthService(db);

    final timeoutMsg = context.tr('انتهت مهلة استجابة Google — تأكد من الاتصال وأعد المحاولة.', 'Google response timed out — check your connection and retry.');
    try {
      final r = await auth.signIn(forceAccountPicker: true).timeout(
            const Duration(seconds: 45),
            onTimeout: () => GoogleAuthResult.fail(timeoutMsg),
          );

      if (!mounted) return;

      final gu = r.user;
      if (gu == null) {
        Sfx.error();
        if (r.error != 'تم إلغاء تسجيل الدخول') {
          setState(() =>
              _authError = context.l10n.text(r.error ?? context.tr('تعذّر تسجيل الدخول بحساب Google', 'Failed to sign in with Google')));
        }
        return;
      }

      FirebaseAccount? account;
      try {
        account = await FirebaseAuthRest.signInWithGoogleIdToken(
          gu.idToken ?? '',
          accessToken: gu.accessToken,
          email: gu.email,
          googleId: gu.id,
          displayName: gu.displayName ?? '',
        ).timeout(const Duration(seconds: 15));
      } catch (_) {}
      account ??= FirebaseAccount(
        uid: gu.id.isNotEmpty
            ? gu.id
            : 'email:${AccountWorkspace.emailToKey(gu.email)}',
        email: gu.email.trim().toLowerCase(),
        displayName: gu.displayName ?? '',
      );

      await _resolveWorkspaceOrRedirectToRegister(
        account: account,
        isLoginFlow: isLoginFlow,
        redirectToRegisterIfNotFound: true,
      );
    } catch (e) {
      if (mounted) {
        setState(() => _authError = AppErrorMapper.toUserFriendlyMessage(e));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// نافذة الانضمام لمنشأة قائمة كعضو / موظف عبر رمز دعوة (6 أرقام) أو باركود QR.
  Future<void> _openJoinMemberDialog() async {
    if (_busy) return;
    Sfx.click();
    await showDialog<void>(
      context: context,
      builder: (ctx) => _JoinMemberDialog(
        onJoined: () {
          _invalidateAllSessionProviders();
        },
      ),
    );
  }

  /// نافذة الاستخدام المحلي المستقل (بدون بريد إلكتروني).
  Future<void> _openLocalStandaloneDialog() async {
    if (_busy) return;
    Sfx.click();
    setState(() => _choice = 'personal');
    await showDialog<void>(
      context: context,
      builder: (ctx) => _LocalStandaloneDialog(
        initialName: _name,
        initialActivity: _activity,
        initialCurrency: _currency,
        onConfirm: (name, activity, currency, {bool withDemoData = false}) async {
          _name = name;
          _activity = activity;
          _currency = currency;
          Navigator.of(ctx).pop();
          await _startLocal(withDemoData: withDemoData);
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final primary = AppColors.primaryOf(context);
    final surface = Theme.of(context).colorScheme.surface;
    final divider = Theme.of(context).dividerColor;

    return Scaffold(
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 520),
            child: ListView(
              padding: const EdgeInsets.fromLTRB(18, 22, 18, 22),
              children: [
                Text(
                  l10n.loginScreenTitle,
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                        fontWeight: FontWeight.w800,
                      ),
                ),
                const SizedBox(height: 4),
                Text(
                  l10n.loginScreenSubtitle,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 13,
                    color: AppColors.text2Of(context),
                    height: 1.45,
                  ),
                ),
                const SizedBox(height: 16),

                // ---------- 1. صف «الدخول بدون حساب» + زر أيقونة باركود مصغر بدون نص (QR) ----------
                Row(
                  children: [
                    Expanded(
                      child: SizedBox(
                        height: 46,
                        child: OutlinedButton.icon(
                          key: const ValueKey('onboarding_local_standalone_btn'),
                          onPressed: _busy ? null : _openLocalStandaloneDialog,
                          style: OutlinedButton.styleFrom(
                            backgroundColor:
                                const Color(0xFFD97706).withValues(alpha: 0.08),
                            side: BorderSide(
                              color: const Color(0xFFD97706)
                                  .withValues(alpha: 0.35),
                            ),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(12),
                            ),
                          ),
                          icon: const Icon(
                            Icons.flash_on_rounded,
                            color: Color(0xFFD97706),
                            size: 20,
                          ),
                          label: Text(
                            l10n.loginWithoutAccount,
                            style: const TextStyle(
                              fontWeight: FontWeight.w800,
                              fontSize: 13.5,
                            ),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    SizedBox(
                      width: 46,
                      height: 46,
                      child: IconButton.outlined(
                        key: const ValueKey('onboarding_qr_join_btn'),
                        tooltip: 'QR',
                        onPressed: _busy ? null : _openJoinMemberDialog,
                        style: IconButton.styleFrom(
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                          side: BorderSide(color: divider),
                        ),
                        icon: const Icon(
                          Icons.qr_code_scanner_rounded,
                          size: 22,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 14),

                // ---------- 2. بطاقة تسجيل الدخول السحابي (Google هو المسار الأساسي) ----------
                Container(
                  padding: const EdgeInsets.all(18),
                  decoration: BoxDecoration(
                    color: surface,
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(color: divider),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (_authError != null) ...[
                        Container(
                          key: const ValueKey('onboarding_auth_error_box'),
                          padding: const EdgeInsets.all(10),
                          decoration: BoxDecoration(
                            color: Colors.red.withValues(alpha: 0.08),
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(
                                color: Colors.redAccent.withValues(alpha: 0.5)),
                          ),
                          child: Text(
                            _authError!,
                            style: const TextStyle(
                              color: Colors.redAccent,
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        const SizedBox(height: 14),
                      ],
                      // المسار الأساسي: المتابعة بحساب Google
                      SizedBox(
                        height: 48,
                        child: FilledButton.icon(
                          key: const ValueKey('onboarding_google_signin_btn'),
                          onPressed: _busy
                              ? null
                              : () => _handleGoogleAuthFlow(isLoginFlow: true),
                          style: FilledButton.styleFrom(
                            backgroundColor: const Color(0xFF1E3A5F),
                            foregroundColor: Colors.white,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(12),
                            ),
                          ),
                          icon: Container(
                            width: 24,
                            height: 24,
                            decoration: const BoxDecoration(
                              shape: BoxShape.circle,
                              color: Colors.white,
                            ),
                            alignment: Alignment.center,
                            child: const Text(
                              'G',
                              style: TextStyle(
                                fontFamily: 'Roboto',
                                color: Color(0xFF4285F4),
                                fontWeight: FontWeight.w900,
                                fontSize: 15,
                              ),
                            ),
                          ),
                          label: Text(
                            l10n.isEn
                                ? 'Sign in / Create workspace with ${l10n.googleAccountBtn}'
                                : 'تسجيل الدخول / إنشاء منشأة عبر ${l10n.googleAccountBtn}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(height: 14),
                      LayoutBuilder(
                        builder: (ctx, constraints) => Row(
                          children: [
                            Expanded(child: Divider(color: divider)),
                            ConstrainedBox(
                              constraints: BoxConstraints(
                                maxWidth: (constraints.maxWidth - 36)
                                    .clamp(80.0, 280.0),
                              ),
                              child: Padding(
                                padding:
                                    const EdgeInsets.symmetric(horizontal: 10),
                                child: Text(
                                  l10n.tr('أو بالبريد الإلكتروني وكلمة المرور', 'Or with email and password'),
                                  textAlign: TextAlign.center,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    color: AppColors.text2Of(ctx),
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                            ),
                            Expanded(child: Divider(color: divider)),
                          ],
                        ),
                      ),
                      const SizedBox(height: 14),
                      TextField(
                        key: const ValueKey('onboarding_email_field'),
                        controller: _emailCtrl,
                        enabled: !_busy,
                        keyboardType: TextInputType.emailAddress,
                        textDirection: TextDirection.ltr,
                        textInputAction: TextInputAction.next,
                        decoration: InputDecoration(
                          labelText: l10n.emailLabel,
                          hintText: 'name@example.com',
                          border: const OutlineInputBorder(),
                        ),
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        key: const ValueKey('onboarding_password_field'),
                        controller: _passwordCtrl,
                        enabled: !_busy,
                        obscureText: _obscurePassword,
                        textDirection: TextDirection.ltr,
                        textInputAction: TextInputAction.done,
                        onSubmitted: (_) => _handleEmailLogin(),
                        decoration: InputDecoration(
                          labelText: l10n.passwordLabel,
                          border: const OutlineInputBorder(),
                          suffixIcon: IconButton(
                            onPressed: () => setState(
                                () => _obscurePassword = !_obscurePassword),
                            icon: Icon(
                              _obscurePassword
                                  ? Icons.visibility_outlined
                                  : Icons.visibility_off_outlined,
                              size: 20,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(height: 6),
                      Align(
                        alignment: AlignmentDirectional.centerStart,
                        child: TextButton.icon(
                          onPressed: _busy ? null : _openForgotPasswordScreen,
                          style: TextButton.styleFrom(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 6, vertical: 4),
                            visualDensity: VisualDensity.compact,
                          ),
                          icon: const Icon(
                            Icons.lock_reset_rounded,
                            size: 18,
                          ),
                          label: Text(
                            l10n.forgotPassword,
                            style: const TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(height: 10),
                      SizedBox(
                        height: 46,
                        child: OutlinedButton(
                          key: const ValueKey('onboarding_login_submit_btn'),
                          onPressed: _busy ? null : () => _handleEmailLogin(),
                          style: OutlinedButton.styleFrom(
                            side: BorderSide(color: primary, width: 1.4),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(12),
                            ),
                          ),
                          child: _busy
                              ? const SizedBox(
                                  width: 22,
                                  height: 22,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2.4,
                                  ),
                                )
                              : Text(
                                  l10n.signInBtn,
                                  style: const TextStyle(
                                    fontSize: 14.5,
                                    fontWeight: FontWeight.w800,
                                  ),
                                ),
                        ),
                      ),
                      const SizedBox(height: 10),
                      Center(
                        child: TextButton(
                          key: const ValueKey('onboarding_register_new_btn'),
                          onPressed: _busy ? null : _openCreateWorkspace,
                          style: TextButton.styleFrom(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 10, vertical: 6),
                          ),
                          child: Text(
                            l10n.registerNewBtn,
                            style: const TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(height: 8),
                      Container(
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: primary.withValues(alpha: 0.05),
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(
                            color: primary.withValues(alpha: 0.18),
                          ),
                        ),
                        child: Text(
                          l10n.tr(
                            '• الاستخدام المحلي: تسجيل الحسابات والنسخ الاحتياطي دون اشتراك.\n• التسجيل بـ Google / البريد: تجربة تلقائية 30 يوماً (جهاز واحد) بمزايا متقدمة — وتعدد الأجهزة متاح بالباقة المدفوعة.',
                            '• Local mode: Track accounts and backups with no subscription.\n• Google / Email sign-up: 30-day automatic trial (1 device) — multi-device requires a paid plan.',
                          ),
                          style: TextStyle(
                            fontSize: 11,
                            height: 1.5,
                            color: AppColors.text2Of(context),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 10),
                Center(
                  child: InkWell(
                    borderRadius: BorderRadius.circular(8),
                    onTap: _busy ? null : _checkOnboardingAppUpdate,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 10, vertical: 4),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            'v$kAppVersion',
                            style: TextStyle(
                              fontSize: 11,
                              color: AppColors.text2Of(context)
                                  .withValues(alpha: 0.65),
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            context.tr('تطوير: منير الوصابي 774190040', 'Developed by: Moneer Al-Wasabi 774190040'),
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                              color: AppColors.text3Of(context),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// نافذة الانضمام لمنشأة قائمة كعضو عبر رمز 6 أرقام أو مسح QR.
class _JoinMemberDialog extends ConsumerStatefulWidget {
  final VoidCallback onJoined;
  const _JoinMemberDialog({required this.onJoined});

  @override
  ConsumerState<_JoinMemberDialog> createState() => _JoinMemberDialogState();
}

class _JoinMemberDialogState extends ConsumerState<_JoinMemberDialog> {
  final _deviceNameCtrl = TextEditingController();
  final _pinCtrl = TextEditingController();
  bool _busy = false;

  @override
  void dispose() {
    _deviceNameCtrl.dispose();
    _pinCtrl.dispose();
    super.dispose();
  }

  Future<void> _submitJoin({PairingData? qrData}) async {
    if (_busy) return;
    final repo = ref.read(repoProvider);
    final devName = _deviceNameCtrl.text.trim();
    if (!isCustomDeviceName(devName) || devName.length < 2) {
      if (mounted) {
        showSnack(context, 'يرجى إدخال اسم العضو الصريح أولاً للانضمام إلى المنشأة',
            error: true);
      }
      return;
    }

    String tokenOrPin = CloudJoin.normalizeInviteCode(_pinCtrl.text);
    String targetWs = '';
    final st = await repo.settings();
    String backendUrl = effectiveBackendUrl(st['cloudBackendUrl']);

    if (qrData != null) {
      tokenOrPin = CloudJoin.normalizeInviteCode(qrData.tok);
      targetWs = qrData.ws.trim();
      if (qrData.cloudUrl.trim().isNotEmpty) {
        backendUrl = qrData.cloudUrl.trim();
      }
    }

    if (!mounted) return;
    if (tokenOrPin.isEmpty) {
      showSnack(context, 'أدخل رمز الدعوة (6 أرقام) أو امسح باركود QR أولاً',
          error: true);
      return;
    }

    // 1) التحقق المسبق من صحة رمز الدعوة وحسم مساحة عمل المدير قبل أي مسح محلي
    setState(() => _busy = true);
    Sfx.click();
    try {
      final resolved = await CloudJoin.verifyAndResolveInvite(
        backendUrl: backendUrl,
        tokenOrPin: tokenOrPin,
        workspaceId: targetWs.isEmpty ? 'default' : targetWs,
      );
      targetWs = resolved.workspaceId;
      tokenOrPin = resolved.token;
    } on CloudJoinException catch (e) {
      Sfx.error();
      if (mounted) {
        setState(() => _busy = false);
        showSnack(context, e.message, error: true);
      }
      return;
    } catch (e) {
      Sfx.error();
      if (mounted) {
        setState(() => _busy = false);
        showSnack(context, context.l10n.isEn ? 'Failed to verify invite code: $e' : 'تعذّر التحقق من رمز الدعوة: $e', error: true);
      }
      return;
    }

    final pendingCount = await repo.pendingSyncOperationsCount();
    if (!mounted) return;
    setState(() => _busy = false);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        icon: const Icon(Icons.warning_amber_rounded,
            color: Colors.orange, size: 40),
        title: Text(ctx.tr('تحذير: الانضمام لمنشأة قائمة', 'Warning: Joining Existing Workspace')),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              ctx.tr(
                'الانضمام إلى هذه المنشأة سيؤدي إلى استبدال كافة البيانات والعمليات المحلية المسجلة على هذا الهاتف بنسخة المنشأة السحابية. هل ترغب بالاستمرار؟',
                'Joining this workspace will replace all local data and transactions on this device with the cloud workspace snapshot. Continue?',
              ),
              style: const TextStyle(height: 1.7),
            ),
            if (pendingCount > 0) ...[
              const SizedBox(height: 12),
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: Colors.red.withValues(alpha: 0.1),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: Colors.red.withValues(alpha: 0.35)),
                ),
                child: Row(
                  children: [
                    const Icon(Icons.error_outline,
                        color: Colors.red, size: 20),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        ctx.l10n.isEn
                            ? 'Important notice: You have ($pendingCount) unsynced local operations in the queue that will be permanently lost if you continue.'
                            : 'تنبيه هام: لديك ($pendingCount) عملية محلية غير متزامنة في طابور المزامنة ستُفقد نهائياً عند المتابعة.',
                        style: const TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w700,
                          color: Colors.red,
                          height: 1.5,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(ctx.tr('إلغاء', 'Cancel')),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.orange),
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(ctx.tr('أوافق — استبدال البيانات والانضمام', 'Agree — Replace Data & Join')),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() => _busy = true);
    Sfx.click();
    try {
      await CloudJoin.purgeAndIsolateJoiningMember(
        repo,
        backendUrl: backendUrl,
        targetWorkspaceId: targetWs,
      );

      await CloudJoin.requestJoin(
        repo,
        backendUrl: backendUrl,
        tokenOrPin: tokenOrPin,
        deviceName: devName,
        workspaceId: targetWs,
      );
      final savedWs = (await repo.settings())['pendingJoin.ws'] ?? targetWs;
      if (!mounted) return;
      final nav = Navigator.of(context, rootNavigator: true);
      Navigator.of(context).pop();
      await nav.push(
        MaterialPageRoute<void>(
          builder: (_) => JoinApprovalScreen(
            prefillUrl: backendUrl,
            prefillWs: savedWs,
            prefillToken: tokenOrPin,
            startWaiting: true,
          ),
        ),
      );
      widget.onJoined();
    } on CloudJoinException catch (e) {
      Sfx.error();
      if (mounted) showSnack(context, e.message, error: true);
    } catch (e) {
      Sfx.error();
      if (mounted) {
        showSnack(context, context.l10n.isEn ? 'Failed to send join request: $e' : 'تعذّر إرسال طلب الانضمام: $e', error: true);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _scanQr() async {
    final data = await scanQrPair(context);
    if (data == null || !mounted) return;
    if (!data.isCloud || data.tok.trim().isEmpty) {
      showSnack(context, 'رمز QR غير صالح — تأكد أنه رمز دعوة سحابية.',
          error: true);
      return;
    }
    await _submitJoin(qrData: data);
  }

  @override
  Widget build(BuildContext context) {
    const color = Color(0xFF7C3AED);
    return Dialog(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480),
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(22),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Container(
                    width: 48,
                    height: 48,
                    decoration: BoxDecoration(
                      color: color.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(14),
                    ),
                    child: const Icon(Icons.group_add_rounded,
                        color: color, size: 26),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      context.tr('الانضمام لمنشأة قائمة', 'Join Existing Workspace'),
                      style:
                          const TextStyle(fontSize: 17, fontWeight: FontWeight.w800),
                    ),
                  ),
                  IconButton(
                    onPressed: _busy ? null : () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.close_rounded),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Text(
                context.tr(
                  'أدخل اسمك الوظيفي أو اسم هذا الجهاز، ثم أدخل رمز الدعوة المكون من 6 أرقام الصادر من جهاز مدير المنشأة أو امسح باركود QR:',
                  'Enter your name or device name, then enter the 6-digit invite code from the workspace manager or scan QR:',
                ),
                style: TextStyle(
                  fontSize: 13,
                  height: 1.55,
                  color: AppColors.text2Of(context),
                ),
              ),
              const SizedBox(height: 16),
              TextField(
                controller: _deviceNameCtrl,
                enabled: !_busy,
                decoration: InputDecoration(
                  labelText: context.tr('اسم العضو *', 'Member Name *'),
                  hintText: context.tr('مثال: محمد حمود', 'e.g. John Doe'),
                  prefixIcon: const Icon(Icons.badge_outlined),
                  border: const OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 14),
              TextField(
                controller: _pinCtrl,
                enabled: !_busy,
                keyboardType: TextInputType.number,
                textAlign: TextAlign.center,
                maxLength: 14,
                inputFormatters: [
                  FilteringTextInputFormatter.allow(
                    RegExp(r'[0-9\u0660-\u0669\u06F0-\u06F9A-Za-z\-\s]'),
                  ),
                ],
                decoration: InputDecoration(
                  labelText: context.tr('رمز الدعوة (6 أرقام)', 'Invite Code (6 digits)'),
                  hintText: '123456',
                  counterText: '',
                  prefixIcon: const Icon(Icons.pin_outlined),
                  border: const OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 16),
              SizedBox(
                height: 48,
                child: FilledButton.icon(
                  style: FilledButton.styleFrom(backgroundColor: color),
                  onPressed: _busy ? null : () => _submitJoin(),
                  icon: _busy
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(
                              strokeWidth: 2, color: Colors.white),
                        )
                      : const Icon(Icons.login_rounded),
                  label: Text(
                    context.tr('إرسال طلب الانضمام للمنشأة', 'Send Join Request'),
                    style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 14),
                  ),
                ),
              ),
              const SizedBox(height: 10),
              SizedBox(
                height: 46,
                child: OutlinedButton.icon(
                  onPressed: _busy ? null : _scanQr,
                  icon: const Icon(Icons.qr_code_scanner_rounded),
                  label: Text(context.tr('مسح باركود الدعوة (QR)', 'Scan Invite QR Code')),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// نافذة الاستخدام المحلي المستقل (بدون بريد إلكتروني).
class _LocalStandaloneDialog extends StatefulWidget {
  final String initialName;
  final String initialActivity;
  final String initialCurrency;
  final Future<void> Function(
    String name,
    String activity,
    String currency, {
    bool withDemoData,
  }) onConfirm;

  const _LocalStandaloneDialog({
    required this.initialName,
    this.initialActivity = '',
    required this.initialCurrency,
    required this.onConfirm,
  });

  @override
  State<_LocalStandaloneDialog> createState() => _LocalStandaloneDialogState();
}

class _LocalStandaloneDialogState extends State<_LocalStandaloneDialog> {
  static const List<(String, String)> _activityOptions = <(String, String)>[
    ('مأكولات', 'restaurant'),
    ('بقالة / سوبرماركت', 'supermarket'),
    ('صيدلية', 'pharmacy'),
    ('ملابس وأحذية', 'clothing'),
    ('إلكترونيات', 'electronics'),
    ('تجارة عامة', 'general'),
  ];

  late final TextEditingController _nameCtrl =
      TextEditingController(text: widget.initialName);
  late String _activity = widget.initialActivity.trim().isNotEmpty
      ? widget.initialActivity.trim()
      : _activityOptions.first.$1;
  late String _currency = widget.initialCurrency;
  bool _busy = false;

  @override
  void dispose() {
    _nameCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    const color = Color(0xFFD97706);
    return Dialog(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480),
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(22),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Container(
                    width: 48,
                    height: 48,
                    decoration: BoxDecoration(
                      color: color.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(14),
                    ),
                    child: const Icon(Icons.storefront_rounded,
                        color: color, size: 26),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      context.tr('إعداد الاستخدام المحلي المستقل', 'Local Standalone Setup'),
                      style:
                          const TextStyle(fontSize: 17, fontWeight: FontWeight.w800),
                    ),
                  ),
                  IconButton(
                    onPressed: _busy ? null : () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.close_rounded),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Text(
                context.tr(
                  'سيتم حفظ بياناتك محلياً على هذا الجهاز فقط. يمكنك لاحقاً ربط حساب Google وتفعيل المزامنة السحابية في أي وقت من الملف الشخصي.',
                  'Your data will be saved locally on this device only. You can link Google and enable cloud sync anytime from Profile.',
                ),
                style: TextStyle(
                  fontSize: 13,
                  height: 1.55,
                  color: AppColors.text2Of(context),
                ),
              ),
              const SizedBox(height: 16),
              TextField(
                controller: _nameCtrl,
                enabled: !_busy,
                decoration: InputDecoration(
                  labelText: context.tr('اسم المتجر / النشاط', 'Store / Business Name'),
                  hintText: context.tr('مثال: متجر الأمانة', 'e.g. Al-Amana Store'),
                  prefixIcon: const Icon(Icons.store_outlined),
                  border: const OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 14),
              Text(
                context.tr('نوع النشاط', 'Business Activity'),
                style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final (label, _) in _activityOptions)
                    ChoiceChip(
                      label: Text(context.tr(label)),
                      selected: _activity == label,
                      onSelected: _busy ? null : (_) => setState(() => _activity = label),
                    ),
                ],
              ),
              const SizedBox(height: 14),
              Text(
                context.tr('العملة الأساسية', 'Base Currency'),
                style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final c in kDefaultCurrencies)
                    ChoiceChip(
                      label: Text('${c.symbol} ${c.code}'),
                      selected: _currency == c.code,
                      onSelected: _busy ? null : (_) => setState(() => _currency = c.code),
                    ),
                ],
              ),
              const SizedBox(height: 20),
              SizedBox(
                height: 46,
                child: FilledButton.icon(
                  onPressed: _busy
                      ? null
                      : () {
                          setState(() => _busy = true);
                          final name = _nameCtrl.text.trim().isEmpty
                              ? 'متجري'
                              : _nameCtrl.text.trim();
                          widget.onConfirm(
                            name,
                            _activity,
                            _currency,
                            withDemoData: false,
                          );
                        },
                  icon: const Icon(Icons.arrow_forward_rounded),
                  label: Text(
                    context.tr('ابدأ نظيفاً مباشرة', 'Start Clean Now'),
                    style: const TextStyle(fontSize: 14.5, fontWeight: FontWeight.w800),
                  ),
                ),
              ),
              const SizedBox(height: 8),
              SizedBox(
                height: 44,
                child: OutlinedButton.icon(
                  onPressed: _busy
                      ? null
                      : () {
                          setState(() => _busy = true);
                          final name = _nameCtrl.text.trim().isEmpty
                              ? 'متجري'
                              : _nameCtrl.text.trim();
                          widget.onConfirm(
                            name,
                            _activity,
                            _currency,
                            withDemoData: true,
                          );
                        },
                  icon: const Icon(Icons.science_outlined, size: 18),
                  label: Text(
                    context.tr('استكشف ببيانات تجريبية', 'Explore with Demo Data'),
                    style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// صفحة استعادة كلمة السر الموثقة (عبر طلب مشفر لمساعد الإدارة الذكي أو رابط البريد الرسمي).
/// يُمنع منعاً باتاً تعيين كلمة مرور جديدة من طرف العميل مباشرة دون تحقق ملكية حقيقي.
class ForgotPasswordRecoveryScreen extends ConsumerStatefulWidget {
  final String initialEmail;
  final String initialPhone;

  const ForgotPasswordRecoveryScreen({
    super.key,
    this.initialEmail = '',
    this.initialPhone = '',
  });

  @override
  ConsumerState<ForgotPasswordRecoveryScreen> createState() =>
      _ForgotPasswordRecoveryScreenState();
}

class _ForgotPasswordRecoveryScreenState
    extends ConsumerState<ForgotPasswordRecoveryScreen> {
  static const _dialCodes = <(String, String)>[
    ('+967', 'اليمن (+967)'),
    ('+966', 'السعودية (+966)'),
    ('+971', 'الإمارات (+971)'),
    ('+968', 'عُمان (+968)'),
    ('+965', 'الكويت (+965)'),
    ('+974', 'قطر (+974)'),
    ('+973', 'البحرين (+973)'),
    ('+20', 'مصر (+20)'),
    ('+962', 'الأردن (+962)'),
    ('+964', 'العراق (+964)'),
  ];

  // 'admin_whatsapp' | 'email_link'
  String _mode = 'admin_whatsapp';
  String _countryDialCode = '+967';
  late final TextEditingController _phoneCtrl;
  late final TextEditingController _emailCtrl;
  String _deviceId = '';
  String _hwFingerprint = '';
  String? _generatedAiPacket;
  bool _busy = false;
  String? _errorMsg;
  String? _successMsg;

  @override
  void initState() {
    super.initState();
    _phoneCtrl = TextEditingController(text: widget.initialPhone);
    _emailCtrl = TextEditingController(text: widget.initialEmail);
    _loadDeviceIdentity();
  }

  Future<void> _loadDeviceIdentity() async {
    try {
      final repo = ref.read(repoProvider);
      final devId = await ensureDeviceId(repo);
      final rawFp =
          await SubscriptionGuard.hardwareFingerprintRaw() ?? 'fallback:$devId';
      final hwFp = SubscriptionGuard.fingerprintHash(rawFp);
      if (!mounted) return;
      setState(() {
        _deviceId = devId;
        _hwFingerprint = hwFp;
      });
    } catch (_) {}
  }

  @override
  void dispose() {
    _phoneCtrl.dispose();
    _emailCtrl.dispose();
    super.dispose();
  }

  /// يرجع `true` إذا فُتح واتساب فعلًا (لتظهر النتيجة للمستخدم بصدق).
  Future<bool> _launchWhatsAppMessage({
    required String targetPhone,
    required String message,
  }) async {
    final cleanDigits = targetPhone.replaceAll(RegExp(r'[^\d]'), '');
    final encoded = Uri.encodeComponent(message);
    final nativeUri =
        Uri.parse('whatsapp://send?phone=$cleanDigits&text=$encoded');
    final webUri = Uri.parse('https://wa.me/$cleanDigits?text=$encoded');
    try {
      if (await canLaunchUrl(nativeUri)) {
        await launchUrl(nativeUri, mode: LaunchMode.externalApplication);
        return true;
      }
    } catch (_) {}
    try {
      await launchUrl(webUri, mode: LaunchMode.externalApplication);
      return true;
    } catch (_) {
      return false;
    }
  }

  /// إرسال طلب استعادة مشفر برمجياً (`nexora-ai-rpc`) إلى الإدارة ومساعد خدمة العملاء الذكي عبر واتساب.
  Future<void> _requestRecoveryFromAdminSmartSupport() async {
    if (_busy) return;
    final rawPhone = _phoneCtrl.text.trim();
    final digits = rawPhone.replaceAll(RegExp(r'[^\d]'), '');
    final rawEmail = _emailCtrl.text.trim().toLowerCase();

    if (digits.length < 7 && (rawEmail.isEmpty || !rawEmail.contains('@'))) {
      setState(() {
        _errorMsg = context.tr(
            'يرجى إدخال رقم الهاتف المسجل للمنشأة (أو البريد الإلكتروني) لإصدار كود التحقق للإدارة',
            'Enter the registered business phone (or email) to generate an admin verification code');
        _successMsg = null;
      });
      Sfx.error();
      return;
    }

    setState(() {
      _busy = true;
      _errorMsg = null;
      _successMsg = null;
    });

    try {
      final repo = ref.read(repoProvider);
      final st = await repo.settings();
      final url = effectiveBackendUrl(st['cloudBackendUrl']);

      final devId = _deviceId.isNotEmpty ? _deviceId : await ensureDeviceId(repo);
      final rawFp =
          await SubscriptionGuard.hardwareFingerprintRaw() ?? 'fallback:$devId';
      final hwFp = _hwFingerprint.isNotEmpty
          ? _hwFingerprint
          : SubscriptionGuard.fingerprintHash(rawFp);

      final dialDigits = _countryDialCode.replaceAll(RegExp(r'[^\d]'), '');
      final localDigits =
          digits.startsWith('0') ? digits.substring(1) : digits;
      final fullPhone = digits.isNotEmpty
          ? (digits.startsWith(dialDigits)
              ? '+$digits'
              : '$_countryDialCode$localDigits')
          : '';

      String resolvedWsId = '';
      String resolvedStoreName = '';
      String resolvedEmail = rawEmail;

      if (digits.length >= 7) {
        final found = await AccountWorkspace.lookupWorkspaceByPhoneForRecovery(
          backendUrl: url,
          phone: rawPhone,
          countryDialCode: '+967',
        );
        if (found != null) {
          resolvedWsId = found.workspaceId;
          resolvedStoreName = found.storeName;
          if (resolvedEmail.isEmpty && found.ownerEmail.isNotEmpty) {
            resolvedEmail = found.ownerEmail;
          }
        }
      }

      if (resolvedWsId.isEmpty && rawEmail.contains('@') && url.isNotEmpty) {
        final cloudRes = await AccountWorkspace.resolveWorkspaceInCloud(
          backendUrl: url,
          email: rawEmail,
          deviceId: devId,
          deviceFingerprint: hwFp,
        );
        if (cloudRes.found) {
          resolvedWsId = cloudRes.workspaceId;
          resolvedStoreName =
              '${cloudRes.meta?['storeName'] ?? cloudRes.meta?['store_name'] ?? ''}'
                  .trim();
        }
      }

      // بناء الكود البرمجي المشفر والموقع (nexora-ai-rpc) الذي لا يفهمه إلا الذكاء الاصطناعي ونظام الإدارة
      final aiPacket = AccountWorkspace.buildEncryptedAiRecoveryPacket(
        deviceId: devId,
        hardwareFingerprint: hwFp,
        phone: fullPhone,
        email: resolvedEmail,
        workspaceId: resolvedWsId,
        storeName: resolvedStoreName,
      );

      // (R-06) نُبلّغ بالنتيجة الحقيقية: لا ندّعي نجاحًا لم يحدث.
      RecoveryRequestOutcome? outcome;
      if (url.isNotEmpty) {
        outcome = await AccountWorkspace.submitPasswordResetSupportRequest(
          backendUrl: url,
          workspaceId: resolvedWsId,
          deviceId: devId,
          phone: fullPhone,
          email: resolvedEmail,
          storeName: resolvedStoreName,
          aiPacketCode: aiPacket,
        );
      }

      final recoveryMsg = resolvedStoreName.trim().isNotEmpty
          ? 'السلام عليكم، طلب استعادة كلمة مرور حساب تطبيق المحاسب (Almohaseb) — المنشأة: $resolvedStoreName\n\n$aiPacket'
          : 'السلام عليكم، طلب استعادة كلمة مرور حساب تطبيق المحاسب (Almohaseb)\n\n$aiPacket';
      final launched = await _launchWhatsAppMessage(
        targetPhone: '967774190040',
        message: recoveryMsg,
      );

      if (!mounted) return;
      Sfx.success();
      final buffer = StringBuffer();
      final isEn = context.l10n.isEn;
      if (launched) {
        buffer.write(isEn ? 'Signed recovery request sent to support via WhatsApp.\n' : 'أُرسل طلب استعادة موقّع إلى الدعم عبر الواتساب.\n');
      } else {
        buffer.write(isEn
            ? 'Could not open WhatsApp automatically — copy the packet below and send to support: 967774190040\n'
            : 'تعذّر فتح واتساب تلقائيًا — انسخ الحزمة أدناه وأرسلها إلى الدعم: 967774190040\n');
      }
      if (outcome != null && outcome.fullyDelivered) {
        buffer.write(isEn ? 'Ticket registered in cloud #${outcome.ticketId}.\n' : 'وسُجّل الطلب رسميًا في السحابة برقم تذكرة ${outcome.ticketId}.\n');
      } else if (outcome != null && outcome.deliveredRemotely) {
        buffer.write(isEn ? 'Partially registered in cloud (${outcome.ticketId}).\n' : 'وسُجّل الطلب جزئيًا في السحابة (${outcome.ticketId}).\n');
      } else {
        buffer.write(isEn ? 'Not saved in cloud — sending the packet via WhatsApp is sufficient.\n' : 'لم يُسجَّل الطلب في السحابة — يكفي إرسال الحزمة عبر الواتساب.\n');
      }
      if (outcome != null && outcome.errors.isNotEmpty) {
        buffer.write('${isEn ? 'Notes' : 'ملاحظات'}: ${outcome.errors.join(' · ')}');
      }
      setState(() {
        _busy = false;
        _generatedAiPacket = aiPacket;
        _successMsg = buffer.toString().trim();
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _errorMsg = AppErrorMapper.toUserFriendlyMessage(e, null, context.l10n.isEn);
      });
      Sfx.error();
    }
  }

  /// إرسال رابط إعادة تعيين كلمة المرور الرسمي عبر البريد الإلكتروني (Firebase Auth).
  Future<void> _sendOfficialEmailResetLink() async {
    if (_busy) return;
    final email = _emailCtrl.text.trim().toLowerCase();
    if (email.isEmpty || !email.contains('@') || !email.contains('.')) {
      setState(() {
        _errorMsg = context.tr('يرجى إدخال البريد الإلكتروني المسجل بشكل صحيح', 'Please enter a valid registered email');
        _successMsg = null;
      });
      Sfx.error();
      return;
    }

    setState(() {
      _busy = true;
      _errorMsg = null;
      _successMsg = null;
    });

    try {
      await FirebaseAuthRest.sendPasswordResetEmail(email);
      if (!mounted) return;
      Sfx.success();
      setState(() {
        _busy = false;
        _successMsg = context.l10n.isEn
            ? 'Official password reset link sent to ($email).\nOpen the email to set a new password, then return to sign in.'
            : 'تم إرسال رابط إعادة تعيين كلمة السر الرسمي إلى بريدك الإلكتروني ($email).\nافتح الرسالة الواردة في بريدك لتعيين كلمة السر الجديدة ثم عد لتسجيل الدخول.';
      });
    } on StateError catch (se) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        if (se.message.contains('EMAIL_NOT_FOUND')) {
          _errorMsg = context.tr(
              'هذا البريد الإلكتروني غير مسجل بكلمة مرور في السحابة.\nيمكنك طلب رمز وكلمة مرور جديدة من الإدارة عبر خيار «طلب الرمز الجديد من الإدارة (واتساب)» بالأعلى.',
              'This email is not registered with a cloud password.\nYou can request a new code & password from Admin via «Request Code from Admin (WhatsApp)» above.');
        } else {
          _errorMsg = context.tr('يرجى التحقق من صحة البريد الإلكتروني المدخل.', 'Please check the entered email address.');
        }
      });
      Sfx.error();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _errorMsg = AppErrorMapper.toUserFriendlyMessage(e, null, context.l10n.isEn);
      });
      Sfx.error();
    }
  }

  @override
  Widget build(BuildContext context) {
    const waGreen = Color(0xFF16A34A);
    final primary = AppColors.primaryOf(context);
    final surface = Theme.of(context).colorScheme.surface;
    final divider = Theme.of(context).dividerColor;

    return Scaffold(
      appBar: AppBar(
        title: Text(context.tr('استعادة كلمة السر وحماية المنشأة', 'Password Recovery & Security')),
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 520),
            child: ListView(
              padding: const EdgeInsets.fromLTRB(20, 20, 20, 32),
              children: [
                Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: primary.withValues(alpha: 0.08),
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(color: primary.withValues(alpha: 0.25)),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(Icons.shield_rounded, color: primary, size: 26),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              context.tr('نظام التحقق الأمني الصارم لاستعادة الحساب', 'Strict Account Recovery Verification'),
                              style: const TextStyle(
                                fontWeight: FontWeight.w800,
                                fontSize: 15,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Text(
                        context.tr(
                          'لحماية بيانات منشأتك المالية من أي وصول غير مصرح به، لا يُسمح بتغيير كلمة السر محلياً بدون تحقق. يتم إصدار الرمز وكلمة السر الجديدة حصرياً من الإدارة ومساعد الذكاء الاصطناعي بعد مطابقة رقم الهاتف وبصمة الجهاز، أو عبر رابط التحقق الرسمي في بريدك الإلكتروني.',
                          'To protect your financial data, password changes require verification. Reset codes are issued exclusively by Admin/Smart Support after matching your phone & device fingerprint, or via your registered email link.',
                        ),
                        style: TextStyle(
                          fontSize: 12.5,
                          height: 1.55,
                          color: AppColors.text2Of(context),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 18),

                // شريط التبويب بين مساري الاستعادة الموثقة
                Container(
                  padding: const EdgeInsets.all(4),
                  decoration: BoxDecoration(
                    color: surface,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: divider),
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: InkWell(
                          borderRadius: BorderRadius.circular(9),
                          onTap: _busy
                              ? null
                              : () => setState(() {
                                    _mode = 'admin_whatsapp';
                                    _errorMsg = null;
                                    _successMsg = null;
                                  }),
                          child: Container(
                            padding: const EdgeInsets.symmetric(vertical: 11),
                            decoration: BoxDecoration(
                              color: _mode == 'admin_whatsapp'
                                  ? waGreen
                                  : Colors.transparent,
                              borderRadius: BorderRadius.circular(9),
                            ),
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Icon(
                                  Icons.smart_toy_outlined,
                                  size: 17,
                                  color: _mode == 'admin_whatsapp'
                                      ? Colors.white
                                      : AppColors.text2Of(context),
                                ),
                                const SizedBox(width: 6),
                                Text(
                                  context.tr('طلب الرمز من الإدارة (واتساب)', 'Admin Code (WhatsApp)'),
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w800,
                                    color: _mode == 'admin_whatsapp'
                                        ? Colors.white
                                        : AppColors.text2Of(context),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 4),
                      Expanded(
                        child: InkWell(
                          borderRadius: BorderRadius.circular(9),
                          onTap: _busy
                              ? null
                              : () => setState(() {
                                    _mode = 'email_link';
                                    _errorMsg = null;
                                    _successMsg = null;
                                  }),
                          child: Container(
                            padding: const EdgeInsets.symmetric(vertical: 11),
                            decoration: BoxDecoration(
                              color: _mode == 'email_link'
                                  ? primary
                                  : Colors.transparent,
                              borderRadius: BorderRadius.circular(9),
                            ),
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Icon(
                                  Icons.mark_email_read_outlined,
                                  size: 17,
                                  color: _mode == 'email_link'
                                      ? Colors.white
                                      : AppColors.text2Of(context),
                                ),
                                const SizedBox(width: 6),
                                Text(
                                  context.tr('رابط البريد الإلكتروني', 'Email Reset Link'),
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w800,
                                    color: _mode == 'email_link'
                                        ? Colors.white
                                        : AppColors.text2Of(context),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 18),

                if (_errorMsg != null) ...[
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: Colors.red.withValues(alpha: 0.08),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                          color: Colors.redAccent.withValues(alpha: 0.5)),
                    ),
                    child: Text(
                      _errorMsg!,
                      style: const TextStyle(
                        color: Colors.redAccent,
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        height: 1.5,
                      ),
                    ),
                  ),
                  const SizedBox(height: 14),
                ],

                if (_successMsg != null) ...[
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: waGreen.withValues(alpha: 0.1),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: waGreen.withValues(alpha: 0.5)),
                    ),
                    child: Text(
                      _successMsg!,
                      style: const TextStyle(
                        color: waGreen,
                        fontSize: 12.5,
                        fontWeight: FontWeight.w700,
                        height: 1.5,
                      ),
                    ),
                  ),
                  const SizedBox(height: 14),
                ],

                Container(
                  padding: const EdgeInsets.all(18),
                  decoration: BoxDecoration(
                    color: surface,
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(color: divider),
                  ),
                  child: _mode == 'admin_whatsapp'
                      ? Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Text(
                              context.tr('إرسال كود التحقق المشفر لاستلام كلمة السر من الإدارة', 'Send Encrypted Verification Code to Admin'),
                              style: const TextStyle(
                                fontWeight: FontWeight.w800,
                                fontSize: 14.5,
                              ),
                            ),
                            const SizedBox(height: 6),
                            Text(
                              context.tr(
                                'أدخل رقم الهاتف المسجل لمنشأتك (أو بريدك الإلكتروني). سيقوم التطبيق بتوليد حزمة برمجية مشفرة تتضمن بصمة جهازك وإرسالها لمحادثة الدعم الذكي في الواتساب للتحقق وإرسال الرمز الجديد إليك:',
                                'Enter your registered workspace phone (or email). The app will generate an encrypted packet with your device fingerprint to send to Smart Support via WhatsApp:',
                              ),
                              style: TextStyle(
                                fontSize: 12.5,
                                height: 1.5,
                                color: AppColors.text2Of(context),
                              ),
                            ),
                            const SizedBox(height: 16),
                            Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                SizedBox(
                                  width: 145,
                                  child: DropdownButtonFormField<String>(
                                    value: _countryDialCode,
                                    isExpanded: true,
                                    dropdownColor: AppColors.surfaceOf(context),
                                    iconEnabledColor: AppColors.textOf(context),
                                    style: TextStyle(
                                      fontFamily: uiFontFamily,
                                      fontSize: 12,
                                      fontWeight: FontWeight.w700,
                                      color: AppColors.textOf(context),
                                    ),
                                    selectedItemBuilder: (ctx) => [
                                      for (final c in _dialCodes)
                                        Align(
                                          alignment:
                                              AlignmentDirectional.centerStart,
                                          child: Text(
                                            ctx.tr(c.$2),
                                            style: TextStyle(
                                              fontFamily: uiFontFamily,
                                              fontSize: 12,
                                              fontWeight: FontWeight.w700,
                                              color: AppColors.textOf(ctx),
                                            ),
                                            overflow: TextOverflow.ellipsis,
                                          ),
                                        ),
                                    ],
                                    decoration: InputDecoration(
                                      labelText: context.tr('مفتاح الدولة', 'Country Code'),
                                      border: const OutlineInputBorder(),
                                      contentPadding: const EdgeInsets.symmetric(
                                          horizontal: 10, vertical: 14),
                                    ),
                                    items: [
                                      for (final c in _dialCodes)
                                        DropdownMenuItem(
                                          value: c.$1,
                                          child: Text(
                                            context.tr(c.$2),
                                            style: TextStyle(
                                              fontFamily: uiFontFamily,
                                              fontSize: 12,
                                              fontWeight: FontWeight.w600,
                                              color: AppColors.textOf(context),
                                            ),
                                            overflow: TextOverflow.ellipsis,
                                          ),
                                        ),
                                    ],
                                    onChanged: _busy
                                        ? null
                                        : (v) {
                                            if (v != null) {
                                              setState(
                                                  () => _countryDialCode = v);
                                            }
                                          },
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: TextField(
                                    controller: _phoneCtrl,
                                    enabled: !_busy,
                                    keyboardType: TextInputType.phone,
                                    textDirection: TextDirection.ltr,
                                    decoration: InputDecoration(
                                      labelText: context.tr('رقم الهاتف المسجل للمنشأة *', 'Registered Workspace Phone *'),
                                      hintText: '77xxxxxxx',
                                      prefixIcon:
                                          const Icon(Icons.phone_iphone_rounded),
                                      border: const OutlineInputBorder(),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 12),
                            TextField(
                              controller: _emailCtrl,
                              enabled: !_busy,
                              keyboardType: TextInputType.emailAddress,
                              textDirection: TextDirection.ltr,
                              decoration: InputDecoration(
                                labelText: context.tr('البريد الإلكتروني للمنشأة (اختياري)', 'Workspace Email (Optional)'),
                                hintText: 'name@example.com',
                                prefixIcon: const Icon(Icons.email_outlined),
                                border: const OutlineInputBorder(),
                              ),
                            ),
                            if (_generatedAiPacket != null) ...[
                              const SizedBox(height: 14),
                              Container(
                                padding: const EdgeInsets.all(10),
                                decoration: BoxDecoration(
                                  color: Colors.black.withValues(alpha: 0.05),
                                  borderRadius: BorderRadius.circular(10),
                                  border: Border.all(color: divider),
                                ),
                                child: Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    Row(
                                      children: [
                                        const Icon(Icons.code_rounded,
                                            size: 16, color: waGreen),
                                        const SizedBox(width: 6),
                                        Expanded(
                                          child: Text(
                                            context.tr('حزمة التحقق البرمجية المشفرة (NEXORA_AI_CORE_RPC)', 'Encrypted Verification Packet (NEXORA_AI_CORE_RPC)'),
                                            style: const TextStyle(
                                              fontSize: 11.5,
                                              fontWeight: FontWeight.w800,
                                            ),
                                          ),
                                        ),
                                        IconButton(
                                          tooltip: context.tr('نسخ الكود المشفر', 'Copy Encrypted Code'),
                                          visualDensity: VisualDensity.compact,
                                          icon: const Icon(Icons.copy_rounded,
                                              size: 16),
                                          onPressed: () {
                                            Clipboard.setData(ClipboardData(
                                                text: _generatedAiPacket!));
                                            ScaffoldMessenger.of(context)
                                                .showSnackBar(
                                              SnackBar(
                                                content: Text(
                                                    context.tr('تم نسخ كود التحقق المشفر ✓', 'Encrypted verification code copied ✓')),
                                              ),
                                            );
                                          },
                                        ),
                                      ],
                                    ),
                                    Directionality(
                                      textDirection: TextDirection.ltr,
                                      child: SelectableText(
                                        _generatedAiPacket!,
                                        style: const TextStyle(
                                          fontFamily: 'monospace',
                                          fontSize: 11,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                            const SizedBox(height: 18),
                            SizedBox(
                              height: 48,
                              child: FilledButton.icon(
                                style: FilledButton.styleFrom(
                                    backgroundColor: waGreen),
                                onPressed: _busy
                                    ? null
                                    : _requestRecoveryFromAdminSmartSupport,
                                icon: _busy
                                    ? const SizedBox(
                                        width: 20,
                                        height: 20,
                                        child: CircularProgressIndicator(
                                          strokeWidth: 2.2,
                                          color: Colors.white,
                                        ),
                                      )
                                      : const Icon(Icons.send_to_mobile_rounded),
                                label: Text(
                                  context.tr('إرسال كود التحقق المشفر للإدارة عبر الواتساب', 'Send Encrypted Code to Admin via WhatsApp'),
                                  style: const TextStyle(
                                    fontSize: 13.5,
                                    fontWeight: FontWeight.w800,
                                  ),
                                ),
                              ),
                            ),
                          ],
                        )
                      : Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Text(
                              context.tr('إرسال رابط إعادة تعيين كلمة السر للبريد الإلكتروني', 'Send Password Reset Link to Email'),
                              style: const TextStyle(
                                fontWeight: FontWeight.w800,
                                fontSize: 14.5,
                              ),
                            ),
                            const SizedBox(height: 6),
                            Text(
                              context.tr('أدخل البريد الإلكتروني المسجل لمنشأتك ليصلك رابط رسمي آمن لإعادة تعيين كلمة السر:', 'Enter your workspace registered email to receive an official password reset link:'),
                              style: TextStyle(
                                fontSize: 12.5,
                                height: 1.5,
                                color: AppColors.text2Of(context),
                              ),
                            ),
                            const SizedBox(height: 16),
                            TextField(
                              controller: _emailCtrl,
                              enabled: !_busy,
                              keyboardType: TextInputType.emailAddress,
                              textDirection: TextDirection.ltr,
                              decoration: InputDecoration(
                                labelText: context.tr('البريد الإلكتروني المسجل *', 'Registered Email *'),
                                hintText: 'name@example.com',
                                prefixIcon: const Icon(Icons.email_outlined),
                                border: const OutlineInputBorder(),
                              ),
                            ),
                            const SizedBox(height: 18),
                            SizedBox(
                              height: 48,
                              child: FilledButton.icon(
                                onPressed:
                                    _busy ? null : _sendOfficialEmailResetLink,
                                icon: _busy
                                    ? const SizedBox(
                                        width: 20,
                                        height: 20,
                                        child: CircularProgressIndicator(
                                          strokeWidth: 2.2,
                                          color: Colors.white,
                                        ),
                                      )
                                    : const Icon(Icons.mark_email_read_rounded),
                                label: Text(
                                  context.tr('إرسال رابط إعادة تعيين كلمة السر للبريد', 'Send Reset Link to Email'),
                                  style: const TextStyle(
                                    fontSize: 13.5,
                                    fontWeight: FontWeight.w800,
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
