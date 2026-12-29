// خدمة دفتر الصندوق المستقلة (المرحلة 4).
//
// تعزل حسابات النقدية، التحويل الآمن بين العملات، التحويل بين الصناديق،
// والتحقق الرياضي من تطابق رصيد كل صندوق مع دفتر حركاته (cashbox_moves).
library;

import 'dart:math' as math;

import 'package:sqflite/sqflite.dart';

import '../../core/models.dart';
import '../repository.dart';

/// نتيجة فحص قراءة فقط لصندوق واحد ومطابقته مع دفتر حركاته (`cashbox_moves`).
class CashboxHealthItem {
  final int cashboxId;
  final String name;
  final String currency;
  final double openingBalance;
  final double movesNet;
  final double ledgerBalance;
  final bool isValid;
  final String note;

  const CashboxHealthItem({
    required this.cashboxId,
    required this.name,
    required this.currency,
    required this.openingBalance,
    required this.movesNet,
    required this.ledgerBalance,
    required this.isValid,
    this.note = '',
  });
}

/// تقرير تفصيلي قراءة فقط لصحة الصناديق والخزائن داخل المنشأة.
class CashboxDetailedHealthReport {
  final String workspaceId;
  final int cashboxesChecked;
  final int matchedCount;
  final int anomalyCount;
  final int orphanMovesCount;
  final int unlinkedCashflowTxCount;
  final List<CashboxHealthItem> items;
  final List<String> anomalies;

  const CashboxDetailedHealthReport({
    required this.workspaceId,
    required this.cashboxesChecked,
    required this.matchedCount,
    required this.anomalyCount,
    required this.orphanMovesCount,
    this.unlinkedCashflowTxCount = 0,
    required this.items,
    required this.anomalies,
  });

  bool get isValid => anomalies.isEmpty;

  CashboxLedgerInvariantReport toInvariantReport() =>
      CashboxLedgerInvariantReport(
        workspaceId: workspaceId,
        cashboxesChecked: cashboxesChecked,
        balancesByCashbox: {
          for (final it in items) it.cashboxId: it.ledgerBalance,
        },
        anomalies: anomalies,
      );
}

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

  /// فحص تفصيلي قراءة فقط 100% لجميع الصناديق النشطة وحركاتها.
  static Future<CashboxDetailedHealthReport> inspectDetailedHealth(
    DatabaseExecutor db, {
    required String workspaceId,
  }) async {
    final ws = workspaceId.trim().isEmpty ? 'default' : workspaceId.trim();
    final hasBoxes = (await db.rawQuery(
      "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'cashboxes' LIMIT 1",
    ))
        .isNotEmpty;
    if (!hasBoxes) {
      return CashboxDetailedHealthReport(
        workspaceId: ws,
        cashboxesChecked: 0,
        matchedCount: 0,
        anomalyCount: 0,
        orphanMovesCount: 0,
        items: const [],
        anomalies: const [],
      );
    }

    final hasMoves = (await db.rawQuery(
      "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'cashbox_moves' LIMIT 1",
    ))
        .isNotEmpty;

    final boxes = await db.query(
      'cashboxes',
      columns: const ['id', 'name', 'currency', 'opening_balance'],
      where: "workspace_id = ? AND COALESCE(TRIM(deleted_at), '') = ''",
      whereArgs: [ws],
      orderBy: 'is_main DESC, id ASC',
    );

    final netByBox = <int, double>{};
    final movesCountByBox = <int, int>{};
    var orphanCount = 0;
    if (hasMoves) {
      final grouped = await db.rawQuery(
        '''
        SELECT cashbox_id,
               COUNT(*) AS cnt,
               COALESCE(SUM(
                 CASE WHEN direction = 'in' THEN amount ELSE -amount END
               ), 0) AS net
        FROM cashbox_moves
        WHERE workspace_id = ?
          AND COALESCE(TRIM(deleted_at), '') = ''
        GROUP BY cashbox_id
        ''',
        [ws],
      );
      for (final g in grouped) {
        final cid = (g['cashbox_id'] as num?)?.toInt();
        if (cid == null) continue;
        movesCountByBox[cid] = (g['cnt'] as num?)?.toInt() ?? 0;
        netByBox[cid] = ((g['net'] as num?) ?? 0).toDouble();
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
      orphanCount = (orphanMoves.firstOrNull?['c'] as num?)?.toInt() ?? 0;
    }

    // التحقق المتقاطع مع جدول transactions: منع الإبلاغ الكاذب «سليمة (1 من 1)»
    // إذا كان الصندوق برصيد 0 وبدون أي حركات بينما توجد عمليات نقدية فعلية بنفس العملة.
    final cashflowTxByCur = <String, int>{};
    final hasTxTable = (await db.rawQuery(
      "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'transactions' LIMIT 1",
    ))
        .isNotEmpty;
    if (hasTxTable) {
      final txRows = await db.rawQuery(
        '''
        SELECT UPPER(COALESCE(NULLIF(TRIM(currency), ''), 'YER')) AS cur,
               COUNT(*) AS c
        FROM transactions
        WHERE workspace_id = ?
          AND COALESCE(TRIM(deleted_at), '') = ''
          AND LOWER(TRIM(type)) IN ('in', 'out', 'inflow', 'outflow', 'revenue', 'expense')
        GROUP BY UPPER(COALESCE(NULLIF(TRIM(currency), ''), 'YER'))
        ''',
        [ws],
      );
      for (final r in txRows) {
        final cur = '${r['cur'] ?? 'YER'}'.trim().toUpperCase();
        cashflowTxByCur[cur] = (r['c'] as num?)?.toInt() ?? 0;
      }
    }

    final totalMovesByCur = <String, int>{};
    final totalOpeningAbsByCur = <String, double>{};
    for (final b in boxes) {
      final id = (b['id'] as num).toInt();
      final cur = '${b['currency'] ?? 'YER'}'.trim().toUpperCase();
      final opening = ((b['opening_balance'] as num?) ?? 0).toDouble();
      totalMovesByCur[cur] =
          (totalMovesByCur[cur] ?? 0) + (movesCountByBox[id] ?? 0);
      totalOpeningAbsByCur[cur] =
          (totalOpeningAbsByCur[cur] ?? 0.0) + (opening.isFinite ? opening.abs() : 0.0);
    }

    final items = <CashboxHealthItem>[];
    final anomalies = <String>[];
    var matchedCount = 0;
    var anomalyCount = 0;
    var unlinkedCashflowTxCount = 0;
    final countedUnlinkedCurs = <String>{};

    for (final b in boxes) {
      final id = (b['id'] as num).toInt();
      final name = '${b['name'] ?? 'صندوق #$id'}';
      final currency = '${b['currency'] ?? 'YER'}'.trim().toUpperCase();
      final opening = ((b['opening_balance'] as num?) ?? 0).toDouble();
      final movesNet = netByBox[id] ?? 0.0;
      final ledgerBal = opening + movesNet;
      final finiteOk =
          opening.isFinite && movesNet.isFinite && ledgerBal.isFinite;
      final curTxCount = cashflowTxByCur[currency] ?? 0;
      final curMovesCount = totalMovesByCur[currency] ?? 0;
      final curOpeningAbs = totalOpeningAbsByCur[currency] ?? 0.0;
      final missingMovesForTx =
          finiteOk && curTxCount > 0 && curMovesCount == 0 && curOpeningAbs == 0.0;
      final valid = finiteOk && !missingMovesForTx;
      final note = !finiteOk
          ? 'رصيد غير صالح رياضياً'
          : missingMovesForTx
              ? 'لا توجد حركات صندوق مقابل $curTxCount عملية نقدية ($currency) — تحقق من مزامنة دفتر الصندوق'
              : '';
      if (valid) {
        matchedCount++;
      } else {
        anomalyCount++;
        if (!finiteOk) {
          anomalies.add('cashbox=$id non_finite_balance=$ledgerBal');
        } else {
          if (countedUnlinkedCurs.add(currency)) {
            unlinkedCashflowTxCount += curTxCount;
          }
          anomalies.add(
            'cashbox=$id missing_cashbox_moves_vs_transactions=$curTxCount($currency)',
          );
        }
      }
      items.add(
        CashboxHealthItem(
          cashboxId: id,
          name: name,
          currency: currency,
          openingBalance: opening,
          movesNet: movesNet,
          ledgerBalance: ledgerBal,
          isValid: valid,
          note: note,
        ),
      );
    }

    if (orphanCount > 0) {
      anomalyCount += orphanCount;
      anomalies.add('orphan_cashbox_moves=$orphanCount');
    }

    return CashboxDetailedHealthReport(
      workspaceId: ws,
      cashboxesChecked: boxes.length,
      matchedCount: matchedCount,
      anomalyCount: anomalyCount,
      orphanMovesCount: orphanCount,
      unlinkedCashflowTxCount: unlinkedCashflowTxCount,
      items: items,
      anomalies: anomalies,
    );
  }

  /// فحص سلامة أرصدة جميع الصناديق النشطة داخل المنشأة (خلوها من NaN/Infinity/حركات يتيمة).
  static Future<CashboxLedgerInvariantReport> verifyCashboxInvariants(
    DatabaseExecutor db, {
    required String workspaceId,
  }) async {
    final detailed = await inspectDetailedHealth(db, workspaceId: workspaceId);
    return detailed.toInvariantReport();
  }
}
