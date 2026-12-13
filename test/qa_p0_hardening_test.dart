import 'dart:convert';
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
import 'package:nexora_app/data/sync/apply_remote.dart';
import 'package:nexora_app/data/sync/cloud_control_service.dart';
import 'package:nexora_app/data/sync/conflict_resolver.dart';
import 'package:nexora_app/data/sync/operation.dart';
import 'package:nexora_app/data/sync/sync_engine.dart';
import 'package:nexora_app/ui/tx_form.dart';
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
    final tmp = await Directory.systemTemp.createTemp('nexora_p0_$tag');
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

  group('P0-1 — تشديد قواعد RTDB وتطابقها', () {
    test('كلا ملفي القواعد متطابقان ولا يتضمنان ثغرات hasChildren أو كتابة مفتوحة', () {
      final mainRaw = File('firebase/database.rules.json').readAsStringSync();
      final hardenedRaw =
          File('firebase/rules.license-hardened.json').readAsStringSync();
      final mainJson = jsonDecode(mainRaw) as Map<String, dynamic>;
      final hardenedJson = jsonDecode(hardenedRaw) as Map<String, dynamic>;

      expect(jsonEncode(mainJson), jsonEncode(hardenedJson));
      expect(mainRaw, isNot(contains('.hasChildren()')));

      final rules = mainJson['rules'] as Map<String, dynamic>;

      // subscription_requests/$ws مقيّد بالمالك/المشرف ولا يسمح باعتماد ذاتي
      final subReq = rules['subscription_requests'][r'$ws'] as Map;
      expect(subReq['.read'], contains('auth.token.admin'));
      expect(subReq['.read'], contains("'/meta/owner_uid'"));
      expect(subReq['.write'], contains("=== 'pending'"));

      // control_panel و alert_acks مقيدة
      final cp = rules['control_panel'] as Map;
      expect(cp['.read'], contains('auth.token.admin'));
      final ack = cp['alert_acks'][r'$deviceId'] as Map;
      expect(ack['.read'], contains('auth.uid'));
      expect(ack['.write'], contains('auth.uid'));

      // joinRequests تمنع رفع الطلب إلى approved من غير المالك/المشرف
      final wsNode = rules['workspaces'][r'$ws'] as Map;
      final joinReqWrite = (wsNode['joinRequests'][r'$reqId'] as Map)['.write'] as String;
      expect(joinReqWrite, contains("status').val() === 'pending'"));
      expect(joinReqWrite, isNot(contains("|| data.child('uid').val() === auth.uid ||")));

      // support_chats و password_reset_requests تشترط sender_uid ونافذة تهدئة 60 ثانية
      final sc = rules['support_chats'][r'$ws'] as Map;
      expect(sc['.read'], isNot(contains('hasChildren')));
      expect((sc['messages'][r'$msgId'] as Map)['.write'], contains('sender_uid'));
      expect((sc['messages'][r'$msgId'] as Map)['.write'], contains('last_recovery_at'));
      expect((sc['meta'] as Map)['.write'], contains('last_recovery_uid'));
      expect((sc['meta'] as Map)['.write'], contains('+ 60000'));

      // _registry: منع قراءة/كتابة الحاويات، وتقييد الأكواد بالصلاحية والنشاط
      final reg = rules['workspaces']['_registry'] as Map;
      expect((reg['device_index'] as Map)['.read'], contains('auth.token.admin'));
      expect((reg['device_index'] as Map)['.write'], contains('auth.token.admin'));
      expect((reg['emails_index'] as Map)['.read'], contains('auth.token.admin'));
      expect((reg['phones_index'] as Map)['.read'], contains('auth.token.admin'));
      expect((reg['password_reset_codes'][r'$code'] as Map)['.read'],
          contains('expires_at'));
      expect((wsNode['password_reset_code'] as Map)['.read'],
          contains('attempts'));
    });
  });

  group('P0-2 — إرجاع صنف محذوف/مؤرشف في processSalesReturn والمزامنة', () {
    test('يعيد الصنف المحذوف ليناً والمؤرشف إلى القوائم ويسجّل OpKind.restore', () async {
      final (db, repo, engine, tmp) = await openTestRepo('return_deleted_item');
      try {
        final now = DateTime(2026, 12, 12, 10, 0);
        final custId = await repo.saveAccount(Account(
          name: 'عميل مرتجع',
          kind: AccountKind.customer,
          currency: 'YER',
          notifyChannel: 'none',
          createdAt: now,
          updatedAt: now,
        ));
        final itemId = await repo.saveItem(Item(
          name: 'شاي عدني فاخر',
          sellPrice: 1200,
          quantity: 10,
          createdAt: now,
          updatedAt: now,
        ));

        final saleLine = InvoiceLine(
          itemId: itemId,
          name: 'شاي عدني فاخر',
          quantity: 2,
          unitPrice: 1200,
          total: 2400,
        );
        final saleId = await repo.saveTx(
          Tx(
            accountId: custId,
            accountKind: AccountKind.customer,
            type: OpType.debit,
            amount: 2400,
            currency: 'YER',
            date: now,
            description: 'فاتورة مبيعات',
            reference: 'INV-P0-RET',
            createdAt: now,
            updatedAt: now,
          ),
          items: [saleLine],
          deductStock: true,
        );
        final saleTx = (await repo.transactionById(saleId))!;

        // محاكاة أرشفة وحذف لين للصنف بعد البيع
        await db.update(
          'items',
          {
            'archived': 1,
            'is_deleted': 1,
            'is_active': 0,
            'deleted_at': '2026-12-12T10:30:00Z',
            'restore_op_id': 'del-op-1',
          },
          where: 'id = ?',
          whereArgs: [itemId],
        );
        expect(await repo.items(), isEmpty);

        // مسح سجل العمليات السابق للتحقق بدقة من عمليات الإرجاع الجديدة
        await db.delete('operations');

        await repo.processSalesReturn(
          originalTx: saleTx,
          returnLines: [
            InvoiceLine(
              itemId: itemId,
              name: 'شاي عدني فاخر',
              quantity: 1,
              unitPrice: 1200,
              total: 1200,
            ),
          ],
          refundCash: false,
        );

        final row = (await db.query(
          'items',
          where: 'id = ?',
          whereArgs: [itemId],
          limit: 1,
        ))
            .first;
        expect(row['deleted_at'], '');
        expect(row['restore_op_id'], '');
        expect(row['is_deleted'], 0);
        expect(row['is_active'], 1);
        expect(row['archived'], 0);
        expect((row['quantity'] as num).toDouble(), closeTo(9, 1e-6));

        final activeItems = await repo.items();
        expect(activeItems.map((e) => e.id), contains(itemId));

        final ops = await db.query('operations', orderBy: 'rowid ASC');
        final restoreOps = ops
            .where((o) =>
                o['entity_type'] == EntityKind.item.name &&
                o['entity_id'] == '$itemId' &&
                o['op_type'] == OpKind.restore.name)
            .toList();
        expect(restoreOps, hasLength(1));

        // التحقق أن ApplyRemoteOp يفك الأرشفة والحذف اللين عند استلام OpKind.restore عن بُعد
        final (db2, repo2, engine2, tmp2) =
            await openTestRepo('remote_restore_archived');
        try {
          await db2.insert('items', {
            'id': itemId,
            'name': 'شاي عدني فاخر',
            'sell_price': 1200,
            'quantity': 8,
            'archived': 1,
            'is_deleted': 1,
            'is_active': 0,
            'deleted_at': '2026-12-12T10:30:00Z',
            'workspace_id': 'default',
            'created_at': now.toIso8601String(),
            'updated_at': now.toIso8601String(),
          });
          expect(await repo2.items(), isEmpty);

          final payload = jsonDecode('${restoreOps.first['payload']}')
              as Map<String, Object?>;
          final remoteOp = SyncOperation(
            id: '${restoreOps.first['id']}',
            deviceId: 'remote-dev',
            workspaceId: 'default',
            userId: null,
            entityType: EntityKind.item,
            entityId: '$itemId',
            opType: OpKind.restore,
            version: 2,
            parentOpId: '',
            payload: payload,
            deviceTime: now.toIso8601String(),
            timestamp: now.toIso8601String(),
            serverTime: '${DateTime(2026, 12, 12, 11).millisecondsSinceEpoch}',
          );
          await db2.transaction((txn) async {
            await repo2.applyRemoteOperation(txn, remoteOp, ConflictResolver());
          });
          final row2 = (await db2.query(
            'items',
            where: 'id = ?',
            whereArgs: [itemId],
            limit: 1,
          ))
              .first;
          expect(row2['archived'], 0);
          expect(row2['is_deleted'], 0);
          expect(row2['is_active'], 1);
          expect(row2['deleted_at'], '');
          expect((await repo2.items()).map((e) => e.id), contains(itemId));
        } finally {
          await disposeTestRepo(db2, engine2, tmp2);
        }
      } finally {
        await disposeTestRepo(db, engine, tmp);
      }
    });
  });

  group('P0-3 — التحويل بين عملتين في TxForm و balanceOf / allBalances', () {
    test('balanceOf و allBalances يطبّقان تحويل العملتين المؤكد حتى عند rate == 1', () async {
      final (db, repo, engine, tmp) = await openTestRepo('dual_cur_bal');
      try {
        final now = DateTime(2026, 12, 12, 10, 0);
        await repo.saveCurrency(
          const CurrencyDef('YER', 'محلي', 'ر.ي', 0, 1),
          rate: 1,
        );
        await repo.saveCurrency(
          const CurrencyDef('USD', 'دولار', '\$', 2, 500),
          rate: 500,
        );

        final usdId = await repo.saveAccount(Account(
          name: 'صندوق دولار',
          kind: AccountKind.general,
          currency: 'USD',
          openingBalance: 100,
          notifyChannel: 'none',
          createdAt: now,
          updatedAt: now,
        ));
        final yerId = await repo.saveAccount(Account(
          name: 'صندوق محلي',
          kind: AccountKind.general,
          currency: 'YER',
          openingBalance: 1000,
          notifyChannel: 'none',
          createdAt: now,
          updatedAt: now,
        ));
        final eurId = await repo.saveAccount(Account(
          name: 'صندوق يورو',
          kind: AccountKind.general,
          currency: 'EUR',
          openingBalance: 50,
          notifyChannel: 'none',
          createdAt: now,
          updatedAt: now,
        ));

        // 1) تحويل USD -> YER بمعامل 500
        await repo.saveTx(Tx(
          type: OpType.transfer,
          amount: 10,
          currency: 'USD',
          fromId: usdId,
          toId: yerId,
          rate: 500,
          date: now,
          description: 'تحويل بسعر 500',
          createdAt: now,
          updatedAt: now,
        ));
        // 2) تحويل USD -> EUR بمعامل 1:1 مؤكد
        await repo.saveTx(Tx(
          type: OpType.transfer,
          amount: 5,
          currency: 'USD',
          fromId: usdId,
          toId: eurId,
          rate: 1,
          date: now,
          description: 'تحويل تكافؤ 1:1',
          createdAt: now,
          updatedAt: now,
        ));

        final usdAcc = (await repo.account(usdId))!;
        final yerAcc = (await repo.account(yerId))!;
        final eurAcc = (await repo.account(eurId))!;

        expect(await repo.balanceOf(usdAcc), closeTo(85, 1e-6));
        expect(await repo.balanceOf(yerAcc), closeTo(6000, 1e-6));
        expect(await repo.balanceOf(eurAcc), closeTo(55, 1e-6));

        final all = await repo.allBalances([usdAcc, yerAcc, eurAcc]);
        expect(all[usdId], closeTo(85, 1e-6));
        expect(all[yerId], closeTo(6000, 1e-6));
        expect(all[eurId], closeTo(55, 1e-6));
      } finally {
        await disposeTestRepo(db, engine, tmp);
      }
    });

    testWidgets('TxForm يحسب سعر الصرف تلقائياً عند اختيار التحويل ويطلب تأكيداً على 1:1 لعملتين مختلفتين', (tester) async {
      late Directory tmp;
      late Database db;
      late Repo repo;
      late SyncEngine engine;
      late ProviderContainer container;
      late int usdId;
      late int yerId;

      await tester.runAsync(() async {
        (db, repo, engine, tmp) = await openTestRepo('tx_form_fx');
        final now = DateTime(2026, 12, 12, 12, 0);
        await repo.saveCurrency(
          const CurrencyDef('YER', 'محلي', 'ر.ي', 0, 1),
          rate: 1,
        );
        await repo.saveCurrency(
          const CurrencyDef('USD', 'دولار', '\$', 2, 500),
          rate: 500,
        );
        usdId = await repo.saveAccount(Account(
          name: 'صندوق USD',
          kind: AccountKind.general,
          currency: 'USD',
          openingBalance: 100,
          notifyChannel: 'none',
          createdAt: now,
          updatedAt: now,
        ));
        yerId = await repo.saveAccount(Account(
          name: 'صندوق YER',
          kind: AccountKind.general,
          currency: 'YER',
          openingBalance: 0,
          notifyChannel: 'none',
          createdAt: now,
          updatedAt: now,
        ));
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
                            child: TxForm(
                              presetType: OpType.transfer,
                              presetAccountId: usdId,
                            ),
                          ),
                        );
                      },
                      child: const Text('فتح التحويل'),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.tap(find.text('فتح التحويل'));
        await tester.pump(const Duration(milliseconds: 300));
        for (var i = 0; i < 6; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump(const Duration(milliseconds: 80));
        }

        // التحويل من USD (500) إلى YER (1) يعبّئ معامل الصرف تلقائياً إلى 500
        final rateField = find.widgetWithText(TextFormField, 'الصرف');
        expect(rateField, findsOneWidget);
        final rateCtrl = tester.widget<TextFormField>(rateField).controller!;
        expect(rateCtrl.text, '500');

        // إدخال مبلغ وتغيير الصرف قسراً إلى 1 لعملتين مختلفتين يجب أن يظهر نافذة تأكيد
        await tester.enterText(
          find.widgetWithText(TextFormField, 'المبلغ *'),
          '10',
        );
        await tester.enterText(rateField, '1');
        await tester.pump();

        final saveBtn = find.text('حفظ العملية');
        await tester.ensureVisible(saveBtn);
        await tester.pump(const Duration(milliseconds: 100));
        await tester.tap(saveBtn);
        await tester.pump(const Duration(milliseconds: 250));

        expect(find.text('⚠️ تأكيد سعر التحويل (1:1)'), findsOneWidget);
        await tester.tap(find.text('متابعة بمعامل 1'));
        for (var i = 0; i < 20; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump(const Duration(milliseconds: 80));
          final yerBal = await tester.runAsync<double>(
            () async => repo.balanceOf((await repo.account(yerId))!),
          );
          if ((yerBal ?? 0) >= 10) break;
        }

        final usdFinal = await tester.runAsync<double>(
          () async => repo.balanceOf((await repo.account(usdId))!),
        );
        final yerFinal = await tester.runAsync<double>(
          () async => repo.balanceOf((await repo.account(yerId))!),
        );
        expect(usdFinal ?? 0, closeTo(90, 1e-6));
        expect(yerFinal ?? 0, closeTo(10, 1e-6));
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 3));
        container.dispose();
        await tester.runAsync(() => disposeTestRepo(db, engine, tmp));
      }
    });
  });
}
