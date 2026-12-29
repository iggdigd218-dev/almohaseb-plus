import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/accounting.dart';
import '../core/desktop.dart';
import '../core/format.dart';
import '../core/l10n.dart';
import '../core/models.dart';
import '../core/security.dart';
import '../core/sfx.dart';
import '../core/theme.dart';
import '../data/daily_harvest_service.dart';
import '../data/providers.dart';
import '../data/repository.dart' show RepoErpExtension;
import '../data/shift_service.dart';
import 'widgets.dart';

/// فتح نافذة منبثقة أنيقة في وسط الشاشة لتبديل الوردية أو الدخول في وضع الزيارة الآمن.
Future<void> openUsersSwitcherSheet(BuildContext context, WidgetRef ref) async {
  Sfx.click();
  await showDialog<void>(
    context: context,
    builder: (_) => const _QuickUsersSwitchDialog(),
  );
}

/// شاشة إدارة المستخدم والورديات لكل جهاز/عضو.
class UsersScreen extends ConsumerStatefulWidget {
  final int initialTab;
  const UsersScreen({super.key, this.initialTab = 0});

  @override
  ConsumerState<UsersScreen> createState() => _UsersScreenState();
}

class _UsersScreenState extends ConsumerState<UsersScreen>
    with SingleTickerProviderStateMixin {
  late final TabController _tabs;

  @override
  void initState() {
    super.initState();
    _tabs = TabController(length: 2, vsync: this, initialIndex: widget.initialTab);
  }

  @override
  void dispose() {
    _tabs.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final wsMode = ref.watch(workspaceModeProvider).valueOrNull ?? 'standalone';
    final isOwner = ref.watch(isOwnerProvider).valueOrNull ?? true;
    final me = ref.watch(currentUserProvider).valueOrNull;
    final isVisit = ref.watch(isVisitModeProvider);
    final deviceUsersCount =
        ref.watch(deviceUsersProvider).valueOrNull?.length ?? 0;

    final canManageUsers = !isVisit &&
        wsMode != 'member' &&
        (isOwner ||
            wsMode == 'standalone' ||
            me?.role == UserRole.admin ||
            (me?.can('manage_users') ?? false));
    final canAddMoreOnDevice = canManageUsers && deviceUsersCount < 2;

    return Scaffold(
      appBar: AppBar(
        title: Text(context.tr('المستخدمون والورديات')),
        actions: [
          if (canManageUsers &&
              (isOwner || wsMode == 'standalone' || me?.role == UserRole.admin))
            IconButton(
              key: const ValueKey('users_manage_all_btn'),
              tooltip: 'إدارة كل المستخدمين والأجهزة',
              icon: const Icon(Icons.manage_accounts_outlined),
              onPressed: () => _openAllUsersManagerSheet(context, ref),
            ),
          if (canAddMoreOnDevice)
            IconButton(
              key: const ValueKey('users_add_btn'),
              tooltip: 'إضافة المستخدم الثاني على هذا الجهاز',
              icon: const Icon(Icons.person_add_alt_1_rounded),
              onPressed: () => _openUserEditor(context, ref),
            ),
        ],
        bottom: TabBar(
          controller: _tabs,
          tabs: const [
            Tab(icon: Icon(Icons.person_outline_rounded, size: 18), text: 'حسابي'),
            Tab(icon: Icon(Icons.schedule_rounded, size: 18), text: 'سجل الورديات'),
          ],
        ),
      ),
      body: isDesktopLayout(context)
          ? Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 1040),
                child: TabBarView(
                  controller: _tabs,
                  children: [
                    _UsersTab(
                      isVisitMode: isVisit,
                      onAddSecondUser: canAddMoreOnDevice
                          ? () => _openUserEditor(context, ref)
                          : null,
                      onEditSelf: (u) =>
                          _openUserEditor(context, ref, existing: u),
                    ),
                    const _ShiftsHistoryTab(),
                  ],
                ),
              ),
            )
          : TabBarView(
              controller: _tabs,
              children: [
                _UsersTab(
                  isVisitMode: isVisit,
                  onAddSecondUser: canAddMoreOnDevice
                      ? () => _openUserEditor(context, ref)
                      : null,
                  onEditSelf: (u) => _openUserEditor(context, ref, existing: u),
                ),
                const _ShiftsHistoryTab(),
              ],
            ),
    );
  }
}

class _QuickUsersSwitchDialog extends ConsumerWidget {
  const _QuickUsersSwitchDialog();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final usersAsync = ref.watch(deviceUsersProvider);
    final me = ref.watch(currentUserProvider).valueOrNull;
    final isVisit = ref.watch(isVisitModeProvider);
    final activeOp =
        ref.watch(activeShiftOperatorProvider).valueOrNull ?? (isVisit ? null : me);
    final shiftAsync = ref.watch(activeShiftProvider);
    final wsMode = ref.watch(workspaceModeProvider).valueOrNull ?? 'standalone';
    final isOwner = ref.watch(isOwnerProvider).valueOrNull ?? true;
    final ownDevName = (ref.watch(ownDeviceNameProvider).valueOrNull ?? '').trim();
    final repo = ref.read(repoProvider);
    final ownDevId = (repo.deviceId ?? '').trim();

    final canManageUsers = !isVisit &&
        wsMode != 'member' &&
        (isOwner ||
            wsMode == 'standalone' ||
            me?.role == UserRole.admin ||
            (me?.can('manage_users') ?? false));

    return Dialog(
      key: const ValueKey('users_switch_popup_dialog'),
      insetPadding: const EdgeInsets.symmetric(horizontal: 18, vertical: 24),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22)),
      backgroundColor: AppColors.surfaceOf(context),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 440, maxHeight: 620),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 12, 10),
              child: Row(
                children: [
                  Container(
                    width: 38,
                    height: 38,
                    decoration: BoxDecoration(
                      color: AppColors.primaryOf(context).withValues(alpha: .12),
                      borderRadius: BorderRadius.circular(11),
                    ),
                    child: Icon(
                      Icons.switch_account_rounded,
                      color: AppColors.primaryOf(context),
                    ),
                  ),
                  const SizedBox(width: 10),
                  const Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'تبديل الوردية ووضع الزيارة',
                          style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w900),
                        ),
                        Text(
                          'انتقل إلى المستخدم الآخر على هذا الجهاز أو ادخل للمعاينة',
                          style: TextStyle(fontSize: 11.5),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: 'إغلاق',
                    icon: const Icon(Icons.close_rounded, size: 20),
                    onPressed: () => Navigator.pop(context),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(14, 12, 14, 14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (isVisit)
                      Container(
                        key: const ValueKey('popup_visit_mode_card'),
                        width: double.infinity,
                        margin: const EdgeInsets.only(bottom: 12),
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: const Color(0xFFFEF3C7),
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(color: const Color(0xFFF59E0B)),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                const Icon(
                                  Icons.visibility_outlined,
                                  color: Color(0xFFB45309),
                                  size: 18,
                                ),
                                const SizedBox(width: 6),
                                Expanded(
                                  child: Text(
                                    'وضع الزيارة نشط: ${me?.name ?? ''}',
                                    style: const TextStyle(
                                      color: Color(0xFF78350F),
                                      fontWeight: FontWeight.w900,
                                      fontSize: 13,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 4),
                            Text(
                              'وردية «${activeOp?.name ?? 'المشغّل'}» ما زالت مفتوحة، وكل التعديلات محجوبة.',
                              style: const TextStyle(
                                color: Color(0xFF92400E),
                                fontSize: 11.5,
                              ),
                            ),
                            const SizedBox(height: 8),
                            SizedBox(
                              width: double.infinity,
                              child: FilledButton.icon(
                                key: const ValueKey('popup_exit_visit_btn'),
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
                                  Navigator.pop(context);
                                },
                                style: FilledButton.styleFrom(
                                  backgroundColor: const Color(0xFFD97706),
                                ),
                                icon: const Icon(Icons.keyboard_return_rounded, size: 18),
                                label: Text(
                                  'إنهاء الزيارة والعودة إلى ${activeOp?.name ?? 'المشغّل'}',
                                  style: const TextStyle(fontWeight: FontWeight.w800),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    if (shiftAsync.valueOrNull case final WorkShift shift)
                      _ActiveShiftCard(
                        shift: shift,
                        currentUser: activeOp,
                        isVisitMode: isVisit,
                        compact: true,
                      ),
                    usersAsync.when(
                      loading: () => const Padding(
                        padding: EdgeInsets.all(24),
                        child: Center(child: CircularProgressIndicator()),
                      ),
                      error: (e, _) => EmptyState(
                        icon: Icons.error_outline,
                        title: 'تعذّر تحميل مستخدمي الجهاز',
                        message: '$e',
                      ),
                      data: (list) {
                        final otherUsers = list
                            .where((u) =>
                                u.active &&
                                (activeOp?.id == null || u.id != activeOp!.id))
                            .toList();
                        if (otherUsers.isEmpty) {
                          return Container(
                            width: double.infinity,
                            padding: const EdgeInsets.all(14),
                            decoration: BoxDecoration(
                              color: AppColors.surface2Of(context),
                              borderRadius: BorderRadius.circular(14),
                            ),
                            child: Column(
                              children: [
                                Icon(
                                  Icons.person_add_disabled_outlined,
                                  size: 28,
                                  color: AppColors.text3Of(context),
                                ),
                                const SizedBox(height: 6),
                                const Text(
                                  'لا يوجد مستخدم آخر مضاف لهذا الجهاز حالياً',
                                  textAlign: TextAlign.center,
                                  style: TextStyle(
                                    fontWeight: FontWeight.w800,
                                    fontSize: 13.5,
                                  ),
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  'الحد الأقصى مستخدمان اثنان لكل جهاز (بمقعد واحد).',
                                  textAlign: TextAlign.center,
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    color: AppColors.text2Of(context),
                                  ),
                                ),
                                if (canManageUsers && list.length < 2) ...[
                                  const SizedBox(height: 10),
                                  FilledButton.tonalIcon(
                                    onPressed: () {
                                      Navigator.pop(context);
                                      _openUserEditor(context, ref);
                                    },
                                    icon: const Icon(Icons.person_add_alt_1_rounded, size: 18),
                                    label: const Text('إضافة المستخدم الثاني'),
                                  ),
                                ],
                              ],
                            ),
                          );
                        }
                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'المستخدم الآخر على هذا الجهاز',
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w800,
                                color: AppColors.text2Of(context),
                              ),
                            ),
                            const SizedBox(height: 8),
                            for (final u in otherUsers) ...[
                              _SwitchTargetCard(
                                target: u,
                                activeOperatorName: activeOp?.name ?? 'المشغّل الحالي',
                                isVisitMode: isVisit,
                                isCurrentlyVisited: isVisit && me?.id != null && u.id == me!.id,
                                deviceLabel: (u.deviceId.trim().isEmpty || u.deviceId.trim() == ownDevId)
                                    ? (ownDevName.isNotEmpty
                                        ? 'هذا الجهاز ($ownDevName)'
                                        : 'هذا الجهاز')
                                    : 'جهاز: ${u.deviceId.trim()}',
                                onCloseShiftAndSwitch: isVisit
                                    ? null
                                    : () async {
                                        final ok = await _performUserSwitchFlow(
                                          context,
                                          ref,
                                          u,
                                        );
                                        if (ok && context.mounted) {
                                          Navigator.pop(context);
                                        }
                                      },
                                onEnterVisitMode: (isVisit && me?.id != null && u.id == me!.id)
                                    ? null
                                    : () async {
                                        final ok = await _performVisitModeFlow(
                                          context,
                                          ref,
                                          u,
                                          activeOperatorName: activeOp?.name ?? 'المشغّل',
                                        );
                                        if (ok && context.mounted) {
                                          Navigator.pop(context);
                                        }
                                      },
                              ),
                            ],
                          ],
                        );
                      },
                    ),
                  ],
                ),
              ),
            ),
            const Divider(height: 1),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  TextButton.icon(
                    onPressed: () {
                      Navigator.pop(context);
                      Navigator.of(context).push(
                        MaterialPageRoute(builder: (_) => const UsersScreen()),
                      );
                    },
                    icon: const Icon(Icons.manage_accounts_outlined, size: 18),
                    label: const Text('حسابي وسجل الورديات'),
                  ),
                  TextButton(
                    onPressed: () => Navigator.pop(context),
                    child: const Text('إغلاق'),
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

class _SwitchTargetCard extends StatelessWidget {
  final AppUser target;
  final String activeOperatorName;
  final bool isVisitMode;
  final bool isCurrentlyVisited;
  final String deviceLabel;
  final VoidCallback? onCloseShiftAndSwitch;
  final VoidCallback? onEnterVisitMode;

  const _SwitchTargetCard({
    required this.target,
    required this.activeOperatorName,
    this.isVisitMode = false,
    this.isCurrentlyVisited = false,
    this.deviceLabel = '',
    required this.onCloseShiftAndSwitch,
    required this.onEnterVisitMode,
  });

  @override
  Widget build(BuildContext context) {
    final primary = AppColors.primaryOf(context);
    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.card),
        side: BorderSide(color: primary.withValues(alpha: .22)),
      ),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                CircleAvatar(
                  radius: 20,
                  backgroundColor: primary.withValues(alpha: .12),
                  child: Text(target.role.icon, style: const TextStyle(fontSize: 18)),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Flexible(
                            child: Text(
                              target.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 14.5,
                                fontWeight: FontWeight.w900,
                              ),
                            ),
                          ),
                          if (target.password.trim().isNotEmpty ||
                              target.pin.trim().isNotEmpty) ...[
                            const SizedBox(width: 5),
                            Icon(
                              Icons.lock_outline_rounded,
                              size: 14,
                              color: AppColors.text3Of(context),
                            ),
                          ],
                        ],
                      ),
                      Wrap(
                        spacing: 8,
                        runSpacing: 2,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(
                            target.role.label,
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w700,
                              color: primary,
                            ),
                          ),
                          if (deviceLabel.isNotEmpty)
                            Text(
                              '📱 $deviceLabel',
                              style: TextStyle(
                                fontSize: 10.5,
                                color: AppColors.text2Of(context),
                              ),
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                key: ValueKey('switch_close_shift_${target.id ?? target.name}'),
                onPressed: isVisitMode ? null : onCloseShiftAndSwitch,
                icon: const Icon(Icons.task_alt_rounded, size: 18),
                label: const Text(
                  'تسليم وإغلاق الوردية والانتقال',
                  style: TextStyle(fontWeight: FontWeight.w800),
                ),
              ),
            ),
            if (isVisitMode) ...[
              const SizedBox(height: 4),
              Text(
                'أنهِ وضع الزيارة أولاً لتسليم وإغلاق الوردية.',
                style: TextStyle(
                  fontSize: 11,
                  color: AppColors.text3Of(context),
                ),
              ),
            ],
            const SizedBox(height: 8),
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                key: ValueKey('enter_visit_mode_${target.id ?? target.name}'),
                onPressed: (isVisitMode && isCurrentlyVisited) ? null : onEnterVisitMode,
                icon: const Icon(Icons.visibility_outlined, size: 18),
                label: Text(
                  isCurrentlyVisited
                      ? 'وضع الزيارة نشط حالياً لهذا الحساب'
                      : 'دخول في وضع الزيارة (معاينة دون إغلاق وردية $activeOperatorName)',
                  textAlign: TextAlign.center,
                  style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _UsersTab extends ConsumerWidget {
  final bool isVisitMode;
  final VoidCallback? onAddSecondUser;
  final void Function(AppUser user) onEditSelf;

  const _UsersTab({
    required this.isVisitMode,
    required this.onAddSecondUser,
    required this.onEditSelf,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final usersAsync = ref.watch(deviceUsersProvider);
    final me = ref.watch(currentUserProvider).valueOrNull;
    final activeOp = ref.watch(activeShiftOperatorProvider).valueOrNull ??
        (isVisitMode ? null : me);
    final shiftAsync = ref.watch(activeShiftProvider);
    final devicesMap = <String, String>{};
    final isOwner = ref.watch(isOwnerProvider).valueOrNull ?? true;
    final wsMode = ref.watch(workspaceModeProvider).valueOrNull ?? 'standalone';

    if (isOwner && wsMode != 'member') {
      final devs = ref.watch(devicesProvider).valueOrNull ?? const [];
      for (final d in devs) {
        final id = '${d['id'] ?? ''}'.trim();
        final name = '${d['name'] ?? ''}'.trim();
        if (id.isNotEmpty) {
          devicesMap[id] = name.isNotEmpty ? 'جهاز: $name' : 'جهاز: $id';
        }
      }
    }

    return ListView(
      padding: const EdgeInsets.fromLTRB(14, 14, 14, 96),
      children: [
        if (shiftAsync.valueOrNull case final WorkShift shift)
          _ActiveShiftCard(
            shift: shift,
            currentUser: activeOp,
            isVisitMode: isVisitMode,
          ),
        usersAsync.when(
          loading: () => const Padding(
            padding: EdgeInsets.all(32),
            child: Center(child: CircularProgressIndicator()),
          ),
          error: (e, _) => EmptyState(
            icon: Icons.error_outline,
            title: 'تعذّر تحميل بيانات الحساب',
            message: '$e',
          ),
          data: (list) {
            final deviceCount = list.length;
            final selfList = list
                .where((u) => me?.id != null ? u.id == me!.id : u.isMe)
                .toList();

            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  margin: const EdgeInsets.only(bottom: 12),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: AppColors.surface2Of(context),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                      color: AppColors.primaryOf(context).withValues(alpha: .18),
                    ),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        Icons.devices_rounded,
                        size: 20,
                        color: AppColors.primaryOf(context),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'مستخدمو هذا الجهاز: $deviceCount من 2 (مقعد جهاز واحد)',
                              style: const TextStyle(
                                fontWeight: FontWeight.w800,
                                fontSize: 12.5,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              'التحكم مقتصر على حسابك الشخصي فقط؛ ويمكن التبديل للوردية أو وضع الزيارة من اسمك أعلى القائمة الجانبية، والصلاحيات تُدار من «إدارة الأجهزة».',
                              style: TextStyle(
                                fontSize: 11,
                                color: AppColors.text2Of(context),
                                height: 1.4,
                              ),
                            ),
                          ],
                        ),
                      ),
                      if (onAddSecondUser != null) ...[
                        const SizedBox(width: 8),
                        FilledButton.tonalIcon(
                          key: const ValueKey('users_add_inline_btn'),
                          onPressed: onAddSecondUser,
                          icon: const Icon(Icons.person_add_alt_1_rounded, size: 17),
                          label: const Text('إضافة', style: TextStyle(fontSize: 12)),
                        ),
                      ],
                    ],
                  ),
                ),
                if (selfList.isEmpty)
                  const EmptyState(
                    icon: Icons.person_outline,
                    title: 'لا توجد بيانات حساب مطابقة',
                    message: 'افتح التبديل من القائمة الجانبية لاختيار حسابك.',
                  )
                else
                  for (final u in selfList)
                    _UserCardTile(
                      user: u,
                      isCurrent: true,
                      canEditSelf: !isVisitMode &&
                          (me?.id != null ? u.id == me!.id : u.isMe),
                      deviceLabel: u.deviceId.trim().isEmpty
                          ? ''
                          : (devicesMap[u.deviceId.trim()] ??
                              'جهاز: ${u.deviceId.trim()}'),
                      onEditTap: () => onEditSelf(u),
                    ),
              ],
            );
          },
        ),
      ],
    );
  }
}

class _ActiveShiftCard extends ConsumerWidget {
  final WorkShift shift;
  final AppUser? currentUser;
  final bool isVisitMode;
  final bool compact;

  const _ActiveShiftCard({
    required this.shift,
    required this.currentUser,
    this.isVisitMode = false,
    this.compact = false,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final repo = ref.read(repoProvider);
    final currencies = ref.watch(currenciesProvider).valueOrNull ?? kDefaultCurrencies;
    final st = ref.watch(settingsProvider).valueOrNull ?? const <String, String>{};
    final defCode = (st['defaultCurrency'] ?? 'YER').trim();
    final cur = currencies.isNotEmpty
        ? currencies.firstWhere(
            (c) => c.code == defCode,
            orElse: () => currencies.first,
          )
        : kDefaultCurrencies.first;

    final userName = (currentUser?.name.trim().isNotEmpty == true)
        ? currentUser!.name.trim()
        : (shift.userName.isNotEmpty ? shift.userName : 'المشغّل الحالي');
    final role = currentUser?.role ?? UserRole.cashier;

    return Container(
      margin: const EdgeInsets.only(bottom: 14),
      padding: EdgeInsets.all(compact ? 11 : 14),
      decoration: BoxDecoration(
        color: AppColors.surfaceOf(context),
        borderRadius: BorderRadius.circular(AppRadius.card),
        boxShadow: AppShadows.card(Theme.of(context).colorScheme),
        border: Border.all(
          color: AppColors.primaryOf(context).withValues(alpha: .28),
        ),
      ),
      child: FutureBuilder<ShiftMetrics>(
        future: repo.database.then(
          (db) => ShiftService.computeShiftMetrics(db, shift),
        ),
        builder: (ctx, snap) {
          final m = snap.data ?? const ShiftMetrics();
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  CircleAvatar(
                    radius: compact ? 18 : 20,
                    backgroundColor:
                        AppColors.primaryOf(ctx).withValues(alpha: .14),
                    child: Text(role.icon, style: const TextStyle(fontSize: 18)),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Flexible(
                              child: Text(
                                userName,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 14.5,
                                  fontWeight: FontWeight.w900,
                                ),
                              ),
                            ),
                            const SizedBox(width: 6),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 7, vertical: 2),
                              decoration: BoxDecoration(
                                color: const Color(0xFF10B981)
                                    .withValues(alpha: .14),
                                borderRadius: BorderRadius.circular(8),
                              ),
                              child: const Text(
                                'وردية مفتوحة',
                                style: TextStyle(
                                  color: Color(0xFF059669),
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w800,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '${role.label} • بدأت ${Fmt.clock(shift.openedAt.isUtc ? shift.openedAt.toLocal() : shift.openedAt)}'
                          '${shift.plannedEndAt.isNotEmpty ? ' • تنبيه اختياري ${shift.plannedEndAt}' : ''}',
                          style: TextStyle(
                            fontSize: 11.5,
                            color: AppColors.text2Of(ctx),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                decoration: BoxDecoration(
                  color: AppColors.surface2Of(ctx),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'صافي مبيعات الوردية',
                            style: TextStyle(
                              fontSize: 11,
                              color: AppColors.text3Of(ctx),
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '${Fmt.money(m.netSales, cur.decimal)} ${cur.symbol}',
                            style: TextStyle(
                              fontSize: 14.5,
                              fontWeight: FontWeight.w900,
                              color: AppColors.primaryOf(ctx),
                            ),
                          ),
                        ],
                      ),
                    ),
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        Text(
                          'عدد الفواتير',
                          style: TextStyle(
                            fontSize: 11,
                            color: AppColors.text3Of(ctx),
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '${m.invoiceCount} عملية',
                          style: const TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              if (!compact && !isVisitMode) ...[
                const SizedBox(height: 10),
                SizedBox(
                  width: double.infinity,
                  child: OutlinedButton.icon(
                    key: const ValueKey('close_current_shift_btn'),
                    onPressed: () => _closeCurrentShiftDialog(ctx, ref, cur),
                    icon: const Icon(Icons.task_alt_rounded, size: 18),
                    label: const Text(
                      'إغلاق الوردية الحالية وإصدار الملخص',
                      style: TextStyle(fontWeight: FontWeight.w800),
                    ),
                  ),
                ),
              ],
            ],
          );
        },
      ),
    );
  }
}

class _UserCardTile extends StatelessWidget {
  final AppUser user;
  final bool isCurrent;
  final bool canEditSelf;
  final String deviceLabel;
  final VoidCallback? onEditTap;

  const _UserCardTile({
    required this.user,
    required this.isCurrent,
    required this.canEditSelf,
    this.deviceLabel = '',
    this.onEditTap,
  });

  @override
  Widget build(BuildContext context) {
    final primary = AppColors.primaryOf(context);
    return Card(
      key: ValueKey('user_self_card_${user.id ?? user.name}'),
      margin: const EdgeInsets.only(bottom: 10),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.card),
        side: isCurrent
            ? BorderSide(color: primary, width: 1.5)
            : BorderSide.none,
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 11, 12, 11),
        child: Row(
          children: [
            CircleAvatar(
              radius: 21,
              backgroundColor: isCurrent
                  ? primary.withValues(alpha: .16)
                  : AppColors.surface2Of(context),
              child: Text(user.role.icon, style: const TextStyle(fontSize: 18)),
            ),
            const SizedBox(width: 11),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          user.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 14.5,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                      ),
                      if (isCurrent) ...[
                        const SizedBox(width: 6),
                        Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 7, vertical: 2),
                          decoration: BoxDecoration(
                            color: primary,
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: const Text(
                            'حسابي النشط',
                            style: TextStyle(
                              color: Colors.white,
                              fontSize: 10,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                        ),
                      ],
                      if (user.locked || user.pin.isNotEmpty) ...[
                        const SizedBox(width: 4),
                        Icon(
                          Icons.lock_outline_rounded,
                          size: 14,
                          color: AppColors.text3Of(context),
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 3),
                  Wrap(
                    spacing: 8,
                    runSpacing: 2,
                    children: [
                      Text(
                        user.role.label,
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w700,
                          color: primary,
                        ),
                      ),
                      if (deviceLabel.isNotEmpty)
                        Text(
                          '📱 $deviceLabel',
                          style: TextStyle(
                            fontSize: 11,
                            color: AppColors.text2Of(context),
                          ),
                        ),
                      if (user.shiftEndTime.isNotEmpty)
                        Text(
                          '⏰ تنبيه اختياري ${user.shiftEndTime}',
                          style: TextStyle(
                            fontSize: 11,
                            color: AppColors.text2Of(context),
                          ),
                        ),
                    ],
                  ),
                ],
              ),
            ),
            if (canEditSelf && onEditTap != null)
              IconButton(
                key: ValueKey('user_self_edit_btn_${user.id ?? user.name}'),
                tooltip: 'تعديل إعدادات حسابي',
                icon: const Icon(Icons.edit_outlined, size: 19),
                onPressed: onEditTap,
              ),
          ],
        ),
      ),
    );
  }
}

class _ShiftsHistoryTab extends ConsumerWidget {
  const _ShiftsHistoryTab();

  Future<void> _closeAllPendingShifts(BuildContext context, WidgetRef ref) async {
    final ok = await confirmDialog(
      context,
      title: 'إغلاق جماعي للورديات المعلّقة',
      message: 'هل تريد إغلاق كافة الورديات المفتوحة أو المعلّقة وإصدار تسوياتها؟',
      confirmText: 'إغلاق جماعي',
      danger: true,
    );
    if (!ok) return;
    try {
      final repo = ref.read(repoProvider);
      final shifts = await ShiftService.listShifts(repo, limit: 200);
      int closedCount = 0;
      for (final s in shifts) {
        if (s.status == 'open' || s.status == 'parked' || (s.closedAt?.isEmpty ?? true)) {
          await ShiftService.closeShiftById(repo, s.id!);
          closedCount++;
        }
      }
      ref.invalidate(shiftsHistoryProvider);
      ref.invalidate(activeShiftProvider);
      if (context.mounted) {
        showSnack(context, 'تم إغلاق $closedCount وردية معلّقة بنجاح ✅');
      }
    } catch (e) {
      if (context.mounted) {
        showSnack(context, 'تعذّر الإغلاق الجماعي: $e', error: true);
      }
    }
  }

  Future<void> _closeParkedShift(
    BuildContext context,
    WidgetRef ref,
    WorkShift shift,
  ) async {
    if (ref.read(isVisitModeProvider)) {
      showSnack(context, 'وضع الزيارة للمعاينة فقط — أنهِ الزيارة لإغلاق الوردية', error: true);
      return;
    }
    if (shift.id == null) return;
    final repo = ref.read(repoProvider);
    final db = await repo.database;
    final currencies =
        ref.read(currenciesProvider).valueOrNull ?? kDefaultCurrencies;
    final st = ref.read(settingsProvider).valueOrNull ?? const <String, String>{};
    final defCode = (st['defaultCurrency'] ?? 'YER').trim();
    final cur = currencies.isNotEmpty
        ? currencies.firstWhere(
            (c) => c.code == defCode,
            orElse: () => currencies.first,
          )
        : kDefaultCurrencies.first;
    final cashboxes = await repo.cashboxes().catchError((_) => const <Cashbox>[]);
    int? selectedCashboxId = cashboxes.isNotEmpty ? cashboxes.first.id : null;
    var metrics = await ShiftService.computeShiftMetrics(
      db,
      shift,
      cashboxId: selectedCashboxId,
      currencies: currencies,
      defaultCurrency: defCode,
    );
    if (!context.mounted) return;

    var notes = '';
    final actualCtrl = TextEditingController();
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) => AlertDialog(
          title: Text('إغلاق الوردية المعلّقة (${shift.userName})'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Text(
                  'سيتم احتساب صافي المبيعات الفعلي لهذه الوردية وإغلاقها نهائياً.',
                  style: TextStyle(fontSize: 13, height: 1.45),
                ),
                const SizedBox(height: 10),
                _ShiftZReportReconciliationBox(
                  metrics: metrics,
                  cur: cur,
                  cashboxes: cashboxes,
                  selectedCashboxId: selectedCashboxId,
                  actualCashCtrl: actualCtrl,
                  onCashboxChanged: (cid) async {
                    selectedCashboxId = cid;
                    final nextM = await ShiftService.computeShiftMetrics(
                      db,
                      shift,
                      cashboxId: cid,
                      currencies: currencies,
                      defaultCurrency: defCode,
                    );
                    if (ctx.mounted) setS(() => metrics = nextM);
                  },
                  onActualChanged: () => setS(() {}),
                ),
                const SizedBox(height: 10),
                TextField(
                  onChanged: (v) => notes = v.trim(),
                  decoration: const InputDecoration(
                    labelText: 'ملاحظات الإغلاق (اختياري)',
                    border: OutlineInputBorder(),
                    isDense: true,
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
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('إغلاق الوردية'),
            ),
          ],
        ),
      ),
    );
    final actualRaw = actualCtrl.text.trim();
    actualCtrl.dispose();
    if (confirmed != true || !context.mounted) return;
    final actualCash =
        actualRaw.isEmpty ? null : Fmt.parseAmount(actualRaw);
    try {
      final res = await ShiftService.closeShiftById(
        repo,
        shift.id!,
        notes: notes,
        cashboxId: selectedCashboxId,
        actualCash: actualCash,
      );
      ref.invalidate(activeShiftProvider);
      ref.invalidate(shiftsHistoryProvider);
      bump(ref);
      Sfx.success();
      if (context.mounted) {
        showSnack(
          context,
          res != null
              ? 'تم إغلاق وردية ${res.userName} (${res.invoiceCount} عملية) ✅'
              : 'تم إغلاق الوردية المعلّقة ✅',
        );
      }
    } catch (e) {
      if (context.mounted) {
        showSnack(context, 'تعذّر إغلاق الوردية: $e', error: true);
      }
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final repo = ref.read(repoProvider);
    final shiftsAsync = ref.watch(shiftsHistoryProvider);
    final currencies = ref.watch(currenciesProvider).valueOrNull ?? kDefaultCurrencies;
    final st = ref.watch(settingsProvider).valueOrNull ?? const <String, String>{};
    final isVisit = ref.watch(isVisitModeProvider);
    final isOwner = ref.watch(isOwnerProvider).valueOrNull ?? false;
    final activeOp = ref.watch(activeShiftOperatorProvider).valueOrNull ??
        ref.watch(currentUserProvider).valueOrNull;
    final defCode = (st['defaultCurrency'] ?? 'YER').trim();
    final cur = currencies.isNotEmpty
        ? currencies.firstWhere(
            (c) => c.code == defCode,
            orElse: () => currencies.first,
          )
        : kDefaultCurrencies.first;

    return shiftsAsync.when(
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (e, _) => EmptyState(
        icon: Icons.error_outline,
        title: 'تعذّر تحميل سجل الورديات',
        message: '$e',
      ),
      data: (list) {
        if (list.isEmpty) {
          return const EmptyState(
            icon: Icons.schedule_rounded,
            title: 'لا توجد ورديات مسجلة بعد',
            message: 'تُفتح وردية تلقائياً عند تسجيل المبيعات أو التبديل بين المستخدمين.',
          );
        }
        final hasOpenOrParked = list.any((s) => s.status == 'open' || s.status == 'parked' || s.closedAt.isEmpty);
        return ListView.builder(
          padding: const EdgeInsets.fromLTRB(14, 14, 14, 80),
          itemCount: list.length + (hasOpenOrParked ? 1 : 0),
          itemBuilder: (ctx, idx) {
            if (hasOpenOrParked && idx == 0) {
              return Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: OutlinedButton.icon(
                  onPressed: () => _closeAllPendingShifts(ctx, ref),
                  icon: const Icon(Icons.done_all_rounded, size: 18),
                  label: const Text('إغلاق جماعي للورديات المعلّقة'),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: AppColors.dangerOf(ctx),
                    side: BorderSide(color: AppColors.dangerOf(ctx).withValues(alpha: 0.5)),
                  ),
                ),
              );
            }
            final itemIndex = hasOpenOrParked ? idx - 1 : idx;
            final s = list[itemIndex];
              return Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: OutlinedButton.icon(
                  onPressed: () => _closeAllPendingShifts(context, ref),
                  icon: const Icon(Icons.done_all_rounded, size: 18),
                  label: const Text('إغلاق جماعي للورديات المعلّقة'),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: AppColors.dangerOf(context),
                    side: BorderSide(color: AppColors.dangerOf(context).withValues(alpha: 0.5)),
                  ),
                ),
              );
            }

            final s = list[i];
            final (badgeColor, badgeBg) = switch (s.status) {
              'open' => (
                  const Color(0xFF059669),
                  const Color(0xFF10B981).withValues(alpha: .14),
                ),
              'parked' => (
                  const Color(0xFFD97706),
                  const Color(0xFFF59E0B).withValues(alpha: .14),
                ),
              _ => (
                  AppColors.text2Of(ctx),
                  AppColors.surface2Of(ctx),
                ),
            };
            final openedLocal = s.openedAt.isUtc ? s.openedAt.toLocal() : s.openedAt;
            final closedLocal = s.closedAt == null
                ? null
                : (s.closedAt!.isUtc ? s.closedAt!.toLocal() : s.closedAt!);
            final isLiveShift = s.status == 'open' || s.status == 'parked';
            final canCloseParked = !isVisit &&
                s.status == 'parked' &&
                s.id != null &&
                (isOwner ||
                    activeOp?.role == UserRole.admin ||
                    activeOp?.role == UserRole.agent ||
                    (s.userId != null && s.userId == activeOp?.id));

            Widget buildSummaryText(double netSales, int invCount) => Text(
                  'صافي المبيعات: ${Fmt.money(netSales, cur.decimal)} ${cur.symbol}  •  $invCount عملية',
                  style: TextStyle(
                    fontWeight: FontWeight.w700,
                    color: AppColors.primaryOf(ctx),
                    fontSize: 12.5,
                  ),
                );

            return Card(
              child: Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            s.userName.isNotEmpty ? s.userName : 'مستخدم',
                            style: const TextStyle(
                              fontWeight: FontWeight.w800,
                              fontSize: 14.5,
                            ),
                          ),
                        ),
                        Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 8, vertical: 3),
                          decoration: BoxDecoration(
                            color: badgeBg,
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Text(
                            s.statusLabel,
                            style: TextStyle(
                              color: badgeColor,
                              fontSize: 11,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    if (isLiveShift)
                      FutureBuilder<ShiftMetrics>(
                        future: repo.database.then(
                          (db) => ShiftService.computeShiftMetrics(db, s),
                        ),
                        builder: (_, snap) {
                          final m = snap.data;
                          return buildSummaryText(
                            m?.netSales ?? s.netSales,
                            m?.invoiceCount ?? s.invoiceCount,
                          );
                        },
                      )
                    else
                      buildSummaryText(s.netSales, s.invoiceCount),
                    const SizedBox(height: 3),
                    Text(
                      'بدأت: ${Fmt.dateTime(openedLocal)}'
                      '${closedLocal != null ? '  ←  أُغلقت: ${Fmt.clock(closedLocal)}' : ''}',
                      style: TextStyle(
                        fontSize: 11.5,
                        color: AppColors.text2Of(ctx),
                      ),
                    ),
                    if (s.handoverToUserName.trim().isNotEmpty)
                      Text(
                        'تسليم إلى: ${s.handoverToUserName}',
                        style: TextStyle(
                          fontSize: 11.5,
                          color: AppColors.text2Of(ctx),
                        ),
                      ),
                    if (s.notes.trim().isNotEmpty)
                      Text(
                        'ملاحظة: ${s.notes}',
                        style: TextStyle(
                          fontSize: 11,
                          color: AppColors.text3Of(ctx),
                        ),
                      ),
                    if (canCloseParked) ...[
                      const SizedBox(height: 8),
                      Align(
                        alignment: AlignmentDirectional.centerEnd,
                        child: OutlinedButton.icon(
                          key: ValueKey('close_parked_shift_${s.id}'),
                          onPressed: () => _closeParkedShift(context, ref, s),
                          icon: const Icon(Icons.task_alt_rounded, size: 17),
                          label: const Text('إغلاق الوردية'),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }
}

/// التحقق من بيانات دخول المستخدم الهدف (كلمة المرور أو رمز PIN أو الحماية البديلة للمدير).
Future<bool> _verifyTargetUserCredentials(
  BuildContext context,
  WidgetRef ref,
  AppUser target, {
  required String actionTitle,
}) async {
  final hasPassword = target.password.trim().isNotEmpty;
  final hasPin = target.pin.trim().isNotEmpty;
  if (hasPassword || hasPin) {
    if (!context.mounted) return false;
    final verified = await showDialog<bool>(
      context: context,
      builder: (_) => _VerifyTargetCredentialsDialog(
        target: target,
        actionTitle: actionTitle,
        requiresPassword: hasPassword && !hasPin,
        requiresPin: hasPin,
        allowEitherPasswordOrPin: hasPassword && hasPin,
      ),
    );
    return verified == true;
  }

  // لا يُسمح بتجاوز المصادقة لأي حساب عند غياب PIN وكلمة المرور (Fail-Closed).
  final repo = ref.read(repoProvider);
  final isPrivileged =
      target.role == UserRole.admin || target.role == UserRole.agent;
  if (await repo.hasAdminFallbackPassword()) {
    if (!context.mounted) return false;
    final ctrl = TextEditingController();
    final verified = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(actionTitle),
        content: TextField(
          controller: ctrl,
          obscureText: true,
          autofocus: true,
          decoration: InputDecoration(
            labelText: isPrivileged
                ? 'أدخل كلمة مرور الحساب / المنشأة'
                : 'أدخل كلمة مرور المنشأة لتأكيد العملية',
            border: const OutlineInputBorder(),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('إلغاء'),
          ),
          FilledButton(
            onPressed: () async {
              final ok = await repo.verifyAdminFallbackPassword(ctrl.text.trim());
              if (!ctx.mounted) return;
              if (!ok) {
                Sfx.reject();
                showSnack(ctx, 'كلمة المرور غير صحيحة', error: true);
                return;
              }
              Navigator.pop(ctx, true);
            },
            child: const Text('تأكيد'),
          ),
        ],
      ),
    );
    ctrl.dispose();
    return verified == true;
  }
  if (await Security.biometricsAvailable()) {
    final ok = await Security.authenticate(reason: actionTitle);
    if (!ok && context.mounted) {
      Sfx.reject();
      showSnack(
        context,
        isPrivileged ? 'لم ينجح التحقق الأمني للمدير' : 'لم ينجح التحقق الأمني',
        error: true,
      );
    }
    return ok;
  }
  if (context.mounted) {
    Sfx.reject();
    showSnack(
      context,
      isPrivileged
          ? 'حساب المدير غير مؤمّن — عيّن رمز PIN أو كلمة مرور أولاً'
          : 'حساب «${target.name}» غير مؤمّن — عيّن رمز PIN أو كلمة مرور أولاً',
      error: true,
    );
  }
  return false;
}

class _VerifyTargetCredentialsDialog extends StatefulWidget {
  final AppUser target;
  final String actionTitle;
  final bool requiresPassword;
  final bool requiresPin;
  final bool allowEitherPasswordOrPin;

  const _VerifyTargetCredentialsDialog({
    required this.target,
    required this.actionTitle,
    required this.requiresPassword,
    required this.requiresPin,
    this.allowEitherPasswordOrPin = false,
  });

  @override
  State<_VerifyTargetCredentialsDialog> createState() =>
      _VerifyTargetCredentialsDialogState();
}

class _VerifyTargetCredentialsDialogState
    extends State<_VerifyTargetCredentialsDialog> {
  final _ctrl = TextEditingController();

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final label = widget.allowEitherPasswordOrPin
        ? 'أدخل رمز PIN أو كلمة مرور ${widget.target.name}'
        : (widget.requiresPassword
            ? 'أدخل كلمة مرور ${widget.target.name}'
            : 'أدخل رمز PIN لـ ${widget.target.name}');
    return AlertDialog(
      title: Text(widget.actionTitle),
      content: TextField(
        controller: _ctrl,
        obscureText: true,
        autofocus: true,
        keyboardType: (widget.requiresPin && !widget.allowEitherPasswordOrPin)
            ? TextInputType.number
            : TextInputType.text,
        decoration: InputDecoration(
          labelText: label,
          border: const OutlineInputBorder(),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: const Text('إلغاء'),
        ),
        FilledButton(
          onPressed: () {
            final raw = _ctrl.text.trim();
            final pinOk = widget.target.pin.trim().isNotEmpty &&
                Security.verifySecret(raw, widget.target.pin);
            final pwOk = widget.target.password.trim().isNotEmpty &&
                Security.verifySecret(raw, widget.target.password);
            final ok = pinOk || pwOk;
            if (!ok) {
              Sfx.reject();
              showSnack(context, 'بيانات التحقق غير صحيحة', error: true);
              return;
            }
            Navigator.pop(context, true);
          },
          child: const Text('تأكيد'),
        ),
      ],
    );
  }
}

/// دخول في وضع الزيارة الآمن (معاينة للقراءة فقط بدون إغلاق وردية المشغّل الفعلي).
Future<bool> _performVisitModeFlow(
  BuildContext context,
  WidgetRef ref,
  AppUser target, {
  required String activeOperatorName,
}) async {
  final ok = await _verifyTargetUserCredentials(
    context,
    ref,
    target,
    actionTitle: 'تأكيد وضع الزيارة إلى ${target.name}',
  );
  if (!ok || !context.mounted) return false;

  final repo = ref.read(repoProvider);
  repo.enterVisitMode(target);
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

  if (context.mounted) {
    showSnack(
      context,
      'تم الدخول في وضع الزيارة لـ «${target.name}» (للعرض فقط) — وردية «$activeOperatorName» ما زالت مفتوحة 👁️',
    );
  }
  return true;
}

/// التحقق من تفويض إغلاق وردية المشغّل الحالي أو مغادرة جلسته دون التسبب في قفل المدير:
/// - إذا كان المشغّل الحالي مديراً أو وكيلاً: يلزم تفويضه الشخصي أو الحماية البديلة دائماً.
/// - إذا كان الهدف مديراً تم التحقق منه للتو في الخطوة الأولى وكان المشغّل الحالي موظفاً: يكفي تحقق المدير.
/// - عند الانتقال بين موظفين مع وجود وردية مفتوحة لموظف بلا PIN/كلمة مرور: يُسمح بتفويض المدير أو كلمة مرور المنشأة أو البصمة، مع البقاء Fail-Closed.
Future<bool> _verifyHandoverCloseAuthorization(
  BuildContext context,
  WidgetRef ref, {
  required AppUser activeOp,
  required AppUser target,
  required bool hasOpenShift,
}) async {
  final activeIsPrivileged =
      activeOp.role == UserRole.admin || activeOp.role == UserRole.agent;
  if (activeIsPrivileged) {
    return _verifyTargetUserCredentials(
      context,
      ref,
      activeOp,
      actionTitle: 'تفويض إغلاق وردية ${activeOp.name}',
    );
  }

  // المدير (Target Admin) الذي اجتاز مصادقة الخطوة الأولى يملك تفويضاً كاملاً لإغلاق وردية موظف مفتوحة.
  if (target.role == UserRole.admin) {
    return true;
  }

  final hasOwnSecret = activeOp.pin.trim().isNotEmpty ||
      activeOp.password.trim().isNotEmpty;
  if (hasOwnSecret) {
    return _verifyTargetUserCredentials(
      context,
      ref,
      activeOp,
      actionTitle: 'تفويض إغلاق وردية ${activeOp.name}',
    );
  }

  if (!hasOpenShift) {
    return true;
  }

  // وردية مفتوحة لموظف بلا PIN/كلمة مرور عند الانتقال لموظف آخر: نطلب تفويض المنشأة أو مدير الجهاز أو البصمة.
  final repo = ref.read(repoProvider);
  if (await repo.hasAdminFallbackPassword()) {
    if (!context.mounted) return false;
    return _verifyTargetUserCredentials(
      context,
      ref,
      activeOp,
      actionTitle: 'تفويض إغلاق وردية ${activeOp.name}',
    );
  }

  final deviceAdmins = (await repo.usersForDevice())
      .where((u) =>
          u.role == UserRole.admin &&
          (u.pin.trim().isNotEmpty || u.password.trim().isNotEmpty))
      .toList();
  if (deviceAdmins.isNotEmpty) {
    if (!context.mounted) return false;
    return _verifyTargetUserCredentials(
      context,
      ref,
      deviceAdmins.first,
      actionTitle: 'تفويض المدير لإغلاق وردية ${activeOp.name}',
    );
  }

  // في جهاز العضو (mode == 'member'): تستبعد usersForDevice() حسابات admin،
  // فإذا غابت البصمة وكلمة مرور المنشأة البديلة وكان المشغّل الهدف مؤمّناً
  // وموثّقاً في الخطوة الأولى، نُجيز تسليم الوردية المفتوحة بدلاً من قفل الجهاز.
  final wsMode = await repo.workspaceMode();
  final isOwner = await repo.isWorkspaceOwner();
  final targetHasOwnSecret =
      target.pin.trim().isNotEmpty || target.password.trim().isNotEmpty;
  if (wsMode == 'member' &&
      !isOwner &&
      targetHasOwnSecret &&
      !(await Security.biometricsAvailable())) {
    return true;
  }

  if (!context.mounted) return false;
  return _verifyTargetUserCredentials(
    context,
    ref,
    activeOp,
    actionTitle: 'تفويض إغلاق وردية ${activeOp.name}',
  );
}

/// تدفق التسليم الأساسي: التحقق من بيانات الهدف وتفويض المشغّل الحالي ثم إغلاق الوردية الحالية والانتقال للمستخدم الآخر.
Future<bool> _performUserSwitchFlow(
  BuildContext context,
  WidgetRef ref,
  AppUser target,
) async {
  final repo = ref.read(repoProvider);
  if (repo.isVisitMode) {
    if (context.mounted) {
      showSnack(context, 'أنهِ وضع الزيارة أولاً لتسليم وإغلاق الوردية', error: true);
    }
    return false;
  }
  final activeOp = await repo.activeShiftOperatorUser();
  if (!context.mounted) return false;
  if (activeOp?.id != null && target.id == activeOp!.id) return false;

  final ok = await _verifyTargetUserCredentials(
    context,
    ref,
    target,
    actionTitle: 'تأكيد الانتقال إلى ${target.name}',
  );
  if (!ok || !context.mounted) return false;

  var notes = '';
  final db = await repo.database;
  final wsId = repo.requireWorkspaceId;
  final devId = repo.deviceId ?? '';
  WorkShift? openPrev;
  ShiftMetrics? prevMetrics;
  if (activeOp != null) {
    openPrev = await ShiftService.getOpenShift(
      db,
      workspaceId: wsId,
      deviceId: devId,
      userId: activeOp.id,
    );
    if (openPrev != null) {
      prevMetrics = await ShiftService.computeShiftMetrics(db, openPrev);
    }
  }
  if (!context.mounted) return false;

  // التحقق من تفويض المشغّل الحالي قبل إغلاق ورديته المفتوحة أو مغادرة حساب محمي.
  if (activeOp != null &&
      activeOp.id != target.id &&
      (openPrev != null ||
          activeOp.role == UserRole.admin ||
          activeOp.role == UserRole.agent ||
          activeOp.pin.trim().isNotEmpty ||
          activeOp.password.trim().isNotEmpty)) {
    final activeAuthed = await _verifyHandoverCloseAuthorization(
      context,
      ref,
      activeOp: activeOp,
      target: target,
      hasOpenShift: openPrev != null,
    );
    if (!activeAuthed || !context.mounted) return false;
  }
  final currencies = ref.read(currenciesProvider).valueOrNull ?? kDefaultCurrencies;
  final st = ref.read(settingsProvider).valueOrNull ?? const <String, String>{};
  final defCode = (st['defaultCurrency'] ?? 'YER').trim();
  final cur = currencies.isNotEmpty
      ? currencies.firstWhere(
          (c) => c.code == defCode,
          orElse: () => currencies.first,
        )
      : kDefaultCurrencies.first;

  final cashboxes =
      openPrev != null ? await repo.cashboxes().catchError((_) => const <Cashbox>[]) : const <Cashbox>[];
  int? selectedCashboxId;
  final actualCtrl = TextEditingController();

  if (!context.mounted) {
    actualCtrl.dispose();
    return false;
  }
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setS) => AlertDialog(
        title: Text('تسليم وإغلاق الوردية ← ${target.name}'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (activeOp != null && openPrev != null)
                Container(
                  width: double.infinity,
                  margin: const EdgeInsets.only(bottom: 10),
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: AppColors.surface2Of(ctx),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'إغلاق وردية ${activeOp.name} وبدء دوام جديد لـ ${target.name}',
                        style: const TextStyle(
                            fontWeight: FontWeight.w800, fontSize: 12.5),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        'الصافي: ${Fmt.money(prevMetrics?.netSales ?? 0, cur.decimal)} ${cur.symbol} • ${prevMetrics?.invoiceCount ?? 0} عملية',
                        style: TextStyle(
                          fontSize: 12,
                          color: AppColors.primaryOf(ctx),
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ],
                  ),
                ),
              if (openPrev != null && prevMetrics != null) ...[
                _ShiftZReportReconciliationBox(
                  metrics: prevMetrics!,
                  cur: cur,
                  cashboxes: cashboxes,
                  selectedCashboxId: selectedCashboxId,
                  actualCashCtrl: actualCtrl,
                  onCashboxChanged: (cid) async {
                    selectedCashboxId = cid;
                    final nextM = await ShiftService.computeShiftMetrics(
                      db,
                      openPrev!,
                      cashboxId: cid,
                      currencies: currencies,
                      defaultCurrency: defCode,
                    );
                    if (ctx.mounted) setS(() => prevMetrics = nextM);
                  },
                  onActualChanged: () => setS(() {}),
                ),
                const SizedBox(height: 10),
              ],
              const Text(
                'سيتم إغلاق الوردية الحالية نهائياً واعتمادها ثم فتح وردية جديدة نظيفة للمستخدم القادم.',
                style: TextStyle(fontSize: 12.5, height: 1.45),
              ),
              const SizedBox(height: 10),
              TextField(
                onChanged: (v) => notes = v.trim(),
                decoration: const InputDecoration(
                  labelText: 'ملاحظات التسليم (اختياري)',
                  isDense: true,
                  border: OutlineInputBorder(),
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
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('إغلاق والانتقال الآن'),
          ),
        ],
      ),
    ),
  );
  final actualRaw = actualCtrl.text.trim();
  actualCtrl.dispose();
  if (confirmed != true) return false;
  final actualCash =
      actualRaw.isEmpty ? null : Fmt.parseAmount(actualRaw);

  try {
    final res = await ShiftService.switchUserWithHandover(
      repo,
      targetUser: target,
      closePreviousShift: true,
      notes: notes,
      cashboxId: selectedCashboxId,
      actualCash: actualCash,
    );
    await DailyHarvestService.syncNativeSchedule(repo);
    ref.invalidate(isVisitModeProvider);
    ref.invalidate(visitModeUserProvider);
    ref.invalidate(currentUserProvider);
    ref.invalidate(activeShiftOperatorProvider);
    ref.invalidate(effectivePermissionsProvider);
    ref.invalidate(deviceRoleProvider);
    ref.invalidate(activeShiftProvider);
    ref.invalidate(shiftsHistoryProvider);
    ref.invalidate(deviceUsersProvider);
    bump(ref);
    Sfx.success();
    if (context.mounted) {
      showSnack(
        context,
        res.notificationTitle.isNotEmpty
            ? 'تم الانتقال إلى ${target.name} • ${res.notificationBody}'
            : 'تم إغلاق الوردية والانتقال إلى ${target.name} بنجاح ✅',
      );
    }
    return true;
  } catch (e) {
    if (context.mounted) {
      showSnack(context, 'تعذّر الانتقال: $e', error: true);
    }
    return false;
  }
}

Future<void> _closeCurrentShiftDialog(
  BuildContext context,
  WidgetRef ref,
  CurrencyDef cur,
) async {
  if (ref.read(isVisitModeProvider)) {
    showSnack(context, 'وضع الزيارة للمعاينة فقط — أنهِ الزيارة لإغلاق الوردية', error: true);
    return;
  }
  final repo = ref.read(repoProvider);
  final db = await repo.database;
  final me = await repo.activeShiftOperatorUser();
  final openShift = me == null
      ? null
      : await ShiftService.getOpenShift(
          db,
          workspaceId: repo.requireWorkspaceId,
          deviceId: repo.deviceId ?? '',
          userId: me.id,
        );
  final cashboxes =
      openShift != null ? await repo.cashboxes().catchError((_) => const <Cashbox>[]) : const <Cashbox>[];
  int? selectedCashboxId = cashboxes.isNotEmpty ? cashboxes.first.id : null;
  final currencies =
      ref.read(currenciesProvider).valueOrNull ?? kDefaultCurrencies;
  ShiftMetrics? metrics = openShift == null
      ? null
      : await ShiftService.computeShiftMetrics(
          db,
          openShift,
          cashboxId: selectedCashboxId,
          currencies: currencies,
          defaultCurrency: cur.code,
        );
  if (!context.mounted) return;

  var notes = '';
  final actualCtrl = TextEditingController();
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setS) => AlertDialog(
        title: const Text('إغلاق الوردية الحالية'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text(
                'سيتم احتساب صافي مبيعات هذه الوردية وإصدار إشعار ملخصها ثم فتح وردية جديدة نظيفة.',
                style: TextStyle(fontSize: 13, height: 1.5),
              ),
              if (openShift != null && metrics != null) ...[
                const SizedBox(height: 10),
                _ShiftZReportReconciliationBox(
                  metrics: metrics!,
                  cur: cur,
                  cashboxes: cashboxes,
                  selectedCashboxId: selectedCashboxId,
                  actualCashCtrl: actualCtrl,
                  onCashboxChanged: (cid) async {
                    selectedCashboxId = cid;
                    final nextM = await ShiftService.computeShiftMetrics(
                      db,
                      openShift,
                      cashboxId: cid,
                      currencies: currencies,
                      defaultCurrency: cur.code,
                    );
                    if (ctx.mounted) setS(() => metrics = nextM);
                  },
                  onActualChanged: () => setS(() {}),
                ),
              ],
              const SizedBox(height: 10),
              TextField(
                onChanged: (v) => notes = v.trim(),
                decoration: const InputDecoration(
                  labelText: 'ملاحظات الإغلاق (اختياري)',
                  border: OutlineInputBorder(),
                  isDense: true,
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
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('إغلاق وإصدار الملخص'),
          ),
        ],
      ),
    ),
  );
  final actualRaw = actualCtrl.text.trim();
  actualCtrl.dispose();
  if (ok != true) return;
  final actualCash =
      actualRaw.isEmpty ? null : Fmt.parseAmount(actualRaw);

  final res = await ShiftService.closeCurrentShiftAndNotify(
    repo,
    notes: notes,
    cashboxId: selectedCashboxId,
    actualCash: actualCash,
  );
  ref.invalidate(activeShiftProvider);
  ref.invalidate(shiftsHistoryProvider);
  bump(ref);
  Sfx.success();
  if (context.mounted) {
    showSnack(
      context,
      res != null && res.notificationTitle.isNotEmpty
          ? '${res.notificationTitle}: ${res.notificationBody}'
          : 'تم إغلاق الوردية وفتح وردية جديدة ✅',
    );
  }
}

class _ShiftZReportReconciliationBox extends StatelessWidget {
  final ShiftMetrics metrics;
  final CurrencyDef cur;
  final List<Cashbox> cashboxes;
  final int? selectedCashboxId;
  final TextEditingController actualCashCtrl;
  final ValueChanged<int?> onCashboxChanged;
  final VoidCallback onActualChanged;

  const _ShiftZReportReconciliationBox({
    required this.metrics,
    required this.cur,
    required this.cashboxes,
    required this.selectedCashboxId,
    required this.actualCashCtrl,
    required this.onCashboxChanged,
    required this.onActualChanged,
  });

  @override
  Widget build(BuildContext context) {
    final parsedActual = actualCashCtrl.text.trim().isEmpty
        ? null
        : Fmt.parseAmount(actualCashCtrl.text.trim());
    final variance =
        parsedActual != null ? (parsedActual - metrics.expectedCash) : null;

    Widget row(String label, double val, {Color? color}) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 1.5),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(label,
                style: TextStyle(fontSize: 11.5, color: AppColors.text2Of(context))),
            Text(
              '${Fmt.money(val, cur.decimal)} ${cur.symbol}',
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w700,
                color: color,
              ),
            ),
          ],
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: AppColors.surface2Of(context),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: AppColors.primaryOf(context).withValues(alpha: 0.2),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text(
            'ملخص الإقفال (Z-Report)',
            style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800),
          ),
          const SizedBox(height: 4),
          row('المبيعات النقدية', metrics.cashSales),
          if (metrics.electronicSales > 0)
            row('الدفع الإلكتروني', metrics.electronicSales),
          if (metrics.creditSales > 0) row('المبيعات الآجلة', metrics.creditSales),
          if (metrics.expensesTotal + metrics.paymentsTotal > 0)
            row(
              'المصروفات والسندات',
              -(metrics.expensesTotal + metrics.paymentsTotal),
              color: AppColors.dangerOf(context),
            ),
          if (metrics.transfersOut > 0)
            row('توريد للخزينة', -metrics.transfersOut),
          if (metrics.transfersIn > 0) row('تغذية واردة', metrics.transfersIn),
          const Divider(height: 10),
          row(
            'النقد المتوقع بالدرج',
            metrics.expectedCash,
            color: AppColors.primaryOf(context),
          ),
          if (cashboxes.isNotEmpty) ...[
            const SizedBox(height: 8),
            DropdownButtonFormField<int?>(
              initialValue:
                  cashboxes.any((c) => c.id == selectedCashboxId)
                      ? selectedCashboxId
                      : null,
              isExpanded: true,
              decoration: const InputDecoration(
                labelText: 'الصندوق / الدرج (اختياري)',
                isDense: true,
                border: OutlineInputBorder(),
              ),
              items: [
                const DropdownMenuItem<int?>(
                  value: null,
                  child: Text('كافة الصناديق (إجمالي)'),
                ),
                for (final cb in cashboxes)
                  DropdownMenuItem<int?>(
                    value: cb.id,
                    child: Text('${cb.name} (${cb.currency})'),
                  ),
              ],
              onChanged: onCashboxChanged,
            ),
          ],
          const SizedBox(height: 8),
          TextField(
            controller: actualCashCtrl,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            decoration: const InputDecoration(
              labelText: 'النقد الفعلي المعدود (اختياري)',
              hintText: 'يُطابق المتوقع عند تركه فارغاً',
              isDense: true,
              border: OutlineInputBorder(),
            ),
            onChanged: (_) => onActualChanged(),
          ),
          if (variance != null) ...[
            const SizedBox(height: 4),
            Text(
              variance.abs() < 0.01
                  ? 'الجرد متطابق تماماً ✅'
                  : (variance > 0
                      ? 'فائض نقدي: +${Fmt.money(variance, cur.decimal)} ${cur.symbol}'
                      : 'عجز نقدي: -${Fmt.money(variance.abs(), cur.decimal)} ${cur.symbol}'),
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w800,
                color: variance.abs() < 0.01
                    ? AppColors.greenOf(context)
                    : (variance > 0
                        ? AppColors.primaryOf(context)
                        : AppColors.dangerOf(context)),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

Future<void> _openUserEditor(
  BuildContext context,
  WidgetRef ref, {
  AppUser? existing,
}) async {
  final repo = ref.read(repoProvider);
  if (repo.isVisitMode || ref.read(isVisitModeProvider)) {
    showSnack(context, 'وضع الزيارة للمعاينة فقط — أنهِ الزيارة لتعديل المستخدمين', error: true);
    return;
  }
  final isOwner = await repo.isWorkspaceOwner();
  final currentOp = await repo.activeShiftOperatorUser();
  final ownDevId = (repo.deviceId ?? '').trim();

  // فحص سقف المستخدمين عند الإضافة
  if (existing == null) {
    final currentDeviceUsers = await repo.usersForDevice(includeInactive: true);
    if (currentDeviceUsers.length >= 2) {
      if (context.mounted) {
        showSnack(
          context,
          'الحد الأقصى هو مستخدمان اثنان فقط لكل جهاز (بمقعد جهاز واحد).',
          error: true,
        );
      }
      return;
    }
  }

  if (!context.mounted) return;
  var name = existing?.name ?? '';
  final hasExistingPin = existing != null && existing.pin.trim().isNotEmpty;
  var pinInput = '';
  var clearPin = false;

  final isOwnerAdmin = existing?.role == UserRole.admin;
  final isEditingSelf =
      existing != null && currentOp?.id != null && existing.id == currentOp!.id;
  final lockRole = isOwnerAdmin || (existing != null && !isOwner);
  final lockActive = isOwnerAdmin || isEditingSelf;

  var role = existing?.role ?? UserRole.cashier;
  var active = lockActive ? true : (existing?.active ?? true);
  var shiftNotify = existing?.shiftNotify ?? true;
  var shiftEndTime = existing?.shiftEndTime ?? '';
  final deviceId = (existing?.deviceId.trim().isNotEmpty == true)
      ? existing!.deviceId.trim()
      : ownDevId;

  final roleChoices = isOwnerAdmin
      ? const [UserRole.admin]
      : UserRole.values.where((r) => r != UserRole.admin).toList();

  final saved = await showModalBottomSheet<bool>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setS) => Padding(
        padding: EdgeInsets.only(
          left: 16,
          right: 16,
          bottom: MediaQuery.viewInsetsOf(ctx).bottom + 18,
          top: 4,
        ),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                existing == null ? 'إضافة المستخدم الثاني للجهاز' : 'تعديل إعدادات حسابي',
                style:
                    const TextStyle(fontSize: 17, fontWeight: FontWeight.w900),
              ),
              const SizedBox(height: 12),
              TextFormField(
                initialValue: name,
                onChanged: (v) => name = v,
                decoration: const InputDecoration(
                  labelText: 'الاسم *',
                  prefixIcon: Icon(Icons.person_outline),
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 10),
              DropdownButtonFormField<UserRole>(
                key: const ValueKey('user_editor_role_dropdown'),
                value: roleChoices.contains(role) ? role : roleChoices.first,
                decoration: InputDecoration(
                  labelText: 'الدور الوظيفي',
                  helperText: lockRole
                      ? 'دور المالك والصلاحيات مقفلة ومُدارة من «إدارة الأجهزة»'
                      : 'تُضبط صلاحيات الأعضاء والأجهزة من شاشة «إدارة الأجهزة»',
                  prefixIcon: const Icon(Icons.badge_outlined),
                  border: const OutlineInputBorder(),
                ),
                items: [
                  for (final r in roleChoices)
                    DropdownMenuItem(
                      value: r,
                      child: Text('${r.icon}  ${r.label}'),
                    ),
                ],
                onChanged: lockRole
                    ? null
                    : (v) {
                        if (v == null) return;
                        setS(() => role = v);
                      },
              ),
              const SizedBox(height: 10),
              InputDecorator(
                decoration: const InputDecoration(
                  labelText: 'الجهاز المخصص (عزل الأجهزة)',
                  prefixIcon: Icon(Icons.devices_outlined),
                  border: OutlineInputBorder(),
                ),
                child: Text(
                  (deviceId.isEmpty ||
                          (ownDevId.isNotEmpty && deviceId == ownDevId))
                      ? 'هذا الجهاز فقط (${ownDevId.isNotEmpty ? ownDevId : 'الحالي'})'
                      : 'جهاز آخر ($deviceId)',
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
              ),
              const SizedBox(height: 10),
              TextFormField(
                initialValue: '',
                enabled: !clearPin,
                obscureText: true,
                onChanged: (v) => pinInput = v,
                keyboardType: TextInputType.number,
                maxLength: 8,
                decoration: InputDecoration(
                  labelText: 'رمز PIN (اختياري)',
                  helperText: hasExistingPin
                      ? 'تم تعيين رمز PIN — اتركه فارغاً للإبقاء على الرمز الحالي'
                      : null,
                  prefixIcon: const Icon(Icons.pin_outlined),
                  counterText: '',
                  border: const OutlineInputBorder(),
                ),
              ),
              if (hasExistingPin)
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  value: clearPin,
                  title: const Text('إزالة رمز PIN الحالي'),
                  onChanged: (v) => setS(() {
                    clearPin = v ?? false;
                    if (clearPin) pinInput = '';
                  }),
                ),
              const SizedBox(height: 10),
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.access_time_rounded),
                title: const Text('موعد انتهاء الدوام (إعداد ثانوي اختياري)'),
                subtitle: Text(
                  shiftEndTime.isEmpty
                      ? 'اختياري — الأساس هو إغلاق الوردية عند تسليمها'
                      : 'تنبيه اختياري عند: $shiftEndTime',
                ),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (shiftEndTime.isNotEmpty)
                      IconButton(
                        tooltip: 'مسح الموعد الاختياري',
                        icon: const Icon(Icons.close, size: 18),
                        onPressed: () => setS(() => shiftEndTime = ''),
                      ),
                    FilledButton.tonal(
                      onPressed: () async {
                        final (h, m) = DailyHarvestService.parseHourMinute(
                          shiftEndTime.isNotEmpty ? shiftEndTime : '23:00',
                          fallbackHour: 23,
                          fallbackMinute: 0,
                        );
                        final picked = await showTimePicker(
                          context: ctx,
                          initialTime: TimeOfDay(hour: h, minute: m),
                        );
                        if (picked != null) {
                          setS(() {
                            shiftEndTime =
                                '${picked.hour.toString().padLeft(2, '0')}:${picked.minute.toString().padLeft(2, '0')}';
                          });
                        }
                      },
                      child: const Text('تحديد الوقت'),
                    ),
                  ],
                ),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('تنبيه موعد انتهاء الدوام (اختياري)'),
                value: shiftNotify,
                onChanged: (v) => setS(() => shiftNotify = v),
              ),
              SwitchListTile(
                key: const ValueKey('user_editor_active_switch'),
                contentPadding: EdgeInsets.zero,
                title: const Text('حساب نشط'),
                subtitle: lockActive
                    ? const Text(
                        'محمي: لا يمكن إيقاف حساب المالك أو الحساب النشط حالياً',
                        style: TextStyle(fontSize: 11),
                      )
                    : null,
                value: active,
                onChanged: lockActive ? null : (v) => setS(() => active = v),
              ),
              const SizedBox(height: 14),
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  key: const ValueKey('user_editor_save_btn'),
                  onPressed: () {
                    if (name.trim().isEmpty) {
                      showSnack(ctx, 'يرجى إدخال اسم المستخدم', error: true);
                      return;
                    }
                    Navigator.pop(ctx, true);
                  },
                  icon: const Icon(Icons.save_outlined),
                  label: Text(
                    existing == null ? 'حفظ وإضافة المستخدم' : 'حفظ التعديلات',
                    style: const TextStyle(fontWeight: FontWeight.w800),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );

  name = name.trim();
  pinInput = pinInput.trim();
  final effectivePin = clearPin
      ? ''
      : (pinInput.isNotEmpty ? pinInput : (existing?.pin ?? ''));

  if (saved != true || name.isEmpty) return;

  try {
    final now = DateTime.now();
    final effectiveRole = isOwnerAdmin ? UserRole.admin : role;
    final effectiveActive = lockActive ? true : active;
    final preservedPerms = existing?.permissions.isNotEmpty == true
        ? existing!.permissions
        : defaultPerms(effectiveRole);
    final preservedCanDiscount = existing?.canApplyDiscount ??
        (effectiveRole == UserRole.admin || effectiveRole == UserRole.agent);

    final userObj = (existing ??
            AppUser(
              name: name,
              createdAt: now,
              updatedAt: now,
            ))
        .copyWith(
      name: name,
      email: existing?.email ?? '',
      role: effectiveRole,
      pin: effectivePin,
      password: existing?.password ?? '',
      permissions:
          effectiveRole == UserRole.admin ? defaultPerms(UserRole.admin) : preservedPerms,
      active: effectiveActive,
      canApplyDiscount: preservedCanDiscount,
      deviceId: deviceId,
      shiftEndTime: shiftEndTime,
      shiftNotify: shiftNotify,
      updatedAt: now,
    );
    await repo.saveUser(userObj);
    await DailyHarvestService.syncNativeSchedule(repo);
    ref.invalidate(usersProvider);
    ref.invalidate(deviceUsersProvider);
    ref.invalidate(currentUserProvider);
    ref.invalidate(activeShiftOperatorProvider);
    bump(ref);
    Sfx.success();
    if (context.mounted) {
      showSnack(
        context,
        existing == null
            ? 'تمت إضافة المستخدم «$name» ✅'
            : 'تم تحديث بيانات «$name» ✅',
      );
    }
  } catch (e) {
    if (context.mounted) {
      showSnack(context, 'تعذّر حفظ المستخدم: $e', error: true);
    }
  }
}

/// نافذة إدارة كافة مستخدمي المنشأة (النشطين والمعطلين وعلى جميع الأجهزة) — للمدير/المالك فقط.
Future<void> _openAllUsersManagerSheet(
  BuildContext context,
  WidgetRef ref,
) async {
  Sfx.click();
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (ctx) => Consumer(
      builder: (ctx, rref, _) {
        final usersAsync = rref.watch(usersProvider);
        final devs = rref.watch(devicesProvider).valueOrNull ?? const [];
        final activeOp = rref.watch(activeShiftOperatorProvider).valueOrNull;
        final repo = rref.read(repoProvider);
        final ownDevId = (repo.deviceId ?? '').trim();
        final devNames = <String, String>{
          for (final d in devs)
            if ('${d['id'] ?? ''}'.trim().isNotEmpty)
              '${d['id']}'.trim():
                  ('${d['name'] ?? ''}'.trim().isNotEmpty
                      ? '${d['name']}'.trim()
                      : '${d['id']}'.trim()),
        };

        return DraggableScrollableSheet(
          expand: false,
          initialChildSize: 0.72,
          minChildSize: 0.45,
          maxChildSize: 0.92,
          builder: (_, scrollCtrl) => Column(
            children: [
              const Padding(
                padding: EdgeInsets.fromLTRB(16, 4, 16, 10),
                child: Row(
                  children: [
                    Icon(Icons.manage_accounts_outlined),
                    SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'إدارة كافة مستخدمي المنشأة',
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w900,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1),
              Expanded(
                child: usersAsync.when(
                  loading: () => const Center(child: CircularProgressIndicator()),
                  error: (e, _) => EmptyState(
                    icon: Icons.error_outline,
                    title: 'تعذّر تحميل المستخدمين',
                    message: '$e',
                  ),
                  data: (all) {
                    if (all.isEmpty) {
                      return const EmptyState(
                        icon: Icons.people_outline,
                        title: 'لا يوجد مستخدمون مسجلون',
                      );
                    }
                    return ListView.separated(
                      controller: scrollCtrl,
                      padding: const EdgeInsets.fromLTRB(14, 12, 14, 24),
                      itemCount: all.length,
                      separatorBuilder: (_, __) => const SizedBox(height: 8),
                      itemBuilder: (c, i) {
                        final u = all[i];
                        final isProtected = u.role == UserRole.admin ||
                            (u.id != null && u.id == activeOp?.id);
                        final devId = u.deviceId.trim();
                        final devLabel = devId.isEmpty
                            ? 'جهاز غير محدد'
                            : (devId == ownDevId
                                ? 'هذا الجهاز (${devNames[devId] ?? devId})'
                                : 'جهاز: ${devNames[devId] ?? devId}');
                        return Card(
                          child: ListTile(
                            leading: CircleAvatar(
                              child: Text(u.role.icon),
                            ),
                            title: Row(
                              children: [
                                Expanded(
                                  child: Text(
                                    u.name,
                                    style: const TextStyle(
                                      fontWeight: FontWeight.w800,
                                    ),
                                  ),
                                ),
                                if (!u.active)
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 7, vertical: 2),
                                    decoration: BoxDecoration(
                                      color: Colors.red.withValues(alpha: .12),
                                      borderRadius: BorderRadius.circular(8),
                                    ),
                                    child: const Text(
                                      'معطّل',
                                      style: TextStyle(
                                        color: Colors.red,
                                        fontSize: 10.5,
                                        fontWeight: FontWeight.w800,
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                            subtitle: Text(
                              '${u.role.label} • $devLabel',
                              style: TextStyle(
                                fontSize: 11.5,
                                color: AppColors.text2Of(c),
                              ),
                            ),
                            trailing: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                IconButton(
                                  tooltip: 'تعديل',
                                  icon: const Icon(Icons.edit_outlined, size: 19),
                                  onPressed: () => _openUserEditor(
                                    c,
                                    rref,
                                    existing: u,
                                  ),
                                ),
                                if (!isProtected && u.id != null) ...[
                                  IconButton(
                                    tooltip: u.active
                                        ? 'تعطيل المستخدم'
                                        : 'إعادة تفعيل المستخدم',
                                    icon: Icon(
                                      u.active
                                          ? Icons.pause_circle_outline
                                          : Icons.play_circle_outline,
                                      size: 20,
                                    ),
                                    onPressed: () async {
                                      try {
                                        await repo.saveUser(
                                          u.copyWith(
                                            active: !u.active,
                                            updatedAt: DateTime.now(),
                                          ),
                                        );
                                        rref.invalidate(usersProvider);
                                        rref.invalidate(deviceUsersProvider);
                                        bump(rref);
                                      } catch (e) {
                                        if (c.mounted) {
                                          showSnack(c, '$e', error: true);
                                        }
                                      }
                                    },
                                  ),
                                  IconButton(
                                    tooltip: 'حذف المستخدم',
                                    icon: Icon(
                                      Icons.delete_outline,
                                      size: 19,
                                      color: AppColors.dangerOf(c),
                                    ),
                                    onPressed: () async {
                                      final ok = await confirmDialog(
                                        c,
                                        title: 'حذف المستخدم',
                                        message:
                                            'هل تريد حذف حساب «${u.name}»؟',
                                        danger: true,
                                      );
                                      if (!ok) return;
                                      try {
                                        await repo.deleteUser(u.id!);
                                        rref.invalidate(usersProvider);
                                        rref.invalidate(deviceUsersProvider);
                                        bump(rref);
                                      } catch (e) {
                                        if (c.mounted) {
                                          showSnack(c, '$e', error: true);
                                        }
                                      }
                                    },
                                  ),
                                ],
                              ],
                            ),
                          ),
                        );
                      },
                    );
                  },
                ),
              ),
            ],
          ),
        );
      },
    ),
  );
}
