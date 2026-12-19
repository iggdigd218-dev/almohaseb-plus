// شبكة الأصناف في نقطة البيع (2026-09-24) — بطاقات متجاوبة واضحة الأسعار والأسماء.
//
// • الجوال: 4 أصناف في الصف · التابلت: 6 · الحاسوب: 8 (ديناميكي حسب العرض).
// • اسم الصنف يظهر بوضوح تام على سطرين كحد أقصى دون تداخل مع زر الإضافة (+).
// • رقم الترقيم السريع (PLU) **مخفي**: موجود في النموذج للبحث الرقمي فقط.
library;

import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/business_activity.dart';
import '../core/format.dart';
import '../core/icon_catalog.dart';
import '../core/media_paths.dart';
import '../core/models.dart';
import '../core/theme.dart';

/// اسم بديل قياسي لبطاقة الصنف في شبكة نقطة البيع.
typedef PosItemCard = PosItemTile;

/// بطاقة صنف داخل شبكة نقطة البيع — مطابقة للتصميم المرجعي الحديث.
class PosItemTile extends StatelessWidget {
  const PosItemTile({
    super.key,
    required this.item,
    required this.symbol,
    required this.inCart,
    required this.enabled,
    required this.onAdd,
    this.onLongPress,
    this.isFavorite = false,
    this.tone,
    this.fallbackIcon,
    this.stockOverride,
  });

  final Item item;
  final String symbol;

  /// الكمية الموجودة حالياً في السلة (0 إن لم يُضف بعد).
  final double inCart;

  /// هل الإضافة مسموحة (نفاد المخزون يحظرها إلا بصلاحية البيع السالب).
  final bool enabled;
  final VoidCallback onAdd;
  final VoidCallback? onLongPress;
  final bool isFavorite;

  /// نغمة الباستيل المشتقة من فئة أو قسم الصنف (لتلوين الأيقونة البديلة عند غياب الصورة).
  final AppTone? tone;

  /// الأيقونة البديلة المشتقة من الفئة أو القسم عند غياب صورة الصنف.
  final IconData? fallbackIcon;

  /// رصيد المخزن المحدد إن وُجد (يتجاوز `item.quantity` عند تعدد المخازن).
  final double? stockOverride;

  AppTone get _resolvedTone =>
      tone ??
      IconCatalog.resolveTone(
        fallbackSeed: (item.categoryId ?? item.sectionId ?? item.id ?? item.name.hashCode),
      );

  IconData get _resolvedIcon => fallbackIcon ?? Icons.inventory_2_outlined;

  /// يتحقق من وجود صورة صالحة قابلة للمعاينة (رابط شبكة أو ملف محلي موجود فعلاً).
  static bool hasDisplayableImage(Item item) {
    final img = item.image.trim();
    if (img.isEmpty) return false;
    if (img.startsWith('http://') || img.startsWith('https://')) {
      return true;
    }
    return MediaPaths.exists(img);
  }

  String _rawQtyCount(double q) {
    if (q == 0) return '0';
    return q == q.roundToDouble() ? q.toInt().toString() : Fmt.money(q, 2);
  }

  Widget _buildThumb(BuildContext context) {
    // (PR-8) حدة Retina: نكاش الصورة بكثافة بكسل الشاشة الفيزيائية (280px منطقي)
    // مع ملء كامل لصدر البطاقة (Full-Bleed Top Image) لإبراز صورة الصنف بوضوح.
    final thumbCacheWidth = crispCacheWidth(context, 280);
    if (item.image.isEmpty) return _fallback(context);
    if (item.image.startsWith('http')) {
      return ClipRRect(
        borderRadius: const BorderRadius.vertical(top: Radius.circular(13)),
        child: SizedBox.expand(
          child: Image.network(
            item.image,
            fit: BoxFit.cover,
            cacheWidth: thumbCacheWidth,
            filterQuality: FilterQuality.medium,
            gaplessPlayback: true,
            errorBuilder: (_, __, ___) => _fallback(context),
          ),
        ),
      );
    }
    if (MediaPaths.exists(item.image)) {
      return ClipRRect(
        borderRadius: const BorderRadius.vertical(top: Radius.circular(13)),
        child: SizedBox.expand(
          child: Image.file(
            File(MediaPaths.toAbsolute(item.image)),
            fit: BoxFit.cover,
            cacheWidth: thumbCacheWidth,
            filterQuality: FilterQuality.medium,
            gaplessPlayback: true,
            errorBuilder: (_, __, ___) => _fallback(context),
          ),
        ),
      );
    }
    return _fallback(context);
  }

  @override
  Widget build(BuildContext context) {
    final price = item.sellPrice > 0 ? item.sellPrice : item.buyPrice;
    final effQty = stockOverride ?? item.quantity;
    final isNeg = effQty < 0;
    final isOut = effQty <= 0;
    final isLow = !isOut &&
        (item.low || (item.minQuantity > 0 && effQty <= item.minQuantity));

    final rawCount = _rawQtyCount(effQty);
    final statusLabel = isNeg
        ? 'عجز ${_rawQtyCount(effQty.abs())}'
        : (isOut ? 'نفد 0' : (isLow ? 'منخفض $rawCount' : 'متوفر $rawCount'));
    // (PR-8) شارات نقية مشرقة: أخضر تفاحي نضر للمتوفر، أحمر لطيف صريح
    // للنفاد أو العجز السالب، أصفر عنبري للمنخفض.
    final statusBg = isOut
        ? AppColors.dangerSoftOf(context)
        : (isLow
            ? AppColors.accentSoftOf(context)
            : AppColors.greenSoftOf(context));
    final statusFg = isOut
        ? AppColors.dangerOf(context)
        : (isLow ? AppColors.accentOf(context) : AppColors.greenOf(context));

    final scheme = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final actionBlue = AppColors.primaryOf(context);

    return Opacity(
      opacity: enabled ? 1 : .58,
      child: Container(
        decoration: BoxDecoration(
          color: dark ? AppColors.surfaceOf(context) : Colors.white,
          borderRadius: BorderRadius.circular(13),
          boxShadow: AppShadows.card(scheme),
          border: Border.all(
            color: inCart > 0
                ? actionBlue
                : (dark
                    ? AppColors.borderOf(context)
                    : const Color(0xFFE2E8F0)),
            width: inCart > 0 ? 1.8 : 0.9,
          ),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: enabled
              ? () {
                  HapticFeedback.lightImpact();
                  onAdd();
                }
              : null,
          onLongPress: onLongPress,
          child: Stack(
            children: [
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  // 1) منطقة الصورة أو الأيقونة الملونة تملأ صدر البطاقة بالكامل (حجم كبير وواضح)
                  // مع إظهار رقم الصنف (PLU / رقم الصنف) في الزاوية السفلية اليمنى بوضوح دون تداخل.
                  Expanded(
                    flex: 7,
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        _buildThumb(context),
                        if ((item.plu ?? item.id) != null)
                          Positioned(
                            bottom: 4,
                            right: 4,
                            child: Container(
                              key: ValueKey('pos_item_number_${item.id ?? item.plu}'),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 5,
                                vertical: 1.5,
                              ),
                              decoration: BoxDecoration(
                                color: PosItemTile.hasDisplayableImage(item)
                                    ? Colors.black.withValues(alpha: 0.65)
                                    : (dark
                                        ? Colors.black.withValues(alpha: 0.45)
                                        : Colors.white.withValues(alpha: 0.92)),
                                borderRadius: BorderRadius.circular(6),
                                border: Border.all(
                                  color: PosItemTile.hasDisplayableImage(item)
                                      ? Colors.white.withValues(alpha: 0.28)
                                      : _resolvedTone
                                          .foregroundOf(context)
                                          .withValues(alpha: 0.35),
                                  width: 0.7,
                                ),
                              ),
                              child: Text(
                                '${item.plu ?? item.id}',
                                style: TextStyle(
                                  fontSize: 9.5,
                                  fontWeight: FontWeight.w900,
                                  height: 1.1,
                                  color: PosItemTile.hasDisplayableImage(item)
                                      ? Colors.white
                                      : _resolvedTone.foregroundOf(context),
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                  // 2) تفاصيل الصنف المدمجة أسفل الصورة مباشرة دون فراغات مهدرة.
                  Padding(
                    padding: const EdgeInsets.fromLTRB(5, 4, 5, 4),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(
                          item.name,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontWeight: FontWeight.w800,
                            fontSize: 11.0,
                            height: 1.15,
                            color: AppColors.textOf(context),
                          ),
                        ),
                        const SizedBox(height: 3),
                        // 3) الصف السفلي: شارة التوفر مع العدد يميناً + السعر بخط عريض يساراً.
                        SizedBox(
                          height: 17,
                          child: Row(
                            children: [
                              Container(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 4.5, vertical: 1),
                                decoration: BoxDecoration(
                                  color: statusBg,
                                  borderRadius: BorderRadius.circular(999),
                                ),
                                child: Text(
                                  statusLabel,
                                  style: TextStyle(
                                    fontSize: 8.0,
                                    fontWeight: FontWeight.w800,
                                    color: statusFg,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 3),
                              Expanded(
                                child: FittedBox(
                                  fit: BoxFit.scaleDown,
                                  alignment: AlignmentDirectional.centerEnd,
                                  child: Text(
                                    '${Fmt.money(price)} $symbol',
                                    style: TextStyle(
                                      fontWeight: FontWeight.w900,
                                      fontSize: 11.0,
                                      color: isOut
                                          ? AppColors.dangerOf(context)
                                          : AppColors.greenOf(context),
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              // شارة الزاوية العلوية اليسرى: تعرض (+) قبل الإضافة، وعند الإضافة يظهر العدد.
              PositionedDirectional(
                top: 4,
                end: 4,
                child: Material(
                  color: enabled ? actionBlue : AppColors.text3Of(context),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(999),
                    side: BorderSide(
                      color: AppColors.surfaceOf(context),
                      width: 1.2,
                    ),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: enabled
                        ? () {
                            HapticFeedback.lightImpact();
                            onAdd();
                          }
                        : null,
                    child: Container(
                      constraints: const BoxConstraints(
                        minWidth: 20,
                        minHeight: 20,
                      ),
                      padding: EdgeInsets.symmetric(
                        horizontal: inCart > 9 ? 4 : 0,
                      ),
                      alignment: Alignment.center,
                      child: inCart > 0
                          ? Text(
                              Fmt.money(inCart),
                              style: TextStyle(
                                color: Theme.of(context).colorScheme.onPrimary,
                                fontWeight: FontWeight.w900,
                                fontSize: 10.5,
                                height: 1.0,
                              ),
                            )
                          : Icon(
                              Icons.add_rounded,
                              size: 13,
                              color: Theme.of(context).colorScheme.onPrimary,
                            ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _fallback(BuildContext context) {
    final t = _resolvedTone;
    return Container(
      width: double.infinity,
      height: double.infinity,
      decoration: BoxDecoration(
        color: t.backgroundOf(context),
        borderRadius: const BorderRadius.vertical(top: Radius.circular(13)),
      ),
      alignment: Alignment.center,
      child: Icon(
        _resolvedIcon,
        size: 32,
        color: t.foregroundOf(context),
      ),
    );
  }
}

/// شبكة الأصناف المتجاوبة: 4 على الجوال · 6 على التابلت/لابتوب · 8 على الشاشات العريضة.
class PosItemsGrid extends StatelessWidget {
  const PosItemsGrid({
    super.key,
    required this.items,
    required this.symbol,
    required this.quantityInCart,
    required this.canAdd,
    required this.onAdd,
    this.onLongPress,
    this.canLongPress,
    this.isFavorite,
    this.toneFor,
    this.iconFor,
    this.stockByItemId,
  });

  final List<Item> items;
  final String symbol;

  /// كمية الصنف داخل السلة (لعرض العدّاد على البطاقة).
  final double Function(Item item) quantityInCart;

  /// هل يُسمح بإضافة هذا الصنف (المخزون أو صلاحية البيع السالب).
  final bool Function(Item item) canAdd;

  final void Function(Item item) onAdd;
  final void Function(Item item)? onLongPress;
  final bool Function(Item item)? canLongPress;
  final bool Function(Item item)? isFavorite;
  final AppTone Function(Item item)? toneFor;
  final IconData Function(Item item)? iconFor;
  final Map<int, double>? stockByItemId;

  /// عدد الأعمدة حسب العرض المتاح: 4 · 6 · 8.
  static int crossAxisCountFor(double width) =>
      width >= 1100 ? 8 : (width >= 600 ? 6 : 4);

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final availWidth =
            constraints.maxWidth.isFinite && constraints.maxWidth > 0
                ? constraints.maxWidth
                : MediaQuery.sizeOf(context).width;
        final cross = crossAxisCountFor(availWidth);
        return GridView.builder(
          padding: const EdgeInsets.fromLTRB(8, 4, 8, 96),
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: cross,
            childAspectRatio: cross >= 6 ? .88 : .82,
            crossAxisSpacing: 6,
            mainAxisSpacing: 6,
          ),
          itemCount: items.length,
          itemBuilder: (context, i) {
            final it = items[i];
            final allowLongPress =
                onLongPress != null && (canLongPress?.call(it) ?? true);
            return PosItemTile(
              item: it,
              symbol: symbol,
              inCart: quantityInCart(it),
              enabled: canAdd(it),
              onAdd: () => onAdd(it),
              onLongPress: allowLongPress ? () => onLongPress!(it) : null,
              isFavorite: isFavorite?.call(it) ?? false,
              tone: toneFor?.call(it),
              fallbackIcon: iconFor?.call(it),
              stockOverride: (it.id != null && stockByItemId != null) ? stockByItemId![it.id!] : null,
            );
          },
        );
      },
    );
  }
}

/// شبكة مربعات المطاعم والكافيهات والمأكولات:
/// - مربعات متلاصقة بنسبة 1:1 (بدون فراغات بينها) يفصلها خط رفيع واضح.
/// - خالية تماماً من الصور ومن شارات الكمية/المخزون.
/// - خط واضح وعريض لاسم الصنف في المنتصف + السعر بوضوح.
/// - نظام شطرنجي متعدد الألوان داخل القسم الواحد بحيث يجاور كل مربع ملون مربعات بيضاء من الجهات الأربع.
class RestaurantPosItemsGrid extends StatelessWidget {
  const RestaurantPosItemsGrid({
    super.key,
    required this.items,
    required this.symbol,
    required this.quantityInCart,
    required this.onAdd,
    this.sectionSeed = 0,
  });

  final List<Item> items;
  final String symbol;
  final double Function(Item item) quantityInCart;
  final void Function(Item item) onAdd;
  final int sectionSeed;

  static int crossAxisCountFor(double width) {
    if (width >= 1200) return 6;
    if (width >= 900) return 5;
    if (width >= 600) return 4;
    return 3;
  }

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final lineColor = dark ? AppColors.borderOf(context) : const Color(0xFFCBD5E1);
    final actionBlue = AppColors.primaryOf(context);

    return LayoutBuilder(
      builder: (context, constraints) {
        final availWidth =
            constraints.maxWidth.isFinite && constraints.maxWidth > 0
                ? constraints.maxWidth
                : MediaQuery.sizeOf(context).width;
        final cross = crossAxisCountFor(availWidth);

        return GridView.builder(
          padding: const EdgeInsets.only(bottom: 96),
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: cross,
            childAspectRatio: 1.0,
            crossAxisSpacing: 0,
            mainAxisSpacing: 0,
          ),
          itemCount: items.length,
          itemBuilder: (context, i) {
            final item = items[i];
            final inCart = quantityInCart(item);
            final price = item.sellPrice > 0 ? item.sellPrice : item.buyPrice;
            final tileBg = posRestaurantCheckerboardCellColor(
              index: i,
              columns: cross,
              seed: sectionSeed,
              isDark: dark,
            );

            return Material(
              color: tileBg,
              child: InkWell(
                onTap: () {
                  HapticFeedback.lightImpact();
                  onAdd(item);
                },
                child: Container(
                  decoration: BoxDecoration(
                    border: Border.all(
                      color: inCart > 0 ? actionBlue : lineColor,
                      width: inCart > 0 ? 1.8 : 0.5,
                    ),
                  ),
                  child: Stack(
                    children: [
                      Center(
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(6, 10, 6, 18),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Text(
                                item.name,
                                maxLines: 3,
                                overflow: TextOverflow.ellipsis,
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  fontWeight: FontWeight.w900,
                                  fontSize: cross >= 5 ? 13.0 : 12.5,
                                  height: 1.22,
                                  color: dark
                                      ? Colors.white
                                      : kRestaurantText,
                                ),
                              ),
                              const SizedBox(height: 5),
                              FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Text(
                                  '${Fmt.money(price)} $symbol',
                                  style: TextStyle(
                                    fontWeight: FontWeight.w900,
                                    fontSize: cross >= 5 ? 12.0 : 11.5,
                                    color: dark
                                        ? kRestaurantPrimaryLight
                                        : kRestaurantPrimaryDark,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      if ((item.plu ?? item.id) != null)
                        Positioned(
                          bottom: 3,
                          right: 4,
                          child: Container(
                            key: ValueKey('pos_item_number_${item.id ?? item.plu}'),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 5,
                              vertical: 1.5,
                            ),
                            decoration: BoxDecoration(
                              color: dark
                                  ? Colors.white.withValues(alpha: 0.12)
                                  : kRestaurantChipWarm.withValues(alpha: 0.9),
                              borderRadius: BorderRadius.circular(5),
                            ),
                            child: Text(
                              '${item.plu ?? item.id}',
                              style: TextStyle(
                                fontSize: 9.5,
                                fontWeight: FontWeight.w900,
                                height: 1.1,
                                color: dark
                                    ? const Color(0xFFFDE68A)
                                    : kRestaurantPrimaryDark,
                              ),
                            ),
                          ),
                        ),
                      if (inCart > 0)
                        PositionedDirectional(
                          top: 4,
                          end: 4,
                          child: Container(
                            constraints: const BoxConstraints(
                              minWidth: 20,
                              minHeight: 20,
                            ),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 5,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: actionBlue,
                              borderRadius: BorderRadius.circular(999),
                            ),
                            alignment: Alignment.center,
                            child: Text(
                              Fmt.money(inCart),
                              style: TextStyle(
                                color: dark ? Colors.black : kRestaurantOnPrimary,
                                fontWeight: FontWeight.w900,
                                fontSize: 10.5,
                                height: 1.0,
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }
}

/// نافذة منبثقة وسط الشاشة لمعاينة صورة الصنف بدقة عالية مع دعم التكبير والتحريك
/// والخروج الفوري عند لمس أي مكان خارج النافذة.
Future<void> showPosItemImagePreviewDialog(
  BuildContext context, {
  required Item item,
}) async {
  if (!PosItemTile.hasDisplayableImage(item)) return;
  await showDialog<void>(
    context: context,
    barrierDismissible: true,
    barrierColor: Colors.black.withValues(alpha: 0.56),
    builder: (ctx) => _PosItemImagePreviewDialog(item: item),
  );
}

class _PosItemImagePreviewDialog extends StatefulWidget {
  const _PosItemImagePreviewDialog({required this.item});

  final Item item;

  @override
  State<_PosItemImagePreviewDialog> createState() =>
      _PosItemImagePreviewDialogState();
}

class _PosItemImagePreviewDialogState extends State<_PosItemImagePreviewDialog>
    with SingleTickerProviderStateMixin {
  final TransformationController _txCtrl = TransformationController();
  late final AnimationController _animCtrl;
  Animation<Matrix4>? _matrixAnim;
  TapDownDetails? _doubleTapDetails;
  bool _isZoomed = false;

  @override
  void initState() {
    super.initState();
    _animCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 200),
    )..addListener(() {
        if (_matrixAnim != null) {
          _txCtrl.value = _matrixAnim!.value;
        }
      });
    _txCtrl.addListener(_onMatrixChanged);
  }

  void _onMatrixChanged() {
    final zoomedNow = _txCtrl.value.getMaxScaleOnAxis() > 1.05;
    if (zoomedNow != _isZoomed && mounted) {
      setState(() => _isZoomed = zoomedNow);
    }
  }

  @override
  void dispose() {
    _txCtrl.removeListener(_onMatrixChanged);
    _txCtrl.dispose();
    _animCtrl.dispose();
    super.dispose();
  }

  void _animateTo(Matrix4 target) {
    _matrixAnim = Matrix4Tween(
      begin: _txCtrl.value,
      end: target,
    ).animate(CurvedAnimation(parent: _animCtrl, curve: Curves.easeOutCubic));
    _animCtrl.forward(from: 0);
  }

  void _toggleZoom(double boxW, double boxH, [Offset? localFocal]) {
    if (_isZoomed) {
      _animateTo(Matrix4.identity());
      return;
    }
    const scale = 2.4;
    final focal = localFocal ?? Offset(boxW / 2, boxH / 2);
    final rawTx = -focal.dx * (scale - 1.0);
    final rawTy = -focal.dy * (scale - 1.0);
    final tx = rawTx.clamp(-(boxW * (scale - 1.0)), 0.0);
    final ty = rawTy.clamp(-(boxH * (scale - 1.0)), 0.0);
    final target = Matrix4.diagonal3Values(scale, scale, 1.0)
      ..setTranslationRaw(tx, ty, 0.0);
    _animateTo(target);
  }

  Widget _buildFullImage(BuildContext context) {
    final raw = widget.item.image.trim();
    final highResWidth = crispCacheWidth(context, 1000);
    final fallback = Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Icons.broken_image_outlined,
            size: 42,
            color: AppColors.text3Of(context),
          ),
          const SizedBox(height: 8),
          Text(
            'تعذر عرض الصورة',
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              color: AppColors.text2Of(context),
            ),
          ),
        ],
      ),
    );

    if (raw.startsWith('http://') || raw.startsWith('https://')) {
      return Image.network(
        raw,
        fit: BoxFit.contain,
        cacheWidth: highResWidth,
        filterQuality: FilterQuality.high,
        gaplessPlayback: true,
        loadingBuilder: (ctx, child, progress) {
          if (progress == null) return child;
          return const Center(
            child: SizedBox(
              width: 28,
              height: 28,
              child: CircularProgressIndicator(strokeWidth: 2.4),
            ),
          );
        },
        errorBuilder: (_, __, ___) => fallback,
      );
    }

    if (MediaPaths.exists(raw)) {
      return Image.file(
        File(MediaPaths.toAbsolute(raw)),
        fit: BoxFit.contain,
        cacheWidth: highResWidth,
        filterQuality: FilterQuality.high,
        gaplessPlayback: true,
        errorBuilder: (_, __, ___) => fallback,
      );
    }

    return fallback;
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final isCompact = size.width < 600;
    final cardWidth = (isCompact ? size.width * 0.84 : size.width * 0.52)
        .clamp(240.0, 450.0);
    final maxImageHeight = (size.height * 0.54).clamp(220.0, 460.0);
    final imageBoxHeight = math.min(cardWidth, maxImageHeight);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final imageCanvasBg =
        isDark ? const Color(0xFF0B1220) : const Color(0xFFF8FAFC);

    return Dialog(
      backgroundColor: Colors.transparent,
      elevation: 0,
      insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 20),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: cardWidth),
        child: Material(
          color: AppColors.surfaceOf(context),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(18),
            side: BorderSide(
              color: AppColors.borderOf(context),
              width: 1,
            ),
          ),
          elevation: 16,
          shadowColor: Colors.black.withValues(alpha: 0.35),
          clipBehavior: Clip.antiAlias,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // رأس النافذة: اسم الصنف بوضوح + زر تكبير/إعادة ضبط سريع
              Padding(
                padding: const EdgeInsets.fromLTRB(10, 10, 14, 10),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        widget.item.name,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 14.5,
                          fontWeight: FontWeight.w800,
                          height: 1.25,
                          color: AppColors.textOf(context),
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      tooltip: _isZoomed
                          ? 'إعادة الحجم الطبيعي'
                          : 'تكبير الصورة',
                      icon: Icon(
                        _isZoomed
                            ? Icons.zoom_out_map_rounded
                            : Icons.zoom_in_rounded,
                        size: 20,
                        color: AppColors.primaryOf(context),
                      ),
                      onPressed: () =>
                          _toggleZoom(cardWidth, imageBoxHeight),
                    ),
                  ],
                ),
              ),
              Divider(height: 1, thickness: 1, color: AppColors.borderOf(context)),
              // منطقة عرض الصورة مع دعم التكبير والتحريك باللمس والنقر المزدوج
              Container(
                width: cardWidth,
                height: imageBoxHeight,
                color: imageCanvasBg,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onDoubleTapDown: (d) => _doubleTapDetails = d,
                  onDoubleTap: () => _toggleZoom(
                    cardWidth,
                    imageBoxHeight,
                    _doubleTapDetails?.localPosition,
                  ),
                  child: InteractiveViewer(
                    transformationController: _txCtrl,
                    minScale: 1.0,
                    maxScale: 4.5,
                    panEnabled: true,
                    scaleEnabled: true,
                    clipBehavior: Clip.hardEdge,
                    child: SizedBox(
                      width: cardWidth,
                      height: imageBoxHeight,
                      child: _buildFullImage(context),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
