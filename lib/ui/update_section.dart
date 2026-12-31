// قسم التحديثات في الإعدادات + الفحص التلقائي عند بدء التشغيل.
// يوفّر الخيارين معاً للمستخدم على كافة المنصات (أندرويد وويندوز):
// 1) التنزيل والتثبيت المباشر داخل التطبيق (مع شريط تقدم وسرعة واستئناف).
// 2) التنزيل المباشر الفوري عبر المتصفح (يبدأ تحميل ملف الـ APK/EXE فوراً دون الدخول لصفحة المستودع).
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:share_plus/share_plus.dart';

import '../core/app_version.dart';
import '../core/diagnostic_logger.dart';
import '../core/platform_info.dart';
import '../core/sfx.dart';
import '../core/theme.dart';
import '../data/update_installer.dart';
import '../data/update_service.dart';
import 'widgets.dart';
import '../core/l10n.dart';

/// خدمة التحديث (قابلة للاستبدال في الاختبارات).
final updateServiceProvider = Provider<UpdateService>((ref) => UpdateService());

/// فحص التحديث عند الطلب.
final updateCheckProvider = FutureProvider.autoDispose<UpdateInfo>((ref) async {
  final service = ref.read(updateServiceProvider);
  return service.check().timeout(
        const Duration(seconds: 10),
        onTimeout: () => UpdateInfo(
          status: UpdateStatus.unknown,
          current: AppSemVer.current,
          error: 'انتهت مهلة الاتصال بخادم التحديثات.',
        ),
      );
});

/// مثبّت التحديثات داخل التطبيق (قابل للاستبدال في الاختبارات).
final updateInstallerProvider =
    Provider<UpdateInstaller>((ref) => UpdateInstaller());

/// يحسم رابط ملف الحزمة الثنائي المباشر (.apk أو .exe) دون الرجوع أبداً إلى صفحة المستودع.
String _directBinaryUrlOf(UpdateInfo info) {
  if (PlatformInfo.isWindows) {
    return UpdateInstaller.kShortWindowsUrl;
  }
  final dl = info.downloadUrl?.trim() ?? '';
  if (dl.isNotEmpty &&
      !dl.contains('/releases/tag/') &&
      !dl.endsWith('/releases/latest')) {
    return dl;
  }
  final fb = info.fallbackDownloadUrl?.trim() ?? '';
  if (fb.isNotEmpty &&
      !fb.contains('/releases/tag/') &&
      !fb.endsWith('/releases/latest')) {
    return fb;
  }
  final abi = androidAbiKey();
  return UpdateInstaller.shortDirectUrlFor(abi: abi);
}

/// يفتح الرابط المباشر لملف التحديث (.apk / .exe) في المتصفح ليبدأ التحميل فوراً
/// دون إدخال المستخدم إلى صفحة المستودع أو تطبيق GitHub.
Future<bool> openUpdateLink(UpdateInfo info) async {
  final primary = _directBinaryUrlOf(info);
  return UpdateInstaller.launchDirectBrowserDownload(
    primary,
    fallbackUrl: info.fallbackDownloadUrl,
  );
}

/// يبدأ التحديث داخل التطبيق بنقرة واحدة: تنزيل مباشر داخل التطبيق مع شريط تقدم
/// ثم فتح شاشة تثبيت النظام (أندرويد) أو تشغيل مُثبّت ويندوز.
Future<void> startOneClickUpdate(
  BuildContext context,
  WidgetRef ref,
  UpdateInfo info,
) async {
  final url = _directBinaryUrlOf(info);
  final oneClick = PlatformInfo.supportsSelfUpdate;
  if (!oneClick) {
    final ok = await openUpdateLink(info);
    if (!ok && context.mounted) {
      showSnack(context, 'تعذّر بدء تنزيل التحديث المباشر');
    }
    return;
  }
  final installer = ref.read(updateInstallerProvider);
  if (!context.mounted) return;
  await showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _OneClickUpdateDialog(
      installer: installer,
      url: url,
      fallbackUrl: info.fallbackDownloadUrl,
      sha256: info.sha256,
    ),
  );
}

/// حوار التنزيل التلقائي داخل التطبيق: شريط تقدم وسرعة حية + خيار التنزيل عبر المتصفح في أي لحظة.
class _OneClickUpdateDialog extends StatefulWidget {
  final UpdateInstaller installer;
  final String url;
  final String? fallbackUrl;
  final String? sha256;
  const _OneClickUpdateDialog({
    required this.installer,
    required this.url,
    this.fallbackUrl,
    this.sha256,
  });

  @override
  State<_OneClickUpdateDialog> createState() => _OneClickUpdateDialogState();
}

class _OneClickUpdateDialogState extends State<_OneClickUpdateDialog> {
  InstallProgress _state = const InstallProgress(InstallPhase.idle);
  StreamSubscription<InstallProgress>? _sub;

  @override
  void initState() {
    super.initState();
    _start();
  }

  void _start() {
    _sub?.cancel();
    setState(
      () => _state = InstallProgress(
        InstallPhase.downloading,
        progress: 0.0,
        bytes: 0,
        sourceName: UpdateInstaller.sourceLabelFor(widget.url),
        statusMessage: 'جاري تهيئة الاتصال وتجهيز الرابط السريع...',
      ),
    );
    _sub = widget.installer
        .downloadAndInstall(
          widget.url,
          expectedSha256: widget.sha256,
          fallbackUrl: widget.fallbackUrl,
        )
        .listen(
      (p) {
        if (!mounted) return;
        setState(() => _state = p);
        if (p.phase == InstallPhase.done) {
          Sfx.success();
          Future.delayed(const Duration(milliseconds: 600), () {
            if (mounted) Navigator.of(context).pop();
          });
        } else if (p.phase == InstallPhase.failed) {
          Sfx.error();
        }
      },
      onError: (Object e, StackTrace _) {
        if (!mounted) return;
        Sfx.error();
        setState(
          () => _state = InstallProgress(
            InstallPhase.failed,
            error: 'تعذّر تنزيل التحديث: $e',
          ),
        );
      },
      onDone: () {
        if (!mounted) return;
        final phase = _state.phase;
        if (phase != InstallPhase.done && phase != InstallPhase.failed) {
          Sfx.error();
          setState(
            () => _state = const InstallProgress(
              InstallPhase.failed,
              error: 'انتهت عملية التحديث دون نتيجة. أعد المحاولة.',
            ),
          );
        }
      },
    );
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isZeroByteHandshake = _state.phase == InstallPhase.downloading &&
        _state.bytes == 0 &&
        (_state.progress == null || _state.progress == 0);

    final isEn = context.l10n.isEn;
    final (title, subtitle) = switch (_state.phase) {
      InstallPhase.awaitingPermission => (
          context.tr('إذن مطلوب لمرة واحدة', 'One-time Permission Required'),
          context.tr(
            'فعّل «السماح من هذا المصدر» في الشاشة التي فُتحت، ثم عد إلى التطبيق وسيتابع التحديث تلقائياً.',
            'Enable «Allow from this source» in the opened screen, then return to the app to continue.',
          ),
        ),
      InstallPhase.downloading => (
          context.tr('جارٍ تنزيل التحديث…', 'Downloading update…'),
          isZeroByteHandshake
              ? (_state.statusMessage ??
                  context.tr('جاري تهيئة الاتصال وتجهيز الرابط السريع...', 'Preparing connection and fast download link...'))
              : PlatformInfo.isWindows
                  ? (_state.progress != null
                      ? (isEn ? '${(_state.progress! * 100).round()}% — Keep app open until download completes' : '${(_state.progress! * 100).round()}٪ — أبقِ التطبيق مفتوحاً حتى يكتمل التنزيل')
                      : context.tr('أبقِ التطبيق مفتوحاً حتى يكتمل التنزيل', 'Keep the app open until download completes'))
                  : (_state.progress != null
                      ? (isEn ? '${(_state.progress! * 100).round()}% — Download continues in background' : '${(_state.progress! * 100).round()}٪ — التنزيل يستمر في الخلفية حتى لو خرجت من التطبيق')
                      : context.tr('التنزيل يستمر في الخلفية حتى لو خرجت من التطبيق', 'Download continues in the background even if you leave the app')),
        ),
      InstallPhase.launchingInstaller || InstallPhase.done => (
          context.tr('اكتمل التنزيل ✅', 'Download complete ✅'),
          PlatformInfo.isWindows
              ? context.tr('سيُفتح معالج التثبيت الآن — اتبع خطواته وسيُغلق التطبيق تلقائياً لإتمام التحديث. بياناتك محفوظة.', 'Installer will open now — follow the steps and the app will close automatically. Your data is safe.')
              : context.tr('اضغط «تثبيت» في شاشة النظام لإتمام التحديث. بياناتك محفوظة.', 'Tap «Install» on the system prompt to complete the update. Your data is safe.'),
        ),
      InstallPhase.failed => (context.tr('تعذّر التحديث', 'Update Failed'), _state.error ?? ''),
      InstallPhase.idle => (context.tr('لحظة…', 'One moment…'), ''),
    };
    final failed = _state.phase == InstallPhase.failed;
    final downloading = _state.phase == InstallPhase.downloading;
    final speedText = _state.formattedSpeed;
    final sourceText = _state.sourceName;

    return PopScope(
      canPop: failed || downloading,
      child: AlertDialog(
        icon: failed
            ? Icon(Icons.error_outline, color: AppColors.dangerOf(context))
            : const Icon(Icons.system_update_alt),
        title: Text(title),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(subtitle, style: const TextStyle(height: 1.6)),
            if (_state.phase == InstallPhase.downloading) ...[
              const SizedBox(height: 14),
              LinearProgressIndicator(
                value: isZeroByteHandshake ? null : _state.progress,
              ),
              if (sourceText != null || speedText != null) ...[
                const SizedBox(height: 8),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    if (sourceText != null)
                      Flexible(
                        child: Text(
                          context.l10n.isEn ? 'Source: $sourceText' : 'المصدر: $sourceText',
                          style: TextStyle(
                            fontSize: 11.5,
                            color: AppColors.text3Of(context),
                            fontWeight: FontWeight.w600,
                          ),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    if (speedText != null)
                      Directionality(
                        textDirection: TextDirection.ltr,
                        child: Text(
                          speedText,
                          style: TextStyle(
                            fontSize: 11.5,
                            color: AppColors.primaryOf(context),
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                      ),
                  ],
                ),
              ],
            ],
          ],
        ),
        actions: [
          if (downloading && !PlatformInfo.isWindows)
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: Text(context.tr('متابعة في الخلفية', 'Continue in Background')),
            ),
          if (downloading)
            OutlinedButton.icon(
              onPressed: () async {
                await UpdateInstaller.launchDirectBrowserDownload(
                  widget.url,
                  fallbackUrl: widget.fallbackUrl,
                );
                if (context.mounted) Navigator.of(context).pop();
              },
              icon: const Icon(Icons.open_in_browser, size: 16),
              label: Text(context.tr('التنزيل عبر المتصفح فوراً', 'Download in Browser Now')),
            ),
          if (failed) ...[
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: Text(context.tr('إغلاق', 'Close')),
            ),
            OutlinedButton.icon(
              onPressed: () async {
                await UpdateInstaller.launchDirectBrowserDownload(
                  widget.url,
                  fallbackUrl: widget.fallbackUrl,
                );
                if (context.mounted) Navigator.of(context).pop();
              },
              icon: const Icon(Icons.open_in_browser),
              label: Text(context.tr('التنزيل عبر المتصفح', 'Download via Browser')),
            ),
            FilledButton.icon(
              onPressed: _start,
              icon: const Icon(Icons.refresh),
              label: Text(context.tr('إعادة المحاولة', 'Retry')),
            ),
          ],
        ],
      ),
    );
  }
}

/// قسم "التحديثات" داخل شاشة الإعدادات أو نافذة التحديث المنبثقة.
class UpdateSection extends ConsumerStatefulWidget {
  const UpdateSection({super.key});

  @override
  ConsumerState<UpdateSection> createState() => _UpdateSectionState();
}

class _UpdateSectionState extends ConsumerState<UpdateSection> {
  bool _manualChecking = false;

  Future<void> _copyShortLink(
    BuildContext context,
    String url,
    String label,
  ) async {
    await Clipboard.setData(ClipboardData(text: url));
    if (context.mounted) {
      showSnack(context, context.l10n.isEn ? 'Copied $label' : 'تم نسخ $label');
    }
  }

  Future<void> _shareShortLink(
    BuildContext context,
    String text,
    String fallbackUrl,
  ) async {
    if (PlatformInfo.isWindows) {
      await Clipboard.setData(ClipboardData(text: text));
      if (context.mounted) {
        showSnack(context, context.tr('تم نسخ روابط التطبيق للمشاركة', 'App links copied for sharing'));
      }
      return;
    }
    try {
      final res = await Share.share(text);
      if (res.status == ShareResultStatus.unavailable) {
        await Clipboard.setData(ClipboardData(text: fallbackUrl));
        if (context.mounted) {
          showSnack(context, context.tr('تم نسخ الرابط المباشر إلى الحافظة', 'Direct link copied to clipboard'));
        }
      }
    } catch (e) {
      DiagnosticLogger.instance.recordError('update_section.share', e);
      await Clipboard.setData(ClipboardData(text: fallbackUrl));
      if (context.mounted) {
        showSnack(context, context.tr('تم نسخ الرابط المباشر إلى الحافظة', 'Direct link copied to clipboard'));
      }
    }
  }

  Future<void> _downloadWindows(BuildContext context, UpdateInfo? info) async {
    if (context.mounted) {
      showSnack(context, context.tr('جارٍ فتح رابط تنزيل نسخة الويندوز…', 'Opening Windows download link…'));
    }
    final fallback = (PlatformInfo.isWindows &&
            info?.downloadUrl != null &&
            info!.downloadUrl!.trim().isNotEmpty)
        ? info.downloadUrl!.trim()
        : UpdateInstaller.kGithubWindowsUrl;
    final ok = await UpdateInstaller.launchDirectBrowserDownload(
      UpdateInstaller.kShortWindowsUrl,
      fallbackUrl: fallback,
    );
    if (!ok && context.mounted) {
      showSnack(
        context,
        context.tr('تعذّر فتح المتصفح — يمكنك نسخ رابط الويندوز من القائمة ومشاركته.', 'Failed to open browser — copy the Windows link from the menu to share.'),
        error: true,
      );
    }
  }

  Future<void> _recheckNow() async {
    if (_manualChecking) return;
    setState(() => _manualChecking = true);
    try {
      ref.invalidate(updateCheckProvider);
      await ref.read(updateCheckProvider.future);
    } catch (e) {
      DiagnosticLogger.instance.recordError('update_section.check', e);
    } finally {
      if (mounted) {
        setState(() => _manualChecking = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final async = ref.watch(updateCheckProvider);
    final info = async.valueOrNull;
    final showSpinner =
        _manualChecking || (async.isLoading && !async.hasValue && !async.hasError);
    const androidShortUrl = UpdateInstaller.kShortAndroidArm64Url;
    const windowsShortUrl = UpdateInstaller.kShortWindowsUrl;

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                const Expanded(child: SectionTitle('التحديثات')),
                PopupMenuButton<String>(
                  tooltip: context.tr('روابط التحميل والمشاركة', 'Download & Share Links'),
                  icon: Icon(
                    Icons.more_vert_rounded,
                    color: AppColors.text2Of(context),
                  ),
                  onSelected: (value) async {
                    switch (value) {
                      case 'download_windows':
                        await _downloadWindows(context, info);
                        break;
                      case 'copy_android':
                        await _copyShortLink(
                          context,
                          androidShortUrl,
                          context.tr('رابط نسخة الأندرويد', 'Android link'),
                        );
                        break;
                      case 'copy_windows':
                        await _copyShortLink(
                          context,
                          windowsShortUrl,
                          context.tr('رابط نسخة الويندوز', 'Windows link'),
                        );
                        break;
                      case 'share_all':
                        await _shareShortLink(
                          context,
                          context.l10n.isEn
                              ? 'Download Almohaseb app (short direct link):\n📱 Android:\n$androidShortUrl\n\n🖥️ Windows PC:\n$windowsShortUrl'
                              : 'تحميل تطبيق المحاسب (رابط مباشر قصير):\n📱 للأندرويد:\n$androidShortUrl\n\n🖥️ للكمبيوتر (ويندوز):\n$windowsShortUrl',
                          androidShortUrl,
                        );
                        break;
                    }
                  },
                  itemBuilder: (ctx) => [
                    PopupMenuItem(
                      value: 'download_windows',
                      child: Row(
                        children: [
                          const Icon(Icons.desktop_windows_outlined, size: 19),
                          const SizedBox(width: 10),
                          Text(ctx.tr('تنزيل نسخة الويندوز (.exe)', 'Download Windows (.exe)')),
                        ],
                      ),
                    ),
                    PopupMenuItem(
                      value: 'copy_android',
                      child: Row(
                        children: [
                          const Icon(Icons.phone_android_rounded, size: 19),
                          const SizedBox(width: 10),
                          Text(ctx.tr('نسخ رابط الأندرويد', 'Copy Android Link')),
                        ],
                      ),
                    ),
                    PopupMenuItem(
                      value: 'copy_windows',
                      child: Row(
                        children: [
                          const Icon(Icons.copy_rounded, size: 19),
                          const SizedBox(width: 10),
                          Text(ctx.tr('نسخ رابط الويندوز', 'Copy Windows Link')),
                        ],
                      ),
                    ),
                    const PopupMenuDivider(),
                    PopupMenuItem(
                      value: 'share_all',
                      child: Row(
                        children: [
                          const Icon(Icons.share_outlined, size: 19),
                          const SizedBox(width: 10),
                          Text(ctx.tr('مشاركة روابط التطبيق', 'Share App Links')),
                        ],
                      ),
                    ),
                  ],
                ),
              ],
            ),
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.info_outline),
              title: Text(context.tr('الإصدار الحالي', 'Current Version')),
              subtitle: Text(AppSemVer.current.toString()),
            ),
            const Divider(height: 1),
            if (showSpinner)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 14),
                child: Center(
                  child: SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2.2),
                  ),
                ),
              )
            else if (async.hasError)
              _StatusRow(
                icon: Icons.wifi_off_outlined,
                color: AppColors.text3Of(context),
                title: context.tr('تعذّر التحقق من التحديثات', 'Failed to Check Updates'),
                subtitle: context.tr('تحقّق من الاتصال ثم أعد المحاولة.', 'Check your connection and retry.'),
              )
            else if (info != null)
              _UpdateBody(info: info)
            else
              _StatusRow(
                icon: Icons.info_outline,
                color: AppColors.text3Of(context),
                title: context.tr('لم يتم التحقق بعد', 'Not checked yet'),
                subtitle: context.tr('اضغط «التحقق الآن» لفحص التحديثات.', 'Tap «Check Now» to check for updates.'),
              ),
            const SizedBox(height: 8),
            OutlinedButton.icon(
              onPressed: _manualChecking ? null : _recheckNow,
              icon: const Icon(Icons.refresh),
              label: Text(_manualChecking ? context.tr('جارٍ التحقق…', 'Checking…') : context.tr('التحقق الآن', 'Check Now')),
            ),
          ],
        ),
      ),
    );
  }
}

class _UpdateBody extends ConsumerWidget {
  final UpdateInfo info;
  const _UpdateBody({required this.info});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final (icon, color) = switch (info.status) {
      UpdateStatus.upToDate => (
          Icons.verified_outlined,
          AppColors.greenOf(context)
        ),
      UpdateStatus.available => (
          Icons.system_update_alt,
          AppColors.primaryOf(context)
        ),
      UpdateStatus.required_ => (
          Icons.priority_high_rounded,
          AppColors.dangerOf(context)
        ),
      UpdateStatus.unknown => (
          Icons.wifi_off_outlined,
          AppColors.text3Of(context)
        ),
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _StatusRow(
          icon: icon,
          color: color,
          title: context.l10n.text(info.headline),
          subtitle: switch (info.status) {
            UpdateStatus.upToDate => context.tr('لا توجد إصدارات أحدث.', 'No newer versions available.'),
            UpdateStatus.available => context.l10n.isEn ? 'Available version: ${info.latest}' : 'الإصدار المتاح: ${info.latest}',
            UpdateStatus.required_ => context.l10n.isEn
                ? 'Version ${info.latest} is mandatory. Minimum supported is ${info.minSupported}.'
                : 'الإصدار ${info.latest} إلزامي. الحد الأدنى المدعوم ${info.minSupported}.',
            UpdateStatus.unknown => info.error ?? context.tr('سبب غير معروف.', 'Unknown reason.'),
          },
        ),
        if (info.hasUpdate) ...[
          const SizedBox(height: 10),
          FilledButton.icon(
            onPressed: () => startOneClickUpdate(context, ref, info),
            icon: const Icon(Icons.download_outlined),
            label: Text(context.tr('التنزيل والتثبيت داخل التطبيق', 'Download & Install In-App')),
          ),
          const SizedBox(height: 8),
          OutlinedButton.icon(
            onPressed: () async {
              final ok = await openUpdateLink(info);
              if (!ok && context.mounted) {
                showSnack(context, context.tr('تعذّر بدء التنزيل المباشر عبر المتصفح', 'Failed to start browser download'));
              }
            },
            icon: const Icon(Icons.open_in_browser),
            label: Text(context.tr('التنزيل المباشر عبر المتصفح', 'Direct Browser Download')),
          ),
        ],
      ],
    );
  }
}

class _StatusRow extends StatelessWidget {
  final IconData icon;
  final Color color;
  final String title;
  final String subtitle;
  const _StatusRow({
    required this.icon,
    required this.color,
    required this.title,
    required this.subtitle,
  });

  @override
  Widget build(BuildContext context) => ListTile(
        contentPadding: EdgeInsets.zero,
        leading: Icon(icon, color: color),
        title: Text(
          title,
          style: TextStyle(fontWeight: FontWeight.w600, color: color),
        ),
        subtitle: Text(subtitle),
      );
}

/// حوار التحديث الذي يظهر تلقائيًا. الإلزامي لا يمكن إغلاقه.
/// يعرض الخيارين معاً: «تحديث داخل التطبيق» و«التنزيل المباشر عبر المتصفح».
Future<void> showUpdateDialog(
  BuildContext context,
  WidgetRef ref,
  UpdateInfo info,
) {
  return showDialog<void>(
    context: context,
    barrierDismissible: !info.isMandatory,
    builder: (ctx) => PopScope(
      canPop: !info.isMandatory,
      child: AlertDialog(
        icon: Icon(
          info.isMandatory
              ? Icons.priority_high_rounded
              : Icons.system_update_alt,
          color: info.isMandatory
              ? AppColors.dangerOf(ctx)
              : AppColors.primaryOf(ctx),
        ),
        title: Text(ctx.l10n.text(info.headline)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(ctx.l10n.isEn ? 'Current version: ${info.current}' : 'الإصدار الحالي: ${info.current}'),
            Text(ctx.l10n.isEn ? 'New version: ${info.latest}' : 'الإصدار الجديد: ${info.latest}'),
            if (info.isMandatory) ...[
              const SizedBox(height: 8),
              Text(
                ctx.tr('هذا التحديث إلزامي لمواصلة استخدام التطبيق بأمان.', 'This update is mandatory to keep using the app safely.'),
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
            ],
          ],
        ),
        actions: [
          if (!info.isMandatory)
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(ctx.tr('لاحقًا', 'Later')),
            ),
          OutlinedButton.icon(
            onPressed: () async {
              if (!info.isMandatory) Navigator.pop(ctx);
              final ok = await openUpdateLink(info);
              if (!ok && context.mounted) {
                showSnack(context, context.tr('تعذّر بدء التنزيل المباشر عبر المتصفح', 'Failed to start browser download'));
              }
            },
            icon: const Icon(Icons.open_in_browser, size: 16),
            label: Text(ctx.tr('التنزيل عبر المتصفح', 'Browser Download')),
          ),
          FilledButton.icon(
            onPressed: () async {
              if (!info.isMandatory) Navigator.pop(ctx);
              await startOneClickUpdate(context, ref, info);
            },
            icon: const Icon(Icons.download_outlined),
            label: Text(ctx.tr('تحديث داخل التطبيق', 'Update In-App')),
          ),
        ],
      ),
    ),
  );
}

/// حوار «الجديد في هذا التحديث» الديناميكي (يظهر في نافذة منبثقة عند أول فتح للتطبيق بعد تحديثه فقط).
Future<void> showWhatsNewDialog(
  BuildContext context,
  String version,
  String notes,
) {
  final items = releaseNoteLines(notes);
  return showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      icon: Icon(Icons.celebration_outlined, color: AppColors.primaryOf(ctx)),
      title: Text(ctx.tr('الجديد في هذا التحديث', "What's New in This Update")),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 380, maxWidth: 420),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                ctx.l10n.isEn ? 'Version $version' : 'الإصدار $version',
                style: const TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 10),
              if (items.isNotEmpty) _ReleaseNotesList(notes: notes),
            ],
          ),
        ),
      ),
      actions: [
        FilledButton(
          onPressed: () => Navigator.pop(ctx),
          child: Text(ctx.tr('رائع!', 'Awesome!')),
        ),
      ],
    ),
  );
}

class _ReleaseNotesList extends StatelessWidget {
  const _ReleaseNotesList({required this.notes});

  final String notes;

  @override
  Widget build(BuildContext context) {
    final items = releaseNoteLines(notes);
    if (items.isEmpty) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final it in items)
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  Icons.check_circle_outline,
                  size: 15,
                  color: AppColors.greenOf(context),
                ),
                const SizedBox(width: 7),
                Expanded(
                  child: Text(
                    it,
                    style: const TextStyle(fontSize: 12.5, height: 1.6),
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }
}
