import 'package:flutter/material.dart';

/// أيقونة الإشعارات الذهبية الموحدة 🔔 (أعلى يسار الشاشة).
/// تعرض رمز الجرس 🔔 بشكل حر وبارز بدون إطار أو خلفية باهتة ليتناسق مع بساطة الشريط العلوي.
class GoldenBellIcon extends StatelessWidget {
  final double size;
  final bool showSparkle;
  final bool hasUnread;

  const GoldenBellIcon({
    super.key,
    this.size = 24.0,
    this.showSparkle = false,
    this.hasUnread = false,
  });

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return SizedBox(
      width: size,
      height: size,
      child: Center(
        child: FittedBox(
          fit: BoxFit.scaleDown,
          child: Text(
            '🔔',
            style: TextStyle(
              fontSize: size * 0.92,
              height: 1.0,
              shadows: [
                Shadow(
                  color: Colors.black.withValues(alpha: isDark ? 0.35 : 0.12),
                  blurRadius: 4,
                  offset: const Offset(0, 1),
                ),
              ],
            ),
            textAlign: TextAlign.center,
          ),
        ),
      ),
    );
  }
}
