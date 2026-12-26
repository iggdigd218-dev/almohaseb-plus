// هوية وسمات نشاط الصيدليات (الأزرق الكلاسيكي الموثوق #0F4C81 وكثافة جدولية احترافية)

import 'package:flutter/material.dart';

class PharmacyTheme {
  PharmacyTheme._();

  static const Color primary = Color(0xFF0F4C81);
  static const Color primaryDark = Color(0xFF0F3152);
  static const Color primaryLight = Color(0xFFE8F1F8);
  static const Color accent = Color(0xFF00A896);
  static const Color bgCanvas = Color(0xFFF8FAFC);
  static const Color surfaceCard = Color(0xFFFFFFFF);
  static const Color borderSubtle = Color(0xFFE2E8F0);

  // ألوان حالات الصلاحية والتحذيرات الطبية
  static const Color statusOk = Color(0xFF10B981);
  static const Color statusWarning = Color(0xFFF59E0B);
  static const Color statusCritical = Color(0xFFEF4444);
  static const Color statusCold = Color(0xFF0284C7);
  static const Color statusControlled = Color(0xFF8B5CF6);

  static TextStyle get headerStyle => const TextStyle(
        fontSize: 16,
        fontWeight: FontWeight.bold,
        color: primaryDark,
        fontFamily: 'Cairo',
      );

  static TextStyle get cellStyle => const TextStyle(
        fontSize: 13,
        color: Color(0xFF1E293B),
        fontFamily: 'Cairo',
      );

  static TextStyle get subtextStyle => const TextStyle(
        fontSize: 11,
        color: Color(0xFF64748B),
        fontFamily: 'Cairo',
      );

  static BoxDecoration get compactCardDecoration => BoxDecoration(
        color: surfaceCard,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: borderSubtle),
      );

  static InputDecoration compactInput(String hint, {Widget? prefixIcon, Widget? suffixIcon}) {
    return InputDecoration(
      hintText: hint,
      hintStyle: const TextStyle(fontSize: 12, color: Color(0xFF94A3B8), fontFamily: 'Cairo'),
      prefixIcon: prefixIcon,
      suffixIcon: suffixIcon,
      isDense: true,
      contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      filled: true,
      fillColor: Colors.white,
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(6),
        borderSide: const BorderSide(color: borderSubtle),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(6),
        borderSide: const BorderSide(color: borderSubtle),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(6),
        borderSide: const BorderSide(color: primary, width: 1.5),
      ),
    );
  }
}
