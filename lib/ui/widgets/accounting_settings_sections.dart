import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/accounting_settings.dart';
import '../../core/diagnostic_logger.dart';
import '../../core/models.dart';
import '../../core/theme.dart';
import '../../data/providers.dart';
import '../widgets.dart' show showSnack;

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
      showSnack(context, 'تعذّر حفظ الإعداد: $e', error: true);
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
          child: const Text('إلغاء'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
          child: const Text('حفظ'),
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
          title: 'ترقيم الفواتير والسندات',
          children: [
            _CompactSettingTile(
              icon: Icons.tag_rounded,
              title: 'بادئة الترقيم',
              value: cfg.invoicePrefix.isEmpty ? 'بدون بادئة ($previewRef)' : '${cfg.invoicePrefix} ($previewRef)',
              enabled: enabled,
              onTap: () async {
                final v = await _promptTextDialog(
                  context,
                  title: 'بادئة رقم الفاتورة',
                  label: 'البادئة (مثال: INV-)',
                  initialValue: cfg.invoicePrefix,
                  hint: 'اتركه فارغاً للترقيم الرقمي فقط',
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
              title: 'رقم البداية',
              value: '${cfg.invoiceStartNumber}',
              enabled: enabled,
              onTap: () async {
                final v = await _promptTextDialog(
                  context,
                  title: 'رقم بداية الفواتير الجديدة',
                  label: 'عدد صحيح موجب (1 أو أكثر)',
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
              title: const Text(
                'إعادة الترقيم سنوياً',
                style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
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
          title: 'الضريبة والتسجيل التجاري',
          children: [
            SwitchListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 14),
              secondary: const Icon(Icons.percent_rounded, size: 20),
              title: const Text(
                'تفعيل احتساب الضريبة افتراضياً',
                style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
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
              title: 'نسبة الضريبة %',
              value: cfg.taxEnabled
                  ? '${cfg.taxDefaultRate.toStringAsFixed(cfg.taxDefaultRate % 1 == 0 ? 0 : 2)}%'
                  : 'معطّلة (0%)',
              enabled: enabled,
              onTap: () async {
                final v = await _promptTextDialog(
                  context,
                  title: 'نسبة الضريبة الافتراضية',
                  label: 'النسبة المئوية (0 إلى 100)',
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
              title: 'الرقم الضريبي / السجل التجاري',
              value: cfg.taxRegistrationNo.isEmpty ? 'غير محدد' : cfg.taxRegistrationNo,
              enabled: enabled,
              onTap: () async {
                final v = await _promptTextDialog(
                  context,
                  title: 'الرقم الضريبي / السجل التجاري',
                  label: 'الرقم الرسمي',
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
          title: 'خيارات الطباعة والتذييل',
          children: [
            _CompactSettingTile(
              icon: Icons.print_outlined,
              title: 'مقاس ورق الطباعة الافتراضي',
              value: paperSizeLabelAr(cfg.printPaperSize),
              enabled: enabled,
              onTap: () async {
                final picked = await showDialog<String>(
                  context: context,
                  builder: (ctx) => SimpleDialog(
                    title: const Text('مقاس ورق الطباعة'),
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
                              Text(paperSizeLabelAr(size)),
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
              title: const Text(
                'الطباعة التلقائية بعد البيع',
                style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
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
              title: 'تذييل الفواتير والسندات',
              value: cfg.voucherFooter.isEmpty ? 'غير محدد' : cfg.voucherFooter,
              enabled: enabled,
              onTap: () async {
                final v = await _promptTextDialog(
                  context,
                  title: 'تذييل الفواتير والسندات',
                  label: 'النص أسفل المستند المطبوع',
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
          title: 'سقف خصم الكاشير',
          children: [
            _CompactSettingTile(
              icon: Icons.discount_outlined,
              title: 'الحد الأقصى للخصم بدون مشرف',
              value: cfg.maxCashierDiscountPct >= 100
                  ? 'غير مقيد (100%)'
                  : '${cfg.maxCashierDiscountPct.toStringAsFixed(cfg.maxCashierDiscountPct % 1 == 0 ? 0 : 1)}% ${cfg.hasPosMasterPin ? '(محمي برمز)' : '(بلا رمز)'}',
              enabled: enabled,
              onTap: () async {
                final v = await _promptTextDialog(
                  context,
                  title: 'الحد الأقصى لخصم الكاشير %',
                  label: 'النسبة من 0 إلى 100',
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
        'افتراضي النظام';
    final activeCbName = cashboxes
            .where((c) => c.id == cfg.defaultCashboxId)
            .map((c) => c.name)
            .firstOrNull ??
        'افتراضي النظام';
    final monthName = kFiscalMonthNamesAr[cfg.fiscalYearStartMonth] ?? 'يناير';
    final roundPreview = roundMoneyWithMode(
      10.124,
      cfg.decimalPlaces,
      mode: cfg.roundingMode,
    );

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 36),
      children: [
        _SectionCard(
          title: 'المخزن والصندوق الافتراضيان',
          children: [
            _CompactSettingTile(
              icon: Icons.warehouse_outlined,
              title: 'المخزن الافتراضي',
              value: activeWhName,
              enabled: enabled,
              onTap: () async {
                final picked = await showDialog<int>(
                  context: context,
                  builder: (ctx) => SimpleDialog(
                    title: const Text('اختر المخزن الافتراضي'),
                    children: [
                      SimpleDialogOption(
                        onPressed: () => Navigator.pop(ctx, 0),
                        child: const Text('افتراضي النظام'),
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
              title: 'الصندوق الافتراضي',
              value: activeCbName,
              enabled: enabled,
              onTap: () async {
                final picked = await showDialog<int>(
                  context: context,
                  builder: (ctx) => SimpleDialog(
                    title: const Text('اختر الصندوق الافتراضي'),
                    children: [
                      SimpleDialogOption(
                        onPressed: () => Navigator.pop(ctx, 0),
                        child: const Text('افتراضي النظام'),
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
          title: 'الدقة العشرية والتقريب المالي',
          children: [
            _CompactSettingTile(
              icon: Icons.pin_outlined,
              title: 'المنازل العشرية',
              value: '${cfg.decimalPlaces} منازل',
              enabled: enabled,
              onTap: () async {
                final picked = await showDialog<int>(
                  context: context,
                  builder: (ctx) => SimpleDialog(
                    title: const Text('عدد المنازل العشرية'),
                    children: [
                      for (final d in const [0, 1, 2, 3])
                        SimpleDialogOption(
                          onPressed: () => Navigator.pop(ctx, d),
                          child: Text('$d منازل'),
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
              title: 'أسلوب التقريب',
              value: '${roundingModeLabelAr(cfg.roundingMode)} ($roundPreview)',
              enabled: enabled,
              onTap: () async {
                final picked = await showDialog<String>(
                  context: context,
                  builder: (ctx) => SimpleDialog(
                    title: const Text('أسلوب التقريب المالي'),
                    children: [
                      for (final mode in kRoundingModes)
                        SimpleDialogOption(
                          onPressed: () => Navigator.pop(ctx, mode),
                          child: Text(roundingModeLabelAr(mode)),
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
          title: 'السنة المالية وتنبيهات الديون',
          children: [
            _CompactSettingTile(
              icon: Icons.calendar_month_outlined,
              title: 'بداية السنة المالية',
              value: '$monthName (${cfg.fiscalYearStartMonth})',
              enabled: enabled,
              onTap: () async {
                final picked = await showDialog<int>(
                  context: context,
                  builder: (ctx) => SimpleDialog(
                    title: const Text('شهر بداية السنة المالية'),
                    children: [
                      for (final e in kFiscalMonthNamesAr.entries)
                        SimpleDialogOption(
                          onPressed: () => Navigator.pop(ctx, e.key),
                          child: Text('${e.key} — ${e.value}'),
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
              title: 'حد تنبيه الديون المتأخرة',
              value: cfg.overdueDebtDays == 0
                  ? 'معطّل'
                  : '${cfg.overdueDebtDays} يوماً',
              enabled: enabled,
              onTap: () async {
                final v = await _promptTextDialog(
                  context,
                  title: 'حد تنبيه الديون المتأخرة بالأيام',
                  label: 'عدد الأيام (0 للتعطيل)',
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
