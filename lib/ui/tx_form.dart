import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/accounting.dart';
import '../core/database.dart';
import '../core/format.dart';
import '../core/keep_alive_service.dart';
import '../core/media_paths.dart';
import '../core/models.dart';
import '../core/rbac.dart';
import '../core/sfx.dart';
import '../core/receipt_image.dart';
import '../core/theme.dart';
import '../data/providers.dart';
import '../data/repository.dart'
    show AccountCreditSuspendedException, Repo, RepoErpExtension;
import 'calculator.dart';
import 'pos_screen.dart';
import 'tx_share.dart';
import 'widgets.dart';
import '../core/l10n.dart';

/// يفتح نموذج العملية المالية (إضافة / تعديل / تكرار) كبطاقة مدمجة تعلو الكيبورد.
Future<Object?> openTxForm(
  BuildContext context,
  WidgetRef ref, {
  Tx? existing,
  int? presetAccountId,
  bool isCopy = false,
  OpType? presetType,
}) async {
  if (existing != null && !isCopy) {
    final isOwner = ref.read(isOwnerProvider).valueOrNull ?? true;
    final wsMode = ref.read(workspaceModeProvider).valueOrNull ?? 'standalone';
    final me = ref.read(currentUserProvider).valueOrNull;
    final devRole = ref.read(deviceRoleProvider).valueOrNull?.role;
    if (isRestrictedWorkspaceMember(
      workspaceMode: wsMode,
      isOwner: isOwner,
      user: me,
      deviceRole: devRole,
    )) {
      final exId = existing.id;
      if (exId == null) {
        showSnack(
          context,
          'تعديل العمليات القائمة متاح للمدير فقط',
          error: true,
        );
        return null;
      }
      final eval = await ref.read(repoProvider).evaluateSelfEditForTx(exId);
      if (!context.mounted) return null;
      if (!eval.allowed) {
        showSnack(
          context,
          eval.message.isNotEmpty
              ? eval.message
              : 'تعديل العمليات القائمة متاح للمدير فقط',
          error: true,
        );
        return null;
      }
    }
  }
  return showDialog<Object>(
    context: context,
    barrierDismissible: false,
    builder: (ctx) => Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
      clipBehavior: Clip.antiAlias,
      backgroundColor: AppColors.surfaceOf(ctx),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480),
        child: TxForm(
          existing: existing,
          presetAccountId: presetAccountId,
          isCopy: isCopy,
          presetType: presetType,
        ),
      ),
    ),
  );
}

class TxForm extends ConsumerStatefulWidget {
  final Tx? existing;
  final int? presetAccountId;
  final bool isCopy;
  final OpType? presetType;
  const TxForm({
    super.key,
    this.existing,
    this.presetAccountId,
    this.isCopy = false,
    this.presetType,
  });

  @override
  ConsumerState<TxForm> createState() => _TxFormState();
}

class _TxFormState extends ConsumerState<TxForm> {
  final _formKey = GlobalKey<FormState>();
  final _amount = TextEditingController();
  final _rate = TextEditingController(text: '1');
  final _desc = TextEditingController();
  final _ref = TextEditingController();
  final _notes = TextEditingController();

  OpType _type = OpType.debit;
  int? _accountId;
  int? _toId;
  String _currency = 'YER';
  String _sign = '+';
  String _status = 'done';
  DateTime _date = DateTime.now();

  List<Account> _accounts = [];
  List<CurrencyDef> _currencies = [];
  List<Cashbox> _cashboxes = [];
  List<Warehouse> _warehouses = [];
  List<ExpenseCategory> _expenseCategories = [];
  int? _cashboxId;
  int? _warehouseId;
  int? _expenseCategoryId;
  Map<String, String> _settings = const {};

  /// العملة الأساسية = الأولى في قائمة العملات (سعرها 1 دوماً).
  String get _baseCurrencyCode =>
      _currencies.isNotEmpty ? _currencies.first.code : 'YER';
  List<InvoiceLine> _invoiceLines = [];
  bool _loading = true;
  bool _saving = false;
  bool _saveSlow = false;
  bool _hasCompanionPayment = false;

  /// مسار الصورة المرفقة بالعملية (اختياري).
  String _image = '';

  /// (3.98.40 / الملاحظة 2) الاقتراحات الذكية التلقائية لحقل البيان / الوصف
  List<String> _descSuggestions = [];
  bool _fetchingDescSuggestions = false;

  @override
  void initState() {
    super.initState();
    _desc.addListener(_onDescChanged);
    _load();
  }

  void _onDescChanged() {
    _fetchDescSuggestions();
  }

  Future<void> _fetchDescSuggestions() async {
    final text = _desc.text.trim();
    if (text.isEmpty) {
      if (_descSuggestions.isNotEmpty && mounted) {
        setState(() => _descSuggestions = []);
      }
      return;
    }
    if (_fetchingDescSuggestions) return;
    _fetchingDescSuggestions = true;
    try {
      final repo = ref.read(repoProvider);
      final suggestions = await repo.transactionDescriptionSuggestions(
        query: text,
        accountId: _accountId,
        limit: 6,
      );
      if (mounted) {
        setState(() {
          _descSuggestions = suggestions.where((s) => s != text).toList();
        });
      }
    } catch (_) {
    } finally {
      _fetchingDescSuggestions = false;
    }
  }

  Future<void> _load() async {
    try {
      final repo = ref.read(repoProvider);
      final accs = await repo.accounts(includeArchived: true);
      final curs = await repo.currencies();
      final s = await repo.settings();
      final t = widget.existing;
      final invoiceLines = t?.id == null
          ? const <InvoiceLine>[]
          : await repo.transactionItems(t!.id!);

      _accounts = accs;
      _currencies = curs;
      _settings = s;

      if (t != null) {
        _type = t.type;
        _accountId = t.type == OpType.transfer ? t.fromId : t.accountId;
        _toId = t.toId;
        _currency = t.currency;
        _sign = t.sign.isEmpty ? '+' : t.sign;
        _status = t.status;
        _cashboxId = t.cashboxId;
        _warehouseId = t.warehouseId;
        _expenseCategoryId = t.expenseCategoryId;
        _image = MediaPaths.toAbsolute(t.image);
        _date = t.date;
        _amount.text = Fmt.money(t.amount, 2).replaceAll(',', '');
        _rate.text = '${t.rate}';
        _desc.text = t.description;
        _ref.text = widget.isCopy ? '' : t.reference;
        _notes.text = widget.isCopy
            ? t.notes
                .replaceAll(
                  RegExp(
                    r'\s*(?:\[ORIG_TX:[^\]]+\]|\[#(?:sale_pay|pur_pay):[^\]]+\]|\[PURCHASE_(?:PAID|MODE):[^\]]+\])',
                  ),
                  '',
                )
                .trim()
            : t.notes;
        _invoiceLines = invoiceLines;
        if (!widget.isCopy) {
          var companionLinked = t.docKind == 'sale_payment' ||
              t.docKind == 'purchase_payment' ||
              (t.docKind == 'purchase' &&
                  Repo.hasPositivePurchasePaidTag(t.notes)) ||
              RegExp(r'\[#(?:sale_pay|pur_pay):\d+\]').hasMatch(t.notes);
          if (!companionLinked && t.id != null) {
            try {
              companionLinked = await repo.hasCompanionPayment(t.id!);
            } catch (_) {}
          }
          _hasCompanionPayment = companionLinked;
        } else {
          _hasCompanionPayment = false;
        }
      } else {
        if (widget.presetType != null) {
          _type = widget.presetType!;
        } else {
          final mapped = {
            'inflow': OpType.inflow,
            'outflow': OpType.outflow,
            'debit': OpType.debit,
            'credit': OpType.credit,
            'revenue': OpType.revenue,
            'expense': OpType.expense,
          };
          final def = s['defaultOp'];
          if (def != null && mapped.containsKey(def)) _type = mapped[def]!;
          final defNotes = s['defaultVoucherNotes']?.trim();
          if (defNotes != null && defNotes.isNotEmpty) {
            _notes.text = defNotes;
          }
        }
        _accountId =
            widget.presetAccountId ?? (accs.isNotEmpty ? accs.first.id : null);
      }

      final acc = accs.where((a) => a.id == _accountId).firstOrNull;
      if (t == null && acc != null) _currency = acc.currency;
      if (t == null && _isTransfer) {
        _syncTransferRate();
      }
    } catch (e) {
      if (mounted) {
        Sfx.error();
        showSnack(
          context,
          'تعذّر تحميل البيانات: $e',
          error: true,
          silent: true,
        );
      }
    } finally {
      if (mounted) {
        setState(() => _loading = false);
        unawaited(_loadCashboxMeta(ref.read(repoProvider)));
      }
    }
  }

  Future<void> _loadCashboxMeta(Repo repo) async {
    if (!repo.hasCustomDatabaseProvider && !AppDatabase.hasOpenDatabase) {
      return;
    }
    try {
      final results = await Future.wait<Object>([
        repo.cashboxes(),
        repo.expenseCategories(),
        repo.warehouses(),
      ]);
      if (!mounted) return;
      final cbs = results[0] as List<Cashbox>;
      final expCats = results[1] as List<ExpenseCategory>;
      final whs = results[2] as List<Warehouse>;
      if (cbs.isNotEmpty || expCats.isNotEmpty || whs.isNotEmpty) {
        setState(() {
          _cashboxes = cbs;
          _expenseCategories = expCats;
          _warehouses = whs;
        });
      }
    } catch (_) {}
  }

  @override
  void dispose() {
    _desc.removeListener(_onDescChanged);
    _amount.dispose();
    _rate.dispose();
    _desc.dispose();
    _ref.dispose();
    _notes.dispose();
    super.dispose();
  }

  Account? get _account =>
      _accounts.where((a) => a.id == _accountId).firstOrNull;

  Account? get _toAccount =>
      _accounts.where((a) => a.id == _toId).firstOrNull;

  double _rateOfCode(String code) {
    final norm = code.trim().toUpperCase();
    if (norm.isEmpty) return 1.0;
    for (final c in _currencies) {
      if (c.code.trim().toUpperCase() == norm) {
        var r = (c.rate.isFinite && c.rate > 0) ? c.rate : 1.0;
        if (r == 1.0) {
          final legacy = Fmt.parseAmount(_settings['rate_$norm'] ?? '') ??
              Fmt.parseAmount(_settings['rate_${code.trim()}'] ?? '');
          if (legacy != null && legacy > 0) r = legacy;
        }
        return r;
      }
    }
    final legacy = Fmt.parseAmount(_settings['rate_$norm'] ?? '') ??
        Fmt.parseAmount(_settings['rate_${code.trim()}'] ?? '');
    if (legacy != null && legacy > 0) return legacy;
    return 1.0;
  }

  void _syncTransferRate() {
    if (!_isTransfer) return;
    if (_accounts.length >= 2 && (_toId == null || _toId == _accountId)) {
      _toId = _accounts
          .firstWhere((a) => a.id != _accountId, orElse: () => _accounts.first)
          .id;
    }
    final fromAcc = _account;
    final toAcc = _toAccount;
    if (fromAcc != null && fromAcc.currency.trim().isNotEmpty) {
      _currency = fromAcc.currency.trim();
    }
    if (fromAcc != null &&
        toAcc != null &&
        fromAcc.currency.trim().isNotEmpty &&
        toAcc.currency.trim().isNotEmpty &&
        fromAcc.currency.trim().toUpperCase() !=
            toAcc.currency.trim().toUpperCase()) {
      final ratio = _rateOfCode(fromAcc.currency) / _rateOfCode(toAcc.currency);
      _rate.text = ratio.toStringAsFixed(4).replaceFirst(RegExp(r'\.?0+$'), '');
    } else {
      _rate.text = '1';
    }
  }

  bool get _isCreditSuspended {
    if (_type != OpType.debit) return false;
    final acc = _account;
    if (acc == null || acc.kind == AccountKind.supplier || !acc.isSuspended) {
      return false;
    }
    return true;
  }

  bool get _blocksNewCredit {
    if (!_isCreditSuspended) return false;
    final old = widget.existing;
    if (old == null || widget.isCopy || old.type != OpType.debit || old.accountId != _accountId) {
      return true;
    }
    final editedAmount = Fmt.parseAmount(_amount.text) ?? 0;
    return editedAmount > old.amount + 0.0001;
  }

  bool get _isTransfer => _type == OpType.transfer;

  /// تفاصيل فاتورة المبيعات (الأصناف) تظهر فقط لعمليات البيع (قبض أو عليه).
  bool get _hasInvoiceDetails =>
      _type == OpType.debit || _type == OpType.inflow;

  bool get _isCompanionFinancialLocked =>
      !widget.isCopy && widget.existing != null && _hasCompanionPayment;

  bool get _isStructuredTypeLocked {
    final old = widget.existing;
    if (old == null || widget.isCopy) return false;
    return _hasCompanionPayment ||
        old.docKind.isNotEmpty ||
        (old.originalTxId ?? '').trim().isNotEmpty ||
        _invoiceLines.isNotEmpty;
  }

  void _selectType(OpType next) {
    if (next == _type) return;
    if (_isCompanionFinancialLocked) {
      Sfx.reject();
      showSnack(
        context,
        'الفاتورة مرتبطة بدفعة مرافقة ولا يمكن تعديل قيمها المالية أو نوعها من هنا',
        error: true,
        silent: true,
      );
      return;
    }
    if (_isStructuredTypeLocked) {
      Sfx.reject();
      showSnack(
        context,
        'لا يمكن تغيير نوع الفاتورة أو المرتجع بعد الإنشاء للحفاظ على سلامة المخزون',
        error: true,
        silent: true,
      );
      return;
    }
    setState(() {
      _type = next;
      if (_isTransfer) {
        _syncTransferRate();
      } else if (widget.existing == null && _currency == _baseCurrencyCode) {
        _rate.text = '1';
      }
    });
  }

  void _openPosShortcut() {
    if (_saving) return;
    Sfx.click();
    final nav = Navigator.of(context);
    nav.pop();
    nav.push(
      MaterialPageRoute(
        builder: (_) => Scaffold(
          appBar: AppBar(title: Text(context.tr('🛒 المبيعات'))),
          body: const PosScreen(),
        ),
      ),
    );
  }

  Future<void> _save() async {
    // Acquire the lock synchronously, before unfocus/validation awaits.
    if (_saving || !mounted) return;
    setState(() {
      _saving = true;
      _saveSlow = false;
    });
    Timer? slowWarning;
    int? savedId;
    try {
      FocusScope.of(context).unfocus();
      if (!Sfx.muted) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      if (!mounted) return;
      final form = _formKey.currentState;
      if (form == null || !form.validate()) {
        Sfx.reject();
        return;
      }
      form.save();
      if (_accountId == null) throw StateError('اختر الحساب');
      if (_isTransfer && (_toId == null || _toId == _accountId)) {
        throw StateError('اختر حساب الوجهة (مختلفًا عن المصدر)');
      }
      final amount = Fmt.parseAmount(_amount.text);
      if (amount == null || amount <= 0) {
        throw StateError('أدخل مبلغًا صحيحًا أكبر من صفر');
      }
      final rate = Fmt.parseAmount(_rate.text);
      if (_isTransfer && (rate == null || rate <= 0)) {
        throw StateError('أدخل سعر صرف صحيحًا أكبر من صفر');
      }
      final effectiveCurrency = (_isTransfer &&
              _account != null &&
              _account!.currency.trim().isNotEmpty)
          ? _account!.currency.trim()
          : _currency;
      if (_isTransfer) {
        final fromCur =
            (_account?.currency ?? effectiveCurrency).trim().toUpperCase();
        final toCur = (_toAccount?.currency ?? '').trim().toUpperCase();
        if (fromCur.isNotEmpty &&
            toCur.isNotEmpty &&
            fromCur != toCur &&
            (rate! - 1.0).abs() < 1e-9) {
          final proceed = await confirmDialog(
            context,
            title: '⚠️ تأكيد سعر التحويل (1:1)',
            message:
                'حساب المصدر بعملة ($fromCur) وحساب الوجهة بعملة ($toCur)، '
                'لكن معامل التحويل يساوي 1.\nهل تريد المتابعة بمعامل تحويل 1:1؟',
            confirmText: 'متابعة بمعامل 1',
          );
          if (proceed != true || !mounted) return;
        }
      }
      final repo = ref.read(repoProvider);
      final now = DateTime.now();
      final old = widget.existing;
      final keepId = old != null && !widget.isCopy ? old.id : null;
      final isEdit = keepId != null && old != null;
      final me = ref.read(activeShiftOperatorProvider).valueOrNull ??
          ref.read(currentUserProvider).valueOrNull;
      final safeNotes = isEdit
          ? Repo.preserveInternalTxTags(_notes.text.trim(), old.notes)
          : _notes.text.trim();
      final lockFin = isEdit && _isCompanionFinancialLocked;
      final selectedExpCat = _expenseCategoryId == null
          ? null
          : _expenseCategories
              .where((c) => c.id == _expenseCategoryId)
              .firstOrNull;
      final effectiveCategory = selectedExpCat != null
          ? selectedExpCat.name
          : (isEdit ? old.category : '');
      final tx = Tx(
        id: keepId,
        accountId: lockFin
            ? old.accountId
            : (_isTransfer ? null : _accountId),
        accountKind: lockFin
            ? old.accountKind
            : (_account?.kind ??
                (isEdit ? old.accountKind : AccountKind.general)),
        type: lockFin ? old.type : _type,
        amount: lockFin ? old.amount : amount,
        currency: lockFin ? old.currency : effectiveCurrency,
        sign: lockFin ? old.sign : (_type == OpType.settle ? _sign : ''),
        fromId: lockFin ? old.fromId : (_isTransfer ? _accountId : null),
        toId: lockFin ? old.toId : (_isTransfer ? _toId : null),
        rate: lockFin ? old.rate : (rate ?? 1),
        description: _desc.text.trim(),
        reference: _ref.text.trim(),
        notes: safeNotes,
        category: effectiveCategory,
        attachment: isEdit ? old.attachment : '',
        attachmentHash: isEdit ? old.attachmentHash : '',
        image: _image,
        status: _status,
        syncState: isEdit ? old.syncState : 'synced',
        createdByUserId: old?.createdByUserId ?? me?.id,
        cashierName: old?.cashierName ?? me?.name ?? '',
        originalTxId: isEdit ? old.originalTxId : null,
        shiftId: isEdit ? old.shiftId : null,
        docKind: isEdit ? old.docKind : '',
        cashboxId: lockFin ? old.cashboxId : _cashboxId,
        warehouseId: lockFin ? old.warehouseId : _warehouseId,
        expenseCategoryId: lockFin ? old.expenseCategoryId : _expenseCategoryId,
        date: _date,
        createdAt: isEdit ? old.createdAt : now,
        updatedAt: now,
      );
      if (keepId == null) {
        List<Tx> duplicates = const [];
        try {
          duplicates =
              await repo.findDuplicates(tx).timeout(const Duration(seconds: 3));
        } catch (_) {
          // Advisory only; the in-flight lock is independent of this lookup.
        }
        if (!mounted) return;
        if (duplicates.isNotEmpty) {
          final proceed = await confirmDialog(context,
              title: '⚠️ عملية مكررة محتملة',
              message:
                  'توجد ${duplicates.length} عملية مماثلة. هل تريد المتابعة؟',
              confirmText: 'متابعة');
          if (proceed != true || !mounted) return;
        }
      }
      final canCopyInvoiceLines = !isEdit &&
          widget.isCopy &&
          old != null &&
          _invoiceLines.isNotEmpty &&
          _hasInvoiceDetails &&
          old.docKind != 'purchase' &&
          old.docKind != 'purchase_payment' &&
          old.docKind != 'sale_payment' &&
          (old.originalTxId ?? '').trim().isEmpty &&
          old.category != 'مرتجع مبيعات' &&
          !old.notes.contains('[ORIG_TX:');
      final List<InvoiceLine>? saleLines =
          canCopyInvoiceLines ? _invoiceLines : null;
      if (!Sfx.muted) {
        slowWarning = Timer(const Duration(seconds: 10), () {
          if (mounted) setState(() => _saveSlow = true);
        });
      }
      // [C4] تضمين OpType.revenue حتى تُخصم مبيعات نقطة البيع النقدية المنسوخة بشكل مطابق للحذف
      final shouldDeduct = canCopyInvoiceLines &&
          (_type == OpType.inflow ||
              _type == OpType.debit ||
              _type == OpType.revenue);
      savedId = await repo.saveTx(
        tx,
        items: saleLines,
        deductStock: shouldDeduct,
      );
      slowWarning?.cancel();
      if (mounted) bump(ref);

      var saved = tx.copyWith(id: savedId);
      try {
        final lookup = repo.transactionById(savedId);
        saved = await (Sfx.muted
                ? lookup
                : lookup.timeout(const Duration(seconds: 2))) ??
            saved;
      } catch (_) {}
      final targetAcc = _account;
      final sub = ref.read(subscriptionProvider).valueOrNull;
      final isLocalMode = sub?.status == 'none';
      final autoShare = !isLocalMode &&
          !_isTransfer &&
          keepId == null &&
          TxShare.isAutoShareConfigured(targetAcc);
      var share = TxShareOutcome.skipped;
      if (autoShare && targetAcc != null && mounted) {
        try {
          share = await TxShare.sendNow(context, ref,
                  tx: saved, account: targetAcc, silentIfNoPhone: false)
              .timeout(const Duration(seconds: 15));
        } catch (_) {
          share = TxShareOutcome.failed;
        }
      } else if (!_isTransfer && !Sfx.muted) {
        unawaited(
          TxShare.generate(repo: repo, tx: saved, account: targetAcc)
              .then<void>((_) {}, onError: (Object _, StackTrace __) {}),
        );
      }
      if (!mounted) return;
      bump(ref);
      final rootNavContext =
          Navigator.of(context, rootNavigator: true).context;
      final message = StringBuffer(keepId != null
          ? 'تم تعديل العملية وتحديث الرصيد ✅'
          : 'تم حفظ العملية وتحديث الرصيد ✅');
      if (share == TxShareOutcome.opened) {
        message.write(' — تم فتح تطبيق المشاركة');
      }
      if (share == TxShareOutcome.failed) {
        message.write(' — تعذّر فتح المشاركة؛ الحفظ المحلي ناجح');
      }
      showSnack(context, message.toString(),
          error: share == TxShareOutcome.failed, silent: true);
      Navigator.pop(context, true);
      if (widget.existing == null || widget.isCopy) {
        Sfx.opCreated();
        if (!isLocalMode && !autoShare && !Sfx.muted && rootNavContext.mounted) {
          unawaited(
            showTxSuccessDialog(
              rootNavContext,
              ref,
              tx: saved,
              account: targetAcc,
            ),
          );
        }
      } else {
        Sfx.success();
      }
    } catch (e) {
      if (!mounted) return;
      Sfx.error();
      if (savedId != null) {
        bump(ref);
        showSnack(context, 'تم الحفظ محليًا، لكن تعذّر إكمال خطوة لاحقة: $e',
            error: true);
        Navigator.pop(context, true);
      } else {
        final msg = e is AccountCreditSuspendedException
            ? e.message
            : (e is StateError ? e.message : 'تعذّر حفظ العملية: $e');
        showSnack(context, msg, error: true, silent: true);
      }
    } finally {
      slowWarning?.cancel();
      if (mounted) {
        setState(() {
          _saving = false;
          _saveSlow = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return const SizedBox(
        height: 220,
        child: Center(child: CircularProgressIndicator()),
      );
    }
    if (_accounts.isEmpty) {
      return Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const EmptyState(
              icon: Icons.person_off_outlined,
              title: 'لا توجد حسابات',
              message: 'أضف حسابًا أولًا قبل تسجيل أي عملية.',
            ),
            const SizedBox(height: 12),
            FilledButton(
              onPressed: () => Navigator.pop(context),
              child: Text(context.tr('حسنًا')),
            ),
          ],
        ),
      );
    }
    final title = widget.isCopy
        ? '🔁 تكرار عملية'
        : (widget.existing != null ? '✏️ تعديل عملية' : '＋ عملية جديدة');
    return PopScope(
      canPop: !_saving,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // ترويسة زرقاء مدمجة مع أيقونة فاتورة مبيعات وزر الإغلاق X
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            decoration: const BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topRight,
                end: Alignment.bottomLeft,
                colors: [Color(0xFF1E3A5F), AppColors.primary],
              ),
            ),
            child: Row(
              children: [
                const Icon(Icons.edit_note_rounded,
                    color: Colors.white, size: 20),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    title,
                    style: const TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.w800,
                      fontSize: 15,
                    ),
                  ),
                ),
                if (_hasInvoiceDetails)
                  IconButton(
                    tooltip: context.tr('فتح شاشة المبيعات لإضافة الفاتورة'),
                    visualDensity: VisualDensity.compact,
                    constraints: const BoxConstraints(
                      minWidth: 32,
                      minHeight: 32,
                    ),
                    padding: EdgeInsets.zero,
                    icon: const Icon(
                      Icons.point_of_sale_rounded,
                      color: Colors.white,
                      size: 19,
                    ),
                    onPressed: _saving ? null : _openPosShortcut,
                  ),
                const SizedBox(width: 4),
                InkWell(
                  onTap: _saving ? null : () => Navigator.pop(context),
                  borderRadius: BorderRadius.circular(20),
                  child: const Padding(
                    padding: EdgeInsets.all(4),
                    child: Icon(Icons.close, color: Colors.white, size: 20),
                  ),
                ),
              ],
            ),
          ),
          Flexible(
            child: Form(
              key: _formKey,
              autovalidateMode: AutovalidateMode.onUserInteraction,
              child: SingleChildScrollView(
                keyboardDismissBehavior:
                    ScrollViewKeyboardDismissBehavior.onDrag,
                padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // ══ الصف 1: نوع العملية (بارتفاع 38px: عليه 🔴 | له 🟢 | أخرى ▾) ══
                    _compactTypeBar(),
                    const SizedBox(height: 8),

                    if (_isCompanionFinancialLocked) ...[
                      _companionLockedBanner(),
                      const SizedBox(height: 8),
                    ],

                    // ══ الصف 2: الحساب + التاريخ في صف واحد ══
                    _accountAndDateRow(),
                    if (_isCreditSuspended) ...[
                      const SizedBox(height: 8),
                      _creditSuspendedBanner(),
                    ],
                    const SizedBox(height: 8),

                    // ══ الصف 3: المبلغ + العملة في صف واحد ══
                    _amountRow(),
                    const SizedBox(height: 8),

                    // ══ الصف 4: البيان / الوصف + أيقونة الكاميرا/المعرض المدمجة ══
                    _descriptionWithImageField(),

                    if (_isCashType && _cashboxes.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      _cashboxAndExpenseRow(),
                    ],
                    if (!_isTransfer &&
                        _warehouses.length > 1 &&
                        (_invoiceLines.isNotEmpty ||
                            widget.isCopy ||
                            (widget.existing?.warehouseId != null))) ...[
                      const SizedBox(height: 8),
                      _warehouseSelectorRow(),
                    ],

                    if (_saveSlow)
                      const Padding(
                        padding: EdgeInsets.only(top: 6),
                        child: Text(
                          'الحفظ أبطأ من المعتاد. ننتظر نتيجة قاعدة البيانات؛ لا تُكرر العملية.',
                          textAlign: TextAlign.center,
                          style: TextStyle(color: Colors.orange, fontSize: 12),
                        ),
                      ),
                    const SizedBox(height: 10),

                    // زر «حفظ العملية» بعرض النافذة بالكامل (بدون زر إلغاء سفلي)
                    SizedBox(
                      width: double.infinity,
                      height: 42,
                      child: FilledButton.icon(
                        style: FilledButton.styleFrom(
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                          textStyle: const TextStyle(
                            fontSize: 14.5,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                        onPressed: (_saving || _blocksNewCredit) ? null : _save,
                        icon: _saving
                            ? const SizedBox(
                                width: 18,
                                height: 18,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: Colors.white,
                                ),
                              )
                            : Icon(
                                _blocksNewCredit
                                    ? Icons.block_rounded
                                    : Icons.save_outlined,
                                size: 19,
                              ),
                        label: Text(
                          _saving
                              ? 'جارٍ الحفظ...'
                              : (_blocksNewCredit
                                  ? 'البيع الآجل موقوف لهذا الحساب'
                                  : 'حفظ العملية'),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// الصف الأول: شريط أزرار نحيف ومدمج بارتفاع 38px يضم [عليه 🔴] و[له 🟢] و[أخرى ▾].
  Widget _compactTypeBar() {
    final isAlayh = _type == OpType.debit;
    final isLahu = _type == OpType.credit;
    final isOther = !isAlayh && !isLahu;
    const otherTypes = <OpType>[
      OpType.transfer,
      OpType.expense,
      OpType.settle,
      OpType.inflow,
      OpType.outflow,
      OpType.revenue,
    ];

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        SizedBox(
          height: 38,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(
                flex: 4,
                child: InkWell(
                  onTap: () => _selectType(OpType.debit),
                  borderRadius: BorderRadius.circular(10),
                  child: Container(
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: isAlayh
                          ? Colors.red.withValues(alpha: 0.12)
                          : AppColors.surface2Of(context),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color:
                            isAlayh ? Colors.red : AppColors.borderOf(context),
                        width: isAlayh ? 1.8 : 1,
                      ),
                    ),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        const Text('🔴', style: TextStyle(fontSize: 13)),
                        const SizedBox(width: 5),
                        Text(
                          'عليه',
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w800,
                            color: isAlayh
                                ? Colors.red.shade800
                                : AppColors.textOf(context),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                flex: 4,
                child: InkWell(
                  onTap: () => _selectType(OpType.credit),
                  borderRadius: BorderRadius.circular(10),
                  child: Container(
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: isLahu
                          ? Colors.green.withValues(alpha: 0.12)
                          : AppColors.surface2Of(context),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color:
                            isLahu ? Colors.green : AppColors.borderOf(context),
                        width: isLahu ? 1.8 : 1,
                      ),
                    ),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        const Text('🟢', style: TextStyle(fontSize: 13)),
                        const SizedBox(width: 5),
                        Text(
                          'له',
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w800,
                            color: isLahu
                                ? Colors.green.shade800
                                : AppColors.textOf(context),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                flex: 3,
                child: PopupMenuButton<OpType>(
                  tooltip: context.tr('أنواع عمليات أخرى'),
                  onSelected: _selectType,
                  itemBuilder: (_) => [
                    for (final t in otherTypes)
                      PopupMenuItem<OpType>(
                        value: t,
                        height: 36,
                        child: Row(
                          children: [
                            Text(t.icon, style: const TextStyle(fontSize: 14)),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                t.label,
                                style: TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: _type == t
                                      ? FontWeight.w800
                                      : FontWeight.w600,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                  ],
                  child: Container(
                    alignment: Alignment.center,
                    padding: const EdgeInsets.symmetric(horizontal: 6),
                    decoration: BoxDecoration(
                      color: isOther
                          ? AppColors.primaryOf(context).withValues(alpha: 0.12)
                          : AppColors.surface2Of(context),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color: isOther
                            ? AppColors.primaryOf(context)
                            : AppColors.borderOf(context),
                        width: isOther ? 1.8 : 1,
                      ),
                    ),
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Text(
                            isOther ? _type.label : 'أخرى',
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w800,
                              color: isOther
                                  ? AppColors.primaryOf(context)
                                  : AppColors.text2Of(context),
                            ),
                          ),
                          const SizedBox(width: 2),
                          Icon(
                            Icons.arrow_drop_down_rounded,
                            size: 18,
                            color: isOther
                                ? AppColors.primaryOf(context)
                                : AppColors.text2Of(context),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
        if (_type == OpType.settle) ...[
          const SizedBox(height: 6),
          _signPicker(),
        ],
      ],
    );
  }

  /// الصف الثاني: قائمة «الحساب» وبجوارها في نفس الصف زر اختيار «التاريخ».
  Widget _accountAndDateRow() {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              flex: 6,
              child: DropdownButtonFormField<int>(
                initialValue: _accountId,
                isExpanded: true,
                decoration: InputDecoration(
                  labelText: _isTransfer ? 'من حساب' : 'الحساب',
                  isDense: true,
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 9,
                  ),
                ),
                items: _accounts
                    .map(
                      (a) => DropdownMenuItem(
                        value: a.id,
                        child: Text(
                          '${a.kind.icon} ${a.name}',
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 13),
                        ),
                      ),
                    )
                    .toList(),
                onChanged: _isCompanionFinancialLocked
                    ? null
                    : (v) {
                        setState(() {
                          _accountId = v;
                          if (_toId == v) _toId = null;
                          final acc = _account;
                          if (_isTransfer) {
                            _syncTransferRate();
                          } else if (acc != null && widget.existing == null) {
                            _currency = acc.currency;
                          }
                        });
                      },
                validator: (v) => v == null ? 'اختر الحساب' : null,
              ),
            ),
            const SizedBox(width: 6),
            Expanded(
              flex: 4,
              child: InkWell(
                borderRadius: BorderRadius.circular(10),
                onTap: () async {
                  final d = await showDatePicker(
                    context: context,
                    initialDate: _date,
                    firstDate: DateTime(2015),
                    lastDate: DateTime(2100),
                  );
                  if (d != null) setState(() => _date = d);
                },
                child: InputDecorator(
                  decoration: InputDecoration(
                    labelText: context.tr('التاريخ'),
                    isDense: true,
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 9,
                    ),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        Icons.event_outlined,
                        size: 15,
                        color: AppColors.primaryOf(context),
                      ),
                      const SizedBox(width: 4),
                      Expanded(
                        child: Text(
                          Fmt.date(_date),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
        if (_isTransfer) ...[
          const SizedBox(height: 8),
          DropdownButtonFormField<int>(
            key: ValueKey('to_$_accountId'),
            initialValue: _toId,
            isExpanded: true,
            decoration: InputDecoration(
              labelText: context.tr('إلى حساب'),
              isDense: true,
              contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
            ),
            items: _accounts
                .where((a) => a.id != _accountId)
                .map(
                  (a) => DropdownMenuItem(
                    value: a.id,
                    child: Text(
                      '${a.kind.icon} ${a.name}',
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 13),
                    ),
                  ),
                )
                .toList(),
            onChanged: _isCompanionFinancialLocked
                ? null
                : (v) => setState(() {
                      _toId = v;
                      _syncTransferRate();
                    }),
            validator: (v) => v == null ? 'اختر حساب الوجهة' : null,
          ),
        ],
      ],
    );
  }

  /// الصف الثالث: حقل «المبلغ *» وبجواره قائمة «العملة» المختصرة.
  Widget _amountRow() {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          flex: 6,
          child: TextFormField(
            controller: _amount,
            enabled: !_isCompanionFinancialLocked,
            readOnly: _isCompanionFinancialLocked,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            inputFormatters: const [ThousandsFormatter()],
            style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700),
            decoration: InputDecoration(
              labelText: context.tr('المبلغ *'),
              hintText: '0.00',
              isDense: true,
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 10,
                vertical: 10,
              ),
              suffixIcon: IconButton(
                visualDensity: VisualDensity.compact,
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 30, minHeight: 30),
                tooltip: context.tr('آلة حاسبة'),
                icon: const Icon(Icons.calculate_outlined, size: 18),
                onPressed: _isCompanionFinancialLocked
                    ? null
                    : () async {
                        final v = await openCalculator(
                          context,
                          initial: _amount.text,
                        );
                        if (v == null) return;
                        setState(() {
                          _amount.text =
                              v == v.roundToDouble() ? '${v.toInt()}' : '$v';
                        });
                      },
              ),
            ),
            validator: (v) {
              final n = Fmt.parseAmount(v ?? '');
              if (n == null || n <= 0) return 'مبلغ غير صالح';
              return null;
            },
          ),
        ),
        const SizedBox(width: 6),
        Expanded(
          flex: 4,
          child: DropdownButtonFormField<String>(
            key: ValueKey('cur_${_currency}_${_isTransfer}_$_isCompanionFinancialLocked'),
            initialValue: _currencies.any((c) => c.code == _currency)
                ? _currency
                : (_currencies.isNotEmpty ? _currencies.first.code : null),
            isExpanded: true,
            decoration: InputDecoration(
              labelText: context.tr('العملة'),
              isDense: true,
              contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 9),
            ),
            items: _currencies
                .map(
                  (c) => DropdownMenuItem(
                    value: c.code,
                    child: Text(
                      '${c.symbol} ${c.code}',
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 12.5),
                    ),
                  ),
                )
                .toList(),
            onChanged: (_isTransfer ||
                    _isCompanionFinancialLocked ||
                    (_type != OpType.revenue &&
                        _type != OpType.expense &&
                        _account != null &&
                        _account!.currency.trim().isNotEmpty))
                ? null
                : (v) async {
                    setState(() => _currency = v ?? _currency);
                    if (_currency != _baseCurrencyCode) {
                      try {
                        final st = await ref.read(repoProvider).settings();
                        final r = st['rate_$_currency'];
                        if (r != null && mounted) {
                          setState(() => _rate.text = r);
                        }
                      } catch (_) {}
                    }
                  },
          ),
        ),
        if (_isTransfer || _currency != _baseCurrencyCode) ...[
          const SizedBox(width: 6),
          Expanded(
            flex: 3,
            child: TextFormField(
              controller: _rate,
              enabled: !_isCompanionFinancialLocked,
              readOnly: _isCompanionFinancialLocked,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              style: const TextStyle(fontSize: 13),
              decoration: InputDecoration(
                labelText: context.tr('الصرف'),
                isDense: true,
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 8,
                  vertical: 10,
                ),
              ),
            ),
          ),
        ],
      ],
    );
  }

  /// الصف الرابع: حقل «البيان / الوصف» وبداخله في طرفه الأيسر أيقونة الكاميرا/المعرض لإرفاق صورة
  /// مع شريط اقتراحات ذكي وسريع مدمج من العمليات السابقة.
  Widget _descriptionWithImageField() {
    final hasImage = _image.isNotEmpty && File(_image).existsSync();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        TextFormField(
          controller: _desc,
          style: const TextStyle(fontSize: 13.5),
          decoration: InputDecoration(
            isDense: true,
            labelText: context.tr('البيان / الوصف'),
            hintText: context.tr('وصف مختصر (اختياري)'),
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 10,
              vertical: 10,
            ),
            suffixIconConstraints: const BoxConstraints(minWidth: 36, minHeight: 34),
            suffixIcon: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (hasImage) ...[
                  ClipRRect(
                    borderRadius: BorderRadius.circular(5),
                    child: Image.file(
                      File(_image),
                      width: 24,
                      height: 24,
                      fit: BoxFit.cover,
                      cacheWidth: crispCacheWidth(context, 24),
                      filterQuality: FilterQuality.medium,
                    ),
                  ),
                  IconButton(
                    tooltip: context.tr('إزالة الصورة'),
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(minWidth: 26, minHeight: 26),
                    icon: Icon(
                      Icons.close_rounded,
                      size: 16,
                      color: AppColors.dangerOf(context),
                    ),
                    onPressed: () => setState(() => _image = ''),
                  ),
                ],
                PopupMenuButton<String>(
                  tooltip: context.tr('إرفاق صورة'),
                  onSelected: (v) {
                    if (v == 'camera') {
                      _captureImage();
                    } else if (v == 'gallery') {
                      _pickImage();
                    }
                  },
                  itemBuilder: (_) => const [
                    PopupMenuItem<String>(
                      value: 'camera',
                      height: 36,
                      child: Row(
                        children: [
                          Icon(Icons.photo_camera_outlined, size: 18),
                          SizedBox(width: 8),
                          Text('التقاط بالكاميرا', style: TextStyle(fontSize: 13)),
                        ],
                      ),
                    ),
                    PopupMenuItem<String>(
                      value: 'gallery',
                      height: 36,
                      child: Row(
                        children: [
                          Icon(Icons.photo_library_outlined, size: 18),
                          SizedBox(width: 8),
                          Text('اختيار من المعرض', style: TextStyle(fontSize: 13)),
                        ],
                      ),
                    ),
                  ],
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    child: Icon(
                      hasImage
                          ? Icons.photo_camera_back_rounded
                          : Icons.camera_alt_outlined,
                      size: 19,
                      color: AppColors.primaryOf(context),
                    ),
                  ),
                ),
              ],
            ),
          ),
          textInputAction: TextInputAction.done,
        ),
        if (_descSuggestions.isNotEmpty) ...[
          const SizedBox(height: 5),
          SizedBox(
            height: 27,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: _descSuggestions.length,
              separatorBuilder: (_, __) => const SizedBox(width: 5),
              itemBuilder: (ctx, i) {
                final s = _descSuggestions[i];
                return InkWell(
                  borderRadius: BorderRadius.circular(14),
                  onTap: () {
                    _desc.text = s;
                    _desc.selection = TextSelection.fromPosition(
                      TextPosition(offset: s.length),
                    );
                    setState(() => _descSuggestions = []);
                  },
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
                    decoration: BoxDecoration(
                      color: AppColors.surface2Of(context),
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(
                        color: AppColors.primaryOf(context).withValues(alpha: 0.3),
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.history_rounded,
                          size: 13,
                          color: AppColors.primaryOf(context),
                        ),
                        const SizedBox(width: 4),
                        Text(
                          s,
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                            color: AppColors.textOf(context),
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
      ],
    );
  }

  Future<void> _pickImage() async {
    final x = await ImagePicker().pickImage(
      source: ImageSource.gallery,
      imageQuality: 82,
    );
    if (x == null) return;
    final saved = await saveImageBytes(await x.readAsBytes(), prefix: 'tx');
    if (mounted) setState(() => _image = saved);
  }

  Future<void> _captureImage() async {
    try {
      if (!await NexKeepAlive.hasPermission(NexKeepAlive.permCamera)) {
        final granted =
            await NexKeepAlive.requestPermission(NexKeepAlive.permCamera);
        if (!granted) return;
      }
      final x = await ImagePicker().pickImage(
        source: ImageSource.camera,
        imageQuality: 82,
      );
      if (x == null) return;
      final saved = await saveImageBytes(await x.readAsBytes(), prefix: 'tx');
      if (mounted) setState(() => _image = saved);
    } catch (e) {
      if (mounted) showSnack(context, 'تعذّر فتح الكاميرا', error: true);
    }
  }

  Widget _companionLockedBanner() {
    final warn = AppColors.accentOf(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: warn.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: warn.withValues(alpha: 0.4)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Icon(Icons.lock_outline_rounded, color: warn, size: 18),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'الفاتورة مرتبطة بدفعة مرافقة',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w800,
                    color: warn,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  'لا يمكن تعديل المبلغ الإجمالي أو العملة أو الحساب من هنا؛ '
                  'يمكنك تعديل الوصف أو التاريخ أو المرفق فقط.',
                  style: TextStyle(
                    fontSize: 11.5,
                    color: AppColors.text2Of(context),
                    height: 1.4,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _creditSuspendedBanner() {
    final acc = _account;
    if (acc == null) return const SizedBox.shrink();
    final isOwner = ref.watch(isOwnerProvider).valueOrNull ?? false;
    final danger = AppColors.dangerOf(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: danger.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: danger.withValues(alpha: 0.35)),
      ),
      child: Row(
        children: [
          Icon(Icons.block_rounded, color: danger, size: 18),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'البيع الآجل موقوف لهذا الحساب',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w800,
                    color: danger,
                  ),
                ),
                if (acc.suspendedReason.trim().isNotEmpty)
                  Text(
                    acc.suspendedReason.trim(),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11,
                      color: AppColors.text2Of(context),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(width: 6),
          TextButton(
            style: TextButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            ),
            onPressed: _saving
                ? null
                : () async {
                    try {
                      final repo = ref.read(repoProvider);
                      if (isOwner) {
                        await repo.setAccountCreditSuspended(
                          acc.id!,
                          suspended: false,
                        );
                        bump(ref);
                        await _load();
                        if (mounted) {
                          showSnack(context, 'تمت إعادة تفعيل البيع الآجل ✅');
                        }
                      } else {
                        await repo.requestCreditReactivation(acc.id!);
                        bump(ref);
                        if (mounted) {
                          showSnack(context, 'تم إرسال طلب التفعيل إلى المدير 📩');
                        }
                      }
                    } catch (e) {
                      if (mounted) {
                        showSnack(context, '$e', error: true);
                      }
                    }
                  },
            child: Text(
              isOwner ? 'إعادة تفعيل' : 'طلب تفعيل',
              style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w800),
            ),
          ),
        ],
      ),
    );
  }

  Widget _signPicker() {
    return RadioGroup<String>(
      groupValue: _sign,
      onChanged: (v) {
        if (v != null) setState(() => _sign = v);
      },
      child: Row(
        children: [
          Expanded(
            child: RadioListTile<String>(
              value: '+',
              title: Text(
                context.tr('بالزيادة (+)'),
                style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700),
              ),
              contentPadding: EdgeInsets.zero,
              dense: true,
            ),
          ),
          Expanded(
            child: RadioListTile<String>(
              value: '-',
              title: Text(
                context.tr('بالنقصان (−)'),
                style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700),
              ),
              contentPadding: EdgeInsets.zero,
              dense: true,
            ),
          ),
        ],
      ),
    );
  }

  bool get _isCashType =>
      _type == OpType.inflow ||
      _type == OpType.outflow ||
      _type == OpType.revenue ||
      _type == OpType.expense;

  bool get _isExpenseType => _type == OpType.expense || _type == OpType.outflow;

  Widget _cashboxAndExpenseRow() {
    final validCbIds = _cashboxes.map((c) => c.id).whereType<int>().toSet();
    final safeCbVal =
        (_cashboxId != null && validCbIds.contains(_cashboxId)) ? _cashboxId : null;
    final validCatIds =
        _expenseCategories.map((c) => c.id).whereType<int>().toSet();
    final safeCatVal = (_expenseCategoryId != null &&
            validCatIds.contains(_expenseCategoryId))
        ? _expenseCategoryId
        : null;
    return Row(
      children: [
        Expanded(
          child: DropdownButtonFormField<int?>(
            key: ValueKey('cb_${safeCbVal}_${_cashboxes.length}'),
            initialValue: safeCbVal,
            isExpanded: true,
            decoration: InputDecoration(
              labelText: context.tr('الصندوق / الخزينة'),
              isDense: true,
              contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
            ),
            items: [
              DropdownMenuItem<int?>(
                value: null,
                child: Text(context.tr('تلقائي (الصندوق الافتراضي)'),
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 12)),
              ),
              for (final c in _cashboxes)
                DropdownMenuItem<int?>(
                  value: c.id,
                  child: Text(
                    '${c.name} (${c.currency})',
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
            ],
            onChanged: _isCompanionFinancialLocked
                ? null
                : (v) => setState(() => _cashboxId = v),
          ),
        ),
        if (_isExpenseType && _expenseCategories.isNotEmpty) ...[
          const SizedBox(width: 6),
          Expanded(
            child: DropdownButtonFormField<int?>(
              key: ValueKey('ec_${safeCatVal}_${_expenseCategories.length}'),
              initialValue: safeCatVal,
              isExpanded: true,
              decoration: InputDecoration(
                labelText: context.tr('بند المصروف'),
                isDense: true,
                contentPadding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
              ),
              items: [
                DropdownMenuItem<int?>(
                  value: null,
                  child: Text(context.tr('عام'),
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 12)),
                ),
                for (final cat in _expenseCategories)
                  DropdownMenuItem<int?>(
                    value: cat.id,
                    child: Text(
                      cat.name,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 12),
                    ),
                  ),
              ],
              onChanged: _isCompanionFinancialLocked
                  ? null
                  : (v) => setState(() => _expenseCategoryId = v),
            ),
          ),
        ],
      ],
    );
  }

  Widget _warehouseSelectorRow() {
    final validWhIds = _warehouses.map((w) => w.id).whereType<int>().toSet();
    final safeWhVal =
        (_warehouseId != null && validWhIds.contains(_warehouseId))
            ? _warehouseId
            : null;
    return DropdownButtonFormField<int?>(
      key: ValueKey('wh_${safeWhVal}_${_warehouses.length}'),
      initialValue: safeWhVal,
      isExpanded: true,
      decoration: InputDecoration(
        labelText: context.tr('المخزن'),
        prefixIcon: const Icon(Icons.warehouse_outlined, size: 18),
        isDense: true,
        contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
      ),
      items: [
        const DropdownMenuItem<int?>(
          value: null,
          child: Text(
            'تلقائي (المخزن الافتراضي)',
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 12),
          ),
        ),
        for (final w in _warehouses)
          DropdownMenuItem<int?>(
            value: w.id,
            child: Text(
              w.isDefault ? '${w.name} (رئيسي)' : w.name,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 12),
            ),
          ),
      ],
      onChanged: _isCompanionFinancialLocked
          ? null
          : (v) => setState(() => _warehouseId = v),
    );
  }
}
