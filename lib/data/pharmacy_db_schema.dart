// مخطط جداول نشاط الصيدليات والمستودعات الطبية في SQLite
// معزول لكل منشأة (workspace_id) مع دعم الحذف الناعم والتعافي الذاتي (Auto-Heal)

import 'package:sqflite/sqflite.dart';

import '../core/diagnostic_logger.dart';

class PharmacyDbSchema {
  PharmacyDbSchema._();

  static const String tableDrugs = 'pharmacy_drugs';
  static const String tableBatches = 'pharmacy_batches';
  static const String tableInvoices = 'pharmacy_invoices';
  static const String tableInvoiceLines = 'pharmacy_invoice_lines';
  static const String tablePurchases = 'pharmacy_purchases';
  static const String tableShifts = 'pharmacy_shifts';
  static const String tableMovements = 'pharmacy_movements';

  static const List<String> allTables = [
    tableDrugs,
    tableBatches,
    tableInvoices,
    tableInvoiceLines,
    tablePurchases,
    tableShifts,
    tableMovements,
  ];

  static const List<String> createStatements = [
    '''
    CREATE TABLE IF NOT EXISTS $tableDrugs (
      id TEXT PRIMARY KEY,
      workspace_id TEXT NOT NULL DEFAULT 'default',
      code TEXT NOT NULL,
      trade_name TEXT NOT NULL,
      scientific_name TEXT NOT NULL,
      strength TEXT NOT NULL DEFAULT '',
      dosage_form TEXT NOT NULL DEFAULT '',
      manufacturer TEXT NOT NULL DEFAULT '',
      category TEXT NOT NULL DEFAULT '',
      barcode_box TEXT NOT NULL DEFAULT '',
      barcode_strip TEXT NOT NULL DEFAULT '',
      strips_per_box INTEGER NOT NULL DEFAULT 1,
      units_per_strip INTEGER NOT NULL DEFAULT 1,
      shelf_location TEXT NOT NULL DEFAULT '',
      cold_chain INTEGER NOT NULL DEFAULT 0,
      control_level TEXT NOT NULL DEFAULT 'otc',
      min_stock_boxes INTEGER NOT NULL DEFAULT 5,
      preferred_supplier TEXT NOT NULL DEFAULT '',
      buy_price_box REAL NOT NULL DEFAULT 0.0,
      sell_price_box REAL NOT NULL DEFAULT 0.0,
      sell_price_strip REAL NOT NULL DEFAULT 0.0,
      sell_price_unit REAL NOT NULL DEFAULT 0.0,
      dosage_hint TEXT NOT NULL DEFAULT '',
      is_active INTEGER NOT NULL DEFAULT 1,
      updated_at TEXT NOT NULL DEFAULT '',
      deleted_at TEXT NOT NULL DEFAULT '',
      UNIQUE(workspace_id, code)
    );
    ''',
    '''
    CREATE TABLE IF NOT EXISTS $tableBatches (
      id TEXT PRIMARY KEY,
      workspace_id TEXT NOT NULL DEFAULT 'default',
      drug_id TEXT NOT NULL,
      batch_no TEXT NOT NULL,
      mfg_date TEXT NOT NULL DEFAULT '',
      expiry_date TEXT NOT NULL,
      base_units_qty INTEGER NOT NULL DEFAULT 0,
      buy_price_per_box REAL NOT NULL DEFAULT 0.0,
      sell_price_per_box REAL NOT NULL DEFAULT 0.0,
      supplier_name TEXT NOT NULL DEFAULT '',
      received_at TEXT NOT NULL DEFAULT '',
      quarantined INTEGER NOT NULL DEFAULT 0,
      updated_at TEXT NOT NULL DEFAULT '',
      deleted_at TEXT NOT NULL DEFAULT '',
      UNIQUE(workspace_id, drug_id, batch_no),
      FOREIGN KEY (drug_id) REFERENCES $tableDrugs(id) ON DELETE CASCADE
    );
    ''',
    '''
    CREATE TABLE IF NOT EXISTS $tableInvoices (
      id TEXT PRIMARY KEY,
      workspace_id TEXT NOT NULL DEFAULT 'default',
      invoice_no TEXT NOT NULL,
      date TEXT NOT NULL,
      branch_name TEXT NOT NULL DEFAULT '',
      warehouse_name TEXT NOT NULL DEFAULT '',
      cashbox_code TEXT NOT NULL DEFAULT '',
      cashbox_name TEXT NOT NULL DEFAULT '',
      payment_method TEXT NOT NULL DEFAULT 'نقد',
      invoice_type TEXT NOT NULL DEFAULT 'cash',
      currency TEXT NOT NULL DEFAULT 'YER',
      exchange_rate REAL NOT NULL DEFAULT 1.0,
      customer_name TEXT NOT NULL DEFAULT 'عميل نقدي',
      customer_phone TEXT NOT NULL DEFAULT '',
      doctor_name TEXT NOT NULL DEFAULT '',
      prescription_no TEXT NOT NULL DEFAULT '',
      insurance_company TEXT NOT NULL DEFAULT '',
      insurance_percent REAL NOT NULL DEFAULT 0.0,
      reference_no TEXT NOT NULL DEFAULT '',
      linked_invoice_no TEXT NOT NULL DEFAULT '',
      statement TEXT NOT NULL DEFAULT '',
      pharmacist_name TEXT NOT NULL DEFAULT '',
      entered_device TEXT NOT NULL DEFAULT '',
      entered_at TEXT NOT NULL,
      updated_at TEXT NOT NULL DEFAULT '',
      deleted_at TEXT NOT NULL DEFAULT '',
      print_count INTEGER NOT NULL DEFAULT 0,
      discount_percent REAL NOT NULL DEFAULT 0.0,
      extra_fees REAL NOT NULL DEFAULT 0.0,
      payment_split_json TEXT NOT NULL DEFAULT '',
      status TEXT NOT NULL DEFAULT 'posted',
      customer_account_id INTEGER,
      cashbox_id INTEGER,
      warehouse_id INTEGER,
      core_tx_id INTEGER,
      UNIQUE(workspace_id, invoice_no)
    );
    ''',
    '''
    CREATE TABLE IF NOT EXISTS $tableInvoiceLines (
      id TEXT PRIMARY KEY,
      workspace_id TEXT NOT NULL DEFAULT 'default',
      invoice_id TEXT NOT NULL,
      drug_id TEXT NOT NULL,
      batch_id TEXT NOT NULL,
      batch_no TEXT NOT NULL,
      expiry_date TEXT NOT NULL,
      unit TEXT NOT NULL,
      qty REAL NOT NULL,
      bonus_qty REAL NOT NULL DEFAULT 0.0,
      unit_price REAL NOT NULL,
      note TEXT NOT NULL DEFAULT '',
      updated_at TEXT NOT NULL DEFAULT '',
      deleted_at TEXT NOT NULL DEFAULT '',
      FOREIGN KEY (invoice_id) REFERENCES $tableInvoices(id) ON DELETE CASCADE
    );
    ''',
    '''
    CREATE TABLE IF NOT EXISTS $tablePurchases (
      id TEXT PRIMARY KEY,
      workspace_id TEXT NOT NULL DEFAULT 'default',
      doc_no TEXT NOT NULL,
      supplier_invoice_no TEXT NOT NULL DEFAULT '',
      supplier_name TEXT NOT NULL,
      warehouse_name TEXT NOT NULL DEFAULT '',
      date TEXT NOT NULL,
      payment_method TEXT NOT NULL DEFAULT 'cash',
      notes TEXT NOT NULL DEFAULT '',
      net_total REAL NOT NULL DEFAULT 0.0,
      entered_by TEXT NOT NULL DEFAULT '',
      entered_at TEXT NOT NULL,
      updated_at TEXT NOT NULL DEFAULT '',
      deleted_at TEXT NOT NULL DEFAULT '',
      lines_json TEXT NOT NULL,
      supplier_account_id INTEGER,
      cashbox_id INTEGER,
      warehouse_id INTEGER,
      core_tx_id INTEGER,
      UNIQUE(workspace_id, doc_no)
    );
    ''',
    '''
    CREATE TABLE IF NOT EXISTS $tableShifts (
      id TEXT PRIMARY KEY,
      workspace_id TEXT NOT NULL DEFAULT 'default',
      doc_no TEXT NOT NULL,
      date TEXT NOT NULL,
      closed_at TEXT NOT NULL,
      pharmacist_name TEXT NOT NULL,
      device_id TEXT NOT NULL DEFAULT '',
      invoice_count INTEGER NOT NULL DEFAULT 0,
      cash_sales REAL NOT NULL DEFAULT 0.0,
      transfer_sales REAL NOT NULL DEFAULT 0.0,
      credit_sales REAL NOT NULL DEFAULT 0.0,
      insurance_share REAL NOT NULL DEFAULT 0.0,
      returns_total REAL NOT NULL DEFAULT 0.0,
      expected_cash REAL NOT NULL DEFAULT 0.0,
      counted_cash REAL NOT NULL DEFAULT 0.0,
      variance REAL NOT NULL DEFAULT 0.0,
      notes TEXT NOT NULL DEFAULT '',
      updated_at TEXT NOT NULL DEFAULT '',
      deleted_at TEXT NOT NULL DEFAULT '',
      UNIQUE(workspace_id, doc_no)
    );
    ''',
    '''
    CREATE TABLE IF NOT EXISTS $tableMovements (
      id TEXT PRIMARY KEY,
      workspace_id TEXT NOT NULL DEFAULT 'default',
      date TEXT NOT NULL,
      time TEXT NOT NULL,
      type TEXT NOT NULL,
      doc_no TEXT NOT NULL,
      drug_id TEXT NOT NULL,
      drug_name TEXT NOT NULL,
      batch_id TEXT NOT NULL,
      batch_no TEXT NOT NULL,
      delta_base_units INTEGER NOT NULL,
      balance_after_base_units INTEGER NOT NULL,
      note TEXT NOT NULL DEFAULT '',
      by_user TEXT NOT NULL DEFAULT '',
      updated_at TEXT NOT NULL DEFAULT '',
      deleted_at TEXT NOT NULL DEFAULT ''
    );
    ''',
  ];

  static const List<String> indexStatements = [
    'CREATE INDEX IF NOT EXISTS idx_ph_drugs_ws_code ON $tableDrugs(workspace_id, code);',
    'CREATE INDEX IF NOT EXISTS idx_ph_drugs_barcode_box ON $tableDrugs(workspace_id, barcode_box);',
    'CREATE INDEX IF NOT EXISTS idx_ph_drugs_barcode_strip ON $tableDrugs(workspace_id, barcode_strip);',
    'CREATE INDEX IF NOT EXISTS idx_ph_drugs_category ON $tableDrugs(workspace_id, category);',
    'CREATE INDEX IF NOT EXISTS idx_ph_batches_ws_drug ON $tableBatches(workspace_id, drug_id);',
    'CREATE INDEX IF NOT EXISTS idx_ph_batches_ws_expiry ON $tableBatches(workspace_id, expiry_date);',
    'CREATE INDEX IF NOT EXISTS idx_ph_inv_ws_date ON $tableInvoices(workspace_id, date);',
    'CREATE INDEX IF NOT EXISTS idx_ph_inv_ws_no ON $tableInvoices(workspace_id, invoice_no);',
    'CREATE INDEX IF NOT EXISTS idx_ph_inv_lines_ws_inv ON $tableInvoiceLines(workspace_id, invoice_id);',
    'CREATE INDEX IF NOT EXISTS idx_ph_purch_ws_date ON $tablePurchases(workspace_id, date);',
    'CREATE INDEX IF NOT EXISTS idx_ph_shifts_ws_date ON $tableShifts(workspace_id, date);',
    'CREATE INDEX IF NOT EXISTS idx_ph_mov_ws_drug_batch ON $tableMovements(workspace_id, drug_id, batch_id);',
    'CREATE INDEX IF NOT EXISTS idx_ph_mov_ws_date ON $tableMovements(workspace_id, date, time);',
  ];

  static const Map<String, Map<String, String>> tableExpectedColumns = {
    tableDrugs: {
      'workspace_id': "TEXT NOT NULL DEFAULT 'default'",
      'code': "TEXT NOT NULL DEFAULT ''",
      'trade_name': "TEXT NOT NULL DEFAULT ''",
      'scientific_name': "TEXT NOT NULL DEFAULT ''",
      'strength': "TEXT NOT NULL DEFAULT ''",
      'dosage_form': "TEXT NOT NULL DEFAULT ''",
      'manufacturer': "TEXT NOT NULL DEFAULT ''",
      'category': "TEXT NOT NULL DEFAULT ''",
      'barcode_box': "TEXT NOT NULL DEFAULT ''",
      'barcode_strip': "TEXT NOT NULL DEFAULT ''",
      'strips_per_box': "INTEGER NOT NULL DEFAULT 1",
      'units_per_strip': "INTEGER NOT NULL DEFAULT 1",
      'shelf_location': "TEXT NOT NULL DEFAULT ''",
      'cold_chain': "INTEGER NOT NULL DEFAULT 0",
      'control_level': "TEXT NOT NULL DEFAULT 'otc'",
      'min_stock_boxes': "INTEGER NOT NULL DEFAULT 5",
      'preferred_supplier': "TEXT NOT NULL DEFAULT ''",
      'buy_price_box': "REAL NOT NULL DEFAULT 0.0",
      'sell_price_box': "REAL NOT NULL DEFAULT 0.0",
      'sell_price_strip': "REAL NOT NULL DEFAULT 0.0",
      'sell_price_unit': "REAL NOT NULL DEFAULT 0.0",
      'dosage_hint': "TEXT NOT NULL DEFAULT ''",
      'is_active': "INTEGER NOT NULL DEFAULT 1",
      'updated_at': "TEXT NOT NULL DEFAULT ''",
      'deleted_at': "TEXT NOT NULL DEFAULT ''",
    },
    tableBatches: {
      'workspace_id': "TEXT NOT NULL DEFAULT 'default'",
      'drug_id': "TEXT NOT NULL DEFAULT ''",
      'batch_no': "TEXT NOT NULL DEFAULT ''",
      'mfg_date': "TEXT NOT NULL DEFAULT ''",
      'expiry_date': "TEXT NOT NULL DEFAULT ''",
      'base_units_qty': "INTEGER NOT NULL DEFAULT 0",
      'buy_price_per_box': "REAL NOT NULL DEFAULT 0.0",
      'sell_price_per_box': "REAL NOT NULL DEFAULT 0.0",
      'supplier_name': "TEXT NOT NULL DEFAULT ''",
      'received_at': "TEXT NOT NULL DEFAULT ''",
      'quarantined': "INTEGER NOT NULL DEFAULT 0",
      'updated_at': "TEXT NOT NULL DEFAULT ''",
      'deleted_at': "TEXT NOT NULL DEFAULT ''",
    },
    tableInvoices: {
      'workspace_id': "TEXT NOT NULL DEFAULT 'default'",
      'invoice_no': "TEXT NOT NULL DEFAULT ''",
      'date': "TEXT NOT NULL DEFAULT ''",
      'branch_name': "TEXT NOT NULL DEFAULT ''",
      'warehouse_name': "TEXT NOT NULL DEFAULT ''",
      'cashbox_code': "TEXT NOT NULL DEFAULT ''",
      'cashbox_name': "TEXT NOT NULL DEFAULT ''",
      'payment_method': "TEXT NOT NULL DEFAULT 'نقد'",
      'invoice_type': "TEXT NOT NULL DEFAULT 'cash'",
      'currency': "TEXT NOT NULL DEFAULT 'YER'",
      'exchange_rate': "REAL NOT NULL DEFAULT 1.0",
      'customer_name': "TEXT NOT NULL DEFAULT 'عميل نقدي'",
      'customer_phone': "TEXT NOT NULL DEFAULT ''",
      'doctor_name': "TEXT NOT NULL DEFAULT ''",
      'prescription_no': "TEXT NOT NULL DEFAULT ''",
      'insurance_company': "TEXT NOT NULL DEFAULT ''",
      'insurance_percent': "REAL NOT NULL DEFAULT 0.0",
      'reference_no': "TEXT NOT NULL DEFAULT ''",
      'linked_invoice_no': "TEXT NOT NULL DEFAULT ''",
      'statement': "TEXT NOT NULL DEFAULT ''",
      'pharmacist_name': "TEXT NOT NULL DEFAULT ''",
      'entered_device': "TEXT NOT NULL DEFAULT ''",
      'entered_at': "TEXT NOT NULL DEFAULT ''",
      'updated_at': "TEXT NOT NULL DEFAULT ''",
      'print_count': "INTEGER NOT NULL DEFAULT 0",
      'discount_percent': "REAL NOT NULL DEFAULT 0.0",
      'extra_fees': "REAL NOT NULL DEFAULT 0.0",
      'payment_split_json': "TEXT NOT NULL DEFAULT ''",
      'status': "TEXT NOT NULL DEFAULT 'posted'",
      'deleted_at': "TEXT NOT NULL DEFAULT ''",
      'customer_account_id': 'INTEGER',
      'cashbox_id': 'INTEGER',
      'warehouse_id': 'INTEGER',
      'core_tx_id': 'INTEGER',
    },
    tableInvoiceLines: {
      'workspace_id': "TEXT NOT NULL DEFAULT 'default'",
      'invoice_id': "TEXT NOT NULL DEFAULT ''",
      'drug_id': "TEXT NOT NULL DEFAULT ''",
      'batch_id': "TEXT NOT NULL DEFAULT ''",
      'batch_no': "TEXT NOT NULL DEFAULT ''",
      'expiry_date': "TEXT NOT NULL DEFAULT ''",
      'unit': "TEXT NOT NULL DEFAULT 'unit'",
      'qty': "REAL NOT NULL DEFAULT 0.0",
      'bonus_qty': "REAL NOT NULL DEFAULT 0.0",
      'unit_price': "REAL NOT NULL DEFAULT 0.0",
      'note': "TEXT NOT NULL DEFAULT ''",
      'updated_at': "TEXT NOT NULL DEFAULT ''",
      'deleted_at': "TEXT NOT NULL DEFAULT ''",
    },
    tablePurchases: {
      'workspace_id': "TEXT NOT NULL DEFAULT 'default'",
      'doc_no': "TEXT NOT NULL DEFAULT ''",
      'supplier_invoice_no': "TEXT NOT NULL DEFAULT ''",
      'supplier_name': "TEXT NOT NULL DEFAULT ''",
      'warehouse_name': "TEXT NOT NULL DEFAULT ''",
      'date': "TEXT NOT NULL DEFAULT ''",
      'payment_method': "TEXT NOT NULL DEFAULT 'cash'",
      'notes': "TEXT NOT NULL DEFAULT ''",
      'net_total': "REAL NOT NULL DEFAULT 0.0",
      'entered_by': "TEXT NOT NULL DEFAULT ''",
      'entered_at': "TEXT NOT NULL DEFAULT ''",
      'updated_at': "TEXT NOT NULL DEFAULT ''",
      'deleted_at': "TEXT NOT NULL DEFAULT ''",
      'lines_json': "TEXT NOT NULL DEFAULT '[]'",
      'supplier_account_id': 'INTEGER',
      'cashbox_id': 'INTEGER',
      'warehouse_id': 'INTEGER',
      'core_tx_id': 'INTEGER',
    },
    tableShifts: {
      'workspace_id': "TEXT NOT NULL DEFAULT 'default'",
      'doc_no': "TEXT NOT NULL DEFAULT ''",
      'date': "TEXT NOT NULL DEFAULT ''",
      'closed_at': "TEXT NOT NULL DEFAULT ''",
      'pharmacist_name': "TEXT NOT NULL DEFAULT ''",
      'device_id': "TEXT NOT NULL DEFAULT ''",
      'invoice_count': "INTEGER NOT NULL DEFAULT 0",
      'cash_sales': "REAL NOT NULL DEFAULT 0.0",
      'transfer_sales': "REAL NOT NULL DEFAULT 0.0",
      'credit_sales': "REAL NOT NULL DEFAULT 0.0",
      'insurance_share': "REAL NOT NULL DEFAULT 0.0",
      'returns_total': "REAL NOT NULL DEFAULT 0.0",
      'expected_cash': "REAL NOT NULL DEFAULT 0.0",
      'counted_cash': "REAL NOT NULL DEFAULT 0.0",
      'variance': "REAL NOT NULL DEFAULT 0.0",
      'notes': "TEXT NOT NULL DEFAULT ''",
      'updated_at': "TEXT NOT NULL DEFAULT ''",
      'deleted_at': "TEXT NOT NULL DEFAULT ''",
    },
    tableMovements: {
      'workspace_id': "TEXT NOT NULL DEFAULT 'default'",
      'date': "TEXT NOT NULL DEFAULT ''",
      'time': "TEXT NOT NULL DEFAULT ''",
      'type': "TEXT NOT NULL DEFAULT 'sale'",
      'doc_no': "TEXT NOT NULL DEFAULT ''",
      'drug_id': "TEXT NOT NULL DEFAULT ''",
      'drug_name': "TEXT NOT NULL DEFAULT ''",
      'batch_id': "TEXT NOT NULL DEFAULT ''",
      'batch_no': "TEXT NOT NULL DEFAULT ''",
      'delta_base_units': "INTEGER NOT NULL DEFAULT 0",
      'balance_after_base_units': "INTEGER NOT NULL DEFAULT 0",
      'note': "TEXT NOT NULL DEFAULT ''",
      'by_user': "TEXT NOT NULL DEFAULT ''",
      'updated_at': "TEXT NOT NULL DEFAULT ''",
      'deleted_at': "TEXT NOT NULL DEFAULT ''",
    },
  };

  /// إنشاء جداول وفهارس نشاط الصيدليات وترقية أي أعمدة ناقصة بأمان (Idempotent)
  static Future<void> createPharmacyTables(DatabaseExecutor db) async {
    for (final sql in createStatements) {
      await db.execute(sql);
    }
    await ensurePharmacyColumns(db);
    for (final sql in indexStatements) {
      try {
        await db.execute(sql);
      } catch (e, st) {
        DiagnosticLogger.instance.recordError(
          'pharmacy.schema.index',
          e,
          stackTrace: st,
        );
      }
    }
  }

  /// تعافٍ ذاتي (Auto-Heal) لإضافة كافة الأعمدة اللازمة للجداول إن غابت
  static Future<void> ensurePharmacyColumns(DatabaseExecutor db) async {
    const fallbackSyncCols = <String, String>{
      'workspace_id': "TEXT NOT NULL DEFAULT 'default'",
      'updated_at': "TEXT NOT NULL DEFAULT ''",
      'deleted_at': "TEXT NOT NULL DEFAULT ''",
    };

    for (final table in allTables) {
      try {
        final info = await db.rawQuery('PRAGMA table_info($table)');
        if (info.isEmpty) continue;
        final existing = info.map((c) => '${c['name'] ?? ''}').toSet();
        final expected = tableExpectedColumns[table] ?? fallbackSyncCols;

        for (final entry in expected.entries) {
          if (!existing.contains(entry.key)) {
            await db.execute(
              'ALTER TABLE $table ADD COLUMN ${entry.key} ${entry.value};',
            );
          }
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError(
          'pharmacy.schema.ensure.$table',
          e,
          stackTrace: st,
        );
      }
    }
  }

  /// حذف الجداول (لإعادة التهيئة أو الاختبارات فقط)
  static Future<void> dropPharmacyTables(DatabaseExecutor db) async {
    final tables = [
      tableMovements,
      tableShifts,
      tablePurchases,
      tableInvoiceLines,
      tableInvoices,
      tableBatches,
      tableDrugs,
    ];
    for (final table in tables) {
      await db.execute('DROP TABLE IF EXISTS $table;');
    }
  }
}
