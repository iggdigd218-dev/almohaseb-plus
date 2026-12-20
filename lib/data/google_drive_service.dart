import 'dart:convert';
import 'dart:io' as io;

import 'package:google_sign_in/google_sign_in.dart';
import 'package:http/http.dart' as http;

import 'sync/google_auth_service.dart'
    show createUnifiedGoogleSignIn, kDriveGoogleScopes;

/// معلومات تعريفية للحساب المرتبط فقط.
class GoogleAccountInfo {
  final String id;
  final String email;
  final String? displayName;
  final String? photoUrl;

  const GoogleAccountInfo({
    required this.id,
    required this.email,
    this.displayName,
    this.photoUrl,
  });
}

/// بيانات نسخة محفوظة في Drive.
class GoogleDriveBackupInfo {
  final String id;
  final String name;
  final DateTime? modifiedTime;
  final int? sizeBytes;
  final String workspaceId;
  final String storeName;

  const GoogleDriveBackupInfo({
    this.id = '',
    required this.name,
    this.modifiedTime,
    this.sizeBytes,
    this.workspaceId = '',
    this.storeName = '',
  });

  String get sizeLabel {
    final size = sizeBytes;
    if (size == null || size <= 0) return '';
    if (size < 1024) return '$size B';
    if (size < 1024 * 1024) {
      return '${(size / 1024).toStringAsFixed(1)} KB';
    }
    return '${(size / (1024 * 1024)).toStringAsFixed(2)} MB';
  }
}

class GoogleDriveException implements Exception {
  final String message;
  const GoogleDriveException(this.message);

  @override
  String toString() => message;
}

class GoogleDriveBackupNotFoundException extends GoogleDriveException {
  const GoogleDriveBackupNotFoundException()
      : super('لا توجد نسخة احتياطية لتطبيق المحاسب في حساب Google المرتبط.');
}

class _DriveFile {
  final String id;
  final String name;
  final DateTime? modifiedTime;
  final int? sizeBytes;
  final String workspaceId;
  final String storeName;

  const _DriveFile({
    required this.id,
    required this.name,
    this.modifiedTime,
    this.sizeBytes,
    this.workspaceId = '',
    this.storeName = '',
  });

  GoogleDriveBackupInfo toPublicInfo() => GoogleDriveBackupInfo(
        id: id,
        name: name,
        modifiedTime: modifiedTime,
        sizeBytes: sizeBytes,
        workspaceId: workspaceId,
        storeName: storeName,
      );
}

/// عميل Google Sign-In و Google Drive.
class GoogleDriveService {
  GoogleDriveService._();
  static final GoogleDriveService instance = GoogleDriveService._();

  static const String backupFileName = 'nexora-backup-latest.nexora';
  static const List<String> appBackupPrefixes = <String>[
    'Almohaseb_',
    'MyAccounts_',
    'nexora-',
    'Nexora_',
    'backup_',
  ];
  static const String _driveHost = 'www.googleapis.com';
  static const String _driveBasePath = '/drive/v3';
  static const String _uploadBasePath = '/upload/drive/v3';
  static const String _mimeType = 'application/octet-stream';
  static const String _fileFields =
      'id,name,mimeType,modifiedTime,size,appProperties';

  /// خطافات اختبارية لواجهة استعراض النسخ (Drive Backup Picker).
  Future<List<GoogleDriveBackupInfo>> Function()? debugListBackupsOverride;
  Future<io.File> Function(
    String fileId,
    io.File target,
  )? debugDownloadBackupByIdOverride;

  /// التحقق مما إذا كان اسم الملف يطابق بادئة نسخ التطبيق.
  static bool matchesAppBackupPrefix(String fileName) {
    final trimmed = fileName.trim();
    if (trimmed.isEmpty) return false;
    final lower = trimmed.toLowerCase();
    if (lower.endsWith('.nexora')) return true;
    for (final prefix in appBackupPrefixes) {
      if (lower.startsWith(prefix.toLowerCase())) return true;
    }
    return false;
  }

  /// توليد اسم نسخة احتياطية قياسي لـ Google Drive مع التاريخ والوقت بدقة:
  /// مثل: `MyAccounts_Auto_V2_11-Oct-2026 07:38:25.nexora`
  static String formatDriveBackupFileName({
    bool auto = false,
    DateTime? timestamp,
  }) {
    final dt = (timestamp ?? DateTime.now()).toLocal();
    const months = <String>[
      'Jan',
      'Feb',
      'Mar',
      'Apr',
      'May',
      'Jun',
      'Jul',
      'Aug',
      'Sep',
      'Oct',
      'Nov',
      'Dec',
    ];
    String two(int n) => n.toString().padLeft(2, '0');
    final day = two(dt.day);
    final mon = months[(dt.month - 1).clamp(0, 11)];
    final year = dt.year;
    final time = '${two(dt.hour)}:${two(dt.minute)}:${two(dt.second)}';
    final kind = auto ? 'Auto' : 'Backup';
    return 'Almohaseb_${kind}_V2_$day-$mon-$year $time.nexora';
  }

  // (SSO) لا مثال GoogleSignIn خاص بهذه الخدمة ولا معرّف عميل منفصل:
  // تستخدم المثال الموحّد الوحيد في التطبيق، فتُمنح صلاحية النسخ
  // (drive.appdata) ضمن تسجيل الدخول الأساسي نفسه — تسجيل واحد
  // يفعّل المزامنة والنسخ الاحتياطي معاً.
  GoogleSignIn? _signInCached;
  bool _signInResolved = false;
  GoogleSignIn? get _signIn {
    if (_signInResolved) return _signInCached;
    _signInResolved = true;
    return _signInCached = createUnifiedGoogleSignIn(forDrive: true);
  }

  /// يستعيد جلسة Google السابقة بصمت إن كانت موجودة.
  Future<GoogleAccountInfo?> restoreSession() async {
    try {
      final signIn = _signIn;
      if (signIn == null) return null;
      final account = signIn.currentUser ??
          await signIn.signInSilently(suppressErrors: true);
      return account == null ? null : _toAccountInfo(account);
    } catch (e) {
      return null;
    }
  }

  /// يفتح OAuth للمستخدم عند الحاجة، ثم يعيد بيانات الحساب التعريفية فقط.
  Future<GoogleAccountInfo?> signIn({bool forceAccountPicker = false}) async {
    try {
      final signIn = _signIn;
      if (signIn == null) {
        throw const GoogleDriveException(
          'تسجيل الدخول إلى Google غير متاح على هذا الجهاز (سطح المكتب). استخدم خيار الرفع عبر تطبيق Drive.',
        );
      }
      if (forceAccountPicker) {
        try {
          await signIn.signOut();
        } catch (_) {}
      }
      final account = forceAccountPicker
          ? await signIn.signIn()
          : (signIn.currentUser ?? await signIn.signIn());
      return account == null ? null : _toAccountInfo(account);
    } catch (e) {
      final str = e.toString();
      if (str.contains('10') ||
          str.contains('DEVELOPER_ERROR') ||
          str.contains('sign_in_failed')) {
        throw const GoogleDriveException(
          'تعذّر تسجيل الدخول التلقائي عبر Google Sign-In المباشر. يمكنك استخدام خيار "رفع إلى Google Drive عبر تطبيق Drive" في الأسفل.',
        );
      }
      throw GoogleDriveException('تعذّر ربط حساب Google: $e');
    }
  }

  /// تسجيل خروج محلي من جلسة Google.
  Future<void> signOut() async {
    try {
      await _signIn?.signOut();
    } catch (e) {
      throw GoogleDriveException('تعذّر تسجيل الخروج من Google: $e');
    }
  }

  /// فصل الحساب وإلغاء المنح السابقة.
  Future<void> disconnect() async {
    try {
      await _signIn?.disconnect();
    } catch (e) {
      throw GoogleDriveException('تعذّر فصل حساب Google: $e');
    }
  }

  static const int maxDriveBackupsPerWorkspace = 5;

  List<GoogleDriveBackupInfo> _scopeBackupsForWorkspace(
    List<GoogleDriveBackupInfo> items,
    String? workspaceId,
  ) {
    final target = workspaceId?.trim() ?? '';
    if (target.isEmpty || target == 'default') return items;
    final matching = <GoogleDriveBackupInfo>[];
    final legacy = <GoogleDriveBackupInfo>[];
    for (final b in items) {
      final bWs = b.workspaceId.trim();
      if (bWs == target) {
        matching.add(b);
      } else if (bWs.isEmpty) {
        // التوافق الخلفي: النسخ القديمة التي لم تُوسَم بمعرف منشأة تبقى متاحة
        legacy.add(b);
      }
      // أما النسخ الموسومة صراحة لمعرف منشأة أخرى فتُستبعد لمنع التداخل
    }
    return [...matching, ...legacy];
  }

  Future<GoogleDriveBackupInfo?> latestBackup({String? workspaceId}) async {
    if (debugListBackupsOverride != null) {
      final list = _scopeBackupsForWorkspace(
        await debugListBackupsOverride!(),
        workspaceId,
      );
      return list.isEmpty ? null : list.first;
    }
    return _withDrive((client, headers) async {
      final files = await _listMatchingBackups(client, headers, pageSize: 25);
      final scoped = _scopeBackupsForWorkspace(
        files.map((f) => f.toPublicInfo()).toList(),
        workspaceId,
      );
      if (scoped.isNotEmpty) return scoped.first;
      final file = await _findBackup(client, headers);
      return file?.toPublicInfo();
    });
  }

  /// جلب قائمة النسخ الاحتياطية الحديثة المطابقة لبادئة التطبيق من Google Drive
  /// مرتبة من الأحدث إلى الأقدم لعرضها في نافذة الاستعراض المدمجة (Drive Backup Picker).
  Future<List<GoogleDriveBackupInfo>> listBackups({
    int pageSize = 50,
    String? workspaceId,
  }) async {
    if (debugListBackupsOverride != null) {
      final list = await debugListBackupsOverride!();
      final filtered = list
          .where((item) => matchesAppBackupPrefix(item.name))
          .toList();
      return _scopeBackupsForWorkspace(filtered, workspaceId);
    }
    return _withDrive((client, headers) async {
      final files =
          await _listMatchingBackups(client, headers, pageSize: pageSize);
      return _scopeBackupsForWorkspace(
        files.map((f) => f.toPublicInfo()).toList(),
        workspaceId,
      );
    });
  }

  /// يرفع نسخة احتياطية جديدة باسم مؤرخ دقيق (أو يحدّث النسخة) على Google Drive
  /// مع ربطها بالمنشأة وتدوير النسخ القديمة للمنشأة للاحتفاظ بأحدث 5 نسخ.
  Future<GoogleDriveBackupInfo> uploadLatest(
    io.File localFile, {
    bool auto = false,
    String? customFileName,
    String? workspaceId,
    String? storeName,
  }) async {
    if (!await localFile.exists()) {
      throw const GoogleDriveException('ملف النسخة المحلي غير موجود.');
    }
    final bytes = await localFile.readAsBytes();
    final targetName =
        customFileName ?? formatDriveBackupFileName(auto: auto);
    final cleanWs = workspaceId?.trim() ?? '';
    final cleanStore = storeName?.trim() ?? '';
    return _withDrive((client, headers) async {
      String? newlyCreatedId;
      try {
        final created = await _createMetadata(
          client,
          headers,
          fileName: targetName,
          workspaceId: cleanWs,
          storeName: cleanStore,
        );
        newlyCreatedId = created.id;
        final updated = await _uploadContent(client, headers, created, bytes);
        if (cleanWs.isNotEmpty && cleanWs != 'default') {
          await _pruneWorkspaceBackups(client, headers, workspaceId: cleanWs);
        }
        return updated.toPublicInfo();
      } catch (_) {
        if (newlyCreatedId != null) {
          try {
            await client.delete(
              _fileUri('/files/$newlyCreatedId'),
              headers: headers,
            );
          } catch (_) {}
        }
        rethrow;
      }
    });
  }

  Future<void> _pruneWorkspaceBackups(
    http.Client client,
    Map<String, String> headers, {
    required String workspaceId,
  }) async {
    try {
      final all = await _listMatchingBackups(client, headers, pageSize: 50);
      final sameWorkspace = all
          .where((f) => f.workspaceId.trim() == workspaceId.trim())
          .toList();
      if (sameWorkspace.length <= maxDriveBackupsPerWorkspace) return;
      for (final old in sameWorkspace.skip(maxDriveBackupsPerWorkspace)) {
        try {
          await client.delete(
            _fileUri('/files/${Uri.encodeComponent(old.id)}'),
            headers: headers,
          );
        } catch (_) {}
      }
    } catch (_) {}
  }

  /// يرفع ملف نسخة احتياطية باسم مخصص أو مؤرخ إلى Google Drive.
  Future<GoogleDriveBackupInfo> uploadBackupFile(
    io.File localFile, {
    String? fileName,
    bool auto = false,
    String? workspaceId,
    String? storeName,
  }) =>
      uploadLatest(
        localFile,
        auto: auto,
        customFileName: fileName,
        workspaceId: workspaceId,
        storeName: storeName,
      );

  /// ينزّل نسخة محددة بمعرّفها (أو أحدث نسخة إن كان المعرّف فارغاً) إلى ملف مؤقت.
  Future<GoogleDriveBackupInfo> downloadBackupById(
    String fileId,
    io.File target,
  ) async {
    if (debugDownloadBackupByIdOverride != null) {
      final f = await debugDownloadBackupByIdOverride!(fileId, target);
      return GoogleDriveBackupInfo(
        id: fileId,
        name: f.uri.pathSegments.isNotEmpty
            ? f.uri.pathSegments.last
            : backupFileName,
        modifiedTime: DateTime.now(),
        sizeBytes: f.existsSync() ? f.lengthSync() : 0,
      );
    }
    if (fileId.trim().isEmpty) {
      return downloadLatestTo(target);
    }
    return _withDrive((client, headers) async {
      final response = await client.get(
        _fileUri('/files/${Uri.encodeComponent(fileId)}', {'alt': 'media'}),
        headers: headers,
      );
      _ensureSuccess(response, 'تنزيل النسخة');
      final parent = target.parent;
      if (!await parent.exists()) await parent.create(recursive: true);
      await target.writeAsBytes(response.bodyBytes, flush: true);
      return GoogleDriveBackupInfo(
        id: fileId,
        name: target.uri.pathSegments.isNotEmpty
            ? target.uri.pathSegments.last
            : backupFileName,
        modifiedTime: DateTime.now(),
        sizeBytes: response.bodyBytes.length,
      );
    });
  }

  /// ينزّل أحدث نسخة إلى ملف مؤقت يحدده المستدعي.
  Future<GoogleDriveBackupInfo> downloadLatestTo(io.File target) async {
    if (debugDownloadBackupByIdOverride != null) {
      final f = await debugDownloadBackupByIdOverride!('', target);
      return GoogleDriveBackupInfo(
        id: '',
        name: f.uri.pathSegments.isNotEmpty
            ? f.uri.pathSegments.last
            : backupFileName,
        modifiedTime: DateTime.now(),
        sizeBytes: f.existsSync() ? f.lengthSync() : 0,
      );
    }
    return _withDrive((client, headers) async {
      final files = await _listMatchingBackups(client, headers, pageSize: 5);
      final file =
          files.isNotEmpty ? files.first : await _findBackup(client, headers);
      if (file == null) throw const GoogleDriveBackupNotFoundException();
      final response = await client.get(
        _fileUri('/files/${Uri.encodeComponent(file.id)}', {'alt': 'media'}),
        headers: headers,
      );
      _ensureSuccess(response, 'تنزيل النسخة');
      final parent = target.parent;
      if (!await parent.exists()) await parent.create(recursive: true);
      await target.writeAsBytes(response.bodyBytes, flush: true);
      return file.toPublicInfo();
    });
  }

  Future<List<_DriveFile>> _listMatchingBackups(
    http.Client client,
    Map<String, String> headers, {
    int pageSize = 50,
  }) async {
    final byId = <String, _DriveFile>{};
    const query =
        "(name contains 'Almohaseb_' or name contains 'MyAccounts_' or name contains 'nexora' or name contains 'Nexora' or name contains 'backup_') and trashed = false";

    var query1Succeeded = false;
    GoogleDriveException? query1Err;
    GoogleDriveException? query2Err;

    // 1. البحث في مجلد التطبيق appDataFolder
    try {
      final response = await client.get(
        _fileUri('/files', {
          'spaces': 'appDataFolder',
          'q': query,
          'orderBy': 'modifiedTime desc',
          'pageSize': '$pageSize',
          'fields': 'files($_fileFields)',
        }),
        headers: headers,
      );
      if (response.statusCode == 401 || response.statusCode == 403) {
        _ensureSuccess(response, 'استعراض النسخ الاحتياطية (appDataFolder)');
      }
      if (response.statusCode >= 200 && response.statusCode < 300) {
        query1Succeeded = true;
        final decoded = jsonDecode(response.body);
        if (decoded is Map && decoded['files'] is List) {
          for (final raw in (decoded['files'] as List)) {
            if (raw is Map && raw['id'] is String) {
              final f = _driveFileFromJson(raw);
              if (matchesAppBackupPrefix(f.name)) {
                byId[f.id] = f;
              }
            }
          }
        }
      }
    } on GoogleDriveException catch (e) {
      query1Err = e;
    } catch (_) {}

    // 2. البحث في المساحة العادية لـ Drive (فشل 403 هنا لا يُلغي نتائج appDataFolder الصالحة)
    try {
      final response = await client.get(
        _fileUri('/files', {
          'q': query,
          'orderBy': 'modifiedTime desc',
          'pageSize': '$pageSize',
          'fields': 'files($_fileFields)',
        }),
        headers: headers,
      );
      if (response.statusCode == 401 || response.statusCode == 403) {
        _ensureSuccess(response, 'استعراض النسخ الاحتياطية');
      }
      if (response.statusCode >= 200 && response.statusCode < 300) {
        final decoded = jsonDecode(response.body);
        if (decoded is Map && decoded['files'] is List) {
          for (final raw in (decoded['files'] as List)) {
            if (raw is Map && raw['id'] is String) {
              final f = _driveFileFromJson(raw);
              if (matchesAppBackupPrefix(f.name)) {
                byId.putIfAbsent(f.id, () => f);
              }
            }
          }
        }
      }
    } on GoogleDriveException catch (e) {
      query2Err = e;
    } catch (_) {}

    if (!query1Succeeded && byId.isEmpty) {
      final fatal = query1Err ?? query2Err;
      if (fatal != null) throw fatal;
    }

    final sorted = byId.values.toList()
      ..sort((a, b) {
        final ta = a.modifiedTime ?? DateTime.fromMillisecondsSinceEpoch(0);
        final tb = b.modifiedTime ?? DateTime.fromMillisecondsSinceEpoch(0);
        return tb.compareTo(ta);
      });
    return sorted;
  }

  Future<_DriveFile?> _findBackup(
    http.Client client,
    Map<String, String> headers,
  ) async {
    var query1Succeeded = false;
    GoogleDriveException? query1Err;
    GoogleDriveException? query2Err;

    // 1. البحث في مجلد التطبيق appDataFolder
    try {
      final response = await client.get(
        _fileUri('/files', {
          'spaces': 'appDataFolder',
          'q': "name = '$backupFileName' and trashed = false",
          'orderBy': 'modifiedTime desc',
          'pageSize': '10',
          'fields': 'files($_fileFields)',
        }),
        headers: headers,
      );
      if (response.statusCode == 401 || response.statusCode == 403) {
        _ensureSuccess(response, 'البحث عن النسخة الاحتياطية (appDataFolder)');
      }
      if (response.statusCode >= 200 && response.statusCode < 300) {
        query1Succeeded = true;
        final decoded = jsonDecode(response.body);
        if (decoded is Map &&
            decoded['files'] is List &&
            (decoded['files'] as List).isNotEmpty) {
          final first = (decoded['files'] as List).first;
          if (first is Map && first['id'] is String) {
            return _driveFileFromJson(first);
          }
        }
      }
    } on GoogleDriveException catch (e) {
      query1Err = e;
    } catch (_) {}

    // 2. البحث العام في المساحة العادية للـ Drive
    try {
      final response = await client.get(
        _fileUri('/files', {
          'q': "name = '$backupFileName' and trashed = false",
          'orderBy': 'modifiedTime desc',
          'pageSize': '10',
          'fields': 'files($_fileFields)',
        }),
        headers: headers,
      );
      if (response.statusCode == 401 || response.statusCode == 403) {
        _ensureSuccess(response, 'البحث عن النسخة الاحتياطية');
      }
      if (response.statusCode >= 200 && response.statusCode < 300) {
        final decoded = jsonDecode(response.body);
        if (decoded is Map &&
            decoded['files'] is List &&
            (decoded['files'] as List).isNotEmpty) {
          final first = (decoded['files'] as List).first;
          if (first is Map && first['id'] is String) {
            return _driveFileFromJson(first);
          }
        }
        return null;
      }
    } on GoogleDriveException catch (e) {
      query2Err = e;
    } catch (_) {}

    if (!query1Succeeded) {
      final fatal = query1Err ?? query2Err;
      if (fatal != null) throw fatal;
    }

    return null;
  }

  Future<_DriveFile> _createMetadata(
    http.Client client,
    Map<String, String> headers, {
    String fileName = backupFileName,
    String workspaceId = '',
    String storeName = '',
  }) async {
    final appProps = <String, String>{
      'app': 'nexora',
      if (workspaceId.trim().isNotEmpty) 'workspaceId': workspaceId.trim(),
      if (storeName.trim().isNotEmpty) 'storeName': storeName.trim(),
    };
    // محاولة الإنشاء داخل appDataFolder أولاً
    var response = await client.post(
      _fileUri('/files', {'fields': _fileFields}),
      headers: {...headers, 'Content-Type': 'application/json; charset=utf-8'},
      body: jsonEncode({
        'name': fileName,
        'mimeType': _mimeType,
        'parents': ['appDataFolder'],
        'appProperties': appProps,
      }),
    );

    if (response.statusCode < 200 || response.statusCode >= 300) {
      // إنشاء بدون تحديد مجلد خاص
      response = await client.post(
        _fileUri('/files', {'fields': _fileFields}),
        headers: {
          ...headers,
          'Content-Type': 'application/json; charset=utf-8',
        },
        body: jsonEncode({
          'name': fileName,
          'mimeType': _mimeType,
          'appProperties': appProps,
        }),
      );
    }

    _ensureSuccess(response, 'إنشاء ملف النسخة');
    return _parseFileResponse(response, 'إنشاء ملف النسخة');
  }

  Future<_DriveFile> _uploadContent(
    http.Client client,
    Map<String, String> headers,
    _DriveFile file,
    List<int> bytes,
  ) async {
    final response = await client.patch(
      _fileUri(
          '/files/${Uri.encodeComponent(file.id)}',
          {
            'uploadType': 'media',
            'fields': _fileFields,
          },
          true),
      headers: {...headers, 'Content-Type': _mimeType},
      body: bytes,
    );
    _ensureSuccess(response, 'رفع محتوى النسخة');
    return _parseFileResponse(response, 'رفع محتوى النسخة');
  }

  _DriveFile _parseFileResponse(http.Response response, String operation) {
    final decoded = jsonDecode(response.body);
    if (decoded is! Map || decoded['id'] is! String) {
      throw GoogleDriveException(
        'استجابة Google Drive غير صالحة بعد $operation.',
      );
    }
    return _driveFileFromJson(decoded);
  }

  _DriveFile _driveFileFromJson(Map<dynamic, dynamic> json) {
    final id = json['id'];
    if (id is! String || id.isEmpty) {
      throw const GoogleDriveException('معرّف ملف Google Drive مفقود.');
    }
    final modified = json['modifiedTime'];
    final props = json['appProperties'];
    var wsId = '';
    var store = '';
    if (props is Map) {
      wsId = '${props['workspaceId'] ?? props['workspace_id'] ?? ''}'.trim();
      store = '${props['storeName'] ?? props['store_name'] ?? ''}'.trim();
    }
    return _DriveFile(
      id: id,
      name: json['name'] is String ? json['name'] as String : backupFileName,
      modifiedTime:
          modified is String ? DateTime.tryParse(modified)?.toLocal() : null,
      sizeBytes: int.tryParse('${json['size'] ?? ''}'),
      workspaceId: wsId,
      storeName: store,
    );
  }

  Future<T> _withDrive<T>(
    Future<T> Function(http.Client client, Map<String, String> headers)
        operation,
  ) async {
    final signIn = _signIn;
    GoogleSignInAccount? account = signIn?.currentUser;
    account ??= await signIn?.signInSilently(suppressErrors: true);
    if (account == null) {
      throw const GoogleDriveException(
        'تسجيل الدخول إلى Google غير متاح على هذا الجهاز.',
      );
    }
    final signedIn = account;
    var headers = await signedIn.authHeaders;
    final client = http.Client();
    try {
      try {
        return await operation(client, headers);
      } catch (e) {
        final errStr = e.toString().toLowerCase();
        // عند حدوث خطأ 401 أو 403 أو نقص صلاحيات Drive (Scopes)
        if (errStr.contains('401') ||
            errStr.contains('403') ||
            errStr.contains('scope') ||
            errStr.contains('permission') ||
            errStr.contains('access_token_scope_insufficient') ||
            errStr.contains('insufficientpermissions')) {
          // محاولة طلب صلاحية Drive بشكل تفاعلي من Google وتصفية الكاش لتوليد توكن محدث
          bool granted = false;
          try {
            granted = await signIn?.requestScopes(kDriveGoogleScopes) ?? false;
          } catch (_) {}
          if (granted) {
            try {
              await signedIn.clearAuthCache().timeout(const Duration(seconds: 3));
            } catch (_) {}
            headers = await signedIn.authHeaders;
            return await operation(client, headers);
          }
          throw const GoogleDriveException(
            'لم يتم منح إذن الوصول إلى مساحة Google Drive لحفظ النسخ السحابية. يرجى الموافقة على منح الصلاحية، أو استخدام خيار "رفع إلى تطبيق Google Drive" في الأسفل.',
          );
        }
        rethrow;
      }
    } on GoogleDriveException {
      rethrow;
    } catch (e) {
      throw GoogleDriveException('تعذّرت عملية Google Drive: $e');
    } finally {
      client.close();
    }
  }

  Uri _fileUri(String path, [Map<String, String>? query, bool upload = false]) {
    final base = upload ? _uploadBasePath : _driveBasePath;
    return Uri.https(_driveHost, '$base$path', query);
  }

  void _ensureSuccess(http.Response response, String operation) {
    if (response.statusCode >= 200 && response.statusCode < 300) return;
    var detail = response.body.trim();
    if (detail.length > 300) detail = '${detail.substring(0, 300)}…';
    throw GoogleDriveException(
      'Google Drive: $operation فشل (HTTP ${response.statusCode})${detail.isEmpty ? '' : ': $detail'}',
    );
  }

  GoogleAccountInfo _toAccountInfo(GoogleSignInAccount account) =>
      GoogleAccountInfo(
        id: account.id,
        email: account.email,
        displayName: account.displayName,
        photoUrl: account.photoUrl,
      );
}
