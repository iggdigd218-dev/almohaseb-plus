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
import 'package:nexora_app/core/media_paths.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/core/sales_return_math.dart';
import 'package:nexora_app/core/sfx.dart';
import 'package:nexora_app/core/theme.dart';
import 'package:nexora_app/data/providers.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/sync/apply_remote.dart';
import 'package:nexora_app/data/sync/cloud_control_service.dart';
import 'package:nexora_app/data/sync/conflict_resolver.dart';
import 'package:nexora_app/data/sync/operation.dart';
import 'package:nexora_app/data/sync/sync_engine.dart';
import 'package:nexora_app/ui/account_detail.dart';
import 'package:nexora_app/ui/tx_share.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _FakePathProvider extends PathProviderPlatform
    with MockPlatformInterfaceMixin {
  _FakePathProvider(this.root);
  final String root;

  @override
  Future<String?> getApplicationDocumentsPath() async => root;

  @override
  Future<String?> getApplicationSupportPath() async => root;

  @override
  Future<String?> getTemporaryPath() async => root;
}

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
    final tmp = await Directory.systemTemp.createTemp('nexora_ret_prev_$tag');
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

  group('ملاحظة 1: احتساب المرتجع بصافي الفاتورة بعد الخصم وسقف الاسترداد', () {
    test('SalesReturnMath يوزع خصم الفاتورة نسبياً ويمنع تجاوز الصافي', () {
      const origLines = [
        InvoiceLine(
          itemId: 1,
          name: 'صنف أ',
          quantity: 1,
          unitPrice: 20000,
          total: 20000,
        ),
        InvoiceLine(
          itemId: 2,
          name: 'صنف ب',
          quantity: 1,
          unitPrice: 6500,
          total: 6500,
        ),
      ];
      // الإجمالي الخام 26,500، الخصم 1,500 => الصافي 25,000
      final ratio = SalesReturnMath.invoiceNetRatio(
        invoiceNetAmount: 25000,
        originalLines: origLines,
      );
      expect(ratio, closeTo(25000 / 26500, 1e-9));

      // إرجاع كامل الفاتورة حتى لو مُرر السعر الخام 26,500 => يرجع 25,000 بالضبط
      final fullComp = SalesReturnMath.resolve(
        invoiceNetAmount: 25000,
        prevReturnedAmount: 0,
        originalLines: origLines,
        requestedLines: origLines,
        decimals: 0,
        isReturningAllRemaining: true,
      );
      expect(fullComp.returnAmount, 25000);

      // إرجاع جزئي للبند الأول (20,000 خام => 18,868 صافي)
      final part1 = SalesReturnMath.resolve(
        invoiceNetAmount: 25000,
        prevReturnedAmount: 0,
        originalLines: origLines,
        requestedLines: [origLines.first],
        decimals: 0,
        isReturningAllRemaining: false,
      );
      expect(part1.returnAmount, 18868);

      // إرجاع البند الثاني المتبقي => 6,132 ليصبح المجموع 25,000 بدون فرق تقريب
      final part2 = SalesReturnMath.resolve(
        invoiceNetAmount: 25000,
        prevReturnedAmount: part1.returnAmount,
        originalLines: origLines,
        requestedLines: [origLines.last],
        decimals: 0,
        isReturningAllRemaining: true,
      );
      expect(part2.returnAmount, 6132);
      expect(part1.returnAmount + part2.returnAmount, 25000);
    });

    test('processSalesReturn يعتمد الصافي بعد الخصم ويمنع أي رصيد دائن وهمي أو تجاوز', () async {
      final (db, repo, engine, tmp) = await openTestRepo('discount_cap');
      try {
        final now = DateTime(2026, 12, 10, 10, 0);
        final custId = await repo.saveAccount(Account(
          name: 'عميل الخصم',
          kind: AccountKind.customer,
          currency: 'YER',
          notifyChannel: 'none',
          createdAt: now,
          updatedAt: now,
        ));
        final itemA = await repo.saveItem(Item(
          name: 'برجر دبل',
          sellPrice: 20000,
          quantity: 10,
          createdAt: now,
          updatedAt: now,
        ));
        final itemB = await repo.saveItem(Item(
          name: 'بطاطس كبيرة',
          sellPrice: 6500,
          quantity: 10,
          createdAt: now,
          updatedAt: now,
        ));

        // فاتورة آجلة: إجمالي البنود 26,500 والخصم 1,500 => الصافي 25,000
        final saleLines = [
          InvoiceLine(
            itemId: itemA,
            name: 'برجر دبل',
            quantity: 1,
            unitPrice: 20000,
            total: 20000,
          ),
          InvoiceLine(
            itemId: itemB,
            name: 'بطاطس كبيرة',
            quantity: 1,
            unitPrice: 6500,
            total: 6500,
          ),
        ];
        final saleId = await repo.saveTx(
          Tx(
            accountId: custId,
            accountKind: AccountKind.customer,
            type: OpType.debit,
            amount: 25000,
            currency: 'YER',
            date: now,
            description: 'فاتورة مبيعات آجلة',
            reference: 'INV-DISC-1',
            notes: 'قيمة الخصم: 1,500',
            createdAt: now,
            updatedAt: now,
          ),
          items: saleLines,
          deductStock: true,
        );
        final saleTx = (await repo.transactionById(saleId))!;
        expect(await repo.balanceOf((await repo.account(custId))!), 25000);

        // مرتجع جزئي للبند الأول (لو مُرر بالسعر الخام 20,000 يجب أن يُحتسب بصافي 18,868)
        final ret1Id = await repo.processSalesReturn(
          originalTx: saleTx,
          returnLines: [saleLines.first],
          refundCash: false,
        );
        final ret1Tx = (await repo.transactionById(ret1Id))!;
        expect(ret1Tx.amount, 18868);
        expect(await repo.balanceOf((await repo.account(custId))!), 6132);

        // مرتجع البند الثاني المتبقي => 6,132 فيعود رصيد العميل 0 بالضبط (لا 1,500 له)
        final ret2Id = await repo.processSalesReturn(
          originalTx: saleTx,
          returnLines: [saleLines.last],
          refundCash: false,
        );
        final ret2Tx = (await repo.transactionById(ret2Id))!;
        expect(ret2Tx.amount, 6132);
        expect(await repo.returnedAmountForInvoice(saleId), 25000);
        expect(await repo.balanceOf((await repo.account(custId))!), 0);

        // استعادة الكميات كاملة للمخزون
        expect((await repo.item(itemA))!.quantity, 10);
        expect((await repo.item(itemB))!.quantity, 10);

        // أي محاولة مرتجع تتجاوز قيمة الفاتورة الأصلية تُرفض
        final sale2Id = await repo.saveTx(
          Tx(
            accountId: custId,
            accountKind: AccountKind.customer,
            type: OpType.debit,
            amount: 1000,
            currency: 'YER',
            date: now,
            description: 'فاتورة ثانية',
            reference: 'INV-CAP-2',
            createdAt: now,
            updatedAt: now,
          ),
          items: [
            InvoiceLine(
              itemId: itemB,
              name: 'بطاطس كبيرة',
              quantity: 1,
              unitPrice: 1000,
              total: 1000,
            ),
          ],
        );
        final sale2Tx = (await repo.transactionById(sale2Id))!;
        await expectLater(
          repo.processSalesReturn(
            originalTx: sale2Tx,
            returnLines: [
              InvoiceLine(
                itemId: itemB,
                name: 'بطاطس كبيرة',
                quantity: 1,
                unitPrice: 1500,
                total: 1500,
              ),
            ],
            refundCash: false,
          ),
          throwsStateError,
        );
      } finally {
        await disposeTestRepo(db, engine, tmp);
      }
    });

    testWidgets('كشف حساب العميل يعرض صافي المبيعات والرصيد المتوازن بعد مرتجع فاتورة مخصومة', (tester) async {
      late Directory tmp;
      late Database db;
      late Repo repo;
      late SyncEngine engine;
      late ProviderContainer container;
      late int custId;

      await tester.runAsync(() async {
        (db, repo, engine, tmp) = await openTestRepo('stmt_widget');
        final now = DateTime(2026, 12, 10, 11, 0);
        custId = await repo.saveAccount(Account(
          name: 'عميل الكشف',
          kind: AccountKind.customer,
          currency: 'YER',
          notifyChannel: 'none',
          createdAt: now,
          updatedAt: now,
        ));
        final item1 = await repo.saveItem(Item(
          name: 'وجبة أولى',
          sellPrice: 20000,
          quantity: 10,
          createdAt: now,
          updatedAt: now,
        ));
        final item2 = await repo.saveItem(Item(
          name: 'وجبة ثانية',
          sellPrice: 6500,
          quantity: 10,
          createdAt: now,
          updatedAt: now,
        ));
        final saleLines = [
          InvoiceLine(itemId: item1, name: 'وجبة أولى', quantity: 1, unitPrice: 20000, total: 20000),
          InvoiceLine(itemId: item2, name: 'وجبة ثانية', quantity: 1, unitPrice: 6500, total: 6500),
        ];
        final saleId = await repo.saveTx(
          Tx(
            accountId: custId,
            accountKind: AccountKind.customer,
            type: OpType.debit,
            amount: 25000,
            currency: 'YER',
            date: now,
            description: 'فاتورة مبيعات آجلة',
            reference: 'INV-STMT-1',
            createdAt: now,
            updatedAt: now,
          ),
          items: saleLines,
          deductStock: true,
        );
        final saleTx = (await repo.transactionById(saleId))!;
        // مرتجع جزئي للبند الأول (18,868 صافي) => يتبقى 6,132 صافي مبيعات
        await repo.processSalesReturn(
          originalTx: saleTx,
          returnLines: [saleLines.first],
          refundCash: false,
        );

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
          container.read(workspaceModeProvider.future),
          container.read(isOwnerProvider.future),
          container.read(deviceRoleProvider.future),
          container.read(accountTxProvider(custId).future),
        ]);
      });

      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(430, 960);

      Future<void> pumpFrames([int count = 4]) async {
        for (var i = 0; i < count; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump(const Duration(milliseconds: 80));
        }
      }

      try {
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: AppTheme.light(),
              locale: const Locale('ar'),
              supportedLocales: const [Locale('ar')],
              localizationsDelegates: GlobalMaterialLocalizations.delegates,
              home: AccountDetailScreen(accountId: custId),
            ),
          ),
        );
        await pumpFrames(6);

        expect(find.text('صافي المبيعات'), findsOneWidget);
        expect(find.text('6,132'), findsWidgets);
        expect(find.text('25,000'), findsWidgets);
        expect(find.text('18,868'), findsWidgets);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 10));
        container.dispose();
        await tester.runAsync(() => disposeTestRepo(db, engine, tmp));
      }
    });
  });

  group('ملاحظة 2: معاينة صورة الإيصال للقراءة فقط واستثناؤها من إشعارات التعديل', () {
    testWidgets('فتح معاينة الإيصال لا يعدّل السجل ولا يولّد عملية مزامنة، وزر إعادة التوليد مستقل', (tester) async {
      final origPathProvider = PathProviderPlatform.instance;
      late Directory tmp;
      late Database db;
      late Repo repo;
      late SyncEngine engine;
      late ProviderContainer container;
      late Tx savedTx;
      late Account cust;

      await tester.runAsync(() async {
        (db, repo, engine, tmp) = await openTestRepo('receipt_readonly');
        PathProviderPlatform.instance = _FakePathProvider(tmp.path);
        MediaPaths.docsDirForTesting = tmp.path;

        final now = DateTime(2026, 12, 10, 12, 0);
        final custId = await repo.saveAccount(Account(
          name: 'عميل المعاينة',
          kind: AccountKind.customer,
          currency: 'YER',
          notifyChannel: 'none',
          createdAt: now,
          updatedAt: now,
        ));
        cust = (await repo.account(custId))!;
        final txId = await repo.saveTx(
          Tx(
            accountId: custId,
            accountKind: AccountKind.customer,
            type: OpType.debit,
            amount: 5000,
            currency: 'YER',
            date: now,
            description: 'فاتورة اختبار المعاينة',
            reference: 'INV-PREV-1',
            createdAt: now,
            updatedAt: now,
          ),
          items: const [
            InvoiceLine(name: 'صنف معاينة', quantity: 1, unitPrice: 5000, total: 5000),
          ],
        );
        savedTx = (await repo.transactionById(txId))!;
        container = ProviderContainer(
          overrides: [
            repoProvider.overrideWithValue(repo),
            syncEngineProvider.overrideWithValue(engine),
          ],
        );
        await container.read(currentUserProvider.future);
      });

      final beforeRows = await tester.runAsync(
        () => db.query('transactions', where: 'id = ?', whereArgs: [savedTx.id]),
      );
      final beforeOps = await tester.runAsync(
        () => db.query(
          'operations',
          where: "entity_type = 'tx' AND entity_id = ?",
          whereArgs: ['${savedTx.id}'],
        ),
      );
      expect(beforeOps, hasLength(1)); // create فقط

      late BuildContext hostContext;
      late WidgetRef hostRef;

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: AppTheme.light(),
            locale: const Locale('ar'),
            supportedLocales: const [Locale('ar')],
            localizationsDelegates: GlobalMaterialLocalizations.delegates,
            home: Consumer(
              builder: (context, ref, _) {
                hostContext = context;
                hostRef = ref;
                return const Scaffold(body: SizedBox.shrink());
              },
            ),
          ),
        ),
      );
      await tester.pump();

      try {
        // 1. فتح معاينة الإيصال (وضع القراءة فقط)
        showReceiptPreview(hostContext, hostRef, tx: savedTx, account: cust);
        for (var i = 0;
            i < 40 && find.text('إيصال العملية').evaluate().isEmpty;
            i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump(const Duration(milliseconds: 60));
        }
        await tester.pump(const Duration(milliseconds: 250));

        expect(find.text('إيصال العملية'), findsOneWidget);
        expect(find.text('إعادة التوليد'), findsOneWidget);
        expect(find.text('مشاركة السند'), findsOneWidget);

        // التأكد من عدم حدوث أي تعديل على سجل العملية أو جدول المزامنة عند المعاينة
        final afterPreviewRows = await tester.runAsync(
          () => db.query('transactions', where: 'id = ?', whereArgs: [savedTx.id]),
        );
        final afterPreviewOps = await tester.runAsync(
          () => db.query(
            'operations',
            where: "entity_type = 'tx' AND entity_id = ?",
            whereArgs: ['${savedTx.id}'],
          ),
        );
        expect(afterPreviewRows!.first['updated_at'], beforeRows!.first['updated_at']);
        expect(afterPreviewRows.first['image'], beforeRows.first['image']);
        expect(afterPreviewOps, hasLength(1)); // لا يوجد أي OpKind.update

        // 2. الضغط الصريح على زر «إعادة التوليد» داخل شاشة المعاينة
        await tester.tap(find.text('إعادة التوليد'));
        await tester.pump();
        List<Map<String, Object?>> afterRegenOps = const [];
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump(const Duration(milliseconds: 60));
          afterRegenOps = (await tester.runAsync(
            () => db.query(
              'operations',
              where: "entity_type = 'tx' AND entity_id = ?",
              whereArgs: ['${savedTx.id}'],
              orderBy: 'version ASC',
            ),
          ))!;
          if (afterRegenOps.length >= 2) break;
        }

        expect(afterRegenOps, hasLength(2));
        expect(afterRegenOps.last['op_type'], 'update');
        expect('${afterRegenOps.last['payload']}', contains('__receipt_image_only'));
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 5));
        MediaPaths.docsDirForTesting = null;
        PathProviderPlatform.instance = origPathProvider;
        container.dispose();
        await tester.runAsync(() => disposeTestRepo(db, engine, tmp));
      }
    });

    test('ApplyRemoteOp يستثني تحديث صورة الإيصال من إشعار «تعديل عملية» ويرسله عند تعديل المبلغ فقط', () async {
      final (db, repo, engine, tmp) = await openTestRepo('remote_notif_filter');
      try {
        await repo.initSyncInfra();
        repo.debugSetWorkspaceId('WS-NOTIF');
        final now = DateTime.now();

        // حساب وعملية قائمة
        await db.insert('accounts', {
          'id': 10,
          'workspace_id': 'WS-NOTIF',
          'name': 'عميل اختبار',
          'kind': 'customer',
          'currency': 'YER',
          'opening_balance': 0,
          'created_at': now.toIso8601String(),
          'updated_at': now.toIso8601String(),
        });
        await db.insert('transactions', {
          'id': 100,
          'workspace_id': 'WS-NOTIF',
          'account_id': 10,
          'account_kind': 'customer',
          'type': 'debit',
          'amount': 25000,
          'currency': 'YER',
          'description': 'فاتورة مبيعات',
          'reference': 'INV-100',
          'notes': '',
          'category': '',
          'image': '',
          'status': 'done',
          'sync_state': 'synced',
          'date': now.toIso8601String(),
          'created_at': now.toIso8601String(),
          'updated_at': now.toIso8601String(),
        });

        // 1) تحديث صورة الإيصال فقط مع وسم __receipt_image_only => صفر إشعارات تعديل
        final imgOpTagged = SyncOperation(
          id: 'op-img-1',
          deviceId: 'DEVICE-MEMBER-1',
          workspaceId: 'WS-NOTIF',
          userId: null,
          version: 2,
          parentOpId: '',
          timestamp: now.toIso8601String(),
          entityType: EntityKind.tx,
          entityId: '100',
          opType: OpKind.update,
          payload: {
            'id': 100,
            'workspace_id': 'WS-NOTIF',
            'account_id': 10,
            'account_kind': 'customer',
            'type': 'debit',
            'amount': 25000,
            'currency': 'YER',
            'description': 'فاتورة مبيعات',
            'reference': 'INV-100',
            'notes': '',
            'category': '',
            'image': 'receipts/r100.png',
            'status': 'done',
            'updated_at': now.add(const Duration(seconds: 2)).toIso8601String(),
            '__receipt_image_only': true,
          },
          deviceTime: now.toIso8601String(),
        );
        await db.transaction(
          (txn) => repo.applyRemoteOperation(txn, imgOpTagged, ConflictResolver()),
        );
        expect(await db.query('notifications'), isEmpty);

        // 2) تحديث صورة الإيصال فقط حتى بدون وسم (توافق خلفي مع الإصدارات السابقة) => صفر إشعارات
        final imgOpUntagged = SyncOperation(
          id: 'op-img-2',
          deviceId: 'DEVICE-MEMBER-1',
          workspaceId: 'WS-NOTIF',
          userId: null,
          version: 3,
          parentOpId: '',
          timestamp: now.toIso8601String(),
          entityType: EntityKind.tx,
          entityId: '100',
          opType: OpKind.update,
          payload: {
            'id': 100,
            'workspace_id': 'WS-NOTIF',
            'account_id': 10,
            'account_kind': 'customer',
            'type': 'debit',
            'amount': 25000,
            'currency': 'YER',
            'description': 'فاتورة مبيعات',
            'reference': 'INV-100',
            'notes': '',
            'category': '',
            'image': 'receipts/r100_v2.png',
            'status': 'done',
            'updated_at': now.add(const Duration(seconds: 4)).toIso8601String(),
          },
          deviceTime: now.toIso8601String(),
        );
        await db.transaction(
          (txn) => repo.applyRemoteOperation(txn, imgOpUntagged, ConflictResolver()),
        );
        expect(await db.query('notifications'), isEmpty);

        // 3) تعديل فعلي في المبلغ (25,000 -> 24,000) => يُرسل إشعار «تعديل عملية» للمدير
        final realEditOp = SyncOperation(
          id: 'op-edit-real',
          deviceId: 'DEVICE-MEMBER-1',
          workspaceId: 'WS-NOTIF',
          userId: null,
          version: 4,
          parentOpId: '',
          timestamp: now.toIso8601String(),
          entityType: EntityKind.tx,
          entityId: '100',
          opType: OpKind.update,
          payload: {
            'id': 100,
            'workspace_id': 'WS-NOTIF',
            'account_id': 10,
            'account_kind': 'customer',
            'type': 'debit',
            'amount': 24000,
            'currency': 'YER',
            'description': 'فاتورة مبيعات',
            'reference': 'INV-100',
            'notes': '',
            'category': '',
            'image': 'receipts/r100_v2.png',
            'status': 'done',
            'updated_at': now.add(const Duration(seconds: 6)).toIso8601String(),
          },
          deviceTime: now.toIso8601String(),
        );
        await db.transaction(
          (txn) => repo.applyRemoteOperation(txn, realEditOp, ConflictResolver()),
        );
        final notifs = await db.query('notifications');
        expect(notifs, hasLength(1));
        expect('${notifs.first['title']}', contains('✏️ تعديل عملية'));
      } finally {
        await disposeTestRepo(db, engine, tmp);
      }
    });
  });
}
