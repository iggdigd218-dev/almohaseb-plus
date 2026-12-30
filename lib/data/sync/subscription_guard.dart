// 🔒 محرك الفترة التجريبية الذكية (30-Day Free Trial Engine).
//
// المبادئ الصارمة:
//  1) توقيت الخادم حصراً: التفعيل يُختم بـ {".sv":"timestamp"} على فيربيس،
//     والتحقق يقارن expires_at بوقت الخادم المُستنتج من ختم write-back —
//     لا اعتماد على DateTime.now() للهاتف إطلاقاً في قرار الصلاحية.
//  2) مقاومة التصفير: البصمة العتادية للجهاز تُسجل في فهرس سحابي عالمي
//     (/trials/$fpHash) مستقل عن مساحة العمل — حذف التطبيق أو مسح بياناته
//     أو إنشاء مساحة جديدة يعيد نفس البصمة فيُستأنف العدّاد من سجله الأول.
//  3) بوابة مركزية واحدة (isBlocked) يستشيرها SyncEngine وCloudJoin
//     وCloudSync — انتهاء التجربة يوقف المزامنة والربط والنسخ السحابي،
//     ويبقى العمل المحلي سليماً.
import '../../core/workspace_mode.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io' show HttpDate, Platform;

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

import '../repository.dart';
import '../../core/license_model.dart';
import '../../core/diagnostic_logger.dart';
import '../../core/sfx.dart';
import 'device_id.dart';
import 'device_id.dart' as dev_id;
import 'firebase_auth_service.dart';
import 'workspace_service.dart';

/// مدة التجربة الحالية: شهر كامل (30 يوماً) — تُضبط
/// لاحقاً بتغيير هذا الثابت وحده.
const Duration kTrialDuration = Duration(days: 30);

/// المقاعد الافتراضية لباقة المؤسسات (يرفعها المشغّل من عقدة الاشتراك
/// السحابية `max_devices` بحسب الباقة المباعة).
const int kDefaultEnterpriseSeats = 5;

/// هامش تسامح لانحراف الشبكة عند إسناد وقت الخادم (ثوانٍ قليلة).
const int kServerSkewToleranceMs = 5000;

/// مفاتيح المزايا الثمانية في عقدة features السحابية — القيم الافتراضية
/// حسب الخطة: أثناء التجربة والاشتراك الفعّال كل شيء مفتوح؛ فردي منتهٍ
/// تُقفل مزاياه المدفوعة؛ مؤسسة منتهية تُجمَّد سحابتها.
class PlanFeatures {
  final bool canUseCategories;
  final bool canSendNotifications;
  final bool canCloudBackup;
  final bool canRestoreData;
  final bool canAdvancedSearch;
  final bool multiDeviceSync;
  final bool rolePermissions;
  final bool auditLog;
  final bool cloudSync;
  final bool multiBranch;
  final bool multiUser;
  final bool advancedInvoicing;
  final bool allowCloudMediaSync;

  const PlanFeatures({
    required this.canUseCategories,
    required this.canSendNotifications,
    required this.canCloudBackup,
    required this.canRestoreData,
    required this.canAdvancedSearch,
    required this.multiDeviceSync,
    required this.rolePermissions,
    required this.auditLog,
    this.cloudSync = true,
    this.multiBranch = true,
    this.multiUser = true,
    this.advancedInvoicing = true,
    this.allowCloudMediaSync = false,
  });

  static const allOn = PlanFeatures(
    canUseCategories: true,
    canSendNotifications: true,
    canCloudBackup: true,
    canRestoreData: true,
    canAdvancedSearch: true,
    multiDeviceSync: true,
    rolePermissions: true,
    auditLog: true,
    cloudSync: true,
    multiBranch: true,
    multiUser: true,
    advancedInvoicing: true,
    allowCloudMediaSync: false,
  );

  /// فردي منتهي التجربة: يبقى التسجيل والحركات اليومية محلياً فقط.
  static const individualLocked = PlanFeatures(
    canUseCategories: false,
    canSendNotifications: false,
    canCloudBackup: false,
    canRestoreData: false,
    canAdvancedSearch: false,
    multiDeviceSync: false,
    rolePermissions: false,
    auditLog: false,
    cloudSync: false,
    multiBranch: false,
    multiUser: false,
    advancedInvoicing: false,
    allowCloudMediaSync: false,
  );

  /// الوضع المحلي المستقل (بدون تسجيل بالبريد): كل المزايا المحلية مفتوحة
  /// بالكامل (التصنيفات والتنبيهات والبحث والفوترة والنسخ والاستعادة)،
  /// بينما تعدد الأجهزة والمزامنة السحابية والأدوار مقفلة حتى التسجيل أو الاشتراك.
  static const localStandalone = PlanFeatures(
    canUseCategories: true,
    canSendNotifications: true,
    canCloudBackup: true,
    canRestoreData: true,
    canAdvancedSearch: true,
    multiDeviceSync: false,
    rolePermissions: false,
    auditLog: false,
    cloudSync: false,
    multiBranch: false,
    multiUser: false,
    advancedInvoicing: true,
    allowCloudMediaSync: false,
  );

  /// التجربة التلقائية لمدة 30 يوماً عند التسجيل بالبريد / Google:
  /// معظم المزايا المتقدمة مفتوحة باستثناء تعدد الأجهزة والموظفين (جهاز واحد ضمن المنشأة).
  static const trialSingleDevice = PlanFeatures(
    canUseCategories: true,
    canSendNotifications: true,
    canCloudBackup: true,
    canRestoreData: true,
    canAdvancedSearch: true,
    multiDeviceSync: false,
    rolePermissions: true,
    auditLog: true,
    cloudSync: true,
    multiBranch: false,
    multiUser: false,
    advancedInvoicing: true,
    allowCloudMediaSync: false,
  );

  factory PlanFeatures.fromMap(Map<String, dynamic>? m) {
    if (m == null) return allOn;
    bool b(String k, bool dflt) {
      final v = m[k];
      return v is bool ? v : dflt;
    }

    return PlanFeatures(
      canUseCategories: b('can_use_categories', true),
      canSendNotifications: b('can_send_notifications', true),
      canCloudBackup: b('can_cloud_backup', b('cloud_backup', true)),
      canRestoreData: b('can_restore_data', true),
      canAdvancedSearch: b('can_advanced_search', true),
      multiDeviceSync: b('multi_device_sync', b('multi_user', true)),
      rolePermissions: b('role_permissions', true),
      auditLog: b('audit_log', true),
      cloudSync: b('cloud_sync', true),
      multiBranch: b('multi_branch', true),
      multiUser: b('multi_user', true),
      advancedInvoicing: b('advanced_invoicing', true),
      allowCloudMediaSync:
          b('allow_cloud_media_sync', b('cloud_media_sync', false)),
    );
  }

  Map<String, Object?> toMap() => {
        'can_use_categories': canUseCategories,
        'can_send_notifications': canSendNotifications,
        'can_cloud_backup': canCloudBackup,
        'can_restore_data': canRestoreData,
        'can_advanced_search': canAdvancedSearch,
        'multi_device_sync': multiDeviceSync,
        'role_permissions': rolePermissions,
        'audit_log': auditLog,
        'cloud_sync': cloudSync,
        'multi_branch': multiBranch,
        'multi_user': multiUser,
        'advanced_invoicing': advancedInvoicing,
        'allow_cloud_media_sync': allowCloudMediaSync,
      };

  PlanFeatures copyWith({bool? allowCloudMediaSync}) => PlanFeatures(
        canUseCategories: canUseCategories,
        canSendNotifications: canSendNotifications,
        canCloudBackup: canCloudBackup,
        canRestoreData: canRestoreData,
        canAdvancedSearch: canAdvancedSearch,
        multiDeviceSync: multiDeviceSync,
        rolePermissions: rolePermissions,
        auditLog: auditLog,
        cloudSync: cloudSync,
        multiBranch: multiBranch,
        multiUser: multiUser,
        advancedInvoicing: advancedInvoicing,
        allowCloudMediaSync: allowCloudMediaSync ?? this.allowCloudMediaSync,
      );
}

/// حالة الاشتراك كما تُقرأ من السحابة.
class SubscriptionState {
  /// trial | active | expired | none (لا سحابة مهيأة).
  final String status;

  /// individual | enterprise — يُستنتج تلقائياً (مستقل=فردي، مجموعة=مؤسسة).
  final String planType;

  /// الحد الأقصى للأجهزة (1 للفردي؛ بحسب الباقة للمؤسسة).
  final int maxDevices;

  final int createdAtMs; // ختم خادم فيربيس (ملي ثانية).
  final int expiresAtMs; // ختم خادم.
  final bool isActive;
  final bool isFrozen;
  final String deviceFingerprint;

  /// مفاتيح المزايا من عقدة features السحابية.
  final PlanFeatures features;

  /// وقت الخادم التقريبي لحظة آخر فحص (server_ts المرجعي).
  final int serverNowMs;

  const SubscriptionState({
    required this.status,
    this.planType = 'individual',
    this.maxDevices = 1,
    required this.createdAtMs,
    required this.expiresAtMs,
    required this.isActive,
    this.isFrozen = false,
    required this.deviceFingerprint,
    this.features = PlanFeatures.allOn,
    required this.serverNowMs,
  });

  /// هل انتهت التجربة؟ المقارنة بوقت الخادم حصراً.
  bool get expired =>
      // (دفعة التدقيق) «unactivated» منشأة حديثة بانتظار الترخيص — ليست
      // اشتراكاً منتهياً ولا تُحسب كذلك في أي بوابة.
      status != 'unactivated' &&
      !isFrozen &&
      status != 'active' &&
      expiresAtMs > 0 &&
      serverNowMs >= expiresAtMs;

  /// هل الاشتراك مدفوع وفعّال؟
  bool get isSubscribed => status == 'active' && !isFrozen;

  /// هل الميزة المدفوعة مفتوحة الآن؟ (تجربة سارية أو اشتراك فعّال +
  /// مفتاح الميزة نفسه غير مطفأ من الخادم).
  bool featureUnlocked(bool Function(PlanFeatures) pick) {
    if (status == 'none') return pick(features); // الوضع المحلي المستقل: تطبيق قيود المزايا المحلية.
    if (expired && !isSubscribed) return false;
    return pick(features);
  }

  /// المتبقي بالملي ثانية (0 عند الانتهاء). بوقت الخادم.
  int get remainingMs =>
      expired ? 0 : (expiresAtMs - serverNowMs).clamp(0, 1 << 62);

  Duration get remaining => Duration(milliseconds: remainingMs);

  static const none = SubscriptionState(
    status: 'none',
    createdAtMs: 0,
    expiresAtMs: 0,
    isActive: true,
    deviceFingerprint: '',
    features: PlanFeatures.localStandalone,
    serverNowMs: 0,
  );
}

/// المزايا المتقدمة الخاضعة للتقييد في الحساب المقيد (دفعة 65).
enum Feature {
  /// إشعارات ومطالبات الديون عبر واتساب.
  whatsappClaims,

  /// قوالب رسائل مخصصة.
  customTemplates,

  /// تصدير التقارير وكشوف الحساب (PDF / Excel).
  reportsExport,

  /// شعار المتجر على الفواتير والإيصالات الحرارية.
  storeLogo,
}

/// ختم التطبيق الذي يظهر على مخرجات الحساب المقيد (رسائل واتساب، PDF).
///
/// الفلسفة (بقرار صريح): **بدل إغلاق الباب، نترك أثراً لطيفاً**. الحظر
/// الكامل كان يحرم مستخدماً محلياً من مزايا يستعملها يومياً بلا أي نفع
/// مقابل؛ الختم يُبقي الميزة تعمل كاملة ويمنح دافعاً واضحاً للترقية
/// لإزالته — وهو ما يعبّر عنه المستخدم بـ «الشعارات الجمالية».
const String kWatermarkText = 'تمت عبر تطبيق المحاسب (Almohaseb)';

/// مستوى الوصول إلى ميزة مدفوعة (دفعة 65-ب) — بديل الحظر الثنائي.
enum FeatureAccess {
  /// وصول كامل: بلا ختم وبلا تقليص.
  full,

  /// مسموح **وموسوم**: الميزة تعمل، لكن مخرجاتها تُختم، ويُكتفى في
  /// رسائل الواتساب بإجمالي الحساب دون التفصيل.
  watermarked,
}

/// الحارس المركزي للصلاحيات والمزايا (دفعة 65).
///
/// الحساب **مقيد** في حالتين:
///  ١. مستخدم فردي لم يربط حسابه بالسحابة (`status == 'none'`).
///  ٢. مسجّل بحساب Google لكن فترته التجريبية انتهت دون تجديد
///     (`expired && !isSubscribed`).
///
/// اختلاف معماري مقصود عن [SubscriptionState.featureUnlocked]: ذاك يعتبر
/// `status == 'none'` بلا قيود (لا خطة سحابية أصلاً)، وتبقى البوابات
/// القائمة عليه (`restore`، `cloud_backup`، …) كما هي كي لا يُحرم المستخدم
/// المحلي من بياناته — بينما هذا الحارس يحكم **المزايا المتقدمة** فقط.
class FeatureAccessGuard {
  FeatureAccessGuard._();

  /// هل الحساب مقيد؟
  static bool isRestricted(SubscriptionState sub) =>
      sub.status == 'none' ||
      // (دفعة التدقيق) «unactivated» ليست تقويماً — تُستثنى صراحة من
      // التقييم فلا تُوسم مخرجات منشأة لم تُرخَّص بعد.
      (sub.status != 'unactivated' && sub.expired && !sub.isSubscribed);

  /// مستوى الوصول إلى [feature]: كامل أو موسوم.
  ///
  /// التحوّل الجوهري: الحساب المقيد **لا يُحجب** عن المزايا — الإشعارات
  /// تُرسل، والشعار مسموح، والتصدير متاح — بل تُوسم مخرجاته فقط. الحظر
  /// الكامل كان يعطّل مستخدماً محلياً عن مزايا يومية بلا مقابل، أما الختم
  /// فيحفظ إنتاجيته ويترك له سبباً مفهوماً للترقية.
  static FeatureAccess accessLevel(SubscriptionState sub, Feature feature) {
    if (isRestricted(sub)) return FeatureAccess.watermarked;
    final unlocked = sub.featureUnlocked((p) => switch (feature) {
          Feature.whatsappClaims => p.canSendNotifications,
          Feature.customTemplates => p.canSendNotifications,
          _ => true,
        });
    return unlocked ? FeatureAccess.full : FeatureAccess.watermarked;
  }

  /// هل تُوسم مخرجات [feature] بختم التطبيق؟
  static bool shouldWatermark(SubscriptionState sub, Feature feature) =>
      accessLevel(sub, feature) == FeatureAccess.watermarked;
}

/// حارس الاشتراك: التفعيل، الفحص الدوري بوقت الخادم، والبوابة المركزية.
class SubscriptionGuard {
  SubscriptionGuard._();

  /// آخر حالة مفحوصة (كاش خفيف) + لحظة فحصها بساعة أحادية محلية —
  /// نستخدم Stopwatch (monotonic) لا DateTime.now() حتى لا يكسر تقديم
  /// ساعة الهاتف حساب «العمر منذ آخر فحص».
  static SubscriptionState _last = SubscriptionState.none;
  static String _lastWorkspaceId = '';
  static final Stopwatch _sinceCheck = Stopwatch();
  static bool _everChecked = false;

  /// نافذة صلاحية الكاش قبل إعادة الفحص السحابي.
  static Duration cacheTtl = const Duration(minutes: 5);

  /// (للاختبارات) تجاوز جالب وقت الخادم — يعيد ملي ثانية خادم فيربيس.
  static Future<int> Function(String backendUrl)? debugServerNowOverride;

  static SubscriptionState get lastState => _last;

  /// حسم قيمة `allow_cloud_media_sync` الصارم من عقدة الاشتراك السحابية:
  /// يحترم القيمة الصريحة `false` بدلاً من تجاوزها ببقايا حقول قديمة `true`.
  static bool resolveAllowCloudMediaSync(Map<dynamic, dynamic> m) {
    final feat = m['features'] is Map ? m['features'] as Map : null;
    final flags = m['feature_flags'] is Map ? m['feature_flags'] as Map : null;
    if (m['allow_cloud_media_sync'] is bool) {
      return m['allow_cloud_media_sync'] as bool;
    }
    if (feat != null && feat['allow_cloud_media_sync'] is bool) {
      return feat['allow_cloud_media_sync'] as bool;
    }
    if (flags != null && flags['allow_cloud_media_sync'] is bool) {
      return flags['allow_cloud_media_sync'] as bool;
    }
    if (m['cloud_media_sync'] is bool) {
      return m['cloud_media_sync'] as bool;
    }
    if (feat != null && feat['cloud_media_sync'] is bool) {
      return feat['cloud_media_sync'] as bool;
    }
    if (flags != null && flags['cloud_media_sync'] is bool) {
      return flags['cloud_media_sync'] as bool;
    }
    return false;
  }

  /// مزامنة حالة `allow_cloud_media_sync` داخل الذاكرة فور تحديثها من خدمة التحكم السحابي.
  static void setAllowCloudMediaSync(bool enabled) {
    if (_last.features.allowCloudMediaSync == enabled) return;
    _last = SubscriptionState(
      status: _last.status,
      planType: _last.planType,
      maxDevices: _last.maxDevices,
      createdAtMs: _last.createdAtMs,
      expiresAtMs: _last.expiresAtMs,
      isActive: _last.isActive,
      isFrozen: _last.isFrozen,
      deviceFingerprint: _last.deviceFingerprint,
      features: _last.features.copyWith(allowCloudMediaSync: enabled),
      serverNowMs: _last.serverNowMs,
    );
  }

  /// قراءة محلية صارمة لصلاحية مزامنة صور الأصناف:
  /// إذا كان الإعداد المحلي `'0'` صراحةً يُمنع التمرير فوراً ولا تتجاوزه الذاكرة المؤقتة.
  static bool isLocalMediaSyncAllowed(String? settingValue) {
    final clean = (settingValue ?? '').trim();
    if (clean == '0') return false;
    if (clean == '1') return true;
    return _last.features.allowCloudMediaSync;
  }

  /// جلب البصمة العتادية الأولية غير المشفرة.
  static Future<String?> hardwareFingerprintRaw() =>
      dev_id.hardwareFingerprintRaw();

  /// تجزئة البصمة العتادية إلى مفتاح سحابي ثابت وآمن (لا نص خام يصعد).
  static String fingerprintHash(String raw) =>
      sha256.convert(utf8.encode(raw.trim())).toString().substring(0, 32);

  static String _wsRoot(String base, String ws) =>
      '${base.replaceAll(RegExp(r'/+$'), '')}/workspaces/${Uri.encodeComponent(ws)}';

  static String _trialsRoot(String base) =>
      '${base.replaceAll(RegExp(r'/+$'), '')}/trials';

  /// التحقق الصارم من الجاهزية السحابية للمنشأة قبل السماح بأي اتصال أو إنشاء عقدة
  /// `/workspaces/{workspaceId}` في السحابة:
  ///  1) وضع العضو المنضم المعتمد (`mode == 'member'`).
  ///  2) وجود القيد الصريح `cloudWorkspaceProvisioned == '1'` في جدول `settings`
  ///     (مع شفاء تلقائي للمنشآت القائمة المكتملة التي تملك معرف WS-* وبريد مالك واسماً تجارياً حقيقياً).
  static Future<bool> isWorkspaceCloudReady(Repo repo) async {
    if (debugForceLegacyWorkspaceId || debugServerNowOverride != null) {
      return true;
    }
    try {
      final mode = await repo.workspaceMode();
      if (mode == 'member') return true;

      final st = await repo.settings();
      final accountType = (st['account.type'] ?? '').toString().trim();
      final accountEmail =
          (st['account.email'] ?? st['email'] ?? '').toString().trim();

      // المستخدم المحلي المستقل بدون تسجيل بحساب جوجل لا يرتبط بالسحابة أبداً.
      if (isLocalStandaloneAccountType(accountType) &&
          accountEmail.isEmpty &&
          mode == 'standalone') {
        return false;
      }

      final provisioned = (st['cloudWorkspaceProvisioned'] ?? '').toString().trim();
      if (provisioned == '1') {
        return true;
      }
      if (provisioned == '0') {
        return false;
      }

      final curWs = repo.requireWorkspaceId.trim();
      final businessName = (st['businessName'] ?? '').toString().trim();
      final hasRealBusinessName = businessName.isNotEmpty &&
          businessName != 'متجري' &&
          businessName != 'منشأتي';
      final hasValidEmail =
          accountEmail.isNotEmpty && accountEmail.contains('@');

      // شفاء تلقائي (Auto-Heal) للمنشآت الحقيقية المسترجعة أو المرقاة من إصدار سابق
      if (curWs.isNotEmpty &&
          curWs != 'default' &&
          hasValidEmail &&
          hasRealBusinessName) {
        try {
          await repo.setSetting('cloudWorkspaceProvisioned', '1');
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('subscription_guard.L416', e, stackTrace: st);
        }
        return true;
      }

      // دعم بيئة اختبارات الوحدة عندما تهيئ الاختبارات مساحة عمل أو بريد أو رابط سحابي صريح
      if (Platform.environment.containsKey('FLUTTER_TEST') &&
          (st['onboardingCompleted'] ?? '') != '0') {
        final hasTestCloudContext = (curWs.isNotEmpty && curWs != 'default') ||
            hasValidEmail ||
            (st['cloudBackendUrl'] ?? '').toString().trim().isNotEmpty;
        if (hasTestCloudContext) {
          return true;
        }
      }

      return false;
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('subscription_guard.L432', e, stackTrace: st);
      return false;
    }
  }

  /// **المرجع الوحيد** لمعرف مساحة العمل الذي تُقرأ به عقدة الترخيص.
  ///
  /// (إصلاح 2026-09-23) مسارات الترخيص كانت تقرأ `workspaces` بـ limit 1
  /// بلا ترتيب ⇒ أول صف مُدرج (مساحة الجهاز الشخصية القديمة) حتى بعد ربطه
  /// بمجموعة — فيُحسم الترخيص على عقدة اشتراك **غير** العقدة التي يدفع
  /// إليها الجهاز ويفعّلها الأدمن («الترخيص لا يعمل»). الربط الصريح في
  /// الإعدادات هو الحكم (نفس قانون ensureWorkspace)، ثم المعرّف المحمّل.
  static Future<String> workspaceIdFor(Repo repo) async {
    try {
      final st = await repo.settings();
      final bound = (st['sync.workspaceId'] ?? '').toString().trim();
      if (bound.isNotEmpty &&
          (bound != 'default' || debugForceLegacyWorkspaceId)) {
        return bound;
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('subscription_guard.L452', e, stackTrace: st);
    }
    final cur = repo.requireWorkspaceId;
    if (cur.isNotEmpty && (cur != 'default' || debugForceLegacyWorkspaceId)) {
      return cur;
    }
    try {
      final db = await repo.database;
      final rows = await db.query(
        'workspaces',
        where: "id != 'default'",
        orderBy: 'rowid DESC',
        limit: 1,
      );
      if (rows.isNotEmpty) {
        final realId = '${rows.first['id'] ?? ''}'.trim();
        if (realId.isNotEmpty) {
          repo.debugSetWorkspaceId(realId);
          return realId;
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('subscription_guard.L472', e, stackTrace: st);
    }
    return cur;
  }

  /// وقت خادم فيربيس الحقيقي — بطبقتين مؤمّنتين:
  ///  1) الأساس: كتابة {".sv":"timestamp"} وقراءة الناتج (الختم يحسبه
  ///     خادم فيربيس نفسه — الكتابة المشوّهة من عميل متلاعب لا تغيّره،
  ///     وقواعد الأمان يمكنها حصر هذا المسار دون كسر الآلية).
  ///  2) تحقق تقاطعي + احتياط: ترويسة HTTP `Date` من استجابة الخادم —
  ///     إن انحرف الختم عنها انحرافاً فاحشاً (>10 دقائق) نرفض القيمة
  ///     (حماية من backend مزيف يعيد أختاماً معدلة)، وإن فشلت الكتابة
  ///     (قواعد أمان تمنعها) نعتمد الترويسة نفسها كمصدر وقت موثوق —
  ///     فهي من خادم Google ولا سبيل للعميل للتلاعب بها.
  static Future<int> serverNowMs(String backendUrl) async {
    final o = debugServerNowOverride;
    if (o != null) return o(backendUrl);
    final base = backendUrl.replaceAll(RegExp(r'/+$'), '');
    final url = '$base/server_clock.json';
    http.Response res;
    try {
      var token = await _ensureToken();
      res = await http
          .put(_withAuth(url, token),
              headers: {'Content-Type': 'application/json'},
              body: jsonEncode({'ts': {'.sv': 'timestamp'}}))
          .timeout(const Duration(seconds: 15));
      if (res.statusCode == 401 || res.statusCode == 403) {
        final fresh = await FirebaseAuthRest.forceRefreshToken();
        if (fresh != null && fresh.isNotEmpty) {
          token = fresh;
          res = await http
              .put(_withAuth(url, token),
                  headers: {'Content-Type': 'application/json'},
                  body: jsonEncode({'ts': {'.sv': 'timestamp'}}))
              .timeout(const Duration(seconds: 15));
        }
      }
      if (res.statusCode == 401 || res.statusCode == 403) {
        final regUrl = '$base/workspaces/_registry/server_clock.json';
        res = await http
            .put(_withAuth(regUrl, token),
                headers: {'Content-Type': 'application/json'},
                body: jsonEncode({'ts': {'.sv': 'timestamp'}}))
            .timeout(const Duration(seconds: 15));
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('subscription_guard.L517', e, stackTrace: st);
      return _serverNowFromDateHeader(base);
    }
    // ترويسة Date من نفس الاستجابة — للتقاطع أو الاحتياط.
    final headerMs = _parseHttpDate(res.headers['date']);
    if (res.statusCode < 200 || res.statusCode >= 300) {
      // قواعد الأمان تمنع الكتابة؟ الترويسة تكفي كمصدر خادمي موثوق.
      if (headerMs > 0) return headerMs;
      return _serverNowFromDateHeader(base);
    }
    final m = jsonDecode(res.body);
    final ts = m is Map ? (m['ts'] ?? m['now'] ?? m['timestamp']) : m;
    final tsMs = ts is int ? ts : (ts is num ? ts.toInt() : 0);
    if (tsMs > 0) {
      // تقاطع: ختم منحرف >10 دقائق عن ترويسة الخادم = مصدر مشبوه.
      const crossTolMs = 10 * 60 * 1000;
      if (headerMs > 0 && (tsMs - headerMs).abs() > crossTolMs) {
        throw StateError('server-clock-cross-check-failed');
      }
      return tsMs;
    }
    if (headerMs > 0) return headerMs;
    throw StateError('server-clock-bad-payload');
  }

  /// احتياط: وقت الخادم من ترويسة HTTP Date لطلب قراءة خفيف (لا كتابة).
  static Future<int> _serverNowFromDateHeader(String base) async {
    final token = await _ensureToken();
    final res = await http
        .get(_withAuth('$base/server_clock.json', token))
        .timeout(const Duration(seconds: 15));
    final ms = _parseHttpDate(res.headers['date']);
    if (ms > 0) return ms;
    throw StateError('server-clock-no-date-header');
  }

  /// تفكيك ترويسة HTTP Date (RFC 1123 بتوقيت GMT) إلى مللي ثانية UTC.
  static int _parseHttpDate(String? v) {
    if (v == null || v.isEmpty) return 0;
    try {
      return HttpDate.parse(v).millisecondsSinceEpoch;
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('subscription_guard.L558', e, stackTrace: st);
      return 0;
    }
  }

  /// تفعيل التجربة عند أول إعداد سحابي لمساحة العمل:
  ///  1) فحص فهرس /trials/$fp — بصمة سبق أن استهلكت تجربة تستأنف سجلها
  ///     الأصلي (منع التصفير بإعادة التثبيت/مساحة جديدة).
  ///  2) وإلا: كتابة سجل جديد بختم خادم، ثم write-back لحساب expires_at
  ///     خادمياً (created_at + kTrialDuration) وتثبيته رقماً.
  static Future<SubscriptionState> ensureTrialStarted(
    Repo repo, {
    required String backendUrl,
    required String workspaceId,
  }) async {
    final devId = await ensureDeviceId(repo);
    final raw = await hardwareFingerprintRaw() ?? 'fallback:$devId';
    final hwFp = fingerprintHash(raw);
    // (معمارية حساب Google) الترخيص والفترة التجريبية يتبعان الحساب إن
    // سجّل المستخدم دخوله — فيبقيان معه عند تغيير الهاتف. بلا حساب:
    // بصمة العتاد كما كان (لا كسر للمستخدمين القائمين).
    final acctUid =
        ((await repo.settings())['account.uid'] ?? '').trim();
    final fp = acctUid.isEmpty ? hwFp : fingerprintHash('uid:$acctUid');
    final wsSub = '${_wsRoot(backendUrl, workspaceId)}/subscription.json';
    final trialIdx = '${_trialsRoot(backendUrl)}/$fp.json';
    final hwTrialIdx = '${_trialsRoot(backendUrl)}/$hwFp.json';
    // (الخطط المزدوجة) plan_type يُستنتج تلقائياً: العمل المنفرد = فردي؛
    // مجموعة قائمة (host/member) = مؤسسة بمقاعدها الافتراضية.
    final planType = await _detectPlanType(repo);
    final maxDevices =
        planType == 'enterprise' ? kDefaultEnterpriseSeats : 1;

    final st = await repo.settings();
    final clientName =
        (st['sync.deviceName'] ?? st['account.name'] ?? '').trim();
    final storeName = (st['businessName'] ?? '').trim();
    final phone = (st['phone'] ?? st['whatsapp'] ?? '').trim();
    final ownerEmail =
        (st['account.email'] ?? st['email'] ?? '').trim().toLowerCase();
    final licenseKey = generateLicenseKey(devId);
    final trialFeatures = planType == 'enterprise'
        ? PlanFeatures.allOn
        : PlanFeatures.trialSingleDevice;

    // (1) عقدة المساحة موجودة مسبقاً؟ لا إعادة تفعيل أبداً — نعيد قراءتها.
    //     (يشمل المستخدمين القدامى الذين هُيّئت عقدتهم في إقلاع سابق أو المنشآت بحالة unactivated أو active.)
    final existing = await _readJson(wsSub);
    if (existing != null &&
        ('${existing['status'] ?? ''}' == 'active' ||
            '${existing['status'] ?? ''}' == 'unactivated' ||
            ((existing['expires_at'] is num) &&
                (existing['expires_at'] as num) > 0))) {
      return _stateFrom(existing, await serverNowMs(backendUrl));
    }
    if (existing == null &&
        (st['subscription.status'] ?? '').trim() == 'unactivated') {
      return initUnactivatedSubscription(
        repo,
        backendUrl: backendUrl,
        workspaceId: workspaceId,
      );
    }

    // منع بدء فترة تجريبية في الوضع المحلي غير المسجل أو قبل استكمال بيانات المنشأة:
    // الاستخدام المحلي لا يُحتسب ضمن الفترة التجريبية إطلاقاً.
    final isExplicitTestWs =
        Platform.environment.containsKey('FLUTTER_TEST') &&
            workspaceId.trim().isNotEmpty &&
            workspaceId.trim() != 'default';
    if (existing == null &&
        !isExplicitTestWs &&
        !(await isWorkspaceCloudReady(repo))) {
      return SubscriptionState.none;
    }
    // (1-ب) إصلاح عقدة نصف مكتوبة (انقطاع بين خطوتي الكتابة): created_at
    //     الخادمي موجود لكن expires_at لم يُثبَّت — نكمل الحساب من الختم
    //     الأصلي نفسه دون أي تصفير للعداد.
    if (existing != null) {
      final priorCreated = _asInt(existing['created_at']);
      if (priorCreated > 0) {
        final repaired = {
          ...existing,
          'clientName': clientName.isNotEmpty
              ? clientName
              : '${existing['clientName'] ?? existing['client_name'] ?? ''}',
          'storeName': storeName.isNotEmpty
              ? storeName
              : '${existing['storeName'] ?? existing['store_name'] ?? ''}',
          'phone': phone.isNotEmpty ? phone : '${existing['phone'] ?? ''}',
          'deviceId': devId,
          'licenseKey': licenseKey,
          'expiryDate': priorCreated + kTrialDuration.inMilliseconds,
          'status': '${existing['status'] ?? 'trial'}',
          'client_name': clientName,
          'store_name': storeName,
          'device_id': devId,
          'license_key': licenseKey,
          'created_at': priorCreated,
          'expires_at': priorCreated + kTrialDuration.inMilliseconds,
          'is_active': existing['is_active'] != false,
          'device_fingerprint':
              '${existing['device_fingerprint'] ?? ''}'.isNotEmpty
                  ? existing['device_fingerprint']
                  : fp,
        };
        await _putJson(wsSub, repaired);
        await _putJson(trialIdx, {
          ...repaired,
          'workspace_id': workspaceId,
          'first_seen': priorCreated,
          // معرف الجهاز صراحة: تطبيق الأدمن يطابق DEVICE-… مباشرة.
          'device_id': devId,
        });
        return _stateFrom(
            Map<String, dynamic>.from(repaired), await serverNowMs(backendUrl));
      }
    }

    // (2) فهرس البصمة العالمي: تجربة سابقة لنفس الهوية = استئناف لا تصفير.
    //     مع حساب Google: نفحص فهرس الحساب أولاً، ثم فهرس العتاد —
    //     تسجيل الدخول لا يصفّر تجربة بدأت قبل الربط على نفس الجهاز.
    //     مهم: لا ننسخ حالة unactivated الخاصة بمنشأة أخرى إلى هذه المنشأة،
    //     ولا ننسخ اشتراك منشأة أخرى مختلفة المعرف إلا إذا كان لنفس هذه المنشأة.
    var prior = await _readJson(trialIdx);
    if (prior == null && fp != hwFp) {
      prior = await _readJson(hwTrialIdx);
    }
    final priorWs =
        '${prior?['workspace_id'] ?? prior?['workspaceId'] ?? ''}'.trim();
    final priorStatus = '${prior?['status'] ?? 'trial'}'.trim();
    if (prior != null &&
        priorStatus != 'unactivated' &&
        (prior['expires_at'] is num) &&
        (prior['expires_at'] as num) > 0 &&
        (priorWs.isEmpty ||
            priorWs == workspaceId ||
            priorStatus != 'active')) {
      final resumedStatus = (priorWs == workspaceId) ? priorStatus : 'trial';
      final resumed = {
        'clientName': clientName.isNotEmpty
            ? clientName
            : '${prior['clientName'] ?? prior['client_name'] ?? ''}',
        'storeName': storeName.isNotEmpty
            ? storeName
            : '${prior['storeName'] ?? prior['store_name'] ?? ''}',
        'phone': phone.isNotEmpty
            ? phone
            : '${prior['phone'] ?? prior['whatsapp'] ?? ''}',
        if (ownerEmail.isNotEmpty) 'owner_email': ownerEmail,
        'deviceId': devId,
        'licenseKey': licenseKey,
        'expiryDate': prior['expires_at'],
        'status': resumedStatus,
        'plan_type': planType,
        'max_devices': maxDevices,
        'created_at': prior['created_at'],
        'expires_at': prior['expires_at'],
        'is_active': true,
        'device_fingerprint': fp,
        'features': (resumedStatus == 'active'
                ? PlanFeatures.allOn
                : trialFeatures)
            .toMap(),
        'resumed': true,
      };
      await _putJson(wsSub, resumed);
      // ترقيع الفهرس القديم: سجلات ما قبل هذا الإصدار بلا device_id —
      // نضيفه ليتمكن تطبيق الأدمن من المطابقة المباشرة.
      if ('${prior['device_id'] ?? ''}'.isEmpty) {
        await _putJson(trialIdx, {
          ...prior,
          'workspace_id': '${prior['workspace_id'] ?? ''}'.isEmpty
              ? workspaceId
              : prior['workspace_id'],
          'device_id': devId,
        });
      }
      return _stateFrom(resumed, await serverNowMs(backendUrl));
    }

    // (3) تفعيل جديد: ختم خادم ثم تثبيت expires_at رقمياً من قيمة الخادم
    //     المكتوبة فعلاً (write-back) — الحساب خادمي بالكامل.
    await _putJson(wsSub, {
      'clientName': clientName,
      'storeName': storeName,
      'phone': phone,
      if (ownerEmail.isNotEmpty) 'owner_email': ownerEmail,
      'deviceId': devId,
      'licenseKey': licenseKey,
      'expiryDate': 0,
      'status': 'trial',
      'client_name': clientName,
      'store_name': storeName,
      'device_id': devId,
      'license_key': licenseKey,
      'plan_type': planType,
      'max_devices': maxDevices,
      'created_at': {'.sv': 'timestamp'},
      'expires_at': 0,
      'is_active': true,
      'device_fingerprint': fp,
      'features': trialFeatures.toMap(),
    });
    final written = await _readJson(wsSub) ?? {};
    final rawCreated = _asInt(written['created_at']);
    final createdMs =
        rawCreated > 0 ? rawCreated : await serverNowMs(backendUrl);
    final expiresMs = createdMs + kTrialDuration.inMilliseconds;
    final finalRec = {
      'clientName': clientName,
      'storeName': storeName,
      'phone': phone,
      if (ownerEmail.isNotEmpty) 'owner_email': ownerEmail,
      'deviceId': devId,
      'licenseKey': licenseKey,
      'expiryDate': expiresMs,
      'status': 'trial',
      'client_name': clientName,
      'store_name': storeName,
      'device_id': devId,
      'license_key': licenseKey,
      'plan_type': planType,
      'max_devices': maxDevices,
      'created_at': createdMs,
      'expires_at': expiresMs,
      'is_active': true,
      'device_fingerprint': fp,
      'features': trialFeatures.toMap(),
    };
    await _putJson(wsSub, finalRec);
    // فهرس البصمة العالمي — صمّام منع إعادة الاستغلال.
    await _putJson(trialIdx, {
      ...finalRec,
      'workspace_id': workspaceId,
      'first_seen': createdMs,
      // معرف الجهاز صراحة: تطبيق الأدمن يطابق DEVICE-… مباشرة.
      'device_id': devId,
    });
    // فهرس ربط الجهاز بمساحة العمل لتطبيق مدير التراخيص (O(1) lookup).
    final baseClean = backendUrl.replaceAll(RegExp(r'/+$'), '');
    final devKey = devId.replaceAll(RegExp(r'[.#$\[\]/]'), '_');
    try {
      await _putJson(
        '$baseClean/workspaces/_registry/device_index/${Uri.encodeComponent(devKey)}.json',
        {
          'workspace_id': workspaceId,
          'workspaceId': workspaceId,
          'device_id': devId,
          'license_key': licenseKey,
          'store_name': storeName,
          'client_name': clientName,
          'phone': phone,
          if (ownerEmail.isNotEmpty) 'owner_email': ownerEmail,
          'status': 'trial',
          'updated_at': createdMs,
        },
      );
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('subscription_guard.L816', e, stackTrace: st);
    }
    return _stateFrom(finalRec, createdMs);
  }

  /// تسجيل اشتراك المنشأة الجديدة بحالة «غير مفعل» (`unactivated`) حتى يتم الترخيص،
  /// مع ربط معرف الجهاز ومفتاح الترخيص في الفهرس السحابي لتطبيق الإدارة.
  static Future<SubscriptionState> initUnactivatedSubscription(
    Repo repo, {
    required String backendUrl,
    required String workspaceId,
  }) async {
    final devId = await ensureDeviceId(repo);
    final raw = await hardwareFingerprintRaw() ?? 'fallback:$devId';
    final hwFp = fingerprintHash(raw);
    final st = await repo.settings();
    final acctUid = (st['account.uid'] ?? '').trim();
    final fp = acctUid.isEmpty ? hwFp : fingerprintHash('uid:$acctUid');
    final clientName =
        (st['sync.deviceName'] ?? st['account.name'] ?? '').trim();
    final storeName = (st['businessName'] ?? '').trim();
    final phone = (st['phone'] ?? st['whatsapp'] ?? '').trim();
    final email = (st['account.email'] ?? st['email'] ?? '').trim();
    final licenseKey = generateLicenseKey(devId);
    final nowLocal = DateTime.now().millisecondsSinceEpoch;

    final unactivatedRec = <String, Object?>{
      'clientName': clientName,
      'storeName': storeName,
      'phone': phone,
      if (email.isNotEmpty) 'owner_email': email.toLowerCase(),
      'deviceId': devId,
      'licenseKey': licenseKey,
      'expiryDate': 0,
      'status': 'unactivated',
      'client_name': clientName,
      'store_name': storeName,
      'device_id': devId,
      'license_key': licenseKey,
      'plan_type': 'enterprise',
      'max_devices': kDefaultEnterpriseSeats,
      'created_at': nowLocal,
      'expires_at': 0,
      'is_active': false,
      'device_fingerprint': fp,
      'features': PlanFeatures.individualLocked.toMap(),
    };

    if (backendUrl.trim().isNotEmpty) {
      final wsSub = '${_wsRoot(backendUrl, workspaceId)}/subscription.json';
      final baseClean = backendUrl.replaceAll(RegExp(r'/+$'), '');
      final devKey = devId.replaceAll(RegExp(r'[.#$\[\]/]'), '_');
      try {
        await _putJson(wsSub, unactivatedRec);
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('subscription_guard.L869', e, stackTrace: st);
      }
      try {
        await _putJson(
          '$baseClean/workspaces/_registry/device_index/${Uri.encodeComponent(devKey)}.json',
          {
            'workspace_id': workspaceId,
            'workspaceId': workspaceId,
            'device_id': devId,
            'license_key': licenseKey,
            'store_name': storeName,
            'client_name': clientName,
            'phone': phone,
            'status': 'unactivated',
            'updated_at': nowLocal,
          },
        );
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('subscription_guard.L885', e, stackTrace: st);
      }
    }

    final subState = _stateFrom(
        Map<String, dynamic>.from(unactivatedRec), nowLocal);
    _cache(subState, workspaceId);
    await _persist(repo, subState);
    return subState;
  }

  /// تسجيل طلب تفعيل / ترخيص جديد مع إرفاق كافة بيانات المنشأة والمسؤول،
  /// وضمان وجود عقدتي `subscription.json` و `meta.json` للمنشأة في السحابة
  /// ليظهر الحساب فوراً في تطبيق الإدارة (`admin_app`).
  static Future<void> registerLicenseRequest(
    Repo repo, {
    required String backendUrl,
    required String workspaceId,
    required String clientName,
    required String storeName,
    required String phone,
    required String deviceId,
    required String licenseKey,
  }) async {
    final wsClean = workspaceId.trim();
    if (wsClean.isEmpty || wsClean == 'default') {
      return;
    }
    final devId = deviceId.isNotEmpty ? deviceId : await ensureDeviceId(repo);
    final key = licenseKey.isNotEmpty ? licenseKey : generateLicenseKey(devId);
    final raw = await hardwareFingerprintRaw() ?? 'fallback:$devId';
    final hwFp = fingerprintHash(raw);
    final st = await repo.settings();
    final email = (st['account.email'] ?? st['email'] ?? '').trim().toLowerCase();
    final acctUid = (st['account.uid'] ?? '').trim();
    final fp = acctUid.isEmpty ? hwFp : fingerprintHash('uid:$acctUid');
    final trialIdx = '${_trialsRoot(backendUrl)}/$hwFp.json';
    final wsRootUrl = _wsRoot(backendUrl, wsClean);
    final reqPath = '$wsRootUrl/license_request.json';
    final wsSubPath = '$wsRootUrl/subscription.json';
    final wsMetaPath = '$wsRootUrl/meta.json';
    final baseClean = backendUrl.replaceAll(RegExp(r'/+$'), '');
    final devKey = devId.replaceAll(RegExp(r'[.#$\[\]/]'), '_');
    final nowMs = DateTime.now().millisecondsSinceEpoch;

    final data = <String, Object?>{
      'clientName': clientName,
      'storeName': storeName,
      'phone': phone,
      if (email.isNotEmpty) 'owner_email': email,
      if (email.isNotEmpty) 'email': email,
      'deviceId': devId,
      'licenseKey': key,
      'requested_at': {'.sv': 'timestamp'},
      'workspace_id': wsClean,
      'client_name': clientName,
      'store_name': storeName,
      'device_id': devId,
      'license_key': key,
    };
    try {
      await _putJson(reqPath, data);
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('subscription_guard.L946', e, stackTrace: st);
    }

    // ضمان وجود وتحديث عقدة اشتراك المنشأة وميتاداتا المساحة ليراها تطبيق الأدمن فوراً
    try {
      final existingSub = await _readJson(wsSubPath);
      if (existingSub == null) {
        await _putJson(wsSubPath, {
          'clientName': clientName,
          'storeName': storeName,
          'phone': phone,
          if (email.isNotEmpty) 'owner_email': email,
          'deviceId': devId,
          'licenseKey': key,
          'expiryDate': 0,
          'status': 'unactivated',
          'client_name': clientName,
          'store_name': storeName,
          'device_id': devId,
          'license_key': key,
          'plan_type': 'enterprise',
          'max_devices': kDefaultEnterpriseSeats,
          'created_at': nowMs,
          'expires_at': 0,
          'is_active': false,
          'device_fingerprint': fp,
          'features': PlanFeatures.individualLocked.toMap(),
        });
      } else {
        await _putJson(wsSubPath, {
          ...existingSub,
          'clientName': clientName,
          'storeName': storeName,
          'phone': phone,
          if (email.isNotEmpty) 'owner_email': email,
          'deviceId': devId,
          'licenseKey': key,
          'client_name': clientName,
          'store_name': storeName,
          'device_id': devId,
          'license_key': key,
        });
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('subscription_guard.L988', e, stackTrace: st);
    }

    try {
      final existingMeta = await _readJson(wsMetaPath) ?? const <String, dynamic>{};
      await _putJson(wsMetaPath, {
        ...existingMeta,
        'workspace_id': wsClean,
        'name': storeName,
        'business_name': storeName,
        'owner_name': clientName,
        'phone': phone,
        if (email.isNotEmpty) 'owner_email': email,
        if (acctUid.isNotEmpty) 'owner_uid': acctUid,
        'updated_at': DateTime.now().toIso8601String(),
      });
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('subscription_guard.L1003', e, stackTrace: st);
    }

    try {
      final priorTrial = await _readJson(trialIdx) ?? const <String, dynamic>{};
      final priorWs =
          '${priorTrial['workspace_id'] ?? priorTrial['workspaceId'] ?? ''}'
              .trim();
      final priorActive = '${priorTrial['status'] ?? ''}' == 'active';
      // إذا كان سجل /trials/$hwFp يحمل اشتراكاً مدفوعاً لمنشأة سابقة أخرى على نفس الجهاز،
      // لا نمسح حالة اشتراك المنشأة السابقة من /trials/$hwFp، بل ننشئ/نحدث سجل المنشأة الجديدة
      // تحت مفتاح مستقل `/trials/${hwFp}_$workspaceId` بالإضافة إلى تحديث `device_index`.
      final targetTrialUrl = (priorActive &&
              priorWs.isNotEmpty &&
              priorWs != wsClean)
          ? '${_trialsRoot(backendUrl)}/${Uri.encodeComponent('${hwFp}_$wsClean')}.json'
          : trialIdx;
      final baseMap = (targetTrialUrl == trialIdx)
          ? priorTrial
          : const <String, dynamic>{};
      await _putJson(targetTrialUrl, {
        ...baseMap,
        'clientName': clientName,
        'storeName': storeName,
        'phone': phone,
        if (email.isNotEmpty) 'owner_email': email,
        'deviceId': devId,
        'licenseKey': key,
        'client_name': clientName,
        'store_name': storeName,
        'device_id': devId,
        'license_key': key,
        'workspace_id': wsClean,
        'requested_at': nowMs,
      });
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('subscription_guard.L1037', e, stackTrace: st);
    }
    try {
      await _putJson(
        '$baseClean/workspaces/_registry/device_index/${Uri.encodeComponent(devKey)}.json',
        {
          'workspace_id': wsClean,
          'workspaceId': wsClean,
          'device_id': devId,
          'license_key': key,
          'store_name': storeName,
          'client_name': clientName,
          'phone': phone,
          if (email.isNotEmpty) 'owner_email': email,
          'updated_at': nowMs,
        },
      );
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('subscription_guard.L1053', e, stackTrace: st);
    }
  }

  /// الفحص المرجعي: يقرأ العقدة ويقارن بوقت الخادم. يحدّث الكاش
  /// ويثبّت آخر حالة ناجحة محلياً (settings) حتى يبقى العدّاد ظاهراً
  /// بعد إغلاق التطبيق وفتحه ولو تعذرت الشبكة لحظة الإقلاع.
  static Future<SubscriptionState> check(
    Repo repo, {
    required String backendUrl,
    required String workspaceId,
    bool force = false,
  }) async {
    final normWs = workspaceId.trim();
    if (_lastWorkspaceId != normWs) {
      // تغيرت المنشأة النشطة: لا يجوز استخدام كاش المنشأة السابقة إطلاقاً.
      _everChecked = false;
      _last = SubscriptionState.none;
      _sinceCheck
        ..stop()
        ..reset();
    }
    if (!force &&
        _everChecked &&
        _lastWorkspaceId == normWs &&
        _sinceCheck.elapsed < cacheTtl) {
      // إسناد لحظي: نقدّم وقت الخادم المرجعي بعمر الكاش (ساعة أحادية
      // لا تتأثر بتلاعب ساعة الهاتف) — العدّاد يتجدد بين الفحوصات
      // بدل التجمد على قيمة آخر فحص.
      return _advanced();
    }
    if (!(await isWorkspaceCloudReady(repo))) {
      _cache(SubscriptionState.none, normWs);
      return SubscriptionState.none;
    }
    try {
      final wsSub = '${_wsRoot(backendUrl, workspaceId)}/subscription.json';
      var rec = await _readJson(wsSub);
      // (توافق شامل مع تطبيق مدير التراخيص) إن لم يكن الاشتراك المدفوع
      // مفعّلاً على مساحة العمل الحالية بعد، نفحص مسارات التفعيل البديلة
      // التي قد يكتب إليها الأدمن عند التفعيل بمعرف الجهاز (DEVICE-XXXX)
      // أو سجل /trials الخاص بهذه المنشأة بالذات، ونرحّل الاشتراك الفعّال
      // تلقائياً إلى مساحة العمل الحالية.
      if (rec == null || '${rec['status'] ?? ''}' != 'active') {
        try {
          final devId = await ensureDeviceId(repo);
          final raw = await hardwareFingerprintRaw() ?? 'fallback:$devId';
          final hwFp = fingerprintHash(raw);
          final acctUid =
              ((await repo.settings())['account.uid'] ?? '').trim();
          final fp =
              acctUid.isEmpty ? hwFp : fingerprintHash('uid:$acctUid');
          final baseClean = backendUrl.replaceAll(RegExp(r'/+$'), '');
          final devKey = devId.replaceAll(RegExp(r'[.#$\[\]/]'), '_');
          final isSingleDefaultWs =
              normWs == 'ws_$devKey' || normWs == devId;
          final altPaths = <String>[
            if (isSingleDefaultWs && devId.isNotEmpty) ...[
              '$baseClean/workspaces/_index/${Uri.encodeComponent(devKey)}.json',
              '$baseClean/workspaces/${Uri.encodeComponent('ws_$devKey')}/subscription.json',
            ],
            '${_trialsRoot(backendUrl)}/${Uri.encodeComponent('${hwFp}_$normWs')}.json',
            '${_trialsRoot(backendUrl)}/$fp.json',
            if (fp != hwFp) '${_trialsRoot(backendUrl)}/$hwFp.json',
          ];
          final altResults = await Future.wait<Map<String, dynamic>?>(
            altPaths.map(
              (alt) => _readJson(alt)
                  .then<Map<String, dynamic>?>((v) => v, onError: (_) => null),
            ),
          );
          for (final altRec in altResults) {
            if (altRec != null && '${altRec['status'] ?? ''}' == 'active') {
              final altWs =
                  '${altRec['workspace_id'] ?? altRec['workspaceId'] ?? ''}'
                      .trim();
              // لا نعتمد سجل بديل إلا إذا كان مخصصاً لنفس هذه المنشأة بالذات
              if (altWs.isNotEmpty && altWs == normWs) {
                rec = {...?rec, ...altRec, 'workspace_id': workspaceId};
                unawaited(_putJson(wsSub, rec).catchError((_) {}));
                break;
              }
            }
          }
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('subscription_guard.L1136', e, stackTrace: st);
        }
      }
      final now = await serverNowMs(backendUrl);
      if (rec == null ||
          (_asInt(rec['expires_at']) <= 0 &&
              '${rec['status'] ?? ''}'.trim().isEmpty)) {
        // إذا كانت الحالة المحلية المحفوظة لهذه المنشأة مدفوعة (active) وتعذرت قراءة العقدة أو حُذفت عرضاً،
        // نستعيدها من الكاش المحلي المثبّت لهذه المنشأة ونعيد كتابتها للسحابة بدلاً من تصفيرها!
        final persistedLocal = await _loadPersisted(repo, normWs);
        if (persistedLocal != null &&
            persistedLocal.status == 'active' &&
            persistedLocal.expiresAtMs > now) {
          final stSettings = await repo.settings();
          final restoredRec = <String, Object?>{
            'status': 'active',
            'is_active': true,
            'is_frozen': false,
            'plan_type': persistedLocal.planType,
            'max_devices': persistedLocal.maxDevices,
            'created_at': persistedLocal.createdAtMs,
            'expires_at': persistedLocal.expiresAtMs,
            'expiryDate': persistedLocal.expiresAtMs,
            'device_fingerprint': persistedLocal.deviceFingerprint,
            'storeName': (stSettings['businessName'] ?? '').trim(),
            'store_name': (stSettings['businessName'] ?? '').trim(),
            'clientName': (stSettings['account.name'] ?? '').trim(),
            'client_name': (stSettings['account.name'] ?? '').trim(),
            'phone': (stSettings['phone'] ?? stSettings['whatsapp'] ?? '').trim(),
            'features': persistedLocal.features.toMap(),
            'workspace_id': workspaceId,
          };
          unawaited(_putJson(wsSub, restoredRec).catchError((_) {}));
          _cache(persistedLocal, normWs);
          await _persist(repo, persistedLocal, normWs);
          return persistedLocal;
        }
        // لا عقدة اشتراك بعد (أو عقدة نبض أولية بلا تاريخ انتهاء) — فعّل التجربة الآن.
        final st = await ensureTrialStarted(repo,
            backendUrl: backendUrl, workspaceId: workspaceId);
        _cache(st, normWs);
        await _persist(repo, st, normWs);
        return st;
      }
      final st = _stateFrom(rec, now);
      final pkgName =
          '${rec['package_name'] ?? rec['packageName'] ?? ''}'.trim();
      _cache(st, normWs);
      await _persist(repo, st, normWs, pkgName);
      // (ترقيع صامت) سجلات /trials القديمة بلا device_id: نضيفه مرة
      // واحدة عند أول فحص ناجح — الأجهزة القائمة تصبح قابلة للمطابقة
      // في تطبيق الأدمن دون انتظار إعادة تفعيل.
      unawaited(_backfillTrialDeviceId(repo, backendUrl));
      return st;
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('subscription_guard.L1189', e, stackTrace: st);
      // شبكة غائبة: آخر حالة معروفة في الذاكرة لنفس المنشأة، وإلا (إقلاع جديد أو تبديل منشأة بلا
      // شبكة) الحالة المثبّتة محلياً في قاعدة بيانات هذه المنشأة — الشريط لا يختفي.
      if (_everChecked && _lastWorkspaceId == normWs) return _advanced();
      final persisted = await _loadPersisted(repo, normWs);
      if (persisted != null) {
        _cache(persisted, normWs);
        return persisted;
      }
      return _last;
    }
  }

  /// ترقيع لمرة واحدة: إضافة device_id لسجل /trials القديم إن غاب.
  static bool _backfilledOnce = false;
  static Future<void> _backfillTrialDeviceId(
      Repo repo, String backendUrl) async {
    if (_backfilledOnce) return;
    _backfilledOnce = true;
    try {
      final devId = await ensureDeviceId(repo);
      final acctUid = ((await repo.settings())['account.uid'] ?? '').trim();
      final raw = await hardwareFingerprintRaw() ?? 'fallback:$devId';
      final hwFp = fingerprintHash(raw);
      // (إصلاح 2026-09-23) الترخيص يتبع حساب Google متى سجّل المستخدم
      // دخوله، ومفتاح فهرس /trials حينئذٍ sha256('uid:…') لا بصمة العتاد.
      // الترقيع القديم كان يقرأ عقدة العتاد وحدها ⇒ سجلات العملاء
      // المرتبطين بحساب تبقى بلا device_id، فيعجز الأدمن عن مطابقة
      // DEVICE-… بها ويبدو التفعيل كأنه لم يُسجَّل. نفحص المفتاحين.
      final root = _trialsRoot(backendUrl);
      final keys = <String>{
        if (acctUid.isNotEmpty) fingerprintHash('uid:$acctUid'),
        hwFp,
      };
      for (final fp in keys) {
        final idx = '$root/$fp.json';
        final rec = await _readJson(idx);
        if (rec == null) continue; // لا سجل — جرّب المفتاح الآخر.
        if ('${rec['device_id'] ?? ''}'.isNotEmpty) continue; // مرقّع أصلاً.
        await _putJson(idx, {...rec, 'device_id': devId});
        return;
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('subscription_guard.L1231', e, stackTrace: st);
    } // تحسيني بحت — لا يعطل الفحص.
  }

  /// (للاختبارات) تنفيذ الترقيع صراحة داخل runWithClient.
  static Future<void> debugBackfillTrialDeviceId(
          Repo repo, String backendUrl) =>
      _backfillTrialDeviceId(repo, backendUrl);

  /// آخر حالة مع تقديم وقت الخادم المرجعي بعمر الكاش (monotonic).
  static SubscriptionState _advanced() {
    if (!_everChecked || _last.serverNowMs <= 0) return _last;
    // (دفعة التدقيق) إسقاط الحقول كان يعيد الحالة المستنبطة إلى
    // الافتراضات (فردي/مقعد واحد/غير مجمّد/كل المزايا) بين الفحوص —
    // تُمرَّر كاملة كما قُرأت آخر مرة.
    return SubscriptionState(
      status: _last.status,
      planType: _last.planType,
      maxDevices: _last.maxDevices,
      isFrozen: _last.isFrozen,
      features: _last.features,
      createdAtMs: _last.createdAtMs,
      expiresAtMs: _last.expiresAtMs,
      isActive: _last.isActive,
      deviceFingerprint: _last.deviceFingerprint,
      serverNowMs: _last.serverNowMs + _sinceCheck.elapsedMilliseconds,
    );
  }

  /// تثبيت آخر حالة ناجحة محلياً — تُقرأ عند الإقلاع بلا شبكة.
  static Future<void> _persist(
    Repo repo,
    SubscriptionState st, [
    String workspaceId = '',
    String packageName = '',
  ]) async {
    try {
      if (st.status == 'none') return;
      final effWs = workspaceId.trim().isNotEmpty
          ? workspaceId.trim()
          : repo.requireWorkspaceId.trim();
      Map<String, dynamic>? prevMap;
      try {
        final rawPrev = ((await repo.getSetting('subCachedState')) ?? '').trim();
        if (rawPrev.isNotEmpty) {
          final decoded = jsonDecode(rawPrev);
          if (decoded is Map) {
            final pWs = '${decoded['workspace_id'] ?? ''}'.trim();
            if (pWs.isEmpty || effWs.isEmpty || pWs == effWs) {
              prevMap = Map<String, dynamic>.from(decoded);
            }
          }
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('subscription_guard.L1283', e, stackTrace: st);
      }

      await repo.setSetting('subscription.status', st.status);
      final prevMediaSync =
          (await repo.getSetting('allow_cloud_media_sync')) == '1';
      final nextMediaSync = st.features.allowCloudMediaSync;
      await repo.setSetting(
        'allow_cloud_media_sync',
        nextMediaSync ? '1' : '0',
      );
      if (!prevMediaSync && nextMediaSync) {
        unawaited(repo.backfillCloudMediaIfNeeded());
      }
      await repo.setSetting(
          'subCachedState',
          jsonEncode({
            'workspace_id': effWs,
            'status': st.status,
            'plan_type': st.planType,
            'max_devices': st.maxDevices,
            'created_at': st.createdAtMs,
            'expires_at': st.expiresAtMs,
            'is_active': st.isActive,
            'is_frozen': st.isFrozen,
            'fp': st.deviceFingerprint,
            'features': st.features.toMap(),
            'server_now': st.serverNowMs,
            'device_ms': DateTime.now().millisecondsSinceEpoch,
            if (packageName.isNotEmpty) 'package_name': packageName,
          }));
      if (prevMap != null) {
        await _notifySubscriptionChanges(
          repo,
          prevMap,
          st,
          packageName: packageName,
        );
      }
      await _checkExpiryReminders(repo, st);
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('subscription_guard.L1322', e, stackTrace: st);
    }
  }

  static Future<void> _notifySubscriptionChanges(
    Repo repo,
    Map<String, dynamic> prev,
    SubscriptionState st, {
    String packageName = '',
  }) async {
    try {
      final prevStatus = '${prev['status'] ?? ''}'.trim();
      final prevExpires = _asInt(prev['expires_at']);
      final prevDevices = _asInt(prev['max_devices']);
      final prevFrozen = prev['is_frozen'] == true;
      final prevFeaturesRaw = prev['features'];
      final prevFeatures = prevFeaturesRaw is Map
          ? PlanFeatures.fromMap(Map<String, dynamic>.from(prevFeaturesRaw))
          : null;

      String? title;
      String? body;
      String kind = 'success';
      String eventKey = '';

      if (prevFrozen != st.isFrozen) {
        if (st.isFrozen) {
          title = 'تم تعليق اشتراك المنشأة';
          body = 'تم إيقاف صلاحيات الوصول مؤقتاً من الإدارة. يرجى التواصل مع الدعم.';
          kind = 'warning';
        } else {
          title = 'تم فك تعليق حسابك بنجاح';
          body = 'عادت صلاحيات استخدام تطبيق المحاسب (Almohaseb) بالكامل.';
          kind = 'success';
        }
        eventKey = 'freeze_${st.isFrozen}_${st.expiresAtMs}';
      } else if (prevStatus != 'active' && st.status == 'active') {
        final pkg = packageName.isNotEmpty ? ' — الباقة: $packageName' : '';
        final expLabel = st.expiresAtMs > 0
            ? DateTime.fromMillisecondsSinceEpoch(st.expiresAtMs)
                .toIso8601String()
                .split('T')
                .first
            : 'مدى الحياة';
        title = '🎉 تم تفعيل اشتراكك بنجاح';
        body = 'تطبيق المحاسب (Almohaseb)$pkg • الصلاحية: $expLabel • الأجهزة المتاحة: ${st.maxDevices}';
        eventKey = 'act_${st.status}_${st.expiresAtMs}_${st.maxDevices}';
      } else if (prevStatus == 'active' &&
          st.status == 'active' &&
          st.expiresAtMs > prevExpires + 60000) {
        final expLabel = DateTime.fromMillisecondsSinceEpoch(st.expiresAtMs)
            .toIso8601String()
            .split('T')
            .first;
        title = '🔄 تم تجديد اشتراكك';
        body = 'تم تمديد صلاحية اشتراكك في تطبيق المحاسب حتى $expLabel • الأجهزة: ${st.maxDevices}';
        eventKey = 'renew_${st.expiresAtMs}_${st.maxDevices}';
      } else if (prevDevices > 0 && st.maxDevices != prevDevices) {
        title = '📱 تم تحديث عدد الأجهزة المتاحة';
        body = 'أصبح الحد المسموح لمنشأتك الآن: ${st.maxDevices} أجهزة (بدلاً من $prevDevices).';
        kind = 'info';
        eventKey = 'dev_${st.maxDevices}_$prevDevices';
      } else if (prevFeatures != null) {
        final changed = <String>[];
        if (prevFeatures.allowCloudMediaSync != st.features.allowCloudMediaSync) {
          changed.add('مزامنة الصور السحابية');
        }
        if (prevFeatures.multiBranch != st.features.multiBranch) {
          changed.add('تعدد الفروع');
        }
        if (prevFeatures.multiUser != st.features.multiUser) {
          changed.add('تعدد المستخدمين');
        }
        if (changed.isNotEmpty) {
          title = '✨ تم تحديث مزايا اشتراكك';
          body = 'تم تحديث صلاحية: ${changed.join('، ')}.';
          kind = 'info';
          eventKey =
              'feat_${st.features.allowCloudMediaSync}_${st.features.multiBranch}_${st.features.multiUser}';
        }
      }

      if (title == null || body == null || eventKey.isEmpty) return;
      final lastKey = ((await repo.getSetting('sub_evt_last_key')) ?? '').trim();
      if (lastKey == eventKey) return;
      await repo.setSetting('sub_evt_last_key', eventKey);
      await repo.notify(
        title: title,
        body: body,
        kind: kind,
        entityType: 'subscription',
      );
      unawaited(Sfx.systemNotify(
        title: title,
        body: body,
        entityType: 'subscription',
      ));
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('subscription_guard.L1418', e, stackTrace: st);
    }
  }

  static Future<void> _checkExpiryReminders(
      Repo repo, SubscriptionState st) async {
    try {
      if (st.isFrozen || st.expiresAtMs <= 0) return;
      if (st.status != 'trial' && st.status != 'active') return;
      final remMs = st.expiresAtMs - st.serverNowMs;
      const dayMs = 24 * 3600 * 1000;
      String? stage;
      String? title;
      String? body;
      String kind = 'warning';
      final label = st.status == 'trial' ? 'الفترة التجريبية' : 'الاشتراك';

      if (remMs <= 0) {
        stage = 'expired';
        title = 'انتهت $label';
        body = 'يرجى تجديد اشتراكك في تطبيق المحاسب (Almohaseb) لمواصلة المزامنة والمزايا السحابية.';
        kind = 'error';
      } else if (remMs <= dayMs) {
        stage = '24h';
        title = 'تنبيه: يتبقى أقل من 24 ساعة على انتهاء $label';
        body = 'سارع بالتجديد للحفاظ على استمرار العمل السحابي دون انقطاع.';
      } else if (remMs <= 3 * dayMs) {
        stage = '3d';
        title = 'تذكير: يتبقى أقل من 3 أيام على انتهاء $label';
        body = 'يمكنك التواصل مع الإدارة لتجديد اشتراكك في تطبيق المحاسب.';
      }
      if (stage == null || title == null || body == null) return;
      final key = 'sub_exp_${stage}_${st.expiresAtMs}';
      final lastKey = ((await repo.getSetting('sub_exp_last_key')) ?? '').trim();
      if (lastKey == key) return;
      await repo.setSetting('sub_exp_last_key', key);
      await repo.notify(
        title: title,
        body: body,
        kind: kind,
        entityType: 'subscription',
      );
      unawaited(Sfx.systemNotify(
        title: title,
        body: body,
        entityType: 'subscription',
      ));
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('subscription_guard.L1464', e, stackTrace: st);
    }
  }

  /// استرجاع الحالة المثبّتة محلياً مع إسناد تقديري لوقت الخادم
  /// (لأغراض العرض فقط — البوابات تُحسم بفحص سحابي حقيقي عند توفر
  /// الشبكة، ولا يُسمح للإسناد بإرجاع الساعة للخلف).
  /// (للاختبار فقط) كشف مسار الاسترجاع المحلي — يمر عبر نفس منطق
  /// كشف التراجع الزمني الحقيقي.
  static Future<SubscriptionState?> debugLoadPersisted(Repo repo,
          [String? targetWs]) =>
      _loadPersisted(repo, targetWs);

  static Future<SubscriptionState?> _loadPersisted(Repo repo,
      [String? targetWs]) async {
    try {
      final raw = (await repo.settings())['subCachedState'] ?? '';
      if (raw.isEmpty) return null;
      final m = jsonDecode(raw);
      if (m is! Map) return null;
      if (targetWs != null && targetWs.trim().isNotEmpty) {
        final savedWs = '${m['workspace_id'] ?? ''}'.trim();
        if (savedWs.isNotEmpty && savedWs != targetWs.trim()) {
          return null; // الكاش المحلي محفوظ لمنشأة أخرى
        }
      }
      final serverNow = _asInt(m['server_now']);
      final deviceMs = _asInt(m['device_ms']);
      final nowDevice = DateTime.now().millisecondsSinceEpoch;
      // 🛡️ (كشف التلاعب) ساعة الهاتف الآن أقدم من لحظة آخر تثبيت =
      // المستخدم أرجع الساعة للخلف وهو بلا شبكة. لا نكافئه: نعتبر
      // الجلسة المحلية منتهية الصلاحية فوراً (المزايا المدفوعة تُقفل)
      // حتى يتصل بالإنترنت ويحسم فحص سحابي حقيقي بساعة الخادم.
      // هامش دقيقتين يمتص فروق NTP/التوقيت الصيفي المشروعة.
      const rollbackGraceMs = 2 * 60 * 1000;
      if (deviceMs > 0 && nowDevice < deviceMs - rollbackGraceMs) {
        final rawFeat0 = m['features'];
        return SubscriptionState(
          status: '${m['status'] ?? 'trial'}' == 'active'
              ? 'active' // المشترك المدفوع لا يعاقَب — الخادم يحسم لاحقاً.
              : 'trial',
          planType: '${m['plan_type'] ?? 'individual'}' == 'enterprise'
              ? 'enterprise'
              : 'individual',
          maxDevices:
              _asInt(m['max_devices']) > 0 ? _asInt(m['max_devices']) : 1,
          createdAtMs: _asInt(m['created_at']),
          expiresAtMs: _asInt(m['expires_at']),
          isActive: m['is_active'] != false,
          deviceFingerprint: '${m['fp'] ?? ''}',
          features: PlanFeatures.fromMap(rawFeat0 is Map
              ? Map<String, dynamic>.from(rawFeat0)
              : null),
          // إسناد وقت الخادم إلى expires_at مباشرة ⇒ expired=true
          // للتجربة، فتُقفل كل المزايا المدفوعة حتى الفحص السحابي.
          serverNowMs: _asInt(m['expires_at']) > 0
              ? _asInt(m['expires_at'])
              : serverNow,
        );
      }
      // الإسناد للأمام فقط: إرجاع ساعة الهاتف لا يُرجع وقت الخادم.
      final drift = (nowDevice - deviceMs).clamp(0, 1 << 62);
      final rawFeat = m['features'];
      return SubscriptionState(
        status: '${m['status'] ?? 'trial'}',
        planType:
            '${m['plan_type'] ?? 'individual'}' == 'enterprise'
                ? 'enterprise'
                : 'individual',
        maxDevices: _asInt(m['max_devices']) > 0 ? _asInt(m['max_devices']) : 1,
        createdAtMs: _asInt(m['created_at']),
        expiresAtMs: _asInt(m['expires_at']),
        isActive: m['is_active'] != false,
        deviceFingerprint: '${m['fp'] ?? ''}',
        features: PlanFeatures.fromMap(
            rawFeat is Map ? Map<String, dynamic>.from(rawFeat) : null),
        serverNowMs: serverNow + drift,
      );
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('subscription_guard.L1541', e, stackTrace: st);
      return null;
    }
  }

  /// البوابة المركزية: true = السحابة محظورة (التجربة انتهت وغير مدفوع، أو الحساب مجمّد).
  /// تُستدعى قبل أي دفع/سحب/ربط/نسخ سحابي.
  static Future<bool> isBlocked(
    Repo repo, {
    required String backendUrl,
    required String workspaceId,
  }) async {
    final st = await check(repo,
        backendUrl: backendUrl, workspaceId: workspaceId);
    if (st.isFrozen) return true; // مجمّد عن بعد عبر مفتاح القفل الفوري
    if (st.status == 'active') return false; // اشتراك مدفوع فعّال.
    if (st.status == 'none') return false; // لا سحابة — لا حظر.
    if (st.status == 'unactivated') {
      // (دفعة التدقيق) المنشأة غير المفعلة بعد لا تُحجب عن المزامنة —
      // ترخيصها يُحسم لاحقاً بحالتها الرسمية لا بحجب الخدمة عنها.
      return false;
    }
    return st.expired;
  }

  static void _cache(SubscriptionState st, [String workspaceId = '']) {
    _last = st;
    if (workspaceId.isNotEmpty) {
      _lastWorkspaceId = workspaceId;
    }
    _everChecked = true;
    _sinceCheck
      ..reset()
      ..start();
  }

  /// (للاختبارات وعند تبديل المنشآت) تصفير الكاش.
  static void debugReset() {
    _last = SubscriptionState.none;
    _lastWorkspaceId = '';
    _everChecked = false;
    _backfilledOnce = false;
    _sinceCheck
      ..stop()
      ..reset();
  }

  static SubscriptionState _stateFrom(Map<String, dynamic> m, int nowMs) {
    final mergedFeat = <String, dynamic>{};
    if (m['features'] is Map) {
      mergedFeat.addAll(Map<String, dynamic>.from(m['features'] as Map));
    }
    if (m['feature_flags'] is Map) {
      mergedFeat.addAll(Map<String, dynamic>.from(m['feature_flags'] as Map));
    }
    mergedFeat['allow_cloud_media_sync'] = resolveAllowCloudMediaSync(m);
    final frozen = m['is_frozen'] == true ||
        '${m['status']}'.trim().toLowerCase() == 'suspended';
    return SubscriptionState(
      status: frozen ? 'suspended' : '${m['status'] ?? 'trial'}',
      isFrozen: frozen,
      planType: '${m['plan_type'] ?? 'individual'}' == 'enterprise'
          ? 'enterprise'
          : 'individual',
      maxDevices: (() {
        final v = m['max_devices'];
        if (v is int && v > 0) return v;
        if (v is num && v > 0) return v.toInt();
        return '${m['plan_type'] ?? ''}' == 'enterprise'
            ? kDefaultEnterpriseSeats
            : 1;
      })(),
      createdAtMs: _asInt(m['created_at']),
      expiresAtMs: _asInt(m['expires_at']),
      isActive: m['is_active'] != false,
      deviceFingerprint: '${m['device_fingerprint'] ?? ''}',
      features:
          PlanFeatures.fromMap(mergedFeat.isEmpty ? null : mergedFeat),
      serverNowMs: nowMs,
    );
  }

  /// استنتاج المسار تلقائياً: الانضمام كعضو لمجموعة أو وجود أكثر من جهاز مقترن = مؤسسة؛
  /// المنشأة الجديدة بجهاز واحد تبدأ فردياً (تجربة 30 يوماً لجهاز واحد) وتترقى تلقائياً عند فتح كود ربط.
  static Future<String> _detectPlanType(Repo repo) async {
    try {
      final mode = await repo.workspaceMode();
      if (mode == 'member') return 'enterprise';
      // مضيف فعلي بأجهزة مقترنة أخرى = مؤسسة.
      final db = await repo.database;
      final peers = await db.rawQuery(
          "SELECT COUNT(*) c FROM devices WHERE is_paired = 1 "
          "AND COALESCE(revoked_at,'') = '' AND COALESCE(expelled_at,'') = ''");
      final c = (peers.first['c'] as int?) ?? 0;
      if (c > 1) return 'enterprise';
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('subscription_guard.L1652', e, stackTrace: st);
    }
    return 'individual';
  }

  /// الترقية التلقائية للمسار: بمجرد إنشاء مجموعة/فتح كود ربط لجهاز ثانٍ
  /// يتحول الاشتراك إلى enterprise بمقاعده — دون المساس بالعداد الزمني
  /// (created_at/expires_at يبقيان كما هما بختم الخادم الأصلي).
  static Future<void> promoteToEnterprise(
    Repo repo, {
    required String backendUrl,
    required String workspaceId,
    int? maxDevices,
  }) async {
    final wsSub = '${_wsRoot(backendUrl, workspaceId)}/subscription.json';
    final rec = await _readJson(wsSub);
    if (rec == null) return; // لا عقدة بعد — ensureTrialStarted سينشئها.
    if ('${rec['plan_type'] ?? ''}' == 'enterprise') return; // مرقّاة أصلاً.
    final seats = maxDevices ?? kDefaultEnterpriseSeats;
    final existingFeat = (rec['features'] is Map)
        ? Map<String, Object?>.from(rec['features'] as Map)
        : <String, Object?>{};
    await _putJson(wsSub, {
      ...rec,
      'plan_type': 'enterprise',
      'max_devices':
          (rec['max_devices'] is num && (rec['max_devices'] as num) > seats)
              ? rec['max_devices']
              : seats,
      'features': {
        ...PlanFeatures.allOn.toMap(),
        ...existingFeat,
        'multi_device_sync': true,
        'multi_branch': true,
        'multi_user': true,
      },
    });
    debugReset(); // الفحص التالي يقرأ الخطة الجديدة فوراً.
  }

  /// تحويل آمن لأي قيمة سحابية إلى عدد صحيح (timestamps و max_devices).
  /// (كان اسمه _asMs فيُقرأ خطأً مخصّصاً بالأختام فقط.)
  static int _asInt(Object? v) {
    if (v is int) return v;
    if (v is num) return v.toInt();
    return int.tryParse('$v') ?? 0;
  }

  static String? _toRegistryTrialUrl(String url) {
    final idx = url.indexOf('/trials/');
    if (idx <= 0 || url.contains('/workspaces/')) return null;
    return '${url.substring(0, idx)}/workspaces/_registry${url.substring(idx)}';
  }

  static Future<String?> _ensureToken() async {
    var t = FirebaseAuthRest.cachedIdToken;
    if (t != null && t.isNotEmpty) return t;
    try {
      t = await FirebaseAuthRest.cloudIdToken();
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('subscription_guard.L1710', e, stackTrace: st);
    }
    return t;
  }

  static Uri _withAuth(String url, String? token) {
    final uri = Uri.parse(url);
    if (token == null || token.isEmpty) return uri;
    final q = Map<String, String>.from(uri.queryParameters)..['auth'] = token;
    return uri.replace(queryParameters: q);
  }

  /// منع تجديد التوكن بلا جدوى عند رفض قواعد RTDB (403 أو 401 Permission denied)
  /// مع وجود توكن حي في الذاكرة.
  static bool _shouldRefreshTokenOnReject(int statusCode, String responseBody) {
    if (statusCode != 401 && statusCode != 403) return false;
    final lower = responseBody.toLowerCase();
    final isRuleDenial = statusCode == 403 ||
        (lower.contains('permission denied') &&
            !lower.contains('expired') &&
            !lower.contains('invalid') &&
            !lower.contains('revoked'));
    if (isRuleDenial && FirebaseAuthRest.cachedIdToken != null) {
      return false;
    }
    return true;
  }

  static Future<Map<String, dynamic>?> _readJson(String url) async {
    var token = await _ensureToken();
    var res = await http
        .get(_withAuth(url, token))
        .timeout(const Duration(seconds: 20));
    if (_shouldRefreshTokenOnReject(res.statusCode, res.body)) {
      final fresh = await FirebaseAuthRest.forceRefreshToken();
      if (fresh != null && fresh.isNotEmpty) {
        token = fresh;
        res = await http
            .get(_withAuth(url, token))
            .timeout(const Duration(seconds: 20));
      }
    }
    if (res.statusCode == 401 || res.statusCode == 403) {
      final alt = _toRegistryTrialUrl(url);
      if (alt != null) {
        res = await http
            .get(_withAuth(alt, token))
            .timeout(const Duration(seconds: 20));
      }
    }
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw StateError('subscription-http-${res.statusCode}');
    }
    final t = res.body.trim();
    if (t.isEmpty || t == 'null') return null;
    final d = jsonDecode(t);
    return d is Map ? Map<String, dynamic>.from(d) : null;
  }

  static Future<void> _putJson(String url, Object body) async {
    var token = await _ensureToken();
    var res = await http
        .put(_withAuth(url, token),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode(body))
        .timeout(const Duration(seconds: 20));
    if (_shouldRefreshTokenOnReject(res.statusCode, res.body)) {
      final fresh = await FirebaseAuthRest.forceRefreshToken();
      if (fresh != null && fresh.isNotEmpty) {
        token = fresh;
        res = await http
            .put(_withAuth(url, token),
                headers: {'Content-Type': 'application/json'},
                body: jsonEncode(body))
            .timeout(const Duration(seconds: 20));
      }
    }
    if (res.statusCode == 401 || res.statusCode == 403) {
      final alt = _toRegistryTrialUrl(url);
      if (alt != null) {
        res = await http
            .put(_withAuth(alt, token),
                headers: {'Content-Type': 'application/json'},
                body: jsonEncode(body))
            .timeout(const Duration(seconds: 20));
      }
    }
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw StateError('subscription-put-http-${res.statusCode}');
    }
  }
}
