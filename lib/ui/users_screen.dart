import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/accounting.dart';
import '../core/format.dart';
import '../core/l10n.dart';
import '../core/models.dart';
import '../core/security.dart';
import '../core/sfx.dart';
import '../core/theme.dart';
import '../data/daily_harvest_service.dart';
import '../data/providers.dart';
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
      body: TabBarView(
        controller: _tabs,
        children: [
          _UsersTab(
            isVisitMode: isVisit,
            onAddSecondUser:
                canAddMoreOnDevice ? () => _openUserEditor(context, ref) : null,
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
    final repo = ref.read(repoProvider);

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
                            for (final u in otherUsers)
                              _SwitchTargetCard(
                                target: u,
                                activeOperatorName: activeOp?.name ?? 'المشغّل الحالي',
                                onCloseShiftAndSwitch: () async {
                                  final ok = await _performUserSwitchFlow(
                                    context,
                                    ref,
                                    u,
                                  );
                                  if (ok && context.mounted) {
                                    Navigator.pop(context);
                                  }
                                },
                                onEnterVisitMode: () async {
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
  final VoidCallback onCloseShiftAndSwitch;
  final VoidCallback onEnterVisitMode;

  const _SwitchTargetCard({
    required this.target,
    required this.activeOperatorName,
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
                      Text(
                        target.role.label,
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w700,
                          color: primary,
                        ),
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
                onPressed: onCloseShiftAndSwitch,
                icon: const Icon(Icons.task_alt_rounded, size: 18),
                label: const Text(
                  'تسليم وإغلاق الوردية والانتقال',
                  style: TextStyle(fontWeight: FontWeight.w800),
                ),
              ),
            ),
            const SizedBox(height: 8),
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                key: ValueKey('enter_visit_mode_${target.id ?? target.name}'),
                onPressed: onEnterVisitMode,
                icon: const Icon(Icons.visibility_outlined, size: 18),
                label: Text(
                  'دخول في وضع الزيارة (معاينة دون إغلاق وردية $activeOperatorName)',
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
            currentUser: me,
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

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final shiftsAsync = ref.watch(shiftsHistoryProvider);
    final currencies = ref.watch(currenciesProvider).valueOrNull ?? kDefaultCurrencies;
    final st = ref.watch(settingsProvider).valueOrNull ?? const <String, String>{};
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
        return ListView.separated(
          padding: const EdgeInsets.fromLTRB(14, 14, 14, 80),
          itemCount: list.length,
          separatorBuilder: (_, __) => const SizedBox(height: 8),
          itemBuilder: (ctx, i) {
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
            return Card(
              child: ListTile(
                contentPadding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                title: Row(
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
                subtitle: Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'صافي المبيعات: ${Fmt.money(s.netSales, cur.decimal)} ${cur.symbol}  •  ${s.invoiceCount} عملية',
                        style: TextStyle(
                          fontWeight: FontWeight.w700,
                          color: AppColors.primaryOf(ctx),
                          fontSize: 12.5,
                        ),
                      ),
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
                    ],
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }
}

/// التحقق من بيانات دخول المستخدم الهدف (كلمة المرور القديمة أو رمز PIN).
Future<bool> _verifyTargetUserCredentials(
  BuildContext context,
  AppUser target, {
  required String actionTitle,
}) async {
  final requiresPassword = target.password.trim().isNotEmpty;
  final requiresPin = !requiresPassword && target.pin.trim().isNotEmpty;
  if (!requiresPassword && !requiresPin) return true;
  if (!context.mounted) return false;

  final verified = await showDialog<bool>(
    context: context,
    builder: (_) => _VerifyTargetCredentialsDialog(
      target: target,
      actionTitle: actionTitle,
      requiresPassword: requiresPassword,
      requiresPin: requiresPin,
    ),
  );
  return verified == true;
}

class _VerifyTargetCredentialsDialog extends StatefulWidget {
  final AppUser target;
  final String actionTitle;
  final bool requiresPassword;
  final bool requiresPin;

  const _VerifyTargetCredentialsDialog({
    required this.target,
    required this.actionTitle,
    required this.requiresPassword,
    required this.requiresPin,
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
    return AlertDialog(
      title: Text(widget.actionTitle),
      content: TextField(
        controller: _ctrl,
        obscureText: true,
        autofocus: true,
        keyboardType:
            widget.requiresPin ? TextInputType.number : TextInputType.text,
        decoration: InputDecoration(
          labelText: widget.requiresPassword
              ? 'أدخل كلمة مرور ${widget.target.name}'
              : 'أدخل رمز PIN لـ ${widget.target.name}',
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
            final ok = widget.requiresPassword
                ? Security.verify(raw, widget.target.password)
                : Security.constantTimeEquals(raw, widget.target.pin.trim());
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

/// تدفق التسليم الأساسي: التحقق من بيانات الهدف ثم إغلاق الوردية الحالية والانتقال للمستخدم الآخر.
Future<bool> _performUserSwitchFlow(
  BuildContext context,
  WidgetRef ref,
  AppUser target,
) async {
  final repo = ref.read(repoProvider);
  final activeOp = await repo.activeShiftOperatorUser();
  if (!context.mounted) return false;
  if (activeOp?.id != null && target.id == activeOp!.id) return false;

  final ok = await _verifyTargetUserCredentials(
    context,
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
  final currencies = ref.read(currenciesProvider).valueOrNull ?? kDefaultCurrencies;
  final st = ref.read(settingsProvider).valueOrNull ?? const <String, String>{};
  final defCode = (st['defaultCurrency'] ?? 'YER').trim();
  final cur = currencies.isNotEmpty
      ? currencies.firstWhere(
          (c) => c.code == defCode,
          orElse: () => currencies.first,
        )
      : kDefaultCurrencies.first;

  if (!context.mounted) return false;
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text('تسليم وإغلاق الوردية ← ${target.name}'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (activeOp != null && openPrev != null)
              Container(
                width: double.infinity,
                margin: const EdgeInsets.only(bottom: 12),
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
  );
  if (confirmed != true) return false;

  try {
    final res = await ShiftService.switchUserWithHandover(
      repo,
      targetUser: target,
      closePreviousShift: true,
      notes: notes,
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
  var notes = '';
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('إغلاق الوردية الحالية'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Text(
            'سيتم احتساب صافي مبيعات هذه الوردية وإصدار إشعار ملخصها ثم فتح وردية جديدة نظيفة.',
            style: TextStyle(fontSize: 13, height: 1.5),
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
  );
  if (ok != true) return;

  final repo = ref.read(repoProvider);
  final res = await ShiftService.closeCurrentShiftAndNotify(repo, notes: notes);
  ref.invalidate(activeShiftProvider);
  ref.invalidate(shiftsHistoryProvider);
  bump(ref);
  Sfx.success();
  if (context.mounted) {
    showSnack(
      context,
      res != null
          ? '${res.notificationTitle}: ${res.notificationBody}'
          : 'تم إغلاق الوردية وفتح وردية جديدة ✅',
    );
  }
}

Future<void> _openUserEditor(
  BuildContext context,
  WidgetRef ref, {
  AppUser? existing,
}) async {
  final repo = ref.read(repoProvider);
  final wsMode = await repo.workspaceMode();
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

  List<Map<String, Object?>> devices = const [];
  if (isOwner && wsMode != 'member') {
    try {
      devices = await repo.devices();
    } catch (_) {}
  }

  if (!context.mounted) return;
  var name = existing?.name ?? '';
  var pin = existing?.pin ?? '';

  final isOwnerAdmin = existing?.role == UserRole.admin;
  final isEditingSelf =
      existing != null && currentOp?.id != null && existing.id == currentOp!.id;
  final lockRole = isOwnerAdmin || (existing != null && !isOwner);
  final lockActive = isOwnerAdmin || isEditingSelf;

  var role = existing?.role ?? UserRole.cashier;
  var active = lockActive ? true : (existing?.active ?? true);
  var shiftNotify = existing?.shiftNotify ?? true;
  var shiftEndTime = existing?.shiftEndTime ?? '';
  var deviceId = (existing?.deviceId.trim().isNotEmpty == true)
      ? existing!.deviceId.trim()
      : ownDevId;

  // قائمة الأجهزة الموضحة بهوية «جهاز: ...» لمنع الالتباس مع أسماء الموظفين
  final deviceChoices = <(String, String)>[];
  if (ownDevId.isNotEmpty) {
    String ownLabel = 'هذا الجهاز (الحالي)';
    for (final d in devices) {
      if ('${d['id'] ?? ''}'.trim() == ownDevId) {
        final dName = '${d['name'] ?? ''}'.trim();
        if (dName.isNotEmpty) ownLabel = 'هذا الجهاز ($dName)';
        break;
      }
    }
    deviceChoices.add((ownDevId, ownLabel));
  }
  for (final d in devices) {
    final id = '${d['id'] ?? ''}'.trim();
    if (id.isEmpty || id == ownDevId) continue;
    if ('${d['revoked_at'] ?? ''}'.trim().isNotEmpty) continue;
    final name = '${d['name'] ?? ''}'.trim();
    deviceChoices.add((id, 'جهاز: ${name.isNotEmpty ? name : id}'));
  }
  if (deviceId.isNotEmpty && !deviceChoices.any((e) => e.$1 == deviceId)) {
    deviceChoices.add((deviceId, 'جهاز: $deviceId'));
  }
  if (deviceChoices.isEmpty) {
    deviceChoices.add(('', 'هذا الجهاز (الافتراضي)'));
    deviceId = '';
  }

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
              DropdownButtonFormField<String>(
                key: const ValueKey('user_editor_device_dropdown'),
                value: deviceId,
                decoration: const InputDecoration(
                  labelText: 'الجهاز المخصص (عزل الأجهزة)',
                  prefixIcon: Icon(Icons.devices_outlined),
                  border: OutlineInputBorder(),
                ),
                items: [
                  for (final c in deviceChoices)
                    DropdownMenuItem(value: c.$1, child: Text(c.$2)),
                ],
                onChanged: (isEditingSelf && !isOwner) || devices.length <= 1
                    ? null
                    : (v) => setS(() => deviceId = v ?? ownDevId),
              ),
              const SizedBox(height: 10),
              TextFormField(
                initialValue: pin,
                onChanged: (v) => pin = v,
                keyboardType: TextInputType.number,
                maxLength: 8,
                decoration: const InputDecoration(
                  labelText: 'رمز PIN (اختياري)',
                  prefixIcon: Icon(Icons.pin_outlined),
                  counterText: '',
                  border: OutlineInputBorder(),
                ),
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
  pin = pin.trim();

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
      pin: pin,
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
