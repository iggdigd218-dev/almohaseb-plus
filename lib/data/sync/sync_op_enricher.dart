// مُثري عمليات المزامنة والحجر الصحي (Sync Operation Enricher).
//
// يحوّل المعرفات الرقمية الخام (`item_id`, `warehouse_id`, `account_id`, `cashbox_id`, ...)
// في طابور المزامنة وجدول الحجر الصحي إلى إفصاح عربي كامل ومقروء يتضمن:
// - اسم الصنف والباركود والوحدة واسم المخزن ونوع الحركة المخزنية
// - الكميات والأسعار والمبالغ والحساب/الطرف والصندوق والجهاز والمستخدم والملاحظات.
library;

import 'dart:convert';

import 'package:sqflite/sqflite.dart';

import '../../core/format.dart';

class SyncOpEnricher {
  SyncOpEnricher._();

  static Future<bool> _hasTable(DatabaseExecutor db, String table) async {
    try {
      final rows = await db.rawQuery(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ? LIMIT 1",
        [table],
      );
      return rows.isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  static Map<String, dynamic> _parsePayload(Object? raw) {
    if (raw is Map) {
      return Map<String, dynamic>.from(raw);
    }
    if (raw is String && raw.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map) return Map<String, dynamic>.from(decoded);
      } catch (_) {}
    }
    return <String, dynamic>{};
  }

  static int? _asInt(Object? raw) {
    if (raw == null) return null;
    if (raw is int) return raw;
    if (raw is num) return raw.toInt();
    return int.tryParse('$raw'.trim());
  }

  static double? _asDouble(Object? raw) {
    if (raw == null) return null;
    if (raw is double) return raw;
    if (raw is num) return raw.toDouble();
    return double.tryParse('$raw'.trim());
  }

  static String _normEntity(Object? raw) =>
      '${raw ?? ''}'.trim().toLowerCase();

  static String _fmtNum(double v) {
    if ((v - v.roundToDouble()).abs() < 0.0001) {
      return v.round().toString();
    }
    return v.toStringAsFixed(2).replaceFirst(RegExp(r'\.?0+$'), '');
  }

  /// تسمية نوع الحركة المخزنية بالعربية.
  static String stockMoveKindLabel(String rawKind) {
    switch (rawKind.trim().toLowerCase()) {
      case 'opening':
        return 'رصيد افتتاحي';
      case 'sale':
        return 'بيع / صرف فاتورة';
      case 'purchase':
        return 'شراء / توريد فاتورة';
      case 'adjust':
        return 'جرد / تسوية رصيد';
      case 'return':
      case 'sales_return':
        return 'مرتجع مبيعات';
      case 'purchase_return':
        return 'مرتجع مشتريات';
      case 'transfer':
      case 'transfer_out':
        return 'صرف تحويل مخزني';
      case 'transfer_in':
        return 'استلام تحويل مخزني';
      case 'reversal':
        return 'قيد عكسي لإلغاء حركة';
      case 'consume':
      case 'recipe':
        return 'صرف استهلاك / إنتاج';
      case 'damage':
      case 'damaged':
        return 'إتلاف مخزون';
      default:
        return rawKind.trim();
    }
  }

  /// تسمية نوع العملية المالية / السند بالعربية.
  static String txTypeLabel(String rawType, {String docKind = ''}) {
    final dk = docKind.trim().toLowerCase();
    final t = rawType.trim().toLowerCase();
    if (dk == 'sales_return') return 'فاتورة مرتجع مبيعات';
    if (dk == 'purchase_return') return 'فاتورة مرتجع مشتريات';
    if (dk == 'transfer') return 'تحويل بين الصناديق';
    switch (t) {
      case 'debit':
        return 'قيد مدين (على الحساب)';
      case 'credit':
        return 'قيد دائن (له على الحساب)';
      case 'revenue':
      case 'sale':
      case 'inflow':
        return 'فاتورة مبيعات / إيراد نقدي';
      case 'expense':
      case 'purchase':
      case 'outflow':
        return 'مصروف / فاتورة مشتريات';
      case 'receipt':
      case 'in':
        return 'سند قبض / وارد نقدي';
      case 'payment':
      case 'out':
        return 'سند صرف / صادر نقدي';
      case 'customer':
        return 'عميل';
      case 'supplier':
      case 'vendor':
        return 'مورد';
      default:
        return rawType.trim();
    }
  }

  /// إثراء صفوف طابور المزامنة أو الحجر الصحي دفعة واحدة دون استعلامات متكررة داخل الحلقات.
  static Future<List<Map<String, Object?>>> enrichRows(
    DatabaseExecutor db,
    List<Map<String, Object?>> rows, {
    String? workspaceId,
  }) async {
    if (rows.isEmpty) return const [];

    final parsedPayloads = <Map<String, dynamic>>[];
    final missingWsStockIds = <int>{};
    final missingStockMoveIds = <int>{};
    final missingCashboxMoveIds = <int>{};
    final missingTxIds = <int>{};
    final missingItemIds = <int>{};

    final itemIds = <int>{};
    final warehouseIds = <int>{};
    final accountIds = <int>{};
    final cashboxIds = <int>{};
    final drugIds = <int>{};
    final deviceIds = <String>{};
    final userIds = <int>{};

    void collectIdsFromMap(Map<String, dynamic> p, String entKind, String entId) {
      final entInt = _asInt(entId);
      final itId = _asInt(p['item_id']) ??
          ((entKind == 'item' || entKind == 'items') ? entInt : null);
      if (itId != null && itId > 0) itemIds.add(itId);

      for (final k in const ['warehouse_id', 'from_warehouse_id', 'to_warehouse_id']) {
        final w = _asInt(p[k]);
        if (w != null && w > 0) warehouseIds.add(w);
      }
      if ((entKind == 'warehouse' || entKind == 'warehouses') &&
          entInt != null &&
          entInt > 0) {
        warehouseIds.add(entInt);
      }

      final accId = _asInt(p['account_id']) ??
          ((entKind == 'account' || entKind == 'accounts') ? entInt : null);
      if (accId != null && accId > 0) accountIds.add(accId);

      for (final k in const ['cashbox_id', 'from_cashbox_id', 'to_cashbox_id']) {
        final c = _asInt(p[k]);
        if (c != null && c > 0) cashboxIds.add(c);
      }
      if ((entKind == 'cashbox' || entKind == 'cashboxes') &&
          entInt != null &&
          entInt > 0) {
        cashboxIds.add(entInt);
      }

      final drugId = _asInt(p['drug_id']) ??
          ((entKind == 'pharmacydrug' || entKind == 'pharmacy_drug')
              ? entInt
              : null);
      if (drugId != null && drugId > 0) drugIds.add(drugId);

      final devId = '${p['device_id'] ?? ''}'.trim();
      if (devId.isNotEmpty) deviceIds.add(devId);

      for (final uk in const ['user_id', 'created_by_user_id', 'deleted_by']) {
        final u = _asInt(p[uk]);
        if (u != null && u > 0) userIds.add(u);
      }
      if ((entKind == 'user' || entKind == 'users') &&
          entInt != null &&
          entInt > 0) {
        userIds.add(entInt);
      }

      final lineItems = p['items'] ?? p['lines'];
      if (lineItems is List) {
        for (final li in lineItems) {
          if (li is Map) {
            final liItem = _asInt(li['item_id']);
            if (liItem != null && liItem > 0) itemIds.add(liItem);
          }
        }
      }
    }

    for (final row in rows) {
      final p = _parsePayload(row['payload']);
      parsedPayloads.add(p);
      final entKind = _normEntity(row['entity_type']);
      final entIdStr = '${row['entity_id'] ?? ''}'.trim();
      final entId = _asInt(entIdStr);
      final rowDev = '${row['device_id'] ?? ''}'.trim();
      if (rowDev.isNotEmpty) deviceIds.add(rowDev);

      collectIdsFromMap(p, entKind, entIdStr);

      if (entId != null && entId > 0) {
        if (entKind == 'warehousestock' ||
            entKind == 'warehouse_stock' ||
            entKind == 'warehouse_stocks') {
          if (_asInt(p['item_id']) == null || _asInt(p['warehouse_id']) == null) {
            missingWsStockIds.add(entId);
          }
        } else if (entKind == 'stockmove' ||
            entKind == 'stock_move' ||
            entKind == 'stock_moves') {
          if (_asInt(p['item_id']) == null ||
              '${p['kind'] ?? ''}'.trim().isEmpty) {
            missingStockMoveIds.add(entId);
          }
        } else if (entKind == 'cashboxmove' ||
            entKind == 'cashbox_move' ||
            entKind == 'cashbox_moves' ||
            entKind == 'cashbox_tx') {
          if (_asInt(p['cashbox_id']) == null || p['amount'] == null) {
            missingCashboxMoveIds.add(entId);
          }
        } else if (entKind == 'tx' ||
            entKind == 'transaction' ||
            entKind == 'transactions') {
          if (p['amount'] == null || '${p['type'] ?? ''}'.trim().isEmpty) {
            missingTxIds.add(entId);
          }
        } else if (entKind == 'item' || entKind == 'items') {
          if ('${p['name'] ?? ''}'.trim().isEmpty) {
            missingItemIds.add(entId);
          }
        }
      }
      final txRefId = _asInt(p['tx_id']);
      if (txRefId != null && txRefId > 0) {
        missingTxIds.add(txRefId);
      }
    }

    // تعبئة السجلات الوسيطة من SQLite عندما تكون حمولة المزامنة جزئية (تعديل/حذف/رصيد)
    final wsStockRowById = await _queryByIds(db, 'warehouse_stocks', missingWsStockIds);
    for (final r in wsStockRowById.values) {
      final it = _asInt(r['item_id']);
      final wh = _asInt(r['warehouse_id']);
      if (it != null && it > 0) itemIds.add(it);
      if (wh != null && wh > 0) warehouseIds.add(wh);
    }

    final stockMoveRowById = await _queryByIds(db, 'stock_moves', missingStockMoveIds);
    for (final r in stockMoveRowById.values) {
      final it = _asInt(r['item_id']);
      final wh = _asInt(r['warehouse_id']);
      final acc = _asInt(r['account_id']);
      if (it != null && it > 0) itemIds.add(it);
      if (wh != null && wh > 0) warehouseIds.add(wh);
      if (acc != null && acc > 0) accountIds.add(acc);
    }

    final cashboxMoveRowById =
        await _queryByIds(db, 'cashbox_moves', missingCashboxMoveIds);
    for (final r in cashboxMoveRowById.values) {
      final cb = _asInt(r['cashbox_id']);
      final txr = _asInt(r['tx_id']);
      if (cb != null && cb > 0) cashboxIds.add(cb);
      if (txr != null && txr > 0) missingTxIds.add(txr);
    }

    final txRowById = await _queryByIds(db, 'transactions', missingTxIds);
    for (final r in txRowById.values) {
      final acc = _asInt(r['account_id']);
      final cb = _asInt(r['cashbox_id']);
      if (acc != null && acc > 0) accountIds.add(acc);
      if (cb != null && cb > 0) cashboxIds.add(cb);
    }

    itemIds.addAll(missingItemIds);

    final itemById = await _queryByIds(
      db,
      'items',
      itemIds,
      columns: const [
        'id',
        'name',
        'sku',
        'unit',
        'buy_price',
        'sell_price',
        'quantity',
        'currency',
      ],
    );
    final warehouseById = await _queryByIds(
      db,
      'warehouses',
      warehouseIds,
      columns: const ['id', 'name'],
    );
    final accountById = await _queryByIds(
      db,
      'accounts',
      accountIds,
      columns: const ['id', 'name', 'kind', 'phone'],
    );
    final cashboxById = await _queryByIds(
      db,
      'cashboxes',
      cashboxIds,
      columns: const ['id', 'name', 'currency'],
    );
    final drugById = await _queryByIds(
      db,
      'pharmacy_drugs',
      drugIds,
      columns: const ['id', 'generic_name', 'trade_name'],
    );
    final userById = await _queryByIds(
      db,
      'users',
      userIds,
      columns: const ['id', 'name'],
    );
    final deviceById = await _queryDevicesByIds(db, deviceIds);

    final enriched = <Map<String, Object?>>[];
    for (var i = 0; i < rows.length; i++) {
      final row = rows[i];
      final p = parsedPayloads[i];
      final entKind = _normEntity(row['entity_type']);
      final entIdStr = '${row['entity_id'] ?? ''}'.trim();
      final entId = _asInt(entIdStr);

      Map<String, Object?>? fallbackRow;
      if (entId != null) {
        if (entKind == 'warehousestock' ||
            entKind == 'warehouse_stock' ||
            entKind == 'warehouse_stocks') {
          fallbackRow = wsStockRowById[entId];
        } else if (entKind == 'stockmove' ||
            entKind == 'stock_move' ||
            entKind == 'stock_moves') {
          fallbackRow = stockMoveRowById[entId];
        } else if (entKind == 'cashboxmove' ||
            entKind == 'cashbox_move' ||
            entKind == 'cashbox_moves' ||
            entKind == 'cashbox_tx') {
          fallbackRow = cashboxMoveRowById[entId];
        } else if (entKind == 'tx' ||
            entKind == 'transaction' ||
            entKind == 'transactions') {
          fallbackRow = txRowById[entId];
        } else if (entKind == 'item' || entKind == 'items') {
          fallbackRow = itemById[entId];
        }
      }

      Object? pick(String key) => p[key] ?? fallbackRow?[key];
      String pickStr(String key) {
        final v = '${pick(key) ?? ''}'.trim();
        return v.toLowerCase() == 'null' ? '' : v;
      }

      final itemIdVal = _asInt(pick('item_id')) ??
          ((entKind == 'item' || entKind == 'items') ? entId : null);
      final itemRow = itemIdVal != null ? itemById[itemIdVal] : null;
      final itemName = () {
        for (final k in const ['item_name', 'name']) {
          final s = pickStr(k);
          if (s.isNotEmpty && (entKind == 'item' || entKind == 'items' || k == 'item_name')) {
            return s;
          }
        }
        final dbName = '${itemRow?['name'] ?? ''}'.trim();
        if (dbName.isNotEmpty) return dbName;
        return '';
      }();
      final itemSku = pickStr('sku').isNotEmpty
          ? pickStr('sku')
          : '${itemRow?['sku'] ?? ''}'.trim();
      final itemUnit = pickStr('unit').isNotEmpty
          ? pickStr('unit')
          : '${itemRow?['unit'] ?? ''}'.trim();

      final whIdVal = _asInt(pick('warehouse_id')) ??
          ((entKind == 'warehouse' || entKind == 'warehouses') ? entId : null);
      final whName = pickStr('warehouse_name').isNotEmpty
          ? pickStr('warehouse_name')
          : '${warehouseById[whIdVal]?['name'] ?? ''}'.trim();

      final fromWhId = _asInt(pick('from_warehouse_id'));
      final toWhId = _asInt(pick('to_warehouse_id'));
      final fromWhName =
          '${warehouseById[fromWhId]?['name'] ?? pickStr('from_warehouse_name')}'.trim();
      final toWhName =
          '${warehouseById[toWhId]?['name'] ?? pickStr('to_warehouse_name')}'.trim();

      final accIdVal = _asInt(pick('account_id')) ??
          ((entKind == 'account' || entKind == 'accounts') ? entId : null);
      final accName = () {
        for (final k in const ['account_name', 'customer_name', 'party']) {
          final s = '${p[k] ?? ''}'.trim();
          if (s.isNotEmpty) return s;
        }
        if (entKind == 'account' || entKind == 'accounts') {
          final s = pickStr('name');
          if (s.isNotEmpty) return s;
        }
        return '${accountById[accIdVal]?['name'] ?? ''}'.trim();
      }();

      final cbIdVal = _asInt(pick('cashbox_id')) ??
          ((entKind == 'cashbox' || entKind == 'cashboxes') ? entId : null);
      final cbRow = cbIdVal != null ? cashboxById[cbIdVal] : null;
      final cbName = pickStr('cashbox_name').isNotEmpty
          ? pickStr('cashbox_name')
          : (entKind == 'cashbox' || entKind == 'cashboxes'
              ? (pickStr('name').isNotEmpty ? pickStr('name') : '${cbRow?['name'] ?? ''}'.trim())
              : '${cbRow?['name'] ?? ''}'.trim());

      final drugIdVal = _asInt(pick('drug_id')) ??
          ((entKind == 'pharmacydrug' || entKind == 'pharmacy_drug') ? entId : null);
      final drugRow = drugIdVal != null ? drugById[drugIdVal] : null;
      final drugName = pickStr('trade_name').isNotEmpty
          ? pickStr('trade_name')
          : (pickStr('generic_name').isNotEmpty
              ? pickStr('generic_name')
              : ('${drugRow?['trade_name'] ?? ''}'.trim().isNotEmpty
                  ? '${drugRow?['trade_name'] ?? ''}'.trim()
                  : '${drugRow?['generic_name'] ?? ''}'.trim()));

      final devId = '${row['device_id'] ?? p['device_id'] ?? ''}'.trim();
      final devName = '${deviceById[devId]?['name'] ?? ''}'.trim().isNotEmpty
          ? '${deviceById[devId]!['name']}'.trim()
          : (pickStr('device_name').isNotEmpty
              ? pickStr('device_name')
              : pickStr('created_by_name'));

      final actorUserId = _asInt(pick('created_by_user_id')) ??
          _asInt(pick('user_id')) ??
          _asInt(pick('deleted_by'));
      final actorUserName = actorUserId != null
          ? '${userById[actorUserId]?['name'] ?? ''}'.trim()
          : '';

      final rawKind = pickStr('kind');
      final rawType = pickStr('type');
      final docKind = pickStr('doc_kind');
      final isStockMove = entKind == 'stockmove' ||
          entKind == 'stock_move' ||
          entKind == 'stock_moves';
      final isWhStock = entKind == 'warehousestock' ||
          entKind == 'warehouse_stock' ||
          entKind == 'warehouse_stocks';
      final isCbMove = entKind == 'cashboxmove' ||
          entKind == 'cashbox_move' ||
          entKind == 'cashbox_moves' ||
          entKind == 'cashbox_tx';
      final isTx = entKind == 'tx' ||
          entKind == 'transaction' ||
          entKind == 'transactions';

      final moveKindLabel =
          isStockMove && rawKind.isNotEmpty ? stockMoveKindLabel(rawKind) : '';
      final txTypeAr = (!isStockMove && (rawType.isNotEmpty || rawKind.isNotEmpty))
          ? txTypeLabel(
              rawType.isNotEmpty ? rawType : rawKind,
              docKind: docKind,
            )
          : '';

      final qty = _asDouble(pick('quantity'));
      final qtyAfter = _asDouble(pick('qty_after'));
      final minQty = _asDouble(pick('min_quantity'));
      final buyPrice = _asDouble(pick('buy_price'));
      final sellPrice = _asDouble(pick('sell_price'));
      final unitPrice = _asDouble(pick('unit_price'));
      final amount = _asDouble(
        p['amount'] ?? p['total'] ?? p['net_total'] ?? fallbackRow?['amount'],
      );
      final currency = (pickStr('currency').isNotEmpty
              ? pickStr('currency')
              : '${cbRow?['currency'] ?? itemRow?['currency'] ?? 'YER'}')
          .toUpperCase();
      final direction = pickStr('direction');
      final note = pickStr('description').isNotEmpty
          ? pickStr('description')
          : (pickStr('notes').isNotEmpty
              ? pickStr('notes')
              : (pickStr('note').isNotEmpty ? pickStr('note') : pickStr('body')));
      final settingKey = pickStr('key');
      final settingVal = pickStr('value');
      final lineItems = p['items'] ?? p['lines'];

      // بناء قائمة التفاصيل المنظمة بالعربية الكاملة
      final detailPairs = <Map<String, String>>[];
      void addPair(String label, String value) {
        final v = value.trim();
        if (v.isEmpty) return;
        detailPairs.add({'label': label, 'value': v});
      }

      if (moveKindLabel.isNotEmpty) {
        addPair('نوع الحركة المخزنية', moveKindLabel);
      } else if (txTypeAr.isNotEmpty) {
        addPair('تصنيف العملية', txTypeAr);
      }
      if (isCbMove && direction.isNotEmpty) {
        addPair(
          'اتجاه حركة الصندوق',
          direction == 'in' ? 'وارد (إيداع / قبض)' : 'صادر (سحب / صرف)',
        );
      }
      if (itemName.isNotEmpty) {
        final skuPart = itemSku.isNotEmpty ? ' (باركود: $itemSku)' : '';
        addPair('الصنف', '$itemName$skuPart');
      }
      if (drugName.isNotEmpty && drugName != itemName) {
        addPair('الدواء', drugName);
      }
      if (whName.isNotEmpty) {
        addPair('المخزن', whName);
      }
      if (fromWhName.isNotEmpty || toWhName.isNotEmpty) {
        addPair(
          'مسار التحويل',
          '${fromWhName.isEmpty ? 'مخزن #$fromWhId' : fromWhName} ← ${toWhName.isEmpty ? 'مخزن #$toWhId' : toWhName}',
        );
      }
      if (qty != null) {
        final unitPart = itemUnit.isNotEmpty ? ' $itemUnit' : '';
        addPair(
          isWhStock ? 'الرصيد المسجّل بالمخزن' : 'الكمية',
          '${_fmtNum(qty)}$unitPart',
        );
      }
      if (qtyAfter != null) {
        addPair('الرصيد بعد الحركة', _fmtNum(qtyAfter));
      }
      if (minQty != null && minQty > 0) {
        addPair('حد التنبيه', _fmtNum(minQty));
      }
      if (unitPrice != null && unitPrice > 0) {
        addPair('سعر الوحدة', '${Fmt.money(unitPrice)} $currency');
      }
      if (buyPrice != null || sellPrice != null) {
        final prices = <String>[
          if (buyPrice != null) 'شراء: ${Fmt.money(buyPrice)}',
          if (sellPrice != null) 'بيع: ${Fmt.money(sellPrice)}',
        ].join(' · ');
        addPair('الأسعار', '$prices $currency');
      }
      if (amount != null) {
        addPair('المبلغ / الإجمالي', '${Fmt.money(amount)} $currency');
      }
      if (accName.isNotEmpty) {
        addPair('الحساب / الطرف', accName);
      }
      if (cbName.isNotEmpty) {
        addPair('الصندوق / الخزينة', cbName);
      }
      if (lineItems is List && lineItems.isNotEmpty) {
        final itemNames = <String>[];
        for (final li in lineItems.take(4)) {
          if (li is Map) {
            final lId = _asInt(li['item_id']);
            final lName = '${li['item_name'] ?? li['name'] ?? itemById[lId]?['name'] ?? ''}'.trim();
            final lQty = _asDouble(li['qty'] ?? li['quantity']);
            if (lName.isNotEmpty) {
              itemNames.add(lQty != null ? '$lName (${_fmtNum(lQty)})' : lName);
            }
          }
        }
        final extra = lineItems.length > 4 ? ' (+${lineItems.length - 4} أخرى)' : '';
        addPair(
          'بنود الفاتورة',
          itemNames.isNotEmpty
              ? '${lineItems.length} أصناف: ${itemNames.join('، ')}$extra'
              : '${lineItems.length} أصناف',
        );
      }
      if (settingKey.isNotEmpty) {
        addPair('الإعداد', settingVal.isNotEmpty ? '$settingKey = $settingVal' : settingKey);
      }
      if (note.isNotEmpty) {
        addPair('البيان / الملاحظة', note);
      }
      if (devName.isNotEmpty) {
        addPair('الجهاز المنفّذ', devName);
      } else if (devId.isNotEmpty) {
        final short = devId.length > 6 ? devId.substring(devId.length - 6) : devId;
        addPair('الجهاز المنفّذ', 'جهاز •••$short');
      }
      if (actorUserName.isNotEmpty) {
        addPair('المستخدم', actorUserName);
      }
      final refTxId = _asInt(pick('tx_id'));
      if (!isTx && refTxId != null && refTxId > 0) {
        final txInfo = txRowById[refTxId];
        final txAmt = _asDouble(txInfo?['amount']);
        final txDesc = '${txInfo?['description'] ?? ''}'.trim();
        final refText = txAmt != null
            ? 'فاتورة/قيد #$refTxId (${Fmt.money(txAmt)} $currency${txDesc.isNotEmpty ? ' · $txDesc' : ''})'
            : 'فاتورة/قيد #$refTxId';
        addPair('المرجع المرتبط', refText);
      }
      if (entIdStr.isNotEmpty) {
        addPair('رقم السجل المرجعي', '#$entIdStr');
      }

      // عنوان مختصر غني يعرض جوهر العملية بدلاً من رقم سجل خام
      final titleParts = <String>[
        if (moveKindLabel.isNotEmpty) moveKindLabel,
        if (txTypeAr.isNotEmpty && moveKindLabel.isEmpty) txTypeAr,
        if (itemName.isNotEmpty) itemName,
        if (drugName.isNotEmpty && drugName != itemName) drugName,
        if (whName.isNotEmpty) 'مخزن: $whName',
        if (fromWhName.isNotEmpty && toWhName.isNotEmpty) '$fromWhName ← $toWhName',
        if (accName.isNotEmpty) accName,
        if (cbName.isNotEmpty) cbName,
        if (qty != null) 'الكمية: ${_fmtNum(qty)}',
        if (amount != null) '${Fmt.money(amount)} $currency',
      ];
      final summaryTitle = titleParts.isNotEmpty
          ? titleParts.join(' · ')
          : (note.isNotEmpty
              ? note
              : (settingKey.isNotEmpty ? 'إعداد: $settingKey' : ''));

      final detailsText = detailPairs
          .where((d) => d['label'] != 'رقم السجل المرجعي')
          .map((d) => '${d['label']}: ${d['value']}')
          .join(' | ');

      enriched.add({
        ...row,
        if (itemName.isNotEmpty) '__enriched_item_name': itemName,
        if (whName.isNotEmpty) '__enriched_warehouse_name': whName,
        if (accName.isNotEmpty) '__enriched_account_name': accName,
        if (cbName.isNotEmpty) '__enriched_cashbox_name': cbName,
        if (devName.isNotEmpty) '__enriched_device_name': devName,
        if (moveKindLabel.isNotEmpty) '__enriched_move_kind': moveKindLabel,
        if (summaryTitle.isNotEmpty) '__enriched_summary': summaryTitle,
        if (detailsText.isNotEmpty) '__enriched_details_text': detailsText,
        '__enriched_details_list': detailPairs,
      });
    }

    return enriched;
  }

  static Future<Map<int, Map<String, Object?>>> _queryByIds(
    DatabaseExecutor db,
    String table,
    Set<int> ids, {
    List<String>? columns,
  }) async {
    if (ids.isEmpty) return const {};
    if (!await _hasTable(db, table)) return const {};
    final idList = ids.toList(growable: false);
    final out = <int, Map<String, Object?>>{};
    const chunkSize = 200;
    for (var i = 0; i < idList.length; i += chunkSize) {
      final chunk = idList.sublist(
        i,
        i + chunkSize > idList.length ? idList.length : i + chunkSize,
      );
      final ph = List.filled(chunk.length, '?').join(',');
      try {
        final rows = await db.query(
          table,
          columns: columns,
          where: 'id IN ($ph)',
          whereArgs: chunk,
        );
        for (final r in rows) {
          final id = _asInt(r['id']);
          if (id != null) out[id] = r;
        }
      } catch (_) {}
    }
    return out;
  }

  static Future<Map<String, Map<String, Object?>>> _queryDevicesByIds(
    DatabaseExecutor db,
    Set<String> ids,
  ) async {
    if (ids.isEmpty) return const {};
    if (!await _hasTable(db, 'devices')) return const {};
    final idList = ids.toList(growable: false);
    final out = <String, Map<String, Object?>>{};
    const chunkSize = 200;
    for (var i = 0; i < idList.length; i += chunkSize) {
      final chunk = idList.sublist(
        i,
        i + chunkSize > idList.length ? idList.length : i + chunkSize,
      );
      final ph = List.filled(chunk.length, '?').join(',');
      try {
        final rows = await db.query(
          'devices',
          columns: const ['id', 'name'],
          where: 'id IN ($ph)',
          whereArgs: chunk,
        );
        for (final r in rows) {
          final id = '${r['id'] ?? ''}'.trim();
          if (id.isNotEmpty) out[id] = r;
        }
      } catch (_) {}
    }
    return out;
  }
}
