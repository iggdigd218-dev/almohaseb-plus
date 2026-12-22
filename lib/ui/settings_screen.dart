import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/app_version.dart';
import '../core/business_activity.dart';
import '../core/db_init.dart' show isDesktop;
import '../core/factory_reset.dart';
import '../core/keep_alive_service.dart';
import '../core/l10n.dart';
import '../core/models.dart';
import '../core/security.dart';
import '../core/sfx.dart';
import '../core/theme.dart';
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
import '../services/floating_pos_service.dart';
import 'splash.dart' show SplashScreen;
import 'trial_ui.dart' show SubscriptionDetailsSection;
import 'update_section.dart';
import 'account_section.dart';
import 'profile_dialog.dart' show showAccountProfileDialog;
import 'appearance_screen.dart';
import 'data_health_screen.dart';
import 'join_approval_flow.dart' show startJoinApprovalFlow;
import 'package:url_launcher/url_launcher.dart';
import 'logout_flow.dart' show showLogoutRequestsSheet, showSecuredLogout;
import 'support_chat_screen.dart';
import 'gemini_assistant_sheet.dart';
import 'widgets.dart';
import '../core/cloud_config.dart';
import '../core/desktop.dart';
import '../core/platform_info.dart';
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
        title: const Text('إرجاع الإدارة للمالك السابق'),
        content: Text(
          'ستعود ملكية مساحة العمل فوراً إلى «$prevName» ويصله إشعار: '
          '«لقد تم استلام صلاحية المدير وعادت إليك».\n\n'
          'سيتحول جهازك إلى عضو بدور «عرض فقط» (يمكن للمدير تغييره '
          'لاحقاً).\n\nهل تريد المتابعة؟',
          style: const TextStyle(height: 1.6),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('إلغاء'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
                backgroundColor: const Color(0xFFB45309)),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('إرجاع الإدارة'),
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
        title: const Text('استرداد ملكية مساحة العمل'),
        content: const Text(
          'أنت منشئ هذه المساحة — سجلك محفوظ في السحابة بشكل دائم.\n\n'
          'سيتم التحقق من سجل المنشئ سحابياً ثم تستعيد الملكية فوراً: '
          'تصبح أنت المدير، ويتحول المالك الحالي إلى عضو، ويُبثّ التغيير '
          'لكل الأجهزة.\n\nهل تريد الاسترداد الآن؟',
          style: TextStyle(height: 1.6),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('إلغاء'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
                backgroundColor: const Color(0xFF7C3AED)),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('استرداد الملكية'),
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
        title: const Text('استرجاع إدارة الأجهزة'),
        content: const Text(
          'ستستعيد إدارة المنشأة والأجهزة وتصبح المدير من جديد، ويتحول الجهاز '
          'الذي سلّمته الإدارة إلى عضو.\n\n'
          'استخدم هذا فقط إذا تعذّر تفعيل الإدارة على الجهاز الجديد.\n\n'
          'هل تريد المتابعة؟',
          style: TextStyle(height: 1.6),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('إلغاء'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
                backgroundColor: const Color(0xFFB45309)),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('استرجاع الإدارة'),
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
        title: const Text('طلب مغادرة المجموعة'),
        content: const Text(
          'سيُرسل طلبك إلى مدير المجموعة. بعد موافقته تُحذف بيانات '
          'المجموعة من جهازك نهائياً ويعود جهازك مستقلاً.\n\nهل أنت متأكد؟',
          style: TextStyle(height: 1.6),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('إلغاء'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.orange),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('إرسال الطلب'),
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
    final currencies = ref.watch(currenciesProvider).valueOrNull ?? [];

    return settings.when(
      loading: () => const Center(
        child: Padding(
          padding: EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              CircularProgressIndicator(),
              SizedBox(height: 12),
              Text('جارٍ تحميل الإعدادات…'),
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
                label: const Text('إعادة المحاولة'),
              ),
            ],
          ),
        ),
      ),
      data: (st) {
        _hydrate(st);
        final isRestaurant =
            isRestaurantBusinessActivity(st['businessActivity']);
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
                ? storedType
                : (wsMode == 'standalone' ? 'individual' : 'enterprise'));
        final isIndividual = accountType != 'enterprise';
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
                                  child: const Row(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Icon(Icons.verified_user_outlined,
                                          size: 18, color: Color(0xFF0284C7)),
                                      SizedBox(width: 8),
                                      Expanded(
                                        child: Text(
                                          'البريد الإلكتروني ورقم الهاتف الأساسي للحساب محميان ومرتبطان بالهوية السحابية ولا يُعدّلان من هنا؛ وتعتمد الفواتير وكشوفات الحساب رقم الواتساب تلقائياً عند عدم وجود رقم آخر.',
                                          style: TextStyle(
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
                                leading: const Icon(Icons.currency_exchange),
                                title: const Text('العملة الافتراضية'),
                                subtitle: Text(st['defaultCurrency'] ?? 'YER'),
                                trailing: const Icon(Icons.chevron_left),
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
                                  title: const Text('تفعيل وضع المحاسبة'),
                                  subtitle: const Text(
                                    'إظهار القوائم والدفاتر المحاسبية والتقارير التفصيلية وسندات القبض والصرف بجانب نقطة البيع (مخفي افتراضياً لنشاط المأكولات)',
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
                                  title: const Text(
                                    'تقسيم الفواتير الحرارية حسب الأقسام + فاتورة الزبون',
                                  ),
                                  subtitle: const Text(
                                    'عند وجود أصناف من أكثر من قسم في الفاتورة، يتم إصدار تذكرة مستقلة لكل قسم مع إرفاق فاتورة الزبون المجمّعة بشكل تسلسلي دون تكرار خصم المخزون',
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
                                    title: const Text('ترتيب الطباعة التسلسلية'),
                                    subtitle: Text(
                                      (st[kRestaurantSplitPrintOrderKey] ?? 'sections_first') ==
                                              'customer_first'
                                          ? 'الترتيب المعتمد: تُطبع فاتورة الزبون المجمّعة أولاً ثم تذاكر الأقسام بالتتابع'
                                          : 'الترتيب المعتمد: تُطبع تذاكر الأقسام أولاً بالتتابع ثم فاتورة الزبون المجمّعة في النهاية',
                                    ),
                                    trailing: DropdownButton<String>(
                                      value: (st[kRestaurantSplitPrintOrderKey] ?? 'sections_first') ==
                                              'customer_first'
                                          ? 'customer_first'
                                          : 'sections_first',
                                      underline: const SizedBox.shrink(),
                                      items: const [
                                        DropdownMenuItem(
                                          value: 'sections_first',
                                          child: Text('الأقسام أولاً ثم الزبون'),
                                        ),
                                        DropdownMenuItem(
                                          value: 'customer_first',
                                          child: Text('الزبون أولاً ثم الأقسام'),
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
                                title: const Text('نوع العملية الافتراضي'),
                                subtitle: const Text(
                                  'يُختار تلقائياً عند فتح شاشة إضافة عملية',
                                ),
                                trailing: DropdownButton<String>(
                                  value: st['defaultOp'] ?? 'inflow',
                                  underline: const SizedBox.shrink(),
                                  items: const [
                                    DropdownMenuItem(
                                      value: 'inflow',
                                      child: Text('قبض (مبيعة/دفعة)'),
                                    ),
                                    DropdownMenuItem(
                                      value: 'debit',
                                      child: Text('عليه (دين آجل)'),
                                    ),
                                    DropdownMenuItem(
                                      value: 'outflow',
                                      child: Text('صرف'),
                                    ),
                                    DropdownMenuItem(
                                      value: 'credit',
                                      child: Text('له (دائن)'),
                                    ),
                                    DropdownMenuItem(
                                      value: 'revenue',
                                      child: Text('إيراد'),
                                    ),
                                    DropdownMenuItem(
                                      value: 'expense',
                                      child: Text('مصروف'),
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
                                  title: const Text('تنبيه انخفاض المخزون'),
                                  subtitle: const Text(
                                    'تحذير عند بيع صنف وصل لحد إعادة الطلب',
                                  ),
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
                                  title: const Text(
                                      'السماح بالبيع عند نفاد الرصيد الدفتري'),
                                  subtitle: const Text(
                                    'تفعيل: يسمح ببيع صنف نفد رصيده (حركة سالبة مع '
                                    'تنبيه). تعطيل: نقطة البيع تمنع الإضافة عند النفاد.',
                                  ),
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
                                    const Text('قفل السجلات المالية القديمة'),
                                subtitle: Text(
                                  (int.tryParse(st['auditLockDays'] ?? '0') ??
                                              0) <=
                                          0
                                      ? 'معطل — كل السجلات قابلة للتعديل حسب الصلاحيات'
                                      : 'السجلات الأقدم من ${st['auditLockDays']} يوماً '
                                          'مقفلة ضد التعديل والحذف لغير المدير',
                                ),
                                trailing: const Icon(Icons.chevron_left),
                                onTap: isVisit
                                    ? null
                                    : () async {
                                        final v = await showQuickAmountPad(
                                          context,
                                          title: 'مدة القفل بالأيام (0 = تعطيل)',
                                          initial: double.tryParse(
                                              st['auditLockDays'] ?? '0'),
                                          hint: 'مثال: 30',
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
                                title: const Text('رمز مشرف نقطة البيع (POS Master PIN)'),
                                subtitle: Text(
                                  (st['pos.master_pin'] ?? '').trim().isEmpty
                                      ? 'غير معيّن — مطلوب للموافقة على الخصومات الاستثنائية'
                                      : 'مُعيّن ومحفوظ بأمان (أرقام سرية للمشرف)',
                                ),
                                trailing: const Icon(Icons.chevron_left),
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
                                            title: const Text('رمز مشرف نقطة البيع (PIN)'),
                                            content: TextField(
                                              controller: ctrl,
                                              obscureText: true,
                                              keyboardType: TextInputType.number,
                                              maxLength: 8,
                                              autofocus: true,
                                              decoration: InputDecoration(
                                                labelText: hasExistingPin
                                                    ? 'رمز سري جديد (4–8 أرقام)'
                                                    : 'الرمز السري الجديد (4 أرقام على الأقل)',
                                                hintText: hasExistingPin
                                                    ? 'محفوظ ومشفّر — أدخل رمزاً جديداً للتغيير'
                                                    : null,
                                                border: const OutlineInputBorder(),
                                              ),
                                            ),
                                            actions: [
                                              TextButton(
                                                onPressed: () => Navigator.pop(ctx),
                                                child: const Text('إلغاء'),
                                              ),
                                              if (hasExistingPin)
                                                TextButton(
                                                  onPressed: () => Navigator.pop(ctx, ''),
                                                  style: TextButton.styleFrom(
                                                    foregroundColor: Colors.redAccent,
                                                  ),
                                                  child: const Text('إيقاف الرمز'),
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
                                                child: const Text('حفظ'),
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
                                title: const Text('فتح التطبيق بالبصمة'),
                                subtitle: Text(
                                  _bioSupported
                                      ? 'الوسائل المتاحة: $_bioLabel'
                                      : 'غير متاحة — فعّل بصمة في إعدادات الجهاز',
                                ),
                                value: _bioSupported &&
                                    (st['biometric'] ?? '0') == '1',
                                onChanged: (!_bioSupported || isVisit)
                                    ? null
                                    : (v) async {
                                        if (v) {
                                          final ok =
                                              await Security.authenticate(
                                            reason: 'أكّد بصمتك لتفعيل القفل',
                                          );
                                          if (!ok) {
                                            if (context.mounted) {
                                              showSnack(
                                                  context, 'لم يتم التحقق');
                                            }
                                            return;
                                          }
                                        }
                                        await ref.read(repoProvider).setSetting(
                                            'biometric', v ? '1' : '0');
                                        bump(ref);
                                      },
                              ),
                              const Divider(height: 1),
                              SwitchListTile(
                                contentPadding: EdgeInsets.zero,
                                secondary:
                                    const Icon(Icons.lock_clock_outlined),
                                title: const Text('القفل عند العودة للتطبيق'),
                                subtitle:
                                    const Text('يُطلب التحقق بعد كل تصغير'),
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
                                title: const Text('تغيير كلمة مرور الحساب', style: TextStyle(fontWeight: FontWeight.w700)),
                                subtitle: const Text('تحديث كلمة المرور لحسابك في السحابة والقاعدة المحلية'),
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
                              title: const Text(
                                'تسجيل الخروج',
                                style: TextStyle(
                                  fontWeight: FontWeight.w700,
                                  color: Colors.redAccent,
                                ),
                              ),
                              subtitle: const Text(
                                'إنهاء الجلسة الحالية وإغلاق قاعدة البيانات والعودة لشاشة البداية',
                                style: TextStyle(fontSize: 12),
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
                                title: const Text(
                                  'إرجاع إدارة مساحة العمل للمالك السابق',
                                  style: TextStyle(fontWeight: FontWeight.w800),
                                ),
                                subtitle: Text(
                                  'أنت المدير الحالي بعد تسليم سابق. بنقرة واحدة '
                                  'تعود الإدارة إلى «$prevName» ويصله إشعار فوري.',
                                  style: const TextStyle(
                                      fontSize: 11.5, height: 1.5),
                                ),
                                trailing: const Icon(Icons.chevron_left),
                                onTap: isVisit
                                    ? null
                                    : () => _handbackOwnership(context, prevName),
                              ),
                            ),
                            const SizedBox(height: 12),
                          ],
                          const _Collapsible(
                            title: 'إشعارات المبيعات والورديات وجاهزية الخلفية',
                            icon: Icons.notifications_active_outlined,
                            color: Color(0xFF0284C7),
                            children: [_DailyAndShiftNotificationsSection()],
                          ),
                          const SizedBox(height: 18),
                          // (الزر العائم) أندرويد فقط: فقاعة الاستعلام والبيع
                          // السريع فوق التطبيقات الأخرى + بلاطة الستارة.
                          if (PlatformInfo.isAndroid) ...[
                            const SizedBox(height: 18),
                            _Collapsible(
                              title: 'الزر العائم للبيع السريع',
                              icon: Icons.picture_in_picture_alt_rounded,
                              color: AppColors.primaryOf(context),
                              children: const [_FloatingPosSection()],
                            ),
                          ],
                          // (حساب Google) هوية المؤسسة الدائمة — للمدير المسجل فقط.
                          // لا يُعرض لمستخدم الوضع المحلي غير المسجل لمنع تشتت مسارات الدخول.
                          if ((wsOwner || wsMode == 'standalone') &&
                              !isIndividual &&
                              hasEmailLinked) ...[
                            const SizedBox(height: 18),
                            const _Collapsible(
                              title: 'حساب المؤسسة (Google)',
                              icon: Icons.account_circle_outlined,
                              color: Color(0xFF059669),
                              children: [AccountSection()],
                            ),
                          ],
                          // (الاشتراك) تفاصيل الاشتراك: للمدير فقط — حالة الترخيص
                          // وتاريخ الانتهاء والوقت المتبقي وزر التجديد/الترقية.
                          if ((wsOwner || wsMode == 'standalone') &&
                              !isIndividual &&
                              hasEmailLinked) ...[
                            const SizedBox(height: 18),
                            const _Collapsible(
                              title: 'تفاصيل الاشتراك',
                              icon: Icons.workspace_premium_outlined,
                              color: Color(0xFF7C3AED),
                              children: [SubscriptionDetailsSection()],
                            ),
                          ],
                          // (إدارة الموظفين) طلبات الخروج وإشعارات الأجهزة — لمالك المنشأة فقط
                          if (wsMode != 'standalone' &&
                              wsMode != 'member' &&
                              wsOwner &&
                              !isIndividual) ...[
                            const SizedBox(height: 18),
                            _Collapsible(
                              title: 'إدارة الموظفين',
                              icon: Icons.badge_outlined,
                              color: const Color(0xFF0284C7),
                              children: [
                                Card(
                                  child: ListTile(
                                    enabled: !isVisit,
                                    leading: const Icon(
                                      Icons.fact_check_outlined,
                                      color: Color(0xFF0284C7),
                                    ),
                                    title: const Text('طلبات خروج الموظفين'),
                                    subtitle: const Text(
                                      'مراجعة والموافقة على طلبات تسجيل خروج أو مغادرة أعضاء المنشأة.',
                                      style: TextStyle(
                                          fontSize: 11.5, height: 1.5),
                                    ),
                                    trailing: const Icon(Icons.chevron_left),
                                    onTap: isVisit
                                        ? null
                                        : () => showLogoutRequestsSheet(ref),
                                  ),
                                ),
                                if (wsOwner) ...[
                                  const SizedBox(height: 8),
                                  Card(
                                    child: SwitchListTile(
                                      secondary: const Icon(
                                        Icons.notifications_active_outlined,
                                        color: Color(0xFF059669),
                                      ),
                                      title: const Text(
                                          'إشعارات فورية لكل عمليات الأجهزة'),
                                      subtitle: const Text(
                                        'تنبيه خارجي بصوت التطبيق على جهاز المدير عند كل عملية بيع أو سند أو حركة من الأجهزة الأخرى.',
                                        style: TextStyle(
                                            fontSize: 11.5, height: 1.5),
                                      ),
                                      value: (st['notify.ownerAllPeerOps'] ??
                                              '1') ==
                                          '1',
                                      onChanged: isVisit
                                          ? null
                                          : (v) async {
                                              await ref
                                                  .read(repoProvider)
                                                  .setSetting(
                                                      'notify.ownerAllPeerOps',
                                                      v ? '1' : '0');
                                              bump(ref);
                                            },
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ],
                          // (الدعم والمساعدة) خدمة العملاء والدردشة المباشرة
                          const SizedBox(height: 18),
                          _Collapsible(
                            title: 'الدعم والمساعدة',
                            icon: Icons.support_agent_rounded,
                            color: const Color(0xFF16A34A),
                            children: [
                              Card(
                                color: AppColors.primarySoftOf(context),
                                child: ListTile(
                                  leading: Container(
                                    width: 38,
                                    height: 38,
                                    decoration: BoxDecoration(
                                      color: AppColors.primaryOf(context),
                                      borderRadius: BorderRadius.circular(11),
                                    ),
                                    child: const Icon(
                                      Icons.chat_bubble_outline_rounded,
                                      color: Colors.white,
                                      size: 20,
                                    ),
                                  ),
                                  title: const Text(
                                    'الدعم الفني والدردشة المباشرة',
                                    style: TextStyle(
                                      fontWeight: FontWeight.w800,
                                      fontSize: 14,
                                    ),
                                  ),
                                  subtitle: const Text(
                                    'محادثة مباشرة ومشفرة مع إدارة النظام داخل التطبيق (نص ورموز).',
                                    style: TextStyle(
                                        fontSize: 11.5, height: 1.5),
                                  ),
                                  trailing: const Icon(Icons.chevron_left_rounded),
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
                              const SizedBox(height: 8),
                              Card(
                                color: const Color(0xFFE7F7EE),
                                child: ListTile(
                                  leading: Container(
                                    width: 38,
                                    height: 38,
                                    decoration: BoxDecoration(
                                      color: const Color(0xFF25D366),
                                      borderRadius: BorderRadius.circular(11),
                                    ),
                                    child: const Icon(
                                      Icons.support_agent_rounded,
                                      color: Colors.white,
                                      size: 22,
                                    ),
                                  ),
                                  title: const Text(
                                    'خدمة العملاء (واتساب)',
                                    style: TextStyle(
                                      fontWeight: FontWeight.w800,
                                      fontSize: 14,
                                      color: Color(0xFF128C4B),
                                    ),
                                  ),
                                  subtitle: const Text(
                                    'تواصل مباشر مع فريق الدعم الفني لأي مساعدة أو استفسار.',
                                    style: TextStyle(
                                        fontSize: 11.5,
                                        height: 1.5,
                                        color: Color(0xFF128C4B)),
                                  ),
                                  trailing: const Icon(
                                    Icons.open_in_new_rounded,
                                    color: Color(0xFF128C4B),
                                  ),
                                  onTap: () async {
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
                                  },
                                ),
                              ),
                            ],
                          ),
                          // (قانون 2026-09-19) شريط «الترقية إلى مؤسسة» أُزيل:
                          // إعدادات الفردي محصورة — لا مسارات مؤسسة فيها.
                          // (دفعة 65) الحساب الفردي: خيار «الانضمام إلى مؤسسة قائمة»
                          // يبقى متاحاً ومستقلاً لمن يرغب بالعمل تحت إدارة متجر آخر.
                          if (isIndividual && !hasEmailLinked && wsMode != 'member') ...[
                            const SizedBox(height: 18),
                            _Collapsible(
                              title: 'ترقية المنشأة إلى السحابة أو الانضمام لمجموعة',
                              icon: Icons.cloud_upload_outlined,
                              color: const Color(0xFF0284C7),
                              children: [
                                Card(
                                  child: ListTile(
                                    enabled: !isVisit,
                                    leading: const Icon(
                                      Icons.cloud_upload_rounded,
                                      color: Color(0xFF0284C7),
                                    ),
                                    title: const Text(
                                      'ترقية المنشأة إلى السحابة (حفظ البيانات الحالية)',
                                      style: TextStyle(fontWeight: FontWeight.w800),
                                    ),
                                    subtitle: const Text(
                                      'اربط حساب Google لتحويل منشأتك المحلية إلى منشأة سحابية ورفع كافة سجلاتك الحالية كلقطة تأسيسية (Seed Snapshot) لتصبح المدير المالك دون فقدان أي عملية.',
                                      style: TextStyle(
                                          fontSize: 11.5, height: 1.5),
                                    ),
                                    trailing: const Icon(Icons.chevron_left),
                                    onTap: isVisit
                                        ? null
                                        : () => showAccountProfileDialog(
                                            context, ref),
                                  ),
                                ),
                                const SizedBox(height: 8),
                                Card(
                                  child: ListTile(
                                    enabled: !isVisit,
                                    leading: const Icon(
                                        Icons.group_add_outlined,
                                        color: Color(0xFF7C3AED)),
                                    title: const Text(
                                        'الانضمام إلى مجموعة عبر السحابة'),
                                    subtitle: const Text(
                                      'امسح رمز QR أو أدخل رمز الدعوة — يُفعَّل بعد '
                                      'موافقة المدير.',
                                      style: TextStyle(
                                          fontSize: 11.5, height: 1.5),
                                    ),
                                    trailing: const Icon(Icons.chevron_left),
                                    onTap: isVisit
                                        ? null
                                        : () => startJoinApprovalFlow(
                                            context, ref),
                                  ),
                                ),
                              ],
                            ),
                          ],
                          if (!canEditOrg) ...[
                            // (دفعة 58 — متطلب 11) «طلب مغادرة المجموعة»: يرسل طلباً
                            // للمدير عبر السحابة، وبعد موافقته يُفَكّ ارتباط هذا الجهاز
                            // نظيفاً ويعود مستقلاً.
                            const SizedBox(height: 18),
                            _Collapsible(
                              title: 'مغادرة المجموعة',
                              icon: Icons.logout,
                              color: const Color(0xFFEA580C),
                              children: [
                                ListTile(
                                  contentPadding: EdgeInsets.zero,
                                  enabled: !isVisit,
                                  leading: const Icon(Icons.logout,
                                      color: Color(0xFFEA580C)),
                                  title: const Text('طلب مغادرة المجموعة'),
                                  subtitle: const Text(
                                    'يُرسل طلبك إلى المدير، وبعد موافقته يُفصل جهازك '
                                    'عن المجموعة وتُحذف بياناتها من جهازك ويعود مستقلاً.',
                                    style:
                                        TextStyle(fontSize: 11.5, height: 1.5),
                                  ),
                                  trailing: const Icon(Icons.chevron_left),
                                  onTap: isVisit
                                      ? null
                                      : () => _requestLeaveGroup(context),
                                ),
                              ],
                            ),
                            // (استرداد طارئ — 2) الاسترداد السيادي للمنشئ: هذا
                            // الجهاز أنشأ المساحة لكنه ليس المالك حالياً — خيار
                            // أمان دائم لاسترداد الملكية دون تدخل يدوي في Firebase.
                            if (ref
                                    .watch(creatorRecoveryProvider)
                                    .valueOrNull ==
                                true) ...[
                              const SizedBox(height: 18),
                              _Collapsible(
                                title: 'استرداد ملكية مساحة العمل',
                                icon: Icons.workspace_premium_outlined,
                                color: const Color(0xFF7C3AED),
                                children: [
                                  ListTile(
                                    contentPadding: EdgeInsets.zero,
                                    enabled: !isVisit,
                                    leading: const Icon(Icons.workspace_premium,
                                        color: Color(0xFF7C3AED)),
                                    title:
                                        const Text('استرداد ملكية مساحة العمل'),
                                    subtitle: const Text(
                                      'أنت منشئ هذه المساحة. إن فقدت الإدارة لأي '
                                      'سبب يمكنك استردادها فوراً — يُحدَّث السجل '
                                      'السحابي وتُبثّ الاستعادة لكل الأجهزة.',
                                      style: TextStyle(
                                          fontSize: 11.5, height: 1.5),
                                    ),
                                    trailing: const Icon(Icons.chevron_left),
                                    onTap: isVisit
                                        ? null
                                        : () => _creatorRecover(context),
                                  ),
                                ],
                              ),
                            ],
                            // (صمام أمان) استرجاع الإدارة: يظهر للمدير السابق فقط
                            // خلال 24 ساعة من التسليم — ينقذ الموقف إذا تعثر تفعيل
                            // الإدارة على الجهاز المستلم (جهاز قديم/أندرويد 7).
                            if (ref
                                    .watch(reclaimOwnershipProvider)
                                    .valueOrNull ==
                                true) ...[
                              const SizedBox(height: 18),
                              _Collapsible(
                                title: 'استرجاع الإدارة (صمام الأمان)',
                                icon: Icons.settings_backup_restore_rounded,
                                color: const Color(0xFFB45309),
                                children: [
                                  ListTile(
                                    contentPadding: EdgeInsets.zero,
                                    enabled: !isVisit,
                                    leading: const Icon(
                                        Icons.admin_panel_settings_outlined,
                                        color: Color(0xFFB45309)),
                                    title: const Text('استرجاع إدارة الأجهزة'),
                                    subtitle: const Text(
                                      'سلّمت الإدارة مؤخراً ولم تُفعَّل على الجهاز '
                                      'الجديد؟ يمكنك استعادتها من هنا خلال 24 ساعة '
                                      'من التسليم — تُبثّ الاستعادة لكل الأجهزة.',
                                      style: TextStyle(
                                          fontSize: 11.5, height: 1.5),
                                    ),
                                    trailing: const Icon(Icons.chevron_left),
                                    onTap: isVisit
                                        ? null
                                        : () => _reclaimOwnership(context),
                                  ),
                                ],
                              ),
                            ],
                          ],
                          // (PR-2) صيانة المخزون — للمالك/المدير أو الوضع
                          // المستقل: إعادة مطابقة الأرصدة من السجل التاريخي
                          // ودفع التصحيحات للسحابة فوراً (مخفي لنشاط المطاعم).
                          if (canEditOrg) ...[
                            const SizedBox(height: 18),
                            const _Collapsible(
                              title: 'فحص صحة البيانات',
                              icon: Icons.monitor_heart_outlined,
                              color: Color(0xFF059669),
                              children: [_DataHealthCard()],
                            ),
                          ],
                          if (canEditOrg && !isRestaurant) ...[
                            const SizedBox(height: 18),
                            const _Collapsible(
                              title: 'صيانة المخزون',
                              icon: Icons.fact_check_outlined,
                              color: Color(0xFF0284C7),
                              children: [_InventoryMaintenanceCard()],
                            ),
                          ],
                          const UpdateSection(),
                          const SizedBox(height: 18),
                          Card(
                            child: Padding(
                              padding: const EdgeInsets.all(16),
                              child: Column(
                                children: [
                                  Text(
                                    'المحاسب',
                                    style:
                                        Theme.of(context).textTheme.titleMedium,
                                  ),
                                  const SizedBox(height: 4),
                                  Text(
                                    '$appVersionLabel — تطبيق أصلي بالكامل',
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: AppColors.text3Of(context),
                                    ),
                                  ),
                                  const SizedBox(height: 8),
                                  Text(
                                    'موجب (+) = مستحق لنا «عليه»  ·  سالب (−) = مستحق منا «له»',
                                    textAlign: TextAlign.center,
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      height: 1.6,
                                      color: AppColors.text3Of(context),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ]),
                        // [صفحة جهاز العمل ومعلومات التحديث]
                        _tabPage([
                          Consumer(
                            builder: (ctx, rref, _) {
                              final stMap = rref.watch(settingsProvider).valueOrNull ?? const {};
                              final wsModeCur = rref.watch(workspaceModeProvider).valueOrNull ?? 'standalone';
                              final isLinked = wsModeCur != 'standalone';
                              final devName = rref.watch(ownDeviceNameProvider).valueOrNull ?? (isLinked ? 'جهاز عضو بالمنشأة' : 'جهاز محلي');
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
                                              color: const Color(0xFF0284C7).withValues(alpha: 0.12),
                                              borderRadius: BorderRadius.circular(12),
                                            ),
                                            child: const Icon(Icons.devices_rounded, color: Color(0xFF0284C7), size: 24),
                                          ),
                                          const SizedBox(width: 12),
                                          Expanded(
                                            child: Column(
                                              crossAxisAlignment: CrossAxisAlignment.start,
                                              children: [
                                                Text(
                                                  devName,
                                                  style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 15),
                                                ),
                                                const SizedBox(height: 2),
                                                Text(
                                                  'المستخدم: ${curU?.name ?? "عضو"} (${curU?.role.label ?? "مستخدم"})',
                                                  style: TextStyle(fontSize: 12, color: AppColors.text2Of(ctx)),
                                                ),
                                              ],
                                            ),
                                          ),
                                          Container(
                                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                                            decoration: BoxDecoration(
                                              color: (isLinked ? const Color(0xFF10B981) : const Color(0xFF64748B)).withValues(alpha: 0.12),
                                              borderRadius: BorderRadius.circular(8),
                                            ),
                                            child: Text(
                                              isLinked ? 'متصل بالمنشأة' : 'محلي',
                                              style: TextStyle(
                                                fontSize: 11,
                                                fontWeight: FontWeight.w800,
                                                color: isLinked ? const Color(0xFF10B981) : const Color(0xFF64748B),
                                              ),
                                            ),
                                          ),
                                        ],
                                      ),
                                      if (ownDevId.isNotEmpty) ...[
                                        const SizedBox(height: 8),
                                        Text(
                                          'معرف الجهاز: $ownDevId',
                                          style: TextStyle(fontSize: 11, color: AppColors.text3Of(ctx)),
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
                                    'المحاسب',
                                    style: Theme.of(context).textTheme.titleMedium,
                                  ),
                                  const SizedBox(height: 4),
                                  Text(
                                    '$appVersionLabel — تطبيق أصلي بالكامل',
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: AppColors.text3Of(context),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ]),
        ];
        return Stack(
          children: [
            _SettingsHome(
              pages: pageBodies,
              onSave: isVisit ? null : _saveAll,
              saving: _saving,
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
                            const Icon(Icons.save_outlined,
                                color: Colors.white),
                            const SizedBox(width: 10),
                            const Expanded(
                              child: Text(
                                'لديك تعديلات غير محفوظة',
                                style: TextStyle(
                                  color: Colors.white,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                            Text(
                              _saving ? 'جارٍ الحفظ…' : 'حفظ الآن',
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
        if (!isDesktop) return list;
        return Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 920),
            child: list,
          ),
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
                      labelText: 'كلمة المرور الحالية *',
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
                      labelText: 'كلمة المرور الجديدة *',
                      hintText: '6 أحرف على الأقل',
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
                      labelText: 'تأكيد كلمة المرور الجديدة *',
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
              child: const Text('إلغاء'),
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
                            () => errMsg = 'يرجى إدخال كلمة المرور الحالية.');
                        return;
                      }
                      if (p1.length < 6) {
                        setDState(() => errMsg =
                            'كلمة المرور الجديدة يجب ألا تقل عن 6 أحرف.');
                        return;
                      }
                      if (p1 == cur) {
                        setDState(() => errMsg =
                            'كلمة المرور الجديدة يجب أن تختلف عن كلمة المرور الحالية.');
                        return;
                      }
                      if (p1 != p2) {
                        setDState(
                            () => errMsg = 'كلمتا المرور الجديدتان غير متطابقتين.');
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
                          errMsg = 'حدث خطأ أثناء تغيير كلمة المرور: $e';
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
              label: Text(saving ? 'جارٍ الحفظ...' : 'حفظ التغييرات'),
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
  final List<Widget> pages;
  final VoidCallback? onSave;
  final bool saving;
  const _SettingsHome({
    required this.pages,
    this.onSave,
    this.saving = false,
  });

  static const _items = <(String, String, IconData, Color, int)>[
    (
      'بيانات المؤسسة',
      'الاسم التجاري والنشاط وبيانات التواصل والعنوان',
      Icons.storefront_outlined,
      Color(0xFF2563EB),
      0,
    ),
    (
      'الفواتير والبيع',
      'العملة والترقيم وخيارات الفاتورة ونقطة البيع',
      Icons.receipt_long_outlined,
      Color(0xFF7C3AED),
      1,
    ),
    (
      'المظهر والأصوات',
      'الوضع الليلي والنهاري وحجم الخط والأصوات والاهتزاز',
      Icons.palette_outlined,
      Color(0xFFDB2777),
      -1,
    ),
    (
      'المساعد الذكي (Gemini)',
      'محادثة ذكية لإدارة الفواتير والأرصدة والأصناف والأوامر الصوتية',
      Icons.smart_toy_rounded,
      Color(0xFF10B981),
      -2,
    ),
    (
      'الأمان',
      'قفل الشاشة والبصمة والنسخ الاحتياطي وإعادة الضبط',
      Icons.security_outlined,
      Color(0xFF059669),
      2,
    ),
    (
      'النظام والمزامنة',
      'الإشعارات اليومية والورديات والمزامنة وربط الأجهزة والتحديث',
      Icons.hub_outlined,
      Color(0xFFEA580C),
      3,
    ),
    (
      'جهاز العمل والتحديثات',
      'بيانات هذا الجهاز وحالة الاتصال والتحقق من التحديثات',
      Icons.devices_other_rounded,
      Color(0xFF0284C7),
      4,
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

    final visibleItems = _items.where((it) {
      if (it.$5 == -2) return isAdmin;
      if (it.$5 == 0 || it.$5 == 2 || it.$5 == 3) return isAdmin;
      if (it.$5 == 1) return canInvoices;
      return true; // المظهر والأصوات وجهاز العمل والتحديثات متاحة للجميع
    }).toList();
    final isDesktop = isDesktopLayout(context);

    void openItem((String, String, IconData, Color, int) it) {
      if (it.$5 == -2) {
        openGeminiAssistantSheet(context, ref);
        return;
      }
      if (it.$5 < 0) {
        Navigator.of(context).push(
          MaterialPageRoute(
            builder: (_) => const AppearanceScreen(),
          ),
        );
        return;
      }
      if (it.$5 >= pages.length) return;
      Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => Scaffold(
            appBar: AppBar(
              title: Text(context.tr(it.$1)),
              actions: [
                if (onSave != null && (it.$5 == 0 || it.$5 == 1))
                  IconButton(
                    tooltip: context.tr('حفظ التعديلات'),
                    icon: const Icon(Icons.save_outlined),
                    onPressed: saving ? null : onSave,
                  ),
              ],
            ),
            body: pages[it.$5],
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
                    ? 'تهيئة بيانات المنشأة، الفواتير، المظهر، الأمان، والمزامنة السحابية'
                    : 'تخصيص اللغة، المظهر، الوضع الليلي، الأصوات، ومعلومات الجهاز',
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
              const LanguageSelectorCard(),
              const SizedBox(height: 14),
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
                                    Container(
                                      width: 44,
                                      height: 44,
                                      decoration: BoxDecoration(
                                        color: it.$4.withValues(alpha: .12),
                                        borderRadius: BorderRadius.circular(12),
                                      ),
                                      child: Icon(it.$3, size: 22, color: it.$4),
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

    return ListView(
      padding: const EdgeInsets.fromLTRB(14, 14, 14, 40),
      children: [
        const Padding(
          padding: EdgeInsets.only(bottom: 10),
          child: LanguageSelectorCard(),
        ),
        for (final it in visibleItems)
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: Material(
              color: AppColors.surfaceOf(context),
              borderRadius: BorderRadius.circular(AppRadius.card),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: () => openItem(it),
                child: Container(
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(AppRadius.card),
                    boxShadow: AppShadows.card(Theme.of(context).colorScheme),
                  ),
                  padding: const EdgeInsets.fromLTRB(12, 12, 12, 12),
                  child: Row(
                    children: [
                      Container(
                        width: 38,
                        height: 38,
                        decoration: BoxDecoration(
                          color: it.$4.withValues(alpha: .12),
                          borderRadius: BorderRadius.circular(11),
                        ),
                        child: Icon(it.$3, size: 19, color: it.$4),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              context.tr(it.$1),
                              style: const TextStyle(
                                fontSize: 13.5,
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              context.tr(it.$2),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 11,
                                height: 1.35,
                                color: AppColors.text2Of(context),
                              ),
                            ),
                          ],
                        ),
                      ),
                      Icon(
                        Directionality.of(context) == TextDirection.ltr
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
    final isDesktop = isDesktopLayout(context);
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      decoration: isDesktop
          ? desktopPanelDecoration(context, radius: 14)
          : BoxDecoration(
              color: AppColors.surfaceOf(context),
              // (2026-09-24) هوية حديثة: ظل ناعم خفيف بدل الحدود السميكة.
              borderRadius: BorderRadius.circular(AppRadius.card),
              boxShadow: AppShadows.card(Theme.of(context).colorScheme),
            ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 12, 14, 2),
            child: Row(
              children: [
                // أيقونة دائرية ملوّنة داخل الكرت المجمّع.
                Container(
                  width: 42,
                  height: 42,
                  decoration: BoxDecoration(
                    color: c.withValues(alpha: .12),
                    shape: BoxShape.circle,
                  ),
                  child: Icon(icon, color: c, size: 22),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        context.tr(title),
                        style: const TextStyle(
                            fontWeight: FontWeight.w800, fontSize: 15),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 6, 14, 14),
            child: Column(
              // (2026-09-24) كل سطر يحمل أيقونة دائرية ملوّنة متناسقة.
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
        final col = sec.color ?? c;
        return SwitchListTile(
          key: child.key,
          contentPadding: EdgeInsets.zero,
          secondary: _RoundIcon(icon: sec.icon!, color: col),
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
        final col = lead.color ?? c;
        return ListTile(
          key: child.key,
          contentPadding: EdgeInsets.zero,
          leading: _RoundIcon(icon: lead.icon!, color: col),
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
  const _RoundIcon({required this.icon, required this.color});

  final IconData icon;
  final Color color;

  @override
  Widget build(BuildContext context) => Container(
        width: 36,
        height: 36,
        decoration: BoxDecoration(
          color: color.withValues(alpha: .12),
          shape: BoxShape.circle,
        ),
        child: Icon(icon, color: color, size: 19),
      );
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
      title: '⚠️ تهيئة المجموعة من الصفر',
      message: 'سيُحذف كل شيء نهائياً من جهازك ومن أجهزة كل الأعضاء:\n'
          'الحسابات، العمليات، السندات، الأصناف، المخزون، الدردشة، '
          'سلة المهملات، سجل النشاط والإشعارات.\n\n'
          'تبقى المجموعة قائمة: الأجهزة المقترنة والمستخدمون والصلاحيات '
          'والإعدادات لا تُمس.\n\n'
          'بعد التنفيذ يُقفل هذا الخيار لمدة شهر كامل. لا يمكن التراجع!',
      confirmText: 'متابعة',
      danger: true,
    );
    if (!sure || !mounted) return;
    // 2) مصادقة النظام: بصمة أو رمز قفل الشاشة — إلزامية للتنفيذ.
    final authed = await Security.authenticate(
      reason: 'أكّد هويتك لتهيئة المجموعة وحذف كل البيانات',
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
        ? 'مقفل حتى ${_lockedUntil!.toIso8601String().substring(0, 10)} — '
            'يُتاح مرة واحدة كل شهر'
        : 'يتطلب بصمة أو رمز قفل الشاشة للتنفيذ';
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
          'حذف كامل البيانات وتهيئة المجموعة من الصفر',
          style: TextStyle(
            fontSize: 13.5,
            fontWeight: FontWeight.w800,
            color: (locked || isVisit) ? AppColors.text3Of(context) : Colors.red,
          ),
        ),
        subtitle: Text(
          'يفرغ دفاتر جهازك وأجهزة الأعضاء دون المساس بالإعدادات '
          'والصلاحيات.\n$lockLabel',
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
        title: const Text('⚠️ إعادة ضبط المصنع'),
        content: const Text(
          'هل أنت متأكد من رغبتك في تصفير البرنامج وحذف قاعدة البيانات '
          'المحلية؟\n\nسيُحذف ملف قاعدة البيانات نهائياً من هذا الكمبيوتر '
          '(الحسابات، العمليات، الأصناف، الإعدادات، بيانات الاقتران) '
          'ويبدأ التطبيق من شاشة الترحيب كأنه مثبت للتو.\n\n'
          'هذا الإجراء لا يمكن التراجع عنه.',
          style: TextStyle(height: 1.6),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('إلغاء'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.red),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('تصفير وحذف نهائي'),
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
        title: const Text(
          'مسح كافة البيانات وإعادة ضبط المصنع (نسخة الكمبيوتر)',
          style: TextStyle(
            fontSize: 13.5,
            fontWeight: FontWeight.w800,
            color: Colors.red,
          ),
        ),
        subtitle: const Text(
          'يحذف ملف قاعدة البيانات المحلية نهائياً من هذا الجهاز ويعيد '
          'البرنامج إلى شاشة الترحيب — يُستخدم عند تعذّر تنظيف البيانات '
          'القديمة يدوياً.',
          style: TextStyle(fontSize: 11.5, height: 1.5),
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
        title: const Text('⚠️ حذف المجموعة نهائياً'),
        content: Text(
          'سيتم حل المجموعة بالكامل:\n\n'
          '• إلغاء ارتباط كل الأجهزة المرتبطة '
          '${peerCount > 0 ? '($peerCount جهاز) ' : ''}فوراً — كل عضو '
          'يعود إلى حسابه الفردي المستقل وبياناته المحلية تبقى له.\n'
          '• حذف بيانات المجموعة من السحابة (السجل، العمليات، الدعوات).\n'
          '• حذف الأعضاء والدردشات من جهازك.\n\n'
          'دفاترك (الحسابات والعمليات والأصناف) تبقى سليمة على جهازك، '
          'ويمكنك إنشاء مجموعة جديدة وإعادة ربط الأجهزة في أي وقت.\n\n'
          'هذا الإجراء لا يمكن التراجع عنه.',
          style: const TextStyle(height: 1.6),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('إلغاء'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.red),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('حل المجموعة نهائياً'),
          ),
        ],
      ),
    );
    if (sure != true || !mounted) return;
    // 2) مصادقة النظام (بصمة/قفل شاشة) — إجراء مدمّر على مستوى المجموعة.
    final authed = await Security.authenticate(
      reason: 'أكّد هويتك لحل المجموعة وإلغاء ارتباط كل الأجهزة',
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
        title: const Text(
          'حذف المجموعة وإلغاء كل الارتباطات',
          style: TextStyle(
            fontSize: 13.5,
            fontWeight: FontWeight.w800,
            color: Colors.red,
          ),
        ),
        subtitle: const Text(
          'يفك ارتباط جميع الأجهزة فوراً (تعود مستقلة وتُمسح بيانات '
          'المجموعة منها)، يحذف المجموعة من السحابة، ويعيد جهازك مستقلاً '
          'مع الاحتفاظ بدفاترك — لإعادة الربط من الصفر.',
          style: TextStyle(fontSize: 11.5, height: 1.5),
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
        title: const Text('⚠️ حذف الحساب نهائياً'),
        content: const Text(
          'سيُحذف كل شيء يخص حسابك:\n\n'
          '• كل البيانات المحلية: الحسابات، العمليات، السندات، الأصناف، '
          'الإعدادات، الدردشات.\n'
          '• كل بياناتك من قاعدة البيانات السحابية: المساحة، النسخ، '
          'السجل، الدعوات.\n\n'
          'يُستثنى من الحذف: بصمة الجهاز والاشتراك المدفوع فقط.\n\n'
          'بعدها يعود التطبيق لشاشة الترحيب كأنه مثبت للتو.\n'
          'هذا الإجراء لا يمكن التراجع عنه.',
          style: TextStyle(height: 1.6),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('إلغاء'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.red),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('حذف كل شيء نهائياً'),
          ),
        ],
      ),
    );
    if (sure != true || !mounted) return;
    final authed = await Security.authenticate(
      reason: 'أكّد هويتك لحذف الحساب وكل بياناته نهائياً',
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
        // فك ربط Google إن وُجد (أفضل جهد — الجدول يُمحى محلياً على أي حال).
        try {
          await GoogleAuthService(db).signOut();
        } catch (_) {}
      } catch (_) {}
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
        title: const Text('حذف الحساب نهائياً',
            style: TextStyle(fontWeight: FontWeight.w800, color: Colors.red)),
        subtitle: const Text(
          'يحذف كل بياناتك محلياً ومن قاعدة البيانات — عدا بصمة الجهاز '
          'والاشتراك المدفوع.',
          style: TextStyle(fontSize: 11.5, height: 1.5),
        ),
        trailing: const Icon(Icons.chevron_left),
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
              const InputDecoration(labelText: 'الجدولة', isDense: true),
          items: const [
            DropdownMenuItem(value: 'off', child: Text('إيقاف')),
            DropdownMenuItem(value: 'every2h', child: Text('كل ساعتين')),
            DropdownMenuItem(value: 'daily', child: Text('يومياً في وقت محدد')),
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
            decoration: const InputDecoration(
              labelText: 'الوقت يومياً (HH:MM — 24 ساعة)',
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
          title: const Text('Google Drive — مجاني ودائم',
              style: TextStyle(fontSize: 13)),
          subtitle: const Text(
            'يتطلب تسجيل دخول Google. لا يتأثر بانتهاء التجربة.',
            style: TextStyle(fontSize: 11),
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
          label: const Text('نسخ الآن'),
        ),
        const SizedBox(height: 6),
        const Text(
          'تُحفظ اللقطة المحلية باسم backup_{store_id}_{timestamp}.db — '
          'والنسخ إلى السحابة الخاصة متاح أثناء التجربة أو الاشتراك فقط.',
          style: TextStyle(fontSize: 10.5, height: 1.5),
        ),
      ],
    );
  }
}

/// (أندرويد فقط) مفتاح تشغيل الزر العائم للاستعلام والبيع السريع.
///
/// الحالة تُحفظ في SharedPreferences **محلياً على هذا الجهاز فقط** — لا تُزامن
/// مع بقية الأجهزة لأنها صلاحية نظام تخصّ الجهاز نفسه.
class _FloatingPosSection extends StatefulWidget {
  const _FloatingPosSection();

  @override
  State<_FloatingPosSection> createState() => _FloatingPosSectionState();
}

class _FloatingPosSectionState extends State<_FloatingPosSection> {
  bool? _enabled;
  bool _permission = false;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final enabled = await FloatingPosService.isEnabled();
    final perm = await FloatingPosService.instance.hasPermission();
    if (!mounted) return;
    setState(() {
      _enabled = enabled;
      _permission = perm;
    });
  }

  Future<void> _setOn(bool value) async {
    setState(() => _busy = true);
    if (value) {
      var perm = await FloatingPosService.instance.hasPermission();
      if (!perm) perm = await FloatingPosService.instance.requestPermission();
      if (!perm) {
        if (mounted) {
          setState(() {
            _busy = false;
            _permission = false;
            _enabled = false;
          });
          showSnack(
            context,
            'يجب منح صلاحية «الظهور فوق التطبيقات الأخرى» من شاشة أندرويد.',
            error: true,
          );
        }
        await FloatingPosService.setEnabled(false);
        return;
      }
      final ok = await FloatingPosService.instance.show();
      if (!ok) {
        if (mounted) {
          setState(() {
            _busy = false;
            _enabled = false;
          });
          showSnack(context, 'تعذّر تشغيل الزر العائم.', error: true);
        }
        await FloatingPosService.setEnabled(false);
        return;
      }
      await FloatingPosService.setEnabled(true);
      if (mounted) {
        showSnack(context, 'تم تشغيل الزر العائم ⚡');
      }
    } else {
      await FloatingPosService.instance.hide();
      await FloatingPosService.setEnabled(false);
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _enabled = value;
      if (value) _permission = true;
    });
  }

  @override
  Widget build(BuildContext context) {
    if (_enabled == null) {
      return const SizedBox(
        height: 48,
        child: Center(child: CircularProgressIndicator(strokeWidth: 2)),
      );
    }
    return Card(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              secondary: Icon(Icons.picture_in_picture_alt_rounded,
                  color: AppColors.primaryOf(context)),
              title: const Text(
                'تفعيل الزر العائم للبيع السريع فوق التطبيقات',
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold),
              ),
              subtitle: Text(
                _permission
                    ? 'الفقاعة تبقى ظاهرة فوق أي تطبيق للاستعلام الفوري والبيع.'
                    : 'صلاحية «الظهور فوق التطبيقات» غير ممنوحة حالياً.',
                style: TextStyle(
                  fontSize: 11,
                  color: _permission
                      ? AppColors.text2Of(context)
                      : AppColors.dangerOf(context),
                ),
              ),
              value: _enabled!,
              onChanged: _busy ? null : _setOn,
            ),
            if (!_permission) ...[
              const SizedBox(height: 4),
              FilledButton.icon(
                style: FilledButton.styleFrom(
                  backgroundColor: AppColors.primaryOf(context),
                ),
                onPressed: _busy
                    ? null
                    : () async {
                        final granted = await FloatingPosService
                            .instance
                            .requestPermission();
                        if (!mounted) return;
                        setState(() => _permission = granted);
                        if (granted) {
                          await FloatingPosService.instance.show();
                          await FloatingPosService.setEnabled(true);
                          if (mounted) {
                            setState(() => _enabled = true);
                          }
                        }
                      },
                icon: const Icon(Icons.security_rounded, size: 16),
                label: const Text('منح صلاحية الظهور'),
              ),
            ],
            const SizedBox(height: 6),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Icons.info_outline_rounded,
                    size: 15, color: AppColors.primaryOf(context)),
                const SizedBox(width: 6),
                const Expanded(
                  child: Text(
                    'يمكنك أيضاً تفعيل واستخدام الميزة مباشرة من لوحة '
                    'الإعدادات السريعة (الستارة) أعلى هاتفك عبر بلاطة '
                    '«استعلام المحاسب».',
                    style: TextStyle(fontSize: 10.5, height: 1.6),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
          ],
        ),
      ),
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
      title: const Text('بانتظار موافقة مدير المجموعة'),
      content: const Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          CircularProgressIndicator(),
          SizedBox(height: 16),
          Text(
            'تم إرسال طلب المغادرة إلى مدير المجموعة.\n'
            'فور موافقة المدير، سيتم فك ارتباط الجهاز تلقائياً، '
            'وحذف بيانات المجموعة، والعودة إلى شاشة البداية لاختيار نوع الحساب.',
            textAlign: TextAlign.center,
            style: TextStyle(height: 1.5, fontSize: 13),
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
              showSnack(context, 'تم إلغاء طلب المغادرة.');
            }
          },
          child: const Text('إلغاء الطلب'),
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
        title: const Text('فحص صحة البيانات'),
        subtitle: const Text(
          'قراءة فقط 100% دون أي تعديل على قاعدة البيانات: مطابقة المخزون الثلاثية، '
          'الصناديق، المخازن النشطة، المزامنة، وجاهزية الأجهزة لبروتوكول v2_immutable.',
          style: TextStyle(fontSize: 11.5, height: 1.5),
        ),
        trailing: const Icon(Icons.chevron_left),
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

  static String _fmtQty(double v) {
    if ((v - v.roundToDouble()).abs() < 0.0001) {
      return v.round().toString();
    }
    return v.toStringAsFixed(2);
  }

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

      final dangerousCount =
          preview.where((p) => p.dropsPositiveToZeroOrNegative).length;

      final confirmed = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text('معاينة فروقات المخزون (${preview.length} صنف)'),
          content: SizedBox(
            width: double.maxFinite,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  isOwner
                      ? 'هذه معاينة فقط — لم يتم تعديل أي بيانات بعد. عند الاعتماد ستُؤخذ لقطة أمان مسبقة قبل التطبيق والرفع للسحابة.'
                      : 'هذه معاينة فقط — اعتماد وتطبيق المصالحة الجماعية متاح لحساب المالك/المدير فقط.',
                  style: const TextStyle(fontSize: 12.5, height: 1.45),
                ),
                if (dangerousCount > 0) ...[
                  const SizedBox(height: 8),
                  Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: const Color(0xFFFEF2F2),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: const Color(0xFFFCA5A5)),
                    ),
                    child: Text(
                      'تنبيه: يوجد $dangerousCount صنف سيتحوّل من رصيد موجب إلى صفر أو سالب — راجع الجدول بدقة قبل الاعتماد.',
                      style: const TextStyle(
                        fontSize: 12,
                        color: Color(0xFF991B1B),
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
                const SizedBox(height: 10),
                Flexible(
                  child: SingleChildScrollView(
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: DataTable(
                        columnSpacing: 14,
                        headingRowHeight: 36,
                        dataRowMinHeight: 34,
                        dataRowMaxHeight: 48,
                        columns: const [
                          DataColumn(label: Text('الاسم')),
                          DataColumn(label: Text('الحالي'), numeric: true),
                          DataColumn(label: Text('المقترح'), numeric: true),
                          DataColumn(label: Text('الفرق'), numeric: true),
                          DataColumn(label: Text('السبب')),
                        ],
                        rows: preview.map((item) {
                          final delta = item.delta;
                          final deltaStr = delta >= 0
                              ? '+${_fmtQty(delta)}'
                              : _fmtQty(delta);
                          final isDrop = item.dropsPositiveToZeroOrNegative;
                          return DataRow(
                            color: isDrop
                                ? WidgetStateProperty.all(
                                    const Color(0xFFFFF1F2),
                                  )
                                : null,
                            cells: [
                              DataCell(
                                Text(
                                  item.unit.isNotEmpty
                                      ? '${item.itemName} (${item.unit})'
                                      : item.itemName,
                                  style: const TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                              DataCell(
                                Text(
                                  _fmtQty(item.currentQty),
                                  style: const TextStyle(fontSize: 12),
                                ),
                              ),
                              DataCell(
                                Text(
                                  _fmtQty(item.proposedQty),
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                    color: isDrop
                                        ? const Color(0xFFB91C1C)
                                        : null,
                                  ),
                                ),
                              ),
                              DataCell(
                                Text(
                                  deltaStr,
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w700,
                                    color: delta < 0
                                        ? const Color(0xFFB91C1C)
                                        : const Color(0xFF047857),
                                  ),
                                ),
                              ),
                              DataCell(
                                Text(
                                  item.reason,
                                  style: const TextStyle(fontSize: 11.5),
                                ),
                              ),
                            ],
                          );
                        }).toList(growable: false),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('إلغاء'),
            ),
            if (isOwner)
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('اعتماد وتطبيق'),
              ),
          ],
        ),
      );
      if (confirmed != true || !isOwner) return;

      final fixed = await repo.reconcileInventory(
        pushToCloud: true,
        managerApproved: true,
        createSafetySnapshot: true,
      );
      if (!context.mounted) return;
      showSnack(
        context,
        fixed > 0
            ? 'تم أخذ لقطة أمان وتطبيق المطابقة: صُحّح $fixed صنفاً ورُفعت الأرصدة للسحابة'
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
        title: const Text('إعادة مطابقة المخزون'),
        subtitle: const Text(
          'معاينة الفروقات أولاً (الاسم | الحالي | المقترح | الفرق | السبب) دون تعديل، '
          'ثم اعتماد المدير فقط مع لقطة أمان مسبقة قبل التطبيق والرفع للسحابة.',
          style: TextStyle(fontSize: 11.5, height: 1.5),
        ),
        trailing: const Icon(Icons.chevron_left),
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
          title: const Text('إشعار إجمالي المبيعات اليومية'),
          subtitle: Text(
            cfg.dailyEnabled
                ? 'مفعّل — يُرسل ملخص المبيعات عند ${cfg.arabicDailyTimeLabel} بالتوقيت المحلي (لا يظهر إذا كانت المبيعات صفراً)'
                : 'معطّل حالياً — لن يتم إرسال ملخص المبيعات اليومي',
            style: const TextStyle(fontSize: 11.5, height: 1.45),
          ),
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
            title: const Text('وقت إشعار المبيعات اليومية'),
            subtitle: Text(
              'الموعد الحالي: ${cfg.arabicDailyTimeLabel} (${cfg.formattedDailyTime}) • '
              'الافتراضي 12:00 منتصف الليل لإغلاق اليوم كاملاً دون تبكير.',
              style: const TextStyle(fontSize: 11.5, height: 1.45),
            ),
            trailing: const Icon(Icons.chevron_left),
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
                        'تم ضبط إشعار المبيعات اليومية عند ${DailyHarvestService.formatArabicClock(picked.hour, picked.minute)} ✅',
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
                label: const Text('إعادة للوقت الافتراضي (12:00 منتصف الليل)'),
              ),
            ),
        ],
        const Divider(height: 1),
        if (ref.watch(subscriptionProvider).valueOrNull?.isSubscribed == true) ...[
          SwitchListTile(
            key: const ValueKey('settings_shift_notify_switch'),
            contentPadding: EdgeInsets.zero,
            secondary: const Icon(Icons.schedule_rounded, color: Color(0xFF0284C7)),
            title: const Text('تنبيهات موعد انتهاء الدوام (إعداد ثانوي اختياري)'),
            subtitle: const Text(
              'الوضع الأساسي يعتمد إغلاق الوردية عند تسليمها أو تبديل المستخدم؛ فعّل هذا الخيار فقط للتذكير التلقائي عند وقت محدد.',
              style: TextStyle(fontSize: 11.5, height: 1.45),
            ),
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
              title: const Text('الوقت الاختياري لتنبيه نهاية الدوام'),
              subtitle: Text(
                'الموعد الاختياري: ${cfg.arabicShiftTimeLabel} (${cfg.formattedShiftDefaultTime}) '
                '— ويمكن تخصيصه لكل مستخدم من شاشة المستخدمين.',
                style: const TextStyle(fontSize: 11.5, height: 1.45),
              ),
              trailing: const Icon(Icons.chevron_left),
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
              _testingNow ? 'جارٍ التقييم…' : 'معاينة ملخص المبيعات اليومي الآن',
            ),
          ),
        ),
        if (PlatformInfo.isAndroid) ...[
          const SizedBox(height: 14),
          const Divider(height: 1),
          const SizedBox(height: 10),
          Row(
            children: [
              const Icon(Icons.verified_user_outlined,
                  size: 18, color: Color(0xFF059669)),
              const SizedBox(width: 8),
              const Expanded(
                child: Text(
                  'جاهزية وصول الإشعارات حتى عند إغلاق التطبيق',
                  style: TextStyle(fontWeight: FontWeight.w800, fontSize: 13),
                ),
              ),
              IconButton(
                tooltip: 'تحديث الحالة',
                onPressed: _checkingOs ? null : _refreshOsReadiness,
                icon: _checkingOs
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.refresh_rounded, size: 18),
              ),
            ],
          ),
          _OsReadinessRow(
            title: 'إذن إشعارات النظام',
            granted: _notifPerm,
            actionLabel: 'منح الإذن',
            onAction: () async {
              final granted = await NexKeepAlive.requestPermission(
                NexKeepAlive.permNotifications,
              );
              if (!granted) {
                await NexKeepAlive.openAppNotificationSettings();
              }
              await Future<void>.delayed(const Duration(milliseconds: 400));
              await _refreshOsReadiness();
            },
          ),
          _OsReadinessRow(
            title: 'إعفاء تحسينات البطارية (توفير الطاقة)',
            granted: _batteryExempt,
            actionLabel: 'استثناء البطارية',
            onAction: () async {
              await NexKeepAlive.requestBatteryExempt();
              await Future<void>.delayed(const Duration(milliseconds: 500));
              await _refreshOsReadiness();
            },
          ),
          _OsReadinessRow(
            title: 'المنبّهات الدقيقة في الخلفية',
            granted: _exactAlarmOk,
            actionLabel: 'تفعيل من النظام',
            onAction: () async {
              await NexKeepAlive.openExactAlarmSettings();
              await Future<void>.delayed(const Duration(milliseconds: 500));
              await _refreshOsReadiness();
            },
          ),
          const SizedBox(height: 6),
          Text(
            'ملاحظة للأجهزة ذات إدارة الطاقة الصارمة (شاومي، هواوي، سامسونج، أوبو): تفعيل استثناء البطارية والسماح بالتشغيل التلقائي يضمن وصول إشعار منتصف الليل ونهاية الدوام حتى بعد إغلاق التطبيق.',
            style: TextStyle(
              fontSize: 11,
              height: 1.45,
              color: AppColors.text3Of(context),
            ),
          ),
        ],
      ],
    );
  }
}

class _OsReadinessRow extends StatelessWidget {
  final String title;
  final bool granted;
  final String actionLabel;
  final VoidCallback onAction;

  const _OsReadinessRow({
    required this.title,
    required this.granted,
    required this.actionLabel,
    required this.onAction,
  });

  @override
  Widget build(BuildContext context) {
    const okColor = Color(0xFF059669);
    const warnColor = Color(0xFFD97706);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          Icon(
            granted ? Icons.check_circle_rounded : Icons.warning_amber_rounded,
            size: 18,
            color: granted ? okColor : warnColor,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              title,
              style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
            ),
          ),
          if (granted)
            const Text(
              'مفعّل',
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w800,
                color: okColor,
              ),
            )
          else
            TextButton(
              onPressed: onAction,
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 10),
              ),
              child: Text(
                actionLabel,
                style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w800),
              ),
            ),
        ],
      ),
    );
  }
}
