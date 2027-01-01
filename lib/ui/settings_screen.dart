import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:share_plus/share_plus.dart';

import '../core/app_version.dart';
import '../core/business_activity.dart';
import '../core/db_init.dart' show isDesktop;
import '../core/factory_reset.dart';
import '../core/format.dart';
import '../core/keep_alive_service.dart';
import '../core/l10n.dart';
import '../core/models.dart';
import '../core/security.dart';
import '../core/sfx.dart';
import '../core/theme.dart';
import '../core/workspace_mode.dart';
import '../data/daily_harvest_service.dart';
import '../data/providers.dart';
import '../data/repository.dart';
import '../data/sync/account_workspace.dart';
import '../data/sync/auto_backup.dart';
import '../data/sync/cloud_join.dart';
import '../data/sync/device_id.dart';
import '../data/sync/firebase_auth_service.dart';
import '../data/sync/google_auth_service.dart';
import '../data/sync/workspace_service.dart';
import 'onboarding_screen.dart';
import 'splash.dart' show SplashScreen;
import 'trial_ui.dart' show SubscriptionDetailsSection;
import 'dialogs/inventory_reconcile_dialog.dart';
import 'update_section.dart';
import 'widgets/notification_readiness_row.dart';
import 'widgets/quick_tour_sheet.dart';
import 'account_section.dart';
import 'profile_dialog.dart' show showAccountProfileDialog;
import 'appearance_screen.dart';
import 'data_health_screen.dart';
import 'faq_screen.dart';
import 'join_approval_flow.dart' show startJoinApprovalFlow;
import 'legal_policy_screen.dart';
import 'package:url_launcher/url_launcher.dart';
import 'logout_flow.dart' show showLogoutRequestsSheet, showSecuredLogout;
import 'support_chat_screen.dart';
import 'widgets.dart';
import 'widgets/accounting_settings_sections.dart';
import '../core/cloud_config.dart';
import '../core/desktop.dart';
import '../core/diagnostic_logger.dart';
import '../core/platform_info.dart';
import '../data/update_service.dart';
import 'desktop_widgets.dart';

/// الإعدادات — نقل مفاتيح `settings.js` كاملة، مع حفظ صريح بزر واحد.
class SettingsScreen extends ConsumerStatefulWidget {
  const SettingsScreen({super.key});

  @override
  ConsumerState<SettingsScreen> createState() => _SettingsScreenState();
}

/// مفاتيح المؤسسة القابلة للتحرير النصي، بالترتيب المعروض.
const _orgFields = <(String, String, IconData, TextInputType?, int)>[
  ('businessName', 'اسم المؤسسة', Icons.business_outlined, null, 1),
  ('businessNameEn', 'الاسم بالإنجليزية', Icons.translate, null, 1),
  ('address', 'العنوان', Icons.location_on_outlined, null, 2),
  ('whatsapp', 'واتساب', Icons.chat_outlined, TextInputType.phone, 1),
  (
    'managerName',
    'اسم المسؤول (يظهر على السندات)',
    Icons.badge_outlined,
    null,
    1,
  ),
  ('voucherFooter', 'تذييل السند', Icons.notes_outlined, null, 2),
  (
    'defaultVoucherNotes',
    'ملاحظات وشروط افتراضية في السند',
    Icons.rule_outlined,
    null,
    2,
  ),
];

class _SettingsScreenState extends ConsumerState<SettingsScreen> {
  final _ctrls = <String, TextEditingController>{};
  bool _dirty = false;
  bool _saving = false;
  bool _loaded = false;
  bool _bioSupported = false;
  String _bioLabel = '…';

  @override
  void initState() {
    super.initState();
    _checkBiometrics();
  }

  /// (استرداد طارئ — 1) المالك الحالي يعيد الإدارة للمالك السابق طواعية
  /// بنقرة واحدة — يعمل حتى لو كانت أزرار الإدارة الأخرى لا تظهر.
  Future<String?> _promptSetLocalPin(BuildContext context) async {
    final c1 = TextEditingController();
    final c2 = TextEditingController();
    String? err;
    final savedPin = await showDialog<String>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) => AlertDialog(
          title: Text(ctx.tr('ضبط رمز PIN الاحتياطي')),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: c1,
                keyboardType: TextInputType.number,
                obscureText: true,
                maxLength: 6,
                decoration: InputDecoration(
                  labelText: ctx.tr('رمز جديد (4 إلى 6 أرقام)'),
                ),
              ),
              TextField(
                controller: c2,
                keyboardType: TextInputType.number,
                obscureText: true,
                maxLength: 6,
                decoration: InputDecoration(
                  labelText: ctx.tr('تأكيد الرمز'),
                  errorText: err,
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(ctx.tr('إلغاء', 'Cancel')),
            ),
            FilledButton(
              onPressed: () {
                final p1 = c1.text.trim();
                final p2 = c2.text.trim();
                final digitsOnly = RegExp(r'^\d{4,6}$');
                if (!digitsOnly.hasMatch(p1)) {
                  setS(() => err = ctx.tr('أدخل من 4 إلى 6 أرقام فقط'));
                  return;
                }
                if (p1 != p2) {
                  setS(() => err = ctx.tr('الرمزان غير متطابقين'));
                  return;
                }
                Navigator.pop(ctx, p1);
              },
              child: Text(ctx.tr('حفظ', 'Save')),
            ),
          ],
        ),
      ),
    );
    c1.dispose();
    c2.dispose();
    return savedPin;
  }

  Future<void> _handbackOwnership(BuildContext context, String prevName) async {
    if (ref.read(isVisitModeProvider) || ref.read(repoProvider).isVisitMode) {
      showSnack(context, 'وضع الزيارة للمعاينة فقط — أنهِ الزيارة لإجراء التعديلات', error: true);
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        icon: const Icon(Icons.assignment_return_outlined,
            color: Color(0xFFB45309), size: 40),
        title: Text(context.tr('إرجاع الإدارة للمالك السابق')),
        content: Text(
          ctx.tr(
            'ستعود ملكية مساحة العمل فوراً إلى «$prevName» ويصله إشعار: «لقد تم استلام صلاحية المدير وعادت إليك».\n\nسيتحول جهازك إلى عضو بدور «عرض فقط» (يمكن للمدير تغييره لاحقاً).\n\nهل تريد المتابعة؟',
            'Workspace ownership will immediately return to "$prevName", and they will be notified.\n\nYour device will switch to a View Only member role (can be changed later by the admin).\n\nContinue?',
          ),
          style: const TextStyle(height: 1.6),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(ctx.tr('إلغاء', 'Cancel')),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
                backgroundColor: const Color(0xFFB45309)),
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(ctx.tr('إرجاع الإدارة')),
          ),
        ],
      ),
    );
    if (ok != true) return;
    try {
      final name =
          await ref.read(repoProvider).handbackOwnershipToPreviousOwner();
      try {
        await ref.read(syncEngineProvider).forceSyncNow();
      } catch (_) {}
      bump(ref);
      Sfx.success();
      if (context.mounted) {
        showSnack(context,
            '✅ أُرجعت الإدارة إلى «$name» — وصله الإشعار وأنت الآن عضو.');
      }
    } catch (e) {
      if (context.mounted) {
        showSnack(context, 'تعذّر الإرجاع: $e', error: true);
      }
    }
  }

  /// (استرداد طارئ — 2) منشئ المساحة يسترد الملكية سيادياً: تحقق سحابي
  /// من creator.json ثم استعادة فورية + بث لكل الأجهزة وتحديث roster.
  Future<void> _creatorRecover(BuildContext context) async {
    if (ref.read(isVisitModeProvider) || ref.read(repoProvider).isVisitMode) {
      showSnack(context, 'وضع الزيارة للمعاينة فقط — أنهِ الزيارة لإجراء التعديلات', error: true);
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        icon: const Icon(Icons.workspace_premium,
            color: Color(0xFF7C3AED), size: 40),
        title: Text(context.tr('استرداد ملكية مساحة العمل')),
        content: Text(
          ctx.tr(
            'أنت منشئ هذه المساحة — سجلك محفوظ في السحابة بشكل دائم.\n\nسيتم التحقق من سجل المنشئ سحابياً ثم تستعيد الملكية فوراً: تصبح أنت المدير، ويتحول المالك الحالي إلى عضو، ويُبثّ التغيير لكل الأجهزة.\n\nهل تريد الاسترداد الآن؟',
            'You are the creator of this workspace — your record is permanently stored in the cloud.\n\nYour creator record will be verified, you will become admin again, the current owner becomes a member, and all devices will be updated.\n\nRecover ownership now?',
          ),
          style: const TextStyle(height: 1.6),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(ctx.tr('إلغاء', 'Cancel')),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
                backgroundColor: const Color(0xFF7C3AED)),
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(ctx.tr('استرداد الملكية')),
          ),
        ],
      ),
    );
    if (ok != true) return;
    try {
      try {
        await ref.read(repoProvider).creatorRecoverOwnership();
      } catch (_) {
        await ref.read(repoProvider).restoreManagerOwnership();
      }
      try {
        await ref.read(syncEngineProvider).forceSyncNow();
      } catch (_) {}
      bump(ref);
      Sfx.success();
      if (context.mounted) {
        showSnack(context, '✅ استُردت ملكية مساحة العمل — أنت المدير من جديد.');
      }
    } catch (e) {
      if (context.mounted) {
        showSnack(context, 'تعذّر الاسترداد: $e', error: true);
      }
    }
  }

  /// (صمام أمان) المدير السابق يسترجع الإدارة خلال 24 ساعة من تسليم
  /// متعثر — تأكيد صريح ثم استعادة محلية + بث سيادي لكل الأجهزة.
  Future<void> _reclaimOwnership(BuildContext context) async {
    if (ref.read(isVisitModeProvider) || ref.read(repoProvider).isVisitMode) {
      showSnack(context, 'وضع الزيارة للمعاينة فقط — أنهِ الزيارة لإجراء التعديلات', error: true);
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        icon: const Icon(Icons.settings_backup_restore_rounded,
            color: Color(0xFFB45309), size: 40),
        title: Text(context.tr('استرجاع إدارة الأجهزة')),
        content: Text(
          ctx.tr(
            'ستستعيد إدارة المنشأة والأجهزة وتصبح المدير من جديد، ويتحول الجهاز الذي سلّمته الإدارة إلى عضو.\n\nاستخدم هذا فقط إذا تعذّر تفعيل الإدارة على الجهاز الجديد.\n\nهل تريد المتابعة؟',
            'You will reclaim admin control of the workspace and devices, and the previously handed-over device will become a member.\n\nUse this only if admin activation failed on the new device.\n\nContinue?',
          ),
          style: const TextStyle(height: 1.6),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(ctx.tr('إلغاء', 'Cancel')),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
                backgroundColor: const Color(0xFFB45309)),
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(ctx.tr('استرجاع الإدارة')),
          ),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await ref.read(repoProvider).reclaimOwnership();
      try {
        await ref.read(syncEngineProvider).forceSyncNow();
      } catch (_) {}
      bump(ref);
      Sfx.success();
      if (context.mounted) {
        showSnack(context, '✅ استُرجعت الإدارة — أنت المدير من جديد.');
      }
    } catch (e) {
      if (context.mounted) {
        showSnack(context, 'تعذّر الاسترجاع: $e', error: true);
      }
    }
  }

  /// (دفعة 58 — متطلب 11) العضو يطلب مغادرة المجموعة: تأكيد ثم إرسال
  /// الطلب للسحابة — المدير يوافق فيُطرد الجهاز نظيفاً (شاهدة إبطال تصل
  /// عبر SSE فيعيد الجهاز نفسه مستقلاً تلقائياً).
  Future<void> _requestLeaveGroup(BuildContext context) async {
    if (ref.read(isVisitModeProvider) || ref.read(repoProvider).isVisitMode) {
      showSnack(context, 'وضع الزيارة للمعاينة فقط — أنهِ الزيارة لإجراء التعديلات', error: true);
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        icon: const Icon(Icons.logout, color: Colors.orange, size: 40),
        title: Text(context.tr('طلب مغادرة المجموعة')),
        content: Text(
          ctx.tr(
            'سيُرسل طلبك إلى مدير المجموعة. بعد موافقته تُحذف بيانات المجموعة من جهازك نهائياً ويعود جهازك مستقلاً.\n\nهل أنت متأكد؟',
            'Your request will be sent to the group admin. Once approved, group data will be permanently removed from this device and it will become standalone.\n\nAre you sure?',
          ),
          style: const TextStyle(height: 1.6),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(ctx.tr('إلغاء', 'Cancel')),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.orange),
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(ctx.tr('إرسال الطلب')),
          ),
        ],
      ),
    );
    if (ok != true) return;
    try {
      final repo = ref.read(repoProvider);
      final st = await repo.settings();
      final url = effectiveBackendUrl(st['cloudBackendUrl']);
      if (url.isEmpty) {
        if (context.mounted) {
          showSnack(context, 'لا يوجد اتصال سحابي مهيأ على هذا الجهاز.',
              error: true);
        }
        return;
      }
      // (3.71.0 — طلب لا يضل) المساحة الحتمية نفسها التي يرتبط بها محرك
      // المزامنة: الطلب كان يُكتب لمساحة شخصية ميتة فلا يراه المدير أبداً.
      // والمدير لا يرسل طلب مغادرة لنفسه — معلّق إلى الأبد بلا مُعتمِد.
      if (await repo.isWorkspaceOwner()) {
        if (context.mounted) {
          showSnack(context,
              'أنت مدير المنشأة — لا يوجد مدير أعلى ليوافق على مغادرتك. '
              'استخدم «تسليم الإدارة» أو «حل المجموعة» من إدارة الأجهزة.');
        }
        return;
      }
      final db = await repo.database;
      final ws = await ensureWorkspace(db, repo: repo);
      final ourId = await ensureDeviceId(repo);
      await CloudJoin.requestLeave(repo, backendUrl: url, workspaceId: ws);
      Sfx.success();
      if (!context.mounted) return;

      // فتح نافذة انتظار موافقة المدير والمراقبة اللحظية للقرار
      await showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (dctx) => _LeavePendingDialog(
          backendUrl: url,
          workspaceId: ws,
          deviceId: ourId,
          repo: repo,
          ref: ref,
        ),
      );
    } catch (e) {
      if (context.mounted) {
        showSnack(context, 'تعذّر إرسال الطلب: $e', error: true);
      }
    }
  }

  Future<void> _checkBiometrics() async {
    final ok = await Security.biometricsAvailable();
    final label = await Security.availableLabel();
    if (mounted) {
      setState(() {
        _bioSupported = ok;
        _bioLabel = label;
      });
    }
  }

  /// نملأ الحقول مرة واحدة فقط حتى لا يُمحى ما يكتبه المستخدم عند التحديث.
  void _hydrate(Map<String, String> st) {
    if (_loaded) return;
    for (final f in _orgFields) {
      _ctrls[f.$1] = TextEditingController(text: st[f.$1] ?? '');
    }
    _ctrls['labelOweUs'] = TextEditingController(
      text: st['labelOweUs'] ?? 'عليه',
    );
    _ctrls['labelOweThem'] = TextEditingController(
      text: st['labelOweThem'] ?? 'له',
    );
    for (final c in _ctrls.values) {
      c.addListener(() {
        if (!_dirty && mounted) setState(() => _dirty = true);
      });
    }
    _loaded = true;
  }

  @override
  void dispose() {
    for (final c in _ctrls.values) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _saveAll() async {
    if (ref.read(isVisitModeProvider) || ref.read(repoProvider).isVisitMode) {
      if (mounted) {
        showSnack(context, 'وضع الزيارة للمعاينة فقط — أنهِ الزيارة لحفظ الإعدادات', error: true);
      }
      return;
    }
    setState(() => _saving = true);
    try {
      final repo = ref.read(repoProvider);
      for (final e in _ctrls.entries) {
        await repo.setSyncedSetting(e.key, e.value.text.trim());
      }
      final stAfter = await repo.settings();
      final url = effectiveBackendUrl(stAfter['cloudBackendUrl']);
      if (url.isNotEmpty) {
        unawaited(AutoBackupService.silentWorkspaceBackup(repo, force: true));
      }
      await repo.logActivity('حفظ الإعدادات', 'settings', '');
      bump(ref);
      if (!mounted) return;
      setState(() {
        _saving = false;
        _dirty = false;
      });
      showSnack(context, 'تم حفظ الإعدادات ✅');
    } catch (e) {
      if (mounted) {
        setState(() => _saving = false);
        showSnack(context, 'تعذّر حفظ الإعدادات: $e', error: true);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(appLocaleProvider);
    final isVisit = ref.watch(isVisitModeProvider);
    final settings = ref.watch(settingsProvider);

    return settings.when(
      loading: () => Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const CircularProgressIndicator(),
              const SizedBox(height: 12),
              Text(context.tr('جارٍ تحميل الإعدادات…')),
            ],
          ),
        ),
      ),
      error: (e, _) => Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              EmptyState(
                icon: Icons.error_outline,
                title: 'تعذّر تحميل الإعدادات',
                message:
                    '${e.toString().length > 200 ? '${e.toString().substring(0, 200)}…' : e}',
              ),
              const SizedBox(height: 12),
              FilledButton.icon(
                onPressed: () => bump(ref),
                icon: const Icon(Icons.refresh),
                label: Text(context.tr('إعادة المحاولة', 'Retry')),
              ),
            ],
          ),
        ),
      ),
      data: (st) {
        _hydrate(st);
        return Stack(
          children: [
            _SettingsHome(
              pageCount: 6,
              pageBuilder: (subCtx, subRef, index) => _buildSettingsPage(
                subCtx,
                subRef,
                index,
                fallbackSettings: st,
              ),
              onSave: isVisit ? null : _saveAll,
              saving: _saving,
              isSaving: () => _saving,
            ),
            // شريط حفظ عائم يظهر فور أي تعديل غير محفوظ.
            if (_dirty && !isVisit)
              Positioned(
                left: 12,
                right: 12,
                bottom: 12,
                child: Material(
                  elevation: 6,
                  borderRadius: BorderRadius.circular(16),
                  color: AppColors.primaryOf(context),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(16),
                    onTap: _saving ? null : _saveAll,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 14,
                      ),
                      child: Row(
                        children: [
                          const Icon(Icons.save_outlined, color: Colors.white),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              context.tr('لديك تعديلات غير محفوظة'),
                              style: const TextStyle(
                                color: Colors.white,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                          Text(
                            context.tr(_saving ? 'جارٍ الحفظ…' : 'حفظ الآن'),
                            style: const TextStyle(
                              color: Colors.white,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }

  /// (Fix 2) يبني القسم الفرعي المطلوب حيّاً داخل Consumer خاص بالصفحة الفرعية
  /// حتى ينعكس كل تبديل Switch/خيار فوراً دون الخروج من الصفحة والعودة.
  Widget _buildSettingsPage(
    BuildContext context,
    WidgetRef ref,
    int pageIndex, {
    required Map<String, String> fallbackSettings,
  }) {
        ref.watch(appLocaleProvider);
        ref.watch(currentUserProvider);
        ref.watch(restaurantAccountingModeProvider);
        final isVisit = ref.watch(isVisitModeProvider);
        final st = ref.watch(settingsProvider).valueOrNull ?? fallbackSettings;
        final currencies = ref.watch(currenciesProvider).valueOrNull ?? [];
        final isRestaurant =
            isRestaurantBusinessActivity(st['businessActivity']);
        final isPharmacy =
            isPharmacyBusinessActivity(st['businessActivity']);
        // جهاز العضو داخل مجموعة لا يعدّل بيانات المؤسسة — المجموعة حساب
        // واحد وبياناتها بيد المدير فقط، لذا نخفي القسم بالكامل.
        final wsMode =
            ref.watch(workspaceModeProvider).valueOrNull ?? 'standalone';
        final wsOwner = ref.watch(isOwnerProvider).valueOrNull ?? true;
        final canEditOrg = wsMode == 'standalone' || wsOwner;
        // (دفعة 58 — متطلب 8) الإعدادات الحساسة (المزامنة/قاعدة البيانات)
        // للمالك أو من دوره «مدير» فقط — تُخفى تماماً عن بقية الأدوار.
        final userRole = ref.watch(deviceRoleProvider).valueOrNull?.role;
        // (دفعة 65) نوع الحساب: فردي أم مؤسسة. توافق خلفي — من لا يملك
        // المفتاح (مستخدم سابق) يُستنتج نوعه من نمط مساحة العمل بدل أن
        // يُخفى عنه قسم المجموعة الذي يستخدمه فعلاً.
        final storedType = (st['account.type'] ?? '').toString().trim();
        final isCloudProvisioned =
            (st['cloudWorkspaceProvisioned'] ?? '').toString().trim() == '1';
        final hasEmailLinked =
            (st['account.email'] ?? '').toString().trim().isNotEmpty &&
                (isCloudProvisioned || wsMode != 'standalone');
        final accountType = hasEmailLinked
            ? 'enterprise'
            : (storedType.isNotEmpty
                ? (isLocalStandaloneAccountType(storedType)
                    ? 'individual'
                    : storedType)
                : (wsMode == 'standalone' ? 'individual' : 'enterprise'));
        final isIndividual =
            isLocalStandaloneAccountType(accountType) || accountType != 'enterprise';
        // (3.70.0 — إعادة التصميم) تبويبات وبطاقات نقر مستقلة مصنّفة —
        // بلا قوائم منسدلة متداخلة (ExpansionTile) إطلاقاً.
        // (3.98.34) شاشة الإعدادات: قائمة بطاقات عمودية — كل قسم صفحة
        // مستقلة، ولا شريط تبويبات أفقي ولا تكرار لبطاقات المظهر.
        final pageBodies = <Widget>[
                        // [صفحة بيانات المؤسسة]
                        _tabPage([
                          if (canEditOrg)
                            _Collapsible(
                              title: 'بيانات المؤسسة',
                              icon: Icons.storefront_outlined,
                              color: AppColors.primaryOf(context),
                              initiallyExpanded: true,
                              children: [
                                for (final f in _orgFields)
                                  Padding(
                                    padding: const EdgeInsets.only(bottom: 10),
                                    child: TextField(
                                      controller: _ctrls[f.$1],
                                      enabled: !isVisit,
                                      keyboardType: f.$4,
                                      maxLines: f.$5,
                                      decoration: InputDecoration(
                                        labelText: context.tr(f.$2),
                                        prefixIcon: Icon(f.$3, size: 18),
                                        isDense: true,
                                      ),
                                    ),
                                  ),
                                Container(
                                  margin: const EdgeInsets.only(top: 4),
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 12, vertical: 10),
                                  decoration: BoxDecoration(
                                    color: Theme.of(context)
                                        .colorScheme
                                        .surfaceContainerHighest
                                        .withValues(alpha: 0.55),
                                    borderRadius: BorderRadius.circular(10),
                                    border: Border.all(
                                        color: Theme.of(context).dividerColor),
                                  ),
                                  child: Row(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      const Icon(Icons.verified_user_outlined,
                                          size: 18, color: Color(0xFF0284C7)),
                                      const SizedBox(width: 8),
                                      Expanded(
                                        child: Text(
                                          (isIndividual && wsMode == 'standalone')
                                              ? context.tr('في الوضع المحلي المستقل، تُحفظ بيانات المنشأة محلياً على هذا الجهاز؛ وتعتمد الفواتير وكشوفات الحساب رقم الواتساب تلقائياً عند عدم وجود رقم آخر.')
                                              : context.tr('البريد الإلكتروني ورقم الهاتف الأساسي للحساب محميان ومرتبطان بالهوية السحابية ولا يُعدّلان من هنا؛ وتعتمد الفواتير وكشوفات الحساب رقم الواتساب تلقائياً عند عدم وجود رقم آخر.'),
                                          style: const TextStyle(
                                              fontSize: 11.5, height: 1.45),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            )
                          else
                            const EmptyState(
                              icon: Icons.storefront_outlined,
                              title: 'بيانات المؤسسة غير قابلة للتعديل',
                              message:
                                  'هذا القسم متاح لمالك المنشأة أو المدير فقط.',
                            ),
                        ]),
                        // [بطاقة الفواتير ونقطة البيع]
                        _tabPage([
                          _Collapsible(
                            title: 'العملة والترقيم',
                            icon: Icons.currency_exchange,
                            color: AppColors.primary2,
                            children: [
                              ListTile(
                                contentPadding: EdgeInsets.zero,
                                enabled: !isVisit,
                                title: Text(context.tr('العملة الافتراضية')),
                                subtitle: Text(st['defaultCurrency'] ?? 'YER'),
                                trailing: Icon(Directionality.of(context) == TextDirection.ltr ? Icons.chevron_right : Icons.chevron_left),
                                onTap: isVisit
                                    ? null
                                    : () async {
                                        final v =
                                            await showModalBottomSheet<String>(
                                          context: context,
                                          builder: (_) => SafeArea(
                                            child: ListView(
                                              shrinkWrap: true,
                                              children: [
                                                for (final c in currencies)
                                                  ListTile(
                                                    title: Text(
                                                        '${c.symbol}  ${c.name}'),
                                                    onTap: () => Navigator.pop(
                                                        context, c.code),
                                                  ),
                                              ],
                                            ),
                                          ),
                                        );
                                        if (v != null) {
                                          await ref
                                              .read(repoProvider)
                                              .setSyncedSetting(
                                                  'defaultCurrency', v);
                                          bump(ref);
                                        }
                                      },
                              ),
                            ],
                          ),
                          const SizedBox(height: 18),
                          _Collapsible(
                            title: 'المبيعات والسندات',
                            icon: Icons.receipt_long_outlined,
                            color: isRestaurant
                                ? AppColors.primaryOf(context)
                                : const Color(0xFF0EA5E9),
                            initiallyExpanded: true,
                            children: [
                              if (isRestaurant && canEditOrg) ...[
                                SwitchListTile(
                                  contentPadding: EdgeInsets.zero,
                                  secondary: Icon(
                                    Icons.account_balance_wallet_outlined,
                                    color: AppColors.primaryOf(context),
                                  ),
                                  title: Text(context.tr('تفعيل وضع المحاسبة')),
                                  subtitle: Text(
                                    context.tr('إظهار القوائم والدفاتر المحاسبية والتقارير التفصيلية وسندات القبض والصرف بجانب نقطة البيع (مخفي افتراضياً لنشاط المأكولات)'),
                                  ),
                                  value: (st[kRestaurantAccountingModeKey] ?? '0') == '1',
                                  onChanged: isVisit
                                      ? null
                                      : (v) async {
                                          await ref
                                              .read(repoProvider)
                                              .setSyncedSetting(
                                                kRestaurantAccountingModeKey,
                                                v ? '1' : '0',
                                              );
                                          bump(ref);
                                          if (context.mounted) {
                                            showSnack(
                                              context,
                                              v
                                                  ? 'تم تفعيل وضع المحاسبة وإظهار القوائم المحاسبية'
                                                  : 'تم إخفاء وضع المحاسبة والعودة لوضع نقطة البيع',
                                            );
                                          }
                                        },
                                ),
                                const Divider(height: 1),
                                SwitchListTile(
                                  contentPadding: EdgeInsets.zero,
                                  secondary: Icon(
                                    Icons.receipt_long_rounded,
                                    color: AppColors.primaryOf(context),
                                  ),
                                  title: Text(
                                    context.tr('تقسيم الفواتير الحرارية حسب الأقسام + فاتورة الزبون'),
                                  ),
                                  subtitle: Text(
                                    context.tr('عند وجود أصناف من أكثر من قسم في الفاتورة، يتم إصدار تذكرة مستقلة لكل قسم مع إرفاق فاتورة الزبون المجمّعة بشكل تسلسلي دون تكرار خصم المخزون'),
                                  ),
                                  value: (st[kRestaurantSplitPrintBySectionKey] ?? '1') != '0',
                                  onChanged: isVisit
                                      ? null
                                      : (v) async {
                                          await ref
                                              .read(repoProvider)
                                              .setSyncedSetting(
                                                kRestaurantSplitPrintBySectionKey,
                                                v ? '1' : '0',
                                              );
                                          bump(ref);
                                          if (context.mounted) {
                                            showSnack(
                                              context,
                                              v
                                                  ? 'تم تفعيل التقسيم التلقائي للفواتير حسب الأقسام'
                                                  : 'تم إيقاف التقسيم والاكتفاء بفاتورة الزبون المجمّعة',
                                            );
                                          }
                                        },
                                ),
                                if ((st[kRestaurantSplitPrintBySectionKey] ?? '1') != '0') ...[
                                  const Divider(height: 1),
                                  ListTile(
                                    contentPadding: EdgeInsets.zero,
                                    leading: const Icon(Icons.low_priority_rounded),
                                    title: Text(context.tr('ترتيب الطباعة التسلسلية')),
                                    subtitle: Text(
                                      (st[kRestaurantSplitPrintOrderKey] ?? 'sections_first') ==
                                              'customer_first'
                                          ? context.tr('الترتيب المعتمد: تُطبع فاتورة الزبون المجمّعة أولاً ثم تذاكر الأقسام بالتتابع')
                                          : context.tr('الترتيب المعتمد: تُطبع تذاكر الأقسام أولاً بالتتابع ثم فاتورة الزبون المجمّعة في النهاية'),
                                    ),
                                    trailing: DropdownButton<String>(
                                      value: (st[kRestaurantSplitPrintOrderKey] ?? 'sections_first') ==
                                              'customer_first'
                                          ? 'customer_first'
                                          : 'sections_first',
                                      underline: const SizedBox.shrink(),
                                      items: [
                                        DropdownMenuItem(
                                          value: 'sections_first',
                                          child: Text(context.tr('الأقسام أولاً ثم الزبون')),
                                        ),
                                        DropdownMenuItem(
                                          value: 'customer_first',
                                          child: Text(context.tr('الزبون أولاً ثم الأقسام')),
                                        ),
                                      ],
                                      onChanged: isVisit
                                          ? null
                                          : (v) async {
                                              if (v == null) return;
                                              await ref
                                                  .read(repoProvider)
                                                  .setSyncedSetting(
                                                    kRestaurantSplitPrintOrderKey,
                                                    v,
                                                  );
                                              bump(ref);
                                            },
                                    ),
                                  ),
                                ],
                                const Divider(height: 1),
                              ],
                              ListTile(
                                contentPadding: EdgeInsets.zero,
                                leading: const Icon(Icons.swap_horiz),
                                title: Text(context.tr('نوع العملية الافتراضي')),
                                dense: true,
                                trailing: DropdownButton<String>(
                                  value: st['defaultOp'] ?? 'inflow',
                                  underline: const SizedBox.shrink(),
                                  items: [
                                    DropdownMenuItem(
                                      value: 'inflow',
                                      child: Text(context.tr('قبض (مبيعة/دفعة)')),
                                    ),
                                    DropdownMenuItem(
                                      value: 'debit',
                                      child: Text(context.tr('عليه (دين آجل)')),
                                    ),
                                    DropdownMenuItem(
                                      value: 'outflow',
                                      child: Text(context.tr('صرف')),
                                    ),
                                    DropdownMenuItem(
                                      value: 'credit',
                                      child: Text(context.tr('له (دائن)')),
                                    ),
                                    DropdownMenuItem(
                                      value: 'revenue',
                                      child: Text(context.tr('إيراد')),
                                    ),
                                    DropdownMenuItem(
                                      value: 'expense',
                                      child: Text(context.tr('مصروف')),
                                    ),
                                  ],
                                  onChanged: isVisit
                                      ? null
                                      : (v) async {
                                          if (v == null) return;
                                          await ref
                                              .read(repoProvider)
                                              .setSetting('defaultOp', v);
                                          bump(ref);
                                        },
                                ),
                              ),
                              if (!isRestaurant) ...[
                                const Divider(height: 1),
                                SwitchListTile(
                                  contentPadding: EdgeInsets.zero,
                                  secondary:
                                      const Icon(Icons.inventory_2_outlined),
                                  title: Text(context.tr('تنبيه انخفاض المخزون')),
                                  dense: true,
                                  value: (st['warnLowStock'] ?? '1') == '1',
                                  onChanged: isVisit
                                      ? null
                                      : (v) async {
                                          await ref
                                              .read(repoProvider)
                                              .setSyncedSetting(
                                                  'warnLowStock', v ? '1' : '0');
                                          bump(ref);
                                        },
                                ),
                                SwitchListTile(
                                  contentPadding: EdgeInsets.zero,
                                  secondary:
                                      const Icon(Icons.trending_down_rounded),
                                  dense: true,
                                  title: Text(context.tr('البيع عند نفاد المخزون')),
                                  value:
                                      (st['allowNegativeStock'] ?? '0') == '1',
                                  onChanged: isVisit
                                      ? null
                                      : (v) async {
                                          await ref
                                              .read(repoProvider)
                                              .setSyncedSetting(
                                                  'allowNegativeStock', v ? '1' : '0');
                                          bump(ref);
                                        },
                                ),
                              ],
                              // القفل التاريخي للتدقيق: منع غير المدير من تعديل/حذف
                              // سجلات مالية أقدم من المدة المحددة (0 = معطل).
                              ListTile(
                                contentPadding: EdgeInsets.zero,
                                enabled: !isVisit,
                                leading: const Icon(Icons.lock_clock_outlined),
                                title:
                                    Text(context.tr('قفل السجلات المالية القديمة')),
                                dense: true,
                                subtitle: Text(
                                  (int.tryParse(st['auditLockDays'] ?? '0') ??
                                              0) <=
                                          0
                                      ? context.tr('معطّل')
                                      : context.tr('أقدم من ${st['auditLockDays']} يوم', 'Older than ${st['auditLockDays']} days'),
                                  style: const TextStyle(fontSize: 11.5),
                                ),
                                trailing: Icon(Directionality.of(context) == TextDirection.ltr ? Icons.chevron_right : Icons.chevron_left),
                                onTap: isVisit
                                    ? null
                                    : () async {
                                        final v = await showQuickAmountPad(
                                          context,
                                          title: context.tr('مدة القفل بالأيام (0 = تعطيل)'),
                                          initial: double.tryParse(
                                              st['auditLockDays'] ?? '0'),
                                          hint: context.tr('مثال: 30'),
                                        );
                                        if (v == null) return;
                                        await ref
                                            .read(repoProvider)
                                            .setSyncedSetting(
                                                'auditLockDays',
                                                '${v.toInt().clamp(0, 3650)}');
                                        bump(ref);
                                      },
                              ),
                              const Divider(height: 1),
                              ListTile(
                                contentPadding: EdgeInsets.zero,
                                enabled: !isVisit,
                                leading: const Icon(Icons.pin_outlined),
                                title: Text(context.tr('رمز مشرف نقطة البيع')),
                                dense: true,
                                subtitle: Text(
                                  (st['pos.master_pin'] ?? '').trim().isEmpty
                                      ? context.tr('غير معيّن')
                                      : context.tr('مُعيّن'),
                                  style: const TextStyle(fontSize: 11.5),
                                ),
                                trailing: Icon(Directionality.of(context) == TextDirection.ltr ? Icons.chevron_right : Icons.chevron_left),
                                onTap: isVisit
                                    ? null
                                    : () async {
                                        final repo = ref.read(repoProvider);
                                        if (!await repo.isWorkspaceOwner()) {
                                          if (!context.mounted) return;
                                          showSnack(
                                            context,
                                            'تعيين رمز مشرف نقطة البيع متاح لمالك المنشأة فقط',
                                            error: true,
                                          );
                                          return;
                                        }
                                        if (!context.mounted) return;
                                        final hasExistingPin =
                                            (st['pos.master_pin'] ?? '').trim().isNotEmpty;
                                        final ctrl = TextEditingController();
                                        final saved = await showDialog<String>(
                                          context: context,
                                          builder: (ctx) => AlertDialog(
                                            title: Text(context.tr('رمز مشرف نقطة البيع')),
                                            content: TextField(
                                              controller: ctrl,
                                              obscureText: true,
                                              keyboardType: TextInputType.number,
                                              maxLength: 8,
                                              autofocus: true,
                                              decoration: InputDecoration(
                                                labelText: hasExistingPin
                                                    ? ctx.tr('رمز سري جديد (4–8 أرقام)')
                                                    : ctx.tr('الرمز السري الجديد (4 أرقام على الأقل)'),
                                                hintText: hasExistingPin
                                                    ? ctx.tr('محفوظ ومشفّر — أدخل رمزاً جديداً للتغيير')
                                                    : null,
                                                border: const OutlineInputBorder(),
                                              ),
                                            ),
                                            actions: [
                                              TextButton(
                                                onPressed: () => Navigator.pop(ctx),
                                                child: Text(ctx.tr('إلغاء', 'Cancel')),
                                              ),
                                              if (hasExistingPin)
                                                TextButton(
                                                  onPressed: () => Navigator.pop(ctx, ''),
                                                  style: TextButton.styleFrom(
                                                    foregroundColor: Colors.redAccent,
                                                  ),
                                                  child: Text(ctx.tr('إيقاف الرمز')),
                                                ),
                                              FilledButton(
                                                onPressed: () {
                                                  final val = ctrl.text.trim();
                                                  if (val.length < 4) {
                                                    showSnack(
                                                      ctx,
                                                      'يجب أن يتكون الرمز من 4 أرقام على الأقل',
                                                      error: true,
                                                    );
                                                    return;
                                                  }
                                                  Navigator.pop(ctx, val);
                                                },
                                                child: Text(ctx.tr('حفظ', 'Save')),
                                              ),
                                            ],
                                          ),
                                        );
                                        ctrl.dispose();
                                        if (saved != null) {
                                          await repo.setPosMasterPin(saved);
                                          bump(ref);
                                          if (context.mounted) {
                                            showSnack(
                                              context,
                                              saved.isEmpty
                                                  ? 'تم إيقاف رمز مشرف نقطة البيع'
                                                  : 'تم تحديث رمز مشرف نقطة البيع وتشفيره بنجاح ✅',
                                            );
                                          }
                                        }
                                      },
                              ),
                            ],
                          ),
                          InvoiceSettingsSections(
                            settings: st,
                            enabled: !isVisit,
                          ),
                        ]),
                        // [بطاقة الأمان والنسخ الاحتياطي وإعادة الضبط]
                        _tabPage([
                          _Collapsible(
                            title: 'الأمان والخصوصية',
                            icon: Icons.lock_outline,
                            color: const Color(0xFFE11D48),
                            children: [
                                SwitchListTile(
                                contentPadding: EdgeInsets.zero,
                                secondary: const Icon(Icons.fingerprint),
                                title: Text(context.tr('فتح التطبيق بالبصمة')),
                                dense: true,
                                subtitle: Text(
                                  _bioSupported ? _bioLabel : context.tr('غير متاحة بالجهاز'),
                                  style: const TextStyle(fontSize: 11.5),
                                ),
                                value: _bioSupported &&
                                    (st['biometric'] ?? '0') == '1',
                                onChanged: (!_bioSupported || isVisit)
                                    ? null
                                    : (v) async {
                                        final repo = ref.read(repoProvider);
                                        if (v) {
                                          final ok =
                                              await Security.authenticate(
                                            reason: context.tr('أكّد بصمتك لتفعيل القفل'),
                                          );
                                          if (!ok) {
                                            if (context.mounted) {
                                              showSnack(
                                                  context, 'لم يتم التحقق');
                                            }
                                            return;
                                          }
                                          final hasPin =
                                              (st['app.local_pin_hash'] ?? '')
                                                  .trim()
                                                  .isNotEmpty;
                                          final hasPw =
                                              (st['password_hash'] ?? '')
                                                      .trim()
                                                      .isNotEmpty ||
                                                  (st['account.passwordHash'] ??
                                                          '')
                                                      .trim()
                                                      .isNotEmpty;
                                          if (!hasPin && !hasPw) {
                                            if (!context.mounted) return;
                                            final savedPin = await _promptSetLocalPin(context);
                                            if (savedPin == null || savedPin.isEmpty) {
                                              if (context.mounted) {
                                                showSnack(
                                                  context,
                                                  'يجب تعيين رمز PIN احتياطي (4–6 أرقام) أولاً قبل تفعيل البصمة.',
                                                  error: true,
                                                );
                                              }
                                              return;
                                            }
                                            await repo.setSetting(
                                              'app.local_pin_hash',
                                              Security.hash(savedPin),
                                            );
                                          }
                                        }
                                        await repo.setSetting(
                                            'biometric', v ? '1' : '0');
                                        bump(ref);
                                      },
                              ),
                              const Divider(height: 1),
                              ListTile(
                                contentPadding: EdgeInsets.zero,
                                enabled: !isVisit,
                                leading: const Icon(Icons.pin_outlined),
                                title: Text(context.tr('رمز PIN احتياطي لفتح القفل')),
                                subtitle: Text(
                                  (st['app.local_pin_hash'] ?? '')
                                          .trim()
                                          .isNotEmpty
                                      ? context.tr('مفعّل — يُستخدم كبديل آمن إذا تعذّرت البصمة')
                                      : context.tr('غير مضبوط — يُنصح بتعيين رمز من 4 إلى 6 أرقام'),
                                ),
                                trailing: (st['app.local_pin_hash'] ?? '')
                                        .trim()
                                        .isNotEmpty
                                    ? TextButton(
                                        onPressed: isVisit
                                            ? null
                                            : () async {
                                                await ref
                                                    .read(repoProvider)
                                                    .setSetting(
                                                      'app.local_pin_hash',
                                                      '',
                                                    );
                                                bump(ref);
                                                if (context.mounted) {
                                                  showSnack(
                                                    context,
                                                    'تم إزالة رمز PIN الاحتياطي',
                                                  );
                                                }
                                              },
                                        child: Text(context.tr('إزالة')),
                                      )
                                    : null,
                                onTap: isVisit
                                    ? null
                                    : () async {
                                        final repo = ref.read(repoProvider);
                                        final savedPin =
                                            await _promptSetLocalPin(context);
                                        if (savedPin != null &&
                                            savedPin.isNotEmpty) {
                                          await repo.setSetting(
                                            'app.local_pin_hash',
                                            Security.hash(savedPin),
                                          );
                                          bump(ref);
                                          if (context.mounted) {
                                            showSnack(
                                              context,
                                              'تم حفظ رمز PIN الاحتياطي بنجاح ✅',
                                            );
                                          }
                                        }
                                      },
                              ),
                              const Divider(height: 1),
                              SwitchListTile(
                                contentPadding: EdgeInsets.zero,
                                secondary:
                                    const Icon(Icons.lock_clock_outlined),
                                dense: true,
                                title: Text(context.tr('القفل عند التصغير')),
                                value: (st['autoLock'] ?? '0') == '1',
                                onChanged: (isVisit || (st['biometric'] ?? '0') != '1')
                                    ? null
                                    : (v) async {
                                        await ref.read(repoProvider).setSetting(
                                            'autoLock', v ? '1' : '0');
                                        bump(ref);
                                      },
                              ),
                              const Divider(height: 1),
                              ListTile(
                                contentPadding: EdgeInsets.zero,
                                enabled: !isVisit,
                                leading: const Icon(Icons.password_rounded, color: Color(0xFF0284C7)),
                                dense: true,
                                title: Text(context.tr('تغيير كلمة المرور'), style: const TextStyle(fontWeight: FontWeight.w700)),
                                trailing: const Icon(Icons.arrow_forward_ios_rounded, size: 16),
                                onTap: isVisit
                                    ? null
                                    : () => _showChangePasswordDialog(context),
                              ),
                            ],
                          ),
                          // (3.70 — المرحلة 3) النسخ الاحتياطي التلقائي المجدول:
                          // محصور حصراً بمدير المنشأة (Owner / Admin) والحساب الفردي المستقل،
                          // ويُخفى بالكامل عن واجهات الكاشير والموظفين وأجهزة الأعضاء.
                          if (wsMode != 'member' &&
                              userRole != UserRole.cashier &&
                              userRole != UserRole.dataentry &&
                              userRole != UserRole.viewer &&
                              userRole != UserRole.accountant &&
                              (canEditOrg || isIndividual)) ...[
                            const SizedBox(height: 18),
                            const _AutoBackupSection(),
                          ],
                          const SizedBox(height: 18),
                          // دمج وظائف الحذف والتعيين تحت اسم "إعادة الضبط والحذف"
                          _Collapsible(
                            title: 'إعادة الضبط والحذف',
                            icon: Icons.warning_amber_rounded,
                            color: const Color(0xFFDC2626),
                            initiallyExpanded: false,
                            children: [
                              if (isIndividual && wsMode == 'standalone')
                                const _DeleteAccountTile(),
                              if (canEditOrg) ...[
                                _GroupWipeTile(),
                                const SizedBox(height: 8),
                                const _DissolveGroupTile(),
                              ],
                              if (isDesktop) ...[
                                const SizedBox(height: 8),
                                const _FactoryResetTile(),
                              ],
                            ],
                          ),
                          const SizedBox(height: 12),
                          // (3.98.34) تسجيل الخروج انتقل من صفحة المظهر إلى هنا.
                          Card(
                            child: ListTile(
                              leading: const Icon(
                                Icons.logout_rounded,
                                color: Colors.redAccent,
                              ),
                              title: Text(
                                context.tr('تسجيل الخروج'),
                                style: const TextStyle(
                                  fontWeight: FontWeight.w700,
                                  color: Colors.redAccent,
                                ),
                              ),
                              subtitle: Text(
                                context.tr('إنهاء الجلسة الحالية وإغلاق قاعدة البيانات والعودة لشاشة البداية'),
                                style: const TextStyle(fontSize: 12),
                              ),
                              trailing: const Icon(Icons.chevron_left,
                                  color: Colors.redAccent),
                              onTap: () => showSecuredLogout(ref),
                            ),
                          ),
                          const SizedBox(height: 18),
                        ]),
                        // [بطاقة إدارة النظام والمزامنة]
                        _tabPage([
                          // (استرداد طارئ — 1) «إرجاع الإدارة للمالك السابق»: بطاقة
                          // بارزة أعلى الإعدادات على جهاز المالك الحالي (المستلم في
                          // تسليم سابق) — مقصودة خارج أقسام الإدارة حتى تظهر حتى لو
                          // تعطلت واجهات الإدارة على الأجهزة القديمة (أندرويد 7).
                          if (ref.watch(handbackTargetProvider).valueOrNull
                              case final String prevName) ...[
                            Card(
                              color: const Color(0xFFB45309)
                                  .withValues(alpha: .08),
                              child: ListTile(
                                enabled: !isVisit,
                                leading: const Icon(
                                    Icons.assignment_return_outlined,
                                    color: Color(0xFFB45309)),
                                title: Text(
                                  context.tr('إرجاع إدارة مساحة العمل للمالك السابق'),
                                  style: const TextStyle(fontWeight: FontWeight.w800),
                                ),
                                subtitle: Text(
                                  context.tr('أنت المدير الحالي بعد تسليم سابق. بنقرة واحدة تعود الإدارة إلى «$prevName» ويصله إشعار فوري.', 'You are the current admin after a previous handover. Return admin to "$prevName" in one tap with an instant notification.'),
                                  style: const TextStyle(
                                      fontSize: 11.5, height: 1.5),
                                ),
                                trailing: Icon(Directionality.of(context) == TextDirection.ltr ? Icons.chevron_right : Icons.chevron_left),
                                onTap: isVisit
                                    ? null
                                    : () => _handbackOwnership(context, prevName),
                              ),
                            ),
                            const SizedBox(height: 12),
                          ],
                          // 1. الحساب والاشتراك (Google + الاشتراك المدمج مع زر التحقق)
                          if ((wsOwner || wsMode == 'standalone') &&
                              !isIndividual &&
                              hasEmailLinked) ...[
                            const _Collapsible(
                              title: 'الحساب والاشتراك',
                              icon: Icons.account_circle_outlined,
                              color: Color(0xFF059669),
                              children: [
                                AccountSection(),
                                SizedBox(height: 8),
                                SubscriptionDetailsSection(),
                              ],
                            ),
                            const SizedBox(height: 12),
                          ],
                          // 2. الإشعارات والأدوات السريعة
                          _Collapsible(
                            title: 'الإشعارات والأدوات السريعة',
                            icon: Icons.notifications_active_outlined,
                            color: const Color(0xFF0284C7),
                            children: [
                              if (wsMode != 'standalone' &&
                                  wsMode != 'member' &&
                                  wsOwner &&
                                  !isIndividual) ...[
                                SwitchListTile(
                                  dense: true,
                                  contentPadding: EdgeInsets.zero,
                                  secondary: const Icon(
                                    Icons.notifications_active_outlined,
                                    color: Color(0xFF059669),
                                  ),
                                  title: Text(context.tr('إشعارات عمليات الأجهزة')),
                                  value: (st['notify.ownerAllPeerOps'] ?? '1') ==
                                      '1',
                                  onChanged: isVisit
                                      ? null
                                      : (v) async {
                                          await ref
                                              .read(repoProvider)
                                              .setSetting(
                                                'notify.ownerAllPeerOps',
                                                v ? '1' : '0',
                                              );
                                          bump(ref);
                                        },
                                ),
                                const Divider(height: 1),
                              ],
                              const _DailyAndShiftNotificationsSection(),
                              if (wsMode != 'standalone' &&
                                  wsMode != 'member' &&
                                  wsOwner &&
                                  !isIndividual) ...[
                                const Divider(height: 1),
                                ListTile(
                                  dense: true,
                                  contentPadding: EdgeInsets.zero,
                                  enabled: !isVisit,
                                  leading: const Icon(
                                    Icons.fact_check_outlined,
                                    color: Color(0xFF0284C7),
                                  ),
                                  title: Text(context.tr('طلبات خروج الموظفين')),
                                  trailing: Icon(Directionality.of(context) == TextDirection.ltr ? Icons.chevron_right : Icons.chevron_left),
                                  onTap: isVisit
                                      ? null
                                      : () => showLogoutRequestsSheet(ref),
                                ),
                              ],
                            ],
                          ),
                          // 3. الصيانة والفحص (للمالك فقط — دمج فحص صحة البيانات ومطابقة المخزون)
                          if (canEditOrg) ...[
                            const SizedBox(height: 12),
                            _Collapsible(
                              title: 'الصيانة والفحص',
                              icon: Icons.monitor_heart_outlined,
                              color: const Color(0xFF059669),
                              children: [
                                const _DataHealthCard(),
                                if (!isRestaurant && !isPharmacy) ...[
                                  const SizedBox(height: 6),
                                  const _InventoryMaintenanceCard(),
                                ],
                              ],
                            ),
                          ],
                          // 4. الدعم والمساعدة (الدردشة المباشرة + واتساب)
                          const SizedBox(height: 12),
                          _Collapsible(
                            title: 'الدعم والمساعدة',
                            icon: Icons.support_agent_rounded,
                            color: const Color(0xFF16A34A),
                            children: [
                              Card(
                                color: AppColors.primarySoftOf(context),
                                child: ListTile(
                                  dense: true,
                                  leading: Container(
                                    width: 34,
                                    height: 34,
                                    decoration: BoxDecoration(
                                      color: AppColors.primaryOf(context),
                                      borderRadius: BorderRadius.circular(10),
                                    ),
                                    child: const Icon(
                                      Icons.chat_bubble_outline_rounded,
                                      color: Colors.white,
                                      size: 18,
                                    ),
                                  ),
                                  title: Text(
                                    context.tr('الدردشة المباشرة'),
                                    style: const TextStyle(
                                      fontWeight: FontWeight.w800,
                                      fontSize: 13.5,
                                    ),
                                  ),
                                  trailing: Icon(Directionality.of(context) == TextDirection.ltr ? Icons.chevron_right_rounded : Icons.chevron_left_rounded),
                                  onTap: () {
                                    Navigator.of(context).push(
                                      MaterialPageRoute(
                                        builder: (_) =>
                                            const SupportChatScreen(),
                                      ),
                                    );
                                  },
                                ),
                              ),
                              const SizedBox(height: 6),
                              Builder(
                                builder: (ctx) {
                                  final isDark =
                                      Theme.of(ctx).brightness == Brightness.dark;
                                  final accent = isDark
                                      ? const Color(0xFF34D399)
                                      : const Color(0xFF128C4B);
                                  Future<void> openSupportWhatsApp() async {
                                    final storeName =
                                        (st['businessName'] ?? '').trim();
                                    final supportMsg = storeName.isEmpty
                                        ? 'السلام عليكم، أحتاج الدعم الفني لتطبيق المحاسب (Almohaseb) — الإصدار: $appFullVersion'
                                        : 'السلام عليكم، أحتاج الدعم الفني لتطبيق المحاسب (Almohaseb) — المنشأة: $storeName — الإصدار: $appFullVersion';
                                    final uri = Uri.parse(
                                      'https://wa.me/967774190040?text=${Uri.encodeComponent(supportMsg)}',
                                    );
                                    final ok = await canLaunchUrl(uri);
                                    if (ok) {
                                      await launchUrl(
                                        uri,
                                        mode: LaunchMode.externalApplication,
                                      );
                                    }
                                  }

                                  Future<void> callDeveloper() async {
                                    final uri = Uri.parse('tel:967774190040');
                                    final ok = await canLaunchUrl(uri);
                                    if (ok) {
                                      await launchUrl(uri);
                                    }
                                  }

                                  return Card(
                                    color: isDark
                                        ? const Color(0xFF064E3B)
                                            .withValues(alpha: 0.35)
                                        : const Color(0xFFE7F7EE),
                                    child: ListTile(
                                      dense: true,
                                      leading: Container(
                                        width: 34,
                                        height: 34,
                                        decoration: BoxDecoration(
                                          color: const Color(0xFF25D366),
                                          borderRadius:
                                              BorderRadius.circular(10),
                                        ),
                                        child: const Icon(
                                          Icons.support_agent_rounded,
                                          color: Colors.white,
                                          size: 19,
                                        ),
                                      ),
                                      title: Text(
                                        context.tr('الدعم الفني الرسمي'),
                                        style: TextStyle(
                                          fontWeight: FontWeight.w800,
                                          fontSize: 13.5,
                                          color: accent,
                                        ),
                                      ),
                                      subtitle: Text(
                                        context.tr('تطوير: منير الوصابي 774190040', 'Developed by: Moneer Al-Wasabi 774190040'),
                                        style: TextStyle(
                                          fontSize: 11.5,
                                          fontWeight: FontWeight.w600,
                                          color: AppColors.text2Of(ctx),
                                        ),
                                      ),
                                      trailing: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          IconButton(
                                            visualDensity:
                                                VisualDensity.compact,
                                            tooltip: ctx.tr('اتصال مباشر'),
                                            icon: Icon(
                                              Icons.call_rounded,
                                              color: accent,
                                              size: 20,
                                            ),
                                            onPressed: callDeveloper,
                                          ),
                                          IconButton(
                                            visualDensity:
                                                VisualDensity.compact,
                                            tooltip: ctx.tr('واتساب'),
                                            icon: Icon(
                                              Icons.chat_rounded,
                                              color: accent,
                                              size: 20,
                                            ),
                                            onPressed: openSupportWhatsApp,
                                          ),
                                        ],
                                      ),
                                      onTap: openSupportWhatsApp,
                                    ),
                                  );
                                },
                              ),
                              const SizedBox(height: 6),
                              Card(
                                child: ListTile(
                                  dense: true,
                                  leading: Container(
                                    width: 34,
                                    height: 34,
                                    decoration: BoxDecoration(
                                      color: AppColors.dangerOf(context)
                                          .withValues(alpha: 0.12),
                                      borderRadius: BorderRadius.circular(10),
                                    ),
                                    child: Icon(
                                      Icons.bug_report_outlined,
                                      color: AppColors.dangerOf(context),
                                      size: 19,
                                    ),
                                  ),
                                  title: Text(
                                    context.tr(
                                      'بلّغ عن مشكلة',
                                      'Report a Problem',
                                    ),
                                    style: const TextStyle(
                                      fontWeight: FontWeight.w800,
                                      fontSize: 13.5,
                                    ),
                                  ),
                                  subtitle: Text(
                                    context.tr(
                                      'إرسال تقرير تشخيصي خالٍ من الأسرار للدعم',
                                      'Send a secret-redacted diagnostic report',
                                    ),
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      color: AppColors.text2Of(context),
                                    ),
                                  ),
                                  trailing: Icon(
                                    Directionality.of(context) ==
                                            TextDirection.ltr
                                        ? Icons.chevron_right_rounded
                                        : Icons.chevron_left_rounded,
                                  ),
                                  onTap: () => _openProblemReportSheet(
                                    context,
                                    appFullVersion,
                                  ),
                                ),
                              ),
                              const SizedBox(height: 6),
                              Card(
                                child: ListTile(
                                  dense: true,
                                  leading: Container(
                                    width: 34,
                                    height: 34,
                                    decoration: BoxDecoration(
                                      color: AppColors.primaryOf(context)
                                          .withValues(alpha: 0.12),
                                      borderRadius: BorderRadius.circular(10),
                                    ),
                                    child: Icon(
                                      Icons.share_outlined,
                                      color: AppColors.primaryOf(context),
                                      size: 19,
                                    ),
                                  ),
                                  title: Text(
                                    context.tr(
                                      'مشاركة رابط التطبيق',
                                      'Share App Link',
                                    ),
                                    style: const TextStyle(
                                      fontWeight: FontWeight.w800,
                                      fontSize: 13.5,
                                    ),
                                  ),
                                  subtitle: Text(
                                    context.tr(
                                      'مشاركة أو نسخ رابط التنزيل الرسمي',
                                      'Share or copy the official download link',
                                    ),
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      color: AppColors.text2Of(context),
                                    ),
                                  ),
                                  trailing: IconButton(
                                    visualDensity: VisualDensity.compact,
                                    tooltip: context.tr('نسخ الرابط', 'Copy link'),
                                    icon: const Icon(Icons.copy_rounded, size: 18),
                                    onPressed: () async {
                                      await Clipboard.setData(
                                        const ClipboardData(
                                          text: UpdateService
                                              .kFallbackReleaseUrl,
                                        ),
                                      );
                                      if (context.mounted) {
                                        showSnack(
                                          context,
                                          context.tr(
                                            'تم نسخ رابط التطبيق الرسمي',
                                            'Official app link copied',
                                          ),
                                        );
                                      }
                                    },
                                  ),
                                  onTap: () => _shareOfficialAppLink(context),
                                ),
                              ),
                              const SizedBox(height: 6),
                              Card(
                                child: ListTile(
                                  dense: true,
                                  leading: Container(
                                    width: 34,
                                    height: 34,
                                    decoration: BoxDecoration(
                                      color: const Color(0xFF0284C7)
                                          .withValues(alpha: 0.12),
                                      borderRadius: BorderRadius.circular(10),
                                    ),
                                    child: const Icon(
                                      Icons.help_outline_rounded,
                                      color: Color(0xFF0284C7),
                                      size: 19,
                                    ),
                                  ),
                                  title: Text(
                                    context.tr('الأسئلة الشائعة', 'FAQ'),
                                    style: const TextStyle(
                                      fontWeight: FontWeight.w800,
                                      fontSize: 13.5,
                                    ),
                                  ),
                                  trailing: Icon(
                                    Directionality.of(context) ==
                                            TextDirection.ltr
                                        ? Icons.chevron_right_rounded
                                        : Icons.chevron_left_rounded,
                                  ),
                                  onTap: () {
                                    Navigator.of(context).push(
                                      MaterialPageRoute(
                                        builder: (_) => const FaqScreen(),
                                      ),
                                    );
                                  },
                                ),
                              ),
                              const SizedBox(height: 6),
                              Card(
                                child: ListTile(
                                  dense: true,
                                  leading: Container(
                                    width: 34,
                                    height: 34,
                                    decoration: BoxDecoration(
                                      color: const Color(0xFF64748B)
                                          .withValues(alpha: 0.14),
                                      borderRadius: BorderRadius.circular(10),
                                    ),
                                    child: const Icon(
                                      Icons.policy_outlined,
                                      color: Color(0xFF475569),
                                      size: 19,
                                    ),
                                  ),
                                  title: Text(
                                    context.tr(
                                      'سياسة الخصوصية والشروط',
                                      'Privacy Policy & Terms',
                                    ),
                                    style: const TextStyle(
                                      fontWeight: FontWeight.w800,
                                      fontSize: 13.5,
                                    ),
                                  ),
                                  trailing: Icon(
                                    Directionality.of(context) ==
                                            TextDirection.ltr
                                        ? Icons.chevron_right_rounded
                                        : Icons.chevron_left_rounded,
                                  ),
                                  onTap: () {
                                    Navigator.of(context).push(
                                      MaterialPageRoute(
                                        builder: (_) =>
                                            const LegalPolicyScreen(),
                                      ),
                                    );
                                  },
                                ),
                              ),
                              const SizedBox(height: 6),
                              Card(
                                child: ListTile(
                                  dense: true,
                                  leading: Container(
                                    width: 34,
                                    height: 34,
                                    decoration: BoxDecoration(
                                      color: const Color(0xFF7C3AED)
                                          .withValues(alpha: 0.12),
                                      borderRadius: BorderRadius.circular(10),
                                    ),
                                    child: const Icon(
                                      Icons.explore_outlined,
                                      color: Color(0xFF7C3AED),
                                      size: 19,
                                    ),
                                  ),
                                  title: Text(
                                    context.tr(
                                      'جولة سريعة في التطبيق',
                                      'Quick App Tour',
                                    ),
                                    style: const TextStyle(
                                      fontWeight: FontWeight.w800,
                                      fontSize: 13.5,
                                    ),
                                  ),
                                  trailing: Icon(
                                    Directionality.of(context) ==
                                            TextDirection.ltr
                                        ? Icons.chevron_right_rounded
                                        : Icons.chevron_left_rounded,
                                  ),
                                  onTap: () => showQuickTourSheet(context),
                                ),
                              ),
                            ],
                          ),
                          // مسارات شرطية (ترقية الفردي / الانضمام / مغادرة المجموعة / صمام الأمان)
                          if (isIndividual && !hasEmailLinked && wsMode != 'member') ...[
                            const SizedBox(height: 12),
                            _Collapsible(
                              title: 'السحابة والمجموعة',
                              icon: Icons.cloud_upload_outlined,
                              color: const Color(0xFF0284C7),
                              children: [
                                ListTile(
                                  dense: true,
                                  contentPadding: EdgeInsets.zero,
                                  enabled: !isVisit,
                                  leading: const Icon(
                                    Icons.cloud_upload_rounded,
                                    color: Color(0xFF0284C7),
                                  ),
                                  title: Text(
                                    context.tr('ترقية المنشأة إلى السحابة'),
                                    style: const TextStyle(fontWeight: FontWeight.w700),
                                  ),
                                  trailing: Icon(Directionality.of(context) == TextDirection.ltr ? Icons.chevron_right : Icons.chevron_left),
                                  onTap: isVisit
                                      ? null
                                      : () => showAccountProfileDialog(context, ref),
                                ),
                                const Divider(height: 1),
                                ListTile(
                                  dense: true,
                                  contentPadding: EdgeInsets.zero,
                                  enabled: !isVisit,
                                  leading: const Icon(
                                    Icons.group_add_outlined,
                                    color: Color(0xFF7C3AED),
                                  ),
                                  title: Text(context.tr('الانضمام إلى مجموعة')),
                                  trailing: Icon(Directionality.of(context) == TextDirection.ltr ? Icons.chevron_right : Icons.chevron_left),
                                  onTap: isVisit
                                      ? null
                                      : () => startJoinApprovalFlow(context, ref),
                                ),
                              ],
                            ),
                          ],
                          if (!canEditOrg) ...[
                            const SizedBox(height: 12),
                            _Collapsible(
                              title: 'مغادرة المجموعة',
                              icon: Icons.logout,
                              color: const Color(0xFFEA580C),
                              children: [
                                ListTile(
                                  dense: true,
                                  contentPadding: EdgeInsets.zero,
                                  enabled: !isVisit,
                                  leading: const Icon(
                                    Icons.logout,
                                    color: Color(0xFFEA580C),
                                  ),
                                  title: Text(context.tr('طلب مغادرة المجموعة')),
                                  trailing: Icon(Directionality.of(context) == TextDirection.ltr ? Icons.chevron_right : Icons.chevron_left),
                                  onTap: isVisit
                                      ? null
                                      : () => _requestLeaveGroup(context),
                                ),
                              ],
                            ),
                            if (ref.watch(creatorRecoveryProvider).valueOrNull ==
                                true) ...[
                              const SizedBox(height: 12),
                              _Collapsible(
                                title: 'استرداد ملكية مساحة العمل',
                                icon: Icons.workspace_premium_outlined,
                                color: const Color(0xFF7C3AED),
                                children: [
                                  ListTile(
                                    dense: true,
                                    contentPadding: EdgeInsets.zero,
                                    enabled: !isVisit,
                                    leading: const Icon(
                                      Icons.workspace_premium,
                                      color: Color(0xFF7C3AED),
                                    ),
                                    title: Text(context.tr('استرداد ملكية مساحة العمل')),
                                    trailing: Icon(Directionality.of(context) == TextDirection.ltr ? Icons.chevron_right : Icons.chevron_left),
                                    onTap: isVisit
                                        ? null
                                        : () => _creatorRecover(context),
                                  ),
                                ],
                              ),
                            ],
                            if (ref.watch(reclaimOwnershipProvider).valueOrNull ==
                                true) ...[
                              const SizedBox(height: 12),
                              _Collapsible(
                                title: 'استرجاع الإدارة (صمام الأمان)',
                                icon: Icons.settings_backup_restore_rounded,
                                color: const Color(0xFFB45309),
                                children: [
                                  ListTile(
                                    dense: true,
                                    contentPadding: EdgeInsets.zero,
                                    enabled: !isVisit,
                                    leading: const Icon(
                                      Icons.admin_panel_settings_outlined,
                                      color: Color(0xFFB45309),
                                    ),
                                    title: Text(context.tr('استرجاع إدارة الأجهزة')),
                                    trailing: Icon(Directionality.of(context) == TextDirection.ltr ? Icons.chevron_right : Icons.chevron_left),
                                    onTap: isVisit
                                        ? null
                                        : () => _reclaimOwnership(context),
                                  ),
                                ],
                              ),
                            ],
                          ],
                        ]),
                        // [صفحة جهاز العمل ومعلومات التحديث — تُفتح الآن من القائمة الجانبية «التحديثات»]
                        const _DeviceAndUpdatesBody(),
                        // [صفحة إعدادات المحاسبة — PR-D البند أ/2]
                        AccountingSettingsPage(
                          settings: st,
                          enabled: !isVisit,
                        ),
        ];
        if (pageIndex < 0 || pageIndex >= pageBodies.length) {
          return const SizedBox.shrink();
        }
        return pageBodies[pageIndex];
  }

  /// (3.70.0) صفحة تبويب: بطاقات مستقلة دائمة الظهور — وإن حجبت
  /// البطاقات حسب نوع الحساب/الدور تظهر حالة فارغة مهذبة.
  Widget _tabPage(List<Widget> children) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final isDesktop = isDesktopLayout(context);
        final list = ListView(
          padding: EdgeInsets.fromLTRB(
            isDesktop ? 24 : 14,
            isDesktop ? 18 : 14,
            isDesktop ? 24 : 14,
            120,
          ),
          children: children.isEmpty
              ? [
                  const Padding(
                    padding: EdgeInsets.only(top: 48),
                    child: EmptyState(
                      icon: Icons.tune_rounded,
                      title: 'لا خيارات متاحة هنا',
                      message: 'هذا القسم غير متاح لنوع حسابك أو دورك الحالي.',
                    ),
                  ),
                ]
              : children,
        );
        final isDark = Theme.of(context).brightness == Brightness.dark;
        final content = isDesktop
            ? Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 920),
                  child: list,
                ),
              )
            : list;
        return ColoredBox(
          color: isDark ? AppColors.dBg : Colors.white,
          child: content,
        );
      },
    );
  }

  Future<void> _showChangePasswordDialog(BuildContext context) async {
    if (ref.read(isVisitModeProvider) || ref.read(repoProvider).isVisitMode) {
      showSnack(context, 'وضع الزيارة للمعاينة فقط — أنهِ الزيارة لتغيير كلمة المرور', error: true);
      return;
    }
    final currentCtrl = TextEditingController();
    final newCtrl = TextEditingController();
    final confirmCtrl = TextEditingController();
    bool obscureCurrent = true;
    bool obscureNew = true;
    bool obscureConfirm = true;
    bool saving = false;
    String? errMsg;

    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDState) => AlertDialog(
          titlePadding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
          contentPadding: const EdgeInsets.fromLTRB(16, 6, 16, 12),
          title: const Row(
            children: [
              Icon(Icons.lock_reset_rounded, color: Color(0xFF0284C7), size: 22),
              SizedBox(width: 8),
              Expanded(
                child: Text(
                  'تغيير كلمة مرور الحساب',
                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800),
                ),
              ),
            ],
          ),
          content: SizedBox(
            width: 340,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Text(
                    'أدخل كلمة المرور الحالية لتأكيد هويتك، ثم حدد كلمة المرور الجديدة.',
                    style: TextStyle(
                      fontSize: 11.5,
                      color: Colors.black54,
                      height: 1.45,
                    ),
                  ),
                  const SizedBox(height: 14),
                  TextField(
                    controller: currentCtrl,
                    obscureText: obscureCurrent,
                    enabled: !saving,
                    textDirection: TextDirection.ltr,
                    decoration: InputDecoration(
                      labelText: ctx.tr('كلمة المرور الحالية *'),
                      prefixIcon:
                          const Icon(Icons.lock_outline_rounded, size: 19),
                      suffixIcon: IconButton(
                        icon: Icon(
                          obscureCurrent
                              ? Icons.visibility_outlined
                              : Icons.visibility_off_outlined,
                          size: 19,
                        ),
                        onPressed: () =>
                            setDState(() => obscureCurrent = !obscureCurrent),
                      ),
                      border: const OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: newCtrl,
                    obscureText: obscureNew,
                    enabled: !saving,
                    textDirection: TextDirection.ltr,
                    decoration: InputDecoration(
                      labelText: ctx.tr('كلمة المرور الجديدة *'),
                      hintText: ctx.tr('6 أحرف على الأقل'),
                      prefixIcon: const Icon(Icons.key_rounded, size: 19),
                      suffixIcon: IconButton(
                        icon: Icon(
                          obscureNew
                              ? Icons.visibility_outlined
                              : Icons.visibility_off_outlined,
                          size: 19,
                        ),
                        onPressed: () =>
                            setDState(() => obscureNew = !obscureNew),
                      ),
                      border: const OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: confirmCtrl,
                    obscureText: obscureConfirm,
                    enabled: !saving,
                    textDirection: TextDirection.ltr,
                    decoration: InputDecoration(
                      labelText: ctx.tr('تأكيد كلمة المرور الجديدة *'),
                      prefixIcon:
                          const Icon(Icons.verified_user_outlined, size: 19),
                      suffixIcon: IconButton(
                        icon: Icon(
                          obscureConfirm
                              ? Icons.visibility_outlined
                              : Icons.visibility_off_outlined,
                          size: 19,
                        ),
                        onPressed: () =>
                            setDState(() => obscureConfirm = !obscureConfirm),
                      ),
                      border: const OutlineInputBorder(),
                    ),
                  ),
                  if (errMsg != null) ...[
                    const SizedBox(height: 10),
                    Text(
                      errMsg!,
                      style: const TextStyle(
                        color: Color(0xFFDC2626),
                        fontSize: 11.5,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: saving ? null : () => Navigator.pop(ctx),
              child: Text(ctx.tr('إلغاء', 'Cancel')),
            ),
            FilledButton.icon(
              onPressed: saving
                  ? null
                  : () async {
                      final cur = currentCtrl.text.trim();
                      final p1 = newCtrl.text.trim();
                      final p2 = confirmCtrl.text.trim();
                      if (cur.isEmpty) {
                        setDState(
                            () => errMsg = ctx.tr('يرجى إدخال كلمة المرور الحالية.'));
                        return;
                      }
                      if (p1.length < 6) {
                        setDState(() => errMsg = ctx.tr('كلمة المرور الجديدة يجب ألا تقل عن 6 أحرف.'));
                        return;
                      }
                      if (p1 == cur) {
                        setDState(() => errMsg = ctx.tr('كلمة المرور الجديدة يجب أن تختلف عن كلمة المرور الحالية.'));
                        return;
                      }
                      if (p1 != p2) {
                        setDState(
                            () => errMsg = ctx.tr('كلمتا المرور الجديدتان غير متطابقتين.'));
                        return;
                      }
                      setDState(() {
                        saving = true;
                        errMsg = null;
                      });

                      try {
                        final repo = ref.read(repoProvider);
                        final st = await repo.settings();
                        final wsId = (st['cloudWorkspaceId'] ??
                                st['workspaceId'] ??
                                repo.requireWorkspaceId)
                            .trim();
                        final localHashes = <String>[
                          (st['password_hash'] ?? '').trim(),
                          (st['account.passwordHash'] ?? '').trim(),
                        ].where((h) => h.isNotEmpty).toList();
                        final cloudUrl =
                            effectiveBackendUrl(st['cloudBackendUrl']);
                        final email = (st['account.email'] ??
                                st['email'] ??
                                st['managerEmail'] ??
                                '')
                            .trim()
                            .toLowerCase();
                        final phone =
                            (st['account.phone'] ?? st['phone'] ?? '').trim();
                        final emailOrPhone =
                            email.isNotEmpty ? email : phone;

                        var valid = false;
                        bool? localWsCheck;
                        for (final h in localHashes) {
                          if (Security.verify(cur, h)) {
                            valid = true;
                            break;
                          }
                        }
                        if (!valid && wsId.isNotEmpty && wsId != 'default') {
                          localWsCheck = await AccountWorkspace
                              .verifyLocalWorkspacePassword(wsId, cur);
                          if (localWsCheck == true) {
                            valid = true;
                          }
                        }
                        if (!valid) {
                          try {
                            final me = await repo.currentUser();
                            if (me != null &&
                                me.password.trim().isNotEmpty &&
                                Security.verify(cur, me.password.trim())) {
                              valid = true;
                            }
                          } catch (_) {}
                        }

                        if (!valid &&
                            cloudUrl.isNotEmpty &&
                            emailOrPhone.isNotEmpty) {
                          final cloudCheck = await AccountWorkspace
                              .verifyWorkspacePasswordInCloud(
                            backendUrl: cloudUrl,
                            emailOrPhone: emailOrPhone,
                            password: cur,
                          );
                          if (cloudCheck != null) valid = true;
                        }

                        final authCandidates = <String>{
                          if (email.contains('@')) email,
                          if (phone.isNotEmpty)
                            ...AccountWorkspace.phoneLoginEmailCandidates(phone),
                        }.toList();
                        var matchedAuthEmail =
                            authCandidates.isNotEmpty ? authCandidates.first : '';
                        if (authCandidates.isNotEmpty) {
                          for (final candEmail in authCandidates) {
                            try {
                              await FirebaseAuthRest.signInWithEmailPassword(
                                email: candEmail,
                                password: cur,
                              );
                              valid = true;
                              matchedAuthEmail = candEmail;
                              break;
                            } catch (_) {}
                          }
                        }

                        // إذا لم يكن هناك أي كلمة مرور مضبوطة لا محلياً ولا سحابياً (حساب محلي بكر)
                        if (!valid &&
                            localHashes.isEmpty &&
                            localWsCheck == null &&
                            cloudUrl.isEmpty) {
                          valid = true;
                        }

                        if (!valid) {
                          setDState(() {
                            saving = false;
                            errMsg =
                                'كلمة المرور الحالية غير صحيحة. يرجى التأكد وإعادة المحاولة.';
                          });
                          Sfx.error();
                          return;
                        }

                        final newHash = Security.hash(p1);
                        await repo.setSetting('password_hash', newHash);
                        await repo.setSetting('account.passwordHash', newHash);
                        if (wsId.isNotEmpty && wsId != 'default') {
                          await AccountWorkspace
                              .updateLocalWorkspacePasswordCache(
                            workspaceId: wsId,
                            newHash: newHash,
                            repo: repo,
                          );
                        }

                        var authUpdated = false;
                        if (matchedAuthEmail.isNotEmpty ||
                            FirebaseAuthRest.activeAccount?.idToken.isNotEmpty ==
                                true) {
                          authUpdated =
                              await FirebaseAuthRest.updateAccountPassword(
                            newPassword: p1,
                            email: matchedAuthEmail,
                            currentPassword: cur,
                            repo: repo,
                          );
                        }

                        var cloudUpdated = true;
                        if (cloudUrl.isNotEmpty &&
                            wsId.isNotEmpty &&
                            wsId != 'default') {
                          cloudUpdated =
                              await AccountWorkspace.applyRecoveredPassword(
                            backendUrl: cloudUrl,
                            workspaceId: wsId,
                            newPassword: p1,
                            phone: phone,
                            email: email,
                            repo: repo,
                          );
                        }

                        if (ctx.mounted) Navigator.pop(ctx);
                        if (cloudUpdated && authUpdated) {
                          Sfx.success();
                          if (context.mounted) {
                            showSnack(
                              context,
                              'تم تغيير كلمة المرور ومزامنتها محلياً وسحابياً ✓',
                            );
                          }
                        } else {
                          Sfx.warning();
                          final authErr =
                              FirebaseAuthRest.lastPasswordUpdateError ?? '';
                          final cloudErr = AccountWorkspace.lastApplyErrorCode;
                          final notes = <String>[
                            if (!cloudUpdated)
                              'تعذّر تحديث السحابة ($cloudErr)',
                            if (!authUpdated && authErr.isNotEmpty)
                              'تم التحديث محلياً وسحابياً ولكن تعذّر تحديث مصادقة البريد ($authErr) — سيبقى الدخول بكلمة المرور الجديدة متاحاً عبر تحقق المنشأة السحابي',
                          ];
                          if (context.mounted) {
                            showSnack(
                              context,
                              notes.isNotEmpty
                                  ? notes.join(' · ')
                                  : 'تم الحفظ محلياً مع تنبيه جزئي في المزامنة السحابية',
                              error: !cloudUpdated,
                            );
                          }
                        }
                      } catch (e) {
                        setDState(() {
                          saving = false;
                          errMsg = ctx.tr('حدث خطأ أثناء تغيير كلمة المرور: $e', 'Failed to change password: $e');
                        });
                        Sfx.error();
                      }
                    },
              icon: saving
                  ? const SizedBox(
                      width: 15,
                      height: 15,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.white,
                      ),
                    )
                  : const Icon(Icons.check_circle_outline, size: 16),
              label: Text(ctx.tr(saving ? 'جارٍ الحفظ...' : 'حفظ التغييرات')),
            ),
          ],
        ),
      ),
    );

    WidgetsBinding.instance.addPostFrameCallback((_) {
      currentCtrl.dispose();
      newCtrl.dispose();
      confirmCtrl.dispose();
    });
  }
}

/// (3.98.34) الشاشة الرئيسية للإعدادات: قائمة بطاقات عمودية، كل بطاقة
/// تفتح صفحة مستقلة (لا تبويبات أفقية ولا تكرار لبطاقات المظهر).
class _SettingsHome extends ConsumerWidget {
  final int pageCount;
  final Widget Function(BuildContext context, WidgetRef ref, int index)
      pageBuilder;
  final VoidCallback? onSave;
  final bool saving;
  final bool Function()? isSaving;
  const _SettingsHome({
    required this.pageCount,
    required this.pageBuilder,
    this.onSave,
    this.saving = false,
    this.isSaving,
  });

  static const _items = <(String, String, IconData, Color, int)>[
    (
      'بيانات المؤسسة',
      'الاسم والنشاط والتواصل',
      Icons.storefront_outlined,
      Color(0xFF2563EB),
      0,
    ),
    (
      'الفواتير والبيع',
      'العملة والترقيم ونقطة البيع',
      Icons.receipt_long_outlined,
      Color(0xFF475569),
      1,
    ),
    (
      'المظهر واللغة',
      'اللغة والمظهر وحجم الخط والأصوات',
      Icons.palette_outlined,
      Color(0xFF475569),
      -1,
    ),
    (
      'الأمان',
      'القفل والبصمة وإعادة الضبط',
      Icons.security_outlined,
      Color(0xFF475569),
      2,
    ),
    (
      'النظام والمزامنة',
      'الإشعارات والمزامنة والدعم',
      Icons.hub_outlined,
      Color(0xFF475569),
      3,
    ),
    (
      'إعدادات المحاسبة',
      'المخزن والصندوق والتقريب والسنة المالية',
      Icons.account_balance_outlined,
      Color(0xFF0F766E),
      5,
    ),
  ];

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final devRole = ref.watch(deviceRoleProvider).valueOrNull?.role;
    final wsMode = ref.watch(workspaceModeProvider).valueOrNull ?? 'standalone';
    final isOwnerAsync = ref.watch(isOwnerProvider).valueOrNull;
    final isOwner = (wsMode == 'member') ? false : (isOwnerAsync ?? true);
    final curUser = ref.watch(currentUserProvider).valueOrNull;
    final isDeputy = !isOwner &&
        (curUser?.role == UserRole.agent || devRole == UserRole.agent);
    final isAdmin = isDeputy ||
        ((wsMode == 'member')
            ? false
            : (curUser != null
                ? (curUser.role == UserRole.admin ||
                    curUser.role == UserRole.agent)
                : isOwner));
    final isAccountant = curUser?.role == UserRole.accountant;
    final canInvoices = isAdmin || isAccountant || (curUser?.can('edit_tx') ?? false);

    final settingsMap =
        ref.watch(settingsProvider).valueOrNull ?? const <String, String>{};
    final isRestaurant =
        isRestaurantBusinessActivity(settingsMap['businessActivity']);
    final accountingMode = ref.watch(restaurantAccountingModeProvider);
    final canAccounting =
        (isAdmin || isAccountant) && !(isRestaurant && !accountingMode);
    final googleLinked = ref.watch(googleLinkedProvider).valueOrNull ?? false;
    final isLocalStandalone = isPureLocalStandaloneState(
      workspaceMode: wsMode,
      settings: settingsMap,
      googleLinked: googleLinked,
    );
    final visibleItems = _items
        .where((it) {
          if (it.$5 == 0 || it.$5 == 2 || it.$5 == 3) return isAdmin;
          if (it.$5 == 1) return canInvoices;
          if (it.$5 == 5) return canAccounting;
          return true; // المظهر واللغة متاحة للجميع
        })
        .map((it) {
          if (isLocalStandalone && it.$5 == 3) {
            return (
              'النظام والصيانة',
              'الإشعارات والصيانة والدعم',
              Icons.tune_rounded,
              it.$4,
              it.$5,
            );
          }
          return it;
        })
        .toList();
    final isDesktop = isDesktopLayout(context);

    void openItem((String, String, IconData, Color, int) it) {
      if (it.$5 < 0) {
        Navigator.of(context).push(
          MaterialPageRoute(
            builder: (_) => const AppearanceScreen(),
          ),
        );
        return;
      }
      if (it.$5 >= pageCount) return;
      Navigator.of(context).push(
        MaterialPageRoute(
          builder: (subCtx) => Consumer(
            builder: (subCtx, subRef, _) {
              final savingNow = isSaving?.call() ?? saving;
              return Scaffold(
                backgroundColor: Theme.of(subCtx).brightness == Brightness.dark
                    ? AppColors.dBg
                    : Colors.white,
                appBar: AppBar(
                  backgroundColor: Theme.of(subCtx).brightness == Brightness.dark
                      ? AppColors.dSurface
                      : Colors.white,
                  surfaceTintColor: Colors.transparent,
                  title: Text(subCtx.tr(it.$1)),
                  actions: [
                    if (onSave != null && (it.$5 == 0 || it.$5 == 1))
                      IconButton(
                        tooltip: subCtx.tr('حفظ التعديلات'),
                        icon: const Icon(Icons.save_outlined),
                        onPressed: savingNow ? null : onSave,
                      ),
                  ],
                ),
                body: pageBuilder(subCtx, subRef, it.$5),
              );
            },
          ),
        ),
      );
    }

    if (isDesktop) {
      return Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1120),
          child: ListView(
            padding: const EdgeInsets.fromLTRB(4, 4, 4, 36),
            children: [
              DesktopPageHeader(
                icon: Icons.settings_outlined,
                title: 'الإعدادات والنظام',
                subtitle: isAdmin
                    ? (isPureLocalStandaloneState(
                        workspaceMode: wsMode,
                        settings: settingsMap,
                        googleLinked: ref.watch(googleLinkedProvider).valueOrNull ?? false,
                      )
                        ? 'تهيئة بيانات المنشأة، الفواتير، المظهر، الأمان، والنظام'
                        : 'تهيئة بيانات المنشأة، الفواتير، المظهر، الأمان، والمزامنة السحابية')
                    : 'تخصيص اللغة، المظهر، الوضع الليلي، والأصوات',
                actions: [
                  if (onSave != null && (isAdmin || canInvoices))
                    FilledButton.icon(
                      onPressed: saving ? null : onSave,
                      icon: saving
                          ? const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: Colors.white,
                              ),
                            )
                          : const Icon(Icons.save_outlined, size: 18),
                      label: Text(
                        context.tr(saving ? 'جارٍ الحفظ…' : 'حفظ التعديلات'),
                      ),
                    ),
                ],
              ),
              LayoutBuilder(
                builder: (context, constraints) {
                  final cols = constraints.maxWidth >= 680 ? 2 : 1;
                  final cardW =
                      (constraints.maxWidth - (12 * (cols - 1))) / cols;
                  return Wrap(
                    spacing: 12,
                    runSpacing: 12,
                    children: [
                      for (final it in visibleItems)
                        SizedBox(
                          width: cardW,
                          child: Material(
                            color: AppColors.surfaceOf(context),
                            borderRadius: BorderRadius.circular(14),
                            clipBehavior: Clip.antiAlias,
                            child: InkWell(
                              onTap: () => openItem(it),
                              child: Container(
                                decoration: desktopPanelDecoration(
                                  context,
                                  radius: 14,
                                  color: Colors.transparent,
                                ),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 16,
                                  vertical: 16,
                                ),
                                child: Row(
                                  children: [
                                    Icon(
                                      it.$3,
                                      size: 22,
                                      color: Theme.of(context).brightness == Brightness.dark
                                          ? AppColors.text2Of(context)
                                          : const Color(0xFF475569),
                                    ),
                                    const SizedBox(width: 14),
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            context.tr(it.$1),
                                            style: const TextStyle(
                                              fontSize: 14.5,
                                              fontWeight: FontWeight.w800,
                                            ),
                                          ),
                                          const SizedBox(height: 3),
                                          Text(
                                            context.tr(it.$2),
                                            maxLines: 2,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontSize: 12,
                                              height: 1.4,
                                              color: AppColors.text2Of(context),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    Icon(
                                      Directionality.of(context) ==
                                              TextDirection.ltr
                                          ? Icons.chevron_right
                                          : Icons.chevron_left,
                                      size: 20,
                                      color: AppColors.text3Of(context),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                    ],
                  );
                },
              ),
            ],
          ),
        ),
      );
    }

    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bg = isDark ? AppColors.dBg : Colors.white;
    final rowBg = isDark ? AppColors.dSurface : Colors.white;
    final dividerColor = Theme.of(context).dividerColor.withValues(alpha: 0.45);
    return Container(
      color: bg,
      child: ListView.separated(
        padding: const EdgeInsets.fromLTRB(0, 6, 0, 32),
        itemCount: visibleItems.length,
        separatorBuilder: (_, __) => Divider(
          height: 1,
          indent: 52,
          endIndent: 16,
          color: dividerColor,
        ),
        itemBuilder: (context, idx) {
          final it = visibleItems[idx];
          return Material(
            color: rowBg,
            child: InkWell(
              onTap: () => openItem(it),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 13),
                child: Row(
                  children: [
                    Icon(
                      it.$3,
                      size: 21,
                      color: isDark
                          ? AppColors.text2Of(context)
                          : const Color(0xFF475569),
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            context.tr(it.$1),
                            style: const TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          const SizedBox(height: 1),
                          Text(
                            context.tr(it.$2),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11.5,
                              color: AppColors.text2Of(context),
                            ),
                          ),
                        ],
                      ),
                    ),
                    Icon(
                      Directionality.of(context) == TextDirection.ltr
                          ? Icons.chevron_right_rounded
                          : Icons.chevron_left_rounded,
                      size: 20,
                      color: AppColors.text3Of(context),
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

/// قسم إعدادات قابل للطيّ برمز يميّزه — يقابل «الطي في أيقونات حسب النوع».
/// (3.70.0 — إعادة التصميم) بطاقة قسم مستقلة: أيقونة ملونة + عنوان +
/// وصف سطر واحد + المحتوى **دائم الظهور** — لا ExpansionTile ولا قوائم
/// منسدلة متداخلة إطلاقاً. (الاسم التاريخي محفوظ لتقليل اللمسات.)
class _Collapsible extends StatelessWidget {
  final String title;
  final IconData icon;
  final Color? color;
  final List<Widget> children;
  final bool initiallyExpanded; // لم تعد ذات أثر — البطاقات مفتوحة دائماً
  const _Collapsible({
    required this.title,
    required this.icon,
    this.color,
    required this.children,
    this.initiallyExpanded = false,
  });

  @override
  Widget build(BuildContext context) {
    final c = color ?? AppColors.primaryOf(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final dividerColor = Theme.of(context).dividerColor.withValues(alpha: 0.45);
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      decoration: BoxDecoration(
        color: isDark ? AppColors.dSurface : Colors.white,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: dividerColor),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 11, 14, 9),
            child: Row(
              children: [
                Icon(
                  icon,
                  color: isDark ? AppColors.text2Of(context) : const Color(0xFF475569),
                  size: 19,
                ),
                const SizedBox(width: 9),
                Expanded(
                  child: Text(
                    context.tr(title),
                    style: const TextStyle(
                      fontWeight: FontWeight.w800,
                      fontSize: 14,
                    ),
                  ),
                ),
              ],
            ),
          ),
          Divider(height: 1, color: dividerColor),
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 4, 14, 10),
            child: Column(
              children: [for (final w in children) _decorate(w, c)],
            ),
          ),
        ],
      ),
    );
  }

  /// يغلّف أيقونة السطر بدائرة ملوّنة ناعمة (نصوص نظيفة ومتباعدة).
  Widget _decorate(Widget child, Color c) {
    if (child is SwitchListTile) {
      final sec = child.secondary;
      if (sec is Icon) {
                return SwitchListTile(
          key: child.key,
          contentPadding: EdgeInsets.zero,
          secondary: _RoundIcon(icon: sec.icon!),
          title: child.title,
          subtitle: child.subtitle,
          value: child.value,
          onChanged: child.onChanged,
        );
      }
      return child;
    }
    if (child is ListTile) {
      final lead = child.leading;
      if (lead is Icon) {
                return ListTile(
          key: child.key,
          contentPadding: EdgeInsets.zero,
          leading: _RoundIcon(icon: lead.icon!),
          title: child.title,
          subtitle: child.subtitle,
          trailing: child.trailing,
          onTap: child.onTap,
          onLongPress: child.onLongPress,
          enabled: child.enabled,
        );
      }
    }
    return child;
  }
}

/// أيقونة دائرية ملوّنة بخلفية باستيل ناعمة — عنصر الهوية في القوائم.
class _RoundIcon extends StatelessWidget {
  const _RoundIcon({required this.icon});

  final IconData icon;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Icon(
      icon,
      color: isDark ? AppColors.text2Of(context) : const Color(0xFF475569),
      size: 20,
    );
  }
}

/// خيار «تهيئة المجموعة من الصفر» — جهاز المدير فقط:
/// حذف كامل لبيانات التطبيق والأعضاء (دون المساس بالإعدادات والصلاحيات)،
/// ينفَّذ بعد مصادقة النظام (بصمة/رمز قفل الشاشة)، ويُقفل شهراً بعد التنفيذ.
class _GroupWipeTile extends ConsumerStatefulWidget {
  @override
  ConsumerState<_GroupWipeTile> createState() => _GroupWipeTileState();
}

class _GroupWipeTileState extends ConsumerState<_GroupWipeTile> {
  DateTime? _lockedUntil;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _loadLock();
  }

  Future<void> _loadLock() async {
    final at = await ref.read(repoProvider).groupWipeAvailableAt();
    if (mounted) setState(() => _lockedUntil = at);
  }

  Future<void> _wipe() async {
    if (ref.read(isVisitModeProvider) || ref.read(repoProvider).isVisitMode) {
      showSnack(context, 'وضع الزيارة للمعاينة فقط — أنهِ الزيارة لإجراء التهيئة', error: true);
      return;
    }
    // 1) تأكيد نصي واضح.
    final sure = await confirmDialog(
      context,
      title: context.tr('⚠️ تهيئة المجموعة من الصفر', '⚠️ Wipe & Reset Group'),
      message: context.tr(
            'سيُحذف كل شيء نهائياً من جهازك ومن أجهزة كل الأعضاء:\nالحسابات، العمليات، السندات، الأصناف، المخزون، الدردشة، سلة المهملات، سجل النشاط والإشعارات.\n\nتبقى المجموعة قائمة: الأجهزة المقترنة والمستخدمون والصلاحيات والإعدادات لا تُمس.\n\nبعد التنفيذ يُقفل هذا الخيار لمدة شهر كامل. لا يمكن التراجع!',
            'Everything will be permanently deleted from your device and all member devices:\nAccounts, transactions, vouchers, items, inventory, chat, trash, activity log, and notifications.\n\nThe group itself remains: paired devices, users, permissions, and settings are untouched.\n\nThis option will be locked for 1 full month after execution. Cannot be undone!',
          ),
      confirmText: context.tr('متابعة'),
      danger: true,
    );
    if (!sure || !mounted) return;
    // 2) مصادقة النظام: بصمة أو رمز قفل الشاشة — إلزامية للتنفيذ.
    final authed = await Security.authenticate(
      reason: context.tr('أكّد هويتك لتهيئة المجموعة وحذف كل البيانات', 'Confirm your identity to wipe all group data'),
    );
    if (!authed) {
      if (mounted) {
        showSnack(context, 'لم تكتمل المصادقة — أُلغيت التهيئة', error: true);
      }
      return;
    }
    if (!mounted) return;
    setState(() => _busy = true);
    try {
      // ══ (2026-09-22 — قانون فك الارتباط الشامل) ══
      // التهيئة من الصفر تعني انفصال كل عضو رسمياً: يمحى من السجل
      // وعضوية المستخدم وفهرس الأجهزة، وتُلغى كل دعوة وطلب انضمام —
      // لا عضو يبقى معلقاً في السحابة بعد التهيئة.
      try {
        final st0 = await ref.read(repoProvider).settings();
        final url0 = effectiveBackendUrl(st0['cloudBackendUrl']);
        if (url0.isNotEmpty) {
          final ws0 = await ref.read(repoProvider).activeWorkspaceId();
          await CloudJoin.purgeAllMembers(
            ref.read(repoProvider),
            backendUrl: url0,
            workspaceId: ws0,
          );
        }
      } catch (_) {}
      await ref.read(repoProvider).wipeGroupData();
      // دفع فوري لعمليات الحذف نحو الأعضاء.
      try {
        ref.read(syncEngineProvider).notifyNewOperation();
      } catch (_) {}
      bump(ref);
      await _loadLock();
      if (mounted) {
        showSnack(context, 'تمت التهيئة — بدأت المجموعة من الصفر 🧹');
      }
    } catch (e) {
      if (mounted) showSnack(context, '$e', error: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final isVisit = ref.watch(isVisitModeProvider);
    final locked = _lockedUntil != null;
    final lockLabel = locked
        ? context.tr('مقفل حتى ${_lockedUntil!.toIso8601String().substring(0, 10)} — يُتاح مرة واحدة كل شهر', 'Locked until ${_lockedUntil!.toIso8601String().substring(0, 10)} — available once per month')
        : context.tr('يتطلب بصمة أو رمز قفل الشاشة للتنفيذ', 'Requires biometrics or screen lock to execute');
    return Card(
      child: ListTile(
        enabled: !locked && !_busy && !isVisit,
        leading: _busy
            ? const SizedBox(
                width: 24,
                height: 24,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : Icon(
                locked ? Icons.lock_clock : Icons.delete_forever,
                color: (locked || isVisit) ? AppColors.text3Of(context) : Colors.red,
              ),
        title: Text(
          context.tr('حذف كامل البيانات وتهيئة المجموعة من الصفر'),
          style: TextStyle(
            fontSize: 13.5,
            fontWeight: FontWeight.w800,
            color: (locked || isVisit) ? AppColors.text3Of(context) : Colors.red,
          ),
        ),
        subtitle: Text(
          context.tr('يفرغ دفاتر جهازك وأجهزة الأعضاء دون المساس بالإعدادات والصلاحيات.\n$lockLabel', 'Clears ledgers on your device and member devices without touching settings or permissions.\n$lockLabel'),
          style: const TextStyle(fontSize: 11.5, height: 1.5),
        ),
        onTap: (locked || _busy || isVisit) ? null : _wipe,
      ),
    );
  }
}

// ═══════════ (دفعة 52) إعادة ضبط المصنع — نسخة الكمبيوتر ═══════════

/// زر بارز أحمر يحذف ملف قاعدة البيانات المحلية نفسه من القرص
/// (nexora.db + wal/shm) بعد إغلاق الاتصال، ثم يعيد التطبيق إلى شاشة
/// الترحيب — الحل الجذري للبيانات القديمة العالقة على ويندوز.
class _FactoryResetTile extends ConsumerStatefulWidget {
  const _FactoryResetTile();

  @override
  ConsumerState<_FactoryResetTile> createState() => _FactoryResetTileState();
}

class _FactoryResetTileState extends ConsumerState<_FactoryResetTile> {
  bool _busy = false;

  Future<void> _reset() async {
    if (ref.read(isVisitModeProvider) || ref.read(repoProvider).isVisitMode) {
      showSnack(context, 'وضع الزيارة للمعاينة فقط — أنهِ الزيارة لإعادة الضبط', error: true);
      return;
    }
    // 1) تأكيد صريح بالنص المطلوب.
    final sure = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(context.tr('⚠️ إعادة ضبط المصنع')),
        content: Text(
          ctx.tr(
            'هل أنت متأكد من رغبتك في تصفير البرنامج وحذف قاعدة البيانات المحلية؟\n\nسيُحذف ملف قاعدة البيانات نهائياً من هذا الكمبيوتر (الحسابات، العمليات، الأصناف، الإعدادات، بيانات الاقتران) ويبدأ التطبيق من شاشة الترحيب كأنه مثبت للتو.\n\nهذا الإجراء لا يمكن التراجع عنه.',
            'Are you sure you want to reset the app and delete the local database?\n\nThe database file will be permanently deleted from this computer (accounts, transactions, items, settings, pairing data) and the app will start fresh from onboarding.\n\nThis action cannot be undone.',
          ),
          style: const TextStyle(height: 1.6),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(ctx.tr('إلغاء', 'Cancel')),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.red),
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(ctx.tr('تصفير وحذف نهائي')),
          ),
        ],
      ),
    );
    if (sure != true || !mounted) return;
    setState(() => _busy = true);
    final engine = ref.read(syncEngineProvider);
    try {
      // 2) أوقف محرك المزامنة أولاً (يستخدم القاعدة).
      try {
        engine.stop();
      } catch (_) {}
      // 3) أغلق القاعدة واحذف ملفاتها + الوسائط.
      await FactoryReset.wipeAllLocalData();
      Sfx.success();
      if (!mounted) return;
      // 4) عودة نظيفة لشاشة البداية: القاعدة الجديدة تُنشأ تلقائياً
      //    عند أول فتح، وشاشة الترحيب تظهر لغياب has_completed_onboarding.
      final repo = ref.read(repoProvider);
      try {
        await repo.initSyncInfra().timeout(const Duration(seconds: 8));
      } catch (_) {}
      try {
        await engine.start();
      } catch (_) {}
      if (!mounted) return;
      Navigator.of(context).pushAndRemoveUntil(
        MaterialPageRoute(builder: (_) => const SplashScreen()),
        (_) => false,
      );
    } catch (e) {
      if (mounted) {
        setState(() => _busy = false);
        showSnack(context, 'تعذّر التصفير: $e', error: true);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final isVisit = ref.watch(isVisitModeProvider);
    return Card(
      color: Colors.red.withValues(alpha: .05),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: Colors.red.withValues(alpha: .35)),
      ),
      child: ListTile(
        enabled: !_busy && !isVisit,
        leading: _busy
            ? const SizedBox(
                width: 24,
                height: 24,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : const Icon(Icons.restart_alt, color: Colors.red),
        title: Text(
          context.tr('مسح كافة البيانات وإعادة ضبط المصنع (نسخة الكمبيوتر)'),
          style: const TextStyle(
            fontSize: 13.5,
            fontWeight: FontWeight.w800,
            color: Colors.red,
          ),
        ),
        subtitle: Text(
          context.tr('يحذف ملف قاعدة البيانات المحلية نهائياً من هذا الجهاز ويعيد البرنامج إلى شاشة الترحيب — يُستخدم عند تعذّر تنظيف البيانات القديمة يدوياً.', 'Permanently deletes the local database file on this device and resets to onboarding.'),
          style: const TextStyle(fontSize: 11.5, height: 1.5),
        ),
        onTap: (_busy || isVisit) ? null : _reset,
      ),
    );
  }
}

// ═══════════ (دفعة 55) حل المجموعة وإلغاء كل الارتباطات — للمدير ═══════════

/// يبث شواهد طرد لكل الأجهزة المرتبطة (تُقصى لحظياً وتعود مستقلة)،
/// يحذف عقدة المجموعة من السحابة، ثم يفكك المجموعة محلياً:
/// دفاتر المدير تبقى، الأجهزة/الأعضاء/الدردشات تُحذف، والوضع يعود
/// مستقلاً — جاهزاً لإنشاء مجموعة جديدة وإعادة ربط الأجهزة.
class _DissolveGroupTile extends ConsumerStatefulWidget {
  const _DissolveGroupTile();

  @override
  ConsumerState<_DissolveGroupTile> createState() => _DissolveGroupTileState();
}

class _DissolveGroupTileState extends ConsumerState<_DissolveGroupTile> {
  bool _busy = false;

  Future<void> _dissolve() async {
    if (ref.read(isVisitModeProvider) || ref.read(repoProvider).isVisitMode) {
      showSnack(context, 'وضع الزيارة للمعاينة فقط — أنهِ الزيارة لحل المجموعة', error: true);
      return;
    }
    final repo = ref.read(repoProvider);
    final engine = ref.read(syncEngineProvider);
    // عدد الأجهزة المرتبطة (غير جهازنا) لعرضه في التأكيد.
    var peerCount = 0;
    try {
      final st = await repo.settings();
      final ourId = st['sync.deviceId'] ?? '';
      final devs = await repo.devices();
      peerCount = devs.where((d) => '${d['id']}' != ourId).length;
    } catch (_) {}
    if (!mounted) return;
    // 1) تأكيد صريح.
    final sure = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(context.tr('⚠️ حذف المجموعة نهائياً')),
        content: Text(
          ctx.tr(
            'سيتم حل المجموعة بالكامل:\n\n• إلغاء ارتباط كل الأجهزة المرتبطة ${peerCount > 0 ? '($peerCount جهاز) ' : ''}فوراً — كل عضو يعود إلى حسابه الفردي المستقل وبياناته المحلية تبقى له.\n• حذف بيانات المجموعة من السحابة (السجل، العمليات، الدعوات).\n• حذف الأعضاء والدردشات من جهازك.\n\nدفاترك (الحسابات والعمليات والأصناف) تبقى سليمة على جهازك، ويمكنك إنشاء مجموعة جديدة وإعادة ربط الأجهزة في أي وقت.\n\nهذا الإجراء لا يمكن التراجع عنه.',
            'The group will be completely dissolved:\n\n• All linked devices ${peerCount > 0 ? '($peerCount devices) ' : ''}will be unlinked immediately — each member keeps their local data as a standalone account.\n• Group data will be deleted from the cloud (logs, ops, invites).\n• Members and chats will be removed from this device.\n\nYour ledgers remain intact on this device and you can create a new group anytime.\n\nThis action cannot be undone.',
          ),
          style: const TextStyle(height: 1.6),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(ctx.tr('إلغاء', 'Cancel')),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.red),
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(ctx.tr('حل المجموعة نهائياً')),
          ),
        ],
      ),
    );
    if (sure != true || !mounted) return;
    // 2) مصادقة النظام (بصمة/قفل شاشة) — إجراء مدمّر على مستوى المجموعة.
    final authed = await Security.authenticate(
      reason: context.tr('أكّد هويتك لحل المجموعة وإلغاء ارتباط كل الأجهزة', 'Confirm your identity to dissolve the group and unlink all devices'),
    );
    if (!authed) {
      if (mounted) {
        showSnack(context, 'لم تكتمل المصادقة — أُلغي الحل', error: true);
      }
      return;
    }
    if (!mounted) return;
    setState(() => _busy = true);
    try {
      var broadcast = 0;
      // 3) البث السحابي: شاهدة طرد لكل جهاز + تفكيك عقدة المجموعة.
      final st = await repo.settings();
      final url = effectiveBackendUrl(st['cloudBackendUrl']);
      if (url.isNotEmpty) {
        try {
          broadcast = await CloudJoin.dissolveGroup(repo, backendUrl: url);
        } catch (_) {
          // شبكة غائبة: الشواهد لم تُبث — الأعضاء سيُقصون عند أول
          // فشل مصافحة roster (العقدة ستُحذف حين تتوفر الشبكة).
        }
      }
      // إشعار أقران الشبكة المحلية أيضاً (إن وجدوا).
      try {
        await engine.broadcastRosterChange();
      } catch (_) {}
      // 4) التفكيك المحلي على جهاز المدير.
      engine.stop();
      await repo.dissolveGroupLocally();
      await engine.start();
      Sfx.success();
      bump(ref);
      if (mounted) {
        setState(() => _busy = false);
        showSnack(
          context,
          '✅ حُلّت المجموعة — أُلغي ارتباط '
          '${broadcast > 0 ? '$broadcast جهاز' : 'كل الأجهزة'} وعاد جهازك '
          'مستقلاً. يمكنك إنشاء مجموعة جديدة الآن.',
        );
      }
    } catch (e) {
      if (mounted) {
        setState(() => _busy = false);
        showSnack(context, 'تعذّر حل المجموعة: $e', error: true);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final isVisit = ref.watch(isVisitModeProvider);
    return Card(
      color: Colors.red.withValues(alpha: .05),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: Colors.red.withValues(alpha: .35)),
      ),
      child: ListTile(
        enabled: !_busy && !isVisit,
        leading: _busy
            ? const SizedBox(
                width: 24,
                height: 24,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : const Icon(Icons.group_off, color: Colors.red),
        title: Text(
          context.tr('حذف المجموعة وإلغاء كل الارتباطات'),
          style: const TextStyle(
            fontSize: 13.5,
            fontWeight: FontWeight.w800,
            color: Colors.red,
          ),
        ),
        subtitle: Text(
          context.tr('يفك ارتباط جميع الأجهزة فوراً (تعود مستقلة وتُمسح بيانات المجموعة منها)، يحذف المجموعة من السحابة، ويعيد جهازك مستقلاً مع الاحتفاظ بدفاترك — لإعادة الربط من الصفر.', 'Immediately unlinks all devices, deletes the group from cloud, and returns your device to standalone while keeping your ledgers.'),
          style: const TextStyle(fontSize: 11.5, height: 1.5),
        ),
        onTap: (_busy || isVisit) ? null : _dissolve,
      ),
    );
  }
}

// ═══════════ (قانون 2026-09-19) حذف الحساب الفردي نهائياً ═══════════

/// زر حذف الحساب الفردي: يحذف كل شيء محلياً ومن قاعدة البيانات السحابية
/// — ويستثني فقط بصمة الجهاز (device_index) والاشتراك المدفوع
/// (subscription) كما ينص القانون حرفياً.
class _DeleteAccountTile extends ConsumerStatefulWidget {
  const _DeleteAccountTile();

  @override
  ConsumerState<_DeleteAccountTile> createState() => _DeleteAccountTileState();
}

class _DeleteAccountTileState extends ConsumerState<_DeleteAccountTile> {
  bool _busy = false;

  Future<void> _delete() async {
    if (ref.read(isVisitModeProvider) || ref.read(repoProvider).isVisitMode) {
      showSnack(context, 'وضع الزيارة للمعاينة فقط — أنهِ الزيارة لحذف الحساب', error: true);
      return;
    }
    final sure = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(context.tr('⚠️ حذف الحساب نهائياً')),
        content: Text(
          ctx.tr(
            'سيُحذف كل شيء يخص حسابك:\n\n• كل البيانات المحلية: الحسابات، العمليات، السندات، الأصناف، الإعدادات، الدردشات.\n• كل بياناتك من قاعدة البيانات السحابية: المساحة، النسخ، السجل، الدعوات.\n\nيُستثنى من الحذف: بصمة الجهاز والاشتراك المدفوع فقط.\n\nبعدها يعود التطبيق لشاشة الترحيب كأنه مثبت للتو.\nهذا الإجراء لا يمكن التراجع عنه.',
            'Everything associated with your account will be permanently deleted:\n\n• All local data: accounts, transactions, vouchers, items, settings, chats.\n• All cloud data: workspace, backups, logs, invites.\n\nExcluded: device fingerprint and paid subscription only.\n\nThe app will return to onboarding as freshly installed.\nThis action cannot be undone.',
          ),
          style: const TextStyle(height: 1.6),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(ctx.tr('إلغاء', 'Cancel')),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.red),
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(ctx.tr('حذف كل شيء نهائياً')),
          ),
        ],
      ),
    );
    if (sure != true || !mounted) return;
    final authed = await Security.authenticate(
      reason: context.tr('أكّد هويتك لحذف الحساب وكل بياناته نهائياً', 'Confirm your identity to permanently delete your account'),
    );
    if (!authed) {
      if (mounted) {
        showSnack(context, 'لم تكتمل المصادقة — أُلغي الحذف', error: true);
      }
      return;
    }
    if (!mounted) return;
    setState(() => _busy = true);
    final repo = ref.read(repoProvider);
    final engine = ref.read(syncEngineProvider);
    try {
      try {
        engine.stop();
      } catch (_) {}
      // 1) السحابة: كل عقد المساحة تُحذف عدا الاشتراك المدفوع، وبصمة
      //    الجهاز (device_index العامة) لا تُمس إطلاقاً.
      try {
        final st = await repo.settings();
        final url = effectiveBackendUrl(st['cloudBackendUrl']);
        final db = await repo.database;
        // (3.71.0) مساحة حتمية — الحذف السحابي لا يصيب مساحة بالاختيار العشوائي.
        final ws = await ensureWorkspace(db, repo: repo);
        if (url.isNotEmpty) {
          await CloudJoin.deleteIndividualWorkspace(repo,
              backendUrl: url, workspaceId: ws);
          // فهرس Google يُحذف أيضاً — الحساب المحذوف لا يُسترجع.
          await CloudJoin.forgetIndex(repo, backendUrl: url);
        }
        // حذف هوية الحساب في Firebase Auth بعد حذف عقدة المساحة (بينما الرمز ما زال صالحاً).
        if (FirebaseAuthRest.hasAccountSession) {
          final authDeleted = await FirebaseAuthRest.deleteAccount();
          if (!authDeleted) {
            final code = FirebaseAuthRest.lastDeleteAccountError ?? '';
            DiagnosticLogger.instance.recordError(
              'settings.delete_account.auth',
              code.isEmpty ? 'UNKNOWN' : code,
            );
            if (mounted && code.isNotEmpty && code != 'NO_AUTH_SESSION') {
              await showDialog<void>(
                context: context,
                barrierDismissible: false,
                builder: (ctx) => AlertDialog(
                  title: Text(
                    ctx.tr('تنبيه حذف هوية الدخول', 'Login Identity Notice'),
                  ),
                  content: Text(
                    code.contains('CREDENTIAL_TOO_OLD')
                        ? ctx.tr(
                            'تم حذف بيانات المنشأة، لكن حذف هوية الدخول يتطلب تسجيل دخول حديث ثم إعادة المحاولة.',
                            'Workspace data was deleted. Removing login identity requires a recent sign-in.',
                          )
                        : ctx.tr(
                            'تم حذف بيانات المنشأة، لكن تعذّر حذف هوية الدخول حالياً ($code). يمكنك إعادة المحاولة بعد تسجيل الدخول مجدداً.',
                            'Workspace data was deleted, but removing login identity failed ($code). You can retry after signing in again.',
                          ),
                    style: const TextStyle(height: 1.55),
                  ),
                  actions: [
                    FilledButton(
                      onPressed: () => Navigator.pop(ctx),
                      child: Text(ctx.tr('حسناً', 'OK')),
                    ),
                  ],
                ),
              );
            }
          }
        }
        // فك ربط Google إن وُجد (أفضل جهد — الجدول يُمحى محلياً على أي حال).
        try {
          await GoogleAuthService(db).signOut();
        } catch (e) {
          DiagnosticLogger.instance.recordError('settings.delete_account.sign_out', e);
        }
      } catch (e) {
        DiagnosticLogger.instance.recordError('settings.delete_account.cloud', e);
      }
      // 2) المحلي: مسح كامل (ملف القاعدة + الوسائط + ملفات الاقتران).
      await FactoryReset.wipeAllLocalData();
      Sfx.success();
      if (!mounted) return;
      // 3) إقلاع نظيف → شاشة الترحيب (كأنه تثبيت جديد).
      try {
        await repo.initSyncInfra().timeout(const Duration(seconds: 8));
      } catch (_) {}
      try {
        await engine.start();
      } catch (_) {}
      if (!mounted) return;
      Navigator.of(context).pushAndRemoveUntil(
        MaterialPageRoute(builder: (_) => const SplashScreen()),
        (_) => false,
      );
    } catch (e) {
      if (mounted) {
        setState(() => _busy = false);
        showSnack(context, 'تعذّر حذف الحساب: $e', error: true);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final isVisit = ref.watch(isVisitModeProvider);
    return Card(
      color: Colors.red.withValues(alpha: .05),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: Colors.red.withValues(alpha: .35)),
      ),
      child: ListTile(
        enabled: !_busy && !isVisit,
        leading: _busy
            ? const SizedBox(
                width: 22,
                height: 22,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : const Icon(Icons.person_remove_alt_1_outlined, color: Colors.red),
        title: Text(context.tr('حذف الحساب نهائياً'),
            style: const TextStyle(fontWeight: FontWeight.w800, color: Colors.red)),
        subtitle: Text(
          context.tr('يحذف كل بياناتك محلياً ومن قاعدة البيانات — عدا بصمة الجهاز والاشتراك المدفوع.', 'Deletes all your local and cloud data except device fingerprint and paid subscription.'),
          style: const TextStyle(fontSize: 11.5, height: 1.5),
        ),
        trailing: Icon(Directionality.of(context) == TextDirection.ltr ? Icons.chevron_right : Icons.chevron_left),
        onTap: (_busy || isVisit) ? null : _delete,
      ),
    );
  }
}

// ==================== (3.70) النسخ الاحتياطي التلقائي ====================

/// جدولة [كل ساعتين / يومياً في وقت محدد] + لقطة SQLite محلية باسم
/// backup_{store_id}_{timestamp}.db + وجهة Google Drive مجانية ودائمة
/// للجميع (لا تُحجب بانتهاء التجربة — السحابة الخاصة وحدها المقيدة).
class _AutoBackupSection extends StatelessWidget {
  const _AutoBackupSection();

  @override
  Widget build(BuildContext context) => const _Collapsible(
        title: 'النسخ الاحتياطي التلقائي',
        icon: Icons.autorenew_rounded,
        color: AppColors.primary2,
        children: [_AutoBackupControls()],
      );
}

class _AutoBackupControls extends ConsumerStatefulWidget {
  const _AutoBackupControls();

  @override
  ConsumerState<_AutoBackupControls> createState() =>
      _AutoBackupControlsState();
}

class _AutoBackupControlsState extends ConsumerState<_AutoBackupControls> {
  String _mode = 'off';
  final _timeCtl = TextEditingController(text: '02:00');
  bool _drive = true;
  bool _busy = false;
  bool _loaded = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _timeCtl.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final st = await ref.read(repoProvider).settings();
    if (!mounted) return;
    setState(() {
      _mode = st[AutoBackupService.kModeKey] ?? 'off';
      _timeCtl.text = st[AutoBackupService.kTimeKey] ?? '02:00';
      _drive = (st[AutoBackupService.kDriveKey] ?? '1') == '1';
      _loaded = true;
    });
  }

  Future<void> _set(String key, String value) async {
    if (ref.read(isVisitModeProvider) || ref.read(repoProvider).isVisitMode) {
      if (mounted) {
        showSnack(context, 'وضع الزيارة للمعاينة فقط — أنهِ الزيارة لتعديل الجدولة', error: true);
      }
      return;
    }
    await ref.read(repoProvider).setSetting(key, value);
  }

  Future<void> _runNow() async {
    if (ref.read(isVisitModeProvider) || ref.read(repoProvider).isVisitMode) {
      showSnack(context, 'وضع الزيارة للمعاينة فقط — أنهِ الزيارة للنسخ الاحتياطي', error: true);
      return;
    }
    setState(() => _busy = true);
    try {
      await AutoBackupService.runScheduled(ref.read(repoProvider));
      if (mounted) showSnack(context, 'أُنشئت نسخة احتياطية تلقائية');
    } catch (e) {
      if (mounted) showSnack(context, 'تعذّر النسخ: $e', error: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!_loaded) return const SizedBox(height: 40);
    final isVisit = ref.watch(isVisitModeProvider);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        DropdownButtonFormField<String>(
          initialValue: _mode,
          decoration:
              InputDecoration(labelText: context.tr('الجدولة'), isDense: true),
          items: [
            DropdownMenuItem(value: 'off', child: Text(context.tr('إيقاف'))),
            DropdownMenuItem(value: 'every2h', child: Text(context.tr('كل ساعتين'))),
            DropdownMenuItem(value: 'daily', child: Text(context.tr('يومياً في وقت محدد'))),
          ],
          onChanged: isVisit
              ? null
              : (v) {
                  if (v == null) return;
                  setState(() => _mode = v);
                  _set(AutoBackupService.kModeKey, v);
                },
        ),
        if (_mode == 'daily') ...[
          const SizedBox(height: 10),
          TextField(
            controller: _timeCtl,
            enabled: !isVisit,
            decoration: InputDecoration(
              labelText: context.tr('الوقت يومياً (HH:MM — 24 ساعة)'),
              isDense: true,
            ),
            keyboardType: TextInputType.datetime,
            onSubmitted: isVisit
                ? null
                : (v) => _set(AutoBackupService.kTimeKey, v.trim()),
          ),
        ],
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: Text(context.tr('Google Drive — مجاني ودائم'),
              style: const TextStyle(fontSize: 13)),
          subtitle: Text(
            context.tr('حفظ تلقائي في حساب Drive للنسخ فقط دون تسجيل دخول أو مزامنة المنشأة.'),
            style: const TextStyle(fontSize: 11),
          ),
          value: _drive,
          onChanged: isVisit
              ? null
              : (v) {
                  setState(() => _drive = v);
                  _set(AutoBackupService.kDriveKey, v ? '1' : '0');
                },
        ),
        const SizedBox(height: 4),
        FilledButton.icon(
          onPressed: (_busy || isVisit) ? null : _runNow,
          icon: _busy
              ? const SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(strokeWidth: 2))
              : const Icon(Icons.backup_rounded, size: 17),
          label: Text(context.tr('نسخ الآن')),
        ),
        const SizedBox(height: 6),
        Builder(
          builder: (ctx) {
            final wsModeCur =
                ref.watch(workspaceModeProvider).valueOrNull ?? 'standalone';
            final stCur =
                ref.watch(settingsProvider).valueOrNull ?? const <String, String>{};
            final gLinkedCur =
                ref.watch(googleLinkedProvider).valueOrNull ?? false;
            final isLocalCur = isPureLocalStandaloneState(
              workspaceMode: wsModeCur,
              settings: stCur,
              googleLinked: gLinkedCur,
            );
            return Text(
              isLocalCur
                  ? ctx.tr('تُحفظ اللقطة المحلية تلقائياً على جهازك مع إمكانية رفعها إلى Drive عند تفعيله.')
                  : ctx.tr('تُحفظ اللقطة المحلية باسم backup_{store_id}_{timestamp}.db — والنسخ إلى السحابة الخاصة متاح أثناء التجربة أو الاشتراك فقط.'),
              style: const TextStyle(fontSize: 10.5, height: 1.5),
            );
          },
        ),
      ],
    );
  }
}

/// شاشة مستقلة لمعلومات جهاز العمل وتحديثات التطبيق (متاحة لجميع الأدوار من القائمة الجانبية).
class DeviceAndUpdatesScreen extends StatelessWidget {
  const DeviceAndUpdatesScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Scaffold(
      backgroundColor: isDark ? AppColors.dBg : Colors.white,
      appBar: AppBar(
        backgroundColor: isDark ? AppColors.dSurface : Colors.white,
        surfaceTintColor: Colors.transparent,
        title: Text(context.tr('التحديثات')),
      ),
      body: const _DeviceAndUpdatesBody(),
    );
  }
}

class _DeviceAndUpdatesBody extends StatelessWidget {
  const _DeviceAndUpdatesBody();

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return LayoutBuilder(
      builder: (context, constraints) {
        final isDesktop = isDesktopLayout(context);
        final list = ListView(
          padding: EdgeInsets.fromLTRB(
            isDesktop ? 24 : 14,
            isDesktop ? 18 : 14,
            isDesktop ? 24 : 14,
            120,
          ),
          children: [
            Consumer(
              builder: (ctx, rref, _) {
                final stMap =
                    rref.watch(settingsProvider).valueOrNull ?? const {};
                final wsModeCur =
                    rref.watch(workspaceModeProvider).valueOrNull ??
                        'standalone';
                final isLinked = wsModeCur != 'standalone';
                final devName = rref.watch(ownDeviceNameProvider).valueOrNull ??
                    (isLinked ? context.tr('جهاز عضو بالمنشأة') : context.tr('جهاز محلي'));
                final curU = rref.watch(currentUserProvider).valueOrNull;
                final ownDevId = (stMap['sync.deviceId'] ?? '').trim();
                return Card(
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Container(
                              width: 44,
                              height: 44,
                              decoration: BoxDecoration(
                                color: const Color(0xFF0284C7)
                                    .withValues(alpha: 0.12),
                                borderRadius: BorderRadius.circular(12),
                              ),
                              child: const Icon(
                                Icons.devices_rounded,
                                color: Color(0xFF0284C7),
                                size: 24,
                              ),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    devName,
                                    style: const TextStyle(
                                      fontWeight: FontWeight.w800,
                                      fontSize: 15,
                                    ),
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    ctx.tr('المستخدم: ${curU?.name ?? "عضو"} (${curU?.role.label ?? "مستخدم"})', 'User: ${curU?.name ?? "Member"} (${curU != null ? ctx.tr(curU.role.label) : ctx.tr("مستخدم", "User")})'),
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: AppColors.text2Of(ctx),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 4,
                              ),
                              decoration: BoxDecoration(
                                color: (isLinked
                                        ? const Color(0xFF10B981)
                                        : const Color(0xFF64748B))
                                    .withValues(alpha: 0.12),
                                borderRadius: BorderRadius.circular(8),
                              ),
                              child: Text(
                                ctx.tr(isLinked ? 'متصل بالمنشأة' : 'محلي'),
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w800,
                                  color: isLinked
                                      ? const Color(0xFF10B981)
                                      : const Color(0xFF64748B),
                                ),
                              ),
                            ),
                          ],
                        ),
                        if (ownDevId.isNotEmpty) ...[
                          const SizedBox(height: 8),
                          Text(
                            ctx.tr('معرف الجهاز: $ownDevId', 'Device ID: $ownDevId'),
                            style: TextStyle(
                              fontSize: 11,
                              color: AppColors.text3Of(ctx),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                );
              },
            ),
            const SizedBox(height: 12),
            const UpdateSection(),
            const SizedBox(height: 14),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  children: [
                    Text(
                      context.tr('المحاسب', 'Almohaseb'),
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    const SizedBox(height: 4),
                    Text(
                      appVersionLabel,
                      style: TextStyle(
                        fontSize: 12,
                        color: AppColors.text3Of(context),
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      context.tr('تطوير: منير الوصابي 774190040', 'Developed by: Moneer Al-Wasabi 774190040'),
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: AppColors.text3Of(context),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        );
        final content = isDesktop
            ? Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 920),
                  child: list,
                ),
              )
            : list;
        return ColoredBox(
          color: isDark ? AppColors.dBg : Colors.white,
          child: content,
        );
      },
    );
  }
}

/// نافذة انتظار موافقة مدير المجموعة على طلب المغادرة
class _LeavePendingDialog extends StatefulWidget {
  final String backendUrl;
  final String workspaceId;
  final String deviceId;
  final Repo repo;
  final WidgetRef ref;

  const _LeavePendingDialog({
    required this.backendUrl,
    required this.workspaceId,
    required this.deviceId,
    required this.repo,
    required this.ref,
  });

  @override
  State<_LeavePendingDialog> createState() => _LeavePendingDialogState();
}

class _LeavePendingDialogState extends State<_LeavePendingDialog> {
  Timer? _pollTimer;
  bool _leaving = false;

  @override
  void initState() {
    super.initState();
    _startPolling();
  }

  void _startPolling() {
    _pollTimer = Timer.periodic(const Duration(seconds: 2), (_) async {
      if (_leaving || !mounted) return;
      try {
        final approved = await CloudJoin.checkLeaveOrEvicted(
          backendUrl: widget.backendUrl,
          workspaceId: widget.workspaceId,
          deviceId: widget.deviceId,
        );
        if (approved && mounted) {
          _leaving = true;
          _pollTimer?.cancel();
          Navigator.of(context, rootNavigator: true).pop();
          await widget.repo.resetToStandaloneAfterExpulsion();
          await FirebaseAuthRest.clearSession(widget.repo);
          try {
            final db = await widget.repo.database;
            await GoogleAuthService(db).signOut();
          } catch (_) {}
          // (دفعة الواجهات) لا إبطال لمزوّد المستودع هنا: المزوّد مُتجاوَز
          // بقيمة ثابتة في main.dart، فالإبطال بلا أثر — والأخطر أنه يُنفَّذ
          // بعد pop الحوار (المرجع صار مفكوكاً) فيرمي داخل catch الصامت
          // فيُبتلع معه التنقّل إلى شاشة البداية ويبقى المستخدم على شاشة
          // بياناتها مُصفّرة. التنقّل أولاً وبلا شرط.
          rootNavigatorKey.currentState?.pushAndRemoveUntil(
            MaterialPageRoute(
              builder: (_) => const OnboardingScreen(
                initialNotice: 'تم إلغاء الوصول / ارتباطك ملغى من قِبل المنشأة',
              ),
            ),
            (route) => false,
          );
        }
      } catch (_) {}
    });
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      icon: const Icon(Icons.hourglass_top_rounded, color: Colors.orange, size: 40),
      title: Text(context.tr('بانتظار موافقة مدير المجموعة')),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const CircularProgressIndicator(),
          const SizedBox(height: 16),
          Text(
            context.tr('تم إرسال طلب المغادرة إلى مدير المجموعة.\nفور موافقة المدير، سيتم فك ارتباط الجهاز تلقائياً، وحذف بيانات المجموعة، والعودة إلى شاشة البداية لاختيار نوع الحساب.', 'Leave request sent to group admin.\nOnce approved, this device will automatically unlink, group data will be cleared, and you will return to the start screen.'),
            textAlign: TextAlign.center,
            style: const TextStyle(height: 1.5, fontSize: 13),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () async {
            _pollTimer?.cancel();
            try {
              await CloudJoin.deleteJoinRequest(
                backendUrl: widget.backendUrl,
                workspaceId: widget.workspaceId,
                deviceId: widget.deviceId,
              );
            } catch (_) {}
            if (context.mounted) {
              Navigator.of(context).pop();
              showSnack(context, context.tr('تم إلغاء طلب المغادرة.'));
            }
          },
          child: Text(context.tr('إلغاء الطلب')),
        ),
      ],
    );
  }
}

/// (المرحلة 5) بطاقة فتح شاشة «فحص صحة البيانات» — للمالك/المدير فقط، قراءة فقط 100%.
class _DataHealthCard extends StatelessWidget {
  const _DataHealthCard();

  @override
  Widget build(BuildContext context) {
    return Card(
      child: ListTile(
        leading: const Icon(
          Icons.monitor_heart_outlined,
          color: Color(0xFF059669),
        ),
        dense: true,
        title: Text(context.tr('فحص صحة البيانات')),
        trailing: Icon(Directionality.of(context) == TextDirection.ltr ? Icons.chevron_right : Icons.chevron_left),
        onTap: () {
          Navigator.of(context).push(
            MaterialPageRoute(
              builder: (_) => const DataHealthScreen(),
            ),
          );
        },
      ),
    );
  }
}

/// (المرحلة 1) بطاقة «إعادة مطابقة المخزون» على خطوتين:
/// (أ) معاينة جدول الفروقات فقط (الاسم | الحالي | المقترح | الفرق | السبب) بدون أي كتابة.
/// (ب) اعتماد وتطبيق للمالك/المدير فقط مع أخذ لقطة أمان مسبقة قبل التطبيق.
class _InventoryMaintenanceCard extends ConsumerWidget {
  const _InventoryMaintenanceCard();

  Future<void> _run(BuildContext context, WidgetRef ref) async {
    if (ref.read(isVisitModeProvider) || ref.read(repoProvider).isVisitMode) {
      showSnack(
        context,
        'وضع الزيارة للمعاينة فقط — أنهِ الزيارة لصيانة المخزون',
        error: true,
      );
      return;
    }
    final repo = ref.read(repoProvider);
    final isOwner = await repo.isWorkspaceOwner();

    try {
      final preview = await repo.previewInventoryReconciliation();
      if (!context.mounted) return;
      if (preview.isEmpty) {
        showSnack(context, 'المخزون مطابق بالفعل — لا توجد أي فروقات');
        return;
      }

      var baselinedCount = 0;
      final selectedIds = await InventoryReconcileDialog.show(
        context,
        preview: preview,
        isOwner: isOwner,
        onBaselineCurrentInventory: isOwner
            ? () async {
                baselinedCount = await repo.baselineCurrentInventoryAsTruth(
                  createSafetySnapshot: true,
                );
              }
            : null,
      );
      if (baselinedCount > 0) {
        if (!context.mounted) return;
        showSnack(
          context,
          'تم أخذ لقطة أمان واعتماد المخزون الحالي كخط أساس موثّق لـ $baselinedCount صنفاً دون تغيير أي كمية.',
        );
        return;
      }
      if (selectedIds == null || selectedIds.isEmpty || !isOwner) return;

      final fixed = await repo.reconcileInventory(
        pushToCloud: true,
        managerApproved: true,
        createSafetySnapshot: true,
        selectedItemIds: selectedIds,
      );
      if (!context.mounted) return;
      showSnack(
        context,
        fixed > 0
            ? 'تم أخذ لقطة أمان وتطبيق المطابقة للمحدد: صُحّح $fixed صنفاً ورُفعت الأرصدة للسحابة'
            : 'المخزون مطابق بالفعل — لا حاجة لأي تصحيح',
      );
    } catch (e) {
      if (!context.mounted) return;
      showSnack(context, 'تعذّرت المطابقة: $e', error: true);
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final isVisit = ref.watch(isVisitModeProvider);
    return Card(
      child: ListTile(
        enabled: !isVisit,
        leading: const Icon(
          Icons.fact_check_outlined,
          color: Color(0xFF0284C7),
        ),
        dense: true,
        title: Text(context.tr('مطابقة المخزون')),
        trailing: Icon(Directionality.of(context) == TextDirection.ltr ? Icons.chevron_right : Icons.chevron_left),
        onTap: isVisit ? null : () => _run(context, ref),
      ),
    );
  }
}

/// قسم إعدادات إشعارات المبيعات اليومية والورديات وجاهزية العمل في الخلفية.
class _DailyAndShiftNotificationsSection extends ConsumerStatefulWidget {
  const _DailyAndShiftNotificationsSection();

  @override
  ConsumerState<_DailyAndShiftNotificationsSection> createState() =>
      _DailyAndShiftNotificationsSectionState();
}

class _DailyAndShiftNotificationsSectionState
    extends ConsumerState<_DailyAndShiftNotificationsSection> {
  bool _notifPerm = true;
  bool _batteryExempt = true;
  bool _exactAlarmOk = true;
  bool _checkingOs = false;
  bool _testingNow = false;

  @override
  void initState() {
    super.initState();
    _refreshOsReadiness();
  }

  Future<void> _refreshOsReadiness() async {
    if (!PlatformInfo.isAndroid) return;
    if (mounted) setState(() => _checkingOs = true);
    try {
      final hasN = await NexKeepAlive.hasPermission(NexKeepAlive.permNotifications);
      final batt = await NexKeepAlive.isBatteryExempt();
      final exact = await NexKeepAlive.canScheduleExactAlarms();
      if (mounted) {
        setState(() {
          _notifPerm = hasN;
          _batteryExempt = batt;
          _exactAlarmOk = exact;
        });
      }
    } finally {
      if (mounted) setState(() => _checkingOs = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cfgAsync = ref.watch(dailyNotifyConfigProvider);
    final cfg = cfgAsync.valueOrNull ?? const DailyNotifyConfig();
    final repo = ref.read(repoProvider);
    final isVisit = ref.watch(isVisitModeProvider);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SwitchListTile(
          key: const ValueKey('settings_daily_notify_switch'),
          contentPadding: EdgeInsets.zero,
          secondary: const Icon(Icons.trending_up_rounded, color: Color(0xFF10B981)),
          dense: true,
          title: Text(context.tr('ملخص المبيعات اليومي')),
          value: cfg.dailyEnabled,
          onChanged: isVisit
              ? null
              : (v) async {
                  await DailyHarvestService.saveConfig(repo, dailyEnabled: v);
                  await DailyHarvestService.syncNativeSchedule(repo);
                  ref.invalidate(dailyNotifyConfigProvider);
                  bump(ref);
                  Sfx.tap();
                },
        ),
        if (cfg.dailyEnabled) ...[
          ListTile(
            key: const ValueKey('settings_daily_notify_time_tile'),
            contentPadding: EdgeInsets.zero,
            enabled: !isVisit,
            leading: const Icon(Icons.nightlight_round, color: Color(0xFF6366F1)),
            dense: true,
            title: Text(context.tr('وقت الملخص')),
            subtitle: Text(
              context.l10n.isEn ? '${cfg.hour.toString().padLeft(2, '0')}:${cfg.minute.toString().padLeft(2, '0')}' : cfg.arabicDailyTimeLabel,
              style: const TextStyle(fontSize: 11.5),
            ),
            trailing: Icon(Directionality.of(context) == TextDirection.ltr ? Icons.chevron_right : Icons.chevron_left),
            onTap: isVisit
                ? null
                : () async {
                    final picked = await showTimePicker(
                      context: context,
                      initialTime: TimeOfDay(hour: cfg.hour, minute: cfg.minute),
                    );
                    if (picked == null) return;
                    final formatted =
                        '${picked.hour.toString().padLeft(2, '0')}:${picked.minute.toString().padLeft(2, '0')}';
                    await DailyHarvestService.saveConfig(repo, dailyTime: formatted);
                    await DailyHarvestService.syncNativeSchedule(repo);
                    ref.invalidate(dailyNotifyConfigProvider);
                    bump(ref);
                    Sfx.success();
                    if (context.mounted) {
                      showSnack(
                        context,
                        context.tr('تم ضبط إشعار المبيعات اليومية عند ${DailyHarvestService.formatArabicClock(picked.hour, picked.minute)} ✅', 'Daily sales summary alert set to ${picked.format(context)} ✅'),
                      );
                    }
                  },
          ),
          if (cfg.hour != 0 || cfg.minute != 0)
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: TextButton.icon(
                onPressed: isVisit
                    ? null
                    : () async {
                        await DailyHarvestService.saveConfig(
                          repo,
                          dailyTime: DailyHarvestService.kDefaultDailyTime,
                        );
                        await DailyHarvestService.syncNativeSchedule(repo);
                        ref.invalidate(dailyNotifyConfigProvider);
                        bump(ref);
                        Sfx.tap();
                      },
                icon: const Icon(Icons.restore_rounded, size: 17),
                label: Text(context.tr('إعادة للوقت الافتراضي (12:00 منتصف الليل)')),
              ),
            ),
        ],
        const Divider(height: 1),
        if (ref.watch(subscriptionProvider).valueOrNull?.isSubscribed == true) ...[
          SwitchListTile(
            key: const ValueKey('settings_shift_notify_switch'),
            contentPadding: EdgeInsets.zero,
            secondary: const Icon(Icons.schedule_rounded, color: Color(0xFF0284C7)),
            dense: true,
            title: Text(context.tr('تنبيه نهاية الدوام')),
            value: cfg.shiftEnabled,
            onChanged: isVisit
                ? null
                : (v) async {
                    await DailyHarvestService.saveConfig(repo, shiftEnabled: v);
                    await DailyHarvestService.syncNativeSchedule(repo);
                    ref.invalidate(dailyNotifyConfigProvider);
                    bump(ref);
                    Sfx.tap();
                  },
          ),
          if (cfg.shiftEnabled)
            ListTile(
              key: const ValueKey('settings_shift_default_end_tile'),
              contentPadding: EdgeInsets.zero,
              enabled: !isVisit,
              leading: const Icon(Icons.access_time_filled_rounded, color: Color(0xFF0EA5E9)),
              dense: true,
              title: Text(context.tr('وقت نهاية الدوام')),
              subtitle: Text(
                context.l10n.isEn ? '${cfg.shiftDefaultHour.toString().padLeft(2, '0')}:${cfg.shiftDefaultMinute.toString().padLeft(2, '0')}' : cfg.arabicShiftTimeLabel,
                style: const TextStyle(fontSize: 11.5),
              ),
              trailing: Icon(Directionality.of(context) == TextDirection.ltr ? Icons.chevron_right : Icons.chevron_left),
              onTap: isVisit
                  ? null
                  : () async {
                      final picked = await showTimePicker(
                        context: context,
                        initialTime: TimeOfDay(
                          hour: cfg.shiftDefaultHour,
                          minute: cfg.shiftDefaultMinute,
                        ),
                      );
                      if (picked == null) return;
                      final formatted =
                          '${picked.hour.toString().padLeft(2, '0')}:${picked.minute.toString().padLeft(2, '0')}';
                      await DailyHarvestService.saveConfig(
                        repo,
                        shiftDefaultEnd: formatted,
                      );
                      await DailyHarvestService.syncNativeSchedule(repo);
                      ref.invalidate(dailyNotifyConfigProvider);
                      bump(ref);
                      Sfx.success();
                    },
            ),
        ],
        const SizedBox(height: 6),
        SizedBox(
          width: double.infinity,
          child: OutlinedButton.icon(
            onPressed: _testingNow
                ? null
                : () async {
                    setState(() => _testingNow = true);
                    try {
                      final summary = await DailyHarvestService.checkAndNotify(
                        repo,
                        force: true,
                      );
                      if (!context.mounted) return;
                      if (summary == null || !summary.shouldShow) {
                        showSnack(
                          context,
                          'لا توجد مبيعات مسجلة لليوم بعد (أو لا توجد أصناف) — لن يظهر الإشعار عند تساوي الصفر.',
                        );
                      } else {
                        ref.invalidate(notificationsProvider);
                        ref.invalidate(unreadCountProvider);
                        await DailyHarvestService.showHarvestDialog(context, summary);
                      }
                    } finally {
                      if (mounted) setState(() => _testingNow = false);
                    }
                  },
            icon: const Icon(Icons.notifications_none_rounded, size: 18),
            label: Text(
              context.tr(_testingNow ? 'جارٍ التقييم…' : 'معاينة ملخص المبيعات اليومي الآن'),
            ),
          ),
        ),
        if (PlatformInfo.isAndroid) ...[
          const SizedBox(height: 10),
          NotificationReadinessRow(
            notificationsGranted: _notifPerm,
            batteryExempt: _batteryExempt,
            exactAlarmOk: _exactAlarmOk,
            checking: _checkingOs,
            onRefresh: _refreshOsReadiness,
            onRequestNotifications: () async {
              final granted = await NexKeepAlive.requestPermission(
                NexKeepAlive.permNotifications,
              );
              if (!granted) {
                await NexKeepAlive.openAppNotificationSettings();
              }
              await Future<void>.delayed(const Duration(milliseconds: 400));
              await _refreshOsReadiness();
            },
            onRequestBatteryExempt: () async {
              await NexKeepAlive.requestBatteryExempt();
              await Future<void>.delayed(const Duration(milliseconds: 500));
              await _refreshOsReadiness();
            },
            onOpenExactAlarm: () async {
              await NexKeepAlive.openExactAlarmSettings();
              await Future<void>.delayed(const Duration(milliseconds: 500));
              await _refreshOsReadiness();
            },
          ),
        ],
      ],
    );
  }
}

/// يُنشئ تقريراً تشخيصياً منقّى من التوكنات والمفاتيح السرية لمشاركته عند الإبلاغ عن مشكلة.
String buildRedactedProblemReport({
  required String appVersion,
  required String platformLabel,
  String userNote = '',
  int maxEvents = 15,
}) {
  final buf = StringBuffer()
    ..writeln('=== بلاغ مشكلة — المحاسب بلاس ===')
    ..writeln('الإصدار: $appVersion')
    ..writeln('المنصة: $platformLabel')
    ..writeln('الوقت: ${Fmt.dateTime(DateTime.now())}');
  final cleanNote = DiagnosticLogger.redactSecrets(userNote.trim());
  if (cleanNote.isNotEmpty) {
    buf
      ..writeln()
      ..writeln('وصف المستخدم:')
      ..writeln(cleanNote);
  }
  final events = DiagnosticLogger.instance.recentEvents(limit: maxEvents);
  buf.writeln();
  if (events.isEmpty) {
    buf.writeln('لا توجد أخطاء تشخيصية مسجلة حالياً.');
  } else {
    buf.writeln('آخر الأحداث التشخيصية (${events.length}):');
    for (final e in events) {
      buf.writeln('- ${e.timestampIso} | ${DiagnosticLogger.redactSecrets(e.toString())}');
    }
  }
  return buf.toString().trim();
}

Future<void> _shareOfficialAppLink(BuildContext context) async {
  final text = context.l10n.isEn
      ? 'Almohaseb Plus — Smart Accounting & Inventory System:\n${UpdateService.kFallbackReleaseUrl}'
      : 'تطبيق المحاسب بلاس — النظام المحاسبي الذكي لإدارة المبيعات والمخزون:\n${UpdateService.kFallbackReleaseUrl}';
  if (PlatformInfo.isWindows) {
    await Clipboard.setData(ClipboardData(text: text));
    if (context.mounted) {
      showSnack(
        context,
        context.tr(
          'تم نسخ رابط التطبيق الرسمي للمشاركة',
          'Official app link copied for sharing',
        ),
      );
    }
    return;
  }
  try {
    final res = await Share.share(text);
    if (res.status == ShareResultStatus.unavailable) {
      await Clipboard.setData(
        const ClipboardData(text: UpdateService.kFallbackReleaseUrl),
      );
      if (context.mounted) {
        showSnack(
          context,
          context.tr(
            'تم نسخ رابط التطبيق الرسمي',
            'Official app link copied',
          ),
        );
      }
    }
  } catch (e) {
    DiagnosticLogger.instance.recordError('settings.share_app_link', e);
    await Clipboard.setData(
      const ClipboardData(text: UpdateService.kFallbackReleaseUrl),
    );
    if (context.mounted) {
      showSnack(
        context,
        context.tr(
          'تم نسخ رابط التطبيق الرسمي',
          'Official app link copied',
        ),
      );
    }
  }
}

Future<void> _openProblemReportSheet(
  BuildContext context,
  String appFullVersion,
) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (sheetCtx) => _ProblemReportSheet(
      parentContext: context,
      appFullVersion: appFullVersion,
    ),
  );
}

class _ProblemReportSheet extends StatefulWidget {
  final BuildContext parentContext;
  final String appFullVersion;

  const _ProblemReportSheet({
    required this.parentContext,
    required this.appFullVersion,
  });

  @override
  State<_ProblemReportSheet> createState() => _ProblemReportSheetState();
}

class _ProblemReportSheetState extends State<_ProblemReportSheet> {
  final TextEditingController _noteCtrl = TextEditingController();

  @override
  void dispose() {
    _noteCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final platformLabel = PlatformInfo.isWindows
        ? 'windows'
        : (PlatformInfo.isAndroid ? 'android' : 'other');
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;
    final parentCtx = widget.parentContext;
    return Padding(
      padding: EdgeInsets.fromLTRB(16, 4, 16, bottomInset + 20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            context.tr('بلّغ عن مشكلة', 'Report a Problem'),
            style: const TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w900,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            context.tr(
              'سيُرفق تلقائياً ملخص تقني مُنقّى من أي كلمات مرور أو رموز سرية (بدون بياناتك المالية).',
              'A technical summary redacted of passwords and tokens will be attached automatically (no financial data).',
            ),
            style: TextStyle(
              fontSize: 12,
              color: AppColors.text2Of(context),
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _noteCtrl,
            maxLines: 3,
            decoration: InputDecoration(
              hintText: context.tr(
                'صف المشكلة بإيجاز (اختياري)...',
                'Briefly describe the issue (optional)...',
              ),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
              ),
            ),
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  icon: const Icon(Icons.copy_rounded, size: 18),
                  label: Text(context.tr('نسخ التقرير', 'Copy Report')),
                  onPressed: () async {
                    final report = buildRedactedProblemReport(
                      appVersion: widget.appFullVersion,
                      platformLabel: platformLabel,
                      userNote: _noteCtrl.text,
                    );
                    await Clipboard.setData(ClipboardData(text: report));
                    if (context.mounted) Navigator.pop(context);
                    if (parentCtx.mounted) {
                      showSnack(
                        parentCtx,
                        parentCtx.tr(
                          'تم نسخ التقرير التشخيصي',
                          'Diagnostic report copied',
                        ),
                      );
                    }
                  },
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: FilledButton.icon(
                  icon: const Icon(Icons.share_rounded, size: 18),
                  label: Text(context.tr('مشاركة للدعم', 'Share Report')),
                  onPressed: () async {
                    final report = buildRedactedProblemReport(
                      appVersion: widget.appFullVersion,
                      platformLabel: platformLabel,
                      userNote: _noteCtrl.text,
                    );
                    if (context.mounted) Navigator.pop(context);
                    if (PlatformInfo.isWindows) {
                      await Clipboard.setData(ClipboardData(text: report));
                      if (parentCtx.mounted) {
                        showSnack(
                          parentCtx,
                          parentCtx.tr(
                            'تم نسخ التقرير التشخيصي',
                            'Diagnostic report copied',
                          ),
                        );
                      }
                      return;
                    }
                    try {
                      await Share.share(report);
                    } catch (e) {
                      DiagnosticLogger.instance
                          .recordError('settings.share_problem_report', e);
                      await Clipboard.setData(ClipboardData(text: report));
                      if (parentCtx.mounted) {
                        showSnack(
                          parentCtx,
                          parentCtx.tr(
                            'تم نسخ التقرير التشخيصي',
                            'Diagnostic report copied',
                          ),
                        );
                      }
                    }
                  },
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
