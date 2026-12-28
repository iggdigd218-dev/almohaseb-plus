import 'dart:async';
import 'dart:io';
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'core/db_init.dart';
import 'core/desktop.dart';
import 'core/desktop_net.dart';
import 'core/media_paths.dart';
import 'core/database.dart';
import 'core/l10n.dart';
import 'core/sfx.dart';
import 'core/theme.dart';
import 'data/providers.dart';
import 'data/repository.dart';
import 'data/services/phase2_baseline_migration_service.dart';
import 'data/sync/firebase_auth_service.dart';
import 'data/sync/sync_engine.dart';
import 'services/floating_pos_overlay.dart';
import 'services/floating_pos_service.dart';
import 'ui/splash.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  PaintingBinding.instance.imageCache.maximumSize = 150;
  PaintingBinding.instance.imageCache.maximumSizeBytes = 64 << 20;
  initDbForPlatform();
  // حماية موحدة عبر كافة المنصات: بروكسي + تشخيص أخطاء TLS والتسامح مع تباعد توقيت الأجهزة
  HttpOverrides.global = DesktopHttpOverrides();
  await initializeDateFormatting('ar');
  await initializeDateFormatting('en');
  // جذر documents لمسارات الوسائط النسبية (chat_media/...).
  try {
    await MediaPaths.ensureDocsDir();
  } catch (_) {}

  // التقاط أي خطأ غير مُعالج في إطار الـ UI بدل تعليق الشاشة بيضاء.
  FlutterError.onError = (details) {
    FlutterError.presentError(details);
    debugPrint(
      'FlutterError: ${details.exceptionAsString()}\n${details.stack}',
    );
  };
  PlatformDispatcher.instance.onError = (error, stack) {
    debugPrint('Uncaught error: $error\n$stack');
    return true;
  };

  // استعادة معرف مساحة العمل النشطة السابقة لضمان فتح قاعدة بيانات المنشأة المعزولة الحقيقية
  try {
    await AppDatabase.restoreActiveWorkspace().timeout(const Duration(seconds: 4));
  } catch (e) {
    debugPrint('restoreActiveWorkspace error: $e');
  }

  // Repo واحد ومُهيّأ تُستخدمه كل شاشات التطبيق عبر Riverpod.
  // كل خطوة بمهلة قصوى حتى لا يعلق الإقلاع للأبد في حالة فساد قاعدة البيانات أو انسداد المقبس.
  final repo = Repo();
  try {
    await repo.initSyncInfra().timeout(const Duration(seconds: 8));
  } catch (e) {
    debugPrint('initSyncInfra timeout/error: $e');
  }
  // ترحيل خط الأساس للمرحلة 2 لمرة واحدة قبل بدء أول مزامنة:
  // يأخذ لقطة أمان VACUUM INTO ويرحّل businessActivity إلى templateId + suppressNegativeAlert
  // ويفرض فهرس التفرد uq_stock_moves_ws_move_uid.
  try {
    final p2Db = await AppDatabase.instance.database;
    await Phase2BaselineMigrationService.runOnce(p2Db)
        .timeout(const Duration(seconds: 10));
  } catch (e) {
    debugPrint('phase2 migration timeout/error: $e');
  }
  // (المرحلة 2) هوية الجهاز المجهولة — **قبل** أي اتصال بـ RTDB.
  // بلا نافذة ولا إذن: يُنشئ حساباً مجهولاً (أو يستعيده من التخزين) فيصبح
  // لكل طلب ?auth=<idToken> صالح، فتعمل قواعد الأمان بـ auth.uid.
  // الفشل هنا لا يُسقط الإقلاع — يُستأنف عند أول طلب سحابي.
  try {
    await FirebaseAuthRest.initSilentAuth(repo)
        .timeout(const Duration(seconds: 8));
  } catch (e) {
    debugPrint('initSilentAuth timeout/error: $e');
  }
  SyncEngine engine;
  try {
    engine = SyncEngine(
      repo: repo,
      dbProvider: () => AppDatabase.instance.database,
    );
    await engine.start().timeout(const Duration(seconds: 6));
  } catch (e) {
    debugPrint('engine.start timeout/error: $e');
    engine = SyncEngine(
      repo: repo,
      dbProvider: () => AppDatabase.instance.database,
    );
  }

  var themeMode = ThemeMode.light;
  var hideBalances = false;
  var appLocale = const Locale('ar');
  Map<String, String> initialSettings = const {};
  try {
    initialSettings = await repo.settings().timeout(const Duration(seconds: 4));
    String? savedTheme;
    String? savedLang;
    try {
      final sp = await SharedPreferences.getInstance();
      savedTheme = sp.getString('app_theme_mode');
      savedLang = sp.getString('app_locale');
    } catch (_) {}
    final effectiveThemeRaw =
        (savedTheme != null && savedTheme.trim().isNotEmpty)
            ? savedTheme.trim()
            : (initialSettings['theme'] ?? 'light').trim();
    themeMode = switch (effectiveThemeRaw) {
      'dark' => ThemeMode.dark,
      'system' => ThemeMode.system,
      _ => ThemeMode.light,
    };
    final effectiveLangRaw =
        (savedLang != null && savedLang.trim().isNotEmpty)
            ? savedLang.trim().toLowerCase()
            : (initialSettings['language'] ?? 'ar').trim().toLowerCase();
    appLocale =
        effectiveLangRaw.startsWith('en') ? const Locale('en') : const Locale('ar');
    hideBalances = initialSettings['hideBalances'] == '1';
    Sfx.applySettings(
      sound: (initialSettings['sfxSound'] ?? '1') == '1',
      haptic: (initialSettings['sfxHaptic'] ?? '1') == '1',
      mute: (initialSettings['sfxMute'] ?? '0') == '1',
    );
  } catch (e) {
    debugPrint('initial settings failed: $e');
  }

  runApp(
    ProviderScope(
      overrides: [
        repoProvider.overrideWithValue(repo),
        syncEngineProvider.overrideWithValue(engine),
        themeModeProvider.overrideWith((ref) => themeMode),
        hideBalancesProvider.overrideWith((ref) => hideBalances),
        appLocaleProvider.overrideWith((ref) => appLocale),
      ],
      child: const NexoraApp(),
    ),
  );

  // الزر العائم للاستعلام والبيع السريع (أندرويد فقط): يربط مستمع الرسائل
  // بالمستودع ثم يعيد إظهار الفقاعة إن كان المستخدم قد فعّلها على الجهاز.
  unawaited(_initFloatingPos(repo));
}

/// تهيئة الزر العائم — لا تُسقط الإقلاع إن فشلت (جهاز بلا صلاحية/غير مدعوم).
Future<void> _initFloatingPos(Repo repo) async {
  if (!FloatingPosService.supported) return;
  try {
    await FloatingPosService.instance.bind(repo);
    await FloatingPosService.instance.restore();
  } catch (e) {
    debugPrint('floating pos init: $e');
  }
}

/// نقطة دخول محرك النافذة العائمة (الفقاعة + بطاقة البيع السريع).
///
/// يجب أن تبقى في مكتبة الجذر (main.dart) ليجدها `DartEntrypoint` الأصلي
/// بالاسم "overlayMain". المحرك الذي يُشغّلها **لا تُسجَّل فيه إضافات
/// فلاتر**، لذا الواجهة هنا خفيفة وصرفة: كل البيانات تمرّ عبر رسائل JSON
/// إلى التطبيق الأم الذي يقرأ SQLite ويكتبها.
@pragma('vm:entry-point')
void overlayMain() => runQuickPosOverlay();

class NexoraApp extends ConsumerWidget {
  const NexoraApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final activeThemeMode = ref.watch(themeModeProvider);
    final activeLocale = ref.watch(appLocaleProvider);
    final isRestaurant = ref.watch(isRestaurantActivityProvider);
    final isEn = activeLocale.languageCode.toLowerCase().startsWith('en');
    return MaterialApp(
      navigatorKey: rootNavigatorKey,
      title: isEn ? 'Almohaseb' : 'المحاسب',
      debugShowCheckedModeBanner: false,
      // سطح المكتب: تمرير طبيعي بعجلة الفأرة وبالسحب بالماوس معاً
      // في كل القوائم والصفوف الأفقية.
      scrollBehavior: const MaterialScrollBehavior().copyWith(
        dragDevices: {
          PointerDeviceKind.touch,
          PointerDeviceKind.mouse,
          PointerDeviceKind.stylus,
          PointerDeviceKind.trackpad,
        },
      ),
      theme: isRestaurant ? AppTheme.restaurantLight() : AppTheme.light(),
      // إذا كان الوضع النهاري مفعّلاً، نعزله تماماً عن إعدادات الجهاز الليلية
      darkTheme: activeThemeMode == ThemeMode.light
          ? (isRestaurant ? AppTheme.restaurantLight() : AppTheme.light())
          : (isRestaurant ? AppTheme.restaurantDark() : AppTheme.dark()),
      themeMode: activeThemeMode,
      locale: activeLocale,
      supportedLocales: AppLocalizations.supportedLocales,
      localizationsDelegates: const [
        AppLocalizations.delegate,
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      builder: (context, child) {
        Widget w = Directionality(
          textDirection: isEn ? TextDirection.ltr : TextDirection.rtl,
          child: child ?? const SizedBox.shrink(),
        );
        final mq = MediaQuery.maybeOf(context);
        if (mq != null) {
          final forcedBrightness = switch (activeThemeMode) {
            ThemeMode.light => Brightness.light,
            ThemeMode.dark => Brightness.dark,
            ThemeMode.system => mq.platformBrightness,
          };
          final scale =
              (isDesktopPlatform || mq.size.width > kDesktopBreakpoint)
                  ? const TextScaler.linear(1.15)
                  : mq.textScaler;
          w = MediaQuery(
            data: mq.copyWith(
              platformBrightness: forcedBrightness,
              textScaler: scale,
            ),
            child: w,
          );
        }
        return w;
      },
      home: const SplashScreen(),
    );
  }
}
