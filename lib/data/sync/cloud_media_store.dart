// عقد معماري نقي لتخزين وسائط الأصناف خارجياً (مثل Cloudflare R2) — معطّل افتراضياً.
//
// الهدف من هذا الملف تجهيز الواجهة وعزل مسارات المنشآت (Multi-Tenant Isolation)
// دون ربطه بعد بمسار المزامنة الحية أو إضافة أي أسرار أو تبعيات خارجية.
library;

import 'dart:typed_data';

/// مزوّد التخزين السحابي الخارجي لوسائط الأصناف.
enum CloudMediaProvider { disabled, cloudflareR2 }

/// إعدادات التخزين السحابي الخارجي للوسائط (خالية تماماً من الأسرار والمفاتيح).
class CloudMediaConfig {
  const CloudMediaConfig({
    this.provider = CloudMediaProvider.disabled,
    this.publicBaseUrl = '',
    this.bucketName = '',
  });

  final CloudMediaProvider provider;
  final String publicBaseUrl;
  final String bucketName;

  bool get isEnabled =>
      provider != CloudMediaProvider.disabled &&
      publicBaseUrl.trim().isNotEmpty &&
      bucketName.trim().isNotEmpty;
}

/// نتيجة رفع صورة صنف إلى التخزين الخارجي.
class CloudMediaUploadResult {
  const CloudMediaUploadResult({
    required this.objectKey,
    required this.publicUrl,
    required this.contentType,
    required this.sizeBytes,
  });

  final String objectKey;
  final String publicUrl;
  final String contentType;
  final int sizeBytes;
}

/// الواجهة الموحدة لمخزن الوسائط الخارجي القابل للاستبدال مستقبلاً.
abstract interface class CloudMediaStore {
  bool get isConfigured;

  Future<CloudMediaUploadResult?> putItemImage({
    required String workspaceId,
    required String itemId,
    required Uint8List bytes,
    required String contentType,
    required String contentHash,
  });

  Future<bool> deleteItemImage({required String objectKey});

  String? resolvePublicUrl(String objectKey);
}

/// التنفيذ الافتراضي المعطّل بأمان تام لحين تفعيل التخزين الخارجي بعد الاختبار الميداني.
class DisabledCloudMediaStore implements CloudMediaStore {
  const DisabledCloudMediaStore();

  @override
  bool get isConfigured => false;

  @override
  Future<CloudMediaUploadResult?> putItemImage({
    required String workspaceId,
    required String itemId,
    required Uint8List bytes,
    required String contentType,
    required String contentHash,
  }) async =>
      null;

  @override
  Future<bool> deleteItemImage({required String objectKey}) async => false;

  @override
  String? resolvePublicUrl(String objectKey) => null;
}

final RegExp _unsafeSegmentChars = RegExp(r'[^a-zA-Z0-9_-]');

String _sanitizeKeySegment(String raw) =>
    raw.trim().replaceAll(_unsafeSegmentChars, '');

/// يبني مفتاح كائن معزولاً صراحةً لكل منشأة مع منع أي محاولة path traversal.
String buildItemImageObjectKey({
  required String workspaceId,
  required String itemId,
  required String contentHash,
  String extension = 'jpg',
}) {
  final cleanWorkspaceId = _sanitizeKeySegment(workspaceId);
  if (cleanWorkspaceId.isEmpty) {
    throw ArgumentError.value(
      workspaceId,
      'workspaceId',
      'معرّف المنشأة فارغ أو غير صالح بعد التنظيف.',
    );
  }
  final cleanItemId = _sanitizeKeySegment(itemId);
  if (cleanItemId.isEmpty) {
    throw ArgumentError.value(
      itemId,
      'itemId',
      'معرّف الصنف فارغ أو غير صالح بعد التنظيف.',
    );
  }
  final cleanHash = _sanitizeKeySegment(contentHash);
  if (cleanHash.isEmpty) {
    throw ArgumentError.value(
      contentHash,
      'contentHash',
      'بصمة المحتوى فارغة أو غير صالحة بعد التنظيف.',
    );
  }
  final strippedExt = extension.trim().replaceFirst(RegExp(r'^\.+'), '');
  final cleanExt = _sanitizeKeySegment(strippedExt).toLowerCase();
  final resolvedExt = cleanExt.isEmpty ? 'jpg' : cleanExt;
  return 'workspaces/$cleanWorkspaceId/items/$cleanItemId/$cleanHash.$resolvedExt';
}

/// يبني رابطاً عاماً آمناً عبر HTTPS فقط وضمن بادئة `workspaces/` بدون `..`.
String? resolveCloudMediaPublicUrl({
  required String publicBaseUrl,
  required String objectKey,
}) {
  final trimmedBase = publicBaseUrl.trim();
  if (trimmedBase.isEmpty) return null;
  if (!trimmedBase.toLowerCase().startsWith('https://')) return null;
  final baseUri = Uri.tryParse(trimmedBase);
  if (baseUri == null || baseUri.scheme != 'https' || baseUri.host.isEmpty) {
    return null;
  }

  final rawKey = objectKey.trim();
  if (rawKey.isEmpty || rawKey.contains('..') || rawKey.contains('\\')) {
    return null;
  }
  final normalizedKey = rawKey
      .replaceFirst(RegExp(r'^/+'), '')
      .replaceAll(RegExp(r'/+'), '/');
  if (!normalizedKey.startsWith('workspaces/') ||
      normalizedKey.length <= 'workspaces/'.length ||
      normalizedKey.contains('..')) {
    return null;
  }

  final normalizedBase = trimmedBase.replaceAll(RegExp(r'/+$'), '');
  return '$normalizedBase/$normalizedKey';
}
