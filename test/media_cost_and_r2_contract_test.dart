import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:nexora_app/core/media_paths.dart';
import 'package:nexora_app/data/sync/cloud_media_store.dart';

Uint8List _buildLargeNoisyPng({int width = 1800, int height = 1200}) {
  final bytes = Uint8List(width * height * 3);
  var seed = 0x12345678;
  var idx = 0;
  for (var y = 0; y < height; y++) {
    for (var x = 0; x < width; x++) {
      seed = (seed * 1664525 + 1013904223) & 0xFFFFFFFF;
      bytes[idx++] = ((x * 3) + ((seed >> 16) & 0x3F)) & 0xFF;
      bytes[idx++] = ((y * 5) + ((seed >> 8) & 0x3F)) & 0xFF;
      bytes[idx++] = (((x + y) * 2) + (seed & 0x3F)) & 0xFF;
    }
  }
  final image = img.Image.fromBytes(
    width: width,
    height: height,
    bytes: bytes.buffer,
    numChannels: 3,
  );
  return Uint8List.fromList(img.encodePng(image, level: 1));
}

Uint8List _buildTinyPng() {
  final image = img.Image(width: 16, height: 16);
  img.fill(image, color: img.ColorRgb8(24, 120, 210));
  return Uint8List.fromList(img.encodePng(image));
}

void main() {
  group('1) ترشيد حجم صور الأصناف السحابية (MediaPaths)', () {
    test('القيم الثابتة الجديدة تطابق سياسة تقليل التكلفة', () {
      expect(MediaPaths.kMaxSyncedRawItemImageBase64Chars, 320000);
      expect(MediaPaths.kMaxSyncedItemImageDimension, 1280);
      expect(MediaPaths.kMaxSyncedItemImageBinaryBytes, 220000);
    });

    test('encodeOptimizedSyncedItemImageBase64 يعيد نصاً فارغاً للمدخل الفارغ',
        () async {
      final res =
          await MediaPaths.encodeOptimizedSyncedItemImageBase64(Uint8List(0));
      expect(res, '');
    });

    test('صورة PNG كبيرة (1800x1200) تُضغط دون تجاوز 320000 حرف Base64',
        () async {
      final rawLarge = _buildLargeNoisyPng();
      expect(
        rawLarge.length,
        greaterThan(MediaPaths.kMaxSyncedItemImageBinaryBytes),
      );

      final encoded =
          await MediaPaths.encodeOptimizedSyncedItemImageBase64(rawLarge);
      expect(encoded, isNotEmpty);
      expect(
        encoded.length,
        lessThanOrEqualTo(MediaPaths.kMaxSyncedRawItemImageBase64Chars),
      );

      final decoded = base64Decode(encoded);
      expect(decoded, isNotEmpty);
      expect(decoded.length, lessThan(rawLarge.length));
    });

    test('صورة صغيرة جداً صالحة تبقى سليمة وضمن الحد المسموح', () async {
      final tiny = _buildTinyPng();
      final encoded =
          await MediaPaths.encodeOptimizedSyncedItemImageBase64(tiny);
      expect(encoded, isNotEmpty);
      expect(
        encoded.length,
        lessThanOrEqualTo(MediaPaths.kMaxSyncedRawItemImageBase64Chars),
      );
      expect(base64Decode(encoded), isNotEmpty);
    });
  });

  group('2) عقد التخزين السحابي الخارجي المعطّل افتراضياً (CloudMediaStore)', () {
    test('CloudMediaConfig الافتراضي معطّل تماماً ويتحقق من الحقول عند التفعيل',
        () {
      const defaults = CloudMediaConfig();
      expect(defaults.provider, CloudMediaProvider.disabled);
      expect(defaults.isEnabled, isFalse);

      const missingUrl = CloudMediaConfig(
        provider: CloudMediaProvider.cloudflareR2,
        bucketName: 'nexora-media',
      );
      expect(missingUrl.isEnabled, isFalse);

      const missingBucket = CloudMediaConfig(
        provider: CloudMediaProvider.cloudflareR2,
        publicBaseUrl: 'https://cdn.example.com',
      );
      expect(missingBucket.isEnabled, isFalse);

      const configured = CloudMediaConfig(
        provider: CloudMediaProvider.cloudflareR2,
        publicBaseUrl: 'https://cdn.example.com',
        bucketName: 'nexora-media',
      );
      expect(configured.isEnabled, isTrue);
    });

    test('DisabledCloudMediaStore يعيد قيماً آمنة معطّلة لجميع العمليات',
        () async {
      const store = DisabledCloudMediaStore();
      expect(store.isConfigured, isFalse);

      final uploaded = await store.putItemImage(
        workspaceId: 'ws_1',
        itemId: 'item_9',
        bytes: Uint8List.fromList([1, 2, 3]),
        contentType: 'image/jpeg',
        contentHash: 'abc123',
      );
      expect(uploaded, isNull);
      expect(
        await store.deleteItemImage(
          objectKey: 'workspaces/ws_1/items/item_9/abc123.jpg',
        ),
        isFalse,
      );
      expect(
        store.resolvePublicUrl('workspaces/ws_1/items/item_9/abc123.jpg'),
        isNull,
      );
    });

    test('buildItemImageObjectKey يعزل المسارات بالمنشأة ويمنع path traversal',
        () {
      final clean = buildItemImageObjectKey(
        workspaceId: 'ws_alpha',
        itemId: '42',
        contentHash: 'deadbeef0123',
        extension: '.JPG',
      );
      expect(clean, 'workspaces/ws_alpha/items/42/deadbeef0123.jpg');

      final sanitized = buildItemImageObjectKey(
        workspaceId: '../ws 1/..\\',
        itemId: 'item/../7',
        contentHash: 'ha sh/..',
        extension: '../png!',
      );
      expect(sanitized, 'workspaces/ws1/items/item7/hash.png');
      expect(sanitized.contains('..'), isFalse);
      expect(sanitized.contains('\\'), isFalse);

      expect(
        () => buildItemImageObjectKey(
          workspaceId: '../../..',
          itemId: '1',
          contentHash: 'abc',
        ),
        throwsArgumentError,
      );
      expect(
        () => buildItemImageObjectKey(
          workspaceId: 'ws_1',
          itemId: ' /\\ ',
          contentHash: 'abc',
        ),
        throwsArgumentError,
      );
      expect(
        () => buildItemImageObjectKey(
          workspaceId: 'ws_1',
          itemId: '1',
          contentHash: '..',
        ),
        throwsArgumentError,
      );
    });

    test('resolveCloudMediaPublicUrl يقبل https فقط ويرفض الروابط والمسارات غير الآمنة',
        () {
      expect(
        resolveCloudMediaPublicUrl(
          publicBaseUrl: 'https://cdn.example.com///',
          objectKey: '/workspaces//ws_1//items/42/hash.jpg',
        ),
        'https://cdn.example.com/workspaces/ws_1/items/42/hash.jpg',
      );

      expect(
        resolveCloudMediaPublicUrl(
          publicBaseUrl: 'http://cdn.example.com',
          objectKey: 'workspaces/ws_1/items/42/hash.jpg',
        ),
        isNull,
      );
      expect(
        resolveCloudMediaPublicUrl(
          publicBaseUrl: 'javascript:alert(1)',
          objectKey: 'workspaces/ws_1/items/42/hash.jpg',
        ),
        isNull,
      );
      expect(
        resolveCloudMediaPublicUrl(
          publicBaseUrl: '',
          objectKey: 'workspaces/ws_1/items/42/hash.jpg',
        ),
        isNull,
      );
      expect(
        resolveCloudMediaPublicUrl(
          publicBaseUrl: 'https://cdn.example.com',
          objectKey: 'workspaces/../other/hash.jpg',
        ),
        isNull,
      );
      expect(
        resolveCloudMediaPublicUrl(
          publicBaseUrl: 'https://cdn.example.com',
          objectKey: 'public/ws_1/items/42/hash.jpg',
        ),
        isNull,
      );
    });
  });

  group('3) فحص النظافة الساكن', () {
    test('media_paths.dart و cloud_media_store.dart خاليان تماماً من كتل الصمت',
        () {
      const files = <String>[
        'lib/core/media_paths.dart',
        'lib/data/sync/cloud_media_store.dart',
      ];
      final silentCatch = RegExp(r'catch\s*\(\s*_\s*\)\s*\{\s*\}');
      for (final path in files) {
        final f = File(path);
        expect(f.existsSync(), isTrue, reason: 'الملف $path مفقود');
        expect(
          silentCatch.hasMatch(f.readAsStringSync()),
          isFalse,
          reason: 'وُجدت كتلة صمت غير مسموح بها في $path',
        );
      }
    });
  });
}
