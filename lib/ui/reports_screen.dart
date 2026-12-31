import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:printing/printing.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:flutter/services.dart';

import '../core/accounting.dart';
import '../core/desktop.dart';
import '../core/format.dart';
import '../core/l10n.dart';
import '../core/models.dart';
import '../core/pdf_fonts.dart';
import '../core/theme.dart';
import '../data/providers.dart';
import 'desktop_widgets.dart';
import 'trial_ui.dart' show FeatureGate, featureNeedsStamp;
import 'widgets.dart';
import '../data/sync/subscription_guard.dart' show Feature, kWatermarkText;

/// أنواع التقارير — نقل حرفي لـ `REPORT_TABS` في نسخة الويب.
enum ReportTab {
  summary('ملخص إجمالي المبالغ'),
  detail('الأستاذ العام وتفصيل العمليات'),
  deviceUserSales('مبيعات وأداء الأجهزة والمستخدمين'),
  customerBalances('أرصدة وحسابات العملاء'),
  supplierBalances('أرصدة والتزامات الموردين'),
  itemProfits('أرباح ومبيعات الأصناف'),
  inventoryValuation('أرصدة وقيمة المخزون'),
  pl('الأرباح والخسائر وصافي النشاط'),
  categories('التصنيفات والأنشطة'),
  period('التحليل الدوري (يومي/شهري)'),
  account('حسب عميل/مورد'),
  currency('حسب العملة'),
  topDebt('أكثر الحسابات مديونية'),
  topActive('أكثر الحسابات نشاطًا'),
  overdue('تجاوز حد الائتمان');

  const ReportTab(this.label);
  final String label;
}

enum PeriodUnit {
  day('يومي'),
  week('أسبوعي'),
  month('شهري'),
  year('سنوي');

  const PeriodUnit(this.label);
  final String label;
}

final reportTabProvider = StateProvider<ReportTab>((ref) => ReportTab.summary);
final periodUnitProvider = StateProvider<PeriodUnit>((ref) => PeriodUnit.month);

/// البطاقات الإحصائية الأربع التفاعلية في شبكة (2×2) بشاشة التقارير.
enum ReportSummaryCard {
  sales('إجمالي المبيعات'),
  owedToUs('إجمالي المستحق لنا'),
  owedByUs('إجمالي المستحق علينا'),
  net('صافي الرصيد');

  const ReportSummaryCard(this.label);
  final String label;
}

final reportSelectedCardProvider = StateProvider<ReportSummaryCard?>(
  (ref) => null,
);

/// جدول التقرير الناتج: عناوين وصفوف نصية جاهزة للعرض والتصدير.
class ReportTable {
  final List<String> headers;
  final List<List<String>> rows;
  final List<(String, String)> summary;

  const ReportTable({
    required this.headers,
    required this.rows,
    this.summary = const [],
  });
}

bool _canAccessManagerReports(WidgetRef ref) {
  final devRole = ref.watch(deviceRoleProvider).valueOrNull?.role;
  final wsMode = ref.watch(workspaceModeProvider).valueOrNull ?? 'standalone';
  final isOwnerAsync = ref.watch(isOwnerProvider).valueOrNull;
  final isOwner = wsMode == 'member' ? false : (isOwnerAsync ?? true);
  final curUser = ref.watch(currentUserProvider).valueOrNull;
  if (curUser == null) {
    if (wsMode == 'member') {
      return devRole == UserRole.agent || devRole == UserRole.accountant;
    }
    return isOwner || wsMode == 'standalone';
  }
  if (wsMode == 'member') {
    return curUser.role == UserRole.agent ||
        curUser.role == UserRole.accountant ||
        devRole == UserRole.agent;
  }
  return curUser.role == UserRole.admin ||
      curUser.role == UserRole.agent ||
      curUser.role == UserRole.accountant;
}

List<ReportTab> allowedReportTabs({
  required bool restaurantSimple,
  required bool isManager,
}) {
  final base = restaurantSimple
      ? ReportsScreen._restaurantSimpleTabs
      : ReportTab.values;
  if (isManager) return base;
  return base
      .where((t) => t != ReportTab.pl && t != ReportTab.itemProfits)
      .toList();
}

class ReportsScreen extends ConsumerWidget {
  const ReportsScreen({super.key});

  static const List<ReportTab> _restaurantSimpleTabs = <ReportTab>[
    ReportTab.summary,
    ReportTab.detail,
    ReportTab.deviceUserSales,
    ReportTab.period,
    ReportTab.currency,
  ];

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final rawTab = ref.watch(reportTabProvider);
    final isRestaurant = ref.watch(isRestaurantActivityProvider);
    final accountingMode = ref.watch(restaurantAccountingModeProvider);
    final restaurantSimple = isRestaurant && !accountingMode;
    final isManager = _canAccessManagerReports(ref);
    final allowedTabs = allowedReportTabs(
      restaurantSimple: restaurantSimple,
      isManager: isManager,
    );
    final tab = allowedTabs.contains(rawTab) ? rawTab : ReportTab.summary;
    final data = ref.watch(reportDataProvider);

    return Column(
      children: [
        const _ScopeBar(),
        const SizedBox(height: 4),
        Expanded(
          child: data.when(
            skipLoadingOnReload: true,
            skipLoadingOnRefresh: true,
            loading: () => const Center(child: CircularProgressIndicator()),
            error: (e, _) => EmptyState(
              icon: Icons.error_outline,
              title: 'تعذّر بناء التقرير',
              message: '$e',
            ),
            data: (d) {
              final currencies = ref.watch(currenciesProvider).valueOrNull ??
                  kDefaultCurrencies;
              final unit = ref.watch(periodUnitProvider);
              final rawSelectedCard = ref.watch(reportSelectedCardProvider);
              final selectedCard = (restaurantSimple &&
                      rawSelectedCard != null &&
                      rawSelectedCard != ReportSummaryCard.sales)
                  ? null
                  : rawSelectedCard;
              final defCur = (ref.watch(settingsProvider).valueOrNull?[
                          'defaultCurrency'] ??
                      'YER')
                  .trim();
              final baseTable = buildReport(
                tab,
                d,
                currencies,
                unit,
                restaurantSimple: restaurantSimple,
                defaultCurrency: defCur.isEmpty ? null : defCur,
              );
              final effectiveTable =
                  (tab == ReportTab.summary && selectedCard != null)
                      ? buildCardDetailTable(
                          selectedCard,
                          d,
                          currencies,
                          baseSummary: baseTable.summary,
                          defaultCurrency: defCur.isEmpty ? null : defCur,
                        )
                      : baseTable;
              final view = _ReportView(
                tab: tab,
                table: effectiveTable,
                data: d,
                selectedCard: selectedCard,
              );
              // 🔒 (الخطة الفردية) تقرير التصنيفات ميزة مدفوعة — يبقى
              // ظاهراً بمؤشر القفل ويقود لشاشة الشراء.
              if (tab == ReportTab.categories) {
                return FeatureGate(
                  featureKey: 'categories',
                  featureName: 'التصنيفات',
                  description:
                      'صنّف حساباتك وأصنافك واستعرض تقارير مجمّعة لكل '
                      'تصنيف بضغطة واحدة.',
                  child: view,
                );
              }
              return view;
            },
          ),
        ),
      ],
    );
  }
}

/// (المتطلب 4-أ) شريط علوي واحد نظيف ومرتب يدمج بادج التاريخ مع بادج موحّد «تصفية وعرض» بدون قصّ للنصوص.
class _ScopeBar extends ConsumerWidget {
  const _ScopeBar();

  int _activeFilterCount(ReportScope s, ReportTab tab) {
    var count = 0;
    if (tab != ReportTab.summary) count++;
    if (s.currency != null) count++;
    if (s.accountId != null) count++;
    if (s.cashier != null) count++;
    return count;
  }

  Future<void> _openUnifiedFilterSheet(
    BuildContext context,
    WidgetRef ref,
    ReportScope s,
    ReportTab currentTab,
    List<Account> accounts,
    List<CurrencyDef> currencies,
  ) async {
    void setScope(ReportScope v) =>
        ref.read(reportScopeProvider.notifier).state = v;

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (sheetCtx) {
        return Consumer(
          builder: (ctx, rref, _) {
            final scope = rref.watch(reportScopeProvider);
            final tab = rref.watch(reportTabProvider);
            final userList = rref.watch(usersProvider).valueOrNull ?? [];
            final now = DateTime.now();
            bool sameDay(DateTime a, DateTime b) =>
                a.year == b.year && a.month == b.month && a.day == b.day;
            final isToday = sameDay(scope.from, now) && sameDay(scope.to, now);
            final isThisMonth = sameDay(scope.from, DateTime(now.year, now.month, 1)) &&
                sameDay(scope.to, now);
            final isLast30 =
                sameDay(scope.from, now.subtract(const Duration(days: 30))) &&
                    sameDay(scope.to, now);
            final isThisYear = sameDay(scope.from, DateTime(now.year, 1, 1)) &&
                sameDay(scope.to, DateTime(now.year, 12, 31));

            return SafeArea(
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: MediaQuery.of(ctx).size.height * 0.82,
                ),
                child: ListView(
                  shrinkWrap: true,
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 18),
                  children: [
                    Row(
                      children: [
                        Icon(
                          Icons.tune_rounded,
                          color: AppColors.primaryOf(ctx),
                          size: 20,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            ctx.tr('تصفية وعرض التقارير'),
                            style: Theme.of(ctx).textTheme.titleMedium?.copyWith(
                                  fontWeight: FontWeight.w800,
                                ),
                          ),
                        ),
                        TextButton(
                          onPressed: () {
                            rref.read(reportTabProvider.notifier).state =
                                ReportTab.summary;
                            rref
                                .read(reportSelectedCardProvider.notifier)
                                .state = null;
                            setScope(
                              scope.copyWith(
                                clearCurrency: true,
                                clearAccount: true,
                                clearCashier: true,
                              ),
                            );
                            Navigator.pop(ctx);
                          },
                          child: Text(ctx.tr('إعادة ضبط')),
                        ),
                      ],
                    ),
                    const Divider(height: 16),
                    Text(
                      ctx.tr('نوع التقرير والتصنيفات'),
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
                      children: allowedReportTabs(
                        restaurantSimple:
                            rref.watch(isRestaurantActivityProvider) &&
                                !rref.watch(restaurantAccountingModeProvider),
                        isManager: _canAccessManagerReports(rref),
                      ).map((t) {
                        final selected = tab == t;
                        return ChoiceChip(
                          selected: selected,
                          label: Text(
                            ctx.tr(t.label),
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: selected
                                  ? FontWeight.w800
                                  : FontWeight.w600,
                            ),
                          ),
                          onSelected: (_) {
                            rref.read(reportTabProvider.notifier).state = t;
                            if (t != ReportTab.summary) {
                              rref
                                  .read(reportSelectedCardProvider.notifier)
                                  .state = null;
                            }
                          },
                        );
                      }).toList(),
                    ),
                    const SizedBox(height: 14),
                    Text(
                      ctx.tr('نطاق التاريخ'),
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
                        ChoiceChip(
                          selected: isToday,
                          label: Text(ctx.tr('اليوم')),
                          onSelected: (_) {
                            final n = DateTime.now();
                            setScope(
                              scope.copyWith(
                                from: DateTime(n.year, n.month, n.day),
                                to: DateTime(
                                    n.year, n.month, n.day, 23, 59, 59),
                              ),
                            );
                          },
                        ),
                        ChoiceChip(
                          selected: isThisMonth,
                          label: Text(ctx.tr('هذا الشهر')),
                          onSelected: (_) {
                            final n = DateTime.now();
                            setScope(
                              scope.copyWith(
                                from: DateTime(n.year, n.month, 1),
                                to: DateTime(
                                    n.year, n.month, n.day, 23, 59, 59),
                              ),
                            );
                          },
                        ),
                        ChoiceChip(
                          selected: isLast30,
                          label: Text(ctx.tr('آخر 30 يوماً')),
                          onSelected: (_) {
                            final n = DateTime.now();
                            final fromDay = n.subtract(const Duration(days: 30));
                            setScope(
                              scope.copyWith(
                                from: DateTime(
                                    fromDay.year, fromDay.month, fromDay.day),
                                to: DateTime(
                                    n.year, n.month, n.day, 23, 59, 59),
                              ),
                            );
                          },
                        ),
                        ChoiceChip(
                          selected: isThisYear,
                          label: Text(ctx.tr('هذه السنة')),
                          onSelected: (_) {
                            final n = DateTime.now();
                            setScope(
                              scope.copyWith(
                                from: DateTime(n.year, 1, 1),
                                to: DateTime(n.year, 12, 31, 23, 59, 59),
                              ),
                            );
                          },
                        ),
                        ActionChip(
                          avatar: const Icon(Icons.date_range_rounded, size: 16),
                          label: Text(ctx.tr('تاريخ مخصص')),
                          onPressed: () async {
                            final r = await showDateRangePicker(
                              context: ctx,
                              firstDate: DateTime(2015),
                              lastDate: DateTime(2100),
                              initialDateRange:
                                  DateTimeRange(start: scope.from, end: scope.to),
                            );
                            if (r != null) {
                              setScope(
                                scope.copyWith(
                                  from: DateTime(
                                      r.start.year, r.start.month, r.start.day),
                                  to: DateTime(r.end.year, r.end.month, r.end.day,
                                      23, 59, 59),
                                ),
                              );
                            }
                          },
                        ),
                      ],
                    ),
                    const Divider(height: 20),
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(Icons.currency_exchange),
                      title: Text(
                        ctx.tr('العملة'),
                        style: const TextStyle(fontWeight: FontWeight.w700),
                      ),
                      subtitle: Text(scope.currency ?? 'كل العملات'),
                      trailing: const Icon(Icons.chevron_left),
                      onTap: () async {
                        final v = await showModalBottomSheet<String>(
                          context: ctx,
                          builder: (_) => SafeArea(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                ListTile(
                                  title: Text(ctx.tr('كل العملات')),
                                  onTap: () => Navigator.pop(ctx, ''),
                                ),
                                for (final c in currencies)
                                  ListTile(
                                    title: Text('${c.symbol}  ${c.name}'),
                                    onTap: () => Navigator.pop(ctx, c.code),
                                  ),
                              ],
                            ),
                          ),
                        );
                        if (v == null) return;
                        setScope(
                          v.isEmpty
                              ? scope.copyWith(clearCurrency: true)
                              : scope.copyWith(currency: v),
                        );
                      },
                    ),
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(Icons.person_outline),
                      title: Text(
                        ctx.tr('الحساب'),
                        style: const TextStyle(fontWeight: FontWeight.w700),
                      ),
                      subtitle: Text(
                        scope.accountId == null
                            ? 'كل الحسابات'
                            : (accounts
                                    .where((a) => a.id == scope.accountId)
                                    .firstOrNull
                                    ?.name ??
                                'حساب'),
                      ),
                      trailing: const Icon(Icons.chevron_left),
                      onTap: () async {
                        final v = await showModalBottomSheet<int>(
                          context: ctx,
                          builder: (_) => SafeArea(
                            child: ListView(
                              shrinkWrap: true,
                              children: [
                                ListTile(
                                  title: Text(ctx.tr('كل الحسابات')),
                                  onTap: () => Navigator.pop(ctx, -1),
                                ),
                                for (final a in accounts)
                                  ListTile(
                                    title: Text(a.name),
                                    subtitle: Text(a.kind.label),
                                    onTap: () => Navigator.pop(ctx, a.id),
                                  ),
                              ],
                            ),
                          ),
                        );
                        if (v == null) return;
                        setScope(
                          v == -1
                              ? scope.copyWith(clearAccount: true)
                              : scope.copyWith(accountId: v),
                        );
                      },
                    ),
                    if (_canAccessManagerReports(rref))
                      ListTile(
                        contentPadding: EdgeInsets.zero,
                      leading: const Icon(Icons.badge_outlined),
                      title: Text(
                        context.tr('الكاشير / الموظف'),
                        style: const TextStyle(fontWeight: FontWeight.w700),
                      ),
                      subtitle: Text(
                        scope.cashier == null
                            ? 'كل الكاشيرات'
                            : 'الكاشير: ${scope.cashier}',
                      ),
                      trailing: const Icon(Icons.chevron_left),
                      onTap: () async {
                        final v = await showModalBottomSheet<String>(
                          context: ctx,
                          builder: (_) => SafeArea(
                            child: ListView(
                              shrinkWrap: true,
                              children: [
                                ListTile(
                                  leading: const Icon(Icons.people_outline),
                                  title: Text(ctx.tr('كل الكاشيرات والموظفين')),
                                  onTap: () => Navigator.pop(ctx, ''),
                                ),
                                for (final u in userList)
                                  ListTile(
                                    leading:
                                        const Icon(Icons.person_pin_outlined),
                                    title: Text(u.name),
                                    subtitle: Text(
                                      '${u.role.label} • ${u.active ? "نشط" : "معطل"}',
                                    ),
                                    onTap: () => Navigator.pop(ctx, u.name),
                                  ),
                              ],
                            ),
                          ),
                        );
                        if (v == null) return;
                        setScope(
                          v.isEmpty
                              ? scope.copyWith(clearCashier: true)
                              : scope.copyWith(cashier: v),
                        );
                      },
                    ),
                    const SizedBox(height: 8),
                    SizedBox(
                      width: double.infinity,
                      child: FilledButton(
                        onPressed: () => Navigator.pop(ctx),
                        child: Text(ctx.tr('تطبيق الفلاتر والعرض')),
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

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final s = ref.watch(reportScopeProvider);
    final tab = ref.watch(reportTabProvider);
    final accounts = ref.watch(allAccountsProvider).valueOrNull ?? [];
    final currencies = ref.watch(currenciesProvider).valueOrNull ?? [];
    void set(ReportScope v) => ref.read(reportScopeProvider.notifier).state = v;
    final activeCount = _activeFilterCount(s, tab);
    final isDesktop = isDesktopLayout(context);

    final dateBadge = InkWell(
      key: const ValueKey('reports_date_range_badge'),
      borderRadius: BorderRadius.circular(12),
      onTap: () async {
        final r = await showDateRangePicker(
          context: context,
          firstDate: DateTime(2015),
          lastDate: DateTime(2100),
          initialDateRange: DateTimeRange(start: s.from, end: s.to),
        );
        if (r != null) {
          set(
            s.copyWith(
              from: DateTime(r.start.year, r.start.month, r.start.day),
              to: DateTime(
                r.end.year,
                r.end.month,
                r.end.day,
                23,
                59,
                59,
              ),
            ),
          );
        }
      },
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: isDesktop
              ? AppColors.surfaceOf(context)
              : AppColors.surface2Of(context),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: AppColors.borderOf(context)),
        ),
        child: Row(
          mainAxisSize: isDesktop ? MainAxisSize.min : MainAxisSize.max,
          children: [
            Icon(
              Icons.date_range_rounded,
              size: 16,
              color: AppColors.primaryOf(context),
            ),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                '${Fmt.date(s.from)} - ${Fmt.date(s.to)}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                  color: AppColors.textOf(context),
                ),
              ),
            ),
          ],
        ),
      ),
    );

    final filterBadge = InkWell(
      key: const ValueKey('reports_unified_filter_badge'),
      borderRadius: BorderRadius.circular(12),
      onTap: () => _openUnifiedFilterSheet(
        context,
        ref,
        s,
        tab,
        accounts,
        currencies,
      ),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: activeCount > 0
              ? AppColors.primarySoftOf(context)
              : (isDesktop
                  ? AppColors.surfaceOf(context)
                  : AppColors.surface2Of(context)),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: activeCount > 0
                ? AppColors.primaryOf(context)
                : AppColors.borderOf(context),
          ),
        ),
        child: Row(
          mainAxisSize: isDesktop ? MainAxisSize.min : MainAxisSize.max,
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              Icons.tune_rounded,
              size: 16,
              color: activeCount > 0
                  ? AppColors.primaryOf(context)
                  : AppColors.text2Of(context),
            ),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                activeCount > 0
                    ? '${context.tr('تصفية وعرض')} ($activeCount)'
                    : context.tr('تصفية وعرض'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w800,
                  color: activeCount > 0
                      ? AppColors.primaryOf(context)
                      : AppColors.textOf(context),
                ),
              ),
            ),
          ],
        ),
      ),
    );

    if (isDesktop) {
      final isRestaurant = ref.watch(isRestaurantActivityProvider);
      final accountingMode = ref.watch(restaurantAccountingModeProvider);
      final visibleTabs = allowedReportTabs(
        restaurantSimple: isRestaurant && !accountingMode,
        isManager: _canAccessManagerReports(ref),
      );
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          DesktopPageHeader(
            icon: Icons.analytics_outlined,
            title: 'التقارير والتحليلات المالية',
            subtitle: 'ملخص الأرصدة، المبيعات، التدفقات، والتقارير التفصيلية',
            actions: [
              dateBadge,
              filterBadge,
            ],
          ),
          DesktopPanel(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  for (final t in visibleTabs)
                    Padding(
                      padding: const EdgeInsetsDirectional.only(end: 6),
                      child: ChoiceChip(
                        selected: tab == t,
                        visualDensity: VisualDensity.compact,
                        label: Text(
                          context.tr(t.label),
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight:
                                tab == t ? FontWeight.w800 : FontWeight.w600,
                          ),
                        ),
                        onSelected: (_) {
                          ref.read(reportTabProvider.notifier).state = t;
                          if (t != ReportTab.summary) {
                            ref
                                .read(reportSelectedCardProvider.notifier)
                                .state = null;
                          }
                        },
                      ),
                    ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 6),
        ],
      );
    }

    return Container(
      color: AppColors.surfaceOf(context),
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
      child: Row(
        children: [
          // بادج الفترة الزمنية (التاريخ)
          Expanded(
            flex: 5,
            child: dateBadge,
          ),
          const SizedBox(width: 8),
          // بادج «تصفية وعرض» الموحّد (نوع التقرير + التصنيفات + العملات + الحسابات)
          Expanded(
            flex: 4,
            child: filterBadge,
          ),
        ],
      ),
    );
  }
}

double Function(String code, [double? txRate]) _buildCurrencyRateResolver(
  List<CurrencyDef> currencies,
  String? defaultCurrency,
) {
  final rawDefCode = (defaultCurrency ?? '').trim().toUpperCase();
  double rawCurRate(String code) {
    final norm = code.trim().toUpperCase();
    for (final c in currencies) {
      if (c.code.trim().toUpperCase() == norm) {
        return (c.rate.isFinite && c.rate > 0) ? c.rate : 1.0;
      }
    }
    return 1.0;
  }

  final defRate = rawDefCode.isNotEmpty ? rawCurRate(rawDefCode) : 1.0;
  return (String code, [double? txRate]) {
    final norm = code.trim().toUpperCase();
    if (rawDefCode.isNotEmpty && norm == rawDefCode) {
      return 1.0;
    }
    final baseRate =
        (txRate != null && txRate.isFinite && txRate > 0 && txRate != 1.0)
            ? txRate
            : rawCurRate(code);
    if (rawDefCode.isNotEmpty &&
        defRate.isFinite &&
        defRate > 0 &&
        defRate != 1.0) {
      return baseRate / defRate;
    }
    return baseRate;
  };
}

/// بناء جدول تفصيلي مخصص عند النقر على إحدى البطاقات الإحصائية الأربع في شبكة (2×2).
ReportTable buildCardDetailTable(
  ReportSummaryCard card,
  ReportData d,
  List<CurrencyDef> currencies, {
  List<(String, String)> baseSummary = const [],
  String? defaultCurrency,
}) {
  String sym(String code) => currencies
      .firstWhere(
        (c) => c.code == code,
        orElse: () => CurrencyDef(code, code, code, 0),
      )
      .symbol;
  String cname(String code) => currencies
      .firstWhere(
        (c) => c.code == code,
        orElse: () => CurrencyDef(code, code, code, 0),
      )
      .name;
  final rateOf = _buildCurrencyRateResolver(currencies, defaultCurrency);
  final byId = {for (final a in d.accounts) a.id!: a};

  switch (card) {
    case ReportSummaryCard.sales:
      final salesTxs = d.txs.where((t) {
        if (t.docKind == 'purchase' ||
            t.docKind == 'purchase_payment' ||
            t.docKind == 'purchase_return' ||
            t.docKind == 'sale_payment' ||
            t.description.trim().startsWith('دفعة مقدمة من فاتورة')) {
          return false;
        }
        final isRet = t.description.trim().startsWith('مرتجع ') ||
            t.category == 'مرتجع مبيعات' ||
            (t.originalTxId ?? '').trim().isNotEmpty ||
            t.notes.contains('[ORIG_TX:');
        final isSale = !isRet &&
            (t.type == OpType.revenue ||
                (t.type == OpType.debit &&
                    t.accountKind != AccountKind.supplier));
        return isSale || isRet;
      }).toList()
        ..sort((a, b) => b.date.compareTo(a.date));
      return ReportTable(
        headers: const ['التاريخ', 'النوع', 'الحساب', 'البيان', 'المبلغ', 'العملة'],
        rows: salesTxs
            .map(
              (t) {
                final cleanDesc = Fmt.stripInternalTags(t.description);
                return [
                  Fmt.date(t.date),
                  t.type.label,
                  t.resolvedPartyName(byId[t.accountId]),
                  cleanDesc.isEmpty ? t.type.label : cleanDesc,
                  Fmt.money(t.amount),
                  sym(t.currency),
                ];
              },
            )
            .toList(),
        summary: baseSummary,
      );

    case ReportSummaryCard.owedToUs:
      final debtors = d.accounts
          .where((a) => (d.balances[a.id!] ?? 0) > 0)
          .toList()
        ..sort(
          (a, b) => ((d.balances[b.id!] ?? 0) * rateOf(b.currency))
              .compareTo((d.balances[a.id!] ?? 0) * rateOf(a.currency)),
        );
      return ReportTable(
        headers: const ['الحساب', 'النوع', 'المستحق لنا (عليه)', 'العملة'],
        rows: debtors
            .map(
              (a) => [
                a.name,
                a.kind.label,
                Fmt.money(d.balances[a.id!] ?? 0),
                sym(a.currency),
              ],
            )
            .toList(),
        summary: baseSummary,
      );

    case ReportSummaryCard.owedByUs:
      final creditors = d.accounts
          .where((a) => (d.balances[a.id!] ?? 0) < 0)
          .toList()
        ..sort(
          (a, b) => ((d.balances[a.id!] ?? 0) * rateOf(a.currency))
              .compareTo((d.balances[b.id!] ?? 0) * rateOf(b.currency)),
        );
      return ReportTable(
        headers: const ['الحساب', 'النوع', 'المستحق علينا (له)', 'العملة'],
        rows: creditors
            .map(
              (a) => [
                a.name,
                a.kind.label,
                Fmt.money((d.balances[a.id!] ?? 0).abs()),
                sym(a.currency),
              ],
            )
            .toList(),
        summary: baseSummary,
      );

    case ReportSummaryCard.net:
      final per = <String, List<double>>{};
      for (final a in d.accounts) {
        final bal = d.balances[a.id!] ?? 0;
        final e = per.putIfAbsent(a.currency, () => [0, 0, 0]);
        if (bal > 0) {
          e[0] += bal;
        } else {
          e[1] += bal.abs();
        }
        e[2] += bal;
      }
      return ReportTable(
        headers: const ['العملة', 'مستحق لنا', 'مستحق علينا', 'الصافي'],
        rows: per.entries
            .map(
              (e) => [
                '${cname(e.key)} (${sym(e.key)})',
                Fmt.money(e.value[0]),
                Fmt.money(e.value[1]),
                Fmt.money(e.value[2]),
              ],
            )
            .toList(),
        summary: baseSummary,
      );
  }
}

/// يبني جدول التقرير المطلوب — منطق منقول من دوال `r*` في نسخة الويب.
ReportTable buildReport(
  ReportTab tab,
  ReportData d,
  List<CurrencyDef> currencies,
  PeriodUnit unit, {
  bool restaurantSimple = false,
  String? defaultCurrency,
}) {
  String sym(String code) => currencies
      .firstWhere(
        (c) => c.code == code,
        orElse: () => CurrencyDef(code, code, code, 0),
      )
      .symbol;
  String cname(String code) => currencies
      .firstWhere(
        (c) => c.code == code,
        orElse: () => CurrencyDef(code, code, code, 0),
      )
      .name;

  final rawDefCode = (defaultCurrency ?? '').trim().toUpperCase();
  final rateOf = _buildCurrencyRateResolver(currencies, defaultCurrency);

  bool isNonSalesDoc(Tx t) =>
      t.docKind == 'purchase' ||
      t.docKind == 'purchase_payment' ||
      t.docKind == 'purchase_return' ||
      t.docKind == 'sale_payment' ||
      t.description.trim().startsWith('دفعة مقدمة من فاتورة');

  bool isReturnTx(Tx t) =>
      t.description.trim().startsWith('مرتجع ') ||
      t.category == 'مرتجع مبيعات' ||
      (t.originalTxId ?? '').trim().isNotEmpty ||
      t.notes.contains('[ORIG_TX:');

  final accountCurSet = d.accounts
      .map((a) => a.currency.trim().toUpperCase())
      .where((c) => c.isNotEmpty)
      .toSet();
  final txCurSet = d.txs
      .map((t) => t.currency.trim().toUpperCase())
      .where((c) => c.isNotEmpty)
      .toSet();
  final multiCurrencyAccounts = accountCurSet.length > 1;
  final multiCurrencyTxs = txCurSet.length > 1 ||
      (rawDefCode.isNotEmpty &&
          txCurSet.any((c) => c != rawDefCode) &&
          multiCurrencyAccounts);

  switch (tab) {
    case ReportTab.summary:
      final per = <String, List<double>>{}; // [مستحق لنا, علينا, الصافي]
      for (final a in d.accounts) {
        final bal = d.balances[a.id!] ?? 0;
        final e = per.putIfAbsent(a.currency, () => [0, 0, 0]);
        if (bal > 0) {
          e[0] += bal;
        } else {
          e[1] += bal.abs();
        }
        e[2] += bal;
      }
      final convertAccTotals = per.length > 1;
      var tRec = 0.0, tPay = 0.0, tNet = 0.0;
      final rows = per.entries.map((e) {
        final r = convertAccTotals ? rateOf(e.key) : 1.0;
        tRec += e.value[0] * r;
        tPay += e.value[1] * r;
        tNet += e.value[2] * r;
        return [
          '${cname(e.key)} (${sym(e.key)})',
          Fmt.money(e.value[0]),
          Fmt.money(e.value[1]),
          Fmt.money(e.value[2]),
        ];
      }).toList();
      final convertSales = multiCurrencyTxs ||
          (convertAccTotals &&
              txCurSet.isNotEmpty &&
              !accountCurSet.containsAll(txCurSet));
      var tSales = 0.0;
      for (final t in d.txs) {
        if (isNonSalesDoc(t)) continue;
        final isRet = isReturnTx(t);
        final isSale = !isRet &&
            (t.type == OpType.revenue ||
                (t.type == OpType.debit &&
                    t.accountKind != AccountKind.supplier));
        final amt =
            convertSales ? t.amount * rateOf(t.currency, t.type == OpType.transfer ? null : t.rate) : t.amount;
        if (isSale) {
          tSales += amt;
        } else if (isRet) {
          tSales -= amt;
        }
      }
      tSales = tSales.clamp(0.0, double.infinity);
      if (restaurantSimple) {
        final byCur = <String, List<double>>{}; // [مبيعات, مرتجعات, عدد الفواتير]
        for (final t in d.txs) {
          if (isNonSalesDoc(t)) continue;
          final isRet = isReturnTx(t);
          final isSale = !isRet &&
              (t.type == OpType.revenue ||
                  (t.type == OpType.debit &&
                      t.accountKind != AccountKind.supplier));
          if (!isSale && !isRet) continue;
          final e = byCur.putIfAbsent(t.currency, () => [0, 0, 0]);
          if (isSale) {
            e[0] += t.amount;
            e[2] += 1;
          } else {
            e[1] += t.amount;
          }
        }
        return ReportTable(
          headers: const ['العملة', 'المبيعات', 'المرتجعات', 'صافي المبيعات', 'عدد الفواتير'],
          rows: byCur.entries
              .map(
                (e) => [
                  '${cname(e.key)} (${sym(e.key)})',
                  Fmt.money(e.value[0]),
                  Fmt.money(e.value[1]),
                  Fmt.money((e.value[0] - e.value[1]).clamp(0.0, double.infinity)),
                  '${e.value[2].toInt()}',
                ],
              )
              .toList(),
          summary: [
            ('إجمالي المبيعات', Fmt.money(tSales)),
          ],
        );
      }
      // (المتطلب 4-ب) 4 بطاقات إحصائية فقط (عدد العمليات مدمج كعنصر فرعي داخل إجمالي المبيعات).
      return ReportTable(
        headers: const ['العملة', 'مستحق لنا', 'مستحق علينا', 'الصافي'],
        rows: rows,
        summary: [
          ('إجمالي المبيعات', Fmt.money(tSales)),
          ('إجمالي المستحق لنا', Fmt.money(tRec)),
          ('إجمالي المستحق علينا', Fmt.money(tPay)),
          ('صافي الرصيد', Fmt.money(tNet)),
        ],
      );

    case ReportTab.detail:
      final byId = {for (final a in d.accounts) a.id!: a};
      final sorted = [...d.txs]..sort((a, b) => a.date.compareTo(b.date));
      return ReportTable(
        headers: const [
          'التاريخ',
          'النوع',
          'الحساب',
          'البيان',
          'المبلغ',
          'العملة',
          'المرجع',
        ],
        rows: sorted
            .map(
              (t) => [
                Fmt.date(t.date),
                t.type.label,
                t.type == OpType.transfer
                    ? 'تحويل'
                    : t.resolvedPartyName(byId[t.accountId]),
                Fmt.stripInternalTags(t.description),
                Fmt.money(t.amount),
                sym(t.currency),
                t.reference,
              ],
            )
            .toList(),
      );

    case ReportTab.categories:
      final cat = <String, List<double>>{}; // [عدد, رصيد]
      for (final a in d.accounts) {
        final key = a.category.trim().isEmpty ? 'بدون تصنيف' : a.category;
        final e = cat.putIfAbsent(key, () => [0, 0]);
        final bal = d.balances[a.id!] ?? 0;
        e[0] += 1;
        e[1] += multiCurrencyAccounts ? bal * rateOf(a.currency) : bal;
      }
      return ReportTable(
        headers: const ['التصنيف', 'عدد الحسابات', 'إجمالي الرصيد'],
        rows: cat.entries
            .map((e) => [e.key, '${e.value[0].toInt()}', Fmt.money(e.value[1])])
            .toList(),
      );

    case ReportTab.period:
      final buckets = <String, List<double>>{};
      for (final t in d.txs) {
        final day = DateTime.utc(t.date.year, t.date.month, t.date.day);
        final key = switch (unit) {
          PeriodUnit.day => Fmt.date(t.date),
          PeriodUnit.week => Fmt.date(
              day.subtract(Duration(days: day.weekday % 7)),
            ),
          PeriodUnit.month =>
            '${t.date.year}/${t.date.month.toString().padLeft(2, '0')}',
          PeriodUnit.year => '${t.date.year}',
        };
        final e = buckets.putIfAbsent(key, () => [0, 0]);
        final g = opGroup(t.type);
        final amt = multiCurrencyTxs ? t.amount * rateOf(t.currency, t.type == OpType.transfer ? null : t.rate) : t.amount;
        if (g == 'inflow') e[0] += amt;
        if (g == 'outflow') e[1] += amt;
      }
      final keys = buckets.keys.toList()..sort();
      return ReportTable(
        headers: const [
          'الفترة',
          'الإيرادات/القبض',
          'المصروفات/الصرف',
          'الصافي',
        ],
        rows: keys
            .map(
              (k) => [
                k,
                Fmt.money(buckets[k]![0]),
                Fmt.money(buckets[k]![1]),
                Fmt.money(buckets[k]![0] - buckets[k]![1]),
              ],
            )
            .toList(),
      );

    case ReportTab.account:
      return ReportTable(
        headers: const ['الحساب', 'النوع', 'عدد العمليات', 'الرصيد', 'العملة'],
        rows: d.accounts
            .map(
              (a) => [
                a.name,
                a.kind.label,
                '${d.txCount[a.id!] ?? 0}',
                Fmt.money(d.balances[a.id!] ?? 0),
                sym(a.currency),
              ],
            )
            .toList(),
      );

    case ReportTab.currency:
      final per = <String, List<double>>{}; // [قبض, صرف, عدد]
      for (final t in d.txs) {
        final e = per.putIfAbsent(t.currency, () => [0, 0, 0]);
        final g = opGroup(t.type);
        if (g == 'inflow') e[0] += t.amount;
        if (g == 'outflow') e[1] += t.amount;
        e[2] += 1;
      }
      return ReportTable(
        headers: const [
          'العملة',
          'العمليات',
          'قبض/إيراد',
          'صرف/مصروف',
          'الصافي',
        ],
        rows: per.entries
            .map(
              (e) => [
                '${cname(e.key)} (${sym(e.key)})',
                '${e.value[2].toInt()}',
                Fmt.money(e.value[0]),
                Fmt.money(e.value[1]),
                Fmt.money(e.value[0] - e.value[1]),
              ],
            )
            .toList(),
      );

    case ReportTab.pl:
      var revenue = 0.0,
          expense = 0.0,
          collections = 0.0,
          disbursements = 0.0,
          receivable = 0.0,
          payable = 0.0,
          totalSales = 0.0;
      for (final t in d.txs) {
        final amt = txCurSet.length > 1
            ? t.amount * rateOf(t.currency, t.type == OpType.transfer ? null : t.rate)
            : t.amount;
        if (!isNonSalesDoc(t)) {
          final isRet = isReturnTx(t);
          final isSale = !isRet &&
              (t.type == OpType.revenue ||
                  (t.type == OpType.debit &&
                      t.accountKind != AccountKind.supplier));
          if (isSale) {
            totalSales += amt;
          } else if (isRet) {
            totalSales -= amt;
          }
        }
        switch (t.type) {
          case OpType.revenue:
            revenue += amt;
          case OpType.expense:
            expense += amt;
          case OpType.inflow:
            collections += amt;
          case OpType.outflow:
            disbursements += amt;
          case OpType.debit:
            receivable += amt;
          case OpType.credit:
            payable += amt;
          default:
            break;
        }
      }
      // [R3-C09] فصل ذمم العملاء عن التزامات الموردين باستخدام الأرصدة الفعلية بعد السداد.
      var customerReceivable = 0.0;
      var supplierPayable = 0.0;
      if (d.accounts.isNotEmpty) {
        for (final a in d.accounts) {
          final b = d.balances[a.id] ?? 0.0;
          final convB = txCurSet.length > 1 || multiCurrencyAccounts
              ? b * rateOf(a.currency)
              : b;
          if (a.kind == AccountKind.supplier) {
            if (convB < 0) supplierPayable += convB.abs();
          } else {
            if (convB > 0) customerReceivable += convB;
          }
        }
      } else {
        customerReceivable = receivable;
        supplierPayable = payable;
      }
      final profit = revenue - expense;
      return ReportTable(
        headers: const ['البند', 'المبلغ'],
        rows: [
          ['إجمالي المبيعات', Fmt.money(totalSales)],
          ['إجمالي الإيرادات', Fmt.money(revenue)],
          ['إجمالي المصروفات', Fmt.money(expense)],
          ['الصافي التشغيلي / النقدي (دون COGS)', Fmt.money(profit)],
          ['التحصيلات النقدية (قبض)', Fmt.money(collections)],
          ['المدفوعات النقدية (صرف)', Fmt.money(disbursements)],
          ['ذمم العملاء المستحقة لنا (رصيد فعلي)', Fmt.money(customerReceivable)],
          ['التزامات الموردين المستحقة علينا (رصيد فعلي)', Fmt.money(supplierPayable)],
          [
            'طبيعة الاحتساب',
            'صافي تشغيلي/نقدي (الإيرادات − المصروفات) دون تكلفة البضاعة المباعة COGS',
          ],
        ],
        summary: [
          ('إجمالي المبيعات', Fmt.money(totalSales)),
          ('الإيرادات', Fmt.money(revenue)),
          ('المصروفات', Fmt.money(expense)),
          ('صافي الربح/الخسارة', Fmt.money(profit)),
          ('ذمم العملاء لنا', Fmt.money(customerReceivable)),
          ('ذمم الموردين علينا', Fmt.money(supplierPayable)),
          ('نطاق الصافي', 'تشغيلي/نقدي دون COGS'),
        ],
      );

    case ReportTab.topDebt:
      final list = d.accounts
          .map((a) => (a, d.balances[a.id!] ?? 0))
          .where((x) => x.$2 > 0)
          .toList()
        ..sort(
          (x, y) => (y.$2 * rateOf(y.$1.currency))
              .compareTo(x.$2 * rateOf(x.$1.currency)),
        );
      final topRows = list.take(20).toList();
      final debtCurs = topRows
          .map((x) => x.$1.currency.trim().toUpperCase())
          .where((c) => c.isNotEmpty)
          .toSet();
      final rawDebtSum = topRows.fold<double>(0.0, (s, x) => s + x.$2);
      final convDebtSum = topRows.fold<double>(
        0.0,
        (s, x) => s + x.$2 * rateOf(x.$1.currency),
      );
      final defCodeForLabel = rawDefCode.isNotEmpty
          ? rawDefCode
          : (currencies.isNotEmpty ? currencies.first.code : 'YER');
      final defSymForLabel = sym(defCodeForLabel);
      return ReportTable(
        headers: const ['#', 'الحساب', 'المبلغ المستحق لنا', 'العملة'],
        rows: topRows
            .asMap()
            .entries
            .map(
              (e) => [
                '${e.key + 1}',
                e.value.$1.name,
                Fmt.money(e.value.$2),
                sym(e.value.$1.currency),
              ],
            )
            .toList(),
        summary: topRows.isEmpty
            ? const []
            : [
                ('عدد كبار المدينين', '${topRows.length}'),
                if (debtCurs.length > 1)
                  ('إجمالي الديون ($defSymForLabel)', Fmt.money(convDebtSum))
                else
                  ('إجمالي الديون المستحقة لنا', Fmt.money(rawDebtSum)),
              ],
      );

    case ReportTab.topActive:
      final list = d.accounts
          .map((a) => (a, d.txCount[a.id!] ?? 0))
          .where((x) => x.$2 > 0)
          .toList()
        ..sort((x, y) => y.$2.compareTo(x.$2));
      return ReportTable(
        headers: const ['#', 'الحساب', 'عدد العمليات', 'الرصيد', 'العملة'],
        rows: list
            .take(20)
            .toList()
            .asMap()
            .entries
            .map(
              (e) => [
                '${e.key + 1}',
                e.value.$1.name,
                '${e.value.$2}',
                Fmt.money(d.balances[e.value.$1.id!] ?? 0),
                sym(e.value.$1.currency),
              ],
            )
            .toList(),
      );

    case ReportTab.overdue:
      final rows = <List<String>>[];
      for (final a in d.accounts) {
        if (a.archived) continue;
        final limit = a.creditLimit;
        final bal = d.balances[a.id!] ?? 0;
        if (limit != null && limit > 0 && bal.abs() > limit) {
          rows.add([
            a.name,
            Fmt.money(bal),
            Fmt.money(limit),
            Fmt.money(bal.abs() - limit),
            sym(a.currency),
          ]);
        }
      }
      return ReportTable(
        headers: const ['الحساب', 'الرصيد', 'حد الائتمان', 'التجاوز', 'العملة'],
        rows: rows,
      );

    case ReportTab.deviceUserSales:
      // [sales, cashSales, creditSales, returns, txCount, net]
      final devMap = <String, List<double>>{};
      final userMap = <String, List<double>>{};
      var totalDevSales = 0.0;
      var totalDevCash = 0.0;
      var totalDevCredit = 0.0;
      var totalDevReturns = 0.0;
      var totalSalesCount = 0;
      final convertDevs = txCurSet.length > 1 || multiCurrencyTxs;

      for (final t in d.txs) {
        if (isNonSalesDoc(t)) continue;
        final isRet = isReturnTx(t);
        final isSale = !isRet &&
            (t.type == OpType.revenue ||
                (t.type == OpType.debit &&
                    t.accountKind != AccountKind.supplier));
        if (!isSale && !isRet) continue;

        final amt =
            convertDevs ? t.amount * rateOf(t.currency, t.type == OpType.transfer ? null : t.rate) : t.amount;
        final isCash =
            t.type == OpType.revenue || t.type == OpType.outflow || t.accountId == null;

        final rawDevId = t.deviceId.trim().isNotEmpty
            ? t.deviceId.trim()
            : (t.id != null ? (d.opDeviceByTxId[t.id!] ?? '').trim() : '');
        final resolvedDev = rawDevId.isNotEmpty
            ? (d.deviceNames[rawDevId] ??
                (d.ownDeviceId.isNotEmpty && rawDevId == d.ownDeviceId
                    ? 'هذا الجهاز'
                    : rawDevId))
            : 'جهاز رئيسي / محلي';

        final resolvedUser = t.cashierName.trim().isNotEmpty
            ? t.cashierName.trim()
            : (t.createdByUserId != null
                ? (d.userNames[t.createdByUserId!] ?? 'مستخدم #${t.createdByUserId}')
                : 'كاشير عام');

        final dEntry = devMap.putIfAbsent(resolvedDev, () => [0, 0, 0, 0, 0, 0]);
        final uEntry = userMap.putIfAbsent(resolvedUser, () => [0, 0, 0, 0, 0, 0]);
        if (isSale) {
          dEntry[0] += amt;
          if (isCash) {
            dEntry[1] += amt;
            uEntry[1] += amt;
            totalDevCash += amt;
          } else {
            dEntry[2] += amt;
            uEntry[2] += amt;
            totalDevCredit += amt;
          }
          dEntry[4] += 1;
          dEntry[5] += amt;

          uEntry[0] += amt;
          uEntry[4] += 1;
          uEntry[5] += amt;
          totalDevSales += amt;
        } else {
          dEntry[3] += amt;
          dEntry[4] += 1;
          dEntry[5] -= amt;

          uEntry[3] += amt;
          uEntry[4] += 1;
          uEntry[5] -= amt;
          totalDevReturns += amt;
        }
        totalSalesCount += 1;
      }

      final singleDevCur = txCurSet.length == 1 ? txCurSet.first : '';
      final defCode = (singleDevCur.isNotEmpty && !convertDevs)
          ? singleDevCur
          : (rawDefCode.isNotEmpty
              ? rawDefCode
              : (currencies.isNotEmpty ? currencies.first.code : 'YER'));
      final defSym = sym(defCode);

      final sortedDevs = devMap.entries.toList()
        ..sort((a, b) => b.value[5].compareTo(a.value[5]));
      final sortedUsers = userMap.entries.toList()
        ..sort((a, b) => b.value[5].compareTo(a.value[5]));

      final rows = <List<String>>[];
      for (final e in sortedDevs) {
        rows.add([
          e.key,
          'جهاز نقطة بيع',
          Fmt.money(e.value[1]),
          Fmt.money(e.value[2]),
          Fmt.money(e.value[3]),
          Fmt.money(e.value[5]),
          '${e.value[4].toInt()}',
          defSym,
        ]);
      }
      for (final e in sortedUsers) {
        rows.add([
          e.key,
          'كاشير / مستخدم',
          Fmt.money(e.value[1]),
          Fmt.money(e.value[2]),
          Fmt.money(e.value[3]),
          Fmt.money(e.value[5]),
          '${e.value[4].toInt()}',
          defSym,
        ]);
      }

      final netOverall = (totalDevSales - totalDevReturns).clamp(0.0, double.infinity);
      return ReportTable(
        headers: const [
          'الجهة / المنفّذ',
          'النوع',
          'نقدي',
          'آجل',
          'المرتجعات',
          'صافي المبيعات',
          'عدد الفواتير',
          'العملة',
        ],
        rows: rows,
        summary: [
          (
            d.isManagerScope ? 'صافي مبيعات الأجهزة' : 'صافي مبيعات هذا الجهاز',
            Fmt.money(netOverall),
          ),
          ('المبيعات النقدية', Fmt.money(totalDevCash)),
          ('المبيعات الآجلة', Fmt.money(totalDevCredit)),
          ('إجمالي المرتجعات', Fmt.money(totalDevReturns)),
          ('عدد الفواتير والعمليات', '$totalSalesCount'),
          ('الأجهزة / المستخدمون', '${devMap.length} / ${userMap.length}'),
        ],
      );

    case ReportTab.customerBalances:
      final custs = d.accounts.where((a) => a.kind == AccountKind.customer).toList();
      final custCurs = custs
          .map((a) => a.currency.trim().toUpperCase())
          .where((c) => c.isNotEmpty)
          .toSet();
      final convertCustTotals = custCurs.length > 1;
      var totalReceivable = 0.0;
      var totalPayable = 0.0;
      var debtors = 0;
      final sortedCusts = custs.toList()
        ..sort((a, b) {
          final ba = d.balances[a.id!] ?? 0.0;
          final bb = d.balances[b.id!] ?? 0.0;
          return bb.compareTo(ba);
        });

      final rows = <List<String>>[];
      for (var i = 0; i < sortedCusts.length; i++) {
        final a = sortedCusts[i];
        final bal = d.balances[a.id!] ?? 0.0;
        final count = d.txCount[a.id!] ?? 0;
        final curRate = convertCustTotals ? rateOf(a.currency) : 1.0;
        if (bal > 0) {
          totalReceivable += bal * curRate;
          debtors++;
        } else if (bal < 0) {
          totalPayable += bal.abs() * curRate;
        }
        rows.add([
          '${i + 1}',
          a.name,
          Fmt.money(bal > 0 ? bal : 0),
          Fmt.money(bal < 0 ? bal.abs() : 0),
          Fmt.money(bal),
          '$count',
          sym(a.currency),
        ]);
      }
      return ReportTable(
        headers: const [
          '#',
          'العميل',
          'مستحق لنا (مدين)',
          'مستحق له (دائن)',
          'الرصيد الصافي',
          'عدد العمليات',
          'العملة',
        ],
        rows: rows,
        summary: [
          ('إجمالي ديون العملاء (لنا)', Fmt.money(totalReceivable)),
          ('إجمالي مبالغ العملاء الدائنة (علينا)', Fmt.money(totalPayable)),
          ('صافي ذمم العملاء', Fmt.money(totalReceivable - totalPayable)),
          ('عدد العملاء المدينين', '$debtors من أصل ${custs.length}'),
        ],
      );

    case ReportTab.supplierBalances:
      final supps = d.accounts.where((a) => a.kind == AccountKind.supplier).toList();
      final suppCurs = supps
          .map((a) => a.currency.trim().toUpperCase())
          .where((c) => c.isNotEmpty)
          .toSet();
      final convertSuppTotals = suppCurs.length > 1;
      var totalPayable = 0.0;
      var totalReceivable = 0.0;
      var creditors = 0;
      final sortedSupps = supps.toList()
        ..sort((a, b) {
          final ba = d.balances[a.id!] ?? 0.0;
          final bb = d.balances[b.id!] ?? 0.0;
          return ba.compareTo(bb);
        });

      final rows = <List<String>>[];
      for (var i = 0; i < sortedSupps.length; i++) {
        final a = sortedSupps[i];
        final bal = d.balances[a.id!] ?? 0.0;
        final count = d.txCount[a.id!] ?? 0;
        final curRate = convertSuppTotals ? rateOf(a.currency) : 1.0;
        if (bal < 0) {
          totalPayable += bal.abs() * curRate;
          creditors++;
        } else if (bal > 0) {
          totalReceivable += bal * curRate;
        }
        rows.add([
          '${i + 1}',
          a.name,
          Fmt.money(bal < 0 ? bal.abs() : 0),
          Fmt.money(bal > 0 ? bal : 0),
          Fmt.money(bal),
          '$count',
          sym(a.currency),
        ]);
      }
      return ReportTable(
        headers: const [
          '#',
          'المورد',
          'مستحق له (علينا)',
          'مستحق لنا (له)',
          'الرصيد الصافي',
          'عدد العمليات',
          'العملة',
        ],
        rows: rows,
        summary: [
          ('إجمالي التزامات الموردين (علينا)', Fmt.money(totalPayable)),
          ('إجمالي دفعاتنا الزائدة للموردين', Fmt.money(totalReceivable)),
          ('صافي التزامات الموردين', Fmt.money(totalPayable - totalReceivable)),
          ('عدد الموردين المستحقين', '$creditors من أصل ${supps.length}'),
        ],
      );

    case ReportTab.itemProfits:
      final convertProfits = txCurSet.length > 1 || multiCurrencyTxs;
      final singleProfitCur = txCurSet.length == 1 ? txCurSet.first : '';
      final defCode = (singleProfitCur.isNotEmpty && !convertProfits)
          ? singleProfitCur
          : (rawDefCode.isNotEmpty
              ? rawDefCode
              : (currencies.isNotEmpty ? currencies.first.code : 'YER'));
      final defSym = sym(defCode);

      var salesRevenue = 0.0;
      var returnsAmount = 0.0;
      var salesCount = 0;
      for (final t in d.txs) {
        if (isNonSalesDoc(t)) continue;
        final isRet = isReturnTx(t);
        final isSale = !isRet &&
            (t.type == OpType.revenue ||
                (t.type == OpType.debit &&
                    t.accountKind != AccountKind.supplier));
        if (!isSale && !isRet) continue;
        final amt =
            convertProfits ? t.amount * rateOf(t.currency, t.type == OpType.transfer ? null : t.rate) : t.amount;
        if (isSale) {
          salesRevenue += amt;
          salesCount++;
        } else {
          returnsAmount += amt;
        }
      }
      final netSales = salesRevenue - returnsAmount;

      // دالة تحويل موحدة إلى عملة العرض defCode (لتجنب ضرب قيمة USD بسعر الأساس ثم عرضها برمز $)
      double toDisplayCurrency(double val, String sourceCur) {
        final sCode = sourceCur.trim().toUpperCase();
        if (sCode.isEmpty || sCode == defCode.trim().toUpperCase()) {
          return val;
        }
        double curBase(String c) {
          final norm = c.trim().toUpperCase();
          for (final cur in currencies) {
            if (cur.code.trim().toUpperCase() == norm &&
                cur.rate.isFinite &&
                cur.rate > 0) {
              return cur.rate;
            }
          }
          return 1.0;
        }
        final rs = curBase(sCode);
        final rd = curBase(defCode);
        return rd > 0 ? (val * rs) / rd : val;
      }

      final hasPosSummary = d.salesSummary.isNotEmpty && d.salesSummary['allowed'] == true;
      double totalCost = 0.0;
      double realizedProfit = 0.0;
      var hasCostData = false;
      final byItem = (d.salesSummary['byItem'] as List?)?.whereType<Map<String, Object?>>().toList() ?? const [];

      if (hasPosSummary) {
        final costMap = (d.salesSummary['costByCurrency'] as Map?)?.cast<String, double>() ?? const {};
        final profitMap = (d.salesSummary['profitByCurrency'] as Map?)?.cast<String, double>() ?? const {};
        final grossMap = (d.salesSummary['grossByCurrency'] as Map?)?.cast<String, double>() ?? const {};
        final retMap = (d.salesSummary['returnsByCurrency'] as Map?)?.cast<String, double>() ?? const {};
        if (costMap.isNotEmpty || profitMap.isNotEmpty) {
          hasCostData = true;
          for (final e in costMap.entries) {
            totalCost += toDisplayCurrency(e.value, e.key);
          }
          for (final e in profitMap.entries) {
            realizedProfit += toDisplayCurrency(e.value, e.key);
          }
          if (grossMap.isNotEmpty || retMap.isNotEmpty) {
            var unifiedSales = 0.0;
            var unifiedReturns = 0.0;
            for (final e in grossMap.entries) {
              unifiedSales += toDisplayCurrency(e.value, e.key);
            }
            for (final e in retMap.entries) {
              unifiedReturns += toDisplayCurrency(e.value, e.key);
            }
            salesRevenue = unifiedSales;
            returnsAmount = unifiedReturns;
          }
        }
      }
      final fallbackRealised =
          d.inventoryStats['realisedProfit'] ?? d.inventoryStats['realised'];
      if (!hasCostData && fallbackRealised != null) {
        realizedProfit = toDisplayCurrency(
          fallbackRealised,
          rawDefCode.isNotEmpty ? rawDefCode : defCode,
        );
        hasCostData = realizedProfit != 0.0;
      }

      final rows = <List<String>>[
        ['إجمالي مبيعات الفترة', Fmt.money(salesRevenue), '-', defSym],
        ['إجمالي المرتجعات', Fmt.money(returnsAmount), '-', defSym],
        ['صافي المبيعات', Fmt.money(netSales), '$salesCount فاتورة', defSym],
        if (hasCostData) ...[
          ['تكلفة الأصناف المباعة (COGS)', Fmt.money(totalCost), '-', defSym],
          ['صافي الربح الفعلي من المبيعات', Fmt.money(realizedProfit), '-', defSym],
        ],
        ['متوسط قيمة الفاتورة', Fmt.money(salesCount > 0 ? netSales / salesCount : 0), '$salesCount فاتورة', defSym],
      ];

      final summaryCur = rawDefCode.isNotEmpty ? rawDefCode : defCode;
      for (final itemRow in byItem.take(25)) {
        final name = '${itemRow['name'] ?? 'صنف'}';
        final qty = ((itemRow['qty'] as num?) ?? 0).toDouble();
        final rawAmt = ((itemRow['amount'] as num?) ?? 0).toDouble();
        final amount = toDisplayCurrency(rawAmt, summaryCur);
        final pct = ((itemRow['percent'] as num?) ?? 0).toDouble();
        rows.add([
          'صنف: $name',
          Fmt.money(amount),
          'الكمية: ${qty.toStringAsFixed(qty.truncateToDouble() == qty ? 0 : 2)} (${pct.toStringAsFixed(1)}%)',
          defSym,
        ]);
      }

      return ReportTable(
        headers: const ['البند / الصنف', 'المبلغ', 'الكمية / التفاصيل', 'العملة'],
        rows: rows,
        summary: [
          ('صافي المبيعات', Fmt.money(netSales)),
          ('عدد فواتير البيع', '$salesCount'),
          if (hasCostData) ('تكلفة المبيعات', Fmt.money(totalCost)),
          if (hasCostData) ('صافي الربح الفعلي', Fmt.money(realizedProfit)),
          if (!hasCostData)
            ('متوسط الفاتورة', Fmt.money(salesCount > 0 ? netSales / salesCount : 0)),
        ],
      );

    case ReportTab.inventoryValuation:
      final defCode = rawDefCode.isNotEmpty
          ? rawDefCode
          : (currencies.isNotEmpty ? currencies.first.code : 'YER');
      final defSym = sym(defCode);

      if (d.items.isNotEmpty) {
        final activeItems = d.items.where((it) => !it.isDeleted).toList()
          ..sort((a, b) => b.stockValue.compareTo(a.stockValue));
        final totalCost = d.inventoryStats['stockCost'] ??
            d.inventoryStats['cost'] ??
            activeItems.fold<double>(
              0.0,
              (s, i) => s + (i.stockCost * rateOf(i.currency)),
            );
        final totalVal = d.inventoryStats['stockValue'] ??
            d.inventoryStats['value'] ??
            activeItems.fold<double>(
              0.0,
              (s, i) => s + (i.stockValue * rateOf(i.currency)),
            );
        final expectedProfit = d.inventoryStats['expectedProfit'] ??
            d.inventoryStats['expected'] ??
            activeItems.fold<double>(
              0.0,
              (s, i) => s + (i.expectedProfit * rateOf(i.currency)),
            );
        final lowCount = activeItems.where((i) => i.low || i.out).length;

        final rows = <List<String>>[
          for (final it in activeItems.take(60))
            [
              it.name,
              it.quantity.toStringAsFixed(it.quantity.truncateToDouble() == it.quantity ? 0 : 2),
              Fmt.money(it.buyPrice),
              Fmt.money(it.stockCost),
              Fmt.money(it.sellPrice),
              Fmt.money(it.stockValue),
              sym(it.currency),
              it.out ? 'نفد' : (it.low ? 'منخفض' : 'متوفر'),
            ],
        ];
        return ReportTable(
          headers: const [
            'الصنف',
            'الكمية',
            'سعر الشراء',
            'تكلفة المخزون',
            'سعر البيع',
            'قيمة البيع',
            'العملة',
            'الحالة',
          ],
          rows: rows,
          summary: [
            ('عدد الأصناف النشطة', '${activeItems.length}'),
            ('تكلفة المخزون ($defSym)', Fmt.money(totalCost)),
            ('القيمة البيعية ($defSym)', Fmt.money(totalVal)),
            ('الربح المتوقع', Fmt.money(expectedProfit)),
            ('نواقص / نافد', '$lowCount'),
          ],
        );
      }

      final itemTxs = d.txs
          .where((t) =>
              t.notes.contains('ITEM:') ||
              t.description.contains('صنف') ||
              t.description.contains('فاتورة'))
          .length;
      return ReportTable(
        headers: const ['المؤشر المخزني', 'القيمة', 'البيان'],
        rows: [
          ['حركات المخزون والمبيعات', '${d.txs.length}', 'إجمالي العمليات المسجلة بالفترة'],
          ['فواتير تتضمن أصنافاً', '$itemTxs', 'فواتير تحتوي على أصناف ومخزون'],
          ['العملة الأساسية للتقييم', defSym, 'العملة المعتمدة لاحتساب الحركات'],
        ],
        summary: [
          ('إجمالي حركات الفترة', '${d.txs.length}'),
          ('فواتير الأصناف', '$itemTxs'),
          ('عملة التقييم', defSym),
        ],
      );
  }
}

class _ReportHubItem {
  final ReportTab tab;
  final String title;
  final String subtitle;
  final IconData icon;
  final Color color;
  final bool managerOnly;

  const _ReportHubItem({
    required this.tab,
    required this.title,
    required this.subtitle,
    required this.icon,
    required this.color,
    this.managerOnly = false,
  });
}

const _kReportHubItems = <_ReportHubItem>[
  _ReportHubItem(
    tab: ReportTab.deviceUserSales,
    title: 'إحصائيات المستخدمين والأجهزة',
    subtitle: 'مبيعات وأداء كل جهاز وكل كاشير وصافي العمليات حسب الفترة',
    icon: Icons.devices_rounded,
    color: Color(0xFF2563EB),
  ),
  _ReportHubItem(
    tab: ReportTab.detail,
    title: 'الأستاذ العام',
    subtitle: 'كشف تفصيلي بجميع القيود والعمليات المالية والمستندات',
    icon: Icons.account_balance_rounded,
    color: Color(0xFF0284C7),
  ),
  _ReportHubItem(
    tab: ReportTab.customerBalances,
    title: 'رصيد العميل',
    subtitle: 'كشف أرصدة العملاء والديون المستحقة لنا وصافي الحسابات',
    icon: Icons.people_alt_rounded,
    color: Color(0xFF10B981),
  ),
  _ReportHubItem(
    tab: ReportTab.supplierBalances,
    title: 'رصيد المورد',
    subtitle: 'كشف مستحقات الموردين والالتزامات المالية وحركة التوريد',
    icon: Icons.local_shipping_rounded,
    color: Color(0xFFF59E0B),
  ),
  _ReportHubItem(
    tab: ReportTab.itemProfits,
    title: 'أرباح البيع',
    subtitle: 'مبيعات الأصناف وتقدير هوامش الربحية للفترة المحددة',
    icon: Icons.trending_up_rounded,
    color: Color(0xFF0D9488),
    managerOnly: true,
  ),
  _ReportHubItem(
    tab: ReportTab.inventoryValuation,
    title: 'رصيد المخزون',
    subtitle: 'تقييم كميات الأصناف والمخزون المتبقي في المستودعات',
    icon: Icons.inventory_2_rounded,
    color: Color(0xFF8B5CF6),
  ),
  _ReportHubItem(
    tab: ReportTab.pl,
    title: 'الأرباح والخسائر',
    subtitle: 'قائمة الدخل الشاملة: الإيرادات والمصروفات والربح التشغيلي',
    icon: Icons.pie_chart_rounded,
    color: Color(0xFFEF4444),
    managerOnly: true,
  ),
  _ReportHubItem(
    tab: ReportTab.period,
    title: 'التحليل الدوري (يومي / شهري)',
    subtitle: 'مقارنة المقبوضات والمدفوعات وصافي التدفق النقدي عبر الفترات',
    icon: Icons.calendar_view_month_rounded,
    color: Color(0xFF6366F1),
  ),
  _ReportHubItem(
    tab: ReportTab.overdue,
    title: 'تجاوز حد الائتمان',
    subtitle: 'الحسابات التي تجاوزت السقف الائتماني المسموح به',
    icon: Icons.warning_amber_rounded,
    color: Color(0xFFDC2626),
  ),
];

Widget _buildHubTile(
  BuildContext context,
  _ReportHubItem item,
  VoidCallback onTap,
) {
  final isDark = Theme.of(context).brightness == Brightness.dark;
  return Container(
    margin: const EdgeInsets.only(bottom: 10),
    decoration: BoxDecoration(
      color: isDark ? const Color(0xFF1E293B) : Colors.white,
      borderRadius: BorderRadius.circular(16),
      border: Border.all(
        color: isDark ? const Color(0xFF334155) : const Color(0xFFE2E8F0),
        width: 1,
      ),
      boxShadow: [
        BoxShadow(
          color: Colors.black.withValues(alpha: isDark ? 0.2 : 0.04),
          blurRadius: 8,
          offset: const Offset(0, 2),
        ),
      ],
    ),
    child: Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 13),
          child: Row(
            children: [
              Container(
                width: 44,
                height: 44,
                decoration: BoxDecoration(
                  color: item.color.withValues(alpha: isDark ? 0.2 : 0.12),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Icon(item.icon, color: item.color, size: 24),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      context.tr(item.title),
                      style: const TextStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      context.tr(item.subtitle),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11.5,
                        color: AppColors.text2Of(context),
                        height: 1.35,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Icon(
                Directionality.of(context) == TextDirection.ltr
                    ? Icons.chevron_right_rounded
                    : Icons.chevron_left_rounded,
                color: isDark ? const Color(0xFF64748B) : const Color(0xFF94A3B8),
                size: 22,
              ),
            ],
          ),
        ),
      ),
    ),
  );
}

Widget _buildDesktopHubGrid(
  BuildContext context,
  WidgetRef ref,
  List<_ReportHubItem> items,
) {
  return LayoutBuilder(
    builder: (ctx, constraints) {
      final cols = constraints.maxWidth >= 900 ? 3 : 2;
      final cardW = (constraints.maxWidth - (12 * (cols - 1))) / cols;
      return Wrap(
        spacing: 12,
        runSpacing: 12,
        children: [
          for (final it in items)
            SizedBox(
              width: cardW,
              child: _buildHubTile(
                context,
                it,
                () {
                  ref.read(reportTabProvider.notifier).state = it.tab;
                  ref.read(reportSelectedCardProvider.notifier).state = null;
                },
              ),
            ),
        ],
      );
    },
  );
}

final _deviceUserFilterProvider = StateProvider<String>((ref) => 'all');

class _ReportView extends ConsumerWidget {
  final ReportTab tab;
  final ReportTable table;
  final ReportData data;
  final ReportSummaryCard? selectedCard;
  const _ReportView({
    required this.tab,
    required this.table,
    required this.data,
    required this.selectedCard,
  });

  Widget _buildInteractiveSummaryGrid(BuildContext context, WidgetRef ref) {
    final isRestaurant = ref.watch(isRestaurantActivityProvider);
    final accountingMode = ref.watch(restaurantAccountingModeProvider);
    final restaurantSimple = isRestaurant && !accountingMode;
    final map = {for (final e in table.summary) e.$1: e.$2};
    final salesVal = map['إجمالي المبيعات'] ?? '0';
    final owedToUsVal = map['إجمالي المستحق لنا'] ?? '0';
    final owedByUsVal = map['إجمالي المستحق علينا'] ?? '0';
    final netVal = map['صافي الرصيد'] ?? '0';
    final txCount = data.txs.length;

    void toggle(ReportSummaryCard c) {
      final cur = ref.read(reportSelectedCardProvider);
      ref.read(reportSelectedCardProvider.notifier).state =
          cur == c ? null : c;
    }

    if (restaurantSimple) {
      final returnsCount = data.txs.where((t) {
        final d = t.description.trim();
        return d.startsWith('مرتجع ') ||
            t.category == 'مرتجع مبيعات' ||
            (t.originalTxId ?? '').trim().isNotEmpty ||
            t.notes.contains('[ORIG_TX:');
      }).length;
      return Row(
        children: [
          Expanded(
            child: _InteractiveReportCard(
              cardKey: const ValueKey('report_card_sales'),
              title: context.tr(ReportSummaryCard.sales.label),
              value: salesVal,
              subBadge: context.tr('عدد الفواتير: $txCount'),
              icon: Icons.point_of_sale_rounded,
              color: AppColors.primaryOf(context),
              selected: selectedCard == ReportSummaryCard.sales,
              onTap: () => toggle(ReportSummaryCard.sales),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: _InteractiveReportCard(
              cardKey: const ValueKey('report_card_returns'),
              title: context.tr('المرتجعات والطلبات'),
              value: '$txCount',
              subBadge: context.tr('المرتجعات: $returnsCount'),
              icon: Icons.receipt_long_rounded,
              color: const Color(0xFF059669),
              selected: false,
              onTap: () => ref.read(reportTabProvider.notifier).state =
                  ReportTab.detail,
            ),
          ),
        ],
      );
    }

    if (isDesktopLayout(context)) {
      final cardSales = _InteractiveReportCard(
        cardKey: const ValueKey('report_card_sales'),
        title: context.tr(ReportSummaryCard.sales.label),
        value: salesVal,
        subBadge: context.tr('عدد العمليات: $txCount'),
        icon: Icons.point_of_sale_rounded,
        color: const Color(0xFF10B981),
        selected: selectedCard == ReportSummaryCard.sales,
        onTap: () => toggle(ReportSummaryCard.sales),
      );
      final cardOwedToUs = _InteractiveReportCard(
        cardKey: const ValueKey('report_card_owed_to_us'),
        title: context.tr(ReportSummaryCard.owedToUs.label),
        value: owedToUsVal,
        icon: Icons.call_received_rounded,
        color: const Color(0xFF0284C7),
        selected: selectedCard == ReportSummaryCard.owedToUs,
        onTap: () => toggle(ReportSummaryCard.owedToUs),
      );
      final cardOwedByUs = _InteractiveReportCard(
        cardKey: const ValueKey('report_card_owed_by_us'),
        title: context.tr(ReportSummaryCard.owedByUs.label),
        value: owedByUsVal,
        icon: Icons.call_made_rounded,
        color: const Color(0xFFEF4444),
        selected: selectedCard == ReportSummaryCard.owedByUs,
        onTap: () => toggle(ReportSummaryCard.owedByUs),
      );
      final cardNet = _InteractiveReportCard(
        cardKey: const ValueKey('report_card_net'),
        title: context.tr(ReportSummaryCard.net.label),
        value: netVal,
        icon: Icons.account_balance_wallet_rounded,
        color: const Color(0xFF7C3AED),
        selected: selectedCard == ReportSummaryCard.net,
        onTap: () => toggle(ReportSummaryCard.net),
      );

      return LayoutBuilder(
        builder: (context, constraints) {
          if (constraints.maxWidth >= 900) {
            return Row(
              children: [
                Expanded(child: cardSales),
                const SizedBox(width: 10),
                Expanded(child: cardOwedToUs),
                const SizedBox(width: 10),
                Expanded(child: cardOwedByUs),
                const SizedBox(width: 10),
                Expanded(child: cardNet),
              ],
            );
          }
          return Column(
            children: [
              Row(
                children: [
                  Expanded(child: cardSales),
                  const SizedBox(width: 10),
                  Expanded(child: cardOwedToUs),
                ],
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(child: cardOwedByUs),
                  const SizedBox(width: 10),
                  Expanded(child: cardNet),
                ],
              ),
            ],
          );
        },
      );
    }

    return Column(
      children: [
        Row(
          children: [
            Expanded(
              child: _InteractiveReportCard(
                cardKey: const ValueKey('report_card_sales'),
                title: context.tr(ReportSummaryCard.sales.label),
                value: salesVal,
                subBadge: context.tr('عدد العمليات: $txCount'),
                icon: Icons.point_of_sale_rounded,
                color: const Color(0xFF10B981),
                selected: selectedCard == ReportSummaryCard.sales,
                onTap: () => toggle(ReportSummaryCard.sales),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: _InteractiveReportCard(
                cardKey: const ValueKey('report_card_owed_to_us'),
                title: context.tr(ReportSummaryCard.owedToUs.label),
                value: owedToUsVal,
                icon: Icons.call_received_rounded,
                color: const Color(0xFF0284C7),
                selected: selectedCard == ReportSummaryCard.owedToUs,
                onTap: () => toggle(ReportSummaryCard.owedToUs),
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(
              child: _InteractiveReportCard(
                cardKey: const ValueKey('report_card_owed_by_us'),
                title: context.tr(ReportSummaryCard.owedByUs.label),
                value: owedByUsVal,
                icon: Icons.call_made_rounded,
                color: const Color(0xFFEF4444),
                selected: selectedCard == ReportSummaryCard.owedByUs,
                onTap: () => toggle(ReportSummaryCard.owedByUs),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: _InteractiveReportCard(
                cardKey: const ValueKey('report_card_net'),
                title: context.tr(ReportSummaryCard.net.label),
                value: netVal,
                icon: Icons.account_balance_wallet_rounded,
                color: const Color(0xFF7C3AED),
                selected: selectedCard == ReportSummaryCard.net,
                onTap: () => toggle(ReportSummaryCard.net),
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildDesktopSummaryStrip(
    BuildContext context,
    List<(String, String)> items,
  ) {
    final primary = AppColors.primaryOf(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final cols = constraints.maxWidth >= 980
            ? (items.length >= 4 ? 4 : items.length)
            : (constraints.maxWidth >= 600 ? 2 : 1);
        final cardW = (constraints.maxWidth - (10 * (cols - 1))) / cols;
        return Wrap(
          spacing: 10,
          runSpacing: 10,
          children: [
            for (final e in items)
              SizedBox(
                width: cardW,
                child: DesktopHeroStatCard(
                  title: context.tr(e.$1),
                  value: e.$2,
                  icon: Icons.analytics_outlined,
                  color: primary,
                ),
              ),
          ],
        );
      },
    );
  }

  Widget _buildDesktopReportTable(BuildContext context, ReportTable t) {
    final cols = <DesktopTableColumn>[
      for (final h in t.headers)
        DesktopTableColumn(
          label: context.tr(h),
          minWidth: h == '#'
              ? 44
              : (h == 'البيان' ||
                      h == 'طبيعة الاحتساب' ||
                      h == 'الجهة / المنفّذ' ||
                      h == 'البند / الصنف' ||
                      h == 'المؤشر المخزني')
                  ? 175
                  : (h == 'الحساب' ||
                          h == 'العميل' ||
                          h == 'المورد' ||
                          h == 'الصنف')
                      ? 145
                      : 102,
          flex: (h == 'البيان' ||
                  h == 'طبيعة الاحتساب' ||
                  h == 'الجهة / المنفّذ' ||
                  h == 'البند / الصنف')
              ? 3
              : (h == 'الحساب' ||
                      h == 'العميل' ||
                      h == 'المورد' ||
                      h == 'الصنف')
                  ? 2
                  : 1,
          alignment: h == '#'
              ? AlignmentDirectional.center
              : AlignmentDirectional.centerStart,
        ),
    ];

    final rows = <DesktopTableRowData>[
      for (final r in t.rows)
        DesktopTableRowData(
          cells: [
            for (var i = 0; i < cols.length; i++)
              () {
                final raw = i < r.length ? r[i] : '';
                final txt = raw.isEmpty ? '—' : context.tr(raw);
                final isNumeric = RegExp(r'^-?[0-9,.]+$').hasMatch(raw.trim());
                final colHeader = t.headers.length > i ? t.headers[i] : '';
                final isBoldCol = i == 0 ||
                    colHeader == 'الحساب' ||
                    colHeader == 'العميل' ||
                    colHeader == 'المورد' ||
                    colHeader == 'الصنف' ||
                    colHeader == 'الجهة / المنفّذ' ||
                    colHeader == 'البند / الصنف';
                return Text(
                  txt,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: isNumeric
                      ? desktopTabularStyle(
                          context,
                          fontSize: 12.5,
                          fontWeight: FontWeight.w800,
                        )
                      : TextStyle(
                          fontSize: 12.5,
                          fontWeight:
                              isBoldCol ? FontWeight.w700 : FontWeight.w500,
                          color: AppColors.textOf(context),
                        ),
                );
              }(),
          ],
        ),
    ];

    return DesktopDataTable(
      columns: cols,
      rows: rows,
      headerBar: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        child: Row(
          children: [
            Icon(
              Icons.table_chart_outlined,
              size: 18,
              color: AppColors.primaryOf(context),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                context.tr(reportDisplayTitle(tab, selectedCard)),
                style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w800,
                  color: AppColors.textOf(context),
                ),
              ),
            ),
            DesktopStatusBadge(
              label: '${t.rows.length} سجل',
              color: AppColors.primaryOf(context),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final isDesktop = isDesktopLayout(context);
    final devUserFilter =
        tab == ReportTab.deviceUserSales ? ref.watch(_deviceUserFilterProvider) : 'all';
    final displayTable = (tab == ReportTab.deviceUserSales && devUserFilter != 'all')
        ? ReportTable(
            headers: table.headers,
            rows: table.rows.where((r) {
              final kindCell = r.length > 1 ? r[1] : '';
              if (devUserFilter == 'devices') return kindCell == 'جهاز نقطة بيع';
              if (devUserFilter == 'users') return kindCell == 'كاشير / مستخدم';
              return true;
            }).toList(),
            summary: table.summary,
          )
        : table;
    final exportPdfBtn = FilledButton.icon(
      onPressed: (displayTable.rows.isEmpty && displayTable.summary.isEmpty)
          ? null
          : () async {
              final stamp = await featureNeedsStamp(ref, Feature.reportsExport);
              if (context.mounted) {
                final scope = ref.read(reportScopeProvider);
                final unit = ref.read(periodUnitProvider);
                final accounts =
                    ref.read(allAccountsProvider).valueOrNull ??
                        const <Account>[];
                final currencies =
                    ref.read(currenciesProvider).valueOrNull ??
                        kDefaultCurrencies;
                final defCur = (ref.read(settingsProvider)
                            .valueOrNull?['defaultCurrency'] ??
                        'YER')
                    .trim();
                await _exportPdf(
                  context,
                  tab,
                  displayTable,
                  selectedCard: selectedCard,
                  scopeLines: buildReportScopeLines(
                    scope: scope,
                    tab: tab,
                    unit: unit,
                    accounts: accounts,
                    currencies: currencies,
                  ),
                  currencies: currencies,
                  defaultCurrency: defCur.isEmpty ? null : defCur,
                  stamp: stamp,
                );
              }
            },
      icon: const Icon(Icons.picture_as_pdf_outlined, size: 18),
      label: Text(context.tr('تصدير PDF')),
    );

    final copyCsvBtn = OutlinedButton.icon(
      onPressed: (displayTable.rows.isEmpty && displayTable.summary.isEmpty)
          ? null
          : () {
              final scope = ref.read(reportScopeProvider);
              final unit = ref.read(periodUnitProvider);
              final accounts =
                  ref.read(allAccountsProvider).valueOrNull ??
                      const <Account>[];
              final currencies =
                  ref.read(currenciesProvider).valueOrNull ??
                      kDefaultCurrencies;
              _copyCsv(
                context,
                tab,
                displayTable,
                selectedCard: selectedCard,
                scopeLines: buildReportScopeLines(
                  scope: scope,
                  tab: tab,
                  unit: unit,
                  accounts: accounts,
                  currencies: currencies,
                ),
              );
            },
      icon: const Icon(Icons.table_view_outlined, size: 18),
      label: Text(context.tr('نسخ CSV')),
    );

    return Column(
      children: [
        if (tab == ReportTab.period)
          Padding(
            padding: EdgeInsets.symmetric(horizontal: isDesktop ? 0 : 14),
            child: Row(
              children: PeriodUnit.values
                  .map(
                    (u) => Padding(
                      padding: const EdgeInsetsDirectional.only(end: 8),
                      child: ChoiceChip(
                        selected: ref.watch(periodUnitProvider) == u,
                        onSelected: (_) =>
                            ref.read(periodUnitProvider.notifier).state = u,
                        label: Text(u.label),
                      ),
                    ),
                  )
                  .toList(),
            ),
          ),
        if (tab == ReportTab.deviceUserSales)
          Padding(
            padding: EdgeInsets.symmetric(horizontal: isDesktop ? 0 : 14),
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  for (final opt in const [
                    ('all', 'الكل (الأجهزة والمستخدمون)'),
                    ('devices', 'الأجهزة فقط'),
                    ('users', 'المستخدمون / الكاشيرات'),
                  ])
                    Padding(
                      padding: const EdgeInsetsDirectional.only(end: 8),
                      child: ChoiceChip(
                        selected: devUserFilter == opt.$1,
                        onSelected: (_) => ref
                            .read(_deviceUserFilterProvider.notifier)
                            .state = opt.$1,
                        label: Text(context.tr(opt.$2)),
                      ),
                    ),
                ],
              ),
            ),
          ),
        Expanded(
          // (دفعة 58) سحب للأسفل = تحديث فوري للبيانات.
          child: RefreshIndicator(
            onRefresh: () async => bump(ref),
            child: () {
              final isRestaurant = ref.watch(isRestaurantActivityProvider);
              final accountingMode = ref.watch(restaurantAccountingModeProvider);
              final restaurantSimple = isRestaurant && !accountingMode;
              final isManager = _canAccessManagerReports(ref);
              final allowedSet = allowedReportTabs(
                restaurantSimple: restaurantSimple,
                isManager: isManager,
              ).toSet();

              final visibleHubItems = _kReportHubItems.where((it) {
                if (it.managerOnly && !isManager) return false;
                if (!allowedSet.contains(it.tab)) return false;
                return true;
              }).toList();

              return ListView(
                padding: EdgeInsets.fromLTRB(
                  isDesktop ? 0 : 14,
                  isDesktop ? 6 : 10,
                  isDesktop ? 0 : 14,
                  isDesktop ? 24 : 96,
                ),
                children: [
                  if (tab != ReportTab.summary) ...[
                    Container(
                      margin: const EdgeInsets.only(bottom: 12),
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                      decoration: BoxDecoration(
                        color: AppColors.primarySoftOf(context),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(
                          color: AppColors.primaryOf(context).withValues(alpha: 0.2),
                        ),
                      ),
                      child: Row(
                        children: [
                          InkWell(
                            borderRadius: BorderRadius.circular(8),
                            onTap: () {
                              ref.read(reportTabProvider.notifier).state = ReportTab.summary;
                              ref.read(reportSelectedCardProvider.notifier).state = null;
                            },
                            child: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    Directionality.of(context) == TextDirection.ltr
                                        ? Icons.arrow_back_rounded
                                        : Icons.arrow_forward_rounded,
                                    size: 16,
                                    color: AppColors.primaryOf(context),
                                  ),
                                  const SizedBox(width: 6),
                                  Text(
                                    context.tr('دليل التقارير'),
                                    style: TextStyle(
                                      fontWeight: FontWeight.w800,
                                      fontSize: 13,
                                      color: AppColors.primaryOf(context),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Text('•', style: TextStyle(color: AppColors.text3Of(context))),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              context.tr(tab.label),
                              style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 13.5),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                  if (tab == ReportTab.summary) ...[
                    _buildInteractiveSummaryGrid(context, ref),
                    const SizedBox(height: 14),
                    if (selectedCard == null) ...[
                      Padding(
                        padding: const EdgeInsets.fromLTRB(4, 4, 4, 10),
                        child: Row(
                          children: [
                            Icon(
                              Icons.dashboard_customize_rounded,
                              size: 20,
                              color: AppColors.primaryOf(context),
                            ),
                            const SizedBox(width: 8),
                            Text(
                              context.tr('دليل التقارير المحاسبية'),
                              style: const TextStyle(
                                fontSize: 15.5,
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                          ],
                        ),
                      ),
                      if (isDesktop)
                        _buildDesktopHubGrid(context, ref, visibleHubItems)
                      else
                        for (final item in visibleHubItems)
                          _buildHubTile(
                            context,
                            item,
                            () {
                              ref.read(reportTabProvider.notifier).state = item.tab;
                              ref.read(reportSelectedCardProvider.notifier).state = null;
                            },
                          ),
                      const SizedBox(height: 16),
                      Padding(
                        padding: const EdgeInsets.fromLTRB(4, 8, 4, 8),
                        child: Text(
                          context.tr('ملخص الأرصدة حسب العملات'),
                          style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w800),
                        ),
                      ),
                    ],
                  ] else if (table.summary.isNotEmpty) ...[
                    if (isDesktop)
                      _buildDesktopSummaryStrip(context, table.summary)
                    else
                      StatCardGrid(
                        children: table.summary
                            .map(
                              (e) => StatCard(
                                title: e.$1,
                                value: e.$2,
                                icon: Icons.analytics_outlined,
                                color: AppColors.primaryOf(context),
                              ),
                            )
                            .toList(),
                      ),
                    const SizedBox(height: 14),
                  ],
                if (tab == ReportTab.pl) ...[
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                    decoration: BoxDecoration(
                      color: AppColors.primaryOf(context).withValues(alpha: 0.08),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                        color: AppColors.primaryOf(context).withValues(alpha: 0.25),
                      ),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(
                          Icons.info_outline_rounded,
                          size: 18,
                          color: AppColors.primaryOf(context),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            context.tr(
                              'ملاحظة: يعتمد تقرير الإيرادات والمصروفات على الصافي التشغيلي/النقدي (الإيرادات − المصروفات) ولا يخصم تكلفة البضاعة المباعة (COGS).',
                            ),
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: AppColors.textOf(context),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                ],
                if (displayTable.rows.isEmpty)
                  EmptyState(
                    icon: Icons.bar_chart_outlined,
                    title: context.tr('لا بيانات في هذه الفترة'),
                    message: context.tr('وسّع الفترة أو غيّر المرشّحات.'),
                  )
                else if (isDesktop)
                  _buildDesktopReportTable(context, displayTable)
                else
                  Card(
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: DataTable(
                        headingRowHeight: 42,
                        dataRowMinHeight: 38,
                        dataRowMaxHeight: 48,
                        columns: displayTable.headers
                            .map(
                              (h) => DataColumn(
                                label: Text(
                                  context.tr(h),
                                  style: const TextStyle(
                                    fontWeight: FontWeight.w800,
                                    fontSize: 12.5,
                                  ),
                                ),
                              ),
                            )
                            .toList(),
                        rows: displayTable.rows
                            .map(
                              (r) => DataRow(
                                cells: r
                                    .map(
                                      (c) => DataCell(
                                        Text(
                                          c.isEmpty ? '—' : context.tr(c),
                                          style:
                                              const TextStyle(fontSize: 12.5),
                                        ),
                                      ),
                                    )
                                    .toList(),
                              ),
                            )
                            .toList(),
                      ),
                    ),
                  ),
                const SizedBox(height: 14),
                if (isDesktop)
                  Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      copyCsvBtn,
                      const SizedBox(width: 10),
                      exportPdfBtn,
                    ],
                  )
                else
                  Row(
                    children: [
                      Expanded(child: exportPdfBtn),
                      const SizedBox(width: 10),
                      Expanded(child: copyCsvBtn),
                    ],
                  ),
                ],
              );
            }(),
          ),
        ),
      ],
    );
  }

  Future<void> _copyCsv(
    BuildContext context,
    ReportTab tab,
    ReportTable t, {
    ReportSummaryCard? selectedCard,
    List<String> scopeLines = const [],
  }) async {
    final csv = formatReportCsv(
      title: reportDisplayTitle(tab, selectedCard),
      scopeLines: scopeLines,
      table: t,
      translate: (s) => context.tr(s),
    );
    await Clipboard.setData(ClipboardData(text: csv));
    if (context.mounted) showSnack(context, 'تم نسخ التقرير بصيغة CSV');
  }

  Future<void> _exportPdf(
    BuildContext context,
    ReportTab tab,
    ReportTable t, {
    ReportSummaryCard? selectedCard,
    List<String> scopeLines = const [],
    List<CurrencyDef> currencies = const [],
    String? defaultCurrency,
    bool stamp = false,
  }) async {
    // (2026-09-24) تحميل موحّد عبر خدمة الخطوط: مصدر واحد، تخزين مؤقت،
    // ورسالة خطأ صريحة إن تعذّر التحميل بدل PDF صامت بلا حروف عربية.
    final cleanTitle = PdfFonts.sanitize(
      context.tr(reportDisplayTitle(tab, selectedCard)),
    );
    final cleanHeaders = t.headers
        .map((h) => PdfFonts.sanitize(context.tr(h)))
        .toList(growable: false);
    final cleanRows = t.rows
        .map(
          (r) => r
              .map(
                (c) => c.isEmpty ? '-' : PdfFonts.sanitize(context.tr(c)),
              )
              .toList(growable: false),
        )
        .toList(growable: false);
    final fonts = await PdfFonts.load();
    final regular = fonts.base;
    final bold = fonts.bold;

    final doc = pw.Document(
      // الثيم على المستند نفسه: يضمن الخط العربي لأي صفحة تُضاف لاحقاً
      // حتى لو لم تُعيّن pageTheme صراحةً.
      theme: fonts.theme,
    );
    doc.addPage(
      pw.MultiPage(
        // (دفعة 65-ب) طبقة خلفية على **كل** صفحة: ختم مائي مائل بنص
        // التطبيق، شفاف فلا يحجب الأرقام ويظهر في الطباعة والمشاركة معاً.
        pageTheme: pw.PageTheme(
          pageFormat: PdfPageFormat.a4,
          textDirection: pw.TextDirection.rtl,
          theme: pw.ThemeData.withFont(base: regular, bold: bold),
          margin: const pw.EdgeInsets.all(28),
          buildBackground: stamp
              ? (ctx) => pw.Watermark.text(
                    PdfFonts.sanitize(kWatermarkText),
                    angle: 0.6,
                    style: pw.TextStyle(
                      font: bold,
                      fontSize: 22,
                      color: const PdfColor(0.06, 0.46, 0.43, 0.12),
                    ),
                  )
              : null,
        ),
        build: (ctx) => [
          pw.Text(cleanTitle, style: pw.TextStyle(fontSize: 18, font: bold)),
          pw.SizedBox(height: 4),
          pw.Text(
            PdfFonts.sanitize('تاريخ الإصدار: ${Fmt.dateTime(DateTime.now())}'),
            style: const pw.TextStyle(
              fontSize: 9,
              color: PdfColor.fromInt(0xFF5B6B83),
            ),
          ),
          if (scopeLines.isNotEmpty) ...[
            pw.SizedBox(height: 4),
            pw.Text(
              PdfFonts.sanitize(scopeLines.map((l) => context.tr(l)).join('  |  ')),
              style: const pw.TextStyle(
                fontSize: 9,
                color: PdfColor.fromInt(0xFF475569),
              ),
            ),
          ],
          pw.SizedBox(height: 12),
          // احتساب إجمالي التقرير لجميع التبويبات لعرض ملخص إحصائي واضح في ملف PDF
          () {
            final effectiveSummary = buildPdfReportSummary(
              tab,
              t,
              currencies: currencies,
              defaultCurrency: defaultCurrency,
            );
            if (effectiveSummary.isEmpty) return pw.SizedBox.shrink();
            return pw.Column(
              crossAxisAlignment: pw.CrossAxisAlignment.start,
              children: [
                pw.Text(
                  PdfFonts.sanitize('إجمالي التقرير:'),
                  style: pw.TextStyle(
                    fontSize: 10,
                    font: bold,
                    color: const PdfColor.fromInt(0xFF0F172A),
                  ),
                ),
                pw.SizedBox(height: 6),
                pw.Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: effectiveSummary
                      .map(
                        (e) => pw.Container(
                          width: 120,
                          padding: const pw.EdgeInsets.all(8),
                          decoration: pw.BoxDecoration(
                            color: const PdfColor.fromInt(0xFFF1F5F9),
                            borderRadius: pw.BorderRadius.circular(6),
                          ),
                          child: pw.Column(
                            crossAxisAlignment: pw.CrossAxisAlignment.start,
                            children: [
                              pw.Text(
                                PdfFonts.sanitize(context.tr(e.$1)),
                                style: const pw.TextStyle(
                                  fontSize: 8,
                                  color: PdfColor.fromInt(0xFF334155),
                                ),
                              ),
                              pw.SizedBox(height: 2),
                              pw.Text(
                                PdfFonts.sanitize(e.$2),
                                style: pw.TextStyle(
                                  fontSize: 12,
                                  font: bold,
                                  color: const PdfColor.fromInt(0xFF0F172A),
                                ),
                              ),
                            ],
                          ),
                        ),
                      )
                      .toList(),
                ),
                pw.SizedBox(height: 14),
              ],
            );
          }(),
          if (cleanRows.isNotEmpty)
            pw.TableHelper.fromTextArray(
              headers: cleanHeaders,
              data: cleanRows,
              headerStyle: pw.TextStyle(
                font: bold,
                fontSize: 10,
                color: const PdfColor.fromInt(0xFF0F172A),
              ),
              cellStyle: const pw.TextStyle(
                fontSize: 9,
                color: PdfColor.fromInt(0xFF0F172A),
              ),
              headerDecoration: const pw.BoxDecoration(
                color: PdfColor.fromInt(0xFFF1F5F9),
              ),
              cellAlignment: pw.Alignment.centerRight,
              border: pw.TableBorder.all(
                color: const PdfColor.fromInt(0xFFE2E8F2),
                width: .5,
              ),
            ),
        ],
      ),
    );

    await Printing.layoutPdf(
      onLayout: (_) => doc.save(),
      name: 'report-${tab.name}.pdf',
    );
  }
}

/// (المتطلب 4-ب) بطاقة إحصائية تفاعلية في شبكة (2×2) بشاشة التقارير:
/// تدعم النقر والتمييز بإطار واضح، وأيقونة ولون دلالي مميز، مع شارة فرعية لعدد العمليات.
class _InteractiveReportCard extends StatelessWidget {
  final Key? cardKey;
  final String title;
  final String value;
  final String? subBadge;
  final IconData icon;
  final Color color;
  final bool selected;
  final VoidCallback onTap;

  const _InteractiveReportCard({
    this.cardKey,
    required this.title,
    required this.value,
    this.subBadge,
    required this.icon,
    required this.color,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    if (isDesktopLayout(context)) {
      final bg = selected
          ? Color.alphaBlend(
              color.withValues(alpha: isDark ? 0.18 : 0.10),
              AppColors.surfaceOf(context),
            )
          : Color.alphaBlend(
              color.withValues(alpha: isDark ? 0.09 : 0.05),
              AppColors.surfaceOf(context),
            );
      return Material(
        color: bg,
        borderRadius: BorderRadius.circular(14),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: cardKey,
          onTap: onTap,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 160),
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 13),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(14),
              border: Border.all(
                color: selected
                    ? color
                    : color.withValues(alpha: isDark ? 0.28 : 0.18),
                width: selected ? 1.8 : 1.0,
              ),
            ),
            child: Row(
              children: [
                Container(
                  width: 44,
                  height: 44,
                  decoration: BoxDecoration(
                    color: color,
                    shape: BoxShape.circle,
                    boxShadow: [
                      BoxShadow(
                        color: color.withValues(alpha: 0.22),
                        blurRadius: 8,
                        offset: const Offset(0, 3),
                      ),
                    ],
                  ),
                  alignment: Alignment.center,
                  child: Icon(icon, size: 21, color: Colors.white),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w800,
                          color: AppColors.text2Of(context),
                        ),
                      ),
                      const SizedBox(height: 2),
                      FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: AlignmentDirectional.centerStart,
                        child: Text(
                          value,
                          style: TextStyle(
                            fontSize: 20,
                            fontWeight: FontWeight.w900,
                            color: color,
                            fontFeatures: const [FontFeature.tabularFigures()],
                            height: 1.2,
                          ),
                        ),
                      ),
                      if (subBadge != null) ...[
                        const SizedBox(height: 2),
                        Text(
                          subBadge!,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w700,
                            color: AppColors.text3Of(context),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return Material(
      color: selected
          ? color.withValues(alpha: isDark ? 0.18 : 0.08)
          : AppColors.surfaceOf(context),
      borderRadius: BorderRadius.circular(16),
      child: InkWell(
        key: cardKey,
        borderRadius: BorderRadius.circular(16),
        onTap: onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 180),
          padding: const EdgeInsets.fromLTRB(12, 11, 12, 11),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(16),
            border: Border.all(
              color: selected ? color : AppColors.borderOf(context),
              width: selected ? 2.0 : 1.0,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Container(
                    width: 30,
                    height: 30,
                    decoration: BoxDecoration(
                      color: color.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(9),
                    ),
                    child: Icon(icon, size: 17, color: color),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w800,
                        color: AppColors.text2Of(context),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  Expanded(
                    child: Text(
                      value,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 16.5,
                        fontWeight: FontWeight.w900,
                        color: selected ? color : AppColors.textOf(context),
                      ),
                    ),
                  ),
                  if (subBadge != null) ...[
                    const SizedBox(width: 4),
                    Flexible(
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 5,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: color.withValues(alpha: 0.14),
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Text(
                          subBadge!,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 9.5,
                            fontWeight: FontWeight.w800,
                            color: color,
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

String reportDisplayTitle(ReportTab tab, ReportSummaryCard? selectedCard) {
  if (tab == ReportTab.summary && selectedCard != null) {
    return '${tab.label} - ${selectedCard.label}';
  }
  return tab.label;
}

List<String> buildReportScopeLines({
  required ReportScope scope,
  required ReportTab tab,
  required PeriodUnit unit,
  required List<Account> accounts,
  required List<CurrencyDef> currencies,
}) {
  final lines = <String>[
    'الفترة: ${Fmt.date(scope.from)} - ${Fmt.date(scope.to)}',
  ];
  if (tab == ReportTab.period) {
    lines.add('التجميع: ${unit.label}');
  }
  if (scope.currency != null && scope.currency!.trim().isNotEmpty) {
    final cur = currencies
        .where((c) => c.code == scope.currency)
        .firstOrNull;
    lines.add(
      'العملة: ${cur != null ? '${cur.name} (${cur.code})' : scope.currency}',
    );
  }
  if (scope.accountId != null) {
    final accName = accounts
        .where((a) => a.id == scope.accountId)
        .firstOrNull
        ?.name;
    lines.add('الحساب: ${accName ?? scope.accountId}');
  }
  if (scope.cashier != null && scope.cashier!.trim().isNotEmpty) {
    lines.add('الموظف: ${scope.cashier}');
  }
  return lines;
}

String formatReportCsv({
  required String title,
  required List<String> scopeLines,
  required ReportTable table,
  String Function(String)? translate,
}) {
  String clean(String raw) {
    final t = translate != null ? translate(raw) : raw;
    return PdfFonts.sanitize(t).trim();
  }

  String esc(String cell) => '"${cell.replaceAll('"', '""')}"';

  final b = StringBuffer();
  if (table.headers.isNotEmpty) {
    b.writeln(table.headers.map((h) => esc(clean(h))).join(','));
  }
  for (final r in table.rows) {
    b.writeln(
      r.map((c) => esc(c.isEmpty ? '-' : clean(c))).join(','),
    );
  }
  if (table.summary.isNotEmpty) {
    if (b.isNotEmpty) b.writeln();
    b.writeln('${esc(clean('الملخص'))},${esc(clean('القيمة'))}');
    for (final e in table.summary) {
      b.writeln('${esc(clean(e.$1))},${esc(clean(e.$2))}');
    }
  }
  if (clean(title).isNotEmpty || scopeLines.isNotEmpty) {
    if (b.isNotEmpty) b.writeln();
    if (clean(title).isNotEmpty) {
      b.writeln('${esc(clean('التقرير'))},${esc(clean(title))}');
    }
    for (final line in scopeLines) {
      final idx = line.indexOf(':');
      if (idx > 0) {
        final k = line.substring(0, idx).trim();
        final v = line.substring(idx + 1).trim();
        b.writeln('${esc(clean(k))},${esc(clean(v))}');
      } else {
        b.writeln(esc(clean(line)));
      }
    }
  }
  return b.toString();
}

List<(String, String)> buildPdfReportSummary(
  ReportTab tab,
  ReportTable t, {
  List<CurrencyDef> currencies = const [],
  String? defaultCurrency,
}) {
  if (t.summary.isNotEmpty) return t.summary;
  if (t.rows.isEmpty) return const [];

  double parseMoney(String s) =>
      double.tryParse(s.replaceAll(RegExp(r'[^0-9.-]'), '')) ?? 0.0;

  final rateOf = _buildCurrencyRateResolver(currencies, defaultCurrency);
  final rawDefCode = (defaultCurrency ?? '').trim().toUpperCase();
  var defSym = rawDefCode;
  if (currencies.isNotEmpty) {
    final targetCode =
        rawDefCode.isNotEmpty ? rawDefCode : currencies.first.code.toUpperCase();
    for (final c in currencies) {
      if (c.code.trim().toUpperCase() == targetCode) {
        defSym = c.symbol;
        break;
      }
    }
  }

  String? resolveCurCode(String token) {
    final norm = token.trim();
    if (norm.isEmpty) return null;
    for (final c in currencies) {
      if (c.code.trim().toUpperCase() == norm.toUpperCase() ||
          c.symbol.trim() == norm) {
        return c.code;
      }
    }
    return null;
  }

  (String, String) summarizeMixedAmount(
    String label,
    List<(double amount, String curToken)> entries,
  ) {
    final rowCurs = entries
        .map((e) => e.$2.trim())
        .where((s) => s.isNotEmpty)
        .toSet();
    if (rowCurs.length <= 1) {
      final raw = entries.fold<double>(0.0, (s, e) => s + e.$1);
      return (label, Fmt.money(raw));
    }
    if (currencies.isNotEmpty) {
      var canConvert = true;
      var conv = 0.0;
      for (final e in entries) {
        final code = resolveCurCode(e.$2);
        if (code == null) {
          canConvert = false;
          break;
        }
        conv += e.$1 * rateOf(code);
      }
      if (canConvert) {
        final symLabel = defSym.isNotEmpty ? ' ($defSym)' : '';
        return ('$label$symLabel', Fmt.money(conv));
      }
    }
    return (label, 'متعدد العملات');
  }

  switch (tab) {
    case ReportTab.period:
      double sumIn = 0, sumOut = 0, sumNet = 0;
      for (final r in t.rows) {
        if (r.length >= 4) {
          sumIn += parseMoney(r[1]);
          sumOut += parseMoney(r[2]);
          sumNet += parseMoney(r[3]);
        }
      }
      return [
        ('إجمالي الإيرادات / القبض', Fmt.money(sumIn)),
        ('إجمالي المصروفات / الصرف', Fmt.money(sumOut)),
        ('صافي الفترة', Fmt.money(sumNet)),
      ];
    case ReportTab.account:
      var totalOps = 0;
      final balEntries = <(double, String)>[];
      for (final r in t.rows) {
        if (r.length >= 4) {
          totalOps += int.tryParse(r[2].replaceAll(RegExp(r'[^0-9]'), '')) ?? 0;
          balEntries.add((parseMoney(r[3]), r.length >= 5 ? r[4] : ''));
        }
      }
      return [
        ('إجمالي عدد الحسابات', '${t.rows.length}'),
        ('إجمالي العمليات', '$totalOps'),
        summarizeMixedAmount('مجموع الأرصدة', balEntries),
      ];
    case ReportTab.currency:
      double sumIn = 0, sumOut = 0, sumNet = 0;
      var totalOps = 0;
      for (final r in t.rows) {
        if (r.length >= 5) {
          totalOps += int.tryParse(r[1].replaceAll(RegExp(r'[^0-9]'), '')) ?? 0;
          sumIn += parseMoney(r[2]);
          sumOut += parseMoney(r[3]);
          sumNet += parseMoney(r[4]);
        }
      }
      final isMulti = t.rows.length > 1;
      return [
        ('إجمالي العمليات', '$totalOps'),
        ('إجمالي المقبوضات', isMulti ? 'متعدد العملات' : Fmt.money(sumIn)),
        ('إجمالي المدفوعات', isMulti ? 'متعدد العملات' : Fmt.money(sumOut)),
        ('الصافي الكلي', isMulti ? 'متعدد العملات' : Fmt.money(sumNet)),
      ];
    case ReportTab.topDebt:
      final debtEntries = <(double, String)>[];
      for (final r in t.rows) {
        if (r.length >= 3) {
          debtEntries.add((parseMoney(r[2]), r.length >= 4 ? r[3] : ''));
        }
      }
      return [
        ('عدد كبار المدينين', '${t.rows.length}'),
        summarizeMixedAmount('إجمالي الديون المستحقة لنا', debtEntries),
      ];
    case ReportTab.topActive:
      var totalOps = 0;
      final balEntries = <(double, String)>[];
      for (final r in t.rows) {
        if (r.length >= 4) {
          totalOps += int.tryParse(r[2].replaceAll(RegExp(r'[^0-9]'), '')) ?? 0;
          balEntries.add((parseMoney(r[3]), r.length >= 5 ? r[4] : ''));
        }
      }
      return [
        ('عدد الحسابات بالقائمة', '${t.rows.length}'),
        ('مجموع العمليات', '$totalOps'),
        summarizeMixedAmount('مجموع الأرصدة', balEntries),
      ];
    case ReportTab.overdue:
      final overEntries = <(double, String)>[];
      for (final r in t.rows) {
        if (r.length >= 4) {
          overEntries.add((parseMoney(r[3]), r.length >= 5 ? r[4] : ''));
        }
      }
      return [
        ('الحسابات المتجاوزة', '${t.rows.length}'),
        summarizeMixedAmount('إجمالي مبالغ التجاوز', overEntries),
      ];
    case ReportTab.categories:
      double sumBal = 0;
      var totalAccs = 0;
      for (final r in t.rows) {
        if (r.length >= 3) {
          totalAccs += int.tryParse(r[1].replaceAll(RegExp(r'[^0-9]'), '')) ?? 0;
          sumBal += parseMoney(r[2]);
        }
      }
      return [
        ('عدد التصنيفات', '${t.rows.length}'),
        ('إجمالي الحسابات', '$totalAccs'),
        ('إجمالي الأرصدة', Fmt.money(sumBal)),
      ];
    default:
      return [
        ('إجمالي السجلات', '${t.rows.length}'),
      ];
  }
}
