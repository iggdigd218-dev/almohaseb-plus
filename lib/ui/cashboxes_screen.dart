import 'dart:async' show unawaited;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/accounting.dart';
import '../core/currency_math.dart';
import '../core/desktop.dart';
import '../core/format.dart';
import '../core/models.dart';
import '../core/sfx.dart';
import '../core/theme.dart';
import '../data/providers.dart';
import '../data/repository.dart' show ExpenseBreakdownDetail, RepoErpExtension;
import '../data/services/cashbox_ledger_service.dart';
import 'desktop_widgets.dart';
import 'dialogs/cashbox_recovery_dialog.dart';
import 'widgets.dart';
import '../core/l10n.dart';

CurrencyDef _resolveDefaultCurrencyDef(
  List<CurrencyDef> currencies,
  Map<String, String> settings,
) {
  if (currencies.isEmpty) return kDefaultCurrencies.first;
  final defCode = (settings['defaultCurrency'] ?? '').trim().toUpperCase();
  if (defCode.isNotEmpty) {
    final hit = currencies
        .where((c) => c.code.trim().toUpperCase() == defCode)
        .firstOrNull;
    if (hit != null) return hit;
  }
  return currencies.first;
}

/// شاشة الصناديق والخزائن والمصروفات التشغيلية (Phase 1 ERP).
class CashboxesScreen extends ConsumerStatefulWidget {
  const CashboxesScreen({super.key});

  @override
  ConsumerState<CashboxesScreen> createState() => _CashboxesScreenState();
}

class _CashboxesScreenState extends ConsumerState<CashboxesScreen>
    with SingleTickerProviderStateMixin {
  late TabController _tabs;
  int _desktopTab = 0;
  bool _hasPendingCashboxAnomaly = false;

  @override
  void initState() {
    super.initState();
    _tabs = TabController(length: 2, vsync: this);
    unawaited(_autoReconcileAndCheckCashboxes());
  }

  Future<void> _autoReconcileAndCheckCashboxes() async {
    try {
      final repo = ref.read(repoProvider);
      final res = await CashboxLedgerService.autoReconcileWorkspace(repo);
      if (res.createdMovesCount > 0 || res.repairedOrphanMoves > 0) {
        if (mounted) bump(ref);
        try {
          unawaited(ref.read(syncEngineProvider).processQueue());
        } catch (e) {
          debugPrint('cashboxes_screen processQueue warning: $e');
        }
      }
      final preview = await CashboxLedgerService.previewRepo(repo);
      if (mounted && _hasPendingCashboxAnomaly != preview.hasWork) {
        setState(() => _hasPendingCashboxAnomaly = preview.hasWork);
      }
    } catch (e) {
      debugPrint('cashboxes_screen autoReconcile warning: $e');
    }
  }

  @override
  void dispose() {
    _tabs.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isOwner = ref.watch(isOwnerProvider).valueOrNull == true;
    final canManage = isOwner ||
        (ref.watch(totalsScopeContextProvider).valueOrNull?.isManagerScope ??
            false);
    final isDesktop = isDesktopLayout(context);

    if (isDesktop) {
      return Column(
        children: [
          DesktopPageHeader(
            icon: Icons.account_balance_wallet_rounded,
            title: 'الصناديق والخزائن والمصروفات',
            subtitle: 'إدارة السيولة النقدية والحسابات البنكية والمصروفات التشغيلية',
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
                segments: [
                  ButtonSegment(
                    value: 0,
                    icon: const Icon(Icons.account_balance_wallet_outlined, size: 16),
                    label: Text(context.tr('الصناديق والخزائن')),
                  ),
                  ButtonSegment(
                    value: 1,
                    icon: const Icon(Icons.receipt_long_outlined, size: 16),
                    label: Text(context.tr('المصروفات التشغيلية')),
                  ),
                ],
                selected: {_desktopTab},
                onSelectionChanged: (s) {
                  if (s.isNotEmpty) setState(() => _desktopTab = s.first);
                },
              ),
            ],
          ),
          if (!canManage)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
              child: Container(
                width: double.infinity,
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                decoration: BoxDecoration(
                  color: AppColors.accentOf(context).withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: AppColors.accentOf(context).withValues(alpha: 0.35),
                  ),
                ),
                child: Row(
                  children: [
                    Icon(Icons.lock_outline_rounded,
                        size: 16, color: AppColors.accentOf(context)),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'تعديل الصندوق الرئيسي وأدوات استعادة دفتر الصندوق محصورة بالمالك أو المدير فقط.',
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
            ),
          Expanded(
            child: _desktopTab == 0
                ? _CashboxesTab(
                    canManageMain: canManage,
                    hasLedgerAnomaly: _hasPendingCashboxAnomaly,
                    onReconciled: _autoReconcileAndCheckCashboxes,
                  )
                : const _OperatingExpensesTab(),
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
                icon: Icon(Icons.account_balance_wallet_outlined, size: 19),
                text: 'الصناديق والخزائن',
              ),
              Tab(
                icon: Icon(Icons.receipt_long_outlined, size: 19),
                text: 'المصروفات التشغيلية',
              ),
            ],
          ),
        ),
        if (!canManage)
          Container(
            width: double.infinity,
            margin: const EdgeInsets.fromLTRB(12, 8, 12, 0),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            decoration: BoxDecoration(
              color: AppColors.accentOf(context).withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color: AppColors.accentOf(context).withValues(alpha: 0.35),
              ),
            ),
            child: Row(
              children: [
                Icon(Icons.lock_outline_rounded,
                    size: 16, color: AppColors.accentOf(context)),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'تعديل الصندوق الرئيسي وأدوات استعادة دفتر الصندوق محصورة بالمالك أو المدير فقط.',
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
        Expanded(
          child: TabBarView(
            controller: _tabs,
            children: [
              _CashboxesTab(
                canManageMain: canManage,
                hasLedgerAnomaly: _hasPendingCashboxAnomaly,
                onReconciled: _autoReconcileAndCheckCashboxes,
              ),
              const _OperatingExpensesTab(),
            ],
          ),
        ),
      ],
    );
  }
}

class _CashboxesTab extends ConsumerWidget {
  final bool canManageMain;
  final bool hasLedgerAnomaly;
  final Future<void> Function() onReconciled;
  const _CashboxesTab({
    required this.canManageMain,
    required this.hasLedgerAnomaly,
    required this.onReconciled,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final asyncList = ref.watch(cashboxesProvider);
    final currencies =
        ref.watch(currenciesProvider).valueOrNull ?? kDefaultCurrencies;
    final curByCode = {
      for (final c in currencies) c.code.trim().toUpperCase(): c,
    };
    final isDesktop = isDesktopLayout(context);

    return asyncList.when(
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (e, _) => EmptyState(
        icon: Icons.error_outline,
        title: 'تعذّر تحميل الصناديق',
        message: '$e',
      ),
      data: (list) {
        if (isDesktop) {
          final st = ref.watch(settingsProvider).valueOrNull ?? const {};
          final defCur = _resolveDefaultCurrencyDef(currencies, st);
          final totalBal = list
              .where((c) =>
                  c.currency.trim().toUpperCase() ==
                  defCur.code.trim().toUpperCase())
              .fold<double>(0, (s, c) => s + c.currentBalance);
          final bankCount =
              list.where((c) => c.kind == CashboxKind.bank).length;

          return Column(
            children: [
              DesktopToolbar(
                actions: [
                  if (canManageMain && list.isNotEmpty && hasLedgerAnomaly)
                    OutlinedButton.icon(
                      onPressed: () async {
                        try {
                          await showCashboxRecoveryDialog(context, ref);
                          await onReconciled();
                        } catch (e) {
                          if (context.mounted) {
                            showSnack(context, 'تعذّر مطابقة الدفتر: $e', error: true);
                          }
                        }
                      },
                      icon: const Icon(Icons.fact_check_outlined, size: 18),
                      label: Text(context.tr('مطابقة وإصلاح الدفتر')),
                    ),
                  if (list.length >= 2)
                    OutlinedButton.icon(
                      onPressed: () => _openTransferDialog(
                        context,
                        ref,
                        cashboxes: list,
                      ),
                      icon: const Icon(Icons.swap_horiz_rounded, size: 18),
                      label: Text(context.tr('تحويل بين الصناديق')),
                    ),
                  FilledButton.icon(
                    onPressed: () => _openCashboxDialog(
                      context,
                      ref,
                      currencies: currencies,
                    ),
                    icon: const Icon(Icons.add_rounded, size: 18),
                    label: Text(context.tr('صندوق جديد')),
                  ),
                ],
                filters: [
                  DesktopStatusBadge(
                    label: '${list.length} صندوق وخزينة',
                    color: AppColors.primaryOf(context),
                    icon: Icons.account_balance_wallet_outlined,
                  ),
                  if (bankCount > 0)
                    DesktopStatusBadge(
                      label: '$bankCount حساب بنكي',
                      color: AppColors.violetOf(context),
                      icon: Icons.credit_card_rounded,
                    ),
                ],
              ),
              const SizedBox(height: 10),
              if (list.isNotEmpty) ...[
                Row(
                  children: [
                    Expanded(
                      child: DesktopHeroStatCard(
                        title: 'إجمالي رصيد العملة الأساسية (${defCur.name})',
                        value:
                            '${Fmt.money(totalBal, defCur.decimal)} ${defCur.symbol}',
                        icon: Icons.account_balance_rounded,
                        color: totalBal >= 0
                            ? AppColors.greenOf(context)
                            : AppColors.dangerOf(context),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: DesktopHeroStatCard(
                        title: 'عدد الصناديق النشطة',
                        value: '${list.length}',
                        caption: context.tr('درج / خزينة / حساب بنكي'),
                        icon: Icons.point_of_sale_rounded,
                        color: AppColors.primaryOf(context),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
              ],
              Expanded(
                child: list.isEmpty
                    ? const EmptyState(
                        icon: Icons.account_balance_wallet_outlined,
                        title: 'لا توجد صناديق متاحة',
                        message:
                            'أضف درج كاشير أو خزينة لمتابعة السيولة النقدية.',
                      )
                    : DesktopDataTable(
                        shrinkWrap: false,
                        rowMinHeight: 54,
                        columns: const [
                          DesktopTableColumn(
                            label: 'الصندوق / الخزينة',
                            minWidth: 190,
                            flex: 2,
                          ),
                          DesktopTableColumn(
                            label: 'النوع',
                            minWidth: 105,
                            flex: 1,
                          ),
                          DesktopTableColumn(
                            label: 'العملة',
                            minWidth: 80,
                            flex: 1,
                            alignment: AlignmentDirectional.center,
                          ),
                          DesktopTableColumn(
                            label: 'الرصيد الحالي',
                            minWidth: 130,
                            flex: 1,
                            alignment: AlignmentDirectional.centerEnd,
                          ),
                          DesktopTableColumn(
                            label: 'إجراءات سريعة',
                            minWidth: 220,
                            flex: 2,
                            alignment: AlignmentDirectional.centerEnd,
                          ),
                        ],
                        rows: [
                          for (final cb in list)
                            () {
                              final cDef = curByCode[
                                  cb.currency.trim().toUpperCase()];
                              final dec = cDef?.decimal ?? 0;
                              final sym = cDef?.symbol ?? cb.currency;
                              final pos = cb.currentBalance >= 0;
                              final canEdit = canManageMain || !cb.isMain;
                              final tone = cb.isMain
                                  ? AppColors.primaryOf(context)
                                  : (cb.kind == CashboxKind.bank
                                      ? AppColors.violetOf(context)
                                      : AppColors.greenOf(context));
                              return DesktopTableRowData(
                                onTap: () => _openMovesSheet(context, ref, cb),
                                cells: [
                                  Row(
                                    children: [
                                      Container(
                                        width: 34,
                                        height: 34,
                                        decoration: BoxDecoration(
                                          color: tone.withValues(alpha: 0.12),
                                          borderRadius:
                                              BorderRadius.circular(9),
                                        ),
                                        alignment: Alignment.center,
                                        child: Icon(
                                          cb.isMain
                                              ? Icons.account_balance_rounded
                                              : (cb.kind == CashboxKind.bank
                                                  ? Icons.credit_card_rounded
                                                  : Icons
                                                      .point_of_sale_rounded),
                                          size: 18,
                                          color: tone,
                                        ),
                                      ),
                                      const SizedBox(width: 10),
                                      Expanded(
                                        child: Row(
                                          children: [
                                            Flexible(
                                              child: Text(
                                                cb.name,
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: const TextStyle(
                                                    fontSize: 13.5,
                                                    fontWeight: FontWeight.w800),
                                              ),
                                            ),
                                            if (cb.isMain) ...[
                                              const SizedBox(width: 6),
                                              DesktopStatusBadge(
                                                label: 'رئيسي',
                                                color:
                                                    AppColors.primaryOf(context),
                                              ),
                                            ],
                                          ],
                                        ),
                                      ),
                                    ],
                                  ),
                                  Text(
                                    cb.kind.label,
                                    style: TextStyle(
                                      fontSize: 12.5,
                                      color: AppColors.text2Of(context),
                                    ),
                                  ),
                                  DesktopStatusBadge(
                                    label: cb.currency,
                                    color: tone,
                                  ),
                                  Text(
                                    '${Fmt.money(cb.currentBalance, dec)} $sym',
                                    style: desktopTabularStyle(
                                      context,
                                      fontSize: 14,
                                      fontWeight: FontWeight.w900,
                                      color: pos
                                          ? AppColors.greenOf(context)
                                          : AppColors.dangerOf(context),
                                    ),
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
                                        onPressed: () => _openManualMoveDialog(
                                            context, ref, cb,
                                            direction: 'in'),
                                        icon: const Icon(
                                            Icons.arrow_downward_rounded,
                                            size: 15),
                                        label: Text(context.tr('إيداع'),
                                            style: const TextStyle(fontSize: 11.5)),
                                      ),
                                      TextButton.icon(
                                        style: TextButton.styleFrom(
                                          visualDensity: VisualDensity.compact,
                                          foregroundColor:
                                              AppColors.dangerOf(context),
                                        ),
                                        onPressed: () => _openManualMoveDialog(
                                            context, ref, cb,
                                            direction: 'out'),
                                        icon: const Icon(
                                            Icons.arrow_upward_rounded,
                                            size: 15),
                                        label: Text(context.tr('سحب'),
                                            style: const TextStyle(fontSize: 11.5)),
                                      ),
                                      if (canEdit)
                                        IconButton(
                                          tooltip: context.tr('تعديل'),
                                          visualDensity: VisualDensity.compact,
                                          onPressed: () => _openCashboxDialog(
                                            context,
                                            ref,
                                            existing: cb,
                                            currencies: currencies,
                                          ),
                                          icon: const Icon(Icons.edit_outlined,
                                              size: 17),
                                        ),
                                      if (!cb.isMain && canEdit)
                                        IconButton(
                                          tooltip: context.tr('حذف'),
                                          visualDensity: VisualDensity.compact,
                                          onPressed: () async {
                                            final ok = await confirmDialog(
                                              context,
                                              title: 'حذف الصندوق',
                                              message:
                                                  'هل تريد حذف «${cb.name}»؟ لن تُحذف القيود المالية السابقة.',
                                              confirmText: 'حذف',
                                              danger: true,
                                            );
                                            if (!ok) return;
                                            try {
                                              await ref
                                                  .read(repoProvider)
                                                  .deleteCashbox(cb.id!);
                                              bump(ref);
                                              if (context.mounted) {
                                                showSnack(
                                                    context, 'تم حذف الصندوق');
                                              }
                                            } catch (e) {
                                              if (context.mounted) {
                                                showSnack(context, '$e',
                                                    error: true);
                                              }
                                            }
                                          },
                                          icon: Icon(Icons.delete_outline,
                                              size: 17,
                                              color:
                                                  AppColors.dangerOf(context)),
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
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton.icon(
                  onPressed: () => _openCashboxDialog(
                    context,
                    ref,
                    currencies: currencies,
                  ),
                  icon: const Icon(Icons.add_rounded, size: 18),
                  label: Text(context.tr('صندوق جديد')),
                ),
                if (list.length >= 2)
                  OutlinedButton.icon(
                    onPressed: () => _openTransferDialog(
                      context,
                      ref,
                      cashboxes: list,
                    ),
                    icon: const Icon(Icons.swap_horiz_rounded, size: 18),
                    label: Text(context.tr('تحويل بين الصناديق')),
                  ),
                if (canManageMain && list.isNotEmpty && hasLedgerAnomaly)
                  OutlinedButton.icon(
                    onPressed: () async {
                      try {
                        await showCashboxRecoveryDialog(context, ref);
                        await onReconciled();
                      } catch (e) {
                        if (context.mounted) {
                          showSnack(context, 'تعذّر مطابقة الدفتر: $e', error: true);
                        }
                      }
                    },
                    icon: const Icon(Icons.fact_check_outlined, size: 18),
                    label: Text(context.tr('مطابقة وإصلاح الدفتر')),
                  ),
              ],
            ),
            const SizedBox(height: 12),
            if (list.isEmpty)
              const EmptyState(
                icon: Icons.account_balance_wallet_outlined,
                title: 'لا توجد صناديق متاحة',
                message: 'أضف درج كاشير أو خزينة لمتابعة السيولة النقدية.',
              )
            else
              for (final cb in list)
                _CashboxCard(
                  cashbox: cb,
                  currencyDef: curByCode[cb.currency.trim().toUpperCase()],
                  canEdit: canManageMain || !cb.isMain,
                  onTapStatement: () => _openMovesSheet(context, ref, cb),
                  onDeposit: () => _openManualMoveDialog(
                    context,
                    ref,
                    cb,
                    direction: 'in',
                  ),
                  onWithdraw: () => _openManualMoveDialog(
                    context,
                    ref,
                    cb,
                    direction: 'out',
                  ),
                  onEdit: () => _openCashboxDialog(
                    context,
                    ref,
                    existing: cb,
                    currencies: currencies,
                  ),
                  onDelete: cb.isMain
                      ? null
                      : () async {
                          final ok = await confirmDialog(
                            context,
                            title: 'حذف الصندوق',
                            message:
                                'هل تريد حذف «${cb.name}»؟ لن تُحذف القيود المالية السابقة.',
                            confirmText: 'حذف',
                            danger: true,
                          );
                          if (!ok) return;
                          try {
                            await ref.read(repoProvider).deleteCashbox(cb.id!);
                            bump(ref);
                            if (context.mounted) {
                              showSnack(context, 'تم حذف الصندوق');
                            }
                          } catch (e) {
                            if (context.mounted) {
                              showSnack(context, '$e', error: true);
                            }
                          }
                        },
                ),
          ],
        );
      },
    );
  }
}

class _CashboxCard extends StatelessWidget {
  final Cashbox cashbox;
  final CurrencyDef? currencyDef;
  final bool canEdit;
  final VoidCallback onTapStatement;
  final VoidCallback onDeposit;
  final VoidCallback onWithdraw;
  final VoidCallback onEdit;
  final VoidCallback? onDelete;

  const _CashboxCard({
    required this.cashbox,
    required this.currencyDef,
    required this.canEdit,
    required this.onTapStatement,
    required this.onDeposit,
    required this.onWithdraw,
    required this.onEdit,
    this.onDelete,
  });

  @override
  Widget build(BuildContext context) {
    final dec = currencyDef?.decimal ?? 0;
    final sym = currencyDef?.symbol ?? cashbox.currency;
    final pos = cashbox.currentBalance >= 0;
    final toneColor = cashbox.isMain
        ? AppColors.primaryOf(context)
        : (cashbox.kind == CashboxKind.bank
            ? AppColors.violetOf(context)
            : AppColors.greenOf(context));

    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      child: InkWell(
        borderRadius: AppRadius.cardAll,
        onTap: onTapStatement,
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
                      color: toneColor.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(11),
                    ),
                    child: Icon(
                      cashbox.isMain
                          ? Icons.account_balance_rounded
                          : (cashbox.kind == CashboxKind.bank
                              ? Icons.credit_card_rounded
                              : Icons.point_of_sale_rounded),
                      color: toneColor,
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
                                cashbox.name,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 15,
                                  fontWeight: FontWeight.w800,
                                ),
                              ),
                            ),
                            if (cashbox.isMain) ...[
                              const SizedBox(width: 6),
                              Pill('الرئيسي', color: AppColors.primaryOf(context)),
                            ],
                          ],
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '${cashbox.kind.label} • ${cashbox.currency}',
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
                        '${Fmt.money(cashbox.currentBalance, dec)} $sym',
                        style: TextStyle(
                          fontSize: 16.5,
                          fontWeight: FontWeight.w900,
                          color: pos
                              ? AppColors.greenOf(context)
                              : AppColors.dangerOf(context),
                        ),
                      ),
                      Text(
                        context.tr('الرصيد الحالي'),
                        style: TextStyle(
                          fontSize: 11,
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
                    avatar: Icon(
                      Icons.arrow_downward_rounded,
                      size: 16,
                      color: AppColors.greenOf(context),
                    ),
                    label: Text(context.tr('إيداع / تغذية')),
                    onPressed: onDeposit,
                  ),
                  ActionChip(
                    avatar: Icon(
                      Icons.arrow_upward_rounded,
                      size: 16,
                      color: AppColors.dangerOf(context),
                    ),
                    label: Text(context.tr('سحب')),
                    onPressed: onWithdraw,
                  ),
                  ActionChip(
                    avatar: const Icon(Icons.list_alt_rounded, size: 16),
                    label: Text(context.tr('الحركات')),
                    onPressed: onTapStatement,
                  ),
                  if (canEdit)
                    ActionChip(
                      avatar: const Icon(Icons.edit_outlined, size: 16),
                      label: Text(context.tr('تعديل')),
                      onPressed: onEdit,
                    ),
                  if (onDelete != null && canEdit)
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

class _OperatingExpensesTab extends ConsumerWidget {
  const _OperatingExpensesTab();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final catsAsync = ref.watch(expenseCategoriesProvider);
    final breakdownAsync = ref.watch(expenseBreakdownProvider);
    final currencies =
        ref.watch(currenciesProvider).valueOrNull ?? kDefaultCurrencies;
    final st = ref.watch(settingsProvider).valueOrNull ?? const {};
    final defCur = _resolveDefaultCurrencyDef(currencies, st);
    final isDesktop = isDesktopLayout(context);

    if (isDesktop) {
      return Column(
        children: [
          DesktopToolbar(
            actions: [
              OutlinedButton.icon(
                onPressed: () => _openExpenseCategoryDialog(context, ref),
                icon: const Icon(Icons.category_outlined, size: 17),
                label: Text(context.tr('بند مصروف جديد')),
              ),
              FilledButton.icon(
                onPressed: () => _openQuickExpenseDialog(
                  context,
                  ref,
                  currencies: currencies,
                ),
                icon: const Icon(Icons.add_rounded, size: 18),
                label: Text(context.tr('تسجيل مصروف تشغيلي')),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Expanded(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(
                  flex: 5,
                  child: DesktopPanel(
                    padding: const EdgeInsets.all(14),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          children: [
                            Icon(Icons.analytics_outlined,
                                size: 18, color: AppColors.primaryOf(context)),
                            const SizedBox(width: 8),
                            const Text(
                              'ملخص مصروفات الشهر الحالي',
                              style: TextStyle(
                                  fontSize: 14, fontWeight: FontWeight.w900),
                            ),
                          ],
                        ),
                        const Divider(height: 18),
                        Expanded(
                          child: breakdownAsync.when(
                            loading: () => const Center(
                                child: CircularProgressIndicator()),
                            error: (e, _) => Text('تعذّر التحميل: $e'),
                            data: (rows) {
                              if (rows.isEmpty) {
                                return const Center(
                                  child: EmptyState(
                                    icon: Icons.receipt_long_outlined,
                                    title: 'لا توجد مصروفات هذا الشهر',
                                    message:
                                        'اضغط «تسجيل مصروف تشغيلي» لتسجيل مصروف جديد.',
                                  ),
                                );
                              }
                              final totalAll = rows.fold<double>(
                                  0, (s, r) => s + r.total);
                              return ListView(
                                children: [
                                  DesktopHeroStatCard(
                                    title: 'إجمالي مصروفات الشهر',
                                    value:
                                        '${Fmt.money(totalAll, defCur.decimal)} ${defCur.symbol}',
                                    icon: Icons.payments_outlined,
                                    color: AppColors.dangerOf(context),
                                  ),
                                  const SizedBox(height: 6),
                                  Text(
                                    'مصروفات تشغيلية معتمدة فقط (اضغط على أي بند لعرض التفاصيل)',
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      color: AppColors.text3Of(context),
                                    ),
                                  ),
                                  const SizedBox(height: 12),
                                  for (final item in rows) ...[
                                    Padding(
                                      padding: const EdgeInsets.only(bottom: 10),
                                      child: InkWell(
                                        borderRadius: BorderRadius.circular(10),
                                        onTap: () => _showExpenseDetailsSheet(
                                          context,
                                          ref,
                                          label: item.label,
                                          categoryId: item.category?.id,
                                          onlyGeneral: item.category == null &&
                                              item.label == 'مصروفات عامة',
                                          defCur: defCur,
                                        ),
                                        child: Padding(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 6,
                                            vertical: 6,
                                          ),
                                          child: Column(
                                            crossAxisAlignment:
                                                CrossAxisAlignment.start,
                                            children: [
                                              Row(
                                                mainAxisAlignment:
                                                    MainAxisAlignment
                                                        .spaceBetween,
                                                children: [
                                                  Expanded(
                                                    child: Row(
                                                      children: [
                                                        Flexible(
                                                          child: Text(
                                                            '${item.label} (${item.count})',
                                                            style: const TextStyle(
                                                              fontWeight:
                                                                  FontWeight
                                                                      .w700,
                                                            ),
                                                          ),
                                                        ),
                                                        const SizedBox(width: 4),
                                                        Icon(
                                                          Icons
                                                              .chevron_left_rounded,
                                                          size: 18,
                                                          color: AppColors
                                                              .text3Of(context),
                                                        ),
                                                      ],
                                                    ),
                                                  ),
                                                  Text(
                                                    '${Fmt.money(item.total, defCur.decimal)} ${defCur.symbol}',
                                                    style: desktopTabularStyle(
                                                      context,
                                                      fontWeight:
                                                          FontWeight.w800,
                                                    ),
                                                  ),
                                                ],
                                              ),
                                          if ((item.category?.monthlyBudget ??
                                                  0) >
                                              0) ...[
                                            const SizedBox(height: 5),
                                            LinearProgressIndicator(
                                              value: (item.total /
                                                      item.category!
                                                          .monthlyBudget)
                                                  .clamp(0.0, 1.0),
                                              minHeight: 7,
                                              borderRadius:
                                                  BorderRadius.circular(4),
                                              color: item.total >
                                                      item.category!
                                                          .monthlyBudget
                                                  ? AppColors.dangerOf(context)
                                                  : AppColors.primaryOf(context),
                                            ),
                                            const SizedBox(height: 3),
                                            Text(
                                              'الميزانية الشهرية: ${Fmt.money(item.category!.monthlyBudget, defCur.decimal)} ${defCur.symbol}',
                                              style: TextStyle(
                                                fontSize: 11,
                                                color:
                                                    AppColors.text3Of(context),
                                              ),
                                            ),
                                          ],
                                            ],
                                          ),
                                        ),
                                      ),
                                    ),
                                  ],
                                ],
                              );
                            },
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  flex: 6,
                  child: catsAsync.when(
                    loading: () =>
                        const Center(child: CircularProgressIndicator()),
                    error: (e, _) => EmptyState(
                      icon: Icons.error_outline,
                      title: 'تعذّر التحميل',
                      message: '$e',
                    ),
                    data: (cats) {
                      if (cats.isEmpty) {
                        return const DesktopPanel(
                          child: Center(
                            child: EmptyState(
                              icon: Icons.category_outlined,
                              title: 'لا توجد بنود مصروفات',
                            ),
                          ),
                        );
                      }
                      return DesktopDataTable(
                        shrinkWrap: false,
                        headerBar: Padding(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 14, vertical: 10),
                          child: Row(
                            children: [
                              Icon(Icons.category_outlined,
                                  size: 17, color: AppColors.primaryOf(context)),
                              const SizedBox(width: 8),
                              Text(
                                'بنود المصروفات المعتمدة (${cats.length})',
                                style: const TextStyle(
                                    fontSize: 13.5,
                                    fontWeight: FontWeight.w800),
                              ),
                            ],
                          ),
                        ),
                        columns: const [
                          DesktopTableColumn(
                            label: 'البند',
                            minWidth: 160,
                            flex: 2,
                          ),
                          DesktopTableColumn(
                            label: 'الميزانية الشهرية',
                            minWidth: 120,
                            flex: 1,
                            alignment: AlignmentDirectional.centerEnd,
                          ),
                          DesktopTableColumn(
                            label: 'إجراءات',
                            minWidth: 90,
                            flex: 1,
                            alignment: AlignmentDirectional.centerEnd,
                          ),
                        ],
                        rows: [
                          for (final cat in cats)
                            DesktopTableRowData(
                              cells: [
                                Text(
                                  cat.name,
                                  style: const TextStyle(
                                      fontSize: 13, fontWeight: FontWeight.w800),
                                ),
                                Text(
                                  cat.monthlyBudget > 0
                                      ? '${Fmt.money(cat.monthlyBudget, defCur.decimal)} ${defCur.symbol}'
                                      : 'غير محدد',
                                  style: desktopTabularStyle(
                                    context,
                                    fontSize: 12.5,
                                    color: cat.monthlyBudget > 0
                                        ? AppColors.textOf(context)
                                        : AppColors.text3Of(context),
                                  ),
                                ),
                                Row(
                                  mainAxisSize: MainAxisSize.min,
                                  mainAxisAlignment: MainAxisAlignment.end,
                                  children: [
                                    IconButton(
                                      tooltip: context.tr('تعديل'),
                                      visualDensity: VisualDensity.compact,
                                      icon: const Icon(Icons.edit_outlined,
                                          size: 17),
                                      onPressed: () =>
                                          _openExpenseCategoryDialog(
                                        context,
                                        ref,
                                        existing: cat,
                                      ),
                                    ),
                                    IconButton(
                                      tooltip: context.tr('حذف'),
                                      visualDensity: VisualDensity.compact,
                                      icon: Icon(
                                        Icons.delete_outline,
                                        size: 17,
                                        color: AppColors.dangerOf(context),
                                      ),
                                      onPressed: () async {
                                        final ok = await confirmDialog(
                                          context,
                                          title: 'حذف البند',
                                          message: 'حذف بند «${cat.name}»؟',
                                          confirmText: 'حذف',
                                          danger: true,
                                        );
                                        if (!ok) return;
                                        try {
                                          await ref
                                              .read(repoProvider)
                                              .deleteExpenseCategory(cat.id!);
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
                      );
                    },
                  ),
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
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            FilledButton.icon(
              onPressed: () => _openQuickExpenseDialog(
                context,
                ref,
                currencies: currencies,
              ),
              icon: const Icon(Icons.add_rounded, size: 18),
              label: Text(context.tr('تسجيل مصروف تشغيلي')),
            ),
            OutlinedButton.icon(
              onPressed: () => _openExpenseCategoryDialog(context, ref),
              icon: const Icon(Icons.category_outlined, size: 18),
              label: Text(context.tr('بند مصروف جديد')),
            ),
          ],
        ),
        const SizedBox(height: 14),
        const SectionTitle('ملخص مصروفات الشهر الحالي'),
        breakdownAsync.when(
          loading: () => const Padding(
            padding: EdgeInsets.all(20),
            child: Center(child: CircularProgressIndicator()),
          ),
          error: (e, _) => Text('تعذّر التحميل: $e'),
          data: (rows) {
            if (rows.isEmpty) {
              return Card(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text(context.tr('لا توجد مصروفات مسجلة خلال الشهر الحالي.')),
                ),
              );
            }
            final totalAll = rows.fold<double>(0, (s, r) => s + r.total);
            return Card(
              child: Padding(
                padding: const EdgeInsets.all(14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(
                          context.tr('إجمالي مصروفات الشهر'),
                          style: const TextStyle(fontWeight: FontWeight.w800),
                        ),
                        Text(
                          '${Fmt.money(totalAll, defCur.decimal)} ${defCur.symbol}',
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w900,
                            color: AppColors.dangerOf(context),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      'مصروفات تشغيلية معتمدة فقط · اضغط على أي بند لعرض تفاصيل العمليات',
                      style: TextStyle(
                        fontSize: 11,
                        color: AppColors.text3Of(context),
                      ),
                    ),
                    const Divider(height: 18),
                    for (final item in rows) ...[
                      Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: InkWell(
                          borderRadius: BorderRadius.circular(10),
                          onTap: () => _showExpenseDetailsSheet(
                            context,
                            ref,
                            label: item.label,
                            categoryId: item.category?.id,
                            onlyGeneral: item.category == null &&
                                item.label == 'مصروفات عامة',
                            defCur: defCur,
                          ),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 4,
                              vertical: 6,
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  mainAxisAlignment:
                                      MainAxisAlignment.spaceBetween,
                                  children: [
                                    Expanded(
                                      child: Row(
                                        children: [
                                          Flexible(
                                            child: Text(
                                              '${item.label} (${item.count})',
                                              style: const TextStyle(
                                                fontWeight: FontWeight.w700,
                                              ),
                                            ),
                                          ),
                                          const SizedBox(width: 4),
                                          Icon(
                                            Icons.chevron_left_rounded,
                                            size: 18,
                                            color: AppColors.text3Of(context),
                                          ),
                                        ],
                                      ),
                                    ),
                                    Text(
                                      '${Fmt.money(item.total, defCur.decimal)} ${defCur.symbol}',
                                      style: const TextStyle(
                                        fontWeight: FontWeight.w800,
                                      ),
                                    ),
                                  ],
                                ),
                            if ((item.category?.monthlyBudget ?? 0) > 0) ...[
                              const SizedBox(height: 4),
                              LinearProgressIndicator(
                                value: (item.total /
                                        item.category!.monthlyBudget)
                                    .clamp(0.0, 1.0),
                                minHeight: 6,
                                borderRadius: BorderRadius.circular(4),
                                color: item.total >
                                        item.category!.monthlyBudget
                                    ? AppColors.dangerOf(context)
                                    : AppColors.primaryOf(context),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                'الميزانية الشهرية: ${Fmt.money(item.category!.monthlyBudget, defCur.decimal)} ${defCur.symbol}',
                                style: TextStyle(
                                  fontSize: 11,
                                  color: AppColors.text3Of(context),
                                ),
                              ),
                            ],
                              ],
                            ),
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            );
          },
        ),
        const SizedBox(height: 14),
        const SectionTitle('بنود المصروفات المعتمدة'),
        catsAsync.when(
          loading: () => const Center(child: CircularProgressIndicator()),
          error: (e, _) => Text('$e'),
          data: (cats) {
            if (cats.isEmpty) {
              return const EmptyState(
                icon: Icons.category_outlined,
                title: 'لا توجد بنود مصروفات',
              );
            }
            return Column(
              children: [
                for (final cat in cats)
                  Card(
                    margin: const EdgeInsets.only(bottom: 8),
                    child: ListTile(
                      leading: CircleAvatar(
                        backgroundColor:
                            AppColors.primaryOf(context).withValues(alpha: 0.1),
                        child: Icon(
                          Icons.label_outline_rounded,
                          color: AppColors.primaryOf(context),
                        ),
                      ),
                      title: Text(
                        cat.name,
                        style: const TextStyle(fontWeight: FontWeight.w700),
                      ),
                      subtitle: cat.monthlyBudget > 0
                          ? Text(
                              'حد شهري: ${Fmt.money(cat.monthlyBudget, defCur.decimal)} ${defCur.symbol}',
                            )
                          : null,
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          IconButton(
                            icon: const Icon(Icons.edit_outlined, size: 20),
                            onPressed: () => _openExpenseCategoryDialog(
                              context,
                              ref,
                              existing: cat,
                            ),
                          ),
                          IconButton(
                            icon: Icon(
                              Icons.delete_outline,
                              size: 20,
                              color: AppColors.dangerOf(context),
                            ),
                            onPressed: () async {
                              final ok = await confirmDialog(
                                context,
                                title: 'حذف البند',
                                message: 'حذف بند «${cat.name}»؟',
                                confirmText: 'حذف',
                                danger: true,
                              );
                              if (!ok) return;
                              try {
                                await ref
                                    .read(repoProvider)
                                    .deleteExpenseCategory(cat.id!);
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
                    ),
                  ),
              ],
            );
          },
        ),
      ],
    );
  }
}

Future<void> _openCashboxDialog(
  BuildContext context,
  WidgetRef ref, {
  Cashbox? existing,
  required List<CurrencyDef> currencies,
}) async {
  final nameCtrl = TextEditingController(text: existing?.name ?? '');
  final openBalCtrl = TextEditingController(
    text: existing != null && existing.openingBalance != 0
        ? '${existing.openingBalance}'
        : '0',
  );
  final notesCtrl = TextEditingController(text: existing?.notes ?? '');
  var kind = existing?.kind ?? CashboxKind.drawer;
  final stNow = ref.read(settingsProvider).valueOrNull ?? const {};
  var cur = existing?.currency ??
      _resolveDefaultCurrencyDef(currencies, stNow).code;
  var isMain = existing?.isMain ?? false;

  await showDialog<void>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setS) => AlertDialog(
        title: Text(existing == null ? 'إضافة صندوق / خزينة' : 'تعديل الصندوق'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: nameCtrl,
                decoration: InputDecoration(labelText: ctx.tr('اسم الصندوق *')),
              ),
              const SizedBox(height: 10),
              DropdownButtonFormField<CashboxKind>(
                initialValue: kind,
                decoration: InputDecoration(labelText: ctx.tr('النوع')),
                items: [
                  for (final k in CashboxKind.values)
                    DropdownMenuItem(value: k, child: Text(k.label)),
                ],
                onChanged: (v) {
                  if (v != null) setS(() => kind = v);
                },
              ),
              const SizedBox(height: 10),
              if (currencies.isNotEmpty)
                DropdownButtonFormField<String>(
                  initialValue: currencies.any((c) => c.code == cur)
                      ? cur
                      : currencies.first.code,
                  decoration: InputDecoration(labelText: ctx.tr('العملة')),
                  items: [
                    for (final c in currencies)
                      DropdownMenuItem(
                        value: c.code,
                        child: Text('${c.name} (${c.symbol})'),
                      ),
                  ],
                  onChanged: (v) {
                    if (v != null) setS(() => cur = v);
                  },
                ),
              const SizedBox(height: 10),
              TextField(
                controller: openBalCtrl,
                keyboardType:
                    const TextInputType.numberWithOptions(decimal: true),
                decoration: InputDecoration(labelText: ctx.tr('الرصيد الافتتاحي')),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: notesCtrl,
                decoration: InputDecoration(labelText: ctx.tr('ملاحظات')),
              ),
              if (existing == null || !existing.isMain)
                CheckboxListTile(
                  value: isMain,
                  contentPadding: EdgeInsets.zero,
                  title: Text(ctx.tr('صندوق / خزينة رئيسية (للمدير فقط)')),
                  onChanged: (v) => setS(() => isMain = v ?? false),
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
                final openBal = Fmt.parseAmount(openBalCtrl.text) ?? 0.0;
                final now = DateTime.now();
                await ref.read(repoProvider).saveCashbox(
                      Cashbox(
                        id: existing?.id,
                        name: nameCtrl.text.trim(),
                        kind: kind,
                        currency: cur,
                        openingBalance: openBal,
                        isMain: existing?.isMain ?? isMain,
                        deviceId: existing?.deviceId ?? '',
                        ownerUserId: existing?.ownerUserId,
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
  openBalCtrl.dispose();
  notesCtrl.dispose();
}

Future<void> _openManualMoveDialog(
  BuildContext context,
  WidgetRef ref,
  Cashbox cb, {
  required String direction,
}) async {
  final amtCtrl = TextEditingController();
  final descCtrl = TextEditingController();
  await showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(
        direction == 'in'
            ? 'تغذية / إيداع في ${cb.name}'
            : 'سحب نقدي من ${cb.name}',
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            controller: amtCtrl,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            decoration: InputDecoration(
              labelText: 'المبلغ (${cb.currency}) *',
            ),
          ),
          const SizedBox(height: 10),
          TextField(
            controller: descCtrl,
            decoration: InputDecoration(labelText: ctx.tr('البيان / السبب')),
          ),
        ],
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
              await ref.read(repoProvider).addManualCashboxMove(
                    cashboxId: cb.id!,
                    direction: direction,
                    amount: amt,
                    description: descCtrl.text.trim(),
                  );
              Sfx.success();
              bump(ref);
              if (ctx.mounted) Navigator.pop(ctx);
            } catch (e) {
              if (ctx.mounted) showSnack(ctx, '$e', error: true);
            }
          },
          child: Text(ctx.tr('تنفيذ')),
        ),
      ],
    ),
  );
  amtCtrl.dispose();
  descCtrl.dispose();
}

Future<void> _openTransferDialog(
  BuildContext context,
  WidgetRef ref, {
  required List<Cashbox> cashboxes,
}) async {
  if (cashboxes.length < 2) return;
  final currencies =
      ref.read(currenciesProvider).valueOrNull ?? kDefaultCurrencies;
  final baseRates = <String, double>{
    for (final c in kDefaultCurrencies) c.code.trim().toUpperCase(): c.rate,
    for (final c in currencies) c.code.trim().toUpperCase(): c.rate,
  };
  int fromId = cashboxes.first.id!;
  int toId = cashboxes[1].id!;
  final amtCtrl = TextEditingController();
  final rateCtrl = TextEditingController(text: '1');
  final notesCtrl = TextEditingController();
  var autoRate = true;

  await showDialog<void>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setS) {
        final fromCb = cashboxes.firstWhere((c) => c.id == fromId);
        final toCb = cashboxes.firstWhere((c) => c.id == toId);
        final diffCur = fromCb.currency.trim().toUpperCase() !=
            toCb.currency.trim().toUpperCase();
        final parsedAmt = Fmt.parseAmount(amtCtrl.text) ?? 0.0;
        final parsedRate = Fmt.parseAmount(rateCtrl.text);
        final destDec = CurrencyMath.decimalsOfCurrency(
          toCb.currency,
          currencies: currencies,
        );
        double? previewDestAmt;
        if (diffCur && parsedAmt > 0) {
          if (autoRate) {
            previewDestAmt = CurrencyMath.convertWithBaseRate(
              parsedAmt,
              fromCurrency: fromCb.currency,
              toCurrency: toCb.currency,
              baseRates: baseRates,
              targetDecimals: destDec,
            );
          } else if (parsedRate != null &&
              parsedRate.isFinite &&
              parsedRate > 0) {
            previewDestAmt = CurrencyMath.convertWithPairRate(
              parsedAmt,
              pairRate: parsedRate,
              targetDecimals: destDec,
            );
          }
        }
        return AlertDialog(
          title: Text(ctx.tr('تحويل مالي بين الصناديق')),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                DropdownButtonFormField<int>(
                  initialValue: fromId,
                  isExpanded: true,
                  decoration: InputDecoration(labelText: ctx.tr('من صندوق')),
                  items: [
                    for (final c in cashboxes)
                      DropdownMenuItem(
                        value: c.id,
                        child: Text('${c.name} (${c.currency})'),
                      ),
                  ],
                  onChanged: (v) {
                    if (v != null) setS(() => fromId = v);
                  },
                ),
                const SizedBox(height: 10),
                DropdownButtonFormField<int>(
                  initialValue: toId,
                  isExpanded: true,
                  decoration: InputDecoration(labelText: ctx.tr('إلى صندوق')),
                  items: [
                    for (final c in cashboxes)
                      DropdownMenuItem(
                        value: c.id,
                        child: Text('${c.name} (${c.currency})'),
                      ),
                  ],
                  onChanged: (v) {
                    if (v != null) setS(() => toId = v);
                  },
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: amtCtrl,
                  keyboardType:
                      const TextInputType.numberWithOptions(decimal: true),
                  decoration: InputDecoration(
                    labelText: 'المبلغ (${fromCb.currency}) *',
                  ),
                  onChanged: (_) => setS(() {}),
                ),
                if (diffCur) ...[
                  const SizedBox(height: 6),
                  SwitchListTile.adaptive(
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    title: Text(
                      context.tr('تحويل تلقائي حسب جدول العملات'),
                      style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700),
                    ),
                    value: autoRate,
                    onChanged: (v) => setS(() => autoRate = v),
                  ),
                  if (!autoRate) ...[
                    const SizedBox(height: 6),
                    TextField(
                      controller: rateCtrl,
                      keyboardType:
                          const TextInputType.numberWithOptions(decimal: true),
                      decoration: InputDecoration(
                        labelText:
                            'سعر التحويل المباشر (${fromCb.currency} ← ${toCb.currency})',
                        helperText: context.tr(
                            'مثال: إدخال 1 يرحّل المبلغ بنسبة 1:1 مباشرة'),
                      ),
                      onChanged: (_) => setS(() {}),
                    ),
                  ],
                  if (previewDestAmt != null) ...[
                    const SizedBox(height: 8),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 8,
                      ),
                      decoration: BoxDecoration(
                        color: AppColors.primarySoftOf(ctx),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Text(
                        'المبلغ المحوّل للصندوق الوجهة: ${Fmt.money(previewDestAmt, destDec)} ${toCb.currency}',
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w800,
                          color: AppColors.primaryOf(ctx),
                        ),
                      ),
                    ),
                  ],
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
                  final useDirect = diffCur && !autoRate;
                  final rateVal = useDirect
                      ? (Fmt.parseAmount(rateCtrl.text) ?? 0.0)
                      : 1.0;
                  if (useDirect && rateVal <= 0) {
                    showSnack(
                      ctx,
                      'أدخل سعر صرف يدوي أكبر من الصفر',
                      error: true,
                    );
                    return;
                  }
                  await ref.read(repoProvider).transferBetweenCashboxes(
                        fromCashboxId: fromId,
                        toCashboxId: toId,
                        amount: amt,
                        rate: rateVal,
                        forceDirectRate: useDirect,
                        notes: notesCtrl.text.trim(),
                      );
                  Sfx.success();
                  bump(ref);
                  if (ctx.mounted) Navigator.pop(ctx);
                } catch (e) {
                  if (ctx.mounted) showSnack(ctx, '$e', error: true);
                }
              },
              child: Text(ctx.tr('ترحيل التحويل')),
            ),
          ],
        );
      },
    ),
  );
  amtCtrl.dispose();
  rateCtrl.dispose();
  notesCtrl.dispose();
}

Future<void> _openMovesSheet(
  BuildContext context,
  WidgetRef ref,
  Cashbox cb,
) async {
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (ctx) => Consumer(
      builder: (ctx, ref, _) {
        final asyncMoves = ref.watch(cashboxMovesProvider(cb.id!));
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
                        'كشف حركات: ${cb.name}',
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w800,
                        ),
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
                child: asyncMoves.when(
                  loading: () =>
                      const Center(child: CircularProgressIndicator()),
                  error: (e, _) => Center(child: Text('$e')),
                  data: (moves) {
                    if (moves.isEmpty) {
                      return const EmptyState(
                        icon: Icons.receipt_long_outlined,
                        title: 'لا توجد حركات على هذا الصندوق',
                      );
                    }
                    final currencies =
                        ref.watch(currenciesProvider).valueOrNull ??
                            kDefaultCurrencies;
                    return ListView.separated(
                      controller: sc,
                      padding: const EdgeInsets.all(12),
                      itemCount: moves.length,
                      separatorBuilder: (_, __) => const Divider(height: 1),
                      itemBuilder: (_, i) {
                        final m = moves[i];
                        final isIn = m.isIn;
                        final dec = CurrencyMath.decimalsOfCurrency(
                          m.currency,
                          currencies: currencies,
                        );
                        return ListTile(
                          leading: CircleAvatar(
                            backgroundColor: (isIn
                                    ? AppColors.greenOf(context)
                                    : AppColors.dangerOf(context))
                                .withValues(alpha: 0.12),
                            child: Icon(
                              isIn
                                  ? Icons.arrow_downward_rounded
                                  : Icons.arrow_upward_rounded,
                              color: isIn
                                  ? AppColors.greenOf(context)
                                  : AppColors.dangerOf(context),
                            ),
                          ),
                          title: Text(
                            m.description.isEmpty ? m.refKind : m.description,
                            style: const TextStyle(fontWeight: FontWeight.w700),
                          ),
                          subtitle: Text(Fmt.dateTime(m.date)),
                          trailing: Text(
                            '${isIn ? '+' : '-'}${Fmt.money(m.amount, dec)} ${m.currency}',
                            style: TextStyle(
                              fontWeight: FontWeight.w800,
                              color: isIn
                                  ? AppColors.greenOf(context)
                                  : AppColors.dangerOf(context),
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

Future<void> _openExpenseCategoryDialog(
  BuildContext context,
  WidgetRef ref, {
  ExpenseCategory? existing,
}) async {
  final nameCtrl = TextEditingController(text: existing?.name ?? '');
  final budgetCtrl = TextEditingController(
    text: existing != null && existing.monthlyBudget > 0
        ? '${existing.monthlyBudget}'
        : '',
  );
  await showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(existing == null ? 'بند مصروف جديد' : 'تعديل بند المصروف'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            controller: nameCtrl,
            decoration: InputDecoration(labelText: ctx.tr('اسم البند *')),
          ),
          const SizedBox(height: 10),
          TextField(
            controller: budgetCtrl,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            decoration: InputDecoration(
              labelText: ctx.tr('الميزانية الشهرية المتوقعة (اختياري)'),
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx),
          child: Text(ctx.tr('إلغاء')),
        ),
        FilledButton(
          onPressed: () async {
            try {
              final budget = Fmt.parseAmount(budgetCtrl.text) ?? 0.0;
              final now = DateTime.now();
              await ref.read(repoProvider).saveExpenseCategory(
                    ExpenseCategory(
                      id: existing?.id,
                      name: nameCtrl.text.trim(),
                      monthlyBudget: budget,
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
  );
  nameCtrl.dispose();
  budgetCtrl.dispose();
}

Future<void> _openQuickExpenseDialog(
  BuildContext context,
  WidgetRef ref, {
  required List<CurrencyDef> currencies,
}) async {
  final repo = ref.read(repoProvider);
  final cats = await repo.expenseCategories();
  final cbs = await repo.cashboxes();
  final st = await repo.settings();
  if (!context.mounted) return;

  final amtCtrl = TextEditingController();
  final descCtrl = TextEditingController();
  int? selectedCatId = cats.isNotEmpty ? cats.first.id : null;
  int? selectedCbId = cbs.isNotEmpty ? cbs.first.id : null;
  final fallbackCur = _resolveDefaultCurrencyDef(currencies, st).code;
  final initCbCur = cbs.isNotEmpty ? cbs.first.currency.trim().toUpperCase() : '';
  var cur = (initCbCur.isNotEmpty &&
          (currencies.isEmpty ||
              currencies.any((c) => c.code.toUpperCase() == initCbCur)))
      ? initCbCur
      : fallbackCur;
  var curEditedManually = false;

  await showDialog<void>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setS) {
        final selectedCb =
            cbs.where((c) => c.id == selectedCbId).firstOrNull;
        final cbCur = selectedCb?.currency.trim().toUpperCase() ?? '';
        final hasCurMismatch =
            cbCur.isNotEmpty && cbCur != cur.trim().toUpperCase();
        return AlertDialog(
          title: Text(ctx.tr('تسجيل مصروف تشغيلي')),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (cats.isNotEmpty)
                  DropdownButtonFormField<int?>(
                    initialValue: selectedCatId,
                    decoration: InputDecoration(labelText: ctx.tr('بند المصروف')),
                    items: [
                      for (final cat in cats)
                        DropdownMenuItem(value: cat.id, child: Text(cat.name)),
                    ],
                    onChanged: (v) => setS(() => selectedCatId = v),
                  ),
                const SizedBox(height: 10),
                if (cbs.isNotEmpty)
                  DropdownButtonFormField<int?>(
                    initialValue: selectedCbId,
                    decoration: InputDecoration(labelText: ctx.tr('الصندوق')),
                    items: [
                      for (final cb in cbs)
                        DropdownMenuItem(
                          value: cb.id,
                          child: Text('${cb.name} (${cb.currency})'),
                        ),
                    ],
                    onChanged: (v) => setS(() {
                      selectedCbId = v;
                      if (!curEditedManually && v != null) {
                        final cbObj = cbs.where((c) => c.id == v).firstOrNull;
                        final nextCur = cbObj?.currency.trim().toUpperCase() ?? '';
                        if (nextCur.isNotEmpty &&
                            (currencies.isEmpty ||
                                currencies.any((c) =>
                                    c.code.toUpperCase() == nextCur))) {
                          cur = nextCur;
                        }
                      }
                    }),
                  ),
                const SizedBox(height: 10),
                TextField(
                  controller: amtCtrl,
                  keyboardType:
                      const TextInputType.numberWithOptions(decimal: true),
                  decoration: InputDecoration(labelText: ctx.tr('المبلغ *')),
                ),
                const SizedBox(height: 10),
                if (currencies.isNotEmpty)
                  DropdownButtonFormField<String>(
                    key: ValueKey('quick_exp_cur_$cur'),
                    initialValue: currencies.any(
                            (c) => c.code.toUpperCase() == cur.toUpperCase())
                        ? currencies
                            .firstWhere(
                                (c) => c.code.toUpperCase() == cur.toUpperCase())
                            .code
                        : currencies.first.code,
                    decoration: InputDecoration(labelText: ctx.tr('العملة')),
                    items: [
                      for (final c in currencies)
                        DropdownMenuItem(value: c.code, child: Text(c.name)),
                    ],
                    onChanged: (v) {
                      if (v != null) {
                        setS(() {
                          cur = v;
                          curEditedManually = true;
                        });
                      }
                    },
                  ),
                if (hasCurMismatch)
                  Container(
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
                            'تنبيه: عملة المصروف (${cur.toUpperCase()}) تختلف عن عملة الصندوق ($cbCur)؛ سيتم خصم المعادل بسعر الصرف.',
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                              color: AppColors.text2Of(ctx),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                const SizedBox(height: 10),
                TextField(
                  controller: descCtrl,
                  decoration: InputDecoration(labelText: ctx.tr('البيان *')),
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
                final catObj = cats
                    .where((c) => c.id == selectedCatId)
                    .firstOrNull;
                final now = DateTime.now();
                await repo.saveTx(
                  Tx(
                    type: OpType.expense,
                    amount: amt,
                    currency: cur,
                    description: descCtrl.text.trim().isEmpty
                        ? (catObj?.name ?? 'مصروف تشغيلي')
                        : descCtrl.text.trim(),
                    category: catObj?.name ?? 'مصروفات',
                    cashboxId: selectedCbId,
                    expenseCategoryId: selectedCatId,
                    date: now,
                    createdAt: now,
                    updatedAt: now,
                  ),
                );
                Sfx.opCreated();
                bump(ref);
                if (ctx.mounted) Navigator.pop(ctx);
              } catch (e) {
                if (ctx.mounted) showSnack(ctx, '$e', error: true);
              }
            },
            child: Text(ctx.tr('حفظ المصروف')),
          ),
        ],
      );
      },
    ),
  );
  amtCtrl.dispose();
  descCtrl.dispose();
}


Future<void> _showExpenseDetailsSheet(
  BuildContext context,
  WidgetRef ref, {
  required String label,
  int? categoryId,
  required bool onlyGeneral,
  required CurrencyDef defCur,
}) async {
  final now = DateTime.now();
  final monthStart = DateTime(now.year, now.month, 1);
  final future = ref.read(repoProvider).expenseBreakdownDetails(
        from: monthStart,
        categoryId: categoryId,
        label: label,
        onlyGeneral: onlyGeneral,
      );

  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (ctx) => DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.65,
      minChildSize: 0.4,
      maxChildSize: 0.92,
      builder: (_, scrollCtrl) => FutureBuilder<List<ExpenseBreakdownDetail>>(
        future: future,
        builder: (ctx, snap) {
          if (snap.connectionState == ConnectionState.waiting) {
            return const Center(child: CircularProgressIndicator());
          }
          if (snap.hasError) {
            return Center(
              child: Padding(
                padding: const EdgeInsets.all(20),
                child: Text('تعذّر تحميل التفاصيل: ${snap.error}'),
              ),
            );
          }
          final items = snap.data ?? const <ExpenseBreakdownDetail>[];
          final total =
              items.fold<double>(0.0, (s, d) => s + d.convertedAmount);
          return Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        'تفاصيل: $label (${items.length})',
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ),
                    Text(
                      '${Fmt.money(total, defCur.decimal)} ${defCur.symbol}',
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w900,
                        color: AppColors.dangerOf(ctx),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                const Divider(height: 1),
                const SizedBox(height: 8),
                if (items.isEmpty)
                  Expanded(
                    child: Center(
                      child: Text(ctx.tr('لا توجد عمليات مصروف مفصّلة لهذا البند.')),
                    ),
                  )
                else
                  Expanded(
                    child: ListView.separated(
                      controller: scrollCtrl,
                      itemCount: items.length,
                      separatorBuilder: (_, __) => const Divider(height: 12),
                      itemBuilder: (_, i) {
                        final d = items[i];
                        final desc =
                            d.description.isNotEmpty ? d.description : 'بدون بيان';
                        final metaParts = <String>[
                          Fmt.dateTime(d.date),
                          '#${d.id}',
                          if (d.reference.isNotEmpty) 'مرجع: ${d.reference}',
                          if (d.cashierName.isNotEmpty) d.cashierName,
                        ];
                        final showOrigCur =
                            d.currency.toUpperCase() != defCur.code.toUpperCase();
                        return Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    desc,
                                    style: const TextStyle(
                                      fontWeight: FontWeight.w700,
                                      fontSize: 13.5,
                                    ),
                                  ),
                                  const SizedBox(height: 3),
                                  Text(
                                    metaParts.join(' · '),
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      color: AppColors.text3Of(ctx),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 10),
                            Column(
                              crossAxisAlignment: CrossAxisAlignment.end,
                              children: [
                                Text(
                                  '${Fmt.money(d.convertedAmount, defCur.decimal)} ${defCur.symbol}',
                                  style: TextStyle(
                                    fontWeight: FontWeight.w800,
                                    color: AppColors.dangerOf(ctx),
                                  ),
                                ),
                                if (showOrigCur)
                                  Text(
                                    '${Fmt.money(d.amount, 2)} ${d.currency}',
                                    style: TextStyle(
                                      fontSize: 11,
                                      color: AppColors.text3Of(ctx),
                                    ),
                                  ),
                              ],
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
