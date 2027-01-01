import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:printing/printing.dart';
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../core/accounting.dart';
import '../core/desktop.dart';
import '../core/format.dart';
import '../core/l10n.dart';
import '../core/models.dart';
import '../core/rbac.dart';
import '../core/self_edit_policy.dart';
import '../core/pdf_fonts.dart';
import '../core/sfx.dart';
import '../core/theme.dart';
import '../core/thermal_invoice_doc.dart';
import '../data/providers.dart';
import '../data/sync/subscription_guard.dart' show Feature, kWatermarkText;
import 'account_form.dart';
import 'desktop_widgets.dart';
import 'purchase_return_dialog.dart';
import 'reminders_screen.dart';
import 'transactions_screen.dart' show showTxDetails;
import 'trial_ui.dart' show featureNeedsStamp;
import 'tx_form.dart';
import 'tx_share.dart';
import 'widgets.dart';

/// كشف حساب: الرصيد والسجل الزمني وأدوات التواصل وإجراءات العمليات المباشرة.
class AccountDetailScreen extends ConsumerStatefulWidget {
  final int accountId;
  const AccountDetailScreen({super.key, required this.accountId});

  @override
  ConsumerState<AccountDetailScreen> createState() =>
      _AccountDetailScreenState();
}

class _AccountDetailScreenState extends ConsumerState<AccountDetailScreen> {
  int get accountId => widget.accountId;

  /// فلتر كبسولة العملة: null = عرض كل العملات.
  String? _capsuleCur;
  DateTimeRange? _dateRange;
  bool _creditBusy = false;
  Account? _latestAccount;
  List<Tx>? _latestTxs;
  Map<int, String> _txItemsById = const {};

  @override
  void initState() {
    super.initState();
    _loadAccountData();
  }

  Future<void> _loadAccountData() async {
    final repo = ref.read(repoProvider);
    final acc = await repo.account(accountId);
    final list = await repo.transactions(accountId: accountId);
    final txIds = list.map((t) => t.id).whereType<int>().toList();
    final itemsMap = txIds.isEmpty
        ? const <int, String>{}
        : await repo.batchTxItemsSummary(txIds, maxItems: 4, withQty: true);
    if (mounted) {
      setState(() {
        _latestAccount = acc;
        _latestTxs = list;
        _txItemsById = itemsMap;
      });
    }
  }

  Future<void> _refreshAccountData() async {
    await _loadAccountData();
    if (mounted) {
      bump(ref);
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<int>(refreshProvider, (_, __) {
      _loadAccountData();
    });
    final curs =
        ref.watch(currenciesProvider).valueOrNull ?? kDefaultCurrencies;
    final hidden = ref.watch(hideBalancesProvider);
    final me = ref.watch(currentUserProvider).valueOrNull;
    final devRole = ref.watch(deviceRoleProvider).valueOrNull?.role;
    final wsMode =
        ref.watch(workspaceModeProvider).valueOrNull ?? 'standalone';
    final isOwner = ref.watch(isOwnerProvider).valueOrNull ?? false;
    final restrictedMember = isRestrictedWorkspaceMember(
      workspaceMode: wsMode,
      isOwner: isOwner,
      user: me,
      deviceRole: devRole,
    );
    final canEdit = !restrictedMember && (isOwner || me == null || me.can('edit_tx'));
    final selfEditGraceMin =
        ref.watch(memberSelfEditGraceMinutesProvider).valueOrNull ??
            kDefaultMemberSelfEditGraceMinutes;
    final currentUserId = me?.id;
    final canDelete = !restrictedMember && (isOwner || (me?.can('delete_tx') ?? true));
    final cachedAccount = _latestAccount ??
        ref
            .watch(allAccountsProvider)
            .valueOrNull
            ?.where((x) => x.id == accountId)
            .firstOrNull;

    return FutureBuilder<Account?>(
      initialData: cachedAccount,
      future: ref.read(repoProvider).account(accountId),
      builder: (context, snap) {
        final a = _latestAccount ?? snap.data ?? cachedAccount;
        if (a == null) {
          return Scaffold(
            appBar: AppBar(),
            body: EmptyState(
              icon: Icons.person_off_outlined,
              title: context.tr('الحساب غير موجود'),
            ),
          );
        }
        final allTxs = _latestTxs ??
            ref.read(accountTxProvider(accountId)).valueOrNull ??
            [];

        String? effectiveTxCur(Tx t) {
          final raw = t.currency.trim();
          final rawUp = raw.toUpperCase();
          final accCurUp = a.currency.trim().toUpperCase();
          final sameCur = rawUp.isEmpty || accCurUp.isEmpty || rawUp == accCurUp;
          if (t.type != OpType.transfer) {
            return sameCur ? a.currency : (raw.isEmpty ? a.currency : raw);
          }
          if (t.fromId == accountId && t.toId != accountId) {
            return sameCur ? a.currency : (raw.isEmpty ? a.currency : raw);
          }
          if (t.toId == accountId) {
            if (sameCur) return a.currency;
            return t.rate > 0 ? a.currency : null;
          }
          return sameCur ? a.currency : (raw.isEmpty ? a.currency : raw);
        }

        final balByCur = <String, double>{a.currency: a.openingBalance};
        for (final t in allTxs) {
          final cur = effectiveTxCur(t);
          if (cur == null) continue;
          final e = t.effectOn(accountId);
          if (e == null) continue;
          balByCur[cur] = (balByCur[cur] ?? 0.0) + e;
        }
        final curCodes = balByCur.keys.toList()
          ..sort((x, y) {
            if (x == a.currency) return -1;
            if (y == a.currency) return 1;
            return x.compareTo(y);
          });
        CurrencyDef defOf(String code) => curs.firstWhere(
              (x) => x.code == code,
              orElse: () => kDefaultCurrencies.first,
            );
        if (_capsuleCur != null && !balByCur.containsKey(_capsuleCur)) {
          _capsuleCur = null;
        }
        final activeCur = _capsuleCur ?? a.currency;
        final c = defOf(activeCur);
        final curFilteredTxs = _capsuleCur == null
            ? allTxs
            : allTxs
                .where((t) => effectiveTxCur(t) == _capsuleCur)
                .toList();
        final range = _dateRange;
        final txs = range == null
            ? curFilteredTxs
            : curFilteredTxs.where((t) {
                final start = DateTime(
                  range.start.year,
                  range.start.month,
                  range.start.day,
                );
                final end = DateTime(
                  range.end.year,
                  range.end.month,
                  range.end.day,
                  23,
                  59,
                  59,
                  999,
                );
                return !t.date.isBefore(start) && !t.date.isAfter(end);
              }).toList();
        final balance = balByCur[activeCur] ?? 0.0;

        var totalDebit = 0.0;
        var totalCredit = 0.0;
        var totalSales = 0.0;
        var hasSalesReturns = false;
        for (final t in txs) {
          final tCur = effectiveTxCur(t);
          if (tCur == null || tCur.toUpperCase() != activeCur.toUpperCase()) {
            continue;
          }
          final isNonSales = t.docKind == 'purchase_return' ||
              t.docKind == 'purchase' ||
              t.docKind == 'purchase_payment' ||
              t.docKind == 'sale_payment' ||
              t.accountKind == AccountKind.supplier ||
              a.kind == AccountKind.supplier;
          final isRet = !isNonSales &&
              (t.docKind == 'sale_return' ||
                  t.description.trim().startsWith('مرتجع ') ||
                  t.category == 'مرتجع مبيعات' ||
                  t.notes.contains('[ORIG_TX:') ||
                  (t.originalTxId != null &&
                      t.originalTxId!.trim().isNotEmpty));
          final isSale = !isNonSales &&
              !isRet &&
              (t.type == OpType.revenue ||
                  (t.type == OpType.debit &&
                      t.accountKind != AccountKind.supplier));
          if (isSale) {
            totalSales += t.amount;
          } else if (isRet) {
            hasSalesReturns = true;
            totalSales -= t.amount;
          }
          final e = t.effectOn(accountId);
          if (e == null) continue;
          if (e > 0) {
            totalDebit += e;
          } else if (e < 0) {
            totalCredit += e.abs();
          }
        }
        if (range == null && activeCur == a.currency && a.openingBalance != 0) {
          if (a.openingBalance > 0) {
            totalDebit += a.openingBalance;
          } else {
            totalCredit += a.openingBalance.abs();
          }
        }
        totalSales = totalSales.clamp(0.0, double.infinity);

        // حساب الرصيد التراكمي (Running Balance) لكل عملية بالترتيب الزمني من الأقدم للأحدث
        final runningBalByCur = <String, double>{
          a.currency: a.openingBalance,
        };
        final txRunningBalance = <Tx, double>{};
        for (final t in allTxs.reversed) {
          final cur = effectiveTxCur(t);
          if (cur == null) continue;
          final prev = runningBalByCur[cur] ??
              (cur == a.currency ? a.openingBalance : 0.0);
          final eff = t.effectOn(accountId) ?? 0.0;
          final next = Fmt.roundMoney(prev + eff, defOf(cur).decimal);
          runningBalByCur[cur] = next;
          txRunningBalance[t] = next;
        }

        return Scaffold(
          appBar: AppBar(
            toolbarHeight: 54,
            title: Padding(
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: Text(
                a.name,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(height: 1.3),
              ),
            ),
            actions: [
              IconButton(
                tooltip: context.tr('عملية جديدة'),
                icon: const Icon(Icons.add_rounded),
                onPressed: () async {
                  await openTxForm(context, ref, presetAccountId: accountId);
                  _refreshAccountData();
                },
              ),
              PopupMenuButton<String>(
                tooltip: context.tr('خيارات الحساب وكشف الحساب'),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                ),
                onSelected: (v) => _action(
                  context,
                  ref,
                  account: a,
                  action: v,
                  txs: txs,
                  txRunningBalance: txRunningBalance,
                  currency: c,
                  balance: balance,
                  totalDebit: totalDebit,
                  totalCredit: totalCredit,
                  isOwner: isOwner,
                ),
                itemBuilder: (menuCtx) => [
                  if (a.kind == AccountKind.supplier)
                    PopupMenuItem(
                      value: 'purchase_return',
                      child: Row(
                        children: [
                          const Icon(Icons.assignment_return_outlined, size: 19),
                          const SizedBox(width: 10),
                          Text(context.tr('مرتجع مشتريات للمورد')),
                        ],
                      ),
                    ),
                  PopupMenuItem(
                    value: 'reminders',
                    child: Row(
                      children: [
                        const Icon(Icons.notifications_active_outlined, size: 19),
                        const SizedBox(width: 10),
                        Text(context.tr('تنبيهات وتذكيرات الحساب')),
                      ],
                    ),
                  ),
                  if (balance > 0.005)
                    PopupMenuItem(
                      value: 'debt_reminder',
                      child: Row(
                        children: [
                          const Icon(Icons.mark_chat_unread_outlined, size: 19),
                          const SizedBox(width: 10),
                          Text(context.tr('تذكير بالسداد')),
                        ],
                      ),
                    ),
                  PopupMenuItem(
                    value: 'share',
                    child: Row(
                      children: [
                        const Icon(Icons.share_outlined, size: 19),
                        const SizedBox(width: 10),
                        Text(context.tr('مشاركة كشف الحساب (PDF / واتساب)')),
                      ],
                    ),
                  ),
                  if (a.contactNumber.isNotEmpty)
                    PopupMenuItem(
                      value: 'whatsapp',
                      child: Row(
                        children: [
                          Icon(
                            Icons.chat_outlined,
                            size: 19,
                            color: AppColors.greenOf(menuCtx),
                          ),
                          const SizedBox(width: 10),
                          Text(context.tr('تواصل عبر واتساب')),
                        ],
                      ),
                    ),
                  if (a.contactNumber.isNotEmpty)
                    PopupMenuItem(
                      value: 'call',
                      child: Row(
                        children: [
                          Icon(
                            Icons.call_outlined,
                            size: 19,
                            color: AppColors.primaryOf(menuCtx),
                          ),
                          const SizedBox(width: 10),
                          Text(context.tr('اتصال هاتفي')),
                        ],
                      ),
                    ),
                  PopupMenuItem(
                    value: 'print_save',
                    child: Row(
                      children: [
                        const Icon(Icons.print_outlined, size: 19),
                        const SizedBox(width: 10),
                        Text(context.tr('الطباعة والمعاينة وحفظ PDF')),
                      ],
                    ),
                  ),
                  PopupMenuItem(
                    value: 'filter_date',
                    child: Row(
                      children: [
                        const Icon(Icons.date_range_outlined, size: 19),
                        const SizedBox(width: 10),
                        Text(
                          _dateRange == null
                              ? 'تصفية الفترة الزمنية'
                              : 'تغيير أو مسح تصفية الفترة',
                        ),
                      ],
                    ),
                  ),
                  if (canEdit)
                    PopupMenuItem(
                      value: 'edit',
                      child: Row(
                        children: [
                          const Icon(Icons.edit_outlined, size: 19),
                          const SizedBox(width: 10),
                          Text(context.tr('تعديل بيانات الحساب')),
                        ],
                      ),
                    ),
                  if (isOwner && a.kind != AccountKind.supplier)
                    PopupMenuItem(
                      value: 'suspend_toggle',
                      child: Row(
                        children: [
                          Icon(
                            a.isSuspended
                                ? Icons.lock_open_rounded
                                : Icons.block_rounded,
                            size: 19,
                            color: a.isSuspended
                                ? AppColors.greenOf(menuCtx)
                                : AppColors.dangerOf(menuCtx),
                          ),
                          const SizedBox(width: 10),
                          Text(
                            a.isSuspended
                                ? 'إعادة تفعيل البيع الآجل'
                                : 'إيقاف البيع الآجل مؤقتاً',
                          ),
                        ],
                      ),
                    ),
                  if (!isOwner &&
                      a.isSuspended &&
                      a.kind != AccountKind.supplier)
                    PopupMenuItem(
                      value: 'request_reactivate',
                      child: Row(
                        children: [
                          const Icon(Icons.mark_email_read_outlined, size: 19),
                          const SizedBox(width: 10),
                          Text(context.tr('طلب تفعيل البيع الآجل')),
                        ],
                      ),
                    ),
                  if (canDelete) const PopupMenuDivider(),
                  if (canDelete)
                    PopupMenuItem(
                      value: 'delete',
                      child: Row(
                        children: [
                          Icon(
                            Icons.delete_forever_outlined,
                            size: 19,
                            color: AppColors.dangerOf(menuCtx),
                          ),
                          const SizedBox(width: 10),
                          Text(
                            context.tr('حذف نهائي'),
                            style: TextStyle(
                              color: AppColors.dangerOf(menuCtx),
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            ],
          ),
          body: SafeArea(
            top: true,
            bottom: false,
            child: isDesktopLayout(context)
                ? _buildDesktopAccountDetail(
                    context,
                    ref,
                    account: a,
                    curCodes: curCodes,
                    balByCur: balByCur,
                    defOf: defOf,
                    activeCur: activeCur,
                    currency: c,
                    balance: balance,
                    totalDebit: totalDebit,
                    totalCredit: totalCredit,
                    totalSales: totalSales,
                    hasSalesReturns: hasSalesReturns,
                    txs: txs,
                    txRunningBalance: txRunningBalance,
                    hidden: hidden,
                    isOwner: isOwner,
                    canEdit: canEdit,
                    canDelete: canDelete,
                    currentUserId: currentUserId,
                    selfEditGraceMin: selfEditGraceMin,
                  )
                : ListView(
                    padding: const EdgeInsets.fromLTRB(10, 8, 10, 84),
                    children: [
                      if (a.isSuspended && a.kind != AccountKind.supplier) ...[
                        _buildCreditSuspendedCard(
                          context,
                          ref,
                          a,
                          isOwner: isOwner,
                        ),
                        const SizedBox(height: 8),
                      ],
                      Card(
                        margin: EdgeInsets.zero,
                        clipBehavior: Clip.none,
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (curCodes.length > 1) ...[
                                SizedBox(
                                  height: 34,
                                  child: ListView(
                                    scrollDirection: Axis.horizontal,
                                    children: [
                                      for (final code in curCodes)
                                        Padding(
                                          padding:
                                              const EdgeInsetsDirectional.only(
                                                  end: 6),
                                          child: _CurrencyCapsule(
                                            code: code,
                                            def: defOf(code),
                                            balance: balByCur[code] ?? 0.0,
                                            hidden: hidden,
                                            selected: _capsuleCur == code,
                                            onTap: () => setState(() =>
                                                _capsuleCur =
                                                    _capsuleCur == code
                                                        ? null
                                                        : code),
                                          ),
                                        ),
                                    ],
                                  ),
                                ),
                                const SizedBox(height: 6),
                              ],
                              Row(
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: [
                                  Text(
                                    _capsuleCur == null
                                        ? '${context.tr('الرصيد الحالي')}: '
                                        : '${context.tr('الرصيد الحالي')} (${context.tr(c.name)}): ',
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w700,
                                      color: Theme.of(context).hintColor,
                                    ),
                                  ),
                                  Flexible(
                                    child: BalanceText(
                                      value: balance,
                                      currency: c,
                                      hidden: hidden,
                                      size: 20,
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 8),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 6,
                                  vertical: 6,
                                ),
                                decoration: BoxDecoration(
                                  color: AppColors.surface2Of(context),
                                  borderRadius: BorderRadius.circular(10),
                                ),
                                child: Row(
                                  children: [
                                    if (a.kind == AccountKind.customer) ...[
                                      Expanded(
                                        child: _MiniStat(
                                          label: context.tr(
                                            hasSalesReturns
                                                ? 'صافي المبيعات'
                                                : 'إجمالي المبيعات',
                                          ),
                                          value: hidden
                                              ? '••••'
                                              : Fmt.money(
                                                  totalSales, c.decimal),
                                          color: AppColors.textOf(context),
                                          labelColor:
                                              Theme.of(context).hintColor,
                                        ),
                                      ),
                                      Container(
                                        width: 1,
                                        height: 26,
                                        color: Theme.of(context).dividerColor,
                                      ),
                                    ],
                                    Expanded(
                                      child: _MiniStat(
                                        label: context.tr('إجمالي عليه'),
                                        value: hidden
                                            ? '••••'
                                            : Fmt.money(totalDebit, c.decimal),
                                        color: AppColors.textOf(context),
                                        labelColor: const Color(0xFFEF4444),
                                      ),
                                    ),
                                    Container(
                                      width: 1,
                                      height: 26,
                                      color: Theme.of(context).dividerColor,
                                    ),
                                    Expanded(
                                      child: _MiniStat(
                                        label: context.tr('إجمالي له'),
                                        value: hidden
                                            ? '••••'
                                            : Fmt.money(totalCredit, c.decimal),
                                        color: AppColors.textOf(context),
                                        labelColor: const Color(0xFF10B981),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      if (a.address.isNotEmpty || a.notes.isNotEmpty) ...[
                        const SizedBox(height: 6),
                        Card(
                          margin: EdgeInsets.zero,
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 8,
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                if (a.address.isNotEmpty)
                                  _InfoRow(
                                      icon: Icons.place_outlined,
                                      text: a.address),
                                if (a.notes.isNotEmpty)
                                  _InfoRow(icon: Icons.notes, text: a.notes),
                              ],
                            ),
                          ),
                        ),
                      ],
                      if (_dateRange != null) ...[
                        const SizedBox(height: 8),
                        Card(
                          margin: EdgeInsets.zero,
                          color: AppColors.infoSoftOf(context),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 6,
                            ),
                            child: Row(
                              children: [
                                Icon(
                                  Icons.date_range_rounded,
                                  size: 16,
                                  color: AppColors.infoOf(context),
                                ),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Text(
                                    'الفترة: ${Fmt.date(_dateRange!.start)} ← ${Fmt.date(_dateRange!.end)}',
                                    style: TextStyle(
                                      fontSize: 12.5,
                                      fontWeight: FontWeight.w700,
                                      color: AppColors.infoOf(context),
                                    ),
                                  ),
                                ),
                                TextButton(
                                  onPressed: () =>
                                      setState(() => _dateRange = null),
                                  child: Text(context.tr('إظهار الكل')),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ],
                      const SizedBox(height: 8),
                      if (txs.isEmpty)
                        Card(
                          child: Padding(
                            padding: const EdgeInsets.symmetric(vertical: 28),
                            child: EmptyState(
                              icon: Icons.receipt_long_outlined,
                              title: context.tr('لا عمليات على هذا الحساب'),
                            ),
                          ),
                        )
                      else
                        Directionality(
                          textDirection: context.l10n.textDirection,
                          child: Card(
                            margin: EdgeInsets.zero,
                            clipBehavior: Clip.antiAlias,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(12),
                              side: BorderSide(
                                color: AppColors.borderOf(context),
                              ),
                            ),
                            child: Column(
                              children: [
                                const _StatementTableHeader(),
                                const Divider(height: 1, thickness: 1),
                                for (var i = 0; i < txs.length; i++) ...[
                                  if (i > 0)
                                    Divider(
                                      height: 1,
                                      thickness: 0.7,
                                      color: AppColors.borderOf(context),
                                    ),
                                  _TxTile(
                                    tx: txs[i],
                                    account: a,
                                    accountId: accountId,
                                    currency: defOf(
                                      effectiveTxCur(txs[i]) ?? txs[i].currency,
                                    ),
                                    runningBalance:
                                        txRunningBalance[txs[i]] ?? 0.0,
                                    itemsSummary: txs[i].id != null
                                        ? (_txItemsById[txs[i].id!] ?? '')
                                        : '',
                                    hidden: hidden,
                                    canEdit: canEdit ||
                                        (currentUserId != null &&
                                            txs[i].createdByUserId ==
                                                currentUserId &&
                                            selfEditGraceMin > 0 &&
                                            !kSelfEditBlockedDocKinds.contains(
                                                txs[i]
                                                    .docKind
                                                    .trim()
                                                    .toLowerCase()) &&
                                            (txs[i].originalTxId ?? '')
                                                .trim()
                                                .isEmpty),
                                    canDelete: canDelete,
                                    onChanged: _refreshAccountData,
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ),
                    ],
                  ),
          ),
        );
      },
    );
  }

  Widget _buildDesktopAccountDetail(
    BuildContext context,
    WidgetRef ref, {
    required Account account,
    required List<String> curCodes,
    required Map<String, double> balByCur,
    required CurrencyDef Function(String) defOf,
    required String activeCur,
    required CurrencyDef currency,
    required double balance,
    required double totalDebit,
    required double totalCredit,
    required double totalSales,
    required bool hasSalesReturns,
    required List<Tx> txs,
    required Map<Tx, double> txRunningBalance,
    required bool hidden,
    required bool isOwner,
    required bool canEdit,
    required bool canDelete,
    required int? currentUserId,
    required int selfEditGraceMin,
  }) {
    const debtRed = Color(0xFFEF4444);
    const creditGreen = Color(0xFF10B981);
    final balRounded = Fmt.roundMoney(balance, currency.decimal);
    final isDebt = balRounded > 0;
    final isCredit = balRounded < 0;
    final balColor = isDebt
        ? debtRed
        : (isCredit ? creditGreen : AppColors.primaryOf(context));
    final balStatus = isDebt
        ? context.tr('عليه')
        : (isCredit ? context.tr('له') : context.tr('مسدد'));

    void runAction(String act) => _action(
          context,
          ref,
          account: account,
          action: act,
          txs: txs,
          txRunningBalance: txRunningBalance,
          currency: currency,
          balance: balance,
          totalDebit: totalDebit,
          totalCredit: totalCredit,
          isOwner: isOwner,
        );

    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 1320),
        child: ListView(
          padding: const EdgeInsets.fromLTRB(20, 14, 20, 32),
          children: [
            DesktopPageHeader(
              icon: Icons.person_rounded,
              title: account.name,
              subtitle: [
                context.tr(account.kind.label),
                if (account.category.trim().isNotEmpty) account.category.trim(),
                if (account.phone.trim().isNotEmpty) account.phone.trim(),
              ].join(' • '),
              countLabel: '${txs.length} عملية',
              actions: [
                OutlinedButton.icon(
                  onPressed: () => runAction('filter_date'),
                  icon: const Icon(Icons.date_range_rounded, size: 16),
                  label: Text(
                    _dateRange == null
                        ? context.tr('تصفية الفترة')
                        : '${Fmt.date(_dateRange!.start)} ← ${Fmt.date(_dateRange!.end)}',
                  ),
                ),
                OutlinedButton.icon(
                  onPressed: () => runAction('print_save'),
                  icon: const Icon(Icons.print_outlined, size: 16),
                  label: Text(context.tr('طباعة PDF')),
                ),
                OutlinedButton.icon(
                  onPressed: () => runAction('share'),
                  icon: const Icon(Icons.share_outlined, size: 16),
                  label: Text(context.tr('مشاركة')),
                ),
                if (account.contactNumber.isNotEmpty)
                  OutlinedButton.icon(
                    onPressed: () => runAction('whatsapp'),
                    icon: Icon(Icons.chat_outlined,
                        size: 16, color: AppColors.greenOf(context)),
                    label: Text(context.tr('واتساب')),
                  ),
                FilledButton.icon(
                  onPressed: () async {
                    await openTxForm(context, ref, presetAccountId: accountId);
                    _refreshAccountData();
                  },
                  icon: const Icon(Icons.add_rounded, size: 17),
                  label: Text(context.tr('عملية جديدة')),
                ),
              ],
            ),
            if (account.isSuspended && account.kind != AccountKind.supplier) ...[
              _buildCreditSuspendedCard(context, ref, account,
                  isOwner: isOwner),
              const SizedBox(height: 12),
            ],
            if (curCodes.length > 1) ...[
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  for (final code in curCodes)
                    _CurrencyCapsule(
                      code: code,
                      def: defOf(code),
                      balance: balByCur[code] ?? 0.0,
                      hidden: hidden,
                      selected: _capsuleCur == code,
                      onTap: () => setState(() =>
                          _capsuleCur = _capsuleCur == code ? null : code),
                    ),
                ],
              ),
              const SizedBox(height: 12),
            ],
            LayoutBuilder(
              builder: (ctx, box) {
                final cards = [
                  DesktopHeroStatCard(
                    title: '${context.tr('الرصيد الحالي')} ($balStatus)',
                    value: hidden
                        ? '••••••'
                        : '${Fmt.money(balance.abs(), currency.decimal)} ${currency.symbol}',
                    currencyLabel: context.tr(currency.name),
                    icon: Icons.account_balance_wallet_rounded,
                    color: balColor,
                  ),
                  DesktopHeroStatCard(
                    title: context.tr('إجمالي عليه'),
                    value: hidden
                        ? '••••••'
                        : '${Fmt.money(totalDebit, currency.decimal)} ${currency.symbol}',
                    caption: context.tr('مدين'),
                    icon: Icons.arrow_upward_rounded,
                    color: debtRed,
                  ),
                  DesktopHeroStatCard(
                    title: context.tr('إجمالي له'),
                    value: hidden
                        ? '••••••'
                        : '${Fmt.money(totalCredit, currency.decimal)} ${currency.symbol}',
                    caption: context.tr('دائن / مدفوع'),
                    icon: Icons.arrow_downward_rounded,
                    color: creditGreen,
                  ),
                  if (account.kind == AccountKind.customer)
                    DesktopHeroStatCard(
                      title: context.tr(
                        hasSalesReturns ? 'صافي المبيعات' : 'إجمالي المبيعات',
                      ),
                      value: hidden
                          ? '••••••'
                          : '${Fmt.money(totalSales, currency.decimal)} ${currency.symbol}',
                      icon: Icons.shopping_bag_outlined,
                      color: AppColors.primaryOf(context),
                    ),
                ];
                if (box.maxWidth >= 880) {
                  return Row(
                    children: [
                      for (var i = 0; i < cards.length; i++) ...[
                        if (i > 0) const SizedBox(width: 12),
                        Expanded(child: cards[i]),
                      ],
                    ],
                  );
                }
                return Wrap(
                  spacing: 12,
                  runSpacing: 10,
                  children: [
                    for (final card in cards)
                      SizedBox(
                        width: (box.maxWidth - 12) / 2,
                        child: card,
                      ),
                  ],
                );
              },
            ),
            if (account.address.isNotEmpty ||
                account.notes.isNotEmpty ||
                _dateRange != null) ...[
              const SizedBox(height: 12),
              DesktopPanel(
                padding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                child: Wrap(
                  spacing: 16,
                  runSpacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    if (account.address.isNotEmpty)
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.place_outlined,
                              size: 16, color: AppColors.text3Of(context)),
                          const SizedBox(width: 6),
                          Text(account.address,
                              style: const TextStyle(fontSize: 12.5)),
                        ],
                      ),
                    if (account.notes.isNotEmpty)
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.notes,
                              size: 16, color: AppColors.text3Of(context)),
                          const SizedBox(width: 6),
                          Text(account.notes,
                              style: const TextStyle(fontSize: 12.5)),
                        ],
                      ),
                    if (_dateRange != null)
                      DesktopStatusBadge(
                        label:
                            'الفترة: ${Fmt.date(_dateRange!.start)} ← ${Fmt.date(_dateRange!.end)}',
                        icon: Icons.date_range_rounded,
                        color: AppColors.infoOf(context),
                      ),
                    if (_dateRange != null)
                      TextButton(
                        onPressed: () => setState(() => _dateRange = null),
                        child: Text(context.tr('إلغاء تصفية الفترة')),
                      ),
                  ],
                ),
              ),
            ],
            const SizedBox(height: 14),
            DesktopDataTable(
              horizontalPadding: 14,
              rowMinHeight: 48,
              columns: const [
                DesktopTableColumn(
                  label: 'التاريخ والوقت',
                  minWidth: 128,
                  flex: 2,
                  alignment: AlignmentDirectional.centerStart,
                ),
                DesktopTableColumn(
                  label: 'النوع',
                  minWidth: 100,
                  flex: 2,
                  alignment: Alignment.center,
                ),
                DesktopTableColumn(
                  label: 'البيان والأصناف',
                  minWidth: 190,
                  flex: 4,
                  alignment: AlignmentDirectional.centerStart,
                ),
                DesktopTableColumn(
                  label: 'المبلغ',
                  minWidth: 118,
                  flex: 2,
                  alignment: AlignmentDirectional.centerEnd,
                ),
                DesktopTableColumn(
                  label: 'الرصيد التراكمي',
                  minWidth: 128,
                  flex: 2,
                  alignment: AlignmentDirectional.centerEnd,
                ),
                DesktopTableColumn(
                  label: 'إجراءات',
                  minWidth: 112,
                  flex: 2,
                  alignment: Alignment.center,
                ),
              ],
              rows: [
                for (final t in txs)
                  () {
                    final effCurCode = (t.type == OpType.transfer &&
                            t.toId == accountId &&
                            t.currency.trim().toUpperCase() !=
                                account.currency.trim().toUpperCase() &&
                            t.rate > 0)
                        ? account.currency
                        : t.currency;
                    final txCur = defOf(effCurCode);
                    final isCashSale = t.type == OpType.revenue;
                    final eff = t.effectOn(accountId) ?? 0;
                    final isDebitOp = !isCashSale && eff > 0;
                    final isCreditOp = isCashSale || eff < 0;
                    final amtVal = isCashSale ? t.amount : eff.abs();
                    final runBal = txRunningBalance[t] ?? 0.0;
                    final itemsSummary = t.id != null
                        ? (_txItemsById[t.id!] ?? '')
                        : '';
                    final formattedDesc = _formatStatementDesc(t, itemsSummary);
                    final desc = formattedDesc.isNotEmpty
                        ? formattedDesc
                        : (isCashSale
                            ? context.tr('فاتورة نقدية مدفوعة')
                            : context.tr(t.type.label));
                    final amtColor = isDebitOp
                        ? debtRed
                        : (isCreditOp ? creditGreen : AppColors.textOf(context));
                    final runColor = runBal > 0.0001
                        ? debtRed
                        : (runBal < -0.0001
                            ? creditGreen
                            : AppColors.text2Of(context));

                    void openMenu() {
                      _TxTile(
                        tx: t,
                        account: account,
                        accountId: accountId,
                        currency: txCur,
                        runningBalance: runBal,
                        itemsSummary: itemsSummary,
                        hidden: hidden,
                        canEdit: canEdit ||
                            (currentUserId != null &&
                                t.createdByUserId == currentUserId &&
                                selfEditGraceMin > 0 &&
                                !kSelfEditBlockedDocKinds.contains(
                                    t.docKind.trim().toLowerCase()) &&
                                (t.originalTxId ?? '').trim().isEmpty),
                        canDelete: canDelete,
                        onChanged: _refreshAccountData,
                      )._openActionsMenu(context, ref);
                    }

                    return DesktopTableRowData(
                      onTap: openMenu,
                      cells: [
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
                          label: isCashSale
                              ? context.tr('فاتورة نقدية')
                              : context.tr(t.type.label),
                          color: amtColor,
                        ),
                        Text(
                          desc,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            color: AppColors.textOf(context),
                          ),
                        ),
                        Text(
                          hidden
                              ? '••••'
                              : '${Fmt.money(amtVal, txCur.decimal)} ${txCur.symbol}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: desktopTabularStyle(
                            context,
                            fontSize: 13,
                            fontWeight: FontWeight.w900,
                            color: amtColor,
                          ),
                        ),
                        Text(
                          hidden
                              ? '••••'
                              : '${Fmt.money(runBal.abs(), txCur.decimal)} ${runBal > 0.0001 ? context.tr('عليه') : (runBal < -0.0001 ? context.tr('له') : '')}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: desktopTabularStyle(
                            context,
                            fontSize: 13,
                            fontWeight: FontWeight.w900,
                            color: runColor,
                          ),
                        ),
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            IconButton(
                              visualDensity: VisualDensity.compact,
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints(
                                  minWidth: 28, minHeight: 28),
                              tooltip: context.tr('عرض'),
                              onPressed: () async {
                                await showTxDetails(
                                  context,
                                  ref,
                                  tx: t,
                                  account: account,
                                );
                                await _refreshAccountData();
                              },
                              icon: Icon(Icons.visibility_outlined,
                                  size: 16, color: AppColors.infoOf(context)),
                            ),
                            if (canEdit ||
                                (currentUserId != null &&
                                    t.createdByUserId == currentUserId &&
                                    selfEditGraceMin > 0 &&
                                    !kSelfEditBlockedDocKinds.contains(
                                        t.docKind.trim().toLowerCase()) &&
                                    (t.originalTxId ?? '').trim().isEmpty))
                              IconButton(
                                visualDensity: VisualDensity.compact,
                                padding: EdgeInsets.zero,
                                constraints: const BoxConstraints(
                                    minWidth: 28, minHeight: 28),
                                tooltip: context.tr('تعديل'),
                                onPressed: () async {
                                  await openTxForm(context, ref, existing: t);
                                  await _refreshAccountData();
                                },
                                icon: Icon(Icons.edit_outlined,
                                    size: 16,
                                    color: AppColors.primaryOf(context)),
                              ),
                            IconButton(
                              visualDensity: VisualDensity.compact,
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints(
                                  minWidth: 28, minHeight: 28),
                              tooltip: context.tr('خيارات'),
                              onPressed: openMenu,
                              icon: const Icon(Icons.more_horiz_rounded,
                                  size: 17),
                            ),
                          ],
                        ),
                      ],
                    );
                  }(),
              ],
              emptyState: Padding(
                padding: const EdgeInsets.symmetric(vertical: 32),
                child: EmptyState(
                  icon: Icons.receipt_long_outlined,
                  title: context.tr('لا عمليات على هذا الحساب'),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildCreditSuspendedCard(
    BuildContext context,
    WidgetRef ref,
    Account a, {
    required bool isOwner,
  }) {
    final danger = AppColors.dangerOf(context);
    return Card(
      margin: EdgeInsets.zero,
      color: danger.withValues(alpha: 0.08),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: danger.withValues(alpha: 0.35)),
      ),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(Icons.block_rounded, color: danger, size: 20),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'البيع الآجل موقوف مؤقتاً لهذا الحساب',
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w800,
                      color: danger,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              a.suspendedReason.trim().isNotEmpty
                  ? 'السبب: ${a.suspendedReason.trim()} · البيع النقدي وسداد الرصيد متاحان، ويُعاد التفعيل تلقائياً عند تصفير المديونية.'
                  : 'البيع النقدي وسداد الأرصدة متاحان، ويُعاد التفعيل تلقائياً عند تصفير الرصيد أو بقرار المدير.',
              style: TextStyle(
                fontSize: 12,
                color: AppColors.text2Of(context),
              ),
            ),
            const SizedBox(height: 8),
            Align(
              alignment: AlignmentDirectional.centerEnd,
              child: isOwner
                  ? FilledButton.icon(
                      onPressed: _creditBusy
                          ? null
                          : () => _toggleSuspendCredit(context, ref, a),
                      icon: const Icon(Icons.lock_open_rounded, size: 17),
                      label: Text(context.tr('إعادة تفعيل البيع الآجل')),
                    )
                  : OutlinedButton.icon(
                      onPressed: _creditBusy
                          ? null
                          : () => _requestCreditReactivationDialog(
                                context,
                                ref,
                                a,
                              ),
                      icon: const Icon(Icons.mark_email_read_outlined, size: 17),
                      label: Text(context.tr('طلب تفعيل من المدير')),
                    ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _toggleSuspendCredit(
    BuildContext context,
    WidgetRef ref,
    Account a,
  ) async {
    final repo = ref.read(repoProvider);
    if (a.isSuspended) {
      final ok = await confirmDialog(
        context,
        title: 'إعادة تفعيل البيع الآجل',
        message: 'هل تريد إعادة تفعيل البيع الآجل للحساب «${a.name}» الآن؟',
        confirmText: 'تفعيل',
      );
      if (!ok) return;
      setState(() => _creditBusy = true);
      try {
        await repo.setAccountCreditSuspended(a.id!, suspended: false);
        await _refreshAccountData();
        if (context.mounted) {
          showSnack(context, 'تم إعادة تفعيل البيع الآجل لـ «${a.name}»');
        }
      } catch (e) {
        if (context.mounted) showSnack(context, '$e', error: true);
      } finally {
        if (mounted) setState(() => _creditBusy = false);
      }
      return;
    }

    final reasonCtrl = TextEditingController();
    final reason = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(ctx.tr('إيقاف البيع الآجل مؤقتاً')),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              'سيُمنع تسجيل أي فواتير أو عمليات بيع آجل جديدة على «${a.name}»، بينما يبقى البيع النقدي والسداد متاحين.',
              style: const TextStyle(fontSize: 13),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: reasonCtrl,
              decoration: InputDecoration(
                labelText: ctx.tr('سبب الإيقاف (اختياري)'),
                hintText: ctx.tr('مثال: تأخر في سداد الدفعات المستحقة'),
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
            style: FilledButton.styleFrom(
              backgroundColor: AppColors.dangerOf(ctx),
            ),
            onPressed: () => Navigator.pop(ctx, reasonCtrl.text.trim()),
            child: Text(ctx.tr('إيقاف الآجل')),
          ),
        ],
      ),
    );
    reasonCtrl.dispose();
    if (reason == null) return;

    setState(() => _creditBusy = true);
    try {
      await repo.setAccountCreditSuspended(
        a.id!,
        suspended: true,
        reason: reason,
      );
      await _refreshAccountData();
      if (context.mounted) {
        showSnack(context, 'تم إيقاف البيع الآجل للحساب «${a.name}»');
      }
    } catch (e) {
      if (context.mounted) showSnack(context, '$e', error: true);
    } finally {
      if (mounted) setState(() => _creditBusy = false);
    }
  }

  Future<void> _requestCreditReactivationDialog(
    BuildContext context,
    WidgetRef ref,
    Account a,
  ) async {
    final noteCtrl = TextEditingController();
    final note = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(ctx.tr('طلب إعادة تفعيل البيع الآجل')),
        content: TextField(
          controller: noteCtrl,
          maxLines: 2,
          decoration: InputDecoration(
            labelText: ctx.tr('ملاحظة للمدير (اختياري)'),
            hintText: ctx.tr('مثال: العميل التزم بسداد الدفعة القادمة'),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(ctx.tr('إلغاء')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, noteCtrl.text.trim()),
            child: Text(ctx.tr('إرسال الطلب')),
          ),
        ],
      ),
    );
    noteCtrl.dispose();
    if (note == null) return;

    setState(() => _creditBusy = true);
    try {
      await ref.read(repoProvider).requestCreditReactivation(a.id!, note: note);
      bump(ref);
      if (context.mounted) {
        showSnack(context, 'تم إرسال طلب إعادة التفعيل لمدير المنشأة');
      }
    } catch (e) {
      if (context.mounted) showSnack(context, '$e', error: true);
    } finally {
      if (mounted) setState(() => _creditBusy = false);
    }
  }

  Future<void> _action(
    BuildContext context,
    WidgetRef ref, {
    required Account account,
    required String action,
    required List<Tx> txs,
    required Map<Tx, double> txRunningBalance,
    required CurrencyDef currency,
    required double balance,
    required double totalDebit,
    required double totalCredit,
    required bool isOwner,
  }) async {
    final repo = ref.read(repoProvider);
    switch (action) {
      case 'purchase_return':
        final created = await openPurchaseReturnDialog(
          context,
          ref,
          presetSupplierId: account.id,
        );
        if (created != null && context.mounted) {
          _refreshAccountData();
          showSnack(context, 'تم اعتماد مرتجع المشتريات بنجاح (#$created)');
        }
        break;
      case 'reminders':
        await openAccountRemindersSheet(context, ref, account: account);
        break;
      case 'debt_reminder':
        await _openDebtReminderSheet(
          context,
          ref,
          account: account,
          balance: balance,
          currency: currency,
        );
        break;
      case 'share':
        await _showShareStatementSheet(
          context,
          ref,
          account: account,
          txs: txs,
          txRunningBalance: txRunningBalance,
          currency: currency,
          balance: balance,
          totalDebit: totalDebit,
          totalCredit: totalCredit,
          dateRange: _dateRange,
        );
        break;
      case 'whatsapp':
        final stamp = await featureNeedsStamp(ref, Feature.whatsappClaims);
        if (context.mounted) {
          await _whatsapp(context, account, balance, currency, stamp: stamp);
        }
        break;
      case 'call':
        await _call(context, account);
        break;
      case 'print_save':
        await _runPdfAction(
          context,
          ref,
          choice: 'pdf_print',
          account: account,
          txs: txs,
          txRunningBalance: txRunningBalance,
          currency: currency,
          balance: balance,
          totalDebit: totalDebit,
          totalCredit: totalCredit,
          dateRange: _dateRange,
        );
        break;
      case 'filter_date':
        if (_dateRange != null) {
          final pickedAction = await showModalBottomSheet<String>(
            context: context,
            showDragHandle: true,
            builder: (ctx) => SafeArea(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  ListTile(
                    leading: const Icon(Icons.date_range_outlined),
                    title: Text(ctx.tr('اختيار فترة زمنية أخرى')),
                    onTap: () => Navigator.pop(ctx, 'pick'),
                  ),
                  ListTile(
                    leading: const Icon(Icons.clear_all_rounded),
                    title: Text(ctx.tr('إلغاء التصفية وإظهار كل العمليات')),
                    onTap: () => Navigator.pop(ctx, 'clear'),
                  ),
                ],
              ),
            ),
          );
          if (pickedAction == 'clear') {
            setState(() => _dateRange = null);
            return;
          }
          if (pickedAction != 'pick' || !context.mounted) return;
        }
        final now = DateTime.now();
        final picked = await showDateRangePicker(
          context: context,
          firstDate: DateTime(2015),
          lastDate: DateTime(now.year + 2),
          initialDateRange: _dateRange ??
              DateTimeRange(
                start: DateTime(now.year, now.month, 1),
                end: now,
              ),
        );
        if (picked != null && mounted) {
          setState(() => _dateRange = picked);
        }
        break;
      case 'edit':
        await openAccountForm(context, ref, existing: account);
        await _refreshAccountData();
        break;
      case 'suspend_toggle':
        if (isOwner) {
          await _toggleSuspendCredit(context, ref, account);
        }
        break;
      case 'request_reactivate':
        await _requestCreditReactivationDialog(context, ref, account);
        break;
      case 'delete':
        final activeTxCount =
            await repo.countActiveAccountTransactions(account.id!);
        if (!context.mounted) return;
        final warningLine = activeTxCount > 0
            ? '\nتنبيه: يحتوي هذا الحساب على $activeTxCount عملية نشطة حالياً وستبقى مرتبطة به في السلة.'
            : '';
        final ok = await confirmDialog(
          context,
          title: context.tr('حذف نهائي للحساب'),
          message:
              'سيُحذف «${account.name}» وكل عملياته.$warningLine\nيرجى التأكد قبل المتابعة (يمكن الاستعادة من سلة المحذوفات عند الحاجة).',
          confirmText: context.tr('حذف نهائي'),
          danger: true,
        );
        if (!ok) return;
        final container = ProviderScope.containerOf(context, listen: false);
        await repo.deleteAccount(account.id!);
        final trashId = await repo.latestTrashIdForStore('accounts');
        container.read(refreshProvider.notifier).state++;
        if (context.mounted) {
          Navigator.pop(context);
          if (trashId != null) {
            showUndoDeleteSnack(
              context,
              message: context.tr('تم حذف الحساب'),
              onUndo: () async {
                await repo.restoreFromTrash(trashId);
                container.read(refreshProvider.notifier).state++;
              },
            );
          } else {
            showSnack(context, context.tr('تم حذف الحساب'));
          }
        }
        break;
    }
  }

  Future<void> _showShareStatementSheet(
    BuildContext context,
    WidgetRef ref, {
    required Account account,
    required List<Tx> txs,
    required Map<Tx, double> txRunningBalance,
    required CurrencyDef currency,
    required double balance,
    required double totalDebit,
    required double totalCredit,
    DateTimeRange? dateRange,
  }) async {
    Sfx.tap();
    final choice = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                'مشاركة كشف حساب «${account.name}»',
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w800,
                ),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 4),
              Text(
                'العملة: ${currency.name} (${currency.symbol}) · عدد العمليات: ${txs.length}',
                style: TextStyle(
                  fontSize: 12,
                  color: Theme.of(ctx).hintColor,
                ),
                textAlign: TextAlign.center,
              ),
              const Divider(height: 20),
              ListTile(
                leading: CircleAvatar(
                  backgroundColor: Colors.red.withValues(alpha: 0.12),
                  child: const Icon(
                    Icons.picture_as_pdf_rounded,
                    color: Colors.redAccent,
                  ),
                ),
                title: Text(
                  ctx.tr('مشاركة كشف الحساب كملف PDF'),
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
                onTap: () => Navigator.pop(ctx, 'pdf_share'),
              ),
              ListTile(
                leading: CircleAvatar(
                  backgroundColor: Colors.green.withValues(alpha: 0.12),
                  child: const Icon(
                    Icons.chat_rounded,
                    color: Colors.green,
                  ),
                ),
                title: Text(
                  ctx.tr('إرسال سجل العمليات نصياً عبر واتساب'),
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
                onTap: () => Navigator.pop(ctx, 'wa_text'),
              ),
              ListTile(
                leading: CircleAvatar(
                  backgroundColor:
                      AppColors.primaryOf(ctx).withValues(alpha: 0.12),
                  child: Icon(
                    Icons.print_outlined,
                    color: AppColors.primaryOf(ctx),
                  ),
                ),
                title: Text(
                  ctx.tr('طباعة / معاينة / حفظ PDF'),
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
                onTap: () => Navigator.pop(ctx, 'pdf_print'),
              ),
            ],
          ),
        ),
      ),
    );

    if (choice == null || !context.mounted) return;

    if (choice == 'wa_text') {
      final stamp = await featureNeedsStamp(ref, Feature.whatsappClaims);
      if (!context.mounted) return;
      await _shareStatementText(
        context,
        ref,
        account: account,
        txs: txs,
        txRunningBalance: txRunningBalance,
        currency: currency,
        balance: balance,
        totalDebit: totalDebit,
        totalCredit: totalCredit,
        stamp: stamp,
        dateRange: dateRange,
      );
      return;
    }

    await _runPdfAction(
      context,
      ref,
      choice: choice,
      account: account,
      txs: txs,
      txRunningBalance: txRunningBalance,
      currency: currency,
      balance: balance,
      totalDebit: totalDebit,
      totalCredit: totalCredit,
      dateRange: dateRange,
    );
  }

  Future<void> _runPdfAction(
    BuildContext context,
    WidgetRef ref, {
    required String choice,
    required Account account,
    required List<Tx> txs,
    required Map<Tx, double> txRunningBalance,
    required CurrencyDef currency,
    required double balance,
    required double totalDebit,
    required double totalCredit,
    DateTimeRange? dateRange,
  }) async {
    final stamp = await featureNeedsStamp(ref, Feature.reportsExport);
    if (!context.mounted) return;

    try {
      final pdfBytes = await _buildStatementPdfBytes(
        ref,
        account: account,
        txs: txs,
        txRunningBalance: txRunningBalance,
        currency: currency,
        balance: balance,
        totalDebit: totalDebit,
        totalCredit: totalCredit,
        stamp: stamp,
        dateRange: dateRange,
      );
      final safeName = account.name
          .trim()
          .replaceAll(RegExp(r'[\\/:*?"<>|\s]+'), '_')
          .replaceAll(RegExp(r'_+'), '_');
      final fileName =
          'كشف_حساب_${safeName.isEmpty ? account.id : safeName}.pdf';

      if (choice == 'pdf_print') {
        await Printing.layoutPdf(
          onLayout: (_) async => pdfBytes,
          name: fileName,
        );
      } else if (choice == 'pdf_share') {
        final tempDir = await getTemporaryDirectory();
        final file = File('${tempDir.path}/$fileName');
        await file.writeAsBytes(pdfBytes, flush: true);
        final nature = balance > 0
            ? 'عليكم'
            : (balance < 0 ? 'لكم' : 'خالص');
        final caption =
            'كشف حساب: ${account.name}\n'
            'الرصيد الحالي: ${Fmt.money(balance.abs(), currency.decimal)} ${currency.symbol} ($nature)';
        await Share.shareXFiles(
          [XFile(file.path, mimeType: 'application/pdf')],
          text: caption,
          subject: 'كشف حساب ${account.name}',
        );
      }
    } catch (e) {
      if (context.mounted) {
        showSnack(
          context,
          'تعذر تجهيز كشف الحساب: $e',
          error: true,
        );
      }
    }
  }

  Future<void> _shareStatementText(
    BuildContext context,
    WidgetRef ref, {
    required Account account,
    required List<Tx> txs,
    required Map<Tx, double> txRunningBalance,
    required CurrencyDef currency,
    required double balance,
    required double totalDebit,
    required double totalCredit,
    required bool stamp,
    DateTimeRange? dateRange,
  }) async {
    final st = await ref.read(repoProvider).settings();
    final orgName = (st['businessName'] ?? '').trim();
    final sb = StringBuffer();
    if (orgName.isNotEmpty) {
      sb.writeln('📋 *$orgName*');
    }
    sb.writeln('*كشف حساب: ${account.name}*');
    sb.writeln('التاريخ: ${Fmt.date(DateTime.now())}');
    if (dateRange != null) {
      sb.writeln(
        'الفترة: ${Fmt.date(dateRange.start)} ← ${Fmt.date(dateRange.end)}',
      );
    }
    sb.writeln('العملة: ${currency.name} (${currency.symbol})');
    sb.writeln('────────────────');

    final chronological = txs.reversed.toList();
    final txItemsMap = await ref.read(repoProvider).batchTxItemsSummary(
          chronological.map((t) => t.id).whereType<int>(),
          maxItems: 5,
          withQty: true,
        );
    if (dateRange == null &&
        account.openingBalance != 0 &&
        currency.code == account.currency) {
      final opDir = account.openingBalance > 0 ? 'عليه' : 'له';
      sb.writeln(
        '• رصيد افتتاحي: ${Fmt.money(account.openingBalance.abs(), currency.decimal)} ${currency.symbol} ($opDir)',
      );
    }
    if (chronological.isEmpty) {
      sb.writeln('لا توجد عمليات مسجلة.');
    } else {
      for (final t in chronological) {
        final eff = t.effectOn(account.id ?? accountId) ?? 0.0;
        final dir = eff >= 0 ? 'عليه' : 'له';
        final itemsText = t.id != null ? (txItemsMap[t.id!] ?? '') : '';
        final desc = _formatStatementDesc(t, itemsText);
        final runBal = txRunningBalance[t] ?? 0.0;
        final runDir = runBal > 0 ? 'عليه' : (runBal < 0 ? 'له' : '0');
        final dispAmt = t.type == OpType.revenue ? t.amount : eff.abs();
        sb.writeln(
          '• ${Fmt.date(t.date)} | $desc: ${Fmt.money(dispAmt, currency.decimal)} ($dir) ⬅ الرصيد: ${Fmt.money(runBal.abs(), currency.decimal)} ($runDir)',
        );
      }
    }
    sb.writeln('────────────────');
    sb.writeln(
      'إجمالي عليه: ${Fmt.money(totalDebit, currency.decimal)} ${currency.symbol}',
    );
    sb.writeln(
      'إجمالي له: ${Fmt.money(totalCredit, currency.decimal)} ${currency.symbol}',
    );
    final nature = balance > 0
        ? 'عليكم'
        : (balance < 0 ? 'لكم' : 'خالص');
    sb.writeln(
      '*الرصيد النهائي: ${Fmt.money(balance.abs(), currency.decimal)} ${currency.symbol} ($nature)*',
    );
    if (stamp) {
      sb.writeln('―\n$kWatermarkText');
    }

    final text = sb.toString();
    if (account.contactNumber.trim().isNotEmpty) {
      final uri = Uri.parse(
        'https://wa.me/${Fmt.waNumber(account.contactNumber)}?text=${Uri.encodeComponent(text)}',
      );
      if (await launchUrl(uri, mode: LaunchMode.externalApplication)) {
        return;
      }
    }
    await Share.share(text, subject: 'كشف حساب ${account.name}');
  }

  Future<Uint8List> _buildStatementPdfBytes(
    WidgetRef ref, {
    required Account account,
    required List<Tx> txs,
    required Map<Tx, double> txRunningBalance,
    required CurrencyDef currency,
    required double balance,
    required double totalDebit,
    required double totalCredit,
    required bool stamp,
    DateTimeRange? dateRange,
  }) async {
    final st = await ref.read(repoProvider).settings();
    final orgName = PdfFonts.sanitize(
      (st['businessName'] ?? '').trim().isNotEmpty
          ? st['businessName']!.trim()
          : 'كشف حساب مالي',
    );
    final rawOrgPhone = (st['phone'] ?? '').trim().isNotEmpty
        ? st['phone']!.trim()
        : (st['whatsapp'] ?? '').trim();
    final orgPhone = PdfFonts.sanitize(rawOrgPhone);
    final orgAddress = PdfFonts.sanitize((st['address'] ?? '').trim());
    final fonts = await PdfFonts.load();
    final regular = fonts.base;
    final bold = fonts.bold;

    final chronological = txs.reversed.toList();
    final txItemsMap = await ref.read(repoProvider).batchTxItemsSummary(
          chronological.map((t) => t.id).whereType<int>(),
          maxItems: 5,
          withQty: true,
        );
    final nature = balance > 0
        ? 'عليه (مدين)'
        : (balance < 0 ? 'له (دائن)' : 'متوازن');

    String cleanStatementDescription(Tx t) {
      final itemsText = t.id != null ? (txItemsMap[t.id!] ?? '') : '';
      return PdfFonts.sanitize(_formatStatementDesc(t, itemsText));
    }

    final doc = pw.Document(theme: fonts.theme);
    doc.addPage(
      pw.MultiPage(
        pageTheme: pw.PageTheme(
          pageFormat: PdfPageFormat.a4,
          textDirection: pw.TextDirection.rtl,
          theme: pw.ThemeData.withFont(base: regular, bold: bold),
          margin: const pw.EdgeInsets.all(26),
          buildBackground: stamp
              ? (_) => pw.Watermark.text(
                    PdfFonts.sanitize(kWatermarkText),
                    style: pw.TextStyle(
                      font: bold,
                      fontSize: 32,
                      color: const PdfColor(0.25, 0.25, 0.35, 0.08),
                    ),
                  )
              : null,
        ),
        header: (_) => pw.Directionality(
          textDirection: pw.TextDirection.rtl,
          child: pw.Column(
            crossAxisAlignment: pw.CrossAxisAlignment.stretch,
            children: [
              pw.Row(
                crossAxisAlignment: pw.CrossAxisAlignment.start,
                mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                children: [
                  pw.Expanded(
                    flex: 3,
                    child: pw.Column(
                      crossAxisAlignment: pw.CrossAxisAlignment.start,
                      children: [
                        pw.Text(
                          orgName,
                          style: pw.TextStyle(font: bold, fontSize: 15),
                        ),
                        if (orgPhone.isNotEmpty)
                          pw.Row(
                            mainAxisSize: pw.MainAxisSize.min,
                            children: [
                              pw.Text(
                                'هاتف: ',
                                style: const pw.TextStyle(
                                  fontSize: 9.5,
                                  color: PdfColors.grey700,
                                ),
                              ),
                              pw.Directionality(
                                textDirection: pw.TextDirection.ltr,
                                child: pw.Text(
                                  orgPhone,
                                  style: const pw.TextStyle(
                                    fontSize: 9.5,
                                    color: PdfColors.grey700,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        if (orgAddress.isNotEmpty)
                          pw.Text(
                            orgAddress,
                            style: const pw.TextStyle(
                              fontSize: 9,
                              color: PdfColors.grey700,
                            ),
                          ),
                      ],
                    ),
                  ),
                  pw.Expanded(
                    flex: 4,
                    child: pw.Column(
                      crossAxisAlignment: pw.CrossAxisAlignment.center,
                      children: [
                        buildThermalArrowLogo(size: 26),
                        pw.SizedBox(height: 2),
                        pw.Text(
                          'المحاسب',
                          textAlign: pw.TextAlign.center,
                          style: pw.TextStyle(font: bold, fontSize: 9.5),
                        ),
                        pw.Directionality(
                          textDirection: pw.TextDirection.ltr,
                          child: pw.Text(
                            '+967774190040',
                            textAlign: pw.TextAlign.center,
                            style: const pw.TextStyle(
                              fontSize: 7.5,
                              color: PdfColors.grey800,
                            ),
                          ),
                        ),
                        pw.Text(
                          'اليمن/صنعاء',
                          textAlign: pw.TextAlign.center,
                          style: const pw.TextStyle(
                            fontSize: 7.5,
                            color: PdfColors.grey700,
                          ),
                        ),
                      ],
                    ),
                  ),
                  pw.Expanded(
                    flex: 3,
                    child: pw.Column(
                      crossAxisAlignment: pw.CrossAxisAlignment.end,
                      children: [
                        pw.Text(
                          'كشف حساب تفصيلي',
                          style: pw.TextStyle(
                            font: bold,
                            fontSize: 14,
                            color: PdfColors.blue900,
                          ),
                        ),
                        pw.Text(
                          PdfFonts.sanitize(
                            'تاريخ الإصدار: ${Fmt.dateTime(DateTime.now())}',
                          ),
                          style: const pw.TextStyle(
                            fontSize: 9,
                            color: PdfColors.grey700,
                          ),
                        ),
                        if (dateRange != null)
                          pw.Text(
                            PdfFonts.sanitize(
                              'الفترة: ${Fmt.date(dateRange.start)} - ${Fmt.date(dateRange.end)}',
                            ),
                            style: const pw.TextStyle(
                              fontSize: 8.5,
                              color: PdfColors.blue700,
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
              pw.SizedBox(height: 8),
              pw.Container(
                padding: const pw.EdgeInsets.all(8),
                decoration: pw.BoxDecoration(
                  color: PdfColors.grey100,
                  borderRadius: pw.BorderRadius.circular(6),
                  border: pw.Border.all(color: PdfColors.grey300),
                ),
                child: pw.Row(
                  mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                  children: [
                    pw.Text(
                      PdfFonts.sanitize(
                        'الحساب: ${account.name} (${account.kind.label})',
                      ),
                      style: pw.TextStyle(font: bold, fontSize: 11.5),
                    ),
                    if (account.contactNumber.isNotEmpty)
                      pw.Text(
                        PdfFonts.sanitize('الهاتف: ${account.contactNumber}'),
                        style: const pw.TextStyle(fontSize: 10.5),
                      ),
                    pw.Text(
                      PdfFonts.sanitize(
                        'العملة: ${currency.name} (${currency.symbol})',
                      ),
                      style: pw.TextStyle(font: bold, fontSize: 10.5),
                    ),
                  ],
                ),
              ),
              pw.SizedBox(height: 10),
            ],
          ),
        ),
        footer: (ctx) => pw.Directionality(
          textDirection: pw.TextDirection.rtl,
          child: pw.Padding(
            padding: const pw.EdgeInsets.only(top: 6),
            child: pw.Row(
              mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
              children: [
                pw.Text(
                  stamp ? kWatermarkText : orgName,
                  style: const pw.TextStyle(
                    fontSize: 8.5,
                    color: PdfColors.grey600,
                  ),
                ),
                pw.Text(
                  'صفحة ${ctx.pageNumber} من ${ctx.pagesCount}',
                  style: const pw.TextStyle(
                    fontSize: 8.5,
                    color: PdfColors.grey600,
                  ),
                ),
              ],
            ),
          ),
        ),
        build: (_) => [
          // ملخص الأرصدة
          pw.Container(
            padding: const pw.EdgeInsets.symmetric(vertical: 8, horizontal: 12),
            decoration: pw.BoxDecoration(
              color: PdfColors.blue50,
              borderRadius: pw.BorderRadius.circular(6),
              border: pw.Border.all(color: PdfColors.blue200),
            ),
            child: pw.Row(
              mainAxisAlignment: pw.MainAxisAlignment.spaceAround,
              children: [
                pw.Column(
                  children: [
                    pw.Text(
                      'إجمالي عليه (مدين)',
                      style: const pw.TextStyle(
                        fontSize: 9.5,
                        color: PdfColors.red800,
                      ),
                    ),
                    pw.Text(
                      '${Fmt.money(totalDebit, currency.decimal)} ${currency.symbol}',
                      style: pw.TextStyle(font: bold, fontSize: 11.5),
                    ),
                  ],
                ),
                pw.Column(
                  children: [
                    pw.Text(
                      'إجمالي له (دائن)',
                      style: const pw.TextStyle(
                        fontSize: 9.5,
                        color: PdfColors.green800,
                      ),
                    ),
                    pw.Text(
                      '${Fmt.money(totalCredit, currency.decimal)} ${currency.symbol}',
                      style: pw.TextStyle(font: bold, fontSize: 11.5),
                    ),
                  ],
                ),
                pw.Column(
                  children: [
                    pw.Text(
                      'الرصيد النهائي ($nature)',
                      style: const pw.TextStyle(
                        fontSize: 9.5,
                        color: PdfColors.blue900,
                      ),
                    ),
                    pw.Text(
                      '${Fmt.money(balance.abs(), currency.decimal)} ${currency.symbol}',
                      style: pw.TextStyle(
                        font: bold,
                        fontSize: 12.5,
                        color: balance > 0
                            ? PdfColors.red900
                            : PdfColors.green900,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          pw.SizedBox(height: 12),
          pw.TableHelper.fromTextArray(
            headers: const [
              'الرصيد',
              'له (دائن)',
              'عليه (مدين)',
              'البيان والتفاصيل',
              'النوع',
              'التاريخ',
            ],
            data: [
              if (dateRange == null &&
                  account.openingBalance != 0 &&
                  currency.code == account.currency)
                [
                  '${Fmt.money(account.openingBalance.abs(), currency.decimal)} (${account.openingBalance > 0 ? 'عليه' : 'له'})',
                  account.openingBalance < 0
                      ? Fmt.money(account.openingBalance.abs(), currency.decimal)
                      : '—',
                  account.openingBalance > 0
                      ? Fmt.money(account.openingBalance, currency.decimal)
                      : '—',
                  'رصيد افتتاحي',
                  'افتتاحي',
                  '—',
                ],
              for (final t in chronological)
                (() {
                  final eff = t.effectOn(account.id ?? accountId) ?? 0.0;
                  final debitStr =
                      eff > 0 ? Fmt.money(eff, currency.decimal) : '—';
                  final creditStr =
                      eff < 0 ? Fmt.money(eff.abs(), currency.decimal) : '—';
                  final runBal = txRunningBalance[t] ?? 0.0;
                  final runDir =
                      runBal > 0 ? 'عليه' : (runBal < 0 ? 'له' : '0');
                  final desc = cleanStatementDescription(t);
                  return [
                    '${Fmt.money(runBal.abs(), currency.decimal)} ($runDir)',
                    creditStr,
                    debitStr,
                    desc.isEmpty ? PdfFonts.sanitize(t.type.label) : desc,
                    PdfFonts.sanitize(t.type.label),
                    PdfFonts.sanitize(Fmt.date(t.date)),
                  ];
                })(),
            ],
            headerStyle: pw.TextStyle(
              font: bold,
              fontSize: 9.5,
              color: PdfColors.white,
            ),
            headerDecoration: const pw.BoxDecoration(
              color: PdfColors.blueGrey800,
            ),
            cellStyle: const pw.TextStyle(fontSize: 9),
            cellAlignment: pw.Alignment.centerRight,
            border: pw.TableBorder.all(color: PdfColors.grey300, width: 0.5),
          ),
        ],
      ),
    );
    return doc.save();
  }

  Future<void> _whatsapp(
    BuildContext context,
    Account a,
    double balance,
    CurrencyDef c, {
    bool stamp = false,
  }) async {
    final nature = balance > 0 ? 'عليكم' : 'لكم';
    final text = 'مرحباً ${a.name}\n'
        'رصيدكم الحالي: ${Fmt.money(balance.abs(), c.decimal)} ${c.symbol} '
        '($nature)'
        '${stamp ? '\n―\n$kWatermarkText' : ''}';
    final uri = Uri.parse(
      'https://wa.me/${Fmt.waNumber(a.contactNumber)}?text=${Uri.encodeComponent(text)}',
    );
    if (!await launchUrl(uri, mode: LaunchMode.externalApplication)) {
      if (context.mounted) {
        showSnack(context, context.tr('تعذّر فتح واتساب'), error: true);
      }
    }
  }

  Future<void> _openDebtReminderSheet(
    BuildContext context,
    WidgetRef ref, {
    required Account account,
    required double balance,
    required CurrencyDef currency,
  }) async {
    final st = await ref.read(repoProvider).settings();
    final orgName = (st['businessName'] ?? '').trim();
    final stamp = await featureNeedsStamp(ref, Feature.whatsappClaims);
    if (!context.mounted) return;

    DebtReminderTone selectedTone = DebtReminderTone.friendly;
    DateTime? dueDate;

    final confirmed = await showModalBottomSheet<bool>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (ctx) => StatefulBuilder(
        builder: (c, setModalState) {
          final dueText = dueDate != null ? Fmt.date(dueDate!) : '';
          final preview = TxShare.debtReminderText(
            orgName: orgName,
            account: account,
            balance: balance,
            currency: currency,
            tone: selectedTone,
            dueDate: dueText,
          );
          return SafeArea(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 18),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Text(
                    'تذكير بسداد الرصيد',
                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800),
                  ),
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      ChoiceChip(
                        label: Text(c.tr('لطيف وودّي')),
                        selected: selectedTone == DebtReminderTone.friendly,
                        onSelected: (_) => setModalState(
                          () => selectedTone = DebtReminderTone.friendly,
                        ),
                      ),
                      ChoiceChip(
                        label: Text(c.tr('رسمي واضح')),
                        selected: selectedTone == DebtReminderTone.formal,
                        onSelected: (_) => setModalState(
                          () => selectedTone = DebtReminderTone.formal,
                        ),
                      ),
                      ChoiceChip(
                        label: Text(c.tr('مؤدب وحازم')),
                        selected: selectedTone == DebtReminderTone.firm,
                        onSelected: (_) => setModalState(
                          () => selectedTone = DebtReminderTone.firm,
                        ),
                      ),
                    ],
                  ),
                  if (selectedTone == DebtReminderTone.formal) ...[
                    const SizedBox(height: 10),
                    OutlinedButton.icon(
                      onPressed: () async {
                        final picked = await showDatePicker(
                          context: c,
                          initialDate: dueDate ??
                              DateTime.now().add(const Duration(days: 7)),
                          firstDate: DateTime.now(),
                          lastDate: DateTime.now().add(
                            const Duration(days: 365),
                          ),
                        );
                        if (picked != null) {
                          setModalState(() => dueDate = picked);
                        }
                      },
                      icon: const Icon(Icons.event_outlined, size: 18),
                      label: Text(
                        dueText.isEmpty
                            ? 'تحديد تاريخ الاستحقاق (اختياري)'
                            : 'تاريخ الاستحقاق: $dueText',
                      ),
                    ),
                  ],
                  const SizedBox(height: 12),
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: AppColors.surface2Of(c),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: Theme.of(c).dividerColor),
                    ),
                    child: SelectableText(
                      preview,
                      style: const TextStyle(fontSize: 12.5, height: 1.55),
                    ),
                  ),
                  const SizedBox(height: 14),
                  FilledButton.icon(
                    onPressed: () => Navigator.pop(c, true),
                    icon: const Icon(Icons.send_rounded, size: 18),
                    label: Text(
                      account.contactNumber.trim().isNotEmpty
                          ? 'إرسال عبر واتساب'
                          : 'مشاركة التذكير',
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );

    if (confirmed != true || !context.mounted) return;
    final body = TxShare.debtReminderText(
      orgName: orgName,
      account: account,
      balance: balance,
      currency: currency,
      tone: selectedTone,
      dueDate: dueDate != null ? Fmt.date(dueDate!) : '',
    );
    final finalText = stamp ? '$body\n―\n$kWatermarkText' : body;
    if (account.contactNumber.trim().isNotEmpty) {
      final uri = Uri.parse(
        'https://wa.me/${Fmt.waNumber(account.contactNumber)}?text=${Uri.encodeComponent(finalText)}',
      );
      if (!await launchUrl(uri, mode: LaunchMode.externalApplication)) {
        if (context.mounted) {
          showSnack(context, context.tr('تعذّر فتح واتساب'), error: true);
        }
      }
    } else {
      await Share.share(finalText);
    }
  }

  Future<void> _call(BuildContext context, Account a) async {
    final uri = Uri.parse('tel:${a.phone.isEmpty ? a.whatsapp : a.phone}');
    if (!await launchUrl(uri)) {
      if (context.mounted) {
        showSnack(context, context.tr('تعذّر الاتصال'), error: true);
      }
    }
  }
}

class _MiniStat extends StatelessWidget {
  final String label;
  final String value;
  final Color color;
  final Color? labelColor;
  const _MiniStat({
    required this.label,
    required this.value,
    required this.color,
    this.labelColor,
  });

  @override
  Widget build(BuildContext context) => Column(
        children: [
          Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w700,
              color: labelColor ?? Theme.of(context).hintColor,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 15,
              fontWeight: FontWeight.w800,
              color: color,
            ),
          ),
        ],
      );
}

class _InfoRow extends StatelessWidget {
  final IconData icon;
  final String text;
  const _InfoRow({required this.icon, required this.text});

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(icon, size: 16, color: Theme.of(context).hintColor),
            const SizedBox(width: 8),
            Expanded(child: Text(text, style: const TextStyle(fontSize: 13))),
          ],
        ),
      );
}

class _StatementTableHeader extends StatelessWidget {
  const _StatementTableHeader();

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final headerBg = dark ? const Color(0xFF1E293B) : const Color(0xFFF1F5F9);
    final headerText = dark ? Colors.white : const Color(0xFF0F172A);
    return Container(
      color: headerBg,
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
      child: Row(
        children: [
          Expanded(
            flex: 24,
            child: Text(
              context.tr('التاريخ'),
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w800,
                color: headerText,
              ),
            ),
          ),
          Expanded(
            flex: 25,
            child: Text(
              context.tr('المبلغ'),
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w800,
                color: headerText,
              ),
            ),
          ),
          Expanded(
            flex: 26,
            child: Text(
              context.tr('التفاصيل'),
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w800,
                color: headerText,
              ),
            ),
          ),
          Expanded(
            flex: 25,
            child: Text(
              context.tr('الرصيد'),
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w800,
                color: headerText,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _TxTile extends ConsumerWidget {
  final Tx tx;
  final Account account;
  final int accountId;
  final CurrencyDef currency;
  final double runningBalance;
  final String itemsSummary;
  final bool hidden;
  final bool canEdit;
  final bool canDelete;
  final Future<void> Function() onChanged;

  const _TxTile({
    required this.tx,
    required this.account,
    required this.accountId,
    required this.currency,
    required this.runningBalance,
    this.itemsSummary = '',
    required this.hidden,
    required this.canEdit,
    required this.canDelete,
    required this.onChanged,
  });

  Future<void> _printTxDocument(BuildContext context, WidgetRef ref) async {
    try {
      final repo = ref.read(repoProvider);
      final st = await repo.settings();
      final items = tx.id != null
          ? await repo.transactionItems(tx.id!)
          : const <InvoiceLine>[];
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
        account: account,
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
        showSnack(context, '${context.tr('تعذر فتح الطباعة')}: $e', error: true);
      }
    }
  }

  Future<void> _openActionsMenu(BuildContext context, WidgetRef ref) async {
    Sfx.tap();
    final isCashSale = tx.type == OpType.revenue;
    final effect = tx.effectOn(accountId) ?? 0;
    const debtRed = Color(0xFFEF4444);
    const creditGreen = Color(0xFF10B981);
    final natureColor = isCashSale
        ? creditGreen
        : (effect > 0
            ? debtRed
            : (effect < 0
                ? creditGreen
                : Theme.of(context).hintColor));

    final action = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (sheetCtx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: natureColor.withValues(alpha: 0.08),
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: natureColor.withValues(alpha: 0.25)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                isCashSale
                                    ? sheetCtx.tr('فاتورة نقدية مدفوعة')
                                    : sheetCtx.tr(tx.type.label),
                                style: const TextStyle(
                                  fontSize: 14,
                                  fontWeight: FontWeight.w800,
                                ),
                              ),
                              Text(
                                '${Fmt.date(tx.date)} · ${Fmt.clock(tx.createdAt)}'
                                '${tx.reference.isNotEmpty ? ' · #${tx.reference}' : ''}',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  color: AppColors.text3Of(sheetCtx),
                                ),
                              ),
                            ],
                          ),
                        ),
                        Text(
                          isCashSale
                              ? '${Fmt.money(tx.amount, currency.decimal)} ${currency.symbol}'
                              : '${Fmt.money(effect.abs(), currency.decimal)} ${currency.symbol}',
                          style: TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w900,
                            color: AppColors.textOf(sheetCtx),
                          ),
                        ),
                      ],
                    ),
                    if (_formatStatementDesc(tx, itemsSummary).isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Text(
                        _formatStatementDesc(tx, itemsSummary),
                        style: const TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          height: 1.4,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(height: 8),
              ListTile(
                leading: Icon(
                  Icons.visibility_outlined,
                  color: AppColors.infoOf(sheetCtx),
                ),
                title: Text(
                  sheetCtx.tr('عرض التفاصيل الكاملة / الفاتورة'),
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
                onTap: () => Navigator.pop(sheetCtx, 'view'),
              ),
              if (canEdit)
                ListTile(
                  leading: Icon(
                    Icons.edit_outlined,
                    color: AppColors.primaryOf(sheetCtx),
                  ),
                  title: Text(
                    sheetCtx.tr('تعديل العملية'),
                    style: const TextStyle(fontWeight: FontWeight.w700),
                  ),
                  onTap: () => Navigator.pop(sheetCtx, 'edit'),
                ),
              ListTile(
                leading: Icon(
                  Icons.share_outlined,
                  color: AppColors.greenOf(sheetCtx),
                ),
                title: Text(
                  sheetCtx.tr('مشاركة سند الإشعار (واتساب / صورة)'),
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
                onTap: () => Navigator.pop(sheetCtx, 'share'),
              ),
              ListTile(
                leading: const Icon(Icons.image_outlined),
                title: Text(
                  sheetCtx.tr(
                    tx.image.trim().isNotEmpty || tx.attachment.trim().isNotEmpty
                        ? 'معاينة الصورة المرفقة / السند'
                        : 'معاينة صورة السند',
                  ),
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
                onTap: () => Navigator.pop(sheetCtx, 'image'),
              ),
              ListTile(
                leading: const Icon(Icons.print_outlined),
                title: Text(
                  sheetCtx.tr('طباعة السند / الفاتورة (حرارية / PDF)'),
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
                onTap: () => Navigator.pop(sheetCtx, 'print'),
              ),
              if (canDelete) ...[
                const Divider(height: 8),
                ListTile(
                  leading: Icon(
                    Icons.delete_outline,
                    color: AppColors.dangerOf(sheetCtx),
                  ),
                  title: Text(
                    sheetCtx.tr('حذف العملية'),
                    style: TextStyle(
                      color: AppColors.dangerOf(sheetCtx),
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                  onTap: () => Navigator.pop(sheetCtx, 'delete'),
                ),
              ],
            ],
          ),
        ),
      ),
    );

    if (action == null || !context.mounted) return;

    switch (action) {
      case 'view':
        await showTxDetails(
          context,
          ref,
          tx: tx,
          account: account,
        );
        await onChanged();
      case 'edit':
        await openTxForm(context, ref, existing: tx);
        await onChanged();
      case 'share':
        await TxShare.sendNow(context, ref, tx: tx, account: account);
        await onChanged();
      case 'image':
        await showReceiptPreview(context, ref, tx: tx, account: account);
        await onChanged();
      case 'print':
        await _printTxDocument(context, ref);
      case 'delete':
        final ok = await confirmDialog(
          context,
          title: context.tr('حذف العملية'),
          message: context.tr(
            'سيُنقل السجل إلى سلة المهملات ويُحدَّث رصيد الحساب وإجمالياته تلقائياً. هل تريد المتابعة؟',
          ),
          confirmText: context.tr('حذف'),
          danger: true,
        );
        if (ok && tx.id != null) {
          final repo = ref.read(repoProvider);
          final container = ProviderScope.containerOf(context, listen: false);
          await repo.deleteTx(tx.id!);
          final trashId = await repo.latestTrashIdForStore('transactions');
          await onChanged();
          if (context.mounted) {
            if (trashId != null) {
              showUndoDeleteSnack(
                context,
                message: context.tr('تم حذف العملية وتحديث الرصيد'),
                onUndo: () async {
                  await repo.restoreFromTrash(trashId);
                  container.read(refreshProvider.notifier).state++;
                },
              );
            } else {
              showSnack(context, context.tr('تم حذف العملية وتحديث الرصيد'));
            }
          }
        }
    }
  }

  String _compactDateStr(DateTime date, DateTime createdAt) {
    final y = date.year.toString().padLeft(4, '0');
    final m = date.month.toString().padLeft(2, '0');
    final d = date.day.toString().padLeft(2, '0');
    final hh = createdAt.hour.toString().padLeft(2, '0');
    final mm = createdAt.minute.toString().padLeft(2, '0');
    return '$y-$m-$d\n$hh:$mm';
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final isCashSale = tx.type == OpType.revenue;
    final effect = tx.effectOn(accountId) ?? 0;
    final isDebitOp = !isCashSale && effect > 0;
    final isCreditOp = isCashSale || effect < 0;

    // ألوان الخلايا الملونة للعمود الثاني (المبلغ) والعمود الرابع (الرصيد):
    // واضحة ومريحة للعين (ليست باهتة ولا فاقعة مزعجة) مع إطار خفيف متناسق.
    const softGreenBg = Color(0xFFB5F5D4);
    const softGreenBorder = Color(0xFF34D399);
    const greenNatureInk = Color(0xFF065F46);

    const softRedBg = Color(0xFFFEC8C8);
    const softRedBorder = Color(0xFFF87171);
    const redNatureInk = Color(0xFF7F1D1D);

    const neutralBg = Color(0xFFE2E8F0);
    const neutralBorder = Color(0xFFCBD5E1);
    const neutralNatureInk = Color(0xFF334155);
    const darkInk = Color(0xFF0F172A);

    final amountBg = isDebitOp
        ? softRedBg
        : (isCreditOp ? softGreenBg : neutralBg);
    final amountBorder = isDebitOp
        ? softRedBorder
        : (isCreditOp ? softGreenBorder : neutralBorder);
    final amountNatureColor = isDebitOp
        ? redNatureInk
        : (isCreditOp ? greenNatureInk : neutralNatureInk);
    final amountValue = isCashSale ? tx.amount : effect.abs();
    final amountText = hidden
        ? '••••'
        : Fmt.money(amountValue, currency.decimal);
    final amountNature = isCashSale
        ? context.tr('نقداً')
        : (isDebitOp
            ? context.tr('عليه')
            : (isCreditOp ? context.tr('له') : ''));

    final balIsDebit = runningBalance > 0.0001;
    final balIsCredit = runningBalance < -0.0001;
    final balBg = balIsDebit
        ? softRedBg
        : (balIsCredit ? softGreenBg : neutralBg);
    final balBorder = balIsDebit
        ? softRedBorder
        : (balIsCredit ? softGreenBorder : neutralBorder);
    final balNatureColor = balIsDebit
        ? redNatureInk
        : (balIsCredit ? greenNatureInk : neutralNatureInk);
    final balText = hidden
        ? '••••'
        : Fmt.money(runningBalance.abs(), currency.decimal);
    final balNature = balIsDebit
        ? context.tr('عليه')
        : (balIsCredit ? context.tr('له') : '—');

    final formattedDesc = _formatStatementDesc(tx, itemsSummary);
    final fallbackTitle = isCashSale
        ? context.tr('فاتورة نقدية مدفوعة')
        : context.tr(tx.type.label);
    final detailsText = formattedDesc.isNotEmpty ? formattedDesc : fallbackTitle;

    return Tooltip(
      message: context.tr('خيارات العملية'),
      child: InkWell(
        onTap: () => _openActionsMenu(context, ref),
        onLongPress: () => _openActionsMenu(context, ref),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
          child: IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // 1) العمود الأول (أقصى اليمين): التاريخ (YYYY-MM-DD HH:mm)
              Expanded(
                flex: 24,
                child: Center(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 2,
                      vertical: 4,
                    ),
                    child: Text(
                      _compactDateStr(tx.date, tx.createdAt),
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 10.5,
                        height: 1.25,
                        fontWeight: FontWeight.w700,
                        color: AppColors.textOf(context),
                      ),
                    ),
                  ),
                ),
              ),
              // 2) العمود الثاني (يمين الوسط): المبلغ داخل مربع مستطيل ملون
              Expanded(
                flex: 25,
                child: Container(
                  margin: const EdgeInsets.symmetric(
                    horizontal: 2,
                    vertical: 1,
                  ),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 4,
                    vertical: 5,
                  ),
                  decoration: BoxDecoration(
                    color: amountBg,
                    borderRadius: BorderRadius.circular(7),
                    border: Border.all(
                      color: amountBorder.withValues(alpha: 0.65),
                      width: 0.9,
                    ),
                  ),
                  alignment: Alignment.center,
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          amountText,
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w900,
                            color: darkInk,
                          ),
                        ),
                      ),
                      if (amountNature.isNotEmpty)
                        Text(
                          amountNature,
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 9.5,
                            fontWeight: FontWeight.w800,
                            color: amountNatureColor,
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              // 3) العمود الثالث (يسار الوسط): التفاصيل مع التفاف النص تلقائياً وأيقونة المرفق
              Expanded(
                flex: 26,
                child: Center(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 4,
                      vertical: 4,
                    ),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          detailsText,
                          textAlign: TextAlign.center,
                          softWrap: true,
                          style: TextStyle(
                            fontSize: 11.5,
                            height: 1.3,
                            fontWeight: FontWeight.w600,
                            color: AppColors.textOf(context),
                          ),
                        ),
                        if (tx.image.trim().isNotEmpty ||
                            tx.attachment.trim().isNotEmpty) ...[
                          const SizedBox(height: 3),
                          GestureDetector(
                            onTap: () => showReceiptPreview(
                              context,
                              ref,
                              tx: tx,
                              account: account,
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.photo_camera_back_outlined,
                                  size: 13,
                                  color: AppColors.primaryOf(context),
                                ),
                                const SizedBox(width: 3),
                                Text(
                                  context.tr('صورة مرفقة'),
                                  style: TextStyle(
                                    fontSize: 10,
                                    fontWeight: FontWeight.w700,
                                    color: AppColors.primaryOf(context),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
              // 4) العمود الرابع (أقصى اليسار): الرصيد التراكمي داخل مربع مستطيل ملون
              Expanded(
                flex: 25,
                child: Container(
                  margin: const EdgeInsets.symmetric(
                    horizontal: 2,
                    vertical: 1,
                  ),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 4,
                    vertical: 5,
                  ),
                  decoration: BoxDecoration(
                    color: balBg,
                    borderRadius: BorderRadius.circular(7),
                    border: Border.all(
                      color: balBorder.withValues(alpha: 0.65),
                      width: 0.9,
                    ),
                  ),
                  alignment: Alignment.center,
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          balText,
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w900,
                            color: darkInk,
                          ),
                        ),
                      ),
                      Text(
                        balNature,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 9.5,
                          fontWeight: FontWeight.w800,
                          color: balNatureColor,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );
  }
}

/// كبسولة عملة: رصيد مستقل بعملة واحدة + طبيعة الرصيد (له/عليه).
class _CurrencyCapsule extends StatelessWidget {
  final String code;
  final CurrencyDef def;
  final double balance;
  final bool hidden;
  final bool selected;
  final VoidCallback onTap;
  const _CurrencyCapsule({
    required this.code,
    required this.def,
    required this.balance,
    required this.hidden,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    const debtRed = Color(0xFFEF4444);
    const creditGreen = Color(0xFF10B981);
    final natureColor = balance > 0
        ? debtRed
        : (balance < 0 ? creditGreen : Theme.of(context).hintColor);
    final nature = balance > 0
        ? context.tr('عليه')
        : (balance < 0 ? context.tr('له') : '—');
    final amount =
        hidden ? '••••' : Fmt.money(balance.abs(), def.decimal);
    return Material(
      color: selected
          ? natureColor.withValues(alpha: 0.16)
          : Theme.of(context).colorScheme.surfaceContainerHighest,
      borderRadius: BorderRadius.circular(20),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(20),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 7),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(20),
            border: Border.all(
              color: selected ? natureColor : Theme.of(context).dividerColor,
              width: selected ? 1.6 : 1,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                '$amount ${def.symbol}',
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontWeight: FontWeight.w800,
                  fontSize: 13,
                  color: AppColors.textOf(context),
                ),
              ),
              const SizedBox(width: 5),
              Text(
                nature,
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                  color: natureColor,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// ينسّق وصف العملية في كشف الحساب وصفوف السجل ليُظهر أسماء الأصناف
/// وكمياتها بدل العبارة العامة «فاتورة مبيعات»، مع الحفاظ على الملاحظات الخاصة.
String _formatStatementDesc(Tx t, String itemsSummary) {
  final raw = t.description
      .trim()
      .replaceAll(RegExp(r'\s*رقم\s*#[^\s]+'), '')
      .trim();
  final items = itemsSummary.trim();
  if (items.isEmpty) {
    return raw.isNotEmpty ? raw : t.type.label;
  }

  if (raw.startsWith('مرتجع')) {
    return 'مرتجع: $items';
  }

  if (raw.startsWith('دفعة مقدمة من فاتورة مبيعات')) {
    final paren = RegExp(r'\([^)]+\)').firstMatch(raw)?.group(0);
    return paren != null ? 'دفعة: $items $paren' : 'دفعة: $items';
  }

  if (raw.startsWith('فاتورة مبيعات جزئية')) {
    final paren = RegExp(r'\([^)]+\)').firstMatch(raw)?.group(0);
    return paren != null ? '$items $paren' : items;
  }

  final isGeneric = raw.isEmpty ||
      raw == t.type.label ||
      raw == 'نقطة بيع' ||
      raw == 'مبيعات' ||
      raw == 'مبيعات نقدية' ||
      raw == 'مبيعات آجلة' ||
      raw == 'فاتورة مبيعات' ||
      raw == 'فاتورة مبيعات نقدية' ||
      raw == 'فاتورة مبيعات آجلة' ||
      raw == 'فاتورة نقدية' ||
      raw == 'فاتورة نقدية مدفوعة' ||
      raw == 'فاتورة بيع' ||
      raw == 'فاتورة مشتريات' ||
      raw == 'فاتورة شراء';
  if (isGeneric) return items;

  final firstItem = items.split(RegExp(r'[،,]')).first.split('×').first.trim();
  if (firstItem.isNotEmpty && raw.contains(firstItem)) {
    return items;
  }
  return '$items · $raw';
}
