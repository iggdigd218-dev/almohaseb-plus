// (3.70 — المرحلة 5) مسار تسجيل الخروج المؤمَّن:
//
//  • المدير/الوكيل/الحساب الفردي: تحقق أمان الجهاز (بصمة/قفل شاشة عند
//    توفرها) ⇒ تعيين أحد الأعضاء «وكيلاً» عند وجود أعضاء ⇒ خروج.
//    النظام ومزامنة باقي الأجهزة تستمر بشكل طبيعي أثناء الغياب (المحرك
//    لا يتوقف وجلسة السحابة المجهولة تبقى)، وتُستعاد الحساب والصلاحيات
//    فوراً بمجرد إدخال البريد وكلمة المرور.
//  • الموظف/العضو: الخروج الفوري محجوب — الضغط على الزر يتحول إلى طلب
//    موافقة يُرسل إلى المدير أو الوكيل عبر السحابة، ويبقى جهازه يعمل
//    حتى الاعتماد (أو يظهر له الرفض).
//
// كل واجهة تُفتح عبر سياق الملاحة العام بفحص mounted صريح — لا استخدام
// لسياق ميت بعد أي انتظار (use_build_context_synchronously نظيف).
import 'dart:async';
import 'dart:io' show SocketException;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:google_sign_in/google_sign_in.dart';

import '../core/cloud_config.dart';
import '../core/database.dart';
import '../core/diagnostic_logger.dart';
import '../core/factory_reset.dart';
import '../core/models.dart';
import '../core/security.dart';
import '../core/workspace_mode.dart';
import '../data/google_drive_service.dart';
import '../data/pos_cart.dart';
import '../data/providers.dart';
import '../data/repository.dart';
import '../data/sync/account_workspace.dart';
import '../data/sync/cloud_join.dart';
import '../data/sync/error_localization_mapper.dart';
import '../data/sync/firebase_auth_service.dart';
import '../data/sync/google_auth_service.dart';
import '../data/sync/logout_requests.dart';
import 'onboarding_screen.dart';
import 'widgets.dart';
import '../core/l10n.dart';

void _invalidateAfterLogout(WidgetRef ref, ProviderContainer? container) {
  if (container != null) {
    try {
      unawaited(container.read(posDraftProvider.notifier).resetForWorkspaceChange());
    } catch (_) {}
    try {
      container.invalidate(googleLinkedProvider);
      container.invalidate(currentUserProvider);
      container.invalidate(activeShiftOperatorProvider);
      container.invalidate(isVisitModeProvider);
      container.invalidate(visitModeUserProvider);
      container.invalidate(deviceUsersProvider);
      container.invalidate(activeShiftProvider);
      container.invalidate(shiftsHistoryProvider);
      container.invalidate(deviceRoleProvider);
      container.invalidate(effectivePermissionsProvider);
      container.invalidate(canManageGroupProvider);
      container.invalidate(settingsProvider);
      container.invalidate(drawerPhotoProvider);
      container.invalidate(isOwnerProvider);
      container.invalidate(workspaceModeProvider);
      container.invalidate(subscriptionProvider);
      container.read(refreshProvider.notifier).state++;
      return;
    } catch (_) {}
  }
  try {
    if (!ref.context.mounted) return;
    unawaited(ref.read(posDraftProvider.notifier).resetForWorkspaceChange());
    ref.invalidate(googleLinkedProvider);
    ref.invalidate(currentUserProvider);
    ref.invalidate(activeShiftOperatorProvider);
    ref.invalidate(isVisitModeProvider);
    ref.invalidate(visitModeUserProvider);
    ref.invalidate(deviceUsersProvider);
    ref.invalidate(activeShiftProvider);
    ref.invalidate(shiftsHistoryProvider);
    ref.invalidate(deviceRoleProvider);
    ref.invalidate(effectivePermissionsProvider);
    ref.invalidate(canManageGroupProvider);
    ref.invalidate(settingsProvider);
    ref.invalidate(drawerPhotoProvider);
    ref.invalidate(isOwnerProvider);
    ref.invalidate(workspaceModeProvider);
    ref.invalidate(subscriptionProvider);
    ref.read(refreshProvider.notifier).state++;
  } catch (_) {}
}

class _DeputyCandidate {
  final String label;
  final String subtitle;
  final String email;
  final int? userId;
  final String? deviceId;

  const _DeputyCandidate({
    required this.label,
    required this.subtitle,
    required this.email,
    this.userId,
    this.deviceId,
  });
}

/// نقطة الدخول الوحيدة لزر «تسجيل الخروج» في القائمة الجانبية.
Future<void> showSecuredLogout(WidgetRef ref) async {
  ProviderContainer? container;
  try {
    container = ProviderScope.containerOf(ref.context, listen: false);
  } catch (_) {}
  final repo = container != null
      ? container.read(repoProvider)
      : ref.read(repoProvider);
  if (repo.isVisitMode) {
    final c0 = rootNavigatorKey.currentContext;
    if (c0 != null && c0.mounted) {
      showSnack(
        c0,
        'أنت في وضع الزيارة للمعاينة فقط — اخرج من وضع الزيارة أولاً',
        error: true,
      );
    }
    return;
  }
  final st = await repo.settings();
  final wsMode = await repo.workspaceMode();
  final individual = isLocalStandaloneAccountType(st[Repo.accountModeKey]) ||
      (wsMode == 'standalone' &&
          (st['cloudWorkspaceProvisioned'] ?? '') != '1' &&
          (st[Repo.accountEmailKey] ?? '').trim().isEmpty);
  final email = (st[Repo.accountEmailKey] ?? '').trim().toLowerCase();
  final me = await repo.activeShiftOperatorUser();
  final isOwner = await repo.isWorkspaceOwner();
  final canManage = await repo.canManageGroup();
  if ((isOwner || individual) &&
      me != null &&
      me.role != UserRole.admin &&
      me.role != UserRole.agent) {
    final c0 = rootNavigatorKey.currentContext;
    if (c0 != null && c0.mounted) {
      showSnack(
        c0,
        'تسجيل الخروج محصور بالمدير أو الوكيل — سلّم الوردية للمدير أولاً',
        error: true,
      );
    }
    return;
  }
  final adminSide = individual ||
      me?.role == UserRole.admin ||
      me?.role == UserRole.agent ||
      ((isOwner || canManage) && me == null);
  if (adminSide) {
    await _adminLogout(
      ref,
      repo,
      container: container,
      individual: individual,
      isOwner: isOwner,
      me: me,
      email: email,
    );
  } else {
    await _employeeLogout(
      ref,
      repo,
      container: container,
      email: email,
      name: me?.name ?? '',
    );
  }
}

Future<void> _adminLogout(
  WidgetRef ref,
  Repo repo, {
  required ProviderContainer? container,
  required bool individual,
  required bool isOwner,
  AppUser? me,
  required String email,
}) async {
  // 1) التحقق من أمان الجهاز — البصمة/قفل الشاشة، أو كلمة المرور المحلية إن غابت البصمة.
  if (await Security.biometricsAvailable()) {
    final ok =
        await Security.authenticate(reason: (rootNavigatorKey.currentContext?.l10n.isEn ?? false) ? 'Security verification before sign out' : 'تحقق أمني قبل تسجيل الخروج');
    if (!ok) {
      final c0 = rootNavigatorKey.currentContext;
      if (c0 != null && c0.mounted) {
        showSnack(c0, 'أُلغي الخروج — لم ينجح التحقق الأمني', error: true);
      }
      return;
    }
  } else {
    final storedHashes = <String>[];
    try {
      final st = await repo.settings();
      for (final k in const ['password_hash', 'account.passwordHash']) {
        final h = (st[k] ?? '').trim();
        if (h.isNotEmpty) storedHashes.add(h);
      }
    } catch (_) {}
    if (me != null && me.password.trim().isNotEmpty) {
      storedHashes.add(me.password.trim());
    }
    final wsId = repo.requireWorkspaceId.trim();
    if (storedHashes.isNotEmpty || wsId.isNotEmpty) {
      final hasLocalWsPw = wsId.isNotEmpty &&
          (await AccountWorkspace.verifyLocalWorkspacePassword(wsId, '__probe__')) !=
              null;
      if (storedHashes.isNotEmpty || hasLocalWsPw) {
        final c0 = rootNavigatorKey.currentContext;
        if (c0 != null && c0.mounted) {
          final pwCtrl = TextEditingController();
          var err = '';
          final verified = await showDialog<bool>(
            context: c0,
            builder: (ctx) => StatefulBuilder(
              builder: (ctx, setDlgState) => AlertDialog(
                title: Text(ctx.tr('تأكيد تسجيل الخروج', 'Confirm Sign Out')),
                content: TextField(
                  controller: pwCtrl,
                  obscureText: true,
                  autofocus: true,
                  decoration: InputDecoration(
                    labelText: ctx.tr('أدخل كلمة مرور الحساب / المنشأة', 'Enter account / workspace password'),
                    errorText: err.isEmpty ? null : err,
                    border: const OutlineInputBorder(),
                  ),
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(ctx, false),
                    child: Text(ctx.tr('إلغاء', 'Cancel')),
                  ),
                  FilledButton(
                    onPressed: () async {
                      final entered = pwCtrl.text.trim();
                      var ok = false;
                      if (entered.isNotEmpty) {
                        for (final h in storedHashes) {
                          if (Security.verifySecret(entered, h)) {
                            ok = true;
                            break;
                          }
                        }
                        if (!ok &&
                            wsId.isNotEmpty &&
                            await AccountWorkspace.verifyLocalWorkspacePassword(
                                    wsId, entered) ==
                                true) {
                          ok = true;
                        }
                      }
                      if (!ctx.mounted) return;
                      if (ok) {
                        Navigator.pop(ctx, true);
                      } else {
                        setDlgState(() => err = ctx.tr('كلمة المرور غير صحيحة', 'Incorrect password'));
                      }
                    },
                    child: Text(ctx.tr('تأكيد', 'Confirm')),
                  ),
                ],
              ),
            ),
          );
          pwCtrl.dispose();
          if (verified != true) {
            if (c0.mounted) {
              showSnack(c0, 'أُلغي الخروج — لم ينجح التحقق الأمني', error: true);
            }
            return;
          }
        }
      }
    }
  }
  // 2) اشتراط وكيل: المدير/المالك فقط (الوكيل نفسه لا يحتاج وكيلاً،
  //    والفردي لا أعضاء لديه، وإذا وُجد وكيل نشط مسبقاً نتجاوز نافذة اختيار الوكيل).
  if (!individual && isOwner && me?.role != UserRole.agent) {
    try {
      final st = await repo.settings();
      final url = effectiveBackendUrl(st['cloudBackendUrl']);
      if (url.isNotEmpty) {
        await CloudJoin.reconcileRosterWithLocal(
          repo,
          backendUrl: url,
          workspaceId: repo.requireWorkspaceId,
        ).timeout(const Duration(seconds: 4));
      }
    } catch (_) {}

    List<AppUser> users = const [];
    List<Map<String, Object?>> devices = const [];
    try {
      users = await repo.users();
    } catch (_) {}
    try {
      devices = await repo.devices();
    } catch (_) {}
    final myDevId = repo.deviceId;
    final coOwnerIds = await repo.coOwnerDeviceIds();
    final candidates = <_DeputyCandidate>[];
    final seenUserIds = <int>{};
    final seenEmails = <String>{};
    var hasActiveDeputy = false;

    for (final d in devices) {
      final devId = '${d['id'] ?? ''}'.trim();
      final isDevOwner = ((d['is_owner'] ?? 0) as int) == 1 ||
          coOwnerIds.contains(devId);
      final isPaired = ((d['is_paired'] as int?) ?? 0) == 1;
      final isRevoked = '${d['revoked_at'] ?? ''}'.trim().isNotEmpty ||
          '${d['expelled_at'] ?? ''}'.trim().isNotEmpty;
      if (devId.isEmpty ||
          isDevOwner ||
          !isPaired ||
          isRevoked ||
          devId == myDevId) {
        continue;
      }
      final rawUid = d['user_id'];
      final dUid = rawUid is int ? rawUid : int.tryParse('${rawUid ?? ''}');
      final linkedUser = dUid != null
          ? users.where((u) => u.id == dUid).firstOrNull
          : null;
      if (linkedUser != null && !linkedUser.active) continue;
      if (linkedUser?.role == UserRole.admin) continue;
      final dRole =
          '${d['user_role'] ?? d['role'] ?? ''}'.trim().toLowerCase();
      if (dRole == 'admin' || dRole == 'owner') continue;
      if (linkedUser?.role == UserRole.agent ||
          dRole == 'agent' ||
          dRole == 'proxy') {
        hasActiveDeputy = true;
      }
      final uEmail = (linkedUser?.email ?? '').trim();
      if (uEmail.isNotEmpty && uEmail.toLowerCase() == email) continue;
      if (linkedUser?.id != null && seenUserIds.contains(linkedUser!.id)) {
        continue;
      }
      if (uEmail.isNotEmpty && seenEmails.contains(uEmail.toLowerCase())) {
        continue;
      }
      if (linkedUser?.id != null) seenUserIds.add(linkedUser!.id!);
      if (uEmail.isNotEmpty) seenEmails.add(uEmail.toLowerCase());
      final dName = '${d['name'] ?? ''}'.trim();
      final dUserName = '${d['user_name'] ?? ''}'.trim();
      final title = (linkedUser?.name ??
              (dUserName.isNotEmpty ? dUserName : dName))
          .trim();
      final sub = uEmail.isNotEmpty ? '$uEmail • $dName' : dName;
      candidates.add(_DeputyCandidate(
        label: title.isEmpty ? dName : title,
        subtitle: sub,
        email: uEmail,
        userId: linkedUser?.id ?? dUid,
        deviceId: devId,
      ));
    }

    if (!hasActiveDeputy) {
      hasActiveDeputy = users.any(
        (u) =>
            u.active &&
            u.role == UserRole.agent &&
            u.email.trim().toLowerCase() != email,
      );
    }

    if (!hasActiveDeputy && candidates.isNotEmpty) {
      final c1 = rootNavigatorKey.currentContext;
      if (c1 == null || !c1.mounted) return;
      final picked = await _pickDeputy(c1, candidates);
      if (picked == null) return; // تراجع عن الخروج.
      await repo.promoteToDeputy(
        picked.email,
        userId: picked.userId,
        deviceId: picked.deviceId,
      );
      try {
        final st = await repo.settings();
        final url = effectiveBackendUrl(st['cloudBackendUrl']);
        if (url.isNotEmpty) {
          final db = await repo.database;
          await CloudJoin.syncRoster(
            repo,
            db,
            backendUrl: url,
            workspaceId: repo.requireWorkspaceId,
          );
        }
      } catch (_) {}
    } else if (!hasActiveDeputy && candidates.isEmpty) {
      final c2 = rootNavigatorKey.currentContext;
      if (c2 == null || !c2.mounted) return;
      final go = await confirmDialog(
        c2,
        title: 'لا يوجد أعضاء للوكالة',
        message: 'لا يوجد عضو مسجَّل لتعيينه وكيلاً.\n'
            'النظام والمزامنة يستمران تلقائياً أثناء غيابك.\n\n'
            'هل تريد متابعة الخروج؟',
        confirmText: 'متابعة الخروج',
        danger: true,
      );
      if (go != true) return;
    }
  }
  // 3) التأكيد النهائي ثم التنفيذ.
  final c3 = rootNavigatorKey.currentContext;
  if (c3 == null || !c3.mounted) return;
  final ok = await confirmDialog(
    c3,
    title: 'تسجيل الخروج',
    message: 'هل تريد بالتأكيد تسجيل الخروج من الحساب؟',
    confirmText: 'خروج',
    danger: true,
  );
  if (ok != true) return;
  await _performSignOut(ref, repo, container: container);
}

Future<_DeputyCandidate?> _pickDeputy(
  BuildContext ctx,
  List<_DeputyCandidate> candidates,
) {
  return showDialog<_DeputyCandidate>(
    context: ctx,
    builder: (dctx) => AlertDialog(
      title: Text(dctx.tr('تعيين وكيل قبل الخروج', 'Assign Deputy Before Signing Out')),
      content: SizedBox(
        width: 340,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              dctx.tr(
                'اختر العضو الذي سيدير العمليات والأعضاء ويعتمد طلبات الخروج أثناء غيابك:',
                'Choose the member who will manage operations, staff, and approve leave requests while you are away:',
              ),
              style: const TextStyle(fontSize: 12.5, height: 1.6),
            ),
            const SizedBox(height: 8),
            Flexible(
              child: ListView(
                shrinkWrap: true,
                children: [
                  for (final u in candidates)
                    ListTile(
                      dense: true,
                      leading: const Icon(
                        Icons.radio_button_unchecked,
                        size: 20,
                      ),
                      title: Text(u.label,
                          style: const TextStyle(fontSize: 13)),
                      subtitle: Text(u.subtitle,
                          style: const TextStyle(fontSize: 11)),
                      onTap: () =>
                          Navigator.of(dctx).pop(u), // اختيار = تأكيد
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(dctx).pop(),
          child: Text(dctx.tr('إلغاء الخروج', 'Cancel Sign Out')),
        ),
      ],
    ),
  );
}

/// تنفيذ مسح الجلسة بالكامل (Complete Session Purge) وإغلاق قاعدة البيانات
/// وتصفير SharedPreferences والـ Providers وإعادة التوجيه الإجباري لشاشة البداية.
Future<void> performCompleteSessionPurge(
  WidgetRef ref,
  Repo repo, {
  ProviderContainer? container,
  String? redirectNotice,
}) async {
  // 0) إنهاء وضع الزيارة (إن وجد) وإيقاف محرك المزامنة النشط فوراً لمنع تسريب أي عمليات خلفية
  repo.exitVisitMode();
  try {
    final engine = container != null
        ? container.read(syncEngineProvider)
        : ref.read(syncEngineProvider);
    engine.stop();
  } catch (_) {}

  // حفظ المنشأة الحالية في السجل المحلي وأخذ نسخة احتياطية صامتة قبل إغلاقها (فقط للمدير/المالك وليس للعضو المنضم)
  String prevWs = '';
  bool wasMemberWorkspace = false;
  try {
    prevWs = repo.requireWorkspaceId.trim();
    final prevMode = await repo.workspaceMode();
    final wasOwner = await repo.isWorkspaceOwner();
    wasMemberWorkspace = prevMode == 'member' || !wasOwner;
    final stBefore = await repo.settings();
    final prevStore = (stBefore['businessName'] ?? '').trim();
    final prevEmail = (stBefore['account.email'] ?? stBefore['email'] ?? '')
        .trim()
        .toLowerCase();
    final isConfigured = !wasMemberWorkspace &&
        prevWs.isNotEmpty &&
        prevWs != 'default' &&
        prevStore.isNotEmpty &&
        prevStore != 'متجري' &&
        prevStore != 'منشأتي';
    if (wasMemberWorkspace && prevWs.isNotEmpty) {
      final url = effectiveBackendUrl(stBefore['cloudBackendUrl']);
      final myDevId = (repo.deviceId ?? '').trim();
      if (url.isNotEmpty && myDevId.isNotEmpty) {
        try {
          await CloudJoin.expelMemberCompletely(
            repo,
            backendUrl: url,
            workspaceId: prevWs,
            deviceId: myDevId,
          ).timeout(const Duration(seconds: 4));
        } catch (_) {}
      }
    } else if (isConfigured) {
      await AccountWorkspace.saveWorkspaceToLocalRegistry(
        WorkspaceInfo(
          workspaceId: prevWs,
          storeName: prevStore,
          businessActivity: (stBefore['businessActivity'] ?? '').trim(),
          defaultCurrency: (stBefore['defaultCurrency'] ?? 'YER').trim(),
          phone: (stBefore['phone'] ?? stBefore['whatsapp'] ?? '').trim(),
          ownerEmail: prevEmail,
          role: 'owner',
          isCurrent: false,
        ),
      );
      if (!repo.hasCustomDatabaseProvider) {
        try {
          await AppDatabase.instance.openForWorkspace(prevWs);
        } catch (_) {}
      }
      final backup = await repo.exportAll(withImages: false, localOnly: true);
      await FactoryReset.silentBackup(
        backup,
        fileName: FactoryReset.kBackupBeforeSwitch,
      );
    }
  } catch (_) {}

  // 1) إنهاء جلسة Google و Firebase Auth
  try {
    final db = await repo.database;
    await GoogleAuthService(db).signOut();
  } catch (_) {}
  try {
    await GoogleDriveService.instance.signOut();
  } catch (_) {}
  try {
    await GoogleSignIn().signOut();
  } catch (_) {}
  try {
    await FirebaseAuth.instance.signOut(repo);
  } catch (_) {}
  try {
    await FirebaseAuthRest.clearSession(repo);
  } catch (_) {}

  // عزل وتصفير بيانات المنشأة السابقة بفتح مساحة عمل فارغة جديدة للترحيب دون المساس بقاعدة المنشأة السابقة
  try {
    await repo.isolateForWorkspaceSwitch(resetOnboarding: true);
  } catch (_) {}

  // إذا كان الحساب عضواً منضماً (وليس مالك المنشأة)، نحذف قاعدة بيانات المنشأة المنضم إليها ونزيلها من الدخول السريع نهائياً
  if (wasMemberWorkspace && prevWs.isNotEmpty) {
    try {
      await AccountWorkspace.removeWorkspaceFromLocalRegistry(
        prevWs,
        deleteDbFile: true,
      );
    } catch (_) {}
  }

  // مسح صريح وشامل للبريد وبيانات المنشأة من إعدادات المساحة المؤقتة الجديدة
  try {
    final freshDb = await repo.database;
    for (final k in const [
      'account.email',
      'email',
      'user.email',
      'company.email',
      'drive.backup_email',
      'account.photoPath',
      'account.name',
      'account.uid',
      'businessName',
      'businessActivity',
      'phone',
      'whatsapp',
      'has_completed_onboarding',
      'onboardingCompleted',
      'cloudWorkspaceProvisioned',
      FirebaseAuthRest.lastOwnerEmailKey,
      FirebaseAuthRest.lastOwnerUidKey,
    ]) {
      try {
        await repo.setSetting(
          k,
          (k == 'has_completed_onboarding' || k == 'onboardingCompleted')
              ? '0'
              : '',
        );
      } catch (_) {}
    }
    try {
      await freshDb.delete('google_auth');
    } catch (_) {}
    try {
      await freshDb.update(
        'users',
        {'email': ''},
        where: 'is_owner = 1 OR id = 1',
      );
    } catch (_) {}
    try {
      await freshDb.update(
        'workspaces',
        {'owner_email': '', 'owner_google_id': ''},
      );
    } catch (_) {}
  } catch (_) {}

  // 2) إغلاق اتصال SQLite المؤقت
  try {
    await DatabaseHelper.instance.close();
  } catch (_) {}

  // 3) تصفير ومسح بيانات الجلسة النشطة من SharedPreferences مع الاحتفاظ بقائمة المنشآت المحفوظة على الجهاز
  try {
    await FirebaseAuthRest.purgeAllSessionPrefs(clearWorkspacesList: false);
  } catch (_) {}

  // 4) تصفير كتل الحالة (State Management / Providers) لتعود للحالة الابتدائية
  _invalidateAfterLogout(ref, container);

  // 5) إعادة التوجيه الإجباري إلى شاشة البداية (WelcomeScreen / OnboardingScreen)
  //    باستخدام Navigator.pushAndRemoveUntil لمنع الرجوع للشاشات السابقة بزر الخلف.
  final navState = rootNavigatorKey.currentState;
  if (navState != null && navState.mounted) {
    navState.pushAndRemoveUntil(
      MaterialPageRoute(
        builder: (_) => OnboardingScreen(initialNotice: redirectNotice),
      ),
      (route) => false,
    );
  } else if (ref.context.mounted) {
    Navigator.of(ref.context, rootNavigator: true).pushAndRemoveUntil(
      MaterialPageRoute(
        builder: (_) => OnboardingScreen(initialNotice: redirectNotice),
      ),
      (route) => false,
    );
  }
}

Future<void> _performSignOut(
  WidgetRef ref,
  Repo repo, {
  ProviderContainer? container,
}) async {
  try {
    await performCompleteSessionPurge(
      ref,
      repo,
      container: container,
    );
    final c = rootNavigatorKey.currentContext;
    if (c != null && c.mounted) {
      showSnack(c, 'تم تسجيل الخروج رسمياً وعزل بيانات المنشأة بنجاح ✅');
    }
  } catch (e) {
    final c = rootNavigatorKey.currentContext;
    if (c != null && c.mounted) {
      showSnack(c, c.l10n.isEn ? 'Failed to sign out: $e' : 'تعذّر تسجيل الخروج: $e', error: true);
    }
  }
}

// ==================== مسار الموظف: طلب موافقة ====================

Future<void> _employeeLogout(
  WidgetRef ref,
  Repo repo, {
  required ProviderContainer? container,
  required String email,
  required String name,
}) async {
  final st = await repo.settings();
  final url = effectiveBackendUrl(st['cloudBackendUrl']);
  final c0 = rootNavigatorKey.currentContext;
  if (url.isEmpty) {
    if (c0 != null && c0.mounted) {
      showSnack(
        c0,
        'لا يمكن مغادرة المجموعة إلا بموافقة المدير عبر السحابة، أو عبر مسح بيانات التطبيق من إعدادات الجهاز.',
        error: true,
      );
    }
    return;
  }
  final wsId = repo.requireWorkspaceId;
  final devId = repo.requireDeviceId;
  final effectiveEmail = email.trim().isNotEmpty ? email.trim() : devId;
  final effectiveName = name.trim().isNotEmpty
      ? name.trim()
      : ((st['businessName'] ?? '').trim().isNotEmpty ? 'عضو' : 'جهاز عضو');

  String reqId = '';
  try {
    await CloudJoin.requestLeave(
      repo,
      backendUrl: url,
      workspaceId: wsId,
    );
  } catch (_) {}
  try {
    reqId = await LogoutRequests.create(
      repo,
      backendUrl: url,
      workspaceId: wsId,
      email: effectiveEmail,
      name: effectiveName,
    );
  } catch (e) {
    // لا نزوّر reqId = devId لأن مسار logout_requests/$devId غير موجود أصلاً؛
    // سيتابع _PendingLogoutDialog الاستطلاع عبر CloudJoin.checkLeaveOrEvicted.
    debugPrint('LogoutRequests.create warning: $e');
  }
  final c2 = rootNavigatorKey.currentContext;
  if (c2 == null || !c2.mounted) return;
  await showDialog<void>(
    context: c2,
    barrierDismissible: false,
    builder: (dctx) => _PendingLogoutDialog(
      backendUrl: url,
      workspaceId: wsId,
      requestId: reqId,
      deviceId: devId,
      onApproved: () async {
        if (dctx.mounted) Navigator.of(dctx).pop();
        await _performSignOut(ref, repo, container: container);
      },
    ),
  );
}

class _PendingLogoutDialog extends StatefulWidget {
  final String backendUrl;
  final String workspaceId;
  final String requestId;
  final String deviceId;
  final Future<void> Function() onApproved;
  const _PendingLogoutDialog({
    required this.backendUrl,
    required this.workspaceId,
    required this.requestId,
    required this.deviceId,
    required this.onApproved,
  });

  @override
  State<_PendingLogoutDialog> createState() => _PendingLogoutDialogState();
}

class _PendingLogoutDialogState extends State<_PendingLogoutDialog> {
  Timer? _timer;
  String _status = 'pending';
  bool _done = false;

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 3), (_) => _poll());
  }

  Future<void> _poll() async {
    if (_done) return;
    try {
      if (widget.deviceId.isNotEmpty) {
        final evictedOrApproved = await CloudJoin.checkLeaveOrEvicted(
          backendUrl: widget.backendUrl,
          workspaceId: widget.workspaceId,
          deviceId: widget.deviceId,
        );
        if (evictedOrApproved && mounted && !_done) {
          _done = true;
          _timer?.cancel();
          await widget.onApproved();
          return;
        }
      }
      if (widget.requestId.isEmpty) return;
      final s = await LogoutRequests.statusOf(
        backendUrl: widget.backendUrl,
        workspaceId: widget.workspaceId,
        id: widget.requestId,
      );
      if (!mounted || _done || s.isEmpty || s == _status) return;
      if (s == 'approved') {
        _done = true;
        _timer?.cancel();
        await widget.onApproved();
      } else if (s == 'rejected') {
        _done = true;
        _timer?.cancel();
        setState(() => _status = s);
      }
    } catch (_) {}
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final rejected = _status == 'rejected';
    return AlertDialog(
      title: Text(rejected ? context.tr('رُفض طلب الخروج', 'Leave Request Rejected') : context.tr('طلب الإذن بالخروج مرسل للمدير', 'Leave Permission Request Sent to Manager')),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (rejected)
            Text(
              context.tr('رفض المدير طلب الخروج — لا يمكن مغادرة المجموعة إلا بموافقة المدير.', 'The manager rejected your leave request — you cannot leave the group without manager approval.'),
              style: const TextStyle(fontSize: 13, height: 1.7),
            )
          else ...[
            Text(
              context.tr(
                'تم إرسال طلب الإذن بالخروج إلى مدير المنشأة.\nلا يمكن الخروج من المجموعة إلا بعد موافقة المدير، وسيتم إغلاق الجلسة تلقائياً فور اعتماده.',
                'Your leave permission request has been sent to the workspace manager.\nYou cannot leave the group until approved; your session will close automatically once approved.',
              ),
              style: const TextStyle(fontSize: 13, height: 1.7),
            ),
            const SizedBox(height: 14),
            const Center(child: CircularProgressIndicator()),
          ],
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(rejected ? context.tr('حسناً', 'OK') : context.tr('إغلاق النافذة (يبقى الطلب معلقاً)', 'Close Window (Request Remains Pending)')),
        ),
      ],
    );
  }
}

// ==================== اعتماد الطلبات (مدير/وكيل) ====================

/// ورقة اعتماد/رفض طلبات خروج الموظفين — لمالك المنشأة فقط.
Future<void> showLogoutRequestsSheet(WidgetRef ref) async {
  final c0 = rootNavigatorKey.currentContext;
  if (c0 == null || !c0.mounted) return;
  final repo = ref.read(repoProvider);
  if (!await repo.isWorkspaceOwner()) {
    if (c0.mounted) {
      showSnack(c0, 'اعتماد طلبات خروج الموظفين متاح لمالك المنشأة فقط', error: true);
    }
    return;
  }
  final st = await repo.settings();
  final url = effectiveBackendUrl(st['cloudBackendUrl']);
  final c1 = rootNavigatorKey.currentContext;
  if (c1 == null || !c1.mounted) return;
  if (url.isEmpty) {
    showSnack(c1, 'لا توجد سحابة مرتبطة — لا طلبات خروج', error: true);
    return;
  }
  await showModalBottomSheet<void>(
    context: c1,
    isScrollControlled: true,
    builder: (_) => LogoutRequestsSheet(
      repo: repo,
      backendUrl: url,
      workspaceId: repo.requireWorkspaceId,
    ),
  );
}

/// يترجم أخطاء جلب طلبات خروج الموظفين إلى رسالة عربية واضحة للمستخدم.
@visibleForTesting
String formatLogoutRequestError(Object? error, {bool isEn = false}) {
  if (error is TimeoutException || error is SocketException) {
    return isEn
        ? 'Failed to reach server — check your internet connection and retry'
        : 'تعذّر الاتصال بالخادم — تحقق من اتصال الإنترنت ثم أعد المحاولة';
  }
  final raw = '${error ?? ''}'.trim();
  final lower = raw.toLowerCase();
  if (lower.contains('timeoutexception') ||
      lower.contains('socketexception') ||
      lower.contains('timed out') ||
      lower.contains('timeout') ||
      lower.contains('failed host lookup') ||
      lower.contains('connection refused') ||
      lower.contains('network is unreachable') ||
      lower.contains('clientexception')) {
    return isEn
        ? 'Failed to reach server — check your internet connection and retry'
        : 'تعذّر الاتصال بالخادم — تحقق من اتصال الإنترنت ثم أعد المحاولة';
  }
  final mapped = ErrorLocalizationMapper.map(raw).arabicExplanation;
  return isEn ? AppLocalizations.byBool(true).text(mapped) : mapped;
}

@visibleForTesting
class LogoutRequestsSheet extends StatefulWidget {
  final Repo repo;
  final String backendUrl;
  final String workspaceId;
  @visibleForTesting
  final Future<List<LogoutRequestInfo>> Function()? loadOverride;

  const LogoutRequestsSheet({
    super.key,
    required this.repo,
    required this.backendUrl,
    required this.workspaceId,
    this.loadOverride,
  });

  @override
  State<LogoutRequestsSheet> createState() => _LogoutRequestsSheetState();
}

class _LogoutRequestsSheetState extends State<LogoutRequestsSheet> {
  late Future<List<LogoutRequestInfo>> _load;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _load = _reload();
  }

  Future<List<LogoutRequestInfo>> _reload() {
    final override = widget.loadOverride;
    if (override != null) return override();
    return LogoutRequests.listPending(
      backendUrl: widget.backendUrl,
      workspaceId: widget.workspaceId,
      repo: widget.repo,
    );
  }

  Future<String> _resolveTargetDeviceId(LogoutRequestInfo r) async {
    var targetDevId = r.deviceId.trim();
    if (targetDevId.isNotEmpty) return targetDevId;
    final normEmail = r.email.trim().toLowerCase();
    final normName = r.name.trim().toLowerCase();

    try {
      final devs = await widget.repo.devices();
      final users = await widget.repo.users();
      final matchingUserIds = users
          .where((u) =>
              (normEmail.isNotEmpty &&
                  u.email.trim().toLowerCase() == normEmail) ||
              (normName.isNotEmpty &&
                  u.name.trim().toLowerCase() == normName))
          .map((u) => u.id)
          .whereType<int>()
          .toSet();
      for (final d in devs) {
        final devEmail = '${d['email'] ?? ''}'.trim().toLowerCase();
        if (normEmail.isNotEmpty && devEmail == normEmail) {
          targetDevId = '${d['id'] ?? ''}'.trim();
          if (targetDevId.isNotEmpty) return targetDevId;
        }
        final rawUid = d['user_id'];
        final dUid = rawUid is int ? rawUid : int.tryParse('${rawUid ?? ''}');
        if (dUid != null && matchingUserIds.contains(dUid)) {
          targetDevId = '${d['id'] ?? ''}'.trim();
          if (targetDevId.isNotEmpty) return targetDevId;
        }
      }
    } catch (_) {}

    // البحث الاحتياطي في السحابة للأجهزة السابقة أو غير المتزامنة محلياً
    final cleanBase = widget.backendUrl.replaceAll(RegExp(r'/+$'), '');
    final root =
        '$cleanBase/workspaces/${Uri.encodeComponent(widget.workspaceId)}';
    for (final nodeName in const ['roster', 'devices', 'members']) {
      try {
        final node = await CloudJoin.getJson('$root/$nodeName.json');
        if (node == null) continue;
        for (final entry in node.entries) {
          final v = entry.value;
          if (v is! Map) continue;
          final candDev =
              '${v['deviceId'] ?? v['device_id'] ?? v['id'] ?? (nodeName == 'members' ? '' : entry.key)}'
                  .trim();
          if (candDev.isEmpty) continue;
          final candEmail =
              '${v['email'] ?? v['user_email'] ?? ''}'.trim().toLowerCase();
          final candName =
              '${v['name'] ?? v['deviceName'] ?? v['device_name'] ?? ''}'
                  .trim()
                  .toLowerCase();
          final emailHit = normEmail.isNotEmpty && candEmail == normEmail;
          final nameHit = normName.isNotEmpty && candName == normName;
          final keyIsEmail =
              normEmail.isNotEmpty && candDev.toLowerCase() == normEmail;
          if (emailHit || nameHit || keyIsEmail) {
            return candDev;
          }
        }
      } catch (_) {}
    }
    return '';
  }

  Future<void> _resolve(LogoutRequestInfo r, bool approve) async {
    // الالتقاط قبل الانتظار — لا BuildContext بعد أي فجوة async.
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _busy = true);
    try {
      await LogoutRequests.resolve(
        backendUrl: widget.backendUrl,
        workspaceId: widget.workspaceId,
        id: r.id,
        approve: approve,
        repo: widget.repo,
        deviceId: r.deviceId,
        email: r.email,
      );
      if (approve) {
        final targetDevId = await _resolveTargetDeviceId(r);
        if (targetDevId.isNotEmpty) {
          try {
            await CloudJoin.approveLeaveRequest(
              backendUrl: widget.backendUrl,
              workspaceId: widget.workspaceId,
              deviceId: targetDevId,
            );
          } catch (e) {
            DiagnosticLogger.instance.recordError('logout_flow.approve_leave', e);
          }
          try {
            await CloudJoin.expelMemberCompletely(
              widget.repo,
              backendUrl: widget.backendUrl,
              workspaceId: widget.workspaceId,
              deviceId: targetDevId,
              reason: 'leave_approved',
              keepLeaveApprovalSignal: true,
            );
          } catch (e) {
            DiagnosticLogger.instance.recordError('logout_flow.expel_on_leave', e);
          }
          // لا نحذف شاهدة /evictions أو طلب /joinRequests لحظة الاعتماد حتى يقرأها العضو ويخرج بأمان.
          try {
            await widget.repo.expelDevice(targetDevId);
          } catch (e) {
            DiagnosticLogger.instance.recordError('logout_flow.local_expel', e);
          }
          try {
            await widget.repo.purgeDeviceRecord(targetDevId);
          } catch (e) {
            DiagnosticLogger.instance.recordError('logout_flow.local_purge', e);
          }
        }
        try {
          final db = await widget.repo.database;
          await CloudJoin.syncRoster(
            widget.repo,
            db,
            backendUrl: widget.backendUrl,
            workspaceId: widget.workspaceId,
          );
        } catch (_) {}
      }
      messenger.showSnackBar(SnackBar(
          content: Text(approve
              ? (mounted ? context.tr('تم اعتماد خروج العضو وحذفه من قائمة الأجهزة ✅', 'Member leave approved and removed from devices ✅') : 'تم اعتماد خروج العضو وحذفه من قائمة الأجهزة ✅')
              : (mounted ? context.tr('رُفض طلب الخروج', 'Leave request rejected') : 'رُفض طلب الخروج'))));
      if (!mounted) return;
      setState(() {
        _load = _reload();
      });
    } catch (e) {
      messenger.showSnackBar(
          SnackBar(content: Text(mounted && context.l10n.isEn ? 'Failed to resolve request: $e' : 'تعذّر الحسم: $e')));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              context.tr('طلبات خروج الموظفين', 'Staff Leave Requests'),
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800),
            ),
            const SizedBox(height: 10),
            FutureBuilder<List<LogoutRequestInfo>>(
              future: _load,
              builder: (context, snap) {
                if (snap.connectionState != ConnectionState.done) {
                  return const Padding(
                    padding: EdgeInsets.all(24),
                    child: Center(child: CircularProgressIndicator()),
                  );
                }
                if (snap.hasError) {
                  return Padding(
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Icon(
                              Icons.wifi_off_rounded,
                              size: 20,
                              color: Colors.redAccent,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                formatLogoutRequestError(snap.error, isEn: context.l10n.isEn),
                                style: const TextStyle(
                                  fontSize: 12.5,
                                  height: 1.45,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 10),
                        Align(
                          alignment: AlignmentDirectional.centerStart,
                          child: OutlinedButton.icon(
                            onPressed: _busy
                                ? null
                                : () => setState(() {
                                      _load = _reload();
                                    }),
                            icon: const Icon(Icons.refresh_rounded, size: 18),
                            label: Text(context.tr('إعادة المحاولة', 'Retry')),
                          ),
                        ),
                      ],
                    ),
                  );
                }
                final list = snap.data ?? const [];
                if (list.isEmpty) {
                  return Padding(
                    padding: const EdgeInsets.all(18),
                    child: Text(context.tr('لا توجد طلبات معلقة.', 'No pending requests.'),
                        style: const TextStyle(fontSize: 13)),
                  );
                }
                return Flexible(
                  child: ListView(
                    shrinkWrap: true,
                    children: [
                      for (final r in list)
                        ListTile(
                          leading: const Icon(Icons.logout_rounded),
                          title: Text(r.name.isEmpty ? r.email : r.name,
                              style: const TextStyle(fontSize: 13.5)),
                          subtitle: Text(r.email,
                              style: const TextStyle(fontSize: 11)),
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              FilledButton(
                                onPressed:
                                    _busy ? null : () => _resolve(r, true),
                                child: Text(context.tr('اعتماد', 'Approve')),
                              ),
                              const SizedBox(width: 6),
                              TextButton(
                                onPressed:
                                    _busy ? null : () => _resolve(r, false),
                                child: Text(context.tr('رفض', 'Reject')),
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
                );
              },
            ),
          ],
        ),
      ),
    );
  }
}
