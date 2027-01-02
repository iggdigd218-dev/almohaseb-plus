import '../data/backup_engine.dart';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/accounting.dart';
import '../core/business_activity.dart';
import '../core/l10n.dart';
import '../core/shell_nav.dart';
import '../core/desktop.dart';
import '../core/media_paths.dart';
import '../core/models.dart';
import '../core/app_version.dart';
import '../core/diagnostic_logger.dart';
import '../core/workspace_mode.dart';
import '../core/theme.dart';
import '../data/daily_harvest_service.dart';
import '../data/providers.dart';
import '../data/sync/device_registry.dart';
import '../data/sync/cloud_join.dart';
import '../data/update_service.dart';
import 'update_section.dart';
import 'profile_dialog.dart';
import 'widgets/profile_completion_nudge.dart';
import 'account_detail.dart';
import 'account_form.dart';
import 'accounts_screen.dart';
import 'backup_screen.dart';
import 'cashboxes_screen.dart';
import 'chat_screen.dart';
import 'currencies_screen.dart';
import 'dashboard_screen.dart';
import 'employees_screen.dart';
import 'inventory_screen.dart';
import 'pharmacy_theme.dart';
import 'pharmacy_workspace_screen.dart';
import 'purchases_screen.dart';
import 'reminders_screen.dart';
import 'warehouses_screen.dart';
import '../core/rbac.dart';
import '../data/pharmacy_repository.dart';

import 'dart:async';

import 'reports_screen.dart';
import 'settings_screen.dart';
import 'support_chat_screen.dart';
import 'trash_screen.dart';
import 'transactions_screen.dart';
import 'tx_form.dart';
import 'vouchers_screen.dart';
import 'pos_screen.dart';
import 'widgets/sync_arrows_indicator.dart';
import 'widgets/golden_bell_icon.dart';
import 'widgets/quick_tour_sheet.dart';
import 'sync_ops_screen.dart';
import '../data/sync/auto_backup.dart';
import '../data/sync/sync_service.dart';

import 'group_management_screen.dart';
import 'notifications_sheet.dart';
import 'gemini_assistant_sheet.dart';
import 'onboarding_screen.dart';
import 'app_notice.dart';
import '../core/sfx.dart';
import '../data/shift_service.dart';
import 'users_screen.dart';
import '../core/keep_alive_service.dart';
import '../data/sync/device_id.dart';
import '../data/sync/sync_engine.dart';
import '../data/sync/sync_activity.dart';
import '../data/sync/subscription_guard.dart';
import '../data/repository.dart';
import '../data/sync/workspace_service.dart';
import '../data/sync/chat_hooks.dart';
import '../data/sync/cloud_control_service.dart';
import 'trial_ui.dart';
import 'dialogs/sync_resolution_dialog.dart';
import 'widgets.dart' show showSnack;
import 'create_workspace_screen.dart' show showWorkspaceManagerDialog;
import '../core/cloud_config.dart';
import '../core/format.dart';
import '../core/item_conflict.dart';
import '../core/license_model.dart';
import 'item_conflict_dialog.dart';

/// كل شاشات التطبيق.
enum AppScreen {
  dashboard('لوحة التحكم', Icons.dashboard_outlined, Icons.dashboard),
  pos('نقطة البيع (POS)', Icons.point_of_sale_outlined, Icons.point_of_sale),
  purchases('المشتريات', Icons.local_shipping_outlined, Icons.local_shipping),
  suppliers('الموردون', Icons.store_mall_directory_outlined, Icons.store_mall_directory),
  accounts('الحسابات', Icons.people_alt_outlined, Icons.people_alt),
  transactions('العمليات', Icons.receipt_long_outlined, Icons.receipt_long),
  vouchers('السندات', Icons.receipt_outlined, Icons.receipt),
  cashboxes('الصناديق والمصروفات', Icons.account_balance_wallet_outlined, Icons.account_balance_wallet),
  warehouses('المخازن والتحويلات', Icons.warehouse_outlined, Icons.warehouse),
  employees('الموظفون والرواتب', Icons.badge_outlined, Icons.badge),
  reminders('التنبيهات والتذكيرات', Icons.notifications_active_outlined, Icons.notifications_active),
  reports('التقارير', Icons.bar_chart_outlined, Icons.bar_chart),
  inventory('إدارة المنتجات', Icons.inventory_2_outlined, Icons.inventory_2),
  pharmacy('منظومة الصيدلية', Icons.local_pharmacy_outlined, Icons.local_pharmacy),
  currencies(
    'العملات',
    Icons.currency_exchange_outlined,
    Icons.currency_exchange,
  ),
  chat('الدردشة', Icons.forum_outlined, Icons.forum),
  group('إدارة الأجهزة', Icons.groups_outlined, Icons.groups),
  trash('سلة المهملات', Icons.delete_outline, Icons.delete),
  activity('سجل النشاط', Icons.history, Icons.history),
  backup('النسخ الاحتياطي', Icons.backup_outlined, Icons.backup),
  syncOps('العمليات المتزامنة', Icons.cloud_sync_outlined, Icons.cloud_sync),
  settings('الإعدادات', Icons.settings_outlined, Icons.settings);

  const AppScreen(this.title, this.icon, this.activeIcon);
  final String title;
  final IconData icon;
  final IconData activeIcon;
}

class HomeShell extends ConsumerStatefulWidget {
  const HomeShell({super.key});

  @override
  ConsumerState<HomeShell> createState() => _HomeShellState();
}

/// التبويب الافتراضي عند فتح التطبيق (المتطلب 7-أ: قسم «العملاء»).
const AppScreen kDefaultInitialHomeScreen = AppScreen.accounts;

class _HomeShellState extends ConsumerState<HomeShell>
    with WidgetsBindingObserver {
  AppScreen _screen = kDefaultInitialHomeScreen;
  bool _sidebarCollapsed = false;
  final TextEditingController _desktopSearchCtrl = TextEditingController();

  // (المتطلب 7-أ) قسم «العملاء» (AppScreen.accounts) هو التبويب الافتراضي عند التشغيل.

  Timer? _syncTimer;
  bool _updatePrompted = false;

  final List<CloudAlert> _pendingAdminAlerts = <CloudAlert>[];
  Timer? _adminAlertRetryTimer;

  // (دفعة 58 — متطلب 20) مستمع سحابي عالمي لطلبات الانضمام على جهاز
  // المدير: يعمل من إقلاع التطبيق وعلى أي شاشة — حوار الموافقة/الرفض
  // يظهر فوق كل شيء لحظة وصول الطلب، لا فقط داخل شاشة إدارة المجموعة.
  JoinRequestWatcher? _globalJoinWatcher;
  Timer? _joinPollTimer;
  bool _joinSheetShowing = false;
  bool _modalBusy = false;

  /// هل توجد نافذة منبثقة (حوار أو ورقة سفلية) مفتوحة حالياً؟ يمنع تراكب النوافذ.
  bool get _isAnotherModalOpen {
    if (!mounted) return true;
    if (_modalBusy || _joinSheetShowing) return true;
    final route = ModalRoute.of(context);
    if (route != null && !route.isCurrent) return true;
    return false;
  }

  /// (منع تكرار الحوار) مفاتيح طلبات الانضمام التي عُرض حوارها واكتمل
  /// اتخاذ قرار فيها خلال هذه الجلسة — فلا يُعاد فتح نفس الحوار لنفس
  /// الجهاز عند كل نبضة SSE، ويبقى الطلب الجديد (بمفتاح مختلف) ظاهراً.
  /// (منع تكرار الحوار) مفاتيح الطلبات التي سُوّي أمرها → وقت التسوية (ms).
  ///
  /// كانت مجموعة في الذاكرة فقط: إعادة تشغيل التطبيق تُعيد فتح حوار طلب
  /// عُولج سابقاً. صارت تُحفظ في `settings` مع مهلة 6 ساعات — تكفي لضمان
  /// عدم تكرار الحوار، ولا تمنع طلباً جديداً حقيقياً من نفس الجهاز لاحقاً.
  final Map<String, int> _handledJoinRequests = <String, int>{};

  /// مفتاح التخزين في جدول settings.
  static const _handledJoinKey = 'joinRequests.handled';

  /// مهلة صلاحية السجل المحفوظ.
  static const _handledJoinTtl = Duration(hours: 6);

  /// مفتاح تفرّد الطلب: معرّف الجهاز + وقت تقديمه (يتغيّر مع كل طلب جديد).
  String _joinRequestKey(Map<String, Object?> r) =>
      '${r['reqKey'] ?? r['deviceId'] ?? ''}|${r['requestedAt'] ?? r['created_at'] ?? ''}';

  /// تحميل الطلبات المعالجة سابقاً مع إسقاط ما انقضت مهلته.
  Future<void> _loadHandledJoinRequests() async {
    try {
      final repo = ref.read(repoProvider);
      final st = await repo.settings();
      final raw = (st[_handledJoinKey] ?? '').trim();
      if (raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      final cutoff = DateTime.now().millisecondsSinceEpoch -
          _handledJoinTtl.inMilliseconds;
      for (final e in decoded.entries) {
        final at = (e.value as num?)?.toInt() ?? 0;
        if (at >= cutoff) _handledJoinRequests['${e.key}'] = at;
      }
    } catch (_) {
      // سجل تالف أو غير متاح — الحوار قد يتكرر مرة، وهو أقل ضرراً من تعطّل الشاشة.
    }
  }

  /// حفظ السجل بعد تسوية طلب، مع تقليم المنتهي.
  Future<void> _saveHandledJoinRequests() async {
    try {
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final cutoff = nowMs - _handledJoinTtl.inMilliseconds;
      _handledJoinRequests.removeWhere((_, at) => at < cutoff);
      final repo = ref.read(repoProvider);
      await repo.setSetting(_handledJoinKey, jsonEncode(_handledJoinRequests));
    } catch (_) {}
  }

  /// (إصلاح تسليم الإدارة) نبضات نشاط المزامنة → تحديث حي لمزودي
  /// الملكية/الدور/الوضع، فتظهر «إدارة المجموعة» وشاشات الأجهزة فوراً
  /// عند استلام الملكية دون إعادة تشغيل أو تسجيل خروج.
  StreamSubscription<int>? _activityBus;
  bool _askedNotifPermissionThisSession = false;

  /// تجميع النبضات المتتالية بمهلة قصيرة: bump فوري مع كل نبضة كان يطلق
  /// استعلامات المزودين أثناء معاملة كتابة مفتوحة فيقفل قاعدة البيانات
  /// (database locked) — التأجيل يترك المعاملة تكتمل أولاً.
  Timer? _activityDebounce;
  Timer? _dailyShiftScheduleTimer;

  /// هل بانر «نافذة الخطر» ظاهر حالياً؟ (لمنع تكرار الصوت مع كل فحص).
  bool _dangerShown = false;
  bool _dangerSyncing = false; // سبينر «إعادة المحاولة» داخل بانر الخطر.
  DateTime? _dangerSnoozedUntil; // «إخفاء» = غفوة 30 دقيقة لا كتم دائم.
  DateTime? _lastMaintenanceScanAt;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // (2026-09-24) قناة تنقّل من الشاشات الداخلية (زر الرئيسية في نقطة البيع).
    ShellNav.request.addListener(_onShellNavRequest);
    // (منع تكرار الحوار) استعادة سجل الطلبات المعالجة قبل أي استطلاع.
    unawaited(_loadHandledJoinRequests());
    _refreshSync();
    _syncTimer = Timer.periodic(
      const Duration(seconds: 30),
      (_) => _refreshSync(),
    );
    _checkForUpdateOnStart();
    _wireSyncNotices();
    // فُتح التطبيق بالضغط على إشعار خارجي أو بدء مسار الإقلاع التلقائي
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _applyStartupRouting();
      _consumeNotifyTap();
      // (3.98.34) إشعار دوري (كل يومين كحد أقصى) لإكمال هاتف/بريد الاسترداد.
      _maybeNudgeProfileCompletion();
      // (المتطلب 2-ب) فحص وعرض إشعار الحصاد اليومي الذكي إن تحققت شروطه.
      _maybeShowDailyHarvest();
      unawaited(_scheduleExactNotifyTimer());
      unawaited(_maybeConfirmRestaurantTemplate());
      unawaited(_runMaintenanceScans());
    });
    // (دفعة 58) المستمع العالمي لطلبات الانضمام — للمدير فقط.
    _startGlobalJoinWatcher();
    // 🔒 الفترة التجريبية: ترحيب أول مرة + رصد الانتهاء.
    _watchTrialLifecycle();
    // (إصلاح تسليم الإدارة) أي دفعة عمليات مطبقة (ومنها نقل الملكية أو
    // تغيير دور) تعيد بناء كل المزودات المشتقة من refreshProvider —
    // الشريط الجانبي والإعدادات يعكسان الصلاحيات الجديدة لحظياً.
    _activityBus = SyncActivityBus.instance.stream.listen((_) {
      _activityDebounce?.cancel();
      _activityDebounce = Timer(const Duration(milliseconds: 800), () {
        if (!mounted) return;
        // إبطال موجّه لمزودي الهوية/الصلاحيات فقط — لا bump شاملاً حتى
        // لا تُفرَّغ قوائم البيانات (العمليات/الحسابات) أثناء إعادة البناء.
        ref.invalidate(isOwnerProvider);
        ref.invalidate(currentUserProvider);
        ref.invalidate(effectivePermissionsProvider);
        ref.invalidate(canManageGroupProvider);
        ref.invalidate(deviceRoleProvider);
        ref.invalidate(workspaceModeProvider);
        ref.invalidate(devicesProvider);
        ref.invalidate(deviceUsersProvider);
        ref.invalidate(activeShiftProvider);
        ref.invalidate(shiftsHistoryProvider);
        ref.invalidate(dailyNotifyConfigProvider);
        // (إصلاح مزامنة الكتالوج وإدارة المنتجات) تحديث فوري للأقسام والفئات والأصناف
        ref.invalidate(itemsProvider);
        ref.invalidate(itemCategoriesProvider);
        ref.invalidate(itemCategoryTreeProvider);
        ref.invalidate(sectionsProvider);
        ref.invalidate(inventorySummaryProvider);
        ref.invalidate(pendingItemConflictsProvider);
        ref.invalidate(notificationsProvider);
        ref.invalidate(unreadCountProvider);
        unawaited(DailyHarvestService.syncNativeSchedule(ref.read(repoProvider)));
        // التحقق من مستمع طلبات الانضمام في حال تغيرت مساحة العمل أو الصلاحيات
        _startGlobalJoinWatcher();
      });
    });
    // يقظة المجموعة + أذونات النظام الحقيقية (إشعارات/بطارية).
    _ensureGroupKeepAlive();
    // 🌐 مركز التحكم السحابي ومراقب الانضمام — يعملان فقط عند الجاهزية السحابية الفعلية
    unawaited(() async {
      final repo = ref.read(repoProvider);
      try {
        final st = await repo.settings();
        final ownDevId = (st['sync.deviceId'] ?? '').trim();
        if (ownDevId.isNotEmpty) {
          final db = await repo.database;
          await db.update(
            'devices',
            {
              'app_version': appFullVersion,
              'last_seen_at': DateTime.now().toIso8601String(),
            },
            where: 'id = ?',
            whereArgs: [ownDevId],
          );
        }
      } catch (_) {}
      if (await SubscriptionGuard.isWorkspaceCloudReady(repo)) {
        if (!mounted) return;
        CloudControlService.instance.startPeriodicHeartbeat(repo);
        await _startGlobalJoinWatcher();
      }
    }());
    // (PR-6) استماع لحظي: إعادة تسمية جهازنا من المدير (أو تطبيق الإدارة)
    // تُطبَّق فوراً على الواجهة الحية — مزوّدات الهوية/الإعدادات — دون
    // إعادة تشغيل التطبيق.
    CloudControlService.instance.deviceNameNotifier
        .addListener(_onRemoteDeviceRename);
  }

  /// (PR-6) وصل إعادة تسمية المدير بالواجهة الحية: المستمع اللحظي في
  /// cloud_control_service طبّق الاسم محلياً (devices + settings + users)
  /// ورفع هذا الإشعار — نحدّث المزوّدات الحية هنا.
  void _onRemoteDeviceRename() {
    if (!mounted) return;
    try {
      ref.invalidate(settingsProvider);
      ref.invalidate(currentUserProvider);
      ref.invalidate(deviceRoleProvider);
      bump(ref);
    } catch (_) {}
  }

  /// (متطلب 5) سلوك الإقلاع وتوجيه البداية حسب المنصة والدور
  Future<void> _applyStartupRouting() async {
    if (Platform.environment.containsKey('FLUTTER_TEST')) return;

    final isDesktopPlatform = Platform.isWindows;

    try {
      final repo = ref.read(repoProvider);
      final st = await repo.settings();
      final isPharmacy = isPharmacyBusinessActivity(st['businessActivity']);
      if (isPharmacy) {
        if (mounted) {
          _screenHistory
            ..clear()
            ..add(AppScreen.pharmacy);
          setState(() => _screen = AppScreen.pharmacy);
        }
        return;
      }
      final isRestaurant = isRestaurantBusinessActivity(st['businessActivity']);
      final accountingMode =
          !isRestaurant || (st[kRestaurantAccountingModeKey] ?? '0') == '1';
      final roleAsync = await ref.read(deviceRoleProvider.future);
      final user = await repo.currentUser();
      final effectiveRole = roleAsync?.role ?? user?.role;

      if (effectiveRole == UserRole.dataentry) {
        ref.read(navAppModeProvider.notifier).setMode(
              isRestaurant && !accountingMode
                  ? NavAppMode.pos
                  : NavAppMode.ledger,
            );
        if (mounted) setState(() => _screen = AppScreen.inventory);
      } else if (effectiveRole == UserRole.cashier ||
          (isRestaurant && !accountingMode)) {
        ref.read(navAppModeProvider.notifier).setMode(NavAppMode.pos);
        if (mounted) setState(() => _screen = AppScreen.pos);
        ref.read(itemsProvider);
        ref.read(itemCategoriesProvider);
        ref.read(sectionsProvider);
      } else if (isDesktopPlatform) {
        ref.read(navAppModeProvider.notifier).setMode(NavAppMode.ledger);
        if (mounted) setState(() => _screen = AppScreen.dashboard);
        ref.read(itemsProvider);
        ref.read(itemCategoriesProvider);
        ref.read(sectionsProvider);
      } else {
        ref.read(navAppModeProvider.notifier).setMode(NavAppMode.ledger);
        if (mounted) setState(() => _screen = AppScreen.accounts);
      }
    } catch (e) {
      debugPrint('HomeShell._applyStartupRouting error: $e');
    }
  }

  /// ضبط مؤقت دقيق داخل التطبيق لموعد الإشعار اليومي (الافتراضي 12:00 منتصف الليل)
  /// وموعد انتهاء الوردية الحالي، مع مزامنة الجدولة المحلية لأندرويد.
  Future<void> _scheduleExactNotifyTimer() async {
    _dailyShiftScheduleTimer?.cancel();
    if (Platform.environment.containsKey('FLUTTER_TEST') || !mounted) return;
    try {
      final repo = ref.read(repoProvider);
      final cfg = await DailyHarvestService.loadConfig(repo);
      final me = await repo.activeShiftOperatorUser();
      final now = DateTime.now();
      DateTime? earliest;

      if (cfg.dailyEnabled) {
        earliest = DailyHarvestService.computeNextTrigger(
          now,
          hour: cfg.hour,
          minute: cfg.minute,
        );
      }

      if (cfg.shiftEnabled && (me?.shiftNotify ?? true)) {
        final shiftTimeRaw = (me?.shiftEndTime.trim().isNotEmpty == true)
            ? me!.shiftEndTime.trim()
            : cfg.formattedShiftDefaultTime;
        final (sh, sm) = DailyHarvestService.parseHourMinute(
          shiftTimeRaw,
          fallbackHour: cfg.shiftDefaultHour,
          fallbackMinute: cfg.shiftDefaultMinute,
        );
        final nextShift = DailyHarvestService.computeNextTrigger(
          now,
          hour: sh,
          minute: sm,
        );
        if (earliest == null || nextShift.isBefore(earliest)) {
          earliest = nextShift;
        }
      }

      if (earliest == null || !mounted) return;
      final diff = earliest.difference(now) + const Duration(seconds: 3);
      final capped = diff > const Duration(hours: 6)
          ? const Duration(hours: 6)
          : (diff < const Duration(seconds: 5)
              ? const Duration(seconds: 5)
              : diff);
      _dailyShiftScheduleTimer = Timer(capped, () {
        if (!mounted) return;
        unawaited(_maybeShowDailyHarvest());
      });
    } catch (_) {}
  }

  /// (المتطلب 2-ب) فحص وعرض إشعار الحصاد اليومي الذكي عند توفر أصناف ومبيعات > 0،
  /// مع مزامنة الإشعارات المجدولة والورديات.
  Future<void> _maybeShowDailyHarvest() async {
    if (Platform.environment.containsKey('FLUTTER_TEST')) return;
    try {
      await Future<void>.delayed(const Duration(milliseconds: 900));
      if (!mounted) return;
      final repo = ref.read(repoProvider);
      unawaited(() async {
        try {
          await BackupEngine.maybeRunLocalAutoBackup(repo);
          await BackupEngine.maybeRunWeeklyLocalCompaction(repo);
          final reminder =
              await BackupEngine.checkLocalBackupFreshnessReminder(repo);
          if (reminder != null) {
            final todayKey = DateTime.now().toIso8601String().substring(0, 10);
            final lastDay =
                ((await repo.getSetting('backup.last_reminder_day')) ?? '')
                    .trim();
            if (lastDay != todayKey) {
              await repo.setSetting('backup.last_reminder_day', todayKey);
              await repo.notify(
                title: 'تذكير النسخ الاحتياطي المحلي',
                body: reminder,
                kind: 'warning',
              );
            }
          }
        } catch (e) {
          debugPrint('HomeShell local auto-backup warning: $e');
        }
      }());
      await DailyHarvestService.reconcileNativeFiredDaily(repo);
      final shiftNotified = await ShiftService.checkScheduledShiftEnd(repo);
      await DailyHarvestService.syncNativeSchedule(repo);
      unawaited(_scheduleExactNotifyTimer());
      if (shiftNotified && mounted) {
        ref.invalidate(notificationsProvider);
        ref.invalidate(unreadCountProvider);
        ref.invalidate(activeShiftProvider);
        ref.invalidate(shiftsHistoryProvider);
      }
      final summary =
          await DailyHarvestService.checkAndNotify(repo, enforceEndOfDay: true);
      if (summary != null && summary.shouldShow && mounted) {
        ref.invalidate(notificationsProvider);
        ref.invalidate(unreadCountProvider);
        while (mounted && _isAnotherModalOpen) {
          await Future<void>.delayed(const Duration(seconds: 1));
        }
        if (!mounted) return;
        _modalBusy = true;
        try {
          await DailyHarvestService.showHarvestDialog(context, summary);
        } finally {
          _modalBusy = false;
        }
      }

      // فحص الحصاد الدوري المكتمل (أسبوعي / شهري / سنوي) للمدير فقط دون تكرار.
      final periodic = await DailyHarvestService.checkAndNotifyPeriodicIfDue(repo);
      if (periodic.isNotEmpty && mounted) {
        ref.invalidate(notificationsProvider);
        ref.invalidate(unreadCountProvider);
        while (mounted && _isAnotherModalOpen) {
          await Future<void>.delayed(const Duration(seconds: 1));
        }
        if (!mounted) return;
        _modalBusy = true;
        try {
          await DailyHarvestService.showPeriodicHarvestDialog(
            context,
            periodic.first,
          );
        } finally {
          _modalBusy = false;
        }
      }
    } catch (e) {
      debugPrint('HomeShell._maybeShowDailyHarvest error: $e');
    }
  }

  /// يطلب إذن الإشعارات الرسمي للنظام عند الحاجة (مرة واحدة في الجلسة)،
  /// ويوقف أي إشعار دائم في شريط النظام.
  Future<void> _ensureGroupKeepAlive() async {
    if (Platform.environment.containsKey('FLUTTER_TEST')) return;
    try {
      // إيقاف الإشعار الدائم في شريط إشعارات النظام نهائياً.
      await NexKeepAlive.setEnabled(false);
      // إذن الإشعارات (أندرويد 13+): يُطلب بنافذة النظام الرسمية عند أول حاجة
      // في الجلسة ليتمكن التطبيق من إظهار إشعارات العمليات والتنبيهات.
      if (!_askedNotifPermissionThisSession &&
          !await NexKeepAlive.hasPermission(NexKeepAlive.permNotifications)) {
        _askedNotifPermissionThisSession = true;
        await NexKeepAlive.requestPermission(NexKeepAlive.permNotifications);
      }
    } catch (_) {}
  }

  /// إشعار لمرة واحدة للمنشآت القائمة التي نشاطها «مطعم/كافيه» لتوضيح القالب المخصص
  /// دون تعديل صامت أو قفل الاستخدام.
  Future<void> _maybeConfirmRestaurantTemplate() async {
    if (Platform.environment.containsKey('FLUTTER_TEST')) return;
    try {
      await Future<void>.delayed(const Duration(milliseconds: 1200));
      if (!mounted) return;
      final repo = ref.read(repoProvider);
      final st = await repo.settings();
      if (!isRestaurantBusinessActivity(st['businessActivity'])) return;
      if ((st['restaurant.template.confirmed'] ?? '') == '1') return;

      final existingItems = await repo.items();
      final existingSections = await repo.sections();
      if (existingItems.isEmpty && existingSections.isEmpty) {
        await repo.setSetting('restaurant.template.confirmed', '1');
        return;
      }

      while (mounted && _isAnotherModalOpen) {
        await Future<void>.delayed(const Duration(seconds: 1));
      }
      if (!mounted) return;
      _modalBusy = true;
      try {
        await showDialog<void>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: Row(
              children: [
                Icon(Icons.restaurant_menu_rounded, color: AppColors.primaryOf(ctx)),
                const SizedBox(width: 8),
                const Expanded(
                  child: Text(
                    'قالب مأكولات (المطاعم والكافيهات)',
                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800),
                  ),
                ),
              ],
            ),
            content: const Text(
              'تم تفعيل واجهة نقطة البيع السريعة لنشاط مأكولات:\n'
              '• شبكة مربعات متلاصقة متعددة الألوان بدون صور.\n'
              '• إخفاء وضع المحاسبة افتراضياً لتبسيط البيع اليومي، مع إمكانية تفعيله في أي وقت من الإعدادات أو قائمة الثلاث نقاط (⋮).\n'
              '• الحفاظ الكامل على أصنافك وأقسامك وبياناتك الحالية دون أي فقدان.',
              style: TextStyle(fontSize: 13.5, height: 1.5),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: Text(ctx.tr('لاحقاً')),
              ),
              FilledButton(
                onPressed: () async {
                  await repo.setSetting('restaurant.template.confirmed', '1');
                  if (ctx.mounted) Navigator.pop(ctx);
                },
                child: Text(ctx.tr('اعتماد وتأكيد')),
              ),
            ],
          ),
        );
      } finally {
        _modalBusy = false;
      }
    } catch (_) {}
  }

  Future<void> _runMaintenanceScans() async {
    if (Platform.environment.containsKey('FLUTTER_TEST')) return;
    final now = DateTime.now();
    if (_lastMaintenanceScanAt != null &&
        now.difference(_lastMaintenanceScanAt!) < const Duration(seconds: 60)) {
      return;
    }
    _lastMaintenanceScanAt = now;
    try {
      final repo = ref.read(repoProvider);
      final st = await repo.settings();
      final isRestaurant =
          isRestaurantBusinessActivity(st['businessActivity']);
      final dueCount = await repo.scanAndNotifyDueReminders();
      final expCount =
          isRestaurant ? 0 : await repo.scanAndNotifyExpiringItems();
      await AutoBackupService.scheduleLocalAutoBackupIfDue(repo);
      if (mounted && (dueCount > 0 || expCount > 0)) {
        ref.invalidate(notificationsProvider);
        ref.invalidate(unreadCountProvider);
        ref.invalidate(pendingRemindersCountProvider);
      }
    } catch (_) {}
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // عاد التطبيق للمقدمة بنقرة إشعار خارجي: افتح السجل المقصود فوراً.
    if (state == AppLifecycleState.resumed) {
      _consumeNotifyTap();
      // إعادة تقييم اليقظة (ربما اقترن/غادر مجموعة أثناء عمل التطبيق).
      _ensureGroupKeepAlive();
      _startGlobalJoinWatcher();
      unawaited(_runMaintenanceScans());
      unawaited(_maybeShowDailyHarvest());
    }
  }

  /// يستهلك نقرة إشعار النظام (إن وُجدت) ويفتح السجل المرتبط بها.
  Future<void> _consumeNotifyTap() async {
    final tap = await Sfx.takeNotifyTap();
    if (tap == null || !mounted) return;
    await openNotificationEntity(tap['entityType']!, tap['entityId'] ?? '');
  }

  /// نافذة منبثقة داخلية لكل إشعار — تستجيب للضغط: تفتح السجل المرتبط
  /// أو نافذة توضيحية إن لم يكن للإشعار سجل محدد.
  void _showTappableNotice(
    String title,
    String body, {
    String entityType = '',
    String entityId = '',
  }) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger.showSnackBar(
      SnackBar(
        behavior: SnackBarBehavior.floating,
        duration: const Duration(seconds: 5),
        content: InkWell(
          onTap: () {
            messenger.hideCurrentSnackBar();
            if (entityType.isNotEmpty) {
              openNotificationEntity(entityType, entityId);
            } else {
              showAppNotice(
                context,
                title: title,
                message: body,
                kind: AppNoticeKind.info,
                playSound: false,
              );
            }
          },
          child: Row(
            children: [
              const Icon(
                Icons.notifications_active,
                color: Colors.white,
                size: 20,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontWeight: FontWeight.w800,
                        fontSize: 13,
                      ),
                    ),
                    if (body.isNotEmpty)
                      Text(
                        body,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 11.5),
                      ),
                  ],
                ),
              ),
              const Icon(Icons.chevron_left, color: Colors.white70, size: 18),
            ],
          ),
        ),
      ),
    );
  }

  /// يفتح الشاشة/السجل المرتبط بإشعار: عملية مالية → قسم العمليات مع نافذة
  /// تفاصيلها فوراً؛ أنواع أخرى → قسمها المناسب. يعيد false إن لم يكن للنوع
  /// وجهة معروفة (إشعار عام بلا سجل محدد).
  Future<bool> openNotificationEntity(String type, String id) async {
    switch (type) {
      case 'tx':
        _go(AppScreen.transactions);
        final txId = int.tryParse(id);
        if (txId == null) return true;
        final repo = ref.read(repoProvider);
        final tx = await repo.transactionById(txId);
        if (!mounted) return true;
        if (tx == null) {
          await showAppNotice(
            context,
            title: context.tr('العملية غير موجودة'),
            message: context.tr('العملية المشار إليها في الإشعار حُذفت أو لم تعد متاحة.'),
            kind: AppNoticeKind.warning,
            playSound: false,
          );
          return true;
        }
        final acc = tx.type == OpType.transfer
            ? (tx.fromId == null ? null : await repo.account(tx.fromId!))
            : (tx.accountId == null ? null : await repo.account(tx.accountId!));
        final toAcc = tx.toId == null ? null : await repo.account(tx.toId!);
        if (!mounted) return true;
        await showTxDetails(
          context,
          ref,
          tx: tx,
          account: acc,
          toAccount: toAcc,
        );
        return true;
      case 'account':
        _go(AppScreen.accounts);
        final accId = int.tryParse(id);
        if (accId != null) {
          final acc = await ref.read(repoProvider).account(accId);
          if (mounted && acc != null) {
            await Navigator.of(context).push(
              MaterialPageRoute(
                builder: (_) => AccountDetailScreen(accountId: accId),
              ),
            );
          }
        }
        return true;
      case 'reminder':
        _go(AppScreen.reminders);
        return true;
      case 'item' || 'stockMove' || 'itemCategory':
        _go(AppScreen.inventory);
        return true;
      case 'item_conflict':
        await showItemConflictResolutionDialog(
          context,
          ref,
          conflictKey: id,
        );
        return true;
      case 'voucher':
        _go(AppScreen.vouchers);
        return true;
      case 'message' || 'conversation':
        _go(AppScreen.chat);
        return true;
      case 'sync':
        _go(AppScreen.syncOps);
        return true;
      case 'user':
        _go(AppScreen.group);
        return true;
      case 'work_shift':
        if (mounted) {
          await Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (_) => const UsersScreen(initialTab: 1),
            ),
          );
        }
        return true;
      case 'cloud_alert':
        await showCloudAlertsSheet(context, ref);
        return true;
      case 'daily_harvest':
        final repo = ref.read(repoProvider);
        final parsed = safeParseDateTime(id, fallback: DateTime.now());
        final summary = await DailyHarvestService.evaluate(repo, date: parsed);
        if (mounted && summary.shouldShow) {
          await DailyHarvestService.showHarvestDialog(context, summary);
        }
        return true;
      case 'support_chat':
        if (mounted) {
          await Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (_) => const SupportChatScreen(),
            ),
          );
        }
        return true;
      case 'subscription':
        _go(AppScreen.settings);
        return true;
      case 'backup':
        _go(AppScreen.backup);
        return true;
      case 'update_download':
        try {
          await const MethodChannel('nexora/updates')
              .invokeMethod<bool>('openDownloadsFolder');
        } catch (_) {}
        return true;
    }
    // نوع بلا وجهة معروفة: نافذة توضيحية بدل تجاهل النقرة.
    if (mounted) {
      await showAppNotice(
        context,
        title: context.tr('إشعار عام'),
        message: context.tr('هذا الإشعار لا يقود إلى سجل محدد يمكن فتحه.'),
        kind: AppNoticeKind.info,
        playSound: false,
      );
    }
    return true;
  }

  /// ربط أحداث المزامنة بالإشعارات: «تمت مزامنة العملية» عند التسليم،
  /// و«الجهاز متصل» عند عودة قرين — إشعار خارجي بصوت مميز + صوت داخلي.
  String? _lastNotifiedRoleLabel;
  DateTime? _lastNotifiedRoleAt;

  void _wireSyncNotices() {
    // (3.71.0) المدير عدّل صلاحيات هذا العضو — التنفيذ فوري عبر السحب
    // اللحظي (SSE + دورة 5 ثوانٍ)، والإخطار فوري على جهاز العضو:
    // إشعار نظام قابل للنقر + جرس داخل التطبيق، بلا إعادة تشغيل.
    SyncEngine.onPermissionsChanged = (roleLabel) {
      final cleanLabel = roleLabel.trim();
      final now = DateTime.now();
      if (_lastNotifiedRoleLabel == cleanLabel &&
          _lastNotifiedRoleAt != null &&
          now.difference(_lastNotifiedRoleAt!) < const Duration(seconds: 60)) {
        return; // منع تكرار نفس إشعار الصلاحيات بلا تغيّر فعلي خلال 60 ثانية.
      }
      _lastNotifiedRoleLabel = cleanLabel;
      _lastNotifiedRoleAt = now;
      Sfx.pair();
      Sfx.systemNotify(
        title: 'تم تعديل صلاحياتك',
        body: roleLabel.trim().isEmpty
            ? 'قام المدير بتحديث صلاحيات حسابك — التعديل نافذ فوراً'
            : 'دورك في المنشأة الآن: «$roleLabel» — التعديل نافذ فوراً',
        entityType: 'sync',
      );
      try {
        ref.invalidate(currentUserProvider);
        ref.invalidate(effectivePermissionsProvider);
        ref.invalidate(deviceRoleProvider);
        ref.invalidate(canManageGroupProvider);
        bump(ref);
      } catch (_) {}
      try {
        ref.read(repoProvider).notify(
              title: 'تم تعديل صلاحياتك',
              body: 'دورك في المجموعة الآن: «$roleLabel» — التعديل نافذ فوراً',
              kind: 'success',
              entityType: 'sync',
            );
      } catch (_) {}
      _showTappableNotice(
        'تم تعديل صلاحياتك',
        'دورك في المجموعة الآن: «$roleLabel» — نافذ فوراً',
        entityType: 'sync',
      );
    };
    SyncEngine.onSelfRevoked = () {
      try {
        ref.invalidate(currentUserProvider);
        ref.invalidate(effectivePermissionsProvider);
        ref.invalidate(deviceRoleProvider);
        ref.invalidate(canManageGroupProvider);
        ref.invalidate(workspaceModeProvider);
        ref.invalidate(isOwnerProvider);
        ref.invalidate(settingsProvider);
        bump(ref);
      } catch (_) {}
      if (!mounted) return;
      Navigator.of(context).pushAndRemoveUntil(
        MaterialPageRoute(
          builder: (_) => const OnboardingScreen(
            initialNotice:
                'تم إنهاء ارتباط هذا الجهاز بالمجموعة من قِبل المدير (تم طرد الجهاز أو حظره). تم تصفير بيانات المجموعة والعودة إلى شاشة البداية.',
          ),
        ),
        (route) => false,
      );
    };
    // «نافذة الخطر»: تباين خطير محتمل في السجلات — بانر مثبّت أعلى
    // الشاشة يتكرر مع كل فحص حتى تُستعاد سلامة المزامنة، ثم يُزال.
    // البانر قابل للحل مباشرة: زر «إعادة المحاولة والمزامنة فوراً» ينفّذ
    // triggerImmediateSync() مع سبينر داخل البانر، والنجاح يخفيه لحظياً
    // (المحرك يبثّ null فور تفريغ الطابور). «إخفاء» = غفوة 30 دقيقة.
    SyncEngine.onSyncDanger = (message) {
      if (!mounted) return;
      final messenger = ScaffoldMessenger.of(context);
      if (message == null) {
        // زوال الخطر يلغي أي غفوة سارية — الحالة القادمة تبدأ من جديد.
        _dangerSnoozedUntil = null;
        if (_dangerShown) {
          _dangerShown = false;
          _dangerSyncing = false;
          messenger.hideCurrentMaterialBanner();
        }
        return;
      }
      // غفوة سارية (ضغط المستخدم «إخفاء»)؟ نصمت حتى تنقضي الـ 30 دقيقة.
      final snooze = _dangerSnoozedUntil;
      if (snooze != null && DateTime.now().isBefore(snooze)) return;
      _dangerSnoozedUntil = null;
      if (!_dangerShown) Sfx.error();
      _dangerShown = true;
      _showDangerBanner(messenger, message);
    };
    // رسالة دردشة واردة — قاعدة صارمة: مكانها الوحيد (1) إشعار النظام
    // الخارجي بصوته المرفق بالنص و(2) شارة العداد على أيقونة الدردشة.
    // يُمنع إدراجها في جدول notifications الداخلي (مخصص للمالي/الإداري)،
    // والبانر الداخلي يظهر فقط إن كان المستخدم على شاشة أخرى غير الدردشة.
    ChatHooks.onChatMessage = (senderName0, body) {
      final senderName =
          senderName0.trim().isEmpty ? kDefaultMemberName : senderName0;
      final short = body.length > 80 ? '${body.substring(0, 80)}…' : body;
      // إشعار النظام يحمل النص والصوت معاً — لا صوت معزولاً بلا محتوى.
      Sfx.systemNotify(
        title: 'رسالة من $senderName',
        body: short,
        entityType: 'message',
      );
      bump(ref); // تحديث شارة العداد غير المقروء فوراً.
      if (_screen != AppScreen.chat) {
        _showTappableNotice(
          '💬 رسالة جديدة من $senderName',
          short,
          entityType: 'message',
        );
      }
    };
    // وصول تنبيه سحابي أو إداري جديد (Broadcast / In-App Alert / Scheduled Alert)
    // يظهر فوراً في نافذة منبثقة أنيقة (showAppNotice) لحظة وصوله أو عند فتح التطبيق.
    CloudControlService.instance.onNewAlertReceived = (alert) {
      if (!mounted) return;
      Sfx.systemNotify(
        title: alert.title,
        body: alert.body,
        entityType: 'cloud_alert',
        entityId: alert.id,
      );
      if (!_pendingAdminAlerts.any((a) => a.id == alert.id)) {
        _pendingAdminAlerts.add(alert);
      }
      _drainAdminAlertQueue();
    };
    // تغيير أجراه المدير على هذا العضو (اسم/دور/صلاحيات): حدث إداري
    // مهم → إشعار داخلي (الجرس) + خارجي + بانر.
    ChatHooks.onMemberNotice = (title, body) {
      Sfx.systemNotify(title: title, body: body);
      try {
        ref.read(repoProvider).notify(title: title, body: body, kind: 'info');
      } catch (_) {}
      _showTappableNotice(title, body);
    };
    ItemConflictHooks.onConflictDetected = (conflict) {
      if (conflict.isPending) {
        Sfx.systemNotify(
          title: conflict.notificationTitle,
          body: conflict.notificationBody,
          entityType: 'item_conflict',
          entityId: conflict.key,
        );
      }
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        try {
          ref.invalidate(pendingItemConflictsProvider);
          ref.invalidate(notificationsProvider);
          ref.invalidate(unreadCountProvider);
          bump(ref);
        } catch (e) {
          debugPrint('ItemConflictHooks invalidate error: $e');
        }
      });
    };
    ChatHooks.onRemoteNotice = (ev) {
      if (ev.pushExternal) {
        Sfx.systemNotify(
          title: ev.title,
          body: ev.body,
          peaceful: ev.kind == 'success',
          entityType: ev.entityType,
          entityId: ev.entityId,
        );
      } else {
        Sfx.notify();
      }
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        try {
          ref.invalidate(notificationsProvider);
          ref.invalidate(unreadCountProvider);
          bump(ref);
        } catch (_) {}
      });
    };
  }

  /// يعرض الإشعارات الإدارية المعلقة تباعاً في النافذة المنبثقة (showAppNotice)
  /// فور وصولها أو فور فتح التطبيق.
  Future<void> _drainAdminAlertQueue() async {
    _adminAlertRetryTimer?.cancel();
    if (!mounted || _pendingAdminAlerts.isEmpty) return;
    if (_isAnotherModalOpen) {
      _adminAlertRetryTimer = Timer(
        const Duration(milliseconds: 700),
        _drainAdminAlertQueue,
      );
      return;
    }
    final alert = _pendingAdminAlerts.removeAt(0);
    _modalBusy = true;
    try {
      final created = alert.createdAt > 0
          ? DateTime.fromMillisecondsSinceEpoch(alert.createdAt)
          : DateTime.now();
      final when = '\n\n🕓 ${Fmt.dateTime(created)}';
      await showAppNotice(
        context,
        title: alert.title,
        message: '${alert.body}$when'.trim(),
        kind: AppNoticeKind.info,
        playSound: true,
      );
      try {
        final repo = ref.read(repoProvider);
        final st = await repo.settings();
        final backendUrl = effectiveBackendUrl(st['cloudBackendUrl']);
        final wsId = await SubscriptionGuard.workspaceIdFor(repo);
        await CloudControlService.instance
            .markAlertAsRead(backendUrl, wsId, alert.id);
      } catch (_) {}
    } finally {
      _modalBusy = false;
    }
    if (mounted && _pendingAdminAlerts.isNotEmpty) {
      _adminAlertRetryTimer = Timer(
        const Duration(milliseconds: 350),
        _drainAdminAlertQueue,
      );
    }
  }

  /// 🔒 دورة حياة الفترة التجريبية على الشاشة الرئيسية:
  ///  - نافذة ترحيب راقية مرة واحدة فقط عند أول تفعيل (trialWelcomed).
  ///  - عند رصد الانتهاء لأول مرة: بطاقة «انتهت الفترة» مع خيارات
  ///    التجديد والتواصل (trialExpiredShown يمنع التكرار المزعج).
  Future<void> _watchTrialLifecycle() async {
    try {
      // مهلة قصيرة حتى تكتمل تهيئة السحابة والمزودات.
      await Future<void>.delayed(const Duration(seconds: 3));
      if (!mounted) return;
      final repo = ref.read(repoProvider);
      // (2026-09-22 — جوجل فقط) حُذف الاسترداد الصامت ببصمة العتاد:
      // بعد مسح بيانات التطبيق لا يُسترجع أي شيء إلا بتسجيل الدخول
      // بحساب جوجل (AccountWorkspace.linkAccountOnly يجلب المساحة
      // والبيانات تلقائياً فور الدخول). لا استرجاع مجهول بعد اليوم.
      final st = await repo.settings();
      final url = effectiveBackendUrl(st['cloudBackendUrl']);
      if (url.isEmpty) return; // لا سحابة = لا تجربة بعد.
      final db = await repo.database;
      // (3.71.0 — ربط حتمي) المساحة الصريحة/الأحدث — لا اختيار عشوائياً.
      final ws = await ensureWorkspace(db, repo: repo);
      // (الفهرس السحابي) تثبيت ربط بصمة الجهاز بمساحته ودوره الحاليين.
      try {
        await DeviceRegistry.upsertBinding(repo, backendUrl: url);
      } catch (_) {}
      // (المرحلة 2) عضوية المالك في /members/{auth.uid} — تُثبَّت عند كل
      // إقلاع (لا تُعاد كتابتها إن وُجدت) فتعمل قواعد الأمان بـ auth.uid
      // للمساحات المنفردة والمجموعات على حد سواء.
      try {
        if (await repo.isWorkspaceOwner()) {
          await CloudJoin.ensureOwnerMembership(
            repo,
            backendUrl: url,
            workspaceId: ws,
          );
        }
      } catch (_) {}
      // (الاسترداد السيادي) تسجيل منشئ المساحة بأثر رجعي عند الإقلاع:
      // للمجموعات القائمة قبل الميزة — المالك الحالي يُسجَّل منشئاً إن
      // كانت العقدة السحابية الدائمة غائبة (تُكتب مرة واحدة ولا تتغير).
      try {
        if (await repo.isWorkspaceOwner() &&
            await repo.workspaceMode() != 'standalone') {
          await CloudJoin.registerCreatorIfAbsent(
            repo,
            backendUrl: url,
            workspaceId: ws,
            deviceId: repo.requireDeviceId,
          );
        } else {
          // عضو: كاش سجل المنشئ محلياً (يلزم للتحقق من creator_recovery
          // ولإظهار خيار الاسترداد على جهاز المنشئ الذي فقد الملكية).
          final creator = await CloudJoin.fetchCreatorDeviceId(
            backendUrl: url,
            workspaceId: ws,
          );
          if (creator.isNotEmpty) {
            await repo.setSetting('creatorDeviceId', creator);
          }
        }
      } catch (_) {}
      // (ترحيل الاشتراك) تهيئة كسولة عند الإقلاع: المساحات القديمة
      // المسجلة قبل نظام التجربة بلا عقدة subscription — الفحص القسري
      // ينشئها تلقائياً بختم خادم (created_at = لحظة هذا الفتح،
      // expires_at = +24h) مرة واحدة فقط، ثم لا تُعاد تهيئتها أبداً.
      final sub = await SubscriptionGuard.check(
        repo,
        backendUrl: url,
        workspaceId: ws,
        force: true,
      );
      if (!mounted || sub.status == 'none') return;
      // (أ) الترحيب — مرة واحدة فقط (ينتظر إغلاق أي نافذة أخرى منعاً للتراكب).
      if (sub.status == 'trial' &&
          !sub.expired &&
          (st['trialWelcomed'] ?? '') != '1') {
        while (mounted && _isAnotherModalOpen) {
          await Future<void>.delayed(const Duration(seconds: 2));
        }
        if (!mounted) return;
        await repo.setSetting('trialWelcomed', '1');
        if (!mounted) return;
        _modalBusy = true;
        try {
          await showTrialWelcomeDialog(context);
        } finally {
          _modalBusy = false;
        }
      }
      // (أ.2) جولة إرشادية قصيرة لمرة واحدة فقط بعد الترحيب دون تراكب نوافذ.
      if (!sub.expired && (st['quickTourSeen'] ?? '') != '1') {
        while (mounted && _isAnotherModalOpen) {
          await Future<void>.delayed(const Duration(seconds: 2));
        }
        if (!mounted) return;
        await repo.setSetting('quickTourSeen', '1');
        if (!mounted) return;
        _modalBusy = true;
        try {
          await showQuickTourSheet(context);
        } finally {
          _modalBusy = false;
        }
      }
      // (ب) الانتهاء — مرة واحدة لكل انتهاء، برسالة بحسب الدور والخطة:
      // المدير يرى بطاقة الشراء/التجديد؛ جهاز الموظف في مؤسسة يرى تنبيه
      // «راجع إدارة النظام» (القسم 3 — لا يُطالَب الموظف بالدفع).
      if (sub.expired && (st['trialExpiredShown'] ?? '') != '1') {
        while (mounted && _isAnotherModalOpen) {
          await Future<void>.delayed(const Duration(seconds: 2));
        }
        if (!mounted) return;
        await repo.setSetting('trialExpiredShown', '1');
        final owner = await repo.isWorkspaceOwner();
        if (!mounted) return;
        if (owner) {
          _modalBusy = true;
          try {
            await showTrialExpiredSheet(context);
          } finally {
            _modalBusy = false;
          }
        } else {
          ChatHooks.onMemberNotice?.call(
            '☁️ المزامنة السحابية متوقفة',
            'المزامنة السحابية متوقفة؛ يرجى مراجعة إدارة النظام '
                'لتجديد الباقة. عملك المحلي مستمر بأمان.',
          );
        }
      }
    } catch (_) {
      // شبكة غائبة — الفحص الدوري في المحرك يغطي.
    }
  }

  /// (دفعة 58 — متطلب 20) يشغّل قناة SSE عالمية ومؤقت استطلاع احتياطي
  /// على /joinRequests لجهاز المدير: أي طلب انضمام يفتح حوار الموافقة
  /// فوق الشاشة الحالية أياً كانت.
  Future<void> _startGlobalJoinWatcher() async {
    try {
      final repo = ref.read(repoProvider);
      if (!await SubscriptionGuard.isWorkspaceCloudReady(repo) ||
          !await repo.isWorkspaceOwner()) {
        _globalJoinWatcher?.stop();
        _globalJoinWatcher = null;
        _joinPollTimer?.cancel();
        _joinPollTimer = null;
        return;
      }
      final st = await repo.settings();
      final url = effectiveBackendUrl(st['cloudBackendUrl']);
      if (url.isEmpty || !mounted) return;
      // نعتمد مساحة العمل النشطة الحالية بدقة
      final ws = await repo.activeWorkspaceId();

      // إذا كان المراقب يعمل لمساحة عمل سابقة مختلفة، نعيد ربطه
      if (_globalJoinWatcher != null && _globalJoinWatcher!.workspaceId != ws) {
        _globalJoinWatcher!.stop();
        _globalJoinWatcher = null;
      }

      if (_globalJoinWatcher == null || !_globalJoinWatcher!.isRunning) {
        _globalJoinWatcher = JoinRequestWatcher(
          backendUrl: url,
          workspaceId: ws,
          onRequestsChanged: () {
            if (mounted) _handleGlobalJoinRequests(url, ws);
          },
        )..start();
      }

      // مؤقت استطلاع احتياطي سريع كل 3 ثوانٍ لضمان التقاط أي طلب فوراً
      // حتى في حال تأخر أو انقطاع اتصال SSE على شبكات المحمول
      _joinPollTimer?.cancel();
      _joinPollTimer = Timer.periodic(const Duration(seconds: 3), (_) {
        if (mounted) _handleGlobalJoinRequests(url, ws);
      });

      // فحص أولي: طلب وصل والتطبيق مغلق يظهر فور الإقلاع.
      await _handleGlobalJoinRequests(url, ws);
    } catch (_) {}
  }

  Future<void> _handleGlobalJoinRequests(String url, String ws) async {
    if (!mounted || _joinSheetShowing) return;
    try {
      final repo = ref.read(repoProvider);
      if (!await repo.isWorkspaceOwner()) return;
      var reqs = await CloudJoin.fetchJoinRequests(
        repo,
        backendUrl: url,
        workspaceId: ws,
      );
      var effectiveWs = ws;
      if (reqs.isEmpty && ws != 'default') {
        final fallback = await CloudJoin.fetchJoinRequests(
          repo,
          backendUrl: url,
          workspaceId: 'default',
        );
        if (fallback.isNotEmpty) {
          reqs = fallback;
          effectiveWs = 'default';
        }
      }
      if (reqs.isEmpty || !mounted || _joinSheetShowing) return;

      // اختيار الطلب المعلّق (مع السماح بإعادة التنبيه بعد 20 ثانية إن أُغلق الحوار بدون اتخاذ قرار)
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final next = reqs.firstWhere(
        (r) {
          final k = _joinRequestKey(r);
          final handledAt = _handledJoinRequests[k];
          if (handledAt == null) return true;
          // إذا كان الطلب لا يزال pending وتم إغلاق النافذة سابقاً، نعيد فتحه بعد 20 ثانية
          return (nowMs - handledAt) > 20000;
        },
        orElse: () => const <String, Object?>{},
      );
      if (next.isEmpty) return;
      final key = _joinRequestKey(next);
      _joinSheetShowing = true;
      try {
        // فوق أي شاشة: ننتظر نهاية الإطار الحالي ونتحقق من سلامة جذر الملاحة قبل فتح الشريحة.
        final frameCompleter = Completer<void>();
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!frameCompleter.isCompleted) frameCompleter.complete();
        });
        await frameCompleter.future;
        if (!mounted) return;
        final rootNav = Navigator.maybeOf(context, rootNavigator: true);
        if (rootNav == null || !rootNav.mounted) return;
        final rootCtx = rootNav.context;
        if (!rootCtx.mounted) return;
        Sfx.notify();
        await showJoinApprovalSheet(
          rootCtx,
          ref,
          next,
          backendUrl: url,
          workspaceId: effectiveWs,
        );

        // التحقق من حالة الطلب بعد إغلاق الحوار
        final devId = '${next['deviceId'] ?? ''}'.trim();
        final reqKey = '${next['reqKey'] ?? ''}'.trim();
        final checkReq = await CloudJoin.pollJoinStatus(
          repo,
          backendUrl: url,
          deviceId: devId,
          workspaceId: effectiveWs,
          reqKey: reqKey,
        );
        final status = (checkReq['status'] ?? '').trim();
        if (status == 'approved' || status == 'rejected' || status == 'missing') {
          // حُسم نهائياً (قبول أو رفض) — يُحفظ في السجل
          _handledJoinRequests[key] = DateTime.now().millisecondsSinceEpoch;
          unawaited(_saveHandledJoinRequests());
        } else {
          // أُغلق الحوار بدون قرار (dismiss) — نضع تأجيلاً مؤقتاً لـ 20 ثانية فقط
          _handledJoinRequests[key] = DateTime.now().millisecondsSinceEpoch;
        }
      } finally {
        _joinSheetShowing = false;
      }
      if (mounted) bump(ref);
      // طلبات إضافية متراكمة؟ عالجها تباعاً.
      if (mounted) await _handleGlobalJoinRequests(url, ws);
    } catch (_) {
      _joinSheetShowing = false;
    }
  }

  /// (دفعة 58 — متطلب 12) «الجديد في هذا التحديث» الديناميكي:
  /// يُعرض مرة واحدة فقط بعد كل ترقية فعلية (تغيّر kAppVersion عن آخر
  /// إصدار شوهد)، وبملاحظات هذا الإصدار حصراً — تُقرأ من بيان التحديث
  /// عندما يطابق رقمه إصدارنا المثبَّت، فلا يظهر أي نص قديم أبداً.
  Future<void> _maybeShowWhatsNew(UpdateInfo info) async {
    final repo = ref.read(repoProvider);
    final st = await repo.settings();
    // (3.70.0+133) المفتاح مربوط برقم البناء: إعادة نشر نفس الإصدار
    // ببناء أحدث (+132 ← +133) تستحق تنبيه «ما الجديد» أيضاً — لا فقط
    // عند تغيير الإصدار التسويقي (كانت الأجهزة المثبَّت لها نفس الرقم
    // لا ترى أي إشعار رغم تغيّر محتوى الحزمة).
    const buildKey = '$kAppVersion+$kAppBuild';
    final seen = (st['whatsNewSeenVersion'] ?? '').trim();
    if (seen == buildKey) return; // عُرض لهذا البناء من قبل.
    // أول تثبيت (لا قيمة سابقة): سجّل بصمت بلا حوار.
    if (seen.isEmpty) {
      await repo.setSetting('whatsNewSeenVersion', buildKey);
      return;
    }
    // ملاحظات البيان تخص أحدث إصدار منشور — نعرضها فقط إن كانت نسختنا
    // (إصداراً وبناءً) هي ذاتها الأحدث (ترقية اكتملت للتو).
    final latest = info.latest;
    final isCurrentRelease = latest != null &&
        '${latest.major}.${latest.minor}.${latest.patch}' == kAppVersion &&
        latest.build == kAppBuild;
    await repo.setSetting('whatsNewSeenVersion', buildKey);
    if (!isCurrentRelease || info.notes.trim().isEmpty) return;
    while (mounted && _isAnotherModalOpen) {
      await Future<void>.delayed(const Duration(seconds: 2));
    }
    if (!mounted) return;
    _modalBusy = true;
    try {
      await showWhatsNewDialog(context, kAppVersion, info.notes);
    } finally {
      _modalBusy = false;
    }
  }

  /// فحص تحديث صامت عند الإقلاع: لا يزعج المستخدم إلا إذا وُجد تحديث فعلًا،
  /// ولا يظهر الحوار الاختياري أكثر من مرة واحدة في اليوم.
  Future<void> _checkForUpdateOnStart() async {
    if (Platform.environment.containsKey('FLUTTER_TEST')) return;
    if (_updatePrompted) return;
    _updatePrompted = true;
    try {
      final repo = ref.read(repoProvider);
      final info = await ref.read(updateServiceProvider).check();
      if (!mounted) return;
      // «الجديد في هذا التحديث» بعد اكتمال ترقية — قبل أي حوار تحديث آخر.
      try {
        await _maybeShowWhatsNew(info);
      } catch (_) {}
      if (!mounted || !info.hasUpdate) return;
      if (!info.isMandatory) {
        // كتم الحوار الاختياري 24 ساعة بعد آخر عرض/تأجيل — **إلا** إذا
        // نُشر بناء أحدث منذ الكتم: كل بناء جديد يستحق تنبيهاً فورياً
        // مرة واحدة (كان الجهاز الذي حدّث اليوم لا يرى بناء الغد إلا
        // بعد 24 ساعة).
        final st = await repo.settings();
        final last = DateTime.tryParse(st['lastUpdatePrompt'] ?? '');
        final lastBuild = (st['lastUpdatePromptBuild'] ?? '').trim();
        final latestKey = info.latest?.toString() ?? '';
        if (last != null &&
            lastBuild == latestKey &&
            DateTime.now().difference(last) < const Duration(hours: 24)) {
          return;
        }
        await repo.setSetting(
          'lastUpdatePrompt',
          DateTime.now().toIso8601String(),
        );
        await repo.setSetting('lastUpdatePromptBuild', latestKey);
      }
      while (mounted && _isAnotherModalOpen) {
        await Future<void>.delayed(const Duration(seconds: 2));
      }
      if (!mounted) return;
      _modalBusy = true;
      try {
        await showUpdateDialog(context, ref, info);
      } finally {
        _modalBusy = false;
      }
    } catch (_) {
      // الفحص الصامت لا يجب أن يعطّل الإقلاع أبدًا.
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _desktopSearchCtrl.dispose();
    _syncTimer?.cancel();
    _dailyShiftScheduleTimer?.cancel();
    _adminAlertRetryTimer?.cancel();
    _globalJoinWatcher?.stop();
    _activityBus?.cancel();
    _activityDebounce?.cancel();
    if (SyncEngine.onPermissionsChanged != null) {
      SyncEngine.onPermissionsChanged = null;
    }
    SyncEngine.onSelfRevoked = null;
    SyncEngine.onSyncDanger = null;
    ChatHooks.onChatMessage = null;
    ChatHooks.onMemberNotice = null;
    ChatHooks.onRemoteNotice = null;
    ItemConflictHooks.onConflictDetected = null;
    ShellNav.request.removeListener(_onShellNavRequest);
    CloudControlService.instance.deviceNameNotifier
        .removeListener(_onRemoteDeviceRename);
    CloudControlService.instance.stop();
    super.dispose();
  }

  void _refreshSync() {
    final repo = ref.read(repoProvider);
    final engine = ref.read(syncEngineProvider);
    if (!engine.hasStarted) engine.start();
    // (2026-09-24) أُزيلت شارة المزامنة المكرّرة من الشريط؛ نُبقي الاستعلام
    // الدوري (يهيّئ حالة المزامنة) بلا تخزين نتيجته — لا مستهلك لها بعد الآن.
    unawaited(_safeSyncStatus(repo, engine));
  }

  /// (3.71.0+136) درع سباق الإغلاق: تحديث دوري قيد الطيران قد يكتمل بعد
  /// التفكيك وإغلاق القاعدة — database_closed يُبتلع ويعاد وضع خامد صامت
  /// بدل خطأ غير معالج خارج النطاق غير المتزامن (أسقط شارد CI رغم خضرة محلية).
  Future<SyncStatusInfo> _safeSyncStatus(Repo repo, SyncEngine engine) async {
    try {
      return await SyncService(repo: repo, engine: engine).status();
    } catch (_) {
      return const SyncStatusInfo(
        state: SyncState.offline,
        pending: 0,
        failed: 0,
        cloudConfigured: false,
      );
    }
  }

  /// فحص تحديث التطبيق يدوياً (زر التحديث بسطح المكتب): يجري بالخلفية
  /// وعند توفر إصدار أحدث يظهر إشعار فوري بزر يقود لشاشة الإعدادات
  /// (قسم التحديث). الفشل صامت — الفحص الدوري يغطي لاحقاً.
  bool _updateCheckBusy = false;
  Future<void> _checkForAppUpdate() async {
    if (_updateCheckBusy) return;
    _updateCheckBusy = true;
    try {
      final info = await UpdateService().check();
      if (!mounted) return;
      if (info.hasUpdate) {
        Sfx.notify();
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            duration: const Duration(seconds: 8),
            content: Text(
              '🚀 يتوفر إصدار أحدث: ${info.latest} — التحديث من الإعدادات',
            ),
          ),
        );
      }
    } catch (_) {
      // صامت — لا نزعج المستخدم بفشل فحص خلفي.
    } finally {
      _updateCheckBusy = false;
    }
  }

  final _scaffoldKey = GlobalKey<ScaffoldState>();

  /// يعرض بانر التحذير المصغّر الأنيق وغير المزعج.
  void _showDangerBanner(ScaffoldMessengerState messenger, String message) {
    final wsMode = ref.read(workspaceModeProvider).valueOrNull ?? 'standalone';
    final st = ref.read(settingsProvider).valueOrNull ?? const {};
    if (wsMode == 'standalone' && (st['cloudWorkspaceProvisioned'] ?? '') != '1') {
      messenger.hideCurrentMaterialBanner();
      _dangerShown = false;
      return;
    }
    final syncing = _dangerSyncing;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    messenger
      ..hideCurrentMaterialBanner()
      ..showMaterialBanner(
        MaterialBanner(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
          backgroundColor: isDark
              ? const Color(0xFF2D1E0F)
              : const Color(0xFFFFFBEB),
          leading: syncing
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: Color(0xFFD97706),
                  ),
                )
              : const Icon(
                  Icons.warning_amber_rounded,
                  color: Color(0xFFD97706),
                  size: 20,
                ),
          content: InkWell(
            onTap: () {
              messenger.hideCurrentMaterialBanner();
              _dangerShown = false;
              SyncResolutionDialog.show(context);
            },
            child: Text(
              syncing
                  ? context.tr('جارٍ إعادة المحاولة ودفع العمليات المعلّقة…')
                  : (message.isNotEmpty
                      ? message
                      : context.tr('تنبيه مزامنة: توجد عمليات معلقة لم تكتمل بعد')),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: isDark
                    ? const Color(0xFFFDE68A)
                    : const Color(0xFF92400E),
                fontWeight: FontWeight.bold,
                fontSize: 12,
              ),
            ),
          ),
          actions: [
            IconButton(
              tooltip: context.tr('مزامنة الآن'),
              icon: const Icon(Icons.sync_rounded, size: 18),
              onPressed: syncing ? null : () => _dangerRetryNow(messenger),
            ),
            TextButton(
              onPressed: () {
                messenger.hideCurrentMaterialBanner();
                _dangerShown = false;
                SyncResolutionDialog.show(context);
              },
              child: Text(
                context.tr('عرض التفاصيل والحلول'),
                style: const TextStyle(
                  fontWeight: FontWeight.bold,
                  fontSize: 11.5,
                ),
              ),
            ),
            IconButton(
              tooltip: context.tr('إخفاء'),
              icon: const Icon(Icons.close, size: 16),
              onPressed: () {
                _dangerSnoozedUntil = DateTime.now().add(
                  const Duration(minutes: 30),
                );
                messenger.hideCurrentMaterialBanner();
                _dangerShown = false;
              },
            ),
          ],
        ),
      );
  }

  /// زر «إعادة المحاولة والمزامنة فوراً»: يصفّر backoff ويدفع كل المعلّق
  /// حالاً. النجاح يبثّ null عبر onSyncDanger فيختفي البانر تلقائياً؛
  /// وإن بقيت عمليات عالقة يعود البانر برسالته دون السبينر.
  Future<void> _dangerRetryNow(ScaffoldMessengerState messenger) async {
    if (_dangerSyncing) return;
    Sfx.click();
    final engine = ref.read(syncEngineProvider);
    _dangerSyncing = true;
    // أعد عرض البانر بحالة «جارٍ المزامنة» (سبينر + تعطيل الأزرار).
    if (_dangerShown && mounted) {
      _showDangerBanner(messenger, '');
    }
    try {
      await engine.triggerImmediateSync().timeout(const Duration(seconds: 45));
    } catch (_) {
      // فشل/مهلة: يبقى الخطر قائماً وسيُعاد بثه بالدورة التالية.
    } finally {
      _dangerSyncing = false;
      // إن كان البانر ما زال معروضاً (لم يصل null) نعيد الرسالة الحية
      // من المحرك بالفحص الفوري — وإلا فقد أُخفي تلقائياً بالنجاح.
      if (mounted && _dangerShown) {
        try {
          await engine.recheckDangerNow();
        } catch (_) {}
      }
    }
  }

  Future<void> _toggleRestaurantAccountingMode() async {
    final current = ref.read(restaurantAccountingModeProvider);
    final next = !current;
    await ref.read(repoProvider).setSyncedSetting(
          kRestaurantAccountingModeKey,
          next ? '1' : '0',
        );
    bump(ref);
    unawaited(DailyHarvestService.syncNativeSchedule(ref.read(repoProvider)));
    if (mounted) {
      showSnack(
        context,
        next
            ? 'تم تفعيل وضع المحاسبة وإظهار القوائم المحاسبية'
            : 'تم إخفاء وضع المحاسبة والعودة لوضع نقطة البيع',
      );
    }
  }

  /// (2026-09-24) يستجيب لطلبات التنقّل القادمة من الشاشات الداخلية.
  void _onShellNavRequest() {
    final target = ShellNav.request.value;
    if (target.isEmpty) return;
    switch (target) {
      case ShellNav.home:
        _go(AppScreen.dashboard);
      case ShellNav.inventory:
        _go(AppScreen.inventory);
      case ShellNav.users:
        Navigator.of(context).push(
          MaterialPageRoute<void>(builder: (_) => const UsersScreen()),
        );
      case ShellNav.toggleAccounting:
        unawaited(_toggleRestaurantAccountingMode());
      case ShellNav.group:
        _go(AppScreen.group);
      case ShellNav.backup:
        _go(AppScreen.backup);
      case ShellNav.trash:
        _go(AppScreen.trash);
      case ShellNav.activity:
        _go(AppScreen.activity);
      case ShellNav.settings:
        _go(AppScreen.settings);
    }
  }

  void _go(AppScreen s) {
    final isPharmacy = ref.read(isPharmacyActivityProvider);
    if (isPharmacy && s != AppScreen.pharmacy) {
      return;
    }
    if (!isPharmacy && s == AppScreen.pharmacy) {
      return;
    }
    final user = ref.read(currentUserProvider).valueOrNull;
    final devRole = ref.read(deviceRoleProvider).valueOrNull?.role;
    final wsMode = ref.read(workspaceModeProvider).valueOrNull ?? 'standalone';
    final isOwnerAsync = ref.read(isOwnerProvider).valueOrNull;
    final isOwner = (wsMode == 'member') ? false : (isOwnerAsync ?? true);
    final isDeputy = !isOwner &&
        (user?.role == UserRole.agent || devRole == UserRole.agent);
    final isAdmin = isDeputy ||
        ((wsMode == 'member')
            ? false
            : (user != null ? user.role == UserRole.admin : isOwner));
    final isAccountant = user?.role == UserRole.accountant;
    bool can(String p) => isAdmin || (user?.can(p) ?? false);

    // حظر الوصول للشاشات المقيدة
    if (s == AppScreen.accounts && !isAdmin && !isAccountant && !can('edit_tx')) {
      showSnack(context, 'الوصول لقسم الحسابات مقيد لهذا المستخدم', error: true);
      return;
    }
    if ((s == AppScreen.purchases || s == AppScreen.suppliers) &&
        !isAdmin &&
        !isAccountant &&
        !can('edit_tx')) {
      showSnack(context, 'الوصول للمشتريات والموردين مقيد لهذا المستخدم', error: true);
      return;
    }
    if (s == AppScreen.reminders &&
        !isAdmin &&
        !isAccountant &&
        !can('add_tx')) {
      showSnack(context, 'التنبيهات والتذكيرات مقيدة لهذا المستخدم', error: true);
      return;
    }
    if (s == AppScreen.transactions && !isAdmin && !isAccountant && !can('edit_tx')) {
      showSnack(context, 'الوصول لقسم العمليات مقيد لهذا المستخدم', error: true);
      return;
    }
    if (s == AppScreen.reports && !can('view_reports')) {
      showSnack(context, 'عرض التقارير مقيد ويتطلب صلاحية المشرف', error: true);
      return;
    }
    if (s == AppScreen.inventory && !can('edit_tx')) {
      showSnack(context, 'إدارة المنتجات مقيدة لهذا المستخدم', error: true);
      return;
    }
    if (s == AppScreen.trash && !can('delete_tx')) {
      showSnack(context, 'سلة المهملات مقيدة وتتطلب صلاحية الحذف', error: true);
      return;
    }
    if (s == AppScreen.backup && (wsMode == 'member' || !can('manage_backup'))) {
      showSnack(context, 'النسخ الاحتياطي متاح لمدير النظام فقط', error: true);
      return;
    }
    final googleLinked = ref.read(googleLinkedProvider).valueOrNull ?? false;
    final stNow = ref.read(settingsProvider).valueOrNull ?? const <String, String>{};
    final isLocalStandalone = isPureLocalStandaloneState(
      workspaceMode: wsMode,
      settings: stNow,
      googleLinked: googleLinked,
    );
    if (isLocalStandalone &&
        (s == AppScreen.chat ||
            s == AppScreen.syncOps ||
            s == AppScreen.activity)) {
      return;
    }
    if (s == AppScreen.activity && !isAdmin) {
      showSnack(context, 'سجل النشاط متاح لمدير النظام فقط', error: true);
      return;
    }
    final isVisitMode = ref.read(isVisitModeProvider);
    if (s == AppScreen.group &&
        (isVisitMode ||
            !googleLinked ||
            !isOwner ||
            wsMode == 'member' ||
            isDeputy ||
            (user != null && user.role != UserRole.admin))) {
      showSnack(
        context,
        !googleLinked
            ? 'يرجى تسجيل الدخول بحساب Google أو البريد أولاً للوصول إلى إدارة الأجهزة'
            : 'إدارة الأجهزة والمجموعة متاحة لمالك المنشأة فقط',
        error: true,
      );
      return;
    }

    _screenHistory
      ..clear()
      ..add(AppScreen.dashboard);
    if (s != AppScreen.dashboard) {
      _screenHistory.add(s);
    }
    setState(() => _screen = s);
    // فتح شاشة الدردشة يوسم الرسائل كمقروءة ويصفّر شارتها.
    if (s == AppScreen.chat) {
      Future(() async {
        try {
          await ref.read(repoProvider).markChatSeen();
          bump(ref);
        } catch (_) {}
      });
    }
  }

  Widget _body() => switch (_screen) {
        AppScreen.pos => const PosScreen(),
        AppScreen.purchases => const PurchasesScreen(),
        AppScreen.suppliers => const AccountsScreen(suppliersOnly: true),
        AppScreen.dashboard => DashboardScreen(onOpen: _go),
        AppScreen.accounts => const AccountsScreen(),
        AppScreen.transactions => const TransactionsScreen(),
        AppScreen.vouchers => const VouchersScreen(),
        AppScreen.cashboxes => const CashboxesScreen(),
        AppScreen.warehouses => const WarehousesScreen(),
        AppScreen.employees => const EmployeesScreen(),
        AppScreen.reminders => const RemindersScreen(),
        AppScreen.reports => const ReportsScreen(),
        AppScreen.inventory => const InventoryScreen(),
        AppScreen.pharmacy => _buildPharmacyScreen(),
        AppScreen.currencies => const CurrenciesScreen(),
        AppScreen.chat => ChatScreen(onOpenEntity: openNotificationEntity),
        AppScreen.group => const GroupManagementScreen(embedded: true),
        AppScreen.trash => const TrashScreen(),
        AppScreen.activity => const ActivityScreen(),
        AppScreen.backup => const BackupScreen(),
        AppScreen.syncOps => const SyncOpsScreen(),
        AppScreen.settings => const SettingsScreen(),
      };

  Widget _buildPharmacyScreen() {
    final repo = ref.watch(repoProvider);
    final rawMe = ref.watch(currentUserProvider).valueOrNull;
    final wsMode = ref.watch(workspaceModeProvider).valueOrNull ?? 'standalone';
    final isOwnerAsync = ref.watch(isOwnerProvider).valueOrNull;
    final isOwner = (wsMode == 'member') ? false : (isOwnerAsync ?? true);
    final googleLinked = ref.watch(googleLinkedProvider).valueOrNull ?? false;
    final st = ref.watch(settingsProvider).valueOrNull ?? const <String, String>{};
    final isLocalStandalone = isPureLocalStandaloneState(
      workspaceMode: wsMode,
      settings: st,
      googleLinked: googleLinked,
    );
    final isVisitMode = ref.watch(isVisitModeProvider);
    final devRole = ref.watch(deviceRoleProvider).valueOrNull?.role;
    final canManageGroup =
        ref.watch(canManageGroupProvider).valueOrNull ?? false;
    final (effectiveRole, me) = DrawerItems.resolveEffectiveIdentity(
      user: rawMe,
      deviceRole: devRole,
      isOwner: isOwner,
      canManageGroup: canManageGroup,
    );
    final perms = ref.watch(effectivePermissionsProvider).valueOrNull ??
        EffectivePermissions.none(rawMe?.email ?? '');
    final pharmacistName = (me?.name ?? '').trim().isNotEmpty
        ? me!.name.trim()
        : context.tr('المستخدم الرئيسي');
    final bizName = (st['businessName'] ?? st['org.name'] ?? '').trim();
    final effectiveFacility = bizName.isNotEmpty ? bizName : context.tr('المركز الرئيسي - الإدارة العامة');
    final devId = repo.deviceId ?? 'local_device';

    final isAdmin = !isVisitMode &&
        (effectiveRole == UserRole.admin || effectiveRole == UserRole.agent) &&
        wsMode != 'member';
    final allowGroup = !isLocalStandalone &&
        !isVisitMode &&
        isOwner &&
        wsMode != 'member' &&
        effectiveRole == UserRole.admin &&
        (googleLinked || wsMode == 'host' || wsMode == 'lan');
    final allowBackup =
        wsMode != 'member' && (isAdmin || perms.isAdmin);
    final allowSync = !isLocalStandalone;
    final allowWorkspaceSwitch = googleLinked && !isLocalStandalone;

    void pushUtilityScreen(String title, IconData icon, Widget screen) {
      Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => PharmacyUtilityShell(
            title: title,
            icon: icon,
            subtitle: effectiveFacility,
            child: screen,
          ),
        ),
      );
    }

    return PharmacyWorkspaceScreen(
      repository: PharmacyRepository(
        dbProvider: () => repo.database,
        deviceId: devId,
        workspaceId: repo.requireWorkspaceId,
        userId: rawMe?.id,
      ),
      permissions: perms,
      currentPharmacist: pharmacistName,
      workspaceTitle: bizName,
      facilityName: effectiveFacility,
      deviceId: devId,
      isLocalStandalone: isLocalStandalone,
      canManageWarehouses:
          isOwner || (me?.can('manage_warehouses') ?? false),
      onOpenSyncOps: allowSync
          ? () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (ctx) => PharmacyTheme.wrapLight(
                    ctx,
                    const SyncOpsScreen(),
                  ),
                ),
              )
          : null,
      onOpenGroup: allowGroup
          ? () => pushUtilityScreen(
                context.tr('إدارة الأجهزة والمجموعة'),
                Icons.devices_outlined,
                const GroupManagementScreen(embedded: true),
              )
          : null,
      onOpenBackup: allowBackup
          ? () => pushUtilityScreen(
                context.tr('النسخ الاحتياطي'),
                Icons.backup_outlined,
                const BackupScreen(embedded: true),
              )
          : null,
      onOpenSettings: isAdmin
          ? () => pushUtilityScreen(
                context.tr('الإعدادات'),
                Icons.settings_outlined,
                const SettingsScreen(),
              )
          : null,
      onSwitchWorkspace: allowWorkspaceSwitch
          ? () => showWorkspaceManagerDialog(context, ref)
          : null,
      onOpenCustomers: () => pushUtilityScreen(
        context.tr('العملاء والديون'),
        Icons.people_outline,
        const AccountsScreen(),
      ),
      onOpenSuppliers: () => pushUtilityScreen(
        context.tr('الموردون والموزعون'),
        Icons.local_shipping_outlined,
        const AccountsScreen(suppliersOnly: true),
      ),
      onOpenVouchers: () => pushUtilityScreen(
        context.tr('سندات القبض والصرف'),
        Icons.receipt_long_outlined,
        const VouchersScreen(),
      ),
      onOpenWarehouses: () async {
        final repo = ref.read(repoProvider);
        final allowed = await repo.isWorkspaceOwner() ||
            await repo.can('manage_warehouses');
        if (!allowed) {
          if (mounted) {
            showSnack(
              context,
              'ليست لديك صلاحية إدارة المخازن والتحويلات.',
              error: true,
            );
          }
          return;
        }
        if (!mounted) return;
        pushUtilityScreen(
          context.tr('إدارة المخازن'),
          Icons.warehouse_outlined,
          const WarehousesScreen(),
        );
      },
      onOpenCashboxes: () => pushUtilityScreen(
        context.tr('إدارة الصناديق'),
        Icons.account_balance_wallet_outlined,
        const CashboxesScreen(),
      ),
      onOpenReports: () => pushUtilityScreen(
        context.tr('التقارير المالية'),
        Icons.bar_chart_outlined,
        const ReportsScreen(),
      ),
    );
  }

  /// زر العملية العائم المميّز بالتدرج الدائري كما في هوية التطبيق

  /// (3.98.34) فحص بيانات الحساب الناقصة وإظهار الإشعار الدوري مرة واحدة
  /// لكل جلسة، بفاصل يومين محفوظ محلياً (طابع زمني محلي).
  Future<void> _maybeNudgeProfileCompletion() async {
    try {
      final st = ref.read(settingsProvider).valueOrNull ?? const {};
      final phone = (st['phone'] ?? '').toString();
      final email = (st['email'] ?? st['account.email'] ?? '').toString();
      await ProfileCompletionNudge.maybeShow(
        context,
        phone: phone,
        email: email,
        onOpenSettings: () {
          if (!mounted) return;
          _go(AppScreen.settings);
        },
      );
    } catch (e, st) {
      // إشعار تجميلي: أي فشل هنا لا يجوز أن يعطّل الإقلاع.
      DiagnosticLogger.instance.recordError('home_shell.profile_nudge', e, stackTrace: st);
    }
  }

  /// ورقة الإجراء السريع من زر Omni على الرئيسية: أكثر 4 مهام تكراراً
  /// بلا تشتيت — عملية، سند، حساب، فتح نقطة البيع.
  void _quickActionSheet() {
    Sfx.click();
    final isRestaurant = ref.read(isRestaurantActivityProvider);
    final accountingMode = ref.read(restaurantAccountingModeProvider);
    final simpleRestaurant = isRestaurant && !accountingMode;
    final isWide = MediaQuery.sizeOf(context).width >= 900;
    Widget buildActions(BuildContext ctx) => Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (isWide)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 8, 4),
                child: Row(
                  children: [
                    Icon(Icons.bolt_rounded,
                        size: 18, color: AppColors.primaryOf(ctx)),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        ctx.tr('إجراء سريع'),
                        style: const TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w900,
                        ),
                      ),
                    ),
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      icon: const Icon(Icons.close_rounded, size: 18),
                      onPressed: () => Navigator.pop(ctx),
                    ),
                  ],
                ),
              ),
            if (isWide) const Divider(height: 1),
            ListTile(
              dense: isWide,
              leading: const Icon(Icons.receipt_long_outlined, size: 20),
              title: Text(ctx.tr('تسجيل عملية مالية')),
              onTap: () {
                Navigator.pop(ctx);
                openTxForm(context, ref);
              },
            ),
            if (!simpleRestaurant) ...[
              ListTile(
                dense: isWide,
                leading: const Icon(Icons.receipt_outlined, size: 20),
                title: Text(ctx.tr('سند قبض / صرف')),
                onTap: () {
                  Navigator.pop(ctx);
                  openVoucherForm(context, ref);
                },
              ),
              ListTile(
                dense: isWide,
                leading: const Icon(Icons.person_add_alt_outlined, size: 20),
                title: Text(ctx.tr('حساب جديد')),
                onTap: () {
                  Navigator.pop(ctx);
                  openAccountForm(context, ref);
                },
              ),
            ] else
              ListTile(
                dense: isWide,
                leading: const Icon(Icons.restaurant_menu_rounded, size: 20),
                title: Text(ctx.tr('إدارة الأصناف والأقسام')),
                onTap: () {
                  Navigator.pop(ctx);
                  _go(AppScreen.inventory);
                },
              ),
            ListTile(
              dense: isWide,
              leading: const Icon(Icons.point_of_sale_outlined, size: 20),
              title: Text(ctx.tr('فتح نقطة البيع')),
              onTap: () {
                Navigator.pop(ctx);
                _go(AppScreen.pos);
              },
            ),
            const SizedBox(height: 6),
          ],
        );
    if (isWide) {
      showDialog<void>(
        context: context,
        builder: (ctx) => Dialog(
          clipBehavior: Clip.antiAlias,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
          ),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 340),
            child: buildActions(ctx),
          ),
        ),
      );
      return;
    }
    showModalBottomSheet(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(child: buildActions(ctx)),
    );
  }

  final List<AppScreen> _screenHistory = [AppScreen.dashboard];
  bool _isExitDialogOpen = false;

  /// زر رجوع النظام:
  /// 1. إغلاق القائمة الجانبية (Drawer) أولاً إن كانت مفتوحة.
  /// 2. إغلاق أي حوار أو مسار منبثق إن وُجد.
  /// 3. الرجوع للشاشة السابقة إن كان المستخدم في شاشة فرعية.
  /// 4. على الصفحة الرئيسية: إظهار مربع حوار تأكيد الخروج (نعم / لا) مباشرة وسلساً.
  void _handleRootPop(bool didPop) {
    if (didPop) return;

    // 1) إغلاق القائمة الجانبية إن كانت مفتوحة
    final scaffold = _scaffoldKey.currentState;
    if (scaffold != null && scaffold.isDrawerOpen) {
      scaffold.closeDrawer();
      return;
    }
    if (scaffold != null && scaffold.isEndDrawerOpen) {
      scaffold.closeEndDrawer();
      return;
    }

    // 2) إغلاق أي حوار أو مسار فرعي مفتوح (على الجذر أو الملاح المحلي)
    final rootNav = Navigator.of(context, rootNavigator: true);
    if (rootNav.canPop()) {
      rootNav.pop();
      return;
    }
    final nav = Navigator.of(context);
    if (nav.canPop()) {
      nav.pop();
      return;
    }

    // 3) في نشاط الصيدلية: لا يوجد رجوع إلى الوضع العام — عرض حوار الخروج مباشرة
    if (ref.read(isPharmacyActivityProvider)) {
      _showExitConfirmationDialog();
      return;
    }

    // 4) أي شاشة فرعية داخل القشرة تعود مباشرة إلى الرئيسية بضغطة واحدة فقط
    // (أو للكاشير المقيد بنقطة البيع: عرض حوار تأكيد الخروج مباشرة).
    final user = ref.read(currentUserProvider).valueOrNull;
    final isCashierOnly = user?.role == UserRole.cashier;
    final isRestaurant = ref.read(isRestaurantActivityProvider);
    final accountingMode = ref.read(restaurantAccountingModeProvider);
    final homeTarget =
        (isCashierOnly || (isRestaurant && !accountingMode))
            ? AppScreen.pos
            : AppScreen.dashboard;

    if (_screen != homeTarget) {
      _screenHistory
        ..clear()
        ..add(homeTarget);
      setState(() => _screen = homeTarget);
      return;
    }

    // 5) الصفحة الرئيسية: عرض حوار تأكيد الخروج مباشرة
    _showExitConfirmationDialog();
  }

  /// مربع حوار تأكيد الخروج من التطبيق عند ضغط زر رجوع النظام في الرئيسية
  Future<void> _showExitConfirmationDialog() async {
    if (_isExitDialogOpen || !mounted) return;
    _isExitDialogOpen = true;
    try {
      final shouldExit = await showDialog<bool>(
        context: context,
        barrierDismissible: true,
        builder: (ctx) => AlertDialog(
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
          ),
          title: Row(
            children: [
              Container(
                padding: const EdgeInsets.all(8),
                decoration: const BoxDecoration(
                  color: Color(0x1FFF0000),
                  shape: BoxShape.circle,
                ),
                child: const Icon(Icons.exit_to_app, color: Colors.red, size: 24),
              ),
              const SizedBox(width: 12),
              Text(
                context.tr('الخروج من التطبيق'),
                style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
              ),
            ],
          ),
          content: Text(
            context.tr('هل تريد الخروج من التطبيق؟'),
            style: const TextStyle(fontSize: 15),
          ),
          actionsPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: Text(
                ctx.tr('لا'),
                style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
              ),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.red,
                foregroundColor: Colors.white,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(8),
                ),
                elevation: 0,
              ),
              onPressed: () => Navigator.of(ctx).pop(true),
              child: Text(
                ctx.tr('نعم'),
                style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
              ),
            ),
          ],
        ),
      );

      if (shouldExit == true && mounted) {
        await SystemNavigator.pop();
        if (!kIsWeb && (Platform.isWindows || Platform.isLinux || Platform.isMacOS)) {
          exit(0);
        }
      }
    } finally {
      _isExitDialogOpen = false;
    }
  }

  /// تطبيق البحث السريع من الشريط العلوي لسطح المكتب على الشاشة النشطة أو الحسابات.
  void _runDesktopGlobalSearch(String raw) {
    final q = raw.trim();
    if (_screen == AppScreen.inventory) {
      ref.read(itemQueryProvider.notifier).state = q;
      return;
    }
    if (_screen == AppScreen.transactions) {
      ref.read(txFilterProvider.notifier).state =
          ref.read(txFilterProvider).copyWith(query: q);
      return;
    }
    if (_screen == AppScreen.vouchers) {
      ref.read(voucherFilterProvider.notifier).state =
          ref.read(voucherFilterProvider).copyWith(query: q);
      return;
    }
    if (_screen == AppScreen.accounts || _screen == AppScreen.suppliers) {
      ref.read(accountFilterProvider.notifier).state =
          ref.read(accountFilterProvider).copyWith(query: q);
      return;
    }
    if (q.isEmpty) return;
    ref.read(accountFilterProvider.notifier).state =
        ref.read(accountFilterProvider).copyWith(query: q);
    _go(AppScreen.accounts);
  }

  /// نافذة البحث السريع الموحّدة من قائمة الثلاث نقاط الرئيسية أعلى يسار الشاشة.
  Future<void> _openGlobalSearchDialog() async {
    final String initial;
    if (_screen == AppScreen.inventory) {
      initial = ref.read(itemQueryProvider);
    } else if (_screen == AppScreen.transactions) {
      initial = ref.read(txFilterProvider).query;
    } else if (_screen == AppScreen.vouchers) {
      initial = ref.read(voucherFilterProvider).query;
    } else {
      initial = ref.read(accountFilterProvider).query;
    }
    final result = await showDialog<String>(
      context: context,
      builder: (_) => _GlobalSearchDialog(initialQuery: initial),
    );
    if (result == null || !mounted) return;
    _desktopSearchCtrl.text = result;
    _runDesktopGlobalSearch(result);
  }

  /// الشريط الجانبي الثابت لسطح المكتب (يمين الشاشة في RTL، مستلهم من الأنظمة المحاسبية العالمية بدون NavigationRail).
  Widget _desktopSidebar(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final primary = AppColors.primaryOf(context);
    final isRestaurant = ref.watch(isRestaurantActivityProvider);
    final isPharmacy = ref.watch(isPharmacyActivityProvider);
    final accountingMode = ref.watch(restaurantAccountingModeProvider);
    final simpleRestaurant = isRestaurant && !accountingMode;
    final wsMode = ref.watch(workspaceModeProvider).valueOrNull ?? 'standalone';
    final standalone = wsMode == 'standalone';
    final isOwnerAsync = ref.watch(isOwnerProvider).valueOrNull;
    final isOwner = (wsMode == 'member') ? false : (isOwnerAsync ?? true);
    final rawMe = ref.watch(currentUserProvider).valueOrNull;
    final devRole = ref.watch(deviceRoleProvider).valueOrNull?.role;
    final canManageGroup =
        ref.watch(canManageGroupProvider).valueOrNull ?? false;
    final (effectiveRole, me) = DrawerItems.resolveEffectiveIdentity(
      user: rawMe,
      deviceRole: devRole,
      isOwner: isOwner,
      canManageGroup: canManageGroup,
    );
    final st = ref.watch(settingsProvider).valueOrNull ?? const <String, String>{};
    final googleLinked = ref.watch(googleLinkedProvider).valueOrNull ?? false;
    final isLocalStandalone = isPureLocalStandaloneState(
      workspaceMode: wsMode,
      settings: st,
      googleLinked: googleLinked,
    );
    final isVisitMode = ref.watch(isVisitModeProvider);
    final allowGroupInMenu = !isLocalStandalone &&
        !isVisitMode &&
        isOwner &&
        wsMode != 'member' &&
        effectiveRole == UserRole.admin &&
        (googleLinked || wsMode == 'host' || wsMode == 'lan');
    final effectiveWsMode = isLocalStandalone
        ? 'standalone'
        : ((wsMode == 'standalone' && googleLinked) ? 'host' : wsMode);

    final allowed = DrawerItems.of(
      user: me,
      isOwner: isOwner,
      workspaceMode: effectiveWsMode,
      isRestaurant: isRestaurant,
      accountingMode: accountingMode,
      isPharmacy: isPharmacy,
    );
    final availableSet = <AppScreen>{
      if (!simpleRestaurant && me?.role != UserRole.cashier) AppScreen.dashboard,
      ...allowed,
      if (!isLocalStandalone && !standalone) AppScreen.syncOps,
    };

    const primaryOrder = <AppScreen>[
      AppScreen.dashboard,
      AppScreen.accounts,
      AppScreen.pos,
      AppScreen.inventory,
      AppScreen.transactions,
      AppScreen.purchases,
      AppScreen.suppliers,
      AppScreen.vouchers,
      AppScreen.cashboxes,
      AppScreen.warehouses,
      AppScreen.employees,
      AppScreen.reports,
    ];
    const secondaryOrder = <AppScreen>[
      AppScreen.reminders,
      AppScreen.currencies,
      AppScreen.chat,
      AppScreen.group,
      AppScreen.syncOps,
      AppScreen.backup,
      AppScreen.activity,
      AppScreen.trash,
      AppScreen.settings,
    ];

    final primaryItems = primaryOrder
        .where(
          (s) =>
              availableSet.contains(s) &&
              !(s == AppScreen.group && !allowGroupInMenu),
        )
        .toList();
    final secondaryItems = secondaryOrder
        .where(
          (s) =>
              availableSet.contains(s) &&
              !(s == AppScreen.group && !allowGroupInMenu),
        )
        .toList();

    final hasOrgIcon = (st['org.icon.b64'] ?? '').trim().isNotEmpty;
    final orgPhoto =
        hasOrgIcon ? (ref.watch(drawerPhotoProvider).valueOrNull ?? '') : '';
    final bizName = (st['businessName'] ?? st['org.name'] ?? '').trim();
    final devName = ref.watch(ownDeviceNameProvider).valueOrNull?.trim();
    final brandLabel = bizName.isNotEmpty
        ? bizName
        : (devName != null && devName.isNotEmpty ? devName : context.tr('المحاسب بلاس'));
    final canSwitchWorkspaces = googleLinked && !isLocalStandalone;
    final unreadChat = ref.watch(unreadChatProvider).valueOrNull ?? 0;
    final isMasterAdmin = !isVisitMode &&
        (effectiveRole == UserRole.admin || effectiveRole == UserRole.agent);

    final screenWidth = MediaQuery.sizeOf(context).width;
    final expandedWidth = screenWidth < 1140 ? 202.0 : 226.0;
    final sidebarWidth = _sidebarCollapsed ? 70.0 : expandedWidth;
    final activeBg = desktopSidebarActiveBg(context);
    final activeTextColor =
        ThemeData.estimateBrightnessForColor(activeBg) == Brightness.dark
            ? Colors.white
            : const Color(0xFF18181B);

    String navLabelOf(AppScreen s) => switch (s) {
          AppScreen.dashboard => context.tr('الرئيسية'),
          AppScreen.pos => context.tr('المبيعات / POS'),
          AppScreen.inventory => context.tr(isRestaurant ? 'الأصناف' : 'المخزون'),
          AppScreen.accounts => context.tr('الحسابات'),
          AppScreen.suppliers => context.tr('الموردون'),
          AppScreen.purchases => context.tr('المشتريات'),
          AppScreen.transactions => context.tr(simpleRestaurant ? context.tr('الطلبات والفواتير') : 'العمليات'),
          AppScreen.vouchers => context.tr('السندات'),
          AppScreen.cashboxes => context.tr('الصناديق والمصروفات'),
          AppScreen.warehouses => context.tr('المخازن والتحويلات'),
          AppScreen.employees => context.tr('الموظفون والرواتب'),
          AppScreen.pharmacy => context.tr('منظومة الصيدلية'),
          AppScreen.reports => context.tr('التقارير'),
          AppScreen.settings => context.tr('الإعدادات'),
          _ => context.tr(s.title),
        };

    Widget buildNavItem(AppScreen s) {
      final active = _screen == s;
      final label = navLabelOf(s);
      final iconData = (isRestaurant && s == AppScreen.inventory)
          ? (active
              ? Icons.restaurant_menu_rounded
              : Icons.restaurant_menu_outlined)
          : (active ? s.activeIcon : s.icon);
      final iconColor = active
          ? activeTextColor
          : (isDark ? AppColors.dText2 : const Color(0xFF334155));
      final badgeCount = s == AppScreen.chat ? unreadChat : 0;

      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 1.5),
        child: Tooltip(
          message: _sidebarCollapsed ? label : '',
          waitDuration: const Duration(milliseconds: 300),
          child: Material(
            key: ValueKey('desktop_nav_${s.name}'),
            color: active ? activeBg : Colors.transparent,
            borderRadius: BorderRadius.circular(11),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: () {
                Sfx.tap();
                _go(s);
              },
              hoverColor: active
                  ? activeBg
                  : primary.withValues(alpha: isDark ? 0.14 : 0.07),
              child: Container(
                height: 38,
                padding: EdgeInsets.symmetric(
                  horizontal: _sidebarCollapsed ? 0 : 12,
                ),
                alignment: _sidebarCollapsed
                    ? Alignment.center
                    : AlignmentDirectional.centerStart,
                child: _sidebarCollapsed
                    ? Badge(
                        isLabelVisible: badgeCount > 0,
                        label: Text('$badgeCount'),
                        child: Icon(iconData, size: 20, color: iconColor),
                      )
                    : Row(
                        children: [
                          Badge(
                            isLabelVisible: badgeCount > 0,
                            label: Text('$badgeCount'),
                            child: Icon(iconData, size: 19, color: iconColor),
                          ),
                          const SizedBox(width: 11),
                          Expanded(
                            child: Text(
                              label,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 13.5,
                                fontWeight:
                                    active ? FontWeight.w800 : FontWeight.w600,
                                color: active
                                    ? activeTextColor
                                    : AppColors.textOf(context),
                              ),
                            ),
                          ),
                        ],
                      ),
              ),
            ),
          ),
        ),
      );
    }

    return AnimatedContainer(
      key: const ValueKey('desktop_sidebar'),
      duration: const Duration(milliseconds: 180),
      curve: Curves.easeOutCubic,
      width: sidebarWidth,
      decoration: BoxDecoration(
        color: isDark
            ? AppColors.dSurface
            : (isRestaurant ? const Color(0xFFFFFDF9) : Colors.white),
        border: Border(
          left: BorderSide(
            color: AppColors.borderOf(context),
            width: 1,
          ),
        ),
      ),
      child: Column(
        children: [
          // ترويسة الشعار واسم المنشأة + زر طي/توسيع القائمة
          Container(
            height: 58,
            padding: EdgeInsets.symmetric(
              horizontal: _sidebarCollapsed ? 8 : 12,
            ),
            decoration: BoxDecoration(
              border: Border(
                bottom: BorderSide(
                  color: AppColors.borderOf(context),
                  width: 1,
                ),
              ),
            ),
            child: Row(
              mainAxisAlignment: _sidebarCollapsed
                  ? MainAxisAlignment.center
                  : MainAxisAlignment.spaceBetween,
              children: [
                if (!_sidebarCollapsed)
                  Expanded(
                    child: InkWell(
                      borderRadius: BorderRadius.circular(10),
                      onTap: canSwitchWorkspaces
                          ? () => showWorkspaceManagerDialog(context, ref)
                          : null,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 4),
                        child: Row(
                          children: [
                            Container(
                              width: 32,
                              height: 32,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                border: Border.all(
                                  color: primary.withValues(alpha: 0.35),
                                  width: 1.2,
                                ),
                              ),
                              child: ClipOval(
                                child: orgPhoto.isNotEmpty
                                    ? Image.file(
                                        File(orgPhoto),
                                        width: 32,
                                        height: 32,
                                        fit: BoxFit.cover,
                                        cacheWidth:
                                            crispCacheWidth(context, 32),
                                        errorBuilder: (_, __, ___) =>
                                            Image.asset(
                                          'assets/images/logo.png',
                                          width: 32,
                                          height: 32,
                                          fit: BoxFit.cover,
                                          errorBuilder: (_, __, ___) => Icon(
                                            Icons.bar_chart_rounded,
                                            size: 18,
                                            color: primary,
                                          ),
                                        ),
                                      )
                                    : Image.asset(
                                        'assets/images/logo.png',
                                        width: 32,
                                        height: 32,
                                        fit: BoxFit.cover,
                                        errorBuilder: (_, __, ___) => Icon(
                                          Icons.bar_chart_rounded,
                                          size: 18,
                                          color: primary,
                                        ),
                                      ),
                              ),
                            ),
                            const SizedBox(width: 9),
                            Expanded(
                              child: Text(
                                brandLabel,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 14,
                                  fontWeight: FontWeight.w900,
                                  color: AppColors.textOf(context),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                IconButton(
                  tooltip: _sidebarCollapsed
                      ? context.tr('توسيع القائمة الجانبية')
                      : context.tr('طي القائمة الجانبية'),
                  visualDensity: VisualDensity.compact,
                  onPressed: () =>
                      setState(() => _sidebarCollapsed = !_sidebarCollapsed),
                  icon: Icon(
                    _sidebarCollapsed
                        ? Icons.keyboard_double_arrow_left_rounded
                        : Icons.keyboard_double_arrow_right_rounded,
                    size: 19,
                    color: AppColors.text2Of(context),
                  ),
                ),
              ],
            ),
          ),
          // عناصر القائمة الرئيسية والثانوية
          const SizedBox(height: 6),
          for (final s in primaryItems) buildNavItem(s),
          if (secondaryItems.isNotEmpty)
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.only(top: 4, bottom: 6),
                child: Column(
                  children: [
                    Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 6,
                      ),
                      child: Divider(
                        height: 1,
                        color: AppColors.borderOf(context),
                      ),
                    ),
                    for (final s in secondaryItems) buildNavItem(s),
                  ],
                ),
              ),
            )
          else
            const Spacer(),
          // تذييل الشريط الجانبي: المساعد الذكي + الدعم الفني
          Container(
            padding: const EdgeInsets.fromLTRB(10, 8, 10, 10),
            decoration: BoxDecoration(
              border: Border(
                top: BorderSide(
                  color: AppColors.borderOf(context),
                  width: 1,
                ),
              ),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (isMasterAdmin && !_sidebarCollapsed)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Material(
                      color: isDark
                          ? const Color(0xFF064E3B).withValues(alpha: 0.35)
                          : const Color(0xFFECFDF5),
                      borderRadius: BorderRadius.circular(10),
                      child: InkWell(
                        borderRadius: BorderRadius.circular(10),
                        onTap: () => openGeminiAssistantSheet(context, ref),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 8,
                          ),
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(
                              color: isDark
                                  ? const Color(0xFF10B981).withValues(alpha: 0.4)
                                  : const Color(0xFFA7F3D0),
                            ),
                          ),
                          child: Row(
                            children: [
                              Icon(
                                Icons.smart_toy_rounded,
                                size: 17,
                                color: AppColors.greenOf(context),
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  context.tr('المساعد الذكي'),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w800,
                                    color: AppColors.greenOf(context),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                Tooltip(
                  message: _sidebarCollapsed ? context.tr('الدعم الفني') : '',
                  child: Material(
                    color: AppColors.surface2Of(context),
                    borderRadius: BorderRadius.circular(10),
                    child: InkWell(
                      borderRadius: BorderRadius.circular(10),
                      onTap: () => Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) => const SupportChatScreen(),
                        ),
                      ),
                      child: Container(
                        height: 38,
                        padding: EdgeInsets.symmetric(
                          horizontal: _sidebarCollapsed ? 0 : 12,
                        ),
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(
                            color: AppColors.borderOf(context),
                          ),
                        ),
                        alignment: Alignment.center,
                        child: _sidebarCollapsed
                            ? Icon(
                                Icons.support_agent_rounded,
                                size: 18,
                                color: AppColors.greenOf(context),
                              )
                            : Row(
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: [
                                  Icon(
                                    Icons.support_agent_rounded,
                                    size: 17,
                                    color: AppColors.greenOf(context),
                                  ),
                                  const SizedBox(width: 8),
                                  Text(
                                    context.tr('الدعم الفني'),
                                    style: TextStyle(
                                      fontSize: 12.5,
                                      fontWeight: FontWeight.w800,
                                      color: AppColors.textOf(context),
                                    ),
                                  ),
                                ],
                              ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// شريط الأدوات العلوي لسطح المكتب (Photo 5 Header Bar):
  /// ترحيب واسم المستخدم + شريط البحث العام + التاريخ + زر إجراء سريع + مزامنة + جرس + تبديل السمة + خيارات.
  Widget _desktopTopBar(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final primary = AppColors.primaryOf(context);
    final isRestaurant = ref.watch(isRestaurantActivityProvider);
    final isPharmacy = ref.watch(isPharmacyActivityProvider);
    final accountingMode = ref.watch(restaurantAccountingModeProvider);
    final wsMode = ref.watch(workspaceModeProvider).valueOrNull ?? 'standalone';
    final isOwnerAsync = ref.watch(isOwnerProvider).valueOrNull;
    final isOwner = (wsMode == 'member') ? false : (isOwnerAsync ?? true);
    final rawMe = ref.watch(currentUserProvider).valueOrNull;
    final devRole = ref.watch(deviceRoleProvider).valueOrNull?.role;
    final canManageGroup =
        ref.watch(canManageGroupProvider).valueOrNull ?? false;
    final (effectiveRole, me) = DrawerItems.resolveEffectiveIdentity(
      user: rawMe,
      deviceRole: devRole,
      isOwner: isOwner,
      canManageGroup: canManageGroup,
    );
    final st = ref.watch(settingsProvider).valueOrNull ?? const <String, String>{};
    final googleLinked = ref.watch(googleLinkedProvider).valueOrNull ?? false;
    final isLocalStandalone = isPureLocalStandaloneState(
      workspaceMode: wsMode,
      settings: st,
      googleLinked: googleLinked,
    );
    final isVisitMode = ref.watch(isVisitModeProvider);
    final allowGroupInMenu = !isLocalStandalone &&
        !isVisitMode &&
        isOwner &&
        wsMode != 'member' &&
        effectiveRole == UserRole.admin &&
        (googleLinked || wsMode == 'host' || wsMode == 'lan');
    final effectiveWsMode = isLocalStandalone
        ? 'standalone'
        : ((wsMode == 'standalone' && googleLinked) ? 'host' : wsMode);

    final allowed = DrawerItems.of(
      user: me,
      isOwner: isOwner,
      workspaceMode: effectiveWsMode,
      isRestaurant: isRestaurant,
      accountingMode: accountingMode,
      isPharmacy: isPharmacy,
    );
    final systemMenuScreens = DrawerItems.systemMenuScreens(
      allowed: allowed,
      allowGroup: allowGroupInMenu,
    );

    final allowShiftSwitch =
        (ref.watch(subscriptionProvider).valueOrNull?.isSubscribed == true);
    final canAddTx = me == null || me.can('add_tx');
    final canToggleAccounting =
        wsMode == 'standalone' || isOwner || me?.role == UserRole.admin;
    final ownerName = ref.watch(ownerDisplayNameProvider).valueOrNull?.trim() ?? '';
    final devName = ref.watch(ownDeviceNameProvider).valueOrNull?.trim() ?? '';
    final activeUserLabel = (me?.name ?? '').trim().isNotEmpty
        ? me!.name.trim()
        : (ownerName.isNotEmpty
            ? ownerName
            : (devName.isNotEmpty ? devName : context.tr('المدير')));
    final activeFg = isRestaurant
        ? (isDark ? const Color(0xFFFBBF24) : kRestaurantPrimaryDark)
        : primary;
    final themeMode = ref.watch(themeModeProvider);

    return Material(
      key: const ValueKey('desktop_top_bar'),
      color: isDark
          ? AppColors.dSurface
          : (isRestaurant ? const Color(0xFFFFFDF9) : Colors.white),
      elevation: 0,
      child: Container(
        height: 58,
        padding: const EdgeInsets.symmetric(horizontal: 14),
        decoration: BoxDecoration(
          border: Border(
            bottom: BorderSide(
              color: AppColors.borderOf(context),
              width: 1,
            ),
          ),
        ),
        child: LayoutBuilder(
          builder: (context, constraints) {
            final avail = constraints.maxWidth;
            final showDate = avail >= 820;
            return Row(
              children: [
                // الترحيب والمستخدم النشط (قابل للنقر لتبديل المستخدم/الوردية عند توفر الاشتراك والوضع السحابي)
                InkWell(
                  borderRadius: BorderRadius.circular(10),
                  onTap: allowShiftSwitch
                      ? () => openUsersSwitcherSheet(context, ref)
                      : null,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 4,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          width: 34,
                          height: 34,
                          decoration: BoxDecoration(
                            color: desktopSidebarActiveBg(context),
                            shape: BoxShape.circle,
                          ),
                          alignment: Alignment.center,
                          child: const Icon(
                            Icons.person_rounded,
                            size: 18,
                            color: Colors.white,
                          ),
                        ),
                        const SizedBox(width: 9),
                        ConstrainedBox(
                          constraints: BoxConstraints(
                            maxWidth: avail < 840 ? 120 : 170,
                          ),
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                context.tr('أهلاً وسهلاً بك'),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w600,
                                  color: AppColors.text3Of(context),
                                  height: 1.1,
                                ),
                              ),
                              Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Flexible(
                                    child: Text(
                                      activeUserLabel,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 13,
                                        fontWeight: FontWeight.w900,
                                        color: AppColors.textOf(context),
                                        height: 1.2,
                                      ),
                                    ),
                                  ),
                                  if (allowShiftSwitch) ...[
                                    const SizedBox(width: 2),
                                    Icon(
                                      Icons.keyboard_arrow_down_rounded,
                                      size: 16,
                                      color: AppColors.text3Of(context),
                                    ),
                                  ],
                                ],
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                // مربع البحث العام المركزي
                Expanded(
                  child: Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 420),
                      child: SizedBox(
                        height: 38,
                        child: TextField(
                          controller: _desktopSearchCtrl,
                          textInputAction: TextInputAction.search,
                          onSubmitted: _runDesktopGlobalSearch,
                          onChanged: (v) {
                            if (v.trim().isEmpty) {
                              _runDesktopGlobalSearch('');
                            }
                            setState(() {});
                          },
                          style: TextStyle(
                            fontSize: 12.5,
                            color: AppColors.textOf(context),
                          ),
                          decoration: InputDecoration(
                            hintText:
                                context.tr('البحث في الحسابات والعمليات والمنتجات...'),
                            hintStyle: TextStyle(
                              fontSize: 12,
                              color: AppColors.text3Of(context),
                            ),
                            filled: true,
                            fillColor: AppColors.surface2Of(context),
                            isDense: true,
                            contentPadding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 8,
                            ),
                            prefixIcon: Icon(
                              Icons.search_rounded,
                              size: 18,
                              color: AppColors.text3Of(context),
                            ),
                            prefixIconConstraints: const BoxConstraints(
                              minWidth: 34,
                              minHeight: 34,
                            ),
                            suffixIcon: _desktopSearchCtrl.text.isNotEmpty
                                ? IconButton(
                                    tooltip: context.tr('مسح'),
                                    icon: const Icon(Icons.close, size: 15),
                                    onPressed: () {
                                      _desktopSearchCtrl.clear();
                                      _runDesktopGlobalSearch('');
                                      setState(() {});
                                    },
                                  )
                                : null,
                            border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(10),
                              borderSide: BorderSide(
                                color: AppColors.borderOf(context),
                              ),
                            ),
                            enabledBorder: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(10),
                              borderSide: BorderSide(
                                color: AppColors.borderOf(context),
                              ),
                            ),
                            focusedBorder: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(10),
                              borderSide: BorderSide(
                                color: primary,
                                width: 1.3,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                if (showDate) ...[
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 6,
                    ),
                    decoration: BoxDecoration(
                      color: AppColors.surface2Of(context),
                      borderRadius: BorderRadius.circular(9),
                      border: Border.all(color: AppColors.borderOf(context)),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.calendar_today_outlined,
                          size: 14,
                          color: primary,
                        ),
                        const SizedBox(width: 6),
                        Text(
                          Fmt.date(DateTime.now()),
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                            color: AppColors.text2Of(context),
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                ],
                if (canAddTx && _screen != AppScreen.pos) ...[
                  Tooltip(
                    message: context.tr('إجراء سريع'),
                    child: FilledButton.icon(
                      style: FilledButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 8,
                        ),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10),
                        ),
                      ),
                      onPressed: _quickActionSheet,
                      icon: const Icon(Icons.add_rounded, size: 17),
                      label: Text(
                        context.tr('عملية'),
                        style: const TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                ],
                if (isLocalStandalone)
                  _appBarSquircleAction(
                    tooltip: context.tr('محفوظ محلياً على هذا الجهاز'),
                    bg: isDark
                        ? const Color(0xFF064E3B)
                        : const Color(0xFFECFDF5),
                    fg: isDark
                        ? const Color(0xFF34D399)
                        : const Color(0xFF059669),
                    border: Border.all(
                      color: isDark
                          ? const Color(0xFF059669)
                          : const Color(0xFFA7F3D0),
                      width: 1.1,
                    ),
                    icon: Icon(
                      Icons.save_outlined,
                      size: 18,
                      color: isDark
                          ? const Color(0xFF34D399)
                          : const Color(0xFF059669),
                    ),
                    onTap: () => showSnack(
                      context,
                      context.tr('💾 وضع العمل المحلي المستقل — جميع عملياتك محفوظة محلياً بأمان على هذا الجهاز.'),
                    ),
                  )
                else
                  const SyncArrowsIndicator(),
                Consumer(
                  builder: (ctx, rref, _) {
                    final unreadLocal =
                        rref.watch(unreadCountProvider).valueOrNull ?? 0;
                    return ValueListenableBuilder<int>(
                      valueListenable: CloudControlService
                          .instance.unreadAlertCountNotifier,
                      builder: (ctx, unreadCloud, _) {
                        final unread = unreadLocal + unreadCloud;
                        return Tooltip(
                          message: context.tr('الإشعارات'),
                          child: InkResponse(
                            onTap: () => openNotifications(
                              context,
                              ref,
                              onOpenEntity: openNotificationEntity,
                            ),
                            radius: 19,
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 7,
                                vertical: 6,
                              ),
                              child: Badge(
                                isLabelVisible: unread > 0,
                                offset: const Offset(-4, -3),
                                label: Text(
                                  '$unread',
                                  style: const TextStyle(
                                    fontSize: 10,
                                    fontWeight: FontWeight.w900,
                                    color: Colors.white,
                                  ),
                                ),
                                backgroundColor: const Color(0xFFDC2626),
                                child: GoldenBellIcon(
                                  size: 21,
                                  showSparkle: false,
                                  hasUnread: unread > 0,
                                ),
                              ),
                            ),
                          ),
                        );
                      },
                    );
                  },
                ),
                Tooltip(
                  message: themeMode == ThemeMode.dark
                      ? context.tr('الوضع الفاتح')
                      : context.tr('الوضع الداكن'),
                  child: IconButton(
                    visualDensity: VisualDensity.compact,
                    onPressed: () {
                      final next = themeMode == ThemeMode.dark
                          ? ThemeMode.light
                          : ThemeMode.dark;
                      saveAppThemeMode(ref, next);
                    },
                    icon: Icon(
                      themeMode == ThemeMode.dark
                          ? Icons.light_mode_outlined
                          : Icons.dark_mode_outlined,
                      size: 19,
                      color: AppColors.text2Of(context),
                    ),
                  ),
                ),
                PopupMenuButton<String>(
                  tooltip: context.tr('خيارات إضافية'),
                  icon: Container(
                    width: 34,
                    height: 34,
                    decoration: BoxDecoration(
                      color: isDark
                          ? AppColors.dSurface2
                          : const Color(0xFFF1F5F9),
                      borderRadius: BorderRadius.circular(9),
                    ),
                    child: Icon(
                      Icons.more_vert_rounded,
                      size: 18,
                      color: AppColors.textOf(context),
                    ),
                  ),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14),
                  ),
                  onSelected: (val) async {
                    if (val == 'refresh') {
                      bump(ref);
                      _refreshSync();
                      if (!isLocalStandalone) {
                        try {
                          ref.read(syncEngineProvider).forceSyncNow();
                        } catch (e) {
                          debugPrint('HomeShell refresh sync error: $e');
                        }
                      }
                      _checkForAppUpdate();
                    } else if (val == 'search') {
                      await _openGlobalSearchDialog();
                    } else if (val == 'profile') {
                      showAccountProfileDialog(context, ref);
                    } else if (val == 'users_switch') {
                      await openUsersSwitcherSheet(context, ref);

                    } else if (val == 'toggle_accounting') {
                      await _toggleRestaurantAccountingMode();
                    } else if (val.startsWith('screen:')) {
                      final name = val.substring('screen:'.length);
                      for (final s in systemMenuScreens) {
                        if (s.name == name) {
                          _go(s);
                          break;
                        }
                      }
                    }
                  },
                  itemBuilder: (c) => [
                    PopupMenuItem<String>(
                      key: const ValueKey('desktop_more_menu_search_item'),
                      value: 'search',
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.search_rounded,
                            size: 19,
                            color: activeFg,
                          ),
                          const SizedBox(width: 10),
                          Flexible(
                            child: Text(
                              context.tr('بحث'),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const PopupMenuDivider(),
                    if (isRestaurant && canToggleAccounting)
                      PopupMenuItem<String>(
                        value: 'toggle_accounting',
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              accountingMode
                                  ? Icons.visibility_off_outlined
                                  : Icons.account_balance_wallet_outlined,
                              size: 19,
                              color: activeFg,
                            ),
                            const SizedBox(width: 10),
                            Flexible(
                              child: Text(
                                accountingMode
                                    ? context.tr('إخفاء وضع المحاسبة')
                                    : context.tr('تفعيل وضع المحاسبة'),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ],
                        ),
                      ),
                    if (allowShiftSwitch)
                    PopupMenuItem<String>(
                      value: 'users_switch',
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(
                            Icons.switch_account_outlined,
                            size: 19,
                            color: Color(0xFF0284C7),
                          ),
                          const SizedBox(width: 10),
                          Flexible(
                            child: Text(
                              context.tr('المستخدمون والورديات'),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (systemMenuScreens.isNotEmpty) const PopupMenuDivider(),
                    for (final s in systemMenuScreens)
                      PopupMenuItem<String>(
                        value: 'screen:${s.name}',
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              _screen == s ? s.activeIcon : s.icon,
                              size: 19,
                              color: _screen == s
                                  ? activeFg
                                  : AppColors.text2Of(c),
                            ),
                            const SizedBox(width: 10),
                            Flexible(
                              child: Text(
                                context.tr(s.title),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontWeight: _screen == s
                                      ? FontWeight.w800
                                      : FontWeight.w600,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    const PopupMenuDivider(),
                    PopupMenuItem<String>(
                      value: 'profile',
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(Icons.person_outline_rounded, size: 19),
                          const SizedBox(width: 10),
                          Text(context.tr('الملف الشخصي والمنشأة')),
                        ],
                      ),
                    ),
                    PopupMenuItem<String>(
                      value: 'refresh',
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(
                            Icons.refresh_rounded,
                            size: 19,
                            color: Color(0xFF16A34A),
                          ),
                          const SizedBox(width: 10),
                          Flexible(
                            child: Text(
                              context.tr('تحديث والتحقق من الإصدار'),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  /// شريط الحالة السفلي الهادئ لسطح المكتب (مستلهم من أسفل الصورة 5).
  Widget _desktopStatusBar(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final wsMode = ref.watch(workspaceModeProvider).valueOrNull ?? 'standalone';
    final googleLinked = ref.watch(googleLinkedProvider).valueOrNull ?? false;
    final st = ref.watch(settingsProvider).valueOrNull ?? const <String, String>{};
    final isLocalStandalone = isPureLocalStandaloneState(
      workspaceMode: wsMode,
      settings: st,
      googleLinked: googleLinked,
    );
    final devs = ref.watch(deviceSyncStatusProvider).valueOrNull ?? const [];
    final waitingCount = devs.where((d) => !d.fullySynced).length;

    final (statusColor, statusText) = isLocalStandalone
        ? (AppColors.greenOf(context), context.tr('القاعدة المحلية نشطة وجاهزة للعمل'))
        : (waitingCount > 0
            ? (AppColors.accentOf(context),
                context.tr('جارٍ مزامنة التغييرات ($waitingCount جهاز بانتظار المزامنة)', 'Syncing changes ($waitingCount device(s) waiting)'))
            : (AppColors.greenOf(context), context.tr('متصل وجاهز للعمل')));

    return Container(
      key: const ValueKey('desktop_status_bar'),
      height: 30,
      padding: const EdgeInsets.symmetric(horizontal: 14),
      decoration: BoxDecoration(
        color: isDark ? AppColors.dSurface : Colors.white,
        border: Border(
          top: BorderSide(
            color: AppColors.borderOf(context),
            width: 1,
          ),
        ),
      ),
      child: Row(
        children: [
          Container(
            width: 9,
            height: 9,
            decoration: BoxDecoration(
              color: statusColor,
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: 7),
          Flexible(
            child: Text(
              statusText,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w700,
                color: AppColors.text2Of(context),
              ),
            ),
          ),
          const Spacer(),
          Text(
            appVersionLabel,
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w700,
              color: AppColors.text3Of(context),
            ),
          ),
          Container(
            width: 1,
            height: 12,
            margin: const EdgeInsets.symmetric(horizontal: 10),
            color: AppColors.borderOf(context),
          ),
          Text(
            Fmt.date(DateTime.now()),
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w600,
              color: AppColors.text3Of(context),
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ],
      ),
    );
  }

  Widget _desktopBodyFrame(Widget child) {
    if (_screen == AppScreen.pos) return child;
    return Align(
      alignment: Alignment.topCenter,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 1520),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
          child: child,
        ),
      ),
    );
  }

  Widget _appBarSquircleAction({
    required Widget icon,
    required String tooltip,
    required VoidCallback onTap,
    required Color bg,
    required Color fg,
    Border? border,
  }) =>
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 8),
        child: Tooltip(
          message: tooltip,
          child: Container(
            decoration: BoxDecoration(
              color: bg,
              borderRadius: BorderRadius.circular(12),
              border: border,
            ),
            child: Material(
              color: Colors.transparent,
              borderRadius: BorderRadius.circular(12),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: onTap,
                child: SizedBox(
                  width: 38,
                  height: 38,
                  child: Center(child: icon),
                ),
              ),
            ),
          ),
        ),
      );


  @override
  Widget build(BuildContext context) {
    ref.watch(appLocaleProvider);
    ref.watch(hideBalancesProvider);
    final isPharmacy = ref.watch(isPharmacyActivityProvider);
    ref.listen<bool>(isPharmacyActivityProvider, (prev, next) {
      if (!mounted) return;
      if (next && _screen != AppScreen.pharmacy) {
        _screenHistory
          ..clear()
          ..add(AppScreen.pharmacy);
        setState(() => _screen = AppScreen.pharmacy);
      } else if (!next && _screen == AppScreen.pharmacy) {
        _screenHistory.clear();
        setState(() => _screen = AppScreen.dashboard);
        unawaited(_applyStartupRouting());
      }
    });
    ref.listen<bool>(restaurantAccountingModeProvider, (prev, next) {
      if (!mounted) return;
      if (ref.read(isPharmacyActivityProvider)) return;
      final isRest = ref.read(isRestaurantActivityProvider);
      if (isRest && !next) {
        ref.read(navAppModeProvider.notifier).setMode(NavAppMode.pos);
        const accountingOnly = <AppScreen>{
          AppScreen.dashboard,
          AppScreen.accounts,
          AppScreen.suppliers,
          AppScreen.purchases,
          AppScreen.vouchers,
          AppScreen.currencies,
        };
        if (accountingOnly.contains(_screen)) {
          setState(() => _screen = AppScreen.pos);
        }
      }
    });
    final desktop = isDesktopLayout(context);

    return ValueListenableBuilder<bool>(
      valueListenable: CloudControlService.instance.isFrozenNotifier,
      builder: (ctx, frozen, _) {
        if (frozen) {
          return const FrozenAccountBarrier();
        }
        return ValueListenableBuilder<bool>(
          valueListenable: CloudControlService.instance.forceUpdateNotifier,
          builder: (ctx, forceUpdate, _) {
            if (forceUpdate) {
              return const ForceUpdateBarrier();
            }
            return ValueListenableBuilder<bool>(
              valueListenable:
                  CloudControlService.instance.maintenanceActiveNotifier,
              builder: (ctx, inMaintenance, _) {
                if (inMaintenance) {
                  return const MaintenanceModeBarrier();
                }
                if (isPharmacy) {
                  return PopScope(
                    canPop: false,
                    onPopInvokedWithResult: (didPop, _) => _handleRootPop(didPop),
                    child: Scaffold(
                      key: _scaffoldKey,
                      body: Column(
                        children: [
                          Consumer(
                            builder: (ctx, rref, _) {
                              final wsMode =
                                  rref.watch(workspaceModeProvider).valueOrNull ??
                                      'standalone';
                              final st = rref.watch(settingsProvider).valueOrNull ??
                                  const {};
                              final hasGoogleAuth =
                                  rref.watch(googleLinkedProvider).valueOrNull ??
                                      false;
                              final isLocalStandalone = isPureLocalStandaloneState(
                                workspaceMode: wsMode,
                                settings: st,
                                googleLinked: hasGoogleAuth,
                              );
                              if (isLocalStandalone) return const SizedBox.shrink();
                              return const TrialCountdownBanner();
                            },
                          ),
                          const _VisitModeBanner(),
                          Expanded(child: _buildPharmacyScreen()),
                        ],
                      ),
                    ),
                  );
                }
                return PopScope(
                  canPop: false,
                  onPopInvokedWithResult: (didPop, _) => _handleRootPop(didPop),
                  child: Scaffold(
                    key: _scaffoldKey,
        appBar: (desktop || _screen == AppScreen.pos)
            ? null
            : AppBar(
          leading: Builder(
            builder: (ctx) {
              final isDark = Theme.of(ctx).brightness == Brightness.dark;
              return Padding(
                padding: const EdgeInsets.all(8),
                child: Material(
                  color: isDark ? const Color(0xFF1E293B) : const Color(0xFFF1F5F9),
                  borderRadius: BorderRadius.circular(12),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: () => Scaffold.of(ctx).openDrawer(),
                    child: Icon(
                      Icons.menu,
                      size: 20,
                      color: AppColors.textOf(ctx),
                    ),
                  ),
                ),
              );
            },
          ),
          title: Consumer(
            builder: (ctx, rref, _) {
              final st = rref.watch(settingsProvider).valueOrNull ?? const {};
              final hasOrgIcon = (st['org.icon.b64'] ?? '').trim().isNotEmpty;
              final orgPhoto = hasOrgIcon
                  ? (rref.watch(drawerPhotoProvider).valueOrNull ?? '')
                  : '';
              Widget titleText;
              if (_screen != AppScreen.dashboard) {
                titleText = Text(context.tr(_screen.title), overflow: TextOverflow.ellipsis);
              } else {
                final bizName =
                    (st['businessName'] ?? st['org.name'] ?? '').trim();
                final devName =
                    rref.watch(ownDeviceNameProvider).valueOrNull?.trim();
                if (bizName.isNotEmpty) {
                  titleText = Text(bizName, overflow: TextOverflow.ellipsis);
                } else if (devName != null && devName.isNotEmpty) {
                  titleText = Text(devName, overflow: TextOverflow.ellipsis);
                } else {
                  titleText = Text(context.tr('المحاسب'));
                }
              }
              final defaultAppLogo = Image.asset(
                'assets/images/logo.png',
                width: 28,
                height: 28,
                fit: BoxFit.cover,
                errorBuilder: (_, __, ___) => const Icon(
                  Icons.business_rounded,
                  size: 16,
                  color: Color(0xFF1E293B),
                ),
              );
              final googleLinkedForTitle =
                  rref.watch(googleLinkedProvider).valueOrNull ?? false;
              final wsModeForTitle =
                  rref.watch(workspaceModeProvider).valueOrNull ?? 'standalone';
              final isLocalForTitle = isPureLocalStandaloneState(
                workspaceMode: wsModeForTitle,
                settings: st,
                googleLinked: googleLinkedForTitle,
              );
              final canSwitchWorkspaces =
                  googleLinkedForTitle && !isLocalForTitle;
              return InkWell(
                borderRadius: BorderRadius.circular(10),
                onTap: canSwitchWorkspaces
                    ? () => showWorkspaceManagerDialog(ctx, rref)
                    : null,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 28,
                      height: 28,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        border: Border.all(
                          color:
                              AppColors.primaryOf(ctx).withValues(alpha: .35),
                          width: 1.2,
                        ),
                      ),
                      child: ClipOval(
                        child: orgPhoto.isNotEmpty
                            ? Image.file(
                                File(orgPhoto),
                                width: 28,
                                height: 28,
                                fit: BoxFit.cover,
                                cacheWidth: crispCacheWidth(context, 28),
                                filterQuality: FilterQuality.high,
                                errorBuilder: (_, __, ___) => defaultAppLogo,
                              )
                            : defaultAppLogo,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Flexible(child: titleText),
                  ],
                ),
              );
            },
          ),
          actions: [
            Consumer(
              builder: (ctx, rref, _) {
                final wsMode =
                    rref.watch(workspaceModeProvider).valueOrNull ??
                        'standalone';
                final st =
                    rref.watch(settingsProvider).valueOrNull ?? const {};
                final hasGoogleAuth =
                    rref.watch(googleLinkedProvider).valueOrNull ?? false;
                final isLocalStandalone = isPureLocalStandaloneState(
                  workspaceMode: wsMode,
                  settings: st,
                  googleLinked: hasGoogleAuth,
                );
                if (isLocalStandalone) {
                  final isDark = Theme.of(ctx).brightness == Brightness.dark;
                  return _appBarSquircleAction(
                    tooltip: context.tr('محفوظ محلياً على هذا الجهاز'),
                    bg: isDark
                        ? const Color(0xFF064E3B)
                        : const Color(0xFFECFDF5),
                    fg: isDark
                        ? const Color(0xFF34D399)
                        : const Color(0xFF059669),
                    border: Border.all(
                      color: isDark
                          ? const Color(0xFF059669)
                          : const Color(0xFFA7F3D0),
                      width: 1.1,
                    ),
                    icon: Icon(
                      Icons.save_outlined,
                      size: 20,
                      color: isDark
                          ? const Color(0xFF34D399)
                          : const Color(0xFF059669),
                    ),
                    onTap: () => showSnack(
                      ctx,
                      context.tr('💾 وضع العمل المحلي المستقل — جميع عملياتك محفوظة محلياً بأمان على هذا الجهاز.'),
                    ),
                  );
                }
                return const SyncArrowsIndicator();
              },
            ),
            // رمز الإشعارات 🔔 (حر وبارز بدون إطار مربع أو خلفية باهتة)
            Consumer(
              builder: (ctx, rref, _) {
                final unreadLocal =
                    rref.watch(unreadCountProvider).valueOrNull ?? 0;
                return ValueListenableBuilder<int>(
                  valueListenable:
                      CloudControlService.instance.unreadAlertCountNotifier,
                  builder: (ctx, unreadCloud, _) {
                    final unread = unreadLocal + unreadCloud;
                    return Tooltip(
                      message: context.tr('الإشعارات'),
                      child: InkResponse(
                        onTap: () => openNotifications(
                          context,
                          ref,
                          onOpenEntity: openNotificationEntity,
                        ),
                        radius: 22,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 8,
                          ),
                          child: Badge(
                            isLabelVisible: unread > 0,
                            offset: const Offset(-4, -3),
                            label: Text(
                              '$unread',
                              style: const TextStyle(
                                fontSize: 10,
                                fontWeight: FontWeight.w900,
                                color: Colors.white,
                              ),
                            ),
                            backgroundColor: const Color(0xFFDC2626),
                            child: GoldenBellIcon(
                              size: 25,
                              showSparkle: false,
                              hasUnread: unread > 0,
                            ),
                          ),
                        ),
                      ),
                    );
                  },
                );
              },
            ),
            // قائمة الخيارات الإضافية (⋮) في الزاوية (تم نقل خيار إخفاء الأرصدة لجانب الرصيد في الرئيسية)
            Padding(
              padding: const EdgeInsetsDirectional.only(end: 6),
              child: Consumer(
                builder: (ctx, rref, _) {
                  final isDark = Theme.of(ctx).brightness == Brightness.dark;
                  final stMenu =
                      rref.watch(settingsProvider).valueOrNull ?? const {};
                  final isRestaurant = rref.watch(isRestaurantActivityProvider);
                  final isPharmacy = rref.watch(isPharmacyActivityProvider);
                  final accountingMode = rref.watch(restaurantAccountingModeProvider);
                  final wsMode =
                      rref.watch(workspaceModeProvider).valueOrNull ?? 'standalone';
                  final isOwnerAsync = rref.watch(isOwnerProvider).valueOrNull;
                  final isOwner =
                      (wsMode == 'member') ? false : (isOwnerAsync ?? true);
                  final rawMe = rref.watch(currentUserProvider).valueOrNull;
                  final devRole = rref.watch(deviceRoleProvider).valueOrNull?.role;
                  final canManageGroup =
                      rref.watch(canManageGroupProvider).valueOrNull ?? false;
                  final (effectiveRole, me) =
                      DrawerItems.resolveEffectiveIdentity(
                    user: rawMe,
                    deviceRole: devRole,
                    isOwner: isOwner,
                    canManageGroup: canManageGroup,
                  );
                  final googleLinked =
                      rref.watch(googleLinkedProvider).valueOrNull ?? false;
                  final isLocalStandalone = isPureLocalStandaloneState(
                    workspaceMode: wsMode,
                    settings: stMenu,
                    googleLinked: googleLinked,
                  );
                  final allowShiftSwitch =
                      (rref.watch(subscriptionProvider).valueOrNull?.isSubscribed == true);
                  final isVisitMenu = rref.watch(isVisitModeProvider);
                  final allowGroupInMenu = !isLocalStandalone &&
                      !isVisitMenu &&
                      isOwner &&
                      wsMode != 'member' &&
                      effectiveRole == UserRole.admin &&
                      (googleLinked || wsMode == 'host' || wsMode == 'lan');
                  final effectiveWsMode = isLocalStandalone
                      ? 'standalone'
                      : ((wsMode == 'standalone' && googleLinked) ? 'host' : wsMode);
                  final allowed = DrawerItems.of(
                    user: me,
                    isOwner: isOwner,
                    workspaceMode: effectiveWsMode,
                    isRestaurant: isRestaurant,
                    accountingMode: accountingMode,
                    isPharmacy: isPharmacy,
                  );
                  final systemMenuScreens = DrawerItems.systemMenuScreens(
                    allowed: allowed,
                    allowGroup: allowGroupInMenu,
                  );
                  final canToggleAccounting = wsMode == 'standalone' ||
                      isOwner ||
                      me?.role == UserRole.admin;

                  return PopupMenuButton<String>(
                    key: const ValueKey('home_more_menu_btn'),
                    tooltip: context.tr('خيارات إضافية'),
                    icon: Container(
                      width: 38,
                      height: 38,
                      decoration: BoxDecoration(
                        color: isDark
                            ? AppColors.dSurface2
                            : const Color(0xFFF1F5F9),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Icon(
                        Icons.more_vert_rounded,
                        size: 20,
                        color: AppColors.textOf(ctx),
                      ),
                    ),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                    onSelected: (val) async {
                      if (val == 'refresh') {
                        bump(ref);
                        _refreshSync();
                        if (!isLocalStandalone) {
                          try {
                            ref.read(syncEngineProvider).forceSyncNow();
                          } catch (e) {
                            debugPrint('HomeShell refresh sync error: $e');
                          }
                        }
                        _checkForAppUpdate();
                      } else if (val == 'search') {
                        await _openGlobalSearchDialog();
                      } else if (val == 'users_switch') {
                        await openUsersSwitcherSheet(context, ref);
                      } else if (val == 'toggle_accounting') {
                        await _toggleRestaurantAccountingMode();
                      } else if (val.startsWith('screen:')) {
                        final name = val.substring('screen:'.length);
                        for (final s in systemMenuScreens) {
                          if (s.name == name) {
                            _go(s);
                            break;
                          }
                        }
                      }
                    },
                    itemBuilder: (c) => [
                      PopupMenuItem<String>(
                        key: const ValueKey('home_more_menu_search_item'),
                        value: 'search',
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.search_rounded,
                              size: 19,
                              color: AppColors.primaryOf(c),
                            ),
                            const SizedBox(width: 10),
                            Flexible(
                              child: Text(
                                context.tr('بحث'),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const PopupMenuDivider(),
                      if (isRestaurant && canToggleAccounting)
                        PopupMenuItem<String>(
                          value: 'toggle_accounting',
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                accountingMode
                                    ? Icons.visibility_off_outlined
                                    : Icons.account_balance_wallet_outlined,
                                size: 19,
                                color: AppColors.primaryOf(c),
                              ),
                              const SizedBox(width: 10),
                              Flexible(
                                child: Text(
                                  accountingMode
                                      ? context.tr('إخفاء وضع المحاسبة')
                                      : context.tr('تفعيل وضع المحاسبة'),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            ],
                          ),
                        ),
                      if (allowShiftSwitch)
                        PopupMenuItem<String>(
                          value: 'users_switch',
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(
                              Icons.switch_account_outlined,
                              size: 19,
                              color: Color(0xFF0284C7),
                            ),
                            const SizedBox(width: 10),
                            Flexible(
                              child: Text(
                                context.tr('المستخدمون والورديات'),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ],
                        ),
                      ),
                      if (systemMenuScreens.isNotEmpty) const PopupMenuDivider(),
                      for (final s in systemMenuScreens)
                        PopupMenuItem<String>(
                          value: 'screen:${s.name}',
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                _screen == s ? s.activeIcon : s.icon,
                                size: 19,
                                color: _screen == s
                                    ? AppColors.primaryOf(c)
                                    : AppColors.text2Of(c),
                              ),
                              const SizedBox(width: 10),
                              Flexible(
                                child: Text(
                                  context.tr(s.title),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontWeight: _screen == s
                                        ? FontWeight.w800
                                        : FontWeight.w600,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      const PopupMenuDivider(),
                      PopupMenuItem<String>(
                        value: 'refresh',
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(Icons.refresh_rounded, size: 19, color: Color(0xFF16A34A)),
                            const SizedBox(width: 10),
                            Flexible(
                              child: Text(
                                context.tr('تحديث والتحقق من الإصدار'),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  );
                },
              ),
            ),
          ],
        ),
        drawer: desktop ? null : _Drawer(current: _screen, onSelect: _go),
        // سطح المكتب (>900dp): قائمة جانبية مؤسسية ثابتة + شريط علوي + جسم الصفحة + شريط حالة سفلي.
        body: desktop
            ? Row(
                children: [
                  _desktopSidebar(context),
                  Expanded(
                    child: Column(
                      children: [
                        _desktopTopBar(context),
                        Consumer(
                          builder: (ctx, rref, _) {
                            final wsMode =
                                rref.watch(workspaceModeProvider).valueOrNull ??
                                    'standalone';
                            final st = rref.watch(settingsProvider).valueOrNull ??
                                const {};
                            final hasGoogleAuth =
                                rref.watch(googleLinkedProvider).valueOrNull ??
                                    false;
                            final isLocalStandalone = isPureLocalStandaloneState(
                              workspaceMode: wsMode,
                              settings: st,
                              googleLinked: hasGoogleAuth,
                            );
                            if (isLocalStandalone) {
                              return const SizedBox.shrink();
                            }
                            return const TrialCountdownBanner();
                          },
                        ),
                        const _VisitModeBanner(),
                        if (_screen != AppScreen.inventory)
                          const ItemConflictBanner(),
                        Expanded(
                          child: _desktopBodyFrame(_body()),
                        ),
                        _desktopStatusBar(context),
                      ],
                    ),
                  ),
                ],
              )
            : Column(
                children: [
                  Consumer(
                    builder: (ctx, rref, _) {
                      final wsMode =
                          rref.watch(workspaceModeProvider).valueOrNull ??
                              'standalone';
                      final st = rref.watch(settingsProvider).valueOrNull ??
                          const {};
                      final hasGoogleAuth =
                          rref.watch(googleLinkedProvider).valueOrNull ?? false;
                      final isLocalStandalone = isPureLocalStandaloneState(
                        workspaceMode: wsMode,
                        settings: st,
                        googleLinked: hasGoogleAuth,
                      );
                      if (isLocalStandalone) return const SizedBox.shrink();
                      return const TrialCountdownBanner();
                    },
                  ),
                  const _VisitModeBanner(),
                  if (_screen != AppScreen.inventory)
                    const ItemConflictBanner(),
                  Expanded(child: _body()),
                ],
              ),
        bottomNavigationBar: (desktop || _screen == AppScreen.pos)
            ? null
            : _MarkedBottomBar(
                currentScreen: _screen,
                onSelect: (s) => _go(s),
                onQuickAction: _quickActionSheet,
              ),
      ),
    );
              },
            );
          },
        );
      },
    );
  }
}

class _VisitModeBanner extends ConsumerWidget {
  const _VisitModeBanner();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final isVisit = ref.watch(isVisitModeProvider);
    if (!isVisit) return const SizedBox.shrink();
    final visitor = ref.watch(visitModeUserProvider);
    final op = ref.watch(activeShiftOperatorProvider).valueOrNull;
    final repo = ref.read(repoProvider);

    return Material(
      key: const ValueKey('visit_mode_banner'),
      color: const Color(0xFFFEF3C7),
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: const BoxDecoration(
          border: Border(
            bottom: BorderSide(color: Color(0xFFF59E0B), width: 1.2),
          ),
        ),
        child: Row(
          children: [
            const Icon(
              Icons.visibility_outlined,
              size: 19,
              color: Color(0xFFB45309),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    context.tr('وضع الزيارة (للعرض فقط): ${visitor?.name ?? ''}', 'Visit mode (read-only): ${visitor?.name ?? ''}'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Color(0xFF78350F),
                      fontWeight: FontWeight.w900,
                      fontSize: 12.5,
                    ),
                  ),
                  Text(
                    context.tr('وردية «${op?.name ?? 'المشغّل'}» مفتوحة — لا يُسمح بأي تعديل أو حفظ أثناء الزيارة', "${op?.name ?? 'Operator'}'s shift is open — editing is disabled during visit"),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Color(0xFF92400E),
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            FilledButton.tonal(
              key: const ValueKey('exit_visit_mode_btn'),
              onPressed: () {
                repo.exitVisitMode();
                ref.invalidate(isVisitModeProvider);
                ref.invalidate(visitModeUserProvider);
                ref.invalidate(currentUserProvider);
                ref.invalidate(activeShiftOperatorProvider);
                ref.invalidate(effectivePermissionsProvider);
                ref.invalidate(deviceRoleProvider);
                ref.invalidate(activeShiftProvider);
                ref.invalidate(deviceUsersProvider);
                bump(ref);
                Sfx.tap();
              },
              style: FilledButton.styleFrom(
                backgroundColor: const Color(0xFFF59E0B),
                foregroundColor: Colors.white,
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              ),
              child: Text(
                context.tr('إنهاء الزيارة'),
                style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w800),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// شريط التنقل السفلي الحديث ذو الأيقونات الخمس المتناظرة:
/// على اليمين: (الرئيسية) ثم (العملاء)
/// في المنتصف: زر «+ عملية» الدائري البارز بالتدرج الأزرق المضيء
/// على اليسار: (الحركات) ثم (التقارير)
class _MarkedBottomBar extends ConsumerWidget {
  final AppScreen currentScreen;
  final ValueChanged<AppScreen> onSelect;
  final VoidCallback onQuickAction;

  const _MarkedBottomBar({
    required this.currentScreen,
    required this.onSelect,
    required this.onQuickAction,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final user = ref.watch(currentUserProvider).valueOrNull;
    final isCashier = user?.role == UserRole.cashier;

    if (isCashier) {
      return const SizedBox.shrink();
    }

    final isDark = Theme.of(context).brightness == Brightness.dark;
    final isRestaurant = ref.watch(isRestaurantActivityProvider);
    final accountingMode = ref.watch(restaurantAccountingModeProvider);
    final simpleRestaurant = isRestaurant && !accountingMode;
    const restaurantTone = AppTone(
      'restaurant',
      'مأكولات',
      kRestaurantPrimarySoft,
      kRestaurantPrimary,
    );

    return SafeArea(
      top: false,
      child: Container(
        decoration: BoxDecoration(
          color: isDark ? const Color(0xFF0F172A) : Colors.white,
          border: Border(
            top: BorderSide(
              color: isDark ? const Color(0xFF1E293B) : const Color(0xFFE2E8F0),
              width: 1,
            ),
          ),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: isDark ? 0.3 : 0.05),
              blurRadius: 10,
              offset: const Offset(0, -2),
            ),
          ],
        ),
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.spaceAround,
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Expanded(
              child: isRestaurant
                  ? _BottomItem(
                      label: context.tr('نقطة البيع'),
                      tone: restaurantTone,
                      selected: currentScreen == AppScreen.pos,
                      icon: (sel, fg) => Icon(
                        Icons.point_of_sale_rounded,
                        color: fg,
                        size: 21,
                      ),
                      onTap: () => onSelect(AppScreen.pos),
                    )
                  : _BottomItem(
                      label: context.tr('الرئيسية'),
                      tone: AppTone.blue,
                      selected: currentScreen == AppScreen.dashboard,
                      icon: (sel, fg) => Icon(
                        Icons.dashboard_rounded,
                        color: fg,
                        size: 21,
                      ),
                      onTap: () => onSelect(AppScreen.dashboard),
                    ),
            ),
            Expanded(
              child: simpleRestaurant
                  ? _BottomItem(
                      label: context.tr('الأصناف'),
                      tone: restaurantTone,
                      selected: currentScreen == AppScreen.inventory,
                      icon: (sel, fg) => Icon(
                        Icons.restaurant_menu_rounded,
                        color: fg,
                        size: 21,
                      ),
                      onTap: () => onSelect(AppScreen.inventory),
                    )
                  : _BottomItem(
                      label: context.tr('العملاء'),
                      tone: isRestaurant ? restaurantTone : AppTone.blue,
                      selected: currentScreen == AppScreen.accounts,
                      icon: (sel, fg) => Icon(
                        Icons.people_alt_rounded,
                        color: fg,
                        size: 21,
                      ),
                      onTap: () => onSelect(AppScreen.accounts),
                    ),
            ),
            Expanded(
              child: _CenterOperationButton(
                onTap: onQuickAction,
                isRestaurant: isRestaurant,
              ),
            ),
            Expanded(
              child: _BottomItem(
                label: context.tr('الحركات'),
                tone: isRestaurant ? restaurantTone : AppTone.green,
                selected: currentScreen == AppScreen.transactions,
                icon: (sel, fg) => _MarkedReceiptIcon(
                  selected: sel,
                  isRestaurant: isRestaurant,
                  selectedColor: fg,
                ),
                onTap: () => onSelect(AppScreen.transactions),
              ),
            ),
            Expanded(
              child: _BottomItem(
                label: context.tr('التقارير'),
                tone: isRestaurant ? restaurantTone : AppTone.violet,
                selected: currentScreen == AppScreen.reports,
                icon: (sel, fg) => _MarkedBarChartIcon(
                  selected: sel,
                  selectedColor: fg,
                ),
                onTap: () => onSelect(AppScreen.reports),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _BottomItem extends StatelessWidget {
  final String label;
  final bool selected;
  final AppTone tone;
  final Widget Function(bool selected, Color fg) icon;
  final VoidCallback onTap;

  const _BottomItem({
    required this.label,
    required this.selected,
    required this.tone,
    required this.icon,
    required this.onTap,
  });


  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final squircleBg = selected
        ? tone.foreground
        : (isDark ? tone.foreground.withValues(alpha: .22) : tone.background);
    final selectedOnTone =
        ThemeData.estimateBrightnessForColor(tone.foreground) == Brightness.dark
            ? Colors.white
            : kRestaurantOnPrimary;
    final squircleFg = selected
        ? selectedOnTone
        : (isDark ? Colors.white : tone.foreground);

    return InkWell(
      onTap: () {
        Sfx.tap();
        onTap();
      },
      borderRadius: BorderRadius.circular(16),
      splashColor: Colors.transparent,
      highlightColor: Colors.transparent,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            AnimatedContainer(
              duration: const Duration(milliseconds: 220),
              curve: Curves.easeOutCubic,
              width: selected ? 52 : 44,
              height: 34,
              decoration: BoxDecoration(
                color: squircleBg,
                borderRadius: BorderRadius.circular(14),
                boxShadow: selected
                    ? [
                        BoxShadow(
                          color: tone.foreground.withValues(alpha: 0.35),
                          blurRadius: 8,
                          offset: const Offset(0, 2),
                        ),
                      ]
                    : null,
              ),
              alignment: Alignment.center,
              child: icon(selected, squircleFg),
            ),
            const SizedBox(height: 3),
            Text(
              label,
              style: TextStyle(
                fontSize: 11,
                fontWeight: selected ? FontWeight.w800 : FontWeight.w600,
                color: selected
                    ? (isDark
                        ? Colors.white
                        : (tone.foreground == kRestaurantPrimary
                            ? kRestaurantPrimaryDark
                            : tone.foreground))
                    : (isDark
                        ? const Color(0xFF94A3B8)
                        : const Color(0xFF64748B)),
                fontFamily: uiFontFamily,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// أيقونة الرسم البياني ثلاثية الأعمدة والملوّنة المميزة للتقارير (أخضر، أصفر، أزرق)
class _MarkedBarChartIcon extends StatelessWidget {
  final bool selected;
  final Color selectedColor;
  const _MarkedBarChartIcon({
    required this.selected,
    this.selectedColor = Colors.white,
  });

  @override
  Widget build(BuildContext context) {
    if (selected) {
      return Icon(Icons.bar_chart_rounded, color: selectedColor, size: 22);
    }
    return Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        Container(
          width: 4,
          height: 12,
          decoration: BoxDecoration(
            color: const Color(0xFF22C55E),
            borderRadius: BorderRadius.circular(2),
          ),
        ),
        const SizedBox(width: 2.5),
        Container(
          width: 4,
          height: 20,
          decoration: BoxDecoration(
            color: const Color(0xFFF59E0B),
            borderRadius: BorderRadius.circular(2),
          ),
        ),
        const SizedBox(width: 2.5),
        Container(
          width: 4,
          height: 16,
          decoration: BoxDecoration(
            color: const Color(0xFF3B82F6),
            borderRadius: BorderRadius.circular(2),
          ),
        ),
      ],
    );
  }
}

/// أيقونة الفاتورة / السند المميّزة بخطوط زرقاء للحركات
class _MarkedReceiptIcon extends StatelessWidget {
  final bool selected;
  final bool isRestaurant;
  final Color selectedColor;
  const _MarkedReceiptIcon({
    required this.selected,
    this.isRestaurant = false,
    this.selectedColor = Colors.white,
  });

  @override
  Widget build(BuildContext context) {
    if (selected) {
      return Icon(
        Icons.receipt_long_rounded,
        color: selectedColor,
        size: 21,
      );
    }
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Container(
      width: 20,
      height: 22,
      decoration: BoxDecoration(
        color: isDark ? AppColors.dSurface2 : const Color(0xFFF1F5F9),
        borderRadius: BorderRadius.circular(4),
        border: Border.all(
          color: isRestaurant
              ? kRestaurantPrimary
              : (isDark ? AppColors.dPrimary : const Color(0xFF38BDF8)),
          width: 1.4,
        ),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 2.5, vertical: 3),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Container(
            height: 2,
            width: 14,
            decoration: BoxDecoration(
              color: isRestaurant
                  ? kRestaurantPrimaryDark
                  : const Color(0xFF0284C7),
              borderRadius: BorderRadius.circular(1),
            ),
          ),
          Container(
            height: 2,
            width: 9,
            decoration: BoxDecoration(
              color: isRestaurant
                  ? kRestaurantPrimary
                  : const Color(0xFF38BDF8),
              borderRadius: BorderRadius.circular(1),
            ),
          ),
          Container(
            height: 2,
            width: 12,
            decoration: BoxDecoration(
              color: isRestaurant
                  ? kRestaurantPrimaryDark
                  : const Color(0xFF0284C7),
              borderRadius: BorderRadius.circular(1),
            ),
          ),
        ],
      ),
    );
  }
}

/// زر «+ عملية» الوسطي البارز في الشريط السفلي:
/// دائرة بارزة للأعلى بتدرج لوني أزرق مشرق (من الأزرق السماوي المضيء إلى الأزرق الملكي الغني)،
/// محاطة بإطار أبيض ناعم مع ظل مضيء خفيف، يتوسطها رمز (+) أبيض وتحتها كلمة «عملية».
class _CenterOperationButton extends StatelessWidget {
  final VoidCallback onTap;
  final bool isRestaurant;
  const _CenterOperationButton({required this.onTap, this.isRestaurant = false});

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Tooltip(
      message: context.tr('إجراء سريع'),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () {
          Sfx.tap();
          onTap();
        },
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Transform.translate(
              offset: const Offset(0, -10),
              child: Container(
                width: 48,
                height: 48,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: isRestaurant
                        ? const [
                            Color(0xFFFB923C),
                            kRestaurantPrimary,
                            kRestaurantPrimaryDark,
                          ]
                        : const [
                            Color(0xFF38BDF8),
                            Color(0xFF0EA5E9),
                            Color(0xFF2563EB),
                          ],
                  ),
                  border: Border.all(
                    color: isDark ? const Color(0xFF0F172A) : Colors.white,
                    width: 3.2,
                  ),
                  boxShadow: [
                    BoxShadow(
                      color: (isRestaurant
                              ? kRestaurantPrimary
                              : const Color(0xFF0EA5E9))
                          .withValues(alpha: 0.42),
                      blurRadius: 12,
                      spreadRadius: 1,
                      offset: const Offset(0, 4),
                    ),
                  ],
                ),
                alignment: Alignment.center,
                child: const Icon(
                  Icons.add_rounded,
                  color: Colors.white,
                  size: 27,
                ),
              ),
            ),
            Transform.translate(
              offset: const Offset(0, -5),
              child: Text(
                context.tr('عملية'),
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w800,
                  color: isRestaurant
                      ? (isDark
                          ? const Color(0xFFFB923C)
                          : kRestaurantPrimaryDark)
                      : (isDark
                          ? const Color(0xFF38BDF8)
                          : const Color(0xFF0284C7)),
                  fontFamily: uiFontFamily,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}



class _Drawer extends ConsumerWidget {
  final AppScreen current;
  final void Function(AppScreen) onSelect;
  const _Drawer({required this.current, required this.onSelect});

  /// المستخدم يحدد اسم جهازه بنفسه — يظهر أعلى القائمة الجانبية والرئيسية.
  Future<void> _renameSelf(
    BuildContext context,
    WidgetRef ref,
    String currentName,
  ) async {
    Sfx.click();
    final ctl = TextEditingController(
      text: (currentName == 'المحاسب' || currentName == 'مدير الحسابات')
          ? ''
          : currentName,
    );
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(ctx.tr('اسمك / اسم هذا الجهاز')),
        content: TextField(
          controller: ctl,
          autofocus: true,
          maxLength: 30,
          decoration: InputDecoration(
            hintText: ctx.tr('مثال: أحمد — فرع الجملة'),
            helperText: ctx.tr('يظهر أعلى الشاشة الرئيسية ولدى بقية أجهزة المجموعة'),
            helperMaxLines: 2,
          ),
          onSubmitted: (v) => Navigator.pop(ctx, v),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(ctx.tr('إلغاء')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, ctl.text),
            child: Text(ctx.tr('حفظ')),
          ),
        ],
      ),
    );
    if (name == null || name.trim().isEmpty) return;
    try {
      await ref.read(repoProvider).renameSelfDevice(name);
      // بثّ الاسم الجديد فوراً لكل الأقران (LAN + سحابة) — توحيد الهوية.
      try {
        await ref.read(syncEngineProvider).broadcastRosterChange();
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('home_shell.rename_broadcast', e, stackTrace: st);
      }
      bump(ref);
      Sfx.pop();
    } catch (e) {
      if (context.mounted) showSnack(context, 'تعذّر الحفظ: $e', error: true);
    }
  }

  /// (3.70.0) قسم في الدرج: عنوان صغير بارز + بلاطات الشاشات المسموحة
  /// (تصفية الصلاحيات/الوضع من _DrawerItems + بوابة Google للمجموعة).
  List<Widget> _drawerSection(
    BuildContext context,
    String title,
    List<AppScreen> order,
    List<AppScreen> items,
    bool googleLinked,
    AppScreen current,
    bool dark,
    void Function(AppScreen) onSelect, {
    bool isRestaurant = false,
    bool simpleRestaurant = false,
  }) {
    final visible = order
        .where(
          (s) => items.contains(s) && !(s == AppScreen.group && !googleLinked),
        )
        .toList();
    if (visible.isEmpty) return const [];
    return [
      Builder(
        builder: (ctx) => Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
          child: Text(
            ctx.tr(title),
            style: TextStyle(
              color: AppColors.text3Of(ctx),
              fontSize: 11,
              fontWeight: FontWeight.w800,
              letterSpacing: .2,
            ),
          ),
        ),
      ),
      for (final s in visible)
        _DrawerTile(
          screen: s,
          active: current == s,
          color: _colorOf(s, isRestaurant: isRestaurant),
          dark: dark,
          isRestaurant: isRestaurant,
          simpleRestaurant: simpleRestaurant,
          onTap: () {
            Navigator.pop(context);
            scheduleMicrotask(() => onSelect(s));
          },
        ),
    ];
  }

  /// (2026-09-22) أيقونة المؤسسة: ملك للمؤسسة — المدير وحده يغيّرها أو
  /// يحذفها، والأعضاء يرونها بلا أي تحكم. تُخزَّن base64 في الإعدادات
  /// وتُصعَّد كعملية إعدادات متزامنة فتصل كل أجهزة المجموعة.
  Future<void> _manageOrgIcon(
    BuildContext context,
    WidgetRef ref,
    bool isOwner,
  ) async {
    if (!isOwner || ref.read(isVisitModeProvider)) {
      Sfx.tap();
      showSnack(context, 'أيقونة المؤسسة يحددها المدير — للعرض فقط');
      return;
    }
    Sfx.click();
    final repo = ref.read(repoProvider);
    var hasIcon = false;
    try {
      hasIcon = ((await repo.settings())['org.icon.b64'] ?? '').isNotEmpty;
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('home_shell.manage_org_icon', e, stackTrace: st);
    }
    if (!context.mounted) return;
    final action = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.image_outlined),
              title: Text(ctx.tr('تغيير أيقونة المؤسسة')),
              onTap: () => Navigator.pop(ctx, 'change'),
            ),
            if (hasIcon)
              ListTile(
                leading: Icon(Icons.delete_outline,
                    color: AppColors.dangerOf(ctx)),
                title: Text(ctx.tr('حذف أيقونة المؤسسة')),
                onTap: () => Navigator.pop(ctx, 'delete'),
              ),
            ListTile(
              leading: const Icon(Icons.close_rounded),
              title: Text(ctx.tr('إلغاء', 'Cancel')),
              onTap: () => Navigator.pop(ctx),
            ),
          ],
        ),
      ),
    );
    if (action == null || !context.mounted) return;
    try {
      if (action == 'delete') {
        await repo.setSyncedSetting('org.icon.b64', '');
        await repo.setSetting('logo', '');
        ref.invalidate(drawerPhotoProvider);
        ref.invalidate(settingsProvider);
        bump(ref);
        Sfx.pop();
        if (context.mounted) showSnack(context, 'حُذفت أيقونة المؤسسة');
        return;
      }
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
        if (context.mounted) {
          showSnack(context, 'تعذّر ضغط الشعار للحجم الآمن — اختر صورة أخرى',
              error: true);
        }
        return;
      }
      await repo.setSyncedSetting('org.icon.b64', b64);
      await repo.ensureOrgLogoFileMaterialized();
      ref.invalidate(drawerPhotoProvider);
      ref.invalidate(settingsProvider);
      bump(ref);
      Sfx.pop();
      if (context.mounted) {
        showSnack(context, '✅ حُدّثت أيقونة المؤسسة لكل المجموعة');
      }
    } catch (e) {
      if (context.mounted) {
        showSnack(context, 'تعذّر تحديث الأيقونة: $e', error: true);
      }
    }
  }

  /// لون مميز لكل قسم (كما في التصميم المرجعي).
  Color _colorOf(AppScreen s, {bool isRestaurant = false}) => switch (s) {
        AppScreen.dashboard => const Color(0xFF2563EB),
        AppScreen.transactions => isRestaurant ? kRestaurantPrimaryDark : const Color(0xFF0EA5E9),
        AppScreen.accounts => const Color(0xFF2563EB),
        AppScreen.suppliers => const Color(0xFFEA580C),
        AppScreen.purchases => const Color(0xFF0D9488),
        AppScreen.reminders => const Color(0xFFF59E0B),
        AppScreen.reports => const Color(0xFF6366F1),
        AppScreen.settings => const Color(0xFF64748B),
        AppScreen.inventory => isRestaurant ? kRestaurantPrimary : const Color(0xFF8B5CF6),
        AppScreen.pharmacy => const Color(0xFF0F4C81),
        AppScreen.currencies => AppColors.primary2,
        AppScreen.vouchers => const Color(0xFFF59E0B),
        AppScreen.cashboxes => const Color(0xFF059669),
        AppScreen.warehouses => const Color(0xFF0284C7),
        AppScreen.employees => const Color(0xFF7C3AED),
        AppScreen.pos => isRestaurant ? kRestaurantPrimary : const Color(0xFF16A34A),
        AppScreen.chat => const Color(0xFF22C55E),
        AppScreen.group => const Color(0xFF8B5CF6),
        AppScreen.trash => const Color(0xFFE11D48),
        AppScreen.activity => const Color(0xFF64748B),
        AppScreen.backup => AppColors.primary2,
        AppScreen.syncOps => const Color(0xFF0284C7),
      };

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final user = ref.watch(currentUserProvider).valueOrNull;
    final wsMode = ref.watch(workspaceModeProvider).valueOrNull ?? 'standalone';
    final isOwnerAsync = ref.watch(isOwnerProvider).valueOrNull;
    final isOwner = (wsMode == 'member') ? false : (isOwnerAsync ?? true);
    final roleAsync = ref.watch(deviceRoleProvider);
    final role = roleAsync.valueOrNull;
    final navMode = ref.watch(navAppModeProvider);

    final isVisitMode = ref.watch(isVisitModeProvider);
    final canManageGroup =
        ref.watch(canManageGroupProvider).valueOrNull ?? false;
    final (effectiveRole, effectiveUser) = DrawerItems.resolveEffectiveIdentity(
      user: user,
      deviceRole: role?.role,
      isOwner: isOwner,
      canManageGroup: canManageGroup,
    );
    final isMasterAdmin = !isVisitMode &&
        (effectiveRole == UserRole.admin || effectiveRole == UserRole.agent);

    // (3.70.0) «إدارة المجموعة» متاحة لمالك المنشأة المرتبط بـ Google فقط (محجوبة عن الوكيل والأعضاء).
    final stDrawer = ref.watch(settingsProvider).valueOrNull ?? const {};
    final isRestaurant = isRestaurantBusinessActivity(stDrawer['businessActivity']);
    final isPharmacy = isPharmacyBusinessActivity(stDrawer['businessActivity']);
    final accountingMode = ref.watch(restaurantAccountingModeProvider);
    final simpleRestaurant = isRestaurant && !accountingMode;
    final googleLinked = ref.watch(googleLinkedProvider).valueOrNull ?? false;
    final isLocalStandalone = isPureLocalStandaloneState(
      workspaceMode: wsMode,
      settings: stDrawer,
      googleLinked: googleLinked,
    );
    final allowGroupInDrawer = !isLocalStandalone &&
        !isVisitMode &&
        isOwner &&
        wsMode != 'member' &&
        effectiveRole == UserRole.admin &&
        (googleLinked || wsMode == 'host' || wsMode == 'lan');
    final items = _DrawerItems.of(
      user: effectiveUser,
      isOwner: isOwner,
      workspaceMode: isLocalStandalone ? 'standalone' : ((wsMode == 'standalone' && googleLinked) ? 'host' : wsMode),
      isRestaurant: isRestaurant,
      accountingMode: accountingMode,
      isPharmacy: isPharmacy,
    );
    final dark = Theme.of(context).brightness == Brightness.dark;

    final (roleLabel, roleColor, roleIcon) = switch (effectiveRole) {
      UserRole.admin => (context.tr('مدير النظام', 'System Admin'), Colors.amber.shade300, Icons.security),
      UserRole.agent => (context.tr('وكيل المدير', 'Deputy Admin'), Colors.greenAccent.shade200, Icons.verified_user),
      UserRole.accountant => (context.tr('محاسب', 'Accountant'), Colors.lightBlueAccent, Icons.calculate),
      UserRole.cashier => (context.tr('كاشير / مبيعات', 'Cashier / Sales'), Colors.orangeAccent.shade200, Icons.point_of_sale),
      UserRole.dataentry => (context.tr('إدخال وجرد', 'Data Entry & Inventory'), Colors.tealAccent, Icons.edit_note),
      UserRole.viewer => (context.tr('عرض فقط', 'View Only'), Colors.blueGrey.shade100, Icons.visibility_outlined),
    };

    return Drawer(
      backgroundColor: AppColors.surfaceOf(context),
      child: SafeArea(
        child: Column(
          children: [
            // ---------- ترويسة الملف الشخصي والمنشأة ----------
            InkWell(
              borderRadius: const BorderRadius.only(
                bottomLeft: Radius.circular(22),
                bottomRight: Radius.circular(22),
              ),
              onTap: isVisitMode
                  ? null
                  : () => showAccountProfileDialog(context, ref),
              child: Container(
                width: double.infinity,
                padding: const EdgeInsets.fromLTRB(16, 18, 16, 16),
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: isRestaurant
                        ? const [kRestaurantPrimaryDark, kRestaurantPrimary]
                        : const [Color(0xFF1E3A5F), AppColors.primary],
                  ),
                  borderRadius: const BorderRadius.only(
                    bottomLeft: Radius.circular(22),
                    bottomRight: Radius.circular(22),
                  ),
                ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      // (2026-09-22) أيقونة المؤسسة: المدير يغيّرها/يحذفها،
                      // والعضو يراها فقط للقراءة بلا إمكانية للتعديل.
                      Consumer(
                        builder: (ctx, rref, _) {
                          final photo =
                              rref.watch(drawerPhotoProvider).valueOrNull ?? '';
                          final Widget fallback = Image.asset(
                            'assets/images/logo.png',
                            width: 54,
                            height: 54,
                            fit: BoxFit.cover,
                            errorBuilder: (_, __, ___) => const Icon(
                              Icons.person,
                              color: Color(0xFF1E293B),
                              size: 30,
                            ),
                          );
                          // (PR-8) حدة Retina للصورة الشخصية بالدرج.
                          final faceCacheWidth = crispCacheWidth(ctx, 54);
                          final Widget face = photo.startsWith('http')
                              ? Image.network(
                                  photo,
                                  width: 54,
                                  height: 54,
                                  fit: BoxFit.cover,
                                  cacheWidth: faceCacheWidth,
                                  filterQuality: FilterQuality.high,
                                  errorBuilder: (_, __, ___) => fallback,
                                )
                              : (photo.isNotEmpty
                                  ? Image.file(
                                      File(photo),
                                      width: 54,
                                      height: 54,
                                      fit: BoxFit.cover,
                                      cacheWidth: faceCacheWidth,
                                      filterQuality: FilterQuality.high,
                                      errorBuilder: (_, __, ___) => fallback,
                                    )
                                  : fallback);
                          final avatarContainer = Container(
                            width: 54,
                            height: 54,
                            decoration: BoxDecoration(
                              color: Colors.white24,
                              shape: BoxShape.circle,
                              border: Border.all(
                                color: Colors.white38,
                                width: 2,
                              ),
                            ),
                            child: ClipOval(child: face),
                          );
                          if (!isMasterAdmin || !isOwner || isVisitMode) {
                            return avatarContainer;
                          }
                          return InkWell(
                            customBorder: const CircleBorder(),
                            onTap: () => _manageOrgIcon(ctx, rref, isOwner),
                            child: avatarContainer,
                          );
                        },
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            // اسم المستخدم / الجهاز المحدد — الضغط عليه يفتح نافذة التبديل ووضع الزيارة
                            Consumer(
                              builder: (ctx, rref, _) {
                                final isVisitMode =
                                    rref.watch(isVisitModeProvider);
                                final devName = rref
                                    .watch(ownDeviceNameProvider)
                                    .valueOrNull
                                    ?.trim();
                                final wsMode = rref
                                        .watch(workspaceModeProvider)
                                        .valueOrNull ??
                                    'standalone';
                                final rawUserName = (user?.name ?? '').trim();
                                final safeUserName =
                                    (wsMode == 'member' && rawUserName == 'المدير')
                                        ? ''
                                        : rawUserName;
                                // (3.98.39 / الملاحظة 1) اسم المالك المخصّص
                                // (profile.owner_name) مصدر ثالث موثوق لحساب المدير.
                                final ownerName = rref
                                    .watch(ownerDisplayNameProvider)
                                    .valueOrNull
                                    ?.trim();
                                final isOwnerOrStandalone =
                                    wsMode != 'member';
                                final isActiveAdmin = !isVisitMode &&
                                    (user == null || user.role == UserRole.admin);
                                final label = isVisitMode
                                    ? (safeUserName.isNotEmpty
                                        ? safeUserName
                                        : (devName ?? context.tr('زائر')))
                                    : isOwnerOrStandalone
                                        ? (isActiveAdmin
                                            ? (ownerName != null && ownerName.isNotEmpty
                                                ? ownerName
                                                : (devName != null && devName.isNotEmpty
                                                    ? devName
                                                    : (safeUserName.isNotEmpty
                                                        ? safeUserName
                                                        : context.tr('المدير'))))
                                            : (safeUserName.isNotEmpty
                                                ? safeUserName
                                                : (devName ?? context.tr('المستخدم'))))
                                        : (safeUserName.isNotEmpty
                                            ? safeUserName
                                            : (devName != null && devName.isNotEmpty
                                                ? devName
                                                : context.tr('المحاسب', 'Almohaseb')));
                                final subNow = rref.watch(subscriptionProvider).valueOrNull;
                                final allowShiftSwitch =
                                    (subNow?.isSubscribed == true);
                                return Row(
                                  children: [
                                    Flexible(
                                      child: allowShiftSwitch
                                          ? InkWell(
                                              key: const ValueKey('drawer_user_switch_tap'),
                                              borderRadius: BorderRadius.circular(10),
                                              onTap: () => openUsersSwitcherSheet(ctx, rref),
                                              child: Padding(
                                                padding: const EdgeInsets.symmetric(
                                                    horizontal: 2, vertical: 2),
                                                child: Row(
                                                  mainAxisSize: MainAxisSize.min,
                                                  children: [
                                                    Flexible(
                                                      child: Text(
                                                        label,
                                                        style: const TextStyle(
                                                          color: Colors.white,
                                                          fontWeight: FontWeight.w800,
                                                          fontSize: 16,
                                                        ),
                                                        maxLines: 1,
                                                        overflow: TextOverflow.ellipsis,
                                                      ),
                                                    ),
                                                    const SizedBox(width: 4),
                                                    const Icon(
                                                      Icons.swap_horiz_rounded,
                                                      size: 16,
                                                      color: Colors.white70,
                                                    ),
                                                  ],
                                                ),
                                              ),
                                            )
                                          : Padding(
                                              padding: const EdgeInsets.symmetric(
                                                  horizontal: 2, vertical: 2),
                                              child: Text(
                                                label,
                                                style: const TextStyle(
                                                  color: Colors.white,
                                                  fontWeight: FontWeight.w800,
                                                  fontSize: 16,
                                                ),
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                              ),
                                            ),
                                    ),
                                    if (isMasterAdmin && !isVisitMode) ...[
                                      const SizedBox(width: 4),
                                      InkWell(
                                        borderRadius: BorderRadius.circular(12),
                                        onTap: () =>
                                            _renameSelf(ctx, rref, label),
                                        child: const Padding(
                                          padding: EdgeInsets.all(3),
                                          child: Icon(
                                            Icons.edit_outlined,
                                            size: 15,
                                            color: Colors.white70,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ],
                                );
                              },
                            ),
                            const SizedBox(height: 4),
                            // شارة الدور المنقولة حصرياً لرأس القائمة الجانبية بجوار الاسم + شارة وضع الزيارة عند تفعيله
                            Consumer(
                              builder: (ctx, rref, _) {
                                final isVisitMode =
                                    rref.watch(isVisitModeProvider);
                                return Wrap(
                                  spacing: 6,
                                  runSpacing: 4,
                                  crossAxisAlignment: WrapCrossAlignment.center,
                                  children: [
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 8,
                                        vertical: 2,
                                      ),
                                      decoration: BoxDecoration(
                                        color: roleColor.withValues(alpha: .22),
                                        borderRadius: BorderRadius.circular(16),
                                        border: Border.all(
                                            color: roleColor.withValues(alpha: .4)),
                                      ),
                                      child: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Icon(roleIcon, size: 12, color: roleColor),
                                          const SizedBox(width: 4),
                                          Text(
                                            roleLabel,
                                            style: TextStyle(
                                              color: roleColor,
                                              fontSize: 11,
                                              fontWeight: FontWeight.w700,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                    if (isVisitMode)
                                      ConstrainedBox(
                                        constraints:
                                            const BoxConstraints(maxWidth: 210),
                                        child: Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 8,
                                            vertical: 2,
                                          ),
                                          decoration: BoxDecoration(
                                            color: const Color(0xFFF59E0B)
                                                .withValues(alpha: .25),
                                            borderRadius:
                                                BorderRadius.circular(16),
                                            border: Border.all(
                                              color: const Color(0xFFFCD34D),
                                            ),
                                          ),
                                          child: Row(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              const Icon(
                                                Icons.visibility_outlined,
                                                size: 11.5,
                                                color: Color(0xFFFEF3C7),
                                              ),
                                              const SizedBox(width: 4),
                                              Flexible(
                                                child: Text(
                                                  context.tr('وضع الزيارة (للعرض فقط)'),
                                                  maxLines: 1,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                  style: const TextStyle(
                                                    color: Color(0xFFFEF3C7),
                                                    fontSize: 10.5,
                                                    fontWeight: FontWeight.w800,
                                                  ),
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                      ),
                                  ],
                                );
                              },
                            ),
                            // بيانات المنشأة — محمية وغير قابلة للتعديل لغير المدير العام
                            Consumer(
                              builder: (ctx, rref, _) {
                                final st =
                                    rref.watch(settingsProvider).valueOrNull ??
                                        const <String, String>{};
                                final email = googleLinked
                                    ? (st['account.email'] ?? '').trim()
                                    : '';
                                final biz = (st['businessName'] ?? '').trim();
                                if (email.isEmpty && biz.isEmpty) {
                                  return Padding(
                                    padding: const EdgeInsets.only(top: 6),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Icon(
                                          wsMode == 'member'
                                              ? Icons.groups_rounded
                                              : (isLocalStandalone
                                                  ? Icons.verified_user_outlined
                                                  : Icons.cloud_sync_rounded),
                                          size: 13,
                                          color: Colors.white70,
                                        ),
                                        const SizedBox(width: 4),
                                        Flexible(
                                          child: Text(
                                            wsMode == 'member'
                                                ? context.tr('جهاز عضو مرتبط بالمجموعة')
                                                : (isLocalStandalone
                                                    ? context.tr('الوضع المحلي المستقل — محفوظ على الجهاز')
                                                    : context.tr('وضع محلي — اضغط لتسجيل الدخول من الملف الشخصي')),
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: const TextStyle(
                                              color: Colors.white70,
                                              fontSize: 10.5,
                                              fontWeight: FontWeight.w600,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  );
                                }
                                return Padding(
                                  padding: const EdgeInsets.only(top: 6),
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      if (biz.isNotEmpty)
                                        Text(
                                          biz,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(
                                            color: Colors.white,
                                            fontSize: 12,
                                            fontWeight: FontWeight.w700,
                                          ),
                                        ),
                                      if (email.isNotEmpty)
                                        Text(
                                          email,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(
                                            color: Colors.white70,
                                            fontSize: 10.5,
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
                    ],
                  ),
                ],
              ),
            ),
            ),

            // ---------- مفتاح كبسولي للتبديل بين وضع المبيعات ووضع المحاسبة ----------
            if (!simpleRestaurant)
              Padding(
              padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
              child: Container(
                padding: const EdgeInsets.all(4),
                decoration: BoxDecoration(
                  color: dark ? const Color(0xFF1E293B) : const Color(0xFFF1F5F9),
                  borderRadius: BorderRadius.circular(22),
                  border: Border.all(
                    color: dark ? const Color(0xFF334155) : const Color(0xFFE2E8F0),
                  ),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: InkWell(
                        borderRadius: BorderRadius.circular(18),
                        onTap: () {
                          ref.read(navAppModeProvider.notifier).setMode(NavAppMode.pos);
                          if (current != AppScreen.pos &&
                              current != AppScreen.purchases &&
                              current != AppScreen.inventory &&
                              current != AppScreen.transactions) {
                            scheduleMicrotask(() => onSelect(AppScreen.pos));
                          }
                        },
                        child: Container(
                          padding: const EdgeInsets.symmetric(vertical: 8),
                          decoration: BoxDecoration(
                            color: navMode == NavAppMode.pos
                                ? AppColors.primaryOf(context)
                                : Colors.transparent,
                            borderRadius: BorderRadius.circular(18),
                            boxShadow: navMode == NavAppMode.pos
                                ? [
                                    BoxShadow(
                                      color: AppColors.primaryOf(context).withValues(alpha: .3),
                                      blurRadius: 6,
                                      offset: const Offset(0, 2),
                                    ),
                                  ]
                                : null,
                          ),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Icon(
                                Icons.point_of_sale_rounded,
                                size: 16,
                                color: navMode == NavAppMode.pos
                                    ? Theme.of(context).colorScheme.onPrimary
                                    : AppColors.text2Of(context),
                              ),
                              const SizedBox(width: 6),
                              Flexible(
                                child: Text(
                                  context.tr('وضع المبيعات (POS)'),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.bold,
                                    color: navMode == NavAppMode.pos
                                        ? Theme.of(context).colorScheme.onPrimary
                                        : AppColors.text2Of(context),
                                  ),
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
                        borderRadius: BorderRadius.circular(18),
                        onTap: () {
                          if (effectiveRole == UserRole.cashier) {
                            showSnack(context, 'وضع الدفاتر مقيد ويتطلب حساب المحاسب أو المدير', error: true);
                            return;
                          }
                          ref.read(navAppModeProvider.notifier).setMode(NavAppMode.ledger);
                          if (current != AppScreen.accounts &&
                              current != AppScreen.suppliers &&
                              current != AppScreen.purchases &&
                              current != AppScreen.vouchers &&
                              current != AppScreen.reminders &&
                              current != AppScreen.currencies &&
                              current != AppScreen.reports) {
                            scheduleMicrotask(() => onSelect(AppScreen.accounts));
                          }
                        },
                        child: Container(
                          padding: const EdgeInsets.symmetric(vertical: 8),
                          decoration: BoxDecoration(
                            color: navMode == NavAppMode.ledger
                                ? const Color(0xFF0F766E)
                                : Colors.transparent,
                            borderRadius: BorderRadius.circular(18),
                            boxShadow: navMode == NavAppMode.ledger
                                ? [
                                    BoxShadow(
                                      color: const Color(0xFF0F766E).withValues(alpha: .3),
                                      blurRadius: 6,
                                      offset: const Offset(0, 2),
                                    ),
                                  ]
                                : null,
                          ),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Icon(
                                Icons.account_balance_wallet_rounded,
                                size: 16,
                                color: navMode == NavAppMode.ledger
                                    ? Colors.white
                                    : AppColors.text2Of(context),
                              ),
                              const SizedBox(width: 6),
                              Flexible(
                                child: Text(
                                  context.tr('وضع المحاسبة'),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.bold,
                                    color: navMode == NavAppMode.ledger
                                        ? Colors.white
                                        : AppColors.text2Of(context),
                                  ),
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

            // ---------- عناصر القائمة حسب الوضع النشط ----------
            Expanded(
              child: ListView(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 4,
                ),
                children: [
                  if (simpleRestaurant) ...[
                    ..._drawerSection(
                      context,
                      context.tr('المبيعات والأصناف'),
                      const [
                        AppScreen.pos,
                        AppScreen.inventory,
                        AppScreen.transactions,
                        AppScreen.reminders,
                      ],
                      items,
                      allowGroupInDrawer,
                      current,
                      dark,
                      onSelect,
                      isRestaurant: true,
                      simpleRestaurant: true,
                    ),
                  ] else if (navMode == NavAppMode.pos) ...[
                    // وضع المبيعات: نقطة البيع، المشتريات، إدارة المنتجات، وسجل العمليات والتذكيرات
                    ..._drawerSection(
                      context,
                      context.tr('المبيعات والمنتجات'),
                      const [
                        AppScreen.pos,
                        AppScreen.purchases,
                        AppScreen.inventory,
                        AppScreen.transactions,
                        AppScreen.reminders,
                      ],
                      items,
                      allowGroupInDrawer,
                      current,
                      dark,
                      onSelect,
                      isRestaurant: isRestaurant,
                    ),
                  ] else ...[
                    // وضع المحاسبة: الحسابات، الموردون، المشتريات، السندات، العملات والتذكيرات
                    ..._drawerSection(
                      context,
                      context.tr('الدفاتر والمحاسبة'),
                      const [
                        AppScreen.accounts,
                        AppScreen.suppliers,
                        AppScreen.purchases,
                        AppScreen.vouchers,
                        AppScreen.currencies,
                        AppScreen.reminders,
                      ],
                      items,
                      allowGroupInDrawer,
                      current,
                      dark,
                      onSelect,
                      isRestaurant: isRestaurant,
                    ),
                  ],
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 3),
                    child: Material(
                      color: Colors.transparent,
                      borderRadius: BorderRadius.circular(14),
                      child: InkWell(
                        borderRadius: BorderRadius.circular(14),
                        onTap: () {
                          Navigator.pop(context);
                          Navigator.of(context).push(
                            MaterialPageRoute(
                              builder: (_) => const DeviceAndUpdatesScreen(),
                            ),
                          );
                        },
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 11,
                          ),
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(14),
                          ),
                          child: Row(
                            children: [
                              const Icon(
                                Icons.system_update_rounded,
                                color: Color(0xFF0284C7),
                                size: 22,
                              ),
                              const SizedBox(width: 14),
                              Expanded(
                                child: Text(
                                  context.tr('التحديثات'),
                                  style: TextStyle(
                                    fontSize: 14,
                                    fontWeight: FontWeight.w700,
                                    color: AppColors.textOf(context),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                  if (isMasterAdmin)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 3),
                      child: Material(
                        color: dark
                            ? const Color(0xFF064E3B).withValues(alpha: 0.35)
                            : const Color(0xFFECFDF5),
                        borderRadius: BorderRadius.circular(14),
                        child: InkWell(
                          borderRadius: BorderRadius.circular(14),
                          onTap: () {
                            Navigator.pop(context);
                            openGeminiAssistantSheet(context, ref);
                          },
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 11,
                            ),
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(14),
                              border: Border.all(
                                color: dark
                                    ? const Color(0xFF10B981).withValues(alpha: 0.4)
                                    : const Color(0xFFA7F3D0),
                              ),
                            ),
                            child: Row(
                              children: [
                                Icon(
                                  Icons.smart_toy_rounded,
                                  color: dark
                                      ? const Color(0xFF34D399)
                                      : const Color(0xFF059669),
                                  size: 22,
                                ),
                                const SizedBox(width: 14),
                                Expanded(
                                  child: Text(
                                    context.tr('المساعد الذكي'),
                                    style: TextStyle(
                                      fontSize: 14,
                                      fontWeight: FontWeight.w800,
                                      color: dark
                                          ? const Color(0xFF6EE7B7)
                                          : const Color(0xFF047857),
                                    ),
                                  ),
                                ),
                                Icon(
                                  Icons.auto_awesome_rounded,
                                  size: 16,
                                  color: dark
                                      ? const Color(0xFFFCD34D)
                                      : const Color(0xFF059669),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
            const Divider(height: 1),
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    appVersionLabel,
                    style: TextStyle(
                      fontSize: 10.5,
                      color: AppColors.text3Of(context),
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    context.tr('تطوير: منير الوصابي 774190040', 'Developed by: Moneer Al-Wasabi 774190040'),
                    style: TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w600,
                      color: AppColors.text3Of(context),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// صف عنصر في القائمة الجانبية بتصميم البطاقة النشطة.
class _DrawerTile extends StatelessWidget {
  final AppScreen screen;
  final bool active;
  final Color color;
  final bool dark;
  final bool isRestaurant;
  final bool simpleRestaurant;
  final VoidCallback onTap;
  const _DrawerTile({
    required this.screen,
    required this.active,
    required this.color,
    required this.dark,
    this.isRestaurant = false,
    this.simpleRestaurant = false,
    required this.onTap,
  });


  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Material(
        color: active ? AppColors.infoSoftOf(context) : Colors.transparent,
        borderRadius: BorderRadius.circular(14),
        child: InkWell(
          borderRadius: BorderRadius.circular(14),
          onTap: onTap,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(14),
              border: active
                  ? Border.all(color: AppColors.infoOf(context), width: 1.4)
                  : null,
            ),
            child: Row(
              children: [
                // أيقونة الدردشة تحمل شارة عدد الرسائل غير المقروءة —
                // المكان الرسمي لإشعار الرسائل داخل التطبيق.
                if (screen == AppScreen.chat)
                  Consumer(
                    builder: (ctx, rref, _) {
                      final n = rref.watch(unreadChatProvider).valueOrNull ?? 0;
                      return Badge(
                        isLabelVisible: n > 0,
                        label: Text('$n'),
                        child: Icon(
                          active ? screen.activeIcon : screen.icon,
                          color: active ? AppColors.infoOf(context) : color,
                          size: 22,
                        ),
                      );
                    },
                  )
                else
                  Icon(
                    (isRestaurant && screen == AppScreen.inventory)
                        ? (active
                            ? Icons.restaurant_menu_rounded
                            : Icons.restaurant_menu_outlined)
                        : (active ? screen.activeIcon : screen.icon),
                    color: active ? AppColors.infoOf(context) : color,
                    size: 22,
                  ),
                const SizedBox(width: 14),
                Expanded(
                  child: Text(
                    context.tr((isRestaurant && screen == AppScreen.inventory)
                        ? context.tr('إدارة الأصناف')
                        : (simpleRestaurant && screen == AppScreen.transactions)
                            ? 'الطلبات والفواتير'
                            : screen.title),
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: active ? FontWeight.w800 : FontWeight.w700,
                      color: active
                          ? AppColors.infoOf(context)
                          : AppColors.textOf(context),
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

/// عناصر الدرج: كل الشاشات ما عدا الموجودة في الشريط السفلي، حتى لا تتكرر
/// الأيقونة نفسها في مكانين. إدارة المجموعة للمدير فقط.
class DrawerItems {
  /// الشاشات النظامية المنقولة من القائمة الجانبية الرئيسية إلى القائمة الجانبية اليسرى (⋮).
  static const List<AppScreen> systemMenuOrder = <AppScreen>[
    AppScreen.group,
    AppScreen.backup,
    AppScreen.trash,
    AppScreen.activity,
    AppScreen.settings,
  ];

  /// توحيد استنتاج الدور الفعلي والمستخدم الفعلي بين الدرج والقوائم والشريط العلوي.
  static (UserRole, AppUser?) resolveEffectiveIdentity({
    AppUser? user,
    UserRole? deviceRole,
    required bool isOwner,
    required bool canManageGroup,
  }) {
    final rawRole = user?.role ??
        deviceRole ??
        (canManageGroup && !isOwner ? UserRole.agent : null);
    final effectiveRole = isOwner
        ? (user?.role ?? deviceRole ?? UserRole.admin)
        : ((rawRole == UserRole.admin)
            ? (canManageGroup ? UserRole.agent : UserRole.cashier)
            : (rawRole ?? (canManageGroup ? UserRole.agent : UserRole.cashier)));
    final effectiveUser = (user != null && user.role == effectiveRole)
        ? user
        : (user != null
            ? user.copyWith(
                role: effectiveRole,
                permissions: effectiveRole == UserRole.agent
                    ? defaultPerms(UserRole.agent)
                    : user.permissions,
              )
            : (effectiveRole == UserRole.agent
                ? AppUser(
                    name: 'وكيل المدير',
                    role: UserRole.agent,
                    permissions: defaultPerms(UserRole.agent),
                    createdAt: DateTime.now(),
                    updatedAt: DateTime.now(),
                  )
                : null));
    return (effectiveRole, effectiveUser);
  }

  /// العناصر المعروضة في القائمة الجانبية اليسرى (⋮) بعد إخراجها من القائمة الرئيسية.
  static List<AppScreen> systemMenuScreens({
    required List<AppScreen> allowed,
    bool allowGroup = true,
  }) =>
      systemMenuOrder
          .where((s) => allowed.contains(s) && (s != AppScreen.group || allowGroup))
          .toList();

  /// العناصر المتبقية في جسم القائمة الجانبية / التبويبات بعد استبعاد عناصر قائمة (⋮).
  static List<AppScreen> drawerBodyScreens(List<AppScreen> allowed) =>
      allowed.where((s) => !systemMenuOrder.contains(s)).toList();

  /// شاشات العمليات اليومية المسموح بعرضها في الدرج الأيمن بلا أي تداخل مع
  /// قائمة الإدارة اليسرى (⋮) أو شريط التنقل السفلي («التقارير»).
  static List<AppScreen> rightDrawerOperationalScreens(List<AppScreen> allowed) =>
      allowed
          .where((s) =>
              !systemMenuOrder.contains(s) && s != AppScreen.reports)
          .toList();

  /// مصدر الحقيقة الموحد للشاشات المحاسبية البحتة المحجوبة في وضع المطاعم البسيط
  /// (`isRestaurant && !accountingMode`).
  static const Set<AppScreen> simpleRestaurantHiddenScreens = <AppScreen>{
    AppScreen.purchases,
    AppScreen.suppliers,
    AppScreen.accounts,
    AppScreen.vouchers,
    AppScreen.cashboxes,
    AppScreen.warehouses,
    AppScreen.employees,
    AppScreen.currencies,
    AppScreen.reminders,
  };

  /// هل تُحجب الشاشة [s] عند تفعيل وضع المطاعم البسيط (دون وضع المحاسبة)؟
  static bool isHiddenInSimpleRestaurant(AppScreen s) =>
      simpleRestaurantHiddenScreens.contains(s);

  static List<AppScreen> of({
    AppUser? user,
    required bool isOwner,
    String workspaceMode = 'standalone',
    bool isRestaurant = false,
    bool accountingMode = true,
    bool isPharmacy = false,
  }) {
      // في نشاط الصيدلية: القالب الحصري هو الواجهة الوحيدة ولا تظهر قائمة الوضع العام
      if (isPharmacy) {
        return const <AppScreen>[];
      }
      return AppScreen.values.where((s) {
        // (3.70.0) لوحة التحكم لم تعد عنصر قائمة — هي الشاشة الرئيسية
        // الثابتة عند الإقلاع وبعد القفل (تُفتح من زر الرئيسية/الشعار).
        if (s == AppScreen.dashboard || s == AppScreen.pharmacy) {
          return false;
        }
        // لنشاط المطاعم والكافيهات والمأكولات: عند إيقاف وضع المحاسبة تُحجب الشاشات المحاسبية البحتة
        if (isRestaurant && !accountingMode && isHiddenInSimpleRestaurant(s)) {
          return false;
        }
        final standalone = workspaceMode == 'standalone';
        // العزل الكامل للوضع المستقل: لا دردشة — الجهاز الفردي لا يرى
        // أي أثر للشبكات. الترقية من الإعدادات.
        if (standalone && s == AppScreen.chat) {
          return false;
        }
        // التحقق من الصلاحيات يعتمد حصراً على المستخدم الفعلي بالجلسة والمالك
        final isAdmin = user?.role == UserRole.admin ||
            user?.role == UserRole.agent ||
            (isOwner && user == null);
        final isAccountant = user?.role == UserRole.accountant;
        bool can(String p) => isAdmin || (user?.can(p) ?? false);

        // إدارة المجموعة محصورة حصراً بمالك المنشأة (Owner) وتُحجب عن الوكيل والأعضاء والحساب الفردي المستقل
        if (s == AppScreen.group) {
          if (standalone || workspaceMode == 'member') return false;
          return isOwner && (user == null || user.role == UserRole.admin);
        }
        // قسم العمليات والمزامنة يُفتح من أيقونة المزامنة أعلى الشاشة فقط.
        if (s == AppScreen.syncOps) return false;
        // التقارير تتطلب صلاحية عرض التقارير.
        if (s == AppScreen.reports) return can('view_reports');
        // (3.70) الأصناف: إدارة المخزون للمدير/الوكيل/المحاسب/الإدخال —
        // تُحجب عن الكاشير (بلا صلاحية تعديل) فوراً ودون شبكة.
        if (s == AppScreen.inventory) return can('edit_tx');
        // النسخ الاحتياطي محصور حصراً بمدير المنشأة (Owner / Admin) والحساب الفردي المستقل،
        // ومحجوب بالكامل عن واجهات الكاشير والموظفين وأجهزة الأعضاء.
        if (s == AppScreen.backup) {
          if (workspaceMode == 'member') return false;
          final isEmployeeRole = user != null &&
              (user.role == UserRole.cashier ||
                  user.role == UserRole.dataentry ||
                  user.role == UserRole.viewer ||
                  user.role == UserRole.accountant);
          if (isEmployeeRole) return false;
          if (standalone) return true;
          return isOwner ||
              user == null ||
              user.role == UserRole.admin ||
              user.role == UserRole.agent;
        }
        // سلة المهملات: الاسترجاع والحذف النهائي شأن من يملك حذف العمليات.
        if (s == AppScreen.trash) return can('delete_tx');
        // ══ بقية الأيقونات حسب صلاحية المستخدم حرفياً ══
        // نقطة البيع لمن يضيف عمليات.
        if (s == AppScreen.pos) return can('add_tx');
        // العملاء: للمدير أو المحاسب أو من يملك تعديل العمليات (محجوبة عن الكاشير).
        if (s == AppScreen.accounts) {
          return isAdmin || isAccountant || can('edit_tx');
        }
        // المشتريات والموردون: للمدير أو المحاسب أو من يملك تعديل العمليات.
        if (s == AppScreen.purchases || s == AppScreen.suppliers) {
          return isAdmin || isAccountant || can('edit_tx');
        }
        // التنبيهات والتذكيرات: لمن يملك إضافة عمليات أو المحاسب أو المدير.
        if (s == AppScreen.reminders) {
          return isAdmin || isAccountant || can('add_tx');
        }
        // العمليات: شاشة عمل — للمدير أو المحاسب أو من يملك تعديل العمليات.
        if (s == AppScreen.transactions) {
          return isAdmin || isAccountant || can('edit_tx');
        }
        // السندات: للمدير أو المحاسب أو من ينشئ عمليات ويملك اعتماد السندات.
        if (s == AppScreen.vouchers) {
          return isAdmin || isAccountant || can('approve_vouchers');
        }
        // الصناديق والمصروفات + الموظفون والرواتب: للمدير والوكيل والمحاسب فقط.
        if (s == AppScreen.cashboxes || s == AppScreen.employees) {
          return isAdmin || isAccountant;
        }
        // المخازن والتحويلات: للمالك أو من يملك صلاحية manage_warehouses صراحةً فقط.
        if (s == AppScreen.warehouses) {
          return isOwner || (user?.can('manage_warehouses') ?? false);
        }
        // العملات: صلاحية إدارة العملات.
        if (s == AppScreen.currencies) return can('manage_currencies');
        // سجل النشاط: خاص بمدير النظام والوكيل فقط لمراقبة كل الأجهزة (مخفي في الوضع المحلي المستقل).
        if (s == AppScreen.activity) {
          if (standalone) return false;
          return isAdmin;
        }
        // الإعدادات: متاحة لجميع المستخدمين لتخصيص المظهر واللغة والأصوات.
    if (s == AppScreen.settings) {
      return true;
    }
    return true;
    }).toList();
  }
}

typedef _DrawerItems = DrawerItems;

/// حوار البحث السريع من قائمة الثلاث نقاط الرئيسية مع إغلاق وتنظيف سليم للمتحكّم.
class _GlobalSearchDialog extends StatefulWidget {
  final String initialQuery;
  const _GlobalSearchDialog({required this.initialQuery});

  @override
  State<_GlobalSearchDialog> createState() => _GlobalSearchDialogState();
}

class _GlobalSearchDialogState extends State<_GlobalSearchDialog> {
  late final TextEditingController _ctrl =
      TextEditingController(text: widget.initialQuery);

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      key: const ValueKey('home_global_search_dialog'),
      title: Row(
        children: [
          const Icon(Icons.search_rounded, size: 22),
          const SizedBox(width: 8),
          Text(context.tr('بحث سريع')),
        ],
      ),
      content: TextField(
        key: const ValueKey('home_global_search_field'),
        controller: _ctrl,
        autofocus: true,
        textInputAction: TextInputAction.search,
        onSubmitted: (v) => Navigator.of(context).pop(v),
        onChanged: (_) => setState(() {}),
        decoration: InputDecoration(
          hintText: context.tr('البحث في الحسابات والعمليات والمنتجات...'),
          prefixIcon: const Icon(Icons.search_rounded, size: 20),
          suffixIcon: _ctrl.text.isNotEmpty
              ? IconButton(
                  tooltip: context.tr('مسح'),
                  icon: const Icon(Icons.close_rounded, size: 18),
                  onPressed: () {
                    _ctrl.clear();
                    setState(() {});
                  },
                )
              : null,
          border: const OutlineInputBorder(),
        ),
      ),
      actions: [
        if (widget.initialQuery.trim().isNotEmpty)
          TextButton(
            onPressed: () => Navigator.of(context).pop(''),
            child: Text(context.tr('مسح البحث')),
          ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(context.tr('إلغاء', 'Cancel')),
        ),
        FilledButton.icon(
          key: const ValueKey('home_global_search_submit_btn'),
          onPressed: () => Navigator.of(context).pop(_ctrl.text),
          icon: const Icon(Icons.search_rounded, size: 18),
          label: Text(context.tr('بحث')),
        ),
      ],
    );
  }
}
