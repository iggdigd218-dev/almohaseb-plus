// اختبارات شاملة لتطويرات نقطة البيع وقالب المطاعم والكافيهات (v3.98.80).
//
// يغطي:
//  1) تصنيف النشاط التجاري (isRestaurantBusinessActivity) وعزل الأنشطة التجارية العادية.
//  2) تلوين الشطرنج متعدد الألوان في RestaurantPosItemsGrid (عدم تجاور لونين أفقيّاً/عمودياً).
//  3) عزل أيقونات المطاعم والمشروبات في IconCatalog (restaurantOnly).
//  4) السماح التلقائي بالبيع عند نفاد المخزون في نشاط المطاعم فقط مع بقاء الحظر للأنشطة التجارية.
//  5) واجهة نقطة البيع التجارية: خلفية بيضاء #FFFFFF، الشريط العلوي غير المكرر،
//     الوضع الافتراضي «عدم عرض الأصناف» + فتح السلة الحية مباشرة، والوضع المضغوط لسطح المكتب.
//  6) واجهة نقطة البيع للمطاعم: شريط الأقسام المدمج، الشبكة المربّعة 1:1 بدون صور أو شارات كمية،
//     وشريط سطح المكتب المقتصر على أيقونة القائمة الجانبية.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexora_app/core/accounting.dart';
import 'package:nexora_app/core/business_activity.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/icon_catalog.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/core/rbac.dart';
import 'package:nexora_app/core/sfx.dart';
import 'package:nexora_app/core/theme.dart';
import 'package:nexora_app/data/pos_cart.dart';
import 'package:nexora_app/data/providers.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/sync/subscription_guard.dart';
import 'package:nexora_app/ui/pos_gate.dart';
import 'package:nexora_app/ui/pos_items_grid.dart';
import 'package:nexora_app/ui/pos_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _TestPosRepo extends Repo {
  _TestPosRepo({
    required super.databaseProvider,
    Map<String, String> settingsMap = const <String, String>{},
  }) : _settingsMap = settingsMap;

  final Map<String, String> _settingsMap;

  @override
  Future<EffectivePermissions> effectivePermissions() async {
    return EffectivePermissions.full('admin@test.local');
  }

  @override
  Future<Map<String, String>> settings() async => _settingsMap;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory tmp;
  late Database db;
  late Repo repo;

  setUpAll(() async {
    Sfx.setMuted(true);
    await (FontLoader('AppNaskh')
          ..addFont(rootBundle.load('assets/fonts/NotoNaskhArabic-Regular.ttf'))
          ..addFont(rootBundle.load('assets/fonts/NotoNaskhArabic-Bold.ttf')))
        .load();
    tmp = await Directory.systemTemp.createTemp('nexora_pos_rest_test_');
    db = await databaseFactory.openDatabase(
      '${tmp.path}/test.db',
      options: OpenDatabaseOptions(
        onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON'),
      ),
    );
    await AppDatabase.createSchema(db);
    await AppDatabase.migrateToV23(db);
    await AppDatabase.migrateToV24(db);
    await AppDatabase.migrateToV25(db);
    await AppDatabase.migrateToV26(db);
    repo = Repo(databaseProvider: () async => db);
    await repo.initSyncInfra();
  });

  tearDownAll(() async {
    try {
      await db.close();
    } catch (_) {}
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  group('تصنيف النشاط التجاري وتوزيع الشطرنج والكتالوج', () {
    test('ACT-01 تمييز أنشطة المطاعم والكافيهات وعزل الأنشطة التجارية العادية', () {
      for (final raw in const <String>[
        'مطعم',
        'مطعم ومشويات',
        'كافيه ومشروبات',
        'مقهى',
        'مأكولات سريعة',
        'حلويات ومخبز',
        'كافتيريا',
        'Restaurant & Cafe',
        'Coffee Shop',
      ]) {
        expect(
          isRestaurantBusinessActivity(raw),
          isTrue,
          reason: 'يجب تفعيل قالب المطاعم للنشاط: $raw',
        );
      }

      for (final raw in const <String>[
        '',
        '   ',
        'بقالة',
        'سوبر ماركت',
        'ملابس وأحذية',
        'هواتف وإلكترونيات',
        'صيدلية',
        'قطع غيار سيارات',
        'مواد بناء',
      ]) {
        expect(
          isRestaurantBusinessActivity(raw),
          isFalse,
          reason: 'يجب الحفاظ على الواجهة التجارية للنشاط: "$raw"',
        );
      }
    });

    test('CHK-01 شطرنج ألوان المطاعم متعدد الألوان ولا يجاور أي مربع ملون جاره أفقياً أو عمودياً', () {
      for (final cols in const <int>[3, 4, 5, 6, 8]) {
        final count = cols * 4;
        final usedColored = <Color>{};
        for (var i = 0; i < count; i++) {
          final r = i ~/ cols;
          final c = i % cols;
          final color = posRestaurantCheckerboardCellColor(
            index: i,
            columns: cols,
            seed: 7,
            isDark: false,
          );
          if ((r + c).isEven) {
            expect(color, Colors.white,
                reason: 'الموقع الزوجي ($r,$c) يجب أن يكون أبيض ناصع');
          } else {
            expect(color, isNot(Colors.white),
                reason: 'الموقع الفردي ($r,$c) يجب أن يكون بلون ناعم');
            usedColored.add(color);

            // الجيران الأربعة المباشرون يجب أن يكونوا باللون الأبيض الصافي.
            final neighbors = <(int, int)>[
              if (r > 0) (r - 1, c),
              if (r + 1 < 4) (r + 1, c),
              if (c > 0) (r, c - 1),
              if (c + 1 < cols) (r, c + 1),
            ];
            for (final (nr, nc) in neighbors) {
              final nColor = posRestaurantCheckerboardCellColor(
                index: nr * cols + nc,
                columns: cols,
                seed: 7,
                isDark: false,
              );
              expect(
                nColor,
                Colors.white,
                reason: 'المربع الملون ($r,$c) في $cols أعمدة يجب أن يجاور أبيض عند ($nr,$nc)',
              );
            }
          }
        }
        expect(
          usedColored.length,
          greaterThanOrEqualTo(3),
          reason: 'يجب استخدام ألوان متعددة ناعمة داخل الشبكة ($cols أعمدة)',
        );
      }
    });

    test('ICO-01 كتالوج المطاعم يضم أيقونات الطعام والشراب فقط ويستبعد غيرها', () {
      final restIcons = IconCatalog.search('', restaurantOnly: true);
      expect(restIcons, isNotEmpty);

      final keys = restIcons.map((e) => e.key).toSet();
      expect(keys, contains('restaurant'));
      expect(keys, contains('coffee'));
      expect(keys, contains('cake'));

      // استبعاد أيقونات الإلكترونيات والسيارات والبناء
      expect(keys, isNot(contains('smartphone')));
      expect(keys, isNot(contains('construction')));
      expect(keys, isNot(contains('directions_car')));

      final allIcons = IconCatalog.search('', restaurantOnly: false);
      expect(allIcons.length, greaterThan(restIcons.length));
    });
  });

  group('قواعد المخزون والبيع على المكشوف حسب النشاط', () {
    test('STK-01 النشاط التجاري يحظر البيع عند نفاد الرصيد بينما المطعم يسمح تلقائياً', () async {
      final now = DateTime.now();
      final itemId = await repo.saveItem(Item(
        name: 'وجبة برجر اختبارية',
        sellPrice: 1200,
        quantity: 0,
        createdAt: now,
        updatedAt: now,
      ));

      // 1) نشاط تجاري عادي (بقالة) مع allowNegativeStock = '0' => يرمي StateError
      await repo.setSetting('businessActivity', 'بقالة');
      await repo.setSetting('allowNegativeStock', '0');
      await expectLater(
        () => repo.saveTx(
          Tx(
            type: OpType.revenue,
            amount: 1200,
            description: 'مبيعات بقالة',
            date: now,
            createdAt: now,
            updatedAt: now,
          ),
          items: [
            InvoiceLine(
              itemId: itemId,
              name: 'وجبة برجر اختبارية',
              quantity: 1,
              unitPrice: 1200,
            ),
          ],
          deductStock: true,
        ),
        throwsStateError,
      );

      // 2) نشاط مطعم مع allowNegativeStock = '0' => يسمح بالبيع دون تقييد بالمخزون
      await repo.setSetting('businessActivity', 'مطعم');
      final txId = await repo.saveTx(
        Tx(
          type: OpType.revenue,
          amount: 1200,
          description: 'طلب مطعم',
          date: now,
          createdAt: now,
          updatedAt: now,
        ),
        items: [
          InvoiceLine(
            itemId: itemId,
            name: 'وجبة برجر اختبارية',
            quantity: 1,
            unitPrice: 1200,
          ),
        ],
        deductStock: true,
      );
      expect(txId, greaterThan(0));
    });
  });

  group('واجهات نقطة البيع (التجارية والمطاعم — جوال وسطح مكتب)', () {
    List<Override> buildOverrides({
      required Map<String, String> settingsMap,
      List<Section> sections = const <Section>[],
      List<Item> items = const <Item>[],
    }) {
      final testRepo = _TestPosRepo(
        databaseProvider: () async => db,
        settingsMap: settingsMap,
      );
      return [
        repoProvider.overrideWithValue(testRepo),
        settingsProvider.overrideWith((ref) => Future.value(settingsMap)),
        currenciesProvider.overrideWith((ref) => Future.value(kDefaultCurrencies)),
        sectionsProvider.overrideWith((ref) => Future.value(sections)),
        itemCategoriesProvider.overrideWith((ref) => Future.value(<ItemCategory>[])),
        itemCategoryTreeProvider.overrideWith((ref) => Future.value(<ItemCategory>[])),
        itemsProvider.overrideWith((ref) => Future.value(items)),
        allAccountsProvider.overrideWith((ref) => Future.value(<Account>[])),
        heldInvoicesProvider.overrideWith((ref) => <PosDraft>[]),
        subscriptionProvider.overrideWith((ref) => Future.value(SubscriptionState.none)),
        txPageProvider.overrideWith((ref) => Future.value(const TxPage(
              items: [],
              accounts: {},
              inflowByCurrency: {},
              outflowByCurrency: {},
            ))),
        currentUserProvider.overrideWith((ref) => Future.value(null)),
      ];
    }

    testWidgets('POS-COM-01 جوال تجاري: خلفية بيضاء، شريط علوي منظم، وسلة حية مفتوحة فور إضافة صنف',
        (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      addTearDown(tester.view.reset);
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(412, 915);

      final now = DateTime.now();
      final items = <Item>[
        Item(
          id: 101,
          name: 'سكر أبيض 1 كجم',
          sellPrice: 750,
          quantity: 15,
          createdAt: now,
          updatedAt: now,
        ),
      ];

      final container = ProviderContainer(
        overrides: buildOverrides(
          settingsMap: const <String, String>{'businessActivity': 'بقالة'},
          items: items,
        ),
      );

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            locale: const Locale('ar'),
            theme: AppTheme.light(),
            home: const Directionality(
              textDirection: TextDirection.rtl,
              child: PosScreen(),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      // خلفية شاشة المبيعات بيضاء ناصعة #FFFFFF
      final scaffold = tester.widget<Scaffold>(find.byType(Scaffold).first);
      expect(scaffold.backgroundColor, Colors.white);

      // أزرار الشريط العلوي المحدثة موجودة بلا تكرار
      expect(find.byKey(const ValueKey('pos_more_menu_btn')), findsOneWidget);
      expect(find.byKey(const ValueKey('pos_sales_summary_btn')), findsOneWidget);
      expect(find.byKey(const ValueKey('pos_toggle_show_items_btn')), findsOneWidget);
      expect(find.byKey(const ValueKey('pos_returns_history_btn')), findsOneWidget);

      // الوضع الافتراضي: عدم عرض الأصناف، والسلة الحية غير ظاهرة طالما السلة فارغة
      expect(find.byType(PosItemsGrid), findsNothing);
      expect(find.byKey(const ValueKey('pos_inline_live_cart')), findsNothing);

      // عند إضافة أول صنف تفتح سلة البيع مباشرة أسفل حقل البحث
      container.read(posDraftProvider.notifier).addItem(items.first, allowNegative: false);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.byKey(const ValueKey('pos_inline_live_cart')), findsOneWidget);
      expect(find.text('سكر أبيض 1 كجم'), findsWidgets);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 15));
      container.dispose();
    });

    testWidgets('POS-REST-01 جوال مطعم: شريط الأقسام المدمج وشبكة مربعات 1:1 بدون صور أو شارات مخزون',
        (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      addTearDown(tester.view.reset);
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(412, 915);

      final now = DateTime.now();
      final sections = <Section>[
        Section(id: 1, name: 'مشويات', createdAt: now, updatedAt: now),
        Section(id: 2, name: 'عصائر', createdAt: now, updatedAt: now),
      ];
      final items = <Item>[
        Item(
          id: 201,
          sectionId: 1,
          name: 'شاورما عربي',
          sellPrice: 1800,
          quantity: 0, // صفر مخزون لكنها تضاف دون قيد في قالب المطاعم
          createdAt: now,
          updatedAt: now,
        ),
        Item(
          id: 202,
          sectionId: 2,
          name: 'عصير مانجو طازج',
          sellPrice: 900,
          quantity: 0,
          createdAt: now,
          updatedAt: now,
        ),
      ];

      final container = ProviderContainer(
        overrides: buildOverrides(
          settingsMap: const <String, String>{'businessActivity': 'مطعم وكافيه'},
          sections: sections,
          items: items,
        ),
      );

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            locale: const Locale('ar'),
            theme: AppTheme.light(),
            home: const Directionality(
              textDirection: TextDirection.rtl,
              child: PosScreen(),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      // شريط المطاعم والشبكة المربّعة يظهران مباشرة، وزر تبديل عرض الأصناف مخفي في قالب المطاعم
      expect(find.byType(RestaurantSectionsStrip), findsOneWidget);
      expect(find.byType(RestaurantPosItemsGrid), findsOneWidget);
      expect(find.byType(PosItemsGrid), findsNothing);
      expect(find.byKey(const ValueKey('pos_toggle_show_items_btn')), findsNothing);

      // لا صور ولا شارات مخزون/نفاد
      expect(find.byType(Image), findsNothing);
      expect(find.textContaining('نفد'), findsNothing);
      expect(find.textContaining('متوفر'), findsNothing);

      // النقر على صنف رصيده 0 يضيفه للسلة بسلاسة
      await tester.tap(find.text('شاورما عربي'));
      await tester.pump();
      expect(container.read(posDraftProvider).cart[201]?.quantity, 1.0);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 15));
      container.dispose();
    });

    testWidgets('POS-REST-02 سطح مكتب مطعم (ويندوز): رأس اللوح الأيمن يحوي أيقونة القائمة الجانبية فقط',
        (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      addTearDown(tester.view.reset);
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(1280, 800);

      final now = DateTime.now();
      final container = ProviderContainer(
        overrides: buildOverrides(
          settingsMap: const <String, String>{'businessActivity': 'مطعم'},
          sections: [Section(id: 1, name: 'وجبات', createdAt: now, updatedAt: now)],
          items: [
            Item(
              id: 301,
              sectionId: 1,
              name: 'بيتزا مارغريتا',
              sellPrice: 2500,
              quantity: 0,
              createdAt: now,
              updatedAt: now,
            ),
          ],
        ),
      );

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            locale: const Locale('ar'),
            theme: AppTheme.light(),
            home: const Directionality(
              textDirection: TextDirection.rtl,
              child: PosScreen(),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.byType(RestaurantSectionsStrip), findsOneWidget);
      expect(find.byType(RestaurantPosItemsGrid), findsOneWidget);
      expect(find.byIcon(Icons.menu_rounded), findsOneWidget);
      // شريط رأس سطح المكتب في المطاعم لا يعرض أزرار تعليق/سجل/ملخص/نقطة البيع الإضافية
      expect(find.text('نقطة البيع'), findsNothing);
      expect(find.text('سجل المبيعات'), findsNothing);
      expect(find.byKey(const ValueKey('pos_toggle_show_items_btn')), findsNothing);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 15));
      container.dispose();
    });
  });
}
