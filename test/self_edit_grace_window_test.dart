import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexora_app/core/accounting.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/core/self_edit_policy.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  group('self_edit_policy pure unit tests', () {
    test('parseMemberSelfEditGraceMinutes defaults to 120 and clamps bounds', () {
      expect(kDefaultMemberSelfEditGraceMinutes, 120);
      expect(kMemberSelfEditGraceOptions, [0, 15, 30, 60, 120]);
      expect(parseMemberSelfEditGraceMinutes(null), 120);
      expect(parseMemberSelfEditGraceMinutes(''), 120);
      expect(parseMemberSelfEditGraceMinutes('invalid'), 120);
      expect(parseMemberSelfEditGraceMinutes('0'), 0);
      expect(parseMemberSelfEditGraceMinutes('-15'), 0);
      expect(parseMemberSelfEditGraceMinutes('30'), 30);
      expect(parseMemberSelfEditGraceMinutes('9999'), 1440);
    });

    test('formatSelfEditGraceLabel returns clear Arabic labels', () {
      expect(formatSelfEditGraceLabel(0), 'معطّل (المدير فقط)');
      expect(formatSelfEditGraceLabel(15), '15 دقيقة');
      expect(formatSelfEditGraceLabel(30), '30 دقيقة');
      expect(formatSelfEditGraceLabel(60), 'ساعة واحدة');
      expect(formatSelfEditGraceLabel(120), 'ساعتان');
    });

    test('evaluateMemberSelfEdit allows creator within 2h open shift', () {
      final created = DateTime(2026, 12, 29, 10, 0);
      final now = created.add(const Duration(minutes: 119));
      final res = evaluateMemberSelfEdit(
        graceMinutes: 120,
        createdByUserId: 7,
        currentUserId: 7,
        createdAt: created,
        isShiftClosed: false,
        now: now,
      );
      expect(res.allowed, isTrue);
      expect(res.reasonCode, 'ok');
      expect(res.remainingMinutes, 1);
    });

    test('evaluateMemberSelfEdit enforces all deny rules strictly', () {
      final created = DateTime(2026, 12, 29, 10, 0);
      final within = created.add(const Duration(minutes: 10));

      expect(
        evaluateMemberSelfEdit(
          graceMinutes: 120,
          createdByUserId: 7,
          currentUserId: 7,
          createdAt: created,
          isShiftClosed: false,
          deletedAt: created.toIso8601String(),
          now: within,
        ).reasonCode,
        'tx_deleted',
      );

      expect(
        evaluateMemberSelfEdit(
          graceMinutes: 0,
          createdByUserId: 7,
          currentUserId: 7,
          createdAt: created,
          isShiftClosed: false,
          now: within,
        ).reasonCode,
        'grace_disabled',
      );

      expect(
        evaluateMemberSelfEdit(
          graceMinutes: 120,
          createdByUserId: 7,
          currentUserId: 8,
          createdAt: created,
          isShiftClosed: false,
          now: within,
        ).reasonCode,
        'not_owner_of_tx',
      );

      expect(
        evaluateMemberSelfEdit(
          graceMinutes: 120,
          createdByUserId: 7,
          currentUserId: 7,
          createdAt: created,
          isShiftClosed: true,
          now: within,
        ).reasonCode,
        'shift_closed',
      );

      for (final kind in kSelfEditBlockedDocKinds) {
        expect(
          evaluateMemberSelfEdit(
            graceMinutes: 120,
            createdByUserId: 7,
            currentUserId: 7,
            createdAt: created,
            isShiftClosed: false,
            docKind: kind,
            now: within,
          ).reasonCode,
          'sensitive_doc_kind',
        );
      }

      expect(
        evaluateMemberSelfEdit(
          graceMinutes: 120,
          createdByUserId: 7,
          currentUserId: 7,
          createdAt: created,
          isShiftClosed: false,
          originalTxId: '100',
          now: within,
        ).reasonCode,
        'sensitive_doc_kind',
      );

      expect(
        evaluateMemberSelfEdit(
          graceMinutes: 120,
          createdByUserId: 7,
          currentUserId: 7,
          createdAt: created,
          isShiftClosed: false,
          now: created.add(const Duration(minutes: 121)),
        ).reasonCode,
        'grace_expired',
      );
    });
  });

  group('Repo self-edit grace window SQLite integration', () {
    late Directory tmp;
    late Database db;
    late Repo repo;
    late int cashierId;
    late int otherUserId;
    late int accountId;
    late int openShiftId;

    setUp(() async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      tmp = await Directory.systemTemp.createTemp('nexora_self_edit_');
      db = await databaseFactory.openDatabase(
        '${tmp.path}/test.db',
        options: OpenDatabaseOptions(
          onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON'),
        ),
      );
      await AppDatabase.createSchema(db);
      repo = Repo(databaseProvider: () async => db);
      await repo.initSyncInfra();

      final now = DateTime.now();
      final nowIso = now.toIso8601String();
      final permsJson = jsonEncode(const {
        'add_tx': true,
        'edit_tx': false,
        'delete_tx': false,
      });
      // إزالة المستخدم الافتراضي المزروع حتى نختبر مستخدمَين كاشير فقط ضمن سقف المقعد.
      await db.delete('users');
      cashierId = await db.insert('users', {
        'workspace_id': repo.requireWorkspaceId,
        'name': 'كاشير أ',
        'email': 'cashier.a@example.com',
        'role': 'cashier',
        'permissions': permsJson,
        'is_me': 1,
        'active': 1,
        'deleted_at': '',
        'created_at': nowIso,
        'updated_at': nowIso,
      });
      otherUserId = await db.insert('users', {
        'workspace_id': repo.requireWorkspaceId,
        'name': 'كاشير ب',
        'email': 'cashier.b@example.com',
        'role': 'cashier',
        'permissions': permsJson,
        'is_me': 0,
        'active': 1,
        'deleted_at': '',
        'created_at': nowIso,
        'updated_at': nowIso,
      });
      await repo.setCurrentUser(cashierId);

      accountId = await repo.saveAccount(
        Account(
          name: 'عميل تجريبي',
          kind: AccountKind.customer,
          createdAt: now,
          updatedAt: now,
        ),
      );

      openShiftId = await db.insert('work_shifts', {
        'workspace_id': repo.requireWorkspaceId,
        'device_id': 'dev_test',
        'user_id': cashierId,
        'user_name': 'كاشير أ',
        'opened_at': now.toIso8601String(),
        'status': 'open',
        'updated_at': now.toIso8601String(),
      });
    });

    tearDown(() async {
      await db.close();
      if (await tmp.exists()) {
        await tmp.delete(recursive: true);
      }
    });

    test('member can self-edit own tx within 2h without resetting created_at and logs activity', () async {
      final now = DateTime.now();
      final txId = await repo.saveTx(
        Tx(
          accountId: accountId,
          type: OpType.debit,
          amount: 5000,
          currency: 'YER',
          description: 'فاتورة بيع قبل التعديل',
          createdByUserId: cashierId,
          shiftId: openShiftId,
          date: now,
          createdAt: now,
          updatedAt: now,
        ),
      );

      final beforeRows = await db.query(
        'transactions',
        columns: const ['created_at', 'created_by_user_id'],
        where: 'id = ?',
        whereArgs: [txId],
      );
      final originalCreatedAt = '${beforeRows.first['created_at']}';

      // محاولة تمرير createdAt جديد ومستخدم مختلف عند التعديل الذاتي.
      final fakeNewTime = now.add(const Duration(minutes: 90));
      await repo.saveTx(
        Tx(
          id: txId,
          accountId: accountId,
          type: OpType.debit,
          amount: 6500,
          currency: 'YER',
          description: 'فاتورة بيع بعد التعديل الذاتي',
          createdByUserId: otherUserId,
          shiftId: openShiftId,
          date: now,
          createdAt: fakeNewTime,
          updatedAt: fakeNewTime,
        ),
      );

      final afterRows = await db.query(
        'transactions',
        where: 'id = ?',
        whereArgs: [txId],
      );
      expect((afterRows.first['amount'] as num).toDouble(), 6500);
      expect('${afterRows.first['created_at']}', originalCreatedAt);
      expect((afterRows.first['created_by_user_id'] as num).toInt(), cashierId);

      final logs = await db.query(
        'activity',
        where: "ref_type = 'tx' AND ref_id = ?",
        whereArgs: ['$txId'],
      );
      expect(
        logs.any((r) => '${r['text']}'.contains('تعديل ذاتي لعملية #$txId')),
        isTrue,
      );

      // الحذف يبقى محظورًا على العضو حتى ضمن المهلة.
      await expectLater(repo.deleteTx(txId), throwsA(isA<StateError>()));
    });

    test('member cannot self-edit after 121m, after shift close, when disabled, or other user tx', () async {
      final now = DateTime.now();
      final ownTxId = await repo.saveTx(
        Tx(
          accountId: accountId,
          type: OpType.debit,
          amount: 2000,
          currency: 'YER',
          description: 'عملية كاشير أ',
          createdByUserId: cashierId,
          shiftId: openShiftId,
          date: now,
          createdAt: now,
          updatedAt: now,
        ),
      );

      // 1) إيقاف المهلة من إعدادات المدير.
      await repo.setSetting(kMemberSelfEditGraceMinutesKey, '0');
      await expectLater(
        repo.saveTx(
          Tx(
            id: ownTxId,
            accountId: accountId,
            type: OpType.debit,
            amount: 2500,
            currency: 'YER',
            shiftId: openShiftId,
            date: now,
            createdAt: now,
            updatedAt: now,
          ),
        ),
        throwsA(isA<StateError>()),
      );

      // إعادة المهلة إلى ساعتين.
      await repo.setSetting(kMemberSelfEditGraceMinutesKey, '120');

      // 2) انتهاء المهلة (121 دقيقة).
      final expiredCreatedAt = now.subtract(const Duration(minutes: 121));
      await db.update(
        'transactions',
        {'created_at': expiredCreatedAt.toIso8601String()},
        where: 'id = ?',
        whereArgs: [ownTxId],
      );
      final expiredEval = await repo.evaluateSelfEditForTx(ownTxId, now: now);
      expect(expiredEval.allowed, isFalse);
      expect(expiredEval.reasonCode, 'grace_expired');
      await expectLater(
        repo.saveTx(
          Tx(
            id: ownTxId,
            accountId: accountId,
            type: OpType.debit,
            amount: 2500,
            currency: 'YER',
            shiftId: openShiftId,
            date: now,
            createdAt: expiredCreatedAt,
            updatedAt: now,
          ),
        ),
        throwsA(isA<StateError>()),
      );

      // 3) إقفال الوردية يمنع التعديل حتى لو الوقت ضمن المهلة.
      await db.update(
        'transactions',
        {'created_at': now.toIso8601String()},
        where: 'id = ?',
        whereArgs: [ownTxId],
      );
      await db.update(
        'work_shifts',
        {'status': 'closed', 'closed_at': now.toIso8601String()},
        where: 'id = ?',
        whereArgs: [openShiftId],
      );
      final closedEval = await repo.evaluateSelfEditForTx(ownTxId, now: now);
      expect(closedEval.allowed, isFalse);
      expect(closedEval.reasonCode, 'shift_closed');
      await expectLater(
        repo.saveTx(
          Tx(
            id: ownTxId,
            accountId: accountId,
            type: OpType.debit,
            amount: 2600,
            currency: 'YER',
            shiftId: openShiftId,
            date: now,
            createdAt: now,
            updatedAt: now,
          ),
        ),
        throwsA(isA<StateError>()),
      );

      // 4) عملية مستخدم آخر ممنوع تعديلها حتى ضمن وردية مفتوحة.
      await db.update(
        'work_shifts',
        {'status': 'open', 'closed_at': ''},
        where: 'id = ?',
        whereArgs: [openShiftId],
      );
      await db.update(
        'transactions',
        {'created_by_user_id': otherUserId},
        where: 'id = ?',
        whereArgs: [ownTxId],
      );
      final otherEval = await repo.evaluateSelfEditForTx(ownTxId, now: now);
      expect(otherEval.allowed, isFalse);
      expect(otherEval.reasonCode, 'not_owner_of_tx');
      await expectLater(
        repo.saveTx(
          Tx(
            id: ownTxId,
            accountId: accountId,
            type: OpType.debit,
            amount: 3000,
            currency: 'YER',
            shiftId: openShiftId,
            date: now,
            createdAt: now,
            updatedAt: now,
          ),
        ),
        throwsA(isA<StateError>()),
      );
    });
  });
}
