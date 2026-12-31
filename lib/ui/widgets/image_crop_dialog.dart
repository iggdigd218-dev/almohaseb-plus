import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:image/image.dart' as img;
import 'package:path_provider/path_provider.dart';

import '../../core/theme.dart';
import '../../core/l10n.dart';

/// نافذة تفاعلية لاقتصاص صورة الصنف قبل اعتمادها وحفظها.
///
/// تعيد مسار ملف JPEG المؤقت المقتصّ، أو `null` إذا ألغى المستخدم.
Future<String?> showImageCropDialog(
  BuildContext context, {
  required String sourcePath,
  String? title,
}) {
  final resolvedTitle =
      title != null ? context.tr(title) : context.tr('اقتصاص صورة الصنف', 'Crop Item Image');
  return showDialog<String>(
    context: context,
    barrierDismissible: false,
    builder: (ctx) => _ImageCropDialog(
      sourcePath: sourcePath,
      title: resolvedTitle,
    ),
  );
}

enum _CropAspectPreset {
  free('حر', null),
  square('1:1', 1.0),
  fourThree('4:3', 4.0 / 3.0),
  sixteenNine('16:9', 16.0 / 9.0);

  const _CropAspectPreset(this.label, this.ratio);
  final String label;
  final double? ratio;
}

class _ImageCropDialog extends StatefulWidget {
  const _ImageCropDialog({
    required this.sourcePath,
    required this.title,
  });

  final String sourcePath;
  final String title;

  @override
  State<_ImageCropDialog> createState() => _ImageCropDialogState();
}

class _ImageCropDialogState extends State<_ImageCropDialog> {
  img.Image? _decoded;
  Uint8List? _previewBytes;
  bool _loading = true;
  bool _saving = false;
  String? _error;

  _CropAspectPreset _preset = _CropAspectPreset.square;
  Rect _normRect = const Rect.fromLTWH(0.1, 0.1, 0.8, 0.8);
  String? _activeHandle; // 'move' | 'tl' | 'tr' | 'bl' | 'br'

  @override
  void initState() {
    super.initState();
    _loadSource();
  }

  Future<void> _loadSource() async {
    try {
      final raw = await File(widget.sourcePath).readAsBytes();
      final decoded = img.decodeImage(raw);
      if (decoded == null) {
        if (!mounted) return;
        setState(() {
          _loading = false;
          _error = mounted ? context.tr('تعذّر قراءة الصورة للاقتصاص', 'Failed to decode image for cropping') : 'تعذّر قراءة الصورة للاقتصاص';
        });
        return;
      }
      final oriented = img.bakeOrientation(decoded);
      final encoded = Uint8List.fromList(img.encodeJpg(oriented, quality: 90));
      if (!mounted) return;
      setState(() {
        _decoded = oriented;
        _previewBytes = encoded;
        _loading = false;
      });
      _applyPreset(_CropAspectPreset.square);
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = mounted ? context.tr('تعذّر فتح الصورة', 'Failed to open image') : 'تعذّر فتح الصورة';
      });
    }
  }

  void _applyPreset(_CropAspectPreset preset) {
    final image = _decoded;
    if (image == null) {
      setState(() => _preset = preset);
      return;
    }
    final targetRatio = preset.ratio;
    if (targetRatio == null) {
      setState(() => _preset = preset);
      return;
    }
    final imgW = image.width.toDouble();
    final imgH = image.height.toDouble();
    final imgRatio = imgW / imgH;

    double normW;
    double normH;
    // نريد: (normW * imgW) / (normH * imgH) == targetRatio
    // أي: normW / normH == targetRatio / imgRatio
    final normAspect = targetRatio / imgRatio;
    if (normAspect >= 1.0) {
      normW = 0.84;
      normH = normW / normAspect;
      if (normH > 0.84) {
        normH = 0.84;
        normW = normH * normAspect;
      }
    } else {
      normH = 0.84;
      normW = normH * normAspect;
      if (normW > 0.84) {
        normW = 0.84;
        normH = normW / normAspect;
      }
    }
    normW = normW.clamp(0.15, 1.0);
    normH = normH.clamp(0.15, 1.0);
    setState(() {
      _preset = preset;
      _normRect = Rect.fromLTWH(
        (1.0 - normW) / 2,
        (1.0 - normH) / 2,
        normW,
        normH,
      );
    });
  }

  Rect _computeImageDisplayRect(Size viewport, double imgW, double imgH) {
    final scale = math.min(viewport.width / imgW, viewport.height / imgH);
    final w = imgW * scale;
    final h = imgH * scale;
    final left = (viewport.width - w) / 2;
    final top = (viewport.height - h) / 2;
    return Rect.fromLTWH(left, top, w, h);
  }

  void _onPanStart(DragStartDetails details, Rect imgRect) {
    final local = details.localPosition;
    final cropPx = Rect.fromLTWH(
      imgRect.left + _normRect.left * imgRect.width,
      imgRect.top + _normRect.top * imgRect.height,
      _normRect.width * imgRect.width,
      _normRect.height * imgRect.height,
    );
    const hitRadius = 26.0;
    final corners = <String, Offset>{
      'tl': cropPx.topLeft,
      'tr': cropPx.topRight,
      'bl': cropPx.bottomLeft,
      'br': cropPx.bottomRight,
    };
    String? picked;
    double bestDist = hitRadius;
    corners.forEach((key, pos) {
      final d = (local - pos).distance;
      if (d <= bestDist) {
        bestDist = d;
        picked = key;
      }
    });
    if (picked == null && cropPx.inflate(10).contains(local)) {
      picked = 'move';
    }
    _activeHandle = picked;
  }

  void _onPanUpdate(DragUpdateDetails details, Rect imgRect) {
    final handle = _activeHandle;
    final image = _decoded;
    if (handle == null || image == null || imgRect.width <= 0 || imgRect.height <= 0) {
      return;
    }
    final dx = details.delta.dx / imgRect.width;
    final dy = details.delta.dy / imgRect.height;
    const minSize = 0.14;

    if (handle == 'move') {
      final newLeft = (_normRect.left + dx).clamp(0.0, 1.0 - _normRect.width);
      final newTop = (_normRect.top + dy).clamp(0.0, 1.0 - _normRect.height);
      setState(() {
        _normRect = Rect.fromLTWH(newLeft, newTop, _normRect.width, _normRect.height);
      });
      return;
    }

    double left = _normRect.left;
    double top = _normRect.top;
    double right = _normRect.right;
    double bottom = _normRect.bottom;

    switch (handle) {
      case 'tl':
        left = (left + dx).clamp(0.0, right - minSize);
        top = (top + dy).clamp(0.0, bottom - minSize);
      case 'tr':
        right = (right + dx).clamp(left + minSize, 1.0);
        top = (top + dy).clamp(0.0, bottom - minSize);
      case 'bl':
        left = (left + dx).clamp(0.0, right - minSize);
        bottom = (bottom + dy).clamp(top + minSize, 1.0);
      case 'br':
        right = (right + dx).clamp(left + minSize, 1.0);
        bottom = (bottom + dy).clamp(top + minSize, 1.0);
    }

    final targetRatio = _preset.ratio;
    if (targetRatio != null) {
      final imgRatio = image.width / image.height;
      final normAspect = targetRatio / imgRatio;
      double w = right - left;
      double h = bottom - top;
      if (dx.abs() >= dy.abs()) {
        h = w / normAspect;
      } else {
        w = h * normAspect;
      }
      w = math.max(minSize, w);
      h = math.max(minSize, h);

      switch (handle) {
        case 'tl':
          if (right - w < 0) {
            w = right;
            h = w / normAspect;
          }
          if (bottom - h < 0) {
            h = bottom;
            w = h * normAspect;
          }
          left = right - w;
          top = bottom - h;
        case 'tr':
          if (left + w > 1.0) {
            w = 1.0 - left;
            h = w / normAspect;
          }
          if (bottom - h < 0) {
            h = bottom;
            w = h * normAspect;
          }
          right = left + w;
          top = bottom - h;
        case 'bl':
          if (right - w < 0) {
            w = right;
            h = w / normAspect;
          }
          if (top + h > 1.0) {
            h = 1.0 - top;
            w = h * normAspect;
          }
          left = right - w;
          bottom = top + h;
        case 'br':
          if (left + w > 1.0) {
            w = 1.0 - left;
            h = w / normAspect;
          }
          if (top + h > 1.0) {
            h = 1.0 - top;
            w = h * normAspect;
          }
          right = left + w;
          bottom = top + h;
      }
    }

    setState(() {
      _normRect = Rect.fromLTRB(
        left.clamp(0.0, 1.0 - minSize),
        top.clamp(0.0, 1.0 - minSize),
        right.clamp(minSize, 1.0),
        bottom.clamp(minSize, 1.0),
      );
    });
  }

  Future<void> _confirmCrop() async {
    final image = _decoded;
    if (image == null || _saving) return;
    setState(() => _saving = true);
    try {
      final px = (_normRect.left * image.width).round().clamp(0, image.width - 1);
      final py = (_normRect.top * image.height).round().clamp(0, image.height - 1);
      final pw = (_normRect.width * image.width).round().clamp(1, image.width - px);
      final ph = (_normRect.height * image.height).round().clamp(1, image.height - py);

      final cropped = img.copyCrop(image, x: px, y: py, width: pw, height: ph);
      final jpgBytes = img.encodeJpg(cropped, quality: 92);
      final tempDir = await getTemporaryDirectory();
      final outPath =
          '${tempDir.path}/cropped_item_${DateTime.now().microsecondsSinceEpoch}.jpg';
      await File(outPath).writeAsBytes(jpgBytes, flush: true);
      if (!mounted) return;
      Navigator.pop(context, outPath);
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = mounted ? context.tr('تعذّر حفظ الصورة المقتصّة', 'Failed to save cropped image') : 'تعذّر حفظ الصورة المقتصّة';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 20),
      backgroundColor: AppColors.surfaceOf(context),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 460, maxHeight: 620),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 14, 14),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(Icons.crop_rounded,
                      size: 20, color: AppColors.primaryOf(context)),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      widget.title,
                      style: Theme.of(context).textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.w800,
                          ),
                    ),
                  ),
                  IconButton(
                    tooltip: context.tr('إلغاء', 'Cancel'),
                    onPressed: _saving ? null : () => Navigator.pop(context),
                    icon: const Icon(Icons.close_rounded, size: 20),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Flexible(
                child: Container(
                  height: 330,
                  decoration: BoxDecoration(
                    color: dark ? const Color(0xFF0B1220) : const Color(0xFF0F172A),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: _loading
                      ? const Center(child: CircularProgressIndicator())
                      : _error != null
                          ? Center(
                              child: Text(
                                _error!,
                                style: const TextStyle(color: Colors.white),
                              ),
                            )
                          : LayoutBuilder(
                              builder: (ctx, constraints) {
                                final viewport = constraints.biggest;
                                final image = _decoded!;
                                final imgRect = _computeImageDisplayRect(
                                  viewport,
                                  image.width.toDouble(),
                                  image.height.toDouble(),
                                );
                                final cropPx = Rect.fromLTWH(
                                  imgRect.left + _normRect.left * imgRect.width,
                                  imgRect.top + _normRect.top * imgRect.height,
                                  _normRect.width * imgRect.width,
                                  _normRect.height * imgRect.height,
                                );
                                return GestureDetector(
                                  behavior: HitTestBehavior.opaque,
                                  onPanStart: (d) => _onPanStart(d, imgRect),
                                  onPanUpdate: (d) => _onPanUpdate(d, imgRect),
                                  onPanEnd: (_) => _activeHandle = null,
                                  child: Stack(
                                    fit: StackFit.expand,
                                    children: [
                                      if (_previewBytes != null)
                                        Image.memory(
                                          _previewBytes!,
                                          fit: BoxFit.contain,
                                        ),
                                      CustomPaint(
                                        painter: _CropOverlayPainter(
                                          cropRect: cropPx,
                                          accent: AppColors.primaryOf(context),
                                        ),
                                      ),
                                    ],
                                  ),
                                );
                              },
                            ),
                ),
              ),
              const SizedBox(height: 10),
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    Text(
                      context.tr('النسبة:', 'Ratio:'),
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: AppColors.text2Of(context),
                      ),
                    ),
                    const SizedBox(width: 8),
                    for (final preset in _CropAspectPreset.values) ...[
                      ChoiceChip(
                        label: Text(context.tr(preset.label), style: const TextStyle(fontSize: 12)),
                        selected: _preset == preset,
                        showCheckmark: false,
                        visualDensity: VisualDensity.compact,
                        onSelected: _loading || _error != null
                            ? null
                            : (_) => _applyPreset(preset),
                      ),
                      const SizedBox(width: 6),
                    ],
                  ],
                ),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      onPressed: _saving ? null : () => Navigator.pop(context),
                      child: Text(context.tr('إلغاء', 'Cancel')),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    flex: 2,
                    child: FilledButton.icon(
                      onPressed: _loading || _saving || _error != null
                          ? null
                          : _confirmCrop,
                      icon: _saving
                          ? const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: Colors.white,
                              ),
                            )
                          : const Icon(Icons.check_rounded, size: 18),
                      label: Text(context.tr('اعتماد الصورة', 'Apply Image')),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _CropOverlayPainter extends CustomPainter {
  const _CropOverlayPainter({
    required this.cropRect,
    required this.accent,
  });

  final Rect cropRect;
  final Color accent;

  @override
  void paint(Canvas canvas, Size size) {
    final full = Offset.zero & size;
    final path = Path()
      ..addRect(full)
      ..addRect(cropRect)
      ..fillType = PathFillType.evenOdd;
    canvas.drawPath(
      path,
      Paint()..color = Colors.black.withValues(alpha: 0.54),
    );

    // إطار الاقتصاص
    canvas.drawRect(
      cropRect,
      Paint()
        ..color = Colors.white
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.6,
    );

    // خطوط الشبكة الثلاثية الخفيفة
    final gridPaint = Paint()
      ..color = Colors.white.withValues(alpha: 0.35)
      ..strokeWidth = 0.8;
    final thirdW = cropRect.width / 3;
    final thirdH = cropRect.height / 3;
    for (var i = 1; i <= 2; i++) {
      canvas.drawLine(
        Offset(cropRect.left + thirdW * i, cropRect.top),
        Offset(cropRect.left + thirdW * i, cropRect.bottom),
        gridPaint,
      );
      canvas.drawLine(
        Offset(cropRect.left, cropRect.top + thirdH * i),
        Offset(cropRect.right, cropRect.top + thirdH * i),
        gridPaint,
      );
    }

    // مقابض الزوايا الأربعة
    final handlePaint = Paint()
      ..color = accent
      ..strokeWidth = 3.2
      ..strokeCap = StrokeCap.round;
    const len = 16.0;
    // أعلى يسار
    canvas.drawLine(cropRect.topLeft, cropRect.topLeft + const Offset(len, 0), handlePaint);
    canvas.drawLine(cropRect.topLeft, cropRect.topLeft + const Offset(0, len), handlePaint);
    // أعلى يمين
    canvas.drawLine(cropRect.topRight, cropRect.topRight + const Offset(-len, 0), handlePaint);
    canvas.drawLine(cropRect.topRight, cropRect.topRight + const Offset(0, len), handlePaint);
    // أسفل يسار
    canvas.drawLine(cropRect.bottomLeft, cropRect.bottomLeft + const Offset(len, 0), handlePaint);
    canvas.drawLine(cropRect.bottomLeft, cropRect.bottomLeft + const Offset(0, -len), handlePaint);
    // أسفل يمين
    canvas.drawLine(cropRect.bottomRight, cropRect.bottomRight + const Offset(-len, 0), handlePaint);
    canvas.drawLine(cropRect.bottomRight, cropRect.bottomRight + const Offset(0, -len), handlePaint);
  }

  @override
  bool shouldRepaint(covariant _CropOverlayPainter oldDelegate) =>
      oldDelegate.cropRect != cropRect || oldDelegate.accent != accent;
}
