import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/desktop.dart';
import '../core/format.dart';
import '../core/models.dart';
import '../core/sfx.dart';
import '../core/theme.dart';
import '../data/providers.dart';
import 'account_detail.dart';
import 'desktop_widgets.dart';
import 'widgets.dart';
import '../core/l10n.dart';

/// فتح نموذج إضافة أو تعديل تذكير يدوي (مرتبط بحساب أو عام).
Future<bool> openReminderForm(
  BuildContext context,
  WidgetRef ref, {
  int? presetAccountId,
  Reminder? existing,
}) async {
  Sfx.tap();
  final accounts = ref.read(allAccountsProvider).valueOrNull ??
      await ref.read(repoProvider).accounts();
  if (!context.mounted) return false;

  final titleCtrl = TextEditingController(text: existing?.title ?? '');
  final noteCtrl = TextEditingController(text: existing?.note ?? '');
  int? selectedAccountId = existing?.accountId ?? presetAccountId;
  DateTime dueAt = existing?.dueAt ??
      DateTime(
        DateTime.now().year,
        DateTime.now().month,
        DateTime.now().day + 1,
        10,
        0,
      );
  String repeatRule = existing?.repeatRule ?? '';
  bool notifyLocally = existing?.notifyLocally ?? true;
  bool saving = false;

  final saved = await showModalBottomSheet<bool>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setModalState) {
        Future<void> pickDate() async {
          final d = await showDatePicker(
            context: ctx,
            initialDate: dueAt,
            firstDate: DateTime(2020),
            lastDate: DateTime(2100),
          );
          if (d == null) return;
          setModalState(() {
            dueAt = DateTime(d.year, d.month, d.day, dueAt.hour, dueAt.minute);
          });
        }

        Future<void> pickTime() async {
          final t = await showTimePicker(
            context: ctx,
            initialTime: TimeOfDay.fromDateTime(dueAt),
          );
          if (t == null) return;
          setModalState(() {
            dueAt = DateTime(
              dueAt.year,
              dueAt.month,
              dueAt.day,
              t.hour,
              t.minute,
            );
          });
        }

        return SafeArea(
          child: Padding(
            padding: EdgeInsets.fromLTRB(
              16,
              4,
              16,
              MediaQuery.viewInsetsOf(ctx).bottom + 16,
            ),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    existing == null ? 'إضافة تنبيه / تذكير جديد' : 'تعديل التذكير',
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      fontSize: 16.5,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: titleCtrl,
                    autofocus: existing == null,
                    decoration: InputDecoration(
                      labelText: ctx.tr('عنوان التذكير *'),
                      hintText: ctx.tr('مثال: تحصيل دفعة / مراجعة بضاعة / سداد مورد'),
                      prefixIcon: const Icon(Icons.notifications_active_outlined),
                    ),
                  ),
                  const SizedBox(height: 10),
                  DropdownButtonFormField<int?>(
                    initialValue: accounts.any((a) => a.id == selectedAccountId)
                        ? selectedAccountId
                        : null,
                    decoration: InputDecoration(
                      labelText: ctx.tr('الحساب المرتبط (اختياري)'),
                      prefixIcon: const Icon(Icons.person_outline),
                    ),
                    items: [
                      DropdownMenuItem<int?>(
                        value: null,
                        child: Text(ctx.tr('تذكير عام (غير مرتبط بحساب)')),
                      ),
                      for (final acc in accounts)
                        if (acc.id != null)
                          DropdownMenuItem<int?>(
                            value: acc.id,
                            child: Text(
                              '${acc.name} (${acc.kind.label})',
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                    ],
                    onChanged: presetAccountId != null && existing == null
                        ? null
                        : (v) => setModalState(() => selectedAccountId = v),
                  ),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: pickDate,
                          icon: const Icon(Icons.calendar_today_outlined, size: 17),
                          label: Text(
                            Fmt.date(dueAt),
                            style: const TextStyle(fontWeight: FontWeight.w700),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: pickTime,
                          icon: const Icon(Icons.access_time_rounded, size: 17),
                          label: Text(
                            '${dueAt.hour.toString().padLeft(2, '0')}:${dueAt.minute.toString().padLeft(2, '0')}',
                            style: const TextStyle(fontWeight: FontWeight.w700),
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Text(
                    'التكرار',
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w700,
                      color: AppColors.text2Of(ctx),
                    ),
                  ),
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final opt in const [
                        ('', 'مرة واحدة'),
                        ('daily', 'يومي'),
                        ('weekly', 'أسبوعي'),
                        ('monthly', 'شهري'),
                      ])
                        ChoiceChip(
                          label: Text(opt.$2),
                          selected: repeatRule == opt.$1,
                          onSelected: (_) =>
                              setModalState(() => repeatRule = opt.$1),
                        ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: noteCtrl,
                    maxLines: 2,
                    decoration: InputDecoration(
                      labelText: ctx.tr('ملاحظات إضافية (اختياري)'),
                      prefixIcon: const Icon(Icons.notes_outlined),
                    ),
                  ),
                  SwitchListTile.adaptive(
                    contentPadding: EdgeInsets.zero,
                    value: notifyLocally,
                    onChanged: (v) => setModalState(() => notifyLocally = v),
                    title: Text(
                      context.tr('إصدار إشعار داخلي عند حلول الموعد'),
                      style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700),
                    ),
                  ),
                  const SizedBox(height: 8),
                  FilledButton.icon(
                    onPressed: saving
                        ? null
                        : () async {
                            final title = titleCtrl.text.trim();
                            if (title.isEmpty) {
                              showSnack(ctx, 'أدخل عنوان التذكير أولاً', error: true);
                              return;
                            }
                            setModalState(() => saving = true);
                            try {
                              final now = DateTime.now();
                              final me = ref.read(activeShiftOperatorProvider).valueOrNull ??
                                  ref.read(currentUserProvider).valueOrNull;
                              final rem = existing != null
                                  ? existing.copyWith(
                                      accountId: selectedAccountId,
                                      clearAccountId: selectedAccountId == null,
                                      title: title,
                                      note: noteCtrl.text.trim(),
                                      dueAt: dueAt,
                                      repeatRule: repeatRule,
                                      notifyLocally: notifyLocally,
                                      notifiedAt: '',
                                    )
                                  : Reminder(
                                      accountId: selectedAccountId,
                                      title: title,
                                      note: noteCtrl.text.trim(),
                                      dueAt: dueAt,
                                      repeatRule: repeatRule,
                                      notifyLocally: notifyLocally,
                                      createdByUserId: me?.id,
                                      createdAt: now,
                                      updatedAt: now,
                                    );
                              await ref.read(repoProvider).saveReminder(rem);
                              bump(ref);
                              Sfx.pop();
                              if (ctx.mounted) Navigator.pop(ctx, true);
                            } catch (e) {
                              setModalState(() => saving = false);
                              if (ctx.mounted) {
                                showSnack(ctx, 'تعذر حفظ التذكير: $e', error: true);
                              }
                            }
                          },
                    icon: const Icon(Icons.save_outlined),
                    label: Text(existing == null ? 'حفظ التذكير' : 'تحديث التذكير'),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    ),
  );

  titleCtrl.dispose();
  noteCtrl.dispose();
  return saved == true;
}

/// نافذة إدارة التنبيهات والتذكيرات الخاصة بحساب معيّن.
Future<void> openAccountRemindersSheet(
  BuildContext context,
  WidgetRef ref, {
  required Account account,
}) async {
  final accId = account.id;
  if (accId == null) return;
  Sfx.tap();
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    builder: (_) => _AccountRemindersSheet(account: account),
  );
}

class _AccountRemindersSheet extends ConsumerWidget {
  final Account account;
  const _AccountRemindersSheet({required this.account});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final accId = account.id!;
    final async = ref.watch(accountRemindersProvider(accId));
    final me = ref.watch(currentUserProvider).valueOrNull;
    final isOwner = ref.watch(isOwnerProvider).valueOrNull ?? false;
    final canAdd = isOwner || me == null || me.can('add_tx');
    final canEdit = isOwner || me == null || me.can('edit_tx');
    final canDelete = isOwner || (me?.can('delete_tx') ?? false);

    return SafeArea(
      child: DraggableScrollableSheet(
        initialChildSize: 0.62,
        minChildSize: 0.4,
        maxChildSize: 0.9,
        expand: false,
        builder: (ctx, scrollCtrl) => Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          ctx.tr('تنبيهات وتذكيرات الحساب'),
                          style: const TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                        Text(
                          account.name,
                          style: TextStyle(
                            fontSize: 12.5,
                            color: AppColors.text2Of(ctx),
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (canAdd)
                    FilledButton.icon(
                      onPressed: () => openReminderForm(
                        ctx,
                        ref,
                        presetAccountId: accId,
                      ),
                      icon: const Icon(Icons.add_alarm_rounded, size: 18),
                      label: Text(context.tr('تذكير جديد')),
                    ),
                ],
              ),
              const Divider(height: 18),
              Expanded(
                child: async.when(
                  loading: () =>
                      const Center(child: CircularProgressIndicator()),
                  error: (e, _) => EmptyState(
                    icon: Icons.error_outline,
                    title: 'تعذّر تحميل التذكيرات',
                    message: '$e',
                  ),
                  data: (list) {
                    if (list.isEmpty) {
                      return ListView(
                        controller: scrollCtrl,
                        children: const [
                          SizedBox(height: 40),
                          EmptyState(
                            icon: Icons.alarm_off_outlined,
                            title: 'لا توجد تذكيرات لهذا الحساب',
                            message:
                                'أضف تذكيراً لموعد السداد أو المتابعة الدورية.',
                          ),
                        ],
                      );
                    }
                    return ListView.separated(
                      controller: scrollCtrl,
                      itemCount: list.length,
                      separatorBuilder: (_, __) => const SizedBox(height: 8),
                      itemBuilder: (ctx, i) {
                        final r = list[i];
                        return _ReminderCard(
                          reminder: r,
                          accountName: null,
                          onToggle: () async {
                            try {
                              await ref
                                  .read(repoProvider)
                                  .toggleReminderDone(r);
                              bump(ref);
                            } catch (e) {
                              if (ctx.mounted) {
                                showSnack(ctx, '$e', error: true);
                              }
                            }
                          },
                          onEdit: canEdit
                              ? () => openReminderForm(
                                    ctx,
                                    ref,
                                    presetAccountId: accId,
                                    existing: r,
                                  )
                              : null,
                          onDelete: canDelete && r.id != null
                              ? () async {
                                  final ok = await confirmDialog(
                                    ctx,
                                    title: 'حذف التذكير',
                                    message: 'هل تريد حذف «${r.title}»؟',
                                    confirmText: 'حذف',
                                    danger: true,
                                  );
                                  if (!ok) return;
                                  await ref
                                      .read(repoProvider)
                                      .deleteReminder(r.id!);
                                  bump(ref);
                                }
                              : null,
                        );
                      },
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// شاشة إدارة كافة التنبيهات والتذكيرات اليدوية (العامة والمرتبطة بالحسابات).
class RemindersScreen extends ConsumerStatefulWidget {
  const RemindersScreen({super.key});

  @override
  ConsumerState<RemindersScreen> createState() => _RemindersScreenState();
}

class _RemindersScreenState extends ConsumerState<RemindersScreen> {
  String _statusFilter = 'pending'; // pending | all | done
  String _query = '';
  final _searchCtrl = TextEditingController();

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final async = ref.watch(remindersProvider);
    final accounts = ref.watch(allAccountsProvider).valueOrNull ?? const <Account>[];
    final accMap = <int, Account>{
      for (final a in accounts)
        if (a.id != null) a.id!: a,
    };

    final me = ref.watch(currentUserProvider).valueOrNull;
    final isOwner = ref.watch(isOwnerProvider).valueOrNull ?? false;
    final canAdd = isOwner || me == null || me.can('add_tx');
    final canEdit = isOwner || me == null || me.can('edit_tx');
    final canDelete = isOwner || (me?.can('delete_tx') ?? false);

    return Scaffold(
      body: RefreshIndicator(
        onRefresh: () async {
          await ref.read(repoProvider).scanAndNotifyDueReminders();
          bump(ref);
        },
        child: async.when(
          loading: () => const Center(child: CircularProgressIndicator()),
          error: (e, _) => EmptyState(
            icon: Icons.error_outline,
            title: 'تعذّر تحميل التنبيهات',
            message: '$e',
          ),
          data: (all) {
            final pendingCount = all.where((r) => r.isPending).length;
            final overdueCount = all.where((r) => r.isOverdue).length;
            final q = _query.trim().toLowerCase();

            final filtered = all.where((r) {
              if (_statusFilter == 'pending' && !r.isPending) return false;
              if (_statusFilter == 'done' && !r.isDone) return false;
              if (q.isNotEmpty) {
                final accName = r.accountId != null
                    ? (accMap[r.accountId!]?.name.toLowerCase() ?? '')
                    : '';
                final matches = r.title.toLowerCase().contains(q) ||
                    r.note.toLowerCase().contains(q) ||
                    accName.contains(q);
                if (!matches) return false;
              }
              return true;
            }).toList();

            if (isDesktopLayout(context)) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  DesktopPageHeader(
                    icon: Icons.notifications_active_outlined,
                    title: 'التنبيهات والتذكيرات',
                    subtitle: 'متابعة مواعيد التحصيل والسداد والمهام المجدولة',
                    countLabel: '$pendingCount نشط',
                    accentColor: overdueCount > 0
                        ? AppColors.dangerOf(context)
                        : AppColors.amber,
                    actions: [
                      if (canAdd)
                        FilledButton.icon(
                          onPressed: () => openReminderForm(context, ref),
                          icon: const Icon(Icons.add_alarm_rounded, size: 18),
                          label: Text(context.tr('تذكير جديد')),
                        ),
                    ],
                  ),
                  Expanded(
                    child: ListView(
                      padding: const EdgeInsets.only(bottom: 24),
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: DesktopHeroStatCard(
                                title: 'التنبيهات النشطة',
                                value: '$pendingCount',
                                icon: Icons.notifications_active_rounded,
                                color: AppColors.primaryOf(context),
                              ),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: DesktopHeroStatCard(
                                title: 'تذكيرات متأخرة / مستحقة',
                                value: '$overdueCount',
                                icon: Icons.alarm_on_rounded,
                                color: overdueCount > 0
                                    ? AppColors.dangerOf(context)
                                    : AppColors.greenOf(context),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 12),
                        DesktopToolbar(
                          searchField: TextField(
                            controller: _searchCtrl,
                            onChanged: (v) => setState(() => _query = v),
                            decoration: InputDecoration(
                              isDense: true,
                              hintText: context.tr('ابحث بالعنوان أو الملاحظة أو اسم الحساب...'),
                              prefixIcon: const Icon(Icons.search, size: 18),
                              suffixIcon: _query.isNotEmpty
                                  ? IconButton(
                                      onPressed: () {
                                        _searchCtrl.clear();
                                        setState(() => _query = '');
                                      },
                                      icon: const Icon(Icons.close, size: 17),
                                    )
                                  : null,
                            ),
                          ),
                          filters: [
                            for (final tab in const [
                              ('pending', 'القادمة والمستحقة'),
                              ('all', 'الكل'),
                              ('done', 'المكتملة'),
                            ])
                              ChoiceChip(
                                visualDensity: VisualDensity.compact,
                                label: Text(tab.$2),
                                selected: _statusFilter == tab.$1,
                                onSelected: (_) =>
                                    setState(() => _statusFilter = tab.$1),
                              ),
                          ],
                        ),
                        const SizedBox(height: 12),
                        DesktopDataTable(
                          columns: const [
                            DesktopTableColumn(
                              label: 'إنجاز',
                              minWidth: 54,
                              flex: 1,
                              alignment: AlignmentDirectional.center,
                            ),
                            DesktopTableColumn(
                              label: 'العنوان والملاحظة',
                              minWidth: 220,
                              flex: 4,
                            ),
                            DesktopTableColumn(
                              label: 'الحساب المرتبط',
                              minWidth: 140,
                              flex: 2,
                            ),
                            DesktopTableColumn(
                              label: 'الموعد',
                              minWidth: 140,
                              flex: 2,
                            ),
                            DesktopTableColumn(
                              label: 'التكرار / الحالة',
                              minWidth: 120,
                              flex: 2,
                            ),
                            DesktopTableColumn(
                              label: 'إجراءات',
                              minWidth: 110,
                              flex: 1,
                              alignment: AlignmentDirectional.centerEnd,
                            ),
                          ],
                          emptyState: Padding(
                            padding: const EdgeInsets.symmetric(vertical: 34),
                            child: EmptyState(
                              icon: Icons.notifications_none_rounded,
                              title: _statusFilter == 'pending'
                                  ? 'لا توجد تذكيرات معلّقة'
                                  : 'لا توجد نتائج مطابقة',
                              message:
                                  'اضغط «تذكير جديد» لجدولة موعد سداد أو مهمة.',
                            ),
                          ),
                          rows: [
                            for (final r in filtered)
                              () {
                                final accName = r.accountId != null
                                    ? accMap[r.accountId!]?.name
                                    : null;
                                final overdue = r.isOverdue;
                                final done = r.isDone;
                                final statusColor = done
                                    ? AppColors.greenOf(context)
                                    : (overdue
                                        ? AppColors.dangerOf(context)
                                        : AppColors.primaryOf(context));
                                return DesktopTableRowData(
                                  cells: [
                                    Checkbox(
                                      value: done,
                                      onChanged: (_) async {
                                        try {
                                          await ref
                                              .read(repoProvider)
                                              .toggleReminderDone(r);
                                          bump(ref);
                                        } catch (e) {
                                          if (context.mounted) {
                                            showSnack(context, '$e', error: true);
                                          }
                                        }
                                      },
                                      activeColor: AppColors.greenOf(context),
                                    ),
                                    Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Text(
                                          r.title,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 13.5,
                                            fontWeight: FontWeight.w800,
                                            decoration: done
                                                ? TextDecoration.lineThrough
                                                : null,
                                            color: done
                                                ? AppColors.text3Of(context)
                                                : AppColors.textOf(context),
                                          ),
                                        ),
                                        if (r.note.trim().isNotEmpty)
                                          Text(
                                            r.note.trim(),
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontSize: 11.5,
                                              color: AppColors.text2Of(context),
                                            ),
                                          ),
                                      ],
                                    ),
                                    accName != null && accName.trim().isNotEmpty
                                        ? InkWell(
                                            onTap: accMap.containsKey(r.accountId)
                                                ? () => Navigator.of(context).push(
                                                      MaterialPageRoute(
                                                        builder: (_) =>
                                                            AccountDetailScreen(
                                                          accountId: r.accountId!,
                                                        ),
                                                      ),
                                                    )
                                                : null,
                                            child: Text(
                                              accName,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                fontSize: 12.5,
                                                fontWeight: FontWeight.w700,
                                                color: AppColors.primaryOf(
                                                  context,
                                                ),
                                              ),
                                            ),
                                          )
                                        : Text(
                                            context.tr('عام'),
                                            style: TextStyle(
                                              fontSize: 12,
                                              color: AppColors.text3Of(context),
                                            ),
                                          ),
                                    Text(
                                      Fmt.dateTime(r.dueAt),
                                      style: TextStyle(
                                        fontSize: 12,
                                        fontWeight: FontWeight.w700,
                                        color: statusColor,
                                      ),
                                    ),
                                    Wrap(
                                      spacing: 4,
                                      runSpacing: 4,
                                      children: [
                                        DesktopStatusBadge(
                                          label: done
                                              ? 'مكتمل'
                                              : (overdue ? 'مستحق' : 'مجدول'),
                                          color: statusColor,
                                        ),
                                        if (r.repeatRule.isNotEmpty)
                                          DesktopStatusBadge(
                                            label: r.repeatLabel,
                                            color: AppColors.infoOf(context),
                                          ),
                                      ],
                                    ),
                                    Row(
                                      mainAxisAlignment: MainAxisAlignment.end,
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        if (canEdit)
                                          IconButton(
                                            tooltip: context.tr('تعديل'),
                                            icon: const Icon(
                                              Icons.edit_outlined,
                                              size: 18,
                                            ),
                                            onPressed: () => openReminderForm(
                                              context,
                                              ref,
                                              existing: r,
                                            ),
                                          ),
                                        if (canDelete && r.id != null)
                                          IconButton(
                                            tooltip: context.tr('حذف'),
                                            icon: Icon(
                                              Icons.delete_outline,
                                              size: 18,
                                              color: AppColors.dangerOf(context),
                                            ),
                                            onPressed: () async {
                                              final ok = await confirmDialog(
                                                context,
                                                title: 'حذف التذكير',
                                                message:
                                                    'هل تريد حذف «${r.title}»؟',
                                                confirmText: 'حذف',
                                                danger: true,
                                              );
                                              if (!ok) return;
                                              await ref
                                                  .read(repoProvider)
                                                  .deleteReminder(r.id!);
                                              bump(ref);
                                            },
                                          ),
                                      ],
                                    ),
                                  ],
                                );
                              }(),
                          ],
                        ),
                      ],
                    ),
                  ),
                ],
              );
            }

            return ListView(
              padding: const EdgeInsets.fromLTRB(14, 10, 14, 24),
              children: [
                Card(
                  margin: EdgeInsets.zero,
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Row(
                      children: [
                        Container(
                          width: 42,
                          height: 42,
                          decoration: BoxDecoration(
                            color: (overdueCount > 0
                                    ? AppColors.dangerOf(context)
                                    : AppColors.amber)
                                .withValues(alpha: 0.14),
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Icon(
                            overdueCount > 0
                                ? Icons.alarm_on_rounded
                                : Icons.notifications_active_rounded,
                            color: overdueCount > 0
                                ? AppColors.dangerOf(context)
                                : AppColors.amber,
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                'التنبيهات والتذكيرات النشطة: $pendingCount',
                                style: const TextStyle(
                                  fontWeight: FontWeight.w800,
                                  fontSize: 14.5,
                                ),
                              ),
                              Text(
                                overdueCount > 0
                                    ? 'يوجد $overdueCount تذكير مستحق أو متأخر الآن'
                                    : 'يمكنك ربط التذكيرات بالعملاء والموردين أو إضافتها كمهام عامة',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: overdueCount > 0
                                      ? AppColors.dangerOf(context)
                                      : AppColors.text2Of(context),
                                  fontWeight: overdueCount > 0
                                      ? FontWeight.w700
                                      : FontWeight.w500,
                                ),
                              ),
                            ],
                          ),
                        ),
                        if (canAdd) ...[
                          const SizedBox(width: 8),
                          FilledButton.icon(
                            onPressed: () => openReminderForm(context, ref),
                            icon: const Icon(Icons.add_alarm_rounded, size: 18),
                            label: Text(context.tr('تذكير جديد')),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: _searchCtrl,
                  onChanged: (v) => setState(() => _query = v),
                  decoration: InputDecoration(
                    hintText: context.tr('ابحث بالعنوان أو الملاحظة أو اسم الحساب...'),
                    prefixIcon: const Icon(Icons.search),
                    suffixIcon: _query.isNotEmpty
                        ? IconButton(
                            onPressed: () {
                              _searchCtrl.clear();
                              setState(() => _query = '');
                            },
                            icon: const Icon(Icons.close),
                          )
                        : null,
                  ),
                ),
                const SizedBox(height: 10),
                Wrap(
                  spacing: 8,
                  children: [
                    for (final tab in const [
                      ('pending', 'القادمة والمستحقة'),
                      ('all', 'الكل'),
                      ('done', 'المكتملة'),
                    ])
                      ChoiceChip(
                        label: Text(tab.$2),
                        selected: _statusFilter == tab.$1,
                        onSelected: (_) =>
                            setState(() => _statusFilter = tab.$1),
                      ),
                  ],
                ),
                const SizedBox(height: 12),
                if (filtered.isEmpty)
                  Card(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 34),
                      child: EmptyState(
                        icon: Icons.notifications_none_rounded,
                        title: _statusFilter == 'pending'
                            ? 'لا توجد تذكيرات معلّقة'
                            : 'لا توجد نتائج مطابقة',
                        message: 'اضغط «تذكير جديد» لجدولة موعد سداد أو مهمة.',
                      ),
                    ),
                  )
                else
                  for (final r in filtered) ...[
                    _ReminderCard(
                      reminder: r,
                      accountName: r.accountId != null
                          ? accMap[r.accountId!]?.name
                          : null,
                      onOpenAccount: r.accountId != null &&
                              accMap.containsKey(r.accountId)
                          ? () => Navigator.of(context).push(
                                MaterialPageRoute(
                                  builder: (_) => AccountDetailScreen(
                                    accountId: r.accountId!,
                                  ),
                                ),
                              )
                          : null,
                      onToggle: () async {
                        try {
                          await ref.read(repoProvider).toggleReminderDone(r);
                          bump(ref);
                        } catch (e) {
                          if (context.mounted) {
                            showSnack(context, '$e', error: true);
                          }
                        }
                      },
                      onEdit: canEdit
                          ? () => openReminderForm(context, ref, existing: r)
                          : null,
                      onDelete: canDelete && r.id != null
                          ? () async {
                              final ok = await confirmDialog(
                                context,
                                title: 'حذف التذكير',
                                message: 'هل تريد حذف «${r.title}»؟',
                                confirmText: 'حذف',
                                danger: true,
                              );
                              if (!ok) return;
                              await ref
                                  .read(repoProvider)
                                  .deleteReminder(r.id!);
                              bump(ref);
                            }
                          : null,
                    ),
                    const SizedBox(height: 8),
                  ],
              ],
            );
          },
        ),
      ),
    );
  }
}

class _ReminderCard extends StatelessWidget {
  final Reminder reminder;
  final String? accountName;
  final VoidCallback onToggle;
  final VoidCallback? onEdit;
  final VoidCallback? onDelete;
  final VoidCallback? onOpenAccount;

  const _ReminderCard({
    required this.reminder,
    required this.accountName,
    required this.onToggle,
    this.onEdit,
    this.onDelete,
    this.onOpenAccount,
  });

  @override
  Widget build(BuildContext context) {
    final overdue = reminder.isOverdue;
    final done = reminder.isDone;
    final statusColor = done
        ? AppColors.greenOf(context)
        : (overdue ? AppColors.dangerOf(context) : AppColors.primaryOf(context));

    return Card(
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(
          color: overdue
              ? AppColors.dangerOf(context).withValues(alpha: 0.45)
              : AppColors.borderOf(context),
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Checkbox(
              value: done,
              onChanged: (_) => onToggle(),
              activeColor: AppColors.greenOf(context),
            ),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          reminder.title,
                          style: TextStyle(
                            fontSize: 14.5,
                            fontWeight: FontWeight.w800,
                            decoration:
                                done ? TextDecoration.lineThrough : null,
                            color: done
                                ? AppColors.text3Of(context)
                                : AppColors.textOf(context),
                          ),
                        ),
                      ),
                      if (overdue)
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 7,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: AppColors.dangerOf(context)
                                .withValues(alpha: 0.14),
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Text(
                            'مستحق',
                            style: TextStyle(
                              fontSize: 10.5,
                              fontWeight: FontWeight.w800,
                              color: AppColors.dangerOf(context),
                            ),
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.schedule_rounded,
                            size: 13.5,
                            color: statusColor,
                          ),
                          const SizedBox(width: 4),
                          Text(
                            Fmt.dateTime(reminder.dueAt),
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w700,
                              color: statusColor,
                            ),
                          ),
                        ],
                      ),
                      if (reminder.repeatRule.isNotEmpty)
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 1.5,
                          ),
                          decoration: BoxDecoration(
                            color: AppColors.infoSoftOf(context),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(
                            reminder.repeatLabel,
                            style: TextStyle(
                              fontSize: 10.5,
                              fontWeight: FontWeight.w700,
                              color: AppColors.infoOf(context),
                            ),
                          ),
                        ),
                      if (accountName != null && accountName!.trim().isNotEmpty)
                        InkWell(
                          onTap: onOpenAccount,
                          borderRadius: BorderRadius.circular(6),
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 7,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: AppColors.primarySoftOf(context),
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.person_outline,
                                  size: 12,
                                  color: AppColors.primaryOf(context),
                                ),
                                const SizedBox(width: 3),
                                Text(
                                  accountName!,
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w700,
                                    color: AppColors.primaryOf(context),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                    ],
                  ),
                  if (reminder.note.trim().isNotEmpty) ...[
                    const SizedBox(height: 4),
                    Text(
                      reminder.note.trim(),
                      style: TextStyle(
                        fontSize: 12.5,
                        color: AppColors.text2Of(context),
                      ),
                    ),
                  ],
                ],
              ),
            ),
            if (onEdit != null || onDelete != null)
              PopupMenuButton<String>(
                icon: const Icon(Icons.more_vert_rounded, size: 19),
                onSelected: (v) {
                  if (v == 'edit') onEdit?.call();
                  if (v == 'delete') onDelete?.call();
                },
                itemBuilder: (_) => [
                  if (onEdit != null)
                    PopupMenuItem(
                      value: 'edit',
                      child: Text(context.tr('تعديل')),
                    ),
                  if (onDelete != null)
                    PopupMenuItem(
                      value: 'delete',
                      child: Text(
                        context.tr('حذف'),
                        style: TextStyle(color: AppColors.dangerOf(context)),
                      ),
                    ),
                ],
              ),
          ],
        ),
      ),
    );
  }
}
