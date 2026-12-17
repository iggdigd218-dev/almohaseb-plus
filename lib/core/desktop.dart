// أدوات سطح المكتب: كشف بيئة ويندوز/الشاشات الكبيرة، حدود الألواح
// المرئية، ولوحة الألوان/التخطيط المؤسسي لسطح المكتب.
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'business_activity.dart';
import 'platform_info.dart';
import 'theme.dart';

/// عتبة «الشاشة الكبيرة» بالـ dp — فوقها نعتمد هندسة سطح المكتب.
const double kDesktopBreakpoint = 900;

/// هل نعمل على منصة سطح مكتب أصلية (ويندوز/لينكس/ماك)؟
bool get isDesktopPlatform {
  if (kIsWeb) return false;
  try {
    return PlatformInfo.isDesktop;
  } catch (_) {
    return false;
  }
}

/// سطح مكتب حقيقي: منصة مكتبية خارج بيئة اختبارات flutter test —
/// حتى لا تغيّر الاختبارات (التي تعمل على لينكس) سلوك الإقلاع.
bool get isRealDesktop {
  if (!isDesktopPlatform) return false;
  try {
    return !Platform.environment.containsKey('FLUTTER_TEST');
  } catch (_) {
    return true;
  }
}

/// هل نعرض هندسة سطح المكتب الآن؟ القرار بالعرض المتاح (> 900dp):
/// نافذة ويندوز الاعتيادية أوسع من العتبة، ونافذة ضيقة (أو هاتف) تسقط
/// تلقائياً إلى التخطيط المحمول — انتقال سلس عند تغيير حجم النافذة.
bool isDesktopLayout(BuildContext context) =>
    MediaQuery.sizeOf(context).width > kDesktopBreakpoint;

/// معامل تكبير الخط على سطح المكتب (~15%).
double desktopFontScale(BuildContext context) =>
    isDesktopLayout(context) ? 1.15 : 1.0;

/// لون التمييز النشط في الشريط الجانبي لسطح المكتب (كحلي عميق في الوضع الفاتح مستلهم من الأنظمة المحاسبية).
Color desktopSidebarActiveBg(BuildContext context) {
  final isDark = Theme.of(context).brightness == Brightness.dark;
  if (AppColors.isRestaurantTheme(context)) {
    return isDark ? AppColors.dRestaurantPrimarySoft : kRestaurantPrimaryDark;
  }
  return isDark ? AppColors.dPrimarySoft : const Color(0xFF0F294A);
}

/// حدود الألواح المرئية على سطح المكتب: إطار واضح 1px + زوايا 14 + ظل خفيف جداً.
BoxDecoration desktopPanelDecoration(
  BuildContext context, {
  Color? color,
  Color? borderColor,
  double radius = 14,
}) {
  final isDark = Theme.of(context).brightness == Brightness.dark;
  return BoxDecoration(
    color: color ?? AppColors.surfaceOf(context),
    borderRadius: BorderRadius.circular(radius),
    border: Border.all(
      color: borderColor ?? AppColors.borderOf(context),
      width: 1,
    ),
    boxShadow: [
      BoxShadow(
        color: Colors.black.withValues(alpha: isDark ? 0.22 : 0.035),
        blurRadius: 10,
        offset: const Offset(0, 2),
      ),
    ],
  );
}

/// لوح مؤطّر لسطح المكتب — يلفّ أي محتوى بإطار مرئي وزوايا وظل موحّد.
class DesktopPanel extends StatelessWidget {
  final Widget child;
  final EdgeInsetsGeometry padding;
  final EdgeInsetsGeometry margin;
  final Color? color;
  final Color? borderColor;
  final double radius;

  const DesktopPanel({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(14),
    this.margin = EdgeInsets.zero,
    this.color,
    this.borderColor,
    this.radius = 14,
  });

  @override
  Widget build(BuildContext context) => Container(
        margin: margin,
        padding: padding,
        decoration: desktopPanelDecoration(
          context,
          color: color,
          borderColor: borderColor,
          radius: radius,
        ),
        child: child,
      );
}

/// غلاف تفاعل مكتبي: حالة hover ناعمة + انتقال دقيق للبطاقات والصفوف.
class HoverLift extends StatefulWidget {
  final Widget child;
  final VoidCallback? onTap;
  final BorderRadius? borderRadius;
  const HoverLift({
    super.key,
    required this.child,
    this.onTap,
    this.borderRadius,
  });

  @override
  State<HoverLift> createState() => _HoverLiftState();
}

class _HoverLiftState extends State<HoverLift> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final radius = widget.borderRadius ?? BorderRadius.circular(12);
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      cursor: widget.onTap != null
          ? SystemMouseCursors.click
          : MouseCursor.defer,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 120),
        curve: Curves.easeOut,
        decoration: BoxDecoration(
          borderRadius: radius,
          color: _hover
              ? AppColors.primaryOf(context).withValues(alpha: 0.04)
              : Colors.transparent,
        ),
        child: InkWell(
          onTap: widget.onTap,
          borderRadius: radius,
          child: widget.child,
        ),
      ),
    );
  }
}
