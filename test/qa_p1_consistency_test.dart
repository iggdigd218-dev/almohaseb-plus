import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:nexora_app/core/accounting.dart';
import 'package:nexora_app/core/app_version.dart';
import 'package:nexora_app/core/cloud_config.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/core/sfx.dart';
import 'package:nexora_app/core/theme.dart';
import 'package:nexora_app/data/backup_engine.dart';
import 'package:nexora_app/data/providers.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/sync/cloud_control_service.dart';
import 'package:nexora_app/data/sync/operation.dart';
import 'package:nexora_app/data/sync/sync_engine.dart';
import 'package:nexora_app/ui/tx_form.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  debugDefaultBackendUrlOverride = '';
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  setUpAll(() async {
    await initializeDateFormatting('ar');
    Sfx.setMuted(true);
    SharedPreferences.setMockInitialValues({});
    await (FontLoader('AppNaskh')
          ..addFont(rootBundle.load('assets/fonts/NotoNaskhArabic-Regular.ttf'))
          ..addFont(rootBundle.load('assets/fonts/NotoNaskhArabic-Bold.ttf')))
        .load();
  });

  Future<(Database, Repo, SyncEngine, Directory)> openTestRepo(String tag) async {
    final tmp = await Directory.systemTemp.createTemp('nexora_p1_$tag');
    final db = await databaseFactory.openDatabase(
      p.join(tmp.path, 'test.db'),
      options: OpenDatabaseOptions(
        version: AppDatabase.schemaVersion,
        onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON'),
      ),
    );
    await AppDatabase.createSchema(db);
    await AppDatabase.ensureLatestColumns(db);
    final repo = Repo(databaseProvider: () async => db);
    await repo.initSyncInfra();
    await db.update('devices', {'is_owner': 1});
    final engine = SyncEngine(repo: repo, dbProvider: () async => db);
    return (db, repo, engine, tmp);
  }

  Future<void> disposeTestRepo(
    Database db,
    SyncEngine engine,
    Directory tmp,
  ) async {
    CloudControlService.instance.stop();
    engine.stop();
    try {
      await db.close().timeout(const Duration(seconds: 5), onTimeout: () {});
    } catch (_) {}
    try {
      if (await tmp.exists()) await tmp.delete(recursive: true);
    } catch (_) {}
  }

  Future<File> buildNexoraArchive({
    required Directory dir,
    required String fileName,
    required File dbFile,
    required Map<String, Object?> manifestJson,
  }) async {
    final archive = Archive();
    final manifestBytes = utf8.encode(jsonEncode(manifestJson));
    archive.addFile(
      ArchiveFile('manifest.json', manifestBytes.length, manifestBytes),
    );
    final dbBytes = await dbFile.readAsBytes();
    archive.addFile(ArchiveFile('database.db', dbBytes.length, dbBytes));
    final tarBytes = TarEncoder().encode(archive);
    final gzBytes = const GZipEncoder().encode(tarBytes);
    final outFile = File(p.join(dir.path, fileName));
    await outFile.writeAsBytes(gzBytes, flush: true);
    return outFile;
  }

  group('1. حماية تعديل الفواتير المرتبطة بدفعات مرافقة (companionTx)', () {
    test('Repo.saveTx يرفض تعديل المبلغ/العملة/الحساب للفاتورة أو الدفعة المرافقة ويحافظ على الوسوم الداخلية', () async {
      final (db, repo, engine, tmp) = await openTestRepo('companion_guard');
      try {
        await repo.setSetting('cashbox.allowNegative', '1');
        final now = DateTime(2026, 12, 12, 10, 0);
        await repo.saveCurrency(
          const CurrencyDef('SAR', 'ريال سعودي', 'ر.س', 2, 140),
        );
        final cust1 = await repo.saveAccount(Account(
          name: 'عميل رئيسي',
          kind: AccountKind.customer,
          currency: 'YER',
          notifyChannel: 'none',
          createdAt: now,
          updatedAt: now,
        ));
        final cust2 = await repo.saveAccount(Account(
          name: 'عميل آخر',
          kind: AccountKind.customer,
          currency: 'YER',
          notifyChannel: 'none',
          createdAt: now,
          updatedAt: now,
        ));
        final supId = await repo.saveAccount(Account(
          name: 'مورد جزئي',
          kind: AccountKind.supplier,
          currency: 'YER',
          notifyChannel: 'none',
          createdAt: now,
          updatedAt: now,
        ));
        final itemId = await repo.saveItem(Item(
          name: 'صنف بيع وشراء',
          buyPrice: 400,
          sellPrice: 600,
          quantity: 10,
          createdAt: now,
          updatedAt: now,
        ));

        // 1) فاتورة بيع جزئي مع دفعة مرافقة
        final saleId = await repo.saveTx(
          Tx(
            accountId: cust1,
            accountKind: AccountKind.customer,
            type: OpType.debit,
            amount: 1200,
            currency: 'YER',
            date: now,
            description: 'فاتورة مبيعات جزئية (إجمالي 1,200 — مدفوع 300 — متبقي 900)',
            notes: 'طريقة الدفع: جزئي (مقدم + آجل)',
            createdAt: now,
            updatedAt: now,
          ),
          items: [
            InvoiceLine(
              itemId: itemId,
              name: 'صنف بيع وشراء',
              quantity: 2,
              unitPrice: 600,
              total: 1200,
            ),
          ],
          deductStock: true,
          companionTx: Tx(
            accountId: cust1,
            accountKind: AccountKind.customer,
            type: OpType.inflow,
            amount: 300,
            currency: 'YER',
            date: now,
            description: 'دفعة مقدمة من فاتورة مبيعات (المتبقي: 900)',
            createdAt: now,
            updatedAt: now,
          ),
        );
        final saleTx = (await repo.transactionById(saleId))!;
        final payRows = await db.query(
          'transactions',
          where: "notes LIKE ?",
          whereArgs: ['%[#sale_pay:$saleId]%'],
          limit: 1,
        );
        expect(payRows, hasLength(1));
        final salePayTx = Tx.fromMap(payRows.first);

        expect(await repo.hasCompanionPayment(saleId), isTrue);
        expect(await repo.hasCompanionPayment(salePayTx.id!), isTrue);

        // رفض تغيير المبلغ / العملة / الحساب / النوع على الفاتورة عبر saveTx
        await expectLater(
          repo.saveTx(saleTx.copyWith(amount: 1500), deductStock: false),
          throwsStateError,
        );
        await expectLater(
          repo.saveTx(saleTx.copyWith(currency: 'SAR'), deductStock: false),
          throwsStateError,
        );
        await expectLater(
          repo.saveTx(saleTx.copyWith(accountId: cust2), deductStock: false),
          throwsStateError,
        );
        await expectLater(
          repo.saveTx(saleTx.copyWith(type: OpType.inflow), deductStock: false),
          throwsStateError,
        );

        // رفض تغيير المبلغ على الدفعة المرافقة نفسها عبر saveTx
        await expectLater(
          repo.saveTx(salePayTx.copyWith(amount: 450), deductStock: false),
          throwsStateError,
        );

        // السماح بتعديل الوصف والملاحظات فقط مع حماية الوسم الداخلي [#sale_pay:]
        await repo.saveTx(
          salePayTx.copyWith(
            description: 'وصف محدث للدفعة',
            notes: 'ملاحظة مضافة بدون وسم',
          ),
          deductStock: false,
        );
        final updatedPay = (await repo.transactionById(salePayTx.id!))!;
        expect(updatedPay.description, 'وصف محدث للدفعة');
        expect(updatedPay.notes, contains('ملاحظة مضافة بدون وسم'));
        expect(updatedPay.notes, contains('[#sale_pay:$saleId]'));

        // المسار المتزامن المخصص يسمح بتعديل القيم المالية عند الحاجة
        await repo.saveCompanionLinkedTx(
          saleTx.copyWith(amount: 1400),
          deductStock: false,
        );
        expect((await repo.transactionById(saleId))!.amount, 1400);

        // 2) فاتورة مشتريات جزئية ([PURCHASE_PAID:] + [#pur_pay:])
        final purId = await repo.savePurchaseInvoice(
          supplierId: supId,
          currency: 'YER',
          paymentMode: 'partial',
          paidAmount: 400,
          date: now,
          notes: 'شراء تجريبي',
          lines: [
            PurchaseLineInput(
              itemId: itemId,
              name: 'صنف بيع وشراء',
              quantity: 2,
              buyPrice: 400,
            ),
          ],
        );
        final purTx = (await repo.transactionById(purId))!;
        final purPayRows = await db.query(
          'transactions',
          where: "doc_kind = 'purchase_payment' AND notes LIKE ?",
          whereArgs: ['%[#pur_pay:$purId]%'],
          limit: 1,
        );
        expect(purPayRows, hasLength(1));
        final purPayTx = Tx.fromMap(purPayRows.first);

        expect(await repo.hasCompanionPayment(purId), isTrue);
        expect(await repo.hasCompanionPayment(purPayTx.id!), isTrue);

        await expectLater(
          repo.saveTx(purTx.copyWith(amount: 999), deductStock: false),
          throwsStateError,
        );
        await expectLater(
          repo.saveTx(purTx.copyWith(currency: 'SAR'), deductStock: false),
          throwsStateError,
        );
        await expectLater(
          repo.saveTx(purTx.copyWith(accountId: cust1), deductStock: false),
          throwsStateError,
        );

        // تعديل الوصف على فاتورة المشتريات يحفظ وسوم [PURCHASE_MODE:partial] و [PURCHASE_PAID:400.0]
        await repo.saveTx(
          purTx.copyWith(
            description: 'وصف مشتريات محدث',
            notes: 'ملاحظة بدون وسوم',
          ),
          deductStock: false,
        );
        final updatedPur = (await repo.transactionById(purId))!;
        expect(updatedPur.description, 'وصف مشتريات محدث');
        expect(updatedPur.notes, contains('[PURCHASE_MODE:partial]'));
        expect(updatedPur.notes, contains('[PURCHASE_PAID:'));
      } finally {
        await disposeTestRepo(db, engine, tmp);
      }
    });

    testWidgets('TxForm يقفل الحقول المالية ويعرض رسالة تنبيه للفاتورة المرتبطة بدفعة مرافقة ويحفظ الوصف بأمان', (tester) async {
      late Directory tmp;
      late Database db;
      late Repo repo;
      late SyncEngine engine;
      late ProviderContainer container;
      late int saleId;
      late Tx saleTx;

      await tester.runAsync(() async {
        (db, repo, engine, tmp) = await openTestRepo('tx_form_companion');
        final now = DateTime(2026, 12, 12, 11, 0);
        final custId = await repo.saveAccount(Account(
          name: 'عميل الدفع الجزئي',
          kind: AccountKind.customer,
          currency: 'YER',
          notifyChannel: 'none',
          createdAt: now,
          updatedAt: now,
        ));
        final itemId = await repo.saveItem(Item(
          name: 'صنف جزئي',
          sellPrice: 500,
          quantity: 10,
          createdAt: now,
          updatedAt: now,
        ));
        saleId = await repo.saveTx(
          Tx(
            accountId: custId,
            accountKind: AccountKind.customer,
            type: OpType.debit,
            amount: 1000,
            currency: 'YER',
            category: 'مبيعات',
            date: now,
            description: 'فاتورة بيع جزئي أصلية',
            notes: 'طريقة الدفع: جزئي\nملاحظة المستخدم',
            createdAt: now,
            updatedAt: now,
          ),
          items: [
            InvoiceLine(
              itemId: itemId,
              name: 'صنف جزئي',
              quantity: 2,
              unitPrice: 500,
              total: 1000,
            ),
          ],
          deductStock: true,
          companionTx: Tx(
            accountId: custId,
            accountKind: AccountKind.customer,
            type: OpType.inflow,
            amount: 400,
            currency: 'YER',
            date: now,
            description: 'دفعة مقدمة من فاتورة مبيعات (المتبقي: 600)',
            createdAt: now,
            updatedAt: now,
          ),
        );
        saleTx = (await repo.transactionById(saleId))!;
        container = ProviderContainer(
          overrides: [
            repoProvider.overrideWithValue(repo),
            syncEngineProvider.overrideWithValue(engine),
          ],
        );
        await Future.wait([
          container.read(settingsProvider.future),
          container.read(allAccountsProvider.future),
          container.read(currenciesProvider.future),
          container.read(currentUserProvider.future),
        ]);
      });

      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(420, 1200);

      try {
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: AppTheme.light(),
              locale: const Locale('ar'),
              supportedLocales: const [Locale('ar')],
              localizationsDelegates: GlobalMaterialLocalizations.delegates,
              home: Scaffold(
                body: Builder(
                  builder: (ctx) => Center(
                    child: FilledButton(
                      onPressed: () {
                        showModalBottomSheet<bool>(
                          context: ctx,
                          isScrollControlled: true,
                          builder: (_) => Padding(
                            padding: const EdgeInsets.all(8),
                            child: TxForm(existing: saleTx),
                          ),
                        );
                      },
                      child: const Text('فتح النموذج'),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.tap(find.text('فتح النموذج'));
        await tester.pump(const Duration(milliseconds: 300));
        for (var i = 0; i < 8; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump(const Duration(milliseconds: 80));
        }

        // ظهور رسالة التنبيه وإقفال الحقول المالية
        expect(find.text('الفاتورة مرتبطة بدفعة مرافقة'), findsOneWidget);

        final amountField = tester.widget<TextFormField>(
          find.widgetWithText(TextFormField, 'المبلغ *'),
        );
        expect(amountField.enabled, isFalse);

        final calcBtn = tester.widget<IconButton>(
          find.widgetWithIcon(IconButton, Icons.calculate_outlined),
        );
        expect(calcBtn.onPressed, isNull);

        final accDropdown = tester.widget<DropdownButton<int>>(
          find.byType(DropdownButton<int>).first,
        );
        expect(accDropdown.onChanged, isNull);

        final curDropdown = tester.widget<DropdownButton<String>>(
          find.byType(DropdownButton<String>).first,
        );
        expect(curDropdown.onChanged, isNull);

        // تعديل البيان / الوصف فقط يبقى متاحاً ويُحفظ دون مساس بالقيم المالية
        final descField = find.widgetWithText(TextFormField, 'البيان / الوصف');
        await tester.enterText(descField, 'وصف محدث مع بقاء الدفعة المرافقة');
        await tester.pump();

        final saveBtn = find.text('حفظ العملية');
        await tester.ensureVisible(saveBtn);
        await tester.pump(const Duration(milliseconds: 150));
        await tester.tap(saveBtn);

        for (var i = 0; i < 30; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump(const Duration(milliseconds: 80));
          final row = await tester.runAsync(() => repo.transactionById(saleId));
          if (row?.description == 'وصف محدث مع بقاء الدفعة المرافقة') break;
        }

        final after = await tester.runAsync(() => repo.transactionById(saleId));
        expect(after?.description, 'وصف محدث مع بقاء الدفعة المرافقة');
        expect(after?.amount, 1000);
        expect(after?.currency, 'YER');
        expect(after?.accountId, saleTx.accountId);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 5));
        container.dispose();
        await tester.runAsync(() => disposeTestRepo(db, engine, tmp));
      }
    });
  });

  group('2. حماية restoreFromTrash عند استرجاع فواتير بأصناف محذوفة', () {
    test('يعيد تفعيل الصنف المحذوف ليناً قبل خصم المخزون ويتخطى الصنف المحذوف نهائياً دون حركات يتيمة', () async {
      final (db, repo, engine, tmp) = await openTestRepo('restore_items');
      try {
        final now = DateTime(2026, 12, 12, 12, 0);
        final custId = await repo.saveAccount(Account(
          name: 'عميل سلة',
          kind: AccountKind.customer,
          currency: 'YER',
          notifyChannel: 'none',
          createdAt: now,
          updatedAt: now,
        ));
        final softItemId = await repo.saveItem(Item(
          name: 'صنف محذوف ليناً',
          sellPrice: 250,
          quantity: 10,
          createdAt: now,
          updatedAt: now,
        ));
        final hardItemId = await repo.saveItem(Item(
          name: 'صنف محذوف نهائياً',
          sellPrice: 300,
          quantity: 8,
          createdAt: now,
          updatedAt: now,
        ));

        final saleId = await repo.saveTx(
          Tx(
            accountId: custId,
            accountKind: AccountKind.customer,
            type: OpType.debit,
            amount: 800,
            currency: 'YER',
            date: now,
            description: 'فاتورة بأصناف مختلطة',
            createdAt: now,
            updatedAt: now,
          ),
          items: [
            InvoiceLine(
              itemId: softItemId,
              name: 'صنف محذوف ليناً',
              quantity: 2,
              unitPrice: 250,
              total: 500,
            ),
            InvoiceLine(
              itemId: hardItemId,
              name: 'صنف محذوف نهائياً',
              quantity: 1,
              unitPrice: 300,
              total: 300,
            ),
          ],
          deductStock: true,
        );

        // حذف الفاتورة إلى سلة المهملات (تعود الكميات: soft=10, hard=8)
        await repo.deleteTx(saleId);
        expect((await repo.item(softItemId))!.quantity, 10);
        expect((await repo.item(hardItemId))!.quantity, 8);

        // 1) حذف الصنف الأول حذفاً ليناً
        await repo.deleteItem(softItemId);
        final softRows = await db.query(
          'items',
          where: 'id = ?',
          whereArgs: [softItemId],
        );
        expect(softRows.first['is_deleted'], 1);

        // 2) حذف الصنف الثاني حذفاً نهائياً من قاعدة البيانات
        await db.execute('PRAGMA foreign_keys = OFF');
        await AppDatabase.runWithStockMoveResetAllowed(db, () async {
          await db.delete('stock_moves', where: 'item_id = ?', whereArgs: [hardItemId]);
          await db.delete('items', where: 'id = ?', whereArgs: [hardItemId]);
        });
        await db.execute('PRAGMA foreign_keys = ON');

        final trashRows = await repo.trash();
        final txTrash = trashRows.firstWhere((r) {
          if (r['store'] != 'transactions') return false;
          final payload = jsonDecode('${r['payload']}') as Map<String, Object?>;
          final txMap = payload['transaction'] as Map<String, Object?>?;
          return txMap?['id'] == saleId;
        });
        await repo.restoreFromTrash(txTrash['id'] as int);

        // الفاتورة استُعيدت مع أسطرها كاملة دون انهيار
        final restoredTx = await repo.transactionById(saleId);
        expect(restoredTx, isNotNull);
        final restoredLines = await repo.transactionItems(saleId);
        expect(restoredLines, hasLength(2));
        final restoredHardLine = restoredLines.firstWhere(
          (l) => l.name == 'صنف محذوف نهائياً',
        );
        expect(restoredHardLine.itemId, isNull);

        // الصنف المحذوف ليناً أُعيد تفعيله وسُجلت عملية restore قبل خصم المخزون
        final reactivated = await repo.item(softItemId);
        expect(reactivated, isNotNull);
        expect(reactivated!.isDeleted, isFalse);
        expect(reactivated.isActive, isTrue);
        expect(reactivated.archived, isFalse);
        expect(reactivated.quantity, 8);

        final itemOps = await db.query(
          'operations',
          where: "entity_type = 'item' AND entity_id = ?",
          whereArgs: ['$softItemId'],
          orderBy: 'id ASC',
        );
        expect(
          itemOps.any((o) => o['op_type'] == OpKind.restore.name),
          isTrue,
        );

        // لا توجد أي حركات مخزون يتيمة للصنف المحذوف نهائياً + تسجيل تحذير واضح
        final orphanMoves = await db.query(
          'stock_moves',
          where: 'item_id = ?',
          whereArgs: [hardItemId],
        );
        expect(orphanMoves, isEmpty);

        final activities = await db.query(
          'activity',
          where: 'ref_type = ? AND ref_id = ?',
          whereArgs: ['stock', '$saleId'],
        );
        expect(
          activities.any((a) => '${a['text']}'.contains('محذوف نهائياً')),
          isTrue,
        );
      } finally {
        await disposeTestRepo(db, engine, tmp);
      }
    });

    test('استرجاع فاتورة مشتريات يعيد تفعيل الصنف المحذوف ليناً ويتجاوز المحذوف نهائياً', () async {
      final (db, repo, engine, tmp) = await openTestRepo('restore_purchase');
      try {
        final now = DateTime(2026, 12, 12, 12, 30);
        final supId = await repo.saveAccount(Account(
          name: 'مورد سلة',
          kind: AccountKind.supplier,
          currency: 'YER',
          notifyChannel: 'none',
          createdAt: now,
          updatedAt: now,
        ));
        final softItemId = await repo.saveItem(Item(
          name: 'صنف شراء لين',
          buyPrice: 100,
          sellPrice: 150,
          quantity: 4,
          createdAt: now,
          updatedAt: now,
        ));
        final hardItemId = await repo.saveItem(Item(
          name: 'صنف شراء نهائي',
          buyPrice: 200,
          sellPrice: 250,
          quantity: 2,
          createdAt: now,
          updatedAt: now,
        ));

        final purId = await repo.savePurchaseInvoice(
          supplierId: supId,
          currency: 'YER',
          paymentMode: 'credit',
          date: now,
          lines: [
            PurchaseLineInput(
              itemId: softItemId,
              name: 'صنف شراء لين',
              quantity: 3,
              buyPrice: 100,
            ),
            PurchaseLineInput(
              itemId: hardItemId,
              name: 'صنف شراء نهائي',
              quantity: 2,
              buyPrice: 200,
            ),
          ],
        );
        await repo.deleteTx(purId);
        expect((await repo.item(softItemId))!.quantity, 4);

        await repo.deleteItem(softItemId);
        await db.execute('PRAGMA foreign_keys = OFF');
        await AppDatabase.runWithStockMoveResetAllowed(db, () async {
          await db.delete('stock_moves', where: 'item_id = ?', whereArgs: [hardItemId]);
          await db.delete('items', where: 'id = ?', whereArgs: [hardItemId]);
        });
        await db.execute('PRAGMA foreign_keys = ON');

        final trashRows = await repo.trash();
        final purTrash = trashRows.firstWhere((r) {
          if (r['store'] != 'transactions') return false;
          final payload = jsonDecode('${r['payload']}') as Map<String, Object?>;
          final txMap = payload['transaction'] as Map<String, Object?>?;
          return txMap?['id'] == purId;
        });
        await repo.restoreFromTrash(purTrash['id'] as int);

        final softAfter = await repo.item(softItemId);
        expect(softAfter!.isDeleted, isFalse);
        expect(softAfter.quantity, 7);

        final orphanMoves = await db.query(
          'stock_moves',
          where: 'item_id = ?',
          whereArgs: [hardItemId],
        );
        expect(orphanMoves, isEmpty);
      } finally {
        await disposeTestRepo(db, engine, tmp);
      }
    });
  });

  group('3. التحقق من توافق schemaVersion والترقية الآمنة عند الاستعادة', () {
    test('يرفض النسخة ذات schemaVersion أحدث من التطبيق الحالي سواء في .nexora أو .db أو executeRestore', () async {
      final (db, repo, engine, tmp) = await openTestRepo('schema_too_new');
      try {
        // إنشاء قاعدة بيانات صالحة بإصدار schema_version أحدث (+1)
        final srcDbPath = p.join(tmp.path, 'newer.db');
        final srcDb = await databaseFactory.openDatabase(
          srcDbPath,
          options: OpenDatabaseOptions(
            version: AppDatabase.schemaVersion + 1,
            onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON'),
          ),
        );
        await AppDatabase.createSchema(srcDb);
        await srcDb.execute(
          'PRAGMA user_version = ${AppDatabase.schemaVersion + 1}',
        );
        await srcDb.close();
        final srcDbFile = File(srcDbPath);

        // 1) حزمة .nexora تحمل schema_version أحدث
        final newerPkg = await buildNexoraArchive(
          dir: tmp,
          fileName: 'newer_backup.nexora',
          dbFile: srcDbFile,
          manifestJson: {
            'app': 'Nexora',
            'version': kAppVersion,
            'workspace_id': 'default',
            'created_at': DateTime.now().toUtc().toIso8601String(),
            'schema_version': AppDatabase.schemaVersion + 1,
            'last_transaction_time': '',
          },
        );
        await expectLater(
          BackupEngine.inspectBackupFile(
            repo,
            newerPkg,
            enforceSyncGuard: false,
            allowCrossWorkspace: true,
          ),
          throwsA(isA<BackupSchemaTooNewException>()),
        );

        // 2) ملف .db خام يحمل PRAGMA user_version أحدث
        await expectLater(
          BackupEngine.inspectBackupFile(
            repo,
            srcDbFile,
            enforceSyncGuard: false,
            allowCrossWorkspace: true,
          ),
          throwsA(isA<BackupSchemaTooNewException>()),
        );

        // 3) executeRestore يرفض حتى عند تمرير نتيجة فحص مصنوعة يدوياً
        final forgedInspection = BackupInspectionResult(
          manifest: BackupManifest(
            app: 'Nexora',
            version: kAppVersion,
            workspaceId: 'default',
            createdAt: DateTime.now().toUtc().toIso8601String(),
            schemaVersion: AppDatabase.schemaVersion + 1,
            lastTransactionTime: '',
          ),
          extractedDbFile: srcDbFile,
          isOutdated: false,
        );
        await expectLater(
          BackupEngine.executeRestore(
            repo,
            forgedInspection,
            enforceSyncGuard: false,
            allowCrossWorkspace: true,
          ),
          throwsA(isA<BackupSchemaTooNewException>()),
        );

        // 4) replaceDatabaseFile يرفض دون إغلاق أو تخريب قاعدة البيانات الحالية
        await expectLater(
          repo.replaceDatabaseFile(srcDbFile),
          throwsA(isA<BackupImportException>()),
        );
        expect(db.isOpen, isTrue);
      } finally {
        await disposeTestRepo(db, engine, tmp);
      }
    });

    test('يفحص النسخة ذات schemaVersion أقدم بتحذير واضح ويرقّي القاعدة عند الاستعادة دون فقدان البيانات', () async {
      final (db, repo, engine, tmp) = await openTestRepo('schema_upgrade');
      try {
        const oldSchemaVersion = 30;
        final oldDbPath = p.join(tmp.path, 'legacy_v30.db');
        final oldDb = await databaseFactory.openDatabase(
          oldDbPath,
          options: OpenDatabaseOptions(
            version: oldSchemaVersion,
            onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON'),
          ),
        );
        await AppDatabase.createSchema(oldDb);
        final oldNow = DateTime(2026, 9, 1, 10, 0).toIso8601String();
        await oldDb.insert('accounts', {
          'id': 501,
          'workspace_id': 'default',
          'name': 'عميل نسخة قديمة v30',
          'kind': 'customer',
          'currency': 'YER',
          'created_at': oldNow,
          'updated_at': oldNow,
        });
        await oldDb.insert('transactions', {
          'id': 601,
          'workspace_id': 'default',
          'account_id': 501,
          'account_kind': 'customer',
          'type': 'debit',
          'amount': 7500.0,
          'currency': 'YER',
          'description': 'حركة من نسخة v30',
          'date': oldNow,
          'created_at': oldNow,
          'updated_at': oldNow,
        });
        // إزالة جدول v34 وإرجاع user_version إلى 30 لمحاكاة نسخة أقدم حقيقية
        await oldDb.execute('DROP TABLE IF EXISTS work_shifts');
        await oldDb.delete(
          'sync_meta',
          where: "key IN ('schema_ensured_v', 'schemaVersion')",
        );
        await oldDb.execute('PRAGMA user_version = $oldSchemaVersion');
        await oldDb.close();

        final oldPkg = await buildNexoraArchive(
          dir: tmp,
          fileName: 'legacy_v30.nexora',
          dbFile: File(oldDbPath),
          manifestJson: {
            'app': 'Nexora',
            'version': '3.98.0',
            'workspace_id': 'default',
            'created_at': oldNow,
            'schema_version': oldSchemaVersion,
            'last_transaction_time': oldNow,
          },
        );

        final inspection = await BackupEngine.inspectBackupFile(
          repo,
          oldPkg,
          enforceSyncGuard: false,
          allowCrossWorkspace: true,
        );
        expect(inspection.requiresSchemaUpgrade, isTrue);
        expect(inspection.schemaUpgradeWarning, isNotNull);
        expect(inspection.schemaUpgradeWarning!, contains('v$oldSchemaVersion'));
        expect(
          inspection.schemaUpgradeWarning!,
          contains('v${AppDatabase.schemaVersion}'),
        );

        final safetyDir = await Directory(p.join(tmp.path, 'safety')).create();
        final result = await BackupEngine.executeRestore(
          repo,
          inspection,
          confirmedOutdated: true,
          safetySnapshotDirectory: safetyDir,
          enforceSyncGuard: false,
          allowCrossWorkspace: true,
        );
        expect(result.safetySnapshotFile.existsSync(), isTrue);

        // التحقق من بقاء البيانات التاريخية وترقية المخطط بالكامل
        final restoredAcc = await repo.account(501);
        final restoredTx = await repo.transactionById(601);
        expect(restoredAcc?.name, 'عميل نسخة قديمة v30');
        expect(restoredTx?.amount, 7500.0);

        final reopenedDb = await repo.database;
        final verRows = await reopenedDb.rawQuery('PRAGMA user_version');
        final currentVer = (verRows.first.values.first as num?)?.toInt() ?? 0;
        expect(currentVer, AppDatabase.schemaVersion);

        final shiftTables = await reopenedDb.rawQuery(
          "SELECT name FROM sqlite_master WHERE type='table' AND name='work_shifts'",
        );
        expect(shiftTables, hasLength(1));

        final itemCols = await reopenedDb.rawQuery('PRAGMA table_info(items)');
        expect(itemCols.any((c) => c['name'] == 'units_json'), isTrue);

        final lineCols = await reopenedDb.rawQuery(
          'PRAGMA table_info(transaction_items)',
        );
        expect(lineCols.any((c) => c['name'] == 'unit_factor'), isTrue);
        await disposeTestRepo(reopenedDb, engine, tmp);
      } finally {
        await disposeTestRepo(db, engine, tmp);
      }
    });
  });
}
