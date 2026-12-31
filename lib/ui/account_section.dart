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
import '../core/l10n.dart';

class AccountSection extends ConsumerStatefulWidget {
  const AccountSection({super.key});

  @override
  ConsumerState<AccountSection> createState() => _AccountSectionState();
}

class _AccountSectionState extends ConsumerState<AccountSection> {
  String _email = '';
  bool _loaded = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final repo = ref.read(repoProvider);
    final email = await FirebaseAuthRest.savedEmail(repo);
    if (!mounted) return;
    setState(() {
      _email = email;
      _loaded = true;
    });
  }

  @override
  Widget build(BuildContext context) {
    if (!_loaded) return const SizedBox.shrink();
    final linked = _email.isNotEmpty;
    return Card(
      child: ListTile(
        leading: Icon(
          linked ? Icons.verified_user_outlined : Icons.account_circle_outlined,
          color: linked ? const Color(0xFF059669) : const Color(0xFF0284C7),
        ),
        title: Text(linked ? context.tr('حساب Google المرتبط', 'Linked Google Account') : context.tr('حساب Google والمنشأة', 'Google Account & Workspace')),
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
