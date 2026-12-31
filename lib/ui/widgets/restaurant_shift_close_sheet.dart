import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/accounting.dart';
import '../../core/diagnostic_logger.dart';
import '../../core/format.dart';
import '../../core/models.dart';
import '../../core/restaurant_ops.dart';
import '../../core/theme.dart';
import '../../data/providers.dart';
import '../../core/l10n.dart';

/// فتح نافذة/شريحة إقفال اليومية السريع للمطعم بضغطة واحدة.
Future<void> showRestaurantShiftCloseSheet(
  BuildContext context, {
  DateTime? initialDay,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: Colors.transparent,
    builder: (ctx) => Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 640),
        child: FractionallySizedBox(
          heightFactor: 0.88,
          child: RestaurantShiftCloseSheet(initialDay: initialDay),
        ),
      ),
    ),
  );
}

class RestaurantShiftCloseSheet extends ConsumerStatefulWidget {
  final DateTime? initialDay;
  final List<Tx>? preloadedTxs;

  const RestaurantShiftCloseSheet({
    super.key,
    this.initialDay,
    this.preloadedTxs,
  });

  @override
  ConsumerState<RestaurantShiftCloseSheet> createState() =>
      _RestaurantShiftCloseSheetState();
}

class _RestaurantShiftCloseSheetState
    extends ConsumerState<RestaurantShiftCloseSheet> {
  late DateTime _selectedDay;
  bool _loading = true;
  String? _error;
  List<Tx> _dayTxs = const <Tx>[];

  @override
  void initState() {
    super.initState();
    final base = widget.initialDay ?? DateTime.now();
    _selectedDay = DateTime(base.year, base.month, base.day);
    if (widget.preloadedTxs != null) {
      _dayTxs = widget.preloadedTxs!;
      _loading = false;
    } else {
      Future.microtask(_loadDay);
    }
  }

  Future<void> _loadDay() async {
    if (!mounted) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final start = DateTime(
        _selectedDay.year,
        _selectedDay.month,
        _selectedDay.day,
      );
      final end = DateTime(
        _selectedDay.year,
        _selectedDay.month,
        _selectedDay.day,
        23,
        59,
        59,
        999,
      );
      final txs = await ref.read(repoProvider).transactions(
            from: start,
            to: end,
          );
      if (!mounted) return;
      setState(() {
        _dayTxs = txs;
        _loading = false;
      });
    } catch (e, st) {
      DiagnosticLogger.instance.recordError(
        'restaurant_shift_close.load_day',
        e,
        stackTrace: st,
      );
      if (!mounted) return;
      setState(() {
        _error = mounted ? context.tr('تعذر تحميل بيانات اليومية', 'Failed to load daily shift data') : 'تعذر تحميل بيانات اليومية';
        _loading = false;
      });
    }
  }

  CurrencyDef _resolveCurrency(
    Map<String, String> settings,
    List<CurrencyDef> currencies,
  ) {
    final list = currencies.isEmpty ? kDefaultCurrencies : currencies;
    final defCode = (settings['defaultCurrency'] ?? '').trim().toUpperCase();
    if (defCode.isNotEmpty) {
      for (final c in list) {
        if (c.code.trim().toUpperCase() == defCode) return c;
      }
    }
    return list.first;
  }

  Future<void> _pickDate() async {
    final now = DateTime.now();
    final picked = await showDatePicker(
      context: context,
      initialDate: _selectedDay,
      firstDate: DateTime(now.year - 3),
      lastDate: DateTime(now.year + 1),
    );
    if (picked == null || !mounted) return;
    setState(() {
      _selectedDay = DateTime(picked.year, picked.month, picked.day);
    });
    await _loadDay();
  }

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final surface = AppColors.surfaceOf(context);
    final surface2 = AppColors.surface2Of(context);
    final border = AppColors.borderOf(context);
    final primary = AppColors.primaryOf(context);
    final green = AppColors.greenOf(context);
    final danger = AppColors.dangerOf(context);
    final textColor = AppColors.textOf(context);
    final text2Color = AppColors.text2Of(context);

    final settings = ref.watch(settingsProvider).valueOrNull ?? const {};
    final currencies =
        ref.watch(currenciesProvider).valueOrNull ?? kDefaultCurrencies;
    final cur = _resolveCurrency(settings, currencies);

    final summary = computeRestaurantShiftSummary(
      _dayTxs,
      day: _selectedDay,
      currencyCode: cur.code,
    );

    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final yesterday = today.subtract(const Duration(days: 1));
    final isToday = _selectedDay == today;
    final isYesterday = _selectedDay == yesterday;

    String money(double v) => '${Fmt.money(v, cur.decimal)} ${cur.symbol}';

    return Material(
      key: const ValueKey('restaurant_shift_close_sheet'),
      color: surface,
      borderRadius: const BorderRadius.vertical(top: Radius.circular(22)),
      clipBehavior: Clip.antiAlias,
      child: Column(
        children: [
          const SizedBox(height: 10),
          Container(
            width: 44,
            height: 4,
            decoration: BoxDecoration(
              color: border,
              borderRadius: BorderRadius.circular(4),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 10),
            child: Row(
              children: [
                Container(
                  width: 38,
                  height: 38,
                  decoration: BoxDecoration(
                    color: primary.withValues(alpha: dark ? 0.22 : 0.12),
                    borderRadius: BorderRadius.circular(11),
                  ),
                  child: Icon(
                    Icons.event_available_rounded,
                    color: primary,
                    size: 21,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        context.tr('إقفال اليومية السريع للمطعم', 'Quick Restaurant Daily Close'),
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w900,
                          color: textColor,
                        ),
                      ),
                      Text(
                        '${context.tr('التاريخ:', 'Date:')} ${formatDailyOrderKey(_selectedDay)} • ${context.tr('العملة:', 'Currency:')} ${context.tr(cur.name)}',
                        style: TextStyle(
                          fontSize: 12,
                          color: text2Color,
                        ),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: context.tr('تحديث', 'Refresh'),
                  onPressed: _loading ? null : _loadDay,
                  icon: const Icon(Icons.refresh_rounded),
                ),
                IconButton(
                  tooltip: context.tr('إغلاق', 'Close'),
                  onPressed: () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.close_rounded),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Row(
              children: [
                ChoiceChip(
                  label: Text(context.tr('اليوم', 'Today')),
                  selected: isToday,
                  onSelected: (_) {
                    if (!isToday) {
                      setState(() => _selectedDay = today);
                      _loadDay();
                    }
                  },
                ),
                const SizedBox(width: 8),
                ChoiceChip(
                  label: Text(context.tr('أمس', 'Yesterday')),
                  selected: isYesterday,
                  onSelected: (_) {
                    if (!isYesterday) {
                      setState(() => _selectedDay = yesterday);
                      _loadDay();
                    }
                  },
                ),
                const Spacer(),
                OutlinedButton.icon(
                  onPressed: widget.preloadedTxs != null ? null : _pickDate,
                  icon: const Icon(Icons.calendar_today_rounded, size: 16),
                  label: Text(formatDailyOrderKey(_selectedDay)),
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),
          Divider(height: 1, color: border),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : _error != null
                    ? Center(
                        child: Padding(
                          padding: const EdgeInsets.all(24),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(Icons.error_outline_rounded,
                                  color: danger, size: 36),
                              const SizedBox(height: 8),
                              Text(_error!, style: TextStyle(color: textColor)),
                              const SizedBox(height: 12),
                              FilledButton.icon(
                                onPressed: _loadDay,
                                icon: const Icon(Icons.refresh_rounded),
                                label: Text(context.tr('إعادة المحاولة', 'Retry')),
                              ),
                            ],
                          ),
                        ),
                      )
                    : ListView(
                        padding: const EdgeInsets.all(16),
                        children: [
                          // 1) بطاقات المؤشرات الرئيسية
                          Row(
                            children: [
                              Expanded(
                                child: _StatTile(
                                  title: context.tr('إجمالي المبيعات', 'Total Sales'),
                                  value: money(summary.grossSales),
                                  accent: primary,
                                  surface: surface2,
                                  border: border,
                                ),
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: _StatTile(
                                  title: context.tr('صافي المبيعات', 'Net Sales'),
                                  value: money(summary.netSales),
                                  accent: green,
                                  surface: surface2,
                                  border: border,
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 10),
                          Row(
                            children: [
                              Expanded(
                                child: _StatTile(
                                  title: context.tr('عدد الطلبات', 'Orders Count'),
                                  value: '${summary.totalOrders}',
                                  accent: primary,
                                  surface: surface2,
                                  border: border,
                                ),
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: _StatTile(
                                  title: context.tr('متوسط الطلب', 'Average Order'),
                                  value: money(summary.averageOrder),
                                  accent: AppColors.accent,
                                  surface: surface2,
                                  border: border,
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 14),

                          // 2) تفصيل أنواع الطلبات (محلي / سفري / توصيل)
                          _SectionCard(
                            title: context.tr('تفصيل أنواع الطلبات', 'Order Types Breakdown'),
                            icon: Icons.restaurant_menu_rounded,
                            surface: surface2,
                            border: border,
                            accent: primary,
                            children: [
                              _DetailRow(
                                label: context.tr('محلي', 'Dine-In'),
                                countText: '${summary.dineInOrders} ${context.tr('طلب', 'orders')}',
                                valueText: money(summary.dineInTotal),
                              ),
                              const Divider(height: 14),
                              _DetailRow(
                                label: context.tr('سفري', 'Takeaway'),
                                countText: '${summary.takeawayOrders} ${context.tr('طلب', 'orders')}',
                                valueText: money(summary.takeawayTotal),
                              ),
                              const Divider(height: 14),
                              _DetailRow(
                                label: context.tr('توصيل', 'Delivery'),
                                countText: '${summary.deliveryOrders} ${context.tr('طلب', 'orders')}',
                                valueText: money(summary.deliveryTotal),
                              ),
                              if (summary.deliveryFeesTotal > 0) ...[
                                const SizedBox(height: 6),
                                Align(
                                  alignment: AlignmentDirectional.centerEnd,
                                  child: Text(
                                    context.tr('منها رسوم توصيل: ${money(summary.deliveryFeesTotal)}', 'Includes delivery fees: ${money(summary.deliveryFeesTotal)}'),
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      color: text2Color,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                              ],
                            ],
                          ),
                          const SizedBox(height: 12),

                          // 3) وسائل الدفع والمرتجعات وصافي الصندوق
                          _SectionCard(
                            title: context.tr('طرق الدفع والصندوق والمرتجعات', 'Payment Methods, Cashbox & Returns'),
                            icon: Icons.point_of_sale_rounded,
                            surface: surface2,
                            border: border,
                            accent: green,
                            children: [
                              _DetailRow(
                                label: context.tr('نقدي', 'Cash'),
                                countText: '${summary.cashOrders} ${context.tr('طلب', 'orders')}',
                                valueText: money(summary.cashTotal),
                                valueColor: green,
                              ),
                              const Divider(height: 14),
                              _DetailRow(
                                label: context.tr('إلكتروني / تحويل', 'Electronic / Transfer'),
                                countText: '${summary.electronicOrders} ${context.tr('طلب', 'orders')}',
                                valueText: money(summary.electronicTotal),
                                valueColor: primary,
                              ),
                              const Divider(height: 14),
                              _DetailRow(
                                label: context.tr('آجل / جزئي', 'Credit / Partial'),
                                countText: '${summary.creditOrders} ${context.tr('طلب', 'orders')}',
                                valueText: money(summary.creditTotal),
                              ),
                              const Divider(height: 14),
                              _DetailRow(
                                label: context.tr('المرتجعات', 'Returns'),
                                countText: '${summary.returnsCount} ${context.tr('عملية', 'ops')}',
                                valueText: money(summary.returnsTotal),
                                valueColor: summary.returnsCount > 0
                                    ? danger
                                    : text2Color,
                              ),
                              const SizedBox(height: 12),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                  vertical: 10,
                                ),
                                decoration: BoxDecoration(
                                  color: green.withValues(alpha: dark ? 0.2 : 0.1),
                                  borderRadius: BorderRadius.circular(12),
                                  border: Border.all(
                                    color: green.withValues(alpha: 0.35),
                                  ),
                                ),
                                child: Row(
                                  mainAxisAlignment:
                                      MainAxisAlignment.spaceBetween,
                                  children: [
                                    Text(
                                      context.tr('صافي الصندوق المتوقع', 'Expected Net Cashbox'),
                                      style: TextStyle(
                                        fontSize: 13.5,
                                        fontWeight: FontWeight.w900,
                                        color: textColor,
                                      ),
                                    ),
                                    Text(
                                      money(summary.netCashbox),
                                      style: TextStyle(
                                        fontSize: 15.5,
                                        fontWeight: FontWeight.w900,
                                        color: green,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
          ),
        ],
      ),
    );
  }
}

class _StatTile extends StatelessWidget {
  final String title;
  final String value;
  final Color accent;
  final Color surface;
  final Color border;

  const _StatTile({
    required this.title,
    required this.value,
    required this.accent,
    required this.surface,
    required this.border,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w700,
              color: AppColors.text2Of(context),
            ),
          ),
          const SizedBox(height: 6),
          FittedBox(
            fit: BoxFit.scaleDown,
            alignment: AlignmentDirectional.centerStart,
            child: Text(
              value,
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w900,
                color: accent,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _SectionCard extends StatelessWidget {
  final String title;
  final IconData icon;
  final Color surface;
  final Color border;
  final Color accent;
  final List<Widget> children;

  const _SectionCard({
    required this.title,
    required this.icon,
    required this.surface,
    required this.border,
    required this.accent,
    required this.children,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(icon, size: 18, color: accent),
              const SizedBox(width: 8),
              Text(
                title,
                style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w900,
                  color: AppColors.textOf(context),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          ...children,
        ],
      ),
    );
  }
}

class _DetailRow extends StatelessWidget {
  final String label;
  final String countText;
  final String valueText;
  final Color? valueColor;

  const _DetailRow({
    required this.label,
    required this.countText,
    required this.valueText,
    this.valueColor,
  });

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Expanded(
          child: Text(
            label,
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w700,
              color: AppColors.textOf(context),
            ),
          ),
        ),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
          decoration: BoxDecoration(
            color: AppColors.primaryOf(context).withValues(alpha: 0.08),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Text(
            countText,
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w700,
              color: AppColors.text2Of(context),
            ),
          ),
        ),
        const SizedBox(width: 10),
        Text(
          valueText,
          style: TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w800,
            color: valueColor ?? AppColors.textOf(context),
          ),
        ),
      ],
    );
  }
}
