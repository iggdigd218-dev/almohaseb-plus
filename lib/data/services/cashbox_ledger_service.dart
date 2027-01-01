// خدمة دفتر الصندوق المستقلة (المرحلة 4).
//
// تعزل حسابات النقدية، التحويل الآمن بين العملات، التحويل بين الصناديق،
// والتحقق الرياضي من تطابق رصيد كل صندوق مع دفتر حركاته (cashbox_moves)،
// إضافةً إلى معاينة وإعادة بناء دفتر الصندوق بأمان (Dry-Run + Safety Snapshot).
library;

import 'dart:io';
import 'dart:math' as math;

import 'package:sqflite/sqflite.dart';

import '../../core/accounting.dart';
import '../../core/currency_math.dart';
import '../../core/database.dart';
import '../../core/format.dart';
import '../../core/ids.dart';
import '../../core/models.dart';
import '../backup_engine.dart';
import '../repository.dart';
import '../sync/operation.dart';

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

/// ملخص أثر إعادة بناء دفتر الصندوق لعملة واحدة قبل التطبيق الفعلي.
class CashboxCurrencyRecoveryDelta {
  final String currency;
  final int inflowCount;
  final double inflowTotal;
  final int outflowCount;
  final double outflowTotal;

  const CashboxCurrencyRecoveryDelta({
    required this.currency,
    required this.inflowCount,
    required this.inflowTotal,
    required this.outflowCount,
    required this.outflowTotal,
  });

  double get netDelta => inflowTotal - outflowTotal;
}

/// معاينة قراءة فقط (Dry-Run) قبل إعادة بناء دفتر الصندوق وإصلاح الحركات اليتيمة.
class CashboxRecoveryPreview {
  final String workspaceId;
  final int orphanMovesCount;
  final List<int> orphanMoveIds;
  final int unlinkedTxCount;
  final List<int> unlinkedTxIds;
  final int? targetMainCashboxId;
  final String targetMainCashboxName;
  final List<CashboxCurrencyRecoveryDelta> deltasByCurrency;

  const CashboxRecoveryPreview({
    required this.workspaceId,
    required this.orphanMovesCount,
    required this.orphanMoveIds,
    required this.unlinkedTxCount,
    required this.unlinkedTxIds,
    required this.targetMainCashboxId,
    required this.targetMainCashboxName,
    required this.deltasByCurrency,
  });

  bool get canRepair => targetMainCashboxId != null;
  bool get hasWork =>
      canRepair && (orphanMovesCount > 0 || unlinkedTxCount > 0);
}

/// نتيجة تنفيذ استعادة دفتر الصندوق بأمان.
class CashboxRecoveryResult {
  final int repairedOrphanMoves;
  final int createdMovesCount;
  final File? safetySnapshotFile;

  const CashboxRecoveryResult({
    required this.repairedOrphanMoves,
    required this.createdMovesCount,
    this.safetySnapshotFile,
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

  static final Set<String> _activeAutoReconciles = <String>{};

  static String _normWs(String workspaceId) =>
      workspaceId.trim().isEmpty ? 'default' : workspaceId.trim();

  static Future<bool> _hasTable(DatabaseExecutor db, String table) async {
    final rows = await db.rawQuery(
      "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ? LIMIT 1",
      [table],
    );
    return rows.isNotEmpty;
  }

  static String? _directionForTxType(String rawType) {
    final t = rawType.trim().toLowerCase();
    switch (t) {
      case 'in':
      case 'inflow':
      case 'revenue':
        return 'in';
      case 'out':
      case 'outflow':
      case 'expense':
        return 'out';
      default:
        return null;
    }
  }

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
    final ws = _normWs(workspaceId);
    final cbRows = await db.query(
      'cashboxes',
      columns: const ['opening_balance'],
      where:
          "id = ? AND COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ? AND COALESCE(TRIM(deleted_at), '') = ''",
      whereArgs: [cashboxId, ws, ws],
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
      WHERE COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ?
        AND cashbox_id = ?
        AND COALESCE(TRIM(deleted_at), '') = ''
      ''',
      [ws, ws, cashboxId],
    );
    final net = ((sumRows.firstOrNull?['net'] as num?) ?? 0).toDouble();
    return opening + net;
  }

  /// معاينة قراءة فقط 100% للعمليات النقدية التي تفتقد حركات صندوق والحركات اليتيمة.
  static Future<CashboxRecoveryPreview> previewRecovery(
    DatabaseExecutor db, {
    required String workspaceId,
  }) async {
    final ws = _normWs(workspaceId);
    if (!await _hasTable(db, 'cashboxes') ||
        !await _hasTable(db, 'cashbox_moves')) {
      return CashboxRecoveryPreview(
        workspaceId: ws,
        orphanMovesCount: 0,
        orphanMoveIds: const [],
        unlinkedTxCount: 0,
        unlinkedTxIds: const [],
        targetMainCashboxId: null,
        targetMainCashboxName: '',
        deltasByCurrency: const [],
      );
    }

    final boxes = await db.query(
      'cashboxes',
      columns: const ['id', 'name', 'currency', 'is_main', 'active'],
      where:
          "COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ? AND COALESCE(TRIM(deleted_at), '') = '' AND COALESCE(active, 1) = 1",
      whereArgs: [ws, ws],
      orderBy: 'is_main DESC, id ASC',
    );
    final canonId = AppDatabase.canonicalMainCashboxIdForWorkspace(ws);
    int? targetMainId;
    var targetMainName = '';
    for (final b in boxes) {
      final bid = (b['id'] as num?)?.toInt();
      if (bid == null || bid <= 0) continue;
      if (bid == canonId) {
        targetMainId = bid;
        targetMainName = '${b['name'] ?? 'الصندوق الرئيسي'}'.trim();
        break;
      }
      if (targetMainId == null && ((b['is_main'] as num?)?.toInt() ?? 0) == 1) {
        targetMainId = bid;
        targetMainName = '${b['name'] ?? 'الصندوق الرئيسي'}'.trim();
      }
    }
    if (targetMainId == null && boxes.isNotEmpty) {
      targetMainId = (boxes.first['id'] as num?)?.toInt();
      targetMainName = '${boxes.first['name'] ?? 'الصندوق الرئيسي'}'.trim();
    }

    final orphanRows = await db.rawQuery(
      '''
      SELECT m.id
      FROM cashbox_moves m
      LEFT JOIN cashboxes c ON c.id = m.cashbox_id
      WHERE COALESCE(NULLIF(TRIM(m.workspace_id), ''), ?) = ?
        AND COALESCE(TRIM(m.deleted_at), '') = ''
        AND (
          c.id IS NULL
          OR COALESCE(TRIM(c.deleted_at), '') <> ''
          OR COALESCE(TRIM(m.workspace_id), '') = ''
        )
      ORDER BY m.id ASC
      ''',
      [ws, ws],
    );
    final orphanIds = <int>[
      for (final r in orphanRows)
        if ((r['id'] as num?)?.toInt() != null) (r['id'] as num).toInt(),
    ];

    final unlinkedTxIds = <int>[];
    final inflowCountByCur = <String, int>{};
    final inflowTotalByCur = <String, double>{};
    final outflowCountByCur = <String, int>{};
    final outflowTotalByCur = <String, double>{};

    if (await _hasTable(db, 'transactions')) {
      final unlinkedRows = await db.rawQuery(
        '''
        SELECT t.id, t.type, t.amount, t.currency
        FROM transactions t
        WHERE COALESCE(NULLIF(TRIM(t.workspace_id), ''), ?) = ?
          AND COALESCE(TRIM(t.deleted_at), '') = ''
          AND LOWER(TRIM(COALESCE(t.status, 'done'))) <> 'cancelled'
          AND t.amount > 0
          AND LOWER(TRIM(t.type)) IN ('in', 'out', 'inflow', 'outflow', 'revenue', 'expense')
          AND NOT EXISTS (
            SELECT 1 FROM cashbox_moves m
            WHERE m.tx_id = t.id
              AND COALESCE(NULLIF(TRIM(m.workspace_id), ''), ?) = ?
              AND COALESCE(TRIM(m.deleted_at), '') = ''
          )
        ORDER BY t.date ASC, t.id ASC
        ''',
        [ws, ws, ws, ws],
      );
      for (final r in unlinkedRows) {
        final tid = (r['id'] as num?)?.toInt();
        final dir = _directionForTxType('${r['type'] ?? ''}');
        final amt = ((r['amount'] as num?) ?? 0.0).toDouble();
        if (tid == null || tid <= 0 || dir == null || !amt.isFinite || amt <= 0) {
          continue;
        }
        final cur = '${r['currency'] ?? 'YER'}'.trim().isEmpty
            ? 'YER'
            : '${r['currency']}'.trim().toUpperCase();
        unlinkedTxIds.add(tid);
        if (dir == 'in') {
          inflowCountByCur[cur] = (inflowCountByCur[cur] ?? 0) + 1;
          inflowTotalByCur[cur] = (inflowTotalByCur[cur] ?? 0.0) + amt;
        } else {
          outflowCountByCur[cur] = (outflowCountByCur[cur] ?? 0) + 1;
          outflowTotalByCur[cur] = (outflowTotalByCur[cur] ?? 0.0) + amt;
        }
      }
    }

    final currencies = <String>{
      ...inflowCountByCur.keys,
      ...outflowCountByCur.keys,
    }.toList()
      ..sort();
    final deltas = <CashboxCurrencyRecoveryDelta>[
      for (final c in currencies)
        CashboxCurrencyRecoveryDelta(
          currency: c,
          inflowCount: inflowCountByCur[c] ?? 0,
          inflowTotal: inflowTotalByCur[c] ?? 0.0,
          outflowCount: outflowCountByCur[c] ?? 0,
          outflowTotal: outflowTotalByCur[c] ?? 0.0,
        ),
    ];

    return CashboxRecoveryPreview(
      workspaceId: ws,
      orphanMovesCount: orphanIds.length,
      orphanMoveIds: orphanIds,
      unlinkedTxCount: unlinkedTxIds.length,
      unlinkedTxIds: unlinkedTxIds,
      targetMainCashboxId: targetMainId,
      targetMainCashboxName: targetMainName,
      deltasByCurrency: deltas,
    );
  }

  static Future<CashboxRecoveryPreview> previewRepo(Repo repo) async {
    final db = await repo.database;
    return previewRecovery(db, workspaceId: repo.requireWorkspaceId);
  }

  /// مطابقة ومزامنة تلقائية فورية لدفتر الصندوق (Idempotent بدون تجميد الواجهة أو إعادة حساب صامتة مدمّرة).
  /// - تتحقق بقراءة سريعة أولاً ولا تفتح معاملة كتابة إلا عند وجود حركات يتيمة أو عمليات نقدية غير مربوطة فعلاً.
  /// - تمنع التشغيل المتزامن لنفس المنشأة عبر قفل ذاكري `_activeAutoReconciles`.
  /// - ترفع الحركات المستردة للأقران عندما يكون الجهاز مستقلاً أو مالك المنشأة (بينما تُصلح محلياً فوراً لدى العضو).
  static Future<CashboxRecoveryResult> autoReconcileWorkspace(
    Repo repo, {
    bool syncToPeers = true,
  }) async {
    if (repo.isVisitMode) {
      return const CashboxRecoveryResult(
        repairedOrphanMoves: 0,
        createdMovesCount: 0,
      );
    }
    final ws = _normWs(repo.requireWorkspaceId);
    if (!_activeAutoReconciles.add(ws)) {
      return const CashboxRecoveryResult(
        repairedOrphanMoves: 0,
        createdMovesCount: 0,
      );
    }
    try {
      final db = await repo.database;
      final preview = await previewRecovery(db, workspaceId: ws);
      if (!preview.hasWork) {
        return const CashboxRecoveryResult(
          repairedOrphanMoves: 0,
          createdMovesCount: 0,
        );
      }
      var shouldQueueSync = false;
      if (syncToPeers && repo.hasDeviceId) {
        final mode = (await repo.workspaceMode()).trim().toLowerCase();
        shouldQueueSync = mode == 'standalone' || await repo.isWorkspaceOwner();
      }
      return await _runRecoveryTransaction(
        repo,
        db,
        workspaceId: ws,
        syncToPeers: shouldQueueSync,
        isAuto: true,
      );
    } finally {
      _activeAutoReconciles.remove(ws);
    }
  }

  /// تنفيذ إعادة بناء حركات الصندوق المفقودة وإصلاح الحركات اليتيمة بأمان (Idempotent):
  /// - يتطلب تأكيد المالك صراحةً والخروج من وضع الزيارة.
  /// - ينشئ لقطة أمان مسبقة قبل الكتابة عبر `BackupEngine.createSafetySnapshotBeforeRestore`.
  /// - يربط الحركات اليتيمة بالصندوق الرئيسي ويولد حركات الصندوق للعمليات النقدية غير المرتبطة.
  static Future<CashboxRecoveryResult> executeRecovery(
    Repo repo, {
    required bool ownerConfirmed,
    Directory? safetySnapshotDir,
    Future<void> Function()? onBeforeApply,
  }) async {
    if (!ownerConfirmed) {
      return const CashboxRecoveryResult(
        repairedOrphanMoves: 0,
        createdMovesCount: 0,
      );
    }
    if (repo.isVisitMode) {
      throw StateError('وضع الزيارة للمعاينة فقط — أنهِ الزيارة قبل الإصلاح.');
    }
    final isOwner = await repo.isWorkspaceOwner();
    if (!isOwner) {
      throw StateError(
        'إعادة بناء دفتر الصندوق وإصلاح الحركات محصور بحساب المالك/المدير فقط.',
      );
    }

    final db = await repo.database;
    final ws = _normWs(repo.requireWorkspaceId);
    final initialPreview = await previewRecovery(db, workspaceId: ws);
    if (!initialPreview.hasWork) {
      return const CashboxRecoveryResult(
        repairedOrphanMoves: 0,
        createdMovesCount: 0,
      );
    }

    File? snapshotFile;
    if (onBeforeApply != null) {
      await onBeforeApply();
    } else {
      snapshotFile = await BackupEngine.createSafetySnapshotBeforeRestore(
        repo,
        targetDir: safetySnapshotDir,
      );
    }

    return _runRecoveryTransaction(
      repo,
      db,
      workspaceId: ws,
      syncToPeers: repo.hasDeviceId,
      isAuto: false,
      safetySnapshotFile: snapshotFile,
    );
  }

  static Future<CashboxRecoveryResult> _runRecoveryTransaction(
    Repo repo,
    Database db, {
    required String workspaceId,
    required bool syncToPeers,
    required bool isAuto,
    File? safetySnapshotFile,
  }) async {
    final ws = _normWs(workspaceId);
    var repairedOrphans = 0;
    var createdMoves = 0;
    final nowIso = DateTime.now().toIso8601String();
    final deviceId = (repo.deviceId ?? '').trim();

    await db.transaction((txn) async {
      final canonId = await AppDatabase.consolidateLegacyMainCashbox(
        txn,
        workspaceId: ws,
        allowCreateCanonical: false,
      );

      final boxRows = await txn.query(
        'cashboxes',
        columns: const ['id', 'currency', 'is_main', 'active'],
        where:
            "COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ? AND COALESCE(TRIM(deleted_at), '') = '' AND COALESCE(active, 1) = 1",
        whereArgs: [ws, ws],
        orderBy: 'is_main DESC, id ASC',
      );
      if (boxRows.isEmpty) return;

      final activeBoxById = <int, String>{};
      int? mainBoxId = canonId;
      for (final b in boxRows) {
        final bid = (b['id'] as num?)?.toInt();
        if (bid == null || bid <= 0) continue;
        final bCur = '${b['currency'] ?? 'YER'}'.trim().isEmpty
            ? 'YER'
            : '${b['currency']}'.trim().toUpperCase();
        activeBoxById[bid] = bCur;
        if (mainBoxId == null || !activeBoxById.containsKey(mainBoxId)) {
          if (((b['is_main'] as num?)?.toInt() ?? 0) == 1) {
            mainBoxId = bid;
          }
        }
      }
      mainBoxId = (mainBoxId != null && activeBoxById.containsKey(mainBoxId))
          ? mainBoxId
          : activeBoxById.keys.first;

      // 1) إصلاح حركات الصندوق اليتيمة أو ذات workspace_id الفارغ.
      final orphanRows = await txn.rawQuery(
        '''
        SELECT m.id, m.cashbox_id, m.workspace_id, c.id AS cb_exists, c.deleted_at AS cb_deleted_at
        FROM cashbox_moves m
        LEFT JOIN cashboxes c ON c.id = m.cashbox_id
        WHERE COALESCE(NULLIF(TRIM(m.workspace_id), ''), ?) = ?
          AND COALESCE(TRIM(m.deleted_at), '') = ''
          AND (
            c.id IS NULL
            OR COALESCE(TRIM(c.deleted_at), '') <> ''
            OR COALESCE(TRIM(m.workspace_id), '') = ''
          )
        ORDER BY m.id ASC
        ''',
        [ws, ws],
      );
      for (final r in orphanRows) {
        final mid = (r['id'] as num?)?.toInt();
        if (mid == null || mid <= 0) continue;
        final curCbId = (r['cashbox_id'] as num?)?.toInt();
        final cbMissing = r['cb_exists'] == null ||
            '${r['cb_deleted_at'] ?? ''}'.trim().isNotEmpty ||
            curCbId == null ||
            !activeBoxById.containsKey(curCbId);
        final nextCbId = cbMissing ? mainBoxId : curCbId;
        final updated = await txn.update(
          'cashbox_moves',
          {
            'cashbox_id': nextCbId,
            'workspace_id': ws,
            'updated_at': nowIso,
          },
          where: "id = ? AND COALESCE(TRIM(deleted_at), '') = ''",
          whereArgs: [mid],
        );
        if (updated > 0) {
          repairedOrphans += updated;
          if (syncToPeers && repo.hasDeviceId) {
            final full = await txn.query(
              'cashbox_moves',
              where: 'id = ?',
              whereArgs: [mid],
              limit: 1,
            );
            if (full.isNotEmpty) {
              await repo.queueOperation(
                entityType: EntityKind.cashboxMove,
                entityId: '$mid',
                opType: OpKind.update,
                payload: {
                  ...Map<String, Object?>.from(full.first),
                  '__from_cashbox_recovery': 1,
                },
                executor: txn,
              );
            }
          }
        }
      }

      // 2) تحميل أسعار الصرف والكسور العشرية للعملات لتوليد الحركات المفقودة بدقة.
      final rates = <String, double>{
        for (final c in kDefaultCurrencies)
          c.code.trim().toUpperCase():
              (c.rate.isFinite && c.rate > 0) ? c.rate : 1.0,
      };
      final decimalsByCur = <String, int>{
        for (final c in kDefaultCurrencies)
          c.code.trim().toUpperCase(): c.decimal,
      };
      final curRows = await txn.query(
        'currencies',
        columns: const ['code', 'rate', 'decimal'],
        where: "COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ?",
        whereArgs: [ws, ws],
      );
      for (final c in curRows) {
        final code = '${c['code'] ?? ''}'.trim().toUpperCase();
        final rate = (c['rate'] as num?)?.toDouble();
        final dec = (c['decimal'] as num?)?.toInt();
        if (code.isNotEmpty) {
          if (rate != null && rate.isFinite && rate > 0) {
            rates[code] = rate;
          }
          if (dec != null && dec >= 0) {
            decimalsByCur[code] = dec;
          }
        }
      }

      int resolveTargetBoxForTx(int? explicitCbId, String txCur) {
        if (explicitCbId != null && activeBoxById.containsKey(explicitCbId)) {
          return explicitCbId;
        }
        if (activeBoxById[mainBoxId] == txCur) {
          return mainBoxId!;
        }
        for (final b in boxRows) {
          final bid = (b['id'] as num?)?.toInt();
          if (bid != null && activeBoxById[bid] == txCur) {
            return bid;
          }
        }
        return mainBoxId!;
      }

      // 3) استرجاع العمليات النقدية غير المرتبطة بأي حركة صندوق فعّالة.
      final unlinkedTxRows = await txn.rawQuery(
        '''
        SELECT t.id, t.type, t.amount, t.currency, t.rate, t.cashbox_id,
               t.description, t.doc_kind, t.shift_id, t.created_by_user_id, t.date
        FROM transactions t
        WHERE COALESCE(NULLIF(TRIM(t.workspace_id), ''), ?) = ?
          AND COALESCE(TRIM(t.deleted_at), '') = ''
          AND LOWER(TRIM(COALESCE(t.status, 'done'))) <> 'cancelled'
          AND t.amount > 0
          AND LOWER(TRIM(t.type)) IN ('in', 'out', 'inflow', 'outflow', 'revenue', 'expense')
          AND NOT EXISTS (
            SELECT 1 FROM cashbox_moves m
            WHERE m.tx_id = t.id
              AND COALESCE(NULLIF(TRIM(m.workspace_id), ''), ?) = ?
              AND COALESCE(TRIM(m.deleted_at), '') = ''
          )
        ORDER BY t.date ASC, t.id ASC
        ''',
        [ws, ws, ws, ws],
      );

      final handledTxIds = <int>{};
      for (final tx in unlinkedTxRows) {
        final txId = (tx['id'] as num?)?.toInt();
        final dir = _directionForTxType('${tx['type'] ?? ''}');
        final rawAmt = ((tx['amount'] as num?) ?? 0.0).toDouble();
        if (txId == null ||
            txId <= 0 ||
            !handledTxIds.add(txId) ||
            dir == null ||
            !rawAmt.isFinite ||
            rawAmt <= 0) {
          continue;
        }
        final existingForTx = await txn.query(
          'cashbox_moves',
          columns: const ['id'],
          where:
              "COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ? AND tx_id = ? AND COALESCE(TRIM(deleted_at), '') = ''",
          whereArgs: [ws, ws, txId],
          limit: 1,
        );
        if (existingForTx.isNotEmpty) continue;

        final txCurRaw = '${tx['currency'] ?? 'YER'}'.trim();
        final txCur = txCurRaw.isEmpty ? 'YER' : txCurRaw.toUpperCase();
        final txRate = ((tx['rate'] as num?) ?? 1.0).toDouble();
        final explicitCb = (tx['cashbox_id'] as num?)?.toInt();
        final targetCbId = resolveTargetBoxForTx(explicitCb, txCur);
        final cbCur = activeBoxById[targetCbId] ?? txCur;
        final cbDec = decimalsByCur[cbCur] ??
            CurrencyMath.decimalsOfCurrency(cbCur);

        final convertedAmt = txCur == cbCur
            ? Fmt.roundMoney(rawAmt, cbDec)
            : CurrencyMath.convertWithBaseRate(
                rawAmt,
                fromCurrency: txCur,
                toCurrency: cbCur,
                baseRates: rates,
                fromBaseRateOverride:
                    (txRate.isFinite && txRate > 0 && txRate != 1.0)
                        ? txRate
                        : null,
                targetDecimals: cbDec,
              );
        if (!convertedAmt.isFinite || convertedAmt <= 0) continue;

        final moveId = newGlobalId();
        final docKind = '${tx['doc_kind'] ?? ''}'.trim();
        final refKind = docKind.isNotEmpty ? docKind : 'tx';
        final rawDesc = '${tx['description'] ?? ''}'.trim();
        final moveDate = '${tx['date'] ?? ''}'.trim().isEmpty
            ? nowIso
            : '${tx['date']}'.trim();
        final moveRow = <String, Object?>{
          'id': moveId,
          'workspace_id': ws,
          'cashbox_id': targetCbId,
          'direction': dir,
          'amount': convertedAmt,
          'currency': cbCur,
          'tx_id': txId,
          if (tx['shift_id'] != null) 'shift_id': tx['shift_id'],
          'ref_kind': refKind,
          'description': rawDesc.isNotEmpty
              ? rawDesc
              : (dir == 'in'
                  ? 'مقبوض نقدي مستعاد #$txId'
                  : 'مصروف نقدي مستعاد #$txId'),
          'device_id': deviceId,
          if (tx['created_by_user_id'] != null)
            'created_by_user_id': tx['created_by_user_id'],
          'date': moveDate,
          'deleted_at': '',
          'created_at': nowIso,
          'updated_at': nowIso,
        };
        await txn.insert('cashbox_moves', moveRow);
        if (explicitCb == null || explicitCb != targetCbId) {
          await txn.update(
            'transactions',
            {'cashbox_id': targetCbId},
            where: 'id = ?',
            whereArgs: [txId],
          );
        }
        createdMoves++;
        if (syncToPeers && repo.hasDeviceId) {
          await repo.queueOperation(
            entityType: EntityKind.cashboxMove,
            entityId: '$moveId',
            opType: OpKind.create,
            payload: {
              ...moveRow,
              '__from_cashbox_recovery': 1,
            },
            executor: txn,
          );
        }
      }

      if (repairedOrphans > 0 || createdMoves > 0) {
        final actionMsg = isAuto
            ? 'مطابقة ومزامنة تلقائية لدفتر الصندوق: ربط $createdMoves عملية وإصلاح $repairedOrphans حركة'
            : 'إعادة بناء دفتر الصندوق: إنشاء $createdMoves حركة وإصلاح $repairedOrphans حركة يتيمة';
        await repo.logActivityTx(
          txn,
          actionMsg,
          'cashbox',
          '$mainBoxId',
        );
      }
    });

    return CashboxRecoveryResult(
      repairedOrphanMoves: repairedOrphans,
      createdMovesCount: createdMoves,
      safetySnapshotFile: safetySnapshotFile,
    );
  }

  /// فحص تفصيلي قراءة فقط 100% لجميع الصناديق النشطة وحركاتها.
  static Future<CashboxDetailedHealthReport> inspectDetailedHealth(
    DatabaseExecutor db, {
    required String workspaceId,
  }) async {
    final ws = _normWs(workspaceId);
    final hasBoxes = await _hasTable(db, 'cashboxes');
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

    final hasMoves = await _hasTable(db, 'cashbox_moves');

    final boxes = await db.query(
      'cashboxes',
      columns: const ['id', 'name', 'currency', 'opening_balance', 'is_main'],
      where:
          "COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ? AND COALESCE(TRIM(deleted_at), '') = ''",
      whereArgs: [ws, ws],
      orderBy: 'is_main DESC, id ASC',
    );

    final netByBox = <int, double>{};
    var orphanCount = 0;
    if (hasMoves) {
      final grouped = await db.rawQuery(
        '''
        SELECT cashbox_id,
               COALESCE(SUM(
                 CASE WHEN direction = 'in' THEN amount ELSE -amount END
               ), 0) AS net
        FROM cashbox_moves
        WHERE COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ?
          AND COALESCE(TRIM(deleted_at), '') = ''
        GROUP BY cashbox_id
        ''',
        [ws, ws],
      );
      for (final g in grouped) {
        final cid = (g['cashbox_id'] as num?)?.toInt();
        if (cid == null) continue;
        netByBox[cid] = ((g['net'] as num?) ?? 0).toDouble();
      }

      final orphanMoves = await db.rawQuery(
        '''
        SELECT COUNT(*) AS c
        FROM cashbox_moves m
        LEFT JOIN cashboxes c ON c.id = m.cashbox_id
        WHERE COALESCE(NULLIF(TRIM(m.workspace_id), ''), ?) = ?
          AND COALESCE(TRIM(m.deleted_at), '') = ''
          AND (
            c.id IS NULL
            OR COALESCE(TRIM(c.deleted_at), '') <> ''
            OR COALESCE(TRIM(m.workspace_id), '') = ''
          )
        ''',
        [ws, ws],
      );
      orphanCount = (orphanMoves.firstOrNull?['c'] as num?)?.toInt() ?? 0;
    }

    // التحقق المتقاطع الدقيق: حساب العمليات النقدية النشطة التي تفتقد سجل `cashbox_moves`
    // مباشرةً (حتى لو وُجدت عمليات أحدث تمت بعد الصفر).
    final unlinkedTxByCur = <String, int>{};
    final hasTxTable = await _hasTable(db, 'transactions');
    if (hasTxTable && hasMoves) {
      final txRows = await db.rawQuery(
        '''
        SELECT UPPER(COALESCE(NULLIF(TRIM(t.currency), ''), 'YER')) AS cur,
               COUNT(*) AS c
        FROM transactions t
        WHERE COALESCE(NULLIF(TRIM(t.workspace_id), ''), ?) = ?
          AND COALESCE(TRIM(t.deleted_at), '') = ''
          AND LOWER(TRIM(COALESCE(t.status, 'done'))) <> 'cancelled'
          AND t.amount > 0
          AND LOWER(TRIM(t.type)) IN ('in', 'out', 'inflow', 'outflow', 'revenue', 'expense')
          AND NOT EXISTS (
            SELECT 1 FROM cashbox_moves m
            WHERE m.tx_id = t.id
              AND COALESCE(NULLIF(TRIM(m.workspace_id), ''), ?) = ?
              AND COALESCE(TRIM(m.deleted_at), '') = ''
          )
        GROUP BY UPPER(COALESCE(NULLIF(TRIM(t.currency), ''), 'YER'))
        ''',
        [ws, ws, ws, ws],
      );
      for (final r in txRows) {
        final cur = '${r['cur'] ?? 'YER'}'.trim().toUpperCase();
        unlinkedTxByCur[cur] = (r['c'] as num?)?.toInt() ?? 0;
      }
    }

    final boxCurrencies = <String>{
      for (final b in boxes)
        ('${b['currency'] ?? 'YER'}'.trim().isEmpty
                ? 'YER'
                : '${b['currency']}')
            .trim()
            .toUpperCase(),
    };
    final orphanCurTxEntries = unlinkedTxByCur.entries
        .where((e) => !boxCurrencies.contains(e.key) && e.value > 0)
        .toList();
    final mainIndex = boxes.indexWhere(
      (b) => ((b['is_main'] as num?)?.toInt() ?? 0) == 1,
    );
    final fallbackBoxIdx = mainIndex >= 0 ? mainIndex : 0;

    final items = <CashboxHealthItem>[];
    final anomalies = <String>[];
    var matchedCount = 0;
    var anomalyCount = 0;
    var unlinkedCashflowTxCount = 0;
    final countedUnlinkedCurs = <String>{};

    for (var i = 0; i < boxes.length; i++) {
      final b = boxes[i];
      final id = (b['id'] as num).toInt();
      final name = '${b['name'] ?? 'صندوق #$id'}';
      final currencyRaw = '${b['currency'] ?? 'YER'}'.trim();
      final currency = currencyRaw.isEmpty ? 'YER' : currencyRaw.toUpperCase();
      final opening = ((b['opening_balance'] as num?) ?? 0).toDouble();
      final movesNet = netByBox[id] ?? 0.0;
      final ledgerBal = opening + movesNet;
      final finiteOk =
          opening.isFinite && movesNet.isFinite && ledgerBal.isFinite;
      final sameCurUnlinked = unlinkedTxByCur[currency] ?? 0;
      final extraUnlinked = i == fallbackBoxIdx
          ? orphanCurTxEntries.fold<int>(0, (s, e) => s + e.value)
          : 0;
      final curUnlinkedCount = sameCurUnlinked + extraUnlinked;
      final missingMovesForTx = finiteOk && curUnlinkedCount > 0;
      final valid = finiteOk && !missingMovesForTx;
      final note = !finiteOk
          ? 'رصيد غير صالح رياضياً'
          : missingMovesForTx
              ? 'توجد $curUnlinkedCount عملية نقدية بلا حركة في دفتر الصندوق — استخدم «إعادة بناء دفتر الصندوق»'
              : '';
      if (valid) {
        matchedCount++;
      } else {
        anomalyCount++;
        if (!finiteOk) {
          anomalies.add('cashbox=$id non_finite_balance=$ledgerBal');
        } else {
          if (sameCurUnlinked > 0 && countedUnlinkedCurs.add(currency)) {
            unlinkedCashflowTxCount += sameCurUnlinked;
            anomalies.add(
              'cashbox=$id missing_cashbox_moves_vs_transactions=$sameCurUnlinked($currency)',
            );
          }
          if (i == fallbackBoxIdx) {
            for (final oe in orphanCurTxEntries) {
              if (countedUnlinkedCurs.add(oe.key)) {
                unlinkedCashflowTxCount += oe.value;
                anomalies.add(
                  'cashbox=$id missing_cashbox_moves_vs_transactions=${oe.value}(${oe.key})',
                );
              }
            }
          }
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
