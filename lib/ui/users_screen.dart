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
import '../data/repository.dart';
import '../data/shift_service.dart';
import 'widgets.dart';

/// فتح صحيفة سريعة لتبديل المستخدم النشط على هذا الجهاز وإدارة الوردية الحالية.
Future<void> openUsersSwitcherSheet(BuildContext context, WidgetRef ref) async {
  Sfx.click();
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    backgroundColor: AppColors.surfaceOf(context),
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
    ),
    builder: (_) => const _QuickUsersSheet(),
  );
}

/// شاشة إدارة المستخدمين والورديات لكل جهاز/عضو.
class UsersScreen extends ConsumerStatefulWidget {
  final int initialTab;
  const UsersScreen({super.key, this.initialTab = 0});

  @override
  ConsumerState<UsersScreen> createState() => _UsersScreenState();
}

class _UsersScreenState extends ConsumerState<UsersScreen>
    with SingleTickerProviderStateMixin {
  late final TabController _tabs;
  bool _showAllWorkspaceUsers = false;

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
    final canManageUsers = wsMode != 'member' &&
        (isOwner ||
            wsMode == 'standalone' ||
            me?.role == UserRole.admin ||
            (me?.can('manage_users') ?? false));

    return Scaffold(
      appBar: AppBar(
        title: Text(context.tr('المستخدمون والورديات')),
        actions: [
          if (canManageUsers)
            IconButton(
              key: const ValueKey('users_add_btn'),
              tooltip: 'إضافة مستخدم جديد',
              icon: const Icon(Icons.person_add_alt_1_rounded),
              onPressed: () => _openUserEditor(context, ref),
            ),
        ],
        bottom: TabBar(
          controller: _tabs,
          tabs: const [
            Tab(icon: Icon(Icons.people_alt_outlined, size: 18), text: 'المستخدمون'),
            Tab(icon: Icon(Icons.schedule_rounded, size: 18), text: 'سجل الورديات'),
          ],
        ),
      ),
      floatingActionButton: canManageUsers
          ? FloatingActionButton.extended(
              key: const ValueKey('users_fab_add'),
              onPressed: () => _openUserEditor(context, ref),
              icon: const Icon(Icons.person_add_alt_1_rounded),
              label: const Text(
                'مستخدم جديد',
                style: TextStyle(fontWeight: FontWeight.w800),
              ),
            )
          : null,
      body: TabBarView(
        controller: _tabs,
        children: [
          _UsersTab(
            canManageUsers: canManageUsers,
            isOwner: isOwner && wsMode != 'member',
            showAllWorkspaceUsers: _showAllWorkspaceUsers,
            onToggleScope: (v) => setState(() => _showAllWorkspaceUsers = v),
            onEditUser: (u) => _openUserEditor(context, ref, existing: u),
          ),
          const _ShiftsHistoryTab(),
        ],
      ),
    );
  }
}

class _QuickUsersSheet extends ConsumerWidget {
  const _QuickUsersSheet();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final usersAsync = ref.watch(deviceUsersProvider);
    final me = ref.watch(currentUserProvider).valueOrNull;
    final shiftAsync = ref.watch(activeShiftProvider);
    final wsMode = ref.watch(workspaceModeProvider).valueOrNull ?? 'standalone';

    return DraggableScrollableSheet(
      initialChildSize: 0.72,
      minChildSize: 0.48,
      maxChildSize: 0.92,
      expand: false,
      builder: (ctx, scrollController) => Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
            child: Row(
              children: [
                Container(
                  width: 38,
                  height: 38,
                  decoration: BoxDecoration(
                    color: AppColors.primaryOf(ctx).withValues(alpha: .12),
                    borderRadius: BorderRadius.circular(11),
                  ),
                  child: Icon(
                    Icons.switch_account_rounded,
                    color: AppColors.primaryOf(ctx),
                  ),
                ),
                const SizedBox(width: 10),
                const Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'تبديل المستخدم والوردية',
                        style: TextStyle(fontSize: 16, fontWeight: FontWeight.w900),
                      ),
                      Text(
                        'اختر الموظف لتسجيل عملياته وورديته بدقة دون خلط المبيعات',
                        style: TextStyle(fontSize: 11.5),
                      ),
                    ],
                  ),
                ),
                TextButton.icon(
                  onPressed: () {
                    Navigator.pop(ctx);
                    Navigator.of(context).push(
                      MaterialPageRoute(builder: (_) => const UsersScreen()),
                    );
                  },
                  icon: const Icon(Icons.manage_accounts_outlined, size: 18),
                  label: const Text('إدارة'),
                ),
              ],
            ),
          ),
          const Divider(height: 1),
          Expanded(
            child: ListView(
              controller: scrollController,
              padding: const EdgeInsets.fromLTRB(14, 12, 14, 24),
              children: [
                if (shiftAsync.valueOrNull case final WorkShift shift)
                  _ActiveShiftCard(shift: shift, currentUser: me),
                if (wsMode == 'member')
                  Container(
                    margin: const EdgeInsets.only(bottom: 12),
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: const Color(0xFF0284C7).withValues(alpha: .08),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                        color: const Color(0xFF0284C7).withValues(alpha: .28),
                      ),
                    ),
                    child: const Row(
                      children: [
                        Icon(Icons.shield_outlined,
                            size: 18, color: Color(0xFF0284C7)),
                        SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            'جهاز عضو: التبديل يخص هوية الموظف وسجل ورديته ضمن سقف الصلاحيات المعتمدة من المدير لهذا الجهاز.',
                            style: TextStyle(fontSize: 11.5, height: 1.45),
                          ),
                        ),
                      ],
                    ),
                  ),
                usersAsync.when(
                  loading: () => const Padding(
                    padding: EdgeInsets.all(24),
                    child: Center(child: CircularProgressIndicator()),
                  ),
                  error: (e, _) => EmptyState(
                    icon: Icons.error_outline,
                    title: 'تعذّر تحميل المستخدمين',
                    message: '$e',
                  ),
                  data: (list) {
                    if (list.isEmpty) {
                      return const EmptyState(
                        icon: Icons.people_outline,
                        title: 'لا يوجد مستخدمون مسجلون',
                        message: 'أضف موظفاً أو كاشيراً من زر الإدارة لبدء تتبع الورديات.',
                      );
                    }
                    return Column(
                      children: [
                        for (final u in list)
                          _UserCardTile(
                            user: u,
                            isCurrent: me?.id != null && u.id == me!.id,
                            canManage: false,
                            onSwitchTap: () async {
                              final switched =
                                  await _performUserSwitchFlow(context, ref, u);
                              if (switched && ctx.mounted) {
                                Navigator.pop(ctx);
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
        ],
      ),
    );
  }
}

class _UsersTab extends ConsumerWidget {
  final bool canManageUsers;
  final bool isOwner;
  final bool showAllWorkspaceUsers;
  final ValueChanged<bool> onToggleScope;
  final void Function(AppUser user) onEditUser;

  const _UsersTab({
    required this.canManageUsers,
    required this.isOwner,
    required this.showAllWorkspaceUsers,
    required this.onToggleScope,
    required this.onEditUser,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final usersAsync = (isOwner && showAllWorkspaceUsers)
        ? ref.watch(usersProvider)
        : ref.watch(deviceUsersProvider);
    final me = ref.watch(currentUserProvider).valueOrNull;
    final shiftAsync = ref.watch(activeShiftProvider);
    final wsMode = ref.watch(workspaceModeProvider).valueOrNull ?? 'standalone';
    final devicesMap = <String, String>{};
    if (isOwner) {
      final devs = ref.watch(devicesProvider).valueOrNull ?? const [];
      for (final d in devs) {
        final id = '${d['id'] ?? ''}'.trim();
        final name = '${d['name'] ?? ''}'.trim();
        if (id.isNotEmpty) {
          devicesMap[id] = name.isNotEmpty ? name : id;
        }
      }
    }

    return ListView(
      padding: const EdgeInsets.fromLTRB(14, 14, 14, 96),
      children: [
        if (shiftAsync.valueOrNull case final WorkShift shift)
          _ActiveShiftCard(shift: shift, currentUser: me),
        if (wsMode == 'member')
          Container(
            margin: const EdgeInsets.only(bottom: 12),
            padding: const EdgeInsets.all(11),
            decoration: BoxDecoration(
              color: const Color(0xFF0284C7).withValues(alpha: .08),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(
                color: const Color(0xFF0284C7).withValues(alpha: .28),
              ),
            ),
            child: const Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Icons.verified_user_outlined,
                    size: 19, color: Color(0xFF0284C7)),
                SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'تعرض هذه القائمة المستخدمين المخصصين لهذا الجهاز أو المشتركين في المنشأة، مع الالتزام التام بسقف الصلاحيات الممنوحة للجهاز من المدير.',
                    style: TextStyle(fontSize: 12, height: 1.45),
                  ),
                ),
              ],
            ),
          ),
        if (isOwner && wsMode != 'standalone')
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: Row(
              children: [
                ChoiceChip(
                  selected: !showAllWorkspaceUsers,
                  label: const Text('مستخدمو هذا الجهاز'),
                  onSelected: (_) => onToggleScope(false),
                ),
                const SizedBox(width: 8),
                ChoiceChip(
                  selected: showAllWorkspaceUsers,
                  label: const Text('كل مستخدمي المنشأة'),
                  onSelected: (_) => onToggleScope(true),
                ),
              ],
            ),
          ),
        usersAsync.when(
          loading: () => const Padding(
            padding: EdgeInsets.all(32),
            child: Center(child: CircularProgressIndicator()),
          ),
          error: (e, _) => EmptyState(
            icon: Icons.error_outline,
            title: 'تعذّر تحميل المستخدمين',
            message: '$e',
          ),
          data: (list) {
            if (list.isEmpty) {
              return EmptyState(
                icon: Icons.people_outline,
                title: 'لا يوجد مستخدمون مسجلون',
                message: canManageUsers
                    ? 'اضغط على «مستخدم جديد» لإضافة موظف وربطه بجهاز وموعد دوام.'
                    : 'لم يخصّص المدير مستخدمين إضافيين لهذا الجهاز بعد.',
              );
            }
            return Column(
              children: [
                for (final u in list)
                  _UserCardTile(
                    user: u,
                    isCurrent: me?.id != null && u.id == me!.id,
                    canManage: canManageUsers,
                    deviceLabel: u.deviceId.trim().isEmpty
                        ? ''
                        : (devicesMap[u.deviceId.trim()] ?? u.deviceId.trim()),
                    onSwitchTap: () => _performUserSwitchFlow(context, ref, u),
                    onEditTap: () => onEditUser(u),
                    onDeleteTap: () => _confirmDeleteUser(context, ref, u),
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

  const _ActiveShiftCard({
    required this.shift,
    required this.currentUser,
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
      padding: const EdgeInsets.all(14),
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
                    radius: 20,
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
                                  fontSize: 15,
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
                                'وردية نشطة',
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
                          '${shift.plannedEndAt.isNotEmpty ? ' • نهاية الدوام ${shift.plannedEndAt}' : ''}',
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
              const SizedBox(height: 12),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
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
                              fontSize: 15,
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
                            fontSize: 13.5,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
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
          );
        },
      ),
    );
  }
}

class _UserCardTile extends StatelessWidget {
  final AppUser user;
  final bool isCurrent;
  final bool canManage;
  final String deviceLabel;
  final VoidCallback onSwitchTap;
  final VoidCallback? onEditTap;
  final VoidCallback? onDeleteTap;

  const _UserCardTile({
    required this.user,
    required this.isCurrent,
    required this.canManage,
    this.deviceLabel = '',
    required this.onSwitchTap,
    this.onEditTap,
    this.onDeleteTap,
  });

  @override
  Widget build(BuildContext context) {
    final primary = AppColors.primaryOf(context);
    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.card),
        side: isCurrent
            ? BorderSide(color: primary, width: 1.5)
            : BorderSide.none,
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(AppRadius.card),
        onTap: (!user.active || isCurrent) ? null : onSwitchTap,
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
                              'النشط الآن',
                              style: TextStyle(
                                color: Colors.white,
                                fontSize: 10,
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                          ),
                        ],
                        if (!user.active) ...[
                          const SizedBox(width: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 7, vertical: 2),
                            decoration: BoxDecoration(
                              color: Colors.red.withValues(alpha: .14),
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: const Text(
                              'موقوف',
                              style: TextStyle(
                                color: Colors.red,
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
                            '⏰ دوام حتى ${user.shiftEndTime}',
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
              if (!isCurrent && user.active)
                FilledButton.tonal(
                  onPressed: onSwitchTap,
                  style: FilledButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                  ),
                  child: const Text(
                    'دخول',
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800),
                  ),
                ),
              if (canManage) ...[
                IconButton(
                  tooltip: 'تعديل',
                  icon: const Icon(Icons.edit_outlined, size: 19),
                  onPressed: onEditTap,
                ),
                if (!isCurrent && user.id != null)
                  IconButton(
                    tooltip: 'حذف',
                    icon: const Icon(Icons.delete_outline,
                        size: 19, color: Colors.redAccent),
                    onPressed: onDeleteTap,
                  ),
              ],
            ],
          ),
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
            message: 'تُفتح وردية تلقائياً عند تسجيل المبيعات أو التبديل بين الموظفين.',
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

/// تدفق تبديل المستخدم: التحقق من كلمة المرور/PIN ثم حوار إغلاق أو تعليق الوردية.
Future<bool> _performUserSwitchFlow(
  BuildContext context,
  WidgetRef ref,
  AppUser target,
) async {
  final repo = ref.read(repoProvider);
  final me = await repo.currentUser();
  if (me?.id != null && target.id == me!.id) return false;

  // 1) التحقق من كلمة المرور أو الرمز السري إذا كان مضبوطاً للحساب الهدف
  final requiresPassword = target.password.trim().isNotEmpty;
  final requiresPin = !requiresPassword && target.pin.trim().isNotEmpty;
  if (requiresPassword || requiresPin) {
    if (!context.mounted) return false;
    final ctrl = TextEditingController();
    final verified = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('تأكيد الدخول إلى ${target.name}'),
        content: TextField(
          controller: ctrl,
          obscureText: true,
          autofocus: true,
          keyboardType:
              requiresPin ? TextInputType.number : TextInputType.text,
          decoration: InputDecoration(
            labelText: requiresPassword
                ? 'أدخل كلمة مرور المستخدم'
                : 'أدخل الرمز السري (PIN)',
            border: const OutlineInputBorder(),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('إلغاء'),
          ),
          FilledButton(
            onPressed: () {
              final raw = ctrl.text.trim();
              final ok = requiresPassword
                  ? Security.verify(raw, target.password)
                  : Security.constantTimeEquals(raw, target.pin.trim());
              if (!ok) {
                Sfx.reject();
                showSnack(ctx, 'بيانات التحقق غير صحيحة', error: true);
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
    if (verified != true) return false;
  }

  // 2) حوار اختيار مصير وردية المستخدم السابق (إغلاق مع ملخص أم تعليق)
  if (!context.mounted) return false;
  final notesCtrl = TextEditingController();
  bool closePrev = true;
  final db = await repo.database;
  final wsId = repo.requireWorkspaceId;
  final devId = repo.deviceId ?? '';
  WorkShift? openPrev;
  ShiftMetrics? prevMetrics;
  if (me != null) {
    openPrev = await ShiftService.getOpenShift(
      db,
      workspaceId: wsId,
      deviceId: devId,
      userId: me.id,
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

  if (!context.mounted) {
    notesCtrl.dispose();
    return false;
  }
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setS) => AlertDialog(
        title: Text('التبديل إلى ${target.name}'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (me != null && openPrev != null)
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
                        'الوردية المفتوحة لـ ${me.name}',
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
              RadioListTile<bool>(
                contentPadding: EdgeInsets.zero,
                value: true,
                groupValue: closePrev,
                title: const Text(
                  'إغلاق الوردية السابقة وإصدار إشعار الملخص',
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
                ),
                subtitle: const Text(
                  'تُحتسب مبيعات الموظف السابق وتُغلق ورديته نهائياً',
                  style: TextStyle(fontSize: 11.5),
                ),
                onChanged: (v) => setS(() => closePrev = v ?? true),
              ),
              RadioListTile<bool>(
                contentPadding: EdgeInsets.zero,
                value: false,
                groupValue: closePrev,
                title: const Text(
                  'تعليق الوردية مؤقتاً (استئناف عند العودة)',
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
                ),
                subtitle: const Text(
                  'يُحتفظ بالوردية مفصولة ليستأنفها الموظف عند رجوعه',
                  style: TextStyle(fontSize: 11.5),
                ),
                onChanged: (v) => setS(() => closePrev = v ?? false),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: notesCtrl,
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
            child: const Text('تبديل الآن'),
          ),
        ],
      ),
    ),
  );
  final notes = notesCtrl.text.trim();
  notesCtrl.dispose();
  if (confirmed != true) return false;

  try {
    final res = await ShiftService.switchUserWithHandover(
      repo,
      targetUser: target,
      closePreviousShift: closePrev,
      notes: notes,
    );
    await DailyHarvestService.syncNativeSchedule(repo);
    ref.invalidate(currentUserProvider);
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
        closePrev && res.notificationTitle.isNotEmpty
            ? 'تم التبديل إلى ${target.name} • ${res.notificationBody}'
            : 'تم التبديل إلى ${target.name} بنجاح ✅',
      );
    }
    return true;
  } catch (e) {
    if (context.mounted) {
      showSnack(context, 'تعذّر تبديل المستخدم: $e', error: true);
    }
    return false;
  }
}

Future<void> _closeCurrentShiftDialog(
  BuildContext context,
  WidgetRef ref,
  CurrencyDef cur,
) async {
  final notesCtrl = TextEditingController();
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
            controller: notesCtrl,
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
  final notes = notesCtrl.text.trim();
  notesCtrl.dispose();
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

Future<void> _confirmDeleteUser(
  BuildContext context,
  WidgetRef ref,
  AppUser user,
) async {
  if (user.id == null) return;
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text('حذف المستخدم ${user.name}'),
      content: const Text(
        'سيتم إيقاف هذا المستخدم وإزالته مع الحفاظ على سجل عملياته ووردياته السابقة.',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx, false),
          child: const Text('إلغاء'),
        ),
        FilledButton(
          style: FilledButton.styleFrom(backgroundColor: Colors.red),
          onPressed: () => Navigator.pop(ctx, true),
          child: const Text('حذف'),
        ),
      ],
    ),
  );
  if (ok != true) return;
  try {
    await ref.read(repoProvider).deleteUser(user.id!);
    bump(ref);
    Sfx.delete();
    if (context.mounted) showSnack(context, 'تم حذف المستخدم');
  } catch (e) {
    if (context.mounted) showSnack(context, '$e', error: true);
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
  List<Map<String, Object?>> devices = const [];
  if (isOwner && wsMode != 'member') {
    try {
      devices = await repo.devices();
    } catch (_) {}
  }
  final ownDevId = (repo.deviceId ?? '').trim();

  if (!context.mounted) return;
  final nameCtrl = TextEditingController(text: existing?.name ?? '');
  final emailCtrl = TextEditingController(text: existing?.email ?? '');
  final passCtrl = TextEditingController();
  final pinCtrl = TextEditingController(text: existing?.pin ?? '');

  var role = existing?.role ?? UserRole.cashier;
  var active = existing?.active ?? true;
  var canDiscount = existing?.canApplyDiscount ?? false;
  var shiftNotify = existing?.shiftNotify ?? true;
  var shiftEndTime = existing?.shiftEndTime ?? '';
  var deviceId = existing?.deviceId ?? '';
  final perms = Map<String, bool>.from(
    existing?.permissions.isNotEmpty == true
        ? existing!.permissions
        : defaultPerms(role),
  );

  // التحقق أن deviceId الحالي موجود أو تركه مخصصاً إن لم يعد في القائمة
  final deviceChoices = <(String, String)>[
    ('', 'جميع الأجهزة (مشترك في المنشأة)'),
  ];
  for (final d in devices) {
    final id = '${d['id'] ?? ''}'.trim();
    if (id.isEmpty) continue;
    if ('${d['revoked_at'] ?? ''}'.trim().isNotEmpty) continue;
    final name = '${d['name'] ?? ''}'.trim();
    final suffix = id == ownDevId ? ' (هذا الجهاز)' : '';
    deviceChoices.add((id, '${name.isNotEmpty ? name : id}$suffix'));
  }
  if (ownDevId.isNotEmpty && !deviceChoices.any((e) => e.$1 == ownDevId)) {
    deviceChoices.add((ownDevId, 'هذا الجهاز'));
  }
  if (deviceId.isNotEmpty && !deviceChoices.any((e) => e.$1 == deviceId)) {
    deviceChoices.add((deviceId, 'جهاز ($deviceId)'));
  }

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
                existing == null ? 'إضافة مستخدم جديد' : 'تعديل المستخدم',
                style:
                    const TextStyle(fontSize: 17, fontWeight: FontWeight.w900),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: nameCtrl,
                decoration: const InputDecoration(
                  labelText: 'الاسم *',
                  prefixIcon: Icon(Icons.person_outline),
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: emailCtrl,
                keyboardType: TextInputType.emailAddress,
                decoration: const InputDecoration(
                  labelText: 'البريد الإلكتروني (اختياري)',
                  prefixIcon: Icon(Icons.email_outlined),
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 10),
              DropdownButtonFormField<UserRole>(
                value: role,
                decoration: const InputDecoration(
                  labelText: 'الدور الوظيفي',
                  prefixIcon: Icon(Icons.badge_outlined),
                  border: OutlineInputBorder(),
                ),
                items: [
                  for (final r in UserRole.values)
                    DropdownMenuItem(
                      value: r,
                      child: Text('${r.icon}  ${r.label}'),
                    ),
                ],
                onChanged: (v) {
                  if (v == null) return;
                  setS(() {
                    role = v;
                    perms
                      ..clear()
                      ..addAll(defaultPerms(v));
                    if (v == UserRole.admin || v == UserRole.agent) {
                      canDiscount = true;
                    }
                  });
                },
              ),
              const SizedBox(height: 10),
              DropdownButtonFormField<String>(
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
                onChanged: (v) => setS(() => deviceId = v ?? ''),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: pinCtrl,
                      keyboardType: TextInputType.number,
                      maxLength: 8,
                      decoration: const InputDecoration(
                        labelText: 'رمز PIN (اختياري)',
                        counterText: '',
                        border: OutlineInputBorder(),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: TextField(
                      controller: passCtrl,
                      obscureText: true,
                      decoration: InputDecoration(
                        labelText: existing?.locked == true
                            ? 'كلمة مرور جديدة'
                            : 'كلمة مرور (اختياري)',
                        border: const OutlineInputBorder(),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.access_time_rounded),
                title: const Text('موعد انتهاء الدوام المعتاد'),
                subtitle: Text(
                  shiftEndTime.isEmpty
                      ? 'يتبع الموعد الافتراضي في الإعدادات'
                      : 'مجدول عند: $shiftEndTime',
                ),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (shiftEndTime.isNotEmpty)
                      IconButton(
                        tooltip: 'مسح الموعد المخصص',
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
                title: const Text('إشعار نهاية الدوام / الوردية'),
                value: shiftNotify,
                onChanged: (v) => setS(() => shiftNotify = v),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('حساب نشط'),
                value: active,
                onChanged: (v) => setS(() => active = v),
              ),
              if (role != UserRole.admin) ...[
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('السماح بتطبيق خصم في نقطة البيع'),
                  value: canDiscount,
                  onChanged: (v) => setS(() {
                    canDiscount = v;
                    perms['can_discount'] = v;
                  }),
                ),
                const Divider(),
                const Text(
                  'الصلاحيات التفصيلية',
                  style: TextStyle(fontWeight: FontWeight.w800, fontSize: 13),
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  children: [
                    for (final p in kPerms)
                      FilterChip(
                        selected: perms[p.key] == true,
                        label: Text(p.label, style: const TextStyle(fontSize: 11.5)),
                        onSelected: (v) => setS(() => perms[p.key] = v),
                      ),
                  ],
                ),
              ],
              const SizedBox(height: 14),
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  onPressed: () {
                    if (nameCtrl.text.trim().isEmpty) {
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

  final name = nameCtrl.text.trim();
  final email = emailCtrl.text.trim();
  final rawPass = passCtrl.text.trim();
  final pin = pinCtrl.text.trim();
  nameCtrl.dispose();
  emailCtrl.dispose();
  passCtrl.dispose();
  pinCtrl.dispose();

  if (saved != true || name.isEmpty) return;

  try {
    final now = DateTime.now();
    final hashedPass = rawPass.isNotEmpty
        ? Security.hash(rawPass)
        : (existing?.password ?? '');
    final userObj = (existing ??
            AppUser(
              name: name,
              createdAt: now,
              updatedAt: now,
            ))
        .copyWith(
      name: name,
      email: email,
      role: role,
      pin: pin,
      password: hashedPass,
      permissions: role == UserRole.admin ? defaultPerms(UserRole.admin) : perms,
      active: active,
      canApplyDiscount: role == UserRole.admin || role == UserRole.agent || canDiscount,
      deviceId: deviceId,
      shiftEndTime: shiftEndTime,
      shiftNotify: shiftNotify,
      updatedAt: now,
    );
    await repo.saveUser(userObj);
    await DailyHarvestService.syncNativeSchedule(repo);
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
