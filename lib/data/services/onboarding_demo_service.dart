import 'dart:convert';

import '../../core/accounting.dart';
import '../../core/diagnostic_logger.dart';
import '../../core/models.dart';
import '../repository.dart';

/// خدمة البيانات التجريبية الاختيارية لإرشاد المستخدم الجديد (PR-D).
///
/// ضمانات الأمان الصارمة:
/// - لا تعمل إطلاقاً إذا كانت قاعدة البيانات تحتوي على أي سجلات حقيقية.
/// - كل سجل تجريبي يُوسَم بـ [kDemoTag] ويُسجَّل معرّفه في [kDemoManifestKey].
/// - المسح بضغطة واحدة يحذف فقط السجلات المدرجة في البيان والتي ما زالت
///   تحمل الوسم التجريبي، ولا يمكنه حذف أي سجل حقيقي أنشأه المستخدم لاحقاً.
class OnboardingDemoService {
  static const String kDemoTag = '[DEMO_SAMPLE]';
  static const String kDemoActiveKey = 'onboarding.demo_active';
  static const String kDemoManifestKey = 'onboarding.demo_manifest';

  const OnboardingDemoService._();

  /// هل توجد بيانات تجريبية نشطة حالياً؟
  static Future<bool> isDemoActive(Repo repo) async {
    final flag = (await repo.getSetting(kDemoActiveKey) ?? '').trim();
    return flag == '1';
  }

  /// يتحقق أن قاعدة البيانات خالية تماماً من أي سجلات حقيقية قبل البذر.
  static Future<bool> isDatabaseCleanForDemo(Repo repo) async {
    final accounts =
        await repo.accounts(includeArchived: true, includeDeleted: true);
    if (accounts.isNotEmpty) return false;
    final items = await repo.items(includeArchived: true, includeDeleted: true);
    if (items.isNotEmpty) return false;
    final txs = await repo.transactions(limit: 1);
    if (txs.isNotEmpty) return false;
    return true;
  }

  /// ينشئ عينة تجريبية صغيرة وواضحة فقط عند خلو قاعدة البيانات.
  ///
  /// يعيد `true` إذا تم البذر، و`false` إذا رفض حفاظاً على البيانات الحقيقية.
  static Future<bool> seedDemoData(Repo repo) async {
    if (!await isDatabaseCleanForDemo(repo)) {
      return false;
    }
    final now = DateTime.now();
    final currency =
        ((await repo.getSetting('defaultCurrency')) ?? 'YER').trim().toUpperCase();
    final effectiveCurrency = currency.isEmpty ? 'YER' : currency;

    final itemIds = <int>[];
    final accountIds = <int>[];
    final txIds = <int>[];

    try {
      final item1Id = await repo.saveItem(
        Item(
          name: 'صنف تجريبي 1 — قهوة عربية',
          sku: 'DEMO-001',
          unit: 'حبة',
          buyPrice: 1200,
          sellPrice: 1800,
          quantity: 15,
          minQuantity: 3,
          currency: effectiveCurrency,
          notes: '$kDemoTag عينة استكشافية يمكن حذفها بضغطة واحدة',
          createdAt: now,
          updatedAt: now,
        ),
      );
      itemIds.add(item1Id);

      final item2Id = await repo.saveItem(
        Item(
          name: 'صنف تجريبي 2 — مياه معدنية',
          sku: 'DEMO-002',
          unit: 'كرتون',
          buyPrice: 800,
          sellPrice: 1100,
          quantity: 20,
          minQuantity: 5,
          currency: effectiveCurrency,
          notes: '$kDemoTag عينة استكشافية يمكن حذفها بضغطة واحدة',
          createdAt: now,
          updatedAt: now,
        ),
      );
      itemIds.add(item2Id);

      final customerId = await repo.saveAccount(
        Account(
          name: 'عميل تجريبي',
          kind: AccountKind.customer,
          currency: effectiveCurrency,
          phone: '770000000',
          notes: '$kDemoTag حساب تجريبي للاستكشاف فقط',
          createdAt: now,
          updatedAt: now,
        ),
      );
      accountIds.add(customerId);

      final txId = await repo.saveTx(
        Tx(
          accountId: customerId,
          accountKind: AccountKind.customer,
          type: OpType.debit,
          amount: 2900,
          currency: effectiveCurrency,
          description: 'فاتورة تجريبية $kDemoTag',
          notes: '$kDemoTag فاتورة استكشافية يمكن حذفها بأمان',
          date: now,
          createdAt: now,
          updatedAt: now,
        ),
        items: <InvoiceLine>[
          InvoiceLine(
            itemId: item1Id,
            name: 'صنف تجريبي 1 — قهوة عربية',
            unit: 'حبة',
            quantity: 1,
            unitPrice: 1800,
            costPrice: 1200,
            costCurrency: effectiveCurrency,
          ),
          InvoiceLine(
            itemId: item2Id,
            name: 'صنف تجريبي 2 — مياه معدنية',
            unit: 'كرتون',
            quantity: 1,
            unitPrice: 1100,
            costPrice: 800,
            costCurrency: effectiveCurrency,
          ),
        ],
      );
      txIds.add(txId);

      final manifest = <String, Object>{
        'tag': kDemoTag,
        'itemIds': itemIds,
        'accountIds': accountIds,
        'txIds': txIds,
        'seededAt': now.toIso8601String(),
      };
      await repo.setSetting(kDemoManifestKey, jsonEncode(manifest));
      await repo.setSetting(kDemoActiveKey, '1');
      return true;
    } catch (e, st) {
      DiagnosticLogger.instance.recordError(
        'onboarding.demo_seed',
        e,
        stackTrace: st,
      );
      return false;
    }
  }

  /// يحذف فقط السجلات التجريبية الموسومة والمسجلة في البيان، ويضمن عدم المساس
  /// بأي سجل حقيقي أنشأه المستخدم لاحقاً.
  static Future<int> clearDemoData(Repo repo) async {
    final raw = (await repo.getSetting(kDemoManifestKey) ?? '').trim();
    if (raw.isEmpty) {
      await repo.setSetting(kDemoActiveKey, '0');
      return 0;
    }

    Map<String, dynamic> manifest;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) {
        await repo.setSetting(kDemoActiveKey, '0');
        await repo.setSetting(kDemoManifestKey, '');
        return 0;
      }
      manifest = decoded;
    } catch (e, st) {
      DiagnosticLogger.instance.recordError(
        'onboarding.demo_manifest_parse',
        e,
        stackTrace: st,
      );
      await repo.setSetting(kDemoActiveKey, '0');
      return 0;
    }

    final txIds = ((manifest['txIds'] as List?) ?? const [])
        .map((e) => (e as num?)?.toInt())
        .whereType<int>()
        .toList();
    final itemIds = ((manifest['itemIds'] as List?) ?? const [])
        .map((e) => (e as num?)?.toInt())
        .whereType<int>()
        .toList();
    final accountIds = ((manifest['accountIds'] as List?) ?? const [])
        .map((e) => (e as num?)?.toInt())
        .whereType<int>()
        .toList();

    var deletedCount = 0;

    // 1. حذف الفواتير التجريبية فقط إذا كانت ما زالت تحمل الوسم التجريبي.
    if (txIds.isNotEmpty) {
      final existingTxs = await repo.transactions(limit: 500);
      final byId = {for (final t in existingTxs) if (t.id != null) t.id!: t};
      for (final id in txIds) {
        final tx = byId[id];
        if (tx == null) continue;
        final isTagged =
            tx.notes.contains(kDemoTag) || tx.description.contains(kDemoTag);
        if (!isTagged) continue;
        try {
          await repo.deleteTx(id);
          deletedCount++;
        } catch (e, st) {
          DiagnosticLogger.instance.recordError(
            'onboarding.demo_clear_tx',
            e,
            stackTrace: st,
          );
        }
      }
    }

    // 2. حذف الأصناف التجريبية فقط إذا كانت ما زالت تحمل الوسم التجريبي.
    if (itemIds.isNotEmpty) {
      final existingItems =
          await repo.items(includeArchived: true, includeDeleted: false);
      final byId = {for (final i in existingItems) if (i.id != null) i.id!: i};
      for (final id in itemIds) {
        final item = byId[id];
        if (item == null) continue;
        final isTagged =
            item.notes.contains(kDemoTag) || item.sku.startsWith('DEMO-');
        if (!isTagged) continue;
        try {
          await repo.deleteItem(id);
          deletedCount++;
        } catch (e, st) {
          DiagnosticLogger.instance.recordError(
            'onboarding.demo_clear_item',
            e,
            stackTrace: st,
          );
        }
      }
    }

    // 3. حذف الحساب التجريبي فقط إذا كان موسماً ولا يملك أي عمليات حقيقية.
    if (accountIds.isNotEmpty) {
      final existingAccounts =
          await repo.accounts(includeArchived: true, includeDeleted: false);
      final byId = {
        for (final a in existingAccounts) if (a.id != null) a.id!: a,
      };
      for (final id in accountIds) {
        final acc = byId[id];
        if (acc == null) continue;
        if (!acc.notes.contains(kDemoTag)) continue;
        final remainingTxs = await repo.transactions(accountId: id, limit: 1);
        if (remainingTxs.isNotEmpty) continue;
        try {
          await repo.deleteAccount(id);
          deletedCount++;
        } catch (e, st) {
          DiagnosticLogger.instance.recordError(
            'onboarding.demo_clear_account',
            e,
            stackTrace: st,
          );
        }
      }
    }

    await repo.setSetting(kDemoActiveKey, '0');
    await repo.setSetting(kDemoManifestKey, '');
    return deletedCount;
  }
}
