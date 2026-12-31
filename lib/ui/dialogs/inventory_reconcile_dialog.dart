// حوار المراجعة الانتقائية لمعاينة فروقات المخزون (Inventory Reconcile Dialog).
//
// الأهداف:
//  - يبدأ جميع الأصناف غير محددة افتراضياً حتى يختار المالك يدوياً ما يطابق الجرد الفعلي.
//  - شريط بحث + أزرار سريعة: «تحديد الكل» / «إلغاء التحديد» / «استثناء الخطرة».
//  - بطاقات رأسية ملائمة للهاتف تُظهر الاسم، الحالي، المقترح، الفرق، والسبب بلا تمرير أفقي.
//  - زر الاعتماد يعرض عدد المحدد «اعتماد المحدد (X)» ويبقى معطّلاً عند صفر تحديد.
library;

import 'package:flutter/material.dart';

import '../../data/sync/inventory_reconcile_guard.dart';
import '../../core/l10n.dart';

class InventoryReconcileDialog extends StatefulWidget {
  final List<InventoryReconcilePreviewItem> preview;
  final bool isOwner;
  final Future<void> Function()? onBaselineCurrentInventory;

  const InventoryReconcileDialog({
    super.key,
    required this.preview,
    required this.isOwner,
    this.onBaselineCurrentInventory,
  });

  /// يفتح الحوار ويعيد مجموعة معرّفات الأصناف المختارة، أو `null` عند الإلغاء.
  static Future<Set<int>?> show(
    BuildContext context, {
    required List<InventoryReconcilePreviewItem> preview,
    required bool isOwner,
    Future<void> Function()? onBaselineCurrentInventory,
  }) {
    return showDialog<Set<int>>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => InventoryReconcileDialog(
        preview: preview,
        isOwner: isOwner,
        onBaselineCurrentInventory: onBaselineCurrentInventory,
      ),
    );
  }

  static String formatQty(double v) {
    if ((v - v.roundToDouble()).abs() < 0.0001) {
      return v.round().toString();
    }
    return v.toStringAsFixed(2);
  }

  @override
  State<InventoryReconcileDialog> createState() =>
      _InventoryReconcileDialogState();
}

class _InventoryReconcileDialogState extends State<InventoryReconcileDialog> {
  final TextEditingController _searchCtrl = TextEditingController();
  final Set<int> _selectedIds = <int>{};
  String _query = '';
  bool _baselining = false;

  Future<void> _confirmBaselineCurrentInventory() async {
    final cb = widget.onBaselineCurrentInventory;
    if (cb == null || _baselining) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => Directionality(
        textDirection: ctx.l10n.textDirection,
        child: AlertDialog(
          title: Text(ctx.tr('اعتماد المخزون الحالي كخط أساس')),
          content: const Text(
            'لن يتم تغيير أي كمية في المتجر مطلقاً (تبقى جميع الأرصدة الحالية كما هي 100%). '
            'سيتم أخذ لقطة أمان مسبقة (Safety_Snapshot_Before_Restore) ثم اعتماد الأرصدة الحالية '
            'كخط أساس موثّق لإلغاء جميع الفروقات المقترحة الخاطئة.',
            style: TextStyle(fontSize: 13.5, height: 1.5),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: Text(ctx.tr('إلغاء')),
            ),
            FilledButton.icon(
              onPressed: () => Navigator.of(ctx).pop(true),
              icon: const Icon(Icons.verified_outlined, size: 18),
              label: Text(ctx.tr('تأكيد الاعتماد')),
            ),
          ],
        ),
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _baselining = true);
    try {
      await cb();
      if (mounted) {
        Navigator.pop(context, null);
      }
    } finally {
      if (mounted) {
        setState(() => _baselining = false);
      }
    }
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  List<InventoryReconcilePreviewItem> get _filteredItems {
    final q = _query.trim().toLowerCase();
    if (q.isEmpty) return widget.preview;
    return widget.preview.where((item) {
      return item.itemName.toLowerCase().contains(q) ||
          item.unit.toLowerCase().contains(q) ||
          item.reason.toLowerCase().contains(q);
    }).toList(growable: false);
  }

  void _selectAllVisible() {
    setState(() {
      for (final item in _filteredItems) {
        _selectedIds.add(item.itemId);
      }
    });
  }

  void _clearSelection() {
    setState(_selectedIds.clear);
  }

  void _excludeDangerous() {
    final dangerousIds = widget.preview
        .where((p) => p.dropsPositiveToZeroOrNegative)
        .map((p) => p.itemId)
        .toSet();
    setState(() {
      if (_selectedIds.isEmpty) {
        for (final item in _filteredItems) {
          if (!dangerousIds.contains(item.itemId)) {
            _selectedIds.add(item.itemId);
          }
        }
      } else {
        _selectedIds.removeAll(dangerousIds);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final filtered = _filteredItems;
    final dangerousCount =
        widget.preview.where((p) => p.dropsPositiveToZeroOrNegative).length;
    final selectedCount = _selectedIds.length;
    final isDark = Theme.of(context).brightness == Brightness.dark;

    return AlertDialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 20),
      titlePadding: const EdgeInsets.fromLTRB(18, 16, 18, 8),
      contentPadding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      actionsPadding: const EdgeInsets.fromLTRB(14, 4, 14, 12),
      title: Text(
        'معاينة فروقات المخزون (${widget.preview.length} صنف)',
        style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800),
      ),
      content: SizedBox(
        width: double.maxFinite,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              widget.isOwner
                  ? 'جميع الأصناف غير محددة افتراضياً. اختر فقط الأصناف المطابقة للجرد الفعلي؛ ستُؤخذ لقطة أمان مسبقة قبل تطبيق المحدد ورفعه للسحابة.'
                  : 'هذه معاينة فقط — اعتماد وتطبيق المصالحة متاح لحساب المالك/المدير فقط.',
              style: const TextStyle(fontSize: 12, height: 1.4),
            ),
            if (dangerousCount > 0) ...[
              const SizedBox(height: 8),
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: isDark
                      ? const Color(0xFF450A0A)
                      : const Color(0xFFFEF2F2),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: isDark
                        ? const Color(0xFFDC2626)
                        : const Color(0xFFFCA5A5),
                  ),
                ),
                child: Row(
                  children: [
                    const Icon(
                      Icons.warning_amber_rounded,
                      size: 18,
                      color: Color(0xFFDC2626),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        'تنبيه: يوجد $dangerousCount صنف سيتحوّل من رصيد موجب إلى صفر أو سالب.',
                        style: TextStyle(
                          fontSize: 11.5,
                          color: isDark
                              ? const Color(0xFFFECACA)
                              : const Color(0xFF991B1B),
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
            const SizedBox(height: 10),
            TextField(
              controller: _searchCtrl,
              onChanged: (v) => setState(() => _query = v),
              decoration: InputDecoration(
                isDense: true,
                hintText: context.tr('ابحث باسم الصنف أو السبب…'),
                prefixIcon: const Icon(Icons.search, size: 18),
                suffixIcon: _query.isNotEmpty
                    ? IconButton(
                        tooltip: context.tr('مسح البحث'),
                        icon: const Icon(Icons.close, size: 16),
                        onPressed: () {
                          _searchCtrl.clear();
                          setState(() => _query = '');
                        },
                      )
                    : null,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 9,
                ),
              ),
            ),
            if (widget.isOwner) ...[
              const SizedBox(height: 8),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  OutlinedButton(
                    style: OutlinedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 6,
                      ),
                      visualDensity: VisualDensity.compact,
                    ),
                    onPressed: filtered.isEmpty ? null : _selectAllVisible,
                    child: const Text(
                      'تحديد الكل',
                      style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700),
                    ),
                  ),
                  OutlinedButton(
                    style: OutlinedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 6,
                      ),
                      visualDensity: VisualDensity.compact,
                    ),
                    onPressed: selectedCount == 0 ? null : _clearSelection,
                    child: Text(
                      context.tr('إلغاء التحديد'),
                      style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700),
                    ),
                  ),
                  OutlinedButton(
                    style: OutlinedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 6,
                      ),
                      visualDensity: VisualDensity.compact,
                      foregroundColor: const Color(0xFFB91C1C),
                      side: const BorderSide(color: Color(0xFFFCA5A5)),
                    ),
                    onPressed: filtered.isEmpty ? null : _excludeDangerous,
                    child: const Text(
                      'استثناء الخطرة',
                      style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700),
                    ),
                  ),
                ],
              ),
              if (widget.onBaselineCurrentInventory != null) ...[
                const SizedBox(height: 8),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton.tonalIcon(
                    onPressed:
                        _baselining ? null : _confirmBaselineCurrentInventory,
                    icon: _baselining
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.verified_outlined, size: 18),
                    label: Text(
                      _baselining
                          ? 'جارٍ اعتماد المخزون الحالي…'
                          : 'اعتماد المخزون الحالي (إلغاء الفروقات)',
                      style: const TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                ),
              ],
            ],
            const SizedBox(height: 8),
            Flexible(
              child: filtered.isEmpty
                  ? const Padding(
                      padding: EdgeInsets.symmetric(vertical: 20),
                      child: Text(
                        'لا توجد أصناف مطابقة للبحث الحالي.',
                        textAlign: TextAlign.center,
                        style: TextStyle(fontSize: 12.5),
                      ),
                    )
                  : ListView.separated(
                      shrinkWrap: true,
                      itemCount: filtered.length,
                      separatorBuilder: (_, __) => const SizedBox(height: 8),
                      itemBuilder: (ctx, i) {
                        final item = filtered[i];
                        final checked = _selectedIds.contains(item.itemId);
                        final isDrop = item.dropsPositiveToZeroOrNegative;
                        final delta = item.delta;
                        final deltaStr = delta >= 0
                            ? '+${InventoryReconcileDialog.formatQty(delta)}'
                            : InventoryReconcileDialog.formatQty(delta);
                        final borderColor = isDrop
                            ? const Color(0xFFDC2626).withValues(alpha: 0.6)
                            : (checked
                                ? Theme.of(ctx).colorScheme.primary
                                : Theme.of(ctx).dividerColor);
                        final bgColor = isDrop
                            ? (isDark
                                ? const Color(0xFF3F1316)
                                : const Color(0xFFFFF1F2))
                            : (checked
                                ? Theme.of(ctx)
                                    .colorScheme
                                    .primary
                                    .withValues(alpha: 0.06)
                                : Theme.of(ctx).cardColor);

                        void toggle() {
                          if (!widget.isOwner) return;
                          setState(() {
                            if (checked) {
                              _selectedIds.remove(item.itemId);
                            } else {
                              _selectedIds.add(item.itemId);
                            }
                          });
                        }

                        return InkWell(
                          borderRadius: BorderRadius.circular(12),
                          onTap: widget.isOwner ? toggle : null,
                          child: Container(
                            padding: const EdgeInsets.all(10),
                            decoration: BoxDecoration(
                              color: bgColor,
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(
                                color: borderColor,
                                width: checked ? 1.4 : 1.0,
                              ),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                Row(
                                  crossAxisAlignment: CrossAxisAlignment.center,
                                  children: [
                                    if (widget.isOwner)
                                      Checkbox(
                                        value: checked,
                                        onChanged: (_) => toggle(),
                                        visualDensity: VisualDensity.compact,
                                        materialTapTargetSize:
                                            MaterialTapTargetSize.shrinkWrap,
                                      ),
                                    Expanded(
                                      child: Text(
                                        item.unit.isNotEmpty
                                            ? '${item.itemName} (${item.unit})'
                                            : item.itemName,
                                        style: const TextStyle(
                                          fontSize: 13,
                                          fontWeight: FontWeight.w700,
                                        ),
                                      ),
                                    ),
                                    if (isDrop)
                                      Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 6,
                                          vertical: 2,
                                        ),
                                        decoration: BoxDecoration(
                                          color: const Color(0xFFDC2626)
                                              .withValues(alpha: 0.14),
                                          borderRadius:
                                              BorderRadius.circular(6),
                                        ),
                                        child: const Text(
                                          'ينخفض لصفر/سالب',
                                          style: TextStyle(
                                            fontSize: 10,
                                            fontWeight: FontWeight.w800,
                                            color: Color(0xFFB91C1C),
                                          ),
                                        ),
                                      ),
                                  ],
                                ),
                                const SizedBox(height: 6),
                                Row(
                                  children: [
                                    Expanded(
                                      child: _MetricCell(
                                        label: 'الحالي',
                                        value: InventoryReconcileDialog.formatQty(
                                          item.currentQty,
                                        ),
                                      ),
                                    ),
                                    Expanded(
                                      child: _MetricCell(
                                        label: 'المقترح',
                                        value: InventoryReconcileDialog.formatQty(
                                          item.proposedQty,
                                        ),
                                        color: isDrop
                                            ? const Color(0xFFB91C1C)
                                            : null,
                                      ),
                                    ),
                                    Expanded(
                                      child: _MetricCell(
                                        label: 'الفرق',
                                        value: deltaStr,
                                        color: delta < 0
                                            ? const Color(0xFFB91C1C)
                                            : const Color(0xFF047857),
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 5),
                                Text(
                                  'السبب: ${item.reason}',
                                  style: TextStyle(
                                    fontSize: 11.2,
                                    color: Theme.of(ctx)
                                        .textTheme
                                        .bodySmall
                                        ?.color,
                                    height: 1.35,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, null),
          child: Text(context.tr('إلغاء')),
        ),
        if (widget.isOwner)
          FilledButton(
            onPressed: selectedCount == 0
                ? null
                : () => Navigator.pop(context, Set<int>.from(_selectedIds)),
            child: Text('اعتماد المحدد ($selectedCount)'),
          ),
      ],
    );
  }
}

class _MetricCell extends StatelessWidget {
  final String label;
  final String value;
  final Color? color;

  const _MetricCell({
    required this.label,
    required this.value,
    this.color,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 2),
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
      decoration: BoxDecoration(
        color: Theme.of(context).dividerColor.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        children: [
          Text(
            label,
            style: TextStyle(
              fontSize: 10,
              color: Theme.of(context).textTheme.bodySmall?.color,
            ),
          ),
          Text(
            value,
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w800,
              color: color,
            ),
          ),
        ],
      ),
    );
  }
}
