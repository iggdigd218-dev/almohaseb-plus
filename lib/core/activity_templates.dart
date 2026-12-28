// معمارية قوالب الأنشطة الستة الرسمية (Template Capability Manifest) — المرحلة 2.
//
// الأنشطة الرسمية الستة في `create_workspace_screen.dart`:
//   1. restaurant  — مأكولات (مطعم / كافيه)
//   2. electronics — إلكترونيات وصيانة
//   3. supermarket — سوبرماركت / بقالة
//   4. pharmacy    — صيدلية / مستلزمات طبية
//   5. clothing    — ملابس وأزياء
//   6. general     — نشاط تجاري عام
//
// قاعدة معمارية صارمة:
//   - يُحظر تكرار نمط الصيدلية الموازي (7 جداول + 6 EntityKind) عند إضافة أي قالب
//     نشاط جديد. جميع القوالب المستقبلية تُبنى فوق نواة `items` / `stock_moves` /
//     `warehouse_stocks` الموحّدة مع تمييز السلوك عبر قدرات Manifest الصريحة فقط.
//   - طبقة البيانات والمزامنة (`repository.dart`, `sync_engine.dart`, `apply_remote.dart`)
//     تقرأ أعلام القدرات الصريحة فقط ولا تتفرّع أبداً باسم النشاط التجاري.
library;

import 'business_activity.dart';

/// مفاتيح الإعدادات الصريحة الخاصة بنظام القوالب والقدرات.
const String kTemplateIdSettingKey = 'templateId';
const String kAllowNegativeStockSettingKey = 'allowNegativeStock';
const String kSuppressNegativeAlertSettingKey = 'suppressNegativeAlert';
const String kWarehouseLockPolicySettingKey = 'warehouseLockPolicy';

/// المعرّفات الرسمية الثابتة لقوالب الأنشطة الستة.
enum ActivityTemplateId {
  restaurant,
  electronics,
  supermarket,
  pharmacy,
  clothing,
  general;

  static ActivityTemplateId? tryParse(String? raw) {
    final clean = (raw ?? '').trim().toLowerCase();
    if (clean.isEmpty) return null;
    for (final v in ActivityTemplateId.values) {
      if (v.name.toLowerCase() == clean) return v;
    }
    return null;
  }
}

/// سياسة قفل اختيار المخزن في واجهة البيع حسب القالب.
enum WarehouseLockPolicy {
  /// يختار المستخدم أي مخزن متاح حسب صلاحياته الاعتيادية.
  unrestricted,

  /// محصور بالمالك أو من يملك صلاحية `manage_warehouses` صراحةً.
  restrictedToManagers,

  /// مقفول على المخزن المسند للجهاز/المستخدم ما لم يملك `manage_warehouses`.
  lockedToAssigned;

  static WarehouseLockPolicy tryParse(String? raw) {
    final clean = (raw ?? '').trim().toLowerCase();
    for (final v in WarehouseLockPolicy.values) {
      if (v.name.toLowerCase() == clean) return v;
    }
    return WarehouseLockPolicy.restrictedToManagers;
  }
}

/// بيان القدرات المركزي لقالب نشاط تجاري.
class TemplateCapabilityManifest {
  final ActivityTemplateId id;
  final String labelAr;
  final bool allowNegativeStock;
  final bool supportsMultiUnit;
  final bool hasExpiryBatches;
  final bool hasTableService;
  final bool suppressNegativeAlert;
  final WarehouseLockPolicy warehouseLockPolicy;

  const TemplateCapabilityManifest({
    required this.id,
    required this.labelAr,
    required this.allowNegativeStock,
    required this.supportsMultiUnit,
    required this.hasExpiryBatches,
    required this.hasTableService,
    required this.suppressNegativeAlert,
    required this.warehouseLockPolicy,
  });

  Map<String, String> toCapabilitySettings() => <String, String>{
        kTemplateIdSettingKey: id.name,
        kAllowNegativeStockSettingKey: allowNegativeStock ? '1' : '0',
        kSuppressNegativeAlertSettingKey: suppressNegativeAlert ? '1' : '0',
        kWarehouseLockPolicySettingKey: warehouseLockPolicy.name,
      };
}

/// السجل المركزي لقدرات الأنشطة الستة الرسمية.
class ActivityTemplateRegistry {
  ActivityTemplateRegistry._();

  static const Map<ActivityTemplateId, TemplateCapabilityManifest> manifests =
      <ActivityTemplateId, TemplateCapabilityManifest>{
    ActivityTemplateId.restaurant: TemplateCapabilityManifest(
      id: ActivityTemplateId.restaurant,
      labelAr: 'مأكولات (مطعم / كافيه)',
      allowNegativeStock: true,
      supportsMultiUnit: false,
      hasExpiryBatches: false,
      hasTableService: true,
      suppressNegativeAlert: true,
      warehouseLockPolicy: WarehouseLockPolicy.restrictedToManagers,
    ),
    ActivityTemplateId.electronics: TemplateCapabilityManifest(
      id: ActivityTemplateId.electronics,
      labelAr: 'إلكترونيات وصيانة',
      allowNegativeStock: false,
      supportsMultiUnit: true,
      hasExpiryBatches: false,
      hasTableService: false,
      suppressNegativeAlert: false,
      warehouseLockPolicy: WarehouseLockPolicy.restrictedToManagers,
    ),
    ActivityTemplateId.supermarket: TemplateCapabilityManifest(
      id: ActivityTemplateId.supermarket,
      labelAr: 'سوبرماركت / بقالة',
      allowNegativeStock: false,
      supportsMultiUnit: true,
      hasExpiryBatches: true,
      hasTableService: false,
      suppressNegativeAlert: false,
      warehouseLockPolicy: WarehouseLockPolicy.restrictedToManagers,
    ),
    ActivityTemplateId.pharmacy: TemplateCapabilityManifest(
      id: ActivityTemplateId.pharmacy,
      labelAr: 'صيدلية / مستلزمات طبية',
      allowNegativeStock: false,
      supportsMultiUnit: true,
      hasExpiryBatches: true,
      hasTableService: false,
      suppressNegativeAlert: false,
      warehouseLockPolicy: WarehouseLockPolicy.restrictedToManagers,
    ),
    ActivityTemplateId.clothing: TemplateCapabilityManifest(
      id: ActivityTemplateId.clothing,
      labelAr: 'ملابس وأزياء',
      allowNegativeStock: false,
      supportsMultiUnit: false,
      hasExpiryBatches: false,
      hasTableService: false,
      suppressNegativeAlert: false,
      warehouseLockPolicy: WarehouseLockPolicy.restrictedToManagers,
    ),
    ActivityTemplateId.general: TemplateCapabilityManifest(
      id: ActivityTemplateId.general,
      labelAr: 'نشاط تجاري عام',
      allowNegativeStock: false,
      supportsMultiUnit: true,
      hasExpiryBatches: false,
      hasTableService: false,
      suppressNegativeAlert: false,
      warehouseLockPolicy: WarehouseLockPolicy.restrictedToManagers,
    ),
  };

  /// يترجم النص التاريخي للنشاط (`businessActivity`) إلى `ActivityTemplateId` ثابت.
  /// آمن للترحيل التلقائي من قواعد البيانات القديمة دون فقدان أي إعداد.
  static ActivityTemplateId resolveTemplateId({
    String? templateId,
    String? legacyBusinessActivity,
  }) {
    final explicit = ActivityTemplateId.tryParse(templateId);
    if (explicit != null) return explicit;

    final raw = (legacyBusinessActivity ?? '').trim();
    if (raw.isEmpty) return ActivityTemplateId.general;
    if (isRestaurantBusinessActivity(raw)) return ActivityTemplateId.restaurant;
    if (isClothingBusinessActivity(raw)) return ActivityTemplateId.clothing;
    if (isPharmacyBusinessActivity(raw)) return ActivityTemplateId.pharmacy;

    final lower = raw
        .toLowerCase()
        .replaceAll('أ', 'ا')
        .replaceAll('إ', 'ا')
        .replaceAll('آ', 'ا')
        .replaceAll('ة', 'ه');
    if (lower.contains('الكترون') ||
        lower.contains('صيانه') ||
        lower.contains('هواتف') ||
        lower.contains('electronics')) {
      return ActivityTemplateId.electronics;
    }
    if (lower.contains('سوبرماركت') ||
        lower.contains('بقاله') ||
        lower.contains('تموين') ||
        lower.contains('غذائ') ||
        lower.contains('supermarket') ||
        lower.contains('grocery')) {
      return ActivityTemplateId.supermarket;
    }
    return ActivityTemplateId.general;
  }

  static TemplateCapabilityManifest manifestFor(ActivityTemplateId id) =>
      manifests[id] ?? manifests[ActivityTemplateId.general]!;

  static TemplateCapabilityManifest manifestFromSettings(
    Map<String, String> settings,
  ) {
    final id = resolveTemplateId(
      templateId: settings[kTemplateIdSettingKey],
      legacyBusinessActivity: settings['businessActivity'],
    );
    return manifestFor(id);
  }

  /// يقرأ قدرة السماح بالبيع بالسالب من الإعدادات الصريحة أولاً ثم من Manifest
  /// عبر `templateId` فقط — دون قراءة أو تفرّع باسم النشاط النصي.
  static bool allowNegativeStockFromSettingsMap(Map<String, String> settings) {
    final explicit = (settings[kAllowNegativeStockSettingKey] ?? '').trim();
    if (explicit == '1') return true;
    final resolvedId = resolveTemplateId(
      templateId: settings[kTemplateIdSettingKey],
      legacyBusinessActivity: settings['businessActivity'],
    );
    return manifestFor(resolvedId).allowNegativeStock;
  }

  /// يقرأ قدرة كتم تنبيهات العجز أوفلاين من الإعدادات الصريحة أولاً ثم من Manifest
  /// عبر `templateId` (أو الترحيل الآمن من الاسم القديم إن لم يكتمل الترحيل بعد).
  static bool suppressNegativeAlertFromSettingsMap(
    Map<String, String> settings,
  ) {
    final explicit = (settings[kSuppressNegativeAlertSettingKey] ?? '').trim();
    if (explicit == '1') return true;
    if (explicit == '0') return false;
    final explicitAllowNeg =
        (settings[kAllowNegativeStockSettingKey] ?? '').trim();
    if (explicitAllowNeg == '1') return true;
    final resolvedId = resolveTemplateId(
      templateId: settings[kTemplateIdSettingKey],
      legacyBusinessActivity: settings['businessActivity'],
    );
    return manifestFor(resolvedId).suppressNegativeAlert;
  }
}
