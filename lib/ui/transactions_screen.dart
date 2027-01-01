import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:printing/printing.dart';

import '../core/accounting.dart';
import '../core/desktop.dart';
import '../core/format.dart';
import '../core/l10n.dart';
import '../core/models.dart';
import '../core/rbac.dart';
import '../core/self_edit_policy.dart';
import '../core/thermal_invoice_doc.dart';
import '../core/theme.dart';
import '../data/providers.dart';
import '../data/sync/subscription_guard.dart' show Feature;
import 'desktop_widgets.dart';
import 'tx_form.dart';
import 'trial_ui.dart' show ensureFeatureUnlocked, featureNeedsStamp;
import 'tx_share.dart';
import 'widgets.dart';
import 'widgets/first_visit_tip.dart';

/// مفاتيح حفظ تفضيل النطاق الزمني في شاشة العمليات.
const String kTxPeriodPresetPrefsKey = 'tx_filter.period_preset';
const String kTxCustomFromPrefsKey = 'tx_filter.custom_from';
const String kTxCustomToPrefsKey = 'tx_filter.custom_to';

/// الخيارات الزمنية المعتمدة لفلترة شاشة العمليات.
enum TxPeriodPreset {
  all,
  today,
  yesterday,
  weekly,
  monthly,
  yearly,
  custom,
}

/// التحقق مما إذا كان تاريخان يقعان في نفس اليوم التقويمي المحلي.
bool isSameTxCalendarDay(DateTime a, DateTime b) {
  final al = a.isUtc ? a.toLocal() : a;
  final bl = b.isUtc ? b.toLocal() : b;
  return al.year == bl.year && al.month == bl.month && al.day == bl.day;
}

/// تسمية فاصل اليوم في قائمة العمليات: «اليوم»، «أمس»، أو التاريخ للأيام الأقدم.
String txDaySeparatorLabel(DateTime date, DateTime nowInput) {
  final local = date.isUtc ? date.toLocal() : date;
  final now = nowInput.isUtc ? nowInput.toLocal() : nowInput;
  final today = DateTime(now.year, now.month, now.day);
  final yesterday = today.subtract(const Duration(days: 1));
  if (isSameTxCalendarDay(local, today)) return 'اليوم';
  if (isSameTxCalendarDay(local, yesterday)) return 'أمس';
  return Fmt.date(local);
}

/// حساب النطاق الزمني الدقيق لكل خيار فلترة جاهز في شاشة العمليات.
({DateTime? from, DateTime? to}) rangeForTxPeriodPreset(
  TxPeriodPreset preset,
  DateTime nowInput,
) {
  final now = nowInput.isUtc ? nowInput.toLocal() : nowInput;
  switch (preset) {
    case TxPeriodPreset.all:
    case TxPeriodPreset.custom:
      return (from: null, to: null);
    case TxPeriodPreset.today:
      return (
        from: DateTime(now.year, now.month, now.day),
        to: DateTime(now.year, now.month, now.day, 23, 59, 59),
      );
    case TxPeriodPreset.yesterday:
      final yest = now.subtract(const Duration(days: 1));
      return (
        from: DateTime(yest.year, yest.month, yest.day),
        to: DateTime(yest.year, yest.month, yest.day, 23, 59, 59),
      );
    case TxPeriodPreset.weekly:
      final start = DateTime(now.year, now.month, now.day)
          .subtract(const Duration(days: 6));
      return (
        from: start,
        to: DateTime(now.year, now.month, now.day, 23, 59, 59),
      );
    case TxPeriodPreset.monthly:
      final lastDay = DateTime(now.year, now.month + 1, 0);
      return (
        from: DateTime(now.year, now.month, 1),
        to: DateTime(lastDay.year, lastDay.month, lastDay.day, 23, 59, 59),
      );
    case TxPeriodPreset.yearly:
      return (
        from: DateTime(now.year, 1, 1),
        to: DateTime(now.year, 12, 31, 23, 59, 59),
      );
  }
}

class _TxDayHeader extends StatelessWidget {
  final String label;
  const _TxDayHeader({super.key, required this.label});

  @override
  Widget build(BuildContext context) {
    final c = AppColors.text2Of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 10, 4, 4),
      child: Row(
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
            decoration: BoxDecoration(
              color: AppColors.primaryOf(context).withValues(alpha: 0.10),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Text(
              label,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w800,
                color: AppColors.primaryOf(context),
              ),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Divider(
              height: 1,
              color: c.withValues(alpha: 0.22),
            ),
          ),
        ],
      ),
    );
  }
}

class TransactionsScreen extends ConsumerWidget {
  const TransactionsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final page = ref.watch(txPageProvider);
    final hidden = ref.watch(hideBalancesProvider);
    // (قانون 2026-09-19) زر «إضافة عملية» صريح داخل الشاشة نفسها.
    final me = ref.watch(currentUserProvider).valueOrNull;
    final canAdd = me != null && me.can('add_tx');
    final isDesktop = isDesktopLayout(context);

    return Column(
      children: [
        if (isDesktop)
          DesktopPageHeader(
            icon: Icons.receipt_long_rounded,
            title: 'العمليات والقيود المالية',
            subtitle: 'سجل المبيعات والمصروفات والسندات والتحويلات',
            countLabel: page.valueOrNull != null
                ? '${page.valueOrNull!.items.length} عملية'
                : null,
          ),
        _TxFilterBar(canAdd: canAdd),
        const FirstVisitTip(
          tipId: 'transactions',
          message: 'كل فاتورة أو مصروف تُسجَّل هنا وتُحدّث أرصدة الحسابات تلقائياً.',
        ),
        if (isDesktop) const SizedBox(height: 10),
        Expanded(
          child: page.when(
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
                    Text(context.tr('جارٍ تحميل العمليات…')),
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
                      title: context.tr('تعذّر تحميل العمليات'),
                      message:
                          '$e'.length > 200 ? '${'$e'.substring(0, 200)}…' : '$e',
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
            data: (p) {
              if (p.items.isEmpty) {
                return EmptyState(
                  icon: Icons.receipt_long_outlined,
                  title: context.tr('لا توجد عمليات مطابقة'),
                  message: context.tr('سجّل أول عملية أو فاتورة الآن لتبدأ متابعة حركة نشاطك بدقة.'),
                  action: canAdd
                      ? FilledButton.icon(
                          onPressed: () => openTxForm(context, ref),
                          icon: const Icon(Icons.add),
                          label: Text(context.tr('إضافة عملية')),
                        )
                      : null,
                );
              }
              if (isDesktop) {
                return RefreshIndicator(
                  onRefresh: () async => bump(ref),
                  child: ListView(
                    padding: const EdgeInsets.only(bottom: 24),
                    children: [
                      _DesktopTxTotalsBar(page: p, hidden: hidden),
                      const SizedBox(height: 12),
                      _DesktopTransactionsTable(page: p, hidden: hidden),
                    ],
                  ),
                );
              }
              // (دفعة 58) سحب للأسفل = إعادة تحميل + مزامنة فورية.
              return RefreshIndicator(
                onRefresh: () async => bump(ref),
                child: ListView.separated(
                  padding: const EdgeInsets.fromLTRB(12, 4, 12, 96),
                  itemCount: p.items.length + 1,
                  separatorBuilder: (_, __) => const SizedBox(height: 6),
                  itemBuilder: (context, i) {
                    if (i == 0) return _Totals(page: p, hidden: hidden);
                    final idx = i - 1;
                    final t = p.items[idx];
                    final txId = t.id;
                    final showDayHeader = idx == 0 ||
                        !isSameTxCalendarDay(t.date, p.items[idx - 1].date);
                    final localDate = t.date.isUtc ? t.date.toLocal() : t.date;
                    final card = _TxCard(
                      index: idx,
                      tx: t,
                      account: t.type == OpType.transfer
                          ? p.accounts[t.fromId]
                          : p.accounts[t.accountId],
                      toAccount: p.accounts[t.toId],
                      hidden: hidden,
                      itemsSummary:
                          (txId != null ? p.itemsSummaryByTxId[txId] : null) ??
                              '',
                      executorName:
                          (txId != null ? p.executorByTxId[txId] : null) ??
                              t.cashierName,
                    );
                    if (!showDayHeader) return card;
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        _TxDayHeader(
                          key: ValueKey(
                            'tx_day_sep_${localDate.year}_${localDate.month}_${localDate.day}',
                          ),
                          label: txDaySeparatorLabel(t.date, DateTime.now()),
                        ),
                        card,
                      ],
                    );
                  },
                ),
              );
            },
          ),
        ),
      ],
    );
  }
}

/// شريط البحث والمرشّحات — يطابق أدوات نسخة الويب.
class _TxFilterBar extends ConsumerStatefulWidget {
  final bool canAdd;
  const _TxFilterBar({required this.canAdd});

  @override
  ConsumerState<_TxFilterBar> createState() => _TxFilterBarState();
}

class _TxFilterBarState extends ConsumerState<_TxFilterBar> {
  late final TextEditingController _q;

  TxPeriodPreset _activePreset = TxPeriodPreset.all;

  @override
  void initState() {
    super.initState();
    _q = TextEditingController(text: ref.read(txFilterProvider).query);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _restorePersistedPeriod();
    });
  }

  Future<void> _restorePersistedPeriod() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(kTxPeriodPresetPrefsKey);
      if (raw == null || raw.isEmpty || raw == 'all') return;
      final current = ref.read(txFilterProvider);
      if (current.from != null || current.to != null) return;
      final preset = TxPeriodPreset.values.firstWhere(
        (p) => p.name == raw,
        orElse: () => TxPeriodPreset.all,
      );
      if (preset == TxPeriodPreset.all) return;
      if (!mounted) return;
      if (preset == TxPeriodPreset.custom) {
        final fromMs = prefs.getInt(kTxCustomFromPrefsKey);
        final toMs = prefs.getInt(kTxCustomToPrefsKey);
        if (fromMs == null || toMs == null) return;
        _activePreset = TxPeriodPreset.custom;
        _set(current.copyWith(
          from: DateTime.fromMillisecondsSinceEpoch(fromMs),
          to: DateTime.fromMillisecondsSinceEpoch(toMs),
        ));
      } else {
        final range = rangeForTxPeriodPreset(preset, DateTime.now());
        _activePreset = preset;
        _set(current.copyWith(from: range.from, to: range.to));
      }
    } catch (e) {
      debugPrint('TxFilterBar._restorePersistedPeriod error: $e');
    }
  }

  Future<void> _persistPeriod(
    TxPeriodPreset preset, {
    DateTime? customFrom,
    DateTime? customTo,
  }) async {
    _activePreset = preset;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(kTxPeriodPresetPrefsKey, preset.name);
      if (preset == TxPeriodPreset.custom &&
          customFrom != null &&
          customTo != null) {
        await prefs.setInt(
          kTxCustomFromPrefsKey,
          customFrom.millisecondsSinceEpoch,
        );
        await prefs.setInt(
          kTxCustomToPrefsKey,
          customTo.millisecondsSinceEpoch,
        );
      } else {
        await prefs.remove(kTxCustomFromPrefsKey);
        await prefs.remove(kTxCustomToPrefsKey);
      }
    } catch (e) {
      debugPrint('TxFilterBar._persistPeriod error: $e');
    }
  }

  void _clearAllFilters() {
    _q.clear();
    _set(const TxFilter());
    _persistPeriod(TxPeriodPreset.all);
  }

  @override
  void dispose() {
    _q.dispose();
    super.dispose();
  }

  void _set(TxFilter f) => ref.read(txFilterProvider.notifier).state = f;

  @override
  Widget build(BuildContext context) {
    final f = ref.watch(txFilterProvider);
    final accounts = ref.watch(allAccountsProvider).valueOrNull ?? [];
    final currencies = ref.watch(currenciesProvider).valueOrNull ?? [];

    final activeFilters = _activeCount(f);
    final isDesktop = isDesktopLayout(context);

    final searchField = TextField(
      controller: _q,
      decoration: InputDecoration(
        hintText: context.tr('بحث بالبيان أو المرجع أو الحساب...'),
        prefixIcon: const Icon(Icons.search, size: 19),
        isDense: true,
        suffixIconConstraints: const BoxConstraints(minHeight: 36),
        suffixIcon: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (f.query.isNotEmpty)
              IconButton(
                tooltip: context.tr('مسح نص البحث'),
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.clear, size: 18),
                onPressed: () {
                  _q.clear();
                  _set(f.copyWith(query: ''));
                },
              ),
            if (f.isActive)
              IconButton(
                tooltip: context.tr('مسح كل الفلاتر'),
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.filter_alt_off_outlined, size: 19),
                color: AppColors.dangerOf(context),
                onPressed: _clearAllFilters,
              ),
            if (!isDesktop)
              Padding(
                padding: const EdgeInsetsDirectional.only(end: 4),
                child: IconButton(
                  key: const ValueKey('tx_embedded_filter_btn'),
                  tooltip: context.tr('تصفية وبحث متقدّم'),
                  visualDensity: VisualDensity.compact,
                  onPressed: () async {
                    final ok = await ensureFeatureUnlocked(context, ref,
                        featureKey: 'advanced_search',
                        featureName: context.tr('البحث الشامل المتقدم'),
                        description:
                            'فلترة عميقة بالحساب والعملة والنوع والفترة '
                            'الزمنية للوصول لأي عملية في ثوانٍ.');
                    if (ok) _openFilters(f, accounts, currencies);
                  },
                  icon: Stack(
                    clipBehavior: Clip.none,
                    children: [
                      Icon(
                        Icons.tune_rounded,
                        size: 20,
                        color: f.isActive
                            ? AppColors.primaryOf(context)
                            : AppColors.text2Of(context),
                      ),
                      if (f.isActive && activeFilters > 0)
                        PositionedDirectional(
                          top: -5,
                          end: -6,
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 4,
                              vertical: 1,
                            ),
                            decoration: BoxDecoration(
                              color: AppColors.primaryOf(context),
                              borderRadius: BorderRadius.circular(999),
                            ),
                            child: Text(
                              '$activeFilters',
                              style: TextStyle(
                                color: Theme.of(context).colorScheme.onPrimary,
                                fontSize: 9.5,
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
      onChanged: (v) => _set(f.copyWith(query: v)),
    );

    if (isDesktop) {
      return DesktopToolbar(
        searchField: searchField,
        filters: [
          OutlinedButton.icon(
            onPressed: () => _pickType(f),
            icon: const Icon(Icons.category_outlined, size: 16),
            label: Text(
              f.type?.label ?? context.tr('كل الأنواع'),
              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700),
            ),
          ),
          OutlinedButton.icon(
            onPressed: () => _pickRange(f),
            icon: const Icon(Icons.date_range_rounded, size: 16),
            label: Text(
              _rangeLabel(f),
              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700),
            ),
          ),
          if (currencies.length > 1)
            OutlinedButton.icon(
              onPressed: () => _pickCurrency(f, currencies),
              icon: const Icon(Icons.currency_exchange_rounded, size: 15),
              label: Text(
                f.currency ?? context.tr('كل العملات'),
                style:
                    const TextStyle(fontSize: 12, fontWeight: FontWeight.w700),
              ),
            ),
          OutlinedButton.icon(
            key: const ValueKey('tx_embedded_filter_btn'),
            onPressed: () async {
              final ok = await ensureFeatureUnlocked(
                context,
                ref,
                featureKey: 'advanced_search',
                featureName: context.tr('البحث الشامل المتقدم'),
                description: 'فلترة عميقة بالحساب والعملة والنوع والفترة '
                    'الزمنية للوصول لأي عملية في ثوانٍ.',
              );
              if (ok) _openFilters(f, accounts, currencies);
            },
            icon: Icon(
              Icons.tune_rounded,
              size: 16,
              color: f.isActive ? AppColors.primaryOf(context) : null,
            ),
            label: Text(
              activeFilters > 0
                  ? '${context.tr('تصفية')} ($activeFilters)'
                  : context.tr('تصفية متقدمة'),
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w700,
                color: f.isActive ? AppColors.primaryOf(context) : null,
              ),
            ),
          ),
          if (f.isActive)
            TextButton.icon(
              onPressed: _clearAllFilters,
              icon: Icon(
                Icons.filter_alt_off_outlined,
                size: 16,
                color: AppColors.dangerOf(context),
              ),
              label: Text(
                context.tr('مسح'),
                style: TextStyle(
                  fontSize: 12,
                  color: AppColors.dangerOf(context),
                ),
              ),
            ),
        ],
        actions: [
          if (widget.canAdd)
            FilledButton.icon(
              key: const ValueKey('tx_add_btn'),
              onPressed: () => openTxForm(context, ref),
              icon: const Icon(Icons.add, size: 18),
              label: Text(context.tr('إضافة عملية')),
            ),
        ],
      );
    }

    return Container(
      color: AppColors.surfaceOf(context),
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
      child: Row(
        children: [
          Expanded(child: searchField),
          if (widget.canAdd) ...[
            const SizedBox(width: 8),
            FilledButton.icon(
              key: const ValueKey('tx_add_btn'),
              onPressed: () => openTxForm(context, ref),
              icon: const Icon(Icons.add, size: 18),
              label: Text(context.tr('إضافة عملية')),
              style: FilledButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
                visualDensity: VisualDensity.compact,
                textStyle: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Future<void> _pickType(TxFilter f) async {
    final v = await showModalBottomSheet<Object>(
      context: context,
      builder: (_) => _SheetList(
        title: 'نوع العملية',
        items: [
          const _SheetItem(value: '', label: 'كل الأنواع'),
          ...OpType.values.map(
            (t) => _SheetItem(value: t, label: t.label),
          ),
        ],
      ),
    );
    if (v == null) return;
    _set(v is OpType ? f.copyWith(type: v) : f.copyWith(clearType: true));
  }

  Future<void> _pickAccount(TxFilter f, List<Account> accounts) async {
    final v = await showModalBottomSheet<Object>(
      context: context,
      builder: (_) => _SheetList(
        title: 'الحساب',
        items: [
          const _SheetItem(value: '', label: 'كل الحسابات'),
          ...accounts.map(
            (a) => _SheetItem(value: a.id!, label: '${a.name} (${a.kind.label})'),
          ),
        ],
      ),
    );
    if (v == null) return;
    _set(v is int ? f.copyWith(accountId: v) : f.copyWith(clearAccount: true));
  }

  Future<void> _pickCurrency(TxFilter f, List<CurrencyDef> curs) async {
    final v = await showModalBottomSheet<Object>(
      context: context,
      builder: (_) => _SheetList(
        title: 'العملة',
        items: [
          const _SheetItem(value: '', label: 'كل العملات'),
          ...curs.map(
            (c) => _SheetItem(value: c.code, label: '${c.symbol}  ${c.name}'),
          ),
        ],
      ),
    );
    if (v == null) return;
    _set(
      v is String && v.isNotEmpty
          ? f.copyWith(currency: v)
          : f.copyWith(clearCurrency: true),
    );
  }

  Future<void> _pickSort(TxFilter f) async {
    final v = await showModalBottomSheet<Object>(
      context: context,
      builder: (_) => _SheetList(
        title: 'الترتيب',
        items: TxSort.values
            .map((s) => _SheetItem(value: s, label: s.label))
            .toList(),
      ),
    );
    if (v is TxSort) _set(f.copyWith(sort: v));
  }

  Future<void> _pickRange(TxFilter f) async {
    final choice = await showModalBottomSheet<TxPeriodPreset>(
      context: context,
      builder: (ctx) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Padding(
                padding: EdgeInsets.all(16),
                child: Text(
                  'اختر النطاق الزمني',
                  style: TextStyle(fontWeight: FontWeight.w800, fontSize: 16),
                ),
              ),
              ListTile(
                leading: const Icon(Icons.today_rounded),
                title: Text(ctx.tr('اليوم فقط')),
                selected: _activePreset == TxPeriodPreset.today,
                onTap: () => Navigator.pop(ctx, TxPeriodPreset.today),
              ),
              ListTile(
                leading: const Icon(Icons.history_rounded),
                title: Text(ctx.tr('يوم أمس')),
                selected: _activePreset == TxPeriodPreset.yesterday,
                onTap: () => Navigator.pop(ctx, TxPeriodPreset.yesterday),
              ),
              ListTile(
                leading: const Icon(Icons.view_week_rounded),
                title: Text(ctx.tr('أسبوعي (آخر 7 أيام)')),
                selected: _activePreset == TxPeriodPreset.weekly,
                onTap: () => Navigator.pop(ctx, TxPeriodPreset.weekly),
              ),
              ListTile(
                leading: const Icon(Icons.calendar_view_month_rounded),
                title: Text(ctx.tr('شهري (الشهر الحالي)')),
                selected: _activePreset == TxPeriodPreset.monthly,
                onTap: () => Navigator.pop(ctx, TxPeriodPreset.monthly),
              ),
              ListTile(
                leading: const Icon(Icons.calendar_today_rounded),
                title: Text(ctx.tr('سنوي (السنة الحالية)')),
                selected: _activePreset == TxPeriodPreset.yearly,
                onTap: () => Navigator.pop(ctx, TxPeriodPreset.yearly),
              ),
              ListTile(
                leading: const Icon(Icons.date_range_rounded),
                title: Text(ctx.tr('فترة مخصصة…')),
                selected: _activePreset == TxPeriodPreset.custom,
                onTap: () => Navigator.pop(ctx, TxPeriodPreset.custom),
              ),
              ListTile(
                leading: const Icon(Icons.clear_all_rounded),
                title: Text(ctx.tr('كل الفترات')),
                selected: _activePreset == TxPeriodPreset.all,
                onTap: () => Navigator.pop(ctx, TxPeriodPreset.all),
              ),
            ],
          ),
        ),
      ),
    );
    if (choice == null) return;
    if (choice == TxPeriodPreset.all) {
      _set(f.copyWith(clearFrom: true, clearTo: true));
      await _persistPeriod(TxPeriodPreset.all);
      return;
    }
    if (choice == TxPeriodPreset.custom) {
      if (!mounted) return;
      final r = await showDateRangePicker(
        context: context,
        firstDate: DateTime(2015),
        lastDate: DateTime(2100),
        initialDateRange: f.from != null && f.to != null
            ? DateTimeRange(start: f.from!, end: f.to!)
            : null,
      );
      if (r == null) return;
      final fromDt = DateTime(r.start.year, r.start.month, r.start.day);
      final toDt = DateTime(r.end.year, r.end.month, r.end.day, 23, 59, 59);
      _set(f.copyWith(from: fromDt, to: toDt));
      await _persistPeriod(
        TxPeriodPreset.custom,
        customFrom: fromDt,
        customTo: toDt,
      );
      return;
    }
    final range = rangeForTxPeriodPreset(choice, DateTime.now());
    _set(f.copyWith(from: range.from, to: range.to));
    await _persistPeriod(choice);
  }

  /// عدد الفلاتر المفعّلة حالياً (يظهر على زر التصفية).
  int _activeCount(TxFilter f) {
    var n = 0;
    if (f.type != null) n++;
    if (f.accountId != null) n++;
    if (f.currency != null) n++;
    if (f.from != null || f.to != null) n++;
    if (f.sort != TxSort.newest) n++;
    return n;
  }

  String _accountLabel(TxFilter f, List<Account> accounts) =>
      f.accountId == null
          ? 'كل الحسابات'
          : (accounts.where((a) => a.id == f.accountId).firstOrNull?.name ??
              'حساب محدد');

  String _rangeLabel(TxFilter f) {
    if (f.from == null && f.to == null) return 'كل الفترات';
    return switch (_activePreset) {
      TxPeriodPreset.today => 'اليوم فقط',
      TxPeriodPreset.yesterday => 'يوم أمس',
      TxPeriodPreset.weekly => 'أسبوعي',
      TxPeriodPreset.monthly => 'شهري',
      TxPeriodPreset.yearly => 'سنوي',
      _ =>
        '${f.from != null ? Fmt.date(f.from!) : '…'} → ${f.to != null ? Fmt.date(f.to!) : '…'}',
    };
  }

  /// نافذة واحدة تجمع كل خيارات الفلترة (النوع/الحساب/العملة/الفترة/الترتيب/مسح).
  Future<void> _openFilters(
    TxFilter f,
    List<Account> accounts,
    List<CurrencyDef> currencies,
  ) async {
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (sheetCtx) {
        Widget tile(
          IconData icon,
          String title,
          String value,
          VoidCallback onTap, {
          bool active = false,
        }) {
          return ListTile(
            leading: Icon(
              icon,
              color: active
                  ? AppColors.primaryOf(sheetCtx)
                  : AppColors.text2Of(sheetCtx),
            ),
            title: Text(
              title,
              style: const TextStyle(fontWeight: FontWeight.w700),
            ),
            subtitle: Text(value),
            trailing: const Icon(
              Icons.chevron_left,
              color: Colors.grey,
              size: 22,
            ),
            onTap: () {
              Navigator.pop(sheetCtx);
              onTap();
            },
          );
        }

        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.all(8),
                child: Text(
                  'تصفية العمليات',
                  style: Theme.of(sheetCtx).textTheme.titleMedium,
                ),
              ),
              const Divider(height: 1),
              tile(
                Icons.category_outlined,
                'نوع العملية',
                f.type?.label ?? 'كل الأنواع',
                () => _pickType(f),
                active: f.type != null,
              ),
              tile(
                Icons.people_alt_outlined,
                'الحساب',
                _accountLabel(f, accounts),
                () => _pickAccount(f, accounts),
                active: f.accountId != null,
              ),
              tile(
                Icons.currency_exchange,
                'العملة',
                f.currency ?? 'كل العملات',
                () => _pickCurrency(f, currencies),
                active: f.currency != null,
              ),
              tile(
                Icons.date_range_outlined,
                'الفترة الزمنية',
                _rangeLabel(f),
                () => _pickRange(f),
                active: f.from != null || f.to != null,
              ),
              tile(
                Icons.sort,
                'الترتيب',
                f.sort.label,
                () => _pickSort(f),
                active: f.sort != TxSort.newest,
              ),
              const Divider(height: 1),
              ListTile(
                leading: Icon(
                  Icons.filter_alt_off_outlined,
                  color: AppColors.dangerOf(sheetCtx),
                ),
                title: Text(
                  sheetCtx.tr('مسح كل الفلاتر'),
                  style: TextStyle(
                    color: AppColors.dangerOf(sheetCtx),
                    fontWeight: FontWeight.w700,
                  ),
                ),
                enabled: f.isActive,
                onTap: () {
                  Navigator.pop(sheetCtx);
                  _clearAllFilters();
                },
              ),
              const SizedBox(height: 8),
            ],
          ),
        );
      },
    );
  }
}

class _SheetItem {
  final Object value;
  final String label;
  const _SheetItem({required this.value, required this.label});
}

class _SheetList extends StatelessWidget {
  final String title;
  final List<_SheetItem> items;
  const _SheetList({required this.title, required this.items});

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.all(16),
            child: Text(
              context.tr(title),
              style: Theme.of(context).textTheme.titleMedium,
            ),
          ),
          const Divider(height: 1),
          Flexible(
            child: ListView.builder(
              shrinkWrap: true,
              itemCount: items.length,
              itemBuilder: (context, i) => ListTile(
                title: Text(context.tr(items[i].label)),
                onTap: () => Navigator.pop(context, items[i].value),
              ),
            ),
          ),
          const SizedBox(height: 8),
        ],
      ),
    );
  }
}

class _Totals extends ConsumerWidget {
  final TxPage page;
  final bool hidden;
  const _Totals({required this.page, required this.hidden});

  Future<void> _pickPeriod(
    BuildContext context,
    WidgetRef ref,
    TxTotalsPeriod current,
  ) async {
    final chosen = await showModalBottomSheet<TxTotalsPeriod>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
              child: Text(
                'فترة إجماليات (وارد / صادر)',
                style: Theme.of(ctx).textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w800,
                    ),
              ),
            ),
            const Divider(height: 1),
            for (final p in TxTotalsPeriod.values)
              ListTile(
                leading: Icon(
                  p == current
                      ? Icons.radio_button_checked_rounded
                      : Icons.radio_button_off_rounded,
                  color: p == current
                      ? AppColors.primaryOf(ctx)
                      : AppColors.text3Of(ctx),
                ),
                title: Text(
                  p.label,
                  style: TextStyle(
                    fontWeight:
                        p == current ? FontWeight.w800 : FontWeight.w600,
                    color: p == current
                        ? AppColors.primaryOf(ctx)
                        : AppColors.textOf(ctx),
                  ),
                ),
                onTap: () => Navigator.pop(ctx, p),
              ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (chosen != null && chosen != current) {
      ref.read(txTotalsPeriodProvider.notifier).state = chosen;
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final period = ref.watch(txTotalsPeriodProvider);
    final rawCodes = {
      ...page.inflowByCurrency.keys,
      ...page.outflowByCurrency.keys,
    }.toList();
    final codes = rawCodes.isEmpty ? const <String>['YER'] : rawCodes;

    return Padding(
      padding: const EdgeInsets.only(top: 10, bottom: 2),
      child: Column(
        children: [
          for (final code in codes) ...[
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Row(
                children: [
                  Expanded(
                    child: StatCard(
                      title:
                          '${context.tr(page.isDeviceScopedTotals ? 'وارد هذا الجهاز' : 'وارد')} ($code) • ${context.tr(period.label)}',
                      value: hidden
                          ? '••••'
                          : Fmt.money(page.inflowByCurrency[code] ?? 0),
                      icon: Icons.south_west,
                      color: AppColors.greenOf(context),
                      onTap: () => _pickPeriod(context, ref, period),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: StatCard(
                      title:
                          '${context.tr(page.isDeviceScopedTotals ? 'صادر هذا الجهاز' : 'صادر')} ($code) • ${context.tr(period.label)}',
                      value: hidden
                          ? '••••'
                          : Fmt.money(page.outflowByCurrency[code] ?? 0),
                      icon: Icons.north_east,
                      color: AppColors.dangerOf(context),
                      onTap: () => _pickPeriod(context, ref, period),
                    ),
                  ),
                ],
              ),
            ),
          ],
          Row(
            children: [
              Text(
                context.tr('${page.items.length} عملية'),
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w700,
                  color: AppColors.text2Of(context),
                ),
              ),
              const Spacer(),
              InkWell(
                borderRadius: BorderRadius.circular(8),
                onTap: () => _pickPeriod(context, ref, period),
                child: Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.calendar_today_rounded,
                        size: 13,
                        color: AppColors.primaryOf(context),
                      ),
                      const SizedBox(width: 4),
                      Text(
                        '${context.tr('الفترة')}: ${context.tr(period.label)}',
                        style: TextStyle(
                          fontSize: 12,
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
        ],
      ),
    );
  }
}

class _DesktopTxTotalsBar extends ConsumerWidget {
  final TxPage page;
  final bool hidden;
  const _DesktopTxTotalsBar({required this.page, required this.hidden});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final period = ref.watch(txTotalsPeriodProvider);
    final rawCodes = {
      ...page.inflowByCurrency.keys,
      ...page.outflowByCurrency.keys,
    }.toList();
    final codes = rawCodes.isEmpty ? const <String>['YER'] : rawCodes;
    final primary = AppColors.primaryOf(context);
    final green = AppColors.greenOf(context);
    final danger = AppColors.dangerOf(context);

    final mainCode = codes.first;
    final inflow = page.inflowByCurrency[mainCode] ?? 0;
    final outflow = page.outflowByCurrency[mainCode] ?? 0;
    final net = inflow - outflow;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        LayoutBuilder(
          builder: (context, constraints) {
            final cards = [
              DesktopHeroStatCard(
                title:
                    '${context.tr(page.isDeviceScopedTotals ? 'وارد هذا الجهاز' : 'إجمالي الوارد')} ($mainCode)',
                value: hidden ? '••••••' : Fmt.money(inflow),
                caption: context.tr(period.label),
                icon: Icons.south_west_rounded,
                color: green,
              ),
              DesktopHeroStatCard(
                title:
                    '${context.tr(page.isDeviceScopedTotals ? 'صادر هذا الجهاز' : 'إجمالي الصادر')} ($mainCode)',
                value: hidden ? '••••••' : Fmt.money(outflow),
                caption: context.tr(period.label),
                icon: Icons.north_east_rounded,
                color: danger,
              ),
              DesktopHeroStatCard(
                title: '${context.tr('الصافي')} ($mainCode)',
                value: hidden ? '••••••' : Fmt.money(net),
                caption: '${page.items.length} ${context.tr('عملية')}',
                icon: Icons.account_balance_rounded,
                color: net >= 0 ? primary : danger,
              ),
            ];
            if (constraints.maxWidth >= 720) {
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
        ),
        if (codes.length > 1) ...[
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              for (final code in codes.skip(1))
                DesktopStatusBadge(
                  label:
                      '$code · ${context.tr('وارد')}: ${hidden ? '••••' : Fmt.money(page.inflowByCurrency[code] ?? 0)} | ${context.tr('صادر')}: ${hidden ? '••••' : Fmt.money(page.outflowByCurrency[code] ?? 0)}',
                  color: primary,
                ),
            ],
          ),
        ],
      ],
    );
  }
}

class _DesktopTransactionsTable extends ConsumerWidget {
  final TxPage page;
  final bool hidden;
  const _DesktopTransactionsTable({required this.page, required this.hidden});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final isOwner = ref.watch(isOwnerProvider).valueOrNull ?? true;
    final wsMode =
        ref.watch(workspaceModeProvider).valueOrNull ?? 'standalone';
    final me = ref.watch(currentUserProvider).valueOrNull;
    final devRole = ref.watch(deviceRoleProvider).valueOrNull?.role;
    final restrictedMember = isRestrictedWorkspaceMember(
      workspaceMode: wsMode,
      isOwner: isOwner,
      user: me,
      deviceRole: devRole,
    );
    final perms = ref.read(effectivePermissionsProvider).valueOrNull;
    final canEditTx = !restrictedMember;
    final selfEditGraceMin =
        ref.watch(memberSelfEditGraceMinutesProvider).valueOrNull ??
            kDefaultMemberSelfEditGraceMinutes;
    final currentUserId = me?.id;
    final canDeleteTx = !restrictedMember &&
        (perms?.canDeleteTx ?? (me?.can('delete_tx') ?? false));
    final cashCustomer = context.tr('عميل نقدي');
    final period = ref.watch(txTotalsPeriodProvider);

    return DesktopDataTable(
      horizontalPadding: 14,
      rowMinHeight: 48,
      headerBar: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        child: Row(
          children: [
            Icon(Icons.table_rows_rounded,
                size: 18, color: AppColors.primaryOf(context)),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                '${context.tr('جدول العمليات')} (${page.items.length})',
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w900,
                  color: AppColors.textOf(context),
                ),
              ),
            ),
            PopupMenuButton<TxTotalsPeriod>(
              tooltip: context.tr('تغيير فترة الإجماليات'),
              onSelected: (p) =>
                  ref.read(txTotalsPeriodProvider.notifier).state = p,
              itemBuilder: (_) => [
                for (final p in TxTotalsPeriod.values)
                  PopupMenuItem(
                    value: p,
                    child: Text(context.tr(p.label)),
                  ),
              ],
              child: DesktopStatusBadge(
                label: '${context.tr('الفترة')}: ${context.tr(period.label)}',
                icon: Icons.calendar_today_rounded,
                color: AppColors.primaryOf(context),
              ),
            ),
          ],
        ),
      ),
      columns: const [
        DesktopTableColumn(
          label: '#',
          minWidth: 38,
          flex: 1,
          alignment: Alignment.center,
        ),
        DesktopTableColumn(
          label: 'التاريخ والوقت',
          minWidth: 126,
          flex: 2,
          alignment: AlignmentDirectional.centerStart,
        ),
        DesktopTableColumn(
          label: 'النوع',
          minWidth: 92,
          flex: 2,
          alignment: Alignment.center,
        ),
        DesktopTableColumn(
          label: 'الحساب / الطرف',
          minWidth: 140,
          flex: 3,
          alignment: AlignmentDirectional.centerStart,
        ),
        DesktopTableColumn(
          label: 'البيان / الأصناف',
          minWidth: 150,
          flex: 3,
          alignment: AlignmentDirectional.centerStart,
        ),
        DesktopTableColumn(
          label: 'المبلغ',
          minWidth: 108,
          flex: 2,
          alignment: AlignmentDirectional.centerEnd,
        ),
        DesktopTableColumn(
          label: 'المنفذ',
          minWidth: 96,
          flex: 2,
          alignment: Alignment.center,
        ),
        DesktopTableColumn(
          label: 'إجراءات',
          minWidth: 132,
          flex: 2,
          alignment: Alignment.center,
        ),
      ],
      rows: [
        for (var idx = 0; idx < page.items.length; idx++)
          () {
            final t = page.items[idx];
            final txId = t.id;
            final account = t.type == OpType.transfer
                ? page.accounts[t.fromId]
                : page.accounts[t.accountId];
            final toAccount = page.accounts[t.toId];
            final isTransfer = t.type == OpType.transfer;
            final customCust = t.customCustomerName ?? '';
            final defaultParty =
                customCust.isNotEmpty ? customCust : cashCustomer;
            final partyName = isTransfer
                ? '${account?.name.trim().isNotEmpty == true ? account!.name : cashCustomer} ← ${toAccount?.name.trim().isNotEmpty == true ? toAccount!.name : cashCustomer}'
                : (account?.name.trim().isNotEmpty == true
                    ? account!.name
                    : defaultParty);
            final cleanItems = Fmt.stripInternalTags(
              (txId != null ? page.itemsSummaryByTxId[txId] : null) ?? '',
            );
            final cleanDesc = Fmt.stripInternalTags(t.description);
            final details = cleanItems.isNotEmpty
                ? cleanItems
                : (cleanDesc.isNotEmpty ? cleanDesc : context.tr(t.type.label));
            final executor =
                ((txId != null ? page.executorByTxId[txId] : null) ??
                        t.cashierName)
                    .trim();
            final group = opGroup(t.type);
            final color = switch (group) {
              'inflow' => AppColors.greenOf(context),
              'outflow' => AppColors.dangerOf(context),
              'receivable' => AppColors.infoOf(context),
              'payable' => AppColors.accentOf(context),
              _ => AppColors.violetOf(context),
            };

            return DesktopTableRowData(
              onTap: () => showTxDetails(
                context,
                ref,
                tx: t,
                account: account,
                toAccount: toAccount,
              ),
              cells: [
                Text(
                  '${idx + 1}',
                  style: desktopTabularStyle(
                    context,
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: AppColors.text3Of(context),
                  ),
                ),
                Text(
                  '${Fmt.date(t.date)} · ${Fmt.clock(t.createdAt)}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: desktopTabularStyle(
                    context,
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    color: AppColors.text2Of(context),
                  ),
                ),
                DesktopStatusBadge(
                  label: context.tr(t.type.label),
                  color: color,
                ),
                Text(
                  partyName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w800,
                    color: AppColors.textOf(context),
                  ),
                ),
                Text(
                  details,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    color: AppColors.text2Of(context),
                  ),
                ),
                Text(
                  hidden ? '••••' : '${Fmt.money(t.amount)} ${t.currency}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: desktopTabularStyle(
                    context,
                    fontSize: 13,
                    fontWeight: FontWeight.w900,
                    color: color,
                  ),
                ),
                Text(
                  executor.isEmpty ? '—' : executor,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w700,
                    color: AppColors.text3Of(context),
                  ),
                ),
                Wrap(
                  spacing: 2,
                  runSpacing: 2,
                  alignment: WrapAlignment.center,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    IconButton(
                      style: IconButton.styleFrom(
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        minimumSize: const Size(26, 26),
                        padding: EdgeInsets.zero,
                      ),
                      tooltip: context.tr('عرض'),
                      onPressed: () => showTxDetails(
                        context,
                        ref,
                        tx: t,
                        account: account,
                        toAccount: toAccount,
                      ),
                      icon: Icon(
                        Icons.visibility_outlined,
                        size: 16,
                        color: AppColors.infoOf(context),
                      ),
                    ),
                    if (canEditTx ||
                        (currentUserId != null &&
                            t.createdByUserId == currentUserId &&
                            selfEditGraceMin > 0 &&
                            !kSelfEditBlockedDocKinds.contains(
                                t.docKind.trim().toLowerCase()) &&
                            (t.originalTxId ?? '').trim().isEmpty))
                      IconButton(
                        style: IconButton.styleFrom(
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          minimumSize: const Size(26, 26),
                          padding: EdgeInsets.zero,
                        ),
                        tooltip: context.tr('تعديل'),
                        onPressed: () => openTxForm(context, ref, existing: t),
                        icon: Icon(
                          Icons.edit_outlined,
                          size: 16,
                          color: AppColors.primaryOf(context),
                        ),
                      ),
                    IconButton(
                      style: IconButton.styleFrom(
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        minimumSize: const Size(26, 26),
                        padding: EdgeInsets.zero,
                      ),
                      tooltip: context.tr('واتساب / سند'),
                      onPressed: () => TxShare.sendNow(context, ref, tx: t),
                      icon: Icon(
                        Icons.send_rounded,
                        size: 15,
                        color: AppColors.greenOf(context),
                      ),
                    ),
                    if (canDeleteTx && t.id != null)
                      IconButton(
                        style: IconButton.styleFrom(
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          minimumSize: const Size(26, 26),
                          padding: EdgeInsets.zero,
                        ),
                        tooltip: context.tr('حذف'),
                        onPressed: () async {
                          final ok = await confirmDialog(
                            context,
                            title: 'حذف عملية',
                            message:
                                'سيُحذف السجل ويُحدَّث رصيد الحساب تلقائيًا. هل تريد المتابعة؟',
                            danger: true,
                          );
                          if (ok == true) {
                            final repo = ref.read(repoProvider);
                            final container = ProviderScope.containerOf(
                              context,
                              listen: false,
                            );
                            await repo.deleteTx(t.id!);
                            final trashId = await repo.latestTrashIdForStore(
                              'transactions',
                            );
                            container.read(refreshProvider.notifier).state++;
                            if (context.mounted) {
                              if (trashId != null) {
                                showUndoDeleteSnack(
                                  context,
                                  message: 'تم حذف العملية وتحديث الرصيد',
                                  onUndo: () async {
                                    await repo.restoreFromTrash(trashId);
                                    container
                                        .read(refreshProvider.notifier)
                                        .state++;
                                  },
                                );
                              } else {
                                showSnack(
                                  context,
                                  'تم حذف العملية وتحديث الرصيد',
                                );
                              }
                            }
                          }
                        },
                        icon: Icon(
                          Icons.delete_outline,
                          size: 16,
                          color: AppColors.dangerOf(context),
                        ),
                      ),
                  ],
                ),
              ],
            );
          }(),
      ],
    );
  }
}

class _TxCard extends ConsumerWidget {
  final int index;
  final Tx tx;
  final Account? account;
  final Account? toAccount;
  final bool hidden;
  final String itemsSummary;
  final String executorName;
  const _TxCard({
    this.index = 0,
    required this.tx,
    required this.account,
    required this.toAccount,
    required this.hidden,
    this.itemsSummary = '',
    this.executorName = '',
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final isTransfer = tx.type == OpType.transfer;
    final group = opGroup(tx.type);
    final color = switch (group) {
      'inflow' => AppColors.greenOf(context),
      'outflow' => AppColors.dangerOf(context),
      'receivable' => AppColors.infoOf(context),
      'payable' => AppColors.accentOf(context),
      _ => AppColors.violetOf(context),
    };

    final cashCustomer = context.tr('عميل نقدي');
    final customCustName = tx.customCustomerName ?? '';
    final defaultNonTransferParty =
        customCustName.isNotEmpty ? customCustName : cashCustomer;
    final title = isTransfer
        ? '${account?.name.trim().isNotEmpty == true ? account!.name : cashCustomer}  ←  ${toAccount?.name.trim().isNotEmpty == true ? toAccount!.name : cashCustomer}'
        : (account?.name.trim().isNotEmpty == true
            ? account!.name
            : defaultNonTransferParty);

    final isDark = Theme.of(context).brightness == Brightness.dark;
    final cardBg = index.isEven
        ? (isDark ? const Color(0xFF1E293B) : Colors.white)
        : (isDark ? const Color(0xFF132A2E) : const Color(0xFFE6F7F5));

    final cleanItemsSummary = Fmt.stripInternalTags(itemsSummary);
    final cleanDescription = Fmt.stripInternalTags(tx.description);
    final hasItemsSummary = cleanItemsSummary.isNotEmpty;
    final detailsLine = hasItemsSummary
        ? cleanItemsSummary
        : (cleanDescription.isNotEmpty
            ? cleanDescription
            : context.tr(tx.type.label));
    final cleanExecutor = executorName.trim();

    return Card(
      color: cardBg,
      surfaceTintColor: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: () => _menu(context, ref),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          child: Row(
            children: [
              Container(
                width: 38,
                height: 38,
                decoration: BoxDecoration(
                  color: color.withValues(alpha: .12),
                  borderRadius: BorderRadius.circular(10),
                ),
                alignment: Alignment.center,
                child: Text(tx.type.icon, style: const TextStyle(fontSize: 17)),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontWeight: FontWeight.w700,
                              fontSize: 14,
                            ),
                          ),
                        ),
                        if (tx.image.trim().isNotEmpty ||
                            tx.attachment.trim().isNotEmpty) ...[
                          const SizedBox(width: 5),
                          InkWell(
                            onTap: () => showReceiptPreview(
                              context,
                              ref,
                              tx: tx,
                              account: account,
                            ),
                            borderRadius: BorderRadius.circular(8),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 3, vertical: 2),
                              child: Icon(
                                Icons.photo_outlined,
                                size: 15,
                                color: AppColors.primaryOf(context),
                              ),
                            ),
                          ),
                        ],
                        const SizedBox(width: 5),
                        _buildCompactSyncBadge(context, ref),
                      ],
                    ),
                    const SizedBox(height: 2.5),
                    Row(
                      children: [
                        Pill(tx.type.label, color: color),
                        const SizedBox(width: 6),
                        Flexible(
                          child: Text(
                            '${Fmt.date(tx.date)} · ${Fmt.clock(tx.createdAt)}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11,
                              color: AppColors.text3Of(context),
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 3.5),
                    // سطر نظيف وغير مزدحم يعرض ملخص أصناف الفاتورة (أو البيان) بجانب اسم الجهاز/الموظف المنفذ.
                    Row(
                      children: [
                        Icon(
                          hasItemsSummary
                              ? Icons.shopping_bag_outlined
                              : Icons.notes_rounded,
                          size: 13,
                          color: AppColors.text2Of(context),
                        ),
                        const SizedBox(width: 4),
                        Expanded(
                          child: Text(
                            detailsLine,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                              color: AppColors.text2Of(context),
                            ),
                          ),
                        ),
                        if (cleanExecutor.isNotEmpty) ...[
                          const SizedBox(width: 6),
                          Icon(
                            Icons.person_outline_rounded,
                            size: 12.5,
                            color: AppColors.text3Of(context),
                          ),
                          const SizedBox(width: 3),
                          ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 105),
                            child: Text(
                              cleanExecutor,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w700,
                                color: AppColors.text3Of(context),
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Text(
                    hidden ? '••••' : Fmt.money(tx.amount),
                    style: TextStyle(
                      fontWeight: FontWeight.w800,
                      fontSize: 14.5,
                      color: AppColors.textOf(context),
                    ),
                  ),
                  const SizedBox(height: 1.5),
                  Text(
                    tx.currency,
                    style: TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w700,
                      color: AppColors.text3Of(context),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// (المتطلب 3) شارة مزامنة صادقة:
  /// - للمالك مع متتبع تسليم لأكثر من جهاز: يعرض العداد الفعلي `✓ X/Y` عند اكتمال الكل فقط.
  /// - للعضو (أو بلا متتبع تسليم للأقران / devices <= 1): يمنع عرض `✓ 1/1` مضللة،
  ///   ويعرض `مرفوع للسحابة` أو `بانتظار الرفع` أو `فشل الرفع`.
  Widget _buildCompactSyncBadge(BuildContext context, WidgetRef ref) {
    final mode = ref.watch(workspaceModeProvider).value ?? 'standalone';
    final isOwner = ref.watch(isOwnerProvider).value ?? (mode == 'host');
    final badges =
        isOwner ? ref.watch(txDeliveryBadgesProvider).valueOrNull : null;
    final b = badges?['${tx.id}'];
    final devices = ref.watch(devicesProvider).valueOrNull ?? const [];
    final state = computeCompactTxSyncBadgeState(
      mode: mode,
      isOwner: isOwner,
      txSyncState: tx.syncState,
      txStatus: tx.status,
      rosterDeviceCount: devices.length,
      trackerBadge: b,
    );

    final badgeColor = state.isFailed
        ? Colors.red.shade700
        : (state.isComplete
            ? Colors.green.shade700
            : (state.isUploadedOnly
                ? const Color(0xFF0284C7)
                : Colors.amber.shade900));

    final IconData? iconData = state.isFailed
        ? Icons.error_outline_rounded
        : (state.isComplete
            ? null
            : (state.isUploadedOnly
                ? Icons.cloud_done_outlined
                : Icons.hourglass_top_rounded));

    final showIconOnly = !state.hasTracker && iconData != null;
    final pill = showIconOnly
        ? Container(
            key: ValueKey('tx_compact_sync_badge_${tx.id ?? index}'),
            width: 20,
            height: 20,
            decoration: BoxDecoration(
              color: badgeColor.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(6),
              border: Border.all(color: badgeColor.withValues(alpha: 0.28)),
            ),
            child: Icon(
              iconData,
              size: 12,
              color: badgeColor,
            ),
          )
        : Container(
            key: ValueKey('tx_compact_sync_badge_${tx.id ?? index}'),
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
            decoration: BoxDecoration(
              color: badgeColor.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: badgeColor.withValues(alpha: 0.32)),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (iconData != null) ...[
                  Icon(
                    iconData,
                    size: 11,
                    color: badgeColor,
                  ),
                  const SizedBox(width: 3),
                ],
                Text(
                  context.tr(state.text),
                  style: TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w800,
                    color: badgeColor,
                  ),
                ),
              ],
            ),
          );

    if (state.hasTracker && b != null) {
      return InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: () => _showDeliveryDetailsSheet(context, b),
        child: pill,
      );
    }
    if (state.tooltip != null && state.tooltip!.isNotEmpty) {
      return Tooltip(
        message: context.tr(state.tooltip!),
        child: pill,
      );
    }
    return pill;
  }

  Future<void> _showDeliveryDetailsSheet(
    BuildContext context,
    TxDeliveryBadge badge,
  ) async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) {
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Center(
                  child: Container(
                    width: 40,
                    height: 4,
                    decoration: BoxDecoration(
                      color: AppColors.text3Of(ctx).withValues(alpha: 0.35),
                      borderRadius: BorderRadius.circular(4),
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Icon(
                      badge.all
                          ? Icons.verified_rounded
                          : Icons.cloud_sync_rounded,
                      color: badge.all
                          ? Colors.green.shade600
                          : Colors.amber.shade800,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            'حالة استلام العملية على أجهزة المنشأة',
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                          Text(
                            'تم الاستلام في ${badge.delivered} من أصل ${badge.total} أجهزة مسجلة في الروستر',
                            style: TextStyle(
                              fontSize: 12,
                              color: AppColors.text3Of(ctx),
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
                        color: (badge.all
                                ? Colors.green.shade600
                                : Colors.amber.shade800)
                            .withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(14),
                      ),
                      child: Text(
                        '${badge.delivered}/${badge.total}',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w800,
                          color: badge.all
                              ? Colors.green.shade700
                              : Colors.amber.shade900,
                        ),
                      ),
                    ),
                  ],
                ),
                const Divider(height: 20),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 360),
                  child: ListView.separated(
                    shrinkWrap: true,
                    itemCount: badge.peers.length,
                    separatorBuilder: (_, __) => const Divider(height: 1),
                    itemBuilder: (ctx, i) {
                      final p = badge.peers[i];
                      final parsedReceived =
                          DateTime.tryParse(p.receivedAt.trim());
                      final timeText = parsedReceived != null
                          ? Fmt.clock(parsedReceived)
                          : '';
                      final statusLabel = p.delivered
                          ? 'تم الاستلام${timeText.isNotEmpty ? ' $timeText' : ''}'
                          : 'بانتظار الاتصال';
                      final statusColor = p.delivered
                          ? Colors.green.shade700
                          : Colors.amber.shade900;
                      return ListTile(
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 4,
                          vertical: 2,
                        ),
                        leading: CircleAvatar(
                          radius: 18,
                          backgroundColor: (p.isOwner
                                  ? AppColors.primaryOf(ctx)
                                  : AppColors.infoOf(ctx))
                              .withValues(alpha: 0.12),
                          child: Icon(
                            p.isOwner
                                ? Icons.admin_panel_settings_rounded
                                : Icons.smartphone_rounded,
                            size: 18,
                            color: p.isOwner
                                ? AppColors.primaryOf(ctx)
                                : AppColors.infoOf(ctx),
                          ),
                        ),
                        title: Text(
                          p.deviceName,
                          style: const TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        subtitle: Text(
                          [
                            if (p.isOwner) 'جهاز المدير' else 'جهاز عضو',
                            if (p.isCreator) 'منشئ العملية',
                          ].join(' · '),
                          style: TextStyle(
                            fontSize: 11.5,
                            color: AppColors.text3Of(ctx),
                          ),
                        ),
                        trailing: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 4,
                          ),
                          decoration: BoxDecoration(
                            color: statusColor.withValues(alpha: 0.12),
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(
                              color: statusColor.withValues(alpha: 0.3),
                            ),
                          ),
                          child: Text(
                            statusLabel,
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w800,
                              color: statusColor,
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Future<void> _menu(BuildContext context, WidgetRef ref) async {
    final isOwner = ref.read(isOwnerProvider).valueOrNull ?? true;
    final wsMode = ref.read(workspaceModeProvider).valueOrNull ?? 'standalone';
    final me = ref.read(currentUserProvider).valueOrNull;
    final devRole = ref.read(deviceRoleProvider).valueOrNull?.role;
    final restrictedMember = isRestrictedWorkspaceMember(
      workspaceMode: wsMode,
      isOwner: isOwner,
      user: me,
      deviceRole: devRole,
    );
    final perms = ref.read(effectivePermissionsProvider).valueOrNull;
    final selfEditGraceMin =
        ref.read(memberSelfEditGraceMinutesProvider).valueOrNull ??
            kDefaultMemberSelfEditGraceMinutes;
    final canSelfEdit = me?.id != null &&
        tx.createdByUserId == me!.id &&
        selfEditGraceMin > 0 &&
        !kSelfEditBlockedDocKinds.contains(tx.docKind.trim().toLowerCase()) &&
        (tx.originalTxId ?? '').trim().isEmpty;
    final canEditTx = !restrictedMember || canSelfEdit;
    final canDeleteTx = !restrictedMember &&
        (perms?.canDeleteTx ?? (me?.can('delete_tx') ?? false));
    final cashLabel = context.tr('عميل نقدي');
    final partyTitle = tx.type == OpType.transfer
        ? '${account?.name ?? cashLabel} ← ${toAccount?.name ?? cashLabel}'
        : (account?.name.trim().isNotEmpty == true
            ? account!.name
            : ((tx.customCustomerName ?? '').isNotEmpty
                ? tx.customCustomerName!
                : cashLabel));
    final action = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (sheetCtx) {
        Widget quickBtn({
          required String value,
          required IconData icon,
          required String label,
          required Color color,
        }) {
          return Expanded(
            child: Material(
              color: color.withValues(alpha: 0.1),
              borderRadius: BorderRadius.circular(12),
              child: InkWell(
                borderRadius: BorderRadius.circular(12),
                onTap: () => Navigator.pop(sheetCtx, value),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 4),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(icon, color: color, size: 22),
                      const SizedBox(height: 4),
                      Text(
                        context.tr(label),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w800,
                          color: color,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          );
        }

        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 0, 14, 12),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          partyTitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        hidden
                            ? '••••'
                            : '${Fmt.money(tx.amount)} ${tx.currency}',
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w900,
                          color: AppColors.primaryOf(sheetCtx),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    quickBtn(
                      value: 'view',
                      icon: Icons.visibility_outlined,
                      label: 'عرض',
                      color: AppColors.infoOf(sheetCtx),
                    ),
                    if (canEditTx) ...[
                      const SizedBox(width: 8),
                      quickBtn(
                        value: 'edit',
                        icon: Icons.edit_outlined,
                        label: 'تعديل',
                        color: AppColors.primaryOf(sheetCtx),
                      ),
                    ],
                    const SizedBox(width: 8),
                    quickBtn(
                      value: 'send',
                      icon: Icons.send_rounded,
                      label: 'واتساب',
                      color: AppColors.greenOf(sheetCtx),
                    ),
                    const SizedBox(width: 8),
                    quickBtn(
                      value: 'image',
                      icon: Icons.image_outlined,
                      label: 'الإيصال',
                      color: const Color(0xFFD97706),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                const Divider(height: 12),
                ListTile(
                  dense: true,
                  leading: const Icon(Icons.copy_all_outlined),
                  title: Text(context.tr('تكرار العملية')),
                  onTap: () => Navigator.pop(sheetCtx, 'copy'),
                ),
                if (canDeleteTx)
                  ListTile(
                    dense: true,
                    leading: Icon(
                      Icons.delete_outline,
                      color: AppColors.dangerOf(sheetCtx),
                    ),
                    title: Text(
                      context.tr('حذف العملية'),
                      style: TextStyle(
                        color: AppColors.dangerOf(sheetCtx),
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    onTap: () => Navigator.pop(sheetCtx, 'delete'),
                  ),
              ],
            ),
          ),
        );
      },
    );
    if (action == null || !context.mounted) return;

    switch (action) {
      case 'view':
        await showTxDetails(context, ref,
            tx: tx, account: account, toAccount: toAccount);
      case 'edit':
        await openTxForm(context, ref, existing: tx);
      case 'copy':
        await openTxForm(context, ref, existing: tx, isCopy: true);
      case 'send':
        // إعادة الإرسال تسلك المسار نفسه تمامًا كعملية جديدة.
        await TxShare.sendNow(context, ref, tx: tx);
      case 'image':
        await showReceiptPreview(context, ref, tx: tx);
      case 'delete':
        final ok = await confirmDialog(
          context,
          title: 'حذف عملية',
          message:
              'سيُحذف السجل ويُحدَّث رصيد الحساب تلقائيًا. هل تريد المتابعة؟',
          danger: true,
        );
        if (ok == true) {
          final repo = ref.read(repoProvider);
          final container = ProviderScope.containerOf(
            context,
            listen: false,
          );
          await repo.deleteTx(tx.id!);
          final trashId = await repo.latestTrashIdForStore('transactions');
          container.read(refreshProvider.notifier).state++;
          if (context.mounted) {
            if (trashId != null) {
              showUndoDeleteSnack(
                context,
                message: 'تم حذف العملية وتحديث الرصيد',
                onUndo: () async {
                  await repo.restoreFromTrash(trashId);
                  container.read(refreshProvider.notifier).state++;
                },
              );
            } else {
              showSnack(context, 'تم حذف العملية وتحديث الرصيد');
            }
          }
        }
    }
  }
}

/// نافذة «عرض العملية»: بطاقة تفاصيل وافية واحترافية لسجل المبيعات والعمليات المالية —
/// تعرض بيانات الطرف (اسم العميل، الهاتف، نوع الحساب)، الملخص المالي المفصل
/// (إجمالي الفاتورة، الخصم، المبلغ المدفوع، المتبقي كمديونية)، جدول الأصناف،
/// وأزرار إجرائية سريعة (طباعة الفاتورة، مشاركة واتساب، عرض الإيصال كصورة).
Future<void> showTxDetails(
  BuildContext context,
  WidgetRef ref, {
  required Tx tx,
  Account? account,
  Account? toAccount,
}) async {
  final repo = ref.read(repoProvider);
  final resolvedAccount = account ??
      (tx.accountId != null ? await repo.account(tx.accountId!) : null);
  final items = tx.id != null
      ? await repo.transactionItems(tx.id!)
      : const <InvoiceLine>[];
  final execDeviceName = await repo.txCreatorDeviceName(tx.id);
  if (!context.mounted) return;

  final isTransfer = tx.type == OpType.transfer;
  final isCashSale = tx.type == OpType.revenue;
  final isCreditOrPartial = tx.type == OpType.debit;
  final group = opGroup(tx.type);
  final color = switch (group) {
    'inflow' => AppColors.greenOf(context),
    'outflow' => AppColors.dangerOf(context),
    'receivable' => AppColors.infoOf(context),
    'payable' => AppColors.accentOf(context),
    _ => AppColors.violetOf(context),
  };

  // استخراج قيم الخصم والمدفوع والمتبقي من ملاحظات الفاتورة أو حسابها
  String? paidValStr;
  String? remainValStr;
  String? discountValStr;
  for (final l in tx.notes.split('\n')) {
    final t = Fmt.stripInternalTags(l);
    if (t.isEmpty) continue;
    if (t.startsWith('المبلغ المدفوع:')) {
      paidValStr = t.substring('المبلغ المدفوع:'.length).trim();
    } else if (t.startsWith('المبلغ المتبقي:')) {
      remainValStr = t.substring('المبلغ المتبقي:'.length).trim();
    } else if (t.startsWith('المتبقي:')) {
      remainValStr = t.substring('المتبقي:'.length).trim();
    } else if (t.startsWith('الخصم:')) {
      discountValStr = t.substring('الخصم:'.length).trim();
    }
  }

  final itemsSubtotal =
      items.fold<double>(0.0, (sum, line) => sum + line.total);
  final inferredDiscount =
      (items.isNotEmpty && itemsSubtotal > tx.amount)
          ? (itemsSubtotal - tx.amount)
          : 0.0;
  final invoiceTotal =
      items.isNotEmpty && itemsSubtotal > tx.amount ? itemsSubtotal : tx.amount;

  final String discountDisplay = discountValStr ??
      '${Fmt.money(inferredDiscount)} ${tx.currency}';
  final String paidDisplay = paidValStr ??
      (isCashSale
          ? '${Fmt.money(tx.amount)} ${tx.currency}'
          : (isCreditOrPartial ? '0.00 ${tx.currency}' : '${Fmt.money(tx.amount)} ${tx.currency}'));
  final String remainDisplay = remainValStr ??
      (isCashSale
          ? '0.00 ${tx.currency}'
          : (isCreditOrPartial ? '${Fmt.money(tx.amount)} ${tx.currency}' : '0.00 ${tx.currency}'));

  final customCustName = tx.customCustomerName ?? '';
  final partyName = resolvedAccount?.name.trim().isNotEmpty == true
      ? resolvedAccount!.name
      : (customCustName.isNotEmpty
          ? customCustName
          : (isCashSale ? 'عميل نقدي' : 'غير محدد'));
  final partyPhone = resolvedAccount?.phone.trim().isNotEmpty == true
      ? resolvedAccount!.phone
      : 'غير مسجل';
  final partyKindLabel = resolvedAccount != null
      ? resolvedAccount.kind.label
      : (isCashSale ? 'عميل نقدي (مدفوع نقداً)' : tx.accountKind.label);

  final paymentBadgeText = isCashSale
      ? 'مدفوع نقداً'
      : (tx.type == OpType.inflow || tx.type == OpType.credit
          ? 'له (سند قبض)'
          : (isCreditOrPartial ? 'عليه (ذمة آجلة)' : tx.type.label));
  final paymentBadgeColor = (isCashSale ||
          tx.type == OpType.inflow ||
          tx.type == OpType.credit)
      ? AppColors.greenOf(context)
      : AppColors.dangerOf(context);

  Future<void> printInvoice() async {
    try {
      final st = await repo.settings();
      final orgName = st['businessName']?.trim().isNotEmpty == true
          ? st['businessName']!
          : 'متجري';
      final orgPhone = (st['phone'] ?? '').trim().isNotEmpty
          ? st['phone']!.trim()
          : (st['whatsapp'] ?? '').trim();
      final footer = st['voucherFooter']?.trim().isNotEmpty == true
          ? st['voucherFooter']!
          : 'شكراً لتعاملكم معنا';
      final logoPath =
          (st['logo'] ?? st['logoPath'] ?? st['account.photoPath'] ?? '')
              .trim();
      final logoBase64 =
          (st['org.icon.b64'] ?? st['logoBase64'] ?? '').trim();
      final stamp = await featureNeedsStamp(ref, Feature.reportsExport);
      final sellerIdentity = (st['profile.owner_name'] ??
              st['sync.deviceName'] ??
              st['account.name'] ??
              tx.cashierName)
          .trim();
      final orgActivity = (st['businessActivity'] ?? '').trim();
      final orgAddress =
          (st['address'] ?? st['businessAddress'] ?? st['orgAddress'] ?? '')
              .trim();
      bool isPaid = false;
      try {
        isPaid = (await ref.read(subscriptionProvider.future)).isSubscribed;
      } catch (_) {}
      final built = await buildThermalInvoiceDocument(
        tx: tx,
        account: resolvedAccount,
        lines: items,
        orgName: orgName,
        orgPhone: orgPhone,
        orgAddress: orgAddress,
        orgActivity: orgActivity,
        footer: footer,
        sellerOrDevice: sellerIdentity,
        logoPath: logoPath,
        logoBase64: logoBase64,
        stamp: stamp,
        isPaidSubscription: isPaid,
      );
      await Printing.layoutPdf(
        onLayout: (format) async => built.bytes,
        name: 'Invoice_${tx.reference.isEmpty ? tx.id : tx.reference}',
      );
    } catch (e) {
      if (context.mounted) {
        showSnack(context, 'تعذر فتح الطباعة: $e', error: true);
      }
    }
  }

  await showDialog<void>(
    context: context,
    builder: (ctx) => Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 20),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 520),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 14),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // رأس البطاقة
              Row(
                children: [
                  Container(
                    width: 44,
                    height: 44,
                    decoration: BoxDecoration(
                      color: color.withValues(alpha: .12),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    alignment: Alignment.center,
                    child:
                        Text(tx.type.icon, style: const TextStyle(fontSize: 20)),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          isCashSale
                              ? 'فاتورة نقدية مدفوعة'
                              : 'تفاصيل الفاتورة والعملية',
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w800,
                            color: color,
                          ),
                        ),
                        Text(
                          '${tx.reference.isNotEmpty ? 'مرجع #${tx.reference} · ' : ''}${Fmt.dateTime(tx.date)}',
                          style: TextStyle(
                            fontSize: 11.5,
                            color: AppColors.text3Of(ctx),
                          ),
                        ),
                      ],
                    ),
                  ),
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    decoration: BoxDecoration(
                      color: paymentBadgeColor.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(20),
                      border: Border.all(
                        color: paymentBadgeColor.withValues(alpha: 0.4),
                      ),
                    ),
                    child: Text(
                      paymentBadgeText,
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w800,
                        color: paymentBadgeColor,
                      ),
                    ),
                  ),
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    onPressed: () => Navigator.pop(ctx),
                    icon: const Icon(Icons.close, size: 20),
                  ),
                ],
              ),
              const Divider(height: 18),
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      // 1. بيانات الطرف
                      Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: Theme.of(ctx)
                              .colorScheme
                              .surfaceContainerHighest
                              .withValues(alpha: 0.45),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(
                            color: Theme.of(ctx)
                                .dividerColor
                                .withValues(alpha: 0.25),
                          ),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Icon(Icons.person_outline,
                                    size: 17, color: AppColors.primaryOf(ctx)),
                                const SizedBox(width: 6),
                                const Text(
                                  'بيانات الطرف (العميل / الحساب)',
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w800,
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 8),
                            if (isTransfer)
                              _detailKvRow(
                                ctx,
                                'من ← إلى',
                                '${resolvedAccount?.name ?? '—'} ← ${toAccount?.name ?? '—'}',
                              )
                            else ...[
                              _detailKvRow(ctx, 'اسم العميل', partyName),
                              _detailKvRow(ctx, 'رقم الهاتف', partyPhone),
                              _detailKvRow(ctx, 'نوع الحساب', partyKindLabel),
                            ],
                            if (tx.cashierName.trim().isNotEmpty)
                              _detailKvRow(
                                  ctx, 'المستخدم المنفّذ', tx.cashierName.trim()),
                            if (execDeviceName.trim().isNotEmpty)
                              _detailKvRow(
                                  ctx, 'الجهاز المنفّذ', execDeviceName.trim()),
                          ],
                        ),
                      ),
                      const SizedBox(height: 10),

                      // 2. الملخص المالي المفصل
                      Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: AppColors.primarySoftOf(ctx),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Icon(Icons.account_balance_wallet_outlined,
                                    size: 17, color: AppColors.primaryOf(ctx)),
                                const SizedBox(width: 6),
                                const Text(
                                  'الملخص المالي المفصل',
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w800,
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 8),
                            _detailKvRow(
                              ctx,
                              'إجمالي الفاتورة',
                              '${Fmt.money(invoiceTotal)} ${tx.currency}',
                              boldValue: true,
                            ),
                            _detailKvRow(
                              ctx,
                              'الخصم',
                              discountDisplay,
                            ),
                            _detailKvRow(
                              ctx,
                              'صافي الفاتورة',
                              '${Fmt.money(tx.amount)} ${tx.currency}',
                              boldValue: true,
                              valueColor: AppColors.primaryOf(ctx),
                            ),
                            _detailKvRow(
                              ctx,
                              'المبلغ المدفوع',
                              paidDisplay,
                              boldValue: true,
                              valueColor: AppColors.greenOf(ctx),
                            ),
                            _detailKvRow(
                              ctx,
                              'المبلغ المتبقي (مديونية)',
                              remainDisplay,
                              boldValue: true,
                              valueColor: isCashSale
                                  ? AppColors.greenOf(ctx)
                                  : AppColors.dangerOf(ctx),
                            ),
                          ],
                        ),
                      ),

                      // 3. جدول الأصناف
                      if (items.isNotEmpty) ...[
                        const SizedBox(height: 10),
                        Container(
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(
                              color: Theme.of(ctx)
                                  .dividerColor
                                  .withValues(alpha: 0.35),
                            ),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Container(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 10, vertical: 8),
                                decoration: BoxDecoration(
                                  color: Theme.of(ctx)
                                      .colorScheme
                                      .surfaceContainerHighest
                                      .withValues(alpha: 0.6),
                                  borderRadius: const BorderRadius.vertical(
                                    top: Radius.circular(11),
                                  ),
                                ),
                                child: Row(
                                  children: [
                                    Expanded(
                                      flex: 4,
                                      child: Text(
                                        ctx.tr('الصنف'),
                                        style: const TextStyle(
                                          fontSize: 12,
                                          fontWeight: FontWeight.w800,
                                        ),
                                      ),
                                    ),
                                    Expanded(
                                      flex: 2,
                                      child: Text(
                                        ctx.tr('الكمية'),
                                        textAlign: TextAlign.center,
                                        style: const TextStyle(
                                          fontSize: 12,
                                          fontWeight: FontWeight.w800,
                                        ),
                                      ),
                                    ),
                                    Expanded(
                                      flex: 2,
                                      child: Text(
                                        ctx.tr('السعر'),
                                        textAlign: TextAlign.center,
                                        style: const TextStyle(
                                          fontSize: 12,
                                          fontWeight: FontWeight.w800,
                                        ),
                                      ),
                                    ),
                                    Expanded(
                                      flex: 2,
                                      child: Text(
                                        ctx.tr('الإجمالي'),
                                        textAlign: TextAlign.end,
                                        style: const TextStyle(
                                          fontSize: 12,
                                          fontWeight: FontWeight.w800,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              for (var i = 0; i < items.length; i++) ...[
                                if (i > 0) const Divider(height: 1),
                                Padding(
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 10, vertical: 8),
                                  child: Row(
                                    children: [
                                      Expanded(
                                        flex: 4,
                                        child: Text(
                                          items[i].name,
                                          style: const TextStyle(
                                            fontSize: 12.5,
                                            fontWeight: FontWeight.w600,
                                          ),
                                        ),
                                      ),
                                      Expanded(
                                        flex: 2,
                                        child: Text(
                                          '${Fmt.money(items[i].quantity)} ${items[i].unit}',
                                          textAlign: TextAlign.center,
                                          style: const TextStyle(fontSize: 12),
                                        ),
                                      ),
                                      Expanded(
                                        flex: 2,
                                        child: Text(
                                          Fmt.money(items[i].unitPrice),
                                          textAlign: TextAlign.center,
                                          style: const TextStyle(fontSize: 12),
                                        ),
                                      ),
                                      Expanded(
                                        flex: 2,
                                        child: Text(
                                          Fmt.money(items[i].total),
                                          textAlign: TextAlign.end,
                                          style: const TextStyle(
                                            fontSize: 12.5,
                                            fontWeight: FontWeight.w800,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ],

                      // 4. البيان والملاحظات الإضافية
                      if (Fmt.stripInternalTags(tx.description).isNotEmpty ||
                          Fmt.stripInternalTags(tx.notes).isNotEmpty) ...[
                        const SizedBox(height: 10),
                        Container(
                          padding: const EdgeInsets.all(10),
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(
                              color: Theme.of(ctx)
                                  .dividerColor
                                  .withValues(alpha: 0.25),
                            ),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              if (Fmt.stripInternalTags(tx.description).isNotEmpty)
                                _detailKvRow(
                                  ctx,
                                  'البيان',
                                  Fmt.stripInternalTags(tx.description),
                                ),
                              if (Fmt.stripInternalTags(tx.notes).isNotEmpty)
                                _detailKvRow(
                                  ctx,
                                  'ملاحظات',
                                  Fmt.stripInternalTags(tx.notes),
                                ),
                            ],
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 12),

              // 5. أزرار إجرائية سريعة: طباعة الفاتورة، مشاركة واتساب، عرض الإيصال كصورة
              Wrap(
                spacing: 8,
                runSpacing: 8,
                alignment: WrapAlignment.spaceBetween,
                children: [
                  OutlinedButton.icon(
                    onPressed: () async {
                      Navigator.pop(ctx);
                      await printInvoice();
                    },
                    icon: const Icon(Icons.print_outlined, size: 17),
                    label: Text(ctx.tr('طباعة الفاتورة')),
                  ),
                  OutlinedButton.icon(
                    onPressed: () async {
                      Navigator.pop(ctx);
                      await TxShare.sendNow(
                        context,
                        ref,
                        tx: tx,
                        account: resolvedAccount,
                      );
                    },
                    icon: Icon(Icons.chat_outlined,
                        size: 17, color: AppColors.greenOf(context)),
                    label: Text(ctx.tr('مشاركة واتساب')),
                  ),
                  OutlinedButton.icon(
                    onPressed: () async {
                      Navigator.pop(ctx);
                      await showReceiptPreview(context, ref, tx: tx);
                    },
                    icon: const Icon(Icons.image_outlined, size: 17),
                    label: Text(
                      tx.image.trim().isNotEmpty ||
                              tx.attachment.trim().isNotEmpty
                          ? 'عرض الصورة / الإيصال'
                          : 'عرض الإيصال كصورة',
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: () => Navigator.pop(ctx),
                    child: Text(ctx.tr('إغلاق')),
                  ),
                  if (!isRestrictedWorkspaceMember(
                        workspaceMode:
                            ref.read(workspaceModeProvider).valueOrNull ??
                                'standalone',
                        isOwner: ref.read(isOwnerProvider).valueOrNull ?? true,
                        user: ref.read(currentUserProvider).valueOrNull,
                        deviceRole:
                            ref.read(deviceRoleProvider).valueOrNull?.role,
                      ) ||
                      ((ref.read(currentUserProvider).valueOrNull?.id != null) &&
                          tx.createdByUserId ==
                              ref.read(currentUserProvider).valueOrNull!.id &&
                          (ref
                                      .read(memberSelfEditGraceMinutesProvider)
                                      .valueOrNull ??
                                  kDefaultMemberSelfEditGraceMinutes) >
                              0 &&
                          !kSelfEditBlockedDocKinds
                              .contains(tx.docKind.trim().toLowerCase()) &&
                          (tx.originalTxId ?? '').trim().isEmpty)) ...[
                    const SizedBox(width: 8),
                    FilledButton.icon(
                      onPressed: () async {
                        Navigator.pop(ctx);
                        await openTxForm(context, ref, existing: tx);
                      },
                      icon: const Icon(Icons.edit_outlined, size: 16),
                      label: Text(ctx.tr('تعديل')),
                    ),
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

Widget _detailKvRow(
  BuildContext context,
  String label,
  String value, {
  bool boldValue = false,
  Color? valueColor,
}) {
  return Padding(
    padding: const EdgeInsets.symmetric(vertical: 3),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 130,
          child: Text(
            label,
            style: TextStyle(
              fontSize: 12.5,
              color: AppColors.text3Of(context),
            ),
          ),
        ),
        Expanded(
          child: Text(
            value,
            style: TextStyle(
              fontSize: 13,
              fontWeight: boldValue ? FontWeight.w800 : FontWeight.w600,
              color: valueColor,
              height: 1.4,
            ),
          ),
        ),
      ],
    ),
  );
}


/// نموذج حالة شارة المزامنة المصغّرة لفاتورة/حركة واحدة.
class CompactTxSyncBadgeState {
  final String text;
  final bool isComplete;
  final bool isUploadedOnly;
  final bool isFailed;
  final bool hasTracker;
  final String? tooltip;

  const CompactTxSyncBadgeState({
    required this.text,
    required this.isComplete,
    this.isUploadedOnly = false,
    this.isFailed = false,
    this.hasTracker = false,
    this.tooltip,
  });
}

/// يحسب حالة شارة المزامنة بصدق تام دون عرض «1/1 ✓» مضللة لوضع العضو أو بلا تأكيد تسليم للأقران.
CompactTxSyncBadgeState computeCompactTxSyncBadgeState({
  required String mode,
  required bool isOwner,
  required String txSyncState,
  required String txStatus,
  required int rosterDeviceCount,
  TxDeliveryBadge? trackerBadge,
}) {
  final isStandalone = mode == 'standalone';
  final isFailed = txSyncState == 'failed';
  final isSynced = isStandalone ||
      txSyncState == 'synced' ||
      (txStatus == 'done' &&
          txSyncState != 'pending' &&
          txSyncState != 'syncing' &&
          txSyncState != 'failed');

  if (isOwner && trackerBadge != null && trackerBadge.total > 1) {
    final complete = txSyncState == 'synced' && trackerBadge.all;
    return CompactTxSyncBadgeState(
      text: complete
          ? '✓ ${trackerBadge.delivered}/${trackerBadge.total}'
          : '${trackerBadge.delivered}/${trackerBadge.total}',
      isComplete: complete,
      isFailed: isFailed,
      hasTracker: true,
    );
  }

  if (isStandalone) {
    return const CompactTxSyncBadgeState(
      text: 'محلي',
      isComplete: true,
    );
  }

  if (!isOwner || rosterDeviceCount <= 1) {
    if (isFailed) {
      return const CompactTxSyncBadgeState(
        text: 'فشل الرفع',
        isComplete: false,
        isFailed: true,
        tooltip: 'تعذّر رفع العملية للسحابة',
      );
    }
    if (isSynced) {
      return const CompactTxSyncBadgeState(
        text: 'مرفوع للسحابة',
        isComplete: false,
        isUploadedOnly: true,
        tooltip: 'تم الرفع للسحابة فقط — لا يوجد تأكيد استلام من جهاز المدير بعد',
      );
    }
    return const CompactTxSyncBadgeState(
      text: 'بانتظار الرفع',
      isComplete: false,
      tooltip: 'العملية محفوظة محلياً وبانتظار الرفع إلى السحابة',
    );
  }

  if (isFailed) {
    return CompactTxSyncBadgeState(
      text: '0/$rosterDeviceCount',
      isComplete: false,
      isFailed: true,
    );
  }
  return CompactTxSyncBadgeState(
    text: isSynced ? 'مرفوع للسحابة' : '1/$rosterDeviceCount',
    isComplete: false,
    isUploadedOnly: isSynced,
    tooltip: isSynced
        ? 'تم الرفع للسحابة — بانتظار تأكيد استلام $rosterDeviceCount أجهزة'
        : 'بانتظار المزامنة مع بقية الأجهزة',
  );
}
