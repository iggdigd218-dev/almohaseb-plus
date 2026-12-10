import 'dart:convert';

import 'accounting.dart';

DateTime? _epochToDateTime(num value) {
  if (!value.isFinite) return null;
  final n = value.round();
  if (n <= 0) return null;
  if (n >= 100000000000000) {
    return DateTime.fromMicrosecondsSinceEpoch(n);
  }
  if (n >= 100000000000) {
    return DateTime.fromMillisecondsSinceEpoch(n);
  }
  return DateTime.fromMillisecondsSinceEpoch(n * 1000);
}

String _normalizeAsciiDigits(String input) {
  const arabicIndic = '٠١٢٣٤٥٦٧٨٩';
  const easternIndic = '۰۱۲۳۴۵۶۷۸۹';
  final buf = StringBuffer();
  for (var i = 0; i < input.length; i++) {
    final ch = input[i];
    final ai = arabicIndic.indexOf(ch);
    if (ai >= 0) {
      buf.write(ai);
      continue;
    }
    final ei = easternIndic.indexOf(ch);
    if (ei >= 0) {
      buf.write(ei);
      continue;
    }
    buf.write(ch);
  }
  return buf.toString();
}

/// تحليل آمن للتواريخ يعيد `null` عند القيم الفارغة أو غير الصالحة دون رمي [FormatException].
/// يدعم صيغ ISO-8601، وأرقام Epoch (ثوانٍ/ميلي ثانية/ميكرو ثانية)، والتواريخ ذات الفواصل غير القياسية.
DateTime? safeParseNullableDateTime(Object? raw) {
  if (raw == null) return null;
  if (raw is DateTime) return raw;
  if (raw is num) return _epochToDateTime(raw);
  try {
    var s = _normalizeAsciiDigits('$raw').trim();
    if (s.isEmpty) return null;
    final lower = s.toLowerCase();
    if (lower == 'null' ||
        lower == 'undefined' ||
        lower == 'nan' ||
        lower == 'none' ||
        lower == '-') {
      return null;
    }

    final asNum = num.tryParse(s);
    if (asNum != null && asNum >= 100000000) {
      return _epochToDateTime(asNum);
    }

    final direct = DateTime.tryParse(s);
    if (direct != null) return direct;

    if (asNum != null) return _epochToDateTime(asNum);

    s = s.replaceFirstMapped(
      RegExp(r'(\d{1,2}:\d{1,2}:\d{1,2}),(\d+)'),
      (m) => '${m[1]}.${m[2]}',
    );
    s = s.replaceFirst(RegExp(r'\s+(?:UTC|GMT)$', caseSensitive: false), 'Z');
    final normalizedTry = DateTime.tryParse(s);
    if (normalizedTry != null) return normalizedTry;

    // صيغة YYYY/MM/DD أو YYYY.MM.DD أو YYYY-M-D مع وقت اختياري
    final ymd = RegExp(
      r'^(\d{4})[\/\-\.\s](\d{1,2})[\/\-\.\s](\d{1,2})'
      r'(?:[T\s_]+(\d{1,2}):(\d{1,2})(?::(\d{1,2})(?:\.(\d+))?)?'
      r'(?:\s*(Z|[+\-]\d{2}:?\d{2}|[+\-]\d{2}))?)?$',
      caseSensitive: false,
    ).firstMatch(s);
    if (ymd != null) {
      final year = int.parse(ymd.group(1)!);
      final month = int.parse(ymd.group(2)!);
      final day = int.parse(ymd.group(3)!);
      if (month >= 1 && month <= 12 && day >= 1 && day <= 31) {
        final hh = int.parse(ymd.group(4) ?? '0').toString().padLeft(2, '0');
        final mm = int.parse(ymd.group(5) ?? '0').toString().padLeft(2, '0');
        final ss = int.parse(ymd.group(6) ?? '0').toString().padLeft(2, '0');
        final frac = ymd.group(7) != null ? '.${ymd.group(7)}' : '';
        var tz = (ymd.group(8) ?? '').toUpperCase();
        if (RegExp(r'^[+\-]\d{2}$').hasMatch(tz)) tz = '$tz:00';
        final iso =
            '${year.toString().padLeft(4, '0')}-${month.toString().padLeft(2, '0')}-${day.toString().padLeft(2, '0')}T$hh:$mm:$ss$frac$tz';
        final dt = DateTime.tryParse(iso);
        if (dt != null) return dt;
      }
    }

    // صيغة DD/MM/YYYY أو DD-MM-YYYY (أو MM/DD/YYYY عند تجاوز اليوم 12)
    final dmy = RegExp(
      r'^(\d{1,2})[\/\-\.](\d{1,2})[\/\-\.](\d{4})'
      r'(?:[T\s_]+(\d{1,2}):(\d{1,2})(?::(\d{1,2})(?:\.(\d+))?)?'
      r'(?:\s*(Z|[+\-]\d{2}:?\d{2}|[+\-]\d{2}))?)?$',
      caseSensitive: false,
    ).firstMatch(s);
    if (dmy != null) {
      final p1 = int.parse(dmy.group(1)!);
      final p2 = int.parse(dmy.group(2)!);
      final year = int.parse(dmy.group(3)!);
      final int day;
      final int month;
      if (p1 <= 12 && p2 > 12) {
        month = p1;
        day = p2;
      } else {
        day = p1;
        month = p2;
      }
      if (month >= 1 && month <= 12 && day >= 1 && day <= 31) {
        final hh = int.parse(dmy.group(4) ?? '0').toString().padLeft(2, '0');
        final mm = int.parse(dmy.group(5) ?? '0').toString().padLeft(2, '0');
        final ss = int.parse(dmy.group(6) ?? '0').toString().padLeft(2, '0');
        final frac = dmy.group(7) != null ? '.${dmy.group(7)}' : '';
        var tz = (dmy.group(8) ?? '').toUpperCase();
        if (RegExp(r'^[+\-]\d{2}$').hasMatch(tz)) tz = '$tz:00';
        final iso =
            '${year.toString().padLeft(4, '0')}-${month.toString().padLeft(2, '0')}-${day.toString().padLeft(2, '0')}T$hh:$mm:$ss$frac$tz';
        final dt = DateTime.tryParse(iso);
        if (dt != null) return dt;
      }
    }
  } catch (_) {
    return null;
  }
  return null;
}

/// تحليل آمن للتواريخ مع قيمة احتياطية مضمونة دون رمي أي استثناء.
DateTime safeParseDateTime(
  Object? raw, {
  Object? fallbackRaw,
  DateTime? fallback,
}) {
  return safeParseNullableDateTime(raw) ??
      (fallbackRaw != null ? safeParseNullableDateTime(fallbackRaw) : null) ??
      fallback ??
      DateTime.fromMillisecondsSinceEpoch(0);
}

/// حساب: عميل أو مورد أو حساب عام.
class Account {
  final int? id;
  final String name;
  final AccountKind kind;

  /// موجب = مستحق لنا (عليه)، سالب = مستحق منا (له).
  final double openingBalance;
  final double balance;
  final String currency;
  final String phone;
  final String whatsapp;
  final String address;
  final String notes;
  final String category;
  final double? creditLimit;
  final List<String> tags;
  final bool archived;
  final String image;

  /// قناة إشعار السند: 'whatsapp' / 'sms' / 'none'.
  final String notifyChannel;

  /// إيقاف/تعليق البيع الآجل للعميل.
  final bool isSuspended;
  final String suspendedAt;
  final String suspendedReason;
  final int? suspendedBy;

  final DateTime createdAt;
  final DateTime updatedAt;

  const Account({
    this.id,
    required this.name,
    this.kind = AccountKind.customer,
    this.openingBalance = 0,
    this.balance = 0,
    this.currency = 'YER',
    this.phone = '',
    this.whatsapp = '',
    this.address = '',
    this.notes = '',
    this.category = '',
    this.creditLimit,
    this.tags = const [],
    this.archived = false,
    this.image = '',
    this.notifyChannel = 'whatsapp',
    this.isSuspended = false,
    this.suspendedAt = '',
    this.suspendedReason = '',
    this.suspendedBy,
    required this.createdAt,
    required this.updatedAt,
  });

  /// الرقم المستخدم للتواصل: واتساب إن وُجد وإلا الهاتف.
  String get contactNumber {
    // (دفعة التدقيق) كل قنوات الواتساب (القديمة 'whatsapp' وauto_*) تعيد
    // رقم الواتساب مع سقوط احتياطي للهاتف، وكل قنوات الرسائل النصية
    // (sms وauto_sms) تعيد رقم الهاتف — كانت القيم auto_* تسقط في الفراغ.
    final ch = notifyChannel;
    if (ch == 'whatsapp' ||
        ch == 'auto_whatsapp' ||
        ch == 'auto_w4b' ||
        ch == 'auto_system') {
      final wa = whatsapp.trim();
      return wa.isNotEmpty ? wa : phone.trim();
    }
    if (ch == 'sms' || ch == 'auto_sms') {
      return phone.trim();
    }
    return '';
  }

  Account copyWith({
    int? id,
    String? name,
    AccountKind? kind,
    double? openingBalance,
    double? balance,
    String? currency,
    String? phone,
    String? whatsapp,
    String? address,
    String? notes,
    String? category,
    double? creditLimit,
    bool clearCreditLimit = false,
    List<String>? tags,
    bool? archived,
    String? image,
    String? notifyChannel,
    bool? isSuspended,
    String? suspendedAt,
    String? suspendedReason,
    int? suspendedBy,
    bool clearSuspendedBy = false,
  }) =>
      Account(
        id: id ?? this.id,
        name: name ?? this.name,
        kind: kind ?? this.kind,
        openingBalance: openingBalance ?? this.openingBalance,
        balance: balance ?? this.balance,
        currency: currency ?? this.currency,
        phone: phone ?? this.phone,
        whatsapp: whatsapp ?? this.whatsapp,
        address: address ?? this.address,
        notes: notes ?? this.notes,
        category: category ?? this.category,
        creditLimit:
            clearCreditLimit ? null : (creditLimit ?? this.creditLimit),
        tags: tags ?? this.tags,
        archived: archived ?? this.archived,
        image: image ?? this.image,
        notifyChannel: notifyChannel ?? this.notifyChannel,
        isSuspended: isSuspended ?? this.isSuspended,
        suspendedAt: suspendedAt ?? this.suspendedAt,
        suspendedReason: suspendedReason ?? this.suspendedReason,
        suspendedBy:
            clearSuspendedBy ? null : (suspendedBy ?? this.suspendedBy),
        createdAt: createdAt,
        updatedAt: DateTime.now(),
      );

  Map<String, Object?> toMap() => {
        if (id != null) 'id': id,
        'name': name,
        'kind': kind.code,
        'opening_balance': openingBalance,
        'currency': currency,
        'phone': phone,
        'whatsapp': whatsapp,
        'address': address,
        'notes': notes,
        'category': category,
        'credit_limit': creditLimit,
        'tags': tags.join(','),
        'archived': archived ? 1 : 0,
        'image': image,
        'notify_channel': notifyChannel,
        'is_suspended': isSuspended ? 1 : 0,
        'suspended_at': suspendedAt,
        'suspended_reason': suspendedReason,
        'suspended_by': suspendedBy,
        'created_at': createdAt.toIso8601String(),
        'updated_at': updatedAt.toIso8601String(),
      };

  factory Account.fromMap(Map<String, Object?> m) {
    final raw = (m['tags'] ?? '') as String;
    final ob = ((m['opening_balance'] ?? 0) as num).toDouble();
    final bal = ((m['balance'] ?? ob) as num).toDouble();
    return Account(
      id: (m['id'] as num?)?.toInt(),
      name: (m['name'] ?? '') as String,
      kind: AccountKind.fromCode((m['kind'] ?? 'customer') as String),
      openingBalance: ob,
      balance: bal,
      currency: (m['currency'] ?? 'YER') as String,
      phone: (m['phone'] ?? '') as String,
      whatsapp: (m['whatsapp'] ?? '') as String,
      address: (m['address'] ?? '') as String,
      notes: (m['notes'] ?? '') as String,
      category: (m['category'] ?? '') as String,
      creditLimit: (m['credit_limit'] as num?)?.toDouble(),
      tags: raw.isEmpty
          ? const []
          : raw
              .split(',')
              .map((e) => e.trim())
              .where((e) => e.isNotEmpty)
              .toList(),
      archived: ((m['archived'] ?? 0) as num).toInt() == 1,
      image: (m['image'] ?? '') as String,
      notifyChannel: (m['notify_channel'] ?? 'whatsapp') as String,
      isSuspended: ((m['is_suspended'] ?? 0) as num).toInt() == 1,
      suspendedAt: '${m['suspended_at'] ?? ''}',
      suspendedReason: '${m['suspended_reason'] ?? ''}',
      suspendedBy: (m['suspended_by'] as num?)?.toInt(),
      createdAt: safeParseDateTime(m['created_at'], fallbackRaw: m['updated_at']),
      updatedAt: safeParseDateTime(m['updated_at'], fallbackRaw: m['created_at']),
    );
  }
}

/// عملية مالية.
class Tx {
  final int? id;
  final int? accountId;
  final AccountKind accountKind;
  final OpType type;
  final double amount;
  final String currency;

  /// علامة التسوية: '+' أو '-'. تُستخدم لنوع settle فقط.
  final String sign;
  final int? fromId;
  final int? toId;
  final double rate;
  final String description;
  final String reference;
  final String notes;
  final String category;
  final String attachment;

  /// تجزئة SHA-256 لملف المرفق/الصورة — تسمح للأجهزة الأخرى بجلب الملف
  /// عبر LAN عند الطلب (GET /attachments/:hash) بدل تضمينه في المزامنة.
  final String attachmentHash;

  /// مسار صورة الإيصال المولّدة أو المختارة لهذه العملية (واحدة لكل عملية).
  final String image;
  final String status;

  /// حالة المزامنة المستقلة عن حالة العملية:
  ///  - 'synced': تمت المزامنة بنجاح.
  ///  - 'pending': بانتظار المزامنة.
  ///  - 'syncing': جاري المزامنة.
  ///  - 'failed': فشلت المزامنة.
  ///  - 'local': محلي فقط (جهاز مستقل / غير مُرسل بعد).
  final String syncState;
  final int? createdByUserId;
  final String cashierName;

  /// معرّف الفاتورة الأصلية في حال كانت العملية مرتجع مبيعات (أضيف في v29).
  final String? originalTxId;

  /// معرّف الوردية المرتبطة بالعملية (أضيف في v34).
  final int? shiftId;

  /// نوع المستند: فارغ/sale للمبيعات والعمليات التقليدية، و'purchase' لفاتورة المشتريات.
  final String docKind;
  final DateTime date;
  final DateTime createdAt;
  final DateTime updatedAt;

  const Tx({
    this.id,
    this.accountId,
    this.accountKind = AccountKind.customer,
    required this.type,
    required this.amount,
    this.currency = 'YER',
    this.sign = '',
    this.fromId,
    this.toId,
    this.rate = 1,
    this.description = '',
    this.reference = '',
    this.notes = '',
    this.category = '',
    this.attachment = '',
    this.attachmentHash = '',
    this.image = '',
    this.status = 'done',
    this.syncState = 'synced',
    this.createdByUserId,
    this.cashierName = '',
    this.originalTxId,
    this.shiftId,
    this.docKind = '',
    required this.date,
    required this.createdAt,
    required this.updatedAt,
  });

  /// أثر هذه العملية على رصيد الحساب [accId]، أو null إن لم تمسّه.
  ///
  /// منقول حرفيًا من `txEffect` في نسخة الويب.
  double? effectOn(int accId) {
    if (type == OpType.transfer) {
      if (fromId == accId) return -amount;
      if (toId == accId) return amount * rate;
      return null;
    }
    if (accountId != accId) return null;
    var eff = opEffect(type, accountKind);
    if (type == OpType.settle) {
      eff = (sign == '+' || sign == '1') ? 1 : -1;
    }
    return eff * amount;
  }

  Tx copyWith({
    int? id,
    int? accountId,
    AccountKind? accountKind,
    OpType? type,
    double? amount,
    String? currency,
    String? sign,
    int? fromId,
    int? toId,
    double? rate,
    String? description,
    String? reference,
    String? notes,
    String? category,
    String? attachment,
    String? attachmentHash,
    String? image,
    String? status,
    String? syncState,
    int? createdByUserId,
    String? cashierName,
    String? originalTxId,
    int? shiftId,
    String? docKind,
    DateTime? date,
    bool clearAccountId = false,
    bool clearFromId = false,
    bool clearToId = false,
    bool clearOriginalTxId = false,
    bool clearShiftId = false,
  }) =>
      Tx(
        id: id ?? this.id,
        accountId: clearAccountId ? null : (accountId ?? this.accountId),
        accountKind: accountKind ?? this.accountKind,
        type: type ?? this.type,
        amount: amount ?? this.amount,
        currency: currency ?? this.currency,
        sign: sign ?? this.sign,
        fromId: clearFromId ? null : (fromId ?? this.fromId),
        toId: clearToId ? null : (toId ?? this.toId),
        rate: rate ?? this.rate,
        description: description ?? this.description,
        reference: reference ?? this.reference,
        notes: notes ?? this.notes,
        category: category ?? this.category,
        attachment: attachment ?? this.attachment,
        attachmentHash: attachmentHash ?? this.attachmentHash,
        image: image ?? this.image,
        status: status ?? this.status,
        syncState: syncState ?? this.syncState,
        createdByUserId: createdByUserId ?? this.createdByUserId,
        cashierName: cashierName ?? this.cashierName,
        originalTxId:
            clearOriginalTxId ? null : (originalTxId ?? this.originalTxId),
        shiftId: clearShiftId ? null : (shiftId ?? this.shiftId),
        docKind: docKind ?? this.docKind,
        date: date ?? this.date,
        createdAt: createdAt,
        updatedAt: DateTime.now(),
      );

  Map<String, Object?> toMap() => {
        if (id != null) 'id': id,
        'account_id': accountId,
        'account_kind': accountKind.code,
        'type': type.code,
        'amount': amount,
        'currency': currency,
        'sign': sign,
        'from_id': fromId,
        'to_id': toId,
        'rate': rate,
        'description': description,
        'reference': reference,
        'notes': notes,
        'category': category,
        'attachment': attachment,
        'attachment_hash': attachmentHash,
        'image': image,
        'status': status,
        'sync_state': syncState,
        if (createdByUserId != null) 'created_by_user_id': createdByUserId,
        if (cashierName.isNotEmpty) 'cashier_name': cashierName,
        if (originalTxId != null && originalTxId!.isNotEmpty)
          'original_tx_id': originalTxId,
        if (shiftId != null) 'shift_id': shiftId,
        if (docKind.isNotEmpty) 'doc_kind': docKind,
        'date': date.toIso8601String(),
        'created_at': createdAt.toIso8601String(),
        'updated_at': updatedAt.toIso8601String(),
      };

  factory Tx.fromMap(Map<String, Object?> m) => Tx(
        id: (m['id'] as num?)?.toInt(),
        accountId: (m['account_id'] as num?)?.toInt(),
        accountKind: AccountKind.fromCode(
          (m['account_kind'] ?? 'customer') as String,
        ),
        type: OpType.fromCode((m['type'] ?? 'debit') as String),
        amount: ((m['amount'] ?? 0) as num).toDouble(),
        currency: (m['currency'] ?? 'YER') as String,
        sign: (m['sign'] ?? '') as String,
        fromId: (m['from_id'] as num?)?.toInt(),
        toId: (m['to_id'] as num?)?.toInt(),
        rate: ((m['rate'] ?? 1) as num).toDouble(),
        description: (m['description'] ?? '') as String,
        reference: (m['reference'] ?? '') as String,
        notes: (m['notes'] ?? '') as String,
        category: (m['category'] ?? '') as String,
        attachment: (m['attachment'] ?? '') as String,
        attachmentHash: (m['attachment_hash'] ?? '') as String,
        image: (m['image'] ?? '') as String,
        status: (m['status'] ?? 'done') as String,
        syncState: (m['sync_state'] ?? 'synced') as String,
        createdByUserId: (m['created_by_user_id'] as num?)?.toInt(),
        cashierName: (m['cashier_name'] ?? '') as String,
        originalTxId: (m['original_tx_id'] == null ||
                '${m['original_tx_id']}'.trim().isEmpty)
            ? null
            : '${m['original_tx_id']}'.trim(),
        shiftId: (m['shift_id'] as num?)?.toInt(),
        docKind: '${m['doc_kind'] ?? ''}'.trim(),
        date: safeParseDateTime(m['date'], fallbackRaw: m['created_at']),
        createdAt: safeParseDateTime(m['created_at'], fallbackRaw: m['date']),
        updatedAt: safeParseDateTime(
          m['updated_at'],
          fallbackRaw: m['created_at'] ?? m['date'],
        ),
      );

  /// اسم العميل المخصص للفواتير النقدية المستخرج من الملاحظات أو الوصف.
  String? get customCustomerName =>
      extractCustomCustomerName(notes, description);

  /// اسم العميل/الحساب المحلول للعرض في البطاقات والتقارير والسندات والفواتير.
  String resolvedPartyName(Account? account, {String fallback = 'عميل نقدي'}) {
    final accName = account?.name.trim() ?? '';
    if (accName.isNotEmpty) return accName;
    final custom = customCustomerName;
    if (custom != null && custom.isNotEmpty) return custom;
    return fallback;
  }
}

/// يستخرج اسم العميل المخصص من حقل الملاحظات أو الوصف (مثل: `اسم العميل: أحمد`).
String? extractCustomCustomerName(String notes, [String description = '']) {
  for (final raw in <String>[notes, description]) {
    if (raw.trim().isEmpty) continue;
    for (final line in raw.split('\n')) {
      final t = line.trim();
      if (t.startsWith('اسم العميل:')) {
        final v = t.substring('اسم العميل:'.length).trim();
        if (v.isNotEmpty) return v;
      } else if (t.toLowerCase().startsWith('customer:')) {
        final v = t.substring('customer:'.length).trim();
        if (v.isNotEmpty) return v;
      }
    }
  }
  return null;
}

/// سطر صنف داخل فاتورة/عملية.
///
/// يُحفظ كسجل مستقل حتى تبقى تفاصيل البيع متاحة للنص والصورة والسند،
/// وحتى لا تُختزل الفاتورة في حقل الوصف فقط.
class InvoiceLine {
  final int? id;
  final int? txId;
  final int? itemId;
  final String name;
  final String unit;
  final double quantity;
  final double unitPrice;
  final double total;
  final double costPrice;
  final String costCurrency;
  final double unitFactor;

  const InvoiceLine({
    this.id,
    this.txId,
    this.itemId,
    required this.name,
    this.unit = 'حبة',
    required this.quantity,
    required this.unitPrice,
    double? total,
    this.costPrice = 0,
    this.costCurrency = '',
    this.unitFactor = 1.0,
  }) : total = total ?? quantity * unitPrice;

  double get normalizedUnitFactor =>
      (unitFactor.isFinite && unitFactor > 0) ? unitFactor : 1.0;

  double get baseQuantity => quantity * normalizedUnitFactor;

  Map<String, Object?> toMap({int? transactionId}) => {
        if (id != null) 'id': id,
        'tx_id': transactionId ?? txId,
        'item_id': itemId,
        'name': name,
        'unit': unit,
        'quantity': quantity,
        'unit_price': unitPrice,
        'total': total,
        'cost_price': costPrice,
        'cost_currency': costCurrency,
        'unit_factor': normalizedUnitFactor,
      };

  factory InvoiceLine.fromMap(Map<String, Object?> m) {
    final quantity = ((m['quantity'] ?? 0) as num).toDouble();
    final unitPrice = ((m['unit_price'] ?? 0) as num).toDouble();
    final rawFactor = ((m['unit_factor'] ?? 1) as num).toDouble();
    final safeFactor = (rawFactor.isFinite && rawFactor > 0) ? rawFactor : 1.0;
    return InvoiceLine(
      id: (m['id'] as num?)?.toInt(),
      txId: (m['tx_id'] as num?)?.toInt(),
      itemId: (m['item_id'] as num?)?.toInt(),
      name: (m['name'] ?? '') as String,
      unit: (m['unit'] ?? 'حبة') as String,
      quantity: quantity,
      unitPrice: unitPrice,
      total: ((m['total'] ?? quantity * unitPrice) as num).toDouble(),
      costPrice: ((m['cost_price'] ?? 0) as num).toDouble(),
      costCurrency: '${m['cost_currency'] ?? ''}',
      unitFactor: safeFactor,
    );
  }
}

/// حساب مع رصيده المحسوب.
class AccountWithBalance {
  final Account account;
  final double balance;
  const AccountWithBalance(this.account, this.balance);

  /// هل تجاوز الحد الائتماني؟
  bool get overLimit {
    final l = account.creditLimit;
    return l != null && l > 0 && balance > l;
  }
}

// ==================== السندات ====================

/// أنواع السندات — نقل حرفي من `VOUCHER_TYPES` في نسخة الويب.
enum VoucherKind {
  receipt('سند قبض', '🧾', 'receipt', 'ق'),
  payment('سند صرف', '💳', 'payment', 'ص'),
  debit('سند قيد مدين', '📥', 'debit', 'ق'),
  credit('سند قيد دائن', '📤', 'credit', 'د'),
  transfer('سند تحويل', '🔁', 'transfer', 'تح');

  const VoucherKind(this.label, this.icon, this.code, this.prefix);
  final String label;
  final String icon;
  final String code;
  final String prefix;

  static VoucherKind fromCode(String c) => VoucherKind.values.firstWhere(
        (e) => e.code == c,
        orElse: () => VoucherKind.receipt,
      );

  /// (PR-3+) صياغة رقم السند ببادئة الجهاز لمنع التصادم [Prefix]-[Type]-[Sequence]
  String formatNumber({String? devicePrefix, required int sequence, int pad = 4}) {
    final pfx = (devicePrefix ?? '').trim().toUpperCase();
    final seqStr = sequence.toString().padLeft(pad, '0');
    if (pfx.isNotEmpty) {
      return '$pfx-$prefix-$seqStr';
    }
    return '$prefix$seqStr';
  }
}

class Voucher {
  final int? id;
  final String number;
  final VoucherKind kind;
  final int? accountId;
  final int? txId;
  final double amount;
  final String currency;
  final String statement;
  final String notes;

  /// draft / approved / cancelled
  final String status;
  final int? createdByUserId;
  final String cashierName;
  final int? shiftId;

  final DateTime date;
  final DateTime createdAt;
  final DateTime updatedAt;

  const Voucher({
    this.id,
    required this.number,
    required this.kind,
    this.accountId,
    this.txId,
    required this.amount,
    this.currency = 'YER',
    this.statement = '',
    this.notes = '',
    this.status = 'draft',
    this.createdByUserId,
    this.cashierName = '',
    this.shiftId,
    required this.date,
    required this.createdAt,
    required this.updatedAt,
  });

  String get statusLabel => switch (status) {
        'approved' => 'معتمد',
        'cancelled' => 'ملغى',
        _ => 'مسودة',
      };

  String? get customCustomerName =>
      extractCustomCustomerName(notes, statement);

  String resolvedPartyName(Account? account, {String fallback = 'عميل نقدي'}) {
    final accName = account?.name.trim() ?? '';
    if (accName.isNotEmpty) return accName;
    final custom = customCustomerName;
    if (custom != null && custom.isNotEmpty) return custom;
    return fallback;
  }

  Voucher copyWith({
    int? id,
    String? number,
    VoucherKind? kind,
    int? accountId,
    int? txId,
    double? amount,
    String? currency,
    String? statement,
    String? notes,
    String? status,
    int? createdByUserId,
    String? cashierName,
    int? shiftId,
    DateTime? date,
    DateTime? updatedAt,
  }) =>
      Voucher(
        id: id ?? this.id,
        number: number ?? this.number,
        kind: kind ?? this.kind,
        accountId: accountId ?? this.accountId,
        txId: txId ?? this.txId,
        amount: amount ?? this.amount,
        currency: currency ?? this.currency,
        statement: statement ?? this.statement,
        notes: notes ?? this.notes,
        status: status ?? this.status,
        createdByUserId: createdByUserId ?? this.createdByUserId,
        cashierName: cashierName ?? this.cashierName,
        shiftId: shiftId ?? this.shiftId,
        date: date ?? this.date,
        createdAt: createdAt,
        updatedAt: updatedAt ?? DateTime.now(),
      );

  Map<String, Object?> toMap() => {
        if (id != null) 'id': id,
        'number': number,
        'kind': kind.code,
        'account_id': accountId,
        'tx_id': txId,
        'amount': amount,
        'currency': currency,
        'statement': statement,
        'notes': notes,
        'status': status,
        if (createdByUserId != null) 'created_by_user_id': createdByUserId,
        if (cashierName.isNotEmpty) 'cashier_name': cashierName,
        if (shiftId != null) 'shift_id': shiftId,
        'date': date.toIso8601String(),
        'created_at': createdAt.toIso8601String(),
        'updated_at': updatedAt.toIso8601String(),
      };

  factory Voucher.fromMap(Map<String, Object?> m) => Voucher(
        id: (m['id'] as num?)?.toInt(),
        number: (m['number'] ?? '') as String,
        kind: VoucherKind.fromCode((m['kind'] ?? 'receipt') as String),
        accountId: (m['account_id'] as num?)?.toInt(),
        txId: (m['tx_id'] as num?)?.toInt(),
        amount: ((m['amount'] ?? 0) as num).toDouble(),
        currency: (m['currency'] ?? 'YER') as String,
        statement: (m['statement'] ?? '') as String,
        notes: (m['notes'] ?? '') as String,
        status: (m['status'] ?? 'draft') as String,
        createdByUserId: (m['created_by_user_id'] as num?)?.toInt(),
        cashierName: (m['cashier_name'] ?? '') as String,
        shiftId: (m['shift_id'] as num?)?.toInt(),
        date: safeParseDateTime(m['date'], fallbackRaw: m['created_at']),
        createdAt: safeParseDateTime(m['created_at'], fallbackRaw: m['date']),
        updatedAt: safeParseDateTime(
          m['updated_at'],
          fallbackRaw: m['created_at'] ?? m['date'],
        ),
      );
}

// ==================== المستخدمون والصلاحيات ====================

/// الأدوار — نقل حرفي من `ROLES` في نسخة الويب.
enum UserRole {
  admin('مدير النظام', '👑', 'admin'),
  agent('وكيل المدير', '🛡️', 'agent'),
  accountant('محاسب', '🧮', 'accountant'),
  cashier('كاشير', '🛒', 'cashier'),
  dataentry('موظف إدخال', '⌨️', 'dataentry'),
  viewer('عرض فقط', '👁️', 'viewer');

  const UserRole(this.label, this.icon, this.code);
  final String label;
  final String icon;
  final String code;

  static UserRole fromCode(String c) {
    // توافق خلفي: البذرة القديمة كانت تستخدم 'manager' بدل 'admin'
    if (c == 'manager') return UserRole.admin;
    if (c == 'pos' || c == 'sales') return UserRole.cashier;
    return UserRole.values.firstWhere(
      (e) => e.code == c,
      orElse: () => UserRole.cashier,
    );
  }

  int get privilegeRank => switch (this) {
        UserRole.viewer => 0,
        UserRole.cashier => 1,
        UserRole.dataentry => 2,
        UserRole.accountant => 3,
        UserRole.agent => 4,
        UserRole.admin => 5,
      };

  /// تقليص الدور بحيث لا يتجاوز السقف الممنوح للجهاز (وخصوصاً في وضع العضو).
  static UserRole clampToCeiling(UserRole operatorRole, UserRole ceilingRole) {
    final cappedCeiling =
        ceilingRole == UserRole.admin ? UserRole.agent : ceilingRole;
    return operatorRole.privilegeRank <= cappedCeiling.privilegeRank
        ? operatorRole
        : cappedCeiling;
  }
}

/// الصلاحيات — نقل حرفي من `PERMS`.
class Perm {
  final String key;
  final String label;
  const Perm(this.key, this.label);
}

const kPerms = <Perm>[
  Perm('add_tx', 'إضافة العمليات'),
  Perm('edit_tx', 'تعديل العمليات'),
  Perm('delete_tx', 'حذف العمليات'),
  Perm('view_reports', 'عرض التقارير'),
  Perm('can_view_sales_summary', 'عرض ملخص وتقارير المبيعات'),
  Perm('export', 'تصدير البيانات'),
  Perm('manage_backup', 'إدارة النسخ الاحتياطي'),
  Perm('manage_users', 'إدارة المستخدمين'),
  Perm('approve_vouchers', 'اعتماد/إلغاء السندات'),
  Perm('manage_currencies', 'إدارة العملات'),
];

/// الصلاحيات الافتراضية لكل دور — منقولة حرفيًا من `defaultPerms`.
Map<String, bool> defaultPerms(UserRole role) {
  switch (role) {
    case UserRole.admin:
      return {for (final p in kPerms) p.key: true};
    // الوكيل يملك الصلاحيات التشغيلية والتقارير، دون صلاحية إدارة الأجهزة والمستخدمين (محصورة بالمالك).
    case UserRole.agent:
      return {
        for (final p in kPerms) p.key: p.key != 'manage_users',
      };
    case UserRole.accountant:
      return {
        'add_tx': true,
        'edit_tx': true,
        'delete_tx': false,
        'view_reports': true,
        'can_view_sales_summary': true,
        'export': true,
        'approve_vouchers': true,
        'manage_currencies': true,
        'manage_backup': false,
        'manage_users': false,
      };
    case UserRole.cashier:
      return {
        'add_tx': true,
        'edit_tx': false,
        'delete_tx': false,
        'view_reports': false,
        'can_view_sales_summary': false,
        'export': false,
        'approve_vouchers': false,
        'manage_currencies': false,
        'manage_backup': false,
        'manage_users': false,
      };
    case UserRole.dataentry:
      return {
        'add_tx': true,
        'edit_tx': true,
        'delete_tx': false,
        'view_reports': false,
        'can_view_sales_summary': false,
        'export': false,
        'approve_vouchers': false,
        'manage_currencies': false,
        'manage_backup': false,
        'manage_users': false,
      };
    case UserRole.viewer:
      return {
        'add_tx': false,
        'edit_tx': false,
        'delete_tx': false,
        'view_reports': true,
        'can_view_sales_summary': false,
        'export': false,
        'approve_vouchers': false,
        'manage_currencies': false,
        'manage_backup': false,
        'manage_users': false,
      };
  }
}

class AppUser {
  final int? id;
  final String name;

  /// (3.70) البريد — مفتاح RBAC في user_permissions (فارغ لصفوف قديمة).
  final String email;
  final UserRole role;
  final String pin;

  /// تجزئة كلمة مرور المستخدم (SHA-256). فارغة = بلا حماية.
  final String password;
  final Map<String, bool> permissions;
  final bool isMe;
  final bool active;
  final bool canApplyDiscount;

  /// معرف الجهاز المخصص له هذا المستخدم (فارغ = متاح لجميع الأجهزة في المنشأة).
  final String deviceId;

  /// ميعاد انتهاء الدوام المعتاد بصيغة HH:mm (فارغ = بدون ميعاد ثابت).
  final String shiftEndTime;

  /// تفعيل إشعار نهاية الدوام/الوردية لهذا المستخدم.
  final bool shiftNotify;
  final DateTime createdAt;
  final DateTime updatedAt;

  const AppUser({
    this.id,
    required this.name,
    this.email = '',
    this.role = UserRole.cashier,
    this.pin = '',
    this.password = '',
    this.permissions = const {},
    this.isMe = false,
    this.active = true,
    this.canApplyDiscount = false,
    this.deviceId = '',
    this.shiftEndTime = '',
    this.shiftNotify = true,
    required this.createdAt,
    required this.updatedAt,
  });

  /// هل يحتاج التبديل إلى هذا المستخدم كلمة مرور؟
  bool get locked => password.isNotEmpty;

  /// هل يملك دور المدير أو وكيل المدير حصراً؟
  bool get isManagerOrAgent =>
      role == UserRole.admin || role == UserRole.agent;

  /// المدير له كل الصلاحيات دائمًا — أما الوكيل فصلاحياته منضبطة ويُحظر عليه manage_users.
  bool can(String perm) {
    if (role == UserRole.admin) return true;
    if (role == UserRole.agent) {
      if (perm == 'manage_users') return false;
      if (perm == 'can_discount') {
        return canApplyDiscount ||
            (permissions['can_discount'] ??
                defaultPerms(role)['can_discount'] ??
                false);
      }
      if (permissions.isEmpty) {
        return defaultPerms(role)[perm] ?? false;
      }
      return permissions[perm] ?? defaultPerms(role)[perm] ?? false;
    }
    if (perm == 'delete_tx' || perm == 'can_delete_tx') return false;
    if (perm == 'can_discount') {
      return canApplyDiscount || (permissions['can_discount'] ?? false);
    }
    if (permissions.isEmpty) {
      return defaultPerms(role)[perm] ?? false;
    }
    return permissions[perm] ?? false;
  }

  String get permSummary {
    if (role == UserRole.admin) return 'جميع الصلاحيات';
    final granted =
        kPerms.where((p) => permissions[p.key] == true).map((p) => p.label);
    if (granted.isEmpty) return 'لا صلاحيات';
    return granted.join('، ');
  }

  AppUser copyWith({
    int? id,
    String? name,
    String? email,
    UserRole? role,
    String? pin,
    String? password,
    Map<String, bool>? permissions,
    bool? isMe,
    bool? active,
    bool? canApplyDiscount,
    String? deviceId,
    String? shiftEndTime,
    bool? shiftNotify,
    DateTime? updatedAt,
  }) =>
      AppUser(
        id: id ?? this.id,
        name: name ?? this.name,
        email: email ?? this.email,
        role: role ?? this.role,
        pin: pin ?? this.pin,
        password: password ?? this.password,
        permissions: permissions ?? this.permissions,
        isMe: isMe ?? this.isMe,
        active: active ?? this.active,
        canApplyDiscount: canApplyDiscount ?? this.canApplyDiscount,
        deviceId: deviceId ?? this.deviceId,
        shiftEndTime: shiftEndTime ?? this.shiftEndTime,
        shiftNotify: shiftNotify ?? this.shiftNotify,
        createdAt: createdAt,
        updatedAt: updatedAt ?? DateTime.now(),
      );

  Map<String, Object?> toMap() => {
        if (id != null) 'id': id,
        'name': name,
        'email': email,
        'role': role.code,
        'pin': pin,
        'password': password,
        'permissions': permissions.entries
            .where((e) => e.value)
            .map((e) => e.key)
            .join(','),
        'is_me': isMe ? 1 : 0,
        'active': active ? 1 : 0,
        'can_apply_discount': canApplyDiscount ? 1 : 0,
        'device_id': deviceId,
        'shift_end_time': shiftEndTime,
        'shift_notify': shiftNotify ? 1 : 0,
        'created_at': createdAt.toIso8601String(),
        'updated_at': updatedAt.toIso8601String(),
      };

  factory AppUser.fromMap(Map<String, Object?> m) {
    final raw = ((m['permissions'] ?? '') as String)
        .split(',')
        .where((s) => s.trim().isNotEmpty)
        .toSet();
    final role = UserRole.fromCode((m['role'] ?? 'cashier') as String);
    final discountDefault = role == UserRole.admin || role == UserRole.agent;
    final permsMap = raw.isEmpty
        ? defaultPerms(role)
        : {for (final p in kPerms) p.key: raw.contains(p.key)};
    return AppUser(
      id: (m['id'] as num?)?.toInt(),
      name: (m['name'] ?? '') as String,
      email: '${m['email'] ?? ''}',
      role: role,
      pin: (m['pin'] ?? '') as String,
      password: (m['password'] ?? '') as String,
      permissions: permsMap,
      isMe: ((m['is_me'] ?? 0) as num).toInt() == 1,
      active: ((m['active'] ?? 1) as num).toInt() == 1,
      canApplyDiscount:
          ((m['can_apply_discount'] ?? (discountDefault ? 1 : 0)) as num)
                  .toInt() ==
              1,
      deviceId: '${m['device_id'] ?? ''}'.trim(),
      shiftEndTime: '${m['shift_end_time'] ?? ''}'.trim(),
      shiftNotify: ((m['shift_notify'] ?? 1) as num).toInt() == 1,
      createdAt: safeParseDateTime(m['created_at'], fallbackRaw: m['updated_at']),
      updatedAt: safeParseDateTime(m['updated_at'], fallbackRaw: m['created_at']),
    );
  }
}

// ==================== الدردشة ====================

class ChatMessage {
  final int? id;
  final int conversationId;
  final String sender;
  final String body;

  /// text / statement / voucher
  final String kind;
  final String payload;
  final DateTime createdAt;

  const ChatMessage({
    this.id,
    required this.conversationId,
    this.sender = '',
    this.body = '',
    this.kind = 'text',
    this.payload = '',
    required this.createdAt,
  });

  bool get isMine => sender == 'me';

  Map<String, Object?> toMap() => {
        if (id != null) 'id': id,
        'conversation_id': conversationId,
        'sender': sender,
        'body': body,
        'kind': kind,
        'payload': payload,
        'created_at': createdAt.toIso8601String(),
      };

  factory ChatMessage.fromMap(Map<String, Object?> m) => ChatMessage(
        id: m['id'] as int?,
        conversationId: (m['conversation_id'] ?? 0) as int,
        sender: (m['sender'] ?? '') as String,
        body: (m['body'] ?? '') as String,
        kind: (m['kind'] ?? 'text') as String,
        payload: (m['payload'] ?? '') as String,
        createdAt: safeParseDateTime(m['created_at']),
      );
}

// ==================== المخزون والأصناف ====================

/// نوع حركة المخزون.
enum StockKind {
  purchase('purchase', 'شراء'),
  sale('sale', 'بيع'),
  adjust('adjust', 'تسوية'),
  ret('return', 'مرتجع');

  final String code;
  final String label;
  const StockKind(this.code, this.label);

  static StockKind fromCode(String c) {
    final normalized = c.trim();
    if (normalized == 'returnIn') return StockKind.ret;
    return StockKind.values.firstWhere(
      (e) => e.code == normalized,
      orElse: () => StockKind.purchase,
    );
  }

  /// إشارة تأثير الحركة على الكمية المتبقية.
  int get qtySign => switch (this) {
        StockKind.purchase => 1,
        StockKind.ret => 1,
        StockKind.sale => -1,
        StockKind.adjust => 1,
      };

  /// إشارة الحركة الكمية من رمزها النصي في قاعدة البيانات والمزامنة (مصدر موحد):
  /// purchase / return / returnIn => +1، وما عداها (sale أو غير معروف) => -1.
  /// ملاحظة: حركة adjust (الجرد المطلق) تُفحص صراحةً قبل استدعاء هذه الدالة.
  static int signForCode(String code) {
    final normalized = code.trim();
    if (normalized == purchase.code ||
        normalized == ret.code ||
        normalized == 'returnIn') {
      return 1;
    }
    return -1;
  }
}

/// فئة/قسم أصناف داخل المخزون.
///
/// الفئات مستقلة عن تصنيفات الحسابات، ويمكن إنشاء عدد غير محدود منها.
/// (2026-09-22) معرّف افتراضي لمجموعة «عام»: الفئات بلا قسم تُعرض تحته
/// (ليس صفاً حقيقياً في جدول sections بل تجميعة عرض).
const int kGeneralSectionId = -1;

/// (2026-09-22) قسم المتجر — المستوى الأول في هرمية:
/// القسم (إلكترونيات/ملابس/…) ← الفئة ← الصنف.
class Section {
  final int? id;
  final String name;

  /// (قديم) رمز تعبيري مخزّن في عمود `icon` — يُبقى للتوافق مع البيانات القديمة.
  final String icon;

  /// (2026-09-24) مفتاح الأيقونة من `IconCatalog` (مثال: `tools`, `phone`).
  final String iconKey;

  /// (2026-09-24) لون الكرت بصيغة HEX (مثال: `#0D6EFD`) أو مفتاح نغمة
  /// باستيل (مثال: `blue`). فارغ ⇒ اللون الافتراضي.
  final String colorHex;

  /// (2026-09-24) مسار صورة اختيارية تظهر أعلى كرت القسم.
  final String imagePath;

  final int sortOrder;
  final bool deleted;
  final DateTime createdAt;
  final DateTime updatedAt;

  const Section({
    this.id,
    required this.name,
    this.icon = '',
    this.iconKey = '',
    this.colorHex = '',
    this.imagePath = '',
    this.sortOrder = 0,
    this.deleted = false,
    required this.createdAt,
    required this.updatedAt,
  });

  /// الأيقونة الفعالة: المفتاح الحديث إن وُجد، وإلا الرمز القديم.
  String get effectiveIcon => iconKey.isNotEmpty ? iconKey : icon;

  Section copyWith({
    int? id,
    String? name,
    String? icon,
    String? iconKey,
    String? colorHex,
    String? imagePath,
    int? sortOrder,
    bool? deleted,
    DateTime? updatedAt,
  }) =>
      Section(
        id: id ?? this.id,
        name: name ?? this.name,
        icon: icon ?? this.icon,
        iconKey: iconKey ?? this.iconKey,
        colorHex: colorHex ?? this.colorHex,
        imagePath: imagePath ?? this.imagePath,
        sortOrder: sortOrder ?? this.sortOrder,
        deleted: deleted ?? this.deleted,
        createdAt: createdAt,
        updatedAt: updatedAt ?? DateTime.now(),
      );

  Map<String, Object?> toMap() => {
        if (id != null) 'id': id,
        'name': name,
        'icon': icon,
        'icon_key': iconKey,
        'color_hex': colorHex,
        'image_path': imagePath,
        'sort_order': sortOrder,
        'deleted_at': deleted ? updatedAt.toIso8601String() : '',
        'created_at': createdAt.toIso8601String(),
        'updated_at': updatedAt.toIso8601String(),
      };

  factory Section.fromMap(Map<String, Object?> m) {
    final created = safeParseDateTime(
      m['created_at'],
      fallbackRaw: m['updated_at'],
      fallback: DateTime.now(),
    );
    return Section(
      id: (m['id'] as num?)?.toInt(),
      name: '${m['name'] ?? ''}',
      icon: '${m['icon'] ?? ''}',
      iconKey: '${m['icon_key'] ?? ''}',
      colorHex: '${m['color_hex'] ?? ''}',
      imagePath: '${m['image_path'] ?? ''}',
      sortOrder: ((m['sort_order'] ?? 0) as num).toInt(),
      deleted: '${m['deleted_at'] ?? ''}'.trim().isNotEmpty,
      createdAt: created,
      updatedAt: safeParseDateTime(m['updated_at'], fallback: created),
    );
  }
}

/// وردية عمل / دوام موظف على جهاز معين (v34).
class WorkShift {
  final int? id;
  final String workspaceId;
  final String deviceId;
  final int? userId;
  final String userName;
  final DateTime openedAt;
  final DateTime? closedAt;
  final String plannedEndAt;

  /// 'open' | 'closed' | 'parked'
  final String status;
  final double salesTotal;
  final double returnsTotal;
  final double netSales;
  final int invoiceCount;
  final int? handoverToUserId;
  final String handoverToUserName;
  final String notes;
  final String notifiedAt;
  final DateTime updatedAt;

  const WorkShift({
    this.id,
    this.workspaceId = 'default',
    this.deviceId = '',
    this.userId,
    this.userName = '',
    required this.openedAt,
    this.closedAt,
    this.plannedEndAt = '',
    this.status = 'open',
    this.salesTotal = 0,
    this.returnsTotal = 0,
    this.netSales = 0,
    this.invoiceCount = 0,
    this.handoverToUserId,
    this.handoverToUserName = '',
    this.notes = '',
    this.notifiedAt = '',
    required this.updatedAt,
  });

  bool get isOpen => status == 'open';
  bool get isParked => status == 'parked';
  bool get isClosed => status == 'closed';

  String get statusLabel => switch (status) {
        'closed' => 'مغلقة',
        'parked' => 'معلّقة',
        _ => 'نشطة',
      };

  WorkShift copyWith({
    int? id,
    String? workspaceId,
    String? deviceId,
    int? userId,
    String? userName,
    DateTime? openedAt,
    DateTime? closedAt,
    bool clearClosedAt = false,
    String? plannedEndAt,
    String? status,
    double? salesTotal,
    double? returnsTotal,
    double? netSales,
    int? invoiceCount,
    int? handoverToUserId,
    String? handoverToUserName,
    String? notes,
    String? notifiedAt,
    DateTime? updatedAt,
  }) =>
      WorkShift(
        id: id ?? this.id,
        workspaceId: workspaceId ?? this.workspaceId,
        deviceId: deviceId ?? this.deviceId,
        userId: userId ?? this.userId,
        userName: userName ?? this.userName,
        openedAt: openedAt ?? this.openedAt,
        closedAt: clearClosedAt ? null : (closedAt ?? this.closedAt),
        plannedEndAt: plannedEndAt ?? this.plannedEndAt,
        status: status ?? this.status,
        salesTotal: salesTotal ?? this.salesTotal,
        returnsTotal: returnsTotal ?? this.returnsTotal,
        netSales: netSales ?? this.netSales,
        invoiceCount: invoiceCount ?? this.invoiceCount,
        handoverToUserId: handoverToUserId ?? this.handoverToUserId,
        handoverToUserName: handoverToUserName ?? this.handoverToUserName,
        notes: notes ?? this.notes,
        notifiedAt: notifiedAt ?? this.notifiedAt,
        updatedAt: updatedAt ?? DateTime.now(),
      );

  Map<String, Object?> toMap() => {
        if (id != null) 'id': id,
        'workspace_id': workspaceId,
        'device_id': deviceId,
        'user_id': userId,
        'user_name': userName,
        'opened_at': openedAt.toIso8601String(),
        'closed_at': closedAt?.toIso8601String() ?? '',
        'planned_end_at': plannedEndAt,
        'status': status,
        'sales_total': salesTotal,
        'returns_total': returnsTotal,
        'net_sales': netSales,
        'invoice_count': invoiceCount,
        'handover_to_user_id': handoverToUserId,
        'handover_to_user_name': handoverToUserName,
        'notes': notes,
        'notified_at': notifiedAt,
        'updated_at': updatedAt.toIso8601String(),
      };

  factory WorkShift.fromMap(Map<String, Object?> m) {
    final opened = safeParseDateTime(m['opened_at'], fallback: DateTime.now());
    final rawClosed = '${m['closed_at'] ?? ''}'.trim();
    return WorkShift(
      id: (m['id'] as num?)?.toInt(),
      workspaceId: '${m['workspace_id'] ?? 'default'}'.trim().isEmpty
          ? 'default'
          : '${m['workspace_id']}',
      deviceId: '${m['device_id'] ?? ''}'.trim(),
      userId: (m['user_id'] as num?)?.toInt(),
      userName: '${m['user_name'] ?? ''}'.trim(),
      openedAt: opened,
      closedAt: rawClosed.isEmpty ? null : safeParseNullableDateTime(rawClosed),
      plannedEndAt: '${m['planned_end_at'] ?? ''}'.trim(),
      status: '${m['status'] ?? 'open'}'.trim().isEmpty
          ? 'open'
          : '${m['status']}',
      salesTotal: ((m['sales_total'] ?? 0) as num).toDouble(),
      returnsTotal: ((m['returns_total'] ?? 0) as num).toDouble(),
      netSales: ((m['net_sales'] ?? 0) as num).toDouble(),
      invoiceCount: ((m['invoice_count'] ?? 0) as num).toInt(),
      handoverToUserId: (m['handover_to_user_id'] as num?)?.toInt(),
      handoverToUserName: '${m['handover_to_user_name'] ?? ''}'.trim(),
      notes: '${m['notes'] ?? ''}'.trim(),
      notifiedAt: '${m['notified_at'] ?? ''}'.trim(),
      updatedAt: safeParseDateTime(m['updated_at'], fallback: opened),
    );
  }
}


class ItemCategory {
  final int? id;

  /// (2026-09-22) الفئة الأب — null تعني فئة رئيسية (جذر في الشجرة).
  final int? parentId;

  /// (2026-09-22) القسم الذي تتبعه هذه الفئة — null ⇒ «عام/بدون قسم».
  final int? sectionId;
  final String name;

  /// (2026-09-24) مفتاح الأيقونة من `IconCatalog`.
  final String iconKey;

  /// (2026-09-24) لون الكرت (HEX أو مفتاح نغمة باستيل).
  final String colorHex;

  /// (2026-09-24) مسار صورة اختيارية للفئة.
  final String imagePath;

  final DateTime createdAt;
  final DateTime updatedAt;

  /// (2026-09-22) الفئات الفرعية المباشرة — تُملأ في طبقة العرض عند
  /// بناء الشجرة، ولا تُخزَّن في قاعدة البيانات (مشتقة من parent_id).
  final List<ItemCategory> children;

  const ItemCategory({
    this.id,
    this.parentId,
    this.sectionId,
    required this.name,
    this.iconKey = '',
    this.colorHex = '',
    this.imagePath = '',
    required this.createdAt,
    required this.updatedAt,
    this.children = const [],
  });

  /// فئة رئيسية (جذر) إن لم يكن لها أب.
  bool get isRoot => parentId == null;

  /// بلا قسم محدد ⇒ تُعرض تحت «عام».
  bool get withoutSection => sectionId == null;

  /// هل لها فئات فرعية؟
  bool get hasChildren => children.isNotEmpty;

  /// (3.98.41) جمع كل معرفات الفئات الأحفاد والتابعة شجرياً لأي عمق.
  Set<int> get allDescendantIds {
    final ids = <int>{};
    void collect(ItemCategory cat) {
      for (final child in cat.children) {
        if (child.id != null) {
          ids.add(child.id!);
          collect(child);
        }
      }
    }
    collect(this);
    return ids;
  }

  /// المعرف الذاتي مضافاً إليه كل معرفات الأحفاد شجرياً.
  Set<int> get selfAndAllDescendantIds {
    final ids = <int>{};
    if (id != null) ids.add(id!);
    ids.addAll(allDescendantIds);
    return ids;
  }

  ItemCategory copyWith({
    int? id,
    int? parentId,
    bool clearParentId = false,
    int? sectionId,
    bool clearSectionId = false,
    String? name,
    String? iconKey,
    String? colorHex,
    String? imagePath,
    DateTime? updatedAt,
    List<ItemCategory>? children,
  }) =>
      ItemCategory(
        id: id ?? this.id,
        parentId: clearParentId ? null : (parentId ?? this.parentId),
        sectionId: clearSectionId ? null : (sectionId ?? this.sectionId),
        name: name ?? this.name,
        iconKey: iconKey ?? this.iconKey,
        colorHex: colorHex ?? this.colorHex,
        imagePath: imagePath ?? this.imagePath,
        createdAt: createdAt,
        updatedAt: updatedAt ?? DateTime.now(),
        children: children ?? this.children,
      );

  /// يربط الأبناء بهذه الفئة (نسخة جديدة للواجهة الثابتة).
  ItemCategory withChildren(List<ItemCategory> subs) =>
      copyWith(children: subs);

  Map<String, Object?> toMap() => {
        if (id != null) 'id': id,
        'name': name,
        if (parentId != null) 'parent_id': parentId,
        if (sectionId != null) 'section_id': sectionId,
        'icon_key': iconKey,
        'color_hex': colorHex,
        'image_path': imagePath,
        'created_at': createdAt.toIso8601String(),
        'updated_at': updatedAt.toIso8601String(),
      };

  factory ItemCategory.fromMap(Map<String, Object?> m) {
    final created = safeParseDateTime(
      m['created_at'],
      fallbackRaw: m['updated_at'],
    );
    return ItemCategory(
      id: (m['id'] as num?)?.toInt(),
      parentId: (m['parent_id'] as num?)?.toInt(),
      sectionId: (m['section_id'] as num?)?.toInt(),
      name: '${m['name'] ?? ''}',
      iconKey: '${m['icon_key'] ?? ''}',
      colorHex: '${m['color_hex'] ?? ''}',
      imagePath: '${m['image_path'] ?? ''}',
      createdAt: created,
      updatedAt: safeParseDateTime(m['updated_at'], fallback: created),
    );
  }
}

/// وحدة تعبئة إضافية لصنف في المخزون (باكت، كرتون، درزن...).
///
/// رصيد المخزون الفعلي للصنف يُحفظ دائماً بالوحدة الأساسية الصغرى (معامل التحويل = 1)،
/// وعند بيع أو شراء وحدة تعبئة يتم ضرب الكمية في [conversionFactor].
class ItemUnit {
  final String name;
  final double conversionFactor;
  final double sellPrice;
  final String barcode;

  const ItemUnit({
    required this.name,
    required this.conversionFactor,
    required this.sellPrice,
    this.barcode = '',
  });

  double get normalizedFactor =>
      (conversionFactor.isFinite && conversionFactor > 0)
          ? conversionFactor
          : 1.0;

  ItemUnit copyWith({
    String? name,
    double? conversionFactor,
    double? sellPrice,
    String? barcode,
  }) =>
      ItemUnit(
        name: name ?? this.name,
        conversionFactor: conversionFactor ?? this.conversionFactor,
        sellPrice: sellPrice ?? this.sellPrice,
        barcode: barcode ?? this.barcode,
      );

  Map<String, Object?> toJson() => {
        'name': name.trim(),
        'conversion_factor': normalizedFactor,
        'sell_price': sellPrice,
        'barcode': barcode.trim(),
      };

  factory ItemUnit.fromJson(Map<String, Object?> m) {
    final factorRaw =
        m['conversion_factor'] ?? m['conversionFactor'] ?? m['factor'] ?? 1;
    final priceRaw = m['sell_price'] ?? m['sellPrice'] ?? m['price'] ?? 0;
    final factor = (factorRaw is num)
        ? factorRaw.toDouble()
        : (double.tryParse('$factorRaw'.trim()) ?? 1.0);
    final price = (priceRaw is num)
        ? priceRaw.toDouble()
        : (double.tryParse('$priceRaw'.trim()) ?? 0.0);
    return ItemUnit(
      name: '${m['name'] ?? ''}'.trim(),
      conversionFactor: (factor.isFinite && factor > 0) ? factor : 1.0,
      sellPrice: (price.isFinite && price >= 0) ? price : 0.0,
      barcode: '${m['barcode'] ?? ''}'.trim(),
    );
  }

  static String encodeList(List<ItemUnit> units) {
    if (units.isEmpty) return '[]';
    return jsonEncode([for (final u in units) u.toJson()]);
  }

  static List<ItemUnit> decodeList(Object? raw) {
    if (raw == null) return const [];
    Object? decoded = raw;
    if (raw is String) {
      final s = raw.trim();
      if (s.isEmpty || s == '[]' || s.toLowerCase() == 'null') {
        return const [];
      }
      try {
        decoded = jsonDecode(s);
      } catch (_) {
        return const [];
      }
    }
    if (decoded is! List) return const [];
    final out = <ItemUnit>[];
    for (final entry in decoded) {
      if (entry is Map) {
        final unit = ItemUnit.fromJson(
          entry.map((k, v) => MapEntry('$k', v)),
        );
        if (unit.name.isNotEmpty) {
          out.add(unit);
        }
      }
    }
    return List.unmodifiable(out);
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ItemUnit &&
          other.name == name &&
          other.conversionFactor == conversionFactor &&
          other.sellPrice == sellPrice &&
          other.barcode == barcode;

  @override
  int get hashCode =>
      Object.hash(name, conversionFactor, sellPrice, barcode);
}

/// صنف في المخزون.
class Item {
  final int? id;
  final String name;
  final int? categoryId;

  /// (2026-09-22) القسم الذي يتبعه الصنف (يُشتق من فئته إن لم يُحدَّد).
  final int? sectionId;

  /// (2026-09-24) **رقم الترقيم السريع (PLU)**: رقم تسلسلي فريد وثابت
  /// يتولّد مرة واحدة عند إضافة الصنف ويبقى للأبد — لا يتغيّر بإعادة
  /// الترتيب أو الفرز (أبجدي/سعر/كمية) ولا يُعاد استخدامه بعد الحذف.
  final int? plu;
  final String sku;
  final String unit;
  final double buyPrice;
  final double sellPrice;
  final double quantity;
  final double minQuantity;
  final String currency;
  final String category;
  final String notes;
  final String image;
  final bool archived;
  final bool isDeleted;
  final bool isActive;
  final bool excludeFromShortages;

  /// تاريخ الصلاحية الاختياري بصيغة YYYY-MM-DD (فارغ = بدون تاريخ صلاحية).
  final String expiryDate;

  /// وحدات التعبئة الإضافية لهذا الصنف (باكت، كرتون، درزن...).
  final List<ItemUnit> units;
  final DateTime createdAt;
  final DateTime updatedAt;

  const Item({
    this.id,
    required this.name,
    this.categoryId,
    this.sectionId,
    this.plu,
    this.sku = '',
    this.unit = 'حبة',
    this.buyPrice = 0,
    this.sellPrice = 0,
    this.quantity = 0,
    this.minQuantity = 0,
    this.currency = 'YER',
    this.category = '',
    this.notes = '',
    this.image = '',
    this.archived = false,
    this.isDeleted = false,
    this.isActive = true,
    this.excludeFromShortages = false,
    this.expiryDate = '',
    this.units = const [],
    required this.createdAt,
    required this.updatedAt,
  });

  /// كل باركودات وحدات التعبئة الإضافية غير الفارغة.
  List<String> get unitBarcodes => [
        for (final u in units)
          if (u.barcode.trim().isNotEmpty) u.barcode.trim(),
      ];

  /// يطابق [code] مع الباركود الأساسي للصنف (`unit == null`) أو أحد باركودات وحدات التعبئة.
  ({bool matched, ItemUnit? unit}) matchBarcode(String code) {
    final q = code.trim().toLowerCase();
    if (q.isEmpty) return (matched: false, unit: null);
    if (sku.trim().toLowerCase() == q) {
      return (matched: true, unit: null);
    }
    for (final u in units) {
      if (u.barcode.trim().toLowerCase() == q) {
        return (matched: true, unit: u);
      }
    }
    return (matched: false, unit: null);
  }

  /// ربح الوحدة الواحدة.
  double get unitProfit => sellPrice - buyPrice;

  /// نسبة الربح إلى سعر الشراء (٪).
  double get marginPercent => buyPrice <= 0 ? 0 : (unitProfit / buyPrice) * 100;

  /// قيمة المخزون بسعر الشراء.
  double get stockCost => buyPrice * quantity;

  /// قيمة المخزون بسعر البيع.
  double get stockValue => sellPrice * quantity;

  /// الربح المتوقع لو بيع كل المتبقي.
  double get expectedProfit => unitProfit * quantity;

  bool get low => minQuantity > 0 && quantity <= minQuantity;
  bool get out => quantity <= 0;

  DateTime? get parsedExpiryDate {
    final s = expiryDate.trim();
    if (s.isEmpty) return null;
    return safeParseNullableDateTime(s);
  }

  bool get hasExpiry => parsedExpiryDate != null;

  bool get isExpired {
    final dt = parsedExpiryDate;
    if (dt == null) return false;
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final exp = DateTime(dt.year, dt.month, dt.day);
    return exp.isBefore(today);
  }

  bool isExpiringSoon({int withinDays = 30}) {
    final dt = parsedExpiryDate;
    if (dt == null) return false;
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final exp = DateTime(dt.year, dt.month, dt.day);
    final diff = exp.difference(today).inDays;
    return diff >= 0 && diff <= withinDays;
  }

  Item copyWith({
    int? id,
    String? name,
    int? categoryId,
    bool clearCategoryId = false,
    int? sectionId,
    bool clearSectionId = false,
    int? plu,
    String? sku,
    String? unit,
    double? buyPrice,
    double? sellPrice,
    double? quantity,
    double? minQuantity,
    String? currency,
    String? category,
    String? notes,
    String? image,
    bool? archived,
    bool? isDeleted,
    bool? isActive,
    bool? excludeFromShortages,
    String? expiryDate,
    List<ItemUnit>? units,
  }) =>
      Item(
        id: id ?? this.id,
        name: name ?? this.name,
        categoryId: clearCategoryId ? null : (categoryId ?? this.categoryId),
        sectionId: clearSectionId ? null : (sectionId ?? this.sectionId),
        plu: plu ?? this.plu,
        sku: sku ?? this.sku,
        unit: unit ?? this.unit,
        buyPrice: buyPrice ?? this.buyPrice,
        sellPrice: sellPrice ?? this.sellPrice,
        quantity: quantity ?? this.quantity,
        minQuantity: minQuantity ?? this.minQuantity,
        currency: currency ?? this.currency,
        category: category ?? this.category,
        notes: notes ?? this.notes,
        image: image ?? this.image,
        archived: archived ?? this.archived,
        isDeleted: isDeleted ?? this.isDeleted,
        isActive: isActive ?? this.isActive,
        excludeFromShortages: excludeFromShortages ?? this.excludeFromShortages,
        expiryDate: expiryDate ?? this.expiryDate,
        units: units ?? this.units,
        createdAt: createdAt,
        updatedAt: DateTime.now(),
      );

  Map<String, Object?> toMap() => {
        if (id != null) 'id': id,
        'name': name,
        'category_id': categoryId,
        if (sectionId != null) 'section_id': sectionId,
        if (plu != null) 'plu': plu,
        'sku': sku,
        'unit': unit,
        'buy_price': buyPrice,
        'sell_price': sellPrice,
        'quantity': quantity,
        'min_quantity': minQuantity,
        'currency': currency,
        'category': category,
        'notes': notes,
        'image': image,
        'archived': archived ? 1 : 0,
        'is_deleted': isDeleted ? 1 : 0,
        'is_active': isActive ? 1 : 0,
        'exclude_from_shortages': excludeFromShortages ? 1 : 0,
        'expiry_date': expiryDate,
        'units_json': ItemUnit.encodeList(units),
        'created_at': createdAt.toIso8601String(),
        'updated_at': updatedAt.toIso8601String(),
      };

  factory Item.fromMap(Map<String, Object?> m) {
    final created = safeParseDateTime(
      m['created_at'],
      fallbackRaw: m['updated_at'],
    );
    return Item(
      id: (m['id'] as num?)?.toInt(),
      name: '${m['name'] ?? ''}',
      categoryId: (m['category_id'] as num?)?.toInt(),
      sectionId: (m['section_id'] as num?)?.toInt(),
      plu: (m['plu'] as num?)?.toInt(),
      sku: '${m['sku'] ?? ''}',
      unit: '${m['unit'] ?? 'حبة'}',
      buyPrice: ((m['buy_price'] ?? 0) as num).toDouble(),
      sellPrice: ((m['sell_price'] ?? 0) as num).toDouble(),
      quantity: ((m['quantity'] ?? 0) as num).toDouble(),
      minQuantity: ((m['min_quantity'] ?? 0) as num).toDouble(),
      currency: '${m['currency'] ?? 'YER'}',
      category: '${m['category_name'] ?? m['category'] ?? ''}',
      notes: '${m['notes'] ?? ''}',
      image: '${m['image'] ?? ''}',
      archived: ((m['archived'] ?? 0) as num).toInt() == 1,
      isDeleted: ((m['is_deleted'] ?? 0) as num).toInt() == 1 ||
          (m['deleted_at'] != null &&
              '${m['deleted_at']}'.trim().isNotEmpty &&
              '${m['deleted_at']}'.trim().toLowerCase() != 'null'),
      isActive: ((m['is_active'] ?? 1) as num).toInt() == 1,
      excludeFromShortages:
          ((m['exclude_from_shortages'] ?? 0) as num).toInt() == 1,
      expiryDate: '${m['expiry_date'] ?? ''}'.trim(),
      units: ItemUnit.decodeList(m['units_json'] ?? m['units']),
      createdAt: created,
      updatedAt: safeParseDateTime(m['updated_at'], fallback: created),
    );
  }
}

/// حركة مخزنية (شراء/بيع/تسوية/مرتجع).
class StockMove {
  final int? id;
  final int itemId;
  final StockKind kind;
  final double quantity;
  final double unitPrice;
  final int? accountId;
  final String notes;
  final DateTime date;
  final DateTime createdAt;

  const StockMove({
    this.id,
    required this.itemId,
    required this.kind,
    required this.quantity,
    this.unitPrice = 0,
    this.accountId,
    this.notes = '',
    required this.date,
    required this.createdAt,
  });

  double get total => quantity * unitPrice;

  /// الربح المحقق: يُحسب للبيع فقط، مقابل سعر الشراء الممرّر.
  double profitAgainst(double buyPrice) =>
      kind == StockKind.sale ? (unitPrice - buyPrice) * quantity : 0;

  Map<String, Object?> toMap() => {
        if (id != null) 'id': id,
        'item_id': itemId,
        'kind': kind.code,
        'quantity': quantity,
        'unit_price': unitPrice,
        'account_id': accountId,
        'notes': notes,
        'date': date.toIso8601String(),
        'created_at': createdAt.toIso8601String(),
      };

  factory StockMove.fromMap(Map<String, Object?> m) {
    final d = safeParseDateTime(m['date'], fallbackRaw: m['created_at']);
    return StockMove(
      id: (m['id'] as num?)?.toInt(),
      itemId: ((m['item_id'] ?? 0) as num).toInt(),
      kind: StockKind.fromCode('${m['kind'] ?? 'purchase'}'),
      quantity: ((m['quantity'] ?? 0) as num).toDouble(),
      unitPrice: ((m['unit_price'] ?? 0) as num).toDouble(),
      accountId: (m['account_id'] as num?)?.toInt(),
      notes: '${m['notes'] ?? ''}',
      date: d,
      createdAt: safeParseDateTime(m['created_at'], fallback: d),
    );
  }
}

/// إدخال واحد في سجل حركات الصنف (للعرض في صفحة «تتبع حركات الصنف»).
/// يُحسَب الرصيد التراكمي من الكمية الافتتاحية عبر طيّ الحركات زمنياً
/// (من الأقدم إلى الأحدث)، ويُعرَّض اسم الجهاز الذي نفّذ كل حركة.
class StockHistoryEntry {
  /// نوع الحركة (شراء/بيع/تسوية/مرتجع).
  final StockKind kind;

  /// مقدار الحركة (كمية الشراء/البيع/التسوية/الإرجاع).
  final double quantity;

  /// السعر الوحدوي عند توفر الحركة (للحركات ذات سعر).
  final double unitPrice;

  /// ملاحظات الحركة إن وُجدت.
  final String notes;

  /// تاريخ تنفيذ الحركة.
  final DateTime date;

  /// اسم الجهاز (أو المستخدم) الذي نفّذ الحركة.
  final String deviceName;

  /// الرصيد التراكمي بعد هذه الحركة (الكمية المتبقية بعد طيّ الحركة).
  final double runningQty;

  /// [true] إذا كان هذا الإدخال هو «الكمية الافتتاحية» (الصفر الافتراضي
  /// قبل أول حركة) — يُعرض كأول سطر في الجدول دون نوع حركة ولا تغيير.
  final bool isOpening;

  /// التغيير الفعلي المحتسب في الرصيد (يفيد خاصةً حركات الجرد `adjust`
  /// حيث تمثل `quantity` الرصيد الجديد بينما التغيير هو `quantity - الرصيد السابق`).
  final double? _delta;

  const StockHistoryEntry({
    required this.kind,
    required this.quantity,
    required this.date,
    required this.runningQty,
    this.unitPrice = 0,
    this.notes = '',
    this.deviceName = '',
    this.isOpening = false,
    double? delta,
  }) : _delta = delta;

  /// التغيير الفعلي على الرصيد (للتسوية: الفارق المحسوب إن وُجد).
  double get delta => isOpening
      ? 0
      : (_delta ??
          (kind == StockKind.adjust ? quantity : kind.qtySign * quantity));

  Map<String, Object?> toMap() => {
        'kind': kind.code,
        'quantity': quantity,
        'unit_price': unitPrice,
        'notes': notes,
        'date': date.toIso8601String(),
        'device_name': deviceName,
        'running_qty': runningQty,
        'is_opening': isOpening,
        'delta': delta,
      };
}

/// تنبيه/تذكير يدوي (مرتبط بحساب عميل/مورد أو عام).
class Reminder {
  final int? id;
  final int? accountId;
  final String title;
  final String note;
  final DateTime dueAt;

  /// '' (مرة واحدة) | 'daily' | 'weekly' | 'monthly'
  final String repeatRule;

  /// 'pending' | 'done' | 'dismissed'
  final String status;
  final bool notifyLocally;
  final String notifiedAt;
  final int? createdByUserId;
  final DateTime createdAt;
  final DateTime updatedAt;

  const Reminder({
    this.id,
    this.accountId,
    required this.title,
    this.note = '',
    required this.dueAt,
    this.repeatRule = '',
    this.status = 'pending',
    this.notifyLocally = true,
    this.notifiedAt = '',
    this.createdByUserId,
    required this.createdAt,
    required this.updatedAt,
  });

  bool get isPending => status == 'pending';
  bool get isDone => status == 'done';
  bool get isOverdue => isPending && dueAt.isBefore(DateTime.now());

  String get repeatLabel => switch (repeatRule) {
        'daily' => 'يومي',
        'weekly' => 'أسبوعي',
        'monthly' => 'شهري',
        _ => 'مرة واحدة',
      };

  Reminder copyWith({
    int? id,
    int? accountId,
    bool clearAccountId = false,
    String? title,
    String? note,
    DateTime? dueAt,
    String? repeatRule,
    String? status,
    bool? notifyLocally,
    String? notifiedAt,
    int? createdByUserId,
  }) =>
      Reminder(
        id: id ?? this.id,
        accountId: clearAccountId ? null : (accountId ?? this.accountId),
        title: title ?? this.title,
        note: note ?? this.note,
        dueAt: dueAt ?? this.dueAt,
        repeatRule: repeatRule ?? this.repeatRule,
        status: status ?? this.status,
        notifyLocally: notifyLocally ?? this.notifyLocally,
        notifiedAt: notifiedAt ?? this.notifiedAt,
        createdByUserId: createdByUserId ?? this.createdByUserId,
        createdAt: createdAt,
        updatedAt: DateTime.now(),
      );

  Map<String, Object?> toMap() => {
        if (id != null) 'id': id,
        'account_id': accountId,
        'title': title,
        'note': note,
        'due_at': dueAt.toIso8601String(),
        'repeat_rule': repeatRule,
        'status': status,
        'notify_locally': notifyLocally ? 1 : 0,
        'notified_at': notifiedAt,
        if (createdByUserId != null) 'created_by_user_id': createdByUserId,
        'created_at': createdAt.toIso8601String(),
        'updated_at': updatedAt.toIso8601String(),
      };

  factory Reminder.fromMap(Map<String, Object?> m) {
    final due = safeParseDateTime(m['due_at'], fallback: DateTime.now());
    final created = safeParseDateTime(m['created_at'], fallback: due);
    return Reminder(
      id: (m['id'] as num?)?.toInt(),
      accountId: (m['account_id'] as num?)?.toInt(),
      title: '${m['title'] ?? ''}',
      note: '${m['note'] ?? ''}',
      dueAt: due,
      repeatRule: '${m['repeat_rule'] ?? ''}'.trim(),
      status: '${m['status'] ?? 'pending'}'.trim().isEmpty
          ? 'pending'
          : '${m['status']}',
      notifyLocally: ((m['notify_locally'] ?? 1) as num).toInt() == 1,
      notifiedAt: '${m['notified_at'] ?? ''}'.trim(),
      createdByUserId: (m['created_by_user_id'] as num?)?.toInt(),
      createdAt: created,
      updatedAt: safeParseDateTime(m['updated_at'], fallback: created),
    );
  }
}
