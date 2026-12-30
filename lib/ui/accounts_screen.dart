import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/accounting.dart';
import '../core/business_activity.dart';
import '../core/desktop.dart';
import '../core/format.dart';
import '../core/l10n.dart';
import '../core/models.dart';
import '../core/sfx.dart';
import '../core/theme.dart';
import '../data/providers.dart';
import 'account_detail.dart';
import 'account_form.dart';
import 'desktop_widgets.dart';
import 'widgets.dart';
import 'widgets/first_visit_tip.dart';

enum _BalanceFilter { all, debt, credit, settled }

enum _AccountSort {
  latestActivity('الأحدث نشاطاً', Icons.history_rounded),
  highestBalance('الأعلى رصيداً', Icons.trending_up_rounded),
  name('الاسم (أ-ي)', Icons.sort_by_alpha_rounded),
  mostTx('الأكثر حركات', Icons.receipt_long_rounded);

  final String label;
  final IconData icon;
  const _AccountSort(this.label, this.icon);
}

final _balanceFilterProvider =
    StateProvider<_BalanceFilter>((ref) => _BalanceFilter.all);
final _selectedCustomCategoryProvider = StateProvider<String?>((ref) => null);
final _accountSortProvider =
    StateProvider<_AccountSort>((ref) => _AccountSort.latestActivity);
final _accountCompactViewProvider = StateProvider<bool>((ref) => false);

/// شاشة الحسابات: شريط ثلاث نقاط (⋮) + شريط التصنيفات المدمج + قائمة الحسابات.
class AccountsScreen extends ConsumerStatefulWidget {
  final bool suppliersOnly;
  const AccountsScreen({super.key, this.suppliersOnly = false});

  @override
  ConsumerState<AccountsScreen> createState() => _AccountsScreenState();
}

class _AccountsScreenState extends ConsumerState<AccountsScreen> {
  bool _searchExpanded = false;
  bool _desktopGridMode = false;
  final TextEditingController _desktopSearchCtrl = TextEditingController();

  @override
  void dispose() {
    _desktopSearchCtrl.dispose();
    super.dispose();
  }

  Future<void> _promptAddCategoryDesktop() async {
    final ctrl = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('إضافة تصنيف جديد للحسابات'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          maxLength: 32,
          decoration: const InputDecoration(
            labelText: 'اسم التصنيف',
            hintText: 'مثال: كبار العملاء، موزعو الجملة…',
          ),
          onSubmitted: (v) => Navigator.pop(ctx, v),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('إلغاء'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, ctrl.text),
            child: const Text('حفظ التصنيف'),
          ),
        ],
      ),
    );
    ctrl.dispose();
    final trimmed = (name ?? '').trim();
    if (trimmed.isEmpty) return;

    final repo = ref.read(repoProvider);
    try {
      final added = await repo.addAccountCategory(trimmed);
      bump(ref);
      if (mounted) {
        showSnack(
          context,
          added
              ? 'تمت إضافة التصنيف «$trimmed»'
              : 'التصنيف «$trimmed» موجود مسبقاً.',
          error: !added,
        );
      }
    } catch (e) {
      if (mounted) showSnack(context, '$e', error: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final list = ref.watch(accountsProvider);
    final filter = ref.watch(accountFilterProvider);
    final curs =
        ref.watch(currenciesProvider).valueOrNull ?? kDefaultCurrencies;
    final hidden = ref.watch(hideBalancesProvider);
    final balanceFilter = ref.watch(_balanceFilterProvider);
    final selectedCustomCat = ref.watch(_selectedCustomCategoryProvider);
    final sortMode = ref.watch(_accountSortProvider);
    final compactView = ref.watch(_accountCompactViewProvider);
    final settingsMap =
        ref.watch(settingsProvider).valueOrNull ?? const <String, String>{};
    final showSummaryCard = (settingsMap['accounts.showSummaryCard'] ?? '1') != '0';
    final txCounts =
        ref.watch(accountTxCountsProvider).valueOrNull ?? const {};
    final latestTxDates =
        ref.watch(accountLatestTxDatesProvider).valueOrNull ?? const {};
    final customCategories =
        ref.watch(customAccountCategoriesProvider);
    final isDesktop = isDesktopLayout(context);

    if (isDesktop && _desktopSearchCtrl.text != filter.query) {
      _desktopSearchCtrl.value = TextEditingValue(
        text: filter.query,
        selection: TextSelection.collapsed(offset: filter.query.length),
      );
    }

    return Column(
      children: [
        if (isDesktop)
          _buildDesktopHeaderAndToolbar(
            context,
            filter: filter,
            currencies: curs,
            balanceFilter: balanceFilter,
            selectedCustomCat: selectedCustomCat,
            customCategories: customCategories,
            sortMode: sortMode,
            count: list.valueOrNull?.length,
          )
        else
          _AccountsHeaderControls(
            filter: filter,
            currencies: curs,
            balanceFilter: balanceFilter,
            selectedCustomCat: selectedCustomCat,
            customCategories: customCategories,
            sortMode: sortMode,
            compactView: compactView,
            suppliersOnly: widget.suppliersOnly,
            searchExpanded: _searchExpanded || filter.query.isNotEmpty,
            onOpenSearch: () => setState(() => _searchExpanded = true),
            onCloseSearch: () {
              ref.read(accountFilterProvider.notifier).state =
                  filter.copyWith(query: '');
              setState(() => _searchExpanded = false);
            },
          ),
        const FirstVisitTip(
          tipId: 'accounts',
          message: 'أضف عملاءك ومورديك لتتابع أرصدتهم بسهولة في مكان واحد.',
        ),
        const DebitCreditFirstUseNote(),
        if (isDesktop) const SizedBox(height: 10),
        Expanded(
          child: list.when(
            skipLoadingOnReload: true,
            skipLoadingOnRefresh: true,
            loading: () => Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const CircularProgressIndicator(),
                    const SizedBox(height: 12),
                    Text(context.tr('جارٍ تحميل الحسابات…')),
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
                      title: context.tr('تعذّر تحميل الحسابات'),
                      message: '$e'.length > 200
                          ? '${'$e'.substring(0, 200)}…'
                          : '$e',
                    ),
                    const SizedBox(height: 12),
                    FilledButton.icon(
                      onPressed: () => bump(ref),
                      icon: const Icon(Icons.refresh),
                      label: Text(context.tr('إعادة المحاولة')),
                    ),
                  ],
                ),
              ),
            ),
            data: (rawItems) {
              final decimals = <String, int>{
                for (final c in curs)
                  c.code.trim().toUpperCase(): c.decimal,
              };
              final items = rawItems.where((it) {
                if (widget.suppliersOnly &&
                    it.account.kind != AccountKind.supplier) {
                  return false;
                }
                if (selectedCustomCat != null &&
                    selectedCustomCat.trim().isNotEmpty &&
                    it.account.category.trim() != selectedCustomCat.trim()) {
                  return false;
                }
                final dec =
                    decimals[it.account.currency.trim().toUpperCase()];
                final bal = Fmt.roundMoney(it.balance, dec ?? 2);
                switch (balanceFilter) {
                  case _BalanceFilter.all:
                    return true;
                  case _BalanceFilter.debt:
                    return bal > 0;
                  case _BalanceFilter.credit:
                    return bal < 0;
                  case _BalanceFilter.settled:
                    return bal == 0;
                }
              }).toList();

              items.sort((a, b) {
                switch (sortMode) {
                  case _AccountSort.latestActivity:
                    final aDate = latestTxDates[a.account.id] ??
                        a.account.updatedAt;
                    final bDate = latestTxDates[b.account.id] ??
                        b.account.updatedAt;
                    final cmp = bDate.compareTo(aDate);
                    if (cmp != 0) return cmp;
                    return a.account.name.compareTo(b.account.name);
                  case _AccountSort.highestBalance:
                    final cmp = b.balance.abs().compareTo(a.balance.abs());
                    if (cmp != 0) return cmp;
                    return a.account.name.compareTo(b.account.name);
                  case _AccountSort.name:
                    return a.account.name.compareTo(b.account.name);
                  case _AccountSort.mostTx:
                    final ca = txCounts[a.account.id] ?? 0;
                    final cb = txCounts[b.account.id] ?? 0;
                    final cmp = cb.compareTo(ca);
                    if (cmp != 0) return cmp;
                    return a.account.name.compareTo(b.account.name);
                }
              });

              if (items.isEmpty) {
                final noActiveFilters = filter.query.isEmpty &&
                    filter.kind == null &&
                    selectedCustomCat == null &&
                    balanceFilter == _BalanceFilter.all;
                return EmptyState(
                  icon: widget.suppliersOnly
                      ? Icons.local_shipping_outlined
                      : Icons.people_outline,
                  title: widget.suppliersOnly
                      ? context.tr('لا يوجد موردون بعد')
                      : (noActiveFilters
                          ? context.tr('لا توجد حسابات بعد')
                          : context.tr('لا نتائج مطابقة')),
                  message: widget.suppliersOnly
                      ? context.tr('ابدأ بإضافة أول مورد لتنظيم مشترياتك ومدفوعاتك بسهولة.')
                      : (noActiveFilters
                          ? context.tr('خطوتك الأولى بسيطة: أضف عميلاً أو مورداً لمتابعة رصيده تلقائياً.')
                          : context.tr('جرّب تغيير كلمة البحث أو التصنيف')),
                  action: FilledButton.icon(
                    onPressed: () => openAccountForm(
                      context,
                      ref,
                      presetKind: widget.suppliersOnly
                          ? AccountKind.supplier
                          : null,
                    ),
                    icon: const Icon(Icons.person_add_alt_1_rounded),
                    label: Text(
                      widget.suppliersOnly
                          ? context.tr('إضافة مورد جديد')
                          : context.tr('إضافة حساب جديد'),
                    ),
                  ),
                );
              }

              final activeScopeLabel = widget.suppliersOnly
                  ? context.tr('الموردون')
                  : (selectedCustomCat != null &&
                          selectedCustomCat.trim().isNotEmpty
                      ? selectedCustomCat.trim()
                      : (filter.kind != null
                          ? context.tr(filter.kind!.label)
                          : context.tr('الكل')));

              if (isDesktop) {
                return RefreshIndicator(
                  onRefresh: () async => bump(ref),
                  child: ListView(
                    padding: const EdgeInsets.only(bottom: 24),
                    children: [
                      if (showSummaryCard) ...[
                        _DesktopAccountsSummaryStrip(
                          items: items,
                          currencies: curs,
                          hidden: hidden,
                          scopeLabel: activeScopeLabel,
                          selectedCurrencyCode: filter.currency,
                        ),
                        const SizedBox(height: 12),
                      ],
                      if (_desktopGridMode)
                        LayoutBuilder(
                          builder: (ctx, box) {
                            final cols = box.maxWidth >= 1060
                                ? 3
                                : (box.maxWidth >= 680 ? 2 : 1);
                            return GridView.builder(
                              shrinkWrap: true,
                              physics: const NeverScrollableScrollPhysics(),
                              itemCount: items.length,
                              gridDelegate:
                                  SliverGridDelegateWithFixedCrossAxisCount(
                                crossAxisCount: cols,
                                mainAxisSpacing: 10,
                                crossAxisSpacing: 10,
                                mainAxisExtent: 106,
                              ),
                              itemBuilder: (_, i) => _AccountCard(
                                index: i,
                                item: items[i],
                                currencies: curs,
                                hidden: hidden,
                                compact: false,
                                txCount: txCounts[items[i].account.id] ?? 0,
                              ),
                            );
                          },
                        )
                      else
                        _DesktopAccountsTable(
                          items: items,
                          currencies: curs,
                          hidden: hidden,
                          txCounts: txCounts,
                        ),
                    ],
                  ),
                );
              }

              return Column(
                children: [
                  if (showSummaryCard)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(12, 2, 12, 6),
                      child: _MobileAccountsCategorySummaryCard(
                        key: const ValueKey('accounts_category_summary_card'),
                        items: items,
                        currencies: curs,
                        hidden: hidden,
                        scopeLabel: activeScopeLabel,
                        selectedCurrencyCode: filter.currency,
                      ),
                    ),
                  Expanded(
                    child: RefreshIndicator(
                      onRefresh: () async => bump(ref),
                      child: ListView.separated(
                        padding: const EdgeInsets.fromLTRB(12, 2, 12, 90),
                        itemCount: items.length,
                        separatorBuilder: (_, __) => const SizedBox(height: 4),
                        itemBuilder: (_, i) => _AccountCard(
                          index: i,
                          item: items[i],
                          currencies: curs,
                          hidden: hidden,
                          compact: compactView,
                          txCount: txCounts[items[i].account.id] ?? 0,
                        ),
                      ),
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _buildDesktopHeaderAndToolbar(
    BuildContext context, {
    required AccountFilter filter,
    required List<CurrencyDef> currencies,
    required _BalanceFilter balanceFilter,
    required String? selectedCustomCat,
    required List<String> customCategories,
    required _AccountSort sortMode,
    int? count,
  }) {
    final primary = AppColors.primaryOf(context);
    final fNotifier = ref.read(accountFilterProvider.notifier);
    final bNotifier = ref.read(_balanceFilterProvider.notifier);
    final catNotifier = ref.read(_selectedCustomCategoryProvider.notifier);

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        DesktopPageHeader(
          icon: widget.suppliersOnly
              ? Icons.store_mall_directory_rounded
              : Icons.groups_rounded,
          title: widget.suppliersOnly ? 'الموردون والتجار' : 'دليل الحسابات والعملاء',
          subtitle: widget.suppliersOnly
              ? 'متابعة أرصدة الموردين وفواتير التوريد والسداد'
              : 'إدارة حسابات العملاء والموردين والأرصدة وكشوف الحساب',
          countLabel: count != null ? '$count حساب' : null,
          actions: [
            OutlinedButton.icon(
              onPressed: () => _openManageAccountCategoriesDialog(context, ref),
              icon: const Icon(Icons.folder_outlined, size: 17),
              label: Text(context.tr('إدارة التصنيفات')),
            ),
            OutlinedButton.icon(
              onPressed: _promptAddCategoryDesktop,
              icon: const Icon(Icons.create_new_folder_outlined, size: 17),
              label: Text(context.tr('تصنيف جديد')),
            ),
            FilledButton.icon(
              onPressed: () => openAccountForm(
                context,
                ref,
                presetKind: widget.suppliersOnly ? AccountKind.supplier : null,
              ),
              icon: const Icon(Icons.person_add_alt_1_rounded, size: 17),
              label: Text(
                widget.suppliersOnly
                    ? context.tr('مورد جديد')
                    : context.tr('حساب جديد'),
              ),
            ),
          ],
        ),
        DesktopToolbar(
          searchField: TextField(
            key: const ValueKey('accounts_search_field'),
            controller: _desktopSearchCtrl,
            decoration: InputDecoration(
              hintText: context.tr('بحث بالاسم أو الهاتف أو الملاحظات…'),
              prefixIcon: const Icon(Icons.search, size: 19),
              isDense: true,
              suffixIcon: filter.query.isNotEmpty
                  ? IconButton(
                      icon: const Icon(Icons.clear, size: 17),
                      onPressed: () {
                        _desktopSearchCtrl.clear();
                        fNotifier.state = filter.copyWith(query: '');
                      },
                    )
                  : null,
            ),
            onChanged: (v) => fNotifier.state = filter.copyWith(query: v),
          ),
          filters: [
            if (!widget.suppliersOnly)
              DropdownButtonHideUnderline(
                child: DropdownButton<AccountKind?>(
                  value: selectedCustomCat == null ? filter.kind : null,
                  isDense: true,
                  hint: Text(context.tr('كل الأنواع'),
                      style: const TextStyle(fontSize: 12)),
                  items: [
                    DropdownMenuItem<AccountKind?>(
                      value: null,
                      child: Text(context.tr('كل الأنواع'),
                          style: const TextStyle(fontSize: 12)),
                    ),
                    for (final k in AccountKind.values)
                      DropdownMenuItem<AccountKind?>(
                        value: k,
                        child: Text(context.tr(k.label),
                            style: const TextStyle(fontSize: 12)),
                      ),
                  ],
                  onChanged: (k) {
                    catNotifier.state = null;
                    fNotifier.state = k == null
                        ? filter.copyWith(clearKind: true)
                        : filter.copyWith(kind: k);
                  },
                ),
              ),
            if (customCategories.isNotEmpty)
              DropdownButtonHideUnderline(
                child: DropdownButton<String?>(
                  value: selectedCustomCat,
                  isDense: true,
                  hint: Text(context.tr('التصنيف'),
                      style: const TextStyle(fontSize: 12)),
                  items: [
                    DropdownMenuItem<String?>(
                      value: null,
                      child: Text(context.tr('كل التصنيفات'),
                          style: const TextStyle(fontSize: 12)),
                    ),
                    for (final c in customCategories)
                      DropdownMenuItem<String?>(
                        value: c,
                        child: Text(c, style: const TextStyle(fontSize: 12)),
                      ),
                  ],
                  onChanged: (c) {
                    fNotifier.state = filter.copyWith(clearKind: true);
                    catNotifier.state = c;
                  },
                ),
              ),
            DropdownButtonHideUnderline(
              child: DropdownButton<_BalanceFilter>(
                value: balanceFilter,
                isDense: true,
                items: [
                  DropdownMenuItem(
                    value: _BalanceFilter.all,
                    child: Text(context.tr('كل الأرصدة'),
                        style: const TextStyle(fontSize: 12)),
                  ),
                  DropdownMenuItem(
                    value: _BalanceFilter.debt,
                    child: Text(context.tr('عليه (مدين)'),
                        style: const TextStyle(
                            fontSize: 12, color: Color(0xFFEF4444))),
                  ),
                  DropdownMenuItem(
                    value: _BalanceFilter.credit,
                    child: Text(context.tr('له (دائن)'),
                        style: const TextStyle(
                            fontSize: 12, color: Color(0xFF10B981))),
                  ),
                  DropdownMenuItem(
                    value: _BalanceFilter.settled,
                    child: Text(context.tr('مسدد (صفر)'),
                        style: const TextStyle(fontSize: 12)),
                  ),
                ],
                onChanged: (v) {
                  if (v != null) bNotifier.state = v;
                },
              ),
            ),
            if (currencies.length > 1)
              DropdownButtonHideUnderline(
                child: DropdownButton<String?>(
                  value: filter.currency,
                  isDense: true,
                  items: [
                    DropdownMenuItem<String?>(
                      value: null,
                      child: Text(context.tr('كل العملات'),
                          style: const TextStyle(fontSize: 12)),
                    ),
                    for (final c in currencies)
                      DropdownMenuItem<String?>(
                        value: c.code,
                        child: Text('${c.code} (${c.symbol})',
                            style: const TextStyle(fontSize: 12)),
                      ),
                  ],
                  onChanged: (cur) {
                    fNotifier.state = cur == null
                        ? filter.copyWith(clearCurrency: true)
                        : filter.copyWith(currency: cur);
                  },
                ),
              ),
            DropdownButtonHideUnderline(
              child: DropdownButton<_AccountSort>(
                value: sortMode,
                isDense: true,
                items: [
                  for (final s in _AccountSort.values)
                    DropdownMenuItem(
                      value: s,
                      child: Text(s.label, style: const TextStyle(fontSize: 12)),
                    ),
                ],
                onChanged: (v) {
                  if (v != null) {
                    ref.read(_accountSortProvider.notifier).state = v;
                  }
                },
              ),
            ),
          ],
          actions: [
            SegmentedButton<bool>(
              showSelectedIcon: false,
              style: ButtonStyle(
                visualDensity: VisualDensity.compact,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                padding: WidgetStateProperty.all(
                  const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                ),
              ),
              segments: [
                ButtonSegment<bool>(
                  value: false,
                  icon: const Icon(Icons.table_rows_rounded, size: 16),
                  label: Text(context.tr('جدول'),
                      style: const TextStyle(fontSize: 11.5)),
                ),
                ButtonSegment<bool>(
                  value: true,
                  icon: const Icon(Icons.grid_view_rounded, size: 16),
                  label: Text(context.tr('شبكة'),
                      style: const TextStyle(fontSize: 11.5)),
                ),
              ],
              selected: {_desktopGridMode},
              onSelectionChanged: (s) {
                setState(() => _desktopGridMode = s.first);
              },
            ),
            if (filter.currency != null ||
                filter.kind != null ||
                selectedCustomCat != null ||
                balanceFilter != _BalanceFilter.all)
              IconButton(
                tooltip: context.tr('إعادة ضبط الفلاتر'),
                onPressed: () {
                  fNotifier.state = const AccountFilter();
                  bNotifier.state = _BalanceFilter.all;
                  catNotifier.state = null;
                },
                icon: Icon(Icons.filter_alt_off_outlined,
                    size: 18, color: primary),
              ),
          ],
        ),
      ],
    );
  }
}

class _CategoryTotalsBreakdown {
  final CurrencyDef currency;
  final double owedToUs; // لك (مجموع الأرصدة الموجبة: عليهم)
  final double owedByUs; // عليك (مجموع الأرصدة السالبة: لهم)
  final int accountCount;

  const _CategoryTotalsBreakdown({
    required this.currency,
    required this.owedToUs,
    required this.owedByUs,
    required this.accountCount,
  });
}

List<_CategoryTotalsBreakdown> _computeTotalsByCurrency(
  List<AccountWithBalance> items,
  List<CurrencyDef> currencies,
  String? selectedCurrencyCode,
) {
  final curByCode = <String, CurrencyDef>{
    for (final c in currencies) c.code.trim().toUpperCase(): c,
  };
  final fallback =
      currencies.isNotEmpty ? currencies.first : kDefaultCurrencies.first;
  final buckets = <String, ({CurrencyDef cur, double toUs, double byUs, int cnt})>{};

  for (final it in items) {
    final code = it.account.currency.trim().isEmpty
        ? fallback.code.trim().toUpperCase()
        : it.account.currency.trim().toUpperCase();
    if (selectedCurrencyCode != null &&
        selectedCurrencyCode.trim().isNotEmpty &&
        code != selectedCurrencyCode.trim().toUpperCase()) {
      continue;
    }
    final cur = curByCode[code] ??
        CurrencyDef(code, code, code, 2);
    final bal = Fmt.roundMoney(it.balance, cur.decimal);
    final prev = buckets[code] ?? (cur: cur, toUs: 0.0, byUs: 0.0, cnt: 0);
    buckets[code] = (
      cur: prev.cur,
      toUs: prev.toUs + (bal > 0 ? bal : 0.0),
      byUs: prev.byUs + (bal < 0 ? bal.abs() : 0.0),
      cnt: prev.cnt + 1,
    );
  }

  if (buckets.isEmpty) {
    final targetCode = (selectedCurrencyCode ?? '').trim().toUpperCase();
    final cur = targetCode.isNotEmpty
        ? (curByCode[targetCode] ?? fallback)
        : fallback;
    return [
      _CategoryTotalsBreakdown(
        currency: cur,
        owedToUs: 0,
        owedByUs: 0,
        accountCount: 0,
      ),
    ];
  }

  final ordered = <_CategoryTotalsBreakdown>[];
  for (final c in currencies) {
    final code = c.code.trim().toUpperCase();
    final b = buckets.remove(code);
    if (b != null) {
      ordered.add(_CategoryTotalsBreakdown(
        currency: b.cur,
        owedToUs: Fmt.roundMoney(b.toUs, b.cur.decimal),
        owedByUs: Fmt.roundMoney(b.byUs, b.cur.decimal),
        accountCount: b.cnt,
      ));
    }
  }
  for (final b in buckets.values) {
    ordered.add(_CategoryTotalsBreakdown(
      currency: b.cur,
      owedToUs: Fmt.roundMoney(b.toUs, b.cur.decimal),
      owedByUs: Fmt.roundMoney(b.byUs, b.cur.decimal),
      accountCount: b.cnt,
    ));
  }
  return ordered;
}

class _MobileAccountsCategorySummaryCard extends StatefulWidget {
  final List<AccountWithBalance> items;
  final List<CurrencyDef> currencies;
  final bool hidden;
  final String scopeLabel;
  final String? selectedCurrencyCode;

  const _MobileAccountsCategorySummaryCard({
    super.key,
    required this.items,
    required this.currencies,
    required this.hidden,
    required this.scopeLabel,
    this.selectedCurrencyCode,
  });

  @override
  State<_MobileAccountsCategorySummaryCard> createState() =>
      _MobileAccountsCategorySummaryCardState();
}

class _MobileAccountsCategorySummaryCardState
    extends State<_MobileAccountsCategorySummaryCard> {
  String? _pickedCurrencyCode;

  @override
  Widget build(BuildContext context) {
    final breakdowns = _computeTotalsByCurrency(
      widget.items,
      widget.currencies,
      widget.selectedCurrencyCode,
    );
    final active = breakdowns.firstWhere(
      (b) =>
          _pickedCurrencyCode != null &&
          b.currency.code.toUpperCase() == _pickedCurrencyCode!.toUpperCase(),
      orElse: () => breakdowns.first,
    );

    final isDark = Theme.of(context).brightness == Brightness.dark;
    const owedToUsColor = Color(0xFF10B981);
    const owedByUsColor = Color(0xFFEF4444);
    final neutralColor =
        isDark ? const Color(0xFF94A3B8) : const Color(0xFF64748B);

    final net = Fmt.roundMoney(
      active.owedToUs - active.owedByUs,
      active.currency.decimal,
    );
    final netColor = net > 0
        ? owedToUsColor
        : (net < 0 ? owedByUsColor : neutralColor);
    final netTag = net > 0
        ? context.tr('لك')
        : (net < 0 ? context.tr('عليك') : context.tr('متوازن'));

    // تظليل ذهبي برتقالي خفيف جداً مع إطار ذهبي ناعم (ومتناسق في الوضع الداكن)
    final cardBg = isDark
        ? const Color(0xFF261E14)
        : const Color(0xFFFFF8EC);
    final borderColor = isDark
        ? const Color(0xFF785A28).withValues(alpha: 0.72)
        : const Color(0xFFE9C98B);
    final dividerColor = isDark
        ? const Color(0xFF785A28).withValues(alpha: 0.45)
        : const Color(0xFFEED5A4);
    final activeChipBg = isDark
        ? const Color(0xFFD97706).withValues(alpha: 0.28)
        : const Color(0xFFF59E0B).withValues(alpha: 0.18);
    final activeChipBorder = isDark
        ? const Color(0xFFFBBF24)
        : const Color(0xFFD97706);

    String fmtAmt(double amount) => widget.hidden
        ? '••••••'
        : '${Fmt.moneyFor(amount, active.currency)} ${active.currency.symbol}';

    return Container(
      decoration: BoxDecoration(
        color: cardBg,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: borderColor, width: 1),
        boxShadow: [
          BoxShadow(
            color: (isDark ? Colors.black : const Color(0xFFB45309))
                .withValues(alpha: isDark ? 0.18 : 0.05),
            blurRadius: 6,
            offset: const Offset(0, 1.5),
          ),
        ],
      ),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (breakdowns.length > 1) ...[
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (int i = 0; i < breakdowns.length; i++) ...[
                      if (i > 0) const SizedBox(width: 5),
                      Builder(
                        builder: (_) {
                          final b = breakdowns[i];
                          final isSelected =
                              active.currency.code == b.currency.code;
                          return InkWell(
                            borderRadius: BorderRadius.circular(8),
                            onTap: () {
                              Sfx.tap();
                              setState(
                                () => _pickedCurrencyCode = b.currency.code,
                              );
                            },
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: isSelected
                                    ? activeChipBg
                                    : (isDark
                                        ? const Color(0xFF1F2937)
                                            .withValues(alpha: 0.7)
                                        : Colors.white.withValues(alpha: 0.75)),
                                borderRadius: BorderRadius.circular(8),
                                border: Border.all(
                                  color: isSelected
                                      ? activeChipBorder
                                      : dividerColor,
                                  width: 1,
                                ),
                              ),
                              child: Text(
                                b.currency.symbol,
                                style: TextStyle(
                                  fontSize: 10,
                                  fontWeight: FontWeight.w800,
                                  color: isSelected
                                      ? (isDark
                                          ? const Color(0xFFFCD34D)
                                          : const Color(0xFFB45309))
                                      : neutralColor,
                                ),
                              ),
                            ),
                          );
                        },
                      ),
                    ],
                  ],
                ),
              ),
            ),
            const SizedBox(height: 5),
          ],
          IntrinsicHeight(
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      Text(
                        context.tr('لك'),
                        style: const TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w800,
                          color: owedToUsColor,
                        ),
                      ),
                      const SizedBox(height: 1),
                      FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          fmtAmt(active.owedToUs),
                          maxLines: 1,
                          style: const TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w900,
                            color: owedToUsColor,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                VerticalDivider(
                  width: 12,
                  thickness: 1,
                  color: dividerColor,
                ),
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      Text(
                        context.tr('عليك'),
                        style: const TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w800,
                          color: owedByUsColor,
                        ),
                      ),
                      const SizedBox(height: 1),
                      FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          fmtAmt(active.owedByUs),
                          maxLines: 1,
                          style: const TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w900,
                            color: owedByUsColor,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                VerticalDivider(
                  width: 12,
                  thickness: 1,
                  color: dividerColor,
                ),
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Text(
                            context.tr('الصافي'),
                            style: TextStyle(
                              fontSize: 10.5,
                              fontWeight: FontWeight.w800,
                              color: netColor,
                            ),
                          ),
                          const SizedBox(width: 4),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 4.5,
                              vertical: 0.5,
                            ),
                            decoration: BoxDecoration(
                              color: netColor.withValues(
                                alpha: isDark ? 0.22 : 0.13,
                              ),
                              borderRadius: BorderRadius.circular(5),
                            ),
                            child: Text(
                              netTag,
                              style: TextStyle(
                                fontSize: 9,
                                fontWeight: FontWeight.w800,
                                color: netColor,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 1),
                      FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          fmtAmt(net.abs()),
                          maxLines: 1,
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w900,
                            color: netColor,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _DesktopAccountsSummaryStrip extends StatelessWidget {
  final List<AccountWithBalance> items;
  final List<CurrencyDef> currencies;
  final bool hidden;
  final String scopeLabel;
  final String? selectedCurrencyCode;
  const _DesktopAccountsSummaryStrip({
    required this.items,
    required this.currencies,
    required this.hidden,
    required this.scopeLabel,
    this.selectedCurrencyCode,
  });

  @override
  Widget build(BuildContext context) {
    final breakdowns = _computeTotalsByCurrency(
      items,
      currencies,
      selectedCurrencyCode,
    );
    final active = breakdowns.first;
    final mainCur = active.currency;
    final debtTotal = active.owedToUs;
    final creditTotal = active.owedByUs;

    return LayoutBuilder(
      builder: (context, constraints) {
        final cards = [
          DesktopHeroStatCard(
            title: '${context.tr('إجمالي الحسابات المعروضة')} ($scopeLabel)',
            value: '${items.length}',
            caption: context.tr('حساب نشط'),
            icon: Icons.groups_rounded,
            color: AppColors.primaryOf(context),
          ),
          DesktopHeroStatCard(
            title: '${context.tr('لك')} (${mainCur.code})',
            value: hidden
                ? '••••••'
                : '${Fmt.moneyFor(debtTotal, mainCur)} ${mainCur.symbol}',
            caption: context.tr('مستحق لنا'),
            icon: Icons.arrow_upward_rounded,
            color: const Color(0xFF10B981),
          ),
          DesktopHeroStatCard(
            title: '${context.tr('عليك')} (${mainCur.code})',
            value: hidden
                ? '••••••'
                : '${Fmt.moneyFor(creditTotal, mainCur)} ${mainCur.symbol}',
            caption: context.tr('رصيد علينا'),
            icon: Icons.arrow_downward_rounded,
            color: const Color(0xFFEF4444),
          ),
        ];
        if (constraints.maxWidth >= 700) {
          return Row(
            children: [
              Expanded(child: cards[0]),
              const SizedBox(width: 12),
              Expanded(child: cards[1]),
              const SizedBox(width: 12),
              Expanded(child: cards[2]),
            ],
          );
        }
        return Column(
          children: [
            cards[0],
            const SizedBox(height: 8),
            cards[1],
            const SizedBox(height: 8),
            cards[2],
          ],
        );
      },
    );
  }
}

class _DesktopAccountsTable extends StatelessWidget {
  final List<AccountWithBalance> items;
  final List<CurrencyDef> currencies;
  final bool hidden;
  final Map<int, int> txCounts;
  const _DesktopAccountsTable({
    required this.items,
    required this.currencies,
    required this.hidden,
    required this.txCounts,
  });

  @override
  Widget build(BuildContext context) {
    const debtRed = Color(0xFFEF4444);
    const creditGreen = Color(0xFF10B981);

    return DesktopDataTable(
      horizontalPadding: 14,
      rowMinHeight: 48,
      columns: const [
        DesktopTableColumn(
          label: '#',
          minWidth: 38,
          flex: 1,
          alignment: Alignment.center,
        ),
        DesktopTableColumn(
          label: 'اسم الحساب',
          minWidth: 165,
          flex: 3,
          alignment: AlignmentDirectional.centerStart,
        ),
        DesktopTableColumn(
          label: 'النوع / التصنيف',
          minWidth: 120,
          flex: 2,
          alignment: Alignment.center,
        ),
        DesktopTableColumn(
          label: 'الهاتف',
          minWidth: 112,
          flex: 2,
          alignment: AlignmentDirectional.centerStart,
        ),
        DesktopTableColumn(
          label: 'الحركات',
          minWidth: 74,
          flex: 1,
          alignment: Alignment.center,
        ),
        DesktopTableColumn(
          label: 'الرصيد',
          minWidth: 125,
          flex: 2,
          alignment: AlignmentDirectional.centerEnd,
        ),
        DesktopTableColumn(
          label: 'الحالة',
          minWidth: 86,
          flex: 1,
          alignment: Alignment.center,
        ),
        DesktopTableColumn(
          label: 'إجراء',
          minWidth: 92,
          flex: 1,
          alignment: Alignment.center,
        ),
      ],
      rows: [
        for (var i = 0; i < items.length; i++)
          () {
            final it = items[i];
            final a = it.account;
            final c = currencies.firstWhere(
              (x) => x.code == a.currency,
              orElse: () => kDefaultCurrencies.first,
            );
            final shown = Fmt.roundMoney(it.balance, c.decimal);
            final isDebt = shown > 0;
            final isCredit = shown < 0;
            final statusColor = isDebt
                ? debtRed
                : (isCredit ? creditGreen : AppColors.text3Of(context));
            final statusText = isDebt
                ? context.tr('عليه')
                : (isCredit ? context.tr('له') : context.tr('مسدد'));
            final count = txCounts[a.id] ?? 0;

            return DesktopTableRowData(
              onTap: () {
                Sfx.tap();
                Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (_) => AccountDetailScreen(accountId: a.id!),
                  ),
                );
              },
              cells: [
                Text(
                  '${i + 1}',
                  style: desktopTabularStyle(
                    context,
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: AppColors.text3Of(context),
                  ),
                ),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.person_rounded,
                      size: 17,
                      color: AppColors.primaryOf(context),
                    ),
                    const SizedBox(width: 7),
                    Flexible(
                      child: Text(
                        a.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w800,
                          color: AppColors.textOf(context),
                        ),
                      ),
                    ),
                    if (a.isSuspended && a.kind != AccountKind.supplier) ...[
                      const SizedBox(width: 6),
                      const DesktopStatusBadge(
                        label: 'موقوف',
                        color: debtRed,
                      ),
                    ],
                  ],
                ),
                DesktopStatusBadge(
                  label: a.category.trim().isNotEmpty
                      ? a.category.trim()
                      : context.tr(a.kind.label),
                  color: AppColors.primaryOf(context),
                ),
                Text(
                  a.phone.trim().isEmpty ? '—' : a.phone.trim(),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: desktopTabularStyle(
                    context,
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: AppColors.text2Of(context),
                  ),
                ),
                Text(
                  '$count',
                  style: desktopTabularStyle(
                    context,
                    fontSize: 12.5,
                    fontWeight: FontWeight.w800,
                    color: AppColors.text2Of(context),
                  ),
                ),
                Text(
                  hidden
                      ? '••••••'
                      : (isDebt || isCredit
                          ? '${Fmt.moneyFor(it.balance.abs(), c)} ${c.symbol}'
                          : '0 ${c.symbol}'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: desktopTabularStyle(
                    context,
                    fontSize: 13,
                    fontWeight: FontWeight.w900,
                    color: AppColors.textOf(context),
                  ),
                ),
                DesktopStatusBadge(
                  label: statusText,
                  color: statusColor,
                ),
                TextButton(
                  onPressed: () {
                    Sfx.tap();
                    Navigator.push(
                      context,
                      MaterialPageRoute(
                        builder: (_) => AccountDetailScreen(accountId: a.id!),
                      ),
                    );
                  },
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 6),
                  ),
                  child: Text(
                    context.tr('كشف'),
                    style: const TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                ),
              ],
            );
          }(),
      ],
    );
  }
}

class _AccountsHeaderControls extends ConsumerStatefulWidget {
  final AccountFilter filter;
  final List<CurrencyDef> currencies;
  final _BalanceFilter balanceFilter;
  final String? selectedCustomCat;
  final List<String> customCategories;
  final _AccountSort sortMode;
  final bool compactView;
  final bool suppliersOnly;
  final bool searchExpanded;
  final VoidCallback onOpenSearch;
  final VoidCallback onCloseSearch;

  const _AccountsHeaderControls({
    required this.filter,
    required this.currencies,
    required this.balanceFilter,
    required this.selectedCustomCat,
    required this.customCategories,
    required this.sortMode,
    required this.compactView,
    required this.suppliersOnly,
    required this.searchExpanded,
    required this.onOpenSearch,
    required this.onCloseSearch,
  });

  @override
  ConsumerState<_AccountsHeaderControls> createState() =>
      _AccountsHeaderControlsState();
}

class _AccountsHeaderControlsState
    extends ConsumerState<_AccountsHeaderControls> {
  late final TextEditingController _searchCtrl;
  final FocusNode _searchFocus = FocusNode();

  @override
  void initState() {
    super.initState();
    _searchCtrl = TextEditingController(text: widget.filter.query);
  }

  @override
  void didUpdateWidget(covariant _AccountsHeaderControls oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.filter.query != _searchCtrl.text) {
      _searchCtrl.value = TextEditingValue(
        text: widget.filter.query,
        selection: TextSelection.collapsed(offset: widget.filter.query.length),
      );
    }
    if (!oldWidget.searchExpanded && widget.searchExpanded) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _searchFocus.requestFocus();
      });
    }
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  Future<void> _openFilterSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (sheetCtx) {
        return Consumer(
          builder: (ctx, rref, _) {
            final f = rref.watch(accountFilterProvider);
            final bf = rref.watch(_balanceFilterProvider);
            final customCat = rref.watch(_selectedCustomCategoryProvider);
            final n = rref.read(accountFilterProvider.notifier);
            final bNotifier = rref.read(_balanceFilterProvider.notifier);

            return SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 18),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(
                          Icons.filter_list_rounded,
                          color: AppColors.primaryOf(ctx),
                          size: 20,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            ctx.tr('تصفية الحسابات'),
                            style: Theme.of(ctx)
                                .textTheme
                                .titleMedium
                                ?.copyWith(fontWeight: FontWeight.w800),
                          ),
                        ),
                        TextButton(
                          onPressed: () {
                            n.state = const AccountFilter();
                            bNotifier.state = _BalanceFilter.all;
                            rref
                                .read(_selectedCustomCategoryProvider.notifier)
                                .state = null;
                            Navigator.pop(ctx);
                          },
                          child: Text(ctx.tr('إعادة ضبط')),
                        ),
                      ],
                    ),
                    const Divider(height: 16),
                    Text(
                      ctx.tr('العملة'),
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w800,
                        color: AppColors.text2Of(ctx),
                      ),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        _chip(
                          ctx,
                          ctx.tr('كل العملات'),
                          f.currency == null,
                          () => n.state = f.copyWith(clearCurrency: true),
                        ),
                        for (final c in widget.currencies)
                          _chip(
                            ctx,
                            '${ctx.tr(c.name)} (${c.symbol})',
                            f.currency == c.code,
                            () => n.state = f.copyWith(
                              currency: f.currency == c.code ? null : c.code,
                              clearCurrency: f.currency == c.code,
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(height: 14),
                    Text(
                      ctx.tr('حالة الرصيد'),
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w800,
                        color: AppColors.text2Of(ctx),
                      ),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        _chip(
                          ctx,
                          ctx.tr('الكل'),
                          bf == _BalanceFilter.all,
                          () => bNotifier.state = _BalanceFilter.all,
                        ),
                        _chip(
                          ctx,
                          ctx.tr('عليه'),
                          bf == _BalanceFilter.debt,
                          () => bNotifier.state = _BalanceFilter.debt,
                          color: const Color(0xFFEF4444),
                        ),
                        _chip(
                          ctx,
                          ctx.tr('له'),
                          bf == _BalanceFilter.credit,
                          () => bNotifier.state = _BalanceFilter.credit,
                          color: const Color(0xFF10B981),
                        ),
                        _chip(
                          ctx,
                          ctx.tr('مسدد'),
                          bf == _BalanceFilter.settled,
                          () => bNotifier.state = _BalanceFilter.settled,
                        ),
                      ],
                    ),
                    if (customCat != null) ...[
                      const SizedBox(height: 10),
                      Text(
                        'التصنيف المحدد: $customCat',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          color: AppColors.primaryOf(ctx),
                        ),
                      ),
                    ],
                    const SizedBox(height: 16),
                    SizedBox(
                      width: double.infinity,
                      child: FilledButton(
                        onPressed: () => Navigator.pop(ctx),
                        child: Text(ctx.tr('تم')),
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  Future<void> _openViewModeSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => Consumer(
        builder: (c, rref, _) {
          final compact = rref.watch(_accountCompactViewProvider);
          return SafeArea(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const ListTile(
                  title: Text(
                    'نمط العرض',
                    style: TextStyle(fontWeight: FontWeight.w800),
                  ),
                ),
                RadioListTile<bool>(
                  value: false,
                  groupValue: compact,
                  title: const Text('عرض مفصل'),
                  onChanged: (v) {
                    rref.read(_accountCompactViewProvider.notifier).state =
                        false;
                    Navigator.pop(c);
                  },
                ),
                RadioListTile<bool>(
                  value: true,
                  groupValue: compact,
                  title: const Text('عرض مدمج'),
                  onChanged: (v) {
                    rref.read(_accountCompactViewProvider.notifier).state =
                        true;
                    Navigator.pop(c);
                  },
                ),
                const Divider(height: 1),
                Consumer(
                  builder: (_, sRef, __) {
                    final st = sRef.watch(settingsProvider).valueOrNull ??
                        const <String, String>{};
                    final visible = (st['accounts.showSummaryCard'] ?? '1') != '0';
                    return SwitchListTile(
                      key: const ValueKey('accounts_summary_toggle_switch'),
                      secondary: Icon(
                        visible
                            ? Icons.visibility_outlined
                            : Icons.visibility_off_outlined,
                      ),
                      title: const Text('إظهار بطاقة الملخص'),
                      value: visible,
                      onChanged: (val) async {
                        await sRef
                            .read(repoProvider)
                            .setSetting('accounts.showSummaryCard', val ? '1' : '0');
                        sRef.invalidate(settingsProvider);
                      },
                    );
                  },
                ),
                const SizedBox(height: 8),
              ],
            ),
          );
        },
      ),
    );
  }

  Future<void> _openSortSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => Consumer(
        builder: (c, rref, _) {
          final current = rref.watch(_accountSortProvider);
          return SafeArea(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const ListTile(
                  title: Text(
                    'ترتيب حسب',
                    style: TextStyle(fontWeight: FontWeight.w800),
                  ),
                ),
                for (final mode in _AccountSort.values)
                  RadioListTile<_AccountSort>(
                    value: mode,
                    groupValue: current,
                    secondary: Icon(mode.icon),
                    title: Text(mode.label),
                    onChanged: (v) {
                      if (v != null) {
                        rref.read(_accountSortProvider.notifier).state = v;
                      }
                      Navigator.pop(c);
                    },
                  ),
                const SizedBox(height: 8),
              ],
            ),
          );
        },
      ),
    );
  }

  

  @override
  Widget build(BuildContext context) {
    final filter = widget.filter;
    final n = ref.read(accountFilterProvider.notifier);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final primary = AppColors.primaryOf(context);
    final hasActiveFilter = filter.currency != null ||
        widget.balanceFilter != _BalanceFilter.all;

    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 8, 14, 6),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              // أقصى اليمين (RTL): زر الثلاث نقاط (⋮) بالقائمة المنظمة المطلوبة
              PopupMenuButton<String>(
                key: const ValueKey('accounts_more_menu_btn'),
                tooltip: 'خيارات الحسابات',
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                ),
                onSelected: (val) async {
                  Sfx.tap();
                  switch (val) {
                    case 'filter':
                      await _openFilterSheet();
                    case 'view':
                      await _openViewModeSheet();
                    case 'sort':
                      await _openSortSheet();
                    case 'search':
                      widget.onOpenSearch();
                    case 'toggle_summary':
                      {
                        final st = ref.read(settingsProvider).valueOrNull ??
                            const <String, String>{};
                        final currentlyVisible =
                            (st['accounts.showSummaryCard'] ?? '1') != '0';
                        await ref.read(repoProvider).setSetting(
                              'accounts.showSummaryCard',
                              currentlyVisible ? '0' : '1',
                            );
                        ref.invalidate(settingsProvider);
                      }
                    case 'manage_categories':
                      await _openManageAccountCategoriesDialog(context, ref);
                    case 'new_account':
                      await openAccountForm(
                        context,
                        ref,
                        presetKind: widget.suppliersOnly
                            ? AccountKind.supplier
                            : null,
                      );
                  }
                },
                itemBuilder: (ctx) => [
                  PopupMenuItem<String>(
                    value: 'filter',
                    child: ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      leading: Icon(
                        Icons.filter_alt_outlined,
                        color: hasActiveFilter ? primary : null,
                      ),
                      title: const Text('التصفية'),
                      trailing: hasActiveFilter
                          ? Icon(Icons.circle, size: 8, color: primary)
                          : null,
                    ),
                  ),
                  PopupMenuItem<String>(
                    value: 'view',
                    child: ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      leading: Icon(
                        widget.compactView
                            ? Icons.view_agenda_outlined
                            : Icons.view_stream_outlined,
                      ),
                      title: const Text('العرض'),
                      subtitle: Text(
                        widget.compactView ? 'مدمج' : 'مفصل',
                        style: const TextStyle(fontSize: 11),
                      ),
                    ),
                  ),
                  PopupMenuItem<String>(
                    value: 'sort',
                    child: ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(Icons.sort_rounded),
                      title: const Text('ترتيب حسب'),
                      subtitle: Text(
                        widget.sortMode.label,
                        style: const TextStyle(fontSize: 11),
                      ),
                    ),
                  ),
                  const PopupMenuItem<String>(
                    value: 'search',
                    child: ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      leading: Icon(Icons.search_rounded),
                      title: Text('بحث'),
                    ),
                  ),
                  PopupMenuItem<String>(
                    value: 'toggle_summary',
                    child: ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      leading: Icon(
                        ((ref.read(settingsProvider).valueOrNull ??
                                        const <String, String>{})['accounts.showSummaryCard'] ??
                                    '1') !=
                                '0'
                            ? Icons.visibility_off_outlined
                            : Icons.visibility_outlined,
                      ),
                      title: Text(
                        ((ref.read(settingsProvider).valueOrNull ??
                                        const <String, String>{})['accounts.showSummaryCard'] ??
                                    '1') !=
                                '0'
                            ? 'إخفاء بطاقة الملخص'
                            : 'إظهار بطاقة الملخص',
                      ),
                    ),
                  ),
                  const PopupMenuDivider(),
                  const PopupMenuItem<String>(
                    value: 'manage_categories',
                    child: ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      leading: Icon(Icons.drive_file_rename_outline),
                      title: Text('إدارة التصنيفات'),
                    ),
                  ),
                  const PopupMenuItem<String>(
                    value: 'new_account',
                    child: ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      leading: Icon(Icons.person_add_alt_1_outlined),
                      title: Text('إضافة حساب جديد'),
                    ),
                  ),
                ],
                child: Container(
                  width: 32,
                  height: 32,
                  decoration: BoxDecoration(
                    color: hasActiveFilter
                        ? AppColors.primarySoftOf(context)
                        : (isDark
                            ? const Color(0x260284C7)
                            : const Color(0xFFE0F2FE)),
                    borderRadius: BorderRadius.circular(9),
                    border: Border.all(
                      color: hasActiveFilter
                          ? primary
                          : const Color(0xFFBAE6FD),
                    ),
                  ),
                  child: Icon(
                    Icons.more_vert_rounded,
                    size: 17,
                    color: hasActiveFilter ? primary : const Color(0xFF0284C7),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              // شريط التصنيفات مباشرة بجانب زر الثلاث نقاط (بدون زر + إضافي)
              Expanded(
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      _chip(
                        context,
                        context.tr('الكل'),
                        filter.kind == null &&
                            widget.selectedCustomCat == null,
                        () {
                          n.state = filter.copyWith(clearKind: true);
                          ref
                              .read(_selectedCustomCategoryProvider.notifier)
                              .state = null;
                        },
                        color: primary,
                        icon: Icons.grid_view_rounded,
                      ),
                      if (!widget.suppliersOnly)
                        for (final k in AccountKind.values) ...[
                          const SizedBox(width: 6),
                          _chip(
                            context,
                            context.tr(k.label),
                            filter.kind == k &&
                                widget.selectedCustomCat == null,
                            () {
                              ref
                                  .read(_selectedCustomCategoryProvider.notifier)
                                  .state = null;
                              n.state = filter.copyWith(
                                kind: filter.kind == k ? null : k,
                                clearKind: filter.kind == k,
                              );
                            },
                            color: primary,
                            icon: switch (k) {
                              AccountKind.customer =>
                                Icons.person_outline_rounded,
                              AccountKind.supplier =>
                                Icons.local_shipping_outlined,
                              AccountKind.general =>
                                Icons.account_balance_outlined,
                            },
                          ),
                        ],
                      for (final customCat in widget.customCategories) ...[
                        const SizedBox(width: 6),
                        _chip(
                          context,
                          customCat,
                          widget.selectedCustomCat == customCat,
                          () {
                            n.state = filter.copyWith(clearKind: true);
                            final curr =
                                ref.read(_selectedCustomCategoryProvider);
                            ref
                                    .read(_selectedCustomCategoryProvider
                                        .notifier)
                                    .state =
                                curr == customCat ? null : customCat;
                          },
                          color: const Color(0xFF0F766E),
                          icon: Icons.label_outline_rounded,
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ],
          ),
          if (widget.searchExpanded) ...[
            const SizedBox(height: 8),
            TextField(
              key: const ValueKey('accounts_search_field'),
              focusNode: _searchFocus,
              controller: _searchCtrl,
              style: const TextStyle(fontSize: 13.5),
              decoration: InputDecoration(
                hintText: context.tr('بحث بالاسم أو الهاتف أو الملاحظات…'),
                hintStyle: const TextStyle(fontSize: 13),
                prefixIcon: const Icon(Icons.search, size: 19),
                suffixIcon: IconButton(
                  icon: const Icon(Icons.close, size: 18),
                  tooltip: context.tr('إغلاق البحث'),
                  onPressed: () {
                    _searchCtrl.clear();
                    widget.onCloseSearch();
                  },
                ),
                isDense: true,
                contentPadding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                filled: true,
                fillColor:
                    isDark ? const Color(0xFF1E293B) : const Color(0xFFF1F5F9),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: BorderSide.none,
                ),
              ),
              onChanged: (v) => n.state = filter.copyWith(query: v),
            ),
          ],
        ],
      ),
    );
  }

  Widget _chip(
    BuildContext c,
    String label,
    bool active,
    VoidCallback onTap, {
    Color? color,
    IconData? icon,
  }) {
    final effectiveColor = color ?? const Color(0xFF0284C7);
    final isDark = Theme.of(c).brightness == Brightness.dark;
    final fgOnActive = effectiveColor == kRestaurantPrimary && !isDark
        ? kRestaurantPrimaryDark
        : effectiveColor;
    final fgColor = active
        ? fgOnActive
        : (isDark ? const Color(0xFF94A3B8) : const Color(0xFF475569));

    return InkWell(
      onTap: () {
        Sfx.tap();
        onTap();
      },
      borderRadius: BorderRadius.circular(16),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6.5),
        decoration: BoxDecoration(
          color: active
              ? effectiveColor.withValues(alpha: isDark ? 0.28 : 0.14)
              : (isDark ? const Color(0xFF1E293B) : const Color(0xFFF8FAFC)),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(
            color: active
                ? effectiveColor
                : (isDark
                    ? const Color(0xFF334155)
                    : const Color(0xFFE2E8F0)),
            width: active ? 1.2 : 0.9,
          ),
          boxShadow: [
            if (active)
              BoxShadow(
                color: effectiveColor.withValues(alpha: isDark ? 0.22 : 0.16),
                blurRadius: 6,
                offset: const Offset(0, 1.5),
              )
            else if (!isDark)
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.04),
                blurRadius: 3,
                offset: const Offset(0, 1),
              ),
          ],
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (icon != null) ...[
              Icon(icon, size: 13, color: fgColor),
              const SizedBox(width: 4),
            ],
            Text(
              label,
              style: TextStyle(
                fontSize: 12,
                fontWeight: active ? FontWeight.w800 : FontWeight.w600,
                color: fgColor,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _AccountCard extends StatelessWidget {
  final int index;
  final AccountWithBalance item;
  final List<CurrencyDef> currencies;
  final bool hidden;
  final bool compact;
  final int txCount;

  const _AccountCard({
    this.index = 0,
    required this.item,
    required this.currencies,
    required this.hidden,
    this.compact = false,
    required this.txCount,
  });

  Color _avatarColor(String name) {
    final colors = [
      const Color(0xFF0284C7),
      AppColors.primary2,
      const Color(0xFF7C3AED),
      const Color(0xFFEA580C),
      const Color(0xFF4F46E5),
      const Color(0xFFDB2777),
    ];
    return colors[name.hashCode.abs() % colors.length];
  }

  @override
  Widget build(BuildContext context) {
    final a = item.account;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final c = currencies.firstWhere(
      (x) => x.code == a.currency,
      orElse: () => kDefaultCurrencies.first,
    );

    // الأرقام دائماً بلون النص، وعبارة «عليه» بالأحمر و«له» بالأخضر.
    final shown = Fmt.roundMoney(item.balance, c.decimal);
    final isDebt = shown > 0;
    final isCredit = shown < 0;
    final accent = _avatarColor(a.name);

    const debtRed = Color(0xFFEF4444);
    const creditGreen = Color(0xFF10B981);
    final statusColor = isDebt
        ? debtRed
        : (isCredit
            ? creditGreen
            : (isDark ? const Color(0xFF94A3B8) : const Color(0xFF64748B)));

    final cardBg = index.isEven
        ? (isDark ? const Color(0xFF1E293B) : Colors.white)
        : (isDark ? const Color(0xFF132A2E) : const Color(0xFFE6F7F5));

    return Container(
      decoration: BoxDecoration(
        color: cardBg,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: isDark ? const Color(0xFF475569) : const Color(0xFFCBD5E1),
          width: 1,
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: isDark ? 0.15 : 0.03),
            blurRadius: 6,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          borderRadius: BorderRadius.circular(14),
          onTap: () {
            Sfx.tap();
            Navigator.push(
              context,
              MaterialPageRoute(
                builder: (_) => AccountDetailScreen(accountId: a.id!),
              ),
            );
          },
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 48),
            child: Padding(
              padding: EdgeInsets.symmetric(
                horizontal: 12,
                vertical: compact ? 6 : 8.5,
              ),
              child: Row(
              children: [
                Container(
                  width: compact ? 32 : 38,
                  height: compact ? 32 : 38,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: accent.withValues(alpha: isDark ? 0.22 : 0.12),
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: accent.withValues(alpha: 0.3),
                      width: 1.2,
                    ),
                  ),
                  child: Icon(
                    Icons.person_rounded,
                    color: accent,
                    size: compact ? 18 : 21,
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
                              a.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: compact ? 13.5 : 14.2,
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                          ),
                          if (a.category.trim().isNotEmpty) ...[
                            const SizedBox(width: 6),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 1.5,
                              ),
                              decoration: BoxDecoration(
                                color: AppColors.primary2.withValues(alpha: 0.12),
                                borderRadius: BorderRadius.circular(8),
                              ),
                              child: Text(
                                a.category.trim(),
                                style: const TextStyle(
                                  fontSize: 10,
                                  fontWeight: FontWeight.w700,
                                  color: AppColors.primary2,
                                ),
                              ),
                            ),
                          ],
                          if (a.isSuspended && a.kind != AccountKind.supplier) ...[
                            const SizedBox(width: 6),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: debtRed.withValues(alpha: 0.12),
                                borderRadius: BorderRadius.circular(99),
                                border: Border.all(
                                  color: debtRed.withValues(alpha: 0.4),
                                ),
                              ),
                              child: const Text(
                                'آجل موقوف',
                                style: TextStyle(
                                  fontSize: 9.5,
                                  fontWeight: FontWeight.w800,
                                  color: debtRed,
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                      if (!compact) ...[
                        const SizedBox(height: 2),
                        Text(
                          [
                            if (a.phone.isNotEmpty) a.phone,
                            if (txCount > 0)
                              context.tr('$txCount حركة')
                            else
                              context.tr('لا حركات'),
                            context.tr(c.name),
                          ].join(' • '),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11.5,
                            color: isDark
                                ? const Color(0xFF94A3B8)
                                : const Color(0xFF64748B),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        if (hidden)
                          const Text(
                            '••••••',
                            style: TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w800,
                              letterSpacing: 2,
                            ),
                          )
                        else
                          Text(
                            isDebt || isCredit
                                ? '${Fmt.moneyFor(item.balance.abs(), c)} ${c.symbol}'
                                : '0 ${c.symbol}',
                            style: TextStyle(
                              fontSize: compact ? 13.5 : 14.5,
                              fontWeight: FontWeight.w900,
                              color: AppColors.textOf(context),
                            ),
                          ),
                        const SizedBox(height: 1.5),
                        Text(
                          isDebt
                              ? context.tr('عليه')
                              : (isCredit
                                  ? context.tr('له')
                                  : context.tr('مسدد')),
                          style: TextStyle(
                            fontSize: 10.5,
                            fontWeight: FontWeight.w700,
                            color: statusColor,
                          ),
                        ),
                      ],
                    ),
                    if (isDebt || isCredit) ...[
                      const SizedBox(width: 6),
                      NatureArrowSquare(isDebit: isDebt, size: 20),
                    ],
                  ],
                ),
              ],
            ),
          ),
          ),
        ),
      ),
    );
  }
}

Future<void> _openManageAccountCategoriesDialog(
  BuildContext context,
  WidgetRef ref,
) async {
  final repo = ref.read(repoProvider);
  var categories = <String>[...ref.read(customAccountCategoriesProvider)];
  var counts = await repo.accountCategoryCounts();
  if (!context.mounted) return;

  await showDialog<void>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setS) {
        Future<void> reload() async {
          bump(ref);
          counts = await repo.accountCategoryCounts();
          categories = <String>[...ref.read(customAccountCategoriesProvider)];
          // fallback: refresh from settings directly if provider hasn't rebuilt yet
          if (categories.isEmpty && counts.isNotEmpty) {
            categories = counts.keys.toList();
          }
          setS(() {});
        }

        int countFor(String cat) {
          final norm = cat.trim().toLowerCase();
          var total = 0;
          counts.forEach((k, v) {
            if (k.trim().toLowerCase() == norm) total += v;
          });
          return total;
        }

        return AlertDialog(
          title: Row(
            children: [
              const Expanded(
                child: Text(
                  'إدارة تصنيفات الحسابات',
                  style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w900),
                ),
              ),
              TextButton.icon(
                icon: const Icon(Icons.add, size: 17),
                label: const Text('إضافة'),
                onPressed: () async {
                  final ctrl = TextEditingController();
                  final val = await showDialog<String>(
                    context: ctx,
                    builder: (dCtx) => AlertDialog(
                      title: const Text('إضافة تصنيف جديد'),
                      content: TextField(
                        controller: ctrl,
                        autofocus: true,
                        maxLength: 32,
                        decoration:
                            const InputDecoration(labelText: 'اسم التصنيف'),
                        onSubmitted: (v) => Navigator.pop(dCtx, v),
                      ),
                      actions: [
                        TextButton(
                          onPressed: () => Navigator.pop(dCtx),
                          child: const Text('إلغاء'),
                        ),
                        FilledButton(
                          onPressed: () => Navigator.pop(dCtx, ctrl.text),
                          child: const Text('حفظ'),
                        ),
                      ],
                    ),
                  );
                  ctrl.dispose();
                  final trimmed = (val ?? '').trim();
                  if (trimmed.isEmpty) return;
                  try {
                    final added = await repo.addAccountCategory(trimmed);
                    if (added) {
                      if (!categories.any(
                        (c) => c.trim().toLowerCase() == trimmed.toLowerCase(),
                      )) {
                        categories = [...categories, trimmed];
                      }
                      await reload();
                      if (ctx.mounted) {
                        showSnack(ctx, 'تمت إضافة التصنيف «$trimmed»');
                      }
                    } else if (ctx.mounted) {
                      showSnack(
                        ctx,
                        'التصنيف «$trimmed» موجود مسبقاً.',
                        error: true,
                      );
                    }
                  } catch (e) {
                    if (ctx.mounted) showSnack(ctx, '$e', error: true);
                  }
                },
              ),
            ],
          ),
          content: SizedBox(
            width: 440,
            child: categories.isEmpty
                ? const Padding(
                    padding: EdgeInsets.symmetric(vertical: 20),
                    child: Text(
                      'لا توجد تصنيفات مخصصة بعد. استخدم زر «إضافة» لإنشاء تصنيف جديد.',
                      textAlign: TextAlign.center,
                    ),
                  )
                : SingleChildScrollView(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        for (final cat in categories) ...[
                          ListTile(
                            dense: true,
                            contentPadding: EdgeInsets.zero,
                            leading: const Icon(Icons.label_outline_rounded),
                            title: Text(
                              cat,
                              style:
                                  const TextStyle(fontWeight: FontWeight.w800),
                            ),
                            subtitle: Text('${countFor(cat)} حساب مرتبط'),
                            trailing: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                IconButton(
                                  tooltip: 'إعادة تسمية',
                                  icon:
                                      const Icon(Icons.edit_outlined, size: 19),
                                  onPressed: () async {
                                    final ctrl =
                                        TextEditingController(text: cat);
                                    final nextName = await showDialog<String>(
                                      context: ctx,
                                      builder: (dCtx) => AlertDialog(
                                        title: Text('إعادة تسمية «$cat»'),
                                        content: TextField(
                                          controller: ctrl,
                                          autofocus: true,
                                          maxLength: 32,
                                          decoration: const InputDecoration(
                                            labelText: 'الاسم الجديد',
                                          ),
                                          onSubmitted: (v) =>
                                              Navigator.pop(dCtx, v),
                                        ),
                                        actions: [
                                          TextButton(
                                            onPressed: () =>
                                                Navigator.pop(dCtx),
                                            child: const Text('إلغاء'),
                                          ),
                                          FilledButton(
                                            onPressed: () =>
                                                Navigator.pop(dCtx, ctrl.text),
                                            child: const Text('تحديث'),
                                          ),
                                        ],
                                      ),
                                    );
                                    ctrl.dispose();
                                    final trimmed = (nextName ?? '').trim();
                                    if (trimmed.isEmpty || trimmed == cat) {
                                      return;
                                    }
                                    try {
                                      final affected = await repo
                                          .renameAccountCategory(cat, trimmed);
                                      final selectedFilter = ref
                                          .read(_selectedCustomCategoryProvider);
                                      if (selectedFilter?.trim().toLowerCase() ==
                                          cat.trim().toLowerCase()) {
                                        ref
                                            .read(_selectedCustomCategoryProvider
                                                .notifier)
                                            .state = trimmed;
                                      }
                                      categories = [
                                        for (final c in categories)
                                          c == cat ? trimmed : c,
                                      ];
                                      await reload();
                                      if (ctx.mounted) {
                                        showSnack(
                                          ctx,
                                          'تمت إعادة التسمية إلى «$trimmed» ($affected حساب)',
                                        );
                                      }
                                    } catch (e) {
                                      if (ctx.mounted) {
                                        showSnack(ctx, '$e', error: true);
                                      }
                                    }
                                  },
                                ),
                                IconButton(
                                  tooltip: 'حذف التصنيف',
                                  icon: Icon(
                                    Icons.delete_outline,
                                    size: 19,
                                    color: AppColors.dangerOf(ctx),
                                  ),
                                  onPressed: () async {
                                    final others = categories
                                        .where((c) => c != cat)
                                        .toList();
                                    String? moveTarget;
                                    final confirmed = await showDialog<bool>(
                                      context: ctx,
                                      builder: (dCtx) => StatefulBuilder(
                                        builder: (dCtx, setD) => AlertDialog(
                                          title: Text('حذف تصنيف «$cat»'),
                                          content: Column(
                                            mainAxisSize: MainAxisSize.min,
                                            crossAxisAlignment:
                                                CrossAxisAlignment.stretch,
                                            children: [
                                              Text(
                                                'عدد الحسابات المرتبطة: ${countFor(cat)}. لن يُحذف أي حساب أو قيد مالي.',
                                                style: const TextStyle(
                                                    fontSize: 12.5),
                                              ),
                                              const SizedBox(height: 12),
                                              DropdownButtonFormField<String?>(
                                                initialValue: moveTarget,
                                                isExpanded: true,
                                                decoration:
                                                    const InputDecoration(
                                                  labelText:
                                                      'إجراء مع الحسابات المرتبطة',
                                                  isDense: true,
                                                ),
                                                items: [
                                                  const DropdownMenuItem<
                                                      String?>(
                                                    value: null,
                                                    child: Text(
                                                        'فك ارتباط الحسابات فقط'),
                                                  ),
                                                  for (final o in others)
                                                    DropdownMenuItem<String?>(
                                                      value: o,
                                                      child: Text('نقل إلى: $o'),
                                                    ),
                                                ],
                                                onChanged: (v) =>
                                                    setD(() => moveTarget = v),
                                              ),
                                            ],
                                          ),
                                          actions: [
                                            TextButton(
                                              onPressed: () =>
                                                  Navigator.pop(dCtx, false),
                                              child: const Text('إلغاء'),
                                            ),
                                            FilledButton(
                                              style: FilledButton.styleFrom(
                                                backgroundColor:
                                                    AppColors.dangerOf(dCtx),
                                              ),
                                              onPressed: () =>
                                                  Navigator.pop(dCtx, true),
                                              child: const Text('تأكيد الحذف'),
                                            ),
                                          ],
                                        ),
                                      ),
                                    );
                                    if (confirmed != true) return;
                                    try {
                                      final affected =
                                          await repo.deleteAccountCategory(
                                        cat,
                                        moveToCategory: moveTarget,
                                      );
                                      final selectedFilter = ref
                                          .read(_selectedCustomCategoryProvider);
                                      if (selectedFilter?.trim().toLowerCase() ==
                                          cat.trim().toLowerCase()) {
                                        ref
                                            .read(_selectedCustomCategoryProvider
                                                .notifier)
                                            .state = null;
                                      }
                                      categories = categories
                                          .where((c) => c != cat)
                                          .toList();
                                      await reload();
                                      if (ctx.mounted) {
                                        showSnack(
                                          ctx,
                                          moveTarget == null
                                              ? 'تم حذف التصنيف «$cat» وفك ارتباط $affected حساب'
                                              : 'تم حذف «$cat» ونقل $affected حساب إلى «$moveTarget»',
                                        );
                                      }
                                    } catch (e) {
                                      if (ctx.mounted) {
                                        showSnack(ctx, '$e', error: true);
                                      }
                                    }
                                  },
                                ),
                              ],
                            ),
                          ),
                          const Divider(height: 1),
                        ],
                      ],
                    ),
                  ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('إغلاق'),
            ),
          ],
        );
      },
    ),
  );
}

