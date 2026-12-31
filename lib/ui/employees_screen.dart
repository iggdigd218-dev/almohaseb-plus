import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/accounting.dart';
import '../core/desktop.dart';
import '../core/format.dart';
import '../core/models.dart';
import '../core/sfx.dart';
import '../core/theme.dart';
import '../data/providers.dart';
import '../data/repository.dart' show RepoErpExtension;
import 'desktop_widgets.dart';
import 'widgets.dart';
import '../core/l10n.dart';

/// شاشة شؤون الموظفين والرواتب والسلف (Phase 3 ERP).
class EmployeesScreen extends ConsumerStatefulWidget {
  const EmployeesScreen({super.key});

  @override
  ConsumerState<EmployeesScreen> createState() => _EmployeesScreenState();
}

class _EmployeesScreenState extends ConsumerState<EmployeesScreen> {
  String _query = '';
  bool _showInactive = false;

  @override
  Widget build(BuildContext context) {
    final isOwnerAsync = ref.watch(isOwnerProvider);
    final scopeAsync = ref.watch(totalsScopeContextProvider);
    final isOwner = isOwnerAsync.valueOrNull == true;
    final isManager = scopeAsync.valueOrNull?.isManagerScope ?? false;
    final canManagePayroll = isOwner || isManager;
    if (!canManagePayroll &&
        (isOwnerAsync.isLoading || scopeAsync.isLoading)) {
      return const Center(child: CircularProgressIndicator());
    }
    if (!canManagePayroll) {
      return const EmptyState(
        icon: Icons.lock_outline_rounded,
        title: 'صلاحية مقيدة بالمالك أو المدير',
        message:
            'عرض رواتب الموظفين والسلف وإدارة شؤون الكادر محصور بمالك المنشأة أو المدير المخوّل فقط.',
      );
    }
    final asyncEmps = ref.watch(employeesProvider);
    final currencies =
        ref.watch(currenciesProvider).valueOrNull ?? kDefaultCurrencies;
    final curByCode = {
      for (final c in currencies) c.code.trim().toUpperCase(): c,
    };
    final defCur =
        currencies.isNotEmpty ? currencies.first : kDefaultCurrencies.first;
    final isDesktop = isDesktopLayout(context);

    return asyncEmps.when(
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (e, _) => EmptyState(
        icon: Icons.error_outline,
        title: 'تعذّر تحميل الموظفين',
        message: '$e',
      ),
      data: (all) {
        final activeList = all.where((e) => e.active).toList();
        final totalPayroll =
            activeList.fold<double>(0, (s, e) => s + e.baseSalary);
        final totalAdvances =
            all.fold<double>(0, (s, e) => s + e.outstandingAdvances);

        final q = _query.trim().toLowerCase();
        final filtered = all.where((e) {
          if (!_showInactive && !e.active) return false;
          if (q.isEmpty) return true;
          return '${e.name} ${e.jobTitle} ${e.department} ${e.phone}'
              .toLowerCase()
              .contains(q);
        }).toList();

        if (isDesktop) {
          return Column(
            children: [
              DesktopPageHeader(
                icon: Icons.badge_rounded,
                title: 'الموظفون والرواتب والسلف',
                subtitle: 'إدارة بيانات الكادر، الرواتب الشهرية، السلف، والخصومات',
                countLabel: '${activeList.length} نشط',
                actions: [
                  FilledButton.icon(
                    onPressed: () => _openEmployeeDialog(
                      context,
                      ref,
                      currencies: currencies,
                    ),
                    icon: const Icon(Icons.person_add_outlined, size: 18),
                    label: Text(context.tr('إضافة موظف جديد')),
                  ),
                ],
              ),
              Row(
                children: [
                  Expanded(
                    child: DesktopHeroStatCard(
                      title: 'الموظفون النشطون',
                      value: '${activeList.length}',
                      caption: 'من إجمالي ${all.length} موظف',
                      icon: Icons.badge_outlined,
                      color: AppColors.primaryOf(context),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: DesktopHeroStatCard(
                      title: 'إجمالي الرواتب الشهرية',
                      value:
                          '${Fmt.money(totalPayroll, defCur.decimal)} ${defCur.symbol}',
                      icon: Icons.payments_outlined,
                      color: AppColors.greenOf(context),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: DesktopHeroStatCard(
                      title: 'السلف القائمة المستحقة',
                      value:
                          '${Fmt.money(totalAdvances, defCur.decimal)} ${defCur.symbol}',
                      icon: Icons.request_quote_outlined,
                      color: AppColors.accentOf(context),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              DesktopToolbar(
                searchField: SizedBox(
                  height: 38,
                  child: TextField(
                    style: TextStyle(
                        fontSize: 13, color: AppColors.textOf(context)),
                    decoration: InputDecoration(
                      hintText: context.tr('بحث عن موظف بالاسم أو الوظيفة أو القسم…'),
                      prefixIcon: const Icon(Icons.search_rounded, size: 18),
                      isDense: true,
                    ),
                    onChanged: (v) => setState(() => _query = v),
                  ),
                ),
                filters: [
                  FilterChip(
                    selected: _showInactive,
                    label: Text(context.tr('إظهار غير النشطين'),
                        style: const TextStyle(fontSize: 12)),
                    onSelected: (v) => setState(() => _showInactive = v),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Expanded(
                child: filtered.isEmpty
                    ? const EmptyState(
                        icon: Icons.people_outline_rounded,
                        title: 'لا يوجد موظفون',
                        message:
                            'أضف موظفي المنشأة لإدارة الرواتب والسلف والمكافآت.',
                      )
                    : DesktopDataTable(
                        shrinkWrap: false,
                        rowMinHeight: 54,
                        columns: const [
                          DesktopTableColumn(
                            label: 'الموظف',
                            minWidth: 170,
                            flex: 2,
                          ),
                          DesktopTableColumn(
                            label: 'الوظيفة والقسم',
                            minWidth: 150,
                            flex: 2,
                          ),
                          DesktopTableColumn(
                            label: 'الراتب الأساسي',
                            minWidth: 115,
                            flex: 1,
                            alignment: AlignmentDirectional.centerEnd,
                          ),
                          DesktopTableColumn(
                            label: 'السلف القائمة',
                            minWidth: 115,
                            flex: 1,
                            alignment: AlignmentDirectional.centerEnd,
                          ),
                          DesktopTableColumn(
                            label: 'الحالة',
                            minWidth: 85,
                            flex: 1,
                            alignment: AlignmentDirectional.center,
                          ),
                          DesktopTableColumn(
                            label: 'إجراءات',
                            minWidth: 230,
                            flex: 2,
                            alignment: AlignmentDirectional.centerEnd,
                          ),
                        ],
                        rows: [
                          for (final emp in filtered)
                            () {
                              final cDef = curByCode[
                                      emp.currency.trim().toUpperCase()] ??
                                  defCur;
                              final dec = cDef.decimal;
                              final sym = cDef.symbol;
                              return DesktopTableRowData(
                                onTap: () => _openLedgerSheet(
                                    context, ref, emp, curByCode),
                                cells: [
                                  Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Text(
                                        emp.name,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(
                                            fontSize: 13.5,
                                            fontWeight: FontWeight.w800),
                                      ),
                                      if (emp.phone.isNotEmpty)
                                        Text(
                                          emp.phone,
                                          style: TextStyle(
                                              fontSize: 11,
                                              color:
                                                  AppColors.text3Of(context)),
                                        ),
                                    ],
                                  ),
                                  Text(
                                    [
                                      if (emp.jobTitle.isNotEmpty) emp.jobTitle,
                                      if (emp.department.isNotEmpty)
                                        emp.department,
                                    ].join(' • ').isEmpty
                                        ? '—'
                                        : [
                                            if (emp.jobTitle.isNotEmpty)
                                              emp.jobTitle,
                                            if (emp.department.isNotEmpty)
                                              emp.department,
                                          ].join(' • '),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                        fontSize: 12,
                                        color: AppColors.text2Of(context)),
                                  ),
                                  Text(
                                    '${Fmt.money(emp.baseSalary, dec)} $sym',
                                    style: desktopTabularStyle(context,
                                        fontSize: 13,
                                        fontWeight: FontWeight.w900,
                                        color: AppColors.greenOf(context)),
                                  ),
                                  Text(
                                    emp.outstandingAdvances > 0
                                        ? '${Fmt.money(emp.outstandingAdvances, dec)} $sym'
                                        : '0',
                                    style: desktopTabularStyle(
                                      context,
                                      fontSize: 12.5,
                                      color: emp.outstandingAdvances > 0
                                          ? AppColors.accentOf(context)
                                          : AppColors.text3Of(context),
                                    ),
                                  ),
                                  DesktopStatusBadge(
                                    label: emp.active ? 'نشط' : 'غير نشط',
                                    color: emp.active
                                        ? AppColors.greenOf(context)
                                        : AppColors.text3Of(context),
                                  ),
                                  Wrap(
                                    spacing: 4,
                                    alignment: WrapAlignment.end,
                                    children: [
                                      TextButton.icon(
                                        style: TextButton.styleFrom(
                                          visualDensity: VisualDensity.compact,
                                          foregroundColor:
                                              AppColors.greenOf(context),
                                        ),
                                        onPressed: () => _openPaySalaryDialog(
                                            context, ref, emp, curByCode),
                                        icon: const Icon(
                                            Icons.payments_outlined,
                                            size: 15),
                                        label: Text(context.tr('صرف راتب'),
                                            style: const TextStyle(fontSize: 11.5)),
                                      ),
                                      TextButton.icon(
                                        style: TextButton.styleFrom(
                                          visualDensity: VisualDensity.compact,
                                          foregroundColor:
                                              AppColors.accentOf(context),
                                        ),
                                        onPressed: () => _openLedgerEntryDialog(
                                            context, ref, emp, curByCode),
                                        icon: const Icon(
                                            Icons.request_quote_outlined,
                                            size: 15),
                                        label: Text(context.tr('سلفة/خصم'),
                                            style: const TextStyle(fontSize: 11.5)),
                                      ),
                                      IconButton(
                                        tooltip: context.tr('تعديل'),
                                        visualDensity: VisualDensity.compact,
                                        icon: const Icon(Icons.edit_outlined,
                                            size: 17),
                                        onPressed: () => _openEmployeeDialog(
                                          context,
                                          ref,
                                          existing: emp,
                                          currencies: currencies,
                                        ),
                                      ),
                                      IconButton(
                                        tooltip: context.tr('حذف'),
                                        visualDensity: VisualDensity.compact,
                                        icon: Icon(Icons.delete_outline,
                                            size: 17,
                                            color: AppColors.dangerOf(context)),
                                        onPressed: () async {
                                          final ok = await confirmDialog(
                                            context,
                                            title: 'حذف الموظف',
                                            message:
                                                'هل تريد حذف «${emp.name}»؟ ستبقى الحركات المالية التاريخية محفوظة.',
                                            confirmText: 'حذف',
                                            danger: true,
                                          );
                                          if (!ok) return;
                                          try {
                                            await ref
                                                .read(repoProvider)
                                                .deleteEmployee(emp.id!);
                                            bump(ref);
                                          } catch (e) {
                                            if (context.mounted) {
                                              showSnack(context, '$e',
                                                  error: true);
                                            }
                                          }
                                        },
                                      ),
                                    ],
                                  ),
                                ],
                              );
                            }(),
                        ],
                      ),
              ),
            ],
          );
        }

        return ListView(
          padding: const EdgeInsets.fromLTRB(12, 12, 12, 90),
          children: [
            StatCardGrid(
              children: [
                StatCard(
                  title: 'الموظفون النشطون',
                  value: '${activeList.length}',
                  icon: Icons.badge_outlined,
                  color: AppColors.primaryOf(context),
                ),
                StatCard(
                  title: 'الرواتب الشهرية',
                  value: '${Fmt.money(totalPayroll, defCur.decimal)} ${defCur.symbol}',
                  icon: Icons.payments_outlined,
                  color: AppColors.greenOf(context),
                ),
                if (totalAdvances > 0)
                  StatCard(
                    title: 'السلف المستحقة',
                    value:
                        '${Fmt.money(totalAdvances, defCur.decimal)} ${defCur.symbol}',
                    icon: Icons.request_quote_outlined,
                    color: AppColors.accentOf(context),
                  ),
              ],
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    decoration: InputDecoration(
                      hintText: context.tr('بحث عن موظف بالاسم أو الوظيفة أو القسم...'),
                      prefixIcon: const Icon(Icons.search_rounded),
                      isDense: true,
                    ),
                    onChanged: (v) => setState(() => _query = v),
                  ),
                ),
                const SizedBox(width: 8),
                FilterChip(
                  selected: _showInactive,
                  label: Text(context.tr('غير النشطين')),
                  onSelected: (v) => setState(() => _showInactive = v),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Align(
              alignment: Alignment.centerRight,
              child: FilledButton.icon(
                onPressed: () => _openEmployeeDialog(
                  context,
                  ref,
                  currencies: currencies,
                ),
                icon: const Icon(Icons.person_add_outlined, size: 18),
                label: Text(context.tr('إضافة موظف جديد')),
              ),
            ),
            const SizedBox(height: 12),
            if (filtered.isEmpty)
              const EmptyState(
                icon: Icons.people_outline_rounded,
                title: 'لا يوجد موظفون',
                message: 'أضف موظفي المنشأة لإدارة الرواتب والسلف والمكافآت.',
              )
            else
              for (final emp in filtered)
                _EmployeeCard(
                  emp: emp,
                  currencyDef:
                      curByCode[emp.currency.trim().toUpperCase()] ?? defCur,
                  onPaySalary: () =>
                      _openPaySalaryDialog(context, ref, emp, curByCode),
                  onAddMove: () =>
                      _openLedgerEntryDialog(context, ref, emp, curByCode),
                  onLedger: () => _openLedgerSheet(context, ref, emp, curByCode),
                  onEdit: () => _openEmployeeDialog(
                    context,
                    ref,
                    existing: emp,
                    currencies: currencies,
                  ),
                  onDelete: () async {
                    final ok = await confirmDialog(
                      context,
                      title: 'حذف الموظف',
                      message:
                          'هل تريد حذف «${emp.name}»؟ ستبقى الحركات المالية التاريخية محفوظة.',
                      confirmText: 'حذف',
                      danger: true,
                    );
                    if (!ok) return;
                    try {
                      await ref.read(repoProvider).deleteEmployee(emp.id!);
                      bump(ref);
                    } catch (e) {
                      if (context.mounted) showSnack(context, '$e', error: true);
                    }
                  },
                ),
          ],
        );
      },
    );
  }
}

class _EmployeeCard extends StatelessWidget {
  final Employee emp;
  final CurrencyDef currencyDef;
  final VoidCallback onPaySalary;
  final VoidCallback onAddMove;
  final VoidCallback onLedger;
  final VoidCallback onEdit;
  final VoidCallback onDelete;

  const _EmployeeCard({
    required this.emp,
    required this.currencyDef,
    required this.onPaySalary,
    required this.onAddMove,
    required this.onLedger,
    required this.onEdit,
    required this.onDelete,
  });

  @override
  Widget build(BuildContext context) {
    final dec = currencyDef.decimal;
    final sym = currencyDef.symbol;
    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      child: InkWell(
        borderRadius: AppRadius.cardAll,
        onTap: onLedger,
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  CircleAvatar(
                    backgroundColor: (emp.active
                            ? AppColors.primaryOf(context)
                            : AppColors.text3Of(context))
                        .withValues(alpha: 0.12),
                    child: Icon(
                      Icons.person_rounded,
                      color: emp.active
                          ? AppColors.primaryOf(context)
                          : AppColors.text3Of(context),
                    ),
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
                                emp.name,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 15,
                                  fontWeight: FontWeight.w800,
                                ),
                              ),
                            ),
                            if (!emp.active) ...[
                              const SizedBox(width: 6),
                              Pill('غير نشط', color: AppColors.text3Of(context)),
                            ],
                          ],
                        ),
                        const SizedBox(height: 2),
                        Text(
                          [
                            if (emp.jobTitle.isNotEmpty) emp.jobTitle,
                            if (emp.department.isNotEmpty) emp.department,
                            if (emp.phone.isNotEmpty) emp.phone,
                          ].join(' • '),
                          style: TextStyle(
                            fontSize: 12,
                            color: AppColors.text3Of(context),
                          ),
                        ),
                      ],
                    ),
                  ),
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      Text(
                        '${Fmt.money(emp.baseSalary, dec)} $sym',
                        style: TextStyle(
                          fontSize: 15.5,
                          fontWeight: FontWeight.w900,
                          color: AppColors.greenOf(context),
                        ),
                      ),
                      Text(
                        context.tr('الراتب الأساسي'),
                        style: TextStyle(
                          fontSize: 11,
                          color: AppColors.text3Of(context),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
              if (emp.outstandingAdvances > 0) ...[
                const SizedBox(height: 8),
                Pill(
                  'سلف قائمة: ${Fmt.money(emp.outstandingAdvances, dec)} $sym',
                  color: AppColors.accentOf(context),
                  icon: Icons.warning_amber_rounded,
                ),
              ],
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  ActionChip(
                    avatar: Icon(
                      Icons.payments_outlined,
                      size: 16,
                      color: AppColors.greenOf(context),
                    ),
                    label: Text(context.tr('صرف راتب')),
                    onPressed: onPaySalary,
                  ),
                  ActionChip(
                    avatar: Icon(
                      Icons.request_quote_outlined,
                      size: 16,
                      color: AppColors.accentOf(context),
                    ),
                    label: Text(context.tr('سلفة / مكافأة / خصم')),
                    onPressed: onAddMove,
                  ),
                  ActionChip(
                    avatar: const Icon(Icons.list_alt_rounded, size: 16),
                    label: Text(context.tr('السجل')),
                    onPressed: onLedger,
                  ),
                  ActionChip(
                    avatar: const Icon(Icons.edit_outlined, size: 16),
                    label: Text(context.tr('تعديل')),
                    onPressed: onEdit,
                  ),
                  ActionChip(
                    avatar: Icon(
                      Icons.delete_outline,
                      size: 16,
                      color: AppColors.dangerOf(context),
                    ),
                    label: Text(context.tr('حذف')),
                    onPressed: onDelete,
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

Future<void> _openEmployeeDialog(
  BuildContext context,
  WidgetRef ref, {
  Employee? existing,
  required List<CurrencyDef> currencies,
}) async {
  final nameCtrl = TextEditingController(text: existing?.name ?? '');
  final jobCtrl = TextEditingController(text: existing?.jobTitle ?? '');
  final deptCtrl = TextEditingController(text: existing?.department ?? '');
  final phoneCtrl = TextEditingController(text: existing?.phone ?? '');
  final salaryCtrl = TextEditingController(
    text: existing != null && existing.baseSalary > 0
        ? '${existing.baseSalary}'
        : '',
  );
  final notesCtrl = TextEditingController(text: existing?.notes ?? '');
  var cur = existing?.currency ??
      (currencies.isNotEmpty ? currencies.first.code : 'YER');
  var active = existing?.active ?? true;

  await showDialog<void>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setS) => AlertDialog(
        title: Text(existing == null ? 'موظف جديد' : 'تعديل بيانات الموظف'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: nameCtrl,
                decoration: InputDecoration(labelText: ctx.tr('اسم الموظف *')),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: jobCtrl,
                decoration: InputDecoration(labelText: ctx.tr('المسمى الوظيفي')),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: deptCtrl,
                decoration: InputDecoration(labelText: ctx.tr('القسم / الفرع')),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: phoneCtrl,
                keyboardType: TextInputType.phone,
                decoration: InputDecoration(labelText: ctx.tr('رقم الجوال')),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    flex: 5,
                    child: TextField(
                      controller: salaryCtrl,
                      keyboardType:
                          const TextInputType.numberWithOptions(decimal: true),
                      decoration:
                          InputDecoration(labelText: ctx.tr('الراتب الأساسي')),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    flex: 4,
                    child: DropdownButtonFormField<String>(
                      initialValue: currencies.any((c) => c.code == cur)
                          ? cur
                          : currencies.first.code,
                      decoration: InputDecoration(labelText: ctx.tr('العملة')),
                      items: [
                        for (final c in currencies)
                          DropdownMenuItem(value: c.code, child: Text(c.code)),
                      ],
                      onChanged: (v) {
                        if (v != null) setS(() => cur = v);
                      },
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              TextField(
                controller: notesCtrl,
                decoration: InputDecoration(labelText: ctx.tr('ملاحظات')),
              ),
              SwitchListTile(
                value: active,
                contentPadding: EdgeInsets.zero,
                title: Text(ctx.tr('موظف نشط على رأس العمل')),
                onChanged: (v) => setS(() => active = v),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(ctx.tr('إلغاء')),
          ),
          FilledButton(
            onPressed: () async {
              try {
                final salary = Fmt.parseAmount(salaryCtrl.text) ?? 0.0;
                final now = DateTime.now();
                await ref.read(repoProvider).saveEmployee(
                      Employee(
                        id: existing?.id,
                        name: nameCtrl.text.trim(),
                        phone: phoneCtrl.text.trim(),
                        jobTitle: jobCtrl.text.trim(),
                        department: deptCtrl.text.trim(),
                        baseSalary: salary,
                        currency: cur,
                        accountId: existing?.accountId,
                        hireDate: existing?.hireDate ??
                            now.toIso8601String().substring(0, 10),
                        active: active,
                        notes: notesCtrl.text.trim(),
                        createdAt: existing?.createdAt ?? now,
                        updatedAt: now,
                      ),
                    );
                Sfx.success();
                bump(ref);
                if (ctx.mounted) Navigator.pop(ctx);
              } catch (e) {
                if (ctx.mounted) showSnack(ctx, '$e', error: true);
              }
            },
            child: Text(ctx.tr('حفظ')),
          ),
        ],
      ),
    ),
  );
  nameCtrl.dispose();
  jobCtrl.dispose();
  deptCtrl.dispose();
  phoneCtrl.dispose();
  salaryCtrl.dispose();
  notesCtrl.dispose();
}

int? pickMatchingCashboxId(List<Cashbox> cashboxes, String targetCurrency) {
  if (cashboxes.isEmpty) return null;
  final want = targetCurrency.trim().toUpperCase();
  if (want.isNotEmpty) {
    for (final cb in cashboxes) {
      if (cb.currency.trim().toUpperCase() == want && cb.id != null) {
        return cb.id;
      }
    }
  }
  return cashboxes.first.id;
}

Widget _buildCashboxCurrencyNotice(
  BuildContext ctx, {
  required List<Cashbox> cashboxes,
  required int? cashboxId,
  required String entryCurrency,
}) {
  if (cashboxes.isEmpty) {
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(top: 8),
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: AppColors.accentSoftOf(ctx),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: AppColors.accentOf(ctx).withValues(alpha: 0.35),
        ),
      ),
      child: Row(
        children: [
          Icon(Icons.info_outline, size: 16, color: AppColors.accentOf(ctx)),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              'لا يوجد صندوق متاح في نطاق هذا الجهاز حالياً؛ سيتم الترحيل بدون صندوق محدد أو للصندوق الافتراضي للمنشأة.',
              style: TextStyle(
                fontSize: 11.5,
                color: AppColors.text2Of(ctx),
              ),
            ),
          ),
        ],
      ),
    );
  }
  final selectedCb = cashboxes.where((c) => c.id == cashboxId).firstOrNull;
  if (selectedCb == null) return const SizedBox.shrink();
  final cbCur = selectedCb.currency.trim().toUpperCase();
  final empCur = entryCurrency.trim().toUpperCase();
  if (cbCur.isEmpty || empCur.isEmpty || cbCur == empCur) {
    return const SizedBox.shrink();
  }
  return Container(
    width: double.infinity,
    margin: const EdgeInsets.only(top: 8),
    padding: const EdgeInsets.all(8),
    decoration: BoxDecoration(
      color: AppColors.accentSoftOf(ctx),
      borderRadius: BorderRadius.circular(8),
      border: Border.all(
        color: AppColors.accentOf(ctx).withValues(alpha: 0.4),
      ),
    ),
    child: Row(
      children: [
        Icon(Icons.currency_exchange_rounded,
            size: 16, color: AppColors.accentOf(ctx)),
        const SizedBox(width: 6),
        Expanded(
          child: Text(
            'عملة الصندوق المختار ($cbCur) تختلف عن عملة الموظف ($empCur)؛ سيتم تحويل المبلغ تلقائياً حسب سعر الصرف المعتمد.',
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w600,
              color: AppColors.text2Of(ctx),
            ),
          ),
        ),
      ],
    ),
  );
}

Future<void> _openPaySalaryDialog(
  BuildContext context,
  WidgetRef ref,
  Employee emp,
  Map<String, CurrencyDef> curByCode,
) async {
  final repo = ref.read(repoProvider);
  final cbs = await repo.cashboxes();
  if (!context.mounted) return;

  final now = DateTime.now();
  final monthDefault =
      '${now.year}-${now.month.toString().padLeft(2, '0')}';
  final monthCtrl = TextEditingController(text: monthDefault);
  final baseCtrl = TextEditingController(text: '${emp.baseSalary}');
  final bonusCtrl = TextEditingController(text: '0');
  final dedCtrl = TextEditingController(text: '0');
  final advDedCtrl = TextEditingController(
    text: emp.outstandingAdvances > 0 ? '${emp.outstandingAdvances}' : '0',
  );
  final notesCtrl = TextEditingController();
  int? cashboxId = pickMatchingCashboxId(cbs, emp.currency);
  final cDef = curByCode[emp.currency.trim().toUpperCase()];

  await showDialog<void>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setS) {
        final base = Fmt.parseAmount(baseCtrl.text) ?? 0;
        final bonus = Fmt.parseAmount(bonusCtrl.text) ?? 0;
        final ded = Fmt.parseAmount(dedCtrl.text) ?? 0;
        final advDed = Fmt.parseAmount(advDedCtrl.text) ?? 0;
        final net = base + bonus - ded - advDed;
        return AlertDialog(
          title: Text('صرف راتب: ${emp.name}'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: monthCtrl,
                  decoration: InputDecoration(
                    labelText: ctx.tr('شهر الاستحقاق (YYYY-MM)'),
                  ),
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: baseCtrl,
                  keyboardType:
                      const TextInputType.numberWithOptions(decimal: true),
                  decoration:
                      InputDecoration(labelText: 'الراتب الأساسي (${emp.currency})'),
                  onChanged: (_) => setS(() {}),
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: bonusCtrl,
                        keyboardType: const TextInputType.numberWithOptions(
                            decimal: true),
                        decoration: InputDecoration(labelText: ctx.tr('المكافأة (+)')),
                        onChanged: (_) => setS(() {}),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: TextField(
                        controller: dedCtrl,
                        keyboardType: const TextInputType.numberWithOptions(
                            decimal: true),
                        decoration: InputDecoration(labelText: ctx.tr('الخصم (-)')),
                        onChanged: (_) => setS(() {}),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: advDedCtrl,
                  keyboardType:
                      const TextInputType.numberWithOptions(decimal: true),
                  decoration: InputDecoration(
                    labelText: 'استقطاع سلفة (القائمة: ${Fmt.money(emp.outstandingAdvances, cDef?.decimal ?? 0)})',
                  ),
                  onChanged: (_) => setS(() {}),
                ),
                if (cbs.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  DropdownButtonFormField<int?>(
                    initialValue: cashboxId,
                    decoration: InputDecoration(labelText: ctx.tr('الصندوق الدافع')),
                    items: [
                      for (final cb in cbs)
                        DropdownMenuItem(
                          value: cb.id,
                          child: Text('${cb.name} (${cb.currency})'),
                        ),
                    ],
                    onChanged: (v) => setS(() => cashboxId = v),
                  ),
                ],
                if (net > 0)
                  _buildCashboxCurrencyNotice(
                    ctx,
                    cashboxes: cbs,
                    cashboxId: cashboxId,
                    entryCurrency: emp.currency,
                  ),
                const SizedBox(height: 8),
                TextField(
                  controller: notesCtrl,
                  decoration: InputDecoration(labelText: ctx.tr('ملاحظات')),
                ),
                const SizedBox(height: 12),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: (net >= 0
                            ? AppColors.greenOf(ctx)
                            : AppColors.dangerOf(ctx))
                        .withValues(alpha: 0.1),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Text(
                    'صافي الراتب المستحق للصرف: ${Fmt.money(net, cDef?.decimal ?? 0)} ${cDef?.symbol ?? emp.currency}',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontWeight: FontWeight.w900,
                      color: net >= 0
                          ? AppColors.greenOf(ctx)
                          : AppColors.dangerOf(ctx),
                    ),
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(ctx.tr('إلغاء')),
            ),
            FilledButton(
              onPressed: net < 0
                  ? null
                  : () async {
                      try {
                        await repo.payEmployeeSalary(
                          employeeId: emp.id!,
                          periodMonth: monthCtrl.text.trim(),
                          baseSalaryOverride: base,
                          bonus: bonus,
                          deduction: ded,
                          advanceDeduction: advDed,
                          cashboxId: cashboxId,
                          notes: notesCtrl.text.trim(),
                        );
                        Sfx.opCreated();
                        bump(ref);
                        if (ctx.mounted) {
                          Navigator.pop(ctx);
                          showSnack(context, 'تم اعتماد وصرف الراتب ✅');
                        }
                      } catch (e) {
                        if (ctx.mounted) showSnack(ctx, '$e', error: true);
                      }
                    },
              child: Text(ctx.tr('اعتماد وصرف')),
            ),
          ],
        );
      },
    ),
  );
  monthCtrl.dispose();
  baseCtrl.dispose();
  bonusCtrl.dispose();
  dedCtrl.dispose();
  advDedCtrl.dispose();
  notesCtrl.dispose();
}

Future<void> _openLedgerEntryDialog(
  BuildContext context,
  WidgetRef ref,
  Employee emp,
  Map<String, CurrencyDef> curByCode,
) async {
  final repo = ref.read(repoProvider);
  final cbs = await repo.cashboxes();
  if (!context.mounted) return;

  var kind = EmployeeLedgerKind.advance;
  final amtCtrl = TextEditingController();
  final notesCtrl = TextEditingController();
  int? cashboxId = pickMatchingCashboxId(cbs, emp.currency);
  var recordCash = true;

  await showDialog<void>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setS) => AlertDialog(
        title: Text('حركة مالية: ${emp.name}'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              DropdownButtonFormField<EmployeeLedgerKind>(
                initialValue: kind,
                decoration: InputDecoration(labelText: ctx.tr('نوع الحركة')),
                items: [
                  DropdownMenuItem(
                    value: EmployeeLedgerKind.advance,
                    child: Text(ctx.tr('سلفة نقدية')),
                  ),
                  DropdownMenuItem(
                    value: EmployeeLedgerKind.repayment,
                    child: Text(ctx.tr('سداد سلفة')),
                  ),
                  DropdownMenuItem(
                    value: EmployeeLedgerKind.bonus,
                    child: Text(ctx.tr('مكافأة / حافز')),
                  ),
                  DropdownMenuItem(
                    value: EmployeeLedgerKind.deduction,
                    child: Text(ctx.tr('خصم / جزاء')),
                  ),
                ],
                onChanged: (v) {
                  if (v != null) setS(() => kind = v);
                },
              ),
              const SizedBox(height: 10),
              TextField(
                controller: amtCtrl,
                keyboardType:
                    const TextInputType.numberWithOptions(decimal: true),
                decoration:
                    InputDecoration(labelText: 'المبلغ (${emp.currency}) *'),
              ),
              if (kind != EmployeeLedgerKind.deduction) ...[
                SwitchListTile(
                  value: recordCash,
                  contentPadding: EdgeInsets.zero,
                  title: Text(ctx.tr('تسجيل قيد مالي وحركة صندوق')),
                  onChanged: (v) => setS(() => recordCash = v),
                ),
                if (recordCash && cbs.isNotEmpty)
                  DropdownButtonFormField<int?>(
                    initialValue: cashboxId,
                    decoration: InputDecoration(labelText: ctx.tr('الصندوق')),
                    items: [
                      for (final cb in cbs)
                        DropdownMenuItem(
                          value: cb.id,
                          child: Text('${cb.name} (${cb.currency})'),
                        ),
                    ],
                    onChanged: (v) => setS(() => cashboxId = v),
                  ),
                if (recordCash)
                  _buildCashboxCurrencyNotice(
                    ctx,
                    cashboxes: cbs,
                    cashboxId: cashboxId,
                    entryCurrency: emp.currency,
                  ),
              ],
              const SizedBox(height: 10),
              TextField(
                controller: notesCtrl,
                decoration: InputDecoration(labelText: ctx.tr('ملاحظات')),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(ctx.tr('إلغاء')),
          ),
          FilledButton(
            onPressed: () async {
              try {
                final amt = Fmt.parseAmount(amtCtrl.text) ?? 0;
                await repo.addEmployeeLedgerEntry(
                  employeeId: emp.id!,
                  kind: kind,
                  amount: amt,
                  currency: emp.currency,
                  cashboxId: cashboxId,
                  notes: notesCtrl.text.trim(),
                  recordCashAndExpense: recordCash,
                );
                Sfx.opCreated();
                bump(ref);
                if (ctx.mounted) Navigator.pop(ctx);
              } catch (e) {
                if (ctx.mounted) showSnack(ctx, '$e', error: true);
              }
            },
            child: Text(ctx.tr('حفظ')),
          ),
        ],
      ),
    ),
  );
  amtCtrl.dispose();
  notesCtrl.dispose();
}

Future<void> _openLedgerSheet(
  BuildContext context,
  WidgetRef ref,
  Employee emp,
  Map<String, CurrencyDef> curByCode,
) async {
  final cDef = curByCode[emp.currency.trim().toUpperCase()];
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (ctx) => Consumer(
      builder: (ctx, ref, _) {
        final asyncLedger = ref.watch(employeeLedgerProvider(emp.id!));
        return DraggableScrollableSheet(
          expand: false,
          initialChildSize: 0.72,
          minChildSize: 0.4,
          maxChildSize: 0.94,
          builder: (_, sc) => Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        'السجل المالي: ${emp.name}',
                        style: const TextStyle(
                            fontSize: 16, fontWeight: FontWeight.w800),
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.close),
                      onPressed: () => Navigator.pop(ctx),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1),
              Expanded(
                child: asyncLedger.when(
                  loading: () =>
                      const Center(child: CircularProgressIndicator()),
                  error: (e, _) => Center(child: Text('$e')),
                  data: (rows) {
                    if (rows.isEmpty) {
                      return const EmptyState(
                        icon: Icons.receipt_long_outlined,
                        title: 'لا توجد حركات مسجلة لهذا الموظف',
                      );
                    }
                    return ListView.separated(
                      controller: sc,
                      padding: const EdgeInsets.all(12),
                      itemCount: rows.length,
                      separatorBuilder: (_, __) => const Divider(height: 1),
                      itemBuilder: (_, i) {
                        final entry = rows[i];
                        final isDed =
                            entry.kind == EmployeeLedgerKind.deduction ||
                                entry.kind == EmployeeLedgerKind.repayment;
                        return ListTile(
                          leading: CircleAvatar(
                            backgroundColor: (isDed
                                    ? AppColors.dangerOf(context)
                                    : AppColors.primaryOf(context))
                                .withValues(alpha: 0.12),
                            child: Icon(
                              isDed
                                  ? Icons.remove_circle_outline
                                  : Icons.add_circle_outline,
                              color: isDed
                                  ? AppColors.dangerOf(context)
                                  : AppColors.primaryOf(context),
                            ),
                          ),
                          title: Text(
                            entry.kind.label,
                            style: const TextStyle(fontWeight: FontWeight.w700),
                          ),
                          subtitle: Text(
                            [
                              Fmt.dateTime(entry.date),
                              if (entry.periodMonth.isNotEmpty)
                                'شهر ${entry.periodMonth}',
                              if (entry.notes.isNotEmpty) entry.notes,
                            ].join(' • '),
                          ),
                          trailing: Text(
                            '${Fmt.money(entry.amount, cDef?.decimal ?? 0)} ${cDef?.symbol ?? entry.currency}',
                            style: TextStyle(
                              fontWeight: FontWeight.w800,
                              color: isDed
                                  ? AppColors.dangerOf(context)
                                  : AppColors.greenOf(context),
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
