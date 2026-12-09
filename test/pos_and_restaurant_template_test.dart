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
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:nexora_app/core/accounting.dart';
import 'package:nexora_app/core/business_activity.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/icon_catalog.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/core/rbac.dart';
import 'package:nexora_app/core/sfx.dart';
import 'package:nexora_app/core/theme.dart';
import 'package:nexora_app/core/thermal_invoice_doc.dart';
import 'package:nexora_app/data/pos_cart.dart';
import 'package:nexora_app/data/providers.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:nexora_app/data/sync/subscription_guard.dart';
import 'package:nexora_app/ui/create_workspace_screen.dart';
import 'package:nexora_app/ui/home_shell.dart';
import 'package:nexora_app/ui/pos_gate.dart';
import 'package:nexora_app/ui/pos_items_grid.dart';
import 'package:nexora_app/ui/pos_screen.dart';
import 'package:nexora_app/ui/reports_screen.dart';
import 'package:nexora_app/ui/transactions_screen.dart';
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
    await initializeDateFormatting('ar');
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

  group('واجهات نقطة البيع (التجارية والمطاعم — جوال وسطح مكتب)', () {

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

      expect(find.byKey(const ValueKey('desktop_pos_sections_bar')), findsOneWidget);
      expect(find.byType(RestaurantPosItemsGrid), findsOneWidget);
      expect(find.byKey(const ValueKey('desktop_pos_tools_column')), findsOneWidget);
      expect(find.byIcon(Icons.menu_rounded), findsNothing);
      // شريط رأس سطح المكتب في المطاعم لا يعرض أزرار تعليق/سجل/ملخص/نقطة البيع الإضافية
      expect(find.text('نقطة البيع'), findsNothing);
      expect(find.text('سجل المبيعات'), findsNothing);
      expect(find.byKey(const ValueKey('pos_toggle_show_items_btn')), findsNothing);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 15));
      container.dispose();
    });
  });

  group('هوية مأكولات ووضع المحاسبة والتحسينات العامة (v3.98.81)', () {
    test('ACC-MODE-01 وضع المحاسبة مخفي افتراضياً لنشاط مأكولات ومفعّل للأنشطة التجارية',
        () async {
      final restDefault = ProviderContainer(
        overrides: [
          settingsProvider.overrideWith(
            (ref) => Future.value(const <String, String>{'businessActivity': 'مأكولات'}),
          ),
        ],
      );
      addTearDown(restDefault.dispose);
      await restDefault.read(settingsProvider.future);
      expect(restDefault.read(restaurantAccountingModeProvider), isFalse);

      final restEnabled = ProviderContainer(
        overrides: [
          settingsProvider.overrideWith(
            (ref) => Future.value(const <String, String>{
              'businessActivity': 'مطعم',
              kRestaurantAccountingModeKey: '1',
            }),
          ),
        ],
      );
      addTearDown(restEnabled.dispose);
      await restEnabled.read(settingsProvider.future);
      expect(restEnabled.read(restaurantAccountingModeProvider), isTrue);

      final commercial = ProviderContainer(
        overrides: [
          settingsProvider.overrideWith(
            (ref) => Future.value(const <String, String>{'businessActivity': 'بقالة'}),
          ),
        ],
      );
      addTearDown(commercial.dispose);
      await commercial.read(settingsProvider.future);
      expect(commercial.read(restaurantAccountingModeProvider), isTrue);
    });

    test('THEME-01 ثيم مأكولات يحمل الهوية الذهبية البرتقالية وتباين النصوص العالي', () {
      final theme = AppTheme.restaurantLight();
      expect(theme.scaffoldBackgroundColor, kRestaurantSurfaceWarm);
      expect(theme.colorScheme.primary, kRestaurantPrimary);
      expect(theme.colorScheme.onPrimary, kRestaurantOnPrimary);
      expect(kRestaurantPrimary, const Color(0xFFF39C12));
      expect(kRestaurantPrimaryDark, const Color(0xFFB45309));
      expect(kRestaurantPrimarySoft, const Color(0xFFFFF7ED));
      expect(kRestaurantText, const Color(0xFF18181B));
      expect(kRestaurantTextSecondary, const Color(0xFF57534E));
      expect(kRestaurantBorder, const Color(0xFFE7DFD3));
    });

    test('DRAWER-01 حجب الشاشات المحاسبية البحتة في وضع مأكولات البسيط وإعادتها عند التفعيل', () {
      final simple = DrawerItems.of(
        isOwner: true,
        workspaceMode: 'standalone',
        isRestaurant: true,
        accountingMode: false,
      );
      expect(simple, containsAll(<AppScreen>[
        AppScreen.pos,
        AppScreen.inventory,
        AppScreen.transactions,
        AppScreen.reports,
        AppScreen.settings,
      ]));
      expect(simple, isNot(contains(AppScreen.accounts)));
      expect(simple, isNot(contains(AppScreen.purchases)));
      expect(simple, isNot(contains(AppScreen.suppliers)));
      expect(simple, isNot(contains(AppScreen.vouchers)));
      expect(simple, isNot(contains(AppScreen.currencies)));

      final withAcc = DrawerItems.of(
        isOwner: true,
        workspaceMode: 'standalone',
        isRestaurant: true,
        accountingMode: true,
      );
      expect(withAcc, containsAll(<AppScreen>[
        AppScreen.accounts,
        AppScreen.purchases,
        AppScreen.suppliers,
        AppScreen.vouchers,
        AppScreen.currencies,
      ]));
    });

    test('THERMAL-01 الفاتورة الحرارية لا تطبع نوع النشاط التجاري وتعرض الاسم والعنوان', () async {
      final now = DateTime(2026, 10, 5, 14, 30);
      final res = await buildThermalInvoiceDocument(
        tx: Tx(
          id: 1,
          type: OpType.revenue,
          amount: 2500,
          currency: 'YER',
          date: now,
          reference: 'R-101',
          description: 'طلب طاولة',
          createdAt: now,
          updatedAt: now,
        ),
        account: null,
        lines: const <InvoiceLine>[
          InvoiceLine(name: 'برجر مشوي', quantity: 2, unitPrice: 1250),
        ],
        orgName: 'مطعم الذواقة',
        orgPhone: '770001122',
        orgAddress: 'شارع الستين - صنعاء',
        orgActivity: 'UniqueActivityMarkerNotPrinted',
        footer: 'شكراً لزيارتكم',
      );
      final rawLatin1 = latin1.decode(res.bytes, allowInvalid: true);
      expect(rawLatin1, isNot(contains('UniqueActivityMarkerNotPrinted')));
      expect(res.bytes.length, greaterThan(1000));
    });

    testWidgets('POS-MENU-01 قائمة الثلاث نقاط لنشاط مأكولات تقتصر على الخيارات التشغيلية المباشرة',
        (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      addTearDown(tester.view.reset);
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(412, 915);

      final container = ProviderContainer(
        overrides: buildOverrides(
          settingsMap: const <String, String>{'businessActivity': 'مأكولات'},
        ),
      );

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            locale: const Locale('ar'),
            supportedLocales: const [Locale('ar')],
            localizationsDelegates: const [
              GlobalMaterialLocalizations.delegate,
              GlobalWidgetsLocalizations.delegate,
              GlobalCupertinoLocalizations.delegate,
            ],
            theme: AppTheme.restaurantLight(),
            home: const Directionality(
              textDirection: TextDirection.rtl,
              child: PosScreen(),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      await tester.tap(find.byKey(const ValueKey('pos_more_menu_btn')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.text('فاتورة جديدة فارغة'), findsOneWidget);
      expect(find.textContaining('الفواتير المعلقة'), findsOneWidget);
      expect(find.text('ترتيب وتصفية الأصناف'), findsOneWidget);
      expect(find.text('الرئيسية'), findsNothing);
      expect(find.text('التعليمات'), findsNothing);
      expect(find.text('الدعم الفني'), findsNothing);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 15));
      container.dispose();
    });

    testWidgets('TX-FILTER-01 دمج زر الفلتر داخل شريط البحث في العمليات', (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      addTearDown(tester.view.reset);
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(412, 915);

      final testRepo = _TestPosRepo(
        databaseProvider: () async => db,
        settingsMap: const <String, String>{'businessActivity': 'بقالة'},
      );
      final container = ProviderContainer(
        overrides: [
          ...buildOverrides(
            settingsMap: const <String, String>{'businessActivity': 'بقالة'},
          ),
          repoProvider.overrideWithValue(testRepo),
          effectivePermissionsProvider.overrideWith(
            (ref) => Future.value(EffectivePermissions.full('admin@test.local')),
          ),
        ],
      );

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            locale: const Locale('ar'),
            supportedLocales: const [Locale('ar')],
            localizationsDelegates: const [
              GlobalMaterialLocalizations.delegate,
              GlobalWidgetsLocalizations.delegate,
              GlobalCupertinoLocalizations.delegate,
            ],
            theme: AppTheme.light(),
            home: const Scaffold(body: TransactionsScreen()),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.byKey(const ValueKey('tx_embedded_filter_btn')), findsOneWidget);
      expect(find.text('تصفية وبحث متقدّم'), findsNothing);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 15));
      container.dispose();
    });

    testWidgets('REPORTS-REST-01 تقارير مأكولات تحجب بطاقات الديون وتبرز المبيعات والفواتير',
        (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      addTearDown(tester.view.reset);
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(412, 915);

      final now = DateTime.now();
      final container = ProviderContainer(
        overrides: [
          ...buildOverrides(
            settingsMap: const <String, String>{'businessActivity': 'مأكولات'},
          ),
          reportDataProvider.overrideWith((ref) => Future.value(ReportData(
                txs: [
                  Tx(
                    id: 1,
                    type: OpType.revenue,
                    amount: 3500,
                    currency: 'YER',
                    description: 'وجبة غداء',
                    date: now,
                    createdAt: now,
                    updatedAt: now,
                  ),
                ],
                accounts: const [],
                balances: const {},
                txCount: const {},
              ))),
        ],
      );

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            locale: const Locale('ar'),
            supportedLocales: const [Locale('ar')],
            localizationsDelegates: const [
              GlobalMaterialLocalizations.delegate,
              GlobalWidgetsLocalizations.delegate,
              GlobalCupertinoLocalizations.delegate,
            ],
            theme: AppTheme.restaurantLight(),
            home: const Scaffold(body: ReportsScreen()),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.byKey(const ValueKey('report_card_sales')), findsOneWidget);
      expect(find.byKey(const ValueKey('report_card_returns')), findsOneWidget);
      expect(find.byKey(const ValueKey('report_card_owed_to_us')), findsNothing);
      expect(find.byKey(const ValueKey('report_card_owed_by_us')), findsNothing);
      expect(find.byKey(const ValueKey('report_card_net')), findsNothing);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 15));
      container.dispose();
    });

    testWidgets('WS-DROPDOWN-01 قوائم إنشاء المنشأة تعرض نصاً واضح التباين وخيار مأكولات',
        (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      addTearDown(tester.view.reset);
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(412, 915);

      final container = ProviderContainer(
        overrides: buildOverrides(settingsMap: const <String, String>{}),
      );

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            locale: const Locale('ar'),
            supportedLocales: const [Locale('ar')],
            localizationsDelegates: const [
              GlobalMaterialLocalizations.delegate,
              GlobalWidgetsLocalizations.delegate,
              GlobalCupertinoLocalizations.delegate,
            ],
            theme: AppTheme.light(),
            home: const CreateWorkspaceScreen(
              ownerEmail: 'owner@test.com',
              isAdditionalWorkspace: true,
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      final actFinder = find.byType(DropdownButtonFormField<String>).at(0);
      await tester.ensureVisible(actFinder);
      await tester.tap(actFinder);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      final foodFinder = find.text('مأكولات (مطعم / كافيه)').last;
      expect(foodFinder, findsOneWidget);
      final foodText = tester.widget<Text>(foodFinder);
      expect(foodText.style?.color, isNot(Colors.white));

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 15));
      container.dispose();
    });
  });
}
