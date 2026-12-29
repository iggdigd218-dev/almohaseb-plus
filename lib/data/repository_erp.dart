part of 'repository.dart';

/// ══════════════════════════════════════════════════════════════════════════════
/// توسعة الـ Repo لوحدات النظام المتكاملة (v35):
///   1) الصناديق والخزائن والمصروفات التشغيلية (Cashboxes & Expense Categories)
///   2) تعدد المخازن والتحويلات المخزنية (Multi-Warehouse & Stock Transfers)
///   3) الموظفون والرواتب والسلف (Employees & Payroll Ledger)
/// ══════════════════════════════════════════════════════════════════════════════
/// صف تفصيلي لعملية مصروف داخل شاشة «المصروفات التشغيلية».
typedef ExpenseBreakdownDetail = ({
  int id,
  DateTime date,
  String type,
  double amount,
  String currency,
  double rate,
  double convertedAmount,
  String description,
  String reference,
  String cashierName,
  int? accountId,
  int? cashboxId,
  int? expenseCategoryId,
  String categoryLabel,
});

extension RepoErpExtension on Repo {
  Future<bool> _canViewMainTreasury() async {
    try {
      final scope = await totalsScopeContext();
      return scope.isManagerScope;
    } catch (_) {
      return false;
    }
  }

  Future<Map<String, double>> _loadCurrencyRatesInEx(DatabaseExecutor ex) async {
    final rates = <String, double>{
      for (final c in kDefaultCurrencies)
        c.code.trim().toUpperCase():
            (c.rate.isFinite && c.rate > 0) ? c.rate : 1.0,
    };
    try {
      final rows = await ex.query(
        'currencies',
        columns: const <String>['code', 'rate'],
        where: 'workspace_id = ?',
        whereArgs: [requireWorkspaceId],
      );
      for (final r in rows) {
        final code = '${r['code'] ?? ''}'.trim().toUpperCase();
        final rate = (r['rate'] as num?)?.toDouble() ?? 1.0;
        if (code.isNotEmpty && rate.isFinite && rate > 0) {
          rates[code] = rate;
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('erp.L39', e, stackTrace: st);
    }
    return rates;
  }

  double _convertMoneyWithRates(
    double amount, {
    required String fromCurrency,
    required String toCurrency,
    double? explicitPairRate,
    double? fromBaseRateOverride,
    bool forceDirectRate = false,
    required Map<String, double> rates,
  }) {
    final fromCode = fromCurrency.trim().toUpperCase();
    final toCode = toCurrency.trim().toUpperCase();
    if (fromCode.isEmpty || toCode.isEmpty || fromCode == toCode) {
      return amount;
    }
    // [FX-C1] سعر الصرف المُدخَل صراحةً في التحويل بين صندوقين هو معامل زوج مباشر (pairRate)
    // مثال: 100 USD × 3.75 = 375 SAR (ولا يُقسم على rates['SAR']).
    // [FIN-M1] إذا فعّل المستخدم التحويل اليدوي الصريح forceDirectRate (مثل 1:1)، نلتزم به مباشرةً.
    if (explicitPairRate != null &&
        explicitPairRate.isFinite &&
        explicitPairRate > 0 &&
        (forceDirectRate || explicitPairRate != 1.0)) {
      return CurrencyMath.convertWithPairRate(
        amount,
        pairRate: explicitPairRate,
      );
    }
    return CurrencyMath.convertWithBaseRate(
      amount,
      fromCurrency: fromCode,
      toCurrency: toCode,
      baseRates: rates,
      fromBaseRateOverride: fromBaseRateOverride,
    );
  }

  // ==================== 1) الصناديق والخزائن والمصروفات ====================

  /// يختار الصندوق الافتراضي الأنسب لحركة مالية بعملة معيّنة داخل معاملة نشطة.
  Future<int?> _resolveDefaultCashboxIdInTxn(
    DatabaseExecutor txn, {
    required String currency,
    String? payChannel,
  }) async {
    final cleanCur = currency.trim().toUpperCase();
    final cleanChannel = (payChannel ?? '').trim().toLowerCase();
    final dev = (_deviceId ?? '').trim();
    final rows = await txn.query(
      'cashboxes',
      where:
          "COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ? AND COALESCE(deleted_at,'') = '' AND COALESCE(active, 1) = 1",
      whereArgs: [requireWorkspaceId, requireWorkspaceId],
      orderBy: 'is_main DESC, id ASC',
    );
    if (rows.isEmpty) return null;

    // 0. إذا كانت العملية عبر قناة دفع إلكترونية، نتحقق أولاً من الصندوق المربوط بها صراحةً
    if (cleanChannel.isNotEmpty) {
      try {
        final st = await txn.query(
          'settings',
          columns: const <String>['value'],
          where: 'key = ?',
          whereArgs: ['cashbox.channel.$cleanChannel'],
          limit: 1,
        );
        if (st.isNotEmpty) {
          final mappedId = int.tryParse('${st.first['value'] ?? ''}'.trim());
          if (mappedId != null && mappedId > 0) {
            for (final r in rows) {
              if ((r['id'] as num?)?.toInt() == mappedId) {
                return mappedId;
              }
            }
          }
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('erp.L118', e, stackTrace: st);
      }
      // تفضيل صندوق بنكي/محفظة إلكترونية بنفس العملة عند عدم وجود ربط مخصص
      for (final r in rows) {
        final kindStr = '${r['kind'] ?? ''}'.trim().toLowerCase();
        final curStr = '${r['currency'] ?? ''}'.trim().toUpperCase();
        if ((kindStr == 'bank' || kindStr == 'wallet') && curStr == cleanCur) {
          return (r['id'] as num?)?.toInt();
        }
      }
    }

    // 1. صندوق/درج مخصص لهذا الجهاز بنفس العملة
    if (dev.isNotEmpty) {
      for (final r in rows) {
        if ('${r['device_id'] ?? ''}'.trim() == dev &&
            '${r['currency'] ?? ''}'.trim().toUpperCase() == cleanCur) {
          return (r['id'] as num?)?.toInt();
        }
      }
    }
    // 1.5 الصندوق الافتراضي المحدد في «إعدادات المحاسبة» بنفس العملة
    try {
      final st = await txn.query(
        'settings',
        columns: ['value'],
        where: 'key = ?',
        whereArgs: [kSettingDefaultCashboxId],
        limit: 1,
      );
      if (st.isNotEmpty) {
        final prefId = parseOptionalPositiveId('${st.first['value'] ?? ''}');
        if (prefId != null) {
          for (final r in rows) {
            if ((r['id'] as num?)?.toInt() == prefId &&
                '${r['currency'] ?? ''}'.trim().toUpperCase() == cleanCur) {
              return prefId;
            }
          }
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError(
        'erp.default_cashbox_setting',
        e,
        stackTrace: st,
      );
    }

    // 2. الصندوق الرئيسي الحتمي الموحّد أولاً ثم أي صندوق رئيسي بنفس العملة
    final canonicalCbId = AppDatabase.canonicalMainCashboxIdForWorkspace(
      requireWorkspaceId,
    );
    for (final r in rows) {
      if ((r['id'] as num?)?.toInt() == canonicalCbId &&
          '${r['currency'] ?? ''}'.trim().toUpperCase() == cleanCur) {
        return canonicalCbId;
      }
    }
    for (final r in rows) {
      if (((r['is_main'] as num?)?.toInt() ?? 0) == 1 &&
          '${r['currency'] ?? ''}'.trim().toUpperCase() == cleanCur) {
        return (r['id'] as num?)?.toInt();
      }
    }
    // 3. أي صندوق نشط بنفس العملة
    for (final r in rows) {
      if ('${r['currency'] ?? ''}'.trim().toUpperCase() == cleanCur) {
        return (r['id'] as num?)?.toInt();
      }
    }
    // 4. صندوق الجهاز أو الصندوق الرئيسي كاحتياط أخير (سيتم التحويل تلقائياً)
    if (dev.isNotEmpty) {
      for (final r in rows) {
        if ('${r['device_id'] ?? ''}'.trim() == dev) {
          return (r['id'] as num?)?.toInt();
        }
      }
    }
    return (rows.first['id'] as num?)?.toInt();
  }

  /// استرجاع معرّف الصندوق/الحساب البنكي المربوط بقناة دفع إلكترونية.
  Future<int?> paymentChannelCashboxId(String channel) async {
    final clean = channel.trim().toLowerCase();
    if (clean.isEmpty) return null;
    final raw = (await getSetting('cashbox.channel.$clean')) ?? '';
    final parsed = int.tryParse(raw.trim());
    return (parsed != null && parsed > 0) ? parsed : null;
  }

  /// ربط قناة دفع إلكترونية بصندوق أو حساب بنكي معيّن (أو مسح الربط عند تمرير null).
  Future<void> setPaymentChannelCashboxId(String channel, int? cashboxId) async {
    final clean = channel.trim().toLowerCase();
    if (clean.isEmpty) return;
    await setSetting(
      'cashbox.channel.$clean',
      (cashboxId != null && cashboxId > 0) ? '$cashboxId' : '',
    );
  }

  Future<bool> _allowNegativeCashbox(DatabaseExecutor ex) async {
    try {
      final rows = await ex.query(
        'settings',
        columns: const <String>['value'],
        where: "key = 'cashbox.allowNegative'",
        limit: 1,
      );
      if (rows.isNotEmpty) {
        return '${rows.first['value'] ?? ''}'.trim() == '1';
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('erp.L220', e, stackTrace: st);
    }
    return false;
  }

  Future<double> _cashboxCurrentBalanceInTxn(
    DatabaseExecutor txn,
    int cashboxId,
  ) async {
    final cbRows = await txn.query(
      'cashboxes',
      columns: const <String>['opening_balance'],
      where: "id = ? AND COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ? AND COALESCE(deleted_at,'') = ''",
      whereArgs: [cashboxId, requireWorkspaceId, requireWorkspaceId],
      limit: 1,
    );
    if (cbRows.isEmpty) return 0.0;
    final openBal = ((cbRows.first['opening_balance'] ?? 0) as num).toDouble();
    final agg = await txn.rawQuery(
      '''
      SELECT COALESCE(SUM(CASE WHEN direction = 'in' THEN amount ELSE -amount END), 0) AS net_delta
      FROM cashbox_moves
      WHERE COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ?
        AND cashbox_id = ?
        AND COALESCE(deleted_at,'') = ''
      ''',
      [requireWorkspaceId, requireWorkspaceId, cashboxId],
    );
    final netDelta =
        ((agg.firstOrNull?['net_delta'] as num?) ?? 0.0).toDouble();
    return openBal + netDelta;
  }

  /// مزامنة حركة الصندوق المرتبطة بعملية مالية داخل نفس المعاملة الذرية.
  Future<int?> _syncCashboxMoveForTxInTxn(
    DatabaseExecutor txn,
    SyncRecorder rec, {
    required int txId,
    required OpType type,
    required double amount,
    required String currency,
    required double rate,
    int? explicitCashboxId,
    int? voucherId,
    int? shiftId,
    required DateTime date,
    String description = '',
    String refKind = 'tx',
    String? payChannel,
    int? actorUserId,
  }) async {
    final g = opGroup(type);
    final isCashFlow = (g == 'inflow' || g == 'outflow') && amount > 0;
    final now = DateTime.now().toIso8601String();

    if (!isCashFlow) {
      await _deleteCashboxMovesForTxInTxn(txn, rec, txId, actorUserId: actorUserId);
      // [H3] تصفير cashbox_id في transactions عند تحول العملية إلى آجلة/غير نقدية
      await txn.update(
        'transactions',
        {'cashbox_id': null},
        where: 'id = ?',
        whereArgs: [txId],
      );
      return null;
    }

    int? targetCbId = explicitCashboxId;
    if (targetCbId != null && targetCbId > 0) {
      final cbCheck = await txn.query(
        'cashboxes',
        where: "id = ? AND workspace_id = ? AND COALESCE(deleted_at,'') = ''",
        whereArgs: [targetCbId, requireWorkspaceId],
        limit: 1,
      );
      if (cbCheck.isEmpty) targetCbId = null;
    } else {
      targetCbId = null;
    }
    targetCbId ??= await _resolveDefaultCashboxIdInTxn(
      txn,
      currency: currency,
      payChannel: payChannel,
    );
    if (targetCbId == null || targetCbId <= 0) {
      debugPrint(
        'cashbox sync skipped for tx#$txId ($currency): no active cashbox found.',
      );
      return null;
    }

    final cbRows = await txn.query(
      'cashboxes',
      where: 'id = ? AND workspace_id = ?',
      whereArgs: [targetCbId, requireWorkspaceId],
      limit: 1,
    );
    if (cbRows.isEmpty) return null;
    final cbCur = '${cbRows.first['currency'] ?? currency}'.trim();
    var cbDec = CurrencyMath.decimalsOfCurrency(cbCur);
    try {
      final decRows = await txn.query(
        'currencies',
        columns: const <String>['decimal'],
        where: 'code = ? AND workspace_id = ?',
        whereArgs: [cbCur.toUpperCase(), requireWorkspaceId],
        limit: 1,
      );
      if (decRows.isNotEmpty) {
        final d = (decRows.first['decimal'] as num?)?.toInt();
        if (d != null && d >= 0) cbDec = d;
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('erp.L331', e, stackTrace: st);
    }
    final rates = await _loadCurrencyRatesInEx(txn);
    final rawMoveAmount = _convertMoneyWithRates(
      amount,
      fromCurrency: currency,
      toCurrency: cbCur,
      fromBaseRateOverride: rate,
      rates: rates,
    );
    final moveAmount = Fmt.roundMoney(rawMoveAmount, cbDec);
    if (!moveAmount.isFinite || moveAmount <= 0) {
      debugPrint(
        'cashbox sync skipped for tx#$txId ($currency -> $cbCur): invalid converted amount $moveAmount.',
      );
      return targetCbId;
    }

    final direction = g == 'inflow' ? 'in' : 'out';
    final existingMoves = await txn.query(
      'cashbox_moves',
      where: "workspace_id = ? AND tx_id = ? AND COALESCE(deleted_at,'') = ''",
      whereArgs: [requireWorkspaceId, txId],
      orderBy: 'id ASC',
    );
    // [R3-H02] منع الرصيد السالب في الصندوق عند الصرف (مع استبعاد أثر الحركة السابقة لنفس العملية عند التعديل).
    if (direction == 'out' && !await _allowNegativeCashbox(txn)) {
      final cbName = '${cbRows.first['name'] ?? '#$targetCbId'}'.trim();
      var avail = await _cashboxCurrentBalanceInTxn(txn, targetCbId);
      for (final em in existingMoves) {
        if ((em['cashbox_id'] as num?)?.toInt() == targetCbId) {
          final emAmt = ((em['amount'] as num?) ?? 0).toDouble();
          final emDir = '${em['direction'] ?? 'in'}'.trim();
          avail -= emDir == 'in' ? emAmt : -emAmt;
        }
      }
      if (Fmt.moneyGt(moveAmount, avail)) {
        throw StateError(
          'رصيد الصندوق «$cbName» غير كافٍ. '
          'المتاح: ${Fmt.money(avail, cbDec)} $cbCur، '
          'المطلوب: ${Fmt.money(moveAmount, cbDec)} $cbCur.',
        );
      }
    }
    if (existingMoves.isNotEmpty) {
      final firstId = (existingMoves.first['id'] as num).toInt();
      // تنظيف أي تكرار زائد إن وجد
      for (var i = 1; i < existingMoves.length; i++) {
        final dupId = existingMoves[i]['id'];
        await txn.update(
          'cashbox_moves',
          {'deleted_at': now, 'deleted_by': actorUserId, 'updated_at': now},
          where: 'id = ?',
          whereArgs: [dupId],
        );
        await rec.record(
          entityType: EntityKind.cashboxMove,
          entityId: '$dupId',
          opType: OpKind.delete_,
          payload: {...existingMoves[i], 'deleted_at': now, 'updated_at': now},
        );
      }
      final patch = <String, Object?>{
        'cashbox_id': targetCbId,
        'direction': direction,
        'amount': moveAmount,
        'currency': cbCur,
        'tx_id': txId,
        'voucher_id': voucherId,
        'shift_id': shiftId,
        'ref_kind': refKind,
        'description': description,
        'date': date.toIso8601String(),
        'updated_at': now,
      };
      await txn.update(
        'cashbox_moves',
        patch,
        where: 'id = ?',
        whereArgs: [firstId],
      );
      await rec.record(
        entityType: EntityKind.cashboxMove,
        entityId: '$firstId',
        opType: OpKind.update,
        payload: {...existingMoves.first, ...patch, 'id': firstId},
      );
    } else {
      final moveId = newGlobalId();
      final row = <String, Object?>{
        'id': moveId,
        'workspace_id': requireWorkspaceId,
        'cashbox_id': targetCbId,
        'direction': direction,
        'amount': moveAmount,
        'currency': cbCur,
        'tx_id': txId,
        'voucher_id': voucherId,
        'shift_id': shiftId,
        'ref_kind': refKind,
        'description': description,
        'device_id': _deviceId ?? '',
        'created_by_user_id': actorUserId,
        'date': date.toIso8601String(),
        'deleted_at': '',
        'created_at': now,
        'updated_at': now,
      };
      await txn.insert('cashbox_moves', row);
      await rec.record(
        entityType: EntityKind.cashboxMove,
        entityId: '$moveId',
        opType: OpKind.create,
        payload: row,
      );
    }
    await txn.update(
      'transactions',
      {'cashbox_id': targetCbId},
      where: 'id = ?',
      whereArgs: [txId],
    );
    return targetCbId;
  }

  /// حذف ناعم لحركات الصندوق المرتبطة بعملية محذوفة/ملغاة.
  Future<void> _deleteCashboxMovesForTxInTxn(
    DatabaseExecutor txn,
    SyncRecorder rec,
    int txId, {
    int? actorUserId,
  }) async {
    final now = DateTime.now().toIso8601String();
    final rows = await txn.query(
      'cashbox_moves',
      where: "workspace_id = ? AND tx_id = ? AND COALESCE(deleted_at,'') = ''",
      whereArgs: [requireWorkspaceId, txId],
    );
    for (final r in rows) {
      final mid = r['id'];
      await txn.update(
        'cashbox_moves',
        {'deleted_at': now, 'deleted_by': actorUserId, 'updated_at': now},
        where: 'id = ?',
        whereArgs: [mid],
      );
      await rec.record(
        entityType: EntityKind.cashboxMove,
        entityId: '$mid',
        opType: OpKind.delete_,
        payload: {...r, 'deleted_at': now, 'updated_at': now},
      );
    }
  }

  /// استعادة حركات الصندوق المحذوفة ناعماً والمرتبطة بعملية مسترجعة من سلة المهملات.
  Future<void> _restoreCashboxMovesForTxInTxn(
    DatabaseExecutor txn,
    SyncRecorder rec,
    int txId,
  ) async {
    final now = DateTime.now().toIso8601String();
    final rows = await txn.query(
      'cashbox_moves',
      where: "workspace_id = ? AND tx_id = ? AND COALESCE(deleted_at,'') != ''",
      whereArgs: [requireWorkspaceId, txId],
    );
    for (final r in rows) {
      final mid = r['id'];
      await txn.update(
        'cashbox_moves',
        {
          'deleted_at': '',
          'deleted_by': null,
          'restore_op_id': '',
          'updated_at': now,
        },
        where: 'id = ?',
        whereArgs: [mid],
      );
      await rec.record(
        entityType: EntityKind.cashboxMove,
        entityId: '$mid',
        opType: OpKind.restore,
        payload: {
          ...r,
          'deleted_at': '',
          'deleted_by': null,
          'restore_op_id': '',
          'updated_at': now,
        },
      );
    }
  }

  Future<List<Cashbox>> cashboxes({
    bool includeInactive = false,
    bool respectScope = true,
  }) async {
    final db = await _db;
    final canSeeMain = !respectScope || await _canViewMainTreasury();
    final whereParts = <String>[
      "COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ?",
      "COALESCE(deleted_at,'') = ''",
      if (!includeInactive) "COALESCE(active, 1) = 1",
    ];
    final rows = await db.query(
      'cashboxes',
      where: whereParts.join(' AND '),
      whereArgs: [requireWorkspaceId, requireWorkspaceId],
      orderBy: 'is_main DESC, id ASC',
    );
    if (rows.isEmpty) return const <Cashbox>[];

    // حساب الأرصدة من حركات الصناديق الفعّالة دفعة واحدة
    final netByCb = <int, double>{};
    try {
      final moveAgg = await db.rawQuery('''
        SELECT cashbox_id,
               SUM(CASE WHEN direction = 'in' THEN amount ELSE -amount END) AS net_delta
        FROM cashbox_moves
        WHERE COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ? AND COALESCE(deleted_at,'') = ''
        GROUP BY cashbox_id
      ''', [requireWorkspaceId, requireWorkspaceId]);
      for (final m in moveAgg) {
        final cid = (m['cashbox_id'] as num?)?.toInt();
        if (cid != null) {
          netByCb[cid] = ((m['net_delta'] as num?) ?? 0.0).toDouble();
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('erp.L560', e, stackTrace: st);
    }

    final scope = respectScope && !canSeeMain
        ? await totalsScopeContext()
        : null;
    final out = <Cashbox>[];
    for (final r in rows) {
      final id = (r['id'] as num?)?.toInt();
      final openBal = ((r['opening_balance'] ?? 0) as num).toDouble();
      final computed = openBal + (id != null ? (netByCb[id] ?? 0.0) : 0.0);
      final cb = Cashbox.fromMap(r, computedBalance: computed);
      if (!canSeeMain) {
        if (cb.isMain) continue;
        final myDev = scope?.deviceId ?? '';
        final myUid = scope?.userId;
        final assignedToOtherDev =
            cb.deviceId.isNotEmpty && myDev.isNotEmpty && cb.deviceId != myDev;
        final assignedToOtherUser = cb.ownerUserId != null &&
            myUid != null &&
            cb.ownerUserId != myUid;
        if (assignedToOtherDev || assignedToOtherUser) continue;
      }
      out.add(cb);
    }
    return out;
  }

  Future<int> saveCashbox(Cashbox cb) async {
    _ensureNotVisitMode();
    if (cb.name.trim().isEmpty) {
      throw StateError('أدخل اسم الصندوق.');
    }
    await _ensureCan('edit_tx');
    final db = await _db;
    final nowDt = DateTime.now();
    final nowIso = nowDt.toIso8601String();
    late final int id;
    await db.transaction((txn) async {
      final rec = await newRecorder(txn);
      final map = cb.toMap()
        ..['workspace_id'] = requireWorkspaceId
        ..['name'] = cb.name.trim()
        ..['currency'] = cb.currency.trim().isEmpty
            ? 'YER'
            : cb.currency.trim().toUpperCase()
        ..['updated_at'] = nowIso
        ..['deleted_at'] = '';
      if (cb.id == null) {
        id = newGlobalId();
        map['id'] = id;
        map['created_at'] = nowIso;
        await txn.insert('cashboxes', map);
        await rec.record(
          entityType: EntityKind.cashbox,
          entityId: '$id',
          opType: OpKind.create,
          payload: map,
        );
      } else {
        id = cb.id!;
        map.remove('id');
        await txn.update(
          'cashboxes',
          map,
          where: 'id = ? AND workspace_id = ?',
          whereArgs: [id, requireWorkspaceId],
        );
        await rec.record(
          entityType: EntityKind.cashbox,
          entityId: '$id',
          opType: OpKind.update,
          payload: {...map, 'id': id},
        );
      }
      await logActivityTx(
        txn,
        cb.id == null ? 'إنشاء صندوق: ${cb.name}' : 'تحديث صندوق: ${cb.name}',
        'cashbox',
        '$id',
      );
    });
    return id;
  }

  Future<void> deleteCashbox(int id) async {
    _ensureNotVisitMode();
    await _ensureCan('delete_tx');
    final db = await _db;
    final rows = await db.query(
      'cashboxes',
      where: 'id = ? AND workspace_id = ?',
      whereArgs: [id, requireWorkspaceId],
      limit: 1,
    );
    if (rows.isEmpty) return;
    final cb = Cashbox.fromMap(rows.first);
    if (cb.isMain) {
      throw StateError('لا يمكن حذف الصندوق الرئيسي للمنشأة.');
    }
    final now = DateTime.now().toIso8601String();
    await db.transaction((txn) async {
      final actorId = await _effectiveActorUserId(executor: txn);
      final rec = await newRecorder(txn);
      await txn.update(
        'cashboxes',
        {
          'deleted_at': now,
          'deleted_by': actorId,
          'active': 0,
          'updated_at': now,
        },
        where: 'id = ? AND workspace_id = ?',
        whereArgs: [id, requireWorkspaceId],
      );
      await rec.record(
        entityType: EntityKind.cashbox,
        entityId: '$id',
        opType: OpKind.delete_,
        payload: {
          ...rows.first,
          'deleted_at': now,
          'active': 0,
          'updated_at': now,
        },
      );
    });
  }

  Future<List<CashboxMove>> cashboxMoves(
    int cashboxId, {
    DateTime? from,
    DateTime? to,
    int limit = 200,
  }) async {
    final db = await _db;
    final cbRows = await db.query(
      'cashboxes',
      where: "id = ? AND COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ?",
      whereArgs: [cashboxId, requireWorkspaceId, requireWorkspaceId],
      limit: 1,
    );
    if (cbRows.isNotEmpty) {
      final cb = Cashbox.fromMap(cbRows.first);
      if (cb.isMain && !await _canViewMainTreasury()) {
        throw StateError('الوصول إلى كشف الصندوق الرئيسي مقتصر على المدير فقط.');
      }
    }
    final whereParts = <String>[
      "COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ?",
      'cashbox_id = ?',
      "COALESCE(deleted_at,'') = ''",
    ];
    final args = <Object?>[requireWorkspaceId, requireWorkspaceId, cashboxId];
    if (from != null) {
      whereParts.add('date >= ?');
      args.add(from.toIso8601String());
    }
    if (to != null) {
      whereParts.add('date <= ?');
      args.add(to.toIso8601String());
    }
    final rows = await db.query(
      'cashbox_moves',
      where: whereParts.join(' AND '),
      whereArgs: args,
      orderBy: 'date DESC, id DESC',
      limit: limit,
    );
    return rows.map(CashboxMove.fromMap).toList();
  }

  Future<int> addManualCashboxMove({
    required int cashboxId,
    required String direction,
    required double amount,
    String description = '',
    String refKind = 'manual',
    DateTime? date,
    bool allowNegative = false,
  }) async {
    _ensureNotVisitMode();
    if (!amount.isFinite || amount <= 0) {
      throw StateError('أدخل مبلغاً صحيحاً أكبر من صفر.');
    }
    if (direction != 'in' && direction != 'out') {
      throw StateError('نوع الحركة يجب أن يكون إيداع أو سحب.');
    }
    await _ensureCan('add_tx');
    final activeOp = await activeShiftOperatorUser();
    final db = await _db;
    final cbRows = await db.query(
      'cashboxes',
      where: "id = ? AND COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ? AND COALESCE(deleted_at,'') = ''",
      whereArgs: [cashboxId, requireWorkspaceId, requireWorkspaceId],
      limit: 1,
    );
    if (cbRows.isEmpty) {
      throw StateError('الصندوق غير موجود.');
    }
    final cb = Cashbox.fromMap(cbRows.first);
    final dt = date ?? DateTime.now();
    final nowIso = DateTime.now().toIso8601String();
    late final int id;
    await db.transaction((txn) async {
      if (direction == 'out' &&
          !allowNegative &&
          !await _allowNegativeCashbox(txn)) {
        final curBal = await _cashboxCurrentBalanceInTxn(txn, cashboxId);
        if (Fmt.moneyGt(amount, curBal)) {
          throw StateError(
            'رصيد الصندوق «${cb.name}» غير كافٍ للسحب (المتاح: ${Fmt.money(curBal)} ${cb.currency}).',
          );
        }
      }
      final actorId = await _effectiveActorUserId(executor: txn);
      final manualShiftId = await ShiftService.ensureOpenShiftIdInTxn(
        txn,
        workspaceId: requireWorkspaceId,
        deviceId: _deviceId ?? '',
        user: activeOp,
      );
      final rec = await newRecorder(txn);
      id = newGlobalId();
      final row = <String, Object?>{
        'id': id,
        'workspace_id': requireWorkspaceId,
        'cashbox_id': cashboxId,
        'direction': direction,
        'amount': amount,
        'currency': cb.currency,
        if (manualShiftId != null) 'shift_id': manualShiftId,
        'ref_kind': refKind,
        'description': description.trim().isEmpty
            ? (direction == 'in' ? 'تغذية / إيداع يدوي' : 'سحب / صرف يدوي')
            : description.trim(),
        'device_id': _deviceId ?? '',
        'created_by_user_id': actorId,
        'date': dt.toIso8601String(),
        'deleted_at': '',
        'created_at': nowIso,
        'updated_at': nowIso,
      };
      await txn.insert('cashbox_moves', row);
      await rec.record(
        entityType: EntityKind.cashboxMove,
        entityId: '$id',
        opType: OpKind.create,
        payload: row,
      );
      await logActivityTx(
        txn,
        '${direction == 'in' ? 'إيداع' : 'سحب'} في ${cb.name}: $amount ${cb.currency}',
        'cashbox_move',
        '$id',
      );
    });
    return id;
  }

  Future<void> transferBetweenCashboxes({
    required int fromCashboxId,
    required int toCashboxId,
    required double amount,
    double rate = 1.0,
    bool forceDirectRate = false,
    String notes = '',
    DateTime? date,
    bool allowNegative = false,
  }) async {
    _ensureNotVisitMode();
    if (fromCashboxId == toCashboxId) {
      throw StateError('اختر صندوقين مختلفين للتحويل بينهما.');
    }
    if (!amount.isFinite || amount <= 0) {
      throw StateError('أدخل مبلغاً صحيحاً أكبر من صفر.');
    }
    await _ensureCan('edit_tx');
    final db = await _db;
    final fromRows = await db.query(
      'cashboxes',
      where: "id = ? AND workspace_id = ? AND COALESCE(deleted_at,'') = ''",
      whereArgs: [fromCashboxId, requireWorkspaceId],
      limit: 1,
    );
    final toRows = await db.query(
      'cashboxes',
      where: "id = ? AND workspace_id = ? AND COALESCE(deleted_at,'') = ''",
      whereArgs: [toCashboxId, requireWorkspaceId],
      limit: 1,
    );
    if (fromRows.isEmpty || toRows.isEmpty) {
      throw StateError('أحد الصناديق المحددة غير موجود.');
    }
    final fromCb = Cashbox.fromMap(fromRows.first);
    final toCb = Cashbox.fromMap(toRows.first);
    final rates = await _loadCurrencyRatesInEx(db);
    final fromDec = await _decimalsOf(fromCb.currency);
    final toDec = await _decimalsOf(toCb.currency);
    final sourceAmount = Fmt.roundMoney(amount, fromDec);
    if (!sourceAmount.isFinite || sourceAmount <= 0) {
      throw StateError('أدخل مبلغاً صحيحاً أكبر من صفر بعد التقريب لعملة الصندوق المصدر.');
    }
    final rawDestAmount = _convertMoneyWithRates(
      sourceAmount,
      fromCurrency: fromCb.currency,
      toCurrency: toCb.currency,
      explicitPairRate: rate,
      forceDirectRate: forceDirectRate,
      rates: rates,
    );
    // [FX-M2] تقريب المبلغ المحوّل وفق منازل عملة الصندوق الوجهة وإعادة التحقق أنه > 0
    final destAmount = Fmt.roundMoney(rawDestAmount, toDec);
    if (!destAmount.isFinite || destAmount <= 0) {
      throw StateError('سعر الصرف أو المبلغ غير كافٍ بعد التقريب لعملة الصندوق الوجهة.');
    }
    final dt = date ?? DateTime.now();
    final dt2 = dt.add(const Duration(milliseconds: 1));
    final nowIso = DateTime.now().toIso8601String();
    final refSuffix = notes.trim().isEmpty ? '' : ' — ${notes.trim()}';

    // منع deadlock: استعلام المشغّل النشط يتم قبل فتح معاملة SQLite حتى لا يُستعلم عن _db داخل txn.
    final activeOp = await activeShiftOperatorUser();
    await db.transaction((txn) async {
      if (!allowNegative && !await _allowNegativeCashbox(txn)) {
        final curBal = await _cashboxCurrentBalanceInTxn(txn, fromCashboxId);
        if (Fmt.moneyGt(sourceAmount, curBal)) {
          throw StateError(
            'رصيد الصندوق «${fromCb.name}» غير كافٍ للتحويل (المتاح: ${Fmt.money(curBal, fromDec)} ${fromCb.currency}).',
          );
        }
      }
      final actorId = await _effectiveActorUserId(executor: txn);
      final rec = await newRecorder(txn);
      final transferShiftId = await ShiftService.ensureOpenShiftIdInTxn(
        txn,
        workspaceId: requireWorkspaceId,
        deviceId: _deviceId ?? '',
        user: activeOp,
      );
      final outId = newGlobalId();
      final outRow = <String, Object?>{
        'id': outId,
        'workspace_id': requireWorkspaceId,
        'cashbox_id': fromCashboxId,
        'direction': 'out',
        'amount': sourceAmount,
        'currency': fromCb.currency,
        'shift_id': transferShiftId,
        'ref_kind': 'cashbox_transfer',
        'description': 'تحويل إلى ${toCb.name}$refSuffix',
        'device_id': _deviceId ?? '',
        'created_by_user_id': actorId,
        'date': dt.toIso8601String(),
        'deleted_at': '',
        'created_at': nowIso,
        'updated_at': nowIso,
      };
      await txn.insert('cashbox_moves', outRow);
      await rec.record(
        entityType: EntityKind.cashboxMove,
        entityId: '$outId',
        opType: OpKind.create,
        payload: outRow,
        explicitTime: dt,
      );

      final inId = newGlobalId();
      final inRow = <String, Object?>{
        'id': inId,
        'workspace_id': requireWorkspaceId,
        'cashbox_id': toCashboxId,
        'direction': 'in',
        'amount': destAmount,
        'currency': toCb.currency,
        'shift_id': transferShiftId,
        'ref_kind': 'cashbox_transfer',
        'description': 'تحويل وارد من ${fromCb.name}$refSuffix',
        'device_id': _deviceId ?? '',
        'created_by_user_id': actorId,
        'date': dt2.toIso8601String(),
        'deleted_at': '',
        'created_at': nowIso,
        'updated_at': nowIso,
      };
      await txn.insert('cashbox_moves', inRow);
      await rec.record(
        entityType: EntityKind.cashboxMove,
        entityId: '$inId',
        opType: OpKind.create,
        payload: inRow,
        explicitTime: dt2,
      );
      await logActivityTx(
        txn,
        'تحويل مالي من ${fromCb.name} إلى ${toCb.name}: $amount ${fromCb.currency}',
        'cashbox',
        '$fromCashboxId',
      );
    });
  }

  Future<List<ExpenseCategory>> expenseCategories({
    bool includeInactive = false,
  }) async {
    final db = await _db;
    final rows = await db.query(
      'expense_categories',
      where: includeInactive
          ? "workspace_id = ? AND COALESCE(deleted_at,'') = ''"
          : "workspace_id = ? AND COALESCE(deleted_at,'') = '' AND COALESCE(active, 1) = 1",
      whereArgs: [requireWorkspaceId],
      orderBy: 'id ASC',
    );
    return rows.map(ExpenseCategory.fromMap).toList();
  }

  Future<int> saveExpenseCategory(ExpenseCategory cat) async {
    _ensureNotVisitMode();
    if (cat.name.trim().isEmpty) {
      throw StateError('أدخل اسم بند المصروف.');
    }
    await _ensureCan('edit_tx');
    final db = await _db;
    final nowIso = DateTime.now().toIso8601String();
    late final int id;
    await db.transaction((txn) async {
      final rec = await newRecorder(txn);
      final map = cat.toMap()
        ..['workspace_id'] = requireWorkspaceId
        ..['name'] = cat.name.trim()
        ..['updated_at'] = nowIso
        ..['deleted_at'] = '';
      if (cat.id == null) {
        id = newGlobalId();
        map['id'] = id;
        map['created_at'] = nowIso;
        await txn.insert('expense_categories', map);
        await rec.record(
          entityType: EntityKind.expenseCategory,
          entityId: '$id',
          opType: OpKind.create,
          payload: map,
        );
      } else {
        id = cat.id!;
        map.remove('id');
        await txn.update(
          'expense_categories',
          map,
          where: 'id = ? AND workspace_id = ?',
          whereArgs: [id, requireWorkspaceId],
        );
        await rec.record(
          entityType: EntityKind.expenseCategory,
          entityId: '$id',
          opType: OpKind.update,
          payload: {...map, 'id': id},
        );
      }
    });
    return id;
  }

  Future<void> deleteExpenseCategory(int id) async {
    _ensureNotVisitMode();
    await _ensureCan('delete_tx');
    final db = await _db;
    final rows = await db.query(
      'expense_categories',
      where: 'id = ? AND workspace_id = ?',
      whereArgs: [id, requireWorkspaceId],
      limit: 1,
    );
    if (rows.isEmpty) return;
    final nowIso = DateTime.now().toIso8601String();
    await db.transaction((txn) async {
      final actorId = await _effectiveActorUserId(executor: txn);
      final rec = await newRecorder(txn);
      await txn.update(
        'expense_categories',
        {
          'deleted_at': nowIso,
          'deleted_by': actorId,
          'active': 0,
          'updated_at': nowIso,
        },
        where: 'id = ? AND workspace_id = ?',
        whereArgs: [id, requireWorkspaceId],
      );
      await rec.record(
        entityType: EntityKind.expenseCategory,
        entityId: '$id',
        opType: OpKind.delete_,
        payload: {
          ...rows.first,
          'deleted_at': nowIso,
          'active': 0,
          'updated_at': nowIso,
        },
      );
    });
  }

  /// ملخص المصروفات التشغيلية مجمّعة حسب بند المصروف للفترة المحددة.
  /// افتراضياً يفصل المصروفات التشغيلية الحقيقية (`type = 'expense'`) عن
  /// السحوبات/المدفوعات النقدية العامة (`type = 'outflow'`) لمنع تضخيم الأرقام.
  Future<List<({ExpenseCategory? category, String label, double total, int count})>>
      expenseBreakdown({
    DateTime? from,
    DateTime? to,
    bool includeOutflow = false,
  }) async {
    final details = await expenseBreakdownDetails(
      from: from,
      to: to,
      includeOutflow: includeOutflow,
    );
    final cats = await expenseCategories(includeInactive: true);
    final catMap = <int, ExpenseCategory>{
      for (final c in cats)
        if (c.id != null) c.id!: c,
    };
    final catByName = <String, ExpenseCategory>{
      for (final c in cats) c.name.trim(): c,
    };

    final totals = <String, ({ExpenseCategory? cat, double total, int count})>{};
    for (final d in details) {
      final matched = (d.expenseCategoryId != null
              ? catMap[d.expenseCategoryId!]
              : null) ??
          catByName[d.categoryLabel];
      final prev = totals[d.categoryLabel];
      totals[d.categoryLabel] = (
        cat: matched ?? prev?.cat,
        total: (prev?.total ?? 0.0) + d.convertedAmount,
        count: (prev?.count ?? 0) + 1,
      );
    }

    final list = [
      for (final e in totals.entries)
        (
          category: e.value.cat,
          label: e.key,
          total: e.value.total,
          count: e.value.count,
        ),
    ]..sort((a, b) => b.total.compareTo(a.total));
    return list;
  }

  /// التفاصيل الكاملة لكل عملية مصروف داخل ملخص المصروفات التشغيلية.
  Future<List<ExpenseBreakdownDetail>> expenseBreakdownDetails({
    DateTime? from,
    DateTime? to,
    int? categoryId,
    String? label,
    bool onlyGeneral = false,
    bool includeOutflow = false,
  }) async {
    final db = await _db;
    final cats = await expenseCategories(includeInactive: true);
    final catMap = <int, ExpenseCategory>{
      for (final c in cats)
        if (c.id != null) c.id!: c,
    };
    final catByName = <String, ExpenseCategory>{
      for (final c in cats) c.name.trim(): c,
    };

    final whereParts = <String>[
      'workspace_id = ?',
      "COALESCE(deleted_at,'') = ''",
      includeOutflow
          ? "type IN ('expense', 'outflow', 'out')"
          : "type = 'expense'",
      "COALESCE(doc_kind,'') NOT IN ('purchase', 'purchase_payment')",
    ];
    final args = <Object?>[requireWorkspaceId];
    if (from != null) {
      whereParts.add('date >= ?');
      args.add(from.toIso8601String());
    }
    if (to != null) {
      whereParts.add('date <= ?');
      args.add(to.toIso8601String());
    }
    final txs = await db.query(
      'transactions',
      columns: const <String>[
        'id',
        'date',
        'type',
        'amount',
        'currency',
        'rate',
        'description',
        'reference',
        'cashier_name',
        'account_id',
        'cashbox_id',
        'category',
        'expense_category_id',
      ],
      where: whereParts.join(' AND '),
      whereArgs: args,
      orderBy: 'date DESC, id DESC',
    );

    final rates = await _loadCurrencyRatesInEx(db);
    final st = await settings();
    final rawDefCur = (st['defaultCurrency'] ?? '').trim();
    final defCur = rawDefCur.isEmpty ? 'YER' : rawDefCur.toUpperCase();
    final normalizedLabel = (label ?? '').trim();

    final out = <ExpenseBreakdownDetail>[];
    for (final row in txs) {
      final rawAmt = ((row['amount'] as num?) ?? 0.0).toDouble();
      final cur = '${row['currency'] ?? defCur}'.trim();
      final rate = ((row['rate'] as num?) ?? 1.0).toDouble();
      final converted = ShiftService.convertToDefaultCurrency(
        amount: rawAmt,
        txCurrency: cur,
        txRate: rate,
        defaultCurrencyCode: defCur,
        currencyRates: rates,
      );
      final expCatId = (row['expense_category_id'] as num?)?.toInt();
      final catName = '${row['category'] ?? ''}'.trim();
      final matched = (expCatId != null ? catMap[expCatId] : null) ??
          (catName.isNotEmpty ? catByName[catName] : null);
      final resolvedLabel =
          matched?.name ?? (catName.isNotEmpty ? catName : 'مصروفات عامة');

      if (onlyGeneral) {
        if (matched != null || catName.isNotEmpty) continue;
      } else if (categoryId != null) {
        if (matched?.id != categoryId) continue;
      } else if (normalizedLabel.isNotEmpty) {
        if (resolvedLabel != normalizedLabel) continue;
      }

      final parsedDate =
          DateTime.tryParse('${row['date'] ?? ''}') ?? DateTime.now();
      out.add((
        id: (row['id'] as num?)?.toInt() ?? 0,
        date: parsedDate,
        type: '${row['type'] ?? 'expense'}'.trim(),
        amount: rawAmt,
        currency: cur.isEmpty ? defCur : cur.toUpperCase(),
        rate: rate,
        convertedAmount: converted,
        description: '${row['description'] ?? ''}'.trim(),
        reference: '${row['reference'] ?? ''}'.trim(),
        cashierName: '${row['cashier_name'] ?? ''}'.trim(),
        accountId: (row['account_id'] as num?)?.toInt(),
        cashboxId: (row['cashbox_id'] as num?)?.toInt(),
        expenseCategoryId: expCatId,
        categoryLabel: resolvedLabel,
      ));
    }
    return out;
  }

  // ==================== 2) تعدد المخازن والتحويلات المخزنية ====================

  Future<int?> _resolveDefaultWarehouseIdInTxn(
    DatabaseExecutor txn, {
    SyncRecorder? rec,
  }) async {
    // 1. المفضّل من إعدادات المحاسبة المشتركة ثم المفتاح السابق للجهاز
    try {
      final st = await txn.query(
        'settings',
        columns: ['key', 'value'],
        where: 'key IN (?, ?)',
        whereArgs: [kSettingDefaultWarehouseId, kSettingLegacyDefaultWarehouseId],
      );
      final map = <String, String>{
        for (final r in st) '${r['key'] ?? ''}': '${r['value'] ?? ''}',
      };
      final prefId = parseOptionalPositiveId(map[kSettingDefaultWarehouseId]) ??
          parseOptionalPositiveId(map[kSettingLegacyDefaultWarehouseId]);
      if (prefId != null) {
        final hit = await txn.query(
          'warehouses',
          columns: ['id'],
          where:
              "id = ? AND workspace_id = ? AND COALESCE(deleted_at,'') = '' AND COALESCE(active, 1) = 1",
          whereArgs: [prefId, requireWorkspaceId],
          limit: 1,
        );
        if (hit.isNotEmpty) return prefId;
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError(
        'erp.default_warehouse_setting',
        e,
        stackTrace: st,
      );
    }

    // 2. تفضيل المعرف الحتمي الموحّد أولاً قبل الترتيب (لمنع فوز معرف قديم أصغر مثل 2 < canonicalId)
    final canonicalWhId = AppDatabase.canonicalMainWarehouseIdForWorkspace(
      requireWorkspaceId,
    );
    final canonRows = await txn.query(
      'warehouses',
      columns: const ['id'],
      where:
          "id = ? AND workspace_id = ? AND COALESCE(deleted_at,'') = '' AND COALESCE(active, 1) = 1",
      whereArgs: [canonicalWhId, requireWorkspaceId],
      limit: 1,
    );
    if (canonRows.isNotEmpty) return canonicalWhId;

    // 2.5 المخزن الرئيسي (is_default = 1) أو أول مخزن نشط
    final rows = await txn.query(
      'warehouses',
      columns: ['id'],
      where:
          "workspace_id = ? AND COALESCE(deleted_at,'') = '' AND COALESCE(active, 1) = 1",
      whereArgs: [requireWorkspaceId],
      orderBy: 'is_default DESC, id ASC',
      limit: 1,
    );
    if (rows.isNotEmpty) return (rows.first['id'] as num?)?.toInt();

    // 3. [Phase 3] منع أجهزة الأعضاء نهائياً من إنشاء مخزن رئيسي محلي عشوائي.
    // يرجع null كي لا تُحجز عمليات العضو في sync_quarantine عند المدير بسبب FK محلي مكرر.
    if (await AppDatabase.isMemberWorkspace(txn)) {
      return null;
    }

    // 4. المالك/المستقل فقط: إنشاء المخزن الرئيسي بهوية حتمية موحّدة + تسجيل مزامنة إلزامي.
    final nowIso = DateTime.now().toIso8601String();
    final whId = AppDatabase.canonicalMainWarehouseIdForWorkspace(
      requireWorkspaceId,
    );
    final whRow = <String, Object?>{
      'id': whId,
      'workspace_id': requireWorkspaceId,
      'name': 'المخزن الرئيسي',
      'code': 'MAIN',
      'is_default': 1,
      'active': 1,
      'deleted_at': '',
      'created_at': nowIso,
      'updated_at': nowIso,
    };
    final inserted = await txn.insert(
      'warehouses',
      whRow,
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
    if (inserted > 0 && rec != null) {
      await rec.record(
        entityType: EntityKind.warehouse,
        entityId: '$whId',
        opType: OpKind.create,
        payload: whRow,
      );
    }
    return whId;
  }

  /// [Phase 3] يضمن تسجيل المخزن الرئيسي للمالك في سجل عمليات المزامنة
  /// مرة واحدة على الأقل كي يصل إلى كل الأجهزة المنضمة بدون إنشاء مخزن محلي مكرر.
  Future<int?> ensureCanonicalMainWarehouseSynced() async {
    final db = await _db;
    if (await AppDatabase.isMemberWorkspace(db)) return null;
    int? whId;
    await db.transaction((txn) async {
      final rec = await newRecorder(txn);
      whId = await _resolveDefaultWarehouseIdInTxn(txn, rec: rec);
      if (whId == null) return;
      final existingOp = await txn.query(
        'operations',
        columns: const ['id'],
        where: "entity_type = ? AND entity_id = ? AND workspace_id = ?",
        whereArgs: [EntityKind.warehouse.name, '$whId', requireWorkspaceId],
        limit: 1,
      );
      if (existingOp.isEmpty) {
        final rows = await txn.query(
          'warehouses',
          where: 'id = ?',
          whereArgs: [whId],
          limit: 1,
        );
        if (rows.isNotEmpty) {
          await rec.record(
            entityType: EntityKind.warehouse,
            entityId: '$whId',
            opType: OpKind.create,
            payload: Map<String, Object?>.from(rows.first),
          );
        }
      }
    });
    return whId;
  }

  /// يضمن تسجيل الصندوق الرئيسي الحتمي للمالك في سجل عمليات المزامنة
  /// مرة واحدة على الأقل كي يصل إلى كل الأجهزة المنضمة بدون إنشاء صندوق محلي مكرر.
  Future<int?> ensureCanonicalMainCashboxSynced() async {
    final db = await _db;
    if (await AppDatabase.isMemberWorkspace(db)) return null;
    int? cbId;
    await db.transaction((txn) async {
      final rec = await newRecorder(txn);
      cbId = await AppDatabase.consolidateLegacyMainCashbox(
        txn,
        workspaceId: requireWorkspaceId,
        allowCreateCanonical: true,
      );
      if (cbId == null) return;
      final existingOp = await txn.query(
        'operations',
        columns: const ['id'],
        where: 'entity_type = ? AND entity_id = ? AND workspace_id = ?',
        whereArgs: [EntityKind.cashbox.name, '$cbId', requireWorkspaceId],
        limit: 1,
      );
      if (existingOp.isEmpty) {
        final rows = await txn.query(
          'cashboxes',
          where: 'id = ?',
          whereArgs: [cbId],
          limit: 1,
        );
        if (rows.isNotEmpty) {
          await rec.record(
            entityType: EntityKind.cashbox,
            entityId: '$cbId',
            opType: OpKind.create,
            payload: Map<String, Object?>.from(rows.first),
          );
        }
      }
    });
    return cbId;
  }

  /// يضمن عدم إرسال `warehouse_id` يتيم/قديم من شاشة محفوظة مؤقتاً (مثل `2`).
  /// إذا كان المعرّف المطلوب موجوداً ونشطاً في المنشأة يُستخدم كما هو، وإلا يُحوَّل
  /// تلقائياً إلى المخزن الافتراضي الحتمي المعتمد (أو `null` للعضو بلا مخزن بعد).
  Future<int?> _normalizeWarehouseIdForWriteInTxn(
    DatabaseExecutor txn,
    int? requestedWarehouseId, {
    SyncRecorder? rec,
  }) async {
    if (requestedWarehouseId != null && requestedWarehouseId > 0) {
      final hit = await txn.query(
        'warehouses',
        columns: const ['id'],
        where:
            "id = ? AND workspace_id = ? AND COALESCE(deleted_at,'') = '' AND COALESCE(active, 1) = 1",
        whereArgs: [requestedWarehouseId, requireWorkspaceId],
        limit: 1,
      );
      if (hit.isNotEmpty) return requestedWarehouseId;
    }
    return _resolveDefaultWarehouseIdInTxn(txn, rec: rec);
  }

  /// يُواءم إعداد `accounting.defaultWarehouseId` و`warehouse.defaultId`
  /// مع المخزن الرئيسي الحتمي المعتمد إذا كان الإعداد القديم يشير لمعرّف غير موجود.
  Future<bool> alignDefaultWarehouseSettingIfOrphanInTxn(
    DatabaseExecutor txn,
  ) async {
    final activeRows = await txn.query(
      'warehouses',
      columns: const ['id', 'is_default'],
      where:
          "workspace_id = ? AND COALESCE(deleted_at,'') = '' AND COALESCE(active, 1) = 1",
      whereArgs: [requireWorkspaceId],
      orderBy: 'is_default DESC, id ASC',
    );
    if (activeRows.isEmpty) return false;
    final activeIds = <int>{
      for (final r in activeRows)
        if (r['id'] is num) (r['id'] as num).toInt(),
    };
    final canonicalId = (activeRows.first['id'] as num?)?.toInt();
    if (canonicalId == null || canonicalId <= 0) return false;

    final stRows = await txn.query(
      'settings',
      columns: const ['key', 'value'],
      where: 'key IN (?, ?)',
      whereArgs: [kSettingDefaultWarehouseId, kSettingLegacyDefaultWarehouseId],
    );
    final map = <String, String>{
      for (final r in stRows) '${r['key'] ?? ''}': '${r['value'] ?? ''}',
    };
    var updated = false;
    for (final key in [
      kSettingDefaultWarehouseId,
      kSettingLegacyDefaultWarehouseId,
    ]) {
      final raw = map[key]?.trim() ?? '';
      final parsed = parseOptionalPositiveId(raw);
      if (parsed == null || !activeIds.contains(parsed)) {
        await txn.insert(
          'settings',
          {'key': key, 'value': '$canonicalId'},
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
        updated = true;
      }
    }
    return updated;
  }

  /// [H4] يُرجع المخزن الرئيسي للمنشأة (is_default = 1) بشكل موحّد عبر كل الأجهزة
  /// بغض النظر عن تفضيل الجهاز المحلي `warehouse.defaultId`.
  Future<int?> _resolveCanonicalMainWarehouseIdInTxn(
    DatabaseExecutor txn, {
    SyncRecorder? rec,
  }) async {
    final primRows = await txn.query(
      'warehouses',
      columns: ['id'],
      where:
          "workspace_id = ? AND COALESCE(deleted_at,'') = '' AND COALESCE(active, 1) = 1 AND COALESCE(is_default, 0) = 1",
      whereArgs: [requireWorkspaceId],
      orderBy: 'id ASC',
      limit: 1,
    );
    if (primRows.isNotEmpty) {
      return (primRows.first['id'] as num?)?.toInt();
    }
    // احتياط: أقدم مخزن نشط غير محذوف في المنشأة (وليس تفضيل الجهاز المحلي)
    final anyRows = await txn.query(
      'warehouses',
      columns: ['id'],
      where: "workspace_id = ? AND COALESCE(deleted_at,'') = ''",
      whereArgs: [requireWorkspaceId],
      orderBy: 'COALESCE(active, 1) DESC, is_default DESC, id ASC',
      limit: 1,
    );
    if (anyRows.isNotEmpty) {
      return (anyRows.first['id'] as num?)?.toInt();
    }
    return _resolveDefaultWarehouseIdInTxn(txn, rec: rec);
  }

  /// يُحدّث رصيد الصنف في مخزن محدد ويعيد احتساب الرصيد الإجمالي في `items.quantity`.
  Future<double> _adjustWarehouseStockInTxn(
    Transaction txn,
    SyncRecorder rec, {
    required int warehouseId,
    required int itemId,
    required String itemName,
    required String unit,
    double delta = 0,
    bool setExact = false,
    double? exactQuantity,
    bool allowNegative = false,
    bool emitStockSync = true,
    int? fromStockMoveId,
    int? fromStockMoveDeleteId,
    int? fromTransferId,
  }) async {
    final nowIso = DateTime.now().toIso8601String();
    // إذا لم يكن للصنف أي صف في warehouse_stocks على مخزن غير محذوف بعد، نرحّل رصيده الحالي للمخزن الرئيسي أولاً
    final anyRows = await txn.rawQuery(
      '''
      SELECT ws.id
      FROM warehouse_stocks ws
      INNER JOIN warehouses w ON w.id = ws.warehouse_id
      WHERE ws.workspace_id = ?
        AND w.workspace_id = ?
        AND ws.item_id = ?
        AND COALESCE(TRIM(w.deleted_at), '') = ''
      LIMIT 1
      ''',
      [requireWorkspaceId, requireWorkspaceId, itemId],
    );
    if (anyRows.isEmpty) {
      final itemRows = await txn.query(
        'items',
        columns: ['quantity', 'min_quantity'],
        where: 'id = ?',
        whereArgs: [itemId],
        limit: 1,
      );
      if (itemRows.isNotEmpty) {
        final curTotal = ((itemRows.first['quantity'] as num?) ?? 0).toDouble();
        final curMin =
            ((itemRows.first['min_quantity'] as num?) ?? 0).toDouble();
        // ترحيل الرصيد الافتتاحي حصراً للمخزن الرئيسي للمنشأة (is_default = 1) وليس لمخزن الجهاز المفضل
        final mainWhId = await _resolveCanonicalMainWarehouseIdInTxn(txn, rec: rec);
        if (mainWhId != null) {
          final seedId = newGlobalId();
          final seedRow = <String, Object?>{
            'id': seedId,
            'workspace_id': requireWorkspaceId,
            'warehouse_id': mainWhId,
            'item_id': itemId,
            'quantity': curTotal,
            'min_quantity': curMin,
            'updated_at': nowIso,
          };
          final existingSeed = await txn.query(
            'warehouse_stocks',
            columns: const ['id'],
            where: 'workspace_id = ? AND warehouse_id = ? AND item_id = ?',
            whereArgs: [requireWorkspaceId, mainWhId, itemId],
            limit: 1,
          );
          if (existingSeed.isNotEmpty) {
            final seedUpdate = Map<String, Object?>.from(seedRow)..remove('id');
            await txn.update(
              'warehouse_stocks',
              seedUpdate,
              where: 'id = ?',
              whereArgs: [existingSeed.first['id']],
            );
          } else {
            await txn.insert('warehouse_stocks', seedRow);
          }
          if (emitStockSync && mainWhId != warehouseId) {
            await rec.record(
              entityType: EntityKind.warehouseStock,
              entityId: '$seedId',
              opType: OpKind.create,
              payload: {...seedRow, '__is_wh_seed': 1},
            );
          }
        }
      }
    }

    final whRows = await txn.query(
      'warehouse_stocks',
      where: 'workspace_id = ? AND warehouse_id = ? AND item_id = ?',
      whereArgs: [requireWorkspaceId, warehouseId, itemId],
      limit: 1,
    );
    var currentWhQty = StockLedgerMath.roundQty(
      whRows.isNotEmpty
          ? (((whRows.first['quantity'] as num?) ?? 0).toDouble())
          : 0.0,
    );
    // [Single-Warehouse Guard] إذا لم يكن في المنشأة سوى مخزن واحد غير محذوف
    // وانحرف warehouse_stocks عن items.quantity (مثل -6 مقابل +3 في نقطة البيع)،
    // نعتمد items.quantity كأساس للحركة حتى لا ينقلب الرصيد فجأة للسالب عند البيع.
    if (!setExact) {
      final nonDelWhs = await txn.query(
        'warehouses',
        columns: const ['id'],
        where: "workspace_id = ? AND COALESCE(deleted_at,'') = ''",
        whereArgs: [requireWorkspaceId],
      );
      if (nonDelWhs.length == 1 &&
          (nonDelWhs.first['id'] as num?)?.toInt() == warehouseId) {
        final itQtyRows = await txn.query(
          'items',
          columns: const ['quantity'],
          where: 'id = ?',
          whereArgs: [itemId],
          limit: 1,
        );
        if (itQtyRows.isNotEmpty) {
          final itemCurQty = StockLedgerMath.roundQty(
            ((itQtyRows.first['quantity'] as num?) ?? 0).toDouble(),
          );
          if ((currentWhQty - itemCurQty).abs() > 0.0001) {
            currentWhQty = itemCurQty;
          }
        }
      }
    }
    final nextWhQty = StockLedgerMath.roundQty(
      setExact ? (exactQuantity ?? currentWhQty) : (currentWhQty + delta),
    );
    if (!allowNegative && Fmt.moneyGt(0, nextWhQty)) {
      throw StateError(
        'الكمية المطلوبة من «$itemName» غير متوفرة في هذا المخزن. '
        'المتاح بالمخزن: ${currentWhQty.toStringAsFixed(0)} $unit.',
      );
    }

    late final int wsRowId;
    late final Map<String, Object?> wsRow;
    final bool isNewWsRow = whRows.isEmpty;
    if (whRows.isNotEmpty) {
      wsRowId = (whRows.first['id'] as num).toInt();
      wsRow = {
        ...whRows.first,
        'quantity': nextWhQty,
        'updated_at': nowIso,
      };
      await StockWriteGateway.writeWarehouseStockQuantityInTxn(
        txn,
        rowId: wsRowId,
        quantity: nextWhQty,
        updatedAt: nowIso,
      );
    } else {
      wsRowId = newGlobalId();
      wsRow = {
        'id': wsRowId,
        'workspace_id': requireWorkspaceId,
        'warehouse_id': warehouseId,
        'item_id': itemId,
        'quantity': nextWhQty,
        'min_quantity': 0.0,
        'updated_at': nowIso,
      };
      await txn.insert('warehouse_stocks', wsRow);
    }
    if (emitStockSync) {
      await rec.record(
        entityType: EntityKind.warehouseStock,
        entityId: '$wsRowId',
        opType: isNewWsRow ? OpKind.create : OpKind.update,
        payload: {
          ...wsRow,
          if (!setExact) '__wh_stock_delta': StockLedgerMath.roundQty(delta),
          if (fromStockMoveId != null) '__from_stock_move': fromStockMoveId,
          if (fromStockMoveDeleteId != null)
            '__from_stock_move_delete': fromStockMoveDeleteId,
          if (fromTransferId != null)
            '__from_warehouse_transfer': fromTransferId,
        },
      );
    }

    final sumRows = await txn.rawQuery(
      '''
      SELECT COALESCE(SUM(ws.quantity), 0) AS total_qty
      FROM warehouse_stocks ws
      INNER JOIN warehouses w ON w.id = ws.warehouse_id
      WHERE ws.item_id = ?
        AND ws.workspace_id = ?
        AND w.workspace_id = ?
        AND COALESCE(TRIM(w.deleted_at),'') = ''
      ''',
      [itemId, requireWorkspaceId, requireWorkspaceId],
    );
    final totalQty = StockLedgerMath.roundQty(
      ((sumRows.firstOrNull?['total_qty'] as num?) ?? nextWhQty).toDouble(),
    );
    return totalQty;
  }

  Future<List<Warehouse>> warehouses({bool includeInactive = false}) async {
    final db = await _db;
    final rows = await db.query(
      'warehouses',
      where: includeInactive
          ? "workspace_id = ? AND COALESCE(deleted_at,'') = ''"
          : "workspace_id = ? AND COALESCE(deleted_at,'') = '' AND COALESCE(active, 1) = 1",
      whereArgs: [requireWorkspaceId],
      orderBy: 'is_default DESC, id ASC',
    );
    return rows.map(Warehouse.fromMap).toList();
  }

  Future<int?> defaultWarehouseId() async {
    final db = await _db;
    return _resolveDefaultWarehouseIdInTxn(db);
  }

  Future<void> setDefaultWarehouseId(int warehouseId) async {
    _ensureNotVisitMode();
    await _ensureCan('manage_warehouses');
    await setSetting(kSettingLegacyDefaultWarehouseId, '$warehouseId');
    await setSyncedSetting(kSettingDefaultWarehouseId, '$warehouseId');
  }

  /// يعيد الصندوق الافتراضي الفعّال وفق «إعدادات المحاسبة» أو افتراضي النظام.
  Future<int?> defaultCashboxId({String currency = 'YER'}) async {
    final db = await _db;
    return _resolveDefaultCashboxIdInTxn(db, currency: currency);
  }

  Future<int> saveWarehouse(Warehouse w) async {
    _ensureNotVisitMode();
    if (w.name.trim().isEmpty) {
      throw StateError('أدخل اسم المخزن.');
    }
    await _ensureCan('manage_warehouses');
    final db = await _db;
    final nowIso = DateTime.now().toIso8601String();
    late final int id;
    await db.transaction((txn) async {
      final rec = await newRecorder(txn);
      final map = w.toMap()
        ..['workspace_id'] = requireWorkspaceId
        ..['name'] = w.name.trim()
        ..['updated_at'] = nowIso
        ..['deleted_at'] = '';
      if (w.id == null) {
        id = newGlobalId();
        map['id'] = id;
        map['created_at'] = nowIso;
        await txn.insert('warehouses', map);
        await rec.record(
          entityType: EntityKind.warehouse,
          entityId: '$id',
          opType: OpKind.create,
          payload: map,
        );
      } else {
        id = w.id!;
        map.remove('id');
        await txn.update(
          'warehouses',
          map,
          where: 'id = ? AND workspace_id = ?',
          whereArgs: [id, requireWorkspaceId],
        );
        await rec.record(
          entityType: EntityKind.warehouse,
          entityId: '$id',
          opType: OpKind.update,
          payload: {...map, 'id': id},
        );
      }
      if (w.isDefault) {
        await txn.update(
          'warehouses',
          {'is_default': 0, 'updated_at': nowIso},
          where: 'workspace_id = ? AND id != ?',
          whereArgs: [requireWorkspaceId, id],
        );
      }
      await logActivityTx(
        txn,
        w.id == null ? 'إنشاء مخزن: ${w.name}' : 'تحديث مخزن: ${w.name}',
        'warehouse',
        '$id',
      );
    });
    return id;
  }

  Future<void> deleteWarehouse(int id) async {
    _ensureNotVisitMode();
    await _ensureCan('manage_warehouses');
    final db = await _db;
    final rows = await db.query(
      'warehouses',
      where: 'id = ? AND workspace_id = ?',
      whereArgs: [id, requireWorkspaceId],
      limit: 1,
    );
    if (rows.isEmpty) return;
    final w = Warehouse.fromMap(rows.first);
    if (w.isDefault) {
      throw StateError('لا يمكن حذف المخزن الرئيسي الافتراضي.');
    }
    final stockRows = await db.rawQuery(
      '''
      SELECT COALESCE(SUM(ABS(quantity)), 0) AS abs_qty,
             COUNT(CASE WHEN ABS(quantity) > 0.0001 THEN 1 END) AS non_zero_cnt
      FROM warehouse_stocks
      WHERE warehouse_id = ?
        AND COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ?
      ''',
      [id, requireWorkspaceId, requireWorkspaceId],
    );
    final absQty =
        ((stockRows.firstOrNull?['abs_qty'] as num?) ?? 0).toDouble();
    final nonZeroCnt =
        ((stockRows.firstOrNull?['non_zero_cnt'] as num?) ?? 0).toInt();
    if (absQty > 0.0001 || nonZeroCnt > 0) {
      throw StateError(
        'لا يمكن حذف مخزن يحتوي أرصدة متوفرة أو سالبة (إجمالي الحركة المطلقة: ${Fmt.qty(absQty)}). قم بتسوية أو تحويل الأرصدة إلى مخزن آخر أولاً.',
      );
    }
    final nowIso = DateTime.now().toIso8601String();
    await db.transaction((txn) async {
      final actorId = await _effectiveActorUserId(executor: txn);
      final rec = await newRecorder(txn);
      await txn.update(
        'warehouses',
        {
          'deleted_at': nowIso,
          'deleted_by': actorId,
          'active': 0,
          'updated_at': nowIso,
        },
        where: 'id = ? AND workspace_id = ?',
        whereArgs: [id, requireWorkspaceId],
      );
      await rec.record(
        entityType: EntityKind.warehouse,
        entityId: '$id',
        opType: OpKind.delete_,
        payload: {
          ...rows.first,
          'deleted_at': nowIso,
          'active': 0,
          'updated_at': nowIso,
        },
      );
    });
  }

  /// مزامنة أرصدة `warehouse_stocks` في وضع المخزن الواحد مع `items.quantity`
  /// وإرجاع عدد الصفوف التي تم إصلاحها أو استكمالها.
  Future<int> alignSingleWarehouseMirrorFromItems({
    bool emitSync = true,
  }) async {
    final res = await alignSingleWarehouseMirrorWithReason(emitSync: emitSync);
    return res.updated;
  }

  /// مواءمة مرآة المخزن الرئيسي الوحيد مع إرجاع سبب صريح عند التعذّر
  /// (مثل وجود مخازن غير نشطة `active = 0` لا يجوز دمجها أو حذفها تلقائياً،
  /// أو وجود صفوف `warehouse_stocks` مكررة لنفس الصنف).
  Future<({int updated, String? blockedReason, int duplicateStockRows})>
      alignSingleWarehouseMirrorWithReason({
    bool emitSync = true,
  }) async {
    _ensureNotVisitMode();
    if (!await isWorkspaceOwner()) {
      throw StateError('مطابقة مرآة المخزن الرئيسي محصورة بمالك المنشأة فقط.');
    }
    final db = await _db;
    final ws = requireWorkspaceId;
    var updated = 0;
    String? blockedReason;
    var duplicateStockRows = 0;
    await db.transaction((txn) async {
      final whRows = await txn.query(
        'warehouses',
        columns: const ['id', 'is_default', 'active'],
        where: "workspace_id = ? AND COALESCE(deleted_at,'') = ''",
        whereArgs: [ws],
        orderBy: 'is_default DESC, id ASC',
      );
      if (whRows.length != 1) {
        final inactiveCount = whRows
            .where((r) => ((r['active'] as num?)?.toInt() ?? 1) != 1)
            .length;
        if (inactiveCount > 0) {
          blockedReason =
              'تعذّرت المطابقة الآلية لوجود $inactiveCount مخزن غير نشط (معطّل) يحتفظ بسجلات سابقة — راجعه يدوياً دون دمج تلقائي.';
        } else if (whRows.length > 1) {
          blockedReason =
              'تعمل المطابقة الآلية في وضع المخزن الرئيسي الوحيد فقط (الموجود حالياً ${whRows.length} مخازن نشطة).';
        } else {
          blockedReason = 'لا يوجد مخزن رئيسي نشط للمطابقة حالياً.';
        }
        return;
      }
      final singleWhId = (whRows.first['id'] as num).toInt();
      final nowIso = DateTime.now().toIso8601String();
      if (((whRows.first['is_default'] as num?)?.toInt() ?? 0) != 1 ||
          ((whRows.first['active'] as num?)?.toInt() ?? 1) != 1) {
        await txn.update(
          'warehouses',
          {'is_default': 1, 'active': 1, 'updated_at': nowIso},
          where: 'id = ? AND workspace_id = ?',
          whereArgs: [singleWhId, ws],
        );
      }
      final rec = await newRecorder(txn);
      final activeItems = await txn.query(
        'items',
        columns: const ['id', 'quantity', 'min_quantity'],
        where:
            "COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ? AND COALESCE(archived, 0) = 0 AND (deleted_at IS NULL OR TRIM(deleted_at) = '' OR LOWER(TRIM(deleted_at)) = 'null') AND COALESCE(is_deleted, 0) = 0",
        whereArgs: [ws, ws],
      );
      final existingRows = await txn.query(
        'warehouse_stocks',
        where: 'workspace_id = ? AND warehouse_id = ?',
        whereArgs: [ws, singleWhId],
      );
      final byItemRows = <int, List<Map<String, Object?>>>{};
      for (final r in existingRows) {
        final iid = (r['item_id'] as num?)?.toInt();
        if (iid == null) continue;
        byItemRows.putIfAbsent(iid, () => <Map<String, Object?>>[]).add(r);
      }
      for (final it in activeItems) {
        final itemId = (it['id'] as num?)?.toInt();
        if (itemId == null) continue;
        final itemQty = StockLedgerMath.roundQty(
          ((it['quantity'] as num?) ?? 0).toDouble(),
        );
        final itemMin = ((it['min_quantity'] as num?) ?? 0).toDouble();
        final curRows = byItemRows[itemId];
        if (curRows == null || curRows.isEmpty) {
          final wsId = newGlobalId();
          final wsRow = <String, Object?>{
            'id': wsId,
            'workspace_id': ws,
            'warehouse_id': singleWhId,
            'item_id': itemId,
            'quantity': itemQty,
            'min_quantity': itemMin,
            'updated_at': nowIso,
          };
          await txn.insert('warehouse_stocks', wsRow);
          if (emitSync && hasDeviceId) {
            await rec.record(
              entityType: EntityKind.warehouseStock,
              entityId: '$wsId',
              opType: OpKind.create,
              payload: wsRow,
            );
          }
          updated++;
        } else if (curRows.length > 1) {
          duplicateStockRows += curRows.length - 1;
          DiagnosticLogger.instance.recordError(
            'warehouse_mirror.duplicate_rows',
            StateError(
              'تم رصد ${curRows.length} صفوف مكررة في warehouse_stocks للصنف #$itemId داخل المخزن #$singleWhId — تم تخطي الاستبدال الصامت.',
            ),
          );
          continue;
        } else {
          final curWs = curRows.first;
          final curQty = StockLedgerMath.roundQty(
            ((curWs['quantity'] as num?) ?? 0).toDouble(),
          );
          if ((curQty - itemQty).abs() > 0.0001) {
            final wsId = (curWs['id'] as num).toInt();
            await StockWriteGateway.writeWarehouseStockQuantityInTxn(
              txn,
              rowId: wsId,
              quantity: itemQty,
              updatedAt: nowIso,
            );
            if (emitSync && hasDeviceId) {
              await rec.record(
                entityType: EntityKind.warehouseStock,
                entityId: '$wsId',
                opType: OpKind.update,
                payload: {
                  ...curWs,
                  'quantity': itemQty,
                  'updated_at': nowIso,
                },
              );
            }
            updated++;
          }
        }
      }
      if (duplicateStockRows > 0 && blockedReason == null) {
        blockedReason =
            'تم رصد $duplicateStockRows صف مكرر في أرصدة المخزن — تم تخطي استبدالها تلقائياً لحماية البيانات.';
      }
    });
    return (
      updated: updated,
      blockedReason: blockedReason,
      duplicateStockRows: duplicateStockRows,
    );
  }

  Future<List<WarehouseStock>> warehouseStocks({
    int? warehouseId,
    int? itemId,
  }) async {
    final db = await _db;
    final whereParts = <String>['workspace_id = ?'];
    final args = <Object?>[requireWorkspaceId];
    if (warehouseId != null) {
      whereParts.add('warehouse_id = ?');
      args.add(warehouseId);
    }
    if (itemId != null) {
      whereParts.add('item_id = ?');
      args.add(itemId);
    }
    final rows = await db.query(
      'warehouse_stocks',
      where: whereParts.join(' AND '),
      whereArgs: args,
      orderBy: 'warehouse_id ASC, item_id ASC',
    );
    return rows.map(WarehouseStock.fromMap).toList();
  }

  Future<List<({Warehouse warehouse, double quantity, double minQuantity})>>
      itemWarehouseBreakdown(int itemId) async {
    final whs = await warehouses(includeInactive: true);
    final stocks = await warehouseStocks(itemId: itemId);
    final byWh = <int, WarehouseStock>{
      for (final s in stocks) s.warehouseId: s,
    };
    return [
      for (final w in whs)
        if (w.active || ((byWh[w.id]?.quantity ?? 0.0).abs() > 0.0001))
          (
            warehouse: w,
            quantity: byWh[w.id]?.quantity ?? 0.0,
            minQuantity: byWh[w.id]?.minQuantity ?? 0.0,
          ),
    ];
  }

  Future<List<WarehouseTransfer>> warehouseTransfers({int limit = 100}) async {
    final db = await _db;
    final rows = await db.query(
      'warehouse_transfers',
      where: "workspace_id = ? AND COALESCE(deleted_at,'') = ''",
      whereArgs: [requireWorkspaceId],
      orderBy: 'date DESC, id DESC',
      limit: limit,
    );
    if (rows.isEmpty) return const <WarehouseTransfer>[];
    final ids = rows.map((r) => r['id']).whereType<int>().toList();
    final itemsByTr = <int, List<WarehouseTransferItem>>{};
    if (ids.isNotEmpty) {
      final ph = List.filled(ids.length, '?').join(',');
      final lineRows = await db.query(
        'warehouse_transfer_items',
        where: 'transfer_id IN ($ph)',
        whereArgs: ids,
        orderBy: 'id ASC',
      );
      for (final l in lineRows) {
        final trId = (l['transfer_id'] as num?)?.toInt();
        if (trId != null) {
          (itemsByTr[trId] ??= <WarehouseTransferItem>[])
              .add(WarehouseTransferItem.fromMap(l));
        }
      }
    }
    return [
      for (final r in rows)
        WarehouseTransfer.fromMap(
          r,
          items: itemsByTr[(r['id'] as num?)?.toInt()] ?? const [],
        ),
    ];
  }

  /// إنشاء سند تحويل مخزني ذري بين مخزنين مع الحفاظ التام على إجمالي رصيد الصنف (`items.quantity`).
  Future<int> createWarehouseTransfer({
    required int fromWarehouseId,
    required int toWarehouseId,
    required List<WarehouseTransferItem> items,
    String notes = '',
    DateTime? date,
  }) async {
    _ensureNotVisitMode();
    if (fromWarehouseId == toWarehouseId) {
      throw StateError('اختر مخزنين مختلفين للتحويل بينهما.');
    }
    if (items.isEmpty) {
      throw StateError('أضف صنفاً واحداً على الأقل للتحويل.');
    }
    final seenItemIds = <int>{};
    for (final line in items) {
      if (!seenItemIds.add(line.itemId)) {
        throw StateError('لا يمكن تكرار نفس الصنف («${line.itemName}») في أكثر من سطر بالسند.');
      }
      if (!line.qty.isFinite || line.qty <= 0) {
        throw StateError('الكمية المحولة لكل صنف يجب أن تكون أكبر من صفر.');
      }
    }
    await _ensureCan('manage_warehouses');
    final db = await _db;
    final dt = date ?? DateTime.now();
    final nowIso = DateTime.now().toIso8601String();
    late final int transferId;

    await db.transaction((txn) async {
      final actorId = await _effectiveActorUserId(executor: txn);
      final rec = await newRecorder(txn);
      final number = await _nextSequence(
        txn,
        'counter_wh_transfer',
        table: 'warehouse_transfers',
      );

      final fromWhRows = await txn.query('warehouses',
          where: "id = ? AND workspace_id = ? AND COALESCE(deleted_at,'') = ''",
          whereArgs: [fromWarehouseId, requireWorkspaceId],
          limit: 1);
      final toWhRows = await txn.query('warehouses',
          where: "id = ? AND workspace_id = ? AND COALESCE(deleted_at,'') = ''",
          whereArgs: [toWarehouseId, requireWorkspaceId],
          limit: 1);
      if (fromWhRows.isEmpty || toWhRows.isEmpty) {
        throw StateError('أحد المخزنين غير موجود أو محذوف.');
      }
      final fromName = '${fromWhRows.first['name'] ?? ''}'.trim();
      final toName = '${toWhRows.first['name'] ?? ''}'.trim();

      transferId = newGlobalId();
      final trMap = <String, Object?>{
        'id': transferId,
        'workspace_id': requireWorkspaceId,
        'number': number.startsWith('TX-')
            ? number.replaceFirst('TX-', 'WT-')
            : 'WT-$number',
        'from_warehouse_id': fromWarehouseId,
        'to_warehouse_id': toWarehouseId,
        'status': 'completed',
        'notes': notes.trim(),
        'created_by_user_id': actorId,
        'device_id': _deviceId ?? '',
        'date': dt.toIso8601String(),
        'deleted_at': '',
        'created_at': nowIso,
        'updated_at': nowIso,
      };
      await txn.insert('warehouse_transfers', trMap);

      final savedLines = <Map<String, Object?>>[];
      for (final line in items) {
        final itRows = await txn.query(
          'items',
          columns: ['id', 'name', 'unit'],
          where: 'id = ?',
          whereArgs: [line.itemId],
          limit: 1,
        );
        if (itRows.isEmpty) {
          throw StateError('الصنف «${line.itemName}» غير موجود.');
        }
        final itemName = '${itRows.first['name'] ?? line.itemName}'.trim();
        final itemUnit = '${itRows.first['unit'] ?? line.unit}'.trim();
        final baseQty = line.qty *
            ((line.unitFactor.isFinite && line.unitFactor > 0)
                ? line.unitFactor
                : 1.0);

        // حظر التحويل بالسالب من المخزن المصدر مطلقاً بغض النظر عن إعداد السالب أو نشاط المنشأة
        await _adjustWarehouseStockInTxn(
          txn,
          rec,
          warehouseId: fromWarehouseId,
          itemId: line.itemId,
          itemName: itemName,
          unit: itemUnit,
          delta: -baseQty,
          allowNegative: false,
          fromTransferId: transferId,
        );
        final totalAfter = await _adjustWarehouseStockInTxn(
          txn,
          rec,
          warehouseId: toWarehouseId,
          itemId: line.itemId,
          itemName: itemName,
          unit: itemUnit,
          delta: baseQty,
          allowNegative: true,
          fromTransferId: transferId,
        );
        await StockWriteGateway.writeItemQuantityInTxn(
          txn,
          itemId: line.itemId,
          quantity: totalAfter,
          updatedAt: nowIso,
        );

        final lineId = newGlobalId();
        final lm = <String, Object?>{
          'id': lineId,
          'transfer_id': transferId,
          'item_id': line.itemId,
          'item_name': itemName,
          'qty': line.qty,
          'unit': line.unit,
          'unit_factor': line.unitFactor,
        };
        await txn.insert('warehouse_transfer_items', lm);
        savedLines.add(lm);
      }

      await rec.record(
        entityType: EntityKind.warehouseTransfer,
        entityId: '$transferId',
        opType: OpKind.create,
        payload: {...trMap, 'items': savedLines, '__stock_synced': 1},
      );
      await logActivityTx(
        txn,
        'تحويل مخزني من $fromName إلى $toName (${items.length} صنف)',
        'warehouse_transfer',
        '$transferId',
      );
    });
    return transferId;
  }

  /// إرجاع / عكس سند تحويل مخزني معتمد بإنشاء سند عكسي وتوثيق أثر التدقيق.
  Future<int> reverseWarehouseTransfer(
    int transferId, {
    String reason = '',
  }) async {
    _ensureNotVisitMode();
    await _ensureCan('manage_warehouses');
    final db = await _db;
    final nowDt = DateTime.now();
    final nowIso = nowDt.toIso8601String();
    late final int reversalId;

    await db.transaction((txn) async {
      final actorId = await _effectiveActorUserId(executor: txn);
      final rec = await newRecorder(txn);

      final trRows = await txn.query(
        'warehouse_transfers',
        where: "id = ? AND workspace_id = ? AND COALESCE(deleted_at,'') = ''",
        whereArgs: [transferId, requireWorkspaceId],
        limit: 1,
      );
      if (trRows.isEmpty) {
        throw StateError('سند التحويل غير موجود أو محذوف.');
      }
      final orig = trRows.first;
      final origStatus = '${orig['status'] ?? ''}'.trim();
      if (origStatus == 'reversed') {
        throw StateError('هذا السند معكوس مسبقاً ولا يمكن عكسه مرة أخرى.');
      }

      final fromWhId = (orig['from_warehouse_id'] as num).toInt();
      final toWhId = (orig['to_warehouse_id'] as num).toInt();
      final origNumber = '${orig['number'] ?? '#$transferId'}'.trim();

      final toWhRows = await txn.query('warehouses',
          where: "id = ? AND workspace_id = ? AND COALESCE(deleted_at,'') = ''",
          whereArgs: [toWhId, requireWorkspaceId],
          limit: 1);
      final toName = toWhRows.isNotEmpty ? '${toWhRows.first['name'] ?? ''}'.trim() : '#$toWhId';

      final itemsRows = await txn.query(
        'warehouse_transfer_items',
        where: 'transfer_id = ?',
        whereArgs: [transferId],
      );
      if (itemsRows.isEmpty) {
        throw StateError('لا توجد أصناف مسجلة في هذا السند لعكسها.');
      }

      // 1. التحقق من توفر الكميات في مخزن الوجهة الأصلي (toWhId) قبل الإرجاع
      for (final r in itemsRows) {
        final itemId = (r['item_id'] as num).toInt();
        final itemName = '${r['item_name'] ?? ''}'.trim();
        final qty = ((r['qty'] as num?) ?? 0).toDouble();
        final factor = ((r['unit_factor'] as num?) ?? 1.0).toDouble();
        final baseQty = qty * (factor > 0 ? factor : 1.0);

        final toStockRows = await txn.query(
          'warehouse_stocks',
          where: 'workspace_id = ? AND warehouse_id = ? AND item_id = ?',
          whereArgs: [requireWorkspaceId, toWhId, itemId],
          limit: 1,
        );
        final currentToQty = toStockRows.isNotEmpty
            ? (((toStockRows.first['quantity'] as num?) ?? 0).toDouble())
            : 0.0;
        if (Fmt.moneyGt(baseQty, currentToQty)) {
          throw StateError(
            'تعذّر إرجاع التحويل: الكمية المتاحة من «$itemName» في مخزن الوجهة ($toName) '
            'هي ${Fmt.qty(currentToQty)} وهي أقل من الكمية المطلوب إرجاعها (${Fmt.qty(baseQty)}).',
          );
        }
      }

      // 2. إنشاء سند التحويل العكسي (من toWhId إلى fromWhId)
      final number = await _nextSequence(
        txn,
        'counter_wh_transfer',
        table: 'warehouse_transfers',
      );
      reversalId = newGlobalId();
      final revNotes = 'عكس سند تحويل $origNumber${reason.trim().isNotEmpty ? ' — ${reason.trim()}' : ''}'.trim();
      final revMap = <String, Object?>{
        'id': reversalId,
        'workspace_id': requireWorkspaceId,
        'number': number.startsWith('TX-')
            ? number.replaceFirst('TX-', 'WT-')
            : 'WT-$number',
        'from_warehouse_id': toWhId,
        'to_warehouse_id': fromWhId,
        'status': 'completed',
        'notes': revNotes,
        'created_by_user_id': actorId,
        'device_id': _deviceId ?? '',
        'date': nowDt.toIso8601String(),
        'deleted_at': '',
        'created_at': nowIso,
        'updated_at': nowIso,
      };
      await txn.insert('warehouse_transfers', revMap);

      final savedRevLines = <Map<String, Object?>>[];
      for (final r in itemsRows) {
        final itemId = (r['item_id'] as num).toInt();
        final itemName = '${r['item_name'] ?? ''}'.trim();
        final unit = '${r['unit'] ?? ''}'.trim();
        final qty = ((r['qty'] as num?) ?? 0).toDouble();
        final factor = ((r['unit_factor'] as num?) ?? 1.0).toDouble();
        final baseQty = qty * (factor > 0 ? factor : 1.0);

        // خصم من مخزن الوجهة السابق (بدون سالب)
        await _adjustWarehouseStockInTxn(
          txn,
          rec,
          warehouseId: toWhId,
          itemId: itemId,
          itemName: itemName,
          unit: unit,
          delta: -baseQty,
          allowNegative: false,
          fromTransferId: reversalId,
        );

        // إضافة لمخزن المصدر السابق
        final totalAfter = await _adjustWarehouseStockInTxn(
          txn,
          rec,
          warehouseId: fromWhId,
          itemId: itemId,
          itemName: itemName,
          unit: unit,
          delta: baseQty,
          allowNegative: true,
          fromTransferId: reversalId,
        );

        await StockWriteGateway.writeItemQuantityInTxn(
          txn,
          itemId: itemId,
          quantity: totalAfter,
          updatedAt: nowIso,
        );

        final revLineId = newGlobalId();
        final revLm = <String, Object?>{
          'id': revLineId,
          'transfer_id': reversalId,
          'item_id': itemId,
          'item_name': itemName,
          'qty': qty,
          'unit': unit,
          'unit_factor': factor,
        };
        await txn.insert('warehouse_transfer_items', revLm);
        savedRevLines.add(revLm);
      }

      // 3. تعليم السند الأصلي بحالة 'reversed' وتوثيق السند العكسي
      final updatedOrigNotes = [
        if ('${orig['notes'] ?? ''}'.trim().isNotEmpty) '${orig['notes']}'.trim(),
        '[REVERSED_BY:${revMap['number']}]',
      ].join('\n');

      await txn.update(
        'warehouse_transfers',
        {
          'status': 'reversed',
          'notes': updatedOrigNotes,
          'updated_at': nowIso,
        },
        where: 'id = ?',
        whereArgs: [transferId],
      );

      // 4. تسجيل عمليات المزامنة
      await rec.record(
        entityType: EntityKind.warehouseTransfer,
        entityId: '$transferId',
        opType: OpKind.update,
        payload: {
          ...orig,
          'status': 'reversed',
          'notes': updatedOrigNotes,
          'updated_at': nowIso,
        },
      );
      await rec.record(
        entityType: EntityKind.warehouseTransfer,
        entityId: '$reversalId',
        opType: OpKind.create,
        payload: {...revMap, 'items': savedRevLines, '__stock_synced': 1},
      );

      // 5. تسجيل النشاط
      await logActivityTx(
        txn,
        'عكس سند التحويل المخزني $origNumber وإنشاء سند عكسي ${revMap['number']}',
        'warehouse_transfer',
        '$reversalId',
      );
    });
    return reversalId;
  }

  // ==================== 3) الموظفون والرواتب والسلف ====================

  /// أرصدة السلف القائمة مفصولة حسب الموظف والعملة لمنع خلط العملات.
  Future<Map<int, Map<String, double>>> employeeOutstandingAdvancesByCurrency({
    DatabaseExecutor? executor,
  }) async {
    final ex = executor ?? await _db;
    final out = <int, Map<String, double>>{};
    try {
      final rows = await ex.rawQuery('''
        SELECT employee_id,
               UPPER(TRIM(COALESCE(NULLIF(currency, ''), 'YER'))) AS cur,
               SUM(CASE
                 WHEN kind = 'advance' THEN amount
                 WHEN kind = 'repayment' THEN -amount
                 ELSE 0
               END) AS balance
        FROM employee_ledger
        WHERE workspace_id = ? AND COALESCE(deleted_at,'') = ''
        GROUP BY employee_id, cur
      ''', [requireWorkspaceId]);
      for (final r in rows) {
        final eid = (r['employee_id'] as num?)?.toInt();
        final cur = '${r['cur'] ?? 'YER'}'.trim().toUpperCase();
        if (eid == null || cur.isEmpty) continue;
        final bal = ((r['balance'] as num?) ?? 0.0).toDouble();
        if (bal > 0) {
          out.putIfAbsent(eid, () => <String, double>{})[cur] = bal;
        }
      }
    } catch (e) {
      debugPrint('employeeOutstandingAdvancesByCurrency error: $e');
      rethrow;
    }
    return out;
  }

  Future<double> _employeeAdvanceBalanceInTxn(
    DatabaseExecutor ex, {
    required int employeeId,
    required String currency,
  }) async {
    final cur = currency.trim().isEmpty ? 'YER' : currency.trim().toUpperCase();
    final rows = await ex.rawQuery('''
      SELECT SUM(CASE
               WHEN kind = 'advance' THEN amount
               WHEN kind = 'repayment' THEN -amount
               ELSE 0
             END) AS balance
      FROM employee_ledger
      WHERE workspace_id = ?
        AND employee_id = ?
        AND UPPER(TRIM(COALESCE(NULLIF(currency, ''), 'YER'))) = ?
        AND COALESCE(deleted_at,'') = ''
    ''', [requireWorkspaceId, employeeId, cur]);
    if (rows.isEmpty) return 0.0;
    final bal = ((rows.first['balance'] as num?) ?? 0.0).toDouble();
    return bal > 0 ? bal : 0.0;
  }

  /// رصيد السلف القائم لكل موظف بعملته المعتمدة فقط (دون خلط عملات).
  Future<Map<int, double>> employeeOutstandingAdvances() async {
    final db = await _db;
    final out = <int, double>{};
    try {
      final empRows = await db.query(
        'employees',
        columns: const ['id', 'currency'],
        where: "workspace_id = ? AND COALESCE(deleted_at,'') = ''",
        whereArgs: [requireWorkspaceId],
      );
      final byCur = await employeeOutstandingAdvancesByCurrency(executor: db);
      for (final er in empRows) {
        final eid = (er['id'] as num?)?.toInt();
        if (eid == null) continue;
        final empCur =
            '${er['currency'] ?? 'YER'}'.trim().isEmpty
                ? 'YER'
                : '${er['currency']}'.trim().toUpperCase();
        out[eid] = byCur[eid]?[empCur] ?? 0.0;
      }
    } catch (e) {
      debugPrint('employeeOutstandingAdvances error: $e');
      rethrow;
    }
    return out;
  }

  Future<List<Employee>> employees({bool includeInactive = false}) async {
    final db = await _db;
    final rows = await db.query(
      'employees',
      where: includeInactive
          ? "workspace_id = ? AND COALESCE(deleted_at,'') = ''"
          : "workspace_id = ? AND COALESCE(deleted_at,'') = '' AND COALESCE(active, 1) = 1",
      whereArgs: [requireWorkspaceId],
      orderBy: 'active DESC, name COLLATE NOCASE ASC',
    );
    final advances = await employeeOutstandingAdvances();
    return [
      for (final r in rows)
        Employee.fromMap(
          r,
          outstandingAdvances:
              advances[(r['id'] as num?)?.toInt()] ?? 0.0,
        ),
    ];
  }

  Future<int> saveEmployee(Employee e) async {
    _ensureNotVisitMode();
    if (e.name.trim().isEmpty) {
      throw StateError('أدخل اسم الموظف.');
    }
    await _ensureCan('manage_employees');
    final db = await _db;
    final nowIso = DateTime.now().toIso8601String();
    late final int id;
    await db.transaction((txn) async {
      final rec = await newRecorder(txn);
      final map = e.toMap()
        ..['workspace_id'] = requireWorkspaceId
        ..['name'] = e.name.trim()
        ..['updated_at'] = nowIso
        ..['deleted_at'] = '';
      if (e.id == null) {
        id = newGlobalId();
        map['id'] = id;
        map['created_at'] = nowIso;
        await txn.insert('employees', map);
        await rec.record(
          entityType: EntityKind.employee,
          entityId: '$id',
          opType: OpKind.create,
          payload: map,
        );
      } else {
        id = e.id!;
        map.remove('id');
        await txn.update(
          'employees',
          map,
          where: 'id = ? AND workspace_id = ?',
          whereArgs: [id, requireWorkspaceId],
        );
        await rec.record(
          entityType: EntityKind.employee,
          entityId: '$id',
          opType: OpKind.update,
          payload: {...map, 'id': id},
        );
      }
      await logActivityTx(
        txn,
        e.id == null ? 'إضافة موظف: ${e.name}' : 'تحديث بيانات موظف: ${e.name}',
        'employee',
        '$id',
      );
    });
    return id;
  }

  Future<void> deleteEmployee(int id) async {
    _ensureNotVisitMode();
    await _ensureCan('manage_employees');
    final db = await _db;
    final rows = await db.query(
      'employees',
      where: 'id = ? AND workspace_id = ?',
      whereArgs: [id, requireWorkspaceId],
      limit: 1,
    );
    if (rows.isEmpty) return;
    final nowIso = DateTime.now().toIso8601String();
    await db.transaction((txn) async {
      final actorId = await _effectiveActorUserId(executor: txn);
      final rec = await newRecorder(txn);
      await txn.update(
        'employees',
        {
          'deleted_at': nowIso,
          'deleted_by': actorId,
          'active': 0,
          'updated_at': nowIso,
        },
        where: 'id = ? AND workspace_id = ?',
        whereArgs: [id, requireWorkspaceId],
      );
      await rec.record(
        entityType: EntityKind.employee,
        entityId: '$id',
        opType: OpKind.delete_,
        payload: {
          ...rows.first,
          'deleted_at': nowIso,
          'active': 0,
          'updated_at': nowIso,
        },
      );
    });
  }

  Future<List<EmployeeLedgerEntry>> employeeLedger(int employeeId) async {
    final db = await _db;
    final rows = await db.query(
      'employee_ledger',
      where: "workspace_id = ? AND employee_id = ? AND COALESCE(deleted_at,'') = ''",
      whereArgs: [requireWorkspaceId, employeeId],
      orderBy: 'date DESC, id DESC',
    );
    return rows.map(EmployeeLedgerEntry.fromMap).toList();
  }

  Future<int?> _findPayrollExpenseCategoryId(DatabaseExecutor txn) async {
    try {
      final rows = await txn.query(
        'expense_categories',
        columns: ['id'],
        where:
            "workspace_id = ? AND name LIKE '%رواتب%' AND COALESCE(deleted_at,'') = ''",
        whereArgs: [requireWorkspaceId],
        limit: 1,
      );
      if (rows.isNotEmpty) return (rows.first['id'] as num?)?.toInt();
    } catch (e) {
      debugPrint('_findPayrollExpenseCategoryId error: $e');
    }
    return null;
  }

  Future<int> addEmployeeLedgerEntry({
    required int employeeId,
    required EmployeeLedgerKind kind,
    required double amount,
    String currency = 'YER',
    String periodMonth = '',
    int? cashboxId,
    String notes = '',
    DateTime? date,
    bool recordCashAndExpense = true,
  }) async {
    _ensureNotVisitMode();
    if (!amount.isFinite || amount <= 0) {
      throw StateError('أدخل مبلغاً صحيحاً أكبر من صفر.');
    }
    await _ensureCan('manage_payroll');
    final db = await _db;
    final empRows = await db.query(
      'employees',
      where: "id = ? AND workspace_id = ? AND COALESCE(deleted_at,'') = ''",
      whereArgs: [employeeId, requireWorkspaceId],
      limit: 1,
    );
    if (empRows.isEmpty) {
      throw StateError('الموظف غير موجود.');
    }
    final emp = Employee.fromMap(empRows.first);
    final empCur =
        emp.currency.trim().isEmpty ? 'YER' : emp.currency.trim().toUpperCase();
    final effCur =
        currency.trim().isEmpty ? empCur : currency.trim().toUpperCase();
    if (effCur != empCur) {
      throw StateError(
        'عملة القيد ($effCur) لا تطابق عملة الموظف المعتمدة ($empCur).',
      );
    }
    String wsMode;
    try {
      wsMode = await workspaceMode().timeout(
        const Duration(seconds: 2),
        onTimeout: () => 'standalone',
      );
    } catch (_) {
      wsMode = 'standalone';
    }
    final newSync = wsMode == 'standalone' ? 'synced' : 'pending';
    final dt = date ?? DateTime.now();
    final nowIso = DateTime.now().toIso8601String();
    late final int entryId;

    await db.transaction((txn) async {
      // [R3-H01] منع سداد سلفة بأكثر من رصيد السلفة القائم للموظف.
      if (kind == EmployeeLedgerKind.repayment) {
        final availAdvance = await _employeeAdvanceBalanceInTxn(
          txn,
          employeeId: employeeId,
          currency: empCur,
        );
        if (amount > availAdvance + Fmt.moneyEpsilon) {
          throw StateError(
            'مبلغ سداد السلفة ($amount $empCur) يتجاوز رصيد السلف الفعلي للموظف ($availAdvance $empCur).',
          );
        }
      }
      // [R3-H01] التحقق من مطابقة نوع وعملة الحساب المرتبط بالموظف (إن وجد).
      AccountKind resolvedEmpAccKind = AccountKind.general;
      if (emp.accountId != null) {
        final empAccRows = await txn.query(
          'accounts',
          columns: const ['kind', 'currency', 'name'],
          where: 'id = ?',
          whereArgs: [emp.accountId!],
          limit: 1,
        );
        if (empAccRows.isNotEmpty) {
          final accKindRaw = '${empAccRows.first['kind'] ?? 'general'}'.trim();
          resolvedEmpAccKind = AccountKind.fromCode(accKindRaw);
          final accCur =
              '${empAccRows.first['currency'] ?? ''}'.trim().toUpperCase();
          if (accCur.isNotEmpty && accCur != effCur) {
            throw StateError(
              'عملة قيد الموظف ($effCur) لا تطابق عملة الحساب المرتبط «${empAccRows.first['name'] ?? ''}» ($accCur).',
            );
          }
        }
      }
      final actorId = await _effectiveActorUserId(executor: txn);
      final rec = await newRecorder(txn);
      int? linkedTxId;
      int? usedCbId = cashboxId;

      if (recordCashAndExpense &&
          (kind == EmployeeLedgerKind.salary ||
              kind == EmployeeLedgerKind.advance ||
              kind == EmployeeLedgerKind.bonus ||
              kind == EmployeeLedgerKind.repayment)) {
        final isReimbursementIn = kind == EmployeeLedgerKind.repayment;
        final opType = isReimbursementIn ? OpType.inflow : OpType.expense;
        final payrollCatId =
            isReimbursementIn ? null : await _findPayrollExpenseCategoryId(txn);
        final txRef = await _nextSequence(txn, 'counter_tx', table: 'transactions');
        final desc =
            '${kind.label} — ${emp.name}${periodMonth.isNotEmpty ? ' ($periodMonth)' : ''}';
        linkedTxId = newGlobalId();
        final txMap = <String, Object?>{
          'id': linkedTxId,
          'workspace_id': requireWorkspaceId,
          'account_id': emp.accountId,
          'account_kind': resolvedEmpAccKind.code,
          'type': opType.code,
          'amount': amount,
          'currency': effCur,
          'rate': (await _loadCurrencyRatesInEx(txn))[effCur.toUpperCase()] ?? 1.0,
          'sign': isReimbursementIn ? '+' : '-',
          'description': desc,
          'reference': txRef,
          'category': isReimbursementIn ? 'سداد سلفة' : 'رواتب وأجور',
          'expense_category_id': payrollCatId,
          'cashbox_id': usedCbId,
          'notes': notes.trim(),
          'status': 'done',
          'sync_state': newSync,
          'device_id': _deviceId ?? '',
          'created_by_user_id': actorId,
          'date': dt.toIso8601String(),
          'deleted_at': '',
          'created_at': nowIso,
          'updated_at': nowIso,
        };
        final txRate = ((txMap['rate'] as num?)?.toDouble() ?? 1.0);
        await txn.insert('transactions', txMap);
        usedCbId = await _syncCashboxMoveForTxInTxn(
          txn,
          rec,
          txId: linkedTxId,
          type: opType,
          amount: amount,
          currency: effCur,
          rate: txRate,
          explicitCashboxId: usedCbId,
          date: dt,
          description: desc,
          refKind: 'employee_${kind.code}',
          actorUserId: actorId,
        );
        if (usedCbId != null) {
          txMap['cashbox_id'] = usedCbId;
        }
        await rec.record(
          entityType: EntityKind.tx,
          entityId: '$linkedTxId',
          opType: OpKind.create,
          payload: {...txMap, 'items': const <Map<String, Object?>>[]},
        );
      }

      entryId = newGlobalId();
      final row = <String, Object?>{
        'id': entryId,
        'workspace_id': requireWorkspaceId,
        'employee_id': employeeId,
        'kind': kind.code,
        'amount': amount,
        'currency': effCur,
        'period_month': periodMonth.trim(),
        'cashbox_id': usedCbId,
        'tx_id': linkedTxId,
        'notes': notes.trim(),
        'created_by_user_id': actorId,
        'device_id': _deviceId ?? '',
        'date': dt.toIso8601String(),
        'deleted_at': '',
        'created_at': nowIso,
        'updated_at': nowIso,
      };
      await txn.insert('employee_ledger', row);
      await rec.record(
        entityType: EntityKind.employeeLedger,
        entityId: '$entryId',
        opType: OpKind.create,
        payload: row,
      );
      await logActivityTx(
        txn,
        '${kind.label} للموظف ${emp.name}: $amount $effCur',
        'employee_ledger',
        '$entryId',
      );
    });
    return entryId;
  }

  /// صرف راتب شهري متكامل (الراتب الأساسي + المكافأة - الخصم - استقطاع السلف).
  Future<({int salaryEntryId, double netPaid})> payEmployeeSalary({
    required int employeeId,
    required String periodMonth,
    double? baseSalaryOverride,
    double bonus = 0,
    double deduction = 0,
    double advanceDeduction = 0,
    int? cashboxId,
    String notes = '',
    DateTime? date,
  }) async {
    _ensureNotVisitMode();
    await _ensureCan('manage_payroll');
    final normPeriod = periodMonth.trim();
    if (normPeriod.isEmpty) {
      throw StateError('حدد شهر الراتب.');
    }
    final db = await _db;
    final empRows = await db.query(
      'employees',
      where: "id = ? AND workspace_id = ? AND COALESCE(deleted_at,'') = ''",
      whereArgs: [employeeId, requireWorkspaceId],
      limit: 1,
    );
    if (empRows.isEmpty) {
      throw StateError('الموظف غير موجود.');
    }
    final emp = Employee.fromMap(empRows.first);
    final base = baseSalaryOverride ?? emp.baseSalary;
    if (!base.isFinite || base <= 0) {
      throw StateError('أدخل مبلغ الراتب الأساسي أكبر من صفر.');
    }
    if (!bonus.isFinite ||
        bonus < 0 ||
        !deduction.isFinite ||
        deduction < 0 ||
        !advanceDeduction.isFinite ||
        advanceDeduction < 0) {
      throw StateError(
          'أدخل قيماً صحيحة غير سالبة للمكافأة والخصم واستقطاع السلفة.');
    }
    final netPaid = (base + bonus - deduction - advanceDeduction);
    if (netPaid < 0) {
      throw StateError('إجمالي الخصومات واستقطاع السلف يتجاوز الراتب المستحق.');
    }

    String wsMode;
    try {
      wsMode = await workspaceMode().timeout(
        const Duration(seconds: 2),
        onTimeout: () => 'standalone',
      );
    } catch (_) {
      wsMode = 'standalone';
    }
    final newSync = wsMode == 'standalone' ? 'synced' : 'pending';
    final dt = date ?? DateTime.now();
    final nowIso = DateTime.now().toIso8601String();
    late final int salaryEntryId;

    final empCur =
        emp.currency.trim().isEmpty ? 'YER' : emp.currency.trim().toUpperCase();
    await db.transaction((txn) async {
      final dupSalary = await txn.query(
        'employee_ledger',
        columns: const ['id'],
        where:
            "workspace_id = ? AND employee_id = ? AND kind = ? AND TRIM(COALESCE(period_month,'')) = ? AND COALESCE(deleted_at,'') = ''",
        whereArgs: [
          requireWorkspaceId,
          employeeId,
          EmployeeLedgerKind.salary.code,
          normPeriod,
        ],
        limit: 1,
      );
      if (dupSalary.isNotEmpty) {
        throw StateError('تم صرف راتب شهر $normPeriod لهذا الموظف مسبقاً.');
      }
      if (advanceDeduction > 0) {
        final availAdvance = await _employeeAdvanceBalanceInTxn(
          txn,
          employeeId: employeeId,
          currency: empCur,
        );
        if (advanceDeduction > availAdvance + Fmt.moneyEpsilon) {
          throw StateError(
            'استقطاع السلفة ($advanceDeduction $empCur) يتجاوز رصيد السلف الفعلي للموظف ($availAdvance $empCur).',
          );
        }
      }
      final actorId = await _effectiveActorUserId(executor: txn);
      final rec = await newRecorder(txn);
      int? linkedTxId;
      int? usedCbId = netPaid > 0 ? cashboxId : null;

      if (netPaid > 0) {
        final payrollCatId = await _findPayrollExpenseCategoryId(txn);
        final txRef = await _nextSequence(txn, 'counter_tx', table: 'transactions');
        final desc = 'صرف راتب شهر $periodMonth — ${emp.name}';
        linkedTxId = newGlobalId();
        final txMap = <String, Object?>{
          'id': linkedTxId,
          'workspace_id': requireWorkspaceId,
          'account_id': emp.accountId,
          'account_kind': AccountKind.general.code,
          'type': OpType.expense.code,
          'amount': netPaid,
          'currency': emp.currency,
          'rate': (await _loadCurrencyRatesInEx(txn))[empCur] ?? 1.0,
          'sign': '-',
          'description': desc,
          'reference': txRef,
          'category': 'رواتب وأجور',
          'expense_category_id': payrollCatId,
          'cashbox_id': usedCbId,
          'notes': notes.trim(),
          'status': 'done',
          'sync_state': newSync,
          'device_id': _deviceId ?? '',
          'created_by_user_id': actorId,
          'date': dt.toIso8601String(),
          'deleted_at': '',
          'created_at': nowIso,
          'updated_at': nowIso,
        };
        final txRate = ((txMap['rate'] as num?)?.toDouble() ?? 1.0);
        await txn.insert('transactions', txMap);
        usedCbId = await _syncCashboxMoveForTxInTxn(
          txn,
          rec,
          txId: linkedTxId,
          type: OpType.expense,
          amount: netPaid,
          currency: emp.currency,
          rate: txRate,
          explicitCashboxId: usedCbId,
          date: dt,
          description: desc,
          refKind: 'payroll',
          actorUserId: actorId,
        );
        if (usedCbId != null) {
          txMap['cashbox_id'] = usedCbId;
        }
        await rec.record(
          entityType: EntityKind.tx,
          entityId: '$linkedTxId',
          opType: OpKind.create,
          payload: {...txMap, 'items': const <Map<String, Object?>>[]},
        );
      }

      salaryEntryId = newGlobalId();
      final trimmedNotes = notes.trim();
      final salaryNote = netPaid <= 0
          ? (trimmedNotes.isEmpty
              ? 'تسوية راتب بدون صرف نقدي (الصافي: 0 ${emp.currency})'
              : '$trimmedNotes (تسوية بدون صرف نقدي — الصافي: 0)')
          : (trimmedNotes.isEmpty
              ? 'صافي المصروف: ${Fmt.money(netPaid)} ${emp.currency}'
              : trimmedNotes);
      final salaryRow = <String, Object?>{
        'id': salaryEntryId,
        'workspace_id': requireWorkspaceId,
        'employee_id': employeeId,
        'kind': EmployeeLedgerKind.salary.code,
        'amount': base,
        'currency': emp.currency,
        'period_month': periodMonth.trim(),
        'cashbox_id': usedCbId,
        'tx_id': linkedTxId,
        'notes': salaryNote,
        'created_by_user_id': actorId,
        'device_id': _deviceId ?? '',
        'date': dt.toIso8601String(),
        'deleted_at': '',
        'created_at': nowIso,
        'updated_at': nowIso,
      };
      await txn.insert('employee_ledger', salaryRow);
      await rec.record(
        entityType: EntityKind.employeeLedger,
        entityId: '$salaryEntryId',
        opType: OpKind.create,
        payload: salaryRow,
      );

      Future<void> insertExtra(EmployeeLedgerKind k, double val, String label) async {
        if (val <= 0) return;
        final eid = newGlobalId();
        final r = <String, Object?>{
          'id': eid,
          'workspace_id': requireWorkspaceId,
          'employee_id': employeeId,
          'kind': k.code,
          'amount': val,
          'currency': emp.currency,
          'period_month': periodMonth.trim(),
          'cashbox_id': usedCbId,
          'tx_id': linkedTxId,
          'notes': '$label ($periodMonth)',
          'created_by_user_id': actorId,
          'device_id': _deviceId ?? '',
          'date': dt.toIso8601String(),
          'deleted_at': '',
          'created_at': nowIso,
          'updated_at': nowIso,
        };
        await txn.insert('employee_ledger', r);
        await rec.record(
          entityType: EntityKind.employeeLedger,
          entityId: '$eid',
          opType: OpKind.create,
          payload: r,
        );
      }

      await insertExtra(EmployeeLedgerKind.bonus, bonus, 'مكافأة راتب');
      await insertExtra(EmployeeLedgerKind.deduction, deduction, 'خصم مع الراتب');
      await insertExtra(
        EmployeeLedgerKind.repayment,
        advanceDeduction,
        'استقطاع سلفة من راتب',
      );
    });
    return (salaryEntryId: salaryEntryId, netPaid: netPaid);
  }

  /// عكس وحذف قيد موظف (أو مسير راتب كامل مرتبط بنفس المعاملة المالية).
  Future<int> deleteEmployeeLedgerEntry(int entryId) async {
    _ensureNotVisitMode();
    await _ensureCan('manage_payroll');
    final db = await _db;
    final nowIso = DateTime.now().toIso8601String();
    var deletedCount = 0;

    await db.transaction((txn) async {
      final rows = await txn.query(
        'employee_ledger',
        where: "id = ? AND workspace_id = ? AND COALESCE(deleted_at,'') = ''",
        whereArgs: [entryId, requireWorkspaceId],
        limit: 1,
      );
      if (rows.isEmpty) {
        throw StateError('القيد غير موجود أو تم حذفه مسبقاً.');
      }
      final target = rows.first;
      final linkedTxId = (target['tx_id'] as num?)?.toInt();
      final isSalary = '${target['kind'] ?? ''}' == EmployeeLedgerKind.salary.code;
      final actorId = await _effectiveActorUserId(executor: txn);
      final rec = await newRecorder(txn);

      List<Map<String, Object?>> batchRows;
      if (linkedTxId != null) {
        batchRows = await txn.query(
          'employee_ledger',
          where: "workspace_id = ? AND tx_id = ? AND COALESCE(deleted_at,'') = ''",
          whereArgs: [requireWorkspaceId, linkedTxId],
        );
      } else if (isSalary) {
        batchRows = await txn.query(
          'employee_ledger',
          where:
              "workspace_id = ? AND employee_id = ? AND TRIM(COALESCE(period_month,'')) = ? AND tx_id IS NULL AND date = ? AND created_at = ? AND COALESCE(deleted_at,'') = ''",
          whereArgs: [
            requireWorkspaceId,
            target['employee_id'],
            '${target['period_month'] ?? ''}'.trim(),
            target['date'],
            target['created_at'],
          ],
        );
      } else {
        batchRows = [target];
      }

      for (final r in batchRows) {
        final rid = (r['id'] as num?)?.toInt();
        if (rid == null) continue;
        await txn.update(
          'employee_ledger',
          {
            'deleted_at': nowIso,
            'deleted_by': actorId,
            'updated_at': nowIso,
          },
          where: 'id = ? AND workspace_id = ?',
          whereArgs: [rid, requireWorkspaceId],
        );
        await rec.record(
          entityType: EntityKind.employeeLedger,
          entityId: '$rid',
          opType: OpKind.delete_,
          payload: {
            ...r,
            'deleted_at': nowIso,
            'deleted_by': actorId,
            'updated_at': nowIso,
          },
        );
        deletedCount++;
      }

      if (linkedTxId != null) {
        final mvRows = await txn.query(
          'cashbox_moves',
          where: "workspace_id = ? AND tx_id = ? AND COALESCE(deleted_at,'') = ''",
          whereArgs: [requireWorkspaceId, linkedTxId],
        );
        for (final mv in mvRows) {
          final mid = (mv['id'] as num?)?.toInt();
          if (mid == null) continue;
          await txn.update(
            'cashbox_moves',
            {
              'deleted_at': nowIso,
              'deleted_by': actorId,
              'updated_at': nowIso,
            },
            where: 'id = ? AND workspace_id = ?',
            whereArgs: [mid, requireWorkspaceId],
          );
          await rec.record(
            entityType: EntityKind.cashboxMove,
            entityId: '$mid',
            opType: OpKind.delete_,
            payload: {
              ...mv,
              'deleted_at': nowIso,
              'deleted_by': actorId,
              'updated_at': nowIso,
            },
          );
        }

        final txRows = await txn.query(
          'transactions',
          where: "id = ? AND workspace_id = ? AND COALESCE(deleted_at,'') = ''",
          whereArgs: [linkedTxId, requireWorkspaceId],
          limit: 1,
        );
        if (txRows.isNotEmpty) {
          await txn.update(
            'transactions',
            {
              'deleted_at': nowIso,
              'deleted_by': actorId,
              'updated_at': nowIso,
            },
            where: 'id = ? AND workspace_id = ?',
            whereArgs: [linkedTxId, requireWorkspaceId],
          );
          await rec.record(
            entityType: EntityKind.tx,
            entityId: '$linkedTxId',
            opType: OpKind.delete_,
            payload: {
              ...txRows.first,
              'deleted_at': nowIso,
              'deleted_by': actorId,
              'updated_at': nowIso,
            },
          );
        }
      }

      await logActivityTx(
        txn,
        isSalary
            ? 'عكس مسير راتب (${target['period_month'] ?? ''}) — $deletedCount قيود'
            : 'عكس قيد موظف (#$entryId)',
        'employee_ledger',
        '$entryId',
      );
    });
    return deletedCount;
  }

  /// اسم صريح لعكس مسير راتب شهري بالكامل (يلغي الراتب والمكافآت والخصومات والسداد وحركة الصندوق المرتبطة).
  Future<int> reversePayroll(int salaryEntryId) =>
      deleteEmployeeLedgerEntry(salaryEntryId);
}
