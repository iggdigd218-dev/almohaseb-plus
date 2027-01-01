// مخطط جداول نشاط الصيدليات والمستودعات الطبية في SQLite
// متوافق تماماً مع نظام almohaseb-plus

import 'package:sqflite/sqflite.dart';

class PharmacyDbSchema {
  PharmacyDbSchema._();

  static const String tableDrugs = 'pharmacy_drugs';
  static const String tableBatches = 'pharmacy_batches';
  static const String tableInvoices = 'pharmacy_invoices';
  static const String tableInvoiceLines = 'pharmacy_invoice_lines';
  static const String tablePurchases = 'pharmacy_purchases';
  static const String tableShifts = 'pharmacy_shifts';
  static const String tableMovements = 'pharmacy_movements';

  static const List<String> createStatements = [
    '''
    CREATE TABLE IF NOT EXISTS $tableDrugs (
      id TEXT PRIMARY KEY,
      code TEXT NOT NULL UNIQUE,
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
      is_active INTEGER NOT NULL DEFAULT 1
    );
    ''',
    '''
    CREATE INDEX IF NOT EXISTS idx_ph_drugs_code ON $tableDrugs(code);
    ''',
    '''
    CREATE INDEX IF NOT EXISTS idx_ph_drugs_barcode_box ON $tableDrugs(barcode_box);
    ''',
    '''
    CREATE INDEX IF NOT EXISTS idx_ph_drugs_barcode_strip ON $tableDrugs(barcode_strip);
    ''',
    '''
    CREATE INDEX IF NOT EXISTS idx_ph_drugs_category ON $tableDrugs(category);
    ''',
    '''
    CREATE TABLE IF NOT EXISTS $tableBatches (
      id TEXT PRIMARY KEY,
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
      FOREIGN KEY (drug_id) REFERENCES $tableDrugs(id) ON DELETE CASCADE
    );
    ''',
    '''
    CREATE INDEX IF NOT EXISTS idx_ph_batches_drug ON $tableBatches(drug_id);
    ''',
    '''
    CREATE INDEX IF NOT EXISTS idx_ph_batches_expiry ON $tableBatches(expiry_date);
    ''',
    '''
    CREATE TABLE IF NOT EXISTS $tableInvoices (
      id TEXT PRIMARY KEY,
      invoice_no TEXT NOT NULL UNIQUE,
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
      updated_at TEXT NOT NULL,
      print_count INTEGER NOT NULL DEFAULT 0,
      discount_percent REAL NOT NULL DEFAULT 0.0,
      extra_fees REAL NOT NULL DEFAULT 0.0,
      payment_split_json TEXT NOT NULL DEFAULT '',
      status TEXT NOT NULL DEFAULT 'posted'
    );
    ''',
    '''
    CREATE INDEX IF NOT EXISTS idx_ph_inv_date ON $tableInvoices(date);
    ''',
    '''
    CREATE INDEX IF NOT EXISTS idx_ph_inv_no ON $tableInvoices(invoice_no);
    ''',
    '''
    CREATE TABLE IF NOT EXISTS $tableInvoiceLines (
      id TEXT PRIMARY KEY,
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
      FOREIGN KEY (invoice_id) REFERENCES $tableInvoices(id) ON DELETE CASCADE
    );
    ''',
    '''
    CREATE INDEX IF NOT EXISTS idx_ph_inv_lines_inv ON $tableInvoiceLines(invoice_id);
    ''',
    '''
    CREATE TABLE IF NOT EXISTS $tablePurchases (
      id TEXT PRIMARY KEY,
      doc_no TEXT NOT NULL UNIQUE,
      supplier_invoice_no TEXT NOT NULL DEFAULT '',
      supplier_name TEXT NOT NULL,
      warehouse_name TEXT NOT NULL DEFAULT '',
      date TEXT NOT NULL,
      payment_method TEXT NOT NULL DEFAULT 'cash',
      notes TEXT NOT NULL DEFAULT '',
      net_total REAL NOT NULL DEFAULT 0.0,
      entered_by TEXT NOT NULL DEFAULT '',
      entered_at TEXT NOT NULL,
      lines_json TEXT NOT NULL
    );
    ''',
    '''
    CREATE TABLE IF NOT EXISTS $tableShifts (
      id TEXT PRIMARY KEY,
      doc_no TEXT NOT NULL UNIQUE,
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
      notes TEXT NOT NULL DEFAULT ''
    );
    ''',
    '''
    CREATE INDEX IF NOT EXISTS idx_ph_shifts_date ON $tableShifts(date);
    ''',
    '''
    CREATE TABLE IF NOT EXISTS $tableMovements (
      id TEXT PRIMARY KEY,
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
      by_user TEXT NOT NULL DEFAULT ''
    );
    ''',
    '''
    CREATE INDEX IF NOT EXISTS idx_ph_mov_drug_batch ON $tableMovements(drug_id, batch_id);
    ''',
    '''
    CREATE INDEX IF NOT EXISTS idx_ph_mov_date ON $tableMovements(date, time);
    '''
  ];

  /// إنشاء جداول وفهارس نشاط الصيدليات على أي منفذ قاعدة بيانات
  static Future<void> createPharmacyTables(DatabaseExecutor db) async {
    for (final sql in createStatements) {
      await db.execute(sql);
    }
  }

  /// حذف الجداول (لإعادة التهيئة أو الاختبارات)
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
