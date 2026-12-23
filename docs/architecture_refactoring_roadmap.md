# خارطة تفكيك الملفات الضخمة (Architecture Refactoring Roadmap)

توضح هذه الوثيقة خطة تفكيك مرحلية آمنة للملفات الأكبر حجماً في تطبيق **المحاسب بلاس** دون تنفيذ إعادة كتابة جماعية خطرة دفعةً واحدة.

> **قاعدة التنفيذ الحاكمة:** كل مرحلة تُنفَّذ في PR مستقل صغير مع الإبقاء التام على الواجهات العامة (API compatibility)، واجتياز `flutter analyze` و`flutter test` بنسبة 100%، ودون تعديل أي جداول SQLite أو مسارات المزامنة على نحو يكسر التوافق العكسي مع الأجهزة الأقدم.

---

## 1. قائمة الملفات ذات الأولوية

| الملف | الدور الحالي | المخاطرة الرئيسية |
| --- | --- | --- |
| `lib/data/repository.dart` | المستودع المركزي (العمليات، الحسابات، المخزون، الإعدادات، الترقيم، المزامنة) | ملف شديد التضخم (>18 ألف سطر)، يرفع كلفة المراجعة ويصعّب عزل اختبارات الوحدات |
| `lib/ui/inventory_screen.dart` | شاشة إدارة المنتجات والفئات والأقسام والباركود والجرد | (>9 آلاف سطر) يجمع منطق الحالة مع عشرات الحوارات والبطاقات |
| `lib/ui/pos_screen.dart` | شاشة نقطة البيع والدفع والطباعة والورديات والاختصارات | (>5 آلاف سطر) يخلط منطق الحسابات/الصلاحيات مع شجرة الواجهة |
| `lib/data/sync/cloud_join.dart` | تدفق انضمام الأجهزة واسترجاع المساحة السحابية | يتعامل مع شبكة وتشفير وهوية؛ أي خطأ يؤثر على تعدد الأجهزة |
| `lib/data/sync/apply_remote.dart` | تطبيق العمليات الواردة من السحابة والتعافي الذاتي | قلب اتساق البيانات بين الأجهزة |
| `lib/ui/home_shell.dart` | الغلاف الرئيسي والقوائم الجانبية والتنقل والإشعارات | مركز الربط بين معظم الشاشات والمستمعات |

---

## 2. مراحل التفكيك الآمنة المقترحة

### المرحلة 1 — استخراج إعدادات المحاسبة والواجهات المساعدة (بدأ في PR-D)
- فصل الإعدادات والمفاتيح النقية في `lib/core/accounting_settings.dart`.
- فصل واجهات الإعدادات الجديدة في `lib/ui/widgets/accounting_settings_sections.dart`.
- فصل الإرشاد اللطيف (`QuickStartCard`, `FirstVisitTip`, `OnboardingDemoService`).

### المرحلة 2 — تفكيك `lib/data/repository.dart` عبر `part` أو خدمات موكَّلة (Delegate Services)
1. **ترقيم المستندات والإعدادات (`repository_settings.dart`):** `settings`, `getSetting`, `setSetting`, `setSyncedSetting`, `nextSeq`, `nextTxNumber`, `nextVoucherNumber`.
2. **الأصناف وحركات المخزون (`repository_inventory.dart`):** `items`, `saveItem`, `deleteItem`, `itemCategories`, `stockMoves`.
3. **القيود والفواتير (`repository_transactions.dart`):** `saveTx`, `_saveTxCore`, `deleteTx`, `transactions`.
4. **الحسابات والأرصدة (`repository_accounts.dart`):** `accounts`, `saveAccount`, `deleteAccount`, حسابات الأرصدة والملخصات.
5. **شرط الأمان:** الإبقاء على `class Repo` كواجهة موحدة (`Facade`) دون كسر أي مستورد أو اختبار قائم.

### المرحلة 3 — تفكيك `lib/data/sync/apply_remote.dart` و`cloud_join.dart`
1. استخراج معالجات الكيانات في `apply_handlers/`: `apply_account_op.dart`, `apply_item_op.dart`, `apply_tx_op.dart`, `apply_setting_op.dart`.
2. استخراج منطق التعافي الذاتي (`healCorruptedItemCatalog` وغيرها) إلى `lib/data/sync/sync_auto_heal.dart`.
3. توثيق كل استثناء عبر `DiagnosticLogger.instance.recordError('<scope>', e, stackTrace: st)` مع اختبارات تكاملية لعزل التزامن ومنع التكرار.

### المرحلة 4 — تفكيك `lib/ui/inventory_screen.dart`
1. استخراج النماذج/الحوارات إلى `lib/ui/inventory/`: `item_form_dialog.dart`, `category_form_dialog.dart`, `stock_adjustment_sheet.dart`.
2. استخراج عرض الشبكة والجدول لسطح المكتب إلى ويدجتات مستقلّة.
3. نقل منطق التصفية والفرز والبحث إلى دالة نقية قابلة للاختبار السريع.

### المرحلة 5 — تفكيك `lib/ui/pos_screen.dart`
1. استخراج منطق حراسة الخصم والصلاحيات والضريبة إلى `lib/data/pos_policy.dart` (نقي وقابل للاختبار دون Flutter Widgets).
2. استخراج شريط الدفع وسلة المبيعات وأزرار الاختصارات إلى `lib/ui/pos/`.
3. الإبقاء على `PosCart` كمصدر الحقيقة الوحيد للحسابات.

### المرحلة 6 — تخفيف `lib/ui/home_shell.dart`
1. استخراج تعريف مسارات التنقل وصلاحياتها إلى `lib/ui/shell/app_nav_config.dart`.
2. استخراج الشريط العلوي والقائمة الجانبية إلى ويدجتات مستقلة.

---

## 3. معايير قبول كل PR تفكيك
- `0 errors / 0 warnings` في `flutter analyze`.
- اجتياز جميع اختبارات `flutter test` دون تعطيل أو تخطي أي اختبار.
- عدم إضافة أي كتلة صمت `catch (_) {}` جديدة.
- عدم تعديل أي ملف تحت `firebase/` أو مستودع `almohaseb-v2`.
- الحفاظ التام على أرصدة المخزون والحسابات والمزامنة بين المدير والأعضاء.
