import 'package:flutter/material.dart';

import '../core/desktop.dart';
import '../core/l10n.dart';
import '../core/theme.dart';

/// رأس صفحة مكتبي موحّد على طراز الأنظمة المحاسبية العالمية:
/// أيقونة + عنوان + شارة عدد اختيارية + أزرار إجراءات رئيسية.
class DesktopPageHeader extends StatelessWidget {
  final IconData icon;
  final String title;
  final String? subtitle;
  final String? countLabel;
  final List<Widget> actions;
  final Color? accentColor;

  const DesktopPageHeader({
    super.key,
    required this.icon,
    required this.title,
    this.subtitle,
    this.countLabel,
    this.actions = const [],
    this.accentColor,
  });

  @override
  Widget build(BuildContext context) {
    final accent = accentColor ?? AppColors.primaryOf(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Row(
        children: [
          Container(
            width: 38,
            height: 38,
            decoration: BoxDecoration(
              color: accent.withValues(alpha: 0.10),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: accent.withValues(alpha: 0.22)),
            ),
            alignment: Alignment.center,
            child: Icon(icon, size: 20, color: accent),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        context.tr(title),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 17,
                          fontWeight: FontWeight.w900,
                          color: AppColors.textOf(context),
                        ),
                      ),
                    ),
                    if (countLabel != null && countLabel!.isNotEmpty) ...[
                      const SizedBox(width: 8),
                      DesktopStatusBadge(
                        label: countLabel!,
                        color: accent,
                      ),
                    ],
                  ],
                ),
                if (subtitle != null && subtitle!.isNotEmpty)
                  Text(
                    context.tr(subtitle!),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      color: AppColors.text3Of(context),
                    ),
                  ),
              ],
            ),
          ),
          if (actions.isNotEmpty) ...[
            const SizedBox(width: 12),
            Flexible(
              flex: 0,
              child: Wrap(
                spacing: 8,
                runSpacing: 6,
                alignment: WrapAlignment.end,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: actions,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// شارة حالة أو نوع صغيرة نظيفة بحدود ناعمة.
class DesktopStatusBadge extends StatelessWidget {
  final String label;
  final Color color;
  final IconData? icon;
  final Color? backgroundColor;

  const DesktopStatusBadge({
    super.key,
    required this.label,
    required this.color,
    this.icon,
    this.backgroundColor,
  });

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bg = backgroundColor ??
        color.withValues(alpha: isDark ? 0.20 : 0.11);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: color.withValues(alpha: 0.22)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 13.5, color: color),
            const SizedBox(width: 5),
          ],
          Text(
            context.tr(label),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w800,
              color: color,
              height: 1.2,
            ),
          ),
        ],
      ),
    );
  }
}

/// بطاقة مؤشر مالي لسطح المكتب مستلهمة من لوحة التحكم العالمية (لك / عليك / صافي / إجمالي).
class DesktopHeroStatCard extends StatelessWidget {
  final String title;
  final String value;
  final String? currencyLabel;
  final String? caption;
  final IconData icon;
  final Color color;
  final Color? tintBackground;
  final VoidCallback? onTap;
  final bool selected;

  const DesktopHeroStatCard({
    super.key,
    required this.title,
    required this.value,
    required this.icon,
    required this.color,
    this.currencyLabel,
    this.caption,
    this.tintBackground,
    this.onTap,
    this.selected = false,
  });

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bg = tintBackground ??
        (isDark
            ? Color.alphaBlend(
                color.withValues(alpha: 0.10),
                AppColors.dSurface,
              )
            : Color.alphaBlend(
                color.withValues(alpha: 0.06),
                Colors.white,
              ));
    final borderColor = selected
        ? color
        : color.withValues(alpha: isDark ? 0.28 : 0.18);

    return Material(
      color: bg,
      borderRadius: BorderRadius.circular(10),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: borderColor,
              width: selected ? 1.4 : 1,
            ),
          ),
          child: Row(
            children: [
              Container(
                width: 34,
                height: 34,
                decoration: BoxDecoration(
                  color: color,
                  shape: BoxShape.circle,
                  boxShadow: [
                    BoxShadow(
                      color: color.withValues(alpha: 0.14),
                      blurRadius: 5,
                      offset: const Offset(0, 2),
                    ),
                  ],
                ),
                alignment: Alignment.center,
                child: Icon(icon, size: 18, color: Colors.white),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      context.tr(title),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: AppColors.text2Of(context),
                      ),
                    ),
                    const SizedBox(height: 1),
                    FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: AlignmentDirectional.centerStart,
                      child: Text(
                        value,
                        style: TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.w800,
                          color: color,
                          fontFeatures: const [FontFeature.tabularFigures()],
                          height: 1.15,
                        ),
                      ),
                    ),
                    if ((currencyLabel ?? '').isNotEmpty ||
                        (caption ?? '').isNotEmpty) ...[
                      const SizedBox(height: 1),
                      Text(
                        [
                          if ((currencyLabel ?? '').isNotEmpty) context.tr(currencyLabel!),
                          if ((caption ?? '').isNotEmpty) context.tr(caption!),
                        ].join(' • '),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: AppColors.text3Of(context),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// تعريف عمود في جدول سطح المكتب المؤسسي.
class DesktopTableColumn {
  final String label;
  final double minWidth;
  final int flex;
  final AlignmentGeometry alignment;

  const DesktopTableColumn({
    required this.label,
    this.minWidth = 100,
    this.flex = 1,
    this.alignment = AlignmentDirectional.centerStart,
  });
}

/// صف واحد داخل جدول سطح المكتب المؤسسي.
class DesktopTableRowData {
  final List<Widget> cells;
  final VoidCallback? onTap;
  final Color? rowTint;

  const DesktopTableRowData({
    required this.cells,
    this.onTap,
    this.rowTint,
  });
}

/// جدول بيانات مؤسسي متجاوب لسطح المكتب:
/// - يمتد بعرض الشاشة المتاح عندما تكون الأعمدة ضمن العرض.
/// - يتحول بسلاسة إلى تمرير أفقي عند تضييق النافذة لمنع أي Overflow.
/// - يضم ترويسة ثابتة النمط، وتناوب صفوف ناعم، وحالة hover تفاعلية.
class DesktopDataTable extends StatelessWidget {
  final List<DesktopTableColumn> columns;
  final List<DesktopTableRowData> rows;
  final Widget? emptyState;
  final Widget? headerBar;
  final double horizontalPadding;
  final double rowMinHeight;
  final bool shrinkWrap;

  const DesktopDataTable({
    super.key,
    required this.columns,
    required this.rows,
    this.emptyState,
    this.headerBar,
    this.horizontalPadding = 14,
    this.rowMinHeight = 46,
    this.shrinkWrap = true,
  });

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final headerBg = isDark ? AppColors.dSurface2 : const Color(0xFFF1F5F9);
    final stripeBg = isDark
        ? Colors.white.withValues(alpha: 0.018)
        : const Color(0xFFF8FAFC);
    final border = AppColors.borderOf(context);
    final totalMinWidth = columns.fold<double>(
      horizontalPadding * 2,
      (sum, c) => sum + c.minWidth,
    );

    Widget buildTableContent(double tableWidth) {
      final headerRow = Container(
        color: headerBg,
        padding: EdgeInsets.symmetric(
          horizontal: horizontalPadding,
          vertical: 10,
        ),
        child: Row(
          children: [
            for (final col in columns)
              Expanded(
                flex: col.flex,
                child: Align(
                  alignment: col.alignment,
                  child: Text(
                    context.tr(col.label),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w800,
                      color: AppColors.text2Of(context),
                    ),
                  ),
                ),
              ),
          ],
        ),
      );

      Widget buildRow(int index) {
        final row = rows[index];
        final bg = row.rowTint ??
            (index.isOdd ? stripeBg : Colors.transparent);
        return _DesktopHoverRow(
          backgroundColor: bg,
          minHeight: rowMinHeight,
          horizontalPadding: horizontalPadding,
          onTap: row.onTap,
          child: Row(
            children: [
              for (var c = 0; c < columns.length; c++)
                Expanded(
                  flex: columns[c].flex,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    child: Align(
                      alignment: columns[c].alignment,
                      child: c < row.cells.length
                          ? row.cells[c]
                          : const SizedBox.shrink(),
                    ),
                  ),
                ),
            ],
          ),
        );
      }

      return SizedBox(
        width: tableWidth,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            headerRow,
            Divider(height: 1, thickness: 1, color: border),
            if (rows.isEmpty)
              emptyState ??
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 32),
                    child: Center(
                      child: Text(
                        context.tr('لا توجد بيانات مطابقة', 'No matching data'),
                        style: TextStyle(
                          fontSize: 13,
                          color: AppColors.text3Of(context),
                        ),
                      ),
                    ),
                  )
            else if (shrinkWrap)
              for (var i = 0; i < rows.length; i++) ...[
                if (i > 0) Divider(height: 1, thickness: 0.7, color: border),
                buildRow(i),
              ]
            else
              Expanded(
                child: ListView.separated(
                  itemCount: rows.length,
                  separatorBuilder: (_, __) =>
                      Divider(height: 1, thickness: 0.7, color: border),
                  itemBuilder: (_, i) => buildRow(i),
                ),
              ),
          ],
        ),
      );
    }

    return Container(
      decoration: desktopPanelDecoration(context, radius: 14),
      clipBehavior: Clip.antiAlias,
      child: Column(
        mainAxisSize: shrinkWrap ? MainAxisSize.min : MainAxisSize.max,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (headerBar != null) ...[
            headerBar!,
            Divider(height: 1, thickness: 1, color: border),
          ],
          if (shrinkWrap)
            LayoutBuilder(
              builder: (context, constraints) {
                final avail = constraints.maxWidth.isFinite
                    ? constraints.maxWidth
                    : totalMinWidth;
                if (avail >= totalMinWidth) {
                  return buildTableContent(avail);
                }
                return SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: buildTableContent(totalMinWidth),
                );
              },
            )
          else
            Expanded(
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final avail = constraints.maxWidth.isFinite
                      ? constraints.maxWidth
                      : totalMinWidth;
                  if (avail >= totalMinWidth) {
                    return buildTableContent(avail);
                  }
                  return SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: SizedBox(
                      height: constraints.maxHeight,
                      child: buildTableContent(totalMinWidth),
                    ),
                  );
                },
              ),
            ),
        ],
      ),
    );
  }
}

class _DesktopHoverRow extends StatefulWidget {
  final Widget child;
  final Color backgroundColor;
  final double minHeight;
  final double horizontalPadding;
  final VoidCallback? onTap;

  const _DesktopHoverRow({
    required this.child,
    required this.backgroundColor,
    required this.minHeight,
    required this.horizontalPadding,
    this.onTap,
  });

  @override
  State<_DesktopHoverRow> createState() => _DesktopHoverRowState();
}

class _DesktopHoverRowState extends State<_DesktopHoverRow> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final hoverBg = AppColors.primaryOf(context).withValues(alpha: 0.055);
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      cursor: widget.onTap != null
          ? SystemMouseCursors.click
          : MouseCursor.defer,
      child: Material(
        color: _hover ? hoverBg : widget.backgroundColor,
        child: InkWell(
          onTap: widget.onTap,
          child: Container(
            constraints: BoxConstraints(minHeight: widget.minHeight),
            padding: EdgeInsets.symmetric(
              horizontal: widget.horizontalPadding,
              vertical: 8,
            ),
            alignment: AlignmentDirectional.centerStart,
            child: widget.child,
          ),
        ),
      ),
    );
  }
}

/// شريط أدوات وتصفية مدمج لسطح المكتب.
class DesktopToolbar extends StatelessWidget {
  final Widget? searchField;
  final List<Widget> filters;
  final List<Widget> actions;
  final EdgeInsetsGeometry padding;

  const DesktopToolbar({
    super.key,
    this.searchField,
    this.filters = const [],
    this.actions = const [],
    this.padding = const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
  });

  @override
  Widget build(BuildContext context) {
    return DesktopPanel(
      padding: padding,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final wide = constraints.maxWidth >= 720;
          if (wide && searchField != null) {
            return Row(
              children: [
                SizedBox(
                  width: 280,
                  child: searchField!,
                ),
                if (filters.isNotEmpty) ...[
                  const SizedBox(width: 10),
                  Expanded(
                    child: Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: filters,
                    ),
                  ),
                ] else
                  const Spacer(),
                if (actions.isNotEmpty) ...[
                  const SizedBox(width: 10),
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: actions,
                  ),
                ],
              ],
            );
          }
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  if (searchField != null) Expanded(child: searchField!),
                  if (actions.isNotEmpty) ...[
                    if (searchField != null) const SizedBox(width: 10),
                    if (searchField == null)
                      Expanded(
                        child: Wrap(
                          spacing: 8,
                          runSpacing: 6,
                          alignment: WrapAlignment.end,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: actions,
                        ),
                      )
                    else
                      Flexible(
                        flex: 0,
                        child: Wrap(
                          spacing: 8,
                          runSpacing: 6,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: actions,
                        ),
                      ),
                  ],
                ],
              ),
              if (filters.isNotEmpty) ...[
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: filters,
                ),
              ],
            ],
          );
        },
      ),
    );
  }
}

/// تنسيق أرقام جدولي موحّد لأعمدة المبالغ والكميات.
TextStyle desktopTabularStyle(
  BuildContext context, {
  double fontSize = 13,
  FontWeight fontWeight = FontWeight.w800,
  Color? color,
}) =>
    TextStyle(
      fontSize: fontSize,
      fontWeight: fontWeight,
      color: color ?? AppColors.textOf(context),
      fontFeatures: const [FontFeature.tabularFigures()],
    );
