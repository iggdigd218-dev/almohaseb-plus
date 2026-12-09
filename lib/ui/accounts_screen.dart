import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/accounting.dart';
import '../core/format.dart';
import '../core/l10n.dart';
import '../core/models.dart';
import '../core/sfx.dart';
import '../core/theme.dart';
import '../data/providers.dart';
import 'account_detail.dart';
import 'account_form.dart';
import 'widgets.dart';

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
    final txCounts =
        ref.watch(accountTxCountsProvider).valueOrNull ?? const {};
    final latestTxDates =
        ref.watch(accountLatestTxDatesProvider).valueOrNull ?? const {};
    final customCategories =
        ref.watch(customAccountCategoriesProvider).valueOrNull ??
            const <String>[];

    return Column(
      children: [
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
                      ? context.tr('أضف أول مورد أو تاجر جملة لربطه بالمشتريات')
                      : (noActiveFilters
                          ? context.tr('أضف أول حساب لعميل أو مورد')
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

              return RefreshIndicator(
                onRefresh: () async => bump(ref),
                child: ListView.separated(
                  padding: const EdgeInsets.fromLTRB(14, 4, 14, 90),
                  itemCount: items.length,
                  separatorBuilder: (_, __) => const SizedBox(height: 8),
                  itemBuilder: (_, i) => _AccountCard(
                    index: i,
                    item: items[i],
                    currencies: curs,
                    hidden: hidden,
                    compact: compactView,
                    txCount: txCounts[items[i].account.id] ?? 0,
                  ),
                ),
              );
            },
          ),
        ),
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
                  subtitle: const Text('إظهار الهاتف وعدد الحركات والعملة أسفل الاسم'),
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
                  subtitle: const Text('سطر مضغوط لعرض عدد أكبر من الحسابات'),
                  onChanged: (v) {
                    rref.read(_accountCompactViewProvider.notifier).state =
                        true;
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

  Future<void> _promptAddCategory() async {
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
    final st = await repo.settings();
    final existing = <String>[...widget.customCategories];
    final raw = (st['account.customCategories'] ?? '').trim();
    if (raw.isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is List) {
          for (final e in decoded) {
            final s = '$e'.trim();
            if (s.isNotEmpty && !existing.contains(s)) existing.add(s);
          }
        }
      } catch (_) {}
    }
    if (!existing.contains(trimmed)) {
      existing.add(trimmed);
    }
    await repo.setSyncedSetting(
      'account.customCategories',
      jsonEncode(existing),
    );
    bump(ref);
    if (mounted) {
      showSnack(context, 'تمت إضافة التصنيف «$trimmed»');
    }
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
                    case 'new_category':
                      await _promptAddCategory();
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
                  const PopupMenuDivider(),
                  const PopupMenuItem<String>(
                    value: 'new_category',
                    child: ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      leading: Icon(Icons.create_new_folder_outlined),
                      title: Text('إضافة تصنيف جديد'),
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
                  width: 38,
                  height: 38,
                  decoration: BoxDecoration(
                    color: hasActiveFilter
                        ? AppColors.primarySoftOf(context)
                        : (isDark
                            ? const Color(0xFF1E293B)
                            : const Color(0xFFF1F5F9)),
                    borderRadius: BorderRadius.circular(11),
                    border: Border.all(
                      color: hasActiveFilter
                          ? primary
                          : AppColors.borderOf(context),
                    ),
                  ),
                  child: Icon(
                    Icons.more_vert_rounded,
                    size: 20,
                    color: hasActiveFilter ? primary : AppColors.textOf(context),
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
  }) {
    final effectiveColor = color ?? const Color(0xFF0284C7);
    final isDark = Theme.of(c).brightness == Brightness.dark;
    final fgOnActive = effectiveColor == kRestaurantPrimary && !isDark
        ? kRestaurantPrimaryDark
        : effectiveColor;

    return InkWell(
      onTap: () {
        Sfx.tap();
        onTap();
      },
      borderRadius: BorderRadius.circular(16),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        decoration: BoxDecoration(
          color: active
              ? effectiveColor.withValues(alpha: isDark ? 0.28 : 0.14)
              : (isDark ? const Color(0xFF1E293B) : const Color(0xFFF1F5F9)),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(
            color: active ? effectiveColor : Colors.transparent,
            width: 1.2,
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 12,
            fontWeight: active ? FontWeight.w800 : FontWeight.w600,
            color: active
                ? fgOnActive
                : (isDark
                    ? const Color(0xFF94A3B8)
                    : const Color(0xFF475569)),
          ),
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
          color: isDark ? const Color(0xFF334155) : const Color(0xFFE2E8F0),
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
          child: Padding(
            padding: EdgeInsets.symmetric(
              horizontal: 14,
              vertical: compact ? 8 : 12,
            ),
            child: Row(
              children: [
                Container(
                  width: compact ? 36 : 44,
                  height: compact ? 36 : 44,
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
                    size: compact ? 20 : 24,
                  ),
                ),
                const SizedBox(width: 12),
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
                                fontSize: compact ? 14 : 15,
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
                        const SizedBox(height: 3),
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
                            fontSize: 12,
                            color: isDark
                                ? const Color(0xFF94A3B8)
                                : const Color(0xFF64748B),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(width: 10),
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
                              fontSize: 15,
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
                              fontSize: compact ? 14 : 15.5,
                              fontWeight: FontWeight.w900,
                              color: AppColors.textOf(context),
                            ),
                          ),
                        const SizedBox(height: 2),
                        Text(
                          isDebt
                              ? context.tr('عليه')
                              : (isCredit
                                  ? context.tr('له')
                                  : context.tr('مسدد')),
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w700,
                            color: statusColor,
                          ),
                        ),
                      ],
                    ),
                    if (isDebt || isCredit) ...[
                      const SizedBox(width: 8),
                      NatureArrowSquare(isDebit: isDebt, size: 22),
                    ],
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
