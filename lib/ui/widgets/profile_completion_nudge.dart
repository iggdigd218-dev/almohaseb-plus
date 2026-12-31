import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/theme.dart';
import '../../core/l10n.dart';

/// (3.98.34) إشعار دوري غير مزعج لإكمال بيانات الحساب الناقصة (هاتف/بريد
/// الاسترداد). يُظهر حواراً عربياً مختصراً بحد أقصى مرة كل يومين على الجهاز،
/// معتمداً على طابع زمني محلي محفوظ في SharedPreferences — فلا يظهر في كل
/// فتح للتطبيق، ويُحترم زر «لاحقاً».
class ProfileCompletionNudge {
  ProfileCompletionNudge._();

  /// مفتاح آخر ظهور محلياً (millisecondsSinceEpoch بالتوقيت المحلي للجهاز).
  static const prefsKey = 'profileNudge.lastShownAt';

  /// أقل مدة بين إشعارين: يومان (الطلب: كل 2–3 أيام كحد أقصى).
  static const interval = Duration(days: 2);

  /// يعيد `true` إذا عرض الحوار فعلاً (للاستخدام في الاختبارات).
  static Future<bool> maybeShow(
    BuildContext context, {
    required String phone,
    required String email,
    required VoidCallback onOpenSettings,
    DateTime? now,
  }) async {
    final hasPhone = phone.trim().isNotEmpty;
    final hasEmail = email.trim().isNotEmpty;
    // البيانات مكتملة ← لا إشعار إطلاقاً (ولا كتابة طابع زمني).
    if (hasPhone && hasEmail) return false;

    final prefs = await SharedPreferences.getInstance();
    final stamp = prefs.getInt(prefsKey) ?? 0;
    final current = now ?? DateTime.now();
    if (stamp > 0) {
      final last = DateTime.fromMillisecondsSinceEpoch(stamp);
      if (current.difference(last) < interval) return false;
    }
    // يُسجَّل الطابع فور العرض حتى لو أُغلقت النافذة بالسحب أو بزر الرجوع.
    await prefs.setInt(prefsKey, current.millisecondsSinceEpoch);

    if (!context.mounted) return false;

    final missing = !hasPhone && !hasEmail
        ? context.tr('رقم الهاتف وبريد الاسترداد', 'phone number and recovery email')
        : (!hasPhone
            ? context.tr('رقم الهاتف', 'phone number')
            : context.tr('بريد الاسترداد', 'recovery email'));

    final go = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        icon: Icon(
          Icons.verified_user_outlined,
          color: AppColors.primaryOf(ctx),
          size: 26,
        ),
        title: Text(
          ctx.tr('أكمل بيانات حسابك', 'Complete Your Profile'),
          style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w900),
        ),
        content: Text(
          ctx.tr('ينقصنا $missing. إضافته تحمي وصولك إلى حسابك عند تغيير الجهاز.', 'Missing $missing. Adding it protects account recovery when changing devices.'),
          style: const TextStyle(fontSize: 12.5, height: 1.55),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(ctx.tr('لاحقاً', 'Later')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(ctx.tr('إكمال الآن', 'Complete Now')),
          ),
        ],
      ),
    );
    if (go == true && context.mounted) onOpenSettings();
    return true;
  }
}
