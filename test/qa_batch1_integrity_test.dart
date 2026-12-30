import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:nexora_app/core/accounting.dart';
import 'package:nexora_app/core/cloud_config.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/core/sfx.dart';
import 'package:nexora_app/core/theme.dart';
import 'package:nexora_app/data/providers.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/sync/cloud_control_service.dart';
import 'package:nexora_app/data/sync/sync_engine.dart';
import 'package:nexora_app/ui/tx_form.dart';
import 'package:nexora_app/ui/tx_share.dart';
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
    final tmp = await Directory.systemTemp.createTemp('nexora_b1_$tag');
    final db = await databaseFactory.openDatabase(
      '${tmp.path}/test.db',
      options: OpenDatabaseOptions(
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

  group('حزمة 1 — اتجاه الرصيد، الدفعة المرافقة، وحماية تعديل العمليات', () {
    test('TxShare.caption يعرض عليه للرصيد الموجب وله للسالب ويُخفي الوسوم الداخلية', () async {
      final (db, repo, engine, tmp) = await openTestRepo('tx_share_dir');
      try {
        final now = DateTime(2026, 12, 11, 10, 0);
        final debitAccId = await repo.saveAccount(Account(
          name: 'عميل عليه رصيد',
          kind: AccountKind.customer,
          currency: 'YER',
          notifyChannel: 'none',
          createdAt: now,
          updatedAt: now,
        ));
        final creditAccId = await repo.saveAccount(Account(
          name: 'عميل له رصيد',
          kind: AccountKind.customer,
          currency: 'YER',
          notifyChannel: 'none',
          createdAt: now,
          updatedAt: now,
        ));

        final debitTxId = await repo.saveTx(Tx(
          accountId: debitAccId,
          accountKind: AccountKind.customer,
          type: OpType.debit,
          amount: 1500,
          currency: 'YER',
          date: now,
          description: 'بضاعة آجلة',
          notes: 'ملاحظة ظاهرة\n[#sale_pay:99]',
          createdAt: now,
          updatedAt: now,
        ));
        final debitAcc = (await repo.account(debitAccId))!;
        final debitTx = (await repo.transactionById(debitTxId))!;
        final debitCap = await TxShare.caption(
          repo: repo,
          tx: debitTx,
          account: debitAcc,
        );
        expect(debitCap, contains('(عليكم)'));
        expect(debitCap, isNot(contains('(لكم)')));
        expect(debitCap, isNot(contains('[#sale_pay:')));
        expect(debitCap, contains('ملاحظة ظاهرة'));

        final creditTxId = await repo.saveTx(Tx(
          accountId: creditAccId,
          accountKind: AccountKind.customer,
          type: OpType.credit,
          amount: 800,
          currency: 'YER',
          date: now,
          description: 'دفعة مقدمة',
          notes: 'سداد مسبق [#pur_pay:77]',
          createdAt: now,
          updatedAt: now,
        ));
        final creditAcc = (await repo.account(creditAccId))!;
        final creditTx = (await repo.transactionById(creditTxId))!;
        final creditCap = await TxShare.caption(
          repo: repo,
          tx: creditTx,
          account: creditAcc,
        );
        expect(creditCap, contains('(لكم)'));
        expect(creditCap, isNot(contains('(عليكم)')));
        expect(creditCap, isNot(contains('[#pur_pay:')));
        expect(creditCap, contains('سداد مسبق'));
      } finally {
        await disposeTestRepo(db, engine, tmp);
      }
    });

    test('حذف واسترجاع فاتورة البيع الجزئي يربط دفعتها المرافقة دون مساس بالدفعات المستقلة', () async {
      final (db, repo, engine, tmp) = await openTestRepo('partial_sale_comp');
      try {
        final now = DateTime(2026, 12, 11, 11, 0);
        final custId = await repo.saveAccount(Account(
          name: 'عميل بيع جزئي',
          kind: AccountKind.customer,
          currency: 'YER',
          notifyChannel: 'none',
          createdAt: now,
          updatedAt: now,
        ));
        final itemId = await repo.saveItem(Item(
          name: 'صنف اختبار',
          sellPrice: 1000,
          quantity: 10,
          createdAt: now,
          updatedAt: now,
        ));

        // 1) دفعة مستقلة سابقة من العميل (يجب ألا تُحذف أبداً مع الفاتورة)
        final indepId = await repo.saveTx(Tx(
          accountId: custId,
          accountKind: AccountKind.customer,
          type: OpType.inflow,
          amount: 200,
          currency: 'YER',
          date: now,
          description: 'سداد مستقل قديم',
          createdAt: now,
          updatedAt: now,
        ));

        // 2) فاتورة بيع جزئي (1000 إجمالي - 300 دفعة مقدمة = 700 متبقي)
        final saleId = await repo.saveTx(
          Tx(
            accountId: custId,
            accountKind: AccountKind.customer,
            type: OpType.debit,
            amount: 1000,
            currency: 'YER',
            date: now,
            description: 'فاتورة مبيعات جزئية (إجمالي 1,000 — مدفوع 300 — متبقي 700)',
            notes: 'طريقة الدفع: جزئي (مقدم + آجل)',
            createdAt: now,
            updatedAt: now,
          ),
          items: [
            InvoiceLine(
              itemId: itemId,
              name: 'صنف اختبار',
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
            amount: 300,
            currency: 'YER',
            date: now,
            description: 'دفعة مقدمة من فاتورة مبيعات (المتبقي: 700)',
            createdAt: now,
            updatedAt: now,
          ),
        );

        // التأكد من وسم الدفعة المرافقة وعدم احتسابها كمرتجع مبيعات
        final taggedPayRows = await db.query(
          'transactions',
          where: "notes LIKE ?",
          whereArgs: ['%[#sale_pay:$saleId]%'],
        );
        expect(taggedPayRows, hasLength(1));
        expect(taggedPayRows.first['doc_kind'], 'sale_payment');
        expect(taggedPayRows.first['original_tx_id'], isNull);
        expect(await repo.returnedAmountForInvoice(saleId), 0);
        // الرصيد: -200 (مستقلة) + 1000 (فاتورة) - 300 (دفعة مرافقة) = 500
        expect(await repo.balanceOf((await repo.account(custId))!), 500);
        expect((await repo.item(itemId))!.quantity, 8);

        // 3) حذف الفاتورة: تُحذف الفاتورة والدفعة المرافقة وتعود الكمية وتبقى الدفعة المستقلة
        await repo.deleteTx(saleId);
        expect(await repo.balanceOf((await repo.account(custId))!), -200);
        expect((await repo.item(itemId))!.quantity, 10);
        final indepRow = await repo.transactionById(indepId);
        expect(indepRow, isNotNull);
        final activePayRows = await db.query(
          'transactions',
          where: "id = ? AND COALESCE(deleted_at, '') = ''",
          whereArgs: [taggedPayRows.first['id']],
        );
        expect(activePayRows, isEmpty);

        // 4) استرجاع الفاتورة من سلة المحذوفات: يسترجع الفاتورة + الدفعة المرافقة + يخصم المخزون
        final trashRows = await repo.trash();
        expect(trashRows, isNotEmpty);
        await repo.restoreFromTrash(trashRows.first['id'] as int);
        expect(await repo.balanceOf((await repo.account(custId))!), 500);
        expect((await repo.item(itemId))!.quantity, 8);
        final restoredPayRows = await db.query(
          'transactions',
          where: "id = ? AND COALESCE(deleted_at, '') = ''",
          whereArgs: [taggedPayRows.first['id']],
        );
        expect(restoredPayRows, hasLength(1));
      } finally {
        await disposeTestRepo(db, engine, tmp);
      }
    });

    test('saveTx عند التعديل يحافظ على الحقول الهيكلية وبنود المستندات المحمية ويمنع تجاوز سقف المرتجع', () async {
      final (db, repo, engine, tmp) = await openTestRepo('save_tx_protect');
      try {
        final now = DateTime(2026, 12, 11, 12, 0);
        final supId = await repo.saveAccount(Account(
          name: 'مورد الاختبار',
          kind: AccountKind.supplier,
          currency: 'YER',
          notifyChannel: 'none',
          createdAt: now,
          updatedAt: now,
        ));
        final custId = await repo.saveAccount(Account(
          name: 'عميل المرتجع',
          kind: AccountKind.customer,
          currency: 'YER',
          notifyChannel: 'none',
          createdAt: now,
          updatedAt: now,
        ));
        final itemId = await repo.saveItem(Item(
          name: 'صنف مشتريات',
          buyPrice: 400,
          sellPrice: 600,
          quantity: 5,
          createdAt: now,
          updatedAt: now,
        ));

        // 1) فاتورة مشتريات بحقول هيكلية وبنود
        final purId = await repo.saveTx(
          Tx(
            accountId: supId,
            accountKind: AccountKind.supplier,
            type: OpType.credit,
            amount: 800,
            currency: 'YER',
            category: 'مشتريات',
            docKind: 'purchase',
            date: now,
            description: 'فاتورة مشتريات',
            createdAt: now,
            updatedAt: now,
          ),
          items: [
            InvoiceLine(
              itemId: itemId,
              name: 'صنف مشتريات',
              quantity: 2,
              unitPrice: 400,
              total: 800,
            ),
          ],
          deductStock: false,
        );
        final purSaved = (await repo.transactionById(purId))!;
        expect(purSaved.docKind, 'purchase');
        expect(purSaved.shiftId, isNotNull);

        // محاكاة تعديل يُسقط docKind / category / shiftId ويمرر items فارغة
        await repo.saveTx(
          Tx(
            id: purId,
            accountId: supId,
            accountKind: AccountKind.supplier,
            type: OpType.credit,
            amount: 800,
            currency: 'YER',
            date: now,
            description: 'فاتورة مشتريات معدلة',
            createdAt: purSaved.createdAt,
            updatedAt: now,
          ),
          items: const [],
          deductStock: false,
        );
        final purAfter = (await repo.transactionById(purId))!;
        expect(purAfter.docKind, 'purchase');
        expect(purAfter.category, 'مشتريات');
        expect(purAfter.shiftId, purSaved.shiftId);
        expect(await repo.transactionItems(purId), hasLength(1));

        // 2) فاتورة بيع + مرتجع، ثم محاولة تعديل مبلغ المرتجع لتجاوز الفاتورة الأصلية
        final saleId = await repo.saveTx(
          Tx(
            accountId: custId,
            accountKind: AccountKind.customer,
            type: OpType.debit,
            amount: 1200,
            currency: 'YER',
            date: now,
            description: 'فاتورة بيع للمرتجع',
            createdAt: now,
            updatedAt: now,
          ),
          items: [
            InvoiceLine(
              itemId: itemId,
              name: 'صنف مشتريات',
              quantity: 2,
              unitPrice: 600,
              total: 1200,
            ),
          ],
          deductStock: true,
        );
        final saleTx = (await repo.transactionById(saleId))!;
        final retId = await repo.processSalesReturn(
          originalTx: saleTx,
          returnLines: [
            InvoiceLine(
              itemId: itemId,
              name: 'صنف مشتريات',
              quantity: 1,
              unitPrice: 600,
              total: 600,
            ),
          ],
          refundCash: false,
        );
        final retTx = (await repo.transactionById(retId))!;
        await expectLater(
          repo.saveTx(
            retTx.copyWith(amount: 1500),
            items: const [],
            deductStock: false,
          ),
          throwsStateError,
        );
      } finally {
        await disposeTestRepo(db, engine, tmp);
      }
    });

    testWidgets('TxForm يحفظ تعديل الفاتورة دون مسح البنود أو تكرار حركة المخزون ويمنع تغيير نوع الفاتورة', (tester) async {
      late Directory tmp;
      late Database db;
      late Repo repo;
      late SyncEngine engine;
      late ProviderContainer container;
      late int saleId;
      late int itemId;
      late Tx saleTx;

      await tester.runAsync(() async {
        (db, repo, engine, tmp) = await openTestRepo('tx_form_edit');
        final now = DateTime(2026, 12, 11, 13, 0);
        final custId = await repo.saveAccount(Account(
          name: 'عميل النموذج',
          kind: AccountKind.customer,
          currency: 'YER',
          notifyChannel: 'none',
          createdAt: now,
          updatedAt: now,
        ));
        itemId = await repo.saveItem(Item(
          name: 'صنف النموذج',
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
            description: 'فاتورة قبل التعديل',
            createdAt: now,
            updatedAt: now,
          ),
          items: [
            InvoiceLine(
              itemId: itemId,
              name: 'صنف النموذج',
              quantity: 2,
              unitPrice: 500,
              total: 1000,
            ),
          ],
          deductStock: true,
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

      final movesBefore = await tester.runAsync(
        () => db.query(
          'stock_moves',
          where: "item_id = ? AND kind != 'opening'",
          whereArgs: [itemId],
        ),
      );
      expect(movesBefore, hasLength(1));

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
        for (var i = 0; i < 6; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump(const Duration(milliseconds: 80));
        }

        // محاولة تغيير نوع الفاتورة إلى «له» يجب أن تُرفض عبر نافذة الخطأ البارزة
        await tester.tap(find.text('له'));
        await tester.pump(const Duration(milliseconds: 200));
        expect(
          find.text(
            'لا يمكن تغيير نوع الفاتورة أو المرتجع بعد الإنشاء للحفاظ على سلامة المخزون',
          ),
          findsOneWidget,
        );
        await tester.tap(find.text('حسناً، فهمت'));
        await tester.pump(const Duration(milliseconds: 200));

        // تعديل البيان فقط وحفظ العملية
        final descField = find.widgetWithText(TextFormField, 'البيان / الوصف');
        await tester.enterText(descField, 'فاتورة بعد التعديل');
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
          if (row?.description == 'فاتورة بعد التعديل') break;
        }

        final updated = await tester.runAsync(() => repo.transactionById(saleId));
        final linesAfter = await tester.runAsync(() => repo.transactionItems(saleId));
        final movesAfter = await tester.runAsync(
          () => db.query(
            'stock_moves',
            where: "item_id = ? AND kind != 'opening'",
            whereArgs: [itemId],
          ),
        );
        final itemAfter = await tester.runAsync(() => repo.item(itemId));

        expect(updated?.description, 'فاتورة بعد التعديل');
        expect(updated?.category, 'مبيعات');
        expect(updated?.shiftId, saleTx.shiftId);
        expect(linesAfter, hasLength(1));
        expect(movesAfter, hasLength(1)); // لا حركة عكس/خصم مكررة
        expect(itemAfter?.quantity, 8);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 5));
        container.dispose();
        await tester.runAsync(() => disposeTestRepo(db, engine, tmp));
      }
    });
  });
}
