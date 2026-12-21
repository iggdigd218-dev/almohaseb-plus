import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/format.dart';
import '../core/models.dart';
import '../core/theme.dart';
import '../data/providers.dart';
import '../ui/widgets.dart';

enum _HistoryFilter {
  all('الكل'),
  purchases('مشتريات وموردون'),
  sales('مبيعات'),
  returns('مرتجعات'),
  adjusts('تسويات');

  final String label;
  const _HistoryFilter(this.label);

  bool matches(StockHistoryEntry e) {
    if (e.isOpening) return this == _HistoryFilter.all;
    return switch (this) {
      _HistoryFilter.all => true,
      _HistoryFilter.purchases =>
        e.kind == StockKind.purchase || e.kind == StockKind.purchaseReturn,
      _HistoryFilter.sales => e.kind == StockKind.sale,
      _HistoryFilter.returns =>
        e.kind == StockKind.ret || e.kind == StockKind.purchaseReturn,
      _HistoryFilter.adjusts => e.kind == StockKind.adjust,
    };
  }
}

/// صفحة «تتبع حركات الصنف»: جدول مرتّب من الأقدم إلى الأحدث يبدأ
/// بالكمية الافتتاحية، ويعرض كل حركة (تاريخ، نوع، مقدار، رصيد تراكمي،
/// المورد/الحساب، المخزن، رقم المستند، سعر الوحدة، والجهاز المنفّذ).
class ItemStockHistoryScreen extends ConsumerWidget {
  final int itemId;
  final String itemName;
  final double currentQty;
  final String unit;

  const ItemStockHistoryScreen({
    super.key,
    required this.itemId,
    required this.itemName,
    required this.currentQty,
    required this.unit,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final historyAsync = ref.watch(stockMoveHistoryProvider(itemId));

    return Scaffold(
      appBar: AppBar(
        title: const Text('تتبع حركات الصنف'),
        leading: IconButton(
          icon: const Icon(Icons.arrow_back),
          onPressed: () => Navigator.pop(context),
        ),
      ),
      body: historyAsync.when(
        data: (entries) => _HistoryBody(
          itemName: itemName,
          currentQty: currentQty,
          unit: unit,
          entries: entries,
        ),
        loading: () => const Center(
          child: Padding(
            padding: EdgeInsets.all(32),
            child: CircularProgressIndicator(),
          ),
        ),
        error: (e, _) => Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.error_outline_rounded,
                    size: 48, color: AppColors.dangerOf(context)),
                const SizedBox(height: 12),
                Text('تعذّر تحميل سجل الحركات: $e',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                        color: AppColors.dangerOf(context),
                        fontSize: 13.5)),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _HistoryBody extends StatefulWidget {
  final String itemName;
  final double currentQty;
  final String unit;
  final List<StockHistoryEntry> entries;

  const _HistoryBody({
    required this.itemName,
    required this.currentQty,
    required this.unit,
    required this.entries,
  });

  @override
  State<_HistoryBody> createState() => _HistoryBodyState();
}

class _HistoryBodyState extends State<_HistoryBody> {
  _HistoryFilter _filter = _HistoryFilter.all;

  @override
  Widget build(BuildContext context) {
    final entries = widget.entries;
    final unit = widget.unit;
    final currentQty = widget.currentQty;

    final openingEntries = entries.where((e) => e.isOpening).toList();
    final moveEntries = entries.where((e) => !e.isOpening).toList();
    final openingQty =
        openingEntries.isNotEmpty ? openingEntries.first.runningQty : 0.0;

    // آخر حركة شراء لعرض ملخص آخر مورد وسعر وتاريخ شراء
    final purchaseEntries =
        moveEntries.where((e) => e.kind == StockKind.purchase).toList();
    final lastPurchase =
        purchaseEntries.isNotEmpty ? purchaseEntries.last : null;

    final filteredMoves =
        moveEntries.where((e) => _filter.matches(e)).toList();

    return ListView(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 24),
      children: [
        // ملخّص الصنف.
        Container(
          padding: const EdgeInsets.fromLTRB(14, 14, 14, 12),
          decoration: BoxDecoration(
            color: AppColors.surfaceOf(context),
            borderRadius: BorderRadius.circular(AppRadius.card),
            border: Border.all(color: AppColors.borderOf(context)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      widget.itemName,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                          fontSize: 16, fontWeight: FontWeight.w800),
                    ),
                  ),
                  Builder(builder: (context) {
                    final runningEnd =
                        entries.isEmpty ? openingQty : entries.last.runningQty;
                    final hasMismatch =
                        (runningEnd - currentQty).abs() >= Fmt.moneyEpsilon;
                    final isAlert = currentQty < 0 || hasMismatch;
                    final badgeColor = isAlert
                        ? AppColors.dangerOf(context)
                        : AppColors.primaryOf(context);
                    return Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 8, vertical: 3),
                      decoration: BoxDecoration(
                        color: badgeColor.withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(AppRadius.pill),
                      ),
                      child: Text(
                        'العدد الحالي: ${Fmt.qty(currentQty)} $unit',
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w800,
                          color: badgeColor,
                        ),
                      ),
                    );
                  }),
                ],
              ),
              const SizedBox(height: 8),
              _SummaryRow(
                label: 'الكمية الافتتاحية',
                value: '${Fmt.qty(openingQty)} $unit',
                color: AppColors.text3Of(context),
              ),
              const SizedBox(height: 4),
              _SummaryRow(
                label: 'عدد الحركات المسجلة',
                value: '${moveEntries.length}',
                color: AppColors.text2Of(context),
              ),
              const SizedBox(height: 4),
              _SummaryRow(
                label: 'الرصيد التراكمي (بعد كل الحركات)',
                value:
                    '${Fmt.qty(entries.isEmpty ? openingQty : entries.last.runningQty)} $unit',
                color: entries.isEmpty ||
                        (entries.last.runningQty - currentQty).abs() <
                            Fmt.moneyEpsilon
                    ? AppColors.greenOf(context)
                    : AppColors.dangerOf(context),
              ),
              if (entries.isNotEmpty &&
                  (entries.last.runningQty - currentQty).abs() >=
                      Fmt.moneyEpsilon) ...[
                const SizedBox(height: 8),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(
                      horizontal: 10, vertical: 7),
                  decoration: BoxDecoration(
                    color: AppColors.dangerOf(context).withValues(alpha: 0.08),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color:
                          AppColors.dangerOf(context).withValues(alpha: 0.25),
                    ),
                  ),
                  child: Row(
                    children: [
                      Icon(Icons.warning_amber_rounded,
                          size: 16, color: AppColors.dangerOf(context)),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          'تفاوت بمقدار ${Fmt.qty((entries.last.runningQty - currentQty).abs())} $unit بين الرصيد الحالي والسجل. استخدم «إعادة مطابقة أرصدة المخزون» من الإعدادات لتصحيحه ومزامنته.',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: AppColors.dangerOf(context),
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

        // بطاقة ملخّص آخر عملية شراء والمورد
        if (lastPurchase != null) ...[
          const SizedBox(height: 10),
          Container(
            padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
            decoration: BoxDecoration(
              color: AppColors.greenOf(context).withValues(alpha: 0.08),
              borderRadius: BorderRadius.circular(AppRadius.card),
              border: Border.all(
                color: AppColors.greenOf(context).withValues(alpha: 0.3),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(Icons.local_shipping_outlined,
                        size: 16, color: AppColors.greenOf(context)),
                    const SizedBox(width: 6),
                    Text(
                      'آخر عملية شراء موثقة',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w800,
                        color: AppColors.greenOf(context),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 12,
                  runSpacing: 6,
                  children: [
                    _MetaItem(
                      label: 'آخر مورد',
                      value: lastPurchase.accountName.isNotEmpty
                          ? lastPurchase.accountName
                          : '—',
                    ),
                    _MetaItem(
                      label: 'تاريخ آخر شراء',
                      value: _formatDateShort(lastPurchase.date),
                    ),
                    _MetaItem(
                      label: 'آخر سعر شراء',
                      value: lastPurchase.unitPrice > 0
                          ? Fmt.qty(lastPurchase.unitPrice)
                          : '—',
                    ),
                    if (lastPurchase.warehouseName.isNotEmpty)
                      _MetaItem(
                        label: 'المخزن',
                        value: lastPurchase.warehouseName,
                      ),
                  ],
                ),
              ],
            ),
          ),
        ],

        const SizedBox(height: 12),

        // شريط فلترة سريع
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            children: [
              for (final f in _HistoryFilter.values) ...[
                ChoiceChip(
                  label: Text(
                    f.label,
                    style: const TextStyle(
                        fontSize: 11.5, fontWeight: FontWeight.w700),
                  ),
                  selected: _filter == f,
                  onSelected: (_) => setState(() => _filter = f),
                  visualDensity: VisualDensity.compact,
                ),
                const SizedBox(width: 6),
              ],
            ],
          ),
        ),
        const SizedBox(height: 10),

        // عنوان الجدول.
        Row(
          children: [
            Expanded(
              child: Text(
                'سجل الحركات (من الأقدم إلى الأحدث)',
                style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w800,
                    color: AppColors.text2Of(context)),
              ),
            ),
            if (_filter != _HistoryFilter.all)
              Text(
                '${filteredMoves.length} حركة',
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w700,
                  color: AppColors.text3Of(context),
                ),
              ),
          ],
        ),
        const SizedBox(height: 6),

        if (_filter == _HistoryFilter.all)
          ...openingEntries.map((e) => _MovementRow(entry: e, unit: unit)),
        if (filteredMoves.isEmpty)
          EmptyState(
            icon: Icons.history_rounded,
            title: _filter == _HistoryFilter.all
                ? 'لا توجد حركات مسجلة'
                : 'لا توجد حركات ضمن هذا الفلتر',
            message: _filter == _HistoryFilter.all
                ? 'لم تُسجّل أي حركة شراء أو بيع أو تسوية لهذا الصنف.'
                : 'جرّب اختيار «الكل» لعرض جميع الحركات.',
          )
        else
          ...filteredMoves.map((e) => _MovementRow(entry: e, unit: unit)),
      ],
    );
  }

  String _formatDateShort(DateTime d) {
    if (d.millisecondsSinceEpoch < 1) return '—';
    return '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
  }
}

class _MetaItem extends StatelessWidget {
  final String label;
  final String value;

  const _MetaItem({required this.label, required this.value});

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          label,
          style: TextStyle(fontSize: 10.5, color: AppColors.text3Of(context)),
        ),
        Text(
          value,
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w800,
            color: AppColors.textOf(context),
          ),
        ),
      ],
    );
  }
}

class _SummaryRow extends StatelessWidget {
  final String label;
  final String value;
  final Color color;

  const _SummaryRow({
    required this.label,
    required this.value,
    required this.color,
  });

  @override
  Widget build(BuildContext context) => Row(
        children: [
          Expanded(
            child: Text(
              label,
              style: TextStyle(
                  fontSize: 12.5, color: AppColors.text3Of(context)),
            ),
          ),
          Text(
            value,
            style: TextStyle(
                fontSize: 13.5, fontWeight: FontWeight.w800, color: color),
          ),
        ],
      );
}

class _MovementRow extends StatelessWidget {
  final StockHistoryEntry entry;
  final String unit;

  const _MovementRow({required this.entry, required this.unit});

  @override
  Widget build(BuildContext context) {
    if (entry.isOpening) {
      return Container(
        margin: const EdgeInsets.only(bottom: 8),
        padding: const EdgeInsets.fromLTRB(12, 11, 12, 11),
        decoration: BoxDecoration(
          color: AppColors.primaryOf(context).withValues(alpha: 0.06),
          borderRadius: BorderRadius.circular(AppRadius.card),
          border: Border.all(
              color: AppColors.primaryOf(context).withValues(alpha: 0.25)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                  decoration: BoxDecoration(
                    color:
                        AppColors.primaryOf(context).withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(AppRadius.pill),
                  ),
                  child: Text(
                    'الكمية الافتتاحية',
                    style: TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w800,
                      color: AppColors.primaryOf(context),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    entry.date.millisecondsSinceEpoch < 1
                        ? '—'
                        : _formatDate(context, entry.date),
                    style: TextStyle(
                        fontSize: 11.5, color: AppColors.text3Of(context)),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 7),
            Row(
              children: [
                Expanded(
                  child: Text(
                    'المقدار: ${Fmt.qty(entry.quantity)} $unit',
                    style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w700,
                        color: AppColors.text2Of(context)),
                  ),
                ),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                  decoration: BoxDecoration(
                    color: AppColors.borderOf(context).withValues(alpha: 0.35),
                    borderRadius: BorderRadius.circular(AppRadius.pill),
                  ),
                  child: Text(
                    'الرصيد: ${Fmt.qty(entry.runningQty)} $unit',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w800,
                      color: AppColors.primaryOf(context),
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      );
    }

    final kind = entry.kind;
    final kindColor = switch (kind) {
      StockKind.purchase => AppColors.greenOf(context),
      StockKind.sale => AppColors.dangerOf(context),
      StockKind.adjust => AppColors.accentOf(context),
      StockKind.ret => AppColors.primaryOf(context),
      StockKind.purchaseReturn => const Color(0xFFD97706),
    };
    final kindIcon = switch (kind) {
      StockKind.purchase => Icons.add_shopping_cart_rounded,
      StockKind.sale => Icons.point_of_sale_rounded,
      StockKind.adjust => Icons.tune_rounded,
      StockKind.ret => Icons.keyboard_return_rounded,
      StockKind.purchaseReturn => Icons.assignment_return_outlined,
    };
    final isIncrease = entry.delta >= 0;

    final hasMetadata = entry.accountName.isNotEmpty ||
        entry.warehouseName.isNotEmpty ||
        entry.docNumber.isNotEmpty ||
        entry.unitPrice > 0;

    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.fromLTRB(12, 11, 12, 11),
      decoration: BoxDecoration(
        color: AppColors.surfaceOf(context),
        borderRadius: BorderRadius.circular(AppRadius.card),
        border: Border.all(color: AppColors.borderOf(context)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // سطر العائم العلوي: نوع الحركة + التاريخ.
          Row(
            children: [
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                decoration: BoxDecoration(
                  color: kindColor.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(AppRadius.pill),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(kindIcon, size: 12, color: kindColor),
                    const SizedBox(width: 4),
                    Text(
                      kind.label,
                      style: TextStyle(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w800,
                        color: kindColor,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  _formatDate(context, entry.date),
                  style: TextStyle(
                      fontSize: 11.5, color: AppColors.text3Of(context)),
                ),
              ),
              if (entry.docNumber.isNotEmpty)
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
                  decoration: BoxDecoration(
                    color: AppColors.borderOf(context).withValues(alpha: 0.28),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    entry.docNumber,
                    style: TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.w700,
                      color: AppColors.text2Of(context),
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 7),

          // سطر الكمية والمقدار.
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'المقدار: ${Fmt.qty(entry.quantity)} $unit',
                      style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w700,
                          color: AppColors.text2Of(context)),
                    ),
                    if (Fmt.stripInternalTags(entry.notes).isNotEmpty) ...[
                      const SizedBox(height: 2),
                      Text(
                        Fmt.stripInternalTags(entry.notes),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                            fontSize: 10.5, color: AppColors.text3Of(context)),
                      ),
                    ],
                  ],
                ),
              ),
              Text(
                '${isIncrease ? '+' : '−'} ${Fmt.qty(entry.delta.abs())} $unit',
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w800,
                  color: kindColor,
                ),
              ),
            ],
          ),

          // شارات المورد والمخزن وسعر الوحدة
          if (hasMetadata) ...[
            const SizedBox(height: 6),
            Wrap(
              spacing: 6,
              runSpacing: 4,
              children: [
                if (entry.accountName.isNotEmpty)
                  _InfoTag(
                    icon: kind == StockKind.purchase ||
                            kind == StockKind.purchaseReturn
                        ? Icons.store_outlined
                        : Icons.person_outline,
                    text: entry.accountName,
                    color: AppColors.primaryOf(context),
                  ),
                if (entry.warehouseName.isNotEmpty)
                  _InfoTag(
                    icon: Icons.warehouse_outlined,
                    text: entry.warehouseName,
                    color: const Color(0xFF0F766E),
                  ),
                if (entry.unitPrice > 0)
                  _InfoTag(
                    icon: Icons.payments_outlined,
                    text: 'السعر: ${Fmt.qty(entry.unitPrice)}',
                    color: AppColors.text2Of(context),
                  ),
              ],
            ),
          ],

          const SizedBox(height: 7),

          // سطر الجهاز والرصيد التراكمي.
          Row(
            children: [
              Expanded(
                child: Row(
                  children: [
                    Icon(Icons.devices_rounded,
                        size: 12, color: AppColors.text3Of(context)),
                    const SizedBox(width: 3),
                    Flexible(
                      child: Text(
                        entry.deviceName.isEmpty ? '—' : entry.deviceName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                            fontSize: 11, color: AppColors.text3Of(context)),
                      ),
                    ),
                  ],
                ),
              ),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                decoration: BoxDecoration(
                  color: AppColors.borderOf(context).withValues(alpha: 0.35),
                  borderRadius: BorderRadius.circular(AppRadius.pill),
                ),
                child: Text(
                  'الرصيد: ${Fmt.qty(entry.runningQty)} $unit',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w800,
                    color: AppColors.text2Of(context),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  String _formatDate(BuildContext context, DateTime d) {
    final now = DateTime.now();
    final isToday =
        d.day == now.day && d.month == now.month && d.year == now.year;
    if (isToday) {
      return 'اليوم · ${_time(d)}';
    }
    return '${d.day}/${d.month}/${d.year} · ${_time(d)}';
  }

  String _time(DateTime d) =>
      '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';
}

class _InfoTag extends StatelessWidget {
  final IconData icon;
  final String text;
  final Color color;

  const _InfoTag({
    required this.icon,
    required this.text,
    required this.color,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: color.withValues(alpha: 0.22)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 11, color: color),
          const SizedBox(width: 3),
          Flexible(
            child: Text(
              text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 10.5,
                fontWeight: FontWeight.w700,
                color: color,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
