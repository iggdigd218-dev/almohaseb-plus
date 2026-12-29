# خطة التحصين الجذري بدون كسر نسخة v2 المستقرة

## مبدأ العزل التام
- **مستودع `almohaseb-v2`:** لم يُعدَّل فيه أي ملف، والمسارات الحية `/workspaces/$ws` في `firebase/database.rules.json` بقيت متوافقة 100% مع أجهزة العملاء الحالية.
- **مستودع `almohaseb-plus` فقط:** تم بناء حواجز الأمان الجذرية واختبارها قبل أي نشر.

## الإضافات غير الكاسرة في `firebase/database.rules.json`
1. `/backups_vault`: مقفول تماماً عن العملاء (قراءة/كتابة للمشرف والخادم Admin SDK فقط) لحفظ نسخ أرشيفية غير قابلة للاستبدال لعملاء `v2` و`plus`.
2. `/plus_ledgers/$ws`: نطاق معزول تماماً لاختبار معمارية `plus` الجديدة:
   - `operations/$opId`: **Append-Only حقيقي** (`!data.exists() && newData.exists()`) — يمنع أي عميل من حذف أو تعديل سجل عمليات سابق.
   - `snapshot`, `snapshot_gz`, `catalog_snapshot`, `backup`, `backups_history`: كتابة الخادم/المشرف فقط، قراءة المالك والأعضاء فقط.
   - `meta` و`members`: لا تُقرأ من غير المالك/الأعضاء (إغلاق القراءة المفتوحة لبقية المستخدمين).

## الحواجز المفعّلة داخل كود `almohaseb-plus`
- `lib/data/sync/cloud_write_guard.dart`: منع الكتابة فوق نسخة سحابية غنية ببيانات فارغة أو بدون عملات أو هبوط حاد >50%، منع الأرقام الفلكية (مثل `2e+19`)، وقاطع معدل ضد موجات الحذف السريع (`__wipe`).
- `lib/data/sync/auto_backup.dart` و`lib/data/sync/catalog_sync_guard.dart`: تفعيل الحارس قبل كل رفع لـ `backup.json` و`snapshot.json` و`snapshot_gz.json`، مع الإيقاف الآمن (Fail-Closed) عند `401/403`.
- `lib/data/sync/snapshot_apply.dart`: تقييد `double.toInt()` بنطاق 64-بت الآمن حتمياً عبر كل المنصات لمنع اختلاف البصمة.
- `android/.../MainActivity.kt` + `lib/data/sync/device_id.dart`: جلب `ANDROID_ID` الحقيقي عبر `MethodChannel` لمنع ولادة أجهزة وهمية بعد مسح بيانات التطبيق.
- `lib/data/services/cashbox_ledger_service.dart` + `lib/ui/data_health_screen.dart`: كشف الفجوة الفعلية بين `cashbox_moves` والعمليات النقدية في `transactions` بدلاً من الاكتفاء بفحص `isFinite`.
- `lib/data/repository_erp.dart` + `lib/ui/cashboxes_screen.dart`: فصل المصروفات التشغيلية (`expense`) عن السحوبات/المدفوعات (`outflow`) وإتاحة كشف تفصيلي قابل للضغط لكل بند مصروف (بما فيها «مصروفات عامة»).
- `lib/ui/chat_screen.dart`: إصلاح عرض العداد في RTL من `0,7 متصل` إلى `0 من 7 متصل`.
