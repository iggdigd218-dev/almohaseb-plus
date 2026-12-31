import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/accounting_settings.dart';
import '../../core/diagnostic_logger.dart';
import '../../core/models.dart';
import '../../core/theme.dart';
import '../../data/providers.dart';
import '../widgets.dart' show showSnack;
import '../../core/l10n.dart';

/// صف إعداد نظيف ومختصر (العنوان + القيمة الحالية) متوافق مع الوضعين النهاري الأبيض والليلي.
class _CompactSettingTile extends StatelessWidget {
  final IconData icon;
  final String title;
  final String value;
  final VoidCallback? onTap;
  final bool enabled;

  const _CompactSettingTile({
    required this.icon,
    required this.title,
    required this.value,
    this.onTap,
    this.enabled = true,
  });

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return ListTile(
      enabled: enabled,
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 2),
      leading: Icon(
        icon,
        size: 20,
        color: isDark ? Colors.white70 : const Color(0xFF475569),
      ),
      title: Text(
        title,
        style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
      ),
      trailing: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 165),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: Text(
                value,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12.5,
                  color: AppColors.text2Of(context),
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
      onTap: enabled ? onTap : null,
    );
  }
}

class _SectionCard extends StatelessWidget {
  final String title;
  final List<Widget> children;

  const _SectionCard({
    required this.title,
    required this.children,
  });

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bg = isDark ? AppColors.dSurface : Colors.white;
    final border = isDark ? AppColors.borderOf(context) : const Color(0xFFE2E8F0);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 14, 4, 6),
          child: Text(
            title,
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w700,
              color: AppColors.text2Of(context),
            ),
          ),
        ),
        Container(
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: border),
          ),
          child: Column(
            children: [
              for (int i = 0; i < children.length; i++) ...[
                if (i > 0) Divider(height: 1, color: border),
                children[i],
              ],
            ],
          ),
        ),
      ],
    );
  }
}

Future<void> _saveSynced(
  BuildContext context,
  WidgetRef ref,
  String key,
  String value,
) async {
  try {
    await ref.read(repoProvider).setSyncedSetting(key, value);
    bump(ref);
  } catch (e, st) {
    DiagnosticLogger.instance.recordError(
      'settings.save_synced',
      e,
      stackTrace: st,
    );
    if (context.mounted) {
      showSnack(context, context.tr('تعذّر حفظ الإعداد: $e', 'Failed to save setting: $e'), error: true);
    }
  }
}

Future<String?> _promptTextDialog(
  BuildContext context, {
  required String title,
  required String label,
  required String initialValue,
  String? hint,
  TextInputType keyboardType = TextInputType.text,
  int maxLines = 1,
}) async {
  final ctrl = TextEditingController(text: initialValue);
  final result = await showDialog<String>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(title),
      content: TextField(
        controller: ctrl,
        autofocus: true,
        keyboardType: keyboardType,
        maxLines: maxLines,
        decoration: InputDecoration(
          labelText: label,
          hintText: hint,
          border: const OutlineInputBorder(),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx),
          child: Text(ctx.tr('إلغاء', 'Cancel')),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
          child: Text(ctx.tr('حفظ', 'Save')),
        ),
      ],
    ),
  );
  ctrl.dispose();
  return result;
}

/// أقسام إعدادات الفواتير والبيع الإضافية (PR-D — البند أ/1).
///
/// تُعرض داخل صفحة «الفواتير والبيع» وتعيد استخدام `voucherFooter` و`pos.master_pin`
/// دون تكرار مفاتيح.
class InvoiceSettingsSections extends ConsumerWidget {
  final Map<String, String> settings;
  final bool enabled;

  const InvoiceSettingsSections({
    super.key,
    required this.settings,
    this.enabled = true,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final cfg = AccountingSettingsConfig.fromMap(settings);
    final previewRef = formatInvoiceNumber(
      seq: cfg.invoiceStartNumber,
      invoicePrefix: cfg.invoicePrefix,
      yearlyReset: cfg.invoiceYearlyReset,
      year: DateTime.now().year,
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 1) ترقيم الفواتير والسندات
        _SectionCard(
          title: context.tr('ترقيم الفواتير والسندات', 'Invoice & Voucher Numbering'),
          children: [
            _CompactSettingTile(
              icon: Icons.tag_rounded,
              title: context.tr('بادئة الترقيم', 'Numbering Prefix'),
              value: cfg.invoicePrefix.isEmpty ? context.tr('بدون بادئة ($previewRef)', 'No prefix ($previewRef)') : '${cfg.invoicePrefix} ($previewRef)',
              enabled: enabled,
              onTap: () async {
                final v = await _promptTextDialog(
                  context,
                  title: context.tr('بادئة رقم الفاتورة', 'Invoice Number Prefix'),
                  label: context.tr('البادئة (مثال: INV-)', 'Prefix (e.g. INV-)'),
                  initialValue: cfg.invoicePrefix,
                  hint: context.tr('اتركه فارغاً للترقيم الرقمي فقط', 'Leave blank for numeric numbering only'),
                );
                if (v == null || !context.mounted) return;
                await _saveSynced(
                  context,
                  ref,
                  kSettingInvoicePrefix,
                  sanitizeInvoicePrefix(v),
                );
              },
            ),
            _CompactSettingTile(
              icon: Icons.format_list_numbered_rounded,
              title: context.tr('رقم البداية', 'Starting Number'),
              value: '${cfg.invoiceStartNumber}',
              enabled: enabled,
              onTap: () async {
                final v = await _promptTextDialog(
                  context,
                  title: context.tr('رقم بداية الفواتير الجديدة', 'New Invoices Start Number'),
                  label: context.tr('عدد صحيح موجب (1 أو أكثر)', 'Positive integer (1 or more)'),
                  initialValue: '${cfg.invoiceStartNumber}',
                  keyboardType: TextInputType.number,
                );
                if (v == null || !context.mounted) return;
                final parsed = parseInvoiceStartNumber(v);
                await _saveSynced(
                  context,
                  ref,
                  kSettingInvoiceStartNumber,
                  '$parsed',
                );
              },
            ),
            SwitchListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 14),
              secondary: const Icon(Icons.event_repeat_rounded, size: 20),
              title: Text(
                context.tr('إعادة الترقيم سنوياً', 'Reset Numbering Yearly'),
                style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
              ),
              value: cfg.invoiceYearlyReset,
              onChanged: !enabled
                  ? null
                  : (v) async {
                      await _saveSynced(
                        context,
                        ref,
                        kSettingInvoiceYearlyReset,
                        v ? '1' : '0',
                      );
                    },
            ),
          ],
        ),

        // 2) الضريبة والتسجيل التجاري
        _SectionCard(
          title: context.tr('الضريبة والتسجيل التجاري', 'Tax & Commercial Registration'),
          children: [
            SwitchListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 14),
              secondary: const Icon(Icons.percent_rounded, size: 20),
              title: Text(
                context.tr('تفعيل احتساب الضريبة افتراضياً', 'Enable Tax Calculation by Default'),
                style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
              ),
              value: cfg.taxEnabled,
              onChanged: !enabled
                  ? null
                  : (v) async {
                      await _saveSynced(
                        context,
                        ref,
                        kSettingTaxEnabled,
                        v ? '1' : '0',
                      );
                    },
            ),
            _CompactSettingTile(
              icon: Icons.calculate_outlined,
              title: context.tr('نسبة الضريبة %', 'Tax Rate %'),
              value: cfg.taxEnabled
                  ? '${cfg.taxDefaultRate.toStringAsFixed(cfg.taxDefaultRate % 1 == 0 ? 0 : 2)}%'
                  : context.tr('معطّلة (0%)', 'Disabled (0%)'),
              enabled: enabled,
              onTap: () async {
                final v = await _promptTextDialog(
                  context,
                  title: context.tr('نسبة الضريبة الافتراضية', 'Default Tax Rate'),
                  label: context.tr('النسبة المئوية (0 إلى 100)', 'Percentage (0 to 100)'),
                  initialValue: cfg.taxDefaultRate == 0
                      ? '0'
                      : cfg.taxDefaultRate.toString(),
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                );
                if (v == null || !context.mounted) return;
                final rate = parseTaxRatePct(v);
                await _saveSynced(context, ref, kSettingTaxDefaultRate, '$rate');
              },
            ),
            _CompactSettingTile(
              icon: Icons.badge_outlined,
              title: context.tr('الرقم الضريبي / السجل التجاري', 'Tax ID / Commercial Register'),
              value: cfg.taxRegistrationNo.isEmpty ? context.tr('غير محدد', 'Not set') : cfg.taxRegistrationNo,
              enabled: enabled,
              onTap: () async {
                final v = await _promptTextDialog(
                  context,
                  title: context.tr('الرقم الضريبي / السجل التجاري', 'Tax ID / Commercial Register'),
                  label: context.tr('الرقم الرسمي', 'Official Number'),
                  initialValue: cfg.taxRegistrationNo,
                );
                if (v == null || !context.mounted) return;
                await _saveSynced(context, ref, kSettingTaxRegistrationNo, v);
              },
            ),
          ],
        ),

        // 3) خيارات الطباعة والتذييل
        _SectionCard(
          title: context.tr('خيارات الطباعة والتذييل', 'Printing & Footer Options'),
          children: [
            _CompactSettingTile(
              icon: Icons.print_outlined,
              title: context.tr('مقاس ورق الطباعة الافتراضي', 'Default Print Paper Size'),
              value: paperSizeLabelAr(cfg.printPaperSize, isEn: context.l10n.isEn),
              enabled: enabled,
              onTap: () async {
                final picked = await showDialog<String>(
                  context: context,
                  builder: (ctx) => SimpleDialog(
                    title: Text(ctx.tr('مقاس ورق الطباعة', 'Print Paper Size')),
                    children: [
                      for (final size in kPrintPaperSizes)
                        SimpleDialogOption(
                          onPressed: () => Navigator.pop(ctx, size),
                          child: Row(
                            children: [
                              Icon(
                                size == cfg.printPaperSize
                                    ? Icons.radio_button_checked
                                    : Icons.radio_button_off,
                                size: 18,
                                color: AppColors.primaryOf(ctx),
                              ),
                              const SizedBox(width: 10),
                              Text(paperSizeLabelAr(size, isEn: ctx.l10n.isEn)),
                            ],
                          ),
                        ),
                    ],
                  ),
                );
                if (picked == null || !context.mounted) return;
                await _saveSynced(context, ref, kSettingPrintPaperSize, picked);
              },
            ),
            SwitchListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 14),
              secondary: const Icon(Icons.flash_on_outlined, size: 20),
              title: Text(
                context.tr('الطباعة التلقائية بعد البيع', 'Auto-Print After Sale'),
                style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
              ),
              value: cfg.printAutoAfterSale,
              onChanged: !enabled
                  ? null
                  : (v) async {
                      await _saveSynced(
                        context,
                        ref,
                        kSettingPrintAutoAfterSale,
                        v ? '1' : '0',
                      );
                    },
            ),
            _CompactSettingTile(
              icon: Icons.notes_outlined,
              title: context.tr('تذييل الفواتير والسندات', 'Invoices & Vouchers Footer'),
              value: cfg.voucherFooter.isEmpty ? context.tr('غير محدد', 'Not set') : cfg.voucherFooter,
              enabled: enabled,
              onTap: () async {
                final v = await _promptTextDialog(
                  context,
                  title: context.tr('تذييل الفواتير والسندات', 'Invoices & Vouchers Footer'),
                  label: context.tr('النص أسفل المستند المطبوع', 'Text at bottom of printed document'),
                  initialValue: cfg.voucherFooter,
                  maxLines: 2,
                );
                if (v == null || !context.mounted) return;
                // يعيد استخدام المفتاح القائم voucherFooter دون تكرار.
                await _saveSynced(context, ref, kSettingVoucherFooter, v);
              },
            ),
          ],
        ),

        // 4) سقف خصم الكاشير بدون رمز مشرف
        _SectionCard(
          title: context.tr('سقف خصم الكاشير', 'Cashier Discount Limit'),
          children: [
            _CompactSettingTile(
              icon: Icons.discount_outlined,
              title: context.tr('الحد الأقصى للخصم بدون مشرف', 'Max Discount Without Supervisor'),
              value: cfg.maxCashierDiscountPct >= 100
                  ? context.tr('غير مقيد (100%)', 'Unlimited (100%)')
                  : '${cfg.maxCashierDiscountPct.toStringAsFixed(cfg.maxCashierDiscountPct % 1 == 0 ? 0 : 1)}% ${cfg.hasPosMasterPin ? context.tr('(محمي برمز)', '(PIN Protected)') : context.tr('(بلا رمز)', '(No PIN)')}',
              enabled: enabled,
              onTap: () async {
                final v = await _promptTextDialog(
                  context,
                  title: context.tr('الحد الأقصى لخصم الكاشير %', 'Max Cashier Discount %'),
                  label: context.tr('النسبة من 0 إلى 100', 'Percentage (0 to 100)'),
                  initialValue: cfg.maxCashierDiscountPct.toStringAsFixed(
                    cfg.maxCashierDiscountPct % 1 == 0 ? 0 : 1,
                  ),
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                );
                if (v == null || !context.mounted) return;
                final cap = parseMaxCashierDiscountPct(v);
                await _saveSynced(
                  context,
                  ref,
                  kSettingPosMaxCashierDiscountPct,
                  '$cap',
                );
              },
            ),
          ],
        ),
      ],
    );
  }
}

/// صفحة مستقلة لقسم «إعدادات المحاسبة» (PR-D — البند أ/2).
class AccountingSettingsPage extends ConsumerWidget {
  final Map<String, String> settings;
  final bool enabled;

  const AccountingSettingsPage({
    super.key,
    required this.settings,
    this.enabled = true,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final cfg = AccountingSettingsConfig.fromMap(settings);
    final warehouses = ref.watch(warehousesProvider).valueOrNull ?? const <Warehouse>[];
    final cashboxes = ref.watch(cashboxesProvider).valueOrNull ?? const <Cashbox>[];

    final activeWhName = warehouses
            .where((w) => w.id == cfg.defaultWarehouseId)
            .map((w) => w.name)
            .firstOrNull ??
        context.tr('افتراضي النظام', 'System Default');
    final activeCbName = cashboxes
            .where((c) => c.id == cfg.defaultCashboxId)
            .map((c) => c.name)
            .firstOrNull ??
        context.tr('افتراضي النظام', 'System Default');
    final monthName = fiscalMonthName(cfg.fiscalYearStartMonth, isEn: context.l10n.isEn);
    final roundPreview = roundMoneyWithMode(
      10.124,
      cfg.decimalPlaces,
      mode: cfg.roundingMode,
    );

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 36),
      children: [
        _SectionCard(
          title: context.tr('المخزن والصندوق الافتراضيان', 'Default Warehouse & Cashbox'),
          children: [
            _CompactSettingTile(
              icon: Icons.warehouse_outlined,
              title: context.tr('المخزن الافتراضي', 'Default Warehouse'),
              value: activeWhName,
              enabled: enabled,
              onTap: () async {
                final picked = await showDialog<int>(
                  context: context,
                  builder: (ctx) => SimpleDialog(
                    title: Text(ctx.tr('اختر المخزن الافتراضي', 'Select Default Warehouse')),
                    children: [
                      SimpleDialogOption(
                        onPressed: () => Navigator.pop(ctx, 0),
                        child: Text(ctx.tr('افتراضي النظام', 'System Default')),
                      ),
                      for (final w in warehouses)
                        if (w.id != null)
                          SimpleDialogOption(
                            onPressed: () => Navigator.pop(ctx, w.id!),
                            child: Text(w.name),
                          ),
                    ],
                  ),
                );
                if (picked == null || !context.mounted) return;
                final val = picked == 0 ? '' : '$picked';
                await _saveSynced(context, ref, kSettingDefaultWarehouseId, val);
                if (!context.mounted) return;
                await _saveSynced(context, ref, kSettingLegacyDefaultWarehouseId, val);
              },
            ),
            _CompactSettingTile(
              icon: Icons.account_balance_wallet_outlined,
              title: context.tr('الصندوق الافتراضي', 'Default Cashbox'),
              value: activeCbName,
              enabled: enabled,
              onTap: () async {
                final picked = await showDialog<int>(
                  context: context,
                  builder: (ctx) => SimpleDialog(
                    title: Text(ctx.tr('اختر الصندوق الافتراضي', 'Select Default Cashbox')),
                    children: [
                      SimpleDialogOption(
                        onPressed: () => Navigator.pop(ctx, 0),
                        child: Text(ctx.tr('افتراضي النظام', 'System Default')),
                      ),
                      for (final c in cashboxes)
                        if (c.id != null)
                          SimpleDialogOption(
                            onPressed: () => Navigator.pop(ctx, c.id!),
                            child: Text('${c.name} (${c.currency})'),
                          ),
                    ],
                  ),
                );
                if (picked == null || !context.mounted) return;
                await _saveSynced(
                  context,
                  ref,
                  kSettingDefaultCashboxId,
                  picked == 0 ? '' : '$picked',
                );
              },
            ),
          ],
        ),
        _SectionCard(
          title: context.tr('الدقة العشرية والتقريب المالي', 'Decimal Precision & Rounding'),
          children: [
            _CompactSettingTile(
              icon: Icons.pin_outlined,
              title: context.tr('المنازل العشرية', 'Decimal Places'),
              value: context.tr('${cfg.decimalPlaces} منازل', '${cfg.decimalPlaces} decimals'),
              enabled: enabled,
              onTap: () async {
                final picked = await showDialog<int>(
                  context: context,
                  builder: (ctx) => SimpleDialog(
                    title: Text(ctx.tr('عدد المنازل العشرية', 'Number of Decimal Places')),
                    children: [
                      for (final d in const [0, 1, 2, 3])
                        SimpleDialogOption(
                          onPressed: () => Navigator.pop(ctx, d),
                          child: Text(ctx.tr('$d منازل', '$d decimals')),
                        ),
                    ],
                  ),
                );
                if (picked == null || !context.mounted) return;
                await _saveSynced(
                  context,
                  ref,
                  kSettingAccountingDecimalPlaces,
                  '$picked',
                );
              },
            ),
            _CompactSettingTile(
              icon: Icons.rounded_corner_rounded,
              title: context.tr('أسلوب التقريب', 'Rounding Mode'),
              value: '${roundingModeLabelAr(cfg.roundingMode, isEn: context.l10n.isEn)} ($roundPreview)',
              enabled: enabled,
              onTap: () async {
                final picked = await showDialog<String>(
                  context: context,
                  builder: (ctx) => SimpleDialog(
                    title: Text(ctx.tr('أسلوب التقريب المالي', 'Financial Rounding Mode')),
                    children: [
                      for (final mode in kRoundingModes)
                        SimpleDialogOption(
                          onPressed: () => Navigator.pop(ctx, mode),
                          child: Text(roundingModeLabelAr(mode, isEn: ctx.l10n.isEn)),
                        ),
                    ],
                  ),
                );
                if (picked == null || !context.mounted) return;
                await _saveSynced(
                  context,
                  ref,
                  kSettingAccountingRoundingMode,
                  picked,
                );
              },
            ),
          ],
        ),
        _SectionCard(
          title: context.tr('السنة المالية وتنبيهات الديون', 'Fiscal Year & Debt Alerts'),
          children: [
            _CompactSettingTile(
              icon: Icons.calendar_month_outlined,
              title: context.tr('بداية السنة المالية', 'Fiscal Year Start'),
              value: '$monthName (${cfg.fiscalYearStartMonth})',
              enabled: enabled,
              onTap: () async {
                final picked = await showDialog<int>(
                  context: context,
                  builder: (ctx) => SimpleDialog(
                    title: Text(ctx.tr('شهر بداية السنة المالية', 'Fiscal Year Start Month')),
                    children: [
                      for (final e in kFiscalMonthNamesAr.entries)
                        SimpleDialogOption(
                          onPressed: () => Navigator.pop(ctx, e.key),
                          child: Text('${e.key} — ${fiscalMonthName(e.key, isEn: ctx.l10n.isEn)}'),
                        ),
                    ],
                  ),
                );
                if (picked == null || !context.mounted) return;
                await _saveSynced(
                  context,
                  ref,
                  kSettingFiscalYearStartMonth,
                  '$picked',
                );
              },
            ),
            _CompactSettingTile(
              icon: Icons.notification_important_outlined,
              title: context.tr('حد تنبيه الديون المتأخرة', 'Overdue Debt Alert Threshold'),
              value: cfg.overdueDebtDays == 0
                  ? context.tr('معطّل', 'Disabled')
                  : context.tr('${cfg.overdueDebtDays} يوماً', '${cfg.overdueDebtDays} days'),
              enabled: enabled,
              onTap: () async {
                final v = await _promptTextDialog(
                  context,
                  title: context.tr('حد تنبيه الديون المتأخرة بالأيام', 'Overdue Debt Alert (Days)'),
                  label: context.tr('عدد الأيام (0 للتعطيل)', 'Number of days (0 to disable)'),
                  initialValue: '${cfg.overdueDebtDays}',
                  keyboardType: TextInputType.number,
                );
                if (v == null || !context.mounted) return;
                final days = parseOverdueDebtDays(v);
                await _saveSynced(context, ref, kSettingOverdueDebtDays, '$days');
              },
            ),
          ],
        ),
      ],
    );
  }
}
