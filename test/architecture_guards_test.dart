import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexora_app/data/sync/operation.dart';
import 'package:nexora_app/data/sync/sync_entity_registry.dart';

void main() {
  group('حُرّاس البنية المعمارية — المرحلة 2 (Architecture Guards)', () {
    test('كل EntityKind (عدا unknown) مسجّل في SyncEntityRegistry', () {
      for (final kind in EntityKind.values) {
        if (kind == EntityKind.unknown) continue;
        expect(
          SyncEntityRegistry.specs.containsKey(kind),
          isTrue,
          reason: 'EntityKind.${kind.name} غير مسجّل في SyncEntityRegistry.specs',
        );
        final table = SyncEntityRegistry.tableFor(kind);
        expect(table, isNotEmpty);
        expect(table, isNot('__unknown__'));
      }
    });

    test('تغطية جداول اللقطة في cloud_join.dart و snapshot_apply.dart متطابقة', () {
      final cloudJoin = File('lib/data/sync/cloud_join.dart').readAsStringSync();
      final snapshotApply =
          File('lib/data/sync/snapshot_apply.dart').readAsStringSync();
      final applyRemote =
          File('lib/data/sync/apply_remote.dart').readAsStringSync();
      final syncEngine =
          File('lib/data/sync/sync_engine.dart').readAsStringSync();

      expect(applyRemote, contains('SyncEntityRegistry.tableFor('));
      expect(syncEngine, contains('SyncEntityRegistry.tableFor('));

      for (final table in SyncEntityRegistry.snapshotTables) {
        expect(
          cloudJoin,
          contains("'$table'"),
          reason: 'الجدول $table مفقود من buildWorkspaceSnapshot في cloud_join.dart',
        );
        expect(
          snapshotApply,
          contains("'$table'"),
          reason: 'الجدول $table مفقود من kCoreSnapshotTables في snapshot_apply.dart',
        );
      }
    });

    test('منع أي تعديل مباشر لكمية items/warehouse_stocks خارج StockWriteGateway', () {
      final libDir = Directory('lib');
      final rawUpdatePattern = RegExp(
        r'UPDATE\s+(items|warehouse_stocks)\s+SET[\s\S]{0,120}?quantity\s*=',
        caseSensitive: false,
      );
      final ormUpdatePattern = RegExp(
        r"\.update\(\s*'(items|warehouse_stocks)'\s*,[\s\S]{0,240}?'quantity'\s*:",
      );
      final rawViolations = <String>[];
      final ormViolations = <String>[];
      for (final entity in libDir.listSync(recursive: true)) {
        if (entity is! File || !entity.path.endsWith('.dart')) continue;
        final normalized = entity.path.replaceAll('\\', '/');
        if (normalized.endsWith('lib/data/sync/stock_write_gateway.dart')) {
          continue;
        }
        final content = entity.readAsStringSync();
        if (rawUpdatePattern.hasMatch(content)) {
          rawViolations.add(normalized);
        }
        // استثناء الترحيلات الموثقة في lib/core/database.dart فقط.
        if (!normalized.endsWith('lib/core/database.dart') &&
            ormUpdatePattern.hasMatch(content)) {
          ormViolations.add(normalized);
        }
      }
      expect(
        rawViolations,
        isEmpty,
        reason:
            'عُثر على UPDATE خام لكمية items/warehouse_stocks خارج StockWriteGateway: $rawViolations',
      );
      expect(
        ormViolations,
        isEmpty,
        reason:
            'عُثر على .update مباشر يحوي quantity خارج StockWriteGateway: $ormViolations',
      );
    });

    test('منع أي تفرّع باسم النشاط/القالب داخل sync_engine.dart و apply_remote.dart', () {
      final forbidden = RegExp(
        r'\b(businessActivity|isRestaurant|isPharmacy|isClothing)\b',
      );
      for (final path in const [
        'lib/data/sync/sync_engine.dart',
        'lib/data/sync/apply_remote.dart',
      ]) {
        final content = File(path).readAsStringSync();
        final matches = forbidden
            .allMatches(content)
            .map((m) => m.group(0))
            .whereType<String>()
            .toList();
        expect(
          matches,
          isEmpty,
          reason: 'تسرّب منطق نشاط داخل $path: $matches',
        );
      }
    });

    test('إغلاق ثغرة إعفاء أعلام العميل في sync_quarantine.dart', () {
      final src = File('lib/data/sync/sync_quarantine.dart').readAsStringSync();
      final fnStart = src.indexOf('static bool isWarehousePrivilegeMutation');
      expect(fnStart, greaterThanOrEqualTo(0));
      final fnEnd = src.indexOf(
        'static Future<bool> verifyWarehouseStockDerivationInDb',
        fnStart,
      );
      expect(fnEnd, greaterThan(fnStart));
      final body = src.substring(fnStart, fnEnd);
      expect(body, contains('return true;'));
      expect(body, isNot(contains("p['__from_stock_move']")));
      expect(body, isNot(contains("p['__is_wh_seed']")));
      expect(body, isNot(contains("p['__from_warehouse_transfer']")));
    });

    test('تجميد عدد كيانات الصيدلية الموازية عند 6 في EntityKind', () {
      final pharmacyKinds = EntityKind.values
          .where((k) => k.name.startsWith('pharmacy'))
          .toList();
      expect(
        pharmacyKinds.length,
        6,
        reason: 'يُحظر تكرار نمط الجداول الموازية لكيانات نشاط جديدة.',
      );
    });

    test('تطابق وتحصين قواعد Firebase RTDB مع السماح المؤقت بـ warehouseStock/seed', () {
      final rulesRaw = File('firebase/database.rules.json').readAsStringSync();
      final hardenedRaw =
          File('firebase/rules.license-hardened.json').readAsStringSync();
      expect(hardenedRaw, rulesRaw);

      final parsed = jsonDecode(rulesRaw) as Map<String, Object?>;
      final rules = parsed['rules'] as Map<String, Object?>;
      final workspaces = rules['workspaces'] as Map<String, Object?>;
      final ws = workspaces[r'$ws'] as Map<String, Object?>;
      final meta = ws['meta'] as Map<String, Object?>;
      expect(meta.containsKey('ledger_protocol'), isTrue);
      expect(meta.containsKey('sync_epoch'), isTrue);

      final ops = ws['operations'] as Map<String, Object?>;
      final opRule = ops[r'$opId'] as Map<String, Object?>;
      final validateExpr = '${opRule['.validate'] ?? ''}';
      for (final flag in const [
        '__from_baseline',
        '__from_repair',
        '__no_stock_delta',
      ]) {
        expect(validateExpr, contains(flag));
      }
      expect(validateExpr, contains("'warehouse'"));
      expect(validateExpr, contains("'warehouseTransfer'"));
      expect(validateExpr, contains("'stockMove'"));
      expect(validateExpr, contains("'adjust'"));
      expect(validateExpr, contains('manage_warehouses'));
      // سماح مؤقت أثناء انتقال الأجهزة من legacy_compatible إلى v2_immutable.
      expect(validateExpr, isNot(contains("'warehouseStock'")));
      expect(validateExpr, isNot(contains('__is_wh_seed')));
    });
  });
}
