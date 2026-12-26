import 'package:flutter/material.dart';

/// نظام ألوان وأنماط قالب إدارة الصيدليات الكلاسيكي (Onyx Pro ERP).
/// يستخدم الخط الافتراضي النشط للتطبيق دون فرض خط غير مضمّن.
class PharmacyTheme {
  PharmacyTheme._();

  // لوحة الأزرق الفولاذي الكلاسيكي (مطابقة للصور المرجعية)
  static const Color primary = Color(0xFF0F4C81);
  static const Color primaryDark = Color(0xFF0F3152);
  static const Color primaryGradientEnd = Color(0xFF0A355B);
  static const Color primaryHover = Color(0xFF0B3B64);

  // خلفيات الألواح والجدول
  static const Color bgCanvas = Color(0xFFEBF1F7);
  static const Color bgPanel = Color(0xFFEEF4FA);
  static const Color bgToolbar = Color(0xFFDCE9F5);
  static const Color bgTabBar = Color(0xFFCFE0EF);
  static const Color bgTabHover = Color(0xFFE7F0F9);
  static const Color bgRowAlt = Color(0xFFF8FBFE);
  static const Color bgRowActive = Color(0xFFE3F0FC);
  static const Color bgRowHover = Color(0xFFF4F8FC);
  static const Color bgSubHeader = Color(0xFFE6F0F8);
  static const Color bgSubBody = Color(0xFFF3F7FB);
  static const Color bgSubTableHead = Color(0xFFF0F5FA);
  static const Color bgEmpty = Color(0xFFFAFCFE);
  static const Color bgReadOnly = Color(0xFFF6F9FC);
  static const Color surfaceCard = Color(0xFFFFFFFF);

  // الحدود الرفيعة
  static const Color borderOuter = Color(0xFF9BB7D0);
  static const Color borderInner = Color(0xFFB8CDE0);
  static const Color borderGridHeader = Color(0xFFB2C9DE);
  static const Color borderCell = Color(0xFFD5E1EC);
  static const Color borderSubCell = Color(0xFFE5ECF4);

  // ألوان النصوص
  static const Color textDark = Color(0xFF0F1E2E);
  static const Color textLabel = Color(0xFF2A4763);
  static const Color textMuted = Color(0xFF54708A);
  static const Color textLightBlue = Color(0xFFDCE9F5);
  static const Color textSoftBlue = Color(0xFFCBE0F4);

  // ألوان الإجراءات والحالات
  static const Color saveGreen = Color(0xFF0E7C6B);
  static const Color saveGreenDark = Color(0xFF0A6254);
  static const Color statusOk = Color(0xFF0E7C6B);
  static const Color statusWarning = Color(0xFFB45309);
  static const Color statusWarningBg = Color(0xFFFFFBEB);
  static const Color statusCritical = Color(0xFFB91C1C);
  static const Color statusCriticalDark = Color(0xFF991B1B);
  static const Color statusCriticalBg = Color(0xFFFEF2F2);
  static const Color statusCriticalBtnBg = Color(0xFFFFF8F8);
  static const Color statusCriticalBorder = Color(0xFFD4A5A5);

  static const List<FontFeature> tabular = [FontFeature.tabularFigures()];

  static TextStyle get headerTitle => const TextStyle(
        fontSize: 13,
        fontWeight: FontWeight.w700,
        color: Colors.white,
        height: 1.25,
      );

  static TextStyle get headerSub => const TextStyle(
        fontSize: 10.5,
        color: textLightBlue,
        height: 1.25,
      );

  static TextStyle get labelStyle => const TextStyle(
        fontSize: 10.5,
        fontWeight: FontWeight.w700,
        color: textLabel,
      );

  static TextStyle get cellStyle => const TextStyle(
        fontSize: 10.5,
        color: textDark,
        fontFeatures: tabular,
      );

  static TextStyle get numStyle => const TextStyle(
        fontSize: 10.5,
        fontWeight: FontWeight.w700,
        color: textDark,
        fontFeatures: tabular,
      );

  static TextStyle get gridHeadStyle => const TextStyle(
        fontSize: 10.5,
        fontWeight: FontWeight.w700,
        color: primaryDark,
      );

  static BoxDecoration panelBox({Color color = surfaceCard, double radius = 3}) =>
      BoxDecoration(
        color: color,
        borderRadius: BorderRadius.circular(radius),
        border: Border.all(color: borderOuter),
      );

  static BoxDecoration innerBox({Color color = bgPanel, double radius = 3}) =>
      BoxDecoration(
        color: color,
        borderRadius: BorderRadius.circular(radius),
        border: Border.all(color: borderInner),
      );

  static InputDecoration erpFieldDecoration({
    String? hint,
    Widget? prefixIcon,
    Widget? suffixIcon,
    Color fillColor = Colors.white,
    Color borderColor = borderInner,
    Color focusColor = primary,
    EdgeInsetsGeometry padding = const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
  }) {
    return InputDecoration(
      hintText: hint,
      hintStyle: const TextStyle(fontSize: 10.5, color: Color(0xFF6B849B)),
      prefixIcon: prefixIcon,
      suffixIcon: suffixIcon,
      prefixIconConstraints: const BoxConstraints(minWidth: 26, minHeight: 22),
      suffixIconConstraints: const BoxConstraints(minWidth: 24, minHeight: 22),
      isDense: true,
      contentPadding: padding,
      filled: true,
      fillColor: fillColor,
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(2),
        borderSide: BorderSide(color: borderColor),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(2),
        borderSide: BorderSide(color: borderColor),
      ),
      disabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(2),
        borderSide: const BorderSide(color: borderCell),
      ),
      errorBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(2),
        borderSide: const BorderSide(color: statusCritical),
      ),
      focusedErrorBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(2),
        borderSide: const BorderSide(color: statusCriticalDark, width: 1.2),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(2),
        borderSide: BorderSide(color: focusColor, width: 1.2),
      ),
    );
  }

  /// سمة فاتحة معزولة لقالب الصيدلية الكلاسيكي تمنع تسرب ألوان الوضع الداكن
  /// إلى القوائم المنسدلة أو النوافذ المنبثقة أو أشرطة البحث.
  static ThemeData themeData(ThemeData base) {
    final fontFamily = base.textTheme.bodyMedium?.fontFamily;
    const scheme = ColorScheme.light(
      primary: primary,
      onPrimary: Colors.white,
      primaryContainer: bgToolbar,
      onPrimaryContainer: primaryDark,
      secondary: saveGreen,
      onSecondary: Colors.white,
      surface: Colors.white,
      onSurface: textDark,
      onSurfaceVariant: textLabel,
      surfaceContainerLowest: Colors.white,
      surfaceContainerLow: bgRowAlt,
      surfaceContainer: bgPanel,
      surfaceContainerHigh: bgToolbar,
      surfaceContainerHighest: bgTabBar,
      error: statusCritical,
      onError: Colors.white,
      outline: borderOuter,
      outlineVariant: borderCell,
    );
    final baseText = ThemeData.light().textTheme;
    final textTheme = baseText.apply(
      fontFamily: fontFamily,
      bodyColor: textDark,
      displayColor: textDark,
    );
    return ThemeData(
      useMaterial3: true,
      brightness: Brightness.light,
      fontFamily: fontFamily,
      colorScheme: scheme,
      scaffoldBackgroundColor: bgCanvas,
      canvasColor: Colors.white,
      cardColor: Colors.white,
      dividerColor: borderCell,
      hintColor: const Color(0xFF6B849B),
      textTheme: textTheme,
      primaryTextTheme: textTheme,
      iconTheme: const IconThemeData(color: textLabel, size: 16),
      textSelectionTheme: const TextSelectionThemeData(
        cursorColor: primary,
        selectionColor: Color(0x400F4C81),
        selectionHandleColor: primary,
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: Colors.white,
        isDense: true,
        contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        hintStyle: const TextStyle(fontSize: 11, color: Color(0xFF6B849B)),
        labelStyle: const TextStyle(fontSize: 11, color: textLabel),
        floatingLabelStyle: const TextStyle(fontSize: 10.5, color: primary),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(2),
          borderSide: const BorderSide(color: borderInner),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(2),
          borderSide: const BorderSide(color: borderInner),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(2),
          borderSide: const BorderSide(color: primary, width: 1.2),
        ),
        disabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(2),
          borderSide: const BorderSide(color: borderCell),
        ),
        errorBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(2),
          borderSide: const BorderSide(color: statusCritical),
        ),
        focusedErrorBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(2),
          borderSide: const BorderSide(color: statusCriticalDark, width: 1.2),
        ),
      ),
      popupMenuTheme: PopupMenuThemeData(
        color: Colors.white,
        surfaceTintColor: Colors.transparent,
        elevation: 4,
        textStyle: TextStyle(
          fontFamily: fontFamily,
          color: textDark,
          fontSize: 11.5,
          fontWeight: FontWeight.w600,
        ),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(3),
          side: const BorderSide(color: borderOuter),
        ),
      ),
      dropdownMenuTheme: DropdownMenuThemeData(
        textStyle: TextStyle(
          fontFamily: fontFamily,
          color: textDark,
          fontSize: 11,
          fontWeight: FontWeight.w600,
        ),
        menuStyle: MenuStyle(
          backgroundColor: const WidgetStatePropertyAll(Colors.white),
          surfaceTintColor: const WidgetStatePropertyAll(Colors.transparent),
          elevation: const WidgetStatePropertyAll(4),
          shape: WidgetStatePropertyAll(
            RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(3),
              side: const BorderSide(color: borderOuter),
            ),
          ),
        ),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: Colors.white,
        surfaceTintColor: Colors.transparent,
        titleTextStyle: TextStyle(
          fontFamily: fontFamily,
          color: primaryDark,
          fontSize: 13,
          fontWeight: FontWeight.w700,
        ),
        contentTextStyle: TextStyle(
          fontFamily: fontFamily,
          color: textDark,
          fontSize: 11.5,
        ),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(3),
          side: const BorderSide(color: borderOuter),
        ),
      ),
      bottomSheetTheme: const BottomSheetThemeData(
        backgroundColor: Colors.white,
        surfaceTintColor: Colors.transparent,
        modalBackgroundColor: Colors.white,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(6)),
        ),
      ),
      listTileTheme: const ListTileThemeData(
        dense: true,
        textColor: textDark,
        iconColor: textLabel,
      ),
      checkboxTheme: CheckboxThemeData(
        fillColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.selected) ? primary : Colors.white,
        ),
        checkColor: const WidgetStatePropertyAll(Colors.white),
        side: const BorderSide(color: borderOuter),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(foregroundColor: primary),
      ),
      datePickerTheme: DatePickerThemeData(
        backgroundColor: Colors.white,
        surfaceTintColor: Colors.transparent,
        headerBackgroundColor: primary,
        headerForegroundColor: Colors.white,
        weekdayStyle: const TextStyle(color: textLabel, fontWeight: FontWeight.w700),
        dayForegroundColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.selected) ? Colors.white : textDark,
        ),
        dayBackgroundColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.selected) ? primary : null,
        ),
        todayForegroundColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.selected) ? Colors.white : primary,
        ),
        yearForegroundColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.selected) ? Colors.white : textDark,
        ),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(4),
          side: const BorderSide(color: borderOuter),
        ),
      ),
    );
  }

  /// تغليف عنصر واجهة (شاشة أو نافذة منبثقة أو منتقي تاريخ) بسمة الصيدلية الفاتحة.
  static Widget wrapLight(BuildContext context, Widget child) {
    return Theme(
      data: themeData(Theme.of(context)),
      child: child,
    );
  }
}

/// زر شريط أدوات مستند ERP مضغوط وموحّد
class PharmacyToolButton extends StatelessWidget {
  final IconData icon;
  final String label;
  final String? shortcut;
  final VoidCallback? onPressed;
  final Color bg;
  final Color fg;
  final Color border;
  final Color? shortcutColor;

  const PharmacyToolButton({
    super.key,
    required this.icon,
    required this.label,
    this.shortcut,
    required this.onPressed,
    this.bg = Colors.white,
    this.fg = PharmacyTheme.primary,
    this.border = PharmacyTheme.borderOuter,
    this.shortcutColor,
  });

  @override
  Widget build(BuildContext context) {
    final enabled = onPressed != null;
    return Opacity(
      opacity: enabled ? 1.0 : 0.48,
      child: Material(
        color: bg,
        borderRadius: BorderRadius.circular(2),
        child: InkWell(
          onTap: onPressed,
          borderRadius: BorderRadius.circular(2),
          child: Container(
            height: 26,
            padding: const EdgeInsets.symmetric(horizontal: 8),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(2),
              border: Border.all(color: border),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(icon, size: 13, color: fg),
                const SizedBox(width: 4),
                Text(
                  label,
                  style: TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w700,
                    color: fg,
                    height: 1.1,
                  ),
                ),
                if (shortcut != null && shortcut!.isNotEmpty) ...[
                  const SizedBox(width: 4),
                  Text(
                    shortcut!,
                    style: TextStyle(
                      fontSize: 9.5,
                      fontWeight: FontWeight.w600,
                      color: shortcutColor ?? PharmacyTheme.textMuted,
                      fontFeatures: PharmacyTheme.tabular,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// خلية رأس عمود جدول ERP بحدود رفيعة
class PharmacyHeaderCell extends StatelessWidget {
  final String text;
  final double width;
  final TextAlign align;
  final bool showLeftBorder;

  const PharmacyHeaderCell({
    super.key,
    required this.text,
    required this.width,
    this.align = TextAlign.right,
    this.showLeftBorder = true,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      width: width,
      height: 26,
      padding: const EdgeInsets.symmetric(horizontal: 5),
      alignment: align == TextAlign.center
          ? Alignment.center
          : align == TextAlign.left
              ? Alignment.centerLeft
              : Alignment.centerRight,
      decoration: BoxDecoration(
        color: PharmacyTheme.bgToolbar,
        border: Border(
          bottom: const BorderSide(color: PharmacyTheme.borderGridHeader),
          left: showLeftBorder
              ? const BorderSide(color: PharmacyTheme.borderGridHeader)
              : BorderSide.none,
        ),
      ),
      child: Text(
        text,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        textAlign: align,
        style: PharmacyTheme.gridHeadStyle,
      ),
    );
  }
}

/// قائمة منسدلة مدمجة تظهر مباشرة أسفل مربع الاختيار وبعرض مطابق له (أو أوسع قليلاً)
/// مع خلفية بيضاء عالية التباين ونصوص داكنة لا تتأثر بالوضع الداكن للتطبيق.
class PharmacyDropdown<T> extends StatelessWidget {
  final T value;
  final List<DropdownMenuItem<T>> items;
  final ValueChanged<T?> onChanged;
  final bool enabled;
  final double height;
  final double fontSize;
  final double itemHeight;
  final double extraMenuWidth;
  final double maxMenuHeight;

  const PharmacyDropdown({
    super.key,
    required this.value,
    required this.items,
    required this.onChanged,
    this.enabled = true,
    this.height = 24,
    this.fontSize = 10.5,
    this.itemHeight = 30,
    this.extraMenuWidth = 44,
    this.maxMenuHeight = 260,
  });

  @override
  Widget build(BuildContext context) {
    if (items.isEmpty) {
      return Container(
        height: height,
        padding: const EdgeInsets.symmetric(horizontal: 5),
        decoration: BoxDecoration(
          color: PharmacyTheme.bgReadOnly,
          borderRadius: BorderRadius.circular(2),
          border: Border.all(color: PharmacyTheme.borderInner),
        ),
      );
    }

    final selectedItem = items.firstWhere(
      (it) => it.value == value,
      orElse: () => items.first,
    );
    final isInteractive = enabled && items.isNotEmpty;

    return LayoutBuilder(
      builder: (ctx, boxConstraints) {
        final hasWidth = boxConstraints.hasBoundedWidth && boxConstraints.maxWidth.isFinite;
        final minMenuWidth = hasWidth ? boxConstraints.maxWidth : 120.0;
        final maxMenuWidth = hasWidth
            ? (boxConstraints.maxWidth + extraMenuWidth).clamp(boxConstraints.maxWidth, 280.0)
            : 260.0;

        return PopupMenuButton<T>(
          enabled: isInteractive,
          tooltip: '',
          position: PopupMenuPosition.under,
          offset: const Offset(0, 2),
          color: Colors.white,
          surfaceTintColor: Colors.transparent,
          elevation: 4,
          padding: EdgeInsets.zero,
          menuPadding: const EdgeInsets.symmetric(vertical: 2),
          constraints: BoxConstraints(
            minWidth: minMenuWidth,
            maxWidth: maxMenuWidth,
            maxHeight: maxMenuHeight,
          ),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(3),
            side: const BorderSide(color: PharmacyTheme.borderOuter),
          ),
          onSelected: (v) {
            if (isInteractive) onChanged(v);
          },
          itemBuilder: (_) => [
            for (final item in items)
              if (item.value != null)
                PopupMenuItem<T>(
                  value: item.value as T,
                  enabled: item.enabled,
                  height: itemHeight,
                  padding: EdgeInsets.zero,
                  child: Container(
                    height: itemHeight,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    color: item.value == selectedItem.value
                        ? PharmacyTheme.bgRowActive
                        : Colors.transparent,
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Flexible(
                          child: DefaultTextStyle.merge(
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: fontSize,
                              fontWeight: item.value == selectedItem.value
                                  ? FontWeight.w700
                                  : FontWeight.w600,
                              color: item.value == selectedItem.value
                                  ? PharmacyTheme.primaryDark
                                  : PharmacyTheme.textDark,
                            ),
                            child: item.child,
                          ),
                        ),
                        if (item.value == selectedItem.value) ...[
                          const SizedBox(width: 4),
                          const Icon(
                            Icons.check,
                            size: 13,
                            color: PharmacyTheme.primary,
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
          ],
          child: Container(
            height: height,
            padding: const EdgeInsets.symmetric(horizontal: 5),
            decoration: BoxDecoration(
              color: isInteractive ? Colors.white : PharmacyTheme.bgReadOnly,
              borderRadius: BorderRadius.circular(2),
              border: Border.all(color: PharmacyTheme.borderInner),
            ),
            child: Row(
              children: [
                Expanded(
                  child: DefaultTextStyle.merge(
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: fontSize,
                      fontWeight: FontWeight.w600,
                      color: isInteractive
                          ? PharmacyTheme.textDark
                          : PharmacyTheme.textMuted,
                    ),
                    child: selectedItem.child,
                  ),
                ),
                const SizedBox(width: 2),
                Icon(
                  Icons.keyboard_arrow_down,
                  size: 15,
                  color: isInteractive
                      ? PharmacyTheme.textLabel
                      : PharmacyTheme.textMuted,
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}
