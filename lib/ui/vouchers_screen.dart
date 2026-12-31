import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:printing/printing.dart';
import 'package:url_launcher/url_launcher.dart';

import '../core/accounting.dart';
import '../core/desktop.dart';
import '../core/format.dart';
import '../core/models.dart';
import '../core/receipt_image.dart';
import '../core/theme.dart';
import '../core/whatsapp.dart';
import '../data/providers.dart';
import '../data/repository.dart';
import '../data/sync/subscription_guard.dart' show Feature;
import 'desktop_widgets.dart';
import 'trial_ui.dart' show featureNeedsStamp;
import 'voucher_doc.dart';
import 'widgets.dart';
import 'widgets/first_visit_tip.dart';
import '../core/l10n.dart';

class VouchersScreen extends ConsumerWidget {
  const VouchersScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final list = ref.watch(vouchersProvider);
    final accounts = ref.watch(allAccountsProvider).valueOrNull ?? [];
    final byId = {for (final a in accounts) a.id!: a};
    final isDesktop = isDesktopLayout(context);

    if (isDesktop) {
      return Column(
        children: [
          DesktopPageHeader(
            icon: Icons.receipt_long_rounded,
            title: 'السندات المالية والقيود',
            subtitle: 'إصدار واعتماد سندات القبض والصرف والتحويل والطباعة الرسمية',
            countLabel: list.valueOrNull != null
                ? '${list.valueOrNull!.length} سند'
                : null,
            actions: [
              FilledButton.icon(
                onPressed: () => openVoucherForm(context, ref),
                icon: const Icon(Icons.add_rounded, size: 18),
                label: Text(
                  context.tr('سند جديد'),
                  style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w800),
                ),
              ),
            ],
          ),
          const _DesktopVoucherFilterBar(),
          const SizedBox(height: 10),
          Expanded(
            child: list.when(
              skipLoadingOnReload: true,
              skipLoadingOnRefresh: true,
              loading: () => const Center(child: CircularProgressIndicator()),
              error: (e, _) => EmptyState(
                icon: Icons.error_outline,
                title: 'تعذّر تحميل السندات',
                message: '$e',
              ),
              data: (items) {
                if (items.isEmpty) {
                  return EmptyState(
                    icon: Icons.receipt_outlined,
                    title: 'لا توجد سندات',
                    message:
                        'ابدأ بأول سند قبض أو صرف لتوثيق دفعاتك بترقيم تلقائي وطباعة جاهزة.',
                    action: FilledButton.icon(
                      onPressed: () => openVoucherForm(context, ref),
                      icon: const Icon(Icons.add),
                      label: Text(context.tr('سند جديد')),
                    ),
                  );
                }
                final approvedReceipts = items
                    .where((v) =>
                        v.status == 'approved' &&
                        v.kind == VoucherKind.receipt)
                    .fold<double>(0, (s, v) => s + v.amount);
                final approvedPayments = items
                    .where((v) =>
                        v.status == 'approved' &&
                        v.kind == VoucherKind.payment)
                    .fold<double>(0, (s, v) => s + v.amount);
                final draftCount =
                    items.where((v) => v.status == 'draft').length;

                return Column(
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: DesktopHeroStatCard(
                            title: 'سندات القبض المعتمدة',
                            value: Fmt.money(approvedReceipts),
                            icon: Icons.arrow_downward_rounded,
                            color: AppColors.greenOf(context),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: DesktopHeroStatCard(
                            title: 'سندات الصرف المعتمدة',
                            value: Fmt.money(approvedPayments),
                            icon: Icons.arrow_upward_rounded,
                            color: AppColors.dangerOf(context),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: DesktopHeroStatCard(
                            title: 'مسودات قيد الاعتماد',
                            value: '$draftCount',
                            caption: 'من إجمالي ${items.length} سند',
                            icon: Icons.pending_actions_rounded,
                            color: AppColors.accentOf(context),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    Expanded(
                      child: DesktopDataTable(
                        shrinkWrap: false,
                        columns: const [
                          DesktopTableColumn(
                            label: 'رقم السند',
                            minWidth: 100,
                            flex: 1,
                          ),
                          DesktopTableColumn(
                            label: 'النوع',
                            minWidth: 105,
                            flex: 1,
                          ),
                          DesktopTableColumn(
                            label: 'الحساب / الطرف',
                            minWidth: 150,
                            flex: 2,
                          ),
                          DesktopTableColumn(
                            label: 'البيان',
                            minWidth: 170,
                            flex: 2,
                          ),
                          DesktopTableColumn(
                            label: 'التاريخ',
                            minWidth: 100,
                            flex: 1,
                          ),
                          DesktopTableColumn(
                            label: 'الحالة',
                            minWidth: 92,
                            flex: 1,
                            alignment: AlignmentDirectional.center,
                          ),
                          DesktopTableColumn(
                            label: 'المبلغ',
                            minWidth: 110,
                            flex: 1,
                            alignment: AlignmentDirectional.centerEnd,
                          ),
                        ],
                        rows: [
                          for (final v in items)
                            () {
                              final acc = byId[v.accountId];
                              final statusColor = switch (v.status) {
                                'approved' => AppColors.greenOf(context),
                                'cancelled' => AppColors.dangerOf(context),
                                _ => AppColors.accentOf(context),
                              };
                              return DesktopTableRowData(
                                onTap: () =>
                                    openVoucherPreview(context, ref, v),
                                cells: [
                                  Text(
                                    v.number,
                                    style: desktopTabularStyle(context,
                                        fontSize: 12.5,
                                        fontWeight: FontWeight.w900),
                                  ),
                                  Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Text(v.kind.icon,
                                          style:
                                              const TextStyle(fontSize: 14)),
                                      const SizedBox(width: 6),
                                      Flexible(
                                        child: Text(
                                          v.kind.label,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(
                                              fontSize: 12.5,
                                              fontWeight: FontWeight.w700),
                                        ),
                                      ),
                                    ],
                                  ),
                                  Text(
                                    acc?.name ?? '—',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                        fontSize: 13,
                                        fontWeight: FontWeight.w700),
                                  ),
                                  Text(
                                    v.statement.isEmpty ? '—' : v.statement,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                        fontSize: 12,
                                        color: AppColors.text2Of(context)),
                                  ),
                                  Text(
                                    Fmt.date(v.date),
                                    style: desktopTabularStyle(context,
                                        fontSize: 12,
                                        fontWeight: FontWeight.w600,
                                        color: AppColors.text3Of(context)),
                                  ),
                                  DesktopStatusBadge(
                                    label: v.statusLabel,
                                    color: statusColor,
                                  ),
                                  Text(
                                    '${Fmt.money(v.amount)} ${v.currency}',
                                    style: desktopTabularStyle(
                                      context,
                                      fontSize: 13,
                                      fontWeight: FontWeight.w900,
                                      color: AppColors.primaryOf(context),
                                    ),
                                  ),
                                ],
                              );
                            }(),
                        ],
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        ],
      );
    }

    return Column(
      children: [
        const _VoucherFilterBar(),
        const FirstVisitTip(
          tipId: 'vouchers',
          message: 'استخدم السندات لتوثيق القبض والصرف بترقيم تلقائي جاهز للطباعة.',
        ),
        // (قانون 2026-09-19) زر «سند جديد» صريح داخل الشاشة نفسها.
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 6, 14, 2),
          child: Align(
            alignment: AlignmentDirectional.centerStart,
            child: FilledButton.icon(
              onPressed: () => openVoucherForm(context, ref),
              icon: const Icon(Icons.add, size: 18),
              label: Text(context.tr('سند جديد')),
            ),
          ),
        ),
        Expanded(
          child: list.when(
            skipLoadingOnReload: true,
            skipLoadingOnRefresh: true,
            loading: () => const Center(child: CircularProgressIndicator()),
            error: (e, _) => EmptyState(
              icon: Icons.error_outline,
              title: 'تعذّر تحميل السندات',
              message: '$e',
            ),
            data: (items) {
              if (items.isEmpty) {
                return EmptyState(
                  icon: Icons.receipt_outlined,
                  title: 'لا توجد سندات',
                  message:
                      'ابدأ بأول سند قبض أو صرف لتوثيق دفعاتك بترقيم تلقائي وطباعة جاهزة.',
                  action: FilledButton.icon(
                    onPressed: () => openVoucherForm(context, ref),
                    icon: const Icon(Icons.add),
                    label: Text(context.tr('سند جديد')),
                  ),
                );
              }
              // (دفعة 58) سحب للأسفل = تحديث فوري للبيانات.
              return RefreshIndicator(
                onRefresh: () async => bump(ref),
                child: ListView.separated(
                  padding: const EdgeInsets.fromLTRB(14, 10, 14, 96),
                  itemCount: items.length,
                  separatorBuilder: (_, __) => const SizedBox(height: 10),
                  itemBuilder: (context, i) => _VoucherCard(
                    voucher: items[i],
                    account: byId[items[i].accountId],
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

class _DesktopVoucherFilterBar extends ConsumerStatefulWidget {
  const _DesktopVoucherFilterBar();

  @override
  ConsumerState<_DesktopVoucherFilterBar> createState() =>
      _DesktopVoucherFilterBarState();
}

class _DesktopVoucherFilterBarState
    extends ConsumerState<_DesktopVoucherFilterBar> {
  late final TextEditingController _q;

  @override
  void initState() {
    super.initState();
    _q = TextEditingController(text: ref.read(voucherFilterProvider).query);
  }

  @override
  void dispose() {
    _q.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final f = ref.watch(voucherFilterProvider);
    void set(VoucherFilter v) =>
        ref.read(voucherFilterProvider.notifier).state = v;

    return DesktopToolbar(
      searchField: SizedBox(
        height: 38,
        child: TextField(
          controller: _q,
          style: TextStyle(fontSize: 13, color: AppColors.textOf(context)),
          decoration: InputDecoration(
            hintText: context.tr('ابحث برقم السند أو الحساب أو البيان…'),
            prefixIcon: const Icon(Icons.search_rounded, size: 18),
            isDense: true,
          ),
          onChanged: (v) => set(f.copyWith(query: v)),
        ),
      ),
      filters: [
        Container(
          height: 36,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          decoration: BoxDecoration(
            color: AppColors.surface2Of(context),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: AppColors.borderOf(context)),
          ),
          child: DropdownButtonHideUnderline(
            child: DropdownButton<VoucherKind?>(
              value: f.kind,
              isDense: true,
              icon: const Icon(Icons.keyboard_arrow_down_rounded, size: 18),
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w700,
                color: AppColors.textOf(context),
              ),
              items: [
                DropdownMenuItem(value: null, child: Text(context.tr('كل الأنواع'))),
                for (final k in VoucherKind.values)
                  DropdownMenuItem(
                    value: k,
                    child: Text('${k.icon} ${k.label}'),
                  ),
              ],
              onChanged: (v) => v == null
                  ? set(f.copyWith(clearKind: true))
                  : set(f.copyWith(kind: v)),
            ),
          ),
        ),
        Container(
          height: 36,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          decoration: BoxDecoration(
            color: AppColors.surface2Of(context),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: AppColors.borderOf(context)),
          ),
          child: DropdownButtonHideUnderline(
            child: DropdownButton<String?>(
              value: f.status,
              isDense: true,
              icon: const Icon(Icons.keyboard_arrow_down_rounded, size: 18),
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w700,
                color: AppColors.textOf(context),
              ),
              items: [
                DropdownMenuItem(value: null, child: Text(context.tr('كل الحالات'))),
                DropdownMenuItem(value: 'approved', child: Text(context.tr('معتمد'))),
                DropdownMenuItem(value: 'draft', child: Text(context.tr('مسودة'))),
                DropdownMenuItem(value: 'cancelled', child: Text(context.tr('ملغى'))),
              ],
              onChanged: (v) => v == null
                  ? set(f.copyWith(clearStatus: true))
                  : set(f.copyWith(status: v)),
            ),
          ),
        ),
      ],
    );
  }
}

class _VoucherFilterBar extends ConsumerStatefulWidget {
  const _VoucherFilterBar();

  @override
  ConsumerState<_VoucherFilterBar> createState() => _VoucherFilterBarState();
}

class _VoucherFilterBarState extends ConsumerState<_VoucherFilterBar> {
  late final TextEditingController _q;

  @override
  void initState() {
    super.initState();
    _q = TextEditingController(text: ref.read(voucherFilterProvider).query);
  }

  @override
  void dispose() {
    _q.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final f = ref.watch(voucherFilterProvider);
    void set(VoucherFilter v) =>
        ref.read(voucherFilterProvider.notifier).state = v;

    return Container(
      color: AppColors.surfaceOf(context),
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
      child: Column(
        children: [
          TextField(
            controller: _q,
            decoration: InputDecoration(
              hintText: context.tr('ابحث برقم السند أو الحساب أو البيان...'),
              prefixIcon: const Icon(Icons.search),
              isDense: true,
            ),
            onChanged: (v) => set(f.copyWith(query: v)),
          ),
          const SizedBox(height: 10),
          SizedBox(
            height: 34,
            child: ListView(
              scrollDirection: Axis.horizontal,
              children: [
                _chip(
                  'كل الأنواع',
                  f.kind == null,
                  () => set(f.copyWith(clearKind: true)),
                ),
                for (final k in VoucherKind.values)
                  _chip(
                    '${k.icon} ${k.label}',
                    f.kind == k,
                    () => set(f.copyWith(kind: k)),
                  ),
                const SizedBox(width: 6),
                _chip(
                  'الكل',
                  f.status == null,
                  () => set(f.copyWith(clearStatus: true)),
                ),
                _chip(
                  'معتمد',
                  f.status == 'approved',
                  () => set(f.copyWith(status: 'approved')),
                ),
                _chip(
                  'مسودة',
                  f.status == 'draft',
                  () => set(f.copyWith(status: 'draft')),
                ),
                _chip(
                  'ملغى',
                  f.status == 'cancelled',
                  () => set(f.copyWith(status: 'cancelled')),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _chip(String label, bool active, VoidCallback onTap) => Padding(
        padding: const EdgeInsetsDirectional.only(end: 8),
        child: ChoiceChip(
          selected: active,
          onSelected: (_) => onTap(),
          label: Text(label),
        ),
      );
}

class _VoucherCard extends ConsumerWidget {
  final Voucher voucher;
  final Account? account;
  const _VoucherCard({required this.voucher, required this.account});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final statusColor = switch (voucher.status) {
      'approved' => AppColors.greenOf(context),
      'cancelled' => AppColors.dangerOf(context),
      _ => AppColors.accentOf(context),
    };

    return Card(
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: () => openVoucherPreview(context, ref, voucher),
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Row(
            children: [
              Container(
                width: 46,
                height: 46,
                decoration: BoxDecoration(
                  color: AppColors.primarySoftOf(context),
                  borderRadius: BorderRadius.circular(12),
                ),
                alignment: Alignment.center,
                child: Text(
                  voucher.kind.icon,
                  style: const TextStyle(fontSize: 20),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Text(
                          voucher.number,
                          style: const TextStyle(
                            fontWeight: FontWeight.w800,
                            fontSize: 15,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Pill(voucher.statusLabel, color: statusColor),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '${voucher.kind.label} · ${account?.name ?? '—'}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12.5,
                        color: AppColors.text2Of(context),
                      ),
                    ),
                    if (voucher.statement.isNotEmpty) ...[
                      const SizedBox(height: 2),
                      Text(
                        voucher.statement,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.5,
                          color: AppColors.text3Of(context),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Text(
                    Fmt.money(voucher.amount),
                    style: TextStyle(
                      fontWeight: FontWeight.w800,
                      fontSize: 15,
                      color: AppColors.primaryOf(context),
                    ),
                  ),
                  Text(
                    Fmt.date(voucher.date),
                    style: TextStyle(
                      fontSize: 10.5,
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
}

/// معاينة السند مع الاعتماد والطباعة والواتساب — نفس أزرار `previewVoucher`.
Future<void> openVoucherPreview(
  BuildContext context,
  WidgetRef ref,
  Voucher v,
) async {
  final repo = ref.read(repoProvider);
  final account = v.accountId == null ? null : await repo.account(v.accountId!);
  final items = v.txId == null
      ? const <InvoiceLine>[]
      : await repo.transactionItems(v.txId!);
  final currencies = await repo.currencies();
  final currency = currencies.firstWhere(
    (c) => c.code == v.currency,
    orElse: () => kDefaultCurrencies.first,
  );
  final settings = await repo.settings();
  final org = OrgInfo.fromSettings(settings);
  // (2026-09-22) زر الاعتماد يظهر فقط لمن يملك صلاحية approve_vouchers —
  // العضو بلا صلاحية لا يرى التحكم أصلاً (والفحص يبقى مطبقاً في Repo).
  final me = await ref.read(currentUserProvider.future);
  final canApprove = me?.can('approve_vouchers') ?? true;
  if (!context.mounted) return;
  // (دفعة 65-ب) المعاينة مطابقة تماماً لما يُطبع ويُشارَ: نفس الختم.
  final stamp = await featureNeedsStamp(ref, Feature.reportsExport);
  if (!context.mounted) return;

  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (_) => DraggableScrollableSheet(
      initialChildSize: .9,
      expand: false,
      builder: (context, scroll) => Column(
        children: [
          const SizedBox(height: 10),
          Text(
            'معاينة السند ${v.number}',
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: 8),
          const Divider(height: 1),
          Expanded(
            child: PdfPreview(
              build: (_) => buildVoucherPdf(
                v: v,
                account: account,
                currency: currency,
                org: org,
                items: items,
                stamp: stamp,
              ),
              allowSharing: true,
              allowPrinting: true,
              canChangePageFormat: false,
              canChangeOrientation: false,
              canDebug: false,
              pdfFileName: 'voucher-${v.number}.pdf',
            ),
          ),
          SafeArea(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Row(
                children: [
                  if (v.status != 'approved' && canApprove)
                    Expanded(
                      child: FilledButton.icon(
                        onPressed: () async {
                          try {
                            // يتطلب صلاحية approve_vouchers — تُفحص في Repo، ويولّد القيد المالي المرتبط تلقائياً.
                            await repo.saveVoucher(
                              v.copyWith(status: 'approved'),
                            );
                          } on AccountCreditSuspendedException catch (e) {
                            if (context.mounted) {
                              showSnack(context, e.message, error: true);
                            }
                            return;
                          } catch (e) {
                            if (context.mounted) {
                              showSnack(
                                context,
                                e is StateError ? e.message : '$e',
                                error: true,
                              );
                            }
                            return;
                          }
                          bump(ref);
                          if (context.mounted) {
                            Navigator.pop(context);
                            showSnack(
                                context, 'تم اعتماد السند وترحيل الأثر المالي ✅');
                          }
                        },
                        icon: const Icon(Icons.verified_outlined),
                        label: Text(context.tr('اعتماد')),
                      ),
                    ),
                  if (v.status == 'approved' && canApprove)
                    Expanded(
                      child: OutlinedButton.icon(
                        style: OutlinedButton.styleFrom(
                          foregroundColor: AppColors.dangerOf(context),
                          side: BorderSide(color: AppColors.dangerOf(context)),
                        ),
                        onPressed: () async {
                          try {
                            await repo.saveVoucher(
                              v.copyWith(status: 'cancelled'),
                            );
                          } catch (e) {
                            if (context.mounted) {
                              showSnack(context, '$e', error: true);
                            }
                            return;
                          }
                          bump(ref);
                          if (context.mounted) {
                            Navigator.pop(context);
                            showSnack(
                                context, 'تم إلغاء السند وعكس القيد المالي المرتبط');
                          }
                        },
                        icon: const Icon(Icons.cancel_outlined),
                        label: Text(context.tr('إلغاء السند')),
                      ),
                    ),
                  if (canApprove) const SizedBox(width: 10),
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: () async {
                        final number = Fmt.waNumber(
                          account?.contactNumber ?? '',
                        );
                        if (number.isEmpty) {
                          showSnack(
                            context,
                            'لا يوجد رقم واتساب للحساب',
                            error: true,
                          );
                          return;
                        }
                        final text = voucherText(
                          v: v,
                          account: account,
                          currency: currency,
                          orgName: org.name,
                          items: items,
                        );
                        try {
                          final imgPath = await buildReceiptImage(
                            ReceiptData.fromVoucher(
                              v: v,
                              account: account,
                              currency: currency,
                              settings: settings,
                              items: items,
                            ),
                          );
                          final installed = await WhatsApp.installed();
                          String? pkg;
                          if (installed.contains('com.whatsapp.w4b')) {
                            pkg = 'com.whatsapp.w4b';
                          }
                          final res = await WhatsApp.send(
                            phone: account?.contactNumber ?? '',
                            text: text,
                            imagePath: imgPath,
                            package: pkg,
                          );
                          if (res == WaResult.ok) return;
                        } catch (_) {}
                        final uri = Uri.parse(
                          'https://wa.me/$number?text=${Uri.encodeComponent(text)}',
                        );
                        await launchUrl(
                          uri,
                          mode: LaunchMode.externalApplication,
                        );
                      },
                      icon: const Icon(Icons.chat_outlined),
                      label: Text(context.tr('واتساب')),
                    ),
                  ),
                  const SizedBox(width: 10),
                  IconButton.filledTonal(
                    tooltip: context.tr('حذف'),
                    onPressed: () async {
                      final ok = await confirmDialog(
                        context,
                        title: 'حذف السند',
                        message: 'سيُنقل السند ${v.number} إلى سلة المهملات.',
                        danger: true,
                      );
                      if (ok && v.id != null) {
                        await repo.deleteVoucher(v.id!);
                        bump(ref);
                        if (context.mounted) Navigator.pop(context);
                      }
                    },
                    icon: Icon(
                      Icons.delete_outline,
                      color: AppColors.dangerOf(context),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    ),
  );
}

/// نموذج إنشاء سند جديد.
Future<void> openVoucherForm(BuildContext context, WidgetRef ref) =>
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (ctx) {
        final kb = MediaQuery.viewInsetsOf(ctx).bottom;
        final h = MediaQuery.sizeOf(ctx).height;
        final maxH = (h - kb - 24).clamp(260.0, h * 0.76);
        return Padding(
          padding: EdgeInsets.only(bottom: kb),
          child: ConstrainedBox(
            constraints: BoxConstraints(maxHeight: maxH),
            child: const _VoucherForm(),
          ),
        );
      },
    );

class _VoucherForm extends ConsumerStatefulWidget {
  const _VoucherForm();

  @override
  ConsumerState<_VoucherForm> createState() => _VoucherFormState();
}

class _VoucherFormState extends ConsumerState<_VoucherForm> {
  final _formKey = GlobalKey<FormState>();
  final _amount = TextEditingController();
  final _rate = TextEditingController(text: '1');
  final _statement = TextEditingController();
  final _notes = TextEditingController();

  VoucherKind _kind = VoucherKind.receipt;
  int? _accountId;
  int? _toAccountId;
  String _currency = 'YER';
  DateTime _date = DateTime.now();
  List<Account> _accounts = [];
  List<CurrencyDef> _currencies = [];
  List<Cashbox> _cashboxes = [];
  int? _cashboxId;
  Map<int, double> _balances = {};
  bool _loading = true;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Account? _findAccount(int? id) {
    if (id == null) return null;
    for (final a in _accounts) {
      if (a.id == id) return a;
    }
    return null;
  }

  double _rateOfCode(String code) {
    final norm = code.trim().toUpperCase();
    for (final c in _currencies) {
      if (c.code.trim().toUpperCase() == norm) {
        return (c.rate.isFinite && c.rate > 0) ? c.rate : 1.0;
      }
    }
    return 1.0;
  }

  void _syncTransferDefaults() {
    if (_accounts.length >= 2) {
      if (_toAccountId == null || _toAccountId == _accountId) {
        _toAccountId = _accounts
            .firstWhere((a) => a.id != _accountId, orElse: () => _accounts.first)
            .id;
      }
    } else {
      _toAccountId = null;
    }
    final fromAcc = _findAccount(_accountId);
    final toAcc = _findAccount(_toAccountId);
    if (fromAcc != null &&
        toAcc != null &&
        fromAcc.currency.trim().isNotEmpty &&
        toAcc.currency.trim().isNotEmpty &&
        fromAcc.currency.toUpperCase() != toAcc.currency.toUpperCase()) {
      final ratio = _rateOfCode(fromAcc.currency) / _rateOfCode(toAcc.currency);
      _rate.text = ratio.toStringAsFixed(4).replaceFirst(RegExp(r'\.?0+$'), '');
    } else {
      _rate.text = '1';
    }
  }

  Future<void> _load() async {
    final repo = ref.read(repoProvider);
    final accs = await repo.accounts(includeArchived: true);
    final curs = await repo.currencies();
    final st = await repo.settings();
    final bals = await repo.allBalances(accs);
    var cbs = const <Cashbox>[];
    try {
      cbs = await repo.cashboxes();
    } catch (_) {}
    if (!mounted) return;
    setState(() {
      _accounts = accs;
      _currencies = curs;
      _cashboxes = cbs;
      _balances = bals;
      _accountId = accs.isNotEmpty ? accs.first.id : null;
      final firstCur = accs.isNotEmpty ? accs.first.currency.trim() : '';
      _currency = firstCur.isNotEmpty ? firstCur : (st['defaultCurrency'] ?? 'YER');
      _syncTransferDefaults();
      final defNotes = st['defaultVoucherNotes']?.trim();
      if (defNotes != null && defNotes.isNotEmpty && _notes.text.isEmpty) {
        _notes.text = defNotes;
      }
      _loading = false;
    });
  }

  @override
  void dispose() {
    _amount.dispose();
    _rate.dispose();
    _statement.dispose();
    _notes.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (!_formKey.currentState!.validate()) return;
    final amount = Fmt.parseAmount(_amount.text);
    if (amount == null || amount <= 0) {
      showSnack(context, 'أدخل مبلغًا صحيحًا', error: true);
      return;
    }
    final isTransfer = _kind == VoucherKind.transfer;
    if (isTransfer) {
      if (_accounts.length < 2 ||
          _accountId == null ||
          _toAccountId == null ||
          _toAccountId == _accountId) {
        showSnack(
          context,
          'يتطلب سند التحويل اختيار حسابين مختلفين (المصدر والوجهة).',
          error: true,
        );
        return;
      }
      final rateVal = Fmt.parseAmount(_rate.text);
      if (rateVal == null || rateVal <= 0) {
        showSnack(context, 'أدخل سعر صرف صحيحًا أكبر من صفر.', error: true);
        return;
      }
    }
    final selAcc = _findAccount(_accountId);
    final effectiveCurrency =
        (selAcc != null && selAcc.currency.trim().isNotEmpty)
            ? selAcc.currency.trim()
            : _currency;

    setState(() => _saving = true);
    try {
      final repo = ref.read(repoProvider);
      final number = await repo.nextVoucherNumber(_kind);
      final now = DateTime.now();
      final me = await repo.activeShiftOperatorUser();
      var statementText = _statement.text.trim();
      var notesText = _notes.text.trim();
      if (isTransfer) {
        final toAcc = _findAccount(_toAccountId);
        if (statementText.isEmpty && selAcc != null && toAcc != null) {
          statementText = 'تحويل من ${selAcc.name} إلى ${toAcc.name}';
        }
        final rateVal = Fmt.parseAmount(_rate.text) ?? 1.0;
        final tags = <String>[
          '[TRANSFER_TO:$_toAccountId]',
          if ((rateVal - 1.0).abs() > 1e-9) '[TRANSFER_RATE:$rateVal]',
        ].join(' ');
        notesText = notesText.isEmpty ? tags : '$notesText\n$tags';
      }
      final v = Voucher(
        number: number,
        kind: _kind,
        accountId: _accountId,
        amount: amount,
        currency: effectiveCurrency,
        statement: statementText,
        notes: notesText,
        cashboxId: isTransfer ? null : _cashboxId,
        status: 'draft',
        date: _date,
        createdByUserId: me?.id,
        cashierName: me?.name ?? '',
        createdAt: now,
        updatedAt: now,
      );
      final id = await repo.saveVoucher(v);
      bump(ref);
      if (!mounted) return;
      Navigator.pop(context);
      showSnack(context, 'تم إنشاء السند $number ✅');
      await openVoucherPreview(context, ref, v.copyWith(id: id));
    } on AccountCreditSuspendedException catch (e) {
      if (mounted) {
        showSnack(context, e.message, error: true);
      }
    } catch (e) {
      if (mounted) {
        showSnack(
          context,
          e is StateError ? e.message : 'تعذّر حفظ السند: $e',
          error: true,
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return const SizedBox(
        height: 240,
        child: Center(child: CircularProgressIndicator()),
      );
    }
    if (_accounts.isEmpty) {
      return const Padding(
        padding: EdgeInsets.all(24),
        child: EmptyState(
          icon: Icons.person_off_outlined,
          title: 'لا توجد حسابات',
          message: 'أضف حسابًا أولًا قبل إنشاء سند.',
        ),
      );
    }

    return DraggableScrollableSheet(
      initialChildSize: .9,
      expand: false,
      builder: (context, scroll) => Column(
        children: [
          const SizedBox(height: 12),
          Text(context.tr('🧾 سند جديد'), style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: 10),
          const Divider(height: 1),
          Expanded(
            child: Form(
              key: _formKey,
              child: ListView(
                controller: scroll,
                padding: const EdgeInsets.fromLTRB(18, 16, 18, 24),
                children: [
                  const SectionTitle('نوع السند'),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: VoucherKind.values
                        .map(
                          (k) => ChoiceChip(
                            selected: _kind == k,
                            onSelected: (_) => setState(() {
                              _kind = k;
                              if (k == VoucherKind.transfer) {
                                _syncTransferDefaults();
                              }
                            }),
                            avatar: Text(k.icon),
                            label: Text(k.label),
                          ),
                        )
                        .toList(),
                  ),
                  const SizedBox(height: 16),
                  DropdownButtonFormField<int>(
                    initialValue: _accountId,
                    isExpanded: true,
                    decoration: InputDecoration(
                      labelText: _kind == VoucherKind.transfer
                          ? 'من حساب (المصدر)'
                          : 'الحساب',
                      prefixIcon: const Icon(Icons.person_outline),
                    ),
                    items: _accounts
                        .map(
                          (a) => DropdownMenuItem(
                            value: a.id,
                            child: Text(
                              '${a.kind.icon}  ${a.name} (${a.currency})',
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        )
                        .toList(),
                    onChanged: (v) {
                      final sel = _findAccount(v);
                      setState(() {
                        _accountId = v;
                        if (sel != null && sel.currency.trim().isNotEmpty) {
                          _currency = sel.currency.trim();
                        }
                        if (_kind == VoucherKind.transfer) {
                          _syncTransferDefaults();
                        }
                      });
                    },
                    validator: (v) => v == null ? 'اختر الحساب' : null,
                  ),
                  if (_kind == VoucherKind.transfer) ...[
                    const SizedBox(height: 12),
                    if (_accounts.length < 2)
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 8),
                        decoration: BoxDecoration(
                          color: Colors.orange.withValues(alpha: 0.1),
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(
                            color: Colors.orange.withValues(alpha: 0.4),
                          ),
                        ),
                        child: const Text(
                          'يلزم وجود حسابين على الأقل لإجراء سند تحويل بين الحسابات.',
                          style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700),
                        ),
                      )
                    else ...[
                      DropdownButtonFormField<int>(
                        key: ValueKey('voucher_to_${_toAccountId ?? 0}'),
                        initialValue: _accounts.any((a) => a.id == _toAccountId)
                            ? _toAccountId
                            : null,
                        isExpanded: true,
                        decoration: InputDecoration(
                          labelText: context.tr('إلى حساب (الوجهة)'),
                          prefixIcon: const Icon(Icons.swap_horiz_rounded),
                        ),
                        items: _accounts
                            .where((a) => a.id != _accountId)
                            .map(
                              (a) => DropdownMenuItem(
                                value: a.id,
                                child: Text(
                                  '${a.kind.icon}  ${a.name} (${a.currency})',
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            )
                            .toList(),
                        onChanged: (v) => setState(() {
                          _toAccountId = v;
                          _syncTransferDefaults();
                        }),
                        validator: (v) {
                          if (_kind != VoucherKind.transfer) return null;
                          if (v == null || v == _accountId) {
                            return 'اختر حساب الوجهة (مختلفاً عن المصدر)';
                          }
                          return null;
                        },
                      ),
                      if (() {
                        final f = _findAccount(_accountId);
                        final t = _findAccount(_toAccountId);
                        return f != null &&
                            t != null &&
                            f.currency.toUpperCase() != t.currency.toUpperCase();
                      }()) ...[
                        const SizedBox(height: 10),
                        TextFormField(
                          controller: _rate,
                          keyboardType: const TextInputType.numberWithOptions(
                              decimal: true),
                          decoration: InputDecoration(
                            labelText: context.tr('سعر التحويل إلى عملة الوجهة'),
                            prefixIcon: const Icon(Icons.currency_exchange_rounded),
                          ),
                          validator: (v) {
                            if (_kind != VoucherKind.transfer) return null;
                            final r = Fmt.parseAmount(v ?? '');
                            return (r == null || r <= 0)
                                ? 'سعر صرف غير صالح'
                                : null;
                          },
                        ),
                      ],
                    ],
                  ],
                  if (_kind != VoucherKind.transfer &&
                      (_kind == VoucherKind.receipt ||
                          _kind == VoucherKind.payment) &&
                      _cashboxes.length > 1) ...[
                    const SizedBox(height: 12),
                    DropdownButtonFormField<int?>(
                      key: ValueKey('voucher_cb_${_cashboxId ?? 0}_${_cashboxes.length}'),
                      initialValue: _cashboxes.any((c) => c.id == _cashboxId)
                          ? _cashboxId
                          : null,
                      isExpanded: true,
                      decoration: InputDecoration(
                        labelText: context.tr('الصندوق / الخزينة'),
                        prefixIcon: const Icon(Icons.account_balance_wallet_outlined),
                      ),
                      items: [
                        DropdownMenuItem<int?>(
                          value: null,
                          child: Text(
                            context.tr('تلقائي (الصندوق الافتراضي)'),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        for (final c in _cashboxes)
                          DropdownMenuItem<int?>(
                            value: c.id,
                            child: Text(
                              '${c.name} (${c.currency})',
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                      ],
                      onChanged: (v) => setState(() => _cashboxId = v),
                    ),
                  ],
                  if (_kind == VoucherKind.debit &&
                      _accounts.any((a) =>
                          a.id == _accountId &&
                          a.kind != AccountKind.supplier &&
                          a.isSuspended)) ...[
                    const SizedBox(height: 10),
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 10, vertical: 8),
                      decoration: BoxDecoration(
                        color: AppColors.dangerOf(context)
                            .withValues(alpha: 0.08),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                          color: AppColors.dangerOf(context)
                              .withValues(alpha: 0.35),
                        ),
                      ),
                      child: Row(
                        children: [
                          Icon(
                            Icons.block_rounded,
                            size: 18,
                            color: AppColors.dangerOf(context),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              'هذا الحساب موقوف عن البيع الآجل؛ لن يتمكن النظام من اعتماد سند قيد مدين له قبل إعادة التفعيل.',
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w700,
                                color: AppColors.dangerOf(context),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                  if (_kind == VoucherKind.debit)
                    () {
                      final acc = _findAccount(_accountId);
                      final limit = acc?.creditLimit ?? 0;
                      if (acc == null ||
                          acc.kind == AccountKind.supplier ||
                          limit <= 0) {
                        return const SizedBox.shrink();
                      }
                      final bal = _balances[acc.id] ?? 0.0;
                      final entered = Fmt.parseAmount(_amount.text) ?? 0.0;
                      final projected = bal + entered;
                      final exceeds = projected > limit + 0.0001;
                      return Padding(
                        padding: const EdgeInsets.only(top: 10),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 10, vertical: 8),
                          decoration: BoxDecoration(
                            color: (exceeds
                                    ? AppColors.dangerOf(context)
                                    : Colors.amber.shade700)
                                .withValues(alpha: 0.08),
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(
                              color: (exceeds
                                      ? AppColors.dangerOf(context)
                                      : Colors.amber.shade700)
                                  .withValues(alpha: 0.35),
                            ),
                          ),
                          child: Text(
                            exceeds
                                ? '⚠️ المبلغ يتجاوز حد الائتمان (${Fmt.money(limit)}) — الرصيد الحالي ${Fmt.money(bal)} — المتوقع ${Fmt.money(projected)}. لن يُعتمد السند.'
                                : 'حد الائتمان: ${Fmt.money(limit)} · الرصيد الحالي: ${Fmt.money(bal)}',
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w700,
                              color: exceeds
                                  ? AppColors.dangerOf(context)
                                  : Colors.amber.shade900,
                            ),
                          ),
                        ),
                      );
                    }(),
                  const SizedBox(height: 14),
                  Row(
                    children: [
                      Expanded(
                        flex: 3,
                        child: TextFormField(
                          controller: _amount,
                          keyboardType: const TextInputType.numberWithOptions(
                            decimal: true,
                          ),
                          // فواصل آلاف حية أثناء الكتابة.
                          inputFormatters: const [ThousandsFormatter()],
                          onChanged: (_) {
                            if (_kind == VoucherKind.debit) setState(() {});
                          },
                          decoration: InputDecoration(
                            labelText: context.tr('المبلغ *'),
                            prefixIcon: const Icon(Icons.payments_outlined),
                          ),
                          validator: (v) {
                            final n = Fmt.parseAmount(v ?? '');
                            return (n == null || n <= 0)
                                ? 'مبلغ غير صالح'
                                : null;
                          },
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        flex: 2,
                        child: () {
                          final accCur =
                              _findAccount(_accountId)?.currency.trim() ?? '';
                          final lockedToAccount = accCur.isNotEmpty;
                          final curVal =
                              _currencies.any((c) => c.code == _currency)
                                  ? _currency
                                  : _currencies.first.code;
                          return DropdownButtonFormField<String>(
                            key: ValueKey('voucher_cur_$curVal'),
                            initialValue: curVal,
                            isExpanded: true,
                            decoration: InputDecoration(
                              labelText: lockedToAccount
                                  ? 'العملة (الحساب)'
                                  : 'العملة',
                            ),
                            items: _currencies
                                .map(
                                  (c) => DropdownMenuItem(
                                    value: c.code,
                                    child: Text(
                                      c.symbol,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                )
                                .toList(),
                            onChanged: lockedToAccount
                                ? null
                                : (v) =>
                                    setState(() => _currency = v ?? _currency),
                          );
                        }(),
                      ),
                    ],
                  ),
                  AmountWords(controller: _amount),
                  const SizedBox(height: 14),
                  InkWell(
                    borderRadius: BorderRadius.circular(12),
                    onTap: () async {
                      final d = await showDatePicker(
                        context: context,
                        initialDate: _date,
                        firstDate: DateTime(2015),
                        lastDate: DateTime(2100),
                        locale: const Locale('ar'),
                      );
                      if (d != null) setState(() => _date = d);
                    },
                    child: InputDecorator(
                      decoration: InputDecoration(
                        labelText: context.tr('التاريخ'),
                        prefixIcon: const Icon(Icons.event_outlined),
                      ),
                      child: Text(
                        Fmt.date(_date),
                        style: const TextStyle(fontWeight: FontWeight.w700),
                      ),
                    ),
                  ),
                  const SizedBox(height: 14),
                  TextFormField(
                    controller: _statement,
                    maxLines: 2,
                    decoration: InputDecoration(
                      labelText: context.tr('بيان السند / وصف العملية'),
                      prefixIcon: const Icon(Icons.notes_outlined),
                    ),
                  ),
                  const SizedBox(height: 14),
                  TextFormField(
                    controller: _notes,
                    maxLines: 2,
                    decoration: InputDecoration(
                      labelText: context.tr('ملاحظات إضافية'),
                      prefixIcon: const Icon(Icons.sticky_note_2_outlined),
                    ),
                  ),
                  const SizedBox(height: 8),
                ],
              ),
            ),
          ),
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
              child: SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  onPressed: _saving ? null : _save,
                  icon: const Icon(Icons.visibility_outlined),
                  label: Text(_saving ? 'جارٍ الحفظ...' : 'معاينة وحفظ'),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
