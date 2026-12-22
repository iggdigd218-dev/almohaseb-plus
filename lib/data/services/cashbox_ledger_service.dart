// خدمة دفتر الصندوق المستقلة (المرحلة 4).
//
// تعزل حسابات النقدية، التحويل الآمن بين العملات، التحويل بين الصناديق،
// والتحقق الرياضي من تطابق رصيد كل صندوق مع دفتر حركاته (cashbox_moves).
library;

import 'dart:math' as math;

import 'package:sqflite/sqflite.dart';

import '../../core/models.dart';
import '../repository.dart';

/// تقرير ثوابت دفتر الصندوق للمنشأة.
class CashboxLedgerInvariantReport {
  final String workspaceId;
  final int cashboxesChecked;
  final Map<int, double> balancesByCashbox;
  final List<String> anomalies;

  const CashboxLedgerInvariantReport({
    required this.workspaceId,
    required this.cashboxesChecked,
    required this.balancesByCashbox,
    required this.anomalies,
  });

  bool get isValid => anomalies.isEmpty;
}

/// خدمة موحّدة لعمليات الصناديق والخزائن والعملات المتعددة.
class CashboxLedgerService {
  final Repo repo;

  const CashboxLedgerService(this.repo);

  /// تحويل مبلغ بين عملتين عبر معامل صرف آمن ومحدود، مع تقريب محاسبي دقيق.
  static double convertCurrencyAmount({
    required double amount,
    required double fromRate,
    required double toRate,
    int decimals = 2,
  }) {
    if (!amount.isFinite || !fromRate.isFinite || !toRate.isFinite) {
      throw ArgumentError('قيم التحويل يجب أن تكون أرقاماً حقيقية محدودة.');
    }
    if (fromRate <= 0 || toRate <= 0) {
      throw ArgumentError('سعر الصرف يجب أن يكون أكبر من صفر.');
    }
    final raw = amount * (fromRate / toRate);
    final scale = math.pow(10, decimals).toDouble();
    return (raw * scale).roundToDouble() / scale;
  }

  /// قائمة الصناديق النشطة.
  Future<List<Cashbox>> listCashboxes() => repo.cashboxes();

  /// تسجيل حركة إيداع أو سحب يدوية على صندوق محدد.
  Future<int> addManualMove({
    required int cashboxId,
    required String direction,
    required double amount,
    String description = '',
    String refKind = 'manual',
    DateTime? date,
    bool allowNegative = false,
  }) =>
      repo.addManualCashboxMove(
        cashboxId: cashboxId,
        direction: direction,
        amount: amount,
        description: description,
        refKind: refKind,
        date: date,
        allowNegative: allowNegative,
      );

  /// تحويل ذري بين صندوقين (يدعم نفس العملة أو عملتين مختلفتين).
  Future<void> transferBetweenCashboxes({
    required int fromCashboxId,
    required int toCashboxId,
    required double amount,
    double rate = 1.0,
    bool forceDirectRate = false,
    String notes = '',
    DateTime? date,
    bool allowNegative = false,
  }) =>
      repo.transferBetweenCashboxes(
        fromCashboxId: fromCashboxId,
        toCashboxId: toCashboxId,
        amount: amount,
        rate: rate,
        forceDirectRate: forceDirectRate,
        notes: notes,
        date: date,
        allowNegative: allowNegative,
      );

  /// حساب الرصيد الدفتري الفعلي لصندوق واحد مباشرةً من `opening_balance + SUM(cashbox_moves)`.
  static Future<double> computeCashboxBalance(
    DatabaseExecutor db, {
    required String workspaceId,
    required int cashboxId,
  }) async {
    final cbRows = await db.query(
      'cashboxes',
      columns: const ['opening_balance'],
      where: "id = ? AND workspace_id = ? AND COALESCE(TRIM(deleted_at), '') = ''",
      whereArgs: [cashboxId, workspaceId],
      limit: 1,
    );
    if (cbRows.isEmpty) return 0.0;
    final opening = ((cbRows.first['opening_balance'] as num?) ?? 0).toDouble();
    final sumRows = await db.rawQuery(
      '''
      SELECT COALESCE(SUM(
        CASE WHEN direction = 'in' THEN amount ELSE -amount END
      ), 0) AS net
      FROM cashbox_moves
      WHERE workspace_id = ? AND cashbox_id = ?
        AND COALESCE(TRIM(deleted_at), '') = ''
      ''',
      [workspaceId, cashboxId],
    );
    final net = ((sumRows.firstOrNull?['net'] as num?) ?? 0).toDouble();
    return opening + net;
  }

  /// فحص سلامة أرصدة جميع الصناديق النشطة داخل المنشأة (خلوها من NaN/Infinity/حركات يتيمة).
  static Future<CashboxLedgerInvariantReport> verifyCashboxInvariants(
    DatabaseExecutor db, {
    required String workspaceId,
  }) async {
    final ws = workspaceId.trim().isEmpty ? 'default' : workspaceId.trim();
    final boxes = await db.query(
      'cashboxes',
      columns: const ['id', 'opening_balance'],
      where: "workspace_id = ? AND COALESCE(TRIM(deleted_at), '') = ''",
      whereArgs: [ws],
    );
    final balances = <int, double>{};
    final anomalies = <String>[];
    for (final b in boxes) {
      final id = (b['id'] as num).toInt();
      final bal = await computeCashboxBalance(db, workspaceId: ws, cashboxId: id);
      balances[id] = bal;
      if (!bal.isFinite) {
        anomalies.add('cashbox=$id non_finite_balance=$bal');
      }
    }
    final orphanMoves = await db.rawQuery(
      '''
      SELECT COUNT(*) AS c
      FROM cashbox_moves m
      LEFT JOIN cashboxes c ON c.id = m.cashbox_id
      WHERE m.workspace_id = ?
        AND COALESCE(TRIM(m.deleted_at), '') = ''
        AND (c.id IS NULL OR COALESCE(TRIM(c.deleted_at), '') <> '')
      ''',
      [ws],
    );
    final orphanCount = (orphanMoves.firstOrNull?['c'] as num?)?.toInt() ?? 0;
    if (orphanCount > 0) {
      anomalies.add('orphan_cashbox_moves=$orphanCount');
    }
    return CashboxLedgerInvariantReport(
      workspaceId: ws,
      cashboxesChecked: boxes.length,
      balancesByCashbox: balances,
      anomalies: anomalies,
    );
  }
}
