# حزمة نقل منظومة الصيدليات إلى Flutter (flutter_pharmacy_port)

هذه الحزمة مخصصة للدمج المباشر داخل تطبيق **المحاسب بلاس (`almohaseb-plus`)** على بيئات أندرويد وسطح المكتب (Windows) دون أي تعديل على `firebase/` أو إخلال بطبقة المزامنة السحابية.

---

## 1. الهيكل والملفات المرفقة

```text
flutter_pharmacy_port/
├── README.md                                # دليل الدمج السريع
├── lib/
│   ├── core/
│   │   └── pharmacy_rules.dart              # منطق نشاط الصيدليات الخالص (مطابق لـ pharmacyRules.ts)
│   ├── data/
│   │   ├── pharmacy_db_schema.dart          # مخطط الجداول السبعة وفهارسها في SQLite
│   │   └── pharmacy_repository.dart         # مستودع العمليات الذرية المربوط بـ operations و sync_queue
│   └── ui/
│       ├── pharmacy_theme.dart              # هوية الألوان والكثافة الجدولية (#0F4C81)
│       ├── pharmacy_pos_screen.dart         # نقطة بيع جدولية باركود/بحث دون كروت
│       └── pharmacy_workspace_screen.dart   # مساحة العمل ذات التبويبات الستة الكاملة
└── test/
    └── pharmacy_rules_test.dart             # اختبارات Dart الآلية الشاملة
```

---

## 2. خطوات الدمج السريع

### أ) في قاعدة البيانات (`lib/core/database.dart` أو `lib/data/database.dart`)
أضف استدعاء إنشاء جداول الصيدلية داخل دالة `_openDb` أو `createSchema`:

```dart
import '../data/pharmacy_db_schema.dart';

// داخل إنشاء المخطط الأولي أو عند الترقية:
await PharmacyDbSchema.createPharmacyTables(db);
```

### ب) في الواجهة الرئيسية وتوجيه الشاشات (`lib/ui/home_shell.dart`)
1. في enum الشاشات `AppScreen` أضف نشاط الصيدلية:
```dart
pharmacy('منظومة الصيدلية', Icons.local_pharmacy_outlined, Icons.local_pharmacy),
```

2. في `_buildBody()` داخل `home_shell.dart`:
```dart
case AppScreen.pharmacy:
  return PharmacyWorkspaceScreen(
    repository: PharmacyRepository(
      deviceId: currentDeviceId,
      workspaceId: currentWorkspaceId,
      userId: currentSessionUser?.id,
    ),
    permissions: effectivePerms,
    currentPharmacist: currentSessionUser?.name ?? 'الصيدلي المناوب',
  );
```

3. عند تفعيل نشاط المنشأة كـ `صيدلية / مستلزمات طبية` عبر `isPharmacyActivity(activity)`، يتم التوجيه التلقائي إلى شاشة الصيدلية أو إظهارها في الشريط الجانبي المخصص.

---

## 3. ميزات الأمان والمزامنة
- **حجب التكاليف**: لا تظهر أسعار وتكاليف شراء الأدوية إلا إذا كانت `EffectivePermissions.isAdmin == true`.
- **منع الترحيل المزدوج**: التحقق من حالة الفاتورة `posted` ورقمها يمنع تكرار خصم المخزون.
- **التشغيل بدون لمس Firebase**: جميع العمليات تُدرج محلياً في `operations` و `sync_queue` كأحداث معيارية صامتة تقبلها السحابة دون تعديل قواعد الأمان في `firestore.rules`.
- **قاعدة FEFO ومتوسط التكلفة المرجح**: استهلاك الأقرب انتهاءً أولاً، واحتساب البونص المجاني في التكلفة الفعلية.

---

## 4. تشغيل الاختبارات
لتشغيل اختبارات Dart في بيئة Flutter:
```bash
flutter test test/pharmacy_rules_test.dart
```
