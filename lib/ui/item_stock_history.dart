import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/format.dart';
import '../core/models.dart';
import '../core/theme.dart';
import '../data/providers.dart';
import '../ui/widgets.dart';

/// صفحة «تتبع حركات الصنف»: جدول مرتّب من الأقدم إلى الأحدث يبدأ
/// بالكمية الافتتاحية، ويعرض كل حركة (تاريخ، نوع، مقدار، رصيد تراكمي،
/// والجهاز الذي نفّذها) دون أي تعديل على البيانات أو المزامنة — قراءة فقط.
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

class _HistoryBody extends StatelessWidget {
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
  Widget build(BuildContext context) {
    // الكمية الافتتاحية هي أول إدخال مُدرَج صراحةً (isOpening = true)،
    // أو الصفر إذا لم توجد حركات مسجّلة.
    final openingEntries = entries.where((e) => e.isOpening).toList();
    final moveEntries = entries.where((e) => !e.isOpening).toList();
    final openingQty =
        openingEntries.isNotEmpty ? openingEntries.first.runningQty : 0.0;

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
                      itemName,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                          fontSize: 16, fontWeight: FontWeight.w800),
                    ),
                  ),
                  Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 8, vertical: 3),
                    decoration: BoxDecoration(
                      color: AppColors.primaryOf(context)
                          .withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(AppRadius.pill),
                    ),
                    child: Text(
                      'العدد الحالي: ${Fmt.qty(currentQty)} $unit',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w800,
                        color: AppColors.primaryOf(context),
                      ),
                    ),
                  ),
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
                value: '${Fmt.qty(entries.isEmpty ? openingQty : entries.last.runningQty)} $unit',
                color: entries.isEmpty ||
                        (entries.last.runningQty - currentQty).abs() <
                            Fmt.moneyEpsilon
                    ? AppColors.greenOf(context)
                    : AppColors.dangerOf(context),
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),

        // عنوان الجدول.
        Text(
          'سجل الحركات (من الأقدم إلى الأحدث)',
          style: TextStyle(
              fontSize: 13.5,
              fontWeight: FontWeight.w800,
              color: AppColors.text2Of(context)),
        ),
        const SizedBox(height: 6),

        ...openingEntries.map((e) => _MovementRow(entry: e, unit: unit)),
        if (moveEntries.isEmpty)
          const EmptyState(
            icon: Icons.history_rounded,
            title: 'لا توجد حركات مسجلة',
            message: 'لم تُسجّل أي حركة شراء أو بيع أو تسوية لهذا الصنف.',
          )
        else
          ...moveEntries.map((e) => _MovementRow(entry: e, unit: unit)),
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
    // (تصحيح #1) إدخال «الكمية الافتتاحية» يُعرض بشكل مميَّز: لا نوع حركة
    // ولا تغيير، بل المقدار والرصيد التراكمي فقط.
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
                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                  decoration: BoxDecoration(
                    color: AppColors.primaryOf(context).withValues(alpha: 0.14),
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
                        fontSize: 11.5,
                        color: AppColors.text3Of(context)),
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
                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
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
    };
    final isIncrease = entry.delta >= 0;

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
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                decoration: BoxDecoration(
                  color: kindColor.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(AppRadius.pill),
                ),
                child: Text(
                  kind.label,
                  style: TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w800,
                    color: kindColor,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  _formatDate(context, entry.date),
                  style: TextStyle(
                      fontSize: 11.5,
                      color: AppColors.text3Of(context)),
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
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                            fontSize: 10.5,
                            color: AppColors.text3Of(context)),
                      ),
                    ],
                  ],
                ),
              ),
              Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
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
            ],
          ),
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
                            fontSize: 11,
                            color: AppColors.text3Of(context)),
                      ),
                    ),
                  ],
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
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
    final isToday = d.day == now.day &&
        d.month == now.month &&
        d.year == now.year;
    if (isToday) {
      return 'اليوم · ${_time(d)}';
    }
    return '${d.day}/${d.month}/${d.year} · ${_time(d)}';
  }

  String _time(DateTime d) =>
      '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';
}
