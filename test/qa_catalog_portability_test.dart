import 'package:flutter_test/flutter_test.dart';
import 'package:nexora_app/core/database.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/data/catalog_portability.dart';
import 'package:nexora_app/data/repository.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  final now = DateTime(2026, 6, 1, 10, 30);

  List<Section> sampleSections() => [
        Section(
          id: 10,
          name: 'إلكترونيات',
          iconKey: 'phone',
          colorHex: 'blue',
          createdAt: now,
          updatedAt: now,
        ),
        Section(
          id: 11,
          name: 'قسم محذوف',
          deleted: true,
          createdAt: now,
          updatedAt: now,
        ),
      ];

  List<ItemCategory> sampleCategories() => [
        ItemCategory(
          id: 100,
          sectionId: 10,
          name: 'هواتف',
          iconKey: 'phone',
          colorHex: 'blue',
          createdAt: now,
          updatedAt: now,
        ),
        ItemCategory(
          id: 101,
          parentId: 100,
          sectionId: 10,
          name: 'هواتف ذكية',
          createdAt: now,
          updatedAt: now,
        ),
      ];

  List<Item> sampleItems() => [
        Item(
          id: 1000,
          name: 'جوال ألفا، برو "النسخة الخاصة"',
          sku: 'ALF-10001',
          unit: 'حبة',
          buyPrice: 45000,
          sellPrice: 52000,
          quantity: 12,
          minQuantity: 3,
          currency: 'YER',
          sectionId: 10,
          categoryId: 101,
          category: 'هواتف ذكية',
          notes: 'شامل الشاحن\nضمان سنة',
          expiryDate: '2028-12-31',
          createdAt: now,
          updatedAt: now,
        ),
        Item(
          id: 1001,
          name: 'صنف محذوف',
          sku: 'DEL-99999',
          buyPrice: 100,
          sellPrice: 200,
          isDeleted: true,
          createdAt: now,
          updatedAt: now,
        ),
        Item(
          id: 1002,
          name: 'صنف مؤرشف',
          sku: 'ARC-88888',
          buyPrice: 100,
          sellPrice: 200,
          archived: true,
          createdAt: now,
          updatedAt: now,
        ),
      ];

  group('Catalog Portability JSON & CSV', () {
    test('CAT-01 JSON roundtrip preserves hierarchy and strips deleted/archived', () {
      final jsonStr = buildPortableCatalogJson(
        sections: sampleSections(),
        categories: sampleCategories(),
        items: sampleItems(),
        includeBuyPrice: true,
        workspaceName: 'متجر التقنية',
      );

      final parsed = parsePortableCatalogJson(jsonStr);
      expect(parsed.workspaceName, 'متجر التقنية');
      expect(parsed.includesBuyPrice, isTrue);
      expect(parsed.sections.map((s) => s.name).toList(), ['إلكترونيات']);
      expect(parsed.categories.length, 2);
      expect(parsed.categories[1].parentPath, 'هواتف');
      expect(parsed.items.length, 1);
      final it = parsed.items.single;
      expect(it.name, 'جوال ألفا، برو "النسخة الخاصة"');
      expect(it.sku, 'ALF-10001');
      expect(it.buyPrice, 45000);
      expect(it.sellPrice, 52000);
      expect(it.categoryPath, 'هواتف › هواتف ذكية');
      expect(it.notes, 'شامل الشاحن\nضمان سنة');
    });

    test('CAT-02 includeBuyPrice=false redacts cost price in JSON and CSV', () {
      final sections = sampleSections();
      final cats = sampleCategories();
      final items = sampleItems();
      final labels = buildCatalogHierarchyLabels(
        sections: sections,
        categories: cats,
      );

      final jsonStr = buildPortableCatalogJson(
        sections: sections,
        categories: cats,
        items: items,
        includeBuyPrice: false,
      );
      expect(jsonStr, isNot(contains('buyPrice')));
      expect(jsonStr, isNot(contains('45000')));
      final parsedJson = parsePortableCatalogJson(jsonStr);
      expect(parsedJson.includesBuyPrice, isFalse);
      expect(parsedJson.items.single.buyPrice, 0);

      final csvStr = buildPortableCatalogCsv(
        items: items,
        sectionNames: labels.sectionNames,
        categoryPaths: labels.categoryPaths,
        includeBuyPrice: false,
      );
      expect(csvStr.startsWith('\uFEFF'), isTrue);
      expect(csvStr, isNot(contains('سعر الشراء')));
      expect(csvStr, isNot(contains('45000')));
      final parsedCsv = parsePortableCatalogCsv(csvStr);
      expect(parsedCsv.includesBuyPrice, isFalse);
      expect(parsedCsv.items.single.buyPrice, 0);
      expect(parsedCsv.items.single.sellPrice, 52000);
    });

    test('CAT-03 CSV RFC-4180 roundtrip preserves BOM, quotes, commas, newlines, hierarchy', () {
      final sections = sampleSections();
      final cats = sampleCategories();
      final items = sampleItems();
      final labels = buildCatalogHierarchyLabels(
        sections: sections,
        categories: cats,
      );

      final csvStr = buildPortableCatalogCsv(
        items: items,
        sectionNames: labels.sectionNames,
        categoryPaths: labels.categoryPaths,
        includeBuyPrice: true,
      );
      expect(csvStr.startsWith('\uFEFF'), isTrue);

      final parsed = parsePortableCatalogCsv(csvStr);
      expect(parsed.includesBuyPrice, isTrue);
      expect(parsed.sections.map((s) => s.name).toList(), ['إلكترونيات']);
      expect(parsed.categories.length, 2);
      expect(parsed.categories[0].name, 'هواتف');
      expect(parsed.categories[1].name, 'هواتف ذكية');
      expect(parsed.categories[1].parentPath, 'هواتف');
      expect(parsed.items.length, 1);
      final it = parsed.items.single;
      expect(it.name, 'جوال ألفا، برو "النسخة الخاصة"');
      expect(it.notes, 'شامل الشاحن\nضمان سنة');
      expect(it.buyPrice, 45000);
      expect(it.sellPrice, 52000);
      expect(it.quantity, 12);
    });

    test('CAT-04 invalid JSON and invalid CSV throw FormatException', () {
      expect(
        () => parsePortableCatalogJson('not json'),
        throwsFormatException,
      );
      expect(
        () => parsePortableCatalogJson('{"format":"other_app","items":[]}'),
        throwsFormatException,
      );
      expect(
        () => parsePortableCatalogCsv('الباركود,السعر\n10001,500'),
        throwsFormatException,
      );
    });
  });

  group('CatalogPortabilityService DB Import & RBAC', () {
    late Repo repo;

    setUp(() async {
      final db = await databaseFactory.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON'),
        ),
      );
      await AppDatabase.createSchema(db);
      await AppDatabase.migrateToV23(db);
      await AppDatabase.migrateToV24(db);
      await AppDatabase.runWithStockMoveResetAllowed(db, () async {
        await db.delete('stock_moves');
        await db.delete('item_valuations');
        await db.delete('sections');
        await db.delete('item_categories');
        await db.delete('items');
        await db.delete('operations');
      });
      repo = Repo(databaseProvider: () async => db);
      await repo.initSyncInfra();
    });

    test('CAT-05 importCatalog creates hierarchy, adds items, skips duplicates', () async {
      final jsonStr = buildPortableCatalogJson(
        sections: sampleSections(),
        categories: sampleCategories(),
        items: sampleItems(),
        includeBuyPrice: true,
      );
      final parsed = parsePortableCatalogJson(jsonStr);

      final first = await CatalogPortabilityService.importCatalog(repo, parsed);
      expect(first.addedItems, 1);
      expect(first.createdSections, 1);
      expect(first.createdCategories, 2);
      expect(first.errors, isEmpty);

      final dbSections = await repo.sections();
      expect(dbSections.map((s) => s.name), contains('إلكترونيات'));
      final tree = await repo.itemCategoryTree();
      expect(tree.length, 1);
      expect(tree.first.name, 'هواتف');
      expect(tree.first.children.single.name, 'هواتف ذكية');
      final dbItems = await repo.items();
      expect(dbItems.length, 1);
      expect(dbItems.single.categoryId, tree.first.children.single.id);

      // إعادة الاستيراد تتجنب التكرار تلقائياً
      final second = await CatalogPortabilityService.importCatalog(repo, parsed);
      expect(second.addedItems, 0);
      expect(second.skippedDuplicates, 1);
    });

    test('CAT-06 non-owner member in synced group cannot import catalog', () async {
      final db = await repo.database;
      await db.insert(
        'sync_meta',
        {'key': 'workspaceMode', 'value': 'member'},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      await db.update('devices', {'is_owner': 0});
      await repo.setSetting('sync.workspaceMode', 'member');
      await repo.setSetting('sync.isOwner', '0');

      final parsed = parsePortableCatalogJson(
        buildPortableCatalogJson(
          sections: sampleSections(),
          categories: sampleCategories(),
          items: sampleItems(),
        ),
      );

      await expectLater(
        CatalogPortabilityService.importCatalog(repo, parsed),
        throwsStateError,
      );
    });
  });
}
