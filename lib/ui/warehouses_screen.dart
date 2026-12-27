import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/desktop.dart';
import '../core/format.dart';
import '../core/models.dart';
import '../core/sfx.dart';
import '../core/theme.dart';
import '../data/providers.dart';
import '../data/repository.dart' show RepoErpExtension;
import 'desktop_widgets.dart';
import 'widgets.dart';

/// شاشة تعدد المخازن والتحويلات المخزنية (Phase 2 ERP).
class WarehousesScreen extends ConsumerStatefulWidget {
  const WarehousesScreen({super.key});

  @override
  ConsumerState<WarehousesScreen> createState() => _WarehousesScreenState();
}

class _WarehousesScreenState extends ConsumerState<WarehousesScreen>
    with SingleTickerProviderStateMixin {
  late TabController _tabs;
  int _desktopTab = 0;

  @override
  void initState() {
    super.initState();
    _tabs = TabController(length: 2, vsync: this);
  }

  @override
  void dispose() {
    _tabs.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isDesktop = isDesktopLayout(context);
    if (isDesktop) {
      return Column(
        children: [
          DesktopPageHeader(
            icon: Icons.warehouse_rounded,
            title: 'إدارة المخازن والتحويلات',
            subtitle: 'توزيع المخزون بين الفروع والمستودعات ومتابعة سندات النقل',
            actions: [
              SegmentedButton<int>(
                showSelectedIcon: false,
                style: ButtonStyle(
                  visualDensity: VisualDensity.compact,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  textStyle: WidgetStatePropertyAll(
                    TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w800,
                      color: AppColors.textOf(context),
                    ),
                  ),
                ),
                segments: const [
                  ButtonSegment(
                    value: 0,
                    icon: Icon(Icons.warehouse_outlined, size: 16),
                    label: Text('المخازن وأرصدتها'),
                  ),
                  ButtonSegment(
                    value: 1,
                    icon: Icon(Icons.compare_arrows_rounded, size: 16),
                    label: Text('التحويلات المخزنية'),
                  ),
                ],
                selected: {_desktopTab},
                onSelectionChanged: (s) {
                  if (s.isNotEmpty) setState(() => _desktopTab = s.first);
                },
              ),
            ],
          ),
          Expanded(
            child: _desktopTab == 0
                ? const _WarehousesTab()
                : const _TransfersTab(),
          ),
        ],
      );
    }

    return Column(
      children: [
        Container(
          color: AppColors.surfaceOf(context),
          child: TabBar(
            controller: _tabs,
            labelColor: AppColors.primaryOf(context),
            indicatorColor: AppColors.primaryOf(context),
            tabs: const [
              Tab(
                icon: Icon(Icons.warehouse_outlined, size: 19),
                text: 'المخازن وأرصدتها',
              ),
              Tab(
                icon: Icon(Icons.compare_arrows_rounded, size: 19),
                text: 'التحويلات المخزنية',
              ),
            ],
          ),
        ),
        Expanded(
          child: TabBarView(
            controller: _tabs,
            children: const [
              _WarehousesTab(),
              _TransfersTab(),
            ],
          ),
        ),
      ],
    );
  }
}

class _WarehousesTab extends ConsumerWidget {
  const _WarehousesTab();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final whAsync = ref.watch(warehousesProvider);
    final defId = ref.watch(defaultWarehouseIdProvider).valueOrNull;
    final stocksAsync = ref.watch(warehouseStocksProvider(null));
    final items = ref.watch(itemsProvider).valueOrNull ?? const <Item>[];
    final isDesktop = isDesktopLayout(context);

    return whAsync.when(
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (e, _) => EmptyState(
        icon: Icons.error_outline,
        title: 'تعذّر تحميل المخازن',
        message: '$e',
      ),
      data: (whs) {
        final stocks = stocksAsync.valueOrNull ?? const <WarehouseStock>[];
        final isSingleWarehouse = whs.length == 1;
        final activeItemById = <int, Item>{
          for (final it in items)
            if (it.id != null) it.id!: it,
        };
        final qtyByWh = <int, double>{};
        final countByWh = <int, int>{};
        final singleWhQtyByItem = <int, double>{};
        final singleWhId = isSingleWarehouse ? whs.first.id : null;
        for (final s in stocks) {
          if (activeItemById.isNotEmpty && !activeItemById.containsKey(s.itemId)) {
            continue;
          }
          if (singleWhId != null && s.warehouseId == singleWhId) {
            singleWhQtyByItem[s.itemId] = s.quantity;
          }
          if (s.quantity.abs() > 0.0001) {
            qtyByWh[s.warehouseId] = (qtyByWh[s.warehouseId] ?? 0) + s.quantity;
            countByWh[s.warehouseId] = (countByWh[s.warehouseId] ?? 0) + 1;
          }
        }
        var singleWhDriftCount = 0;
        if (singleWhId != null) {
          for (final it in items) {
            final id = it.id;
            if (id == null) continue;
            final wsQty = singleWhQtyByItem[id];
            if (wsQty == null || (wsQty - it.quantity).abs() > 0.0001) {
              singleWhDriftCount++;
            }
          }
        }

        if (isDesktop) {
          final totalUnits = qtyByWh.values.fold<double>(0, (s, v) => s + v);
          return Column(
            children: [
              DesktopToolbar(
                filters: [
                  DesktopStatusBadge(
                    label: '${whs.length} مخزن مسجل',
                    color: AppColors.primaryOf(context),
                    icon: Icons.warehouse_outlined,
                  ),
                ],
                actions: [
                  if (whs.length >= 2)
                    OutlinedButton.icon(
                      onPressed: () => _openCreateTransferDialog(
                        context,
                        ref,
                        warehouses: whs,
                        items: items,
                      ),
                      icon: const Icon(Icons.compare_arrows_rounded, size: 18),
                      label: const Text('سند تحويل مخزني'),
                    ),
                  FilledButton.icon(
                    onPressed: () => _openWarehouseDialog(context, ref),
                    icon: const Icon(Icons.add_rounded, size: 18),
                    label: const Text('إضافة مخزن'),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: DesktopHeroStatCard(
                      title: 'إجمالي المخازن والفروع',
                      value: '${whs.length}',
                      icon: Icons.warehouse_rounded,
                      color: AppColors.primaryOf(context),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: DesktopHeroStatCard(
                      title: 'إجمالي الوحدات الموزعة',
                      value: Fmt.qty(totalUnits),
                      caption: 'عبر جميع المستودعات',
                      icon: Icons.inventory_2_rounded,
                      color: AppColors.greenOf(context),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Expanded(
                child: whs.isEmpty
                    ? const EmptyState(
                        icon: Icons.warehouse_outlined,
                        title: 'لا توجد مخازن مسجلة',
                      )
                    : DesktopDataTable(
                        shrinkWrap: false,
                        rowMinHeight: 54,
                        columns: const [
                          DesktopTableColumn(
                            label: 'المخزن / المستودع',
                            minWidth: 190,
                            flex: 2,
                          ),
                          DesktopTableColumn(
                            label: 'الرمز والموقع',
                            minWidth: 140,
                            flex: 2,
                          ),
                          DesktopTableColumn(
                            label: 'الأصناف',
                            minWidth: 85,
                            flex: 1,
                            alignment: AlignmentDirectional.center,
                          ),
                          DesktopTableColumn(
                            label: 'إجمالي الكمية',
                            minWidth: 110,
                            flex: 1,
                            alignment: AlignmentDirectional.centerEnd,
                          ),
                          DesktopTableColumn(
                            label: 'إجراءات',
                            minWidth: 210,
                            flex: 2,
                            alignment: AlignmentDirectional.centerEnd,
                          ),
                        ],
                        rows: [
                          for (final w in whs)
                            DesktopTableRowData(
                              onTap: () =>
                                  _openWarehouseStockSheet(context, ref, w, isSingleWarehouse: isSingleWarehouse),
                              cells: [
                                Row(
                                  children: [
                                    Container(
                                      width: 34,
                                      height: 34,
                                      decoration: BoxDecoration(
                                        color: AppColors.primaryOf(context)
                                            .withValues(alpha: 0.12),
                                        borderRadius:
                                            BorderRadius.circular(9),
                                      ),
                                      alignment: Alignment.center,
                                      child: Icon(
                                        Icons.warehouse_rounded,
                                        size: 18,
                                        color: AppColors.primaryOf(context),
                                      ),
                                    ),
                                    const SizedBox(width: 10),
                                    Expanded(
                                      child: Wrap(
                                        spacing: 6,
                                        runSpacing: 3,
                                        crossAxisAlignment:
                                            WrapCrossAlignment.center,
                                        children: [
                                          Text(
                                            w.name,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: const TextStyle(
                                                fontSize: 13.5,
                                                fontWeight: FontWeight.w800),
                                          ),
                                          if (w.isDefault)
                                            DesktopStatusBadge(
                                              label: 'رئيسي',
                                              color:
                                                  AppColors.primaryOf(context),
                                            ),
                                          if (w.id == defId)
                                            DesktopStatusBadge(
                                              label: 'افتراضي',
                                              color:
                                                  AppColors.greenOf(context),
                                            ),
                                        ],
                                      ),
                                    ),
                                  ],
                                ),
                                Text(
                                  [
                                    if (w.code.isNotEmpty) w.code,
                                    if (w.location.isNotEmpty) w.location,
                                  ].join(' • ').isEmpty
                                      ? '—'
                                      : [
                                          if (w.code.isNotEmpty) w.code,
                                          if (w.location.isNotEmpty) w.location,
                                        ].join(' • '),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                      fontSize: 12,
                                      color: AppColors.text2Of(context)),
                                ),
                                Text(
                                  isSingleWarehouse
                                      ? '${countByWh[w.id] ?? 0} متوفر / ${items.length} صنف'
                                      : '${countByWh[w.id] ?? 0} صنف',
                                  style: desktopTabularStyle(context,
                                      fontSize: 12.5,
                                      color: AppColors.primaryOf(context)),
                                ),
                                Text(
                                  '${Fmt.qty(qtyByWh[w.id] ?? 0)} وحدة',
                                  style: desktopTabularStyle(context,
                                      fontSize: 13,
                                      fontWeight: FontWeight.w900),
                                ),
                                Wrap(
                                  spacing: 4,
                                  alignment: WrapAlignment.end,
                                  children: [
                                    TextButton.icon(
                                      style: TextButton.styleFrom(
                                        visualDensity: VisualDensity.compact,
                                      ),
                                      onPressed: () => _openWarehouseStockSheet(
                                          context, ref, w, isSingleWarehouse: isSingleWarehouse),
                                      icon: const Icon(
                                          Icons.inventory_2_outlined,
                                          size: 15),
                                      label: const Text('جرد',
                                          style: TextStyle(fontSize: 11.5)),
                                    ),
                                    if (w.id != null && w.id != defId)
                                      IconButton(
                                        tooltip: 'تعيين افتراضي للجهاز',
                                        visualDensity: VisualDensity.compact,
                                        icon: Icon(
                                          Icons.check_circle_outline,
                                          size: 17,
                                          color: AppColors.greenOf(context),
                                        ),
                                        onPressed: () async {
                                          await ref
                                              .read(repoProvider)
                                              .setDefaultWarehouseId(w.id!);
                                          bump(ref);
                                          if (context.mounted) {
                                            showSnack(context,
                                                'تم تعيين ${w.name} افتراضياً');
                                          }
                                        },
                                      ),
                                    IconButton(
                                      tooltip: 'تعديل',
                                      visualDensity: VisualDensity.compact,
                                      icon: const Icon(Icons.edit_outlined,
                                          size: 17),
                                      onPressed: () => _openWarehouseDialog(
                                          context, ref,
                                          existing: w),
                                    ),
                                    if (!w.isDefault)
                                      IconButton(
                                        tooltip: 'حذف',
                                        visualDensity: VisualDensity.compact,
                                        icon: Icon(Icons.delete_outline,
                                            size: 17,
                                            color: AppColors.dangerOf(context)),
                                        onPressed: () async {
                                          final ok = await confirmDialog(
                                            context,
                                            title: 'حذف المخزن',
                                            message: 'هل تريد حذف «${w.name}»؟',
                                            confirmText: 'حذف',
                                            danger: true,
                                          );
                                          if (!ok) return;
                                          try {
                                            await ref
                                                .read(repoProvider)
                                                .deleteWarehouse(w.id!);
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
                            ),
                        ],
                      ),
              ),
            ],
          );
        }

        return ListView(
          padding: const EdgeInsets.fromLTRB(12, 12, 12, 90),
          children: [
            if (singleWhDriftCount > 0) ...[
              Card(
                color: AppColors.accentOf(context).withValues(alpha: 0.12),
                margin: const EdgeInsets.only(bottom: 10),
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(
                            Icons.sync_problem_rounded,
                            color: AppColors.accentOf(context),
                            size: 20,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              'يوجد $singleWhDriftCount صنف برصيد غير متطابق بين المخزن ونقطة البيع',
                              style: const TextStyle(
                                fontWeight: FontWeight.w800,
                                fontSize: 13,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      FilledButton.icon(
                        onPressed: () async {
                          final fixed = await ref
                              .read(repoProvider)
                              .alignSingleWarehouseMirrorFromItems();
                          Sfx.success();
                          bump(ref);
                          if (context.mounted) {
                            showSnack(
                              context,
                              'تمت مطابقة أرصدة $fixed صنف في المخزن الرئيسي بنجاح',
                            );
                          }
                        },
                        icon: const Icon(Icons.sync_rounded, size: 17),
                        label: const Text('مزامنة المخزن مع نقطة البيع'),
                      ),
                    ],
                  ),
                ),
              ),
            ],
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton.icon(
                  onPressed: () => _openWarehouseDialog(context, ref),
                  icon: const Icon(Icons.add_rounded, size: 18),
                  label: const Text('إضافة مخزن'),
                ),
                if (whs.length >= 2)
                  OutlinedButton.icon(
                    onPressed: () => _openCreateTransferDialog(
                      context,
                      ref,
                      warehouses: whs,
                      items: items,
                    ),
                    icon: const Icon(Icons.compare_arrows_rounded, size: 18),
                    label: const Text('سند تحويل مخزني'),
                  ),
              ],
            ),
            const SizedBox(height: 12),
            if (whs.isEmpty)
              const EmptyState(
                icon: Icons.warehouse_outlined,
                title: 'لا توجد مخازن مسجلة',
              )
            else
              for (final w in whs)
                Card(
                  margin: const EdgeInsets.only(bottom: 10),
                  child: InkWell(
                    borderRadius: AppRadius.cardAll,
                    onTap: () => _openWarehouseStockSheet(context, ref, w, isSingleWarehouse: isSingleWarehouse),
                    child: Padding(
                      padding: const EdgeInsets.all(14),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Container(
                                width: 40,
                                height: 40,
                                decoration: BoxDecoration(
                                  color: AppColors.primaryOf(context)
                                      .withValues(alpha: 0.12),
                                  borderRadius: BorderRadius.circular(11),
                                ),
                                child: Icon(
                                  Icons.warehouse_rounded,
                                  color: AppColors.primaryOf(context),
                                ),
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      w.name,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        fontSize: 15,
                                        fontWeight: FontWeight.w800,
                                      ),
                                    ),
                                    const SizedBox(height: 3),
                                    Wrap(
                                      spacing: 6,
                                      runSpacing: 4,
                                      crossAxisAlignment:
                                          WrapCrossAlignment.center,
                                      children: [
                                        if ([
                                          if (w.code.isNotEmpty) w.code,
                                          if (w.location.isNotEmpty) w.location,
                                        ].isNotEmpty)
                                          Text(
                                            [
                                              if (w.code.isNotEmpty) w.code,
                                              if (w.location.isNotEmpty)
                                                w.location,
                                            ].join(' • '),
                                            style: TextStyle(
                                              fontSize: 12,
                                              color:
                                                  AppColors.text3Of(context),
                                            ),
                                          ),
                                        if (w.isDefault)
                                          Pill(
                                            'رئيسي',
                                            color:
                                                AppColors.primaryOf(context),
                                          ),
                                        if (w.id == defId)
                                          Pill(
                                            'افتراضي للجهاز',
                                            color: AppColors.greenOf(context),
                                          ),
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
                                    isSingleWarehouse
                                        ? '${countByWh[w.id] ?? 0} متوفر / ${items.length} صنف'
                                        : '${countByWh[w.id] ?? 0} صنف',
                                    style: TextStyle(
                                      fontSize: 12.5,
                                      fontWeight: FontWeight.w900,
                                      color: AppColors.primaryOf(context),
                                    ),
                                  ),
                                  Text(
                                    'إجمالي ${Fmt.qty(qtyByWh[w.id] ?? 0)} وحدة',
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      color: AppColors.text3Of(context),
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          ),
                          const SizedBox(height: 10),
                          Wrap(
                            spacing: 8,
                            runSpacing: 6,
                            children: [
                              ActionChip(
                                avatar: const Icon(Icons.inventory_2_outlined,
                                    size: 16),
                                label: const Text('جرد المخزن'),
                                onPressed: () =>
                                    _openWarehouseStockSheet(context, ref, w, isSingleWarehouse: isSingleWarehouse),
                              ),
                              if (w.id != null && w.id != defId)
                                ActionChip(
                                  avatar: const Icon(
                                      Icons.check_circle_outline,
                                      size: 16),
                                  label: const Text('تعيين افتراضي للجهاز'),
                                  onPressed: () async {
                                    await ref
                                        .read(repoProvider)
                                        .setDefaultWarehouseId(w.id!);
                                    bump(ref);
                                    if (context.mounted) {
                                      showSnack(
                                          context, 'تم تعيين ${w.name} افتراضياً');
                                    }
                                  },
                                ),
                              ActionChip(
                                avatar: const Icon(Icons.edit_outlined, size: 16),
                                label: const Text('تعديل'),
                                onPressed: () => _openWarehouseDialog(
                                  context,
                                  ref,
                                  existing: w,
                                ),
                              ),
                              if (!w.isDefault)
                                ActionChip(
                                  avatar: Icon(
                                    Icons.delete_outline,
                                    size: 16,
                                    color: AppColors.dangerOf(context),
                                  ),
                                  label: const Text('حذف'),
                                  onPressed: () async {
                                    final ok = await confirmDialog(
                                      context,
                                      title: 'حذف المخزن',
                                      message: 'هل تريد حذف «${w.name}»؟',
                                      confirmText: 'حذف',
                                      danger: true,
                                    );
                                    if (!ok) return;
                                    try {
                                      await ref
                                          .read(repoProvider)
                                          .deleteWarehouse(w.id!);
                                      bump(ref);
                                    } catch (e) {
                                      if (context.mounted) {
                                        showSnack(context, '$e', error: true);
                                      }
                                    }
                                  },
                                ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
          ],
        );
      },
    );
  }
}

class _TransfersTab extends ConsumerWidget {
  const _TransfersTab();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final trAsync = ref.watch(warehouseTransfersProvider);
    final whs = ref.watch(warehousesProvider).valueOrNull ?? const <Warehouse>[];
    final items = ref.watch(itemsProvider).valueOrNull ?? const <Item>[];
    final whNames = {for (final w in whs) if (w.id != null) w.id!: w.name};
    final isDesktop = isDesktopLayout(context);

    return trAsync.when(
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (e, _) => EmptyState(
        icon: Icons.error_outline,
        title: 'تعذّر تحميل التحويلات',
        message: '$e',
      ),
      data: (list) {
        if (isDesktop) {
          return Column(
            children: [
              DesktopToolbar(
                filters: [
                  DesktopStatusBadge(
                    label: '${list.length} سند تحويل',
                    color: AppColors.primaryOf(context),
                    icon: Icons.compare_arrows_rounded,
                  ),
                ],
                actions: [
                  FilledButton.icon(
                    onPressed: whs.length < 2
                        ? null
                        : () => _openCreateTransferDialog(
                              context,
                              ref,
                              warehouses: whs,
                              items: items,
                            ),
                    icon: const Icon(Icons.compare_arrows_rounded, size: 18),
                    label: Text(
                      whs.length < 2
                          ? 'أضف مخزناً ثانياً أولاً للتحويل'
                          : 'تحويل أصناف بين المخازن',
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Expanded(
                child: list.isEmpty
                    ? const EmptyState(
                        icon: Icons.swap_horiz_rounded,
                        title: 'لا توجد تحويلات مخزنية بعد',
                        message:
                            'حافظ على توازن مخزونك بتسجيل سندات النقل بين الفروع والمخازن.',
                      )
                    : DesktopDataTable(
                        shrinkWrap: false,
                        columns: const [
                          DesktopTableColumn(
                            label: 'رقم السند',
                            minWidth: 100,
                            flex: 1,
                          ),
                          DesktopTableColumn(
                            label: 'من ← إلى',
                            minWidth: 200,
                            flex: 2,
                          ),
                          DesktopTableColumn(
                            label: 'الأصناف المنقولة',
                            minWidth: 200,
                            flex: 2,
                          ),
                          DesktopTableColumn(
                            label: 'التاريخ والوقت',
                            minWidth: 130,
                            flex: 1,
                          ),
                          DesktopTableColumn(
                            label: 'ملاحظات',
                            minWidth: 140,
                            flex: 1,
                          ),
                          DesktopTableColumn(
                            label: 'الحالة / إجراء',
                            minWidth: 120,
                            flex: 1,
                          ),
                        ],
                        rows: [
                          for (final tr in list)
                            DesktopTableRowData(
                              cells: [
                                Text(
                                  tr.number.isEmpty ? '#${tr.id}' : tr.number,
                                  style: desktopTabularStyle(context,
                                      fontWeight: FontWeight.w900,
                                      color: AppColors.primaryOf(context)),
                                ),
                                Text(
                                  '${whNames[tr.fromWarehouseId] ?? '#${tr.fromWarehouseId}'}  ←  ${whNames[tr.toWarehouseId] ?? '#${tr.toWarehouseId}'}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                      fontSize: 13, fontWeight: FontWeight.w800),
                                ),
                                Text(
                                  tr.items.isEmpty
                                      ? '0 صنف'
                                      : tr.items
                                          .map((l) =>
                                              '${l.itemName} (${Fmt.qty(l.qty)} ${l.unit})')
                                          .join('، '),
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                      fontSize: 12,
                                      color: AppColors.text2Of(context)),
                                ),
                                Text(
                                  Fmt.dateTime(tr.date),
                                  style: desktopTabularStyle(context,
                                      fontSize: 12,
                                      fontWeight: FontWeight.w600,
                                      color: AppColors.text3Of(context)),
                                ),
                                Text(
                                  tr.notes.isEmpty ? '—' : tr.notes,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                      fontSize: 12,
                                      color: AppColors.text2Of(context)),
                                ),
                                Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    if (tr.status == 'reversed')
                                      const DesktopStatusBadge(
                                        label: 'معكوس',
                                        color: Color(0xFFE11D48),
                                        icon: Icons.undo_rounded,
                                      )
                                    else
                                      OutlinedButton.icon(
                                        style: OutlinedButton.styleFrom(
                                          foregroundColor: AppColors.dangerOf(context),
                                          side: BorderSide(color: AppColors.dangerOf(context).withValues(alpha: 0.4)),
                                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                                          visualDensity: VisualDensity.compact,
                                        ),
                                        icon: const Icon(Icons.undo_rounded, size: 14),
                                        label: const Text('عكس', style: TextStyle(fontSize: 11.5)),
                                        onPressed: () => _confirmReverseTransfer(context, ref, tr),
                                      ),
                                  ],
                                ),
                              ],
                            ),
                        ],
                      ),
              ),
            ],
          );
        }

        return ListView(
          padding: const EdgeInsets.fromLTRB(12, 12, 12, 90),
          children: [
            FilledButton.icon(
              onPressed: whs.length < 2
                  ? null
                  : () => _openCreateTransferDialog(
                        context,
                        ref,
                        warehouses: whs,
                        items: items,
                      ),
              icon: const Icon(Icons.compare_arrows_rounded, size: 18),
              label: Text(
                whs.length < 2
                    ? 'أضف مخزناً ثانياً أولاً للتحويل'
                    : 'تحويل أصناف بين المخازن',
              ),
            ),
            const SizedBox(height: 12),
            if (list.isEmpty)
              const EmptyState(
                icon: Icons.swap_horiz_rounded,
                title: 'لا توجد تحويلات مخزنية بعد',
                message: 'حافظ على توازن مخزونك بتسجيل سندات النقل بين الفروع والمخازن.',
              )
            else
              for (final tr in list)
                Card(
                  margin: const EdgeInsets.only(bottom: 10),
                  child: Padding(
                    padding: const EdgeInsets.all(14),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Text(
                              tr.number.isEmpty ? '#${tr.id}' : tr.number,
                              style: TextStyle(
                                fontWeight: FontWeight.w900,
                                color: AppColors.primaryOf(context),
                              ),
                            ),
                            Text(
                              Fmt.dateTime(tr.date),
                              style: TextStyle(
                                fontSize: 11.5,
                                color: AppColors.text3Of(context),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                '${whNames[tr.fromWarehouseId] ?? '#${tr.fromWarehouseId}'}  ←  ${whNames[tr.toWarehouseId] ?? '#${tr.toWarehouseId}'}',
                                style: const TextStyle(
                                    fontWeight: FontWeight.w800),
                              ),
                            ),
                            if (tr.status == 'reversed') ...[
                              Pill('معكوس', color: AppColors.dangerOf(context)),
                              const SizedBox(width: 4),
                            ],
                            Pill('${tr.items.length} صنف',
                                color: AppColors.greenOf(context)),
                          ],
                        ),
                        if (tr.items.isNotEmpty) ...[
                          const Divider(height: 14),
                          for (final l in tr.items)
                            Padding(
                              padding: const EdgeInsets.symmetric(vertical: 2),
                              child: Row(
                                mainAxisAlignment:
                                    MainAxisAlignment.spaceBetween,
                                children: [
                                  Expanded(child: Text(l.itemName)),
                                  Text(
                                    '${Fmt.qty(l.qty)} ${l.unit}',
                                    style: const TextStyle(
                                        fontWeight: FontWeight.w700),
                                  ),
                                ],
                              ),
                            ),
                        ],
                        if (tr.notes.isNotEmpty) ...[
                          const SizedBox(height: 6),
                          Text(
                            tr.notes,
                            style: TextStyle(
                              fontSize: 12,
                              color: AppColors.text2Of(context),
                            ),
                          ),
                        ],
                        if (tr.status != 'reversed') ...[
                          const SizedBox(height: 8),
                          Align(
                            alignment: AlignmentDirectional.centerEnd,
                            child: OutlinedButton.icon(
                              style: OutlinedButton.styleFrom(
                                foregroundColor: AppColors.dangerOf(context),
                                side: BorderSide(color: AppColors.dangerOf(context).withValues(alpha: 0.45)),
                                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                                visualDensity: VisualDensity.compact,
                              ),
                              icon: const Icon(Icons.undo_rounded, size: 15),
                              label: const Text('عكس السند وإرجاع الأصناف', style: TextStyle(fontSize: 11.5)),
                              onPressed: () => _confirmReverseTransfer(context, ref, tr),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
          ],
        );
      },
    );
  }
}

Future<void> _openWarehouseDialog(
  BuildContext context,
  WidgetRef ref, {
  Warehouse? existing,
}) async {
  final nameCtrl = TextEditingController(text: existing?.name ?? '');
  final codeCtrl = TextEditingController(text: existing?.code ?? '');
  final locCtrl = TextEditingController(text: existing?.location ?? '');
  final mgrCtrl = TextEditingController(text: existing?.managerName ?? '');
  var isDefault = existing?.isDefault ?? false;

  await showDialog<void>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setS) => AlertDialog(
        title: Text(existing == null ? 'مخزن جديد' : 'تعديل المخزن'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: nameCtrl,
                decoration: const InputDecoration(labelText: 'اسم المخزن *'),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: codeCtrl,
                decoration: const InputDecoration(labelText: 'الرمز (اختياري)'),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: locCtrl,
                decoration: const InputDecoration(labelText: 'الموقع / العنوان'),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: mgrCtrl,
                decoration: const InputDecoration(labelText: 'اسم المسؤول'),
              ),
              CheckboxListTile(
                value: isDefault,
                contentPadding: EdgeInsets.zero,
                title: const Text('تعيين كمخزن رئيسي افتراضي للمنشأة'),
                onChanged: (v) => setS(() => isDefault = v ?? false),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('إلغاء'),
          ),
          FilledButton(
            onPressed: () async {
              try {
                final now = DateTime.now();
                await ref.read(repoProvider).saveWarehouse(
                      Warehouse(
                        id: existing?.id,
                        name: nameCtrl.text.trim(),
                        code: codeCtrl.text.trim(),
                        location: locCtrl.text.trim(),
                        managerName: mgrCtrl.text.trim(),
                        isDefault: isDefault,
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
            child: const Text('حفظ'),
          ),
        ],
      ),
    ),
  );
  nameCtrl.dispose();
  codeCtrl.dispose();
  locCtrl.dispose();
  mgrCtrl.dispose();
}

Future<void> _openWarehouseStockSheet(
  BuildContext context,
  WidgetRef ref,
  Warehouse wh, {
  bool isSingleWarehouse = false,
}) async {
  var filterMode = 0; // 0: الكل، 1: المتوفر، 2: السالب، 3: الصفري
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setSheetState) => Consumer(
        builder: (ctx, ref, _) {
          final stocksAsync = ref.watch(warehouseStocksProvider(wh.id));
          final items = ref.watch(itemsProvider).valueOrNull ?? const <Item>[];
          final itemById = <int, Item>{
            for (final i in items)
              if (i.id != null) i.id!: i,
          };
          return DraggableScrollableSheet(
            expand: false,
            initialChildSize: 0.78,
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
                          'مخزون: ${wh.name}',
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
                  child: stocksAsync.when(
                    loading: () =>
                        const Center(child: CircularProgressIndicator()),
                    error: (e, _) => Center(child: Text('$e')),
                    data: (stocks) {
                      final stockByItemId = <int, WarehouseStock>{};
                      for (final s in stocks) {
                        if (itemById.isEmpty || itemById.containsKey(s.itemId)) {
                          stockByItemId[s.itemId] = s;
                        }
                      }
                      final allEntries = <WarehouseStock>[...stockByItemId.values];
                      if (isSingleWarehouse) {
                        for (final it in items) {
                          final id = it.id;
                          if (id != null && !stockByItemId.containsKey(id)) {
                            allEntries.add(
                              WarehouseStock(
                                warehouseId: wh.id ?? 0,
                                itemId: id,
                                quantity: 0,
                                minQuantity: it.minQuantity,
                                updatedAt: it.updatedAt,
                              ),
                            );
                          }
                        }
                      }
                      final negCount = allEntries
                          .where((s) => s.quantity < -0.0001)
                          .length;
                      final posCount = allEntries
                          .where((s) => s.quantity > 0.0001)
                          .length;
                      final zeroCount = allEntries
                          .where((s) => s.quantity.abs() <= 0.0001)
                          .length;
                      final filtered = switch (filterMode) {
                        1 => allEntries
                            .where((s) => s.quantity > 0.0001)
                            .toList(),
                        2 => allEntries
                            .where((s) => s.quantity < -0.0001)
                            .toList(),
                        3 => allEntries
                            .where((s) => s.quantity.abs() <= 0.0001)
                            .toList(),
                        _ => allEntries,
                      };
                      return Column(
                        children: [
                          SingleChildScrollView(
                            scrollDirection: Axis.horizontal,
                            padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
                            child: Row(
                              children: [
                                ChoiceChip(
                                  label: Text('الكل (${allEntries.length})'),
                                  selected: filterMode == 0,
                                  onSelected: (_) =>
                                      setSheetState(() => filterMode = 0),
                                ),
                                const SizedBox(width: 6),
                                ChoiceChip(
                                  label: Text('المتوفر ($posCount)'),
                                  selected: filterMode == 1,
                                  onSelected: (_) =>
                                      setSheetState(() => filterMode = 1),
                                ),
                                const SizedBox(width: 6),
                                ChoiceChip(
                                  label: Text('السالب ($negCount)'),
                                  selected: filterMode == 2,
                                  onSelected: (_) =>
                                      setSheetState(() => filterMode = 2),
                                ),
                                const SizedBox(width: 6),
                                ChoiceChip(
                                  label: Text('الصفري ($zeroCount)'),
                                  selected: filterMode == 3,
                                  onSelected: (_) =>
                                      setSheetState(() => filterMode = 3),
                                ),
                              ],
                            ),
                          ),
                          Expanded(
                            child: filtered.isEmpty
                                ? const EmptyState(
                                    icon: Icons.inventory_2_outlined,
                                    title: 'لا توجد أصناف ضمن هذا التصنيف',
                                  )
                                : ListView.separated(
                                    controller: sc,
                                    padding: const EdgeInsets.all(12),
                                    itemCount: filtered.length,
                                    separatorBuilder: (_, __) =>
                                        const Divider(height: 1),
                                    itemBuilder: (_, i) {
                                      final st = filtered[i];
                                      final it = itemById[st.itemId];
                                      final isNegative = st.quantity < -0.0001;
                                      final isLow = !isNegative &&
                                          st.quantity <= st.minQuantity &&
                                          st.minQuantity > 0;
                                      return ListTile(
                                        title: Text(
                                          it?.name ?? 'صنف #${st.itemId}',
                                          style: const TextStyle(
                                              fontWeight: FontWeight.w700),
                                        ),
                                        subtitle:
                                            it != null && it.sku.isNotEmpty
                                                ? Text(it.sku)
                                                : null,
                                        trailing: Text(
                                          '${Fmt.qty(st.quantity)} ${it?.unit ?? ''}',
                                          style: TextStyle(
                                            fontWeight: FontWeight.w900,
                                            color: (isNegative || isLow)
                                                ? AppColors.dangerOf(context)
                                                : AppColors.primaryOf(context),
                                          ),
                                        ),
                                      );
                                    },
                                  ),
                          ),
                        ],
                      );
                    },
                  ),
                ),
              ],
            ),
          );
        },
      ),
    ),
  );
}

Future<void> _confirmReverseTransfer(
  BuildContext context,
  WidgetRef ref,
  WarehouseTransfer tr,
) async {
  final numStr = tr.number.isEmpty ? '#${tr.id}' : tr.number;
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('تأكيد عكس سند التحويل'),
      content: Text(
        'هل أنت متأكد من عكس سند التحويل $numStr؟\n\n'
        'سيتم إنشاء سند تحويل عكسي لإعادة الأصناف المنقولة إلى المخزن المصدر '
        'مع التحقق من توفر الكميات في مخزن الوجهة.',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx, false),
          child: const Text('إلغاء'),
        ),
        FilledButton.icon(
          style: FilledButton.styleFrom(
            backgroundColor: AppColors.dangerOf(context),
          ),
          onPressed: () => Navigator.pop(ctx, true),
          icon: const Icon(Icons.undo_rounded, size: 18),
          label: const Text('تأكيد العكس'),
        ),
      ],
    ),
  );
  if (confirmed != true || !context.mounted) return;

  try {
    final revId = await ref.read(repoProvider).reverseWarehouseTransfer(tr.id!);
    Sfx.success();
    bump(ref);
    if (context.mounted) {
      showSnack(context, 'تم عكس السند $numStr بنجاح (سند عكسي #$revId) 🔄');
    }
  } catch (e) {
    if (context.mounted) {
      showSnack(context, '$e', error: true);
    }
  }
}

Future<void> _openCreateTransferDialog(
  BuildContext context,
  WidgetRef ref, {
  required List<Warehouse> warehouses,
  required List<Item> items,
}) async {
  if (warehouses.length < 2 || items.isEmpty) {
    showSnack(context, 'تأكد من وجود مخزنين وصنف واحد على الأقل.', error: true);
    return;
  }
  final repo = ref.read(repoProvider);
  int fromWh = warehouses.first.id!;
  int toWh = warehouses.firstWhere((w) => w.id != fromWh, orElse: () => warehouses[1]).id!;

  Map<int, double> fromStocks = {};
  Future<void> loadStocks(int whId) async {
    try {
      final list = await repo.warehouseStocks(warehouseId: whId);
      fromStocks = {for (final s in list) s.itemId: s.quantity};
    } catch (_) {
      fromStocks = {};
    }
  }

  await loadStocks(fromWh);

  // اختيار أول صنف متوفر في المخزن المصدر إن وجد
  int selectedItemId = items.firstWhere(
    (it) => (fromStocks[it.id] ?? 0.0) > 0,
    orElse: () => items.first,
  ).id!;

  final qtyCtrl = TextEditingController(text: '1');
  final notesCtrl = TextEditingController();
  final lines = <WarehouseTransferItem>[];

  if (!context.mounted) return;

  await showDialog<void>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setS) {
        final toWhCandidates = warehouses.where((w) => w.id != fromWh).toList();
        if (!toWhCandidates.any((w) => w.id == toWh) && toWhCandidates.isNotEmpty) {
          toWh = toWhCandidates.first.id!;
        }

        final currentItemStock = fromStocks[selectedItemId] ?? 0.0;

        return AlertDialog(
          title: const Text('سند تحويل مخزني'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                DropdownButtonFormField<int>(
                  initialValue: fromWh,
                  isExpanded: true,
                  decoration: const InputDecoration(labelText: 'من مخزن (المصدر)'),
                  items: [
                    for (final w in warehouses)
                      DropdownMenuItem(value: w.id, child: Text(w.name)),
                  ],
                  onChanged: (v) async {
                    if (v != null && v != fromWh) {
                      fromWh = v;
                      await loadStocks(fromWh);
                      final nextToCandidates = warehouses.where((w) => w.id != fromWh).toList();
                      if (toWh == fromWh && nextToCandidates.isNotEmpty) {
                        toWh = nextToCandidates.first.id!;
                      }
                      if (lines.isNotEmpty) {
                        final invalidLines = <String>[];
                        for (final l in lines) {
                          final avail = fromStocks[l.itemId] ?? 0.0;
                          if (l.qty > avail) {
                            invalidLines.add('«${l.itemName}» (المتاح: ${Fmt.qty(avail)})');
                          }
                        }
                        if (invalidLines.isNotEmpty && ctx.mounted) {
                          showSnack(
                            ctx,
                            'تنبيه: تغير المخزن المصدر، وبعض الأصناف المضافة تتجاوز المتاح فيه: ${invalidLines.join('، ')}',
                            error: true,
                          );
                        }
                      }
                      setS(() {});
                    }
                  },
                ),
                const SizedBox(height: 10),
                DropdownButtonFormField<int>(
                  key: ValueKey('transfer_to_wh_${fromWh}_$toWh'),
                  initialValue: toWh,
                  isExpanded: true,
                  decoration: const InputDecoration(labelText: 'إلى مخزن (الوجهة)'),
                  items: [
                    for (final w in toWhCandidates)
                      DropdownMenuItem(value: w.id, child: Text(w.name)),
                  ],
                  onChanged: (v) {
                    if (v != null) setS(() => toWh = v);
                  },
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      flex: 5,
                      child: DropdownButtonFormField<int>(
                        key: ValueKey('transfer_item_$selectedItemId'),
                        initialValue: selectedItemId,
                        isExpanded: true,
                        decoration: InputDecoration(
                          labelText: 'الصنف',
                          helperText: 'المتاح بالمصدر: ${Fmt.qty(currentItemStock)}',
                          helperStyle: TextStyle(
                            color: currentItemStock <= 0
                                ? AppColors.dangerOf(context)
                                : AppColors.text2Of(context),
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        items: [
                          for (final it in items)
                            DropdownMenuItem(
                              value: it.id,
                              child: Text(
                                '${it.name} (المتاح: ${Fmt.qty(fromStocks[it.id] ?? 0.0)})',
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                        ],
                        onChanged: (v) {
                          if (v != null) setS(() => selectedItemId = v);
                        },
                      ),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      flex: 3,
                      child: TextField(
                        controller: qtyCtrl,
                        keyboardType:
                            const TextInputType.numberWithOptions(decimal: true),
                        decoration: const InputDecoration(labelText: 'الكمية'),
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.add_circle_rounded),
                      color: AppColors.primaryOf(context),
                      tooltip: 'إضافة الصنف',
                      onPressed: () {
                        final q = Fmt.parseAmount(qtyCtrl.text) ?? 0;
                        if (q <= 0) {
                          showSnack(ctx, 'أدخل كمية صالحة أكبر من صفر.', error: true);
                          return;
                        }
                        final it = items.firstWhere((e) => e.id == selectedItemId);
                        final avail = fromStocks[it.id] ?? 0.0;
                        if (avail <= 0) {
                          showSnack(
                            ctx,
                            'الصنف «${it.name}» غير متوفر في المخزن المصدر (الرصيد: 0).',
                            error: true,
                          );
                          return;
                        }

                        final existingIdx = lines.indexWhere((l) => l.itemId == it.id);
                        if (existingIdx >= 0) {
                          final mergedQty = lines[existingIdx].qty + q;
                          if (mergedQty > avail) {
                            showSnack(
                              ctx,
                              'الكمية الإجمالية (${Fmt.qty(mergedQty)}) تتجاوز الرصيد المتاح بالمخزن المصدر (${Fmt.qty(avail)}).',
                              error: true,
                            );
                            return;
                          }
                          setS(() {
                            lines[existingIdx] = WarehouseTransferItem(
                              itemId: it.id!,
                              itemName: it.name,
                              qty: mergedQty,
                              unit: it.unit,
                              unitFactor: 1.0,
                            );
                            qtyCtrl.text = '1';
                          });
                        } else {
                          if (q > avail) {
                            showSnack(
                              ctx,
                              'الكمية المطلوبة (${Fmt.qty(q)}) أكبر من الرصيد المتاح بالمخزن المصدر (${Fmt.qty(avail)}).',
                              error: true,
                            );
                            return;
                          }
                          setS(() {
                            lines.add(WarehouseTransferItem(
                              itemId: it.id!,
                              itemName: it.name,
                              qty: q,
                              unit: it.unit,
                              unitFactor: 1.0,
                            ));
                            qtyCtrl.text = '1';
                          });
                        }
                      },
                    ),
                  ],
                ),
                if (lines.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  const Text('الأصناف المجهزة للتحويل:',
                      style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800)),
                  const SizedBox(height: 4),
                  for (var i = 0; i < lines.length; i++) ...[
                    Builder(
                      builder: (bCtx) {
                        final l = lines[i];
                        final avail = fromStocks[l.itemId] ?? 0.0;
                        final isExcess = l.qty > avail;
                        return Container(
                          margin: const EdgeInsets.only(bottom: 4),
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                          decoration: BoxDecoration(
                            color: isExcess
                                ? AppColors.dangerOf(context).withValues(alpha: 0.1)
                                : AppColors.surface2Of(context),
                            borderRadius: BorderRadius.circular(8),
                            border: isExcess
                                ? Border.all(color: AppColors.dangerOf(context).withValues(alpha: 0.5))
                                : null,
                          ),
                          child: Row(
                            children: [
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(l.itemName, style: const TextStyle(fontWeight: FontWeight.w700)),
                                    if (isExcess)
                                      Text(
                                        'تتجاوز المتاح بالمصدر (${Fmt.qty(avail)})',
                                        style: TextStyle(fontSize: 11, color: AppColors.dangerOf(context)),
                                      ),
                                  ],
                                ),
                              ),
                              Text('${Fmt.qty(l.qty)} ${l.unit}', style: const TextStyle(fontWeight: FontWeight.w800)),
                              IconButton(
                                icon: const Icon(Icons.close, size: 16),
                                onPressed: () => setS(() => lines.removeAt(i)),
                              ),
                            ],
                          ),
                        );
                      },
                    ),
                  ],
                ],
                const SizedBox(height: 8),
                TextField(
                  controller: notesCtrl,
                  decoration: const InputDecoration(labelText: 'ملاحظات التحويل'),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('إلغاء'),
            ),
            FilledButton(
              onPressed: () async {
                try {
                  final submitLines = [...lines];
                  if (submitLines.isEmpty) {
                    final q = Fmt.parseAmount(qtyCtrl.text) ?? 0;
                    final it = items.firstWhere((e) => e.id == selectedItemId);
                    final avail = fromStocks[it.id] ?? 0.0;
                    if (q <= 0) {
                      showSnack(ctx, 'أضف صنفاً واحداً على الأقل للتحويل.', error: true);
                      return;
                    }
                    if (q > avail) {
                      showSnack(ctx, 'الكمية المطلوبة من «${it.name}» تتجاوز المتوفر بالمخزن المصدر (${Fmt.qty(avail)}).', error: true);
                      return;
                    }
                    submitLines.add(WarehouseTransferItem(
                      itemId: it.id!,
                      itemName: it.name,
                      qty: q,
                      unit: it.unit,
                      unitFactor: 1.0,
                    ));
                  }

                  for (final l in submitLines) {
                    final avail = fromStocks[l.itemId] ?? 0.0;
                    if (l.qty > avail) {
                      showSnack(ctx, 'الكمية المطلوبة من «${l.itemName}» (${Fmt.qty(l.qty)}) تتجاوز المتوفر بالمخزن المصدر (${Fmt.qty(avail)}).', error: true);
                      return;
                    }
                  }

                  await ref.read(repoProvider).createWarehouseTransfer(
                        fromWarehouseId: fromWh,
                        toWarehouseId: toWh,
                        items: submitLines,
                        notes: notesCtrl.text.trim(),
                      );
                  Sfx.success();
                  bump(ref);
                  if (ctx.mounted) Navigator.pop(ctx);
                } catch (e) {
                  if (ctx.mounted) showSnack(ctx, '$e', error: true);
                }
              },
              child: const Text('ترحيل التحويل'),
            ),
          ],
        );
      },
    ),
  );
  qtyCtrl.dispose();
  notesCtrl.dispose();
}
