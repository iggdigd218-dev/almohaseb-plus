import 'package:flutter_test/flutter_test.dart';
import 'package:nexora_app/core/item_search.dart';

void main() {
  group('Smart Arabic item name duplicate & similar-suggestion matcher', () {
    test('MATCH-01 exact match ignores spaces, hamza, taa, yaa, and punctuation', () {
      expect(
        classifyItemNameMatch('ساعة إيراد - نسائي', 'ساعه  ايراد نسائي'),
        ItemNameMatchKind.exact,
      );
      expect(
        classifyItemNameMatch('كشاف 6622', 'كشاف6622'),
        ItemNameMatchKind.exact,
      );
      expect(
        classifyItemNameMatch('توصيله راموس عريض', 'توصيلة راموس عريض'),
        ItemNameMatchKind.exact,
      );
    });

    test('MATCH-02 prefix and close-typo matches surface as similar', () {
      expect(
        classifyItemNameMatch('بلو', 'بلو اجمل'),
        ItemNameMatchKind.similar,
      );
      expect(
        classifyItemNameMatch('رايحه جسم صغير', 'رايحه جسم سغير'),
        ItemNameMatchKind.similar,
      );
      expect(
        classifyItemNameMatch('تلفون', 'بطارية نوكيا'),
        ItemNameMatchKind.none,
      );
    });

    test('MATCH-03 deleted items are excluded and exact matches rank first', () {
      final catalog = [
        (id: 1, name: 'سماعة ال تي مسمار', deleted: true),
        (id: 2, name: 'سماعة ال تي', deleted: false),
        (id: 3, name: 'سماعه ال تي عريض', deleted: false),
        (id: 4, name: 'سماعة  ال تي', deleted: false),
      ];
      final ranked = rankSimilarItemNames(
        query: 'سماعة ال تي',
        candidates: catalog,
        nameOf: (e) => e.name,
        shouldInclude: (e) => !e.deleted,
      );
      expect(ranked.any((r) => r.item.id == 1), isFalse);
      expect(ranked.first.kind, ItemNameMatchKind.exact);
      expect(ranked.map((r) => r.item.id).toSet(), {2, 3, 4});
    });

    test('MATCH-04 typing a deleted item name alone returns empty suggestions', () {
      final catalog = [
        (id: 10, name: 'شاحن قديم', deleted: true),
      ];
      final ranked = rankSimilarItemNames(
        query: 'شاحن قديم',
        candidates: catalog,
        nameOf: (e) => e.name,
        shouldInclude: (e) => !e.deleted,
      );
      expect(ranked, isEmpty);
    });
  });
}
