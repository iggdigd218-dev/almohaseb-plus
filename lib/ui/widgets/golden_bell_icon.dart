import 'package:flutter/material.dart';

/// أيقونة الإشعارات الذهبية الموحدة 🔔 (أعلى يسار الشاشة).
/// تُرسم عبر CustomPaint بأيقونة جرس ذهبية حرة وبارزة بدون أي إطار أو خلفية باهتة
/// لتتناسق مع بساطة بقية أيقونات الشريط العلوي.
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
      child: CustomPaint(
        size: Size(size, size),
        painter: _GoldenBellPainter(
          showSparkle: showSparkle || hasUnread,
          isDark: isDark,
        ),
      ),
    );
  }
}

class _GoldenBellPainter extends CustomPainter {
  final bool showSparkle;
  final bool isDark;

  const _GoldenBellPainter({
    required this.showSparkle,
    required this.isDark,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;

    // ظل ناعم خفيف خلف الجرس فقط دون أي إطار أو خلفية دائرية
    final shadowPaint = Paint()
      ..color = Colors.black.withValues(alpha: isDark ? 0.32 : 0.16)
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 1.5);

    final goldGradient = LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      colors: isDark
          ? const [Color(0xFFFEF08A), Color(0xFFFBBF24), Color(0xFFD97706)]
          : const [Color(0xFFFDE047), Color(0xFFF59E0B), Color(0xFFB45309)],
    );

    final rect = Offset.zero & size;
    final fillPaint = Paint()
      ..shader = goldGradient.createShader(rect)
      ..style = PaintingStyle.fill;

    // مسار الجرس الذهبي الحر
    final bellPath = Path()
      // مقبض الجرس العلوي
      ..addOval(Rect.fromCircle(
        center: Offset(w * 0.50, h * 0.14),
        radius: w * 0.065,
      ))
      // جسم الجرس
      ..moveTo(w * 0.50, h * 0.17)
      ..cubicTo(
        w * 0.30,
        h * 0.17,
        w * 0.23,
        h * 0.34,
        w * 0.22,
        h * 0.57,
      )
      ..lineTo(w * 0.14, h * 0.72)
      ..quadraticBezierTo(w * 0.12, h * 0.77, w * 0.18, h * 0.77)
      ..lineTo(w * 0.82, h * 0.77)
      ..quadraticBezierTo(w * 0.88, h * 0.77, w * 0.86, h * 0.72)
      ..lineTo(w * 0.78, h * 0.57)
      ..cubicTo(
        w * 0.77,
        h * 0.34,
        w * 0.70,
        h * 0.17,
        w * 0.50,
        h * 0.17,
      )
      ..close();

    // لسان الجرس السفلي
    final clapperRect = Rect.fromCenter(
      center: Offset(w * 0.50, h * 0.84),
      width: w * 0.20,
      height: h * 0.12,
    );

    canvas.save();
    canvas.translate(0, h * 0.03);
    canvas.drawPath(bellPath, shadowPaint);
    canvas.drawOval(clapperRect, shadowPaint);
    canvas.restore();

    canvas.drawPath(bellPath, fillPaint);

    final clapperPaint = Paint()
      ..color = isDark ? const Color(0xFFD97706) : const Color(0xFF92400E)
      ..style = PaintingStyle.fill;
    canvas.drawOval(clapperRect, clapperPaint);

    // لمعة ضوئية رقيقة على سطح الجرس لزيادة الوضوح
    final highlightPaint = Paint()
      ..color = Colors.white.withValues(alpha: 0.45)
      ..style = PaintingStyle.stroke
      ..strokeWidth = (w * 0.055).clamp(1.0, 2.2)
      ..strokeCap = StrokeCap.round;
    final highlightPath = Path()
      ..moveTo(w * 0.34, h * 0.32)
      ..quadraticBezierTo(w * 0.29, h * 0.44, w * 0.27, h * 0.58);
    canvas.drawPath(highlightPath, highlightPaint);

    if (showSparkle) {
      final sparklePaint = Paint()
        ..color = isDark ? const Color(0xFFFEF9C3) : const Color(0xFFFDE047)
        ..style = PaintingStyle.fill;
      final cx = w * 0.80;
      final cy = h * 0.22;
      final r = w * 0.08;
      final sparklePath = Path()
        ..moveTo(cx, cy - r)
        ..quadraticBezierTo(cx, cy, cx + r, cy)
        ..quadraticBezierTo(cx, cy, cx, cy + r)
        ..quadraticBezierTo(cx, cy, cx - r, cy)
        ..quadraticBezierTo(cx, cy, cx, cy - r)
        ..close();
      canvas.drawPath(sparklePath, sparklePaint);
    }
  }

  @override
  bool shouldRepaint(covariant _GoldenBellPainter oldDelegate) =>
      oldDelegate.showSparkle != showSparkle || oldDelegate.isDark != isDark;
}
