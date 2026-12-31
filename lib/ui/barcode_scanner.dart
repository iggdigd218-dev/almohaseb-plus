// شاشة مسح الباركود بالكاميرا (تولّي إضافة صنف/بيع) — محروسة بمنصة لعدم كسر ويندوز.

import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import '../core/keep_alive_service.dart';
import '../core/platform_info.dart';
import '../core/sfx.dart';
import '../core/l10n.dart';

Future<String?> scanBarcode(BuildContext context) async {
  // إغلاق لوحة المفاتيح قبل فتح الكاميرا لتفادي تجمّد/تعارض التركيز على الجوال.
  FocusManager.instance.primaryFocus?.unfocus();

  // الكاميرا غير متاحة على سطح المكتب.
  if (!PlatformInfo.isMobile) {
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(content: Text(context.tr('مسح الباركود متاح على الهاتف فقط', 'Barcode scanning is available on mobile only'))),
    );
    return null;
  }

  final hasPerm = await NexKeepAlive.hasPermission(NexKeepAlive.permCamera);
  if (!hasPerm) {
    final granted =
        await NexKeepAlive.requestPermission(NexKeepAlive.permCamera);
    if (!context.mounted) return null;
    if (!granted) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(
          content: Text(
            context.tr('يلزم منح صلاحية الكاميرا من إعدادات الهاتف لمسح الباركود.', 'Camera permission is required from phone settings to scan barcodes.'),
          ),
          duration: const Duration(seconds: 4),
        ),
      );
      return null;
    }
  }
  if (!context.mounted) return null;

  return Navigator.of(context, rootNavigator: true).push<String>(
    MaterialPageRoute<String>(builder: (_) => const _BarcodeScanner()),
  );
}

class _BarcodeScanner extends StatefulWidget {
  const _BarcodeScanner();

  @override
  State<_BarcodeScanner> createState() => _BarcodeScannerState();
}

class _BarcodeScannerState extends State<_BarcodeScanner> {
  final MobileScannerController _controller = MobileScannerController(
    detectionSpeed: DetectionSpeed.noDuplicates,
  );
  bool _handled = false;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _onDetect(BarcodeCapture cap) {
    if (_handled) return;
    final raw = cap.barcodes.isNotEmpty ? cap.barcodes.first.rawValue : null;
    final code = raw?.trim() ?? '';
    if (code.isEmpty) return;
    _handled = true;
    Sfx.scan(); // "نق" سريع عند التقاط الباركود.
    Navigator.of(context).pop(code);
  }

  @override
  Widget build(BuildContext context) {
    return Directionality(
      textDirection: context.l10n.textDirection,
      child: Scaffold(
        backgroundColor: Colors.black,
        appBar: AppBar(
          backgroundColor: const Color(0xFF0F4C81),
          foregroundColor: Colors.white,
          elevation: 0,
          title: Row(
            children: [
              const Icon(Icons.qr_code_scanner, size: 19, color: Colors.white),
              const SizedBox(width: 8),
              Text(
                context.tr('مسح الباركود', 'Scan Barcode'),
                style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700),
              ),
            ],
          ),
          actions: [
            IconButton(
              tooltip: context.tr('تبديل الكاميرا', 'Switch Camera'),
              icon: const Icon(Icons.cameraswitch_outlined),
              onPressed: () => _controller.switchCamera(),
            ),
            IconButton(
              tooltip: context.tr('الفلاش', 'Flashlight'),
              icon: const Icon(Icons.flash_on),
              onPressed: () => _controller.toggleTorch(),
            ),
          ],
        ),
        body: Stack(
          alignment: Alignment.center,
          children: [
            MobileScanner(
              controller: _controller,
              onDetect: _onDetect,
              errorBuilder: (ctx, error, _) {
                final denied =
                    error.errorCode == MobileScannerErrorCode.permissionDenied;
                return Container(
                  color: const Color(0xFF0F1E2E),
                  padding: const EdgeInsets.all(24),
                  alignment: Alignment.center,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(
                        Icons.no_photography_outlined,
                        size: 48,
                        color: Color(0xFFFDE68A),
                      ),
                      const SizedBox(height: 12),
                      Text(
                        denied
                            ? context.tr('صلاحية الكاميرا مرفوضة. فعّلها من إعدادات الهاتف ثم أعد المحاولة.', 'Camera permission denied. Enable it in device settings and retry.')
                            : context.tr('تعذّر تشغيل الكاميرا (${error.errorCode.name}). تأكد أن الكاميرا غير مستخدمة من تطبيق آخر.', 'Failed to start camera (${error.errorCode.name}). Ensure it is not used by another app.'),
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 13.5,
                          height: 1.5,
                        ),
                      ),
                      const SizedBox(height: 18),
                      FilledButton.icon(
                        style: FilledButton.styleFrom(
                          backgroundColor: const Color(0xFF0F4C81),
                          foregroundColor: Colors.white,
                        ),
                        onPressed: () => Navigator.of(ctx).pop(),
                        icon: const Icon(Icons.close, size: 16),
                        label: Text(context.tr('إغلاق', 'Close')),
                      ),
                    ],
                  ),
                );
              },
            ),
            IgnorePointer(
              child: Container(
                width: 260,
                height: 170,
                decoration: BoxDecoration(
                  border: Border.all(color: Colors.white70, width: 2.5),
                  borderRadius: BorderRadius.circular(10),
                ),
              ),
            ),
            Positioned(
              bottom: 42,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.6),
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Text(
                  context.tr('وجّه الكاميرا نحو الباركود', 'Point the camera at the barcode'),
                  style: const TextStyle(color: Colors.white, fontSize: 12.5),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
