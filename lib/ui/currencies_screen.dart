import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/accounting.dart';
import '../core/desktop.dart';
import '../core/format.dart';
import '../core/l10n.dart';
import '../core/theme.dart';
import '../data/providers.dart';
import 'desktop_widgets.dart';
import 'widgets.dart';

/// العملات وأسعار الصرف والمحوّل — نقل شاشة `currencies.js`.
class CurrenciesScreen extends ConsumerWidget {
  const CurrenciesScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final currencies = ref.watch(currenciesProvider);
    final settings = ref.watch(settingsProvider).valueOrNull ?? {};
    final defaultCode = settings['defaultCurrency'] ?? 'YER';

    return currencies.when(
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (e, _) => EmptyState(
        icon: Icons.error_outline,
        title: context.tr('تعذّر تحميل العملات', 'Failed to load currencies'),
        message: '$e',
      ),
      // (دفعة 58) سحب للأسفل = تحديث فوري للبيانات.
      data: (list) {
        if (isDesktopLayout(context)) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              DesktopPageHeader(
                icon: Icons.currency_exchange_outlined,
                title: 'العملات وأسعار الصرف',
                subtitle: 'إدارة العملات المعتمدة وتحديث أسعار الصرف والمحوّل الفوري',
                countLabel: '${list.length} عملة',
                actions: [
                  FilledButton.icon(
                    onPressed: () => _addCurrency(context, ref),
                    icon: const Icon(Icons.add, size: 18),
                    label: Text(context.tr('إضافة عملة')),
                  ),
                ],
              ),
              Expanded(
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    if (constraints.maxWidth >= 780) {
                      return Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(
                            flex: 6,
                            child: RefreshIndicator(
                              onRefresh: () async => bump(ref),
                              child: ListView(
                                padding: const EdgeInsets.only(bottom: 24),
                                children: [
                                  for (final c in list)
                                    Padding(
                                      padding: const EdgeInsets.only(bottom: 10),
                                      child: _CurrencyCard(
                                        currency: c,
                                        isDefault: c.code == defaultCode,
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ),
                          const SizedBox(width: 14),
                          SizedBox(
                            width: 360,
                            child: SingleChildScrollView(
                              padding: const EdgeInsets.only(bottom: 24),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  SectionTitle(
                                    context.tr(
                                      '🔄 تحويل العملات',
                                      '🔄 Currency Converter',
                                    ),
                                  ),
                                  const SizedBox(height: 6),
                                  _Converter(
                                    currencies: list,
                                    baseCode: defaultCode,
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ],
                      );
                    }
                    return RefreshIndicator(
                      onRefresh: () async => bump(ref),
                      child: ListView(
                        padding: const EdgeInsets.only(bottom: 24),
                        children: [
                          for (final c in list)
                            Padding(
                              padding: const EdgeInsets.only(bottom: 10),
                              child: _CurrencyCard(
                                currency: c,
                                isDefault: c.code == defaultCode,
                              ),
                            ),
                          const SizedBox(height: 12),
                          SectionTitle(
                            context.tr(
                              '🔄 تحويل العملات',
                              '🔄 Currency Converter',
                            ),
                          ),
                          _Converter(currencies: list, baseCode: defaultCode),
                        ],
                      ),
                    );
                  },
                ),
              ),
            ],
          );
        }
        return RefreshIndicator(
          onRefresh: () async => bump(ref),
          child: ListView(
            padding: const EdgeInsets.fromLTRB(14, 14, 14, 96),
            children: [
              SectionTitle(context.tr('العملات')),
              for (final c in list)
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: _CurrencyCard(
                    currency: c,
                    isDefault: c.code == defaultCode,
                  ),
                ),
              const SizedBox(height: 10),
              OutlinedButton.icon(
                onPressed: () => _addCurrency(context, ref),
                icon: const Icon(Icons.add),
                label: Text(context.tr('إضافة عملة')),
              ),
              const SizedBox(height: 22),
              SectionTitle(
                context.tr('🔄 تحويل العملات', '🔄 Currency Converter'),
              ),
              _Converter(currencies: list, baseCode: defaultCode),
            ],
          ),
        );
      },
    );
  }

  Future<void> _addCurrency(BuildContext context, WidgetRef ref) async {
    final code = TextEditingController();
    final name = TextEditingController();
    final symbol = TextEditingController();
    final rate = TextEditingController(text: '1');
    var decimal = 2;

    // (دفعة التدقيق) المتحكمات محلية للحوار — تُتلف فور إغلاقه دوماً
    // (finally) مهما كان مسار الخروج، لا تُترك دون dispose.
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => StatefulBuilder(
        builder: (c, setS) => AlertDialog(
          title: Text(context.tr('إضافة عملة')),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: code,
                  decoration: InputDecoration(
                    labelText: context.tr('الرمز الدولي (مثل EUR)'),
                  ),
                  textCapitalization: TextCapitalization.characters,
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: name,
                  decoration: InputDecoration(labelText: context.tr('الاسم')),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: symbol,
                  decoration: InputDecoration(labelText: context.tr('العلامة')),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: rate,
                  keyboardType: const TextInputType.numberWithOptions(
                    decimal: true,
                  ),
                  decoration: InputDecoration(
                    labelText: context.tr('سعر الصرف مقابل الأساس'),
                  ),
                ),
                const SizedBox(height: 10),
                DropdownButtonFormField<int>(
                  initialValue: decimal,
                  decoration: InputDecoration(
                    labelText: context.tr('المنازل العشرية'),
                  ),
                  items: [
                    DropdownMenuItem(value: 0, child: Text(context.tr('0 — بدون كسور (ر.ي)'))),
                    DropdownMenuItem(value: 2, child: Text(context.tr('2 — منزلتان (USD / SAR)'))),
                    DropdownMenuItem(value: 3, child: Text(context.tr('3 — 3 منازل (KWD / BHD / OMR)'))),
                  ],
                  onChanged: (v) {
                    if (v != null) setS(() => decimal = v);
                  },
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(c, false),
              child: Text(context.tr('إلغاء')),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(c, true),
              child: Text(context.tr('حفظ')),
            ),
          ],
        ),
      ),
    );

    try {
      if (ok != true) return;
      final cd = code.text.trim().toUpperCase();
      if (cd.isEmpty || name.text.trim().isEmpty) return;
      await ref.read(repoProvider).saveCurrency(
            CurrencyDef(
              cd,
              name.text.trim(),
              symbol.text.trim().isEmpty ? cd : symbol.text.trim(),
              decimal,
            ),
            rate: Fmt.parseAmount(rate.text) ?? 1,
          );
      bump(ref);
      if (context.mounted) showSnack(context, 'تمت إضافة العملة ✅');
    } catch (e) {
      if (context.mounted) showSnack(context, '$e', error: true);
    } finally {
      code.dispose();
      name.dispose();
      symbol.dispose();
      rate.dispose();
    }
  }
}

class _CurrencyCard extends ConsumerStatefulWidget {
  final CurrencyDef currency;
  final bool isDefault;
  const _CurrencyCard({required this.currency, required this.isDefault});

  @override
  ConsumerState<_CurrencyCard> createState() => _CurrencyCardState();
}

class _CurrencyCardState extends ConsumerState<_CurrencyCard> {
  late final TextEditingController _rate;

  @override
  void initState() {
    super.initState();
    _rate = TextEditingController();
    _loadRate();
  }

  Future<void> _loadRate() async {
    // (دفعة التدقيق) المصدر الموحد لسعر الصرف: عمود rate في جدول
    // currencies، مع سقوط احتياطي واحد لمفتاح الإعدادات القديم
    // rate_$code حين يكون الجدول لا يزال على الافتراضي (كانت البطاقة
    // تحفظ في الإعدادات فحسب فلا يصل الجدول إلى سعر معدّل أبداً).
    var v = widget.currency.rate;
    if (v == 1) {
      final st = await ref.read(repoProvider).settings();
      final legacy =
          double.tryParse(st['rate_${widget.currency.code}'] ?? '');
      if (legacy != null && legacy > 0 && legacy != 1) v = legacy;
    }
    if (mounted) {
      _rate.text = v == v.truncateToDouble()
          ? v.toInt().toString()
          : v.toString();
    }
  }

  @override
  void dispose() {
    _rate.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.currency;
    final isBuiltIn = kDefaultCurrencies.any((d) => d.code == c.code);
    // (دفعة التدقيق) التحكم حسب صلاحية إدارة العملات نفسها
    // (manage_currencies) — هي ذاتها التي يفحصها saveCurrency/deleteCurrency
    // في المستودع؛ edit_tx لا علاقة له بإدارة العملات.
    final me = ref.watch(currentUserProvider).valueOrNull;
    final canEdit = me != null && me.can('manage_currencies');

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 6,
                  ),
                  decoration: BoxDecoration(
                    color: AppColors.primarySoftOf(context),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(
                    c.symbol,
                    style: TextStyle(
                      fontWeight: FontWeight.w800,
                      color: AppColors.primaryOf(context),
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        c.name,
                        style: const TextStyle(
                          fontWeight: FontWeight.w700,
                          fontSize: 14.5,
                        ),
                      ),
                      Text(
                        c.code,
                        style: TextStyle(
                          fontSize: 11.5,
                          color: AppColors.text3Of(context),
                        ),
                      ),
                    ],
                  ),
                ),
                if (canEdit)
                  IconButton(
                    tooltip: context.tr('تعديل العملة'),
                    onPressed: () => _editCurrencyDialog(context, c),
                    icon: const Icon(Icons.edit_outlined, size: 20),
                  ),
                if (widget.isDefault)
                  Pill(context.tr('✓ الافتراضية'),
                      color: AppColors.greenOf(context))
                else if (canEdit)
                  TextButton(
                    onPressed: () async {
                      final ok = await confirmDialog(
                        context,
                        title: 'تغيير العملة الافتراضية للمنشأة',
                        message:
                            'سيتم اعتماد «${c.name} (${c.code})» كعملة أساسية للمنشأة '
                            'مع تطبيع أسعار صرف بقية العملات تلقائياً لتكون نسبة ${c.code} تساوي 1.',
                        confirmText: 'تعيين وتطبيع الأسعار',
                      );
                      if (!ok) return;
                      await ref
                          .read(repoProvider)
                          .switchDefaultCurrency(c.code);
                      bump(ref);
                      if (context.mounted) {
                        showSnack(
                          context,
                          'تم تعيين ${c.name} افتراضية وتطبيع أسعار الصرف ✅',
                        );
                      }
                    },
                    child: Text(context.tr('تعيين افتراضية')),
                  ),
              ],
            ),
            if (!widget.isDefault && canEdit) ...[
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _rate,
                      keyboardType: const TextInputType.numberWithOptions(
                        decimal: true,
                      ),
                      decoration: InputDecoration(
                        labelText: context.tr('سعر الصرف مقابل العملة الأساسية'),
                        isDense: true,
                      ),
                      onSubmitted: (v) => _saveRate(v),
                    ),
                  ),
                  const SizedBox(width: 8),
                  IconButton.filledTonal(
                    onPressed: () => _saveRate(_rate.text),
                    icon: const Icon(Icons.check, size: 18),
                  ),
                  if (!isBuiltIn)
                    IconButton(
                      onPressed: () async {
                        final ok = await confirmDialog(
                          context,
                          title: 'حذف العملة',
                          message: 'سيتم حذف ${c.name} من القائمة.',
                          danger: true,
                        );
                        if (ok) {
                          await ref.read(repoProvider).deleteCurrency(c.code);
                          bump(ref);
                        }
                      },
                      icon: Icon(
                        Icons.delete_outline,
                        color: AppColors.dangerOf(context),
                      ),
                    ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }

  Future<void> _editCurrencyDialog(BuildContext context, CurrencyDef c) async {
    final nameCtrl = TextEditingController(text: c.name);
    final symbolCtrl = TextEditingController(text: c.symbol);
    var decimal = (c.decimal == 0 || c.decimal == 3) ? c.decimal : 2;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) => AlertDialog(
          title: Text('تعديل العملة (${c.code})'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                DropdownButtonFormField<CurrencyDef>(
                  isExpanded: true,
                  decoration: InputDecoration(
                    labelText: context.tr('اختيار سريع من العملات المتاحة (اختياري)'),
                  ),
                  items: kPresetCurrencies
                      .map(
                        (p) => DropdownMenuItem<CurrencyDef>(
                          value: p,
                          child: Text('${p.name} (${p.symbol})'),
                        ),
                      )
                      .toList(),
                  onChanged: (selected) {
                    if (selected != null) {
                      nameCtrl.text = selected.name;
                      symbolCtrl.text = selected.symbol;
                      setS(() => decimal = selected.decimal);
                    }
                  },
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: nameCtrl,
                  decoration: InputDecoration(
                    labelText: context.tr('اسم العملة (مثل: محلي، الريال اليمني، ...)'),
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: symbolCtrl,
                  decoration: InputDecoration(
                    labelText: context.tr('رمز العملة (مثل: محلي، ر.ي، ر.س، ...)'),
                  ),
                ),
                const SizedBox(height: 10),
                DropdownButtonFormField<int>(
                  initialValue: decimal,
                  decoration: InputDecoration(
                    labelText: context.tr('المنازل العشرية'),
                  ),
                  items: [
                    DropdownMenuItem(value: 0, child: Text(context.tr('0 — بدون كسور (ر.ي)'))),
                    DropdownMenuItem(value: 2, child: Text(context.tr('2 — منزلتان (USD / SAR)'))),
                    DropdownMenuItem(value: 3, child: Text(context.tr('3 — 3 منازل (KWD / BHD / OMR)'))),
                  ],
                  onChanged: (v) {
                    if (v != null) setS(() => decimal = v);
                  },
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(context.tr('إلغاء')),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(context.tr('حفظ')),
            ),
          ],
        ),
      ),
    );

    try {
      if (ok != true) return;
      final newName = nameCtrl.text.trim();
      final newSymbol = symbolCtrl.text.trim();
      if (newName.isEmpty) return;
      final currentRate = Fmt.parseAmount(_rate.text) ?? c.rate;
      await ref.read(repoProvider).saveCurrency(
            CurrencyDef(
              c.code,
              newName,
              newSymbol.isEmpty ? newName : newSymbol,
              decimal,
              currentRate <= 0 ? 1 : currentRate,
            ),
            rate: currentRate <= 0 ? 1 : currentRate,
          );
      bump(ref);
      if (context.mounted) {
        showSnack(context, 'تم تحديث بيانات العملة ✅');
      }
    } catch (e) {
      if (context.mounted) showSnack(context, '$e', error: true);
    } finally {
      nameCtrl.dispose();
      symbolCtrl.dispose();
    }
  }

  Future<void> _saveRate(String v) async {
    final n = Fmt.parseAmount(v);
    if (n == null || n <= 0) {
      showSnack(context, 'سعر صرف غير صالح', error: true);
      return;
    }
    try {
      final c = widget.currency;
      await ref.read(repoProvider).saveCurrency(
            CurrencyDef(c.code, c.name, c.symbol, c.decimal),
            rate: n,
          );
      bump(ref);
      if (mounted) showSnack(context, 'تم تحديث سعر الصرف ✅');
    } catch (e) {
      if (mounted) showSnack(context, '$e', error: true);
    }
  }
}

/// محوّل العملات — يستخدم السعر مقابل العملة الأساسية.
class _Converter extends ConsumerStatefulWidget {
  final List<CurrencyDef> currencies;
  final String baseCode;
  const _Converter({required this.currencies, required this.baseCode});

  @override
  ConsumerState<_Converter> createState() => _ConverterState();
}

class _ConverterState extends ConsumerState<_Converter> {
  final _amount = TextEditingController(text: '100');
  String? _from;
  String? _to;
  Map<String, String> _settings = {};

  @override
  void initState() {
    super.initState();
    _from = widget.baseCode;
    _to = widget.currencies
        .firstWhere(
          (c) => c.code != widget.baseCode,
          orElse: () => widget.currencies.first,
        )
        .code;
    _loadSettings();
  }

  Future<void> _loadSettings() async {
    final st = await ref.read(repoProvider).settings();
    if (mounted) setState(() => _settings = st);
  }

  @override
  void dispose() {
    _amount.dispose();
    super.dispose();
  }

  double _rateOf(String code) {
    if (code == widget.baseCode) return 1;
    // (دفعة التدقيق) المصدر الموحد: عمود rate في جدول currencies مع
    // سقوط احتياطي لمفتاح الإعدادات القديم عند بقاء الجدول على 1.
    CurrencyDef? def;
    for (final c in widget.currencies) {
      if (c.code == code) {
        def = c;
        break;
      }
    }
    final tableRate = def?.rate ?? 1;
    if (tableRate != 1) return tableRate;
    return double.tryParse(_settings['rate_$code'] ?? '') ?? 1;
  }

  double get _result {
    final amt = Fmt.parseAmount(_amount.text) ?? 0;
    // القيمة بالعملة الأساسية ثم إلى العملة المطلوبة.
    final inBase = amt * _rateOf(_from ?? widget.baseCode);
    final rTo = _rateOf(_to ?? widget.baseCode);
    return rTo == 0 ? 0 : inBase / rTo;
  }

  @override
  Widget build(BuildContext context) {
    final toDef = widget.currencies.firstWhere(
      (c) => c.code == _to,
      orElse: () => widget.currencies.first,
    );

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          children: [
            TextField(
              controller: _amount,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              decoration: InputDecoration(labelText: context.tr('المبلغ')),
              onChanged: (_) => setState(() {}),
            ),
            AmountWords(controller: _amount, decimals: 2),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: DropdownButtonFormField<String>(
                    initialValue: _from,
                    isExpanded: true,
                    decoration: InputDecoration(labelText: context.tr('من')),
                    items: widget.currencies
                        .map(
                          (c) => DropdownMenuItem(
                            value: c.code,
                            child: Text(
                              c.name,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        )
                        .toList(),
                    onChanged: (v) => setState(() => _from = v),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: DropdownButtonFormField<String>(
                    initialValue: _to,
                    isExpanded: true,
                    decoration: InputDecoration(labelText: context.tr('إلى')),
                    items: widget.currencies
                        .map(
                          (c) => DropdownMenuItem(
                            value: c.code,
                            child: Text(
                              c.name,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        )
                        .toList(),
                    onChanged: (v) => setState(() => _to = v),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 14),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: AppColors.primarySoftOf(context),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Text(
                '${Fmt.money(_result, toDef.decimal)} ${toDef.symbol}',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 20,
                  fontWeight: FontWeight.w800,
                  color: AppColors.primaryOf(context),
                ),
              ),
            ),
            const SizedBox(height: 8),
            Text(
              'يُستخدم سعر الصرف المدخل مقابل العملة الأساسية للتحويل.',
              style: TextStyle(
                fontSize: 11.5,
                color: AppColors.text3Of(context),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
