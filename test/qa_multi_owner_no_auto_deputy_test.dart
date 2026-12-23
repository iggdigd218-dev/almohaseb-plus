import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:nexora_app/core/cloud_config.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/l10n.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/core/sfx.dart';
import 'package:nexora_app/core/theme.dart';
import 'package:nexora_app/data/providers.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/sync/cloud_control_service.dart';
import 'package:nexora_app/data/sync/cloud_join.dart';
import 'package:nexora_app/data/sync/firebase_auth_service.dart';
import 'package:nexora_app/data/sync/sync_engine.dart';
import 'package:nexora_app/ui/group_management_screen.dart';
import 'package:nexora_app/ui/home_shell.dart';
import 'package:nexora_app/ui/settings_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  const ownerEmail = 'moneer.owner@example.com';
  const ownerUid = 'UID-OWNER-999';
  const wsId = 'WS-MULTI-OWN-68';
  const url = 'https://qa-multi-owner-68.europe-west1.firebasedatabase.app';

  setUpAll(() async {
    await initializeDateFormatting('ar');
    await initializeDateFormatting('en');
    Sfx.setMuted(true);
  });

  MockClient makeCloud(Map<String, Object?> store) => MockClient((req) async {
        final p = req.url.path;
        if (req.method == 'POST') {
          return http.Response.bytes(
            utf8.encode(
              '{"idToken":"TOK-999","refreshToken":"REF-999","expiresIn":"3600","localId":"$ownerUid"}',
            ),
            200,
          );
        }
        if (req.method == 'PUT') {
          store[p] = jsonDecode(utf8.decode(req.bodyBytes));
          return http.Response.bytes(req.bodyBytes, 200);
        }
        if (req.method == 'PATCH') {
          final incoming = jsonDecode(utf8.decode(req.bodyBytes));
          final current = store[p];
          if (incoming is Map && current is Map) {
            current.addAll(incoming);
          } else {
            store[p] = incoming;
          }
          return http.Response.bytes(utf8.encode(jsonEncode(store[p])), 200);
        }
        if (req.method == 'DELETE') {
          store.remove(p);
          return http.Response.bytes(utf8.encode('null'), 200);
        }
        final direct = store[p];
        if (direct != null) {
          return http.Response.bytes(
            utf8.encode(jsonEncode(direct)),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }
        final prefix = p.replaceAll('.json', '');
        final children = <String, Object?>{};
        for (final e in store.entries) {
          if (e.key.startsWith('$prefix/')) {
            final child = e.key
                .substring(prefix.length + 1)
                .replaceAll('.json', '');
            children[Uri.decodeComponent(child)] = e.value;
          }
        }
        if (children.isNotEmpty) {
          return http.Response.bytes(
            utf8.encode(jsonEncode(children)),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }
        return http.Response.bytes(utf8.encode('null'), 200);
      });

  Future<(Database, Repo, SyncEngine, Directory)> openHostRepo(
    String tag, {
    String deviceId = 'DEV-OWN-A',
    String workspaceMode = 'host',
    int isOwner = 1,
    String backendUrl = '',
  }) async {
    final tmp = await Directory.systemTemp.createTemp('nexora_mo68_$tag');
    final db = await databaseFactory.openDatabase(
      '${tmp.path}/test.db',
      options: OpenDatabaseOptions(
        onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON'),
      ),
    );
    await AppDatabase.createSchema(db);
    final repo = Repo(databaseProvider: () async => db);
    await repo.setSetting('sync.deviceId', deviceId);
    await repo.initSyncInfra();
    await repo.bindWorkspaceId(wsId);
    await db.update(
      'workspaces',
      {'owner_email': ownerEmail, 'owner_google_id': ownerUid},
      where: 'id = ?',
      whereArgs: [wsId],
    );
    await repo.setSetting('account.email', ownerEmail);
    await repo.setSetting('account.uid', ownerUid);
    await repo.setSetting('account.type', 'enterprise');
    await repo.setSetting('phone', '770000000');
    await repo.setSetting('cloudBackendUrl', backendUrl);
    await db.insert('google_auth', {
      'id': 1,
      'google_id': ownerUid,
      'email': ownerEmail,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    await repo.saveUser(AppUser(
      name: 'المدير العام',
      email: ownerEmail,
      role: UserRole.admin,
      permissions: defaultPerms(UserRole.admin),
      isMe: true,
      createdAt: DateTime.now(),
      updatedAt: DateTime.now(),
    ));
    await db.insert(
      'sync_meta',
      {'key': 'workspaceMode', 'value': workspaceMode},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await repo.setSetting('workspaceMode', workspaceMode);
    await db.update(
      'devices',
      {'is_owner': isOwner, 'is_paired': 1},
      where: 'id = ?',
      whereArgs: [deviceId],
    );
    final engine = SyncEngine(repo: repo, dbProvider: () async => db);
    return (db, repo, engine, tmp);
  }

  Future<void> pumpCycles(WidgetTester tester, {int cycles = 4}) async {
    for (var i = 0; i < cycles; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 60)),
      );
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  group('Multi-owner access & no auto-deputy regression suite', () {
    testWidgets(
      '1. المالك يفتح «إدارة الأجهزة» من الدرج بدون ظهور خطأ التقييد بالوكيل رغم أن canManageGroup=true',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        debugDefaultBackendUrlOverride = '';
        FirebaseAuthRest.primeAccountInMemory(const FirebaseAccount(
          uid: ownerUid,
          email: ownerEmail,
          displayName: 'المدير العام',
          idToken: 'TOK-999',
        ));
        late Database db;
        late Repo repo;
        late SyncEngine engine;
        late Directory tmp;
        late ProviderContainer container;
        await tester.runAsync(() async {
          (db, repo, engine, tmp) = await openHostRepo('drawer_group');
          container = ProviderContainer(overrides: [
            repoProvider.overrideWithValue(repo),
            syncEngineProvider.overrideWithValue(engine),
            canManageGroupProvider.overrideWith((ref) async => true),
            isOwnerProvider.overrideWith((ref) async => true),
            googleLinkedProvider.overrideWith((ref) async => true),
            workspaceModeProvider.overrideWith((ref) async => 'host'),
          ]);
          await Future.wait([
            container.read(settingsProvider.future),
            container.read(summaryProvider.future),
            container.read(accountsProvider.future),
            container.read(allAccountsProvider.future),
            container.read(currenciesProvider.future),
            container.read(currentUserProvider.future),
            container.read(usersProvider.future),
            container.read(devicesProvider.future),
            container.read(isOwnerProvider.future),
            container.read(coOwnerDeviceIdsProvider.future),
            container.read(ownerDisplayNameProvider.future),
            container.read(canManageGroupProvider.future),
            container.read(googleLinkedProvider.future),
            container.read(workspaceModeProvider.future),
          ]);
          expect(await repo.canManageGroup(), isTrue);
          expect(await repo.isWorkspaceOwner(), isTrue);
        });

        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(800, 1400);
        try {
          await tester.pumpWidget(UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: AppTheme.light(),
              locale: const Locale('ar'),
              supportedLocales: const [Locale('ar')],
              localizationsDelegates: const [
                AppLocalizations.delegate,
                GlobalMaterialLocalizations.delegate,
                GlobalWidgetsLocalizations.delegate,
                GlobalCupertinoLocalizations.delegate,
              ],
              home: const HomeShell(),
            ),
          ));
          await pumpCycles(tester);

          // في PR-C: «إدارة الأجهزة» في قائمة النظام اليسرى (⋮) وليس الدرج الأيمن.
          await tester.tap(find.byKey(const ValueKey('home_more_menu_btn')));
          await pumpCycles(tester);

          final groupItem = find.descendant(
            of: find.byType(PopupMenuItem<String>),
            matching: find.text('إدارة الأجهزة'),
          );
          expect(groupItem, findsOneWidget);
          await tester.tap(groupItem);
          await pumpCycles(tester, cycles: 5);

          expect(
            find.text('إدارة الأجهزة والمجموعة متاحة لمالك المنشأة فقط'),
            findsNothing,
          );
          expect(find.byType(GroupManagementScreen), findsOneWidget);
        } finally {
          CloudControlService.instance.stop();
          engine.stop();
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 120)),
          );
          await tester.pump(const Duration(seconds: 15));
          container.dispose();
          await tester.pump();
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
          await tester.runAsync(() async {
            await db.close();
            await tmp.delete(recursive: true);
          });
          debugDefaultBackendUrlOverride = null;
        }
      },
    );

    testWidgets(
      '2. الإعدادات تخفي مسارات «إدارة الأجهزة والموظفين والصلاحيات» و«تفعيل المزامنة وربط أجهزة أخرى»',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        for (final mode in ['standalone', 'host']) {
          debugDefaultBackendUrlOverride = '';
          late Database db;
          late Repo repo;
          late SyncEngine engine;
          late Directory tmp;
          late ProviderContainer container;
          await tester.runAsync(() async {
            (db, repo, engine, tmp) = await openHostRepo(
              'settings_$mode',
              workspaceMode: mode,
            );
            await repo.setSetting('cloudWorkspaceProvisioned', '1');
            container = ProviderContainer(overrides: [
              repoProvider.overrideWithValue(repo),
              syncEngineProvider.overrideWithValue(engine),
            ]);
            await container.read(settingsProvider.future);
            await container.read(isOwnerProvider.future);
            await container.read(workspaceModeProvider.future);
            await container.read(currentUserProvider.future);
          });

          tester.view.devicePixelRatio = 1;
          tester.view.physicalSize = const Size(800, 1400);
          try {
            await tester.pumpWidget(UncontrolledProviderScope(
              container: container,
              child: MaterialApp(
                theme: AppTheme.light(),
                locale: const Locale('ar'),
                supportedLocales: const [Locale('ar')],
                localizationsDelegates: const [
                  AppLocalizations.delegate,
                  GlobalMaterialLocalizations.delegate,
                  GlobalWidgetsLocalizations.delegate,
                  GlobalCupertinoLocalizations.delegate,
                ],
                home: const Scaffold(body: SettingsScreen()),
              ),
            ));
            await pumpCycles(tester);

            await tester.tap(find.text('النظام والمزامنة'));
            await pumpCycles(tester);

            expect(
              find.text('إدارة الأجهزة والموظفين والصلاحيات'),
              findsNothing,
            );
            expect(
              find.text('تفعيل المزامنة وربط أجهزة أخرى'),
              findsNothing,
            );
            if (mode == 'host') {
              expect(find.text('طلبات خروج الموظفين'), findsOneWidget);
            }
          } finally {
            CloudControlService.instance.stop();
            engine.stop();
            await tester.pumpWidget(const SizedBox.shrink());
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 80)),
            );
            await tester.pump(const Duration(seconds: 15));
            container.dispose();
            await tester.pump();
            tester.view.resetPhysicalSize();
            tester.view.resetDevicePixelRatio();
            await tester.runAsync(() async {
              await db.close();
              await tmp.delete(recursive: true);
            });
            debugDefaultBackendUrlOverride = null;
          }
        }
      },
    );

    testWidgets(
      '3. شاشة إدارة الأجهزة تعرض «المالك 👑» ولا تعرض «الوكيل 🛡️» لجهاز المالك أو الأجهزة الشريكة',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        debugDefaultBackendUrlOverride = '';
        late Database db;
        late Repo repo;
        late SyncEngine engine;
        late Directory tmp;
        late ProviderContainer container;
        await tester.runAsync(() async {
          (db, repo, engine, tmp) = await openHostRepo('group_coowners');
          final now = DateTime.now().toIso8601String();
          await db.insert('devices', {
            'id': 'DEV-OWN-B',
            'workspace_id': wsId,
            'name': 'هاتف المدير الثاني',
            'platform': 'android',
            'is_paired': 1,
            'is_owner': 0,
            'revoked_at': '',
            'expelled_at': '',
            'created_at': now,
            'updated_at': now,
          });
          await db.insert('devices', {
            'id': 'DEV-MEM-C',
            'workspace_id': wsId,
            'name': 'جهاز الكاشير',
            'platform': 'android',
            'is_paired': 1,
            'is_owner': 0,
            'revoked_at': '',
            'expelled_at': '',
            'created_at': now,
            'updated_at': now,
          });
          await db.insert(
            'sync_meta',
            {'key': 'coOwnerDeviceIds', 'value': 'DEV-OWN-B'},
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
          container = ProviderContainer(overrides: [
            repoProvider.overrideWithValue(repo),
            syncEngineProvider.overrideWithValue(engine),
            isOwnerProvider.overrideWith((ref) async => true),
            workspaceModeProvider.overrideWith((ref) async => 'host'),
          ]);
          await Future.wait([
            container.read(devicesProvider.future),
            container.read(usersProvider.future),
            container.read(isOwnerProvider.future),
            container.read(coOwnerDeviceIdsProvider.future),
            container.read(ownerDisplayNameProvider.future),
            container.read(workspaceModeProvider.future),
          ]);
        });

        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(800, 1400);
        try {
          await tester.pumpWidget(UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: AppTheme.light(),
              locale: const Locale('ar'),
              supportedLocales: const [Locale('ar')],
              localizationsDelegates: const [
                AppLocalizations.delegate,
                GlobalMaterialLocalizations.delegate,
                GlobalWidgetsLocalizations.delegate,
                GlobalCupertinoLocalizations.delegate,
              ],
              home: const GroupManagementScreen(),
            ),
          ));
          await pumpCycles(tester);

          expect(find.text('المالك 👑'), findsOneWidget);
          expect(find.text('الوكيل 🛡️'), findsNothing);
          expect(find.text('أجهزة المدير المرتبطة (1)'), findsOneWidget);
          expect(find.text('أجهزة الأعضاء المرتبطة (1)'), findsOneWidget);
        } finally {
          CloudControlService.instance.stop();
          engine.stop();
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 80)),
          );
          await tester.pump(const Duration(seconds: 15));
          container.dispose();
          await tester.pump();
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
          await tester.runAsync(() async {
            await db.close();
            await tmp.delete(recursive: true);
          });
          debugDefaultBackendUrlOverride = null;
        }
      },
    );

    test(
      '4. تعدد أجهزة المالك: منع التخفيض التلقائي أو اليدوي إلى وكيل، والتعافي الذاتي للمالك المتضرر',
      () async {
        SharedPreferences.setMockInitialValues({});
        debugDefaultBackendUrlOverride = url;
        FirebaseAuthRest.primeAccountInMemory(const FirebaseAccount(
          uid: ownerUid,
          email: ownerEmail,
          displayName: 'المدير العام',
          idToken: 'TOK-999',
        ));
        final store = <String, Object?>{};
        final client = makeCloud(store);

        final (dbA, repoA, engineA, tmpA) = await openHostRepo(
          'multi_a',
          deviceId: 'DEV-OWN-A',
          backendUrl: url,
        );
        final (dbB, repoB, engineB, tmpB) = await openHostRepo(
          'multi_b',
          deviceId: 'DEV-OWN-B',
          workspaceMode: 'member',
          isOwner: 0,
          backendUrl: url,
        );
        try {
          // محاكاة جهاز مالك متضرر من إصدار 3.98.67 (mode=member, role=agent, demotedToAgentBy)
          await dbB.insert(
            'sync_meta',
            {'key': 'demotedToAgentBy', 'value': 'DEV-OWN-A'},
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
          await dbB.update(
            'users',
            {'role': 'agent'},
            where: 'is_me = 1',
          );

          // التعافي الذاتي عند بدء التشغيل (initSyncInfra)
          await repoB.initSyncInfra();
          expect(await repoB.isWorkspaceOwner(), isTrue);
          expect(await repoB.workspaceMode(), 'host');
          final demoteLeft = await dbB.query(
            'sync_meta',
            where: "key = 'demotedToAgentBy'",
          );
          expect(demoteLeft, isEmpty);
          final healedUser = await repoB.currentUser();
          expect(healedUser?.role, UserRole.admin);

          // مصالحة السحابة على الجهازين تحفظ الجهاز الآخر في coOwnerDeviceIds ولا تخفض أحداً إلى agent
          store['/workspaces/${Uri.encodeComponent(wsId)}/roster.json'] = {
            'DEV-OWN-A': {
              'device_id': 'DEV-OWN-A',
              'name': 'هاتف المدير 1',
              'is_owner': 1,
              'role': 'owner',
              'owner_email': ownerEmail,
              'owner_uid': ownerUid,
            },
            'DEV-OWN-B': {
              'device_id': 'DEV-OWN-B',
              'name': 'هاتف المدير 2',
              'is_owner': 1,
              'role': 'owner',
              'owner_email': ownerEmail,
              'owner_uid': ownerUid,
            },
          };

          await http.runWithClient(() async {
            await CloudJoin.reconcileRosterWithLocal(
              repoA,
              backendUrl: url,
              workspaceId: wsId,
            );
            expect(await repoA.coOwnerDeviceIds(), contains('DEV-OWN-B'));

            // restoreManagerOwnership لا يخفض أي مستخدم إلى agent ولا يطلق email_takeover بخفض رتبة
            await repoA.restoreManagerOwnership(syncToCloud: true);
          }, () => client);

          final usersOnA = await dbA.query('users');
          for (final u in usersOnA) {
            expect(u['role'], isNot('agent'));
          }

          // promoteToDeputy و setDevicePermissions يرفضان وضع جهاز المالك أو الجهاز الشريك كوكيل
          await expectLater(
            repoA.promoteToDeputy('', deviceId: 'DEV-OWN-A'),
            throwsA(isA<StateError>()),
          );
          await expectLater(
            repoA.promoteToDeputy('', deviceId: 'DEV-OWN-B'),
            throwsA(isA<StateError>()),
          );
          await expectLater(
            repoA.promoteToDeputy(ownerEmail),
            throwsA(isA<StateError>()),
          );
          await expectLater(
            repoA.setDevicePermissions('DEV-OWN-B', UserRole.agent, const {'add_tx'}),
            throwsA(isA<StateError>()),
          );
        } finally {
          client.close();
          debugDefaultBackendUrlOverride = null;
          engineA.stop();
          engineB.stop();
          await dbA.close();
          await dbB.close();
          await tmpA.delete(recursive: true);
          await tmpB.delete(recursive: true);
        }
      },
    );
  });
}
