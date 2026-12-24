import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  group('حارس منع كتل الأخطاء الصامتة في مسارات المصادقة والاشتراك والمزامنة والوسائط', () {
    const guardedFiles = <String>[
      'lib/data/sync/firebase_auth_service.dart',
      'lib/data/sync/subscription_guard.dart',
      'lib/data/sync/sync_engine.dart',
      'lib/data/sync/cloud_firebase_transport.dart',
      'lib/data/sync/catalog_sync_guard.dart',
      'lib/core/media_paths.dart',
      'lib/data/sync/cloud_media_store.dart',
      'lib/data/sync/account_workspace.dart',
      'lib/data/sync/cloud_join.dart',
    ];

    final emptySilentCatch = RegExp(r'catch\s*\(\s*_\s*\)\s*\{\s*\}');
    final underscoreCatch = RegExp(r'catch\s*\(\s*_\s*(?:,\s*_\s*)?\)');

    test('جميع الملفات المحصّنة خالية تماماً من كتل الصمت غير المسجّلة', () {
      for (final path in guardedFiles) {
        final file = File(path);
        expect(file.existsSync(), isTrue, reason: 'الملف المحصّن مفقود: $path');
        final content = file.readAsStringSync();
        expect(
          emptySilentCatch.hasMatch(content),
          isFalse,
          reason: 'وُجدت كتلة صمت فارغة غير مسموح بها في $path',
        );
        expect(
          underscoreCatch.hasMatch(content),
          isFalse,
          reason: 'وُجدت كتلة catch غير مسجّلة في $path',
        );
      }
    });

    test('ملف الاختبار الحارس نفسه خالٍ من أي كتلة catch صامتة', () {
      final selfFile = File('test/sync_no_silent_catch_guard_test.dart');
      expect(selfFile.existsSync(), isTrue);
      final selfContent = selfFile.readAsStringSync();
      expect(emptySilentCatch.hasMatch(selfContent), isFalse);
      expect(underscoreCatch.hasMatch(selfContent), isFalse);
    });
  });
}
