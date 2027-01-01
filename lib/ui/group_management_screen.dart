// شاشة موحّدة لإدارة المجموعة (أجهزة + مستخدمون + طرق الربط) — للمدير أو الوكيل المخوّل.
// تظهر مكان شاشة "الأجهزة" للمدراء والوكلاء المخوّلين، وتجمع في مكان واحد:
//  1) زر "ربط جهاز/حساب جديد" يعرض نافذة الربط السحابي (QR + رمز PIN).
//  2) قائمة الأجهزة المرتبطة مع صلاحياتها وإجراءاتها الإدارية.
//  3) إدارة الأدوار والصلاحيات التفصيلية لكل عضو.
//  4) تنظيف سجلات الأجهزة المطرودة.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/desktop.dart';
import '../core/device_names.dart';
import '../core/diagnostic_logger.dart';
import '../core/l10n.dart';
import '../core/models.dart';
import '../core/security.dart';
import '../core/self_edit_policy.dart';
import '../core/theme.dart';
import '../core/sfx.dart';
import '../data/providers.dart';
import '../data/sync/cloud_join.dart';
import '../data/sync/firebase_auth_service.dart';
import '../data/sync/google_auth_service.dart';
import 'cloud_sync_section.dart';
import 'devices_screen.dart' show DeviceCard, showDevicePermissionsDialog;
import 'onboarding_screen.dart' show OnboardingScreen;
import 'trial_ui.dart' show SeatUsageBadge, ensureFeatureUnlocked;
import 'desktop_widgets.dart';
import 'widgets.dart';
import '../core/cloud_config.dart';

class GroupManagementScreen extends ConsumerStatefulWidget {
  final bool embedded;
  const GroupManagementScreen({super.key, this.embedded = false});

  @override
  ConsumerState<GroupManagementScreen> createState() => _State();
}

class _State extends ConsumerState<GroupManagementScreen> {
  @override
  void initState() {
    super.initState();
    _reconcileRoster();
  }

  /// (2026-09-22) مواءمة جدول الأجهزة المحلي مع السجل السحابي عند فتح
  /// الشاشة: الأشباح (صفوف مقترنة بلا عضوية سحابية) تُوسم مفصولاً فلا
  /// تُعرض أجهزةً مرتبطة ولا تُربك عدّ المقاعد. صامتة تماماً عند الفشل.
  Future<void> _reconcileRoster() async {
    try {
      final repo = ref.read(repoProvider);
      if (!await repo.isWorkspaceOwner()) return;
      final st = await repo.settings();
      final url = effectiveBackendUrl(st['cloudBackendUrl']);
      if (url.isEmpty) return;
      final ws = await repo.activeWorkspaceId();
      try {
        final db = await repo.database;
        await CloudJoin.syncRoster(
          repo,
          db,
          backendUrl: url,
          workspaceId: ws,
        );
      } catch (e) {
        DiagnosticLogger.instance.recordError('group_mgmt.sync_roster_init', e);
      }
      final fixed =
          await CloudJoin.reconcileRosterWithLocal(repo,
              backendUrl: url, workspaceId: ws);
      if (fixed > 0 && mounted) bump(ref);
    } catch (e) {
      DiagnosticLogger.instance.recordError('group_mgmt.reconcile_roster', e);
    }
  }

  @override
  Widget build(BuildContext context) {
    // حارس صلاحيات: مالك المنشأة فقط (الأعضاء والوكلاء محظورون من إدارة الأجهزة والدعوات).
    final isOwnerAsync = ref.watch(isOwnerProvider);
    final wsMode = ref.watch(workspaceModeProvider).valueOrNull ?? 'standalone';
    return isOwnerAsync.when(
      loading: () =>
          const Scaffold(body: Center(child: CircularProgressIndicator())),
      error: (e, _) => Scaffold(
        appBar: widget.embedded
            ? null
            : AppBar(title: Text(context.tr('إدارة الأجهزة'))),
        body: EmptyState(
          icon: Icons.error_outline,
          title: context.tr('خطأ'),
          message: '$e',
        ),
      ),
      data: (isOwner) {
        final allowed = isOwner && wsMode != 'member';
        if (!allowed) {
          return Scaffold(
            appBar: widget.embedded
                ? null
                : AppBar(title: Text(context.tr('إدارة الأجهزة'))),
            body: EmptyState(
              icon: Icons.block,
              title: context.tr('غير مصرّح'),
              message: context.tr(
                'هذه الشاشة متاحة لمالك المنشأة فقط — لا يمكن للوكيل أو الأعضاء إدارة الأجهزة أو إنشاء رموز الدعوة.',
              ),
            ),
          );
        }
        final actionRow = [
          const Center(child: SeatUsageBadge()),
          const SizedBox(width: 8),
          Center(
            child: FilledButton.tonalIcon(
              key: const ValueKey('group_add_device_button'),
              style: FilledButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              icon: const Icon(Icons.qr_code_2_rounded, size: 17),
              label: Text(
                context.tr('إضافة جهاز'),
                style: const TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w800,
                ),
              ),
              onPressed: () async {
                if (!(await _ensureGoogleLinked(context)) || !context.mounted) {
                  return;
                }
                final ok = await ensureFeatureUnlocked(
                  context,
                  ref,
                  featureKey: 'multi_device',
                  featureName: 'تعدد الأجهزة وربط الموظفين',
                  description:
                      'التجربة المجانية تشمل جهازاً واحداً فقط ضمن المنشأة. فعّل الاشتراك المدفوع لربط أجهزة إضافية وإدارة الموظفين.',
                );
                if (ok && context.mounted) {
                  _showPairHub(context);
                }
              },
            ),
          ),
          const SizedBox(width: 6),
        ];
        final isDesktop = isDesktopLayout(context);
        final bodyContent = widget.embedded
            ? Column(
                children: [
                  if (isDesktop)
                    DesktopPageHeader(
                      icon: Icons.hub_outlined,
                      title: 'أجهزة وأعضاء المجموعة',
                      subtitle: 'إدارة الأجهزة المقترنة والأدوار والصلاحيات ورموز الدعوة',
                      actions: actionRow,
                    )
                  else
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 14, vertical: 6),
                      decoration: BoxDecoration(
                        color: AppColors.surfaceOf(context),
                        border: Border(
                          bottom: BorderSide(
                            color: AppColors.borderOf(context),
                            width: 1,
                          ),
                        ),
                      ),
                      child: Row(
                        children: [
                          Icon(Icons.hub_outlined,
                              size: 18, color: AppColors.primaryOf(context)),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              context.tr('أجهزة وأعضاء المجموعة'),
                              style: const TextStyle(
                                fontSize: 14,
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                          ),
                          ...actionRow,
                        ],
                      ),
                    ),
                  const Expanded(child: _DevicesTab()),
                ],
              )
            : const _DevicesTab();
        return Scaffold(
          appBar: widget.embedded
              ? null
              : AppBar(
                  title: Text(context.tr('أجهزة وأعضاء المجموعة')),
                  actions: actionRow,
                ),
          body: isDesktop
              ? Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 1080),
                    child: bodyContent,
                  ),
                )
              : bodyContent,
        );
      },
    );
  }

  /// (3.70.0 — بوابة الأمان) حظر توليد رموز الدعوة (QR/PIN) أو إضافة
  /// أجهزة إلا إذا كان حساب Google موثقاً في جدول google_auth — مع مسار
  /// تسجيل فوري من داخل البوابة نفسها.
  Future<bool> _ensureGoogleLinked(BuildContext context) async {
    try {
      final repo = ref.read(repoProvider);
      if (!await repo.isWorkspaceOwner()) {
        if (context.mounted) {
          showSnack(
            context,
            'إنشاء رموز الدعوة وإدارة الأجهزة متاح لمالك المنشأة فقط',
            error: true,
          );
        }
        return false;
      }
      final db = await repo.database;
      final r = await db.query('google_auth', where: 'id = 1', limit: 1);
      if (r.isNotEmpty && '${r.first['google_id'] ?? ''}'.trim().isNotEmpty) {
        return true;
      }

      // 1. فحص الاستعادة الصامتة لحساب Google المسجل في النظام
      final auth = GoogleAuthService(db);
      final silentUser = await auth.signInSilently();
      if (silentUser != null && silentUser.id.isNotEmpty) {
        return true;
      }

      // 2. التحقق من الجلسة المعتمدة عند تسجيل الدخول من شاشة البداية
      final st = await repo.settings();
      final acctEmail =
          (st['account.email'] ?? st['email'] ?? '')
              .trim()
              .toLowerCase();
      final acctUid =
          (st['account.uid'] ?? FirebaseAuthRest.anonymousUid).trim();
      if (acctEmail.isNotEmpty &&
          (acctEmail.endsWith('@gmail.com') || acctUid.isNotEmpty)) {
        await auth.persistAccount(
          googleId: acctUid.isNotEmpty ? acctUid : 'email:$acctEmail',
          email: acctEmail,
          displayName: st['managerName'] ?? '',
        );
        return true;
      }
    } catch (e) {
      DiagnosticLogger.instance.recordError('group_mgmt.ensure_google_linked', e);
    }
    if (!context.mounted) return false;
    final goLogin = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(context.tr('تسجيل الدخول مطلوب')),
        content: const Text(
          'إدارة الأجهزة وإنشاء رموز الدعوة (QR/PIN) متاحة فقط للمنشآت المسجلة بالبريد الإلكتروني.\n\n'
          'انتقل إلى شاشة تسجيل الدخول الرئيسية لتسجيل الدخول بحساب Google أو البريد.',
          style: TextStyle(height: 1.7),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(context.tr('إلغاء')),
          ),
          FilledButton.icon(
            onPressed: () => Navigator.pop(ctx, true),
            icon: const Icon(Icons.login_rounded, size: 18),
            label: Text(context.tr('صفحة تسجيل الدخول')),
          ),
        ],
      ),
    );
    if (goLogin == true && context.mounted) {
      await Navigator.of(context, rootNavigator: true).push(
        MaterialPageRoute<void>(builder: (_) => const OnboardingScreen()),
      );
    }
    return false;
  }

  void _showPairHub(BuildContext context) {
    Sfx.click();
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => const _PairHubSheet(),
    );
  }
}

// ═══════════════════════════ تبويب الأجهزة ════════════════════════════
class _DevicesTab extends ConsumerStatefulWidget {
  const _DevicesTab();
  @override
  ConsumerState<_DevicesTab> createState() => _DevicesTabState();
}

class _DevicesTabState extends ConsumerState<_DevicesTab> {
  Future<void> _editDevicePermissions(
    BuildContext context,
    WidgetRef ref,
    Map<String, Object?> device,
  ) =>
      showDevicePermissionsDialog(context, ref, device);

  @override
  Widget build(BuildContext context) {
    final devicesAsync = ref.watch(devicesProvider);
    final usersAsync = ref.watch(usersProvider);
    final isCurrentOwner = ref.watch(isOwnerProvider).valueOrNull ?? true;
    final coOwnerIds =
        ref.watch(coOwnerDeviceIdsProvider).valueOrNull ?? const <String>{};
    // (3.98.39 / الملاحظة 1) الاسم المخصّص للمالك من هوية المنشأة —
    // يظهر في بطاقة المالك ولا يرتد إلى «المدير 🫡».
    final ownerNameAsync = ref.watch(ownerDisplayNameProvider);

    return devicesAsync.when(
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (e, _) =>
          EmptyState(icon: Icons.error_outline, title: 'خطأ', message: '$e'),
      data: (list) {
        if (list.isEmpty) {
          return const EmptyState(
            icon: Icons.devices_other,
            title: 'لا توجد أجهزة',
            message:
                'اضغط زر + في الأعلى لربط أول جهاز عبر QR أو الرمز أو IP يدوي.',
          );
        }
        // مراجع مُلتقطة مرة واحدة: كل الاستدعاءات أدناه تحدث بعد await
        // (نوافذ تأكيد/إدخال) وقد تُتلف الشاشة أثناءها — استعمال ref
        // بعد الإتلاف يرمي «Cannot use ref after the widget was disposed».
        final repo = ref.read(repoProvider);
        final engine = ref.read(syncEngineProvider);
        void safeBump() {
          if (mounted) bump(ref);
        }

        final hostRow =
            list.where((r) => ((r['is_owner'] ?? 0) as int) == 1).toList();
        final hostId =
            hostRow.isNotEmpty ? hostRow.first['id'] as String : null;
        final myDevId = repo.deviceId;
        final initialOwn = list
                .where((r) => myDevId != null && r['id'] == myDevId)
                .firstOrNull ??
            (hostRow.isNotEmpty ? hostRow.first : null);

        return Builder(
          builder: (ctx) {
            final own = initialOwn;
            final ownId = (own?['id'] as String?) ?? myDevId ?? hostId;
            final amITheOwner = isCurrentOwner ||
                (own != null && ((own['is_owner'] ?? 0) as int) == 1) ||
                (ownId != null && coOwnerIds.contains(ownId));
            final canManageMembers = amITheOwner;
            bool isOwnerEntry(Map<String, Object?> d) {
              final dId = '${d['id'] ?? ''}'.trim();
              return ((d['is_owner'] ?? 0) as int) == 1 ||
                  coOwnerIds.contains(dId);
            }

            final coOwnerDevices = list
                .where((d) =>
                    d['id'] != ownId &&
                    isOwnerEntry(d) &&
                    '${d['expelled_at'] ?? ''}'.trim().isEmpty)
                .toList();
            final memberDevices = list
                .where((d) =>
                    d['id'] != ownId &&
                    !isOwnerEntry(d) &&
                    '${d['expelled_at'] ?? ''}'.trim().isEmpty)
                .toList();

            return RefreshIndicator(
              onRefresh: () async => bump(ref),
              child: ListView(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
                children: [
                  if (amITheOwner) ...[
                    _SelfEditGracePolicyCard(),
                    const SizedBox(height: 10),
                  ],
                  // بطاقة جهاز المدير أو الوكيل الحالي
                  Card(
                    elevation: 1,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(16),
                      side: BorderSide(
                        color: Theme.of(context)
                            .colorScheme
                            .primary
                            .withValues(alpha: 0.35),
                        width: 1.5,
                      ),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.all(14),
                      child: Row(
                        children: [
                          Container(
                            padding: const EdgeInsets.all(10),
                            decoration: BoxDecoration(
                              color: Theme.of(context)
                                  .colorScheme
                                  .primary
                                  .withValues(alpha: 0.12),
                              shape: BoxShape.circle,
                            ),
                            child: Icon(
                              Icons.admin_panel_settings,
                              color: Theme.of(context).colorScheme.primary,
                              size: 26,
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                LayoutBuilder(
                                  builder: (context, constraints) {
                                    final rawOwn =
                                        (own?['name'] as String?)?.trim() ?? '';
                                    final syncedOwner =
                                        (ownerNameAsync.valueOrNull ?? '').trim();
                                    final name = amITheOwner
                                        ? (syncedOwner.isNotEmpty
                                            ? syncedOwner
                                            : (rawOwn.isNotEmpty && isCustomDeviceName(rawOwn)
                                                ? rawOwn
                                                : context.tr('المدير')))
                                        : (rawOwn.isNotEmpty && isCustomDeviceName(rawOwn)
                                            ? rawOwn
                                            : (rawOwn.isNotEmpty
                                                ? rawOwn
                                                : context.tr('جهاز وكيل المدير')));
                                    final badge = Container(
                                      padding: const EdgeInsets.symmetric(
                                          horizontal: 8, vertical: 2),
                                      decoration: BoxDecoration(
                                        color: amITheOwner
                                            ? Colors.amber.shade700
                                            : const Color(0xFF7C3AED),
                                        borderRadius: BorderRadius.circular(12),
                                      ),
                                      child: Text(
                                        amITheOwner
                                            ? context.tr('المالك 👑')
                                            : context.tr('الوكيل 🛡️'),
                                        style: const TextStyle(
                                          color: Colors.white,
                                          fontSize: 11,
                                          fontWeight: FontWeight.bold,
                                        ),
                                      ),
                                    );
                                    // على الشاشات الضيقة لا نضع اسم الجهاز
                                    // وشارة المالك في صف واحد حتى لا يحدث
                                    // RenderFlex overflow في عرض 360 بكسل.
                                    if (constraints.maxWidth < 250) {
                                      return Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            name,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: const TextStyle(
                                              fontWeight: FontWeight.bold,
                                              fontSize: 15,
                                            ),
                                          ),
                                          const SizedBox(height: 4),
                                          badge,
                                        ],
                                      );
                                    }
                                    return Row(
                                      children: [
                                        Expanded(
                                          child: Text(
                                            name,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: const TextStyle(
                                              fontWeight: FontWeight.bold,
                                              fontSize: 15,
                                            ),
                                          ),
                                        ),
                                        const SizedBox(width: 8),
                                        badge,
                                      ],
                                    );
                                  },
                                ),

                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 14),

                  if (coOwnerDevices.isNotEmpty) ...[
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Expanded(
                          child: Text(
                            context.tr(
                              'أجهزة المدير المرتبطة (${coOwnerDevices.length})',
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    for (final d in coOwnerDevices)
                      DeviceCard(
                        data: d,
                        users: (usersAsync.valueOrNull ?? const <AppUser>[])
                            .cast<AppUser>(),
                        isSelf: d['id'] == ownId,
                        isOwnerDevice: true,
                        canManageMembers: canManageMembers,
                        onAssign: (_) async {},
                        onRevoke: () {},
                        onRestore: () {},
                        onExpel: () {},
                        onRename: () async {
                          final currentUnified = resolveMemberUnifiedName(
                            deviceName: d['name'] as String?,
                            userName: d['user_name'] as String?,
                            isOwner: true,
                            fallback: '',
                          );
                          final name = await promptDialog(
                            context,
                            title: 'تعديل اسم الجهاز',
                            initial: currentUnified,
                            label: 'اسم الجهاز',
                          );
                          if (name == null || name.trim().isEmpty) return;
                          try {
                            final trimmed = name.trim();
                            await repo.renameDevice(
                                d['id'] as String, trimmed);
                            await engine.broadcastRosterChange();
                            await engine.pushMemberDeviceName(
                                d['id'] as String, trimmed);
                            Sfx.success();
                            safeBump();
                          } catch (e) {
                            debugPrint('renameCoOwner error: $e');
                            Sfx.error();
                          }
                        },
                      ),
                    const SizedBox(height: 14),
                  ],

                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Expanded(
                        child: Text(
                          context.tr(
                            'أجهزة الأعضاء المرتبطة (${memberDevices.length})',
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                      if (isCurrentOwner &&
                          canManageMembers &&
                          memberDevices.any((d) =>
                              d['id'] != ownId &&
                              '${d['expelled_at'] ?? ''}'.trim().isEmpty &&
                              '${d['revoked_at'] ?? ''}'.trim().isEmpty))
                        TextButton.icon(
                          style: TextButton.styleFrom(
                            foregroundColor: Colors.red,
                            visualDensity: VisualDensity.compact,
                          ),
                          icon: const Icon(Icons.logout_rounded, size: 16),
                          label: Text(
                            context.tr(
                              'إخراج الجميع',
                              'Sign out all',
                            ),
                            style: const TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                          onPressed: () async {
                            final activeOthers = memberDevices
                                .where((d) =>
                                    d['id'] != ownId &&
                                    '${d['expelled_at'] ?? ''}'.trim().isEmpty &&
                                    '${d['revoked_at'] ?? ''}'.trim().isEmpty)
                                .toList(growable: false);
                            if (activeOthers.isEmpty) return;
                            final ok = await confirmDialog(
                              context,
                              title: context.tr(
                                'تسجيل خروج جميع الأجهزة الأخرى',
                                'Sign out all other devices',
                              ),
                              message: context.tr(
                                'سيتم إنهاء ارتباط (${activeOthers.length}) جهاز نشط وإبعادها عن المجموعة فوراً (جهاز المالك سيبقى متصلاً). إعادة أي جهاز لاحقاً تتطلب دعوة ربط جديدة.',
                                'This will immediately disconnect (${activeOthers.length}) active member devices (the owner device stays signed in). Rejoining requires a new invite.',
                              ),
                              confirmText: context.tr('إنهاء الجلسات', 'Disconnect'),
                              danger: true,
                            );
                            if (ok != true || !context.mounted) return;
                            final authed = await Security.authenticate(
                              reason: context.tr(
                                'أكّد هويتك لإنهاء جميع الجلسات الأخرى',
                                'Confirm your identity to sign out all other devices',
                              ),
                            );
                            if (!authed) {
                              if (context.mounted) {
                                showSnack(
                                  context,
                                  context.tr(
                                    'لم تكتمل المصادقة — أُلغي الإجراء',
                                    'Authentication cancelled',
                                  ),
                                  error: true,
                                );
                              }
                              return;
                            }
                            var disconnected = 0;
                            for (final dev in activeOthers) {
                              final devId = '${dev['id'] ?? ''}'.trim();
                              if (devId.isEmpty) continue;
                              try {
                                await repo.expelDevice(devId);
                                try {
                                  await engine.broadcastEviction(
                                    devId,
                                    reason: 'sign_out_all_devices_by_owner',
                                  );
                                } catch (e) {
                                  DiagnosticLogger.instance.recordError(
                                    'group_mgmt.sign_out_all.broadcast',
                                    e,
                                  );
                                }
                                disconnected++;
                              } catch (e) {
                                DiagnosticLogger.instance.recordError(
                                  'group_mgmt.sign_out_all.expel',
                                  e,
                                );
                              }
                            }
                            if (disconnected > 0) {
                              Sfx.success();
                            } else {
                              Sfx.error();
                            }
                            safeBump();
                            if (context.mounted) {
                              if (disconnected == 0) {
                                showSnack(
                                  context,
                                  context.tr(
                                    'تعذّر إنهاء جلسات الأجهزة — حاول مجدداً.',
                                    'Could not disconnect devices — please retry.',
                                  ),
                                  error: true,
                                );
                              } else {
                                showSnack(
                                  context,
                                  context.l10n.isEn
                                      ? 'Disconnected $disconnected of ${activeOthers.length} device(s)'
                                      : 'تم إنهاء جلسة $disconnected من ${activeOthers.length} جهاز',
                                );
                              }
                            }
                          },
                        ),
                    ],
                  ),

                  const SizedBox(height: 8),

                  if (memberDevices.isEmpty)
                    Card(
                      elevation: 0,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(14),
                        side: BorderSide(
                          color: Theme.of(context)
                              .dividerColor
                              .withValues(alpha: 0.2),
                        ),
                      ),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 16, vertical: 28),
                        child: Column(
                          children: [
                            Icon(Icons.devices_other,
                                size: 44, color: AppColors.text3Of(context)),
                            const SizedBox(height: 10),
                            Text(
                              context.tr('لا توجد أجهزة أعضاء مرتبطة بعد'),
                              style: const TextStyle(
                                  fontWeight: FontWeight.bold, fontSize: 14),
                            ),
                            const SizedBox(height: 6),
                            Text(
                              context.tr(
                                'اضغط على زر "إضافة جهاز جديد" أدناه لربط أجهزة الموظفين والكاشير عبر رمز QR أو PIN',
                              ),
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                fontSize: 12,
                                color: AppColors.text2Of(context),
                              ),
                            ),
                          ],
                        ),
                      ),
                    )
                  else
                    for (final d in memberDevices)
                      DeviceCard(
                        data: d,
                        users: (usersAsync.valueOrNull ?? const <AppUser>[])
                            .cast<AppUser>(),
                        isSelf: d['id'] == ownId,
                        isOwnerDevice: d['id'] == hostId,
                        canManageMembers: canManageMembers,
                        onAssign: (uid) async {
                          try {
                            await repo.assignDeviceUser(d['id'] as String, uid);
                            await engine.broadcastRosterChange();
                            Sfx.success();
                            safeBump();
                          } catch (e) {
                            debugPrint('assignDeviceUser error: $e');
                            Sfx.error();
                            if (context.mounted) {
                              showSnack(
                                context,
                                'تعذّر تعيين المستخدم: $e',
                                error: true,
                              );
                            }
                          }
                        },
                        // (دفعة 51) تعديل الدور مباشرة من البطاقة — متاح للمالك أو الوكيل المخوّل:
                        // يضبط دور مستخدم الجهاز وصلاحياته الافتراضية ويبثّها فوراً.
                        onRoleChanged: canManageMembers
                            ? (role) async {
                                try {
                                  await repo.setDevicePermissions(
                                    d['id'] as String,
                                    role,
                                    defaultPerms(role)
                                        .entries
                                        .where((e) => e.value)
                                        .map((e) => e.key)
                                        .toSet(),
                                  );
                                  await engine.broadcastRosterChange();
                                  Sfx.success();
                                  safeBump();
                                } catch (e) {
                                  debugPrint('setDevicePermissions error: $e');
                                  Sfx.error();
                                  if (context.mounted) {
                                    showSnack(
                                      context,
                                      'تعذّر تعديل الدور: $e',
                                      error: true,
                                    );
                                  }
                                }
                              }
                            : null,
                        onPermissions: () async {
                          await _editDevicePermissions(context, ref, d);
                          safeBump();
                        },
                        // (دفعة 56) حذف نهائي من السجل — متاح للمالك أو الوكيل المخوّل.
                        onPurge: () async {
                          final ok = await confirmDialog(
                            context,
                            title: 'حذف نهائي من السجل',
                            message:
                                'سيُمحى سجل "${d['name']}" نهائياً من قائمة '
                                'الأجهزة هنا ومن السحابة (roster + شواهد الطرد). '
                                'لا يمكن التراجع — إعادة ربط الجهاز لاحقاً تتم '
                                'بدعوة جديدة كأي جهاز جديد.',
                            confirmText: 'حذف نهائي',
                            danger: true,
                          );
                          if (ok != true) return;
                          try {
                            await engine
                                .purgeDeviceRecordEverywhere(d['id'] as String);
                            Sfx.success();
                            safeBump();
                          } catch (e) {
                            debugPrint('purgeDeviceRecordEverywhere error: $e');
                            Sfx.error();
                            if (context.mounted) {
                              showSnack(context, 'تعذّر الحذف: $e',
                                  error: true);
                            }
                          }
                        },
                        onRename: () async {
                          final currentUnified = resolveMemberUnifiedName(
                            deviceName: d['name'] as String?,
                            userName: d['user_name'] as String?,
                            isOwner: d['id'] == hostId,
                            fallback: '',
                          );
                          final name = await promptDialog(
                            context,
                            title: 'تعديل اسم العضو',
                            initial: currentUnified,
                            label: 'اسم العضو',
                          );
                          if (name == null || name.trim().isEmpty) return;
                          try {
                            final trimmed = name.trim();
                            if (d['id'] == ownId) {
                              await repo.renameSelfDevice(trimmed);
                            } else {
                              await repo.renameDevice(
                                  d['id'] as String, trimmed);
                            }
                            await engine.broadcastRosterChange();
                            await engine.pushMemberDeviceName(
                                d['id'] as String, trimmed);
                            Sfx.success();
                            safeBump();
                            if (context.mounted) {
                              showSnack(
                                context,
                                '✅ تم تحديث اسم العضو ومزامنته.',
                              );
                            }
                          } catch (e) {
                            debugPrint('renameDevice error: $e');
                            Sfx.error();
                            if (context.mounted) {
                              showSnack(
                                context,
                                'تعذّر تعديل اسم العضو: $e',
                                error: true,
                              );
                            }
                          }
                        },
                        onRevoke: () async {
                          final ok = await confirmDialog(
                            context,
                            title: 'حظر الجهاز',
                            message:
                                'سيتم حظر "${d['name']}" فورياً من المجموعة وحذف بيانات المجموعة من جهازه عند اتصاله. لإعادته لاحقاً سيتطلب الأمر إنشاء دعوة ربط جديدة.',
                            confirmText: 'حظر',
                            danger: true,
                          );
                          if (ok == true) {
                            try {
                              // توحيد الدلالة بين الحوار والسحابة والمحلي: الحظر هنا ينهي الارتباط
                              // ويحذف بيانات المجموعة عند اتصال العضو (expelDevice + شاهدة طرد).
                              await repo.expelDevice(d['id'] as String);
                              try {
                                await engine.broadcastEviction(
                                  d['id'] as String,
                                  reason: 'revoked_by_manager',
                                );
                                await engine.broadcastRosterChange();
                              } catch (e) {
                                DiagnosticLogger.instance.recordError('group_mgmt.revoke_broadcast', e);
                              }
                              Sfx.success();
                              safeBump();
                              if (context.mounted) {
                                showSnack(
                                  context,
                                  '✅ تم حظر الجهاز وبثّ الإبطال سحابياً.',
                                );
                              }
                            } catch (e) {
                              debugPrint('revokeDevice error: $e');
                              Sfx.error();
                              if (context.mounted) {
                                showSnack(
                                  context,
                                  'تعذّر حظر الجهاز: $e',
                                  error: true,
                                );
                              }
                            }
                          }
                        },
                        onRestore: () async {
                          try {
                            await repo.restoreDevice(d['id'] as String);
                            // (دفعة 54) حذف شاهدة الطرد وإلا أقصى الجهازُ
                            // المستعاد نفسَه عند فحصه القادم.
                            try {
                              await engine
                                  .clearEvictionBroadcast(d['id'] as String);
                              await engine.broadcastRosterChange();
                            } catch (e) {
                              DiagnosticLogger.instance.recordError('group_mgmt.restore_broadcast', e);
                            }
                            Sfx.success();
                            safeBump();
                            if (context.mounted) {
                              showSnack(
                                context,
                                '✅ تمت إعادة السماح للجهاز.',
                              );
                            }
                          } catch (e) {
                            debugPrint('restoreDevice error: $e');
                            Sfx.error();
                            if (context.mounted) {
                              showSnack(
                                context,
                                'تعذّر إعادة السماح للجهاز: $e',
                                error: true,
                              );
                            }
                          }
                        },
                        onExpel: () async {
                          final ok = await confirmDialog(
                            context,
                            title: context.tr('إزالة من المجموعة'),
                            message:
                                'سيتم إخراج "${d['name']}" من المجموعة فوراً وإلغاء ارتباطه السحابي والمحلي (ويمكنك إعادة إضافته مستقبلاً في أي وقت).',
                            confirmText: context.tr('إخراج العضو'),
                            danger: true,
                          );
                          if (ok == true) {
                            try {
                              final targetDevId = d['id'] as String;
                              await repo.expelDevice(targetDevId);
                              if (mounted) {
                                ref.invalidate(devicesProvider);
                              }
                              safeBump();
                              try {
                                // نداء وحيد للطرد السحابي الكامل لتفادي مسح uid أو تكرار الكتابة على /evictions.
                                await engine.broadcastEviction(
                                  targetDevId,
                                  reason: 'removed_by_manager',
                                );
                                await engine.broadcastRosterChange();
                              } catch (e) {
                                DiagnosticLogger.instance.recordError(
                                  'group_management.expel_broadcast',
                                  e,
                                );
                              }
                              Sfx.success();
                              if (mounted) {
                                ref.invalidate(devicesProvider);
                              }
                              safeBump();
                              if (context.mounted) {
                                showSnack(
                                  context,
                                  context.tr(
                                    '✅ تمت إزالة العضو من المجموعة فوراً.',
                                  ),
                                );
                              }
                            } catch (e) {
                              debugPrint('expelDevice error: $e');
                              Sfx.error();
                              if (context.mounted) {
                                showSnack(
                                  context,
                                  '${context.tr('تعذّر إزالة العضو')}: $e',
                                  error: true,
                                );
                              }
                            }
                          }
                        },
                        onCloudLink: () => showCloudInviteDialog(context, ref),
                      ),
                ],
              ),
            );
          },
        );
      },
    );
  }
}

// ═══════════════════════════ نافذة الربط الموحدة ════════════════════════════
class _PairHubSheet extends ConsumerStatefulWidget {
  const _PairHubSheet();
  @override
  ConsumerState<_PairHubSheet> createState() => _PairHubSheetState();
}

class _PairHubSheetState extends ConsumerState<_PairHubSheet> {
  @override
  Widget build(BuildContext context) {
    return DraggableScrollableSheet(
      initialChildSize: .7,
      minChildSize: .5,
      maxChildSize: .95,
      expand: false,
      builder: (_, scroll) => Container(
        decoration: BoxDecoration(
          color: Theme.of(context).scaffoldBackgroundColor,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
        ),
        child: ListView(
          controller: scroll,
          padding: const EdgeInsets.fromLTRB(18, 14, 18, 20),
          children: [
            Center(
              child: Container(
                width: 44,
                height: 4,
                decoration: BoxDecoration(
                  color: AppColors.borderOf(context),
                  borderRadius: BorderRadius.circular(3),
                ),
              ),
            ),
            const SizedBox(height: 14),
            Text(
              context.tr('ربط جهاز أو حساب جديد'),
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.titleLarge,
            ),
            const SizedBox(height: 16),
            _HubTile(
              icon: Icons.cloud_sync_outlined,
              color: const Color(0xFF0EA5E9),
              title: context.tr('ربط عضو عبر السحابة'),
              subtitle: context.tr(
                'يُنشئ دعوة سحابية (QR + رمز PIN صالح 15 دقيقة) — يمسحها العضو أو يُدخل الرمز، وبعد موافقتك تُستبدل بياناته بنسخة المجموعة.',
              ),
              onTap: () {
                final rootContext =
                    Navigator.of(context, rootNavigator: true).context;
                Navigator.pop(context);
                Sfx.click();
                showCloudInviteDialog(rootContext, ref);
              },
            ),
          ],
        ),
      ),
    );
  }
}

class _HubTile extends StatelessWidget {
  final IconData icon;
  final Color color;
  final String title;
  final String subtitle;
  final VoidCallback onTap;
  const _HubTile({
    required this.icon,
    required this.color,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Card(
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Row(
              children: [
                Container(
                  width: 46,
                  height: 46,
                  decoration: BoxDecoration(
                    color: color.withValues(alpha: .15),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Icon(icon, color: color),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        style: const TextStyle(
                          fontWeight: FontWeight.w700,
                          fontSize: 14,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        subtitle,
                        style: TextStyle(
                          fontSize: 11.5,
                          color: AppColors.text2Of(context),
                          height: 1.5,
                        ),
                      ),
                    ],
                  ),
                ),
                Icon(Icons.chevron_left, color: AppColors.text3Of(context)),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

// ═══════════════ موافقة المدير على طلبات الانضمام (دفعة 51) ═══════════════

/// نافذة «طلب انضمام جهاز جديد»: اسم الجهاز + بصمته + اختيار الدور،
/// وزرا «قبول وتفعيل» / «رفض». تُستدعى تلقائياً عند رصد طلب معلّق.
/// (إصلاح حرج 2026-09-18 — النوافذ المتعددة) قفل عام واحد لنوافذ
/// الموافقة: مراقبان مستقلان (قناة HomeShell العامة + قناة هذه الشاشة)
/// كان كل منهما يفتح نافذته الخاصة لنفس الطلب، فتتكدس نوافذ موافقة
/// مكررة فوق بعضها ويتضاعف القبول. القفل فحص-وإسناد متزامن عند مدخل
/// الدالة نفسها — بلا فجوة سباق، وأي مراقب ثانٍ يعود فوراً بصمت.
final Set<String> _activeJoinDialogKeys = <String>{};

Future<void> showJoinApprovalSheet(
  BuildContext context,
  WidgetRef ref,
  Map<String, Object?> request, {
  required String backendUrl,
  String? workspaceId,
}) async {
  final dialogKey = '${request['kind'] ?? 'join'}:${request['deviceId'] ?? ''}';
  if (!_activeJoinDialogKeys.add(dialogKey)) {
    return; // نافذة مفتوحة بالفعل لنفس الطلب — لا تكرار
  }
  try {
    if (Navigator.maybeOf(context, rootNavigator: true)?.canPop() == true) {
      dismissActiveCloudInviteDialog();
    }
    // (دفعة 58 — متطلب 11) طلب مغادرة عضو يمر من نفس القناة بوسم kind=leave
    // — له حوار خاص (موافقة = طرد نظيف، رفض = بقاء العضو).
    if ('${request['kind'] ?? ''}' == 'leave') {
      await showLeaveApprovalDialog(context, ref, request,
          backendUrl: backendUrl);
      return;
    }
    final repo = ref.read(repoProvider);
    final engine = ref.read(syncEngineProvider);
    final ws = (workspaceId != null && workspaceId.trim().isNotEmpty)
        ? workspaceId.trim()
        : repo.requireWorkspaceId;
    final deviceId = '${request['deviceId'] ?? ''}';
    final reqKey = '${request['reqKey'] ?? ''}'.trim();
    final deviceName = '${request['deviceName'] ?? 'مستخدم جديد'}';
    final fp = '${request['fingerprint'] ?? ''}';
    var role = UserRole.cashier;
    // (دفعة 65) قفل الموافقة: يمنع النقر المتكرر ويُظهر تقدماً واضحاً.
    var approving = false;
    ModalRoute<dynamic>? sheetRoute;
    void closeSheetSafely(BuildContext sheetCtx) {
      final route = sheetRoute ?? ModalRoute.of(sheetCtx);
      final nav = Navigator.maybeOf(sheetCtx, rootNavigator: true) ??
          Navigator.maybeOf(sheetCtx);
      if (route != null && route.isActive && nav != null && nav.canPop()) {
        try {
          nav.removeRoute(route);
          return;
        } catch (e, st) {
          DiagnosticLogger.instance.recordError(
            'group_mgmt.sheet_remove_route',
            e,
            stackTrace: st,
          );
        }
      }
      if (sheetCtx.mounted && Navigator.canPop(sheetCtx)) {
        Navigator.pop(sheetCtx);
      }
    }
    Sfx.notify();
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      isDismissible: false,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheet) {
          sheetRoute ??= ModalRoute.of(ctx);
          return SafeArea(
          child: Padding(
            padding: EdgeInsets.fromLTRB(
                18, 18, 18, 18 + MediaQuery.viewInsetsOf(ctx).bottom),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Container(
                      width: 46,
                      height: 46,
                      decoration: BoxDecoration(
                        color: const Color(0xFF0EA5E9).withValues(alpha: .14),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: const Icon(Icons.devices_other,
                          color: Color(0xFF0EA5E9)),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(ctx.tr('طلب انضمام جهاز جديد'),
                              style: const TextStyle(
                                  fontSize: 15.5, fontWeight: FontWeight.w800)),
                          Text(
                            deviceName,
                            style: const TextStyle(
                                fontSize: 13.5, fontWeight: FontWeight.w700),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                if (fp.isNotEmpty)
                  Text(
                    'البصمة: $fp',
                    style: TextStyle(
                        fontSize: 11.5, color: AppColors.text3Of(ctx)),
                  ),
                const SizedBox(height: 14),
                DropdownButtonFormField<UserRole>(
                  initialValue: role,
                  decoration: InputDecoration(
                    labelText: ctx.tr('الدور والصلاحيات'),
                    border: const OutlineInputBorder(),
                    isDense: true,
                  ),
                  items: [
                    for (final r in UserRole.values)
                      if (r != UserRole.admin)
                        DropdownMenuItem(
                            value: r, child: Text('${r.icon} ${r.label}')),
                  ],
                  onChanged: (v) =>
                      setSheet(() => role = v ?? UserRole.cashier),
                ),
                const SizedBox(height: 16),
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton.icon(
                        style: OutlinedButton.styleFrom(
                            foregroundColor: Colors.red),
                        icon: const Icon(Icons.close),
                        label: Text(ctx.tr('رفض')),
                        onPressed: () async {
                          try {
                            await CloudJoin.rejectJoinRequest(repo,
                                backendUrl: backendUrl,
                                deviceId: deviceId,
                                workspaceId: ws,
                                reqKey: reqKey);
                          } catch (e) {
                            DiagnosticLogger.instance.recordError('group_mgmt.cancel_join_req', e);
                          }
                          if (ctx.mounted) closeSheetSafely(ctx);
                        },
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      flex: 2,
                      child: FilledButton.icon(
                        icon: approving
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                    strokeWidth: 2, color: Colors.white))
                            : const Icon(Icons.check_circle_outline),
                        label:
                            Text(approving ? 'جارٍ التفعيل…' : 'قبول وتفعيل'),
                        // (دفعة 65) الزر كان بلا قفل وبلا مؤشر: الموافقة
                        // سلسلة كتابات سحابية متتابعة، فبدا ميتاً فينقره
                        // المدير مراراً فتتضاعف الموافقات. الآن: قفل +
                        // مؤشر تقدم + مهلة قصوى + رسالة خطأ واضحة.
                        onPressed: approving
                            ? null
                            : () async {
                                setSheet(() => approving = true);
                                try {
                                  const approvalTimeout = Duration(seconds: 45);
                                  await CloudJoin.approveJoinRequest(repo,
                                          backendUrl: backendUrl,
                                          deviceId: deviceId,
                                          deviceName: deviceName,
                                          roleCode: role.code,
                                          workspaceId: ws,
                                          reqKey: reqKey)
                                      .timeout(approvalTimeout);
                                  unawaited(engine
                                      .broadcastRosterChange()
                                      .catchError((_) {}));
                                  Sfx.pair();
                                  try {
                                    bump(ref);
                                  } catch (e) {
                                    DiagnosticLogger.instance.recordError('group_mgmt.approve_bump', e);
                                  }
                                  if (ctx.mounted) closeSheetSafely(ctx);
                                  return;
                                } on TimeoutException catch (_) {
                                  if (ctx.mounted) {
                                    showSnack(
                                        ctx,
                                        'انتهت مهلة الاتصال (45 ثانية) — '
                                        'تحقّق من الشبكة ثم أعد المحاولة.',
                                        error: true);
                                  }
                                } catch (e) {
                                  if (ctx.mounted) {
                                    showSnack(ctx, 'تعذّر القبول: $e',
                                        error: true);
                                  }
                                }
                                if (ctx.mounted) {
                                  setSheet(() => approving = false);
                                }
                              },
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        );
        },
      ),
    );
  } finally {
    _activeJoinDialogKeys.remove(dialogKey);
  }
}

/// (دفعة 58 — متطلب 11) حوار موافقة المدير على طلب مغادرة عضو:
/// الموافقة تنفّذ فك ارتباط نظيفاً كاملاً (طرد محلي + بث شاهدة سحابية
/// فيمسح جهاز العضو بيانات المجموعة ويعود مستقلاً)، والرفض يبقيه عضواً.
Future<void> showLeaveApprovalDialog(
  BuildContext context,
  WidgetRef ref,
  Map<String, Object?> request, {
  required String backendUrl,
}) async {
  final repo = ref.read(repoProvider);
  final engine = ref.read(syncEngineProvider);
  final deviceId = '${request['deviceId'] ?? ''}';
  final deviceName = '${request['deviceName'] ?? 'جهاز عضو'}';
  Sfx.notify();
  final approve = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (ctx) => AlertDialog(
      icon: const Icon(Icons.logout, color: Colors.orange, size: 40),
      title: Text(ctx.tr('طلب مغادرة المجموعة')),
      content: Text(
        'الجهاز «$deviceName» يطلب مغادرة المجموعة.\n\n'
        'الموافقة تفكّ ارتباطه نظيفاً: تُحذف بيانات المجموعة من جهازه '
        'ويعود مستقلاً، وتختفي عملياته المعلقة من متابعة المزامنة.',
        style: const TextStyle(height: 1.6),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx, false),
          child: Text(ctx.tr('رفض — يبقى عضواً')),
        ),
        FilledButton.icon(
          style: FilledButton.styleFrom(backgroundColor: Colors.orange),
          onPressed: () => Navigator.pop(ctx, true),
          icon: const Icon(Icons.check),
          label: Text(ctx.tr('الموافقة على المغادرة')),
        ),
      ],
    ),
  );
  final ws = await repo.activeWorkspaceId();

  if (approve != true) {
    try {
      await CloudJoin.rejectJoinRequest(repo,
          backendUrl: backendUrl, deviceId: deviceId, workspaceId: ws);
    } catch (e) {
      DiagnosticLogger.instance.recordError('group_mgmt.reject_join_req', e);
    }
    return;
  }

  // 1) أولاً: اعتماد الطلب في السحابة مع حفظ uid وkind=leave ليلتقطه جهاز العضو فوراً
  try {
    await CloudJoin.approveLeaveRequest(
      backendUrl: backendUrl,
      workspaceId: ws,
      deviceId: deviceId,
    );
  } catch (e) {
    DiagnosticLogger.instance.recordError('group_management.approve_leave', e);
  }

  // 2) نداء وحيد لإنهاء العضوية مع إبقاء شاهدة /evictions وطلب المغادرة المعتمد مقروءين حتى يستهلكهما العضو (ACK)
  try {
    await CloudJoin.expelMemberCompletely(
      repo,
      backendUrl: backendUrl,
      deviceId: deviceId,
      workspaceId: ws,
      reason: 'leave_approved',
      keepLeaveApprovalSignal: true,
    );
    engine.notifyNewOperation();
  } catch (e) {
    DiagnosticLogger.instance.recordError('group_management.expel_on_leave', e);
  }

  // 3) حذف الجهاز نهائياً ومحلياً من قاعدة بيانات المدير
  try {
    await repo.expelDevice(deviceId);
    await repo.purgeDeviceRecord(deviceId);
  } catch (e) {
    DiagnosticLogger.instance.recordError('group_management.local_purge_on_leave', e);
  }

  // 4) بث تحديث السجل وتحديث الشاشة فوراً
  try {
    await engine.broadcastRosterChange();
  } catch (e) {
    DiagnosticLogger.instance.recordError('group_management.roster_broadcast_on_leave', e);
  }

  if (context.mounted) {
    bump(ref);
    showSnack(context, '✅ تمت الموافقة على المغادرة وإرسال إشارة الخروج لجهاز العضو.');
  }
}


class _SelfEditGracePolicyCard extends ConsumerWidget {
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final graceMinutes = ref.watch(memberSelfEditGraceMinutesProvider).valueOrNull ??
        kDefaultMemberSelfEditGraceMinutes;
    return Card(
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: AppColors.borderOf(context)),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        child: Row(
          children: [
            Icon(
              Icons.edit_calendar_outlined,
              size: 20,
              color: AppColors.primaryOf(context),
            ),
            const SizedBox(width: 10),
            const Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'مهلة تعديل العضو لعملياته',
                    style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800),
                  ),
                  SizedBox(height: 2),
                  Text(
                    'يُسمح قبل إقفال الوردية فقط، ويُحظر الحذف والعمليات الحساسة.',
                    style: TextStyle(fontSize: 11),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            DropdownButton<int>(
              value: kMemberSelfEditGraceOptions.contains(graceMinutes)
                  ? graceMinutes
                  : kDefaultMemberSelfEditGraceMinutes,
              underline: const SizedBox.shrink(),
              items: [
                for (final m in kMemberSelfEditGraceOptions)
                  DropdownMenuItem<int>(
                    value: m,
                    child: Text(
                      formatSelfEditGraceLabel(m),
                      style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700),
                    ),
                  ),
              ],
              onChanged: (val) async {
                if (val == null) return;
                await ref
                    .read(repoProvider)
                    .setSetting(kMemberSelfEditGraceMinutesKey, '$val');
                bump(ref);
                if (context.mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text(
                        'تم تحديث مهلة التعديل الذاتي إلى: ${formatSelfEditGraceLabel(val)}',
                      ),
                    ),
                  );
                }
              },
            ),
          ],
        ),
      ),
    );
  }
}
