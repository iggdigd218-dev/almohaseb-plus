import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/accounting.dart';
import '../core/business_activity.dart';
import '../core/device_names.dart';
import '../core/format.dart';
import '../core/item_conflict.dart';
import '../core/media_paths.dart';
import '../core/models.dart';
import '../core/rbac.dart';
import '../core/self_edit_policy.dart';
import '../core/workspace_mode.dart';
import 'repository.dart';
import 'daily_harvest_service.dart';
import 'shift_service.dart';
import 'device_license.dart';
import 'sync/subscription_guard.dart';
import 'sync/sync_engine.dart';
import 'sync/sync_queue.dart';
import '../core/cloud_config.dart';

/// Repo واحدة ومُهيّأة مسبقًا تُحقن عبر ProviderScope.override في main.
/// لا ننشئ نسخة جديدة هنا لضمان أن initSyncInfra() استُدعيت مرة واحدة.
/// (3.70) مفتاح الملاحة العام — مسارات الخروج المؤمَّن وطلبات الخروج
/// تعمل عبره حتى بعد إغلاق الدرج الجانبي.
final GlobalKey<NavigatorState> rootNavigatorKey = GlobalKey<NavigatorState>();

final repoProvider = Provider<Repo>(
  (ref) => throw StateError('repoProvider must be overridden in ProviderScope'),
);

final syncEngineProvider = Provider<SyncEngine>(
  (ref) => throw StateError(
    'syncEngineProvider must be overridden in ProviderScope',
  ),
);

/// عدّاد يُزاد بعد كل تعديل ليُعيد بناء كل ما يعتمد على البيانات.
final refreshProvider = StateProvider<int>((ref) => 0);

void bump(WidgetRef ref) => ref.read(refreshProvider.notifier).state++;

/// الإعدادات كخريطة مفتاح/قيمة — تقابل settings() في نسخة الويب.
final settingsProvider = FutureProvider<Map<String, String>>((ref) async {
  ref.watch(refreshProvider);
  // مهلة قصوى حتى لا يعلق المزود للأبد في أي حالة.
  return ref
      .read(repoProvider)
      .settings()
      .timeout(const Duration(seconds: 8), onTimeout: () => <String, String>{});
});

/// مفتاح الإعداد الذي يتحكم في إظهار/تفعيل «وضع المحاسبة» لنشاط المطاعم والمأكولات.
const String kRestaurantAccountingModeKey = 'restaurant.accountingMode';

/// مفتاح تفعيل طباعة فواتير الأقسام المقسّمة + الفاتورة المجمّعة في المطاعم والكافيهات.
const String kRestaurantSplitPrintBySectionKey = 'restaurant.splitPrintBySection';

/// مفتاح ترتيب طباعة فواتير الأقسام ('sections_first' أو 'customer_first').
const String kRestaurantSplitPrintOrderKey = 'restaurant.splitPrintOrder';

/// هل النشاط التجاري الحالي ينتمي لقالب المطاعم والكافيهات والمأكولات؟
final isRestaurantActivityProvider = Provider<bool>((ref) {
  final st = ref.watch(settingsProvider).valueOrNull;
  return isRestaurantBusinessActivity(st?['businessActivity']);
});

/// هل النشاط التجاري الحالي ينتمي لمنظومة الصيدليات والمستودعات الطبية؟
final isPharmacyActivityProvider = Provider<bool>((ref) {
  final st = ref.watch(settingsProvider).valueOrNull;
  return isPharmacyBusinessActivity(st?['businessActivity']);
});

/// هل يدعم النشاط التجاري الحالي نظام الوحدات المتعددة ومعامل التحويل؟
final supportsMultiUnitProvider = Provider<bool>((ref) {
  final st = ref.watch(settingsProvider).valueOrNull;
  return supportsMultiUnitBusinessActivity(st?['businessActivity']);
});

/// هل «وضع المحاسبة» مفعّل؟
/// - في الأنشطة التجارية العادية: مفعّل دائماً (`true`) دون تغيير.
/// - في نشاط المطاعم والكافيهات والمأكولات: مخفي ومعطّل افتراضياً (`false`)
///   ولا يتفعّل إلا عند اختياره من الإعدادات أو القائمة الجانبية في الثلاث نقاط (⋮).
final restaurantAccountingModeProvider = Provider<bool>((ref) {
  final isRestaurant = ref.watch(isRestaurantActivityProvider);
  if (!isRestaurant) return true;
  final st = ref.watch(settingsProvider).valueOrNull;
  return (st?[kRestaurantAccountingModeKey] ?? '0') == '1';
});

/// وضع السمة (الافتراضي: النهاري الثابت غير المتأثر بإعدادات الجهاز).
final themeModeProvider = StateProvider<ThemeMode>((ref) => ThemeMode.light);

/// حفظ وضع المظهر بشكل دائم في كل من SharedPreferences وقاعدة البيانات المحلية.
Future<void> saveAppThemeMode(WidgetRef ref, ThemeMode mode) async {
  ref.read(themeModeProvider.notifier).state = mode;
  final raw = switch (mode) {
    ThemeMode.dark => 'dark',
    ThemeMode.system => 'system',
    ThemeMode.light => 'light',
  };
  try {
    final sp = await SharedPreferences.getInstance();
    await sp.setString('app_theme_mode', raw);
  } catch (_) {}
  try {
    await ref.read(repoProvider).setSetting('theme', raw);
  } catch (_) {}
}

/// إخفاء الأرصدة.
final hideBalancesProvider = StateProvider<bool>((ref) => false);

/// لغة التطبيق النشطة (الافتراضي: العربية `ar`، أو الإنجليزية `en`).
final appLocaleProvider = StateProvider<Locale>((ref) => const Locale('ar'));

/// حفظ اختيار المستخدم للغة في SharedPreferences وقاعدة البيانات وتطبيق التغيير فوراً.
Future<void> saveAppLocale(WidgetRef ref, Locale locale) async {
  final code = locale.languageCode.toLowerCase().startsWith('en') ? 'en' : 'ar';
  ref.read(appLocaleProvider.notifier).state = Locale(code);
  try {
    final sp = await SharedPreferences.getInstance();
    await sp.setString('app_locale', code);
  } catch (e) {
    debugPrint('saveAppLocale SharedPreferences warning: $e');
  }
  try {
    await ref.read(repoProvider).setSetting('language', code);
  } catch (e) {
    debugPrint('saveAppLocale repo.setSetting warning: $e');
  }
}

/// وضع واجهة التطبيق والقائمة الجانبية (المبيعات / المحاسبة).
enum NavAppMode {
  pos, // وضع المبيعات
  ledger, // وضع المحاسبة
}

class NavAppModeNotifier extends StateNotifier<NavAppMode> {
  NavAppModeNotifier() : super(NavAppMode.ledger) {
    _load();
  }

  static const _prefKey = 'app_nav_mode';

  Future<void> _load() async {
    try {
      final sp = await SharedPreferences.getInstance();
      final val = sp.getString(_prefKey);
      if (val == 'ledger') {
        state = NavAppMode.ledger;
      } else if (val == 'pos') {
        state = NavAppMode.pos;
      }
    } catch (_) {}
  }

  Future<void> setMode(NavAppMode mode) async {
    state = mode;
    try {
      final sp = await SharedPreferences.getInstance();
      await sp.setString(_prefKey, mode == NavAppMode.ledger ? 'ledger' : 'pos');
    } catch (_) {}
  }
}

final navAppModeProvider =
    StateNotifierProvider<NavAppModeNotifier, NavAppMode>((ref) {
  return NavAppModeNotifier();
});

/// العملات المعرَّفة.
final currenciesProvider = FutureProvider<List<CurrencyDef>>((ref) async {
  ref.watch(refreshProvider);
  return ref
      .read(repoProvider)
      .currencies()
      .timeout(const Duration(seconds: 8), onTimeout: () => kDefaultCurrencies);
});

/// فلاتر شاشة الحسابات.
class AccountFilter {
  final String query;
  final AccountKind? kind;
  final String? currency;
  final bool showArchived;
  const AccountFilter({
    this.query = '',
    this.kind,
    this.currency,
    this.showArchived = false,
  });

  AccountFilter copyWith({
    String? query,
    AccountKind? kind,
    bool clearKind = false,
    String? currency,
    bool clearCurrency = false,
    bool? showArchived,
  }) => AccountFilter(
    query: query ?? this.query,
    kind: clearKind ? null : (kind ?? this.kind),
    currency: clearCurrency ? null : (currency ?? this.currency),
    showArchived: showArchived ?? this.showArchived,
  );
}

final accountFilterProvider = StateProvider<AccountFilter>(
  (ref) => const AccountFilter(),
);

/// الحسابات مع أرصدتها، مطبَّقًا عليها الفلتر.
final accountsProvider = FutureProvider<List<AccountWithBalance>>((ref) async {
  ref.watch(refreshProvider);
  final f = ref.watch(accountFilterProvider);
  final repo = ref.read(repoProvider);

  final all = await repo.accounts(includeArchived: true);
  final balances = await repo.allBalances(all);

  final q = f.query.trim();
  final numericQ = q.isNotEmpty && Fmt.isNumericQuery(q);
  final out = <AccountWithBalance>[];
  for (final a in all) {
    if (f.kind != null && a.kind != f.kind) continue;
    if (f.currency != null && a.currency != f.currency) continue;
    if (q.isNotEmpty) {
      // بحث ذكي: الاستعلام الرقمي يستهدف الهاتف/المبالغ؛ والنصي يمر
      // بتطبيع عربي (تجاهل التشكيل، أ/إ/آ→ا، ة→ه، ى→ي).
      final hay = numericQ
          ? '${a.name} ${a.phone} ${a.whatsapp} ${a.notes} '
                '${balances[a.id]?.abs().toStringAsFixed(0) ?? ''}'
          : '${a.name} ${a.phone} ${a.whatsapp} ${a.notes} '
                '${a.tags.join(' ')}';
      if (!Fmt.smartContains(hay, q)) continue;
    }
    out.add(AccountWithBalance(a, balances[a.id] ?? a.openingBalance));
  }
  return out;
});

/// كل الحسابات بلا فلتر — للقوائم المنسدلة.
final allAccountsProvider = FutureProvider<List<Account>>((ref) async {
  ref.watch(refreshProvider);
  return ref
      .read(repoProvider)
      .accounts()
      .timeout(const Duration(seconds: 8), onTimeout: () => []);
});

/// ملخّص لوحة التحكم.
class Summary {
  /// مستحق لنا (أرصدة موجبة) لكل عملة.
  final Map<String, double> owedToUs;

  /// مستحق علينا (أرصدة سالبة) لكل عملة.
  final Map<String, double> owedByUs;
  final Map<String, double> net;

  /// إجمالي المبيعات (نقدية + آجلة صافية من المرتجعات) لكل عملة.
  final Map<String, double> salesByCurrency;
  final double totalSales;
  final double inflow;
  final double outflow;
  final int accountsCount;
  final int txCount;

  const Summary({
    required this.owedToUs,
    required this.owedByUs,
    required this.net,
    this.salesByCurrency = const {},
    this.totalSales = 0.0,
    required this.inflow,
    required this.outflow,
    required this.accountsCount,
    required this.txCount,
  });
}

/// ملخّص مالي — الأرصدة لا تُخلط بين العملات أبدًا.
final summaryProvider = FutureProvider<Summary>((ref) async {
  ref.watch(refreshProvider);
  final repo = ref.read(repoProvider);
  List<Account> accounts = const [];
  List<Tx> txs = const [];
  Map<int, double> balances = const {};
  Set<int> posTxIds = const {};
  List<CurrencyDef> currencies = kDefaultCurrencies;
  var defCurrency = 'YER';
  ({
    bool isManagerScope,
    String deviceId,
    int? userId,
    Map<int, String> opDeviceByTxId,
  }) totalsScope = (
    isManagerScope: true,
    deviceId: '',
    userId: null,
    opDeviceByTxId: const <int, String>{},
  );
  try {
    accounts = await repo.accounts().timeout(const Duration(seconds: 6));
    balances = await repo
        .allBalances(accounts)
        .timeout(const Duration(seconds: 6));
    txs = await repo.transactions().timeout(const Duration(seconds: 6));
    posTxIds = await repo.posInvoiceTxIds().timeout(const Duration(seconds: 6));
    currencies = await repo.currencies().timeout(const Duration(seconds: 6));
    totalsScope = await repo
        .totalsScopeContext()
        .timeout(const Duration(seconds: 6));
    final st = await repo.settings().timeout(const Duration(seconds: 6));
    final dc = (st['defaultCurrency'] ?? '').trim();
    if (dc.isNotEmpty) defCurrency = dc;
  } catch (_) {}

  final curRates = <String, double>{
    for (final c in kDefaultCurrencies)
      c.code.trim().toUpperCase():
          (c.rate.isFinite && c.rate > 0) ? c.rate : 1.0,
    for (final c in currencies)
      c.code.trim().toUpperCase():
          (c.rate.isFinite && c.rate > 0) ? c.rate : 1.0,
  };

  final toUs = <String, double>{};
  final byUs = <String, double>{};
  final net = <String, double>{};
  final salesByCur = <String, double>{};

  for (final a in accounts) {
    final b = balances[a.id] ?? 0;
    net[a.currency] = (net[a.currency] ?? 0) + b;
    if (b > 0) {
      toUs[a.currency] = (toUs[a.currency] ?? 0) + b;
    } else if (b < 0) {
      byUs[a.currency] = (byUs[a.currency] ?? 0) + b.abs();
    }
  }

  var inflow = 0.0;
  var outflow = 0.0;
  var totalSales = 0.0;
  for (final t in txs) {
    if (!Repo.txBelongsToTotalsScope(
      t,
      isManagerScope: totalsScope.isManagerScope,
      deviceId: totalsScope.deviceId,
      userId: totalsScope.userId,
      opDeviceByTxId: totalsScope.opDeviceByTxId,
    )) {
      continue;
    }
    final converted = ShiftService.convertToDefaultCurrency(
      amount: t.amount,
      txCurrency: t.currency,
      txRate: t.type == OpType.transfer ? null : t.rate,
      defaultCurrencyCode: defCurrency,
      currencyRates: curRates,
    );
    final g = opGroup(t.type);
    if (g == 'inflow') inflow += converted;
    if (g == 'outflow') outflow += converted;

    if (t.docKind == 'purchase' ||
        t.docKind == 'purchase_payment' ||
        t.docKind == 'purchase_return' ||
        t.docKind == 'sale_payment') {
      continue;
    }
    final desc = t.description.trim();
    if (desc.startsWith('دفعة مقدمة من فاتورة')) continue;
    final isRet = desc.startsWith('مرتجع ') ||
        t.category == 'مرتجع مبيعات' ||
        (t.originalTxId ?? '').trim().isNotEmpty ||
        t.notes.contains('[ORIG_TX:');
    final isPosInvoice = (t.id != null && posTxIds.contains(t.id)) ||
        desc.startsWith('فاتورة نقدية مدفوعة') ||
        desc.startsWith('فاتورة مبيعات');
    final isSale = !isRet &&
        isPosInvoice &&
        (t.type == OpType.revenue ||
            (t.type == OpType.debit && t.accountKind != AccountKind.supplier));
    if (isSale) {
      salesByCur[t.currency] = (salesByCur[t.currency] ?? 0) + t.amount;
      totalSales += converted;
    } else if (isRet) {
      salesByCur[t.currency] = (salesByCur[t.currency] ?? 0) - t.amount;
      totalSales -= converted;
    }
  }
  for (final cur in salesByCur.keys.toList()) {
    salesByCur[cur] = (salesByCur[cur] ?? 0.0).clamp(0.0, double.infinity);
  }
  totalSales = totalSales.clamp(0.0, double.infinity);

  return Summary(
    owedToUs: toUs,
    owedByUs: byUs,
    net: net,
    salesByCurrency: salesByCur,
    totalSales: totalSales,
    inflow: inflow,
    outflow: outflow,
    accountsCount: accounts.length,
    txCount: txs.length,
  );
});

/// آخر العمليات.
final recentTxProvider = FutureProvider<List<Tx>>((ref) async {
  ref.watch(refreshProvider);
  final all = await ref.read(repoProvider).transactions();
  return all.take(12).toList();
});

/// العدد الفعلي لطلبات اليوم في وضع المطعم (استعلام SQLite مباشر).
final todayRestaurantOrdersCountProvider = FutureProvider<int>((ref) async {
  ref.watch(refreshProvider);
  return ref
      .read(repoProvider)
      .countTodayRestaurantOrders(DateTime.now())
      .timeout(const Duration(seconds: 6), onTimeout: () => 0);
});

/// عمليات حساب بعينه.
final accountTxProvider = FutureProvider.family<List<Tx>, int>((ref, id) async {
  ref.watch(refreshProvider);
  return ref
      .read(repoProvider)
      .transactions(accountId: id)
      .timeout(const Duration(seconds: 8), onTimeout: () => []);
});

/// أحدث تاريخ نشاط (عملية) لكل حساب — لترتيب «الأحدث نشاطاً» بدقة.
final accountLatestTxDatesProvider =
    FutureProvider<Map<int, DateTime>>((ref) async {
  ref.watch(refreshProvider);
  final repo = ref.read(repoProvider);
  final txs = await repo.transactions().timeout(
    const Duration(seconds: 8),
    onTimeout: () => [],
  );
  final map = <int, DateTime>{};
  void touch(int? id, DateTime dt) {
    if (id == null) return;
    final prev = map[id];
    if (prev == null || dt.isAfter(prev)) {
      map[id] = dt;
    }
  }

  for (final tx in txs) {
    final dt = tx.date.isAfter(tx.updatedAt) ? tx.date : tx.updatedAt;
    touch(tx.accountId, dt);
    touch(tx.fromId, dt);
    touch(tx.toId, dt);
  }
  return map;
});

/// تصنيفات الحسابات المخصصة المحفوظة + المستخدمة حالياً.
final customAccountCategoriesProvider = Provider<List<String>>((ref) {
  final st = ref.watch(settingsProvider).valueOrNull ?? const <String, String>{};
  final raw = (st['account.customCategories'] ?? '').trim();
  final out = <String>[];
  final seen = <String>{};
  void addClean(String s) {
    final c = s.trim();
    if (c.isNotEmpty && seen.add(c)) out.add(c);
  }

  if (raw.isNotEmpty) {
    try {
      final dec = jsonDecode(raw);
      if (dec is List) {
        for (final v in dec) {
          addClean('$v');
        }
      }
    } catch (_) {}
  }
  final accounts = ref.watch(allAccountsProvider).valueOrNull ?? const <Account>[];
  for (final a in accounts) {
    addClean(a.category);
  }
  return out;
});

/// عدد عمليات كل حساب.
final accountTxCountsProvider = FutureProvider<Map<int, int>>((ref) async {
  ref.watch(refreshProvider);
  final repo = ref.read(repoProvider);
  final txs = await repo.transactions().timeout(
    const Duration(seconds: 8),
    onTimeout: () => [],
  );
  final map = <int, int>{};
  for (final tx in txs) {
    if (tx.accountId != null) {
      map[tx.accountId!] = (map[tx.accountId!] ?? 0) + 1;
    }
  }
  return map;
});

/// تنبيهات: تجاوز الحد الائتماني.
final alertsProvider = FutureProvider<List<AccountWithBalance>>((ref) async {
  ref.watch(refreshProvider);
  final repo = ref.read(repoProvider);
  final accounts = await repo.accounts();
  final balances = await repo.allBalances(accounts);
  return accounts
      .map((a) => AccountWithBalance(a, balances[a.id] ?? 0))
      .where((x) => x.overLimit)
      .toList();
});

/// الإشعارات الداخلية (الأحدث أولًا).
final notificationsProvider = FutureProvider<List<Map<String, Object?>>>((
  ref,
) async {
  ref.watch(refreshProvider);
  return ref
      .read(repoProvider)
      .notifications()
      .timeout(const Duration(seconds: 8), onTimeout: () => const []);
});

/// عدد الإشعارات غير المقروءة (للشارة في الشريط العلوي).
final unreadCountProvider = FutureProvider<int>((ref) async {
  ref.watch(refreshProvider);
  return ref
      .read(repoProvider)
      .unreadNotifications()
      .timeout(const Duration(seconds: 8), onTimeout: () => 0);
});

/// التعارضات المعلّقة للأصناف والباركود (أوفلاين) لعرض تنبيه Banner واضح.
final pendingItemConflictsProvider =
    FutureProvider<List<OfflineItemConflict>>((ref) async {
  ref.watch(refreshProvider);
  return ref.read(repoProvider).pendingItemConflicts();
});

/// عدد رسائل الدردشة غير المقروءة (شارة أيقونة الدردشة) —
/// المكان الرسمي الوحيد لعدّ رسائل الدردشة (لا تدخل جدول الإشعارات).
final unreadChatProvider = FutureProvider<int>((ref) async {
  ref.watch(refreshProvider);
  return ref
      .read(repoProvider)
      .unreadChatMessages()
      .timeout(const Duration(seconds: 8), onTimeout: () => 0);
});

/// سجل النشاط.
final activityProvider = FutureProvider<List<Map<String, Object?>>>((
  ref,
) async {
  ref.watch(refreshProvider);
  return ref
      .read(repoProvider)
      .recentActivity()
      .timeout(const Duration(seconds: 8), onTimeout: () => const []);
});

// ==================== تصفية العمليات ====================

/// معايير تصفية شاشة العمليات — مطابقة لأشرطة الأدوات في نسخة الويب.
class TxFilter {
  final String query;
  final OpType? type;
  final int? accountId;
  final String? currency;
  final DateTime? from;
  final DateTime? to;
  final TxSort sort;

  const TxFilter({
    this.query = '',
    this.type,
    this.accountId,
    this.currency,
    this.from,
    this.to,
    this.sort = TxSort.newest,
  });

  TxFilter copyWith({
    String? query,
    OpType? type,
    int? accountId,
    String? currency,
    DateTime? from,
    DateTime? to,
    TxSort? sort,
    bool clearType = false,
    bool clearAccount = false,
    bool clearCurrency = false,
    bool clearFrom = false,
    bool clearTo = false,
  }) => TxFilter(
    query: query ?? this.query,
    type: clearType ? null : (type ?? this.type),
    accountId: clearAccount ? null : (accountId ?? this.accountId),
    currency: clearCurrency ? null : (currency ?? this.currency),
    from: clearFrom ? null : (from ?? this.from),
    to: clearTo ? null : (to ?? this.to),
    sort: sort ?? this.sort,
  );

  /// هل هناك أي مرشّح فعّال غير الترتيب؟
  bool get isActive =>
      query.isNotEmpty ||
      type != null ||
      accountId != null ||
      currency != null ||
      from != null ||
      to != null;
}

enum TxSort {
  newest('الأحدث أولاً'),
  amount('الأكبر مبلغًا'),
  account('بالحساب');

  const TxSort(this.label);
  final String label;
}

/// فلتر الفترة الزمنية لبطاقتي (وارد / صادر) في شاشة العمليات.
enum TxTotalsPeriod {
  daily('يومي'),
  weekly('أسبوعي'),
  monthly('شهري'),
  yearly('سنوي'),
  all('الكل');

  const TxTotalsPeriod(this.label);
  final String label;

  /// بداية الفترة الزمنية مقارنةً باللحظة الحالية (أو [reference]).
  DateTime? startOf([DateTime? reference]) {
    final now = reference ?? DateTime.now();
    final todayStart = DateTime(now.year, now.month, now.day);
    return switch (this) {
      TxTotalsPeriod.daily => todayStart,
      TxTotalsPeriod.weekly => todayStart.subtract(const Duration(days: 6)),
      TxTotalsPeriod.monthly => DateTime(now.year, now.month, 1),
      TxTotalsPeriod.yearly => DateTime(now.year, 1, 1),
      TxTotalsPeriod.all => null,
    };
  }
}

final txTotalsPeriodProvider = StateProvider<TxTotalsPeriod>(
  (ref) => TxTotalsPeriod.daily,
);

final txFilterProvider = StateProvider<TxFilter>((ref) => const TxFilter());

/// سياق نطاق عرض الإجماليات (المدير يرى المنشأة كاملة؛ العضو يرى إجمالي عمليات جهازه فقط).
final totalsScopeContextProvider = FutureProvider<
    ({
      bool isManagerScope,
      String deviceId,
      int? userId,
      Map<int, String> opDeviceByTxId,
    })>((ref) async {
  ref.watch(refreshProvider);
  return ref.read(repoProvider).totalsScopeContext();
});

/// نتيجة شاشة العمليات: العمليات المصفّاة + خريطة أسماء الحسابات + الإجماليات.
class TxPage {
  final List<Tx> items;
  final Map<int, Account> accounts;
  final Map<String, double> inflowByCurrency;
  final Map<String, double> outflowByCurrency;
  final Map<String, double> salesByCurrency;
  final Map<int, String> itemsSummaryByTxId;
  final Map<int, String> executorByTxId;
  final bool isDeviceScopedTotals;

  const TxPage({
    required this.items,
    required this.accounts,
    required this.inflowByCurrency,
    required this.outflowByCurrency,
    this.salesByCurrency = const {},
    this.itemsSummaryByTxId = const {},
    this.executorByTxId = const {},
    this.isDeviceScopedTotals = false,
  });
}

final txPageProvider = FutureProvider<TxPage>((ref) async {
  ref.watch(refreshProvider);
  final f = ref.watch(txFilterProvider);
  final period = ref.watch(txTotalsPeriodProvider);
  final repo = ref.watch(repoProvider);

  final initialBatch = await Future.wait<Object>([
    repo.transactions(
      accountId: f.accountId,
      from: f.from,
      to: f.to,
      type: f.type,
    ),
    repo.accounts(includeArchived: true),
    repo.posInvoiceTxIds(),
    repo.totalsScopeContext(),
  ]);
  final all = initialBatch[0] as List<Tx>;
  final accs = initialBatch[1] as List<Account>;
  final posTxIds = initialBatch[2] as Set<int>;
  final totalsScope = initialBatch[3] as ({
    bool isManagerScope,
    String deviceId,
    int? userId,
    Map<int, String> opDeviceByTxId,
  });
  final byId = {for (final a in accs) a.id!: a};

  final q = f.query.trim();
  final numericQ = q.isNotEmpty && Fmt.isNumericQuery(q);
  var list = all.where((t) {
    if (f.currency != null && t.currency != f.currency) return false;
    if (q.isEmpty) return true;
    final accName = t.type == OpType.transfer
        ? 'تحويل'
        : (byId[t.accountId]?.name ?? '');
    // الاستعلام الرقمي يبحث في المرجع والمبلغ والاسم والملاحظات أيضاً؛ النصي بتطبيع عربي.
    final hay = numericQ
        ? '${t.reference} ${t.amount.toStringAsFixed(0)} ${t.description} $accName ${t.notes}'
        : '${t.description} ${t.reference} $accName ${t.notes}';
    return Fmt.smartContains(hay, q);
  }).toList();

  switch (f.sort) {
    case TxSort.amount:
      list.sort((a, b) => b.amount.compareTo(a.amount));
    case TxSort.account:
      list.sort(
        (a, b) => (byId[a.accountId]?.name ?? '').compareTo(
          byId[b.accountId]?.name ?? '',
        ),
      );
    case TxSort.newest:
      list.sort((a, b) => b.date.compareTo(a.date));
  }

  // إجماليات الداخل والخارج وإجمالي المبيعات لكل عملة حسب الفترة المختارة (افتراضياً: اليوم من 00:00).
  final periodStart = period.startOf();
  final inflow = <String, double>{};
  final outflow = <String, double>{};
  final sales = <String, double>{};

  // تهيئة العملات الموجودة في القائمة لضمان بقاء بطاقتي (وارد / صادر) ظاهرتين وقابلتين للنقر حتى لو كانت حركة اليوم 0.
  for (final t in list) {
    inflow.putIfAbsent(t.currency, () => 0.0);
    outflow.putIfAbsent(t.currency, () => 0.0);
  }
  if (inflow.isEmpty && list.isNotEmpty) {
    final c = list.first.currency;
    inflow[c] = 0.0;
    outflow[c] = 0.0;
  }

  for (final t in list) {
    if (!Repo.txBelongsToTotalsScope(
      t,
      isManagerScope: totalsScope.isManagerScope,
      deviceId: totalsScope.deviceId,
      userId: totalsScope.userId,
      opDeviceByTxId: totalsScope.opDeviceByTxId,
    )) {
      continue;
    }
    final inPeriod = periodStart == null || !t.date.isBefore(periodStart);
    if (!inPeriod) continue;
    final g = opGroup(t.type);
    if (g == 'inflow') {
      inflow[t.currency] = (inflow[t.currency] ?? 0) + t.amount;
    } else if (g == 'outflow') {
      outflow[t.currency] = (outflow[t.currency] ?? 0) + t.amount;
    }
    if (t.docKind == 'purchase' ||
        t.docKind == 'purchase_payment' ||
        t.docKind == 'sale_payment') {
      continue;
    }
    final desc = t.description.trim();
    if (desc.startsWith('دفعة مقدمة من فاتورة')) continue;
    final isRet = desc.startsWith('مرتجع ') ||
        t.category == 'مرتجع مبيعات' ||
        (t.originalTxId ?? '').trim().isNotEmpty ||
        t.notes.contains('[ORIG_TX:');
    final isPosInvoice = (t.id != null && posTxIds.contains(t.id)) ||
        desc.startsWith('فاتورة نقدية مدفوعة') ||
        desc.startsWith('فاتورة مبيعات');
    final isSale = !isRet &&
        isPosInvoice &&
        (t.type == OpType.revenue ||
            (t.type == OpType.debit && t.accountKind != AccountKind.supplier));
    if (isSale) {
      sales[t.currency] = (sales[t.currency] ?? 0) + t.amount;
    } else if (isRet) {
      sales[t.currency] = (sales[t.currency] ?? 0) - t.amount;
    }
  }
  for (final cur in sales.keys.toList()) {
    sales[cur] = (sales[cur] ?? 0.0).clamp(0.0, double.infinity);
  }

  final txIds = list.map((t) => t.id).whereType<int>().toList();
  final metaBatch = await Future.wait<Map<int, String>>([
    repo.batchTxItemsSummary(txIds),
    repo.batchTxExecutors(list),
  ]);
  final itemsSummaries = metaBatch[0];
  final executors = metaBatch[1];

  return TxPage(
    items: list,
    accounts: byId,
    inflowByCurrency: inflow,
    outflowByCurrency: outflow,
    salesByCurrency: sales,
    itemsSummaryByTxId: itemsSummaries,
    executorByTxId: executors,
    isDeviceScopedTotals: !totalsScope.isManagerScope,
  );
});

// ==================== السندات ====================

class VoucherFilter {
  final String query;
  final VoucherKind? kind;
  final String? status;
  const VoucherFilter({this.query = '', this.kind, this.status});

  VoucherFilter copyWith({
    String? query,
    VoucherKind? kind,
    String? status,
    bool clearKind = false,
    bool clearStatus = false,
  }) => VoucherFilter(
    query: query ?? this.query,
    kind: clearKind ? null : (kind ?? this.kind),
    status: clearStatus ? null : (status ?? this.status),
  );
}

final voucherFilterProvider = StateProvider<VoucherFilter>(
  (ref) => const VoucherFilter(),
);

final vouchersProvider = FutureProvider<List<Voucher>>((ref) async {
  ref.watch(refreshProvider);
  final f = ref.watch(voucherFilterProvider);
  final repo = ref.watch(repoProvider);
  final list = await repo.vouchers(kind: f.kind, status: f.status);
  final accs = await repo.accounts(includeArchived: true);
  final byId = {for (final a in accs) a.id!: a};
  final q = f.query.trim().toLowerCase();
  if (q.isEmpty) return list;
  return list.where((v) {
    final name = byId[v.accountId]?.name ?? '';
    return '${v.number} $name ${v.statement}'.toLowerCase().contains(q);
  }).toList();
});

// ==================== المستخدمون ====================

final usersProvider = FutureProvider<List<AppUser>>((ref) async {
  ref.watch(refreshProvider);
  return ref
      .watch(repoProvider)
      .users()
      .timeout(const Duration(seconds: 8), onTimeout: () => []);
});

final currentUserProvider = FutureProvider<AppUser?>((ref) async {
  ref.watch(refreshProvider);
  return ref
      .watch(repoProvider)
      .currentUser()
      .timeout(const Duration(seconds: 8), onTimeout: () => null);
});

// ==================== التقارير ====================

/// نطاق التقرير: الفترة والعملة والحساب.
class ReportScope {
  final DateTime from;
  final DateTime to;
  final String? currency;
  final int? accountId;
  final String? cashier;

  const ReportScope({
    required this.from,
    required this.to,
    this.currency,
    this.accountId,
    this.cashier,
  });

  ReportScope copyWith({
    DateTime? from,
    DateTime? to,
    String? currency,
    int? accountId,
    String? cashier,
    bool clearCurrency = false,
    bool clearAccount = false,
    bool clearCashier = false,
  }) => ReportScope(
    from: from ?? this.from,
    to: to ?? this.to,
    currency: clearCurrency ? null : (currency ?? this.currency),
    accountId: clearAccount ? null : (accountId ?? this.accountId),
    cashier: clearCashier ? null : (cashier ?? this.cashier),
  );
}

final reportScopeProvider = StateProvider<ReportScope>((ref) {
  final now = DateTime.now();
  return ReportScope(
    from: DateTime(now.year, now.month, 1),
    to: DateTime(now.year, now.month, now.day, 23, 59, 59),
  );
});

/// بيانات التقرير الخام: العمليات المصفّاة + الحسابات + أرصدتها ضمن النطاق.
class ReportData {
  final List<Tx> txs;
  final List<Account> accounts;
  final Map<int, double> balances;
  final Map<int, int> txCount;
  final Map<String, String> deviceNames;
  final Map<int, String> userNames;
  final List<Item> items;
  final Map<String, double> inventoryStats;
  final Map<String, dynamic> salesSummary;
  final bool isManagerScope;
  final String ownDeviceId;
  final Map<int, String> opDeviceByTxId;

  const ReportData({
    required this.txs,
    required this.accounts,
    required this.balances,
    required this.txCount,
    this.deviceNames = const {},
    this.userNames = const {},
    this.items = const [],
    this.inventoryStats = const {},
    this.salesSummary = const {},
    this.isManagerScope = true,
    this.ownDeviceId = '',
    this.opDeviceByTxId = const {},
  });
}

final reportDataProvider = FutureProvider<ReportData>((ref) async {
  ref.watch(refreshProvider);
  final s = ref.watch(reportScopeProvider);
  final repo = ref.watch(repoProvider);

  var isManagerScope = true;
  var scopeDeviceId = '';
  int? scopeUserId;
  var opDevByTxId = const <int, String>{};
  try {
    final scopeCtx = await repo.totalsScopeContext();
    isManagerScope = scopeCtx.isManagerScope;
    scopeDeviceId = scopeCtx.deviceId;
    scopeUserId = scopeCtx.userId;
    opDevByTxId = scopeCtx.opDeviceByTxId;
  } catch (_) {}

  var txs = (await repo.transactions(
    from: s.from,
    to: s.to,
    accountId: s.accountId,
  )).where((t) => s.currency == null || t.currency == s.currency).toList();

  // عزل العمليات حسب صلاحيات العضو: غير المدير يرى حركاته/جهازه فقط.
  if (!isManagerScope) {
    txs = txs
        .where(
          (t) => Repo.txBelongsToTotalsScope(
            t,
            isManagerScope: false,
            deviceId: scopeDeviceId,
            userId: scopeUserId,
            opDeviceByTxId: opDevByTxId,
          ),
        )
        .toList();
  }

  if (s.cashier != null && s.cashier!.isNotEmpty) {
    txs = txs.where((t) {
      final name = t.cashierName.trim();
      final uid = t.createdByUserId?.toString() ?? '';
      return name == s.cashier || uid == s.cashier;
    }).toList();
  }

  final accounts = await repo.accounts(includeArchived: true);

  // الرصيد ضمن النطاق = الافتتاحي + أثر عمليات النطاق فقط،
  // تمامًا كما يفعل accountBalance(a, d.txs) في نسخة الويب.
  final balances = <int, double>{};
  final counts = <int, int>{};
  for (final a in accounts) {
    var bal = a.openingBalance;
    var n = 0;
    for (final t in txs) {
      final e = t.effectOn(a.id!);
      if (e != null) {
        bal += e;
        n++;
      }
    }
    balances[a.id!] = bal;
    counts[a.id!] = n;
  }

  final deviceNames = <String, String>{};
  final userNames = <int, String>{};
  List<Item> items = const [];
  Map<String, double> invStats = const {};
  Map<String, dynamic> salesSummary = const {};

  try {
    final db = await repo.database;
    final devRows = await db.query('devices', columns: ['id', 'name']);
    for (final r in devRows) {
      final id = '${r['id'] ?? ''}'.trim();
      final name = '${r['name'] ?? ''}'.trim();
      if (id.isNotEmpty && name.isNotEmpty) {
        deviceNames[id] = name;
      }
    }
  } catch (_) {}

  try {
    final users = await repo.users();
    for (final u in users) {
      if (u.id != null && u.name.trim().isNotEmpty) {
        userNames[u.id!] = u.name.trim();
      }
    }
  } catch (_) {}

  try {
    items = await repo.items();
    invStats = await repo.inventorySummary();
  } catch (_) {}

  try {
    salesSummary = await repo.posSalesSummary(
      from: s.from,
      to: s.to,
      currency: s.currency,
    );
  } catch (_) {}

  return ReportData(
    txs: txs,
    accounts: accounts,
    balances: balances,
    txCount: counts,
    deviceNames: deviceNames,
    userNames: userNames,
    items: items,
    inventoryStats: invStats,
    salesSummary: salesSummary,
    isManagerScope: isManagerScope,
    ownDeviceId: scopeDeviceId,
    opDeviceByTxId: opDevByTxId,
  );
});

// ==================== سلة المهملات ====================

final trashProvider = FutureProvider<List<Map<String, Object?>>>((ref) async {
  ref.watch(refreshProvider);
  return ref
      .watch(repoProvider)
      .trash()
      .timeout(const Duration(seconds: 8), onTimeout: () => []);
});

final countsProvider = FutureProvider<Map<String, int>>((ref) async {
  ref.watch(refreshProvider);
  return ref
      .watch(repoProvider)
      .counts()
      .timeout(const Duration(seconds: 8), onTimeout: () => <String, int>{});
});

// ==================== الدردشة ====================

final conversationsProvider = FutureProvider<List<Map<String, Object?>>>((
  ref,
) async {
  ref.watch(refreshProvider);
  return ref
      .watch(repoProvider)
      .conversations()
      .timeout(
        const Duration(seconds: 8),
        onTimeout: () => <Map<String, Object?>>[],
      );
});

final messagesProvider = FutureProvider.family<List<ChatMessage>, int>((
  ref,
  convId,
) async {
  ref.watch(refreshProvider);
  return ref
      .watch(repoProvider)
      .messages(convId)
      .timeout(const Duration(seconds: 8), onTimeout: () => const []);
});

// ==================== الأصناف والمخزون ====================

/// (2026-09-22) أقسام المتجر (المستوى الأول: قسم ← فئة ← صنف).
final sectionsProvider = FutureProvider<List<Section>>((ref) async {
  ref.watch(refreshProvider);
  return ref
      .read(repoProvider)
      .sections()
      .timeout(const Duration(seconds: 8), onTimeout: () => []);
});

/// فئات الأصناف التي تظهر أولًا في شاشة المخزون.
final itemCategoriesProvider = FutureProvider<List<ItemCategory>>((ref) async {
  ref.watch(refreshProvider);
  return ref
      .read(repoProvider)
      .itemCategories()
      .timeout(const Duration(seconds: 8), onTimeout: () => []);
});

/// (2026-09-22) شجرة الفئات: الفئات الرئيسية وفي كل واحدة أبناؤها
/// المباشرون — قراءة واحدة تُجمَّع محلياً (بلا استعلام لكل فئة).
final itemCategoryTreeProvider = FutureProvider<List<ItemCategory>>((ref) async {
  ref.watch(refreshProvider);
  return ref
      .read(repoProvider)
      .itemCategoryTree()
      .timeout(const Duration(seconds: 8), onTimeout: () => []);
});

/// نص البحث في شاشة إدارة المنتجات (معزول عن نقطة البيع).
final itemQueryProvider = StateProvider<String>((ref) => '');

/// كل الأصناف غير المصفّاة (تُستخدم في نقطة البيع وقائمة النواقص).
final itemsProvider = FutureProvider<List<Item>>((ref) async {
  ref.watch(refreshProvider);
  return ref
      .read(repoProvider)
      .items()
      .timeout(const Duration(seconds: 8), onTimeout: () => []);
});

/// الأصناف المطابقة لبحث شاشة إدارة المنتجات فقط.
final inventoryItemsProvider = FutureProvider<List<Item>>((ref) async {
  ref.watch(refreshProvider);
  final all = await ref.watch(itemsProvider.future);
  final q = ref.watch(itemQueryProvider).trim();
  if (q.isEmpty) return all;
  return ref
      .read(repoProvider)
      .items(q: q)
      .timeout(const Duration(seconds: 8), onTimeout: () => const []);
});

/// ملخّص المخزون: التكلفة والقيمة والأرباح.
final inventorySummaryProvider = FutureProvider<Map<String, double>>((
  ref,
) async {
  ref.watch(refreshProvider);
  return ref.read(repoProvider).inventorySummary();
});

/// حركات صنف بعينه.
final stockMovesProvider = FutureProvider.family<List<StockMove>, int>((
  ref,
  itemId,
) async {
  ref.watch(refreshProvider);
  return ref
      .read(repoProvider)
      .stockMoves(itemId: itemId)
      .timeout(const Duration(seconds: 8), onTimeout: () => const []);
});

/// سجل حركات صنف كامل (للعرض في صفحة «تتبع حركات الصنف»):
/// حركات مرتبة من الأقدم إلى الأحدث مع الرصيد التراكمي واسم الجهاز.
final stockMoveHistoryProvider =
    FutureProvider.family<List<StockHistoryEntry>, int>((
  ref,
  itemId,
) async {
  ref.watch(refreshProvider);
  return ref
      .read(repoProvider)
      .stockMoveHistory(itemId)
      .timeout(const Duration(seconds: 15));
});

/// قائمة الأجهزة المرتبطة (تحتاج صلاحية manage_users).
final devicesProvider = FutureProvider<List<Map<String, Object?>>>((ref) async {
  ref.watch(refreshProvider);
  return ref
      .read(repoProvider)
      .devices()
      .timeout(const Duration(seconds: 8), onTimeout: () => []);
});

/// وضع المساحة الحالي: standalone/host/member.
final workspaceModeProvider = FutureProvider<String>((ref) async {
  ref.watch(refreshProvider);
  return ref
      .read(repoProvider)
      .workspaceMode()
      .timeout(const Duration(seconds: 8), onTimeout: () => 'standalone');
});

/// هل هذا الجهاز هو مالك المساحة (المدير).
/// (إصلاح أندرويد 7) انتهاء المهلة كان يعيد false فتختفي «إدارة المجموعة»
/// من واجهة المالك على الأجهزة البطيئة — الآن نسقط على آخر وضع معروف
/// (workspaceMode=host يعني هذا الجهاز مدير) بدل الإخفاء الخاطئ.
final isOwnerProvider = FutureProvider<bool>((ref) async {
  ref.watch(refreshProvider);
  final repo = ref.read(repoProvider);
  try {
    return await repo.isWorkspaceOwner();
  } catch (_) {
    try {
      return (await repo.workspaceMode()) == 'host';
    } catch (_) {
      return false;
    }
  }
});

/// هل يحق للمستخدم/الجهاز الحالي إدارة أعضاء المجموعة؟ (المدير العام أو الوكيل).
final canManageGroupProvider = FutureProvider<bool>((ref) async {
  ref.watch(refreshProvider);
  final repo = ref.read(repoProvider);
  try {
    return await repo.canManageGroup();
  } catch (_) {
    return false;
  }
});

/// قائمة معرفات الأجهزة الأخرى المسجلة لنفس حساب المدير كمالك شريك.
final coOwnerDeviceIdsProvider = FutureProvider<Set<String>>((ref) async {
  ref.watch(refreshProvider);
  final repo = ref.read(repoProvider);
  try {
    return await repo
        .coOwnerDeviceIds()
        .timeout(const Duration(seconds: 6), onTimeout: () => const <String>{});
  } catch (_) {
    return const <String>{};
  }
});

/// (3.70.0 — التجديد البصري) هل يوجد حساب Google موثق (جدول google_auth)؟
/// بوابة أمان: ربط الأعضاء/رموز الدعوة وعرض «إدارة المجموعة» في الدرج.
final googleLinkedProvider = FutureProvider<bool>((ref) async {
  ref.watch(refreshProvider);
  try {
    final repo = ref.read(repoProvider);
    final st = await repo.settings();
    final email = ((st['account.email']) ?? (st['email']) ?? '').trim();
    final isLocalIndividual = isLocalStandaloneAccountType(st['account.type']) &&
        (st['cloudWorkspaceProvisioned'] ?? '') != '1' &&
        email.isEmpty;
    if (isLocalIndividual) return false;
    if (email.isNotEmpty && email.contains('@')) return true;
    final db = await repo.database;
    final r = await db.query('google_auth', where: 'id = 1', limit: 1);
    return r.isNotEmpty && '${r.first['google_id'] ?? ''}'.trim().isNotEmpty;
  } catch (_) {
    return false;
  }
});

/// (3.70.0 — التجديد البصري) صورة أفاتار الدرج.
/// الأولوية: صورة مختارة محلياً (account.photoPath) ← photo_url المخزن في
/// google_auth (رابط شبكة أو مسار محلي بعد اختيار صورة) ← لا صورة (أيقونة).
final drawerPhotoProvider = FutureProvider<String?>((ref) async {
  ref.watch(refreshProvider);
  try {
    final repo = ref.read(repoProvider);
    final st = await repo.settings();
    // (2026-09-22) أيقونة المؤسسة أولاً: يضعها المدير وتصل الأعضاء
    // متزامنة (org.icon.b64) — تُفك لملف محلي ببصمة محتوى ليعرضها الدرج والترويسة فوراً.
    final b64 = (st['org.icon.b64'] ?? '').trim();
    if (b64.isNotEmpty) {
      final path = await MediaPaths.materializeThumbBase64(
        b64,
        prefix: 'org_icon',
        returnAbsolute: true,
      );
      if (path.isNotEmpty) return path;
    }
    final local = (st['account.photoPath'] ?? '').trim();
    if (local.isNotEmpty) return local;
    final isLocalIndividual = isLocalStandaloneAccountType(st['account.type']) &&
        (st['cloudWorkspaceProvisioned'] ?? '') != '1' &&
        ((st['account.email'] ?? st['email'] ?? '').trim().isEmpty);
    if (isLocalIndividual) return null;
    final db = await repo.database;
    final r = await db.query('google_auth', where: 'id = 1', limit: 1);
    if (r.isEmpty) return null;
    final p = '${r.first['photo_url'] ?? ''}'.trim();
    return p.isEmpty ? null : p;
  } catch (_) {
    return null;
  }
});

/// (صمام أمان) هل يحق لهذا الجهاز استرجاع الإدارة بعد تسليم متعثر؟
/// متاح للمدير السابق فقط خلال 24 ساعة من التسليم.
final reclaimOwnershipProvider = FutureProvider<bool>((ref) async {
  ref.watch(refreshProvider);
  return ref
      .read(repoProvider)
      .reclaimOwnershipAvailable()
      .timeout(const Duration(seconds: 8), onTimeout: () => false);
});

/// (استرداد طارئ) هل هذا الجهاز هو منشئ المساحة المسجل سحابياً وليس
/// المالك الحالي؟ — يُظهر خيار «استرداد ملكية مساحة العمل».
final creatorRecoveryProvider = FutureProvider<bool>((ref) async {
  ref.watch(refreshProvider);
  return ref
      .read(repoProvider)
      .creatorRecoveryAvailable()
      .timeout(const Duration(seconds: 12), onTimeout: () => false);
});

/// (استرداد طارئ) اسم المدير السابق إن كان يمكن إرجاع الإدارة إليه من
/// هذا الجهاز (نحن المالك الحالي بعد تسليم سابق) — null يخفي الخيار.
final handbackTargetProvider = FutureProvider<String?>((ref) async {
  ref.watch(refreshProvider);
  try {
    final repo = ref.read(repoProvider);
    if (!await repo.isWorkspaceOwner()) return null;
    if (await repo.workspaceMode() == 'standalone') return null;
    final db = await repo.database;
    // المدير السابق المعروف من آخر نقل ملكية وصلنا.
    final mem = await db.query(
      'sync_meta',
      where: "key = 'prevOwnerDeviceId'",
      limit: 1,
    );
    String prev = mem.isNotEmpty ? '${mem.first['value']}' : '';
    if (prev.isEmpty) {
      final ops = await db.query(
        'operations',
        where: "entity_id = 'ownershipTransfer'",
        orderBy: 'timestamp DESC',
        limit: 5,
      );
      for (final o in ops) {
        try {
          final v = jsonDecode(
            '${(jsonDecode('${o['payload']}') as Map)['value']}',
          );
          final cand = '${v['previous_owner_device_id'] ?? ''}';
          if (cand.isNotEmpty) {
            prev = cand;
            break;
          }
        } catch (_) {}
      }
    }
    if (prev.isEmpty) return null;
    final rows = await db.query(
      'devices',
      where: 'id = ?',
      whereArgs: [prev],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    // لا نعرض الخيار إن كان «السابق» هو جهازنا نفسه.
    try {
      if (prev == repo.requireDeviceId) return null;
    } catch (_) {}
    final name = '${rows.first['name'] ?? ''}'.trim();
    return name.isEmpty ? 'المدير السابق' : name;
  } catch (_) {
    return null;
  }
});

/// دور المستخدم/الجهاز الحالي (للعرض في الشارة أعلى الشاشة).
final deviceRoleProvider = FutureProvider<AppUser?>((ref) async {
  ref.watch(refreshProvider);
  return ref.watch(currentUserProvider.future);
});

/// يُستخدم من الواجهة لاختبار صلاحية معيّنة (لإخفاء/تعطيل الأزرار).
final canProvider = FutureProvider.family<bool, String>((ref, perm) async {
  ref.watch(refreshProvider);
  final user = await ref.watch(currentUserProvider.future);
  if (user == null || !user.active) return false;
  return user.can(perm);
});

/// الصلاحيات الفعالة الشاملة للمستخدم الحالي بالجلسة
final effectivePermissionsProvider =
    FutureProvider<EffectivePermissions>((ref) async {
  ref.watch(refreshProvider);
  ref.watch(currentUserProvider);
  return ref.watch(repoProvider).effectivePermissions();
});

/// حالة وضع الزيارة المؤقت (معاينة بدون إغلاق وردية المشغّل أو السماح بالتعديل).
final isVisitModeProvider = Provider<bool>((ref) {
  ref.watch(refreshProvider);
  return ref.read(repoProvider).isVisitMode;
});

/// بيانات المستخدم الزائر في وضع المعاينة (إن كان نشطاً).
final visitModeUserProvider = Provider<AppUser?>((ref) {
  ref.watch(refreshProvider);
  return ref.read(repoProvider).visitUser;
});

/// المشغّل الفعلي صاحب الوردية المفتوحة على هذا الجهاز (يتجاوز هوية الزائر).
final activeShiftOperatorProvider = FutureProvider<AppUser?>((ref) async {
  ref.watch(refreshProvider);
  return ref.watch(repoProvider).activeShiftOperatorUser();
});

/// قائمة المستخدمين المخصصين أو المتاحين للجهاز الحالي.
final deviceUsersProvider = FutureProvider<List<AppUser>>((ref) async {
  ref.watch(refreshProvider);
  return ref.watch(repoProvider).usersForDevice();
});

/// الوردية المفتوحة الحالية للمشغّل النشط على هذا الجهاز.
final activeShiftProvider = FutureProvider<WorkShift?>((ref) async {
  ref.watch(refreshProvider);
  final repo = ref.read(repoProvider);
  final db = await repo.database;
  final op = await repo.activeShiftOperatorUser();
  return ShiftService.getOpenShift(
    db,
    workspaceId: repo.requireWorkspaceId,
    deviceId: repo.deviceId ?? '',
    userId: op?.id,
  );
});

/// سجل الورديات الأخيرة في المنشأة.
final shiftsHistoryProvider = FutureProvider<List<WorkShift>>((ref) async {
  ref.watch(refreshProvider);
  final repo = ref.read(repoProvider);
  return ShiftService.listShifts(repo, limit: 80);
});

/// إعدادات إشعار المبيعات اليومية ونهاية الدوام.
final dailyNotifyConfigProvider = FutureProvider<DailyNotifyConfig>((ref) async {
  ref.watch(refreshProvider);
  return DailyHarvestService.loadConfig(ref.read(repoProvider));
});

// ---------- شاشة العمليات المتزامنة ----------

/// صف واحد من شاشة العمليات: صف الطابور مع العملية المرتبطة به.
class SyncOpRow {
  final int queueId;
  final String status; // pending | syncing | synced | failed
  final String target; // cloud | lan
  final int attempts;
  final String lastError;
  final String entityType;
  final String opType;
  final String entityId;
  final String updatedAt;
  final String deviceId;

  /// عدد الأجهزة التي استلمت العملية فعلاً.
  final int deliveredCount;

  /// إجمالي الأجهزة المقترنة المطلوب التسليم إليها.
  final int totalPeers;

  /// موجز مقروء من حمولة العملية (البيان/المبلغ/الاسم...).
  final String summary;

  const SyncOpRow({
    required this.queueId,
    required this.status,
    required this.target,
    required this.attempts,
    required this.lastError,
    required this.entityType,
    required this.opType,
    required this.entityId,
    required this.updatedAt,
    required this.deviceId,
    this.deliveredCount = 0,
    this.totalPeers = 0,
    this.summary = '',
  });

  /// هل وصلت لكل الأجهزة؟ (تظهر ✅ بدل العداد)
  bool get deliveredToAll => totalPeers > 0 && deliveredCount >= totalPeers;
}

/// يستخرج موجزاً مقروءاً من حمولة عملية المزامنة (لعرضه في القائمة).
String syncOpSummary(String payloadJson) {
  try {
    final m = jsonDecode(payloadJson);
    if (m is! Map) return '';
    final parts = <String>[];
    final desc = (m['description'] ?? m['name'] ?? '').toString().trim();
    if (desc.isNotEmpty) parts.add(desc);
    final amount = m['amount'];
    if (amount is num && amount > 0) {
      final cur = (m['currency'] ?? '').toString();
      parts.add('${Fmt.money(amount.toDouble())} $cur'.trim());
    }
    final qty = m['quantity'];
    if (qty is num && desc.isEmpty) parts.add('الكمية: $qty');
    return parts.join(' — ');
  } catch (_) {
    return '';
  }
}

/// كل صفوف المزامنة النشطة (غير المكتملة) منضمةً إلى نوع العملية.
final syncOpsProvider = FutureProvider<List<SyncOpRow>>((ref) async {
  ref.watch(refreshProvider);
  final repo = ref.read(repoProvider);
  final db = await repo.database;
  final q = SyncQueueOps(db);
  final rows = await q.activeRows(limit: 300);
  final opIds = rows
      .map((r) => r['operation_id'] as String?)
      .whereType<String>()
      .toSet()
      .toList();
  final ops = <String, Map<String, Object?>>{};
  final deliveries = <String, int>{};
  if (opIds.isNotEmpty) {
    final placeholders = List.filled(opIds.length, '?').join(',');
    final opRows = await db.rawQuery(
      'SELECT id, entity_type, op_type, entity_id, device_id, payload '
      'FROM operations WHERE id IN ($placeholders)',
      opIds,
    );
    for (final o in opRows) {
      ops[o['id'] as String] = o;
    }
    // (دفعة 58) لا op_deliveries بعد الآن: العملية المدفوعة للسحابة
    // (synced=1) تُعد واصلة لكل الأقران — SSE يسلّمها لحظياً.
    final dRows = await db.rawQuery(
      'SELECT id, synced FROM operations WHERE id IN ($placeholders)',
      opIds,
    );
    for (final d in dRows) {
      deliveries[d['id'] as String] = ((d['synced'] as int?) ?? 0) == 1
          ? 1 << 20
          : 0;
    }
  }
  // إجمالي الأقران المقترنين (المطلوب الوصول إليهم).
  final ourId = (await repo.settings())['sync.deviceId'] ?? '';
  final peersR = await db.rawQuery(
    "SELECT COUNT(*) c FROM devices WHERE is_paired = 1 "
    "AND COALESCE(revoked_at,'') = '' AND COALESCE(expelled_at,'') = '' "
    "AND id <> ?",
    [ourId],
  );
  final totalPeers = (peersR.first['c'] as int?) ?? 0;
  return rows.map((r) {
    final opId = r['operation_id'] as String? ?? '';
    final o = ops[opId];
    return SyncOpRow(
      queueId: r['id'] as int,
      status: (r['status'] as String?) ?? 'pending',
      target: (r['target'] as String?) ?? '',
      attempts: (r['attempts'] as int?) ?? 0,
      lastError: (r['last_error'] as String?) ?? '',
      entityType: (o?['entity_type'] as String?) ?? '?',
      opType: (o?['op_type'] as String?) ?? '?',
      entityId: (o?['entity_id'] as String?) ?? '',
      updatedAt: (r['updated_at'] as String?) ?? '',
      deviceId: (o?['device_id'] as String?) ?? '',
      deliveredCount: (deliveries[opId] ?? 0) > totalPeers
          ? totalPeers
          : (deliveries[opId] ?? 0),
      totalPeers: totalPeers,
      summary: syncOpSummary((o?['payload'] as String?) ?? ''),
    );
  }).toList();
});

/// تفاصيل استلام جهاز واحد في الروستر لعملية مالية معينة (تُعرض للمدير فقط).
class TxPeerDelivery {
  final String deviceId;
  final String deviceName;
  final bool isOwner;
  final bool isSelf;
  final bool isCreator;
  final bool delivered;
  final String receivedAt;

  const TxPeerDelivery({
    required this.deviceId,
    required this.deviceName,
    required this.isOwner,
    required this.isSelf,
    required this.isCreator,
    required this.delivered,
    this.receivedAt = '',
  });
}

/// شارة تسليم وانتشار المعاملات (لجهاز المدير فقط): لكل معاملة (entity_id)
/// عدد الأجهزة المسجلة في الروستر التي استلمت أحدث عملية تخصها + إجمالي أجهزة
/// الروستر النشطة + قائمة تفاصيل كل جهاز للعرض في النافذة السفلية (BottomSheet).
class TxDeliveryBadge {
  final int delivered;
  final int total;
  final List<TxPeerDelivery> peers;

  const TxDeliveryBadge(
    this.delivered,
    this.total, {
    this.peers = const [],
  });

  bool get all => total > 0 && delivered >= total;
}

int _parseSyncTimeMs(Object? v) {
  if (v is int && v > 0) return v;
  if (v is num && v > 0) return v.toInt();
  if (v is String) {
    final s = v.trim();
    if (s.isEmpty) return 0;
    final asInt = int.tryParse(s);
    if (asInt != null && asInt > 0) return asInt;
    final dt = DateTime.tryParse(s);
    if (dt != null) return dt.millisecondsSinceEpoch;
  }
  return 0;
}

final txDeliveryBadgesProvider = FutureProvider<Map<String, TxDeliveryBadge>>((
  ref,
) async {
  ref.watch(refreshProvider);
  final repo = ref.read(repoProvider);
  // العزل التام للأعضاء: مراقب الانتشار والعدادات مخصصة حصراً لجهاز المدير.
  final isOwner = await repo.isWorkspaceOwner();
  if (!isOwner) return const {};

  final db = await repo.database;
  final ourId = (await repo.settings())['sync.deviceId'] ?? '';

  // جلب كافة أجهزة المنشأة النشطة المسجلة في الروستر (المدير + الأعضاء المقترنين).
  final deviceRows = await db.rawQuery(
    '''
    SELECT d.id, d.name, d.user_id, d.is_owner, d.is_paired, d.last_sync_at, d.last_seen_at,
           d.updated_at, u.name AS user_name
    FROM devices d
    LEFT JOIN users u ON u.id = d.user_id
    WHERE (d.is_paired = 1 OR d.is_owner = 1)
      AND COALESCE(d.revoked_at, '') = ''
      AND COALESCE(d.expelled_at, '') = ''
    ORDER BY d.is_owner DESC, d.created_at ASC
    ''',
  );

  // إذا لم يكن هناك أعضاء مقترنون (جهاز المدير فقط)، لا نعرض عدادات الانتشار.
  final hasMemberPeers = deviceRows.any((d) => '${d['id'] ?? ''}' != ourId);
  if (!hasMemberPeers || deviceRows.length <= 1) return const {};

  final total = deviceRows.length;
  final knownDeviceIds = <String>{
    for (final d in deviceRows)
      if ('${d['id'] ?? ''}'.trim().isNotEmpty) '${d['id'] ?? ''}'.trim(),
  };

  final txRows = await db.rawQuery(
    '''
    SELECT t.id AS tx_id,
           t.cashier_name AS tx_cashier_name,
           t.sync_state AS tx_sync_state,
           t.updated_at AS tx_updated_at,
           t.created_at AS tx_created_at,
           o.device_id AS op_device_id,
           o.user_id AS tx_user_id,
           o.synced AS op_synced,
           o.is_synced AS op_is_synced,
           o.server_time AS op_server_time,
           o.timestamp AS op_timestamp,
           o.device_time AS op_device_time,
           (
             SELECT o3.device_id FROM operations o3
             WHERE o3.entity_type = 'tx' AND o3.entity_id = CAST(t.id AS TEXT)
               AND COALESCE(o3.device_id, '') <> ''
             ORDER BY CASE WHEN o3.op_type = 'create' THEN 0 ELSE 1 END,
                      o3.timestamp ASC, o3.rowid ASC
             LIMIT 1
           ) AS creator_op_device_id,
           (
             SELECT COALESCE(NULLIF(o3.server_time, ''), NULLIF(o3.timestamp, ''), o3.device_time)
             FROM operations o3
             WHERE o3.entity_type = 'tx' AND o3.entity_id = CAST(t.id AS TEXT)
             ORDER BY CASE WHEN o3.op_type = 'create' THEN 0 ELSE 1 END,
                      o3.timestamp ASC, o3.rowid ASC
             LIMIT 1
           ) AS creator_op_time
    FROM transactions t
    LEFT JOIN operations o
      ON o.entity_type = 'tx'
     AND o.entity_id = CAST(t.id AS TEXT)
     AND o.rowid = (
       SELECT o2.rowid FROM operations o2
       WHERE o2.entity_type = 'tx' AND o2.entity_id = CAST(t.id AS TEXT)
       ORDER BY o2.version DESC, o2.timestamp DESC, o2.rowid DESC
       LIMIT 1
     )
    WHERE COALESCE(t.deleted_at, '') = ''
    ''',
  );

  final out = <String, TxDeliveryBadge>{};
  for (final r in txRows) {
    final eid = '${r['tx_id'] ?? ''}'.trim();
    if (eid.isEmpty) continue;
    final txSyncState = '${r['tx_sync_state'] ?? 'synced'}'.trim();
    final hasOpRow = r['op_device_id'] != null;
    final latestOpDeviceId = '${r['op_device_id'] ?? ''}'.trim();
    final creatorOpDevId = '${r['creator_op_device_id'] ?? ''}'.trim();
    final cashierNameNorm =
        '${r['tx_cashier_name'] ?? ''}'.trim().toLowerCase();
    final txUserId = (r['tx_user_id'] as num?)?.toInt();

    // تحديد الجهاز المنشئ الحقيقي للعملية:
    // 1) مطابقة اسم الكاشير أو معرف المستخدم في العملية مع أجهزة الروستر.
    // 2) أو جهاز عملية الإنشاء الأولى (op_type = 'create') إن لم يكن إعادة بث من المدير.
    String matchedDeviceByCashier = '';
    if (cashierNameNorm.isNotEmpty) {
      for (final d in deviceRows) {
        final devId = '${d['id'] ?? ''}'.trim();
        final dName = '${d['name'] ?? ''}'.trim().toLowerCase();
        final uName = '${d['user_name'] ?? ''}'.trim().toLowerCase();
        if (devId.isNotEmpty &&
            (dName == cashierNameNorm || uName == cashierNameNorm)) {
          matchedDeviceByCashier = devId;
          break;
        }
      }
    }
    if (matchedDeviceByCashier.isEmpty && txUserId != null && txUserId > 0) {
      for (final d in deviceRows) {
        final devId = '${d['id'] ?? ''}'.trim();
        final dUid = (d['user_id'] as num?)?.toInt();
        if (devId.isNotEmpty && dUid == txUserId) {
          matchedDeviceByCashier = devId;
          break;
        }
      }
    }

    String creatorDeviceId;
    if (matchedDeviceByCashier.isNotEmpty &&
        (creatorOpDevId.isEmpty || creatorOpDevId == ourId)) {
      creatorDeviceId = matchedDeviceByCashier;
    } else if (creatorOpDevId.isNotEmpty &&
        knownDeviceIds.contains(creatorOpDevId)) {
      creatorDeviceId = creatorOpDevId;
    } else if (matchedDeviceByCashier.isNotEmpty) {
      creatorDeviceId = matchedDeviceByCashier;
    } else if (creatorOpDevId.isNotEmpty) {
      creatorDeviceId = creatorOpDevId;
    } else if (latestOpDeviceId.isNotEmpty) {
      creatorDeviceId = latestOpDeviceId;
    } else {
      creatorDeviceId = ourId;
    }

    final opSynced = hasOpRow
        ? ((((r['op_synced'] as int?) ?? 0) == 1 ||
                ((r['op_is_synced'] as int?) ?? 0) == 1) &&
            txSyncState == 'synced')
        : (txSyncState == 'synced');

    final txCreatedMs = _parseSyncTimeMs(r['tx_created_at']);
    final txUpdatedMs = _parseSyncTimeMs(r['tx_updated_at']);
    final creatorOpMs = _parseSyncTimeMs(r['creator_op_time']);
    final opServerMs = _parseSyncTimeMs(r['op_server_time']);
    final opFallbackMs = [
      _parseSyncTimeMs(r['op_timestamp']),
      _parseSyncTimeMs(r['op_device_time']),
      txUpdatedMs,
      txCreatedMs,
    ].reduce((a, b) => a > b ? a : b);
    final opTimeMs = opServerMs > 0 ? opServerMs : opFallbackMs;
    final txRefMs = txUpdatedMs > txCreatedMs ? txUpdatedMs : txCreatedMs;
    // إذا كانت آخر عملية في جدول operations مجرد إعادة بث جماعي (resyncAllToGroup)
    // بعد وقت العملية الفعلي دون تعديل على العملية نفسها، نعتمد وقت العملية الفعلي
    // حتى لا تظهر الأجهزة التي استلمت العملية مسبقاً وكأنها بانتظار الاتصال.
    final effectiveSyncCheckMs =
        (txRefMs > 0 && opTimeMs > txRefMs + 60000) ? txRefMs : opTimeMs;

    final opTimeIso = opTimeMs > 0
        ? DateTime.fromMillisecondsSinceEpoch(opTimeMs).toIso8601String()
        : '${r['tx_updated_at'] ?? r['tx_created_at'] ?? ''}';
    final originMs = txCreatedMs > 0
        ? txCreatedMs
        : (creatorOpMs > 0 ? creatorOpMs : opTimeMs);
    final originIso = originMs > 0
        ? DateTime.fromMillisecondsSinceEpoch(originMs).toIso8601String()
        : '${r['tx_created_at'] ?? opTimeIso}';

    int deliveredCount = 0;
    final peersList = <TxPeerDelivery>[];

    for (final d in deviceRows) {
      final devId = '${d['id'] ?? ''}'.trim();
      if (devId.isEmpty) continue;
      final isSelf = devId == ourId;
      final isDevOwner = ((d['is_owner'] as int?) ?? 0) == 1;
      final isCreator = devId == creatorDeviceId;
      final rawName = '${d['name'] ?? ''}'.trim();
      final userName = '${d['user_name'] ?? ''}'.trim();
      final displayName = rawName.isNotEmpty
          ? rawName
          : (userName.isNotEmpty
              ? userName
              : (isDevOwner ? 'جهاز المدير' : 'جهاز عضو'));

      final devSyncMs = _parseSyncTimeMs(d['last_sync_at']);
      final devSyncIso = devSyncMs > 0
          ? DateTime.fromMillisecondsSinceEpoch(devSyncMs).toIso8601String()
          : '${d['last_sync_at'] ?? ''}'.trim();

      bool isDelivered = false;
      String receivedTimeStr = '';

      if (isCreator) {
        // الجهاز المنشئ للعملية يملكها منذ لحظة إنشائها.
        isDelivered = true;
        receivedTimeStr = originIso.isNotEmpty ? originIso : devSyncIso;
      } else if (isSelf) {
        // هذا الجهاز يملك العملية محلياً بالفعل في قاعدة بياناته.
        isDelivered = true;
        receivedTimeStr = devSyncIso.isNotEmpty ? devSyncIso : opTimeIso;
      } else if (opSynced &&
          effectiveSyncCheckMs > 0 &&
          devSyncMs >= effectiveSyncCheckMs) {
        isDelivered = true;
        receivedTimeStr = devSyncIso;
      }

      if (isDelivered) {
        deliveredCount++;
      }

      peersList.add(
        TxPeerDelivery(
          deviceId: devId,
          deviceName: displayName,
          isOwner: isDevOwner,
          isSelf: isSelf,
          isCreator: isCreator,
          delivered: isDelivered,
          receivedAt: receivedTimeStr,
        ),
      );
    }

    // ترتيب القائمة بحيث يظهر منشئ العملية أولاً، ثم جهاز المدير، ثم بقية الأعضاء
    peersList.sort((a, b) {
      if (a.isCreator != b.isCreator) return a.isCreator ? -1 : 1;
      if (a.isOwner != b.isOwner) return a.isOwner ? -1 : 1;
      return 0;
    });

    out[eid] = TxDeliveryBadge(
      deliveredCount,
      total,
      peers: peersList,
    );
  }
  return out;
});

/// حالة جهاز في المجموعة (لشريط الدردشة الجماعية).
/// اسم هذا الجهاز كما عيّنه المدير (من جدول devices) — يظهر في الشريط
/// العلوي لجهاز العضو بدل «مدير الحسابات».
final ownDeviceNameProvider = FutureProvider<String?>((ref) async {
  ref.watch(refreshProvider);
  final repo = ref.read(repoProvider);
  final ourId = (await repo.settings())['sync.deviceId'];
  if (ourId == null || ourId.isEmpty) return null;
  final db = await repo.database;
  final rows = await db.query(
    'devices',
    columns: ['name'],
    where: 'id = ?',
    whereArgs: [ourId],
    limit: 1,
  );
  if (rows.isEmpty) return null;
  final n = (rows.first['name'] as String?)?.trim();
  // الاسم الافتراضي قبل أي تخصيص لا يُعرض كعنوان — يبقى «المحاسب».
  // (3.98.39) التشييك مركزي في isPlaceholderDeviceName فيتجاهل النسخ
  // المزخرفة مثل «المدير 🫡» التي كانت تُعدّ هوية مخصّصة.
  if (n == null || isPlaceholderDeviceName(n)) return null;
  if (n == 'جهاز المحاسب' || n == 'جهاز مدير الحسابات') return null;
  return n;
});

/// أسماء كل الأجهزة بما فيها المطرودة — لعرض اسم المرسل على رسائله
/// وعملياته حتى بعد مغادرته المجموعة (العمليات تبقى منسوبة لصاحبها).
final allDeviceNamesProvider = FutureProvider<Map<String, String>>((ref) async {
  ref.watch(refreshProvider);
  final db = await ref.read(repoProvider).database;
  final rows = await db.query('devices', columns: ['id', 'name']);
  return {
    for (final r in rows)
      r['id'] as String: (r['name'] as String?)?.trim().isNotEmpty == true
          ? (r['name'] as String).trim()
          : 'جهاز',
  };
});

/// (3.98.39 / الملاحظة 1) الاسم المعروض للمالك/المدير — مصدر حقيقة واحد
/// للدرج الجانبي وبطاقة المالك في شاشة المجموعة:
/// profile.owner_name ← account.name ← اسم جهاز المالك ← اسم مستخدم المالك.
/// لا يعود أبداً إلى «المدير 🫡» لأن الأسماء الافتراضية المزخرفة تُتجاهل.
final ownerDisplayNameProvider = FutureProvider<String>((ref) async {
  ref.watch(refreshProvider);
  final repo = ref.read(repoProvider);
  final st = await repo.settings();
  String deviceName = '';
  String userName = '';
  try {
    final db = await repo.database;
    final devRows = await db.query('devices',
        columns: ['name'],
        where: "is_owner = 1 AND COALESCE(deleted_at,'') = ''",
        limit: 1);
    if (devRows.isNotEmpty) {
      deviceName = '${devRows.first['name'] ?? ''}'.trim();
    }
    final userRows = await db.query('users',
        columns: ['name'], where: 'is_me = 1', limit: 1);
    if (userRows.isNotEmpty) {
      userName = '${userRows.first['name'] ?? ''}'.trim();
    }
  } catch (_) {}
  return resolveOwnerDisplayName(
    profileOwnerName: st['profile.owner_name'],
    accountName: st['account.name'],
    deviceName: deviceName,
    userName: userName,
  );
});

class GroupPeer {
  final String deviceId;
  final String name;
  final bool isOwner;
  final bool isSelf;
  final bool online;
  final bool suspended; // موقوف من المدير (revoked)
  final bool pendingUser; // حسابه معلق (لم يعين المدير مستخدماً له)
  const GroupPeer({
    required this.deviceId,
    required this.name,
    required this.isOwner,
    required this.isSelf,
    required this.online,
    required this.suspended,
    required this.pendingUser,
  });
}

/// أجهزة المجموعة مع حالة كل جهاز (متصل/غير متصل/موقوف/معلق).
/// الأجهزة المطرودة (expelled) تُخفى نهائياً.
final groupPeersProvider = FutureProvider<List<GroupPeer>>((ref) async {
  ref.watch(refreshProvider);
  final repo = ref.read(repoProvider);
  final db = await repo.database;
  final ourId = (await repo.settings())['sync.deviceId'] ?? '';
  final rows = await db.query(
    'devices',
    where: "COALESCE(expelled_at,'') = ''",
    orderBy: 'is_owner DESC, name ASC',
  );
  final out = <GroupPeer>[];
  for (final d in rows) {
    final id = d['id'] as String;
    final isSelf = id == ourId;
    final revoked = ((d['revoked_at'] as String?) ?? '').isNotEmpty;
    // (دفعة 58) متصل: نحن دائماً؛ الأقران وفق آخر ظهور/مزامنة سحابية
    // حديثة (< 5 دقائق) — لا مسبار LAN بعد اليوم.
    bool online = isSelf;
    if (!isSelf) {
      final seen = DateTime.tryParse((d['last_seen_at'] as String?) ?? '');
      final ls = DateTime.tryParse((d['last_sync_at'] as String?) ?? '');
      final freshest = (ls != null && (seen == null || ls.isAfter(seen)))
          ? ls
          : seen;
      online =
          freshest != null &&
          DateTime.now().difference(freshest) < const Duration(minutes: 5);
    }
    out.add(
      GroupPeer(
        deviceId: id,
        name: (d['name'] as String?) ?? 'جهاز',
        isOwner: (d['is_owner'] as int? ?? 0) == 1,
        isSelf: isSelf,
        online: online,
        suspended: revoked,
        pendingUser:
            !revoked &&
            (d['is_owner'] as int? ?? 0) != 1 &&
            d['user_id'] == null,
      ),
    );
  }
  return out;
});

/// رسائل دردشة المجموعة.
final groupMessagesProvider = FutureProvider<List<ChatMessage>>((ref) async {
  ref.watch(refreshProvider);
  return ref.read(repoProvider).groupMessages();
});

/// ملخّص أعداد حالات المزامنة (للشارة والبطاقات العلوية).
/// حالة مزامنة كل جهاز في المجموعة: هل استلم كل عملياتنا أم كم بقي له؟
/// تُعرض في قسم العمليات والمزامنة (أجهزة متزامنة بالكامل / غير مكتملة).
class DeviceSyncStatus {
  final String deviceId;
  final String name;
  final bool isOwner;
  final bool online;
  final int missingOps; // عمليات محلية لم تصل هذا الجهاز بعد.
  final String roleCode; // دور مستخدم الجهاز (admin/agent/…) — للقب الدور.
  final String lastSyncAt; // آخر تسليم ناجح لهذا الجهاز (ISO) أو ''.
  const DeviceSyncStatus({
    required this.deviceId,
    required this.name,
    required this.isOwner,
    required this.online,
    required this.missingOps,
    this.roleCode = '',
    this.lastSyncAt = '',
  });
  bool get fullySynced => missingOps == 0;

  /// اللقب الموحد بحسب الدور: «المدير (اسم الجهاز)» وهكذا — يُستخدم في
  /// كل واجهات المزامنة والتنبيهات.
  String get displayName =>
      roleDisplayName(roleCode: roleCode, isOwner: isOwner, deviceName: name);
}

/// يبني الاسم المعروض الموحّد «اللقب (اسم الجهاز)» بحسب دور الجهاز.
/// المالك دائماً «المدير» حتى لو لم يُربط بمستخدم.
String roleDisplayName({
  required String roleCode,
  required bool isOwner,
  required String deviceName,
}) {
  final label = isOwner
      ? 'المدير'
      : switch (roleCode) {
          'admin' || 'manager' => 'المدير',
          'agent' => 'الشريك / الوكيل',
          'accountant' => 'المحاسب',
          'cashier' => 'الكاشير',
          'dataentry' => 'مدخل البيانات',
          _ => '',
        };
  final name = deviceName.trim().isEmpty ? 'جهاز' : deviceName.trim();
  return label.isEmpty ? name : '$label ($name)';
}

final deviceSyncStatusProvider = FutureProvider<List<DeviceSyncStatus>>((
  ref,
) async {
  ref.watch(refreshProvider);
  final repo = ref.read(repoProvider);
  final db = await repo.database;
  final ourId = (await repo.settings())['sync.deviceId'] ?? '';
  if (ourId.isEmpty) return const [];
  // نضمّ دور المستخدم المرتبط بالجهاز لعرض اللقب «المدير (اسم الجهاز)».
  final peers = await db.rawQuery(
    '''
    SELECT d.*, COALESCE(u.role, '') AS peer_role
    FROM devices d
    LEFT JOIN users u ON u.id = d.user_id
    WHERE d.is_paired = 1 AND COALESCE(d.revoked_at,'') = ''
      AND COALESCE(d.expelled_at,'') = '' AND d.id <> ?
    ORDER BY d.is_owner DESC, d.name ASC
  ''',
    [ourId],
  );
  if (peers.isEmpty) return const [];
  // (دفعة 58) «الناقص» سحابياً = عملياتنا التي لم تُدفع للسحابة بعد —
  // يُحسب مرة واحدة خارج الحلقة لأن الاستعلام يعتمد على ourId فقط.
  final missing = await db.rawQuery(
    '''
    SELECT COUNT(*) c FROM operations o
    WHERE o.device_id = ?
      AND o.entity_type NOT IN ${SyncQueueOps.silentEntities}
      AND COALESCE(o.synced, 0) = 0
      AND NOT EXISTS (
        -- العمليات التي ألغى المستخدم مزامنتها لا تُحسب ضد الجهاز.
        SELECT 1 FROM sync_queue cq
        WHERE cq.operation_id = o.id AND cq.status = 'cancelled'
      )
  ''',
    [ourId],
  );
  final missingCount = (missing.first['c'] as int?) ?? 0;
  final out = <DeviceSyncStatus>[];
  for (final d in peers) {
    final id = d['id'] as String;
    // حالة الاتصال: آخر ظهور/مزامنة سحابية خلال 5 دقائق = متصل.
    final seen = DateTime.tryParse((d['last_seen_at'] as String?) ?? '');
    final lastSyncAt = DateTime.tryParse((d['last_sync_at'] as String?) ?? '');
    final freshest =
        (lastSyncAt != null && (seen == null || lastSyncAt.isAfter(seen)))
        ? lastSyncAt
        : seen;
    final online =
        freshest != null &&
        DateTime.now().difference(freshest) < const Duration(minutes: 5);
    // «آخر مزامنة» = آخر دفع سحابي معروف لهذا الجهاز.
    final lastSync = (d['last_sync_at'] as String?) ?? '';
    out.add(
      DeviceSyncStatus(
        deviceId: id,
        name: (d['name'] as String?) ?? 'جهاز',
        isOwner: (d['is_owner'] as int? ?? 0) == 1,
        online: online,
        missingOps: missingCount,
        roleCode: (d['peer_role'] as String?) ?? '',
        lastSyncAt: lastSync,
      ),
    );
  }
  return out;
});

final syncCountsProvider = FutureProvider<Map<String, int>>((ref) async {
  ref.watch(refreshProvider);
  final repo = ref.read(repoProvider);
  final db = await repo.database;
  final q = SyncQueueOps(db);
  final pending = await q.countPending();
  final withError = await q.countWithError();
  final syncedR = await db.rawQuery(
    "SELECT COUNT(*) c FROM sync_queue sq "
    "JOIN operations o ON o.id = sq.operation_id "
    "WHERE sq.status = ? "
    "AND o.entity_type NOT IN ${SyncQueueOps.silentEntities}",
    ['synced'],
  );
  final syncedToday = (syncedR.first['c'] as int?) ?? 0;
  return {'pending': pending, 'withError': withError, 'synced': syncedToday};
});

// ---------- 🔒 الفترة التجريبية (Trial Engine) ----------

/// حالة الاشتراك/التجربة الحية — تُحدَّث كل دقيقة (العدّاد التنازلي في
/// الشريط العلوي) وبنبضات refreshProvider. القرار بوقت خادم فيربيس حصراً.
final subscriptionProvider = FutureProvider<SubscriptionState>((ref) async {
  ref.watch(refreshProvider);
  // تحديث ذاتي كل دقيقة لعدّاد الوقت المتبقي.
  final t = Timer(const Duration(minutes: 1), () => ref.invalidateSelf());
  ref.onDispose(t.cancel);
  final repo = ref.read(repoProvider);
  final st = await repo.settings();
  final url = effectiveBackendUrl(st['cloudBackendUrl']);
  if (url.isEmpty) return SubscriptionState.none;
  // (إصلاح 2026-09-23) المرجع الموحّد: أول صف بلا ترتيب كان يقرأ ترخيص
  // مساحة شخصية قديمة حتى بعد ربط الجهاز بمجموعة.
  final ws = await SubscriptionGuard.workspaceIdFor(repo);
  return SubscriptionGuard.check(
    repo,
    backendUrl: url,
    workspaceId: ws,
  ).timeout(
    const Duration(seconds: 10),
    onTimeout: () => SubscriptionGuard.lastState,
  );
});

/// (الخطط المزدوجة) بوابة ميزة مدفوعة للواجهة: true = الميزة مفتوحة.
/// أثناء التجربة/الاشتراك الفعّال كل شيء مفتوح؛ بعد الانتهاء تُقفل
/// المزايا المدفوعة (تبقى ظاهرة بمؤشر 🔒 وتحوّل لشاشة الشراء).
/// المفاتيح: categories | notifications | cloud_backup | restore |
/// advanced_search | multi_device | roles | audit.
final featureUnlockedProvider = FutureProvider.family<bool, String>((
  ref,
  key,
) async {
  final sub = await ref.watch(subscriptionProvider.future);
  return sub.featureUnlocked(
    (f) => switch (key) {
      'categories' => f.canUseCategories,
      'notifications' => f.canSendNotifications,
      'cloud_backup' => f.canCloudBackup,
      'restore' => f.canRestoreData,
      'advanced_search' => f.canAdvancedSearch,
      'multi_device' => f.multiDeviceSync,
      'roles' => f.rolePermissions,
      'audit' => f.auditLog,
      _ => true,
    },
  );
});

/// (باقة المؤسسات) عدّاد المقاعد: (المتصلة حالياً، الحد الأقصى).
/// null عندما لا تنطبق (فردي/لا سحابة).
final seatUsageProvider = FutureProvider<(int, int)?>((ref) async {
  ref.watch(refreshProvider);
  try {
    final sub = await ref.watch(subscriptionProvider.future);
    if (sub.status == 'none' || sub.planType != 'enterprise') return null;
    // مصدر واحد للعدّ والمقاعد (نفس قاعدة DeviceLicense) بدل مسارين
    // مختلفين كانا يعطيان «الأجهزة N/M» متناقضاً مع استنتاج الخطة.
    final lic = await DeviceLicense.check(ref.read(repoProvider));
    if (!lic.resolved) return null;
    return (lic.connectedDevices, lic.maxSeats);
  } catch (_) {
    return null;
  }
});

// ==================== المشتريات والصلاحية والتذكيرات ====================

final purchaseInvoicesProvider =
    FutureProvider<List<PurchaseInvoiceSummary>>((ref) async {
  ref.watch(refreshProvider);
  return ref.read(repoProvider).purchaseInvoices(limit: 120);
});

final expiryAlertsProvider = FutureProvider<List<ExpiryAlert>>((ref) async {
  ref.watch(refreshProvider);
  return ref.read(repoProvider).itemExpiryAlerts(withinDays: 30);
});

final remindersProvider = FutureProvider<List<Reminder>>((ref) async {
  ref.watch(refreshProvider);
  return ref.read(repoProvider).reminders(limit: 300);
});

final accountRemindersProvider =
    FutureProvider.family<List<Reminder>, int>((ref, accountId) async {
  ref.watch(refreshProvider);
  return ref.read(repoProvider).reminders(accountId: accountId, limit: 100);
});

final pendingRemindersCountProvider = FutureProvider<int>((ref) async {
  ref.watch(refreshProvider);
  try {
    return await ref.read(repoProvider).pendingRemindersCount();
  } catch (_) {
    return 0;
  }
});

// ==================== الصناديق والمخازن والموظفون (ERP) ====================

final cashboxesProvider = FutureProvider<List<Cashbox>>((ref) async {
  ref.watch(refreshProvider);
  return ref
      .read(repoProvider)
      .cashboxes()
      .timeout(const Duration(seconds: 8), onTimeout: () => const <Cashbox>[]);
});

final cashboxMovesProvider =
    FutureProvider.family<List<CashboxMove>, int>((ref, cashboxId) async {
  ref.watch(refreshProvider);
  return ref
      .read(repoProvider)
      .cashboxMoves(cashboxId, limit: 250)
      .timeout(const Duration(seconds: 8), onTimeout: () => const <CashboxMove>[]);
});

final expenseCategoriesProvider =
    FutureProvider<List<ExpenseCategory>>((ref) async {
  ref.watch(refreshProvider);
  return ref
      .read(repoProvider)
      .expenseCategories()
      .timeout(const Duration(seconds: 8),
          onTimeout: () => const <ExpenseCategory>[]);
});

final expenseBreakdownProvider = FutureProvider<
    List<({ExpenseCategory? category, String label, double total, int count})>>(
  (ref) async {
    ref.watch(refreshProvider);
    final now = DateTime.now();
    final monthStart = DateTime(now.year, now.month, 1);
    return ref
        .read(repoProvider)
        .expenseBreakdown(from: monthStart)
        .timeout(const Duration(seconds: 8), onTimeout: () => const []);
  },
);

final warehousesProvider = FutureProvider<List<Warehouse>>((ref) async {
  ref.watch(refreshProvider);
  return ref
      .read(repoProvider)
      .warehouses()
      .timeout(const Duration(seconds: 8), onTimeout: () => const <Warehouse>[]);
});

final defaultWarehouseIdProvider = FutureProvider<int?>((ref) async {
  ref.watch(refreshProvider);
  return ref.read(repoProvider).defaultWarehouseId();
});

final warehouseStocksProvider =
    FutureProvider.family<List<WarehouseStock>, int?>((ref, warehouseId) async {
  ref.watch(refreshProvider);
  return ref
      .read(repoProvider)
      .warehouseStocks(warehouseId: warehouseId)
      .timeout(const Duration(seconds: 8),
          onTimeout: () => const <WarehouseStock>[]);
});

final warehouseTransfersProvider =
    FutureProvider<List<WarehouseTransfer>>((ref) async {
  ref.watch(refreshProvider);
  return ref
      .read(repoProvider)
      .warehouseTransfers(limit: 120)
      .timeout(const Duration(seconds: 8),
          onTimeout: () => const <WarehouseTransfer>[]);
});

final employeesProvider = FutureProvider<List<Employee>>((ref) async {
  ref.watch(refreshProvider);
  return ref
      .read(repoProvider)
      .employees(includeInactive: true)
      .timeout(const Duration(seconds: 8), onTimeout: () => const <Employee>[]);
});

final employeeLedgerProvider =
    FutureProvider.family<List<EmployeeLedgerEntry>, int>((ref, employeeId) async {
  ref.watch(refreshProvider);
  return ref
      .read(repoProvider)
      .employeeLedger(employeeId)
      .timeout(const Duration(seconds: 8),
          onTimeout: () => const <EmployeeLedgerEntry>[]);
});


final memberSelfEditGraceMinutesProvider = FutureProvider<int>((ref) async {
  ref.watch(refreshProvider);
  return ref
      .read(repoProvider)
      .memberSelfEditGraceMinutes()
      .timeout(
        const Duration(seconds: 4),
        onTimeout: () => kDefaultMemberSelfEditGraceMinutes,
      );
});
