// مسارات وسائط الدردشة والمرفقات — نسبية دائماً عند التخزين/المزامنة.
//
// المشكلة القديمة: المسار المطلق (/data/user/0/...) كان يُخزَّن في payload
// ويُرسَل عبر المزامنة، وهو بلا معنى على الجهاز المستقبل ويتعطل حتى محلياً
// إذا غيّر النظام مسار التطبيق بعد تحديث. الحل: نخزّن مساراً نسبياً من جذر
// documents (مثل chat_media/123_pic.jpg) ونحوّله لمطلق وقت الاستخدام فقط.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:image/image.dart' as img;
import 'package:path_provider/path_provider.dart';

import 'diagnostic_logger.dart';

/// ضغط وتصغير الصورة إلى JPEG فعلي داخل Isolate لتفادي تجميد خيط الواجهة.
Uint8List? _encodeThumbnailJpegIsolate(Map<String, Object> args) {
  final input = args['bytes'] as Uint8List;
  final maxDim = args['maxDim'] as int;
  final quality = args['quality'] as int;
  final decoded = img.decodeImage(input);
  if (decoded == null) return null;
  final img.Image resized;
  if (decoded.width > maxDim || decoded.height > maxDim) {
    if (decoded.width >= decoded.height) {
      resized = img.copyResize(decoded, width: maxDim);
    } else {
      resized = img.copyResize(decoded, height: maxDim);
    }
  } else {
    resized = decoded;
  }
  return Uint8List.fromList(img.encodeJpg(resized, quality: quality));
}

class MediaPaths {
  static String? _docsDir;

  /// الحد الأقصى لطول السلسلة النصية (Base64) للمصغّرة المتزامنة سحابياً (~26KB).
  static const int kMaxSyncedThumbBase64Chars = 36000;

  /// الحد الأقصى لطول السلسلة النصية (Base64) لشعار المنشأة عالي الدقة (~1.5MB).
  static const int kMaxSyncedLogoBase64Chars = 2000000;

  /// الحد الأقصى لطول السلسلة النصية (Base64) لشعار المنشأة المضغوط والآمن للمزامنة واللقطات (~46KB).
  static const int kMaxSyncedOrgLogoBase64Chars = 64000;

  /// الحد الأقصى لطول السلسلة النصية (Base64) لصورة الصنف المتزامنة سحابياً (~235KB ثنائي كحد أقصى).
  static const int kMaxSyncedRawItemImageBase64Chars = 320000;

  /// الحد الأقصى لأبعاد نسخة النقل السحابي لصورة الصنف (مع بقاء الأصل المحلي كاملاً دون لمس).
  static const int kMaxSyncedItemImageDimension = 1280;

  /// الحد الأقصى لحجم البايتات الثنائية لنسخة النقل السحابي لصورة الصنف (~220KB).
  static const int kMaxSyncedItemImageBinaryBytes = 220000;

  /// يهيئ جذر documents مرة واحدة (تُستدعى مبكراً؛ آمنة التكرار).
  static Future<String?> ensureDocsDir() async {
    if (_docsDir != null) return _docsDir;
    try {
      _docsDir = (await getApplicationDocumentsDirectory()).path;
    } catch (e, st) {
      DiagnosticLogger.instance.recordError(
        'media.ensureDocsDir',
        e,
        stackTrace: st,
      );
      _docsDir = null; // بيئة اختبار VM بلا path_provider.
    }
    return _docsDir;
  }

  /// حقن الجذر في الاختبارات.
  static set docsDirForTesting(String? dir) => _docsDir = dir;

  /// يحوّل مساراً مطلقاً تحت documents إلى نسبي (للتخزين والمزامنة).
  /// مسار خارج documents أو جذر غير معروف يُعاد كما هو.
  static String toRelative(String absolute) {
    final root = _docsDir;
    if (root == null || root.isEmpty) return absolute;
    final norm = absolute.replaceAll('\\', '/');
    final rootNorm = root.replaceAll('\\', '/');
    if (norm.startsWith('$rootNorm/')) {
      return norm.substring(rootNorm.length + 1);
    }
    return absolute;
  }

  /// يحوّل مساراً مخزناً (نسبي جديد أو مطلق قديم) إلى مطلق للاستخدام.
  static String toAbsolute(String stored) {
    if (stored.isEmpty) return stored;
    // مطلق قديم (يبدأ بـ / أو حرف قرص ويندوز) — يُستخدم كما هو.
    if (stored.startsWith('/') ||
        RegExp(r'^[A-Za-z]:[\\/]').hasMatch(stored)) {
      return stored;
    }
    final root = _docsDir;
    if (root == null || root.isEmpty) return stored;
    return '$root/$stored';
  }

  /// تجزئة SHA-256 (hex) لملف مخزَّن (نسبي أو مطلق). تُستخدم لجلب المرفقات
  /// عبر LAN بمعرّف محتوى ثابت بدل مسار الملف. تعيد '' عند أي فشل.
  static Future<String> fileHash(String stored) async {
    if (stored.isEmpty) return '';
    try {
      final f = File(toAbsolute(stored));
      if (!await f.exists()) return '';
      final digest = await sha256.bind(f.openRead()).first;
      return digest.toString();
    } catch (e, st) {
      DiagnosticLogger.instance.recordError(
        'media.fileHash',
        e,
        stackTrace: st,
      );
      return '';
    }
  }

  /// هل الملف المخزن (نسبي أو مطلق) موجود فعلاً؟
  static bool exists(String stored) {
    if (stored.isEmpty) return false;
    try {
      return File(toAbsolute(stored)).existsSync();
    } catch (e, st) {
      DiagnosticLogger.instance.recordError(
        'media.exists',
        e,
        stackTrace: st,
      );
      return false;
    }
  }

  /// ضغط متوازن عالي الحدة للصورة (Crisp Thumbnail Resizing) ليناسب بطاقات الأصناف
  /// وشاشات Retina الحديثة (320px محلياً / 280px للمزامنة) بحجم خفيف (10–15KB).
  static Future<Uint8List> compressThumbnailBytes(
    Uint8List input, {
    int targetSize = 320,
    int maxBytes = 24576,
  }) async {
    if (input.isEmpty) return input;
    // إذا كانت الصورة مضغوطة مسبقاً بصيغة JPEG أو WebP من محرك النظام الأصلي (ImagePicker)
    // وتقع ضمن السقف المسموح، نحتفظ بها مباشرةً دون إعادة تشفيرها إلى PNG لتجنب فقدان الحدة.
    final isCompressedJpegOrWebp = (input.length >= 3 &&
            input[0] == 0xFF &&
            input[1] == 0xD8 &&
            input[2] == 0xFF) ||
        (input.length >= 12 &&
            input[0] == 0x52 &&
            input[1] == 0x49 &&
            input[2] == 0x46 &&
            input[3] == 0x46);
    if (isCompressedJpegOrWebp && input.length <= maxBytes) {
      return input;
    }
    try {
      final jpegBytes = await compute(_encodeThumbnailJpegIsolate, <String, Object>{
        'bytes': input,
        'maxDim': targetSize,
        'quality': 78,
      });
      if (jpegBytes != null && jpegBytes.isNotEmpty) {
        if (input.length <= maxBytes && input.length <= jpegBytes.length) {
          return input;
        }
        if (jpegBytes.length <= maxBytes) {
          return jpegBytes;
        }
        final fallbackDim = (targetSize * 0.75).round().clamp(160, 280);
        final tighter = await compute(_encodeThumbnailJpegIsolate, <String, Object>{
          'bytes': input,
          'maxDim': fallbackDim,
          'quality': 62,
        });
        if (tighter != null && tighter.isNotEmpty && tighter.length < jpegBytes.length) {
          return (input.length <= maxBytes && input.length < tighter.length)
              ? input
              : tighter;
        }
        return (input.length < jpegBytes.length) ? input : jpegBytes;
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError(
        'media.compressThumbnailJpeg',
        e,
        stackTrace: st,
      );
      // تراجع آمن إلى محرك dart:ui عند الحاجة أو الاحتفاظ بالأصل في بيئة الاختبار.
    }
    try {
      final resized = await _resizeAndQuantizePng(
        input,
        maxDimension: targetSize,
        quantMask: 0xFC,
      );
      if (resized != null && resized.isNotEmpty) {
        if (input.length <= maxBytes && input.length <= resized.length) {
          return input;
        }
        if (resized.length <= maxBytes) {
          return resized;
        }
        final fallbackDim = (targetSize * 0.75).round().clamp(160, 280);
        final ultra = await _resizeAndQuantizePng(
          input,
          maxDimension: fallbackDim,
          quantMask: 0xF8,
        );
        if (ultra != null && ultra.isNotEmpty && ultra.length < resized.length) {
          return (input.length <= maxBytes && input.length < ultra.length)
              ? input
              : ultra;
        }
        return (input.length < resized.length) ? input : resized;
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError(
        'media.compressThumbnailPng',
        e,
        stackTrace: st,
      );
      // في بيئة الاختبار الصامتة أو عند تعذر فك الصورة عبر dart:ui
    }
    return input;
  }

  static Future<Uint8List?> _resizeAndQuantizePng(
    Uint8List input, {
    required int maxDimension,
    required int quantMask,
  }) async {
    final codec = await ui.instantiateImageCodec(
      input,
      targetWidth: maxDimension,
      targetHeight: maxDimension,
    );
    try {
      final frame = await codec.getNextFrame();
      final img = frame.image;
      final w = img.width;
      final h = img.height;
      final rawData = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
      img.dispose();
      if (rawData == null) return null;
      final pixels = Uint8List.fromList(rawData.buffer.asUint8List());
      for (var i = 0; i + 3 < pixels.length; i += 4) {
        pixels[i] = pixels[i] & quantMask;
        pixels[i + 1] = pixels[i + 1] & quantMask;
        pixels[i + 2] = pixels[i + 2] & quantMask;
      }
      final completer = Completer<ui.Image>();
      ui.decodeImageFromPixels(
        pixels,
        w,
        h,
        ui.PixelFormat.rgba8888,
        completer.complete,
      );
      final quantizedImg = await completer.future;
      final pngData =
          await quantizedImg.toByteData(format: ui.ImageByteFormat.png);
      quantizedImg.dispose();
      return pngData?.buffer.asUint8List();
    } finally {
      codec.dispose();
    }
  }

  /// يحفظ صورة صنف مختارة بعد ضغطها بدقة عالية (320px) كملف محلي ويعيد المسار النسبي.
  static Future<String> saveCompressedItemImage(String sourcePath) async {
    final dir = await ensureDocsDir();
    if (dir == null || dir.isEmpty) return '';
    final srcFile = File(sourcePath);
    if (!await srcFile.exists()) return '';
    final raw = await srcFile.readAsBytes();
    final compressed = await compressThumbnailBytes(raw, targetSize: 320);
    final hash = sha256.convert(compressed).toString().substring(0, 16);
    final subDir = Directory('$dir/item_thumbs');
    if (!subDir.existsSync()) {
      subDir.createSync(recursive: true);
    }
    final dest = '${subDir.path}/item_$hash.jpg';
    final outFile = File(dest);
    if (!outFile.existsSync() || outFile.lengthSync() != compressed.length) {
      await outFile.writeAsBytes(compressed, flush: true);
    }
    return toRelative(dest);
  }

  /// يحوّل صورة صنف محلية إلى نص Base64 مضغوط وواضح (280px) للمزامنة السحابية بين أجهزة المجموعة.
  static Future<String> encodeThumbBase64(String storedPath) async {
    if (storedPath.trim().isEmpty) return '';
    try {
      final f = File(toAbsolute(storedPath.trim()));
      if (!f.existsSync()) return '';
      final raw = await f.readAsBytes();
      if (raw.isEmpty) return '';
      final compressed = await compressThumbnailBytes(raw, targetSize: 280);
      final b64 = base64Encode(compressed);
      if (b64.length <= kMaxSyncedThumbBase64Chars) {
        return b64;
      }
      // في حال تجاوزت السقف نادراً، نضغط بجولة احتياطية تضمن بقاءها تحت 36000 محرف
      final tighter = await compressThumbnailBytes(
        raw,
        targetSize: 200,
        maxBytes: 18432,
      );
      final tighterB64 = base64Encode(tighter);
      if (tighterB64.length <= kMaxSyncedThumbBase64Chars) {
        return tighterB64;
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError(
        'media.encodeThumbBase64',
        e,
        stackTrace: st,
      );
    }
    return '';
  }

  /// يفك ترميز Base64 للمصغّرة المستلمة من السحابة ويحفظها كملف محلي ويعيد مسارها.
  static Future<String> materializeThumbBase64(
    String rawB64, {
    String prefix = 'item',
    bool returnAbsolute = false,
  }) async {
    var clean = rawB64.trim();
    if (clean.isEmpty) return '';
    final commaIdx = clean.indexOf(',');
    if (clean.startsWith('data:') && commaIdx != -1) {
      clean = clean.substring(commaIdx + 1).trim();
    }
    try {
      final bytes = base64Decode(clean);
      if (bytes.isEmpty) return '';
      final hash = sha256.convert(bytes).toString().substring(0, 16);
      final docs = await ensureDocsDir();
      final baseDir = (docs != null && docs.isNotEmpty)
          ? '$docs/item_thumbs'
          : '${Directory.systemTemp.path}/almohaseb_thumbs';
      final dir = Directory(baseDir);
      if (!dir.existsSync()) {
        dir.createSync(recursive: true);
      }
      final file = File('${dir.path}/${prefix}_$hash.jpg');
      if (!file.existsSync() || file.lengthSync() != bytes.length) {
        await file.writeAsBytes(bytes, flush: true);
      }
      if (returnAbsolute || docs == null || docs.isEmpty) {
        return file.path;
      }
      return toRelative(file.path);
    } catch (e, st) {
      DiagnosticLogger.instance.recordError(
        'media.materializeThumbBase64',
        e,
        stackTrace: st,
      );
      return '';
    }
  }

  /// ضغط متوازن وآمن لشعار المنشأة بحيث يبقى واضحاً وصغير الحجم (< 46KB) للمزامنة واللقطات.
  static Future<Uint8List> compressOrgLogoBytes(
    Uint8List input, {
    int maxDimension = 256,
    int maxBytes = 46000,
  }) async {
    if (input.isEmpty || input.length <= maxBytes) return input;
    var best = input;
    for (final dim in <int>[maxDimension, 192, 144, 112]) {
      for (final mask in const <int>[0xFC, 0xF8, 0xF0]) {
        try {
          final resized = await _resizeAndQuantizePng(
            input,
            maxDimension: dim,
            quantMask: mask,
          );
          if (resized != null && resized.isNotEmpty) {
            if (resized.length < best.length) {
              best = resized;
            }
            if (resized.length <= maxBytes) {
              return resized;
            }
          }
        } catch (e, st) {
          DiagnosticLogger.instance.recordError(
            'media.compressOrgLogoBytes',
            e,
            stackTrace: st,
          );
        }
      }
    }
    return best;
  }

  /// ترميز شعار المنشأة إلى Base64 مضغوط وآمن للمزامنة السحابية والنسخ الاحتياطية.
  static Future<String> encodeCompactOrgLogoBase64(Uint8List rawBytes) async {
    if (rawBytes.isEmpty) return '';
    final compact = await compressOrgLogoBytes(rawBytes);
    final b64 = base64Encode(compact);
    if (b64.length <= kMaxSyncedOrgLogoBase64Chars) {
      return b64;
    }
    final tighter = await compressOrgLogoBytes(
      compact,
      maxDimension: 128,
      maxBytes: 32000,
    );
    return base64Encode(tighter);
  }

  /// تقليص سلسلة Base64 قائمة لشعار المنشأة إن تجاوزت الحد الآمن للمزامنة، مع إبقاء الشعارات الصغيرة كما هي.
  static Future<String> compactOrgLogoBase64String(String rawB64) async {
    var clean = rawB64.trim();
    if (clean.isEmpty) return '';
    final commaIdx = clean.indexOf(',');
    if (clean.startsWith('data:') && commaIdx != -1) {
      clean = clean.substring(commaIdx + 1).trim();
    }
    if (clean.length <= kMaxSyncedOrgLogoBase64Chars) {
      return clean;
    }
    try {
      final bytes = base64Decode(clean);
      if (bytes.isEmpty) return '';
      final compacted = await encodeCompactOrgLogoBase64(bytes);
      return compacted.length <= kMaxSyncedOrgLogoBase64Chars
          ? compacted
          : clean;
    } catch (e, st) {
      DiagnosticLogger.instance.recordError(
        'media.compactOrgLogoBase64String',
        e,
        stackTrace: st,
      );
      return clean;
    }
  }

  /// إنشاء/تحديث ملف شعار المنشأة المحلي في المسار المعتمد وإعادة المسار النسبي (أو المطلق).
  static Future<String> materializeOrgLogoBase64(
    String rawB64, {
    bool returnAbsolute = false,
  }) =>
      materializeThumbBase64(
        rawB64,
        prefix: 'org_icon',
        returnAbsolute: returnAbsolute,
      );

  /// حفظ صورة صنف بالحجم والجودة الأصلية **بدون ضغط** عند تفعيل مزامنة الصور السحابية.
  static Future<String> saveRawItemImage(String sourcePath) async {
    final dir = await ensureDocsDir();
    if (dir == null || dir.isEmpty) return '';
    final srcFile = File(sourcePath);
    if (!await srcFile.exists()) return '';
    final raw = await srcFile.readAsBytes();
    if (raw.isEmpty) return '';
    final hash = sha256.convert(raw).toString().substring(0, 16);
    var ext = '.jpg';
    final lower = sourcePath.toLowerCase();
    if (lower.endsWith('.png')) {
      ext = '.png';
    } else if (lower.endsWith('.webp')) {
      ext = '.webp';
    }
    final subDir = Directory('$dir/item_thumbs');
    if (!subDir.existsSync()) {
      subDir.createSync(recursive: true);
    }
    final dest = '${subDir.path}/item_raw_$hash$ext';
    final outFile = File(dest);
    if (!outFile.existsSync() || outFile.lengthSync() != raw.length) {
      await outFile.writeAsBytes(raw, flush: true);
    }
    return toRelative(dest);
  }

  /// ضغط نسخة النقل السحابي لبايتات صورة الصنف بدقة متدرجة (حتى [kMaxSyncedItemImageDimension])
  /// وبسقف [kMaxSyncedItemImageBinaryBytes] / [kMaxSyncedRawItemImageBase64Chars].
  /// يفضّل الأصل فقط إذا كان أصغر بالفعل من الناتج المضغوط وضمن الحد الآمن.
  static Future<String> encodeOptimizedSyncedItemImageBase64(
    Uint8List rawBytes,
  ) async {
    if (rawBytes.isEmpty) return '';
    final rawCanFit = rawBytes.length <= kMaxSyncedItemImageBinaryBytes;
    final rawB64 = rawCanFit ? base64Encode(rawBytes) : '';
    final rawFitsB64 =
        rawCanFit && rawB64.length <= kMaxSyncedRawItemImageBase64Chars;

    for (final dim in const <int>[
      kMaxSyncedItemImageDimension,
      1024,
      800,
      640,
      480,
      320,
      240,
      160,
    ]) {
      final resized = await compressThumbnailBytes(
        rawBytes,
        targetSize: dim,
        maxBytes: kMaxSyncedItemImageBinaryBytes,
      );
      final chosen =
          (rawFitsB64 && rawBytes.length <= resized.length)
              ? rawBytes
              : resized;
      if (chosen.isEmpty) continue;
      final b64 = identical(chosen, rawBytes) ? rawB64 : base64Encode(chosen);
      if (b64.length <= kMaxSyncedRawItemImageBase64Chars) {
        return b64;
      }
    }
    try {
      final emergency = await _resizeAndQuantizePng(
        rawBytes,
        maxDimension: 220,
        quantMask: 0xF0,
      );
      if (emergency != null && emergency.isNotEmpty) {
        final eb64 = base64Encode(emergency);
        if (eb64.length <= kMaxSyncedRawItemImageBase64Chars) {
          return eb64;
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError(
        'media.encodeOptimizedSyncedItemImageBase64.emergency',
        e,
        stackTrace: st,
      );
    }
    return '';
  }

  /// ترميز نسخة نقل سحابي مضغوطة لصورة الصنف بصيغة Base64 مع إبقاء الملف المحلي الأصلي كاملاً دون لمس.
  static Future<String> encodeRawItemImageBase64(String storedPath) async {
    if (storedPath.trim().isEmpty) return '';
    try {
      final f = File(toAbsolute(storedPath.trim()));
      if (!f.existsSync()) return '';
      final raw = await f.readAsBytes();
      return await encodeOptimizedSyncedItemImageBase64(raw);
    } catch (e, st) {
      DiagnosticLogger.instance.recordError(
        'media.encodeRawItemImageBase64',
        e,
        stackTrace: st,
      );
      return '';
    }
  }
}

