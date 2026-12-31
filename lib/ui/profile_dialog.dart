// نافذة الحساب الشخصي، تسجيل الدخول بـ Google، ربط الأعضاء، والمنشأة الموحّدة.
//
// تفتح عند النقر على ترويسة الحساب الزرقاء أعلى القائمة الجانبية (المنطقة الوحيدة
// الموحدة لتسجيل الدخول وربط الأعضاء وإدارة الهوية والمنشأة).
library;

import 'dart:async';
import '../core/device_names.dart';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image_picker/image_picker.dart';

import '../core/cloud_config.dart';
import '../core/media_paths.dart';
import '../core/sfx.dart';
import '../core/theme.dart';
import '../core/workspace_mode.dart';
import '../data/providers.dart';
import '../data/repository.dart';
import '../data/sync/account_workspace.dart';
import '../data/sync/cloud_join.dart';
import '../data/sync/firebase_auth_service.dart';
import '../data/sync/google_auth_service.dart';
import 'account_section.dart';
import 'create_workspace_screen.dart';
import 'join_approval_flow.dart';
import 'logout_flow.dart';
import 'onboarding_screen.dart';
import 'qr_pair_scanner.dart';
import 'widgets.dart';
import '../core/l10n.dart';

Future<void> showAccountProfileDialog(BuildContext context, WidgetRef ref) async {
  if (ref.read(repoProvider).isVisitMode) {
    showSnack(
      context,
      'وضع الزيارة للمعاينة فقط — اخرج من وضع الزيارة لتعديل الحساب',
      error: true,
    );
    return;
  }
  Sfx.click();
  await showDialog<void>(
    context: context,
    builder: (ctx) => const _ProfileDialog(),
  );
}

class _ProfileDialog extends ConsumerStatefulWidget {
  const _ProfileDialog();

  @override
  ConsumerState<_ProfileDialog> createState() => _ProfileDialogState();
}

class _ProfileDialogState extends ConsumerState<_ProfileDialog> {
  late final TextEditingController _userNameCtrl;
  late final TextEditingController _emailCtrl;
  late final TextEditingController _phoneCtrl;
  late final TextEditingController _bizNameCtrl;
  late final TextEditingController _bizActivityCtrl;
  late final TextEditingController _addressCtrl;
  final TextEditingController _joinPinCtrl = TextEditingController();

  bool _saving = false;
  bool _logoBusy = false;
  bool _joinBusy = false;
  bool _showJoinInput = false;
  String _linkedEmail = '';

  @override
  void initState() {
    super.initState();
    final user = ref.read(currentUserProvider).valueOrNull;
    final devName = ref.read(ownDeviceNameProvider).valueOrNull?.trim() ?? '';
    final wsMode = ref.read(workspaceModeProvider).valueOrNull ?? 'standalone';
    final isMember = wsMode == 'member';
    final st = ref.read(settingsProvider).valueOrNull ?? const {};
    final syncedOwnerName =
        isMember ? '' : (st['profile.owner_name'] ?? '').trim();
    final rawUserName = (user?.name ?? '').trim();
    final safeUserName = (isMember && rawUserName == 'المدير') ? '' : rawUserName;

    final resolvedOwner = isMember
        ? (devName.isNotEmpty ? devName : safeUserName)
        : resolveOwnerDisplayName(
            profileOwnerName: syncedOwnerName,
            accountName: st['account.name'],
            deviceName: devName,
            userName: rawUserName,
          );

    _userNameCtrl = TextEditingController(
      text: resolvedOwner.isNotEmpty ? resolvedOwner : devName,
    );
    _emailCtrl = TextEditingController(
      text: (st['account.email'] ?? st['email'] ?? '').trim(),
    );
    _phoneCtrl = TextEditingController(
      text: (st['phone'] ?? st['whatsapp'] ?? '').trim(),
    );
    _bizNameCtrl = TextEditingController(
      text: (st['businessName'] ?? '').trim(),
    );
    _bizActivityCtrl = TextEditingController(
      text: (st['businessActivity'] ?? '').trim(),
    );
    _addressCtrl = TextEditingController(
      text: (st['address'] ?? '').trim(),
    );
    _loadGoogleState();
  }

  Future<void> _loadGoogleState() async {
    try {
      final repo = ref.read(repoProvider);
      final st = await repo.settings();
      final savedAccountEmail =
          ((st['account.email']) ?? (st['email']) ?? '').trim();
      final isLocalIndividual = isLocalStandaloneAccountType(st['account.type']) &&
          (st['cloudWorkspaceProvisioned'] ?? '') != '1' &&
          savedAccountEmail.isEmpty;
      if (isLocalIndividual) {
        if (mounted) setState(() => _linkedEmail = '');
        return;
      }
      final em = await FirebaseAuthRest.savedEmail(repo);
      if (em.isNotEmpty) {
        if (mounted) setState(() => _linkedEmail = em);
        return;
      }
      final db = await repo.database;
      final gu = await GoogleAuthService(db).currentUserFromDb();
      if (gu != null && gu.email.isNotEmpty && mounted) {
        setState(() => _linkedEmail = gu.email);
      }
    } catch (_) {}
  }

  void _openMainLoginScreen() {
    Sfx.click();
    Navigator.of(context).pop();
    rootNavigatorKey.currentState?.push(
      MaterialPageRoute<void>(
        builder: (_) => const OnboardingScreen(),
      ),
    );
  }

  void _openCreateCloudAccountScreen() {
    Sfx.click();
    final typedEmail = _emailCtrl.text.trim().toLowerCase();
    Navigator.of(context).pop();
    rootNavigatorKey.currentState?.push(
      MaterialPageRoute<void>(
        builder: (_) => CreateWorkspaceScreen(
          ownerEmail: typedEmail.contains('@') ? typedEmail : '',
        ),
      ),
    );
  }

  @override
  void dispose() {
    _userNameCtrl.dispose();
    _emailCtrl.dispose();
    _phoneCtrl.dispose();
    _bizNameCtrl.dispose();
    _bizActivityCtrl.dispose();
    _addressCtrl.dispose();
    _joinPinCtrl.dispose();
    super.dispose();
  }

  Future<void> _submitMemberJoin({PairingData? qrData}) async {
    if (_joinBusy) return;
    final repo = ref.read(repoProvider);
    final devName = _userNameCtrl.text.trim();
    if (!isCustomDeviceName(devName) || devName.length < 2) {
      if (mounted) {
        showSnack(context, 'يرجى إدخال اسم العضو الصريح أولاً للانضمام إلى المنشأة',
            error: true);
      }
      return;
    }

    String tokenOrPin = CloudJoin.normalizeInviteCode(_joinPinCtrl.text);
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

    if (tokenOrPin.isEmpty) {
      if (mounted) {
        showSnack(context, 'أدخل رمز الدعوة (6 أرقام) أو امسح باركود QR أولاً',
            error: true);
      }
      return;
    }

    setState(() => _joinBusy = true);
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
        setState(() => _joinBusy = false);
        showSnack(context, e.message, error: true);
      }
      return;
    } catch (e) {
      Sfx.error();
      if (mounted) {
        setState(() => _joinBusy = false);
        showSnack(context, context.l10n.isEn ? 'Failed to verify invite code: $e' : 'تعذّر التحقق من رمز الدعوة: $e', error: true);
      }
      return;
    }

    final pendingCount = await repo.pendingSyncOperationsCount();
    if (!mounted) return;
    setState(() => _joinBusy = false);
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
            child: Text(ctx.tr('أوافق — حذف بياناتي والانضمام', 'Agree — Erase My Data & Join')),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() => _joinBusy = true);
    Sfx.click();
    try {
      await CloudJoin.prepareJoiningMemberForRequest(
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
      ProviderContainer? container;
      try {
        container = ProviderScope.containerOf(context, listen: false);
      } catch (_) {}
      final nav = Navigator.of(context);
      nav.pop(); // إغلاق نافذة الحساب قبل فتح شاشة انتظار موافقة المدير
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
      if (container != null) {
        container.invalidate(workspaceModeProvider);
        container.invalidate(isOwnerProvider);
        container.invalidate(canManageGroupProvider);
        container.invalidate(currentUserProvider);
        container.read(refreshProvider.notifier).state++;
      } else if (mounted) {
        ref.invalidate(workspaceModeProvider);
        ref.invalidate(isOwnerProvider);
        ref.invalidate(canManageGroupProvider);
        ref.invalidate(currentUserProvider);
        bump(ref);
      }
    } on CloudJoinException catch (e) {
      Sfx.error();
      if (mounted) showSnack(context, e.message, error: true);
    } catch (e) {
      Sfx.error();
      if (mounted) showSnack(context, context.l10n.isEn ? 'Failed to send join request: $e' : 'تعذّر إرسال طلب الانضمام: $e', error: true);
    } finally {
      if (mounted) setState(() => _joinBusy = false);
    }
  }

  Future<void> _scanQrToJoin() async {
    final data = await scanQrPair(context);
    if (data == null || !mounted) return;
    if (!data.isCloud || data.tok.trim().isEmpty) {
      showSnack(context, 'رمز QR غير صالح — تأكد أنه رمز دعوة سحابية.',
          error: true);
      return;
    }
    await _submitMemberJoin(qrData: data);
  }

  Future<void> _pickAndSetLogo() async {
    final isOwner = await ref.read(repoProvider).isWorkspaceOwner();
    if (!isOwner) {
      if (mounted) {
        showSnack(context, 'تعديل الشعار متاح لمالك المنشأة فقط', error: true);
      }
      return;
    }
    setState(() => _logoBusy = true);
    try {
      final picked = await ImagePicker().pickImage(
        source: ImageSource.gallery,
        maxWidth: 512,
        maxHeight: 512,
        imageQuality: 90,
      );
      if (picked == null) return;
      final rawBytes = await picked.readAsBytes();
      final b64 = await MediaPaths.encodeCompactOrgLogoBase64(rawBytes);
      if (b64.isEmpty || b64.length > MediaPaths.kMaxSyncedOrgLogoBase64Chars) {
        if (mounted) {
          showSnack(context, 'تعذّر ضغط الشعار للحجم الآمن — اختر صورة أخرى',
              error: true);
        }
        return;
      }
      final repo = ref.read(repoProvider);
      await repo.setSyncedSetting('org.icon.b64', b64);
      await repo.ensureOrgLogoFileMaterialized();
      if (!mounted) return;
      ref.invalidate(drawerPhotoProvider);
      ref.invalidate(settingsProvider);
      bump(ref);
      Sfx.pop();
      showSnack(context, '✅ تم تحديث الشعار بنجاح');
    } catch (e) {
      if (mounted) showSnack(context, context.l10n.isEn ? 'Failed to upload logo: $e' : 'تعذّر رفع الشعار: $e', error: true);
    } finally {
      if (mounted) setState(() => _logoBusy = false);
    }
  }

  Future<void> _removeLogo() async {
    final isOwner = await ref.read(repoProvider).isWorkspaceOwner();
    if (!isOwner) return;
    setState(() => _logoBusy = true);
    try {
      final repo = ref.read(repoProvider);
      await repo.setSyncedSetting('org.icon.b64', '');
      await repo.setSetting('logo', '');
      if (!mounted) return;
      ref.invalidate(drawerPhotoProvider);
      ref.invalidate(settingsProvider);
      bump(ref);
      Sfx.pop();
      showSnack(context, 'تم حذف الشعار');
    } catch (e) {
      if (mounted) showSnack(context, context.l10n.isEn ? 'Failed to delete logo: $e' : 'تعذّر حذف الشعار: $e', error: true);
    } finally {
      if (mounted) setState(() => _logoBusy = false);
    }
  }

  Future<void> _saveProfile() async {
    final repo = ref.read(repoProvider);
    final isOwner = await repo.isWorkspaceOwner();

    setState(() => _saving = true);
    Sfx.tap();
    try {
      final newName = _userNameCtrl.text.trim();
      if (newName.isNotEmpty) {
        await repo.renameSelfDevice(newName);
        try {
          await ref.read(syncEngineProvider).broadcastRosterChange();
        } catch (_) {}
      }

      if (isOwner) {
        final phoneVal = _phoneCtrl.text.trim();
        final st = await repo.settings();
        final url = effectiveBackendUrl(st['cloudBackendUrl']);
        var lockedEmail =
            (st['account.email'] ?? st['email'] ?? _linkedEmail).trim();
        final manualEmail = _emailCtrl.text.trim().toLowerCase();
        if (lockedEmail.isEmpty && manualEmail.isNotEmpty) {
          if (mounted) {
            setState(() => _saving = false);
            showSnack(
              context,
              'لربط بريد إلكتروني وتحويل الحساب إلى وضع سحابي، استخدم تسجيل الدخول الرسمي وتوثيق الحساب بدلاً من الكتابة اليدوية.',
              error: true,
            );
          }
          return;
        }

        await repo.setSyncedSetting('phone', phoneVal);
        await repo.setSyncedSetting('whatsapp', phoneVal);
        await repo.setSyncedSetting('businessName', _bizNameCtrl.text.trim());
        // نشاط المنشأة لا يُعدَّل من الملف الشخصي: يُحفظ عند إنشاء الحساب
        // لأول مرة ويظل ثابتاً للعرض فقط (حقل readOnly)، فلا نعيد حفظه هنا.
        await repo.setSyncedSetting('address', _addressCtrl.text.trim());
        if ((st['defaultCurrency'] ?? '').trim().isEmpty) {
          await repo.setSetting('defaultCurrency', 'YER');
        }
        if (lockedEmail.isNotEmpty) {
          await repo.checkAndAutoPromoteManager();
          await repo.ensureSelfPermissionRow(roleCode: 'admin');
        }
        if (url.isNotEmpty) {
          final isComplete =
              await AccountWorkspace.isMandatoryRegistrationComplete(repo);
          if (isComplete) {
            await repo.setSetting('cloudWorkspaceProvisioned', '1');
            unawaited(() async {
              try {
                if (lockedEmail.isNotEmpty) {
                  final activeWs = await repo.activeWorkspaceId();
                  await AccountWorkspace.bind(
                    backendUrl: url,
                    uid: 'email:${AccountWorkspace.emailToKey(lockedEmail)}',
                    workspaceId: activeWs,
                    email: lockedEmail,
                    phone: phoneVal,
                  );
                }
                await AccountWorkspace.syncWorkspaceMetaToCloud(
                  repo,
                  backendUrl: url,
                );
                await provisionCloudAfterSignIn(repo, ref, url);
              } catch (_) {}
            }());
          }
        }
        ref.invalidate(googleLinkedProvider);
        ref.invalidate(settingsProvider);
        ref.invalidate(workspaceModeProvider);
      }

      if (!mounted) return;
      bump(ref);
      Sfx.success();
      Navigator.pop(context);
      showSnack(context, 'تم حفظ التعديلات بنجاح ✅');
    } catch (e) {
      if (mounted) {
        setState(() => _saving = false);
        showSnack(context, context.l10n.isEn ? 'Failed to save changes: $e' : 'تعذّر حفظ التعديلات: $e', error: true);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final photo = ref.watch(drawerPhotoProvider).valueOrNull ?? '';
    final wsMode = ref.watch(workspaceModeProvider).valueOrNull ?? 'standalone';
    final isOwnerAsync = ref.watch(isOwnerProvider).valueOrNull;
    final isOwner = (wsMode == 'member') ? false : (isOwnerAsync ?? true);
    final googleLinked =
        (ref.watch(googleLinkedProvider).valueOrNull ?? false) ||
            _linkedEmail.isNotEmpty;
    final st = ref.watch(settingsProvider).valueOrNull ?? const {};
    final isIndividual = isLocalStandaloneAccountType(st[Repo.accountModeKey]);
    final canManageGroup =
        ref.watch(canManageGroupProvider).valueOrNull ?? isOwner;
    final canDirectLogout = isOwner || isIndividual || canManageGroup;
    final isDark = Theme.of(context).brightness == Brightness.dark;

    final Widget fallback = Image.asset(
      'assets/images/logo.png',
      width: 72,
      height: 72,
      fit: BoxFit.cover,
      errorBuilder: (_, __, ___) => const Icon(
        Icons.person,
        color: Color(0xFF1E293B),
        size: 34,
      ),
    );
    // (PR-8) صورة شخصية حادة: كاش بكثافة البكسل الفيزيائية + جودة عالية.
    final faceCacheWidth = crispCacheWidth(context, 72);
    final Widget face = photo.startsWith('http')
        ? Image.network(
            photo,
            width: 72,
            height: 72,
            fit: BoxFit.cover,
            cacheWidth: faceCacheWidth,
            filterQuality: FilterQuality.high,
            errorBuilder: (_, __, ___) => fallback,
          )
        : (photo.isNotEmpty
            ? Image.file(
                File(photo),
                width: 72,
                height: 72,
                fit: BoxFit.cover,
                cacheWidth: faceCacheWidth,
                filterQuality: FilterQuality.high,
                errorBuilder: (_, __, ___) => fallback,
              )
            : fallback);

    return Dialog.fullscreen(
      child: Scaffold(
        appBar: AppBar(
          leading: IconButton(
            icon: const Icon(Icons.close_rounded),
            onPressed: _saving ? null : () => Navigator.pop(context),
          ),
          title: Text(
            context.tr('الملف الشخصي والمنشأة', 'Profile & Workspace'),
            style: const TextStyle(fontSize: 16.5, fontWeight: FontWeight.w800),
          ),
        ),
        body: SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 640),
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // ══════════ 1) بطاقة حساب Google الموحّدة (لغير الأعضاء فقط) ══════════
                    if (wsMode != 'member')
                      Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: googleLinked
                      ? (isDark
                          ? const Color(0xFF064E3B).withValues(alpha: .45)
                          : const Color(0xFFECFDF5))
                      : (isDark
                          ? const Color(0xFF1E293B)
                          : const Color(0xFFF0F9FF)),
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(
                    color: googleLinked
                        ? const Color(0xFF10B981).withValues(alpha: .5)
                        : const Color(0xFF0284C7).withValues(alpha: .35),
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Icon(
                          googleLinked
                              ? Icons.verified_user_rounded
                              : Icons.cloud_sync_rounded,
                          color: googleLinked
                              ? const Color(0xFF059669)
                              : const Color(0xFF0284C7),
                          size: 22,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                  googleLinked
                                      ? context.tr('متصل بحساب سحابي معتمد (المزامنة السحابية مفعّلة)', 'Connected to a verified cloud account (Cloud Sync active)')
                                      : context.tr('الاستخدام المحلي المستقل — التحويل لحساب سحابي', 'Local standalone mode — switch to cloud account'),
                                  style: const TextStyle(
                                    fontWeight: FontWeight.w800,
                                    fontSize: 13,
                                  ),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  googleLinked
                                      ? (_linkedEmail.isNotEmpty
                                          ? _linkedEmail
                                          : _emailCtrl.text)
                                      : context.tr('لا يُستخدم حساب Google داخل الوضع المستقل. للتحويل إلى حساب غير محلي (سحابي)، انتقل إلى صفحة تسجيل الدخول الأساسية أو إنشاء حساب جديد.', 'Google account is not used in standalone mode. To switch to a cloud account, open the main Sign In screen or Create New Account.'),
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    color: AppColors.text2Of(context),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                      if (!googleLinked) ...[
                        const SizedBox(height: 10),
                        Row(
                          children: [
                            Expanded(
                              child: FilledButton.icon(
                                style: FilledButton.styleFrom(
                                  backgroundColor: const Color(0xFF0284C7),
                                  foregroundColor: Colors.white,
                                  padding:
                                      const EdgeInsets.symmetric(vertical: 10),
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(10),
                                  ),
                                ),
                                onPressed: _openMainLoginScreen,
                                icon: const Icon(Icons.login_rounded, size: 18),
                                label: Text(
                                  context.tr('صفحة تسجيل الدخول', 'Sign In Screen'),
                                  style: const TextStyle(
                                    fontWeight: FontWeight.w800,
                                    fontSize: 12.5,
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: OutlinedButton.icon(
                                style: OutlinedButton.styleFrom(
                                  padding:
                                      const EdgeInsets.symmetric(vertical: 10),
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(10),
                                  ),
                                ),
                                onPressed: _openCreateCloudAccountScreen,
                                icon: const Icon(
                                    Icons.add_business_rounded,
                                    size: 18),
                                label: Text(
                                  context.tr('إنشاء حساب جديد', 'Create New Account'),
                                  style: const TextStyle(
                                    fontWeight: FontWeight.w800,
                                    fontSize: 12.5,
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ],
                  ),
                ),

              // ══════════ 2) حالة دور الجهاز (المالك/المدير، العضو، أو الانضمام لمجموعة) ══════════
              if ((isOwner || wsMode == 'host') && googleLinked) ...[
                const SizedBox(height: 10),
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: const Color(0xFF059669).withValues(alpha: .1),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(
                      color: const Color(0xFF059669).withValues(alpha: .35),
                    ),
                  ),
                  child: Row(
                    children: [
                      const Icon(Icons.admin_panel_settings_rounded,
                          color: const Color(0xFF059669), size: 20),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          context.tr('هذا الجهاز هو جهاز إدارة المنشأة الرئيسي ويزامن لحظياً.', 'This device is the main workspace manager and syncs live.'),
                          style: const TextStyle(
                              fontSize: 11.5, fontWeight: FontWeight.w700),
                        ),
                      ),
                    ],
                  ),
                ),
              ] else if (wsMode == 'member') ...[
                const SizedBox(height: 10),
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: const Color(0xFF7C3AED).withValues(alpha: .1),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(
                      color: const Color(0xFF7C3AED).withValues(alpha: .35),
                    ),
                  ),
                  child: Row(
                    children: [
                      const Icon(Icons.groups_rounded,
                          color: const Color(0xFF7C3AED), size: 20),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          context.tr('هذا الجهاز مرتبط كعضو فعّال في مجموعة المنشأة ويزامن لحظياً.', 'This device is linked as an active group member and syncs live.'),
                          style: const TextStyle(
                              fontSize: 11.5, fontWeight: FontWeight.w700),
                        ),
                      ),
                    ],
                  ),
                ),
              ] else if (!googleLinked) ...[
                const SizedBox(height: 10),
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: isDark
                        ? const Color(0xFF1E293B).withValues(alpha: .6)
                        : const Color(0xFFF8FAFC),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                      color: isDark
                          ? const Color(0xFF334155)
                          : const Color(0xFFE2E8F0),
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      InkWell(
                        borderRadius: BorderRadius.circular(8),
                        onTap: () =>
                            setState(() => _showJoinInput = !_showJoinInput),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                              vertical: 4, horizontal: 4),
                          child: Row(
                            children: [
                              const Icon(Icons.group_add_rounded,
                                  color: Color(0xFF7C3AED), size: 20),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  context.tr('ربط هذا الجهاز كعضو في مجموعة (رمز أو QR)', 'Link this device as a group member (PIN or QR)'),
                                  style: const TextStyle(
                                    fontWeight: FontWeight.w800,
                                    fontSize: 12.5,
                                  ),
                                ),
                              ),
                              Icon(
                                _showJoinInput
                                    ? Icons.expand_less_rounded
                                    : Icons.expand_more_rounded,
                                size: 20,
                              ),
                            ],
                          ),
                        ),
                      ),
                      if (_showJoinInput) ...[
                        const SizedBox(height: 8),
                        Text(
                          context.tr('أدخل رمز الدعوة المكون من 6 أرقام من جهاز المدير أو امسح باركود QR:', 'Enter the 6-digit invite code from the manager or scan the QR code:'),
                          style: const TextStyle(fontSize: 11.5),
                        ),
                        const SizedBox(height: 8),
                        Row(
                          children: [
                            Expanded(
                              child: TextField(
                                controller: _joinPinCtrl,
                                keyboardType: TextInputType.number,
                                textAlign: TextAlign.center,
                                maxLength: 14,
                                inputFormatters: [
                                  FilteringTextInputFormatter.allow(
                                    RegExp(
                                        r'[0-9\u0660-\u0669\u06F0-\u06F9A-Za-z\-\s]'),
                                  ),
                                ],
                                decoration: InputDecoration(
                                  hintText: context.tr('رمز 6 أرقام', '6-digit code'),
                                  counterText: '',
                                  isDense: true,
                                  border: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(10),
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            IconButton.filledTonal(
                              tooltip: context.tr('مسح باركود QR', 'Scan QR Code'),
                              onPressed: _joinBusy ? null : _scanQrToJoin,
                              icon: const Icon(Icons.qr_code_scanner_rounded),
                            ),
                            const SizedBox(width: 6),
                            FilledButton(
                              onPressed: _joinBusy
                                  ? null
                                  : () => _submitMemberJoin(),
                              child: _joinBusy
                                  ? const SizedBox(
                                      width: 16,
                                      height: 16,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                        color: Colors.white,
                                      ),
                                    )
                                  : Text(context.tr('انضمام', 'Join')),
                            ),
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
              ],

              const SizedBox(height: 14),
              // ══════════ 3) الشعار والأيقونة وبيانات المنشأة ══════════
              Center(
                child: Stack(
                  alignment: Alignment.center,
                  children: [
                    Container(
                      width: 72,
                      height: 72,
                      decoration: BoxDecoration(
                        color: AppColors.primary,
                        shape: BoxShape.circle,
                        boxShadow: [
                          BoxShadow(
                            color: AppColors.primary.withValues(alpha: .28),
                            blurRadius: 10,
                            offset: const Offset(0, 3),
                          ),
                        ],
                      ),
                      child: ClipOval(child: face),
                    ),
                    if (_logoBusy)
                      const Positioned.fill(
                        child: Center(
                          child: CircularProgressIndicator(color: Colors.white),
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 6),
              if (isOwner)
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    TextButton.icon(
                      onPressed: _logoBusy ? null : _pickAndSetLogo,
                      icon: const Icon(Icons.photo_camera_outlined, size: 17),
                      label:
                          Text(photo.isNotEmpty ? context.tr('تغيير الشعار', 'Change Logo') : context.tr('رفع الشعار', 'Upload Logo')),
                    ),
                    if (photo.isNotEmpty) ...[
                      const SizedBox(width: 8),
                      TextButton.icon(
                        onPressed: _logoBusy ? null : _removeLogo,
                        icon: const Icon(Icons.delete_outline,
                            size: 17, color: Colors.red),
                        label: Text(context.tr('حذف', 'Delete'),
                            style: const TextStyle(color: Colors.red)),
                      ),
                    ],
                  ],
                )
              else
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: Text(
                    context.tr('بيانات وشعار المنشأة تُدار من جهاز مدير النظام', 'Workspace details and logo are managed from the system admin device'),
                    style: const TextStyle(fontSize: 11.5, color: Colors.grey),
                    textAlign: TextAlign.center,
                  ),
                ),
              const SizedBox(height: 10),
              // الحقول (تم قفل تعديل البريد الإلكتروني برمجياً — الملاحظة 3)
              _field(
                controller: _userNameCtrl,
                label: context.tr('اسم المستخدم / هذا الجهاز', 'User Name / This Device'),
                icon: Icons.person_outline,
                enabled: true,
              ),
              const SizedBox(height: 10),
              _field(
                controller: _emailCtrl,
                label: context.tr('البريد الإلكتروني', 'Email'),
                icon: Icons.alternate_email,
                keyboard: TextInputType.emailAddress,
                enabled: isOwner && !googleLinked,
              ),
              const SizedBox(height: 10),
              _field(
                controller: _phoneCtrl,
                label: context.tr('رقم الهاتف / واتساب', 'Phone / WhatsApp'),
                icon: Icons.phone_outlined,
                keyboard: TextInputType.phone,
                enabled: isOwner,
              ),
              const SizedBox(height: 10),
              _field(
                controller: _bizNameCtrl,
                label: context.tr('اسم المنشأة / المتجر', 'Workspace / Store Name'),
                icon: Icons.business_outlined,
                enabled: isOwner,
              ),
              const SizedBox(height: 10),
              _field(
                controller: _bizActivityCtrl,
                label: context.tr('نشاط المنشأة', 'Business Activity'),
                icon: Icons.storefront_outlined,
                // نشاط المنشأة يُحدد عند إنشاء الحساب لأول مرة ويُحفظ كما هو —
                // للعرض فقط وغير قابل للتعديل بعد بدء العمل لتجنب الأخطاء.
                readOnly: true,
              ),
              const SizedBox(height: 10),
              _field(
                controller: _addressCtrl,
                label: context.tr('العنوان الجغرافي', 'Address'),
                icon: Icons.location_on_outlined,
                maxLines: 2,
                enabled: isOwner,
              ),
                    const SizedBox(height: 16),
                  ],
                ),
              ),
            ),
          ),
        ),
        bottomNavigationBar: SafeArea(
          child: Container(
            padding: const EdgeInsets.fromLTRB(20, 12, 20, 14),
            decoration: BoxDecoration(
              color: AppColors.surfaceOf(context),
              border: Border(
                top: BorderSide(color: AppColors.borderOf(context)),
              ),
            ),
            child: Row(
              children: [
                TextButton.icon(
                  style: TextButton.styleFrom(
                    foregroundColor: AppColors.dangerOf(context),
                  ),
                  onPressed: () {
                    final future = showSecuredLogout(ref);
                    Navigator.pop(context);
                    unawaited(future);
                  },
                  icon: Icon(
                    canDirectLogout
                        ? Icons.logout_rounded
                        : Icons.exit_to_app_rounded,
                    size: 18,
                  ),
                  label: Text(
                    canDirectLogout ? context.tr('تسجيل الخروج', 'Sign Out') : context.tr('طلب الخروج', 'Request Leave'),
                    style: const TextStyle(fontWeight: FontWeight.w800),
                  ),
                ),
                const Spacer(),
                TextButton(
                  onPressed: _saving ? null : () => Navigator.pop(context),
                  child: Text(context.tr('إلغاء', 'Cancel')),
                ),
                const SizedBox(width: 8),
                FilledButton.icon(
                  onPressed: _saving ? null : _saveProfile,
                  icon: _saving
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: Colors.white,
                          ),
                        )
                      : const Icon(Icons.check, size: 18),
                  label: Text(
                    context.tr('حفظ التعديلات', 'Save Changes'),
                    style: const TextStyle(fontWeight: FontWeight.w800),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _field({
    required TextEditingController controller,
    required String label,
    required IconData icon,
    TextInputType? keyboard,
    int maxLines = 1,
    bool enabled = true,
    bool readOnly = false,
  }) {
    return TextField(
      controller: controller,
      keyboardType: keyboard,
      maxLines: maxLines,
      enabled: enabled,
      readOnly: readOnly,
      decoration: InputDecoration(
        labelText: label,
        prefixIcon: Icon(icon, size: 20),
        isDense: true,
        filled: !enabled,
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(AppRadius.field),
        ),
      ),
    );
  }
}

