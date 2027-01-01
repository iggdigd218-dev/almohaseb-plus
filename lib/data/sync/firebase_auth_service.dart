// (معمارية حساب Google) مصادقة Firebase عبر REST — بدون SDK إضافي.
//
// google_sign_in يجلب idToken من حساب Google، وهذه الخدمة تبادله مع
// Firebase Identity Toolkit (accounts:signInWithIdp) فيصدر uid الرسمي
// نفسه الذي تصدره حزمة firebase_auth تماماً — فيصبح هوية المؤسسة
// الدائمة عبر الأجهزة: مساحة العمل WS-{uid} والترخيص مربوطان به.
//
// Offline-First: الجلسة تُحفظ محلياً (settings) بعد أول دخول ناجح —
// التطبيق يعمل كاملاً بلا إنترنت ولا يُطلب تسجيل الدخول في كل مرة.
import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/auth_config.dart';
import '../../core/database.dart';
import '../../core/device_names.dart';
import '../../core/diagnostic_logger.dart';
import '../../core/token_cipher.dart';
import '../repository.dart';
import 'device_id.dart';
import 'google_auth_service.dart';

enum _AnonRefreshOutcome { ok, transientFailure, permanentFailure }

/// واجهة متوافقة مع `FirebaseAuth.instance.signOut()` لإنهاء جلسة Firebase Auth بالكامل.
class FirebaseAuth {
  FirebaseAuth._();
  static final FirebaseAuth instance = FirebaseAuth._();

  Future<void> signOut([Repo? repo]) async {
    await FirebaseAuthRest.signOut(repo);
  }
}

class FirebaseAccount {
  final String uid; // localId — معرف المستخدم الرسمي في Firebase
  final String email;
  final String displayName;

  /// توكن الهوية **الصادر عن Firebase** بعد الاستبدال (`accounts:signInWithIdp`).
  /// ⚠️ ليس توكن Google الخام: إرسال الخام في `?auth=` ترفضه RTDB بـ 401.
  final String idToken;
  final String refreshToken;
  final int expiresInSeconds;

  const FirebaseAccount({
    required this.uid,
    required this.email,
    this.displayName = '',
    this.idToken = '',
    this.refreshToken = '',
    this.expiresInSeconds = 0,
  });
}

class FirebaseAuthRest {
  FirebaseAuthRest._();

  static const uidKey = 'account.uid';
  static const emailKey = 'account.email';
  static const nameKey = 'account.name';
  static const lastOwnerEmailKey = 'account.lastOwnerEmail';
  static const lastOwnerUidKey = 'account.lastOwnerUid';

  // مفاتيح الجلسة في SharedPreferences لعزل المنشآت وتطهير الجلسة عند الخروج
  static const prefsWorkspaceIdKey = 'current_workspace_id';
  static const prefsUserRoleKey = 'user_role';
  static const prefsBusinessNameKey = 'business_name';
  static const prefsOwnerEmailKey = 'owner_email';
  static const prefsOwnerUidKey = 'owner_uid';
  static const prefsUserNameKey = 'user_display_name';
  static const prefsWorkspacesListKey = 'saved_workspaces_list';
  static const prefsLoggedOutKey = 'auth_logged_out';

  /// حفظ بيانات المنشأة النشطة والجلسة في SharedPreferences
  static Future<void> saveWorkspaceSessionPrefs({
    required String workspaceId,
    required String ownerEmail,
    String businessName = '',
    String userRole = 'admin',
    String ownerUid = '',
    String displayName = '',
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (workspaceId.trim().isNotEmpty && workspaceId.trim() != 'default') {
        await prefs.setString(prefsWorkspaceIdKey, workspaceId.trim());
      }
      if (ownerEmail.trim().isNotEmpty) {
        await prefs.setString(
            prefsOwnerEmailKey, ownerEmail.trim().toLowerCase());
      }
      if (businessName.trim().isNotEmpty) {
        await prefs.setString(prefsBusinessNameKey, businessName.trim());
      }
      if (userRole.trim().isNotEmpty) {
        await prefs.setString(prefsUserRoleKey, userRole.trim());
      }
      if (ownerUid.trim().isNotEmpty) {
        await prefs.setString(prefsOwnerUidKey, ownerUid.trim());
      }
      if (displayName.trim().isNotEmpty) {
        await prefs.setString(prefsUserNameKey, displayName.trim());
      }
      await prefs.setBool(prefsLoggedOutKey, false);
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('firebase_auth.L108', e, stackTrace: st);
    }
  }

  /// تصفير ومسح كافة بيانات الجلسة والمنشأة النشطة من SharedPreferences
  /// (مع الاحتفاظ بسجل المنشآت المحفوظة على الجهاز `prefsWorkspacesListKey` لعدم ضياع المنشآت المحلية عند التبديل).
  static Future<void> purgeAllSessionPrefs({bool clearWorkspacesList = false}) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      for (final k in <String>[
        prefsWorkspaceIdKey,
        prefsUserRoleKey,
        prefsBusinessNameKey,
        prefsOwnerEmailKey,
        prefsOwnerUidKey,
        prefsUserNameKey,
        if (clearWorkspacesList) prefsWorkspacesListKey,
        'sync.workspaceId',
        'account.email',
        'account.uid',
        'account.name',
        'account.idToken',
        'account.refreshToken',
        'account.expiryMs',
        'businessName',
        'businessActivity',
        'phone',
        'whatsapp',
        'address',
        'has_completed_onboarding',
        'onboarding.done',
      ]) {
        await prefs.remove(k);
      }
      await prefs.setBool(prefsLoggedOutKey, true);
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('firebase_auth.L142', e, stackTrace: st);
    }
  }

  static Future<void> signOut([Repo? repo]) async {
    final targetRepo = repo ?? _repo;
    if (targetRepo != null) {
      await clearSession(targetRepo);
    } else {
      _accountUid = null;
      _accountIdToken = null;
      _accountRefreshToken = null;
      _accountExpiryMs = 0;
      // (دفعة التدقيق) الخروج الكامل يمسح الهوية المجهولة أيضاً — لا
      // تُورَّث هوية الجهاز السحابية للجلسة التالية.
      _anonUid = null;
      _anonIdToken = null;
      _anonRefreshToken = null;
      _anonExpiryMs = 0;
      _anonStarted = false;
      _activeTokenUid = null;
      await purgeAllSessionPrefs();
      try {
        await AppDatabase.instance.closeAndResetWorkspace();
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('firebase_auth.L165', e, stackTrace: st);
      }
    }
  }

  // ══════ (401) جلسة الحساب: توكن Firebase بعد استبدال توكن Google ══════
  // قبل هذا الإصلاح كان الاستبدال يُستخرج `localId` فقط ويُهمل `idToken`،
  // فيبقى `?auth=` يحمل توكن الهوية **المجهولة** للجهاز — وهو ليس مالك
  // المساحة، فترفض القواعد كل كتابة تتطلب صلاحية المالك (إنشاء دعوة،
  // invite_index، members) بـ 401.
  static const accountIdTokenKey = 'account.idToken';
  static const accountRefreshKey = 'account.refreshToken';
  static const accountExpiryKey = 'account.expiryMs';

  static String? _accountUid;
  static String? _accountIdToken;
  static String? _accountRefreshToken;
  static int _accountExpiryMs = 0;

  /// الهوية الفعّالة المطابقة للتوكن الأخير الذي أصدره `cloudIdToken()`.
  static String? _activeTokenUid;

  /// هل توجد جلسة حساب Google مُستبدلة؟ (بلا انتظار شبكة)
  static bool get hasAccountSession =>
      _accountIdToken != null && _accountIdToken!.isNotEmpty;

  /// فحص صلاحيّة JWT محلياً عبر حقل `exp` (بهامش أمان 30 ثانية) لتفادي إرسال
  /// توكن منتهٍ بسبب انحراف ساعة الجهاز أو استعادة جلسة قديمة من القاعدة.
  /// التوكنات غير JWT (مثل توكنات الاختبار `'TOK-QA'`) تُترك لفحص الطابع الزمني.
  static bool _isJwtExpired(String? token) {
    if (token == null || token.isEmpty) return true;
    final parts = token.split('.');
    if (parts.length != 3) return false;
    try {
      final normalized = base64Url.normalize(parts[1]);
      final decoded = jsonDecode(utf8.decode(base64Url.decode(normalized)));
      if (decoded is Map && decoded['exp'] is num) {
        final expMs = (decoded['exp'] as num).toInt() * 1000;
        return DateTime.now().millisecondsSinceEpoch >= (expMs - 30000);
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('firebase_auth.L204', e, stackTrace: st);
    }
    return false;
  }

  static bool get _accountTokenValid =>
      hasAccountSession &&
      DateTime.now().millisecondsSinceEpoch < _accountExpiryMs &&
      !_isJwtExpired(_accountIdToken);

  /// الهوية المجهولة للجهاز (قبل/بلا ربط حساب Google).
  static String get anonymousUid => _anonUid ?? '';

  /// استرجاع جلسة الحساب النشطة في الذاكرة (قبل تبديل قاعدة البيانات).
  static FirebaseAccount? get activeAccount {
    if (!hasAccountSession) return null;
    final remSec = ((_accountExpiryMs - DateTime.now().millisecondsSinceEpoch) ~/ 1000)
        .clamp(60, 3600);
    return FirebaseAccount(
      uid: _accountUid ?? '',
      email: '',
      idToken: _accountIdToken ?? '',
      refreshToken: _accountRefreshToken ?? '',
      expiresInSeconds: remSec,
    );
  }

  /// تفعيل توكن الحساب في الذاكرة فوراً قبل أي استعلام سحابي (لمنع 401 أثناء البحث والاسترداد).
  static void primeAccountInMemory(FirebaseAccount a) {
    if (a.idToken.isNotEmpty) {
      _accountUid = a.uid;
      _accountIdToken = a.idToken;
      _accountRefreshToken = a.refreshToken.isEmpty ? null : a.refreshToken;
      _accountExpiryMs = _computeExpiryMs(a.expiresInSeconds);
      _activeTokenUid = a.uid;
    }
  }

  /// تبادل idToken أو accessToken الخاص بـ Google مع Firebase للحصول على uid الرسمي،
  /// مع تراجع ذكي إلى هوية Firebase حتمية مرتبطة ببريد Google الموثّق عند غياب serverClientId.
  static Future<FirebaseAccount?> signInWithGoogleIdToken(
    String googleIdToken, {
    String? accessToken,
    String? email,
    String? googleId,
    String? displayName,
    Future<String?> Function()? onEmptyTokenRetry,
  }) async {
    final key = effectiveFirebaseApiKey;
    if (key.isEmpty) return null;

    var rawToken = googleIdToken.trim();
    var rawAccess = (accessToken ?? '').trim();
    if (rawToken.isEmpty && rawAccess.isEmpty && onEmptyTokenRetry != null) {
      for (var i = 0; i < 2 && rawToken.isEmpty; i++) {
        if (i > 0) {
          await Future<void>.delayed(Duration(milliseconds: 250 * i));
        }
        try {
          rawToken = (await onEmptyTokenRetry())?.trim() ?? '';
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('firebase_auth.L263', e, stackTrace: st);
        }
      }
    }
    if (rawToken.isEmpty && rawAccess.isEmpty && _repo != null) {
      try {
        final db = await _repo!.database;
        rawToken = (await GoogleAuthService(db).refreshIdToken())?.trim() ?? '';
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('firebase_auth.L270', e, stackTrace: st);
      }
    }

    final postBodies = <String>[];
    if (rawToken.isNotEmpty) {
      if (rawToken.contains('.')) {
        postBodies.add('id_token=$rawToken&providerId=google.com');
      } else {
        postBodies.add('access_token=$rawToken&providerId=google.com');
        postBodies.add('id_token=$rawToken&providerId=google.com');
      }
    }
    if (rawAccess.isNotEmpty && rawAccess != rawToken) {
      postBodies.add('access_token=$rawAccess&providerId=google.com');
    }

    if (postBodies.isNotEmpty) {
      final uri = Uri.parse(
          'https://identitytoolkit.googleapis.com/v1/accounts:signInWithIdp'
          '?key=$key');
      for (final postBody in postBodies) {
        try {
          final res = await http
              .post(
                uri,
                headers: {'Content-Type': 'application/json'},
                body: jsonEncode({
                  'postBody': postBody,
                  'requestUri': 'http://localhost',
                  'returnSecureToken': true,
                  'returnIdpCredential': true,
                }),
              )
              .timeout(const Duration(seconds: 12));
          if (res.statusCode < 200 || res.statusCode >= 300) continue;
          final m = jsonDecode(utf8.decode(res.bodyBytes));
          if (m is! Map) continue;
          final uid = '${m['localId'] ?? ''}'.trim();
          final idTok = '${m['idToken'] ?? ''}'.trim();
          if (uid.isEmpty || idTok.isEmpty) continue;
          final resolvedEmail = '${m['email'] ?? ''}'.trim().isNotEmpty
              ? '${m['email'] ?? ''}'.trim()
              : (email ?? '').trim();
          final resolvedName = '${m['displayName'] ?? ''}'.trim().isNotEmpty
              ? '${m['displayName'] ?? ''}'.trim()
              : (displayName ?? '').trim();
          final acc = FirebaseAccount(
            uid: uid,
            email: resolvedEmail,
            displayName: resolvedName,
            idToken: idTok,
            refreshToken: '${m['refreshToken'] ?? ''}'.trim(),
            expiresInSeconds: int.tryParse('${m['expiresIn'] ?? ''}') ?? 0,
          );
          primeAccountInMemory(acc);
          return acc;
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('firebase_auth.L326', e, stackTrace: st);
        }
      }
    }

    // تراجع آمن عند تعذّر تبادل IdP: استخدام المصادقة المجهولة الرسمية (signInAnonymously)
    // بدلاً من توليد بيانات اعتماد حتمية قابلة للعكس.
    final cleanEmail = (email ?? '').trim().toLowerCase();
    if (cleanEmail.isNotEmpty && cleanEmail.contains('@')) {
      final fallbackAcc = await _signInAnonymousFallbackForVerifiedAccount(
        key,
        email: cleanEmail,
        googleId: googleId,
        displayName: displayName,
      );
      if (fallbackAcc != null) return fallbackAcc;
    }
    return null;
  }

  /// استرجاع جلسة حالية صالحة أو تسجيل دخول مجهول رسمي (`signInAnonymously`)
  /// دون أي اشتقاق حتمي للبريد أو كلمة المرور.
  static Future<FirebaseAccount?> _signInAnonymousFallbackForVerifiedAccount(
    String key, {
    required String email,
    String? googleId,
    String? displayName,
  }) async {
    try {
      final cleanEmail = email.trim().toLowerCase();
      // 1) الحفاظ على الجلسة المحلية الحالية إن كانت صالحة لتفادي تسجيل خروج مفاجئ
      if (_accountTokenValid &&
          _accountUid != null &&
          _accountUid!.isNotEmpty &&
          _accountIdToken != null &&
          _accountIdToken!.isNotEmpty) {
        return FirebaseAccount(
          uid: _accountUid!,
          email: cleanEmail,
          displayName: (displayName ?? '').trim(),
          idToken: _accountIdToken!,
          refreshToken: _accountRefreshToken ?? '',
          expiresInSeconds: 3600,
        );
      }
      if (_accountRefreshToken != null && _accountRefreshToken!.isNotEmpty) {
        final refreshed = await _refreshAccountToken();
        if (refreshed != null &&
            refreshed.isNotEmpty &&
            _accountUid != null &&
            _accountUid!.isNotEmpty) {
          return FirebaseAccount(
            uid: _accountUid!,
            email: cleanEmail,
            displayName: (displayName ?? '').trim(),
            idToken: refreshed,
            refreshToken: _accountRefreshToken ?? '',
            expiresInSeconds: 3600,
          );
        }
      }

      // 2) انتقال آمن إلى Firebase Anonymous Authentication (`signInAnonymously`)
      final ok = await signInAnonymously(key);
      if (ok &&
          _anonUid != null &&
          _anonUid!.isNotEmpty &&
          _anonIdToken != null &&
          _anonIdToken!.isNotEmpty) {
        // (دفعة التدقيق) التوكن هنا مجهول فعلياً: localId لدى Firebase هو
        // _anonUid — إسناد uid/googleId يفصل الهوية عن توكنها، فتنكسر
        // قواعد /members وتُوقَّع الكتابات بهوية لا يمنحها التوكن
        // صلاحيتها. الهوية الصادقة (المُعادة والمُثبَّتة) هي هوية التوكن،
        // والبريد يبقى في السجل لمطابقة ملكية المنشأة.
        final acc = FirebaseAccount(
          uid: _anonUid!,
          email: cleanEmail,
          displayName: (displayName ?? '').trim(),
          idToken: _anonIdToken!,
          refreshToken: _anonRefreshToken ?? '',
          expiresInSeconds: 3600,
        );
        _accountUid = _anonUid;
        _accountIdToken = _anonIdToken;
        _accountRefreshToken = _anonRefreshToken;
        _accountExpiryMs = _anonExpiryMs;
        _activeTokenUid = _anonUid;
        return acc;
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('firebase_auth.L414', e, stackTrace: st);
    }
    return null;
  }

  /// تسجيل الدخول بالبريد الإلكتروني وكلمة المرور عبر Firebase Identity Toolkit REST.
  /// يرمي استثناء نصه `'USER_NOT_FOUND'` إذا كان الحساب غير موجود ليتم تحويل المستخدم تلقائياً لشاشة إنشاء حساب جديد.
  static Future<FirebaseAccount> signInWithEmailPassword({
    required String email,
    required String password,
  }) async {
    final key = effectiveFirebaseApiKey;
    final cleanEmail = email.trim().toLowerCase();
    if (key.isEmpty) {
      throw Exception('مفتاح مصادقة السحابة غير مهيأ.');
    }
    final uri = Uri.parse(
      'https://identitytoolkit.googleapis.com/v1/accounts:signInWithPassword?key=$key',
    );
    final res = await http
        .post(
          uri,
          headers: const {'Content-Type': 'application/json'},
          body: jsonEncode({
            'email': cleanEmail,
            'password': password,
            'returnSecureToken': true,
          }),
        )
        .timeout(const Duration(seconds: 15));

    final decoded = jsonDecode(utf8.decode(res.bodyBytes));
    if (res.statusCode < 200 || res.statusCode >= 300) {
      final errMsg = decoded is Map && decoded['error'] is Map
          ? '${decoded['error']['message'] ?? ''}'
          : res.body;
      if (errMsg.contains('EMAIL_NOT_FOUND') ||
          errMsg.contains('USER_NOT_FOUND')) {
        throw StateError('USER_NOT_FOUND');
      }
      if (errMsg.contains('INVALID_PASSWORD') ||
          errMsg.contains('INVALID_LOGIN_CREDENTIALS')) {
        // تحقق ما إذا كان الحساب مسجلاً بهوية Google الحتمية أو غير موجود أصلاً
        throw StateError('INVALID_CREDENTIALS_OR_NOT_FOUND:$errMsg');
      }
      throw Exception('تعذّر تسجيل الدخول ($errMsg)');
    }
    if (decoded is! Map) {
      throw Exception('استجابة غير صالحة من خادم المصادقة.');
    }
    final uid = '${decoded['localId'] ?? ''}'.trim();
    final idTok = '${decoded['idToken'] ?? ''}'.trim();
    final acc = FirebaseAccount(
      uid: uid,
      email: cleanEmail,
      displayName: '${decoded['displayName'] ?? ''}'.trim(),
      idToken: idTok,
      refreshToken: '${decoded['refreshToken'] ?? ''}'.trim(),
      expiresInSeconds: int.tryParse('${decoded['expiresIn'] ?? ''}') ?? 3600,
    );
    primeAccountInMemory(acc);
    return acc;
  }

  /// إنشاء حساب جديد بالبريد الإلكتروني وكلمة المرور عبر Firebase Identity Toolkit REST.
  static Future<FirebaseAccount> signUpWithEmailPassword({
    required String email,
    required String password,
    String displayName = '',
  }) async {
    final key = effectiveFirebaseApiKey;
    final cleanEmail = email.trim().toLowerCase();
    if (key.isEmpty) {
      throw Exception('مفتاح مصادقة السحابة غير مهيأ.');
    }
    final uri = Uri.parse(
      'https://identitytoolkit.googleapis.com/v1/accounts:signUp?key=$key',
    );
    final res = await http
        .post(
          uri,
          headers: const {'Content-Type': 'application/json'},
          body: jsonEncode({
            'email': cleanEmail,
            'password': password,
            if (displayName.trim().isNotEmpty)
              'displayName': displayName.trim(),
            'returnSecureToken': true,
          }),
        )
        .timeout(const Duration(seconds: 15));

    final decoded = jsonDecode(utf8.decode(res.bodyBytes));
    if (res.statusCode < 200 || res.statusCode >= 300) {
      final errMsg = decoded is Map && decoded['error'] is Map
          ? '${decoded['error']['message'] ?? ''}'
          : res.body;
      if (errMsg.contains('EMAIL_EXISTS')) {
        return signInWithEmailPassword(email: cleanEmail, password: password);
      }
      throw Exception('تعذّر إنشاء الحساب ($errMsg)');
    }
    if (decoded is! Map) {
      throw Exception('استجابة غير صالحة من خادم المصادقة.');
    }
    final uid = '${decoded['localId'] ?? ''}'.trim();
    final idTok = '${decoded['idToken'] ?? ''}'.trim();
    final acc = FirebaseAccount(
      uid: uid,
      email: cleanEmail,
      displayName: displayName.trim(),
      idToken: idTok,
      refreshToken: '${decoded['refreshToken'] ?? ''}'.trim(),
      expiresInSeconds: int.tryParse('${decoded['expiresIn'] ?? ''}') ?? 3600,
    );
    primeAccountInMemory(acc);
    // إرسال رابط تأكيد البريد عند إنشاء حساب جديد (أفضل جهد — لا يفشل التسجيل عند تعذّر الشبكة).
    if (idTok.isNotEmpty) {
      unawaited(sendEmailVerification(idToken: idTok));
    }
    return acc;
  }

  /// آخر رمز خطأ أثناء تحديث كلمة المرور في Firebase Auth (للعرض الصريح بدل الابتلاع الصامت).
  static String? lastPasswordUpdateError;

  /// تحديث كلمة المرور للحساب النشط عبر Firebase Identity Toolkit REST API.
  /// يعيد `true` إذا تم تحديث كلمة المرور في Firebase Auth بنجاح.
  static Future<bool> updateAccountPassword({
    required String newPassword,
    String email = '',
    String currentPassword = '',
    Repo? repo,
  }) async {
    lastPasswordUpdateError = null;
    if (repo != null) _repo ??= repo;
    final key = effectiveFirebaseApiKey;
    final cleanNew = newPassword.trim();
    if (key.isEmpty || cleanNew.length < 6) {
      lastPasswordUpdateError = key.isEmpty ? 'MISSING_API_KEY' : 'WEAK_PASSWORD';
      return false;
    }

    String? token;
    if (_accountTokenValid &&
        _accountUid != null &&
        _accountUid!.isNotEmpty &&
        _accountIdToken != null &&
        _accountIdToken!.isNotEmpty) {
      token = _accountIdToken;
    } else if (_accountRefreshToken != null &&
        _accountRefreshToken!.isNotEmpty) {
      token = await _refreshAccountToken();
    }

    final cleanEmail = email.trim().toLowerCase();
    if ((token == null || token.isEmpty) &&
        cleanEmail.contains('@') &&
        currentPassword.trim().isNotEmpty) {
      try {
        final acc = await signInWithEmailPassword(
          email: cleanEmail,
          password: currentPassword.trim(),
        );
        if (acc.idToken.isNotEmpty) {
          token = acc.idToken;
        }
      } on StateError catch (se) {
        lastPasswordUpdateError = se.message;
      } catch (e) {
        lastPasswordUpdateError = '$e';
      }
    }

    if (token == null || token.isEmpty) {
      lastPasswordUpdateError ??= 'NO_AUTH_SESSION';
      return false;
    }

    final uri = Uri.parse(
      'https://identitytoolkit.googleapis.com/v1/accounts:update?key=$key',
    );
    try {
      final res = await http
          .post(
            uri,
            headers: const {'Content-Type': 'application/json'},
            body: jsonEncode({
              'idToken': token,
              'password': cleanNew,
              'returnSecureToken': true,
            }),
          )
          .timeout(const Duration(seconds: 15));
      if (res.statusCode >= 200 && res.statusCode < 300) {
        final decoded = jsonDecode(utf8.decode(res.bodyBytes));
        if (decoded is Map && decoded['idToken'] != null) {
          final freshTok = '${decoded['idToken']}'.trim();
          if (freshTok.isNotEmpty) {
            _accountIdToken = freshTok;
          }
          final freshUid = '${decoded['localId'] ?? ''}'.trim();
          if (freshUid.isNotEmpty) {
            _accountUid = freshUid;
            _activeTokenUid = freshUid;
          }
          final freshRefresh = '${decoded['refreshToken'] ?? ''}'.trim();
          if (freshRefresh.isNotEmpty) {
            _accountRefreshToken = freshRefresh;
          }
          _accountExpiryMs = _computeExpiryMs(
            int.tryParse('${decoded['expiresIn'] ?? ''}') ?? 3600,
          );
          await _persistAccount();
        }
        lastPasswordUpdateError = null;
        return true;
      }
      try {
        final decoded = jsonDecode(utf8.decode(res.bodyBytes));
        if (decoded is Map && decoded['error'] is Map) {
          lastPasswordUpdateError = '${decoded['error']['message'] ?? 'HTTP_${res.statusCode}'}';
        } else {
          lastPasswordUpdateError = 'HTTP_${res.statusCode}';
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('firebase_auth.L634', e, stackTrace: st);
        lastPasswordUpdateError = 'HTTP_${res.statusCode}';
      }
    } catch (e) {
      lastPasswordUpdateError = '$e';
    }
    return false;
  }

  /// إرسال رابط إعادة تعيين كلمة المرور إلى البريد الإلكتروني عبر Firebase Identity Toolkit REST.
  static Future<void> sendPasswordResetEmail(String email) async {
    final key = effectiveFirebaseApiKey;
    final cleanEmail = email.trim().toLowerCase();
    if (cleanEmail.isEmpty || !cleanEmail.contains('@')) {
      throw StateError('INVALID_EMAIL');
    }
    if (key.isEmpty) {
      throw Exception('مفتاح مصادقة السحابة غير مهيأ.');
    }
    final uri = Uri.parse(
      'https://identitytoolkit.googleapis.com/v1/accounts:sendOobCode?key=$key',
    );
    final res = await http
        .post(
          uri,
          headers: const {'Content-Type': 'application/json'},
          body: jsonEncode({
            'requestType': 'PASSWORD_RESET',
            'email': cleanEmail,
          }),
        )
        .timeout(const Duration(seconds: 15));

    if (res.statusCode < 200 || res.statusCode >= 300) {
      String errMsg = res.body;
      try {
        final decoded = jsonDecode(utf8.decode(res.bodyBytes));
        if (decoded is Map && decoded['error'] is Map) {
          errMsg = '${decoded['error']['message'] ?? ''}';
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('firebase_auth.L674', e, stackTrace: st);
      }
      if (errMsg.contains('EMAIL_NOT_FOUND') ||
          errMsg.contains('USER_NOT_FOUND')) {
        throw StateError('EMAIL_NOT_FOUND');
      }
      throw Exception('تعذّر إرسال رابط استعادة كلمة المرور ($errMsg)');
    }
  }

  /// آخر رمز خطأ أثناء حذف حساب Firebase Auth (للعرض الصريح بدل الابتلاع الصامت).
  static String? lastDeleteAccountError;

  static Future<String?> _resolveActiveAccountToken() async {
    if (_accountTokenValid &&
        _accountUid != null &&
        _accountUid!.isNotEmpty &&
        _accountIdToken != null &&
        _accountIdToken!.isNotEmpty) {
      return _accountIdToken;
    }
    if (_accountRefreshToken != null && _accountRefreshToken!.isNotEmpty) {
      return _refreshAccountToken();
    }
    return null;
  }

  /// إرسال رابط تأكيد البريد الإلكتروني للحساب النشط عبر Firebase Identity Toolkit REST.
  /// يعيد `true` عند نجاح الإرسال، و`false` عند تعذّر الجلسة أو الشبكة دون رمي استثناءات غير متوقعة.
  static Future<bool> sendEmailVerification({String? idToken}) async {
    final key = effectiveFirebaseApiKey;
    if (key.isEmpty) return false;
    var token = (idToken ?? '').trim();
    if (token.isEmpty) {
      token = (await _resolveActiveAccountToken() ?? '').trim();
    }
    if (token.isEmpty) return false;
    final uri = Uri.parse(
      'https://identitytoolkit.googleapis.com/v1/accounts:sendOobCode?key=$key',
    );
    try {
      final res = await http
          .post(
            uri,
            headers: const {'Content-Type': 'application/json'},
            body: jsonEncode({
              'requestType': 'VERIFY_EMAIL',
              'idToken': token,
            }),
          )
          .timeout(const Duration(seconds: 15));
      if (res.statusCode >= 200 && res.statusCode < 300) {
        return true;
      }
      DiagnosticLogger.instance.recordError(
        'firebase_auth.send_verify_email',
        'HTTP ${res.statusCode}',
      );
    } catch (e, st) {
      DiagnosticLogger.instance.recordError(
        'firebase_auth.send_verify_email',
        e,
        stackTrace: st,
      );
    }
    return false;
  }

  /// يتحقق من حالة تأكيد البريد الإلكتروني (`emailVerified`) في Firebase Auth.
  /// يعيد `null` إن تعذّر الاتصال أو غابت الجلسة (لتجنّب إزعاج المستخدم بلا إنترنت).
  static Future<bool?> fetchEmailVerified({String? idToken}) async {
    final key = effectiveFirebaseApiKey;
    if (key.isEmpty) return null;
    var token = (idToken ?? '').trim();
    if (token.isEmpty) {
      token = (await _resolveActiveAccountToken() ?? '').trim();
    }
    if (token.isEmpty) return null;
    final uri = Uri.parse(
      'https://identitytoolkit.googleapis.com/v1/accounts:lookup?key=$key',
    );
    try {
      final res = await http
          .post(
            uri,
            headers: const {'Content-Type': 'application/json'},
            body: jsonEncode({'idToken': token}),
          )
          .timeout(const Duration(seconds: 12));
      if (res.statusCode < 200 || res.statusCode >= 300) {
        return null;
      }
      final decoded = jsonDecode(utf8.decode(res.bodyBytes));
      if (decoded is Map && decoded['users'] is List) {
        final users = decoded['users'] as List;
        if (users.isNotEmpty && users.first is Map) {
          final u = users.first as Map;
          final raw = u['emailVerified'];
          if (raw is bool) return raw;
          if ('$raw'.toLowerCase() == 'true') return true;
          if ('$raw'.toLowerCase() == 'false') return false;
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError(
        'firebase_auth.fetch_email_verified',
        e,
        stackTrace: st,
      );
    }
    return null;
  }

  /// حذف حساب Firebase Auth الحالي عبر `accounts:delete`.
  ///
  /// يعيد `true` عند نجاح الحذف أو عدم وجود حساب/مستخدم محذوف مسبقاً،
  /// ويعيد `false` مع تعيين [lastDeleteAccountError] (مثل `CREDENTIAL_TOO_OLD_LOGIN_AGAIN`)
  /// ليتم تنبيه المستخدم بصراحة عند تعذّر حذف هوية الدخول.
  static Future<bool> deleteAccount({String? idToken}) async {
    lastDeleteAccountError = null;
    final key = effectiveFirebaseApiKey;
    if (key.isEmpty) {
      lastDeleteAccountError = 'NO_API_KEY';
      return false;
    }
    var token = (idToken ?? '').trim();
    if (token.isEmpty) {
      token = (await _resolveActiveAccountToken() ?? '').trim();
    }
    if (token.isEmpty) {
      lastDeleteAccountError = 'NO_AUTH_SESSION';
      return false;
    }
    final uri = Uri.parse(
      'https://identitytoolkit.googleapis.com/v1/accounts:delete?key=$key',
    );
    try {
      final res = await http
          .post(
            uri,
            headers: const {'Content-Type': 'application/json'},
            body: jsonEncode({'idToken': token}),
          )
          .timeout(const Duration(seconds: 15));
      if (res.statusCode >= 200 && res.statusCode < 300) {
        _accountIdToken = null;
        _accountRefreshToken = null;
        _accountUid = null;
        _activeTokenUid = null;
        _accountExpiryMs = 0;
        return true;
      }
      var errMsg = 'HTTP_${res.statusCode}';
      try {
        final decoded = jsonDecode(utf8.decode(res.bodyBytes));
        if (decoded is Map && decoded['error'] is Map) {
          errMsg = '${decoded['error']['message'] ?? errMsg}';
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError(
          'firebase_auth.delete_account.parse_error',
          e,
          stackTrace: st,
        );
      }
      if (errMsg.contains('USER_NOT_FOUND')) {
        _accountIdToken = null;
        _accountRefreshToken = null;
        _accountUid = null;
        _activeTokenUid = null;
        _accountExpiryMs = 0;
        return true;
      }
      lastDeleteAccountError = errMsg;
      DiagnosticLogger.instance.recordError(
        'firebase_auth.delete_account',
        errMsg,
        statusCode: res.statusCode,
      );
      return false;
    } catch (e, st) {
      lastDeleteAccountError = '$e';
      DiagnosticLogger.instance.recordError(
        'firebase_auth.delete_account',
        e,
        stackTrace: st,
      );
      return false;
    }
  }

  /// حفظ الجلسة محلياً — تبقى صالحة بلا إنترنت (لا انتهاء محلي).
  static Future<void> saveSession(Repo repo, FirebaseAccount a) async {
    _repo ??= repo;
    try {
      final db = await repo.database;
      await db.delete('sync_meta', where: "key = 'demotedToAgentBy'");
      await db.delete('settings', where: "key LIKE 'pendingJoin.%'");
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('firebase_auth.L690', e, stackTrace: st);
    }
    Map<String, String> existingSettings = const {};
    try {
      existingSettings = await repo.settings();
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('firebase_auth.L694', e, stackTrace: st);
    }
    final existingEmail = (existingSettings[emailKey] ??
            existingSettings['email'] ??
            existingSettings[lastOwnerEmailKey] ??
            '')
        .trim()
        .toLowerCase();
    final incomingEmail = a.email.trim().toLowerCase();
    final sameAccount = existingEmail.isEmpty ||
        incomingEmail.isEmpty ||
        existingEmail == incomingEmail;
    final existingCustomName = [
      existingSettings['profile.owner_name'],
      existingSettings[nameKey],
      existingSettings['sync.deviceName'],
    ].map((e) => (e ?? '').trim()).firstWhere(
          (e) => isCustomDeviceName(e),
          orElse: () => '',
        );
    final effectiveName =
        (sameAccount && existingCustomName.isNotEmpty)
            ? existingCustomName
            : a.displayName.trim();

    final cleanUid = a.uid.trim();
    final hasRealUid = cleanUid.isNotEmpty &&
        (!cleanUid.startsWith('email:') || a.idToken.isNotEmpty);
    if (hasRealUid) {
      await repo.setSetting(uidKey, cleanUid);
      await repo.setSetting(lastOwnerUidKey, cleanUid);
    }
    await repo.setSetting(emailKey, a.email);
    await repo.setSetting(nameKey, effectiveName);
    if (a.email.trim().isNotEmpty) {
      await repo.setSetting(lastOwnerEmailKey, a.email.trim().toLowerCase());
    }
    // (401) توكن الحساب هو الذي يمنح صلاحية المالك — يُحفظ ويُستخدم فوراً.
    // لا نُلوّث _accountUid بهوية email:... بلا توكن كي لا تتعطل جلسة التوكن السحابي.
    if (a.idToken.isNotEmpty) {
      _accountUid = cleanUid;
      _accountIdToken = a.idToken;
      _accountRefreshToken = a.refreshToken.isEmpty ? null : a.refreshToken;
      _accountExpiryMs = _computeExpiryMs(a.expiresInSeconds);
      _activeTokenUid = cleanUid;
      await _persistAccount();
    }
    // تثبيت هوية وصفة المدير والمالك محلياً فوراً دون انتظار الشبكة —
    // (دفعة التدقيق) إلا على جهاز عضو في مساحة مالك آخر: تسجيل الدخول
    // بأي حساب لا يرقّي العضو إلى مدير ولا يثبّت رتبة admin في تفضيلات
    // الجلسة؛ تُحفظ التفضيلات برتبة العضو الفعلية.
    if ((await repo.workspaceMode()) != 'member') {
      await repo.checkAndAutoPromoteManager();
      await repo.ensureSelfPermissionRow(roleCode: 'admin');
      try {
        final st = await repo.settings();
        await saveWorkspaceSessionPrefs(
          workspaceId: repo.requireWorkspaceId,
          ownerEmail: a.email,
          businessName: (st['businessName'] ?? '').trim(),
          userRole: 'admin',
          displayName: effectiveName,
        );
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('firebase_auth.L756', e, stackTrace: st);
      }
    } else {
      try {
        final st = await repo.settings();
        await saveWorkspaceSessionPrefs(
          workspaceId: repo.requireWorkspaceId,
          ownerEmail: (st['ownerEmail'] ?? a.email).trim(),
          businessName: (st['businessName'] ?? '').trim(),
          userRole: 'member',
          displayName: effectiveName,
        );
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('firebase_auth.L767', e, stackTrace: st);
      }
    }
  }

  /// uid المحفوظ محلياً ('' إن لم يسجل الدخول بعد).
  static Future<String> savedUid(Repo repo) async =>
      ((await repo.settings())[uidKey] ?? '').trim();

  static Future<String> savedEmail(Repo repo) async =>
      ((await repo.settings())[emailKey] ?? '').trim();

  static Future<void> clearSession(
    Repo repo, {
    bool keepDatabaseOpen = false,
    bool preserveAnonymous = false,
  }) async {
    try {
      final st = await repo.settings();
      final curEmail = (st[emailKey] ?? st['email'] ?? '').trim().toLowerCase();
      final curUid = (st[uidKey] ?? '').trim();
      if (curEmail.isNotEmpty) {
        await repo.setSetting(lastOwnerEmailKey, curEmail);
      }
      if (curUid.isNotEmpty) {
        await repo.setSetting(lastOwnerUidKey, curUid);
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('firebase_auth.L793', e, stackTrace: st);
    }
    for (final entry in <String, String>{
      uidKey: '',
      emailKey: '',
      nameKey: '',
      'sync.workspaceId': '',
      'current_workspace_id': '',
      'user_role': '',
      'business_name': '',
      'owner_email': '',
      accountIdTokenKey: '',
      accountRefreshKey: '',
      accountExpiryKey: '0',
    }.entries) {
      try {
        await repo.setSetting(entry.key, entry.value);
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('firebase_auth.L809', e, stackTrace: st);
      }
    }
    _accountUid = null;
    _accountIdToken = null;
    _accountRefreshToken = null;
    _accountExpiryMs = 0;
    if (preserveAnonymous &&
        _anonUid != null &&
        _anonUid!.isNotEmpty &&
        hasValidToken) {
      _activeTokenUid = _anonUid;
    } else {
      // (دفعة التدقيق) الخروج يستدعي resetAnonymousSession كاملة: مسح
      // الهوية المجهولة من الذاكرة والتخزين معاً — بقاء uid الجهاز القديم
      // بعد الخروج يورّث الجلسة التالية هوية سحابية مستعملة (عضوية
      // /members ونطاق القواعد) بدل هوية جديدة مستقلة عن السابقة.
      await resetAnonymousSession(repo);
    }
    await purgeAllSessionPrefs();
    if (!keepDatabaseOpen) {
      repo.debugSetWorkspaceId(defaultWorkspaceIdConst);
      try {
        await AppDatabase.instance.closeAndResetWorkspace();
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('firebase_auth.L832', e, stackTrace: st);
      }
    }
  }

  // ══════ (المرحلة 2) مصادقة مجهولة صامتة — هوية جهاز دائمة ══════
  //
  // الهدف: كل طلب إلى RTDB يحمل `?auth=<idToken>` صالحاً، فتستطيع قواعد
  // الأمان الاعتماد على `auth.uid` بدل ترك القاعدة مفتوحة للعامة.
  //
  // تُنفَّذ عبر Identity Toolkit REST (نفس عائلة `accounts:signInWithIdp`
  // المستخدمة أعلاه): `accounts:signUp` بلا بيانات = حساب مجهول حقيقي،
  // فيصدر `localId` و`idToken` مطابقين تماماً لما يصدره Firebase Anonymous
  // Auth — بلا SDK، وبلا الحاجة إلى `Firebase.initializeApp()` أو ملفات
  // `google-services.json` / `GoogleService-Info.plist`.

  static const anonUidKey = 'cloud.anon.uid';
  static const _anonIdTokenKey = 'cloud.anon.idToken';
  static const _anonRefreshKey = 'cloud.anon.refresh';
  static const _anonExpiryKey = 'cloud.anon.expiryMs';
  /// (دفعة 65) نطاق الهوية المجهولة: مساحة العمل + بصمة الجهاز.
  static const _anonScopeKey = 'cloud.anon.scope';

  static String? _anonUid;
  static String? _anonIdToken;
  static String? _anonRefreshToken;
  static int _anonExpiryMs = 0;
  static int _anonProviderDisabledUntilMs = 0;
  static bool _anonStarted = false;
  static Repo? _repo;

  /// (دفعة 65) مسح الهوية المجهولة بالكامل (من الذاكرة والتخزين) مع
  /// إعادة تعيين حالة الإقلاع — فتُصدر الجلسة التالية uid جديداً كلياً.
  ///
  /// تُستخدم عند الانضمام إلى مؤسسة أو تبديل الحساب: الموظف يبدأ بهوية
  /// سحابية مستقلة لا ترث بصمته القديمة، فإذا حُظر لا يعود بهوية سابقة،
  /// ولا تتداخل عضويته في `/members` مع حسابه الشخصي.
  static Future<void> resetAnonymousSession(Repo repo) async {
    await repo.setSetting(anonUidKey, '');
    await repo.setSetting(_anonIdTokenKey, '');
    await repo.setSetting(_anonRefreshKey, '');
    await repo.setSetting(_anonExpiryKey, '0');
    await repo.setSetting(_anonScopeKey, '');
    _anonUid = null;
    _anonIdToken = null;
    _anonRefreshToken = null;
    _anonExpiryMs = 0;
    _anonProviderDisabledUntilMs = 0;
    _anonStarted = false;
    if (!_accountTokenValid) {
      _activeTokenUid = null;
    }
    _repo = repo;
  }

  /// (دفعة 65) يضمن أن الهوية المجهولة **مقترنة بمساحة العمل الحالية
  /// وبصمة الجهاز**: إن تغيّرت المساحة (أو الجهاز) عن النطاق المحفوظ
  /// تُهمَل الهوية القديمة ويُصدر Firebase uid جديداً مستقلاً.
  ///
  /// قبل الانضمام: (مساحة شخصية، بصمة الموظف).
  /// بعد الانضمام: (مساحة المتجر، بصمة الموظف) ← نطاق مختلف ← هوية جديدة.
  static Future<void> ensureScopedAnonymous(
      Repo repo, String workspaceId) async {
    try {
      final deviceId = await ensureDeviceId(repo);
      final scope = '${workspaceId.trim()}|$deviceId';
      final saved = ((await repo.settings())[_anonScopeKey] ?? '').trim();
      if (saved != scope) {
        await resetAnonymousSession(repo);
        await repo.setSetting(_anonScopeKey, scope);
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('firebase_auth.L902', e, stackTrace: st);
      // بصمة الجهاز غير متاحة (بيئة اختبار/ويب) — يُتجاوز بلا أثر.
    }
  }

  /// تثبيت نطاق الهوية المجهولة الحالية للمساحة الجديدة **دون مسحها**،
  /// حتى لا يُفقد توكن/UID الموثّق مسبقاً في `/members/{uid}` (مثل كود الاسترجاع).
  static Future<void> bindCurrentAnonymousScope(
      Repo repo, String workspaceId) async {
    _repo = repo;
    try {
      final deviceId = await ensureDeviceId(repo);
      final scope = '${workspaceId.trim()}|$deviceId';
      await repo.setSetting(_anonScopeKey, scope);
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('firebase_auth.bindScope', e, stackTrace: st);
    }
  }

  /// يعيد تمثيل الحساب النشط محمّلاً بالتوكن الحقيقي (idToken + refreshToken)
  /// المطابق لهوية Firebase الفعلية الحالية، سواء أكانت جلسة حساب أم جلسة مجهولة موثقة.
  static FirebaseAccount? activeTokenAccount({
    required String email,
    String displayName = '',
  }) {
    final cleanEmail = email.trim().toLowerCase();
    final cleanName = displayName.trim();
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    if (_accountTokenValid &&
        _accountUid != null &&
        _accountUid!.isNotEmpty &&
        _accountIdToken != null &&
        _accountIdToken!.isNotEmpty) {
      final remSec = ((_accountExpiryMs - nowMs) ~/ 1000).clamp(60, 3600);
      return FirebaseAccount(
        uid: _accountUid!,
        email: cleanEmail,
        displayName: cleanName,
        idToken: _accountIdToken!,
        refreshToken: _accountRefreshToken ?? '',
        expiresInSeconds: remSec,
      );
    }
    if (hasValidToken &&
        _anonUid != null &&
        _anonUid!.isNotEmpty &&
        _anonIdToken != null &&
        _anonIdToken!.isNotEmpty) {
      final remSec = ((_anonExpiryMs - nowMs) ~/ 1000).clamp(60, 3600);
      return FirebaseAccount(
        uid: _anonUid!,
        email: cleanEmail,
        displayName: cleanName,
        idToken: _anonIdToken!,
        refreshToken: _anonRefreshToken ?? '',
        expiresInSeconds: remSec,
      );
    }
    return null;
  }

  /// uid الفعّال لهذا الجهاز والمطابق تماماً للتوكن المعاد من `cloudIdToken()`.
  /// (401) هذا هو مفتاح عقدة `/members/{uid}` التي تستند إليها قواعد الأمان:
  /// يعيد `_accountUid` عندما يكون توكن الحساب صالحاً وفعّالاً، ويتحول تلقائياً
  /// إلى `_anonUid` إذا تراجع `cloudIdToken()` إلى التوكن المجهول، فلا يحدث
  /// تعارض أبداً بين `currentUid` وبين `auth.uid` داخل التوكن المرسل.
  static String get currentUid {
    if (_accountTokenValid &&
        _accountUid != null &&
        _accountUid!.isNotEmpty) {
      return _accountUid!;
    }
    if (hasValidToken && _anonUid != null && _anonUid!.isNotEmpty) {
      return _anonUid!;
    }
    if (_activeTokenUid != null && _activeTokenUid!.isNotEmpty) {
      return _activeTokenUid!;
    }
    final au = _accountUid;
    if (au != null && au.isNotEmpty) return au;
    return _anonUid ?? '';
  }

  /// التوكن الجاهز في الذاكرة الآن (بلا انتظار شبكة) — جلسة الحساب أولاً ثم
  /// الهوية المجهولة. يُستخدم لتوقيع طلبات `cloud_join` المتزامنة مسارها.
  static String? get cachedIdToken {
    if (_accountTokenValid &&
        _accountUid != null &&
        _accountUid!.isNotEmpty) {
      return _accountIdToken;
    }
    if (hasValidToken) return _anonIdToken;
    return null;
  }

  /// هل لدينا توكن هوية صالح الآن (بلا انتظار)؟
  static bool get hasValidToken =>
      _anonIdToken != null &&
      _anonIdToken!.isNotEmpty &&
      DateTime.now().millisecondsSinceEpoch < _anonExpiryMs &&
      !_isJwtExpired(_anonIdToken);

  /// (للاختبارات) حقن توكن وهمي لتفادي حظر الشبكة والـ 401.
  static void setMockTokenForTest({
    String? token,
    String? uid,
    String? refreshToken,
    int? expiryMs,
  }) {
    _anonIdToken = token ?? 'TOK-QA';
    _anonUid = uid ?? 'UID-QA';
    if (refreshToken != null) _anonRefreshToken = refreshToken;
    _anonExpiryMs = expiryMs ?? (DateTime.now().millisecondsSinceEpoch + 86400000);
    _activeTokenUid = _anonUid;
  }

  /// (للاختبارات) قراءة _anonUid الفعلي في الذاكرة للتحقق من عدم تغيّره.
  static String? get debugAnonUid => _anonUid;

  /// (للاختبارات) قراءة _anonRefreshToken الفعلي في الذاكرة.
  static String? get debugAnonRefreshToken => _anonRefreshToken;

  /// (للاختبارات) تنظيف التوكنات المحقونة.
  static void clearMockForTest() {
    _anonIdToken = null;
    _anonUid = null;
    _anonRefreshToken = null;
    _anonExpiryMs = 0;
    _anonProviderDisabledUntilMs = 0;
    _accountIdToken = null;
    _accountUid = null;
    _accountRefreshToken = null;
    _accountExpiryMs = 0;
    _activeTokenUid = null;
    _anonStarted = false;
    _forceRefreshInFlight = null;
  }

  /// التوكن الصالح لإرفاقه بطلبات RTDB (`?auth=`) — يجدّده عند الحاجة.
  /// يضمن دائماً تطابق `currentUid` مع التوكن الفعلي المعاد.
  static Future<String?> cloudIdToken() async {
    // (401) الأولوية لجلسة الحساب: توكن Firebase الناتج عن استبدال توكن
    // Google هو الوحيد الذي يملك صلاحية المالك على مساحته.
    if (hasAccountSession) {
      if (_accountTokenValid &&
          _accountUid != null &&
          _accountUid!.isNotEmpty) {
        _activeTokenUid = _accountUid;
        return _accountIdToken;
      }
      final fresh = await _refreshAccountToken();
      if (fresh != null &&
          _accountUid != null &&
          _accountUid!.isNotEmpty) {
        _activeTokenUid = _accountUid;
        return fresh;
      }
      // تعذّر التجديد → نُكمل بالهوية المجهولة كيلا يُرسل طلب بلا مصادقة،
      // مع تحويل الهوية النشطة إلى _anonUid لضمان تطابق currentUid مع التوكن.
    }
    if (hasValidToken) {
      _activeTokenUid = _anonUid;
      return _anonIdToken;
    }
    if (DateTime.now().millisecondsSinceEpoch < _anonProviderDisabledUntilMs) {
      return null;
    }
    _anonProviderDisabledUntilMs = 0;
    await _ensureFreshToken();
    if (hasValidToken) {
      _activeTokenUid = _anonUid;
      return _anonIdToken;
    }
    return null;
  }

  static Future<String?>? _forceRefreshInFlight;

  /// (401/403) تحديث قسري للتوكن ثم إعادته — مع دمج الاستدعاءات المتزامنة
  /// في طلب واحد لمنع تصفير التوكن أثناء عمليات الرفع المتوازية.
  static Future<String?> forceRefreshToken() {
    final inflight = _forceRefreshInFlight;
    if (inflight != null) return inflight;
    final fut = _doForceRefreshToken();
    _forceRefreshInFlight = fut;
    return fut.whenComplete(() {
      if (identical(_forceRefreshInFlight, fut)) {
        _forceRefreshInFlight = null;
      }
    });
  }

  static Future<String?> _doForceRefreshToken() async {
    if (hasAccountSession) {
      final fresh = await _refreshAccountToken();
      if (fresh != null &&
          _accountUid != null &&
          _accountUid!.isNotEmpty) {
        _activeTokenUid = _accountUid;
        return fresh;
      }
      // إن تعذّر تجديد جلسة الحساب لغياب refresh token، نُسقط التوكن الميت
      // كي يتحوّل `cachedIdToken` تلقائياً للهوية المجهولة الصالحة.
      if (_accountRefreshToken == null || _accountRefreshToken!.isEmpty) {
        _accountIdToken = null;
        _accountExpiryMs = 0;
      }
    }
    final prevUid = _anonUid;
    final prevActiveUid = _activeTokenUid;
    _anonExpiryMs = 0;
    _anonProviderDisabledUntilMs = 0;
    await _ensureFreshToken();
    if (hasValidToken) {
      _activeTokenUid = _anonUid;
      return _anonIdToken;
    }
    // عند أخطاء الشبكة العابرة: نبقي _anonUid والهوية المعتمدة محفوظين لإعادة المحاولة.
    if ((_anonUid == null || _anonUid!.isEmpty) &&
        prevUid != null &&
        prevUid.isNotEmpty) {
      _anonUid = prevUid;
      _activeTokenUid = prevActiveUid ?? prevUid;
    }
    return null;
  }

  /// ضمان وجود جلسة سحابية صالحة بعد التبديل إلى قاعدة بيانات منشأة أخرى:
  /// يحافظ على التوكن الحي في الذاكرة ويحفظه بالقاعدة الجديدة، أو يعيد التهيئة.
  static Future<void> syncSessionOnWorkspaceSwitch(
    Repo repo, {
    String? expectedEmail,
    String? workspaceId,
  }) async {
    _repo = repo;
    final cleanExpected = (expectedEmail ?? '').trim().toLowerCase();
    var currentEmail = '';
    try {
      final st = await repo.settings();
      currentEmail = (st[emailKey] ?? st['email'] ?? '').trim().toLowerCase();
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('firebase_auth.L1086', e, stackTrace: st);
    }
    final targetEmail = cleanExpected.isNotEmpty ? cleanExpected : currentEmail;
    if (_accountTokenValid &&
        _accountUid != null &&
        _accountUid!.isNotEmpty &&
        (targetEmail.isEmpty ||
            currentEmail.isEmpty ||
            targetEmail == currentEmail)) {
      await persistActiveSession(repo, workspaceId: workspaceId);
      return;
    }
    if (hasValidToken && _anonUid != null && _anonUid!.isNotEmpty) {
      await persistActiveSession(repo, workspaceId: workspaceId);
      return;
    }
    await initSilentAuth(repo, forceReload: true);
  }

  /// تهيئة صامتة تماماً: بلا نافذة، بلا إذن، بلا تأخير مرئي.
  /// تُستدعى مرة واحدة من `main()` **قبل** أي اتصال بـ RTDB.
  static Future<void> initSilentAuth(
    Repo repo, {
    bool forceReload = false,
  }) async {
    _repo = repo;
    if (_anonStarted && !forceReload) return;
    _anonStarted = true;
    if (effectiveFirebaseApiKey.isEmpty) return;
    try {
      final st = await repo.settings();
      final savedUid = (st[anonUidKey] ?? '').trim();
      final savedRefresh =
          (await TokenCipher.reveal((st[_anonRefreshKey] ?? '').trim())).trim();
      final savedToken =
          (await TokenCipher.reveal((st[_anonIdTokenKey] ?? '').trim())).trim();
      if (savedUid.isNotEmpty) {
        // الهوية المجهولة ثابتة عبر إعادة التشغيل — نفس auth.uid دائماً،
        // فلا تنكسر القواعد ولا تُفقد العضوية في /members.
        _anonUid = savedUid;
        _anonRefreshToken = savedRefresh.isEmpty ? null : savedRefresh;
        _anonIdToken = savedToken.isEmpty ? null : savedToken;
        _anonExpiryMs = int.tryParse(st[_anonExpiryKey] ?? '') ?? 0;
      }
      // (401) استعادة جلسة الحساب: نفس auth.uid بعد إعادة التشغيل، فتبقى
      // صلاحية المالك قائمة ولا تُرفض كتاباته على مساحته.
      final accUid = (st[uidKey] ?? '').trim();
      final accTok =
          (await TokenCipher.reveal((st[accountIdTokenKey] ?? '').trim()))
              .trim();
      if (accUid.isNotEmpty && accTok.isNotEmpty) {
        _accountUid = accUid;
        _accountIdToken = accTok;
        final accRefresh =
            (await TokenCipher.reveal((st[accountRefreshKey] ?? '').trim()))
                .trim();
        _accountRefreshToken = accRefresh.isEmpty ? null : accRefresh;
        _accountExpiryMs = int.tryParse(st[accountExpiryKey] ?? '') ?? 0;
      }
      if (_accountTokenValid) return;
      if (hasAccountSession) {
        await _refreshAccountToken();
        if (_accountTokenValid) return;
      }
      if (hasValidToken) return;
      await _ensureFreshToken();
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('firebase_auth.L1151', e, stackTrace: st);
      // الشبكة غائبة عند أول إقلاع: يُستأنف تلقائياً عند أول طلب سحابي
      // عبر `cloudIdToken()` — لا نُسقط الإقلاع أبداً.
    }
  }

  static Future<void> _ensureFreshToken() async {
    final key = effectiveFirebaseApiKey;
    if (key.isEmpty) return;
    final refresh = (_anonRefreshToken ?? '').trim();
    final hasSavedIdentity =
        (_anonUid ?? '').trim().isNotEmpty && refresh.isNotEmpty;
    if (refresh.isNotEmpty) {
      final outcome = await _refreshAnonymous(key);
      if (outcome == _AnonRefreshOutcome.ok) return;
      if (hasSavedIdentity && outcome != _AnonRefreshOutcome.permanentFailure) {
        // يُحظر استبدال الهوية المعتمدة للعضو أو استدعاء _createAnonymous
        // عند أخطاء الشبكة أو المهلة أو 5xx — نحتفظ بـ _anonUid و refresh_token
        // لإعادة المحاولة عند استقرار الاتصال.
        return;
      }
      if (outcome == _AnonRefreshOutcome.permanentFailure) {
        // رفض نهائي صريح من خادم Google (INVALID_REFRESH_TOKEN / TOKEN_EXPIRED / ...).
        _anonIdToken = null;
        _anonRefreshToken = null;
        _anonExpiryMs = 0;
        await _persist();
      }
    }
    await _createAnonymous(key);
  }

  /// مصادقة Firebase المجهولة الرسمية (`signInAnonymously`):
  /// `accounts:signUp` بلا بريد أو كلمة مرور مشتقة حتمياً.
  static Future<bool> signInAnonymously([String? apiKey]) async {
    final key = (apiKey ?? effectiveFirebaseApiKey).trim();
    if (key.isEmpty) return false;
    return _createAnonymous(key);
  }

  /// إنشاء حساب مجهول عبر `accounts:signUp`، مع تراجع آمن يستخدم
  /// بيانات اعتماد عشوائية مشفّرة (`Random.secure()` + `UUID`) محفوظة في
  /// `FlutterSecureStorage` فقط في حال تعطيل Anonymous Auth على الخادم.
  static Future<bool> _createAnonymous(String key) async {
    try {
      final res = await http
          .post(
            Uri.parse('https://identitytoolkit.googleapis.com/v1/'
                'accounts:signUp?key=$key'),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({'returnSecureToken': true}),
          )
          .timeout(const Duration(seconds: 15));
      if (res.statusCode >= 200 && res.statusCode < 300) {
        final m = jsonDecode(utf8.decode(res.bodyBytes));
        if (m is! Map) return false;
        final tok = '${m['idToken'] ?? ''}'.trim();
        final uid = '${m['localId'] ?? ''}'.trim();
        if (tok.isNotEmpty && uid.isNotEmpty) {
          _anonIdToken = tok;
          _anonUid = uid;
          final refresh = '${m['refreshToken'] ?? ''}'.trim();
          _anonRefreshToken = refresh.isEmpty ? null : refresh;
          _setExpiry(int.tryParse('${m['expiresIn'] ?? ''}') ?? 3600);
          await _persist();
          return true;
        }
        return false;
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('firebase_auth.L1220', e, stackTrace: st);
    }

    // في حال كان Anonymous Sign-Up معطلاً في المشروع السحابي، نستخدم
    // بيانات اعتماد عشوائية آمنة تشفيرياً (UUID + Random.secure) محفوظة في FlutterSecureStorage.
    return _createOrSignInRandomDeviceIdentity(key);
  }

  static Future<bool> _createOrSignInRandomDeviceIdentity(String key) async {
    try {
      const storage = FlutterSecureStorage();
      var creds = await storage.readOrCreateRandomCredentials(repo: _repo);

      for (final endpoint in const [
        'accounts:signInWithPassword',
        'accounts:signUp',
      ]) {
        try {
          final res = await http
              .post(
                Uri.parse(
                    'https://identitytoolkit.googleapis.com/v1/$endpoint?key=$key'),
                headers: {'Content-Type': 'application/json'},
                body: jsonEncode({
                  'email': creds.email,
                  'password': creds.password,
                  'returnSecureToken': true,
                }),
              )
              .timeout(const Duration(seconds: 15));
          if (res.statusCode < 200 || res.statusCode >= 300) {
            if (res.body.contains('CONFIGURATION_NOT_FOUND') ||
                res.body.contains('OPERATION_NOT_ALLOWED') ||
                res.body.contains('PASSWORD_LOGIN_DISABLED') ||
                res.body.contains('ADMIN_ONLY_OPERATION')) {
              _anonProviderDisabledUntilMs =
                  DateTime.now().millisecondsSinceEpoch + 600000;
              if (_anonUid == null || _anonUid!.isEmpty) {
                _anonUid = 'anon-${creds.randomId}';
                await _persist();
              }
            }
            continue;
          }
          final m = jsonDecode(utf8.decode(res.bodyBytes));
          if (m is! Map) continue;
          final tok = '${m['idToken'] ?? ''}'.trim();
          final uid = '${m['localId'] ?? ''}'.trim();
          if (tok.isEmpty || uid.isEmpty) continue;
          _anonIdToken = tok;
          _anonUid = uid;
          final refresh = '${m['refreshToken'] ?? ''}'.trim();
          _anonRefreshToken = refresh.isEmpty ? null : refresh;
          _setExpiry(int.tryParse('${m['expiresIn'] ?? ''}') ?? 3600);
          await _persist();
          return true;
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('firebase_auth.L1275', e, stackTrace: st);
        }
      }
      return false;
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('firebase_auth.L1278', e, stackTrace: st);
      return false;
    }
  }

  /// تحديث التوكن عبر `securetoken` باستخدام الـ refresh token، مع تمييز
  /// الرفض النهائي الصريح مقابل الفشل المؤقت (شبكة/مهلة/5xx) حمايةً لهوية العضو.
  static Future<_AnonRefreshOutcome> _refreshAnonymous(String key) async {
    final currentRefresh = (_anonRefreshToken ?? '').trim();
    if (currentRefresh.isEmpty) return _AnonRefreshOutcome.transientFailure;
    try {
      final res = await http
          .post(
            Uri.parse('https://securetoken.googleapis.com/v1/token?key=$key'),
            headers: {
              'Content-Type': 'application/x-www-form-urlencoded',
            },
            body: 'grant_type=refresh_token&refresh_token='
                '${Uri.encodeComponent(currentRefresh)}',
          )
          .timeout(const Duration(seconds: 15));
      if (res.statusCode < 200 || res.statusCode >= 300) {
        final bodyUpper = res.body.toUpperCase();
        final isPermanentRejection =
            (res.statusCode == 400 || res.statusCode == 401) &&
                (bodyUpper.contains('INVALID_REFRESH_TOKEN') ||
                    bodyUpper.contains('TOKEN_EXPIRED') ||
                    bodyUpper.contains('USER_DISABLED') ||
                    bodyUpper.contains('USER_NOT_FOUND') ||
                    bodyUpper.contains('INVALID_GRANT'));
        return isPermanentRejection
            ? _AnonRefreshOutcome.permanentFailure
            : _AnonRefreshOutcome.transientFailure;
      }
      final m = jsonDecode(utf8.decode(res.bodyBytes));
      if (m is! Map) return _AnonRefreshOutcome.transientFailure;
      final tok = '${m['id_token'] ?? ''}'.trim();
      if (tok.isEmpty) return _AnonRefreshOutcome.transientFailure;
      _anonIdToken = tok;
      final uid = '${m['user_id'] ?? ''}'.trim();
      if (uid.isNotEmpty) _anonUid = uid;
      final refresh = '${m['refresh_token'] ?? ''}'.trim();
      if (refresh.isNotEmpty) _anonRefreshToken = refresh;
      _setExpiry(int.tryParse('${m['expires_in'] ?? ''}') ?? 3600);
      await _persist();
      return _AnonRefreshOutcome.ok;
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('firebase_auth.L1324', e, stackTrace: st);
      return _AnonRefreshOutcome.transientFailure;
    }
  }

  /// (401) تجديد توكن الحساب عبر `securetoken` بـ refresh token.
  static Future<String?> _refreshAccountToken() async {
    final key = effectiveFirebaseApiKey;
    final refresh = _accountRefreshToken;
    if (key.isEmpty || refresh == null || refresh.isEmpty) return null;
    try {
      final res = await http
          .post(
            Uri.parse('https://securetoken.googleapis.com/v1/token?key=$key'),
            headers: {'Content-Type': 'application/x-www-form-urlencoded'},
            body: 'grant_type=refresh_token&refresh_token='
                '${Uri.encodeComponent(refresh)}',
          )
          .timeout(const Duration(seconds: 15));
      if (res.statusCode < 200 || res.statusCode >= 300) {
        final bodyUpper = res.body.toUpperCase();
        if (res.statusCode == 400 &&
            (bodyUpper.contains('INVALID_REFRESH_TOKEN') ||
                bodyUpper.contains('TOKEN_EXPIRED') ||
                bodyUpper.contains('USER_DISABLED') ||
                bodyUpper.contains('USER_NOT_FOUND') ||
                bodyUpper.contains('INVALID_GRANT'))) {
          _accountIdToken = null;
          _accountRefreshToken = null;
          _accountExpiryMs = 0;
          await _persistAccount();
        }
        return null;
      }
      final m = jsonDecode(utf8.decode(res.bodyBytes));
      if (m is! Map) return null;
      final tok = '${m['id_token'] ?? ''}'.trim();
      if (tok.isEmpty) return null;
      _accountIdToken = tok;
      final uid = '${m['user_id'] ?? ''}'.trim();
      if (uid.isNotEmpty) _accountUid = uid;
      final rt = '${m['refresh_token'] ?? ''}'.trim();
      if (rt.isNotEmpty) _accountRefreshToken = rt;
      _accountExpiryMs =
          _computeExpiryMs(int.tryParse('${m['expires_in'] ?? ''}') ?? 3600);
      await _persistAccount();
      return tok;
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('firebase_auth.L1371', e, stackTrace: st);
      return null;
    }
  }

  /// انتهاء صالح مع هامش أمان (دقيقة) — موحّد للحساب والمجهول.
  static int _computeExpiryMs(int seconds) =>
      DateTime.now().millisecondsSinceEpoch +
      ((seconds > 0 ? seconds : 3600) * 1000) -
      const Duration(minutes: 1).inMilliseconds;

  /// حفظ جلسة الحساب (توكن + هوية) في الإعدادات بشكل مشفر.
  static Future<void> _persistAccount() async {
    final repo = _repo;
    if (repo == null) return;
    try {
      final rawTok = (_accountIdToken ?? '').trim();
      final rawRef = (_accountRefreshToken ?? '').trim();
      final encTok = rawTok.isEmpty ? '' : await TokenCipher.protect(rawTok);
      final encRef = rawRef.isEmpty ? '' : await TokenCipher.protect(rawRef);
      await repo.setSetting(accountIdTokenKey, encTok);
      await repo.setSetting(accountRefreshKey, encRef);
      await repo.setSetting(accountExpiryKey, '$_accountExpiryMs');
      if (_accountUid != null) await repo.setSetting(uidKey, _accountUid!);
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('firebase_auth.L1395', e, stackTrace: st);
    }
  }

  /// هامش أمان دقيقة قبل انتهاء الصلاحية الحقيقي.
  static void _setExpiry(int seconds) {
    _anonExpiryMs = DateTime.now().millisecondsSinceEpoch +
        (seconds * 1000) -
        const Duration(minutes: 1).inMilliseconds;
  }

  static Future<String> _resolvePersistWorkspaceId(Repo repo) async {
    try {
      final st = await repo.settings();
      final explicit =
          (st['sync.workspaceId'] ?? st['sync.groupId'] ?? '').trim();
      if (explicit.isNotEmpty) return explicit;
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('firebase_auth.L1411', e, stackTrace: st);
    }
    try {
      final active = (await repo.activeWorkspaceId()).trim();
      if (active.isNotEmpty) return active;
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('firebase_auth.L1415', e, stackTrace: st);
    }
    return '';
  }

  static Future<void> _persist({String? workspaceId}) async {
    final repo = _repo;
    if (repo == null) return;
    try {
      final rawTok = (_anonIdToken ?? '').trim();
      final rawRef = (_anonRefreshToken ?? '').trim();
      final encTok = rawTok.isEmpty ? '' : await TokenCipher.protect(rawTok);
      final encRef = rawRef.isEmpty ? '' : await TokenCipher.protect(rawRef);
      await repo.setSetting(anonUidKey, _anonUid ?? '');
      await repo.setSetting(_anonIdTokenKey, encTok);
      await repo.setSetting(_anonRefreshKey, encRef);
      await repo.setSetting(_anonExpiryKey, '$_anonExpiryMs');
      if ((_anonUid ?? '').trim().isNotEmpty) {
        final ws = (workspaceId ?? '').trim().isNotEmpty
            ? workspaceId!.trim()
            : await _resolvePersistWorkspaceId(repo);
        if (ws.isNotEmpty) {
          final devId = await ensureDeviceId(repo);
          if (devId.trim().isNotEmpty) {
            await repo.setSetting(_anonScopeKey, '$ws|$devId');
          }
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('firebase_auth.L1442', e, stackTrace: st);
    }
  }

  /// حفظ الجلسة النشطة في قاعدة بيانات المستودع المحددة (مهم بعد openForWorkspace)
  /// مع تثبيت نطاق الهوية المجهولة `cloud.anon.scope` لمنع مسح جلسة العضو المعتمدة.
  static Future<void> persistActiveSession(
    Repo repo, {
    String? workspaceId,
  }) async {
    _repo = repo;
    await _persist(workspaceId: workspaceId);
    if (hasAccountSession) {
      await _persistAccount();
    }
  }
}

/// بيانات اعتماد عشوائية مولّدة عبر `Random.secure()` و `UUID v4` (غير حتمية).
class RandomDeviceCredentials {
  final String randomId;
  final String email;
  final String password;

  const RandomDeviceCredentials({
    required this.randomId,
    required this.email,
    required this.password,
  });
}

/// مخزن أسرار مشفّر (`FlutterSecureStorage`) يحفظ بيانات الاعتماد العشوائية
/// مشفرة عبر `TokenCipher` (مفتاح 32 بايت عشوائي مستقل عن قاعدة البيانات).
class FlutterSecureStorage {
  const FlutterSecureStorage();

  static const _emailStorageKey = 'secure.random_device.email';
  static const _passwordStorageKey = 'secure.random_device.password';
  static const _idStorageKey = 'secure.random_device.uuid';

  Future<void> write({
    required String key,
    required String value,
    Repo? repo,
  }) async {
    final encrypted = await TokenCipher.protect(value);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(key, encrypted);
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('firebase_auth.L1490', e, stackTrace: st);
    }
    if (repo != null) {
      try {
        await repo.setSetting(key, encrypted);
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('firebase_auth.L1494', e, stackTrace: st);
      }
    }
  }

  Future<String?> read({
    required String key,
    Repo? repo,
  }) async {
    String raw = '';
    try {
      final prefs = await SharedPreferences.getInstance();
      raw = (prefs.getString(key) ?? '').trim();
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('firebase_auth.L1506', e, stackTrace: st);
    }
    if (raw.isEmpty && repo != null) {
      try {
        final st = await repo.settings();
        raw = (st[key] ?? '').trim();
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('firebase_auth.L1511', e, stackTrace: st);
      }
    }
    if (raw.isEmpty) return null;
    final revealed = (await TokenCipher.reveal(raw)).trim();
    return revealed.isEmpty ? null : revealed;
  }

  Future<RandomDeviceCredentials> readOrCreateRandomCredentials({
    Repo? repo,
  }) async {
    final existingId = await read(key: _idStorageKey, repo: repo);
    final existingEmail = await read(key: _emailStorageKey, repo: repo);
    final existingPassword = await read(key: _passwordStorageKey, repo: repo);

    if (existingId != null &&
        existingEmail != null &&
        existingPassword != null &&
        existingEmail.isNotEmpty &&
        existingPassword.isNotEmpty) {
      return RandomDeviceCredentials(
        randomId: existingId,
        email: existingEmail,
        password: existingPassword,
      );
    }

    final randomId = _generateSecureUuidV4().replaceAll('-', '');
    final randomSecret = _generateSecureSecret(24);
    final email = 'u-$randomId@anon-auth.invalid';
    final password = 'Rn!$randomSecret#9aZ';

    await write(key: _idStorageKey, value: randomId, repo: repo);
    await write(key: _emailStorageKey, value: email, repo: repo);
    await write(key: _passwordStorageKey, value: password, repo: repo);

    return RandomDeviceCredentials(
      randomId: randomId,
      email: email,
      password: password,
    );
  }

  static String _generateSecureUuidV4() {
    final rnd = Random.secure();
    final bytes = List<int>.generate(16, (_) => rnd.nextInt(256));
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    String hex(int b) => b.toRadixString(16).padLeft(2, '0');
    final h = bytes.map(hex).join();
    return '${h.substring(0, 8)}-${h.substring(8, 12)}-'
        '${h.substring(12, 16)}-${h.substring(16, 20)}-${h.substring(20)}';
  }

  static String _generateSecureSecret(int byteLength) {
    final rnd = Random.secure();
    final bytes = List<int>.generate(byteLength, (_) => rnd.nextInt(256));
    return base64Url.encode(bytes).replaceAll('=', '');
  }
}
