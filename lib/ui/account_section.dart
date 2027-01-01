// قسم «حساب المؤسسة (Google)» في الإعدادات — الهوية الدائمة للمؤسسة.
//
// للمدير/المستقل فقط: يعرض الحساب المربوط (البريد الإلكتروني) أو زر
// تسجيل الدخول. الربط يجعل مساحة العمل والترخيص يتبعان الحساب —
// فيستعيد المستخدم كل شيء على أي هاتف بمجرد تسجيل الدخول.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/providers.dart';
import '../data/repository.dart';
import '../data/sync/account_workspace.dart';
import '../data/sync/auto_backup.dart';
import '../data/sync/firebase_auth_service.dart';
import '../data/sync/cloud_join.dart';
import '../data/sync/subscription_guard.dart';
import 'profile_dialog.dart';
import 'widgets.dart';
import '../core/l10n.dart';

class AccountSection extends ConsumerStatefulWidget {
  const AccountSection({super.key});

  @override
  ConsumerState<AccountSection> createState() => _AccountSectionState();
}

class _AccountSectionState extends ConsumerState<AccountSection> {
  String _email = '';
  bool _loaded = false;
  bool? _emailVerified;
  bool _verifying = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final repo = ref.read(repoProvider);
    final email = await FirebaseAuthRest.savedEmail(repo);
    bool? verified;
    if (email.isNotEmpty && FirebaseAuthRest.hasAccountSession) {
      verified = await FirebaseAuthRest.fetchEmailVerified();
    }
    if (!mounted) return;
    setState(() {
      _email = email;
      _emailVerified = verified;
      _loaded = true;
    });
  }

  Future<void> _sendVerification() async {
    setState(() => _verifying = true);
    final ok = await FirebaseAuthRest.sendEmailVerification();
    if (!mounted) return;
    setState(() => _verifying = false);
    showSnack(
      context,
      ok
          ? context.tr(
              'تم إرسال رابط تأكيد البريد الإلكتروني — راجع صندوق الوارد.',
              'Verification link sent — please check your inbox.',
            )
          : context.tr(
              'تعذّر إرسال رابط التأكيد الآن. تحقق من الاتصال وحاول مجدداً.',
              'Could not send verification link right now. Check connection and retry.',
            ),
      error: !ok,
    );
  }

  Future<void> _refreshVerificationStatus() async {
    setState(() => _verifying = true);
    final verified = await FirebaseAuthRest.fetchEmailVerified();
    if (!mounted) return;
    setState(() {
      _emailVerified = verified;
      _verifying = false;
    });
    if (verified == true) {
      showSnack(
        context,
        context.tr(
          'تم تأكيد بريدك الإلكتروني بنجاح.',
          'Your email address is verified.',
        ),
      );
    } else if (verified == false) {
      showSnack(
        context,
        context.tr(
          'لم يُؤكَّد البريد بعد — اضغط على الرابط المرسل إلى بريدك ثم حدّث.',
          'Email is not verified yet — open the link sent to your inbox then refresh.',
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!_loaded) return const SizedBox.shrink();
    final linked = _email.isNotEmpty;
    final showVerifyBanner = linked && _emailVerified == false;
    return Card(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ListTile(
            leading: Icon(
              linked ? Icons.verified_user_outlined : Icons.account_circle_outlined,
              color: linked ? const Color(0xFF059669) : const Color(0xFF0284C7),
            ),
            title: Text(
              linked
                  ? context.tr('حساب Google المرتبط', 'Linked Google Account')
                  : context.tr('حساب Google والمنشأة', 'Google Account & Workspace'),
            ),
            subtitle: Text(
              linked
                  ? context.tr(
                      '$_email\nتتم إدارة الحساب والمزامنة وربط الأعضاء من أيقونة الحساب أعلى القائمة الجانبية.',
                      '$_email\nManage account, sync & member linking from the account icon at the top of the sidebar.',
                    )
                  : context.tr(
                      'لتسجيل الدخول بحساب Google أو الانضمام لمجموعة، انقر على أيقونة الحساب أعلى القائمة الجانبية.',
                      'To sign in with Google or join a group, tap the account icon at the top of the sidebar.',
                    ),
              style: const TextStyle(fontSize: 11.5, height: 1.5),
            ),
            isThreeLine: true,
            trailing: const Icon(Icons.open_in_new_rounded, size: 18),
            onTap: () async {
              await showAccountProfileDialog(context, ref);
              if (mounted) await _load();
            },
          ),
          if (showVerifyBanner)
            Container(
              width: double.infinity,
              margin: const EdgeInsets.fromLTRB(12, 0, 12, 12),
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: const Color(0xFFF59E0B).withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: const Color(0xFFF59E0B).withValues(alpha: 0.35),
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const Icon(
                        Icons.mark_email_unread_outlined,
                        size: 16,
                        color: Color(0xFFB45309),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          context.tr(
                            'البريد الإلكتروني غير مؤكد بعد (لا يوقف عملك).',
                            'Email not verified yet (does not block your work).',
                          ),
                          style: const TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w700,
                            color: Color(0xFFB45309),
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: OutlinedButton(
                          onPressed: _verifying ? null : _sendVerification,
                          child: Text(
                            context.tr('إرسال رابط التأكيد', 'Send Link'),
                            style: const TextStyle(fontSize: 11.5),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: TextButton(
                          onPressed: _verifying ? null : _refreshVerificationStatus,
                          child: Text(
                            context.tr('تحديث الحالة', 'Refresh'),
                            style: const TextStyle(fontSize: 11.5),
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}


/// (قانون 2026-09-19) تهيئة سحابية بعد تسجيل Google — مشتركة بين قسم
/// الحساب في الإعدادات وشاشة الترحيب حتى يسجّل المسارَان سواءً تماماً.
/// يُحظر إنشاء عقدة `/workspaces/{ws}` في السحابة إلا بعد استكمال كافة الحقول الإلزامية.
Future<void> provisionCloudAfterSignIn(
  Repo repo,
  WidgetRef ref,
  String url, {
  bool isExistingWorkspaceRestore = false,
}) async {
  if (url.isEmpty) return;
  ProviderContainer? container;
  try {
    container = ProviderScope.containerOf(ref.context, listen: false);
  } catch (_) {}
  try {
    final isReady = await SubscriptionGuard.isWorkspaceCloudReady(repo);
    if (!isReady) {
      return;
    }
    final ws = await repo.activeWorkspaceId();
    final mode = await repo.workspaceMode();
    if (mode != 'member') {
      await CloudJoin.ensureOwnerMembership(repo,
          backendUrl: url, workspaceId: ws);
      await SubscriptionGuard.ensureTrialStarted(repo,
          backendUrl: url, workspaceId: ws);
      await AccountWorkspace.syncWorkspaceMetaToCloud(repo, backendUrl: url);
    }
    if (container != null) {
      container.invalidate(subscriptionProvider);
    } else if (ref.context.mounted) {
      ref.invalidate(subscriptionProvider);
    }
  } catch (_) {
    // خلفية صامتة.
  }
  // ══ الجلب التلقائي الكامل قبل أي نسخة صامتة ══
  // تُعاد تهيئة محرك المزامنة بالجلسة الجديدة وتُجلب كل بيانات المؤسسة
  // أولاً قبل أخذ نسخة صامتة، لمنع رفع لقطة فارغة على منشأة مستعادة.
  try {
    final isReady = await SubscriptionGuard.isWorkspaceCloudReady(repo);
    if (!isReady) return;
    if (container == null && !ref.context.mounted) return;
    final engine = container != null
        ? container.read(syncEngineProvider)
        : ref.read(syncEngineProvider);
    engine.stop();
    await engine.start();
    if (container != null) {
      container.invalidate(workspaceModeProvider);
    } else if (ref.context.mounted) {
      ref.invalidate(workspaceModeProvider);
    }
    await engine
        .forceSyncNow()
        .timeout(const Duration(seconds: 12), onTimeout: () {});
    if (!isExistingWorkspaceRestore ||
        await AutoBackupService.silentBackupDue(repo)) {
      await AutoBackupService.silentWorkspaceBackup(repo, force: false);
    }
  } catch (_) {
    // خلفية صامتة — الدورة الدورية تكمل لاحقاً.
  }
}
