// شاشة إعداد المنشأة الجديدة (CreateWorkspaceScreen) + نافذة إدارة المنشآت والتبديل بينها.
//
// تطبّق السيناريو الثاني من معالج فحص وتوجيه الحسابات (Workspace Resolver / Auth Gate):
//   • للمستخدم الجديد تماماً الذي لا يملك أي منشأة سابقة في السحابة:
//     يُمنع فتح أو ربط أي منشأة مخزنة مسبقاً على الهاتف، ويُوجَّه مباشرة لهذه الشاشة.
//   • الحقول الإجبارية (100%):
//     1) اسم المنشأة التجاري
//     2) رقم هاتف المالك
//     3) نوع النشاط التجاري
//     4) العملة الافتراضية
//   • بعد إكمال الخطوات المتدرجة:
//     إنشاء workspaceId فريد جديد، تسجيلها في فايربيس باسم البريد،
//     إنشاء ملف SQLite جديد ونظيف كلياً (nexora_${workspaceId}.db)،
//     وتفعيل الفترة التجريبية السحابية (30 يوماً - جهاز واحد) تلقائياً.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/accounting.dart';
import '../core/cloud_config.dart';
import '../core/security.dart';
import '../core/sfx.dart';
import '../core/theme.dart';
import '../data/providers.dart';
import '../data/sync/account_workspace.dart';
import '../data/sync/cloud_join.dart' show CloudJoinException;
import '../data/sync/firebase_auth_service.dart';
import 'home_shell.dart';
import 'lock_gate.dart';
import 'logout_flow.dart';
import 'onboarding_screen.dart' show kOnboardingDoneKey;
import 'widgets.dart';
import '../core/l10n.dart';

class CreateWorkspaceScreen extends ConsumerStatefulWidget {
  final String ownerEmail;
  final String ownerUid;
  final String ownerDisplayName;
  final String initialPassword;
  final bool isAdditionalWorkspace;

  const CreateWorkspaceScreen({
    super.key,
    required this.ownerEmail,
    this.ownerUid = '',
    this.ownerDisplayName = '',
    this.initialPassword = '',
    this.isAdditionalWorkspace = false,
  });

  @override
  ConsumerState<CreateWorkspaceScreen> createState() =>
      _CreateWorkspaceScreenState();
}

class _CreateWorkspaceScreenState extends ConsumerState<CreateWorkspaceScreen> {
  final _formKey = GlobalKey<FormState>();
  late final TextEditingController _emailCtrl;
  late final TextEditingController _passwordCtrl;
  final _storeNameCtrl = TextEditingController();
  final _phoneCtrl = TextEditingController();
  /// نشاط المنشأة المختار من القائمة المحددة (يُحفظ عند الإنشاء وللعرض لاحقاً).
  String _activity = '';
  final _addressCtrl = TextEditingController();

  String _countryDialCode = '+967';
  String _currency = 'YER';
  bool _obscurePassword = true;
  bool _busy = false;
  String? _errorMsg;
  late int _step;

  bool get _skipAccountStep =>
      widget.ownerUid.trim().isNotEmpty || widget.isAdditionalWorkspace;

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

  /// قائمة اختيارات محددة لأنواع النشاط التجاري المعتمد في التطبيق.
  /// يُختار النشاط من هذه القائمة عند إنشاء الحساب لأول مرة، ويُحفظ
  /// ويُصبح للعرض فقط لاحقاً (غير قابل للتعديل بعد بدء العمل).
  static const _businessActivities = <String>[
    'مأكولات (مطعم / كافيه)',
    'إلكترونيات وصيانة',
    'سوبرماركت / بقالة',
    'صيدلية / مستلزمات طبية',
    'ملابس وأزياء',
    'نشاط تجاري عام',
  ];

  @override
  void initState() {
    super.initState();
    _emailCtrl = TextEditingController(text: widget.ownerEmail.trim());
    _passwordCtrl = TextEditingController(text: widget.initialPassword);
    _step = _skipAccountStep ? 1 : 0;
  }

  @override
  void dispose() {
    _emailCtrl.dispose();
    _passwordCtrl.dispose();
    _storeNameCtrl.dispose();
    _phoneCtrl.dispose();
    _addressCtrl.dispose();
    super.dispose();
  }

  Future<void> _restoreExistingWorkspaceFlow({
    required String targetWorkspaceId,
    required String backendUrl,
    FirebaseAccount? overrideAccount,
    Map<String, dynamic>? resolutionMeta,
    bool knownExistingInCloud = false,
  }) async {
    final repo = ref.read(repoProvider);
    try {
      ref.read(syncEngineProvider).stop();
    } catch (_) {}
    final restored = await AccountWorkspace.switchToExistingWorkspace(
      repo,
      backendUrl: backendUrl,
      targetWorkspaceId: targetWorkspaceId,
      overrideAccount: overrideAccount,
      resolutionMeta: resolutionMeta,
      knownExistingInCloud: knownExistingInCloud,
    );
    if (!restored) {
      if (!mounted) return;
      final authDenied = AccountWorkspace.lastSwitchAuthDenied;
      setState(() {
        _busy = false;
        _errorMsg = authDenied
            ? context.tr(
                'صلاحية هذا الجهاز غير موثّقة في السحابة بعد (401). سجّل الدخول بحساب Google المالك أو استخدم «نسيت كلمة المرور؟» (كود الاسترجاع من الإدارة أو رابط البريد) لتفعيل هذا الجهاز واستعادة كافة البيانات.',
                'This device is not yet authorized in the cloud (401). Sign in with owner Google account or use «Forgot password?» to activate this device and restore all data.',
              )
            : context.tr('تعذّر فتح المنشأة السابقة واستعادة بياناتها. تأكد من الاتصال بالإنترنت وحاول مرة أخرى.', 'Failed to open previous workspace and restore its data. Check internet connection and retry.');
      });
      return;
    }

    await repo.setSetting('account.type', 'enterprise');
    await repo.setSetting(kOnboardingDoneKey, '1');
    await repo.setSetting('onboardingCompleted', '1');
    if (overrideAccount != null) {
      await FirebaseAuthRest.saveSession(repo, overrideAccount);
    }
    try {
      final engine = ref.read(syncEngineProvider);
      engine.stop();
      await engine.start();
      await engine
          .forceSyncNow()
          .timeout(const Duration(seconds: 10), onTimeout: () {});
    } catch (_) {}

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

    if (!mounted) return;
    Navigator.of(context, rootNavigator: true).pushAndRemoveUntil(
      MaterialPageRoute(builder: (_) => const LockGate(child: HomeShell())),
      (route) => false,
    );
  }

  Future<void> _nextFromStep0() async {
    if (_busy) return;
    setState(() => _errorMsg = null);
    if (!(_formKey.currentState?.validate() ?? false)) {
      Sfx.error();
      return;
    }

    final rawIdentifier = _emailCtrl.text.trim();
    final email = AccountWorkspace.authEmailForIdentifier(rawIdentifier);
    final password = _passwordCtrl.text.trim();

    setState(() => _busy = true);
    try {
      final repo = ref.read(repoProvider);
      final st = await repo.settings();
      final url = effectiveBackendUrl(st['cloudBackendUrl']);

      if (!widget.isAdditionalWorkspace) {
        final localMatches = await AccountWorkspace.findLocalWorkspacesOnDevice(
          filterEmail: email,
        );
        if (localMatches.isNotEmpty) {
          final existingWs = localMatches.first.workspaceId;
          final localOk = await AccountWorkspace.verifyLocalWorkspacePassword(
              existingWs, password);
          FirebaseAccount? verifiedAcc;
          bool verified = localOk == true;
          if (!verified && password.length >= 6) {
            try {
              verifiedAcc = await FirebaseAuthRest.signInWithEmailPassword(
                email: email,
                password: password,
              );
              verified = verifiedAcc.idToken.isNotEmpty;
            } catch (_) {}
          }
          if (!verified) {
            if (!mounted) return;
            setState(() {
              _busy = false;
              _errorMsg = context.l10n.isEn
                  ? 'Email ($email) is already in use.\nPlease sign in with the correct password or from the main screen.'
                  : 'البريد الإلكتروني ($email) مستخدم مسبقاً.\nيرجى تسجيل الدخول بكلمة المرور الصحيحة أو من الشاشة الرئيسية.';
            });
            Sfx.error();
            return;
          }
          if (!mounted) return;
          setState(() => _busy = false);
          final openExisting = await showDialog<bool>(
            context: context,
            barrierDismissible: false,
            builder: (dctx) => AlertDialog(
              title: Text(dctx.tr('البريد مسجل مسبقاً', 'Email Already Registered'),
                  style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800)),
              content: Text(
                dctx.l10n.isEn
                    ? 'Email ($email) is already registered.\n\nDuplicate workspaces with the same email are not allowed. Would you like to open your previous workspace?'
                    : 'البريد الإلكتروني ($email) مستخدم مسبقاً.\n\nلا يُسمح بإنشاء منشآت مكررة بنفس البريد. هل ترغب بفتح منشأتك السابقة؟',
                style: const TextStyle(fontSize: 13.5, height: 1.6),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(dctx).pop(false),
                  child: Text(dctx.tr('إلغاء', 'Cancel')),
                ),
                FilledButton.icon(
                  onPressed: () => Navigator.of(dctx).pop(true),
                  icon: const Icon(Icons.login_rounded, size: 18),
                  label: Text(dctx.tr('فتح المنشأة السابقة', 'Open Previous Workspace')),
                ),
              ],
            ),
          );
          if (openExisting == true && mounted) {
            setState(() => _busy = true);
            await _restoreExistingWorkspaceFlow(
              targetWorkspaceId: existingWs,
              backendUrl: url,
              overrideAccount: verifiedAcc,
              knownExistingInCloud: url.isNotEmpty,
            );
          }
          return;
        }

        if (url.isNotEmpty) {
          final preCheck = await AccountWorkspace.resolveWorkspaceInCloud(
            backendUrl: url,
            email: email,
            uid: 'email:${AccountWorkspace.emailToKey(email)}',
          ).timeout(
            const Duration(seconds: 8),
            onTimeout: () => const CloudWorkspaceResolution.timeout(),
          );
          if (!preCheck.isNetworkOrTimeoutError &&
              preCheck.found &&
              preCheck.workspaceId.isNotEmpty) {
            final existingWs = preCheck.workspaceId;
            FirebaseAccount? verifiedAcc;
            bool verified = false;
            if (password.length >= 6) {
              final candEmails = AccountWorkspace.looksLikeEmail(rawIdentifier)
                  ? <String>[email]
                  : AccountWorkspace.phoneLoginEmailCandidates(
                      rawIdentifier,
                      countryDialCode: _countryDialCode,
                    );
              for (final ce in candEmails) {
                try {
                  verifiedAcc = await FirebaseAuthRest.signInWithEmailPassword(
                    email: ce,
                    password: password,
                  );
                  verified = verifiedAcc.idToken.isNotEmpty;
                  if (verified) break;
                } catch (_) {}
              }
              if (!verified) {
                final cloudVerified =
                    await AccountWorkspace.verifyWorkspacePasswordInCloud(
                  backendUrl: url,
                  emailOrPhone: rawIdentifier,
                  password: password,
                  countryDialCode: _countryDialCode,
                );
                verified = cloudVerified != null &&
                    cloudVerified.workspaceId == existingWs;
              }
            }
            if (!verified) {
              if (!mounted) return;
              setState(() {
                _busy = false;
                _errorMsg = context.tr(
                    'هذا الحساب مستخدم مسبقاً في السحابة.\nيلزم إدخال كلمة المرور الصحيحة لفتحها أو الرجوع لتسجيل الدخول.',
                    'This account is already used in the cloud.\nEnter the correct password to open it or return to sign in.');
              });
              Sfx.error();
              return;
            }
            if (!mounted) return;
            setState(() => _busy = false);
            final confirmed = await showDialog<bool>(
              context: context,
              barrierDismissible: false,
              builder: (dctx) => AlertDialog(
                title: Text(dctx.tr('منشأة سابقة معتمدة', 'Verified Existing Workspace'),
                    style:
                        const TextStyle(fontSize: 16, fontWeight: FontWeight.w800)),
                content: Text(
                  dctx.tr(
                    'تم العثور على منشأة سابقة مرتبطة بهذا الحساب.\n\nهل ترغب بفتحها واستعادة بياناتها بدلاً من إنشاء منشأة جديدة؟',
                    'A previous workspace linked to this account was found.\n\nWould you like to open it and restore its data instead of creating a new one?',
                  ),
                  style: const TextStyle(fontSize: 13.5, height: 1.6),
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.of(dctx).pop(false),
                    child: Text(dctx.tr('إلغاء', 'Cancel')),
                  ),
                  FilledButton.icon(
                    onPressed: () => Navigator.of(dctx).pop(true),
                    icon: const Icon(Icons.restore_rounded, size: 18),
                    label: Text(dctx.tr('فتح المنشأة واستعادة البيانات', 'Open Workspace & Restore Data')),
                  ),
                ],
              ),
            );
            if (confirmed == true && mounted) {
              setState(() => _busy = true);
              await _restoreExistingWorkspaceFlow(
                targetWorkspaceId: existingWs,
                backendUrl: url,
                overrideAccount: verifiedAcc,
                resolutionMeta: preCheck.meta,
                knownExistingInCloud: true,
              );
            }
            return;
          }
        }
      }

      if (!mounted) return;
      Sfx.tap();
      setState(() {
        _busy = false;
        _step = 1;
      });
    } on CloudJoinException catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _errorMsg = e.message;
      });
      Sfx.error();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _errorMsg = context.l10n.isEn ? 'Failed to verify account details: $e' : 'تعذّر التحقق من بيانات الحساب: $e';
      });
      Sfx.error();
    }
  }

  void _nextFromStep1() {
    if (_busy) return;
    setState(() => _errorMsg = null);
    if (!(_formKey.currentState?.validate() ?? false)) {
      Sfx.error();
      return;
    }
    Sfx.tap();
    setState(() => _step = 2);
  }

  void _goBackStep() {
    if (_busy) return;
    setState(() {
      _errorMsg = null;
      if (_step == 2) {
        _step = 1;
      } else if (_step == 1 && !_skipAccountStep) {
        _step = 0;
      }
    });
  }

  Future<void> _submit() async {
    if (_busy) return;
    setState(() => _errorMsg = null);
    if (!(_formKey.currentState?.validate() ?? false)) {
      Sfx.error();
      return;
    }

    final rawIdentifier = _emailCtrl.text.trim();
    // (هوية الهاتف) إذا أدخل رقمًا بدل البريد، نولّد بريدًا داخليًا معياريًا
    // لمصادقة Firebase ونحفظ الرقم في بيانات المنشأة وفهرس phones_index.
    final email = AccountWorkspace.authEmailForIdentifier(rawIdentifier);
    final password = _passwordCtrl.text.trim();
    final storeName = _storeNameCtrl.text.trim();
    final rawPhone = _phoneCtrl.text.trim().replaceAll(RegExp(r'[^\d]'), '');
    final localDigits =
        rawPhone.startsWith('0') ? rawPhone.substring(1) : rawPhone;
    final fullPhone = '$_countryDialCode$localDigits';
    final activity = _activity;
    final address = _addressCtrl.text.trim();

    setState(() => _busy = true);
    try {
      final repo = ref.read(repoProvider);
      final st = await repo.settings();
      final url = effectiveBackendUrl(st['cloudBackendUrl']);

      var effectiveUid = widget.ownerUid.trim().isNotEmpty
          ? widget.ownerUid.trim()
          : 'email:${AccountWorkspace.emailToKey(email)}';

      FirebaseAccount? authedAccount;
      final isEn = ref.read(appLocaleProvider).languageCode.toLowerCase().startsWith('en');
      bool authRejected = false;
      String authRejectedReason = '';
      if (widget.ownerUid.trim().isEmpty) {
        if (password.length >= 6) {
          try {
            authedAccount = await FirebaseAuthRest.signUpWithEmailPassword(
              email: email,
              password: password,
              displayName: storeName,
            );
          } on StateError catch (se) {
            final msg = se.message;
            final candEmails = AccountWorkspace.looksLikeEmail(rawIdentifier)
                ? <String>[email]
                : AccountWorkspace.phoneLoginEmailCandidates(
                    rawIdentifier,
                    countryDialCode: _countryDialCode,
                  );
            for (final ce in candEmails) {
              try {
                authedAccount = await FirebaseAuthRest.signInWithEmailPassword(
                  email: ce,
                  password: password,
                );
                if (authedAccount.idToken.isNotEmpty) break;
              } on StateError catch (signInErr) {
                final sm = signInErr.message.toUpperCase();
                if (sm.contains('TOO_MANY_ATTEMPTS') ||
                    sm.contains('TOO-MANY-REQUESTS')) {
                  authRejected = true;
                  authRejectedReason = AppLocalizations.byBool(isEn)
                      .text('تم تجاوز عدد محاولات التحقق مؤقتاً. انتظر قليلاً ثم أعد المحاولة.', 'Too many verification attempts. Wait a moment and retry.');
                  break;
                } else if (sm.contains('INVALID_PASSWORD') ||
                    sm.contains('WRONG_PASSWORD') ||
                    sm.contains('INVALID_LOGIN_CREDENTIALS')) {
                  authRejected = true;
                  authRejectedReason = AppLocalizations.byBool(isEn)
                      .text('هذا الحساب مسجل مسبقاً وكلمة المرور المدخلة غير صحيحة. يرجى إدخال كلمة المرور الصحيحة أو استعادة الحساب.', 'This account is already registered and the password is incorrect. Enter the correct password or recover your account.');
                } else if (msg.contains('EMAIL_EXISTS') &&
                    authRejectedReason.isEmpty) {
                  authRejectedReason = signInErr.message;
                }
              } catch (_) {}
            }
          } catch (_) {
            try {
              authedAccount = await FirebaseAuthRest.signInWithEmailPassword(
                email: email,
                password: password,
              );
            } catch (_) {}
          }
          if (authedAccount != null && authedAccount.uid.trim().isNotEmpty) {
            effectiveUid = authedAccount.uid.trim();
            FirebaseAuthRest.primeAccountInMemory(authedAccount);
          }
        }
      }

      final bool hasVerifiedGoogleOwner = widget.ownerUid.trim().isNotEmpty &&
          (FirebaseAuthRest.currentUid == widget.ownerUid.trim() ||
              FirebaseAuthRest.activeAccount?.uid == widget.ownerUid.trim());

      Future<bool> isOwnerCredentialVerifiedForExisting(String wsId) async {
        if (hasVerifiedGoogleOwner) return true;
        if (authedAccount != null && authedAccount.idToken.isNotEmpty) {
          return true;
        }
        final localOk =
            await AccountWorkspace.verifyLocalWorkspacePassword(wsId, password);
        if (localOk == true) return true;
        if (url.isNotEmpty) {
          final cloudVerified =
              await AccountWorkspace.verifyWorkspacePasswordInCloud(
            backendUrl: url,
            emailOrPhone: rawIdentifier,
            password: password,
            countryDialCode: _countryDialCode,
          );
          if (cloudVerified != null &&
              (wsId.isEmpty || cloudVerified.workspaceId == wsId)) {
            return true;
          }
        }
        return false;
      }

      if (!widget.isAdditionalWorkspace) {
        final localMatches = await AccountWorkspace.findLocalWorkspacesOnDevice(
          filterEmail: email,
        );
        if (localMatches.isNotEmpty) {
          final existingWs = localMatches.first.workspaceId;
          final verified = await isOwnerCredentialVerifiedForExisting(existingWs);
          if (!verified) {
            if (!mounted) return;
            setState(() {
              _busy = false;
              _errorMsg = authRejectedReason.isNotEmpty
                  ? authRejectedReason
                  : (context.l10n.isEn
                      ? 'Email ($email) is already registered.\nEnter the correct password to open workspace or use account recovery.'
                      : 'البريد الإلكتروني ($email) مستخدم مسبقاً.\nيرجى إدخال كلمة المرور الصحيحة لفتح المنشأة أو استخدام استعادة الحساب.');
            });
            Sfx.error();
            return;
          }
          if (!mounted) return;
          setState(() {
            _busy = false;
            _errorMsg = context.l10n.isEn
                ? 'Email ($email) is already registered.\nDuplicate accounts with the same email are not allowed.'
                : 'البريد الإلكتروني ($email) مستخدم مسبقاً.\nلا يُسمح بإنشاء حساب مكرر بنفس البريد الإلكتروني.';
          });
          final openExisting = await showDialog<bool>(
            context: context,
            barrierDismissible: false,
            builder: (dctx) => AlertDialog(
              title: Text(dctx.tr('البريد مسجل مسبقاً', 'Email Already Registered'),
                  style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800)),
              content: Text(
                dctx.l10n.isEn
                    ? 'Email ($email) is already used on this device.\n\nDuplicate accounts or workspaces with the same email are not allowed. Open your previous workspace?'
                    : 'البريد الإلكتروني ($email) مستخدم مسبقاً على هذا الجهاز.\n\nلا يُسمح بتكرار الحسابات أو إنشاء منشآت مكررة بنفس البريد. هل ترغب بفتح منشأتك السابقة؟',
                style: const TextStyle(fontSize: 13.5, height: 1.6),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(dctx).pop(false),
                  child: Text(dctx.tr('إلغاء', 'Cancel')),
                ),
                FilledButton.icon(
                  onPressed: () => Navigator.of(dctx).pop(true),
                  icon: const Icon(Icons.login_rounded, size: 18),
                  label: Text(dctx.tr('فتح المنشأة السابقة', 'Open Previous Workspace')),
                ),
              ],
            ),
          );
          if (openExisting == true && mounted) {
            setState(() => _busy = true);
            try {
              await _restoreExistingWorkspaceFlow(
                targetWorkspaceId: existingWs,
                backendUrl: url,
                overrideAccount: authedAccount,
                knownExistingInCloud: url.isNotEmpty,
              );
            } on CloudJoinException catch (e) {
              if (!mounted) return;
              setState(() {
                _busy = false;
                _errorMsg = e.message;
              });
              Sfx.error();
            }
          }
          return;
        }
      }

      if (!widget.isAdditionalWorkspace && url.isNotEmpty) {
        final preCheck = await AccountWorkspace.resolveWorkspaceInCloud(
          backendUrl: url,
          email: email,
          uid: effectiveUid,
          phone: fullPhone,
        ).timeout(
          const Duration(seconds: 10),
          onTimeout: () => const CloudWorkspaceResolution.timeout(),
        );

        if (preCheck.isNetworkOrTimeoutError) {
          if (!mounted) return;
          setState(() {
            _busy = false;
            _errorMsg =
                'تعذر الاتصال بالسحابة أو انتهت مهلة الفحص؛ يرجى التحقق من اتصال الإنترنت والمحاولة مجدداً.';
          });
          Sfx.error();
          return;
        }

        if (preCheck.found && preCheck.workspaceId.isNotEmpty) {
          final existingWs = preCheck.workspaceId;
          final verified = await isOwnerCredentialVerifiedForExisting(existingWs);
          if (!verified) {
            if (!mounted) return;
            setState(() {
              _busy = false;
              _errorMsg = authRejectedReason.isNotEmpty
                  ? authRejectedReason
                  : 'هذا الحساب/الرقم مستخدم مسبقاً في السحابة.\nيلزم إدخال كلمة المرور الصحيحة أو تسجيل الدخول بحساب Google المالك لفتح المنشأة.';
            });
            Sfx.error();
            return;
          }
          if (!mounted) return;
          final confirmed = await showDialog<bool>(
            context: context,
            barrierDismissible: false,
            builder: (dctx) => AlertDialog(
              title: const Row(
                children: [
                  Icon(Icons.shield_outlined,
                      color: Color(0xFF16A34A), size: 24),
                  SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'منشأة سابقة معتمدة',
                      style:
                          TextStyle(fontSize: 16, fontWeight: FontWeight.w800),
                    ),
                  ),
                ],
              ),
              content: const Text(
                'تم العثور على منشأة سابقة مرتبطة بهذا الحساب/الرقم.\n\n'
                'لحماية بياناتك المالية من التشتت، هل ترغب بفتح منشأتك المعتمدة بدلاً من إنشاء مساحة فارغة جديدة؟',
                style: TextStyle(fontSize: 13.5, height: 1.6),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(dctx).pop(false),
                  child: const Text('إلغاء'),
                ),
                FilledButton.icon(
                  style: FilledButton.styleFrom(
                    backgroundColor: const Color(0xFF16A34A),
                  ),
                  onPressed: () => Navigator.of(dctx).pop(true),
                  icon: const Icon(Icons.restore_rounded, size: 18),
                  label: Text(dctx.tr('فتح المنشأة واستعادة البيانات')),
                ),
              ],
            ),
          );

          if (confirmed == true && mounted) {
            setState(() => _busy = true);
            try {
              await _restoreExistingWorkspaceFlow(
                targetWorkspaceId: existingWs,
                backendUrl: url,
                overrideAccount: authedAccount,
                resolutionMeta: preCheck.meta,
                knownExistingInCloud: true,
              );
              return;
            } on CloudJoinException catch (e) {
              if (mounted) {
                setState(() {
                  _busy = false;
                  _errorMsg = e.message;
                });
                Sfx.error();
              }
              return;
            }
          } else {
            if (mounted) {
              setState(() {
                _busy = false;
                _errorMsg =
                    'البريد الإلكتروني ($email) مستخدم مسبقاً في السحابة.\nلا يُسمح بإنشاء منشآت مكررة بنفس البريد الإلكتروني.';
              });
            }
            return;
          }
        } else if (authRejected) {
          if (!mounted) return;
          setState(() {
            _busy = false;
            _errorMsg = authRejectedReason;
          });
          Sfx.error();
          return;
        }
      }

      await AccountWorkspace.createAndRegisterNewWorkspace(
        repo,
        backendUrl: url,
        storeName: storeName,
        phone: fullPhone,
        businessActivity: activity,
        defaultCurrency: _currency,
        address: address,
        emailOverride: email,
        uidOverride: effectiveUid,
        displayNameOverride: widget.ownerDisplayName,
        password: password,
        isAdditionalWorkspace: widget.isAdditionalWorkspace,
      );

      // (هوية الهاتف الموحدة) ربط الرقم بفهرس المنشأة السحابي دائماً كمعرّف دخول ثانٍ بجانب البريد.
      if (fullPhone.isNotEmpty && url.isNotEmpty) {
        try {
          final pwHash = password.trim().length >= 4
              ? Security.hash(password.trim())
              : '';
          await AccountWorkspace.bindPhoneWorkspace(
            backendUrl: url,
            phone: fullPhone,
            workspaceId:
                await ref.read(repoProvider).activeWorkspaceId(),
            email: email,
            passwordHash: pwHash,
          );
        } catch (e) {
          debugPrint('bindPhoneWorkspace warning: $e');
        }
      }

      // إعادة تشغيل محرك المزامنة وتحديث كافة الـ Providers للمنشأة الجديدة المعزولة
      try {
        final engine = ref.read(syncEngineProvider);
        engine.stop();
        await engine.start();
        unawaited(engine.forceSyncNow());
      } catch (_) {}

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

      Sfx.tap();
      if (!mounted) return;
      Navigator.of(context, rootNavigator: true).pushAndRemoveUntil(
        MaterialPageRoute(builder: (_) => const LockGate(child: HomeShell())),
        (route) => false,
      );
    } catch (e) {
      if (!mounted) return;
      final cleanErr = '$e'.replaceFirst(RegExp(r'^(Bad state:\s*|Exception:\s*)'), '').trim();
      setState(() {
        _errorMsg = cleanErr.isNotEmpty ? context.l10n.text(cleanErr) : (context.l10n.isEn ? 'Failed to create workspace: $e' : 'تعذّر إنشاء المنشأة: $e');
        _busy = false;
      });
    }
  }

  Widget _buildStepHeader(BuildContext context) {
    final primary = AppColors.primaryOf(context);
    final steps = _skipAccountStep
        ? const <({int step, String title})>[
            (step: 1, title: 'بيانات المنشأة'),
            (step: 2, title: 'التواصل والعملة'),
          ]
        : const <({int step, String title})>[
            (step: 0, title: 'الحساب'),
            (step: 1, title: 'بيانات المنشأة'),
            (step: 2, title: 'التواصل والعملة'),
          ];
    final visualIndex =
        _skipAccountStep ? (_step - 1).clamp(0, 1) : _step.clamp(0, 2);

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: BoxDecoration(
        color: AppColors.surfaceOf(context),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AppColors.borderOf(context)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              for (int i = 0; i < steps.length; i++) ...[
                if (i > 0)
                  Expanded(
                    child: Container(
                      height: 2.5,
                      margin: const EdgeInsets.symmetric(horizontal: 6),
                      color: i <= visualIndex
                          ? primary
                          : AppColors.borderOf(context),
                    ),
                  ),
                Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    CircleAvatar(
                      radius: 14,
                      backgroundColor: i < visualIndex
                          ? const Color(0xFF16A34A)
                          : (i == visualIndex
                              ? primary
                              : AppColors.borderOf(context)),
                      child: i < visualIndex
                          ? const Icon(Icons.check_rounded,
                              size: 16, color: Colors.white)
                          : Text(
                              '${i + 1}',
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w800,
                                color: i == visualIndex
                                    ? Theme.of(context).colorScheme.onPrimary
                                    : AppColors.text2Of(context),
                              ),
                            ),
                    ),
                    const SizedBox(height: 5),
                    Text(
                      context.tr(steps[i].title),
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: i == visualIndex
                            ? FontWeight.w800
                            : FontWeight.w600,
                        color: i == visualIndex
                            ? primary
                            : AppColors.text2Of(context),
                      ),
                    ),
                  ],
                ),
              ],
            ],
          ),
          if (_skipAccountStep && _emailCtrl.text.trim().isNotEmpty) ...[
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: const Color(0xFF16A34A).withValues(alpha: 0.08),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: const Color(0xFF16A34A).withValues(alpha: 0.35),
                ),
              ),
              child: Row(
                children: [
                  const Icon(Icons.verified_user_rounded,
                      size: 17, color: Color(0xFF16A34A)),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      widget.isAdditionalWorkspace
                          ? (context.l10n.isEn ? 'Additional workspace will be linked to: ${_emailCtrl.text.trim()}' : 'سيتم ربط المنشأة الإضافية بالحساب: ${_emailCtrl.text.trim()}')
                          : (context.l10n.isEn ? 'Verified account: ${_emailCtrl.text.trim()} (email step skipped)' : 'الحساب الموثق: ${_emailCtrl.text.trim()} (تم تخطي خطوة البريد تلقائياً)'),
                      style: const TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w700,
                        color: Color(0xFF15803D),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildStep0Fields() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          context.tr('الخطوة 1: بيانات الدخول والحماية', 'Step 1: Sign-In & Security'),
          style: TextStyle(
            fontSize: 15.5,
            fontWeight: FontWeight.w800,
            color: AppColors.textOf(context),
          ),
        ),
        const SizedBox(height: 4),
        Text(
          context.tr('سجّل بريدك الإلكتروني أو رقم هاتفك مع كلمة مرور لاستعادة منشأتك من أي جهاز، وسيتم تفعيل تجربة سحابية مجانية لمدة 30 يوماً (جهاز واحد).', 'Register your email or phone and password to restore your workspace from any device, with a 30-day free cloud trial (1 device).'),
          style: TextStyle(
            fontSize: 12.5,
            height: 1.5,
            color: AppColors.text2Of(context),
          ),
        ),
        const SizedBox(height: 16),
        TextFormField(
          controller: _emailCtrl,
          enabled: !_busy && widget.ownerUid.trim().isEmpty,
          keyboardType: TextInputType.emailAddress,
          textDirection: TextDirection.ltr,
          textInputAction: TextInputAction.next,
          decoration: InputDecoration(
            labelText: context.tr('البريد الإلكتروني أو رقم الهاتف *', 'Email or Phone *'),
            hintText: context.tr('name@example.com أو 77xxxxxxx', 'name@example.com or 77xxxxxxx'),
            prefixIcon: const Icon(Icons.alternate_email),
            border: const OutlineInputBorder(),
          ),
          validator: (v) {
            final s = (v ?? '').trim();
            if (s.isEmpty) {
              return context.tr('أدخل البريد الإلكتروني أو رقم الهاتف', 'Enter email or phone number');
            }
            if (s.contains('@')) {
              if (!s.contains('.')) {
                return context.tr('يرجى إدخال بريد إلكتروني صحيح', 'Please enter a valid email');
              }
              return null;
            }
            final d = s.replaceAll(RegExp(r'[^0-9]'), '');
            if (d.length < 7) {
              return context.tr('رقم الهاتف قصير — أدخل 7 أرقام على الأقل', 'Phone number is too short — enter at least 7 digits');
            }
            return null;
          },
        ),
        const SizedBox(height: 16),
        TextFormField(
          controller: _passwordCtrl,
          enabled: !_busy,
          obscureText: _obscurePassword,
          textDirection: TextDirection.ltr,
          textInputAction: TextInputAction.done,
          onFieldSubmitted: (_) => _nextFromStep0(),
          decoration: InputDecoration(
            labelText: context.tr('كلمة المرور للحساب * (6 أحرف على الأقل)', 'Account Password * (min 6 chars)'),
            hintText: context.tr('لاستعادة المنشأة والدخول من أي جهاز', 'To restore your workspace from any device'),
            prefixIcon: const Icon(Icons.lock_outline_rounded),
            border: const OutlineInputBorder(),
            suffixIcon: IconButton(
              onPressed: () =>
                  setState(() => _obscurePassword = !_obscurePassword),
              icon: Icon(
                _obscurePassword
                    ? Icons.visibility_outlined
                    : Icons.visibility_off_outlined,
                size: 20,
              ),
            ),
          ),
          validator: (v) {
            final s = (v ?? '').trim();
            if (s.length < 6) {
              return context.tr('يرجى إدخال كلمة مرور لا تقل عن 6 أحرف لحماية حسابك ومنشأتك', 'Enter a password of at least 6 characters to protect your account');
            }
            return null;
          },
        ),
        const SizedBox(height: 24),
        SizedBox(
          height: 50,
          child: FilledButton.icon(
            onPressed: _busy ? null : _nextFromStep0,
            icon: _busy
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(
                      strokeWidth: 2.2,
                      color: Colors.white,
                    ),
                  )
                : const Icon(Icons.arrow_forward_rounded),
            label: Text(
              _busy ? context.tr('جاري التحقق من الحساب...', 'Verifying account...') : context.tr('التالي: بيانات المنشأة', 'Next: Workspace Info'),
              style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w800),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildStep1Fields() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          _skipAccountStep
              ? context.tr('الخطوة 1: اسم المنشأة ونوع النشاط', 'Step 1: Workspace Name & Activity')
              : context.tr('الخطوة 2: اسم المنشأة ونوع النشاط', 'Step 2: Workspace Name & Activity'),
          style: TextStyle(
            fontSize: 15.5,
            fontWeight: FontWeight.w800,
            color: AppColors.textOf(context),
          ),
        ),
        const SizedBox(height: 4),
        Text(
          context.tr('حدد الاسم التجاري الرسمي ونوع النشاط لتهيئة الحسابات الافتراضية للمنشأة.', 'Enter your official business name and activity to initialize default accounts.'),
          style: TextStyle(
            fontSize: 12.5,
            height: 1.5,
            color: AppColors.text2Of(context),
          ),
        ),
        const SizedBox(height: 16),
        TextFormField(
          controller: _storeNameCtrl,
          enabled: !_busy,
          textInputAction: TextInputAction.next,
          decoration: InputDecoration(
            labelText: context.tr('اسم المنشأة التجاري *', 'Business / Store Name *'),
            hintText: context.tr('مثال: مؤسسة النور للتجارة والتوكيلات', 'e.g. Al-Noor Trading Co.'),
            prefixIcon: const Icon(Icons.storefront_rounded),
            border: const OutlineInputBorder(),
          ),
          validator: (v) {
            final s = (v ?? '').trim();
            if (s.length < 2) {
              return context.tr('يرجى إدخال اسم المنشأة التجاري (إجباري)', 'Please enter the business name (required)');
            }
            if (s == 'متجري' || s == 'منشأتي') {
              return context.tr('يرجى كتابة الاسم التجاري الحقيقي للمنشأة', 'Please enter your actual business name');
            }
            return null;
          },
        ),
        const SizedBox(height: 16),
        DropdownButtonFormField<String>(
          value: _activity.isEmpty ? null : _activity,
          dropdownColor: Theme.of(context).colorScheme.surface,
          menuMaxHeight: 360,
          iconEnabledColor: AppColors.textOf(context),
          hint: Text(
            context.tr('اختر نشاط المنشأة', 'Select business activity'),
            style: TextStyle(
              fontFamily: uiFontFamily,
              fontSize: 13.5,
              fontWeight: FontWeight.w600,
              color: AppColors.text2Of(context),
            ),
          ),
          selectedItemBuilder: (ctx) => _businessActivities
              .map(
                (a) => Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: Text(
                    ctx.tr(a),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontFamily: uiFontFamily,
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                      color: Theme.of(ctx).colorScheme.onSurface,
                    ),
                  ),
                ),
              )
              .toList(),
          items: _businessActivities
              .map(
                (a) => DropdownMenuItem<String>(
                  value: a,
                  child: Text(
                    context.tr(a),
                    style: TextStyle(
                      fontFamily: uiFontFamily,
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                      color: Theme.of(context).colorScheme.onSurface,
                    ),
                  ),
                ),
              )
              .toList(),
          onChanged: _busy
              ? null
              : (v) => setState(() => _activity = v ?? ''),
          decoration: InputDecoration(
            labelText: context.tr('نوع النشاط التجاري *', 'Business Activity *'),
            labelStyle: TextStyle(
              fontFamily: uiFontFamily,
              fontSize: 13,
              fontWeight: FontWeight.w700,
              color: AppColors.text2Of(context),
            ),
            prefixIcon: const Icon(Icons.category_rounded),
            border: const OutlineInputBorder(),
          ),
          isExpanded: true,
          style: TextStyle(
            fontFamily: uiFontFamily,
            fontSize: 14,
            fontWeight: FontWeight.w700,
            color: Theme.of(context).colorScheme.onSurface,
          ),
          validator: (v) {
            if ((v ?? '').trim().isEmpty) {
              return context.tr('يرجى تحديد نوع النشاط التجاري (إجباري)', 'Please select business activity (required)');
            }
            return null;
          },
        ),
        const SizedBox(height: 24),
        Row(
          children: [
            if (!_skipAccountStep) ...[
              Expanded(
                flex: 2,
                child: SizedBox(
                  height: 50,
                  child: OutlinedButton.icon(
                    onPressed: _busy ? null : _goBackStep,
                    icon: const Icon(Icons.arrow_back_rounded, size: 18),
                    label: Text(context.tr('السابق', 'Back')),
                  ),
                ),
              ),
              const SizedBox(width: 10),
            ],
            Expanded(
              flex: 3,
              child: SizedBox(
                height: 50,
                child: FilledButton.icon(
                  onPressed: _busy ? null : _nextFromStep1,
                  icon: const Icon(Icons.arrow_forward_rounded),
                  label: Text(
                    context.tr('التالي: التواصل والعملة', 'Next: Contact & Currency'),
                    style: const TextStyle(fontSize: 14.5, fontWeight: FontWeight.w800),
                  ),
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildStep2Fields() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          _skipAccountStep
              ? context.tr('الخطوة 2: رقم المالك، العملة، والعنوان', 'Step 2: Owner Phone, Currency & Address')
              : context.tr('الخطوة 3: رقم المالك، العملة، والعنوان', 'Step 3: Owner Phone, Currency & Address'),
          style: TextStyle(
            fontSize: 15.5,
            fontWeight: FontWeight.w800,
            color: AppColors.textOf(context),
          ),
        ),
        const SizedBox(height: 4),
        Text(
          context.tr('أكمل رقم هاتف المالك والعملة الافتراضية لبدء الفترة التجريبية السحابية (30 يوماً — جهاز واحد).', 'Complete owner phone and base currency to start your 30-day cloud trial (1 device).'),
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
              width: 155,
              child: DropdownButtonFormField<String>(
                value: _countryDialCode,
                isExpanded: true,
                dropdownColor: AppColors.surfaceOf(context),
                iconEnabledColor: AppColors.textOf(context),
                style: TextStyle(
                  fontFamily: uiFontFamily,
                  fontSize: 12.5,
                  fontWeight: FontWeight.w700,
                  color: AppColors.textOf(context),
                ),
                selectedItemBuilder: (ctx) => [
                  for (final c in _dialCodes)
                    Align(
                      alignment: AlignmentDirectional.centerStart,
                      child: Text(
                        ctx.tr(c.$2),
                        style: TextStyle(
                          fontFamily: uiFontFamily,
                          fontSize: 12.5,
                          fontWeight: FontWeight.w700,
                          color: AppColors.textOf(ctx),
                        ),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                ],
                decoration: InputDecoration(
                  labelText: context.tr('مفتاح الدولة *', 'Country Code *'),
                  border: const OutlineInputBorder(),
                  contentPadding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 14),
                ),
                items: [
                  for (final c in _dialCodes)
                    DropdownMenuItem(
                      value: c.$1,
                      child: Text(
                        context.tr(c.$2),
                        style: TextStyle(
                          fontFamily: uiFontFamily,
                          fontSize: 12.5,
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
                          setState(() => _countryDialCode = v);
                        }
                      },
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: TextFormField(
                controller: _phoneCtrl,
                enabled: !_busy,
                keyboardType: TextInputType.phone,
                textDirection: TextDirection.ltr,
                textInputAction: TextInputAction.next,
                decoration: InputDecoration(
                  labelText: context.tr('رقم هاتف المالك *', 'Owner Phone *'),
                  hintText: '77xxxxxxx',
                  prefixIcon: const Icon(Icons.phone_iphone_rounded),
                  border: const OutlineInputBorder(),
                ),
                validator: (v) {
                  final digits =
                      (v ?? '').trim().replaceAll(RegExp(r'[^\d]'), '');
                  if (digits.length < 7) {
                    return context.tr('يرجى إدخال رقم هاتف صحيح للمالك (إجباري)', 'Please enter a valid owner phone number (required)');
                  }
                  return null;
                },
              ),
            ),
          ],
        ),
        const SizedBox(height: 16),
        DropdownButtonFormField<String>(
          value: _currency,
          isExpanded: true,
          dropdownColor: AppColors.surfaceOf(context),
          iconEnabledColor: AppColors.textOf(context),
          style: TextStyle(
            fontFamily: uiFontFamily,
            fontSize: 14,
            fontWeight: FontWeight.w700,
            color: AppColors.textOf(context),
          ),
          selectedItemBuilder: (ctx) => [
            for (final c in kDefaultCurrencies)
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: Text(
                  '${ctx.tr(c.name)} (${c.code})',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontFamily: uiFontFamily,
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                    color: AppColors.textOf(ctx),
                  ),
                ),
              ),
          ],
          decoration: InputDecoration(
            labelText: context.tr('العملة الافتراضية للمنشأة *', 'Default Workspace Currency *'),
            prefixIcon: const Icon(Icons.currency_exchange_rounded),
            border: const OutlineInputBorder(),
          ),
          items: [
            for (final c in kDefaultCurrencies)
              DropdownMenuItem(
                value: c.code,
                child: Text(
                  '${context.tr(c.name)} (${c.code})',
                  style: TextStyle(
                    fontFamily: uiFontFamily,
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: AppColors.textOf(context),
                  ),
                ),
              ),
          ],
          onChanged: _busy
              ? null
              : (v) {
                  if (v != null) setState(() => _currency = v);
                },
        ),
        const SizedBox(height: 16),
        TextFormField(
          controller: _addressCtrl,
          enabled: !_busy,
          textInputAction: TextInputAction.next,
          decoration: InputDecoration(
            labelText: context.tr('عنوان المنشأة (اختياري)', 'Workspace Address (Optional)'),
            hintText: context.tr('المدينة - الشارع', 'City - Street'),
            prefixIcon: const Icon(Icons.location_on_outlined),
            border: const OutlineInputBorder(),
          ),
        ),
        if (_skipAccountStep && !widget.isAdditionalWorkspace) ...[
          const SizedBox(height: 16),
          TextFormField(
            controller: _passwordCtrl,
            enabled: !_busy,
            obscureText: _obscurePassword,
            textDirection: TextDirection.ltr,
            textInputAction: TextInputAction.done,
            decoration: InputDecoration(
              labelText: context.tr('كلمة مرور احتياطية للمنشأة (اختياري)', 'Backup Workspace Password (Optional)'),
              hintText: context.tr('للدخول بالبريد أو الهاتف عند عدم توفر Google', 'For Email/Phone login when Google is unavailable'),
              prefixIcon: const Icon(Icons.lock_outline_rounded),
              border: const OutlineInputBorder(),
              suffixIcon: IconButton(
                onPressed: () =>
                    setState(() => _obscurePassword = !_obscurePassword),
                icon: Icon(
                  _obscurePassword
                      ? Icons.visibility_outlined
                      : Icons.visibility_off_outlined,
                  size: 20,
                ),
              ),
            ),
            validator: (v) {
              final s = (v ?? '').trim();
              if (s.isNotEmpty && s.length < 6) {
                return context.tr('كلمة المرور يجب أن تكون 6 أحرف على الأقل', 'Password must be at least 6 characters');
              }
              return null;
            },
          ),
        ],
        const SizedBox(height: 26),
        Row(
          children: [
            Expanded(
              flex: 2,
              child: SizedBox(
                height: 52,
                child: OutlinedButton.icon(
                  onPressed: _busy ? null : _goBackStep,
                  icon: const Icon(Icons.arrow_back_rounded, size: 18),
                  label: Text(context.tr('السابق')),
                ),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              flex: 4,
              child: SizedBox(
                height: 52,
                child: FilledButton.icon(
                  onPressed: _busy ? null : _submit,
                  icon: _busy
                      ? const SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(
                            strokeWidth: 2.4,
                            color: Colors.white,
                          ),
                        )
                      : const Icon(Icons.rocket_launch_rounded),
                  label: Text(
                    _busy
                        ? context.tr('جاري إنشاء المنشأة...', 'Creating workspace...')
                        : context.tr('إنشاء المنشأة والدخول للنظام', 'Create Workspace & Enter App'),
                    style: const TextStyle(
                      fontSize: 14.5,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(
          widget.isAdditionalWorkspace
              ? context.tr('إنشاء منشأة جديدة مستقلة', 'Create New Isolated Workspace')
              : context.tr('إنشاء حساب وإعداد المنشأة الجديدة', 'Create Account & Workspace'),
        ),
        actions: [
          if (!widget.isAdditionalWorkspace)
            TextButton.icon(
              onPressed: _busy
                  ? null
                  : () async {
                      final repo = ref.read(repoProvider);
                      await performCompleteSessionPurge(ref, repo);
                    },
              icon: const Icon(Icons.logout_rounded,
                  size: 18, color: Colors.redAccent),
              label: Text(
                context.tr('تسجيل الخروج', 'Sign Out'),
                style: const TextStyle(color: Colors.redAccent, fontSize: 12.5),
              ),
            ),
        ],
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 620),
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(20, 20, 20, 32),
              child: Form(
                key: _formKey,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _buildStepHeader(context),
                    const SizedBox(height: 16),
                    if (_errorMsg != null) ...[
                      Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: Colors.red.withValues(alpha: 0.1),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: Colors.redAccent),
                        ),
                        child: Text(
                          _errorMsg!,
                          style: const TextStyle(
                            color: Colors.redAccent,
                            fontWeight: FontWeight.w600,
                            fontSize: 13,
                          ),
                        ),
                      ),
                      const SizedBox(height: 16),
                    ],
                    if (_step == 0 && !_skipAccountStep)
                      _buildStep0Fields()
                    else if (_step == 1)
                      _buildStep1Fields()
                    else
                      _buildStep2Fields(),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// نافذة «إدارة المنشآت / إنشاء منشأة أخرى» لمن يرغب بإدارة أكثر من نشاط بنفس الحساب
/// دون أن تتداخل حسابات المنشأتين مع بعضهما (قاعدة بيانات SQLite مستقلة لكل منشأة).
Future<void> showWorkspaceManagerDialog(
  BuildContext context,
  WidgetRef ref,
) async {
  await showDialog<void>(
    context: context,
    builder: (_) => const _WorkspaceManagerDialog(),
  );
}

class _WorkspaceManagerDialog extends ConsumerStatefulWidget {
  const _WorkspaceManagerDialog();

  @override
  ConsumerState<_WorkspaceManagerDialog> createState() =>
      _WorkspaceManagerDialogState();
}

class _WorkspaceManagerDialogState
    extends ConsumerState<_WorkspaceManagerDialog> {
  List<WorkspaceInfo> _workspaces = const [];
  bool _loading = true;
  bool _switching = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() => _loading = true);
    try {
      final repo = ref.read(repoProvider);
      final st = await repo.settings();
      final url = effectiveBackendUrl(st['cloudBackendUrl']);
      final list = await AccountWorkspace.listUserWorkspaces(
        repo,
        backendUrl: url,
      );
      if (!mounted) return;
      setState(() {
        _workspaces = list;
        _loading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _loading = false);
    }
  }

  Future<void> _switchTo(WorkspaceInfo ws) async {
    if (_switching || ws.isCurrent) return;
    final ok = await confirmDialog(
      context,
      title: context.l10n.isEn ? 'Switch to «${ws.storeName}»' : 'التبديل إلى «${ws.storeName}»',
      message: context.l10n.isEn
          ? 'Current workspace database will close safely and «${ws.storeName}» (${ws.workspaceId}) isolated database will open with no data overlap.\n\nContinue?'
          : 'سيتم إغلاق قاعدة بيانات المنشأة الحالية بأمان وفتح قاعدة البيانات المعزولة الخاصة بمنشأة «${ws.storeName}» (${ws.workspaceId}) دون أي تداخل في الحسابات أو العمليات.\n\nهل تريد المتابعة؟',
      confirmText: context.tr('تبديل المنشأة', 'Switch Workspace'),
    );
    if (ok != true || !mounted) return;

    setState(() => _switching = true);
    try {
      final repo = ref.read(repoProvider);
      final st = await repo.settings();
      final url = effectiveBackendUrl(st['cloudBackendUrl']);

      try {
        ref.read(syncEngineProvider).stop();
      } catch (_) {}

      final switched = await AccountWorkspace.switchToExistingWorkspace(
        repo,
        backendUrl: url,
        targetWorkspaceId: ws.workspaceId,
      );

      if (switched) {
        try {
          final engine = ref.read(syncEngineProvider);
          await engine.start();
          unawaited(engine.forceSyncNow());
        } catch (_) {}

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

        if (!mounted) return;
        Navigator.of(context).pop();
        showSnack(context, context.l10n.isEn ? 'Switched to workspace «${ws.storeName}» ✅' : 'تم التبديل إلى منشأة «${ws.storeName}» بنجاح ✅');
      } else {
        if (!mounted) return;
        showSnack(context, context.tr('تعذّر التبديل إلى المنشأة المحددة', 'Failed to switch to selected workspace'), error: true);
        setState(() => _switching = false);
      }
    } catch (e) {
      if (!mounted) return;
      showSnack(context, context.l10n.isEn ? 'Error switching workspace: $e' : 'خطأ أثناء تبديل المنشأة: $e', error: true);
      setState(() => _switching = false);
    }
  }

  Future<void> _deleteWorkspace(WorkspaceInfo ws) async {
    if (_switching || ws.isCurrent) return;
    final ok = await confirmDialog(
      context,
      title: context.l10n.isEn ? 'Delete Workspace «${ws.storeName}»' : 'حذف المنشأة «${ws.storeName}»',
      message: context.l10n.isEn
          ? 'Are you sure you want to permanently delete «${ws.storeName}» (${ws.workspaceId})?\n\nWarning: This action cannot be undone.'
          : 'هل أنت متأكد من حذف منشأة «${ws.storeName}» (${ws.workspaceId}) من حسابك وقاعدتك نهائياً؟\n\nتنبيه: لا يمكن التراجع عن هذا الإجراء.',
      confirmText: context.tr('حذف نهائياً', 'Delete Permanently'),
      danger: true,
    );
    if (ok != true || !mounted) return;

    setState(() => _switching = true);
    try {
      final repo = ref.read(repoProvider);
      final st = await repo.settings();
      final url = effectiveBackendUrl(st['cloudBackendUrl']);
      await AccountWorkspace.deleteWorkspaceRegistration(
        repo,
        backendUrl: url,
        workspaceId: ws.workspaceId,
        ownerEmail: ws.ownerEmail,
        phone: ws.phone,
        deleteLocalDbFile: true,
      );
      if (!mounted) return;
      showSnack(context, context.l10n.isEn ? 'Workspace «${ws.storeName}» deleted' : 'تم حذف المنشأة «${ws.storeName}» بنجاح');
      await _load();
    } catch (e) {
      if (!mounted) return;
      showSnack(context, context.l10n.isEn ? 'Error deleting workspace: $e' : 'خطأ أثناء حذف المنشأة: $e', error: true);
    } finally {
      // (دفعة التدقيق) إعادة الحالة في كل المسارات — النجاح كان يترك
      // _switching محتجزاً إن لم تصفّره _load فتتعطل أزرار الحوار.
      if (mounted) setState(() => _switching = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final primary = AppColors.primaryOf(context);
    return AlertDialog(
      title: Row(
        children: [
          Icon(Icons.domain_rounded, color: primary),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              context.tr('إدارة المنشآت', 'Manage Workspaces'),
              style: const TextStyle(fontSize: 15.5, fontWeight: FontWeight.w800),
            ),
          ),
        ],
      ),
      content: SizedBox(
        width: 440,
        child: _loading || _switching
            ? Padding(
                padding: const EdgeInsets.symmetric(vertical: 32),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const CircularProgressIndicator(),
                    const SizedBox(height: 14),
                    Text(
                      _switching
                          ? context.tr('جاري إغلاق المنشأة الحالية وفتح قاعدة بيانات المنشأة المختارة...', 'Closing current workspace and opening selected database...')
                          : context.tr('جاري تحميل قائمة منشآتك...', 'Loading your workspaces...'),
                      textAlign: TextAlign.center,
                      style: const TextStyle(fontSize: 13),
                    ),
                  ],
                ),
              )
            : Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    context.tr('لكل منشأة معرف مستقل وملف قاعدة بيانات SQLite معزول بالكامل حتى لا تتداخل حسابات أو عمليات المنشآت مع بعضها.', 'Each workspace has its own ID and isolated SQLite database file so accounts and records never mix.'),
                    style: TextStyle(
                      fontSize: 12,
                      height: 1.5,
                      color: AppColors.text2Of(context),
                    ),
                  ),
                  const SizedBox(height: 12),
                  Flexible(
                    child: ListView.separated(
                      shrinkWrap: true,
                      itemCount: _workspaces.length,
                      separatorBuilder: (_, __) => const SizedBox(height: 8),
                      itemBuilder: (ctx, i) {
                        final ws = _workspaces[i];
                        return Container(
                          decoration: BoxDecoration(
                            color: ws.isCurrent
                                ? primary.withValues(alpha: 0.1)
                                : Theme.of(context).cardColor,
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(
                              color: ws.isCurrent
                                  ? primary
                                  : Colors.grey.withValues(alpha: 0.3),
                              width: ws.isCurrent ? 1.5 : 1,
                            ),
                          ),
                          child: ListTile(
                            leading: CircleAvatar(
                              backgroundColor: ws.isCurrent
                                  ? primary
                                  : Colors.grey.withValues(alpha: 0.2),
                              foregroundColor:
                                  ws.isCurrent ? Colors.white : primary,
                              child: Icon(
                                ws.isCurrent
                                    ? Icons.check_circle_rounded
                                    : Icons.store_rounded,
                                size: 20,
                              ),
                            ),
                            title: Text(
                              ws.storeName,
                              style: const TextStyle(
                                fontWeight: FontWeight.w800,
                                fontSize: 13.5,
                              ),
                            ),
                            subtitle: Text(
                              [
                                ctx.l10n.isEn ? 'ID: ${ws.workspaceId}' : 'المعرف: ${ws.workspaceId}',
                                if (ws.ownerEmail.isNotEmpty) ws.ownerEmail,
                                if (ws.businessActivity.isNotEmpty)
                                  ctx.tr(ws.businessActivity),
                                ws.defaultCurrency,
                              ].join(' • '),
                              style: const TextStyle(fontSize: 11.5),
                            ),
                            trailing: ws.isCurrent
                                ? Container(
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 8, vertical: 4),
                                    decoration: BoxDecoration(
                                      color: primary,
                                      borderRadius: BorderRadius.circular(8),
                                    ),
                                    child: Text(
                                      ctx.tr('النشطة حالياً', 'Active'),
                                      style: TextStyle(
                                        color: Theme.of(context).colorScheme.onPrimary,
                                        fontSize: 10.5,
                                        fontWeight: FontWeight.bold,
                                      ),
                                    ),
                                  )
                                : Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      IconButton(
                                        icon: const Icon(Icons.delete_outline,
                                            color: Colors.redAccent, size: 20),
                                        tooltip: ctx.tr('حذف المنشأة الزائدة', 'Delete Workspace'),
                                        onPressed: () => _deleteWorkspace(ws),
                                      ),
                                      const SizedBox(width: 4),
                                      OutlinedButton(
                                        onPressed: () => _switchTo(ws),
                                        child: Text(
                                          ctx.tr('تبديل', 'Switch'),
                                          style: const TextStyle(fontSize: 12),
                                        ),
                                      ),
                                    ],
                                  ),
                            onTap: ws.isCurrent ? null : () => _switchTo(ws),
                          ),
                        );
                      },
                    ),
                  ),
                  const SizedBox(height: 12),
                  OutlinedButton.icon(
                    onPressed: () {
                      Navigator.of(context).pop();
                      showSecuredLogout(ref);
                    },
                    icon: const Icon(Icons.logout_rounded, size: 18),
                    label: Text(context.tr('تسجيل الخروج لشاشة الدخول والمنشآت', 'Sign Out to Login & Workspaces')),
                  ),
                ],
              ),
      ),
      actions: [
        TextButton(
          onPressed: _switching ? null : () => Navigator.of(context).pop(),
          child: Text(context.tr('إغلاق', 'Close')),
        ),
      ],
    );
  }
}
