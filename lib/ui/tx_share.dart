import 'trial_ui.dart' show showFeatureUpgradeSheet;
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:share_plus/share_plus.dart';

import '../core/accounting.dart';
import '../core/format.dart';
import '../core/media_paths.dart';
import '../core/models.dart';
import '../core/receipt_image.dart';
import '../core/theme.dart';
import '../core/whatsapp.dart';
import '../data/providers.dart';
import '../data/repository.dart';
import 'widgets.dart';
import '../core/l10n.dart';

/// توليد صورة إيصال العملية وإرسالها عبر واتساب.
///
/// المسار كاملًا بلا نافذة مشاركة: تُولَّد الصورة، تُحفظ في العملية، ثم
/// تُفتح محادثة العميل مباشرة ومعها الصورة والنص.
enum TxShareOutcome { skipped, opened, failed }

/// نبرة رسالة التذكير بسداد الرصيد المستحق (عليكم).
enum DebtReminderTone { friendly, formal, firm }

class TxShare {
  /// يتحقق هل المسار يعود لصورة إيصال مولّدة آلياً أم لصورة إثبات/مرفق التقطها المستخدم.
  static bool isGeneratedReceiptPath(String rawPath) {
    final norm = rawPath.trim().replaceAll('\\', '/').toLowerCase();
    if (norm.isEmpty) return false;
    final fileName = norm.split('/').last;
    return norm.contains('/receipts/') || fileName.startsWith('receipt-');
  }

  /// يعيد المسار المطلق الفعلي لصورة الإثبات المرفقة بالعملية إن وُجدت على القرص.
  static String resolveAttachedProofPhotoPath(Tx tx) {
    for (final raw in [tx.image, tx.attachment]) {
      final clean = raw.trim();
      if (clean.isEmpty || isGeneratedReceiptPath(clean)) continue;
      final abs = MediaPaths.toAbsolute(clean);
      if (abs.isNotEmpty && File(abs).existsSync()) {
        return abs;
      }
    }
    return '';
  }

  /// يولّد صورة الإيصال محلياً (للقراءة فقط) دون أي تعديل على سجل العملية
  /// في قاعدة البيانات أو تسجيل أي عملية مزامنة.
  static Future<String> renderReceiptFile({
    required Repo repo,
    required Tx tx,
    required Account? account,
  }) async {
    final settings = await repo.settings();
    final currencies = await repo.currencies();
    final items = tx.id == null
        ? const <InvoiceLine>[]
        : await repo.transactionItems(tx.id!);
    final cur = currencies.firstWhere(
      (c) => c.code == tx.currency,
      orElse: () => kDefaultCurrencies.first,
    );
    double? after;
    if (account != null) {
      try {
        after = await repo.balanceOf(account);
      } catch (_) {
        after = null;
      }
    }

    return buildReceiptImage(
      ReceiptData.fromTx(
        tx: tx,
        account: account,
        currency: cur,
        balanceAfter: after,
        settings: settings,
        items: items,
      ),
    );
  }

  /// يعيد توليد صورة الإيصال ويحفظ مسارها في العملية (عند الطلب الصريح فقط).
  static Future<String> generate({
    required Repo repo,
    required Tx tx,
    required Account? account,
  }) async {
    final path = await renderReceiptFile(
      repo: repo,
      tx: tx,
      account: account,
    );
    if (tx.id != null) {
      await repo.updateTxImage(tx.id!, path);
    }
    return path;
  }

  /// نص الرسالة المرافقة للسند أو الإشعار النصي المباشر.
  /// (الملاحظة 1) يقتصر نص الإشعار على عرض البيانات الأساسية فقط (رقم الفاتورة واسم الموظف/المستخدم)
  /// مع وضع التاريخ ورقم الهاتف قبل العنصر الأخير مباشرة.
  static Future<String> caption({
    required Repo repo,
    required Tx tx,
    required Account? account,
  }) async {
    final st = await repo.settings();
    final org = (st['businessName'] ?? '').trim();
    final items = tx.id == null
        ? const <InvoiceLine>[]
        : await repo.transactionItems(tx.id!);

    final rawRef = tx.reference
        .trim()
        .replaceFirst(RegExp(r'^#+'), '')
        .replaceFirst(RegExp(r'#+$'), '')
        .trim();
    final devicePrefix = Fmt.singleLetterDevicePrefix(
      st['sync.deviceId'] ?? '',
      configuredPrefix: st['devicePrefix'],
    );
    final String refCode;
    if (rawRef.isNotEmpty) {
      refCode = rawRef;
    } else if (tx.id != null) {
      refCode = devicePrefix.isNotEmpty
          ? '$devicePrefix-${tx.id!.toString().padLeft(5, '0')}'
          : '${tx.id}';
    } else {
      refCode = '';
    }

    final desc = Fmt.stripInternalTags(tx.description);
    final isPosInvoice = items.isNotEmpty ||
        desc.startsWith('فاتورة مبيعات') ||
        desc.startsWith('فاتورة نقدية');

    final currencies = await repo.currencies();
    final cur = currencies.firstWhere(
      (c) => c.code == tx.currency,
      orElse: () => kDefaultCurrencies.first,
    );
    final amountFormatted = '${Fmt.money(tx.amount, cur.decimal)} ${cur.symbol}';

    String balanceLine = '';
    double? currentBalance;
    if (account != null) {
      try {
        final bal = await repo.balanceOf(account);
        currentBalance = bal;
        final balFormatted = Fmt.money(bal.abs(), cur.decimal);
        final dir = bal > 0 ? 'عليكم' : (bal < 0 ? 'لكم' : 'خالص');
        balanceLine = '• *الرصيد الحالي لحسابكم:* $balFormatted ${cur.symbol} ($dir)';
      } catch (_) {}
    }

    final isPaymentOrReduction = !isPosInvoice &&
        (tx.type == OpType.inflow ||
            tx.type == OpType.credit ||
            tx.type == OpType.settle);
    final effOnAccount = (account != null && account.id != null)
        ? tx.effectOn(account.id!)
        : null;
    final prevBalance = (currentBalance != null && effOnAccount != null)
        ? currentBalance - effOnAccount
        : null;
    final clearedDebt = isPaymentOrReduction &&
        prevBalance != null &&
        prevBalance > 0.005 &&
        effOnAccount != null &&
        effOnAccount < 0 &&
        currentBalance != null &&
        currentBalance.abs() < 0.005;
    final overpaidDebt = isPaymentOrReduction &&
        prevBalance != null &&
        prevBalance > 0.005 &&
        effOnAccount != null &&
        effOnAccount < 0 &&
        currentBalance != null &&
        currentBalance < -0.005;

    String docTitle;
    String introLine;
    String amountLabel;
    String closingNote = '';
    if (isPosInvoice) {
      if (tx.type == OpType.revenue) {
        docTitle = 'فاتورة مبيعات (نقداً)';
        introLine = 'شكراً لتعاملكم معنا، تم استلام قيمة فاتورتكم نقداً بنجاح:';
        amountLabel = 'المبلغ المستلم';
      } else {
        docTitle = 'فاتورة مبيعات (آجل)';
        introLine = 'تم قيد فاتورة مبيعات آجلة على حسابكم:';
        amountLabel = 'قيمة الفاتورة';
      }
    } else if (clearedDebt) {
      docTitle = 'شكر وإبراء ذمة';
      introLine =
          'نشكركم جزيل الشكر على حسن تعاملكم وسرعة التزامكم.\nتم استلام دفعتكم وسداد *كامل الرصيد المستحق* على حسابكم بنجاح:';
      amountLabel = 'المبلغ المستلم';
      closingNote =
          'حسابكم الآن مصفّر وخالص بالكامل. سعدنا بالتعامل معكم، ونتطلع دائماً لخدمتكم.';
    } else if (overpaidDebt) {
      docTitle = 'سند قبض وتأكيد رصيد';
      introLine =
          'نشكركم جزيل الشكر على حسن تعاملكم وثقتكم الغالية.\nتم استلام دفعتكم وسداد كامل المستحق عليكم بنجاح، مع وجود مبلغ إضافي محفوظ رصيداً لصالحكم:';
      amountLabel = 'المبلغ المستلم';
      closingNote =
          'هذا المبلغ محفوظ في حسابكم *لكم* ويمكنكم استخدامه في أي طلبات قادمة أو استرداده متى رغبتم.';
    } else {
      switch (tx.type) {
        case OpType.inflow:
          docTitle = 'سند قبض';
          introLine = 'تم استلام وإضافة مبلغ إلى حسابكم بنجاح:';
          amountLabel = 'المبلغ المستلم';
        case OpType.outflow:
          docTitle = 'سند صرف';
          introLine = 'تم صرف مبلغ من قبلنا وإثباته في حسابكم:';
          amountLabel = 'المبلغ المصروف';
        case OpType.debit:
          docTitle = 'إشعار قيد (عليكم)';
          introLine = 'تم قيد مبلغ على حسابكم:';
          amountLabel = 'المبلغ';
        case OpType.credit:
          docTitle = 'إشعار قيد (لكم)';
          introLine = 'تمت إضافة مبلغ لصالحكم في حسابكم:';
          amountLabel = 'المبلغ المضاف';
        case OpType.settle:
          docTitle = 'إشعار تسوية';
          introLine = 'تم إجراء تسوية على حسابكم:';
          amountLabel = 'مبلغ التسوية';
        case OpType.transfer:
          docTitle = 'إشعار تحويل';
          introLine = 'تم تنفيذ عملية تحويل بنجاح:';
          amountLabel = 'المبلغ';
        case OpType.revenue:
          docTitle = 'سند إيراد';
          introLine = 'تم تسجيل إيراد جديد:';
          amountLabel = 'المبلغ';
        case OpType.expense:
          docTitle = 'سند مصروف';
          introLine = 'تم تسجيل مصروف جديد:';
          amountLabel = 'المبلغ';
      }
    }

    final headerLine =
        refCode.isNotEmpty ? '$docTitle  |  $refCode' : docTitle;

    String salutation = '';
    if (account != null &&
        account.name.trim().isNotEmpty &&
        tx.type != OpType.transfer &&
        tx.type != OpType.expense) {
      final accName = account.name.trim();
      final prefix = switch (account.kind) {
        AccountKind.customer => 'عميلنا العزيز',
        AccountKind.supplier => 'شريكنا العزيز',
        AccountKind.general => 'الأخ العزيز',
      };
      salutation = '$prefix *$accName*،';
    }

    String fromAccName = '';
    String toAccName = '';
    if (tx.type == OpType.transfer) {
      if (tx.fromId != null) {
        try {
          fromAccName = (await repo.account(tx.fromId!))?.name.trim() ?? '';
        } catch (_) {}
      }
      if (tx.toId != null) {
        try {
          toAccName = (await repo.account(tx.toId!))?.name.trim() ?? '';
        } catch (_) {}
      }
    }

    final dateStr = (tx.date.hour == 0 && tx.date.minute == 0)
        ? Fmt.date(tx.date)
        : '${Fmt.date(tx.date)}  •  ${Fmt.clock(tx.date)}';

    var sellerOrDevice = tx.cashierName.trim();
    if (sellerOrDevice.isEmpty) {
      try {
        final devRow = await repo.ownDeviceRow();
        final rosterName = '${devRow?['name'] ?? ''}'.trim();
        if (rosterName.isNotEmpty &&
            rosterName != 'جهاز المحاسب' &&
            rosterName != 'جهاز مدير الحسابات' &&
            rosterName != 'جهاز عضو') {
          sellerOrDevice = rosterName;
        }
      } catch (_) {}
    }
    if (sellerOrDevice.isEmpty) {
      sellerOrDevice = (st['sync.deviceName'] ??
              st['user.name'] ??
              st['currentUserName'] ??
              st['cashierName'] ??
              '')
          .trim();
    }
    if (sellerOrDevice.isEmpty) {
      try {
        final u = await repo.currentUser();
        if (u != null && u.name.trim().isNotEmpty) {
          sellerOrDevice = u.name.trim();
        }
      } catch (_) {}
    }
    if (sellerOrDevice.isNotEmpty &&
        devicePrefix.isNotEmpty &&
        !sellerOrDevice.contains('($devicePrefix)')) {
      sellerOrDevice = '$sellerOrDevice ($devicePrefix)';
    } else if (sellerOrDevice.isEmpty) {
      sellerOrDevice =
          devicePrefix.isNotEmpty ? 'الموظف ($devicePrefix)' : 'الموظف';
    }

    final footer = (st['voucherFooter'] ?? '').trim();
    final cleanFooter =
        (footer.isEmpty || footer.contains('شكراً لتعاملكم') || footer.contains('سند آلي'))
            ? ''
            : footer;

    final extraNotes = <String>[];
    for (final line in tx.notes.split('\n')) {
      final t = Fmt.stripInternalTags(line);
      if (t.isEmpty) {
        continue;
      }
      if (t.startsWith('المبلغ المدفوع') ||
          t.startsWith('المبلغ المتبقي') ||
          t.startsWith('المتبقي') ||
          t.startsWith('الخصم') ||
          t.startsWith('قيمة الخصم') ||
          t.startsWith('طريقة الدفع')) {
        continue;
      }
      extraNotes.add(t);
    }
    var statementText = desc;
    if (isPosInvoice &&
        RegExp(r'^فاتورة\s+(?:نقدية|مبيعات|مبيع)').hasMatch(statementText)) {
      statementText = '';
    }
    if (extraNotes.isNotEmpty) {
      final notesJoined = extraNotes.join(' — ');
      if (statementText.isEmpty) {
        statementText = notesJoined;
      } else if (statementText != notesJoined) {
        statementText = '$statementText — $notesJoined';
      }
    }

    final itemLines = <String>[];
    for (final it in items) {
      final itemName = it.name.trim();
      if (itemName.isEmpty) continue;
      final q = it.quantity;
      final qText = q == q.roundToDouble() ? '${q.toInt()}' : '$q';
      itemLines.add(q > 0 && q != 1 ? '- $itemName ×$qText' : '- $itemName');
    }

    final blocks = <String>[];

    // 1) الترويسة: اسم المنشأة + نوع العملية ورقمها
    final headerBlock = <String>[
      if (org.isNotEmpty) '*$org*',
      headerLine,
    ];
    blocks.add(headerBlock.join('\n'));

    // 2) المخاطبة والجملة الافتتاحية المناسبة لنوع العملية
    final greetingBlock = <String>[
      if (salutation.isNotEmpty) salutation,
      introLine,
    ];
    blocks.add(greetingBlock.join('\n'));

    // 3) التفاصيل المالية الأساسية
    final detailLines = <String>[
      '• *$amountLabel:* $amountFormatted',
      if (tx.type == OpType.transfer && fromAccName.isNotEmpty)
        '• *من حساب:* $fromAccName',
      if (tx.type == OpType.transfer && toAccName.isNotEmpty)
        '• *إلى حساب:* $toAccName',
      if (statementText.isNotEmpty && !isPosInvoice)
        tx.type == OpType.expense
            ? '• *البيان:* $statementText'
            : '• *مقابل:* $statementText',
      if (tx.type == OpType.expense &&
          account != null &&
          account.name.trim().isNotEmpty)
        '• *الحساب:* ${account.name.trim()}',
      if (balanceLine.isNotEmpty &&
          tx.type != OpType.transfer &&
          tx.type != OpType.expense)
        balanceLine,
    ];
    blocks.add(detailLines.join('\n'));

    // 4) قائمة الأصناف المرتبة (لفواتير المبيعات) أو الملاحظات الإضافية
    if (itemLines.isNotEmpty) {
      blocks.add(['*الأصناف:*', ...itemLines].join('\n'));
      if (statementText.isNotEmpty) {
        blocks.add('• *ملاحظة:* $statementText');
      }
    } else if (isPosInvoice && statementText.isNotEmpty) {
      blocks.add('• *مقابل:* $statementText');
    }

    // 5) رسالة الشكر وإبراء الذمة أو الفائض (إن تحققت)
    if (closingNote.isNotEmpty) {
      blocks.add(closingNote);
    }

    // 6) التذييل: اسم الموظف والتاريخ والوقت
    final footerBlock = <String>[
      'الموظف: $sellerOrDevice',
      dateStr,
      if (cleanFooter.isNotEmpty) cleanFooter,
    ];
    blocks.add(footerBlock.join('\n'));

    return blocks.join('\n\n');
  }

  /// نص تذكير بسداد الرصيد المستحق (عليكم) بثلاث نبرات معتمدة وخالية من الإيموجي.
  static String debtReminderText({
    required String orgName,
    required Account account,
    required double balance,
    required CurrencyDef currency,
    required DebtReminderTone tone,
    String dueDate = '',
    DateTime? now,
  }) {
    final org = orgName.trim();
    final accName = account.name.trim();
    final prefix = switch (account.kind) {
      AccountKind.customer => 'عميلنا العزيز',
      AccountKind.supplier => 'شريكنا العزيز',
      AccountKind.general => 'الأخ العزيز',
    };
    final amountStr = '${Fmt.money(balance.abs(), currency.decimal)} ${currency.symbol}';
    final dateStr = Fmt.date(now ?? DateTime.now());
    final cleanDue = dueDate.trim();
    final blocks = <String>[];

    switch (tone) {
      case DebtReminderTone.friendly:
        blocks.add([
          if (org.isNotEmpty) '*$org*',
          'تذكير ودّي بالرصيد',
        ].join('\n'));
        blocks.add(
          '$prefix *$accName*،\nنشكركم على ثقتكم وتعاملكم الدائم معنا.\nنود تذكيركم بلطف بالرصيد المستحق لحسابكم لدينا:',
        );
        blocks.add('• *المبلغ المستحق:* $amountStr (عليكم)');
        blocks.add(
          'نقدّر تعاونكم، وفي حال تم السداد مسبقاً نرجو إشعارنا لتحديث حسابكم، مع خالص الشكر والتقدير.',
        );
        blocks.add(dateStr);
      case DebtReminderTone.formal:
        blocks.add([
          if (org.isNotEmpty) '*$org*',
          'إشعار تذكير بسداد رصيد',
        ].join('\n'));
        blocks.add(
          '$prefix *$accName*،\nتحية طيبة وبعد،\nنحيطكم علماً بأن الرصيد المستحق على حسابكم بلغ:',
        );
        blocks.add([
          '• *المبلغ المستحق:* $amountStr (عليكم)',
          if (cleanDue.isNotEmpty) '• *تاريخ الاستحقاق:* $cleanDue',
        ].join('\n'));
        blocks.add(
          'نرجو التكرم بالترتيب للسداد أو التواصل معنا في حال وجود أي استفسار أو مراجعة للكشف.',
        );
        blocks.add([
          'مع خالص الاحترام،',
          if (org.isNotEmpty) org else dateStr,
        ].join('\n'));
      case DebtReminderTone.firm:
        blocks.add([
          if (org.isNotEmpty) '*$org*',
          'تنبيه مهم بشأن السداد',
        ].join('\n'));
        blocks.add(
          '$prefix *$accName*،\nنرجو التكرم بمراجعة حسابكم لدينا، حيث لا يزال هناك رصيد متأخر مستحق السداد:',
        );
        blocks.add('• *المبلغ المتأخر:* $amountStr (عليكم)');
        blocks.add(
          'نرجو سرعة السداد أو التواصل معنا لتحديد موعد واضح، حرصاً على استمرار التعامل بكل سلاسة وتقدير.',
        );
        blocks.add(dateStr);
    }

    return blocks.join('\n\n');
  }

  static Repo _repoOf(BuildContext context, WidgetRef ref) {
    try {
      return ref.read(repoProvider);
    } catch (_) {
      return ProviderScope.containerOf(context, listen: false)
          .read(repoProvider);
    }
  }

  static void _safeBump(BuildContext context, WidgetRef ref) {
    try {
      bump(ref);
    } catch (_) {
      if (!context.mounted) return;
      try {
        final container = ProviderScope.containerOf(context, listen: false);
        container.read(refreshProvider.notifier).state++;
      } catch (_) {}
    }
  }

  /// هل تم ضبط إعداد مسبق للمشاركة التلقائية لهذا الحساب؟
  static bool isAutoShareConfigured(Account? a) {
    if (a == null) return false;
    final ch = a.notifyChannel.trim();
    return ch == 'auto_whatsapp' ||
        ch == 'auto_w4b' ||
        ch == 'auto_sms' ||
        ch == 'auto_system';
  }

  /// يفتح نافذة المشاركة الرسمية للنظام (System Share Sheet) محمّلة بصورة
  /// السند عالية الدقة ونص الإشعار، مع دعم الدخول المباشر لمحادثة العميل في
  /// واتساب أو الرسائل النصية إن وُجد رقم، ودون حجب المشاركة عند غياب الرقم.
  static Future<TxShareOutcome> shareViaSystemSheet(
    BuildContext context,
    WidgetRef ref, {
    required Tx tx,
    Account? account,
    String? overrideImagePath,
  }) async {
    final repo = _repoOf(context, ref);
    final acc = account ??
        (tx.accountId == null ? null : await repo.account(tx.accountId!));
    final phone = _phoneOf(acc, 'whatsapp');

    if (context.mounted) {
      showSnack(context, 'جارٍ تجهيز صورة السند للمشاركة…');
    }

    late final String text;
    late final String path;
    try {
      text = await caption(repo: repo, tx: tx, account: acc);
      final override = (overrideImagePath ?? '').trim();
      if (override.isNotEmpty && File(override).existsSync()) {
        path = override;
      } else {
        path = await renderReceiptFile(repo: repo, tx: tx, account: acc);
      }
    } catch (e) {
      if (context.mounted) {
        showSnack(context, 'تعذّر تجهيز بيانات المشاركة: $e', error: true);
      }
      return TxShareOutcome.failed;
    }

    if (context.mounted) {
      _safeBump(context, ref);
    }

    if (Platform.isAndroid) {
      final ok = await WhatsApp.systemShare(
        phone: phone,
        text: text,
        imagePath: path,
      );
      if (ok) return TxShareOutcome.opened;
    }

    final shared = await _shareImageWithText(path, text);
    if (context.mounted && !shared) {
      showSnack(context, 'تعذّر فتح نافذة مشاركة النظام', error: true);
    }
    return shared ? TxShareOutcome.opened : TxShareOutcome.failed;
  }

  /// المسار الكامل: توليد + حفظ + فتح قناة المشاركة المحددة للحساب.
  ///
  /// يعمل للعملية الجديدة (وفق الإعداد المسبق للحساب) ولإعادة الإرسال.
  static Future<TxShareOutcome> sendNow(
    BuildContext context,
    WidgetRef ref, {
    required Tx tx,
    Account? account,
    bool silentIfNoPhone = false,
    String? forceChannel,
  }) async {
    final repo = _repoOf(context, ref);
    final acc = account ??
        (tx.accountId == null ? null : await repo.account(tx.accountId!));

    // نحدد القناة من بيانات الحساب نفسه (أو القناة الممررة صراحة).
    final rawChannel = (forceChannel ?? acc?.notifyChannel ?? 'whatsapp').trim();

    if (rawChannel == 'none') {
      return TxShareOutcome.skipped; // المستخدم فضّل عدم الإرسال التلقائي.
    }

    if (rawChannel == 'system' || rawChannel == 'auto_system') {
      if (!context.mounted) return TxShareOutcome.skipped;
      return shareViaSystemSheet(context, ref, tx: tx, account: acc);
    }

    final sub = ref.read(subscriptionProvider).valueOrNull;
    if (sub != null && (sub.status == 'none' || (sub.expired && !sub.isSubscribed))) {
      if (context.mounted) {
        showFeatureUpgradeSheet(
          context,
          featureName: 'مشاركة إشعار للعميل',
          description: 'إرسال إشعارات العمليات للعملاء عبر واتساب متاح في الخطة التجريبية والاشتراكات المدفوعة.',
          expired: sub.expired,
        );
      }
      return TxShareOutcome.skipped;
    }

    final isSms = rawChannel == 'sms' || rawChannel == 'auto_sms';
    final phone = _phoneOf(acc, isSms ? 'sms' : 'whatsapp');

    if (phone.isEmpty) {
      if (!silentIfNoPhone) {
        if (!context.mounted) return TxShareOutcome.skipped;
        // إذا كان العميل لا يتضمن رقماً فهذا لا يمنع إظهار خيارات المشاركة من النظام.
        return shareViaSystemSheet(context, ref, tx: tx, account: acc);
      }
      return TxShareOutcome.skipped;
    }

    if (context.mounted) {
      showSnack(
        context,
        isSms
            ? 'جارٍ تجهيز الرسالة وفتح تطبيق الرسائل…'
            : 'جارٍ تجهيز الإيصال وفتح واتساب…',
      );
    }

    late final List<InvoiceLine> itemLines;
    late final Map<String, String> currentSettings;
    try {
      itemLines = tx.id == null
          ? const <InvoiceLine>[]
          : await repo.transactionItems(tx.id!);
      currentSettings = await repo.settings();
    } catch (e) {
      if (context.mounted) {
        showSnack(context, 'تعذّر تحميل بيانات السند: $e', error: true);
      }
      return TxShareOutcome.failed;
    }
    final hasLogo =
        (currentSettings['org.icon.b64'] ?? '').trim().isNotEmpty ||
            (currentSettings['logoBase64'] ?? '').trim().isNotEmpty ||
            (currentSettings['logo'] ?? '').trim().isNotEmpty ||
            (currentSettings['logoPath'] ?? '').trim().isNotEmpty ||
            (currentSettings['account.photoPath'] ?? '').trim().isNotEmpty;
    final needsFreshReceipt =
        tx.type == OpType.debit || itemLines.isNotEmpty || hasLogo;

    late final String text;
    try {
      text = await caption(repo: repo, tx: tx, account: acc);
    } catch (e) {
      if (context.mounted) {
        showSnack(context, 'تعذّر تجهيز نص الإشعار: $e', error: true);
      }
      return TxShareOutcome.failed;
    }

    // === فرع الرسائل النصية ===
    if (isSms) {
      try {
        if (needsFreshReceipt ||
            tx.image.isEmpty ||
            !MediaPaths.exists(tx.image)) {
          unawaited(
            renderReceiptFile(
              repo: repo,
              tx: tx,
              account: acc,
            ).timeout(const Duration(seconds: 5)).then<void>((_) {},
                onError: (Object e, StackTrace st) {
              debugPrint('Receipt generation failed: $e');
            }),
          );
        }
      } catch (_) {}
      final ok = await SmsSender.send(phone: phone, body: text);
      if (context.mounted) {
        _safeBump(context, ref);
        showSnack(
          context,
          ok
              ? 'تم فتح تطبيق الرسائل النصية لمحادثة العميل ✅'
              : 'تعذّر فتح تطبيق الرسائل النصية',
          error: !ok,
        );
      }
      return ok ? TxShareOutcome.opened : TxShareOutcome.failed;
    }

    // === فرع واتساب ===
    String path;
    try {
      final attachedPath = resolveAttachedProofPhotoPath(tx);
      if (attachedPath.isNotEmpty) {
        path = attachedPath;
      } else if (needsFreshReceipt) {
        path = await renderReceiptFile(repo: repo, tx: tx, account: acc);
      } else if (tx.image.isNotEmpty && MediaPaths.exists(tx.image)) {
        path = MediaPaths.toAbsolute(tx.image);
      } else {
        path = await renderReceiptFile(repo: repo, tx: tx, account: acc);
      }
    } catch (_) {
      if (context.mounted) {
        showSnack(
          context,
          'تعذّر تجهيز صورة السند، لم يتم إرسال إشعار نصي فقط.',
          error: true,
        );
      }
      return TxShareOutcome.failed;
    }

    if (path.isEmpty || !File(path).existsSync()) {
      if (context.mounted) {
        showSnack(
          context,
          'تعذّر العثور على صورة السند، لم يتم إرسال النص وحده.',
          error: true,
        );
      }
      return TxShareOutcome.failed;
    }

    late final WaResult res;
    try {
      final installed = await WhatsApp.installed();
      String? pkg;
      if (rawChannel == 'auto_w4b' && installed.contains('com.whatsapp.w4b')) {
        pkg = 'com.whatsapp.w4b';
      } else if (rawChannel == 'auto_whatsapp' &&
          installed.contains('com.whatsapp')) {
        pkg = 'com.whatsapp';
      } else if (installed.contains('com.whatsapp.w4b')) {
        pkg = 'com.whatsapp.w4b';
      } else if (installed.contains('com.whatsapp')) {
        pkg = null;
      }
      res = await WhatsApp.send(
        phone: phone,
        text: text,
        imagePath: path,
        package: pkg,
      );
    } catch (e) {
      if (context.mounted) {
        showSnack(context, 'تعذّر إرسال السند بالصورة والنص: $e', error: true);
      }
      return TxShareOutcome.failed;
    }

    if (context.mounted) {
      _safeBump(context, ref);
    }
    if (res == WaResult.imageFailed || res == WaResult.error) {
      final shared = await _shareImageWithText(path, text);
      if (context.mounted) {
        showSnack(
          context,
          shared
              ? 'تم فتح مشاركة السند بالصورة والنص.'
              : WhatsApp.messageFor(res),
          error: !shared,
        );
      }
      return shared ? TxShareOutcome.opened : TxShareOutcome.failed;
    } else if (context.mounted && res != WaResult.ok) {
      showSnack(context, WhatsApp.messageFor(res), error: true);
    }
    return res == WaResult.ok ? TxShareOutcome.opened : TxShareOutcome.failed;
  }

  /// مشاركة احتياطية تحفظ الصورة والنص معًا عبر نافذة مشاركة أندرويد.
  static Future<bool> _shareImageWithText(String path, String text) async {
    try {
      await Share.shareXFiles(
        [XFile(path, mimeType: 'image/png')],
        text: text,
        subject: 'سند العملية — إدارة البيانات',
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  static String _phoneOf(Account? a, String channel) {
    if (a == null) return '';
    if (channel == 'sms') return a.phone.trim();
    final w = a.whatsapp.trim();
    return w.isNotEmpty ? w : a.phone.trim();
  }
}

/// نافذة تأكيد نجاح إنشاء العملية (بنمط نافذة نجاح فاتورة المبيعات) مع زر
/// المشاركة عبر نافذة النظام الرسمية وزر معاينة السند.
Future<void> showTxSuccessDialog(
  BuildContext context,
  WidgetRef ref, {
  required Tx tx,
  Account? account,
}) async {
  if (!context.mounted) return;
  final repo = TxShare._repoOf(context, ref);
  final acc = account ??
      (tx.accountId == null ? null : await repo.account(tx.accountId!));
  final currencies = await repo.currencies();
  final cur = currencies.firstWhere(
    (c) => c.code == tx.currency,
    orElse: () => kDefaultCurrencies.first,
  );
  if (!context.mounted) return;

  await showDialog<void>(
    context: context,
    barrierDismissible: true,
    builder: (_) => _TxSuccessDialog(
      tx: tx,
      account: acc,
      currency: cur,
    ),
  );
}

class _TxSuccessDialog extends ConsumerStatefulWidget {
  final Tx tx;
  final Account? account;
  final CurrencyDef currency;

  const _TxSuccessDialog({
    required this.tx,
    required this.account,
    required this.currency,
  });

  @override
  ConsumerState<_TxSuccessDialog> createState() => _TxSuccessDialogState();
}

class _TxSuccessDialogState extends ConsumerState<_TxSuccessDialog> {
  bool _sharing = false;

  Future<void> _onSharePressed() async {
    if (_sharing) return;
    setState(() => _sharing = true);
    try {
      await TxShare.shareViaSystemSheet(
        context,
        ref,
        tx: widget.tx,
        account: widget.account,
      );
      if (mounted) {
        Navigator.of(context).pop();
      }
    } finally {
      if (mounted) {
        setState(() => _sharing = false);
      }
    }
  }

  Future<void> _onPreviewPressed() async {
    if (_sharing) return;
    final rootCtx = Navigator.of(context, rootNavigator: true).context;
    Navigator.of(context).pop();
    if (rootCtx.mounted) {
      await showReceiptPreview(
        rootCtx,
        ref,
        tx: widget.tx,
        account: widget.account,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final tx = widget.tx;
    final acc = widget.account;
    final cur = widget.currency;
    final refNum = tx.reference.trim().isNotEmpty
        ? tx.reference.trim()
        : (tx.id != null ? '${tx.id}' : '');

    return AlertDialog(
      title: const Row(
        children: [
          Icon(Icons.check_circle, color: AppColors.green),
          SizedBox(width: 8),
          Expanded(child: Text('تمت العملية بنجاح ✅')),
        ],
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('نوع العملية: ${tx.type.icon} ${tx.type.label}'),
          if (refNum.isNotEmpty) Text('رقم المرجع / السند: #$refNum'),
          if (acc != null) Text('الحساب / العميل: ${acc.name}'),
          const SizedBox(height: 6),
          Text(
            'المبلغ: ${Fmt.money(tx.amount, cur.decimal)} ${cur.symbol}',
            style: const TextStyle(fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 12),
          const Text(
            'يمكنك مشاركة إشعار العملية مع صورة السند عالية الدقة عبر نافذة مشاركة النظام (واتساب، الرسائل النصية، وغيرها):',
            style: TextStyle(fontSize: 13),
          ),
        ],
      ),
      actions: [
        OutlinedButton.icon(
          icon: const Icon(Icons.receipt_long_outlined),
          label: Text(context.tr('معاينة السند')),
          onPressed: _sharing ? null : _onPreviewPressed,
        ),
        FilledButton.icon(
          icon: _sharing
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: Colors.white,
                  ),
                )
              : const Icon(Icons.share_outlined),
          label: Text(_sharing ? 'جارٍ التجهيز…' : 'مشاركة'),
          onPressed: _sharing ? null : _onSharePressed,
        ),
        TextButton(
          onPressed: _sharing ? null : () => Navigator.of(context).pop(),
          child: const Text('إغلاق'),
        ),
      ],
    );
  }
}

/// معاينة الصورة المرفقة أو صورة الإيصال مع أزرار الإرسال والتبديل.
Future<void> showReceiptPreview(
  BuildContext context,
  WidgetRef ref, {
  required Tx tx,
  Account? account,
}) async {
  if (!context.mounted) return;
  final repo = TxShare._repoOf(context, ref);
  final acc = account ??
      (tx.accountId == null ? null : await repo.account(tx.accountId!));
  final attachedPhotoPath = TxShare.resolveAttachedProofPhotoPath(tx);
  final hasAttachedPhoto = attachedPhotoPath.isNotEmpty;
  var path = hasAttachedPhoto ? attachedPhotoPath : MediaPaths.toAbsolute(tx.image);
  final itemLines = tx.id == null
      ? const <InvoiceLine>[]
      : await repo.transactionItems(tx.id!);
  final currentSettings = await repo.settings();
  final hasLogo = (currentSettings['org.icon.b64'] ?? '').trim().isNotEmpty ||
      (currentSettings['logoBase64'] ?? '').trim().isNotEmpty ||
      (currentSettings['logo'] ?? '').trim().isNotEmpty ||
      (currentSettings['logoPath'] ?? '').trim().isNotEmpty ||
      (currentSettings['account.photoPath'] ?? '').trim().isNotEmpty;
  final needsFreshReceipt =
      tx.type == OpType.debit || itemLines.isNotEmpty || hasLogo;
  try {
    // إذا أرفق المستخدم صورة إثبات فعلية (من الكاميرا أو المعرض) نعرضها أولاً ولا نطمسها بالإيصال المولّد.
    if (!hasAttachedPhoto &&
        (path.isEmpty || !File(path).existsSync() || needsFreshReceipt)) {
      path = await TxShare.renderReceiptFile(repo: repo, tx: tx, account: acc);
    }
  } catch (e) {
    if (context.mounted) {
      showSnack(context, 'تعذّر تجهيز صورة الإيصال: $e', error: true);
    }
    return;
  }
  if (!context.mounted) return;

  var currentPath = path;
  var showingAttachedPhoto = hasAttachedPhoto;
  var regenerating = false;

  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    builder: (_) => Consumer(
      builder: (sheetCtx, sheetRef, _) => StatefulBuilder(
        builder: (ctx, setSheetState) => DraggableScrollableSheet(
          initialChildSize: .85,
          expand: false,
          builder: (_, controller) => Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 14, 8, 6),
                child: Row(
                  children: [
                    Icon(Icons.image_outlined, color: AppColors.primaryOf(ctx)),
                    const SizedBox(width: 8),
                    Text(
                      showingAttachedPhoto
                          ? 'الصورة المرفقة بالعملية'
                          : 'إيصال العملية',
                      style: Theme.of(ctx).textTheme.titleMedium,
                    ),
                    const Spacer(),
                    IconButton(
                      onPressed: () => Navigator.pop(ctx),
                      icon: const Icon(Icons.close),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: SingleChildScrollView(
                  controller: controller,
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(16),
                    // (PR-8) جودة عالية للمعاينة — الدقة الكاملة تبقى للمشاركة.
                    child: Image.file(
                      File(currentPath),
                      key: ValueKey(currentPath),
                      filterQuality: FilterQuality.high,
                    ),
                  ),
                ),
              ),
              SafeArea(
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Row(
                    children: [
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: regenerating
                              ? null
                              : () async {
                                  if (hasAttachedPhoto) {
                                    if (showingAttachedPhoto) {
                                      setSheetState(() => regenerating = true);
                                      try {
                                        final receiptPath =
                                            await TxShare.renderReceiptFile(
                                          repo: repo,
                                          tx: tx,
                                          account: acc,
                                        );
                                        if (ctx.mounted) {
                                          setSheetState(() {
                                            currentPath = receiptPath;
                                            showingAttachedPhoto = false;
                                            regenerating = false;
                                          });
                                        }
                                      } catch (e) {
                                        if (ctx.mounted) {
                                          setSheetState(
                                              () => regenerating = false);
                                        }
                                        if (context.mounted) {
                                          showSnack(
                                            context,
                                            'تعذّر تجهيز الإيصال الرقمي: $e',
                                            error: true,
                                          );
                                        }
                                      }
                                    } else {
                                      setSheetState(() {
                                        currentPath = attachedPhotoPath;
                                        showingAttachedPhoto = true;
                                      });
                                    }
                                    return;
                                  }
                                  setSheetState(() => regenerating = true);
                                  try {
                                    final canPersist = !repo.isVisitMode &&
                                        await repo.can('edit_tx');
                                    final freshPath = canPersist
                                        ? await TxShare.generate(
                                            repo: repo,
                                            tx: tx,
                                            account: acc,
                                          )
                                        : await TxShare.renderReceiptFile(
                                            repo: repo,
                                            tx: tx,
                                            account: acc,
                                          );
                                    if (ctx.mounted) {
                                      setSheetState(() {
                                        currentPath = freshPath;
                                        regenerating = false;
                                      });
                                    }
                                    if (context.mounted) {
                                      if (canPersist) {
                                        TxShare._safeBump(context, sheetRef);
                                      }
                                      showSnack(context, 'أُعيد توليد الصورة');
                                    }
                                  } catch (e) {
                                    if (ctx.mounted) {
                                      setSheetState(() => regenerating = false);
                                    }
                                    if (context.mounted) {
                                      showSnack(
                                        context,
                                        'تعذّرت إعادة توليد الصورة: $e',
                                        error: true,
                                      );
                                    }
                                  }
                                },
                          icon: regenerating
                              ? const SizedBox(
                                  width: 16,
                                  height: 16,
                                  child: CircularProgressIndicator(strokeWidth: 2),
                                )
                              : Icon(
                                  hasAttachedPhoto
                                      ? (showingAttachedPhoto
                                          ? Icons.receipt_long_outlined
                                          : Icons.photo_outlined)
                                      : Icons.refresh,
                                ),
                          label: Text(
                            regenerating
                                ? 'جارٍ التوليد…'
                                : (hasAttachedPhoto
                                    ? (showingAttachedPhoto
                                        ? 'عرض الإيصال الرقمي'
                                        : 'الصورة المرفقة')
                                    : 'إعادة التوليد'),
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: FilledButton.icon(
                          onPressed: regenerating
                              ? null
                              : () async {
                                  await TxShare.shareViaSystemSheet(
                                    sheetCtx,
                                    sheetRef,
                                    tx: tx.copyWith(image: currentPath),
                                    account: acc,
                                    overrideImagePath: currentPath,
                                  );
                                  if (ctx.mounted) {
                                    Navigator.pop(ctx);
                                  }
                                },
                          icon: const Icon(Icons.share_outlined),
                          label: Text(ctx.tr('مشاركة السند')),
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
